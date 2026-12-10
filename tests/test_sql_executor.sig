//! Executor efficiency contract (B12 wave 7, PERF-01/02, LIM-07/29): hash
//! joins, hashed IN (subquery) membership, correlated-subquery hash memos
//! and index probes keyed by an enclosing query's column must return
//! exactly what the nested loop returns: the same rows in the same order,
//! the same NULL semantics, and the same errors. Every case runs twice in
//! the engine (the eligible form and a nested-loop oracle form that only
//! hides a key behind `+ 0`, `|| ''` or a correlation) and the results
//! are compared row by row in order. Each query's bag of rows is also
//! fingerprinted against native PostgreSQL 18.7 (recorded below by
//! scratch gen_contract.py from the same setup). Stream statistics prove
//! which path ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 8, .columns = 8, .rows_per_table = 1000, .text_bytes = 24, .result_rows = 8192, .work_rows = 4096, .relations = 4, .expr_nodes = 1024 });
/// A small workspace: the hash table does not fit, the sorted fallback does.
const Small = sql.Database(.{ .tables = 2, .columns = 3, .rows_per_table = 1300, .text_bytes = 16, .work_rows = 128, .result_rows = 64, .relations = 4 });

var db: DB = .{};
var r: DB.Result = .{};
var small: Small = .{};
var small_result: Small.Result = .{};
var checks: usize = 0;
var phase: []const u8 = "setup";

fn check(ok: bool) !void {
    checks += 1;
    if (!ok) {
        std.debug.print("executor assertion {d} failed in {s}\n", .{ checks, phase });
        return error.ExecutorContractFailed;
    }
}

/// `keyed`: a correlated subquery decorrelated by the planner lane (its
/// keyed rows replace the table memo of PERF-02, which remains for the
/// shapes the planner leaves as written; tests/test_sql_decorrelate.sig).
const Path = enum { none, hash, memo, keyed, index, in, list };

const Case = struct { name: []const u8, path: Path, query: []const u8, oracle: []const u8, native: [3]i64 };

fn run(source: []const u8) !void {
    // Single-table SELECTs do not reset the general executor's stream
    // statistics; start every statement from zero so paths are attributed.
    db.workspace.query.stream_stats = .{};
    db.execute(source, &r) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

/// Order-sensitive FNV-1a over every formatted cell of the result.
fn sequence() !u64 {
    var code: u64 = 0xcbf29ce484222325;
    var buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..r.row_count) |row_index| {
        for (r.row(row_index)[0..r.column_count]) |*cell| {
            const text = if (cell.* == .null_value) "\x00N" else try DB.Io.format(cell, false, &db.session, &buffer);
            for (text) |byte| code = (code ^ byte) *% 0x100000001b3;
            code = (code ^ 0x1f) *% 0x100000001b3;
        }
        code = (code ^ 0x1e) *% 0x100000001b3;
    }
    return code;
}

fn integer(row: usize, column: usize) i64 {
    const cell = r.row(row)[column];
    return switch (cell) {
        .integer => |v| v,
        .numeric => |n| blk: {
            var buffer: [DB.Io.format_bytes]u8 = undefined;
            const text = DB.Io.format(&r.row(row)[column], false, &db.session, &buffer) catch break :blk -999;
            break :blk std.fmt.parseInt(i64, text, 10) catch {
                _ = n;
                break :blk -999;
            };
        },
        else => -998,
    };
}

fn fingerprint(query: []const u8, out: *[3]i64) !void {
    var buffer: [2048]u8 = undefined;
    const wrapped = try std.fmt.bufPrint(&buffer, "SELECT count(*), coalesce(sum(h), 0), coalesce(sum(h * h % 1000003), 0) FROM (SELECT coalesce(x, -1)::bigint * 4096 + coalesce(y, -1) AS h FROM ({s}) AS q(x, y)) z", .{query});
    try run(wrapped);
    try check(r.row_count == 1);
    for (0..3) |i| out[i] = integer(0, i);
}

fn stats() @TypeOf(db.workspace.query.stream_stats) {
    return db.workspace.query.stream_stats;
}

fn tookPath(path: Path) bool {
    const s = stats();
    return switch (path) {
        .none => s.hash_joins == 0 and s.sorted_joins == 0 and s.memo_builds == 0 and s.hashed_in_lists == 0 and s.decor_builds == 0,
        .hash => s.hash_joins != 0,
        .memo => s.memo_builds == 1 and s.memo_probes != 0,
        .keyed => s.decor_builds == 1 and s.decor_probes != 0 and s.memo_builds == 0,
        .index => db.workspace.query.read_stats.index_scans != 0 and s.memo_builds == 0,
        .in => s.hashed_in_lists == 1,
        .list => db.workspace.query.read_stats.index_scans != 0,
    };
}

fn oracleClean() bool {
    const s = stats();
    return s.hash_joins == 0 and s.sorted_joins == 0 and s.memo_builds == 0 and s.hashed_in_lists == 0 and
        s.decor_builds == 0 and s.keyed_hits == 0 and db.workspace.query.read_stats.index_scans == 0;
}

const setup = [_][]const u8{
    "CREATE TABLE a (id int PRIMARY KEY, k int, t text, g int, n numeric, f float8, c char(4))",
    "CREATE TABLE b (id int PRIMARY KEY, k bigint, t varchar(20), g int, n numeric, f float8, c char(6))",
    "CREATE TABLE d (id int PRIMARY KEY, k int, g int)",
    "CREATE TABLE e (id int PRIMARY KEY, k int)",
    "CREATE TABLE one (id int PRIMARY KEY, k int)",
    "INSERT INTO a SELECT i, CASE WHEN i % 11 = 0 THEN NULL ELSE (i * 37) % 97 END, CASE WHEN i % 13 = 0 THEN NULL ELSE 'v' || ((i * 7) % 41) END, i % 10, (i % 9) * 0.5, CASE i % 5 WHEN 0 THEN '-0'::float8 WHEN 1 THEN 'NaN'::float8 ELSE (i % 7)::float8 END, CASE WHEN i % 3 = 0 THEN 'ab' ELSE 'x' || (i % 5) END FROM generate_series(1, 600) i",
    "INSERT INTO b SELECT i, CASE WHEN i % 17 = 0 THEN NULL ELSE (i * 53) % 101 END, CASE WHEN i % 19 = 0 THEN NULL ELSE 'v' || ((i * 11) % 43) END, i % 7, (i % 9) * 0.50, CASE i % 4 WHEN 0 THEN '0'::float8 WHEN 1 THEN 'NaN'::float8 ELSE (i % 7)::float8 END, CASE WHEN i % 2 = 0 THEN 'ab  ' ELSE 'x' || (i % 5) END FROM generate_series(1, 900) i",
    "INSERT INTO d SELECT i, CASE WHEN i % 23 = 0 THEN NULL ELSE (i * 29) % 89 END, i % 10 FROM generate_series(1, 300) i",
    "INSERT INTO one VALUES (1, 5)",
    "CREATE INDEX d_k ON d (k)",
};

const cases = [_]Case{
    .{ .name = "inner int", .path = .hash, .query = "SELECT a.id, b.id FROM a JOIN b ON a.k = b.k", .oracle = "SELECT a.id, b.id FROM a JOIN b ON a.k + 0 = b.k", .native = .{ 4589, 5647573212, 2327789577 } },
    .{ .name = "inner extra conjuncts", .path = .hash, .query = "SELECT a.id, b.id FROM a JOIN b ON a.k = b.k AND b.g < 4 AND a.t IS NOT NULL", .oracle = "SELECT a.id, b.id FROM a JOIN b ON a.k + 0 = b.k AND b.g < 4 AND a.t IS NOT NULL", .native = .{ 2426, 2985615232, 1235224604 } },
    .{ .name = "left", .path = .hash, .query = "SELECT a.id, b.id FROM a LEFT JOIN b ON a.k = b.k AND b.g <> 3", .oracle = "SELECT a.id, b.id FROM a LEFT JOIN b ON a.k + 0 = b.k AND b.g <> 3", .native = .{ 3996, 4918016260, 2041030822 } },
    .{ .name = "right", .path = .hash, .query = "SELECT a.id, b.id FROM a RIGHT JOIN b ON b.k = a.k", .oracle = "SELECT a.id, b.id FROM a RIGHT JOIN b ON b.k = a.k + 0", .native = .{ 4674, 5647263070, 2369997270 } },
    .{ .name = "full", .path = .hash, .query = "SELECT a.id, b.id FROM a FULL JOIN b ON a.k = b.k AND a.g = 2", .oracle = "SELECT a.id, b.id FROM a FULL JOIN b ON a.k + 0 = b.k AND a.g = 2", .native = .{ 1446, 1224183208, 715996049 } },
    .{ .name = "text", .path = .hash, .query = "SELECT a.id, b.id FROM a JOIN b ON a.t = b.t AND b.g = 1", .oracle = "SELECT a.id, b.id FROM a JOIN b ON a.t || '' = b.t AND b.g = 1", .native = .{ 1568, 1927134528, 780374976 } },
    .{ .name = "two keys", .path = .hash, .query = "SELECT a.id, b.id FROM a JOIN b ON a.k = b.k AND a.g = b.g", .oracle = "SELECT a.id, b.id FROM a JOIN b ON a.k + 0 = b.k AND a.g = b.g", .native = .{ 461, 562179199, 241570233 } },
    .{ .name = "numeric scales", .path = .hash, .query = "SELECT a.id, b.id FROM a JOIN b ON a.n = b.n AND a.g = 1 AND b.g = 2", .oracle = "SELECT a.id, b.id FROM a JOIN b ON a.n + 0 = b.n AND a.g = 1 AND b.g = 2", .native = .{ 859, 1041421660, 436688579 } },
    .{ .name = "float zero nan", .path = .hash, .query = "SELECT a.id, b.id FROM a JOIN b ON a.f = b.f AND a.g < 2 AND b.g = 0", .oracle = "SELECT a.id, b.id FROM a JOIN b ON a.f + 0 = b.f AND a.g < 2 AND b.g = 0", .native = .{ 7680, 9527159040, 3841780177 } },
    .{ .name = "bpchar padding", .path = .hash, .query = "SELECT a.id, b.id FROM a JOIN b ON a.c = b.c AND a.g = 0 AND b.g = 0", .oracle = "SELECT a.id, b.id FROM a JOIN b ON rtrim(a.c) = rtrim(b.c) AND a.g = 0 AND b.g = 0", .native = .{ 1800, 2291302200, 894788775 } },
    .{ .name = "comma where", .path = .hash, .query = "SELECT a.id, b.id FROM a, b WHERE a.k = b.k AND a.g = 3", .oracle = "SELECT a.id, b.id FROM a, b WHERE a.k + 0 = b.k AND a.g = 3", .native = .{ 453, 549637098, 224582025 } },
    .{ .name = "three way", .path = .hash, .query = "SELECT count(*), sum(a.id * 7 + b.id + d.id) FROM a JOIN b ON a.k = b.k JOIN d ON d.g = b.g WHERE a.id < 100", .oracle = "SELECT count(*), sum(a.id * 7 + b.id + d.id) FROM a JOIN b ON a.k + 0 = b.k JOIN d ON d.g + 0 = b.g WHERE a.id < 100", .native = .{ 1, 114402150, 184517 } },
    .{ .name = "derived inner", .path = .hash, .query = "SELECT a.id, q.id FROM a JOIN (SELECT id, k FROM b WHERE g < 3) q ON q.k = a.k", .oracle = "SELECT a.id, q.id FROM a JOIN (SELECT id, k FROM b WHERE g < 3) q ON q.k = a.k + 0", .native = .{ 1976, 2431093758, 1019514556 } },
    .{ .name = "empty inner", .path = .none, .query = "SELECT a.id, e.id FROM a LEFT JOIN e ON a.k = e.k", .oracle = "SELECT a.id, e.id FROM a LEFT JOIN e ON a.k + 0 = e.k", .native = .{ 600, 738508200, 295657431 } },
    .{ .name = "one row inner", .path = .hash, .query = "SELECT a.id, one.id FROM a JOIN one ON a.k = one.k", .oracle = "SELECT a.id, one.id FROM a JOIN one ON a.k + 0 = one.k", .native = .{ 6, 6950918, 2455531 } },
    .{ .name = "one row outer", .path = .none, .query = "SELECT one.id, b.id FROM one JOIN b ON one.k = b.k", .oracle = "SELECT one.id, b.id FROM one JOIN b ON one.k + 0 = b.k", .native = .{ 8, 36218, 2533610 } },
    .{ .name = "exists", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.k = a.k)", .oracle = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.k = a.k + 0)", .native = .{ 546, 671603105, 271194628 } },
    .{ .name = "not exists", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE NOT EXISTS (SELECT 1 FROM b WHERE b.k = a.k AND b.g > 2)", .oracle = "SELECT a.id, a.g FROM a WHERE NOT EXISTS (SELECT 1 FROM b WHERE b.k = a.k + 0 AND b.g > 2)", .native = .{ 54, 66908395, 25483680 } },
    .{ .name = "scalar count", .path = .keyed, .query = "SELECT a.id, (SELECT count(*) FROM b WHERE b.k = a.k AND b.t IS NOT NULL) FROM a", .oracle = "SELECT a.id, (SELECT count(*) FROM b WHERE b.k = a.k + 0 AND b.t IS NOT NULL) FROM a", .native = .{ 600, 738513146, 290370275 } },
    .{ .name = "correlated in", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE a.id IN (SELECT b.id FROM b WHERE b.k = a.k)", .oracle = "SELECT a.id, a.g FROM a WHERE a.id IN (SELECT b.id FROM b WHERE b.k = a.k + 0)", .native = .{ 5, 8114207, 3250279 } },
    .{ .name = "exists index", .path = .index, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM d WHERE d.k = a.k)", .oracle = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM d WHERE d.k + 0 = a.k)", .native = .{ 502, 616011991, 250358864 } },
    .{ .name = "in", .path = .in, .query = "SELECT a.id, a.g FROM a WHERE a.k IN (SELECT b.k FROM b)", .oracle = "SELECT a.id, a.g FROM a WHERE a.k IN (SELECT b.k FROM b WHERE a.id = a.id)", .native = .{ 546, 671603105, 271194628 } },
    .{ .name = "not in with nulls", .path = .in, .query = "SELECT a.id, a.g FROM a WHERE a.k NOT IN (SELECT b.k FROM b)", .oracle = "SELECT a.id, a.g FROM a WHERE a.k NOT IN (SELECT b.k FROM b WHERE a.id = a.id)", .native = .{ 0, 0, 0 } },
    .{ .name = "not in", .path = .in, .query = "SELECT a.id, a.g FROM a WHERE a.k NOT IN (SELECT b.k FROM b WHERE b.k IS NOT NULL)", .oracle = "SELECT a.id, a.g FROM a WHERE a.k NOT IN (SELECT b.k FROM b WHERE b.k IS NOT NULL AND a.id = a.id)", .native = .{ 0, 0, 0 } },
    .{ .name = "in values", .path = .in, .query = "SELECT a.id, (a.k IN (SELECT b.k FROM b WHERE b.g = 2))::int FROM a", .oracle = "SELECT a.id, (a.k IN (SELECT b.k FROM b WHERE b.g = 2 AND a.id = a.id))::int FROM a", .native = .{ 600, 738509258, 308430601 } },
    .{ .name = "not in values", .path = .in, .query = "SELECT a.id, (a.k NOT IN (SELECT b.k FROM b WHERE b.g = 2))::int FROM a", .oracle = "SELECT a.id, (a.k NOT IN (SELECT b.k FROM b WHERE b.g = 2 AND a.id = a.id))::int FROM a", .native = .{ 600, 738508729, 302043487 } },
    .{ .name = "any text", .path = .in, .query = "SELECT a.id, a.g FROM a WHERE a.t = ANY (SELECT b.t FROM b)", .oracle = "SELECT a.id, a.g FROM a WHERE a.t = ANY (SELECT b.t FROM b WHERE a.id = a.id)", .native = .{ 554, 680950199, 273435955 } },
    .{ .name = "not all", .path = .in, .query = "SELECT a.id, a.g FROM a WHERE a.k <> ALL (SELECT b.k FROM b WHERE b.k IS NOT NULL AND b.g = 1)", .oracle = "SELECT a.id, a.g FROM a WHERE a.k <> ALL (SELECT b.k FROM b WHERE b.k IS NOT NULL AND b.g = 1 AND a.id = a.id)", .native = .{ 29, 35676280, 15524167 } },
    .{ .name = "pk in short", .path = .list, .query = "SELECT a.id, a.k FROM a WHERE a.id IN (5, 3, 5, NULL, 700)", .oracle = "SELECT a.id, a.k FROM a WHERE a.id + 0 IN (5, 3, 5, NULL, 700)", .native = .{ 2, 32870, 380106 } },
    .{ .name = "pk in long", .path = .list, .query = "SELECT a.id, a.k FROM a WHERE a.id IN (7, 14, 21, 28, 35, 42, 4, 11, 18, 25, 32, 39, 1, 8, 15, 22, 29, 36, 43, 5, 12, 19, 26, 33, 40, 2, 9, 16, 23, 30, 37, 44, 6, 13, 20, 27, 34, 41, 3, 10) AND a.g <> 4", .oracle = "SELECT a.id, a.k FROM a WHERE a.id + 0 IN (7, 14, 21, 28, 35, 42, 4, 11, 18, 25, 32, 39, 1, 8, 15, 22, 29, 36, 43, 5, 12, 19, 26, 33, 40, 2, 9, 16, 23, 30, 37, 44, 6, 13, 20, 27, 34, 41, 3, 10) AND a.g <> 4", .native = .{ 36, 3212801, 14045864 } },
    .{ .name = "pk in grouped", .path = .list, .query = "SELECT count(*), sum(a.k) FROM a WHERE a.id IN (7, 14, 21, 28, 35, 42, 4, 11, 18, 25, 32, 39, 1, 8, 15, 22, 29, 36, 43, 5, 12, 19, 26, 33, 40, 2, 9, 16, 23, 30, 37, 44, 6, 13, 20, 27, 34, 41, 3, 10)", .oracle = "SELECT count(*), sum(a.k) FROM a WHERE a.id + 0 IN (7, 14, 21, 28, 35, 42, 4, 11, 18, 25, 32, 39, 1, 8, 15, 22, 29, 36, 43, 5, 12, 19, 26, 33, 40, 2, 9, 16, 23, 30, 37, 44, 6, 13, 20, 27, 34, 41, 3, 10)", .native = .{ 1, 165558, 369137 } },
    .{ .name = "pk in ordered", .path = .list, .query = "SELECT a.id, a.g FROM a WHERE a.id IN (7, 14, 21, 28, 35, 42, 4, 11, 18, 25, 32, 39, 1, 8, 15, 22, 29, 36, 43, 5, 12, 19, 26, 33, 40, 2, 9, 16, 23, 30, 37, 44, 6, 13, 20, 27, 34, 41, 3, 10) ORDER BY a.g DESC, a.id", .oracle = "SELECT a.id, a.g FROM a WHERE a.id + 0 IN (7, 14, 21, 28, 35, 42, 4, 11, 18, 25, 32, 39, 1, 8, 15, 22, 29, 36, 43, 5, 12, 19, 26, 33, 40, 2, 9, 16, 23, 30, 37, 44, 6, 13, 20, 27, 34, 41, 3, 10) ORDER BY a.g DESC, a.id", .native = .{ 40, 3604650, 20499198 } },
    .{ .name = "index in long", .path = .list, .query = "SELECT d.id, d.k FROM d WHERE d.k IN (0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29)", .oracle = "SELECT d.id, d.k FROM d WHERE d.k + 0 IN (0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29)", .native = .{ 101, 62150122, 50823640 } },
};

fn counted(source: []const u8, wanted: i64, in_lists: usize) !void {
    try run(source);
    const got = r.row(0)[0].integer;
    if (got != wanted or stats().hashed_in_lists != in_lists) std.debug.print("{s}: {d} rows, {d} hashed lists\n", .{ source, got, stats().hashed_in_lists });
    try check(got == wanted and stats().hashed_in_lists == in_lists);
}

fn rejects(source: []const u8, wanted: anyerror) !void {
    if (db.execute(source, &r)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.ExecutorContractFailed;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        try check(err == wanted);
    }
}

/// The nested loop evaluates every conjunct on every pair: a conjunct that
/// can fail keeps it, so the same error surfaces.
fn errors() !void {
    phase = "errors";
    try rejects("SELECT a.id, b.id FROM a JOIN b ON a.k = b.k AND 10 / (b.g - 3) > 0", error.DivisionByZero);
    try rejects("SELECT a.id, b.id FROM a JOIN b ON 10 / (b.g - 3) > 0 AND a.k = b.k", error.DivisionByZero);
    try rejects("SELECT a.id FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.k = a.k AND 10 / (b.g - 3) > 0)", error.DivisionByZero);
    try rejects("SELECT a.id, b.id FROM a, b WHERE a.k = b.k AND 10 / (b.g - 3) > 0", error.DivisionByZero);
    try rejects("SELECT 10 / (b.g - 3) FROM a JOIN b ON a.k = b.k", error.DivisionByZero);
    // The same shapes without a failing row: a conjunct that could fail
    // keeps the nested loop (no hash, sort or memo).
    try run("SELECT count(*) FROM a JOIN b ON a.k = b.k AND 10 / (b.g + 1) > 0");
    try check(r.row(0)[0].integer == 4589 and oracleClean());
    try run("SELECT count(*) FROM a, b WHERE a.k = b.k AND 10 / (b.g + 1) > 0");
    try check(r.row(0)[0].integer == 4589 and oracleClean());
    // A correlated subquery is keyed whatever its conjuncts: its keyed run
    // decides no error (the written form does when the keyed run fails).
    try run("SELECT count(*) FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.k = a.k AND 10 / (b.g + 1) > 0)");
    try check(r.row(0)[0].integer == 546 and tookPath(.keyed));
    try run("SELECT count(*) FROM a LEFT JOIN b ON a.k = b.k AND 10 / (b.g + 1) > 0");
    try check(oracleClean());
    // A NULL key list makes NOT IN unknown; NULL probes stay NULL.
    // (Native PostgreSQL 18.7: 83, 54 and 29.)
    try counted("SELECT count(*) FROM a WHERE (a.k NOT IN (SELECT b.k FROM b WHERE b.g = 1 OR b.k IS NULL)) IS NULL", 83, 1);
    try counted("SELECT count(*) FROM a WHERE (a.k IN (SELECT b.k FROM b WHERE b.g = 1 AND b.k IS NOT NULL)) IS NULL", 54, 1);
    try counted("SELECT count(*) FROM a WHERE (a.k IN (SELECT b.k FROM b WHERE b.g = 1 AND b.k IS NOT NULL)) IS FALSE", 29, 1);
}

/// Join and oracle agree at every size around the eligibility thresholds,
/// with duplicates and NULL keys on both sides, for every join kind.
fn sizes() !void {
    phase = "sizes";
    try run("CREATE TABLE x (id int PRIMARY KEY, k int, t text)");
    try run("CREATE TABLE y (id int PRIMARY KEY, k int, t text)");
    const counts = [_]usize{ 0, 1, 2, 3, 10, 31, 32, 33, 64, 65, 200, 999 };
    var buffer: [512]u8 = undefined;
    for (counts) |n| for (counts) |m| {
        if (n * m > 70000) continue;
        try run("DELETE FROM x");
        try run("DELETE FROM y");
        if (n != 0) try run(try std.fmt.bufPrint(&buffer, "INSERT INTO x SELECT i, CASE WHEN i % 5 = 0 THEN NULL ELSE (i * 7) % 13 END, 't' || (i % 4) FROM generate_series(1, {d}) i", .{n}));
        if (m != 0) try run(try std.fmt.bufPrint(&buffer, "INSERT INTO y SELECT i, CASE WHEN i % 6 = 0 THEN NULL ELSE (i * 5) % 11 END, 't' || (i % 3) FROM generate_series(1, {d}) i", .{m}));
        const kinds = [_][]const u8{ "JOIN", "LEFT JOIN", "RIGHT JOIN", "FULL JOIN" };
        for (kinds) |kind| {
            if (n * m > 40000 and !std.mem.eql(u8, kind, "JOIN")) continue;
            try run(try std.fmt.bufPrint(&buffer, "SELECT x.id, y.id, x.t FROM x {s} y ON x.k = y.k AND y.t <> x.t", .{kind}));
            const rows = r.row_count;
            const seen = try sequence();
            try check(stats().hash_joins == @intFromBool(n >= 2 and n * m >= 64));
            try run(try std.fmt.bufPrint(&buffer, "SELECT x.id, y.id, x.t FROM x {s} y ON x.k + 0 = y.k AND y.t <> x.t", .{kind}));
            try check(oracleClean() and r.row_count == rows and try sequence() == seen);
        }
        try run("SELECT x.id, x.t FROM x WHERE EXISTS (SELECT 1 FROM y WHERE y.k = x.k)");
        const rows = r.row_count;
        const seen = try sequence();
        try run("SELECT x.id, x.t FROM x WHERE EXISTS (SELECT 1 FROM y WHERE y.k = x.k + 0)");
        try check(r.row_count == rows and try sequence() == seen);
        try run("SELECT x.id, x.t FROM x WHERE x.k NOT IN (SELECT y.k FROM y WHERE y.id % 6 <> 0)");
        const anti = r.row_count;
        const anti_seen = try sequence();
        try run("SELECT x.id, x.t FROM x WHERE x.k NOT IN (SELECT y.k FROM y WHERE y.id % 6 <> 0 AND x.id = x.id)");
        try check(r.row_count == anti and try sequence() == anti_seen);
    };
}

fn smallRun(source: []const u8) !void {
    small.execute(source, &small_result) catch |err| {
        std.debug.print("(small) {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

/// When the hash table does not fit the workspace, the build sorts by key.
fn sortedFallback() !void {
    phase = "sortedFallback";
    try small.execute("CREATE TABLE s (id int PRIMARY KEY, k int, t text)", &small_result);
    try small.execute("CREATE TABLE t (id int PRIMARY KEY, k int, t text)", &small_result);
    try small.execute("INSERT INTO s VALUES (1, 5, 'a'), (2, NULL, 'b'), (3, 7, 'c'), (4, 5, 'd')", &small_result);
    var buffer: [256]u8 = undefined;
    var low: usize = 1;
    while (low <= 1200) : (low += 100) {
        try smallRun(try std.fmt.bufPrint(&buffer, "INSERT INTO t SELECT i, CASE WHEN i % 9 = 0 THEN NULL ELSE i % 100 END, 'r' || i FROM generate_series({d}, {d}) i", .{ low, low + 99 }));
    }
    const forms = [_][2][]const u8{
        .{ "SELECT s.id, t.id FROM s JOIN t ON s.k = t.k", "SELECT s.id, t.id FROM s JOIN t ON s.k + 0 = t.k" },
        .{ "SELECT s.id, t.id FROM s LEFT JOIN t ON s.k = t.k AND t.id < 300", "SELECT s.id, t.id FROM s LEFT JOIN t ON s.k + 0 = t.k AND t.id < 300" },
    };
    for (forms) |form| {
        try smallRun(form[0]);
        try check(small.workspace.query.stream_stats.sorted_joins == 1 and small.workspace.query.stream_stats.hash_joins == 0);
        var first: [64][2]i64 = undefined;
        const count = small_result.row_count;
        for (0..count, 0..) |row_index, i| {
            first[i] = .{ small_result.row(row_index)[0].integer, if (small_result.row(row_index)[1] == .null_value) -1 else small_result.row(row_index)[1].integer };
        }
        try smallRun(form[1]);
        try check(small.workspace.query.stream_stats.sorted_joins == 0 and small_result.row_count == count);
        for (0..count, 0..) |row_index, i| {
            try check(first[i][0] == small_result.row(row_index)[0].integer and first[i][1] == (if (small_result.row(row_index)[1] == .null_value) -1 else small_result.row(row_index)[1].integer));
        }
    }
    try check(small_result.row_count == 9);
}

/// UPDATE / DELETE through primary-key and secondary IN lists (LIM-29).
fn dmlLists() !void {
    phase = "dmlLists";
    try run("UPDATE a SET g = g + 100 WHERE id IN (1, 2, 3, 2, NULL, 9999, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20)");
    try check(r.affected_rows == 20 and db.dml_index_walks == 1);
    try run("SELECT count(*) FROM a WHERE g >= 100");
    try check(r.row(0)[0].integer == 20);
    try run("UPDATE a SET g = g - 100 WHERE id IN (SELECT generate_series(1, 20))");
    try check(r.affected_rows == 20);
    try run("UPDATE d SET g = g + 100 WHERE k IN (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 1, 2)");
    const touched = r.affected_rows;
    try check(db.dml_index_walks == 1);
    try run("SELECT count(*) FROM d WHERE g >= 100");
    try check(r.row(0)[0].integer == @as(i64, @intCast(touched)));
    try run("SELECT count(*) FROM d WHERE k + 0 IN (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20)");
    try check(r.row(0)[0].integer == @as(i64, @intCast(touched)));
    try run("UPDATE d SET g = g - 100 WHERE g >= 100");
}

/// WHERE and ON with more leaf predicates than Config.predicates (LIM-07):
/// the general evaluator decides (native PostgreSQL 18.7: 428 and 2219).
fn manyPredicates() !void {
    phase = "manyPredicates";
    try run("SELECT count(*) FROM a WHERE k <> 1 AND k <> 2 AND k <> 3 AND k <> 4 AND k <> 5 AND k <> 6 AND k <> 7 AND k <> 8 AND k <> 9 AND g <> 1 AND (t IS NULL OR t <> 'v3') AND id BETWEEN 2 AND 590");
    try check(r.row(0)[0].integer == 428);
    try run("SELECT count(*) FROM a JOIN b ON a.k = b.k AND a.g <> 1 AND a.g <> 2 AND b.g <> 3 AND b.g <> 4 AND a.id > 3 AND b.id > 3 AND a.id < 590 AND b.id < 890 AND a.t IS NOT NULL AND b.t IS NOT NULL");
    try check(r.row(0)[0].integer == 2219 and stats().hash_joins == 1);
    try run("UPDATE a SET g = g WHERE k <> 1 AND k <> 2 AND k <> 3 AND k <> 4 AND k <> 5 AND k <> 6 AND k <> 7 AND k <> 8 AND k <> 9 AND g <> 1 AND (t IS NULL OR t <> 'v3') AND id BETWEEN 2 AND 590");
    try check(r.affected_rows == 428);
}

pub fn main(init: std.process.Init) !void {
    for (setup) |statement| try run(statement);
    for (cases) |case| {
        phase = case.name;
        try run(case.query);
        const rows = r.row_count;
        const seen = try sequence();
        if (!tookPath(case.path)) std.debug.print("{s}: expected path {s}\n", .{ case.name, @tagName(case.path) });
        try check(tookPath(case.path));
        // The oracle also runs correlated subqueries once per outer row.
        db.workspace.query.written_only = true;
        try run(case.oracle);
        db.workspace.query.written_only = false;
        try check(oracleClean());
        if (r.row_count != rows or try sequence() != seen) std.debug.print("{s}: oracle differs ({d} vs {d} rows)\n", .{ case.name, rows, r.row_count });
        try check(r.row_count == rows and try sequence() == seen);
        var native: [3]i64 = undefined;
        try fingerprint(case.query, &native);
        if (!std.mem.eql(i64, &native, &case.native)) std.debug.print("{s}: native {d} {d} {d}, got {d} {d} {d}\n", .{ case.name, case.native[0], case.native[1], case.native[2], native[0], native[1], native[2] });
        try check(std.mem.eql(i64, &native, &case.native));
    }
    try errors();
    try manyPredicates();
    try dmlLists();
    try sizes();
    try sortedFallback();
    var buffer: [128]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"sql-executor\",\"pass\":true,\"assertions\":{d}}}\n", .{checks});
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
