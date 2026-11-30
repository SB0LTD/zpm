//! Planner lane, correlated subqueries (docs/SQL_PLANNER_FORMS.md): a
//! correlated EXISTS / IN / scalar subquery or LATERAL item whose
//! correlation is `inner column = outer column` runs once per statement,
//! keyed by the inner columns, and every outer row probes it; any other
//! correlated block runs once per distinct value of the enclosing columns
//! it reads. Both must return exactly what the block returns when it runs
//! as written for every outer row: the same rows in the same order, the
//! same NULLs and the same errors.
//!
//! Every case runs three ways: as planned; with the workspace's
//! `written_only` switch, which runs every correlated block as written for
//! every outer row (the oracle); and against the bag of rows native
//! PostgreSQL 16.15 returns for the same data (fingerprints recorded below
//! by tools/capture_sql_decorrelate_oracle.py). Stream statistics prove
//! which path ran, and work units charged to the statement's
//! ExecutionControl prove the cost: the planned form of each correlated
//! shape grows with the tables, not with their product.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 12, .columns = 8, .rows_per_table = 4000, .text_bytes = 24, .result_rows = 8192, .work_rows = 16384, .relations = 4, .expr_nodes = 1024 });
/// A workspace too small for the keyed rows of a 1200-row table.
const Small = sql.Database(.{ .tables = 7, .columns = 3, .rows_per_table = 1300, .text_bytes = 16, .work_rows = 128, .result_rows = 256, .relations = 4 });

var db: DB = .{};
var r: DB.Result = .{};
var small: Small = .{};
var small_result: Small.Result = .{};
var checks: usize = 0;
var phase: []const u8 = "setup";

fn check(ok: bool) !void {
    checks += 1;
    if (!ok) {
        std.debug.print("decorrelate assertion {d} failed in {s}\n", .{ checks, phase });
        return error.DecorrelateContractFailed;
    }
}

fn run(source: []const u8) !void {
    db.workspace.query.stream_stats = .{};
    db.execute(source, &r) catch |err| {
        const s = db.workspace.query.stream_stats;
        std.debug.print("{s}: {s} (written_only {}, keyed builds {d} probes {d} rescans {d}, memo builds {d})\n", .{ source, @errorName(err), db.workspace.query.written_only, s.decor_builds, s.decor_probes, s.decor_rescans, s.memo_builds });
        return err;
    };
}

/// Runs `source` and returns the work units it was charged.
fn worked(source: []const u8) !u64 {
    var control: sql.ExecutionControl = .{};
    db.session.control = &control;
    defer db.session.control = null;
    try run(source);
    return control.used;
}

/// Order-sensitive FNV-1a over every formatted cell of the result.
fn sequence() !u64 {
    var code: u64 = 0xcbf29ce484222325;
    var buffer: [DB.Io.format_bytes]u8 = undefined;
    for (r.rows[0..r.row_count]) |*row| {
        for (row.cells[0..r.column_count]) |*cell| {
            const text = if (cell.* == .null_value) "\x00N" else try DB.Io.format(cell, false, &db.session, &buffer);
            for (text) |byte| code = (code ^ byte) *% 0x100000001b3;
            code = (code ^ 0x1f) *% 0x100000001b3;
        }
        code = (code ^ 0x1e) *% 0x100000001b3;
    }
    return code;
}

fn integer(row: usize, column: usize) i64 {
    const cell = r.rows[row].cells[column];
    return switch (cell) {
        .integer => |v| v,
        .numeric => blk: {
            var buffer: [DB.Io.format_bytes]u8 = undefined;
            const text = DB.Io.format(&r.rows[row].cells[column], false, &db.session, &buffer) catch break :blk -999;
            break :blk std.fmt.parseInt(i64, text, 10) catch -999;
        },
        else => -998,
    };
}

/// The bag fingerprint native PostgreSQL computes for the same query.
fn fingerprint(query: []const u8, out: *[3]i64) !void {
    var buffer: [4096]u8 = undefined;
    const wrapped = try std.fmt.bufPrint(&buffer, "SELECT count(*), coalesce(sum(h), 0), coalesce(sum(h * h % 1000003), 0) FROM (SELECT coalesce(x, -1)::bigint * 4096 + coalesce(y, -1) AS h FROM ({s}) AS q(x, y)) z", .{query});
    try run(wrapped);
    try check(r.row_count == 1);
    for (0..3) |i| out[i] = integer(0, i);
}

fn stats() @TypeOf(db.workspace.query.stream_stats) {
    return db.workspace.query.stream_stats;
}

/// How the correlated blocks of a case run.
const Path = enum {
    /// Decorrelated: one keyed run per block, one probe per outer row.
    keyed,
    /// Once per distinct value of the enclosing columns (key memo).
    memo,
    /// As written per distinct key, through an index on the key.
    index,
    /// A range correlation: sorted once, a binary search per outer row.
    range,
};

fn tookPath(path: Path, blocks: usize) bool {
    const s = stats();
    return switch (path) {
        .keyed => s.decor_builds == blocks and s.decor_probes != 0 and s.decor_rescans == 0,
        .memo => s.keyed_hits != 0 and s.decor_builds == 0,
        .index => s.decor_builds == 0 and s.keyed_hits != 0 and db.workspace.query.read_stats.index_scans != 0,
        .range => s.range_builds == blocks and s.range_probes != 0 and s.decor_builds == 0 and s.keyed_runs == 0,
    };
}

const Case = struct { name: []const u8, path: Path, blocks: usize = 1, query: []const u8, native: [3]i64 };

const setup = [_][]const u8{
    "CREATE TABLE a (id int PRIMARY KEY, k int, t text, g int, n numeric, f float8)",
    "CREATE TABLE b (id int PRIMARY KEY, k bigint, t varchar(20), g int, n numeric, f float8)",
    "CREATE TABLE d (id int PRIMARY KEY, k int, g int)",
    "CREATE TABLE e (id int PRIMARY KEY, k int)",
    "CREATE TABLE m (id int PRIMARY KEY, x int)",
    "INSERT INTO a SELECT i, CASE WHEN i % 11 = 0 THEN NULL ELSE (i * 37) % 97 END, CASE WHEN i % 13 = 0 THEN NULL ELSE 'v' || ((i * 7) % 41) END, i % 10, (i % 9) * 0.5, CASE i % 5 WHEN 0 THEN '-0'::float8 WHEN 1 THEN 'NaN'::float8 ELSE (i % 7)::float8 END FROM generate_series(1, 600) i",
    "INSERT INTO b SELECT i, CASE WHEN i % 17 = 0 THEN NULL ELSE (i * 53) % 101 END, CASE WHEN i % 19 = 0 THEN NULL ELSE 'v' || ((i * 11) % 43) END, i % 7, (i % 9) * 0.50, CASE i % 4 WHEN 0 THEN '0'::float8 WHEN 1 THEN 'NaN'::float8 ELSE (i % 7)::float8 END FROM generate_series(1, 900) i",
    "INSERT INTO d SELECT i, CASE WHEN i % 23 = 0 THEN NULL ELSE (i * 29) % 89 END, i % 10 FROM generate_series(1, 300) i",
    "INSERT INTO m SELECT i, i % 3 FROM generate_series(0, 9) i",
    "CREATE INDEX d_k ON d (k)",
};

const cases = [_]Case{
    .{ .name = "exists", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.k = a.k)", .native = .{ 546, 671603105, 271194628 } },
    .{ .name = "exists star", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT * FROM b WHERE a.k = b.k AND b.g > 4)", .native = .{ 546, 671603105, 271194628 } },
    .{ .name = "not exists", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE NOT EXISTS (SELECT 1 FROM b WHERE b.k = a.k AND b.g > 2)", .native = .{ 54, 66908395, 25483680 } },
    .{ .name = "exists text key", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.t = a.t AND b.g = 1)", .native = .{ 554, 680950199, 273435955 } },
    .{ .name = "exists two keys", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.k = a.k AND b.g = a.g)", .native = .{ 366, 447173711, 179540651 } },
    .{ .name = "exists as value", .path = .keyed, .query = "SELECT a.id, (EXISTS (SELECT 1 FROM b WHERE b.k = a.k AND b.id % 3 = 0))::int FROM a", .native = .{ 600, 738509346, 303867821 } },
    .{ .name = "exists join inside", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM b JOIN m ON m.id = b.g WHERE b.k = a.k AND m.x = 1)", .native = .{ 546, 671603105, 271194628 } },
    .{ .name = "exists comma join inside", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM m, b WHERE m.id = b.g AND b.k = a.k AND m.x = 2)", .native = .{ 546, 671603105, 271194628 } },
    .{ .name = "not exists left join inside", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE NOT EXISTS (SELECT 1 FROM b LEFT JOIN m ON m.id = b.g + 4 WHERE b.k = a.k AND m.id IS NULL)", .native = .{ 76, 93933901, 33859650 } },
    .{ .name = "exists nested in", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.k = a.k AND b.g IN (SELECT id FROM m WHERE x = 1))", .native = .{ 546, 671603105, 271194628 } },
    .{ .name = "exists nested exists", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.k = a.k AND EXISTS (SELECT 1 FROM d WHERE d.g = b.g AND d.id < 5))", .blocks = 2, .native = .{ 546, 671603105, 271194628 } },
    .{ .name = "exists grouped", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.k = a.k GROUP BY b.g HAVING count(*) > 1)", .native = .{ 546, 671603105, 271194628 } },
    .{ .name = "exists aggregate", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE a.g < 3 AND EXISTS (SELECT count(*) FROM b WHERE b.k = a.k)", .native = .{ 180, 220692660, 91712098 } },
    .{ .name = "scalar count", .path = .keyed, .query = "SELECT a.id, (SELECT count(*) FROM b WHERE b.k = a.k AND b.t IS NOT NULL) FROM a", .native = .{ 600, 738513146, 290370275 } },
    .{ .name = "scalar sum", .path = .keyed, .query = "SELECT a.id, (SELECT sum(b.g) FROM b WHERE b.k = a.k) FROM a", .native = .{ 600, 738522463, 309794078 } },
    .{ .name = "scalar min max", .path = .keyed, .query = "SELECT a.id, (SELECT max(b.id) - min(b.id) FROM b WHERE a.k = b.k) FROM a", .native = .{ 600, 738939814, 302892243 } },
    .{ .name = "scalar expression", .path = .keyed, .query = "SELECT a.id, (SELECT count(*) * 10 + coalesce(max(b.g), 7) FROM b WHERE b.k = a.k AND b.g <> 2) FROM a", .native = .{ 600, 738551682, 288242378 } },
    .{ .name = "scalar in where", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE (SELECT count(*) FROM b WHERE b.k = a.k) > 8", .native = .{ 221, 272700389, 110839267 } },
    .{ .name = "scalar compared", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE a.id > (SELECT avg(b.id) FROM b WHERE b.g = a.g)", .native = .{ 105, 225546555, 52057234 } },
    .{ .name = "scalar join inside", .path = .keyed, .query = "SELECT a.id, (SELECT count(*) FROM b JOIN m ON m.id = b.g WHERE b.k = a.k AND m.x = 1) FROM a", .native = .{ 600, 738510124, 296838062 } },
    .{ .name = "scalar two keys", .path = .keyed, .query = "SELECT a.id, (SELECT count(*) FROM b WHERE b.k = a.k AND b.g = a.g) FROM a", .native = .{ 600, 738509261, 306609712 } },
    .{ .name = "scalar grouped", .path = .keyed, .query = "SELECT a.id, (SELECT count(*) FROM b WHERE b.k = a.k AND b.g = 3 GROUP BY b.g) FROM a", .native = .{ 600, 738509371, 304856925 } },
    .{ .name = "scalar distinct aggregate", .path = .keyed, .query = "SELECT a.id, (SELECT count(DISTINCT b.g) FROM b WHERE b.k = a.k) FROM a", .native = .{ 600, 738512463, 296484370 } },
    .{ .name = "scalar filter aggregate", .path = .keyed, .query = "SELECT a.id, (SELECT count(*) FILTER (WHERE b.g > 3) FROM b WHERE b.k = a.k) FROM a", .native = .{ 600, 738510766, 283915238 } },
    .{ .name = "scalar row", .path = .keyed, .query = "SELECT a.id, (SELECT d.g FROM d WHERE d.id = a.id) FROM a", .native = .{ 600, 738509850, 291153937 } },
    .{ .name = "scalar x3", .path = .keyed, .blocks = 3, .query = "SELECT a.id, (SELECT count(*) FROM b WHERE b.k = a.k) + (SELECT count(*) FROM b WHERE b.k = a.k AND b.g = 1) * 100 + (SELECT count(*) FROM d WHERE d.g = a.g) * 10000 FROM a", .native = .{ 600, 918578289, 297221986 } },
    .{ .name = "in", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE a.g IN (SELECT b.g FROM b WHERE b.k = a.k)", .native = .{ 366, 447173711, 179540651 } },
    .{ .name = "not in", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE a.g NOT IN (SELECT b.g FROM b WHERE b.k = a.k)", .native = .{ 234, 291337789, 117137657 } },
    .{ .name = "not in nulls", .path = .keyed, .query = "SELECT a.id, coalesce((a.g NOT IN (SELECT CASE WHEN b.id % 7 = 0 THEN NULL ELSE b.g END FROM b WHERE b.k = a.k))::int, -1) FROM a", .native = .{ 600, 738508640, 297582983 } },
    .{ .name = "in nulls", .path = .keyed, .query = "SELECT a.id, coalesce((a.g IN (SELECT CASE WHEN b.id % 7 = 0 THEN NULL ELSE b.g END FROM b WHERE b.k = a.k))::int, -1) FROM a", .native = .{ 600, 738508891, 295179149 } },
    .{ .name = "null left operand", .path = .keyed, .query = "SELECT a.id, coalesce((a.k NOT IN (SELECT b.g FROM b WHERE b.g = a.g AND b.id > 895))::int, -1) FROM a", .native = .{ 600, 738509338, 309982491 } },
    .{ .name = "any greater", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE a.id > ANY (SELECT b.id FROM b WHERE b.k = a.k)", .native = .{ 494, 663484591, 244996168 } },
    .{ .name = "all greater", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE a.id > ALL (SELECT b.id FROM b WHERE b.k = a.k)", .native = .{ 54, 66908395, 25483680 } },
    .{ .name = "in grouped", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE a.g IN (SELECT count(*) FROM b WHERE b.k = a.k GROUP BY b.g)", .native = .{ 108, 131408034, 52701646 } },
    .{ .name = "outer grouped", .path = .keyed, .query = "SELECT a.g, sum((SELECT count(*) FROM b WHERE b.k = a.k)) FROM a GROUP BY a.g", .native = .{ 10, 188909, 5311457 } },
    .{ .name = "outer join", .path = .keyed, .query = "SELECT a.id, d.id FROM a JOIN d ON d.id = a.id WHERE EXISTS (SELECT 1 FROM b WHERE b.k = d.k AND b.g = a.g)", .native = .{ 192, 116698948, 96179612 } },
    .{ .name = "grandparent key", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM d WHERE d.g = a.g AND d.id < 40 AND EXISTS (SELECT 1 FROM b WHERE b.k = a.k AND b.g = d.g))", .native = .{ 366, 447173711, 179540651 } },
    .{ .name = "lateral count", .path = .keyed, .query = "SELECT a.id, c.n FROM a, LATERAL (SELECT count(*) AS n FROM b WHERE b.k = a.k) c WHERE a.id <= 300", .native = .{ 300, 184936694, 146862619 } },
    .{ .name = "lateral rows", .path = .keyed, .query = "SELECT a.id, c.id FROM a, LATERAL (SELECT b.id FROM b WHERE b.k = a.k AND b.g = 1) c", .native = .{ 649, 797950831, 323715990 } },
    .{ .name = "left lateral", .path = .keyed, .query = "SELECT a.id, c.id FROM a LEFT JOIN LATERAL (SELECT b.id FROM b WHERE b.k = a.k AND b.g = 1) c ON c.id % 2 = 0 WHERE a.g < 5", .native = .{ 300, 367479106, 143735123 } },
    .{ .name = "lateral join inside", .path = .keyed, .query = "SELECT a.id, c.s FROM a CROSS JOIN LATERAL (SELECT sum(m.x) AS s FROM b JOIN m ON m.id = b.g WHERE b.k = a.k) c", .native = .{ 600, 738512692, 296198546 } },
    .{ .name = "range count", .path = .range, .query = "SELECT a.id, (SELECT count(*) FROM b WHERE b.g < a.g) FROM a", .native = .{ 600, 738832920, 294383810 } },
    .{ .name = "memo expression key", .path = .memo, .query = "SELECT a.id, (SELECT count(*) FROM b WHERE b.g = a.g + 1) FROM a", .native = .{ 600, 738555120, 302782486 } },
    .{ .name = "memo limit", .path = .memo, .query = "SELECT a.id, (SELECT b.id FROM b WHERE b.g = a.g ORDER BY b.id DESC LIMIT 1) FROM a", .native = .{ 600, 738885360, 305338411 } },
    .{ .name = "memo exists or", .path = .memo, .query = "SELECT a.id, a.g FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.g = a.g OR b.id = a.g)", .native = .{ 600, 738511500, 296678308 } },
    .{ .name = "memo target", .path = .memo, .query = "SELECT a.id, (SELECT a.g * 2 + count(*) FROM b WHERE b.g = a.g) FROM a", .native = .{ 600, 738568200, 302740488 } },
    .{ .name = "memo having", .path = .memo, .query = "SELECT a.id, (SELECT count(*) FROM b WHERE b.g = a.g HAVING count(*) < 129) FROM a", .native = .{ 600, 738531600, 301132681 } },
    .{ .name = "index key", .path = .index, .query = "SELECT a.id, (SELECT count(*) FROM d WHERE d.k = a.k) FROM a", .native = .{ 600, 738510419, 299772385 } },
    .{ .name = "empty inner", .path = .keyed, .query = "SELECT a.id, (SELECT count(*) FROM e WHERE e.k = a.k) FROM a", .native = .{ 600, 738508800, 296670003 } },
    .{ .name = "empty inner exists", .path = .keyed, .query = "SELECT a.id, a.g FROM a WHERE NOT EXISTS (SELECT 1 FROM e WHERE e.k = a.k)", .native = .{ 600, 738511500, 296678308 } },
};

fn rejects(source: []const u8, wanted: anyerror) !void {
    if (db.execute(source, &r)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.DecorrelateContractFailed;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        try check(err == wanted);
    }
}

/// A keyed run reads rows no outer row asks for: only the written form
/// decides whether a row fails the statement.
fn errors() !void {
    phase = "errors";
    for ([_]bool{ false, true }) |written| {
        db.workspace.query.written_only = written;
        // More than one row for a key that an outer row asks for.
        try rejects("SELECT a.id, (SELECT b.g FROM b WHERE b.k = a.k) FROM a", error.CardinalityViolation);
        // Keys with several rows exist, but no outer row asks for them.
        try run("SELECT a.id, (SELECT b.g FROM b WHERE b.k = a.k AND b.id < 3) FROM a WHERE a.id < 40");
        try check(r.row_count == 39);
        // A row that fails belongs to a key some outer row asks for.
        try rejects("SELECT a.id, (SELECT sum(100 / (b.g - 3)) FROM b WHERE b.k = a.k) FROM a", error.DivisionByZero);
        try rejects("SELECT a.id FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.k = a.k AND 10 / (b.g - 3) > 0)", error.DivisionByZero);
        // The failing row (b.id = 1, key 53) belongs to a key no outer
        // row of this statement asks for.
        try run("SELECT count(*) FROM a WHERE a.k NOT IN (53)");
        const asked: usize = @intCast(r.rows[0].cells[0].integer);
        try run("SELECT a.id, (SELECT sum(100 / (b.id - 1)) FROM b WHERE b.k = a.k) FROM a WHERE a.k NOT IN (53) ORDER BY a.id");
        try check(asked > 500 and r.row_count == asked);
        try rejects("SELECT a.id, (SELECT sum(100 / (b.id - 1)) FROM b WHERE b.k = a.k) FROM a", error.DivisionByZero);
    }
    db.workspace.query.written_only = false;
    try run("SELECT a.id, (SELECT sum(100 / (b.id - 1)) FROM b WHERE b.k = a.k) FROM a WHERE a.k NOT IN (53) ORDER BY a.id");
    // The keyed run failed on b.id = 1; the written form answered.
    try check(stats().decor_builds == 0 and stats().decor_rescans != 0);
}

/// Data-modifying statements run correlated blocks as written.
fn dml() !void {
    phase = "dml";
    try run("CREATE TABLE u (id int PRIMARY KEY, k int, n int)");
    try run("INSERT INTO u SELECT id, k, 0 FROM a");
    try run("UPDATE u SET n = (SELECT count(*) FROM b WHERE b.k = u.k)");
    try check(r.affected_rows == 600);
    try run("SELECT count(*), sum(n) FROM u");
    const total = r.rows[0].cells[1].integer;
    try run("SELECT sum((SELECT count(*) FROM b WHERE b.k = a.k)) FROM a");
    try check(integer(0, 0) == total);
    try run("DELETE FROM u WHERE EXISTS (SELECT 1 FROM b WHERE b.k = u.k AND b.g = 1)");
    const deleted = r.affected_rows;
    try run("SELECT count(*) FROM a WHERE EXISTS (SELECT 1 FROM b WHERE b.k = a.k AND b.g = 1)");
    try check(r.rows[0].cells[0].integer == @as(i64, @intCast(deleted)));
    try run("DROP TABLE u");
}

fn smallRun(source: []const u8) !void {
    small.execute(source, &small_result) catch |err| {
        std.debug.print("(small) {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

/// When neither the keyed rows nor a memo of the table fit the workspace
/// and no index serves the key, a correlated block reads its table whole
/// for each outer row: allowed for Exec.decor_rescans outer rows, then
/// the statement fails with 54000 naming the workspace. An index on the
/// correlation key needs no workspace.
fn capacity() !void {
    phase = "capacity";
    try smallRun("CREATE TABLE s (id int PRIMARY KEY, k int)");
    try smallRun("CREATE TABLE t (id int PRIMARY KEY, k int, v int)");
    try smallRun("INSERT INTO s SELECT i, i FROM generate_series(1, 40) i");
    var buffer: [256]u8 = undefined;
    var low: usize = 1;
    while (low <= 1200) : (low += 100) {
        try smallRun(try std.fmt.bufPrint(&buffer, "INSERT INTO t SELECT i, i % 600, i FROM generate_series({d}, {d}) i", .{ low, low + 99 }));
    }
    // 600 keys of two rows: neither the keyed rows nor the table memo fit,
    // and no index serves the key. The first outer row reads the table;
    // from the second on the block runs for one class of its keys at a
    // time (class mode). Every outer row is served, where the 17th used
    // to fail with 54000.
    for ([_][]const u8{ "SELECT s.id, (SELECT count(*) FROM t WHERE t.k = s.k) FROM s WHERE s.id <= 17", "SELECT s.id, (SELECT count(*) FROM t WHERE t.k = s.k) FROM s" }, [_]usize{ 17, 40 }) |source, rows| {
        small.execute(source, &small_result) catch |err| {
            const failed = small.workspace.query.stream_stats;
            std.debug.print("{s}: {s} after {d} passes, {d} whole reads, {d} probes\n", .{ source, @errorName(err), failed.decor_passes, failed.decor_rescans, failed.decor_probes });
            return err;
        };
        try check(small_result.row_count == rows and small_result.rows[rows - 1].cells[1].integer == 2);
        const seen = small.workspace.query.stream_stats;
        if (seen.decor_rescans != 1 or seen.decor_passes == 0 or seen.decor_passes > 8) std.debug.print("class mode: {d} whole reads, {d} passes\n", .{ seen.decor_rescans, seen.decor_passes });
        try check(seen.decor_builds == 0 and seen.decor_rescans == 1 and seen.decor_passes >= 1 and seen.decor_passes <= 8);
    }
    // Over budget, in passes: 600 outer rows whose keys cover the whole
    // range of the 600 inner keys, met in key order. The block runs once
    // per class of keys, so the work is passes x (the outer rows + the
    // inner table), not outer rows x inner rows (720,000), and the answer
    // is exact: every key but the last has two rows.
    try smallRun("CREATE TABLE w (id int PRIMARY KEY, k int)");
    var first: usize = 1;
    while (first <= 600) : (first += 100) {
        try smallRun(try std.fmt.bufPrint(&buffer, "INSERT INTO w SELECT i, i FROM generate_series({d}, {d}) i", .{ first, first + 99 }));
    }
    {
        var control: sql.ExecutionControl = .{};
        small.session.control = &control;
        defer small.session.control = null;
        try smallRun("SELECT count(*), sum((SELECT count(*) FROM t WHERE t.k = w.k))::bigint FROM w");
        try check(small_result.row_count == 1 and small_result.rows[0].cells[0].integer == 600);
        const seen = small.workspace.query.stream_stats;
        const passes = seen.decor_passes;
        if (passes < 4 or passes > 96 or control.used > passes * (600 + 1200) * 8 or control.used >= 720000 / 2) std.debug.print("in passes: {d} passes, work {d}, {d} whole reads\n", .{ passes, control.used, seen.decor_rescans });
        try check(seen.decor_builds == 0 and passes >= 4 and passes <= 96 and seen.decor_rescans == 1);
        try check(control.used <= passes * (600 + 1200) * 8 and control.used < 720000 / 2);
    }
    try check(small_result.rows[0].cells[1].integer == 1198);
    // Two blocks of one statement in class mode, each in its own room.
    try smallRun("SELECT w.id, (SELECT count(*) FROM t WHERE t.k = w.k), EXISTS (SELECT 1 FROM t WHERE t.k = w.k AND t.v > 600) FROM w WHERE w.id % 15 = 0");
    try check(small_result.row_count == 40);
    for (small_result.rows[0..40], 1..) |row, nth| {
        // Keys 15 .. 585 have two rows, one of them with v > 600; 600 has none.
        try check(row.cells[1].integer == @as(i64, if (nth == 40) 0 else 2) and row.cells[2].boolean == (nth != 40));
    }
    try check(small.workspace.query.stream_stats.decor_passes >= 2);
    // Outer rows in another order than their keys. Under an aggregate the
    // order the outer rows are read in cannot be seen, so the block reads
    // them one class at a time and the subquery still builds each class
    // once: the work stays passes x (outer + inner), where reading them in
    // table order would rebuild the class for nearly every row.
    try smallRun("CREATE TABLE z (id int PRIMARY KEY, k int)");
    first = 1;
    while (first <= 600) : (first += 100) {
        try smallRun(try std.fmt.bufPrint(&buffer, "INSERT INTO z SELECT i, (i * 77) % 600 + 1 FROM generate_series({d}, {d}) i", .{ first, first + 99 }));
    }
    for ([_][]const u8{
        "SELECT count(*), sum((SELECT count(*) FROM t WHERE t.k = z.k))::bigint FROM z",
        "SELECT count(*), sum(z.id)::bigint FROM z WHERE EXISTS (SELECT 1 FROM t WHERE t.k = z.k AND t.v > 600)",
        "SELECT count(*), sum((SELECT count(*) FROM t WHERE t.k = z.k AND t.v > z.id))::bigint FROM z",
    }, [_][2]i64{ .{ 600, 1198 }, .{ 599, 180113 }, .{ 600, -1 } }) |source, listed| {
        // The last answer, counted here: key k is held by rows k and
        // k + 600 of t, whose v is their id.
        var wanted = listed;
        if (wanted[1] < 0) {
            wanted[1] = 0;
            for (1..601) |id| {
                const key = (id * 77) % 600 + 1;
                if (key <= 599) wanted[1] += 1 + @as(i64, @intFromBool(key > id));
            }
        }
        var control: sql.ExecutionControl = .{};
        small.session.control = &control;
        defer small.session.control = null;
        try smallRun(source);
        const seen = small.workspace.query.stream_stats;
        const passes = seen.decor_passes + seen.memo_passes;
        if (small_result.rows[0].cells[0].integer != wanted[0] or small_result.rows[0].cells[1].integer != wanted[1] or seen.class_orders != 1 or passes > 96 or control.used >= 720000 / 2) std.debug.print("{s}: {d} {d}, {d} class orders, {d} passes, work {d}\n", .{ source, small_result.rows[0].cells[0].integer, small_result.rows[0].cells[1].integer, seen.class_orders, passes, control.used });
        try check(small_result.row_count == 1 and small_result.rows[0].cells[0].integer == wanted[0] and small_result.rows[0].cells[1].integer == wanted[1]);
        try check(seen.class_orders == 1 and passes >= 2 and passes <= 96);
        try check(control.used <= passes * (600 + 1200) * 8 and control.used < 720000 / 2);
    }
    // Where the order can be seen (the rows themselves are returned) the
    // block keeps its order and the statement still answers, one run of
    // the subquery per change of class.
    try smallRun("SELECT z.id, (SELECT count(*) FROM t WHERE t.k = z.k) FROM z WHERE z.id <= 30");
    try check(small_result.row_count == 30 and small.workspace.query.stream_stats.class_orders == 0);
    for (small_result.rows[0..30], 1..) |row, nth| try check(row.cells[1].integer == @as(i64, if ((nth * 77) % 600 + 1 == 600) 0 else 2));
    // A correlated block that is not decorrelated (a second condition on
    // the outer row) and whose table memo does not fit: the memo holds the
    // table's rows of one class of keys and is rebuilt, by one scan, when
    // the class changes. Every outer row is served here too (the 17th
    // used to fail with 54000), in passes x the table.
    {
        var control: sql.ExecutionControl = .{};
        small.session.control = &control;
        defer small.session.control = null;
        try smallRun("SELECT count(*), sum((SELECT count(*) FROM t WHERE t.k = w.k AND t.v > w.id))::bigint FROM w");
        // Rows i and i + 600 hold key i; v is the row's id, so the second
        // has v > w.id for every key below 600, and key 600 has no row.
        try check(small_result.row_count == 1 and small_result.rows[0].cells[0].integer == 600 and small_result.rows[0].cells[1].integer == 599);
        const seen = small.workspace.query.stream_stats;
        if (seen.memo_passes < 2 or seen.memo_passes > 96 or control.used > seen.memo_passes * 1200 * 6) std.debug.print("memo in passes: {d} passes, work {d}, {d} whole reads\n", .{ seen.memo_passes, control.used, seen.decor_rescans });
        try check(seen.memo_builds == 0 and seen.memo_passes >= 2 and seen.memo_passes <= 96);
        try check(control.used <= seen.memo_passes * 1200 * 6 and control.used < 720000 / 2);
    }
    // One rung up: 350 keys of two rows. Their keyed rows do not fit, the
    // table's rows hashed by key do (the table memo): every outer row
    // probes them and none reads the table whole, so all 40 are served.
    try smallRun("CREATE TABLE u (id int PRIMARY KEY, k int, v int)");
    low = 1;
    while (low <= 700) : (low += 100) {
        try smallRun(try std.fmt.bufPrint(&buffer, "INSERT INTO u SELECT i, i % 350, i FROM generate_series({d}, {d}) i", .{ low, low + 99 }));
    }
    try smallRun("SELECT s.id, (SELECT count(*) FROM u WHERE u.k = s.k) FROM s");
    try check(small_result.row_count == 40 and small_result.rows[39].cells[1].integer == 2);
    {
        const rung = small.workspace.query.stream_stats;
        if (rung.decor_builds != 0 or rung.memo_builds != 1 or rung.memo_probes != 40) std.debug.print("table memo rung: {d} keyed builds, {d} memo builds, {d} probes, {d} rescans\n", .{ rung.decor_builds, rung.memo_builds, rung.memo_probes, rung.decor_rescans });
        // (40 runs of the written form, each one probe of the memo: more
        // than the 16 that may read the table whole.)
        try check(rung.decor_builds == 0 and rung.memo_builds == 1 and rung.memo_probes == 40 and rung.decor_rescans == 40);
    }
    try smallRun("CREATE INDEX t_k ON t (k)");
    try smallRun("SELECT s.id, (SELECT count(*) FROM t WHERE t.k = s.k) FROM s");
    try check(small_result.row_count == 40 and small_result.rows[39].cells[1].integer == 2);
    try check(small.workspace.query.stream_stats.decor_rescans == 0);
}

/// `shape` with every `{d}` replaced by `scale` (one digit).
fn scaled(buffer: []u8, shape: []const u8, scale: usize) []const u8 {
    var len: usize = 0;
    var at: usize = 0;
    while (at < shape.len) {
        if (at + 3 <= shape.len and shape[at] == '{' and shape[at + 1] == 'd' and shape[at + 2] == '}') {
            buffer[len] = @intCast('0' + scale);
            len += 1;
            at += 3;
            continue;
        }
        buffer[len] = shape[at];
        len += 1;
        at += 1;
    }
    return buffer[0..len];
}

/// Work grows with the tables, not with their product: each shape runs
/// over tables of n and 4n rows (outer and inner both grow 4x), planned
/// and as written. Planned work grows about 4x. The written form of the
/// shapes marked `product` reads its whole input for every outer row and
/// grows 16x (the others had a table memo before the planner lane, which
/// the oracle keeps): that is the cost the plan removes.
const Shape = struct { sql: []const u8, product: bool = false };

fn complexity() !void {
    phase = "complexity";
    const shapes = [_]Shape{
        .{ .sql = "SELECT count(*) FROM o{d} o WHERE EXISTS (SELECT 1 FROM i{d} i WHERE i.k = o.id AND i.v > 2)" },
        .{ .sql = "SELECT count(*) FROM o{d} o WHERE NOT EXISTS (SELECT 1 FROM i{d} i WHERE i.k = o.id AND i.v > 2)" },
        .{ .sql = "SELECT sum((SELECT count(*) FROM i{d} i WHERE i.k = o.id)) FROM o{d} o" },
        .{ .sql = "SELECT count(*) FROM o{d} o WHERE (SELECT sum(i.v * 2 + i.g) FROM i{d} i WHERE i.k = o.id) > 20" },
        .{ .sql = "SELECT count(*) FROM o{d} o WHERE o.g IN (SELECT i.g FROM i{d} i WHERE i.k = o.id)" },
        .{ .sql = "SELECT count(*) FROM o{d} o WHERE o.g NOT IN (SELECT i.g FROM i{d} i WHERE i.k = o.id)" },
        .{ .sql = "SELECT count(*) FROM o{d} o WHERE EXISTS (SELECT 1 FROM i{d} i JOIN m ON m.id = i.g WHERE i.k = o.id AND m.x = 1)", .product = true },
        .{ .sql = "SELECT count(*) FROM o{d} o WHERE (SELECT count(*) FROM i{d} i JOIN m ON m.id = i.g WHERE i.k = o.id AND m.x = 1) > 1", .product = true },
        .{ .sql = "SELECT count(*) FROM o{d} o WHERE EXISTS (SELECT 1 FROM i{d} i WHERE i.k = o.id AND i.g IN (SELECT id FROM m WHERE x = 1))", .product = true },
        .{ .sql = "SELECT count(*) FROM i{d} i WHERE i.v > (SELECT avg(j.v) FROM i{d} j WHERE j.g = i.g)", .product = true },
        .{ .sql = "SELECT count(*), sum(c.n) FROM o{d} o, LATERAL (SELECT count(*) AS n FROM i{d} i WHERE i.k = o.id) c" },
        .{ .sql = "SELECT count(*), sum(c.n) FROM o{d} o, LATERAL (SELECT count(*) AS n FROM i{d} i JOIN m ON m.id = i.g WHERE i.k = o.id) c", .product = true },
        .{ .sql = "SELECT count(*) FROM i{d} i WHERE (SELECT count(*) FROM o{d} o WHERE o.g < i.g) > 3", .product = true },
    };
    var buffer: [512]u8 = undefined;
    for ([_]usize{ 1, 4 }) |scale| {
        try run(try std.fmt.bufPrint(&buffer, "CREATE TABLE o{d} (id int PRIMARY KEY, g int)", .{scale}));
        try run(try std.fmt.bufPrint(&buffer, "CREATE TABLE i{d} (id int PRIMARY KEY, k int, g int, v int)", .{scale}));
        try run(try std.fmt.bufPrint(&buffer, "INSERT INTO o{d} SELECT n, n % 7 FROM generate_series(1, {d}) n", .{ scale, 200 * scale }));
        try run(try std.fmt.bufPrint(&buffer, "INSERT INTO i{d} SELECT n, (n * 7) % {d} + 1, n % 10, n % 13 FROM generate_series(1, {d}) n", .{ scale, 250 * scale, 800 * scale }));
    }
    for (shapes) |shape| {
        phase = shape.sql;
        var planned: [2]u64 = undefined;
        var written: [2]u64 = undefined;
        for ([_]usize{ 1, 4 }, 0..) |scale, which| {
            const source = scaled(&buffer, shape.sql, scale);
            db.workspace.query.written_only = false;
            planned[which] = try worked(source);
            const rows = r.row_count;
            const seen = try sequence();
            db.workspace.query.written_only = true;
            written[which] = try worked(source);
            try check(r.row_count == rows and try sequence() == seen);
        }
        db.workspace.query.written_only = false;
        if (verbose) std.debug.print("{s}\tplanned {d} -> {d}\twritten {d} -> {d}\n", .{ shape.sql, planned[0], planned[1], written[0], written[1] });
        // Near-linear: 4x the rows cost at most 6x the work.
        if (planned[1] > planned[0] * 6) std.debug.print("{s}: planned work {d} -> {d}\n", .{ shape.sql, planned[0], planned[1] });
        try check(planned[1] <= planned[0] * 6);
        // Never much more than the table memo the written form may use.
        try check(planned[1] <= written[1] * 2);
        if (!shape.product) continue;
        // What the plan removes: the written form grows with the product.
        if (written[1] < written[0] * 10) std.debug.print("{s}: written work {d} -> {d}\n", .{ shape.sql, written[0], written[1] });
        try check(written[1] >= written[0] * 10);
        try check(planned[1] * 4 < written[1]);
    }
    // A range correlation. `inner column op outer column`, op an ordering
    // comparison, as the block's one reference to its outer row: the
    // inner rows are sorted by that column once and COUNT, SUM, AVG, MIN
    // and MAX are read from running states at a position found by binary
    // search (EXISTS from the smallest or the largest key). Every outer
    // row brings a key of its own here, so the written form and the
    // per-key memo cost the product of the two tables: 4x the rows cost
    // 16x. The sorted form costs outer x log(inner): about 4x.
    phase = "range correlation";
    try run("CREATE TABLE rn (id int PRIMARY KEY, k int, v int)");
    try run("CREATE TABLE ro (id int PRIMARY KEY, x int)");
    try run("INSERT INTO rn SELECT n, CASE WHEN n % 9 = 0 THEN NULL ELSE (n * 37) % 101 END, CASE WHEN n % 5 = 0 THEN NULL ELSE n % 17 - 8 END FROM generate_series(1, 300) n");
    try run("INSERT INTO ro SELECT n, CASE WHEN n % 13 = 0 THEN NULL ELSE n * 3 - 20 END FROM generate_series(1, 60) n");
    const answers = [_][]const u8{
        "SELECT o.id, (SELECT count(*) FROM rn i WHERE i.k < o.x) FROM ro o ORDER BY o.id",
        "SELECT o.id, (SELECT count(i.v) FROM rn i WHERE i.k <= o.x AND i.id > 20) FROM ro o ORDER BY o.id",
        "SELECT o.id, (SELECT sum(i.v) FROM rn i WHERE i.k > o.x), (SELECT avg(i.v) FROM rn i WHERE o.x <= i.k) FROM ro o ORDER BY o.id",
        "SELECT o.id, (SELECT min(i.v) FROM rn i WHERE i.k >= o.x), (SELECT max(i.id) FROM rn i WHERE o.x > i.k) FROM ro o ORDER BY o.id",
        "SELECT o.id, (SELECT count(*) * 2 + coalesce(max(i.v), 0) FROM rn i WHERE i.k < o.x HAVING count(*) > 5) FROM ro o ORDER BY o.id",
        "SELECT o.id FROM ro o WHERE EXISTS (SELECT 1 FROM rn i WHERE i.k < o.x) ORDER BY o.id",
        "SELECT o.id FROM ro o WHERE NOT EXISTS (SELECT 1 FROM rn i WHERE i.k >= o.x AND i.v > 3) ORDER BY o.id",
        "SELECT o.id FROM ro o WHERE EXISTS (SELECT 1 FROM rn i WHERE o.x < i.k) AND NOT EXISTS (SELECT 1 FROM rn i WHERE i.k <= o.x AND i.id > 290) ORDER BY o.id",
        "SELECT count(*) FROM ro o WHERE (SELECT count(*) FROM rn i JOIN m ON m.id = i.id % 10 WHERE i.k < o.x AND m.x = 1) > 10",
        "SELECT o.id, (SELECT count(*) FROM rn i WHERE i.k < o.x AND i.id < 0) FROM ro o ORDER BY o.id",
    };
    for (answers) |source| {
        db.workspace.query.written_only = false;
        try run(source);
        const rows = r.row_count;
        const seen = try sequence();
        const built = db.workspace.query.stream_stats.range_builds;
        db.workspace.query.written_only = true;
        try run(source);
        db.workspace.query.written_only = false;
        if (r.row_count != rows or try sequence() != seen or built == 0) std.debug.print("{s}: {d} rows planned, {d} written, {d} range builds\n", .{ source, rows, r.row_count, built });
        try check(r.row_count == rows and try sequence() == seen and built != 0);
    }
    const Ranged = struct { sql: []const u8, sorted: bool };
    const ranged = [_]Ranged{
        .{ .sorted = true, .sql = "SELECT count(*) FROM o{d} o WHERE (SELECT count(*) FROM i{d} i WHERE i.k < o.id) > 3" },
        .{ .sorted = true, .sql = "SELECT sum((SELECT sum(i.v) FROM i{d} i WHERE i.k >= o.id AND i.g < 8)) FROM o{d} o" },
        .{ .sorted = true, .sql = "SELECT count(*) FROM o{d} o WHERE EXISTS (SELECT 1 FROM i{d} i WHERE i.k > o.id AND i.v = 12)" },
        // The rest keeps the per-key memo: the known class that is not
        // linear, as the written form is (keys that grow with the table).
        .{ .sorted = false, .sql = "SELECT count(*) FROM o{d} o WHERE (SELECT count(DISTINCT i.g) FROM i{d} i WHERE i.k < o.id) > 3" },
        .{ .sorted = false, .sql = "SELECT count(*) FROM o{d} o WHERE (SELECT count(*) FROM i{d} i WHERE i.k < o.id + o.g) > 3" },
    };
    for (ranged) |shape| {
        phase = shape.sql;
        var planned: [2]u64 = undefined;
        var written: [2]u64 = undefined;
        for ([_]usize{ 1, 4 }, 0..) |scale, which| {
            const source = scaled(&buffer, shape.sql, scale);
            db.workspace.query.written_only = false;
            planned[which] = try worked(source);
            const seen = try sequence();
            try check((db.workspace.query.stream_stats.range_builds != 0) == shape.sorted);
            db.workspace.query.written_only = true;
            written[which] = try worked(source);
            try check(try sequence() == seen);
        }
        db.workspace.query.written_only = false;
        if (verbose) std.debug.print("{s}\tplanned {d} -> {d}\twritten {d} -> {d}\n", .{ shape.sql, planned[0], planned[1], written[0], written[1] });
        const linear = planned[1] <= planned[0] * 6;
        const product = planned[1] >= planned[0] * 12 and planned[1] <= planned[0] * 20;
        if (linear != shape.sorted or (!shape.sorted and !product)) std.debug.print("{s}: planned work {d} -> {d}\n", .{ shape.sql, planned[0], planned[1] });
        try check(if (shape.sorted) linear else product);
        // The written form grows with the product either way.
        try check(written[1] >= written[0] * 10);
        // Never more than the written form (one run per outer row), and
        // far less when sorted.
        try check(planned[1] <= written[1] + written[1] / 10);
        if (shape.sorted) try check(planned[1] * 8 < written[1]);
    }
}

var verbose = false;

/// `capture` as the first argument prints each case's fingerprint and the
/// work figures instead of comparing them (Windows hands over one UTF-16
/// command line).
fn capturing(init: std.process.Init) bool {
    const vector = init.minimal.args.vector;
    if (@import("builtin").os.tag != .windows) return vector.len > 1;
    const word = "capture";
    if (vector.len < word.len) return false;
    var at: usize = 0;
    while (at + word.len <= vector.len) : (at += 1) {
        var same = true;
        for (word, 0..) |byte, index| same = same and vector[at + index] == byte;
        if (same) return true;
    }
    return false;
}

pub fn main(init: std.process.Init) !void {
    for (setup) |statement| try run(statement);
    const capture = capturing(init);
    verbose = capture;
    for (cases) |case| {
        phase = case.name;
        db.workspace.query.written_only = false;
        try run(case.query);
        const rows = r.row_count;
        const seen = try sequence();
        if (!tookPath(case.path, case.blocks)) std.debug.print("{s}: expected path {s} (builds {d} probes {d} rescans {d} memo hits {d})\n", .{ case.name, @tagName(case.path), stats().decor_builds, stats().decor_probes, stats().decor_rescans, stats().keyed_hits });
        try check(tookPath(case.path, case.blocks));
        db.workspace.query.written_only = true;
        try run(case.query);
        try check(stats().decor_builds == 0 and stats().keyed_hits == 0);
        if (r.row_count != rows or try sequence() != seen) std.debug.print("{s}: the written form differs ({d} vs {d} rows)\n", .{ case.name, rows, r.row_count });
        try check(r.row_count == rows and try sequence() == seen);
        db.workspace.query.written_only = false;
        var native: [3]i64 = undefined;
        try fingerprint(case.query, &native);
        if (capture) {
            std.debug.print("{s}\t{d}\t{d}\t{d}\n", .{ case.name, native[0], native[1], native[2] });
            continue;
        }
        if (!std.mem.eql(i64, &native, &case.native)) std.debug.print("{s}: native {d} {d} {d}, got {d} {d} {d}\n", .{ case.name, case.native[0], case.native[1], case.native[2], native[0], native[1], native[2] });
        try check(std.mem.eql(i64, &native, &case.native));
    }
    try errors();
    try dml();
    try complexity();
    try capacity();
    var buffer: [128]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"sql-decorrelate\",\"pass\":true,\"assertions\":{d}}}\n", .{checks});
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
