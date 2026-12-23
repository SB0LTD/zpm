//! WITH contracts: PostgreSQL's rules by default (RECURSIVE required,
//! ORDER BY in a recursive body refused, numbers and strings never mixed)
//! and SQLite's where Database.setSqliteSemantics turns them on
//! (lang_with.html): a WITH entry naming itself is recursive without
//! RECURSIVE, at any depth (a WITH inside a WITH entry, inside an EXISTS
//! of a DELETE); UNION / UNION ALL; LIMIT / OFFSET stopping the recursion;
//! ORDER BY on the recursive body as the queue's order (depth- and
//! breadth-first walks of a tree); later entries reading earlier ones,
//! column lists, [NOT] MATERIALIZED; a recursion that never ends stopping
//! at the workspace (54000), never cut silently; and SQLite's string /
//! number affinity in comparisons, IN, set operations and stores. The
//! assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 16, .columns = 8, .rows_per_table = 64, .name_bytes = 32, .text_bytes = 512, .nulls_first_ascending = false, .integer_bits = 64, .transactions = 4, .sequences = 4, .expr_nodes = 512, .routines = 4, .triggers = 4, .routine_depth = 8, .nested_statements = 4, .work_rows = 256 });

var assertions: usize = 0;
var db: DB = .{};

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("cte contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.CteContractFailed;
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

fn expect(source: []const u8, wanted: []const u8) !void {
    const got = try render(try query(source));
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn fails(source: []const u8, wanted: anyerror) !void {
    const result = &result_slot;
    result.* = .{};
    result.bindValueMemory(&query_values);
    if (db.execute(source, result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

const tree =
    \\WITH RECURSIVE under_alice (name, level) AS (SELECT name, 0 FROM org WHERE boss IS NULL UNION ALL
    \\SELECT org.name, under_alice.level + 1 FROM org JOIN under_alice ON org.boss = under_alice.name
;

fn setup() !void {
    try run("CREATE TABLE org (id INT PRIMARY KEY, name TEXT, boss TEXT)");
    try run("INSERT INTO org VALUES (1, 'Alice', NULL), (2, 'Bob', 'Alice'), (3, 'Cindy', 'Alice'), (4, 'Dave', 'Bob'), (5, 'Emma', 'Bob'), (6, 'Fred', 'Cindy'), (7, 'Gail', 'Cindy')");
    try run("CREATE TABLE n (id INT PRIMARY KEY, v BIGINT, s TEXT)");
    try run("INSERT INTO n VALUES (1, 2, '2'), (2, 3, '3.0'), (3, 5, '5'), (4, 7, '07')");
}

/// Both rule sets: what PostgreSQL and SQLite agree on.
fn common() !void {
    try expect("WITH RECURSIVE c (x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5) SELECT x FROM c", "1;2;3;4;5");
    try expect("WITH RECURSIVE c (x) AS (SELECT 1 UNION SELECT x % 3 + 1 FROM c) SELECT x FROM c ORDER BY x", "1;2;3");
    // Later entries read earlier ones; a WITH inside an entry; columns.
    try expect("WITH a (x) AS (SELECT 2), b (y) AS (SELECT x * 10 FROM a), c AS (SELECT y + 1 AS z FROM b) SELECT x, y, z FROM a, b, c", "2|20|21");
    try expect("WITH t (v) AS (WITH RECURSIVE idx (i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM idx WHERE i < 2), vals (v) AS (SELECT i * 10 FROM idx) SELECT v FROM vals) SELECT v FROM t", "0;10;20");
    try expect("SELECT (WITH w (k) AS (SELECT 4) SELECT k FROM w) + 1", "5");
    try expect("WITH m AS MATERIALIZED (SELECT 1 AS one), nm AS NOT MATERIALIZED (SELECT 2 AS two) SELECT one, two FROM m, nm", "1|2");
    try expect(tree ++ ") SELECT name FROM under_alice ORDER BY level, name", "Alice;Bob;Cindy;Dave;Emma;Fred;Gail");
    // A recursion that never ends is a capacity error, never a cut.
    try fails("WITH RECURSIVE c (x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT count(*) FROM c", error.WorkspaceCapacity);
}

fn postgres() !void {
    db.setSqliteSemantics(false);
    try common();
    // PostgreSQL: no RECURSIVE, no self-reference (the name is a relation).
    try fails("WITH c (x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 3) SELECT x FROM c", error.TableNotFound);
    try fails("WITH RECURSIVE c (x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3 ORDER BY 1) SELECT x FROM c", error.UnsupportedStatement);
    // LIMIT / OFFSET on a recursive body: PostgreSQL's 0A000.
    try fails("WITH RECURSIVE c (x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 4) SELECT x FROM c", error.UnsupportedStatement);
    // ... and an entry named like a table reads the table.
    try expect("WITH n AS (SELECT count(*) AS k FROM n) SELECT k FROM n", "4");
    try fails("SELECT count(*) FROM n WHERE v = s", error.UndefinedFunction);
    try fails("SELECT 1 UNION ALL SELECT 'a'::text", error.TypeMismatch);
}

fn sqlite() !void {
    db.setSqliteSemantics(true);
    try common();
    // LIMIT / OFFSET stop the recursion (SQLite's meaning).
    try expect("WITH RECURSIVE c (x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 4) SELECT x FROM c", "1;2;3;4");
    try expect("WITH RECURSIVE c (x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 2 OFFSET 3) SELECT x FROM c", "4;5");
    // Recursive without RECURSIVE, at any depth.
    try expect("WITH c (x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c LIMIT 3) SELECT x FROM c", "1;2;3");
    try expect("WITH c (x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 4) SELECT sum(x) FROM c", "10");
    try expect("WITH t (v) AS (WITH idx (i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM idx LIMIT 3), vals (v) AS (SELECT i * 10 FROM idx) SELECT v FROM vals) SELECT v FROM t", "0;10;20");
    try expect("SELECT id FROM n WHERE v IN (WITH idx (i) AS (SELECT 2 UNION ALL SELECT i + 1 FROM idx LIMIT 2) SELECT i FROM idx) ORDER BY id", "1;2");
    try expect("WITH c (x) AS (SELECT 1 UNION SELECT x % 3 + 1 FROM c) SELECT x FROM c ORDER BY x", "1;2;3");
    try run("CREATE TABLE gone (id INT PRIMARY KEY)");
    try run("INSERT INTO gone VALUES (1), (2), (3), (4)");
    try run("DELETE FROM gone WHERE EXISTS (WITH idx (i) AS (SELECT 2 UNION ALL SELECT i + 1 FROM idx LIMIT 2) SELECT 1 FROM idx WHERE idx.i = gone.id)");
    try expect("SELECT id FROM gone ORDER BY id", "1;4");
    // An entry that is not recursive keeps its plain meaning.
    try expect("WITH a (x) AS (SELECT 1 UNION ALL SELECT 2), b (y) AS (SELECT x FROM a UNION SELECT 3) SELECT y FROM b ORDER BY y", "1;2;3");
    // Naming itself outside `a UNION b` is SQLite's circular reference.
    try fails("WITH n AS (SELECT count(*) AS k FROM n) SELECT k FROM n", error.InvalidRecursion);
    // ORDER BY on the recursive body: the queue's order. DESC on the
    // level walks depth-first, ASC breadth-first (lang_with.html 3.4).
    try expect(tree ++ " ORDER BY 2 DESC) SELECT name FROM under_alice", "Alice;Bob;Dave;Emma;Cindy;Fred;Gail");
    try expect(tree ++ " ORDER BY 2) SELECT name || ':' || level FROM under_alice", "Alice:0;Bob:1;Cindy:1;Dave:2;Emma:2;Fred:2;Gail:2");
    try expect(tree ++ " ORDER BY level DESC LIMIT 3) SELECT name FROM under_alice", "Alice;Bob;Dave");
    try expect(tree ++ " ORDER BY level DESC LIMIT 2 OFFSET 2) SELECT name FROM under_alice", "Dave;Emma");
    try expect("WITH c (x) AS (SELECT 5 UNION ALL SELECT 2 UNION ALL SELECT x - 1 FROM c WHERE x > 3 ORDER BY 1) SELECT x FROM c", "2;5;4;3");
    try expect("WITH c (x) AS (SELECT 1 UNION SELECT x % 4 + 1 FROM c ORDER BY 1 DESC) SELECT x FROM c", "1;2;3;4");
    try fails("WITH c (x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c ORDER BY 1) SELECT count(*) FROM c", error.WorkspaceCapacity);
    // Affinity: a string meeting a number is read as one.
    try expect("SELECT id FROM n WHERE v = s ORDER BY id", "1;2;3;4");
    try expect("SELECT id FROM n WHERE v IN (SELECT '5'::text UNION ALL SELECT '7'::text) ORDER BY id", "3;4");
    try expect("SELECT id FROM n WHERE '3'::text = v", "2");
    // A text column beside a bare number reads the number as text ('07' is not 7).
    try expect("SELECT id FROM n WHERE s = 5 OR s = 7 OR s IN (SELECT 2) ORDER BY id", "1;3");
    try expect("SELECT 1 UNION ALL SELECT 'a'::text", "1;a");
    try run("INSERT INTO n (id, v, s) SELECT 9, '11'::text, 12");
    try expect("SELECT v + 1, s FROM n WHERE id = 9", "12|12");
}

pub fn main() !void {
    try setup();
    try postgres();
    try sqlite();
    std.debug.print("cte: {d} assertions\n", .{assertions});
}
