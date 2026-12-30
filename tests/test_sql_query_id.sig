//! Query identifiers (0.5.2, pgdetail lane): query_id.sig through EXPLAIN
//! (VERBOSE) and pg_stat_activity. Statements PostgreSQL 18 gives one
//! identifier have one here (other constants, other spelling, `*` for the
//! columns it stands for, constant lists of any length), statements that
//! differ in a column, relation, operator, clause or order have different
//! ones; nothing is computed or printed while compute_query_id asks for
//! nothing. The numbers themselves are RamSQL's own.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 12, .columns = 8, .rows_per_table = 32, .name_bytes = 63, .text_bytes = 1024, .nulls_first_ascending = false,
    .integer_bits = 32, .transactions = 4, .schemas = 8, .relations = 6, .expr_nodes = 1024, .catalog_objects = 64, .result_rows = 64, .work_rows = 1024 });

var assertions: usize = 0;
var failures: usize = 0;
var db: DB = .{};
var result: DB.Result = .{};

fn check(ok: bool) void {
    assertions += 1;
    if (!ok) failures += 1;
}

fn exec(source: []const u8) !void {
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

/// EXPLAIN (VERBOSE)'s identifier of `source`; null when it prints none.
fn identifier(source: []const u8) !?i64 {
    var statement: [1024]u8 = undefined;
    try exec(try std.fmt.bufPrint(&statement, "EXPLAIN (VERBOSE, COSTS OFF) {s}", .{source}));
    const label = "Query Identifier: ";
    var found: ?i64 = null;
    for (0..result.row_count) |row| {
        const line = result.row(row)[0].text.slice();
        if (!std.mem.startsWith(u8, line, label)) continue;
        // Printed once, after the plan.
        check(found == null and row == result.row_count - 1);
        found = try std.fmt.parseInt(i64, line[label.len..], 10);
        check(found.? != 0);
    }
    return found;
}

fn agree(left: []const u8, right: []const u8) !void {
    const a = try identifier(left);
    const b = try identifier(right);
    const ok = a != null and b != null and a.? == b.?;
    if (!ok) std.debug.print("should agree: {s}\n              {s}\n", .{ left, right });
    check(ok);
}

fn differ(left: []const u8, right: []const u8) !void {
    const a = try identifier(left);
    const b = try identifier(right);
    const ok = a != null and b != null and a.? != b.?;
    if (!ok) std.debug.print("should differ: {s}\n               {s}\n", .{ left, right });
    check(ok);
}

fn sameQueries() !void {
    try agree("SELECT a FROM t WHERE b = 1", "SELECT a FROM t WHERE b = 20000");
    try agree("SELECT a FROM t WHERE b = 1", "select   A /* note */ from T where B=7 -- end");
    try agree("SELECT a FROM t WHERE b = 1", "SELECT t.a FROM t WHERE (t.b) = 1");
    try agree("SELECT a FROM t WHERE b = 1", "SELECT a AS other FROM public.t WHERE b = 1");
    try agree("SELECT a FROM t WHERE b = 1", "SELECT \"a\" FROM \"t\" WHERE b = 1;");
    try agree("SELECT a FROM t WHERE b = 1", "SELECT a FROM t WHERE b = -1");
    try agree("SELECT * FROM t", "SELECT a, b, c FROM t");
    try agree("SELECT * FROM t, u", "SELECT t.a, t.b, t.c, u.a, u.d FROM t, u");
    try agree("SELECT a FROM t WHERE c = 'x'", "SELECT a FROM t WHERE c = $q$some other text$q$");
    try agree("SELECT a FROM t WHERE b IN (1, 2)", "SELECT a FROM t WHERE b IN (1, 2, 3, 4, 5)");
    try agree("SELECT a FROM t WHERE b = ANY (ARRAY[1, 2])", "SELECT a FROM t WHERE b = ANY (ARRAY[1, 2, 3])");
    try agree("SELECT a FROM t ORDER BY a LIMIT 1", "SELECT a FROM t ORDER BY 1 LIMIT 9");
    try agree("SELECT a AS z FROM t ORDER BY z", "SELECT a FROM t ORDER BY a ASC NULLS LAST");
    try agree("INSERT INTO t VALUES (1, 2, 'x')", "INSERT INTO t VALUES (3, 4, 'y')");
    try agree("UPDATE t SET b = 1 WHERE a = 2", "UPDATE t SET b = 5 WHERE t.a = 9");
    try agree("DELETE FROM t WHERE a = 1", "DELETE FROM t WHERE a = 2");
    try agree("WITH w AS (SELECT a FROM t WHERE b = 1) SELECT * FROM w", "WITH w AS (SELECT a FROM t WHERE b = 2) SELECT * FROM w");
}

fn otherQueries() !void {
    try differ("SELECT a FROM t WHERE b = 1", "SELECT b FROM t WHERE b = 1");
    try differ("SELECT a FROM t WHERE b = 1", "SELECT a FROM t WHERE a = 1");
    try differ("SELECT a FROM t WHERE b = 1", "SELECT a FROM t WHERE b > 1");
    try differ("SELECT a FROM t WHERE b = 1", "SELECT a FROM t WHERE b <> 1");
    try differ("SELECT a FROM t WHERE b = 1", "SELECT a FROM t");
    try differ("SELECT a FROM t", "SELECT a FROM u");
    try differ("SELECT a, b FROM t", "SELECT b, a FROM t");
    try differ("SELECT a FROM t", "SELECT DISTINCT a FROM t");
    try differ("SELECT a FROM t ORDER BY a", "SELECT a FROM t ORDER BY a DESC");
    try differ("SELECT a FROM t ORDER BY a", "SELECT a FROM t ORDER BY a LIMIT 1");
    try differ("SELECT a FROM t WHERE b IN (1, 2)", "SELECT a FROM t WHERE b IN (1, a)");
    try differ("SELECT a FROM t WHERE b IN (1, 2)", "SELECT a FROM t WHERE b NOT IN (1, 2)");
    try differ("SELECT count(b) FROM t", "SELECT count(DISTINCT b) FROM t");
    try differ("SELECT sum(b) FROM t", "SELECT max(b) FROM t");
    try differ("SELECT abs(b) FROM t", "SELECT sign(b) FROM t");
    try differ("SELECT t.a FROM t JOIN u ON t.a = u.a", "SELECT t.a FROM t LEFT JOIN u ON t.a = u.a");
    try differ("SELECT t.a FROM t, u", "SELECT u.a FROM t, u");
    try differ("SELECT a FROM t UNION SELECT a FROM u", "SELECT a FROM t UNION ALL SELECT a FROM u");
    try differ("SELECT a FROM t WHERE EXISTS (SELECT 1 FROM u WHERE u.a = t.a)", "SELECT a FROM t WHERE EXISTS (SELECT 1 FROM u WHERE u.a = t.b)");
    try differ("SELECT b::text FROM t", "SELECT b::bigint FROM t");
    try differ("UPDATE t SET b = 1 WHERE a = 2", "UPDATE t SET a = 1 WHERE a = 2");
    try differ("INSERT INTO t (a) VALUES (1)", "INSERT INTO t (b) VALUES (1)");
    try differ("DELETE FROM t WHERE a = 1", "DELETE FROM u WHERE a = 1");
}

/// Off, auto (no module asks) and regress print nothing, nor does EXPLAIN
/// without VERBOSE.
fn silence() !void {
    for ([_][]const u8{ "SET compute_query_id = off", "SET compute_query_id = auto", "SET compute_query_id = regress", "RESET compute_query_id" }) |setting| {
        try exec(setting);
        check((try identifier("SELECT a FROM t")) == null);
    }
    try exec("SET compute_query_id = on");
    try exec("EXPLAIN (COSTS OFF) SELECT a FROM t");
    for (0..result.row_count) |row| check(!std.mem.startsWith(u8, result.row(row)[0].text.slice(), "Query Identifier"));
}

/// FORMAT JSON: a key beside "Plan", for one node and for a tree.
fn json() !void {
    for ([_][]const u8{ "SELECT a FROM t", "SELECT t.a FROM t JOIN u ON t.a = u.a ORDER BY 1" }) |source| {
        const wanted = (try identifier(source)).?;
        var statement: [512]u8 = undefined;
        try exec(try std.fmt.bufPrint(&statement, "EXPLAIN (VERBOSE, COSTS OFF, FORMAT JSON) {s}", .{source}));
        const document = result.row(0)[0].text.slice();
        var key: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&key, "\"Query Identifier\":{d}}}]", .{wanted});
        const ok = std.mem.endsWith(u8, document, text);
        if (!ok) std.debug.print("{s}\n  lacks {s}\n", .{ document, text });
        check(ok);
    }
}

/// EXPLAIN EXECUTE prints the prepared query's identifier.
fn prepared() !void {
    try exec("PREPARE p (integer) AS SELECT a FROM t WHERE b = $1");
    const first = try identifier("EXECUTE p (1)");
    const second = try identifier("EXECUTE p (2)");
    check(first != null and second != null and first.? == second.?);
    try exec("DEALLOCATE p");
}

fn activity() !void {
    try exec("SET compute_query_id = on");
    const own = "SELECT query_id FROM pg_stat_activity WHERE pid = pg_backend_pid() AND 1 = 1";
    try exec(own);
    check(result.row_count == 1 and result.row(0)[0] == .integer);
    const value = result.row(0)[0].integer;
    try exec("select QUERY_ID from pg_stat_activity where pid = pg_backend_pid() and 22 = 22");
    check(result.row_count == 1 and result.row(0)[0] == .integer and result.row(0)[0].integer == value);
    check((try identifier(own)).? == value);
    try exec("SET compute_query_id = regress");
    try exec(own);
    check(result.row_count == 1 and result.row(0)[0] == .integer and result.row(0)[0].integer == value);
    try exec("SET track_activities = off");
    try exec(own);
    check(result.row_count == 1 and result.row(0)[0] == .null_value);
    try exec("RESET track_activities");
    try exec("SET compute_query_id = auto");
    try exec(own);
    check(result.row_count == 1 and result.row(0)[0] == .null_value);
    try exec("SET compute_query_id = on");
}

/// Other sessions of a server, as its registry reports them.
const Server = struct {
    const long = "SELECT a FROM t WHERE c = '" ++ @as([996]u8, @splat('x')) ++ "'";

    fn sessions(_: *anyopaque, visit: DB.ActivityVisit) sql.Error!void {
        const all = [_]DB.ActivitySession{
            .{ .pid = 71, .database_oid = 5, .database = "postgres", .role = 10, .query = "SELECT a FROM t WHERE b = 3", .query_id = true },
            .{ .pid = 72, .database_oid = 5, .database = "postgres", .role = 10, .query = "SELECT a FROM t WHERE b = 3" },
            // Clipped: the rest of the statement is not known.
            .{ .pid = 73, .database_oid = 5, .database = "postgres", .role = 10, .query = long, .query_id = true },
            .{ .pid = 74, .database_oid = 99, .database = "other", .role = 10, .query = "SELECT a FROM t WHERE b = 3", .query_id = true },
            .{ .pid = 75, .database_oid = 5, .database = "postgres", .role = 10, .query = "VACUUM t", .query_id = true },
        };
        for (&all) |*session| try visit.each(visit.context, session);
    }

    fn signal(_: *anyopaque, _: i32, _: DB.ActivitySignal) bool {
        return false;
    }
};

fn otherSessions() !void {
    const wanted = (try identifier("SELECT a FROM t WHERE b = 1")).?;
    var server: Server = .{};
    db.activity_registry = .{ .ptr = &server, .sessions = &Server.sessions, .signal = &Server.signal };
    defer db.activity_registry = null;
    try exec("SELECT pid, query_id FROM pg_stat_activity ORDER BY pid");
    check(result.row_count == 5);
    if (result.row_count != 5) return;
    check(result.row(0)[1] == .integer and result.row(0)[1].integer == wanted);
    check(result.row(1)[1] == .null_value);
    check(result.row(2)[1] == .null_value);
    check(result.row(3)[1] == .null_value);
    check(result.row(4)[1] == .integer and result.row(4)[1].integer != wanted);
}

pub fn main() !void {
    try exec("CREATE TABLE t (a integer, b integer, c text)");
    try exec("CREATE TABLE u (a integer, d integer)");
    try exec("SET compute_query_id = on");
    try sameQueries();
    try otherQueries();
    try json();
    try prepared();
    try activity();
    try otherSessions();
    try silence();
    std.debug.print("query-id: {d} assertions, {d} failed\n", .{ assertions, failures });
    if (failures != 0) return error.QueryIdContractFailed;
}
