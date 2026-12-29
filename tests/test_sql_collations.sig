//! Collation contracts (conformance lane B11, wave 6, collations): CREATE,
//! ALTER and DROP COLLATION (F692), COLLATE in expressions and column
//! definitions, PostgreSQL's collation derivation (parse_collate.c:
//! implicit and explicit strengths, 42P21 and 42P22), COLLATION FOR and
//! the C ctype of "C"-like collations (case mapping, ILIKE and regular
//! expressions).
//!
//! The step tables (`*_steps`) were recorded from native PostgreSQL 18.7
//! (database locale C.UTF-8 under libc) by running each section on a fresh
//! database: `want` is the result in PostgreSQL text output (rows `;`,
//! cells `|`, NULL for null) or `!Error`, the engine error whose SQLSTATE
//! is PostgreSQL's. Every step runs autocommit on the primary; its change
//! record (if any) is applied to a replica, and after each section a set of
//! probes must answer identically on both (replay). Failing steps write no
//! record and leave no transaction, lock or version behind (atomicity).
//! Hand-written sections cover transactions, crafted change records and
//! capacities. The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 16, .columns = 12, .rows_per_table = 32, .name_bytes = 63, .text_bytes = 256, .nulls_first_ascending = false,
    .integer_bits = 32, .transactions = 4, .sequences = 8, .schemas = 8, .expr_nodes = 1024, .catalog_objects = 64, .relations = 8,
    .subqueries = 16, .work_rows = 512, .result_rows = 64, .table_indexes = 8 });

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var crafted: [65536]u8 = undefined;
var records_applied: usize = 0;
/// A replica without the collation a record's column names.
var lone: DB = .{};
var lone_scratch: DB.ReplayScratch = .{};

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("collations contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.CollationsContractFailed;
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
/// replica. Returns the rendered rows.
fn replicate(source: []const u8) ![]const u8 {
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
    return render(&result);
}

fn run(source: []const u8) !void {
    _ = try replicate(source);
}

/// The autocommit statement fails with the error named `wanted`; it wrote
/// no record and left nothing behind.
fn rejects(source: []const u8, wanted: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("accepted: {s} (wanted {s})\n", .{ source, wanted });
        try check(false);
    } else |err| {
        if (!std.mem.eql(u8, @errorName(err), wanted)) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), wanted });
        try check(std.mem.eql(u8, @errorName(err), wanted));
    }
    try check(used == 0);
    try check(db.usage().transactions == 0 and db.usage().pending_versions == 0 and db.usage().table_locks == 0);
}

const Step = struct { sql: []const u8, want: []const u8 };

/// Runs a recorded section: rows or the error each step must give.
fn steps(list: []const Step) !void {
    for (list) |step| {
        if (step.want.len != 0 and step.want[0] == '!') {
            try rejects(step.sql, step.want[1..]);
        } else {
            const got = try replicate(step.sql);
            if (!std.mem.eql(u8, got, step.want)) std.debug.print("{s}\n", .{step.sql});
            try same(got, step.want);
        }
    }
}

/// Every probe answers identically on the primary and the replica.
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

const catalog_probes = [_][]const u8{
    "SELECT c.collname, n.nspname, c.collprovider, c.collencoding, c.collcollate, c.collctype, c.colllocale, c.collversion FROM pg_collation c JOIN pg_namespace n ON n.oid = c.collnamespace WHERE c.oid >= 16384 ORDER BY 1, 2",
    "SELECT c.collname, r.rolname FROM pg_collation c JOIN pg_roles r ON r.oid = c.collowner WHERE c.oid >= 16384 ORDER BY 1, 2",
    "SELECT oid >= 16384, count(*) FROM pg_collation GROUP BY 1 ORDER BY 1",
    "SELECT collation_schema, collation_name FROM information_schema.collations ORDER BY 1, 2",
    "SELECT table_name, column_name, collation_schema, collation_name FROM information_schema.columns WHERE table_schema NOT IN ('pg_catalog', 'information_schema') ORDER BY 1, 2",
};

// ---- recorded sections ---------------------------------------------------------

fn recorded() !void {
    reset();
    try steps(&create_steps);
    try sameState(&catalog_probes);
    reset();
    try steps(&alter_steps);
    try sameState(&catalog_probes);
    reset();
    try steps(&deps_steps);
    try sameState(&catalog_probes);
    try sameState(&.{ "SELECT * FROM p", "SELECT * FROM t" });
    reset();
    // A view stores the collation OID: renaming the collation keeps the
    // dependency (its stored text names the old name, see SQL_TEXT.md).
    try steps(&rename_steps);
    try sameState(&catalog_probes);
    reset();
    try steps(&exprs_steps);
    try sameState(&catalog_probes);
    reset();
    try steps(&derive_steps);
    reset();
    try steps(&indexes_steps);
    try sameState(&.{ "SELECT indexname, indexdef FROM pg_indexes WHERE tablename = 'u' ORDER BY 1", "SELECT a FROM u ORDER BY a COLLATE \"C\"" });
    reset();
    try steps(&views_steps);
    try sameState(&.{ "SELECT c.relname, a.attname, a.attcollation < 16384, CASE WHEN a.attcollation < 16384 THEN a.attcollation END FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid WHERE c.relname IN ('v', 'v3', 'v4', 'v6', 'ct2', 'ct3', 'lk', 'mv') AND a.attnum > 0 ORDER BY 1, 2", "SELECT * FROM v ORDER BY n" });
    reset();
    try steps(&misc_steps);
    try sameState(&catalog_probes);
    try sameState(&.{"SELECT objoid >= 16384, description FROM pg_description WHERE classoid = 3456 ORDER BY 2"});
    reset();
    try steps(&ctype_steps);
    try sameState(&.{ "SELECT upper(l), lower(l), initcap(b), l ILIKE '%É%' FROM ct" });
}

// ---- transactions ----------------------------------------------------------------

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
        try check(false);
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

/// Encodes, replays and publishes a transaction (Store.commit order).
fn commit(slot: u16) !void {
    if (!db.readOnly(slot)) {
        const payload = try db.prepareCommit(slot, &record);
        try replica.applyChangeRecord(payload, &scratch);
        records_applied += 1;
    }
    db.publishCommit(slot);
}

fn transactions() !void {
    reset();
    // A collation, a column using it and a rename commit as one record.
    const tx = try db.begin();
    try statement(tx, "CREATE COLLATION tc (locale = 'POSIX')");
    try statement(tx, "CREATE TABLE tt(a text COLLATE tc, b int)");
    try statement(tx, "INSERT INTO tt VALUES ('é', 1)");
    try statement(tx, "ALTER COLLATION tc RENAME TO tc2");
    try same(try rows(tx, "SELECT upper(a), collation for (a) FROM tt"), "é|tc2");
    // Not visible to autocommit readers before COMMIT.
    try expect("SELECT count(*) FROM pg_collation WHERE oid >= 16384", "0");
    try commit(tx);
    try sameState(&catalog_probes);
    try expect("SELECT upper(a), collation for (a) FROM tt", "é|tc2");
    // ROLLBACK and ROLLBACK TO SAVEPOINT undo creation, renaming and drops.
    const tx2 = try db.begin();
    try statement(tx2, "CREATE COLLATION gone (locale = 'C')");
    try db.savepoint(tx2, "s");
    try statement(tx2, "DROP COLLATION tc2 CASCADE");
    try same(try rows(tx2, "SELECT column_name FROM information_schema.columns WHERE table_name = 'tt' ORDER BY 1"), "b");
    _ = try db.rollbackTo(tx2, "s");
    try same(try rows(tx2, "SELECT collname FROM pg_collation WHERE oid >= 16384 ORDER BY 1"), "gone;tc2");
    db.abort(tx2);
    try expect("SELECT collname FROM pg_collation WHERE oid >= 16384 ORDER BY 1", "tc2");
    try expect("SELECT column_name FROM information_schema.columns WHERE table_name = 'tt' ORDER BY 1", "a;b");
    try check(db.usage().transactions == 0 and db.usage().pending_versions == 0 and db.usage().table_locks == 0);
    // A failing statement inside a transaction leaves the earlier ones.
    const tx3 = try db.begin();
    try statement(tx3, "CREATE COLLATION kept (locale = 'C.UTF-8')");
    try statementFails(tx3, "CREATE COLLATION kept (locale = 'C')", error.DuplicateObject);
    try commit(tx3);
    try expect("SELECT collname, collcollate FROM pg_collation WHERE oid >= 16384 ORDER BY 1", "kept|C.UTF-8;tc2|POSIX");
    try sameState(&catalog_probes);
    // A second writer of the same name waits for the first (pending name).
    const first = try db.begin();
    const second = try db.begin();
    try statement(first, "CREATE COLLATION racing (locale = 'C')");
    try statementFails(second, "CREATE COLLATION racing (locale = 'POSIX')", error.WouldBlock);
    try commit(first);
    var result: DB.Result = .{};
    if (db.statement(second, "CREATE COLLATION racing (locale = 'POSIX')", &result, .{ .@"resume" = true })) |_| {
        try check(false);
    } else |err| try check(err == error.DuplicateObject);
    db.abort(second);
    try sameState(&catalog_probes);
}

// ---- crafted change records and capacities ------------------------------------------

fn craftedRecords() !void {
    reset();
    var result: DB.Result = .{};
    var used: usize = 0;
    try db.executeChanges("CREATE COLLATION k (locale = 'POSIX')", &result, &record, &used, null, null);
    const good = record[0..used];
    // Locate the object: kind 111, then oid, namespace 2200.
    var kind_at: ?usize = null;
    for (0..good.len - 9) |at| {
        if (good[at] == 111 and std.mem.readInt(u32, good[at + 5 ..][0..4], .little) == 2200) {
            kind_at = at;
            break;
        }
    }
    try check(kind_at != null);
    const at = kind_at.?;
    // flags are at kind + 1 + 4 * 5 (oid, target, grantee, sub, owner).
    const flags_at = at + 21;
    try check(std.mem.readInt(u32, good[flags_at..][0..4], .little) == 0x105);
    const Mutation = struct { at: usize, value: u8 };
    const mutations = [_]Mutation{
        .{ .at = flags_at, .value = 0x07 }, // provider bits 3
        .{ .at = flags_at, .value = 0x01 }, // not deterministic
        .{ .at = flags_at + 1, .value = 0x00 }, // ctype utf8 for POSIX
        .{ .at = flags_at + 1, .value = 0x05 }, // unknown ctype
        .{ .at = at, .value = 112 }, // an unknown kind
        .{ .at = good.len - 3, .value = 0xfe }, // a broken segment length
    };
    for (mutations) |mutation| {
        @memcpy(crafted[0..good.len], good);
        crafted[mutation.at] = mutation.value;
        if (replica.applyChangeRecord(crafted[0..good.len], &scratch)) |_| {
            std.debug.print("crafted record accepted (byte {d} = {d})\n", .{ mutation.at, mutation.value });
            try check(false);
        } else |err| try check(err == error.InvalidChangeRecord or err == error.ChangeRecordConflict or err == error.UnsupportedLogVersion);
    }
    try replica.applyChangeRecord(good, &scratch);
    records_applied += 1;
    try sameState(&catalog_probes);
    // A column naming a user collation the replica does not have is
    // refused.
    used = 0;
    try db.executeChanges("CREATE TABLE kt(a text COLLATE k, b int)", &result, &record, &used, null, null);
    const table_record = record[0..used];
    lone = .{};
    if (lone.applyChangeRecord(table_record, &lone_scratch)) |_| try check(false) else |err| {
        if (err != error.ChangeRecordConflict) std.debug.print("lone replay: {s}\n", .{@errorName(err)});
        try check(err == error.ChangeRecordConflict);
    }
    try replica.applyChangeRecord(table_record, &scratch);
    records_applied += 1;
    var drop_used: usize = 0;
    try db.executeChanges("DROP COLLATION k CASCADE", &result, &record, &drop_used, null, null);
    try replica.applyChangeRecord(record[0..drop_used], &scratch);
    records_applied += 1;
    try sameState(&catalog_probes);
    // Capacities: a locale name longer than a stored segment (54000) and
    // a full catalog object store (54000).
    var long: [400]u8 = undefined;
    const prefix = "CREATE COLLATION longname (locale = 'C.UTF-8@";
    @memcpy(long[0..prefix.len], prefix);
    @memset(long[prefix.len..][0..300], 'x');
    @memcpy(long[prefix.len + 300 ..][0..2], "')");
    try rejects(long[0 .. prefix.len + 302], "TextCapacity");
    var name_buffer: [64]u8 = undefined;
    var created: usize = 0;
    while (created < 80) : (created += 1) {
        const source = try std.fmt.bufPrint(&name_buffer, "CREATE COLLATION cap{d} (locale = 'C')", .{created});
        var capacity_result: DB.Result = .{};
        var capacity_used: usize = 0;
        db.executeChanges(source, &capacity_result, &record, &capacity_used, null, null) catch |err| {
            try check(err == error.TableCapacity);
            break;
        };
        try replica.applyChangeRecord(record[0..capacity_used], &scratch);
        records_applied += 1;
    }
    try check(created < 80);
    try sameState(&.{ "SELECT count(*), min(collname COLLATE \"C\"), max(collcollate) FROM pg_collation WHERE oid >= 16384", "SELECT count(*) FROM information_schema.collations" });
}

/// The statement fails with `wanted`, PostgreSQL's message and position
/// (byte offset + 1).
fn failsAt(source: []const u8, wanted: anyerror, message: []const u8, position: u32) !void {
    var result: DB.Result = .{};
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return check(false);
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        try check(err == wanted);
        const report = db.errorReport(err) orelse return check(false);
        const text = report.text(.message);
        if (!std.mem.eql(u8, text, message) or report.position != position)
            std.debug.print("{s}\n  got  {s} @{d}\n  want {s} @{d}\n", .{ source, text, report.position, message, position });
        try check(std.mem.eql(u8, text, message) and report.position == position);
    }
}

/// Near lane (round 11): an aggregate's ORDER BY keys take no part in its
/// collation; a quoted unknown CREATE COLLATION attribute is located at
/// its quote.
fn nearLane() !void {
    try failsAt("SELECT string_agg(x COLLATE \"C\", y COLLATE \"POSIX\") FROM (VALUES ('a', 'b')) v(x, y)", error.CollationMismatch,
        "collation mismatch between explicit collations \"C\" and \"POSIX\"", 36);
    try expect("SELECT array_agg(x COLLATE \"C\" ORDER BY y COLLATE \"POSIX\") FROM (VALUES ('a', 'b')) v(x, y)", "{a}");
    // A subscript is no second call of its base's aggregate or window name.
    try expect("SELECT (array_agg(x ORDER BY x DESC))[1] || max(x) FROM (VALUES ('3'), ('4')) v(x)", "44");
    try expect("SELECT (array_agg(x ORDER BY x))[1:2] FROM (VALUES (3), (4), (5)) v(x)", "{3,4}");
    try expect("SELECT rank[1] + count[2] + mode[1] FROM (SELECT ARRAY[1], ARRAY[2, 3], ARRAY[5]) v(rank, count, mode)", "9");
    try failsAt("CREATE COLLATION case_coll (\"Lc_Collate\" = \"POSIX\", \"Lc_Ctype\" = \"POSIX\")", error.Syntax,
        "collation attribute \"Lc_Collate\" not recognized", 29);
    // A CollateExpr operand is never a simple node (ruleutils isSimpleNode):
    // the pretty form parenthesizes it, the plain one prints its own.
    try run("CREATE TABLE nl_t1 (b text CHECK (b > ('a' COLLATE \"C\")))");
    try expect("SELECT pg_get_constraintdef(oid, true) FROM pg_constraint WHERE conrelid = 'nl_t1'::regclass", "CHECK (b > ('a'::text COLLATE \"C\"))");
    try expect("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = 'nl_t1'::regclass", "CHECK ((b > ('a'::text COLLATE \"C\")))");
    try run("DROP TABLE nl_t1");
}

/// Round 14 (close lane, collate.sql): a row NOT IN whose field pairs
/// have conflicting implicit collations fails when the hashed subquery
/// compares a value; an index column's COLLATE on a non-collatable type
/// fails without a position (ComputeIndexAttrs), the expression form at
/// its COLLATE.
fn closeLane() !void {
    try run("CREATE TABLE cl_t10 (a int, x text COLLATE \"C\", y text COLLATE \"POSIX\")");
    try run("INSERT INTO cl_t10 VALUES (1, 'hij', 'hij'), (2, 'HIJ', 'HIJ')");
    try failsAt("SELECT * FROM cl_t10 WHERE (x, y) NOT IN (SELECT y, x FROM cl_t10)", error.IndeterminateCollation,
        "could not determine which collation to use for string hashing", 0);
    try expect("SELECT count(*) FROM cl_t10 WHERE (x COLLATE \"POSIX\", y COLLATE \"C\") NOT IN (SELECT y, x FROM cl_t10)", "0");
    try run("CREATE TABLE cl_t1 (a int, b text)");
    try failsAt("CREATE INDEX cl_t1_i5 ON cl_t1 (a COLLATE \"POSIX\")", error.TypeMismatch, "collations are not supported by type integer", 0);
    const expression = "CREATE INDEX cl_t1_i6 ON cl_t1 ((a COLLATE \"POSIX\"))";
    try failsAt(expression, error.TypeMismatch, "collations are not supported by type integer", @intCast(std.mem.indexOf(u8, expression, "COLLATE").? + 1));
}

pub fn main() !void {
    try recorded();
    try transactions();
    try craftedRecords();
    try ddlObjects();
    try nearLane();
    try closeLane();
    std.debug.print("contract-sql-collations: {d} assertions, {d} records replayed\n", .{ assertions, records_applied });
}

// ---- recorded step tables (native PostgreSQL 18.7) ----------------------------------

const create_steps = [_]Step{
    .{ .sql = "CREATE COLLATION mycoll (provider = libc, locale = 'C')", .want = "" },
    .{ .sql = "CREATE COLLATION c_posix (provider = libc, locale = 'POSIX')", .want = "" },
    .{ .sql = "CREATE COLLATION c_utf8 (provider = libc, locale = 'C.UTF-8')", .want = "" },
    .{ .sql = "CREATE COLLATION c_utf8b (locale = 'C.utf8')", .want = "" },
    .{ .sql = "CREATE COLLATION c_mixed (lc_collate = 'C', lc_ctype = 'C.UTF-8')", .want = "" },
    .{ .sql = "CREATE COLLATION c_env (locale = '')", .want = "" },
    .{ .sql = "CREATE COLLATION c_builtin (provider = builtin, locale = 'C')", .want = "" },
    .{ .sql = "CREATE COLLATION c_from_c FROM \"C\"", .want = "" },
    .{ .sql = "CREATE COLLATION c_from_ucs FROM ucs_basic", .want = "" },
    .{ .sql = "CREATE COLLATION c_from_user FROM mycoll", .want = "" },
    .{ .sql = "CREATE COLLATION c_from_utf8 FROM \"C.utf8\"", .want = "" },
    .{ .sql = "CREATE COLLATION c_from_opt (from = 'POSIX')", .want = "" },
    .{ .sql = "CREATE COLLATION c_parts (locale = 'C_XX.UTF-8@euro')", .want = "" },
    .{ .sql = "CREATE COLLATION c_words (LOCALE = 'C', PROVIDER = LIBC, DETERMINISTIC)", .want = "" },
    .{ .sql = "CREATE COLLATION c_true (locale = 'C', deterministic = true)", .want = "" },
    .{ .sql = "CREATE COLLATION c_on (locale = 'C', deterministic = 'on')", .want = "" },
    .{ .sql = "CREATE COLLATION c_one (locale = 'C', deterministic = 1)", .want = "" },
    .{ .sql = "CREATE COLLATION c_version (provider = builtin, locale = 'C', version = '1')", .want = "" },
    .{ .sql = "CREATE COLLATION c_glibc (locale = '', version = '2.39')", .want = "" },
    .{ .sql = "CREATE COLLATION \"Mixed Case\" (locale = 'C')", .want = "" },
    .{ .sql = "CREATE COLLATION c_quoted (\"locale\" = 'POSIX')", .want = "" },
    .{ .sql = "SELECT collname, collprovider, collisdeterministic, collencoding, collcollate, collctype, colllocale, collicurules, collversion FROM pg_collation WHERE oid >= 16384 ORDER BY collname COLLATE \"C\"", .want = "Mixed Case|c|t|6|C|C|NULL|NULL|NULL;c_builtin|b|t|-1|NULL|NULL|C|NULL|1;c_env|c|t|6|||NULL|NULL|2.39;c_from_c|c|t|-1|C|C|NULL|NULL|NULL;c_from_opt|c|t|-1|POSIX|POSIX|NULL|NULL|NULL;c_from_ucs|b|t|6|NULL|NULL|C|NULL|1;c_from_user|c|t|6|C|C|NULL|NULL|NULL;c_from_utf8|c|t|6|C.utf8|C.utf8|NULL|NULL|NULL;c_glibc|c|t|6|||NULL|NULL|2.39;c_mixed|c|t|6|C|C.UTF-8|NULL|NULL|NULL;c_on|c|t|6|C|C|NULL|NULL|NULL;c_one|c|t|6|C|C|NULL|NULL|NULL;c_parts|c|t|6|C_XX.UTF-8@euro|C_XX.UTF-8@euro|NULL|NULL|2.39;c_posix|c|t|6|POSIX|POSIX|NULL|NULL|NULL;c_quoted|c|t|6|POSIX|POSIX|NULL|NULL|NULL;c_true|c|t|6|C|C|NULL|NULL|NULL;c_utf8|c|t|6|C.UTF-8|C.UTF-8|NULL|NULL|NULL;c_utf8b|c|t|6|C.utf8|C.utf8|NULL|NULL|NULL;c_version|b|t|-1|NULL|NULL|C|NULL|1;c_words|c|t|6|C|C|NULL|NULL|NULL;mycoll|c|t|6|C|C|NULL|NULL|NULL" },
    .{ .sql = "SELECT count(*) FROM pg_collation c JOIN pg_namespace n ON n.oid = c.collnamespace WHERE n.nspname = 'public' AND c.collowner = (SELECT oid FROM pg_roles WHERE rolname = current_user)", .want = "21" },
    .{ .sql = "SELECT oid, collname, collnamespace, collprovider, collencoding, collcollate, collctype, colllocale, collversion FROM pg_collation WHERE oid < 16384 AND collname IN ('default', 'C', 'POSIX', 'ucs_basic', 'C.utf8') ORDER BY oid", .want = "100|default|11|d|-1|NULL|NULL|NULL|NULL;950|C|11|c|-1|C|C|NULL|NULL;951|POSIX|11|c|-1|POSIX|POSIX|NULL|NULL;962|ucs_basic|11|b|6|NULL|NULL|C|1;12359|C.utf8|11|c|6|C.utf8|C.utf8|NULL|NULL" },
    .{ .sql = "SELECT collation_schema, collation_name, pad_attribute FROM information_schema.collations WHERE collation_schema = 'public' ORDER BY collation_name COLLATE \"C\"", .want = "public|Mixed Case|NO PAD;public|c_builtin|NO PAD;public|c_env|NO PAD;public|c_from_c|NO PAD;public|c_from_opt|NO PAD;public|c_from_ucs|NO PAD;public|c_from_user|NO PAD;public|c_from_utf8|NO PAD;public|c_glibc|NO PAD;public|c_mixed|NO PAD;public|c_on|NO PAD;public|c_one|NO PAD;public|c_parts|NO PAD;public|c_posix|NO PAD;public|c_quoted|NO PAD;public|c_true|NO PAD;public|c_utf8|NO PAD;public|c_utf8b|NO PAD;public|c_version|NO PAD;public|c_words|NO PAD;public|mycoll|NO PAD" },
    .{ .sql = "SELECT collation_schema, collation_name, character_set_name FROM information_schema.collation_character_set_applicability WHERE collation_schema = 'public' ORDER BY collation_name COLLATE \"C\" LIMIT 4", .want = "public|Mixed Case|UTF8;public|c_builtin|UTF8;public|c_env|UTF8;public|c_from_c|UTF8" },
    .{ .sql = "CREATE COLLATION e1 (provider = libc, locale = 'en_US.UTF-8')", .want = "!InvalidParameterValue" },
    .{ .sql = "CREATE COLLATION e2 (locale = 'xx_XX')", .want = "!InvalidParameterValue" },
    .{ .sql = "CREATE COLLATION e3 (locale = 'c')", .want = "!InvalidParameterValue" },
    .{ .sql = "CREATE COLLATION e4 (locale = 'C.UTF-16')", .want = "!InvalidParameterValue" },
    .{ .sql = "CREATE COLLATION e5 (locale = 'C@x')", .want = "!InvalidParameterValue" },
    .{ .sql = "CREATE COLLATION e6 (locale = 'C.UTF_8')", .want = "!InvalidParameterValue" },
    .{ .sql = "CREATE COLLATION e7 (lc_collate = 'C')", .want = "!InvalidObjectDefinition" },
    .{ .sql = "CREATE COLLATION e8 (lc_ctype = 'C')", .want = "!InvalidObjectDefinition" },
    .{ .sql = "CREATE COLLATION e9 (provider = libc)", .want = "!InvalidObjectDefinition" },
    .{ .sql = "CREATE COLLATION e10 (provider = foo, locale = 'C')", .want = "!InvalidObjectDefinition" },
    .{ .sql = "CREATE COLLATION e11 (provider = 1, locale = 'C')", .want = "!InvalidObjectDefinition" },
    .{ .sql = "CREATE COLLATION e12 (locale = 'C', bogus = 1)", .want = "!Syntax" },
    .{ .sql = "CREATE COLLATION e13 (locale = 'C', locale = 'C')", .want = "!Syntax" },
    .{ .sql = "CREATE COLLATION e14 (locale = 'C', lc_collate = 'C')", .want = "!Syntax" },
    .{ .sql = "CREATE COLLATION e15 (locale = 'C', from = 'C')", .want = "!Syntax" },
    .{ .sql = "CREATE COLLATION e16 (provider = builtin)", .want = "!InvalidObjectDefinition" },
    .{ .sql = "CREATE COLLATION e17 (provider = builtin, locale = 'en')", .want = "!WrongObjectType" },
    .{ .sql = "CREATE COLLATION e18 (provider = builtin, locale = 'c')", .want = "!WrongObjectType" },
    .{ .sql = "CREATE COLLATION e19 (provider = builtin, locale = 'C.utf8')", .want = "!WrongObjectType" },
    .{ .sql = "CREATE COLLATION e20 (provider = libc, locale = 'C', deterministic = false)", .want = "!UnsupportedStatement" },
    .{ .sql = "CREATE COLLATION e21 (provider = builtin, locale = 'C', deterministic = false)", .want = "!UnsupportedStatement" },
    .{ .sql = "CREATE COLLATION e22 (locale = 'xx', deterministic = false)", .want = "!UnsupportedStatement" },
    .{ .sql = "CREATE COLLATION e23 (locale = 'C', deterministic = 'yes')", .want = "!Syntax" },
    .{ .sql = "CREATE COLLATION e24 (locale = 'C', deterministic = 2)", .want = "!Syntax" },
    .{ .sql = "CREATE COLLATION e25 (provider = libc, locale = 'C', rules = 'x')", .want = "!InvalidObjectDefinition" },
    .{ .sql = "CREATE COLLATION e26 (locale = 'C', version = '1')", .want = "!InternalError" },
    .{ .sql = "CREATE COLLATION e27 (lc_collate = 'C', lc_ctype = '', version = '1')", .want = "!InternalError" },
    .{ .sql = "CREATE COLLATION e28 (locale)", .want = "!Syntax" },
    .{ .sql = "CREATE COLLATION e29 ()", .want = "!Syntax" },
    .{ .sql = "CREATE COLLATION e30 (locale = 'C',)", .want = "!Syntax" },
    .{ .sql = "CREATE COLLATION e31 locale = 'C'", .want = "!Syntax" },
    .{ .sql = "CREATE COLLATION e32 FROM \"default\"", .want = "!InvalidObjectDefinition" },
    .{ .sql = "CREATE COLLATION e33 FROM nosuch", .want = "!UndefinedObject" },
    .{ .sql = "CREATE COLLATION e34 FROM nos.nosuch", .want = "!UndefinedSchema" },
    .{ .sql = "CREATE COLLATION nos.e35 (locale = 'C')", .want = "!UndefinedSchema" },
    .{ .sql = "CREATE COLLATION mycoll (locale = 'C')", .want = "!DuplicateObject" },
    .{ .sql = "CREATE COLLATION mycoll (locale = 'xx')", .want = "!DuplicateObject" },
    .{ .sql = "CREATE COLLATION IF NOT EXISTS mycoll (locale = 'C')", .want = "" },
    .{ .sql = "CREATE COLLATION IF NOT EXISTS mycoll (locale = 'xx')", .want = "" },
    .{ .sql = "CREATE COLLATION IF NOT EXISTS mycoll FROM \"C\"", .want = "" },
    .{ .sql = "CREATE COLLATION e36 (provider = builtin, locale = 'C', rules = 'x')", .want = "!InvalidObjectDefinition" },
    .{ .sql = "CREATE COLLATION e37 (locale = 'C', deterministic = false, provider = builtin)", .want = "!UnsupportedStatement" },
    .{ .sql = "CREATE COLLATION \"C\" (locale = 'C')", .want = "" },
    .{ .sql = "SELECT count(*) FROM pg_collation WHERE oid >= 16384", .want = "22" },
    .{ .sql = "CREATE SCHEMA cs", .want = "" },
    .{ .sql = "CREATE COLLATION cs.inner_coll (locale = 'POSIX')", .want = "" },
    .{ .sql = "CREATE COLLATION cs.mycoll (locale = 'C.UTF-8')", .want = "" },
    .{ .sql = "SELECT n.nspname, c.collname, c.collcollate FROM pg_collation c JOIN pg_namespace n ON n.oid = c.collnamespace WHERE c.oid >= 16384 AND n.nspname = 'cs' ORDER BY 2", .want = "cs|inner_coll|POSIX;cs|mycoll|C.UTF-8" },
    .{ .sql = "SELECT collation_schema, collation_name FROM information_schema.collations WHERE collation_schema = 'cs' ORDER BY 2", .want = "cs|inner_coll;cs|mycoll" },
};

const alter_steps = [_]Step{
    .{ .sql = "DROP ROLE IF EXISTS w6c_owner", .want = "" },
    .{ .sql = "DROP ROLE IF EXISTS w6c_other", .want = "" },
    .{ .sql = "CREATE ROLE w6c_owner", .want = "" },
    .{ .sql = "CREATE ROLE w6c_other", .want = "" },
    .{ .sql = "CREATE SCHEMA s", .want = "" },
    .{ .sql = "CREATE SCHEMA s2", .want = "" },
    .{ .sql = "CREATE COLLATION mc (locale = 'C')", .want = "" },
    .{ .sql = "CREATE COLLATION s.sc (locale = 'POSIX')", .want = "" },
    .{ .sql = "ALTER COLLATION mc RENAME TO mc2", .want = "" },
    .{ .sql = "ALTER COLLATION mc RENAME TO x", .want = "!UndefinedObject" },
    .{ .sql = "ALTER COLLATION mc2 RENAME TO mc2", .want = "!DuplicateObject" },
    .{ .sql = "ALTER COLLATION s.sc RENAME TO mc2", .want = "" },
    .{ .sql = "SELECT n.nspname, c.collname FROM pg_collation c JOIN pg_namespace n ON n.oid = c.collnamespace WHERE c.oid >= 16384 ORDER BY 1, 2", .want = "public|mc2;s|mc2" },
    .{ .sql = "ALTER COLLATION mc2 SET SCHEMA s", .want = "!DuplicateObject" },
    .{ .sql = "ALTER COLLATION mc2 SET SCHEMA s2", .want = "" },
    .{ .sql = "ALTER COLLATION s.mc2 SET SCHEMA nosuch", .want = "!UndefinedSchema" },
    .{ .sql = "ALTER COLLATION s.mc2 SET SCHEMA s", .want = "" },
    .{ .sql = "ALTER COLLATION s2.mc2 SET SCHEMA s2", .want = "" },
    .{ .sql = "SELECT n.nspname, c.collname FROM pg_collation c JOIN pg_namespace n ON n.oid = c.collnamespace WHERE c.oid >= 16384 ORDER BY 1, 2", .want = "s|mc2;s2|mc2" },
    .{ .sql = "ALTER COLLATION s2.mc2 OWNER TO w6c_owner", .want = "" },
    .{ .sql = "ALTER COLLATION s2.mc2 OWNER TO nosuchrole", .want = "!UndefinedObject" },
    .{ .sql = "SELECT c.collname, r.rolname FROM pg_collation c JOIN pg_roles r ON r.oid = c.collowner WHERE c.oid >= 16384 AND r.rolname LIKE 'w6c%' ORDER BY 1, 2", .want = "mc2|w6c_owner" },
    .{ .sql = "ALTER COLLATION s2.mc2 OWNER TO CURRENT_USER", .want = "" },
    .{ .sql = "SELECT count(*) FROM pg_collation c JOIN pg_roles r ON r.oid = c.collowner WHERE c.oid >= 16384 AND r.rolname LIKE 'w6c%'", .want = "0" },
    .{ .sql = "ALTER COLLATION s2.mc2 OWNER TO w6c_owner", .want = "" },
    .{ .sql = "DROP ROLE w6c_owner", .want = "!DependentObjects" },
    .{ .sql = "ALTER COLLATION s2.mc2 REFRESH VERSION", .want = "" },
    .{ .sql = "ALTER COLLATION \"C\" REFRESH VERSION", .want = "" },
    .{ .sql = "ALTER COLLATION ucs_basic REFRESH VERSION", .want = "" },
    .{ .sql = "ALTER COLLATION \"default\" REFRESH VERSION", .want = "!InternalError" },
    .{ .sql = "ALTER COLLATION nosuch REFRESH VERSION", .want = "!UndefinedObject" },
    .{ .sql = "ALTER COLLATION nosuch RENAME TO y", .want = "!UndefinedObject" },
    .{ .sql = "ALTER COLLATION nos.mc2 RENAME TO y", .want = "!UndefinedSchema" },
    .{ .sql = "CREATE COLLATION b2 (provider = builtin, locale = 'C', version = '2')", .want = "" },
    .{ .sql = "SELECT collname, collversion FROM pg_collation WHERE collname = 'b2'", .want = "b2|2" },
    .{ .sql = "ALTER COLLATION b2 REFRESH VERSION", .want = "" },
    .{ .sql = "SELECT collname, collversion FROM pg_collation WHERE collname = 'b2'", .want = "b2|1" },
    .{ .sql = "ALTER COLLATION b2 REFRESH VERSION", .want = "" },
    .{ .sql = "CREATE COLLATION l2 (locale = '', version = '1.0')", .want = "" },
    .{ .sql = "ALTER COLLATION l2 REFRESH VERSION", .want = "" },
    .{ .sql = "SELECT collname, collversion FROM pg_collation WHERE collname = 'l2'", .want = "l2|2.39" },
    .{ .sql = "SET ROLE w6c_other", .want = "" },
    .{ .sql = "ALTER COLLATION s2.mc2 RENAME TO z", .want = "!InsufficientPrivilege" },
    .{ .sql = "ALTER COLLATION s2.mc2 OWNER TO w6c_other", .want = "!InsufficientPrivilege" },
    .{ .sql = "ALTER COLLATION b2 REFRESH VERSION", .want = "!InsufficientPrivilege" },
    .{ .sql = "DROP COLLATION b2", .want = "!InsufficientPrivilege" },
    .{ .sql = "CREATE COLLATION z (locale = 'C')", .want = "!InsufficientPrivilege" },
    .{ .sql = "RESET ROLE", .want = "" },
    .{ .sql = "DROP COLLATION nosuch", .want = "!UndefinedObject" },
    .{ .sql = "DROP COLLATION IF EXISTS nosuch", .want = "" },
    .{ .sql = "DROP COLLATION IF EXISTS nos.nosuch", .want = "" },
    .{ .sql = "DROP COLLATION nos.nosuch", .want = "!UndefinedSchema" },
    .{ .sql = "DROP COLLATION \"C\"", .want = "!DependentObjects" },
    .{ .sql = "DROP COLLATION pg_catalog.\"POSIX\"", .want = "!DependentObjects" },
    .{ .sql = "DROP COLLATION \"default\"", .want = "!DependentObjects" },
    .{ .sql = "DROP COLLATION ucs_basic CASCADE", .want = "!DependentObjects" },
    .{ .sql = "DROP COLLATION IF EXISTS nosuch, b2", .want = "" },
    .{ .sql = "DROP COLLATION l2, nosuch", .want = "!UndefinedObject" },
    .{ .sql = "SELECT collname FROM pg_collation WHERE oid >= 16384 ORDER BY 1", .want = "l2;mc2;mc2" },
    .{ .sql = "DROP COLLATION l2, s2.mc2, l2 RESTRICT", .want = "" },
    .{ .sql = "SELECT collname FROM pg_collation WHERE oid >= 16384 ORDER BY 1", .want = "mc2" },
    .{ .sql = "CREATE COLLATION s.sc2 (locale = 'C')", .want = "" },
    .{ .sql = "DROP SCHEMA s", .want = "!DependentObjects" },
    .{ .sql = "DROP SCHEMA s CASCADE", .want = "" },
    .{ .sql = "SELECT collname FROM pg_collation WHERE oid >= 16384 ORDER BY 1", .want = "" },
    .{ .sql = "DROP ROLE w6c_owner", .want = "" },
    .{ .sql = "DROP ROLE w6c_other", .want = "" },
};

const deps_steps = [_]Step{
    .{ .sql = "CREATE COLLATION mc (locale = 'C')", .want = "" },
    .{ .sql = "CREATE TABLE t(a text COLLATE mc, b text, c int)", .want = "" },
    .{ .sql = "INSERT INTO t VALUES ('x', 'y', 1)", .want = "" },
    .{ .sql = "SELECT column_name, collation_schema, collation_name FROM information_schema.columns WHERE table_name = 't' ORDER BY ordinal_position", .want = "a|public|mc;b|NULL|NULL;c|NULL|NULL" },
    .{ .sql = "SELECT attname, attcollation >= 16384 FROM pg_attribute WHERE attrelid = 't'::regclass AND attnum > 0 ORDER BY attnum", .want = "a|t;b|f;c|f" },
    .{ .sql = "DROP COLLATION mc", .want = "!DependentObjects" },
    .{ .sql = "DROP COLLATION mc RESTRICT", .want = "!DependentObjects" },
    .{ .sql = "SELECT count(*) FROM pg_collation WHERE collname = 'mc'", .want = "1" },
    .{ .sql = "DROP COLLATION mc CASCADE", .want = "" },
    .{ .sql = "SELECT * FROM t", .want = "y|1" },
    .{ .sql = "SELECT column_name FROM information_schema.columns WHERE table_name = 't' ORDER BY ordinal_position", .want = "b;c" },
    .{ .sql = "CREATE COLLATION mc (locale = 'C')", .want = "" },
    .{ .sql = "CREATE TABLE u(a text, b text COLLATE mc, c text COLLATE mc)", .want = "" },
    .{ .sql = "CREATE VIEW uv AS SELECT a, b FROM u", .want = "" },
    .{ .sql = "INSERT INTO u VALUES ('1', '2', '3')", .want = "" },
    .{ .sql = "DROP COLLATION mc", .want = "!DependentObjects" },
    .{ .sql = "DROP COLLATION mc CASCADE", .want = "" },
    .{ .sql = "SELECT * FROM u", .want = "1" },
    .{ .sql = "SELECT count(*) FROM pg_views WHERE viewname = 'uv'", .want = "0" },
    .{ .sql = "CREATE COLLATION mc (locale = 'C')", .want = "" },
    .{ .sql = "CREATE VIEW v AS SELECT a COLLATE mc AS x FROM u", .want = "" },
    .{ .sql = "SELECT x FROM v", .want = "1" },
    .{ .sql = "DROP COLLATION mc", .want = "!DependentObjects" },
    .{ .sql = "DROP COLLATION mc CASCADE", .want = "" },
    .{ .sql = "SELECT count(*) FROM pg_views WHERE viewname = 'v'", .want = "0" },
    .{ .sql = "CREATE COLLATION mc (locale = 'C')", .want = "" },
    .{ .sql = "CREATE VIEW v2 AS SELECT 'a' < 'b' COLLATE mc AS x", .want = "" },
    .{ .sql = "SELECT * FROM v2", .want = "t" },
    .{ .sql = "DROP COLLATION mc", .want = "!DependentObjects" },
    .{ .sql = "DROP VIEW v2", .want = "" },
    .{ .sql = "CREATE TABLE w(a text CHECK (a > 'x' COLLATE mc))", .want = "" },
    .{ .sql = "DROP COLLATION mc", .want = "!DependentObjects" },
    .{ .sql = "DROP COLLATION mc CASCADE", .want = "" },
    .{ .sql = "DROP TABLE w", .want = "" },
    .{ .sql = "CREATE TABLE w2(b text DEFAULT ('q' COLLATE mc))", .want = "!UndefinedObject" },
    .{ .sql = "INSERT INTO w2 DEFAULT VALUES", .want = "!TableNotFound" },
    .{ .sql = "SELECT b FROM w2", .want = "!TableNotFound" },
    .{ .sql = "DROP COLLATION mc", .want = "!UndefinedObject" },
    .{ .sql = "DROP TABLE w2", .want = "!TableNotFound" },
    .{ .sql = "DROP COLLATION mc", .want = "!UndefinedObject" },
    .{ .sql = "SELECT count(*) FROM pg_collation WHERE collname = 'mc'", .want = "0" },
    .{ .sql = "CREATE SCHEMA s", .want = "" },
    .{ .sql = "CREATE COLLATION s.sc (locale = 'POSIX')", .want = "" },
    .{ .sql = "CREATE TABLE p(a text COLLATE s.sc, b int)", .want = "" },
    .{ .sql = "INSERT INTO p VALUES ('a', 1)", .want = "" },
    .{ .sql = "SELECT column_name, collation_schema, collation_name FROM information_schema.columns WHERE table_name = 'p' ORDER BY ordinal_position", .want = "a|s|sc;b|NULL|NULL" },
    .{ .sql = "DROP SCHEMA s", .want = "!DependentObjects" },
    .{ .sql = "DROP SCHEMA s CASCADE", .want = "" },
    .{ .sql = "SELECT * FROM p", .want = "1" },
    .{ .sql = "CREATE COLLATION mc (locale = 'POSIX')", .want = "" },
    .{ .sql = "CREATE TABLE q(z int, a text, b varchar(4))", .want = "" },
    .{ .sql = "ALTER TABLE q ALTER COLUMN a TYPE text COLLATE mc", .want = "" },
    .{ .sql = "ALTER TABLE q ALTER COLUMN b TYPE varchar(5) COLLATE public.mc", .want = "" },
    .{ .sql = "ALTER TABLE q ADD COLUMN c text COLLATE mc", .want = "" },
    .{ .sql = "ALTER TABLE q ADD COLUMN d int COLLATE mc", .want = "!TypeMismatch" },
    .{ .sql = "ALTER TABLE q ALTER COLUMN c TYPE int COLLATE mc USING 1", .want = "!TypeMismatch" },
    .{ .sql = "ALTER TABLE q ALTER COLUMN c TYPE text COLLATE nosuch", .want = "!UndefinedObject" },
    .{ .sql = "SELECT column_name, collation_name FROM information_schema.columns WHERE table_name = 'q' ORDER BY ordinal_position", .want = "z|NULL;a|mc;b|mc;c|mc" },
    .{ .sql = "DROP COLLATION mc", .want = "!DependentObjects" },
    .{ .sql = "DROP COLLATION mc CASCADE", .want = "" },
    .{ .sql = "SELECT column_name FROM information_schema.columns WHERE table_name = 'q' ORDER BY ordinal_position", .want = "z" },
    .{ .sql = "CREATE TABLE e1(a int COLLATE \"C\")", .want = "!TypeMismatch" },
    .{ .sql = "CREATE TABLE e2(a text COLLATE nosuch)", .want = "!UndefinedObject" },
    .{ .sql = "CREATE TABLE e3(a text COLLATE nos.mc)", .want = "!UndefinedSchema" },
    .{ .sql = "CREATE TABLE e5(a text COLLATE pg_catalog.nosuch)", .want = "!UndefinedObject" },
    .{ .sql = "CREATE COLLATION mc2 (locale = 'C')", .want = "" },
    .{ .sql = "CREATE TABLE w3(a text CHECK (a > 'x' COLLATE mc2), b text DEFAULT ('q' COLLATE mc2), c int, d text GENERATED ALWAYS AS (upper(a COLLATE mc2)) STORED)", .want = "" },
    .{ .sql = "CREATE INDEX w3i ON w3 ((a COLLATE mc2))", .want = "" },
    .{ .sql = "INSERT INTO w3(a, c) VALUES ('yé', 1)", .want = "" },
    .{ .sql = "SELECT a, b, c, d FROM w3 ORDER BY c", .want = "yé|q|1|Yé" },
    .{ .sql = "DROP COLLATION mc2", .want = "!DependentObjects" },
    .{ .sql = "DROP COLLATION mc2 CASCADE", .want = "" },
    .{ .sql = "INSERT INTO w3(a, c) VALUES ('a', 2)", .want = "" },
    .{ .sql = "SELECT * FROM w3 ORDER BY c", .want = "yé|q|1;a|NULL|2" },
    .{ .sql = "SELECT count(*) FROM pg_indexes WHERE tablename = 'w3'", .want = "0" },
    .{ .sql = "SELECT column_name, column_default FROM information_schema.columns WHERE table_name = 'w3' ORDER BY ordinal_position", .want = "a|NULL;b|NULL;c|NULL" },
};

const rename_steps = [_]Step{
    .{ .sql = "CREATE COLLATION mc (locale = 'C')", .want = "" },
    .{ .sql = "CREATE TABLE u(a text, n int)", .want = "" },
    .{ .sql = "INSERT INTO u VALUES ('x', 1)", .want = "" },
    .{ .sql = "CREATE VIEW v AS SELECT a COLLATE mc AS x FROM u", .want = "" },
    .{ .sql = "CREATE VIEW w AS SELECT x FROM v", .want = "" },
    .{ .sql = "ALTER COLLATION mc RENAME TO mc2", .want = "" },
    .{ .sql = "SELECT column_name, collation_name FROM information_schema.columns WHERE table_name IN ('v', 'w') ORDER BY table_name, column_name", .want = "x|mc2;x|mc2" },
    .{ .sql = "DROP COLLATION mc2", .want = "!DependentObjects" },
    .{ .sql = "DROP COLLATION mc2 CASCADE", .want = "" },
    .{ .sql = "SELECT count(*) FROM pg_views WHERE viewname IN ('v', 'w')", .want = "0" },
    .{ .sql = "SELECT * FROM u", .want = "x|1" },
};

const exprs_steps = [_]Step{
    .{ .sql = "CREATE COLLATION mycoll (provider = libc, locale = 'C')", .want = "" },
    .{ .sql = "CREATE COLLATION cu (locale = 'C.UTF-8')", .want = "" },
    .{ .sql = "CREATE SCHEMA s", .want = "" },
    .{ .sql = "CREATE COLLATION s.sc (locale = 'POSIX')", .want = "" },
    .{ .sql = "CREATE TABLE t(a text, b text COLLATE mycoll, n int)", .want = "" },
    .{ .sql = "INSERT INTO t VALUES ('b', 'B', 1), ('A', 'a', 2), ('é', 'É', 3), ('a', 'b', 4)", .want = "" },
    .{ .sql = "SELECT a FROM t ORDER BY a", .want = "A;a;b;é" },
    .{ .sql = "SELECT b FROM t ORDER BY b COLLATE mycoll", .want = "B;a;b;É" },
    .{ .sql = "SELECT a FROM t ORDER BY a COLLATE public.mycoll DESC", .want = "é;b;a;A" },
    .{ .sql = "SELECT a FROM t ORDER BY a COLLATE s.sc", .want = "A;a;b;é" },
    .{ .sql = "SELECT a FROM t ORDER BY a COLLATE cu", .want = "A;a;b;é" },
    .{ .sql = "SELECT a FROM t ORDER BY a COLLATE nosuch", .want = "!UndefinedObject" },
    .{ .sql = "SELECT a FROM t ORDER BY a COLLATE nos.sc", .want = "!UndefinedSchema" },
    .{ .sql = "SELECT a FROM t ORDER BY a COLLATE public.sc", .want = "!UndefinedObject" },
    .{ .sql = "SELECT a FROM t WHERE a < 'b' COLLATE mycoll ORDER BY 1", .want = "A;a" },
    .{ .sql = "SELECT a COLLATE mycoll < b, b < 'x' COLLATE \"C\", a < b FROM t ORDER BY n", .want = "f|t|f;t|t|t;f|f|f;t|t|t" },
    .{ .sql = "SELECT a COLLATE mycoll < b COLLATE \"C\" FROM t", .want = "!CollationMismatch" },
    .{ .sql = "SELECT a COLLATE mycoll < b COLLATE public.mycoll FROM t ORDER BY n", .want = "f;t;f;t" },
    .{ .sql = "SELECT a COLLATE mycoll < b COLLATE cu FROM t", .want = "!CollationMismatch" },
    .{ .sql = "SELECT lower(b) FROM t GROUP BY lower(b) ORDER BY 1", .want = "a;b;É" },
    .{ .sql = "SELECT b COLLATE \"POSIX\" FROM t GROUP BY 1 ORDER BY 1", .want = "B;a;b;É" },
    .{ .sql = "SELECT DISTINCT b COLLATE cu FROM t ORDER BY 1", .want = "B;a;b;É" },
    .{ .sql = "SELECT CASE WHEN n > 2 THEN a ELSE b END FROM t ORDER BY 1", .want = "B;a;a;é" },
    .{ .sql = "SELECT CASE WHEN n > 2 THEN a COLLATE mycoll ELSE b END FROM t ORDER BY 1", .want = "B;a;a;é" },
    .{ .sql = "SELECT CASE WHEN n > 2 THEN a COLLATE \"POSIX\" ELSE b COLLATE mycoll END FROM t", .want = "!CollationMismatch" },
    .{ .sql = "SELECT upper(b), upper(a COLLATE mycoll), upper(a), initcap(b || ' x') FROM t ORDER BY n", .want = "B|B|B|B X;A|A|A|A X;É|é|É|É X;B|A|A|B X" },
    .{ .sql = "SELECT b FROM t UNION SELECT a COLLATE mycoll FROM t ORDER BY 1", .want = "A;B;a;b;É;é" },
    .{ .sql = "SELECT b FROM t UNION SELECT a FROM t ORDER BY 1", .want = "A;B;a;b;É;é" },
    .{ .sql = "SELECT b FROM t INTERSECT SELECT a COLLATE \"C\" FROM t", .want = "a;b" },
    .{ .sql = "SELECT x FROM (VALUES ('b' COLLATE mycoll), ('B'), ('a')) v(x) ORDER BY 1", .want = "B;a;b" },
    .{ .sql = "SELECT x FROM (VALUES ('b' COLLATE mycoll), ('B' COLLATE \"C\")) v(x)", .want = "!CollationMismatch" },
    .{ .sql = "SELECT max(b), min(b COLLATE cu), string_agg(b, ',' ORDER BY b) FROM t", .want = "É|B|B,a,b,É" },
    .{ .sql = "SELECT b IN ('a' COLLATE mycoll, 'B'), b = ANY(ARRAY['a', 'b']) FROM t ORDER BY n", .want = "t|f;t|t;f|f;f|t" },
    .{ .sql = "SELECT coalesce(b, a COLLATE mycoll), nullif(b, 'B') FROM t ORDER BY n", .want = "B|NULL;a|a;É|É;b|b" },
    .{ .sql = "SELECT greatest(b, 'c' COLLATE mycoll), least(a COLLATE cu, 'B') FROM t ORDER BY n", .want = "c|B;c|A;É|B;c|B" },
    .{ .sql = "WITH w AS (SELECT b AS x FROM t) SELECT x FROM w ORDER BY x", .want = "B;a;b;É" },
    .{ .sql = "SELECT x FROM (SELECT b COLLATE \"POSIX\" AS x FROM t) d ORDER BY x DESC", .want = "É;b;a;B" },
    .{ .sql = "SELECT (SELECT b FROM t WHERE n = 1) < 'c' COLLATE mycoll", .want = "t" },
    .{ .sql = "SELECT b LIKE 'B%' COLLATE mycoll, b ILIKE 'é%' FROM t ORDER BY n", .want = "t|f;f|f;f|f;f|f" },
    .{ .sql = "SELECT 'a' COLLATE mycoll COLLATE \"C\", 'a' COLLATE \"C\" COLLATE mycoll", .want = "a|a" },
    .{ .sql = "SELECT 'a' COLLATE nosuch COLLATE mycoll", .want = "!UndefinedObject" },
    .{ .sql = "SELECT 'a' COLLATE mycoll COLLATE nosuch", .want = "!UndefinedObject" },
    .{ .sql = "SELECT 'a' COLLATE pg_c_utf8 COLLATE mycoll", .want = "a" },
    .{ .sql = "SELECT 1 COLLATE mycoll", .want = "!TypeMismatch" },
    .{ .sql = "SELECT 1 COLLATE nosuch", .want = "!TypeMismatch" },
    .{ .sql = "SELECT ARRAY['b', 'a'] COLLATE mycoll", .want = "{b,a}" },
    .{ .sql = "SELECT ('a' COLLATE mycoll)::varchar(3) < 'b' COLLATE \"POSIX\"", .want = "!CollationMismatch" },
    .{ .sql = "SELECT 'a'::varchar(3) COLLATE mycoll || 'b' COLLATE mycoll", .want = "ab" },
    .{ .sql = "SELECT collation for ('a'), collation for ('a' COLLATE mycoll), collation for ('a' COLLATE s.sc), collation for ('a' COLLATE cu), collation for (b), collation for (a) FROM t WHERE n = 1", .want = "NULL|mycoll|s.sc|cu|mycoll|\"default\"" },
    .{ .sql = "SELECT collation for ('x' COLLATE \"C\"), collation for ('x' COLLATE \"POSIX\"), collation for ('x' COLLATE ucs_basic), collation for ('x' COLLATE \"C.utf8\"), collation for ('x' COLLATE \"default\"), collation for ('x'::name)", .want = "\"C\"|\"POSIX\"|ucs_basic|\"C.utf8\"|\"default\"|\"C\"" },
    .{ .sql = "SELECT pg_collation_for('x' COLLATE mycoll), pg_collation_for(NULL::text), pg_typeof(pg_collation_for('x'))", .want = "mycoll|\"default\"|text" },
    .{ .sql = "SELECT collation for (b || a) FROM t WHERE n = 1", .want = "mycoll" },
    .{ .sql = "SELECT collation for (1)", .want = "!TypeMismatch" },
    .{ .sql = "SELECT collation for (n) FROM t", .want = "!TypeMismatch" },
    .{ .sql = "SELECT collation for (NULL)", .want = "NULL" },
    .{ .sql = "SELECT collation for (x) FROM (SELECT b AS x FROM t) d WHERE x = 'a'", .want = "mycoll" },
    .{ .sql = "SET search_path = s, public", .want = "" },
    .{ .sql = "SELECT collation for ('a' COLLATE sc), collation for ('a' COLLATE mycoll)", .want = "sc|mycoll" },
    .{ .sql = "CREATE COLLATION s.mycoll (locale = 'C.UTF-8')", .want = "" },
    .{ .sql = "SELECT collation for ('a' COLLATE mycoll), collation for ('a' COLLATE public.mycoll)", .want = "mycoll|public.mycoll" },
    .{ .sql = "SELECT upper('é' COLLATE mycoll), upper('é' COLLATE public.mycoll)", .want = "É|é" },
    .{ .sql = "RESET search_path", .want = "" },
    .{ .sql = "SELECT collation for ('a' COLLATE s.mycoll), collation for ('a' COLLATE mycoll)", .want = "s.mycoll|mycoll" },
};

const derive_steps = [_]Step{
    .{ .sql = "CREATE TABLE t(a text COLLATE \"C\", b text COLLATE \"POSIX\", c text, d text COLLATE \"C\")", .want = "" },
    .{ .sql = "CREATE TABLE e(a text COLLATE \"C\", b text COLLATE \"POSIX\")", .want = "" },
    .{ .sql = "SELECT a < b FROM e", .want = "" },
    .{ .sql = "SELECT a = b FROM e", .want = "" },
    .{ .sql = "SELECT a || b FROM e", .want = "" },
    .{ .sql = "SELECT a || b FROM e ORDER BY 1", .want = "!CollationMismatch" },
    .{ .sql = "SELECT * FROM e ORDER BY a || b", .want = "!CollationMismatch" },
    .{ .sql = "SELECT a || b FROM e GROUP BY 1", .want = "!CollationMismatch" },
    .{ .sql = "SELECT DISTINCT a || b FROM e", .want = "!CollationMismatch" },
    .{ .sql = "SELECT max(a || b) FROM e", .want = "NULL" },
    .{ .sql = "SELECT upper(a || b) FROM e", .want = "" },
    .{ .sql = "SELECT a < b COLLATE \"C\" FROM e", .want = "" },
    .{ .sql = "SELECT a COLLATE \"C\" < b COLLATE \"POSIX\" FROM e", .want = "!CollationMismatch" },
    .{ .sql = "SELECT a FROM e UNION SELECT b FROM e", .want = "!CollationMismatch" },
    .{ .sql = "SELECT a FROM e UNION ALL SELECT b FROM e", .want = "" },
    .{ .sql = "SELECT a FROM e UNION ALL SELECT b FROM e ORDER BY 1", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a FROM e INTERSECT SELECT b FROM e", .want = "!CollationMismatch" },
    .{ .sql = "SELECT a FROM e EXCEPT ALL SELECT b FROM e", .want = "!CollationMismatch" },
    .{ .sql = "SELECT CASE WHEN true THEN a ELSE b END FROM e", .want = "" },
    .{ .sql = "SELECT CASE WHEN true THEN a ELSE b END FROM e ORDER BY 1", .want = "!CollationMismatch" },
    .{ .sql = "SELECT coalesce(a, b) FROM e", .want = "" },
    .{ .sql = "SELECT a IN (b) FROM e", .want = "" },
    .{ .sql = "SELECT a LIKE b FROM e", .want = "" },
    .{ .sql = "SELECT a ~ b FROM e", .want = "" },
    .{ .sql = "SELECT x FROM (SELECT a || b AS x FROM e) s ORDER BY x", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT x FROM (SELECT a FROM e UNION ALL SELECT b FROM e) s(x) ORDER BY x", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT max(x) FROM (SELECT a || b AS x FROM e) s", .want = "NULL" },
    .{ .sql = "SELECT array_agg(a || b ORDER BY a || b) FROM e", .want = "!CollationMismatch" },
    .{ .sql = "SELECT row_number() OVER (ORDER BY a || b) FROM e", .want = "!CollationMismatch" },
    .{ .sql = "SELECT row_number() OVER (PARTITION BY a || b) FROM e", .want = "!CollationMismatch" },
    .{ .sql = "SELECT count(DISTINCT a || b) FROM e", .want = "!CollationMismatch" },
    .{ .sql = "INSERT INTO t VALUES ('x', 'y', 'z', 'w')", .want = "" },
    .{ .sql = "INSERT INTO e VALUES ('x', 'y'), ('z', 'w')", .want = "" },
    .{ .sql = "SELECT a < b FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a = b FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a <> b FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a || b FROM t", .want = "xy" },
    .{ .sql = "SELECT upper(a || b) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT lower(a || b) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT initcap(a || b) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a LIKE b FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a ILIKE b FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a ~ b FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a ~* b FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a SIMILAR TO b FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a IN (b) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a = ANY(ARRAY[b]) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a BETWEEN b AND 'z' FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT max(a || b) FROM t", .want = "xy" },
    .{ .sql = "SELECT max(a || b) FROM e", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT min(a || b) FROM e", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT greatest(a, b) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT nullif(a, b) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a < d, a < c, c < b FROM t", .want = "f|t|f" },
    .{ .sql = "SELECT length(a || b), (a || b) IS NULL FROM t", .want = "2|f" },
    .{ .sql = "SELECT position(a in b) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT strpos(a, b) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT replace(a, b, 'q') FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT starts_with(a, b) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT split_part(a, b, 1) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT translate(a, b, 'q'), btrim(a, b), substr(a || b, 1) FROM t", .want = "x|x|xy" },
    .{ .sql = "SELECT regexp_replace(a, b, 'q') FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT regexp_match(a, b) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT regexp_count(a, b) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a ~ b COLLATE \"C\", a = b COLLATE \"C\" FROM t", .want = "f|f" },
    .{ .sql = "SELECT (a || b) COLLATE \"C\" FROM t", .want = "xy" },
    .{ .sql = "SELECT a IN (SELECT b FROM e) FROM e", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT a = ANY(SELECT b FROM e) FROM e", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT (SELECT b FROM e LIMIT 1) = a FROM e", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT CASE a WHEN b THEN 1 END FROM e", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT CASE a WHEN 'x' THEN 1 END FROM e ORDER BY 1", .want = "1;NULL" },
    .{ .sql = "SELECT NULL::text COLLATE \"C\" < b FROM e", .want = "NULL;NULL" },
    .{ .sql = "SELECT a < NULL::text FROM t", .want = "NULL" },
    .{ .sql = "SELECT upper(NULL::text COLLATE \"C\" || b) FROM e", .want = "NULL;NULL" },
    .{ .sql = "SELECT a || b FROM e ORDER BY 1 COLLATE \"C\"", .want = "!TypeMismatch" },
    .{ .sql = "SELECT x FROM (SELECT a || b AS x FROM t) s", .want = "xy" },
    .{ .sql = "SELECT x < 'a' FROM (SELECT a || b AS x FROM t) s", .want = "f" },
    .{ .sql = "SELECT upper(x) FROM (SELECT a || b AS x FROM t) s", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT collation for (x) FROM (SELECT a || b AS x FROM t) s", .want = "NULL" },
    .{ .sql = "SELECT collation for (x) FROM (SELECT a COLLATE \"POSIX\" AS x FROM t) s", .want = "\"POSIX\"" },
    .{ .sql = "SELECT collation for ((SELECT a COLLATE \"POSIX\" FROM t))", .want = "\"POSIX\"" },
    .{ .sql = "SELECT (SELECT a COLLATE \"POSIX\" FROM t) < a COLLATE \"C\" FROM t", .want = "f" },
    .{ .sql = "SELECT (SELECT a FROM t) < b FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT collation for (x) FROM (SELECT a FROM e UNION ALL SELECT b FROM e) s(x)", .want = "NULL;NULL;NULL;NULL" },
    .{ .sql = "SELECT collation for (x) FROM (SELECT a FROM e UNION SELECT a FROM e) s(x)", .want = "\"C\";\"C\"" },
    .{ .sql = "SELECT collation for (x) FROM (SELECT a COLLATE \"POSIX\" FROM e UNION SELECT b FROM e) s(x)", .want = "\"POSIX\";\"POSIX\";\"POSIX\";\"POSIX\"" },
    .{ .sql = "SELECT a COLLATE \"C\" FROM e UNION SELECT b COLLATE \"POSIX\" FROM e", .want = "!CollationMismatch" },
    .{ .sql = "SELECT collation for (column1) FROM (VALUES ('a' COLLATE \"C\"), ('b')) v", .want = "\"C\";\"C\"" },
    .{ .sql = "SELECT collation for (column1) FROM (VALUES ('a' COLLATE \"C\"), ('b' COLLATE \"C\")) v", .want = "\"C\";\"C\"" },
    .{ .sql = "SELECT collation for (x) FROM (SELECT a FROM t GROUP BY a) s(x)", .want = "\"C\"" },
    .{ .sql = "WITH w AS (SELECT a || b AS x FROM t) SELECT collation for (x) FROM w", .want = "NULL" },
    .{ .sql = "WITH w AS (SELECT a AS x FROM t) SELECT collation for (x) FROM w", .want = "\"C\"" },
    .{ .sql = "SELECT collation for (a), collation for (c), collation for (nspname) FROM t, pg_namespace WHERE nspname = 'public'", .want = "\"C\"|\"default\"|\"C\"" },
    .{ .sql = "SELECT collation for (column_name) FROM information_schema.columns WHERE table_name = 'e' AND column_name = 'a'", .want = "\"C\"" },
    .{ .sql = "SELECT nspname < a, nspname < b, nspname || c FROM t, pg_namespace WHERE nspname = 'public'", .want = "!IndeterminateCollation" },
};

const ctype_steps = [_]Step{
    .{ .sql = "CREATE COLLATION lc (provider = libc, locale = 'C')", .want = "" },
    .{ .sql = "CREATE COLLATION lu (provider = libc, locale = 'C.UTF-8')", .want = "" },
    .{ .sql = "CREATE COLLATION mixed (lc_collate = 'C', lc_ctype = 'C.UTF-8')", .want = "" },
    .{ .sql = "CREATE COLLATION mixed2 (lc_collate = 'C.UTF-8', lc_ctype = 'POSIX')", .want = "" },
    .{ .sql = "CREATE COLLATION bc (provider = builtin, locale = 'C')", .want = "" },
    .{ .sql = "CREATE COLLATION env (locale = '')", .want = "" },
    .{ .sql = "CREATE TABLE ct(c text COLLATE \"C\", p text COLLATE \"POSIX\", u text COLLATE \"C.utf8\", d text, l text COLLATE lc, m text COLLATE mixed, m2 text COLLATE mixed2, b text COLLATE bc, k text COLLATE ucs_basic, v text COLLATE env)", .want = "" },
    .{ .sql = "INSERT INTO ct VALUES ('éa ÉB ñ1x', 'éa ÉB ñ1x', 'éa ÉB ñ1x', 'éa ÉB ñ1x', 'éa ÉB ñ1x', 'éa ÉB ñ1x', 'éa ÉB ñ1x', 'éa ÉB ñ1x', 'éa ÉB ñ1x', 'éa ÉB ñ1x')", .want = "" },
    .{ .sql = "SELECT upper(c), upper(p), upper(u), upper(d), upper(l), upper(m), upper(m2), upper(b), upper(k), upper(v) FROM ct", .want = "éA ÉB ñ1X|éA ÉB ñ1X|ÉA ÉB Ñ1X|ÉA ÉB Ñ1X|éA ÉB ñ1X|ÉA ÉB Ñ1X|éA ÉB ñ1X|éA ÉB ñ1X|éA ÉB ñ1X|ÉA ÉB Ñ1X" },
    .{ .sql = "SELECT lower(c), lower(p), lower(u), lower(d), lower(l), lower(m), lower(m2), lower(b), lower(k), lower(v) FROM ct", .want = "éa Éb ñ1x|éa Éb ñ1x|éa éb ñ1x|éa éb ñ1x|éa Éb ñ1x|éa éb ñ1x|éa Éb ñ1x|éa Éb ñ1x|éa Éb ñ1x|éa éb ñ1x" },
    .{ .sql = "SELECT initcap(c), initcap(p), initcap(u), initcap(d), initcap(l), initcap(m), initcap(m2), initcap(b), initcap(k), initcap(v) FROM ct", .want = "éA ÉB ñ1x|éA ÉB ñ1x|Éa Éb Ñ1x|Éa Éb Ñ1x|éA ÉB ñ1x|Éa Éb Ñ1x|éA ÉB ñ1x|éA ÉB ñ1x|éA ÉB ñ1x|Éa Éb Ñ1x" },
    .{ .sql = "SELECT upper('é' COLLATE \"C\"), upper('é' COLLATE \"POSIX\"), upper('é' COLLATE ucs_basic), upper('é' COLLATE \"C.utf8\"), upper('é' COLLATE \"default\"), upper('é' COLLATE lc), upper('é' COLLATE lu), upper('é' COLLATE bc)", .want = "é|é|é|É|É|é|É|é" },
    .{ .sql = "SELECT lower('ÀÉÎ' COLLATE \"C\"), lower('ÀÉÎ' COLLATE lu), initcap('élan vital' COLLATE \"C\"), initcap('élan vital' COLLATE lu), initcap('éa' COLLATE \"C\"), initcap('aé b' COLLATE \"C\")", .want = "ÀÉÎ|àéî|éLan Vital|Élan Vital|éA|Aé B" },
    .{ .sql = "SELECT upper(c || '') , lower(c COLLATE lu), upper(u COLLATE \"C\") FROM ct", .want = "éA ÉB ñ1X|éa éb ñ1x|éA ÉB ñ1X" },
    .{ .sql = "SELECT 'É' ILIKE 'é', 'É' ILIKE 'é' COLLATE \"C\", 'É' ILIKE 'é' COLLATE lc, 'É' ILIKE 'é' COLLATE lu, 'A' ILIKE 'a' COLLATE \"C\", c ILIKE '%É%', u ILIKE '%É%', l ILIKE '%ÉB%', d ILIKE 'ÉA%' FROM ct", .want = "t|f|f|t|t|t|t|t|t" },
    .{ .sql = "SELECT 'É' NOT ILIKE 'é' COLLATE \"C\", 'aÉ' ILIKE 'A_' COLLATE \"C\", 'aÉ' ILIKE 'A%' COLLATE \"C\", 'Éa' ILIKE '_A' COLLATE \"C\"", .want = "t|t|t|t" },
    .{ .sql = "SELECT 'É' ~* 'é', 'É' ~* 'é' COLLATE \"C\", 'É' ~* 'é' COLLATE lu, c ~* 'ÉA', u ~* 'ÉA', 'É' !~* 'é' COLLATE \"C\" FROM ct", .want = "t|f|t|f|t|t" },
    .{ .sql = "SELECT 'é' ~ '[[:alpha:]]', 'é' ~ '[[:alpha:]]' COLLATE \"C\", 'é' COLLATE lc ~ '[[:alpha:]]', 'é' COLLATE lu ~ '[[:alpha:]]', 'é' ~ '\\w' COLLATE \"C\", 'é' ~ '\\w', 'é' COLLATE bc ~ '[[:lower:]]'", .want = "t|f|f|t|f|t|f" },
    .{ .sql = "SELECT 'É' ~ '[[:upper:]]' COLLATE \"C\", 'É' ~ '[[:upper:]]', ' ' ~ '[[:space:]]' COLLATE \"C\", 'é' ~ '[^[:alpha:]]' COLLATE \"C\", 'é' ~ '\\W' COLLATE \"C\", 'é' ~ '[[:alnum:]]' COLLATE \"C\", 'é' ~ '[[:print:]]' COLLATE \"C\", 'é' ~ '[[:graph:]]' COLLATE \"C\", 'é' ~ '[[:punct:]]' COLLATE \"C\"", .want = "f|t|t|t|t|f|f|f|f" },
    .{ .sql = "SELECT regexp_replace('ÉéE' COLLATE \"C\", 'é', 'x', 'gi'), regexp_replace('ÉéE', 'é', 'x', 'gi'), regexp_match('xÉ' COLLATE \"C\", '[[:alpha:]]+'), regexp_match('xÉ', '[[:alpha:]]+')", .want = "ÉxE|xxE|{x}|{xÉ}" },
    .{ .sql = "SELECT regexp_count('ÉéE' COLLATE \"C\", 'é', 1, 'i'), regexp_count('ÉéE', 'é', 1, 'i'), regexp_like('É' COLLATE \"C\", 'é', 'i'), regexp_like('É', 'é', 'i')", .want = "1|2|f|t" },
    .{ .sql = "SELECT regexp_split_to_array('aÉbéc' COLLATE \"C\", 'é', 'i'), regexp_split_to_array('aÉbéc', 'é', 'i'), regexp_instr('xÉ' COLLATE \"C\", '[[:alpha:]]', 1, 2), regexp_substr('xÉy' COLLATE \"C\", '[[:alpha:]]+')", .want = "{aÉb,c}|{a,b,c}|0|x" },
    .{ .sql = "SELECT 'éa' ~ '\\yéa\\y' COLLATE \"C\", 'éa' ~ '\\yéa\\y', 'xé' ~ 'x\\M' COLLATE \"C\", 'xé' ~ 'x\\M'", .want = "f|t|t|f" },
    .{ .sql = "SELECT 'É' SIMILAR TO '[[:alpha:]]' COLLATE \"C\", 'É' SIMILAR TO '[[:alpha:]]'", .want = "f|t" },
    .{ .sql = "SELECT 'É' ~* '[é]' COLLATE \"C\", 'É' ~* '[é]', 'É' ~* '[à-ê]' COLLATE \"C\", 'É' ~* '[à-ê]'", .want = "f|t|f|t" },
    .{ .sql = "SELECT substring('xÉy' COLLATE \"C\" from '[[:alpha:]]+'), substring('xÉy' from '[[:alpha:]]+')", .want = "x|xÉy" },
    .{ .sql = "SELECT 'ÉÉ' ~* '(é)\\1' COLLATE \"C\", 'ÉÉ' ~* '(é)\\1', 'éÉ' ~* '(é)\\1' COLLATE \"C\", 'éÉ' ~* '(é)\\1'", .want = "f|t|f|t" },
    .{ .sql = "SELECT upper('ﬀ' COLLATE lu), upper('ß'), upper('ß' COLLATE \"C\"), lower('İ'), lower('İ' COLLATE \"POSIX\")", .want = "ﬀ|ß|ß|i|İ" },
    .{ .sql = "SELECT casefold('ABC'), casefold('ÉA'), casefold('ÉA' COLLATE \"C\"), casefold('ẞ'), casefold('ẞ' COLLATE \"POSIX\")", .want = "abc|éa|Éa|ß|ẞ" },
    .{ .sql = "CREATE TABLE t(a text COLLATE \"C\", b text COLLATE \"POSIX\")", .want = "" },
    .{ .sql = "INSERT INTO t VALUES ('X', 'Y')", .want = "" },
    .{ .sql = "SELECT casefold(a || b) FROM t", .want = "!IndeterminateCollation" },
    .{ .sql = "SELECT casefold(a) FROM t", .want = "x" },
};

const indexes_steps = [_]Step{
    .{ .sql = "CREATE COLLATION mc (locale = 'C')", .want = "" },
    .{ .sql = "CREATE TABLE u(a text, b text, n int)", .want = "" },
    .{ .sql = "INSERT INTO u VALUES ('b', 'B', 1), ('A', 'a', 2)", .want = "" },
    .{ .sql = "CREATE INDEX ui ON u(a COLLATE \"C\")", .want = "" },
    .{ .sql = "CREATE INDEX ui2 ON u(a collate \"C\" DESC)", .want = "" },
    .{ .sql = "CREATE INDEX ui3 ON u((a || b) COLLATE \"POSIX\")", .want = "" },
    .{ .sql = "CREATE INDEX ui5 ON u(a COLLATE \"default\")", .want = "" },
    .{ .sql = "CREATE INDEX ui6 ON u(b COLLATE mc)", .want = "" },
    .{ .sql = "CREATE INDEX ui7 ON u(n COLLATE \"C\")", .want = "!TypeMismatch" },
    .{ .sql = "CREATE INDEX ui8 ON u(a COLLATE nosuch)", .want = "!UndefinedObject" },
    .{ .sql = "SELECT indexname, indexdef FROM pg_indexes WHERE tablename = 'u' ORDER BY 1", .want = "ui|CREATE INDEX ui ON public.u USING btree (a COLLATE \"C\");ui2|CREATE INDEX ui2 ON public.u USING btree (a COLLATE \"C\" DESC);ui3|CREATE INDEX ui3 ON public.u USING btree (((a || b)) COLLATE \"POSIX\");ui5|CREATE INDEX ui5 ON public.u USING btree (a);ui6|CREATE INDEX ui6 ON public.u USING btree (b COLLATE mc)" },
    .{ .sql = "SELECT a FROM u WHERE a = 'b'", .want = "b" },
    .{ .sql = "SELECT a FROM u ORDER BY a COLLATE \"C\"", .want = "A;b" },
    .{ .sql = "DROP COLLATION mc", .want = "!DependentObjects" },
    .{ .sql = "DROP COLLATION mc CASCADE", .want = "" },
    .{ .sql = "SELECT indexname FROM pg_indexes WHERE tablename = 'u' ORDER BY 1", .want = "ui;ui2;ui3;ui5" },
};

const views_steps = [_]Step{
    .{ .sql = "CREATE COLLATION mc (locale = 'POSIX')", .want = "" },
    .{ .sql = "CREATE TABLE u(a text, b text COLLATE mc, n int)", .want = "" },
    .{ .sql = "INSERT INTO u VALUES ('b', 'B', 1), ('A', 'a', 2)", .want = "" },
    .{ .sql = "CREATE VIEW v AS SELECT a COLLATE \"POSIX\" AS x, a || b AS y, a::varchar AS z, (a COLLATE \"C\") || (b COLLATE \"C\") AS w, b, n FROM u", .want = "" },
    .{ .sql = "SELECT column_name, collation_schema, collation_name FROM information_schema.columns WHERE table_name = 'v' ORDER BY ordinal_position", .want = "x|pg_catalog|POSIX;y|public|mc;z|NULL|NULL;w|pg_catalog|C;b|public|mc;n|NULL|NULL" },
    .{ .sql = "SELECT attname, attcollation < 16384, CASE WHEN attcollation < 16384 THEN attcollation END FROM pg_attribute WHERE attrelid = 'v'::regclass AND attnum <= 4 ORDER BY attnum", .want = "x|t|951;y|f|NULL;z|t|100;w|t|950" },
    .{ .sql = "SELECT collation for (x), collation for (y), collation for (b) FROM v WHERE n = 1", .want = "\"POSIX\"|mc|mc" },
    .{ .sql = "SELECT x FROM v ORDER BY x", .want = "A;b" },
    .{ .sql = "CREATE TABLE cc(a text COLLATE \"C\", b text COLLATE \"POSIX\")", .want = "" },
    .{ .sql = "CREATE VIEW v2 AS SELECT a || b AS y FROM cc", .want = "!IndeterminateCollation" },
    .{ .sql = "CREATE VIEW v3 AS SELECT (a || b) COLLATE \"C\" AS y FROM cc", .want = "" },
    .{ .sql = "SELECT column_name, collation_name FROM information_schema.columns WHERE table_name = 'v3'", .want = "y|C" },
    .{ .sql = "CREATE TABLE ct AS SELECT a || b AS y, a FROM cc", .want = "!IndeterminateCollation" },
    .{ .sql = "CREATE TABLE ct2 AS SELECT a COLLATE \"POSIX\" AS y, b, a FROM cc", .want = "" },
    .{ .sql = "SELECT attname, attcollation FROM pg_attribute WHERE attrelid = 'ct2'::regclass AND attnum > 0 ORDER BY attnum", .want = "y|951;b|951;a|950" },
    .{ .sql = "CREATE TABLE ct3 AS SELECT b COLLATE mc AS y FROM u", .want = "" },
    .{ .sql = "SELECT column_name, collation_name FROM information_schema.columns WHERE table_name = 'ct3'", .want = "y|mc" },
    .{ .sql = "CREATE TABLE lk (LIKE cc)", .want = "" },
    .{ .sql = "SELECT attname, attcollation FROM pg_attribute WHERE attrelid = 'lk'::regclass AND attnum > 0 ORDER BY attnum", .want = "a|950;b|951" },
    .{ .sql = "CREATE VIEW v4 AS SELECT b FROM u", .want = "" },
    .{ .sql = "SELECT column_name, collation_name FROM information_schema.columns WHERE table_name = 'v4'", .want = "b|mc" },
    .{ .sql = "DROP COLLATION mc", .want = "!DependentObjects" },
    .{ .sql = "SELECT x FROM (SELECT a FROM cc UNION ALL SELECT b FROM cc) s(x)", .want = "" },
    .{ .sql = "CREATE VIEW v5 AS SELECT a FROM cc UNION ALL SELECT b FROM cc", .want = "!IndeterminateCollation" },
    .{ .sql = "CREATE VIEW v6 AS SELECT a FROM cc UNION ALL SELECT a COLLATE \"POSIX\" FROM cc", .want = "" },
    .{ .sql = "SELECT column_name, collation_name FROM information_schema.columns WHERE table_name = 'v6'", .want = "a|POSIX" },
    .{ .sql = "CREATE MATERIALIZED VIEW mv AS SELECT a COLLATE \"POSIX\" AS x FROM cc", .want = "" },
    .{ .sql = "SELECT attname, attcollation FROM pg_attribute WHERE attrelid = 'mv'::regclass AND attnum > 0", .want = "x|951" },
};

const misc_steps = [_]Step{
    .{ .sql = "CREATE COLLATION mc (locale = 'C')", .want = "" },
    .{ .sql = "CREATE SCHEMA s", .want = "" },
    .{ .sql = "CREATE COLLATION s.sc (locale = 'POSIX')", .want = "" },
    .{ .sql = "COMMENT ON COLLATION mc IS 'my collation'", .want = "" },
    .{ .sql = "COMMENT ON COLLATION s.sc IS 'schema collation'", .want = "" },
    .{ .sql = "COMMENT ON COLLATION nosuch IS 'x'", .want = "!UndefinedObject" },
    .{ .sql = "SELECT obj_description(c.oid, 'pg_collation') FROM pg_collation c WHERE c.collname IN ('mc', 'sc') ORDER BY 1", .want = "my collation;schema collation" },
    .{ .sql = "SELECT d.description FROM pg_description d JOIN pg_collation c ON c.oid = d.objoid WHERE d.classoid = 'pg_collation'::regclass AND c.oid >= 16384 ORDER BY 1", .want = "my collation;schema collation" },
    .{ .sql = "COMMENT ON COLLATION mc IS NULL", .want = "" },
    .{ .sql = "SELECT count(*) FROM pg_description WHERE classoid = 'pg_collation'::regclass AND objoid >= 16384", .want = "1" },
    .{ .sql = "DROP SCHEMA s CASCADE", .want = "" },
    .{ .sql = "SELECT count(*) FROM pg_description WHERE classoid = 'pg_collation'::regclass AND objoid >= 16384", .want = "0" },
    .{ .sql = "COMMENT ON COLLATION mc IS 'again'", .want = "" },
    .{ .sql = "DROP COLLATION mc", .want = "" },
    .{ .sql = "SELECT count(*) FROM pg_description WHERE classoid = 'pg_collation'::regclass AND objoid >= 16384", .want = "0" },
    .{ .sql = "CREATE TABLE u(a text)", .want = "" },
    .{ .sql = "SELECT grantee, object_schema, object_name, object_type, privilege_type, is_grantable FROM information_schema.usage_privileges WHERE object_type = 'COLLATION' AND object_schema <> 'pg_catalog'", .want = "" },
    .{ .sql = "CREATE COLLATION mc2 (locale = 'C.UTF-8')", .want = "" },
    .{ .sql = "SELECT grantee, object_schema, object_name, object_type, privilege_type, is_grantable FROM information_schema.usage_privileges WHERE object_type = 'COLLATION' AND object_schema <> 'pg_catalog'", .want = "PUBLIC|public|mc2|COLLATION|USAGE|NO" },
    .{ .sql = "SELECT count(*) FROM information_schema.role_usage_grants WHERE object_type = 'COLLATION' AND object_schema <> 'pg_catalog'", .want = "1" },
};

// ---- operator families and classes, text search objects, conversions and
// languages (ddl-objects lane; native PostgreSQL 18.7, alter_generic) ------

fn ddlObjects() !void {
    reset();
    try steps(&ddl_object_steps);
    try sameState(&ddl_object_probes);
}

const ddl_object_probes = [_][]const u8{
    "SELECT n.nspname, o.opfname, r.rolname FROM pg_opfamily o JOIN pg_namespace n ON n.oid = o.opfnamespace JOIN pg_roles r ON r.oid = o.opfowner WHERE o.oid >= 16384 ORDER BY 1, 2",
    "SELECT n.nspname, o.opcname, o.opcdefault FROM pg_opclass o JOIN pg_namespace n ON n.oid = o.opcnamespace WHERE o.oid >= 16384 ORDER BY 1, 2",
    "SELECT dictname, dictinitoption FROM pg_ts_dict WHERE oid >= 16384 ORDER BY 1",
    "SELECT cfgname, cfgparser FROM pg_ts_config WHERE oid >= 16384 ORDER BY 1",
    "SELECT prsname FROM pg_ts_parser WHERE oid >= 16384 ORDER BY 1",
    "SELECT tmplname FROM pg_ts_template WHERE oid >= 16384 ORDER BY 1",
    "SELECT conname, conforencoding, contoencoding FROM pg_conversion ORDER BY 1",
    "SELECT lanname, lanpltrusted FROM pg_language WHERE oid >= 16384 ORDER BY 1",
};

const ddl_object_steps = [_]Step{
    .{ .sql = "CREATE SCHEMA d1", .want = "" },
    .{ .sql = "CREATE SCHEMA d2", .want = "" },
    .{ .sql = "SET search_path = d1, public", .want = "" },
    .{ .sql = "CREATE ROLE ddl_a", .want = "" },
    .{ .sql = "CREATE ROLE ddl_b", .want = "" },
    .{ .sql = "GRANT CREATE ON SCHEMA d1, d2 TO ddl_a, ddl_b", .want = "" },
    // Operator families and classes (a class without FAMILY gets one).
    .{ .sql = "CREATE OPERATOR FAMILY f1 USING hash", .want = "" },
    .{ .sql = "CREATE OPERATOR FAMILY f1 USING hash", .want = "!DuplicateObject" },
    .{ .sql = "CREATE OPERATOR FAMILY f1 USING btree", .want = "" },
    .{ .sql = "CREATE OPERATOR FAMILY f9 USING nosuch", .want = "!UndefinedObject" },
    .{ .sql = "CREATE OPERATOR CLASS c1 FOR TYPE uuid USING hash AS STORAGE uuid", .want = "" },
    .{ .sql = "CREATE OPERATOR CLASS c2 DEFAULT FOR TYPE int4 USING hash FAMILY f1 AS STORAGE int4", .want = "" },
    .{ .sql = "SELECT f.opfname FROM pg_opclass c JOIN pg_opfamily f ON f.oid = c.opcfamily WHERE c.opcname IN ('c1', 'c2') ORDER BY 1", .want = "c1;f1" },
    .{ .sql = "ALTER OPERATOR FAMILY f1 USING hash RENAME TO c1", .want = "!DuplicateObject" },
    .{ .sql = "ALTER OPERATOR FAMILY f1 USING hash RENAME TO f2", .want = "" },
    .{ .sql = "ALTER OPERATOR FAMILY f2 USING hash OWNER TO ddl_a", .want = "" },
    .{ .sql = "ALTER OPERATOR FAMILY f2 USING hash SET SCHEMA d2", .want = "" },
    .{ .sql = "ALTER OPERATOR FAMILY nosuch USING hash RENAME TO x", .want = "!UndefinedObject" },
    .{ .sql = "ALTER OPERATOR CLASS c1 USING hash OWNER TO ddl_b", .want = "" },
    .{ .sql = "SET ROLE ddl_b", .want = "" },
    .{ .sql = "ALTER OPERATOR FAMILY d2.f2 USING hash RENAME TO f3", .want = "!InsufficientPrivilege" },
    .{ .sql = "ALTER OPERATOR CLASS c1 USING hash OWNER TO ddl_a", .want = "!InsufficientPrivilege" },
    .{ .sql = "ALTER OPERATOR CLASS c1 USING hash RENAME TO c3", .want = "" },
    .{ .sql = "CREATE OPERATOR FAMILY f4 USING hash", .want = "!InsufficientPrivilege" },
    .{ .sql = "RESET ROLE", .want = "" },
    // Text search objects.
    .{ .sql = "CREATE TEXT SEARCH DICTIONARY td1 (template = simple, stopwords = english)", .want = "" },
    .{ .sql = "CREATE TEXT SEARCH DICTIONARY td1 (template = simple)", .want = "!PrimaryKeyViolation" },
    .{ .sql = "CREATE TEXT SEARCH DICTIONARY td2 (stopwords = english)", .want = "!InvalidParameterValue" },
    // The ispell template exists now: dispell_init's 22023 "missing AffFile parameter".
    .{ .sql = "CREATE TEXT SEARCH DICTIONARY td2 (template = ispell)", .want = "!InvalidParameterValue" },
    .{ .sql = "CREATE TEXT SEARCH CONFIGURATION tc1 (copy = english)", .want = "" },
    .{ .sql = "CREATE TEXT SEARCH CONFIGURATION tc2 (parser = default)", .want = "" },
    .{ .sql = "CREATE TEXT SEARCH CONFIGURATION tc3 (parser = default, copy = english)", .want = "!Syntax" },
    .{ .sql = "CREATE TEXT SEARCH CONFIGURATION tc3 (foo = bar)", .want = "!Syntax" },
    .{ .sql = "CREATE TEXT SEARCH TEMPLATE tt1 (lexize = dsimple_lexize)", .want = "" },
    .{ .sql = "CREATE TEXT SEARCH TEMPLATE tt2 (\"Init\" = init_function)", .want = "!Syntax" },
    .{ .sql = "CREATE TEXT SEARCH TEMPLATE tt2 (init = dsimple_init)", .want = "!InvalidObjectDefinition" },
    .{ .sql = "CREATE TEXT SEARCH PARSER tp1 (start = prsd_start, gettoken = prsd_nexttoken, end = prsd_end, lextypes = prsd_lextype)", .want = "" },
    .{ .sql = "CREATE TEXT SEARCH PARSER tp2 (start = nosuch)", .want = "!UndefinedFunction" },
    .{ .sql = "CREATE TEXT SEARCH DICTIONARY td3 (template = tt1)", .want = "" },
    .{ .sql = "DROP TEXT SEARCH TEMPLATE tt1", .want = "!DependentObjects" },
    .{ .sql = "ALTER TEXT SEARCH DICTIONARY td1 RENAME TO td3", .want = "!DuplicateObject" },
    .{ .sql = "ALTER TEXT SEARCH DICTIONARY td1 SET SCHEMA d2", .want = "" },
    .{ .sql = "ALTER TEXT SEARCH CONFIGURATION tc1 OWNER TO ddl_a", .want = "" },
    .{ .sql = "ALTER TEXT SEARCH PARSER tp1 RENAME TO tp2", .want = "" },
    // Conversions and languages.
    .{ .sql = "CREATE CONVERSION cv1 FOR 'LATIN1' TO 'UTF8' FROM iso8859_1_to_utf8", .want = "" },
    .{ .sql = "CREATE CONVERSION cv1 FOR 'LATIN1' TO 'UTF8' FROM iso8859_1_to_utf8", .want = "!DuplicateObject" },
    .{ .sql = "CREATE CONVERSION cv2 FOR 'NOPE' TO 'UTF8' FROM iso8859_1_to_utf8", .want = "!UndefinedObject" },
    .{ .sql = "CREATE CONVERSION cv2 FOR 'LATIN1' TO 'UTF8' FROM nosuch", .want = "!UndefinedFunction" },
    .{ .sql = "ALTER CONVERSION cv1 RENAME TO cv2", .want = "" },
    .{ .sql = "CREATE LANGUAGE l1 HANDLER plpgsql_call_handler", .want = "" },
    .{ .sql = "CREATE LANGUAGE l1 HANDLER plpgsql_call_handler", .want = "!DuplicateObject" },
    .{ .sql = "ALTER LANGUAGE l1 RENAME TO plpgsql", .want = "!DuplicateObject" },
    .{ .sql = "ALTER LANGUAGE l1 OWNER TO ddl_a", .want = "" },
    .{ .sql = "SELECT lanname, r.rolname FROM pg_language l JOIN pg_roles r ON r.oid = l.lanowner WHERE lanname = 'l1'", .want = "l1|ddl_a" },
    // DROP, IF EXISTS, CASCADE and DROP SCHEMA.
    .{ .sql = "DROP OPERATOR FAMILY nosuch USING hash", .want = "!UndefinedObject" },
    .{ .sql = "DROP OPERATOR FAMILY IF EXISTS nosuch USING hash", .want = "" },
    .{ .sql = "DROP OPERATOR CLASS c3 USING hash", .want = "" },
    .{ .sql = "DROP TEXT SEARCH TEMPLATE tt1 CASCADE", .want = "" },
    .{ .sql = "SELECT count(*) FROM pg_ts_dict WHERE dictname = 'td3'", .want = "0" },
    .{ .sql = "DROP LANGUAGE l1", .want = "" },
    .{ .sql = "DROP CONVERSION IF EXISTS cv2, nosuch", .want = "" },
    .{ .sql = "DROP SCHEMA d2 CASCADE", .want = "" },
    .{ .sql = "SELECT opfname FROM pg_opfamily WHERE oid >= 16384 ORDER BY 1", .want = "c1;f1" },
};
