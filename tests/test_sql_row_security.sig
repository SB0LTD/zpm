//! Row security, schema names and maintenance (round 20, security lane):
//! policy subqueries of INSERT / UPDATE / DELETE / MERGE read their tables
//! with the querying role's privileges and row security, a WITH name never
//! hides what a stored text names, ALTER SCHEMA RENAME carries every stored
//! text along, index expressions run over the rows under the safe search
//! path as the table's owner, and DROP OWNED takes a role's operators.
//! Expected values follow PostgreSQL 18.7 (rowsecurity.sql, namespace.sql,
//! privileges.sql). Every committed record is applied to a replica. The
//! assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 16, .columns = 16, .rows_per_table = 32, .result_rows = 128, .work_rows = 256, .name_bytes = 63, .text_bytes = 512, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .schemas = 6, .sequences = 6, .expr_nodes = 2048, .relations = 8, .subqueries = 32, .ctes = 8, .routines = 16, .triggers = 8, .rules = 8, .catalog_objects = 96 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var records_applied: usize = 0;
var text_buffer: [16384]u8 = undefined;

const Notices = struct {
    text: [1024]u8 = undefined,
    len: usize = 0,
};
var notices: Notices = .{};

fn noticeSink(_: ?*anyopaque, _: []const u8, message: []const u8) void {
    if (notices.len != 0 and notices.len < notices.text.len) {
        notices.text[notices.len] = ';';
        notices.len += 1;
    }
    const take = @min(message.len, notices.text.len - notices.len);
    @memcpy(notices.text[notices.len..][0..take], message[0..take]);
    notices.len += take;
}

fn noShow(_: ?*anyopaque, _: []const u8, _: []u8) ?usize {
    return null;
}

fn noSet(_: ?*anyopaque, _: []const u8, _: []const u8, _: bool, _: bool) sql.Error!bool {
    return false;
}

/// The statement completes and sends exactly these notices.
fn notes(source: []const u8, wanted: []const u8) !void {
    notices.len = 0;
    try run(source);
    try same(notices.text[0..notices.len], wanted);
}

/// The query answers the same on the primary and the replica.
fn both(source: []const u8, wanted: []const u8) !void {
    try expect(source, wanted);
    const role = currentRole();
    forceRole(0);
    defer forceRole(role);
    try same(try query(&replica, source), wanted);
}

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("row-security contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.RowSecurityContractFailed;
    }
}

fn same(got: []const u8, wanted: []const u8) !void {
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("  got  {s}\n  want {s}\n", .{ got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn queryOn(target: anytype, source: []const u8) ![]const u8 {
    var result: @TypeOf(target.*).Result = .{};
    target.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return renderResult(@TypeOf(target.*), &result);
}

fn renderResult(comptime T: type, result: *const T.Result) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [T.Io.format_bytes]u8 = undefined;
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
            const text = if (cell.* == .null_value) "NULL" else try T.Io.format(cell, false, T.Result.default_session, &cell_buffer);
            @memcpy(text_buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return text_buffer[0..at];
}

fn query(target: *DB, source: []const u8) ![]const u8 {
    return queryOn(target, source);
}

fn expect(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
}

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

fn failsMessage(source: []const u8, wanted: anyerror, message: []const u8) !void {
    var result: DB.Result = .{};
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
        const got = if (db.errorReport(err)) |report| report.text(.message) else "";
        try same(got, message);
    }
}

fn fails(source: []const u8, wanted: anyerror) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
    try check(used == 0 and db.usage().transactions == 0 and db.usage().pending_versions == 0);
}

fn as(name: []const u8) !void {
    var source_buffer: [96]u8 = undefined;
    const source = if (std.mem.eql(u8, name, "ramsql")) "RESET ROLE" else try std.fmt.bufPrint(&source_buffer, "SET ROLE {s}", .{name});
    var result: DB.Result = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try check(result.command == .set or result.command == .reset);
}

fn currentRole() u32 {
    return db.default_session_state.values.role;
}

fn forceRole(role: u32) void {
    db.default_session_state.values.role = role;
    db.default_session_state.base.role = role;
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
    return renderResult(DB, &result);
}

fn statementFails(slot: u16, source: []const u8, wanted: anyerror) !void {
    var result: DB.Result = .{};
    if (db.statement(slot, source, &result, .{})) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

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

/// Policies of a DML target read other tables: their own policies apply
/// there, the role needs SELECT, and a cycle is 42P17 (rowsecurity.sql's
/// s1/s2, rec1/rec2).
fn policySubqueries() !void {
    try run("CREATE ROLE rs_a");
    try run("CREATE TABLE doc (id INTEGER, owner TEXT, v INTEGER)");
    try run("CREATE TABLE allow (id INTEGER, who TEXT)");
    try run("INSERT INTO doc VALUES (1, 'a', 10), (2, 'a', 20), (3, 'b', 30)");
    try run("INSERT INTO allow VALUES (1, 'rs_a'), (2, 'other'), (3, 'rs_a')");
    try run("GRANT ALL ON doc TO rs_a");
    try run("ALTER TABLE doc ENABLE ROW LEVEL SECURITY");
    try run("ALTER TABLE allow ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY allow_own ON allow USING (who = current_user)");
    try run("CREATE POLICY doc_p ON doc USING (EXISTS (SELECT 1 FROM allow a WHERE a.id = doc.id)) WITH CHECK (doc.id IN (SELECT id FROM allow))");
    try as("rs_a");
    try failsMessage("UPDATE doc SET v = 0", error.InsufficientPrivilege, "permission denied for table allow");
    try failsMessage("DELETE FROM doc", error.InsufficientPrivilege, "permission denied for table allow");
    try failsMessage("INSERT INTO doc VALUES (1, 'a', 1)", error.InsufficientPrivilege, "permission denied for table allow");
    try as("ramsql");
    try run("GRANT SELECT ON allow TO rs_a");
    try as("rs_a");
    // Row 2 is allowed to another role: the policy's subquery cannot see it.
    try run("UPDATE doc AS d SET v = v + 1");
    try failsMessage("INSERT INTO doc VALUES (2, 'a', 1)", error.InsufficientPrivilege, "new row violates row-level security policy for table \"doc\"");
    try run("INSERT INTO doc VALUES (3, 'a', 1)");
    try failsMessage("UPDATE doc SET id = 2 WHERE id = 1", error.InsufficientPrivilege, "new row violates row-level security policy for table \"doc\"");
    try run("MERGE INTO doc t USING (VALUES (1), (2)) s(id) ON t.id = s.id WHEN MATCHED THEN UPDATE SET v = 100");
    try failsMessage("MERGE INTO doc t USING (VALUES (7)) s(id) ON t.id = s.id WHEN NOT MATCHED THEN INSERT VALUES (s.id, 'x', 0)", error.InsufficientPrivilege, "new row violates row-level security policy for table \"doc\"");
    try run("DELETE FROM doc WHERE v = 1");
    try as("ramsql");
    try both("SELECT id, v FROM doc ORDER BY id, v", "1|100;2|20;3|31");
    // A data-modifying WITH reads its tables under the same rules.
    try as("rs_a");
    try expect("WITH x AS (UPDATE doc SET v = v WHERE id IN (SELECT id FROM allow) RETURNING id) SELECT id FROM x ORDER BY id", "1;3");
    try expect("WITH x AS (INSERT INTO doc SELECT id, 'n', 5 FROM allow RETURNING id) SELECT id FROM x ORDER BY id", "1;3");
    try expect("WITH x AS (DELETE FROM doc USING allow WHERE doc.id = allow.id AND doc.v = 5 RETURNING doc.id) SELECT id FROM x ORDER BY id", "1;3");
    // A WITH name hides no table that a policy names.
    try expect("WITH allow AS (SELECT 2 AS id, 'rs_a'::text AS who) SELECT id FROM doc ORDER BY id", "1;3");
    try expect("WITH allow AS (SELECT 2 AS id) SELECT doc.id, allow.id FROM doc, allow ORDER BY 1", "1|2;3|2");
    try expect("WITH allow AS (SELECT 2 AS id), u AS (UPDATE doc SET v = v RETURNING id) SELECT id FROM u ORDER BY id", "1;3");
    try run("WITH allow AS (SELECT 2 AS id) UPDATE doc SET v = 7 FROM allow WHERE doc.id = allow.id");
    try as("ramsql");
    try expect("SELECT v FROM doc WHERE id = 2", "20");
    // Mutual recursion is found before the missing privilege on the target.
    try run("ALTER POLICY allow_own ON allow USING (id IN (SELECT id FROM doc))");
    try as("rs_a");
    for ([_][]const u8{ "INSERT INTO doc VALUES (1, 'a', 1)", "UPDATE doc SET v = 0", "DELETE FROM doc", "SELECT * FROM doc" }) |source|
        try failsMessage(source, error.InvalidObjectDefinition, "infinite recursion detected in policy for relation \"doc\"");
    try as("ramsql");
    try run("REVOKE ALL ON doc FROM rs_a");
    try as("rs_a");
    try failsMessage("INSERT INTO doc VALUES (1, 'a', 1)", error.InvalidObjectDefinition, "infinite recursion detected in policy for relation \"doc\"");
    try as("ramsql");
    try run("DROP TABLE doc, allow CASCADE");
    try run("DROP ROLE rs_a");
}

/// A policy calling a function outside public keeps that function, and
/// one naming a public table keeps it when a schema earlier on the reader's
/// path has a table of that name.
fn policyNames() !void {
    try run("CREATE ROLE rs_n");
    try run("CREATE SCHEMA pn");
    try run("GRANT ALL ON SCHEMA pn TO rs_n");
    try run("CREATE TABLE gate (id INTEGER)");
    try run("INSERT INTO gate VALUES (1)");
    try run("CREATE TABLE item (id INTEGER)");
    try run("INSERT INTO item VALUES (1), (2)");
    try run("CREATE FUNCTION pn.ok(i INTEGER) RETURNS boolean LANGUAGE plpgsql AS 'BEGIN RETURN i < 10; END'");
    try run("SET search_path = pn, public");
    try run("CREATE POLICY item_p ON item USING (ok(id) AND id IN (SELECT id FROM gate))");
    try run("RESET search_path");
    try run("ALTER TABLE item ENABLE ROW LEVEL SECURITY");
    try run("GRANT SELECT ON item, gate TO rs_n");
    try as("rs_n");
    try run("CREATE TABLE pn.gate AS SELECT 2 AS id");
    try expect("SELECT id FROM item", "1");
    try run("SET search_path = pn, public");
    try expect("SELECT id FROM item", "1");
    try run("RESET search_path");
    try as("ramsql");
    try run("DROP TABLE item, gate");
    try run("DROP SCHEMA pn CASCADE");
    try run("DROP ROLE rs_n");
}

/// A SETOF composite SQL function whose table has one column gives rows of
/// that column (rowsecurity.sql's rls_f).
fn oneColumnComposite() !void {
    try run("CREATE ROLE rs_f");
    try run("CREATE TABLE one (a TEXT)");
    try run("INSERT INTO one VALUES ('x'), ('y')");
    try run("CREATE FUNCTION one_f() RETURNS SETOF one LANGUAGE sql STABLE AS 'SELECT * FROM one'");
    try expect("SELECT a FROM one_f() ORDER BY a", "x;y");
    try expect("SELECT * FROM one_f() f WHERE EXISTS (SELECT 1 FROM one o WHERE o.a = f.a AND o.a <> 'x')", "y");
    try expect("SELECT one_f()::text", "(x);(y)");
    try run("CREATE FUNCTION one_r() RETURNS SETOF one LANGUAGE sql STABLE AS 'SELECT o FROM one o'");
    try expect("SELECT a FROM one_r() ORDER BY a", "x;y");
    try run("GRANT SELECT ON one TO rs_f");
    try run("ALTER TABLE one ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY one_p ON one USING (a = 'y')");
    try as("rs_f");
    try expect("SELECT a FROM one_f()", "y");
    try as("ramsql");
    try run("DROP FUNCTION one_f()");
    try run("DROP FUNCTION one_r()");
    try run("DROP TABLE one");
    try run("DROP ROLE rs_f");
}

/// ON CONFLICT DO UPDATE through a view: the conflicting row meets the
/// policies before the view's WHERE sees it (rowsecurity.sql's
/// leaky_document_view).
fn conflictThroughView() !void {
    try run("CREATE ROLE rs_c");
    try run("CREATE FUNCTION seen(t TEXT) RETURNS boolean LANGUAGE plpgsql AS $$ BEGIN RAISE NOTICE 'seen %', t; RETURN true; END $$");
    try run("CREATE TABLE oc (id INTEGER PRIMARY KEY, v TEXT)");
    try run("INSERT INTO oc VALUES (1, 'mine'), (20, 'secret')");
    try run("ALTER TABLE oc ENABLE ROW LEVEL SECURITY");
    try run("CREATE POLICY oc_s ON oc FOR SELECT USING (true)");
    try run("CREATE POLICY oc_i ON oc FOR INSERT WITH CHECK (true)");
    try run("CREATE POLICY oc_u ON oc FOR UPDATE USING (id < 10)");
    try run("CREATE VIEW oc_v WITH (security_barrier, security_invoker) AS SELECT * FROM oc WHERE seen(v)");
    try run("GRANT ALL ON oc, oc_v TO rs_c");
    try as("rs_c");
    notices.len = 0;
    try failsMessage("INSERT INTO oc_v VALUES (20, 'x') ON CONFLICT (id) DO UPDATE SET v = excluded.v", error.InsufficientPrivilege, "new row violates row-level security policy (USING expression) for table \"oc\"");
    try same(notices.text[0..notices.len], "");
    try notes("INSERT INTO oc_v VALUES (1, 'x') ON CONFLICT (id) DO UPDATE SET v = excluded.v", "seen mine");
    try as("ramsql");
    try both("SELECT id, v FROM oc ORDER BY id", "1|x;20|secret");
    try run("DROP TABLE oc CASCADE");
    try run("DROP FUNCTION seen(TEXT)");
    try run("DROP ROLE rs_c");
}

/// ALTER SCHEMA RENAME (namespace.sql): every stored text follows, undo
/// puts it back, the replica answers the same.
fn schemaRename() !void {
    try run("CREATE SCHEMA ns1 CREATE UNIQUE INDEX abc_a_idx ON abc (a) CREATE VIEW abc_view AS SELECT a+1 AS a, b+1 AS b FROM abc CREATE TABLE abc (a serial, b int UNIQUE)");
    try run("CREATE FUNCTION ns1.twice(i INTEGER) RETURNS integer IMMUTABLE LANGUAGE sql AS 'SELECT i * 2'");
    try run("CREATE FUNCTION ns1.big(i INTEGER) RETURNS boolean IMMUTABLE LANGUAGE plpgsql AS 'BEGIN RETURN i > 100; END'");
    try run("CREATE TABLE plain (n INTEGER DEFAULT ns1.twice(4), CONSTRAINT small CHECK (NOT ns1.big(n)))");
    try run("CREATE INDEX plain_i ON plain (ns1.twice(n)) WHERE NOT ns1.big(n)");
    try run("CREATE POLICY plain_p ON plain USING (ns1.twice(n) > 0)");
    try run("CREATE VIEW plain_v AS SELECT ns1.twice(n) AS m FROM plain WHERE n IN (SELECT a FROM ns1.abc) OR n > 5");
    try run("INSERT INTO ns1.abc DEFAULT VALUES");
    try run("INSERT INTO plain DEFAULT VALUES");
    try failsMessage("ALTER SCHEMA nosuch RENAME TO x", error.UndefinedSchema, "schema \"nosuch\" does not exist");
    try failsMessage("ALTER SCHEMA ns1 RENAME TO public", error.DuplicateSchema, "schema \"public\" already exists");
    try failsMessage("ALTER SCHEMA ns1 RENAME TO pg_x", error.ReservedName, "unacceptable schema name \"pg_x\"");
    try run("CREATE ROLE sr");
    try as("sr");
    try failsMessage("ALTER SCHEMA ns1 RENAME TO ns2", error.InsufficientPrivilege, "must be owner of schema ns1");
    try as("ramsql");
    try run("DROP ROLE sr");
    try expect("SELECT count(*) FROM pg_class WHERE relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'ns1')", "5");

    // Undone: the old name and every text come back.
    const tx = try db.begin();
    try statement(tx, "ALTER SCHEMA ns1 RENAME TO \"New's\"");
    try same(try rows(tx, "SELECT * FROM \"New's\".abc_view"), "2|NULL");
    try same(try rows(tx, "SELECT m FROM plain_v"), "16");
    try db.savepoint(tx, "s");
    try statement(tx, "ALTER SCHEMA \"New's\" RENAME TO ns3");
    try statement(tx, "INSERT INTO ns3.abc DEFAULT VALUES");
    _ = try db.rollbackTo(tx, "s");
    try statement(tx, "INSERT INTO plain DEFAULT VALUES");
    try statement(tx, "INSERT INTO \"New's\".abc DEFAULT VALUES");
    // The name another transaction holds is waited for.
    const other = try db.begin();
    try statementFails(other, "ALTER SCHEMA ns1 RENAME TO ns4", error.WouldBlock);
    db.abort(other);
    db.abort(tx);
    try run("INSERT INTO ns1.abc DEFAULT VALUES");
    try expect("SELECT count(*) FROM ns1.abc", "2");
    try expect("SELECT m FROM plain_v", "16");
    try expect("SELECT pg_get_viewdef('plain_v'::regclass) LIKE '%ns1.twice%'", "t");

    try run("ALTER SCHEMA ns1 RENAME TO ns_renamed");
    try both("SELECT count(*) FROM pg_class WHERE relnamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'ns1')", "0");
    try both("SELECT count(*) FROM ns_renamed.abc_view", "2");
    try both("SELECT m FROM plain_v", "16");
    try both("SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid = 'plain'::regclass", "ns_renamed.twice(4)");
    try both("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'small'", "CHECK ((NOT ns_renamed.big(n)))");
    try both("SELECT pg_get_indexdef('plain_i'::regclass)", "CREATE INDEX plain_i ON public.plain USING btree (ns_renamed.twice(n)) WHERE (NOT ns_renamed.big(n))");
    try both("SELECT qual FROM pg_policies WHERE policyname = 'plain_p'", "(ns_renamed.twice(n) > 0)");
    try both("SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid = 'ns_renamed.abc'::regclass", "nextval('ns_renamed.abc_a_seq'::regclass)");
    try run("INSERT INTO plain DEFAULT VALUES");
    try run("INSERT INTO ns_renamed.abc DEFAULT VALUES");
    try both("SELECT count(*) FROM ns_renamed.abc", "3");
    try failsMessage("CREATE SCHEMA ns_renamed", error.DuplicateSchema, "schema \"ns_renamed\" already exists");
    // The old name is free, and a rename can take it back.
    try run("CREATE SCHEMA ns1");
    try run("DROP SCHEMA ns1");
    try run("DROP VIEW plain_v");
    try run("DROP TABLE plain");
    try run("DROP SCHEMA ns_renamed CASCADE");
    try both("SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'ns%'", "0");
    // The end of namespace.sql's first schema: what goes with it.
    try run("CREATE SCHEMA nd CREATE VIEW abc_view AS SELECT a + 1 AS a FROM abc CREATE TABLE abc (a serial, b int UNIQUE)");
    try run("ALTER SCHEMA nd RENAME TO nd2");
    try notes("DROP SCHEMA nd2 CASCADE", "drop cascades to 2 other objects");
}

/// Index expressions run over the rows, as the table's owner, under
/// pg_catalog, pg_temp (namespace.sql's test_maint_search_path and
/// privileges.sql's sro_ifun).
fn maintenanceSearchPath() !void {
    const path = "current search_path: pg_catalog, pg_temp";
    const two = path ++ ";" ++ path;
    try run("CREATE SCHEMA maint");
    try run("SET search_path = maint");
    try run("CREATE FUNCTION fn(INT) RETURNS INT IMMUTABLE LANGUAGE plpgsql AS $$ BEGIN RAISE NOTICE 'current search_path: %', current_setting('search_path'); RETURN $1; END $$");
    try run("CREATE TABLE test_maint(i INT)");
    try run("INSERT INTO test_maint VALUES (1), (2)");
    try notes("CREATE INDEX test_maint_idx ON maint.test_maint (fn(i))", two);
    try notes("REINDEX TABLE maint.test_maint", two);
    try notes("REINDEX INDEX maint.test_maint_idx", two);
    try notes("ANALYZE maint.test_maint", two);
    try notes("VACUUM FULL maint.test_maint", two);
    try notes("VACUUM maint.test_maint", "");
    try notes("CLUSTER maint.test_maint USING test_maint_idx", two ++ ";" ++ two);
    try expect("SELECT current_setting('search_path')", "maint");
    try run("RESET search_path");
    // Another function of that name on the caller's path is not taken.
    try run("CREATE SCHEMA other");
    try run("CREATE FUNCTION other.fn(INT) RETURNS INT IMMUTABLE LANGUAGE plpgsql AS $$ BEGIN RAISE NOTICE 'other'; RETURN $1; END $$");
    try run("SET search_path = other");
    try notes("ANALYZE maint.test_maint", two);
    try run("RESET search_path");
    try expect("SELECT pg_get_indexdef('maint.test_maint_idx'::regclass)", "CREATE INDEX test_maint_idx ON maint.test_maint USING btree (maint.fn(i))");
    try run("DROP SCHEMA maint CASCADE");
    try run("DROP SCHEMA other CASCADE");
    // The owner runs them, the predicate decides which rows count.
    try run("CREATE ROLE sro");
    try run("CREATE TABLE sro_tab (a INTEGER)");
    try run("ALTER TABLE sro_tab OWNER TO sro");
    try run("INSERT INTO sro_tab VALUES (1), (2), (3)");
    try run("CREATE FUNCTION who(INT) RETURNS INT IMMUTABLE LANGUAGE plpgsql AS $$ BEGIN RAISE NOTICE '% %', current_user, $1; RETURN $1; END $$");
    try notes("CREATE INDEX sro_idx ON sro_tab (who(a)) WHERE a > 1", "sro 2;sro 3");
    try notes("REINDEX TABLE sro_tab", "sro 2;sro 3");
    try expect("SELECT current_user::text", "ramsql");
    // An evaluation error refuses the index.
    try fails("CREATE INDEX ON sro_tab ((1 / (a - 2)))", error.DivisionByZero);
    try expect("SELECT count(*) FROM pg_indexes WHERE tablename = 'sro_tab'", "1");
    // An index function cannot run ANALYZE from ANALYZE (vacuum.sql).
    try run("CREATE FUNCTION do_analyze() RETURNS void VOLATILE LANGUAGE plpgsql AS $$ BEGIN EXECUTE 'ANALYZE public.sro_tab'; END $$");
    try run("CREATE OR REPLACE FUNCTION who(INT) RETURNS INT IMMUTABLE LANGUAGE plpgsql AS $$ BEGIN PERFORM public.do_analyze(); RETURN $1; END $$");
    try failsMessage("ANALYZE sro_tab", error.UnsupportedStatement, "ANALYZE cannot be executed from VACUUM or ANALYZE");
    try run("DROP TABLE sro_tab");
    try run("DROP FUNCTION who(INT)");
    try run("DROP FUNCTION do_analyze()");
    try run("DROP ROLE sro");
}

/// The end of privileges.sql: DROP OWNED BY regress_priv_user1.
fn dropOwned() !void {
    try run("CREATE ROLE own1");
    try run("CREATE ROLE own4");
    try run("GRANT ALL ON SCHEMA public TO own1");
    try run("CREATE FUNCTION leak(integer, integer) RETURNS boolean AS 'int4lt' LANGUAGE internal IMMUTABLE STRICT");
    try run("ALTER FUNCTION leak(integer, integer) OWNER TO own1");
    try as("own1");
    try run("CREATE TABLE atest12 AS SELECT x AS a, 10 - x AS b FROM generate_series(1, 5) x");
    try run("CREATE INDEX ON atest12 (a)");
    try run("CREATE INDEX ON atest12 (abs(a))");
    try run("CREATE OPERATOR <<< (procedure = leak, leftarg = integer, rightarg = integer, restrict = scalarltsel)");
    try run("CREATE VIEW atest12v AS SELECT * FROM atest12 WHERE b <<< 5");
    try run("CREATE VIEW atest12sbv WITH (security_barrier = true) AS SELECT * FROM atest12 WHERE b <<< 5");
    try run("CREATE TABLE mtarget (a INTEGER, b TEXT)");
    try run("GRANT SELECT (a) ON mtarget TO own4");
    try run("GRANT DELETE ON mtarget TO own4");
    try run("CREATE TABLE test6a2 (a INTEGER, b TEXT)");
    try run("CREATE TABLE msource (a INTEGER, b TEXT)");
    try as("ramsql");
    try run("CREATE TYPE priv_testtype1 AS (a INTEGER, b TEXT)");
    try run("CREATE DOMAIN priv_testdomain1 AS INTEGER");
    try as("own1");
    try run("CREATE TABLE test9a (a INTEGER, b INTEGER)");
    try run("ALTER TABLE test9a ADD COLUMN c priv_testdomain1");
    try run("ALTER TABLE test9a ALTER COLUMN b TYPE priv_testdomain1");
    try run("CREATE TYPE test8a AS (a INTEGER, b INTEGER)");
    try run("ALTER TYPE test8a ADD ATTRIBUTE c priv_testdomain1");
    try as("ramsql");
    try run("DROP DOMAIN priv_testdomain1 CASCADE");
    try run("DROP TYPE priv_testtype1 CASCADE");
    try expect("SELECT attname FROM pg_attribute WHERE attrelid = 'test9a'::regclass AND attnum > 0 AND NOT attisdropped", "a");
    try run("ALTER DEFAULT PRIVILEGES FOR ROLE own1 REVOKE USAGE ON TYPES FROM public");
    try run("REVOKE ALL ON SCHEMA public FROM own1");
    // Another role's object over theirs refuses it without CASCADE.
    try run("CREATE VIEW over_v AS SELECT a FROM mtarget");
    try failsMessage("DROP OWNED BY own1", error.DependentObjects, "cannot drop desired object(s) because other objects depend on them");
    try same(db.errorReport(error.DependentObjects).?.text(.detail), "view over_v depends on table mtarget");
    try run("DROP VIEW over_v");
    try run("DROP OWNED BY own1");
    try run("DROP ROLE own1");
    try run("DROP ROLE own4");
    try both("SELECT count(*) FROM pg_operator WHERE oprname = '<<<'", "0");
    try both("SELECT count(*) FROM pg_class WHERE relname LIKE 'atest12%' OR relname IN ('mtarget', 'msource', 'test9a', 'test8a', 'test6a2')", "0");
}

pub fn main() !void {
    db.settings_provider = .{ .context = null, .show = noShow, .set = noSet, .notice = noticeSink };
    try policySubqueries();
    try policyNames();
    try oneColumnComposite();
    try conflictThroughView();
    try schemaRename();
    try maintenanceSearchPath();
    try dropOwned();
    std.debug.print("row security: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}
