//! Exact fact summaries (docs/SQL_FACT_SUMMARIES.md).
//!
//! A star schema at contract size. Every query runs twice in its summarised
//! form (the first run builds, the second reuses) and once in a form the
//! summaries decline (`s.id + 0 <> -1` is not a proven fact predicate). The
//! contract proves:
//! - a summarised answer equals the ordinary answer, cell for cell, for
//!   two-dimension folds, key folds with and without a range, dimension by
//!   fact-key groups, DISTINCT counts (immediate and late), membership
//!   filters and nested totals;
//! - most of those shapes are answered from a summary;
//! - committed inserts and updates of the fact, and updates of a dimension,
//!   replace the summaries and dictionaries they invalidate: answers still
//!   equal the ordinary ones;
//! - holes in the fact directory decline every summary and stay exact;
//! - writers keep summaries current: interleaved committed inserts, updates
//!   and deletes of the fact leave every shape summarised and exact, and
//!   appends rebuild nothing (StreamStats.fact_summary_builds);
//! - a snapshot older than the last commit declines the summaries and reads
//!   its own snapshot, a transaction reads its own uncommitted rows, and a
//!   rolled-back transaction leaves the summaries current;
//! - caller-owned storage (Config.external_fact_summaries): the fixture binds
//!   a runtime region and charges each slot once, the first time it is built;
//!   a refused charge only costs the summary, never an answer.
const std = @import("std");
const sql = @import("sql");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .tables = 8, .columns = 8, .rows_per_table = 2, .text_bytes = 24, .name_bytes = 32,
    .integer_bits = 32, .work_rows = 32768, .result_rows = 8192, .tx_writes = 16384,
    .compact_integral_scans = true, .block_presence_filters = true, .factorized_aggregates = true,
    .typed_grouped_aggregates = true, .dimension_group_ids = true, .dimension_distinct_groups = true,
    .summary_groups = 64, .nulls_first_ascending = false, .relations = 8, .expr_nodes = 4096,
    .fact_summaries = 32, .external_fact_summaries = true, .fact_summary_bytes = 8 << 20, .fact_dictionary_bytes = 1 << 20, .fact_summary_rows = 1024,
};
const Db = sql.Database(config);
const n: usize = 60_003;
const dims: usize = 24_576;
const work_rows: usize = 32_768;

var db: Db = .{};
var result: Db.Result = .{};
var result_memory: [8 << 20]u8 align(64) = undefined;
var workspace: [96 << 20]u8 align(64) = undefined;
var storage: [256 << 20]u8 align(64) = undefined;
var assertions: usize = 0;
var fact_memory: [Db.factSummaryBytes(32)]u8 align(64) = @splat(0);
/// Admission: refuse every slot while `refuse` is set, count the charges.
var refuse = false;
var admitted: u64 = 0;
fn admit(total: u64) bool {
    if (refuse) return false;
    admitted = total;
    return true;
}
var expected: [4096][8]Db.Cell = undefined;
/// Summaries and dictionaries readers built since the last reset.
var builds: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("fact summaries assertion {d}\n", .{assertions});
        return error.FactSummariesContract;
    }
}

fn exec(source: []const u8) !void {
    db.workspace.query.read_stats = .{};
    db.workspace.query.stream_stats = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("fact summaries execution {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
    builds += db.workspace.query.stream_stats.fact_summary_builds;
}

fn statement(slot: u16, source: []const u8) !void {
    db.workspace.query.read_stats = .{};
    db.workspace.query.stream_stats = .{};
    db.statement(slot, source, &result, .{}) catch |err| {
        std.debug.print("fact summaries statement {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
}

const sales_sql =
    "INSERT INTO sales SELECT i, (i * 1103515245) % 2147483647 % 1000 + 1, (i * 950706376) % 2147483647 % 200 + 1, " ++
    "(i * 742938285) % 2147483647 % 20000 + 1, 20250101 + ((i * 1583458089) % 2147483647 % 28)::int * 100 % 1200 + (i % 28)::int, " ++
    "(i * 1226874159) % 2147483647 % 7 + 1, (i * 630360016) % 2147483647 % 4 * 5, " ++
    "((i * 1226874159) % 2147483647 % 7 + 1) * (100 + (((i * 1103515245) % 2147483647 % 1000 + 1) * 7919) % 10000) * (100 - (i * 630360016) % 2147483647 % 4 * 5) / 100 " ++
    "FROM generate_series({d}::bigint, {d}) i";

/// `head ++ tautology ++ tail`, or `sql` with every `$T` replaced.
const Case = struct { width: usize, head: []const u8 = "", tail: []const u8 = "", sql: []const u8 = "", summarised: bool = true };

fn fill(comptime case: Case, comptime tautology: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        if (case.sql.len == 0) return case.head ++ tautology ++ case.tail;
        var out: []const u8 = "";
        var rest: []const u8 = case.sql;
        while (std.mem.indexOf(u8, rest, "$T")) |at| {
            out = out ++ rest[0..at] ++ tautology;
            rest = rest[at + 2 ..];
        }
        return out ++ rest;
    }
}

const sales_join = "FROM sales s JOIN stores st ON st.id=s.store_id JOIN regions r ON r.id=st.region_id JOIN customers cu ON cu.id=s.customer_id ";
const pivot_join = "FROM sales s JOIN days d ON d.day_key = s.day_key JOIN products p ON p.id = s.product_id JOIN categories c ON c.id = p.category_id ";

const cases = [_]Case{
    // Two dimensions, every aggregate kind.
    .{ .width = 7, .head = "SELECT cu.tier, r.name, COUNT(*), SUM(s.amount_cents), MIN(s.quantity), MAX(s.discount_pct), SUM(s.amount_cents - s.quantity) " ++
        "FROM sales s JOIN stores st ON st.id=s.store_id JOIN customers cu ON cu.id=s.customer_id JOIN regions r ON r.id=st.region_id WHERE ",
        .tail = " GROUP BY cu.tier, r.name ORDER BY cu.tier, r.name" },
    // A key fold through a dimension, whole and under a range.
    .{ .width = 3, .head = "SELECT c.name, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN products p ON p.id=s.product_id " ++
        "JOIN categories c ON c.id=p.category_id WHERE ", .tail = " GROUP BY c.name ORDER BY c.name" },
    .{ .width = 2, .head = "SELECT c.name, SUM(s.amount_cents) FROM sales s JOIN products p ON p.id=s.product_id " ++
        "JOIN categories c ON c.id=p.category_id WHERE s.quantity >= 3 AND s.quantity < 6 AND ", .tail = " GROUP BY c.name ORDER BY c.name" },
    .{ .width = 2, .head = "SELECT c.name, SUM(s.amount_cents) FROM sales s JOIN products p ON p.id=s.product_id " ++
        "JOIN categories c ON c.id=p.category_id WHERE s.quantity > 7 AND ", .tail = " GROUP BY c.name ORDER BY c.name" },
    // One fact key.
    .{ .width = 3, .head = "SELECT s.store_id, COUNT(*), SUM(s.amount_cents) FROM sales s WHERE ", .tail = " GROUP BY s.store_id ORDER BY s.store_id" },
    // A dimension by a fact key.
    .{ .width = 4, .head = "SELECT cu.tier, s.discount_pct, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN customers cu ON cu.id=s.customer_id WHERE ",
        .tail = " GROUP BY cu.tier, s.discount_pct ORDER BY cu.tier, s.discount_pct" },
    // DISTINCT counts per dimension group, and late for the winners only.
    .{ .width = 4, .head = "SELECT st.region_id, COUNT(*), COUNT(DISTINCT s.customer_id), COUNT(DISTINCT s.product_id) FROM sales s " ++
        "JOIN stores st ON st.id=s.store_id WHERE ", .tail = " GROUP BY st.region_id ORDER BY st.region_id" },
    .{ .width = 6, .head = "SELECT p.id, c.name, COUNT(*), SUM(s.amount_cents), COUNT(DISTINCT s.customer_id), COUNT(DISTINCT s.store_id) " ++
        "FROM sales s JOIN products p ON p.id=s.product_id JOIN categories c ON c.id=p.category_id WHERE ",
        .tail = " GROUP BY p.id, c.name HAVING COUNT(*) >= 10 ORDER BY SUM(s.amount_cents) DESC,p.id LIMIT 5" },
    // Membership filters on one and on two other keys.
    .{ .width = 3, .head = "SELECT r.name, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN stores st ON st.id=s.store_id JOIN regions r ON r.id=st.region_id WHERE ",
        .tail = " AND s.customer_id IN (SELECT cu.id FROM customers cu WHERE cu.tier = 'Gold') GROUP BY r.name ORDER BY r.name" },
    .{ .width = 3, .head = "SELECT r.name, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN stores st ON st.id=s.store_id JOIN regions r ON r.id=st.region_id WHERE ",
        .tail = " AND s.product_id IN (SELECT p.id FROM products p WHERE p.category_id IN (SELECT c.id FROM categories c WHERE c.id < 8)) " ++
            "AND s.customer_id IN (SELECT cu.id FROM customers cu WHERE cu.tier = 'Gold') GROUP BY r.name ORDER BY r.name" },
    // Totals per key consumed by an outer aggregate.
    .{ .width = 3, .head = "SELECT st.region_id, COUNT(*), SUM(t.total) FROM (SELECT s.store_id, SUM(s.amount_cents) AS total FROM sales s WHERE ",
        .tail = " GROUP BY s.store_id) t JOIN stores st ON st.id=t.store_id GROUP BY st.region_id ORDER BY st.region_id" },
    // The lattice (docs/SQL_FACT_SUMMARIES.md, "Lattice").
    // CASE pivots over a dimension's class columns with a dimension filter
    // and DISTINCT counts per group (presence per summary cell).
    .{ .width = 8, .sql = "SELECT c.name, " ++
        "SUM(CASE WHEN d.qtr = 1 THEN s.amount_cents ELSE 0 END), SUM(CASE WHEN d.qtr = 2 THEN s.amount_cents ELSE 0 END), " ++
        "SUM(CASE WHEN d.qtr = 3 THEN s.amount_cents ELSE 0 END), SUM(CASE WHEN d.qtr = 4 THEN s.amount_cents ELSE 0 END), " ++
        "SUM(s.amount_cents), COUNT(DISTINCT s.customer_id), COUNT(*) " ++ pivot_join ++
        "WHERE $T AND d.yr = 2026 GROUP BY c.name ORDER BY c.name" },
    .{ .width = 5, .sql = "SELECT c.name, SUM(CASE WHEN d.mon <= 6 THEN s.amount_cents ELSE 0 END), " ++
        "SUM(CASE WHEN d.mon > 6 THEN s.amount_cents ELSE 0 END), SUM(CASE WHEN d.yr <> 2025 THEN s.amount_cents ELSE 0 END), SUM(s.amount_cents) " ++
        pivot_join ++ "WHERE $T AND d.mon >= 3 AND d.mon < 11 GROUP BY c.name ORDER BY c.name" },
    // Membership by a range on another column: per-key minimum and maximum.
    .{ .width = 2, .sql = "SELECT p.brand, COUNT(*) FROM products p " ++
        "WHERE p.id IN (SELECT s.product_id FROM sales s WHERE $T AND s.day_key <= 20250115) " ++
        "AND p.id NOT IN (SELECT s.product_id FROM sales s WHERE $T AND s.day_key >= 20251225) GROUP BY p.brand ORDER BY p.brand" },
    .{ .width = 2, .sql = "SELECT p.launch_year, COUNT(*) FROM products p " ++
        "WHERE p.id IN (SELECT s.product_id FROM sales s WHERE $T AND s.day_key > 20251220 AND s.day_key >= 20251110) " ++
        "AND p.id NOT IN (SELECT s.product_id FROM sales s WHERE $T AND s.day_key < 20250104) GROUP BY p.launch_year ORDER BY p.launch_year" },
    .{ .width = 2, .sql = "SELECT p.launch_year, COUNT(*) FROM products p " ++
        "WHERE p.id IN (SELECT s.product_id FROM sales s WHERE $T AND s.day_key = 20251228 AND s.day_key > 20240101) GROUP BY p.launch_year ORDER BY p.launch_year" },
    // A finer summary, then coarser ones rolled up from it.
    .{ .width = 5, .sql = "SELECT cu.tier, cu.segment, r.name, COUNT(*), SUM(s.amount_cents) " ++ sales_join ++
        "WHERE $T GROUP BY cu.tier, cu.segment, r.name ORDER BY cu.tier, cu.segment, r.name" },
    .{ .width = 4, .sql = "SELECT cu.segment, r.name, COUNT(*), SUM(s.amount_cents) " ++ sales_join ++
        "WHERE $T GROUP BY cu.segment, r.name ORDER BY cu.segment, r.name" },
    // Totals by class labels, by one dimension and overall (union roll-up).
    .{ .width = 4, .sql = "SELECT x.a, x.b, x.n, x.t FROM (" ++
        "SELECT r.name AS a, cu.segment AS b, COUNT(*) AS n, SUM(s.amount_cents) AS t " ++ sales_join ++ "WHERE $T GROUP BY r.name, cu.segment " ++
        "UNION ALL SELECT r.name, 'ALL', COUNT(*), SUM(s.amount_cents) FROM sales s JOIN stores st ON st.id = s.store_id " ++
        "JOIN regions r ON r.id = st.region_id WHERE $T GROUP BY r.name " ++
        "UNION ALL SELECT 'ALL', 'ALL', COUNT(*), SUM(s.amount_cents) FROM sales s WHERE $T) x ORDER BY x.a, x.b" },
    .{ .width = 5, .sql = "SELECT cu.signup_year, st.size_class, COUNT(*), SUM(s.amount_cents), MAX(s.quantity) " ++ sales_join ++
        "WHERE $T GROUP BY cu.signup_year, st.size_class ORDER BY cu.signup_year, st.size_class" },
    // dbMeter BI shapes: a key range by one dimension column (q12, p12) and
    // a key range by region, year and quarter (p01).
    .{ .width = 3, .sql = "SELECT p.category_id, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN products p ON p.id = s.product_id " ++
        "WHERE s.quantity < 6 AND $T GROUP BY p.category_id ORDER BY p.category_id" },
    .{ .width = 5, .sql = "SELECT r.name, d.yr, d.qtr, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN days d ON d.day_key = s.day_key " ++
        "JOIN stores st ON st.id = s.store_id JOIN regions r ON r.id = st.region_id " ++
        "WHERE s.day_key BETWEEN 20250301 AND 20250930 AND $T GROUP BY r.name, d.yr, d.qtr ORDER BY r.name, d.yr, d.qtr" },
};

var text: [2048]u8 = undefined;
/// The first case of the lattice shapes.
const first_lattice_case = 11;
/// Summaries derived from finer ones, over every run.
var rollups: usize = 0;
/// Dimension maps evaluated per class representative, over every run.
var class_maps: usize = 0;
/// Cases answered from a summary in the last `compare`, by index.
var used_cases: [cases.len]bool = undefined;

/// Runs every case; returns how many were answered from a summary.
fn compare() !usize {
    var summarised: usize = 0;
    inline for (cases, 0..) |case, index| {
        try exec(comptime fill(case, "s.id + 0 <> -1"));
        try check(db.workspace.query.stream_stats.fact_summary_plans == 0);
        const rows = result.row_count;
        try check(rows <= expected.len);
        for (expected[0..rows], 0..rows) |*want, row_index| @memcpy(want[0..case.width], result.row(row_index)[0..case.width]);
        var used = false;
        for (0..2) |_| {
            try exec(comptime fill(case, "s.id <> -1"));
            rollups += db.workspace.query.stream_stats.fact_summary_rollups;
            class_maps += db.workspace.query.stream_stats.fact_class_maps;
            if (db.workspace.query.stream_stats.fact_summary_plans != 0) used = true;
            if (result.row_count != rows) std.debug.print("fact summaries case {d}: {d} rows, expected {d}\n", .{ index, result.row_count, rows });
            try check(result.row_count == rows);
            for (expected[0..rows], 0..rows, 0..) |*want, row_index, at| {
                for (want[0..case.width], result.row(row_index)[0..case.width], 0..) |*a, *b, column| {
                    if (Db.compareCells(a, b) != 0) std.debug.print("fact summaries case {d}: row {d} column {d} differs\n", .{ index, at, column });
                    try check(Db.compareCells(a, b) == 0);
                }
            }
        }
        used_cases[index] = used;
        if (used) summarised += 1;
    }
    return summarised;
}

const store_case = cases[4];
const store_query = store_case.head ++ "s.id <> -1" ++ store_case.tail;
const store_plain = store_case.head ++ "s.id + 0 <> -1" ++ store_case.tail;
var store_rows: [3][256][3]Db.Cell = undefined;

/// Keeps the result's rows in buffer `kept`.
fn storeRows(kept: usize) !usize {
    try check(result.row_count <= store_rows[kept].len);
    for (store_rows[kept][0..result.row_count], 0..result.row_count) |*row, cells_index| @memcpy(row, result.row(cells_index)[0..3]);
    return result.row_count;
}

fn sameStoreRows(kept: usize, count: usize) !void {
    try check(result.row_count == count);
    for (store_rows[kept][0..count], 0..count) |*row, cells_index| {
        for (row, result.row(cells_index)[0..3]) |*value, *cell| try check(Db.compareCells(value, cell) == 0);
    }
}

var next_id: usize = n + 901;

/// Appends `count` fact rows with fresh ids, as the generator makes them.
fn append(count: usize) !void {
    try exec(try std.fmt.bufPrint(&text, sales_sql, .{ next_id, next_id + count - 1 }));
    next_id += count;
}

/// Commits interleaved with reads, old snapshots and rollbacks.
fn mixedWrites() !void {
    // Warm every shape on the current state.
    _ = try compare();
    // Every shape's entries fit at once: rereading builds nothing.
    builds = 0;
    _ = try compare();
    try check(builds == 0);
    // Appends: every summary takes the rows at publication, none rebuilds.
    for (0..4) |round| {
        try append(3 + round * 5);
        builds = 0;
        const summarised = try compare();
        if (builds != 0) std.debug.print("fact summaries: {d} builds after an append\n", .{builds});
        try check(summarised >= 10 and builds == 0);
    }
    // Measures, keys and extremes change; deltas, dropped extreme planes
    // and dropped presence entries all stay exact.
    const changes = [_][]const u8{
        "UPDATE sales SET amount_cents = amount_cents + 3 WHERE id % 97 = 1",
        "UPDATE sales SET store_id = store_id % 200 + 1, customer_id = customer_id % 20000 + 1 WHERE id % 89 = 2",
        "UPDATE sales SET quantity = 1, discount_pct = 15 WHERE id % 83 = 4",
        "UPDATE sales SET product_id = 1000 - product_id + 1 WHERE id % 79 = 6",
        "INSERT INTO sales VALUES (900001, 7, 9, 11, 20250105, 2, 5, 123456)",
        "UPDATE sales SET amount_cents = amount_cents - 1 WHERE id = 900001",
        // A key without a dimension row: not counted, nothing rebuilt.
        "INSERT INTO sales VALUES (900002, 7, 9, 19999, 20250105, 3, 0, 777)",
    };
    for (changes) |source| {
        try exec(source);
        const summarised = try compare();
        try check(summarised >= 10);
    }
    // Several commits between reads.
    for (0..3) |round| {
        try append(2);
        try exec(if (round % 2 == 0) "UPDATE sales SET amount_cents = amount_cents + 1 WHERE id % 61 = 1" else "UPDATE sales SET quantity = quantity + 1 WHERE id % 67 = 2");
        try append(1);
    }
    try check(try compare() >= 10);

    // An old snapshot reads its own snapshot while writers commit.
    try exec(store_query);
    try check(db.workspace.query.stream_stats.fact_summary_plans != 0);
    const reader = try db.begin();
    defer db.abort(reader);
    try statement(reader, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ");
    try statement(reader, store_query);
    const before = try storeRows(0);
    try append(40);
    try exec("UPDATE sales SET amount_cents = amount_cents + 1000 WHERE id % 13 = 0");
    try statement(reader, store_query);
    try check(db.workspace.query.stream_stats.fact_summary_plans == 0);
    try sameStoreRows(0, before);
    try statement(reader, store_plain);
    try sameStoreRows(0, before);
    // New readers see the commits from the maintained summaries.
    builds = 0;
    try exec(store_query);
    try check(db.workspace.query.stream_stats.fact_summary_plans != 0 and builds == 0);
    try check(result.row_count == before);
    var changed = false;
    for (store_rows[0][0..before], 0..before) |*row, cells_index| {
        if (Db.compareCells(&row[2], &result.row(cells_index)[2]) != 0) changed = true;
    }
    try check(changed);
    _ = try compare();
    try statement(reader, store_query);
    try sameStoreRows(0, before);

    // A writing transaction reads its own rows; its rollback publishes
    // nothing and leaves the summaries current. (Rolled-back inserts would
    // leave directory holes, which decline summaries until they are reused.)
    try exec(store_query);
    const committed = try storeRows(1);
    const writer = try db.begin();
    try statement(writer, "UPDATE sales SET amount_cents = 0 WHERE id % 7 = 0");
    try statement(writer, "UPDATE sales SET store_id = store_id % 200 + 1, quantity = 1 WHERE id % 11 = 0");
    try statement(writer, store_plain);
    const own = try storeRows(2);
    try statement(writer, store_query);
    try check(db.workspace.query.stream_stats.fact_summary_plans == 0);
    try sameStoreRows(2, own);
    db.abort(writer);
    builds = 0;
    try exec(store_query);
    try check(db.workspace.query.stream_stats.fact_summary_plans != 0 and builds == 0);
    try sameStoreRows(1, committed);
    builds = 0;
    const summarised = try compare();
    try check(summarised >= 10 and builds == 0);
}

/// Appends until every free directory slot is reused.
fn refill() !void {
    const table = &db.tables[0];
    const free = table.rows.len - table.row_used;
    try check(free > 0);
    var left = free;
    while (left != 0) {
        const count = @min(left, 4000);
        try append(count);
        left -= count;
    }
    try check(table.row_used == table.rows.len and table.row_free == 0 and table.summary.rows == @as(i64, @intCast(table.scan_high)));
}

/// A committed fact row whose key has no dimension row is counted by no cell
/// of a summary over that dimension: writers must count it in
/// `Summary.dropped`, or a total rolled up from that summary misses it.
fn droppedRows() !void {
    try exec("UPDATE sales SET customer_id = 8 WHERE customer_id = 7");
    try exec("DELETE FROM customers WHERE id = 7");
    // The only summary: segment x region, built while every row has a customer.
    try exec(comptime fill(cases[17], "s.id <> -1"));
    try check(db.workspace.query.stream_stats.fact_summary_plans != 0);
    try exec("INSERT INTO sales VALUES (800001, 7, 9, 7, 20250105, 2, 5, 4321)");
    const total = "SELECT COUNT(*), SUM(s.amount_cents) FROM sales s WHERE ";
    try exec(total ++ "s.id + 0 <> -1");
    try check(result.row_count == 1);
    const want = result.row(0)[0..2].*;
    try exec(total ++ "s.id <> -1");
    try check(result.row_count == 1);
    if (Db.compareCells(&want[0], &result.row(0)[0]) != 0)
        std.debug.print("fact summaries: total {d} rows, expected {d}\n", .{ result.row(0)[0].integer, want[0].integer });
    for (&want, result.row(0)[0..2]) |*a, *b| try check(Db.compareCells(a, b) == 0);
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = dims, .versions = dims * 2 });
    budgets[0] = .{ .rows = n + 4096, .versions = n + 65536 };
    const refs = try Db.queryReferenceCount(work_rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("fact summaries fixture needs {d} storage bytes\n", .{bytes});
        return error.FactSummariesContract;
    }
    try db.bindMemoryFor(&storage, budgets, refs);
    try db.bindWorkspaceMemory(&workspace, work_rows);
    try result.bindMemory(&result_memory, 8192);
    try check(db.bindFactSummaryMemory(&fact_memory, &admit) == 32);

    try exec("CREATE TABLE sales(id BIGINT PRIMARY KEY,product_id INT NOT NULL,store_id INT NOT NULL,customer_id INT NOT NULL,day_key INT NOT NULL,quantity INT NOT NULL,discount_pct INT NOT NULL,amount_cents BIGINT NOT NULL)");
    try exec("CREATE TABLE regions(id INT PRIMARY KEY,name TEXT NOT NULL)");
    try exec("CREATE TABLE stores(id INT PRIMARY KEY,region_id INT NOT NULL,size_class TEXT NOT NULL)");
    try exec("CREATE TABLE categories(id INT PRIMARY KEY,name TEXT NOT NULL)");
    try exec("CREATE TABLE products(id INT PRIMARY KEY,category_id INT NOT NULL,brand TEXT NOT NULL,launch_year INT NOT NULL)");
    try exec("CREATE TABLE customers(id INT PRIMARY KEY,segment TEXT,tier TEXT NOT NULL,signup_year INT NOT NULL)");
    try exec("INSERT INTO regions VALUES (1,'North'),(2,'South'),(3,'East'),(4,'West'),(5,'Central')");
    try exec("INSERT INTO stores SELECT s, s % 5 + 1, CASE WHEN s % 3 = 0 THEN 'L' ELSE 'M' END FROM generate_series(1, 200) s");
    try exec("INSERT INTO categories SELECT c, 'Category ' || lpad(c::text, 2, '0') FROM generate_series(1, 20) c");
    try exec("CREATE TABLE days(day_key INT PRIMARY KEY,yr INT NOT NULL,qtr INT NOT NULL,mon INT NOT NULL)");
    try exec("INSERT INTO days SELECT d, CASE WHEN d % 100 < 15 THEN 2025 ELSE 2026 END, (d / 100 % 100 - 1) / 3 + 1, d / 100 % 100 FROM generate_series(20250101, 20251228) d");
    try exec("INSERT INTO products SELECT p, p % 20 + 1, 'Brand ' || (p % 37), 2015 + p % 9 FROM generate_series(1, 1000) p");
    const customer_sql = "INSERT INTO customers SELECT c, CASE WHEN c % 97 = 0 THEN NULL WHEN c % 4 = 0 THEN 'Consumer' WHEN c % 4 = 1 THEN 'Corporate' WHEN c % 4 = 2 THEN 'Home Office' ELSE 'Small Business' END, " ++
        "CASE WHEN c % 3 = 0 THEN 'Gold' ELSE 'Silver' END, 2015 + c % 11 FROM generate_series({d}, {d}) c";
    try exec(try std.fmt.bufPrint(&text, customer_sql, .{ 1, 10000 }));
    try exec(try std.fmt.bufPrint(&text, customer_sql, .{ 10001, 20000 }));
    var low: usize = 1;
    while (low <= n) : (low += 7000) {
        const high = @min(low + 6999, n);
        try exec(try std.fmt.bufPrint(&text, sales_sql, .{ low, high }));
    }

    try droppedRows();
    const first = try compare();
    for (used_cases, 0..) |used, index| if (!used) std.debug.print("fact summaries: case {d} scanned\n", .{index});
    try check(first >= cases.len - 1);
    // Every lattice shape is answered from a summary, one by roll-up.
    for (used_cases[first_lattice_case..]) |used| try check(used);
    try check(rollups != 0 and class_maps != 0);
    // Committed fact changes: appended rows and changed measures.
    try exec(try std.fmt.bufPrint(&text, sales_sql, .{ n + 1, n + 900 }));
    const appended = try compare();
    try check(appended >= cases.len - 1);
    try exec("UPDATE sales SET quantity = quantity + 1, amount_cents = amount_cents + 17 WHERE id % 501 = 3");
    _ = try compare();
    try mixedWrites();
    // A dimension rewrite that keeps every key and class value maps every
    // key as before: the dictionaries over it follow the dimension's commit
    // sequence, every shape stays summarised and exact, nothing rebuilds.
    _ = try compare();
    builds = 0;
    try exec("UPDATE customers SET signup_year = signup_year WHERE id % 7 = 0");
    const kept = try compare();
    if (builds != 0) std.debug.print("fact summaries: {d} builds after a dimension rewrite\n", .{builds});
    try check(kept >= cases.len - 1 and builds == 0);
    // Dimension changes move keys between classes and groups.
    try exec("UPDATE customers SET tier = 'Gold' WHERE id % 5 = 0");
    try exec("UPDATE stores SET region_id = region_id % 5 + 1 WHERE id % 3 = 0");
    try exec("UPDATE products SET category_id = category_id % 20 + 1 WHERE id % 7 = 0");
    try exec("UPDATE days SET qtr = qtr % 4 + 1, yr = 4051 - yr WHERE day_key % 9 = 0");
    _ = try compare();
    try exec("DELETE FROM customers WHERE id % 53 = 0");
    _ = try compare();
    // Holes in the fact directory.
    try exec("DELETE FROM sales WHERE id % 211 = 5");
    _ = try compare();
    // Reclaiming the deleted rows and refilling every hole makes the
    // directory dense again: the summaries writers kept through the deletes
    // answer again, exactly.
    try exec("VACUUM sales");
    try refill();
    builds = 0;
    const refilled = try compare();
    // Deletes drop presence entries and extremes they hit; counts and sums
    // took the deletes and need no rebuild.
    try check(refilled >= 10 and builds < refilled);
    // Every built slot was charged once, and the charge matches the slots.
    try check(admitted > 0 and admitted == Db.factSummaryChargedBytes());
    // With admission refused, the queries that still need a summary keep
    // their ordinary scans and stay exact.
    refuse = true;
    try exec("UPDATE products SET launch_year = launch_year + 1 WHERE id % 2 = 0");
    _ = try compare();
    refuse = false;
    std.debug.print("{{\"suite\":\"sql-fact-summaries\",\"pass\":true,\"assertions\":{d},\"summarised\":{d}}}\n", .{ assertions, first });
}
