//! Radix joins over committed projections (docs/SQL_RADIX_JOINS.md).
//!
//! Every case runs in an eligible form, which the radix join answers, and
//! in an oracle form that it declines but the general executor still joins
//! by hash: a conjunct `(x.id <> -1 OR x.id = -1)` over a primary key is
//! always true and cannot fail, but is no pushed-down filter. The contract
//! proves, cell for cell and row for row (order included):
//! - inner and LEFT joins, EXISTS / NOT EXISTS, IN / NOT IN;
//! - NULL keys, heavily duplicated keys, multi-column keys, mixed integral
//!   and text keys, text-only keys, self joins;
//! - filters in ON and WHERE, IN lists, statement parameters;
//! - every aggregate the fold keeps, HAVING, ORDER BY, LIMIT, NULL groups,
//!   empty inputs and aggregates without GROUP BY;
//! - the streaming (one table) and the partitioned forms both run;
//! - MVCC: an older REPEATABLE READ snapshot and a transaction's own writes
//!   are declined and still answered exactly; committed changes and holes
//!   in the directory are followed;
//! - a group table beyond its capacity falls back to the general executor
//!   with the same answer.
const std = @import("std");
const sql = @import("sql");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .tables = 6, .columns = 8, .rows_per_table = 2, .text_bytes = 24, .name_bytes = 32,
    .integer_bits = 32, .work_rows = 32768, .result_rows = 8192, .tx_writes = 16384,
    .compact_integral_scans = true, .block_presence_filters = true, .factorized_aggregates = true,
    .typed_grouped_aggregates = true, .relations = 8, .expr_nodes = 4096, .transactions = 4,
};
const Db = sql.Database(config);
const a_rows: usize = 60_000;
const b_rows: usize = 40_000;
const work_rows: usize = 32_768;

var db: Db = .{};
var result: Db.Result = .{};
var result_memory: [8 << 20]u8 align(64) = undefined;
var workspace: [96 << 20]u8 align(64) = undefined;
var storage: [192 << 20]u8 align(64) = undefined;
var assertions: usize = 0;
var expected: [8192][8]Db.Cell = undefined;
var expected_rows: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("radix join assertion {d}\n", .{assertions});
        return error.RadixJoinContract;
    }
}

const Stats = struct { joins: usize, semi: usize, partitions: usize, membership: usize = 0 };

fn statsOf(target: *Db) Stats {
    const s = target.workspace.query.stream_stats;
    return .{ .joins = s.radix_joins, .semi = s.radix_semi_joins, .partitions = s.radix_partitions, .membership = s.membership_projection_rows };
}

fn execOn(target: *Db, slot: ?u16, source: []const u8) !Stats {
    target.workspace.query.read_stats = .{};
    target.workspace.query.stream_stats = .{};
    const outcome = if (slot) |s| target.statement(s, source, &result, .{}) else target.execute(source, &result);
    outcome catch |err| {
        std.debug.print("radix join execution {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
    return statsOf(target);
}

fn exec(source: []const u8) !void {
    _ = try execOn(&db, null, source);
}

fn keep(width: usize) !void {
    expected_rows = result.row_count;
    try check(expected_rows <= expected.len);
    for (expected[0..expected_rows], 0..expected_rows) |*want, row_index| @memcpy(want[0..width], result.row(row_index)[0..width]);
}

fn same(label: []const u8, width: usize) !void {
    if (result.row_count != expected_rows) std.debug.print("radix join {s}: {d} rows, expected {d}\n", .{ label, result.row_count, expected_rows });
    try check(result.row_count == expected_rows);
    for (expected[0..expected_rows], 0..expected_rows, 0..) |*want, row_index, at| {
        for (want[0..width], result.row(row_index)[0..width], 0..) |*x, *y, column| {
            if (Db.compareCells(x, y) != 0) std.debug.print("radix join {s}: row {d} column {d} differs\n", .{ label, at, column });
            try check(Db.compareCells(x, y) == 0);
        }
    }
}

const Path = enum { join, semi, any };

const Case = struct {
    width: usize,
    /// `{0}` is replaced with the oracle conjunct (or TRUE-free nothing).
    sql: []const u8,
    path: Path,
    /// The oracle conjunct's FROM item alias.
    alias: []const u8 = "x",
};

const cases = [_]Case{
    // Inner joins: one integral key, every aggregate, a group per side.
    .{ .width = 7, .path = .join, .sql = "SELECT y.h, COUNT(*), SUM(x.v), MIN(x.v), MAX(y.w), AVG(y.w), SUM(x.g) FROM a x JOIN b y ON y.k = x.k WHERE x.g < 30{s} GROUP BY y.h ORDER BY y.h" },
    // No ORDER BY: groups leave in key order, as the grouping operators leave them.
    .{ .width = 3, .path = .join, .sql = "SELECT x.g, COUNT(*), SUM(y.w) FROM a x JOIN b y ON y.k = x.k WHERE y.h <= 6{s} GROUP BY x.g" },
    // Two grouping keys from both sides, a filter in ON and an IN list.
    .{ .width = 4, .path = .join, .sql = "SELECT x.g, y.h, COUNT(*), SUM(x.v) FROM a x JOIN b y ON y.k = x.k AND y.h IN (1, 3, 5, 7) WHERE x.g >= 10 AND x.g < 14{s} GROUP BY x.g, y.h ORDER BY x.g, y.h" },
    // Comma join, keys in WHERE; the whole of both tables (partitioned).
    .{ .width = 3, .path = .join, .sql = "SELECT y.h, COUNT(*), SUM(x.v) FROM a x, b y WHERE y.k = x.k{s} GROUP BY y.h ORDER BY y.h" },
    // NULL keys on both sides never match.
    .{ .width = 3, .path = .join, .sql = "SELECT x.g, COUNT(*), SUM(y.w) FROM a x JOIN b y ON y.k2 = x.k2 WHERE x.g < 50{s} GROUP BY x.g ORDER BY x.g" },
    // Multi-column keys.
    .{ .width = 3, .path = .join, .sql = "SELECT y.h, COUNT(*), MAX(x.v) FROM a x JOIN b y ON y.k = x.k AND y.k2 = x.k2{s} GROUP BY y.h ORDER BY y.h" },
    // Mixed integral and text keys; a text-only key.
    .{ .width = 3, .path = .join, .sql = "SELECT y.h, COUNT(*), SUM(x.v) FROM a x JOIN b y ON y.k = x.k AND y.t = x.t{s} GROUP BY y.h ORDER BY y.h" },
    .{ .width = 3, .path = .join, .sql = "SELECT x.g, COUNT(*), SUM(y.w) FROM a x JOIN b y ON y.t = x.t WHERE x.g < 8 AND y.h = 2{s} GROUP BY x.g ORDER BY x.g" },
    // Grouping keys that may be NULL; COUNT of a nullable column.
    .{ .width = 4, .path = .join, .sql = "SELECT x.d, COUNT(*), COUNT(y.w), SUM(y.w) FROM a x JOIN b y ON y.k = x.k WHERE y.h < 4{s} GROUP BY x.d ORDER BY x.d" },
    // LEFT JOIN: NULL-extended rows, a NULL group, ON and WHERE filters.
    .{ .width = 5, .path = .join, .sql = "SELECT y.h, COUNT(*), COUNT(y.w), SUM(y.w), SUM(x.v) FROM a x LEFT JOIN b y ON y.k2 = x.k2 AND y.h < 3 WHERE x.g < 40{s} GROUP BY y.h ORDER BY y.h" },
    .{ .width = 4, .path = .join, .sql = "SELECT x.g, COUNT(*), COUNT(y.id), MIN(y.w) FROM a x LEFT JOIN b y ON y.k = x.k AND y.t = x.t{s} GROUP BY x.g ORDER BY x.g" },
    // Aggregates without GROUP BY, over rows and over none.
    .{ .width = 3, .path = .join, .sql = "SELECT COUNT(*), SUM(x.v), MAX(y.w) FROM a x JOIN b y ON y.k = x.k{s}" },
    .{ .width = 3, .path = .join, .sql = "SELECT COUNT(*), SUM(x.v), MIN(y.w) FROM a x JOIN b y ON y.k = x.k WHERE x.g > 1000{s}" },
    .{ .width = 2, .path = .join, .sql = "SELECT x.g, COUNT(*) FROM a x JOIN b y ON y.k = x.k WHERE y.h > 1000{s} GROUP BY x.g" },
    // HAVING, ORDER BY an aggregate, LIMIT.
    .{ .width = 3, .path = .join, .sql = "SELECT x.g, COUNT(*), SUM(y.w) FROM a x JOIN b y ON y.k = x.k{s} GROUP BY x.g HAVING COUNT(*) > 100 ORDER BY SUM(y.w) DESC, x.g LIMIT 7" },
    // A self join on a non-key column.
    .{ .width = 3, .path = .join, .sql = "SELECT x.g, COUNT(*), SUM(z.v) FROM a x JOIN a z ON z.k = x.g WHERE x.g < 20 AND z.g < 5{s} GROUP BY x.g ORDER BY x.g" },
    // Semi and anti joins.
    .{ .width = 3, .path = .semi, .sql = "SELECT x.g, COUNT(*), SUM(x.v) FROM a x WHERE x.g < 40 AND EXISTS (SELECT 1 FROM b y WHERE y.k = x.k AND y.h > 3){s} GROUP BY x.g ORDER BY x.g" },
    .{ .width = 3, .path = .semi, .sql = "SELECT x.g, COUNT(*), SUM(x.v) FROM a x WHERE x.g < 40 AND NOT EXISTS (SELECT 1 FROM b y WHERE y.k = x.k AND y.h > 3){s} GROUP BY x.g ORDER BY x.g" },
    .{ .width = 2, .path = .semi, .sql = "SELECT x.g, COUNT(*) FROM a x WHERE NOT EXISTS (SELECT 1 FROM b y WHERE y.k2 = x.k2){s} GROUP BY x.g ORDER BY x.g" },
    .{ .width = 2, .path = .semi, .sql = "SELECT x.d, COUNT(*) FROM a x WHERE EXISTS (SELECT 1 FROM b y WHERE y.k = x.k AND y.t = x.t AND y.h = 4){s} GROUP BY x.d ORDER BY x.d" },
    .{ .width = 2, .path = .semi, .sql = "SELECT x.g, SUM(x.v) FROM a x WHERE x.t IN (SELECT y.t FROM b y WHERE y.h = 1){s} GROUP BY x.g ORDER BY x.g" },
    .{ .width = 2, .path = .any, .sql = "SELECT x.g, SUM(x.v) FROM a x WHERE x.k2 IN (SELECT y.k2 FROM b y WHERE y.h = 1){s} GROUP BY x.g ORDER BY x.g" },
    // NOT IN: a NULL in the set keeps nothing; an empty set keeps all.
    .{ .width = 2, .path = .any, .sql = "SELECT x.g, COUNT(*) FROM a x WHERE x.k NOT IN (SELECT y.k2 FROM b y WHERE y.h = 1){s} GROUP BY x.g ORDER BY x.g" },
    .{ .width = 2, .path = .any, .sql = "SELECT x.g, COUNT(*) FROM a x WHERE x.k2 NOT IN (SELECT y.k FROM b y WHERE y.h = 1){s} GROUP BY x.g ORDER BY x.g" },
    .{ .width = 2, .path = .any, .sql = "SELECT x.g, COUNT(*) FROM a x WHERE x.k2 NOT IN (SELECT y.k FROM b y WHERE y.h = 99){s} GROUP BY x.g ORDER BY x.g" },
};

const oracle_conjunct = " AND (x.id <> -1 OR x.id = -1)";

var text_a: [1024]u8 = undefined;

fn oracle(case: Case) ![]const u8 {
    // A query without WHERE takes the conjunct after a WHERE of its own.
    const has_where = std.mem.indexOf(u8, case.sql, "WHERE") != null;
    return substitute(case.sql, if (has_where) oracle_conjunct else " WHERE (x.id <> -1 OR x.id = -1)", &text_a);
}

fn substitute(pattern: []const u8, insert: []const u8, out: []u8) ![]const u8 {
    const at = std.mem.indexOf(u8, pattern, "{s}") orelse return error.RadixJoinContract;
    return std.fmt.bufPrint(out, "{s}{s}{s}", .{ pattern[0..at], insert, pattern[at + 3 ..] });
}

const Expect = enum { radix, general, either };

/// Runs every case on `target` (in transaction `slot`, when given).
/// `expect`: the eligible forms must be answered by a radix join (`.any`
/// cases may be taken by the membership filters first), must not be, or
/// may be either way.
fn compare(target: *Db, slot: ?u16, expect: Expect) !Stats {
    var total: Stats = .{ .joins = 0, .semi = 0, .partitions = 0 };
    for (cases, 0..) |case, index| {
        var label_buffer: [32]u8 = undefined;
        const label = try std.fmt.bufPrint(&label_buffer, "case {d}", .{index});
        const oracle_stats = try execOn(target, slot, try oracle(case));
        try check(oracle_stats.joins == 0 and oracle_stats.semi == 0);
        try keep(case.width);
        var source_buffer: [1024]u8 = undefined;
        const source = try substitute(case.sql, "", &source_buffer);
        const stats = try execOn(target, slot, source);
        try same(label, case.width);
        // A semi join may instead be answered by the membership set built
        // from the subquery table's compact projection (exec.sig
        // membership_projection_rows): as exact, and not the general join.
        const used = stats.joins + stats.semi != 0 or (case.path == .semi and stats.membership != 0);
        if (expect == .radix and case.path != .any and !used) std.debug.print("radix join {s}: not answered by a radix join\n", .{label});
        if (expect == .radix and case.path != .any) try check(used);
        if (expect == .general) try check(!used);
        total.joins += stats.joins;
        total.semi += stats.semi;
        total.partitions = @max(total.partitions, stats.partitions);
    }
    return total;
}

const a_sql = "INSERT INTO a SELECT i, i % 997, CASE WHEN i % 11 = 0 THEN NULL ELSE i % 1499 END, i % 60, " ++
    "(i * 7919) % 100003 - 20000, 'k' || (i % 211), CASE WHEN i % 13 = 0 THEN NULL ELSE i % 9 END FROM generate_series({d}, {d}) i";
const b_sql = "INSERT INTO b SELECT i, (i * 31) % 1201, CASE WHEN i % 7 = 0 THEN NULL ELSE (i * 17) % 1499 END, i % 10, " ++
    "CASE WHEN i % 5 = 0 THEN NULL ELSE i % 1000 - 300 END, 'k' || (i % 257) FROM generate_series({d}, {d}) i";

fn load(target: *Db, batch: usize) !void {
    _ = try execOn(target, null, "CREATE TABLE a(id BIGINT PRIMARY KEY, k INT NOT NULL, k2 INT, g INT NOT NULL, v BIGINT NOT NULL, t TEXT NOT NULL, d INT)");
    _ = try execOn(target, null, "CREATE TABLE b(id INT PRIMARY KEY, k INT NOT NULL, k2 INT, h INT NOT NULL, w INT, t TEXT NOT NULL)");
    var text: [512]u8 = undefined;
    var low: usize = 1;
    while (low <= a_rows) : (low += batch) _ = try execOn(target, null, try std.fmt.bufPrint(&text, a_sql, .{ low, @min(low + batch - 1, a_rows) }));
    low = 1;
    while (low <= b_rows) : (low += batch) _ = try execOn(target, null, try std.fmt.bufPrint(&text, b_sql, .{ low, @min(low + batch - 1, b_rows) }));
}

fn bind(target: *Db, store: []align(64) u8, work: []align(64) u8, rows: usize) !void {
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = 64, .versions = 128 });
    budgets[0] = .{ .rows = a_rows + 4096, .versions = a_rows + 16384 };
    budgets[1] = .{ .rows = b_rows + 4096, .versions = b_rows + 16384 };
    const refs = try Db.queryReferenceCount(rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > store.len) {
        std.debug.print("radix join fixture needs {d} storage bytes\n", .{bytes});
        return error.RadixJoinContract;
    }
    try target.bindMemoryFor(store, budgets, refs);
    try target.bindWorkspaceMemory(work, rows);
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    try bind(&db, &storage, &workspace, work_rows);
    try result.bindMemory(&result_memory, 8192);
    try load(&db, 8000);

    // Committed data: both forms of the join run.
    const first = try compare(&db, null, .radix);
    try check(first.partitions > 1);
    // A build small enough to be probed by one streaming scan.
    _ = try execOn(&db, null, "SELECT y.h, COUNT(*) FROM a x JOIN b y ON y.k = x.k WHERE y.h = 3 GROUP BY y.h");
    try check(statsOf(&db).joins == 1 and statsOf(&db).partitions == 1);
    // Statement parameters.
    _ = try execOn(&db, null, "PREPARE q(int) AS SELECT y.h, COUNT(*), SUM(x.v) FROM a x JOIN b y ON y.k = x.k WHERE x.g < $1 GROUP BY y.h ORDER BY y.h");
    _ = try execOn(&db, null, "SELECT y.h, COUNT(*), SUM(x.v) FROM a x JOIN b y ON y.k = x.k WHERE x.g < 17 AND (x.id <> -1 OR x.id = -1) GROUP BY y.h ORDER BY y.h");
    try keep(3);
    try check((try execOn(&db, null, "EXECUTE q(17)")).joins == 1);
    try same("parameters", 3);

    // An older snapshot sees the table as it was; the radix join declines.
    const reader = try db.begin();
    _ = try execOn(&db, reader, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ");
    const probe = "SELECT y.h, COUNT(*), SUM(x.v), SUM(y.w) FROM a x JOIN b y ON y.k = x.k GROUP BY y.h ORDER BY y.h";
    try check((try execOn(&db, reader, probe)).joins == 1);
    try keep(4);
    try exec("UPDATE b SET w = w + 5, k = k + 1 WHERE id % 3 = 0");
    try exec("INSERT INTO a SELECT i, i % 997, i % 1499, i % 60, i, 'k' || (i % 211), NULL FROM generate_series(70001, 70500) i");
    try check((try execOn(&db, reader, probe)).joins == 0);
    try same("old snapshot", 4);
    db.publishCommit(reader);
    _ = try compare(&db, null, .radix);

    // Deleted rows leave holes in the directory.
    try exec("DELETE FROM a WHERE id % 17 = 4");
    try exec("DELETE FROM b WHERE id % 13 = 6");
    _ = try compare(&db, null, .radix);

    // A transaction's own writes are visible to it alone: declined. Its
    // rolled-back rows leave the projection behind the directory, so the
    // projection kernels decline until the next rebuild; answers stay exact.
    const writer = try db.begin();
    _ = try execOn(&db, writer, "INSERT INTO b SELECT i, i % 1201, i % 1499, 3, 1, 'k1' FROM generate_series(50001, 50300) i");
    _ = try compare(&db, writer, .general);
    db.abort(writer);
    _ = try compare(&db, null, .either);

    // A group table beyond its capacity (grouped by two primary keys):
    // the general executor groups the rows.
    _ = try execOn(&db, null, "SELECT x.id, y.id, COUNT(*), SUM(x.v) FROM a x JOIN b y ON y.k = x.k WHERE x.g = 1 AND y.h = 1 AND (x.id <> -1 OR x.id = -1) GROUP BY x.id, y.id ORDER BY x.id, y.id");
    try keep(4);
    try check(expected_rows > 100);
    try check((try execOn(&db, null, "SELECT x.id, y.id, COUNT(*), SUM(x.v) FROM a x JOIN b y ON y.k = x.k WHERE x.g = 1 AND y.h = 1 GROUP BY x.id, y.id ORDER BY x.id, y.id")).joins == 0);
    try same("group capacity", 4);

    std.debug.print("{{\"suite\":\"sql-radix-join\",\"pass\":true,\"assertions\":{d},\"cases\":{d},\"partitions\":{d}}}\n", .{ assertions, cases.len, first.partitions });
}
