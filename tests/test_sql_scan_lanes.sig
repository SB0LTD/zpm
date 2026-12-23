//! Intra-query scan lanes: every lane-capable fact kernel must return exactly
//! the rows (and row order) of the same statement run on one thread, whether
//! helper lanes run serially in a fixed order or concurrently on a real pool.
//! The fixture is large enough for four lanes and covers NULL-free and
//! nullable fact columns, every dimension grouping mode, DISTINCT membership,
//! fused producer/consumer aggregates, predicates and the filtered scan.
const std = @import("std");
const sql = @import("sql");
const lanes_module = @import("lane_pool");
const workers = @import("worker_thread");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .tables = 8, .columns = 8, .rows_per_table = 2, .text_bytes = 24, .name_bytes = 32,
    .integer_bits = 32, .work_rows = 32768, .result_rows = 8192, .tx_writes = 16384,
    .compact_integral_scans = true, .block_presence_filters = true, .factorized_aggregates = true,
    .typed_grouped_aggregates = true, .dimension_group_ids = true, .dimension_distinct_groups = true,
    // Fewer summary groups than the 60 stores: exact store rollups would
    // answer the unfiltered store joins without a scan (0e192209).
    .summary_groups = 48, .nulls_first_ascending = false, .relations = 8, .expr_nodes = 4096,
};
const Db = sql.Database(config);
const Pool = lanes_module.LanePool(7);
const n: usize = 140_000;
const dims: usize = 24576;
const work_rows: usize = 32768;

var db: Db = .{};
var results: [3]Db.Result = @splat(.{});
var result_memory: [3][8 << 20]u8 align(64) = undefined;
var workspace: [96 << 20]u8 align(64) = undefined;
var storage: [400 << 20]u8 align(64) = undefined;
var pool: Pool = .{};
var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("scan lanes assertion {d}\n", .{assertions});
        return error.ScanLanesContract;
    }
}

const Task = *const fn (arg: *anyopaque, lane: usize, lanes: usize) void;
/// Deterministic helper lanes: every helper runs first, in reverse order,
/// then lane 0. The last helper therefore claims every chunk, and the merge
/// must restore results from helper-only states.
fn serialRun(_: *anyopaque, wanted: usize, task: Task, arg: *anyopaque) usize {
    const lanes = wanted + 1;
    var lane = lanes;
    while (lane > 1) {
        lane -= 1;
        task(arg, lane, lanes);
    }
    task(arg, 0, lanes);
    return lanes;
}
/// Lane 0 first: it claims every chunk and helpers merge empty states.
fn leadRun(_: *anyopaque, wanted: usize, task: Task, arg: *anyopaque) usize {
    const lanes = wanted + 1;
    task(arg, 0, lanes);
    for (1..lanes) |lane| task(arg, lane, lanes);
    return lanes;
}
var serial_token: u8 = 0;
var lane_maps: usize = 0;

fn run(source: []const u8, slot: usize) !void {
    // Simple reads keep earlier statement counters; start every run at zero.
    db.workspace.query.read_stats = .{};
    db.workspace.query.stream_stats = .{};
    db.execute(source, &results[slot]) catch |err| {
        std.debug.print("scan lanes execution {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
}

fn same(a: *const Db.Result, b: *const Db.Result) !void {
    try check(a.row_count == b.row_count and a.column_count == b.column_count);
    for (0..a.row_count, 0..b.row_count) |x_index, y_index| for (0..a.column_count) |column| {
        try check(std.meta.activeTag(a.row(x_index)[column]) == std.meta.activeTag(b.row(y_index)[column]));
        try check(Db.compareCells(&a.row(x_index)[column], &b.row(y_index)[column]) == 0);
    };
}

fn laneScans() usize {
    return db.workspace.query.stream_stats.lane_scans + db.workspace.query.read_stats.lane_scans;
}

const Expect = enum { lanes, serial, either };

/// One statement without lanes, then with each lane runner. `expect` says
/// whether the statement must (or must not) take a lane-capable kernel.
fn compare(source: []const u8, expect: Expect) !void {
    db.workspace.query.lanes = null;
    try run(source, 0);
    if (laneScans() != 0 or results[0].row_count == 0) std.debug.print("serial run: {d} lane scans, {d} rows: {s}\n", .{ laneScans(), results[0].row_count, source });
    try check(laneScans() == 0);
    try check(results[0].row_count != 0);
    const hooks = [_]struct { ptr: *anyopaque, helpers: usize, run: @TypeOf(&serialRun) }{
        .{ .ptr = &serial_token, .helpers = 3, .run = &serialRun },
        .{ .ptr = &serial_token, .helpers = 2, .run = &leadRun },
        .{ .ptr = &pool, .helpers = pool.count, .run = &Pool.runOpaque },
    };
    for (hooks, 0..) |hook, which| {
        if (hook.helpers == 0) continue;
        db.workspace.query.lanes = .{ .ptr = hook.ptr, .helpers = hook.helpers, .run = hook.run };
        try run(source, 1);
        same(&results[0], &results[1]) catch |err| {
            std.debug.print("lane runner {d} differs ({d} vs {d} rows): {s}\n", .{ which, results[1].row_count, results[0].row_count, source });
            return err;
        };
        // Dimension maps run on lanes or, from committed projections, in one pass.
        lane_maps += db.workspace.query.stream_stats.lane_maps + db.workspace.query.stream_stats.projected_maps;
        if (expect == .lanes and laneScans() == 0) std.debug.print("no lane scan with runner {d}: {s}\n", .{ which, source });
        switch (expect) {
            .lanes => try check(laneScans() >= 1),
            .serial => try check(laneScans() == 0),
            .either => {},
        }
    }
    db.workspace.query.lanes = null;
}

fn joinQueries(comptime facts: []const u8) !void {
    const queries = [_][]const u8{
        // factorGroup: aggregate by join key, then a two-step dimension chain.
        "SELECT r.name, COUNT(*), SUM(s.quantity), SUM(s.amount_cents) FROM {s} s JOIN stores st ON st.id = s.store_id JOIN regions r ON r.id = st.region_id GROUP BY r.name ORDER BY r.name",
        // factorGroup with an equality predicate and a DATE range.
        "SELECT c.name, COUNT(*), SUM(s.quantity), SUM(s.amount_cents), AVG(s.amount_cents) FROM {s} s JOIN products p ON p.id = s.product_id JOIN categories c ON c.id = p.category_id WHERE s.store_id = 17 AND s.sale_date BETWEEN DATE '2025-03-01' AND DATE '2025-08-31' GROUP BY c.name ORDER BY c.name",
        // dimensionDistinctGroup.
        "SELECT c.name, COUNT(*), COUNT(DISTINCT s.customer_id), SUM(s.amount_cents) FROM {s} s JOIN products p ON p.id = s.product_id JOIN categories c ON c.id = p.category_id GROUP BY c.name ORDER BY c.name",
        // dimensionGroup: dimension label and fact key.
        "SELECT cu.segment, s.discount_pct, COUNT(*), SUM(s.amount_cents) FROM {s} s JOIN customers cu ON cu.id = s.customer_id GROUP BY cu.segment, s.discount_pct ORDER BY cu.segment, s.discount_pct",
        // dimensionGroup with formatted DATE keys.
        "SELECT r.name AS region, to_char(s.sale_date, 'YYYY-MM') AS month, COUNT(*), SUM(s.quantity), SUM(s.amount_cents) FROM {s} s JOIN stores st ON st.id = s.store_id JOIN regions r ON r.id = st.region_id GROUP BY r.name, to_char(s.sale_date, 'YYYY-MM') ORDER BY region, month",
        // dimensionGroup ROLLUP.
        "SELECT cu.segment, s.discount_pct, COUNT(*), SUM(s.amount_cents), ROUND(AVG(s.amount_cents), 2) FROM {s} s JOIN customers cu ON cu.id = s.customer_id GROUP BY ROLLUP (cu.segment, s.discount_pct) ORDER BY cu.segment NULLS LAST, s.discount_pct NULLS LAST",
    };
    inline for (queries) |template| {
        var buffer: [1024]u8 = undefined;
        const source = try std.fmt.bufPrint(&buffer, template, .{facts});
        try compare(source, .lanes);
    }
}

fn singleTable(expect: Expect) !void {
    // Unfiltered aggregate-before-join: dense NULL-free facts fold narrow.
    try compare("SELECT r.name, COUNT(*), COUNT(s.quantity), SUM(s.quantity), SUM(s.amount_cents), AVG(s.amount_cents) FROM sales s JOIN stores st ON st.id = s.store_id JOIN regions r ON r.id = st.region_id GROUP BY r.name ORDER BY r.name", expect);
    if (expect == .lanes) try check(db.workspace.query.stream_stats.narrow_folds == 1);
    try compare("WITH pr AS (SELECT product_id, SUM(quantity) AS units, SUM(amount_cents) AS revenue FROM sales GROUP BY product_id) SELECT product_id, units, revenue FROM pr ORDER BY revenue DESC, product_id LIMIT 10", expect);
    try compare("SELECT product_id, SUM(quantity), SUM(amount_cents) FROM sales GROUP BY product_id ORDER BY product_id", .either);
    try compare("WITH ct AS (SELECT customer_id, COUNT(*) AS sales, SUM(amount_cents) AS total FROM sales GROUP BY customer_id) SELECT cu.segment, COUNT(*), SUM(ct.sales), MAX(ct.total) FROM ct JOIN customers cu ON cu.id = ct.customer_id WHERE ct.total > 60000 GROUP BY cu.segment ORDER BY cu.segment", .lanes);
    // Filtered scans keep the single-thread result order, with and without
    // synchronized scans, and charge the same work.
    try compare("SELECT id, amount_cents FROM sales WHERE store_id = 17 AND amount_cents > 15000", .lanes);
    try compare("SELECT id, quantity FROM sales WHERE customer_id = 4242", .lanes);
    try exec("SET synchronize_seqscans = off");
    try compare("SELECT id, amount_cents FROM sales WHERE store_id = 17 AND amount_cents > 15000", .lanes);
    try exec("SET synchronize_seqscans = on");
}

fn exec(source: []const u8) !void {
    try run(source, 2);
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = dims, .versions = dims * 2 });
    budgets[0] = .{ .rows = n + 64, .versions = n + 4096 };
    budgets[1] = .{ .rows = n + 64, .versions = n + 4096 };
    const refs = try Db.queryReferenceCount(work_rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("scan lanes fixture needs {d} storage bytes\n", .{bytes});
        return error.ScanLanesContract;
    }
    try db.bindMemoryFor(&storage, budgets, refs);
    try db.bindWorkspaceMemory(&workspace, work_rows);
    for (&results, &result_memory) |*result, *memory| try result.bindMemory(memory, 8192);
    try pool.start(6, 7, null);
    defer pool.stop();

    try exec("CREATE TABLE sales(id INT PRIMARY KEY,product_id INT NOT NULL,store_id INT NOT NULL,customer_id INT NOT NULL,sale_date DATE NOT NULL,quantity INT NOT NULL,discount_pct INT NOT NULL,amount_cents BIGINT NOT NULL)");
    try exec("CREATE TABLE nsales(id INT PRIMARY KEY,product_id INT,store_id INT,customer_id INT,sale_date DATE,quantity INT,discount_pct INT,amount_cents BIGINT)");
    try exec("CREATE TABLE regions(id INT PRIMARY KEY,name TEXT NOT NULL)");
    try exec("CREATE TABLE stores(id INT PRIMARY KEY,region_id INT NOT NULL,name TEXT NOT NULL)");
    try exec("CREATE TABLE categories(id INT PRIMARY KEY,name TEXT)");
    try exec("CREATE TABLE products(id INT PRIMARY KEY,category_id INT,unit_price_cents INT NOT NULL)");
    try exec("CREATE TABLE customers(id INT PRIMARY KEY,segment TEXT)");
    try exec("INSERT INTO regions VALUES (1,'North'),(2,'South'),(3,'East'),(4,'West'),(5,'Central')");
    try exec("INSERT INTO stores SELECT s, s % 5 + 1, 'Store ' || s FROM generate_series(1, 60) s");
    try exec("INSERT INTO categories SELECT c, CASE WHEN c = 7 THEN NULL ELSE 'Category ' || (c % 9) END FROM generate_series(1, 12) c");
    try exec("INSERT INTO products SELECT p, CASE WHEN p % 41 = 0 THEN NULL ELSE p % 13 + 1 END, 100 + (p * 7919) % 1000 FROM generate_series(1, 300) p");
    try exec("INSERT INTO customers SELECT c, CASE WHEN c % 97 = 0 THEN NULL WHEN c % 4 = 0 THEN 'Consumer' WHEN c % 4 = 1 THEN 'Corporate' WHEN c % 4 = 2 THEN 'Home Office' ELSE 'Small Business' END FROM generate_series(1, 10000) c");
    try exec("INSERT INTO customers SELECT c, CASE WHEN c % 97 = 0 THEN NULL WHEN c % 4 = 0 THEN 'Consumer' WHEN c % 4 = 1 THEN 'Corporate' WHEN c % 4 = 2 THEN 'Home Office' ELSE 'Small Business' END FROM generate_series(10001, 20000) c");
    var text: [1024]u8 = undefined;
    var low: usize = 1;
    while (low <= n) : (low += 7000) {
        const high = @min(low + 6999, n);
        // Pseudo-random facts like the reviewer's generator, plus keys that
        // miss their dimension (product 301..310, customer 5001..5010).
        try exec(try std.fmt.bufPrint(&text,
            "INSERT INTO sales SELECT i, (i * 1103515245) % 2147483647 % 310 + 1, (i * 950706376) % 2147483647 % 60 + 1, " ++
            "(i * 742938285) % 2147483647 % 20010 + 1, DATE '2025-01-01' + ((i * 1583458089) % 2147483647 % 730)::int, " ++
            "(i * 1226874159) % 2147483647 % 7 + 1, (i * 630360016) % 2147483647 % 4 * 5, ((i * 48271) % 2147483647 % 20000) - 300 " ++
            "FROM generate_series({d}::bigint, {d}) i", .{ low, high }));
        try exec(try std.fmt.bufPrint(&text,
            "INSERT INTO nsales SELECT id, CASE WHEN id % 17 = 0 THEN NULL ELSE product_id END, CASE WHEN id % 19 = 0 THEN NULL ELSE store_id END, " ++
            "CASE WHEN id % 23 = 0 THEN NULL ELSE customer_id END, CASE WHEN id % 29 = 0 THEN NULL ELSE sale_date END, " ++
            "CASE WHEN id % 13 = 0 THEN NULL ELSE quantity END, CASE WHEN id % 31 = 0 THEN NULL ELSE discount_pct END, " ++
            "CASE WHEN id % 37 = 0 THEN NULL ELSE amount_cents END FROM sales WHERE id BETWEEN {d} AND {d}", .{ low, high }));
    }
    // Dense, NULL-free facts: every join kernel, present groups and the
    // fused nested aggregate take their dense block paths.
    try joinQueries("sales");
    try singleTable(.lanes);
    // Holes in the fact directory exercise the live masks.
    try exec("DELETE FROM sales WHERE id % 211 = 5");
    try exec("DELETE FROM nsales WHERE id % 223 = 7");

    try joinQueries("sales");
    try joinQueries("nsales");
    try singleTable(.either);
    // A result larger than the workspace fails exactly as it does serially.
    db.workspace.query.lanes = null;
    const too_many = "SELECT id, amount_cents FROM sales WHERE store_id > 0";
    const serial_error: ?sql.Error = if (db.execute(too_many, &results[1])) |_| null else |err| err;
    try check(serial_error != null);
    db.workspace.query.lanes = .{ .ptr = &pool, .helpers = pool.count, .run = &Pool.runOpaque };
    if (db.execute(too_many, &results[1])) |_| return error.ExpectedFailure else |err| try check(err == serial_error.?);
    db.workspace.query.lanes = null;
    // Customer keys are many enough to resolve their labels on lanes.
    try check(lane_maps >= 12);
    std.debug.print("scan lanes contract: {d} assertions, {d} lane maps, {d} helper lanes in the pool\n", .{ assertions, lane_maps, pool.count });
}
