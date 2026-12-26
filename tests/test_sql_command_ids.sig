//! cmin / cmax and xmin as PostgreSQL 18.7 numbers them (round 22, rowver
//! lane; combocid.out, transactions.out): command ids count the writing
//! statements of a transaction from 0, a row the transaction itself created
//! and deleted shows a combo command id, and the rows of a subtransaction
//! have an xmin of their own.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 6, .columns = 16, .rows_per_table = 32, .name_bytes = 32, .text_bytes = 64, .nulls_first_ascending = false,
    .integer_bits = 32, .transactions = 4, .sequences = 1, .expr_nodes = 512, .routines = 4, .routine_args = 3, .routine_bytes = 512 });

var assertions: usize = 0;
var failures: usize = 0;
var db: DB = .{};
var result: DB.Result = .{};
var open: ?u16 = null;
var text: [4096]u8 = undefined;

fn check(ok: bool) void {
    assertions += 1;
    if (!ok) failures += 1;
}

fn run(source: []const u8) !void {
    (if (open) |slot| db.statement(slot, source, &result, .{}) else db.execute(source, &result)) catch |err| {
        std.debug.print("{s}: {s}: {s}\n", .{ source, @errorName(err), db.messages.text(.message) });
        return err;
    };
}

fn expect(source: []const u8, wanted: []const u8) !void {
    try run(source);
    db.installOutputHooks();
    var at: usize = 0;
    var buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| for (0..result.column_count) |column| {
        if (column != 0 or row != 0) {
            text[at] = if (column == 0) ';' else '|';
            at += 1;
        }
        const cell = &result.row(row)[column];
        const shown = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, db.routineSession(), &buffer);
        @memcpy(text[at..][0..shown.len], shown);
        at += shown.len;
    };
    const same = std.mem.eql(u8, text[0..at], wanted);
    if (!same) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, text[0..at], wanted });
    check(same);
}

fn begin() !void {
    open = try db.begin();
}

fn commit() void {
    db.publishCommit(open.?);
    open = null;
}

fn abort() void {
    db.abort(open.?);
    open = null;
}

const rows = "SELECT ctid, cmin, * FROM t";

/// combocid.sql, statement for statement.
fn combos() !void {
    try run("CREATE TABLE t (foobar int)");
    try begin();
    for (0..10) |_| try run("INSERT INTO t SELECT 1 LIMIT 0");
    try run("INSERT INTO t VALUES (1)");
    try run("INSERT INTO t VALUES (2)");
    try expect(rows, "(0,1)|10|1;(0,2)|11|2");
    try db.savepoint(open.?, "s1");
    try run("UPDATE t SET foobar = foobar + 10");
    try expect(rows, "(0,3)|12|11;(0,4)|12|12");
    _ = try db.rollbackTo(open.?, "s1");
    try expect(rows, "(0,1)|0|1;(0,2)|1|2");
    commit();
    try expect(rows, "(0,1)|0|1;(0,2)|1|2");
    try begin();
    try run("INSERT INTO t VALUES (333)");
    try run("DECLARE c CURSOR FOR SELECT ctid, cmin, * FROM t");
    try run("DELETE FROM t");
    try expect("FETCH ALL FROM c", "(0,1)|1|1;(0,2)|1|2;(0,5)|0|333");
    abort();
    try expect(rows, "(0,1)|1|1;(0,2)|1|2");
    try begin();
    for (0..10) |_| try run("INSERT INTO t SELECT 1 LIMIT 0");
    try run("INSERT INTO t VALUES (444)");
    try expect(rows, "(0,1)|1|1;(0,2)|1|2;(0,6)|10|444");
    try db.savepoint(open.?, "s1");
    try expect("SELECT ctid, cmin, * FROM t FOR UPDATE", "(0,1)|1|1;(0,2)|1|2;(0,6)|10|444");
    try expect(rows, "(0,1)|1|1;(0,2)|1|2;(0,6)|10|444");
    try run("UPDATE t SET foobar = foobar + 10");
    try expect(rows, "(0,7)|12|11;(0,8)|12|12;(0,9)|12|454");
    _ = try db.rollbackTo(open.?, "s1");
    try expect(rows, "(0,1)|12|1;(0,2)|12|2;(0,6)|0|444");
    commit();
    try expect(rows, "(0,1)|12|1;(0,2)|12|2;(0,6)|0|444");
}

/// Numbers go on after a rollback; one pair of commands has one number.
fn pairs() !void {
    try run("CREATE TABLE p (a int)");
    try begin();
    try run("INSERT INTO p VALUES (1), (2)");
    try run("INSERT INTO p VALUES (3)");
    for ([_][]const u8{ "0|1;0|2;1|3", "2|1;2|2;3|3" }) |wanted| {
        try db.savepoint(open.?, "s");
        try run("DELETE FROM p");
        try expect("SELECT cmin, a FROM p", "");
        _ = try db.rollbackTo(open.?, "s");
        try expect("SELECT cmin, a FROM p", wanted);
    }
    commit();
}

/// Reading statements share a command id with the write after them.
fn quiet() !void {
    try run("CREATE TABLE q (a int)");
    try run("INSERT INTO q VALUES (1), (2)");
    try begin();
    try expect("SELECT count(*) FROM q", "2");
    try run("INSERT INTO q VALUES (3)");
    try expect("SELECT cmin, a FROM q ORDER BY a", "0|1;0|2;0|3");
    // A cursor opened before a write under the same id does not see it.
    try run("DECLARE c CURSOR FOR SELECT a FROM q");
    try run("INSERT INTO q VALUES (4)");
    try run("UPDATE q SET a = a + 10 WHERE a = 1");
    try expect("FETCH ALL FROM c", "1;2;3");
    try expect("SELECT a FROM q ORDER BY a", "2;3;4;11");
    try expect("SELECT a FROM q ORDER BY a", "2;3;4;11");
    // An own update after a read sees and changes the newest rows.
    try run("UPDATE q SET a = a + 1");
    try expect("SELECT a FROM q ORDER BY a", "3;4;5;12");
    commit();
    try expect("SELECT a FROM q ORDER BY a", "3;4;5;12");
}

/// transactions.sql: rows of a subtransaction have another xmin.
fn subtransactions() !void {
    try run("CREATE TABLE savepoints (a int)");
    try begin();
    try run("INSERT INTO savepoints VALUES (6)");
    try db.savepoint(open.?, "one");
    try run("INSERT INTO savepoints VALUES (7)");
    _ = try db.release(open.?, "one");
    try run("INSERT INTO savepoints VALUES (8)");
    commit();
    try expect("SELECT a.xmin = b.xmin FROM savepoints a, savepoints b WHERE a.a=6 AND b.a=8", "t");
    try expect("SELECT a.xmin = b.xmin FROM savepoints a, savepoints b WHERE a.a=6 AND b.a=7", "f");
    try begin();
    try run("INSERT INTO savepoints VALUES (9)");
    try db.savepoint(open.?, "one");
    try run("INSERT INTO savepoints VALUES (10)");
    _ = try db.rollbackTo(open.?, "one");
    try run("INSERT INTO savepoints VALUES (11)");
    try run("DELETE FROM savepoints WHERE a = 6");
    // Nothing is visible to others before the commit.
    const inside = open.?;
    open = null;
    try expect("SELECT a FROM savepoints ORDER BY a", "6;7;8");
    open = inside;
    commit();
    try expect("SELECT a FROM savepoints ORDER BY a", "7;8;9;11");
    try expect("SELECT a.xmin = b.xmin FROM savepoints a, savepoints b WHERE a.a=9 AND b.a=11", "f");
    // The next transaction's rows have none of those.
    try run("INSERT INTO savepoints VALUES (12)");
    try expect("SELECT count(DISTINCT xmin) FROM savepoints", "5");
}

pub fn main() !void {
    try combos();
    try pairs();
    try quiet();
    try subtransactions();
    std.debug.print("command ids: {d} assertions, {d} failed\n", .{ assertions, failures });
    if (failures != 0) return error.CommandIdsContractFailed;
}
