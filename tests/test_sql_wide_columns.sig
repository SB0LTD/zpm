//! Schemas wider than 64 columns keep every compact-scan path.
//!
//! The compact projection keeps one not-NULL flag per column and row
//! (storage ColumnMask): a u64 up to 64 columns, whole 64-bit words beyond.
//! The contract builds the same star schema twice in one database: a narrow
//! copy (the columns alone) and a wide copy whose fact and dimension columns
//! sit after 70 to 120 padding columns, so every column a query touches has
//! an index above 64. Every query runs on both copies, twice (summaries and
//! dictionaries built, then reused), and once in a form the compact paths
//! decline; all answers must agree cell for cell. Writes (UPDATE, DELETE,
//! INSERT) then change both copies the same way and the answers must still
//! agree. Rows are schema-sized (TableBudget.typed_rows).
const std = @import("std");
const sql = @import("sql");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .split_external_versions = true, .integral_external_versions = true,
    .tables = 8, .columns = 130, .list_keys = 130, .block_aggregates = 130, .rows_per_table = 2, .text_bytes = 24, .name_bytes = 32, .workspace_row_cells = 16,
    .integer_bits = 32, .work_rows = 8192, .result_rows = 2048, .tx_writes = 16384,
    .compact_integral_scans = true, .block_presence_filters = true, .factorized_aggregates = true,
    .typed_grouped_aggregates = true, .dimension_group_ids = true, .dimension_distinct_groups = true,
    .summary_groups = 64, .nulls_first_ascending = false, .relations = 8, .expr_nodes = 8192,
    .fact_summaries = 8, .external_fact_summaries = true, .fact_summary_bytes = 4 << 20, .fact_dictionary_bytes = 1 << 20, .fact_summary_rows = 1024,
};
const Db = sql.Database(config);
const n: usize = 12_000;
const dims: usize = 2_048;
/// Rows of up to 16 cells (workspace_row_cells): about 1,000 of the widest.
const work_rows: usize = 8_192;

var db: Db = .{};
var result: Db.Result = .{};
var result_memory: [16 << 20]u8 align(64) = undefined;
var workspace: [160 << 20]u8 align(64) = undefined;
var storage: [64 << 20]u8 align(64) = undefined;
var heap: [4 << 20]u8 align(64) = undefined;
var heap_scratch: [65536]u8 = undefined;
var fact_memory: [Db.factSummaryBytes(8)]u8 align(64) = @splat(0);
var assertions: usize = 0;
/// Shapes whose wide run took a compact or summary path (stats nonzero).
var compact_shapes: usize = 0;
var text: [16384]u8 = undefined;
var expected: [2048][16]Db.Cell = undefined;

/// Schema-sized row memory: a bump region with reuse of exact-size blocks.
const Arenas = struct {
    words: [24 << 20]u64 = undefined,
    used: usize = 0,
    free: [64][]u64 = undefined,
    free_count: usize = 0,

    fn acquire(context: *anyopaque, count: usize) ?[]u64 {
        const self: *Arenas = @ptrCast(@alignCast(context));
        for (self.free[0..self.free_count], 0..) |block, index| if (block.len == count) {
            self.free[index] = self.free[self.free_count - 1];
            self.free_count -= 1;
            return block;
        };
        if (count > self.words.len - self.used) return null;
        defer self.used += count;
        return self.words[self.used..][0..count];
    }

    fn release(context: *anyopaque, block: []u64) void {
        const self: *Arenas = @ptrCast(@alignCast(context));
        if (self.free_count == self.free.len) return;
        self.free[self.free_count] = block;
        self.free_count += 1;
    }
};
var arenas: Arenas = .{};
var row_arenas: Db.RowArenas = undefined;

fn admit(total: u64) bool {
    _ = total;
    return true;
}

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("wide columns assertion {d}\n", .{assertions});
        return error.WideColumnsContract;
    }
}

fn exec(source: []const u8) !void {
    db.workspace.query.read_stats = .{};
    db.workspace.query.stream_stats = .{};
    db.execute(source, &result) catch |err| {
        std.debug.print("wide columns {s}: {s}\n", .{ @errorName(err), source[0..@min(source.len, 400)] });
        return err;
    };
}

/// `count` padding columns `name0 INT, ...`; every seventh is NULL-able
/// and holds NULLs, the rest hold numbers.
fn padding(out: []u8, name: []const u8, count: usize) ![]const u8 {
    var at: usize = 0;
    for (0..count) |index| {
        const piece = try std.fmt.bufPrint(out[at..], "{s}{d} INT,", .{ name, index });
        at += piece.len;
    }
    return out[0..at];
}

fn paddingValues(out: []u8, count: usize, variable: []const u8) ![]const u8 {
    var at: usize = 0;
    for (0..count) |index| {
        const piece = if (index % 7 == 3)
            try std.fmt.bufPrint(out[at..], "CASE WHEN {s} % 5 = 0 THEN NULL ELSE {s} % {d} END,", .{ variable, variable, index + 2 })
        else
            try std.fmt.bufPrint(out[at..], "{s} % {d},", .{ variable, index + 3 });
        at += piece.len;
    }
    return out[0..at];
}

const fact_pad = 120;
const dim_pad = 70;

const fact_columns = "id BIGINT PRIMARY KEY,store_id INT NOT NULL,customer_id INT NOT NULL,qty INT,discount INT NOT NULL,amount BIGINT NOT NULL,day DATE NOT NULL";
const fact_values = "i, i % 200 + 1, (i * 7919) % 1500 + 1, CASE WHEN i % 11 = 0 THEN NULL ELSE i % 9 + 1 END, i % 4 * 5, (i * 104729) % 100000, DATE '2026-01-01' + (i % 300)::int";
const store_columns = "id INT PRIMARY KEY,region INT NOT NULL,size TEXT NOT NULL";
const store_values = "s, s % 5 + 1, CASE WHEN s % 3 = 0 THEN 'L' ELSE 'M' END";
const customer_columns = "id INT PRIMARY KEY,tier TEXT NOT NULL,segment TEXT,since INT NOT NULL";
const customer_values = "c, CASE WHEN c % 3 = 0 THEN 'Gold' ELSE 'Silver' END, CASE WHEN c % 13 = 0 THEN NULL WHEN c % 2 = 0 THEN 'Consumer' ELSE 'Corporate' END, 2015 + c % 11";

fn create(comptime table: []const u8, comptime columns: []const u8, pad: usize) !void {
    var pads: [8192]u8 = undefined;
    const before = if (pad == 0) "" else try padding(&pads, "p", pad);
    try exec(try std.fmt.bufPrint(&text, "CREATE TABLE " ++ table ++ "({s}" ++ columns ++ ")", .{before}));
}

fn fill(comptime table: []const u8, comptime values: []const u8, comptime variable: []const u8, pad: usize, low: usize, high: usize) !void {
    var pads: [16384]u8 = undefined;
    const before = if (pad == 0) "" else try paddingValues(&pads, pad, variable);
    try exec(try std.fmt.bufPrint(&text, "INSERT INTO " ++ table ++ " SELECT {s}" ++ values ++ " FROM generate_series({d}::bigint, {d}) " ++ variable, .{ before, low, high }));
}

/// Query shapes; `$F`, `$S`, `$C` name the fact, store and customer
/// tables, `$T` is a tautology (`TRUE`, or one the compact paths decline).
const shapes = [_][]const u8{
    // Filters and aggregates on single columns, NULLs included.
    "SELECT COUNT(*), COUNT(qty), SUM(qty), MIN(amount), MAX(amount), SUM(amount) FROM $F WHERE qty >= 3 AND $T",
    "SELECT COUNT(*), SUM(amount) FROM $F WHERE qty IS NULL AND $T",
    "SELECT COUNT(*), MIN(day), MAX(day) FROM $F WHERE day >= DATE '2026-03-01' AND day < DATE '2026-06-01' AND $T",
    "SELECT SUM(amount - qty), SUM(amount * 2 + discount) FROM $F WHERE discount = 10 AND $T",
    // Grouping by a fact key, dense and sparse.
    "SELECT discount, COUNT(*), SUM(amount), MIN(qty), MAX(qty) FROM $F WHERE $T GROUP BY discount ORDER BY discount",
    "SELECT store_id, COUNT(*), SUM(amount) FROM $F WHERE $T GROUP BY store_id ORDER BY store_id",
    "SELECT qty, COUNT(*) FROM $F WHERE $T GROUP BY qty ORDER BY qty",
    // Joins to dimensions, grouped by dimension columns.
    "SELECT s.region, COUNT(*), SUM(f.amount), MIN(f.qty) FROM $F f JOIN $S s ON s.id = f.store_id WHERE $T GROUP BY s.region ORDER BY s.region",
    "SELECT c.tier, s.size, COUNT(*), SUM(f.amount), MAX(f.discount) FROM $F f JOIN $S s ON s.id = f.store_id JOIN $C c ON c.id = f.customer_id WHERE $T GROUP BY c.tier, s.size ORDER BY c.tier, s.size",
    "SELECT c.segment, f.discount, COUNT(*), SUM(f.amount) FROM $F f JOIN $C c ON c.id = f.customer_id WHERE $T GROUP BY c.segment, f.discount ORDER BY c.segment, f.discount",
    "SELECT c.since, COUNT(*), SUM(f.qty) FROM $F f JOIN $C c ON c.id = f.customer_id WHERE c.since >= 2020 AND $T GROUP BY c.since ORDER BY c.since",
    // DISTINCT counts.
    "SELECT s.region, COUNT(*), COUNT(DISTINCT f.customer_id), COUNT(DISTINCT f.qty) FROM $F f JOIN $S s ON s.id = f.store_id WHERE $T GROUP BY s.region ORDER BY s.region",
    "SELECT COUNT(DISTINCT customer_id), COUNT(DISTINCT store_id) FROM $F WHERE $T",
    // Membership filters.
    "SELECT s.region, COUNT(*), SUM(f.amount) FROM $F f JOIN $S s ON s.id = f.store_id WHERE f.customer_id IN (SELECT id FROM $C WHERE tier = 'Gold') AND $T GROUP BY s.region ORDER BY s.region",
    // Top-K and ordered projections.
    "SELECT id, amount, qty FROM $F WHERE $T ORDER BY amount DESC, id LIMIT 7",
    "SELECT id, store_id, day FROM $F WHERE qty = 4 AND $T ORDER BY id LIMIT 9",
    "SELECT id, qty FROM $F WHERE $T ORDER BY qty, id LIMIT 5",
    // Totals over a nested group.
    "SELECT COUNT(*), SUM(t) FROM (SELECT store_id, SUM(amount) AS t FROM $F WHERE $T GROUP BY store_id) x",
    // Self join on a key.
    "SELECT COUNT(*), SUM(a.amount) FROM $F a JOIN $F b ON b.id = a.id + 1 WHERE a.qty = b.qty AND $T",
};

fn render(out: []u8, shape: []const u8, wide: bool, tautology: []const u8) ![]const u8 {
    var at: usize = 0;
    var index: usize = 0;
    while (index < shape.len) {
        if (shape[index] == '$' and index + 1 < shape.len) {
            const piece: []const u8 = switch (shape[index + 1]) {
                'F' => if (wide) "wfact" else "fact",
                'S' => if (wide) "wstores" else "stores",
                'C' => if (wide) "wcustomers" else "customers",
                'T' => tautology,
                else => unreachable,
            };
            @memcpy(out[at..][0..piece.len], piece);
            at += piece.len;
            index += 2;
            continue;
        }
        out[at] = shape[index];
        at += 1;
        index += 1;
    }
    return out[0..at];
}

/// Every shape on the narrow copy, then the wide copy twice and in the
/// declined form: all equal.
fn compareAll(stage: []const u8) !void {
    var source: [4096]u8 = undefined;
    for (shapes, 0..) |shape, number| {
        try exec(try render(&source, shape, false, "TRUE"));
        const narrow_read = db.workspace.query.read_stats;
        const narrow_stream = db.workspace.query.stream_stats;
        const rows = result.row_count;
        const width = result.column_count;
        try check(rows <= expected.len and width <= expected[0].len);
        for (expected[0..rows], result.rows[0..rows]) |*want, row| @memcpy(want[0..width], row.cells[0..width]);
        const forms = [_]struct { wide: bool, tautology: []const u8 }{
            .{ .wide = true, .tautology = "TRUE" },
            .{ .wide = true, .tautology = "TRUE" },
            .{ .wide = true, .tautology = "id + 0 <> -1" },
            .{ .wide = false, .tautology = "id + 0 <> -1" },
        };
        for (forms, 0..) |form, attempt| {
            // A join shape's `id` would be ambiguous; qualify by the fact alias.
            const tautology = if (std.mem.indexOf(u8, shape, "$F f") != null and form.tautology.len > 4) "f.id + 0 <> -1"
                else if (std.mem.indexOf(u8, shape, "$F a") != null and form.tautology.len > 4) "a.id + 0 <> -1"
                else form.tautology;
            try exec(try render(&source, shape, form.wide, tautology));
            if (attempt == 0) {
                // The first wide run takes the narrow run's paths: the same
                // data reads the same compact columns and builds the same
                // summaries.
                const read = db.workspace.query.read_stats;
                const stream = db.workspace.query.stream_stats;
                const same_paths = std.meta.eql(read, narrow_read) and std.meta.eql(stream, narrow_stream);
                if (!same_paths) std.debug.print("wide columns {s}: shape {d} took other paths\n  narrow {any}\n  wide   {any}\n  narrow {any}\n  wide   {any}\n", .{ stage, number, narrow_read, read, narrow_stream, stream });
                try check(same_paths);
                if (!std.meta.eql(read, @as(@TypeOf(read), .{})) or !std.meta.eql(stream, @as(@TypeOf(stream), .{}))) compact_shapes += 1;
            }
            var same = result.row_count == rows and result.column_count == width;
            if (same) for (expected[0..rows], result.rows[0..rows]) |*want, row| {
                for (want[0..width], row.cells[0..width]) |*a, *b| if (Db.compareCells(a, b) != 0) {
                    same = false;
                };
            };
            if (!same) {
                std.debug.print("wide columns {s}: shape {d} differs ({s}, {s}, {d} vs {d} rows)\n", .{ stage, number, if (form.wide) "wide" else "narrow", tautology, result.row_count, rows });
                for (expected[0..@min(rows, result.row_count, 4)], result.rows[0..@min(rows, result.row_count, 4)]) |*want, row| {
                    for (want[0..width], row.cells[0..width]) |*a, *b| std.debug.print("  want {any}\n  got  {any}\n", .{ a.*, b.* });
                }
            }
            try check(same);
        }
    }
}

fn keyList(out: []u8, count: usize) ![]const u8 {
    var at: usize = 0;
    for (0..count) |index| {
        const piece = try std.fmt.bufPrint(out[at..], "{s}p{d}", .{ if (index == 0) "" else ",", index });
        at += piece.len;
    }
    return out[0..at];
}

fn scalar() !i64 {
    try check(result.row_count == 1);
    return switch (result.rows[0].cells[0]) {
        .integer => |value| value,
        else => error.WideColumnsContract,
    };
}

fn groupByManyKeys(keys: usize) !void {
    var list: [2048]u8 = undefined;
    const columns = try keyList(&list, keys);
    try exec(try std.fmt.bufPrint(&text, "SELECT COUNT(*), SUM(n) FROM (SELECT COUNT(*) AS n FROM wfact WHERE id <= 300 GROUP BY {s}) g", .{columns}));
    try check(result.row_count == 1);
    const groups = result.rows[0].cells[0];
    const total = result.rows[0].cells[1];
    try exec(try std.fmt.bufPrint(&text, "SELECT COUNT(*) FROM (SELECT DISTINCT {s} FROM wfact WHERE id <= 300) d", .{columns}));
    try check(std.meta.eql(result.rows[0].cells[0], groups));
    try exec("SELECT COUNT(*) FROM wfact WHERE id <= 300");
    const rows = try scalar();
    try check(switch (total) {
        .integer => |value| value == rows,
        .numeric => true,
        else => false,
    });
    try check(switch (groups) {
        .integer => |value| value > 1 and value <= rows,
        else => false,
    });
    // ROLLUP keeps the 64-key mask limit.
    const refused = db.execute(try std.fmt.bufPrint(&text, "SELECT COUNT(*) FROM wfact GROUP BY ROLLUP({s})", .{columns}), &result);
    try check(refused == error.StatementTooComplex);
}

/// Statements of a 130-column schema need more stack than a process's
/// main thread has in Debug builds; the server runs them on worker stacks.
const stack_bytes: usize = if (@import("builtin").mode == .debug) 256 << 20 else 4 << 20;

pub fn main(init: std.process.Init) !void {
    _ = init;
    var outcome: anyerror!void = {};
    const thread = try std.Thread.spawn(.{ .stack_size = stack_bytes }, runOn, .{&outcome});
    thread.join();
    return outcome;
}

fn runOn(outcome: *anyerror!void) void {
    outcome.* = run();
}

fn run() !void {
    var budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = dims, .versions = dims * 2, .typed_rows = true });
    budgets[0] = .{ .rows = n + 1024, .versions = n * 2 + 2048, .typed_rows = true };
    budgets[1] = budgets[0];
    const refs = try Db.queryReferenceCount(work_rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage.len) {
        std.debug.print("wide columns fixture needs {d} storage bytes\n", .{bytes});
        return error.WideColumnsContract;
    }
    try db.bindMemoryFor(storage[0..bytes], budgets, refs);
    db.bindWorkspaceMemory(&workspace, work_rows) catch |err| {
        std.debug.print("wide columns workspace: {s} ({d} bytes)\n", .{ @errorName(err), workspace.len });
        return err;
    };
    try db.bindValueMemory(&heap, &heap_scratch, heap_scratch.len);
    try result.bindMemory(&result_memory, 2048);
    try check(db.bindFactSummaryMemory(&fact_memory, &admit) == 8);
    row_arenas = .{ .context = &arenas, .acquire = Arenas.acquire, .release = Arenas.release };
    db.bindRowArenas(&row_arenas);

    try create("fact", fact_columns, 0);
    try create("wfact", fact_columns, fact_pad);
    try create("stores", store_columns, 0);
    try create("wstores", store_columns, dim_pad);
    try create("customers", customer_columns, 0);
    try create("wcustomers", customer_columns, dim_pad + 3);
    try check(db.tables[1].column_count == fact_pad + 7);
    try fill("stores", store_values, "s", 0, 1, 200);
    try fill("wstores", store_values, "s", dim_pad, 1, 200);
    try fill("customers", customer_values, "c", 0, 1, 1500);
    try fill("wcustomers", customer_values, "c", dim_pad + 3, 1, 1500);
    var low: usize = 1;
    while (low <= n) : (low += 1000) {
        const high = @min(low + 999, n);
        try fill("fact", fact_values, "i", 0, low, high);
        try fill("wfact", fact_values, "i", fact_pad, low, high);
    }
    try compareAll("loaded");

    // The same writes on both copies.
    const writes = [_][]const u8{
        "UPDATE $F SET qty = NULL WHERE id % 17 = 0",
        "UPDATE $F SET amount = amount + 1000, discount = 15 WHERE id % 23 = 0",
        "DELETE FROM $F WHERE id % 29 = 0",
        "UPDATE $S SET region = 9 WHERE id % 31 = 0",
        "UPDATE $C SET segment = NULL, tier = 'Gold' WHERE id % 37 = 0",
    };
    var source: [512]u8 = undefined;
    for (writes) |write| {
        try exec(try render(&source, write, false, ""));
        try exec(try render(&source, write, true, ""));
    }
    try compareAll("written");
    // Appends, with the padding of the wide copy.
    try fill("fact", fact_values, "i", 0, n + 1, n + 500);
    try fill("wfact", fact_values, "i", fact_pad, n + 1, n + 500);
    try compareAll("appended");

    // A plain GROUP BY over more keys than a grouping-set mask has bits:
    // the groups of 90 padding columns are their distinct combinations,
    // and their counts add up to the table.
    try groupByManyKeys(90);

    std.debug.print("{{\"suite\":\"sql-wide-columns\",\"pass\":true,\"assertions\":{d},\"columns\":{d},\"compact_shapes\":{d}}}\n", .{ assertions, config.columns, compact_shapes });
}
