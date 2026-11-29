//! Planner lane, equivalent forms (docs/SQL_PLANNER_FORMS.md): two ways of
//! writing one query must bind to one plan, or at least cost what the
//! better one costs. This is a metamorphic contract: a table of query
//! pairs, each run over tables of n and 4n rows, asserting
//!
//! - equal results (as sequences where the order is defined, as bags
//!   otherwise);
//! - work units charged to the statement's ExecutionControl within a small
//!   factor of each other, at both sizes;
//! - for pairs that must bind to the same plan, the same access path: the
//!   read and stream statistics that say which operators ran are equal.
//!
//! Work units count rows an operator visits, so they separate a key probe
//! from a scan but not a typed scan from the row-at-a-time one; the path
//! statistics do. A regression in a canonical form fails here, not in a
//! benchmark. The storage is external with compact scans, summaries and
//! the factorized and typed group operators enabled, as a server has them.
const std = @import("std");
const sql = @import("sql");

const config: sql.Config = .{
    .external_storage = true,
    .external_workspace = true,
    .compact_integral_scans = true,
    .block_presence_filters = true,
    .factorized_aggregates = true,
    .typed_grouped_aggregates = true,
    .dimension_group_ids = true,
    .dimension_distinct_groups = true,
    .summary_groups = 16,
    .tables = 6,
    .columns = 8,
    .rows_per_table = 4,
    .work_rows = 16384,
    .result_rows = 4096,
    .tx_writes = 16384,
    .text_bytes = 32,
    .integer_bits = 32,
    .nulls_first_ascending = false,
    .relations = 4,
    .expr_nodes = 1024,
};
const DB = sql.Database(config);

// Slots in creation order: f1, f4, d1, d4, m, spare.
const budgets: [6]DB.TableBudget = .{
    .{ .rows = 2048, .versions = 4096 },
    .{ .rows = 8192, .versions = 16384 },
    .{ .rows = 128, .versions = 256 },
    .{ .rows = 512, .versions = 1024 },
    .{ .rows = 16, .versions = 32 },
    .{ .rows = 16, .versions = 32 },
};
const refs = 16384 * 4 * 8;
const bytes = DB.backingBytesFor(budgets, refs) catch unreachable;
var memory: [bytes]u8 align(64) = undefined;
const workspace_bytes = DB.queryWorkspaceBytes(config.work_rows) catch unreachable;
var workspace: [workspace_bytes]u8 align(64) = undefined;
var db: DB = .{};

// A second database with the rows of f4 and d4 and a query workspace far
// smaller than them: 256 work rows (4096 cells) and 4096 references for
// 8000 rows. A statement that answers there cannot have held its input.
const tight_work_rows = 256;
const tight_refs = 4096;
const tight_budgets: [6]DB.TableBudget = .{
    .{ .rows = 8192, .versions = 16384 },
    .{ .rows = 512, .versions = 1024 },
    .{ .rows = 16, .versions = 32 },
    .{ .rows = 16, .versions = 32 },
    .{ .rows = 16, .versions = 32 },
    .{ .rows = 16, .versions = 32 },
};
const tight_bytes = DB.backingBytesFor(tight_budgets, tight_refs) catch unreachable;
var tight_memory: [tight_bytes]u8 align(64) = undefined;
const tight_workspace_bytes = DB.queryWorkspaceBytes(tight_work_rows) catch unreachable;
var tight_workspace: [tight_workspace_bytes]u8 align(64) = undefined;
var tight: DB = .{};
/// The database `execute` and `run` address.
var active: *DB = &db;
var r: DB.Result = .{};
var checks: usize = 0;
var phase: []const u8 = "setup";
var verbose = false;
var quiet = false;

fn check(ok: bool) !void {
    checks += 1;
    if (!ok) {
        std.debug.print("equivalent forms assertion {d} failed in {s}\n", .{ checks, phase });
        return error.EquivalentFormsContractFailed;
    }
}

/// Which operators ran: equal for two statements bound to one plan.
const Path = struct {
    filter_scans: usize,
    topk_scans: usize,
    key_probes: usize,
    index_scans: usize,
    summary_plans: usize,
    dense_plans: usize,
    compact_plans: usize,
    factor_plans: usize,
    typed_group_plans: usize,
    dimension_group_plans: usize,
    joined_projection_plans: usize,
    hash_joins: usize,
    hashed_in_lists: usize,
    keyed_blocks: usize,

    fn same(a: Path, b: Path) bool {
        return std.meta.eql(a, b);
    }
};

const Run = struct { work: u64, rows: usize, sequence: u64, bag: u64, path: Path };

fn execute(source: []const u8) !void {
    active.execute(source, &r) catch |err| {
        if (!quiet) std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

/// A hash of result rows first .. first + count, in order.
fn sequenceOf(first: usize, count: usize) !u64 {
    var sequence: u64 = 0xcbf29ce484222325;
    var buffer: [DB.Io.format_bytes]u8 = undefined;
    for (r.rows[first..][0..count]) |*row| {
        var one: u64 = 0xcbf29ce484222325;
        for (row.cells[0..r.column_count]) |*cell| {
            const text = if (cell.* == .null_value) "\x00N" else try DB.Io.format(cell, false, &active.session, &buffer);
            for (text) |byte| one = (one ^ byte) *% 0x100000001b3;
            one = (one ^ 0x1f) *% 0x100000001b3;
        }
        sequence = (sequence ^ one) *% 0x100000001b3;
    }
    return sequence;
}

fn run(source: []const u8) !Run {
    var control: sql.ExecutionControl = .{};
    active.session.control = &control;
    defer active.session.control = null;
    active.workspace.query.stream_stats = .{};
    active.workspace.query.read_stats = .{};
    try execute(source);
    const s = active.workspace.query.stream_stats;
    const q = active.workspace.query.read_stats;
    var sequence: u64 = 0xcbf29ce484222325;
    var bag: u64 = 0;
    var buffer: [DB.Io.format_bytes]u8 = undefined;
    for (r.rows[0..r.row_count]) |*row| {
        var one: u64 = 0xcbf29ce484222325;
        for (row.cells[0..r.column_count]) |*cell| {
            const text = if (cell.* == .null_value) "\x00N" else try DB.Io.format(cell, false, &active.session, &buffer);
            for (text) |byte| one = (one ^ byte) *% 0x100000001b3;
            one = (one ^ 0x1f) *% 0x100000001b3;
        }
        sequence = (sequence ^ one) *% 0x100000001b3;
        bag +%= one *% 0x9e3779b97f4a7c15;
    }
    return .{
        .work = control.used,
        .rows = r.row_count,
        .sequence = sequence,
        .bag = bag,
        .path = .{
            .filter_scans = q.projected_filter_scans,
            .topk_scans = q.projected_topk_scans,
            .key_probes = q.key_probes,
            .index_scans = q.index_scans,
            .summary_plans = s.summary_plans,
            .dense_plans = s.dense_plans,
            .compact_plans = s.compact_plans,
            .factor_plans = s.factor_plans,
            .typed_group_plans = s.typed_group_plans,
            .dimension_group_plans = s.dimension_group_plans,
            .joined_projection_plans = s.joined_projection_plans,
            .hash_joins = s.hash_joins,
            .hashed_in_lists = s.hashed_in_lists,
            .keyed_blocks = s.decor_builds,
        },
    };
}

/// `shape` with `{f}` and `{d}` replaced by the fact and dimension tables
/// of `scale` (1 or 4).
fn sized(buffer: []u8, shape: []const u8, scale: usize) []const u8 {
    var len: usize = 0;
    var at: usize = 0;
    while (at < shape.len) {
        if (at + 3 <= shape.len and shape[at] == '{' and shape[at + 2] == '}' and (shape[at + 1] == 'f' or shape[at + 1] == 'd')) {
            buffer[len] = shape[at + 1];
            buffer[len + 1] = @intCast('0' + scale);
            len += 2;
            at += 3;
            continue;
        }
        buffer[len] = shape[at];
        len += 1;
        at += 1;
    }
    return buffer[0..len];
}

const Pair = struct {
    name: []const u8,
    /// The reference spelling and the one that must cost the same.
    a: []const u8,
    b: []const u8,
    /// Rows compare in order (both statements define it, or bind alike).
    ordered: bool = true,
    /// Both must run the same operators.
    same_path: bool = true,
    /// b's work may be at most this many percent of a's, and a's of b's.
    percent: u64 = 110,
    /// Only b is bounded: `a` is a rewrite by hand, which b may beat.
    one_sided: bool = false,
};

const pairs = [_]Pair{
    // ---- clauses that change nothing --------------------------------
    .{ .name = "offset 0 top-n", .a = "SELECT id, val FROM {f} ORDER BY val DESC LIMIT 10", .b = "SELECT id, val FROM {f} ORDER BY val DESC LIMIT 10 OFFSET 0" },
    .{ .name = "offset 0 filter", .a = "SELECT id, val FROM {f} WHERE grp = 3 AND val > 900000", .b = "SELECT id, val FROM {f} WHERE grp = 3 AND val > 900000 OFFSET 0" },
    .{ .name = "offset 0 key", .a = "SELECT id, val FROM {f} WHERE id = 77", .b = "SELECT id, val FROM {f} WHERE id = 77 OFFSET 0" },
    .{ .name = "qualified star", .a = "SELECT * FROM {f} WHERE id = 77", .b = "SELECT {f}.* FROM {f} WHERE id = 77" },
    .{ .name = "parenthesized", .a = "SELECT id, val FROM {f} WHERE grp = 3 AND val > 900000", .b = "(SELECT id, val FROM {f} WHERE grp = 3 AND val > 900000)" },
    // ---- predicates -------------------------------------------------
    .{ .name = "or of key equalities", .a = "SELECT id, val FROM {f} WHERE id IN (17, 1234)", .b = "SELECT id, val FROM {f} WHERE id = 17 OR id = 1234" },
    .{ .name = "or of three equalities", .a = "SELECT id, val FROM {f} WHERE id IN (17, 1234, 5)", .b = "SELECT id, val FROM {f} WHERE id = 17 OR id = 1234 OR 5 = id" },
    .{ .name = "or with in list", .a = "SELECT id, val FROM {f} WHERE id IN (17, 1234, 5)", .b = "SELECT id, val FROM {f} WHERE id IN (17, 1234) OR id = 5" },
    .{ .name = "or of equalities counted", .a = "SELECT count(*) FROM {f} WHERE grp IN (1, 3, 5)", .b = "SELECT count(*) FROM {f} WHERE grp = 1 OR grp = 3 OR grp = 5" },
    .{ .name = "between key", .a = "SELECT id, val FROM {f} WHERE id >= 500 AND id <= 509", .b = "SELECT id, val FROM {f} WHERE id BETWEEN 500 AND 509" },
    .{ .name = "between counted", .a = "SELECT count(*) FROM {f} WHERE val >= 100000 AND val <= 200000", .b = "SELECT count(*) FROM {f} WHERE val BETWEEN 100000 AND 200000" },
    .{ .name = "between with filter", .a = "SELECT count(*), sum(val) FROM {f} WHERE grp = 3 AND val >= 100000 AND val <= 200000", .b = "SELECT count(*), sum(val) FROM {f} WHERE grp = 3 AND val BETWEEN 100000 AND 200000" },
    .{ .name = "not between", .a = "SELECT count(*) FROM {f} WHERE val < 100000 OR val > 200000", .b = "SELECT count(*) FROM {f} WHERE val NOT BETWEEN 100000 AND 200000" },
    .{ .name = "not equal", .a = "SELECT count(*) FROM {f} WHERE grp <> 3", .b = "SELECT count(*) FROM {f} WHERE NOT (grp = 3)" },
    .{ .name = "not less", .a = "SELECT count(*) FROM {f} WHERE val >= 500000", .b = "SELECT count(*) FROM {f} WHERE NOT (val < 500000)" },
    .{ .name = "not greater or equal", .a = "SELECT id, val FROM {f} WHERE id < 12", .b = "SELECT id, val FROM {f} WHERE NOT (id >= 12)" },
    .{ .name = "not in list", .a = "SELECT count(*) FROM {f} WHERE grp NOT IN (1, 2)", .b = "SELECT count(*) FROM {f} WHERE NOT (grp IN (1, 2))" },
    .{ .name = "double negation", .a = "SELECT count(*) FROM {f} WHERE grp = 3", .b = "SELECT count(*) FROM {f} WHERE NOT (NOT (grp = 3))" },
    // ---- order the access path already has --------------------------
    .{ .name = "order by stored key", .a = "SELECT id, val FROM {f} WHERE id <= 10", .b = "SELECT id, val FROM {f} WHERE id <= 10 ORDER BY id" },
    .{ .name = "order by stored key filter", .a = "SELECT id, val FROM {f} WHERE grp = 3 AND val > 900000", .b = "SELECT id, val FROM {f} WHERE grp = 3 AND val > 900000 ORDER BY id" },
    // ---- DISTINCT is GROUP BY the select list -------------------------
    // (DISTINCT rows leave in select-list order, as they always have:
    // without an ORDER BY that is one more sort of the distinct rows.)
    .{ .name = "distinct as group by", .a = "SELECT grp FROM {f} GROUP BY grp ORDER BY grp", .b = "SELECT DISTINCT grp FROM {f} ORDER BY grp" },
    .{ .name = "distinct unordered", .a = "SELECT grp FROM {f} GROUP BY grp", .b = "SELECT DISTINCT grp FROM {f}", .ordered = false },
    .{ .name = "distinct two columns", .a = "SELECT grp, k FROM {f} WHERE k <= 20 GROUP BY grp, k ORDER BY grp, k", .b = "SELECT DISTINCT grp, k FROM {f} WHERE k <= 20 ORDER BY grp, k" },
    .{ .name = "distinct filtered", .a = "SELECT k FROM {f} WHERE val > 900000 GROUP BY k ORDER BY k", .b = "SELECT DISTINCT k FROM {f} WHERE val > 900000 ORDER BY k" },
    .{ .name = "distinct limited", .a = "SELECT grp FROM {f} GROUP BY grp ORDER BY grp DESC LIMIT 3", .b = "SELECT DISTINCT grp FROM {f} ORDER BY grp DESC LIMIT 3" },
    .{ .name = "distinct expression", .a = "SELECT grp % 3, k % 2 FROM {f} GROUP BY grp % 3, k % 2 ORDER BY 1, 2", .b = "SELECT DISTINCT grp % 3, k % 2 FROM {f} ORDER BY 1, 2" },
    .{ .name = "distinct counted", .a = "SELECT count(*) FROM (SELECT k FROM {f} GROUP BY k) q", .b = "SELECT count(*) FROM (SELECT DISTINCT k FROM {f}) q", .percent = 125 },
    .{ .name = "distinct over a join", .a = "SELECT d.x FROM {f} f JOIN {d} d ON d.id = f.k GROUP BY d.x ORDER BY d.x", .b = "SELECT DISTINCT d.x FROM {f} f JOIN {d} d ON d.id = f.k ORDER BY d.x" },
    // ---- a bounded ORDER BY by an expression keeps LIMIT rows too ------
    // (its work is the column form's plus one evaluation of the key per
    // row; sorting every row would cost ten times that)
    .{ .name = "sort key expression", .a = "SELECT id, val FROM {f} ORDER BY val DESC, id LIMIT 10", .b = "SELECT id, val FROM {f} ORDER BY val * 2 DESC, id LIMIT 10", .same_path = false, .one_sided = true, .percent = 500 },
    .{ .name = "sort key expression filtered", .a = "SELECT id, val FROM {f} WHERE grp = 3 ORDER BY val DESC, id LIMIT 10", .b = "SELECT id, val FROM {f} WHERE grp = 3 ORDER BY val + 1 DESC, id LIMIT 10", .same_path = false, .one_sided = true, .percent = 500 },
    // ---- joins ------------------------------------------------------
    .{ .name = "key on a joined table", .a = "SELECT count(*), sum(f.val) FROM {f} f WHERE f.id = 7", .b = "SELECT count(*), sum(f.val) FROM {d} d JOIN {f} f ON f.id = d.id WHERE d.id = 7", .same_path = false, .one_sided = true, .percent = 400 },
    .{ .name = "join driven from either side", .a = "SELECT count(*), sum(f.val) FROM {d} d JOIN {f} f ON f.id = d.id WHERE d.x = 7", .b = "SELECT count(*), sum(f.val) FROM {f} f JOIN {d} d ON f.id = d.id WHERE d.x = 7", .same_path = false, .one_sided = true, .percent = 250 },
    .{ .name = "join rows from either side", .a = "SELECT f.id, d.label FROM {d} d JOIN {f} f ON f.id = d.id WHERE d.x = 7", .b = "SELECT f.id, d.label FROM {f} f JOIN {d} d ON d.id = f.id WHERE d.x = 7", .same_path = false, .one_sided = true, .percent = 250 },
    .{ .name = "comma join from either side", .a = "SELECT f.id, d.label FROM {d} d, {f} f WHERE f.id = d.id AND d.x = 7", .b = "SELECT f.id, d.label FROM {f} f, {d} d WHERE f.id = d.id AND d.x = 7", .same_path = false, .one_sided = true, .percent = 250 },
    // ---- subqueries -------------------------------------------------
    .{ .name = "scalar subqueries as with queries", .a = "WITH a AS (SELECT count(*) AS v FROM {f} WHERE grp = 1 AND val > 900000), b AS (SELECT count(*) AS v FROM {f} WHERE grp = 2 AND val > 900000) SELECT a.v, b.v FROM a, b", .b = "SELECT (SELECT count(*) FROM {f} WHERE grp = 1 AND val > 900000), (SELECT count(*) FROM {f} WHERE grp = 2 AND val > 900000)", .same_path = false },
    .{ .name = "exists as in", .a = "SELECT count(*) FROM {d} d WHERE d.id IN (SELECT f.k FROM {f} f WHERE f.val > 900000)", .b = "SELECT count(*) FROM {d} d WHERE EXISTS (SELECT 1 FROM {f} f WHERE f.k = d.id AND f.val > 900000)", .same_path = false, .one_sided = true, .percent = 300 },
    .{ .name = "scalar count as grouped join", .a = "SELECT count(*) FROM (SELECT d.id FROM {d} d JOIN {f} f ON f.k = d.id GROUP BY d.id HAVING count(*) > 3) q", .b = "SELECT count(*) FROM {d} d WHERE (SELECT count(*) FROM {f} f WHERE f.k = d.id) > 3", .same_path = false, .one_sided = true, .percent = 300 },
    .{ .name = "exists with a join inside as a join", .a = "SELECT count(DISTINCT f.k) FROM {f} f JOIN m ON m.id = f.grp JOIN {d} d ON d.id = f.k WHERE m.x = 1", .b = "SELECT count(*) FROM {d} d WHERE EXISTS (SELECT 1 FROM {f} f JOIN m ON m.id = f.grp WHERE f.k = d.id AND m.x = 1)", .same_path = false, .one_sided = true, .percent = 300 },
    .{ .name = "lateral as scalar subquery", .a = "SELECT d.id, (SELECT count(*) FROM {f} f WHERE f.k = d.id) FROM {d} d WHERE d.id <= 5", .b = "SELECT d.id, c.n FROM {d} d, LATERAL (SELECT count(*) AS n FROM {f} f WHERE f.k = d.id) c WHERE d.id <= 5", .same_path = false, .one_sided = true, .percent = 300 },
};

/// A comparison with an uncorrelated scalar subquery runs as the same
/// comparison with the subquery's value written out, plus the subquery.
const Constant = struct { name: []const u8, with: []const u8, alone: []const u8, literal: []const u8 };

const constants = [_]Constant{
    .{ .name = "integer subquery", .with = "SELECT count(*) FROM {f} WHERE val > (SELECT max(val) - 500000 FROM {f})", .alone = "SELECT max(val) - 500000 FROM {f}", .literal = "SELECT count(*) FROM {f} WHERE val > " },
    .{ .name = "integer subquery rows", .with = "SELECT id, val FROM {f} WHERE val >= (SELECT max(val) - 500 FROM {f})", .alone = "SELECT max(val) - 500 FROM {f}", .literal = "SELECT id, val FROM {f} WHERE val >= " },
    .{ .name = "numeric subquery", .with = "SELECT count(*) FROM {f} WHERE val > (SELECT avg(val) FROM {f})", .alone = "SELECT floor(avg(val))::int FROM {f}", .literal = "SELECT count(*) FROM {f} WHERE val > " },
    .{ .name = "numeric subquery on the left", .with = "SELECT count(*) FROM {f} WHERE (SELECT avg(val) FROM {f}) >= val", .alone = "SELECT floor(avg(val))::int FROM {f}", .literal = "SELECT count(*) FROM {f} WHERE val <= " },
    .{ .name = "numeric subquery less", .with = "SELECT count(*) FROM {f} WHERE val < (SELECT avg(val) FROM {f})", .alone = "SELECT ceil(avg(val))::int FROM {f}", .literal = "SELECT count(*) FROM {f} WHERE val < " },
};

/// `part` is `whole` with its first `skip` rows left out.
const Offset = struct { whole: []const u8, part: []const u8, skip: usize, keep: usize };

const offsets = [_]Offset{
    .{ .whole = "SELECT id, val FROM {f} ORDER BY val DESC, id LIMIT 15", .part = "SELECT id, val FROM {f} ORDER BY val DESC, id LIMIT 5 OFFSET 10", .skip = 10, .keep = 5 },
    .{ .whole = "SELECT id, val FROM {f} WHERE grp = 3 ORDER BY val, id LIMIT 40", .part = "SELECT id, val FROM {f} WHERE grp = 3 ORDER BY val, id LIMIT 8 OFFSET 32", .skip = 32, .keep = 8 },
    .{ .whole = "SELECT id, val + grp FROM {f} ORDER BY val + grp DESC, id LIMIT 25", .part = "SELECT id, val + grp FROM {f} ORDER BY val + grp DESC, id LIMIT 5 OFFSET 20", .skip = 20, .keep = 5 },
    .{ .whole = "SELECT name FROM {f} ORDER BY id DESC LIMIT 12", .part = "SELECT name FROM {f} ORDER BY id DESC OFFSET 7 ROWS FETCH NEXT 5 ROWS ONLY", .skip = 7, .keep = 5 },
};

/// Statements whose work is linear in their input.
const linear = [_][]const u8{
    "SELECT DISTINCT grp FROM {f}",
    "SELECT DISTINCT grp FROM {f} ORDER BY grp",
    "SELECT DISTINCT grp, k % 5 FROM {f} WHERE val > 100000",
    "SELECT count(*) FROM (SELECT DISTINCT k FROM {f}) q",
    "SELECT DISTINCT d.x FROM {f} f JOIN {d} d ON d.id = f.k",
    "SELECT id, val FROM {f} ORDER BY val DESC, id LIMIT 5 OFFSET 20",
    "SELECT id, val FROM {f} WHERE grp <> 3 ORDER BY val, id LIMIT 5 OFFSET 100",
    "SELECT id, val FROM {f} ORDER BY val * 2 DESC, id LIMIT 10",
    "SELECT id, val FROM {f} ORDER BY val + grp DESC, id LIMIT 10 OFFSET 30",
};

/// Statements that answer in a workspace smaller than their input.
const bounded_memory = [_][]const u8{
    "SELECT DISTINCT grp FROM {f}",
    "SELECT DISTINCT grp FROM {f} ORDER BY grp DESC LIMIT 3",
    "SELECT DISTINCT grp, k % 5 FROM {f} WHERE val > 100000 ORDER BY 1, 2",
    "SELECT DISTINCT d.x FROM {f} f JOIN {d} d ON d.id = f.k ORDER BY d.x",
    "SELECT id, val FROM {f} ORDER BY val DESC, id LIMIT 5 OFFSET 20",
    "SELECT id, val FROM {f} WHERE grp <> 3 ORDER BY val, id LIMIT 5 OFFSET 100",
    "SELECT id, val FROM {f} ORDER BY val * 2 DESC, id LIMIT 10",
    "SELECT id, val FROM {f} ORDER BY val + grp DESC, id LIMIT 10 OFFSET 30",
};

/// And statements that cannot: their result alone is larger.
const unbounded_memory = [_][]const u8{
    "SELECT count(*) FROM (SELECT DISTINCT id FROM f4) q",
    "SELECT count(*) FROM (SELECT id FROM f4 ORDER BY val) q",
};

fn setup() !void {
    try db.bindMemoryFor(&memory, budgets, refs);
    try db.bindWorkspaceMemory(&workspace, config.work_rows);
    var buffer: [512]u8 = undefined;
    for ([_]usize{ 1, 4 }) |scale| {
        try execute(try std.fmt.bufPrint(&buffer, "CREATE TABLE f{d} (id int PRIMARY KEY, k int NOT NULL, grp int NOT NULL, val int NOT NULL, name text NOT NULL)", .{scale}));
    }
    for ([_]usize{ 1, 4 }) |scale| {
        try execute(try std.fmt.bufPrint(&buffer, "CREATE TABLE d{d} (id int PRIMARY KEY, x int NOT NULL, label text NOT NULL)", .{scale}));
    }
    try execute("CREATE TABLE m (id int PRIMARY KEY, x int NOT NULL)");
    try execute("INSERT INTO m SELECT i, i % 3 FROM generate_series(0, 9) i");
    for ([_]usize{ 1, 4 }) |scale| {
        const rows = 2000 * scale;
        const keys = 100 * scale;
        var low: usize = 1;
        while (low <= rows) : (low += 1000) {
            try execute(try std.fmt.bufPrint(&buffer, "INSERT INTO f{d} SELECT i, ((i::bigint * 7919 + 13) % 1000003) % {d} + 1, i % 10, ((i::bigint * 1103515245 + 12345) % 2147483647) % 1000003, 'row-' || i FROM generate_series({d}, {d}) i", .{ scale, keys, low, low + 999 }));
        }
        try execute(try std.fmt.bufPrint(&buffer, "INSERT INTO d{d} SELECT i, i % 10, 'label-' || i FROM generate_series(1, {d}) i", .{ scale, keys }));
    }
    // The tight database: f4's rows and d4's, loaded a few rows at a time.
    try tight.bindMemoryFor(&tight_memory, tight_budgets, tight_refs);
    try tight.bindWorkspaceMemory(&tight_workspace, tight_work_rows);
    active = &tight;
    defer active = &db;
    try execute("CREATE TABLE f4 (id int PRIMARY KEY, k int NOT NULL, grp int NOT NULL, val int NOT NULL, name text NOT NULL)");
    try execute("CREATE TABLE d4 (id int PRIMARY KEY, x int NOT NULL, label text NOT NULL)");
    var low: usize = 1;
    while (low <= 8000) : (low += 50) {
        try execute(try std.fmt.bufPrint(&buffer, "INSERT INTO f4 SELECT i, ((i::bigint * 7919 + 13) % 1000003) % 400 + 1, i % 10, ((i::bigint * 1103515245 + 12345) % 2147483647) % 1000003, 'row-' || i FROM generate_series({d}, {d}) i", .{ low, low + 49 }));
    }
    low = 1;
    while (low <= 400) : (low += 50) {
        try execute(try std.fmt.bufPrint(&buffer, "INSERT INTO d4 SELECT i, i % 10, 'label-' || i FROM generate_series({d}, {d}) i", .{ low, low + 49 }));
    }
}

fn within(a: u64, b: u64, percent: u64) bool {
    // Binding charges a few units too (more for the general engine's
    // plans): a fixed allowance that does not grow with the tables.
    return a * 100 <= (b + 64) * percent and b * 100 <= (a + 64) * percent;
}

pub fn main(init: std.process.Init) !void {
    verbose = @import("builtin").os.tag != .windows and init.minimal.args.vector.len > 1;
    try setup();
    var first: [512]u8 = undefined;
    var second: [1024]u8 = undefined;
    for (pairs) |pair| {
        phase = pair.name;
        for ([_]usize{ 1, 4 }) |scale| {
            const a = try run(sized(&first, pair.a, scale));
            const b = try run(sized(&second, pair.b, scale));
            if (verbose) std.debug.print("{s}\t{d}\t{d}\t{d}\t{d}\n", .{ pair.name, scale, a.work, b.work, a.rows });
            const equal = a.rows == b.rows and (if (pair.ordered) a.sequence == b.sequence else a.bag == b.bag);
            if (!equal) std.debug.print("{s} (x{d}): results differ ({d} and {d} rows)\n", .{ pair.name, scale, a.rows, b.rows });
            try check(equal);
            const bounded = if (pair.one_sided) b.work * 100 <= (a.work + 64) * pair.percent else within(a.work, b.work, pair.percent);
            if (!bounded) std.debug.print("{s} (x{d}): work {d} and {d}\n", .{ pair.name, scale, a.work, b.work });
            try check(bounded);
            if (pair.same_path and !a.path.same(b.path)) std.debug.print("{s} (x{d}): paths differ: {any} and {any}\n", .{ pair.name, scale, a.path, b.path });
            try check(!pair.same_path or a.path.same(b.path));
        }
    }
    for (constants) |constant| {
        phase = constant.name;
        for ([_]usize{ 1, 4 }) |scale| {
            const alone = try run(sized(&first, constant.alone, scale));
            try check(r.row_count == 1 and r.rows[0].cells[0] == .integer);
            const value = r.rows[0].cells[0].integer;
            const written = try std.fmt.bufPrint(&second, "{s}{d}", .{ sized(&first, constant.literal, scale), value });
            const literal = try run(written);
            const with = try run(sized(&first, constant.with, scale));
            if (verbose) std.debug.print("{s}\t{d}\t{d}\t{d}\t{d}\n", .{ constant.name, scale, literal.work, alone.work, with.work });
            try check(with.rows == literal.rows and with.sequence == literal.sequence);
            // The statement's work is the literal form's plus the
            // subquery's (the avg stands in for floor(avg) or ceil(avg)).
            if (!within(with.work, literal.work + alone.work, 110)) std.debug.print("{s} (x{d}): work {d}, literal {d} + subquery {d}\n", .{ constant.name, scale, with.work, literal.work, alone.work });
            try check(within(with.work, literal.work + alone.work, 110));
            // And it reads the table as the literal form does.
            if (with.path.filter_scans != literal.path.filter_scans or with.path.compact_plans < literal.path.compact_plans or with.path.dense_plans < literal.path.dense_plans) std.debug.print("{s} (x{d}): paths differ: {any} and {any}\n", .{ constant.name, scale, with.path, literal.path });
            try check(with.path.filter_scans == literal.path.filter_scans and with.path.compact_plans >= literal.path.compact_plans and with.path.dense_plans >= literal.path.dense_plans);
        }
    }
    // The same uncorrelated subquery written four times is one block,
    // computed once: the statement costs what one copy costs.
    phase = "repeated subquery";
    for ([_]usize{ 1, 4 }) |scale| {
        const once = try run(sized(&first, "SELECT (SELECT count(*) FROM {f} WHERE grp = 3 AND val > 900000)", scale));
        const count = r.rows[0].cells[0].integer;
        const four = try run(sized(&second, "SELECT (SELECT count(*) FROM {f} WHERE grp = 3 AND val > 900000), (SELECT count(*) FROM {f} WHERE grp = 3 AND val > 900000) + 0, EXISTS (SELECT count(*) FROM {f} WHERE grp = 3 AND val > 900000), (SELECT count(*) FROM {f} WHERE grp = 3 AND val > 900000) * 2", scale));
        try check(four.rows == 1 and r.rows[0].cells[0].integer == count and r.rows[0].cells[1].integer == count and r.rows[0].cells[3].integer == count * 2);
        if (!within(four.work, once.work, 110)) std.debug.print("repeated subquery (x{d}): work {d} once, {d} four times\n", .{ scale, once.work, four.work });
        try check(within(four.work, once.work, 110));
    }
    // OFFSET n LIMIT k returns rows n .. n + k of the same order for the
    // work of LIMIT n + k: the scan keeps n + k rows, not its input.
    phase = "offset";
    for (offsets) |shape| {
        for ([_]usize{ 1, 4 }) |scale| {
            const whole = try run(sized(&first, shape.whole, scale));
            try check(whole.rows == shape.skip + shape.keep);
            const expected = try sequenceOf(shape.skip, shape.keep);
            const part = try run(sized(&second, shape.part, scale));
            if (verbose) std.debug.print("{s}\t{d}\t{d}\t{d}\t{d}\n", .{ shape.part, scale, whole.work, part.work, part.rows });
            try check(part.rows == shape.keep and part.sequence == expected);
            if (!within(part.work, whole.work, 110)) std.debug.print("{s} (x{d}): work {d}, LIMIT n + k {d}\n", .{ shape.part, scale, part.work, whole.work });
            try check(within(part.work, whole.work, 110));
            try check(part.path.same(whole.path));
        }
    }
    // Work grows with the rows read, not faster: 4x the rows, about 4x
    // the work (a sort of every row would add its comparisons' share,
    // a pass per distinct value or per skipped row far more).
    phase = "growth";
    for (linear) |shape| {
        const small = try run(sized(&first, shape, 1));
        const large = try run(sized(&first, shape, 4));
        if (verbose) std.debug.print("{s}\t{d}\t{d}\n", .{ shape, small.work, large.work });
        const bounded = large.work * 100 <= (small.work + 64) * 450;
        if (!bounded) std.debug.print("{s}: work {d} at n, {d} at 4n\n", .{ shape, small.work, large.work });
        try check(bounded);
    }
    // Memory: the same statements over 8000 rows in a workspace of 256
    // work rows return what the roomy database returns. Their state is
    // the distinct values or the OFFSET + LIMIT rows.
    phase = "bounded memory";
    for (bounded_memory) |shape| {
        const roomy = try run(sized(&first, shape, 4));
        active = &tight;
        const narrow = run(sized(&first, shape, 4));
        active = &db;
        const answer = try narrow;
        if (verbose) std.debug.print("{s}\t{d}\t{d}\t{d}\n", .{ shape, roomy.work, answer.work, answer.rows });
        try check(answer.rows == roomy.rows and answer.sequence == roomy.sequence);
    }
    // The workspace there is small indeed: a result of every distinct key
    // (8000 of them) or every row sorted does not fit, and says so.
    for (unbounded_memory) |shape| {
        active = &tight;
        quiet = true;
        const outcome = run(shape);
        quiet = false;
        active = &db;
        if (outcome) |_| {
            std.debug.print("{s}: fits a workspace of {d} work rows\n", .{ shape, tight_work_rows });
            try check(false);
        } else |err| try check(err == error.WorkspaceCapacity);
    }
    var buffer: [128]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"sql-equivalent-forms\",\"pass\":true,\"assertions\":{d}}}\n", .{checks});
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
