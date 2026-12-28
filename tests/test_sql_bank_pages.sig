//! Table banks whose large blocks take pages of their own
//! (Config.external_banks, BankPolicy.page_words).
//!
//! A plan that holds room for every index a table could have reserves about
//! 35 bytes per row and index that most tables never use. With page_words
//! the plan counts at most that many words of index runs per table, runs at
//! least that large come from the slot's row arenas when an index exists,
//! and a bank block the arena has no room for (the copy CREATE INDEX makes,
//! a table that grew) comes from there too. The contract plans an arena for
//! one table without indexes, creates indexes on it, grows it past the plan,
//! and checks the answers, that every block returns to where it came from,
//! and that page memory running out refuses the statement and nothing else.
//! It also checks the non-NULL planes of the scan projection across the moves.
const std = @import("std");
const sql = @import("sql");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .split_external_versions = true, .integral_external_versions = true, .external_schema = true, .external_banks = true,
    .compact_integral_scans = true, .block_presence_filters = true, .summary_groups = 16, .rollup_columns = 2,
    .tables = 64, .columns = 32, .rows_per_table = 2, .text_bytes = 16, .name_bytes = 32,
    .workspace_row_cells = 16, .integer_bits = 32, .work_rows = 256, .result_rows = 64, .tx_writes = 8192,
    .nulls_first_ascending = false, .expr_nodes = 8192, .expansion_bytes = 16384, .key_columns = 16,
    .table_indexes = 8, .external_indexes = 8,
};
const Db = sql.Database(config);

const work_rows: usize = 256;
const planned_rows: usize = 6000;
const page_words: usize = 4096;
const plain: Db.BankPolicy = .{ .rows = 64, .versions = 192, .typed_rows = true, .max_rows = 1 << 20 };
const paged: Db.BankPolicy = .{ .rows = 64, .versions = 192, .typed_rows = true, .max_rows = 1 << 20, .page_words = page_words };

var db: Db = undefined;
var result: Db.Result = .{};
const schema_budget: Db.SchemaBudget = .{ .tables = 32, .columns = 256, .view_bytes = 256 };
var schema_memory: [Db.schemaBytes(schema_budget) catch unreachable]u8 align(64) = undefined;
var bank: [32 << 20]u8 align(64) = undefined;
var workspace: [2 << 20]u8 align(64) = undefined;
var result_memory: [64 * @sizeOf(Db.Row)]u8 align(64) = undefined;
var page_memory: [2 << 20]u64 = undefined;
var page_arena: sql.WordArena = undefined;
var page_source: Db.RowArenas = undefined;
var text: [64 << 10]u8 = undefined;
/// Page blocks are refused while set.
var starved = false;

fn acquire(context: *anyopaque, words: usize) ?[]u64 {
    if (starved) return null;
    const arena: *sql.WordArena = @ptrCast(@alignCast(context));
    return arena.acquire(words);
}
fn release(context: *anyopaque, block: []u64) void {
    const arena: *sql.WordArena = @ptrCast(@alignCast(context));
    if (!arena.owns(block)) @panic("a bank block was returned to the pages");
    @memset(block, 0xa5a5_a5a5_a5a5_a5a5);
    arena.release(block);
}

var assertions: usize = 0;
fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("bank-pages contract failed at assertion {d}\n", .{assertions});
        return error.BankPagesContract;
    }
}

fn exec(source: []const u8) !void {
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source[0..@min(source.len, 160)], @errorName(err) });
        return err;
    };
}

fn scalar(source: []const u8) !i64 {
    try exec(source);
    try check(result.row_count == 1);
    return result.row(0)[0].integer;
}

/// Rows [first, first + count): v is NULL for every seventh.
fn insert(first: usize, count: usize) !void {
    var at: usize = (try std.fmt.bufPrint(&text, "INSERT INTO t VALUES ", .{})).len;
    for (first..first + count) |id| {
        const comma = if (id == first) "" else ",";
        at += (if (id % 7 == 0) try std.fmt.bufPrint(text[at..], "{s}({d},{d},NULL)", .{ comma, id, id % 100 })
            else try std.fmt.bufPrint(text[at..], "{s}({d},{d},{d})", .{ comma, id, id % 100, id * 3 })).len;
    }
    try exec(text[0..at]);
}

fn slotOf(name: []const u8) ?usize {
    for (db.tables[0..], 0..) |*table, slot| {
        if (table.live and !table.pending_create and table.dead_csn == 0 and std.mem.eql(u8, table.name.slice(), name)) return slot;
    }
    return null;
}

/// The projection's planes agree with the rows, slot by slot.
fn planes() !void {
    const table = &db.tables[slotOf("t") orelse return check(false)];
    var seen: usize = 0;
    var block: usize = 0;
    while (block < table.scan_high) : (block += 64) {
        const count = @min(@as(usize, 64), table.scan_high - block);
        const bits = Db.scanPresentBlock(table, 2, block, count);
        for (0..count) |i| {
            const slot = block + i;
            try check((((bits >> @intCast(i)) & 1) != 0) == Db.scanPresent(table, 2, slot));
            if (table.scan_live[slot] == 0) continue;
            seen += 1;
            try check(Db.scanPresent(table, 0, slot) and Db.scanPresent(table, 1, slot));
            try check(Db.scanPresent(table, 2, slot) == (@mod(Db.scanValue(table, 0, slot), 7) != 0));
        }
    }
    try check(seen == @as(usize, @intCast(try scalar("SELECT COUNT(*) FROM t"))));
}

fn answers(rows: i64) !void {
    try check(try scalar("SELECT COUNT(*) FROM t") == rows);
    try check(try scalar("SELECT COUNT(v) FROM t WHERE k >= 0") == rows - @divTrunc(rows, 7));
    try check(try scalar("SELECT id FROM t WHERE v = 300") == 100);
    try check(try scalar("SELECT COUNT(*) FROM t WHERE id = 4321 AND k = 21") == 1);
    try planes();
}

pub fn main() !void {
    // The plan: one table's bank and page_words, not eight index runs.
    const bare = try Db.tableBankWords(plain, planned_rows, 0, 0);
    const whole = try Db.tableBankWords(plain, planned_rows, 0, 8);
    const planned = try Db.tableBankWords(paged, planned_rows, 0, 8);
    try check(planned == bare + page_words and whole > planned * 2);

    @memset(std.mem.asBytes(&db), 0);
    db.initFresh();
    const refs = try Db.queryReferenceCount(work_rows);
    const small = try Db.tableBankWords(paged, paged.rows, 0, 0);
    const bytes = try Db.bankBytes(refs, planned + small * 4);
    try check(bytes <= bank.len);
    try db.bindBankMemory(bank[0..bytes], paged, refs);
    try db.bindWorkspaceMemory(&workspace, 64);
    try db.bindSchemaMemory(&schema_memory, schema_budget);
    page_arena = sql.WordArena.init(&page_memory);
    page_source = .{ .context = &page_arena, .acquire = acquire, .release = release };
    db.bindRowArenas(&page_source);
    try result.bindMemory(&result_memory, 64);

    db.tables[0].bank_plan = .{ .rows = planned_rows };
    try exec("CREATE TABLE t (id INT PRIMARY KEY, k INT NOT NULL, v INT)");
    try check(db.tables[0].rows.len == planned_rows);
    var next: usize = 1;
    while (next <= 5000) : (next += 250) try insert(next, 250);
    try answers(5000);
    try check(db.bankUsage().grown == 0);

    // Each index copies the table: the arena has no room for a second bank.
    const before = page_arena.used;
    try exec("CREATE INDEX t_v ON t (v)");
    try exec("CREATE INDEX t_k ON t (k)");
    try exec("SELECT 1");
    try check(page_arena.used > before and db.tables[slotOf("t").?].index_count == 2);
    try answers(5000);
    try check(db.indexConsistent("t").? and db.indexTreesValid("t").?);

    // Past the plan: the table moves, its blocks from wherever they fit.
    next = 5001;
    while (next <= 12000) : (next += 250) try insert(next, 250);
    try check(db.bankUsage().grown > 0 and db.bankUsage().retired_blocks == 0);
    try answers(12000);
    try exec("DELETE FROM t WHERE id > 9000");
    try answers(9000);
    try insert(9001, 200);
    try answers(9200);

    // No pages: the statement is refused, the table stays as it was.
    starved = true;
    if (db.execute("CREATE INDEX t_kv ON t (k, v)", &result)) |_| return error.PagesNotNeeded else |err|
        try check(err == error.VersionCapacity);
    starved = false;
    try answers(9200);
    try check(db.indexConsistent("t").?);

    try exec("DROP TABLE t");
    try exec("SELECT 1");
    try check(page_arena.used == 0 and page_arena.blocks == 0 and db.bankUsage().used_words == 0);
    std.debug.print("PASS bank pages: {d} assertions, plan {d} words instead of {d}\n", .{ assertions, planned, whole });
}
