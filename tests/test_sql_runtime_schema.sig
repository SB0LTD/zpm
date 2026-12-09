//! Runtime-sized schemas (Config.external_schema).
//!
//! A database compiled for PostgreSQL-like maximums (1600 columns per
//! table) takes its catalog relations and every table's column definitions
//! from schema memory bound at startup (bindSchemaMemory, sized by
//! schemaBytes from a SchemaBudget), so memory follows the schema actually
//! defined. The contract reports the image and the bytes a table and a
//! column take, defines many narrow tables and a few 1600-column ones in
//! one database, cycles CREATE / DROP / ALTER ADD / DROP COLUMN without the
//! arena growing or leaking, runs out of schema memory with a clear
//! capacity error (CatalogCapacity, 53200) and keeps working, and replays
//! the change log into a fresh database and copies the database: catalog
//! and rows must agree.
const std = @import("std");
const sql = @import("sql");

const max_tables: usize = 4096;
/// Tables the schema memory is budgeted for: far below max_tables.
const bound_tables: usize = 1400;
const narrow_count: usize = 1200;
const max_columns: usize = 1600;

const config: sql.Config = .{
    .external_storage = true, .external_workspace = true, .external_results = true,
    .split_external_versions = true, .integral_external_versions = true, .external_schema = true,
    .tables = max_tables, .columns = max_columns, .rows_per_table = 2, .text_bytes = 16, .name_bytes = 32,
    .workspace_row_cells = 16, .integer_bits = 32, .work_rows = 256, .result_rows = 64, .tx_writes = 8192,
    .nulls_first_ascending = false, .expr_nodes = 8192, .expansion_bytes = 16384, .key_columns = 32, .view_dependencies = 64,
};
/// The same build with static definitions, for the size comparison.
const static_config: sql.Config = blk: {
    var c = config;
    c.external_schema = false;
    // Inline definitions do not fit 4096 x 1600 at all (a catalog relation
    // alone passes the 4 GiB type limit): compare at 64 tables.
    c.tables = 64;
    break :blk c;
};
const Db = sql.Database(config);
const StaticDb = sql.Database(static_config);

const rows: usize = 8;
const versions: usize = 32;
const work_rows: usize = 256;

// Zeroed globals (no 50 MB images in the executable), initialised in
// place by initDatabases.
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
var replay: Db.ReplayScratch = .{};
var replay_columns: [budget.columns]Db.Column = undefined;
var result: Db.Result = .{};
var probe: Db.Result = .{};
var scratch: Db.ReplayScratch = .{};

const budget: Db.SchemaBudget = .{ .tables = bound_tables, .columns = 12_000, .view_bytes = 256 };
var schema_memory: [4][Db.schemaBytes(budget) catch unreachable]u8 align(64) = undefined;
var tiny_schema: [Db.schemaBytes(.{ .tables = 4, .columns = 64 }) catch unreachable]u8 align(64) = undefined;
var storage: [5][16 << 20]u8 align(64) = undefined;
var workspace: [5][2 << 20]u8 align(64) = undefined;
var result_memory: [2][64 * @sizeOf(Db.Row)]u8 align(64) = undefined;

/// Typed row memory (TableBudget.typed_rows) from a word arena per database.
var row_words: [5][2 << 20]u64 = undefined;
var row_arena: [5]sql.WordArena = undefined;
var row_arenas: [5]Db.RowArenas = undefined;

/// A base snapshot image in memory (BaseSnapshot sink and source).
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
    arena.release(block);
}

var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("runtime-schema contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.RuntimeSchemaContract;
    }
}

fn trace(what: []const u8, err: anyerror) anyerror {
    std.debug.print("{s}: {s}\n", .{ what, @errorName(err) });
    return err;
}

fn bind(db: *Db, which: usize, schema: []u8, schema_budget: Db.SchemaBudget) !void {
    const budgets: [config.tables]Db.TableBudget = @splat(.{ .rows = rows, .versions = versions, .typed_rows = true });
    const refs = try Db.queryReferenceCount(work_rows);
    const bytes = try Db.backingBytesFor(budgets, refs);
    if (bytes > storage[which].len) {
        std.debug.print("storage needs {d} bytes\n", .{bytes});
        return error.RuntimeSchemaContract;
    }
    db.bindMemoryFor(storage[which][0..bytes], budgets, refs) catch |err| return trace("bindMemoryFor", err);
    db.bindWorkspaceMemory(&workspace[which], 64) catch |err| return trace("bindWorkspaceMemory", err);
    db.bindSchemaMemory(schema, schema_budget) catch |err| return trace("bindSchemaMemory", err);
    row_arena[which] = sql.WordArena.init(&row_words[which]);
    row_arenas[which] = .{ .context = &row_arena[which], .acquire = acquireRows, .release = releaseRows };
    db.bindRowArenas(&row_arenas[which]);
}

var record: [1 << 20]u8 = undefined;
var log: [8 << 20]u8 = undefined;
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

fn fails(db: *Db, source: []const u8, wanted: anyerror) !void {
    if (db.execute(source, &result)) |_| {
        std.debug.print("{s}: accepted, expected {s}\n", .{ source[0..@min(source.len, 160)], @errorName(wanted) });
        return error.RuntimeSchemaContract;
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
    return probe.rows[0].cells[0].integer;
}

/// CREATE TABLE name (id INT PRIMARY KEY, c1 INT, ..., c<n-1> INT).
fn wideTable(name: []const u8, width: usize) ![]const u8 {
    var at: usize = 0;
    at += (try std.fmt.bufPrint(text[at..], "CREATE TABLE {s} (id INT PRIMARY KEY", .{name})).len;
    for (1..width) |column| at += (try std.fmt.bufPrint(text[at..], ", c{d} INT", .{column})).len;
    at += (try std.fmt.bufPrint(text[at..], ")", .{})).len;
    return text[0..at];
}

fn committed(table: anytype) bool {
    return table.live and !table.pending_create and !table.pending_drop and table.dead_csn == 0;
}

/// Every committed table agrees, definition and rows.
/// The stored text of a view of the primary database.
fn viewText(name: []const u8) []const u8 {
    for (primary.tables[0..]) |*table| if (committed(table) and std.mem.eql(u8, table.name.slice(), name)) return table.query.slice();
    return "";
}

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
        try check(left.column_count == right.column_count and left.columns.len == left.column_count and right.columns.len == right.column_count);
        for (left.columns, right.columns) |*x, *y| {
            try check(std.mem.eql(u8, x.name.slice(), y.name.slice()) and x.data_type == y.data_type and x.not_null == y.not_null and x.primary_key == y.primary_key);
        }
        try check(left.constraint_count == right.constraint_count and left.index_count == right.index_count);
        try check(left.relkind == right.relkind and std.mem.eql(u8, left.query.slice(), right.query.slice()));
        if (left.relkind == 'v') continue;
        var buffer: [128]u8 = undefined;
        const query = try std.fmt.bufPrint(&buffer, "SELECT COUNT(*), COALESCE(SUM(id), 0) FROM {s}", .{left.name.slice()});
        a.execute(query, &probe) catch |err| {
            std.debug.print("{s}: {s}\n", .{ query, @errorName(err) });
            return err;
        };
        const n = probe.rows[0].cells[0].integer;
        const sum = probe.rows[0].cells[1].integer;
        b.execute(query, &probe) catch |err| {
            std.debug.print("{s} (copy): {s}\n", .{ query, @errorName(err) });
            return err;
        };
        try check(n == probe.rows[0].cells[0].integer and sum == probe.rows[0].cells[1].integer);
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

fn body() !void {
    initDatabases();
    try check(@sizeOf(Db) < @sizeOf(StaticDb) / 4);
    try bind(&primary, 0, &schema_memory[0], budget);
    try result.bindMemory(&result_memory[0], 64);
    try probe.bindMemory(&result_memory[1], 64);
    const empty = primary.schemaUsage();
    try check(empty.used_words == 0 and empty.blocks == 0);

    // ---- many narrow tables and a few 1600-column ones ------------------
    var name: [32]u8 = undefined;
    for (0..narrow_count) |index| {
        const table_name = try std.fmt.bufPrint(&name, "n{d}", .{index});
        var buffer: [128]u8 = undefined;
        try run(try std.fmt.bufPrint(&buffer, "CREATE TABLE {s} (id INT PRIMARY KEY, v INT)", .{table_name}));
        try run(try std.fmt.bufPrint(&buffer, "INSERT INTO {s} VALUES ({d}, {d})", .{ table_name, index, index * 2 }));
    }
    const narrow_usage = primary.schemaUsage();
    const narrow_words = primary.definitionWords(0);
    try check(narrow_usage.blocks == narrow_count);
    try run(try wideTable("w1", max_columns));
    try run("INSERT INTO w1 (id, c1, c1599) VALUES (1, 10, 1599), (2, 20, NULL)");
    try run(try wideTable("w2", max_columns));
    try run("INSERT INTO w2 (id, c800) VALUES (7, 8)");
    const wide_usage = primary.schemaUsage();
    const wide_words = (wide_usage.used_words - narrow_usage.used_words) / 2;
    try check(try scalar(&primary, "SELECT COUNT(*) FROM w1 WHERE c1599 = 1599") == 1);
    try check(try scalar(&primary, "SELECT SUM(c800) FROM w2") == 8);
    try check(try scalar(&primary, "SELECT COUNT(*) FROM n3") == 1);
    // A definition block grows with the columns of the table only.
    const per_column = (wide_words - narrow_words) * 8 / (max_columns - 2);
    report("schema: image {d} bytes for 4096 tables (static definitions at 64 tables {d}); narrow table {d} bytes, 1600-column table {d} bytes, {d} bytes per column; catalog relations {d} bytes",
        .{ @sizeOf(Db), @sizeOf(StaticDb), narrow_words * 8, wide_words * 8, per_column, wide_usage.catalog_bytes });
    try check(narrow_words * 8 < 8192 and wide_words < Db.schemaArenaWords(.{ .tables = 1, .columns = max_columns }) catch unreachable);
    // A view's stored text lives in its definition block too.
    try run("CREATE VIEW nview AS SELECT id, v FROM n1 WHERE v >= 0");
    try check(std.mem.endsWith(u8, viewText("nview"), "WHERE v >= 0"));

    // ---- repeated DDL cycles return every block ----------------------------
    try run("CREATE TABLE cycle (id INT PRIMARY KEY, a INT)");
    try run("DROP TABLE cycle");
    try run("SELECT 1");
    const settled = primary.schemaUsage();
    for (0..40) |round| {
        try run("CREATE TABLE cycle (id INT PRIMARY KEY, a INT)");
        try run("INSERT INTO cycle VALUES (1, 1)");
        try run("ALTER TABLE cycle ADD COLUMN b INT");
        try run("ALTER TABLE cycle ADD COLUMN c TEXT");
        try run("UPDATE cycle SET b = 2, c = 'x'");
        try run("ALTER TABLE cycle DROP COLUMN a");
        try run("ALTER TABLE cycle ALTER COLUMN b TYPE BIGINT");
        try check(try scalar(&primary, "SELECT b FROM cycle") == 2);
        try run(try wideTable("wcycle", if (round % 2 == 0) 1200 else 300));
        try run("ALTER TABLE wcycle ADD COLUMN extra INT");
        try run("ALTER TABLE wcycle DROP COLUMN c1");
        try run("DROP TABLE wcycle");
        try run("DROP TABLE cycle");
        try run("SELECT 1");
        const now = primary.schemaUsage();
        if (now.used_words != settled.used_words or now.blocks != settled.blocks or now.free_pieces > settled.free_pieces)
            report("round {d}: used {d} (settled {d}), blocks {d} ({d}), pieces {d} ({d})", .{ round, now.used_words, settled.used_words, now.blocks, settled.blocks, now.free_pieces, settled.free_pieces });
        try check(now.used_words == settled.used_words and now.blocks == settled.blocks and now.free_pieces <= settled.free_pieces);
    }
    try check(primary.schemaUsage().peak_words < primary.schemaUsage().arena_words);

    // ---- out of schema memory: a clear capacity error, nothing changed ------
    try bind(&tiny, 3, &tiny_schema, .{ .tables = 4, .columns = 64 });
    try tiny.execute("CREATE TABLE small (id INT PRIMARY KEY, v INT)", &result);
    try tiny.execute("INSERT INTO small VALUES (1, 2)", &result);
    try fails(&tiny, try wideTable("toowide", 400), error.CatalogCapacity);
    try fails(&tiny, try wideTable("toowide", 400), error.CatalogCapacity);
    try check(try scalar(&tiny, "SELECT v FROM small") == 2);
    try tiny.execute("CREATE TABLE second (id INT PRIMARY KEY)", &result);
    try tiny.execute("INSERT INTO second VALUES (5)", &result);
    try check(try scalar(&tiny, "SELECT SUM(id) FROM second") == 5);

    // ---- replay into a fresh database and a checked copy -------------------
    try bind(&fresh, 1, &schema_memory[1], budget);
    try replayInto(&fresh);
    try sameDatabase(&primary, &fresh);
    try check(fresh.schemaUsage().blocks == primary.schemaUsage().blocks);
    try bind(&copy, 2, &schema_memory[2], budget);
    try copy.copyFromInto(&primary);
    try sameDatabase(&primary, &copy);
    try check(copy.schemaUsage().blocks == primary.schemaUsage().blocks);
    try check(try scalar(&copy, "SELECT COUNT(*) FROM w1 WHERE c1599 IS NULL") == 1);

    // ---- checkpoint: a base snapshot image restores the same database -------
    // Base images hold tables only (views stay in the change log).
    try run("DROP VIEW nview");
    try Db.BaseSnapshot.write(&primary, &image, &image_scratch);
    try bind(&restored, 4, &schema_memory[3], budget);
    replay.bindColumns(&replay_columns);
    Db.BaseSnapshot.restore(&restored, &image, primary.csn, &image_scratch, &replay) catch |err| return trace("restore", err);
    try sameDatabase(&primary, &restored);
    try check(restored.schemaUsage().blocks == primary.schemaUsage().blocks);
    report("checkpoint image {d} bytes", .{image.used});

    // ---- key lists keep their own limit (key_columns 32) -------------------
    try fails(&primary, "ALTER TABLE w1 ADD CONSTRAINT w1_wide UNIQUE (c1,c2,c3,c4,c5,c6,c7,c8,c9,c10,c11,c12,c13,c14,c15,c16,c17,c18,c19,c20,c21,c22,c23,c24,c25,c26,c27,c28,c29,c30,c31,c32,c33)", error.ColumnCapacity);
    try run("ALTER TABLE w1 ADD CONSTRAINT w1_keys UNIQUE (c1,c2,c3,c4,c5,c6,c7,c8,c9,c10,c11,c12,c13,c14,c15,c16,c17,c18,c19,c20,c21,c22,c23,c24,c25,c26,c27,c28,c29,c30,c31,c32)");
    try check(try scalar(&primary, "SELECT COUNT(*) FROM w1 WHERE c1 = 10") == 1);

    report("{{\"suite\":\"runtime-schema\",\"passed\":true,\"assertions\":{d},\"image_bytes\":{d},\"static_image_bytes\":{d},\"narrow_table_bytes\":{d},\"wide_table_bytes\":{d},\"column_bytes\":{d}}}",
        .{ assertions, @sizeOf(Db), @sizeOf(StaticDb), narrow_words * 8, wide_words * 8, per_column });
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
