//! Star groups (exec.sig starGroup) and projected IN-subquery membership:
//! a fact table joined to several dimensions (and snowflake chains), each
//! filtered by its own conjuncts (integral compares, IN lists, text
//! conjuncts evaluated once per dictionary code), grouped by dimension
//! labels and fact keys, must return exactly what row evaluation returns.
//! The oracle adds a conjunct that reads two relations, which no kernel
//! takes. Checked on one thread and on every lane runner, with NULL fact
//! keys, NULL labels, an empty dimension, and after deletes and updates.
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
const n: usize = 70_000;
const dims: usize = 24576;
const work_rows: usize = 32768;

var db: Db = .{};
var results: [2]Db.Result = @splat(.{});
var result_memory: [2][8 << 20]u8 align(64) = undefined;
var workspace: [96 << 20]u8 align(64) = undefined;
var storage: [320 << 20]u8 align(64) = undefined;
var pool: Pool = .{};
var assertions: usize = 0;
var star_plans: usize = 0;
var compared: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("star groups assertion {d}\n", .{assertions});
        return error.StarGroupsContract;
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
        std.debug.print("star groups execution {s}: {s}\n", .{ @errorName(err), source });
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
    db.workspace.query.batch_min_rows = 4 * 16384;
    try run(source, 0);
}

/// `fast` against `oracle`, then `fast` on lane runners. `expect` says
/// whether `fast` must run as a star group.
fn compare(fast: []const u8, oracle: []const u8, expect: bool) !void {
    db.workspace.query.lanes = null;
    try run(oracle, 0);
    try check(db.workspace.query.stream_stats.star_plans == 0);
    const hooks = [_]struct { ptr: *anyopaque, helpers: usize, run: @TypeOf(&serialRun) }{
        .{ .ptr = &token, .helpers = 0, .run = &serialRun },
        .{ .ptr = &token, .helpers = 3, .run = &serialRun },
        .{ .ptr = &token, .helpers = 2, .run = &leadRun },
        .{ .ptr = &pool, .helpers = pool.count, .run = &Pool.runOpaque },
    };
    for (hooks, 0..) |hook, which| {
        db.workspace.query.lanes = if (hook.helpers == 0) null else .{ .ptr = hook.ptr, .helpers = hook.helpers, .run = hook.run };
        // The row-at-a-time kernel first, then a zone at a time.
        db.workspace.query.batch_min_rows = std.math.maxInt(usize);
        try run(fast, 1);
        try same();
        db.workspace.query.batch_min_rows = 0;
        try run(fast, 1);
        const plans = db.workspace.query.stream_stats.star_plans;
        if (expect and plans != 1) {
            std.debug.print("no star group (runner {d}): {s}\n", .{ which, fast });
            const stats = db.workspace.query.stream_stats;
            const info = @typeInfo(@TypeOf(stats)).@"struct";
            inline for (info.field_names, info.field_types) |name, T| {
                if (@typeInfo(T) == .int and @field(stats, name) != 0) std.debug.print(" {s}={d}", .{ name, @field(stats, name) });
            }
            std.debug.print("\n", .{});
        }
        if (expect) try check(plans == 1);
        star_plans += plans;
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
/// `shape` has one `{s}`: an extra conjunct, empty for the fast form and
/// a two-relation tautology for the oracle.
fn pair(comptime shape: []const u8, comptime oracle: []const u8, args: anytype, expect: bool) !void {
    try compare(try std.fmt.bufPrint(&fast_text, shape, args ++ .{""}), try std.fmt.bufPrint(&oracle_text, shape, args ++ .{" AND s.id + 0 * " ++ oracle ++ " <> -7"}), expect);
}

fn shapes(comptime facts: []const u8, r: std.Random, dense: bool) !void {
    const low = r.intRangeAtMost(i64, -300, 12_000);
    const customer = r.intRangeAtMost(i64, 1, 12_000);
    const price = r.intRangeAtMost(i64, 100, 700);
    // Two FKs, one a snowflake chain, text and IN-list dimension filters.
    try pair("SELECT r.name, cu.segment, COUNT(*), SUM(s.amount_cents), MAX(s.quantity) FROM " ++ facts ++
        " s JOIN stores st ON st.id = s.store_id JOIN regions r ON r.id = st.region_id JOIN customers cu ON cu.id = s.customer_id" ++
        " WHERE s.amount_cents BETWEEN {d} AND {d} AND r.name <> 'East' AND cu.segment IN ('Consumer', 'Corporate', 'Home Office') AND cu.id >= {d}{s}" ++
        " GROUP BY r.name, cu.segment ORDER BY 1, 2", "st.region_id", .{ low, low + 6000, customer }, dense);
    // Snowflake with a text predicate two levels out, COUNT(DISTINCT) and a fact key.
    try pair("SELECT c.name, s.discount_pct, COUNT(*), COUNT(DISTINCT s.customer_id), SUM(s.quantity) FROM " ++ facts ++
        " s JOIN products p ON p.id = s.product_id JOIN categories c ON c.id = p.category_id" ++
        " WHERE p.unit_price_cents BETWEEN {d} AND {d} AND c.name LIKE 'Category %'{s} GROUP BY c.name, s.discount_pct ORDER BY 1, 2",
        "p.category_id", .{ price, price + 400 }, dense and comptime std.mem.eql(u8, facts, "sales")); // a nullable fact key is declined
    // CASE inside the aggregate, a dimension id key.
    try pair("SELECT st.region_id, COUNT(*), SUM(CASE WHEN s.discount_pct > 0 THEN s.amount_cents ELSE 0 END), SUM(CASE WHEN s.quantity >= 4 THEN 1 END) FROM " ++ facts ++
        " s JOIN stores st ON st.id = s.store_id JOIN customers cu ON cu.id = s.customer_id" ++
        " WHERE s.customer_id BETWEEN {d} AND {d} AND cu.segment = 'Small Business'{s} GROUP BY st.region_id ORDER BY 1",
        "cu.id", .{ customer, customer + 8000 }, dense);
    // Linear-program aggregates (NULL columns in nsales), on a narrow key
    // range (few survivors per block: row-by-row programs) and a wide one.
    inline for (.{ 60, 9000 }) |width| {
        try pair("SELECT st.region_id, COUNT(*), SUM(s.amount_cents - s.quantity * 7), SUM(s.quantity * s.discount_pct), MAX(-s.amount_cents + 3) FROM " ++ facts ++
            " s JOIN stores st ON st.id = s.store_id JOIN customers cu ON cu.id = s.customer_id" ++
            " WHERE s.customer_id BETWEEN {d} AND {d} AND cu.segment <> 'Nobody'{s} GROUP BY st.region_id ORDER BY 1",
            "cu.id", .{ customer, customer + width }, dense);
    }
    // An empty dimension.
    try pair("SELECT r.name, COUNT(*), SUM(s.amount_cents) FROM " ++ facts ++
        " s JOIN stores st ON st.id = s.store_id JOIN regions r ON r.id = st.region_id JOIN customers cu ON cu.id = s.customer_id" ++
        " WHERE cu.segment = 'Nobody'{s} GROUP BY r.name ORDER BY 1", "st.region_id", .{}, false);
    // IN-subquery membership whose WHERE mixes a text code and an integral range.
    try pair("SELECT st.region_id, COUNT(*), SUM(s.amount_cents) FROM " ++ facts ++
        " s JOIN stores st ON st.id = s.store_id WHERE s.customer_id IN (SELECT cu.id FROM customers cu WHERE cu.segment = 'Consumer' AND cu.id >= {d})" ++
        " AND s.product_id IN (SELECT p.id FROM products p WHERE p.unit_price_cents <= {d} AND p.category_id IN (SELECT c.id FROM categories c WHERE c.name = 'Category 3'))" ++
        "{s} GROUP BY st.region_id ORDER BY 1", "st.region_id", .{ customer, price + 300 }, false);
}

/// filteredFold's HAVING pre-check (`<aggregate> <op> <integer>` on the raw
/// fold channel) against the same HAVING written so only the full
/// evaluation can answer it.
fn havings(comptime facts: []const u8, r: std.Random) !void {
    const low = r.intRangeAtMost(i64, 1, 15_000);
    const threshold = r.intRangeAtMost(i64, -2000, 60_000);
    const forms = [_][2][]const u8{
        .{ "SUM(s.amount_cents) > {d}", "SUM(s.amount_cents) + 0 > {d}" },
        .{ "{d} >= SUM(s.amount_cents)", "SUM(s.amount_cents) + 0 <= {d}" },
        .{ "COUNT(*) <> {d}", "COUNT(*) + 0 <> {d}" },
        .{ "COUNT(s.amount_cents) = {d}", "COUNT(s.amount_cents) + 0 = {d}" },
        .{ "MIN(s.quantity) < {d}", "MIN(s.quantity) + 0 < {d}" },
        .{ "MAX(s.amount_cents) >= {d}", "MAX(s.amount_cents) + 0 >= {d}" },
        .{ "SUM(s.quantity) <= {d}", "SUM(s.quantity) + 0 <= {d}" },
    };
    var fast_having: [96]u8 = undefined;
    var oracle_having: [96]u8 = undefined;
    inline for (forms, 0..) |form, index| {
        const value = switch (index) {
            2, 3 => @mod(threshold, 5),
            4 => @mod(threshold, 4),
            6 => @mod(threshold, 30),
            else => threshold,
        };
        const fast_test = try std.fmt.bufPrint(&fast_having, form[0], .{value});
        const oracle_test = try std.fmt.bufPrint(&oracle_having, form[1], .{value});
        const shape = "SELECT s.customer_id, SUM(s.amount_cents), COUNT(*), MIN(s.quantity), MAX(s.amount_cents) FROM " ++ facts ++
            " s WHERE s.customer_id BETWEEN {d} AND {d} AND s.discount_pct <> 5 GROUP BY s.customer_id HAVING {s} ORDER BY 1";
        try compare(try std.fmt.bufPrint(&fast_text, shape, .{ low, low + 3000, fast_test }),
            try std.fmt.bufPrint(&oracle_text, shape, .{ low, low + 3000, oracle_test }), false);
    }
}

fn round(comptime facts: []const u8, seed: u64, dense: bool) !void {
    var rng = std.Random.DefaultPrng.init(seed);
    for (0..3) |_| {
        try shapes(facts, rng.random(), dense);
        try havings(facts, rng.random());
    }
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = dims, .versions = dims * 2 });
    budgets[0] = .{ .rows = n + 64, .versions = 2 * n + 4096 };
    budgets[1] = .{ .rows = n + 64, .versions = 2 * n + 4096 };
    const refs = try Db.queryReferenceCount(work_rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("star groups fixture needs {d} storage bytes\n", .{bytes});
        return error.StarGroupsContract;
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
    try round("nsales", 2, true);
    // Directory holes, updated facts and a renamed dimension label.
    try exec("DELETE FROM sales WHERE id % 211 = 5");
    try exec("UPDATE sales SET amount_cents = amount_cents + 50000 WHERE id % 1013 = 1");
    try exec("DELETE FROM nsales WHERE id % 223 = 7");
    try exec("UPDATE customers SET segment = 'Consumer' WHERE id % 501 = 3");
    try exec("UPDATE regions SET name = 'Far East' WHERE id = 3");
    try round("sales", 3, true);
    try round("nsales", 4, true);
    try check(star_plans > 0);
    std.debug.print("PASS SQL star groups: {d} assertions, {d} statements on 4 runners, {d} star plans\n", .{ assertions, compared, star_plans });
}
