//! DDL alter contracts (conformance lane B11, wave 5, ddl-alter): ALTER
//! COLUMN TYPE [USING] as a table rewrite (op 105), the remaining ALTER
//! COLUMN forms, DROP COLUMN ... CASCADE through view, generated-column and
//! foreign-key dependencies, ALTER CONSTRAINT [NOT] DEFERRABLE, CREATE
//! SCHEMA with schema elements, NOT NULL constraints in pg_constraint and
//! column collations. Each section checks values (PostgreSQL 18 text
//! output), exact errors (SQLSTATE through the error name), atomicity after
//! a failure, lock waits where a lock decides, and replay: every committed
//! record is applied to a replica that must answer every probe exactly like
//! the primary. Crafted op 105 records are rejected before anything
//! applies. Expectations were checked against native PostgreSQL 18.7 (row
//! order only where PostgreSQL defines it). The assertion counter proves
//! this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 16, .columns = 8, .rows_per_table = 32, .work_rows = 320, .name_bytes = 32, .text_bytes = 128, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 8, .schemas = 8, .expr_nodes = 1024 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var crafted: [65536]u8 = undefined;
var records_applied: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("ddl-alter contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.DdlAlterContractFailed;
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

/// The statement writes no change record (nothing durable changes).
fn quiet(source: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    db.executeChanges(source, &result, &record, &used, null, null) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try check(used == 0);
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
        const report = db.errorReport(err) orelse return error.DdlAlterContractFailed;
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
        const report = db.errorReport(err) orelse return error.DdlAlterContractFailed;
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

fn statementFails(slot: u16, source: []const u8, wanted: anyerror) !void {
    var result: DB.Result = .{};
    if (db.statement(slot, source, &result, .{})) |_| {
        std.debug.print("accepted in transaction: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

fn parks(slot: u16, source: []const u8) !void {
    try statementFails(slot, source, error.WouldBlock);
    try check(db.parked(slot));
}

fn resumed(slot: u16, source: []const u8) !DB.Result {
    var result: DB.Result = .{};
    try db.statement(slot, source, &result, .{ .@"resume" = true });
    return result;
}

/// Encodes, replays and publishes a transaction (Store.commit order).
fn commit(slot: u16) !void {
    if (!db.readOnly(slot)) {
        const payload = db.prepareCommit(slot, &record) catch |err| {
            std.debug.print("commit of slot {d} after assertion {d}: {s}\n", .{ slot, assertions, @errorName(err) });
            return err;
        };
        try replica.applyChangeRecord(payload, &scratch);
        records_applied += 1;
    }
    db.publishCommit(slot);
}

/// Every probe answers identically on the primary and the replay.
fn sameState(probes: []const []const u8) !void {
    for (probes) |probe| {
        const left = try query(&db, probe);
        var copy: [16384]u8 = undefined;
        @memcpy(copy[0..left.len], left);
        const right = try query(&replica, probe);
        if (!std.mem.eql(u8, copy[0..left.len], right)) std.debug.print("replay differs: {s}\n  primary {s}\n  replica {s}\n", .{ probe, copy[0..left.len], right });
        try check(std.mem.eql(u8, copy[0..left.len], right));
    }
    try check(db.tableCount() == replica.tableCount());
    try check(db.oid_counter == replica.oid_counter);
}

fn reset() void {
    db = .{};
    replica = .{};
}

// ---- ALTER COLUMN TYPE [USING] ------------------------------------------------

const type_probes = [_][]const u8{
    "SELECT a, b, pg_typeof(a), pg_typeof(b) FROM t ORDER BY a",
    "SELECT column_name, data_type FROM information_schema.columns WHERE table_name = 't' ORDER BY ordinal_position",
};

fn alterColumnType() !void {
    reset();
    // F382 / F387 probes (checked against native PostgreSQL 18.7).
    try run("CREATE TABLE t(a INT, b TEXT)");
    try run("INSERT INTO t VALUES (1, '10'), (2, '20')");
    try run("ALTER TABLE t ALTER COLUMN a TYPE BIGINT");
    try run("ALTER TABLE t ALTER COLUMN b SET DATA TYPE INT USING b::int");
    try expect(type_probes[0], "1|10|bigint|integer;2|20|bigint|integer");
    try rejects("ALTER TABLE t ALTER COLUMN b TYPE DATE", error.TypeMismatch, type_probes[0], "1|10|bigint|integer;2|20|bigint|integer");
    try rejects("ALTER TABLE t ALTER COLUMN b TYPE DATE USING a", error.TypeMismatch, type_probes[0], "1|10|bigint|integer;2|20|bigint|integer");
    try rejects("ALTER TABLE t ALTER COLUMN b TYPE INT USING (SELECT 1)", error.UnsupportedStatement, type_probes[0], "1|10|bigint|integer;2|20|bigint|integer");
    try rejects("ALTER TABLE t ALTER COLUMN b TYPE INT USING sum(a)", error.GroupingError, type_probes[0], "1|10|bigint|integer;2|20|bigint|integer");
    try rejects("ALTER TABLE t ALTER COLUMN b TYPE INT USING row_number() OVER ()", error.WindowingError, type_probes[0], "1|10|bigint|integer;2|20|bigint|integer");
    try rejects("ALTER TABLE t ALTER COLUMN b TYPE VARCHAR(1) USING b * 10", error.StringDataRightTruncation, type_probes[0], "1|10|bigint|integer;2|20|bigint|integer");
    try rejects("ALTER TABLE t ALTER COLUMN b TYPE SMALLINT USING b * 10000", error.NumericValueOutOfRange, type_probes[0], "1|10|bigint|integer;2|20|bigint|integer");
    try rejects("ALTER TABLE t ALTER COLUMN zz TYPE INT", error.ColumnNotFound, type_probes[0], "1|10|bigint|integer;2|20|bigint|integer");
    // "cannot alter type of column twice" (0A000).
    try rejects("ALTER TABLE t ALTER COLUMN b TYPE INT, ALTER COLUMN b TYPE BIGINT", error.UnsupportedStatement, type_probes[0], "1|10|bigint|integer;2|20|bigint|integer");
    // A USING expression reads the old row: every column, old types.
    try run("CREATE INDEX t_b ON t (b)");
    try run("ALTER TABLE t ALTER COLUMN b TYPE TEXT USING (a * 100 + b)::text || '!'");
    try check(db.indexTreesValid("t").? and replica.indexTreesValid("t").?);
    try expect(type_probes[0], "1|110!|bigint|text;2|220!|bigint|text");
    try expect(type_probes[1], "a|bigint;b|text");
    try run("ALTER TABLE t ALTER COLUMN a TYPE NUMERIC(6,2), ALTER COLUMN b TYPE VARCHAR(8) USING left(b, 3)");
    try expect(type_probes[0], "1.00|110|numeric|character varying;2.00|220|numeric|character varying");
    // A failed conversion of one row leaves the table as it was.
    try run("INSERT INTO t VALUES (3, 'x')");
    try rejects("ALTER TABLE t ALTER COLUMN b TYPE INT USING b::int", error.InvalidTextRepresentation, type_probes[0], "1.00|110|numeric|character varying;2.00|220|numeric|character varying;3.00|x|numeric|character varying");
    try sameState(&type_probes);
    try check(db.usage().pending_versions == 0);

    // F387: SET DEFAULT and TYPE in one statement; identity needs NOT NULL.
    try run("CREATE TABLE d(a INT, b VARCHAR(5))");
    try run("ALTER TABLE d ALTER COLUMN a SET DEFAULT 1, ALTER COLUMN b TYPE VARCHAR(10)");
    try run("INSERT INTO d(b) VALUES ('abcdefgh')");
    try rejects("ALTER TABLE d ALTER COLUMN a ADD GENERATED BY DEFAULT AS IDENTITY", error.ObjectNotInPrerequisiteState, "SELECT a, b FROM d", "1|abcdefgh");
    try run("ALTER TABLE d ALTER COLUMN a DROP DEFAULT");
    try rejects("ALTER TABLE d ALTER COLUMN a ADD GENERATED BY DEFAULT AS IDENTITY", error.ObjectNotInPrerequisiteState, "SELECT a, b FROM d", "1|abcdefgh");
    try sameState(&.{"SELECT a, b, pg_typeof(b) FROM d"});

    // Defaults, generated and identity columns.
    try run("CREATE TABLE g(a INT, c INT GENERATED ALWAYS AS (a * 2) STORED, d INT DEFAULT 5, i INT GENERATED ALWAYS AS IDENTITY)");
    try run("INSERT INTO g(a) VALUES (1), (2)");
    // "cannot alter type of a column used by a generated column" (0A000).
    try rejects("ALTER TABLE g ALTER COLUMN a TYPE BIGINT", error.UnsupportedStatement, "SELECT a, c, d, i FROM g ORDER BY a", "1|2|5|1;2|4|5|2");
    // "cannot specify USING when altering type of generated column" (42611).
    try rejects("ALTER TABLE g ALTER COLUMN c TYPE BIGINT USING 1", error.InvalidColumnDefinition, "SELECT a, c, d, i FROM g ORDER BY a", "1|2|5|1;2|4|5|2");
    try run("ALTER TABLE g ALTER COLUMN c TYPE BIGINT");
    // "column cannot be cast automatically" covers the default too (42804).
    try rejects("ALTER TABLE g ALTER COLUMN d TYPE DATE USING NULL", error.TypeMismatch, "SELECT a, c, d, i FROM g ORDER BY a", "1|2|5|1;2|4|5|2");
    try run("ALTER TABLE g ALTER COLUMN d TYPE TEXT");
    try expect("SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid = 'g'::regclass ORDER BY adnum", "(a * 2);5");
    // An identity column stays an integer (22023); its sequence follows.
    try rejects("ALTER TABLE g ALTER COLUMN i TYPE TEXT", error.InvalidParameterValue, "SELECT a, c, d, i FROM g ORDER BY a", "1|2|5|1;2|4|5|2");
    try run("ALTER TABLE g ALTER COLUMN i TYPE BIGINT");
    try expect("SELECT seqtypid FROM pg_sequence WHERE seqrelid = pg_get_serial_sequence('g', 'i')::regclass", "20");
    try run("INSERT INTO g(a) VALUES (3)");
    try sameState(&.{ "SELECT a, c, d, i, pg_typeof(c), pg_typeof(d), pg_typeof(i) FROM g ORDER BY a", "SELECT seqtypid, seqmax FROM pg_sequence" });

    // Constraints and indexes over a rewritten column are checked again.
    try run("CREATE TABLE k(id INT PRIMARY KEY, v TEXT UNIQUE, n INT NOT NULL, e INT CHECK (e > 0))");
    try run("INSERT INTO k VALUES (1, 'a', 1, 1), (2, 'b', 2, 2)");
    try run("CREATE INDEX k_n ON k (n)");
    try run("CREATE INDEX k_ve ON k (v, e)");
    try rejects("ALTER TABLE k ALTER COLUMN id TYPE INT USING 7", error.PrimaryKeyViolation, "SELECT * FROM k ORDER BY id", "1|a|1|1;2|b|2|2");
    try rejects("ALTER TABLE k ALTER COLUMN v TYPE INT USING 1", error.PrimaryKeyViolation, "SELECT * FROM k ORDER BY id", "1|a|1|1;2|b|2|2");
    try rejects("ALTER TABLE k ALTER COLUMN n TYPE INT USING NULL", error.NotNullViolation, "SELECT * FROM k ORDER BY id", "1|a|1|1;2|b|2|2");
    try rejects("ALTER TABLE k ALTER COLUMN e TYPE INT USING -e", error.CheckViolation, "SELECT * FROM k ORDER BY id", "1|a|1|1;2|b|2|2");
    try run("ALTER TABLE k ALTER COLUMN id TYPE BIGINT USING id + 100, ALTER COLUMN v TYPE VARCHAR(4) USING v || v");
    try run("ALTER TABLE k ALTER COLUMN n TYPE TEXT USING (n * 10)::text");
    // The ordered indexes are rebuilt over the rewritten keys (B+trees).
    try check(db.indexTreesValid("k").? and replica.indexTreesValid("k").?);
    try expect("SELECT id FROM k WHERE n = '20'", "102");
    try expect("SELECT id FROM k WHERE v = 'aa' AND e = 1", "101");
    try expect("SELECT * FROM k WHERE id = 102", "102|bb|20|2");
    try expect("SELECT id FROM k WHERE v = 'aa'", "101");
    try rejects("INSERT INTO k VALUES (101, 'z', 1, 1)", error.PrimaryKeyViolation, "SELECT count(*) FROM k", "2");
    try rejects("INSERT INTO k VALUES (5, 'aa', 1, 1)", error.PrimaryKeyViolation, "SELECT count(*) FROM k", "2");
    try sameState(&.{ "SELECT * FROM k ORDER BY id", "SELECT * FROM k WHERE id = 101", "SELECT id FROM k WHERE v = 'bb'" });

    // Foreign keys: incompatible key types (42804); changed keys (23503).
    try run("CREATE TABLE p(id INT PRIMARY KEY)");
    try run("CREATE TABLE f(r INT REFERENCES p)");
    try run("INSERT INTO p VALUES (1), (2)");
    try run("INSERT INTO f VALUES (1)");
    try rejects("ALTER TABLE p ALTER COLUMN id TYPE TEXT", error.TypeMismatch, "SELECT id FROM p ORDER BY id", "1;2");
    try rejects("ALTER TABLE f ALTER COLUMN r TYPE TEXT", error.TypeMismatch, "SELECT r FROM f", "1");
    try rejects("ALTER TABLE p ALTER COLUMN id TYPE INT USING id + 10", error.ForeignKeyViolation, "SELECT id FROM p ORDER BY id", "1;2");
    try run("ALTER TABLE p ALTER COLUMN id TYPE BIGINT");
    try run("ALTER TABLE f ALTER COLUMN r TYPE BIGINT");
    try rejects("INSERT INTO f VALUES (3)", error.ForeignKeyViolation, "SELECT r FROM f", "1");
    try sameState(&.{ "SELECT id, pg_typeof(id) FROM p ORDER BY id", "SELECT r, pg_typeof(r) FROM f" });

    // Views using the column: "cannot alter type of a column used by a
    // view or rule" (0A000); columns the view does not use can change.
    try run("CREATE TABLE w(a INT, b INT, c INT)");
    try run("INSERT INTO w VALUES (1, 2, 3)");
    try run("CREATE VIEW wv AS SELECT a FROM w WHERE b > 0");
    try rejects("ALTER TABLE w ALTER COLUMN a TYPE BIGINT", error.UnsupportedStatement, "SELECT * FROM wv", "1");
    try rejects("ALTER TABLE w ALTER COLUMN b TYPE BIGINT", error.UnsupportedStatement, "SELECT * FROM wv", "1");
    // PostgreSQL 18.7's text (create_view's tt14v, rangefuncs' usersview).
    try rejectsSaying("ALTER TABLE w ALTER COLUMN a TYPE BIGINT", error.UnsupportedStatement, "cannot alter type of a column used by a view or rule", "rule _RETURN on view wv depends on column \"a\"", "SELECT * FROM wv", "1");
    try run("ALTER TABLE w ALTER COLUMN c TYPE TEXT USING c || 'c'");
    try expect("SELECT a, c FROM w", "1|3c");
    try sameState(&.{ "SELECT a, b, c, pg_typeof(c) FROM w", "SELECT * FROM wv" });

    // Composite columns (checked against native 18.7): to text by I/O
    // conversion, back with USING, to int only with USING (42804 without).
    try run("CREATE TYPE pt AS (x INT, y INT)");
    try run("CREATE TABLE cp(id INT, p pt)");
    try run("INSERT INTO cp VALUES (1, ROW(1, 2))");
    try run("ALTER TABLE cp ALTER COLUMN p TYPE TEXT");
    try expect("SELECT p FROM cp", "(1,2)");
    try run("ALTER TABLE cp ALTER COLUMN p TYPE pt USING p::pt");
    try expect("SELECT (p).y FROM cp", "2");
    try rejects("ALTER TABLE cp ALTER COLUMN p TYPE INT", error.TypeMismatch, "SELECT (p).x FROM cp", "1");
    try rejects("ALTER TABLE cp ALTER COLUMN id TYPE pt", error.TypeMismatch, "SELECT (p).x FROM cp", "1");
    try run("ALTER TABLE cp ALTER COLUMN p TYPE INT USING (p).x");
    try expect("SELECT p FROM cp", "1");
    // A column changing to a composite type needs USAGE on it (42501,
    // the privileges lane's check, as native).
    try run("CREATE ROLE r");
    try run("REVOKE USAGE ON TYPE pt FROM PUBLIC");
    try run("CREATE TABLE ro(a TEXT)");
    try run("ALTER TABLE ro OWNER TO r");
    try run("SET ROLE r");
    try rejects("ALTER TABLE ro ALTER COLUMN a TYPE pt USING NULL", error.InsufficientPrivilege, "SELECT count(*) FROM ro", "0");
    try run("RESET ROLE");
    try run("GRANT USAGE ON TYPE pt TO r");
    try run("SET ROLE r");
    try run("ALTER TABLE ro ALTER COLUMN a TYPE pt USING NULL");
    try run("RESET ROLE");
    // ALTER TABLE ... OF type and an array-of-composite column need USAGE
    // on the type too (privileges.sql's test6a2 and test10a).
    try run("CREATE TYPE pq AS (x INT, y INT)");
    try run("REVOKE USAGE ON TYPE pq FROM PUBLIC");
    try run("CREATE TABLE ro2(x INT, y INT)");
    try run("ALTER TABLE ro2 OWNER TO r");
    try run("SET ROLE r");
    try rejects("ALTER TABLE ro2 OF pq", error.InsufficientPrivilege, "SELECT count(*) FROM ro2", "0");
    try rejects("ALTER TABLE ro2 ADD COLUMN z pq[]", error.InsufficientPrivilege, "SELECT count(*) FROM ro2", "0");
    try run("RESET ROLE");
    try run("GRANT USAGE ON TYPE pq TO r");
    try run("SET ROLE r");
    try run("ALTER TABLE ro2 OF pq");
    try run("ALTER TABLE ro2 NOT OF");
    try run("ALTER TABLE ro2 ADD COLUMN z pq[]");
    try run("RESET ROLE");
    // User casts: an assignment cast converts without USING, an explicit
    // one does not (42804).
    try run("CREATE FUNCTION d2i(date) RETURNS int LANGUAGE sql IMMUTABLE AS 'SELECT extract(year from $1)::int'");
    try run("CREATE CAST (date AS int) WITH FUNCTION d2i(date) AS ASSIGNMENT");
    try run("CREATE FUNCTION t2b(text) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT length($1) > 2'");
    try run("CREATE CAST (text AS boolean) WITH FUNCTION t2b(text)");
    try run("CREATE TABLE uc(d DATE, s TEXT)");
    try run("INSERT INTO uc VALUES ('2024-01-01', 'abc')");
    try run("ALTER TABLE uc ALTER COLUMN d TYPE INT");
    try rejects("ALTER TABLE uc ALTER COLUMN s TYPE BOOLEAN", error.TypeMismatch, "SELECT d, s FROM uc", "2024|abc");
    try run("ALTER TABLE uc ALTER COLUMN s TYPE BOOLEAN USING s::boolean");
    try expect("SELECT d, s FROM uc", "2024|t");
    try sameState(&.{ "SELECT p FROM cp", "SELECT d, s FROM uc" });

    // xml in and out (X410).
    try run("CREATE TABLE x(v TEXT)");
    try run("INSERT INTO x VALUES ('<a/>')");
    try run("ALTER TABLE x ALTER COLUMN v TYPE XML USING v::xml");
    try expect("SELECT v, pg_typeof(v) FROM x", "<a/>|xml");
    try run("ALTER TABLE x ALTER COLUMN v TYPE TEXT");
    try expect("SELECT v, pg_typeof(v) FROM x", "<a/>|text");
    try sameState(&.{"SELECT v, pg_typeof(v) FROM x"});
}

// ---- ALTER COLUMN TYPE inside transactions ------------------------------------

fn alterTypeTransactions() !void {
    reset();
    try run("CREATE TABLE t(id INT PRIMARY KEY, a INT, b TEXT)");
    try run("INSERT INTO t VALUES (1, 1, '10'), (2, 2, '20'), (3, 3, '30')");
    // Writes before and after the rewrite in one transaction replay in
    // order: the rewrite record carries the rows as the ALTER left them.
    const tx = try db.begin();
    try statement(tx, "INSERT INTO t VALUES (4, 4, '40')");
    try statement(tx, "UPDATE t SET b = '22' WHERE id = 2");
    try statement(tx, "DELETE FROM t WHERE id = 3");
    try statement(tx, "ALTER TABLE t ALTER COLUMN b TYPE INT USING b::int * 2");
    try statement(tx, "UPDATE t SET b = b + 1 WHERE id = 1");
    try statement(tx, "INSERT INTO t VALUES (5, 5, 50)");
    try statement(tx, "DELETE FROM t WHERE id = 4");
    try same(try rows(tx, "SELECT * FROM t ORDER BY id"), "1|1|21;2|2|44;5|5|50");
    try commit(tx);
    try sameState(&.{ "SELECT id, a, b, pg_typeof(b) FROM t ORDER BY id", "SELECT * FROM t WHERE id = 5" });
    // ROLLBACK TO SAVEPOINT discards the rewrite and the writes after it.
    const tx2 = try db.begin();
    try db.savepoint(tx2, "s");
    try statement(tx2, "ALTER TABLE t ALTER COLUMN b TYPE TEXT");
    try statement(tx2, "UPDATE t SET b = b || 'x'");
    _ = try db.rollbackTo(tx2, "s");
    try same(try rows(tx2, "SELECT b, pg_typeof(b) FROM t ORDER BY id"), "21|integer;44|integer;50|integer");
    try statement(tx2, "ALTER TABLE t ALTER COLUMN id TYPE BIGINT USING id + 100");
    try db.savepoint(tx2, "s2");
    try statement(tx2, "UPDATE t SET a = 0");
    _ = try db.rollbackTo(tx2, "s2");
    try statement(tx2, "ALTER TABLE t ALTER COLUMN a TYPE NUMERIC(5,1)");
    try commit(tx2);
    try expect("SELECT * FROM t ORDER BY id", "101|1.0|21;102|2.0|44;105|5.0|50");
    try sameState(&.{ "SELECT * FROM t ORDER BY id", "SELECT * FROM t WHERE id = 102" });
    // An aborted rewrite leaves nothing behind.
    const tx3 = try db.begin();
    try statement(tx3, "ALTER TABLE t ALTER COLUMN b TYPE TEXT USING 'gone'");
    db.abort(tx3);
    try expect("SELECT b FROM t ORDER BY id", "21;44;50");
    try check(db.usage().transactions == 0 and db.usage().pending_versions == 0 and db.usage().table_locks == 0);
    // ALTER waits for a writer (ACCESS EXCLUSIVE), then rewrites its row.
    const writer = try db.begin();
    try statement(writer, "INSERT INTO t VALUES (7, 7, 70)");
    const alterer = try db.begin();
    try parks(alterer, "ALTER TABLE t ALTER COLUMN b TYPE BIGINT USING b * 10");
    try commit(writer);
    _ = try resumed(alterer, "ALTER TABLE t ALTER COLUMN b TYPE BIGINT USING b * 10");
    try commit(alterer);
    try expect("SELECT id, b FROM t ORDER BY id", "7|700;101|210;102|440;105|500");
    try sameState(&.{ "SELECT id, b, pg_typeof(b) FROM t ORDER BY id", "SELECT b FROM t WHERE id = 7" });
    // A REPEATABLE READ snapshot older than a committed row cannot be
    // rewritten consistently for that transaction (40001).
    const reader = try db.begin();
    try statement(reader, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ");
    try same(try rows(reader, "SELECT count(*) FROM t"), "4");
    try run("INSERT INTO t VALUES (8, 8, 80)");
    try statementFails(reader, "ALTER TABLE t ALTER COLUMN b TYPE TEXT", error.SerializationFailure);
    db.abort(reader);
    try expect("SELECT count(*), pg_typeof(min(b)) FROM t", "5|bigint");
    try sameState(&.{"SELECT id, b FROM t ORDER BY id"});
}

// ---- crafted op 105 records ---------------------------------------------------

/// The rows of a rewrite end where the table's settings begin (its new file
/// number, op table_options with the table's OID), or the row type's history
/// (an object_create of kind row_history); round 22.
fn rowsEnd(bytes: []const u8) usize {
    var settings: [5]u8 = .{ 157, 0, 0, 0, 0 };
    @memcpy(settings[1..], bytes[9..13]); // after the 8-byte header: op 105, OID
    return std.mem.lastIndexOf(u8, bytes, &settings) orelse std.mem.lastIndexOf(u8, bytes, &.{ 70, 171 }) orelse bytes.len;
}

fn craftedRewrites() !void {
    reset();
    try run("CREATE TABLE cr(a INT, b TEXT)");
    try run("INSERT INTO cr VALUES (1, 'x'), (2, 'y')");
    var result: DB.Result = .{};
    var used: usize = 0;
    // A primary statement whose record the replica never sees: mutations of
    // its bytes are applied to the replica, which must reject each one.
    try db.executeChanges("ALTER TABLE cr ALTER COLUMN a TYPE BIGINT USING a * 10", &result, &record, &used, null, null);
    const good = record[0..used];
    // Layout: ... sources (0xfe, 0, 1), row count u32, then two rows of
    // rowid u64, count u8, int8 value (tag 1 + i64), text (tag 3 + len u32 + 1 byte).
    const row_bytes = 8 + 1 + 9 + 6;
    const second = rowsEnd(good) - row_bytes;
    const first = second - row_bytes;
    const count_at = first - 4;
    try check(good[count_at] == 2 and good[count_at - 3] == 0xfe and good[count_at - 2] == 0 and good[count_at - 1] == 1);
    const probe = "SELECT a, b, pg_typeof(a) FROM cr ORDER BY a";
    const before = "1|x|integer;2|y|integer";
    const Mutation = struct { at: usize, value: u8, wanted: anyerror };
    const mutations = [_]Mutation{
        // Row count other than the live rows.
        .{ .at = count_at, .value = 3, .wanted = error.ChangeRecordConflict },
        .{ .at = count_at, .value = 1, .wanted = error.ChangeRecordConflict },
        // The same rowid twice.
        .{ .at = second, .value = good[first], .wanted = error.InvalidChangeRecord },
        // A rowid the table does not have.
        .{ .at = second, .value = 99, .wanted = error.ChangeRecordConflict },
        // A value of another type (bool tag for the bigint column).
        .{ .at = first + 9, .value = 2, .wanted = error.InvalidChangeRecord },
        // A rewritten column from an old column that does not exist.
        .{ .at = count_at - 2, .value = 5, .wanted = error.ChangeRecordConflict },
        // The same old column twice.
        .{ .at = count_at - 1, .value = 0, .wanted = error.ChangeRecordConflict },
        // A wrong column count in a row.
        .{ .at = first + 8, .value = 3, .wanted = error.ChangeRecordConflict },
    };
    for (mutations) |mutation| {
        @memcpy(crafted[0..good.len], good);
        crafted[mutation.at] = mutation.value;
        if (replica.applyChangeRecord(crafted[0..good.len], &scratch)) |_| {
            std.debug.print("crafted record accepted (offset {d})\n", .{mutation.at});
            return error.CraftedRecordAccepted;
        } else |err| {
            if (err != mutation.wanted) std.debug.print("crafted offset {d}: {s} (wanted {s})\n", .{ mutation.at, @errorName(err), @errorName(mutation.wanted) });
            try check(err == error.ChangeRecordConflict or err == error.InvalidChangeRecord);
        }
        try same(try query(&replica, probe), before);
    }
    // Truncated anywhere: rejected, nothing applied.
    var cut: usize = 9;
    while (cut < good.len) : (cut += 7) {
        if (replica.applyChangeRecord(good[0..cut], &scratch)) |_| return error.CraftedRecordAccepted else |err| {
            try check(err == error.InvalidChangeRecord or err == error.ChangeRecordConflict);
        }
        try same(try query(&replica, probe), before);
    }
    // The same bytes as op 12 (0xfe is no source there).
    @memcpy(crafted[0..good.len], good);
    crafted[8] = 12;
    if (replica.applyChangeRecord(crafted[0..good.len], &scratch)) |_| return error.CraftedRecordAccepted else |err| {
        try check(err == error.InvalidChangeRecord or err == error.ChangeRecordConflict);
    }
    try same(try query(&replica, probe), before);
    // The record itself applies.
    try replica.applyChangeRecord(good, &scratch);
    try same(try query(&replica, probe), "10|x|bigint;20|y|bigint");
    try sameState(&.{probe});
    // A rewritten primary key: duplicate keys in the rows are rejected.
    try run("CREATE TABLE ck(id INT PRIMARY KEY, v INT)");
    try run("INSERT INTO ck VALUES (1, 1), (2, 2)");
    used = 0;
    try db.executeChanges("ALTER TABLE ck ALTER COLUMN id TYPE BIGINT USING id * 5", &result, &record, &used, null, null);
    const keyed = record[0..used];
    // Rows: rowid u64, count u8, int8 key, int4 value (tag 1 + i64 each).
    const keyed_row = 8 + 1 + 9 + 9;
    const keyed_second = rowsEnd(keyed) - keyed_row;
    const keyed_first = keyed_second - keyed_row;
    @memcpy(crafted[0..keyed.len], keyed);
    // Second row's key := first row's key (5).
    @memcpy(crafted[keyed_second + 9 ..][0..9], keyed[keyed_first + 9 ..][0..9]);
    if (replica.applyChangeRecord(crafted[0..keyed.len], &scratch)) |_| return error.CraftedRecordAccepted else |err| try check(err == error.ChangeRecordConflict);
    try replica.applyChangeRecord(keyed, &scratch);
    try sameState(&.{ "SELECT id, v FROM ck ORDER BY id", "SELECT v FROM ck WHERE id = 10" });
}

// ---- DROP COLUMN ... CASCADE --------------------------------------------------

const drop_probes = [_][]const u8{
    "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' ORDER BY 1",
    "SELECT * FROM t",
};

fn dropColumnCascade() !void {
    reset();
    // F033 probe.
    try run("CREATE TABLE t(a INT, b INT, c INT)");
    try run("INSERT INTO t VALUES (1, 2, 3)");
    try run("ALTER TABLE t DROP COLUMN b");
    try expect(drop_probes[1], "1|3");
    try rejects("ALTER TABLE t DROP COLUMN b", error.ColumnNotFound, drop_probes[1], "1|3");
    try run("ALTER TABLE t DROP COLUMN IF EXISTS b");
    try run("CREATE VIEW v AS SELECT c FROM t");
    try run("CREATE VIEW v2 AS SELECT * FROM v");
    try run("CREATE VIEW va AS SELECT a FROM t");
    try rejects("ALTER TABLE t DROP COLUMN c RESTRICT", error.DependentObjects, drop_probes[0], "t;v;v2;va");
    try rejects("ALTER TABLE t DROP COLUMN c", error.DependentObjects, drop_probes[0], "t;v;v2;va");
    // The views using it (and their own dependents) go; va stays.
    try run("ALTER TABLE t DROP COLUMN c CASCADE");
    try expect(drop_probes[1], "1");
    try expect(drop_probes[0], "t;va");
    try expect("SELECT * FROM va", "1");
    try sameState(&drop_probes);
    // SELECT * uses every column.
    try run("ALTER TABLE t ADD COLUMN d INT");
    try run("CREATE VIEW vs AS SELECT * FROM t");
    try rejects("ALTER TABLE t DROP COLUMN d", error.DependentObjects, drop_probes[0], "t;va;vs");
    try run("ALTER TABLE t DROP COLUMN d CASCADE");
    try expect(drop_probes[0], "t;va");
    // Generated columns over it go with CASCADE (2BP01 otherwise).
    try run("CREATE TABLE g(a INT, b INT GENERATED ALWAYS AS (a + 1) STORED, c INT, e INT GENERATED ALWAYS AS (a * 2) STORED)");
    try run("INSERT INTO g(a, c) VALUES (1, 7)");
    try rejects("ALTER TABLE g DROP COLUMN a", error.DependentObjects, "SELECT * FROM g", "1|2|7|2");
    try run("ALTER TABLE g DROP COLUMN a CASCADE");
    try expect("SELECT * FROM g", "7");
    // Foreign keys of other tables over it are dropped with CASCADE.
    try run("CREATE TABLE p(id INT PRIMARY KEY, k INT UNIQUE)");
    try run("CREATE TABLE f(x INT CONSTRAINT f_k REFERENCES p(k), y INT CONSTRAINT f_id REFERENCES p(id))");
    try rejectsSaying("ALTER TABLE p DROP COLUMN k", error.DependentObjects, "cannot drop column k of table p because other objects depend on it", "constraint f_k on table f depends on column k of table p", "SELECT conname FROM pg_constraint WHERE conrelid = 'f'::regclass AND contype = 'f' ORDER BY 1", "f_id;f_k");
    try run("ALTER TABLE p DROP COLUMN k CASCADE");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'f'::regclass AND contype = 'f' ORDER BY 1", "f_id");
    try run("INSERT INTO f VALUES (99, NULL)");
    // A view that reads only other columns of the table is kept.
    try run("CREATE TABLE w(a INT, b INT)");
    try run("CREATE VIEW wv AS SELECT a FROM w WHERE b > 0");
    try run("CREATE VIEW wv2 AS SELECT a FROM w");
    try run("ALTER TABLE w DROP COLUMN b CASCADE");
    try expect(drop_probes[0], "f;g;p;t;va;w;wv2");
    try sameState(&.{ drop_probes[0], "SELECT * FROM g", "SELECT * FROM f", "SELECT conname FROM pg_constraint WHERE conrelid = 'f'::regclass ORDER BY 1" });
    // The last column may go: a zero-column table keeps its rows.
    try run("CREATE TABLE z(a INT)");
    try run("INSERT INTO z VALUES (1), (2)");
    try run("ALTER TABLE z DROP COLUMN a");
    try expect("SELECT count(*) FROM z", "2");
    try run("ALTER TABLE z ADD COLUMN b INT");
    try expect("SELECT count(*) FROM z WHERE b IS NULL", "2");
}

// ---- partitioned index hierarchy (round 7) ----------------------------------

const index_tree = "SELECT inhrelid::regclass::text, inhparent::regclass::text FROM pg_inherits WHERE inhparent <> 'ip'::regclass ORDER BY 1";

fn partitionedIndexes() !void {
    reset();
    try run("CREATE TABLE ip(a INT, b INT) PARTITION BY RANGE (a)");
    try run("CREATE TABLE ip1 PARTITION OF ip FOR VALUES FROM (0) TO (10)");
    try run("CREATE INDEX ON ip (a)");
    try expect(index_tree, "ip1_a_idx|ip_a_idx");
    try expect("SELECT relhassubclass FROM pg_class WHERE relname IN ('ip', 'ip_a_idx', 'ip1_a_idx') ORDER BY relname COLLATE \"C\"", "t;f;t");
    try expect("SELECT indexdef FROM pg_indexes WHERE indexname = 'ip_a_idx'", "CREATE INDEX ip_a_idx ON ONLY public.ip USING btree (a)");
    // ON ONLY: invalid until every partition's index is attached.
    try run("CREATE INDEX ip_b ON ONLY ip (b)");
    try expect("SELECT indisvalid FROM pg_index WHERE indexrelid = 'ip_b'::regclass", "f");
    try run("CREATE INDEX ip1_b ON ip1 (b)");
    try run("CREATE INDEX ip1_c ON ip1 (b) WHERE b > 1");
    try rejectsSaying("ALTER INDEX ip_b ATTACH PARTITION ip1_c", error.InvalidObjectDefinition, "cannot attach index \"ip1_c\" as a partition of index \"ip_b\"", "The index definitions do not match.", index_tree, "ip1_a_idx|ip_a_idx");
    try rejectsSaying("ALTER INDEX ip_b ATTACH PARTITION ip", error.WrongObjectType, "\"ip\" is not an index", null, index_tree, "ip1_a_idx|ip_a_idx");
    try run("ALTER INDEX ip_b ATTACH PARTITION ip1_b");
    try run("ALTER INDEX ip_b ATTACH PARTITION ip1_b");
    try expect("SELECT indisvalid FROM pg_index WHERE indexrelid = 'ip_b'::regclass", "t");
    try rejectsSaying("ALTER INDEX ip_a_idx ATTACH PARTITION ip1_b", error.ObjectNotInPrerequisiteState, "cannot attach index \"ip1_b\" as a partition of index \"ip_a_idx\"", "Another index is already attached for partition \"ip1\".", index_tree, "ip1_a_idx|ip_a_idx;ip1_b|ip_b");
    try rejectsSaying("DROP INDEX ip1_b", error.DependentObjects, "cannot drop index ip1_b because index ip_b requires it", "You can drop index ip_b instead.", index_tree, "ip1_a_idx|ip_a_idx;ip1_b|ip_b");
    // An attached table gets the indexes it lacks.
    try run("CREATE TABLE ip2(a INT, b INT)");
    try run("ALTER TABLE ip ATTACH PARTITION ip2 FOR VALUES FROM (10) TO (20)");
    try expect(index_tree, "ip1_a_idx|ip_a_idx;ip1_b|ip_b;ip2_a_idx|ip_a_idx;ip2_b_idx|ip_b");
    // A partitioned index takes its attached indexes with it.
    try run("DROP INDEX ip_b");
    try expect("SELECT relname FROM pg_class WHERE relname LIKE 'ip%' ORDER BY relname COLLATE \"C\"", "ip;ip1;ip1_a_idx;ip1_c;ip2;ip2_a_idx;ip_a_idx");
    try run("ALTER TABLE ip DETACH PARTITION ip2");
    try expect(index_tree, "ip1_a_idx|ip_a_idx");
    try sameState(&.{ index_tree, "SELECT relname FROM pg_class WHERE relname LIKE 'ip%' ORDER BY relname COLLATE \"C\"" });
    try partitionedIndexesNested();
}

/// indexing.sql: CREATE INDEX over a partition that already has an ON ONLY
/// index attaches that index and leaves its partitions alone (DefineIndex);
/// the root stays invalid while a level below it is (round 18).
fn partitionedIndexesNested() !void {
    reset();
    try run("CREATE TABLE xp(a INT) PARTITION BY RANGE (a)");
    try run("CREATE TABLE xp1 PARTITION OF xp FOR VALUES FROM (0) TO (10)");
    try run("CREATE TABLE xp2 PARTITION OF xp FOR VALUES FROM (10) TO (100) PARTITION BY RANGE (a)");
    try run("CREATE TABLE xp21 PARTITION OF xp2 FOR VALUES FROM (10) TO (20)");
    try run("CREATE TABLE xp22 PARTITION OF xp2 FOR VALUES FROM (20) TO (30)");
    try run("CREATE INDEX ON ONLY xp2 (a)");
    try run("CREATE INDEX ON xp22 (a)");
    try run("CREATE INDEX ON xp (a)");
    const tree = "SELECT c.relname, coalesce(i.inhparent::regclass::text, '') FROM pg_class c LEFT JOIN pg_inherits i ON i.inhrelid = c.oid WHERE c.relkind IN ('i', 'I') AND c.relname LIKE 'xp%' ORDER BY c.relname COLLATE \"C\"";
    try expect(tree, "xp1_a_idx|xp_a_idx;xp22_a_idx|;xp2_a_idx|xp_a_idx;xp_a_idx|");
    try expect("SELECT c.relname, i.indisvalid FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname IN ('xp_a_idx', 'xp2_a_idx') ORDER BY 1", "xp2_a_idx|f;xp_a_idx|f");
    // ATTACH PARTITION takes no invalid index: a new one goes to every
    // level below (parted_inval_tab, round 20).
    reset();
    try run("CREATE TABLE pi (a int) PARTITION BY RANGE (a)");
    try run("CREATE INDEX pi_idx ON pi (a)");
    try run("CREATE TABLE pi_1 (a int) PARTITION BY RANGE (a)");
    try run("CREATE TABLE pi_1_1 PARTITION OF pi_1 FOR VALUES FROM (0) TO (10)");
    try run("CREATE TABLE pi_1_2 PARTITION OF pi_1 FOR VALUES FROM (10) TO (20)");
    try run("CREATE INDEX pi_ixd_1 ON ONLY pi_1 (a)");
    try run("ALTER TABLE pi ATTACH PARTITION pi_1 FOR VALUES FROM (1) TO (100)");
    const levels = "SELECT indexrelid::regclass::text, indisvalid, indrelid::regclass::text, coalesce(inhparent::regclass::text, '') FROM pg_index idx LEFT JOIN pg_inherits inh ON (idx.indexrelid = inh.inhrelid) " ++
        "WHERE indexrelid::regclass::text LIKE 'pi%' ORDER BY indexrelid::regclass::text COLLATE \"C\"";
    try expect(levels, "pi_1_1_a_idx|t|pi_1_1|pi_1_a_idx;pi_1_2_a_idx|t|pi_1_2|pi_1_a_idx;pi_1_a_idx|t|pi_1|pi_idx;pi_idx|t|pi|;pi_ixd_1|f|pi_1|");
    try sameState(&.{levels});
}

/// ALTER INDEX on a temporary table's index (constraints.sql): the
/// unqualified name is found in pg_temp; attaching the partition's index
/// CREATE INDEX already attached does nothing.
fn temporaryIndexAttach() !void {
    reset();
    try run("CREATE TEMP TABLE t (a integer, b integer) PARTITION BY HASH (a, b)");
    try run("CREATE TEMP TABLE tp (a integer, b integer, UNIQUE (b, a))");
    try run("ALTER TABLE t ATTACH PARTITION tp FOR VALUES WITH (MODULUS 1, REMAINDER 0)");
    try run("CREATE UNIQUE INDEX t_b_idx ON t (b, a)");
    try run("ALTER INDEX t_b_idx ATTACH PARTITION tp_b_a_key");
    try run("ALTER INDEX t_b_idx RENAME TO t_b_idx2");
    try expect("SELECT count(*) FROM pg_class WHERE relname = 't_b_idx2'", "1");
}

/// CHECK constraints through inheritance (inherit.sql): INHERIT refuses
/// an ENFORCED parent over a NOT ENFORCED child; a diamond child keeps a
/// dropped CHECK another member still gives as its own; a PRIMARY KEY's
/// NOT NULL meeting a NO INHERIT one hints at ALTER CONSTRAINT.
fn inheritedChecks() !void {
    reset();
    try run("CREATE TABLE p1 (f1 int CONSTRAINT p1_a_check CHECK (f1 > 0) ENFORCED)");
    try run("CREATE TABLE p1_c1 (f1 int CONSTRAINT p1_a_check CHECK (f1 > 0) NOT ENFORCED)");
    try rejectsSaying("ALTER TABLE p1_c1 INHERIT p1", error.InvalidObjectDefinition, "constraint \"p1_a_check\" conflicts with NOT ENFORCED constraint on child table \"p1_c1\"", null, "SELECT count(*) FROM pg_inherits", "0");
    reset();
    try run("CREATE TABLE p1 (f1 int CONSTRAINT f1_pos CHECK (f1 > 0))");
    try run("CREATE TABLE p1_c1 () INHERITS (p1)");
    try run("CREATE TABLE p1_c2 (CONSTRAINT f1_pos CHECK (f1 > 0)) INHERITS (p1)");
    try run("CREATE TABLE p1_c1c2 () INHERITS (p1_c1, p1_c2, p1)");
    try run("ALTER TABLE p1 DROP CONSTRAINT f1_pos");
    try rejectsSaying("ALTER TABLE p1_c1c2 DROP CONSTRAINT f1_pos", error.InvalidTableDefinition, "cannot drop inherited constraint \"f1_pos\" of relation \"p1_c1c2\"", null,
        "SELECT conrelid::regclass::text FROM pg_constraint WHERE conname = 'f1_pos' ORDER BY 1", "p1_c1c2;p1_c2");
    reset();
    try run("CREATE TABLE inh_nn_lvl1 (a int)");
    try run("CREATE TABLE inh_nn_lvl2 () INHERITS (inh_nn_lvl1)");
    try run("CREATE TABLE inh_nn_lvl3 (CONSTRAINT foo NOT NULL a NO INHERIT) INHERITS (inh_nn_lvl2)");
    try rejectsSaying("ALTER TABLE inh_nn_lvl1 ADD PRIMARY KEY (a)", error.ObjectNotInPrerequisiteState, "cannot change NO INHERIT status of NOT NULL constraint \"foo\" on relation \"inh_nn_lvl3\"",
        "You might need to make the existing constraint inheritable using ALTER TABLE ... ALTER CONSTRAINT ... INHERIT.", "SELECT count(*) FROM pg_constraint WHERE contype = 'p'", "0");
}

/// A self-referencing foreign key whose key comes later in the same
/// CREATE TABLE (constraints.sql parted_fk_naming); the attached
/// partition's clone avoids its CHECK's name.
fn selfReferenceLaterKey() !void {
    reset();
    try run("CREATE TABLE parted_fk_naming (id bigint NOT NULL default 1, id_abc bigint, CONSTRAINT dummy_constr FOREIGN KEY (id_abc) REFERENCES parted_fk_naming (id), PRIMARY KEY (id)) PARTITION BY LIST (id)");
    try run("CREATE TABLE parted_fk_naming_1 (id bigint NOT NULL default 1, id_abc bigint, PRIMARY KEY (id), CONSTRAINT dummy_constr CHECK (true))");
    try run("ALTER TABLE parted_fk_naming ATTACH PARTITION parted_fk_naming_1 FOR VALUES IN ('1')");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'parted_fk_naming_1'::regclass AND contype = 'f'", "dummy_constr_1");
    try run("CREATE TABLE selfkey (a int, b int REFERENCES selfkey, PRIMARY KEY (a))");
    try expect("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'selfkey'::regclass AND contype = 'f'", "FOREIGN KEY (b) REFERENCES selfkey(a)");
}

// ---- referenced-side foreign key clones (round 18) --------------------------

const clone_rows = "SELECT c.conname, c.confrelid::regclass::text, coalesce(p.conname, '-') " ++
    "FROM pg_constraint c LEFT JOIN pg_constraint p ON p.oid = c.conparentid WHERE c.conrelid = 'cfk'::regclass AND c.contype = 'f' ORDER BY 1";

/// A foreign key into a partitioned table has a pg_constraint row per
/// partition (addFkRecurseReferenced depth first, CloneFkReferenced on a
/// later partition naming after its parent's clone), named in errors,
/// checked at DETACH and refused as inherited (foreign_key.out).
fn foreignKeyClones() !void {
    reset();
    try run("CREATE TABLE cpk (a int PRIMARY KEY) PARTITION BY RANGE (a)");
    try run("CREATE TABLE cpk1 PARTITION OF cpk FOR VALUES FROM (0) TO (10)");
    try run("CREATE TABLE cpk2 PARTITION OF cpk FOR VALUES FROM (10) TO (20) PARTITION BY RANGE (a)");
    try run("CREATE TABLE cpk21 PARTITION OF cpk2 FOR VALUES FROM (10) TO (15)");
    try run("CREATE TABLE cfk (a int REFERENCES cpk)");
    try expect(clone_rows, "cfk_a_fkey|cpk|-;cfk_a_fkey_1|cpk1|cfk_a_fkey;cfk_a_fkey_2|cpk2|cfk_a_fkey;cfk_a_fkey_3|cpk21|cfk_a_fkey_2");
    try run("CREATE TABLE cpk22 PARTITION OF cpk2 FOR VALUES FROM (15) TO (20)");
    try expect(clone_rows, "cfk_a_fkey|cpk|-;cfk_a_fkey_1|cpk1|cfk_a_fkey;cfk_a_fkey_2|cpk2|cfk_a_fkey;cfk_a_fkey_2_1|cpk22|cfk_a_fkey_2;cfk_a_fkey_3|cpk21|cfk_a_fkey_2");
    try same(try query(&replica, "SELECT count(*) FROM pg_constraint WHERE conname LIKE 'cfk_a_fkey%'"), "5");
    try expect("SELECT pg_describe_object('pg_constraint'::regclass, oid, 0) FROM pg_constraint WHERE conname = 'cfk_a_fkey_1'", "constraint cfk_a_fkey_1 on table cfk");
    try run("INSERT INTO cpk VALUES (1), (12)");
    try run("INSERT INTO cfk VALUES (12)");
    try rejectsSaying("DELETE FROM cpk WHERE a = 12", error.ForeignKeyViolation, "update or delete on table \"cpk21\" violates foreign key constraint \"cfk_a_fkey_3\" on table \"cfk\"",
        "Key (a)=(12) is still referenced from table \"cfk\".", "SELECT count(*) FROM cpk", "2");
    try rejectsSaying("ALTER TABLE cpk2 DETACH PARTITION cpk21", error.ForeignKeyViolation, "removing partition \"cpk21\" violates foreign key constraint \"cfk_a_fkey_3\"",
        "Key (a)=(12) is still referenced from table \"cfk\".", "SELECT relispartition FROM pg_class WHERE relname = 'cpk21'", "t");
    try rejectsSaying("ALTER TABLE cfk DROP CONSTRAINT cfk_a_fkey_1", error.InvalidTableDefinition, "cannot drop inherited constraint \"cfk_a_fkey_1\" of relation \"cfk\"", null,
        "SELECT count(*) FROM pg_constraint WHERE conname = 'cfk_a_fkey_1'", "1");
    try rejectsSaying("ALTER TABLE cfk ALTER CONSTRAINT cfk_a_fkey_1 DEFERRABLE", error.ObjectNotInPrerequisiteState, "cannot alter constraint \"cfk_a_fkey_1\" on relation \"cfk\"",
        "Constraint \"cfk_a_fkey_1\" is derived from constraint \"cfk_a_fkey\" of relation \"cfk\".", "SELECT condeferrable FROM pg_constraint WHERE conname = 'cfk_a_fkey'", "f");
    // Unreferenced rows: DETACH drops the partition's clones.
    try run("ALTER TABLE cpk DETACH PARTITION cpk1");
    try expect(clone_rows, "cfk_a_fkey|cpk|-;cfk_a_fkey_2|cpk2|cfk_a_fkey;cfk_a_fkey_2_1|cpk22|cfk_a_fkey_2;cfk_a_fkey_3|cpk21|cfk_a_fkey_2");
    try run("DROP TABLE cfk");
    try expect("SELECT count(*) FROM pg_constraint WHERE conname LIKE 'cfk_a_fkey%'", "0");
    try same(try query(&replica, "SELECT count(*) FROM pg_constraint WHERE conname LIKE 'cfk_a_fkey%'"), "0");
    try concurrentForeignKeyClones();
}

/// Another session's DDL leaves the clones of a foreign key still open, or
/// committed after its snapshot, to the transaction that added the key.
fn concurrentForeignKeyClones() !void {
    const count = "SELECT count(*), count(DISTINCT conname) FROM pg_constraint WHERE conname LIKE 'ofk%'";
    reset();
    try run("CREATE TABLE opk (a int PRIMARY KEY) PARTITION BY RANGE (a)");
    try run("CREATE TABLE opk1 PARTITION OF opk FOR VALUES FROM (0) TO (10)");
    try run("CREATE TABLE opk2 PARTITION OF opk FOR VALUES FROM (10) TO (20)");
    try run("CREATE TABLE ofk (a int)");
    var result: DB.Result = .{};
    const old = try db.begin();
    try db.beginModes(old, .{ .isolation = .repeatable_read });
    try db.statement(old, "SELECT count(*) FROM opk", &result, .{});
    const adding = try db.begin();
    try db.statement(adding, "ALTER TABLE ofk ADD CONSTRAINT ofk_open FOREIGN KEY (a) REFERENCES opk", &result, .{});
    try db.execute("CREATE TABLE beside (a int)", &result);
    db.publishCommit(adding);
    try expect(count, "3|3");
    try db.statement(old, "CREATE TABLE later (a int)", &result, .{});
    db.publishCommit(old);
    try expect(count, "3|3");
    try db.execute("ALTER TABLE ofk DROP CONSTRAINT ofk_open", &result);
    try expect(count, "0|0");
    reset();
}

/// ADD COLUMN with a volatile default rewrites the table and evaluates the
/// default once per row (ATExecAddColumn; fast_default.out).
fn volatileAddDefault() !void {
    reset();
    try run("CREATE TABLE vd (a int)");
    try run("INSERT INTO vd VALUES (1), (2), (3)");
    try run("ALTER TABLE vd ADD COLUMN r float8 DEFAULT random()");
    try expect("SELECT count(DISTINCT r), count(r) FROM vd", "3|3");
    // (clock_timestamp() takes the same path; this contract runs without a
    // clock.)
    try sameState(&.{"SELECT a, r FROM vd ORDER BY a"});
}

/// create_as_target's OptWith and WITH OIDS (create_table.out).
fn createTableWith() !void {
    reset();
    try rejectsSaying("CREATE TABLE tas_case WITH (\"Fillfactor\" = 10) AS SELECT 1 a", error.InvalidParameterValue, "unrecognized parameter \"Fillfactor\"", null,
        "SELECT count(*) FROM pg_class WHERE relname = 'tas_case'", "0");
    try run("CREATE TABLE tas_ok WITH (fillfactor = 70) AS SELECT 1 a");
    try expect("SELECT reloptions::text FROM pg_class WHERE relname = 'tas_ok'", "{fillfactor=70}");
    try rejectsAt("CREATE TABLE withoid() WITH OIDS", error.Syntax, 29);
}

// ---- several actions with identity / PRIMARY KEY in a family (round 7) -------

fn multiActionKeys() !void {
    reset();
    try run("CREATE TABLE ma(f1 int)");
    try run("ALTER TABLE ma ADD COLUMN f2 int NOT NULL, ALTER COLUMN f2 ADD GENERATED ALWAYS AS IDENTITY");
    try run("ALTER TABLE ma ADD COLUMN f4 int");
    try run("ALTER TABLE ma ALTER COLUMN f4 SET NOT NULL, ALTER COLUMN f4 ADD GENERATED ALWAYS AS IDENTITY, ALTER COLUMN f4 SET DATA TYPE bigint");
    try run("INSERT INTO ma(f1) VALUES (0), (1)");
    try expect("SELECT f1, f2, f4 FROM ma ORDER BY f1", "0|1|1;1|2|2");
    try expect("SELECT format_type(s.seqtypid, NULL) FROM pg_sequence s JOIN pg_class c ON c.oid = s.seqrelid WHERE c.relname = 'ma_f4_seq'", "bigint");
    // A parent's key: its children's key columns become NOT NULL.
    try run("CREATE TABLE pk_parent(a int, b int)");
    try run("CREATE TABLE pk_child() INHERITS (pk_parent)");
    try run("INSERT INTO pk_parent VALUES (1, 1)");
    try run("ALTER TABLE pk_parent ADD PRIMARY KEY (b)");
    try expect("SELECT attnotnull FROM pg_attribute WHERE attrelid = 'pk_parent'::regclass AND attname = 'b'", "t");
    try expect("SELECT attnotnull FROM pg_attribute WHERE attrelid = 'pk_child'::regclass AND attname = 'b'", "t");
    try rejects("INSERT INTO pk_parent VALUES (2, 1)", error.PrimaryKeyViolation, "SELECT count(*) FROM pk_parent", "1");
    // ADD COLUMN ... PRIMARY KEY on a keyed table (alter_table.out).
    try run("CREATE TABLE apk (test int)");
    try run("INSERT INTO apk (test) VALUES (0)");
    try run("ALTER TABLE apk ADD PRIMARY KEY (test)");
    try rejectsSaying("ALTER TABLE apk ADD COLUMN test3 int PRIMARY KEY", error.InvalidTableDefinition, "multiple primary keys for table \"apk\" are not allowed", null,
        "SELECT count(*) FROM pg_attribute WHERE attrelid = 'apk'::regclass AND attname = 'test3'", "0");
    // ADD PRIMARY KEY with NOT NULL changes (alter_table.out atacc1).
    try run("CREATE TABLE apk3 (a int NOT NULL, CHECK (a IS NOT NULL))");
    try run("ALTER TABLE apk3 ALTER a DROP NOT NULL, ADD CONSTRAINT apk3_pk PRIMARY KEY (a)");
    try expect("SELECT string_agg(attname || ':' || attnotnull::text, ',' ORDER BY attnum) FROM pg_attribute WHERE attrelid = 'apk3'::regclass AND attnum > 0", "a:true");
    try run("CREATE TABLE apk4 (id int CONSTRAINT apk4_id_nn NOT NULL)");
    try run("ALTER TABLE apk4 DROP CONSTRAINT apk4_id_nn, ADD PRIMARY KEY (id)");
    try expect("SELECT conname, contype FROM pg_constraint WHERE conrelid = 'apk4'::regclass ORDER BY 1", "apk4_id_not_null|n;apk4_pkey|p");
    try sameState(&.{ "SELECT f1, f2, f4 FROM ma ORDER BY f1", "SELECT * FROM pk_parent ORDER BY b", "SELECT * FROM apk", "SELECT conname FROM pg_constraint WHERE conrelid = 'apk3'::regclass ORDER BY 1" });
}

// ---- ADD COLUMN ... SERIAL / PRIMARY KEY on keyless tables (round 15) -------

fn addColumnSerialAndKeys() !void {
    reset();
    // SERIAL (transformColumnDefinition): an owned sequence, a nextval
    // DEFAULT and NOT NULL; existing rows take the sequence's values.
    try run("CREATE TABLE acs(c1 int)");
    try run("INSERT INTO acs VALUES (10), (20)");
    try run("ALTER TABLE acs ADD COLUMN c5 SERIAL CHECK (c5 > 0)");
    try expect("SELECT c1, c5 FROM acs ORDER BY c1", "10|1;20|2");
    try expect("SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid = 'acs'::regclass", "nextval('acs_c5_seq'::regclass)");
    try expect("SELECT attnotnull FROM pg_attribute WHERE attrelid = 'acs'::regclass AND attname = 'c5'", "t");
    try expect("SELECT pg_get_serial_sequence('acs', 'c5')", "public.acs_c5_seq");
    try run("INSERT INTO acs(c1) VALUES (30)");
    try expect("SELECT c5 FROM acs WHERE c1 = 30", "3");
    // ATExecAddColumn: IF NOT EXISTS skips the column's own constraints.
    try run("ALTER TABLE acs ADD COLUMN IF NOT EXISTS c5 SERIAL CHECK (c5 > 10)");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'acs'::regclass AND contype = 'c' ORDER BY 1", "acs_c5_check");
    // ADD COLUMN ... PRIMARY KEY on a keyless table (alter_table.out atacc1).
    try run("CREATE TABLE akl (test int)");
    try run("INSERT INTO akl (test) VALUES (0)");
    try rejectsSaying("ALTER TABLE akl ADD COLUMN test2 int PRIMARY KEY", error.NotNullViolation, "column \"test2\" of relation \"akl\" contains null values", null,
        "SELECT count(*) FROM pg_attribute WHERE attrelid = 'akl'::regclass AND attname = 'test2'", "0");
    try run("ALTER TABLE akl ADD COLUMN test2 int DEFAULT 0 PRIMARY KEY");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'akl'::regclass AND contype = 'p'", "akl_pkey");
    try rejects("INSERT INTO akl VALUES (1, 0)", error.PrimaryKeyViolation, "SELECT count(*) FROM akl", "1");
    // A NOT NULL column replaced in the same ALTER as the new key.
    try run("CREATE TABLE akn (id int NOT NULL)");
    try run("ALTER TABLE akn DROP COLUMN id, ADD COLUMN id int, ADD PRIMARY KEY (id)");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'akn'::regclass AND contype = 'p'", "akn_pkey");
    try run("INSERT INTO akn VALUES (1)");
    // ADD COLUMN with a key over it and an existing column.
    try run("CREATE TABLE akc (a int)");
    try run("INSERT INTO akc VALUES (1), (2)");
    try run("ALTER TABLE akc ADD COLUMN c int DEFAULT 7, ADD PRIMARY KEY (a, c)");
    try expect("SELECT a, c FROM akc ORDER BY a", "1|7;2|7");
    try rejects("INSERT INTO akc VALUES (1, 7)", error.PrimaryKeyViolation, "SELECT count(*) FROM akc", "2");
    // ADD PRIMARY KEY with a FOREIGN KEY referencing it (ataddindex).
    try run("CREATE TABLE akf (id int, ref_id int)");
    try run("ALTER TABLE akf ADD PRIMARY KEY (id), ADD FOREIGN KEY (ref_id) REFERENCES akf");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'akf'::regclass AND contype IN ('p', 'f') ORDER BY 1", "akf_pkey;akf_ref_id_fkey");
    try run("INSERT INTO akf VALUES (1, 1)");
    try rejects("INSERT INTO akf VALUES (2, 3)", error.ForeignKeyViolation, "SELECT count(*) FROM akf", "1");
    try sameState(&.{ "SELECT c1, c5 FROM acs ORDER BY c1", "SELECT * FROM akl", "SELECT * FROM akn", "SELECT a, c FROM akc ORDER BY a", "SELECT * FROM akf",
        "SELECT conname FROM pg_constraint WHERE conrelid IN ('acs'::regclass, 'akl'::regclass, 'akn'::regclass, 'akc'::regclass, 'akf'::regclass) ORDER BY 1" });
}

// ---- a first PRIMARY KEY with a rewrite of the table (round 23) --------------

fn keyWithRewrite() !void {
    reset();
    // A volatile default computes every row (alter_table.out, bug #15580).
    try run("CREATE TABLE kvd (a int)");
    try run("INSERT INTO kvd VALUES (1), (2)");
    try run("ALTER TABLE kvd ADD COLUMN b float8 NOT NULL DEFAULT random(), ADD PRIMARY KEY (a)");
    try expect("SELECT count(b), count(DISTINCT b) FROM kvd", "2|2");
    try expect("SELECT conname, contype FROM pg_constraint WHERE conrelid = 'kvd'::regclass ORDER BY 1", "kvd_a_not_null|n;kvd_b_not_null|n;kvd_pkey|p");
    try rejects("INSERT INTO kvd VALUES (2, 0)", error.PrimaryKeyViolation, "SELECT count(*) FROM kvd", "2");
    try run("INSERT INTO kvd VALUES (3, 0)");
    try expect("SELECT b FROM kvd WHERE a = 3", "0");
    // The rows are checked: duplicates and NULLs refuse the statement.
    try run("CREATE TABLE kvx (a int)");
    try run("INSERT INTO kvx VALUES (1), (1)");
    const columns = "SELECT count(*) FROM information_schema.columns WHERE table_name = 'kvx'";
    try rejectsSaying("ALTER TABLE kvx ADD COLUMN b float8 DEFAULT random(), ADD PRIMARY KEY (a)", error.PrimaryKeyViolation, "could not create unique index \"kvx_pkey\"", "Key (a)=(1) is duplicated.", columns, "1");
    try run("UPDATE kvx SET a = NULL");
    try rejectsSaying("ALTER TABLE kvx ADD COLUMN b float8 DEFAULT random(), ADD PRIMARY KEY (a)", error.NotNullViolation, "column \"a\" of relation \"kvx\" contains null values", null, columns, "1");
    // A key of the column the statement fills.
    try run("CREATE TABLE kse (v text)");
    try run("INSERT INTO kse VALUES ('x'), ('y')");
    try run("ALTER TABLE kse ADD COLUMN id serial PRIMARY KEY");
    try run("INSERT INTO kse VALUES ('z')");
    try expect("SELECT id, v FROM kse ORDER BY id", "1|x;2|y;3|z");
    try expect("SELECT v FROM kse WHERE id = 2", "y");
    // PRIMARY KEY USING INDEX and a new type of its column (ataddindex).
    try run("CREATE TABLE kui (f1 int)");
    try run("INSERT INTO kui VALUES (42), (43)");
    try run("CREATE UNIQUE INDEX kui0 ON kui(f1)");
    try run("ALTER TABLE kui ADD PRIMARY KEY USING INDEX kui0, ALTER f1 TYPE bigint");
    try expect("SELECT pg_typeof(f1), f1 FROM kui ORDER BY f1", "bigint|42;bigint|43");
    try expect("SELECT conname, contype FROM pg_constraint WHERE conrelid = 'kui'::regclass ORDER BY 1", "kui0|p;kui_f1_not_null|n");
    try expect("SELECT pg_get_indexdef('kui0'::regclass)", "CREATE UNIQUE INDEX kui0 ON public.kui USING btree (f1)");
    try rejects("INSERT INTO kui VALUES (43)", error.PrimaryKeyViolation, "SELECT count(*) FROM kui", "2");
    try expect("SELECT f1 FROM kui WHERE f1 = 43", "43");
    // The type change first, and values it makes equal.
    try run("CREATE TABLE kut (a numeric, b int)");
    try run("INSERT INTO kut VALUES (1.2, 1), (1.4, 2)");
    try rejectsSaying("ALTER TABLE kut ALTER a TYPE int, ADD PRIMARY KEY (a)", error.PrimaryKeyViolation, "could not create unique index \"kut_pkey\"", "Key (a)=(1) is duplicated.", "SELECT a FROM kut ORDER BY b", "1.2;1.4");
    try run("ALTER TABLE kut ALTER a TYPE int, ADD PRIMARY KEY (a, b)");
    try expect("SELECT a, b FROM kut ORDER BY b", "1|1;1|2");
    try rejects("INSERT INTO kut VALUES (1, 2)", error.PrimaryKeyViolation, "SELECT count(*) FROM kut", "2");
    try sameState(&.{ "SELECT a, b FROM kvd ORDER BY a", "SELECT b FROM kvd WHERE a = 3", "SELECT id, v FROM kse ORDER BY id", "SELECT v FROM kse WHERE id = 2",
        "SELECT f1, pg_typeof(f1) FROM kui ORDER BY f1", "SELECT f1 FROM kui WHERE f1 = 43", "SELECT a, b FROM kut ORDER BY b",
        "SELECT conname, contype FROM pg_constraint WHERE conrelid IN ('kvd'::regclass, 'kse'::regclass, 'kui'::regclass, 'kut'::regclass) ORDER BY 1" });
}

// ---- CREATE TABLE odds and ends (round 7) ------------------------------------

fn createTableOdds() !void {
    reset();
    try run("CREATE TABLE l1(a int DEFAULT 1, b text)");
    try run("CREATE TABLE l2(c int, d int)");
    try run("CREATE TABLE l12(x int, LIKE l1 INCLUDING DEFAULTS, y int, LIKE l2)");
    try expect("SELECT string_agg(attname, ',' ORDER BY attnum) FROM pg_attribute WHERE attrelid = 'l12'::regclass AND attnum > 0", "x,a,b,y,c,d");
    try run("INSERT INTO l12(x) VALUES (0)");
    try expect("SELECT a FROM l12", "1");
    try run("CREATE SEQUENCE lseq");
    try rejectsSaying("CREATE TABLE l3(LIKE lseq)", error.WrongObjectType, "relation \"lseq\" is invalid in LIKE clause", "This operation is not supported for sequences.", "SELECT count(*) FROM pg_class WHERE relname = 'l3'", "0");
    try rejectsSaying("CREATE TABLE l3(i int UNIQUE NOT ENFORCED)", error.Syntax, "misplaced NOT ENFORCED clause", null, "SELECT count(*) FROM pg_class WHERE relname = 'l3'", "0");
    // Generated columns through inheritance (MergeAttributes).
    try run("CREATE TABLE gp(a int, b int GENERATED ALWAYS AS (a * 2) STORED)");
    try run("CREATE TABLE gn(a int, b int)");
    try rejectsSaying("CREATE TABLE gc(b int GENERATED ALWAYS AS (a * 3) STORED) INHERITS (gn)", error.InvalidColumnDefinition, "child column \"b\" specifies generation expression", "A child table column cannot be generated unless its parent column is.", "SELECT count(*) FROM pg_class WHERE relname = 'gc'", "0");
    try rejectsSaying("CREATE TABLE gc(b int DEFAULT 10) INHERITS (gp)", error.InvalidColumnDefinition, "column \"b\" inherits from generated column but specifies default", null, "SELECT count(*) FROM pg_class WHERE relname = 'gc'", "0");
    try rejectsSaying("CREATE TABLE gc(b int GENERATED ALWAYS AS (a * 3) VIRTUAL) INHERITS (gp)", error.InvalidColumnDefinition, "column \"b\" inherits from generated column of different kind", "Parent column is STORED, child column is VIRTUAL.", "SELECT count(*) FROM pg_class WHERE relname = 'gc'", "0");
    try rejectsSaying("CREATE TABLE gc() INHERITS (gp, gn)", error.TypeMismatch, "inherited column \"b\" has a generation conflict", null, "SELECT count(*) FROM pg_class WHERE relname = 'gc'", "0");
    try run("CREATE TABLE gc(b int GENERATED ALWAYS AS (a * 3) STORED) INHERITS (gp)");
    try run("INSERT INTO gc(a) VALUES (5)");
    try expect("SELECT b FROM gc", "15");
    try run("CREATE TABLE gx(a int, b int)");
    try rejectsSaying("ALTER TABLE gx INHERIT gp", error.TypeMismatch, "column \"b\" in child table must be a generated column", null, "SELECT count(*) FROM pg_inherits WHERE inhrelid = 'gx'::regclass", "0");
    // A constraint's index goes with its constraint.
    try run("CREATE TABLE ux(a int CONSTRAINT ux_a_key UNIQUE)");
    try rejectsSaying("DROP INDEX ux_a_key", error.DependentObjects, "cannot drop index ux_a_key because constraint ux_a_key on table ux requires it", "You can drop constraint ux_a_key on table ux instead.", "SELECT count(*) FROM pg_constraint WHERE conname = 'ux_a_key'", "1");
    try sameState(&.{ "SELECT * FROM l12", "SELECT a, b FROM gc" });
}

// ---- column options and constraint timing ------------------------------------

fn columnOptionsAndTiming() !void {
    reset();
    try run("CREATE TABLE u(a INT, b TEXT)");
    // Accepted and stored nowhere (no change record), as PostgreSQL's
    // checks require (42703, 22023, 42804).
    try quiet("ALTER TABLE u ALTER COLUMN b SET STATISTICS 100");
    try quiet("ALTER TABLE u ALTER COLUMN b SET STATISTICS 20000");
    try run("ALTER TABLE u ALTER COLUMN b SET COMPRESSION pglz");
    try expect("SELECT attcompression FROM pg_attribute WHERE attrelid = 'u'::regclass AND attname = 'b'", "p");
    try run("ALTER TABLE u ALTER COLUMN b SET COMPRESSION lz4, ALTER COLUMN b SET COMPRESSION default");
    try expect("SELECT attcompression = '' FROM pg_attribute WHERE attrelid = 'u'::regclass AND attname = 'b'", "t");
    // SET STORAGE is kept (attstorage; DEFAULT is the type's own), and
    // an index column shows its table column's.
    const storage = "SELECT attname, attstorage FROM pg_attribute WHERE attrelid = 'u'::regclass AND attnum > 0 ORDER BY attnum";
    try run("ALTER TABLE u ALTER COLUMN b SET STORAGE EXTERNAL");
    try run("ALTER TABLE u ALTER COLUMN a SET STORAGE PLAIN");
    try expect(storage, "a|p;b|e");
    try run("CREATE INDEX u_b ON u(b)");
    try expect("SELECT attstorage FROM pg_attribute WHERE attrelid = 'u_b'::regclass", "e");
    try run("ALTER TABLE u ALTER COLUMN b SET STORAGE DEFAULT");
    try expect(storage, "a|p;b|x");
    try run("ALTER TABLE u ALTER COLUMN b SET STORAGE MAIN");
    // CREATE TABLE ... STORAGE, LIKE INCLUDING STORAGE and inheritance
    // (MergeAttributes), with their conflicts (42804).
    try run("CREATE TABLE us(a TEXT STORAGE EXTERNAL, b TEXT)");
    try expect("SELECT attname, attstorage FROM pg_attribute WHERE attrelid = 'us'::regclass AND attnum > 0 ORDER BY attnum", "a|e;b|x");
    try run("CREATE TABLE ul(LIKE u INCLUDING STORAGE)");
    try expect("SELECT attname, attstorage FROM pg_attribute WHERE attrelid = 'ul'::regclass AND attnum > 0 ORDER BY attnum", "a|p;b|m");
    try run("CREATE TABLE ui() INHERITS (u)");
    try expect("SELECT attname, attstorage FROM pg_attribute WHERE attrelid = 'ui'::regclass AND attnum > 0 ORDER BY attnum", "a|p;b|m");
    try run("CREATE TABLE ux2(a INT, b TEXT)");
    try rejectsSaying("CREATE TABLE ue() INHERITS (u, ux2)", error.TypeMismatch, "inherited column \"b\" has a storage parameter conflict", "MAIN versus EXTENDED", "SELECT count(*) FROM pg_class WHERE relname = 'ue'", "0");
    try rejectsSaying("CREATE TABLE ue(LIKE ux2 INCLUDING STORAGE) INHERITS (u)", error.TypeMismatch, "column \"b\" has a storage parameter conflict", "MAIN versus EXTENDED", "SELECT count(*) FROM pg_class WHERE relname = 'ue'", "0");
    // A PRIMARY KEY column's NOT NULL is inheritable (42601).
    try rejectsSaying("CREATE TABLE unn(a int, PRIMARY KEY (a), NOT NULL a NO INHERIT)", error.Syntax, "conflicting NO INHERIT declaration for not-null constraint on column \"a\"", null, "SELECT count(*) FROM pg_class WHERE relname = 'unn'", "0");
    // SET SCHEMA to the table's own schema moves nothing (a table that
    // owns a sequence too).
    try run("CREATE TABLE usq(id serial)");
    try run("ALTER TABLE usq SET SCHEMA public");
    try run("INSERT INTO usq DEFAULT VALUES");
    try expect("SELECT n.nspname, u.id FROM usq u, pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relname = 'usq'", "public|1");
    // AlterTableNamespace moves the owned sequence too (AlterSeqNamespaces;
    // op 167 replays it), and the default names it there.
    const usq_place = "SELECT c.relname, n.nspname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relname IN ('usq', 'usq_id_seq') ORDER BY 1";
    try run("CREATE SCHEMA usqs");
    try run("ALTER TABLE usq SET SCHEMA usqs");
    try expect(usq_place, "usq|usqs;usq_id_seq|usqs");
    try run("INSERT INTO usqs.usq DEFAULT VALUES");
    try expect("SELECT id FROM usqs.usq ORDER BY id", "1;2");
    try expect("SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid = 'usqs.usq'::regclass", "nextval('usqs.usq_id_seq'::regclass)");
    try sameState(&.{ usq_place, "SELECT id FROM usqs.usq ORDER BY id" });
    try run("ALTER TABLE usqs.usq SET SCHEMA public");
    try expect(usq_place, "usq|public;usq_id_seq|public");
    try run("INSERT INTO usq DEFAULT VALUES");
    try expect("SELECT id FROM usq ORDER BY id", "1;2;3");
    try run("DROP SCHEMA usqs");
    try sameState(&.{ usq_place, "SELECT id FROM usq ORDER BY id" });
    // CheckAttributeType: a composite type's pseudo-type attribute.
    try rejectsSaying("CREATE TYPE upt AS (u unknown)", error.InvalidTableDefinition, "column \"u\" has pseudo-type unknown", null, "SELECT count(*) FROM pg_type WHERE typname = 'upt'", "0");
    try run("ALTER TABLE ul ALTER COLUMN b TYPE varchar");
    try expect("SELECT attstorage FROM pg_attribute WHERE attrelid = 'ul'::regclass AND attname = 'b'", "x");
    try sameState(&.{ storage, "SELECT attrelid::regclass, attname, attstorage FROM pg_attribute WHERE attrelid IN ('us'::regclass, 'ul'::regclass, 'ui'::regclass) AND attnum > 0 ORDER BY 1, 2" });
    try rejects("ALTER TABLE u ALTER COLUMN b SET STATISTICS -2", error.InvalidParameterValue, "SELECT count(*) FROM u", "0");
    try rejects("ALTER TABLE u ALTER COLUMN a SET STORAGE EXTERNAL", error.TypeMismatch, "SELECT count(*) FROM u", "0");
    try rejects("ALTER TABLE u ALTER COLUMN b SET STORAGE fast", error.InvalidParameterValue, "SELECT count(*) FROM u", "0");
    try rejects("ALTER TABLE u ALTER COLUMN b SET COMPRESSION zstd", error.InvalidParameterValue, "SELECT count(*) FROM u", "0");
    try rejects("ALTER TABLE u ALTER COLUMN zz SET STATISTICS 1", error.ColumnNotFound, "SELECT count(*) FROM u", "0");
    // ALTER CONSTRAINT [NOT] DEFERRABLE [INITIALLY ...]: foreign keys only.
    try run("CREATE TABLE p(id INT PRIMARY KEY, c INT CONSTRAINT c_pos CHECK (c > 0))");
    try run("CREATE TABLE f(x INT CONSTRAINT f_fk REFERENCES p)");
    const timing = "SELECT conname, condeferrable, condeferred FROM pg_constraint WHERE conname = 'f_fk'";
    try run("ALTER TABLE f ALTER CONSTRAINT f_fk DEFERRABLE INITIALLY DEFERRED");
    try expect(timing, "f_fk|t|t");
    try run("ALTER TABLE f ALTER CONSTRAINT f_fk NOT DEFERRABLE");
    try expect(timing, "f_fk|f|f");
    try run("ALTER TABLE f ALTER CONSTRAINT f_fk INITIALLY DEFERRED");
    try expect(timing, "f_fk|t|t");
    try run("ALTER TABLE f ALTER CONSTRAINT f_fk DEFERRABLE");
    try expect(timing, "f_fk|t|f");
    try rejects("ALTER TABLE p ALTER CONSTRAINT c_pos DEFERRABLE", error.WrongObjectType, timing, "f_fk|t|f");
    try rejects("ALTER TABLE p ALTER CONSTRAINT p_pkey DEFERRABLE", error.WrongObjectType, timing, "f_fk|t|f");
    try rejects("ALTER TABLE f ALTER CONSTRAINT nope DEFERRABLE", error.UndefinedObject, timing, "f_fk|t|f");
    try rejects("ALTER TABLE f ALTER CONSTRAINT f_fk NOT DEFERRABLE INITIALLY DEFERRED", error.Syntax, timing, "f_fk|t|f");
    // A deferrable key can be deferred: the reference may come later.
    const tx = try db.begin();
    try statement(tx, "SET CONSTRAINTS f_fk DEFERRED");
    try statement(tx, "INSERT INTO f VALUES (1)");
    try statement(tx, "INSERT INTO p VALUES (1, 1)");
    try commit(tx);
    try sameState(&.{ timing, "SELECT * FROM f" });
    // SET CONSTRAINTS on a partitioned table's key defers its partitions'
    // copies too (AfterTriggerSetState; constraints.out parted_uniq_tbl).
    try run("CREATE TABLE pu (i int UNIQUE DEFERRABLE, t text) PARTITION BY RANGE (i)");
    try run("CREATE TABLE pu_1 PARTITION OF pu FOR VALUES FROM (0) TO (10)");
    const later = try db.begin();
    try statement(later, "SET CONSTRAINTS pu_i_key DEFERRED");
    try statement(later, "INSERT INTO pu VALUES (1, 'a')");
    try statement(later, "INSERT INTO pu VALUES (1, 'b')");
    try statement(later, "UPDATE pu SET i = 2 WHERE t = 'b'");
    try commit(later);
    try sameState(&.{"SELECT i, t FROM pu ORDER BY i"});
    try expect("SELECT i, t FROM pu ORDER BY i", "1|a;2|b");
}

// ---- CREATE SCHEMA with schema elements ---------------------------------------

const schema_probes = [_][]const u8{
    "SELECT n.nspname, c.relname, c.relkind FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname LIKE 's%' ORDER BY 1, 2",
    "SELECT nspname FROM pg_namespace WHERE nspname LIKE 's%' ORDER BY 1",
    "SELECT schemaname, viewname, definition FROM pg_views WHERE schemaname LIKE 's%' ORDER BY 1, 2",
};

fn schemaElements() !void {
    reset();
    // F311-01 probe.
    try run("CREATE SCHEMA s");
    try quiet("CREATE SCHEMA IF NOT EXISTS s");
    try rejects("CREATE SCHEMA s", error.DuplicateSchema, schema_probes[1], "s");
    try run("CREATE SCHEMA s2 CREATE TABLE x(a INT) CREATE VIEW y AS SELECT a FROM x");
    try run("INSERT INTO s2.x VALUES (1)");
    try expect("SELECT a FROM s2.y", "1");
    // Views before tables, indexes and sequences: PostgreSQL's order
    // (sequences, tables, views, indexes, triggers, grants).
    try run("CREATE SCHEMA s3 CREATE VIEW v AS SELECT a FROM x CREATE TABLE x(a INT) CREATE INDEX ix ON x(a) CREATE SEQUENCE q");
    try expect(schema_probes[0], "s2|x|r;s2|y|v;s3|ix|i;s3|q|S;s3|v|v;s3|x|r");
    // The view resolved its names in its schema, whatever the search path
    // is later; pg_views shows PostgreSQL 18.7's deparsed text, qualified
    // where the schema is not on the search path (catalog lane, wave 6).
    try expect(schema_probes[2], "s2|y| SELECT a\n   FROM s2.x;;s3|v| SELECT a\n   FROM s3.x;");
    try run("CREATE TABLE x(a INT)");
    try run("INSERT INTO x VALUES (99)");
    try expect("SELECT a FROM s2.y", "1");
    // The search path is the session's again afterwards.
    try expect("SHOW search_path", "\"$user\", public");
    // Tables in statement order: a reference to a later table is 42P01;
    // another schema's name is 42P15; a duplicate is 42P07; CREATE DOMAIN
    // is no schema element (42601); IF NOT EXISTS has none (0A000). Each
    // failure leaves no schema behind.
    try rejects("CREATE SCHEMA s4 CREATE TABLE a(v INT REFERENCES b) CREATE TABLE b(v INT PRIMARY KEY)", error.TableNotFound, schema_probes[1], "s;s2;s3");
    try rejects("CREATE SCHEMA s4 CREATE TABLE other.a(v INT)", error.InvalidSchemaDefinition, schema_probes[1], "s;s2;s3");
    try rejects("CREATE SCHEMA s4 CREATE TABLE a(v INT) CREATE TABLE a(w INT)", error.TableExists, schema_probes[1], "s;s2;s3");
    try rejects("CREATE SCHEMA s4 CREATE DOMAIN d AS INT", error.Syntax, schema_probes[1], "s;s2;s3");
    try rejects("CREATE SCHEMA IF NOT EXISTS s4 CREATE TABLE a(v INT)", error.UnsupportedStatement, schema_probes[1], "s;s2;s3");
    try run("CREATE SCHEMA s4 CREATE TABLE s4.a(v INT PRIMARY KEY) CREATE TABLE b(w INT REFERENCES s4.a(v))");
    try rejects("INSERT INTO s4.b VALUES (1)", error.ForeignKeyViolation, "SELECT count(*) FROM s4.b", "0");
    // Triggers and grants run as their own statements do.
    try run("CREATE FUNCTION tf() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.a := NEW.a + 1; RETURN NEW; END $$");
    try run("CREATE ROLE gr");
    try run("CREATE SCHEMA s5 CREATE TABLE t(a INT) CREATE TRIGGER tr BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION public.tf() GRANT SELECT ON t TO gr");
    try expect("SELECT has_table_privilege('gr', 's5.t', 'SELECT'), has_table_privilege('gr', 's5.t', 'INSERT')", "t|f");
    try run("INSERT INTO s5.t VALUES (1)");
    try expect("SELECT a FROM s5.t", "2");
    try expect("SELECT tgname FROM pg_trigger WHERE tgrelid = 's5.t'::regclass", "tr");
    // A CREATE VIEW outside CREATE SCHEMA qualifies names resolved through
    // a schema other than public as well.
    try run("SET search_path = s4, public");
    try run("CREATE VIEW s4.av AS SELECT v FROM a");
    try run("RESET search_path");
    try expect("SELECT definition FROM pg_views WHERE viewname = 'av'", " SELECT v\n   FROM s4.a;");
    try sameState(&.{ schema_probes[0], schema_probes[1], schema_probes[2], "SELECT a FROM s2.y", "SELECT a FROM s5.t" });
}

// ---- NOT NULL constraints and column collations (definition format 8) ---------

const constraint_probes = [_][]const u8{
    "SELECT conname, contype FROM pg_constraint WHERE conrelid = 't'::regclass ORDER BY conname",
    "SELECT constraint_name, constraint_type FROM information_schema.table_constraints WHERE table_name = 't' ORDER BY 1",
};

const collation_probes = [_][]const u8{
    "SELECT column_name, collation_name FROM information_schema.columns WHERE table_name = 'c' ORDER BY ordinal_position",
    "SELECT attname, attcollation FROM pg_attribute WHERE attrelid = 'c'::regclass AND attnum > 0 ORDER BY attnum",
    "SELECT s FROM c ORDER BY s",
};

fn constraintsAndCollations() !void {
    reset();
    // F491 probe: NOT NULL constraints are pg_constraint rows (contype 'n',
    // a "char"), named or `<table>_<column>_not_null`, primary key columns too.
    try run("CREATE TABLE t(a INT CONSTRAINT a_pos CHECK (a > 0), b INT CONSTRAINT b_nn NOT NULL, CONSTRAINT t_pk PRIMARY KEY (a))");
    try rejects("INSERT INTO t VALUES (-1, 1)", error.CheckViolation, "SELECT count(*) FROM t", "0");
    try rejects("INSERT INTO t VALUES (1, NULL)", error.NotNullViolation, "SELECT count(*) FROM t", "0");
    try expect(constraint_probes[0], "a_pos|c;b_nn|n;t_a_not_null|n;t_pk|p");
    try expect(constraint_probes[1], "a_pos|CHECK;b_nn|CHECK;t_a_not_null|CHECK;t_pk|PRIMARY KEY");
    try run("ALTER TABLE t DROP CONSTRAINT a_pos");
    try run("INSERT INTO t VALUES (-1, 1)");
    try run("ALTER TABLE t RENAME CONSTRAINT t_pk TO t_key");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 't'::regclass AND contype = 'p'", "t_key");
    // Names survive renames of the table and column; SET NOT NULL names
    // the new constraint after the current names.
    try run("ALTER TABLE t RENAME COLUMN b TO bb");
    try run("ALTER TABLE t ALTER COLUMN bb DROP NOT NULL");
    try run("ALTER TABLE t ALTER COLUMN bb SET NOT NULL");
    try expect(constraint_probes[0], "t_a_not_null|n;t_bb_not_null|n;t_key|p");
    try run("ALTER TABLE t RENAME CONSTRAINT t_bb_not_null TO bb_set");
    try rejects("ALTER TABLE t RENAME CONSTRAINT bb_set TO t_key", error.DuplicateObject, constraint_probes[0], "bb_set|n;t_a_not_null|n;t_key|p");
    // A primary key column keeps its NOT NULL (42P16); DROP CONSTRAINT of
    // another one is DROP NOT NULL.
    try rejects("ALTER TABLE t DROP CONSTRAINT t_a_not_null", error.InvalidTableDefinition, constraint_probes[0], "bb_set|n;t_a_not_null|n;t_key|p");
    try run("ALTER TABLE t DROP CONSTRAINT bb_set");
    try run("INSERT INTO t VALUES (2, NULL)");
    try expect(constraint_probes[0], "t_a_not_null|n;t_key|p");
    try expect("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 't_a_not_null'", "NOT NULL a");
    // Inherited and partition NOT NULL constraints keep the parent's name.
    try run("CREATE TABLE m(id INT NOT NULL, v INT)");
    try run("CREATE TABLE mc(v INT NOT NULL) INHERITS (m)");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'mc'::regclass ORDER BY 1", "m_id_not_null;mc_v_not_null");
    try sameState(&constraint_probes);
    try sameState(&.{"SELECT conname, contype FROM pg_constraint WHERE conrelid = 'mc'::regclass ORDER BY 1"});
    // F690 probe: column collations ("C", "POSIX", "default", ucs_basic and
    // the C.utf8 libc collation; code point order like the database's).
    try expect("SELECT 'a' < 'B' COLLATE \"C\", 'a' < 'B' COLLATE \"POSIX\", 'abc' COLLATE \"C\" = 'abc'", "f|f|t");
    try run("CREATE TABLE c(s TEXT COLLATE \"C\", u TEXT, v VARCHAR(3) COLLATE \"C.utf8\", w TEXT COLLATE \"default\", x TEXT COLLATE ucs_basic)");
    try run("INSERT INTO c VALUES ('b', 'b', 'b', 'b', 'b'), ('B', 'B', 'B', 'B', 'B'), ('a', 'a', 'a', 'a', 'a')");
    try expect(collation_probes[2], "B;a;b");
    try expect("SELECT s FROM c ORDER BY s COLLATE \"C\" DESC", "b;a;B");
    try expect(collation_probes[0], "s|C;u|NULL;v|C.utf8;w|NULL;x|ucs_basic");
    try expect(collation_probes[1], "s|950;u|100;v|12359;w|100;x|962");
    // ALTER COLUMN TYPE takes COLLATE, else the new type's default.
    try run("ALTER TABLE c ALTER COLUMN u TYPE VARCHAR(5) COLLATE \"POSIX\"");
    try run("ALTER TABLE c ALTER COLUMN s TYPE VARCHAR(5)");
    try expect(collation_probes[0], "s|NULL;u|POSIX;v|C.utf8;w|NULL;x|ucs_basic");
    try rejects("CREATE TABLE ci(i INT COLLATE \"C\")", error.TypeMismatch, "SELECT count(*) FROM c", "3");
    try rejects("CREATE TABLE ci(i TEXT COLLATE \"nope\")", error.UndefinedObject, "SELECT count(*) FROM c", "3");
    try rejects("ALTER TABLE c ALTER COLUMN w TYPE INT COLLATE \"C\" USING 1", error.TypeMismatch, "SELECT count(*) FROM c", "3");
    // ICU collations are not available here (0A000).
    try rejects("CREATE TABLE ci(i TEXT COLLATE \"unicode\")", error.UnsupportedStatement, "SELECT count(*) FROM c", "3");
    try sameState(&collation_probes);
    // Crafted format-8 definitions: an unknown collation, a collation on
    // an integer column, unknown flags.
    var result: DB.Result = .{};
    var used: usize = 0;
    try db.executeChanges("CREATE TABLE k8(a TEXT COLLATE \"POSIX\")", &result, &record, &used, null, null);
    const good = record[0..used];
    // The extension block ends the record: flags u8 then the OID 951.
    try check(good[good.len - 5] == 1 and good[good.len - 4] == 0xb7 and good[good.len - 3] == 3);
    for ([_]struct { at: usize, value: u8 }{ .{ .at = good.len - 4, .value = 0xb8 }, .{ .at = good.len - 5, .value = 9 }, .{ .at = good.len - 5, .value = 0 }, .{ .at = good.len - 5, .value = 2 } }) |mutation| {
        @memcpy(crafted[0..good.len], good);
        crafted[mutation.at] = mutation.value;
        if (replica.applyChangeRecord(crafted[0..good.len], &scratch)) |_| return error.CraftedRecordAccepted else |err| {
            try check(err == error.InvalidChangeRecord or err == error.ChangeRecordConflict);
        }
    }
    try replica.applyChangeRecord(good, &scratch);
    try sameState(&.{"SELECT attname, attcollation FROM pg_attribute WHERE attrelid = 'k8'::regclass AND attnum > 0"});
}

// ---- Relation settings (tableddl lane) ----------------------------------------

fn relationSettings() !void {
    reset();
    try run("CREATE UNLOGGED TABLE ul(a INT PRIMARY KEY, b TEXT)");
    const persistence = "SELECT relname, relpersistence FROM pg_class WHERE relname IN ('ul', 'ul_pkey', 'lg') ORDER BY 1";
    try expect(persistence, "ul|u;ul_pkey|u");
    try sameState(&.{persistence});
    try run("ALTER TABLE ul SET LOGGED");
    try expect(persistence, "ul|p;ul_pkey|p");
    try run("ALTER TABLE ul SET UNLOGGED");
    try run("CREATE TABLE lg(x INT REFERENCES ul)");
    try run("ALTER TABLE ul SET LOGGED");
    try rejects("ALTER TABLE ul SET UNLOGGED", error.InvalidTableDefinition, persistence, "lg|p;ul|p;ul_pkey|p");
    // Storage parameters: SET merges, RESET removes, both validated.
    const options = "SELECT reloptions FROM pg_class WHERE relname = 'ul'";
    try run("ALTER TABLE ul SET (fillfactor = 50, autovacuum_enabled = false)");
    try expect(options, "{fillfactor=50,autovacuum_enabled=false}");
    try run("ALTER TABLE ul SET (fillfactor = 70)");
    try expect(options, "{fillfactor=70,autovacuum_enabled=false}");
    try rejects("ALTER TABLE ul SET (security_barrier = off)", error.InvalidParameterValue, options, "{fillfactor=70,autovacuum_enabled=false}");
    try rejects("ALTER TABLE ul SET (fillfactor = 5)", error.InvalidParameterValue, options, "{fillfactor=70,autovacuum_enabled=false}");
    try run("ALTER TABLE ul RESET (fillfactor)");
    try expect(options, "{autovacuum_enabled=false}");
    try sameState(&.{ options, persistence });
    try run("ALTER TABLE ul RESET (autovacuum_enabled)");
    try expect(options, "NULL");
    try sameState(&.{options});
    // Rolled back with its transaction.
    const tx = try db.begin();
    try statement(tx, "ALTER TABLE ul SET (fillfactor = 20)");
    try same(try rows(tx, options), "{fillfactor=20}");
    db.abort(tx);
    try expect(options, "NULL");
    // CLUSTER ON and REPLICA IDENTITY.
    try run("CREATE INDEX ul_b ON ul(b)");
    const clustered = "SELECT c.relname, i.indisclustered, i.indisreplident FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE i.indrelid = 'ul'::regclass ORDER BY 1";
    try run("ALTER TABLE ul CLUSTER ON ul_b");
    try expect(clustered, "ul_b|t|f;ul_pkey|f|f");
    try run("ALTER TABLE ul SET WITHOUT CLUSTER, REPLICA IDENTITY USING INDEX ul_pkey");
    try expect(clustered, "ul_b|f|f;ul_pkey|f|t");
    try expect("SELECT relreplident FROM pg_class WHERE relname = 'ul'", "i");
    try rejects("ALTER TABLE ul REPLICA IDENTITY USING INDEX ul_b", error.WrongObjectType, clustered, "ul_b|f|f;ul_pkey|f|t");
    try rejects("ALTER TABLE ul CLUSTER ON nope", error.UndefinedObject, clustered, "ul_b|f|f;ul_pkey|f|t");
    try run("ALTER TABLE ul REPLICA IDENTITY FULL, SET WITHOUT OIDS");
    try expect("SELECT relreplident FROM pg_class WHERE relname = 'ul'", "f");
    try sameState(&.{ clustered, "SELECT relreplident FROM pg_class WHERE relname = 'ul'" });
    // Attribute options follow their column.
    const attoptions = "SELECT attname, attoptions FROM pg_attribute WHERE attrelid = 'ul'::regclass AND attnum > 0 ORDER BY attnum";
    try run("ALTER TABLE ul ALTER COLUMN b SET (n_distinct = 5, pg_attver = '0/1')");
    try expect(attoptions, "a|NULL;b|{n_distinct=5}");
    try rejects("ALTER TABLE ul ALTER COLUMN b SET (x.n_distinct = 1)", error.InvalidParameterValue, attoptions, "a|NULL;b|{n_distinct=5}");
    try rejects("ALTER TABLE ul ALTER COLUMN b SET (nope = 1)", error.InvalidParameterValue, attoptions, "a|NULL;b|{n_distinct=5}");
    try run("ALTER TABLE ul ADD COLUMN c INT");
    try run("ALTER TABLE ul DROP COLUMN a CASCADE");
    try expect(attoptions, "........pg.dropped.1........|NULL;b|{n_distinct=5};c|NULL");
    try sameState(&.{attoptions});
    try run("ALTER TABLE ul ALTER COLUMN b RESET (n_distinct)");
    try expect(attoptions, "........pg.dropped.1........|NULL;b|NULL;c|NULL");
    // Partitioned tables have no storage of their own.
    try run("CREATE TABLE pt(a INT) PARTITION BY RANGE (a)");
    try rejects("ALTER TABLE pt SET LOGGED", error.WrongObjectType, options, "NULL");
    try rejects("ALTER TABLE pt SET (fillfactor = 50)", error.WrongObjectType, options, "NULL");
    try rejects("CREATE UNLOGGED TABLE pu(a INT) PARTITION BY RANGE (a)", error.UnsupportedStatement, options, "NULL");
}

// ---- WITHOUT OVERLAPS keys (tableddl lane) -----------------------------------

fn withoutOverlaps() !void {
    reset();
    const probe = "SELECT count(*) FROM pg_class WHERE relname LIKE 'tr%'";
    try rejects("CREATE TABLE tr(v daterange, CONSTRAINT tr_pk PRIMARY KEY (v WITHOUT OVERLAPS))", error.Syntax, probe, "0");
    try rejects("CREATE TABLE tr(id int4range, v TEXT, CONSTRAINT tr_pk PRIMARY KEY (id, v WITHOUT OVERLAPS))", error.TypeMismatch, probe, "0");
    try rejects("CREATE TABLE tr(id INT, v int4range, CONSTRAINT tr_pk PRIMARY KEY (id, v WITHOUT OVERLAPS))", error.UndefinedObject, probe, "0");
    // transformIndexConstraint: positioned at the CONSTRAINT keyword in
    // CREATE TABLE (without_overlaps.out LINE 3/4 pointers).
    try rejectsAt("CREATE TABLE tr(id int4range, v TEXT, CONSTRAINT tr_pk PRIMARY KEY (id, v WITHOUT OVERLAPS))", error.TypeMismatch, "CREATE TABLE tr(id int4range, v TEXT, ".len + 1);
    try rejectsAt("CREATE TABLE tr(id int4range, CONSTRAINT tr_pk PRIMARY KEY (id, valid_at WITHOUT OVERLAPS))", error.ColumnNotFound, "CREATE TABLE tr(id int4range, ".len + 1);
    try rejectsAt("CREATE TABLE tr(id int4range, CONSTRAINT tr_uq UNIQUE (id) INCLUDE (nope))", error.ColumnNotFound, "CREATE TABLE tr(id int4range, ".len + 1);
    try run("CREATE TABLE tr(id int4range, v int4range, CONSTRAINT tr_pk PRIMARY KEY (id, v WITHOUT OVERLAPS))");
    // ALTER TABLE leaves a missing key column to DefineIndex: no position.
    try rejectsAt("ALTER TABLE tr ADD CONSTRAINT tr_nope UNIQUE (nope)", error.ColumnNotFound, 0);
    const definition = "SELECT contype, conperiod, pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'tr_pk'";
    try expect(definition, "p|t|PRIMARY KEY (id, v WITHOUT OVERLAPS)");
    try expect("SELECT attname, attnotnull FROM pg_attribute WHERE attrelid = 'tr'::regclass AND attnum > 0 ORDER BY attnum", "id|t;v|t");
    try expect("SELECT i.indisunique, i.indisprimary, i.indisexclusion, pg_get_indexdef(i.indexrelid) FROM pg_index i WHERE i.indrelid = 'tr'::regclass",
        "t|t|t|CREATE UNIQUE INDEX tr_pk ON public.tr USING gist (id, v)");
    try run("INSERT INTO tr VALUES ('[1,2)', '[1,5)'), ('[1,2)', '[5,9)'), ('[2,3)', '[1,5)')");
    const rows_probe = "SELECT count(*) FROM tr";
    try rejects("INSERT INTO tr VALUES ('[1,2)', '[4,6)')", error.ExclusionViolation, rows_probe, "3");
    try rejects("INSERT INTO tr VALUES ('[3,4)', 'empty')", error.CheckViolation, rows_probe, "3");
    try rejects("INSERT INTO tr VALUES ('[3,4)', NULL)", error.NotNullViolation, rows_probe, "3");
    try sameState(&.{ definition, "SELECT * FROM tr ORDER BY 1, 2" });
    // ADD CONSTRAINT over existing rows.
    try run("CREATE TABLE tr2(id int4range, v int4range)");
    try run("INSERT INTO tr2 VALUES ('[1,2)', '[1,5)'), ('[1,2)', '[3,9)')");
    try rejects("ALTER TABLE tr2 ADD CONSTRAINT tr2_uq UNIQUE (id, v WITHOUT OVERLAPS)", error.ExclusionViolation, "SELECT count(*) FROM pg_constraint WHERE conname = 'tr2_uq'", "0");
    try run("DELETE FROM tr2 WHERE v = '[3,9)'");
    try run("ALTER TABLE tr2 ADD CONSTRAINT tr2_uq UNIQUE (id, v WITHOUT OVERLAPS)");
    try expect("SELECT contype, pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'tr2_uq'", "u|UNIQUE (id, v WITHOUT OVERLAPS)");
    try sameState(&.{"SELECT contype, conperiod FROM pg_constraint WHERE conname = 'tr2_uq'"});
    // Temporal foreign keys: the referenced rows together cover the period.
    try run("CREATE TABLE tf(id int4range, v int4range, pid int4range, CONSTRAINT tf_fk FOREIGN KEY (pid, PERIOD v) REFERENCES tr (id, PERIOD v))");
    try expect("SELECT contype, conperiod, pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'tf_fk'", "f|t|FOREIGN KEY (pid, PERIOD v) REFERENCES tr(id, PERIOD v)");
    const count_tf = "SELECT count(*) FROM tf";
    try run("INSERT INTO tf VALUES ('[1,2)', '[2,8)', '[1,2)')");
    try rejects("INSERT INTO tf VALUES ('[2,3)', '[2,10)', '[1,2)')", error.ForeignKeyViolation, count_tf, "1");
    try rejects("INSERT INTO tf VALUES ('[2,3)', '[2,4)', '[9,10)')", error.ForeignKeyViolation, count_tf, "1");
    // NO ACTION: removing a covering row is refused, an uncovered one not.
    try rejects("DELETE FROM tr WHERE id = '[1,2)' AND v = '[5,9)'", error.ForeignKeyViolation, rows_probe, "3");
    try run("DELETE FROM tr WHERE id = '[2,3)'");
    try sameState(&.{ "SELECT * FROM tf", "SELECT contype, conperiod FROM pg_constraint WHERE conname = 'tf_fk'" });
    try rejects("CREATE TABLE tg(v int4range, pid int4range, FOREIGN KEY (pid, PERIOD v) REFERENCES tr (id, v))", error.InvalidForeignKey, probe, "4");
    try rejects("CREATE TABLE tg(v int4range, pid int4range, FOREIGN KEY (pid, PERIOD v) REFERENCES tr ON DELETE CASCADE)", error.UnsupportedStatement, probe, "4");
    // ATAddForeignKeyConstraint's order (round 12, near lane): the
    // referenced key first, then the PERIOD actions (ON UPDATE first).
    try rejectsSaying("CREATE TABLE tg(v int4range, pid int4range, FOREIGN KEY (pid) REFERENCES tr)", error.InvalidForeignKey, "foreign key uses PERIOD on the referenced table but not the referencing table", null, probe, "4");
    try rejectsSaying("CREATE TABLE tg(v int4range, pid int4range, FOREIGN KEY (pid, v) REFERENCES tr (id, v))", error.InvalidForeignKey, "foreign key must use PERIOD when referencing a primary key using WITHOUT OVERLAPS", null, probe, "4");
    try rejectsSaying("CREATE TABLE tg(v int4range, pid int4range, FOREIGN KEY (pid, PERIOD pid) REFERENCES tr (id, PERIOD id))", error.InvalidForeignKey, "foreign key referenced-columns list must not contain duplicates", null, probe, "4");
    try rejectsSaying("CREATE TABLE tg(v int4range, pid int4range, FOREIGN KEY (pid, PERIOD v) REFERENCES tr ON DELETE CASCADE ON UPDATE RESTRICT)", error.UnsupportedStatement, "unsupported ON UPDATE action for foreign key constraint using PERIOD", null, probe, "4");
    // ON CONFLICT: a WITHOUT OVERLAPS key arbitrates DO NOTHING, with no
    // target or named, never DO UPDATE (infer_arbiter_indexes).
    try run("INSERT INTO tr VALUES ('[1,2)', '[2,3)') ON CONFLICT DO NOTHING");
    try run("INSERT INTO tr VALUES ('[1,2)', '[3,4)') ON CONFLICT ON CONSTRAINT tr_pk DO NOTHING");
    try expect(rows_probe, "2");
    try rejectsSaying("INSERT INTO tr VALUES ('[1,2)', '[3,4)') ON CONFLICT ON CONSTRAINT tr_pk DO UPDATE SET v = excluded.v", error.WrongObjectType, "ON CONFLICT DO UPDATE not supported with exclusion constraints", null, rows_probe, "2");
    try rejectsSaying("INSERT INTO tr VALUES ('[1,2)', '[3,4)') ON CONFLICT ON CONSTRAINT nope DO NOTHING", error.UndefinedObject, "constraint \"nope\" for table \"tr\" does not exist", null, rows_probe, "2");
    try run("INSERT INTO tr VALUES ('[3,4)', '[3,4)') ON CONFLICT DO NOTHING");
    try expect(rows_probe, "3");
    // A temporal primary key's columns keep NOT NULL.
    try rejectsSaying("ALTER TABLE tr ALTER COLUMN v DROP NOT NULL", error.InvalidTableDefinition, "column \"v\" is in a primary key", null, rows_probe, "3");
    // A multirange period: overlap is any component's; the empty
    // multirange is refused like an empty range.
    try run("CREATE TABLE tm(id int4range, v int4multirange)");
    try run("INSERT INTO tm VALUES ('[1,2)', '{[1,3), [7,9)}'), ('[1,2)', '{[3,5)}')");
    try run("ALTER TABLE tm ADD CONSTRAINT tm_uq UNIQUE (id, v WITHOUT OVERLAPS)");
    try rejects("INSERT INTO tm VALUES ('[1,2)', '{[8,10)}')", error.ExclusionViolation, "SELECT count(*) FROM tm", "2");
    try rejects("INSERT INTO tm VALUES ('[1,2)', '{}')", error.CheckViolation, "SELECT count(*) FROM tm", "2");
    try run("INSERT INTO tm VALUES ('[1,2)', '{[5,7)}'), ('[2,3)', '{[1,9)}')");
    try expect("SELECT count(*) FROM tm", "4");
}

// ---- Identity option lists and foreign key messages (tableddl lane) -----------

fn identityOptionLists() !void {
    reset();
    try run("CREATE TABLE io(a INT GENERATED ALWAYS AS IDENTITY, b INT)");
    try run("INSERT INTO io(b) VALUES (1)");
    try run("ALTER TABLE io ALTER COLUMN a SET GENERATED BY DEFAULT SET INCREMENT BY 2 SET START WITH 100 RESTART");
    try run("INSERT INTO io(b) VALUES (2), (3)");
    try expect("SELECT a, b FROM io ORDER BY b", "1|1;100|2;102|3");
    try expect("SELECT attidentity FROM pg_attribute WHERE attrelid = 'io'::regclass AND attname = 'a'", "d");
    try run("ALTER TABLE io ALTER COLUMN a SET MAXVALUE 1000");
    try expect("SELECT seqincrement, seqmax FROM pg_sequence", "2|1000");
    try rejects("ALTER TABLE io ALTER COLUMN b SET INCREMENT BY 3", error.ObjectNotInPrerequisiteState, "SELECT seqincrement FROM pg_sequence", "2");
    try sameState(&.{ "SELECT seqincrement, seqmax, seqstart FROM pg_sequence", "SELECT * FROM io ORDER BY b" });
    // MATCH FULL mixing NULL and non-NULL key values.
    try run("CREATE TABLE mp(a INT, b INT, PRIMARY KEY (a, b))");
    try run("CREATE TABLE mf(a INT, b INT, CONSTRAINT mf_fk FOREIGN KEY (a, b) REFERENCES mp MATCH FULL)");
    try rejects("INSERT INTO mf VALUES (NULL, 2)", error.ForeignKeyViolation, "SELECT count(*) FROM mf", "0");
    try rejects("CREATE TABLE mx(a INET, b INT, FOREIGN KEY (a, b) REFERENCES mp)", error.TypeMismatch, "SELECT count(*) FROM mf", "0");
    try rejects("CREATE TABLE mx(a INT REFERENCES io(zz))", error.ColumnNotFound, "SELECT count(*) FROM mf", "0");
    // SET EXPRESSION AS: stored columns are computed again, virtual ones
    // read the new expression.
    try run("CREATE TABLE ge(a INT, s INT GENERATED ALWAYS AS (a * 2) STORED, v INT GENERATED ALWAYS AS (a + 1) VIRTUAL)");
    try run("INSERT INTO ge(a) VALUES (1), (5)");
    try run("ALTER TABLE ge ALTER COLUMN s SET EXPRESSION AS (a * 10)");
    try run("ALTER TABLE ge ALTER COLUMN v SET EXPRESSION AS (a - 1)");
    const generated = "SELECT a, s, v FROM ge ORDER BY a";
    try expect(generated, "1|10|0;5|50|4");
    try expect("SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid = 'ge'::regclass ORDER BY adnum", "(a * 10);(a - 1)");
    try rejects("ALTER TABLE ge ALTER COLUMN a SET EXPRESSION AS (1)", error.ObjectNotInPrerequisiteState, generated, "1|10|0;5|50|4");
    try sameState(&.{generated});
}

// ---- Messages: system columns, schemas, casts, FDWs, sequences (tableddl lane)

/// Engine faults the regression replay hit: INSERT ... SELECT through
/// subscripted targets (more targets than columns), and target lists
/// longer than the build's columns.
fn insertTargetBounds() !void {
    reset();
    try run("CREATE TABLE ia (id text, f int[])");
    try run("INSERT INTO ia (f[1], f[2], id) SELECT '1', '2', 'x'");
    try expect("SELECT id, f FROM ia", "x|{1,2}");
    try rejects("INSERT INTO ia (f[1], f[2], f[3], f[4], f[5], f[6], f[7], f[8], f[9]) SELECT 1, 2, 3, 4, 5, 6, 7, 8, 9", error.ColumnCapacity, "SELECT count(*) FROM ia", "1");
    try sameState(&.{"SELECT id, f FROM ia"});
}

/// ADD COLUMN with identity or generation: existing rows take values.
fn addComputedColumns() !void {
    reset();
    try run("CREATE TABLE itest13 (a int)");
    try run("INSERT INTO itest13 VALUES (1), (2), (3)");
    try run("ALTER TABLE itest13 ADD COLUMN b int GENERATED BY DEFAULT AS IDENTITY");
    try expect("SELECT a, b FROM itest13 ORDER BY a", "1|1;2|2;3|3");
    try run("INSERT INTO itest13 (a) VALUES (4)");
    try expect("SELECT b FROM itest13 WHERE a = 4", "4");
    try expect("SELECT attidentity, attnotnull FROM pg_attribute WHERE attrelid = 'itest13'::regclass AND attname = 'b'", "d|t");
    try run("CREATE TABLE gtest25 (a int PRIMARY KEY)");
    try run("INSERT INTO gtest25 VALUES (3), (4)");
    try run("ALTER TABLE gtest25 ADD COLUMN b int GENERATED ALWAYS AS (a * 2) STORED, ALTER COLUMN b SET EXPRESSION AS (a * 3)");
    try expect("SELECT a, b FROM gtest25 ORDER BY a", "3|9;4|12");
    try rejects("ALTER TABLE gtest25 ADD COLUMN x int GENERATED ALWAYS AS (z * 4) STORED", error.ColumnNotFound, "SELECT a, b FROM gtest25 ORDER BY a", "3|9;4|12");
    try run("ALTER TABLE gtest25 ADD COLUMN v int GENERATED ALWAYS AS (a * 10) VIRTUAL NOT NULL");
    try expect("SELECT a, v FROM gtest25 ORDER BY a", "3|30;4|40");
    try run("INSERT INTO gtest25 (a) VALUES (5)");
    try expect("SELECT b, v FROM gtest25 WHERE a = 5", "15|50");
    try sameState(&.{ "SELECT a, b FROM itest13 ORDER BY a", "SELECT * FROM gtest25 ORDER BY a" });
    try run("INSERT INTO itest13 (a) VALUES (5)");
    try expect("SELECT b FROM itest13 WHERE a = 5", "5");
}

/// ADD COLUMN ... AS IDENTITY on a partitioned table (identity.sql
/// pitest2): the partitions' rows fill from the one sequence, partition by
/// partition (OID order), and later inserts continue it.
fn addPartitionedIdentity() !void {
    reset();
    try run("CREATE TABLE pitest2 (f1 int NOT NULL, f2 text) PARTITION BY RANGE (f1)");
    try run("CREATE TABLE pitest2_p1 PARTITION OF pitest2 FOR VALUES FROM (0) TO (10)");
    try run("CREATE TABLE pitest2_p2 PARTITION OF pitest2 FOR VALUES FROM (10) TO (20)");
    try run("INSERT INTO pitest2 VALUES (1, 'a'), (11, 'b')");
    try run("ALTER TABLE pitest2 ADD COLUMN f3 int GENERATED ALWAYS AS IDENTITY");
    try run("INSERT INTO pitest2_p2 (f1, f2) VALUES (12, 'c')");
    try run("INSERT INTO pitest2 (f1, f2) VALUES (2, 'd')");
    try expect("SELECT tableoid::regclass::text, f1, f3 FROM pitest2 ORDER BY f1", "pitest2_p1|1|1;pitest2_p1|2|4;pitest2_p2|11|2;pitest2_p2|12|3");
    try expect("SELECT count(*) FROM pg_class WHERE relkind = 'S'", "1");
    try sameState(&.{"SELECT tableoid::regclass::text, f1, f3 FROM pitest2 ORDER BY f1"});
}

/// ON DELETE SET NULL / SET DEFAULT (columns) (PostgreSQL 15).
fn deleteSetColumns() !void {
    reset();
    try run("CREATE TABLE pk (tid int, id int, PRIMARY KEY (tid, id))");
    try rejectsSaying("CREATE TABLE fk (tid int, id int, foo int, FOREIGN KEY (tid, id) REFERENCES pk ON DELETE SET NULL (bar))", error.ColumnNotFound, "column \"bar\" referenced in foreign key constraint does not exist", null, "SELECT count(*) FROM pg_class WHERE relname = 'fk'", "0");
    try rejectsSaying("CREATE TABLE fk (tid int, id int, foo int, FOREIGN KEY (tid, id) REFERENCES pk ON DELETE SET NULL (foo))", error.InvalidForeignKey, "column \"foo\" referenced in ON DELETE SET action must be part of foreign key", null, "SELECT count(*) FROM pg_class WHERE relname = 'fk'", "0");
    try rejectsSaying("CREATE TABLE fk (tid int, id int, foo int, FOREIGN KEY (tid, foo) REFERENCES pk ON UPDATE SET NULL (foo))", error.UnsupportedStatement, "a column list with SET NULL is only supported for ON DELETE actions", null, "SELECT count(*) FROM pg_class WHERE relname = 'fk'", "0");
    try run("CREATE TABLE fk (tid int, id int, n int, d int DEFAULT 0, FOREIGN KEY (tid, n) REFERENCES pk ON DELETE SET NULL (n), FOREIGN KEY (tid, d) REFERENCES pk ON DELETE SET DEFAULT (d, d))");
    try expect("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'fk'::regclass ORDER BY conname COLLATE \"C\"", "FOREIGN KEY (tid, d) REFERENCES pk(tid, id) ON DELETE SET DEFAULT (d);FOREIGN KEY (tid, n) REFERENCES pk(tid, id) ON DELETE SET NULL (n)");
    try expect("SELECT confdelsetcols::text FROM pg_constraint WHERE conrelid = 'fk'::regclass ORDER BY conname COLLATE \"C\"", "{4};{3}");
    try run("INSERT INTO pk VALUES (1, 0), (1, 1), (1, 2)");
    try run("INSERT INTO fk VALUES (1, 1, 1, NULL), (1, 2, NULL, 2)");
    try run("DELETE FROM pk WHERE id = 1 OR id = 2");
    try expect("SELECT tid, id, n, d FROM fk ORDER BY id", "1|1|NULL|NULL;1|2|NULL|0");
    try sameState(&.{ "SELECT * FROM fk ORDER BY id", "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'fk'::regclass ORDER BY conname COLLATE \"C\"" });
}

/// Foreign key type pairs and messages (ATAddForeignKeyConstraint, RI triggers).
fn foreignKeyForms() !void {
    reset();
    try run("CREATE TABLE pk (ptest1 numeric PRIMARY KEY)");
    try run("INSERT INTO pk VALUES (1), (2.5)");
    // integer widens implicitly to numeric: allowed, compared by value.
    try run("CREATE TABLE fk (ftest1 int REFERENCES pk)");
    try run("INSERT INTO fk VALUES (1)");
    try rejectsSaying("INSERT INTO fk VALUES (2)", error.ForeignKeyViolation, "insert or update on table \"fk\" violates foreign key constraint \"fk_ftest1_fkey\"", "Key (ftest1)=(2) is not present in table \"pk\".", "SELECT count(*) FROM fk", "1");
    try rejectsSaying("DELETE FROM pk WHERE ptest1 = 1", error.ForeignKeyViolation, "update or delete on table \"pk\" violates foreign key constraint \"fk_ftest1_fkey\" on table \"fk\"", "Key (ptest1)=(1) is still referenced from table \"fk\".", "SELECT count(*) FROM pk", "2");
    // numeric does not coerce implicitly to integer.
    try run("CREATE TABLE ipk (id int PRIMARY KEY)");
    try rejectsSaying("CREATE TABLE nfk (n numeric REFERENCES ipk)", error.TypeMismatch, "foreign key constraint \"nfk_n_fkey\" cannot be implemented", "Key columns \"n\" of the referencing table and \"id\" of the referenced table are of incompatible types: numeric and integer.", "SELECT count(*) FROM pg_class WHERE relname = 'nfk'", "0");
    try rejectsSaying("CREATE TABLE sfk (a int, CONSTRAINT c FOREIGN KEY (tableoid) REFERENCES ipk(id))", error.InvalidForeignKey, "system columns cannot be used in foreign keys", null, "SELECT count(*) FROM pg_class WHERE relname = 'sfk'", "0");
    try rejectsSaying("CREATE TABLE sfk (a oid, CONSTRAINT c FOREIGN KEY (a) REFERENCES ipk(tableoid))", error.InvalidForeignKey, "system columns cannot be used in foreign keys", null, "SELECT count(*) FROM pg_class WHERE relname = 'sfk'", "0");
    // create_index.out: system columns in index expressions and predicates.
    try rejectsSaying("CREATE INDEX ON ipk ((ctid >= '(1000,0)'))", error.UnsupportedStatement, "index creation on system columns is not supported", null, "SELECT count(*) FROM pg_class WHERE relname LIKE 'ipk_%' AND relkind = 'i'", "1");
    try rejectsSaying("CREATE INDEX ON ipk (id) WHERE ctid >= '(1000,0)'", error.UnsupportedStatement, "index creation on system columns is not supported", null, "SELECT count(*) FROM pg_class WHERE relname LIKE 'ipk_%' AND relkind = 'i'", "1");
    // create_index.out: ADD CONSTRAINT USING INDEX over a collated column
    // or a NULLS NOT DISTINCT index.
    try run("CREATE TABLE cwi (a int, b varchar(10))");
    try run("CREATE UNIQUE INDEX cwi_b ON cwi (b COLLATE \"POSIX\")");
    try rejectsSaying("ALTER TABLE cwi ADD UNIQUE USING INDEX cwi_b", error.WrongObjectType, "index \"cwi_b\" column number 1 does not have default sorting behavior", "Cannot create a primary key or unique constraint using such an index.", "SELECT count(*) FROM pg_constraint WHERE conrelid = 'cwi'::regclass", "0");
    try run("CREATE UNIQUE INDEX cwi_e ON cwi (lower(b))");
    try rejectsSaying("ALTER TABLE cwi ADD UNIQUE USING INDEX cwi_e", error.WrongObjectType, "index \"cwi_e\" contains expressions", "Cannot create a primary key or unique constraint using such an index.", "SELECT count(*) FROM pg_constraint WHERE conrelid = 'cwi'::regclass", "0");
    // Positioned at the UNIQUE keyword (create_index.out LINE 1 pointer).
    try rejectsAt("ALTER TABLE cwi ADD UNIQUE USING INDEX cwi_b", error.WrongObjectType, "ALTER TABLE cwi ADD ".len + 1);
    try rejectsAt("ALTER TABLE cwi ADD CONSTRAINT cwi_k PRIMARY KEY USING INDEX cwi_e", error.WrongObjectType, "ALTER TABLE cwi ADD ".len + 1);
    try rejectsAt("ALTER TABLE cwi ADD PRIMARY KEY USING INDEX cwi_e", error.WrongObjectType, "ALTER TABLE cwi ADD ".len + 1);
    try run("CREATE UNIQUE INDEX cwi_a ON cwi (a) NULLS NOT DISTINCT");
    try rejectsSaying("ALTER TABLE cwi ADD PRIMARY KEY USING INDEX cwi_a", error.InvalidTableDefinition, "primary keys cannot use NULLS NOT DISTINCT indexes", null, "SELECT count(*) FROM pg_constraint WHERE conrelid = 'cwi'::regclass", "0");
    // ATExecAddIndexConstraint: not on partitioned tables (0A000).
    try run("CREATE TABLE cwp (a int) PARTITION BY HASH (a)");
    try run("CREATE UNIQUE INDEX ON cwp (a)");
    try rejectsSaying("ALTER TABLE cwp ADD PRIMARY KEY USING INDEX cwp_a_idx", error.UnsupportedStatement, "ALTER TABLE / ADD CONSTRAINT USING INDEX is not supported on partitioned tables", null, "SELECT count(*) FROM pg_constraint WHERE conrelid = 'cwp'::regclass", "0");
    try run("DROP TABLE cwp");
    // An anonymous record is no index column (CheckAttributeType, 42P16).
    try rejectsSaying("CREATE INDEX ON ipk ((id + 1), (row(id, id)))", error.InvalidTableDefinition, "column \"row\" has pseudo-type record", null, "SELECT count(*) FROM pg_class WHERE relname LIKE 'ipk_%' AND relkind = 'i'", "1");
    // A self reference finds the table's own PRIMARY KEY (columns).
    try rejectsSaying("CREATE TABLE self (a int, b inet, c int, d inet, PRIMARY KEY (a, b), FOREIGN KEY (d, c) REFERENCES self)", error.TypeMismatch, "foreign key constraint \"self_d_c_fkey\" cannot be implemented", "Key columns \"d\" of the referencing table and \"a\" of the referenced table are of incompatible types: inet and integer.", "SELECT count(*) FROM pg_class WHERE relname = 'self'", "0");
    try run("CREATE TABLE self (a int, b int, c int, d int, PRIMARY KEY (a, b), FOREIGN KEY (c, d) REFERENCES self)");
    try expect("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'self'::regclass AND contype = 'f'", "FOREIGN KEY (c, d) REFERENCES self(a, b)");
    // The key's side reports first (RI_ConstraintTrigger_a_ before _c_).
    try run("INSERT INTO self VALUES (1, 1, 1, 1)");
    try rejectsSaying("UPDATE self SET a = 3 WHERE a = 1", error.ForeignKeyViolation, "update or delete on table \"self\" violates foreign key constraint \"self_c_d_fkey\" on table \"self\"", "Key (a, b)=(1, 1) is still referenced from table \"self\".", "SELECT a FROM self", "1");
    // A foreign key's internal triggers (round 13, ddl lane): action
    // triggers on the referenced table (only NO ACTION follows the
    // constraint's deferrability), check triggers on the referencing one;
    // NOT ENFORCED has none. tgfoid: RI_FKey_cascade_del 1646,
    // RI_FKey_noaction_upd 1655, RI_FKey_check_ins 1644, _upd 1645.
    try run("CREATE TABLE rfk (a numeric REFERENCES pk ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED)");
    const ri_probe = "SELECT tgrelid::regclass::text, regexp_replace(tgname, '[0-9]+', 'N'), tgfoid, tgtype, tgdeferrable, tginitdeferred, tgisinternal FROM pg_trigger WHERE tgconstraint = (SELECT oid FROM pg_constraint WHERE conname = 'rfk_a_fkey') ORDER BY tgrelid, tgtype";
    try expect(ri_probe, "pk|RI_ConstraintTrigger_a_N|1646|9|f|f|t;pk|RI_ConstraintTrigger_a_N|1655|17|t|t|t;rfk|RI_ConstraintTrigger_c_N|1644|5|t|t|t;rfk|RI_ConstraintTrigger_c_N|1645|17|t|t|t");
    try run("ALTER TABLE rfk ALTER CONSTRAINT rfk_a_fkey NOT ENFORCED");
    try expect("SELECT count(*) FROM pg_trigger WHERE tgconstraint = (SELECT oid FROM pg_constraint WHERE conname = 'rfk_a_fkey')", "0");
    // ATTACH PARTITION of a partitioned table clones the foreign keys
    // into its partitions too (round 13, ddl lane).
    try run("CREATE TABLE apk (a int PRIMARY KEY)");
    try run("INSERT INTO apk VALUES (1)");
    try run("CREATE TABLE afk (a int) PARTITION BY RANGE (a)");
    try run("ALTER TABLE afk ADD FOREIGN KEY (a) REFERENCES apk");
    try run("CREATE TABLE afk_3 (a int) PARTITION BY LIST (a)");
    try run("CREATE TABLE afk_3_1 PARTITION OF afk_3 FOR VALUES IN (1, 2)");
    try run("ALTER TABLE afk ATTACH PARTITION afk_3 FOR VALUES FROM (0) TO (10)");
    try rejectsSaying("INSERT INTO afk_3_1 VALUES (2)", error.ForeignKeyViolation, "insert or update on table \"afk_3_1\" violates foreign key constraint \"afk_a_fkey\"", "Key (a)=(2) is not present in table \"apk\".", "SELECT count(*) FROM afk", "0");
    try run("INSERT INTO afk VALUES (1)");
    try expect("SELECT conrelid::regclass::text, conname, conparentid <> 0 FROM pg_constraint WHERE contype = 'f' AND conrelid IN ('afk_3'::regclass, 'afk_3_1'::regclass) ORDER BY 1", "afk_3|afk_a_fkey|t;afk_3_1|afk_a_fkey|t");
}

/// A table whose row type another table stores (find_composite_type_dependencies).
fn rowTypeInUse() !void {
    reset();
    try run("CREATE TABLE attmp (initial int4)");
    try run("CREATE TABLE attmp2 (tbl attmp)");
    const probe = "SELECT count(*) FROM pg_attribute WHERE attrelid = 'attmp'::regclass AND attnum > 0";
    try rejectsSaying("ALTER TABLE attmp ADD COLUMN b int4 DEFAULT 100", error.UnsupportedStatement, "cannot alter table \"attmp\" because column \"attmp2.tbl\" uses its row type", null, probe, "1");
    try rejectsSaying("ALTER TABLE attmp ADD COLUMN e int GENERATED ALWAYS AS (initial) STORED", error.UnsupportedStatement, "cannot alter table \"attmp\" because column \"attmp2.tbl\" uses its row type", null, probe, "1");
    try rejectsSaying("ALTER TABLE attmp ALTER COLUMN initial TYPE int8", error.UnsupportedStatement, "cannot alter table \"attmp\" because column \"attmp2.tbl\" uses its row type", null, probe, "1");
    try run("CREATE TABLE at_tab1 (a int, b text)");
    try run("CREATE TABLE at_tab3 (x int, y at_tab1[])");
    try rejectsSaying("ALTER TABLE at_tab1 ALTER COLUMN b TYPE varchar", error.UnsupportedStatement, "cannot alter table \"at_tab1\" because column \"at_tab3.y\" uses its row type", null, "SELECT atttypid FROM pg_attribute WHERE attrelid = 'at_tab1'::regclass AND attname = 'b'", "25");
}

/// WITHOUT OVERLAPS keys and PERIOD foreign keys on partitioned tables.
fn temporalPartitioned() !void {
    reset();
    try run("CREATE TABLE tpr (id int4range, valid_at daterange, name text, CONSTRAINT tpr_pk PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)) PARTITION BY LIST (id)");
    try run("CREATE TABLE tp1 PARTITION OF tpr FOR VALUES IN ('[1,2)', '[2,3)')");
    try run("CREATE TABLE tp2 PARTITION OF tpr FOR VALUES IN ('[3,4)', '[4,5)')");
    try run("INSERT INTO tpr (id, valid_at, name) VALUES ('[1,2)', daterange('2000-01-01', '2000-02-01'), 'one'), ('[1,2)', daterange('2000-02-01', '2000-03-01'), 'one'), ('[3,4)', daterange('2000-01-01', '2010-01-01'), 'three')");
    try expect("SELECT id, valid_at FROM tp1 ORDER BY id, valid_at", "[1,2)|[2000-01-01,2000-02-01);[1,2)|[2000-02-01,2000-03-01)");
    try expect("SELECT conname FROM pg_constraint WHERE contype = 'p' ORDER BY 1", "tp1_pkey;tp2_pkey;tpr_pk");
    try rejectsSaying("INSERT INTO tpr VALUES ('[1,2)', daterange('2000-01-15', '2000-01-20'), 'x')", error.ExclusionViolation, "conflicting key value violates exclusion constraint \"tp1_pkey\"", "Key (id, valid_at)=([1,2), [2000-01-15,2000-01-20)) conflicts with existing key (id, valid_at)=([1,2), [2000-01-01,2000-02-01)).", "SELECT count(*) FROM tpr", "3");
    try rejectsSaying("CREATE TABLE tbad (id int4range, valid_at daterange, CONSTRAINT tbad_pk PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)) PARTITION BY LIST (valid_at)", error.UnsupportedStatement, "cannot match partition key to index on column \"valid_at\" using non-equal operator \"&&\"", null, "SELECT count(*) FROM pg_class WHERE relname = 'tbad'", "0");
    // A PERIOD foreign key covered across the referenced rows of a partition.
    try run("CREATE TABLE tfk (id int4range, valid_at daterange, parent_id int4range, CONSTRAINT tfk_fk FOREIGN KEY (parent_id, PERIOD valid_at) REFERENCES tpr (id, PERIOD valid_at))");
    try run("INSERT INTO tfk VALUES ('[1,2)', daterange('2000-01-05', '2000-02-15'), '[1,2)')");
    try rejectsSaying("INSERT INTO tfk VALUES ('[2,3)', daterange('2000-01-05', '2000-04-15'), '[1,2)')", error.ForeignKeyViolation, "insert or update on table \"tfk\" violates foreign key constraint \"tfk_fk\"", "Key (parent_id, valid_at)=([1,2), [2000-01-05,2000-04-15)) is not present in table \"tpr\".", "SELECT count(*) FROM tfk", "1");
    try rejectsSaying("DELETE FROM tpr WHERE id = '[1,2)' AND valid_at = daterange('2000-02-01', '2000-03-01')", error.ForeignKeyViolation, "update or delete on table \"tp1\" violates foreign key constraint \"tfk_fk_1\" on table \"tfk\"", "Key (id, valid_at)=([1,2), [2000-02-01,2000-03-01)) is still referenced from table \"tfk\".", "SELECT count(*) FROM tpr", "3");
    try run("DELETE FROM tpr WHERE id = '[3,4)'");
    try expect("SELECT count(*) FROM tp2", "0");
    // The clones are numbered over the partitions in PartitionDesc order
    // (a LIST partition by its smallest value: tq2 first), a partition
    // made after the key next (without_overlaps.out, _fk_2 on tp1).
    try run("DROP TABLE tfk");
    try run("DROP TABLE tpr");
    try run("CREATE TABLE tq (id int4range, valid_at daterange, CONSTRAINT tq_pk PRIMARY KEY (id, valid_at WITHOUT OVERLAPS)) PARTITION BY LIST (id)");
    try run("CREATE TABLE tq1 PARTITION OF tq FOR VALUES IN ('[3,4)', '[5,6)')");
    try run("CREATE TABLE tq2 PARTITION OF tq FOR VALUES IN ('[0,1)', '[4,5)')");
    try run("CREATE TABLE tqf (parent_id int4range, valid_at daterange, CONSTRAINT tqf_fk FOREIGN KEY (parent_id, PERIOD valid_at) REFERENCES tq (id, PERIOD valid_at))");
    try run("CREATE TABLE tq3 PARTITION OF tq FOR VALUES IN ('[-1,0)')");
    try run("INSERT INTO tq VALUES ('[3,4)', daterange('2000-01-01', '2001-01-01')), ('[0,1)', daterange('2000-01-01', '2001-01-01')), ('[-1,0)', daterange('2000-01-01', '2001-01-01'))");
    try run("INSERT INTO tqf VALUES ('[3,4)', daterange('2000-02-01', '2000-03-01')), ('[0,1)', daterange('2000-02-01', '2000-03-01')), ('[-1,0)', daterange('2000-02-01', '2000-03-01'))");
    try rejectsSaying("DELETE FROM tq WHERE id = '[3,4)'", error.ForeignKeyViolation, "update or delete on table \"tq1\" violates foreign key constraint \"tqf_fk_2\" on table \"tqf\"", "Key (id, valid_at)=([3,4), [2000-01-01,2001-01-01)) is still referenced from table \"tqf\".", "SELECT count(*) FROM tq", "3");
    try rejectsSaying("DELETE FROM tq WHERE id = '[0,1)'", error.ForeignKeyViolation, "update or delete on table \"tq2\" violates foreign key constraint \"tqf_fk_1\" on table \"tqf\"", "Key (id, valid_at)=([0,1), [2000-01-01,2001-01-01)) is still referenced from table \"tqf\".", "SELECT count(*) FROM tq", "3");
    try rejectsSaying("DELETE FROM tq WHERE id = '[-1,0)'", error.ForeignKeyViolation, "update or delete on table \"tq3\" violates foreign key constraint \"tqf_fk_3\" on table \"tqf\"", "Key (id, valid_at)=([-1,0), [2000-01-01,2001-01-01)) is still referenced from table \"tqf\".", "SELECT count(*) FROM tq", "3");
}

/// insert_conflict.out: a unique index over coalesce(bigint, 0) (the 0
/// stays an integer) and a unique index with such a predicate are arbiters.
fn coalesceUniqueKeys() !void {
    reset();
    try run("CREATE TABLE ic (a bigint, b bigint)");
    try run("CREATE UNIQUE INDEX ic1 ON ic (coalesce(a, 0))");
    try run("CREATE UNIQUE INDEX ic2 ON ic (b) WHERE coalesce(a, 1) > 0");
    try run("INSERT INTO ic VALUES (1, 2) ON CONFLICT (coalesce(a, 0)) DO NOTHING");
    try run("INSERT INTO ic VALUES (1, 2) ON CONFLICT (coalesce(a, 0)) DO NOTHING");
    try run("INSERT INTO ic VALUES (1, 2) ON CONFLICT (b) WHERE coalesce(a, 1) > 0 DO NOTHING");
    // predicate_implied_by: coalesce(a, 1) > 1 implies the index's
    // coalesce(a, 1) > 0; > -1 does not (42P10).
    try run("INSERT INTO ic VALUES (1, 2) ON CONFLICT (b) WHERE coalesce(a, 1) > 1 DO NOTHING");
    try rejectsSaying("INSERT INTO ic VALUES (1, 2) ON CONFLICT (b) WHERE coalesce(a, 1) > -1 DO NOTHING", error.InvalidColumnReference, "there is no unique or exclusion constraint matching the ON CONFLICT specification", null, "SELECT count(*) FROM ic", "1");
    try expect("SELECT a, b FROM ic", "1|2");
    try rejectsSaying("INSERT INTO ic VALUES (NULL, 3), (0, 4)", error.PrimaryKeyViolation, "duplicate key value violates unique constraint \"ic1\"", null, "SELECT count(*) FROM ic", "1");
}

/// insert_conflict.out: a partitioned table's index made ON ONLY is not
/// valid while a partition lacks an attached index, and
/// infer_arbiter_indexes skips it (42P10).
fn onlyIndexArbiter() !void {
    reset();
    try run("CREATE TABLE pc (a int, b text) PARTITION BY RANGE (a)");
    try run("CREATE TABLE pc1 PARTITION OF pc FOR VALUES FROM (0) TO (1000) PARTITION BY RANGE (a)");
    try run("CREATE TABLE pc11 PARTITION OF pc1 FOR VALUES FROM (0) TO (500)");
    try run("CREATE UNIQUE INDEX ON ONLY pc1 (a)");
    try run("INSERT INTO pc VALUES (40, 'forty')");
    try rejectsSaying("INSERT INTO pc1 VALUES (40, 'cuarenta') ON CONFLICT (a) DO UPDATE SET b = excluded.b", error.InvalidColumnReference, "there is no unique or exclusion constraint matching the ON CONFLICT specification", null, "SELECT b FROM pc", "forty");
    try rejectsSaying("INSERT INTO pc1 VALUES (40, 'cuarenta') ON CONFLICT (a) DO NOTHING", error.InvalidColumnReference, "there is no unique or exclusion constraint matching the ON CONFLICT specification", null, "SELECT b FROM pc", "forty");
}

/// sequence.out: renaming a SERIAL column's sequence (ALTER TABLE naming
/// it) keeps the column's default on it, as PostgreSQL's default holds the
/// sequence's OID; the replica (op 166) and an aborted rename follow.
fn renamedSerialSequence() !void {
    reset();
    const default_text = "SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid = 'st'::regclass";
    try run("CREATE TABLE st (f1 text, f2 serial)");
    try run("INSERT INTO st VALUES ('a')");
    try run("ALTER TABLE st_f2_seq RENAME TO st_f2_foo");
    try run("INSERT INTO st VALUES ('b')");
    try expect("SELECT f1, f2 FROM st ORDER BY f2", "a|1;b|2");
    try expect(default_text, "nextval('st_f2_foo'::regclass)");
    try same(try query(&replica, default_text), "nextval('st_f2_foo'::regclass)");
    var result: DB.Result = .{};
    const slot = try db.begin();
    try db.statement(slot, "ALTER SEQUENCE st_f2_foo RENAME TO st_f2_bar", &result, .{});
    try db.statement(slot, "INSERT INTO st VALUES ('c')", &result, .{});
    db.abort(slot);
    try expect(default_text, "nextval('st_f2_foo'::regclass)");
    try run("INSERT INTO st VALUES ('d')");
    try expect("SELECT f1 FROM st ORDER BY f2", "a;b;d");
}

/// LIKE ... INCLUDING COMMENTS / ALL: column comments follow by name.
fn likeComments() !void {
    reset();
    try run("CREATE TABLE lsrc (a text, b int, PRIMARY KEY (a))");
    try run("COMMENT ON COLUMN lsrc.a IS 'A'");
    try run("COMMENT ON COLUMN lsrc.b IS 'B'");
    try run("CREATE TABLE lall (x int, LIKE lsrc INCLUDING ALL)");
    try run("CREATE TABLE lcom (LIKE lsrc INCLUDING COMMENTS)");
    try run("CREATE TABLE lnone (LIKE lsrc INCLUDING ALL EXCLUDING COMMENTS)");
    try expect("SELECT col_description('lall'::regclass, 1), col_description('lall'::regclass, 2), col_description('lall'::regclass, 3)", "NULL|A|B");
    try expect("SELECT col_description('lcom'::regclass, 1), col_description('lcom'::regclass, 2)", "A|B");
    try expect("SELECT count(*) FROM pg_description WHERE objoid = 'lnone'::regclass", "0");
    try sameState(&.{"SELECT objsubid, description FROM pg_description WHERE objoid IN ('lall'::regclass, 'lcom'::regclass) ORDER BY objoid, objsubid"});
}

/// varchar(n)[] messages: the element type's typmod.
fn catalogAndArrayTypmod() !void {
    reset();
    try run("CREATE TABLE vat (c varchar(3)[])");
    try rejectsSaying("INSERT INTO vat VALUES ('{abcd}')", error.StringDataRightTruncation, "value too long for type character varying(3)", null, "SELECT count(*) FROM vat", "0");
    try expect("SELECT '{abcd}'::varchar(3)[]", "{abc}");
}

/// A domain over an array of a composite type (DefineDomain).
fn compositeArrayDomain() !void {
    reset();
    try run("CREATE TYPE comptype AS (r float8, i float8)");
    try run("CREATE DOMAIN dcomptypea AS comptype[] CHECK ((VALUE[1]).r <= (VALUE[1]).i)");
    try run("CREATE TABLE dct (d1 dcomptypea)");
    try run("INSERT INTO dct VALUES (ARRAY[ROW(1,2)::comptype])");
    try rejectsSaying("INSERT INTO dct VALUES (ARRAY[ROW(2,1)::comptype])", error.CheckViolation, "value for domain dcomptypea violates check constraint \"dcomptypea_check\"", null, "SELECT count(*) FROM dct", "1");
    try expect("SELECT (d1[1]).r, d1 FROM dct", "1|{\"(1,2)\"}");
    try expect("SELECT typbasetype = 'comptype[]'::regtype, typtype FROM pg_type WHERE typname = 'dcomptypea'", "t|d");
    try sameState(&.{"SELECT d1 FROM dct"});
}

/// Typed tables (CREATE TABLE ... OF type; transformOfType).
fn typedTables() !void {
    reset();
    const tables = "SELECT relname FROM pg_class WHERE relname LIKE 'person%' AND relkind = 'r' ORDER BY relname";
    try rejectsSaying("CREATE TABLE ttable1 OF nothing", error.UndefinedObject, "type \"nothing\" does not exist", null, tables, "");
    try run("CREATE TYPE person_type AS (id int, name text)");
    try run("CREATE TABLE persons OF person_type");
    try run("CREATE TABLE IF NOT EXISTS persons OF person_type");
    try expect("SELECT reloftype = 'person_type'::regtype FROM pg_class WHERE relname = 'persons'", "t");
    try run("INSERT INTO persons VALUES (1, 'test')");
    try expect("SELECT id, name FROM persons", "1|test");
    try rejectsSaying("CREATE TABLE personsx OF person_type (myname WITH OPTIONS NOT NULL)", error.ColumnNotFound, "column \"myname\" does not exist", null, tables, "persons");
    try run("CREATE TABLE persons2 OF person_type (id WITH OPTIONS PRIMARY KEY, UNIQUE (name))");
    try rejects("INSERT INTO persons2 VALUES (NULL, 'x')", error.NotNullViolation, tables, "persons;persons2");
    try run("CREATE TABLE persons3 OF person_type (PRIMARY KEY (id), name NOT NULL DEFAULT '')");
    try run("INSERT INTO persons3 (id) VALUES (4)");
    try expect("SELECT id, name = '' FROM persons3", "4|t");
    try rejectsSaying("CREATE TABLE persons4 OF person_type (name WITH OPTIONS NOT NULL, name WITH OPTIONS DEFAULT '')", error.DuplicateColumn,
        "column \"name\" specified more than once", null, tables, "persons;persons2;persons3");
    try run("CREATE TABLE stuff (id int)");
    try rejectsSaying("CREATE TABLE persons5 OF stuff", error.WrongObjectType, "type stuff is the row type of another table",
        "A typed table must use a stand-alone composite type created with CREATE TYPE.", tables, "persons;persons2;persons3");
    try run("CREATE TYPE tt_enum_type AS ENUM ('a')");
    try rejectsSaying("CREATE TABLE persons6 OF tt_enum_type", error.WrongObjectType, "type tt_enum_type is not a composite type", null, tables, "persons;persons2;persons3");
    try sameState(&.{ tables, "SELECT id, name FROM persons", "SELECT relname, reloftype <> 0 FROM pg_class WHERE relname LIKE 'person%' AND relkind = 'r' ORDER BY 1" });
    // Column changes are refused on a typed table.
    try rejectsSaying("ALTER TABLE persons ADD COLUMN comment text", error.WrongObjectType, "cannot add column to typed table", null, tables, "persons;persons2;persons3");
    try rejectsSaying("ALTER TABLE persons DROP COLUMN name", error.WrongObjectType, "cannot drop column from typed table", null, tables, "persons;persons2;persons3");
    try rejectsSaying("ALTER TABLE persons RENAME COLUMN id TO num", error.WrongObjectType, "cannot rename column of typed table", null, tables, "persons;persons2;persons3");
    try rejectsSaying("ALTER TABLE persons ALTER COLUMN name TYPE varchar", error.WrongObjectType, "cannot alter column type of typed table", null, tables, "persons;persons2;persons3");
    try rejectsSaying("ALTER TABLE persons INHERIT stuff", error.WrongObjectType, "cannot change inheritance of typed table", null, tables, "persons;persons2;persons3");
    // DROP TYPE: the typed tables depend on it.
    try rejectsSaying("DROP TYPE person_type RESTRICT", error.DependentObjects, "cannot drop type person_type because other objects depend on it",
        "table persons depends on type person_type\ntable persons2 depends on type person_type\ntable persons3 depends on type person_type", tables, "persons;persons2;persons3");
    try run("DROP TYPE person_type CASCADE");
    try expect(tables, "");
    // ALTER TABLE ... OF / NOT OF (ATExecAddOf / ATExecDropOf).
    try run("CREATE TYPE tt_t0 AS (x int, y numeric(8,2))");
    try run("CREATE TABLE tt0 (x int NOT NULL, y numeric(8,2))");
    try run("CREATE TABLE tt1 (x int, y bigint)");
    try run("CREATE TABLE tt2 (x int, y numeric(9,2))");
    try run("CREATE TABLE tt3 (y numeric(8,2), x int)");
    try run("CREATE TABLE tt4 (x int)");
    try run("CREATE TABLE tt5 (x int, y numeric(8,2), z int)");
    try run("CREATE TABLE tt6 () INHERITS (tt0)");
    const typed = "SELECT relname FROM pg_class WHERE reloftype <> 0 ORDER BY 1";
    try run("ALTER TABLE tt0 OF tt_t0");
    try rejectsSaying("ALTER TABLE tt1 OF tt_t0", error.TypeMismatch, "table \"tt1\" has different type for column \"y\"", null, typed, "tt0");
    try rejectsSaying("ALTER TABLE tt2 OF tt_t0", error.TypeMismatch, "table \"tt2\" has different type for column \"y\"", null, typed, "tt0");
    try rejectsSaying("ALTER TABLE tt3 OF tt_t0", error.TypeMismatch, "table has column \"y\" where type requires \"x\"", null, typed, "tt0");
    try rejectsSaying("ALTER TABLE tt4 OF tt_t0", error.TypeMismatch, "table is missing column \"y\"", null, typed, "tt0");
    try rejectsSaying("ALTER TABLE tt5 OF tt_t0", error.TypeMismatch, "table has extra column \"z\"", null, typed, "tt0");
    try rejectsSaying("ALTER TABLE tt6 OF tt_t0", error.WrongObjectType, "typed tables cannot inherit", null, typed, "tt0");
    try run("ALTER TABLE tt0 NOT OF");
    try expect(typed, "");
    try run("ALTER TABLE tt0 OF tt_t0");
    try sameState(&.{ typed, tables });
}

fn tableddlMessages() !void {
    reset();
    const tables = "SELECT count(*) FROM pg_class WHERE relname LIKE 'm%'";
    try rejectsSaying("CREATE TABLE mx(xmin INT)", error.DuplicateColumn, "column name \"xmin\" conflicts with a system column name", null, tables, "0");
    try run("CREATE TABLE mt(a INT, b INT)");
    try rejectsSaying("ALTER TABLE mt ADD COLUMN ctid INT", error.DuplicateColumn, "column name \"ctid\" conflicts with a system column name", null, tables, "1");
    try rejectsSaying("ALTER TABLE mt RENAME COLUMN a TO tableoid", error.DuplicateColumn, "column name \"tableoid\" conflicts with a system column name", null, tables, "1");
    try rejectsSaying("ALTER TABLE mt RENAME COLUMN a TO b", error.DuplicateColumn, "column \"b\" of relation \"mt\" already exists", null, tables, "1");
    try rejectsSaying("DROP TRIGGER tg ON nosuch.mt", error.UndefinedSchema, "schema \"nosuch\" does not exist", null, tables, "1");
    try run("DROP TRIGGER IF EXISTS tg ON nosuch.mt");
    try run("DROP RULE IF EXISTS r ON missing_table");
    try rejectsSaying("DROP CAST (text AS text)", error.UndefinedObject, "cast from type text to type text does not exist", null, tables, "1");
    try run("DROP CAST IF EXISTS (text AS text)");
    try rejectsSaying("DROP SERVER nosrv", error.UndefinedObject, "server \"nosrv\" does not exist", null, tables, "1");
    try rejectsSaying("DROP FOREIGN DATA WRAPPER nofdw", error.UndefinedObject, "foreign-data wrapper \"nofdw\" does not exist", null, tables, "1");
    try run("DROP SERVER IF EXISTS nosrv");
    // CREATE SEQUENCE ... OWNED BY (process_owned_by).
    const owned = "SELECT d.refobjid = 'mt'::regclass, d.refobjsubid, d.deptype FROM pg_depend d JOIN pg_class c ON c.oid = d.objid WHERE c.relname = 'ms' AND d.refclassid = 'pg_class'::regclass";
    try rejectsSaying("CREATE SEQUENCE ms OWNED BY nobody", error.Syntax, "invalid OWNED BY option", "Specify OWNED BY table.column or OWNED BY NONE.", tables, "1");
    try rejectsSaying("CREATE SEQUENCE ms OWNED BY mt.zz", error.ColumnNotFound, "column \"zz\" of relation \"mt\" does not exist", null, tables, "1");
    try run("CREATE INDEX mt_idx ON mt(a)");
    try rejectsSaying("CREATE SEQUENCE ms OWNED BY mt_idx.a", error.WrongObjectType, "sequence cannot be owned by relation \"mt_idx\"", "This operation is not supported for indexes.", tables, "2");
    try run("CREATE SEQUENCE ms OWNED BY mt.b");
    try expect(owned, "t|2|a");
    try sameState(&.{ owned, tables });
    // Dropping the table drops its owned sequence.
    try run("DROP TABLE mt");
    try expect("SELECT count(*) FROM pg_class WHERE relname IN ('ms', 'mt')", "0");
    try run("CREATE SEQUENCE ms OWNED BY NONE");
    try expect("SELECT count(*) FROM pg_class WHERE relname = 'ms'", "1");
    // CREATE SCHEMA elements must not name another schema; IF NOT EXISTS
    // takes none; AUTHORIZATION CURRENT_ROLE names the schema.
    const schemas = "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'ns%'";
    try rejectsSaying("CREATE SCHEMA nsa CREATE TABLE other.t (id INT)", error.InvalidSchemaDefinition, "CREATE specifies a schema (other) different from the one being created (nsa)", null, schemas, "0");
    try rejectsSaying("CREATE SCHEMA nsa CREATE TABLE t (id INT) CREATE INDEX ON other.t (id)", error.InvalidSchemaDefinition, "CREATE specifies a schema (other) different from the one being created (nsa)", null, schemas, "0");
    try rejectsSaying("CREATE SCHEMA IF NOT EXISTS nsa CREATE TABLE t (id INT)", error.UnsupportedStatement, "CREATE SCHEMA IF NOT EXISTS cannot include schema elements", null, schemas, "0");
    // An element's error points into the CREATE SCHEMA statement
    // (namespace.out: LINE 2 under the element's `c`).
    try rejectsAt("CREATE SCHEMA nsb\n       CREATE VIEW nsv AS SELECT c FROM pg_class;", error.ColumnNotFound, 52);
    try expect(schemas, "0");
    try run("CREATE ROLE nsr SUPERUSER");
    try run("SET ROLE nsr");
    try run("CREATE SCHEMA AUTHORIZATION CURRENT_ROLE CREATE TABLE nsr.t (id INT)");
    try run("RESET ROLE");
    try expect("SELECT n.nspname, pg_get_userbyid(n.nspowner) FROM pg_namespace n WHERE n.nspname = 'nsr'", "nsr|nsr");
    try expect("SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'nsr'", "1");
    // Enum functions and ALTER TYPE messages (enum.c).
    try run("CREATE TYPE rainbow AS ENUM ('red', 'orange', 'yellow', 'green', 'blue', 'purple')");
    try expect("SELECT enum_first(NULL::rainbow), enum_last('green'::rainbow)", "red|purple");
    // A literal against an enum array reads as one of its labels.
    try expect("SELECT 'red' = ANY ('{red,green,blue}'::rainbow[]), 'yellow' = ANY ('{red,green,blue}'::rainbow[])", "t|f");
    try expect("SELECT 'blue' = ALL ('{blue,blue}'::rainbow[])", "t");
    try expect("SELECT enum_range(NULL::rainbow)", "{red,orange,yellow,green,blue,purple}");
    try expect("SELECT enum_range('orange'::rainbow, 'green'::rainbow)", "{orange,yellow,green}");
    try expect("SELECT enum_range(NULL, 'green'::rainbow)", "{red,orange,yellow,green}");
    try expect("SELECT enum_range('orange'::rainbow, NULL)", "{orange,yellow,green,blue,purple}");
    try expect("SELECT enum_range('green'::rainbow, 'orange'::rainbow)", "{}");
    try run("ALTER TYPE rainbow ADD VALUE 'indigo' BEFORE 'purple'");
    try expect("SELECT enum_range('blue'::rainbow, NULL)", "{blue,indigo,purple}");
    const labels = "SELECT count(*) FROM pg_enum";
    try rejectsSaying("ALTER TYPE rainbow ADD VALUE 'x' AFTER 'zeus'", error.InvalidParameterValue, "\"zeus\" is not an existing enum label", null, labels, "7");
    try rejectsSaying("ALTER TYPE rainbow ADD VALUE 'red'", error.DuplicateObject, "enum label \"red\" already exists", null, labels, "7");
    try run("ALTER TYPE rainbow ADD VALUE IF NOT EXISTS 'red'");
    try rejectsSaying("ALTER TYPE rainbow RENAME VALUE 'blue' TO 'green'", error.DuplicateObject, "enum label \"green\" already exists", null, labels, "7");
    try rejectsSaying("ALTER TYPE rainbow ADD VALUE 'plutoplutoplutoplutoplutoplutoplutoplutoplutoplutoplutoplutoplutopluto'", error.InvalidName,
        "invalid enum label \"plutoplutoplutoplutoplutoplutoplutoplutoplutoplutoplutoplutoplutopluto\"", "Labels must be 63 bytes or less.", labels, "7");
    try rejects("SELECT enum_first(NULL)", error.TypeMismatch, labels, "7");
    // CREATE / ALTER DOMAIN messages (DefineDomain, AlterDomainDropConstraint).
    try rejectsSaying("CREATE DOMAIN d_fail AS no_such_type", error.UndefinedObject, "type \"no_such_type\" does not exist", null, labels, "7");
    try rejectsSaying("CREATE DOMAIN d_fail AS anyelement", error.TypeMismatch, "\"anyelement\" is not a valid base type for a domain", null, labels, "7");
    try rejectsSaying("CREATE DOMAIN d_fail int4 COLLATE \"C\"", error.TypeMismatch, "collations are not supported by type integer", null, labels, "7");
    try rejectsSaying("CREATE DOMAIN d_fail AS int CONSTRAINT cc REFERENCES t(i)", error.Syntax, "foreign key constraints not possible for domains", null, labels, "7");
    try rejectsSaying("CREATE DOMAIN d_fail AS int4 NOT NULL NO INHERIT", error.InvalidObjectDefinition, "not-null constraints for domains cannot be marked NO INHERIT", null, labels, "7");
    try rejectsSaying("CREATE DOMAIN d_fail AS int4 NOT NULL NULL", error.Syntax, "conflicting NULL/NOT NULL constraints", null, labels, "7");
    try rejectsSaying("CREATE DOMAIN d_fail AS int4 NOT NULL DEFAULT 3 DEFAULT 3", error.Syntax, "multiple default expressions", null, labels, "7");
    try rejectsSaying("CREATE DOMAIN d_fail AS int4 UNIQUE", error.Syntax, "unique constraints not possible for domains", null, labels, "7");
    try rejectsSaying("CREATE DOMAIN d_fail AS int4 PRIMARY KEY", error.Syntax, "primary key constraints not possible for domains", null, labels, "7");
    try rejectsSaying("CREATE DOMAIN d_fail AS int4 CONSTRAINT cc GENERATED BY DEFAULT AS IDENTITY", error.Syntax, "specifying GENERATED not supported for domains", null, labels, "7");
    try rejectsSaying("CREATE DOMAIN d_fail AS int4 CONSTRAINT cc CHECK (VALUE > 1) NO INHERIT", error.InvalidObjectDefinition, "check constraints for domains cannot be marked NO INHERIT", null, labels, "7");
    try rejectsSaying("CREATE DOMAIN d_fail AS int4 CONSTRAINT cc CHECK (VALUE > 1) DEFERRABLE", error.Syntax, "specifying constraint deferrability not supported for domains", null, labels, "7");
    try run("CREATE DOMAIN con AS INT");
    try rejectsSaying("ALTER DOMAIN con DROP CONSTRAINT nonexistent", error.UndefinedObject, "constraint \"nonexistent\" of domain \"con\" does not exist", null, labels, "7");
    try run("ALTER DOMAIN con DROP CONSTRAINT IF EXISTS nonexistent");
    try rejectsSaying("ALTER DOMAIN nodomain DROP CONSTRAINT x", error.UndefinedObject, "type \"nodomain\" does not exist", null, labels, "7");
}

/// Generated columns and partition routing (round 11, ddl lane), as
/// PostgreSQL 18.7 reports them.
fn generatedAndRouting() !void {
    reset();
    // MergeAttributes: the generation conflict precedes the defaults merge.
    try run("CREATE TABLE gp0 (a int, b int GENERATED ALWAYS AS (55) STORED)");
    try run("CREATE TABLE gpy (x int, b int DEFAULT 55)");
    try rejectsSaying("CREATE TABLE gc0 () INHERITS (gp0, gpy)", error.TypeMismatch, "inherited column \"b\" has a generation conflict", null, "SELECT count(*) FROM pg_class WHERE relname = 'gc0'", "0");
    // DefineIndex / ATAddForeignKeyConstraint refusals.
    try rejectsSaying("CREATE TABLE gv1 (a int, b int GENERATED ALWAYS AS (a * 2) VIRTUAL, PRIMARY KEY (a, b))", error.UnsupportedStatement, "primary keys on virtual generated columns are not supported", null, "SELECT count(*) FROM pg_class WHERE relname = 'gv1'", "0");
    try rejectsSaying("CREATE TABLE gv1 (a int, b int GENERATED ALWAYS AS (a * 2) VIRTUAL, UNIQUE (b))", error.UnsupportedStatement, "unique constraints on virtual generated columns are not supported", null, "SELECT count(*) FROM pg_class WHERE relname = 'gv1'", "0");
    try run("CREATE TABLE gref (x int PRIMARY KEY)");
    try rejectsSaying("CREATE TABLE gf1 (a int, b int GENERATED ALWAYS AS (a * 2) STORED, FOREIGN KEY (b) REFERENCES gref (x) ON UPDATE CASCADE)", error.Syntax, "invalid ON UPDATE action for foreign key constraint containing generated column", null, "SELECT count(*) FROM pg_class WHERE relname = 'gf1'", "0");
    try rejectsSaying("CREATE TABLE gf1 (a int, b int GENERATED ALWAYS AS (a * 2) STORED, FOREIGN KEY (b) REFERENCES gref (x) ON DELETE SET NULL)", error.Syntax, "invalid ON DELETE action for foreign key constraint containing generated column", null, "SELECT count(*) FROM pg_class WHERE relname = 'gf1'", "0");
    try rejectsSaying("CREATE TABLE gf1 (a int, b int GENERATED ALWAYS AS (a * 2) VIRTUAL, FOREIGN KEY (b) REFERENCES gref (x))", error.UnsupportedStatement, "foreign key constraints on virtual generated columns are not supported", null, "SELECT count(*) FROM pg_class WHERE relname = 'gf1'", "0");
    // CheckAttributeType (CHKATYPE_IS_VIRTUAL).
    try run("CREATE DOMAIN gdom AS int CHECK (VALUE < 10)");
    try rejectsSaying("CREATE TABLE gd1 (a int, b gdom GENERATED ALWAYS AS (a * 2) VIRTUAL)", error.UnsupportedStatement, "virtual generated column \"b\" cannot have a domain type", null, "SELECT count(*) FROM pg_class WHERE relname = 'gd1'", "0");
    // check_virtual_generated_security: built-in functions and types only.
    try run("CREATE FUNCTION gvf(a int) RETURNS int AS $$ SELECT a * 3 $$ IMMUTABLE LANGUAGE SQL");
    try rejectsSaying("CREATE TABLE gu1 (a int, b int GENERATED ALWAYS AS (gvf(a)) VIRTUAL)", error.UnsupportedStatement, "generation expression uses user-defined function", "Virtual generated columns that make use of user-defined functions are not yet supported.", "SELECT count(*) FROM pg_class WHERE relname = 'gu1'", "0");
    try rejectsSaying("CREATE TABLE gu2 (a gdom, b gdom, c int GENERATED ALWAYS AS (greatest(a, b)) VIRTUAL)", error.UnsupportedStatement, "generation expression uses user-defined type", "Virtual generated columns that make use of user-defined types are not yet supported.", "SELECT count(*) FROM pg_class WHERE relname = 'gu2'", "0");
    try run("CREATE TABLE gu3 (a int, b int GENERATED ALWAYS AS (gvf(a)) STORED)");
    // ADD COLUMN keeps VIRTUAL.
    try run("CREATE TABLE gadd (a int)");
    try run("ALTER TABLE gadd ADD COLUMN b int GENERATED ALWAYS AS (a * 3) VIRTUAL");
    try expect("SELECT attgenerated FROM pg_attribute WHERE attrelid = 'gadd'::regclass AND attname = 'b'", "v");
    // SET EXPRESSION to NULL in a NOT NULL column (ATRewriteTable).
    try run("CREATE TABLE gnn (a int, b int GENERATED ALWAYS AS (a) STORED NOT NULL)");
    try run("INSERT INTO gnn (a) VALUES (1)");
    try rejectsSaying("ALTER TABLE gnn ALTER COLUMN b SET EXPRESSION AS (NULL::int)", error.NotNullViolation, "column \"b\" of relation \"gnn\" contains null values", null, "SELECT b FROM gnn", "1");
    // DROP EXPRESSION recurses into the children; ONLY and a child are refused.
    try run("CREATE TABLE gxp (a int, b int GENERATED ALWAYS AS (a * 2) STORED)");
    try run("CREATE TABLE gxc () INHERITS (gxp)");
    try rejectsSaying("ALTER TABLE ONLY gxp ALTER COLUMN b DROP EXPRESSION", error.InvalidTableDefinition, "ALTER TABLE / DROP EXPRESSION must be applied to child tables too", null, "SELECT count(*) FROM gxc", "0");
    try rejectsSaying("ALTER TABLE gxc ALTER COLUMN b DROP EXPRESSION", error.InvalidTableDefinition, "cannot drop generation expression from inherited column", null, "SELECT count(*) FROM gxc", "0");
    try run("ALTER TABLE gxp ALTER COLUMN b DROP EXPRESSION");
    try run("INSERT INTO gxc (a, b) VALUES (1, 5)");
    try expect("SELECT a, b FROM gxc", "1|5");
    // expandTableLikeClause: a copied CHECK is valid.
    try run("CREATE TABLE glk (a int)");
    try run("ALTER TABLE glk ADD CONSTRAINT glk_cc CHECK (a > 0) NOT VALID");
    try run("CREATE TABLE glk2 (LIKE glk INCLUDING CONSTRAINTS)");
    try expect("SELECT convalidated FROM pg_constraint WHERE conname = 'glk_cc' AND conrelid = 'glk2'::regclass", "t");
    // A row routed to a partition meets the partition's constraints.
    try run("CREATE TABLE gpt (a int, b int NOT NULL) PARTITION BY LIST (a)");
    try run("CREATE TABLE gpt1 PARTITION OF gpt FOR VALUES IN (1)");
    try run("ALTER TABLE gpt1 ADD CONSTRAINT gpt1_b CHECK (b < 5)");
    try rejectsSaying("INSERT INTO gpt VALUES (1, 10)", error.CheckViolation, "new row for relation \"gpt1\" violates check constraint \"gpt1_b\"", "Failing row contains (1, 10).", "SELECT count(*) FROM gpt", "0");
    try rejectsSaying("INSERT INTO gpt VALUES (1, NULL)", error.NotNullViolation, "null value in column \"b\" of relation \"gpt1\" violates not-null constraint", "Failing row contains (1, null).", "SELECT count(*) FROM gpt", "0");
    try run("INSERT INTO gpt VALUES (1, 3)");
    try expect("SELECT a, b FROM gpt1", "1|3");
}

/// Identity columns of partitioned tables (round 13, ddl lane): the
/// partitions share the partitioned table's sequence; a partition alone
/// or ONLY the partitioned table cannot change it; DETACH removes it.
fn identityPartitions() !void {
    reset();
    try run("CREATE TABLE pit (f1 int NOT NULL, f2 text, f3 bigint GENERATED ALWAYS AS IDENTITY) PARTITION BY RANGE (f1)");
    try run("CREATE TABLE pit_p1 PARTITION OF pit FOR VALUES FROM (0) TO (10)");
    try run("INSERT INTO pit (f1, f2) VALUES (1, 'root')");
    try run("INSERT INTO pit_p1 (f1, f2) VALUES (2, 'leaf')");
    try run("CREATE TABLE pit_p2 (f3 bigint NOT NULL, f2 text, f1 int NOT NULL)");
    try run("ALTER TABLE pit ATTACH PARTITION pit_p2 FOR VALUES FROM (10) TO (20)");
    try run("INSERT INTO pit_p2 (f1, f2) VALUES (11, 'attached')");
    try expect("SELECT f1, f3 FROM pit ORDER BY f1", "1|1;2|2;11|3");
    try expect("SELECT attidentity FROM pg_attribute WHERE attrelid = 'pit_p2'::regclass AND attname = 'f3'", "a");
    try rejectsSaying("ALTER TABLE pit_p1 ALTER COLUMN f3 SET GENERATED BY DEFAULT", error.InvalidTableDefinition, "cannot change identity column of a partition", null, "SELECT count(*) FROM pit", "3");
    try rejectsSaying("ALTER TABLE ONLY pit ALTER COLUMN f3 DROP IDENTITY", error.InvalidTableDefinition, "cannot drop identity from a column of only the partitioned table", "Do not specify the ONLY keyword.", "SELECT count(*) FROM pit", "3");
    try rejectsSaying("ALTER TABLE pit_p1 ALTER COLUMN f3 ADD GENERATED BY DEFAULT AS IDENTITY", error.InvalidTableDefinition, "cannot add identity to a column of a partition", null, "SELECT count(*) FROM pit", "3");
    try run("ALTER TABLE pit DETACH PARTITION pit_p2");
    try rejects("INSERT INTO pit_p2 (f1, f2) VALUES (12, 'detached')", error.NotNullViolation, "SELECT count(*) FROM pit_p2", "1");
    // ADD / DROP IDENTITY on the partitioned table reach its partitions.
    try run("CREATE TABLE pit3 (f1 int NOT NULL, f3 int NOT NULL) PARTITION BY RANGE (f1)");
    try run("CREATE TABLE pit3_p1 PARTITION OF pit3 FOR VALUES FROM (0) TO (10)");
    try run("ALTER TABLE pit3 ALTER COLUMN f3 ADD GENERATED ALWAYS AS IDENTITY");
    try run("INSERT INTO pit3 (f1) VALUES (1)");
    try run("INSERT INTO pit3_p1 (f1) VALUES (2)");
    try expect("SELECT f1, f3 FROM pit3 ORDER BY f1", "1|1;2|2");
    try run("ALTER TABLE pit3 ALTER COLUMN f3 DROP IDENTITY");
    try rejects("INSERT INTO pit3_p1 (f1) VALUES (3)", error.NotNullViolation, "SELECT count(*) FROM pit3", "2");
    // SET / DROP DEFAULT on a partitioned table (identity.out pitest1).
    try rejectsSaying("ALTER TABLE pit ALTER COLUMN f3 SET DEFAULT 10000", error.Syntax, "column \"f3\" of relation \"pit\" is an identity column", null, "SELECT count(*) FROM pit", "2");
    try run("ALTER TABLE pit ALTER COLUMN f2 SET DEFAULT 'dflt'");
    try run("INSERT INTO pit_p1 (f1) VALUES (3)");
    try run("INSERT INTO pit (f1) VALUES (4)");
    try expect("SELECT f1, f2 FROM pit WHERE f1 > 2 ORDER BY f1", "3|dflt;4|dflt");
    try run("ALTER TABLE pit ALTER COLUMN f2 DROP DEFAULT");
    try run("INSERT INTO pit_p1 (f1) VALUES (5)");
    try expect("SELECT f2 IS NULL FROM pit WHERE f1 = 5", "t");
    // EXCLUDE USING gist (c WITH &&) over a circle column (round 13).
    try run("CREATE TABLE exc_circle (c circle, EXCLUDE USING gist (c WITH &&))");
    try run("INSERT INTO exc_circle VALUES ('<(0,0),5>')");
    try rejects("INSERT INTO exc_circle VALUES ('<(3,0),1>')", error.ExclusionViolation, "SELECT count(*) FROM exc_circle", "1");
    try run("INSERT INTO exc_circle VALUES ('<(20,0),1>')");
}

// ---- NOT NULL ... NOT VALID (PostgreSQL 18.7 constraints.out, round 14) ----

fn notNullNotValid() !void {
    reset();
    const info = "SELECT conrelid::regclass::text, conname, convalidated, conislocal, coninhcount FROM pg_constraint WHERE contype = 'n' AND conrelid::regclass::text LIKE 'nnv%' ORDER BY 1, 2";
    try run("CREATE TABLE nnv (a int, b int)");
    try run("INSERT INTO nnv VALUES (NULL, 1), (300, 3)");
    try rejectsSaying("ALTER TABLE nnv ADD CONSTRAINT nn NOT NULL a", error.NotNullViolation, "column \"a\" of relation \"nnv\" contains null values", null, info, "");
    try run("ALTER TABLE nnv ADD CONSTRAINT nn NOT NULL a NOT VALID");
    try expect(info, "nnv|nn|f|t|0");
    try expect("SELECT attnotnull FROM pg_attribute WHERE attrelid = 'nnv'::regclass AND attname = 'a'", "t");
    // Even an invalid not-null forbids new nulls.
    try rejects("INSERT INTO nnv VALUES (NULL, 4)", error.NotNullViolation, "SELECT count(*) FROM nnv", "2");
    try rejectsSaying("ALTER TABLE nnv ADD CONSTRAINT nn1 NOT NULL a NOT VALID NO INHERIT", error.ObjectNotInPrerequisiteState, "cannot change NO INHERIT status of NOT NULL constraint \"nn\" on relation \"nnv\"",
        "You might need to make the existing constraint inheritable using ALTER TABLE ... ALTER CONSTRAINT ... INHERIT.", info, "nnv|nn|f|t|0");
    try rejectsSaying("ALTER TABLE nnv ADD CONSTRAINT nn NOT NULL a", error.ObjectNotInPrerequisiteState, "incompatible NOT VALID constraint \"nn\" on relation \"nnv\"",
        "You might need to validate it using ALTER TABLE ... VALIDATE CONSTRAINT.", info, "nnv|nn|f|t|0");
    try rejectsSaying("ALTER TABLE nnv ADD PRIMARY KEY (a)", error.ObjectNotInPrerequisiteState, "cannot create primary key on column \"a\"",
        "The constraint \"nn\" on column \"a\" of table \"nnv\", marked NOT VALID, is incompatible with a primary key.", info, "nnv|nn|f|t|0");
    try rejectsSaying("ALTER TABLE nnv ALTER COLUMN a ADD GENERATED ALWAYS AS IDENTITY", error.ObjectNotInPrerequisiteState, "incompatible NOT VALID constraint \"nn\" on relation \"nnv\"",
        "You might need to validate it using ALTER TABLE ... VALIDATE CONSTRAINT.", info, "nnv|nn|f|t|0");
    // SET NOT NULL and VALIDATE CONSTRAINT scan the rows.
    try rejectsSaying("ALTER TABLE nnv ALTER a SET NOT NULL", error.NotNullViolation, "column \"a\" of relation \"nnv\" contains null values", null, info, "nnv|nn|f|t|0");
    try rejectsSaying("ALTER TABLE nnv VALIDATE CONSTRAINT nn", error.NotNullViolation, "column \"a\" of relation \"nnv\" contains null values", null, info, "nnv|nn|f|t|0");
    // LIKE and inheritance children get the constraint valid.
    try run("CREATE TABLE nnv_copy (LIKE nnv)");
    try run("CREATE TABLE nnv_child (a int, b int) INHERITS (nnv)");
    try expect(info, "nnv|nn|f|t|0;nnv_child|nn|t|f|1;nnv_copy|nn|t|t|0");
    // A child added later needs a not-null of its own; NOT VALID merges.
    try run("CREATE TABLE nnv_child2 (c int, b int, a int)");
    try rejectsSaying("ALTER TABLE nnv_child2 INHERIT nnv", error.TypeMismatch, "column \"a\" in child table \"nnv_child2\" must be marked NOT NULL", null, "SELECT count(*) FROM pg_inherits WHERE inhrelid = 'nnv_child2'::regclass", "0");
    try run("ALTER TABLE nnv_child2 ADD NOT NULL a NOT VALID");
    try run("ALTER TABLE nnv_child2 INHERIT nnv");
    try expect("SELECT conname, convalidated, conislocal, coninhcount FROM pg_constraint WHERE contype = 'n' AND conrelid = 'nnv_child2'::regclass", "nnv_child2_a_not_null|f|t|1");
    try sameState(&.{info});
    try run("UPDATE nnv SET a = 100 WHERE b = 1");
    try run("ALTER TABLE nnv VALIDATE CONSTRAINT nn");
    try expect(info, "nnv|nn|t|t|0;nnv_child|nn|t|f|1;nnv_child2|nnv_child2_a_not_null|t|t|1;nnv_copy|nn|t|t|0");
    try run("ALTER TABLE nnv ADD PRIMARY KEY (a)");
    // PREPARE ... (regclass[]): EXECUTE reads its argument through regclassin.
    _ = try query(&db, "PREPARE nninfo(regclass[]) AS SELECT conrelid::regclass::text AS tabname, conname, convalidated FROM pg_constraint WHERE conrelid = ANY($1) AND contype = 'n' ORDER BY conrelid::regclass::text COLLATE \"C\", conname");
    try expect("EXECUTE nninfo('{nnv_copy, nnv}')", "nnv|nn|t;nnv_copy|nn|t");
    // A valid parent constraint does not merge into a NOT VALID one.
    try run("CREATE TABLE nnv_pp (a int, b int, NOT NULL a) PARTITION BY LIST (a)");
    try run("CREATE TABLE nnv_pp1 (a int, b int)");
    try run("ALTER TABLE nnv_pp1 ADD CONSTRAINT nn1 NOT NULL a NOT VALID");
    try rejectsSaying("ALTER TABLE nnv_pp ATTACH PARTITION nnv_pp1 FOR VALUES IN (NULL, 5)", error.InvalidObjectDefinition, "constraint \"nn1\" conflicts with NOT VALID constraint on child table \"nnv_pp1\"", null,
        "SELECT count(*) FROM pg_inherits WHERE inhrelid = 'nnv_pp1'::regclass", "0");
    try run("ALTER TABLE nnv_pp1 VALIDATE CONSTRAINT nn1");
    try run("ALTER TABLE nnv_pp ATTACH PARTITION nnv_pp1 FOR VALUES IN (NULL, 5)");
    // A NOT VALID constraint added to a parent reaches its descendants
    // NOT VALID; SET NOT NULL validates them all.
    try run("CREATE TABLE nnv_ip (i int)");
    try run("CREATE TABLE nnv_ic (i int) INHERITS (nnv_ip)");
    try run("ALTER TABLE nnv_ip ADD CONSTRAINT nn NOT NULL i NOT VALID");
    try expect("SELECT conrelid::regclass::text, convalidated, conislocal, coninhcount FROM pg_constraint WHERE contype = 'n' AND conrelid IN ('nnv_ip'::regclass, 'nnv_ic'::regclass) ORDER BY 1", "nnv_ic|f|f|1;nnv_ip|f|t|0");
    try rejectsSaying("ALTER TABLE nnv_ic ADD CONSTRAINT nn1 NOT NULL i", error.ObjectNotInPrerequisiteState, "incompatible NOT VALID constraint \"nn\" on relation \"nnv_ic\"",
        "You might need to validate it using ALTER TABLE ... VALIDATE CONSTRAINT.", "SELECT count(*) FROM nnv_ic", "0");
    try sameState(&.{"SELECT conrelid::regclass::text, conname, convalidated FROM pg_constraint WHERE contype = 'n' ORDER BY 1, 2"});
    try run("ALTER TABLE nnv_ip ALTER i SET NOT NULL");
    try expect("SELECT conrelid::regclass::text, convalidated FROM pg_constraint WHERE contype = 'n' AND conrelid IN ('nnv_ip'::regclass, 'nnv_ic'::regclass) ORDER BY 1", "nnv_ic|t;nnv_ip|t");
    try sameState(&.{"SELECT conrelid::regclass::text, conname, convalidated FROM pg_constraint WHERE contype = 'n' ORDER BY 1, 2"});
}

// ---- Keys added to partitioned tables (PostgreSQL 18.7 indexing.out, round 14)

fn partitionedKeysAdded() !void {
    reset();
    const keys = "SELECT conname, contype FROM pg_constraint WHERE conrelid = 'pka'::regclass AND contype IN ('p', 'u', 'x') ORDER BY 1";
    try run("CREATE TABLE pka (a int, b int, c text) PARTITION BY RANGE (a, b)");
    try rejectsSaying("ALTER TABLE pka ADD PRIMARY KEY (a)", error.UnsupportedStatement, "unique constraint on partitioned table must include all partitioning columns",
        "PRIMARY KEY constraint on table \"pka\" lacks column \"b\" which is part of the partition key.", keys, "");
    try run("ALTER TABLE pka ADD PRIMARY KEY (a, b)");
    try expect(keys, "pka_pkey|p");
    try expect("SELECT string_agg(attname || ':' || attnotnull::text, ',' ORDER BY attnum) FROM pg_attribute WHERE attrelid = 'pka'::regclass AND attnum > 0", "a:true,b:true,c:false");
    try run("CREATE TABLE pka1 PARTITION OF pka FOR VALUES FROM (0, 0) TO (1000, 1000)");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'pka1'::regclass AND contype = 'p'", "pka1_pkey");
    try run("CREATE TABLE pku (a int, b int) PARTITION BY RANGE (a, b)");
    try rejectsSaying("ALTER TABLE pku ADD UNIQUE (a)", error.UnsupportedStatement, "unique constraint on partitioned table must include all partitioning columns",
        "UNIQUE constraint on table \"pku\" lacks column \"b\" which is part of the partition key.", "SELECT count(*) FROM pg_constraint WHERE conrelid = 'pku'::regclass", "0");
    try run("ALTER TABLE pku ADD UNIQUE (b, a)");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'pku'::regclass AND contype = 'u'", "pku_b_a_key");
    // A partitioned partition's own key must be covered by the clone.
    try run("CREATE TABLE pkp (a int, b int, PRIMARY KEY (a)) PARTITION BY RANGE (a)");
    try rejectsSaying("CREATE TABLE pkp2 PARTITION OF pkp FOR VALUES FROM (0) TO (1000) PARTITION BY RANGE (b)", error.UnsupportedStatement, "unique constraint on partitioned table must include all partitioning columns",
        "PRIMARY KEY constraint on table \"pkp2\" lacks column \"b\" which is part of the partition key.", "SELECT count(*) FROM pg_class WHERE relname = 'pkp2'", "0");
    try run("CREATE TABLE pkq (a int UNIQUE, b int) PARTITION BY RANGE (a)");
    try run("CREATE TABLE pkq1 (a int NOT NULL, b int, UNIQUE (a, b)) PARTITION BY RANGE (a, b)");
    try rejectsSaying("ALTER TABLE pkq ATTACH PARTITION pkq1 FOR VALUES FROM (1) TO (1000)", error.UnsupportedStatement, "unique constraint on partitioned table must include all partitioning columns",
        "UNIQUE constraint on table \"pkq1\" lacks column \"b\" which is part of the partition key.", "SELECT count(*) FROM pg_inherits WHERE inhrelid = 'pkq1'::regclass", "0");
    // With partitions: each gets the key (an equal one it has is kept);
    // their rows are checked (constraints.out cnn2_parted).
    try run("CREATE TABLE pkr (a int) PARTITION BY LIST (a)");
    try run("CREATE TABLE pkr1 PARTITION OF pkr FOR VALUES IN (1, NULL)");
    try run("INSERT INTO pkr1 VALUES (NULL)");
    try rejectsSaying("ALTER TABLE pkr ADD PRIMARY KEY (a)", error.NotNullViolation, "column \"a\" of relation \"pkr1\" contains null values", null,
        "SELECT count(*) FROM pg_constraint WHERE contype = 'p' AND conrelid::regclass::text LIKE 'pkr%'", "0");
    try run("DELETE FROM pkr1");
    try run("CREATE TABLE pkr2 PARTITION OF pkr FOR VALUES IN (2)");
    try run("ALTER TABLE pkr2 ADD PRIMARY KEY (a)");
    try run("ALTER TABLE pkr ADD PRIMARY KEY (a)");
    try expect("SELECT conrelid::regclass::text, conname FROM pg_constraint WHERE contype = 'p' AND conrelid::regclass::text LIKE 'pkr%' ORDER BY 1", "pkr|pkr_pkey;pkr1|pkr1_pkey;pkr2|pkr2_pkey");
    try run("INSERT INTO pkr VALUES (1)");
    try rejects("INSERT INTO pkr VALUES (1)", error.PrimaryKeyViolation, "SELECT count(*) FROM pkr", "1");
    try sameState(&.{ keys, "SELECT conname FROM pg_constraint WHERE conrelid = 'pku'::regclass ORDER BY 1", "SELECT conrelid::regclass::text, conname FROM pg_constraint WHERE contype = 'p' ORDER BY 1, 2" });
}

// ---- round 16 (ddl lane): partition keys, NOT NULL inheritance ------------

fn round16Partitions() !void {
    reset();
    // create_table.sql: a SQL function inlines to an immutable expression
    // (contain_mutable_functions_after_planning); the key depends on it.
    try run("CREATE FUNCTION plusone(a int) RETURNS int AS $$ SELECT a+1; $$ LANGUAGE SQL");
    try run("CREATE TABLE partitioned (a int) PARTITION BY RANGE (plusone(a))");
    try rejectsSaying("DROP FUNCTION plusone(int)", error.DependentObjects, "cannot drop function plusone(integer) because other objects depend on it",
        "table partitioned depends on function plusone(integer)", "SELECT count(*) FROM pg_proc WHERE proname = 'plusone'", "1");
    try run("DROP TABLE partitioned");
    try run("DROP FUNCTION plusone(int)");
    try run("CREATE FUNCTION retset(a int) RETURNS SETOF int AS $$ SELECT 1; $$ LANGUAGE SQL IMMUTABLE");
    try rejectsSaying("CREATE TABLE partitioned (a int) PARTITION BY RANGE (retset(a))", error.UnsupportedStatement,
        "set-returning functions are not allowed in partition key expressions", null, "SELECT count(*) FROM pg_class WHERE relname = 'partitioned'", "0");
    // A domain over a key column: the table depends on it as a whole.
    try run("CREATE DOMAIN intdom1 AS int");
    try run("CREATE TABLE partitioned (a intdom1, b text) PARTITION BY RANGE (a)");
    try rejectsSaying("DROP DOMAIN intdom1", error.DependentObjects, "cannot drop type intdom1 because other objects depend on it",
        "table partitioned depends on type intdom1", "SELECT count(*) FROM pg_class WHERE relname = 'partitioned'", "1");
    try run("DROP DOMAIN intdom1 CASCADE");
    try expect("SELECT count(*) FROM pg_class WHERE relname = 'partitioned'", "0");
    // Partition NOT NULLs: attached ones are inherited only (conislocal
    // false), detached ones local again.
    const nn = "SELECT conislocal, coninhcount FROM pg_constraint WHERE conrelid = 'pnn_1'::regclass AND contype = 'n'";
    try run("CREATE TABLE pnn (a int NOT NULL) PARTITION BY LIST (a)");
    try run("CREATE TABLE pnn_1 (a int NOT NULL)");
    try run("ALTER TABLE pnn ATTACH PARTITION pnn_1 FOR VALUES IN (1)");
    try expect(nn, "f|1");
    try run("ALTER TABLE pnn DETACH PARTITION pnn_1");
    try expect(nn, "t|0");
    // constraints.sql: ONLY ... ADD PRIMARY KEY checks the partitions'
    // NOT NULLs (verifyNotNullPKCompatible).
    try run("CREATE TABLE pp_nn (a int) PARTITION BY HASH (a)");
    try run("CREATE TABLE pp_nn_1 PARTITION OF pp_nn FOR VALUES WITH (MODULUS 2, REMAINDER 0)");
    try run("ALTER TABLE pp_nn_1 ADD CONSTRAINT nn NOT NULL a NOT VALID");
    try rejectsSaying("ALTER TABLE ONLY pp_nn ADD PRIMARY KEY (a)", error.ObjectNotInPrerequisiteState, "cannot create primary key on column \"a\"",
        "The constraint \"nn\" on column \"a\" of table \"pp_nn_1\", marked NOT VALID, is incompatible with a primary key.",
        "SELECT count(*) FROM pg_constraint WHERE contype = 'p'", "0");
    try run("DROP TABLE pp_nn");
    // create_table_like.sql: LIKE copies NO INHERIT constraints, which a
    // partitioned table refuses.
    try run("CREATE TABLE noinh (a int CHECK (a > 0) NO INHERIT, c int NOT NULL NO INHERIT)");
    try rejectsSaying("CREATE TABLE noinh_p (LIKE noinh INCLUDING ALL) PARTITION BY LIST (a)", error.UnsupportedStatement,
        "not-null constraints on partitioned tables cannot be NO INHERIT", null, "SELECT count(*) FROM pg_class WHERE relname = 'noinh_p'", "0");
    try run("ALTER TABLE noinh ALTER COLUMN c DROP NOT NULL");
    try rejectsSaying("CREATE TABLE noinh_p (LIKE noinh INCLUDING ALL) PARTITION BY LIST (a)", error.InvalidTableDefinition,
        "cannot add NO INHERIT constraint to partitioned table \"noinh_p\"", null, "SELECT count(*) FROM pg_class WHERE relname = 'noinh_p'", "0");
    // identity.sql: an identity sequence of an unlogged table is unlogged.
    try run("CREATE UNLOGGED TABLE iu (a int GENERATED ALWAYS AS IDENTITY)");
    try expect("SELECT relname, relpersistence FROM pg_class WHERE relname LIKE 'iu%' ORDER BY 1", "iu|u;iu_a_seq|u");
    // identity.sql / sequence.sql: ALTER SEQUENCE SET LOGGED | UNLOGGED
    // and CREATE UNLOGGED SEQUENCE set the sequence's own relpersistence.
    try run("ALTER SEQUENCE iu_a_seq SET LOGGED");
    try run("CREATE UNLOGGED SEQUENCE su");
    try run("CREATE SEQUENCE sl");
    try run("ALTER SEQUENCE sl SET UNLOGGED");
    const seq_persistence = "SELECT relname, relpersistence FROM pg_class WHERE relname IN ('iu', 'iu_a_seq', 'su', 'sl') ORDER BY 1";
    try expect(seq_persistence, "iu|u;iu_a_seq|p;sl|u;su|u");
    // MERGE ... INSERT OVERRIDING SYSTEM | USER VALUE (identity.sql).
    try run("CREATE TABLE im (a int GENERATED ALWAYS AS IDENTITY, b text)");
    try run("MERGE INTO im t USING (SELECT 30 AS s_a, 'm' AS s_b) s ON t.a = s.s_a WHEN NOT MATCHED THEN INSERT (a, b) OVERRIDING USER VALUE VALUES (s.s_a, s.s_b)");
    try run("MERGE INTO im t USING (SELECT 30 AS s_a, 'm' AS s_b) s ON t.a = s.s_a WHEN NOT MATCHED THEN INSERT (a, b) OVERRIDING SYSTEM VALUE VALUES (s.s_a, s.s_b)");
    try expect("SELECT a, b FROM im ORDER BY a", "1|m;30|m");
    try sameState(&.{ nn, seq_persistence, "SELECT a, b FROM im ORDER BY a", "SELECT relname FROM pg_class WHERE relname LIKE 'p%' ORDER BY 1", "SELECT proname FROM pg_proc WHERE proname = 'retset'" });
}

/// Round 17 (ddl lane).
fn round17Ddl() !void {
    reset();
    // alter_table.sql: a tid column (ADD COLUMN l tid).
    try run("CREATE TABLE tidcol (a int)");
    try run("ALTER TABLE tidcol ADD COLUMN l tid");
    try run("INSERT INTO tidcol VALUES (1, '(1,1)')");
    try expect("SELECT a, l, pg_typeof(l) FROM tidcol", "1|(1,1)|tid");
    try sameState(&.{"SELECT a, l FROM tidcol"});
    // alter_table.sql: a whole-row reference in USING (0A000).
    try run("CREATE TABLE test_type_diff2 (int_four int4)");
    try rejectsSaying("ALTER TABLE test_type_diff2 ALTER COLUMN int_four TYPE int4 USING (pg_column_size(test_type_diff2))", error.UnsupportedStatement,
        "cannot convert whole-row table reference", "USING expression contains a whole-row table reference.",
        "SELECT format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid = 'test_type_diff2'::regclass AND attnum = 1", "integer");
    try run("ALTER TABLE test_type_diff2 ALTER COLUMN int_four TYPE int8 USING int_four::int8");
}

/// indexing.sql / create_index.sql / psql.sql (round 19): partition keys
/// attach to the parent's key (pg_inherits, conislocal, coninhcount,
/// conparentid) and cannot be dropped alone; ATTACH refuses a lower
/// partition with another primary key; EXCLUDE WITH -|-; REPLICA IDENTITY
/// on a partitioned table; an index column's type is its operator class's
/// storage type; a dropped no-op cast keeps its COLLATE;
/// pg_available_extensions() in FROM.
fn round19Near() !void {
    reset();
    const keys = "SELECT c.conrelid::regclass::text, c.conname, c.conislocal, c.coninhcount, coalesce(p.conname, '-'), coalesce(i.inhparent::regclass::text, '-') " ++
        "FROM pg_constraint c LEFT JOIN pg_constraint p ON p.oid = c.conparentid LEFT JOIN pg_inherits i ON i.inhrelid = c.conindid " ++
        "WHERE c.contype = 'p' AND c.conrelid::regclass::text LIKE 'kp%' ORDER BY 1";
    try run("CREATE TABLE kp (i int) PARTITION BY HASH (i)");
    try run("CREATE TABLE kp0 PARTITION OF kp FOR VALUES WITH (MODULUS 2, REMAINDER 0)");
    try run("CREATE TABLE kp1 PARTITION OF kp FOR VALUES WITH (MODULUS 2, REMAINDER 1)");
    try run("ALTER TABLE kp0 ADD PRIMARY KEY (i)");
    try run("ALTER TABLE kp ADD PRIMARY KEY (i)");
    const attached = "kp|kp_pkey|t|0|-|-;kp0|kp0_pkey|f|1|kp_pkey|kp_pkey;kp1|kp1_pkey|f|1|kp_pkey|kp_pkey";
    try expect(keys, attached);
    try expect("SELECT connoinherit FROM pg_constraint WHERE conname IN ('kp_pkey', 'kp1_pkey') ORDER BY conname", "f;t");
    try rejectsSaying("DROP INDEX kp1_pkey", error.DependentObjects, "cannot drop index kp1_pkey because index kp_pkey requires it", "You can drop index kp_pkey instead.", keys, attached);
    try rejectsSaying("ALTER TABLE kp0 DROP CONSTRAINT kp0_pkey", error.InvalidTableDefinition, "cannot drop inherited constraint \"kp0_pkey\" of relation \"kp0\"", null, keys, attached);
    try run("ALTER TABLE kp DROP CONSTRAINT kp_pkey");
    try expect(keys, "");
    try sameState(&.{ keys, "SELECT count(*) FROM pg_inherits" });
    // A lower partition's other primary key refuses the attach.
    try run("CREATE TABLE ka (a int, b int, PRIMARY KEY (a)) PARTITION BY RANGE (a)");
    try run("CREATE TABLE ka1 (a int NOT NULL, b int) PARTITION BY RANGE (a)");
    try run("CREATE TABLE ka11 (a int NOT NULL, b int PRIMARY KEY)");
    try run("ALTER TABLE ka1 ATTACH PARTITION ka11 FOR VALUES FROM (0) TO (1000)");
    try rejectsSaying("ALTER TABLE ka ATTACH PARTITION ka1 FOR VALUES FROM (0) TO (10000)", error.InvalidTableDefinition, "multiple primary keys for table \"ka11\" are not allowed", null,
        "SELECT count(*) FROM pg_inherits WHERE inhrelid = 'ka1'::regclass", "0");
    // EXCLUDE WITH -|-: adjacent ranges conflict; no partition key match.
    try rejectsSaying("CREATE TABLE kx (a int4range, EXCLUDE USING gist (a WITH -|-)) PARTITION BY RANGE (a)", error.UnsupportedStatement,
        "cannot match partition key to index on column \"a\" using non-equal operator \"-|-\"", null, "SELECT count(*) FROM pg_class WHERE relname = 'kx'", "0");
    try run("CREATE TABLE ky (a int4range, EXCLUDE USING gist (a WITH -|-))");
    try run("INSERT INTO ky VALUES ('[1,2)'), ('[5,6)')");
    try rejects("INSERT INTO ky VALUES ('[2,3)')", error.ExclusionViolation, "SELECT count(*) FROM ky", "2");
    try expect("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'ky'::regclass", "EXCLUDE USING gist (a WITH -|-)");
    // REPLICA IDENTITY on a partitioned table (never recurses).
    try run("CREATE TABLE kr (a int) PARTITION BY LIST (a)");
    try run("CREATE TABLE kr1 PARTITION OF kr FOR VALUES IN (1)");
    try run("ALTER TABLE kr REPLICA IDENTITY FULL");
    try expect("SELECT relname, relreplident FROM pg_class WHERE relname IN ('kr', 'kr1') ORDER BY 1", "kr|f;kr1|d");
    // gin array_ops stores the element type.
    try run("CREATE TABLE kg (arr int[])");
    try run("CREATE INDEX kg_idx ON kg USING gin (arr)");
    try expect("SELECT atttypid::regtype::text FROM pg_attribute WHERE attrelid = 'kg_idx'::regclass", "integer");
    // A no-op cast dropped from the deparse keeps its COLLATE.
    try run("CREATE TABLE kc (c1 int, c2 text)");
    try run("CREATE INDEX kc_idx ON kc (c1) WHERE ('-H') >= (c2::text) COLLATE \"C\"");
    try expect("SELECT pg_get_indexdef('kc_idx'::regclass)", "CREATE INDEX kc_idx ON public.kc USING btree (c1) WHERE ('-H'::text >= (c2 COLLATE \"C\"))");
    try expect("SELECT name, default_version FROM pg_available_extensions() WHERE name = 'plpgsql'", "plpgsql|1.0");
}

/// As statementFails, with PostgreSQL's message; the transaction is rolled back.
fn statementSays(slot: u16, source: []const u8, wanted: anyerror, message: []const u8) !void {
    try statementFails(slot, source, wanted);
    const report = db.errorReport(wanted) orelse return error.DdlAlterContractFailed;
    try same(report.text(.message), message);
    db.abort(slot);
}

fn positionOf(source: []const u8, needle: []const u8) usize {
    return std.mem.lastIndexOf(u8, source, needle).? + 1;
}

/// Pending trigger events refuse DDL (foreign_key.sql, CheckTableNotInUse).
fn round20Pending() !void {
    reset();
    try run("CREATE TABLE pk2 (f1 int PRIMARY KEY)");
    try run("CREATE TABLE fk2 (f1 int REFERENCES pk2 DEFERRABLE INITIALLY DEFERRED)");
    try run("INSERT INTO pk2 VALUES (1)");
    const first = try db.begin();
    try statement(first, "INSERT INTO fk2 VALUES (2)");
    try statementSays(first, "ALTER TABLE fk2 DROP CONSTRAINT fk2_f1_fkey", error.ObjectInUse, "cannot ALTER TABLE \"fk2\" because it has pending trigger events");
    const second = try db.begin();
    try statement(second, "DELETE FROM pk2 WHERE f1 = 1");
    try statementSays(second, "ALTER TABLE fk2 DROP CONSTRAINT fk2_f1_fkey", error.ObjectInUse, "cannot ALTER TABLE \"pk2\" because it has pending trigger events");
    // SET CONSTRAINTS ALL IMMEDIATE runs the events: nothing is pending.
    const third = try db.begin();
    try statement(third, "INSERT INTO fk2 VALUES (1)");
    try statement(third, "SET CONSTRAINTS ALL IMMEDIATE");
    try statement(third, "ALTER TABLE fk2 DROP CONSTRAINT fk2_f1_fkey");
    try commit(third);
    try expect("SELECT count(*) FROM pg_constraint WHERE conrelid = 'fk2'::regclass", "0");
    // "ensure we check partitions are not used when dropping constraints".
    try run("CREATE TABLE tbl1 (f1 int PRIMARY KEY)");
    try run("CREATE TABLE tbl2 (f1 int REFERENCES tbl1 DEFERRABLE INITIALLY DEFERRED) PARTITION BY RANGE (f1)");
    try run("CREATE TABLE tbl2_p1 PARTITION OF tbl2 FOR VALUES FROM (minvalue) TO (maxvalue)");
    try run("INSERT INTO tbl1 VALUES (1)");
    const fourth = try db.begin();
    try statement(fourth, "INSERT INTO tbl2 VALUES (1)");
    try statementSays(fourth, "ALTER TABLE tbl2 DROP CONSTRAINT tbl2_f1_fkey", error.ObjectInUse, "cannot ALTER TABLE \"tbl2_p1\" because it has pending trigger events");
}

/// Foreign keys through a cast function, and column list errors (foreign_key.sql).
fn round20ForeignKeys() !void {
    reset();
    try run("CREATE TYPE fke AS ENUM ('one', 'two')");
    try run("CREATE FUNCTION fke_int(fke) RETURNS int4 AS 'SELECT CASE WHEN $1 = ''one'' THEN 1 ELSE 2 END' LANGUAGE sql IMMUTABLE STRICT");
    try run("CREATE CAST (fke AS int4) WITH FUNCTION fke_int(fke) AS IMPLICIT");
    try run("CREATE TABLE pkt (p int PRIMARY KEY)");
    try run("INSERT INTO pkt VALUES (1)");
    try run("CREATE TABLE fkt (f fke REFERENCES pkt, n int)");
    try run("INSERT INTO fkt VALUES ('one', 1), (NULL, 2)");
    try rejectsSaying("INSERT INTO fkt VALUES ('two', 3)", error.ForeignKeyViolation, "insert or update on table \"fkt\" violates foreign key constraint \"fkt_f_fkey\"", "Key (f)=(two) is not present in table \"pkt\".", "SELECT count(*) FROM fkt", "2");
    try rejectsSaying("DELETE FROM pkt", error.ForeignKeyViolation, "update or delete on table \"pkt\" violates foreign key constraint \"fkt_f_fkey\" on table \"fkt\"", "Key (p)=(1) is still referenced from table \"fkt\".", "SELECT count(*) FROM pkt", "1");
    try run("UPDATE fkt SET n = 5");
    try sameState(&.{"SELECT f, n FROM fkt ORDER BY 1"});
    const listed = "CREATE TABLE fkl (tid int, foo int, FOREIGN KEY (tid) REFERENCES pkt ON UPDATE SET NULL (foo))";
    try rejectsAt(listed, error.UnsupportedStatement, positionOf(listed, "ON UPDATE"));
}

/// LIKE's copies (create_table_like.sql).
fn round20Like() !void {
    reset();
    try run("CREATE TABLE inhz (xx text DEFAULT 'text', yy int UNIQUE)");
    try run("CREATE TABLE inhg (x text UNIQUE, LIKE inhz INCLUDING INDEXES)");
    try run("INSERT INTO inhg (xx, yy, x) VALUES ('test', 5, 10), ('test', 10, 15)");
    // The table's own index comes before the copied ones.
    try rejectsSaying("INSERT INTO inhg (xx, yy, x) VALUES ('foo', 10, 15)", error.PrimaryKeyViolation, "duplicate key value violates unique constraint \"inhg_x_key\"", "Key (x)=(15) already exists.", "SELECT count(*) FROM inhg", "2");
    reset();
    try run("CREATE TABLE ctlt1 (a text CHECK (length(a) > 2) PRIMARY KEY, b text)");
    try run("CREATE TABLE ctlt2 (c text NOT NULL)");
    try run("CREATE STATISTICS ctlt1_a_b_stat ON a, b FROM ctlt1");
    try run("COMMENT ON STATISTICS ctlt1_a_b_stat IS 'ab stats'");
    try run("COMMENT ON COLUMN ctlt1.a IS 'A'");
    try run("COMMENT ON CONSTRAINT ctlt1_a_check ON ctlt1 IS 't1_a_check'");
    try run("COMMENT ON COLUMN ctlt2.c IS 'C'");
    try run("COMMENT ON CONSTRAINT ctlt2_c_not_null ON ctlt2 IS 't2_c_not_null'");
    try run("CREATE TABLE ctlt12_comments (LIKE ctlt1 INCLUDING COMMENTS, LIKE ctlt2 INCLUDING COMMENTS)");
    try expect("SELECT conname, description FROM pg_description, pg_constraint c WHERE classoid = 'pg_constraint'::regclass AND objoid = c.oid AND c.conrelid = 'ctlt12_comments'::regclass", "ctlt2_c_not_null|t2_c_not_null");
    try expect("SELECT col_description('ctlt12_comments'::regclass, 1), col_description('ctlt12_comments'::regclass, 3)", "A|C");
    try run("CREATE TABLE ctlt_all (LIKE ctlt1 INCLUDING ALL)");
    try expect("SELECT s.stxname, objsubid, description FROM pg_description, pg_statistic_ext s WHERE classoid = 'pg_statistic_ext'::regclass AND objoid = s.oid AND s.stxrelid = 'ctlt_all'::regclass", "ctlt_all_a_b_stat|0|ab stats");
    try expect("SELECT conname, description FROM pg_description, pg_constraint c WHERE classoid = 'pg_constraint'::regclass AND objoid = c.oid AND c.conrelid = 'ctlt_all'::regclass", "ctlt1_a_check|t1_a_check");
    try run("DROP STATISTICS ctlt_all_a_b_stat");
    try expect("SELECT count(*) FROM pg_description WHERE classoid = 'pg_statistic_ext'::regclass", "1");
    try sameState(&.{"SELECT objsubid, description FROM pg_description ORDER BY objoid, objsubid"});
    // LIKE a composite type.
    try run("CREATE TYPE ctlty1 AS (a int, b text)");
    try run("CREATE TABLE ctlt10 (z int, LIKE ctlty1)");
    try expect("SELECT attname, atttypid::regtype::text FROM pg_attribute WHERE attrelid = 'ctlt10'::regclass AND attnum > 0 ORDER BY attnum", "z|integer;a|integer;b|text");
}

/// Partition bound error positions (create_table.sql, partition_range_bsearch).
fn round20Bounds() !void {
    reset();
    try run("CREATE TABLE rp2 (a int) PARTITION BY RANGE (a)");
    const empty = "CREATE TABLE fp PARTITION OF rp2 FOR VALUES FROM (1) TO (0)";
    try rejectsAt(empty, error.InvalidObjectDefinition, positionOf(empty, "1) TO"));
    try run("CREATE TABLE part0 PARTITION OF rp2 FOR VALUES FROM (minvalue) TO (1)");
    try run("CREATE TABLE part1 PARTITION OF rp2 FOR VALUES FROM (1) TO (10)");
    try run("CREATE TABLE part2 PARTITION OF rp2 FOR VALUES FROM (20) TO (30)");
    const low = "CREATE TABLE fp PARTITION OF rp2 FOR VALUES FROM (-1) TO (1)";
    try rejectsAt(low, error.InvalidObjectDefinition, positionOf(low, "-1"));
    const high = "CREATE TABLE fp PARTITION OF rp2 FOR VALUES FROM (10) TO (30)";
    try rejectsAt(high, error.InvalidObjectDefinition, positionOf(high, "30"));
}

/// Expressions naming a row type refuse ALTER ... TYPE (alter_column_type.sql).
fn round20RowTypes() !void {
    reset();
    const none = "SELECT 1";
    const E = error.UnsupportedStatement;
    try run("CREATE TABLE attbl (a numeric)");
    const change = "ALTER TABLE attbl ALTER COLUMN a TYPE bigint";
    try run("CREATE TABLE atref (b text DEFAULT '(1)'::attbl)");
    try rejectsSaying(change, E, "cannot alter table \"attbl\" because default value for column b of table atref uses its row type", null, none, "1");
    try run("DROP TABLE atref");
    try run("CREATE TABLE atref (data text)");
    try run("CREATE INDEX atref_idx ON atref ((('(1)'::attbl).a + length(data)))");
    try rejectsSaying(change, E, "cannot alter table \"attbl\" because index atref_idx uses its row type", null, none, "1");
    try run("DROP TABLE atref");
    try run("CREATE TABLE atref (x int, y text, CHECK (y::text = '(1)'::attbl::text))");
    try rejectsSaying(change, E, "cannot alter table \"attbl\" because constraint atref_y_check on table atref uses its row type", null, none, "1");
    try run("DROP TABLE atref");
    try run("CREATE FUNCTION atref_func(p attbl DEFAULT '(1)') RETURNS attbl IMMUTABLE LANGUAGE sql AS 'select p'");
    try rejectsSaying(change, E, "cannot alter table \"attbl\" because function atref_func(attbl) uses its row type", null, none, "1");
    try run("DROP FUNCTION atref_func");
    try run("CREATE VIEW atrefview AS SELECT '1' AS a, (('(1)'::attbl = '(1)'::attbl)) AS b");
    try rejectsSaying(change, E, "cannot alter table \"attbl\" because rule _RETURN on view atrefview uses its row type", null, none, "1");
    try run("DROP VIEW atrefview");
    // A string body, a signature and a function-only expression are no use.
    try run("CREATE FUNCTION atconst() RETURNS attbl LANGUAGE sql IMMUTABLE AS 'SELECT ''(1)''::public.attbl'");
    try run("CREATE TABLE atref (data text)");
    try run("CREATE INDEX atref_idx ON atref (((atconst()).a + length(data)))");
    try run(change);
    try expect("SELECT atttypid::regtype::text FROM pg_attribute WHERE attrelid = 'attbl'::regclass AND attname = 'a'", "bigint");
    // ALTER TYPE ... ALTER ATTRIBUTE.
    try run("CREATE TYPE atcomp AS (a int, b text)");
    const attribute = "ALTER TYPE atcomp ALTER ATTRIBUTE a TYPE text";
    try run("CREATE DOMAIN atdomain AS atcomp DEFAULT ROW(333, 'x')::atcomp");
    try rejectsSaying(attribute, E, "cannot alter type \"atcomp\" because type atdomain uses it", null, none, "1");
    try run("DROP DOMAIN atdomain");
    try run("CREATE TABLE ttbl (x int, y text)");
    try run("CREATE INDEX ttbl_idx ON ttbl ((row(x, y)::atcomp))");
    try rejectsSaying(attribute, E, "cannot alter type \"atcomp\" because column \"ttbl_idx.row\" uses it", null, none, "1");
    try run("DROP INDEX ttbl_idx");
    try run(attribute);
    // SET EXPRESSION of a virtual column stores nothing (generated_virtual.sql).
    try run("CREATE TABLE gt1 (a int, b text GENERATED ALWAYS AS ('hello') VIRTUAL, c text)");
    try run("CREATE TABLE gt2 (x int, y gt1)");
    try run("ALTER TABLE gt1 ALTER COLUMN b SET EXPRESSION AS ('hello1')");
    try rejectsSaying("ALTER TABLE gt1 ALTER COLUMN b TYPE varchar", E, "cannot alter table \"gt1\" because column \"gt2.y\" uses its row type", null, none, "1");
}

/// ATTACH / DETACH PARTITION checks (alter_table.sql).
fn round20Attach() !void {
    reset();
    try run("CREATE TABLE lp (a int NOT NULL, b text) PARTITION BY LIST (a)");
    try run("CREATE TABLE pf (a int NOT NULL NO INHERIT, b text)");
    const attached = "SELECT count(*) FROM pg_inherits";
    try rejectsSaying("ALTER TABLE lp ATTACH PARTITION pf FOR VALUES IN (2)", error.InvalidObjectDefinition, "constraint \"pf_a_not_null\" conflicts with non-inherited constraint on child table \"pf\"", null, attached, "0");
    try run("CREATE TABLE p1 PARTITION OF lp FOR VALUES IN (1)");
    const tx = try db.begin();
    try statementSays(tx, "ALTER TABLE lp DETACH PARTITION p1 CONCURRENTLY", error.ActiveSqlTransaction, "ALTER TABLE ... DETACH CONCURRENTLY cannot run inside a transaction block");
    try run("CREATE TABLE pd PARTITION OF lp DEFAULT PARTITION BY LIST (b)");
    try run("CREATE TABLE pd1 PARTITION OF pd FOR VALUES IN ('y')");
    try rejectsSaying("ALTER TABLE lp DETACH PARTITION p1 CONCURRENTLY", error.ObjectNotInPrerequisiteState, "cannot detach partitions concurrently when a default partition exists", null, attached, "3");
    // The violating default partition is the one holding the row.
    try run("INSERT INTO lp VALUES (5, 'y')");
    try run("CREATE TABLE p5 (LIKE lp)");
    try rejectsSaying("ALTER TABLE lp ATTACH PARTITION p5 FOR VALUES IN (5)", error.CheckViolation, "updated partition constraint for default partition \"pd1\" would be violated by some row", null, attached, "3");
}

/// DETACH PARTITION CONCURRENTLY keeps the partition constraint as a CHECK
/// (DetachAddConstraintIfNeeded; alter_table.sql, round 23).
fn detachedChecks() !void {
    reset();
    const checks = "SELECT conrelid::regclass::text, conname, pg_get_constraintdef(oid, true), convalidated FROM pg_constraint WHERE contype = 'c' AND conrelid <> 0 ORDER BY 1, 2";
    try run("CREATE TABLE dr (a int) PARTITION BY RANGE (a)");
    try run("CREATE TABLE dr1 PARTITION OF dr FOR VALUES FROM (0) TO (100)");
    try run("INSERT INTO dr VALUES (5)");
    try run("ALTER TABLE dr DETACH PARTITION dr1 CONCURRENTLY");
    try expect(checks, "dr1|dr1_a_check|CHECK (a IS NOT NULL AND a >= 0 AND a < 100)|t");
    try rejects("INSERT INTO dr1 VALUES (100)", error.CheckViolation, "SELECT a FROM dr1", "5");
    // Its own CHECK implies the bound: no second one.
    try run("CREATE TABLE dr2 PARTITION OF dr (CHECK (a >= 123 AND a < 133 AND a IS NOT NULL)) FOR VALUES FROM (100) TO (200)");
    try run("ALTER TABLE dr DETACH PARTITION dr2 CONCURRENTLY");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'dr2'::regclass", "dr2_a_check");
    // One that is wider does not; a plain DETACH leaves none.
    try run("CREATE TABLE dr3 PARTITION OF dr (CHECK (a >= 100)) FOR VALUES FROM (200) TO (300)");
    try run("ALTER TABLE dr DETACH PARTITION dr3 CONCURRENTLY");
    try expect("SELECT conname, pg_get_constraintdef(oid, true) FROM pg_constraint WHERE conrelid = 'dr3'::regclass ORDER BY 1", "dr3_a_check|CHECK (a >= 100);dr3_a_check1|CHECK (a IS NOT NULL AND a >= 200 AND a < 300)");
    try run("CREATE TABLE dr4 PARTITION OF dr FOR VALUES FROM (300) TO (400)");
    try run("ALTER TABLE dr DETACH PARTITION dr4");
    try expect("SELECT count(*) FROM pg_constraint WHERE conrelid = 'dr4'::regclass", "0");
    try sameState(&.{ checks, "SELECT a FROM dr1" });
    reset();
    // A list partition with partitions of its own: they inherit it.
    try run("CREATE TYPE dcolor AS ENUM ('red', 'blue')");
    try run("CREATE TABLE dl (c dcolor, b int) PARTITION BY LIST (c)");
    try run("CREATE TABLE dl1 PARTITION OF dl FOR VALUES IN ('red') PARTITION BY RANGE (b)");
    try run("CREATE TABLE dl11 PARTITION OF dl1 FOR VALUES FROM (0) TO (10)");
    try run("ALTER TABLE dl DETACH PARTITION dl1 CONCURRENTLY");
    // (The expression printer has no enum values: the stored text shows.)
    try expect(checks, "dl1|dl1_c_check|CHECK (((c IS NOT NULL) AND (c = 'red'::dcolor)))|t;dl11|dl1_c_check|CHECK (((c IS NOT NULL) AND (c = 'red'::dcolor)))|t");
    try expect("SELECT conislocal, coninhcount FROM pg_constraint WHERE conrelid = 'dl11'::regclass AND contype = 'c'", "f|1");
    try rejects("INSERT INTO dl1 VALUES ('blue', 1)", error.CheckViolation, "SELECT count(*) FROM dl1", "0");
    // A hash partition: none, it would name the partitioned table (bugs
    // #18371, #19070).
    try run("CREATE TABLE dh (a int) PARTITION BY HASH (a)");
    try run("CREATE TABLE dh1 PARTITION OF dh FOR VALUES WITH (MODULUS 2, REMAINDER 0)");
    try run("ALTER TABLE dh DETACH PARTITION dh1 CONCURRENTLY");
    try expect("SELECT count(*) FROM pg_constraint WHERE conrelid = 'dh1'::regclass", "0");
    try run("DROP TABLE dh");
    try run("INSERT INTO dh1 VALUES (1)");
    try sameState(&.{ checks, "SELECT a FROM dh1" });
}

/// ALTER TABLE statements under a lock weaker than ACCESS EXCLUSIVE
/// (alter_table.sql, "lock levels"): what pg_locks shows, that readers and
/// writers go on meanwhile, and that an abort puts everything back.
fn alterLocks() !void {
    reset();
    const held = "SELECT CASE WHEN c.relname LIKE 'pg_toast%' THEN 'pg_toast' ELSE c.relname::text END, l.mode FROM pg_locks l JOIN pg_class c ON c.oid = l.relation WHERE l.locktype = 'relation' AND c.relnamespace <> 11 ORDER BY 1, 2";
    const options = "SELECT reloptions FROM pg_class WHERE relname = 'la'";
    const clustered = "SELECT indisclustered FROM pg_index WHERE indexrelid = 'la_pkey'::regclass";
    try run("CREATE TABLE la (f1 int PRIMARY KEY, f2 text)");
    try run("INSERT INTO la VALUES (1, 'foo')");
    try run("CREATE TABLE lb (f3 int PRIMARY KEY, f1 int)");
    try run("INSERT INTO lb VALUES (1, 1)");
    // SET STATISTICS: the transaction has an xid, as in PostgreSQL.
    const stats = try db.begin();
    try statement(stats, "ALTER TABLE la ALTER COLUMN f2 SET STATISTICS 150");
    try same(try rows(stats, held), "la|ShareUpdateExclusiveLock");
    try same(try rows(stats, "SELECT count(*) FROM pg_locks WHERE locktype = 'transactionid'"), "1");
    db.abort(stats);
    // CLUSTER ON: another transaction reads and writes the table, and a
    // second ALTER waits.
    const tx = try db.begin();
    try statement(tx, "ALTER TABLE la CLUSTER ON la_pkey");
    try same(try rows(tx, held), "la|ShareUpdateExclusiveLock;la_pkey|ShareUpdateExclusiveLock");
    const writer = try db.begin();
    try statement(writer, "INSERT INTO la VALUES (2, 'bar')");
    try statement(writer, "UPDATE la SET f2 = 'baz' WHERE f1 = 1");
    try same(try rows(writer, "SELECT f1, f2 FROM la ORDER BY f1"), "1|baz;2|bar");
    const other = try db.begin();
    try parks(other, "ALTER TABLE la SET (autovacuum_enabled = off)");
    db.abort(other);
    try commit(writer);
    try commit(tx);
    try expect("SELECT f1, f2 FROM la ORDER BY f1", "1|baz;2|bar");
    try expect(clustered, "t");
    try sameState(&.{ "SELECT f1, f2 FROM la ORDER BY f1", clustered });
    // The writer may be the first to end up aborted, or the ALTER.
    const undone = try db.begin();
    try statement(undone, "ALTER TABLE la SET WITHOUT CLUSTER");
    try same(try rows(undone, held), "la|ShareUpdateExclusiveLock");
    try run("INSERT INTO la VALUES (3, 'kept')");
    db.abort(undone);
    try expect(clustered, "t");
    try expect("SELECT count(*) FROM la", "3");
    try run("ALTER TABLE la SET WITHOUT CLUSTER");
    try expect(clustered, "f");
    try sameState(&.{ "SELECT f1, f2 FROM la ORDER BY f1", clustered, options });
    // Storage parameters lock the TOAST table too; a savepoint goes back to
    // the list before it.
    const set = try db.begin();
    try statement(set, "ALTER TABLE la SET (autovacuum_enabled = off)");
    try same(try rows(set, held), "la|ShareUpdateExclusiveLock;pg_toast|ShareUpdateExclusiveLock");
    try db.savepoint(set, "s");
    try statement(set, "ALTER TABLE la SET (autovacuum_enabled = on, toast_tuple_target = 200)");
    try same(try rows(set, options), "{autovacuum_enabled=on,toast_tuple_target=200}");
    _ = try db.rollbackTo(set, "s");
    try same(try rows(set, options), "{autovacuum_enabled=off}");
    db.abort(set);
    try expect(options, "NULL");
    try run("ALTER TABLE la SET (autovacuum_enabled = off)");
    try expect(options, "{autovacuum_enabled=off}");
    try sameState(&.{options});
    // The list may become empty again (a record of its own).
    try run("ALTER TABLE la RESET (autovacuum_enabled)");
    try expect(options, "NULL");
    try sameState(&.{options});
    // A new fillfactor is for rows to come: those there keep their ctids,
    // and nobody waits.
    const fill = try db.begin();
    try statement(fill, "ALTER TABLE la SET (autovacuum_enabled = off, fillfactor = 20)");
    try same(try rows(fill, held), "la|ShareUpdateExclusiveLock;pg_toast|ShareUpdateExclusiveLock");
    try expect("SELECT count(ctid) FROM la", "3");
    db.abort(fill);
    try expect(options, "NULL");
    try run("CREATE TABLE lf (a int, b uuid, c uuid)");
    try run("INSERT INTO lf (a) SELECT g FROM generate_series(1, 14) g");
    const last = "SELECT ctid FROM lf ORDER BY ctid DESC LIMIT 1";
    try expect(last, "(0,14)");
    try run("ALTER TABLE lf SET (fillfactor = 10)");
    try expect(last, "(0,14)");
    try run("VACUUM FULL lf");
    try expect("SELECT count(*) > 0 FROM lf WHERE ctid > '(0,14)'", "t");
    try run("TRUNCATE lf");
    try run("ALTER TABLE lf RESET (fillfactor)");
    try run("INSERT INTO lf (a) SELECT g FROM generate_series(1, 14) g");
    try expect("SELECT count(DISTINCT (ctid::text::point)[0]) FROM lf", "1");
    try run("DROP TABLE lf");
    // Reading system columns locks the table as any read does.
    for ([_][]const u8{ "SELECT ctid FROM la", "SELECT a.ctid FROM la a JOIN la b ON a.ctid = b.ctid", "SELECT (SELECT count(xmin) FROM la)" }) |read| {
        const system = try db.begin();
        _ = try rows(system, read);
        try same(try rows(system, held), "la|AccessShareLock");
        db.abort(system);
    }
    const distinct = try db.begin();
    try statement(distinct, "ALTER TABLE la ALTER COLUMN f2 SET (n_distinct = 1)");
    try same(try rows(distinct, held), "la|ShareUpdateExclusiveLock");
    db.abort(distinct);
    // Settings and a rewrite in one transaction.
    const both = try db.begin();
    try statement(both, "ALTER TABLE la SET (autovacuum_enabled = off)");
    try statement(both, "ALTER TABLE la ADD COLUMN f4 int DEFAULT 4");
    try statement(both, "ALTER TABLE la SET (toast_tuple_target = 200)");
    try commit(both);
    try expect(options, "{autovacuum_enabled=off,toast_tuple_target=200}");
    try expect("SELECT count(f4) FROM la", "3");
    try sameState(&.{ options, "SELECT * FROM la ORDER BY f1" });
    try check(db.usage().transactions == 0 and db.usage().row_locks == 0 and db.usage().table_locks == 0);
}

/// ADD FOREIGN KEY locks the referenced table against writers, and VALIDATE
/// CONSTRAINT lets them go on.
fn foreignKeyLocks() !void {
    reset();
    const held = "SELECT c.relname, l.mode FROM pg_locks l JOIN pg_class c ON c.oid = l.relation WHERE l.locktype = 'relation' AND c.relnamespace <> 11 AND l.mode <> 'AccessExclusiveLock' ORDER BY 1, 2";
    const state = "SELECT convalidated, pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'nv'";
    const pending = "f|FOREIGN KEY (f1) REFERENCES la(f1) NOT VALID";
    const valid = "t|FOREIGN KEY (f1) REFERENCES la(f1)";
    try run("CREATE TABLE la (f1 int PRIMARY KEY, f2 text)");
    try run("INSERT INTO la VALUES (1, 'one'), (2, 'two')");
    try run("CREATE TABLE lb (f3 int PRIMARY KEY, f1 int)");
    try run("INSERT INTO lb VALUES (1, 1), (2, 2)");
    // A referenced row somebody deletes while the key is added: the ALTER
    // waits for the table, then finds the row gone.
    const add = "ALTER TABLE lb ADD CONSTRAINT nv FOREIGN KEY (f1) REFERENCES la (f1)";
    const deleter = try db.begin();
    try statement(deleter, "DELETE FROM la WHERE f1 = 2");
    const adder = try db.begin();
    try parks(adder, add);
    try commit(deleter);
    if (resumed(adder, add)) |_| return error.InvalidStatementAccepted else |err| try check(err == error.ForeignKeyViolation);
    db.abort(adder);
    try run("DELETE FROM lb WHERE f1 = 2");
    // The other way round the DELETE waits, and then knows the key.
    const first = try db.begin();
    try statement(first, add);
    try same(try rows(first, held), "la|AccessShareLock;la|ShareRowExclusiveLock;la_pkey|AccessShareLock;lb|ShareRowExclusiveLock;lb_pkey|AccessShareLock");
    // Readers of both tables go on, without the key; writers wait.
    try expect("SELECT count(*) FROM la, lb WHERE la.f1 = lb.f1", "1");
    try expect("SELECT count(*) FROM pg_constraint WHERE conname = 'nv'", "0");
    try expect("SELECT count(*) FROM information_schema.table_constraints WHERE constraint_name = 'nv'", "0");
    try expect("SELECT relname, relhastriggers FROM pg_class WHERE relname IN ('la', 'lb') ORDER BY 1", "la|f;lb|f");
    try same(try rows(first, "SELECT relname, relhastriggers FROM pg_class WHERE relname IN ('la', 'lb') ORDER BY 1"), "la|t;lb|t");
    const writer = try db.begin();
    try parks(writer, "INSERT INTO lb VALUES (9, 9)");
    db.abort(writer);
    // Whoever trips over the key waits to see whether it stays.
    const dropper = try db.begin();
    try parks(dropper, "ALTER TABLE la DROP COLUMN f1");
    db.abort(dropper);
    const late = try db.begin();
    try parks(late, "DELETE FROM la WHERE f1 = 1");
    try commit(first);
    if (resumed(late, "DELETE FROM la WHERE f1 = 1")) |_| return error.InvalidStatementAccepted else |err| try check(err == error.ForeignKeyViolation);
    db.abort(late);
    try run("ALTER TABLE lb DROP CONSTRAINT nv");
    // NOT VALID reads no row of the altered table.
    const unchecked = try db.begin();
    try statement(unchecked, add ++ " NOT VALID");
    try same(try rows(unchecked, held), "la|ShareRowExclusiveLock;la_pkey|AccessShareLock;lb|ShareRowExclusiveLock");
    try commit(unchecked);
    try expect(state, pending);
    // VALIDATE: writers of both tables go on; the others see the mark gone
    // when it commits.
    const validator = try db.begin();
    try statement(validator, "ALTER TABLE lb VALIDATE CONSTRAINT nv");
    try same(try rows(validator, held), "la|AccessShareLock;la|RowShareLock;la_pkey|AccessShareLock;lb|ShareUpdateExclusiveLock;lb_pkey|AccessShareLock");
    try same(try rows(validator, state), valid);
    try expect(state, pending);
    try run("INSERT INTO la VALUES (3, 'three')");
    try run("INSERT INTO lb VALUES (3, 3)");
    db.abort(validator);
    try expect(state, pending);
    const again = try db.begin();
    try statement(again, "ALTER TABLE lb VALIDATE CONSTRAINT nv");
    try run("INSERT INTO lb VALUES (4, 3)");
    try commit(again);
    try expect(state, valid);
    try sameState(&.{ state, "SELECT * FROM lb ORDER BY f3" });
    // A CHECK, with a later change of the table in the same transaction.
    try run("ALTER TABLE lb ADD CONSTRAINT positive CHECK (f3 > 1) NOT VALID");
    try rejects("ALTER TABLE lb VALIDATE CONSTRAINT positive", error.CheckViolation, "SELECT convalidated FROM pg_constraint WHERE conname = 'positive'", "f");
    try run("DELETE FROM lb WHERE f3 = 1");
    const mixed = try db.begin();
    try statement(mixed, "ALTER TABLE lb VALIDATE CONSTRAINT positive");
    try statement(mixed, "ALTER TABLE lb ADD COLUMN f5 int DEFAULT 5");
    try commit(mixed);
    try expect("SELECT convalidated FROM pg_constraint WHERE conname = 'positive'", "t");
    try sameState(&.{ "SELECT conname, convalidated FROM pg_constraint WHERE conrelid = 'lb'::regclass ORDER BY 1", "SELECT * FROM lb ORDER BY f3" });
    try check(db.usage().transactions == 0 and db.usage().row_locks == 0 and db.usage().table_locks == 0);
}

/// ADD FOREIGN KEY on the table itself: undone by a savepoint, an abort and
/// a failed check, several at once, next to other changes, and replayed.
fn foreignKeyInPlace() !void {
    reset();
    const keys = "SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE contype = 'f' ORDER BY 1";
    try run("CREATE TABLE pa (id int PRIMARY KEY, up int)");
    try run("CREATE TABLE pc (a int, b int, c int)");
    try run("INSERT INTO pa VALUES (1, 1), (2, 1)");
    try run("INSERT INTO pc VALUES (1, 2, 7)");
    const tx = try db.begin();
    try statement(tx, "ALTER TABLE pc ADD CONSTRAINT k1 FOREIGN KEY (a) REFERENCES pa");
    try db.savepoint(tx, "s");
    try statement(tx, "ALTER TABLE pc ADD CONSTRAINT k2 FOREIGN KEY (b) REFERENCES pa, ADD CONSTRAINT k3 FOREIGN KEY (a) REFERENCES pa NOT VALID");
    try same(try rows(tx, "SELECT count(*) FROM pg_constraint WHERE contype = 'f'"), "3");
    _ = try db.rollbackTo(tx, "s");
    try same(try rows(tx, "SELECT count(*) FROM pg_constraint WHERE contype = 'f'"), "1");
    try statement(tx, "ALTER TABLE pa ADD CONSTRAINT self FOREIGN KEY (up) REFERENCES pa ON DELETE CASCADE");
    try statement(tx, "INSERT INTO pc VALUES (2, 2, 2)");
    try commit(tx);
    try expect(keys, "k1|FOREIGN KEY (a) REFERENCES pa(id);self|FOREIGN KEY (up) REFERENCES pa(id) ON DELETE CASCADE");
    try sameState(&.{ keys, "SELECT * FROM pc ORDER BY a" });
    const undone = try db.begin();
    try statement(undone, "ALTER TABLE pc ADD CONSTRAINT k2 FOREIGN KEY (b) REFERENCES pa");
    db.abort(undone);
    try rejects("ALTER TABLE pc ADD CONSTRAINT bad FOREIGN KEY (c) REFERENCES pa", error.ForeignKeyViolation, keys, "k1|FOREIGN KEY (a) REFERENCES pa(id);self|FOREIGN KEY (up) REFERENCES pa(id) ON DELETE CASCADE");
    // More than the list has room for, and a rewrite after it.
    for ([_][]const u8{ "m1", "m2", "m3", "m4", "m5", "m6" }) |name| {
        var text: [96]u8 = undefined;
        try run(try std.fmt.bufPrint(&text, "ALTER TABLE pc ADD CONSTRAINT {s} FOREIGN KEY (b) REFERENCES pa", .{name}));
    }
    const mixed = try db.begin();
    try statement(mixed, "ALTER TABLE pc ADD CONSTRAINT m7 FOREIGN KEY (b) REFERENCES pa");
    try statement(mixed, "ALTER TABLE pc DROP CONSTRAINT m1, ADD COLUMN d int DEFAULT 4");
    try statement(mixed, "ALTER TABLE pc ADD CONSTRAINT m8 FOREIGN KEY (a) REFERENCES pa");
    try commit(mixed);
    try expect("SELECT string_agg(conname::text, ',' ORDER BY conname) FROM pg_constraint WHERE contype = 'f'", "k1,m2,m3,m4,m5,m6,m7,m8,self");
    try rejects("DELETE FROM pa WHERE id = 2", error.ForeignKeyViolation, "SELECT count(*) FROM pa", "2");
    try sameState(&.{ keys, "SELECT * FROM pc ORDER BY a" });
    // The clones of a key to a partitioned table.
    try run("CREATE TABLE pp (id int PRIMARY KEY) PARTITION BY RANGE (id)");
    try run("CREATE TABLE pp1 PARTITION OF pp FOR VALUES FROM (0) TO (10)");
    try run("CREATE TABLE pr (a int)");
    try run("ALTER TABLE pr ADD CONSTRAINT kp FOREIGN KEY (a) REFERENCES pp");
    try expect("SELECT count(*) FROM pg_constraint WHERE conrelid = 'pr'::regclass", "2");
    try rejects("INSERT INTO pr VALUES (3)", error.ForeignKeyViolation, "SELECT count(*) FROM pr", "0");
    try sameState(&.{keys});
    try check(db.usage().transactions == 0 and db.usage().row_locks == 0 and db.usage().table_locks == 0);
}

fn databaseRow(_: ?*const anyopaque, index: usize) ?sql.DatabaseCatalogRow {
    return if (index == 0) .{ .oid = 5, .owner = 10, .name = "postgres" } else null;
}

/// UPDATE pg_database SET datacl: the grants on the database, one entry
/// written many times included (database.sql).
fn databaseAcl() !void {
    reset();
    const provider: sql.DatabaseCatalogProvider = .{ .capacity = 1, .row = &databaseRow, .use_session_database_name = true };
    db.setDatabaseCatalog(provider);
    replica.setDatabaseCatalog(provider);
    defer {
        db.setDatabaseCatalog(null);
        replica.setDatabaseCatalog(null);
    }
    const acl = "SELECT datacl FROM pg_database WHERE datname = current_database()";
    const counted = "SELECT cardinality(datacl), datacl[1], datacl[cardinality(datacl)] FROM pg_database WHERE datname = current_database()";
    const mine = " WHERE datname = current_database()";
    const owner = "(SELECT datdba FROM pg_database WHERE datname = current_database())";
    const grants = "SELECT has_database_privilege('dba_u', current_database(), 'CREATE'), has_database_privilege('dba_u', current_database(), 'CONNECT')";
    try run("CREATE ROLE dba_u");
    try expect(acl, "NULL");
    const many = try db.begin();
    try statement(many, "UPDATE pg_database SET datacl = array_fill(makeaclitem(" ++ owner ++ ", " ++ owner ++ ", 'USAGE', false), ARRAY[3])" ++ mine);
    const inside = try rows(many, "SELECT cardinality(datacl), datacl[1]::text = datacl[3]::text, datacl[1]::text LIKE '%=U/%' FROM pg_database WHERE datname = current_database()");
    try same(inside, "3|t|t");
    try expect(acl, "NULL");
    db.abort(many);
    try expect(acl, "NULL");
    try run("UPDATE pg_database SET datacl = array_fill(makeaclitem(" ++ owner ++ ", " ++ owner ++ ", 'USAGE', false), ARRAY[3])" ++ mine);
    try expect("SELECT cardinality(datacl) FROM pg_database WHERE datname = current_database()", "3");
    try sameState(&.{counted});
    // What it says holds: PUBLIC lost CONNECT, dba_u gets CREATE.
    try expect(grants, "f|f");
    try run("UPDATE pg_database SET datacl = ARRAY[makeaclitem(" ++ owner ++ ", " ++ owner ++ ", 'CREATE, TEMP, CONNECT', false), makeaclitem('dba_u'::regrole, " ++ owner ++ ", 'CREATE', true)]" ++ mine);
    try expect(grants, "t|f");
    try sameState(&.{ acl, grants });
    try run("GRANT CONNECT ON DATABASE postgres TO dba_u");
    try expect(grants, "t|t");
    try sameState(&.{ acl, grants });
    try rejects("UPDATE pg_database SET datname = 'x'" ++ mine, error.InsufficientPrivilege, grants, "t|t");
    try rejects("DELETE FROM pg_database", error.InsufficientPrivilege, grants, "t|t");
    try rejects("UPDATE pg_database SET datacl = ARRAY[NULL::aclitem]" ++ mine, error.NullValueNotAllowed, grants, "t|t");
    try run("UPDATE pg_database SET datacl = NULL" ++ mine);
    try expect(acl, "NULL");
    try sameState(&.{ acl, grants });
    try check(db.usage().transactions == 0 and db.usage().row_locks == 0 and db.usage().table_locks == 0);
}

/// ALTER INDEX ... RENAME locks the index, not its table.
fn indexRenames() !void {
    reset();
    const held = "SELECT l.locktype, l.relation::regclass::text, l.objid::regclass::text, l.mode FROM pg_locks l WHERE (l.locktype = 'relation' AND l.relation >= 16384) OR l.locktype = 'object' ORDER BY 1, 2";
    const names = "SELECT indexname FROM pg_indexes WHERE tablename LIKE 'ri%' ORDER BY 1";
    try run("CREATE TABLE ri (a int PRIMARY KEY, b int CONSTRAINT ri_u UNIQUE, c int)");
    try run("CREATE INDEX ri_c ON ri (c)");
    try run("INSERT INTO ri VALUES (1, 1, 1), (2, 2, 2)");
    try run("ALTER TABLE ri CLUSTER ON ri_c");
    // An index's name is a relation's: no table gets it.
    try rejects("CREATE TABLE ri_c (a int)", error.TableExists, "SELECT count(*) FROM ri", "2");
    try rejects("CREATE TABLE ri_pkey (a int)", error.TableExists, "SELECT count(*) FROM ri", "2");
    try rejects("ALTER TABLE ri RENAME TO ri_u", error.TableExists, "SELECT count(*) FROM ri", "2");
    try expect(names, "ri_c;ri_pkey;ri_u");
    const tx = try db.begin();
    try statement(tx, "ALTER INDEX ri_c RENAME TO ri_d");
    try same(try rows(tx, held), "object|NULL|ri|ShareUpdateExclusiveLock;relation|ri_d|NULL|ShareUpdateExclusiveLock");
    try same(try rows(tx, names), "ri_d;ri_pkey;ri_u");
    // Everybody else has the old name, and goes on reading and writing.
    try expect(names, "ri_c;ri_pkey;ri_u");
    try expect("SELECT 'ri_c'::regclass::text, to_regclass('ri_d') IS NULL, pg_get_indexdef('ri_c'::regclass)", "ri_c|t|CREATE INDEX ri_c ON public.ri USING btree (c)");
    try expect("SELECT c FROM ri WHERE c = 2", "2");
    try run("INSERT INTO ri VALUES (3, 3, 3)");
    // Neither name is free, and the table's definition is held.
    const other = try db.begin();
    try parks(other, "CREATE TABLE ri_c (a int)");
    db.abort(other);
    const second = try db.begin();
    try parks(second, "CREATE TABLE ri_d (a int)");
    db.abort(second);
    const third = try db.begin();
    try parks(third, "DROP INDEX ri_c");
    db.abort(third);
    const fourth = try db.begin();
    try parks(fourth, "ALTER TABLE ri ADD COLUMN d int");
    db.abort(fourth);
    try db.savepoint(tx, "s");
    try statement(tx, "ALTER INDEX ri_d RENAME TO ri_e");
    try statement(tx, "ALTER INDEX ri_pkey RENAME TO ri_key");
    try statement(tx, "ALTER INDEX ri_u RENAME TO ri_v");
    try same(try rows(tx, "SELECT conname FROM pg_constraint WHERE conrelid = 'ri'::regclass AND contype <> 'n' ORDER BY 1"), "ri_key;ri_v");
    try expect("SELECT conname FROM pg_constraint WHERE conrelid = 'ri'::regclass AND contype <> 'n' ORDER BY 1", "ri_pkey;ri_u");
    try expect(names, "ri_c;ri_pkey;ri_u");
    _ = try db.rollbackTo(tx, "s");
    try same(try rows(tx, names), "ri_d;ri_pkey;ri_u");
    db.abort(tx);
    try expect(names, "ri_c;ri_pkey;ri_u");
    try expect("SELECT indexrelid::regclass::text FROM pg_index WHERE indisclustered", "ri_c");
    // ALTER TABLE's form asks for more, on the index alone.
    const table = try db.begin();
    try statement(table, "ALTER TABLE ri_c RENAME TO ri_x");
    try statement(table, "ALTER INDEX ri_pkey RENAME TO ri_key");
    try same(try rows(table, "SELECT relation::regclass::text, mode FROM pg_locks WHERE locktype = 'relation' AND relation >= 16384 ORDER BY 1"), "ri_key|ShareUpdateExclusiveLock;ri_x|AccessExclusiveLock");
    try statement(table, "ALTER TABLE ri ADD COLUMN d int DEFAULT 4");
    try commit(table);
    try expect(names, "ri_key;ri_u;ri_x");
    try expect("SELECT indexrelid::regclass::text FROM pg_index WHERE indisclustered", "ri_x");
    try sameState(&.{ names, "SELECT * FROM ri ORDER BY a", "SELECT indexrelid::regclass::text FROM pg_index WHERE indisclustered" });
    try run("ALTER INDEX ri_u RENAME TO ri_w");
    try run("ALTER INDEX ri_x RENAME TO ri_c");
    try sameState(&.{ names, "SELECT conname FROM pg_constraint WHERE conrelid = 'ri'::regclass AND contype <> 'n' ORDER BY 1" });
    try rejects("ALTER INDEX ri_c RENAME TO ri_w", error.TableExists, names, "ri_c;ri_key;ri_w");
    // More renames than are kept in place: the rest alter a copy.
    const many = "SELECT string_agg(indexname, ',' ORDER BY indexname) FROM pg_indexes WHERE tablename LIKE 'rim%'";
    inline for (0..3) |t| {
        try run(std.fmt.comptimePrint("CREATE TABLE rim{d} (a int, b int)", .{t}));
        inline for (0..4) |i| try run(std.fmt.comptimePrint("CREATE INDEX rim{d}_{d} ON rim{d} (a)", .{ t, i, t }));
    }
    const before = "rim0_0,rim0_1,rim0_2,rim0_3,rim1_0,rim1_1,rim1_2,rim1_3,rim2_0,rim2_1,rim2_2,rim2_3";
    const after = "rin0_0,rin0_1,rin0_2,rin0_3,rin1_0,rin1_1,rin1_2,rin1_3,rin2_0,rin2_1,rin2_2,rin2_3";
    inline for (.{ false, true }) |keep| {
        const bulk = try db.begin();
        // Index by index over the tables: the last renames meet tables that
        // already have one in place.
        inline for (0..4) |i| {
            inline for (0..3) |t| try statement(bulk, std.fmt.comptimePrint("ALTER INDEX rim{d}_{d} RENAME TO rin{d}_{d}", .{ t, i, t, i }));
        }
        try same(try rows(bulk, many), after);
        if (keep) try commit(bulk) else db.abort(bulk);
        try expect(many, if (keep) after else before);
    }
    try sameState(&.{many});
    // A partitioned index, by itself.
    try run("CREATE TABLE rip (a int) PARTITION BY RANGE (a)");
    try run("CREATE TABLE rip1 PARTITION OF rip FOR VALUES FROM (0) TO (10)");
    try run("CREATE INDEX rip_a ON rip (a)");
    try run("ALTER INDEX rip_a RENAME TO rip_b");
    try expect("SELECT indexname FROM pg_indexes WHERE tablename LIKE 'rip%' ORDER BY 1", "rip1_a_idx;rip_b");
    try sameState(&.{names});
    try check(db.usage().transactions == 0 and db.usage().row_locks == 0 and db.usage().table_locks == 0);
}

/// Generated columns: rules, functions they call, families (generated_stored.sql).
fn round20Generated() !void {
    reset();
    try run("CREATE FUNCTION gf1(a int) RETURNS int AS 'SELECT a * 3' IMMUTABLE LANGUAGE sql");
    try run("CREATE TABLE gt12 (a int PRIMARY KEY, b int, c int GENERATED ALWAYS AS (gf1(b)) STORED)");
    try rejectsSaying("DROP FUNCTION gf1(int)", error.DependentObjects, "cannot drop function gf1(integer) because other objects depend on it", "column c of table gt12 depends on function gf1(integer)", "SELECT count(*) FROM pg_proc WHERE proname = 'gf1'", "1");
    try run("CREATE TABLE gtr (a int, b int GENERATED ALWAYS AS (a * 2) STORED)");
    try run("CREATE TABLE gtr_log (op text, old_b int, new_b int)");
    try run("CREATE RULE gtr_ins AS ON INSERT TO gtr DO ALSO INSERT INTO gtr_log VALUES ('INS', NULL, new.b)");
    try run("CREATE RULE gtr_upd AS ON UPDATE TO gtr DO ALSO INSERT INTO gtr_log VALUES ('UPD', old.b, new.b)");
    try run("INSERT INTO gtr (a) VALUES (1)");
    try run("UPDATE gtr SET a = 10");
    try expect("SELECT op, old_b, new_b FROM gtr_log ORDER BY op", "INS|NULL|2;UPD|2|20");
    try sameState(&.{"SELECT op, old_b, new_b FROM gtr_log ORDER BY op"});
}

/// Family recursion, dependent partitions, key images and ON COMMIT DROP.
fn round20Families() !void {
    reset();
    // A volatile default takes a value per row, in the children too.
    try run("CREATE TABLE fp (a int)");
    try run("CREATE TABLE fc () INHERITS (fp)");
    try run("INSERT INTO fp VALUES (1), (2)");
    try run("INSERT INTO fc VALUES (3), (4)");
    try run("ALTER TABLE fp ADD COLUMN r float8 DEFAULT random()");
    try expect("SELECT count(*), count(DISTINCT r) FROM fp", "4|4");
    try run("ALTER TABLE fp ADD COLUMN g int GENERATED ALWAYS AS (a * 2) STORED");
    try expect("SELECT a, g FROM fp ORDER BY a", "1|2;2|4;3|6;4|8");
    try sameState(&.{"SELECT a, r, g FROM fp ORDER BY a"});
    // RESTRICT names the statement's table (reportDependentObjects).
    try run("CREATE TABLE dp (a int) PARTITION BY LIST (a)");
    try run("CREATE TABLE dp1 PARTITION OF dp FOR VALUES IN (1)");
    try run("CREATE VIEW dv AS SELECT a FROM dp1");
    try rejectsSaying("DROP TABLE dp", error.DependentObjects, "cannot drop table dp because other objects depend on it", "view dv depends on table dp1", "SELECT count(*) FROM pg_class WHERE relname IN ('dp', 'dp1', 'dv')", "3");
    // ri_KeysEqual compares images: 1.0 to 1.00 cascades.
    try run("CREATE TABLE np (a numeric PRIMARY KEY)");
    try run("CREATE TABLE nf (a numeric REFERENCES np ON UPDATE CASCADE)");
    try run("INSERT INTO np VALUES (1.0)");
    try run("INSERT INTO nf VALUES (1.0)");
    try run("UPDATE np SET a = 1.00");
    try expect("SELECT a::text FROM nf", "1.00");
    // The child's own scale rounds the cascaded value: still one update.
    try run("CREATE TABLE ns (a numeric(6,1) REFERENCES np ON UPDATE CASCADE)");
    try run("INSERT INTO ns VALUES (1)");
    try run("UPDATE np SET a = 1.000");
    try expect("SELECT nf.a::text, ns.a::text FROM nf, ns", "1.000|1.0");
    // Deferred checks run before the ON COMMIT DROP tables go.
    const tx = try db.begin();
    try statement(tx, "CREATE TEMP TABLE tp (a int PRIMARY KEY) ON COMMIT DROP");
    try statement(tx, "CREATE TEMP TABLE tf (a int REFERENCES tp DEFERRABLE INITIALLY DEFERRED) ON COMMIT DROP");
    try statement(tx, "INSERT INTO tf VALUES (1)");
    try statement(tx, "INSERT INTO tp VALUES (1)");
    // The store's COMMIT: deferred checks, then the ON COMMIT actions.
    try db.deferredViolation(tx);
    try db.preCommit(tx);
    try commit(tx);
    try expect("SELECT count(*) FROM pg_class WHERE relname IN ('tp', 'tf')", "0");
}

/// constraints.sql / index_including.sql / alter_table.sql (round 20):
/// EXCLUDE with expressions, a WHERE predicate, INCLUDE and USING btree;
/// ADD COLUMN with a volatile default through an inheritance tree.
fn round20Near() !void {
    reset();
    const circles = "SELECT count(*) FROM circles";
    const definitions = "SELECT conname, pg_get_constraintdef(oid), conkey FROM pg_constraint WHERE contype = 'x' ORDER BY conname";
    try run("CREATE TABLE circles (c1 circle, c2 text, EXCLUDE USING gist (c1 WITH &&, (c2::circle) WITH &&) WHERE (circle_center(c1) <> '(0,0)'))");
    try run("INSERT INTO circles VALUES ('<(0,0), 5>', '<(0,0), 5>')");
    try run("INSERT INTO circles VALUES ('<(0,0), 5>', '<(0,0), 4>')");
    try run("INSERT INTO circles VALUES ('<(10,10), 10>', '<(0,0), 5>')");
    try rejectsSaying("INSERT INTO circles VALUES ('<(20,20), 10>', '<(0,0), 4>')", error.ExclusionViolation, "conflicting key value violates exclusion constraint \"circles_c1_c2_excl\"",
        "Key (c1, (c2::circle))=(<(20,20),10>, <(0,0),4>) conflicts with existing key (c1, (c2::circle))=(<(10,10),10>, <(0,0),5>).", circles, "3");
    try run("INSERT INTO circles VALUES ('<(20,20), 10>', '<(0,0), 4>') ON CONFLICT ON CONSTRAINT circles_c1_c2_excl DO NOTHING");
    try expect(circles, "3");
    try rejectsSaying("INSERT INTO circles VALUES ('<(20,20), 10>', '<(0,0), 4>') ON CONFLICT ON CONSTRAINT circles_c1_c2_excl DO UPDATE SET c2 = EXCLUDED.c2", error.WrongObjectType,
        "ON CONFLICT DO UPDATE not supported with exclusion constraints", null, circles, "3");
    try run("INSERT INTO circles VALUES ('<(20,20), 1>', '<(0,0), 5>')");
    try run("INSERT INTO circles VALUES ('<(20,20), 10>', '<(10,10), 5>')");
    try rejectsSaying("ALTER TABLE circles ADD EXCLUDE USING gist (c1 WITH &&, (c2::circle) WITH &&)", error.ExclusionViolation, "could not create exclusion constraint \"circles_c1_c2_excl1\"",
        "Key (c1, (c2::circle))=(<(0,0),5>, <(0,0),5>) conflicts with key (c1, (c2::circle))=(<(0,0),5>, <(0,0),4>).", circles, "5");
    try run("REINDEX INDEX circles_c1_c2_excl");
    try expect("SELECT indkey, indnatts, indnkeyatts, indisexclusion, indpred IS NOT NULL, indexprs IS NOT NULL FROM pg_index WHERE indexrelid = 'circles_c1_c2_excl'::regclass", "1 0|2|2|t|t|t");
    try expect("SELECT conkey FROM pg_constraint WHERE conname = 'circles_c1_c2_excl'", "{1,0}");
    // An update into the predicate is checked too.
    try rejects("UPDATE circles SET c1 = '<(11,11), 5>' WHERE c2 = '<(0,0), 4>'", error.ExclusionViolation, circles, "5");
    // The refused ADD EXCLUDE used an OID; the next DDL record carries it.
    try run("CREATE TABLE circles_after (a int)");
    try sameState(&.{ definitions, circles });
    // Replay keeps the expression and the predicate enforced.
    var result: DB.Result = .{};
    try check(if (replica.execute("INSERT INTO circles VALUES ('<(20,20), 10>', '<(0,0), 4>')", &result)) |_| false else |err| err == error.ExclusionViolation);
    try run("DROP TABLE circles");

    // index_including.sql: EXCLUDE USING btree ... INCLUDE.
    try run("CREATE TABLE tbl (c1 int, c2 int, c3 int, c4 box, EXCLUDE USING btree (c1 WITH =) INCLUDE (c3, c4))");
    try expect("SELECT indexrelid::regclass::text, indnatts, indnkeyatts, indisunique, indisprimary, indkey, indclass FROM pg_index WHERE indrelid = 'tbl'::regclass", "tbl_c1_c3_c4_excl|3|1|f|f|1 3 4|1978");
    try expect(definitions, "tbl_c1_c3_c4_excl|EXCLUDE USING btree (c1 WITH =) INCLUDE (c3, c4)|{1}");
    try rejectsSaying("INSERT INTO tbl SELECT 1, 2, 3*x, box('4,4,4,4') FROM generate_series(1,10) AS x", error.ExclusionViolation,
        "conflicting key value violates exclusion constraint \"tbl_c1_c3_c4_excl\"", "Key (c1)=(1) conflicts with existing key (c1)=(1).", "SELECT count(*) FROM tbl", "0");
    try run("INSERT INTO tbl SELECT x, 2*x, NULL, NULL FROM generate_series(1,10) AS x");
    try sameState(&.{definitions});
    // Dropping an included column drops the index.
    try run("ALTER TABLE tbl DROP COLUMN c3");
    try expect(definitions, "");
    try run("DROP TABLE tbl");

    // alter_table.sql: anothertab's predicates survive type changes.
    try run("CREATE TABLE anothertab (f1 int PRIMARY KEY, f3 int, f4 int, f5 int)");
    try run("ALTER TABLE anothertab ADD EXCLUDE USING btree (f3 WITH =)");
    try run("ALTER TABLE anothertab ADD EXCLUDE USING btree (f4 WITH =) WHERE (f4 IS NOT NULL)");
    try run("ALTER TABLE anothertab ADD EXCLUDE USING btree (f4 WITH =) WHERE (f5 > 0)");
    const another = "anothertab_f3_excl|EXCLUDE USING btree (f3 WITH =)|{2};anothertab_f4_excl|EXCLUDE USING btree (f4 WITH =) WHERE ((f4 IS NOT NULL))|{3};anothertab_f4_excl1|EXCLUDE USING btree (f4 WITH =) WHERE ((f5 > 0))|{3}";
    try expect(definitions, another);
    try run("ALTER TABLE anothertab ALTER COLUMN f3 TYPE bigint, ALTER COLUMN f4 TYPE bigint");
    try run("ALTER TABLE anothertab ALTER COLUMN f5 TYPE bigint");
    try expect(definitions, another);
    try run("ALTER TABLE anothertab RENAME COLUMN f5 TO f6");
    try expect("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'anothertab_f4_excl1'", "EXCLUDE USING btree (f4 WITH =) WHERE ((f6 > 0))");
    try sameState(&.{definitions});
    // A column only the predicate reads takes the constraint with it.
    try run("ALTER TABLE anothertab DROP COLUMN f6");
    try expect("SELECT count(*) FROM pg_constraint WHERE conname = 'anothertab_f4_excl1'", "0");
    try run("DROP TABLE anothertab");
    try run("CREATE TABLE ataddindex (f1 varchar(10))");
    try run("INSERT INTO ataddindex (f1) VALUES ('foo'), ('a')");
    try run("ALTER TABLE ataddindex ALTER f1 SET DATA TYPE text, ADD EXCLUDE ((f1 LIKE 'a') WITH =)");
    try expect("SELECT pg_get_indexdef('ataddindex_expr_excl'::regclass), pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'ataddindex_expr_excl'",
        "CREATE INDEX ataddindex_expr_excl ON public.ataddindex USING btree (((f1 ~~ 'a'::text)))|EXCLUDE USING btree (((f1 ~~ 'a'::text)) WITH =)");
    try rejects("INSERT INTO ataddindex VALUES ('bar')", error.ExclusionViolation, "SELECT count(*) FROM ataddindex", "2");
    try sameState(&.{definitions});
    try run("DROP TABLE ataddindex");

    // A partition attached or created carries the parent's constraint.
    try run("CREATE TABLE ep (a int, b int, EXCLUDE USING btree (a WITH =) WHERE (b > 0)) PARTITION BY LIST (a)");
    try run("CREATE TABLE ep1 PARTITION OF ep FOR VALUES IN (1)");
    try run("CREATE TABLE ep2 (a int, b int)");
    try run("ALTER TABLE ep ATTACH PARTITION ep2 FOR VALUES IN (2)");
    try run("INSERT INTO ep VALUES (1, 0), (1, 0), (1, 1), (2, 0), (2, 1)");
    try rejects("INSERT INTO ep VALUES (1, 2)", error.ExclusionViolation, "SELECT count(*) FROM ep", "5");
    try rejects("INSERT INTO ep VALUES (2, 2)", error.ExclusionViolation, "SELECT count(*) FROM ep", "5");
    try expect("SELECT conrelid::regclass::text, conislocal, coninhcount, conparentid <> 0 FROM pg_constraint WHERE contype = 'x' ORDER BY 1", "ep|t|0|f;ep1|f|1|t;ep2|f|1|t");
    try sameState(&.{definitions});
    try run("DROP TABLE ep");

    // index_including.sql: a rolled-back INSERT into an empty table does
    // not put a later row before the first one.
    try run("CREATE TABLE ro (a int PRIMARY KEY)");
    try rejects("INSERT INTO ro SELECT 1 FROM generate_series(1, 10)", error.PrimaryKeyViolation, "SELECT count(*) FROM ro", "0");
    try run("INSERT INTO ro SELECT x FROM generate_series(1, 32) AS x");
    try expect("SELECT a FROM ro LIMIT 1", "1");
    try sameState(&.{"SELECT a FROM ro LIMIT 1"});
    try run("DROP TABLE ro");

    // constraints.sql: a volatile default fills every member's rows.
    try run("CREATE TABLE vp (a int)");
    try run("CREATE TABLE vc () INHERITS (vp)");
    try run("INSERT INTO vp VALUES (1), (2)");
    try run("INSERT INTO vc VALUES (3), (4)");
    try run("ALTER TABLE vp ADD COLUMN d float8 DEFAULT random()");
    try expect("SELECT count(*), count(d), count(DISTINCT d) FROM vp", "4|4|4");
    try sameState(&.{"SELECT a, d FROM vp ORDER BY a"});
}

/// indexing.sql (round 20): a key added to a partitioned table with ONLY is
/// not valid until ALTER INDEX ... ATTACH PARTITION gives it every
/// partition's constraint, as pg_dump writes it.
fn onlyPartitionKeys() !void {
    reset();
    const keys = "SELECT indrelid::regclass::text, indexrelid::regclass::text, inhparent::regclass::text, indisvalid, conislocal, coninhcount FROM pg_index idx " ++
        "LEFT JOIN pg_inherits inh ON (idx.indexrelid = inh.inhrelid) LEFT JOIN pg_constraint con ON (idx.indexrelid = con.conindid) WHERE indrelid::regclass::text NOT LIKE 'pg_toast%' ORDER BY 2";
    try run("CREATE TABLE idxpart (a int) PARTITION BY RANGE (a)");
    try run("CREATE TABLE idxpart0 (LIKE idxpart)");
    try run("ALTER TABLE idxpart0 ADD PRIMARY KEY (a)");
    try run("ALTER TABLE idxpart ATTACH PARTITION idxpart0 FOR VALUES FROM (0) TO (1000)");
    try run("ALTER TABLE ONLY idxpart ADD PRIMARY KEY (a)");
    try expect(keys, "idxpart0|idxpart0_pkey|NULL|t|t|0;idxpart|idxpart_pkey|NULL|f|t|0");
    // An invalid index is no arbiter and no foreign key target.
    try rejects("INSERT INTO idxpart VALUES (1) ON CONFLICT (a) DO NOTHING", error.InvalidColumnReference, "SELECT count(*) FROM idxpart", "0");
    try rejects("CREATE TABLE fkref (a int REFERENCES idxpart)", error.InvalidForeignKey, "SELECT count(*) FROM pg_class WHERE relname = 'fkref'", "0");
    try run("ALTER INDEX idxpart_pkey ATTACH PARTITION idxpart0_pkey");
    const attached = "idxpart0|idxpart0_pkey|idxpart_pkey|t|f|1;idxpart|idxpart_pkey|NULL|t|t|0";
    try expect(keys, attached);
    try quiet("ALTER INDEX idxpart_pkey ATTACH PARTITION idxpart0_pkey");
    try sameState(&.{keys});
    try run("INSERT INTO idxpart VALUES (1) ON CONFLICT (a) DO NOTHING");
    try run("INSERT INTO idxpart VALUES (1) ON CONFLICT (a) DO NOTHING");
    try expect("SELECT count(*) FROM idxpart", "1");
    try rejectsSaying("ALTER TABLE idxpart0 DROP CONSTRAINT idxpart0_pkey", error.InvalidTableDefinition, "cannot drop inherited constraint \"idxpart0_pkey\" of relation \"idxpart0\"", null, keys, attached);
    // New partitions take the key, attached.
    try run("CREATE TABLE idxpart1 PARTITION OF idxpart FOR VALUES FROM (1000) TO (2000)");
    try run("CREATE TABLE idxpart2 (a int NOT NULL)");
    try run("ALTER TABLE idxpart ATTACH PARTITION idxpart2 FOR VALUES FROM (2000) TO (3000)");
    try run("CREATE TABLE idxpart3 (a int PRIMARY KEY)");
    try run("ALTER TABLE idxpart ATTACH PARTITION idxpart3 FOR VALUES FROM (3000) TO (4000)");
    try expect(keys, "idxpart0|idxpart0_pkey|idxpart_pkey|t|f|1;idxpart1|idxpart1_pkey|idxpart_pkey|t|f|1;idxpart2|idxpart2_pkey|idxpart_pkey|t|f|1;idxpart3|idxpart3_pkey|idxpart_pkey|t|f|1;idxpart|idxpart_pkey|NULL|t|t|0");
    try sameState(&.{keys});
    // Detached, the key is the table's own; the parent's takes the rest along.
    try run("ALTER TABLE idxpart DETACH PARTITION idxpart3");
    try run("ALTER TABLE idxpart DROP CONSTRAINT idxpart_pkey");
    try expect(keys, "idxpart3|idxpart3_pkey|NULL|t|t|0");
    try run("DROP TABLE idxpart, idxpart3");

    // The children's columns must be NOT NULL; a UNIQUE constraint attaches.
    try run("CREATE TABLE idxpart (a int) PARTITION BY RANGE (a)");
    try run("CREATE TABLE idxpart0 (LIKE idxpart)");
    try run("ALTER TABLE idxpart0 ADD UNIQUE (a)");
    try run("ALTER TABLE idxpart ATTACH PARTITION idxpart0 DEFAULT");
    try rejectsSaying("ALTER TABLE ONLY idxpart ADD PRIMARY KEY (a)", error.InternalError, "column \"a\" of table \"idxpart0\" is not marked NOT NULL", null, keys, "idxpart0|idxpart0_a_key|NULL|t|t|0");
    try run("ALTER TABLE idxpart0 ALTER COLUMN a SET NOT NULL");
    try run("ALTER TABLE ONLY idxpart ADD PRIMARY KEY (a)");
    try run("ALTER INDEX idxpart_pkey ATTACH PARTITION idxpart0_a_key");
    try expect(keys, "idxpart0|idxpart0_a_key|idxpart_pkey|t|f|1;idxpart|idxpart_pkey|NULL|t|t|0");
    try sameState(&.{keys});
    try run("DROP TABLE idxpart");
    try expect(keys, "");

    // An index without a constraint cannot be attached; until one is, the
    // partition's duplicates are all read.
    try run("CREATE TABLE idxpart (a int, b int) PARTITION BY RANGE (a)");
    try run("CREATE TABLE idxpart1 (a int NOT NULL, b int)");
    try run("ALTER TABLE idxpart ATTACH PARTITION idxpart1 FOR VALUES FROM (1) TO (1000)");
    try run("ALTER TABLE ONLY idxpart ADD PRIMARY KEY (a)");
    try run("INSERT INTO idxpart VALUES (1, 1), (1, 2), (2, 3)");
    try expect("SELECT a, b FROM idxpart WHERE a = 1 ORDER BY b", "1|1;1|2");
    try expect("SELECT x.a, count(*) FROM idxpart x JOIN idxpart y ON x.a = y.a GROUP BY x.a ORDER BY 1", "1|4;2|1");
    try run("DELETE FROM idxpart WHERE b = 2");
    try run("CREATE UNIQUE INDEX ON idxpart1 (a)");
    const unattached = "idxpart1|idxpart1_a_idx|NULL|t|NULL|NULL;idxpart|idxpart_pkey|NULL|f|t|0";
    try rejectsSaying("ALTER INDEX idxpart_pkey ATTACH PARTITION idxpart1_a_idx", error.InvalidObjectDefinition, "cannot attach index \"idxpart1_a_idx\" as a partition of index \"idxpart_pkey\"",
        "The index \"idxpart_pkey\" belongs to a constraint in table \"idxpart\" but no constraint exists for index \"idxpart1_a_idx\".", keys, unattached);
    try run("DROP TABLE idxpart");

    // Exclusion constraints attach when their operators match.
    try run("CREATE TABLE idx_excl_part (a int4range, b int4range) PARTITION BY LIST (a)");
    try run("CREATE TABLE idx_excl_part_1 (a int4range, b int4range)");
    try run("ALTER TABLE ONLY idx_excl_part ATTACH PARTITION idx_excl_part_1 FOR VALUES IN ('[0,1)'::int4range)");
    try run("ALTER TABLE ONLY idx_excl_part ADD CONSTRAINT idxpart_id_data_excl EXCLUDE USING gist (a WITH =, b WITH &&)");
    try run("ALTER TABLE idx_excl_part_1 ADD CONSTRAINT idxpart_1_id_data_excl EXCLUDE USING gist (a WITH &&, b WITH &&)");
    const apart = "idx_excl_part_1|idxpart_1_id_data_excl|NULL|t|t|0;idx_excl_part|idxpart_id_data_excl|NULL|f|t|0";
    try rejectsSaying("ALTER INDEX idxpart_id_data_excl ATTACH PARTITION idxpart_1_id_data_excl", error.InvalidObjectDefinition,
        "cannot attach index \"idxpart_1_id_data_excl\" as a partition of index \"idxpart_id_data_excl\"", "The index definitions do not match.", keys, apart);
    try run("ALTER TABLE idx_excl_part_1 DROP CONSTRAINT idxpart_1_id_data_excl");
    try run("ALTER TABLE idx_excl_part_1 ADD CONSTRAINT idxpart_1_id_data_excl EXCLUDE USING gist (a WITH =, b WITH &&)");
    try run("ALTER INDEX idxpart_id_data_excl ATTACH PARTITION idxpart_1_id_data_excl");
    try expect(keys, "idx_excl_part_1|idxpart_1_id_data_excl|idxpart_id_data_excl|t|f|1;idx_excl_part|idxpart_id_data_excl|NULL|t|t|0");
    try sameState(&.{keys});

    // Without ONLY an EXCLUDE constraint reaches the partitions.
    try run("DROP TABLE idx_excl_part");
    try run("CREATE TABLE xp (a int, b int) PARTITION BY LIST (a)");
    try run("CREATE TABLE xp1 PARTITION OF xp FOR VALUES IN (1)");
    try run("ALTER TABLE xp ADD EXCLUDE USING btree (a WITH =)");
    try expect(keys, "xp1|xp1_a_excl|xp_a_excl|t|f|1;xp|xp_a_excl|NULL|t|t|0");
    try run("INSERT INTO xp VALUES (1, 1)");
    try rejects("INSERT INTO xp VALUES (1, 2)", error.ExclusionViolation, "SELECT count(*) FROM xp", "1");
}

pub fn main() !void {
    try generatedAndRouting();
    try addComputedColumns();
    try addPartitionedIdentity();
    try temporaryIndexAttach();
    try inheritedChecks();
    try selfReferenceLaterKey();
    try foreignKeyClones();
    try volatileAddDefault();
    try createTableWith();
    try deleteSetColumns();
    try foreignKeyForms();
    try rowTypeInUse();
    try temporalPartitioned();
    try coalesceUniqueKeys();
    try onlyIndexArbiter();
    try renamedSerialSequence();
    try likeComments();
    try catalogAndArrayTypmod();
    try compositeArrayDomain();
    try typedTables();
    try insertTargetBounds();
    try tableddlMessages();
    try identityOptionLists();
    try relationSettings();
    try withoutOverlaps();
    try alterColumnType();
    try alterTypeTransactions();
    try craftedRewrites();
    try dropColumnCascade();
    try partitionedIndexes();
    try multiActionKeys();
    try createTableOdds();
    try columnOptionsAndTiming();
    try schemaElements();
    try constraintsAndCollations();
    try identityPartitions();
    try notNullNotValid();
    try partitionedKeysAdded();
    try addColumnSerialAndKeys();
    try keyWithRewrite();
    try round16Partitions();
    try round17Ddl();
    try round19Near();
    try round20Pending();
    try round20ForeignKeys();
    try round20Like();
    try round20Bounds();
    try round20RowTypes();
    try round20Attach();
    try detachedChecks();
    try alterLocks();
    try foreignKeyLocks();
    try foreignKeyInPlace();
    try indexRenames();
    try databaseAcl();
    try round20Generated();
    try round20Families();
    try round20Near();
    try onlyPartitionKeys();
    std.debug.print("contract-sql-ddl-alter: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}
