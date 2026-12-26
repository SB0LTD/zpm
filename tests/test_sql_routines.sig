//! Routine contracts (conformance lane B11, wave 3): SQL and PL/pgSQL
//! functions, procedures and CALL, DO blocks, triggers (BEFORE / AFTER, ROW
//! / STATEMENT, WHEN, UPDATE OF) and DO [ALSO | INSTEAD] NOTHING rules.
//! Each section checks values (PostgreSQL 18 text output), column names and
//! type OIDs, command tags, exact errors (SQLSTATE through the error name),
//! atomicity after a failure, concurrency where a lock or a pending catalog
//! object decides, work control, and replay: every committed record is
//! applied to a replica that must answer every probe exactly like the
//! primary (committed state = replay(WAL)). Only the four PG.ROUTINE.*
//! programs of postgres18_oracle.json are native-verified; every other
//! expectation is pending native verification (docs/SQL_ROUTINES.md).
//! The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

// work_rows 192: pg_class lists the system catalogs and pg_toast relations
// (round 10), more than rows_per_table's 32 rows per catalog scan.
const DB = sql.Database(.{ .tables = 8, .columns = 12, .rows_per_table = 32, .work_rows = 192, .name_bytes = 32, .text_bytes = 128, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 4, .expr_nodes = 1024, .routines = 16, .triggers = 8, .rules = 4 });
/// Two routine slots and a shallow routine depth.
const Small = sql.Database(.{ .tables = 2, .columns = 4, .rows_per_table = 8, .name_bytes = 32, .text_bytes = 64, .nulls_first_ascending = false, .integer_bits = 32, .routines = 2, .triggers = 1, .rules = 1, .routine_depth = 3, .routine_bytes = 256 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
/// Malformed-WAL target: fixed caller-owned storage, reused between probes.
/// Two automatic DB values made changeRecords alone exceed a 4 MiB stack.
var crafted_replay: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var records_applied: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("routines contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.RoutinesContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
var query_values: [DB.Result.value_bytes]u8 = undefined;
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
    result.bindValueMemory(&query_values);
    target.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(&result);
}

fn expect(source: []const u8, wanted: []const u8) !void {
    try same(try query(&db, source), wanted);
}

/// One column: its name, type OID and the rendered rows.
fn expectColumn(source: []const u8, name: []const u8, oid: u32, wanted: []const u8) !void {
    var result: DB.Result = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try check(result.column_count == 1);
    try same(result.column_names[0].slice(), name);
    try check(sql.typeOid(result.column_types[0]) == oid and result.column_typmods[0] == -1);
    try same(try render(&result), wanted);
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

/// The statement completes with this command tag and affected count.
fn completes(source: []const u8, tag: sql.CommandTag, affected: usize) !void {
    const result = try replicate(source);
    if (result.command != tag or result.affected_rows != affected) std.debug.print("{s}: {s} {d}\n", .{ source, @tagName(result.command), result.affected_rows });
    try check(result.command == tag and result.affected_rows == affected);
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
    const usage = db.usage();
    try check(usage.transactions == 0 and usage.pending_versions == 0 and usage.table_locks == 0);
}

fn fails(source: []const u8, wanted: anyerror) !void {
    try rejects(source, wanted, "SELECT 1", "1");
}

/// `source` fails with `wanted` and PostgreSQL's message and, when given,
/// DETAIL and HINT.
fn failsWith(source: []const u8, wanted: anyerror, message: []const u8, detail: ?[]const u8, hint: ?[]const u8) !void {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
        const report = db.errorReport(err);
        for ([_]?[]const u8{ message, detail, hint }, 0..) |text, field| {
            const want = text orelse continue;
            const got = if (report) |r| switch (field) {
                0 => r.text(.message),
                1 => r.text(.detail),
                else => r.text(.hint),
            } else "";
            if (!std.mem.eql(u8, got, want)) std.debug.print("{s}: field {d} \"{s}\", expected \"{s}\"\n", .{ source, field, got, want });
            try check(std.mem.eql(u8, got, want));
        }
    }
    const usage = db.usage();
    try check(usage.transactions == 0 and usage.pending_versions == 0);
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
        std.debug.print("accepted: {s}\n", .{source});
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

fn resumed(slot: u16, source: []const u8) ![]const u8 {
    var result: DB.Result = .{};
    try db.statement(slot, source, &result, .{ .@"resume" = true });
    return render(&result);
}

fn resumeFails(slot: u16, source: []const u8, wanted: anyerror) !void {
    var result: DB.Result = .{};
    if (db.statement(slot, source, &result, .{ .@"resume" = true })) |_| {
        std.debug.print("resumed: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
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

/// The same statement on the primary and the replica (not replicated)
/// gives the same result: replayed triggers and rules behave alike.
fn sameEffect(source: []const u8) !void {
    var left: DB.Result = .{};
    var right: DB.Result = .{};
    db.execute(source, &left) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    replica.execute(source, &right) catch |err| {
        std.debug.print("replica {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try check(left.command == right.command and left.affected_rows == right.affected_rows);
}

fn reset() void {
    db = .{};
    replica = .{};
}

const proc_probe = "SELECT oid, proname, prokind, prolang, provolatile, proisstrict, pronargs, prorettype, proargtypes FROM pg_proc WHERE pronamespace=2200 ORDER BY oid";
const trigger_probe = "SELECT oid, tgrelid, tgname, tgfoid, tgtype, tgenabled, tgnargs FROM pg_trigger ORDER BY oid";
const rule_probe = "SELECT r.oid, r.rulename, r.ev_type, r.is_instead, p.definition FROM pg_rewrite r JOIN pg_rules p ON p.rulename = r.rulename WHERE p.schemaname <> 'pg_catalog' ORDER BY r.oid";

fn routineDiscovery() !void {
    reset();
    try run("CREATE ROLE routine_owner");
    try run("CREATE ROLE routine_guest");
    // PostgreSQL 15+: CREATE on public is the owner's (B11 wave 6).
    try run("GRANT CREATE ON SCHEMA public TO routine_owner");
    try run("SET ROLE routine_owner");
    try run("CREATE FUNCTION discover_fn(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x + 1'");
    try run("RESET ROLE");
    const owner = "SELECT p.tableoid, l.lanname, r.rolname, p.proacl IS NULL, acldefault('f',p.proowner)::text "
        ++ "FROM pg_proc p JOIN pg_language l ON l.oid=p.prolang JOIN pg_roles r ON r.oid=p.proowner WHERE p.proname='discover_fn'";
    const expected = "1255|sql|routine_owner|t|{=X/routine_owner,routine_owner=X/routine_owner}";
    try expect(owner, expected);
    try run("CREATE OR REPLACE FUNCTION discover_fn(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x + 2'");
    try expect(owner, expected);
    try sameState(&.{owner});
    try rejects("DROP ROLE routine_owner", error.DependentObjects, owner, expected);
    try run("SET ROLE routine_guest");
    try rejects("DROP FUNCTION discover_fn(INT)", error.InsufficientPrivilege, owner, expected);
    try expect("SELECT discover_fn(1)", "3");
    try run("RESET ROLE");
    try run("REVOKE EXECUTE ON FUNCTION public.discover_fn(INT) FROM PUBLIC");
    const acl = "SELECT proacl::text FROM pg_proc WHERE proname='discover_fn'";
    const revoked = "{routine_owner=X/routine_owner}";
    try expect(acl, revoked);
    try run("SET ROLE routine_guest");
    try rejects("SELECT discover_fn(1)", error.InsufficientPrivilege, acl, revoked);
    try rejects("GRANT EXECUTE ON FUNCTION discover_fn(INT) TO PUBLIC", error.InsufficientPrivilege, acl, revoked);
    try run("RESET ROLE");
    try run("SET ROLE routine_owner");
    try run("GRANT EXECUTE ON FUNCTION discover_fn(INT) TO routine_guest");
    try run("RESET ROLE");
    try expect(acl, "{routine_owner=X/routine_owner,routine_guest=X/routine_owner}");
    try sameState(&.{owner, acl});
    try run("SET ROLE routine_guest");
    try expect("SELECT discover_fn(1)", "3");
    try run("RESET ROLE");
    const pending = try db.begin();
    try statement(pending, "REVOKE EXECUTE ON FUNCTION discover_fn(INT) FROM routine_guest");
    try same(try rows(pending, acl), revoked);
    db.abort(pending);
    try expect(acl, "{routine_owner=X/routine_owner,routine_guest=X/routine_owner}");
    try run("DROP FUNCTION discover_fn(INT)");
    try run("REVOKE CREATE ON SCHEMA public FROM routine_owner");
    try run("DROP ROLE routine_owner");
    try run("DROP ROLE routine_guest");
}

// ---- the four oracle programs (PG.ROUTINE.*) --------------------------------

fn base() !void {
    reset();
    try run("CREATE TABLE tdd_a(id INT PRIMARY KEY,g INT,v INT)");
    try run("INSERT INTO tdd_a VALUES(1,1,10),(2,1,20),(3,2,30),(4,2,NULL)");
    try run("CREATE TABLE tdd_b(id INT PRIMARY KEY,v INT)");
    try run("INSERT INTO tdd_b VALUES(1,11),(3,33),(5,55)");
}

fn oraclePrograms() !void {
    try base();
    try completes("CREATE FUNCTION tdd_fn(x INT) RETURNS INT LANGUAGE SQL IMMUTABLE AS 'SELECT x+1'", .create_function, 0);
    try expectColumn("SELECT tdd_fn(2)", "tdd_fn", 23, "3");
    try completes("CREATE PROCEDURE tdd_proc() LANGUAGE SQL AS 'SELECT 1'", .create_procedure, 0);
    try completes("CALL tdd_proc()", .call, 0);
    try completes("DO $$BEGIN NULL; END$$", .do_block, 0);
    try completes("CREATE FUNCTION tdd_trigger_fn() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN NEW.v:=42; RETURN NEW; END$$", .create_function, 0);
    try completes("CREATE TRIGGER tdd_trigger BEFORE INSERT ON tdd_a FOR EACH ROW EXECUTE FUNCTION tdd_trigger_fn()", .create_trigger, 0);
    try completes("INSERT INTO tdd_a VALUES(5,1,1)", .insert, 1);
    try expectColumn("SELECT v FROM tdd_a WHERE id=5", "v", 23, "42");
    try completes("CREATE RULE tdd_rule AS ON DELETE TO tdd_a DO INSTEAD NOTHING", .create_rule, 0);
    try completes("DELETE FROM tdd_a WHERE id=1", .delete, 0);
    try expectColumn("SELECT id FROM tdd_a ORDER BY id", "id", 23, "1;2;3;4;5");
    // tdd_a and tdd_b each take three OIDs (table, key index, key
    // constraint) since constraints share the OID counter (wave 6).
    try expect(proc_probe, "16390|tdd_fn|f|14|i|f|1|23|23;16391|tdd_proc|p|14|v|f|0|2278|;16392|tdd_trigger_fn|f|13002|v|f|0|2279|");
    try expect(trigger_probe, "16393|16384|tdd_trigger|16392|7|O|0");
    try expect("SELECT schemaname, tablename, rulename, definition FROM pg_rules WHERE schemaname <> 'pg_catalog'", "public|tdd_a|tdd_rule|CREATE RULE tdd_rule AS\n    ON DELETE TO public.tdd_a DO INSTEAD NOTHING;");
    try run("REVOKE EXECUTE ON FUNCTION tdd_trigger_fn() FROM PUBLIC");
    try sameState(&.{ proc_probe, trigger_probe, rule_probe, "SELECT id, g, v FROM tdd_a ORDER BY id", "SELECT tdd_fn(41)" });
    // The replica fires the replayed trigger and rule the same way.
    try sameEffect("INSERT INTO tdd_a VALUES(6,1,7)");
    try sameEffect("DELETE FROM tdd_a");
    try same(try query(&replica, "SELECT id, v FROM tdd_a WHERE id = 6"), "6|42");
}

// ---- SQL functions ----------------------------------------------------------

fn sqlFunctions() !void {
    try base();
    try run("CREATE FUNCTION add1(x INT) RETURNS INT LANGUAGE SQL IMMUTABLE AS 'SELECT x+1'");
    try expectColumn("SELECT add1(v) FROM tdd_a ORDER BY id", "add1", 23, "11;21;31;NULL");
    try rejects("SELECT pg_catalog.add1(1)", error.UndefinedFunction, "SELECT add1(1)", "2");
    try expect("SELECT id, add1(add1(id)) FROM tdd_a WHERE add1(g) = 2 ORDER BY id", "1|3;2|4");
    try run("CREATE FUNCTION twice(INT) RETURNS INT LANGUAGE SQL AS 'SELECT $1 * 2'");
    try expectColumn("SELECT twice(21)", "twice", 23, "42");
    try run("CREATE FUNCTION qualified(n INT) RETURNS BIGINT LANGUAGE SQL AS $$SELECT qualified.n + 100$$");
    try expectColumn("SELECT qualified(1)", "qualified", 20, "101");
    // STRICT: a NULL argument is NULL without running the body.
    try run("CREATE FUNCTION seven(x INT) RETURNS INT LANGUAGE SQL STRICT AS 'SELECT 7'");
    try expect("SELECT seven(NULL), seven(1)", "NULL|7");
    try run("CREATE FUNCTION lazy(x INT) RETURNS INT LANGUAGE SQL CALLED ON NULL INPUT AS 'SELECT 7'");
    try expect("SELECT lazy(NULL)", "7");
    // Overloads by argument type; an untyped literal prefers text.
    try run("CREATE FUNCTION over(x INT) RETURNS TEXT LANGUAGE SQL AS 'SELECT ''int'''");
    try run("CREATE FUNCTION over(x TEXT) RETURNS TEXT LANGUAGE SQL AS 'SELECT ''text'''");
    try expect("SELECT over(1), over('a'::text), over('a')", "int|text|text");
    try rejects("SELECT over(1.5)", error.UndefinedFunction, "SELECT add1(1)", "2");
    try fails("SELECT nosuch(1)", error.UndefinedFunction);
    try fails("SELECT add1(1, 2)", error.UndefinedFunction);
    // Assignment-coercible results; the declared type wins.
    try run("CREATE FUNCTION wide() RETURNS NUMERIC LANGUAGE SQL AS 'SELECT 2'");
    try expectColumn("SELECT wide()", "wide", 1700, "2");
    // Definitions are validated at CREATE (check_function_bodies).
    try fails("CREATE FUNCTION add1(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT 1'", error.DuplicateFunction);
    try fails("CREATE FUNCTION bad1() RETURNS INT LANGUAGE SQL AS 'SELECT ''a''::text'", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION bad2() RETURNS INT LANGUAGE SQL AS 'SELECT 1, 2'", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION bad3() RETURNS INT LANGUAGE SQL AS 'SELECT nosuch FROM tdd_a'", error.ColumnNotFound);
    try fails("CREATE FUNCTION bad4() RETURNS INT LANGUAGE SQL AS 'SELECT 1 +'", error.Syntax);
    try fails("CREATE FUNCTION bad5() RETURNS INT AS 'SELECT 1'", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION bad6() RETURNS INT LANGUAGE plperl AS 'return 1'", error.UndefinedObject);
    try fails("CREATE FUNCTION bad7() RETURNS trigger LANGUAGE SQL AS 'SELECT 1'", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION bad8() RETURNS INT LANGUAGE SQL AS 'COMMIT'", error.UnsupportedStatement);
    // Parameter-list rules (B11 wave 4 supports OUT, DEFAULT and VARIADIC).
    try fails("CREATE FUNCTION bad9(OUT x INT) RETURNS TEXT LANGUAGE SQL AS 'SELECT 1'", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION bad10(x INT DEFAULT 1, y INT) RETURNS INT LANGUAGE SQL AS 'SELECT x'", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION bad11(VARIADIC x INT) RETURNS INT LANGUAGE SQL AS 'SELECT 1'", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION bad12() RETURNS INT LANGUAGE SQL STRICT STRICT AS 'SELECT 1'", error.Syntax);
    // OR REPLACE keeps the OID; the result type and names cannot change.
    try expect("SELECT oid FROM pg_proc WHERE proname = 'add1'", "16390");
    try run("CREATE OR REPLACE FUNCTION add1(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x+2'");
    try expect("SELECT add1(2), oid, provolatile FROM pg_proc WHERE proname = 'add1'", "4|16390|v");
    try fails("CREATE OR REPLACE FUNCTION add1(x INT) RETURNS BIGINT LANGUAGE SQL AS 'SELECT 1'", error.InvalidFunctionDefinition);
    try fails("CREATE OR REPLACE FUNCTION add1(y INT) RETURNS INT LANGUAGE SQL AS 'SELECT y'", error.InvalidFunctionDefinition);
    try fails("CREATE OR REPLACE PROCEDURE add1(x INT) LANGUAGE SQL AS 'SELECT 1'", error.WrongObjectType);
    // A query body is inlined (B11 wave 4); writes and several statements
    // run as nested statements (tests/test_sql_nested_stmts.sig).
    try run("CREATE FUNCTION counted() RETURNS BIGINT LANGUAGE SQL AS 'SELECT count(*) FROM tdd_a'");
    try expect("SELECT counted() = (SELECT count(*) FROM tdd_a)", "t");
    // Procedures are CALLed; functions are not.
    try run("CREATE PROCEDURE noop() LANGUAGE SQL AS 'SELECT 1'");
    try fails("SELECT noop()", error.WrongObjectType);
    try fails("CALL add1(1)", error.WrongObjectType);
    try fails("CALL nosuch()", error.UndefinedFunction);
    // DROP by signature or unique name.
    try fails("DROP FUNCTION over", error.AmbiguousFunction);
    try fails("DROP PROCEDURE add1(INT)", error.WrongObjectType);
    try fails("DROP FUNCTION noop()", error.WrongObjectType);
    try fails("DROP FUNCTION nosuch(INT)", error.UndefinedFunction);
    try completes("DROP FUNCTION IF EXISTS nosuch(INT)", .drop_function, 0);
    try completes("DROP FUNCTION over(TEXT)", .drop_function, 0);
    try expect("SELECT over('1')", "int");
    try fails("SELECT over('a')", error.InvalidTextRepresentation);
    try completes("DROP FUNCTION twice", .drop_function, 0);
    try completes("DROP PROCEDURE noop", .drop_procedure, 0);
    try fails("SELECT twice(1)", error.UndefinedFunction);
    try sameState(&.{ proc_probe, "SELECT add1(id), qualified(id), seven(v), over(id) FROM tdd_a ORDER BY id" });
}

// ---- PL/pgSQL functions -------------------------------------------------------

fn plpgsqlFunctions() !void {
    try base();
    try run(
        \\CREATE FUNCTION fact(n INT) RETURNS BIGINT LANGUAGE plpgsql AS $$
        \\DECLARE r BIGINT := 1; i INT;
        \\BEGIN
        \\  IF n < 0 THEN RAISE EXCEPTION 'negative %', n; END IF;
        \\  FOR i IN 1..n LOOP r := r * i; END LOOP;
        \\  RETURN r;
        \\END $$
    );
    try expectColumn("SELECT fact(5)", "fact", 20, "120");
    try expect("SELECT fact(0), fact(1), fact(g) FROM tdd_a ORDER BY id", "1|1|1;1|1|1;1|1|2;1|1|2");
    try fails("SELECT fact(-1)", error.RaiseException);
    try fails("SELECT fact(NULL)", error.NullValueNotAllowed);
    try run(
        \\CREATE FUNCTION classify(x INT) RETURNS TEXT LANGUAGE plpgsql STABLE AS $$
        \\DECLARE s TEXT := '';
        \\BEGIN
        \\  CASE WHEN x IS NULL THEN RETURN 'null';
        \\       WHEN x < 0 THEN s := 'neg';
        \\       ELSE s := 'pos';
        \\  END CASE;
        \\  CASE x WHEN 1, 2 THEN s := s || '-small'; ELSE NULL; END CASE;
        \\  RETURN s;
        \\END $$
    );
    try expect("SELECT classify(1), classify(-5), classify(NULL), classify(9)", "pos-small|neg|null|pos");
    try run(
        \\CREATE FUNCTION loops(n INT) RETURNS INT LANGUAGE plpgsql AS $$
        \\DECLARE total INT := 0; i INT := 0;
        \\BEGIN
        \\  <<outer>> LOOP
        \\    i := i + 1;
        \\    EXIT outer WHEN i > n;
        \\    CONTINUE WHEN i % 2 = 0;
        \\    total := total + i;
        \\  END LOOP outer;
        \\  WHILE total > 10 LOOP total := total - 10; END LOOP;
        \\  FOR i IN REVERSE 10..1 BY 4 LOOP total := total * 10 + i; END LOOP;
        \\  RETURN total;
        \\END $$
    );
    // 1+3+5 = 9, then 10, 6 and 2 (REVERSE ... BY 4): 100, 1006, 10062.
    try expect("SELECT loops(5), loops(7)", "10062|7062");
    try run(
        \\CREATE FUNCTION safe_div(a INT, b INT) RETURNS INT LANGUAGE plpgsql AS $$
        \\BEGIN
        \\  RETURN a / b;
        \\EXCEPTION WHEN division_by_zero THEN RETURN -1;
        \\END $$
    );
    try expect("SELECT safe_div(7, 2), safe_div(1, 0)", "3|-1");
    try run(
        \\CREATE FUNCTION nested(x INT) RETURNS TEXT LANGUAGE plpgsql AS $$
        \\BEGIN
        \\  BEGIN
        \\    PERFORM 1 / x;
        \\    RETURN 'ok';
        \\  EXCEPTION WHEN SQLSTATE '22012' OR raise_exception THEN
        \\    BEGIN RAISE; EXCEPTION WHEN OTHERS THEN RETURN 'caught again'; END;
        \\  END;
        \\END $$
    );
    try expect("SELECT nested(1), nested(0)", "ok|caught again");
    try run("CREATE FUNCTION nr(x INT) RETURNS INT LANGUAGE plpgsql AS $$BEGIN IF x > 0 THEN RETURN x; END IF; END$$");
    try expect("SELECT nr(3)", "3");
    try fails("SELECT nr(-1)", error.FunctionExecutedNoReturn);
    try run("CREATE FUNCTION nn() RETURNS INT LANGUAGE plpgsql AS $$DECLARE k INT NOT NULL := 1; BEGIN k := NULL; RETURN k; END$$");
    try fails("SELECT nn()", error.NullValueNotAllowed);
    try run("CREATE FUNCTION unknown_name() RETURNS INT LANGUAGE plpgsql AS $$BEGIN RETURN zz; END$$");
    try fails("SELECT unknown_name()", error.ColumnNotFound);
    try run("CREATE FUNCTION case_gap(x INT) RETURNS INT LANGUAGE plpgsql AS $$BEGIN CASE x WHEN 1 THEN RETURN 1; END CASE; RETURN 0; END$$");
    try fails("SELECT case_gap(2)", error.CaseNotFound);
    try run("CREATE FUNCTION asserted(x INT) RETURNS INT LANGUAGE plpgsql AS $$BEGIN ASSERT x > 0, 'positive'; RETURN x; END$$");
    try fails("SELECT asserted(0)", error.AssertFailure);
    try run("CREATE FUNCTION raises(x INT) RETURNS INT LANGUAGE plpgsql AS $$BEGIN IF x = 1 THEN RAISE division_by_zero; END IF; RAISE NOTICE 'x is %', x; RAISE EXCEPTION USING ERRCODE = 'unique_violation'; END$$");
    try fails("SELECT raises(1)", error.DivisionByZero);
    try fails("SELECT raises(2)", error.PrimaryKeyViolation);
    // Recursion is bounded by Config.routine_depth (54001).
    try run("CREATE FUNCTION depth(n INT) RETURNS INT LANGUAGE plpgsql AS $$BEGIN IF n <= 0 THEN RETURN 0; END IF; RETURN depth(n - 1) + 1; END$$");
    try expect("SELECT depth(10)", "10");
    try fails("SELECT depth(100)", error.StackDepthExceeded);
    // Statements run nested inside an expression (B11 wave 4); a failing
    // one undoes the whole statement.
    try run("CREATE FUNCTION writes() RETURNS INT LANGUAGE plpgsql AS $$BEGIN INSERT INTO tdd_b VALUES (9, 9); RETURN 1; END$$");
    var wrote = try replicate("SELECT writes()");
    try same(try render(&wrote), "1");
    try rejects("SELECT writes()", error.PrimaryKeyViolation, "SELECT count(*) FROM tdd_b", "4");
    try run("DELETE FROM tdd_b WHERE id = 9");
    // transactions.out (revalidate_bug): ANALYZE in a volatile function,
    // its failure caught by the block's handler.
    try run("CREATE FUNCTION inverse(int) RETURNS float8 LANGUAGE plpgsql VOLATILE AS $$BEGIN ANALYZE tdd_b; RETURN 1::float8/$1; EXCEPTION WHEN division_by_zero THEN RETURN 0; END$$");
    try expect("SELECT inverse(0), inverse(2)", "0|0.5");
    try run("CREATE FUNCTION inverse_stable(int) RETURNS float8 LANGUAGE plpgsql STABLE AS $$BEGIN ANALYZE tdd_b; RETURN 1; END$$");
    try fails("SELECT inverse_stable(1)", error.UnsupportedStatement);
    // Compile errors at CREATE (42601, 22005, 22004, 42704).
    try fails("CREATE FUNCTION e1() RETURNS INT LANGUAGE plpgsql AS $$BEGIN x := ; RETURN 1; END$$", error.Syntax);
    try fails("CREATE FUNCTION e2() RETURNS INT LANGUAGE plpgsql AS $$BEGIN y := 1; RETURN 1; END$$", error.Syntax);
    try fails("CREATE FUNCTION e3() RETURNS INT LANGUAGE plpgsql AS $$DECLARE k CONSTANT INT := 1; BEGIN k := 2; RETURN k; END$$", error.ErrorInAssignment);
    try fails("CREATE FUNCTION e4() RETURNS INT LANGUAGE plpgsql AS $$DECLARE k INT NOT NULL; BEGIN RETURN 1; END$$", error.NullValueNotAllowed);
    try fails("CREATE FUNCTION e5() RETURNS INT LANGUAGE plpgsql AS $$BEGIN RETURN 1; EXCEPTION WHEN no_such_condition THEN RETURN 2; END$$", error.UndefinedObject);
    try fails("CREATE FUNCTION e6() RETURNS INT LANGUAGE plpgsql AS $$BEGIN RAISE NOTICE 'a % b %', 1; RETURN 1; END$$", error.Syntax);
    try fails("CREATE FUNCTION e7() RETURNS INT LANGUAGE plpgsql AS $$BEGIN RETURN 1; END IF; END$$", error.Syntax);
    try fails("CREATE FUNCTION e8() RETURNS INT LANGUAGE plpgsql AS $$BEGIN RETURN; END$$", error.Syntax);
    try fails("CREATE FUNCTION e9(x INT) RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RETURN NEW; END$$", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION e10() RETURNS VOID LANGUAGE plpgsql AS $$BEGIN RETURN 1; END$$", error.TypeMismatch);
    try sameState(&.{ proc_probe, "SELECT fact(id), classify(v), loops(id), safe_div(v, g - 1), depth(id) FROM tdd_a ORDER BY id" });
}

// ---- procedures, CALL and DO --------------------------------------------------

fn proceduresAndDo() !void {
    try base();
    try run("CREATE TABLE u(id INT PRIMARY KEY, sq INT)");
    try run("CREATE PROCEDURE addrow(i INT, w INT) LANGUAGE SQL AS 'INSERT INTO u VALUES (i, w); INSERT INTO u VALUES (i + 100, w)'");
    try completes("CALL addrow(5, 50)", .call, 0);
    try expect("SELECT id, sq FROM u ORDER BY id", "5|50;105|50");
    // A failing statement undoes the whole CALL.
    try run("INSERT INTO u VALUES (106, 0)");
    try rejects("CALL addrow(6, 60)", error.PrimaryKeyViolation, "SELECT id FROM u ORDER BY id", "5;105;106");
    try rejects("CALL addrow('x', 1)", error.InvalidTextRepresentation, "SELECT id FROM u ORDER BY id", "5;105;106");
    try run("DELETE FROM u");
    try run(
        \\CREATE PROCEDURE fill(n INT) LANGUAGE plpgsql AS $$
        \\DECLARE i INT; m INT;
        \\BEGIN
        \\  FOR i IN 1..n LOOP INSERT INTO u VALUES (i, i * i); END LOOP;
        \\  SELECT max(sq) INTO m FROM u;
        \\  INSERT INTO u VALUES (0, m);
        \\END $$
    );
    try completes("CALL fill(3)", .call, 0);
    try expect("SELECT id, sq FROM u ORDER BY id", "0|9;1|1;2|4;3|9");
    try completes("DO $$BEGIN NULL; END$$", .do_block, 0);
    try completes("DO LANGUAGE plpgsql $$DECLARE c INT; BEGIN SELECT count(*) INTO c FROM u; IF c <> 4 THEN RAISE EXCEPTION 'count %', c; END IF; END$$", .do_block, 0);
    // EXCEPTION blocks roll their writes back.
    try run("DO $$BEGIN INSERT INTO u VALUES (50, 1); INSERT INTO u VALUES (50, 2); EXCEPTION WHEN unique_violation THEN INSERT INTO u VALUES (51, 3); END$$");
    try expect("SELECT id, sq FROM u WHERE id >= 50 ORDER BY id", "51|3");
    try rejects("DO $$BEGIN INSERT INTO u VALUES (60, 1); RAISE EXCEPTION 'stop'; END$$", error.RaiseException, "SELECT count(*) FROM u", "5");
    try rejects("DO $$DECLARE x INT; BEGIN SELECT id INTO STRICT x FROM u WHERE id > 1000; END$$", error.NoDataFound, "SELECT count(*) FROM u", "5");
    try rejects("DO $$DECLARE x INT; BEGIN SELECT id INTO STRICT x FROM u; END$$", error.TooManyRows, "SELECT count(*) FROM u", "5");
    try run("DO $$DECLARE x INT := 7; BEGIN SELECT id INTO x FROM u WHERE id > 1000; IF x IS NOT NULL OR FOUND THEN RAISE EXCEPTION 'x %', x; END IF; END$$");
    try run(
        \\DO $$DECLARE n INT; BEGIN
        \\  UPDATE u SET sq = sq + 1 WHERE id < 3;
        \\  GET DIAGNOSTICS n = ROW_COUNT;
        \\  IF NOT FOUND OR n <> 3 THEN RAISE EXCEPTION 'n %', n; END IF;
        \\  INSERT INTO u VALUES (70, 1) RETURNING sq * 10 INTO n;
        \\  INSERT INTO u VALUES (71, n);
        \\END$$
    );
    try expect("SELECT id, sq FROM u ORDER BY id", "0|10;1|2;2|5;3|9;51|3;70|1;71|10");
    // plpgsql variables and columns of the same name are ambiguous (42702).
    try rejects("DO $$DECLARE id INT := 1; BEGIN UPDATE u SET sq = 0 WHERE id = id; END$$", error.AmbiguousColumn, "SELECT sum(sq) FROM u", "40");
    try fails("DO $$BEGIN SELECT 1; END$$", error.Syntax);
    try fails("DO $$BEGIN COMMIT; END$$", error.UnsupportedStatement);
    try fails("DO LANGUAGE sql $$SELECT 1$$", error.UnsupportedStatement);
    try fails("DO LANGUAGE plperl $$1$$", error.UndefinedObject);
    try fails("DO $$BEGIN IF true THEN NULL; END$$", error.Syntax);
    // Nested CALL and DO statements run inside a DO block.
    try run("DO $$BEGIN CALL addrow(200, 1); END$$");
    try expect("SELECT count(*) FROM u WHERE id >= 200", "2");
    try sameState(&.{ proc_probe, "SELECT id, sq FROM u ORDER BY id" });
}

// ---- triggers ---------------------------------------------------------------------

fn triggers() !void {
    reset();
    try run("CREATE TABLE a(id INT PRIMARY KEY, v INT NOT NULL, note TEXT)");
    try run("CREATE FUNCTION set_v() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN IF NEW.v IS NULL THEN NEW.v := 42; END IF; NEW.note := TG_OP || ':' || TG_WHEN || ':' || TG_LEVEL || ':' || TG_TABLE_NAME; RETURN NEW; END$$");
    try fails("SELECT set_v()", error.UnsupportedStatement);
    try completes("CREATE TRIGGER a_bi BEFORE INSERT OR UPDATE ON a FOR EACH ROW EXECUTE FUNCTION set_v()", .create_trigger, 0);
    // NOT NULL is checked after BEFORE ROW triggers.
    try completes("INSERT INTO a(id) VALUES (1)", .insert, 1);
    try expect("SELECT id, v, note FROM a", "1|42|INSERT:BEFORE:ROW:a");
    try completes("UPDATE a SET v = NULL WHERE id = 1", .update, 1);
    try expect("SELECT id, v, note FROM a", "1|42|UPDATE:BEFORE:ROW:a");
    // RETURN NULL skips the row; triggers fire in name order.
    try run("CREATE FUNCTION skip_neg() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN IF NEW.v < 0 THEN RETURN NULL; END IF; RETURN NEW; END$$");
    try run("CREATE TRIGGER a_skip BEFORE INSERT ON a FOR EACH ROW EXECUTE FUNCTION skip_neg()");
    try completes("INSERT INTO a VALUES (2, -5, 'x'), (3, 5, 'y')", .insert, 1);
    try expect("SELECT id, v, note FROM a ORDER BY id", "1|42|UPDATE:BEFORE:ROW:a;3|5|INSERT:BEFORE:ROW:a");
    try run("CREATE FUNCTION keep_one() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN IF OLD.id = 1 THEN RETURN NULL; END IF; RETURN OLD; END$$");
    try run("CREATE TRIGGER a_bd BEFORE DELETE ON a FOR EACH ROW EXECUTE FUNCTION keep_one()");
    try completes("DELETE FROM a", .delete, 1);
    try expect("SELECT id FROM a", "1");
    // AFTER ROW triggers run at statement end; an error undoes the statement.
    try run("CREATE FUNCTION guard() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN IF NEW.v > 100 THEN RAISE EXCEPTION 'too big %', NEW.v; END IF; RETURN NULL; END$$");
    try run("CREATE TRIGGER a_ai AFTER INSERT ON a FOR EACH ROW WHEN (NEW.v > 50) EXECUTE FUNCTION guard()");
    try rejects("INSERT INTO a VALUES (4, 10, ''), (5, 200, '')", error.RaiseException, "SELECT id FROM a ORDER BY id", "1");
    try completes("INSERT INTO a VALUES (6, 60, '')", .insert, 1);
    // UPDATE OF: only when the column is a SET target.
    try run("CREATE FUNCTION bump() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN NEW.note := 'bumped'; RETURN NEW; END$$");
    try run("CREATE TRIGGER a_bu BEFORE UPDATE OF v ON a FOR EACH ROW EXECUTE FUNCTION bump()");
    try completes("UPDATE a SET note = 'n' WHERE id = 6", .update, 1);
    try expect("SELECT note FROM a WHERE id = 6", "UPDATE:BEFORE:ROW:a");
    try completes("UPDATE a SET v = 61 WHERE id = 6", .update, 1);
    try expect("SELECT v, note FROM a WHERE id = 6", "61|bumped");
    // Statement triggers fire even when no row qualifies.
    try run("CREATE FUNCTION refuse() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RAISE EXCEPTION 'refused %', TG_OP; END$$");
    try run("CREATE TABLE b(id INT PRIMARY KEY)");
    try run("INSERT INTO b VALUES (1), (2)");
    try run("CREATE TRIGGER b_bs BEFORE DELETE OR TRUNCATE ON b FOR EACH STATEMENT EXECUTE FUNCTION refuse()");
    try rejects("DELETE FROM b WHERE false", error.RaiseException, "SELECT count(*) FROM b", "2");
    try rejects("TRUNCATE b", error.RaiseException, "SELECT count(*) FROM b", "2");
    try completes("UPDATE b SET id = id + 10", .update, 2);
    try expect(trigger_probe, "16388|16384|a_bi|16387|23|O|0;16390|16384|a_skip|16389|7|O|0;16392|16384|a_bd|16391|11|O|0;16394|16384|a_ai|16393|5|O|0;16396|16384|a_bu|16395|19|O|0;16401|16398|b_bs|16397|42|O|0");
    // Definition errors.
    try fails("CREATE TRIGGER x AFTER INSERT ON a FOR EACH ROW EXECUTE FUNCTION nosuch()", error.UndefinedFunction);
    try run("CREATE FUNCTION plain() RETURNS INT LANGUAGE SQL AS 'SELECT 1'");
    try fails("CREATE TRIGGER x AFTER INSERT ON a FOR EACH ROW EXECUTE FUNCTION plain()", error.InvalidObjectDefinition);
    try fails("CREATE TRIGGER a_bi AFTER INSERT ON a FOR EACH ROW EXECUTE FUNCTION guard()", error.DuplicateObject);
    try fails("CREATE TRIGGER x AFTER INSERT ON a FOR EACH ROW WHEN (OLD.v > 1) EXECUTE FUNCTION guard()", error.InvalidObjectDefinition);
    try fails("CREATE TRIGGER x AFTER DELETE ON a FOR EACH ROW WHEN (NEW.v > 1) EXECUTE FUNCTION guard()", error.InvalidObjectDefinition);
    try fails("CREATE TRIGGER x AFTER INSERT ON a FOR EACH STATEMENT WHEN (NEW.v > 1) EXECUTE FUNCTION guard()", error.InvalidObjectDefinition);
    try fails("CREATE TRIGGER x AFTER INSERT ON a FOR EACH ROW WHEN ((SELECT 1) = 1) EXECUTE FUNCTION guard()", error.UnsupportedStatement);
    try fails("CREATE TRIGGER x AFTER INSERT ON a FOR EACH ROW WHEN (NEW.nosuch > 1) EXECUTE FUNCTION guard()", error.ColumnNotFound);
    try fails("CREATE TRIGGER x BEFORE TRUNCATE ON a FOR EACH ROW EXECUTE FUNCTION guard()", error.UnsupportedStatement);
    try fails("CREATE TRIGGER x AFTER UPDATE OF nosuch ON a FOR EACH ROW EXECUTE FUNCTION guard()", error.ColumnNotFound);
    try fails("CREATE TRIGGER x AFTER INSERT ON nosuch FOR EACH ROW EXECUTE FUNCTION guard()", error.TableNotFound);
    // Tables have no INSTEAD OF triggers (42809).
    try fails("CREATE TRIGGER x INSTEAD OF INSERT ON a FOR EACH ROW EXECUTE FUNCTION guard()", error.WrongObjectType);
    try fails("DROP TRIGGER nosuch ON a", error.UndefinedObject);
    try completes("DROP TRIGGER IF EXISTS nosuch ON a", .drop_trigger, 0);
    // A function used by a trigger needs CASCADE; DROP TABLE takes its triggers.
    try fails("DROP FUNCTION set_v()", error.DependentObjects);
    try completes("DROP FUNCTION set_v() CASCADE", .drop_function, 0);
    try rejects("INSERT INTO a(id) VALUES (7)", error.NotNullViolation, "SELECT count(*) FROM a", "2");
    try completes("CREATE OR REPLACE TRIGGER a_ai AFTER INSERT ON a FOR EACH ROW WHEN (NEW.v > 500) EXECUTE FUNCTION guard()", .create_trigger, 0);
    try completes("INSERT INTO a VALUES (8, 200, '')", .insert, 1);
    try completes("DROP TRIGGER a_skip ON a", .drop_trigger, 0);
    try completes("INSERT INTO a VALUES (9, -1, '')", .insert, 1);
    try sameState(&.{ trigger_probe, proc_probe, "SELECT id, v, note FROM a ORDER BY id", "SELECT id FROM b ORDER BY id" });
    try sameEffect("DELETE FROM a WHERE id < 9");
    try sameEffect("UPDATE a SET v = 7");
    try same(try query(&replica, "SELECT id, v, note FROM a ORDER BY id"), "1|7|bumped;9|7|bumped");
    try completes("DROP TABLE a", .drop_table, 0);
    try expect("SELECT tgname FROM pg_trigger ORDER BY tgname", "b_bs");
    try sameState(&.{ trigger_probe, proc_probe });
    // A bare NEW / OLD is the whole row (PL/pgSQL row variables).
    try run("CREATE TABLE w(id INT, v INT, seen TEXT)");
    try run("CREATE FUNCTION whole() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN NEW.seen := format('%s', CASE WHEN TG_OP = 'UPDATE' THEN format('%s -> %s', OLD, NEW) ELSE format('%s', NEW) END); RETURN NEW; END$$");
    try run("CREATE TRIGGER w_b BEFORE INSERT OR UPDATE ON w FOR EACH ROW EXECUTE FUNCTION whole()");
    try completes("INSERT INTO w VALUES (1, 2, NULL)", .insert, 1);
    try expect("SELECT seen FROM w", "(1,2,)");
    try completes("UPDATE w SET v = 3", .update, 1);
    try expect("SELECT seen FROM w", "(1,2,\"(1,2,)\") -> (1,3,\"(1,2,)\")");
}

// ---- rules ----------------------------------------------------------------------

fn rules() !void {
    reset();
    try run("CREATE TABLE r(id INT PRIMARY KEY, v INT)");
    try run("INSERT INTO r VALUES (1, 10), (2, 20), (3, 30)");
    try completes("CREATE RULE r_protect AS ON DELETE TO r WHERE OLD.id < 3 DO INSTEAD NOTHING", .create_rule, 0);
    try completes("DELETE FROM r", .delete, 1);
    try expect("SELECT id FROM r ORDER BY id", "1;2");
    try run("CREATE RULE r_noins AS ON INSERT TO r DO INSTEAD NOTHING");
    try completes("INSERT INTO r VALUES (9, 9)", .insert, 0);
    try rejects("INSERT INTO r VALUES (9, 9) RETURNING id", error.UnsupportedStatement, "SELECT count(*) FROM r", "2");
    try failsWith("INSERT INTO r VALUES (9, 9) RETURNING id", error.UnsupportedStatement, "cannot perform INSERT RETURNING on relation \"r\"", null, "You need an unconditional ON INSERT DO INSTEAD rule with a RETURNING clause.");
    try run("CREATE RULE r_also AS ON UPDATE TO r DO ALSO NOTHING");
    try completes("UPDATE r SET v = v + 1", .update, 2);
    try expect("SELECT id, v FROM r ORDER BY id", "1|11;2|21");
    try fails("CREATE RULE r_noins AS ON INSERT TO r DO INSTEAD NOTHING", error.DuplicateObject);
    try completes("CREATE OR REPLACE RULE r_noins AS ON INSERT TO r WHERE NEW.v > 100 DO INSTEAD NOTHING", .create_rule, 0);
    try completes("INSERT INTO r VALUES (10, 5), (11, 500)", .insert, 1);
    try fails("CREATE RULE x AS ON INSERT TO r WHERE OLD.id > 1 DO INSTEAD NOTHING", error.InvalidObjectDefinition);
    try fails("CREATE RULE x AS ON DELETE TO r WHERE NEW.id > 1 DO INSTEAD NOTHING", error.InvalidObjectDefinition);
    // Actions run (contract-sql-nested-stmts, contract-sql-viewsdml); a
    // SELECT action cannot lock OLD (transformLockingClause, 42P01).
    try fails("CREATE RULE x AS ON DELETE TO r DO INSTEAD SELECT * FROM r FOR UPDATE OF old", error.TableNotFound);
    // ON SELECT rules belong to views (DefineQueryRewrite, 42809).
    try failsWith("CREATE RULE x AS ON SELECT TO r DO INSTEAD SELECT * FROM r", error.WrongObjectType, "relation \"r\" cannot have ON SELECT rules", "This operation is not supported for tables.", null);
    try failsWith("MERGE INTO r USING (SELECT 1 AS id) s ON r.id = s.id WHEN MATCHED THEN DELETE", error.UnsupportedStatement, "cannot execute MERGE on relation \"r\"", "MERGE is not supported for relations with rules.", null);
    try failsWith("INSERT INTO r VALUES (1, 1) ON CONFLICT DO NOTHING", error.UnsupportedStatement, "INSERT with ON CONFLICT clause cannot be used with table that has INSERT or UPDATE rules", null, null);
    try fails("WITH d AS (DELETE FROM r RETURNING id) SELECT count(*) FROM d", error.UnsupportedStatement);
    try fails("DROP RULE nosuch ON r", error.UndefinedObject);
    // PostgreSQL 18.7's deparsed qualifications (checked natively; catalog
    // lane, wave 6). r's key constraint takes 16386.
    try expect(rule_probe,
        \\16387|r_protect|4|t|CREATE RULE r_protect AS
        \\    ON DELETE TO public.r
        \\   WHERE (old.id < 3) DO INSTEAD NOTHING;;16388|r_noins|3|t|CREATE RULE r_noins AS
        \\    ON INSERT TO public.r
        \\   WHERE (new.v > 100) DO INSTEAD NOTHING;;16389|r_also|2|f|CREATE RULE r_also AS
        \\    ON UPDATE TO public.r DO NOTHING;
    );
    try sameState(&.{ rule_probe, "SELECT id, v FROM r ORDER BY id" });
    try sameEffect("DELETE FROM r");
    // ALTER RULE ... RENAME TO keeps the rule's OID and definition.
    try completes("ALTER RULE r_also ON r RENAME TO r_upd", .alter_rule, 0);
    try expect("SELECT oid, rulename FROM pg_rewrite ORDER BY oid", "16387|r_protect;16388|r_noins;16389|r_upd");
    try failsWith("ALTER RULE nosuch ON r RENAME TO y", error.UndefinedObject, "rule \"nosuch\" for relation \"r\" does not exist", null, null);
    try failsWith("ALTER RULE r_upd ON r RENAME TO r_noins", error.DuplicateObject, "rule \"r_noins\" for relation \"r\" already exists", null, null);
    try failsWith("ALTER RULE r_upd ON r RENAME TO \"_RETURN\"", error.InvalidObjectDefinition, "non-view rule for \"r\" must not be named \"_RETURN\"", null, null);
    try completes("COMMENT ON RULE r_upd ON r IS 'renamed'", .comment, 0);
    try expect("SELECT objoid, description FROM pg_description WHERE classoid = 2618", "16389|renamed");
    try failsWith("COMMENT ON RULE nosuch ON r IS 'x'", error.UndefinedObject, "rule \"nosuch\" for relation \"r\" does not exist", null, null);
    // Postfix ISNULL / NOTNULL.
    try expect("SELECT count(*) FROM r WHERE v NOTNULL", "2");
    try expect("SELECT count(*) FROM r WHERE v ISNULL", "0");
    // A view's ON SELECT rule is the view itself.
    try run("CREATE VIEW rv AS SELECT id FROM r");
    try failsWith("DROP RULE \"_RETURN\" ON rv", error.DependentObjects, "cannot drop rule _RETURN on view rv because view rv requires it", null, "You can drop view rv instead.");
    try failsWith("ALTER RULE \"_RETURN\" ON rv RENAME TO x", error.UnsupportedStatement, "renaming an ON SELECT rule is not allowed", null, null);
    try run("DROP VIEW rv");
    try completes("DROP RULE r_noins ON r", .drop_rule, 0);
    try completes("INSERT INTO r VALUES (12, 500)", .insert, 1);
    try completes("DROP TABLE r", .drop_table, 0);
    try expect("SELECT count(*) FROM pg_rewrite", "0");
    try expect("SELECT count(*) FROM pg_description WHERE classoid = 2618", "0");
    try sameState(&.{rule_probe});
}

// ---- automatically updatable views ------------------------------------------------

fn updatableViews() !void {
    reset();
    try run("CREATE TABLE b(id INT PRIMARY KEY, v INT)");
    try run("INSERT INTO b VALUES (1, 10), (2, -20)");
    try run("CREATE VIEW bv AS SELECT id, v, v * 2 AS w FROM b WHERE v > 0 WITH CHECK OPTION");
    // rewriteTargetView's column and check-option errors.
    try failsWith("INSERT INTO bv(id, w) VALUES (3, 6)", error.UnsupportedStatement, "cannot insert into column \"w\" of view \"bv\"", "View columns that are not columns of their base relation are not updatable.", null);
    try failsWith("UPDATE bv SET w = 1", error.UnsupportedStatement, "cannot update column \"w\" of view \"bv\"", "View columns that are not columns of their base relation are not updatable.", null);
    try failsWith("INSERT INTO bv(id, v) VALUES (3, -1)", error.WithCheckOptionViolation, "new row violates check option for view \"bv\"", "Failing row contains (3, -1).", null);
    // ON CONFLICT through the view: the conflicting row must be visible
    // through it (WCO_VIEW_CONFLICT_CHECK).
    try completes("INSERT INTO bv(id, v) VALUES (1, 5) ON CONFLICT (id) DO UPDATE SET v = excluded.v + bv.v", .insert, 1);
    try expect("SELECT id, v FROM b ORDER BY id", "1|15;2|-20");
    try failsWith("INSERT INTO bv(id, v) VALUES (2, 5) ON CONFLICT (id) DO UPDATE SET v = 7", error.ObjectNotInPrerequisiteState, "conflicting row is not visible through view \"bv\"", null, null);
    try completes("INSERT INTO bv(id, v) VALUES (2, 5) ON CONFLICT (id) DO NOTHING", .insert, 0);
    // MERGE into the view acts on the base table, restricted to the
    // view's rows.
    try completes("MERGE INTO bv USING (VALUES (1, 3), (2, 8), (5, 4)) s(id, v) ON bv.id = s.id WHEN MATCHED THEN UPDATE SET v = s.v WHEN NOT MATCHED AND s.id > 2 THEN INSERT (id, v) VALUES (s.id, s.v)", .merge, 2);
    try expect("SELECT id, v FROM b ORDER BY id", "1|3;2|-20;5|4");
    try failsWith("MERGE INTO bv USING (SELECT 1 AS id) s ON bv.id = s.id WHEN MATCHED THEN UPDATE SET w = 0", error.UnsupportedStatement, "cannot merge into column \"w\" of view \"bv\"", "View columns that are not columns of their base relation are not updatable.", null);
    // Not automatically updatable views name the reason and the remedy.
    try run("CREATE VIEW dv AS SELECT DISTINCT v FROM b");
    try failsWith("DELETE FROM dv", error.ObjectNotInPrerequisiteState, "cannot delete from view \"dv\"", "Views containing DISTINCT are not automatically updatable.", "To enable deleting from the view, provide an INSTEAD OF DELETE trigger or an unconditional ON DELETE DO INSTEAD rule.");
    try failsWith("MERGE INTO dv USING (SELECT 3 AS v) s ON dv.v = s.v WHEN MATCHED THEN DELETE", error.ObjectNotInPrerequisiteState, "cannot delete from view \"dv\"", "Views containing DISTINCT are not automatically updatable.", "To enable deleting from the view using MERGE, provide an INSTEAD OF DELETE trigger.");
    try run("DROP VIEW dv");
    try run("DROP VIEW bv");
    try run("DROP TABLE b");
}

// ---- concurrency -------------------------------------------------------------------

fn concurrency() !void {
    try base();
    // A function another transaction creates is invisible until commit; a
    // concurrent CREATE of the same signature waits, then is 42723.
    const t1 = try db.begin();
    const t2 = try db.begin();
    try statement(t1, "CREATE FUNCTION cf(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x * 3'");
    try same(try rows(t1, "SELECT cf(2)"), "6");
    try statementFails(t2, "SELECT cf(2)", error.UndefinedFunction);
    try parks(t2, "CREATE FUNCTION cf(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x'");
    try commit(t1);
    try resumeFails(t2, "CREATE FUNCTION cf(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x'", error.DuplicateFunction);
    db.abort(t2);
    // DROP is transactional: the old version serves other snapshots.
    const t3 = try db.begin();
    const t4 = try db.begin();
    try statement(t3, "DROP FUNCTION cf(INT)");
    try statementFails(t3, "SELECT cf(1)", error.UndefinedFunction);
    try same(try rows(t4, "SELECT cf(1)"), "3");
    db.abort(t3);
    try same(try rows(t4, "SELECT cf(2)"), "6");
    try commit(t4);
    // CREATE TRIGGER holds AccessExclusive: a writer waits, then fires it.
    try run("CREATE FUNCTION mark() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN NEW.v := -1; RETURN NEW; END$$");
    const t5 = try db.begin();
    const t6 = try db.begin();
    try statement(t5, "CREATE TRIGGER mk BEFORE INSERT ON tdd_b FOR EACH ROW EXECUTE FUNCTION mark()");
    // Another table is not locked.
    try statement(t6, "INSERT INTO tdd_a VALUES (7, 7, 7)");
    try parks(t6, "INSERT INTO tdd_b VALUES (7, 7)");
    try commit(t5);
    _ = try resumed(t6, "INSERT INTO tdd_b VALUES (7, 7)");
    try commit(t6);
    try expect("SELECT id, v FROM tdd_b ORDER BY id", "1|11;3|33;5|55;7|-1");
    // A DO block that must wait undoes its work, parks and runs again.
    try run("CREATE TABLE k(id INT PRIMARY KEY)");
    const t7 = try db.begin();
    const t8 = try db.begin();
    try statement(t7, "UPDATE tdd_a SET v = 1 WHERE id = 1");
    const block = "DO $$BEGIN INSERT INTO k VALUES (1); UPDATE tdd_a SET v = v + 100 WHERE id = 1; END$$";
    try parks(t8, block);
    try same(try rows(t7, "SELECT count(*) FROM k"), "0");
    try commit(t7);
    _ = try resumed(t8, block);
    try same(try rows(t8, "SELECT id FROM k"), "1");
    try commit(t8);
    try expect("SELECT v FROM tdd_a WHERE id = 1", "101");
    try check(db.usage().transactions == 0 and db.usage().pending_versions == 0);
    try sameState(&.{ proc_probe, trigger_probe, "SELECT id, g, v FROM tdd_a ORDER BY id", "SELECT id FROM k", "SELECT cf(id) FROM tdd_b ORDER BY id" });
}

// ---- work control, capacity and durability -----------------------------------------

const Interrupt = struct {
    calls: usize = 0,
    fail_at: usize = 0,
    fn poll(context: ?*anyopaque) sql.Error!void {
        const self: *Interrupt = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.calls >= self.fail_at) return error.QueryCanceled;
    }
};

/// The statement under `control` fails with `wanted` (the work budget or
/// a cancel never reaches an EXCEPTION handler) and changes nothing.
fn limited(control: *sql.ExecutionControl, source: []const u8, wanted: anyerror) !void {
    db.session.control = control;
    var result: DB.Result = .{};
    const outcome = db.execute(source, &result);
    db.session.control = null;
    if (outcome) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
    try expect("SELECT id FROM tdd_b ORDER BY id", "1;3;5");
    const usage = db.usage();
    try check(usage.transactions == 0 and usage.pending_versions == 0 and usage.table_locks == 0);
}

fn workControl() !void {
    try base();
    try run("CREATE FUNCTION spin() RETURNS INT LANGUAGE plpgsql AS $$BEGIN LOOP BEGIN NULL; EXCEPTION WHEN OTHERS THEN NULL; END; END LOOP; END$$");
    var control: sql.ExecutionControl = .{ .max_work = 5000 };
    try limited(&control, "SELECT spin()", error.QueryWorkLimit);
    control = .{ .max_work = 5000 };
    try limited(&control, "DO $$DECLARE x INT := 0; BEGIN INSERT INTO tdd_b VALUES (100, 1); LOOP x := x + 1; END LOOP; END$$", error.QueryWorkLimit);
    var interrupt: Interrupt = .{ .fail_at = 3 };
    control = .{ .poll = Interrupt.poll, .context = &interrupt, .poll_interval = 64 };
    try limited(&control, "DO $$DECLARE i INT := 0; BEGIN INSERT INTO tdd_b VALUES (9, 9); WHILE true LOOP i := i + 1; END LOOP; EXCEPTION WHEN OTHERS THEN NULL; END$$", error.QueryCanceled);
    try check(interrupt.calls == 3);
    // A bounded loop finishes within its budget.
    control = .{ .max_work = 100000 };
    db.session.control = &control;
    var done: DB.Result = .{};
    try db.execute("DO $$DECLARE i INT := 0; BEGIN WHILE i < 100 LOOP i := i + 1; END LOOP; END$$", &done);
    try check(done.command == .do_block and control.used > 100 and control.used < 100000);
    db.session.control = null;
}

var small: Small = .{};

fn capacity() !void {
    small = .{};
    var result: Small.Result = .{};
    try small.execute("CREATE TABLE t(id INT PRIMARY KEY)", &result);
    try small.execute("CREATE FUNCTION f1() RETURNS INT LANGUAGE plpgsql AS $$BEGIN RETURN f2(); END$$", &result);
    try small.execute("CREATE FUNCTION f2() RETURNS INT LANGUAGE plpgsql AS $$BEGIN RETURN 1; END$$", &result);
    if (small.execute("CREATE FUNCTION f3() RETURNS INT LANGUAGE SQL AS 'SELECT 1'", &result)) |_| try check(false) else |err| try check(err == error.TableCapacity);
    try small.execute("SELECT f1()", &result);
    try check(result.row_count == 1 and result.row(0)[0].integer == 1);
    // Replacing needs a free slot for the new version (54000 without one).
    if (small.execute("CREATE OR REPLACE FUNCTION f2() RETURNS INT LANGUAGE plpgsql AS $$BEGIN RETURN 2; END$$", &result)) |_| try check(false) else |err| try check(err == error.TableCapacity);
    try small.execute("DROP FUNCTION f1", &result);
    try small.execute("CREATE OR REPLACE FUNCTION f2() RETURNS INT LANGUAGE plpgsql AS $$BEGIN RETURN 2; END$$", &result);
    try small.execute("SELECT f2()", &result);
    try check(result.row(0)[0].integer == 2);
    // Config.routine_bytes bounds a body (54000).
    var long: [400]u8 = undefined;
    const head = "CREATE FUNCTION f4() RETURNS INT LANGUAGE SQL AS '";
    @memcpy(long[0..head.len], head);
    @memset(long[head.len .. long.len - 2], ' ');
    long[long.len - 2] = '\'';
    long[long.len - 1] = ' ';
    if (small.execute(&long, &result)) |_| try check(false) else |err| try check(err == error.TextCapacity);
    // Config.routine_depth (3) bounds nesting (54001).
    try small.execute("DROP FUNCTION f2", &result);
    try small.execute("CREATE FUNCTION d(n INT) RETURNS INT LANGUAGE plpgsql AS $$BEGIN IF n = 0 THEN RETURN 0; END IF; RETURN d(n - 1); END$$", &result);
    try small.execute("SELECT d(2)", &result);
    if (small.execute("SELECT d(3)", &result)) |_| try check(false) else |err| try check(err == error.StackDepthExceeded);
    // One trigger and one rule slot.
    try small.execute("CREATE FUNCTION tg() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RETURN NEW; END$$", &result);
    try small.execute("CREATE TRIGGER t1 BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION tg()", &result);
    if (small.execute("CREATE TRIGGER t2 BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION tg()", &result)) |_| try check(false) else |err| try check(err == error.TableCapacity);
    try small.execute("CREATE RULE r1 AS ON DELETE TO t DO INSTEAD NOTHING", &result);
    if (small.execute("CREATE RULE r2 AS ON UPDATE TO t DO INSTEAD NOTHING", &result)) |_| try check(false) else |err| try check(err == error.TableCapacity);
    try check(small.usage().pending_versions == 0);
}

/// Crafted object ops: every malformed payload is InvalidChangeRecord,
/// every unknown reference ChangeRecordConflict, and nothing applies.
fn changeRecords() !void {
    try base();
    var result: DB.Result = .{};
    var used: usize = 0;
    try db.executeChanges("CREATE FUNCTION rf(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x'", &result, &record, &used, null, null);
    var good: [512]u8 = undefined;
    @memcpy(good[0..used], record[0..used]);
    const length = used;
    try check(good[8] == 60);
    const fresh = &crafted_replay;
    fresh.* = .{};
    var copy: [512]u8 = undefined;
    // Truncated payload, flipped kind, bad language, unknown type OID.
    for ([_]usize{ 13, 14, 20 }) |cut| {
        @memcpy(copy[0..length], good[0..length]);
        if (fresh.applyChangeRecord(copy[0..cut], &scratch)) |_| try check(false) else |err| try check(err == error.InvalidChangeRecord);
    }
    const name_len = good[13 + 8];
    const kind_at = 13 + 8 + 1 + name_len;
    for ([_]usize{ kind_at, kind_at + 1, kind_at + 2, kind_at + 3, kind_at + 4 }) |at| {
        @memcpy(copy[0..length], good[0..length]);
        copy[at] = 0x77;
        if (fresh.applyChangeRecord(copy[0..length], &scratch)) |_| try check(false) else |err| try check(err == error.InvalidChangeRecord);
    }
    // The argument type OID (after its name).
    @memcpy(copy[0..length], good[0..length]);
    const type_at = kind_at + 5 + 1 + good[kind_at + 5];
    copy[type_at] = 0xee;
    if (fresh.applyChangeRecord(copy[0..length], &scratch)) |_| try check(false) else |err| try check(err == error.InvalidChangeRecord);
    // Trailing payload bytes.
    @memcpy(copy[0..length], good[0..length]);
    copy[9] +%= 1;
    copy[length] = 0;
    if (fresh.applyChangeRecord(copy[0 .. length + 1], &scratch)) |_| try check(false) else |err| try check(err == error.InvalidChangeRecord);
    // An OID below 16384, a drop of an unknown OID, a duplicate signature.
    @memcpy(copy[0..length], good[0..length]);
    copy[13] = 1;
    copy[14] = 0;
    copy[15] = 0;
    copy[16] = 0;
    if (fresh.applyChangeRecord(copy[0..length], &scratch)) |_| try check(false) else |err| try check(err == error.ChangeRecordConflict);
    const drop = [_]u8{ 1, 0, 0, 0, 1, 0, 0, 0, 61, 4, 0, 0, 0, 0x99, 0x99, 0, 0 };
    if (fresh.applyChangeRecord(&drop, &scratch)) |_| try check(false) else |err| try check(err == error.ChangeRecordConflict);
    try check(fresh.oid_counter == 0);
    try fresh.applyChangeRecord(good[0..length], &scratch);
    if (fresh.applyChangeRecord(good[0..length], &scratch)) |_| try check(false) else |err| try check(err == error.ChangeRecordConflict);
    var fresh_result: DB.Result = .{};
    try fresh.execute("SELECT rf(5)", &fresh_result);
    try check(fresh_result.row(0)[0].integer == 5);
    // A trigger naming an unknown function or table conflicts.
    used = 0;
    try db.executeChanges("CREATE FUNCTION rt() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RETURN NEW; END$$", &result, &record, &used, null, null);
    used = 0;
    try db.executeChanges("CREATE TRIGGER rtt BEFORE INSERT ON tdd_a FOR EACH ROW EXECUTE FUNCTION rt()", &result, &record, &used, null, null);
    fresh.* = .{};
    if (fresh.applyChangeRecord(record[0..used], &scratch)) |_| try check(false) else |err| try check(err == error.ChangeRecordConflict);
    try check(fresh.tableCount() == 0 and fresh.oid_counter == 0);
}

fn triggerDefinitions() !void {
    reset();
    try run("CREATE TABLE hits(id INT PRIMARY KEY, v INT, \"Val L\" INT)");
    try run("CREATE FUNCTION bump() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN NEW.v := NEW.v + 1; RETURN NEW; END$$");
    const create = "CREATE TRIGGER \"watch\"\"list\" BEFORE UPDATE OF \"Val L\" OR INSERT ON hits FOR EACH ROW EXECUTE FUNCTION bump('it''s', '')";
    const metadata = "SELECT tgname, tgrelid <> 0, tgfoid <> 0, tgtype, tgenabled, tgisinternal, tgnargs, tgparentid FROM pg_catalog.pg_trigger WHERE tgname = 'watch\"list'";
    const pretty = "SELECT pg_catalog.pg_get_triggerdef(oid, true) FROM pg_catalog.pg_trigger WHERE tgname = 'watch\"list'";
    const full = "SELECT pg_catalog.pg_get_triggerdef(oid) FROM pg_catalog.pg_trigger WHERE tgname = 'watch\"list'";
    const count = "SELECT count(*) FROM pg_catalog.pg_trigger WHERE tgname = 'watch\"list'";
    const readable = "CREATE TRIGGER \"watch\"\"list\" BEFORE INSERT OR UPDATE OF \"Val L\" ON hits FOR EACH ROW EXECUTE FUNCTION bump('it''s', '')";
    const qualified = "CREATE TRIGGER \"watch\"\"list\" BEFORE INSERT OR UPDATE OF \"Val L\" ON public.hits FOR EACH ROW EXECUTE FUNCTION bump('it''s', '')";
    const pending = try db.begin();
    try statement(pending, create);
    try same(try rows(pending, pretty), readable);
    try expect(count, "0");
    db.abort(pending);
    try expect(count, "0");
    try run(create);
    try expect(metadata, "watch\"list|t|t|23|O|f|2|0");
    try expectColumn(pretty, "pg_get_triggerdef", 25, readable);
    try expect(full, qualified);
    try expect("SELECT pg_catalog.pg_get_triggerdef(0::oid) IS NULL, pg_catalog.pg_get_triggerdef(NULL::oid) IS NULL", "t|t");
    try expect("SELECT pg_catalog.pg_get_triggerdef(oid, NULL::boolean) IS NULL FROM pg_catalog.pg_trigger WHERE tgname = 'watch\"list'", "t");
    const tooling =
        \\SELECT t.tgname, pg_catalog.pg_get_triggerdef(t.oid, true), t.tgenabled, t.tgisinternal,
        \\  CASE WHEN t.tgparentid != 0 THEN
        \\    (SELECT u.tgrelid::pg_catalog.regclass
        \\     FROM pg_catalog.pg_trigger AS u,
        \\          pg_catalog.pg_partition_ancestors(t.tgrelid) WITH ORDINALITY AS a(relid, depth)
        \\     WHERE u.tgname = t.tgname AND u.tgrelid = a.relid AND u.tgparentid = 0
        \\     ORDER BY a.depth LIMIT 1)
        \\  END AS parent
        \\FROM pg_catalog.pg_trigger t
        \\WHERE t.tgname = 'watch"list' AND (NOT t.tgisinternal OR (t.tgisinternal AND t.tgenabled = 'D'))
        \\ORDER BY 1
    ;
    try expect(tooling, "watch\"list|" ++ readable ++ "|O|f|NULL");
    try run("CREATE TRIGGER sample BEFORE UPDATE ON hits FOR EACH ROW WHEN (new.v > 0) EXECUTE FUNCTION bump()");
    const condition = "SELECT pg_catalog.pg_get_triggerdef(oid, true) FROM pg_catalog.pg_trigger WHERE tgname = 'sample'";
    try expect(condition, "CREATE TRIGGER sample BEFORE UPDATE ON hits FOR EACH ROW WHEN (new.v > 0) EXECUTE FUNCTION bump()");
    try run("INSERT INTO hits VALUES (1, 2, 0)");
    try expect("SELECT v FROM hits", "3");
    try sameState(&.{metadata, pretty, full, tooling, condition, "SELECT v FROM hits"});

    const reader = try db.begin();
    try db.beginModes(reader, .{ .isolation = .repeatable_read });
    try same(try rows(reader, pretty), readable);
    const drop = "DROP TRIGGER \"watch\"\"list\" ON hits";
    try run(drop);
    try expect(count, "0");
    try same(try rows(reader, pretty), readable);
    db.abort(reader);
    try sameState(&.{metadata, pretty, full, count});
}

fn bodyValidationSetting() !void {
    reset();
    const create = "CREATE FUNCTION deferred_body() RETURNS integer LANGUAGE SQL AS $$SELECT body_helper()$$";
    const procedure = "CREATE PROCEDURE deferred_proc() LANGUAGE SQL AS $$INSERT INTO body_dependency VALUES (31)$$";
    try expect("SHOW check_function_bodies", "on");
    try fails("SET check_function_bodies = 'perhaps'", error.InvalidSettingValue);
    try fails(create, error.UndefinedFunction);
    try fails(procedure, error.TableNotFound);
    try expect("SELECT set_config('check_function_bodies', 'off', false)", "off");
    try run(create);
    try run(procedure);
    try expect("RESET check_function_bodies", "");
    try expect("SHOW check_function_bodies", "on");
    try fails("SELECT deferred_body()", error.UndefinedFunction);
    try fails("CALL deferred_proc()", error.TableNotFound);
    try run("CREATE FUNCTION body_helper() RETURNS integer LANGUAGE SQL AS $$SELECT 31$$");
    try run("CREATE TABLE body_dependency (value integer)");
    try run("CALL deferred_proc()");
    try expect("SELECT deferred_body()", "31");
    try same(try query(&replica, "SELECT deferred_body()"), "31");
    try expect("SELECT value FROM body_dependency", "31");
    try same(try query(&replica, "SELECT value FROM body_dependency"), "31");
    // A SET clause naming no text search configuration (guc.sql's
    // func_with_bad_set): CREATE refuses it while bodies are checked,
    // keeps it (after a NOTICE) when they are not, and the call refuses
    // it with guc.c's texts.
    const bad_set = "CREATE FUNCTION func_with_bad_set() RETURNS integer LANGUAGE SQL AS $$SELECT 1$$ SET default_text_search_config = no_such_config";
    const bad_value = "invalid value for parameter \"default_text_search_config\": \"no_such_config\"";
    try failsWith(bad_set, error.InvalidSettingValue, bad_value, null, null);
    try run("SET check_function_bodies = off");
    try run(bad_set);
    try run("RESET check_function_bodies");
    try failsWith("SELECT func_with_bad_set()", error.InvalidSettingValue, bad_value, null, null);
}

fn executeLists() !void {
    reset();
    try run("CREATE ROLE grant_a");
    try run("CREATE ROLE grant_b");
    try run("CREATE ROLE \"PUBLIC\"");
    try run("CREATE ROLE \"current_user\"");
    try run("CREATE FUNCTION list_a(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x+1'");
    try run("CREATE FUNCTION list_b(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x+2'");
    try run("REVOKE EXECUTE ON FUNCTION list_a(INT),public.list_b(INT) FROM PUBLIC GRANTED BY SESSION_USER");
    const probe = "SELECT proacl::text FROM pg_proc WHERE proname='list_a'";
    try expect(probe, "{ramsql=X/ramsql}");
    try run("GRANT ALL ON FUNCTION list_a(INT),list_b(INT),public.list_a(INT) TO grant_a,GROUP grant_b,grant_a GRANTED BY CURRENT_USER");
    const granted = "{ramsql=X/ramsql,grant_a=X/ramsql,grant_b=X/ramsql}";
    try expect(probe, granted);
    try run("SET ROLE grant_a");
    try expect("SELECT list_a(3),list_b(3)", "4|5");
    try run("RESET ROLE");
    try rejects("REVOKE EXECUTE ON FUNCTION list_a(INT),missing_function() FROM grant_a", error.UndefinedFunction, probe, granted);
    try rejects("REVOKE EXECUTE ON FUNCTION list_a(INT),list_b(INT) FROM grant_a,missing_role", error.UndefinedObject, probe, granted);
    try rejects("REVOKE EXECUTE ON FUNCTION list_a(INT),list_b(INT) FROM grant_a GRANTED BY grant_b", error.UnsupportedStatement, probe, granted);
    try rejects("GRANT EXECUTE ON FUNCTION list_a(INT) TO grant_b GRANTED BY PUBLIC", error.UndefinedObject, probe, granted);
    try rejects("GRANT EXECUTE ON FUNCTION list_a(INT) TO grant_a,grant_a,grant_a,grant_a,grant_a,grant_a,grant_a,grant_a,grant_a", error.ProgramLimitExceeded, probe, granted);
    try run("REVOKE ALL PRIVILEGES ON FUNCTION list_a(INT),list_b(INT) FROM grant_a,grant_b GRANTED BY CURRENT_ROLE RESTRICT");
    try expect(probe, "{ramsql=X/ramsql}");
    try run("GRANT EXECUTE ON FUNCTION list_a(INT),list_b(INT) TO CURRENT_ROLE,SESSION_USER,CURRENT_USER GRANTED BY ramsql");
    try expect(probe, "{ramsql=X/ramsql}");
    try run("GRANT EXECUTE ON FUNCTION list_a(INT),list_b(INT) TO \"current_user\",GROUP \"PUBLIC\" GRANTED BY SESSION_USER");
    try run("SET ROLE \"PUBLIC\"");
    try expect("SELECT list_a(3),list_b(3)", "4|5");
    try run("RESET ROLE");
    try run("SET ROLE \"current_user\"");
    try expect("SELECT list_a(3),list_b(3)", "4|5");
    try run("RESET ROLE");
    try sameState(&.{probe});
}

fn routineDelegation() !void {
    reset();
    try run("CREATE ROLE fn_a");
    try run("CREATE ROLE fn_b");
    try run("CREATE ROLE fn_c");
    try run("CREATE FUNCTION exec_fn(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x+7'");
    try run("CREATE PROCEDURE exec_proc() LANGUAGE SQL AS 'SELECT 1'");
    try run("REVOKE EXECUTE ON FUNCTION exec_fn(INT) FROM PUBLIC");
    try run("REVOKE EXECUTE ON PROCEDURE exec_proc() FROM PUBLIC");
    try run("GRANT EXECUTE ON ROUTINE exec_fn(INT),exec_proc() TO fn_a WITH GRANT OPTION");
    try run("SET ROLE fn_a");
    try run("GRANT EXECUTE ON FUNCTION exec_fn(INT) TO fn_b WITH GRANT OPTION GRANTED BY CURRENT_USER");
    try run("GRANT EXECUTE ON PROCEDURE exec_proc() TO fn_b GRANTED BY CURRENT_ROLE");
    try run("RESET ROLE");
    try run("SET ROLE fn_b");
    try expect("SELECT exec_fn(1)", "8");
    try run("CALL exec_proc()");
    try run("GRANT EXECUTE ON FUNCTION exec_fn(INT) TO fn_c");
    try run("RESET ROLE");
    const probe = "SELECT proacl::text FROM pg_proc WHERE proname='exec_fn'";
    const chain = "{ramsql=X/ramsql,fn_a=X*/ramsql,fn_b=X*/fn_a,fn_c=X/fn_b}";
    try expect(probe, chain);
    try rejects("REVOKE GRANT OPTION FOR EXECUTE ON FUNCTION exec_fn(INT) FROM fn_a RESTRICT", error.DependentObjects, probe, chain);
    try run("SET ROLE fn_b");
    try rejects("GRANT EXECUTE ON FUNCTION exec_fn(INT) TO fn_a WITH GRANT OPTION", error.InvalidGrantOperation, probe, chain);
    try run("RESET ROLE");
    try run("GRANT EXECUTE ON FUNCTION exec_fn(INT) TO fn_c");
    try run("REVOKE GRANT OPTION FOR EXECUTE ON FUNCTION exec_fn(INT) FROM fn_a CASCADE");
    const revoked = "{ramsql=X/ramsql,fn_a=X/ramsql,fn_c=X/ramsql}";
    try expect(probe, revoked);
    try run("SET ROLE fn_c");
    try expect("SELECT exec_fn(3)", "10");
    try run("RESET ROLE");
    try run("SET ROLE fn_b");
    try rejects("SELECT exec_fn(1)", error.InsufficientPrivilege, probe, revoked);
    try run("RESET ROLE");
    try sameState(&.{probe});
}

fn routineGrantWalValidation() !void {
    reset();
    try run("CREATE ROLE wal_a");
    try run("CREATE ROLE wal_b");
    try run("CREATE FUNCTION wal_fn() RETURNS INT LANGUAGE SQL AS 'SELECT 1'");
    try run("REVOKE EXECUTE ON FUNCTION wal_fn() FROM PUBLIC");
    var result: DB.Result = .{};
    try db.execute("SELECT oid FROM pg_roles WHERE rolname='wal_a'", &result);
    const recipient: u32 = @intCast(result.row(0)[0].integer);
    try db.execute("SELECT oid FROM pg_roles WHERE rolname='wal_b'", &result);
    const unsupported_grantor: u32 = @intCast(result.row(0)[0].integer);
    var used: usize = 0;
    try db.executeChanges("GRANT EXECUTE ON FUNCTION wal_fn() TO wal_a WITH GRANT OPTION", &result, &record, &used, null, null);
    var entry: [9]u8 = undefined;
    std.mem.writeInt(u32, entry[0..4], recipient, .little);
    std.mem.writeInt(u32, entry[4..8], 10, .little);
    entry[8] = 1;
    try check(std.mem.count(u8, record[0..used], &entry) == 1);
    const at = std.mem.indexOf(u8, record[0..used], &entry).?;
    var bad: [65536]u8 = undefined;
    const before = replica.csn;
    @memcpy(bad[0..used], record[0..used]);
    std.mem.writeInt(u32, bad[at + 4 ..][0..4], unsupported_grantor, .little);
    if (replica.applyChangeRecord(bad[0..used], &scratch)) |_| return error.UnsupportedRoutineGrantAccepted else |err| try check(err == error.ChangeRecordConflict);
    try check(replica.csn == before);
    @memcpy(bad[0..used], record[0..used]);
    bad[at + 8] = 2;
    if (replica.applyChangeRecord(bad[0..used], &scratch)) |_| return error.InvalidRoutineOptionAccepted else |err| try check(err == error.InvalidChangeRecord);
    try check(replica.csn == before);
    try replica.applyChangeRecord(record[0..used], &scratch);
    records_applied += 1;
    try sameState(&.{"SELECT proacl::text FROM pg_proc WHERE proname='wal_fn'"});
}

fn routineGrantCapacity() !void {
    var acl_limited: Small = .{};
    var result: Small.Result = .{};
    try acl_limited.execute("CREATE FUNCTION acl_fn() RETURNS INT LANGUAGE SQL AS 'SELECT 1'", &result);
    try acl_limited.execute("REVOKE EXECUTE ON FUNCTION acl_fn() FROM PUBLIC", &result);
    var text: [160]u8 = undefined;
    for (0..17) |index| {
        const create = try std.fmt.bufPrint(&text, "CREATE ROLE acl_{d}", .{index});
        try acl_limited.execute(create, &result);
        if (index < 15) {
            const grant = try std.fmt.bufPrint(&text, "GRANT EXECUTE ON FUNCTION acl_fn() TO acl_{d}", .{index});
            try acl_limited.execute(grant, &result);
        }
    }
    if (acl_limited.execute("GRANT EXECUTE ON FUNCTION acl_fn() TO acl_15,acl_16", &result)) |_| return error.RoutineAclCapacityIgnored else |err| try check(err == error.ProgramLimitExceeded);
    for ([_][]const u8{ "acl_15", "acl_16" }) |role| {
        try acl_limited.execute(try std.fmt.bufPrint(&text, "SET ROLE {s}", .{role}), &result);
        if (acl_limited.execute("SELECT acl_fn()", &result)) |_| return error.PartialRoutineAclPublished else |err| try check(err == error.InsufficientPrivilege);
        try acl_limited.execute("RESET ROLE", &result);
    }
    try acl_limited.execute("SET ROLE acl_0", &result);
    try acl_limited.execute("SELECT acl_fn()", &result);
    try check(result.row(0)[0].integer == 1);
}

fn routineDefaultCapacity() !void {
    const Defaults = sql.Database(.{ .tables = 1, .columns = 2, .rows_per_table = 1, .work_rows = 8, .result_rows = 1, .expr_nodes = 128, .catalog_objects = 16, .routines = 1, .routine_acl_entries = 1, .name_bytes = 63, .text_bytes = 128 });
    var limited_defaults: Defaults = .{};
    var result: Defaults.Result = .{};
    try limited_defaults.execute("CREATE ROLE default_a", &result);
    try limited_defaults.execute("CREATE ROLE default_b", &result);
    try limited_defaults.execute("ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON FUNCTIONS TO default_a,default_b", &result);
    const before = limited_defaults.oid_counter;
    if (limited_defaults.execute("CREATE FUNCTION default_overflow() RETURNS INT LANGUAGE SQL AS 'SELECT 1'", &result)) |_| return error.DefaultRoutineAclCapacityIgnored else |err| try check(err == error.ProgramLimitExceeded);
    try check(limited_defaults.oid_counter == before);
    try limited_defaults.execute("SELECT count(*) FROM pg_proc WHERE proname='default_overflow'", &result);
    try check(result.row(0)[0].integer == 0 and limited_defaults.usage().transactions == 0);
    try limited_defaults.execute("ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM default_b", &result);
    try limited_defaults.execute("ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO default_a WITH GRANT OPTION", &result);
    // The same role in two scopes occupies only one materialized ACL slot.
    try limited_defaults.execute("CREATE FUNCTION default_fits() RETURNS INT LANGUAGE SQL AS 'SELECT 1'", &result);
    try limited_defaults.execute("SELECT proacl::text LIKE '%default_a=X*/ramsql%' FROM pg_proc WHERE proname='default_fits'", &result);
    try check(result.row(0)[0].boolean);
    try limited_defaults.execute("DROP FUNCTION default_fits()", &result);
    try limited_defaults.execute("ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO default_b", &result);
    const merged_before = limited_defaults.oid_counter;
    if (limited_defaults.execute("CREATE FUNCTION merged_overflow() RETURNS INT LANGUAGE SQL AS 'SELECT 1'", &result)) |_| return error.MergedDefaultCapacityIgnored else |err| try check(err == error.ProgramLimitExceeded);
    try check(limited_defaults.oid_counter == merged_before and limited_defaults.usage().transactions == 0);
    const owner = "default_owner_" ++ ("a" ** 49);
    try limited_defaults.execute("CREATE ROLE " ++ owner, &result);
    var values: [Defaults.Result.value_bytes]u8 = undefined;
    result.bindValueMemory(&values);
    try limited_defaults.execute("SELECT acldefault('f',oid) FROM pg_roles WHERE rolname='" ++ owner ++ "'", &result);
    try check(result.row(0)[0].array.indirect());
    var formatted: [512]u8 = undefined;
    const shown = try Defaults.Io.format(&result.row(0)[0], false, Defaults.Result.default_session, &formatted);
    try same(shown, "{=X/" ++ owner ++ "," ++ owner ++ "=X/" ++ owner ++ "}");
}

/// More than 256 routine slots: a commit stamps routine slot 256 and later
/// (Mvcc.stamp -> stampObject took the slot as u8: ReleaseSafe panicked
/// "integer does not fit in destination type" in publishCommit, ReleaseFast
/// stamped slot index & 0xff and left the new routine unpublished).
/// More than 255 routines need 16-bit write-set slots (tables > 256).
const ManyRoutines = sql.Database(.{ .tables = 257, .columns = 2, .rows_per_table = 1, .work_rows = 64, .result_rows = 1, .expr_nodes = 256, .name_bytes = 32, .text_bytes = 128, .routines = 264, .routine_bytes = 128 });
var many_routines: ManyRoutines = .{};

var many_result: ManyRoutines.Result = .{};

fn manyRun(sql_text: []const u8) !void {
    many_routines.execute(sql_text, &many_result) catch |err| {
        std.debug.print("routineSlotsPast255: {s}: {}\n", .{ sql_text, err });
        return err;
    };
}

fn routineSlotsPast255() !void {
    var text: [128]u8 = undefined;
    for (0..260) |index| {
        try manyRun(try std.fmt.bufPrint(&text, "CREATE FUNCTION many_{d}() RETURNS INT LANGUAGE SQL AS 'SELECT {d}'", .{ index, index }));
    }
    try manyRun("SELECT many_0()");
    try check(many_result.row(0)[0].integer == 0);
    try manyRun("SELECT many_259()");
    try check(many_result.row(0)[0].integer == 259);
    try manyRun("SELECT many_3()");
    try check(many_result.row(0)[0].integer == 3);
    // One transaction drops slot 258 and creates past it; its commit
    // stamps both (publishCommit).
    const slot = try many_routines.begin();
    try many_routines.statement(slot, "DROP FUNCTION many_258()", &many_result, .{});
    try many_routines.statement(slot, "CREATE FUNCTION many_x() RETURNS INT LANGUAGE SQL AS 'SELECT 7'", &many_result, .{});
    var payload: [4096]u8 = undefined;
    _ = try many_routines.prepareCommit(slot, &payload);
    many_routines.publishCommit(slot);
    if (many_routines.execute("SELECT many_258()", &many_result)) |_| return error.DroppedRoutineVisible else |err| try check(err == error.UndefinedFunction);
    try manyRun("SELECT many_x()");
    try check(many_result.row(0)[0].integer == 7);
}

fn routineReadOnly() !void {
    reset();
    try run("CREATE ROLE read_guest");
    try run("CREATE TABLE read_table(id INT)");
    try run("CREATE FUNCTION read_fn() RETURNS INT LANGUAGE SQL AS 'SELECT 1'");
    try run("CREATE PROCEDURE read_proc() LANGUAGE SQL AS 'SELECT 1'");
    const before = db.csn;
    for ([_][]const u8{
        "CREATE FUNCTION read_new() RETURNS INT LANGUAGE SQL AS 'SELECT 1'",
        "CREATE OR REPLACE FUNCTION read_fn() RETURNS INT LANGUAGE SQL AS 'SELECT 2'",
        "DROP FUNCTION read_fn()",
        "CREATE PROCEDURE read_new() LANGUAGE SQL AS 'SELECT 1'",
        "DROP PROCEDURE read_proc()",
        "GRANT EXECUTE ON ROUTINE read_fn(),read_proc() TO read_guest",
        "REVOKE EXECUTE ON ROUTINE read_fn(),read_proc() FROM PUBLIC",
        "CREATE RULE read_rule AS ON INSERT TO read_table DO INSTEAD NOTHING",
    }) |source| {
        const slot = try db.begin();
        try db.beginModes(slot, .{ .read_only = true });
        try statementFails(slot, source, error.ReadOnlyTransaction);
        db.abort(slot);
        try check(db.csn == before);
    }
    const reader = try db.begin();
    try db.beginModes(reader, .{ .read_only = true });
    try same(try rows(reader, "SELECT read_fn()"), "1");
    try statement(reader, "CALL read_proc()");
    try statement(reader, "DO $$BEGIN PERFORM 1; END$$");
    try commit(reader);
    try check(db.csn == before);
    try sameState(&.{"SELECT proacl::text FROM pg_proc WHERE proname='read_fn'", "SELECT read_fn()"});
}

fn routineQualification() !void {
    reset();
    try run("CREATE FUNCTION public.abs(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x+10'");
    try run("CREATE FUNCTION public.count(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x+20'");
    try run("CREATE FUNCTION public.\"MiX\"(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x+30'");
    try run("CREATE FUNCTION public.row_number() RETURNS INT LANGUAGE SQL AS 'SELECT 7'");
    try run("CREATE PROCEDURE public.qualified_proc() LANGUAGE SQL AS 'SELECT 1'");
    try expect("SELECT public.abs(-1),pg_catalog.abs(-1),abs(-1),public.count(5),public.\"MiX\"(1)", "9|1|1|25|31");
    try expectColumn("SELECT public.abs(-1)", "abs", 23, "9");
    try expect("SELECT public.row_number(),pg_catalog.row_number() OVER ()", "7|1");
    try run("CREATE TABLE qualified_rows(x INT)");
    try run("INSERT INTO qualified_rows VALUES (-1),(1)");
    try expect("SELECT sum(public.abs(x)),sum(public.count(x)) FROM qualified_rows", "20|40");
    const window = "SELECT public.abs(x),sum(public.abs(x)) OVER () FROM qualified_rows ORDER BY x";
    try fails(window, error.UnsupportedStatement);
    try run("CREATE OR REPLACE FUNCTION public.abs(x INT) RETURNS INT LANGUAGE SQL IMMUTABLE AS 'SELECT x+10'");
    try expect(window, "9|20;11|20");
    try run("CREATE SEQUENCE qualified_seq");
    try expect("SELECT sum(public.abs(nextval('qualified_seq')::INT)) OVER () FROM qualified_rows ORDER BY x", "23;23");
    try expect("SELECT currval('qualified_seq')", "2");
    try run("CALL public.qualified_proc()");
    try expect("SELECT pg_catalog.set_config('search_path','',false)", "");
    try expect("SELECT public.abs(1),public.count(1),public.\"MiX\"(1)", "11|21|31");
    try run("CALL public.qualified_proc()");
    try fails("CALL qualified_proc()", error.UndefinedFunction);
    try fails("DROP PROCEDURE qualified_proc()", error.UndefinedFunction);
    try fails("GRANT EXECUTE ON FUNCTION \"MiX\"(INT) TO PUBLIC", error.UndefinedFunction);
    try run("GRANT EXECUTE ON FUNCTION public.abs(INT) TO PUBLIC");
    try fails("CREATE FUNCTION no_path() RETURNS INT LANGUAGE SQL AS 'SELECT 1'", error.UndefinedSchema);
    try run("CREATE FUNCTION public.in_path() RETURNS INT LANGUAGE SQL AS 'SELECT 1'");
    try expectColumn("SELECT public.in_path()", "in_path", 23, "1");
    try run("DROP FUNCTION public.in_path()");
    try run("RESET search_path");
    try run("DROP PROCEDURE public.qualified_proc()");
    try run("DROP FUNCTION public.\"MiX\"(INT)");
    try run("DROP FUNCTION public.abs(INT)");
    try run("DROP FUNCTION public.count(INT)");
    try run("DROP FUNCTION public.row_number()");
    try completes("DROP FUNCTION IF EXISTS public.abs(INT)", .drop_function, 0);
    try expect("SELECT pg_catalog.abs(-1)", "1");
    try sameState(&.{"SELECT count(*) FROM pg_proc WHERE pronamespace=2200"});
}

fn routineDefaultPrivileges() !void {
    reset();
    try run("CREATE ROLE default_reader");
    try run("CREATE ROLE default_leaf");
    try run("CREATE ROLE default_owner SUPERUSER");
    try run("CREATE FUNCTION before_default() RETURNS INT LANGUAGE SQL AS 'SELECT 11'");
    try run("ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC");
    try run("ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON ROUTINES TO default_reader WITH GRANT OPTION");
    try run("CREATE FUNCTION with_default() RETURNS INT LANGUAGE SQL AS 'SELECT 22'");
    try run("CREATE PROCEDURE proc_default() LANGUAGE SQL AS 'SELECT 1'");
    const acl = "SELECT proacl::text FROM pg_proc WHERE proname='with_default'";
    try expect(acl, "{ramsql=X/ramsql,default_reader=X*/ramsql}");
    try expect("SELECT defaclobjtype::text,defaclnamespace FROM pg_default_acl", "f|0");
    try run("SET ROLE default_reader");
    try expect("SELECT before_default(),with_default()", "11|22");
    try run("CALL proc_default()");
    try run("GRANT EXECUTE ON FUNCTION with_default() TO default_leaf");
    try run("RESET ROLE");
    try run("ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM default_reader");
    try run("CREATE FUNCTION no_default() RETURNS INT LANGUAGE SQL AS 'SELECT 33'");
    try run("SET ROLE default_reader");
    try fails("SELECT no_default()", error.InsufficientPrivilege);
    try expect("SELECT with_default()", "22");
    try run("RESET ROLE");
    try run("SET ROLE default_leaf");
    try expect("SELECT with_default()", "22");
    try run("RESET ROLE");
    try run("ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON ROUTINES TO PUBLIC");
    try expect("SELECT count(*) FROM pg_default_acl WHERE defaclobjtype='f'", "0");
    try run("CREATE FUNCTION reset_default() RETURNS INT LANGUAGE SQL AS 'SELECT 44'");
    try expect("SELECT proacl IS NULL FROM pg_proc WHERE proname='reset_default'", "t");
    try run("ALTER DEFAULT PRIVILEGES FOR ROLE default_owner REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC");
    try run("SET ROLE default_owner");
    try run("CREATE FUNCTION owner_default() RETURNS INT LANGUAGE SQL AS 'SELECT 55'");
    try run("RESET ROLE");
    try expect("SELECT proacl::text FROM pg_proc WHERE proname='owner_default'", "{default_owner=X/default_owner}");
    const pending = try db.begin();
    try statement(pending, "ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC");
    try statement(pending, "CREATE FUNCTION own_default() RETURNS INT LANGUAGE SQL AS 'SELECT 7'");
    try same(try rows(pending, "SELECT proacl IS NULL FROM pg_proc WHERE proname='own_default'"), "f");
    db.abort(pending);
    try expect("SELECT count(*) FROM pg_proc WHERE proname='own_default'", "0");
    try run("CREATE FUNCTION rolled_default() RETURNS INT LANGUAGE SQL AS 'SELECT 66'");
    try expect("SELECT proacl IS NULL FROM pg_proc WHERE proname='rolled_default'", "t");
    try fails("ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON FUNCTIONS TO PUBLIC WITH GRANT OPTION", error.InvalidGrantOperation);
    try fails("ALTER DEFAULT PRIVILEGES GRANT SELECT ON FUNCTIONS TO default_reader", error.InvalidGrantOperation);
    try fails("ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON FUNCTIONS TO missing_default_role", error.UndefinedObject);
    try run("SET ROLE default_reader");
    try fails("ALTER DEFAULT PRIVILEGES FOR ROLE default_owner GRANT EXECUTE ON FUNCTIONS TO default_leaf", error.InsufficientPrivilege);
    try run("RESET ROLE");
    const reader = try db.begin();
    try db.beginModes(reader, .{ .read_only = true });
    try statementFails(reader, "ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC", error.ReadOnlyTransaction);
    db.abort(reader);
    const writer = try db.begin();
    try statement(writer, "ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC");
    const creator = try db.begin();
    try statement(creator, "CREATE FUNCTION concurrent_default() RETURNS INT LANGUAGE SQL AS 'SELECT 77'");
    try commit(creator);
    db.abort(writer);
    try expect("SELECT proacl IS NULL FROM pg_proc WHERE proname='concurrent_default'", "t");
    try run("CREATE ROLE default_only");
    try run("ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON FUNCTIONS TO default_only");
    try fails("DROP ROLE default_only", error.DependentObjects);
    try run("ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM default_only");
    try run("DROP ROLE default_only");
    try run("CREATE ROLE default_acl_aaaaaaaaaaaaaaaaaaaa");
    try run("CREATE ROLE default_acl_bbbbbbbbbbbbbbbbbbbb");
    try run("CREATE ROLE default_acl_cccccccccccccccccccc");
    const wide_roles = "default_acl_aaaaaaaaaaaaaaaaaaaa,default_acl_bbbbbbbbbbbbbbbbbbbb,default_acl_cccccccccccccccccccc";
    try run("ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON FUNCTIONS TO " ++ wide_roles);
    try expect("SELECT length(defaclacl::text)>128 FROM pg_default_acl WHERE defaclrole=10", "t");
    try run("CREATE FUNCTION wide_default() RETURNS INT LANGUAGE SQL AS 'SELECT 88'");
    try expect("SELECT length(proacl::text)>128 FROM pg_proc WHERE proname='wide_default'", "t");
    try run("ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM " ++ wide_roles);
    try sameState(&.{acl, "SELECT defaclobjtype::text,defaclacl::text FROM pg_default_acl ORDER BY defaclrole", "SELECT proname,proacl::text FROM pg_proc WHERE pronamespace=2200 ORDER BY proname"});
}

fn routineSchemaDefaults() !void {
    reset();
    try run("CREATE ROLE schema_reader");
    try run("CREATE ROLE schema_leaf");
    try run("CREATE SCHEMA other_defaults");
    try run("CREATE SCHEMA \"Quoted Defaults\"");
    // A schema REVOKE cannot remove the built-in global PUBLIC grant.
    try run("ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC");
    try expect("SELECT count(*) FROM pg_default_acl", "0");
    try run("ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO PUBLIC");
    try run("CREATE FUNCTION redundant_schema() RETURNS INT LANGUAGE SQL AS 'SELECT 1'");
    try expect("SELECT proacl IS NULL FROM pg_proc WHERE proname='redundant_schema'", "t");
    try run("ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC");
    try run("ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC");
    try run("ALTER DEFAULT PRIVILEGES IN SCHEMA other_defaults GRANT EXECUTE ON FUNCTIONS TO schema_leaf");
    try run("CREATE FUNCTION isolated_schema() RETURNS INT LANGUAGE SQL AS 'SELECT 2'");
    try run("SET ROLE schema_leaf");
    try fails("SELECT isolated_schema()", error.InsufficientPrivilege);
    try run("RESET ROLE");
    try run("ALTER DEFAULT PRIVILEGES IN SCHEMA public,public GRANT EXECUTE ON ROUTINES TO schema_reader WITH GRANT OPTION");
    try expect("SELECT defaclacl::text FROM pg_default_acl WHERE defaclnamespace=2200", "{schema_reader=X*/ramsql}");
    try run("CREATE FUNCTION schema_exec() RETURNS INT LANGUAGE SQL AS 'SELECT 3'");
    try run("CREATE PROCEDURE schema_proc() LANGUAGE SQL AS 'SELECT 1'");
    try expect("SELECT proacl::text FROM pg_proc WHERE proname='schema_exec'", "{ramsql=X/ramsql,schema_reader=X*/ramsql}");
    try run("SET ROLE schema_reader");
    try expect("SELECT schema_exec()", "3");
    try run("CALL schema_proc()");
    try run("GRANT EXECUTE ON FUNCTION schema_exec() TO schema_leaf");
    try run("RESET ROLE");
    // Merge duplicate grantees, including options, across both scopes.
    try run("ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON FUNCTIONS TO schema_reader WITH GRANT OPTION");
    try run("ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE GRANT OPTION FOR EXECUTE ON FUNCTIONS FROM schema_reader");
    try run("CREATE FUNCTION merged_schema() RETURNS INT LANGUAGE SQL AS 'SELECT 4'");
    try expect("SELECT proacl::text FROM pg_proc WHERE proname='merged_schema'", "{ramsql=X/ramsql,schema_reader=X*/ramsql}");
    try run("ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE EXECUTE ON FUNCTIONS FROM schema_reader");
    try run("CREATE FUNCTION global_survives() RETURNS INT LANGUAGE SQL AS 'SELECT 5'");
    try run("SET ROLE schema_reader");
    try expect("SELECT global_survives()", "5");
    try run("RESET ROLE");
    try run("ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM schema_reader");
    try run("CREATE FUNCTION future_denied() RETURNS INT LANGUAGE SQL AS 'SELECT 6'");
    try run("SET ROLE schema_reader");
    try fails("SELECT future_denied()", error.InsufficientPrivilege);
    try expect("SELECT schema_exec()", "3");
    try run("RESET ROLE");
    const before = "SELECT count(*) FROM pg_default_acl";
    try rejects("ALTER DEFAULT PRIVILEGES IN SCHEMA public,absent_defaults GRANT EXECUTE ON FUNCTIONS TO schema_reader", error.UndefinedSchema, before, "2");
    try fails("ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO PUBLIC WITH GRANT OPTION", error.InvalidGrantOperation);
    try fails("ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON LARGE OBJECTS TO schema_reader", error.InvalidGrantOperation);
    try run("ALTER DEFAULT PRIVILEGES IN SCHEMA other_defaults,\"Quoted Defaults\" GRANT EXECUTE ON FUNCTIONS TO schema_reader");
    try run("DROP SCHEMA other_defaults");
    try expect("SELECT count(*) FROM pg_default_acl", "2");
    try run("DROP SCHEMA \"Quoted Defaults\"");
    try expect("SELECT count(*) FROM pg_default_acl", "1");
    const schema_tx = try db.begin();
    try statement(schema_tx, "CREATE SCHEMA own_schema_defaults");
    try statement(schema_tx, "ALTER DEFAULT PRIVILEGES IN SCHEMA own_schema_defaults GRANT EXECUTE ON FUNCTIONS TO schema_reader");
    try commit(schema_tx);
    try run("DROP SCHEMA own_schema_defaults");
    // A pending default cannot outlive its namespace, and a pending drop
    // cannot accept another transaction's default template.
    try run("CREATE SCHEMA default_race");
    const writer = try db.begin();
    try statement(writer, "ALTER DEFAULT PRIVILEGES IN SCHEMA default_race GRANT EXECUTE ON FUNCTIONS TO schema_reader");
    const dropper = try db.begin();
    try statementFails(dropper, "DROP SCHEMA default_race", error.WouldBlock);
    db.abort(dropper);
    db.abort(writer);
    const deleting = try db.begin();
    try statement(deleting, "DROP SCHEMA default_race");
    const editor = try db.begin();
    try statementFails(editor, "ALTER DEFAULT PRIVILEGES IN SCHEMA default_race GRANT EXECUTE ON FUNCTIONS TO schema_reader", error.WouldBlock);
    db.abort(editor);
    db.abort(deleting);
    const own = try db.begin();
    try statement(own, "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO schema_leaf");
    try statement(own, "CREATE FUNCTION schema_rollback() RETURNS INT LANGUAGE SQL AS 'SELECT 7'");
    db.abort(own);
    try expect("SELECT count(*) FROM pg_proc WHERE proname='schema_rollback'", "0");
    // OID reservations need not roll back; the next committed creation
    // carries the allocation high-water mark to the replica.
    try run("CREATE FUNCTION schema_after_abort() RETURNS INT LANGUAGE SQL AS 'SELECT 8'");
    try sameState(&.{"SELECT defaclnamespace,defaclacl::text FROM pg_default_acl ORDER BY defaclnamespace", "SELECT proname,proacl::text FROM pg_proc WHERE pronamespace=2200 ORDER BY proname"});
}

fn routineOwnership() !void {
    reset();
    try run("CREATE ROLE routine_owner SUPERUSER");
    try run("CREATE ROLE routine_reader");
    try run("CREATE ROLE routine_leaf");
    try run("CREATE FUNCTION owned_fn(x INT) RETURNS INT LANGUAGE SQL AS 'SELECT x+1'");
    try run("CREATE PROCEDURE owned_proc() LANGUAGE SQL AS 'SELECT 1'");
    try run("REVOKE EXECUTE ON ROUTINE owned_fn(INT),owned_proc() FROM PUBLIC");
    try run("GRANT EXECUTE ON ROUTINE owned_fn(INT),owned_proc() TO routine_reader WITH GRANT OPTION");
    try run("SET ROLE routine_reader");
    try run("GRANT EXECUTE ON ROUTINE owned_fn(INT),owned_proc() TO routine_leaf");
    try run("RESET ROLE");
    const before = db.oid_counter;
    try completes("ALTER FUNCTION public.owned_fn(x INT) OWNER TO routine_owner", .alter_function, 0);
    try completes("ALTER PROCEDURE public.owned_proc() OWNER TO routine_owner", .alter_procedure, 0);
    try check(db.oid_counter == before);
    try expect("SELECT pg_get_userbyid(proowner) FROM pg_proc WHERE proname='owned_fn'", "routine_owner");
    try run("SET ROLE routine_leaf");
    try expect("SELECT owned_fn(4)", "5");
    try run("CALL owned_proc()");
    try fails("ALTER FUNCTION owned_fn(INT) OWNER TO CURRENT_USER", error.InsufficientPrivilege);
    try run("RESET ROLE");
    try fails("ALTER FUNCTION owned_proc() OWNER TO ramsql", error.WrongObjectType);
    try fails("ALTER FUNCTION owned_fn(INT) OWNER TO PUBLIC", error.UndefinedObject);
    try fails("ALTER FUNCTION owned_fn(INT) OWNER TO missing_routine_owner", error.UndefinedObject);
    const transaction = try db.begin();
    try statement(transaction, "ALTER FUNCTION owned_fn(INT) OWNER TO ramsql");
    db.abort(transaction);
    try expect("SELECT pg_get_userbyid(proowner) FROM pg_proc WHERE proname='owned_fn'", "routine_owner");
    const reader = try db.begin();
    try db.beginModes(reader, .{ .read_only = true });
    try statementFails(reader, "ALTER FUNCTION owned_fn(INT) OWNER TO ramsql", error.ReadOnlyTransaction);
    db.abort(reader);
    try run("SET ROLE routine_owner");
    try run("REVOKE EXECUTE ON FUNCTION owned_fn(INT) FROM routine_reader CASCADE");
    try run("RESET ROLE");
    try run("SET ROLE routine_leaf");
    try fails("SELECT owned_fn(4)", error.InsufficientPrivilege);
    try run("CALL owned_proc()");
    try run("RESET ROLE");
    try sameState(&.{"SELECT proname,pg_get_userbyid(proowner),proacl::text FROM pg_proc WHERE pronamespace=2200 ORDER BY proname"});
}

fn ruleAndTriggerDiscovery() !void {
    reset();
    const owner = "acl_owner_aaaaaaaaaaaaaaaaaaaaaa";
    try run("CREATE ROLE " ++ owner);
    try expect("SELECT pg_typeof(acldefault('f',oid))::text,acldefault('f',oid)::text FROM pg_roles WHERE rolname='" ++ owner ++ "'", "aclitem[]|{=X/" ++ owner ++ "," ++ owner ++ "=X/" ++ owner ++ "}");
    try expect("SELECT pg_get_ruledef(0::oid),pg_get_ruledef(NULL::oid)", "NULL|NULL");
    try run("CREATE TABLE metadata_table_aaaaaaaaaaaaaaaa(id INT,v INT)");
    try run("CREATE RULE metadata_rule_bbbbbbbbbbbbbbbbb AS ON DELETE TO metadata_table_aaaaaaaaaaaaaaaa WHERE (OLD.id>0) DO INSTEAD NOTHING");
    try expect("SELECT length(pg_get_ruledef(oid))>128 FROM pg_rewrite WHERE rulename='metadata_rule_bbbbbbbbbbbbbbbbb'", "t");
    try expect("SELECT definition=pg_get_ruledef(r.oid) FROM pg_rules q JOIN pg_rewrite r ON q.rulename=r.rulename WHERE q.schemaname <> 'pg_catalog'", "t");
    var short_result: DB.Result = .{};
    var short_values: [8]u8 = undefined;
    short_result.bindValueMemory(&short_values);
    const csn = db.csn;
    if (db.execute("SELECT pg_get_ruledef(oid) FROM pg_rewrite", &short_result)) |_| return error.DefinitionValueBudgetIgnored else |err| try check(err == error.WorkspaceCapacity);
    try check(db.csn == csn and db.usage().transactions == 0);
    try run("CREATE FUNCTION trigger_function_aaaaaaaaaaaaaaa() RETURNS TRIGGER LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END'");
    try run("SET search_path=''");
    try fails("CREATE TRIGGER missing_path BEFORE INSERT ON public.metadata_table_aaaaaaaaaaaaaaaa FOR EACH ROW EXECUTE FUNCTION trigger_function_aaaaaaaaaaaaaaa()", error.UndefinedFunction);
    try run("CREATE TRIGGER trigger_name_bbbbbbbbbbbbbbbbbbb BEFORE INSERT ON public.metadata_table_aaaaaaaaaaaaaaaa FOR EACH ROW EXECUTE FUNCTION public.trigger_function_aaaaaaaaaaaaaaa()");
    try expect("SELECT length(pg_catalog.pg_get_triggerdef(oid,false))>128 FROM pg_catalog.pg_trigger WHERE tgname='trigger_name_bbbbbbbbbbbbbbbbbbb'", "t");
    try expectColumn("SELECT tgenabled FROM pg_catalog.pg_trigger", "tgenabled", 18, "O");
    const definition = try query(&db, "SELECT pg_catalog.pg_get_triggerdef(oid,false) FROM pg_catalog.pg_trigger");
    var copied: [4096]u8 = undefined;
    @memcpy(copied[0..definition.len], definition);
    try run("DROP TRIGGER trigger_name_bbbbbbbbbbbbbbbbbbb ON public.metadata_table_aaaaaaaaaaaaaaaa");
    try run(copied[0..definition.len]);
    try run("RESET search_path");
    try sameState(&.{"SELECT pg_get_ruledef(oid) FROM pg_rewrite", "SELECT pg_get_triggerdef(oid),tgenabled FROM pg_trigger"});
}

fn routineDefaultWalValidation() !void {
    reset();
    try run("CREATE ROLE wal_default");
    try run("CREATE ROLE wal_scope");
    var result: DB.Result = .{};
    try db.execute("SELECT oid FROM pg_roles WHERE rolname='wal_default'", &result);
    const grantee: u32 = @intCast(result.row(0)[0].integer);
    try db.execute("SELECT oid FROM pg_roles WHERE rolname='wal_scope'", &result);
    const scope: u32 = @intCast(result.row(0)[0].integer);
    var used: usize = 0;
    try db.executeChanges("ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON FUNCTIONS TO wal_default WITH GRANT OPTION", &result, &record, &used, null, null);
    // Object kind, OID, owner-role target, grantee, sub-key, grantor.
    var key: [21]u8 = @splat(0);
    key[0] = 24;
    std.mem.writeInt(u32, key[5..9], 10, .little);
    std.mem.writeInt(u32, key[9..13], grantee, .little);
    std.mem.writeInt(u32, key[17..21], 10, .little);
    try check(std.mem.count(u8, record[0..used], &key) == 1);
    const at = std.mem.indexOf(u8, record[0..used], &key).?;
    const before = replica.csn;
    var bad: [65536]u8 = undefined;
    for (0..5) |variant| {
        @memcpy(bad[0..used], record[0..used]);
        switch (variant) {
            0 => std.mem.writeInt(u32, bad[at + 21 ..][0..4], (1 << 31) | (1 << 7), .little),
            1 => std.mem.writeInt(u32, bad[at + 9 ..][0..4], 0x0fffffff, .little),
            2 => {
                std.mem.writeInt(u32, bad[at + 5 ..][0..4], scope, .little);
                std.mem.writeInt(u32, bad[at + 17 ..][0..4], scope, .little);
            },
            // A nonexistent namespace and a valid namespace without the
            // matching scoped parent both fail before publication.
            3 => std.mem.writeInt(u32, bad[at + 13 ..][0..4], 0x0fffffff, .little),
            else => std.mem.writeInt(u32, bad[at + 13 ..][0..4], 2200, .little),
        }
        if (replica.applyChangeRecord(bad[0..used], &scratch)) |_| return error.InvalidRoutineDefaultsAccepted else |err|
            try check(err == if (variant == 0) error.InvalidChangeRecord else error.ChangeRecordConflict);
        try check(replica.csn == before);
        try same(try query(&replica, "SELECT count(*) FROM pg_default_acl"), "0");
    }
    try replica.applyChangeRecord(record[0..used], &scratch);
    records_applied += 1;
    try sameState(&.{"SELECT defaclacl::text FROM pg_default_acl WHERE defaclobjtype='f'"});
}

fn viewReplacement() !void {
    reset();
    try run("CREATE TABLE view_source (id INT,v INT)");
    try run("INSERT INTO view_source VALUES (1,7),(2,-3)");
    // OR REPLACE also creates an absent view. An existing view keeps its OID.
    try completes("CREATE OR REPLACE VIEW replace_me AS SELECT id,v FROM view_source", .create_view, 0);
    var oid_result: DB.Result = .{};
    try db.execute("SELECT 'replace_me'::regclass::oid", &oid_result);
    const oid = oid_result.row(0)[0].integer;
    try run("CREATE VIEW replace_child AS SELECT id,v FROM replace_me");
    try completes("CREATE OR REPLACE VIEW replace_me AS SELECT id,v*2 AS v FROM view_source WHERE v>0", .create_view, 0);
    try expect("SELECT id,v FROM replace_me", "1|14");
    try expect("SELECT id,v FROM replace_child", "1|14");
    try db.execute("SELECT 'replace_me'::regclass::oid", &oid_result);
    try check(oid_result.row(0)[0].integer == oid);
    try rejects("CREATE OR REPLACE VIEW replace_me AS SELECT id FROM view_source", error.InvalidTableDefinition, "SELECT id,v FROM replace_me", "1|14");
    try rejects("CREATE OR REPLACE VIEW replace_me AS SELECT id,v AS renamed FROM view_source", error.InvalidTableDefinition, "SELECT id,v FROM replace_me", "1|14");
    try rejects("CREATE OR REPLACE VIEW replace_me AS SELECT id,v::bigint AS v FROM view_source", error.InvalidTableDefinition, "SELECT id,v FROM replace_me", "1|14");
    // A replacement may add columns; a dependent view's `*` was expanded
    // when that view was created and keeps its row shape.
    try run("CREATE VIEW widened AS SELECT id,v FROM view_source WHERE v>0");
    try run("CREATE VIEW widened_child AS SELECT * FROM widened");
    try run("CREATE OR REPLACE VIEW widened AS SELECT id,v,v+1 AS extra FROM view_source WHERE v>0");
    try expect("SELECT * FROM widened", "1|7|8");
    try expect("SELECT * FROM widened_child", "1|7");
    try sameState(&.{ "SELECT * FROM widened", "SELECT * FROM widened_child" });
    try run("DROP VIEW widened_child");
    try run("DROP VIEW widened");
    try fails("CREATE OR REPLACE VIEW view_source AS SELECT 1 AS id", error.WrongObjectType);
    try run("CREATE MATERIALIZED VIEW replace_mat AS SELECT 1 AS id");
    try fails("CREATE OR REPLACE VIEW replace_mat AS SELECT 1 AS id", error.WrongObjectType);
    try run("CREATE OR REPLACE VIEW replace_me AS SELECT id,v FROM replace_me");
    try fails("SELECT * FROM replace_me", error.InvalidObjectDefinition);
    try same(try query(&replica, "SELECT 1"), "1");
    try run("CREATE OR REPLACE VIEW replace_me AS SELECT id,v*2 AS v FROM view_source WHERE v>0");
    try run("CREATE OR REPLACE VIEW replace_me AS SELECT id,v FROM replace_child");
    try fails("SELECT * FROM replace_child", error.InvalidObjectDefinition);
    try run("CREATE OR REPLACE VIEW replace_me AS SELECT id,v*2 AS v FROM view_source WHERE v>0");
    // Repeated siblings are not recursive expansion.
    try expect("SELECT a.id,b.v FROM replace_me a JOIN replace_me b ON a.id=b.id", "1|14");
    try run("CREATE ROLE view_reader");
    try run("GRANT SELECT ON replace_me TO view_reader");
    try run("SET ROLE view_reader");
    try fails("CREATE OR REPLACE VIEW replace_me AS SELECT id,v FROM view_source", error.InsufficientPrivilege);
    try run("RESET ROLE");
    try run("CREATE ROLE view_owner");
    try run("GRANT SELECT ON view_source TO view_owner");
    try run("CREATE SCHEMA \"Owner Views\" AUTHORIZATION view_owner");
    try run("CREATE VIEW \"Owner Views\".owned AS SELECT id,v FROM public.view_source");
    try run("ALTER TABLE \"Owner Views\".owned OWNER TO view_owner");
    try run("SET ROLE view_owner");
    try run("CREATE OR REPLACE VIEW \"Owner Views\".owned AS SELECT id,v*2 AS v FROM public.view_source WHERE v>0");
    try run("RESET ROLE");
    try expect("SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid='\"Owner Views\".owned'::regclass", "view_owner");
    try run("CREATE VIEW public_owned AS SELECT id,v FROM view_source");
    try run("ALTER TABLE public_owned OWNER TO view_owner");
    try run("SET ROLE view_owner");
    try rejects("CREATE OR REPLACE VIEW public_owned AS SELECT id,v+20 AS v FROM view_source", error.InsufficientPrivilege, "SELECT id,v FROM public_owned ORDER BY id", "1|7;2|-3");
    try run("RESET ROLE");
    try run("DROP VIEW public_owned");
    try run("SET ROLE view_reader");
    try expect("SELECT id,v FROM replace_me", "1|14");
    try run("RESET ROLE");
    const transaction = try db.begin();
    try statement(transaction, "CREATE OR REPLACE VIEW replace_me AS SELECT id,v+1 AS v FROM view_source");
    try same(try rows(transaction, "SELECT id,v FROM replace_child ORDER BY id"), "1|8;2|-2");
    db.abort(transaction);
    try expect("SELECT id,v FROM replace_child", "1|14");
    try run("CREATE SCHEMA \"View Space\"");
    try run("CREATE OR REPLACE VIEW \"View Space\".\"Replacement View\" (\"Quoted ID\",\"Value\") AS SELECT id,v FROM public.view_source");
    try run("CREATE OR REPLACE VIEW \"View Space\".\"Replacement View\" (\"Quoted ID\",\"Value\") AS SELECT id,v+10 FROM public.view_source");
    try expect("SELECT \"Quoted ID\",\"Value\" FROM \"View Space\".\"Replacement View\" ORDER BY \"Quoted ID\"", "1|17;2|7");
    try sameState(&.{
        "SELECT 'replace_me'::regclass::oid",
        "SELECT id,v FROM \"Owner Views\".owned",
        "SELECT id,v FROM replace_child",
        "SELECT \"Quoted ID\",\"Value\" FROM \"View Space\".\"Replacement View\" ORDER BY \"Quoted ID\"",
        "SELECT pg_get_ruledef(oid) FROM pg_rewrite WHERE ev_class='replace_me'::regclass",
    });
    try run("DROP VIEW replace_child");
    try run("CREATE OR REPLACE VIEW replace_me AS SELECT id,v,v+1 AS extra FROM view_source");
    try expect("SELECT id,v,extra FROM replace_me ORDER BY id", "1|7|8;2|-3|-2");
    try sameState(&.{"SELECT id,v,extra FROM replace_me ORDER BY id"});
    const reader = try db.begin();
    const writer = try db.begin();
    try statement(reader, "SELECT id,v,extra FROM replace_me");
    const replacement = "CREATE OR REPLACE VIEW replace_me AS SELECT id,v+100 AS v,v+1 AS extra FROM view_source";
    try parks(writer, replacement);
    db.abort(reader);
    _ = try resumed(writer, replacement);
    try commit(writer);
    try sameState(&.{"SELECT id,v,extra FROM replace_me ORDER BY id", "SELECT pg_get_userbyid(relowner) FROM pg_class WHERE relname='replace_me'"});
    try expect("SELECT id,v,extra FROM replace_me ORDER BY id", "1|107|8;2|97|-2");
}

fn longViewDefinitions() !void {
    reset();
    try run("CREATE TABLE long_source(id INT,v INT)");
    try run("INSERT INTO long_source VALUES (1,7),(2,-3)");
    // This actual SELECT exceeds a default 128-byte data cell, without
    // relying on removable comments or padding. Its metadata must own it.
    try run("CREATE VIEW long_definition AS SELECT id,v FROM public.long_source WHERE long_source.id=1 OR long_source.id=2 OR long_source.id=3 OR long_source.id=4 OR long_source.id=5 OR long_source.id=6 OR long_source.id=7 OR long_source.id=8");
    try expect("SELECT id,v FROM long_definition ORDER BY id", "1|7;2|-3");
    try expect("SELECT length(pg_get_viewdef('long_definition'::regclass))>128", "t");
    try expect("SELECT length(definition)>128 FROM pg_views WHERE viewname='long_definition'", "t");
    var held: DB.Result = .{};
    var held_values: [4096]u8 = undefined;
    held.bindValueMemory(&held_values);
    try db.execute("SELECT definition FROM pg_views WHERE viewname='long_definition'", &held);
    try run("CREATE OR REPLACE VIEW long_definition AS SELECT id,v+1 AS v FROM public.long_source WHERE long_source.id=1 OR long_source.id=2 OR long_source.id=3 OR long_source.id=4 OR long_source.id=5 OR long_source.id=6 OR long_source.id=7 OR long_source.id=8");
    try expect("SELECT id,v FROM long_definition ORDER BY id", "1|8;2|-2");
    try run("CREATE MATERIALIZED VIEW long_materialized AS SELECT id,v*3 AS v FROM public.long_source WHERE long_source.id=1 OR long_source.id=2 OR long_source.id=3 OR long_source.id=4 OR long_source.id=5 OR long_source.id=6 OR long_source.id=7 OR long_source.id=8");
    try expect("SELECT id,v FROM long_materialized ORDER BY id", "1|21;2|-9");
    try expect("SELECT length(definition)>128 FROM pg_matviews WHERE matviewname='long_materialized'", "t");
    // The held result keeps the replaced definition, as PostgreSQL 18.7
    // deparses it (pg_views.definition, catalog lane wave 6).
    try check(std.mem.startsWith(u8, held.row(0)[0].text.slice(), " SELECT id,\n    v\n   FROM long_source\n  WHERE ((id = 1) OR"));
    var count: DB.Result = .{};
    try db.execute("SELECT count(*) FROM pg_views WHERE schemaname NOT IN ('pg_catalog', 'information_schema')", &count);
    try check(count.row(0)[0].integer == 1);
    try sameState(&.{
        "SELECT id,v FROM long_definition ORDER BY id",
        "SELECT pg_get_viewdef('long_definition'::regclass)",
        "SELECT pg_get_ruledef(oid) FROM pg_rewrite WHERE ev_class='long_definition'::regclass",
        "SELECT id,v FROM long_materialized ORDER BY id",
    });
}

fn viewReplacementWithHooks() !void {
    reset();
    try run("CREATE TABLE hook_source(id INT PRIMARY KEY,v INT)");
    try run("INSERT INTO hook_source VALUES (1,5)");
    try run("CREATE VIEW hook_view AS SELECT id,v FROM hook_source");
    try run("CREATE FUNCTION view_hook() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN UPDATE hook_source SET v=NEW.v WHERE id=OLD.id; RETURN NEW; END$$");
    try run("CREATE TRIGGER replacement_hook INSTEAD OF UPDATE ON hook_view FOR EACH ROW EXECUTE FUNCTION view_hook()");
    const trigger_definition = "SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE tgname='replacement_hook'";
    const pretty_trigger = "SELECT pg_get_triggerdef(oid,true) FROM pg_trigger WHERE tgname='replacement_hook'";
    try expect("SELECT tgtype FROM pg_trigger WHERE tgname='replacement_hook'", "81");
    try expect(trigger_definition, "CREATE TRIGGER replacement_hook INSTEAD OF UPDATE ON public.hook_view FOR EACH ROW EXECUTE FUNCTION view_hook()");
    try expect(pretty_trigger, "CREATE TRIGGER replacement_hook INSTEAD OF UPDATE ON hook_view FOR EACH ROW EXECUTE FUNCTION view_hook()");
    try run("CREATE OR REPLACE VIEW hook_view AS SELECT id,v+10 AS v FROM hook_source");
    try completes("UPDATE hook_view SET v=99 WHERE id=1", .update, 1);
    try expect("SELECT v FROM hook_source", "99");
    try expect("SELECT v FROM hook_view", "109");
    try run("CREATE RULE keep_hook_rows AS ON DELETE TO hook_view DO INSTEAD NOTHING");
    try run("CREATE OR REPLACE VIEW hook_view AS SELECT id,v*2 AS v FROM hook_source");
    try completes("DELETE FROM hook_view", .delete, 0);
    try expect("SELECT v FROM hook_source", "99");
    try expect("SELECT v FROM hook_view", "198");
    try expect(trigger_definition, "CREATE TRIGGER replacement_hook INSTEAD OF UPDATE ON public.hook_view FOR EACH ROW EXECUTE FUNCTION view_hook()");
    try sameState(&.{
        "SELECT v FROM hook_source",
        "SELECT v FROM hook_view",
        "SELECT tgname FROM pg_trigger WHERE tgrelid='hook_view'::regclass",
        trigger_definition,
        pretty_trigger,
        "SELECT rulename FROM pg_rewrite WHERE ev_class='hook_view'::regclass ORDER BY rulename",
    });
}

fn viewReturnRuleDiscovery() !void {
    reset();
    try run("CREATE SCHEMA \"Rule Space\"");
    try run("CREATE TABLE rule_source (\"a\"\"b\" INT,v INT)");
    try run("INSERT INTO rule_source VALUES (1,7),(2,-3)");
    try run("CREATE VIEW \"Rule Space\".\"The Returning View\" (\"Renamed Column\",v) AS SELECT \"a\"\"b\" AS \"old name\",v FROM public.rule_source WHERE v>0");
    const probe = "SELECT pg_get_ruledef(r.oid) FROM pg_rewrite r JOIN pg_class c ON c.oid=r.ev_class WHERE c.relname='The Returning View'";
    // PostgreSQL 18.7's deparsed _RETURN rules (catalog lane, wave 6).
    const returning = "CREATE RULE \"_RETURN\" AS\n    ON SELECT TO \"Rule Space\".\"The Returning View\" DO INSTEAD  SELECT \"a\"\"b\" AS \"Renamed Column\",\n    v\n   FROM rule_source\n  WHERE (v > 0);";
    try expect(probe, returning);
    try expect("SELECT count(*) FROM pg_rules WHERE schemaname <> 'pg_catalog'", "0");
    try expect("SELECT pg_get_ruledef('public.rule_source'::regclass)", "NULL");
    try expect("SELECT \"Renamed Column\",v FROM \"Rule Space\".\"The Returning View\"", "1|7");
    var result: DB.Result = .{};
    var short_values: [8]u8 = undefined;
    result.bindValueMemory(&short_values);
    const before = db.csn;
    if (db.execute(probe, &result)) |_| return error.ReturnRuleBudgetIgnored else |err| try check(err == error.WorkspaceCapacity);
    try check(db.csn == before and db.usage().transactions == 0);
    try expect(probe, returning);
    try run("CREATE MATERIALIZED VIEW rule_mat AS SELECT 1 AS n");
    try expect("SELECT pg_get_ruledef(oid,true) FROM pg_rewrite WHERE ev_class='rule_mat'::regclass", "CREATE RULE \"_RETURN\" AS\n    ON SELECT TO rule_mat DO INSTEAD  SELECT 1 AS n;");
    try run("SET quote_all_identifiers=on");
    try expect("SELECT pg_get_ruledef(oid,true) FROM pg_rewrite WHERE ev_class='public.rule_mat'::regclass", "CREATE RULE \"_RETURN\" AS\n    ON SELECT TO \"rule_mat\" DO INSTEAD  SELECT 1 AS \"n\";");
    try run("RESET quote_all_identifiers");
    try run("DROP VIEW \"Rule Space\".\"The Returning View\"");
    try run("CREATE VIEW \"Rule Space\".\"The Returning View\" AS SELECT \"a\"\"b\" AS \"Renamed Column\",v FROM public.rule_source WHERE v>=7");
    try expect(probe, "CREATE RULE \"_RETURN\" AS\n    ON SELECT TO \"Rule Space\".\"The Returning View\" DO INSTEAD  SELECT \"a\"\"b\" AS \"Renamed Column\",\n    v\n   FROM rule_source\n  WHERE (v >= 7);");
    const transaction = try db.begin();
    try statement(transaction, "DROP VIEW \"Rule Space\".\"The Returning View\"");
    try same(try rows(transaction, "SELECT count(*) FROM pg_rewrite WHERE ev_class=(SELECT oid FROM pg_class WHERE relname='The Returning View')"), "0");
    db.abort(transaction);
    try expect("SELECT count(*) FROM pg_rewrite WHERE ev_class=(SELECT oid FROM pg_class WHERE relname='The Returning View')", "1");
    try sameState(&.{probe, "SELECT pg_get_ruledef(oid,true) FROM pg_rewrite WHERE ev_class='rule_mat'::regclass"});
    try run("DROP VIEW \"Rule Space\".\"The Returning View\"");
    try expect("SELECT count(*) FROM pg_rewrite WHERE rulename='_RETURN'", "1");
    try run("DROP MATERIALIZED VIEW rule_mat");
    try expect("SELECT count(*) FROM pg_rewrite", "0");
}

/// COST is stored, shown, kept by the change record and orders a WHERE's
/// conditions (order_qual_clauses).
fn routineCosts() !void {
    reset();
    try run("CREATE FUNCTION cost_plain(x INT) RETURNS BOOL LANGUAGE SQL AS 'SELECT x > 0'");
    try run("CREATE FUNCTION cost_low(x INT) RETURNS BOOL COST 0.0000001 LANGUAGE plpgsql AS 'BEGIN RETURN x > 0; END'");
    try run("CREATE FUNCTION cost_set(x INT) RETURNS BOOL LANGUAGE plpgsql COST 5 AS 'BEGIN RETURN x > 0; END'");
    const costs = "SELECT proname, procost FROM pg_proc WHERE proname LIKE 'cost%' ORDER BY proname";
    try expect(costs, "cost_low|1e-07;cost_plain|100;cost_set|5");
    try sameState(&.{costs});
    const shown = "SELECT pg_get_functiondef('cost_set(int)'::regprocedure) LIKE '%COST 5%', pg_get_functiondef('cost_plain(int)'::regprocedure) LIKE '%COST%'";
    try expect(shown, "t|f");
    try run("ALTER FUNCTION cost_plain(INT) COST 7");
    try run("CREATE OR REPLACE FUNCTION cost_set(x INT) RETURNS BOOL LANGUAGE plpgsql AS 'BEGIN RETURN x > 0; END'");
    try expect(costs, "cost_low|1e-07;cost_plain|7;cost_set|100");
    try sameState(&.{ costs, shown });
    try rejects("ALTER FUNCTION cost_plain(INT) COST 0", error.InvalidParameterValue, costs, "cost_low|1e-07;cost_plain|7;cost_set|100");
}

/// A setting longer than a text cell (128 bytes) reads back whole, and
/// pg_proc's other rows with it (rules.sql's func_with_set_params).
fn longSetting() !void {
    reset();
    const item = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try run("CREATE FUNCTION ls() RETURNS integer LANGUAGE sql SET search_path TO pg_catalog, '" ++ item ++ "', '" ++ item ++ "', 'Mixed Case' AS 'SELECT 1'");
    try expect("SELECT count(*) FROM pg_proc WHERE proname = 'ls'", "1");
    try expect("SELECT cardinality(proconfig) FROM pg_proc WHERE proname = 'ls'", "1");
    try expect("SELECT length(proconfig::text) > 128, proconfig::text LIKE '%Mixed Case%' FROM pg_proc WHERE proname = 'ls'", "t|t");
}

pub fn main() !void {
    try longSetting();
    try routineCosts();
    try routineDiscovery();
    try executeLists();
    try routineDelegation();
    try routineGrantWalValidation();
    try routineGrantCapacity();
    try routineReadOnly();
    try routineQualification();
    try routineDefaultPrivileges();
    try routineSchemaDefaults();
    try routineDefaultCapacity();
    try routineSlotsPast255();
    try routineDefaultWalValidation();
    try routineOwnership();
    try viewReplacement();
    try viewReplacementWithHooks();
    try longViewDefinitions();
    try viewReturnRuleDiscovery();
    try ruleAndTriggerDiscovery();
    try bodyValidationSetting();
    try oraclePrograms();
    try sqlFunctions();
    try plpgsqlFunctions();
    try proceduresAndDo();
    try triggers();
    try triggerDefinitions();
    try rules();
    try updatableViews();
    try concurrency();
    try workControl();
    try capacity();
    try changeRecords();
    std.debug.print("routines: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}
