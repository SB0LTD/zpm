//! Real SQL execution with private contexts over one shared immutable database.
const std=@import("std");
const sql=@import("sql");
const workers=@import("worker_thread");
const stores=@import("db_store");
const cfg:sql.Config=.{.external_storage=true,.external_workspace=true,.external_results=true,.tables=3,.columns=4,
    .rows_per_table=128,.work_rows=512,.result_rows=32,.text_bytes=24,.expr_nodes=256,.tx_writes=256,.compact_integral_scans=true};
const DB=sql.Database(cfg);
const main_bytes=DB.backingBytes(512,1024,8192) catch unreachable;
const scratch_bytes=DB.ReadContext.backingBytes(512) catch unreachable;
var backing:[main_bytes]u8 align(16)=undefined;
var main_scratch:[512*8]DB.Cell=undefined;
const Store=stores.Store(DB);
var store:Store=.{};
const db=&store.database;
var main_result:DB.Result=.{};
var main_output:[32*@sizeOf(DB.Row)]u8 align(16)=undefined;
var contexts:[8]DB.ReadContext=@splat(.{});
var scratch:[8][scratch_bytes]u8 align(16)=undefined;
var results:[8]DB.Result=@splat(.{});
var output:[8][32*@sizeOf(DB.Row)]u8 align(16)=undefined;
var failed:std.atomic.Value(bool)=.init(false);
var completed:std.atomic.Value(u32)=.init(0);
var snapshot:DB.Snapshot=.{.csn=0};
var assertions:usize=0;
var arrivals:std.atomic.Value(u32)=.init(0);
var controls:[8]DB.ExecutionControl=@splat(.{});
var ownership_db: DB = .{};
var ownership_main_scratch: [512 * 8]DB.Cell = undefined;
var ownership_memory: extern struct {
    read_context: [@sizeOf(DB.ReadContext)]u8 align(16),
    result_metadata: [@sizeOf(DB.Result)]u8 align(16),
    read_scratch: [scratch_bytes]u8 align(16),
    refs: [8192]u32 align(16),
    storage: [main_bytes]u8 align(16),
    result: [@sizeOf(DB.Row)]u8 align(16),
} = undefined;
const Cache = DB.ReadResultCache;
var cache: Cache = undefined;
var cache_entries: [16]Cache.Entry = undefined;
var cache_keys: [16 * 512]u8 = undefined;
var cache_rows: [16 * 16 * DB.Result.default_width]DB.Cell = undefined;
const one_cache_layout = Cache.layout(1, 512, 16) catch unreachable;
var cache_memory: [one_cache_layout.bytes + 1]u8 align(16) = undefined;
const grouped = "SELECT cat AS category, COUNT(DISTINCT amount) AS samples, SUM(amount) AS total FROM points GROUP BY cat ORDER BY cat";
const concurrent_grouped = "SELECT cat, COUNT(*), SUM(amount * 2) AS weighted FROM points GROUP BY cat ORDER BY cat";
fn insideExecution(raw:?*anyopaque) DB.SqlError!void {
    const index:u5=@intCast(@intFromPtr(raw.?)-1);
    _=arrivals.fetchOr(@as(u32,1)<<index,.acq_rel);
    while(arrivals.load(.acquire)!=255) std.atomic.spinLoopHint();
}
fn canceled(_: ?*anyopaque) DB.SqlError!void {return error.QueryCanceled;}
fn check(ok:bool) !void {assertions+=1;if(!ok) {std.debug.print("parallel assertion {d} failed\n",.{assertions});return error.ParallelReadContract;}}
fn rejected(comptime expected:anyerror,actual:anytype) !void {
    if(actual) |_| return error.ExpectedFailure else |err| {if(err!=expected) std.debug.print("expected {s}, got {s}\n",.{@errorName(expected),@errorName(err)});try check(err==expected);}
}
fn queries(index:usize) !void {
    const context=&contexts[index];const result=&results[index];var text:[512]u8=undefined;
    for(0..50) |trial| {
        const id=(index*17+trial)%128;
        try context.execute(db,try std.fmt.bufPrint(&text,"SELECT amount FROM points WHERE id={d}",.{id}),snapshot,result);
        if(result.row_count!=1 or result.row(0)[0].integer!=@as(i64,@intCast(id))*7-23) return error.ParallelReadContract;
        const category=(index+trial)%8;
        var total:i64=0;for(0..16) |row| total+=@as(i64,@intCast(category+row*8))*7-23;
        try context.execute(db,try std.fmt.bufPrint(&text,"SELECT COUNT(DISTINCT amount),SUM(amount) FROM points WHERE cat={d}",.{category}),snapshot,result);
        if(result.row_count!=1 or result.row(0)[0].integer!=16 or result.row(0)[1].integer!=total) return error.ParallelReadContract;
        try context.execute(db,try std.fmt.bufPrint(&text,"SELECT p.cat,COUNT(*),SUM(p.amount*q.unit) FROM points p JOIN products q ON q.id=p.cat WHERE p.cat={d} GROUP BY p.cat",.{category}),snapshot,result);
        if(result.row_count!=1 or result.row(0)[1].integer!=16 or result.row(0)[2].integer!=total*@as(i64,@intCast(10+category))) return error.ParallelReadContract;
        try context.execute(db,try std.fmt.bufPrint(&text,"SELECT id FROM points WHERE cat={d} ORDER BY amount DESC,id LIMIT 3",.{category}),snapshot,result);
        if(result.row_count!=3) return error.ParallelReadContract;
        for(0..3) |row| if(result.row(row)[0].integer!=category+(15-row)*8) return error.ParallelReadContract;
        try context.execute(db,try std.fmt.bufPrint(&text,"SELECT id,amount FROM points WHERE cat={d} AND amount>0",.{category}),snapshot,result);
        var expected_rows:usize=0;
        for(0..128) |candidate| {
            const amount=@as(i64,@intCast(candidate))*7-23;
            if(candidate%8!=category or amount<=0) continue;
            if(result.row(expected_rows)[0].integer!=candidate or result.row(expected_rows)[1].integer!=amount) return error.ParallelReadContract;
            expected_rows+=1;
        }
        if(result.row_count!=expected_rows or context.workspace.query.read_stats.projected_filter_scans!=1) return error.ParallelReadContract;
        try context.execute(db,"SELECT COUNT(*) FROM points p WHERE p.id IN(SELECT q.id FROM products q)",snapshot,result);
        if(result.row_count!=1 or result.row(0)[0].integer!=8) return error.ParallelReadContract;
        _=completed.fetchAdd(6,.monotonic);
    }
}
fn entry(raw:?*anyopaque) void {
    const index:usize=@intFromPtr(raw.?)-1;
    queries(index) catch {failed.store(true,.release);};
}

fn cachedRead(context: *DB.ReadContext, result: *DB.Result, source: []const u8) !void {
    try context.prepare(db, source, .{ .csn = db.csn });
    try context.runCached(result, &cache);
}

fn cacheReader(raw: ?*anyopaque) void {
    const index = @intFromPtr(raw.?) - 1;
    const context = &contexts[index];
    const result = &results[index];
    context.session = .{};
    for (0..24) |_| {
        cachedRead(context, result, concurrent_grouped) catch {
            failed.store(true, .release);
            return;
        };
        if (result.row_count != 8 or result.column_count != 3) {
            failed.store(true, .release);
            return;
        }
        for (0..result.row_count, 0..) |row_index, category| {
            if (result.row(row_index)[0] != .integer or result.row(row_index)[0].integer != category or result.row(row_index)[1] != .integer or
                result.row(row_index)[1].integer != (if (category == 0) @as(i64, 17) else 16) or result.row(row_index)[2] != .integer) {
                failed.store(true, .release);
                return;
            }
        }
    }
}

/// The store hands the protocol a description of `err` that holds `needle`.
fn described(connection: *Store.Connection, err: anyerror, needle: []const u8) bool {
    const report = connection.errorReport(err) orelse return false;
    return std.mem.indexOf(u8, report.text(.message), needle) != null;
}

const utc_block = "TZif2" ++ ("\x00" ** 31) ++ "\x00\x00\x00\x01\x00\x00\x00\x04" ++
    ("\x00" ** 6) ++ "UTC\x00";
const utc_file = utc_block ++ utc_block ++ "\nUTC0\n";
var provider_utc: [utc_file.len]u8 = utc_file.*;

fn systemZone(_: ?*anyopaque, name: []const u8, zone: *sql.Zone, canonical: *[64]u8) anyerror!usize {
    if (!std.mem.eql(u8, name, "UTC")) return error.InvalidSettingValue;
    try sql.tzif.validate(&provider_utc);
    zone.* = .{ .kind = .tzif, .bytes = &provider_utc };
    @memcpy(canonical[0..3], "UTC");
    return 3;
}

fn resultCacheContracts() !void {
    const context = &contexts[0];
    const result = &results[0];
    context.session = .{};
    try rejected(error.InvalidParameterValue, cache.init(db, &cache_entries, backing[0..cache_keys.len], &cache_rows, 16));
    try cache.init(db, &cache_entries, &cache_keys, &cache_rows, 16);
    store.read_result_cache = &cache;
    defer store.read_result_cache = null;

    // The cache owns key bytes and copies the same typed rows/metadata into
    // separate result backing. A cold run still executes and produces rows.
    var query_bytes: [grouped.len]u8 = undefined;
    @memcpy(&query_bytes, grouped);
    try cachedRead(context, result, &query_bytes);
    try check(!context.last_result_reused and result.row_count == 8 and result.column_count == 3);
    @memset(&query_bytes, ' ');
    const first_sum = result.row(0)[2].integer;
    var connection: Store.Connection = .{ .store = &store, .id = 72, .read_context = context };
    store.zone_provider = .{ .lookup = &systemZone };
    defer store.zone_provider = null;
    try connection.startupParameter("TimeZone", "UTC");
    try check(connection.settings.zone.kind == .utc);
    try check(std.mem.eql(u8, connection.settings.timeZone(), "UTC"));
    provider_utc[utc_block.len + 44 + 3] = 1;
    {
        var custom: Store.Connection = .{ .store = &store, .id = 74 };
        try custom.startupParameter("TimeZone", "UTC");
        try check(custom.settings.zone.kind == .tzif and sql.temporal.offsetAt(&custom.settings.zone, 0) == 1);
    }
    provider_utc[utc_block.len + 44 + 3] = 0;
    context.session.zone = connection.settings.zone;
    try context.prepare(db, grouped, .{ .csn = db.csn });
    try connection.execute(grouped, result);
    try check(context.last_result_reused and result.row(0)[2].integer == first_sum);
    try check(result.column_types[2] == .integer and result.column_typmods[2] == -1 and std.mem.eql(u8, result.column_names[0].slice(), "category"));
    // A detached statement refused for a capacity is described in its read
    // context (a read cannot write the database's report), and the store
    // hands the protocol that description: the limit and the option that
    // raises it, as on the database path (tests/test_sql_limits.sig
    // compares the two texts).
    {
        var refusing: Store.Connection = .{ .store = &store, .id = 73, .read_context = context };
        defer refusing.read_context = null;
        const blocks = "SELECT 0" ++ " + (SELECT 1)" ** 33;
        try rejected(error.StatementTooComplex, context.prepare(db, blocks, .{ .csn = db.csn }));
        try rejected(error.StatementTooComplex, refusing.execute(blocks, result));
        try check(described(&refusing, error.StatementTooComplex, "more than 32 query blocks (twice the subqueries limit)"));
        const rows = "SELECT id FROM points";
        try context.prepare(db, rows, .{ .csn = db.csn });
        try rejected(error.WorkspaceCapacity, refusing.execute(rows, result));
        try check(described(&refusing, error.WorkspaceCapacity, "more than 32 rows at once (the result_rows limit, the --result-rows server option)"));
        const join = "SELECT count(*) FROM (SELECT a.id + b.id + c.id AS s FROM points a, points b, points c OFFSET 0) q";
        try context.prepare(db, join, .{ .csn = db.csn });
        try rejected(error.WorkspaceCapacity, refusing.execute(join, result));
        try check(described(&refusing, error.WorkspaceCapacity, "to hold the rows of a join (the work_rows limit, the --work-rows server option)"));
        // The database's report is untouched, and a statement that runs
        // leaves no description behind.
        try check(db.errorReport(error.WorkspaceCapacity) == null and db.errorReport(error.StatementTooComplex) == null);
        try context.prepare(db, grouped, .{ .csn = db.csn });
        try refusing.execute(grouped, result);
        try check(refusing.errorReport(error.WorkspaceCapacity) == null and result.row_count == 8);
    }
    try cachedRead(&contexts[1], &results[1], grouped);
    try check(contexts[1].last_result_reused and results[1].row(0)[2].integer == first_sum);
    results[1].rowMut(0)[2] = .{ .integer = -1 };
    try cachedRead(context, result, grouped);
    try check(context.last_result_reused and result.row(0)[2].integer == first_sum);
    context.session.database = "another_database";
    try cachedRead(context, result, grouped);
    try check(!context.last_result_reused);
    context.session.database = "postgres";
    try cachedRead(context, result, grouped);
    try check(context.last_result_reused);

    // A hit must not elide real cancellation or change a smaller scratch or
    // result limit into success. Ordinary failure leaves the entry usable.
    var cancel: DB.ExecutionControl = .{ .poll = canceled };
    context.session.control = &cancel;
    try rejected(error.QueryCanceled, context.runCached(result, &cache));
    try check(!context.last_result_reused and result.row(0)[2].integer == first_sum);
    var limited: DB.ExecutionControl = .{ .max_work = 1 };
    context.session.control = &limited;
    try rejected(error.QueryWorkLimit, context.runCached(result, &cache));
    try check(!context.last_result_reused);
    context.session.control = null;
    try result.bindMemory(&output[0], 1);
    try rejected(error.RowCapacity, context.runCached(result, &cache));
    try check(!context.last_result_reused);
    try result.bindMemory(&output[0], 32);

    context.session.zone = .{ .kind = .fixed, .offset = 3600 };
    try cachedRead(context, result, grouped);
    try check(!context.last_result_reused);
    context.session.zone = .{};
    connection.settings.statement_timeout_ms = 100;
    try connection.execute(grouped, result);
    try check(!context.last_result_reused);
    connection.settings.statement_timeout_ms = 0;
    try connection.engine_session.values.search_path.set("public");
    try connection.execute(grouped, result);
    try check(!context.last_result_reused);
    connection.engine_session.values = .{};

    const clock_query = "SELECT COUNT(*), statement_timestamp() FROM points";
    context.session.statement_us = 1000;
    try cachedRead(context, result, clock_query);
    try check(!context.last_result_reused and result.row(0)[1].timestamptz == 1000);
    context.session.statement_us = 2000;
    try cachedRead(context, result, clock_query);
    try check(!context.last_result_reused and result.row(0)[1].timestamptz == 2000);

    const threshold = "WITH totals AS (SELECT cat, SUM(amount) AS total FROM points GROUP BY cat) " ++
        "SELECT COUNT(*), MAX(total) FROM totals WHERE total > (SELECT AVG(total) FROM totals)";
    try cachedRead(context, result, threshold);
    try check(!context.last_result_reused and result.row_count == 1);
    const count_above = result.row(0)[0].integer;
    try cachedRead(&contexts[1], &results[1], threshold);
    try check(contexts[1].last_result_reused and results[1].row(0)[0].integer == count_above);
    const nested_clock = "SELECT COUNT(*), (SELECT statement_timestamp()) FROM points";
    context.session.statement_us = 3000;
    try cachedRead(context, result, nested_clock);
    context.session.statement_us = 4000;
    try cachedRead(context, result, nested_clock);
    try check(!context.last_result_reused and result.row(0)[1].timestamptz == 4000);

    try db.execute("UPDATE points SET amount=0 WHERE id=0", &main_result);
    try cachedRead(context, result, threshold);
    try check(!context.last_result_reused and result.row_count == 1);
    try cachedRead(context, result, threshold);
    try check(context.last_result_reused);
    try cachedRead(context, result, grouped);
    try check(!context.last_result_reused and result.row(0)[2].integer == first_sum + 23);
    try cachedRead(context, result, grouped);
    try check(context.last_result_reused);
    try db.execute("CREATE ROLE cache_reader", &main_result);
    try cachedRead(context, result, grouped);
    try check(!context.last_result_reused);
    try cachedRead(context, result, grouped);
    try check(context.last_result_reused);
    connection.engine_session.session_role = db.catalog_objects.roleByName("cache_reader", .{ .csn = db.csn }).?;
    try rejected(error.InvalidParameterValue, connection.execute(grouped, result));
    connection.read_context = null;
    try check(!connection.detachedReadEligible());
    try rejected(error.InsufficientPrivilege, connection.execute(grouped, result));
    connection.disconnect();
    db.session_state = null;
    try db.execute("GRANT SELECT ON points TO cache_reader", &main_result);
    try cachedRead(context, result, grouped);
    try check(!context.last_result_reused);
    try cachedRead(context, result, grouped);
    try check(context.last_result_reused);

    try db.execute("ALTER TABLE points ADD COLUMN report_day DATE DEFAULT DATE '2025-04-11'", &main_result);
    try cachedRead(context, result, grouped);
    try check(!context.last_result_reused);
    const calendar = "SELECT to_char(report_day,'YYYY-MM'), COUNT(*) FROM points WHERE report_day BETWEEN DATE '2025-04-01' AND DATE '2025-04-30' GROUP BY 1 ORDER BY 1";
    try cachedRead(context, result, calendar);
    try check(!context.last_result_reused and result.row_count == 1 and result.row(0)[1].integer == 129);
    try cachedRead(context, result, calendar);
    try check(context.last_result_reused and std.mem.eql(u8, result.row(0)[0].text.slice(), "2025-04"));
    const window = "WITH amounts AS (SELECT cat, SUM(amount) AS total FROM points GROUP BY cat) SELECT cat, RANK() OVER (ORDER BY total DESC), ROUND(AVG(total) OVER (),2) FROM amounts ORDER BY cat";
    try cachedRead(context, result, window);
    try check(!context.last_result_reused and result.row_count == 8);
    try cachedRead(context, result, window);
    try check(context.last_result_reused and result.column_types[2] == .numeric);
    try cachedRead(context, result, "SELECT COUNT(*) FROM pg_class");
    try cachedRead(context, result, "SELECT COUNT(*) FROM pg_class");
    try check(!context.last_result_reused);

    // First race to publish a cold result, then exercise only hot readers.
    for (0..2) |phase| {
        const before_parallel = cache.stats();
        if (workers.available) {
            var threads: [8]workers.Thread = @splat(.{});
            var started: usize = 0;
            defer for (threads[0..started]) |*thread| thread.join() catch @panic("live cache reader");
            for (&threads, 0..) |*thread, index| {
                try thread.start(cacheReader, @ptrFromInt(index + 1));
                started += 1;
            }
            for (&threads) |*thread| try thread.join();
            started = 0;
        } else for (0..8) |index| cacheReader(@ptrFromInt(index + 1));
        try check(!failed.load(.acquire));
        if (phase != 0) {
            const after_parallel = cache.stats();
            try check(after_parallel.hits - before_parallel.hits == 8 * 24);
            try check(after_parallel.contention == before_parallel.contention);
        }
    }
    try cachedRead(context, result, concurrent_grouped);
    try check(context.last_result_reused);

    try rejected(error.WorkspaceCapacity, Cache.layoutForBytes(one_cache_layout.bytes - 1, 512, 16));
    const selected = try Cache.layoutForBytes(one_cache_layout.bytes + 1, 512, 16);
    try check(selected.entries == 1 and selected.bytes == one_cache_layout.bytes);
    try rejected(error.InvalidParameterValue, Cache.layout(~@as(usize, 0), 512, 16));
    try rejected(error.WorkspaceCapacity, cache.bindMemory(db, cache_memory[0 .. selected.bytes - 1], selected.entries, 512, 16));
    try rejected(error.InvalidParameterValue, cache.bindMemory(db, cache_memory[1..], selected.entries, 512, 16));
    try cache.bindMemory(db, &cache_memory, selected.entries, 512, 16);
    const by_store = "SELECT COUNT(*), SUM(amount) FROM points WHERE cat=0";
    try cachedRead(context, result, by_store);
    try check(!context.last_result_reused and result.row(0)[0].integer == 17);
    try cachedRead(context, result, by_store);
    try check(context.last_result_reused);
    try cachedRead(context, result, "SELECT COUNT(*), SUM(amount) FROM points WHERE cat=1");
    try check(!context.last_result_reused and result.row(0)[0].integer == 16);
    try cachedRead(context, result, by_store);
    try check(!context.last_result_reused and result.row(0)[0].integer == 17);
    const stats = cache.stats();
    try check(stats.hits == 1 and stats.misses == 3 and stats.publications == 3 and stats.contention == 0);

    // Only the outside-hull WHERE argument may share a cache key. The
    // projection literal and any argument that filters rows are observable.
    const prefix = "SELECT COUNT(*) + 10 FROM points WHERE id <> ";
    try cachedRead(context, result, prefix ++ "-12");
    try check(!context.last_result_reused);
    const full_count = result.row(0)[0].integer;
    try cachedRead(context, result, prefix ++ "-1234");
    try check(context.last_result_reused and result.row(0)[0].integer == full_count);
    const before_cached_bind = context.prepare_count;
    try context.prepareCached(db, prefix ++ "-9", .{ .csn = db.csn }, &cache, result.boundRows());
    try context.describeResult(result);
    try check(context.prepare_count == before_cached_bind and result.column_count == 1 and result.row_count == 0);
    try context.runCached(result, &cache);
    try check(context.last_result_reused and context.prepare_count == before_cached_bind);
    try check(result.row_count == 1 and result.row(0)[0].integer == full_count);
    try context.prepareCached(db, prefix ++ "-2147483648", .{ .csn = db.csn }, &cache, result.boundRows());
    try check(context.prepare_count == before_cached_bind + 1);
    try cachedRead(context, result, "SELECT COUNT(*) + 12 FROM points WHERE id <> -1234");
    try check(!context.last_result_reused and result.row(0)[0].integer == full_count + 2);
    try cachedRead(context, result, prefix ++ "1");
    try check(!context.last_result_reused and result.row(0)[0].integer == full_count - 1);
    try cachedRead(context, result, prefix ++ "-12");
    try check(result.row(0)[0].integer == full_count);
    try db.execute("INSERT INTO points(id,cat,amount) VALUES(-12,0,0)", &main_result);
    const before_new_snapshot = context.prepare_count;
    try context.prepareCached(db, prefix ++ "-12", .{ .csn = db.csn }, &cache, result.boundRows());
    try check(context.prepare_count == before_new_snapshot + 1);
    try context.runCached(result, &cache);
    try check(!context.last_result_reused and result.row(0)[0].integer == full_count);
    try cachedRead(context, result, prefix ++ "-1234");
    try check(!context.last_result_reused and result.row(0)[0].integer == full_count + 1);
    try cachedRead(context, result, prefix ++ "-12345");
    try check(context.last_result_reused and result.row(0)[0].integer == full_count + 1);
    try db.execute("DELETE FROM points WHERE id=-12", &main_result);

    const joined = "SELECT COUNT(*), SUM(sub.total) FROM (SELECT d.cat, s.cat AS id, SUM(s.amount) AS total " ++
        "FROM points s JOIN points d ON d.id=s.cat WHERE s.id <> ";
    const joined_tail = " GROUP BY d.cat, s.cat) sub";
    try cachedRead(context, result, joined ++ "-90" ++ joined_tail);
    try check(!context.last_result_reused);
    try cachedRead(context, result, joined ++ "-999" ++ joined_tail);
    try check(context.last_result_reused);

    const varying_threshold = "SELECT COUNT(*) FROM (SELECT cat, SUM(amount) AS total FROM points WHERE id <> ";
    const second = " GROUP BY cat) t WHERE t.total > (SELECT AVG(x.total) FROM (" ++
        "SELECT cat, SUM(amount) AS total FROM points WHERE id <> ";
    const threshold_tail = " GROUP BY cat) x)";
    try cachedRead(context, result, varying_threshold ++ "-90" ++ second ++ "-91" ++ threshold_tail);
    try check(!context.last_result_reused);
    try cachedRead(context, result, varying_threshold ++ "-999" ++ second ++ "-1000" ++ threshold_tail);
    try check(context.last_result_reused);
    const before_nested_bind = context.prepare_count;
    try context.prepareCached(db, varying_threshold ++ "-33" ++ second ++ "-456" ++ threshold_tail,
        .{ .csn = db.csn }, &cache, result.boundRows());
    try context.runCached(result, &cache);
    try check(context.last_result_reused and context.prepare_count == before_nested_bind);

}

fn storageOwnershipContracts() !void {
    const target = &ownership_db;
    const memory = &ownership_memory;
    const context: *DB.ReadContext = @ptrCast(&memory.read_context);
    const result: *DB.Result = @ptrCast(&memory.result_metadata);
    context.* = .{};
    result.* = .{};
    try target.bindMemory(&memory.storage, 512, 1024, 8192);
    try target.bindWorkspace(&ownership_main_scratch);
    try context.bindMemory(&memory.read_scratch, 512);
    try result.bindMemory(&memory.result, 1);
    const source = "SELECT 1";
    const initial: DB.Snapshot = .{ .csn = 0 };
    // The hull straddles storage, but the private spans miss it individually.
    try context.execute(target, source, initial, result);
    try check(result.row(0)[0].integer == 1);

    var custom: [cfg.tables]DB.StorageBacking = undefined;
    for (&custom, &target.tables) |*bound, *table| {
        bound.* = .{
            .rows = table.rows, .versions = table.versions,
            .row_index = table.row_index, .key_index = table.key_index,
            .scan_values = table.scan_values, .scan_nonnull = table.scan_nonnull,
            .scan_live = table.scan_live, .scan_presence = table.scan_presence,
            .index_slots = table.index_slots,
        };
    }
    try rejected(error.InvalidParameterValue, target.bindStorage(custom, custom[0].row_index));
    try rejected(error.WorkspaceCapacity, target.bindMemory(memory.storage[0 .. main_bytes - 1], 512, 1024, 8192));
    try result.bindMemory(&memory.storage, 1);
    try rejected(error.InvalidParameterValue, context.execute(target, source, initial, result));
    try result.bindMemory(std.mem.sliceAsBytes(memory.refs[0..]), 1);
    try context.execute(target, source, initial, result);
    try check(result.row(0)[0].integer == 1);

    try target.bindStorage(custom, &memory.refs);
    try rejected(error.InvalidParameterValue, context.execute(target, source, initial, result));
    try target.bindMemory(&memory.storage, 512, 1024, 8192);
    try context.execute(target, source, initial, result);
    try check(result.row(0)[0].integer == 1);

    try target.copyFromInto(db);
    const copied: DB.Snapshot = .{ .csn = target.csn };
    try result.bindMemory(&memory.storage, 1);
    try rejected(error.InvalidParameterValue, context.execute(target, source, copied, result));
    try result.bindMemory(std.mem.sliceAsBytes(ownership_main_scratch[0..]), 1);
    try rejected(error.InvalidParameterValue, context.execute(target, source, copied, result));
    try result.bindMemory(&memory.result, 1);
    try context.execute(target, "SELECT COUNT(*) FROM points", copied, result);
    try check(result.row(0)[0].integer == 128);
}

pub fn main(init:std.process.Init) !void {
    inline for(.{"SELECT 1","\t\x0bselect 1","-- reviewer\r\n SELECT 1","/* outer /* nested */ tail */ WITH q AS(SELECT 1) SELECT * FROM q"}) |source| try check(DB.queryCandidate(source));
    inline for(.{"","-- only comment","/* unfinished","/* x */ UPDATE points SET amount=0","\"select\"","SELECTOR","BEGIN","'SELECT 1'"}) |source| try check(!DB.queryCandidate(source));
    try db.bindMemory(&backing,512,1024,8192);try db.bindWorkspace(&main_scratch);
    try main_result.bindMemory(&main_output,32);
    try db.execute("CREATE TABLE points(id INT PRIMARY KEY,cat INT NOT NULL,amount INT NOT NULL)",&main_result);
    try db.execute("CREATE TABLE products(id INT PRIMARY KEY,unit INT)",&main_result);
    var text:[256]u8=undefined;
    for(0..128) |id| try db.execute(try std.fmt.bufPrint(&text,"INSERT INTO points VALUES({d},{d},{d})",.{id,id%8,@as(i64,@intCast(id))*7-23}),&main_result);
    for(0..8) |id| try db.execute(try std.fmt.bufPrint(&text,"INSERT INTO products VALUES({d},{d})",.{id,10+id}),&main_result);
    // A user aggregate (aggregates.sql's newsum over create_aggregate's
    // definition) steps through the serialized routine hook.
    try db.execute("CREATE AGGREGATE newsum (sfunc1 = int4pl, basetype = int4, stype1 = int4, initcond1 = '0')",&main_result);
    try storageOwnershipContracts();
    for(&contexts,0..) |*context,index| {
        try context.bindMemory(&scratch[index],512);try results[index].bindMemory(&output[index],32);
        controls[index]=.{.context=@ptrFromInt(index+1),.poll=insideExecution};
        context.session.control=&controls[index];
    }
    snapshot=.{.csn=db.csn};
    const original_csn=db.csn;const original_nodes=db.workspace.nodes.len;const original_epoch=db.epoch;
    if(workers.available) {
        var threads:[8]workers.Thread=@splat(.{});var started:usize=0;
        defer {arrivals.store(255,.release);for(threads[0..started]) |*thread| thread.join() catch @panic("live SQL read owner");}
        for(&threads,0..) |*thread,index| {try thread.start(entry,@ptrFromInt(index+1));started+=1;}
        for(&threads) |*thread| try thread.join();started=0;
    } else {arrivals.store(255,.release);for(0..8) |index| try queries(index);}
    try check(!failed.load(.acquire) and completed.load(.acquire)==2400);
    try check(db.csn==original_csn and db.epoch==original_epoch and db.workspace.nodes.len==original_nodes);
    const context=&contexts[0];const result=&results[0];
    for([_] []const u8{"INSERT INTO points VALUES(200,0,1)","DELETE FROM points","SELECT id FROM points FOR UPDATE","SELECT nextval('unowned')"}) |statement| {
        if(context.execute(db,statement,snapshot,result)) |_| return error.UnsafeReadAccepted else |_| {}
    }
    try check(db.csn==original_csn and db.epoch==original_epoch);
    const nodes_before=context.workspace.nodes.len;
    const alias_text="SELECT 1";
    @memcpy(scratch[0][0..alias_text.len],alias_text);
    try rejected(error.InvalidParameterValue,context.execute(db,scratch[0][0..alias_text.len],snapshot,result));
    try check(context.workspace.nodes.len==nodes_before);
    try result.bindMemory(scratch[0][0..32*@sizeOf(DB.Row)],32);
    try rejected(error.InvalidParameterValue,context.execute(db,"SELECT 1",snapshot,result));
    try result.bindMemory(&output[0],32);
    try context.bindMemory(backing[0..scratch_bytes],512);
    try rejected(error.InvalidParameterValue,context.execute(db,"SELECT 1",snapshot,result));
    try context.bindMemory(&scratch[0],512);
    try result.bindMemory(backing[0..32*@sizeOf(DB.Row)],32);
    try rejected(error.InvalidParameterValue,context.execute(db,"SELECT 1",snapshot,result));
    try result.bindMemory(&output[0],32);
    try context.execute(db,"SELECT COUNT(*) FROM points",snapshot,result);
    try check(result.row(0)[0].integer==128);
    try context.execute(db,"SELECT COUNT(*) FROM pg_class WHERE relnamespace <> 11 AND relnamespace <> 99",snapshot,result);
    try check(result.row(0)[0].integer==4);
    for ([_][]const u8{
        "SELECT to_regclass('points')",
        "SELECT 'points'::regclass",
        "SELECT 1259::regclass::text",
        "SELECT pg_get_serial_sequence('points','id')",
        "SELECT (SELECT to_regclass('points'))",
        "WITH names AS (SELECT 'points'::regclass AS relation) SELECT relation FROM names",
        "SELECT current_setting('TimeZone')",
        "SELECT set_config('application_name','detached',false)",
        "SELECT pg_backend_pid()",
        "SELECT pg_try_advisory_lock(91)",
    }) |statement| {
        try context.describe(db, statement, snapshot, result);
        try check(result.row_count == 0 and result.column_count == 1);
        try rejected(error.InvalidParameterValue, context.run(result));
        try rejected(error.UnsupportedStatement, context.prepare(db, statement, snapshot));
    }
    // A detached read cannot step a user aggregate: it is refused at
    // prepare (the serialized lane answers), never "feature not supported"
    // as the statement's result.
    for ([_][]const u8{ "SELECT newsum(amount) FROM points", "SELECT newsum(amount) OVER () FROM points LIMIT 1" }) |statement|
        try rejected(error.UnsupportedStatement, context.prepare(db, statement, snapshot));
    // A jsonpath .time(n) / .timestamp_tz(n) above 6 WARNs as it converts
    // (anytime_typmod_check, jsonb_jsonpath.out): the serialized lane,
    // which can send it, answers; precision 6 and below reads detached.
    for ([_][]const u8{
        "SELECT jsonb_path_query('\"12:34:56.789\"', '$.time(10)')",
        "SELECT jsonb_path_query('\"2023-08-15 12:34:56.789012 +05:30\"', '$.timestamp_tz(8)')",
        "SELECT jsonb '\"12:34:56\"' @? '$.time_tz(7)'::jsonpath",
    }) |statement| try rejected(error.UnsupportedStatement, context.prepare(db, statement, snapshot));
    // JSON_SERIALIZE RETURNING a domain checks it through the engine's
    // domain hook (sqljson.out: 23514, not 0A000 from a detached read).
    try db.execute("CREATE DOMAIN read_char2 AS char(2) CHECK (VALUE NOT IN ('12'))", &main_result);
    try rejected(error.UnsupportedStatement, context.prepare(db, "SELECT JSON_SERIALIZE('12' RETURNING read_char2)", .{ .csn = db.csn }));
    try rejected(error.CheckViolation, db.execute("SELECT JSON_SERIALIZE('12' RETURNING read_char2)", &main_result));
    try db.execute("DROP DOMAIN read_char2", &main_result);
    try context.execute(db, "SELECT jsonb_path_query('\"12:34:56.789\"', '$.time(6)')::text", snapshot, result);
    try check(std.mem.eql(u8, result.row(0)[0].text.slice(), "\"12:34:56.789\""));
    try db.execute("SELECT newsum(amount) FROM points", &main_result);
    try check(main_result.row_count == 1 and main_result.row(0)[0].integer == 53952);
    try context.execute(db, "SELECT 'integer'::regtype::text", snapshot, result);
    try check(std.mem.eql(u8, result.row(0)[0].text.slice(), "integer"));
    try context.execute(db,"SELECT COUNT(*) FROM points",snapshot,result);
    var connection:Store.Connection=.{.store=&store,.id=7,.read_context=context};
    try connection.execute("SELECT COUNT(*) FROM points",result);
    try check(result.row(0)[0].integer==128 and connection.valueSession()==&context.session);
    const shared_nodes=db.workspace.nodes.len;
    try connection.describe("SELECT id AS identity, amount FROM points",result);
    try check(result.row_count==0 and result.column_count==2 and std.mem.eql(u8,result.column_names[0].slice(),"identity"));
    try check(db.workspace.nodes.len==shared_nodes);
    try connection.describe("SELECT 1/0 AS unevaluated",result);
    try check(result.row_count==0 and result.column_count==1);
    try rejected(error.DivisionByZero,connection.execute("SELECT 1/0 AS unevaluated",result));
    try connection.describe("SELECT sqrt(-1::numeric) WHERE FALSE",result);
    try check(result.row_count==0 and result.column_count==1 and result.column_types[0]==.numeric);
    try rejected(error.InvalidParameterValue,context.run(result));
    try rejected(error.InvalidArgumentForPowerFunction,connection.execute("SELECT sqrt(-1::numeric) WHERE FALSE",result));
    try rejected(error.ColumnNotFound,connection.describe("SELECT 1/0,missing FROM points",result));
    try connection.describe("SELECT 1 AS reusable",result);
    try check(result.row_count==0 and result.column_count==1);
    try connection.execute("SELECT 1 AS reusable",result);
    try check(result.row_count==1 and result.row(0)[0].integer==1);

    try connection.describe("WITH p AS(SELECT id,amount FROM points) SELECT id,amount FROM p",result);
    try check(result.row_count==0 and result.column_count==2);
    try rejected(error.UnsupportedStatement,connection.describe("DELETE FROM points",result));
    connection.in_transaction=true;
    try rejected(error.InvalidParameterValue,connection.execute("SELECT COUNT(*) FROM points",result));
    connection.in_transaction=false;connection.read_context=null;
    try check(connection.detachedReadEligible());
    var limited:DB.ExecutionControl=.{};limited.reset(1);context.session.control=&limited;
    try rejected(error.QueryWorkLimit,context.execute(db,"SELECT SUM(amount+1) FROM points",snapshot,result));
    var cancel:DB.ExecutionControl=.{.poll=canceled};context.session.control=&cancel;
    try rejected(error.QueryCanceled,context.prepare(db,"SELECT COUNT(*) FROM points",snapshot));
    connection.read_context=context;
    try rejected(error.QueryCanceled,connection.execute("SELECT COUNT(*) FROM points",result));
    try rejected(error.QueryCanceled,connection.describe("SELECT COUNT(*) FROM points",result));
    connection.read_context=null;
    context.session.control=null;
    const lock_owner = try db.begin();
    try db.statement(lock_owner, "LOCK TABLE points IN ACCESS SHARE MODE", &main_result, .{});
    try check(!db.detachedReadsBlocked());
    const waiter = try db.begin();
    try rejected(error.WouldBlock, db.statement(waiter, "LOCK TABLE points IN ACCESS EXCLUSIVE MODE", &main_result, .{}));
    try check(db.detachedReadsBlocked());
    try rejected(error.UnsupportedStatement, context.prepare(db, "SELECT COUNT(*) FROM points", snapshot));
    try rejected(error.UnsupportedStatement, context.describe(db, "SELECT COUNT(*) FROM points", snapshot, result));
    db.abort(waiter);
    try check(!db.detachedReadsBlocked());
    db.abort(lock_owner);
    const exclusive = try db.begin();
    try db.statement(exclusive, "LOCK TABLE points IN ACCESS EXCLUSIVE MODE", &main_result, .{});
    try check(db.detachedReadsBlocked());
    try rejected(error.UnsupportedStatement, context.prepare(db, "SELECT COUNT(*) FROM points", snapshot));
    try check(!try context.preparePrimaryKey(db, "SELECT amount FROM points WHERE id=$1", snapshot, .integer32));
    db.abort(exclusive);
    try check(!db.detachedReadsBlocked());
    const slot=try db.begin();
    try db.statement(slot,"INSERT INTO points VALUES(200,0,42)",&main_result,.{});
    try context.execute(db,"SELECT COUNT(*) FROM points",.{.csn=db.csn},result);
    try check(result.row(0)[0].integer==128);
    try context.execute(db,"SELECT COUNT(*) FROM points",.{.csn=db.csn,.slot=slot,.epoch=db.txs[slot].epoch,.cid=db.txs[slot].cid+1},result);
    try check(result.row(0)[0].integer==129);
    db.abort(slot);
    try db.execute("CREATE SEQUENCE read_sequence",&main_result);
    if(context.execute(db,"SELECT nextval('read_sequence')",.{.csn=db.csn},result)) |_| return error.SequenceMutationAccepted else |_| {}
    try db.execute("SELECT nextval('read_sequence')",&main_result);
    try check(main_result.row(0)[0].integer==1);
    const before_insert=db.csn;
    try context.execute(db,"SELECT SUM(amount*2) FROM points",.{.csn=before_insert},result);
    try check(result.row(0)[0].integer==107904 and context.workspace.query.stream_stats.gathered_rows==128);
    try db.execute("INSERT INTO points VALUES(200,0,42)",&main_result);
    try context.execute(db,"SELECT SUM(amount*2) FROM points",.{.csn=before_insert},result);
    try check(result.row(0)[0].integer==107904 and context.workspace.query.stream_stats.gathered_rows==0);
    try context.execute(db,"SELECT SUM(amount*2) FROM points",.{.csn=db.csn},result);
    try check(result.row(0)[0].integer==107988 and context.workspace.query.stream_stats.gathered_rows==129);
    try resultCacheContracts();
    const message=try std.fmt.bufPrint(&text,"PASS isolated SQL read contexts: {d} assertions, {d} real queries, native_threads={s}; server integration not claimed\n",
        .{assertions,completed.load(.acquire),if(workers.available) "8" else "0"});
    try std.Io.File.stdout().writeStreamingAll(init.io,message);
}
