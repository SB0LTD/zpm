//! Narrow committed scan projection (docs/SQL_NARROW_SCAN.md).
//!
//! The fixture follows the reviewer's star schema generator (multiplicative
//! hashes modulo 2^31-1) at a contract size. The contract proves:
//! - each integral column stores exactly its published hull at the minimum
//!   byte width (1, 2, 4 or raw 8), and every slot decodes to its value;
//! - the dense kernels read exactly rows x (narrow widths) bytes of scan
//!   columns and visit every row once (deterministic counters, no lanes);
//! - hand-written oracle loops over the same narrow columns, with no SQL
//!   machinery, produce the SQL answers of the six star-schema queries, the
//!   formatted-month query and the two-predicate filter, before and after
//!   deletes punch holes into the fact directory;
//! - re-encoding is amortized (at most 3 + 8 + 16 + 32 rewrites of a
//!   column) under a hull that grows on both sides, and is exact up to i64;
//! - TEXT dictionaries hold exact byte strings, fail closed on overflow, and
//!   dimension maps built from them equal the version-row maps.
const std = @import("std");
const sql = @import("sql");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .tables = 10, .columns = 8, .rows_per_table = 2, .text_bytes = 24, .name_bytes = 32,
    .integer_bits = 32, .work_rows = 32768, .result_rows = 8192, .tx_writes = 16384,
    .compact_integral_scans = true, .block_presence_filters = true, .factorized_aggregates = true,
    .typed_grouped_aggregates = true, .dimension_group_ids = true, .dimension_distinct_groups = true,
    .summary_groups = 64, .nulls_first_ascending = false, .relations = 8, .expr_nodes = 4096,
};
const Db = sql.Database(config);
const n: usize = 60_003;
const customer_count: usize = 20_000;
const dims: usize = 24_576;
const work_rows: usize = 32_768;
const filter_rows: usize = 50_000;

var db: Db = .{};
var result: Db.Result = .{};
var result_memory: [8 << 20]u8 align(64) = undefined;
var workspace: [96 << 20]u8 align(64) = undefined;
var storage: [320 << 20]u8 align(64) = undefined;
var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("narrow scan assertion {d}\n", .{assertions});
        return error.NarrowScanContract;
    }
}

fn exec(source: []const u8) !void {
    db.workspace.query.read_stats = .{};
    db.workspace.query.stream_stats = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("narrow scan execution {s}: {s}\n", .{ @errorName(err), source });
        return err;
    };
}

// ---- the generator ---------------------------------------------------------

fn hash(i: u64, factor: u64) u64 {
    return i * factor % 2147483647;
}
fn productOf(i: u64) i64 {
    return @intCast(hash(i, 1103515245) % 1000 + 1);
}
fn storeOf(i: u64) i64 {
    return @intCast(hash(i, 950706376) % 200 + 1);
}
fn customerOf(i: u64) i64 {
    return @intCast(hash(i, 742938285) % customer_count + 1);
}
fn dayOf(i: u64) i64 {
    return @intCast(hash(i, 1583458089) % 730);
}
fn quantityOf(i: u64) i64 {
    return @intCast(hash(i, 1226874159) % 7 + 1);
}
fn discountOf(i: u64) i64 {
    return @intCast(hash(i, 630360016) % 4 * 5);
}
fn amountOf(i: u64) i64 {
    const price: i64 = 100 + @mod(productOf(i) * 7919, 10000);
    return @divTrunc(quantityOf(i) * price * (100 - discountOf(i)), 100);
}

const sales_sql =
    "INSERT INTO sales SELECT i, (i * 1103515245) % 2147483647 % 1000 + 1, (i * 950706376) % 2147483647 % 200 + 1, " ++
    "(i * 742938285) % 2147483647 % 20000 + 1, DATE '2025-01-01' + ((i * 1583458089) % 2147483647 % 730)::int, " ++
    "(i * 1226874159) % 2147483647 % 7 + 1, (i * 630360016) % 2147483647 % 4 * 5, " ++
    "((i * 1226874159) % 2147483647 % 7 + 1) * (100 + (((i * 1103515245) % 2147483647 % 1000 + 1) * 7919) % 10000) * (100 - (i * 630360016) % 2147483647 % 4 * 5) / 100 " ++
    "FROM generate_series({d}::bigint, {d}) i";

const regions = [_][]const u8{ "North", "South", "East", "West", "Central" };
const segments = [_][]const u8{ "Consumer", "Corporate", "Home Office", "Small Business" };

/// customers.segment, NULL for every 97th customer.
fn segmentOf(customer: i64) ?usize {
    if (@mod(customer, 97) == 0) return null;
    return @intCast(@mod(customer, 4));
}

// ---- table access ------------------------------------------------------------

const Sales = struct {
    const id = 0;
    const product = 1;
    const store = 2;
    const customer = 3;
    const day = 4;
    const quantity = 5;
    const discount = 6;
    const amount = 7;
};

fn table(index: usize) *const @TypeOf(db.tables[0]) {
    return &db.tables[index];
}

fn live(t: anytype, slot: usize) bool {
    return t.scan_live[slot] != 0;
}

fn minimalWidth(low: i64, high: i64) u8 {
    const span: u128 = @intCast(@as(i128, high) - low);
    if (span <= 0xff) return 1;
    if (span <= 0xffff) return 2;
    if (span <= 0xffffffff) return 4;
    return 8;
}

fn integerOf(cell: *const Db.Cell) i128 {
    return switch (cell.*) {
        .integer => |value| value,
        .numeric => |value| blk: {
            std.debug.assert(value.dscale == 0);
            const magnitude: i128 = @intCast(value.coef());
            break :blk if (value.negative) -magnitude else magnitude;
        },
        else => unreachable,
    };
}

fn textOf(cell: *const Db.Cell) ?[]const u8 {
    return switch (cell.*) {
        .text => |*value| value.slice(),
        .null_value => null,
        else => unreachable,
    };
}

// ---- codec and value checks --------------------------------------------------

fn checkCodecs() !void {
    const sales = table(0);
    var low: [8]i64 = @splat(std.math.maxInt(i64));
    var high: [8]i64 = @splat(std.math.minInt(i64));
    var day_base: i64 = 0;
    for (0..sales.scan_high) |slot| {
        if (!live(sales, slot)) continue;
        const i: u64 = @intCast(Db.scanValue(sales, Sales.id, slot));
        if (day_base == 0) day_base = Db.scanValue(sales, Sales.day, slot) - dayOf(i);
        const expected = [8]i64{ @intCast(i), productOf(i), storeOf(i), customerOf(i), day_base + dayOf(i), quantityOf(i), discountOf(i), amountOf(i) };
        for (expected, 0..) |value, column| {
            try check(Db.scanValue(sales, column, slot) == value);
            low[column] = @min(low[column], value);
            high[column] = @max(high[column], value);
        }
    }
    var narrow_bytes: usize = 0;
    for (0..8) |column| {
        const codec = sales.scan_codec[column];
        try check(codec.known and codec.low == low[column] and codec.high == high[column]);
        try check(codec.width == minimalWidth(low[column], high[column]));
        if (column != Sales.id) narrow_bytes += codec.width;
    }
    // The reviewer's fact row without its key is 2+1+2+2+1+1+4 = 13 bytes
    // on the full dataset; this fixture's hull decides its own widths.
    std.debug.print("narrow fact widths: {d} bytes per row without the key\n", .{narrow_bytes});
    try check(narrow_bytes >= 11 and narrow_bytes <= 13);
}

fn checkReencode() !void {
    var text: [512]u8 = undefined;
    // A hull growing on both sides: v_k = (-1)^k * k * 997.
    var expected_sum: i128 = 0;
    var k: i64 = 1;
    while (k <= 4000) : (k += 1) {
        const value = (if (@mod(k, 2) == 0) k else -k) * 997;
        expected_sum += value;
        try exec(try std.fmt.bufPrint(&text, "INSERT INTO spread VALUES ({d}, {d})", .{ k, value }));
    }
    const spread = table(7);
    const codec = spread.scan_codec[1];
    try check(codec.width == minimalWidth(codec.low, codec.high) and codec.reencodes <= 3 + 8 + 16 + 32);
    try exec("SELECT SUM(v), MIN(v), MAX(v) FROM spread");
    try check(integerOf(&result.rows[0].cells[0]) == expected_sum);
    // Raw i64 beyond any narrow width, then exact again.
    try exec("INSERT INTO spread VALUES (5000, 1099511627776), (5001, -9223372036854775807)");
    expected_sum += 1099511627776 - 9223372036854775807;
    try check(table(7).scan_codec[1].width == 8);
    try exec("SELECT SUM(v), MIN(v), MAX(v) FROM spread");
    try check(integerOf(&result.rows[0].cells[0]) == expected_sum);
    try check(integerOf(&result.rows[0].cells[1]) == -9223372036854775807 and integerOf(&result.rows[0].cells[2]) == 1099511627776);
    for (0..table(7).scan_high) |slot| {
        if (!live(table(7), slot)) continue;
        const id = Db.scanValue(table(7), 0, slot);
        const value = Db.scanValue(table(7), 1, slot);
        try check(if (id == 5000) value == 1099511627776 else if (id == 5001) value == -9223372036854775807 else value == (if (@mod(id, 2) == 0) id else -id) * 997);
    }
}

fn checkDictionaries() !void {
    const customers = table(5);
    const codes = Db.textCodes(customers, 1) orelse return error.NarrowScanContract;
    try check(codes.count == 4);
    for (0..customers.scan_high) |slot| {
        if (!live(customers, slot) or customers.scan_nonnull[slot] & 2 == 0) continue;
        const customer = Db.scanValue(customers, 0, slot);
        try check(std.mem.eql(u8, codes.text(codes.codes[slot]), segments[segmentOf(customer).?]));
    }
    // More distinct strings than a dictionary holds: it fails closed.
    try check(Db.textCodes(table(6), 1) == null and table(6).scan_codec[1].dict == .failed);
}

// ---- oracles over the narrow columns ----------------------------------------

/// store id -> region id, from the stores projection.
fn storeRegions(out: *[201]i64) void {
    @memset(out, 0);
    const stores = table(2);
    for (0..stores.scan_high) |slot| {
        if (!live(stores, slot)) continue;
        out[@intCast(Db.scanValue(stores, 0, slot))] = Db.scanValue(stores, 1, slot);
    }
}

/// product id -> category id, from the products projection.
fn productCategories(out: *[1001]i64) void {
    @memset(out, 0);
    const products = table(4);
    for (0..products.scan_high) |slot| {
        if (!live(products, slot)) continue;
        out[@intCast(Db.scanValue(products, 0, slot))] = Db.scanValue(products, 1, slot);
    }
}

fn oracleS1() !void {
    var region_of: [201]i64 = undefined;
    storeRegions(&region_of);
    var rows: [6]i64 = @splat(0);
    var units: [6]i128 = @splat(0);
    var revenue: [6]i128 = @splat(0);
    const sales = table(0);
    const store = Db.scanColumn(sales, Sales.store);
    const quantity = Db.scanColumn(sales, Sales.quantity);
    const amount = Db.scanColumn(sales, Sales.amount);
    for (0..sales.scan_high) |slot| {
        if (!live(sales, slot)) continue;
        const region: usize = @intCast(region_of[@intCast(store.get(slot))]);
        rows[region] += 1;
        units[region] += quantity.get(slot);
        revenue[region] += amount.get(slot);
    }
    try exec("SELECT r.name AS region, COUNT(*) AS sales, SUM(s.quantity) AS units, SUM(s.amount_cents) AS revenue_cents FROM sales s JOIN stores st ON st.id = s.store_id JOIN regions r ON r.id = st.region_id GROUP BY r.name ORDER BY region");
    const order = [_]usize{ 5, 3, 1, 2, 4 }; // Central, East, North, South, West
    try check(result.row_count == 5);
    for (order, 0..) |region, row| {
        const cells = result.rows[row].cells;
        try check(std.mem.eql(u8, textOf(&cells[0]).?, regions[region - 1]));
        try check(integerOf(&cells[1]) == rows[region] and integerOf(&cells[2]) == units[region] and integerOf(&cells[3]) == revenue[region]);
    }
}

fn oracleS2() !void {
    var category_of: [1001]i64 = undefined;
    productCategories(&category_of);
    var rows: [21]i64 = @splat(0);
    var revenue: [21]i128 = @splat(0);
    var seen: [21][customer_count / 64 + 1]u64 = @splat(@splat(0));
    const sales = table(0);
    const product = Db.scanColumn(sales, Sales.product);
    const customer = Db.scanColumn(sales, Sales.customer);
    const amount = Db.scanColumn(sales, Sales.amount);
    for (0..sales.scan_high) |slot| {
        if (!live(sales, slot)) continue;
        const category: usize = @intCast(category_of[@intCast(product.get(slot))]);
        const who: usize = @intCast(customer.get(slot));
        rows[category] += 1;
        revenue[category] += amount.get(slot);
        seen[category][who / 64] |= @as(u64, 1) << @intCast(who % 64);
    }
    try exec("SELECT c.name AS category, COUNT(*) AS sales, COUNT(DISTINCT s.customer_id) AS customers, SUM(s.amount_cents) AS revenue_cents FROM sales s JOIN products p ON p.id = s.product_id JOIN categories c ON c.id = p.category_id GROUP BY c.name ORDER BY c.name");
    try check(result.row_count == 20);
    for (0..20) |row| {
        const category = row + 1; // 'Category 01' .. 'Category 20' sort by id
        var distinct: i64 = 0;
        for (seen[category]) |word| distinct += @popCount(word);
        const cells = result.rows[row].cells;
        try check(integerOf(&cells[1]) == rows[category] and integerOf(&cells[2]) == distinct and integerOf(&cells[3]) == revenue[category]);
    }
}

fn oracleS3() !void {
    var units: [1001]i128 = @splat(0);
    var revenue: [1001]i128 = @splat(0);
    const sales = table(0);
    const product = Db.scanColumn(sales, Sales.product);
    const quantity = Db.scanColumn(sales, Sales.quantity);
    const amount = Db.scanColumn(sales, Sales.amount);
    for (0..sales.scan_high) |slot| {
        if (!live(sales, slot)) continue;
        const key: usize = @intCast(product.get(slot));
        units[key] += quantity.get(slot);
        revenue[key] += amount.get(slot);
    }
    try exec("WITH product_revenue AS (SELECT product_id, SUM(quantity) AS units, SUM(amount_cents) AS revenue_cents FROM sales GROUP BY product_id) SELECT product_id, units, revenue_cents FROM product_revenue ORDER BY revenue_cents DESC, product_id LIMIT 10");
    try check(db.workspace.query.stream_stats.top_rows == 1);
    try check(result.row_count == 10);
    var previous: i128 = std.math.maxInt(i128);
    var previous_key: i128 = 0;
    for (result.rows[0..10]) |row| {
        const key: usize = @intCast(integerOf(&row.cells[0]));
        try check(integerOf(&row.cells[1]) == units[key] and integerOf(&row.cells[2]) == revenue[key]);
        try check(revenue[key] < previous or (revenue[key] == previous and key > previous_key));
        // Nothing outside the top ten beats the tenth row.
        previous = revenue[key];
        previous_key = key;
    }
    var better: usize = 0;
    for (1..1001) |key| if (revenue[key] > previous or (revenue[key] == previous and key <= previous_key)) {
        better += 1;
    };
    try check(better == 10);
}

fn oracleS4() !void {
    var rows: [5][4]i64 = @splat(@splat(0));
    var revenue: [5][4]i128 = @splat(@splat(0));
    const sales = table(0);
    const customer = Db.scanColumn(sales, Sales.customer);
    const discount = Db.scanColumn(sales, Sales.discount);
    const amount = Db.scanColumn(sales, Sales.amount);
    for (0..sales.scan_high) |slot| {
        if (!live(sales, slot)) continue;
        const segment = segmentOf(customer.get(slot)) orelse 4;
        const band: usize = @intCast(@divExact(discount.get(slot), 5));
        rows[segment][band] += 1;
        revenue[segment][band] += amount.get(slot);
    }
    try exec("SELECT cu.segment, s.discount_pct, COUNT(*) AS sales, SUM(s.amount_cents) AS revenue_cents FROM sales s JOIN customers cu ON cu.id = s.customer_id GROUP BY cu.segment, s.discount_pct ORDER BY cu.segment, s.discount_pct");
    try check(db.workspace.query.stream_stats.projected_maps == 1);
    try check(result.row_count == 20);
    for (0..20) |row| {
        const segment = row / 4; // NULL sorts last; segments are in name order
        const cells = result.rows[row].cells;
        if (segment < 4) try check(std.mem.eql(u8, textOf(&cells[0]).?, segments[segment])) else try check(textOf(&cells[0]) == null);
        try check(integerOf(&cells[1]) == @as(i128, @intCast(row % 4)) * 5);
        try check(integerOf(&cells[2]) == rows[segment][row % 4] and integerOf(&cells[3]) == revenue[segment][row % 4]);
    }
}

fn oracleS5(threshold: i64) !void {
    var rows: [customer_count + 1]i64 = @splat(0);
    var totals: [customer_count + 1]i128 = @splat(0);
    const sales = table(0);
    const customer = Db.scanColumn(sales, Sales.customer);
    const amount = Db.scanColumn(sales, Sales.amount);
    for (0..sales.scan_high) |slot| {
        if (!live(sales, slot)) continue;
        const key: usize = @intCast(customer.get(slot));
        rows[key] += 1;
        totals[key] += amount.get(slot);
    }
    var customers: [5]i64 = @splat(0);
    var sales_count: [5]i64 = @splat(0);
    var best: [5]i128 = @splat(std.math.minInt(i128));
    for (1..customer_count + 1) |key| {
        if (rows[key] == 0 or totals[key] <= threshold) continue;
        const segment = segmentOf(@intCast(key)) orelse 4;
        customers[segment] += 1;
        sales_count[segment] += rows[key];
        best[segment] = @max(best[segment], totals[key]);
    }
    var text: [512]u8 = undefined;
    try exec(try std.fmt.bufPrint(&text, "WITH customer_totals AS (SELECT customer_id, COUNT(*) AS sales, SUM(amount_cents) AS total_cents FROM sales GROUP BY customer_id) SELECT cu.segment, COUNT(*) AS customers, SUM(ct.sales) AS sales, MAX(ct.total_cents) AS max_total_cents FROM customer_totals ct JOIN customers cu ON cu.id = ct.customer_id WHERE ct.total_cents > {d} GROUP BY cu.segment ORDER BY cu.segment", .{threshold}));
    // The consumer groups from the customers projection, one pass, no probes.
    try check(db.workspace.query.stream_stats.projected_maps == 1 and db.workspace.query.stream_stats.nested_factor_plans == 1);
    var row: usize = 0;
    for (0..5) |segment| {
        if (customers[segment] == 0) continue;
        const cells = result.rows[row].cells;
        if (segment < 4) try check(std.mem.eql(u8, textOf(&cells[0]).?, segments[segment])) else try check(textOf(&cells[0]) == null);
        try check(integerOf(&cells[1]) == customers[segment] and integerOf(&cells[2]) == sales_count[segment] and integerOf(&cells[3]) == best[segment]);
        row += 1;
    }
    try check(result.row_count == row and row >= 2);
}

fn oracleS6(store_id: i64, first_day: i64, last_day: i64) !void {
    var category_of: [1001]i64 = undefined;
    productCategories(&category_of);
    var rows: [21]i64 = @splat(0);
    var units: [21]i128 = @splat(0);
    var revenue: [21]i128 = @splat(0);
    const sales = table(0);
    const store = Db.scanColumn(sales, Sales.store);
    const day = Db.scanColumn(sales, Sales.day);
    const product = Db.scanColumn(sales, Sales.product);
    const quantity = Db.scanColumn(sales, Sales.quantity);
    const amount = Db.scanColumn(sales, Sales.amount);
    for (0..sales.scan_high) |slot| {
        if (!live(sales, slot) or store.get(slot) != store_id) continue;
        const d = day.get(slot);
        if (d < first_day or d > last_day) continue;
        const category: usize = @intCast(category_of[@intCast(product.get(slot))]);
        rows[category] += 1;
        units[category] += quantity.get(slot);
        revenue[category] += amount.get(slot);
    }
    var text: [512]u8 = undefined;
    try exec(try std.fmt.bufPrint(&text, "SELECT c.name AS category, COUNT(*) AS sales, SUM(s.quantity) AS units, SUM(s.amount_cents) AS revenue_cents FROM sales s JOIN products p ON p.id = s.product_id JOIN categories c ON c.id = p.category_id WHERE s.store_id = {d} AND s.sale_date BETWEEN DATE '2025-03-01' AND DATE '2025-08-31' GROUP BY c.name ORDER BY c.name", .{store_id}));
    var row: usize = 0;
    for (1..21) |category| {
        if (rows[category] == 0) continue;
        const cells = result.rows[row].cells;
        try check(integerOf(&cells[1]) == rows[category] and integerOf(&cells[2]) == units[category] and integerOf(&cells[3]) == revenue[category]);
        row += 1;
    }
    try check(result.row_count == row);
}

fn oracleFilter(group: i64, floor: i64) !void {
    const t = table(8);
    const grp = Db.scanColumn(t, 1);
    const val = Db.scanColumn(t, 2);
    try exec("SELECT id, val FROM t_filter WHERE grp = 3 AND val > 990000");
    try check(db.workspace.query.read_stats.projected_filter_slots == 1);
    var row: usize = 0;
    for (0..t.scan_high) |slot| {
        if (!live(t, slot) or grp.get(slot) != group or val.get(slot) <= floor) continue;
        const cells = result.rows[row].cells;
        try check(integerOf(&cells[0]) == Db.scanValue(t, 0, slot) and integerOf(&cells[1]) == val.get(slot));
        row += 1;
    }
    try check(result.row_count == row and row > 0);
    // Returned rows are built from the narrow columns: 16 bytes (tag and
    // value) per cell, no version row and no whole-Cell copy.
    try check(db.workspace.query.read_stats.result_cell_bytes == row * 2 * 16);
    // grp (u8) is read for every slot; val (u32) only where grp matched
    // (sparse reads of a few rows count those rows).
    try check(db.workspace.query.read_stats.scan_bytes >= t.scan_high and db.workspace.query.read_stats.scan_bytes <= t.scan_high * 5 + row * 8);
}

/// Exact scan bytes for the dense kernels: rows x the narrow widths they read.
fn checkScanBytes() !void {
    const sales = table(0);
    const w = struct {
        fn of(column: usize) usize {
            return table(0).scan_codec[column].width;
        }
    }.of;
    const rows = sales.scan_high;
    try exec("SELECT r.name, COUNT(*), SUM(s.quantity), SUM(s.amount_cents) FROM sales s JOIN stores st ON st.id = s.store_id JOIN regions r ON r.id = st.region_id GROUP BY r.name ORDER BY r.name");
    try check(db.workspace.query.stream_stats.narrow_folds == 1);
    try check(db.workspace.query.stream_stats.scan_bytes == rows * (w(Sales.store) + w(Sales.quantity) + w(Sales.amount)));
    try check(db.workspace.query.stream_stats.rows == rows);
    try exec("SELECT product_id, SUM(quantity), SUM(amount_cents) FROM sales GROUP BY product_id ORDER BY product_id");
    try check(db.workspace.query.stream_stats.scan_bytes == rows * (w(Sales.product) + w(Sales.quantity) + w(Sales.amount)));
    try exec("SELECT cu.segment, s.discount_pct, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN customers cu ON cu.id = s.customer_id GROUP BY cu.segment, s.discount_pct ORDER BY cu.segment, s.discount_pct");
    try check(db.workspace.query.stream_stats.scan_bytes == rows * (w(Sales.customer) + w(Sales.discount) + w(Sales.amount)));
    try check(db.workspace.query.stream_stats.rows == rows);
    // Dense facts fold dimension groups into per-lane arrays by group.
    try check(db.workspace.query.stream_stats.compact_folds == @intFromBool(sales.summary.rows == @as(i64, @intCast(sales.scan_high))));
    try exec("SELECT c.name, COUNT(*), COUNT(DISTINCT s.customer_id), SUM(s.amount_cents) FROM sales s JOIN products p ON p.id = s.product_id JOIN categories c ON c.id = p.category_id GROUP BY c.name ORDER BY c.name");
    if (db.workspace.query.stream_stats.scan_bytes != rows * (w(Sales.product) + w(Sales.customer) + w(Sales.amount)))
        std.debug.print("distinct scan bytes {d}, rows {d}, rows seen {d}\n", .{ db.workspace.query.stream_stats.scan_bytes, rows, db.workspace.query.stream_stats.rows });
    try check(db.workspace.query.stream_stats.scan_bytes == rows * (w(Sales.product) + w(Sales.customer) + w(Sales.amount)));
    // Dense facts fold DISTINCT into per-lane arrays by record ordinal.
    const dense_facts = sales.summary.rows == @as(i64, @intCast(sales.scan_high));
    try check(db.workspace.query.stream_stats.compact_folds == @intFromBool(dense_facts));
    try exec("WITH ct AS (SELECT customer_id, COUNT(*) AS sales, SUM(amount_cents) AS total FROM sales GROUP BY customer_id) SELECT cu.segment, COUNT(*), SUM(ct.sales), MAX(ct.total) FROM ct JOIN customers cu ON cu.id = ct.customer_id WHERE ct.total > 60000 GROUP BY cu.segment ORDER BY cu.segment");
    try check(db.workspace.query.stream_stats.scan_bytes == rows * (w(Sales.customer) + w(Sales.amount)));
    try exec("SELECT r.name AS region, to_char(s.sale_date, 'YYYY-MM') AS month, COUNT(*), SUM(s.quantity), SUM(s.amount_cents) FROM sales s JOIN stores st ON st.id = s.store_id JOIN regions r ON r.id = st.region_id GROUP BY r.name, to_char(s.sale_date, 'YYYY-MM') ORDER BY region, month");
    try check(db.workspace.query.stream_stats.scan_bytes == rows * (w(Sales.store) + w(Sales.day) + w(Sales.quantity) + w(Sales.amount)));
    try check(db.workspace.query.stream_stats.compact_folds == @intFromBool(dense_facts));
}

fn oracles() !void {
    try oracleS1();
    try oracleS2();
    try oracleS3();
    try oracleS4();
    try oracleS5(60000);
    try oracleS5(100000);
    // 2025-03-01 and 2025-08-31 relative to 2025-01-01: days 59 and 242.
    const sales = table(0);
    var day_base: i64 = 0;
    for (0..sales.scan_high) |slot| if (live(sales, slot)) {
        day_base = Db.scanValue(sales, Sales.day, slot) - dayOf(@intCast(Db.scanValue(sales, Sales.id, slot)));
        break;
    };
    try oracleS6(17, day_base + 59, day_base + 242);
    try oracleS6(200, day_base + 59, day_base + 242);
    try oracleFilter(3, 990000);
    try oracleTopN(true);
    try oracleTopN(false);
}

var expected_groups: [1024][5]Db.Cell = undefined;

fn checkAggregateThreshold() !void {
    const prefix = "SELECT cu.segment, COUNT(*), SUM(t.total), MAX(t.total) FROM " ++
        "(SELECT s.customer_id, SUM(s.amount_cents) AS total FROM sales s WHERE ";
    const suffix = " GROUP BY s.customer_id) t JOIN customers cu ON cu.id=t.customer_id WHERE t.total > " ++
        "(SELECT AVG(t2.total) FROM (SELECT s.customer_id, SUM(s.amount_cents) AS total FROM sales s " ++
        "WHERE s.id <> -2 GROUP BY s.customer_id) t2) GROUP BY cu.segment ORDER BY cu.segment NULLS FIRST";
    try exec(prefix ++ "s.id + 0 * (s.id / 1) <> -1" ++ suffix);
    const rows = result.row_count;
    try check(rows == 5 and db.workspace.query.stream_stats.nested_factor_plans == 0);
    for (expected_groups[0..rows], result.rows[0..rows]) |*expected, row| @memcpy(expected[0..4], row.cells[0..4]);
    try exec(prefix ++ "s.id <> -1" ++ suffix);
    try check(result.row_count == rows and db.workspace.query.stream_stats.nested_factor_plans == 1);
    try check(db.workspace.query.stream_stats.rows == @as(usize, @intCast(table(0).summary.rows)));
    for (expected_groups[0..rows], result.rows[0..rows]) |*expected, *row| {
        for (expected[0..4], row.cells[0..4]) |*a, *b| try check(Db.compareCells(a, b) == 0);
    }
    try exec("WITH t AS (SELECT s.customer_id, SUM(s.amount_cents) AS total FROM sales s GROUP BY s.customer_id) " ++
        "SELECT cu.segment, COUNT(*), SUM(t.total), MAX(t.total) FROM t JOIN customers cu ON cu.id=t.customer_id " ++
        "WHERE (SELECT AVG(t2.total) FROM t t2) < t.total GROUP BY cu.segment ORDER BY cu.segment NULLS FIRST");
    try check(result.row_count == rows and db.workspace.query.stream_stats.nested_factor_plans == 1);
    try check(db.workspace.query.stream_stats.rows == @as(usize, @intCast(table(0).summary.rows)));
    for (expected_groups[0..rows], result.rows[0..rows]) |*expected, *row| {
        for (expected[0..4], row.cells[0..4]) |*a, *b| try check(Db.compareCells(a, b) == 0);
    }
}

fn checkMembershipFold() !void {
    const prefix = "SELECT r.name, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN stores st ON st.id=s.store_id " ++
        "JOIN regions r ON r.id=st.region_id WHERE s.id <> -1 AND ";
    const suffix = " IN (SELECT CASE WHEN p.id % 29=0 THEN NULL ELSE p.id END FROM products p " ++
        "WHERE p.category_id IN (SELECT c.id FROM categories c WHERE c.id<8)) " ++
        "AND s.customer_id IN (SELECT cu.id FROM customers cu WHERE cu.id <= 10000) GROUP BY r.name ORDER BY r.name";
    try exec(prefix ++ "s.product_id + 0 * (s.product_id / 1)" ++ suffix);
    const rows = result.row_count;
    try check(rows == 5 and db.workspace.query.stream_stats.factor_plans == 0);
    for (expected_groups[0..rows], result.rows[0..rows]) |*expected, row| @memcpy(expected[0..3], row.cells[0..3]);
    try exec(prefix ++ "s.product_id" ++ suffix);
    try check(result.row_count == rows and db.workspace.query.stream_stats.factor_plans == 1);
    try check(db.workspace.query.stream_stats.membership_projection_rows == customer_count);
    for (expected_groups[0..rows], result.rows[0..rows]) |*expected, *row| {
        for (expected[0..3], row.cells[0..3]) |*a, *b| try check(Db.compareCells(a, b) == 0);
    }
    try exec("SELECT st.region_id, COUNT(*) FROM sales s JOIN stores st ON st.id=s.store_id WHERE s.id<0 " ++
        "AND s.product_id IN (SELECT 1 / (p.id - p.id) FROM products p) GROUP BY st.region_id");
    try check(result.row_count == 0 and db.workspace.query.stream_stats.factor_plans == 0);
}

fn checkMembershipAntijoin() !void {
    const prefix = "SELECT segment, COUNT(*) FROM customers WHERE ";
    const separator = " IN (SELECT s.customer_id FROM sales s WHERE s.id < 25000) AND ";
    const suffix = " NOT IN (SELECT s.customer_id FROM sales s WHERE s.id > 60000) GROUP BY segment ORDER BY segment";
    try exec(prefix ++ "id + 0 * (id / 1)" ++ separator ++ "id + 0 * (id / 1)" ++ suffix);
    const rows = result.row_count;
    try check(rows == 5 and db.workspace.query.stream_stats.membership_projection_rows == 0);
    for (expected_groups[0..rows], result.rows[0..rows]) |*expected, row| @memcpy(expected[0..2], row.cells[0..2]);
    try exec(prefix ++ "id" ++ separator ++ "id" ++ suffix);
    try check(result.row_count == rows and db.workspace.query.stream_stats.membership_projection_rows == 2 * @as(usize, @intCast(table(0).summary.rows)));
    for (expected_groups[0..rows], result.rows[0..rows]) |*expected, *row| {
        for (expected[0..2], row.cells[0..2]) |*a, *b| try check(Db.compareCells(a, b) == 0);
    }
    try exec("SELECT COUNT(*) FROM customers WHERE id NOT IN (SELECT g FROM in_nulls)");
    try check(result.row_count == 1 and result.rows[0].cells[0].integer == 0);
    try check(db.workspace.query.stream_stats.membership_projection_rows == 3000);
    try exec("SELECT COUNT(*) FROM customers WHERE id NOT IN (SELECT g FROM in_nulls WHERE id < 0)");
    try check(result.row_count == 1 and result.rows[0].cells[0].integer == customer_count);
    try check(db.workspace.query.stream_stats.membership_projection_rows == 3000);
}

fn checkDimensionTuples() !void {
    const cases = .{
        .{
            "SELECT st.region_id, s.discount_pct, st.name, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN stores st ON st.id=s.store_id WHERE s.id <> -1 GROUP BY st.region_id, s.discount_pct, st.name ORDER BY st.region_id, s.discount_pct, st.name",
            "SELECT st.region_id, s.discount_pct, st.name, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN stores st ON st.id=s.store_id WHERE s.id + 0 * (s.id / 1) <> -1 GROUP BY st.region_id, s.discount_pct, st.name ORDER BY st.region_id, s.discount_pct, st.name",
        },
        .{
            "SELECT p.category_id, c.name, COUNT(*), COUNT(DISTINCT s.customer_id), COUNT(DISTINCT s.store_id) FROM sales s JOIN products p ON p.id=s.product_id JOIN categories c ON c.id=p.category_id WHERE s.id <> -1 GROUP BY p.category_id, c.name ORDER BY p.category_id, c.name",
            "SELECT p.category_id, c.name, COUNT(*), COUNT(DISTINCT s.customer_id), COUNT(DISTINCT s.store_id) FROM sales s JOIN products p ON p.id=s.product_id JOIN categories c ON c.id=p.category_id WHERE s.id + 0 * (s.id / 1) <> -1 GROUP BY p.category_id, c.name ORDER BY p.category_id, c.name",
        },
        .{
            "SELECT st.region_id, CASE WHEN s.discount_pct=0 THEN 'none' WHEN s.discount_pct<=10 THEN 'low' ELSE 'high' END AS band, st.name, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN stores st ON st.id=s.store_id WHERE s.id <> -1 GROUP BY st.region_id, band, st.name ORDER BY st.region_id, band, st.name",
            "SELECT st.region_id, CASE WHEN s.discount_pct=0 THEN 'none' WHEN s.discount_pct<=10 THEN 'low' ELSE 'high' END AS band, st.name, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN stores st ON st.id=s.store_id WHERE s.id + 0 * (s.id / 1) <> -1 GROUP BY st.region_id, band, st.name ORDER BY st.region_id, band, st.name",
        },
        .{
            "SELECT cu.segment, cu.tier, s.discount_pct, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN customers cu ON cu.id=s.customer_id GROUP BY cu.segment, cu.tier, s.discount_pct ORDER BY cu.segment NULLS FIRST, cu.tier, s.discount_pct",
            "SELECT cu.segment, cu.tier, s.discount_pct, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN customers cu ON cu.id=s.customer_id WHERE s.id + 0 * (s.id / 1) <> -1 GROUP BY cu.segment, cu.tier, s.discount_pct ORDER BY cu.segment NULLS FIRST, cu.tier, s.discount_pct",
        },
    };
    inline for (cases, 0..) |pair, index| {
        try exec(pair[1]);
        try check(db.workspace.query.stream_stats.dimension_group_plans == 0 and db.workspace.query.stream_stats.dimension_distinct_plans == 0);
        const rows = result.row_count;
        try check(rows != 0 and rows <= expected_groups.len);
        for (expected_groups[0..rows], result.rows[0..rows]) |*expected, row| @memcpy(expected, row.cells[0..5]);
        try exec(pair[0]);
        const stats = db.workspace.query.stream_stats;
        try check(if (index == 1) stats.dimension_distinct_plans == 1 else stats.dimension_group_plans == 1);
        if (index == 3) try check(stats.projected_maps == 1 and stats.dimension_probes == 0);
        try check(result.row_count == rows);
        for (expected_groups[0..rows], result.rows[0..rows]) |*expected, *row| {
            for (expected, row.cells[0..5]) |*a, *b| try check(Db.compareCells(a, b) == 0);
        }
    }
}

var independent_groups: [64][8]Db.Cell = undefined;

fn checkIndependentDimensions(dense: bool, comptime filter: []const u8, sparse: bool) !void {
    const select = "SELECT cu.segment, r.name, COUNT(*), COUNT(s.quantity), MIN(s.quantity), " ++
        "MAX(s.discount_pct), SUM(s.amount_cents), SUM(s.quantity - s.discount_pct) " ++
        "FROM sales s JOIN stores st ON st.id=s.store_id JOIN customers cu ON cu.id=s.customer_id " ++
        "JOIN regions r ON r.id=st.region_id ";
    const group = " GROUP BY cu.segment, r.name HAVING COUNT(*) > 0 ORDER BY cu.segment NULLS FIRST, r.name";
    try exec(select ++ "WHERE s.id + 0 * (s.id / 1) <> -1" ++ filter ++ group);
    try check(db.workspace.query.stream_stats.independent_dimension_plans == 0);
    const groups = result.row_count;
    try check(groups != 0 and groups <= independent_groups.len);
    for (independent_groups[0..groups], result.rows[0..groups]) |*expected, row| @memcpy(expected, row.cells[0..8]);
    try exec(select ++ "WHERE s.id <> -1" ++ filter ++ group);
    const stats = db.workspace.query.stream_stats;
    if (stats.independent_dimension_plans != @intFromBool(dense) or result.row_count != groups) {
        std.debug.print("independent dimensions dense {}, plan {d}, expected groups {d}, returned groups {d}, scanned groups {d}\n",
            .{ dense, stats.independent_dimension_plans, groups, result.row_count, stats.groups });
    }
    try check(stats.independent_dimension_plans == @intFromBool(dense));
    const vector_gate = sparse and @import("builtin").target.cpu.arch.endian() == .little;
    try check(stats.independent_sparse_plans == @intFromBool(vector_gate));
    if (vector_gate) try check(stats.scan_bytes < table(0).scan_high * 3);
    try check(result.row_count == groups);
    for (independent_groups[0..groups], result.rows[0..groups]) |*expected, *row| {
        for (expected, row.cells[0..8]) |*want, *actual| try check(Db.compareCells(want, actual) == 0);
    }
}

fn checkLateDistinct(dense: bool) !void {
    const columns = "SELECT p.id, c.name, COUNT(*), SUM(s.amount_cents), COUNT(DISTINCT s.customer_id), COUNT(DISTINCT s.store_id) " ++
        "FROM sales s JOIN products p ON p.id=s.product_id JOIN categories c ON c.id=p.category_id WHERE ";
    const tail = " GROUP BY p.id, c.name HAVING COUNT(*) >= 10 ORDER BY SUM(s.amount_cents) DESC,p.id LIMIT 5";
    try exec(columns ++ "s.id + 0 * (s.id / 1) <> -1" ++ tail);
    try check(result.row_count == 5);
    for (independent_groups[0..5], result.rows[0..5]) |*expected, row| @memcpy(expected[0..6], row.cells[0..6]);
    try exec(columns ++ "s.id <> -1" ++ tail);
    const stats = db.workspace.query.stream_stats;
    try check(stats.late_distinct_plans == @intFromBool(dense));
    if (dense) try check(stats.distinct_bitmap_bytes < 16_000);
    try check(result.row_count == 5);
    for (independent_groups[0..5], result.rows[0..5]) |*expected, *row| {
        for (expected[0..6], row.cells[0..6]) |*want, *actual| try check(Db.compareCells(want, actual) == 0);
    }
    const order_distinct = " GROUP BY p.id, c.name ORDER BY COUNT(DISTINCT s.customer_id) DESC,p.id LIMIT 5";
    try exec(columns ++ "s.id <> -1" ++ order_distinct);
    try check(result.row_count == 5 and db.workspace.query.stream_stats.late_distinct_plans == 0);
}

fn checkNarrowRangeFactor() !void {
    const base = "SELECT c.name, COUNT(*), SUM(s.amount_cents) FROM sales s " ++
        "JOIN products p ON p.id=s.product_id JOIN categories c ON c.id=p.category_id WHERE ";
    const tail = " GROUP BY c.name ORDER BY c.name";
    try exec(base ++ "s.quantity + 0 * (s.quantity / 1) >= 4 AND s.quantity < 7" ++ tail);
    const groups = result.row_count;
    try check(groups != 0 and groups <= independent_groups.len);
    for (independent_groups[0..groups], result.rows[0..groups]) |*expected, row| @memcpy(expected[0..3], row.cells[0..3]);
    try exec(base ++ "s.id <> -1 AND s.quantity >= 4 AND s.quantity < 7" ++ tail);
    const scan = db.workspace.query.stream_stats;
    try check(scan.narrow_folds == 1 and scan.factor_selected_rows > 0 and scan.factor_selected_rows < table(0).scan_high);
    try check(result.row_count == groups);
    for (independent_groups[0..groups], result.rows[0..groups]) |*expected, *row| {
        for (expected[0..3], row.cells[0..3]) |*want, *actual| try check(Db.compareCells(want, actual) == 0);
    }

    const grouped = "SELECT store_id, SUM(amount_cents) FROM sales WHERE ";
    const ordered = " GROUP BY store_id ORDER BY store_id";
    try exec(grouped ++ "id + 0 * (id / 1) <> -1" ++ ordered);
    const stores = result.row_count;
    try check(stores > config.summary_groups and stores <= expected_groups.len);
    for (expected_groups[0..stores], result.rows[0..stores]) |*expected, row| @memcpy(expected[0..2], row.cells[0..2]);
    try exec(grouped ++ "id <> -2" ++ ordered);
    try check(db.workspace.query.stream_stats.narrow_typed_group_plans == 1 and result.row_count == stores);
    for (expected_groups[0..stores], result.rows[0..stores]) |*expected, *row| {
        for (expected[0..2], row.cells[0..2]) |*want, *actual| try check(Db.compareCells(want, actual) == 0);
    }
}

fn checkDimensionPivot(dense: bool, comptime reverse: bool) !void {
    const prefix = "SELECT c.name, c.id, SUM(CASE WHEN st.region_id <= 2 THEN s.amount_cents ELSE 0 END), " ++
        "SUM(CASE WHEN st.region_id = 2 THEN s.amount_cents ELSE 0 END), " ++
        "SUM(CASE WHEN st.region_id < 2 THEN s.amount_cents ELSE 0 END), " ++
        "SUM(s.amount_cents), COUNT(DISTINCT s.customer_id), COUNT(*) FROM sales s ";
    const store = "JOIN stores st ON st.id=s.store_id ";
    const product = "JOIN products p ON p.id=s.product_id JOIN categories c ON c.id=p.category_id ";
    const joins = if (reverse) product ++ store else store ++ product;
    const suffix = " AND st.region_id >= 2 GROUP BY c.name, c.id ORDER BY c.name,c.id";
    try exec(prefix ++ joins ++ "WHERE s.id + 0 * (s.id / 1) <> -1" ++ suffix);
    try check(db.workspace.query.stream_stats.dimension_pivot_plans == 0);
    const groups = result.row_count;
    try check(groups != 0 and groups <= independent_groups.len);
    for (independent_groups[0..groups], result.rows[0..groups]) |*expected, row| @memcpy(expected, row.cells[0..8]);
    try exec(prefix ++ joins ++ "WHERE s.id <> -1" ++ suffix);
    const stats = db.workspace.query.stream_stats;
    if (stats.dimension_pivot_plans != @intFromBool(dense)) {
        std.debug.print("pivot dimension dense {}, reversed {}, plans {d}\n", .{ dense, reverse, stats.dimension_pivot_plans });
    }
    try check(stats.dimension_pivot_plans == @intFromBool(dense));
    try check(result.row_count == groups);
    for (independent_groups[0..groups], result.rows[0..groups]) |*expected, *row| {
        for (expected, row.cells[0..8]) |*want, *actual| try check(Db.compareCells(want, actual) == 0);
    }
}

/// Projected filter output of `width` columns (id, grp, val in that order,
/// first `width`) against a loop: every cell a reader can see belongs to
/// this statement, and each returned cell costs 16 written bytes.
fn projectedColumns(width: usize, group: i64, floor: i64) !void {
    const t = table(8);
    const grp = Db.scanColumn(t, 1);
    const val = Db.scanColumn(t, 2);
    var text: [256]u8 = undefined;
    const lists = [_][]const u8{ "id", "id, grp", "id, grp, val" };
    try exec(try std.fmt.bufPrint(&text, "SELECT {s} FROM t_filter WHERE grp = {d} AND val > {d}", .{ lists[width - 1], group, floor }));
    try check(db.workspace.query.read_stats.projected_filter_slots == 1 and result.column_count == width);
    var row: usize = 0;
    for (0..t.scan_high) |slot| {
        if (!live(t, slot) or grp.get(slot) != group or val.get(slot) <= floor) continue;
        const cells = result.rows[row].cells;
        try check(integerOf(&cells[0]) == Db.scanValue(t, 0, slot));
        if (width > 1) try check(integerOf(&cells[1]) == group);
        if (width > 2) try check(integerOf(&cells[2]) == val.get(slot));
        row += 1;
    }
    try check(result.row_count == row and row > 0);
    try check(db.workspace.query.read_stats.result_cell_bytes == row * width * 16);
}

/// A wide result after a narrow one and the reverse, with different rows:
/// the cells read are always this statement's.
fn wideAfterNarrow() !void {
    try projectedColumns(3, 3, 900000);
    try projectedColumns(1, 4, 990000);
    try projectedColumns(3, 4, 950000);
    try projectedColumns(2, 7, 900000);
    try projectedColumns(3, 1, 999000);
}

fn listed(items: []const i64, value: i64) bool {
    for (items) |item| if (item == value) return true;
    return false;
}

/// The projected filter's rows (physical order) against a loop: grp in (or
/// not in) `items` and val above `floor`.
fn checkListedRows(items: []const i64, negated: bool, floor: i64) !void {
    const t = table(8);
    const grp = Db.scanColumn(t, 1);
    const val = Db.scanColumn(t, 2);
    try check(db.workspace.query.read_stats.projected_filter_slots == 1);
    var row: usize = 0;
    for (0..t.scan_high) |slot| {
        if (!live(t, slot) or listed(items, grp.get(slot)) == negated or val.get(slot) <= floor) continue;
        const cells = result.rows[row].cells;
        try check(integerOf(&cells[0]) == Db.scanValue(t, 0, slot) and integerOf(&cells[1]) == val.get(slot));
        row += 1;
    }
    try check(result.row_count == row and row > 0);
}

fn countWhere(source: []const u8, expected: i64) !void {
    try exec(source);
    try check(db.workspace.query.stream_stats.compact_plans == 1);
    try check(result.row_count == 1 and integerOf(&result.rows[0].cells[0]) == expected);
}

/// Per-region rows and revenue of the facts whose discount is in (or not in)
/// `items`, against the fact fold.
fn regionsWhere(source: []const u8, items: []const i64, negated: bool) !void {
    var region_of: [201]i64 = undefined;
    storeRegions(&region_of);
    var rows: [6]i64 = @splat(0);
    var revenue: [6]i128 = @splat(0);
    const sales = table(0);
    const store = Db.scanColumn(sales, Sales.store);
    const discount = Db.scanColumn(sales, Sales.discount);
    const amount = Db.scanColumn(sales, Sales.amount);
    for (0..sales.scan_high) |slot| {
        if (!live(sales, slot) or listed(items, discount.get(slot)) == negated) continue;
        const region: usize = @intCast(region_of[@intCast(store.get(slot))]);
        rows[region] += 1;
        revenue[region] += amount.get(slot);
    }
    try exec(source);
    try check(db.workspace.query.stream_stats.factor_plans + db.workspace.query.stream_stats.dimension_group_plans == 1);
    const order = [_]usize{ 5, 3, 1, 2, 4 }; // Central, East, North, South, West
    var row: usize = 0;
    for (order) |region| {
        if (rows[region] == 0) continue;
        const cells = result.rows[row].cells;
        try check(std.mem.eql(u8, textOf(&cells[0]).?, regions[region - 1]));
        try check(integerOf(&cells[1]) == rows[region] and integerOf(&cells[2]) == revenue[region]);
        row += 1;
    }
    try check(result.row_count == row and row > 0);
}

/// Customers whose sale count is in (or not in) `items`, per segment, against
/// the nested consumer.
fn customersWhere(source: []const u8, items: []const i64, negated: bool) !void {
    var rows: [customer_count + 1]i64 = @splat(0);
    var totals: [customer_count + 1]i128 = @splat(0);
    const sales = table(0);
    const customer = Db.scanColumn(sales, Sales.customer);
    const amount = Db.scanColumn(sales, Sales.amount);
    for (0..sales.scan_high) |slot| {
        if (!live(sales, slot)) continue;
        const key: usize = @intCast(customer.get(slot));
        rows[key] += 1;
        totals[key] += amount.get(slot);
    }
    var customers: [5]i64 = @splat(0);
    var sales_count: [5]i64 = @splat(0);
    var revenue: [5]i128 = @splat(0);
    for (1..customer_count + 1) |key| {
        if (rows[key] == 0 or listed(items, rows[key]) == negated) continue;
        const segment = segmentOf(@intCast(key)) orelse 4;
        customers[segment] += 1;
        sales_count[segment] += rows[key];
        revenue[segment] += totals[key];
    }
    try exec(source);
    try check(db.workspace.query.stream_stats.nested_factor_plans == 1);
    var row: usize = 0;
    for (0..5) |segment| {
        if (customers[segment] == 0) continue;
        const cells = result.rows[row].cells;
        if (segment < 4) try check(std.mem.eql(u8, textOf(&cells[0]).?, segments[segment])) else try check(textOf(&cells[0]) == null);
        try check(integerOf(&cells[1]) == customers[segment] and integerOf(&cells[2]) == sales_count[segment] and integerOf(&cells[3]) == revenue[segment]);
        row += 1;
    }
    try check(result.row_count == row and row > 0);
}

/// Integer IN / NOT IN lists (an OR of equality masks, an AND of inequality
/// masks, NULL keeps no row) and prepared integer parameters run in the typed
/// scans: compact count, projected filter, fact fold and nested consumer.
fn inListCases() !void {
    const t = table(8);
    const grp = Db.scanColumn(t, 1);
    const val = Db.scanColumn(t, 2);
    var in_count: i64 = 0;
    var out_count: i64 = 0;
    var above: i64 = 0;
    for (0..t.scan_high) |slot| {
        if (!live(t, slot)) continue;
        if (listed(&.{ 1, 3, 5 }, grp.get(slot))) in_count += 1;
        if (!listed(&.{ 0, 2, 4 }, grp.get(slot))) out_count += 1;
        if (val.get(slot) > 990000) above += 1;
    }
    // Include a second column so a single-column group synopsis cannot
    // satisfy the query before the typed IN-list scan is exercised.
    try countWhere("SELECT COUNT(*) FROM t_filter WHERE grp IN (1, 3, 5) AND id >= 1", in_count);
    try countWhere("SELECT COUNT(*) FROM t_filter WHERE grp IN (5, 3, 1, 3, 12, -4) AND id >= 1", in_count);
    try countWhere("SELECT COUNT(*) FROM t_filter WHERE grp NOT IN (0, 2, 4) AND id >= 1", out_count);
    try countWhere("SELECT COUNT(*) FROM t_filter WHERE grp IN (77) AND id >= 1", 0);

    try exec("SELECT id, val FROM t_filter WHERE grp IN (1, 3, 5) AND val > 900000");
    try checkListedRows(&.{ 1, 3, 5 }, false, 900000);
    try exec("SELECT id, val FROM t_filter WHERE grp NOT IN (0, 2, 4, 6, 8) AND val > 900000");
    try checkListedRows(&.{ 0, 2, 4, 6, 8 }, true, 900000);

    // Prepared integer parameters bind like literals; NULL keeps evaluation.
    try exec("PREPARE listed_above(int) AS SELECT id, val FROM t_filter WHERE grp IN (1, 3, 5) AND val > $1");
    try exec("EXECUTE listed_above(900000)");
    try checkListedRows(&.{ 1, 3, 5 }, false, 900000);
    try exec("DEALLOCATE listed_above");
    try exec("PREPARE count_above(int) AS SELECT COUNT(*) FROM t_filter WHERE $1 < val");
    try exec("EXECUTE count_above(990000)");
    try check(db.workspace.query.stream_stats.compact_plans == 1);
    try check(result.row_count == 1 and integerOf(&result.rows[0].cells[0]) == above);
    try exec("EXECUTE count_above(NULL)");
    try check(result.row_count == 1 and integerOf(&result.rows[0].cells[0]) == 0);
    try exec("DEALLOCATE count_above");

    try regionsWhere("SELECT r.name, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN stores st ON st.id = s.store_id JOIN regions r ON r.id = st.region_id WHERE s.discount_pct IN (0, 10) GROUP BY r.name ORDER BY r.name", &.{ 0, 10 }, false);
    try regionsWhere("SELECT r.name, COUNT(*), SUM(s.amount_cents) FROM sales s JOIN stores st ON st.id = s.store_id JOIN regions r ON r.id = st.region_id WHERE s.discount_pct NOT IN (0, 10) GROUP BY r.name ORDER BY r.name", &.{ 0, 10 }, true);
    try customersWhere("WITH ct AS (SELECT customer_id, COUNT(*) AS sales, SUM(amount_cents) AS total FROM sales GROUP BY customer_id) SELECT cu.segment, COUNT(*), SUM(ct.sales), SUM(ct.total) FROM ct JOIN customers cu ON cu.id = ct.customer_id WHERE ct.sales IN (2, 3, 5) GROUP BY cu.segment ORDER BY cu.segment", &.{ 2, 3, 5 }, false);
    try customersWhere("WITH ct AS (SELECT customer_id, COUNT(*) AS sales, SUM(amount_cents) AS total FROM sales GROUP BY customer_id) SELECT cu.segment, COUNT(*), SUM(ct.sales), SUM(ct.total) FROM ct JOIN customers cu ON cu.id = ct.customer_id WHERE ct.sales NOT IN (2, 3, 5) GROUP BY cu.segment ORDER BY cu.segment", &.{ 2, 3, 5 }, true);

    // A nullable column: NULL is neither in nor out of the list.
    var nulls_in: i64 = 0;
    var nulls_out: i64 = 0;
    for (1..3001) |i| {
        if (i % 7 == 0) continue;
        if (i % 5 == 1 or i % 5 == 2) nulls_in += 1 else nulls_out += 1;
    }
    try countWhere("SELECT COUNT(*) FROM in_nulls WHERE g IN (1, 2) AND id >= 1", nulls_in);
    try countWhere("SELECT COUNT(*) FROM in_nulls WHERE g NOT IN (1, 2) AND id >= 1", nulls_out);
}

/// ORDER BY val [DESC] LIMIT 10 against a loop over the live slots (ties by
/// slot order): the projected top-K reads val in place, 4 bytes per slot.
fn oracleTopN(descending: bool) !void {
    const t = table(8);
    const val = Db.scanColumn(t, 2);
    try exec(if (descending) "SELECT id, val FROM t_filter ORDER BY val DESC LIMIT 10" else "SELECT id, val FROM t_filter ORDER BY val LIMIT 10");
    try check(db.workspace.query.read_stats.projected_topk_scans == 1);
    try check(db.workspace.query.read_stats.scan_bytes == t.row_high * val.width);
    var best: [10]usize = undefined;
    var count: usize = 0;
    for (0..t.scan_high) |slot| {
        if (!live(t, slot)) continue;
        const value = val.get(slot);
        var at = count;
        while (at > 0) : (at -= 1) {
            const other = val.get(best[at - 1]);
            if (if (descending) other >= value else other <= value) break;
        }
        if (at == 10) continue;
        var move = @min(count, 9);
        while (move > at) : (move -= 1) best[move] = best[move - 1];
        best[at] = slot;
        if (count < 10) count += 1;
    }
    try check(result.row_count == count);
    for (best[0..count], 0..) |slot, row| {
        const cells = result.rows[row].cells;
        try check(integerOf(&cells[0]) == Db.scanValue(t, 0, slot) and integerOf(&cells[1]) == val.get(slot));
    }
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = dims, .versions = dims * 2 });
    budgets[0] = .{ .rows = n + 64, .versions = n + 4096 };
    budgets[8] = .{ .rows = filter_rows + 64, .versions = filter_rows + 4096 };
    const refs = try Db.queryReferenceCount(work_rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("narrow scan fixture needs {d} storage bytes\n", .{bytes});
        return error.NarrowScanContract;
    }
    try db.bindMemoryFor(&storage, budgets, refs);
    try db.bindWorkspaceMemory(&workspace, work_rows);
    try result.bindMemory(&result_memory, 8192);

    try exec("CREATE TABLE sales(id BIGINT PRIMARY KEY,product_id INT NOT NULL,store_id INT NOT NULL,customer_id INT NOT NULL,sale_date DATE NOT NULL,quantity INT NOT NULL,discount_pct INT NOT NULL,amount_cents BIGINT NOT NULL)");
    try exec("CREATE TABLE regions(id INT PRIMARY KEY,name TEXT NOT NULL)");
    try exec("CREATE TABLE stores(id INT PRIMARY KEY,region_id INT NOT NULL,name TEXT NOT NULL)");
    try exec("CREATE TABLE categories(id INT PRIMARY KEY,name TEXT NOT NULL)");
    try exec("CREATE TABLE products(id INT PRIMARY KEY,category_id INT NOT NULL,unit_price_cents INT NOT NULL)");
    try exec("CREATE TABLE customers(id INT PRIMARY KEY,segment TEXT,tier TEXT NOT NULL)");
    try exec("CREATE TABLE tags(id INT PRIMARY KEY,name TEXT NOT NULL)");
    try exec("INSERT INTO regions VALUES (1,'North'),(2,'South'),(3,'East'),(4,'West'),(5,'Central')");
    try exec("INSERT INTO stores SELECT s, s % 5 + 1, 'Store ' || s FROM generate_series(1, 200) s");
    try exec("INSERT INTO categories SELECT c, 'Category ' || lpad(c::text, 2, '0') FROM generate_series(1, 20) c");
    try exec("INSERT INTO products SELECT p, p % 20 + 1, 100 + (p * 7919) % 10000 FROM generate_series(1, 1000) p");
    const customer_sql = "INSERT INTO customers SELECT c, CASE WHEN c % 97 = 0 THEN NULL WHEN c % 4 = 0 THEN 'Consumer' WHEN c % 4 = 1 THEN 'Corporate' WHEN c % 4 = 2 THEN 'Home Office' ELSE 'Small Business' END, " ++
        "CASE WHEN c % 3 = 0 THEN 'Gold' ELSE 'Silver' END FROM generate_series({d}, {d}) c";
    var customer_text: [512]u8 = undefined;
    try exec(try std.fmt.bufPrint(&customer_text, customer_sql, .{ 1, 10000 }));
    try exec(try std.fmt.bufPrint(&customer_text, customer_sql, .{ 10001, 20000 }));
    try exec("INSERT INTO tags SELECT t, 'tag-' || t FROM generate_series(1, 4000) t");
    var text: [1024]u8 = undefined;
    var low: usize = 1;
    while (low <= n) : (low += 7000) {
        const high = @min(low + 6999, n);
        try exec(try std.fmt.bufPrint(&text, sales_sql, .{ low, high }));
    }
    try exec("CREATE TABLE spread(id INT PRIMARY KEY, v BIGINT NOT NULL)");
    try exec("CREATE TABLE t_filter(id INT PRIMARY KEY, grp INT NOT NULL, val INT NOT NULL, name TEXT NOT NULL)");
    low = 1;
    while (low <= filter_rows) : (low += 10000) {
        const high = @min(low + 9999, filter_rows);
        try exec(try std.fmt.bufPrint(&text, "INSERT INTO t_filter SELECT i, i % 10, (i * 7919) % 1000003, 'row-' || i FROM generate_series({d}, {d}) i", .{ low, high }));
    }
    try exec("CREATE TABLE in_nulls(id INT PRIMARY KEY, g INT)");
    try exec("INSERT INTO in_nulls SELECT i, CASE WHEN i % 7 = 0 THEN NULL ELSE i % 5 END FROM generate_series(1, 3000) i");
    try checkCodecs();
    try checkDictionaries();
    try checkScanBytes();
    try checkDimensionTuples();
    try checkIndependentDimensions(true, "", false);
    try checkIndependentDimensions(true, " AND s.store_id BETWEEN 25 AND 70 AND s.customer_id >= 10000", false);
    try checkIndependentDimensions(true, " AND s.store_id BETWEEN 25 AND 29", true);
    try checkIndependentDimensions(true, " AND s.customer_id BETWEEN 1200 AND 1299", true);
    try checkIndependentDimensions(true, " AND s.quantity = 7 AND s.discount_pct = 15", false);
    try checkDimensionPivot(true, false);
    try checkDimensionPivot(true, true);
    try checkNarrowRangeFactor();
    try checkLateDistinct(true);
    try checkMembershipFold();
    try checkAggregateThreshold();
    try checkMembershipAntijoin();
    try oracles();
    try inListCases();
    try wideAfterNarrow();
    // Holes in the fact directory: the oracles skip non-live slots too.
    try exec("DELETE FROM sales WHERE id % 211 = 5");
    try exec("DELETE FROM t_filter WHERE id % 13 = 0");
    try checkDimensionTuples();
    try checkIndependentDimensions(false, "", false);
    try checkDimensionPivot(false, false);
    try checkLateDistinct(false);
    try checkMembershipFold();
    try checkAggregateThreshold();
    try checkMembershipAntijoin();
    try oracles();
    try inListCases();
    try wideAfterNarrow();
    try checkReencode();
    std.debug.print("{{\"suite\":\"sql-narrow-scan\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
}
