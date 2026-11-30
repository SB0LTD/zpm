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
//! Grouped statements compare every row in order: key expressions with
//! NULLs and errors, empty and all-NULL groups, HAVING and ORDER BY. Top-K
//! statements (ORDER BY expressions LIMIT k [OFFSET m]) compare every row:
//! ties in slot order, NULL placement, errors in keys, k past 256. Plain
//! SELECT statements compare every row: LIMIT cuts with errors before and
//! after the cut. Joined statements (a dimension on its primary key, inner and
//! LEFT, keys missing from it, NULL attributes) compare every row. Text
//! predicates over a dictionary-coded column (=, LIKE, ILIKE, IN, ordering,
//! NULL, invalid escapes) and GROUP BY it compare every row; a unique text
//! column takes the prefix form: `=` and `LIKE 'fixed%'` exact up to 8 bytes,
//! candidates confirmed by the row path past them, out-of-line values, and a
//! column crossing the dictionary limit in both directions between commits.
const std = @import("std");
const sql = @import("sql");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .tables = 8, .columns = 8, .rows_per_table = 2, .text_bytes = 24, .name_bytes = 32,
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
/// Out-of-line text (the value heap) and the result's copies of it.
var heap_bytes: [4 << 20]u8 align(16) = undefined;
var value_scratch: [4 << 20]u8 align(16) = undefined;
var result_values: [4 << 20]u8 = undefined;
var storage: [48 << 20]u8 align(64) = undefined;
var assertions: usize = 0;
var vectorized: usize = 0;
var grouped_vectorized: usize = 0;
var hashed_vectorized: usize = 0;
var top_vectorized: usize = 0;
var filter_vectorized: usize = 0;
var join_vectorized: usize = 0;
var text_vectorized: usize = 0;
var statements: usize = 0;
var current_seed: u64 = seed;
var current_index: usize = 0;

fn fail(source: []const u8, comptime what: []const u8) error{VectorContract} {
    std.debug.print("vector contract: " ++ what ++ " (seed 0x{x}, statement {d}): {s}\n", .{ current_seed, current_index, source });
    return error.VectorContract;
}

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.VectorContract;
}

fn exec(source: []const u8) !void {
    db.workspace.query.read_stats = .{};
    db.workspace.query.stream_stats = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("vector contract setup {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
}

/// Every cell of a result (256 rows at most).
const max_cells = 2048;
const Outcome = struct {
    failed: ?anyerror = null,
    rows: usize = 0,
    columns: usize = 0,
    cells: [max_cells]Db.Cell = undefined,
    vector: bool = false,
    groups: usize = 0,
    hashed: usize = 0,
    top: bool = false,
    filtered: bool = false,
    joined: bool = false,
    coded: bool = false,
    /// IN sets loaded; join stages read by a key filter (item E).
    sets: usize = 0,
    keyed: usize = 0,
    /// Work units charged (ExecutionControl.used).
    work: u64 = 0,
};
var fast_outcome: Outcome = .{};
var slow_outcome: Outcome = .{};
var probe_outcome: Outcome = .{};

fn run(source: []const u8, vector: bool, outcome: *Outcome) void {
    sql.vector_pipeline.enabled = vector;
    defer sql.vector_pipeline.enabled = true;
    db.workspace.query.stream_stats = .{};
    outcome.* = .{ .cells = undefined };
    var control: sql.ExecutionControl = .{};
    db.session.control = &control;
    defer db.session.control = null;
    defer outcome.work = control.used;
    defer outcome.sets = db.workspace.query.stream_stats.vector_in_sets;
    defer outcome.keyed = db.workspace.query.stream_stats.vector_key_joins;
    db.execute(source, &result) catch |err| {
        outcome.failed = err;
        outcome.vector = db.workspace.query.stream_stats.vector_plans != 0;
        return;
    };
    outcome.vector = db.workspace.query.stream_stats.vector_plans != 0;
    outcome.groups = db.workspace.query.stream_stats.vector_groups;
    outcome.hashed = db.workspace.query.stream_stats.vector_hashed_groups;
    outcome.top = db.workspace.query.stream_stats.vector_top_rows != 0;
    outcome.filtered = db.workspace.query.stream_stats.vector_filter_rows != 0;
    outcome.joined = db.workspace.query.stream_stats.vector_joins != 0;
    outcome.coded = db.workspace.query.stream_stats.vector_code_predicates != 0 or db.workspace.query.stream_stats.vector_text_groups != 0;
    outcome.rows = result.row_count;
    outcome.columns = result.column_count;
    var at: usize = 0;
    for (result.rows[0..result.row_count]) |row| {
        for (row.cells[0..result.column_count]) |cell| {
            if (at == max_cells) return;
            outcome.cells[at] = cell;
            at += 1;
        }
    }
}

fn sameCell(a: *const Db.Cell, b: *const Db.Cell) bool {
    return std.meta.eql(a.*, b.*);
}

/// Both paths, compared. Returns whether the vector path ran.
/// A synchronized scan's shared start for table 1 before each run (null:
/// leave it).
var scan_hint: ?u32 = null;

fn differential(source: []const u8) !bool {
    statements += 1;
    if (scan_hint) |hint| db.tables[1].seqscan_hint.slot = hint;
    run(source, true, &fast_outcome);
    if (scan_hint) |hint| db.tables[1].seqscan_hint.slot = hint;
    run(source, false, &slow_outcome);
    const fast = &fast_outcome;
    const slow = &slow_outcome;
    // Work units count executor steps and depend on the path; the pipeline
    // charges one per scanned slot and must never charge more than the row
    // path, so no statement can start failing a work limit by vectorizing.
    assertions += 1;
    if (fast.vector and fast.work > slow.work) {
        std.debug.print("vector work {d}, row path work {d}\n", .{ fast.work, slow.work });
        return fail(source, "the pipeline charged more work than the row path");
    }
    if (fast.vector and fast.groups != 0) grouped_vectorized += 1;
    if (fast.vector and fast.hashed != 0) hashed_vectorized += 1;
    if (fast.vector and fast.top) top_vectorized += 1;
    if (fast.vector and fast.filtered) filter_vectorized += 1;
    if (fast.vector and fast.joined) join_vectorized += 1;
    if (fast.vector and fast.coded) text_vectorized += 1;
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

/// Small-domain keys (dense ids), with NULLs, dates and expressions.
fn key(r: *Random, t: *Text) void {
    const keys = [_][]const u8{
        "e", "a % 7", "f % 5", "f / 10", "e * 2 - 1", "CASE WHEN e > 0 THEN 1 WHEN e < 0 THEN -1 END",
        "COALESCE(e, 9)", "b % 3", "c % 4", "NULLIF(e, 0)", "a / 1000", "(f + 50) / 10", "d",
        "(-e)::smallint", "CASE e WHEN 1 THEN NULL ELSE e % 2 END", "f % e",
        "e * 100000", "f * 1000003", "COALESCE(e, 7) * 2000000000", "(f / 25)::bigint * 1000000000000",
    };
    const pick = r.below(keys.len + 3);
    if (pick < keys.len) return t.add(keys[pick]);
    // A random expression folded into a small domain (it may raise).
    t.add("(");
    integer(r, t, 1 + r.below(2));
    t.add(") % ");
    t.add(if (pick == keys.len) "3" else "4");
}

fn groupedStatement(r: *Random, t: *Text) void {
    var keys: [2]Text = .{ .{}, .{} };
    const key_count = 1 + r.below(2);
    for (keys[0..key_count]) |*k| key(r, k);
    t.add("SELECT ");
    for (keys[0..key_count], 0..) |*k, i| {
        if (i != 0) t.add(", ");
        t.add(k.slice());
    }
    t.add(", COUNT(*)");
    const aggregates = r.below(4);
    for (0..aggregates) |_| {
        const kinds = [_][]const u8{ ", COUNT(", ", SUM(", ", MIN(", ", MAX(", ", AVG(" };
        t.add(kinds[r.below(kinds.len)]);
        integer(r, t, 1 + r.below(2));
        t.add(")");
        if (r.below(4) == 0) {
            t.add(" FILTER (WHERE ");
            boolean(r, t, 1);
            t.add(")");
        }
    }
    if (r.below(6) == 0) t.add(", MIN(d), MAX(d)");
    t.add(" FROM v");
    if (r.below(3) != 0) {
        t.add(" WHERE ");
        boolean(r, t, 1 + r.below(2));
    }
    t.add(" GROUP BY ");
    for (keys[0..key_count], 0..) |*k, i| {
        if (i != 0) t.add(", ");
        t.add(k.slice());
    }
    switch (r.below(6)) {
        0 => t.add(" HAVING COUNT(*) > 20"),
        1 => t.add(" HAVING SUM(f) > 0 OR MIN(e) IS NULL"),
        2 => t.add(" ORDER BY 2 DESC, 1 LIMIT 7"),
        else => {},
    }
}

/// Dimension expressions: attributes of `dm` (joined on dm.id = v.f).
fn dimInteger(r: *Random, t: *Text) void {
    const items = [_][]const u8{ "dm.x", "dm.y", "dm.x * 2 + v.e", "dm.y - v.a", "COALESCE(dm.x, -1)", "dm.x % 5", "v.b / dm.y", "CASE WHEN dm.y > 3 THEN dm.x ELSE v.e END" };
    t.add(items[r.below(items.len)]);
}

fn joinStatement(r: *Random, t: *Text) void {
    const join = if (r.below(2) == 0) " JOIN " else " LEFT JOIN ";
    const with_keys = r.below(2) == 0;
    var dim_key: Text = .{};
    const keys = [_][]const u8{ "dm.y", "dm.x % 4", "dm.dd", "COALESCE(dm.y, 9)", "dm.x / 100" };
    dim_key.add(keys[r.below(keys.len)]);
    t.add("SELECT ");
    if (with_keys) {
        t.add(dim_key.slice());
        t.add(", ");
    }
    t.add("COUNT(*)");
    for (0..1 + r.below(3)) |_| {
        const kinds = [_][]const u8{ ", SUM(", ", MIN(", ", MAX(", ", COUNT(", ", AVG(" };
        t.add(kinds[r.below(kinds.len)]);
        if (r.below(2) == 0) dimInteger(r, t) else integer(r, t, 1);
        t.add(")");
    }
    t.add(" FROM v");
    t.add(join);
    t.add("dm ON dm.id = v.f");
    switch (r.below(4)) {
        0 => t.add(" WHERE dm.y > 2"),
        1 => t.add(" WHERE dm.x IS NULL OR v.e > 0"),
        2 => {
            t.add(" WHERE ");
            boolean(r, t, 1);
        },
        else => {},
    }
    if (with_keys) {
        t.add(" GROUP BY ");
        t.add(dim_key.slice());
    }
}

fn textPredicate(r: *Random, t: *Text) void {
    const items = [_][]const u8{
        "tag = 'tag-7'", "tag <> 'tag-11'", "tag LIKE 'tag-1%'", "tag ILIKE 'TAG-2%'", "tag IN ('tag-3', 'tag-50', 'none')",
        "tag IS NULL", "tag IS NOT NULL", "tag > 'tag-5'", "NOT (tag LIKE '%9')", "tag LIKE '%-1_'", "COALESCE(tag, 'x') = 'x'",
        "tag || '!' = 'tag-4!'", "tag NOT LIKE 'tag-%'", "tag BETWEEN 'tag-2' AND 'tag-3'",
    };
    t.add(items[r.below(items.len)]);
}

fn textStatement(r: *Random, t: *Text) void {
    switch (r.below(3)) {
        0 => {
            t.add("SELECT COUNT(*), SUM(n), MIN(n) FROM tx WHERE ");
            textPredicate(r, t);
            if (r.below(2) == 0) {
                t.add(if (r.below(2) == 0) " AND n > 50" else " OR n % 7 = 0");
            }
        },
        1 => {
            t.add("SELECT tag, COUNT(*), SUM(n) FROM tx");
            if (r.below(2) == 0) {
                t.add(" WHERE ");
                textPredicate(r, t);
            }
            t.add(" GROUP BY tag");
            if (r.below(2) == 0) t.add(" LIMIT 10");
        },
        else => {
            t.add("SELECT id, n FROM tx WHERE ");
            textPredicate(r, t);
            t.add(if (r.below(2) == 0) " LIMIT 7" else " AND n < 20");
        },
    }
}

fn filterStatement(r: *Random, t: *Text) void {
    t.add("SELECT id, ");
    integer(r, t, 1);
    t.add(" FROM v WHERE ");
    if (r.below(3) == 0) t.add("f = 7 AND ");
    boolean(r, t, 1 + r.below(3));
    const tails = [_][]const u8{ " LIMIT 1", " LIMIT 5", " LIMIT 60", " LIMIT 250", " ORDER BY id LIMIT 300", "" };
    t.add(tails[r.below(tails.len)]);
}

fn topStatement(r: *Random, t: *Text) void {
    var keys: [2]Text = .{ .{}, .{} };
    const key_count = 1 + r.below(2);
    for (keys[0..key_count]) |*k| {
        switch (r.below(4)) {
            0 => k.add(columns[r.below(columns.len)]),
            1 => k.add("e * 1"),
            else => integer(r, k, 1 + r.below(2)),
        }
    }
    t.add("SELECT id, ");
    t.add(keys[0].slice());
    t.add(" FROM v");
    if (r.below(3) == 0) {
        t.add(" WHERE ");
        boolean(r, t, 1 + r.below(2));
    }
    t.add(" ORDER BY ");
    for (keys[0..key_count], 0..) |*k, i| {
        if (i != 0) t.add(", ");
        t.add(k.slice());
        const directions = [_][]const u8{ "", " DESC", " ASC NULLS FIRST", " DESC NULLS LAST" };
        t.add(directions[r.below(directions.len)]);
    }
    const limits = [_][]const u8{ " LIMIT 1", " LIMIT 7", " LIMIT 40", " LIMIT 256", " LIMIT 257 OFFSET 30", " LIMIT 400 OFFSET 200", " LIMIT 10 OFFSET 5" };
    t.add(limits[r.below(limits.len)]);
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
    // A CASE whose other arm is 0 or NULL inside COUNT/SUM/AVG (a masked add).
    "SELECT SUM(CASE WHEN e > 0 THEN b ELSE 0 END), COUNT(CASE WHEN e > 0 THEN b ELSE 0 END), AVG(CASE WHEN e > 0 THEN a ELSE 0 END) FROM v",
    "SELECT SUM(CASE WHEN e > 0 THEN b END), COUNT(CASE WHEN f > 0 THEN a END), AVG(CASE WHEN f < 0 THEN c / 1000 END) FROM v",
    "SELECT SUM(CASE WHEN f > 1000 THEN b ELSE 0 END), SUM(CASE WHEN f > 1000 THEN b END), COUNT(CASE WHEN f > 1000 THEN b ELSE 0 END) FROM v",
    "SELECT SUM(CASE WHEN e <> 0 THEN f / e ELSE 0 END), SUM(CASE WHEN e IS NULL THEN 1 ELSE 0 END) FROM v",
    "SELECT SUM(CASE WHEN e = 0 THEN f / e ELSE 0 END) FROM v",
    "SELECT SUM(CASE WHEN a > 0 THEN a ELSE 0 END) FILTER (WHERE f > 0), COUNT(CASE WHEN a > 0 THEN a ELSE 0 END) FILTER (WHERE e IS NULL) FROM v",
    "SELECT SUM(CASE WHEN NULL THEN b ELSE 0 END), SUM(CASE WHEN e > 0 THEN NULL ELSE 0 END) FROM v",
    // DATE columns.
    "SELECT MIN(d), MAX(d), COUNT(d) FROM v WHERE d > DATE '2025-02-01'",
    "SELECT COUNT(*) FROM v WHERE d BETWEEN DATE '2025-01-10' AND DATE '2025-02-20' AND f > 0",
};

/// GROUP BY: every row of the result, in order.
const grouped = [_][]const u8{
    "SELECT e, COUNT(*), SUM(f), MIN(b), MAX(c), AVG(a), COUNT(a) FROM v GROUP BY e",
    "SELECT a % 7, e, COUNT(*), SUM(f * 2 + e) FROM v GROUP BY a % 7, e",
    "SELECT e, a % 7, COUNT(*) FROM v GROUP BY e, a % 7",
    // Groups empty after the filter, and groups whose FILTER is empty.
    "SELECT e, COUNT(*) FROM v WHERE f > 1000 GROUP BY e",
    "SELECT e, SUM(f) FILTER (WHERE f > 40), MIN(b) FILTER (WHERE b IS NULL), COUNT(*) FILTER (WHERE NULL) FROM v GROUP BY e",
    // All-NULL groups and NULL keys.
    "SELECT NULLIF(e, 0), a % 3, COUNT(*), SUM(c / 1000), MAX(a) FROM v GROUP BY NULLIF(e, 0), a % 3",
    "SELECT CASE WHEN e > 0 THEN e END, MIN(b), MAX(b) FROM v WHERE e IS NULL OR e > 2 GROUP BY CASE WHEN e > 0 THEN e END",
    // Errors in keys: reached, unreached, and a key error before an aggregate error.
    "SELECT f / e, COUNT(*) FROM v GROUP BY f / e",
    "SELECT CASE WHEN e = 0 THEN 0 ELSE f / e END, COUNT(*) FROM v GROUP BY CASE WHEN e = 0 THEN 0 ELSE f / e END",
    "SELECT (f * 1000)::smallint % 5, SUM(f / e) FROM v GROUP BY (f * 1000)::smallint % 5",
    "SELECT e, SUM(f / e) FROM v GROUP BY e",
    "SELECT e, SUM(CASE WHEN e = 0 THEN 0 ELSE f / e END) FROM v GROUP BY e",
    // DATE keys, HAVING, ORDER BY, LIMIT.
    "SELECT d, COUNT(*), SUM(f) FROM v WHERE d < DATE '2025-01-10' GROUP BY d",
    "SELECT d, e, MIN(f) FROM v WHERE d < DATE '2024-12-05' GROUP BY d, e",
    "SELECT e, SUM(f) FROM v GROUP BY e HAVING SUM(f) > 0",
    "SELECT e, SUM(f) AS s FROM v GROUP BY e ORDER BY s DESC LIMIT 3",
    "SELECT e, COUNT(*) FROM v GROUP BY e HAVING MAX(a) > 900",
    "SELECT (f + 50) / 10, COUNT(*), AVG(b) FROM v WHERE a > 0 GROUP BY (f + 50) / 10",
    "SELECT e, SUM(CASE WHEN a > 0 THEN a ELSE 0 END), COUNT(CASE WHEN b > 0 THEN b ELSE 0 END), AVG(CASE WHEN f > 0 THEN c / 1000 END) FROM v GROUP BY e",
    "SELECT f % 5, SUM(CASE WHEN e > 0 THEN b ELSE 0 END) FILTER (WHERE a IS NOT NULL), SUM(CASE WHEN f > 1000 THEN b ELSE 0 END) FROM v GROUP BY f % 5",
    // Hashed ids: wide key domains, few groups, sorted like the row path.
    "SELECT e * 100000, COUNT(*), SUM(f), MIN(b) FROM v GROUP BY e * 100000",
    "SELECT f * 1000003, e, COUNT(*), MAX(c) FROM v WHERE f < -40 GROUP BY f * 1000003, e",
    "SELECT b / 1000, COUNT(*), SUM(f) FROM v GROUP BY b / 1000 HAVING COUNT(*) > 4",
    "SELECT c % 100000, COUNT(*) FROM v GROUP BY c % 100000 HAVING COUNT(*) > 1",
    "SELECT NULLIF(e, 0) * 1000000, a % 3, COUNT(*), SUM(f) FILTER (WHERE f > 0) FROM v GROUP BY 1, 2",
    "SELECT e * 100000, SUM(f / e) FROM v GROUP BY e * 100000",
    "SELECT e * 100000, COUNT(*) FROM v WHERE f > 1000 GROUP BY e * 100000",
};

/// ORDER BY ... LIMIT: every row in order.
const top = [_][]const u8{
    "SELECT id, b * 2 FROM v ORDER BY b * 2 DESC LIMIT 10",
    "SELECT id, e FROM v ORDER BY e + 0, id + 0 LIMIT 20",
    // Ties keep slot order.
    "SELECT id FROM v ORDER BY e * 1 LIMIT 30",
    "SELECT id FROM v ORDER BY e * 1 DESC LIMIT 30 OFFSET 9",
    // NULL placement.
    "SELECT id, a FROM v ORDER BY a + 0 DESC NULLS LAST LIMIT 15",
    "SELECT id, a FROM v ORDER BY a + 0 NULLS FIRST LIMIT 15",
    "SELECT id, a FROM v ORDER BY a + 0 LIMIT 15",
    "SELECT id, a FROM v ORDER BY a + 0 DESC LIMIT 15",
    // Errors in keys, reached and not.
    "SELECT id FROM v WHERE f > 0 ORDER BY f / e LIMIT 5",
    "SELECT id FROM v WHERE e <> 0 ORDER BY f / e, id LIMIT 5",
    // DATE keys and k past the integer kernel.
    "SELECT id, d FROM v ORDER BY d DESC, id LIMIT 12",
    "SELECT id, b FROM v ORDER BY b LIMIT 300 OFFSET 100",
    "SELECT id FROM v ORDER BY c % 1000 DESC LIMIT 257 OFFSET 7",
    "SELECT id, b FROM v WHERE b IS NULL ORDER BY b + 0 LIMIT 5",
    "SELECT id FROM v WHERE f = 7 ORDER BY b * 3 LIMIT 6",
};

/// Plain SELECT: every row in scan order.
const filters = [_][]const u8{
    "SELECT id, b FROM v WHERE e = 1 OR f > 48",
    "SELECT id, b * 2 FROM v WHERE b + 0 > 999000",
    "SELECT id FROM v WHERE NOT (e = 0) AND f = 7",
    "SELECT id, a FROM v WHERE CASE WHEN e > 0 THEN a ELSE b END < -999000",
    // LIMIT stops the scan: an error past the cut is never reached.
    "SELECT id FROM v WHERE f / e > 0 LIMIT 1",
    "SELECT id FROM v WHERE f / e > 0 LIMIT 2",
    "SELECT id FROM v WHERE f / e > 0 LIMIT 3",
    "SELECT id FROM v WHERE e IS NULL OR 100 / e > 30 LIMIT 40",
    "SELECT id FROM v WHERE (a * 1000)::smallint > 0 LIMIT 1",
    // Sparse (gathered) selections, a LIMIT inside a gathered batch.
    "SELECT id, c FROM v WHERE f = 7 OR f = -3 LIMIT 70",
    "SELECT id, d FROM v WHERE f = 7 OR e IS NULL AND f = 8",
    // ORDER BY after the collect: the sort runs on every selected row.
    "SELECT id, b FROM v WHERE f = 7 OR f = 8 ORDER BY b DESC",
};

/// A fact joined to a dimension on its primary key: every row in order.
const joins = [_][]const u8{
    "SELECT dm.y, COUNT(*), SUM(v.b), MIN(dm.x) FROM v JOIN dm ON dm.id = v.f GROUP BY dm.y",
    "SELECT dm.y, COUNT(*), SUM(v.b), MIN(dm.x) FROM v LEFT JOIN dm ON dm.id = v.f GROUP BY dm.y",
    "SELECT dm.x % 4, SUM(dm.x * 2 + v.e), COUNT(dm.dd) FROM v JOIN dm ON dm.id = v.f WHERE dm.y > 2 GROUP BY dm.x % 4",
    "SELECT COUNT(*), SUM(v.e), COUNT(dm.x) FROM v LEFT JOIN dm ON dm.id = v.f WHERE dm.x IS NULL",
    "SELECT dm.dd, COUNT(*) FROM v JOIN dm ON v.f = dm.id GROUP BY dm.dd",
    "SELECT COALESCE(dm.y, 9), MAX(v.c), AVG(dm.x) FROM v LEFT JOIN dm ON dm.id = v.f GROUP BY COALESCE(dm.y, 9)",
    // Errors in dimension expressions: reached, and only on joined rows.
    "SELECT SUM(v.b / dm.y) FROM v JOIN dm ON dm.id = v.f",
    "SELECT SUM(CASE WHEN dm.y = 0 THEN 0 ELSE v.b / dm.y END) FROM v JOIN dm ON dm.id = v.f",
    "SELECT COUNT(*) FROM v JOIN dm ON dm.id = v.f WHERE v.b / dm.y > 10",
    "SELECT COUNT(*) FROM v LEFT JOIN dm ON dm.id = v.f WHERE v.b / dm.y > 10",
    "SELECT dm.y, SUM(dm.x) FILTER (WHERE v.e > 0) FROM v JOIN dm ON dm.id = v.f GROUP BY dm.y HAVING COUNT(*) > 10",
    // GROUP BY dimension attributes: digits by key (NULL and no row: the
    // NULL group), the attribute also aggregated, two keys.
    "SELECT dm.x, COUNT(*), SUM(dm.x) FROM v LEFT JOIN dm ON dm.id = v.f GROUP BY dm.x",
    "SELECT dm.y, dm.x % 3, COUNT(*) FROM v JOIN dm ON dm.id = v.f GROUP BY dm.y, dm.x % 3",
    "SELECT v.e, dm.y, SUM(v.b) FROM v LEFT JOIN dm ON dm.id = v.f GROUP BY v.e, dm.y",
    "SELECT dm.y, v.e, COUNT(*) FROM v JOIN dm ON dm.id = v.f WHERE dm.x > 100 GROUP BY dm.y, v.e",
    // Predicates over the dimension alone: once per key.
    "SELECT COUNT(*), SUM(v.b) FROM v JOIN dm ON dm.id = v.f WHERE dm.x > 500",
    "SELECT COUNT(*) FROM v LEFT JOIN dm ON dm.id = v.f WHERE dm.x IS NULL OR dm.y = 3",
    "SELECT COUNT(*) FROM v LEFT JOIN dm ON dm.id = v.f WHERE COALESCE(dm.x, -1) < 0",
    "SELECT dm.y, COUNT(*) FROM v JOIN dm ON dm.id = v.f WHERE 100 / dm.y > 30 GROUP BY dm.y",
    "SELECT dm.y, COUNT(*) FROM v JOIN dm ON dm.id = v.f WHERE dm.y > 0 AND 100 / dm.y > 30 GROUP BY dm.y",
    "SELECT SUM(v.b) FILTER (WHERE dm.y BETWEEN 2 AND 4), COUNT(*) FROM v JOIN dm ON dm.id = v.f",
    "SELECT COUNT(*) FROM v JOIN dm ON dm.id = v.f WHERE dm.dd > DATE '2025-01-02'",
    "SELECT COUNT(*), MAX(v.c) FROM v JOIN dm ON dm.id = v.f WHERE dm.y > 2 AND v.e > 0",
    "SELECT COUNT(*) FROM v LEFT JOIN dm ON dm.id = v.f WHERE dm.y IN (1, 3, 5)",
    "SELECT COUNT(*) FROM v JOIN dm ON dm.id = v.f WHERE v.e > 0 AND 10 / (dm.y - 3) > 1",
};

/// Uncorrelated IN (subquery): the set loads where the row path runs the
/// subquery (first lane that evaluates the IN), including when that raises
/// or never happens.
const in_sets = [_][]const u8{
    "SELECT COUNT(*) FROM v WHERE f IN (SELECT id FROM dm)",
    "SELECT COUNT(*) FROM v WHERE f NOT IN (SELECT id FROM dm)",
    "SELECT COUNT(*), SUM(b) FROM v WHERE e IN (SELECT x FROM dm)",
    "SELECT COUNT(*) FROM v WHERE e NOT IN (SELECT x FROM dm)",
    "SELECT COUNT(*) FROM v WHERE e NOT IN (SELECT x FROM dm WHERE x IS NOT NULL)",
    "SELECT COUNT(*) FROM v WHERE f IN (SELECT id FROM dm WHERE id > 1000)",
    "SELECT COUNT(*) FROM v WHERE e NOT IN (SELECT id FROM dm WHERE id > 1000)",
    "SELECT COUNT(*) FROM v WHERE e IN (SELECT id FROM dm WHERE id > 1000)",
    "SELECT COUNT(*), MIN(c) FROM v WHERE c IN (SELECT c FROM v WHERE id % 97 = 1)",
    "SELECT COUNT(*) FROM v WHERE b IN (SELECT b FROM v WHERE id % 3 = 1)",
    "SELECT COUNT(*) FROM v WHERE b NOT IN (SELECT b FROM v WHERE id % 3 = 1)",
    "SELECT e, COUNT(*), SUM(f) FROM v WHERE f IN (SELECT id FROM dm WHERE y > 3) GROUP BY e",
    "SELECT e, COUNT(*) FROM v WHERE f IN (SELECT id FROM dm) GROUP BY e",
    "SELECT COUNT(*) FROM v WHERE f IN (SELECT id FROM dm WHERE y > 3)",
    "SELECT a, COUNT(*) FROM v WHERE f IN (SELECT id FROM dm) GROUP BY a",
    "SELECT COUNT(*) FROM v WHERE b > 0 OR f IN (SELECT id FROM dm)",
    "SELECT COUNT(*) FROM v WHERE f IN (SELECT id FROM dm) AND e NOT IN (SELECT y FROM dm)",
    "SELECT COUNT(*) FROM v WHERE f + 1 IN (SELECT id FROM dm)",
    "SELECT COUNT(*) FROM v WHERE a IN (SELECT y FROM dm)",
    "SELECT COUNT(*) FROM tx WHERE n IN (SELECT n FROM tx WHERE id < 50)",
    "SELECT dm.y, COUNT(*) FROM v JOIN dm ON dm.id = v.f WHERE v.e IN (SELECT y FROM dm) GROUP BY dm.y",
    // The subquery raises: at the first row that evaluates the IN, or never.
    "SELECT COUNT(*) FROM v WHERE f IN (SELECT id / (id - id) FROM dm)",
    "SELECT COUNT(*) FROM v WHERE f > 1000 AND f IN (SELECT id / (id - id) FROM dm)",
    "SELECT COUNT(*) FROM v WHERE f IN (SELECT id / (id - id) FROM dm) AND f > 1000",
    "SELECT COUNT(*) FROM v WHERE b IS NULL AND id > 4000 AND f IN (SELECT id / (id - 7) FROM dm)",
    // Not admitted: something else may raise; correlated; a row IN.
    "SELECT SUM(b / e) FROM v WHERE f IN (SELECT id FROM dm)",
    "SELECT COUNT(*) FROM v WHERE f IN (SELECT id FROM dm WHERE dm.x = v.b)",
    "SELECT COUNT(*) FROM v WHERE (f, e) IN (SELECT id, y FROM dm)",
};

fn inSets() !void {
    const before = vectorized;
    var loaded: usize = 0;
    for (in_sets) |source| {
        if (!try differential(source)) std.debug.print("vector contract: not vectorized (kernel or row path): {s}\n", .{source});
        loaded += fast_outcome.sets;
    }
    // The other forms, whatever fits: sorted values, then sorted row handles.
    sql.vector_pipeline.set_sorted_only = true;
    for (in_sets) |source| _ = try differential(source);
    sql.vector_pipeline.set_sorted_only = false;
    sql.vector_pipeline.set_handles_only = true;
    defer sql.vector_pipeline.set_handles_only = false;
    for (in_sets) |source| _ = try differential(source);
    try check(loaded != 0 and (vectorized - before) * 2 >= in_sets.len);
}

/// Item E: a join stage driven by one row (`dm.id = k`) whose inner join
/// column has no index reads the rows equal to the driving value through a
/// filter program; the nested loop judges them as before.
const keyed_joins = [_][]const u8{
    "SELECT v.id, v.b FROM dm JOIN v ON v.f = dm.y WHERE dm.id = 5",
    "SELECT COUNT(*), SUM(v.b), MIN(v.c) FROM dm JOIN v ON v.f = dm.y WHERE dm.id = 12",
    "SELECT v.id FROM dm JOIN v ON dm.y = v.f WHERE dm.id = 20 AND v.b > 0 ORDER BY v.id LIMIT 5",
    "SELECT dm.id, v.id FROM dm LEFT JOIN v ON v.f = dm.x WHERE dm.id = 9",
    "SELECT dm.id, v.id FROM dm LEFT JOIN v ON v.f = dm.x WHERE dm.id = 3",
    "SELECT dm.id, COUNT(v.id) FROM dm LEFT JOIN v ON v.e = dm.y WHERE dm.id = 2 GROUP BY dm.id",
    "SELECT v.id, v.a FROM dm JOIN v ON v.a = dm.y WHERE dm.id = -40",
    // Errors on matched rows only, in scan order.
    "SELECT v.id, v.b / v.e FROM dm JOIN v ON v.f = dm.y WHERE dm.id = 5",
    "SELECT v.id FROM dm JOIN v ON v.f = dm.y WHERE dm.id = 5 AND v.b / v.e > 0",
    // Not of the form: other ON conjuncts, an expression, RIGHT, no driving row.
    "SELECT COUNT(*) FROM dm JOIN v ON v.f = dm.y AND v.b > 0 WHERE dm.id = 5",
    "SELECT COUNT(*) FROM dm JOIN v ON v.f = dm.y + 1 WHERE dm.id = 5",
    "SELECT COUNT(*) FROM dm RIGHT JOIN v ON v.f = dm.y WHERE dm.id = 5",
    "SELECT COUNT(*) FROM dm JOIN v ON v.f = dm.y WHERE dm.id = 1000",
};

/// Long chains (planner lane: AND/OR past 32 operands balanced, arithmetic
/// past 32 terms cut into Func.chain runs): through the pipeline, every
/// statement compared with the row path.
var chain_text: [1 << 16]u8 = undefined;

fn chainStatement(head: []const u8, piece: []const u8, count: usize, tail: []const u8) []const u8 {
    var at: usize = 0;
    @memcpy(chain_text[at..][0..head.len], head);
    at += head.len;
    for (0..count) |index| {
        var buffer: [96]u8 = undefined;
        const one = std.fmt.bufPrint(&buffer, "{s}", .{piece}) catch unreachable;
        var written = one;
        // `{i}` in a piece is the term's index.
        if (std.mem.indexOf(u8, one, "{i}")) |mark| {
            var number: [24]u8 = undefined;
            const digits = std.fmt.bufPrint(&number, "{d}", .{index % 97}) catch unreachable;
            var joined: [128]u8 = undefined;
            @memcpy(joined[0..mark], one[0..mark]);
            @memcpy(joined[mark..][0..digits.len], digits);
            const rest = one[mark + 3 ..];
            @memcpy(joined[mark + digits.len ..][0..rest.len], rest);
            written = joined[0 .. mark + digits.len + rest.len];
            @memcpy(chain_text[at..][0..written.len], written);
            at += written.len;
            continue;
        }
        @memcpy(chain_text[at..][0..written.len], written);
        at += written.len;
    }
    @memcpy(chain_text[at..][0..tail.len], tail);
    at += tail.len;
    return chain_text[0..at];
}

fn chains() !void {
    const before = vectorized;
    var piped: usize = 0;
    const cases = [_]struct { head: []const u8, piece: []const u8, count: usize, tail: []const u8 }{
        // Arithmetic chains (Func.chain): sums, a product, mixed signs.
        .{ .head = "SELECT SUM(a", .piece = " + {i} - 1", .count = 120, .tail = ") FROM v" },
        .{ .head = "SELECT f, SUM(b", .piece = " - {i} + 2", .count = 80, .tail = ") FROM v GROUP BY f" },
        .{ .head = "SELECT COUNT(*) FROM v WHERE e", .piece = " + 1", .count = 200, .tail = " > 150" },
        .{ .head = "SELECT MIN(f", .piece = " * 1", .count = 70, .tail = "), MAX(f) FROM v" },
        // Overflow where the written order overflows: at the first such row.
        .{ .head = "SELECT SUM(c", .piece = " + c", .count = 40, .tail = ") FROM v" },
        .{ .head = "SELECT COUNT(*) FROM v WHERE b", .piece = " + 2147483647", .count = 50, .tail = " > 0" },
        // Long AND / OR chains (balanced past 32).
        .{ .head = "SELECT COUNT(*) FROM v WHERE f > -100", .piece = " AND b <> {i}", .count = 90, .tail = "" },
        .{ .head = "SELECT COUNT(*), SUM(e) FROM v WHERE f = 1000", .piece = " OR e = {i} - 50", .count = 60, .tail = "" },
        .{ .head = "SELECT COUNT(*) FROM v WHERE (a > 0", .piece = " OR b > {i}", .count = 40, .tail = ") AND f < 10" },
        .{ .head = "SELECT COUNT(*) FROM v WHERE e IS NOT NULL", .piece = " AND e + {i} > -100", .count = 70, .tail = "" },
    };
    for (cases) |case| {
        const source = chainStatement(case.head, case.piece, case.count, case.tail);
        if (try differential(source)) piped += 1 else std.debug.print("vector contract: chain not vectorized: {s}...\n", .{source[0..@min(source.len, 80)]});
    }
    try check(piped * 2 >= cases.len and vectorized - before == piped);
}

/// Dimension predicates by key on an attribute the arrays by key do not
/// carry (text): evaluated once per key on the dimension's row.
const text_dimension = [_][]const u8{
    "SELECT COUNT(*), SUM(v.b) FROM v JOIN dn ON dn.id = v.f WHERE dn.label LIKE 'l-1%'",
    "SELECT COUNT(*) FROM v LEFT JOIN dn ON dn.id = v.f WHERE dn.label IS NULL",
    "SELECT COUNT(*) FROM v JOIN dn ON dn.id = v.f WHERE dn.label = 'l-7' OR dn.k > 3",
    "SELECT dn.k, COUNT(*) FROM v JOIN dn ON dn.id = v.f WHERE dn.label >= 'l-2' GROUP BY dn.k",
    "SELECT COUNT(*) FROM v LEFT JOIN dn ON dn.id = v.f WHERE CASE WHEN dn.label IS NULL THEN 1 / (dn.k - dn.k) ELSE 1 END = 1",
};

fn textDimension() !void {
    // Table 6: ids -30..40, every fifth label NULL.
    try exec("CREATE TABLE dn(id INT PRIMARY KEY, label TEXT, k INT)");
    try exec("INSERT INTO dn SELECT i, CASE WHEN i % 5 = 0 THEN NULL ELSE 'l-' || i END, i % 7 FROM generate_series(-30, 40) i");
    var by_key: usize = 0;
    for (text_dimension) |source| {
        if (!try differential(source)) std.debug.print("vector contract: not vectorized (kernel or row path): {s}\n", .{source});
        by_key += @intFromBool(fast_outcome.joined);
    }
    try check(by_key * 2 >= text_dimension.len);
}

fn keyedJoins() !void {
    var keyed: usize = 0;
    for (keyed_joins) |source| {
        if (!try differential(source)) std.debug.print("vector contract: not vectorized (kernel or row path): {s}\n", .{source});
        keyed += @intFromBool(fast_outcome.keyed != 0);
    }
    try check(keyed * 2 >= keyed_joins.len);
}

/// Dictionary-coded text: every row in order; the unique column keeps the row path.
const texts = [_][]const u8{
    "SELECT COUNT(*) FROM tx WHERE tag = 'tag-7'",
    "SELECT COUNT(*), SUM(n) FROM tx WHERE tag LIKE 'tag-1%'",
    "SELECT COUNT(*) FROM tx WHERE tag ILIKE 'TAG-2%' AND n > 10",
    "SELECT COUNT(*) FROM tx WHERE tag IN ('tag-3', 'tag-5') OR tag IS NULL",
    "SELECT COUNT(*) FROM tx WHERE tag > 'tag-5'",
    "SELECT COUNT(*) FROM tx WHERE tag LIKE 'tag' ESCAPE 'ab'",
    "SELECT COUNT(*) FROM tx WHERE n < 0 AND tag LIKE 'tag' ESCAPE 'ab'",
    "SELECT tag, COUNT(*), SUM(n), MAX(n) FROM tx GROUP BY tag",
    "SELECT tag, COUNT(*) FROM tx GROUP BY tag LIMIT 10",
    "SELECT tag, n % 3, COUNT(*) FROM tx WHERE tag LIKE 'tag-2%' GROUP BY tag, n % 3",
    "SELECT tag, COUNT(*) FROM tx GROUP BY tag HAVING COUNT(*) > 8",
    "SELECT id, n FROM tx WHERE tag = 'tag-9' LIMIT 5",
    "SELECT COUNT(tag), COUNT(*) FROM tx WHERE n > 900",
    // A unique column has no dictionary: the row path, unchanged.
    "SELECT COUNT(*) FROM tx WHERE name = 'row-77'",
    "SELECT COUNT(*) FROM tx WHERE name LIKE 'row-1%'",
};

/// The prefix form: every row in order.
const prefixes = [_][]const u8{
    "SELECT COUNT(*) FROM pf WHERE s = 'row-77'",
    "SELECT COUNT(*) FROM pf WHERE 'row-5' = s",
    "SELECT COUNT(*) FROM pf WHERE s = 'row-1234'",
    "SELECT COUNT(*) FROM pf WHERE s = 'row-12345'",
    "SELECT COUNT(*) FROM pf WHERE s = 'abcdefgh'",
    "SELECT COUNT(*) FROM pf WHERE s = 'abcdefghi'",
    "SELECT COUNT(*) FROM pf WHERE s = ''",
    "SELECT COUNT(*), SUM(n) FROM pf WHERE s LIKE 'row-1%'",
    "SELECT COUNT(*) FROM pf WHERE s LIKE 'row-123%'",
    "SELECT COUNT(*) FROM pf WHERE s LIKE 'row-1234%'",
    "SELECT COUNT(*) FROM pf WHERE s LIKE 'row-12345%'",
    "SELECT COUNT(*) FROM pf WHERE s LIKE 'xxxxxxxxxxxx%'",
    "SELECT COUNT(*) FROM pf WHERE s LIKE 'yyyyyyyy%'",
    "SELECT id FROM pf WHERE s = 'yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy113'",
    "SELECT COUNT(*) FROM pf WHERE s LIKE 'row-_1%'",
    "SELECT COUNT(*) FROM pf WHERE s ILIKE 'ROW-1%'",
    "SELECT COUNT(*) FROM pf WHERE s NOT LIKE 'row-1%'",
    "SELECT COUNT(*) FROM pf WHERE s LIKE 'row-1%' AND n > 500",
    "SELECT id, n FROM pf WHERE s LIKE 'row-19%' LIMIT 5",
    "SELECT id FROM pf WHERE s = 'row-1999' OR s = 'row-7'",
    "SELECT s, COUNT(*) FROM pf GROUP BY s LIMIT 10",
    // Order comparisons: every collation sorts by code point (UTF-8 bytes).
    "SELECT COUNT(*) FROM pf WHERE s < 'row-5'",
    "SELECT COUNT(*) FROM pf WHERE s <= 'row-1234'",
    "SELECT COUNT(*) FROM pf WHERE s > 'row-12345'",
    "SELECT COUNT(*) FROM pf WHERE s >= 'abcdefg'",
    "SELECT COUNT(*) FROM pf WHERE s >= 'abcdefgh'",
    "SELECT COUNT(*) FROM pf WHERE 'row-3' > s",
    "SELECT COUNT(*) FROM pf WHERE 'row-30000' <= s",
    "SELECT COUNT(*) FROM pf WHERE s <> 'abcdefgh'",
    "SELECT COUNT(*) FROM pf WHERE s <> 'row-1'",
    "SELECT COUNT(*) FROM pf WHERE s <> 'yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy113'",
    "SELECT COUNT(*) FROM pf WHERE s > ''",
    "SELECT COUNT(*) FROM pf WHERE s > 'row-9'",
    "SELECT COUNT(*) FROM pf WHERE s < 'row-\u{e9}'",
    "SELECT COUNT(*) FROM pf WHERE s >= 'row-\u{e9}5'",
    "SELECT COUNT(*) FROM pf WHERE s < 'yyyyyyyyyyyy'",
    "SELECT COUNT(*) FROM pf WHERE s >= 'xxxxxxxx'",
    "SELECT COUNT(*), MIN(n) FROM pf WHERE s BETWEEN 'row-2' AND 'row-3'",
    "SELECT COUNT(*) FROM pf WHERE s BETWEEN 'row-1000' AND 'row-10009'",
    "SELECT COUNT(*) FROM pf WHERE s BETWEEN 'row-3' AND 'row-2'",
    "SELECT COUNT(*) FROM pf WHERE s NOT BETWEEN 'row-2' AND 'row-3'",
    "SELECT COUNT(*) FROM pf WHERE s BETWEEN SYMMETRIC 'row-3' AND 'row-2'",
    "SELECT id FROM pf WHERE s > 'row-998' AND n < 100 LIMIT 7",
    "SELECT COUNT(*) FROM pf WHERE s COLLATE \"C\" < 'row-5'",
    "SELECT id, s FROM pf WHERE s >= 'row-1990' ORDER BY id DESC LIMIT 4",
    "SELECT COUNT(*) FROM pf WHERE s IN ('row-5', 'abcdefgh', 'row-12345', '', 'nope')",
    "SELECT COUNT(*) FROM pf WHERE s NOT IN ('row-5', 'abcdefgh')",
    "SELECT COUNT(*) FROM pf WHERE s IN ('row-5', NULL)",
    "SELECT COUNT(*) FROM pf WHERE NOT (s IN ('row-5', 'abcdefghij'))",
    "SELECT COUNT(*) FROM pf WHERE s NOT LIKE 'row-1234%'",
    "SELECT COUNT(*) FROM pf WHERE s NOT LIKE 'yyyyyyyyyy%' AND n > 3",
    "SELECT COUNT(*) FROM pf WHERE s NOT IN ('row-12345', 'yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy113')",
};

/// The prefix form's order comparisons (`<`, BETWEEN, ...) assume every
/// collation sorts by code point, i.e. by UTF-8 bytes. This fails when a
/// collation with another order becomes creatable or usable: revisit the
/// prefix tests (vector.sig `prefixColumn`) before admitting it.
fn collationOrders() !void {
    // Other orders stay refused.
    const refused = [_][]const u8{
        "CREATE COLLATION pf_icu (provider = icu, locale = 'en-US')",
        "CREATE COLLATION pf_libc (locale = 'en_US.UTF-8')",
        "CREATE COLLATION pf_fast (provider = builtin, locale = 'PG_UNICODE_FAST')",
        "SELECT 'a' COLLATE \"unicode\" < 'B'",
        "SELECT 'a' COLLATE \"en_US\" < 'B'",
        "SELECT 'a' COLLATE \"pg_unicode_fast\" < 'B'",
    };
    for (refused) |source| {
        db.workspace.query.stream_stats = .{};
        const failed = if (db.execute(source, &result)) |_| false else |_| true;
        if (!failed) std.debug.print("vector contract: a collation with another order was accepted: {s}\n", .{source});
        try check(failed);
    }
    // Every collation that exists (built in, or created) orders by bytes:
    // 'B' (0x42) < 'a' (0x61), 'z' (0x7a) < 'é' (0xc3 0xa9).
    try exec("CREATE COLLATION pf_c (locale = 'C.UTF-8')");
    try exec("SELECT collname::text FROM pg_collation ORDER BY 1");
    var names: [32][64]u8 = undefined;
    var lengths: [32]usize = undefined;
    const count = result.row_count;
    try check(count >= 6 and count <= names.len);
    for (result.rows[0..count], 0..) |row, index| {
        const name = row.cells[0].text.slice();
        try check(name.len <= 64);
        @memcpy(names[index][0..name.len], name);
        lengths[index] = name.len;
    }
    for (0..count) |index| {
        const name = names[index][0..lengths[index]];
        var buffer: [512]u8 = undefined;
        const source = try std.fmt.bufPrint(&buffer, "SELECT 'B' COLLATE \"{s}\" < 'a', 'z' COLLATE \"{s}\" < '\u{e9}', 'a' COLLATE \"{s}\" < 'ab'", .{ name, name, name });
        try exec(source);
        const cells = result.rows[0].cells;
        const bytes_order = cells[0] == .boolean and cells[0].boolean and cells[1] == .boolean and cells[1].boolean and cells[2] == .boolean and cells[2].boolean;
        if (!bytes_order) std.debug.print("vector contract: collation \"{s}\" does not sort by code point\n", .{name});
        try check(bytes_order);
    }
}

fn prefixForm() !void {
    try collationOrders();
    // Unique values ('row-' || id), NULLs, 7- and 8-byte values, empty text,
    // 13-16 byte values, and values past the inline capacity (out of line).
    try exec("CREATE TABLE pf(id INT PRIMARY KEY, s TEXT, n INT NOT NULL)");
    try exec("INSERT INTO pf SELECT i, CASE WHEN i % 11 = 0 THEN NULL WHEN i % 101 = 0 THEN 'abcdefgh' WHEN i % 103 = 0 THEN 'abcdefg' WHEN i % 107 = 0 THEN '' WHEN i % 109 = 0 THEN repeat('x', 12) || i WHEN i % 113 = 0 THEN repeat('y', 40) || i WHEN i % 127 = 0 THEN 'row-\u{e9}' || i ELSE 'row-' || i END, i % 1000 FROM generate_series(1, 2000) i");
    try check(Db.textPrefixes(&db.tables[4], 1) != null);
    for (prefixes) |source| {
        if (!try differential(source)) std.debug.print("vector contract: not vectorized (kernel or row path): {s}\n", .{source});
    }
    // A column crossing the dictionary limit: few values (a dictionary),
    // then unique ones (the prefix form), then emptied and few again.
    try exec("CREATE TABLE pc(id INT PRIMARY KEY, s TEXT)");
    try exec("INSERT INTO pc SELECT i, 'k-' || (i % 5) FROM generate_series(1, 100) i");
    try check(Db.textCodes(&db.tables[5], 1) != null);
    _ = try differential("SELECT COUNT(*) FROM pc WHERE s = 'k-3'");
    try exec("INSERT INTO pc SELECT i, 'unique-' || i FROM generate_series(101, 700) i");
    try check(Db.textPrefixes(&db.tables[5], 1) != null);
    _ = try differential("SELECT COUNT(*) FROM pc WHERE s = 'k-3'");
    _ = try differential("SELECT COUNT(*) FROM pc WHERE s LIKE 'unique-6%'");
    try exec("DELETE FROM pc");
    try exec("VACUUM pc");
    try exec("INSERT INTO pc SELECT i, 'k-' || (i % 5) FROM generate_series(1, 100) i");
    try check(Db.textCodes(&db.tables[5], 1) != null);
    _ = try differential("SELECT COUNT(*) FROM pc WHERE s = 'k-3'");
}

fn groupedParameters() !void {
    try exec("PREPARE vg(int) AS SELECT f % $1, COUNT(*), SUM(b) FROM v GROUP BY f % $1");
    const executes = [_][]const u8{ "EXECUTE vg(7)", "EXECUTE vg(-7)", "EXECUTE vg(0)", "EXECUTE vg(NULL)" };
    for (executes) |source| _ = try differential(source);
    _ = try differential("SELECT f % 7, COUNT(*), SUM(b) FROM v GROUP BY f % 7");
    try exec("DEALLOCATE vg");
}

fn parameters() !void {
    try exec("PREPARE vq(int) AS SELECT SUM(b / $1), COUNT(*) FROM v WHERE f > $1");
    const executes = [_][]const u8{ "EXECUTE vq(3)", "EXECUTE vq(-3)", "EXECUTE vq(0)", "EXECUTE vq(NULL)" };
    for (executes) |source| _ = try differential(source);
    // The same statement with literals.
    _ = try differential("SELECT SUM(b / 3), COUNT(*) FROM v WHERE f > 3");
    try exec("DEALLOCATE vq");
}

/// Division by a constant uses a magic number: the same quotient as
/// @divTrunc for every dividend, edges included.
fn magicDivision() !void {
    const V = sql.vector_pipeline;
    const min = std.math.minInt(i64);
    const max = std.math.maxInt(i64);
    var r: Random = .{ .state = seed ^ 0xd1d1 };
    var divisors: [2600]i64 = undefined;
    var count: usize = 0;
    var d: i64 = 2;
    while (d <= 1000) : (d += 1) {
        divisors[count] = d;
        divisors[count + 1] = -d;
        count += 2;
    }
    for (2..62) |bit| {
        const power = @as(i64, 1) << @intCast(bit);
        for ([_]i64{ power, power - 1, power + 1, -power, -power + 1, -power - 1 }) |candidate| {
            divisors[count] = candidate;
            count += 1;
        }
    }
    while (count < divisors.len) : (count += 1) divisors[count] = @bitCast(r.next() >> @intCast(2 + r.below(60)));
    for (divisors[0..count]) |divisor| {
        if (!V.magicDivisor(divisor)) continue;
        const magic = V.magicFor(divisor);
        const edges = [_]i64{ 0, 1, -1, min, min + 1, max, max - 1, divisor, -divisor, divisor - 1, divisor + 1, -divisor - 1, -divisor + 1,
            @divTrunc(max, divisor) *% divisor, @divTrunc(min, divisor) *% divisor, @divTrunc(min, divisor) *% divisor -% 1, @divTrunc(max, divisor) *% divisor +% 1 };
        for (edges) |n| {
            assertions += 1;
            if (V.divideMagic(n, divisor, magic) != @divTrunc(n, divisor)) {
                std.debug.print("vector contract: magic division {d} / {d}\n", .{ n, divisor });
                return error.VectorContract;
            }
        }
        for (0..64) |_| {
            const n: i64 = @bitCast(r.next() >> @intCast(r.below(63)));
            const signed = if (r.below(2) == 0) n else 0 -% n;
            assertions += 1;
            if (V.divideMagic(signed, divisor, magic) != @divTrunc(signed, divisor)) {
                std.debug.print("vector contract: magic division {d} / {d}\n", .{ signed, divisor });
                return error.VectorContract;
            }
        }
    }
}

/// A table past `synchronized_scan_rows`: a plain SELECT without ORDER BY
/// starts at the shared hint and wraps, on both paths; LIMIT cuts and
/// errors then depend on that start.
fn synchronizedScans() !void {
    try exec("CREATE TABLE w(id INT PRIMARY KEY, g INT NOT NULL, x INT)");
    try exec("INSERT INTO w SELECT i, i % 10, CASE WHEN i % 7 = 0 THEN NULL ELSE (i * 7919) % 100003 END FROM generate_series(1, 10000) i");
    try exec("INSERT INTO w SELECT i, i % 10, CASE WHEN i % 7 = 0 THEN NULL ELSE (i * 7919) % 100003 END FROM generate_series(10001, 20000) i");
    const sources = [_][]const u8{
        "SELECT id, x FROM w WHERE x + 0 > 99950",
        "SELECT id FROM w WHERE g = 3 AND x > 99000 OR x < 10 LIMIT 7",
        "SELECT id FROM w WHERE x / (g - 3) > 50000 LIMIT 3",
        "SELECT id FROM w WHERE x / (g - 3) > 40000 LIMIT 30",
        "SELECT id, g FROM w WHERE NOT (x > 50) LIMIT 100",
    };
    var ran: usize = 0;
    for ([_]u32{ 0, 256 * 9, 256 * 70 }) |hint| {
        scan_hint = hint;
        for (sources) |source| ran += @intFromBool(try differential(source));
    }
    scan_hint = null;
    if (ran * 2 < sources.len * 3) {
        std.debug.print("vector contract: only {d} synchronized-scan statements vectorized\n", .{ran});
        return error.VectorContract;
    }
}

/// Division of x in [0, 2^31) by 1 < d < 2^31 with a 32x32->64 multiply.
fn magic31Division() !void {
    const V = sql.vector_pipeline;
    var r: Random = .{ .state = seed ^ 0x3131 };
    for (0..4000) |index| {
        const d: i64 = if (index < 1000) @intCast(index + 2) else @intCast(2 + r.below((1 << 31) - 2));
        const magic = V.magic31For(d);
        const edges = [_]i64{ 0, 1, d - 1, d, d + 1, (1 << 31) - 1, @divTrunc((1 << 31) - 1, d) * d, @divTrunc((1 << 31) - 1, d) * d - 1 };
        for (edges) |x| {
            if (x < 0 or x >= (1 << 31)) continue;
            assertions += 1;
            if (V.divide31(x, magic) != @divTrunc(x, d)) {
                std.debug.print("vector contract: magic31 division {d} / {d}\n", .{ x, d });
                return error.VectorContract;
            }
        }
        for (0..16) |_| {
            const x: i64 = @intCast(r.below(1 << 31));
            assertions += 1;
            if (V.divide31(x, magic) != @divTrunc(x, d)) {
                std.debug.print("vector contract: magic31 division {d} / {d}\n", .{ x, d });
                return error.VectorContract;
            }
        }
    }
}

/// Random statements per run (CI); local runs raise it.
const random_count: usize = 3000;

pub fn main(init: std.process.Init) !void {
    _ = init;
    try magicDivision();
    try magic31Division();
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = 64, .versions = 128 });
    budgets[0] = .{ .rows = rows + 64, .versions = rows + 4096 };
    budgets[1] = .{ .rows = 20064, .versions = 24096 };
    budgets[2] = .{ .rows = 256, .versions = 512 };
    budgets[3] = .{ .rows = 2064, .versions = 4096 };
    budgets[4] = .{ .rows = 2064, .versions = 4096 };
    budgets[5] = .{ .rows = 768, .versions = 2048 };
    budgets[6] = .{ .rows = 256, .versions = 512 };
    const refs = try Db.queryReferenceCount(work_rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("vector contract needs {d} storage bytes\n", .{bytes});
        return error.VectorContract;
    }
    try db.bindMemoryFor(&storage, budgets, refs);
    try db.bindWorkspaceMemory(&workspace, work_rows);
    try result.bindMemory(&result_memory, 256);
    try db.bindValueMemory(&heap_bytes, &value_scratch, 2 << 20);
    result.bindValueMemory(&result_values);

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
    try synchronizedScans();
    // The dimension: ids -40..60 except multiples of 7 (facts whose key is
    // missing), NULL attributes, zero divisors.
    try exec("CREATE TABLE dm(id INT PRIMARY KEY, x INT, y SMALLINT, dd DATE)");
    try exec("INSERT INTO dm SELECT i, CASE WHEN i % 9 = 0 THEN NULL ELSE i * 31 % 1000 END, (i + 40) % 7, DATE '2025-01-01' + (i % 5) FROM generate_series(-40, 60) i WHERE i % 7 <> 0");
    // Text: `tag` has 241 values (a dictionary), `name` is unique (none).
    try exec("CREATE TABLE tx(id INT PRIMARY KEY, name TEXT, tag TEXT, n INT NOT NULL)");
    try exec("INSERT INTO tx SELECT i, 'row-' || i, CASE WHEN i % 13 = 0 THEN NULL ELSE 'tag-' || (i * 7 % 241) END, i % 1000 FROM generate_series(1, 2000) i");
    const before_text = vectorized;
    for (texts) |source| {
        if (!try differential(source)) std.debug.print("vector contract: not vectorized (kernel or row path): {s}\n", .{source});
    }
    if ((vectorized - before_text) * 2 < texts.len) {
        std.debug.print("vector contract: only {d} of {d} text cases vectorized\n", .{ vectorized - before_text, texts.len });
        return error.VectorContract;
    }
    try prefixForm();
    try inSets();
    try keyedJoins();
    try textDimension();
    try chains();
    const before_join = vectorized;
    for (joins) |source| {
        if (!try differential(source)) std.debug.print("vector contract: not vectorized (kernel or row path): {s}\n", .{source});
    }
    if ((vectorized - before_join) * 2 < joins.len) {
        std.debug.print("vector contract: only {d} of {d} join cases vectorized\n", .{ vectorized - before_join, joins.len });
        return error.VectorContract;
    }
    const before_grouped = vectorized;
    for (grouped) |source| {
        // Plain column keys and arguments keep the grouped kernels in front.
        if (!try differential(source)) std.debug.print("vector contract: not vectorized (kernel or row path): {s}\n", .{source});
    }
    if ((vectorized - before_grouped) * 2 < grouped.len) {
        std.debug.print("vector contract: only {d} of {d} grouped cases vectorized\n", .{ vectorized - before_grouped, grouped.len });
        return error.VectorContract;
    }
    try groupedParameters();
    const before_filter = vectorized;
    for (filters) |source| {
        if (!try differential(source)) std.debug.print("vector contract: not vectorized (kernel or row path): {s}\n", .{source});
    }
    if ((vectorized - before_filter) * 2 < filters.len) {
        std.debug.print("vector contract: only {d} of {d} filter cases vectorized\n", .{ vectorized - before_filter, filters.len });
        return error.VectorContract;
    }
    const before_top = vectorized;
    for (top) |source| {
        if (!try differential(source)) std.debug.print("vector contract: not vectorized (kernel or row path): {s}\n", .{source});
    }
    if ((vectorized - before_top) * 2 < top.len) {
        std.debug.print("vector contract: only {d} of {d} top-K cases vectorized\n", .{ vectorized - before_top, top.len });
        return error.VectorContract;
    }
    // Sparse selections run in gathered batches: the same answers and the
    // same first error (division by zero at the lowest slot).
    const sparse = [_][]const u8{
        "SELECT SUM(b * 2 + a), MIN(c - 1), COUNT(e) FROM v WHERE f = 7",
        "SELECT SUM(b / e) FROM v WHERE f = 7",
        "SELECT SUM(CASE WHEN e = 0 THEN 1 ELSE b / e END) FROM v WHERE f IN (7, -3) AND d > DATE '2025-01-01'",
    };
    for (sparse) |source| {
        _ = try differential(source);
        run(source, true, &probe_outcome);
        assertions += 1;
        if (db.workspace.query.stream_stats.vector_gathered == 0 and probe_outcome.failed == null) return fail(source, "expected gathered batches");
    }

    var r: Random = .{ .state = seed };
    var text: Text = .{};
    for (0..random_count) |index| {
        current_index = index;
        current_seed = r.state;
        text.len = 0;
        text.overflow = false;
        switch (index % 7) {
            2 => groupedStatement(&r, &text),
            3 => topStatement(&r, &text),
            4 => filterStatement(&r, &text),
            5 => joinStatement(&r, &text),
            6 => textStatement(&r, &text),
            else => randomStatement(&r, &text),
        }
        if (text.overflow) continue;
        _ = try differential(text.slice());
    }
    // Deletes punch holes in the projection; the pipeline must agree there too.
    try exec("DELETE FROM v WHERE id % 17 = 4");
    for (explicit) |source| _ = try differential(source);
    for (grouped) |source| _ = try differential(source);
    for (top) |source| _ = try differential(source);
    for (filters) |source| _ = try differential(source);
    for (joins) |source| _ = try differential(source);
    try exec("DELETE FROM tx WHERE id % 17 = 4");
    for (texts) |source| _ = try differential(source);
    try exec("DELETE FROM pf WHERE id % 17 = 4");
    for (prefixes) |source| _ = try differential(source);
    r = .{ .state = seed ^ 0xa5a5 };
    for (0..random_count / 4) |index| {
        current_index = index;
        current_seed = r.state;
        text.len = 0;
        text.overflow = false;
        switch (index % 7) {
            2 => groupedStatement(&r, &text),
            3 => topStatement(&r, &text),
            4 => filterStatement(&r, &text),
            5 => joinStatement(&r, &text),
            6 => textStatement(&r, &text),
            else => randomStatement(&r, &text),
        }
        if (text.overflow) continue;
        _ = try differential(text.slice());
    }
    if (vectorized * 3 < statements) {
        std.debug.print("vector contract: only {d} of {d} statements vectorized\n", .{ vectorized, statements });
        return error.VectorContract;
    }
    if (grouped_vectorized * 16 < statements or hashed_vectorized * 120 < statements or top_vectorized * 30 < statements or
        filter_vectorized * 30 < statements or join_vectorized * 30 < statements or text_vectorized * 60 < statements)
    {
        std.debug.print("vector contract: only {d} grouped ({d} hashed), {d} top-K, {d} filter, {d} join and {d} text statements vectorized of {d}\n", .{ grouped_vectorized, hashed_vectorized, top_vectorized, filter_vectorized, join_vectorized, text_vectorized, statements });
        return error.VectorContract;
    }
    std.debug.print("{{\"suite\":\"sql-vector\",\"pass\":true,\"statements\":{d},\"vectorized\":{d},\"grouped_vectorized\":{d},\"hashed_vectorized\":{d},\"top_vectorized\":{d},\"filter_vectorized\":{d},\"join_vectorized\":{d},\"text_vectorized\":{d},\"assertions\":{d},\"seed\":\"0x{x}\"}}\n", .{ statements, vectorized, grouped_vectorized, hashed_vectorized, top_vectorized, filter_vectorized, join_vectorized, text_vectorized, assertions, seed });
}
