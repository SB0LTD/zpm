//! Dimension kernels under a WHERE they cannot prove
//! (docs/SQL_FILTERED_FOLDS.md, selectedDimensionGroups): every statement
//! whose WHERE is compact predicates of the fact table must return exactly
//! what row evaluation returns (the same WHERE spelled `col + 0 * (other / 1)`),
//! on one thread and on every lane runner, before and after fact summaries
//! of the whole table exist, and after deletes and updates.
const std = @import("std");
const sql = @import("sql");
const lanes_module = @import("lane_pool");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .tables = 8, .columns = 8, .rows_per_table = 2, .text_bytes = 24, .name_bytes = 32,
    .integer_bits = 32, .work_rows = 32768, .result_rows = 8192, .tx_writes = 16384,
    .compact_integral_scans = true, .block_presence_filters = true, .factorized_aggregates = true,
    .typed_grouped_aggregates = true, .dimension_group_ids = true, .dimension_distinct_groups = true,
    .summary_groups = 64, .relations = 8, .expr_nodes = 4096,
};
const Db = sql.Database(config);
const Pool = lanes_module.LanePool(7);
const n: usize = 140_000;
const dims: usize = 24576;
const work_rows: usize = 32768;

var db: Db = .{};
var results: [2]Db.Result = @splat(.{});
var result_memory: [2][8 << 20]u8 align(64) = undefined;
var workspace: [96 << 20]u8 align(64) = undefined;
var storage: [448 << 20]u8 align(64) = undefined;
var pool: Pool = .{};
var assertions: usize = 0;
var selected_plans: usize = 0;
var compared: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("filtered dimensions assertion {d}\n", .{assertions});
        return error.FilteredDimensionsContract;
    }
}

const Task = *const fn (arg: *anyopaque, lane: usize, lanes: usize) void;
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
fn leadRun(_: *anyopaque, wanted: usize, task: Task, arg: *anyopaque) usize {
    const lanes = wanted + 1;
    task(arg, 0, lanes);
    for (1..lanes) |lane| task(arg, lane, lanes);
    return lanes;
}
var token: u8 = 0;

fn run(source: []const u8, slot: usize) !void {
    db.workspace.query.read_stats = .{};
    db.workspace.query.stream_stats = .{};
    db.execute(source, &results[slot]) catch |err| {
        std.debug.print("filtered dimensions execution {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
}

fn same() !void {
    const a = &results[0];
    const b = &results[1];
    try check(a.row_count == b.row_count and a.column_count == b.column_count);
    for (0..a.row_count, 0..b.row_count) |x_index, y_index| for (0..a.column_count) |column| {
        try check(std.meta.activeTag(a.row(x_index)[column]) == std.meta.activeTag(b.row(y_index)[column]));
        try check(Db.compareCells(&a.row(x_index)[column], &b.row(y_index)[column]) == 0);
    };
}

fn exec(source: []const u8) !void {
    db.workspace.query.lanes = null;
    try run(source, 0);
}

/// `fast` against `oracle` (row evaluation), then `fast` on lane runners.
/// `expect` says whether `fast` must use a selected-rows dimension kernel.
fn compare(fast: []const u8, oracle: []const u8, expect: bool) !void {
    db.workspace.query.lanes = null;
    try run(oracle, 0);
    try check(db.workspace.query.stream_stats.selected_dimension_plans == 0);
    const hooks = [_]struct { ptr: *anyopaque, helpers: usize, run: @TypeOf(&serialRun) }{
        .{ .ptr = &token, .helpers = 0, .run = &serialRun },
        .{ .ptr = &token, .helpers = 3, .run = &serialRun },
        .{ .ptr = &token, .helpers = 2, .run = &leadRun },
        .{ .ptr = &pool, .helpers = pool.count, .run = &Pool.runOpaque },
    };
    for (hooks, 0..) |hook, which| {
        db.workspace.query.lanes = if (hook.helpers == 0) null else .{ .ptr = hook.ptr, .helpers = hook.helpers, .run = hook.run };
        try run(fast, 1);
        const plans = db.workspace.query.stream_stats.selected_dimension_plans;
        if (expect and plans != 1) std.debug.print("no selected dimension kernel (runner {d}): {s}\n", .{ which, fast });
        if (expect) try check(plans == 1);
        selected_plans += plans;
        same() catch |err| {
            std.debug.print("runner {d} differs ({d} vs {d} rows): {s}\n", .{ which, results[1].row_count, results[0].row_count, fast });
            return err;
        };
    }
    db.workspace.query.lanes = null;
    compared += 1;
}

var fast_text: [2048]u8 = undefined;
var oracle_text: [2048]u8 = undefined;
fn pair(comptime shape: []const u8, compact: []const u8, evaluated: []const u8, expect: bool) !void {
    try compare(try std.fmt.bufPrint(&fast_text, shape, .{compact}), try std.fmt.bufPrint(&oracle_text, shape, .{evaluated}), expect);
}

const Filter = struct { compact: []const u8, evaluated: []const u8, expect: bool };

fn shapes(comptime facts: []const u8, filter: Filter, dense: bool) !void {
    // dimensionDistinctGroup: COUNT(DISTINCT) by a dimension chain label.
    try pair("SELECT c.name, COUNT(*), COUNT(DISTINCT s.customer_id), COUNT(DISTINCT s.store_id), SUM(s.amount_cents) FROM " ++ facts ++
        " s JOIN products p ON p.id = s.product_id JOIN categories c ON c.id = p.category_id WHERE {s} GROUP BY c.name ORDER BY c.name",
        filter.compact, filter.evaluated, filter.expect and dense);
    // dimensionGroup: dimension label and fact key.
    try pair("SELECT cu.segment, s.discount_pct, COUNT(*), SUM(s.amount_cents), SUM(s.quantity) FROM " ++ facts ++
        " s JOIN customers cu ON cu.id = s.customer_id WHERE {s} GROUP BY cu.segment, s.discount_pct ORDER BY cu.segment, s.discount_pct",
        filter.compact, filter.evaluated, filter.expect and dense);
    // dimensionGroup with formatted DATE keys.
    try pair("SELECT r.name, to_char(s.sale_date, 'YYYY-MM') AS month, COUNT(*), SUM(s.amount_cents) FROM " ++ facts ++
        " s JOIN stores st ON st.id = s.store_id JOIN regions r ON r.id = st.region_id WHERE {s} GROUP BY r.name, to_char(s.sale_date, 'YYYY-MM') ORDER BY 1, 2",
        filter.compact, filter.evaluated, false);
    // Two dimensions, DISTINCT members, HAVING and LIMIT.
    try pair("SELECT p.id, c.name, COUNT(*), SUM(s.quantity), COUNT(DISTINCT s.customer_id) FROM " ++ facts ++
        " s JOIN products p ON p.id = s.product_id JOIN categories c ON c.id = p.category_id WHERE {s} GROUP BY p.id, c.name HAVING COUNT(*) >= 3 ORDER BY SUM(s.amount_cents) DESC, p.id LIMIT 25",
        filter.compact, filter.evaluated, false);
    try pair("SELECT cu.segment, r.name, COUNT(*), MIN(s.quantity), SUM(s.amount_cents) FROM " ++ facts ++
        " s JOIN stores st ON st.id = s.store_id JOIN customers cu ON cu.id = s.customer_id JOIN regions r ON r.id = st.region_id WHERE {s} GROUP BY cu.segment, r.name ORDER BY 1, 2",
        filter.compact, filter.evaluated, false);
}

fn round(comptime facts: []const u8, seed: u64, dense: bool) !void {
    var rng = std.Random.DefaultPrng.init(seed);
    const r = rng.random();
    var a: [512]u8 = undefined;
    var b: [512]u8 = undefined;
    // The summaries' declined tautology selects every live row.
    try shapes(facts, .{ .compact = "s.id + 0 <> -7", .evaluated = "s.id + 0 * (s.id / 1) <> -7", .expect = true }, dense);
    for (0..3) |_| {
        const low = r.intRangeAtMost(i64, -300, 15_000);
        const day = r.intRangeAtMost(i64, 0, 600);
        try shapes(facts, .{
            .compact = try std.fmt.bufPrint(&a, "s.amount_cents BETWEEN {d} AND {d}", .{ low, low + 4000 }),
            .evaluated = try std.fmt.bufPrint(&b, "s.amount_cents + 0 * (s.id / 1) BETWEEN {d} AND {d}", .{ low, low + 4000 }),
            .expect = true,
        }, dense);
        try shapes(facts, .{
            .compact = try std.fmt.bufPrint(&a, "s.customer_id BETWEEN {d} AND {d} AND s.quantity * 2 > 5 AND s.id <> 17", .{ day * 20, day * 20 + 9000 }),
            .evaluated = try std.fmt.bufPrint(&b, "s.customer_id + 0 * (s.id / 1) BETWEEN {d} AND {d} AND s.quantity * 2 + 0 * (s.id / 1) > 5 AND s.id + 0 * (s.id / 1) <> 17", .{ day * 20, day * 20 + 9000 }),
            .expect = true,
        }, dense);
    }
    // An empty selection.
    try shapes(facts, .{ .compact = "s.amount_cents < -1000", .evaluated = "s.amount_cents + 0 * (s.id / 1) < -1000", .expect = false }, dense);
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = dims, .versions = dims * 2 });
    budgets[0] = .{ .rows = n + 64, .versions = 2 * n + 4096 };
    budgets[1] = .{ .rows = n + 64, .versions = 2 * n + 4096 };
    const refs = try Db.queryReferenceCount(work_rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("filtered dimensions fixture needs {d} storage bytes\n", .{bytes});
        return error.FilteredDimensionsContract;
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
    try round("sales", 1, true);
    // Whole-table fact summaries now exist; partial selections must not use them.
    try exec("SELECT c.name, COUNT(*), COUNT(DISTINCT s.customer_id), COUNT(DISTINCT s.store_id), SUM(s.amount_cents) FROM sales s JOIN products p ON p.id = s.product_id JOIN categories c ON c.id = p.category_id GROUP BY c.name ORDER BY c.name");
    try exec("SELECT cu.segment, s.discount_pct, COUNT(*), SUM(s.amount_cents), SUM(s.quantity) FROM sales s JOIN customers cu ON cu.id = s.customer_id GROUP BY cu.segment, s.discount_pct ORDER BY cu.segment, s.discount_pct");
    try round("sales", 2, true);
    try round("nsales", 3, false);
    // Directory holes and updated values.
    try exec("DELETE FROM sales WHERE id % 211 = 5");
    try exec("UPDATE sales SET amount_cents = amount_cents + 50000 WHERE id % 1013 = 1");
    try exec("DELETE FROM nsales WHERE id % 223 = 7");
    try round("sales", 4, false);
    try round("nsales", 5, false);
    try check(selected_plans > 0);
    std.debug.print("PASS SQL filtered dimensions: {d} assertions, {d} statements on 4 runners, {d} selected-rows dimension plans\n", .{ assertions, compared, selected_plans });
}
