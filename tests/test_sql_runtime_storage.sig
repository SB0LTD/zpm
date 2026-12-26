//! Runtime-sized table storage (Config.external_banks).
//!
//! A database compiled for 4096 table slots and 1600 columns binds one
//! region at startup (bindBankMemory: query references and a word arena)
//! and no slot holds storage until a table is created: CREATE TABLE, the
//! ALTER copy (CREATE INDEX included), replay and copies take a table's row
//! slots, versions, row and key indexes and one run per index from the
//! arena, a full table moves to a larger block, and DROP returns it all.
//! The contract compares the startup storage with the per-slot binding,
//! defines 2000+ small tables and a few large indexed ones, cycles CREATE /
//! INSERT / CREATE INDEX / DROP without the arena growing or splintering,
//! runs out of bank memory and past a table's row limit with clear errors
//! and keeps working, and checks that change-log replay into a fresh
//! database, a base snapshot restore and copyFromInto agree with the
//! primary.
const std = @import("std");
const sql = @import("sql");

const max_tables: usize = 4096;
const max_columns: usize = 1600;
const small_count: usize = 2100;

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .split_external_versions = true, .integral_external_versions = true, .external_schema = true, .external_banks = true,
    .compact_integral_scans = true, .block_presence_filters = true, .summary_groups = 16, .rollup_columns = 2,
    .tables = max_tables, .columns = max_columns, .rows_per_table = 2, .text_bytes = 16, .name_bytes = 32,
    .workspace_row_cells = 16, .integer_bits = 32, .work_rows = 256, .result_rows = 64, .tx_writes = 8192,
    .nulls_first_ascending = false, .expr_nodes = 8192, .expansion_bytes = 16384, .key_columns = 32, .view_dependencies = 64,
    .table_indexes = 24, .external_indexes = 24,
};
const Db = sql.Database(config);

const work_rows: usize = 256;
/// A new table's storage: 8 row slots and 24 versions; tables grow from there.
const policy: Db.BankPolicy = .{ .rows = 8, .versions = 24, .typed_rows = true, .max_rows = 1 << 20 };

// Zeroed globals initialised in place (no images in the executable).
var primary: Db = undefined;
var fresh: Db = undefined;
var copy: Db = undefined;
var tiny: Db = undefined;
var restored: Db = undefined;

fn initDatabases() void {
    for ([_]*Db{ &primary, &fresh, &copy, &tiny, &restored }) |db| {
        @memset(std.mem.asBytes(db), 0);
        db.initFresh();
    }
}

var result: Db.Result = .{};
var probe: Db.Result = .{};
var scratch: Db.ReplayScratch = .{};
var replay: Db.ReplayScratch = .{};

const schema_budget: Db.SchemaBudget = .{ .tables = 2400, .columns = 12_000, .view_bytes = 256 };
var schema_memory: [5][Db.schemaBytes(schema_budget) catch unreachable]u8 align(64) = undefined;
var replay_columns: [schema_budget.columns]Db.Column = undefined;
/// Bank regions: the primary's set of tables fits in 32 MB; the tiny one
/// in 256 KB.
const bank_bytes: usize = 32 << 20;
var banks: [4][bank_bytes]u8 align(64) = undefined;
var tiny_bank: [256 << 10]u8 align(64) = undefined;
var workspace: [5][2 << 20]u8 align(64) = undefined;
var result_memory: [2][64 * @sizeOf(Db.Row)]u8 align(64) = undefined;

/// Typed rows (BankPolicy.typed_rows) from a word arena per database.
var row_words: [5][4 << 20]u64 = undefined;
var row_arena: [5]sql.WordArena = undefined;
var row_arenas: [5]Db.RowArenas = undefined;

const Image = struct {
    bytes: [16 << 20]u8 = undefined,
    used: usize = 0,

    pub fn appendAll(self: *Image, bytes: []const u8) !void {
        if (bytes.len > self.bytes.len - self.used) return error.ImageCapacity;
        @memcpy(self.bytes[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
    }

    pub fn length(self: *const Image) !u64 {
        return self.used;
    }

    pub fn readAt(self: *const Image, offset: u64, bytes: []u8) !usize {
        if (offset >= self.used) return 0;
        const start: usize = @intCast(offset);
        const n = @min(bytes.len, self.used - start);
        @memcpy(bytes[0..n], self.bytes[start..][0..n]);
        return n;
    }
};
var image: Image = .{};
var image_scratch: [1 << 20]u8 = undefined;

fn acquireRows(context: *anyopaque, words: usize) ?[]u64 {
    const arena: *sql.WordArena = @ptrCast(@alignCast(context));
    return arena.acquire(words);
}

fn releaseRows(context: *anyopaque, block: []u64) void {
    const arena: *sql.WordArena = @ptrCast(@alignCast(context));
    // Released typed rows are overwritten at once: a reader still holding
    // a block a table moved out of (pinnedGrowth) sees garbage.
    @memset(block, 0xa5a5_a5a5_a5a5_a5a5);
    arena.release(block);
}

var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("runtime-storage contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.RuntimeStorageContract;
    }
}

fn trace(what: []const u8, err: anyerror) anyerror {
    std.debug.print("{s}: {s}\n", .{ what, @errorName(err) });
    return err;
}

fn bind(db: *Db, which: usize, bank: []u8, bank_policy: Db.BankPolicy) !void {
    const refs = try Db.queryReferenceCount(work_rows);
    db.bindBankMemory(bank, bank_policy, refs) catch |err| return trace("bindBankMemory", err);
    db.bindWorkspaceMemory(&workspace[which], 64) catch |err| return trace("bindWorkspaceMemory", err);
    db.bindSchemaMemory(&schema_memory[which], schema_budget) catch |err| return trace("bindSchemaMemory", err);
    row_arena[which] = sql.WordArena.init(&row_words[which]);
    row_arenas[which] = .{ .context = &row_arena[which], .acquire = acquireRows, .release = releaseRows };
    db.bindRowArenas(&row_arenas[which]);
}

var record: [1 << 20]u8 = undefined;
var log: [16 << 20]u8 = undefined;
var log_used: usize = 0;
var text: [64 << 10]u8 = undefined;

/// Runs a statement on the primary and keeps its change record.
fn run(source: []const u8) !void {
    var used: usize = 0;
    primary.executeChanges(source, &result, &record, &used, null, null) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source[0..@min(source.len, 160)], @errorName(err) });
        return err;
    };
    if (used == 0) return;
    if (log_used + 4 + used > log.len) return error.LogCapacity;
    std.mem.writeInt(u32, log[log_used..][0..4], @intCast(used), .little);
    @memcpy(log[log_used + 4 ..][0..used], record[0..used]);
    log_used += 4 + used;
}

fn exec(db: *Db, source: []const u8) !void {
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source[0..@min(source.len, 160)], @errorName(err) });
        return err;
    };
}

fn fails(db: *Db, source: []const u8, wanted: anyerror) !void {
    if (db.execute(source, &result)) |_| {
        std.debug.print("{s}: accepted, expected {s}\n", .{ source[0..@min(source.len, 160)], @errorName(wanted) });
        return error.RuntimeStorageContract;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s}, expected {s}\n", .{ source[0..@min(source.len, 160)], @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

fn scalar(db: *Db, source: []const u8) !i64 {
    db.execute(source, &probe) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try check(probe.row_count == 1);
    return probe.row(0)[0].integer;
}

/// INSERT INTO name VALUES (first, first * 3), ... for `count` rows.
fn insertRows(name: []const u8, first: usize, count: usize) ![]const u8 {
    var at: usize = 0;
    at += (try std.fmt.bufPrint(text[at..], "INSERT INTO {s} VALUES ", .{name})).len;
    for (0..count) |index| {
        const id = first + index;
        at += (try std.fmt.bufPrint(text[at..], "{s}({d}, {d})", .{ if (index == 0) "" else ", ", id, id * 3 })).len;
    }
    return text[0..at];
}

fn committed(table: anytype) bool {
    return table.live and !table.pending_create and !table.pending_drop and table.dead_csn == 0;
}

/// Every committed table agrees, definition and rows.
fn sameDatabase(a: *Db, b: *Db) !void {
    var tables: usize = 0;
    for (&a.tables) |*left| {
        if (!committed(left)) continue;
        tables += 1;
        var found: ?*@TypeOf(left.*) = null;
        for (&b.tables) |*right| if (committed(right) and right.oid == left.oid) {
            found = right;
        };
        const right = found orelse return check(false);
        try check(std.mem.eql(u8, left.name.slice(), right.name.slice()));
        try check(left.column_count == right.column_count and left.index_count == right.index_count);
        if (left.relkind == 'v') continue;
        var buffer: [160]u8 = undefined;
        const query = try std.fmt.bufPrint(&buffer, "SELECT COUNT(*), COALESCE(SUM(id), 0), COALESCE(SUM(v), 0) FROM {s}", .{left.name.slice()});
        a.execute(query, &probe) catch |err| return trace(query, err);
        const n = probe.row(0)[0].integer;
        const ids = probe.row(0)[1].integer;
        const values = probe.row(0)[2].integer;
        b.execute(query, &probe) catch |err| return trace(query, err);
        if (n != probe.row(0)[0].integer or ids != probe.row(0)[1].integer or values != probe.row(0)[2].integer)
            std.debug.print("{s}: {d} {d} {d} vs {d} {d} {d}\n", .{ left.name.slice(), n, ids, values, probe.row(0)[0].integer, probe.row(0)[1].integer, probe.row(0)[2].integer });
        try check(n == probe.row(0)[0].integer and ids == probe.row(0)[1].integer and values == probe.row(0)[2].integer);
    }
    var others: usize = 0;
    for (&b.tables) |*right| if (committed(right)) {
        others += 1;
    };
    try check(tables == others);
}

fn replayInto(target: *Db) !void {
    var at: usize = 0;
    while (at < log_used) {
        const length = std.mem.readInt(u32, log[at..][0..4], .little);
        target.applyChangeRecord(log[at + 4 ..][0..length], &scratch) catch |err| {
            std.debug.print("replay at byte {d}: {s}\n", .{ at, @errorName(err) });
            return err;
        };
        at += 4 + length;
    }
}

var out_buffer: [4096]u8 = undefined;

fn report(comptime format: []const u8, args: anytype) void {
    const line = std.fmt.bufPrint(&out_buffer, format, args) catch return;
    std.debug.print("{s}\n", .{line});
}

/// Bytes the per-slot binding (bindMemoryFor) takes for `slots` slots of
/// `rows` rows: the layout is the same for every slot.
fn slotBytes(rows: usize, versions: usize, refs: usize) !usize {
    const budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = rows, .versions = versions, .typed_rows = true });
    const all = try Db.backingBytesFor(budgets, refs);
    return (all - refs * 4) / config.tables;
}

fn slotIndex(db: *Db, name: []const u8) ?usize {
    for (db.tables[0..], 0..) |*table, slot| if (committed(table) and std.mem.eql(u8, table.name.slice(), name)) return slot;
    return null;
}

fn body() !void {
    initDatabases();
    const refs = try Db.queryReferenceCount(work_rows);

    // ---- startup: what the per-slot binding takes vs one bank region -----
    const small_slot = try slotBytes(8, 24, refs);
    const ramsql_slot = try slotBytes(4096, 8192, refs);
    try bind(&primary, 0, &banks[0], policy);
    try result.bindMemory(&result_memory[0], 64);
    try probe.bindMemory(&result_memory[1], 64);
    const empty = primary.bankUsage();
    try check(empty.used_words == 0 and empty.blocks == 0 and empty.region_bytes <= bank_bytes);
    for (primary.tables[0..]) |*table| try check(table.rows.len == 0 and table.versions.len == 0 and table.index_slots.len == 0);
    for ([_]usize{ 8, 256, 4096 }) |slots| {
        report("startup bound storage at {d} slots: per-slot binding {d} bytes (8 rows) / {d} bytes (4096 rows, 8192 versions, 8 index runs); banks {d} bytes of references, 0 bytes of tables",
            .{ slots, refs * 4 + slots * small_slot, refs * 4 + slots * ramsql_slot, refs * 4 });
    }
    const first_table = try Db.tableBankWords(policy, policy.rows, 0, 0);

    // ---- 2000+ small tables, a few large indexed ones ------------------
    var name: [32]u8 = undefined;
    for (0..small_count) |index| {
        const table_name = try std.fmt.bufPrint(&name, "s{d}", .{index});
        var buffer: [128]u8 = undefined;
        try run(try std.fmt.bufPrint(&buffer, "CREATE TABLE {s} (id INT PRIMARY KEY, v INT)", .{table_name}));
        try run(try std.fmt.bufPrint(&buffer, "INSERT INTO {s} VALUES ({d}, {d}), ({d}, {d})", .{ table_name, index, index * 2, index + 100000, 1 }));
    }
    const small_usage = primary.bankUsage();
    const s7 = &primary.tables[slotIndex(&primary, "s7").?];
    const small_words = primary.tableBankHeld(slotIndex(&primary, "s7").?);
    // GROUP BY synopses take a block of their own, sized for the groups
    // the table has (two rows: the first 8 groups per rollup).
    const first_rollups = Db.rollupBankWords(2, Db.rollup_first_groups, 2).?;
    if (small_words != first_table + first_rollups) report("small table: {d} words, bank {d} + rollups {d}", .{ small_words, first_table, first_rollups });
    try check(small_usage.blocks >= small_count and small_words == first_table + first_rollups);
    try check(s7.rollup_capacity == Db.rollup_first_groups and s7.rollups[0].valid and s7.rollups[0].used == 2 and s7.rollups[1].valid);
    try check(try scalar(&primary, "SELECT SUM(v) FROM s1999") == 3999);

    // A synopsis grows with its groups and stays exact; past
    // summary_groups it is dropped and its block returned.
    try run("CREATE TABLE grouped (k INT, v INT, w TEXT)");
    for (0..12) |round| {
        var buffer: [256]u8 = undefined;
        try run(try std.fmt.bufPrint(&buffer, "INSERT INTO grouped SELECT g % {d}, g, 'x' FROM generate_series(1, 120) AS s(g)", .{round + 1}));
    }
    const grouped = &primary.tables[slotIndex(&primary, "grouped").?];
    try check(grouped.rollup_capacity == 16 and grouped.rollups[0].valid and grouped.rollups[0].used == 12 and !grouped.rollups[1].valid);
    try exec(&primary, "SELECT k, COUNT(*), SUM(v) FROM grouped GROUP BY k ORDER BY k");
    try check(result.row_count == 12 and result.row(0)[1].integer == 371 and result.row(11)[0].integer == 11);
    var grouped_sum: i64 = 0;
    for (0..result.row_count) |row| grouped_sum += result.row(row)[2].integer;
    try check(grouped_sum == 12 * 120 * 121 / 2);
    try run("INSERT INTO grouped SELECT g, g, 'y' FROM generate_series(100, 110) AS s(g)");
    try check(!grouped.rollups[0].valid and grouped.rollup_words.len == 0 and grouped.rollup_capacity == 0);
    try check(try scalar(&primary, "SELECT COUNT(*) FROM (SELECT k FROM grouped GROUP BY k) AS t") == 23);
    try run("DROP TABLE grouped");

    try run("CREATE TABLE big (id INT PRIMARY KEY, v INT)");
    var inserted: usize = 0;
    while (inserted < 6000) : (inserted += 250) try run(try insertRows("big", inserted + 1, 250));
    try run("CREATE INDEX big_v ON big (v)");
    try run("CREATE TABLE big2 (id INT PRIMARY KEY, v INT)");
    try run("CREATE INDEX big2_v ON big2 (v)");
    try run("CREATE UNIQUE INDEX big2_id_v ON big2 (id, v)");
    inserted = 0;
    while (inserted < 3000) : (inserted += 250) try run(try insertRows("big2", inserted + 1, 250));
    // More than eight indexes on one table (sqljson_queryfuncs.out 1300):
    // only that table holds storage and definition room for them.
    const plain_definition = primary.definitionWords(slotIndex(&primary, "s8").?);
    for (0..config.table_indexes) |index| {
        var buffer: [96]u8 = undefined;
        try run(try std.fmt.bufPrint(&buffer, "CREATE INDEX s9_{d} ON s9 ((v + {d}))", .{ index, index }));
    }
    try fails(&primary, "CREATE INDEX s9_more ON s9 (v)", error.IndexCapacity);
    try check(std.mem.eql(u8, primary.messages.text(.message), "a table has more than 24 indexes besides its keys' (the table_indexes limit, a build option)"));
    try run("INSERT INTO s9 VALUES (500, 77)");
    try check(try scalar(&primary, "SELECT id FROM s9 WHERE v + 23 = 100") == 500);
    try check(primary.indexConsistent("s9").? and primary.indexTreesValid("s9").?);
    const one_index = primary.definitionWords(slotIndex(&primary, "big").?) - plain_definition;
    const many_indexes = primary.definitionWords(slotIndex(&primary, "s9").?) - plain_definition;
    try check(one_index != 0 and many_indexes > 20 * one_index and many_indexes < 28 * one_index);
    report("definition of a table: {d} bytes, {d} more per index", .{ plain_definition * 8, one_index * 8 });
    try check(try scalar(&primary, "SELECT COUNT(*) FROM big") == 6000);
    try check(try scalar(&primary, "SELECT SUM(v) FROM big WHERE v = 300") == 300);
    try check(try scalar(&primary, "SELECT COUNT(*) FROM big2 WHERE v = 9") == 1);
    // Every row updated twice: versions grow past the rows.
    try run("UPDATE big SET v = v + 1");
    try run("UPDATE big2 SET v = v + 1 WHERE id <= 2000");
    try check(try scalar(&primary, "SELECT SUM(v) FROM big WHERE v = 301") == 301);
    try check(try scalar(&primary, "SELECT COUNT(*) FROM big WHERE v > 0") == 6000);
    try run("DELETE FROM big2 WHERE id > 2500");
    try check(try scalar(&primary, "SELECT COUNT(*) FROM big2") == 2500);
    try check(primary.indexConsistent("big").? and primary.indexConsistent("big2").?);
    try check(primary.indexTreesValid("big").? and primary.indexTreesValid("big2").?);
    const big_slot = slotIndex(&primary, "big").?;
    try check(primary.tables[big_slot].rows.len >= 6000 and primary.tables[big_slot].index_count == 1);
    const after_big = primary.bankUsage();
    try check(after_big.grown > 0 and after_big.retired_blocks == 0);
    report("tables: {d} small at {d} bytes each, big {d} rows in {d} bytes; arena {d} of {d} words in use, {d} tables moved",
        .{ small_count, small_words * 8, primary.tables[big_slot].rows.len, primary.tableBankHeld(big_slot) * 8, after_big.used_words, after_big.arena_words, after_big.grown });
    // One statement growing many tables: 12 leaves of 20 rows each move
    // twice (8 -> 16 -> 32 row slots), each move retiring its bank, index
    // runs and typed block: 72 retired blocks, more than the inline list
    // holds; the rest spill into the arena until it ends
    // (partition_aggregate's 30,000-row INSERT into pagg_tab_ml).
    try run("CREATE TABLE spread (id INT PRIMARY KEY, v INT) PARTITION BY RANGE (id)");
    for (0..12) |leaf| {
        var buffer: [128]u8 = undefined;
        try run(try std.fmt.bufPrint(&buffer, "CREATE TABLE spread_{d} PARTITION OF spread FOR VALUES FROM ({d}) TO ({d})", .{ leaf, leaf * 20, leaf * 20 + 20 }));
    }
    const before_spread = primary.bankUsage();
    try run("INSERT INTO spread SELECT g, g * 3 FROM generate_series(0, 239) AS s(g)");
    const after_spread = primary.bankUsage();
    if (after_spread.grown < before_spread.grown + 24) report("spread: {d} moves", .{after_spread.grown - before_spread.grown});
    try check(after_spread.grown >= before_spread.grown + 24 and after_spread.retired_blocks == 0);
    try check(try scalar(&primary, "SELECT COUNT(*) FROM spread_0") == 20);
    try check(try scalar(&primary, "SELECT SUM(v) FROM spread_11") == 3 * (220 + 239) * 20 / 2);
    try run("DROP TABLE spread");
    try run("SELECT 1");
    // A temporary table takes and grows its storage the same way.
    try exec(&primary, "CREATE TEMP TABLE scratch_rows (id INT PRIMARY KEY, v INT)");
    try exec(&primary, try insertRows("scratch_rows", 1, 200));
    try check(try scalar(&primary, "SELECT SUM(v) FROM scratch_rows") == 3 * 200 * 201 / 2);
    try exec(&primary, "DROP TABLE scratch_rows");

    // ---- DROP / CREATE cycles return every block ---------------------------
    try run("CREATE TABLE cycle (id INT PRIMARY KEY, v INT)");
    try run("DROP TABLE cycle");
    try run("SELECT 1");
    const settled = primary.bankUsage();
    for (0..30) |round| {
        try run("CREATE TABLE cycle (id INT PRIMARY KEY, v INT)");
        try run(try insertRows("cycle", 1, 100 + round * 10));
        try run("CREATE INDEX cycle_v ON cycle (v)");
        try run("ALTER TABLE cycle ADD COLUMN w INT");
        try run(try insertRows("cycle(id, v)", 1000, 50));
        try check(try scalar(&primary, "SELECT COUNT(*) FROM cycle WHERE v = 3000") == 1);
        try run("DROP TABLE cycle");
        try run("SELECT 1");
        const now = primary.bankUsage();
        if (now.used_words != settled.used_words or now.blocks != settled.blocks or now.free_pieces > settled.free_pieces)
            report("round {d}: used {d} (settled {d}), blocks {d} ({d}), pieces {d} ({d})", .{ round, now.used_words, settled.used_words, now.blocks, settled.blocks, now.free_pieces, settled.free_pieces });
        try check(now.used_words == settled.used_words and now.blocks == settled.blocks and now.free_pieces <= settled.free_pieces);
    }

    // ---- out of bank memory, and past a table's row limit -------------------
    try bind(&tiny, 3, &tiny_bank, .{ .rows = 8, .versions = 24, .typed_rows = true, .max_rows = 4096 });
    try exec(&tiny, "CREATE TABLE small (id INT PRIMARY KEY, v INT)");
    try exec(&tiny, "INSERT INTO small VALUES (1, 2)");
    try exec(&tiny, "CREATE TABLE grows (id INT PRIMARY KEY, v INT)");
    var refused = false;
    var tiny_rows: usize = 0;
    while (tiny_rows < 100_000) : (tiny_rows += 200) {
        tiny.execute(try insertRows("grows", tiny_rows + 1, 200), &result) catch |err| {
            if (err != error.VersionCapacity) std.debug.print("tiny insert: {s}\n", .{@errorName(err)});
            try check(err == error.VersionCapacity);
            refused = true;
            break;
        };
    }
    try check(refused and tiny.bankUsage().refused > 0);
    // The refused statement changed nothing; the database keeps working.
    try check(try scalar(&tiny, "SELECT COUNT(*) FROM grows") == @as(i64, @intCast(tiny_rows)));
    try check(try scalar(&tiny, "SELECT v FROM small") == 2);
    try exec(&tiny, "INSERT INTO small VALUES (2, 3)");
    try exec(&tiny, "DROP TABLE grows");
    try exec(&tiny, "SELECT 1");
    try exec(&tiny, "CREATE TABLE capped (id INT PRIMARY KEY, v INT)");
    var capped: usize = 0;
    const cap_error = while (capped < 8192) : (capped += 256) {
        tiny.execute(try insertRows("capped", capped + 1, 256), &result) catch |err| break err;
    } else error.RuntimeStorageContract;
    if (cap_error != error.RowCapacity and cap_error != error.VersionCapacity) std.debug.print("capped insert: {s}\n", .{@errorName(cap_error)});
    try check(cap_error == error.RowCapacity or cap_error == error.VersionCapacity);
    try check(try scalar(&tiny, "SELECT SUM(v) FROM small") == 5);
    try check(try scalar(&tiny, "SELECT COUNT(*) FROM capped") == @as(i64, @intCast(capped)));

    // ---- replay into a fresh database, a copy, a base snapshot restore -------
    try bind(&fresh, 1, &banks[1], policy);
    try replayInto(&fresh);
    try sameDatabase(&primary, &fresh);
    try check(fresh.bankUsage().retired_blocks == 0);
    try bind(&copy, 2, &banks[2], policy);
    copy.copyFromInto(&primary) catch |err| return trace("copyFromInto", err);
    try sameDatabase(&primary, &copy);
    try check(copy.bankUsage().used_words == primary.bankUsage().used_words);
    try exec(&copy, try insertRows("big", 100_001, 100));
    try check(try scalar(&copy, "SELECT COUNT(*) FROM big") == 6100);
    // Base images hold tables without secondary indexes (they stay in the
    // change log); dropping them leaves vacant slots between tables.
    try run("DROP INDEX big_v");
    try run("DROP INDEX big2_v");
    try run("DROP INDEX big2_id_v");
    Db.BaseSnapshot.write(&primary, &image, &image_scratch) catch |err| return trace("snapshot", err);
    try bind(&restored, 4, &banks[3], policy);
    replay.bindColumns(&replay_columns);
    Db.BaseSnapshot.restore(&restored, &image, primary.csn, &image_scratch, &replay) catch |err| return trace("restore", err);
    try sameDatabase(&primary, &restored);
    try check(try scalar(&restored, "SELECT COUNT(*) FROM big2 WHERE v = 10") == 1);
    try pinnedGrowth();
    const usage = primary.bankUsage();
    report("{{\"suite\":\"runtime-storage\",\"passed\":true,\"assertions\":{d},\"image_bytes\":{d},\"slot_bytes_8_rows\":{d},\"slot_bytes_4096_rows\":{d},\"small_table_bytes\":{d},\"arena_used_bytes\":{d},\"arena_peak_bytes\":{d},\"moves\":{d}}}",
        .{ assertions, @sizeOf(Db), small_slot, ramsql_slot, small_words * 8, usage.used_words * 8, usage.peak_words * 8, usage.grown });
}

/// Statements a pinned image's pause runs on `db`, one every `every` calls.
const Growers = struct {
    db: *Db,
    statements: []const []const u8,
    every: usize,
    calls: usize = 0,
    ran: usize = 0,
    failed: bool = false,

    fn run(raw: ?*anyopaque) bool {
        const self: *Growers = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.calls % self.every != 0 or self.ran == self.statements.len) return false;
        const source = self.statements[self.ran];
        self.ran += 1;
        self.db.execute(source, &result) catch |err| {
            std.debug.print("pinned writer {s}: {s}\n", .{ source[0..@min(source.len, 80)], @errorName(err) });
            self.failed = true;
        };
        return true;
    }
};

var grow_text: [8][24 << 10]u8 = undefined;

/// `INSERT INTO name VALUES ...` of `count` rows from `first`, in its own buffer.
fn growRows(buffer: usize, name: []const u8, first: usize, count: usize) ![]const u8 {
    const made = try insertRows(name, first, count);
    @memcpy(grow_text[buffer][0..made.len], made);
    return grow_text[buffer][0..made.len];
}

fn blockOf(db: *Db, name: []const u8) usize {
    return @intFromPtr(db.tables[slotIndex(db, name).?].rows.ptr);
}

/// A pinned image (checkpoint rotation) while tables move to larger blocks
/// between its rows: the table being scanned, one scanned before and one
/// after. Moves keep slot positions; the scan re-reads the table's block
/// for every row, and the blocks moved out of (released at each statement
/// end and reused by later ones) are never read after a pause. The image
/// equals the image of the pinned state byte for byte and restores it. A
/// DROP between rows (its storage released) ends the image.
fn pinnedGrowth() !void {
    @memset(std.mem.asBytes(&copy), 0);
    copy.initFresh();
    try bind(&copy, 2, &banks[2], policy);
    copy.bank_pool.poison_released = true;
    try exec(&copy, "CREATE TABLE early (id INT PRIMARY KEY, v INT)");
    try exec(&copy, try insertRows("early", 1, 4));
    try exec(&copy, "CREATE TABLE scanned (id INT PRIMARY KEY, v INT)");
    try exec(&copy, try insertRows("scanned", 1, 60));
    try exec(&copy, "CREATE TABLE late (id INT PRIMARY KEY, v INT)");
    try exec(&copy, try insertRows("late", 1, 4));
    try exec(&copy, "CREATE TABLE doomed (id INT PRIMARY KEY, v INT)");
    try exec(&copy, try insertRows("doomed", 1, 30));
    var reference: Image = .{};
    reference = .{};
    Db.BaseSnapshot.write(&copy, &reference, &image_scratch) catch |err| return trace("reference image", err);
    const csn = copy.csn;
    const grown = copy.bankUsage().grown;
    const blocks = [_]usize{ blockOf(&copy, "early"), blockOf(&copy, "scanned"), blockOf(&copy, "late") };

    var frozen: Db.BaseSnapshot.Frozen = .{};
    try Db.BaseSnapshot.pin(&copy, &frozen);
    // Pauses come once per row slot counted and per row written, over the
    // slots in use at the pin (early 4 + 4, scanned 60 + 60, ...): with one
    // statement every 9th call, scanned moves to a larger block while it
    // is counted and twice (statements 7, 8) while its rows are written.
    // Moved-out blocks are poisoned as they are released: a scan that kept
    // reading one fails (checked by caching the table across pauses).
    var writers: Growers = .{ .db = &copy, .every = 9, .statements = &.{
        try growRows(0, "early", 100, 40),     try growRows(1, "scanned", 1000, 100),
        "UPDATE scanned SET v = v + 1",        try growRows(2, "late", 100, 60),
        "DELETE FROM scanned WHERE id < 30",   try growRows(3, "early", 1000, 500),
        try growRows(4, "late", 1000, 300),    try growRows(5, "scanned", 2000, 200),
        try growRows(6, "scanned", 5000, 400), try growRows(7, "scanned", 9000, 800),
        "UPDATE late SET v = v + 1",
    } };
    var pinned: Image = .{};
    pinned = .{};
    Db.BaseSnapshot.writePinned(&copy, &frozen, &pinned, &image_scratch, .{ .context = &writers, .run = Growers.run }) catch |err| return trace("pinned image", err);
    Db.BaseSnapshot.unpin(&copy);
    try check(!writers.failed and writers.ran == writers.statements.len);
    // Each table moved, at least twice for the scanned one.
    try check(copy.bankUsage().grown >= grown + 5);
    try check(blockOf(&copy, "early") != blocks[0] and blockOf(&copy, "scanned") != blocks[1] and blockOf(&copy, "late") != blocks[2]);
    try check(pinned.used == reference.used and std.mem.eql(u8, pinned.bytes[0..pinned.used], reference.bytes[0..reference.used]));

    @memset(std.mem.asBytes(&restored), 0);
    restored.initFresh();
    try bind(&restored, 4, &banks[3], policy);
    Db.BaseSnapshot.restore(&restored, &pinned, csn, &image_scratch, &replay) catch |err| return trace("pinned restore", err);
    try check(try scalar(&restored, "SELECT COUNT(*) FROM scanned") == 60);
    try check(try scalar(&restored, "SELECT SUM(v) FROM scanned") == 3 * 60 * 61 / 2);
    try check(try scalar(&restored, "SELECT COUNT(*) FROM early") == 4 and try scalar(&restored, "SELECT COUNT(*) FROM late") == 4);
    try check(try scalar(&restored, "SELECT COUNT(*) FROM doomed") == 30);

    // Growth, then a DROP that returns its table's storage, between rows.
    try Db.BaseSnapshot.pin(&copy, &frozen);
    var dropping: Growers = .{ .db = &copy, .every = 5, .statements = &.{
        try growRows(0, "early", 20_000, 900), "DROP TABLE doomed", try growRows(1, "late", 20_000, 900),
    } };
    var interrupted: Image = .{};
    interrupted = .{};
    if (Db.BaseSnapshot.writePinned(&copy, &frozen, &interrupted, &image_scratch, .{ .context = &dropping, .run = Growers.run })) |_| {
        return error.DropAccepted;
    } else |err| try check(err == error.SnapshotInterrupted);
    Db.BaseSnapshot.unpin(&copy);
    try check(!dropping.failed and dropping.ran == 2);
    try check(slotIndex(&copy, "doomed") == null);
    // The next pinned image is the current state's and restores it.
    try exec(&copy, try insertRows("late", 30_000, 50));
    try Db.BaseSnapshot.pin(&copy, &frozen);
    var again: Image = .{};
    again = .{};
    Db.BaseSnapshot.writePinned(&copy, &frozen, &again, &image_scratch, null) catch |err| return trace("image after drop", err);
    Db.BaseSnapshot.unpin(&copy);
    var current: Image = .{};
    current = .{};
    Db.BaseSnapshot.write(&copy, &current, &image_scratch) catch |err| return trace("current image", err);
    try check(again.used == current.used and std.mem.eql(u8, again.bytes[0..again.used], current.bytes[0..current.used]));
    @memset(std.mem.asBytes(&restored), 0);
    restored.initFresh();
    try bind(&restored, 4, &banks[3], policy);
    Db.BaseSnapshot.restore(&restored, &again, copy.csn, &image_scratch, &replay) catch |err| return trace("restore after drop", err);
    try sameDatabase(&copy, &restored);
}

/// 1600-column statements need more stack than a main thread has in Debug
/// builds; servers run them on worker stacks.
const stack_bytes: usize = 512 << 20;

fn runOn(outcome: *anyerror!void) void {
    outcome.* = body();
}

pub fn main() !void {
    var outcome: anyerror!void = {};
    const thread = try std.Thread.spawn(.{ .stack_size = stack_bytes }, runOn, .{&outcome});
    thread.join();
    return outcome;
}
