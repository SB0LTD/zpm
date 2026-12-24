//! Schema admission, exact SQL values, and recovery for mixed version banks.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{
    .external_storage = true,
    .split_external_versions = true,
    .integral_external_versions = true,
    .compact_integral_scans = true,
    .tables = 3,
    .columns = 8,
    .text_bytes = 64,
    .rows_per_table = 4,
    .work_rows = 128,
    .result_rows = 16,
    .tx_writes = 32,
    .integer_bits = 32,
});

const mixed: [3]DB.TableBudget = .{
    .{ .rows = 8, .versions = 16, .integral_row_words = 6 },
    .{ .rows = 8, .versions = 16 },
    .{ .rows = 4, .versions = 8, .integral_row_words = 1 },
};
const dense: [3]DB.TableBudget = .{
    .{ .rows = 8, .versions = 16 },
    .{ .rows = 8, .versions = 16 },
    .{ .rows = 4, .versions = 8 },
};
const refs = 4096;
var memory: [7][131072]u8 align(64) = undefined;
var db: DB = .{};
var recovered: DB = .{};
var copied: DB = .{};
var dense_copy: DB = .{};
var remap_source: DB = .{};
var remap_target: DB = .{};
var remap_small: DB = .{};
var remap_alias: DB = .{};
var result: DB.Result = .{};
var replay: DB.ReplayScratch = .{};
var record: [8192]u8 = undefined;
var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("integral versions assertion {d}\n", .{assertions});
        return error.IntegralVersionsFailed;
    }
}

fn bind(database: *DB, index: usize, budgets: [3]DB.TableBudget) !void {
    @memset(&memory[index], 0xa5);
    const bytes = try DB.backingBytesFor(budgets, refs);
    try database.bindMemoryFor(memory[index][0..bytes], budgets, refs);
}

fn rejectBadBanks() !void {
    var descriptors: [3]DB.StorageBacking = undefined;
    for (&descriptors, &db.tables) |*bank, *table| bank.* = .{
        .rows = table.rows,
        .versions = table.versions,
        .version_rows = table.version_rows,
        .integral_rows = table.integral_rows,
        .integral_row_words = table.integral_row_words,
        .row_index = table.row_index,
        .key_index = table.key_index,
        .scan_values = table.scan_values,
        .scan_nonnull = table.scan_nonnull,
        .scan_live = table.scan_live,
    };
    var bad = descriptors;
    bad[0].integral_rows = bad[0].integral_rows[0..95];
    if (copied.bindStorage(bad, db.workspace.query.refs)) |_| return error.ShortBankAccepted else |err| try check(err == error.InvalidParameterValue);
    bad = descriptors;
    bad[2].integral_rows = bad[0].integral_rows[0..8];
    if (copied.bindStorage(bad, db.workspace.query.refs)) |_| return error.AliasedBankAccepted else |err| try check(err == error.InvalidParameterValue);
    try check(copied.tables[0].versions.len == 0 and copied.tables[0].integral_rows.len == 0);
}

fn execute(database: *DB, source: []const u8) !void {
    database.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn change(source: []const u8) !void {
    try changeOn(&db, &recovered, source);
}

fn changeOn(origin: *DB, target: *DB, source: []const u8) !void {
    var used: usize = 0;
    origin.executeChanges(source, &result, &record, &used, null, null) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try check(used > 0);
    target.applyChangeRecord(record[0..used], &replay) catch |err| {
        std.debug.print("replay {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn reject(source: []const u8, expected: sql.Error) !void {
    const csn = db.csn;
    const count = db.tableCount();
    if (db.execute(source, &result)) |_| {
        std.debug.print("unexpected success: {s}\n", .{source});
        return error.UnexpectedSuccess;
    } else |err| {
        if (err != expected) std.debug.print("{s}: expected {s}, got {s}\n", .{ source, @errorName(expected), @errorName(err) });
        try check(err == expected);
    }
    try check(db.csn == csn and db.tableCount() == count);
}

fn replayReject(source: []const u8) !void {
    try dense_copy.copyFromInto(&db);
    var used: usize = 0;
    try dense_copy.executeChanges(source, &result, &record, &used, null, null);
    try check(used > 0);
    const csn = recovered.csn;
    const count = recovered.tableCount();
    if (recovered.applyChangeRecord(record[0..used], &replay)) |_| {
        return error.UnexpectedReplaySuccess;
    } else |err| try check(err == error.ChangeRecordConflict);
    try check(recovered.csn == csn and recovered.tableCount() == count);
}

fn rows(database: *DB) !void {
    try execute(database, "SELECT id,grp,store,qty,discount,amount FROM facts WHERE id=-2");
    try check(result.row_count == 1);
    const data = result.row(0);
    try check(data[0].integer == -2 and data[1].integer == -2147483648 and data[2].integer == 4294967295);
    try check(data[3].integer == -3 and data[4] == .null_value and data[5].integer == -9223372036854775807);
    try execute(database, "SELECT id FROM facts WHERE day < DATE '1970-01-01' ORDER BY day");
    try check(result.row_count == 1 and result.row(0)[0].integer == -2);
    try execute(database, "SELECT id FROM facts WHERE day = DATE 'infinity'");
    try check(result.row_count == 1 and result.row(0)[0].integer == 1);
    try execute(database, "SELECT a.id,b.id,a.qty,b.qty FROM facts a JOIN facts b ON a.item=b.item WHERE a.id<>b.id ORDER BY a.id");
    try check(result.row_count == 2);
    try check(result.row(0)[0].integer == -2 and result.row(0)[1].integer == 1 and
        result.row(0)[2].integer == -3 and result.row(0)[3].integer == 5);
    try check(result.row(1)[0].integer == 1 and result.row(1)[1].integer == -2);
    try execute(database, "SELECT id FROM facts ORDER BY qty+1 DESC,id LIMIT 2");
    try check(result.row_count == 2 and result.row(0)[0].integer == 1 and result.row(1)[0].integer == -2);
    try execute(database, "SELECT label FROM labels WHERE id=1");
    try check(result.row_count == 1 and std.mem.eql(u8, result.row(0)[0].text.slice(), "dense"));
}

fn packedNativePaths() !void {
    db.dialect = .tds;
    defer db.dialect = .postgres;
    try change("UPDATE facts SET discount=4 OUTPUT deleted.discount AS old_value, " ++
        "inserted.discount AS new_value, deleted.id AS old_id, inserted.id AS new_id WHERE id=-2");
    try check(result.row_count == 1 and result.column_count == 4);
    const projected = result.row(0);
    try check(projected[0] == .null_value and projected[1].integer == 4);
    try check(projected[2].integer == -2 and projected[3].integer == -2);

    db.dialect = .postgres;
    try change("UPDATE facts SET discount=NULL WHERE id=-2 RETURNING id,discount");
    try check(result.row_count == 1 and result.column_count == 2);
    try check(result.row(0)[0].integer == -2 and result.row(0)[1] == .null_value);
    try execute(&db, "ANALYZE facts");
    try check(db.tables[0].summary.rows == 2 and db.tables[0].summary.columns[5].total == 2);
    try check(db.tables[0].summary.columns[6].nonnull == 1);
}

fn placementFences() !void {
    const writer = try db.begin();
    try db.statement(writer, "CREATE TABLE disposable (id INT)", &result, .{});
    try reject("DROP TABLE labels", error.SerializationFailure);
    try reject("CREATE TABLE competing (id INT)", error.SerializationFailure);
    const created = try db.prepareCommit(writer, &record);
    const target_reader = try recovered.begin();
    if (recovered.applyChangeRecord(created, &replay)) |_| return error.ReplayWhileActiveAccepted else |err| try check(err == error.InvalidParameterValue);
    recovered.abort(target_reader);
    try recovered.applyChangeRecord(created, &replay);
    db.publishCommit(writer);
    try check(db.tables[2].live and recovered.tables[2].live);

    const dropping = try db.begin();
    try db.statement(dropping, "DROP TABLE disposable", &result, .{});
    if (db.statement(dropping, "CREATE TABLE competing (id INT)", &result, .{})) |_| return error.PendingDropReused else |err| try check(err == error.SerializationFailure);
    db.abort(dropping);

    // Pin the catalog snapshot through an unrelated read, leaving DROP's
    // target unlocked. The live bank cannot be reused until the reader ends.
    const reader = try db.begin();
    try db.statement(reader, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", &result, .{});
    try db.statement(reader, "SELECT id FROM labels", &result, .{});
    try change("DROP TABLE disposable");
    try check(db.tables[2].live and db.tables[2].dead_csn != 0 and !recovered.tables[2].live);
    try reject("CREATE TABLE competing (id INT)", error.SerializationFailure);
    db.abort(reader);
}

fn remapSnapshot() !void {
    const narrow: DB.TableBudget = .{ .rows = 2, .versions = 4, .integral_row_words = 1 };
    const wide: DB.TableBudget = .{ .rows = 8, .versions = 16, .integral_row_words = 6 };
    const text: DB.TableBudget = .{ .rows = 8, .versions = 16 };
    const origin = [3]DB.TableBudget{ narrow, wide, text };
    const reordered = [3]DB.TableBudget{ wide, narrow, text };
    try bind(&remap_source, 4, origin);
    try bind(&remap_target, 5, reordered);
    try bind(&remap_small, 6, .{ wide, .{ .rows = 1, .versions = 2, .integral_row_words = 1 }, text });
    try execute(&remap_source, "CREATE TABLE small (id INT PRIMARY KEY)");
    try execute(&remap_source, "CREATE TABLE large (id BIGINT PRIMARY KEY, amount BIGINT)");
    try execute(&remap_source, "CREATE TABLE labels (id INT PRIMARY KEY, label TEXT)");
    try execute(&remap_source, "INSERT INTO small VALUES (-1),(7)");
    try execute(&remap_source, "INSERT INTO large VALUES (-3,9223372036854775807)");
    try execute(&remap_source, "INSERT INTO labels VALUES (5,'copied')");

    const wide_bank = remap_target.tables[0].integral_rows.ptr;
    const narrow_bank = remap_target.tables[1].integral_rows.ptr;
    const dense_bank = remap_target.tables[2].version_rows.ptr;
    try remap_target.copyFromInto(&remap_source);
    // First choices place small in wide and large in dense. Placing labels
    // then frees dense by rematching large to wide and small to narrow.
    try check(remap_target.tables[0].integral_rows.ptr == narrow_bank and
        remap_target.tables[1].integral_rows.ptr == wide_bank and
        remap_target.tables[2].version_rows.ptr == dense_bank);
    for (&remap_target.tables, &remap_source.tables) |*target, *source| try check(target.oid == source.oid);
    try execute(&remap_target, "SELECT SUM(id) FROM small");
    try check(result.row(0)[0].integer == 6);
    try execute(&remap_target, "SELECT label FROM labels WHERE id=5");
    try check(std.mem.eql(u8, result.row(0)[0].text.slice(), "copied"));

    var used: usize = 0;
    try remap_source.executeChanges("UPDATE large SET amount=-11 WHERE id=-3", &result, &record, &used, null, null);
    try remap_target.applyChangeRecord(record[0..used], &replay);
    try execute(&remap_target, "SELECT amount FROM large WHERE id=-3");
    try check(result.row_count == 1 and result.row(0)[0].integer == -11);

    try execute(&remap_small, "CREATE TABLE existing (label TEXT)");
    try execute(&remap_small, "INSERT INTO existing VALUES ('saved')");
    const old_csn = remap_small.csn;
    const old_first = remap_small.tables[0].integral_rows.ptr;
    if (remap_small.copyFromInto(&remap_source)) |_| return error.UnfitCopyAccepted else |err| try check(err == error.WorkspaceCapacity);
    try check(remap_small.csn == old_csn and remap_small.tables[0].integral_rows.ptr == old_first);
    try execute(&remap_small, "SELECT label FROM existing");
    try check(result.row_count == 1 and std.mem.eql(u8, result.row(0)[0].text.slice(), "saved"));

    const bytes = try DB.backingBytesFor(origin, refs);
    try remap_alias.bindMemoryFor(memory[4][0..bytes], origin, refs);
    if (remap_alias.copyFromInto(&remap_source)) |_| return error.AliasedCopyAccepted else |err| try check(err == error.InvalidParameterValue);
    try check(remap_alias.csn == 0 and remap_alias.tableCount() == 0);
}

fn fixedCharacterVersions() !void {
    try reject("CREATE TABLE unbounded_label (n VARCHAR)", error.TableCapacity);
    try change("CREATE TABLE labels_bounded (id INT PRIMARY KEY, label VARCHAR(5), mark CHAR(3))");
    try check(db.tables[0].live and db.tables[0].version_rows.len == 0);
    try check(DB.integralRowWords(db.tables[0].columns[0..3]) == 5);
    try change("INSERT INTO labels_bounded VALUES (1,'',''),(2,'\xf0\x9f\x8e\xb5Q','\xc3\xb6'),(3,NULL,NULL)");
    try reject("INSERT INTO labels_bounded VALUES (4,'123456','abc')", error.StringDataRightTruncation);
    try change("UPDATE labels_bounded SET label='12345  ' WHERE id=1");
    // Native internal-char casts retain a raw byte and its bpchar padding.
    // They remain valid through typed packing, dense copies and logical WAL.
    try change("INSERT INTO labels_bounded VALUES (4,'raw',(-1)::\"char\"::CHAR(3)),(5,'zero',0::\"char\"::CHAR(3))");
    try copied.copyFromInto(&db);
    try dense_copy.copyFromInto(&db);
    try copied.copyFromInto(&dense_copy);
    for ([_]*DB{ &db, &recovered, &copied, &dense_copy }) |database| {
        try execute(database, "SELECT label,mark FROM labels_bounded ORDER BY id");
        try check(result.row_count == 5);
        const first = result.row(0);
        const second = result.row(1);
        const nulls = result.row(2);
        try check(std.mem.eql(u8, first[0].text.slice(), "12345") and std.mem.eql(u8, first[1].bpchar.slice(), "   "));
        try check(std.mem.eql(u8, second[0].text.slice(), "\xf0\x9f\x8e\xb5Q") and std.mem.eql(u8, second[1].bpchar.slice(), "\xc3\xb6  "));
        try check(nulls[0] == .null_value and nulls[1] == .null_value);
        try check(std.mem.eql(u8, result.row(3)[1].bpchar.slice(), "\xff  "));
        try check(std.mem.eql(u8, result.row(4)[1].bpchar.slice(), "\x00   "));
        try execute(database, "SELECT id FROM labels_bounded WHERE mark = '\xc3\xb6'::char(1)");
        try check(result.row_count == 1 and result.row(0)[0].integer == 2);
    }
    try change("DROP TABLE labels_bounded");
}

/// Mixed slots store every column kind: fixed payloads by their native
/// bytes and Text-backed kinds in the wide form, through writes, replay,
/// snapshot copies and value collection.
fn mixedEveryKind() !void {
    const Fixtures = struct {
        var stores: [3]DB = @splat(.{});
        var backing: [3][262144]u8 align(64) = undefined;
        var heaps: [3][16384]u8 align(64) = undefined;
        var scratch: [3][8192]u8 = undefined;
        var values: [8192]u8 = undefined;
    };
    var budgets = dense;
    budgets[0].integral_row_words = 96;
    budgets[0].mixed_version_rows = true;
    for (&Fixtures.stores, &Fixtures.backing, &Fixtures.heaps, &Fixtures.scratch) |*store, *backing, *heap, *scratch| {
        const size = try DB.backingBytesFor(budgets, refs);
        try store.bindMemoryFor(backing[0..size], budgets, refs);
        try store.bindValueMemory(heap, scratch, 8192);
    }
    const primary = &Fixtures.stores[0];
    const replica = &Fixtures.stores[1];
    const snapshot = &Fixtures.stores[2];
    result.bindValueMemory(&Fixtures.values);

    try changeOn(primary, replica, "CREATE TABLE kinds (id INT PRIMARY KEY, n NUMERIC, u UUID, span INTERVAL, list INT[], doc JSON, host INET, at POINT)");
    try check(primary.tables[0].mixed_version_rows and primary.tables[0].version_rows.len == 0);
    const columns = primary.tables[0].columns[0..8];
    try check(DB.packedRowWords(columns, false) == null and DB.packedRowWords(columns, true).? <= budgets[0].integral_row_words);
    const long_doc = "'[" ++ ("1234567," ** 15) ++ "7]'";
    try changeOn(primary, replica, "INSERT INTO kinds VALUES " ++
        "(1,-12345.678,'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11',INTERVAL '1 day 02:03:04',ARRAY[1,2,3],'{\"k\":[1,2]}','10.1.2.3/24',POINT(1.5,-2)), " ++
        "(2,NULL,NULL,NULL,ARRAY[5,NULL,7],('' || " ++ long_doc ++ ")::json,NULL,NULL), (3,0,NULL,INTERVAL '-3 months',ARRAY[]::INT[],'null','::1',NULL)");
    try changeOn(primary, replica, "UPDATE kinds SET n=n*2, span=span+INTERVAL '1 hour' WHERE id=1");
    try snapshot.copyFromInto(primary);
    primary.collectValues();
    replica.collectValues();
    snapshot.collectValues();

    const expected = [_][]const u8{
        "1|-24691.356|a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11|1 day 03:03:04|{1,2,3}|{\"k\":[1,2]}|10.1.2.3/24|(1.5,-2)",
        "2||||{5,NULL,7}|||",
        "3|0||-3 mons|{}|null|::1/128|",
    };
    for ([_]*DB{ primary, replica, snapshot }) |store| {
        try execute(store, "SELECT id::text||'|'||coalesce(n::text,'')||'|'||coalesce(u::text,'')||'|'||coalesce(span::text,'')||'|'||" ++
            "coalesce(list::text,'')||'|'||CASE WHEN id=2 THEN '' ELSE coalesce(doc::text,'') END||'|'||coalesce(host::text,'')||'|'||coalesce(at::text,'') FROM kinds ORDER BY id");
        try check(result.row_count == 3);
        for (expected, 0..) |want, row| {
            const got = result.row(row)[0].text.slice();
            if (!std.mem.eql(u8, got, want)) {
                std.debug.print("row {d}: got {s}, want {s}\n", .{ row, got, want });
                return error.MixedKindMismatch;
            }
        }
        try execute(store, "SELECT length(doc::text), doc::text FROM kinds WHERE id=2");
        try check(result.row(0)[0].integer == 123 and std.mem.endsWith(u8, result.row(0)[1].text.slice(), ",7]"));
        try execute(store, "SELECT id FROM kinds WHERE u='a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AND n<0 AND host<<=inet '10.1.2.0/24'");
        try check(result.row_count == 1 and result.row(0)[0].integer == 1);
    }
}

/// A fixed pool of equal blocks standing in for an embedder's page arenas.
const TestArenas = struct {
    blocks: [6][2048]u64 = undefined,
    used: [6]bool = @splat(false),
    charged: usize = 0,
    limit: usize = 2048,
    acquired: usize = 0,
    released: usize = 0,

    fn acquire(context: *anyopaque, words: usize) ?[]u64 {
        const self: *TestArenas = @ptrCast(@alignCast(context));
        if (words > self.limit or words > 2048) return null;
        for (&self.blocks, &self.used) |*block, *used| if (!used.*) {
            used.* = true;
            self.charged += words;
            self.acquired += 1;
            @memset(block[0..words], 0x5a5a5a5a5a5a5a5a);
            return block[0..words];
        };
        return null;
    }

    fn release(context: *anyopaque, words: []u64) void {
        const self: *TestArenas = @ptrCast(@alignCast(context));
        for (&self.blocks, &self.used) |*block, *used| if (used.* and @intFromPtr(block) == @intFromPtr(words.ptr)) {
            used.* = false;
            self.charged -= words.len;
            self.released += 1;
            return;
        };
        @panic("released memory the pool never gave");
    }
};

/// Schema-sized typed slots: CREATE charges versions x packed words of the
/// definition, ALTER moves the rows to the new layout (live copy and replay
/// in place), DROP and aborted DDL return the memory, snapshot copies take
/// their own, and a refused charge leaves no table (53200).
fn typedSlots() !void {
    const Fixtures = struct {
        var stores: [3]DB = @splat(.{});
        var backing: [3][131072]u8 align(64) = undefined;
        var heaps: [3][16384]u8 align(64) = undefined;
        var scratch: [3][8192]u8 = undefined;
        var values: [8192]u8 = undefined;
        var pools: [3]TestArenas = @splat(.{});
        var arenas: [3]DB.RowArenas = undefined;
    };
    var budgets = dense;
    for (&budgets) |*budget| budget.typed_rows = true;
    var invalid = budgets;
    invalid[1].integral_row_words = 4;
    if (DB.backingBytesFor(invalid, refs)) |_| return error.TypedFixedBankAccepted else |err| try check(err == error.InvalidParameterValue);
    // Typed slots lay out no dense rows.
    // Typed slots lay out no dense rows and no per-column scan arrays.
    const lanes = (8 + 8 + 4) * 8 * @sizeOf(i64);
    try check(try DB.backingBytesFor(budgets, refs) + (16 + 16 + 8) * @sizeOf(DB.StorageVersionRow) + lanes <= try DB.backingBytesFor(dense, refs));
    for (&Fixtures.stores, &Fixtures.backing, &Fixtures.heaps, &Fixtures.scratch, &Fixtures.pools, &Fixtures.arenas) |*store, *backing, *heap, *scratch, *pool, *arenas| {
        const size = try DB.backingBytesFor(budgets, refs);
        try store.bindMemoryFor(backing[0..size], budgets, refs);
        try store.bindValueMemory(heap, scratch, 8192);
        arenas.* = .{ .context = pool, .acquire = TestArenas.acquire, .release = TestArenas.release };
        store.bindRowArenas(arenas);
    }
    const primary = &Fixtures.stores[0];
    const replica = &Fixtures.stores[1];
    const snapshot = &Fixtures.stores[2];
    const pool = &Fixtures.pools[0];
    result.bindValueMemory(&Fixtures.values);

    try changeOn(primary, replica, "CREATE TABLE orders (id INT PRIMARY KEY, total NUMERIC, note TEXT, placed DATE)");
    // Describe accepts the literals execution accepts (a bound parameter
    // longer than text_bytes is one: the wire layer renders it in place).
    try primary.describe("INSERT INTO orders (id, note) VALUES (9, '" ++ ("x" ** 100) ++ "')", &result);
    const orders = primary.tables[0].columns[0..4];
    const words = DB.packedRowWords(orders, true).?;
    try check(primary.tables[0].version_rows.len == 0 and primary.tables[0].integral_row_words == words);
    // The compact scan holds one lane per column of the definition.
    try check(primary.tables[0].scan_columns == 4 and primary.tables[0].scan_values.len == primary.tables[0].rows.len * 4);
    const charge = try DB.typedRowWords(&primary.tables[0], orders);
    try check(charge > words * 16 and charge < words * 16 + 8 * 4 * 2);
    try check(pool.charged == charge and Fixtures.pools[1].charged == charge);
    try changeOn(primary, replica, "INSERT INTO orders VALUES (1, 10.50, 'first', DATE '2026-01-02'), (2, NULL, '" ++ ("n" ** 90) ++ "', NULL)");
    try changeOn(primary, replica, "UPDATE orders SET total = total + 1 WHERE id = 1");
    // A jsonb document whose text is longer than a cell holds inline
    // casts to text out of line.
    try execute(primary, "SELECT length(('{\"pad\": \"" ++ ("q" ** 150) ++ "\"}'::jsonb)::text), ('[" ++ ("1, " ** 40) ++ "2]'::jsonb)::text LIKE '[1, 1, %, 2]', length(('[" ++ ("1, " ** 40) ++ "2]'::jsonb)::json::text)");
    try check(result.row(0)[0].integer == 161 and result.row(0)[1].boolean and result.row(0)[2].integer == 123);

    // ALTER: the live copy takes a second slot of the new width, the old
    // one is returned at reclamation; replay relayouts in place.
    try changeOn(primary, replica, "ALTER TABLE orders ADD COLUMN status VARCHAR(8) DEFAULT 'open', ADD COLUMN items INT[]");
    try changeOn(primary, replica, "ALTER TABLE orders ALTER COLUMN placed TYPE TIMESTAMP");
    try changeOn(primary, replica, "UPDATE orders SET items = ARRAY[3,4] WHERE id = 2");
    primary.collectValues();
    replica.collectValues();
    try snapshot.copyFromInto(primary);
    snapshot.collectValues();
    for ([_]*DB{ primary, replica, snapshot }) |store| {
        try execute(store, "SELECT count(*), sum(id) FROM orders WHERE id > 0 AND id < 10");
        try check(result.row(0)[0].integer == 2 and result.row(0)[1].integer == 3);
        try execute(store, "SELECT id::text||'|'||coalesce(total::text,'')||'|'||length(note)::text||'|'||coalesce(placed::text,'')||'|'||status||'|'||coalesce(items::text,'') FROM orders ORDER BY id");
        try check(result.row_count == 2);
        try check(std.mem.eql(u8, result.row(0)[0].text.slice(), "1|11.50|5|2026-01-02 00:00:00|open|"));
        try check(std.mem.eql(u8, result.row(1)[0].text.slice(), "2||90||open|{3,4}"));
    }
    var live_slots: usize = 0;
    for (&Fixtures.pools[1].used) |used| live_slots += @intFromBool(used);
    try check(live_slots == 1);

    // A charge the embedder refuses fails CREATE with no table left.
    pool.limit = 4;
    if (primary.execute("CREATE TABLE wide (a TEXT, b TEXT, c TEXT)", &result)) |_| return error.UnchargedTableAccepted else |err| try check(err == error.VersionCapacity);
    pool.limit = 2048;
    try execute(primary, "SELECT count(*) FROM pg_class WHERE relname = 'wide'");
    try check(result.row(0)[0].integer == 0);

    // DROP returns the memory once no snapshot holds the table.
    try changeOn(primary, replica, "DROP TABLE orders");
    try changeOn(primary, replica, "CREATE TABLE tiny (id SMALLINT)");
    const tiny = for (&replica.tables) |*table| {
        if (table.live) break table;
    } else return error.TinyTableMissing;
    try check(Fixtures.pools[1].charged == try DB.typedRowWords(tiny, tiny.columns[0..1]));
    try check(pool.acquired - pool.released <= 2);

    // Functions whose result is longer than a cell holds inline keep it
    // out of line in the statement value region.
    const long_a = "(SELECT repeat('q', 150) AS a, decode(repeat('ab', 100), 'hex') AS x) t";
    const long_cases = [_]struct { sql: []const u8, len: i64 }{
        .{ .sql = "SELECT length(concat(a, 'b')) FROM " ++ long_a, .len = 151 },
        .{ .sql = "SELECT length(concat_ws(',', a, a)) FROM " ++ long_a, .len = 301 },
        .{ .sql = "SELECT length(encode(x, 'hex')) FROM " ++ long_a, .len = 200 },
        .{ .sql = "SELECT length(replace(encode(x, 'base64'), chr(10), '')) FROM " ++ long_a, .len = 136 },
        .{ .sql = "SELECT length(encode(x, 'escape')) FROM " ++ long_a, .len = 400 },
        .{ .sql = "SELECT length(to_json(a)::text) FROM " ++ long_a, .len = 152 },
        .{ .sql = "SELECT length(to_jsonb(a)::text) FROM " ++ long_a, .len = 152 },
        .{ .sql = "SELECT length(jsonb_build_object('a', a)::text) FROM " ++ long_a, .len = 159 },
        .{ .sql = "SELECT length(json_build_object('a', a)::text) FROM " ++ long_a, .len = 160 },
        .{ .sql = "SELECT length(jsonb_set('{\"k\": 1}', '{k2}', to_jsonb(a))::text) FROM " ++ long_a, .len = 168 },
        .{ .sql = "SELECT length(json_agg(a)::text) FROM (VALUES (repeat('q', 150)), (repeat('r', 150))) v(a)", .len = 308 },
        .{ .sql = "SELECT length(jsonb_agg(a)::text) FROM (VALUES (repeat('q', 150)), (repeat('r', 150))) v(a)", .len = 308 },
        .{ .sql = "SELECT length(xmlelement(name e, a)::text) FROM " ++ long_a, .len = 157 },
        .{ .sql = "SELECT length(format('%s-%s', a, a)) FROM " ++ long_a, .len = 301 },
        .{ .sql = "SELECT length(regexp_replace(a, 'q', 'rr', 'g')) FROM " ++ long_a, .len = 300 },
        .{ .sql = "SELECT length(translate(a, 'q', 'z')) FROM " ++ long_a, .len = 150 },
        // Arguments that spill themselves while the result is being built.
        .{ .sql = "SELECT length(concat(a || '1', 'mid', a || '2')) FROM " ++ long_a, .len = 305 },
        .{ .sql = "SELECT length(format('%s|%s|%5L', a || '1', a || '2', 'ab')) FROM " ++ long_a, .len = 309 },
        .{ .sql = "SELECT length(json_build_object('k', a || '1', 'j', a || '2')::text) FROM " ++ long_a, .len = 322 },
        .{ .sql = "SELECT length(jsonb_build_array(a || '1', a || '2')::text) FROM " ++ long_a, .len = 310 },
        .{ .sql = "SELECT length(xmlelement(name e, a || '1', a)::text) FROM " ++ long_a, .len = 308 },
        .{ .sql = "SELECT length(regexp_substr(a || 'z', 'q+z')) FROM " ++ long_a, .len = 151 },
        .{ .sql = "SELECT length(json_agg(a)::text) FROM (VALUES (repeat('q', 700)), (repeat('r', 700))) v(a)", .len = 1408 },
        .{ .sql = "SELECT length(jsonb_agg(a)::text) FROM (VALUES (repeat('q', 700)), (repeat('r', 700))) v(a)", .len = 1408 },
        .{ .sql = "SELECT length(json_object_agg(k, a)::text) FROM (VALUES ('x', repeat('q', 700)), ('y', repeat('r', 700))) v(k, a)", .len = 1422 },
        .{ .sql = "SELECT length(to_json(repeat('q', 700))::text)", .len = 702 },
        .{ .sql = "SELECT length(quote_nullable(a)) FROM " ++ long_a, .len = 152 },
        .{ .sql = "SELECT length(encode(decode(encode(x, 'base64'), 'base64'), 'hex')) FROM " ++ long_a, .len = 200 },
        .{ .sql = "SELECT length(jsonb_extract_path_text(jsonb_build_object('k', a), 'k')) FROM " ++ long_a, .len = 150 },
        .{ .sql = "SELECT length(jsonb_extract_path(jsonb_build_object('k', a), 'k')::text) FROM " ++ long_a, .len = 152 },
        // Set-returning functions' long values.
        .{ .sql = "SELECT length(e.value) FROM jsonb_each_text(jsonb_build_object('k', repeat('q', 150))) e", .len = 150 },
        .{ .sql = "SELECT length(e::text) FROM jsonb_array_elements(jsonb_build_array(repeat('q', 150))) e", .len = 152 },
        .{ .sql = "SELECT length(x) FROM string_to_table(repeat('q', 150) || ',b', ',') x LIMIT 1", .len = 150 },
        // A row that fits a cell whose JSON does not.
        .{ .sql = "SELECT length(row_to_json(w)::text) FROM wide_numbers w", .len = 67 },
    };
    try execute(primary, "CREATE TABLE wide_numbers (a BIGINT, b BIGINT, c BIGINT)");
    try execute(primary, "INSERT INTO wide_numbers VALUES (12345678901234567, 22345678901234567, 32345678901234567)");
    for (long_cases) |case| {
        try execute(primary, case.sql);
        if (result.row(0)[0] != .integer or result.row(0)[0].integer != case.len)
            std.debug.print("{s}: {any}\n", .{ case.sql, result.row(0)[0] });
        try check(result.row(0)[0] == .integer and result.row(0)[0].integer == case.len);
    }

    // Arrays and records longer than a cell holds inline live out of line:
    // built by ARRAY[], array functions, array_agg, array input and casts,
    // stored in the value heap, logged element by element and rebuilt by
    // replay, copied by snapshots and kept alive by collections.
    try changeOn(primary, replica, "CREATE TABLE arrs (id INT PRIMARY KEY, a TEXT, tags TEXT[], nums INT[])");
    try changeOn(primary, replica, "INSERT INTO arrs VALUES (1, repeat('a', 300), " ++
        "ARRAY[repeat('x', 100), repeat('y', 100), 'short', NULL, repeat('z', 100), repeat('w', 100)], array_fill(7, ARRAY[40]))");
    try changeOn(primary, replica, "UPDATE arrs SET tags = array_append(tags, repeat('v', 100)), nums = nums || 99 WHERE id = 1");
    try changeOn(primary, replica, "INSERT INTO arrs VALUES (2, 'b', ('{' || repeat('q', 100) || ',\"' || repeat('r', 100) || '\"}')::text[], " ++
        "string_to_array(repeat('12,', 30) || '13', ',')::int[])");
    try changeOn(primary, replica, "INSERT INTO arrs VALUES (3, 'c', '{\"" ++ ("s" ** 120) ++ "\",t}', '{" ++ ("1," ** 40) ++ "2}')");
    try changeOn(primary, replica, "UPDATE arrs SET a = a || 'q' WHERE id = 2");
    primary.collectValues();
    replica.collectValues();
    try snapshot.copyFromInto(primary);
    snapshot.collectValues();
    for ([_]*DB{ primary, replica, snapshot }) |store| {
        try execute(store, "SELECT cardinality(tags), length(tags[1]), tags[3], tags[4] IS NULL, length(tags[7]), cardinality(nums), nums[41] FROM arrs WHERE id = 1");
        // Every query below reads its first row, which starts at cell 0
        // whatever the statement's width (row(0) would keep this one's 7).
        const row = result.cells[0..];
        try check(row[0].integer == 7 and row[1].integer == 100 and std.mem.eql(u8, row[2].text.slice(), "short") and row[3].boolean);
        try check(row[4].integer == 100 and row[5].integer == 41 and row[6].integer == 99);
        try execute(store, "SELECT length(tags::text), length(nums::text), tags[1] = repeat('x', 100) FROM arrs WHERE id = 1");
        try check(row[0].integer == 517 and row[1].integer == 84 and row[2].boolean);
        try execute(store, "SELECT cardinality(tags), length(tags[2]), cardinality(nums), nums[31], a FROM arrs WHERE id = 2");
        try check(row[0].integer == 2 and row[1].integer == 100 and row[2].integer == 31 and row[3].integer == 13 and std.mem.eql(u8, row[4].text.slice(), "bq"));
        try execute(store, "SELECT length(tags[1]), tags[2], cardinality(nums), length(nums::text) FROM arrs WHERE id = 3");
        try check(row[0].integer == 120 and std.mem.eql(u8, row[1].text.slice(), "t") and row[2].integer == 41 and row[3].integer == 83);
        // array_agg over long values and of long arrays' elements.
        try execute(store, "SELECT length(array_agg(a ORDER BY id)::text), length(array_agg(tags[1] ORDER BY id)::text) FROM arrs");
        try check(row[0].integer == 307 and row[1].integer == 324);
        // ARRAY[] whose elements spill while it is written.
        try execute(store, "SELECT length(ARRAY[a, a || 'x', 'c']::text), cardinality(ARRAY[tags, tags]), length((ARRAY[tags, tags])[2][7]) FROM arrs WHERE id = 1");
        try check(row[0].integer == 606 and row[1].integer == 14 and row[2].integer == 100);
        // Array functions over long arrays.
        try execute(store, "SELECT cardinality(array_remove(tags, 'short')), cardinality(array_cat(tags, tags)), cardinality(array_prepend('p', tags)), " ++
            "cardinality(trim_array(tags, 2)), cardinality(array_reverse(tags)), (array_reverse(tags))[1] = repeat('v', 100), " ++
            "cardinality(array_replace(nums, 7, 8)), length(array_to_string(tags[1:2], ',')) FROM arrs WHERE id = 1");
        try check(row[0].integer == 6 and row[1].integer == 14 and row[2].integer == 8 and row[3].integer == 5 and row[4].integer == 7 and row[5].boolean);
        try check(row[6].integer == 41 and row[7].integer == 201);
        try execute(store, "SELECT cardinality(regexp_split_to_array(a || 'b' || a, 'b')), length((regexp_split_to_array(a || 'b' || a, 'b'))[2]), " ++
            "length((regexp_match(a, '(a+)'))[1]) FROM arrs WHERE id = 1");
        try check(row[0].integer == 2 and row[1].integer == 300 and row[2].integer == 300);
        // Records with a field longer than a cell.
        try execute(store, "SELECT row_to_json(t)::text LIKE '{%:1,%:\"' || repeat('a', 300) || '\"}' FROM (SELECT id, a FROM arrs WHERE id = 1) t");
        try check(row[0].boolean);
        try execute(store, "SELECT row_to_json(arrs)::text LIKE '{\"id\":1,\"a\":\"' || repeat('a', 300) || '\",\"tags\":[\"' || repeat('x', 100) || '\",%,null,%,99]}' FROM arrs WHERE id = 1");
        try check(row[0].boolean);
        try execute(store, "SELECT length(ROW(a, tags)::text) FROM arrs WHERE id = 3");
        try check(row[0].integer == 130);
        // Whole-row text and a long bytea inside JSON.
        try execute(store, "SELECT arrs::text LIKE '(1,' || repeat('a', 300) || ',%' , length(to_json(decode(repeat('ab', 200), 'hex'))::text) FROM arrs WHERE id = 1");
        try check(row[0].boolean and row[1].integer == 405);
        // json (text) operators extract strings longer than a cell.
        try execute(store, "SELECT length(('{\"k\": \"' || a || '\"}')::json ->> 'k'), length((('{\"k\": \"' || a || '\"}')::json -> 'k')::text), " ++
            "length(('{\"a\": {\"b\": \"' || a || '\"}}')::json #>> '{a,b}') FROM arrs WHERE id = 1");
        try check(row[0].integer == 300 and row[1].integer == 302 and row[2].integer == 300);
        try execute(store, "SELECT length(ARRAY(SELECT a FROM arrs ORDER BY id)::text)");
        try check(row[0].integer == 307);
    }

    // A composite column whose value is longer than a cell (tag 57 rebuilt
    // out of line by replay).
    try execute(primary, "DROP TABLE wide_numbers");
    try changeOn(primary, replica, "CREATE TYPE pair AS (x TEXT, n INT)");
    try changeOn(primary, replica, "CREATE TABLE recs (id INT PRIMARY KEY, p pair)");
    try changeOn(primary, replica, "INSERT INTO recs VALUES (1, ROW(repeat('m', 200), 5)::pair), (2, ROW('s', 1)::pair)");
    try changeOn(primary, replica, "UPDATE recs SET p = ROW((p).x || 'n', (p).n + 1)::pair WHERE id = 1");
    primary.collectValues();
    replica.collectValues();
    for ([_]*DB{ primary, replica }) |store| {
        try execute(store, "SELECT length((p).x), (p).n, length(p::text) FROM recs ORDER BY id");
        try check(result.row_count == 2);
        try check(result.row(0)[0].integer == 201 and result.row(0)[1].integer == 6 and result.row(0)[2].integer == 205);
        try check(result.row(1)[0].integer == 1 and result.row(1)[1].integer == 1);
    }

    // tsvector and tsquery values longer than a cell (ddl-objects lane):
    // stored out of line (value tag 51, inner tags 28 and 29) and rebuilt
    // by replay.
    try changeOn(primary, replica, "DROP TABLE recs");
    try changeOn(primary, replica, "CREATE TABLE longts (id INT PRIMARY KEY, v TSVECTOR, q TSQUERY)");
    try changeOn(primary, replica, "INSERT INTO longts SELECT 1, string_agg('w' || x, ' ')::tsvector, (SELECT string_agg('w' || x || repeat('q', 30), ' | ')::tsquery FROM generate_series(1, 8) x) FROM generate_series(1, 200) x");
    primary.collectValues();
    replica.collectValues();
    for ([_]*DB{ primary, replica }) |store| {
        try execute(store, "SELECT length(v), v @@ 'w150'::tsquery, v @@ q, length(q::text) > 200, q @> ('w7' || repeat('q', 30))::tsquery FROM longts");
        const row = result.cells[0..];
        try check(row[0].integer == 200 and row[1].boolean and !row[2].boolean and row[3].boolean and row[4].boolean);
    }
}

fn mixedPayloads() !void {
    const Fixtures = struct {
        var stores: [3]DB = @splat(.{});
        var backing: [3][131072]u8 align(64) = undefined;
        var heaps: [3][16384]u8 align(64) = undefined;
        var scratch: [3][8192]u8 = undefined;
        var values: [8192]u8 = undefined;
    };
    var budgets = dense;
    budgets[0].integral_row_words = 32;
    budgets[0].mixed_version_rows = true;
    for (&Fixtures.stores, &Fixtures.backing, &Fixtures.heaps, &Fixtures.scratch) |*store, *backing, *heap, *scratch| {
        const size = try DB.backingBytesFor(budgets, refs);
        try store.bindMemoryFor(backing[0..size], budgets, refs);
        try store.bindValueMemory(heap, scratch, 8192);
    }
    const primary = &Fixtures.stores[0];
    const replica = &Fixtures.stores[1];
    const snapshot = &Fixtures.stores[2];
    result.bindValueMemory(&Fixtures.values);

    try changeOn(primary, replica, "CREATE TABLE message (id INT PRIMARY KEY, active BOOLEAN, rate REAL, score DOUBLE PRECISION, seen TIMESTAMP, body TEXT, bytes BYTEA)");
    try check(primary.tables[0].mixed_version_rows and primary.tables[0].version_rows.len == 0);
    const columns = primary.tables[0].columns[0..7];
    try check(DB.integralRowWords(columns) == null and DB.packedRowWords(columns, true).? <= budgets[0].integral_row_words);
    const insert = "INSERT INTO message VALUES (1,true,1.25,2.5,TIMESTAMP '2025-06-19 00:00:00','short','abc'::bytea), " ++
        "(2,false,NULL,0,NULL,'" ++ ("x" ** 129) ++ "','\\x" ++ ("ab" ** 96) ++ "'), (3,NULL,NULL,NULL,NULL,'',NULL)";
    try changeOn(primary, replica, insert);

    const writer = try primary.begin();
    try primary.statement(writer, "UPDATE message SET body=repeat('z',137) WHERE id=2", &result, .{});
    primary.collectValues();
    try primary.statement(writer, "SELECT body FROM message WHERE id=2", &result, .{});
    try check(result.row(0)[0].text.slice().len == 137 and result.row(0)[0].text.slice()[0] == 'z');
    try execute(primary, "SELECT body FROM message WHERE id=2");
    try check(result.row(0)[0].text.slice().len == 129 and result.row(0)[0].text.slice()[0] == 'x');
    primary.abort(writer);
    try snapshot.copyFromInto(primary);
    try changeOn(primary, replica, "UPDATE message SET active=true WHERE id=2");
    primary.collectValues();
    replica.collectValues();
    snapshot.collectValues();

    for ([_]*DB{ primary, replica, snapshot }) |store| {
        try execute(store, "SELECT active,rate,score,seen,body,bytes FROM message ORDER BY id");
        try check(result.row_count == 3);
        const first = result.row(0);
        const long = result.row(1);
        const empty = result.row(2);
        try check(first[0].boolean and first[1].float4 == 1.25 and first[2].float8 == 2.5 and first[3] == .timestamp);
        try check(std.mem.eql(u8, first[4].text.slice(), "short") and std.mem.eql(u8, first[5].bytea.slice(), "abc"));
        try check(long[0].boolean == (store != snapshot) and long[1] == .null_value);
        try check(long[4].text.slice().len == 129 and std.mem.allEqual(u8, long[4].text.slice(), 'x'));
        try check(long[5].bytea.slice().len == 96 and std.mem.allEqual(u8, long[5].bytea.slice(), 0xab));
        try check(empty[0] == .null_value and empty[4].text.slice().len == 0 and empty[5] == .null_value);
    }
    try check(snapshot.valueHeapStats().used_blocks >= 2);
    try changeOn(primary, replica, "DELETE FROM message WHERE id=2");
    primary.collectValues();
    try execute(snapshot, "SELECT body,bytes FROM message WHERE id=2");
    try check(result.row(0)[0].text.slice().len == 129 and result.row(0)[1].bytea.slice().len == 96);
}

/// MERGE ... RETURNING over an integral bank (round 17, query lane;
/// generated_stored.sql gtestm): decoding a version row takes workspace
/// cells from the top while the RETURNING row is being evaluated there,
/// so every returned row must keep its own cells (PostgreSQL returns each
/// deleted target row with its matching source row).
fn mergeReturningRows() !void {
    const Fixtures = struct {
        var store: DB = .{};
        var backing: [262144]u8 align(64) = undefined;
    };
    const budgets: [3]DB.TableBudget = .{
        .{ .rows = 16, .versions = 32, .integral_row_words = 6 },
        .{ .rows = 8, .versions = 16 },
        .{ .rows = 4, .versions = 8 },
    };
    const size = try DB.backingBytesFor(budgets, refs);
    try Fixtures.store.bindMemoryFor(Fixtures.backing[0..size], budgets, refs);
    const store = &Fixtures.store;
    try execute(store, "CREATE TABLE gtestm (a int PRIMARY KEY, b int GENERATED ALWAYS AS (a * 2) STORED)");
    try check(store.tables[0].live and store.tables[0].integral_rows.len != 0);
    try execute(store, "INSERT INTO gtestm (a) SELECT g FROM generate_series(1, 10) g");
    try execute(store, "MERGE INTO gtestm t USING gtestm AS s ON 2 * t.a = s.b WHEN MATCHED THEN DELETE RETURNING *");
    try check(result.row_count == 10 and result.column_count == 4);
    for (0..@min(result.row_count, 10)) |index| {
        const row = result.row(index);
        const a: i64 = @intCast(index + 1);
        const ok = row[0] == .integer and row[0].integer == a and row[1] == .integer and row[1].integer == 2 * a and
            row[2] == .integer and row[2].integer == a and row[3] == .integer and row[3].integer == 2 * a;
        if (!ok) std.debug.print("merge returning row {d} wrong\n", .{index});
        try check(ok);
    }
    try execute(store, "SELECT count(*) FROM gtestm");
    try check(result.row(0)[0].integer == 0);
}

pub fn main() !void {
    const dense_bytes = try DB.backingBytesFor(dense, refs);
    const mixed_bytes = try DB.backingBytesFor(mixed, refs);
    const saving = (16 + 8) * @sizeOf(DB.StorageVersionRow) - (16 * 48 + 8 * 8);
    try check(dense_bytes - mixed_bytes == saving);
    var invalid = mixed;
    invalid[0].integral_row_words = ~@as(usize, 0);
    if (DB.backingBytesFor(invalid, refs)) |_| return error.OverflowAccepted else |err| try check(err == error.InvalidParameterValue);
    try bind(&db, 0, mixed);
    try rejectBadBanks();
    try bind(&recovered, 1, mixed);
    try bind(&copied, 2, mixed);
    try bind(&dense_copy, 3, dense);

    // An incompatible schema skips the first integral bank and uses dense.
    try change("CREATE TABLE labels (id INT PRIMARY KEY, label TEXT)");
    try check(!db.tables[0].live and db.tables[1].live and recovered.tables[1].live);
    try change("INSERT INTO labels VALUES (1,'dense')");
    try reject("CREATE TABLE oversized (a BIGINT,b BIGINT,c BIGINT,d BIGINT,e BIGINT,f BIGINT,g BIGINT)", error.TableCapacity);
    try reject("CREATE TABLE unsupported (x NUMERIC)", error.TableCapacity);
    try replayReject("CREATE TABLE unsupported (x NUMERIC)");
    try fixedCharacterVersions();

    try change("CREATE TABLE facts (id BIGINT PRIMARY KEY, grp INT, item INT, store OID, day DATE, qty INT, discount INT, amount BIGINT, UNIQUE(item,qty))");
    try check(db.tables[0].live and recovered.tables[0].live);
    try check(DB.integralRowWords(db.tables[0].columns[0..8]) == 6);
    try check(db.tables[0].version_rows.len == 0 and db.tables[0].integral_rows.len == 16 * 6);
    try change("INSERT INTO facts VALUES (-2,-2147483648,7,4294967295::oid,DATE '1960-01-02',-3,NULL,-9223372036854775807),(1,NULL,7,0::oid,DATE 'infinity',5,0,9223372036854775807),(10,0,8,1::oid,DATE '1971-01-01',0,0,0)");
    try reject("INSERT INTO facts VALUES (2,0,7,1::oid,DATE '1971-01-01',5,0,0)", error.PrimaryKeyViolation);
    try change("UPDATE facts SET amount=-9223372036854775807 WHERE id=-2");
    try change("DELETE FROM facts WHERE id=10");
    try packedNativePaths();
    try reject("ALTER TABLE facts RENAME COLUMN qty TO units", error.UnsupportedStatement);
    try reject("ALTER TABLE labels ADD COLUMN x INT", error.UnsupportedStatement);
    try replayReject("ALTER TABLE facts RENAME COLUMN qty TO units");
    try placementFences();

    try change("CREATE TABLE flags (id SMALLINT PRIMARY KEY, value SMALLINT)");
    try check(db.tables[2].live and recovered.tables[2].live and db.tables[2].integral_rows.len == 8);
    try change("INSERT INTO flags VALUES (-32768,32767),(2,1),(1,NULL),(3,2)");
    try change("UPDATE flags SET value=NULL WHERE id=-32768");
    try change("UPDATE flags SET value=-32768 WHERE id=1");
    try reject("UPDATE flags SET value=32768 WHERE id=1", error.NumericValueOutOfRange);
    try change("DELETE FROM flags WHERE id=2 OR id=3");
    try change("INSERT INTO flags VALUES (4,4),(5,5)");
    try check(db.tables[2].row_high == 4 and db.tables[2].rows[1].rowid == 3);
    try change("DELETE FROM flags WHERE id>=4");
    try copied.copyFromInto(&db);
    try dense_copy.copyFromInto(&db);
    try copied.copyFromInto(&dense_copy);
    for ([_]*DB{ &db, &recovered, &copied, &dense_copy }) |database| {
        try rows(database);
        try execute(database, "SELECT value FROM flags ORDER BY id");
        try check(result.row_count == 2 and result.row(0)[0] == .null_value and result.row(1)[0].integer == -32768);
    }
    try remapSnapshot();
    try mixedPayloads();
    try mixedEveryKind();
    try typedSlots();
    try mergeReturningRows();
    std.debug.print("{{\"suite\":\"sql-integral-versions\",\"pass\":true,\"assertions\":{d},\"saved_bytes\":{d},\"fact_payload_bytes\":48}}\n", .{ assertions, saving });
}
