//! Top-N and late materialisation (src/core/sql/top_n.sig).
//!
//! Every shape runs once without LIMIT/OFFSET: the written operator then
//! projects every group or row and sorts them all. The same shape then runs
//! with several LIMIT/OFFSET pairs and must return that full answer's slice
//! on its ORDER BY keys, each row one of the full answer's rows with those
//! keys: as in PostgreSQL, whose Sort under a LIMIT switches to a bounded
//! heap past twice the bound and leaves ties in the heap's order. The
//! contract covers grouped heaps (one and several keys, NULL keys, text keys
//! and COLLATE "C", HAVING, ORDER BY aggregates not in the output, ties on
//! every key, DESC, NULLS FIRST/LAST, OFFSET, a heap past its capacity) and
//! joined row heaps that read only their ORDER BY columns for losing rows.
//! It proves the heaps ran where they apply, that errors raised by any group
//! are still raised, and repeats everything after committed changes.
const std = @import("std");
const sql = @import("sql");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .tables = 8, .columns = 10, .rows_per_table = 2, .text_bytes = 24, .name_bytes = 32,
    .integer_bits = 32, .work_rows = 32768, .result_rows = 32768, .tx_writes = 16384,
    .compact_integral_scans = true, .block_presence_filters = true, .factorized_aggregates = true,
    .typed_grouped_aggregates = true, .dimension_group_ids = true, .dimension_distinct_groups = true,
    .summary_groups = 64, .nulls_first_ascending = false, .relations = 8, .expr_nodes = 4096,
    .fact_summaries = 12, .fact_summary_bytes = 8 << 20, .fact_dictionary_bytes = 1 << 20, .fact_summary_rows = 1024,
};
const Db = sql.Database(config);
const n: usize = 30_011;
const customers: usize = 6000;
const dims: usize = 8192;
const work_rows: usize = 32_768;
const width = 10;

var db: Db = .{};
var result: Db.Result = .{};
var result_memory: [64 << 20]u8 align(64) = undefined;
var workspace: [96 << 20]u8 align(64) = undefined;
var storage: [192 << 20]u8 align(64) = undefined;
var assertions: usize = 0;
var expected: [32768][width]Db.Cell = undefined;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("top-n assertion {d}\n", .{assertions});
        return error.TopNContract;
    }
}

fn exec(source: []const u8) !void {
    db.workspace.query.read_stats = .{};
    db.workspace.query.stream_stats = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("top-n execution {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
}

const Kind = enum { groups, rows };
const Case = struct { kind: Kind, columns: usize, query: []const u8, keys: []const u8 = &.{} };

const join = " FROM sales s JOIN stores st ON st.id=s.store_id JOIN products p ON p.id=s.product_id JOIN customers cu ON cu.id=s.customer_id";

const cases = [_]Case{
    // Top customers by revenue (many groups), and their ties on counts.
    .{ .kind = .groups, .columns = 2, .query = "SELECT s.customer_id, SUM(s.amount_cents) AS r FROM sales s WHERE s.id <> -1 GROUP BY s.customer_id ORDER BY r DESC", .keys = &.{1} },
    .{ .kind = .groups, .columns = 2, .query = "SELECT s.customer_id, COUNT(*) AS c FROM sales s GROUP BY s.customer_id ORDER BY c", .keys = &.{1} },
    .{ .kind = .groups, .columns = 2, .query = "SELECT s.customer_id, COUNT(*) AS c FROM sales s GROUP BY s.customer_id ORDER BY c DESC, s.customer_id DESC", .keys = &.{1, 0} },
    // Several keys; ORDER BY output positions and mixed directions.
    .{ .kind = .groups, .columns = 4, .query = "SELECT s.store_id, s.discount_pct, COUNT(*), SUM(s.quantity) FROM sales s GROUP BY s.store_id, s.discount_pct ORDER BY 4 DESC, 3", .keys = &.{3, 2} },
    .{ .kind = .groups, .columns = 3, .query = "SELECT s.discount_pct, s.store_id, MAX(s.amount_cents) FROM sales s WHERE s.quantity > 2 GROUP BY s.discount_pct, s.store_id ORDER BY 1 DESC, 3", .keys = &.{0, 2} },
    // A NULL group key, both NULL placements, ties on the aggregate.
    .{ .kind = .groups, .columns = 2, .query = "SELECT s.bonus, COUNT(*) FROM sales s GROUP BY s.bonus ORDER BY s.bonus DESC NULLS FIRST", .keys = &.{0} },
    .{ .kind = .groups, .columns = 2, .query = "SELECT s.bonus, COUNT(*) FROM sales s GROUP BY s.bonus ORDER BY s.bonus NULLS LAST", .keys = &.{0} },
    .{ .kind = .groups, .columns = 3, .query = "SELECT s.bonus, MIN(s.quantity), COUNT(*) FROM sales s GROUP BY s.bonus ORDER BY 2, 1 DESC NULLS LAST", .keys = &.{1, 0} },
    // Text keys: plain, COLLATE "C", and a text key with NULLs.
    .{ .kind = .groups, .columns = 2, .query = "SELECT s.label, SUM(s.amount_cents) FROM sales s GROUP BY s.label ORDER BY s.label DESC", .keys = &.{0} },
    .{ .kind = .groups, .columns = 2, .query = "SELECT s.label, COUNT(*) FROM sales s GROUP BY s.label ORDER BY s.label COLLATE \"C\" NULLS FIRST", .keys = &.{0} },
    .{ .kind = .groups, .columns = 3, .query = "SELECT s.label, COUNT(*), MAX(s.quantity) FROM sales s GROUP BY s.label ORDER BY 3 DESC, s.label COLLATE \"C\" DESC", .keys = &.{2, 0} },
    // Dimension text groups, and the top customers with their text columns.
    .{ .kind = .groups, .columns = 4, .query = "SELECT cu.segment, cu.tier, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN customers cu ON cu.id=s.customer_id GROUP BY cu.segment, cu.tier ORDER BY 4 DESC", .keys = &.{3} },
    .{ .kind = .groups, .columns = 4, .query = "SELECT cu.id, cu.segment, cu.tier, SUM(s.amount_cents) AS r FROM sales s JOIN customers cu ON cu.id=s.customer_id GROUP BY cu.id, cu.segment, cu.tier ORDER BY r DESC, cu.id", .keys = &.{3, 0} },
    .{ .kind = .groups, .columns = 3, .query = "SELECT c.name, p.brand, SUM(s.amount_cents) FROM sales s JOIN products p ON p.id=s.product_id JOIN categories c ON c.id=p.category_id GROUP BY c.name, p.brand ORDER BY 3 DESC", .keys = &.{2} },
    // HAVING, ORDER BY aggregates outside the select list, expressions.
    .{ .kind = .groups, .columns = 3, .query = "SELECT s.product_id, COUNT(*), SUM(s.amount_cents) FROM sales s GROUP BY s.product_id HAVING COUNT(*) > 30 ORDER BY SUM(s.amount_cents) DESC", .keys = &.{2} },
    .{ .kind = .groups, .columns = 1, .query = "SELECT s.store_id FROM sales s GROUP BY s.store_id ORDER BY AVG(s.quantity) DESC, MAX(s.amount_cents)", .keys = &.{} },
    .{ .kind = .groups, .columns = 2, .query = "SELECT s.customer_id % 100 AS k, SUM(s.quantity) - COUNT(*) FROM sales s GROUP BY s.customer_id % 100 ORDER BY 2 DESC", .keys = &.{1} },
    // Small dense domains and a date-like key.
    .{ .kind = .groups, .columns = 2, .query = "SELECT s.discount_pct, SUM(s.amount_cents) FROM sales s GROUP BY s.discount_pct ORDER BY 2 DESC", .keys = &.{1} },
    .{ .kind = .groups, .columns = 2, .query = "SELECT s.day_key, COUNT(*) FROM sales s WHERE s.id <> -1 GROUP BY s.day_key ORDER BY 2 DESC", .keys = &.{1} },
    // Late groups: only the ORDER BY aggregates finish for losing groups.
    .{ .kind = .groups, .columns = 4, .query = "SELECT s.customer_id, COUNT(*), MAX(s.label), SUM(s.quantity) AS q FROM sales s GROUP BY s.customer_id ORDER BY q DESC, 2", .keys = &.{3, 1} },
    .{ .kind = .groups, .columns = 4, .query = "SELECT cu.segment, s.customer_id, MIN(s.amount_cents), COUNT(*) FROM sales s JOIN customers cu ON cu.id=s.customer_id GROUP BY cu.segment, s.customer_id ORDER BY 4, 3 DESC", .keys = &.{3, 2} },
    // Joined rows: text dimension columns materialised for the survivors.
    .{ .kind = .rows, .columns = 5, .query = "SELECT s.id, s.amount_cents, st.size_class, p.brand, cu.segment" ++ join ++ " ORDER BY s.amount_cents DESC, s.id", .keys = &.{1, 0} },
    .{ .kind = .rows, .columns = 5, .query = "SELECT s.id, s.quantity, st.size_class, p.brand, cu.tier" ++ join ++ " ORDER BY s.quantity DESC", .keys = &.{1} },
    .{ .kind = .rows, .columns = 4, .query = "SELECT s.id, s.bonus, p.brand, cu.segment" ++ join ++ " WHERE s.discount_pct > 5 ORDER BY s.bonus NULLS FIRST", .keys = &.{1} },
    .{ .kind = .rows, .columns = 4, .query = "SELECT s.id, s.bonus, p.brand, cu.segment" ++ join ++ " ORDER BY s.bonus DESC NULLS LAST, s.amount_cents", .keys = &.{1} },
    .{ .kind = .rows, .columns = 4, .query = "SELECT s.id, p.brand, s.amount_cents, cu.segment" ++ join ++ " ORDER BY p.brand DESC, s.amount_cents", .keys = &.{1, 2} },
    .{ .kind = .rows, .columns = 4, .query = "SELECT s.id, s.label, st.size_class, cu.segment" ++ join ++ " ORDER BY s.label COLLATE \"C\" DESC, s.id", .keys = &.{1, 0} },
    // One table, every column.
    .{ .kind = .rows, .columns = 10, .query = "SELECT * FROM sales s WHERE s.id <> -1 ORDER BY s.amount_cents DESC", .keys = &.{7} },
    .{ .kind = .rows, .columns = 10, .query = "SELECT * FROM sales s ORDER BY s.quantity, s.discount_pct DESC", .keys = &.{5, 6} },
    // One table under a WHERE the compact masks decide, or one they do not.
    .{ .kind = .rows, .columns = 10, .query = "SELECT * FROM sales s WHERE s.discount_pct IN (0, 10) AND s.quantity >= 3 ORDER BY s.amount_cents", .keys = &.{7} },
    .{ .kind = .rows, .columns = 2, .query = "SELECT s.id, s.quantity FROM sales s WHERE s.store_id < 50 AND s.id <> 7 ORDER BY s.quantity DESC", .keys = &.{1} },
    .{ .kind = .rows, .columns = 2, .query = "SELECT s.id, s.amount_cents FROM sales s WHERE s.bonus > 5 ORDER BY s.amount_cents DESC", .keys = &.{1} },
    .{ .kind = .rows, .columns = 4, .query = "SELECT s.id, s.quantity, s.discount_pct, s.store_id FROM sales s WHERE s.id <> -1 ORDER BY s.quantity DESC, s.discount_pct, s.store_id DESC", .keys = &.{1, 2, 3} },
    .{ .kind = .rows, .columns = 3, .query = "SELECT s.id, s.discount_pct, s.quantity FROM sales s WHERE s.store_id >= 20 ORDER BY s.discount_pct, s.quantity", .keys = &.{1, 2} },
};

const Page = struct { limit: usize, offset: usize };
const pages = [_]Page{
    .{ .limit = 1, .offset = 0 },   .{ .limit = 10, .offset = 0 },  .{ .limit = 20, .offset = 7 },
    .{ .limit = 10, .offset = 500 }, .{ .limit = 64, .offset = 1 },  .{ .limit = 3, .offset = 4090 },
    .{ .limit = 0, .offset = 2 },   .{ .limit = 300, .offset = 4000 }, .{ .limit = 50, .offset = 7000 },
    .{ .limit = 50, .offset = 5000 },
};

var text: [2048]u8 = undefined;
var heaps: usize = 0;
var late: usize = 0;
var projected: usize = 0;
var grouped_late: usize = 0;
var spilled: usize = 0;

fn compare() !void {
    for (cases, 0..) |case, index| {
        const columns = @min(case.columns, width);
        try exec(case.query);
        const rows = result.row_count;
        try check(rows <= expected.len);
        for (expected[0..rows], 0..rows) |*want, row_index| @memcpy(want[0..columns], result.row(row_index)[0..columns]);
        for (pages) |page| {
            try exec(try std.fmt.bufPrint(&text, "{s} LIMIT {d} OFFSET {d}", .{ case.query, page.limit, page.offset }));
            const stats = db.workspace.query.stream_stats;
            if (case.kind == .groups and page.limit != 0 and page.limit + page.offset <= 4096 and stats.top_group_plans != 0) heaps += 1;
            if (case.kind == .groups and page.limit + page.offset > 4096) try check(stats.top_group_plans == 0);
            if (stats.late_rejected_rows != 0 or stats.late_probe_skips != 0) late += 1;
            if (db.workspace.query.read_stats.projected_topk_scans != 0) projected += 1;
            if (stats.top_group_late != 0) grouped_late += 1;
            if (page.limit != 0 and page.limit + page.offset > 256 and db.workspace.query.read_stats.projected_topk_scans != 0) spilled += 1;
            const first = @min(page.offset, rows);
            const count = @min(page.limit, rows - first);
            if (result.row_count != count) std.debug.print("top-n case {d} limit {d} offset {d}: {d} rows, expected {d}\n", .{ index, page.limit, page.offset, result.row_count, count });
            try check(result.row_count == count);
            for (0..count) |row_index| {
                const got = result.row(row_index)[0..columns];
                const at = first + row_index;
                // The ORDER BY keys of the page are the full answer's.
                for (case.keys) |column| {
                    if (Db.compareCells(&expected[at][column], &got[column]) != 0) std.debug.print("top-n case {d} limit {d} offset {d}: row {d} key column {d} differs\n", .{ index, page.limit, page.offset, at, column });
                    try check(Db.compareCells(&expected[at][column], &got[column]) == 0);
                }
                // The row is one of the full answer's rows with those keys:
                // PostgreSQL's bounded heap sort (LIMIT) leaves ties in its
                // own order, not the full sort's (tuplesort.c).
                var low = at;
                var high = at + 1;
                if (case.keys.len == 0) {
                    low = 0;
                    high = rows;
                } else {
                    while (low > 0 and sameKeys(case.keys, &expected[low - 1], &expected[at])) low -= 1;
                    while (high < rows and sameKeys(case.keys, &expected[high], &expected[at])) high += 1;
                }
                var member = false;
                for (expected[low..high]) |*want| {
                    if (sameRow(want[0..columns], got)) {
                        member = true;
                        break;
                    }
                }
                if (!member) std.debug.print("top-n case {d} limit {d} offset {d}: row {d} is not in the full answer\n", .{ index, page.limit, page.offset, at });
                try check(member);
            }
        }
    }
}

fn sameKeys(keys: []const u8, a: *const [width]Db.Cell, b: *const [width]Db.Cell) bool {
    for (keys) |column| if (Db.compareCells(&a[column], &b[column]) != 0) return false;
    return true;
}

fn sameRow(a: []const Db.Cell, b: []const Db.Cell) bool {
    for (a, b) |*x, *y| if (Db.compareCells(x, y) != 0) return false;
    return true;
}

/// A group whose HAVING or projection fails fails the statement even when
/// the heap would have dropped it.
fn rejects(source: []const u8, wanted: anyerror) !void {
    if (db.execute(source, &result)) |_| return error.TopNExpectedFailure else |err| try check(err == wanted);
}

const sales_sql =
    "INSERT INTO sales SELECT i, (i * 1103515245) % 2147483647 % 1000 + 1, (i * 950706376) % 2147483647 % 200 + 1, " ++
    "(i * 742938285) % 2147483647 % 6000 + 1, 20250101 + (i % 28)::int, " ++
    "(i * 1226874159) % 2147483647 % 7 + 1, (i * 630360016) % 2147483647 % 4 * 5, " ++
    "((i * 1226874159) % 2147483647 % 7 + 1) * (100 + (((i * 1103515245) % 2147483647 % 1000 + 1) * 7919) % 10000) * (100 - (i * 630360016) % 2147483647 % 4 * 5) / 100, " ++
    "CASE WHEN i % 13 = 0 THEN NULL ELSE (i * 48271) % 2147483647 % 40 END, " ++
    "CASE WHEN i % 17 = 0 THEN NULL WHEN i % 3 = 0 THEN 'b' || (i % 29) WHEN i % 3 = 1 THEN 'B' || (i % 31) ELSE '_a' || (i % 23) END " ++
    "FROM generate_series({d}::bigint, {d}) i";

pub fn main(init: std.process.Init) !void {
    _ = init;
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = dims, .versions = dims * 2 });
    budgets[0] = .{ .rows = n + 4096, .versions = n + 16384 };
    const refs = try Db.queryReferenceCount(work_rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("top-n fixture needs {d} storage bytes\n", .{bytes});
        return error.TopNContract;
    }
    try db.bindMemoryFor(&storage, budgets, refs);
    try db.bindWorkspaceMemory(&workspace, work_rows);
    try result.bindMemory(&result_memory, 32768);

    try exec("CREATE TABLE sales(id BIGINT PRIMARY KEY,product_id INT NOT NULL,store_id INT NOT NULL,customer_id INT NOT NULL,day_key INT NOT NULL,quantity INT NOT NULL,discount_pct INT NOT NULL,amount_cents BIGINT NOT NULL,bonus BIGINT,label TEXT)");
    try exec("CREATE TABLE stores(id INT PRIMARY KEY,region_id INT NOT NULL,size_class TEXT NOT NULL)");
    try exec("CREATE TABLE categories(id INT PRIMARY KEY,name TEXT NOT NULL)");
    try exec("CREATE TABLE products(id INT PRIMARY KEY,category_id INT NOT NULL,brand TEXT NOT NULL)");
    try exec("CREATE TABLE customers(id INT PRIMARY KEY,segment TEXT,tier TEXT NOT NULL)");
    try exec("INSERT INTO stores SELECT s, s % 5 + 1, CASE WHEN s % 3 = 0 THEN 'L' WHEN s % 3 = 1 THEN 'm' ELSE 'M' END FROM generate_series(1, 200) s");
    try exec("INSERT INTO categories SELECT c, 'Category ' || lpad(c::text, 2, '0') FROM generate_series(1, 20) c");
    try exec("INSERT INTO products SELECT p, p % 20 + 1, CASE WHEN p % 2 = 0 THEN 'brand ' ELSE 'Brand ' END || (p % 37) FROM generate_series(1, 1000) p");
    try exec(try std.fmt.bufPrint(&text, "INSERT INTO customers SELECT c, CASE WHEN c % 97 = 0 THEN NULL WHEN c % 4 = 0 THEN 'Consumer' WHEN c % 4 = 1 THEN 'corporate' " ++
        "WHEN c % 4 = 2 THEN 'Home Office' ELSE 'Small Business' END, CASE WHEN c % 3 = 0 THEN 'Gold' ELSE 'Silver' END FROM generate_series(1, {d}) c", .{customers}));
    var low: usize = 1;
    while (low <= n) : (low += 7000) {
        const high = @min(low + 6999, n);
        try exec(try std.fmt.bufPrint(&text, sales_sql, .{ low, high }));
    }

    try compare();
    try rejects("SELECT s.store_id, COUNT(*) FROM sales s GROUP BY s.store_id HAVING 1 / (s.store_id - 177) >= 0 ORDER BY 2 DESC LIMIT 3", error.DivisionByZero);
    try rejects("SELECT s.store_id, 10 / (s.store_id - 3) FROM sales s GROUP BY s.store_id ORDER BY s.store_id DESC LIMIT 2", error.DivisionByZero);
    try rejects("SELECT s.store_id, COUNT(*), 10 / (s.store_id - 3) FROM sales s GROUP BY s.store_id ORDER BY 2 DESC LIMIT 2", error.DivisionByZero);
    // Committed changes: appended rows, changed measures and keys, holes.
    try exec(try std.fmt.bufPrint(&text, sales_sql, .{ n + 1, n + 900 }));
    try exec("UPDATE sales SET quantity = quantity + 1, amount_cents = amount_cents + 17, bonus = NULL WHERE id % 501 = 3");
    try exec("UPDATE customers SET tier = 'Gold' WHERE id % 5 = 0");
    try exec("DELETE FROM sales WHERE id % 211 = 5");
    try compare();
    if (heaps < 100 or late < 8 or projected < 8 or grouped_late < 8 or spilled < 8) std.debug.print("top-n: {d} grouped heaps, {d} late joined pages, {d} projected scans, {d} late grouped pages, {d} spilled scans\n", .{ heaps, late, projected, grouped_late, spilled });
    try check(heaps >= 100);
    try check(late >= 8);
    try check(projected >= 8);
    try check(grouped_late >= 8);
    try check(spilled >= 8);
    std.debug.print("{{\"suite\":\"sql-top-n\",\"pass\":true,\"assertions\":{d},\"grouped_heaps\":{d},\"late_pages\":{d},\"projected_scans\":{d},\"late_grouped\":{d}}}\n", .{ assertions, heaps, late, projected, grouped_late });
}
