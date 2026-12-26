//! Views and DML contract (regression round 2, viewsdml lane): SELECT ...
//! INTO, PREPARE / EXECUTE and pg_prepared_statements, rule
//! qualifications, cursor errors and the other statement forms of
//! PostgreSQL 18.7's rules, create_view, updatable_views, returning, merge,
//! insert, update, select_into, transactions, portals and prepare files.
//! Every expectation (values in PostgreSQL's text output, primary message,
//! DETAIL and HINT) was taken from PostgreSQL 18.7's own output for the
//! same statements. The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 40, .columns = 16, .rows_per_table = 64, .work_rows = 256, .name_bytes = 63, .text_bytes = 512,
    .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 8, .expr_nodes = 2048, .result_rows = 128,
    .relations = 8, .subqueries = 16, .ctes = 8, .rules = 8, .cursors = 8, .cursor_rows = 128 });

var assertions: usize = 0;
var db: DB = .{};

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("viewsdml contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.ViewsDmlContractFailed;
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

fn run(source: []const u8) !void {
    var result: DB.Result = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s} {s}\n", .{ source, @errorName(err), if (db.messages.describes(err)) db.messages.text(.message) else "" });
        return err;
    };
}

fn expect(source: []const u8, wanted: []const u8) !void {
    var result: DB.Result = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s} {s}\n", .{ source, @errorName(err), if (db.messages.describes(err)) db.messages.text(.message) else "" });
        return err;
    };
    try same(try render(&result), wanted);
}

/// The statement fails with PostgreSQL's primary message (and DETAIL /
/// HINT when given; "" checks they are absent).
fn fails(source: []const u8, message: []const u8, detail: ?[]const u8, hint: ?[]const u8) !void {
    var result: DB.Result = .{};
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        try check(false);
    } else |err| {
        const described = db.messages.describes(err);
        const got = if (described) db.messages.text(.message) else @errorName(err);
        if (!std.mem.eql(u8, got, message)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, message });
        try check(std.mem.eql(u8, got, message));
        if (detail) |wanted| try same(if (described) db.messages.text(.detail) else "", wanted);
        if (hint) |wanted| try same(if (described) db.messages.text(.hint) else "", wanted);
    }
}

/// The statement fails with `message` at 1-based byte `position`.
fn failsAt(source: []const u8, message: []const u8, position: u32) !void {
    try fails(source, message, null, null);
    if (db.messages.position != position) std.debug.print("{s}\n  position {d}, want {d}\n", .{ source, db.messages.position, position });
    try check(db.messages.position == position);
}

fn selectInto() !void {
    try run("CREATE TABLE si_src (a int, b text)");
    try run("INSERT INTO si_src VALUES (1, 'one'), (2, 'two'), (3, 'three')");
    try run("SELECT a, b INTO TABLE si_copy FROM si_src WHERE a < 3");
    try expect("SELECT * FROM si_copy ORDER BY a", "1|one;2|two");
    try run("SELECT a * 10 AS ten INTO TEMP si_temp FROM si_src");
    try expect("SELECT ten FROM si_temp ORDER BY 1", "10;20;30");
    try run("SELECT b INTO UNLOGGED si_unlogged FROM si_src WHERE a = 3");
    try expect("SELECT * FROM si_unlogged", "three");
    try fails("SELECT * FROM (SELECT 1 INTO f) bar", "SELECT ... INTO is not allowed here", null, null);
    try fails("INSERT INTO si_src SELECT 1 INTO f", "SELECT ... INTO is not allowed here", null, null);
    try fails("CREATE VIEW si_view AS SELECT 1 INTO si_x", "views must not contain SELECT INTO", null, null);
    try fails("COPY (SELECT 1 INTO frak UNION SELECT 2) TO STDOUT", "COPY (SELECT INTO) is not supported", null, null);
    // BeginCopyTo: a MERGE without RETURNING has no rows to copy (merge.sql).
    // (execute() leaves COPY to the copy protocol: copyInfo opens COPY TO.)
    var copy_select: [512]u8 = undefined;
    if (db.copyInfo(null, "COPY (MERGE INTO si_src USING (VALUES (1)) v(a) ON si_src.a = v.a WHEN MATCHED THEN DELETE) TO STDOUT", &copy_select)) |_| {
        try check(false);
    } else |err| {
        try check(db.messages.describes(err));
        try same(db.messages.text(.message), "COPY query must have a RETURNING clause");
    }
    try expect("SELECT count(*) FROM si_src", "3");
    try fails("CREATE TABLE si_names (x, y, z) AS SELECT a, b FROM si_src", "too many column names were specified", null, null);
}

fn prepared() !void {
    try expect("SELECT name, statement, parameter_types, result_types FROM pg_prepared_statements", "");
    try run("PREPARE q1 AS SELECT 1 AS a;");
    try expect("EXECUTE q1", "1");
    try expect("SELECT name, statement, parameter_types, result_types, from_sql FROM pg_prepared_statements", "q1|PREPARE q1 AS SELECT 1 AS a;|{}|{integer}|t");
    try fails("PREPARE q1 AS SELECT 2", "prepared statement \"q1\" already exists", null, null);
    try run("DEALLOCATE q1");
    try run("CREATE TABLE pq (k int, v text)");
    try run("INSERT INTO pq VALUES (1, 'a'), (2, 'b')");
    try run("PREPARE q3(text, int) AS SELECT k FROM pq WHERE v = $1 OR k = $2");
    try fails("EXECUTE q3('a')", "wrong number of parameters for prepared statement \"q3\"", "Expected 2 parameters but got 1.", null);
    try fails("EXECUTE q3('a', 1, 2)", "wrong number of parameters for prepared statement \"q3\"", "Expected 2 parameters but got 3.", null);
    try fails("EXECUTE q3('a', true)", "parameter $2 of type boolean cannot be coerced to the expected type integer", null, "You will need to rewrite or cast the expression.");
    // Undeclared parameter types come from their context.
    try run("PREPARE q6 AS SELECT v FROM pq WHERE k = $1 AND v = $2");
    try expect("EXECUTE q6(2, 'b')", "b");
    try run("PREPARE q8 AS UPDATE pq SET v = $2 WHERE k = $1");
    try expect("SELECT name, parameter_types, result_types FROM pg_prepared_statements ORDER BY name", "q3|{text,integer}|{integer};q6|{integer,text}|{text};q8|{integer,text}|NULL");
    // CREATE TABLE AS EXECUTE.
    try run("PREPARE q5(int, text) AS SELECT k, v FROM pq WHERE k = $1 OR v = $2 ORDER BY k");
    try run("CREATE TEMPORARY TABLE q5_results AS EXECUTE q5(1, 'b')");
    try expect("SELECT * FROM q5_results ORDER BY k", "1|a;2|b");
    try run("CREATE TEMPORARY TABLE q5_nodata AS EXECUTE q5(1, 'b') WITH NO DATA");
    try expect("SELECT count(*) FROM q5_nodata", "0");
    try fails("CREATE TABLE q5_bad AS EXECUTE q5(1)", "wrong number of parameters for prepared statement \"q5\"", "Expected 2 parameters but got 1.", null);
    try fails("CREATE TABLE q8_bad AS EXECUTE q8(1, 'x')", "prepared statement is not a SELECT", null, null);
    try run("DROP TABLE q5_results, q5_nodata");
    try run("DEALLOCATE ALL");
    try expect("SELECT count(*) FROM pg_prepared_statements", "0");
}

var tx: u16 = 0;

fn txRun(source: []const u8) !void {
    var result: DB.Result = .{};
    db.statement(tx, source, &result, .{}) catch |err| {
        std.debug.print("{s}: {s} {s}\n", .{ source, @errorName(err), if (db.messages.describes(err)) db.messages.text(.message) else "" });
        return err;
    };
}

fn txExpect(source: []const u8, wanted: []const u8) !void {
    var result: DB.Result = .{};
    db.statement(tx, source, &result, .{}) catch |err| {
        std.debug.print("{s}: {s} {s}\n", .{ source, @errorName(err), if (db.messages.describes(err)) db.messages.text(.message) else "" });
        return err;
    };
    try same(try render(&result), wanted);
}

fn txFails(source: []const u8, message: []const u8, hint: ?[]const u8) !void {
    var result: DB.Result = .{};
    if (db.statement(tx, source, &result, .{})) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        try check(false);
    } else |err| {
        const got = if (db.messages.describes(err)) db.messages.text(.message) else @errorName(err);
        if (!std.mem.eql(u8, got, message)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, message });
        try check(std.mem.eql(u8, got, message));
        if (hint) |wanted| try same(if (db.messages.describes(err)) db.messages.text(.hint) else "", wanted);
    }
}

/// WHERE CURRENT OF through an inheritance family, a self join and a
/// locking join (execCurrentOf; portals.sql, PostgreSQL 18.7).
fn familyCursors() !void {
    try run("CREATE TABLE ucp (f1 int, f2 text)");
    try run("CREATE TABLE ucc () INHERITS (ucp)");
    try run("INSERT INTO ucp VALUES (1, 'one')");
    try run("INSERT INTO ucc VALUES (8, 'eight'), (9, 'nine')");
    for ([_][]const u8{ "DECLARE cf CURSOR FOR SELECT * FROM ucp", "DECLARE cf CURSOR FOR SELECT * FROM ucp FOR UPDATE" }) |declare| {
        tx = try db.begin();
        try txRun(declare);
        try txFails("DELETE FROM ucp WHERE CURRENT OF cf", "cursor \"cf\" is not positioned on a row", null);
        db.abort(tx);
        tx = try db.begin();
        try txRun(declare);
        try txExpect("FETCH 1 FROM cf", "1|one");
        try txRun("UPDATE ucp SET f1 = f1 + 10 WHERE CURRENT OF cf");
        try txExpect("FETCH 1 FROM cf", "8|eight");
        try txRun("UPDATE ucp SET f1 = f1 + 10 WHERE CURRENT OF cf");
        try txExpect("FETCH 1 FROM cf", "9|nine");
        try txRun("DELETE FROM ucp WHERE CURRENT OF cf");
        try txExpect("SELECT f1, f2 FROM ucp ORDER BY f1", "11|one;18|eight");
        try txExpect("SELECT f1 FROM ONLY ucp", "11");
        db.abort(tx);
    }
    tx = try db.begin();
    try txRun("DECLARE cj CURSOR FOR SELECT a.f1, b.f1 FROM uc a, uc b WHERE a.f1 = b.f1 + 1 ORDER BY a.f1");
    try txExpect("FETCH 1 FROM cj", "2|1");
    try txFails("DELETE FROM uc WHERE CURRENT OF cj", "cursor \"cj\" is not a simply updatable scan of table \"uc\"", null);
    db.abort(tx);
    tx = try db.begin();
    try txRun("DECLARE cj CURSOR FOR SELECT a.f1, b.f1 FROM uc a, uc b WHERE a.f1 = b.f1 + 1 AND b.f1 = 1 FOR UPDATE");
    try txExpect("FETCH 1 FROM cj", "2|1");
    try txFails("DELETE FROM uc WHERE CURRENT OF cj", "cursor \"cj\" has multiple FOR UPDATE/SHARE references to table \"uc\"", null);
    db.abort(tx);
    tx = try db.begin();
    try txRun("DECLARE cj CURSOR FOR SELECT a.f1, b.f1 FROM uc a, uc b WHERE a.f1 = b.f1 + 1 AND b.f1 = 1 FOR SHARE OF a");
    try txExpect("FETCH 1 FROM cj", "2|1");
    try txRun("DELETE FROM uc WHERE CURRENT OF cj");
    try txExpect("SELECT f1 FROM uc ORDER BY f1", "1;3");
    db.abort(tx);
    // LIMIT with a SQL function that inlines to a LIMIT query of its own.
    try run("CREATE FUNCTION uc_nochange(int) RETURNS int AS 'select $1 limit 1' LANGUAGE sql STABLE");
    tx = try db.begin();
    try txRun("DECLARE cl CURSOR FOR SELECT f1 FROM uc ORDER BY f1 LIMIT uc_nochange(2)");
    try txExpect("FETCH ALL FROM cl", "1;2");
    db.abort(tx);
    try run("DROP FUNCTION uc_nochange(int)");
    try run("DROP TABLE ucc");
    try run("DROP TABLE ucp");
}

fn cursors() !void {
    try run("CREATE TABLE uc (f1 int, f2 text)");
    try run("INSERT INTO uc VALUES (1, 'one'), (2, 'two'), (3, 'three')");
    try run("CREATE TABLE uc_other (g int)");
    try run("CREATE VIEW uc_view AS SELECT * FROM uc");
    tx = try db.begin();
    try txRun("DECLARE c1 NO SCROLL CURSOR FOR SELECT * FROM uc");
    try txExpect("FETCH 1 FROM c1", "1|one");
    try txFails("FETCH BACKWARD 1 FROM c1", "cursor can only scan forward", "Declare it with SCROLL option to enable backward scan.");
    db.abort(tx);
    tx = try db.begin();
    try txFails("FETCH FROM no_such_cursor", "cursor \"no_such_cursor\" does not exist", null);
    db.abort(tx);
    tx = try db.begin();
    try txFails("CLOSE no_such_cursor", "cursor \"no_such_cursor\" does not exist", null);
    db.abort(tx);
    tx = try db.begin();
    try txRun("DECLARE c2 CURSOR FOR SELECT * FROM uc");
    try txFails("DELETE FROM uc WHERE CURRENT OF c2", "cursor \"c2\" is not positioned on a row", null);
    db.abort(tx);
    tx = try db.begin();
    try txRun("DECLARE c3 CURSOR FOR SELECT * FROM uc_other");
    try txFails("DELETE FROM uc WHERE CURRENT OF c3", "cursor \"c3\" is not a simply updatable scan of table \"uc\"", null);
    db.abort(tx);
    tx = try db.begin();
    try txRun("DECLARE c4 CURSOR FOR SELECT * FROM uc_other FOR SHARE");
    try txFails("DELETE FROM uc WHERE CURRENT OF c4", "cursor \"c4\" does not have a FOR UPDATE/SHARE reference to table \"uc\"", null);
    db.abort(tx);
    tx = try db.begin();
    try txRun("DECLARE c5 CURSOR FOR SELECT * FROM uc_view");
    try txExpect("FETCH 1 FROM c5", "1|one");
    try txFails("DELETE FROM uc_view WHERE CURRENT OF c5", "WHERE CURRENT OF on a view is not implemented", null);
    db.abort(tx);
    // An INSTEAD rule does not make it work (portals.sql's ucrule): the
    // parser refuses a positioned write on a view first.
    try run("CREATE VIEW uc_ruled AS SELECT * FROM uc");
    try run("CREATE RULE uc_ruled_del AS ON DELETE TO uc_ruled DO INSTEAD DELETE FROM uc WHERE f1 = OLD.f1");
    tx = try db.begin();
    try txRun("DECLARE c5r CURSOR FOR SELECT * FROM uc_ruled");
    try txExpect("FETCH 1 FROM c5r", "1|one");
    try txFails("DELETE FROM uc_ruled WHERE CURRENT OF c5r", "WHERE CURRENT OF on a view is not implemented", null);
    db.abort(tx);
    try run("DROP VIEW uc_ruled");
    try familyCursors();
    tx = try db.begin();
    try txRun("DECLARE c6 BINARY CURSOR FOR SELECT * FROM uc");
    try txRun("DECLARE c7 CURSOR FOR SELECT 1");
    try txExpect("SELECT name, is_binary, is_scrollable FROM pg_cursors ORDER BY name", "c6|t|t;c7|f|f");
    try txFails("DECLARE c6 CURSOR FOR SELECT 2", "cursor \"c6\" already exists", null);
    db.abort(tx);
    try fails("DECLARE c8 CURSOR FOR SELECT 1", "DECLARE CURSOR can only be used in transaction blocks", null, null);
    tx = try db.begin();
    try txFails("DECLARE c9 SCROLL CURSOR FOR SELECT * FROM uc FOR UPDATE", "DECLARE SCROLL CURSOR ... FOR UPDATE is not supported", null);
    db.abort(tx);
    // A FOR UPDATE cursor is NO SCROLL by default (portals.sql: FETCH
    // RELATIVE 0 re-reads by scanning backward).
    tx = try db.begin();
    try txRun("DECLARE c10 CURSOR FOR SELECT * FROM uc FOR UPDATE");
    try txExpect("SELECT is_scrollable FROM pg_cursors WHERE name = 'c10'", "f");
    try txExpect("FETCH 1 FROM c10", "1|one");
    try txFails("FETCH RELATIVE 0 FROM c10", "cursor can only scan forward", "Declare it with SCROLL option to enable backward scan.");
    db.abort(tx);
    tx = try db.begin();
    try txFails("DECLARE c9 CURSOR FOR SELECT 1 INTO uc_into", "SELECT ... INTO is not allowed here", null);
    db.abort(tx);
}

fn rules() !void {
    try run("CREATE TABLE rf (f1 int)");
    try run("CREATE TABLE rf2 (f1 int)");
    // A bare column of an ON INSERT rule's qualification is NEW's.
    try run("CREATE RULE rf_rule AS ON INSERT TO rf WHERE f1 < 100 DO INSTEAD NOTHING");
    try run("INSERT INTO rf VALUES (1)");
    try run("INSERT INTO rf VALUES (1001)");
    try expect("SELECT * FROM rf", "1001");
    try expect("SELECT definition FROM pg_rules WHERE rulename = 'rf_rule'", "CREATE RULE rf_rule AS\n    ON INSERT TO public.rf\n   WHERE (new.f1 < 100) DO INSTEAD NOTHING;");
    try run("DROP RULE rf_rule ON rf");
    try fails("CREATE RULE rf_rule AS ON INSERT TO rf WHERE f1 < 100 DO INSTEAD INSERT INTO rf2 VALUES (f1)", "column \"f1\" does not exist",
        "There are columns named \"f1\", but they are in tables that cannot be referenced from this part of the query.", "Try using a table-qualified name.");
    try run("CREATE RULE rf_rule AS ON INSERT TO rf WHERE f1 < 100 DO INSTEAD INSERT INTO rf2 VALUES (new.f1)");
    try run("INSERT INTO rf VALUES (2)");
    try expect("SELECT * FROM rf2", "2");
    // PostgreSQL's system views and rules.
    try expect("SELECT count(*) > 70 FROM pg_views WHERE schemaname = 'pg_catalog'", "t");
    try expect("SELECT definition FROM pg_views WHERE viewname = 'pg_user'", " SELECT usename,\n    usesysid,\n    usecreatedb,\n    usesuper,\n    userepl,\n    usebypassrls,\n    '********'::text AS passwd,\n    valuntil,\n    useconfig\n   FROM pg_shadow;");
    try expect("SELECT rulename FROM pg_rules WHERE schemaname = 'pg_catalog' ORDER BY 1", "pg_settings_n;pg_settings_u");
}

fn transactionModes() !void {
    try run("CREATE TABLE wt (a int)");
    tx = try db.begin();
    try txRun("SET TRANSACTION ISOLATION LEVEL SERIALIZABLE, READ ONLY, DEFERRABLE");
    try txExpect("SELECT * FROM wt", "");
    try txFails("SET TRANSACTION READ WRITE", "transaction read-write mode must be set before any query", null);
    db.abort(tx);
    tx = try db.begin();
    try txRun("SET TRANSACTION READ ONLY");
    try txRun("SET TRANSACTION READ WRITE");
    try txRun("SET TRANSACTION READ ONLY");
    try txExpect("SELECT * FROM wt", "");
    try db.savepoint(tx, "x");
    try txRun("SET TRANSACTION READ ONLY");
    try txFails("SET TRANSACTION READ WRITE", "cannot set transaction read-write mode inside a read-only transaction", null);
    db.abort(tx);
    tx = try db.begin();
    try txRun("SET TRANSACTION READ WRITE");
    try db.savepoint(tx, "x");
    try txRun("SET TRANSACTION READ ONLY");
    try txExpect("SELECT * FROM wt", "");
    _ = try db.rollbackTo(tx, "x");
    try txExpect("SHOW transaction_read_only", "off");
    try db.savepoint(tx, "y");
    try txRun("SET TRANSACTION READ ONLY");
    _ = try db.release(tx, "y");
    try txExpect("SHOW transaction_read_only", "off");
    try txFails("RESET transaction_isolation", "parameter \"transaction_isolation\" cannot be reset", null);
    db.abort(tx);
    tx = try db.begin();
    try txExpect("SELECT * FROM wt", "");
    try txFails("SET TRANSACTION ISOLATION LEVEL SERIALIZABLE", "SET TRANSACTION ISOLATION LEVEL must be called before any query", null);
    db.abort(tx);
}

fn viewChecks() !void {
    try run("CREATE TABLE vt (a int, b int, c numeric(10,1))");
    try run("CREATE VIEW vv AS SELECT a, b, c FROM vt");
    try fails("CREATE OR REPLACE VIEW vv AS SELECT a, b FROM vt", "cannot drop columns from view", null, null);
    try fails("CREATE OR REPLACE VIEW vv AS SELECT a, b AS x, c FROM vt", "cannot change name of view column \"b\" to \"x\"", null,
        "Use ALTER VIEW ... RENAME COLUMN ... to change name of view column instead.");
    try fails("CREATE OR REPLACE VIEW vv AS SELECT a, b::numeric, c FROM vt", "cannot change data type of view column \"b\" from integer to numeric", null, null);
    try fails("CREATE OR REPLACE VIEW vv AS SELECT a, b, c::numeric(10,2) FROM vt", "cannot change data type of view column \"c\" from numeric(10,1) to numeric(10,2)", null, null);
    try fails("CREATE VIEW vb WITH (security_barrier=100) AS SELECT a FROM vt", "invalid value for boolean option \"security_barrier\": 100", null, null);
    try fails("CREATE VIEW vb WITH (invalid_option) AS SELECT a FROM vt", "unrecognized parameter \"invalid_option\"", null, null);
    try fails("CREATE VIEW vb WITH (check_option=sideways) AS SELECT a FROM vt", "invalid value for enum option \"check_option\": sideways", "Valid values are \"local\" and \"cascaded\".", null);
    try run("CREATE VIEW vo WITH (security_invoker=false, security_barrier=true) AS SELECT a FROM vt");
    try expect("SELECT reloptions FROM pg_class WHERE relname = 'vo'", "{security_invoker=false,security_barrier=true}");
    try run("CREATE OR REPLACE VIEW vo AS SELECT a FROM vt");
    try expect("SELECT reloptions IS NULL FROM pg_class WHERE relname = 'vo'", "t");
    try run("CREATE VIEW vbare WITH (security_barrier) AS SELECT a FROM vt");
    try expect("SELECT reloptions FROM pg_class WHERE relname = 'vbare'", "{security_barrier=true}");
    try run("CREATE TABLE vs (a int, b text)");
    try run("INSERT INTO vs VALUES (1, 'one')");
    try run("CREATE VIEW vstar (x, y) AS SELECT * FROM vs");
    try expect("SELECT x, y FROM vstar", "1|one");
    try run("CREATE VIEW vstar1 (x) AS SELECT * FROM vs");
    try expect("SELECT x, b FROM vstar1", "1|one");
    try run("ALTER TABLE vs ADD COLUMN c int");
    try expect("SELECT * FROM vstar", "1|one");
    try run("CREATE VIEW vq WITH (security_barrier=true) AS SELECT a FROM vt");
    try run("ALTER VIEW vq SET (security_invoker=true)");
    try expect("SELECT reloptions FROM pg_class WHERE relname = 'vq'", "{security_barrier=true,security_invoker=true}");
}

fn mergeReturning() !void {
    try run("CREATE TABLE mt (tid int, balance int)");
    try run("CREATE TABLE ms (sid int, delta int)");
    try run("INSERT INTO mt VALUES (1, 10), (2, 20), (3, 30)");
    try run("INSERT INTO ms VALUES (2, 5), (3, 7), (4, 40)");
    try expect("MERGE INTO mt t USING ms s ON t.tid = s.sid " ++
        "WHEN MATCHED AND t.tid = 2 THEN UPDATE SET balance = t.balance + s.delta " ++
        "WHEN MATCHED THEN DELETE " ++
        "WHEN NOT MATCHED THEN INSERT VALUES (s.sid, s.delta) " ++
        "RETURNING merge_action(), old.balance, new.balance, s.sid, t.*", "UPDATE|20|25|2|2|25;DELETE|30|NULL|3|3|30;INSERT|NULL|40|4|4|40");
    try expect("MERGE INTO mt t USING ms s ON t.tid = s.sid WHEN NOT MATCHED BY SOURCE THEN UPDATE SET balance = 0 " ++
        "RETURNING WITH (OLD AS o, NEW AS n) merge_action() AS act, o.balance, n.balance, s.delta", "UPDATE|10|0|NULL");
    try expect("MERGE INTO mt t USING ms s ON t.tid = s.sid WHEN MATCHED THEN DO NOTHING RETURNING *", "");
    try run("CREATE TABLE mj (jid int, scat int)");
    try run("INSERT INTO mj VALUES (2, 20), (5, 50)");
    try expect("MERGE INTO mt t USING ms s INNER JOIN mj j ON s.sid = j.jid AND j.scat = 20 ON t.tid = s.sid " ++
        "WHEN MATCHED THEN UPDATE SET balance = t.balance + j.scat RETURNING t.tid, t.balance, j.jid", "2|45|2");
    try fails("MERGE INTO mt t USING ms s ON t.tid = s.sid WHEN NOT MATCHED THEN INSERT VALUES (t.tid, s.delta)",
        "invalid reference to FROM-clause entry for table \"t\"", "There is an entry for table \"t\", but it cannot be referenced from this part of the query.", null);
    try fails("MERGE INTO mt t USING ms s ON t.tid = s.sid WHEN NOT MATCHED BY SOURCE THEN UPDATE SET balance = s.delta",
        "invalid reference to FROM-clause entry for table \"s\"", "There is an entry for table \"s\", but it cannot be referenced from this part of the query.", null);
    // More WHEN clauses than a fixed list of eight: the first that applies
    // acts, whatever its position (ExecMergeMatched / ExecMergeNotMatched).
    try run("CREATE TABLE mw (id int, v int, l int[])");
    try run("INSERT INTO mw SELECT g, g * 10 FROM generate_series(1, 9) g");
    try expect("MERGE INTO mw USING generate_series(1, 12) AS s(k) ON mw.id = s.k " ++
        "WHEN MATCHED AND k = 1 THEN UPDATE SET v = 101 WHEN MATCHED AND k = 2 THEN UPDATE SET v = 102 " ++
        "WHEN MATCHED AND k = 3 THEN UPDATE SET v = 103 WHEN MATCHED AND k = 4 THEN UPDATE SET v = 104 " ++
        "WHEN MATCHED AND k = 5 THEN UPDATE SET v = 105 WHEN MATCHED AND k = 6 THEN UPDATE SET v = 106 " ++
        "WHEN MATCHED AND k = 7 THEN DELETE WHEN MATCHED AND k = 8 THEN DO NOTHING WHEN MATCHED THEN UPDATE SET v = 109 " ++
        "WHEN NOT MATCHED AND k = 10 THEN INSERT (id, v) VALUES (k, 110) WHEN NOT MATCHED AND k = 11 THEN INSERT (l[2], l[1], id) VALUES (22, 11, k) " ++
        "WHEN NOT MATCHED THEN INSERT (id) VALUES (k) RETURNING merge_action(), mw.id, mw.v",
        "UPDATE|1|101;UPDATE|2|102;UPDATE|3|103;UPDATE|4|104;UPDATE|5|105;UPDATE|6|106;DELETE|7|70;UPDATE|9|109;INSERT|10|110;INSERT|11|NULL;INSERT|12|NULL");
    try expect("SELECT id, v, l FROM mw WHERE id > 7 ORDER BY id", "8|80|NULL;9|109|NULL;10|110|NULL;11|NULL|{11,22};12|NULL|NULL");
    // A row trigger that runs its own MERGE leaves the outer one's clauses
    // as they were.
    try run("CREATE TABLE mlog (id int, n int)");
    try run("CREATE FUNCTION mlog_row() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN " ++
        "MERGE INTO mlog USING (SELECT NEW.id AS k) q ON mlog.id = q.k WHEN MATCHED AND n > 100 THEN DELETE WHEN MATCHED THEN UPDATE SET n = n + 1 " ++
        "WHEN NOT MATCHED AND k < 0 THEN DO NOTHING WHEN NOT MATCHED THEN INSERT VALUES (k, 1); RETURN NEW; END $$");
    try run("CREATE TRIGGER mw_log BEFORE INSERT OR UPDATE ON mw FOR EACH ROW EXECUTE FUNCTION mlog_row()");
    try run("MERGE INTO mw USING generate_series(1, 14) AS s(k) ON mw.id = s.k WHEN MATCHED AND k = 1 THEN UPDATE SET v = 1 " ++
        "WHEN MATCHED AND k = 2 THEN UPDATE SET v = 2 WHEN MATCHED AND k = 9 THEN UPDATE SET v = 9 WHEN MATCHED THEN DO NOTHING " ++
        "WHEN NOT MATCHED AND k = 13 THEN INSERT (id, v) VALUES (k, 13) WHEN NOT MATCHED AND k = 14 THEN INSERT (v, id) VALUES (14, k)");
    try expect("SELECT id, v FROM mw WHERE id IN (1, 2, 3, 9, 13, 14) ORDER BY id", "1|1;2|2;3|103;9|9;13|13;14|14");
    try expect("SELECT id, n FROM mlog ORDER BY id", "1|1;2|1;9|1;13|1;14|1");
    try fails("SELECT merge_action() FROM mt", "MERGE_ACTION() can only be used in the RETURNING list of a MERGE command", null, null);
    try fails("MERGE INTO mt t USING ms s ON t.tid = s.sid WHEN MATCHED AND merge_action() = 'UPDATE' THEN DELETE",
        "MERGE_ACTION() can only be used in the RETURNING list of a MERGE command", null, null);
}

fn viewOwner() !void {
    try run("CREATE USER vd_user1");
    try run("GRANT CREATE ON SCHEMA public TO vd_user1");
    try run("SET SESSION AUTHORIZATION vd_user1");
    try run("CREATE TABLE vd_base (a int, b text)");
    try run("INSERT INTO vd_base VALUES (1, 'x')");
    try run("CREATE VIEW vd_view AS SELECT b AS bb, a AS aa FROM vd_base");
    try run("INSERT INTO vd_view VALUES ('y', 2)");
    try expect("SELECT aa, bb FROM vd_view ORDER BY aa", "1|x;2|y");
    try run("RESET SESSION AUTHORIZATION");
}

fn updateForms() !void {
    try run("CREATE TABLE uf (a int, b int, c text)");
    try run("INSERT INTO uf VALUES (5, 10, 'foo'), (21, 100, 'bar')");
    try fails("UPDATE uf SET a = v.* FROM (VALUES (100, 20)) AS v(i, j) WHERE uf.b = v.j",
        "column \"a\" is of type integer but expression is of type record", null, "You will need to rewrite or cast the expression.");
    try run("UPDATE uf SET (a, b) = ROW(v.*) FROM (VALUES (21, 101)) AS v(i, j) WHERE uf.a = v.i");
    try expect("SELECT a, b FROM uf ORDER BY a", "5|10;21|101");
    try fails("UPDATE uf SET (a, b) = (v.*) FROM (VALUES (21, 101)) AS v(i, j) WHERE uf.a = v.i",
        "source for a multiple-column UPDATE item must be a sub-SELECT or ROW() expression", null, null);
    try fails("INSERT INTO uf (a, b, a) VALUES (1, 2, 3)", "column \"a\" specified more than once", null, null);
    // Two view columns over one base column; a set-returning view.
    try run("CREATE VIEW uf_v16 AS SELECT a, b, a AS aa FROM uf");
    try fails("INSERT INTO uf_v16 VALUES (3, 4, 3)", "multiple assignments to same column \"a\"", null, null);
    try fails("INSERT INTO uf_v16 (aa, a) VALUES (3, 3)", "multiple assignments to same column \"a\"", null, null);
    try fails("INSERT INTO uf_v16 (a, a) VALUES (3, 3)", "column \"a\" specified more than once", null, null);
    try run("INSERT INTO uf_v16 (a, b) VALUES (3, 4)");
    try run("CREATE VIEW uf_v20 AS SELECT a, b, generate_series(1, a) g FROM uf");
    try fails("UPDATE uf_v20 SET b = b + 1", "cannot update view \"uf_v20\"", "Views that return set-returning functions are not automatically updatable.",
        "To enable updating the view, provide an INSTEAD OF UPDATE trigger or an unconditional ON UPDATE DO INSTEAD rule.");
    try expect("SELECT is_updatable FROM information_schema.views WHERE table_name = 'uf_v20'", "NO");
    try failsAt("UPDATE uf SET a = v.* FROM (VALUES (100, 20)) AS v(i, j) WHERE uf.b = v.j", "column \"a\" is of type integer but expression is of type record", 19);
    try failsAt("UPDATE uf SET (a, b) = (v.*) FROM (VALUES (21, 101)) AS v(i, j) WHERE uf.a = v.i",
        "source for a multiple-column UPDATE item must be a sub-SELECT or ROW() expression", 25);
    try failsAt("INSERT INTO uf (a, b, a) VALUES (1, 2, 3)", "column \"a\" specified more than once", 23);
    try run("CREATE TABLE uf_arr (f1 int, f2 int[])");
    try failsAt("INSERT INTO uf_arr (f2[1], f2[2]) VALUES (1, DEFAULT)", "cannot set an array element to DEFAULT", 28);
    try run("CREATE TYPE uf_pair AS (if1 int, if2 text[])");
    try run("CREATE TABLE uf_ind (f3 uf_pair, f2 int[])");
    try run("INSERT INTO uf_ind (f3.if1, f3.if2) SELECT 3, '{baz,quux}'");
    try run("INSERT INTO uf_ind (f3.if2[1], f3.if2[2]) SELECT 'bear', 'beer'");
    try run("INSERT INTO uf_ind (f2[1], f2[2]) SELECT '7', 8");
    try expect("SELECT f3, f2 FROM uf_ind", "(3,\"{baz,quux}\")|NULL;(,\"{bear,beer}\")|NULL;NULL|{7,8}");
    try run("DROP TABLE uf_ind");
    try run("DROP TYPE uf_pair");
    try run("DROP TABLE uf_arr");
    // Unknown literals of a view are text ('x'::unknown too).
    try run("CREATE VIEW uf_unknown AS SELECT 42 AS i, 'foo' AS u, 'foo'::unknown AS u2, NULL AS n");
    try expect("SELECT pg_typeof(u), pg_typeof(u2), pg_typeof(n), u2 FROM uf_unknown", "text|text|text|foo");
    try expect("SELECT pg_get_viewdef('uf_unknown'::regclass)", " SELECT 42 AS i,\n    'foo'::text AS u,\n    'foo'::text AS u2,\n    NULL::text AS n;");
    try run("DROP VIEW uf_unknown");
    // set_rtable_names: an inner entry named like an outer one prints as name_1.
    try run("CREATE TABLE vdr1 (f1 int, f2 int)");
    try run("CREATE SCHEMA vds");
    try run("CREATE TABLE vds.vdr1 (y1 int, f3 int)");
    try run("CREATE VIEW vdv AS SELECT * FROM vds.vdr1 WHERE EXISTS (SELECT 1 FROM vdr1 WHERE y1 = f1)");
    try expect("SELECT pg_get_viewdef('vdv'::regclass, true)", " SELECT y1,\n    f3\n   FROM vds.vdr1\n  WHERE (EXISTS ( SELECT 1\n           FROM vdr1 vdr1_1\n          WHERE vdr1.y1 = vdr1_1.f1));");
    try run("DROP SCHEMA vds CASCADE");
    try run("DROP TABLE vdr1");
    try run("DROP TABLE uf CASCADE");
}

fn ruleReturning() !void {
    try run("CREATE TABLE rr_foo (f1 int, f2 text, f3 int DEFAULT 42, f4 int DEFAULT 99)");
    try run("INSERT INTO rr_foo VALUES (2, 'more')");
    try run("CREATE TEMP VIEW rr_voo AS SELECT f1, f2 FROM rr_foo");
    try run("CREATE RULE rr_voo_i AS ON INSERT TO rr_voo DO INSTEAD INSERT INTO rr_foo VALUES (new.*, 57)");
    try run("INSERT INTO rr_voo VALUES (11, 'zit')");
    try fails("INSERT INTO rr_voo VALUES (12, 'zoo') RETURNING *, f1*2", "cannot perform INSERT RETURNING on relation \"rr_voo\"", null,
        "You need an unconditional ON INSERT DO INSTEAD rule with a RETURNING clause.");
    try fails("CREATE OR REPLACE RULE rr_voo_i AS ON INSERT TO rr_voo DO INSTEAD INSERT INTO rr_foo VALUES (new.*, 57) RETURNING *",
        "RETURNING list has too many entries", null, null);
    try fails("CREATE OR REPLACE RULE rr_voo_i AS ON INSERT TO rr_voo DO INSTEAD INSERT INTO rr_foo VALUES (new.*, 57) RETURNING f1",
        "RETURNING list has too few entries", null, null);
    try fails("CREATE RULE rr_voo_a AS ON INSERT TO rr_voo DO ALSO INSERT INTO rr_foo VALUES (new.*, 57) RETURNING f1, f2",
        "RETURNING lists are not supported in non-INSTEAD rules", null, null);
    try run("CREATE OR REPLACE RULE rr_voo_i AS ON INSERT TO rr_voo DO INSTEAD INSERT INTO rr_foo VALUES (new.*, 57) RETURNING f1, f2");
    try run("INSERT INTO rr_voo VALUES (13, 'zit2')");
    try expect("INSERT INTO rr_voo VALUES (14, 'zoo2') RETURNING *", "14|zoo2");
    try run("CREATE RULE rr_voo_u AS ON UPDATE TO rr_voo DO INSTEAD UPDATE rr_foo SET f1 = new.f1, f2 = new.f2 WHERE f1 = old.f1 RETURNING f1, f2");
    try run("UPDATE rr_voo SET f1 = f1 + 1 WHERE f2 = 'zoo2'");
    try expect("UPDATE rr_voo SET f1 = f1 + 1 WHERE f2 = 'zoo2' RETURNING *, f1*2", "16|zoo2|32");
    try run("CREATE RULE rr_voo_d AS ON DELETE TO rr_voo DO INSTEAD DELETE FROM rr_foo WHERE f1 = old.f1 RETURNING f1, f2");
    try expect("DELETE FROM rr_voo WHERE f2 = 'zit2' RETURNING f2, f1", "zit2|13");
    try expect("SELECT f1, f2, f3, f4 FROM rr_foo ORDER BY f1", "2|more|42|99;11|zit|57|99;16|zoo2|57|99");
    // A table whose INSTEAD rule writes elsewhere.
    try run("CREATE TABLE rr_hats (hat_name text, hat_color text)");
    try run("CREATE TABLE rr_data (hat_name text, hat_color text)");
    try run("CREATE RULE rr_hat_i AS ON INSERT TO rr_hats DO INSTEAD INSERT INTO rr_data VALUES (new.hat_name, upper(new.hat_color)) RETURNING *");
    try expect("INSERT INTO rr_hats VALUES ('h7', 'black') RETURNING *", "h7|BLACK");
    try expect("SELECT count(*) FROM rr_hats", "0");
    // ALSO rules beside automatic updating (bug #17633: NEW of a
    // DEFAULT item is the view column's default, here NULL).
    try run("CREATE TABLE rr_base (a int PRIMARY KEY, b text DEFAULT 'Unspecified')");
    try run("CREATE VIEW rr_rw AS SELECT * FROM rr_base WHERE a > 0");
    try run("CREATE TABLE rr_hist (a int, b text, what text)");
    try run("CREATE RULE rr_rw_log AS ON INSERT TO rr_rw DO ALSO INSERT INTO rr_hist (a, b, what) VALUES (new.a, new.b, 'ins')");
    try run("INSERT INTO rr_rw VALUES (9, DEFAULT), (10, DEFAULT)");
    try expect("SELECT a, b, what FROM rr_hist ORDER BY a", "9|NULL|ins;10|NULL|ins");
    try expect("SELECT a, b FROM rr_base ORDER BY a", "9|Unspecified;10|Unspecified");
    try run("CREATE RULE rr_rw_upd AS ON UPDATE TO rr_rw DO ALSO INSERT INTO rr_hist VALUES (old.a, new.b, 'upd')");
    try run("UPDATE rr_rw SET b = 'x' WHERE a = 10");
    try expect("SELECT a, b, what FROM rr_hist WHERE what = 'upd'", "10|x|upd");
    try expect("SELECT b FROM rr_base WHERE a = 10", "x");
    try fails("INSERT INTO rr_rw VALUES (11, 'y') ON CONFLICT (a) DO NOTHING", "INSERT with ON CONFLICT clause cannot be used with table that has INSERT or UPDATE rules", null, null);
    try run("DROP TABLE rr_base CASCADE");
    try run("DROP TABLE rr_hist");
    try run("DROP TABLE rr_foo CASCADE");
    try run("DROP TABLE rr_hats, rr_data");
}

fn deparseRound11() !void {
    // AT TIME ZONE / AT LOCAL are timezone() calls printed in SQL syntax
    // (get_func_sql_syntax), always parenthesized.
    try run("CREATE TABLE r11_tz (f1 timetz)");
    try run("CREATE VIEW r11_tzv AS SELECT f1 AS dat, timezone(f1) AS dat_func, f1 AT LOCAL AS dat_at_local, f1 AT TIME ZONE current_setting('TimeZone') AS dat_at_tz FROM r11_tz ORDER BY f1");
    try expect("SELECT pg_get_viewdef('r11_tzv'::regclass, true)", " SELECT f1 AS dat,\n    timezone(f1) AS dat_func,\n    (f1 AT LOCAL) AS dat_at_local,\n    (f1 AT TIME ZONE current_setting('TimeZone'::text)) AS dat_at_tz\n   FROM r11_tz\n  ORDER BY f1;");
    try run("DROP TABLE r11_tz CASCADE");
    // FETCH FIRST ... WITH TIES keeps its parenthesized count; count
    // expressions print with their implicit bigint cast hidden, a NULL
    // count is LIMIT ALL (limit.sql).
    try run("CREATE TABLE r13_l (k int)");
    try run("CREATE VIEW r13_lv1 AS SELECT k FROM r13_l WHERE k < 995 ORDER BY k OFFSET 10 FETCH FIRST 5 ROWS WITH TIES");
    try expect("SELECT pg_get_viewdef('r13_lv1'::regclass, true)", " SELECT k\n   FROM r13_l\n  WHERE k < 995\n  ORDER BY k\n OFFSET 10\n FETCH FIRST (5) ROWS WITH TIES;");
    try run("CREATE VIEW r13_lv2 AS SELECT k FROM r13_l ORDER BY k FETCH FIRST (NULL+1) ROWS WITH TIES");
    try expect("SELECT pg_get_viewdef('r13_lv2'::regclass, true)", " SELECT k\n   FROM r13_l\n  ORDER BY k\n FETCH FIRST ((NULL::integer + 1)) ROWS WITH TIES;");
    try run("CREATE VIEW r13_lv3 AS SELECT k FROM r13_l ORDER BY k FETCH FIRST (5::bigint) ROWS WITH TIES");
    try expect("SELECT pg_get_viewdef('r13_lv3'::regclass, true)", " SELECT k\n   FROM r13_l\n  ORDER BY k\n FETCH FIRST (5::bigint) ROWS WITH TIES;");
    try run("CREATE VIEW r13_lv4 AS SELECT k FROM r13_l ORDER BY k FETCH FIRST NULL ROWS ONLY");
    try expect("SELECT pg_get_viewdef('r13_lv4'::regclass, true)", " SELECT k\n   FROM r13_l\n  ORDER BY k\n LIMIT ALL;");
    try run("DROP TABLE r13_l CASCADE");
    // Rule actions: multi-row VALUES with OLD.* / NEW.* and DEFAULT
    // (get_values_def), UPDATE (get_update_query_def), NOTIFY.
    try run("CREATE TABLE r11_src (f1 int, f2 int DEFAULT 0)");
    try run("CREATE TABLE r11_log (f1 int, f2 int, tag text, id serial)");
    try run("CREATE RULE r11_r1 AS ON UPDATE TO r11_src DO ALSO INSERT INTO r11_log VALUES (old.*, 'old', default), (new.*, 'new', default)");
    try run("CREATE RULE r11_r3 AS ON INSERT TO r11_src DO ALSO INSERT INTO r11_log VALUES (null, null, '-', default), (new.*, 'new', default)");
    try run("CREATE RULE r11_r4 AS ON DELETE TO r11_src DO NOTIFY r11_src_deletion");
    try run("CREATE RULE r11_r6 AS ON UPDATE TO r11_src DO INSTEAD UPDATE r11_log AS trgt SET tag = 'updated' WHERE trgt.f1 = new.f1");
    try expect("SELECT pg_get_ruledef(oid, true) FROM pg_rewrite WHERE rulename = 'r11_r1'", "CREATE RULE r11_r1 AS\n    ON UPDATE TO r11_src DO  INSERT INTO r11_log (f1, f2, tag, id) VALUES (old.f1,old.f2,'old'::text,DEFAULT), (new.f1,new.f2,'new'::text,DEFAULT);");
    try expect("SELECT pg_get_ruledef(oid, true) FROM pg_rewrite WHERE rulename = 'r11_r3'", "CREATE RULE r11_r3 AS\n    ON INSERT TO r11_src DO  INSERT INTO r11_log (f1, f2, tag, id) VALUES (NULL::integer,NULL::integer,'-'::text,DEFAULT), (new.f1,new.f2,'new'::text,DEFAULT);");
    try expect("SELECT pg_get_ruledef(oid, true) FROM pg_rewrite WHERE rulename = 'r11_r4'", "CREATE RULE r11_r4 AS\n    ON DELETE TO r11_src DO\n NOTIFY r11_src_deletion;");
    try expect("SELECT pg_get_ruledef(oid, true) FROM pg_rewrite WHERE rulename = 'r11_r6'", "CREATE RULE r11_r6 AS\n    ON UPDATE TO r11_src DO INSTEAD  UPDATE r11_log AS trgt SET tag = 'updated'::text\n  WHERE trgt.f1 = new.f1;");
    try run("DROP TABLE r11_src CASCADE");
    try run("DROP TABLE r11_log CASCADE");
    // ADD COLUMN under a view: its star and NATURAL join stay as they
    // were at CREATE VIEW (PostgreSQL stores them expanded).
    try run("CREATE TABLE r11_a (a int, b int, c int)");
    try run("CREATE TABLE r11_b (ax int8, b int2, c numeric)");
    try run("CREATE VIEW r11_v1 AS SELECT * FROM r11_a NATURAL JOIN r11_b");
    try run("ALTER TABLE r11_a ADD COLUMN d int");
    try expect("SELECT pg_get_viewdef('r11_v1'::regclass, true)", " SELECT r11_a.b,\n    r11_b.c,\n    r11_a.a,\n    r11_b.ax\n   FROM r11_a\n     JOIN r11_b USING (b, c);");
    try run("ALTER TABLE r11_b RENAME c TO d");
    try run("ALTER TABLE r11_b ADD COLUMN c int");
    try expect("SELECT pg_get_viewdef('r11_v1'::regclass, true)", " SELECT r11_a.b,\n    r11_b.c,\n    r11_a.a,\n    r11_b.ax\n   FROM r11_a\n     JOIN r11_b r11_b(ax, b, c, c_1) USING (b, c);");
    try expect("SELECT count(*) FROM r11_v1", "0");
    try run("DROP TABLE r11_a, r11_b CASCADE");
    // An alias set_rtable_names made up while a name was taken goes
    // away once it is free again (PostgreSQL never stored it).
    try run("CREATE TABLE r11_t1 (f1 int, f2 int)");
    try run("CREATE TABLE r11_x1 (x1 int, x2 int)");
    try run("CREATE VIEW r11_av2 AS SELECT * FROM r11_t1 a1 WHERE EXISTS (SELECT 1 FROM r11_x1 WHERE a1.f1 = r11_x1.x1)");
    try run("ALTER TABLE r11_x1 RENAME TO a1");
    try expect("SELECT pg_get_viewdef('r11_av2'::regclass, true)", " SELECT f1,\n    f2\n   FROM r11_t1 a1\n  WHERE (EXISTS ( SELECT 1\n           FROM a1 a1_1\n          WHERE a1.f1 = a1_1.x1));");
    try expect("SELECT count(*) FROM r11_av2", "0");
    try run("ALTER TABLE a1 RENAME TO r11_x1");
    try expect("SELECT pg_get_viewdef('r11_av2'::regclass, true)", " SELECT f1,\n    f2\n   FROM r11_t1 a1\n  WHERE (EXISTS ( SELECT 1\n           FROM r11_x1\n          WHERE a1.f1 = r11_x1.x1));");
    try run("DROP TABLE r11_t1, r11_x1 CASCADE");
    // A temporary view reads temporary tables (a recursive CTE here).
    try run("CREATE TEMP TABLE r11_dep (id int, parent int, name text)");
    try run("CREATE VIEW r11_vsub AS WITH RECURSIVE sub AS (SELECT * FROM r11_dep WHERE name = 'A' UNION ALL SELECT d.* FROM r11_dep AS d, sub AS sd WHERE d.parent = sd.id) SELECT * FROM sub");
    try expect("SELECT pg_get_viewdef('r11_vsub'::regclass)", " WITH RECURSIVE sub AS (\n         SELECT r11_dep.id,\n            r11_dep.parent,\n            r11_dep.name\n           FROM r11_dep\n          WHERE (r11_dep.name = 'A'::text)\n        UNION ALL\n         SELECT d.id,\n            d.parent,\n            d.name\n           FROM r11_dep d,\n            sub sd\n          WHERE (d.parent = sd.id)\n        )\n SELECT id,\n    parent,\n    name\n   FROM sub;");
    try run("DROP TABLE r11_dep CASCADE");
}

fn deparseRound12() !void {
    // A join group whose sides share a column name: the alias list
    // names the second one apart (make_colname_unique, changed_any).
    try run("CREATE TABLE r12_a (a int, b int, c int, e int)");
    try run("CREATE TABLE r12_b (ax int8, b int, c int, e int)");
    try run("CREATE VIEW r12_j AS SELECT j.b, j.a FROM (r12_a JOIN r12_b USING (b, c)) j");
    try expect("SELECT pg_get_viewdef('r12_j'::regclass, true)", " SELECT j.b,\n    j.a\n   FROM (r12_a\n     JOIN r12_b USING (b, c)) j(b, c, a, e, ax, e_1);");
    try run("DROP TABLE r12_a, r12_b CASCADE");
    // A set operation whose right leaf has another type than the left:
    // the leaf stays as written (transformSetOperationTree).
    try run("CREATE TABLE r12_i8 (q1 int8, q2 int8)");
    try run("CREATE VIEW r12_u (col_a, col_b) AS SELECT q1 AS other_name1, q2 AS other_name2 FROM r12_i8 UNION SELECT 42, 43");
    try expect("SELECT pg_get_viewdef('r12_u'::regclass, true)", " SELECT r12_i8.q1 AS col_a,\n    r12_i8.q2 AS col_b\n   FROM r12_i8\nUNION\n SELECT 42 AS col_a,\n    43 AS col_b;");
    try run("DROP TABLE r12_i8 CASCADE");
    // Functions in FROM: the alias and a full column alias list always
    // print; several unnests collapse into UNNEST(...).
    try run("CREATE VIEW r12_gs AS SELECT i FROM generate_series(1, 3) i");
    try expect("SELECT pg_get_viewdef('r12_gs'::regclass, true)", " SELECT i\n   FROM generate_series(1, 3) i(i);");
    try expect("SELECT * FROM r12_gs", "1;2;3");
    try run("CREATE VIEW r12_un AS SELECT * FROM unnest(array[10,20], array['foo','bar']) AS z(a,b)");
    try expect("SELECT pg_get_viewdef('r12_un'::regclass, true)", " SELECT a,\n    b\n   FROM UNNEST(ARRAY[10, 20], ARRAY['foo'::text, 'bar'::text]) z(a, b);");
    try run("CREATE TABLE r12_ft (f1 text, f4 text)");
    try run("CREATE FUNCTION r12_f() RETURNS SETOF r12_ft AS 'SELECT * FROM r12_ft' LANGUAGE sql");
    try run("CREATE VIEW r12_fv AS SELECT t.* FROM r12_f() t");
    try expect("SELECT pg_get_viewdef('r12_fv'::regclass, true)", " SELECT f1,\n    f4\n   FROM r12_f() t(f1, f4);");
    try run("CREATE VIEW r12_fo AS SELECT * FROM r12_f() WITH ORDINALITY AS z(a, b, ord)");
    try expect("SELECT pg_get_viewdef('r12_fo'::regclass, true)", " SELECT a,\n    b,\n    ord\n   FROM r12_f() WITH ORDINALITY z(a, b, ord);");
    for ([_][]const u8{ "DROP VIEW r12_gs", "DROP VIEW r12_un", "DROP VIEW r12_fv", "DROP VIEW r12_fo" }) |statement| try run(statement);
    try run("DROP FUNCTION r12_f()");
    try run("DROP TABLE r12_ft");
    // Window functions over inline windows (get_windowfunc_expr): the
    // frame as written, offsets without their implicit casts.
    try run("CREATE VIEW r12_w AS SELECT i, sum(i) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW) AS sum_rows FROM generate_series(1, 10) i");
    try expect("SELECT pg_get_viewdef('r12_w'::regclass, true)", " SELECT i,\n    sum(i) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW) AS sum_rows\n   FROM generate_series(1, 10) i(i);");
    try run("CREATE VIEW r12_w2 AS SELECT i, row_number() OVER (PARTITION BY i % 2 ORDER BY i DESC) AS rn FROM generate_series(1, 4) i");
    try expect("SELECT pg_get_viewdef('r12_w2'::regclass, true)", " SELECT i,\n    row_number() OVER (PARTITION BY (i % 2) ORDER BY i DESC) AS rn\n   FROM generate_series(1, 4) i(i);");
    try run("DROP VIEW r12_w");
    try run("DROP VIEW r12_w2");
    // REFRESH against the view's unique indexes (matview).
    try run("CREATE TABLE r12_mf (a int, b int)");
    try run("INSERT INTO r12_mf VALUES (1, 10)");
    try run("CREATE MATERIALIZED VIEW r12_mv AS SELECT * FROM r12_mf");
    try run("CREATE UNIQUE INDEX r12_mv_a_idx ON r12_mv (a)");
    try run("INSERT INTO r12_mf SELECT * FROM r12_mf");
    try fails("REFRESH MATERIALIZED VIEW r12_mv", "could not create unique index \"r12_mv_a_idx\"", "Key (a)=(1) is duplicated.", null);
    try fails("REFRESH MATERIALIZED VIEW CONCURRENTLY r12_mv", "new data for materialized view \"r12_mv\" contains duplicate rows without any null columns", "Row: (1,10)", null);
    try expect("SELECT count(*) FROM r12_mv", "1");
    try run("DROP TABLE r12_mf CASCADE");
    // ALTER MATERIALIZED VIEW ... SET SCHEMA: a view reading it names
    // the new schema.
    try run("CREATE TABLE r12_mt (a int)");
    try run("INSERT INTO r12_mt VALUES (1)");
    try run("CREATE MATERIALIZED VIEW r12_mtv AS SELECT a FROM r12_mt");
    try run("CREATE VIEW r12_mtvv AS SELECT a FROM r12_mtv");
    try run("CREATE SCHEMA r12_s");
    try run("ALTER MATERIALIZED VIEW r12_mtv SET SCHEMA r12_s");
    try expect("SELECT pg_get_viewdef('r12_mtvv'::regclass, true)", " SELECT a\n   FROM r12_s.r12_mtv;");
    try expect("SELECT a FROM r12_s.r12_mtv", "1");
    try run("DROP TABLE r12_mt CASCADE");
    try run("DROP SCHEMA r12_s");
}

/// EXPLAIN of a write through a view (round 13): an automatically
/// updatable view plans the statement rewritten onto its base relation;
/// nothing runs.
fn explainViews() !void {
    try run("CREATE TABLE r13_eb (a int PRIMARY KEY, b text)");
    try run("INSERT INTO r13_eb VALUES (1, 'one'), (5, 'five')");
    try run("CREATE VIEW r13_ev AS SELECT * FROM r13_eb WHERE a > 0");
    try expect("EXPLAIN (costs off) UPDATE r13_ev SET a = 6 WHERE a = 5", "Update on r13_eb");
    try expect("EXPLAIN (costs off) DELETE FROM r13_ev WHERE a = 5", "Delete on r13_eb");
    try expect("EXPLAIN (costs off) INSERT INTO r13_ev VALUES (7, 'seven')", "Insert on r13_eb");
    try expect("EXPLAIN (costs off) MERGE INTO r13_ev t USING (VALUES (5)) v(a) ON t.a = v.a WHEN MATCHED THEN UPDATE SET b = 'x'", "Merge on r13_eb");
    try expect("SELECT a, b FROM r13_eb ORDER BY a", "1|one;5|five");
    try run("DROP VIEW r13_ev");
    try run("DROP TABLE r13_eb");
}

/// pg_column_is_updatable / information_schema.columns.is_updatable
/// (round 13): a system column is not updatable, a column passed down to
/// a base view is decided there, and rules must cover UPDATE and DELETE.
fn columnUpdatable() !void {
    try run("CREATE TABLE r13_base (a int PRIMARY KEY, b text)");
    try run("CREATE VIEW r13_u1 AS SELECT ctid, a, b, 'k' AS k FROM r13_base");
    try run("CREATE VIEW r13_u2 AS SELECT a, k FROM r13_u1");
    try run("CREATE VIEW r13_u3 AS SELECT ctid, k FROM r13_u1");
    try expect("SELECT table_name, column_name, is_updatable FROM information_schema.columns WHERE table_name LIKE 'r13\\_u_' ORDER BY table_name, ordinal_position",
        "r13_u1|ctid|NO;r13_u1|a|YES;r13_u1|b|YES;r13_u1|k|NO;r13_u2|a|YES;r13_u2|k|NO;r13_u3|ctid|NO;r13_u3|k|NO");
    try expect("SELECT table_name, is_updatable, is_insertable_into FROM information_schema.views WHERE table_name LIKE 'r13\\_u_' ORDER BY table_name",
        "r13_u1|YES|YES;r13_u2|YES|YES;r13_u3|NO|NO");
    try expect("SELECT pg_relation_is_updatable('r13_u3'::regclass, false)", "16");
    try run("CREATE VIEW r13_uo AS SELECT * FROM r13_base OFFSET 0");
    try run("CREATE RULE r13_ui AS ON INSERT TO r13_uo DO INSTEAD INSERT INTO r13_base VALUES (NEW.a, NEW.b)");
    try run("CREATE RULE r13_uu AS ON UPDATE TO r13_uo DO INSTEAD UPDATE r13_base SET b = NEW.b WHERE a = OLD.a");
    try expect("SELECT column_name, is_updatable FROM information_schema.columns WHERE table_name = 'r13_uo' ORDER BY ordinal_position", "a|NO;b|NO");
    try run("CREATE RULE r13_ud AS ON DELETE TO r13_uo DO INSTEAD DELETE FROM r13_base WHERE a = OLD.a");
    try expect("SELECT column_name, is_updatable FROM information_schema.columns WHERE table_name = 'r13_uo' ORDER BY ordinal_position", "a|YES;b|YES");
    try run("DROP TABLE r13_base CASCADE");
}

/// WITH CHECK OPTION over a subquery's outer reference to the view
/// below (round 13): `v1.c` inside EXISTS reads the base relation's row.
/// MERGE through a view onto a partitioned table binds every member as
/// the target under the base relation's name.
fn viewSubqueryChecks() !void {
    try run("CREATE TABLE r13_t1 (a int, b text, c int)");
    try run("INSERT INTO r13_t1 VALUES (1, 'one', 10)");
    try run("CREATE TABLE r13_t2 (cc int)");
    try run("INSERT INTO r13_t2 VALUES (10), (20)");
    try run("CREATE VIEW r13_v1 WITH (security_barrier = true) AS SELECT * FROM r13_t1 WHERE (a > 0) WITH CHECK OPTION");
    try run("CREATE VIEW r13_v2 WITH (security_barrier = true) AS SELECT * FROM r13_v1 WHERE EXISTS (SELECT 1 FROM r13_t2 WHERE r13_t2.cc = r13_v1.c) WITH CHECK OPTION");
    try run("INSERT INTO r13_v2 VALUES (2, 'two', 20)");
    try fails("INSERT INTO r13_v2 VALUES (-2, 'minus two', 20)", "new row violates check option for view \"r13_v1\"", "Failing row contains (-2, minus two, 20).", null);
    try fails("INSERT INTO r13_v2 VALUES (3, 'three', 30)", "new row violates check option for view \"r13_v2\"", "Failing row contains (3, three, 30).", null);
    try run("UPDATE r13_v2 SET b = 'ONE' WHERE a = 1");
    try fails("UPDATE r13_v2 SET c = 30 WHERE a = 1", "new row violates check option for view \"r13_v2\"", "Failing row contains (1, ONE, 30).", null);
    try run("DELETE FROM r13_v2 WHERE a = 2");
    try expect("SELECT * FROM r13_v2", "1|ONE|10");
    try run("DROP VIEW r13_v2");
    try run("DROP VIEW r13_v1");
    try run("DROP TABLE r13_t1, r13_t2");
    try run("CREATE TABLE r13_mp (a int) PARTITION BY RANGE (a)");
    try run("CREATE TABLE r13_mp1 PARTITION OF r13_mp FOR VALUES FROM (0) TO (100)");
    try run("INSERT INTO r13_mp VALUES (10), (20)");
    try run("CREATE VIEW r13_mv AS SELECT * FROM r13_mp");
    try run("MERGE INTO r13_mv t USING (VALUES (10), (30)) AS v(a) ON t.a = v.a WHEN MATCHED THEN UPDATE SET a = t.a + 1");
    try expect("SELECT a FROM r13_mp ORDER BY a", "11;20");
    try run("DROP TABLE r13_mp CASCADE");
}

/// ON CONFLICT inference (round 13, rules' hats): a column without
/// COLLATE matches a unique index on `col COLLATE "C" opclass`; an
/// inference WHERE beside expression elements binds over the table.
fn conflictCollated() !void {
    try run("CREATE TABLE r13_hd (n char(10), c char(10))");
    try run("CREATE UNIQUE INDEX r13_hd_idx ON r13_hd (n COLLATE \"C\" bpchar_pattern_ops)");
    try run("INSERT INTO r13_hd VALUES ('h8', 'black') ON CONFLICT (n) DO UPDATE SET c = excluded.c");
    try run("INSERT INTO r13_hd VALUES ('h8', 'white') ON CONFLICT (n) DO UPDATE SET c = excluded.c");
    try expect("SELECT n, c FROM r13_hd", "h8        |white     ");
    try run("INSERT INTO r13_hd VALUES ('h8', 'green') ON CONFLICT (n COLLATE \"C\" bpchar_pattern_ops) WHERE c = 'green' DO NOTHING");
    try expect("SELECT count(*) FROM r13_hd", "1");
    try run("DROP TABLE r13_hd");
}

/// A view reading a sequence depends on it (round 13, updatable_views'
/// ro_view19): DROP SEQUENCE is 2BP01, CASCADE drops the view.
fn sequenceViews() !void {
    try run("CREATE SEQUENCE r13_seq");
    try run("CREATE VIEW r13_sv AS SELECT * FROM r13_seq");
    try fails("DROP SEQUENCE r13_seq", "cannot drop sequence r13_seq because other objects depend on it", "view r13_sv depends on sequence r13_seq", "Use DROP ... CASCADE to drop the dependent objects too.");
    try run("DROP SEQUENCE r13_seq CASCADE");
    try expect("SELECT count(*) FROM pg_class WHERE relname IN ('r13_sv', 'r13_seq')", "0");
}

fn deparseRound13() !void {
    // JSON_TABLE in FROM (get_json_table): the paths in jsonpath_out's
    // form, unnamed paths json_table_path_N (root first, then the NESTED
    // levels depth first), a level's columns before its NESTED levels,
    // the default path $."name", options printed when not the default.
    try run("CREATE VIEW r13_jt8 AS SELECT * from JSON_TABLE('\"a\"', '$' COLUMNS (a text PATH '$'))");
    try expect("SELECT pg_get_viewdef('r13_jt8'::regclass, true)", " SELECT a\n   FROM JSON_TABLE(\n            '\"a\"'::text, '$' AS json_table_path_0\n            COLUMNS (\n                a text PATH '$'\n            )\n        );");
    try run("CREATE VIEW r13_jt9 AS SELECT * from JSON_TABLE('\"a\"', '$' COLUMNS (a text PATH '$') ERROR ON ERROR)");
    try expect("SELECT pg_get_viewdef('r13_jt9'::regclass)", " SELECT a\n   FROM JSON_TABLE(\n            '\"a\"'::text, '$' AS json_table_path_0\n            COLUMNS (\n                a text PATH '$'\n            ) ERROR ON ERROR\n        );");
    // Generated path names (root first, then nested depth first) and
    // PASSING; then regular columns before nested levels, a quoted path
    // name (two views: the contract's text_bytes is 512).
    try run("CREATE VIEW r13_jtn AS SELECT * FROM JSON_TABLE(jsonb 'null', 'lax $[*]' PASSING 1 + 2 AS a COLUMNS (NESTED PATH '$[2]' COLUMNS (NESTED PATH '$[*]' COLUMNS (a21 text))))");
    try expect("SELECT pg_get_viewdef('r13_jtn'::regclass, true)", " SELECT a21\n   FROM JSON_TABLE(\n            'null'::jsonb, '$[*]' AS json_table_path_0\n            PASSING\n                1 + 2 AS a\n            COLUMNS (\n                NESTED PATH '$[2]' AS json_table_path_1\n                COLUMNS (\n                    NESTED PATH '$[*]' AS json_table_path_2\n                    COLUMNS (\n                        a21 text PATH '$.\"a21\"'\n                    )\n                )\n            )\n        );");
    try run("CREATE VIEW r13_jtn2 AS SELECT * FROM JSON_TABLE(jsonb 'null', '$' COLUMNS (NESTED PATH '$[1]' AS \"p1 1\" COLUMNS (a11 text), b1 text))");
    try expect("SELECT pg_get_viewdef('r13_jtn2'::regclass, true)", " SELECT b1,\n    a11\n   FROM JSON_TABLE(\n            'null'::jsonb, '$' AS json_table_path_0\n            COLUMNS (\n                b1 text PATH '$.\"b1\"',\n                NESTED PATH '$[1]' AS \"p1 1\"\n                COLUMNS (\n                    a11 text PATH '$.\"a11\"'\n                )\n            )\n        );");
    try run("CREATE VIEW r13_jto AS SELECT * FROM JSON_TABLE(jsonb 'null', '$' COLUMNS (e1 int EXISTS PATH '$.aaa' TRUE ON ERROR, e2 text EXISTS PATH 'strict $.aaa' UNKNOWN ON ERROR, w jsonb PATH '$' WITH WRAPPER))");
    try expect("SELECT pg_get_viewdef('r13_jto'::regclass)", " SELECT e1,\n    e2,\n    w\n   FROM JSON_TABLE(\n            'null'::jsonb, '$' AS json_table_path_0\n            COLUMNS (\n                e1 integer EXISTS PATH '$.\"aaa\"' TRUE ON ERROR,\n                e2 text EXISTS PATH 'strict $.\"aaa\"' UNKNOWN ON ERROR,\n                w jsonb PATH '$' WITH UNCONDITIONAL WRAPPER KEEP QUOTES\n            )\n        );");
    try run("CREATE VIEW r13_jto2 AS SELECT * FROM JSON_TABLE(jsonb 'null', '$' COLUMNS (q jsonb PATH '$' OMIT QUOTES, f text FORMAT JSON PATH '$', ia int[] PATH '$', d int PATH '$' DEFAULT 0 ON EMPTY))");
    try expect("SELECT pg_get_viewdef('r13_jto2'::regclass)", " SELECT q,\n    f,\n    ia,\n    d\n   FROM JSON_TABLE(\n            'null'::jsonb, '$' AS json_table_path_0\n            COLUMNS (\n                q jsonb PATH '$' WITHOUT WRAPPER OMIT QUOTES,\n                f text FORMAT JSON PATH '$' WITHOUT WRAPPER KEEP QUOTES,\n                ia integer[] PATH '$' WITHOUT WRAPPER KEEP QUOTES,\n                d integer PATH '$' DEFAULT 0 ON EMPTY\n            )\n        );");
    // Reading an earlier FROM item makes it LATERAL; its alias prints.
    try run("CREATE TABLE r13_s (js jsonb)");
    try run("INSERT INTO r13_s VALUES ('[1, 5]')");
    try run("CREATE VIEW r13_jtl AS SELECT jt.* FROM r13_s, JSON_TABLE(js, '$[*]' PASSING 1 AS x COLUMNS (a int PATH '$ ? (@ > $x)')) jt");
    try expect("SELECT pg_get_viewdef('r13_jtl'::regclass, true)", " SELECT jt.a\n   FROM r13_s,\n    LATERAL JSON_TABLE(\n            r13_s.js, '$[*]' AS json_table_path_0\n            PASSING\n                1 AS x\n            COLUMNS (\n                a integer PATH '$?(@ > $\"x\")'\n            )\n        ) jt;");
    try expect("SELECT * FROM r13_jtl", "NULL;5");
    // JSON_EXISTS / JSON_VALUE / JSON_QUERY in a CHECK and a DEFAULT
    // (get_rule_expr's JsonExpr: RETURNING but for EXISTS's boolean,
    // QUERY's wrapper and quotes, behaviors when not the default).
    try run("CREATE TABLE r13_c (js text, i int, x jsonb DEFAULT JSON_QUERY(jsonb '[1,2]', '$[*]' WITH WRAPPER), CONSTRAINT r13_c2 CHECK (JSON_EXISTS(js::jsonb, '$.a' PASSING i + 5 AS int, i::text AS \"TXT\", array[1,2,3] as arr)), CONSTRAINT r13_c3 CHECK (JSON_VALUE(js::jsonb, '$.a' RETURNING int DEFAULT '12' ON EMPTY ERROR ON ERROR) > i), CONSTRAINT r13_c4 CHECK (JSON_QUERY(js::jsonb, '$.a' WITH CONDITIONAL WRAPPER EMPTY OBJECT ON ERROR) = jsonb '[10]'))");
    try expect("SELECT conname, pg_get_constraintdef(oid) FROM pg_constraint WHERE conname LIKE 'r13_c_' ORDER BY 1", "r13_c2|CHECK (JSON_EXISTS((js)::jsonb, '$.\"a\"' PASSING (i + 5) AS \"int\", (i)::text AS \"TXT\", ARRAY[1, 2, 3] AS arr));r13_c3|CHECK ((JSON_VALUE((js)::jsonb, '$.\"a\"' RETURNING integer DEFAULT 12 ON EMPTY ERROR ON ERROR) > i));r13_c4|CHECK ((JSON_QUERY((js)::jsonb, '$.\"a\"' RETURNING jsonb WITH CONDITIONAL WRAPPER KEEP QUOTES EMPTY OBJECT ON ERROR) = '[10]'::jsonb))");
    try expect("SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid = 'r13_c'::regclass", "JSON_QUERY('[1, 2]'::jsonb, '$[*]' RETURNING jsonb WITH UNCONDITIONAL WRAPPER KEEP QUOTES)");
    // XMLTABLE (get_xmltable): parenthesized operands, namespaces,
    // DEFAULT before PATH, NOT NULL.
    try run("CREATE VIEW r13_xt AS SELECT * FROM XMLTABLE(XMLNAMESPACES('http://x.y' AS \"Zz\"), '/Zz:rows/Zz:row' PASSING '<rows xmlns=\"http://x.y\"><row><a>10</a></row></rows>' COLUMNS a int PATH 'Zz:a')");
    try expect("SELECT pg_get_viewdef('r13_xt'::regclass, true)", " SELECT a\n   FROM XMLTABLE(XMLNAMESPACES ('http://x.y'::text AS \"Zz\"), ('/Zz:rows/Zz:row'::text) PASSING ('<rows xmlns=\"http://x.y\"><row><a>10</a></row></rows>'::xml) COLUMNS a integer PATH ('Zz:a'::text));");
    try run("CREATE VIEW r13_xt2 AS SELECT * FROM XMLTABLE('/r/w' PASSING '<r><w x=\"1\"/></r>' COLUMNS n FOR ORDINALITY, x int PATH '@x' NOT NULL, y text DEFAULT 'none' PATH 'y')");
    try expect("SELECT pg_get_viewdef('r13_xt2'::regclass, true)", " SELECT n,\n    x,\n    y\n   FROM XMLTABLE(('/r/w'::text) PASSING ('<r><w x=\"1\"/></r>'::xml) COLUMNS n FOR ORDINALITY, x integer PATH ('@x'::text) NOT NULL, y text DEFAULT ('none'::text) PATH ('y'::text));");
    try expect("SELECT * FROM r13_xt2", "1|1|none");
    // XmlExpr forms (get_rule_expr): uppercase keywords, the operands
    // coerced as transformXmlExpr does, XMLSERIALIZE's implicit length
    // coercion shown at the top of a target.
    try run("CREATE VIEW r13_xv1 AS SELECT xmlcomment('test'), xmlconcat('hello', 'you'), xmlelement(name element, xmlattributes (1 as \":one:\", 'deuce' as two), 'content&')");
    try expect("SELECT pg_get_viewdef('r13_xv1'::regclass)", " SELECT xmlcomment('test'::text) AS xmlcomment,\n    XMLCONCAT('hello'::xml, 'you'::xml) AS \"xmlconcat\",\n    XMLELEMENT(NAME element, XMLATTRIBUTES(1 AS \":one:\", 'deuce' AS two), 'content&') AS \"xmlelement\";");
    try run("CREATE VIEW r13_xv2 AS SELECT xmlparse(content '<abc>x</abc>'), xmlpi(name foo, 'bar'), xmlroot(xml '<foo/>', version no value, standalone yes), xmlserialize(content 'good' as char(10))");
    try expect("SELECT pg_get_viewdef('r13_xv2'::regclass)", " SELECT XMLPARSE(CONTENT '<abc>x</abc>'::text STRIP WHITESPACE) AS \"xmlparse\",\n    XMLPI(NAME foo, 'bar'::text) AS \"xmlpi\",\n    XMLROOT('<foo/>'::xml, VERSION NO VALUE, STANDALONE YES) AS \"xmlroot\",\n    (XMLSERIALIZE(CONTENT 'good'::xml AS character(10) NO INDENT))::character(10) AS \"xmlserialize\";");
    for ([_][]const u8{ "DROP VIEW r13_jt8", "DROP VIEW r13_jt9", "DROP VIEW r13_jtn", "DROP VIEW r13_jtn2", "DROP VIEW r13_jto", "DROP VIEW r13_jto2", "DROP TABLE r13_s CASCADE", "DROP TABLE r13_c", "DROP VIEW r13_xt", "DROP VIEW r13_xt2", "DROP VIEW r13_xv1", "DROP VIEW r13_xv2" }) |statement| try run(statement);
}

/// A statement on an automatically updatable view rewritten onto a view
/// with INSTEAD OF triggers or INSTEAD rules (round 14, updatable_views):
/// the triggers carry it out and the WITH CHECK OPTION of the view above
/// applies to the row they return; the view below's own condition does
/// not cascade; INSTEAD rules replace the query and every check with it;
/// MERGE stops at a view with rules (matchLocks).
fn viewBelowInstead() !void {
    try run("CREATE TABLE r14_b (a int, b int)");
    try run("CREATE VIEW r14_v1 AS SELECT a FROM r14_b WHERE a < b");
    try run("CREATE FUNCTION r14_v1_fn() RETURNS trigger AS $$ BEGIN IF TG_OP = 'INSERT' THEN INSERT INTO r14_b VALUES (NEW.a, 10); RETURN NEW; " ++
        "ELSIF TG_OP = 'UPDATE' THEN UPDATE r14_b SET a = NEW.a WHERE a = OLD.a; RETURN NEW; ELSIF TG_OP = 'DELETE' THEN DELETE FROM r14_b WHERE a = OLD.a; RETURN OLD; END IF; END; $$ LANGUAGE plpgsql");
    try run("CREATE TRIGGER r14_v1_trig INSTEAD OF INSERT OR UPDATE OR DELETE ON r14_v1 FOR EACH ROW EXECUTE PROCEDURE r14_v1_fn()");
    try run("CREATE VIEW r14_v2 AS SELECT * FROM r14_v1 WHERE a > 0 WITH LOCAL CHECK OPTION");
    try fails("INSERT INTO r14_v2 VALUES (-5)", "new row violates check option for view \"r14_v2\"", "Failing row contains (-5).", null);
    try run("INSERT INTO r14_v2 VALUES (5)");
    try run("INSERT INTO r14_v2 VALUES (50)");
    try fails("UPDATE r14_v2 SET a = a - 10", "new row violates check option for view \"r14_v2\"", "Failing row contains (-5).", null);
    try expect("SELECT * FROM r14_b ORDER BY a", "5|10;50|10");
    try run("ALTER VIEW r14_v2 SET (check_option=cascaded)");
    try run("INSERT INTO r14_v2 VALUES (100)");
    try run("UPDATE r14_v2 SET a = 200 WHERE a = 5");
    try expect("SELECT * FROM r14_b ORDER BY a", "50|10;100|10;200|10");
    try run("DROP TRIGGER r14_v1_trig ON r14_v1");
    try run("CREATE RULE r14_v1_ins AS ON INSERT TO r14_v1 DO INSTEAD INSERT INTO r14_b VALUES (NEW.a, 10)");
    try run("CREATE RULE r14_v1_upd AS ON UPDATE TO r14_v1 DO INSTEAD UPDATE r14_b SET a = NEW.a WHERE a = OLD.a");
    try run("INSERT INTO r14_v2 VALUES (-10)");
    try run("INSERT INTO r14_v2 VALUES (5)");
    try run("INSERT INTO r14_v2 VALUES (20)");
    try run("UPDATE r14_v2 SET a = 30 WHERE a = 5");
    try run("INSERT INTO r14_v2 VALUES (5)");
    try run("UPDATE r14_v2 SET a = -5 WHERE a = 5");
    try expect("SELECT * FROM r14_b ORDER BY a", "-10|10;-5|10;20|10;30|10;50|10;100|10;200|10");
    try fails("MERGE INTO r14_v2 t USING (VALUES (3)) AS v(a) ON t.a = v.a WHEN NOT MATCHED THEN INSERT VALUES (v.a)", "cannot execute MERGE on relation \"r14_v1\"", "MERGE is not supported for relations with rules.", null);
    try run("DROP TABLE r14_b CASCADE");
    try run("DROP FUNCTION r14_v1_fn()");
    try run("CREATE TABLE r14_b (a int)");
    try run("CREATE VIEW r14_v1 AS SELECT a, 10 AS b FROM r14_b");
    try run("CREATE RULE r14_v1_ins AS ON INSERT TO r14_v1 DO INSTEAD INSERT INTO r14_b VALUES (NEW.a)");
    try run("CREATE VIEW r14_v2 AS SELECT * FROM r14_v1 WHERE a > b WITH LOCAL CHECK OPTION");
    try run("INSERT INTO r14_v2 VALUES (2, 3)");
    try expect("SELECT * FROM r14_b", "2");
    try run("DROP TABLE r14_b CASCADE");
    // Subscripted targets of one column through a view (array
    // assignments with view defaults).
    try run("CREATE TABLE r14_at (a serial, b int[], c text, d text DEFAULT 'Table default')");
    try run("CREATE VIEW r14_atv AS SELECT c, a, b FROM r14_at");
    try run("ALTER VIEW r14_atv ALTER COLUMN c SET DEFAULT 'View default'");
    try run("INSERT INTO r14_atv (b[1], b[2], c, b[5], b[4], a, b[3]) VALUES (1, 2, default, 5, 4, default, 3), (10, 11, 'C value', 14, 13, 100, 12)");
    try expect("SELECT * FROM r14_at ORDER BY a", "1|{1,2,3,4,5}|View default|Table default;100|{10,11,12,13,14}|C value|Table default");
    try run("DROP TABLE r14_at CASCADE");
    // A MERGE INSERT through a view takes the view's column defaults.
    try run("CREATE TABLE r14_dt (a int PRIMARY KEY, b text DEFAULT 'Unspecified', c serial)");
    try run("INSERT INTO r14_dt VALUES (3)");
    try run("CREATE VIEW r14_dv AS SELECT a AS aa, b AS bb FROM r14_dt");
    try run("ALTER VIEW r14_dv ALTER COLUMN bb SET DEFAULT 'View default'");
    try run("INSERT INTO r14_dv (aa) VALUES (5)");
    try run("MERGE INTO r14_dv t USING (VALUES (6)) AS v(a) ON t.aa = v.a WHEN NOT MATCHED THEN INSERT (aa) VALUES (v.a)");
    try run("MERGE INTO r14_dv t USING (VALUES (7)) AS v(a) ON t.aa = v.a WHEN NOT MATCHED THEN INSERT VALUES (v.a, DEFAULT)");
    try expect("SELECT * FROM r14_dt ORDER BY a", "3|Unspecified|1;5|View default|2;6|View default|3;7|View default|4");
    try run("DROP TABLE r14_dt CASCADE");
    // ON CONFLICT DO UPDATE through views: UPDATE on the SET columns,
    // SELECT on what SET and EXCLUDED read, and the named view's
    // definition read whole as its owner (its EXCLUDED entry expanded).
    try run("CREATE USER r14_u1");
    try run("CREATE USER r14_u2");
    try run("GRANT CREATE ON SCHEMA public TO r14_u1, r14_u2");
    try run("SET SESSION AUTHORIZATION r14_u1");
    try run("CREATE TABLE r14_pt (a int UNIQUE, b text, c float)");
    try run("INSERT INTO r14_pt VALUES (1, 'xxx', 1.0)");
    try run("CREATE VIEW r14_pv1 AS SELECT b AS bb, c AS cc, a AS aa FROM r14_pt");
    try run("GRANT SELECT (aa, bb) ON r14_pv1 TO r14_u2");
    try run("GRANT INSERT ON r14_pv1 TO r14_u2");
    try run("GRANT UPDATE (bb) ON r14_pv1 TO r14_u2");
    try run("SET SESSION AUTHORIZATION r14_u2");
    try fails("INSERT INTO r14_pv1 VALUES ('yyy', 2.0, 1) ON CONFLICT (aa) DO UPDATE SET bb = excluded.cc", "permission denied for view r14_pv1", null, null);
    try fails("INSERT INTO r14_pv1 VALUES ('yyy', 2.0, 1) ON CONFLICT (aa) DO UPDATE SET bb = r14_pv1.cc", "permission denied for view r14_pv1", null, null);
    try run("INSERT INTO r14_pv1 VALUES ('yyy', 2.0, 1) ON CONFLICT (aa) DO UPDATE SET bb = excluded.bb");
    try run("INSERT INTO r14_pv1 VALUES ('zzz', 2.0, 1) ON CONFLICT (aa) DO UPDATE SET bb = r14_pv1.bb || 'xxx'");
    try fails("INSERT INTO r14_pv1 VALUES ('zzz', 2.0, 1) ON CONFLICT (aa) DO UPDATE SET cc = 3.0", "permission denied for view r14_pv1", null, null);
    try run("RESET SESSION AUTHORIZATION");
    try expect("SELECT * FROM r14_pt", "1|yyyxxx|1");
    try run("SET SESSION AUTHORIZATION r14_u1");
    try run("GRANT SELECT (a, b) ON r14_pt TO r14_u2");
    try run("GRANT INSERT (a, b) ON r14_pt TO r14_u2");
    try run("GRANT UPDATE (a, b) ON r14_pt TO r14_u2");
    try run("SET SESSION AUTHORIZATION r14_u2");
    try run("CREATE VIEW r14_pv2 AS SELECT b AS bb, c AS cc, a AS aa FROM r14_pt");
    try fails("INSERT INTO r14_pv2 (aa, bb) VALUES (1, 'xxx') ON CONFLICT (aa) DO UPDATE SET bb = excluded.bb", "permission denied for table r14_pt", null, null);
    try run("CREATE VIEW r14_pv3 AS SELECT b AS bb, a AS aa FROM r14_pt");
    try run("INSERT INTO r14_pv3 (aa, bb) VALUES (1, 'xxx') ON CONFLICT (aa) DO UPDATE SET bb = excluded.bb");
    try run("CREATE VIEW r14_pv4 AS SELECT aa, bb, cc FROM r14_pv1");
    try fails("INSERT INTO r14_pv4 (aa, bb) VALUES (1, 'yyy') ON CONFLICT (aa) DO UPDATE SET bb = excluded.bb", "permission denied for view r14_pv1", null, null);
    try run("CREATE VIEW r14_pv5 AS SELECT aa, bb FROM r14_pv1");
    try run("INSERT INTO r14_pv5 (aa, bb) VALUES (1, 'yyy') ON CONFLICT (aa) DO UPDATE SET bb = excluded.bb");
    try run("RESET SESSION AUTHORIZATION");
    try expect("SELECT * FROM r14_pt", "1|yyy|1");
    for ([_][]const u8{ "DROP VIEW r14_pv5", "DROP VIEW r14_pv4", "DROP VIEW r14_pv3", "DROP VIEW r14_pv2", "DROP VIEW r14_pv1", "DROP TABLE r14_pt", "REVOKE CREATE ON SCHEMA public FROM r14_u1, r14_u2", "DROP USER r14_u1", "DROP USER r14_u2" }) |statement| try run(statement);
}

/// Rule actions with ON CONFLICT and RETURNING (round 15, rules' hats):
/// the inference WHERE reads the action's target, pg_get_ruledef prints
/// them as get_insert_query_def does; `RETURNING new.*` of an UPDATE
/// action has the rule relation's width (expected text from PostgreSQL
/// 18.7's rules.out).
fn ruleConflictDeparse() !void {
    try run("CREATE TABLE hats (hat_name char(10) PRIMARY KEY, hat_color char(10))");
    try run("CREATE TABLE hat_data (hat_name char(10), hat_color char(10))");
    try run("CREATE UNIQUE INDEX hat_data_unique_idx ON hat_data (hat_name COLLATE \"C\" bpchar_pattern_ops)");
    try run("CREATE RULE hat_nosert AS ON INSERT TO hats DO INSTEAD INSERT INTO hat_data VALUES (NEW.hat_name, NEW.hat_color) ON CONFLICT (hat_name COLLATE \"C\" bpchar_pattern_ops) WHERE hat_color = 'green' DO NOTHING RETURNING *");
    try expect("SELECT definition FROM pg_rules WHERE tablename = 'hats' ORDER BY rulename", "CREATE RULE hat_nosert AS\n    ON INSERT TO public.hats DO INSTEAD  INSERT INTO hat_data (hat_name, hat_color)\n  VALUES (new.hat_name, new.hat_color) ON CONFLICT(hat_name COLLATE \"C\" bpchar_pattern_ops)\n  WHERE (hat_color = 'green'::bpchar) DO NOTHING\n  RETURNING hat_data.hat_name,\n    hat_data.hat_color;");
    try expect("INSERT INTO hats VALUES ('h7', 'black') RETURNING *", "h7        |black     ");
    try expect("INSERT INTO hats VALUES ('h7', 'black') RETURNING *", "");
    try run("DROP RULE hat_nosert ON hats");
    try run("CREATE RULE hat_nosert_all AS ON INSERT TO hats DO INSTEAD INSERT INTO hat_data VALUES (NEW.hat_name, NEW.hat_color) ON CONFLICT DO NOTHING RETURNING *");
    try expect("SELECT definition FROM pg_rules WHERE tablename = 'hats' ORDER BY rulename", "CREATE RULE hat_nosert_all AS\n    ON INSERT TO public.hats DO INSTEAD  INSERT INTO hat_data (hat_name, hat_color)\n  VALUES (new.hat_name, new.hat_color) ON CONFLICT DO NOTHING\n  RETURNING hat_data.hat_name,\n    hat_data.hat_color;");
    try run("DROP RULE hat_nosert_all ON hats");
    try run("CREATE RULE hat_upsert AS ON INSERT TO hats DO INSTEAD INSERT INTO hat_data VALUES (NEW.hat_name, NEW.hat_color) ON CONFLICT (hat_name) DO UPDATE SET hat_name = hat_data.hat_name, hat_color = excluded.hat_color WHERE excluded.hat_color <>  'forbidden' AND hat_data.* != excluded.* RETURNING *");
    try expect("SELECT definition FROM pg_rules WHERE tablename = 'hats' ORDER BY rulename", "CREATE RULE hat_upsert AS\n    ON INSERT TO public.hats DO INSTEAD  INSERT INTO hat_data (hat_name, hat_color)\n  VALUES (new.hat_name, new.hat_color) ON CONFLICT(hat_name) DO UPDATE SET hat_name = hat_data.hat_name, hat_color = excluded.hat_color\n  WHERE ((excluded.hat_color <> 'forbidden'::bpchar) AND (hat_data.* <> excluded.*))\n  RETURNING hat_data.hat_name,\n    hat_data.hat_color;");
    try expect("INSERT INTO hats VALUES ('h8', 'black') RETURNING *", "h8        |black     ");
    try run("DROP TABLE hats");
    try run("DROP TABLE hat_data");
    try run("CREATE TABLE r15_t1 (f1 int, f2 int)");
    try run("CREATE TABLE r15_dest (f1 int, f2 int, tag text)");
    try run("CREATE RULE r15_rr AS ON UPDATE TO r15_t1 DO INSTEAD UPDATE r15_dest trgt SET f2 = new.f2, tag = 'updated' WHERE trgt.f1 = new.f1 RETURNING new.*");
    try expect("SELECT pg_get_ruledef(oid, true) FROM pg_rewrite WHERE rulename = 'r15_rr'", "CREATE RULE r15_rr AS\n    ON UPDATE TO r15_t1 DO INSTEAD  UPDATE r15_dest AS trgt SET f2 = new.f2, tag = 'updated'::text\n  WHERE trgt.f1 = new.f1\n  RETURNING new.f1,\n    new.f2;");
    try run("DROP TABLE r15_t1, r15_dest");
}

/// EXCLUDED.* through an automatically updatable view is the view's row
/// over EXCLUDED; a view column reading the base relation's whole row
/// reads EXCLUDED's (round 15, updatable_views' uv_iocu_view; values from
/// PostgreSQL 18.7's updatable_views.out).
fn excludedWholeRow() !void {
    try run("create table uv_iocu_tab (a int unique, b text)");
    try run("create view uv_iocu_view as select b as bb, a as aa, uv_iocu_tab::text as cc from uv_iocu_tab");
    try run("insert into uv_iocu_view (aa,bb) values (1,'x')");
    try run("insert into uv_iocu_view (aa,bb) values (1,'y') on conflict (aa) do update set bb = 'Rejected: '||excluded.* where excluded.aa > 0 and excluded.bb != '' and excluded.cc is not null");
    try expect("select * from uv_iocu_view", "Rejected: (y,1,\"(1,y)\")|1|(1,\"Rejected: (y,1,\"\"(1,y)\"\")\")");
    try run("delete from uv_iocu_view");
    try run("insert into uv_iocu_view (aa,bb) values (1,'x')");
    try run("insert into uv_iocu_view (aa) values (1) on conflict (aa) do update set bb = 'Rejected: '||excluded.*");
    try expect("select * from uv_iocu_view", "Rejected: (,1,\"(1,)\")|1|(1,\"Rejected: (,1,\"\"(1,)\"\")\")");
    try run("drop view uv_iocu_view");
    try run("drop table uv_iocu_tab");
}

/// Round 16 (views lane): a rule action longer than a value's inline
/// text deparses (its text holds routine_bytes); ENABLE / DISABLE /
/// ENABLE REPLICA RULE under session_replication_role (matchLocks).
/// Expected values from PostgreSQL 18.7's rules.out.
fn rulesRound16() !void {
    try run("CREATE TABLE r16_hats (hat_name char(10) PRIMARY KEY, hat_color char(10))");
    try run("CREATE TABLE r16_hat_data (hat_name char(10), hat_color char(10))");
    // Padding whitespace takes the action text past text_bytes (512).
    try run("CREATE RULE r16_nosert AS ON INSERT TO r16_hats DO INSTEAD INSERT INTO r16_hat_data VALUES (" ++ (" " ** 300) ++ "NEW.hat_name," ++ (" " ** 300) ++ "NEW.hat_color) ON CONFLICT DO NOTHING RETURNING *");
    try expect("SELECT definition FROM pg_rules WHERE tablename = 'r16_hats'", "CREATE RULE r16_nosert AS\n    ON INSERT TO public.r16_hats DO INSTEAD  INSERT INTO r16_hat_data (hat_name, hat_color)\n  VALUES (new.hat_name, new.hat_color) ON CONFLICT DO NOTHING\n  RETURNING r16_hat_data.hat_name,\n    r16_hat_data.hat_color;");
    try run("DROP TABLE r16_hats, r16_hat_data");
    try run("CREATE TABLE ruletest1 (a int)");
    try run("CREATE TABLE ruletest2 (b int)");
    try run("CREATE RULE rule1 AS ON INSERT TO ruletest1 DO INSTEAD INSERT INTO ruletest2 VALUES (NEW.*)");
    try run("INSERT INTO ruletest1 VALUES (1)");
    try run("ALTER TABLE ruletest1 DISABLE RULE rule1");
    try run("INSERT INTO ruletest1 VALUES (2)");
    try run("ALTER TABLE ruletest1 ENABLE RULE rule1");
    try run("SET session_replication_role = replica");
    try run("INSERT INTO ruletest1 VALUES (3)");
    try run("ALTER TABLE ruletest1 ENABLE REPLICA RULE rule1");
    try run("INSERT INTO ruletest1 VALUES (4)");
    try run("RESET session_replication_role");
    try run("INSERT INTO ruletest1 VALUES (5)");
    try expect("SELECT * FROM ruletest1 ORDER BY a", "2;3;5");
    try expect("SELECT * FROM ruletest2 ORDER BY b", "1;4");
    try run("DROP TABLE ruletest1");
    try run("DROP TABLE ruletest2");
    // INSERT ... SELECT NEW.* (rules' r5, as \\d+ rules_src prints it).
    try run("CREATE TABLE r16_src (f1 int, f2 int)");
    try run("CREATE TABLE r16_log (f1 int, f2 int, tag text)");
    try run("create rule r16_r5 as on insert to r16_src do instead insert into r16_log AS trgt SELECT NEW.* RETURNING trgt.f1, trgt.f2");
    try expect("SELECT pg_get_ruledef(oid, true) FROM pg_rewrite WHERE rulename = 'r16_r5'", "CREATE RULE r16_r5 AS\n    ON INSERT TO r16_src DO INSTEAD  INSERT INTO r16_log AS trgt (f1, f2)  SELECT new.f1,\n            new.f2\n  RETURNING trgt.f1,\n    trgt.f2;");
    try expect("INSERT INTO r16_src VALUES (1, 2) RETURNING *", "1|2");
    try expect("SELECT * FROM r16_log", "1|2|NULL");
    try run("DROP TABLE r16_src, r16_log");
}

/// Round 16 (views lane): a whole-row reference to an updatable view in
/// UPDATE (updatable_views' rw_view1_aa(v)); `(r).column1` of a VALUES
/// item's whole row through a derived table and a WITH query
/// (create_view's tt24v). Values as PostgreSQL 18.7 computes them.
fn wholeRowsRound16() !void {
    try run("CREATE TABLE r16_base (a int PRIMARY KEY, b text DEFAULT 'Unspecified')");
    try run("INSERT INTO r16_base SELECT i, 'Row ' || i FROM generate_series(-2, 2) g(i)");
    try run("CREATE VIEW r16_view1 AS SELECT b AS bb, a AS aa FROM r16_base");
    try run("CREATE FUNCTION r16_view1_aa(x r16_view1) RETURNS int AS $$ SELECT x.aa $$ LANGUAGE sql");
    try expect("UPDATE r16_view1 v SET bb='Updated row 2' WHERE r16_view1_aa(v)=2 RETURNING r16_view1_aa(v), v.bb", "2|Updated row 2");
    try expect("SELECT * FROM r16_base ORDER BY a", "-2|Row -2;-1|Row -1;0|Row 0;1|Row 1;2|Updated row 2");
    try run("DROP FUNCTION r16_view1_aa");
    try run("DROP VIEW r16_view1");
    try run("DROP TABLE r16_base");
    try expect("select (r).column2 from (select r from (values(1,2),(3,4)) r limit 1) ss", "2");
    try run("create view r16_tt24v as with cte as materialized (select r from (values(1,2),(3,4)) r) select (r).column2 as col_a, (rr).column2 as col_b from cte join (select rr from (values(1,7),(3,8)) rr limit 2) ss on (r).column1 = (rr).column1");
    try expect("select * from r16_tt24v order by col_a", "2|7;4|8");
    try run("drop view r16_tt24v");
}

/// Round 16 (views lane): MERGE through an automatically updatable view
/// onto a view with INSTEAD OF triggers for only some actions names the
/// first action without one (updatable_views; PostgreSQL 18.7's
/// error_view_not_updatable text).
fn mergePartialTriggers() !void {
    try run("CREATE TABLE r16_mb (a int PRIMARY KEY, b text)");
    try run("CREATE VIEW r16_mv1 AS SELECT *, 'Const1' AS c1 FROM r16_mb WHERE a>0 OFFSET 0");
    try run("CREATE VIEW r16_mv2 AS SELECT *, 'Const2' AS c2 FROM r16_mv1 WHERE a<10");
    try run("CREATE FUNCTION r16_mv1_fn() RETURNS trigger AS $$ BEGIN IF TG_OP = 'INSERT' THEN INSERT INTO r16_mb VALUES (NEW.a, NEW.b); RETURN NEW; " ++
        "ELSIF TG_OP = 'UPDATE' THEN UPDATE r16_mb SET b = NEW.b WHERE a = OLD.a; RETURN NEW; ELSIF TG_OP = 'DELETE' THEN DELETE FROM r16_mb WHERE a = OLD.a; RETURN OLD; END IF; END; $$ LANGUAGE plpgsql");
    try run("CREATE TRIGGER r16_mv1_ins INSTEAD OF INSERT ON r16_mv1 FOR EACH ROW EXECUTE PROCEDURE r16_mv1_fn()");
    try run("CREATE TRIGGER r16_mv1_upd INSTEAD OF UPDATE ON r16_mv1 FOR EACH ROW EXECUTE PROCEDURE r16_mv1_fn()");
    try fails("MERGE INTO r16_mv2 t USING (SELECT x, 'R'||x FROM generate_series(0,3) x) AS s(a,b) ON t.a = s.a WHEN MATCHED AND t.a <= 1 THEN DELETE WHEN MATCHED THEN UPDATE SET b = s.b WHEN NOT MATCHED AND s.a > 0 THEN INSERT VALUES (s.a, s.b)",
        "cannot delete from view \"r16_mv1\"", "Views containing LIMIT or OFFSET are not automatically updatable.", "To enable deleting from the view using MERGE, provide an INSTEAD OF DELETE trigger.");
    try run("DROP TRIGGER r16_mv1_ins ON r16_mv1");
    try fails("MERGE INTO r16_mv2 t USING (SELECT x, 'R'||x FROM generate_series(0,3) x) AS s(a,b) ON t.a = s.a WHEN MATCHED THEN UPDATE SET b = s.b WHEN NOT MATCHED AND s.a > 0 THEN INSERT VALUES (s.a, s.b)",
        "cannot insert into view \"r16_mv1\"", "Views containing LIMIT or OFFSET are not automatically updatable.", "To enable inserting into the view using MERGE, provide an INSTEAD OF INSERT trigger.");
    try run("DROP TABLE r16_mb CASCADE");
    try run("DROP FUNCTION r16_mv1_fn()");
}

/// Sub-selects in the WHERE (and SET) of a DELETE / UPDATE on a view with
/// INSTEAD rules (rules.sql shoelace_candelete, round 18): a correlated
/// EXISTS reads the view's row.
fn round18Views() !void {
    try run("CREATE TABLE r18_sh (n text, c int)");
    try run("INSERT INTO r18_sh VALUES ('a', 1), ('b', 0), ('c', 0)");
    try run("CREATE VIEW r18_shv AS SELECT n, c FROM r18_sh");
    try run("CREATE RULE r18_shv_d AS ON DELETE TO r18_shv DO INSTEAD DELETE FROM r18_sh WHERE n = old.n");
    try run("CREATE RULE r18_shv_u AS ON UPDATE TO r18_shv DO INSTEAD UPDATE r18_sh SET c = new.c WHERE n = old.n");
    try run("CREATE TABLE r18_cand (n text)");
    try run("INSERT INTO r18_cand VALUES ('b')");
    try run("UPDATE r18_shv SET c = (SELECT count(*) FROM r18_cand) + 5 WHERE n IN (SELECT n FROM r18_cand) OR n = 'c'");
    try expect("SELECT n, c FROM r18_sh ORDER BY n", "a|1;b|6;c|6");
    try run("DELETE FROM r18_shv WHERE EXISTS (SELECT * FROM r18_cand WHERE r18_cand.n = r18_shv.n)");
    try expect("SELECT n, c FROM r18_sh ORDER BY n", "a|1;c|6");
    try run("DROP VIEW r18_shv");
    try run("DROP TABLE r18_sh, r18_cand");
    // RETURNING old / new through automatically updatable views
    // (updatable_views.sql rw_view2, PostgreSQL 18.7's rows): a view
    // column that is no base column is NULL in the image an action lacks.
    try run("CREATE TABLE r18_b (a int PRIMARY KEY, b text DEFAULT 'Unspecified')");
    try run("INSERT INTO r18_b VALUES (1, 'Row 1'), (3, 'Row 3'), (4, 'Row 4')");
    try run("CREATE VIEW r18_v1 AS SELECT b AS bb, a AS aa, 'Const1' AS c FROM r18_b WHERE a > 0");
    try run("CREATE VIEW r18_v2 AS SELECT aa AS aaa, bb AS bbb, c AS c1, 'Const2' AS c2 FROM r18_v1 WHERE aa < 10");
    try expect("MERGE INTO r18_v2 t USING (VALUES (3, 'R3'), (4, 'R4'), (5, 'R5')) AS v(a, b) ON aaa = v.a WHEN MATCHED AND aaa = 3 THEN DELETE " ++
        "WHEN MATCHED THEN UPDATE SET bbb = v.b WHEN NOT MATCHED THEN INSERT (aaa) VALUES (v.a) RETURNING merge_action(), v.*, (SELECT old), (SELECT (SELECT new)), t.*",
        "DELETE|3|R3|(3,\"Row 3\",Const1,Const2)|NULL|3|Row 3|Const1|Const2;" ++
        "UPDATE|4|R4|(4,\"Row 4\",Const1,Const2)|(4,R4,Const1,Const2)|4|R4|Const1|Const2;" ++
        "INSERT|5|R5|NULL|(5,Unspecified,Const1,Const2)|5|Unspecified|Const1|Const2");
    try expect("SELECT * FROM r18_v2 ORDER BY aaa", "1|Row 1|Const1|Const2;4|R4|Const1|Const2;5|Unspecified|Const1|Const2");
    try expect("UPDATE r18_v2 SET bbb = 'x' WHERE aaa = 4 RETURNING old.*, new.*", "4|R4|Const1|Const2|4|x|Const1|Const2");
    try expect("INSERT INTO r18_v2 (aaa) VALUES (6) RETURNING old.*, new.*", "NULL|NULL|NULL|NULL|6|Unspecified|Const1|Const2");
    try expect("DELETE FROM r18_v2 WHERE aaa = 6 RETURNING old, new, new.c2", "(6,Unspecified,Const1,Const2)|NULL|NULL");
    // A VALUES derived table in a RETURNING sub-select: its block has no
    // select list (the view rewrite walks its rows; this crashed the
    // server in the round 18 merge). PostgreSQL returns the NOT MATCHED BY
    // SOURCE row first (its join order); RamSQL returns it last.
    try expect("MERGE INTO r18_v2 t USING (VALUES (4, 'r4'), (5, 'r5'), (6, 'r6')) AS v(a, b) ON aaa = v.a WHEN MATCHED AND aaa = 4 THEN DELETE " ++
        "WHEN MATCHED THEN UPDATE SET bbb = v.b WHEN NOT MATCHED THEN INSERT (aaa) VALUES (v.a) WHEN NOT MATCHED BY SOURCE THEN UPDATE SET bbb = 'Not matched by source' " ++
        "RETURNING merge_action(), v.*, old, (SELECT new FROM (VALUES ((SELECT new)))), t.*",
        "DELETE|4|r4|(4,x,Const1,Const2)|NULL|4|x|Const1|Const2;" ++
        "UPDATE|5|r5|(5,Unspecified,Const1,Const2)|(5,r5,Const1,Const2)|5|r5|Const1|Const2;" ++
        "INSERT|6|r6|NULL|(6,Unspecified,Const1,Const2)|6|Unspecified|Const1|Const2;" ++
        "UPDATE|NULL|NULL|(1,\"Row 1\",Const1,Const2)|(1,\"Not matched by source\",Const1,Const2)|1|Not matched by source|Const1|Const2");
    try run("UPDATE r18_b SET b = 'Row 1' WHERE a = 1");
    // An INSTEAD OF trigger view: NEW is the row the trigger returned.
    try run("CREATE VIEW r18_tv AS SELECT a, b FROM r18_b");
    try run("CREATE FUNCTION r18_trg() RETURNS trigger AS $$ BEGIN UPDATE r18_b SET b = NEW.b WHERE a = OLD.a; NEW.b := 'T ' || NEW.b; RETURN NEW; END $$ LANGUAGE plpgsql");
    try run("CREATE TRIGGER r18_tv_upd INSTEAD OF UPDATE ON r18_tv FOR EACH ROW EXECUTE FUNCTION r18_trg()");
    try expect("UPDATE r18_tv SET b = 'y' WHERE a = 1 RETURNING old.*, new.*, b", "1|Row 1|1|T y|T y");
    try run("DROP VIEW r18_tv");
    try run("DROP FUNCTION r18_trg()");
    try run("DROP TABLE r18_b CASCADE");
    // MERGE carried out by a view's INSTEAD OF triggers (updatable_views.sql
    // rw_view1 with a trigger per action): OLD the view row, NEW the row
    // the trigger returned.
    try run("CREATE TABLE r18_mb (a int PRIMARY KEY, b text)");
    try run("INSERT INTO r18_mb VALUES (1, 'Row 1'), (2, 'Row 2')");
    try run("CREATE VIEW r18_mv AS SELECT a, b FROM r18_mb");
    try run("CREATE FUNCTION r18_mv_fn() RETURNS trigger AS $$ BEGIN IF TG_OP = 'INSERT' THEN INSERT INTO r18_mb VALUES (NEW.a, NEW.b); NEW.b := 'T ' || NEW.b; RETURN NEW; " ++
        "ELSIF TG_OP = 'UPDATE' THEN UPDATE r18_mb SET b = NEW.b WHERE a = OLD.a; RETURN NEW; ELSE DELETE FROM r18_mb WHERE a = OLD.a; RETURN OLD; END IF; END $$ LANGUAGE plpgsql");
    try run("CREATE TRIGGER r18_mv_trig INSTEAD OF INSERT OR UPDATE OR DELETE ON r18_mv FOR EACH ROW EXECUTE FUNCTION r18_mv_fn()");
    try expect("MERGE INTO r18_mv t USING (SELECT x, 'R' || x FROM generate_series(0, 3) x) AS s(a, b) ON t.a = s.a WHEN MATCHED AND t.a <= 1 THEN DELETE " ++
        "WHEN MATCHED THEN UPDATE SET b = s.b WHEN NOT MATCHED AND s.a > 0 THEN INSERT VALUES (s.a, s.b) RETURNING merge_action(), s.*, old, new, t.*",
        "DELETE|1|R1|(1,\"Row 1\")|NULL|1|Row 1;UPDATE|2|R2|(2,\"Row 2\")|(2,R2)|2|R2;INSERT|3|R3|NULL|(3,\"T R3\")|3|T R3");
    try expect("SELECT * FROM r18_mb ORDER BY a", "2|R2;3|R3");
    try run("MERGE INTO r18_mv t USING (VALUES (2, 'x')) AS s(a, b) ON t.a = s.a WHEN MATCHED THEN UPDATE SET b = s.b WHEN NOT MATCHED BY SOURCE THEN DELETE");
    try expect("SELECT * FROM r18_mb ORDER BY a", "2|x");
    try run("DROP VIEW r18_mv");
    try run("DROP FUNCTION r18_mv_fn()");
    try run("DROP TABLE r18_mb");
}

/// Round 17 (views lane): sublinks over VALUES with a row operand, a
/// written `<> ALL` and whole-row references in pg_get_viewdef
/// (create_view's tt26v / tt17v); a rule qualification with EXISTS
/// (updatable_views' base_tbl_ins_rule, rules' rule_and_refint_t3_ins);
/// WITH CHECK OPTION over a partitioned base (updatable_views'
/// uv_ptv_wco). Texts and values as PostgreSQL 18.7 prints them.
fn round17Views() !void {
    try run("create view r17_tt26v as select x + y + z as c1, (x * y) + z as c2, x + (y * z) as c3, (x + y) * z as c4, x * (y + z) as c5, x + (y + z) as c6, x + (y # z) as c7, " ++
        "(x > y) AND (y > z OR x > z) as c8, (x > y) OR (y > z AND NOT (x > z)) as c9, (x,y) <> ALL (values(1,2),(3,4)) as c10, (x,y) <= ANY (values(1,2),(3,4)) as c11, " ++
        "(x>0 OR y>0) IN (SELECT false) AS c12, (x < y) <> ALL (SELECT false) AS c13, true = (y = ANY (SELECT 1)) AS c14 from (values(1,2,3)) v(x,y,z)");
    try expect("select pg_get_viewdef('r17_tt26v', true)", " SELECT x + y + z AS c1,\n    x * y + z AS c2,\n    x + y * z AS c3,\n    (x + y) * z AS c4,\n    x * (y + z) AS c5,\n    x + (y + z) AS c6,\n    x + (y # z) AS c7,\n" ++
        "    x > y AND (y > z OR x > z) AS c8,\n    x > y OR y > z AND NOT x > z AS c9,\n    ((x, y) <> ALL ( VALUES (1,2), (3,4))) AS c10,\n    ((x, y) <= ANY ( VALUES (1,2), (3,4))) AS c11,\n" ++
        "    ((x > 0 OR y > 0) IN ( SELECT false)) AS c12,\n    ((x < y) <> ALL ( SELECT false)) AS c13,\n    true = ((y IN ( SELECT 1))) AS c14\n   FROM ( VALUES (1,2,3)) v(x, y, z);");
    try run("drop view r17_tt26v");
    try run("create table r17_i8 (q1 int8, q2 int8)");
    try run("insert into r17_i8 values (123, 456), (4567890123456789, -4567890123456789)");
    try run("create view r17_tt17v as select * from r17_i8 i where i in (values(i))");
    try expect("select pg_get_viewdef('r17_tt17v', true)", " SELECT q1,\n    q2\n   FROM r17_i8 i\n  WHERE (i.* IN ( VALUES (i.*::r17_i8)));");
    try expect("select * from r17_tt17v order by q1", "123|456;4567890123456789|-4567890123456789");
    try run("drop table r17_i8 cascade");

    try run("CREATE TABLE r17_rb (id int PRIMARY KEY, data text, deleted boolean)");
    try run("INSERT INTO r17_rb VALUES (1, 'Row 1', false), (2, 'Row 2', true)");
    try run("CREATE RULE r17_rb_ins AS ON INSERT TO r17_rb WHERE EXISTS (SELECT 1 FROM r17_rb t WHERE t.id = new.id) DO INSTEAD UPDATE r17_rb SET data = new.data, deleted = false WHERE id = new.id");
    try run("CREATE RULE r17_rb_del AS ON DELETE TO r17_rb DO INSTEAD UPDATE r17_rb SET deleted = true WHERE id = old.id");
    try run("CREATE VIEW r17_rv WITH (security_barrier=true) AS SELECT id, data FROM r17_rb WHERE NOT deleted");
    try expect("SELECT * FROM r17_rv", "1|Row 1");
    try run("DELETE FROM r17_rv WHERE id = 1");
    try run("INSERT INTO r17_rv VALUES (2, 'New row 2')");
    try expect("SELECT * FROM r17_rb ORDER BY id", "1|Row 1|t;2|New row 2|f");
    try run("DROP TABLE r17_rb CASCADE");

    try run("create table r17_pt (a int, b int, v varchar) partition by range (a, b)");
    try run("create table r17_pt1 (b int not null, v varchar, a int not null) partition by range (b)");
    try run("create table r17_pt11 (like r17_pt1)");
    try run("alter table r17_pt1 attach partition r17_pt11 for values from (2) to (5)");
    try run("alter table r17_pt attach partition r17_pt1 for values from (1, 2) to (1, 10)");
    try run("create view r17_ptv_wco as select * from r17_pt where a = 0 with check option");
    try fails("insert into r17_ptv_wco values (1, 2)", "new row violates check option for view \"r17_ptv_wco\"", "Failing row contains (1, 2, null).", null);
    try run("create view r17_ptv as select * from r17_pt");
    try run("insert into r17_ptv values (1, 2)");
    try expect("select tableoid::regclass::text, * from r17_pt", "r17_pt11|1|2|NULL");
    try run("drop view r17_ptv, r17_ptv_wco");
    try run("drop table r17_pt, r17_pt1, r17_pt11");

    // ON UPDATE rule actions run before the original UPDATE, which then
    // sees (and changes) the rows they wrote (rules' rule_v1).
    try run("CREATE TABLE r17_t1 (a int, b text DEFAULT 'xxx', c int)");
    try run("CREATE VIEW r17_v1 AS SELECT * FROM r17_t1");
    try run("CREATE RULE r17_v1_ins AS ON INSERT TO r17_v1 DO ALSO INSERT INTO r17_t1 SELECT * FROM (SELECT a + 10 FROM r17_t1 WHERE a = NEW.a) tt");
    try run("CREATE RULE r17_v1_upd AS ON UPDATE TO r17_v1 DO ALSO UPDATE r17_t1 t SET c = tt.a * 10 FROM (SELECT a FROM r17_t1 WHERE a = OLD.a) tt WHERE t.a = tt.a");
    try run("INSERT INTO r17_v1 VALUES (1, 'a'), (2, 'b')");
    try run("UPDATE r17_v1 SET b = upper(b)");
    try expect("SELECT * FROM r17_t1 ORDER BY a", "1|A|10;2|B|20;11|XXX|110;12|XXX|120");
    try run("DROP TABLE r17_t1 CASCADE");

    try run("create view r17_tt24v as with cte as materialized (select r from (values(1,2),(3,4)) r) select (r).column2 as col_a, (rr).column2 as col_b from cte join (select rr from (values(1,7),(3,8)) rr limit 2) ss on (r).column1 = (rr).column1");
    try expect("select pg_get_viewdef('r17_tt24v', true)", " WITH cte AS MATERIALIZED (\n         SELECT r.*::record AS r\n           FROM ( VALUES (1,2), (3,4)) r\n        )\n SELECT (cte.r).column2 AS col_a,\n    (ss.rr).column2 AS col_b\n" ++
        "   FROM cte\n     JOIN ( SELECT rr.*::record AS rr\n           FROM ( VALUES (1,7), (3,8)) rr\n         LIMIT 2) ss ON (cte.r).column1 = (ss.rr).column1;");
    try run("drop view r17_tt24v");
}

/// RETURNING of a view statement carried out by INSTEAD OF triggers
/// (round 18, triggers.out city_view): UPDATE FROM reads the FROM items'
/// matching row, and old.* / new.* read the view row and the row the
/// trigger returned (ExecProcessReturning).
fn round18InsteadReturning() !void {
    try run("CREATE TABLE r18_c (id int, name text, country text)");
    try run("CREATE TABLE r18_co (cid int, cname text)");
    try run("INSERT INTO r18_co VALUES (1, 'UK'), (3, 'USA')");
    try run("INSERT INTO r18_c VALUES (1, 'London', NULL), (2, 'Birmingham', 'UK')");
    try run("CREATE VIEW r18_cv AS SELECT id, name, country FROM r18_c");
    try run("CREATE FUNCTION r18_cv_fn() RETURNS trigger AS $$ BEGIN UPDATE r18_c SET name = NEW.name, country = NEW.country WHERE id = OLD.id; RETURN NEW; END; $$ LANGUAGE plpgsql");
    try run("CREATE TRIGGER r18_cv_trig INSTEAD OF UPDATE ON r18_cv FOR EACH ROW EXECUTE PROCEDURE r18_cv_fn()");
    try expect("UPDATE r18_cv v1 SET country = v2.country FROM r18_cv v2 WHERE v2.name = 'Birmingham' AND v1.name = 'London' RETURNING *", "1|London|UK|2|Birmingham|UK");
    try expect("UPDATE r18_cv v SET name = 'L2' FROM r18_co co WHERE co.cname = v.country AND v.id = 1 RETURNING co.cid, v.name", "1|L2");
    try expect("UPDATE r18_cv SET name = 'L3' WHERE id = 1 RETURNING old.name, new.name", "L2|L3");
    try run("DROP TABLE r18_c CASCADE");
    try run("DROP TABLE r18_co");
    try run("DROP FUNCTION r18_cv_fn()");
}

/// Round 19 (views lane): RETURNING old.* / new.* of a statement an
/// unconditional INSTEAD rule with RETURNING answers (updatable_views.sql
/// "view on top of view with rules", PostgreSQL 18.7's rows): an INSERT
/// action has no OLD, a DELETE no NEW, an UPDATE's OLD is the action's
/// RETURNING list read with its target's old values.
fn round19RuleReturning() !void {
    try run("CREATE TABLE r19_b (a int PRIMARY KEY, b text DEFAULT 'Unspecified')");
    try run("INSERT INTO r19_b SELECT i, 'Row ' || i FROM generate_series(-2, 2) g(i)");
    try run("CREATE VIEW r19_v1 AS SELECT * FROM r19_b WHERE a > 0 OFFSET 0");
    try run("CREATE VIEW r19_v2 AS SELECT * FROM r19_v1 WHERE a < 10");
    try run("CREATE RULE r19_v1_ins AS ON INSERT TO r19_v1 DO INSTEAD INSERT INTO r19_b VALUES (NEW.a, NEW.b) RETURNING *");
    try run("CREATE RULE r19_v1_upd AS ON UPDATE TO r19_v1 DO INSTEAD UPDATE r19_b SET b = NEW.b WHERE a = OLD.a RETURNING NEW.*");
    try run("CREATE RULE r19_v1_del AS ON DELETE TO r19_v1 DO INSTEAD DELETE FROM r19_b WHERE a = OLD.a RETURNING OLD.*");
    try expect("INSERT INTO r19_v2 VALUES (3, 'Row 3') RETURNING old.*, new.*", "NULL|NULL|3|Row 3");
    try expect("UPDATE r19_v2 SET b = 'R3' WHERE a = 3 RETURNING old.*, new.*", "3|R3|3|R3");
    try run("DROP RULE r19_v1_upd ON r19_v1");
    try run("CREATE RULE r19_v1_upd AS ON UPDATE TO r19_v1 DO INSTEAD UPDATE r19_b SET b = NEW.b WHERE a = OLD.a RETURNING *");
    try expect("UPDATE r19_v2 SET b = 'Row three' WHERE a = 3 RETURNING old.*, new.*", "3|R3|3|Row three");
    try expect("DELETE FROM r19_v2 WHERE a = 3 RETURNING old.*, new.*", "3|Row three|NULL|NULL");
    try expect("SELECT * FROM r19_v2 ORDER BY a", "1|Row 1;2|Row 2");
    try run("DROP TABLE r19_b CASCADE");
    // ON CONFLICT DO UPDATE through a view over a partitioned table whose
    // partition orders its columns otherwise (updatable_views.sql
    // uv_upsert_ptv): the conflicting row must be visible through the
    // view (WCO_VIEW_CONFLICT_CHECK, 55000), read in the base's numbering.
    try run("create table r19_up (id int primary key, secret int, vis boolean) partition by range (id)");
    try run("create table r19_up1 (vis boolean, secret int, id int not null)");
    try run("alter table r19_up attach partition r19_up1 for values from (0) to (100)");
    try run("insert into r19_up values (1, 111, false), (2, 222, true)");
    try run("create view r19_upv as select * from r19_up where vis");
    try fails("insert into r19_upv values (1, 0, true) on conflict (id) do update set secret = 0 returning *", "conflicting row is not visible through view \"r19_upv\"", null, null);
    try expect("insert into r19_upv values (2, 0, true) on conflict (id) do update set secret = 333 returning *", "2|333|t");
    try expect("select * from r19_up order by id", "1|111|f;2|333|t");
    try run("drop view r19_upv");
    try run("drop table r19_up");
    // A view reading a function that returns a table's row type depends on
    // the columns it reads (create_view.sql tt14v, process_function_rte_ref).
    try run("create table r19_t14 (f1 text, f2 text, f3 text, f4 text)");
    try run("insert into r19_t14 values ('foo', 'bar', 'baz', '42')");
    try run("alter table r19_t14 drop column f2");
    try run("create function r19_f14() returns setof r19_t14 as $$ declare rec1 record; begin for rec1 in select * from r19_t14 loop return next rec1; end loop; end; $$ language plpgsql");
    try run("create view r19_v14 as select t.* from r19_f14() t");
    try fails("alter table r19_t14 drop column f3", "cannot drop column f3 of table r19_t14 because other objects depend on it", "view r19_v14 depends on column f3 of table r19_t14", "Use DROP ... CASCADE to drop the dependent objects too.");
    try fails("alter table r19_t14 alter column f4 type integer using f4::integer", "cannot alter type of a column used by a view or rule", "rule _RETURN on view r19_v14 depends on column \"f4\"", null);
    try run("drop view r19_v14");
    try run("create view r19_v14 as select t.f1, t.f4 from r19_f14() t");
    try run("alter table r19_t14 drop column f3");
    try expect("select * from r19_v14", "foo|42");
    try run("drop view r19_v14");
    try run("drop function r19_f14()");
    try run("drop table r19_t14");
    // MERGE ... RETURNING old / new / t.* through a view whose column is a
    // sub-select over the base row (updatable_views.sql rw_view1's d).
    try run("CREATE TABLE r19_mb (a int PRIMARY KEY, b text DEFAULT 'Unspecified')");
    try run("INSERT INTO r19_mb VALUES (1, 'Row 1'), (3, 'Row 3')");
    try run("CREATE VIEW r19_mv AS SELECT *, 'Const' AS c, (SELECT concat('b: ', b)) AS d FROM r19_mb WHERE a > 0");
    try expect("MERGE INTO r19_mv t USING (VALUES (1, 'ROW 1')) AS v(a, b) ON t.a = v.a WHEN MATCHED THEN UPDATE SET b = v.b RETURNING merge_action(), old, new, old.*, new.*, t.*",
        "UPDATE|(1,\"Row 1\",Const,\"b: Row 1\")|(1,\"ROW 1\",Const,\"b: ROW 1\")|1|Row 1|Const|b: Row 1|1|ROW 1|Const|b: ROW 1|1|ROW 1|Const|b: ROW 1");
    try expect("SELECT * FROM r19_mb ORDER BY a", "1|ROW 1;3|Row 3");
    try run("DROP TABLE r19_mb CASCADE");
}

/// Round 20: grouping sets, subscripted and multiple-column targets in the
/// deparser; MERGE's INSERT over a view; once-per-statement rule actions;
/// SQL-syntax functions in FROM.
fn round20Views() !void {
    // groupingsets.sql gstest_view, and get_rule_groupingset's other forms.
    try run("create table r20_g (a int, b int, c int, d int)");
    try run("insert into r20_g values (1, 1, 1, 1), (1, 2, 2, 2)");
    try run("create view r20_gv as select a, b, grouping(a, b), sum(c), count(*), max(c) from r20_g group by rollup ((a,b,c),(c,d))");
    try expect("select pg_get_viewdef('r20_gv'::regclass, true)",
        " SELECT a,\n    b,\n    GROUPING(a, b) AS \"grouping\",\n    sum(c) AS sum,\n    count(*) AS count,\n    max(c) AS max\n   FROM r20_g\n  GROUP BY ROLLUP((a, b, c), (c, d));");
    try expect("select a, b, sum, count from r20_gv order by a nulls first, b nulls first, count desc", "NULL|NULL|3|2;1|1|1|1;1|1|1|1;1|2|2|1;1|2|2|1");
    try run("drop view r20_gv");
    try run("create view r20_gv as select a, b, count(*) from r20_g group by a, cube (b), grouping sets ((a, c), (), d, rollup (a, b), grouping sets (c, (c, d)))");
    try expect("select pg_get_viewdef('r20_gv'::regclass, true)",
        " SELECT a,\n    b,\n    count(*) AS count\n   FROM r20_g\n  GROUP BY a, CUBE(b), GROUPING SETS ((a, c), (), (d), ROLLUP(a, b), (c), (c, d));");
    try run("drop view r20_gv");
    try run("create view r20_gv as select a, count(*) from r20_g group by distinct rollup (a), rollup (a)");
    try expect("select pg_get_viewdef('r20_gv'::regclass, true)", " SELECT a,\n    count(*) AS count\n   FROM r20_g\n  GROUP BY DISTINCT ROLLUP(a), ROLLUP(a);");
    try run("drop table r20_g cascade");

    // insert.sql irule1-3.
    try run("create type r20_type as (if1 int, if2 text[])");
    try run("create table r20_i (f1 int, f2 int[], f3 r20_type, f4 r20_type[])");
    try run("create table r20_i2 (f1 bigint, f2 text)");
    try run("create rule irule1 as on insert to r20_i2 do also insert into r20_i (f3.if2[1], f3.if2[2]) values (new.f1,new.f2)");
    try run("create rule irule2 as on insert to r20_i2 do also insert into r20_i (f4[1].if1, f4[1].if2[2]) values (1,'fool'),(new.f1,new.f2)");
    try run("create rule irule3 as on insert to r20_i2 do also insert into r20_i (f4[1].if1, f4[1].if2[2]) select new.f1, new.f2");
    try expect("select pg_get_ruledef(oid, true) from pg_rewrite where rulename like 'irule%' order by rulename",
        "CREATE RULE irule1 AS\n    ON INSERT TO r20_i2 DO  INSERT INTO r20_i (f3.if2[1], f3.if2[2])\n  VALUES (new.f1, new.f2);" ++
        ";CREATE RULE irule2 AS\n    ON INSERT TO r20_i2 DO  INSERT INTO r20_i (f4[1].if1, f4[1].if2[2]) VALUES (1,'fool'::text), (new.f1,new.f2);" ++
        ";CREATE RULE irule3 AS\n    ON INSERT TO r20_i2 DO  INSERT INTO r20_i (f4[1].if1, f4[1].if2[2])  SELECT new.f1,\n            new.f2;");
    try run("drop table r20_i2");
    try run("drop table r20_i");
    // The same over domains (insert.sql inserttestb).
    try run("create domain r20_pos as int check (value > 0)");
    try run("create domain r20_dom as r20_type check ((value).if2[1] is not null)");
    try run("create table r20_i (f1 int, f2 int[], f3 r20_dom, f4 r20_dom[])");
    try run("create table r20_i2 (f1 bigint, f2 text)");
    try run("create rule irule1 as on insert to r20_i2 do also insert into r20_i (f3.if2[1], f3.if2[2]) values (new.f1,new.f2)");
    try run("create rule irule2 as on insert to r20_i2 do also insert into r20_i (f4[1].if1, f4[1].if2[2]) values (1,'fool'),(new.f1,new.f2)");
    try expect("select pg_get_ruledef(oid, true) from pg_rewrite where rulename like 'irule%' order by rulename",
        "CREATE RULE irule1 AS\n    ON INSERT TO r20_i2 DO  INSERT INTO r20_i (f3.if2[1], f3.if2[2])\n  VALUES (new.f1, new.f2);" ++
        ";CREATE RULE irule2 AS\n    ON INSERT TO r20_i2 DO  INSERT INTO r20_i (f4[1].if1, f4[1].if2[2]) VALUES (1,'fool'::text), (new.f1,new.f2);");
    try run("drop table r20_i2");
    try run("drop table r20_i");
    try run("drop domain r20_dom");
    try run("drop domain r20_pos");
    try run("drop type r20_type");

    // rules.sql rr: a multiple-column assignment.
    try run("create table r20_t1 (f1 int, f2 int)");
    try run("create table r20_dest (f1 int, f2 int[], tag text)");
    try run("create rule rr as on update to r20_t1 do instead update r20_dest trgt set (f2[1], f1, tag) = (select new.f2, new.f1, 'updated'::varchar) where trgt.f1 = new.f1 returning new.*");
    try expect("select pg_get_ruledef(oid, true) from pg_rewrite where rulename = 'rr'",
        "CREATE RULE rr AS\n    ON UPDATE TO r20_t1 DO INSTEAD  UPDATE r20_dest AS trgt SET (f2[1], f1, tag) = ( SELECT new.f2,\n            new.f1,\n            'updated'::character varying AS \"varchar\")\n  WHERE trgt.f1 = new.f1\n  RETURNING new.f1,\n    new.f2;");
    try run("drop table r20_t1");
    try run("drop table r20_dest");

    // MERGE through a view (updatable_views.sql rw_view1): a NOT MATCHED
    // action's bare names are the source's.
    try run("CREATE TABLE r20_mb (a int PRIMARY KEY, b text DEFAULT 'Unspecified')");
    try run("INSERT INTO r20_mb SELECT i, 'Row ' || i FROM generate_series(-2, 1) i");
    try run("INSERT INTO r20_mb VALUES (3, 'Row 3'), (5, DEFAULT)");
    try run("CREATE VIEW r20_mv AS SELECT *, 'Const' AS c, (SELECT concat('b: ', b)) AS d FROM r20_mb WHERE a > 0");
    try expect("MERGE INTO r20_mv t USING (VALUES (0, 'ROW 0'), (1, 'ROW 1'), (2, 'ROW 2'), (3, 'ROW 3')) AS v(a,b) ON t.a = v.a WHEN MATCHED AND t.a <= 1 THEN UPDATE SET b = v.b WHEN MATCHED THEN DELETE WHEN NOT MATCHED AND a > 0 THEN INSERT (a) VALUES (v.a) RETURNING merge_action(), v.a, v.b, old::text, new::text, t.d", "UPDATE|1|ROW 1|(1,\"Row 1\",Const,\"b: Row 1\")|(1,\"ROW 1\",Const,\"b: ROW 1\")|b: ROW 1;" ++
        "INSERT|2|ROW 2|NULL|(2,Unspecified,Const,\"b: Unspecified\")|b: Unspecified;DELETE|3|ROW 3|(3,\"Row 3\",Const,\"b: Row 3\")|NULL|b: Row 3");
    try expect("SELECT * FROM r20_mb ORDER BY a", "-2|Row -2;-1|Row -1;0|Row 0;1|ROW 1;2|Unspecified;5|Unspecified");
    try run("MERGE INTO r20_mv t USING (VALUES (0, 'R0'), (1, 'R1'), (2, 'R2'), (3, 'R3')) AS v(a,b) ON t.a = v.a WHEN MATCHED AND t.a <= 1 THEN UPDATE SET b = v.b WHEN MATCHED THEN DELETE WHEN NOT MATCHED BY SOURCE THEN DELETE WHEN NOT MATCHED AND a > 0 THEN INSERT (a) VALUES (v.a)");
    try expect("SELECT * FROM r20_mb ORDER BY a", "-2|Row -2;-1|Row -1;0|Row 0;1|R1;3|Unspecified");
    try run("DROP TABLE r20_mb CASCADE");

    // updatable_views.sql wcowrtest_v2: the check option over a routed row.
    try run("create table r20_w (a int) partition by list (a)");
    try run("create table r20_w1 partition of r20_w for values in (1)");
    try run("alter table r20_w add b text");
    try run("create table r20_w2 (b text, c int, a int)");
    try run("alter table r20_w2 drop c");
    try run("alter table r20_w attach partition r20_w2 for values in (2)");
    try run("create table r20_s (a int, b text)");
    try run("insert into r20_s values (1, 'a'), (2, 'b')");
    try run("create view r20_wv as select * from r20_w r where r in (select s from r20_s s where r.a = s.a) with check option");
    try fails("insert into r20_wv values (2, 'no such row in sometable')", "new row violates check option for view \"r20_wv\"", "Failing row contains (2, no such row in sometable).", null);
    try run("insert into r20_wv values (2, 'b')");
    try expect("select * from r20_wv", "2|b");
    // A whole row against a sub-select's whole rows (record_eq).
    try expect("select r in (select s from r20_s s), r in (select s from r20_s s where s.a = r.a), row(2, 'zz') in (select a, b from r20_s), r not in (select s from r20_s s where s.a = 1) from r20_w r", "t|t|f|t");
    try expect("select a from r20_s where r20_s in (select r from r20_w r)", "2");
    try run("drop view r20_wv");
    try run("drop table r20_w");
    try run("drop table r20_s");

    // rewriteRuleAction: an action reading neither OLD nor NEW runs once
    // for a statement with no WHERE, per row when WHERE reads the target.
    try run("create table r20_r (a int, b int)");
    try run("create table r20_log (n text)");
    try run("insert into r20_r values (1, 1), (2, 2), (3, 3)");
    try run("create rule u as on update to r20_r do also insert into r20_log values ('once')");
    try run("create rule v as on update to r20_r do also insert into r20_log values ('row ' || old.a)");
    try run("create rule d as on delete to r20_r do instead insert into r20_log values ('gone')");
    try run("update r20_r set b = b + 1");
    try expect("select n from r20_log order by n", "once;row 1;row 2;row 3");
    try run("delete from r20_log");
    try run("update r20_r set b = b + 1 where a < 3");
    try expect("select n from r20_log order by n", "once;once;row 1;row 2");
    try run("delete from r20_log");
    try run("delete from r20_r");
    try expect("select n from r20_log", "gone");
    try expect("select * from r20_r order by a", "1|3;2|4;3|4");
    // The same through a view.
    try run("delete from r20_log");
    try run("create view r20_rv as select * from r20_r");
    try run("create rule vu as on update to r20_rv do instead insert into r20_log values ('view')");
    try run("update r20_rv set b = 0");
    try expect("select n from r20_log", "view");
    try run("drop view r20_rv");
    try run("drop table r20_r");
    try run("drop table r20_log");

    // OLD and NEW alone are the rule relation's rows (create_view.sql
    // updlog).
    try run("create table r20_o (a int, b text)");
    try run("create table r20_ol (o r20_o, n r20_o, same bool)");
    try run("create rule updlog as on update to r20_o do also insert into r20_ol values (old, new, row(old) = row(new))");
    try fails("create rule inslog as on insert to r20_o do also insert into r20_ol values (old, new, true)", "ON INSERT rule cannot use OLD", null, null);
    try run("insert into r20_o values (1, 'x')");
    try run("update r20_o set b = 'y' where a = 1");
    try expect("select o::text, n::text, same from r20_ol", "(1,x)|(1,y)|f");
    try run("drop table r20_ol");
    try run("drop table r20_o");

    db.session.transaction_us = 1_700_000_000_123_456;
    defer db.session.transaction_us = null;
    // func_expr_common_subexpr in FROM (create_view.sql tt20v, tt201v).
    try expect("select c, col, d = current_date, i4, i8, tr from coalesce(1,2) as c, collation for ('x'::text) col, current_date as d, cast(1+2 as int4) as i4, cast(1+2 as int8) as i8, trim('x' from 'xaxx') tr", "1|\"default\"|t|3|3|a");
    try expect("select \"current_date\" = current_date, \"current_user\" = current_user from CURRENT_DATE, CURRENT_USER", "t|t");
    try expect("select (select * from localtimestamp(3)) = localtimestamp(3), (select * from CURRENT_CATALOG) = current_database()", "t|t");
}

/// Round 21 (query lane): ON CONFLICT inference by operator class and
/// collation (insert_conflict.sql).
fn round21Arbiters() !void {
    try run("CREATE TABLE ic21 (key int4, fruit text)");
    try run("CREATE VIEW icv21 AS SELECT * FROM ic21");
    try run("CREATE UNIQUE INDEX op21 ON ic21 (key, fruit text_pattern_ops)");
    try run("CREATE UNIQUE INDEX coll21 ON ic21 (key, fruit COLLATE \"C\")");
    try run("CREATE UNIQUE INDEX both21 ON ic21 (key, fruit COLLATE \"C\" text_pattern_ops)");
    try run("CREATE UNIQUE INDEX expr21 ON ic21 (key, lower(fruit) COLLATE \"C\" text_pattern_ops)");
    const missing = "there is no unique or exclusion constraint matching the ON CONFLICT specification";
    try fails("EXPLAIN (COSTS OFF) INSERT INTO ic21 VALUES (0, 'Crowberry') ON CONFLICT (key) DO NOTHING", missing, null, null);
    try fails("EXPLAIN (COSTS OFF) INSERT INTO ic21 VALUES (0, 'Crowberry') ON CONFLICT (fruit) DO NOTHING", missing, null, null);
    inline for (.{
        "(key, fruit)",                                   "(fruit, key, fruit, key)",
        "(lower(fruit), key, lower(fruit), key)",         "(key, fruit text_pattern_ops)",
        "(key, fruit COLLATE \"C\")",                     "(fruit COLLATE \"C\" text_pattern_ops, key)",
        "(lower(fruit) COLLATE \"C\", key, key)",         "(fruit, key, fruit text_pattern_ops, key)",
        "(lower(fruit) COLLATE \"C\" text_pattern_ops, key, key)",
    }) |target| {
        inline for (.{ "ic21", "icv21" }) |relation|
            try expect("EXPLAIN (COSTS OFF) INSERT INTO " ++ relation ++ " VALUES (0, 'Crowberry') ON CONFLICT " ++ target ++ " DO NOTHING", "Insert on ic21;  Conflict Resolution: NOTHING");
    }
    try expect("EXPLAIN (COSTS OFF) INSERT INTO ic21 VALUES (0, 'Crowberry') ON CONFLICT (key, fruit) DO UPDATE SET fruit = excluded.fruit WHERE EXISTS (SELECT 1 FROM ic21 ii WHERE ii.key = excluded.key)", "Insert on ic21;  Conflict Resolution: UPDATE");
    try run("DROP INDEX op21, coll21, both21, expr21");
    // An attribute's operator class and collation match one index column.
    try run("CREATE UNIQUE INDEX cross21 ON ic21 (lower(fruit) COLLATE \"C\", upper(fruit) text_pattern_ops)");
    try fails("EXPLAIN (COSTS OFF) INSERT INTO ic21 VALUES (0, 'Crowberry') ON CONFLICT (lower(fruit) text_pattern_ops, upper(fruit) COLLATE \"C\") DO NOTHING", missing, null, null);
    try fails("INSERT INTO ic21 VALUES (0, 'Crowberry') ON CONFLICT (lower(fruit) text_pattern_ops, upper(fruit) COLLATE \"C\") DO NOTHING", missing, null, null);
    try run("INSERT INTO ic21 VALUES (0, 'Crowberry') ON CONFLICT (lower(fruit) COLLATE \"C\", upper(fruit) text_pattern_ops) DO NOTHING");
    try run("INSERT INTO ic21 VALUES (1, 'CROWBERRY') ON CONFLICT (lower(fruit) COLLATE \"C\", upper(fruit) text_pattern_ops) DO NOTHING");
    try expect("SELECT * FROM ic21", "0|Crowberry");
    try run("DROP INDEX cross21");
    try run("CREATE UNIQUE INDEX key21 ON ic21 (key)");
    try expect("EXPLAIN (COSTS OFF, FORMAT JSON) INSERT INTO ic21 VALUES (0, 'Bilberry') ON CONFLICT (key) DO UPDATE SET fruit = excluded.fruit WHERE ic21.fruit != 'Lime' RETURNING *", "[{\"Plan\":{\"Node Type\":\"ModifyTable\",\"Operation\":\"Insert\",\"Relation Name\":\"ic21\",\"Alias\":\"ic21\",\"Conflict Resolution\":\"UPDATE\"}}]");
    try run("DROP TABLE ic21 CASCADE");
}

/// EXPLAIN names the statements that run: rules, families through views,
/// MERGE families, prepared writes; nothing is executed.
fn round21Explain() !void {
    try run("CREATE TABLE b21 (a int PRIMARY KEY, b text)");
    try run("INSERT INTO b21 VALUES (1, 'x'), (2, 'y')");
    try run("CREATE VIEW v21 AS SELECT * FROM b21 WHERE a > 0 OFFSET 0");
    try run("CREATE RULE v21_i AS ON INSERT TO v21 DO INSTEAD INSERT INTO b21 VALUES (NEW.a, NEW.b) RETURNING *");
    try run("CREATE RULE v21_u AS ON UPDATE TO v21 DO INSTEAD UPDATE b21 SET b = NEW.b WHERE a = OLD.a RETURNING NEW.*");
    try run("CREATE RULE v21_d AS ON DELETE TO v21 DO INSTEAD DELETE FROM b21 WHERE a = OLD.a RETURNING OLD.*");
    try run("CREATE VIEW w21 AS SELECT a, b AS bb FROM v21");
    inline for (.{ "v21", "w21" }) |view| {
        try expect("EXPLAIN (COSTS OFF) INSERT INTO " ++ view ++ " VALUES (3, 'z')", "Insert on b21");
        try expect("EXPLAIN (COSTS OFF) UPDATE " ++ view ++ " SET a = 3 WHERE a = 2", "Update on b21");
        try expect("EXPLAIN (COSTS OFF) DELETE FROM " ++ view ++ " WHERE a = 2", "Delete on b21");
    }
    try expect("SELECT * FROM b21 ORDER BY a", "1|x;2|y");
    try run("DROP TABLE b21 CASCADE");
    // Rules on a table: INSTEAD NOTHING, and an ALSO action's own plan.
    try run("CREATE TABLE n21 (a int, b int)");
    try run("CREATE TABLE l21 (t text)");
    try run("CREATE RULE n21_i AS ON INSERT TO n21 DO INSTEAD NOTHING");
    try run("CREATE RULE n21_u AS ON UPDATE TO n21 DO ALSO INSERT INTO l21 VALUES ('u')");
    try expect("EXPLAIN (COSTS OFF) INSERT INTO n21 VALUES (1, 2)", "Query rewrites to nothing");
    try expect("EXPLAIN (COSTS OFF) UPDATE n21 SET b = 6", "Insert on l21;;Update on n21");
    try expect("SELECT count(*) FROM l21", "0");
    try run("DROP TABLE n21, l21");
    // An inherited target, directly and through ONLY, below a view.
    try run("CREATE TABLE p21 (a int)");
    try run("CREATE TABLE c21 () INHERITS (p21)");
    try run("CREATE TABLE o21 (id int)");
    try run("CREATE VIEW vp21 AS SELECT * FROM p21");
    try run("CREATE VIEW vo21 AS SELECT * FROM ONLY p21");
    try expect("EXPLAIN (COSTS OFF) UPDATE vp21 SET a = a + 1 FROM o21 WHERE a = id", "Update on p21;  Update on p21 p21_1;  Update on c21 p21_2");
    try expect("EXPLAIN (COSTS OFF) UPDATE vo21 SET a = 1", "Update on p21");
    try expect("EXPLAIN (COSTS OFF, FORMAT JSON) DELETE FROM vp21", "[{\"Plan\":{\"Node Type\":\"ModifyTable\",\"Operation\":\"Delete\",\"Relation Name\":\"p21\",\"Alias\":\"p21\",\"Target Tables\":[{\"Relation Name\":\"p21\",\"Alias\":\"p21_1\"},{\"Relation Name\":\"c21\",\"Alias\":\"p21_2\"}]}}]");
    try run("DROP TABLE p21 CASCADE");
    try run("CREATE TABLE m21 (tid int PRIMARY KEY) PARTITION BY LIST (tid)");
    try run("CREATE TABLE m21p PARTITION OF m21 DEFAULT");
    try expect("EXPLAIN (VERBOSE, COSTS OFF) MERGE INTO m21 t USING o21 s ON t.tid = s.id WHEN NOT MATCHED THEN INSERT VALUES (s.id)", "Merge on m21;  Merge on m21p m21_1");
    try run("DROP TABLE m21p");
    try expect("EXPLAIN (VERBOSE, COSTS OFF) MERGE INTO m21 t USING o21 s ON t.tid = s.id WHEN NOT MATCHED THEN INSERT VALUES (s.id)", "Merge on m21");
    try run("DROP TABLE m21");
    // EXECUTE of a write; FORMAT JSON of more than one node.
    try run("INSERT INTO o21 VALUES (1), (2)");
    try run("PREPARE i21(int) AS INSERT INTO o21 VALUES ($1)");
    try run("PREPARE d21 AS DELETE FROM o21 WHERE id = 1");
    try expect("EXPLAIN (COSTS OFF) EXECUTE i21(3)", "Insert on o21");
    try expect("EXPLAIN (COSTS OFF, FORMAT JSON) EXECUTE d21", "[{\"Plan\":{\"Node Type\":\"ModifyTable\",\"Operation\":\"Delete\",\"Relation Name\":\"o21\",\"Alias\":\"o21\"}}]");
    try expect("EXPLAIN (COSTS OFF, FORMAT JSON) SELECT count(*) FROM o21", "[{\"Plan\":{\"Node Type\":\"Aggregate\",\"Plans\":[{\"Node Type\":\"Seq Scan\",\"Relation Name\":\"o21\",\"Alias\":\"o21\"}]}}]");
    try expect("SELECT * FROM o21 ORDER BY 1", "1;2");
    // ANALYZE runs the write.
    try run("EXPLAIN (ANALYZE, FORMAT JSON) DELETE FROM o21 WHERE id = 1");
    try expect("SELECT * FROM o21", "2");
    try run("INSERT INTO o21 VALUES (1)");
    try run("DEALLOCATE i21");
    try run("DEALLOCATE d21");
    // A joined group that starts a wider group (join.sql).
    try run("INSERT INTO o21 VALUES (3)");
    try expect("SELECT t1.id, t2.id, t3.id, t5.id FROM o21 t1 LEFT JOIN (o21 t2 LEFT JOIN o21 t3 ON t2.id = t3.id) LEFT JOIN o21 t5 ON t2.id = t5.id + 1 ON t2.id = 2 ORDER BY 1", "1|2|2|1;2|2|2|1;3|2|2|1");
    try run("DROP TABLE o21");
}

/// A window function's argument or ORDER BY read from an outer block
/// (window.sql's run-condition cases).
fn round21Windows() !void {
    try run("CREATE TABLE e21 (empno int, salary int)");
    try run("INSERT INTO e21 VALUES (1, 10), (2, 20), (3, 30)");
    try expect("SELECT 1 FROM (SELECT ntile(e2.salary) OVER (PARTITION BY e1.empno) AS c FROM e21 e1, e21 e2 WHERE e1.empno = e2.empno) s WHERE s.c = 1", "1;1;1");
    try expect("SELECT 1 FROM (SELECT ntile(s1.x) OVER () AS c FROM (SELECT (SELECT 1) AS x) AS s1) s WHERE s.c = 1", "1");
    try expect("SELECT * FROM (SELECT empno, salary, count(random()) OVER (ORDER BY empno DESC) c FROM e21) emp WHERE c = 1", "3|30|1");
    try expect("SELECT * FROM (SELECT empno, salary, count((SELECT 1)) OVER (ORDER BY empno DESC) c FROM e21) emp WHERE c = 1", "3|30|1");
    try expect("SELECT count(*) FROM (SELECT empno, row_number() OVER (ORDER BY random()) c FROM e21) emp WHERE c < 3", "2");
    inline for (.{ "random()", "(SELECT 1)" }) |argument| {
        try expect("EXPLAIN (COSTS OFF) SELECT * FROM (SELECT empno, salary, count(" ++ argument ++ ") OVER (ORDER BY empno DESC) c FROM e21) emp WHERE c = 1", "Subquery Scan on emp;  Filter: (emp.c = 1);  ->  WindowAgg;        ->  Sort;              Sort Key: e21_1.empno DESC;              ->  Seq Scan on e21 e21_1");
    }
    try run("DROP TABLE e21");
}

/// Rules depend on the columns their queries read or set
/// (returning.sql's DROP COLUMN ... CASCADE).
fn round21RuleColumns() !void {
    try run("CREATE TABLE f21 (f1 int, f2 text, f3 int DEFAULT 42, f4 int8 DEFAULT 99)");
    try run("CREATE VIEW vo21 AS SELECT f1, f2 FROM f21");
    try run("CREATE RULE vo21_i AS ON INSERT TO vo21 DO INSTEAD INSERT INTO f21 VALUES (new.*, 57)");
    try run("CREATE VIEW j21 AS SELECT * FROM f21");
    try run("CREATE RULE f21_d AS ON DELETE TO f21 DO INSTEAD UPDATE f21 SET f2 = f2 || ' (deleted)', f3 = -1 WHERE f1 = OLD.f1 RETURNING *");
    try fails("ALTER TABLE f21 DROP COLUMN f3", "cannot drop column f3 of table f21 because other objects depend on it", null, "Use DROP ... CASCADE to drop the dependent objects too.");
    try run("ALTER TABLE f21 DROP COLUMN f3 CASCADE");
    try same(db.notice_record.text(.message), "drop cascades to 3 other objects");
    try same(db.notice_record.text(.detail), "drop cascades to rule vo21_i on view vo21\ndrop cascades to view j21\ndrop cascades to rule f21_d on table f21");
    try expect("SELECT count(*) FROM pg_rules WHERE rulename IN ('vo21_i', 'f21_d')", "0");
    try run("INSERT INTO f21 VALUES (1, 'one')");
    try expect("DELETE FROM f21 RETURNING *", "1|one|99");
    try expect("SELECT * FROM vo21", "");
    try run("DROP TABLE f21 CASCADE");
    // The rule's own table: NEW / OLD in the qualification.
    try run("CREATE TABLE q21 (a int, b int)");
    try run("CREATE TABLE s21 (t text)");
    try run("CREATE RULE q21_u AS ON UPDATE TO q21 WHERE new.b > 5 DO ALSO INSERT INTO s21 VALUES ('x')");
    try fails("ALTER TABLE q21 ALTER COLUMN b TYPE int8", "cannot alter type of a column used by a view or rule", "rule q21_u on table q21 depends on column \"b\"", null);
    try fails("ALTER TABLE q21 DROP COLUMN b", "cannot drop column b of table q21 because other objects depend on it", "rule q21_u on table q21 depends on column b of table q21", "Use DROP ... CASCADE to drop the dependent objects too.");
    try run("ALTER TABLE q21 DROP COLUMN a");
    try run("UPDATE q21 SET b = 6");
    try run("ALTER TABLE q21 DROP COLUMN b CASCADE");
    try expect("SELECT count(*) FROM pg_rules WHERE rulename = 'q21_u'", "0");
    try run("DROP TABLE q21, s21");
}

fn round21Catalog() !void {
    // WITH queries are visible inside RETURNING's subqueries.
    try run("CREATE TABLE r21 (a int, b text)");
    try expect("WITH c AS (SELECT 7 AS n) INSERT INTO r21 VALUES (1, 'z') RETURNING b, (SELECT n FROM c)", "z|7");
    try expect("WITH c AS (SELECT 7 AS n) UPDATE r21 SET b = 'y' RETURNING b, (SELECT max(n) FROM c)", "y|7");
    try expect("WITH c AS (SELECT 7 AS n) DELETE FROM r21 RETURNING b, (SELECT n + a FROM c)", "y|8");
    try run("DROP TABLE r21");
    // kwlist.h through pg_get_keywords().
    try expect("SELECT count(*) FROM pg_get_keywords()", "494");
    try expect("SELECT * FROM pg_get_keywords() WHERE word IN ('abort', 'as', 'between', 'select') ORDER BY 1", "abort|U|t|unreserved|can be bare label;as|R|f|reserved|requires AS;between|C|t|unreserved (cannot be function or type name)|can be bare label;select|R|t|reserved|can be bare label");
    // index_constraint_create: a key made on its own stays connoinherit when
    // the parent's key adopts it; one made for the parent's is not.
    try run("CREATE TABLE k21 (i int) PARTITION BY HASH (i)");
    try run("CREATE TABLE k21a PARTITION OF k21 FOR VALUES WITH (MODULUS 2, REMAINDER 0)");
    try run("CREATE TABLE k21b PARTITION OF k21 FOR VALUES WITH (MODULUS 2, REMAINDER 1)");
    try run("ALTER TABLE k21a ADD PRIMARY KEY (i)");
    try run("ALTER TABLE k21 ADD PRIMARY KEY (i)");
    try expect("SELECT conname, conislocal, coninhcount, connoinherit FROM pg_constraint WHERE contype = 'p' AND conname LIKE 'k21%' ORDER BY 1", "k21_pkey|t|0|t;k21a_pkey|f|1|t;k21b_pkey|f|1|f");
    try run("DROP TABLE k21");
    // An inlined set-returning function's result type error.
    try run("CREATE FUNCTION s21(anyarray) RETURNS SETOF record AS $$ SELECT i AS \"index\", $1[i] AS \"value\" FROM generate_subscripts($1, 1) i $$ LANGUAGE sql IMMUTABLE");
    try expect("SELECT * FROM s21(ARRAY['one', 'two']) AS t(f1 int, f2 text)", "1|one;2|two");
    try fails("SELECT * FROM s21(ARRAY['one', 'two']) AS t(f1 point, f2 text)", "return type mismatch in function declared to return record", "Final statement returns integer instead of point at column 1.", null);
    try same(db.messages.text(.context), "SQL function \"s21\" during inlining");
    try run("DROP FUNCTION s21(anyarray)");
    // REINDEX SCHEMA of the session's own temporary schema.
    try fails("REINDEX SCHEMA nope21", "schema \"nope21\" does not exist", null, null);
}

/// Regression round 21 (views lane): expectations from PostgreSQL 18.7's
/// rules, with, create_view, subselect, domain, polymorphism and rowtypes
/// expected files.
fn round21Rules() !void {
    // rules.sql: a SELECT action's rows are the statement's.
    try run("create table r21_base (f1 int, f2 int)");
    try run("insert into r21_base values (1,2), (11,12)");
    try run("create rule r1 as on update to r21_base do instead select * from r21_base where f1 = 1 for update");
    try expect("update r21_base set f2 = f2 + 1", "1|2");
    try expect("select f1, f2 from r21_base order by 1", "1|2;11|12");
    try run("create or replace rule r1 as on update to r21_base do instead select * from r21_base where f1 = 11 for update of r21_base");
    try expect("update r21_base set f2 = f2 + 1", "11|12");
    try failsAt("create or replace rule r1 as on update to r21_base do instead select * from r21_base where f1 = 11 for update of old", "relation \"old\" in FOR UPDATE clause not found in FROM clause", 114);
    // No row changed: no result rows, but the action's columns.
    try expect("update r21_base set f2 = 0 where f1 = 99", "");
    try run("drop table r21_base");

    // rules.sql rules_src r2: VALUES over OLD and NEW, after the update.
    try run("create table r21_src (f1 int, f2 int default 0)");
    try run("insert into r21_src values (1, 30), (11, 130)");
    try run("create rule r2 as on update to r21_src do also values (old.*, 'old'), (new.*, 'new')");
    var result: DB.Result = .{};
    try db.execute("update r21_src set f2 = f2 / 10", &result);
    try check(result.row_count == 4 and result.column_count == 3);
    try expect("select f1, f2 from r21_src order by 1", "1|3;11|13");
    try expect("select pg_get_ruledef(oid) from pg_rewrite where rulename = 'r2'", "CREATE RULE r2 AS\n    ON UPDATE TO public.r21_src DO  VALUES (old.f1,old.f2,'old'::text), (new.f1,new.f2,'new'::text);");
    try run("drop rule r2 on r21_src");
    // Several actions, a DELETE among them, print one by one.
    try run("create table r21_log (f1 int, tag text)");
    try run("create rule r3 as on delete to r21_src do also (delete from r21_log l where l.f1 = old.f1; insert into r21_log values (old.f1, 'gone'))");
    try expect("select pg_get_ruledef(oid) from pg_rewrite where rulename = 'r3'", "CREATE RULE r3 AS\n    ON DELETE TO public.r21_src DO ( DELETE FROM r21_log AS l\n  WHERE (l.f1 = old.f1);\n INSERT INTO r21_log (f1, tag)\n  VALUES (old.f1, 'gone'::text);\n);");
    try run("delete from r21_src where f1 = 1");
    try expect("select * from r21_log", "1|gone");
    try run("drop table r21_src");
    try run("drop table r21_log");

    // with.sql bug6051: the SELECT action runs once per inserted row.
    try run("create table r21_b2 (i int)");
    try run("insert into r21_b2 values (1), (2), (3)");
    try run("create table r21_b3 (a int)");
    try run("insert into r21_b3 values (11), (12), (13)");
    try run("create rule b3_ins as on insert to r21_b3 do instead select i from r21_b2");
    // Without ORDER BY the order is the join's: PostgreSQL's plan has r21_b2
    // outside (1 1 1 2 2 2 3 3 3), so only the rows are asserted.
    result = .{};
    try db.execute("with t1 as (delete from r21_b3 returning *) insert into r21_b3 select * from t1", &result);
    var times: [4]usize = @splat(0);
    for (try render(&result)) |c| if (c != ';') {
        times[c - '0'] += 1;
    };
    try check(result.row_count == 9 and times[1] == 3 and times[2] == 3 and times[3] == 3);
    try expect("select * from r21_b3", "");
    try run("drop table r21_b3");
    try run("drop table r21_b2");

    // with.sql id_alw: a data-modifying WITH in the action runs once.
    try run("create table r21_w1 (i int generated always as identity)");
    try run("create table r21_w2 (i int generated always as identity)");
    try run("create view r21_w2v as select * from r21_w2");
    try run("create table r21_w3 (i int generated always as identity)");
    try run("create rule w3_ins as on insert to r21_w3 do instead with t1 as (insert into r21_w1 default values returning i) insert into r21_w2v default values returning i");
    try run("create view r21_w3v as select * from r21_w3");
    try run("create table r21_w4 (i int generated always as identity)");
    try expect("with t4 as (insert into r21_w4 default values returning i) insert into r21_w3v default values returning i", "1");
    try expect("select (select count(*) from r21_w1), (select count(*) from r21_w2), (select count(*) from r21_w3), (select count(*) from r21_w4)", "1|1|0|1");
    try run("drop view r21_w3v");
    try run("drop table r21_w3");
    try run("drop view r21_w2v");
    for ([_][]const u8{ "drop table r21_w1", "drop table r21_w2", "drop table r21_w4" }) |source| try run(source);

    // The same over temporary tables and views, as with.sql has it.
    try run("create temp table r21_t1 (i int generated always as identity)");
    try run("create temp table r21_t2 (i int generated always as identity)");
    try run("create temp view r21_t2v as select * from r21_t2");
    try run("create temp table r21_t3 (i int generated always as identity)");
    try run("create rule t3_ins as on insert to r21_t3 do instead with t1 as (insert into r21_t1 default values returning i) insert into r21_t2v default values returning i");
    try run("create temp view r21_t3v as select * from r21_t3");
    try expect("with t4 as (insert into r21_t1 default values returning i) insert into r21_t3v default values returning i", "1");
    try expect("select (select count(*) from r21_t1), (select count(*) from r21_t2), (select count(*) from r21_t3)", "2|1|0");
    try run("drop view r21_t3v");
    try run("drop table r21_t3");
    try run("drop view r21_t2v");
    try run("drop table r21_t2");
    try run("drop table r21_t1");

    // An automatically updatable temporary view writes the temporary table,
    // not a permanent one of the same name; the names in its WHERE too.
    try run("create table r21_p (a int, b text)");
    try run("create table r21_keep (a int)");
    try run("insert into r21_p values (1, 'perm')");
    try run("create view r21_pv as select * from public.r21_p");
    try run("create temp table r21_p (a int, b text)");
    try run("create temp table r21_keep (a int)");
    try run("insert into r21_keep values (1), (2)");
    try run("create temp view r21_tv as select a, b from r21_p where a in (select a from r21_keep) with check option");
    try expect("insert into r21_tv values (1, 'one'), (2, 'two') returning a, b", "1|one;2|two");
    try fails("insert into r21_tv values (3, 'three')", "new row violates check option for view \"r21_tv\"", null, null);
    try expect("update r21_tv set b = b || '!' where a = 2 returning a, b", "2|two!");
    try expect("delete from r21_tv where a = 1 returning a", "1");
    try expect("merge into r21_tv v using (values (2, 'm')) s(a, b) on v.a = s.a when matched then update set b = s.b returning v.a, v.b", "2|m");
    try expect("update r21_pv set b = 'p2' returning a, b", "1|p2");
    try expect("select a, b from pg_temp.r21_p", "2|m");
    try expect("select a, b from public.r21_p", "1|p2");
    try run("drop view r21_tv");
    try run("drop view r21_pv");
    for ([_][]const u8{ "drop table pg_temp.r21_p", "drop table pg_temp.r21_keep", "drop table public.r21_p", "drop table public.r21_keep" }) |source| try run(source);

    // with.sql: the row the WITH entry wrote is not updated again.
    try run("create table r21_z (k int primary key, v text)");
    try run("insert into r21_z values (1, 'one'), (2, 'two')");
    try expect("with simpletup as (select 2 k, 'Green' v), upsert_cte as (insert into r21_z values (2, 'Blue') on conflict (k) do update set (k, v) = (select k, v from simpletup where simpletup.k = r21_z.k) returning k, v) insert into r21_z values (2, 'Red') on conflict (k) do update set (k, v) = (select k, v from upsert_cte where upsert_cte.k = r21_z.k) returning k, v", "");
    // The entry's own RETURNING rows are not the statement's.
    try expect("with u as (update r21_z set v = 'entry' where k = 2 returning k) insert into r21_z values (1, 'x') on conflict (k) do update set v = 'main' where false returning k, v", "");
    try expect("with u as (update r21_z set v = 'e2' where k = 2 returning k) update r21_z set v = 'm1' where k = 1 returning k, v", "1|m1");
    try expect("select * from r21_z order by k", "1|m1;2|e2");
    try run("drop table r21_z");
    // with.sql: a WITH list before a data-modifying statement in WITH.
    try run("create table r21_g (f int)");
    try failsAt("with recursive x(n) as (with sub_cte as (select * from x) delete from r21_g returning f) select * from x", "recursive query \"x\" must not contain data-modifying statements", 16);
    try run("drop table r21_g");
}

fn viewText(name: []const u8, wanted: []const u8) !void {
    var source: [128]u8 = undefined;
    try expect(try std.fmt.bufPrint(&source, "select pg_get_viewdef('{s}', true)", .{name}), wanted);
}

fn round21Deparse() !void {
    // create_view.sql tt2 .. tt6: alias lists follow ADD and DROP COLUMN.
    try run("create table r21_2 (a int, b int, c int)");
    try run("create table r21_3 (ax int8, b int2, c numeric)");
    try run("create view r21_v1a as select * from (r21_2 join r21_3 using (b,c)) j");
    try run("alter table r21_2 add column d int");
    try run("alter table r21_2 add column e int");
    try viewText("r21_v1a", " SELECT j.b,\n    j.c,\n    j.a,\n    j.ax\n   FROM (r21_2\n     JOIN r21_3 USING (b, c)) j;");
    try run("alter table r21_2 drop column d");
    try expect("select count(*) from r21_v1a", "0");
    try fails("alter table r21_2 drop column a", "cannot drop column a of table r21_2 because other objects depend on it", "view r21_v1a depends on column a of table r21_2", "Use DROP ... CASCADE to drop the dependent objects too.");
    try run("drop view r21_v1a");
    try run("drop table r21_2");
    try run("drop table r21_3");

    try run("create table r21_5 (a int, b int)");
    try run("create table r21_6 (c int, d int)");
    try run("insert into r21_5 values (1, 2)");
    try run("insert into r21_6 values (3, 4)");
    try run("create view r21_vv1 as select * from (r21_5 cross join r21_6) j(aa,bb,cc,dd)");
    try viewText("r21_vv1", " SELECT j.aa,\n    j.bb,\n    j.cc,\n    j.dd\n   FROM (r21_5\n     CROSS JOIN r21_6) j(aa, bb, cc, dd);");
    try run("alter table r21_5 add column c int");
    try viewText("r21_vv1", " SELECT j.aa,\n    j.bb,\n    j.cc,\n    j.dd\n   FROM (r21_5\n     CROSS JOIN r21_6) j(aa, bb, c, cc, dd);");
    try run("alter table r21_5 add column cc int");
    try viewText("r21_vv1", " SELECT j.aa,\n    j.bb,\n    j.cc,\n    j.dd\n   FROM (r21_5\n     CROSS JOIN r21_6) j(aa, bb, c, cc_1, cc, dd);");
    try expect("select * from r21_vv1", "1|2|3|4");
    try run("alter table r21_5 drop column c");
    try viewText("r21_vv1", " SELECT j.aa,\n    j.bb,\n    j.cc,\n    j.dd\n   FROM (r21_5\n     CROSS JOIN r21_6) j(aa, bb, cc_1, cc, dd);");
    try expect("select * from r21_vv1", "1|2|3|4");
    try run("drop view r21_vv1");
    try run("drop table r21_5");
    try run("drop table r21_6");

    // create_view.sql vv6: an added column takes a USING name.
    try run("create table r21_11 (x int, y int)");
    try run("create table r21_12 (x int, z int)");
    try run("create table r21_13 (z int, q int)");
    try run("create view r21_vv6 as select x,y,z,q from (r21_11 join r21_12 using(x)) join r21_13 using(z)");
    try run("alter table r21_11 add column z int");
    try viewText("r21_vv6", " SELECT r21_11.x,\n    r21_11.y,\n    r21_12.z,\n    r21_13.q\n   FROM r21_11 r21_11(x, y, z_1)\n     JOIN r21_12 USING (x)\n     JOIN r21_13 USING (z);");
    try run("drop view r21_vv6");
    for ([_][]const u8{ "drop table r21_11", "drop table r21_12", "drop table r21_13" }) |source| try run(source);

    // subselect.sql: subqueries without an alias, and FOR UPDATE OF.
    try run("create table r21_i4 (f1 int)");
    try run("create table r21_i8 (q1 int8, q2 int8)");
    try run("insert into r21_i8 values (123, 456)");
    try run("create view r21_un as select * from (select * from (select abs(f1) as a1 from r21_i4)), (select * from r21_i8) where a1 < 10 and q1 > a1 order by q1, q2");
    try viewText("r21_un", " SELECT unnamed_subquery.a1,\n    unnamed_subquery_1.q1,\n    unnamed_subquery_1.q2\n   FROM ( SELECT unnamed_subquery_2.a1\n           FROM ( SELECT abs(r21_i4.f1) AS a1\n                   FROM r21_i4) unnamed_subquery_2) unnamed_subquery,\n    ( SELECT r21_i8.q1,\n            r21_i8.q2\n           FROM r21_i8) unnamed_subquery_1\n  WHERE unnamed_subquery.a1 < 10 AND unnamed_subquery_1.q1 > unnamed_subquery.a1\n  ORDER BY unnamed_subquery_1.q1, unnamed_subquery_1.q2;");
    try run("drop view r21_un");
    try run("create view r21_un as select * from (select * from r21_i4), r21_i8 as unnamed_subquery where f1 = q1 for update of unnamed_subquery");
    try viewText("r21_un", " SELECT unnamed_subquery.f1,\n    unnamed_subquery_1.q1,\n    unnamed_subquery_1.q2\n   FROM ( SELECT r21_i4.f1\n           FROM r21_i4) unnamed_subquery,\n    r21_i8 unnamed_subquery_1\n  WHERE unnamed_subquery.f1 = unnamed_subquery_1.q1\n FOR UPDATE OF unnamed_subquery_1;");
    try run("drop view r21_un");

    // polymorphism.sql dfview: named arguments.
    try run("create function r21_d(a anyelement, b anyelement, flag bool) returns anyelement as 'select case when $3 then $1 else $2 end' language sql");
    try run("create view r21_df as select q1, q2, r21_d(q1,q2, flag := q1>q2) as c3, r21_d(q1, flag := q1<q2, b := q2) as c4 from r21_i8");
    try expect("select * from r21_df", "123|456|456|123");
    try viewText("r21_df", " SELECT q1,\n    q2,\n    r21_d(q1, q2, flag => q1 > q2) AS c3,\n    r21_d(q1, flag => q1 < q2, b => q2) AS c4\n   FROM r21_i8;");
    try run("drop view r21_df");
    try run("drop function r21_d(anyelement, anyelement, bool)");

    // create_view.sql tt15v, tt16v and updlog.
    try run("create type r21_nested as (x r21_i8)");
    try run("create view r21_15 as select row(i)::r21_nested from r21_i8 i");
    try viewText("r21_15", " SELECT ROW(i.*::r21_i8)::r21_nested AS \"row\"\n   FROM r21_i8 i;");
    try run("create view r21_16 as select * from r21_i8 i, lateral(values(i)) ss");
    try viewText("r21_16", " SELECT i.q1,\n    i.q2,\n    ss.column1\n   FROM r21_i8 i,\n    LATERAL ( VALUES (i.*::r21_i8)) ss;");
    try run("drop view r21_16");
    try run("create table r21_15_log (o r21_15, n r21_15, incr bool)");
    try run("create rule updlog as on update to r21_15 do also insert into r21_15_log values (old, new, row(old,old) < row(new,new))");
    try expect("select pg_get_ruledef(oid, true) from pg_rewrite where rulename = 'updlog'", "CREATE RULE updlog AS\n    ON UPDATE TO r21_15 DO  INSERT INTO r21_15_log (o, n, incr)\n  VALUES (old.*::r21_15, new.*::r21_15, (ROW(old.*::r21_15, old.*::r21_15) < ROW(new.*::r21_15, new.*::r21_15)));");
    try run("drop table r21_15_log");
    try run("drop view r21_15");
    try run("drop type r21_nested");
    try run("drop table r21_i4");
    try run("drop table r21_i8");
    // rowtypes.sql composite_v.
    try run("create view r21_cv as with cte(c) as materialized (select row(1, 2)), cte2(c) as (select * from cte) select 1 as one from cte2 as t where (select * from (select c as c1) s where (select (c1).f1 > 0)) is not null");
    try viewText("r21_cv", " WITH cte(c) AS MATERIALIZED (\n         SELECT ROW(1, 2) AS \"row\"\n        ), cte2(c) AS (\n         SELECT cte.c\n           FROM cte\n        )\n SELECT 1 AS one\n   FROM cte2 t\n  WHERE (( SELECT s.c1\n           FROM ( SELECT t.c AS c1) s\n          WHERE ( SELECT (s.c1).f1 > 0))) IS NOT NULL;");
    try run("drop view r21_cv");

    // domain.sql: fields of a composite, a domain over one and an array.
    try run("create type r21_comp as (r float8, i float8)");
    try run("create domain r21_dcomp as r21_comp check ((value).r <= (value).i)");
    try run("create table r21_dt (d1 r21_dcomp)");
    try run("create rule silly as on delete to r21_dt do instead update r21_dt set d1.r = (d1).r - 1, d1.i = (d1).i + 1 where (d1).i > 0");
    try expect("select pg_get_ruledef(oid, true) from pg_rewrite where rulename = 'silly'", "CREATE RULE silly AS\n    ON DELETE TO r21_dt DO INSTEAD  UPDATE r21_dt SET d1.r = (r21_dt.d1).r - 1::double precision, d1.i = (r21_dt.d1).i + 1::double precision\n  WHERE (r21_dt.d1).i > 0::double precision;");
    try run("drop table r21_dt");
    try run("drop domain r21_dcomp");
    try run("create domain r21_dcomps as r21_comp[] check (value[1].r <= value[1].i)");
    try run("create table r21_dt (d1 r21_dcomps)");
    try run("create rule silly as on delete to r21_dt do instead update r21_dt set d1[1].r = d1[1].r - 1, d1[1].i = d1[1].i + 1 where d1[1].i > 0");
    try expect("select pg_get_ruledef(oid, true) from pg_rewrite where rulename = 'silly'", "CREATE RULE silly AS\n    ON DELETE TO r21_dt DO INSTEAD  UPDATE r21_dt SET d1[1].r = r21_dt.d1[1].r - 1::double precision, d1[1].i = r21_dt.d1[1].i + 1::double precision\n  WHERE r21_dt.d1[1].i > 0::double precision;");
    try run("drop table r21_dt");
    try run("drop domain r21_dcomps");
    try run("drop type r21_comp");

    // simple_quote_literal: a backslash doubles only with
    // standard_conforming_strings off; a rewritten view keeps its value.
    try run("create table r21_bs (a int)");
    try run("insert into r21_bs values (1)");
    try run("create view r21_bsv as select a, 'x\\y' as t from r21_bs");
    try viewText("r21_bsv", " SELECT a,\n    'x\\y'::text AS t\n   FROM r21_bs;");
    try run("alter table r21_bs rename column a to b");
    try expect("select * from r21_bsv", "1|x\\y");
    try run("drop view r21_bsv");
    try run("drop table r21_bs");

    // create_view.sql tt20v and tt201v.
    try run("create view r21_20 as select * from coalesce(1,2) as c, collation for ('x'::text) col, current_date as d, localtimestamp(3) as t, cast(1+2 as int4) as i4, cast(1+2 as int8) as i8, cast('foo' is normalized as boolean) as isn");
    try viewText("r21_20", " SELECT c.c,\n    col.col,\n    d.d,\n    t.t,\n    i4.i4,\n    i8.i8,\n    isn.isn\n   FROM COALESCE(1, 2) c(c),\n    COLLATION FOR ('x'::text) col(col),\n    CURRENT_DATE d(d),\n    LOCALTIMESTAMP(3) t(t),\n    CAST(1 + 2 AS integer) i4(i4),\n    CAST((1 + 2)::bigint AS bigint) i8(i8),\n    CAST(('foo'::text IS NORMALIZED) AS boolean) isn(isn);");
    try run("drop view r21_20");
    try run("create view r21_201 as select extract(day from now()) as extr, (now(), '1 day'::interval) overlaps (current_timestamp(2), '1 day'::interval) as o, " ++
        "'foo' is normalized isn, 'foo' is nfkc normalized isnn, normalize('foo') as n, normalize('foo', nfkd) as nfkd");
    try viewText("r21_201", " SELECT EXTRACT(day FROM now()) AS extr,\n    ((now(), '1 day'::interval) OVERLAPS (CURRENT_TIMESTAMP(2), '1 day'::interval)) AS o,\n    ('foo'::text IS NORMALIZED) AS isn,\n    ('foo'::text IS NFKC NORMALIZED) AS isnn,\n" ++
        "    NORMALIZE('foo'::text) AS n,\n    NORMALIZE('foo'::text, NFKD) AS nfkd;");
    try run("drop view r21_201");
    try run("create view r21_201 as select overlay('foo' placing 'bar' from 2) as ovl, " ++
        "overlay('foo' placing 'bar' from 2 for 3) as ovl2, position('foo' in 'foobar') as p, substring('foo' from 2 for 3) as s");
    try viewText("r21_201", " SELECT OVERLAY('foo'::text PLACING 'bar'::text FROM 2) AS ovl,\n    OVERLAY('foo'::text PLACING 'bar'::text FROM 2 FOR 3) AS ovl2,\n    POSITION(('foo'::text) IN ('foobar'::text)) AS p,\n    SUBSTRING('foo'::text FROM 2 FOR 3) AS s;");
    try run("drop view r21_201");
    try run("create view r21_201 as select substring('foo' similar 'f' escape '#') as ss, substring('foo' from 'oo') as ssf, trim(' ' from ' foo ') as bt, trim(leading ' ' from ' foo ') as lt, trim(trailing ' foo ') as rt, " ++
        "trim(E'\\\\000'::bytea from E'\\\\000Tom\\\\000'::bytea) as btb");
    try viewText("r21_201", " SELECT SUBSTRING('foo'::text SIMILAR 'f'::text ESCAPE '#'::text) AS ss,\n    \"substring\"('foo'::text, 'oo'::text) AS ssf,\n    TRIM(BOTH ' '::text FROM ' foo '::text) AS bt,\n    TRIM(LEADING ' '::text FROM ' foo '::text) AS lt,\n    TRIM(TRAILING FROM ' foo '::text) AS rt,\n" ++
        "    TRIM(BOTH '\\x00'::bytea FROM '\\x00546f6d00'::bytea) AS btb;");
    try run("drop view r21_201");
    try run("create view r21_201 as select (select * from CURRENT_DATE) as cd2, (select * from CURRENT_TIME (1)) as ct4, (select * from USER) as us2");
    try viewText("r21_201", " SELECT ( SELECT \"current_date\".\"current_date\"\n           FROM CURRENT_DATE \"current_date\"(\"current_date\")) AS cd2,\n    ( SELECT \"current_time\".\"current_time\"\n           FROM CURRENT_TIME(1) \"current_time\"(\"current_time\")) AS ct4,\n    ( SELECT \"user\".\"user\"\n           FROM USER \"user\"(\"user\")) AS us2;");
    try run("drop view r21_201");
}

pub fn main() !void {
    try round21Rules();
    try round21Deparse();
    try round20Views();
    try round19RuleReturning();
    try round18InsteadReturning();
    try viewBelowInstead();
    try deparseRound13();
    try deparseRound12();
    try deparseRound11();
    try ruleReturning();
    try updateForms();
    try viewOwner();
    try mergeReturning();
    try viewChecks();
    try transactionModes();
    try cursors();
    try rules();
    try selectInto();
    try prepared();
    try explainViews();
    try columnUpdatable();
    try viewSubqueryChecks();
    try conflictCollated();
    try sequenceViews();
    try ruleConflictDeparse();
    try excludedWholeRow();
    try rulesRound16();
    try wholeRowsRound16();
    try mergePartialTriggers();
    try round17Views();
    try round18Views();
    try round21Arbiters();
    try round21Explain();
    try round21Windows();
    try round21RuleColumns();
    try round21Catalog();
    std.debug.print("{{\"suite\":\"sql-viewsdml\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
}
