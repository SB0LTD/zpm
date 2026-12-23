//! A banked table that outgrows half its bank arena (Config.external_banks).
//!
//! An embedder's database whose versions carry every configured column
//! (no split versions: Galaxy's libsqlite3 is compiled for 128 columns, so
//! each version of a 7-column table is 128 cells) holds a table whose block
//! is more than half the arena. Moving it to a larger block needs a second
//! block of at least its size while it still holds the first: no arena
//! piece is that large, and every new row was refused with VersionCapacity
//! (WhatsApp's analytics table event_config: 15,360 row slots in a
//! 35.8M-word block of a 67.1M-word arena, the largest free piece 29.7M).
//! The table held three versions per row slot and used one: growing its
//! row slots may give back the version slots it never used (above
//! version_high), which leaves a block small enough to take.
//!
//! The contract inserts row by row past the point where the table's block
//! is over half the arena (row 1,921 was refused before: the lean move),
//! then upserts every row again 520 per statement (each a new version: the
//! versions grow back) and in rounds, as INSERT OR REPLACE churn does,
//! checking the rows each time.
const std = @import("std");
const sql = @import("sql");

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true, .external_schema = true,
    .external_banks = true, .external_indexes = 4,
    .tables = 16, .columns = 128, .rows_per_table = 2, .name_bytes = 96, .text_bytes = 32,
    .integer_bits = 64, .work_rows = 256, .result_rows = 64, .tx_writes = 1 << 15,
    .nulls_first_ascending = true, .expr_nodes = 8192, .expansion_bytes = 16384, .key_columns = 16,
    .table_indexes = 4,
};
const Db = sql.Database(config);

const work_rows: usize = 256;
/// Galaxy's policy: 64 row slots and 192 versions to begin with.
const policy: Db.BankPolicy = .{ .rows = 64, .versions = 192 };

var db: Db = undefined;
var result: Db.Result = .{};
var probe: Db.Result = .{};

const schema_budget: Db.SchemaBudget = .{ .tables = 8, .columns = 256, .view_bytes = 256 };
var schema_memory: [Db.schemaBytes(schema_budget) catch unreachable]u8 align(64) = undefined;
/// The arena: a table of a few thousand rows passes half of it.
const arena_bytes: usize = 64 << 20;
var bank: [arena_bytes + (4 << 20)]u8 align(64) = undefined;
var workspace: [64 << 20]u8 align(64) = undefined;
var text: [1 << 20]u8 = undefined;
const result_cells: usize = 4096;
var result_memory: [2][result_cells * @sizeOf(Db.Cell) + (1 << 20)]u8 align(64) = undefined;

var assertions: usize = 0;
/// true: each move of the table said (its row slots, versions and words).
const trace_growth = false;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("bank-lean-growth contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.BankLeanGrowthContract;
    }
}

fn exec(source: []const u8) !void {
    db.execute(source, &result) catch |err| {
        const u = db.bankUsage();
        std.debug.print("{s}: {s}\n  bank arena: {d} of {d} words used, largest free {d}, {d} grown, {d} refused\n", .{
            source[0..@min(source.len, 120)], @errorName(err), u.used_words, u.arena_words, u.largest_free_words, u.grown, u.refused,
        });
        for (db.tables[0..], 0..) |*t, i| if (t.live and db.tableBankHeld(i) > 0) std.debug.print("  table {s}: {d} words, {d} row slots, {d} versions ({d} used)\n", .{ t.name.slice(), db.tableBankHeld(i), t.rows.len, t.versions.len, t.version_high });
        return err;
    };
}

fn scalar(source: []const u8) !i64 {
    db.execute(source, &probe) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try check(probe.row_count == 1);
    return probe.row(0)[0].integer;
}

fn tableSlot(name: []const u8) ?usize {
    for (db.tables[0..], 0..) |*table, slot| if (table.live and std.mem.eql(u8, table.name.slice(), name)) return slot;
    return null;
}

/// One upsert of rows [first, first + count) with round `round`'s values,
/// as INSERT OR REPLACE ... ON CONFLICT (hash) DO UPDATE writes them.
fn upsert(first: usize, count: usize, round: usize) ![]const u8 {
    var at: usize = 0;
    at += (try std.fmt.bufPrint(text[at..], "INSERT INTO event_config (id, hash, ident, name, rate, ref, deid) VALUES ", .{})).len;
    for (0..count) |k| {
        const i = first + k;
        at += (try std.fmt.bufPrint(text[at..], "{s}({d}, {d}, {d}, 'wam_event_{d}', 1, -1, 0)", .{ if (k == 0) "" else ", ", i + 1, @as(i64, @intCast(i)) * 7919 - 4_000_000, round * 31 + i, i })).len;
    }
    at += (try std.fmt.bufPrint(text[at..], " ON CONFLICT (hash) DO UPDATE SET ident = excluded.ident, name = excluded.name, rate = excluded.rate, ref = excluded.ref, deid = excluded.deid", .{})).len;
    return text[0..at];
}

pub fn main() !void {
    @memset(std.mem.asBytes(&db), 0);
    db.initFresh();
    const refs = try Db.queryReferenceCount(work_rows);
    const bank_len = try Db.bankBytes(refs, arena_bytes / 8);
    try check(bank_len <= bank.len);
    try db.bindBankMemory(bank[0..bank_len], policy, refs);
    const work_len = try Db.queryWorkspaceBytes(work_rows);
    try check(work_len <= workspace.len);
    try db.bindWorkspaceMemory(workspace[0..work_len], work_rows);
    try db.bindSchemaMemory(&schema_memory, schema_budget);
    try result.bindCells(&result_memory[0], result_cells);
    try probe.bindCells(&result_memory[1], result_cells);
    const arena_words = db.bankUsage().arena_words;

    try exec("CREATE TABLE event_config (id BIGINT PRIMARY KEY, hash BIGINT UNIQUE, ident BIGINT, name TEXT, rate BIGINT, ref BIGINT, deid BIGINT)");
    const slot = tableSlot("event_config") orelse return check(false);

    // Row by row until the block passes half the arena, and on: each new
    // row past that point needs the lean move.
    var rows: usize = 0;
    var past_half: usize = 0;
    var last_versions: usize = 0;
    while (rows < 2600) : (rows += 1) {
        try exec(try upsert(rows, 1, 0));
        if (db.tableBankHeld(slot) > arena_words / 2) past_half += 1;
        if (trace_growth and db.tables[slot].versions.len != last_versions) {
            last_versions = db.tables[slot].versions.len;
            std.debug.print("  row {d}: {d} row slots, {d} versions, {d} words\n", .{ rows, db.tables[slot].rows.len, last_versions, db.tableBankHeld(slot) });
        }
    }
    try check(past_half > 200);
    try check(try scalar("SELECT COUNT(*) FROM event_config") == 2600);
    const table = &db.tables[slot];
    std.debug.print("bank-lean-growth: 2600 rows: block {d} of {d} words, {d} row slots, {d} versions ({d} used), {d} grown, {d} refused\n", .{
        db.tableBankHeld(slot), arena_words, table.rows.len, table.versions.len, table.version_high, db.bankUsage().grown, db.bankUsage().refused,
    });

    // Every row again, 500 new versions per statement.
    var first0: usize = 0;
    while (first0 < 2600) : (first0 += 520) try exec(try upsert(first0, 520, 1));
    try check(try scalar("SELECT COUNT(*) FROM event_config") == 2600);
    try check(try scalar("SELECT CAST(SUM(ident) AS BIGINT) FROM event_config") == 31 * 2600 + 2600 * 2599 / 2);

    // Churn in rounds: the rows' old versions are reclaimed and reused.
    var round: usize = 2;
    while (round < 8) : (round += 1) {
        var first: usize = 0;
        while (first < 2600) : (first += 520) try exec(try upsert(first, 520, round));
        try check(try scalar("SELECT COUNT(*) FROM event_config") == @as(i64, @intCast(rows)));
    }
    try check(try scalar("SELECT COUNT(DISTINCT hash) FROM event_config") == @as(i64, @intCast(rows)));
    const u = db.bankUsage();
    std.debug.print("bank-lean-growth: {d} rows after churn: block {d} words, {d} versions; arena {d} used, peak {d}, {d} grown, {d} refused\n", .{
        rows, db.tableBankHeld(slot), db.tables[slot].versions.len, u.used_words, u.peak_words, u.grown, u.refused,
    });
    std.debug.print("bank-lean-growth contract: {d} assertions passed\n", .{assertions});
}
