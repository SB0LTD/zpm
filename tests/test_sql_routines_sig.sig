//! Routine signature and execution contracts (conformance lane B11, wave 4,
//! routines-sig lane, docs/SQL_ROUTINES.md): exception diagnostics
//! (SQLSTATE, SQLERRM, GET STACKED DIAGNOSTICS, ASSERT), schema-qualified
//! routines and search_path resolution, parameter modes (OUT, INOUT,
//! VARIADIC), DEFAULT values and named arguments, set-returning routines,
//! SECURITY DEFINER and SET clauses, and transaction control in procedures.
//! Each section checks values (PostgreSQL text output), column names and
//! type OIDs, exact errors (SQLSTATE through the error name), atomicity
//! after a failure and replay: every committed record is applied to a
//! replica that must answer every probe exactly like the primary. Every
//! expectation was checked against native PostgreSQL 18.7.
//! The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 8, .columns = 8, .rows_per_table = 32, .name_bytes = 32, .text_bytes = 128, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 2, .expr_nodes = 1024, .routines = 96, .triggers = 2, .rules = 1, .routine_args = 6, .routine_bytes = 768, .schemas = 4, .work_rows = 512 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var records_applied: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("routines-sig contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.RoutinesSigContractFailed;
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

/// Column names (`a,b`) and type OIDs of a replicated statement, then
/// its rows.
fn expectColumns(source: []const u8, names: []const u8, oids: []const u32, wanted: []const u8) !void {
    const result = try replicate(source);
    var joined: [256]u8 = undefined;
    var at: usize = 0;
    for (0..result.column_count) |column| {
        if (column != 0) {
            joined[at] = ',';
            at += 1;
        }
        const name = result.column_names[column].slice();
        @memcpy(joined[at..][0..name.len], name);
        at += name.len;
    }
    try same(joined[0..at], names);
    try check(result.column_count == oids.len);
    for (oids, 0..) |oid, column| {
        if (sql.typeOid(result.column_types[column]) != oid) std.debug.print("{s}: column {d} type {d}\n", .{ source, column, sql.typeOid(result.column_types[column]) });
        try check(sql.typeOid(result.column_types[column]) == oid);
    }
    try same(try render(&result), wanted);
}

/// Autocommit on the primary; its change record (if any) is applied to the
/// replica. Returns the completed statement's result.
fn replicate(source: []const u8) !DB.Result {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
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

/// A replicated statement and its rendered result rows.
fn runRows(source: []const u8, wanted: []const u8) !void {
    const result = try replicate(source);
    try same(try render(&result), wanted);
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

fn statement(slot: u16, source: []const u8) !void {
    var result: DB.Result = .{};
    db.statement(slot, source, &result, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn rows(slot: u16, source: []const u8) ![]const u8 {
    var result: DB.Result = .{};
    result.bindValueMemory(&query_values);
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
    try check(db.oid_counter == replica.oid_counter);
}

// ---- exception diagnostics ---------------------------------------------

fn diagnostics() !void {
    try run("CREATE TABLE log7 (id INT, v TEXT)");
    try run(
        \\CREATE FUNCTION diag(x INT) RETURNS TEXT LANGUAGE plpgsql AS $$
        \\BEGIN
        \\  PERFORM 1 / x;
        \\  RETURN 'ok';
        \\EXCEPTION WHEN OTHERS THEN
        \\  RETURN sqlstate || '|' || sqlerrm;
        \\END$$
    );
    try expect("SELECT diag(0), diag(1)", "22012|division by zero|ok");
    try run(
        \\CREATE FUNCTION stacked() RETURNS TEXT LANGUAGE plpgsql AS $$
        \\DECLARE s TEXT; m TEXT; d TEXT; h TEXT; c TEXT; t TEXT;
        \\BEGIN
        \\  RAISE EXCEPTION 'bad %, %%', 42 USING DETAIL = 'dd', HINT = 'hh', COLUMN = 'cc', TABLE = 'tt';
        \\EXCEPTION WHEN raise_exception THEN
        \\  GET STACKED DIAGNOSTICS s = RETURNED_SQLSTATE, m = MESSAGE_TEXT, d = PG_EXCEPTION_DETAIL, h = PG_EXCEPTION_HINT, c = COLUMN_NAME, t = TABLE_NAME;
        \\  RETURN s || '|' || m || '|' || d || '|' || h || '|' || c || '|' || t;
        \\END$$
    );
    try expect("SELECT stacked()", "P0001|bad 42, %|dd|hh|cc|tt");
    try run(
        \\CREATE FUNCTION codes(k INT) RETURNS TEXT LANGUAGE plpgsql AS $$
        \\BEGIN
        \\  IF k = 1 THEN RAISE division_by_zero; END IF;
        \\  IF k = 2 THEN RAISE SQLSTATE '22003'; END IF;
        \\  IF k = 3 THEN RAISE EXCEPTION USING ERRCODE = 'unique_violation', MESSAGE = 'dup'; END IF;
        \\  IF k = 4 THEN RAISE EXCEPTION 'plain'; END IF;
        \\  IF k = 5 THEN RAISE EXCEPTION USING ERRCODE = '22012'; END IF;
        \\  IF k = 6 THEN ASSERT k = 0, 'k is ' || k; END IF;
        \\  IF k = 7 THEN ASSERT false; END IF;
        \\  RETURN 'none';
        \\EXCEPTION
        \\  WHEN data_exception THEN RETURN 'class 22: ' || sqlstate || '|' || sqlerrm;
        \\  WHEN assert_failure THEN RETURN 'assert: ' || sqlstate || '|' || sqlerrm;
        \\  WHEN OTHERS THEN RETURN 'others: ' || sqlstate || '|' || sqlerrm;
        \\END$$
    );
    try expect("SELECT k, codes(k) FROM generate_series(1, 8) k",
        "1|class 22: 22012|division_by_zero;2|class 22: 22003|22003;3|others: 23505|dup;4|others: P0001|plain;" ++
        "5|class 22: 22012|22012;6|assert: P0004|k is 6;7|assert: P0004|assertion failed;8|none");
    // OTHERS does not catch ASSERT_FAILURE (P0004 reaches the client).
    try run("CREATE FUNCTION others_assert() RETURNS TEXT LANGUAGE plpgsql AS $$BEGIN ASSERT 1 = 2; RETURN 'no'; EXCEPTION WHEN OTHERS THEN RETURN 'caught'; END$$");
    try fails("SELECT others_assert()", error.AssertFailure);
    try fails("DO $$BEGIN ASSERT NULL; END$$", error.AssertFailure);
    try run(
        \\CREATE FUNCTION nested_diag() RETURNS TEXT LANGUAGE plpgsql AS $$
        \\DECLARE r TEXT := '';
        \\BEGIN
        \\  BEGIN
        \\    PERFORM 1 / 0;
        \\  EXCEPTION WHEN OTHERS THEN
        \\    BEGIN
        \\      RAISE EXCEPTION 'inner';
        \\    EXCEPTION WHEN OTHERS THEN
        \\      r := r || sqlstate || ':' || sqlerrm || ';';
        \\    END;
        \\    r := r || sqlstate || ':' || sqlerrm;
        \\  END;
        \\  RETURN r;
        \\END$$
    );
    try expect("SELECT nested_diag()", "P0001:inner;22012:division by zero");
    try run(
        \\CREATE FUNCTION reraise() RETURNS TEXT LANGUAGE plpgsql AS $$
        \\BEGIN
        \\  BEGIN
        \\    RAISE EXCEPTION 'first' USING HINT = 'h1';
        \\  EXCEPTION WHEN OTHERS THEN
        \\    RAISE;
        \\  END;
        \\EXCEPTION WHEN OTHERS THEN
        \\  DECLARE h TEXT; BEGIN GET STACKED DIAGNOSTICS h = PG_EXCEPTION_HINT; RETURN sqlerrm || '|' || h; END;
        \\END$$
    );
    try expect("SELECT reraise()", "first|h1");
    try run("CREATE FUNCTION outside() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE s TEXT; BEGIN GET STACKED DIAGNOSTICS s = RETURNED_SQLSTATE; RETURN s; END$$");
    try fails("SELECT outside()", error.StackedDiagnosticsAccessedWithoutActiveHandler);
    try run("CREATE FUNCTION nullmsg() RETURNS TEXT LANGUAGE plpgsql AS $$BEGIN RAISE EXCEPTION USING MESSAGE = NULL; END$$");
    try fails("SELECT nullmsg()", error.NullValueNotAllowed);
    // Definition errors (PostgreSQL compiles the body at CREATE).
    // MESSAGE beside a format string is 42601 when the RAISE runs
    // (exec_stmt_raise's SET_RAISE_OPTION_TEXT; r7 types lane).
    try run("CREATE FUNCTION usemsg() RETURNS TEXT LANGUAGE plpgsql AS $$BEGIN RAISE EXCEPTION 'x' USING MESSAGE = 'y'; END$$");
    try failsWith("SELECT usemsg()", error.Syntax, "RAISE option already specified: MESSAGE");
    // ERRCODE is evaluated when the RAISE runs (B11 wave 6, native 18.7).
    try run("CREATE FUNCTION unk() RETURNS TEXT LANGUAGE plpgsql AS $$BEGIN RAISE EXCEPTION USING ERRCODE = 'no_such_condition'; END$$");
    try fails("SELECT unk()", error.UndefinedObject);
    try fails("CREATE FUNCTION many() RETURNS TEXT LANGUAGE plpgsql AS $$BEGIN RAISE EXCEPTION 'a %%', 1; END$$", error.Syntax);
    // SQLSTATE / SQLERRM exist only inside a handler (42703).
    try fails("DO $$DECLARE x TEXT; BEGIN x := sqlstate; END$$", error.ColumnNotFound);
    // A procedure's handler sees the statement error and its writes roll back.
    try run(
        \\CREATE PROCEDURE logged(k INT) LANGUAGE plpgsql AS $$
        \\BEGIN
        \\  INSERT INTO log7 VALUES (k, 'before');
        \\  BEGIN
        \\    INSERT INTO log7 VALUES (k, 'inside');
        \\    PERFORM k / 0;
        \\  EXCEPTION WHEN division_by_zero THEN
        \\    INSERT INTO log7 VALUES (k, sqlstate || ' ' || sqlerrm);
        \\  END;
        \\END$$
    );
    try run("CALL logged(5)");
    try expect("SELECT id, v FROM log7 ORDER BY v", "5|22012 division by zero;5|before");
    try sameState(&.{ "SELECT id, v FROM log7 ORDER BY v", "SELECT diag(0), codes(3)" });
}

// ---- schema-qualified routines -----------------------------------------

fn schemas() !void {
    try run("CREATE SCHEMA s1");
    try run("CREATE SCHEMA s2");
    try run("CREATE TABLE s1.t (id INT)");
    try run("INSERT INTO s1.t VALUES (1)");
    try run("CREATE FUNCTION s1.f(a INT) RETURNS INT LANGUAGE sql AS 'SELECT a + 1'");
    try run("CREATE FUNCTION s2.f(a INT) RETURNS INT LANGUAGE sql AS 'SELECT a + 2'");
    try run("CREATE FUNCTION s2.f(a TEXT) RETURNS TEXT LANGUAGE sql AS $$SELECT a || '!'$$");
    try expect("SELECT s1.f(1), s2.f(1), s2.f('x')", "2|3|x!");
    // Neither schema is on the search path; a missing schema is 3F000.
    try fails("SELECT f(1)", error.UndefinedFunction);
    try fails("SELECT s9.f(1)", error.UndefinedSchema);
    try fails("CREATE FUNCTION s3.f(a INT) RETURNS INT LANGUAGE sql AS 'SELECT 1'", error.UndefinedSchema);
    try fails("CREATE FUNCTION s1.f(a INT) RETURNS INT LANGUAGE sql AS 'SELECT 0'", error.DuplicateFunction);
    try run("CREATE OR REPLACE FUNCTION s1.f(a INT) RETURNS INT LANGUAGE sql AS 'SELECT a + 10'");
    try expect("SELECT s1.f(1)", "11");
    try run("CREATE PROCEDURE s2.p(x INT) LANGUAGE plpgsql AS $$BEGIN INSERT INTO s1.t VALUES (x); END$$");
    try run("CALL s2.p(5)");
    try fails("CALL p(1)", error.UndefinedFunction);
    try fails("CALL s9.p(1)", error.UndefinedSchema);
    try expect("SELECT id FROM s1.t ORDER BY id", "1;5");
    try expect("SELECT (SELECT nspname FROM pg_namespace n WHERE n.oid = p.pronamespace), prokind FROM pg_proc p WHERE proname = 'f' ORDER BY 1, oid", "s1|f;s2|f;s2|f");
    try expect("SELECT (SELECT nspname FROM pg_namespace n WHERE n.oid = p.pronamespace), prokind FROM pg_proc p WHERE proname = 'p'", "s2|p");
    try sameState(&.{ "SELECT s1.f(1), s2.f(1), s2.f('x')", "SELECT id FROM s1.t ORDER BY id" });
    // DROP with signatures, IF EXISTS and an ambiguous name.
    try run("DROP FUNCTION s1.f(int)");
    try fails("DROP FUNCTION s1.f(int)", error.UndefinedFunction);
    try run("DROP FUNCTION IF EXISTS s1.f(int)");
    try run("DROP FUNCTION IF EXISTS s9.f(int)");
    try fails("DROP FUNCTION s9.f(int)", error.UndefinedSchema);
    try fails("DROP FUNCTION s2.f", error.AmbiguousFunction);
    try run("DROP FUNCTION s2.f(text)");
    try run("DROP FUNCTION s2.f");
    try fails("SELECT s2.f(1)", error.UndefinedFunction);
    // DROP SCHEMA: RESTRICT keeps routines (2BP01), CASCADE drops them first.
    try rejects("DROP SCHEMA s2", error.DependentObjects, "SELECT count(*) FROM pg_proc WHERE proname = 'p'", "1");
    try run("DROP SCHEMA s2 CASCADE");
    try expect("SELECT count(*) FROM pg_proc WHERE proname = 'f' OR proname = 'p'", "0");
    try sameState(&.{"SELECT count(*) FROM pg_proc WHERE proname = 'f' OR proname = 'p'"});
    // "$user" precedes public in the default search_path.
    try run("CREATE FUNCTION k() RETURNS TEXT LANGUAGE sql AS $$SELECT 'public'$$");
    try run("CREATE SCHEMA ramsql");
    try expect("SELECT k()", "public");
    try run("CREATE FUNCTION ramsql.k() RETURNS TEXT LANGUAGE sql AS $$SELECT 'user'$$");
    try expect("SELECT k(), public.k(), ramsql.k()", "user|public|user");
    try run("CREATE FUNCTION k2(a INT) RETURNS TEXT LANGUAGE sql AS $$SELECT 'k2'$$");
    try expect("SELECT (SELECT nspname FROM pg_namespace n WHERE n.oid = p.pronamespace) FROM pg_proc p WHERE proname = 'k2'", "ramsql");
    try run("DROP FUNCTION k");
    try expect("SELECT k()", "public");
    try run("DROP FUNCTION k");
    try fails("SELECT k()", error.UndefinedFunction);
    try run("DROP SCHEMA ramsql CASCADE");
    try expect("SELECT count(*) FROM pg_proc WHERE proname = 'k' OR proname = 'k2'", "0");
    // A trigger function in a schema; DROP SCHEMA CASCADE drops the trigger.
    try run("CREATE SCHEMA s1b");
    try run("CREATE TABLE tt (a INT)");
    try run("CREATE FUNCTION s1b.tf() RETURNS TRIGGER LANGUAGE plpgsql AS $$BEGIN NEW.a := NEW.a * 2; RETURN NEW; END$$");
    try run("CREATE TRIGGER tg BEFORE INSERT ON tt FOR EACH ROW EXECUTE FUNCTION s1b.tf()");
    try run("INSERT INTO tt VALUES (4)");
    try expect("SELECT a FROM tt", "8");
    try rejects("DROP SCHEMA s1b", error.DependentObjects, "SELECT count(*) FROM pg_trigger", "1");
    try run("DROP SCHEMA s1b CASCADE");
    try run("INSERT INTO tt VALUES (4)");
    try expect("SELECT a FROM tt ORDER BY a", "4;8");
    try sameState(&.{ "SELECT a FROM tt ORDER BY a", "SELECT count(*) FROM pg_trigger", "SELECT count(*) FROM pg_proc WHERE proname = 'tf'" });
    try run("DROP TABLE tt");
    try run("DROP TABLE s1.t");
    try run("DROP SCHEMA s1");
}

// ---- parameter modes, DEFAULT values and named arguments ---------------

fn parameters() !void {
    try run("CREATE FUNCTION fd(a INT, b INT DEFAULT 10, c TEXT DEFAULT 'z') RETURNS TEXT LANGUAGE sql AS $$SELECT a || ':' || b || ':' || c$$");
    try expect("SELECT fd(1), fd(1, 2), fd(1, 2, 'q')", "1:10:z|1:2:z|1:2:q");
    try fails("SELECT fd()", error.UndefinedFunction);
    // Named notation (=> and :=), mixed after positional arguments.
    try expect("SELECT fd(a => 1, c => 'n'), fd(1, c := 'm'), fd(c => 'k', a => 3)", "1:10:n|1:10:m|3:10:k");
    try fails("SELECT fd(a => 1, a => 2)", error.Syntax);
    try fails("SELECT fd(b => 1)", error.UndefinedFunction);
    try fails("SELECT fd(a => 1, 2)", error.Syntax);
    try fails("SELECT fd(zz => 1)", error.UndefinedFunction);
    try fails("SELECT abs(x => 1)", error.UndefinedFunction);
    // VARIADIC: trailing arguments become the array; VARIADIC passes one.
    try run("CREATE FUNCTION fv(VARIADIC xs INT[]) RETURNS INT LANGUAGE sql AS $$SELECT coalesce(array_length(xs, 1), 0)$$");
    try expect("SELECT fv(1, 2, 3), fv(5), fv(VARIADIC ARRAY[1, 2]), fv(VARIADIC ARRAY[]::INT[])", "3|1|2|0");
    try expect("SELECT fv(1, NULL), fv(VARIADIC NULL)", "2|0");
    try fails("SELECT fv()", error.UndefinedFunction);
    try fails("SELECT fv(ARRAY[1, 2])", error.UndefinedFunction);
    try fails("SELECT fv(VARIADIC ARRAY[1], 2)", error.Syntax);
    try run("CREATE FUNCTION fv2(a TEXT, VARIADIC xs INT[]) RETURNS TEXT LANGUAGE sql AS $$SELECT a || array_to_string(xs, ',')$$");
    try expect("SELECT fv2('p', 1, 2)", "p1,2");
    try run("CREATE FUNCTION x7(a INT, VARIADIC r TEXT[] DEFAULT '{}') RETURNS TEXT LANGUAGE sql AS $$SELECT a || ':' || array_to_string(r, ',')$$");
    try expect("SELECT x7(1), x7(1, 'p', 'q'), x7(2, VARIADIC ARRAY['z']), x7(a => 3, VARIADIC r => '{m}'), x7(3, VARIADIC r => '{m}')", "1:|1:p,q|2:z|3:m|3:m");
    // Named notation reaches a variadic function only with VARIADIC.
    try fails("SELECT x7(a => 2)", error.UndefinedFunction);
    try expect("SELECT x7(1, VARIADIC NULL)", "NULL");
    // Overloads: defaults make two candidates equal (42725); a candidate
    // without variadic expansion wins over one with it.
    try run("CREATE FUNCTION amb(a INT) RETURNS INT LANGUAGE sql AS 'SELECT 1'");
    try run("CREATE FUNCTION amb(a INT, b INT DEFAULT 0) RETURNS INT LANGUAGE sql AS 'SELECT 2'");
    try fails("SELECT amb(1)", error.AmbiguousFunction);
    try expect("SELECT amb(1, 2)", "2");
    try run("CREATE FUNCTION y3(a INT, b INT) RETURNS TEXT LANGUAGE sql AS $$SELECT 'ii'$$");
    try run("CREATE FUNCTION y3(a INT, VARIADIC b INT[]) RETURNS TEXT LANGUAGE sql AS $$SELECT 'iv'$$");
    try expect("SELECT y3(1, 2), y3(1, 2, 3)", "ii|iv");
    // OUT and INOUT: one result column is the function's value.
    try run("CREATE FUNCTION fo2(a INT, OUT b INT) LANGUAGE sql AS $$SELECT a + 1$$");
    try expectColumns("SELECT fo2(5)", "fo2", &.{23}, "6");
    try run("CREATE FUNCTION fpo(x INT, OUT y INT) LANGUAGE plpgsql AS $$BEGIN y := x * 3; END$$");
    try expect("SELECT fpo(4)", "12");
    try run("CREATE FUNCTION x6(INOUT a INT, b INT DEFAULT 5) LANGUAGE sql AS 'SELECT a + b'");
    try expect("SELECT x6(1), x6(1, 2), x6(b => 3, a => 1)", "6|3|4");
    try run("CREATE FUNCTION x10(a INT, OUT a TEXT) LANGUAGE sql AS $$SELECT 'z'$$");
    try expect("SELECT x10(1)", "z");
    // Several OUT parameters return a record: no record values here.
    try run("CREATE FUNCTION fio(INOUT a INT, OUT b INT) LANGUAGE plpgsql AS $$BEGIN a := a * 10; b := a + 1; END$$");
    // Several OUT parameters make a record value (B11 wave 5, composite lane).
    try expectColumns("SELECT fio(2)", "fio", &.{2249}, "(20,21)");
    // Definition rules (42P13) and DEFAULT analysis at CREATE.
    try fails("CREATE FUNCTION fdup(a INT, a INT) RETURNS INT LANGUAGE sql AS 'SELECT 1'", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION x12(INOUT a INT, OUT a TEXT) LANGUAGE sql AS $$SELECT 1, 'z'$$", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION x9(VARIADIC a INT[], b INT) RETURNS INT LANGUAGE sql AS 'SELECT 1'", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION fvbad(VARIADIC xs INT) RETURNS INT LANGUAGE sql AS $$SELECT 1$$", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION x14(a INT DEFAULT 1, b INT) RETURNS INT LANGUAGE sql AS 'SELECT 1'", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION x15(OUT b INT DEFAULT 1) RETURNS INT LANGUAGE sql AS 'SELECT 1'", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION fbad(OUT b INT) RETURNS TEXT LANGUAGE sql AS $$SELECT 1$$", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION fbad2(OUT b INT, OUT c INT) RETURNS INT LANGUAGE sql AS $$SELECT 1, 2$$", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION x2(OUT a INT) LANGUAGE plpgsql AS $$BEGIN RETURN 1; END$$", error.TypeMismatch);
    try fails("CREATE FUNCTION x1(a INT, b INT DEFAULT a) RETURNS INT LANGUAGE sql AS 'SELECT b'", error.ColumnNotFound);
    try fails("CREATE FUNCTION fdt(a INT DEFAULT 'x') RETURNS INT LANGUAGE sql AS 'SELECT a'", error.InvalidTextRepresentation);
    try fails("CREATE FUNCTION fdt2(a INT DEFAULT 'x'::TEXT) RETURNS INT LANGUAGE sql AS 'SELECT a'", error.TypeMismatch);
    try fails("CREATE FUNCTION x18(a INT DEFAULT (SELECT 1)) RETURNS INT LANGUAGE sql AS 'SELECT a'", error.UnsupportedStatement);
    try fails("CREATE FUNCTION x19(a INT DEFAULT sum(1)) RETURNS INT LANGUAGE sql AS 'SELECT a'", error.GroupingError);
    try run("CREATE FUNCTION fdt3(a INT DEFAULT 1.5) RETURNS INT LANGUAGE sql AS 'SELECT a'");
    try expect("SELECT fdt3()", "2");
    // Procedures: OUT parameters take placeholders; CALL returns them.
    try run("CREATE TABLE log2 (v INT)");
    try run("CREATE PROCEDURE po(a INT, OUT b INT, INOUT c INT) LANGUAGE plpgsql AS $$BEGIN b := a + 1; c := c * 2; INSERT INTO log2 VALUES (a); END$$");
    try expectColumns("CALL po(1, NULL, 5)", "b,c", &.{ 23, 23 }, "2|10");
    try runRows("CALL po(a => 2, b => NULL, c => 3)", "3|6");
    try fails("CALL po(1)", error.UndefinedFunction);
    try run("CREATE PROCEDURE pd(a INT, b INT DEFAULT 2) LANGUAGE plpgsql AS $$BEGIN INSERT INTO log2 VALUES (a + b); END$$");
    try run("CALL pd(1)");
    try run("CALL pd(b => 5, a => 10)");
    try run("CREATE PROCEDURE ps(a INT, OUT b INT) LANGUAGE sql AS $$INSERT INTO log2 VALUES (a); SELECT a * 100$$");
    try runRows("CALL ps(7, NULL)", "700");
    try expect("SELECT v FROM log2 ORDER BY v", "1;2;3;7;15");
    // A CALL inside a procedure assigns the outputs to its variables.
    try run("CREATE PROCEDURE nest(INOUT total INT) LANGUAGE plpgsql AS $$DECLARE r INT; BEGIN CALL po(total, r, total); total := total + r; END$$");
    try runRows("CALL nest(4)", "13");
    try run("CREATE PROCEDURE nest2() LANGUAGE plpgsql AS $$BEGIN CALL po(1, 5, 2); END$$");
    try fails("CALL nest2()", error.Syntax);
    // OR REPLACE keeps the result type and existing defaults; DROP and
    // the signature use the input types (OUT parameters are ignored).
    try fails("CREATE OR REPLACE FUNCTION fo2(a INT, OUT b TEXT) LANGUAGE sql AS $$SELECT 'x'$$", error.InvalidFunctionDefinition);
    try fails("CREATE OR REPLACE FUNCTION fd(a INT, b INT, c TEXT) RETURNS TEXT LANGUAGE sql AS $$SELECT 'x'$$", error.InvalidFunctionDefinition);
    try run("CREATE OR REPLACE FUNCTION fd(a INT, b INT DEFAULT 20, c TEXT DEFAULT 'y') RETURNS TEXT LANGUAGE sql AS $$SELECT a || '/' || b || '/' || c$$");
    try expect("SELECT fd(1)", "1/20/y");
    try run("DROP FUNCTION fo2(INT, OUT INT)");
    try fails("SELECT fo2(5)", error.UndefinedFunction);
    try sameState(&.{ "SELECT fd(1), fd(1, 2), fd(c => 'k', a => 3)", "SELECT fv(1, 2, 3), x7(1, 'p', 'q'), x6(b => 3, a => 1)", "SELECT fpo(4), fdt3(), y3(1, 2, 3)", "SELECT v FROM log2 ORDER BY v" });
}

// ---- SECURITY DEFINER and SET clauses -----------------------------------

fn definers() !void {
    try run("CREATE ROLE alice");
    try run("CREATE TABLE secret (v INT)");
    try run("INSERT INTO secret VALUES (42)");
    try run("CREATE TABLE log5 (who TEXT, v INT)");
    try run("GRANT INSERT, SELECT ON log5 TO alice");
    try run("CREATE PROCEDURE peekp(OUT r INT) SECURITY DEFINER LANGUAGE plpgsql AS $$BEGIN SELECT v INTO r FROM secret; INSERT INTO log5 VALUES (current_user, r); END$$");
    try run("CREATE PROCEDURE peekp_invoker(OUT r INT) LANGUAGE plpgsql AS $$BEGIN SELECT v INTO r FROM secret; END$$");
    try run("CREATE FUNCTION who() RETURNS TEXT LANGUAGE sql AS 'SELECT current_user::TEXT'");
    try run("CREATE FUNCTION whod() RETURNS TEXT LANGUAGE sql SECURITY DEFINER AS 'SELECT current_user::TEXT || ''/'' || session_user::TEXT'");
    try expect("SELECT prosecdef FROM pg_proc WHERE proname = 'whod'", "t");
    try run("SET ROLE alice");
    try runRows("CALL peekp(NULL)", "42");
    try fails("CALL peekp_invoker(NULL)", error.InsufficientPrivilege);
    try expect("SELECT who(), whod(), current_user", "alice|ramsql/ramsql|alice");
    try run("RESET ROLE");
    try expect("SELECT who, v FROM log5", "ramsql|42");
    // SET clauses hold for the call and are undone after it.
    try run("CREATE FUNCTION pathf() RETURNS TEXT LANGUAGE sql SET search_path = '' AS $$SELECT current_setting('search_path')$$");
    try expect("SELECT pathf(), current_setting('search_path')", "\"\"|\"$user\", public");
    try run("CREATE FUNCTION setf() RETURNS TEXT LANGUAGE plpgsql SET search_path = pg_catalog, public AS $$BEGIN PERFORM set_config('search_path', 'public', true); RETURN current_setting('search_path'); END$$");
    try expect("SELECT setf(), current_setting('search_path')", "public|\"$user\", public");
    try run("CREATE PROCEDURE tabp() LANGUAGE plpgsql SET search_path = '' AS $$BEGIN INSERT INTO log5 VALUES ('p', 1); END$$");
    try fails("CALL tabp()", error.TableNotFound);
    try fails("CREATE FUNCTION badset() RETURNS INT LANGUAGE sql SET no_such_setting = 1 AS 'SELECT 1'", error.UndefinedSetting);
    try fails("CREATE FUNCTION badset2() RETURNS INT LANGUAGE sql SET row_security = maybe AS 'SELECT 1'", error.InvalidSettingValue);
    try sameState(&.{ "SELECT who, v FROM log5", "SELECT pathf(), setf()", "SELECT prosecdef FROM pg_proc WHERE proname = 'peekp'" });
}

// ---- set-returning routines and SQL bodies -------------------------------

fn setFunctions() !void {
    try run("CREATE TABLE items (id INT, name TEXT, price INT)");
    try run("INSERT INTO items VALUES (1, 'a', 10), (2, 'b', 20), (3, 'c', 30)");
    // SQL bodies with FROM are inlined: a set in FROM, a scalar's first row.
    try run("CREATE FUNCTION names(lim INT) RETURNS SETOF TEXT LANGUAGE sql AS 'SELECT name FROM items WHERE price <= lim ORDER BY id'");
    try run("CREATE FUNCTION pairs(n INT) RETURNS TABLE (k INT, sq INT) LANGUAGE sql AS 'SELECT g, g * g FROM generate_series(1, n) g'");
    try run("CREATE FUNCTION price_of(i INT) RETURNS INT LANGUAGE sql AS 'SELECT price FROM items WHERE id = i'");
    try run("CREATE FUNCTION first_name() RETURNS TEXT LANGUAGE sql AS 'SELECT name FROM items ORDER BY id DESC'");
    try run("CREATE FUNCTION counted() RETURNS BIGINT LANGUAGE sql AS 'SELECT count(*) FROM items'");
    try expectColumns("SELECT * FROM names(20)", "names", &.{25}, "a;b");
    try expect("SELECT n FROM names(25) AS n", "a;b");
    try expectColumns("SELECT * FROM pairs(3)", "k,sq", &.{ 23, 23 }, "1|1;2|4;3|9");
    try expectColumns("SELECT * FROM pairs(3) WITH ORDINALITY", "k,sq,ordinality", &.{ 23, 23, 20 }, "1|1|1;2|4|2;3|9|3");
    try expectColumns("SELECT * FROM pairs(2) AS p(x, y)", "x,y", &.{ 23, 23 }, "1|1;2|4");
    try expectColumns("SELECT price_of(2), price_of(9), first_name(), counted()", "price_of,price_of,first_name,counted", &.{ 23, 23, 25, 20 }, "20|NULL|c|3");
    try expect("SELECT id, price_of(id) FROM items ORDER BY id", "1|10;2|20;3|30");
    // PL/pgSQL: RETURN NEXT rows, OUT / TABLE parameters as columns.
    try run("CREATE FUNCTION evens(n INT) RETURNS SETOF INT LANGUAGE plpgsql AS $$BEGIN FOR i IN 1..n LOOP IF i % 2 = 0 THEN RETURN NEXT i; END IF; END LOOP; RETURN; END$$");
    try run("CREATE FUNCTION tab2(n INT) RETURNS TABLE (a INT, b TEXT) LANGUAGE plpgsql AS $$BEGIN FOR i IN 1..n LOOP a := i; b := 'r' || i; RETURN NEXT; END LOOP; END$$");
    try run("CREATE FUNCTION fo(a INT, OUT b INT, OUT c TEXT) LANGUAGE sql AS $$SELECT a + 1, 'x'$$");
    try expectColumns("SELECT * FROM evens(7)", "evens", &.{23}, "2;4;6");
    try expectColumns("SELECT * FROM evens(5) WITH ORDINALITY AS e(v, o)", "v,o", &.{ 23, 20 }, "2|1;4|2");
    try expectColumns("SELECT * FROM tab2(2)", "a,b", &.{ 23, 25 }, "1|r1;2|r2");
    try expectColumns("SELECT * FROM fo(1)", "b,c", &.{ 23, 25 }, "2|x");
    try expectColumns("SELECT * FROM fio(2)", "a,b", &.{ 23, 23 }, "20|21");
    try expect("SELECT b FROM fo(5)", "6");
    try expect("SELECT x.k, y.v FROM pairs(2) x, LATERAL evens(x.k * 2) y(v) ORDER BY 1, 2", "1|2;2|2;2|4");
    try run("CREATE FUNCTION strictset(a INT) RETURNS SETOF INT STRICT LANGUAGE sql AS 'SELECT 1'");
    try expect("SELECT count(*) FROM strictset(NULL)", "0");
    // SQL-standard bodies: RETURN expression and BEGIN ATOMIC.
    try run("CREATE FUNCTION ret1(a INT) RETURNS INT RETURN a + 1");
    try run("CREATE FUNCTION atom(a INT) RETURNS INT LANGUAGE sql BEGIN ATOMIC SELECT a * 2; END");
    try run("CREATE FUNCTION atom2(lim INT) RETURNS BIGINT LANGUAGE sql BEGIN ATOMIC SELECT count(*) FROM items WHERE price <= lim; END");
    try run("CREATE FUNCTION atomset(lim INT) RETURNS SETOF TEXT LANGUAGE sql BEGIN ATOMIC SELECT name FROM items WHERE price <= lim ORDER BY id; END");
    try run("CREATE FUNCTION retplain() RETURNS INT LANGUAGE sql RETURN (SELECT max(price) FROM items)");
    try expect("SELECT ret1(1), atom(4), atom2(20), retplain()", "2|8|2|30");
    try expect("SELECT * FROM atomset(25)", "a;b");
    try fails("CREATE FUNCTION atom3() RETURNS INT LANGUAGE plpgsql BEGIN ATOMIC SELECT 1; END", error.InvalidFunctionDefinition);
    try fails("CREATE FUNCTION atom4() RETURNS INT LANGUAGE sql BEGIN ATOMIC SELECT nosuch FROM items; END", error.ColumnNotFound);
    // Definition errors of set-returning PL/pgSQL.
    try fails("CREATE FUNCTION bad1() RETURNS INT LANGUAGE plpgsql AS $$BEGIN RETURN NEXT 1; END$$", error.TypeMismatch);
    try fails("CREATE FUNCTION bad2() RETURNS SETOF INT LANGUAGE plpgsql AS $$BEGIN RETURN 1; END$$", error.TypeMismatch);
    try fails("CREATE FUNCTION bad3(OUT a INT) RETURNS SETOF INT LANGUAGE plpgsql AS $$BEGIN RETURN NEXT 1; END$$", error.TypeMismatch);
    try fails("CREATE FUNCTION bad4() RETURNS SETOF INT LANGUAGE plpgsql AS $$BEGIN RETURN NEXT; END$$", error.Syntax);
    // A set-returning call in the target list runs per row (ProjectSet,
    // B11 wave 5, contract-sql-routines-trig). RETURN QUERY,
    // multi-statement and data-modifying bodies run as nested statements
    // (contract-sql-nested-stmts).
    try expect("SELECT names(20)", "a;b");
    try run("CREATE FUNCTION evq(n INT) RETURNS SETOF INT LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT g FROM generate_series(1, n) g; END$$");
    try expect("SELECT * FROM evq(3)", "1;2;3");
    try run("CREATE FUNCTION sqlmulti(a INT) RETURNS INT LANGUAGE sql AS 'SELECT 1; SELECT a + 1'");
    try expect("SELECT sqlmulti(1)", "2");
    try run("CREATE FUNCTION upd() RETURNS INT LANGUAGE sql AS 'UPDATE items SET price = price RETURNING 1'");
    try runRows("SELECT upd()", "1");
    // An inlined body reads with the caller's privileges.
    try run("CREATE FUNCTION peek_secret() RETURNS INT LANGUAGE sql AS 'SELECT v FROM secret'");
    try run("SET ROLE alice");
    try fails("SELECT peek_secret()", error.InsufficientPrivilege);
    try run("RESET ROLE");
    try expect("SELECT peek_secret()", "42");
    try sameState(&.{ "SELECT * FROM pairs(3) WITH ORDINALITY", "SELECT price_of(2), counted(), ret1(1), atom2(20)", "SELECT * FROM tab2(2)", "SELECT * FROM fio(2)" });
}

// ---- transaction control in procedures -----------------------------------

fn transactionControl() !void {
    try run("CREATE TABLE tc (v INT)");
    // COMMIT / ROLLBACK [AND CHAIN] are accepted at CREATE (PostgreSQL).
    try run("CREATE PROCEDURE tcp(n INT) LANGUAGE plpgsql AS $$BEGIN FOR i IN 1..n LOOP INSERT INTO tc VALUES (i); IF i % 2 = 0 THEN COMMIT; ELSE ROLLBACK AND NO CHAIN; END IF; END LOOP; END$$");
    // Forbidden contexts (2D000): an explicit transaction block, a
    // SECURITY DEFINER or SET procedure, a function.
    const slot = try db.begin();
    try statementFails(slot, "CALL tcp(2)", error.InvalidTransactionTermination);
    db.abort(slot);
    try run("CREATE PROCEDURE tcdef() LANGUAGE plpgsql SECURITY DEFINER AS $$BEGIN INSERT INTO tc VALUES (9); COMMIT; END$$");
    try rejects("CALL tcdef()", error.InvalidTransactionTermination, "SELECT count(*) FROM tc", "0");
    try run("CREATE PROCEDURE tcset() LANGUAGE plpgsql SET search_path = public AS $$BEGIN COMMIT; END$$");
    try rejects("CALL tcset()", error.InvalidTransactionTermination, "SELECT count(*) FROM tc", "0");
    try run("CREATE FUNCTION tcf2() RETURNS INT LANGUAGE plpgsql AS $$BEGIN COMMIT; RETURN 1; END$$");
    try rejects("SELECT tcf2()", error.InvalidTransactionTermination, "SELECT count(*) FROM tc", "0");
    // Inside a block with handlers the 2D000 is an ordinary error: the
    // handler catches it and the block's writes roll back.
    try run("CREATE PROCEDURE tcexc() LANGUAGE plpgsql AS $$BEGIN BEGIN INSERT INTO tc VALUES (400); COMMIT; EXCEPTION WHEN invalid_transaction_termination THEN INSERT INTO tc VALUES (401); END; END$$");
    try run("CALL tcexc()");
    try expect("SELECT v FROM tc", "401");
    // Allowed by PostgreSQL at top level; without the store's transaction
    // hook (B11 wave 5 proc-tx) this autocommit API cannot end it (0A000).
    try rejects("CALL tcp(2)", error.UnsupportedStatement, "SELECT v FROM tc", "401");
    try rejects("DO $$BEGIN INSERT INTO tc VALUES (200); COMMIT; END$$", error.UnsupportedStatement, "SELECT v FROM tc", "401");
    try sameState(&.{"SELECT v FROM tc"});
}

/// The statement fails with `wanted` and PostgreSQL's message text.
fn failsWith(source: []const u8, wanted: anyerror, message: []const u8) !void {
    var result: DB.Result = .{};
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
        const report = db.errorReport(err) orelse return error.ErrorNotDescribed;
        try same(report.text(.message), message);
    }
}

fn failsWithDetail(source: []const u8, wanted: anyerror, message: []const u8, detail: []const u8) !void {
    try failsWith(source, wanted, message);
    var result: DB.Result = .{};
    if (db.execute(source, &result)) |_| return error.InvalidStatementAccepted else |err| {
        const report = db.errorReport(err) orelse return error.ErrorNotDescribed;
        try same(report.text(.detail), detail);
    }
}

fn failsWithHint(source: []const u8, wanted: anyerror, message: []const u8, hint: []const u8) !void {
    try failsWith(source, wanted, message);
    var result: DB.Result = .{};
    if (db.execute(source, &result)) |_| return error.InvalidStatementAccepted else |err| {
        const report = db.errorReport(err) orelse return error.ErrorNotDescribed;
        try same(report.text(.hint), hint);
    }
}

/// Polymorphic signatures (round 2, routines lane): family-1 agreement,
/// family-2 common types, unknown inputs, resolution errors, CREATE
/// checks, SQL and PL/pgSQL bodies bound per call, sets in FROM and replay.
fn polymorphism() !void {
    try run("CREATE FUNCTION polyf(x anyelement) RETURNS anyelement AS $$ SELECT x + 1 $$ LANGUAGE sql");
    try expect("SELECT polyf(42), polyf(4.5)", "43|5.5");
    try expectColumns("SELECT polyf(41) AS v", "v", &.{23}, "42");
    try run("DROP FUNCTION polyf(x anyelement)");
    try run("CREATE FUNCTION polyf(x anyelement) RETURNS anyarray AS $$ SELECT ARRAY[x + 1, x + 2] $$ LANGUAGE sql");
    try expect("SELECT polyf(42), polyf(4.5)", "{43,44}|{5.5,6.5}");
    try run("DROP FUNCTION polyf(anyelement)");
    try run("CREATE FUNCTION polyf(x anyarray) RETURNS anyelement AS $$ SELECT x[1] $$ LANGUAGE sql");
    try expect("SELECT polyf(ARRAY[2,4]), polyf(ARRAY[4.5, 7.7])", "2|4.5");
    try run("DROP FUNCTION polyf(anyarray)");
    try failsWith("CREATE FUNCTION polyf(x anyelement) RETURNS anyrange AS $$ SELECT NULL $$ LANGUAGE sql", error.InvalidFunctionDefinition, "cannot determine result data type");
    try run("CREATE FUNCTION polyf(x anycompatible, y anycompatible) RETURNS anycompatiblearray AS $$ SELECT ARRAY[x, y] $$ LANGUAGE sql");
    try expect("SELECT polyf(2, 4), polyf(2, 4.5)", "{2,4}|{2,4.5}");
    try failsWith("SELECT polyf(2, point(1,2))", error.UndefinedFunction, "function polyf(integer, point) does not exist");
    try expect("SELECT polyf('a', 'b')", "{a,b}");
    try run("DROP FUNCTION polyf(anycompatible, anycompatible)");
    try run("CREATE FUNCTION polyf(anyrange) RETURNS anymultirange AS 'SELECT multirange($1)' LANGUAGE sql");
    try expect("SELECT polyf(int4range(1,10))", "{[1,10)}");
    try failsWith("SELECT polyf(NULL)", error.TypeMismatch, "could not determine polymorphic type because input has type unknown");
    try run("DROP FUNCTION polyf(anyrange)");
    try run("CREATE FUNCTION polyf(anycompatiblerange) RETURNS anycompatiblemultirange AS 'SELECT multirange($1)' LANGUAGE sql");
    try failsWith("SELECT polyf(NULL)", error.TypeMismatch, "could not determine polymorphic type anycompatiblerange because input has type unknown");
    try run("DROP FUNCTION polyf(anycompatiblerange)");
    // Family 1 must agree exactly.
    try run("CREATE FUNCTION polyg(a anyelement, b anyelement) RETURNS anyelement AS 'SELECT $1' LANGUAGE sql");
    try failsWith("SELECT polyg(1, 2.5)", error.UndefinedFunction, "function polyg(integer, numeric) does not exist");
    try expect("SELECT polyg(1, '2')", "1");
    try run("DROP FUNCTION polyg(anyelement, anyelement)");
    // PL/pgSQL bodies, VARIADIC and sets in FROM.
    try run("CREATE FUNCTION polyp(x anyelement) RETURNS anyarray AS $$ BEGIN RETURN ARRAY[x, x]; END $$ LANGUAGE plpgsql");
    try expect("SELECT polyp(3), polyp('x'::text)", "{3,3}|{x,x}");
    try run("CREATE FUNCTION polyv(VARIADIC anyarray) RETURNS anyelement AS 'SELECT $1[array_upper($1, 1)]' LANGUAGE sql");
    try expect("SELECT polyv(1, 2, 3), polyv('a'::text, 'b')", "3|b");
    try run("CREATE FUNCTION polys(a anyelement, n int) RETURNS SETOF anyelement AS $$ BEGIN FOR i IN 1..n LOOP RETURN NEXT a; END LOOP; END $$ LANGUAGE plpgsql");
    try expect("SELECT * FROM polys(7, 2)", "7;7");
    // COMMENT ON FUNCTION (round 2): replayed, dropped with the function.
    try run("CREATE FUNCTION cmtf(a int) RETURNS int AS 'SELECT $1' LANGUAGE sql");
    try run("COMMENT ON FUNCTION cmtf(integer) IS 'doubled'");
    try expect("SELECT count(*) FROM pg_description WHERE classoid = 1255 AND description = 'doubled'", "1");
    try failsWith("COMMENT ON FUNCTION cmtf(text) IS 'x'", error.UndefinedFunction, "function cmtf(text) does not exist");
    try run("DROP FUNCTION cmtf(int)");
    try expect("SELECT count(*) FROM pg_description WHERE classoid = 1255", "0");
    // A PL/pgSQL expression may carry FROM and WHERE (it is SELECT expr).
    try run("CREATE FUNCTION fromexpr(n int) RETURNS boolean AS $$ BEGIN IF count(*) = n FROM pg_namespace WHERE nspname = 'public' THEN RETURN true; END IF; RETURN false; END $$ LANGUAGE plpgsql");
    try expect("SELECT fromexpr(1), fromexpr(2)", "t|f");
    // Select-list set-returning calls refused in PostgreSQL's words.
    try failsWith("SELECT CASE WHEN true THEN generate_series(1, 3) ELSE 0 END", error.UnsupportedStatement, "set-returning functions are not allowed in CASE");
    try failsWith("SELECT coalesce(generate_series(1, 3), 0)", error.UnsupportedStatement, "set-returning functions are not allowed in COALESCE");
    try failsWith("SELECT min(generate_series(1, 3))", error.UnsupportedStatement, "aggregate function calls cannot contain set-returning function calls");
    // Signature errors in PostgreSQL's words (round 2).
    try failsWith("CREATE FUNCTION sigf(a int = 1, b int) RETURNS int AS 'SELECT 1' LANGUAGE sql", error.InvalidFunctionDefinition, "input parameters after one with a default value must also have defaults");
    try failsWith("CREATE FUNCTION sigf(OUT int = 20) RETURNS int AS 'SELECT 1' LANGUAGE sql", error.InvalidFunctionDefinition, "only input parameters can have default values");
    try failsWith("CREATE FUNCTION sigf(a int, a int) RETURNS int AS 'SELECT 1' LANGUAGE sql", error.InvalidFunctionDefinition, "parameter name \"a\" used more than once");
    try failsWith("CREATE PROCEDURE sigp(a VARIADIC int[], b OUT int) LANGUAGE sql AS 'SELECT 1'", error.InvalidFunctionDefinition, "VARIADIC parameter must be the last parameter");
    try failsWith("CREATE FUNCTION sigf(IN f1 int, OUT f2 int) RETURNS float AS 'SELECT $1 + 1' LANGUAGE sql", error.InvalidFunctionDefinition, "function result type must be integer because of OUT parameters");
    try failsWith("CREATE FUNCTION sigf(int) RETURNS int AS 'SELECT ''a''::text' LANGUAGE sql", error.InvalidFunctionDefinition, "return type mismatch in function declared to return integer");
    try run("CREATE FUNCTION sigf(a int) RETURNS int AS 'SELECT $1' LANGUAGE sql");
    try failsWith("CREATE OR REPLACE FUNCTION sigf(b int) RETURNS int AS 'SELECT $1' LANGUAGE sql", error.InvalidFunctionDefinition, "cannot change name of input parameter \"a\"");
    try failsWith("CREATE OR REPLACE FUNCTION sigf(a int) RETURNS text AS 'SELECT ''x''' LANGUAGE sql", error.InvalidFunctionDefinition, "cannot change return type of existing function");
    try run("DROP FUNCTION sigf(int)");
    try run("CREATE FUNCTION anyctest(anycompatible, anycompatible) RETURNS anycompatible AS $$ SELECT greatest($1, $2) $$ LANGUAGE sql");
    try expect("SELECT x, pg_typeof(x) FROM anyctest(11, 12.3) x", "12.3|numeric");
    try expect("SELECT x, pg_typeof(x) FROM anyctest('11', '12.3') x", "12.3|text");
}

/// CREATE / DROP / ALTER / COMMENT ON AGGREGATE and user aggregate calls
/// (round 2, routines lane).
fn aggregates() !void {
    // Built-in support functions (old and new syntax).
    try run("CREATE AGGREGATE newsum (sfunc1 = int4pl, basetype = int4, stype1 = int4, initcond1 = '0')");
    try expect("SELECT newsum(a) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5), (3, NULL, NULL), (NULL, 40, 4.0)) aggt(a, b, f)", "6");
    try run("CREATE AGGREGATE newcnt (*) (sfunc = int8inc, stype = int8, initcond = '0', parallel = safe)");
    try expect("SELECT newcnt(*) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5), (3, NULL, NULL), (NULL, 40, 4.0)) aggt(a, b, f)", "4");
    try run("CREATE AGGREGATE newavg (sfunc = int4_avg_accum, basetype = int4, stype = _int8, finalfunc = int8_avg, initcond1 = '{0,0}')");
    try expect("SELECT newavg(a) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5), (3, NULL, NULL), (NULL, 40, 4.0)) aggt(a, b, f)", "2.0000000000000000");
    try run("CREATE AGGREGATE newcnt (\"any\") (sfunc = int8inc_any, stype = int8, initcond = '0')");
    try expect("SELECT newcnt(b), newcnt(a) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5), (3, NULL, NULL), (NULL, 40, 4.0)) aggt(a, b, f)", "3|3");
    // Old-style basetype 'ANY' is a zero-argument aggregate (create_aggregate's
    // oldcnt); the other user aggregates still run beside it (aggregates.sql).
    try run("CREATE AGGREGATE oldcnt (sfunc = int8inc, basetype = 'ANY', stype = int8, initcond = '0')");
    try expect("SELECT oldcnt(*) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5), (3, NULL, NULL), (NULL, 40, 4.0)) aggt(a, b, f)", "4");
    try expect("SELECT newavg(a), newsum(a), newcnt(a), newcnt(*) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5), (3, NULL, NULL), (NULL, 40, 4.0)) aggt(a, b, f)", "2.0000000000000000|6|3|4");
    try run("CREATE TABLE aggonek (unique1 int PRIMARY KEY, four int)");
    try run("INSERT INTO aggonek SELECT g, g % 4 FROM generate_series(1, 20) g");
    try run("CREATE INDEX aggonek_four ON aggonek (four)");
    try run("ANALYZE aggonek");
    try expect("SELECT newavg(four) AS avg_1 FROM aggonek", "1.5000000000000000");
    try expect("SELECT newsum(four) AS sum_1500 FROM aggonek", "30");
    try expect("SELECT newcnt(four) AS cnt_1000 FROM aggonek", "20");
    try expect("SELECT newcnt(*) AS cnt_1000 FROM aggonek", "20");
    try expect("SELECT oldcnt(*) AS cnt_1000 FROM aggonek", "20");
    try run("DROP TABLE aggonek");
    try expect("SELECT newavg(four) AS avg_1 FROM (SELECT g % 4 AS four FROM generate_series(1, 20) g) onek", "1.5000000000000000");
    try expect("SELECT newsum(four) AS sum_1500 FROM (SELECT g % 4 AS four FROM generate_series(1, 20) g) onek", "30");
    try expect("SELECT newcnt(four) AS cnt_1000 FROM (SELECT g % 4 AS four FROM generate_series(1, 20) g) onek", "20");
    try expect("SELECT newcnt(*) AS cnt_1000 FROM (SELECT g % 4 AS four FROM generate_series(1, 20) g) onek", "20");
    try expect("SELECT oldcnt(*) AS cnt_1000 FROM (SELECT g % 4 AS four FROM generate_series(1, 20) g) onek", "20");
    try expect("SELECT newsum(a) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5), (3, NULL, NULL), (NULL, 40, 4.0)) aggt(a, b, f) GROUP BY b IS NULL ORDER BY 1", "3;3");
    // Strict transition without INITCOND starts from the first input.
    try run("CREATE AGGREGATE mymax (int) (sfunc = int4larger, stype = int)");
    try expect("SELECT mymax(a) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5), (3, NULL, NULL), (NULL, 40, 4.0)) aggt(a, b, f)", "3");
    try expect("SELECT prokind, prosrc FROM pg_proc WHERE proname = 'newsum'", "a|aggregate_dummy");
    // SQL support functions, polymorphic state and a final function.
    try run("CREATE FUNCTION aggtf(anyarray, anyelement) RETURNS anyarray AS 'SELECT array_append($1, $2)' LANGUAGE sql");
    try run("CREATE FUNCTION aggff(anyarray) RETURNS int AS 'SELECT array_length($1, 1)' LANGUAGE sql");
    try run("CREATE AGGREGATE collect (anyelement) (sfunc = aggtf, stype = anyarray, initcond = '{}')");
    try expect("SELECT collect(a ORDER BY a DESC) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5), (3, NULL, NULL), (NULL, 40, 4.0)) aggt(a, b, f)", "{NULL,3,2,1}");
    try expect("SELECT collect(b) FILTER (WHERE b > 10) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5), (3, NULL, NULL), (NULL, 40, 4.0)) aggt(a, b, f)", "{20,40}");
    try run("CREATE AGGREGATE collectn (anyelement) (sfunc = aggtf, stype = anyarray, finalfunc = aggff, initcond = '{}')");
    try expect("SELECT collectn(f) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5), (3, NULL, NULL), (NULL, 40, 4.0)) aggt(a, b, f)", "4");
    // A VARIADIC aggregate called with VARIADIC array (aggregates.sql's
    // least_agg / cleast_agg): the array is its variadic argument.
    try run("CREATE FUNCTION vleast_accum(anyelement, VARIADIC anyarray) RETURNS anyelement LANGUAGE sql AS 'SELECT least($1, min($2[i])) FROM generate_subscripts($2, 1) g(i)'");
    try run("CREATE AGGREGATE vleast_agg(VARIADIC items anyarray) (stype = anyelement, sfunc = vleast_accum)");
    try expect("SELECT vleast_agg(b, b + 1) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5)) aggt(a, b, f)", "10");
    try expect("SELECT vleast_agg(VARIADIC ARRAY[b, b - 15]) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5)) aggt(a, b, f)", "-5");
    try run("DROP AGGREGATE vleast_agg(anyarray)");
    try run("DROP FUNCTION vleast_accum(anyelement, anyarray)");
    // Errors in PostgreSQL's words.
    try failsWith("CREATE AGGREGATE bad (int) (sfunc = int4pl)", error.InvalidFunctionDefinition, "aggregate stype must be specified");
    try failsWith("CREATE AGGREGATE bad (int) (stype = int)", error.InvalidFunctionDefinition, "aggregate sfunc must be specified");
    try failsWith("CREATE AGGREGATE bad (numeric) (stype = internal, sfunc = numeric_avg_accum, serialfunc = numeric_avg_serialize)", error.InvalidFunctionDefinition, "must specify both or neither of serialization and deserialization functions");
    try failsWith("CREATE AGGREGATE bad (numeric) (stype = internal, sfunc = numeric_avg_accum, finalfunc = numeric_avg, serialfunc = numeric_avg_deserialize, deserialfunc = numeric_avg_deserialize)", error.UndefinedFunction, "function numeric_avg_deserialize(internal) does not exist");
    try failsWith("CREATE AGGREGATE bad (int) (stype = int, sfunc = int4pl, parallel = pear)", error.InvalidParameterValue, "parameter \"parallel\" must be SAFE, RESTRICTED, or UNSAFE");
    try failsWith("CREATE AGGREGATE bad (*) (sfunc = aggtf, stype = anyarray, initcond = '{}')", error.InvalidFunctionDefinition, "cannot determine transition data type");
    try failsWith("CREATE AGGREGATE bad (BASETYPE = anyelement, SFUNC = aggtf, STYPE = int[], INITCOND = '{}')", error.UndefinedFunction, "function aggtf(integer[], anyelement) does not exist");
    try run("CREATE FUNCTION least_accum(int8, int8) RETURNS int8 LANGUAGE sql AS 'SELECT least($1, $2)'");
    try failsWith("CREATE AGGREGATE least_agg(int4) (stype = int8, sfunc = least_accum)", error.TypeMismatch, "function least_accum(bigint, bigint) requires run-time type coercion");
    try run("CREATE FUNCTION float8mi_n(float8, float8) RETURNS float8 AS 'SELECT $1 - $2' LANGUAGE sql");
    try failsWith("CREATE AGGREGATE bad (float8) (stype = float8, sfunc = float8pl, mstype = float8, msfunc = float8pl, minvfunc = float8mi_n)", error.InvalidFunctionDefinition, "strictness of aggregate's forward and inverse transition functions must match");
    try failsWith("CREATE AGGREGATE bad (\"Sfunc1\" = int4pl, \"Basetype\" = int4, \"Stype1\" = int4)", error.InvalidFunctionDefinition, "aggregate stype must be specified");
    // OR REPLACE, kinds and DROP.
    try run("CREATE AGGREGATE myavg (numeric) (stype = internal, sfunc = numeric_avg_accum, finalfunc = numeric_avg, serialfunc = numeric_avg_serialize, deserialfunc = numeric_avg_deserialize, combinefunc = numeric_avg_combine, finalfunc_modify = shareable)");
    // pg_aggregate and the argument text psql's \\da prints.
    try expect("SELECT aggfnoid::text, aggtransfn, aggcombinefn, aggtranstype::regtype::text, aggserialfn, aggdeserialfn, aggfinalmodify FROM pg_aggregate WHERE aggfnoid::text = 'myavg'",
        "myavg|numeric_avg_accum|numeric_avg_combine|internal|numeric_avg_serialize|numeric_avg_deserialize|s");
    try expect("SELECT aggkind, aggnumdirectargs, agginitval, aggfinalfn FROM pg_aggregate WHERE aggfnoid::text = 'newavg'", "n|0|{0,0}|int8_avg");
    try run("CREATE AGGREGATE my_percentile_disc (float8 ORDER BY anyelement) (stype = internal, sfunc = ordered_set_transition, finalfunc = percentile_disc_final, finalfunc_extra = true, finalfunc_modify = read_write)");
    try run("CREATE AGGREGATE my_rank (VARIADIC \"any\" ORDER BY VARIADIC \"any\") (stype = internal, sfunc = ordered_set_transition_multi, finalfunc = rank_final, finalfunc_extra = true, hypothetical)");
    try expect("SELECT aggfnoid::text, pg_get_function_arguments(aggfnoid), aggkind, aggnumdirectargs FROM pg_aggregate WHERE aggfnoid::text LIKE 'my\\_%' ORDER BY 1",
        "my_percentile_disc|double precision ORDER BY anyelement|o|1;my_rank|VARIADIC \"any\" ORDER BY VARIADIC \"any\"|h|1");
    try expect("SELECT aggfnoid::text, pg_get_function_arguments(aggfnoid) FROM pg_aggregate WHERE aggfnoid::text LIKE '%newcnt' ORDER BY 2", "public.newcnt|;public.newcnt|\"any\"");
    try run("DROP AGGREGATE my_percentile_disc (float8 ORDER BY anyelement)");
    try run("DROP AGGREGATE my_rank (VARIADIC \"any\" ORDER BY VARIADIC \"any\")");
    try run("CREATE OR REPLACE AGGREGATE myavg (numeric) (stype = numeric, sfunc = numeric_add)");
    try failsWith("CREATE OR REPLACE AGGREGATE myavg (numeric) (stype = numeric, sfunc = numeric_add, finalfunc = numeric_out)", error.InvalidFunctionDefinition, "cannot change return type of existing function");
    try failsWith("CREATE OR REPLACE AGGREGATE myavg (ORDER BY numeric) (stype = numeric, sfunc = numeric_add)", error.WrongObjectType, "cannot change routine kind");
    try run("CREATE FUNCTION sum3x(int8, int8, int8) RETURNS int8 AS 'SELECT $1 + $2 + $3' LANGUAGE sql STRICT");
    try failsWith("CREATE OR REPLACE AGGREGATE least_accum (int8, int8) (stype = int8, sfunc = sum3x)", error.WrongObjectType, "cannot change routine kind");
    try failsWith("DROP FUNCTION myavg(numeric)", error.WrongObjectType, "myavg(numeric) is an aggregate function");
    try failsWith("DROP AGGREGATE least_accum(int8, int8)", error.WrongObjectType, "function least_accum(bigint, bigint) is not an aggregate");
    try failsWith("COMMENT ON AGGREGATE nosuchagg (*) IS 'x'", error.UndefinedFunction, "aggregate nosuchagg(*) does not exist");
    try run("COMMENT ON AGGREGATE newcnt (*) IS 'an agg(*) comment'");
    try expect("SELECT count(*) FROM pg_description WHERE description = 'an agg(*) comment'", "1");
    try run("ALTER AGGREGATE newcnt (*) RENAME TO newcount");
    try expect("SELECT newcount(*) FROM (VALUES (1, 10::int8, 1.5::float8), (2, 20, 2.5), (3, NULL, NULL), (NULL, 40, 4.0)) aggt(a, b, f)", "4");
    try run("DROP AGGREGATE myavg (numeric)");
    try run("DROP AGGREGATE IF EXISTS myavg (numeric)");
    try failsWith("DROP AGGREGATE myavg (numeric)", error.UndefinedFunction, "aggregate myavg(numeric) does not exist");
    // Leave the shared catalog as it was.
    for ([_][]const u8{ "DROP AGGREGATE newsum(int4)", "DROP AGGREGATE newcount(*)", "DROP AGGREGATE newavg(int4)", "DROP AGGREGATE newcnt(\"any\")", "DROP AGGREGATE mymax(int)",
        "DROP AGGREGATE collect(anyelement)", "DROP AGGREGATE collectn(anyelement)", "DROP FUNCTION aggtf(anyarray, anyelement)", "DROP FUNCTION aggff(anyarray)",
        "DROP FUNCTION least_accum(int8, int8)", "DROP FUNCTION float8mi_n(float8, float8)", "DROP FUNCTION sum3x(int8, int8, int8)" }) |text| try run(text);
    try expect("SELECT count(*) FROM pg_proc WHERE proname = 'collect'", "0");
}

/// User operators (round 2, routines lane): CREATE / ALTER / DROP
/// OPERATOR as DefineOperator and OperatorCreate do them (shells for
/// commutators and negators, link checks, estimators), the lexer's
/// operator names, binding by operand types, pg_operator rows and replay.
fn operators() !void {
    // A prefix operator over a built-in function; a binary one over a
    // user function.
    try run("CREATE OPERATOR @#@ (rightarg = int8, procedure = factorial)");
    try expect("SELECT @#@ 24", "620448401733239439360000");
    try expect("SELECT @#@ 5::int8, pg_typeof(@#@ 5)", "120|numeric");
    try run("CREATE OPERATOR !=- (rightarg = int8, procedure = factorial)");
    try expect("SELECT !=- 10", "3628800");
    try expect("SELECT 2 !=/**/ 1, 2 !=/**/ 2", "t|f");
    try expect("SELECT true<>-1 BETWEEN 1 AND 1, false<=-1 BETWEEN 1 AND 1", "t|t");
    try run("CREATE FUNCTION opadd(int, int) RETURNS int AS 'SELECT $1 * 10 + $2' LANGUAGE sql IMMUTABLE");
    try run("CREATE OPERATOR <+> (leftarg = int, rightarg = int, function = opadd)");
    try expect("SELECT 4 <+> 2, '7' <+> 1, x <+> x FROM (VALUES (3)) v(x)", "42|71|33");
    try failsWith("SELECT 1.5 <+> 2", error.UndefinedFunction, "operator does not exist: numeric <+> integer");
    // Operators can return sets too, and take ANYARRAY (tsrf.sql).
    try run("CREATE OPERATOR |@| (PROCEDURE = unnest, RIGHTARG = ANYARRAY)");
    try expect("SELECT |@|ARRAY[1,2,3]", "1;2;3");
    try expect("SELECT |@|ARRAY['a','b'], pg_typeof(|@|ARRAY['a'])", "a|text;b|text");
    try failsWith("SELECT |@| 1", error.UndefinedFunction, "operator does not exist: |@| integer");
    try run("DROP OPERATOR |@| (NONE, anyarray)");
    // A polymorphic user function and one returning a set.
    try run("CREATE FUNCTION opfirst(anyarray, anyelement) RETURNS anyelement AS 'SELECT coalesce($1[1], $2)' LANGUAGE sql");
    try run("CREATE OPERATOR |?| (leftarg = anyarray, rightarg = anyelement, function = opfirst)");
    try expect("SELECT ARRAY[4,5] |?| 9, ARRAY[NULL]::text[] |?| 'z'::text, pg_typeof(ARRAY[1.5] |?| 2.5)", "4|z|numeric");
    try failsWith("SELECT ARRAY[4,5] |?| 'z'::text", error.UndefinedFunction, "operator does not exist: integer[] |?| text");
    try run("CREATE FUNCTION opcount(int, int) RETURNS SETOF int AS 'SELECT generate_series($1, $2)' LANGUAGE sql");
    try run("CREATE OPERATOR |~| (leftarg = int, rightarg = int, function = opcount)");
    try expect("SELECT 2 |~| 4", "2;3;4");
    for ([_][]const u8{ "DROP OPERATOR |?| (anyarray, anyelement)", "DROP OPERATOR |~| (int, int)", "DROP FUNCTION opfirst(anyarray, anyelement)", "DROP FUNCTION opcount(int, int)" }) |text| try run(text);
    // create_function_sql.sql: no argument types print as {}.
    try run("CREATE FUNCTION noargs() RETURNS int AS 'SELECT 1' LANGUAGE sql");
    try expect("SELECT proargtypes::regtype[] FROM pg_proc WHERE proname = 'noargs'", "{}");
    try run("DROP FUNCTION noargs()");
    try failsWith("SELECT ###### 1", error.UndefinedFunction, "operator does not exist: ###### integer");
    // DefineOperator's checks, in its order.
    try failsWith("CREATE OPERATOR #%# (leftarg = int8, procedure = factorial)", error.InvalidFunctionDefinition, "operator right argument type must be specified");
    try failsWith("CREATE OPERATOR #@%# (procedure = factorial)", error.InvalidFunctionDefinition, "operator argument types must be specified");
    try failsWith("CREATE OPERATOR #@%# (rightarg = int8)", error.InvalidFunctionDefinition, "operator function must be specified");
    try failsWith("CREATE OPERATOR #*# (leftarg = SETOF int8, procedure = factorial)", error.InvalidFunctionDefinition, "SETOF type not allowed for operator argument");
    try failsWith("CREATE OPERATOR #*# (rightarg = int4, procedure = factorial)", error.UndefinedFunction, "function factorial(integer) does not exist");
    try failsWith("CREATE OPERATOR => (rightarg = int8, procedure = factorial)", error.Syntax, "syntax error at or near \"=>\"");
    try failsWith("CREATE OPERATOR @#@ (rightarg = int8, procedure = factorial)", error.DuplicateFunction, "operator @#@ already exists");
    try failsWith("CREATE OPERATOR === (leftarg = integer, rightarg = integer, procedure = int4eq, negator = ===)", error.InvalidFunctionDefinition, "operator cannot be its own negator");
    try failsWith("CREATE OPERATOR === (leftarg = integer, rightarg = integer, procedure = int4eq, commutator = <<)", error.InvalidFunctionDefinition, "commutator operator << does not return the same data type as operator ===");
    try failsWith("CREATE OPERATOR === (leftarg = integer, rightarg = integer, procedure = int4eq, commutator = =)", error.InvalidFunctionDefinition, "commutator operator = is already the commutator of operator =");
    try failsWith("CREATE OPERATOR === (leftarg = integer, rightarg = integer, procedure = int4eq, negator = <>)", error.InvalidFunctionDefinition, "negator operator <> is already the negator of operator =");
    try failsWith("CREATE OPERATOR === (leftarg = integer, rightarg = integer, procedure = int4pl, negator = !===)", error.InvalidFunctionDefinition, "only boolean operators can have negators");
    try failsWith("CREATE OPERATOR === (leftarg = integer, rightarg = integer, procedure = int4eq, restrict = eqjoinsel)", error.UndefinedFunction, "function eqjoinsel(internal, oid, internal, integer) does not exist");
    try failsWith("CREATE OPERATOR === (rightarg = integer, procedure = int4um, hashes)", error.InvalidFunctionDefinition, "only binary operators can hash");
    // Shells: a negator not yet defined, then filled in with its links.
    try run("CREATE FUNCTION fn_op2(boolean, boolean) RETURNS boolean AS 'SELECT $1 = $2' LANGUAGE sql IMMUTABLE");
    try run("CREATE OPERATOR ===== (LEFTARG = boolean, RIGHTARG = boolean, PROCEDURE = fn_op2, COMMUTATOR = =====, NEGATOR = !====, RESTRICT = contsel, JOIN = contjoinsel, SORT1, HASHES, MERGES)");
    try expect("SELECT oprname, oprcode::text, oprresult::regtype::text, oprcom = oid, oprnegate <> 0 FROM pg_operator WHERE oprname IN ('=====', '!====') ORDER BY 1",
        "!====|-|-|f|t;=====|fn_op2|boolean|t|t");
    try expect("SELECT oprname, oprcanmerge, oprcanhash, oprrest::text, oprjoin::text FROM pg_operator WHERE oprname IN ('=====', '!====') ORDER BY 1",
        "!====|f|f|-|-;=====|t|t|contsel|contjoinsel");
    try expect("SELECT o.oprname FROM pg_operator o JOIN pg_operator n ON o.oprnegate = n.oid WHERE n.oprname = '====='", "!====");
    try failsWith("SELECT true !==== false", error.UndefinedFunction, "operator is only a shell: boolean !==== boolean");
    try run("CREATE OPERATOR !==== (LEFTARG = boolean, RIGHTARG = boolean, PROCEDURE = fn_op2, COMMUTATOR = !====)");
    try expect("SELECT oprname, oprcode::text, oprcom = oid FROM pg_operator WHERE oprname IN ('=====', '!====') ORDER BY 1", "!====|fn_op2|t;=====|fn_op2|t");
    try expect("SELECT count(*) FROM pg_operator a JOIN pg_operator b ON a.oprnegate = b.oid AND b.oprnegate = a.oid WHERE a.oprname IN ('=====', '!====')", "2");
    try expect("SELECT true ===== true, true !==== false", "t|f");
    try failsWith("CREATE OPERATOR =====!!! (leftarg = boolean, rightarg = boolean, procedure = fn_op2, negator = =====)", error.InvalidFunctionDefinition, "negator operator ===== is already the negator of operator !====");
    // ALTER OPERATOR.
    try run("ALTER OPERATOR <+> (int, int) SET (RESTRICT = NONE)");
    try failsWith("ALTER OPERATOR <+> (int, int) SET (leftarg = int8)", error.Syntax, "operator attribute \"leftarg\" cannot be changed");
    try failsWith("ALTER OPERATOR <+> (int, int) SET (wrong = 1)", error.Syntax, "operator attribute \"wrong\" not recognized");
    try failsWith("ALTER OPERATOR <+> (int, int) SET (HASHES)", error.InvalidFunctionDefinition, "only boolean operators can hash");
    try failsWith("ALTER OPERATOR <+> (int, int8) SET (RESTRICT = NONE)", error.UndefinedFunction, "operator does not exist: integer <+> bigint");
    try run("ALTER OPERATOR ===== (boolean, boolean) SET (RESTRICT = eqsel, JOIN = eqjoinsel)");
    try expect("SELECT oprrest::text, oprjoin::text FROM pg_operator WHERE oprname = '====='", "eqsel|eqjoinsel");
    try failsWith("ALTER OPERATOR ===== (boolean, boolean) SET (MERGES = false)", error.InvalidFunctionDefinition, "operator attribute \"merges\" cannot be changed if it has already been set");
    try run("CREATE SCHEMA opschema");
    try run("ALTER OPERATOR <+> (int, int) SET SCHEMA opschema");
    try failsWith("SELECT 4 <+> 2", error.UndefinedFunction, "operator does not exist: integer <+> integer");
    try expect("SELECT 4 OPERATOR(opschema.<+>) 2", "42");
    try failsWith("SELECT 4 OPERATOR(public.<+>) 2", error.UndefinedFunction, "operator does not exist: integer <+> integer");
    try run("ALTER OPERATOR opschema.<+> (int, int) SET SCHEMA public");
    try expect("SELECT 4 <+> 2", "42");
    // COMMENT ON OPERATOR resolves the signature as DROP does.
    try failsWith("COMMENT ON OPERATOR ###### (NONE, int4) IS 'bad prefix'", error.UndefinedFunction, "operator does not exist: ###### integer");
    try failsWith("COMMENT ON OPERATOR ###### (int4, NONE) IS 'bad postfix'", error.Syntax, "postfix operators are not supported");
    try failsWith("COMMENT ON OPERATOR ###### (int4, int8) IS 'bad infix'", error.UndefinedFunction, "operator does not exist: integer ###### bigint");
    try run("COMMENT ON OPERATOR @#@ (NONE, int8) IS 'factorial, prefix'");
    // User operators only: initdb describes built-in ones too (r7 psqlmisc lane).
    try expect("SELECT d.description FROM pg_description d JOIN pg_operator o ON d.objoid = o.oid WHERE d.classoid = 2617 AND o.oid >= 16384", "factorial, prefix");
    // DROP OPERATOR clears the links that point at it.
    try failsWith("DROP OPERATOR ###### (NONE, int4)", error.UndefinedFunction, "operator does not exist: ###### integer");
    try failsWith("DROP OPERATOR ###### (int4, NONE)", error.Syntax, "postfix operators are not supported");
    try failsWith("DROP OPERATOR ###### (int4, int8)", error.UndefinedFunction, "operator does not exist: integer ###### bigint");
    try run("DROP OPERATOR IF EXISTS ###### (int4, int8)");
    try failsWith("DROP OPERATOR = (int4, int4)", error.DependentObjects, "cannot drop operator =(integer,integer) because it is required by the database system");
    try failsWith("DROP FUNCTION opadd(int, int)", error.DependentObjects, "cannot drop function opadd(integer,integer) because other objects depend on it");
    try run("CREATE FUNCTION opmul(int, int) RETURNS int AS 'SELECT $1 * $2' LANGUAGE sql");
    try run("CREATE OPERATOR <*> (leftarg = int, rightarg = int, function = opmul)");
    try run("DROP FUNCTION opmul(int, int) CASCADE");
    try failsWith("SELECT 2 <*> 3", error.UndefinedFunction, "operator does not exist: integer <*> integer");
    try run("DROP OPERATOR !==== (boolean, boolean)");
    try expect("SELECT oprcom <> 0, oprnegate FROM pg_operator WHERE oprname = '====='", "t|0");
    try expect("SELECT count(*) FROM pg_operator WHERE oid >= 16384 AND (oprnegate <> 0 OR oprname = '!====')", "0");
    // Leave the shared catalog as it was.
    for ([_][]const u8{ "DROP OPERATOR ===== (boolean, boolean)", "DROP OPERATOR <+> (int, int)", "DROP OPERATOR @#@ (NONE, int8)", "DROP OPERATOR !=- (NONE, int8)",
        "DROP FUNCTION fn_op2(boolean, boolean)", "DROP FUNCTION opadd(int, int)", "DROP SCHEMA opschema" }) |text| try run(text);
    try expect("SELECT count(*) FROM pg_operator WHERE oid >= 16384", "0");
    try expect("SELECT count(*) FROM pg_description WHERE classoid = 2617 AND objoid >= 16384", "0");
}

/// ALTER OPERATOR FAMILY ... ADD / DROP (round 2, routines lane):
/// AlterOpFamilyAdd / AlterOpFamilyDrop with assignOperTypes,
/// assignProcTypes and addFamilyMember's checks; members are pg_amop /
/// pg_amproc rows that go with their family.
fn opFamilyMembers() !void {
    try run("CREATE OPERATOR FAMILY of4 USING btree");
    try run("ALTER OPERATOR FAMILY of4 USING btree ADD OPERATOR 1 < (int4, int2), OPERATOR 2 <= (int4, int2), OPERATOR 3 = (int4, int2), OPERATOR 4 >= (int4, int2), OPERATOR 5 > (int4, int2), FUNCTION 1 btint42cmp(int4, int2)");
    try expect("SELECT amopstrategy, amoplefttype::regtype::text, amoprighttype::regtype::text, amoppurpose FROM pg_amop WHERE amopfamily = (SELECT oid FROM pg_opfamily WHERE opfname = 'of4') ORDER BY 1",
        "1|integer|smallint|s;2|integer|smallint|s;3|integer|smallint|s;4|integer|smallint|s;5|integer|smallint|s");
    try expect("SELECT oprname FROM pg_operator WHERE oid IN (SELECT amopopr FROM pg_amop WHERE amopfamily = (SELECT oid FROM pg_opfamily WHERE opfname = 'of4')) AND oprleft = 23 AND oprright = 21 ORDER BY 1",
        "<;<=;=;>;>=");
    try expect("SELECT amprocnum, amproc::text, amproclefttype::regtype::text, amprocrighttype::regtype::text FROM pg_amproc WHERE amprocfamily = (SELECT oid FROM pg_opfamily WHERE opfname = 'of4')", "1|btint42cmp|integer|smallint");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD OPERATOR 1 < (int4, int2)", error.DuplicateObject, "operator 1(integer,smallint) already exists in operator family \"of4\"");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD FUNCTION 1 btint42cmp(int4, int2)", error.DuplicateObject, "function 1(integer,smallint) already exists in operator family \"of4\"");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD FUNCTION 4 (int4, int2) btequalimage(oid)", error.InvalidObjectDefinition, "ordering equal image functions must not be cross-type");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD FUNCTION 6 (int4, int2) btint4skipsupport(internal)", error.InvalidObjectDefinition, "btree skip support functions must not be cross-type");
    try run("ALTER OPERATOR FAMILY of4 USING btree ADD FUNCTION 4 (int4) btequalimage(oid)");
    try run("ALTER OPERATOR FAMILY of4 USING btree DROP OPERATOR 1 (int4, int2), OPERATOR 2 (int4, int2), FUNCTION 1 (int4, int2)");
    try expect("SELECT count(*) FROM pg_amop WHERE amopfamily = (SELECT oid FROM pg_opfamily WHERE opfname = 'of4')", "3");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree DROP OPERATOR 1 (int4, int2)", error.UndefinedObject, "operator 1(integer,smallint) does not exist in operator family \"of4\"");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree DROP FUNCTION 2 (int4, int4)", error.UndefinedObject, "function 2(integer,integer) does not exist in operator family \"of4\"");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree DROP OPERATOR 1 (int4, int2, int8)", error.Syntax, "one or two argument types must be specified");
    // AlterOpFamily's checks, in its order.
    try failsWith("ALTER OPERATOR FAMILY of4 USING nosuch ADD OPERATOR 1 < (int4, int2)", error.UndefinedObject, "access method \"nosuch\" does not exist");
    try failsWith("ALTER OPERATOR FAMILY of9 USING btree ADD OPERATOR 1 < (int4, int2)", error.UndefinedObject, "operator family \"of9\" does not exist for access method \"btree\"");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD OPERATOR 6 < (int4, int2)", error.InvalidObjectDefinition, "invalid operator number 6, must be between 1 and 5");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD OPERATOR 0 < (int4, int2)", error.InvalidObjectDefinition, "invalid operator number 0, must be between 1 and 5");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD OPERATOR 1 <", error.Syntax, "operator argument types must be specified in ALTER OPERATOR FAMILY");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD FUNCTION 7 btint42cmp(int4, int2)", error.InvalidObjectDefinition, "invalid function number 7, must be between 1 and 6");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD STORAGE int4", error.Syntax, "STORAGE cannot be specified in ALTER OPERATOR FAMILY");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD OPERATOR 1 < (int4, int4), OPERATOR 1 < (int4, int4)", error.InvalidObjectDefinition, "operator number 1 for (integer,integer) appears more than once");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD OPERATOR 1 < (int4, int4) FOR ORDER BY float_ops", error.InvalidObjectDefinition, "access method \"btree\" does not support ordering operators");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD OPERATOR 1 + (int4, int4)", error.InvalidObjectDefinition, "index search operators must return boolean");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD FUNCTION 5 (int4) btint42cmp(int4, int2)", error.InvalidObjectDefinition, "invalid operator class options parsing function");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD FUNCTION 5 (int4, int2) btint42cmp(int4, int2)", error.InvalidObjectDefinition, "left and right associated data types for operator class options parsing functions must match");
    // assignProcTypes for btree and hash; gist needs explicit types.
    try run("CREATE FUNCTION fn_of12(int4, int2) RETURNS bigint AS 'SELECT NULL::bigint' LANGUAGE sql");
    try run("CREATE FUNCTION fn_of14(int4) RETURNS int AS 'SELECT 0' LANGUAGE sql");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD FUNCTION 1 fn_of12(int4, int2)", error.InvalidObjectDefinition, "ordering comparison functions must return integer");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD FUNCTION 1 fn_of14(int4)", error.InvalidObjectDefinition, "ordering comparison functions must have two arguments");
    try run("CREATE OPERATOR FAMILY of13 USING hash");
    try failsWith("ALTER OPERATOR FAMILY of13 USING hash ADD FUNCTION 1 fn_of12(int4, int2)", error.InvalidObjectDefinition, "hash function 1 must have one argument");
    try run("ALTER OPERATOR FAMILY of13 USING hash ADD FUNCTION 1 fn_of14(int4)");
    try expect("SELECT amproclefttype::regtype::text, amprocrighttype::regtype::text FROM pg_amproc WHERE amprocfamily = (SELECT oid FROM pg_opfamily WHERE opfname = 'of13')", "integer|integer");
    try run("CREATE OPERATOR FAMILY of16 USING gist");
    try failsWith("ALTER OPERATOR FAMILY of16 USING gist ADD FUNCTION 1 btint42cmp(int4, int2)", error.InvalidObjectDefinition, "associated data types must be specified for index support function");
    try run("ALTER OPERATOR FAMILY of16 USING gist ADD OPERATOR 1 < (int4, int4) FOR ORDER BY float_ops");
    try expect("SELECT amoppurpose, amopsortfamily, amopmethod FROM pg_amop WHERE amopfamily = (SELECT oid FROM pg_opfamily WHERE opfname = 'of16')", "o|1970|783");
    try run("ALTER OPERATOR FAMILY of16 USING gist DROP OPERATOR 1 (int4, int4)");
    // Only superusers alter families.
    try run("CREATE ROLE of_user NOSUPERUSER");
    try run("SET ROLE of_user");
    try failsWith("ALTER OPERATOR FAMILY of4 USING btree ADD OPERATOR 1 < (int4, int2)", error.InsufficientPrivilege, "must be superuser to alter an operator family");
    try run("RESET ROLE");
    // Members go with their family.
    for ([_][]const u8{ "DROP OPERATOR FAMILY of4 USING btree", "DROP OPERATOR FAMILY of13 USING hash", "DROP OPERATOR FAMILY of16 USING gist",
        "DROP FUNCTION fn_of12(int4, int2)", "DROP FUNCTION fn_of14(int4)", "DROP ROLE of_user" }) |text| try run(text);
    try expect("SELECT count(*) FROM pg_amop WHERE oid >= 16384", "0");
    try expect("SELECT count(*) FROM pg_amproc WHERE oid >= 16384", "0");
}

/// User aggregates as window functions (round 2, routines lane):
/// nodeWindowAgg.c's eval_windowaggregates over the frame rows, with the
/// moving-aggregate functions (msfunc / minvfunc / mfinalfunc) when the
/// frame head moves and the inputs are not volatile.
fn windowAggregates() !void {
    try run("CREATE FUNCTION wlog_s(text, anyelement) RETURNS text AS $$ SELECT COALESCE($1, '') || '*' || quote_nullable($2) $$ LANGUAGE sql IMMUTABLE");
    try run("CREATE FUNCTION wlog_ms(text, anyelement) RETURNS text AS $$ SELECT COALESCE($1, '') || '+' || quote_nullable($2) $$ LANGUAGE sql IMMUTABLE");
    try run("CREATE FUNCTION wlog_mi(text, anyelement) RETURNS text AS $$ SELECT $1 || '-' || quote_nullable($2) $$ LANGUAGE sql IMMUTABLE");
    try run("CREATE AGGREGATE wlog (anyelement) (stype = text, sfunc = wlog_s, mstype = text, msfunc = wlog_ms, minvfunc = wlog_mi)");
    try run("CREATE AGGREGATE wlog_init (anyelement) (stype = text, sfunc = wlog_s, mstype = text, msfunc = wlog_ms, minvfunc = wlog_mi, initcond = 'I', minitcond = 'MI')");
    try run("CREATE FUNCTION wlog_ss(text, anyelement) RETURNS text AS $$ SELECT $1 || '*' || quote_nullable($2) $$ LANGUAGE sql STRICT IMMUTABLE");
    try run("CREATE FUNCTION wlog_mss(text, anyelement) RETURNS text AS $$ SELECT $1 || '+' || quote_nullable($2) $$ LANGUAGE sql STRICT IMMUTABLE");
    try run("CREATE FUNCTION wlog_mis(text, anyelement) RETURNS text AS $$ SELECT $1 || '-' || quote_nullable($2) $$ LANGUAGE sql STRICT IMMUTABLE");
    try run("CREATE AGGREGATE wlog_strict (text) (stype = text, sfunc = wlog_ss, mstype = text, msfunc = wlog_mss, minvfunc = wlog_mis)");
    try run("CREATE AGGREGATE wlog_strict_init (anyelement) (stype = text, sfunc = wlog_ss, mstype = text, msfunc = wlog_mss, minvfunc = wlog_mis, initcond = 'I', minitcond = 'MI')");
    const data = " FROM (VALUES (1, 1, NULL), (1, 2, 'a'), (1, 3, 'b'), (1, 4, NULL), (1, 5, NULL), (1, 6, 'c'), (2, 1, NULL), (2, 2, 'x'), (3, 1, 'z')) AS t(p, i, v) WINDOW w AS (PARTITION BY p ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY p, i";
    // Moving mode: the inverse transition removes the row leaving the
    // frame; a strict aggregate whose last value leaves restarts.
    try expect("SELECT wlog(v) OVER w, wlog_init(v) OVER w" ++ data,
        "+NULL|MI+NULL;+NULL+'a'|MI+NULL+'a';+NULL+'a'-NULL+'b'|MI+NULL+'a'-NULL+'b';+NULL+'a'-NULL+'b'-'a'+NULL|MI+NULL+'a'-NULL+'b'-'a'+NULL;" ++
            "+NULL+'a'-NULL+'b'-'a'+NULL-'b'+NULL|MI+NULL+'a'-NULL+'b'-'a'+NULL-'b'+NULL;+NULL+'a'-NULL+'b'-'a'+NULL-'b'+NULL-NULL+'c'|MI+NULL+'a'-NULL+'b'-'a'+NULL-'b'+NULL-NULL+'c';" ++
            "+NULL|MI+NULL;+NULL+'x'|MI+NULL+'x';+'z'|MI+'z'");
    try expect("SELECT wlog_strict(v::text) OVER w, wlog_strict_init(v) OVER w" ++ data,
        "NULL|MI;a|MI+'a';a+'b'|MI+'a'+'b';a+'b'-'a'|MI+'a'+'b'-'a';NULL|MI;c|MI+'c';NULL|MI;x|MI+'x';z|MI+'z'");
    // FILTER applies to the added and the removed rows alike.
    try expect("SELECT wlog(v) FILTER (WHERE f) OVER w, wlog_strict(v::text) FILTER (WHERE f) OVER w FROM (VALUES (1, 1, true, NULL), (1, 2, false, 'a'), (1, 3, true, 'b'), (1, 4, false, NULL), (1, 5, false, NULL)) AS t(p, i, f, v) WINDOW w AS (PARTITION BY p ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY i",
        "+NULL|NULL;+NULL|NULL;+'b'|b;+'b'|b;NULL|NULL");
    // Volatile inputs, a frame head that never moves and frames that do
    // not overlap use the plain transition function.
    const abc = " FROM (VALUES (1, 'a'), (2, 'b'), (3, 'c')) AS t(i, v) ";
    try expect("SELECT wlog_strict(v::text) OVER w" ++ abc ++ "WINDOW w AS (ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY i", "a;a+'b';a+'b'-'a'+'c'");
    try expect("SELECT wlog_strict(v::text || CASE WHEN random() < 0 THEN '?' ELSE '' END) OVER w" ++ abc ++ "WINDOW w AS (ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY i", "a;a*'b';b*'c'");
    // Beside another window too (window.sql: inverse / noinverse).
    try expect("SELECT wlog_strict(v::text) OVER w, wlog_strict(v::text || CASE WHEN random() < 0 THEN '?' ELSE '' END) OVER w" ++ abc ++ "WINDOW w AS (ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY i", "a|a;a+'b'|a*'b';a+'b'-'a'+'c'|b*'c'");
    try expect("SELECT wlog_strict(v::text) FILTER (WHERE true) OVER w, wlog_strict(v::text) FILTER (WHERE random() >= 0) OVER w" ++ abc ++ "WINDOW w AS (ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) ORDER BY i", "a|a;a+'b'|a*'b';a+'b'-'a'+'c'|b*'c'");
    try expect("SELECT wlog_strict(v::text) OVER (ORDER BY i)" ++ abc ++ "ORDER BY i", "a;a*'b';a*'b'*'c'");
    try expect("SELECT wlog_strict(v::text) OVER ()" ++ abc ++ "ORDER BY i", "a*'b'*'c';a*'b'*'c';a*'b'*'c'");
    try expect("SELECT wlog_strict(v::text) OVER (ORDER BY i ROWS BETWEEN CURRENT ROW AND CURRENT ROW)" ++ abc ++ "ORDER BY i", "a;b;c");
    // An exclusion restarts every frame.
    try expect("SELECT wlog_strict(v::text) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW)" ++ abc ++ "ORDER BY i", "b;a+'c';b");
    // A plain aggregate with no moving functions, and a final function.
    try run("CREATE FUNCTION wsum_s(int8, int4) RETURNS int8 AS $$ SELECT $1 + $2 $$ LANGUAGE sql IMMUTABLE");
    try run("CREATE FUNCTION wsum_final(int8) RETURNS text AS $$ SELECT 'total ' || $1 $$ LANGUAGE sql IMMUTABLE");
    try run("CREATE AGGREGATE wsum (int4) (stype = int8, sfunc = wsum_s, finalfunc = wsum_final, initcond = '0')");
    try expect("SELECT i, wsum(i) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING), wsum(i) OVER (PARTITION BY i % 2)  FROM generate_series(1, 4) i ORDER BY i",
        "1|total 3|total 4;2|total 6|total 6;3|total 9|total 4;4|total 7|total 6");
    // A final function that modifies its state cannot run as a window
    // function (0A000).
    try run("CREATE AGGREGATE wsum_rw (int4) (stype = int8, sfunc = wsum_s, finalfunc = wsum_final, finalfunc_modify = read_write)");
    try failsWith("SELECT wsum_rw(i) OVER () FROM generate_series(1, 2) i", error.UnsupportedStatement, "aggregate function wsum_rw(integer) does not support use as a window function");
    // A moving transition function must not return NULL (22004).
    try run("CREATE FUNCTION wnull_ms(int8, int4) RETURNS int8 AS $$ SELECT NULL::int8 $$ LANGUAGE sql IMMUTABLE");
    try run("CREATE FUNCTION wnull_mi(int8, int4) RETURNS int8 AS $$ SELECT $1 - $2 $$ LANGUAGE sql IMMUTABLE");
    try run("CREATE AGGREGATE wnull (int4) (stype = int8, sfunc = wsum_s, mstype = int8, msfunc = wnull_ms, minvfunc = wnull_mi, minitcond = '0')");
    try failsWith("SELECT wnull(i) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) FROM generate_series(1, 2) i", error.NullValueNotAllowed, "moving-aggregate transition function must not return null");
    for ([_][]const u8{ "DROP AGGREGATE wlog(anyelement)", "DROP AGGREGATE wlog_init(anyelement)", "DROP AGGREGATE wlog_strict(text)", "DROP AGGREGATE wlog_strict_init(anyelement)",
        "DROP AGGREGATE wsum(int4)", "DROP AGGREGATE wsum_rw(int4)", "DROP AGGREGATE wnull(int4)",
        "DROP FUNCTION wlog_s(text, anyelement)", "DROP FUNCTION wlog_ms(text, anyelement)", "DROP FUNCTION wlog_mi(text, anyelement)",
        "DROP FUNCTION wlog_ss(text, anyelement)", "DROP FUNCTION wlog_mss(text, anyelement)", "DROP FUNCTION wlog_mis(text, anyelement)",
        "DROP FUNCTION wsum_final(int8)", "DROP FUNCTION wsum_s(int8, int4)", "DROP FUNCTION wnull_ms(int8, int4)", "DROP FUNCTION wnull_mi(int8, int4)" }) |text| try run(text);
}

/// Reg type parameters, OUT parameters and results (round 15, plpgsql
/// lane; truncate.sql tp_chk_data, plpgsql.sql current_function): OIDs
/// that print as their objects, as in PostgreSQL 18.7.
fn regTypeSignatures() !void {
    try run("CREATE TABLE rt_tab (a int)");
    try run("INSERT INTO rt_tab VALUES (2), (1)");
    try run("CREATE FUNCTION rt_chk(OUT tb regclass, OUT v int) RETURNS SETOF record LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT r.tableoid::regclass, r.a FROM rt_tab r ORDER BY 2; END$$");
    try expect("SELECT tb::text, v FROM rt_chk()", "rt_tab|1;rt_tab|2");
    try run("CREATE FUNCTION rt_cur(text) RETURNS regprocedure AS $$DECLARE f regprocedure; BEGIN GET DIAGNOSTICS f = pg_routine_oid; RETURN f; END$$ LANGUAGE plpgsql");
    try expect("SELECT rt_cur('foo')::text", "rt_cur(text)");
    try expect("SELECT prorettype::regtype::text FROM pg_proc WHERE proname = 'rt_cur'", "regprocedure");
    try run("CREATE FUNCTION rt_rel(r regclass) RETURNS text LANGUAGE sql AS 'SELECT relname::text FROM pg_class WHERE oid = r'");
    try expect("SELECT rt_rel('rt_tab')", "rt_tab");
    try run("DROP FUNCTION rt_rel(regclass), rt_cur(text), rt_chk()");
    try run("DROP TABLE rt_tab");
}

/// A select-list call of a function with several OUT parameters
/// (RETURNS TABLE): a set of records whose fields `(f()).*` and `(f()).y`
/// select (round 15, plpgsql lane; polymorphism.sql dfunc), as in
/// PostgreSQL 18.7.
fn recordSetCalls() !void {
    try run("CREATE FUNCTION rs_sql(a int, b int, c int = 0) RETURNS TABLE (x int, y int, z int) AS $$ SELECT $1, $2, $3 $$ LANGUAGE sql");
    try expect("SELECT (rs_sql(1, 2)).*", "1|2|0");
    try expect("SELECT (rs_sql(1, 2, 3)).y", "2");
    try expect("SELECT rs_sql(4, 5)", "(4,5,0)");
    try run("CREATE FUNCTION rs_pl(n int) RETURNS TABLE (i int, sq int) LANGUAGE plpgsql AS $$BEGIN FOR k IN 1..n LOOP i := k; sq := k * k; RETURN NEXT; END LOOP; END$$");
    try expect("SELECT (rs_pl(3)).*", "1|1;2|4;3|9");
    try run("DROP FUNCTION rs_sql(int, int, int), rs_pl(int)");
}

/// SQL procedures' outputs (create_procedure.sql ptest4b / ptest4c) and
/// array_larger as an aggregate's state function (polymorphism.sql
/// array_larger_accum), as in PostgreSQL 18.7 (round 15, plpgsql lane).
fn sqlProcedureOutputs() !void {
    try run("CREATE PROCEDURE pt4a(INOUT a int, INOUT b int) LANGUAGE SQL AS $$SELECT 1, 2$$");
    try runRows("CALL pt4a(NULL, NULL)", "1|2");
    try failsWith("CREATE PROCEDURE pt4b(INOUT b int, INOUT a int) LANGUAGE SQL AS $$CALL pt4a(a, b)$$", error.UnsupportedStatement, "calling procedures with output arguments is not supported in SQL functions");
    try run("CREATE TYPE pt4_pair AS (q1 int8, q2 int8)");
    try run("CREATE PROCEDURE pt4c(INOUT comp pt4_pair) LANGUAGE SQL AS $$SELECT ROW(1, 2)$$");
    try runRows("CALL pt4c(NULL)", "(1,2)");
    try run("DROP PROCEDURE pt4a, pt4c");
    try run("DROP TYPE pt4_pair");
    try run("CREATE AGGREGATE al_accum(anyarray) (sfunc = array_larger, stype = anyarray, initcond = '{}')");
    try expect("SELECT al_accum(i)::text FROM (VALUES (ARRAY[1, 2]), (ARRAY[3, 4])) AS t(i)", "{3,4}");
    try run("DROP AGGREGATE al_accum(anyarray)");
}

fn fixedClock() ?i64 {
    return 850735620123456;
}

// A user aggregate whose routine slot is past 255 (polymorphism.sql in the
// full suite, round 16): the slot is 16 bits in the plan, so the aggregate
// still calls its own support function, grouped and as a window. More than
// 255 routines need 16-bit write-set slots (tables > 256), as RamSQL has.
const ManyDB = sql.Database(.{ .tables = 257, .columns = 4, .rows_per_table = 8, .text_bytes = 128, .expr_nodes = 1024, .routines = 300 });
var many_db: ManyDB = .{};
var many_result: ManyDB.Result = .{};
fn manyRoutineAggregates() !void {
    var text: [128]u8 = undefined;
    for (0..270) |index| {
        const create_text = try std.fmt.bufPrint(&text, "CREATE FUNCTION filler{d}(int) RETURNS int AS 'SELECT $1' LANGUAGE sql", .{index});
        try many_db.execute(create_text, &many_result);
    }
    try many_db.execute("CREATE AGGREGATE late_accum(anyarray) (sfunc = array_larger, stype = anyarray, initcond = '{}')", &many_result);
    const cases = [_][2][]const u8{
        .{ "SELECT late_accum(i)::text FROM (VALUES (ARRAY[1, 2]), (ARRAY[3, 4])) AS t(i)", "{3,4}" },
        .{ "SELECT late_accum(i) OVER (ORDER BY i)::text FROM (VALUES (ARRAY[1, 2]), (ARRAY[3, 4])) AS t(i) ORDER BY 1 DESC LIMIT 1", "{3,4}" },
    };
    for (cases) |item| {
        many_db.execute(item[0], &many_result) catch |err| {
            std.debug.print("{s}: {s}\n", .{ item[0], @errorName(err) });
            return err;
        };
        if (many_result.row_count != 1) return error.RoutinesContractFailed;
        var buffer: [ManyDB.Io.format_bytes]u8 = undefined;
        const cell = &many_result.row(0)[0];
        const got = if (cell.* == .null_value) "NULL" else try ManyDB.Io.format(cell, false, &many_db.session, &buffer);
        if (!std.mem.eql(u8, got, item[1])) {
            std.debug.print("{s}: got {s} want {s}\n", .{ item[0], got, item[1] });
            return error.RoutinesContractFailed;
        }
    }
}

/// Recorded dependencies of SQL-standard bodies and parameter defaults
/// (ProcedureCreate's recordDependencyOnExpr; round 17, plpgsql lane):
/// DROP ... RESTRICT is 2BP01 naming the routine, CASCADE drops it, and
/// the information_schema routine_*_usage views list them. A string body
/// (prosrc) records none. An INSERT body depends on the columns it fills
/// (find_expr_references_walker). Checked against PostgreSQL 18.7
/// (create_function_sql.out, dependency.c).
const DependDB = sql.Database(.{ .tables = 6, .columns = 4, .rows_per_table = 8, .text_bytes = 128, .expr_nodes = 1024, .routines = 16, .sequences = 2 });
var depend_db: DependDB = .{};
var depend_result: DependDB.Result = .{};

fn dependRun(source: []const u8) !void {
    depend_db.execute(source, &depend_result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

/// The one text cell of a statement's one row.
fn dependExpect(source: []const u8, wanted: []const u8) !void {
    try dependRun(source);
    try check(depend_result.row_count == 1);
    var buffer: [DependDB.Io.format_bytes]u8 = undefined;
    const cell = &depend_result.row(0)[0];
    const got = if (cell.* == .null_value) "NULL" else try DependDB.Io.format(cell, false, &depend_db.session, &buffer);
    try same(got, wanted);
}

fn dependFails(source: []const u8, wanted: anyerror, message: []const u8, detail: []const u8) !void {
    if (depend_db.execute(source, &depend_result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
        if (message.len == 0) return;
        const report = depend_db.errorReport(err) orelse return error.ErrorNotDescribed;
        try same(report.text(.message), message);
        try same(report.text(.detail), detail);
    }
}

fn routineDependencies() !void {
    try dependRun("CREATE TABLE dt (a int, b int)");
    try dependRun("CREATE FUNCTION dt_count() RETURNS bigint RETURN (SELECT count(a) FROM dt)");
    try dependRun("CREATE SEQUENCE ds");
    try dependRun("CREATE FUNCTION ds_next() RETURNS bigint RETURN nextval('ds')");
    try dependRun("CREATE FUNCTION dbase() RETURNS int LANGUAGE sql AS 'SELECT 1'");
    try dependRun("CREATE FUNCTION duser(x int DEFAULT dbase()) RETURNS int LANGUAGE sql AS 'SELECT x'");
    try dependRun("CREATE FUNCTION dins(v int) RETURNS void LANGUAGE sql BEGIN ATOMIC INSERT INTO dt SELECT v, v; END");
    try dependExpect("SELECT string_agg(routine_name || ':' || table_name, ',' ORDER BY routine_name) FROM information_schema.routine_table_usage", "dins:dt,dt_count:dt");
    try dependExpect("SELECT string_agg(routine_name || ':' || table_name || '.' || column_name, ',' ORDER BY routine_name, column_name) FROM information_schema.routine_column_usage", "dins:dt.a,dins:dt.b,dt_count:dt.a");
    try dependExpect("SELECT string_agg(routine_name || ':' || sequence_name, ',') FROM information_schema.routine_sequence_usage", "ds_next:ds");
    try dependExpect("SELECT count(*) FROM information_schema.routine_routine_usage WHERE specific_name LIKE 'duser\\_%' AND routine_name LIKE 'dbase\\_%'", "1");
    try dependFails("DROP TABLE dt", error.DependentObjects, "cannot drop table dt because other objects depend on it", "function dt_count() depends on table dt\nfunction dins(integer) depends on table dt");
    try dependFails("DROP SEQUENCE ds", error.DependentObjects, "cannot drop sequence ds because other objects depend on it", "function ds_next() depends on sequence ds");
    try dependFails("DROP FUNCTION dbase()", error.DependentObjects, "cannot drop function dbase() because other objects depend on it", "function duser(integer) depends on function dbase()");
    try dependRun("DROP FUNCTION dbase() CASCADE");
    try dependFails("SELECT duser(1)", error.UndefinedFunction, "", "");
    try dependRun("DROP SEQUENCE ds CASCADE");
    try dependFails("SELECT ds_next()", error.UndefinedFunction, "", "");
    try dependRun("DROP TABLE dt CASCADE");
    try dependFails("SELECT dt_count()", error.UndefinedFunction, "", "");
    try dependFails("SELECT dins(1)", error.UndefinedFunction, "", "");
    // A string body records no dependency.
    try dependRun("CREATE TABLE dt2 (a int)");
    try dependRun("CREATE FUNCTION dt2_plain() RETURNS bigint LANGUAGE sql AS 'SELECT count(*) FROM dt2'");
    try dependRun("DROP TABLE dt2");
    try dependExpect("SELECT count(*) FROM information_schema.routine_table_usage", "0");
    // get_rule_expr: an empty ARRAY[] shows its type (polymorphism.out).
    try dependRun("CREATE FUNCTION dfv(VARIADIC a int[] DEFAULT array[]::int[]) RETURNS int LANGUAGE sql AS 'SELECT 1'");
    try dependExpect("SELECT pg_get_function_arguments('dfv'::regproc)", "VARIADIC a integer[] DEFAULT ARRAY[]::integer[]");
}

pub fn main() !void {
    try diagnostics();
    try schemas();
    try parameters();
    try definers();
    try setFunctions();
    try transactionControl();
    try polymorphism();
    try aggregates();
    try operators();
    try opFamilyMembers();
    try windowAggregates();
    try regTypeSignatures();
    try recordSetCalls();
    try sqlProcedureOutputs();
    try manyRoutineAggregates();
    try routineDependencies();
    // ROWS FROM with one function is that function in FROM (round 2).
    try expect("SELECT * FROM ROWS FROM (generate_series(1, 3)) WITH ORDINALITY AS t(v, o)", "1|1;2|2;3|3");
    // Several functions zip their rows, the shorter NULL-padded.
    try expect("SELECT * FROM ROWS FROM (generate_series(1, 2), generate_series(10, 13)) WITH ORDINALITY AS t(a, b, o)", "1|10|1;2|11|2;NULL|12|3;NULL|13|4");
    // Set-returning calls outside a select list name their clause (tsrf).
    try failsWith("UPDATE tc SET v = generate_series(4, 9)", error.UnsupportedStatement, "set-returning functions are not allowed in UPDATE");
    try failsWith("INSERT INTO tc VALUES (1) RETURNING generate_series(1, 3)", error.UnsupportedStatement, "set-returning functions are not allowed in RETURNING");
    try failsWith("VALUES (1, generate_series(1, 2))", error.UnsupportedStatement, "set-returning functions are not allowed in VALUES");
    try failsWith("SELECT 1 LIMIT generate_series(1, 3)", error.UnsupportedStatement, "set-returning functions are not allowed in LIMIT");
    try failsWith("SELECT 1 OFFSET generate_series(1, 3)", error.UnsupportedStatement, "set-returning functions are not allowed in OFFSET");
    try failsWith("SELECT * FROM generate_series(1, generate_series(1, 3))", error.UnsupportedStatement, "set-returning functions must appear at top level of FROM");
    try expect("SELECT 1 LIMIT (SELECT count(*) FROM (SELECT generate_series(1, 3)) s)", "1");
    // User ordered-set / hypothetical aggregates over orderedsetaggs.c's
    // support functions run as those algorithms.
    try run("CREATE AGGREGATE my_percentile_disc(float8 ORDER BY anyelement) (stype = internal, sfunc = ordered_set_transition, finalfunc = percentile_disc_final, finalfunc_extra = true, finalfunc_modify = read_write)");
    try run("CREATE AGGREGATE my_rank(VARIADIC \"any\" ORDER BY VARIADIC \"any\") (stype = internal, sfunc = ordered_set_transition_multi, finalfunc = rank_final, finalfunc_extra = true, hypothetical)");
    try expect("SELECT my_rank(3) WITHIN GROUP (ORDER BY x) FROM (VALUES (1), (1), (2), (2), (3), (3), (4)) v(x)", "5");
    try expect("SELECT my_percentile_disc(0.5) WITHIN GROUP (ORDER BY x) FROM generate_series(1, 10) x", "5");
    try expect("SELECT g, my_percentile_disc(0.25) WITHIN GROUP (ORDER BY x DESC) FROM generate_series(1, 8) x, (VALUES (1), (2)) v(g) GROUP BY g ORDER BY g", "1|7;2|7");
    try failsWith("SELECT my_rank(3) FROM (VALUES (1)) v(x)", error.WrongObjectType, "WITHIN GROUP is required for ordered-set aggregate my_rank");
    try run("DROP AGGREGATE my_rank(VARIADIC \"any\" ORDER BY VARIADIC \"any\")");
    try run("DROP AGGREGATE my_percentile_disc(float8 ORDER BY anyelement)");
    try failsWith("SELECT 1 WHERE generate_series(1, 2) > 1", error.UnsupportedStatement, "set-returning functions are not allowed in WHERE");
    try failsWith("SELECT 1 HAVING generate_series(1, 2) > 1", error.UnsupportedStatement, "set-returning functions are not allowed in HAVING");
    try expect("SELECT 1 WHERE EXISTS (SELECT generate_series(1, 2))", "1");
    try failsWith("SELECT 1 FROM (VALUES (1)) a(x) JOIN (VALUES (2)) b(y) ON generate_series(1, 2) = x", error.UnsupportedStatement, "set-returning functions are not allowed in JOIN conditions");
    try failsWith("SELECT x FROM (VALUES (1)) a(x) WHERE generate_series(1, 2) > x", error.UnsupportedStatement, "set-returning functions are not allowed in WHERE");
    try expect("SELECT b, a FROM ROWS FROM (unnest(ARRAY['x', 'y', 'z']), generate_series(1, 2)) AS t(a, b) WHERE a <> 'x'", "2|y;NULL|z");
    try expect("SELECT x, t.* FROM (VALUES (1), (2)) v(x), LATERAL ROWS FROM (generate_series(1, x), generate_series(5, 5)) AS t(a, b) ORDER BY 1, 2", "1|1|5;2|1|5;2|2|NULL");
    // STRICT INTO: P0003 with exec_stmt_execsql's HINT; P0002 without.
    try run("CREATE FUNCTION stricttest(n int) RETURNS int AS $$DECLARE x int; BEGIN SELECT a INTO STRICT x FROM generate_series(1, n) a; RETURN x; END$$ LANGUAGE plpgsql");
    try failsWithHint("SELECT stricttest(2)", error.TooManyRows, "query returned more than one row", "Make sure the query returns a single row, or use LIMIT 1.");
    try failsWith("SELECT stricttest(0)", error.NoDataFound, "query returned no rows");
    try expect("SELECT stricttest(1)", "1");
    try run("DROP FUNCTION stricttest(int)");
    // plpgsql.print_strict_params and #print_strict_params: the DETAIL
    // lists the variables the statement reads, or EXECUTE's USING values.
    try run("SET plpgsql.print_strict_params TO true");
    try run("CREATE FUNCTION strictp(n int) RETURNS int AS $$DECLARE x int; p1 int := 2; p3 text := 'it''s'; BEGIN SELECT a INTO STRICT x FROM generate_series(1, 3) a WHERE a > p1 + n OR p3 = 'x' /* p9 */; RETURN x; END$$ LANGUAGE plpgsql");
    try failsWithDetail("SELECT strictp(5)", error.NoDataFound, "query returned no rows", "parameters: n = '5', p1 = '2', p3 = 'it''s'");
    try failsWithDetail("SELECT strictp(-2)", error.TooManyRows, "query returned more than one row", "parameters: n = '-2', p1 = '2', p3 = 'it''s'");
    try expect("SELECT strictp(0)", "3");
    try run("CREATE FUNCTION strictq(n int) RETURNS int AS $$DECLARE x int; BEGIN EXECUTE 'SELECT a FROM generate_series(1, 3) a WHERE a > $1 AND $2 IS NULL' USING n, NULL::text INTO STRICT x; RETURN x; END$$ LANGUAGE plpgsql");
    try failsWithDetail("SELECT strictq(1)", error.TooManyRows, "query returned more than one row", "parameters: $1 = '1', $2 = NULL");
    try run("CREATE OR REPLACE FUNCTION strictq(n int) RETURNS int AS $$DECLARE x int; BEGIN SELECT a INTO STRICT x FROM generate_series(1, 3) a; RETURN x; END$$ LANGUAGE plpgsql");
    try failsWithDetail("SELECT strictq(1)", error.TooManyRows, "query returned more than one row", "");
    try run("CREATE OR REPLACE FUNCTION strictp(n int) RETURNS int AS $$\n-- the body's own choice\n#print_strict_params off\nDECLARE x int; BEGIN SELECT a INTO STRICT x FROM generate_series(1, 3) a WHERE a > n; RETURN x; END$$ LANGUAGE plpgsql");
    try failsWithDetail("SELECT strictp(5)", error.NoDataFound, "query returned no rows", "");
    try run("RESET plpgsql.print_strict_params");
    try run("CREATE OR REPLACE FUNCTION strictp(n int) RETURNS int AS $$#print_strict_params on\nDECLARE x int; BEGIN SELECT a INTO STRICT x FROM generate_series(1, 3) a WHERE a > n; RETURN x; END$$ LANGUAGE plpgsql");
    try failsWithDetail("SELECT strictp(5)", error.NoDataFound, "query returned no rows", "parameters: n = '5'");
    try run("DROP FUNCTION strictp(int)");
    try run("DROP FUNCTION strictq(int)");
    // plpgsql.extra_warnings / extra_errors run-time checks.
    try run("CREATE FUNCTION extrac(n int) RETURNS int AS $$DECLARE x int; y int; BEGIN SELECT v INTO x FROM generate_series(1, n) v; SELECT 1 INTO x, y; SELECT 1, 2, 3 INTO x, y; RETURN coalesce(y, 0) * 10 + x; END$$ LANGUAGE plpgsql");
    try expect("SELECT extrac(2)", "21");
    try run("SET plpgsql.extra_warnings TO 'too_many_rows'");
    try expect("SELECT extrac(2)", "21");
    try run("SET plpgsql.extra_errors TO 'too_many_rows'");
    try failsWithHint("SELECT extrac(2)", error.TooManyRows, "query returned more than one row", "Make sure the query returns a single row, or use LIMIT 1.");
    try expect("SELECT extrac(1)", "21");
    try run("SET plpgsql.extra_errors TO 'strict_multi_assignment'");
    try failsWithDetail("SELECT extrac(1)", error.TypeMismatch, "number of source and target fields in assignment does not match", "strict_multi_assignment check of extra_errors is active.");
    try run("SET plpgsql.extra_errors TO 'none'");
    try run("SET plpgsql.extra_warnings TO 'all'");
    try expect("SELECT extrac(3)", "21");
    try run("CREATE TYPE extrapair AS (a int, b int)");
    try run("SET plpgsql.extra_errors TO 'all'");
    try run("CREATE FUNCTION extrat(n int) RETURNS int AS $$DECLARE t extrapair; BEGIN IF n = 2 THEN SELECT 1, 2 INTO t; ELSE SELECT 1, 2, 3 INTO t; END IF; RETURN t.b; END$$ LANGUAGE plpgsql");
    try expect("SELECT extrat(2)", "2");
    try failsWith("SELECT extrat(3)", error.TypeMismatch, "number of source and target fields in assignment does not match");
    try run("SET plpgsql.extra_errors TO 'shadowed_variables'");
    try failsWith("CREATE FUNCTION shadowtest(f1 int) RETURNS boolean AS $$DECLARE f1 int; BEGIN RETURN 1; END$$ LANGUAGE plpgsql", error.DuplicateAlias, "variable \"f1\" shadows a previously defined variable");
    {
        // parser_errposition: the declaration's name in the statement.
        const shadow = "CREATE FUNCTION shadowtest(f1 int) RETURNS boolean AS $$DECLARE f1 int; BEGIN RETURN 1; END$$ LANGUAGE plpgsql";
        var result: DB.Result = .{};
        if (db.execute(shadow, &result)) |_| return error.InvalidStatementAccepted else |err| {
            const report = db.errorReport(err) orelse return error.ErrorNotDescribed;
            try check(report.position == std.mem.indexOf(u8, shadow, "DECLARE f1").? + 8 + 1);
        }
    }
    try failsWith("CREATE FUNCTION shadowtest() RETURNS void AS $$DECLARE f1 int; BEGIN DECLARE f1 int; BEGIN END; END$$ LANGUAGE plpgsql", error.DuplicateAlias, "variable \"f1\" shadows a previously defined variable");
    try run("CREATE FUNCTION shadowtest() RETURNS void AS $$DECLARE f1 int; BEGIN DECLARE f2 int; BEGIN END; END$$ LANGUAGE plpgsql");
    try run("DROP FUNCTION shadowtest()");
    try run("SET plpgsql.extra_errors TO 'none'");
    try run("SET plpgsql.extra_warnings TO 'shadowed_variables'");
    try run("CREATE FUNCTION shadowtest(f1 int) RETURNS boolean AS $$DECLARE f1 int; BEGIN RETURN 1; END$$ LANGUAGE plpgsql");
    try expect("SELECT shadowtest(1)", "t");
    try run("DROP FUNCTION shadowtest(int)");
    try run("RESET plpgsql.extra_errors");
    try run("RESET plpgsql.extra_warnings");
    try run("DROP FUNCTION extrat(int)");
    try run("DROP TYPE extrapair");
    try run("DROP FUNCTION extrac(int)");
    // infinite_recurse: the stack depth guard's 54001.
    try run("CREATE FUNCTION infinite_recurse() RETURNS int AS 'SELECT infinite_recurse()' LANGUAGE sql");
    try failsWith("SELECT infinite_recurse()", error.StackDepthExceeded, "stack depth limit exceeded");
    try run("DROP FUNCTION infinite_recurse()");
    // A SQL function PostgreSQL inlines evaluates only the arguments its
    // CASE reaches (polymorphism.sql sql_if), a volatile one read twice
    // comes first and once.
    try run("CREATE TABLE lazylog (n INT)");
    try run("CREATE FUNCTION lazynote(x int) RETURNS int AS $$BEGIN INSERT INTO lazylog VALUES (x); RETURN x; END$$ LANGUAGE plpgsql");
    try run("CREATE FUNCTION sql_if(bool, anyelement, anyelement) RETURNS anyelement AS $$ SELECT CASE WHEN $1 THEN $2 ELSE $3 END $$ LANGUAGE sql");
    try runRows("SELECT x, sql_if(x > 0, lazynote(x), lazynote(x + 1)) FROM (VALUES (0), (2147483647), (-5)) v(x)", "0|1;2147483647|2147483647;-5|-4");
    try expect("SELECT n FROM lazylog ORDER BY n", "-4;1;2147483647");
    try expect("SELECT sql_if(x > 0, x, x + 1) FROM (VALUES (2147483647)) v(x)", "2147483647");
    try run("DELETE FROM lazylog");
    try run("CREATE FUNCTION lazytwice(int, int) RETURNS int AS $$ SELECT CASE WHEN $1 > 0 THEN $1 ELSE $2 END $$ LANGUAGE sql");
    try runRows("SELECT lazytwice(lazynote(x), lazynote(x + 10)) FROM (VALUES (1)) v(x)", "1");
    try expect("SELECT n FROM lazylog ORDER BY n", "1;11");
    // A strict function evaluates every argument.
    try run("DELETE FROM lazylog");
    try run("CREATE FUNCTION lazystrict(bool, int, int) RETURNS int AS $$ SELECT CASE WHEN $1 THEN $2 ELSE $3 END $$ LANGUAGE sql STRICT");
    try runRows("SELECT lazystrict(true, lazynote(x), lazynote(x + 1)) FROM (VALUES (3)) v(x)", "3");
    try expect("SELECT count(*) FROM lazylog", "2");
    try run("DROP FUNCTION lazystrict(bool, int, int)");
    try run("DROP FUNCTION lazytwice(int, int)");
    try run("DROP FUNCTION sql_if(bool, anyelement, anyelement)");
    try run("DROP FUNCTION lazynote(int)");
    try run("DROP TABLE lazylog");
    // proargtypes::regtype[] (create_function_sql.sql): an oidvector's
    // elements, from 0.
    try run("CREATE FUNCTION regargs(text, date) RETURNS int AS 'SELECT 1' LANGUAGE sql");
    try expect("SELECT proargtypes::regtype[] FROM pg_proc WHERE proname = 'regargs'", "[0:1]={text,date}");
    try run("DROP FUNCTION regargs(text, date)");
    // gist tsvector_ops (siglen=...): kept with the index through replay
    // and a rename, and gone with it (tsearch.sql).
    try run("CREATE TABLE sigt (a tsvector)");
    try run("CREATE INDEX sigi ON sigt USING gist (a tsvector_ops(siglen=484))");
    const sig_probe = "SELECT pg_get_indexdef(indexrelid) FROM pg_index WHERE indrelid = 'sigt'::regclass";
    try same(try query(&db, sig_probe), "CREATE INDEX sigi ON public.sigt USING gist (a tsvector_ops (siglen='484'))");
    try same(try query(&replica, sig_probe), "CREATE INDEX sigi ON public.sigt USING gist (a tsvector_ops (siglen='484'))");
    try run("ALTER INDEX sigi RENAME TO sigj");
    try same(try query(&replica, sig_probe), "CREATE INDEX sigj ON public.sigt USING gist (a tsvector_ops (siglen='484'))");
    try run("DROP INDEX sigj");
    try run("CREATE INDEX sigj ON sigt USING gist (a)");
    try same(try query(&db, sig_probe), "CREATE INDEX sigj ON public.sigt USING gist (a)");
    try run("DROP TABLE sigt");
    // timeofday(): PostgreSQL's "%a %b %d %H:%M:%S.%06d %Y %Z" text of
    // the wall clock (a fixed clock here: 2026-12-16 11:27:00.123456 UTC).
    db.session.clock = &fixedClock;
    try expect("SELECT timeofday(), pg_typeof(timeofday())", "Wed Dec 16 11:27:00.123456 2026 UTC|text");
    db.session.clock = null;
    std.debug.print("routines-sig: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}
