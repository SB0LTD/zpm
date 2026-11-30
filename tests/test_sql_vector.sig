//! Vector pipeline differential contract (docs/SQL_VECTOR_PIPELINE.md).
//!
//! Every statement runs twice: with the vector pipeline, and with it off
//! (the row path). The results must be equal cell for cell, or both runs
//! must fail with the same error. Statements are random expression trees
//! from a fixed seed over a table with int2, int4, int8, DATE and nullable
//! columns holding extreme values, plus hand-written cases for the
//! semantics the pipeline must reproduce exactly: integer division and
//! modulo signs, the minimum divided by -1, int2/int4 results that overflow
//! their type while fitting i64, errors in CASE arms and AND/OR operands
//! that are never reached, NULL in every operand position, FILTER with
//! NULL, aggregates over no rows, and parameters against literals.
const std = @import("std");
const sql = @import("sql");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .tables = 4, .columns = 8, .rows_per_table = 2, .text_bytes = 24, .name_bytes = 32,
    .integer_bits = 32, .work_rows = 16384, .result_rows = 256, .tx_writes = 16384,
    .compact_integral_scans = true, .block_presence_filters = true, .factorized_aggregates = true,
    .typed_grouped_aggregates = true, .dimension_group_ids = true, .dimension_distinct_groups = true,
    .summary_groups = 64, .nulls_first_ascending = false, .relations = 4, .expr_nodes = 4096,
};
const Db = sql.Database(config);
const rows: usize = 4100;
const work_rows: usize = 16384;
const seed: u64 = 0x5eed_7ec7_0f1e_2026;

var db: Db = .{};
var result: Db.Result = .{};
var result_memory: [2 << 20]u8 align(64) = undefined;
var workspace: [48 << 20]u8 align(64) = undefined;
var storage: [48 << 20]u8 align(64) = undefined;
var assertions: usize = 0;
var vectorized: usize = 0;
var statements: usize = 0;
var current_seed: u64 = seed;
var current_index: usize = 0;

fn fail(source: []const u8, comptime what: []const u8) error{VectorContract} {
    std.debug.print("vector contract: " ++ what ++ " (seed 0x{x}, statement {d}): {s}\n", .{ current_seed, current_index, source });
    return error.VectorContract;
}

fn exec(source: []const u8) !void {
    db.workspace.query.read_stats = .{};
    db.workspace.query.stream_stats = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("vector contract setup {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
}

const max_cells = 16;
const Outcome = struct {
    failed: ?anyerror = null,
    rows: usize = 0,
    columns: usize = 0,
    cells: [max_cells]Db.Cell = undefined,
    vector: bool = false,
};

fn run(source: []const u8, vector: bool) Outcome {
    sql.vector_pipeline.enabled = vector;
    defer sql.vector_pipeline.enabled = true;
    db.workspace.query.stream_stats = .{};
    var outcome: Outcome = .{};
    db.execute(source, &result) catch |err| {
        outcome.failed = err;
        outcome.vector = db.workspace.query.stream_stats.vector_plans != 0;
        return outcome;
    };
    outcome.vector = db.workspace.query.stream_stats.vector_plans != 0;
    outcome.rows = result.row_count;
    outcome.columns = result.column_count;
    var at: usize = 0;
    for (result.rows[0..result.row_count]) |row| {
        for (row.cells[0..result.column_count]) |cell| {
            if (at == max_cells) return outcome;
            outcome.cells[at] = cell;
            at += 1;
        }
    }
    return outcome;
}

fn sameCell(a: *const Db.Cell, b: *const Db.Cell) bool {
    return std.meta.eql(a.*, b.*);
}

/// Both paths, compared. Returns whether the vector path ran.
fn differential(source: []const u8) !bool {
    statements += 1;
    const fast = run(source, true);
    const slow = run(source, false);
    assertions += 1;
    if (slow.vector) return fail(source, "the row path reported a vector plan");
    if (fast.failed != null or slow.failed != null) {
        if (fast.failed == null or slow.failed == null or fast.failed.? != slow.failed.?) {
            std.debug.print("vector: {s}, row path: {s}\n", .{ if (fast.failed) |e| @errorName(e) else "ok", if (slow.failed) |e| @errorName(e) else "ok" });
            return fail(source, "outcomes differ");
        }
        if (fast.vector) vectorized += 1;
        return fast.vector;
    }
    if (fast.rows != slow.rows or fast.columns != slow.columns) return fail(source, "shapes differ");
    const count = @min(fast.rows * fast.columns, max_cells);
    for (fast.cells[0..count], slow.cells[0..count]) |*a, *b| {
        assertions += 1;
        if (!sameCell(a, b)) return fail(source, "cells differ");
    }
    if (fast.vector) vectorized += 1;
    return fast.vector;
}

fn expectVector(source: []const u8) !void {
    if (!try differential(source)) return fail(source, "expected the vector pipeline");
}

// ---- random statements -------------------------------------------------------

const Random = struct {
    state: u64,
    fn next(r: *Random) u64 {
        var x = r.state;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        r.state = x;
        return x;
    }
    fn below(r: *Random, n: usize) usize {
        return @intCast(r.next() % n);
    }
};

const Text = struct {
    bytes: [3072]u8 = undefined,
    len: usize = 0,
    overflow: bool = false,
    fn add(t: *Text, piece: []const u8) void {
        if (t.len + piece.len > t.bytes.len) {
            t.overflow = true;
            return;
        }
        @memcpy(t.bytes[t.len..][0..piece.len], piece);
        t.len += piece.len;
    }
    fn slice(t: *const Text) []const u8 {
        return t.bytes[0..t.len];
    }
};

const literals = [_][]const u8{ "0", "1", "-1", "2", "3", "7", "-7", "100", "-100", "32767", "-32768", "2147483647", "-2147483648", "9223372036854775807", "(-9223372036854775807 - 1)", "NULL", "40000", "65536" };
const columns = [_][]const u8{ "a", "b", "c", "e", "f", "f", "e", "b" };

fn integer(r: *Random, t: *Text, depth: usize) void {
    const pick = if (depth == 0) r.below(3) else r.below(14);
    switch (pick) {
        0, 1 => t.add(columns[r.below(columns.len)]),
        2 => t.add(literals[r.below(literals.len)]),
        3, 4, 5, 6, 7 => {
            const ops = [_][]const u8{ " + ", " - ", " * ", " / ", " % " };
            t.add("(");
            integer(r, t, depth - 1);
            t.add(ops[pick - 3]);
            integer(r, t, depth - 1);
            t.add(")");
        },
        8 => {
            t.add("(-");
            integer(r, t, depth - 1);
            t.add(")");
        },
        9 => {
            const casts = [_][]const u8{ "::smallint)", "::int)", "::bigint)" };
            t.add("(");
            integer(r, t, depth - 1);
            t.add(casts[r.below(casts.len)]);
        },
        10 => {
            t.add("CASE WHEN ");
            boolean(r, t, depth - 1);
            t.add(" THEN ");
            integer(r, t, depth - 1);
            if (r.below(3) != 0) {
                t.add(" ELSE ");
                integer(r, t, depth - 1);
            }
            t.add(" END");
        },
        11 => {
            t.add("CASE ");
            integer(r, t, depth - 1);
            t.add(" WHEN ");
            integer(r, t, depth - 1);
            t.add(" THEN ");
            integer(r, t, depth - 1);
            t.add(" ELSE ");
            integer(r, t, depth - 1);
            t.add(" END");
        },
        12 => {
            t.add("COALESCE(");
            integer(r, t, depth - 1);
            t.add(", ");
            integer(r, t, depth - 1);
            t.add(")");
        },
        else => {
            t.add("NULLIF(");
            integer(r, t, depth - 1);
            t.add(", ");
            integer(r, t, depth - 1);
            t.add(")");
        },
    }
}

fn boolean(r: *Random, t: *Text, depth: usize) void {
    const pick = if (depth == 0) r.below(2) else r.below(11);
    switch (pick) {
        0, 1, 2 => {
            const ops = [_][]const u8{ " = ", " <> ", " < ", " <= ", " > ", " >= " };
            integer(r, t, if (depth == 0) 0 else depth - 1);
            t.add(ops[r.below(ops.len)]);
            integer(r, t, if (depth == 0) 0 else depth - 1);
        },
        3 => {
            integer(r, t, depth - 1);
            t.add(if (r.below(2) == 0) " IS NULL" else " IS NOT NULL");
        },
        4, 5 => {
            t.add("(");
            boolean(r, t, depth - 1);
            t.add(if (pick == 4) " AND " else " OR ");
            boolean(r, t, depth - 1);
            t.add(")");
        },
        6 => {
            t.add("NOT (");
            boolean(r, t, depth - 1);
            t.add(")");
        },
        7 => {
            integer(r, t, depth - 1);
            t.add(if (r.below(2) == 0) " IN (1, 3, -7, 32767)" else " NOT IN (0, 2, -1)");
        },
        8 => {
            integer(r, t, depth - 1);
            t.add(" BETWEEN ");
            integer(r, t, depth - 1);
            t.add(" AND ");
            integer(r, t, depth - 1);
        },
        9 => {
            const dates = [_][]const u8{ "d > DATE '2025-03-01'", "d <= DATE '2024-12-31'", "d IS NULL", "d = DATE '2025-01-15'", "d BETWEEN DATE '2025-01-01' AND DATE '2025-06-30'" };
            t.add(dates[r.below(dates.len)]);
        },
        else => {
            t.add("(");
            boolean(r, t, depth - 1);
            const tests = [_][]const u8{ ") IS TRUE", ") IS NOT TRUE", ") IS FALSE", ") IS NOT FALSE", ") IS UNKNOWN", ") IS NOT UNKNOWN" };
            t.add(tests[r.below(tests.len)]);
        },
    }
}

fn randomStatement(r: *Random, t: *Text) void {
    t.add("SELECT COUNT(*)");
    const aggregates = 1 + r.below(4);
    for (0..aggregates) |_| {
        const kinds = [_][]const u8{ ", COUNT(", ", SUM(", ", MIN(", ", MAX(", ", AVG(", ", SUM(" };
        t.add(kinds[r.below(kinds.len)]);
        integer(r, t, 1 + r.below(3));
        t.add(")");
        if (r.below(4) == 0) {
            t.add(" FILTER (WHERE ");
            boolean(r, t, 1 + r.below(2));
            t.add(")");
        }
    }
    if (r.below(5) == 0) t.add(", MIN(d), MAX(d), COUNT(d)");
    t.add(" FROM v");
    if (r.below(5) != 0) {
        t.add(" WHERE ");
        boolean(r, t, 1 + r.below(3));
    }
}

// ---- explicit semantics ------------------------------------------------------

const explicit = [_][]const u8{
    // Integer division and modulo signs.
    "SELECT SUM(f / 7), SUM(f % 7), SUM((-f) / 7), SUM(f % -7), SUM((-f) % -7) FROM v",
    "SELECT MIN(b / -3), MAX(b % -3), SUM(e / 2) FROM v WHERE b IS NOT NULL",
    // The minimum divided by -1, and modulo -1.
    "SELECT SUM(c / -1) FROM v WHERE c = (-9223372036854775807 - 1)",
    "SELECT MAX(c % -1) FROM v",
    "SELECT MIN(b / -1) FROM v WHERE b = -2147483648",
    // int2/int4 results that overflow their type while fitting i64.
    "SELECT MAX(a * a) FROM v",
    "SELECT MAX(b + b) FROM v",
    "SELECT MIN(a - 30000) FROM v",
    "SELECT SUM((-a)::smallint) FROM v",
    "SELECT MAX((b * 3)::bigint) FROM v",
    "SELECT MAX((c / 1000000)::int) FROM v",
    "SELECT MAX(c::int) FROM v WHERE c BETWEEN -5 AND 5",
    // Errors in arms and operands that are never reached.
    "SELECT SUM(CASE WHEN e = 0 THEN 0 ELSE f / e END) FROM v",
    "SELECT COUNT(*) FROM v WHERE e <> 0 AND f / e > 1",
    "SELECT COUNT(*) FROM v WHERE e = 0 OR f / e > 1",
    "SELECT SUM(COALESCE(f, b / 0)) FROM v",
    "SELECT COUNT(*) FROM v WHERE e IS NULL OR 100 / e > 3",
    // ... and the same errors when they are reached.
    "SELECT SUM(f / e) FROM v",
    "SELECT COUNT(*) FROM v WHERE f / e > 1 AND e <> 0",
    "SELECT SUM(CASE WHEN e = 0 THEN f / e ELSE 0 END) FROM v",
    // NULL in every operand position.
    "SELECT COUNT(*) FROM v WHERE NULL AND f > 0",
    "SELECT COUNT(*) FROM v WHERE f > 0 AND NULL",
    "SELECT COUNT(*) FROM v WHERE NULL OR f > 0",
    "SELECT COUNT(*) FROM v WHERE f > 0 OR NULL",
    "SELECT COUNT(*) FROM v WHERE NOT (NULL::boolean)",
    "SELECT COUNT(*) FROM v WHERE e IN (1, 2, 3)",
    "SELECT COUNT(*) FROM v WHERE e NOT IN (1, 2, 3)",
    "SELECT COUNT(*) FROM v WHERE NULL::int IN (1, 2)",
    "SELECT SUM(CASE WHEN NULL THEN 1 ELSE 2 END), SUM(CASE e WHEN NULL THEN 1 ELSE 2 END), SUM(CASE WHEN e > 3 THEN NULL ELSE e END) FROM v",
    "SELECT SUM(COALESCE(NULL, e)), SUM(COALESCE(e, NULL)), SUM(COALESCE(e, a, f)) FROM v",
    "SELECT SUM(NULLIF(e, 3)), SUM(NULLIF(NULL::int, 1)), SUM(NULLIF(e, NULL::int)) FROM v",
    "SELECT COUNT(*) FROM v WHERE (e > 3) IS UNKNOWN",
    "SELECT COUNT(*) FROM v WHERE e BETWEEN NULL AND 5",
    // FILTER with NULL, and aggregates over no rows.
    "SELECT SUM(b) FILTER (WHERE e > NULL), COUNT(*) FILTER (WHERE a IS NULL), MIN(f) FILTER (WHERE e = 0) FROM v",
    "SELECT COUNT(*), SUM(b), MIN(b), MAX(c), AVG(f), COUNT(e) FROM v WHERE f > 1000",
    "SELECT COUNT(*), SUM(b) FILTER (WHERE f > 1000), AVG(c) FILTER (WHERE false) FROM v",
    // DATE columns.
    "SELECT MIN(d), MAX(d), COUNT(d) FROM v WHERE d > DATE '2025-02-01'",
    "SELECT COUNT(*) FROM v WHERE d BETWEEN DATE '2025-01-10' AND DATE '2025-02-20' AND f > 0",
};

fn parameters() !void {
    try exec("PREPARE vq(int) AS SELECT SUM(b / $1), COUNT(*) FROM v WHERE f > $1");
    const executes = [_][]const u8{ "EXECUTE vq(3)", "EXECUTE vq(-3)", "EXECUTE vq(0)", "EXECUTE vq(NULL)" };
    for (executes) |source| _ = try differential(source);
    // The same statement with literals.
    _ = try differential("SELECT SUM(b / 3), COUNT(*) FROM v WHERE f > 3");
    try exec("DEALLOCATE vq");
}

/// Random statements per run (CI); local runs raise it.
const random_count: usize = 3000;

pub fn main(init: std.process.Init) !void {
    _ = init;
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = 64, .versions = 128 });
    budgets[0] = .{ .rows = rows + 64, .versions = rows + 4096 };
    const refs = try Db.queryReferenceCount(work_rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("vector contract needs {d} storage bytes\n", .{bytes});
        return error.VectorContract;
    }
    try db.bindMemoryFor(&storage, budgets, refs);
    try db.bindWorkspaceMemory(&workspace, work_rows);
    try result.bindMemory(&result_memory, 256);

    try exec("CREATE TABLE v(id INT PRIMARY KEY, a SMALLINT, b INT, c BIGINT, d DATE, e INT, f INT NOT NULL)");
    try exec("INSERT INTO v SELECT i, " ++
        "CASE WHEN i % 11 = 0 THEN NULL WHEN i % 97 = 0 THEN 32767 WHEN i % 89 = 0 THEN -32768 WHEN i % 83 = 0 THEN 0 ELSE ((i * 37) % 2001 - 1000)::smallint END, " ++
        "CASE WHEN i % 7 = 0 THEN NULL WHEN i % 101 = 0 THEN 2147483647 WHEN i % 103 = 0 THEN -2147483648 WHEN i % 107 = 0 THEN -1 ELSE (i * 7919) % 2000001 - 1000000 END, " ++
        "CASE WHEN i % 13 = 0 THEN NULL WHEN i % 109 = 0 THEN 9223372036854775807 WHEN i % 113 = 0 THEN (-9223372036854775807 - 1) ELSE (i::bigint * 104729) % 100000000001 - 50000000000 END, " ++
        "CASE WHEN i % 5 = 0 THEN NULL ELSE DATE '2024-12-01' + (i % 120) END, " ++
        "CASE WHEN i % 3 = 0 THEN NULL ELSE i % 9 - 4 END, " ++
        "i % 100 - 50 FROM generate_series(1, 4100) i");

    for (explicit) |source| _ = try differential(source);
    // Most explicit cases must take the pipeline.
    const explicit_vector = vectorized;
    if (explicit_vector * 2 < explicit.len) {
        std.debug.print("vector contract: only {d} of {d} explicit cases vectorized\n", .{ explicit_vector, explicit.len });
        return error.VectorContract;
    }
    try parameters();
    // Sparse selections run in gathered batches: the same answers and the
    // same first error (division by zero at the lowest slot).
    const sparse = [_][]const u8{
        "SELECT SUM(b * 2 + a), MIN(c - 1), COUNT(e) FROM v WHERE f = 7",
        "SELECT SUM(b / e) FROM v WHERE f = 7",
        "SELECT SUM(CASE WHEN e = 0 THEN 1 ELSE b / e END) FROM v WHERE f IN (7, -3) AND d > DATE '2025-01-01'",
    };
    for (sparse) |source| {
        _ = try differential(source);
        _ = run(source, true);
        assertions += 1;
        if (db.workspace.query.stream_stats.vector_gathered == 0 and run(source, true).failed == null) return fail(source, "expected gathered batches");
    }

    var r: Random = .{ .state = seed };
    var text: Text = .{};
    for (0..random_count) |index| {
        current_index = index;
        current_seed = r.state;
        text.len = 0;
        text.overflow = false;
        randomStatement(&r, &text);
        if (text.overflow) continue;
        _ = try differential(text.slice());
    }
    // Deletes punch holes in the projection; the pipeline must agree there too.
    try exec("DELETE FROM v WHERE id % 17 = 4");
    for (explicit) |source| _ = try differential(source);
    r = .{ .state = seed ^ 0xa5a5 };
    for (0..random_count / 4) |index| {
        current_index = index;
        current_seed = r.state;
        text.len = 0;
        text.overflow = false;
        randomStatement(&r, &text);
        if (text.overflow) continue;
        _ = try differential(text.slice());
    }
    if (vectorized * 3 < statements) {
        std.debug.print("vector contract: only {d} of {d} statements vectorized\n", .{ vectorized, statements });
        return error.VectorContract;
    }
    std.debug.print("{{\"suite\":\"sql-vector\",\"pass\":true,\"statements\":{d},\"vectorized\":{d},\"assertions\":{d},\"seed\":\"0x{x}\"}}\n", .{ statements, vectorized, assertions, seed });
}
