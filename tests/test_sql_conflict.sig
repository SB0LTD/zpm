//! SQLite's conflict clauses (lang_conflict.html) under
//! Database.setSqliteSemantics: INSERT OR REPLACE / IGNORE / ABORT / FAIL /
//! ROLLBACK and UPDATE OR ..., beside an upsert. REPLACE deletes every row
//! the new one conflicts with on its PRIMARY KEY, UNIQUE constraints and
//! unique indexes, then inserts (a fresh key unless one is given); IGNORE
//! skips a row breaking NOT NULL, CHECK, UNIQUE or PRIMARY KEY. Under
//! PostgreSQL's rules (the switch off) `INSERT OR` stays a syntax error.
//! WhatsApp's event_config statement, run 1000 times with one key, leaves
//! one row. The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 16, .columns = 8, .rows_per_table = 64, .name_bytes = 32, .text_bytes = 512, .nulls_first_ascending = true, .integer_bits = 64, .transactions = 4, .sequences = 4, .expr_nodes = 768, .routines = 4, .triggers = 4, .routine_depth = 8, .nested_statements = 4, .work_rows = 256 });

var assertions: usize = 0;
var db: DB = .{};

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("conflict contract failed at assertion {d}\n", .{assertions});
        return error.ConflictContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
var query_values: [DB.Result.value_bytes]u8 = undefined;
var result_slot: DB.Result = .{};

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

fn query(source: []const u8) !*DB.Result {
    const result = &result_slot;
    result.* = .{};
    result.bindValueMemory(&query_values);
    db.execute(source, result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return result;
}

fn run(source: []const u8) !void {
    _ = try query(source);
}

fn fails(source: []const u8, wanted: anyerror) !void {
    const result = &result_slot;
    result.* = .{};
    result.bindValueMemory(&query_values);
    if (db.execute(source, result)) |_| {
        std.debug.print("{s}: succeeded, {s} wanted\n", .{ source, @errorName(wanted) });
        try check(false);
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s}, {s} wanted\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

fn expect(source: []const u8, wanted: []const u8) !void {
    const got = try render(try query(source));
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn postgresRules() !void {
    db.setSqliteSemantics(false);
    try run("CREATE TABLE pg (id BIGINT PRIMARY KEY, v TEXT)");
    try fails("INSERT OR REPLACE INTO pg VALUES (1, 'a')", error.Syntax);
    try fails("INSERT OR IGNORE INTO pg VALUES (1, 'a')", error.Syntax);
    try fails("UPDATE OR REPLACE pg SET v = 'b'", error.Syntax);
    try run("INSERT INTO pg VALUES (1, 'a') ON CONFLICT (id) DO UPDATE SET v = excluded.v");
    try run("INSERT INTO pg VALUES (1, 'b') ON CONFLICT (id) DO UPDATE SET v = excluded.v");
    try expect("SELECT id, v FROM pg", "1|b");
    try fails("INSERT INTO pg VALUES (1, 'c')", error.PrimaryKeyViolation);
    db.setSqliteSemantics(true);
}

/// WhatsApp's FFLogger: event_config(id INTEGER PRIMARY KEY AUTOINCREMENT,
/// event_config_hash INTEGER UNIQUE, ...) and its INSERT OR REPLACE as
/// Galaxy's libsqlite3 hands it over, 1000 times with one hash.
fn eventConfig() !void {
    try run("CREATE TABLE sqlite_sequence (name TEXT PRIMARY KEY, seq BIGINT)");
    try run("CREATE TABLE \"event_config\" (\"id\" BIGINT PRIMARY KEY, \"event_config_hash\" BIGINT UNIQUE, \"identities_hash\" BIGINT, \"event_name\" TEXT, \"sampling_rate\" BIGINT, \"collection_constraint_ref\" BIGINT, \"is_deidentified\" BIGINT)");
    var b: [1024]u8 = undefined;
    for (0..1000) |k| {
        const stmt = try std.fmt.bufPrint(&b,
            \\INSERT OR REPLACE INTO "event_config" ("id", "event_config_hash", "identities_hash", "event_name", "sampling_rate", "collection_constraint_ref", "is_deidentified") VALUES (((SELECT COALESCE(MAX("id"),0) FROM "event_config") + 0 + GREATEST(0, (SELECT COALESCE(MAX(seq),0) FROM sqlite_sequence WHERE name = 'event_config') - (SELECT COALESCE(MAX("id"),0) FROM "event_config")) + 1), (-4112666639519109190), (-8868344229614253581), 'e{d}', 20, (-1), 0) RETURNING "id"
        , .{k});
        const r = try query(stmt);
        try check(r.row_count == 1);
        const id = r.row(0)[0].integer;
        const seq = try std.fmt.bufPrint(b[512..], "INSERT INTO sqlite_sequence (name, seq) VALUES ('event_config', {d}) ON CONFLICT (name) DO UPDATE SET seq = GREATEST(sqlite_sequence.seq, excluded.seq)", .{id});
        try run(seq);
    }
    // one row: a new rowid each time (SQLite deletes, then inserts)
    try expect("SELECT count(*), max(id), max(event_name) FROM event_config", "1|1000|e999");
    try expect("SELECT seq FROM sqlite_sequence", "1000");
}

fn replaceRows() !void {
    // a row in the way on each of three keys: all deleted
    try run("CREATE TABLE r3 (id BIGINT PRIMARY KEY, a BIGINT UNIQUE, b BIGINT UNIQUE, c BIGINT)");
    try run("CREATE UNIQUE INDEX r3_c ON r3 (c)");
    try run("INSERT INTO r3 VALUES (1, 1, 1, 1), (2, 2, 2, 2), (3, 3, 3, 3), (4, 4, 4, 4)");
    try run("INSERT OR REPLACE INTO r3 VALUES (5, 1, 2, 3)");
    try expect("SELECT id, a, b, c FROM r3 ORDER BY id", "4|4|4|4;5|1|2|3");
    // the primary key given: the row holding it is replaced
    try run("INSERT OR REPLACE INTO r3 VALUES (4, 9, 9, 9)");
    try expect("SELECT id, a, b, c FROM r3 ORDER BY id", "4|9|9|9;5|1|2|3");
    // the same key twice in one statement: the later row stays
    try run("INSERT OR REPLACE INTO r3 VALUES (6, 7, 7, 7), (7, 7, 8, 8)");
    try expect("SELECT id, a, b, c FROM r3 ORDER BY id", "4|9|9|9;5|1|2|3;7|7|8|8");
    // a composite UNIQUE and RETURNING
    try run("CREATE TABLE rc (id BIGINT PRIMARY KEY, u TEXT, d TEXT, v BIGINT, UNIQUE (u, d))");
    try run("INSERT INTO rc VALUES (1, 'u', 'd1', 1), (2, 'u', 'd2', 2)");
    try expect("INSERT OR REPLACE INTO rc VALUES (3, 'u', 'd1', 30) RETURNING id", "3");
    try expect("SELECT id, d, v FROM rc ORDER BY id", "2|d2|2;3|d1|30");
    // a CHECK still aborts under REPLACE
    try run("CREATE TABLE rk (id BIGINT PRIMARY KEY, v BIGINT CHECK (v > 0))");
    try run("INSERT INTO rk VALUES (1, 1)");
    try fails("INSERT OR REPLACE INTO rk VALUES (1, -1)", error.CheckViolation);
    try expect("SELECT id, v FROM rk", "1|1");
    // INSERT OR REPLACE ... SELECT
    try run("INSERT OR REPLACE INTO rk SELECT id, v + 10 FROM rk");
    try expect("SELECT id, v FROM rk", "1|11");
}

fn ignoreRows() !void {
    try run("CREATE TABLE ig (id BIGINT PRIMARY KEY, k TEXT UNIQUE, n BIGINT NOT NULL, c BIGINT CHECK (c < 10))");
    try run("INSERT INTO ig VALUES (1, 'a', 1, 1)");
    try run("INSERT OR IGNORE INTO ig VALUES (1, 'x', 1, 1), (2, 'a', 1, 1), (3, 'c', NULL, 1), (4, 'd', 1, 99), (5, 'e', 5, 5)");
    try expect("SELECT id, k FROM ig ORDER BY id", "1|a;5|e");
    try expect("INSERT OR IGNORE INTO ig VALUES (5, 'z', 1, 1) RETURNING id", "");
    // an upsert's own target first, IGNORE for the rest
    try run("INSERT OR IGNORE INTO ig VALUES (6, 'a', 2, 2) ON CONFLICT (id) DO UPDATE SET n = 7");
    try expect("SELECT count(*) FROM ig", "2");
    try run("INSERT OR IGNORE INTO ig VALUES (5, 'q', 2, 2) ON CONFLICT (id) DO UPDATE SET n = 7");
    try expect("SELECT id, k, n FROM ig ORDER BY id", "1|a|1;5|e|7");
}

fn abortRows() !void {
    try run("CREATE TABLE ab (id BIGINT PRIMARY KEY, v TEXT)");
    try run("INSERT INTO ab VALUES (1, 'a')");
    // ABORT (the default), FAIL and ROLLBACK fail the statement here; the
    // embedder ends the transaction for ROLLBACK and keeps FAIL's rows
    try fails("INSERT OR ABORT INTO ab VALUES (2, 'b'), (1, 'x')", error.PrimaryKeyViolation);
    try fails("INSERT OR ROLLBACK INTO ab VALUES (1, 'x')", error.PrimaryKeyViolation);
    try run("INSERT INTO ab VALUES (5, 'e')");
    try fails("UPDATE OR ABORT ab SET id = 1 WHERE id = 5", error.PrimaryKeyViolation);
    try run("DELETE FROM ab WHERE id = 5");
    try expect("SELECT id, v FROM ab ORDER BY id", "1|a");
    try fails("INSERT OR WHATEVER INTO ab VALUES (3, 'c')", error.Syntax);
    // FAIL: the statement stops at the failing row, the rows before it stay
    try run("INSERT OR FAIL INTO ab VALUES (2, 'b'), (1, 'x'), (3, 'c')");
    try check((db.takeOrFail() orelse error.Unexpected) == error.PrimaryKeyViolation);
    try check(db.takeOrFail() == null);
    try expect("SELECT id, v FROM ab ORDER BY id", "1|a;2|b");
    try run("INSERT INTO ab VALUES (12, 'q')");
    try check(db.takeOrFail() == null);
    try run("UPDATE OR FAIL ab SET id = id + 10");
    try check((db.takeOrFail() orelse error.Unexpected) == error.PrimaryKeyViolation);
    try expect("SELECT id, v FROM ab ORDER BY id", "2|b;11|a;12|q");
    try run("UPDATE OR FAIL ab SET v = 'w' WHERE id = 2");
    try check(db.takeOrFail() == null);
    try expect("SELECT v FROM ab WHERE id = 2", "w");
}

fn updateRows() !void {
    try run("CREATE TABLE up (id BIGINT PRIMARY KEY, k TEXT UNIQUE, n BIGINT NOT NULL)");
    try run("INSERT INTO up VALUES (1, 'a', 1), (2, 'b', 2), (3, 'c', 3)");
    try run("UPDATE OR IGNORE up SET k = 'a'");
    try expect("SELECT id, k FROM up ORDER BY id", "1|a;2|b;3|c");
    try run("UPDATE OR IGNORE up SET n = NULL WHERE id = 2");
    try expect("SELECT n FROM up WHERE id = 2", "2");
    try run("UPDATE OR REPLACE up SET k = 'a' WHERE id = 2");
    try expect("SELECT id, k FROM up ORDER BY id", "2|a;3|c");
    try run("UPDATE OR REPLACE up SET id = 3 WHERE id = 2");
    try expect("SELECT id, k FROM up ORDER BY id", "3|a");
}

pub fn main() !void {
    try postgresRules();
    db.setSqliteSemantics(true);
    try eventConfig();
    try replaceRows();
    try ignoreRows();
    try abortRows();
    try updateRows();
    std.debug.print("conflict contract: {d} assertions\n", .{assertions});
}
