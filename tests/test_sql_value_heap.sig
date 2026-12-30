//! Value-heap contracts (B12 wave 7; docs/SQL_VALUE_HEAP.md): text, varchar,
//! json, jsonb and bytea values longer than Config.text_bytes are stored out
//! of line in the bounded value heap and returned end to end (INSERT,
//! SELECT, UPDATE, DELETE, indexes), logged as value tag 51 and replayed
//! exactly, reclaimed by mark and sweep with version garbage collection,
//! and bounded by clean errors (54000 per value, 53200 heap exhausted).
//! Without bound value memory a long value stays TextCapacity (54000) as
//! before. Expected texts follow PostgreSQL 18.7 output (checked on the
//! native oracle, database w7_valueheap). The assertion counter proves
//! this suite ran.
const std = @import("std");
const sql = @import("sql");
const VH = sql.value_heap;

const config: sql.Config = .{ .tables = 6, .columns = 6, .rows_per_table = 64, .text_bytes = 32, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .result_rows = 64, .work_rows = 512, .expr_nodes = 1024, .tx_writes = 256 };
const DB = sql.Database(config);

var assertions: usize = 0;
var db: DB = .{};
var replica: DB = .{};
var plain: DB = .{};
var copy: DB = .{};
var scratch: DB.ReplayScratch = .{};
var result: DB.Result = .{};

var heap_bytes: [8 << 20]u8 align(16) = undefined;
var value_scratch: [8 << 20]u8 align(16) = undefined;
var replica_heap: [8 << 20]u8 align(16) = undefined;
var replica_scratch: [4 << 20]u8 align(16) = undefined;
var copy_heap: [8 << 20]u8 align(16) = undefined;
var copy_scratch: [1 << 20]u8 align(16) = undefined;
var result_values: [4 << 20]u8 = undefined;
var record: [4 << 20]u8 = undefined;
var statement: [4 << 20]u8 = undefined;
var document: [2 << 20]u8 = undefined;
var rendered: [4 << 20]u8 = undefined;
var unit_heap: [4096]u8 align(16) = undefined;

fn check(ok: bool, src: std.builtin.SourceLocation) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("value-heap contract failed at assertion {d} (line {d})\n", .{ assertions, src.line });
        return error.ValueHeapContractFailed;
    }
}

fn expectError(expected: anyerror, actual: anytype, src: std.builtin.SourceLocation) !void {
    if (actual) |_| {
        std.debug.print("expected {s}, got success (line {d})\n", .{ @errorName(expected), src.line });
        return error.ValueHeapContractFailed;
    } else |err| {
        if (err != expected) std.debug.print("expected {s}, got {s} (line {d})\n", .{ @errorName(expected), @errorName(err), src.line });
        try check(err == expected, src);
    }
}

fn run(target: *DB, source: []const u8) !void {
    target.execute(source, &result) catch |err| {
        std.debug.print("statement failed with {s}: {s}\n", .{ @errorName(err), source[0..@min(source.len, 200)] });
        return err;
    };
}

var record_used: usize = 0;

/// Executes on the primary with a change record and replays it.
fn logged(source: []const u8) !void {
    var used: usize = 0;
    db.executeChanges(source, &result, &record, &used, null, null) catch |err| {
        std.debug.print("logged statement failed with {s}: {s}\n", .{ @errorName(err), source[0..@min(source.len, 200)] });
        return err;
    };
    record_used = used;
    if (used != 0) replica.applyChangeRecord(record[0..used], &scratch) catch |err| {
        std.debug.print("replay failed with {s}: {s}\n", .{ @errorName(err), source[0..@min(source.len, 200)] });
        return err;
    };
}

/// The text output of a result cell.
fn text(cell: *const DB.Cell) ![]const u8 {
    return DB.Io.format(cell, false, &DB.Result.default_session.*, &rendered);
}

fn integer(target: *DB, source: []const u8) !i64 {
    try run(target, source);
    try check(result.row_count == 1 and result.row(0)[0] == .integer, @src());
    return result.row(0)[0].integer;
}

/// `count` bytes of a repeating pattern.
fn pattern(out: []u8, seed: u8) []const u8 {
    for (out, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast((index * 7 + seed) % 26));
    return out;
}

fn heapUnits() !void {
    var heap: VH.Heap = .{};
    try check(!heap.enabled(), @src());
    try expectError(error.InvalidParameterValue, heap.bind(unit_heap[1..], 1024), @src());
    try heap.bind(&unit_heap, 1024);
    try check(heap.enabled() and !heap.holdsValues(), @src());
    // Bump allocation, then a full heap.
    const a = heap.alloc(1000) orelse return error.ValueHeapContractFailed;
    const b = heap.alloc(1000) orelse return error.ValueHeapContractFailed;
    const c = heap.alloc(1000) orelse return error.ValueHeapContractFailed;
    try check(heap.alloc(2000) == null, @src());
    try check(heap.alloc(1025) == null, @src());
    try check(heap.contains(a.ptr) and heap.contains(c.ptr) and !heap.contains(unit_heap[0..].ptr), @src());
    @memset(a, 'a');
    @memset(b, 'b');
    @memset(c, 'c');
    // Blocks of the current epoch survive a sweep even when unmarked.
    heap.sweep();
    try check(heap.stats().used_blocks == 3, @src());
    // A later epoch: only marked blocks survive; neighbours coalesce.
    heap.advance();
    heap.mark(b);
    heap.sweep();
    try check(heap.stats().used_blocks == 1 and b[999] == 'b', @src());
    // Bump allocation first (the freed tail), then the free lists.
    const d = heap.alloc(1000) orelse return error.ValueHeapContractFailed;
    try check(@intFromPtr(d.ptr) == @intFromPtr(c.ptr), @src());
    _ = heap.alloc(1000) orelse return error.ValueHeapContractFailed;
    const reused = heap.alloc(1000) orelse return error.ValueHeapContractFailed;
    try check(@intFromPtr(reused.ptr) == @intFromPtr(a.ptr), @src());
    try check(heap.alloc(16) == null, @src());
    // The free tail returned to the bump region.
    heap.advance();
    heap.sweep();
    try check(heap.stats().used_blocks == 0 and heap.stats().high == 0, @src());
    // A reservation is contiguous and carved without failing.
    try check(heap.reserve(VH.unitsFor(600).? + VH.unitsFor(700).?), @src());
    const e = heap.takeReserved(600) orelse return error.ValueHeapContractFailed;
    const f = heap.takeReserved(700) orelse return error.ValueHeapContractFailed;
    try check(heap.takeReserved(1) == null, @src());
    try check(@intFromPtr(f.ptr) > @intFromPtr(e.ptr), @src());
    heap.release();
    try check(heap.stats().used_blocks == 2, @src());
    // A reservation larger than the heap fails cleanly.
    try check(!heap.reserve(1 << 20), @src());
}

fn unboundDatabase() !void {
    // Without value memory: a long literal is TextCapacity, as before.
    try run(&plain, "CREATE TABLE t (id INT PRIMARY KEY, body TEXT)");
    var long: [64]u8 = undefined;
    const source = try std.fmt.bufPrint(&statement, "INSERT INTO t VALUES (1, '{s}')", .{pattern(&long, 1)});
    try expectError(error.TextCapacity, plain.execute(source, &result), @src());
    try run(&plain, "INSERT INTO t VALUES (2, 'short')");
    try check(try integer(&plain, "SELECT count(*) FROM t") == 1, @src());
}

fn storedText() !void {
    try logged("CREATE TABLE docs (id INT PRIMARY KEY, body TEXT, note VARCHAR(5000), data JSONB, raw BYTEA, js JSON)");
    // A raw literal (points into the statement text until stored).
    var long: [3000]u8 = undefined;
    const body = pattern(&long, 3);
    try logged(try std.fmt.bufPrint(&statement, "INSERT INTO docs (id, body, note) VALUES (1, '{s}', '{s}')", .{ body, body[0..1000] }));
    try run(&db, "SELECT body, note, length(body), length(note) FROM docs WHERE id = 1");
    try check(result.row_count == 1, @src());
    try check(std.mem.eql(u8, try text(&result.row(0)[0]), body), @src());
    try check(std.mem.eql(u8, try text(&result.row(0)[1]), body[0..1000]), @src());
    try check(result.row(0)[2].integer == 3000 and result.row(0)[3].integer == 1000, @src());
    try check(db.valueHeapStats().used_blocks == 2, @src());
    // Doubled quotes and E'' escapes decode into statement scratch.
    var quoted: [2200]u8 = undefined;
    @memset(&quoted, 'q');
    for (0..100) |index| {
        quoted[index * 20] = '\'';
        quoted[index * 20 + 1] = '\'';
    }
    try logged(try std.fmt.bufPrint(&statement, "INSERT INTO docs (id, body) VALUES (2, '{s}'), (3, E'{s}\\n')", .{ &quoted, body[0..500] }));
    try run(&db, "SELECT length(body), position('''' in body), substr(body, 20, 3) FROM docs WHERE id = 2");
    try check(result.row(0)[0].integer == 2100 and result.row(0)[1].integer == 1, @src());
    try check(std.mem.eql(u8, try text(&result.row(0)[2]), "'qq"), @src());
    try run(&db, "SELECT length(body), right(body, 1) = chr(10) FROM docs WHERE id = 3");
    try check(result.row(0)[0].integer == 501 and result.row(0)[1].boolean, @src());
    // Comparisons, LIKE and equality against a long literal.
    try check(try integer(&db, try std.fmt.bufPrint(&statement, "SELECT id FROM docs WHERE body = '{s}'", .{body})) == 1, @src());
    try check(try integer(&db, "SELECT count(*) FROM docs WHERE body LIKE 'dkry%'") == 2, @src());
    try check(try integer(&db, "SELECT count(*) FROM docs WHERE body > note") == 1, @src());
    // varchar(n) checks the length of an out-of-line value (22001).
    var too_long: [5001]u8 = undefined;
    try expectError(error.StringDataRightTruncation, db.execute(try std.fmt.bufPrint(&statement, "INSERT INTO docs (id, note) VALUES (9, '{s}')", .{pattern(&too_long, 5)}), &result), @src());
    // UPDATE of another column shares the stored value (no new block).
    const before = db.valueHeapStats().used_blocks;
    try logged("UPDATE docs SET note = 'short' WHERE id = 1");
    try check(db.valueHeapStats().used_blocks == before, @src());
    try run(&db, "SELECT body FROM docs WHERE id = 1");
    try check(std.mem.eql(u8, try text(&result.row(0)[0]), body), @src());
    // UPDATE of the long column stores the new value.
    try logged("UPDATE docs SET body = body || 'xyz' WHERE id = 3");
    try run(&db, "SELECT length(body), right(body, 4) FROM docs WHERE id = 3");
    try check(result.row(0)[0].integer == 504, @src());
    try check(std.mem.eql(u8, try text(&result.row(0)[1]), "\nxyz"), @src());
}

/// A canonical (PostgreSQL output form) JSON document of about `target`
/// bytes: {"items": [{"id": 0, "name": "item-0..."}, ...], "total": N}.
fn jsonDocument(out: []u8, target: usize) ![]const u8 {
    var at: usize = 0;
    const head = "{\"items\": [";
    @memcpy(out[0..head.len], head);
    at = head.len;
    var index: usize = 0;
    while (at < target) : (index += 1) {
        const item = try std.fmt.bufPrint(out[at..], "{s}{{\"id\": {d}, \"name\": \"item-{d}-abcdefghijklmnopqrstuvwxyz\"}}", .{ if (index == 0) "" else ", ", index, index });
        at += item.len;
    }
    const tail = try std.fmt.bufPrint(out[at..], "], \"total\": {d}}}", .{index});
    at += tail.len;
    return out[0..at];
}

fn storedJson() !void {
    // A 1 MB jsonb document round-trips exactly (canonical output form).
    const doc = try jsonDocument(&document, 1_000_000);
    try check(doc.len > 1_000_000, @src());
    try logged(try std.fmt.bufPrint(&statement, "INSERT INTO docs (id, data, js) VALUES (10, '{s}', '{s}')", .{ doc, doc }));
    for ([_]*DB{ &db, &replica }) |target| {
        try run(target, "SELECT data, js, jsonb_typeof(data), data->'total', data #>> '{items,5,name}' FROM docs WHERE id = 10");
        try check(result.row_count == 1, @src());
        try check(std.mem.eql(u8, try text(&result.row(0)[0]), doc), @src());
        try check(std.mem.eql(u8, try text(&result.row(0)[1]), doc), @src());
        try check(std.mem.eql(u8, try text(&result.row(0)[2]), "object"), @src());
        try check(std.mem.eql(u8, try text(&result.row(0)[4]), "item-5-abcdefghijklmnopqrstuvwxyz"), @src());
        try check(try integer(target, "SELECT count(*) FROM docs WHERE data @> '{\"items\": [{\"id\": 17}]}'") == 1, @src());
    }
}

fn storedBytea() !void {
    // A bytea literal of 40000 hex digits is 20000 bytes out of line.
    var raw: [20000]u8 = undefined;
    for (&raw, 0..) |*byte, index| byte.* = @truncate(index * 31 + 7);
    var hex: [40002]u8 = undefined;
    hex[0] = '\\';
    hex[1] = 'x';
    const digits = "0123456789abcdef";
    for (raw, 0..) |byte, index| {
        hex[2 + index * 2] = digits[byte >> 4];
        hex[3 + index * 2] = digits[byte & 15];
    }
    try logged(try std.fmt.bufPrint(&statement, "INSERT INTO docs (id, raw) VALUES (20, '{s}')", .{&hex}));
    for ([_]*DB{ &db, &replica }) |target| {
        // (length(bytea) is not an engine function yet; the outputs show the bytes.)
        try run(target, "SELECT raw, raw || '\\x0102'::bytea, raw || ''::bytea = raw FROM docs WHERE id = 20");
        try check(std.mem.eql(u8, try text(&result.row(0)[0]), &hex), @src());
        const longer = try text(&result.row(0)[1]);
        try check(longer.len == hex.len + 4 and std.mem.eql(u8, longer[0..hex.len], &hex) and std.mem.eql(u8, longer[hex.len..], "0102"), @src());
        try check(result.row(0)[2].boolean, @src());
    }
    try check(try integer(&db, try std.fmt.bufPrint(&statement, "SELECT id FROM docs WHERE raw = '{s}'::bytea", .{&hex})) == 20, @src());
}

fn indexes() !void {
    var long: [3000]u8 = undefined;
    const body = pattern(&long, 3);
    // A hash index over out-of-line text; a prefix expression index.
    try logged("CREATE INDEX docs_body_hash ON docs USING hash (body)");
    try logged("CREATE INDEX docs_body_prefix ON docs (left(body, 16))");
    for ([_]*DB{ &db, &replica }) |target| {
        try check(try integer(target, try std.fmt.bufPrint(&statement, "SELECT id FROM docs WHERE body = '{s}'", .{body})) == 1, @src());
        try check(try integer(target, "SELECT count(*) FROM docs WHERE left(body, 16) = 'dkryfmtahovcjqxe'") == 2, @src());
    }
    // An ordered index entry over btree's 2704-byte limit is 54000, as on
    // PostgreSQL for this incompressible 3200-byte value (PostgreSQL also
    // accepts long keys that pglz compresses; keys here are uncompressed).
    var random: [3200]u8 = undefined;
    var seed: u32 = 12345;
    for (&random) |*byte| {
        seed = (seed *% 1103515245 +% 12345) & 0x7fffffff;
        byte.* = 'a' + @as(u8, @intCast((seed >> 16) % 26));
    }
    try logged(try std.fmt.bufPrint(&statement, "INSERT INTO docs (id, body) VALUES (60, '{s}')", .{&random}));
    try check(try integer(&db, "SELECT length(body) FROM docs WHERE id = 60") == 3200, @src());
    try expectError(error.IndexCapacity, db.execute("CREATE INDEX docs_body_btree ON docs (body)", &result), @src());
    try logged("DELETE FROM docs WHERE id = 60");
    try logged("INSERT INTO docs (id, body) VALUES (30, repeat('k', 50))");
    try check(try integer(&db, "SELECT id FROM docs WHERE body = repeat('k', 50)") == 30, @src());
}

fn computed() !void {
    // repeat, ||, upper, string_agg, json_agg and ->> build out of line.
    try check(try integer(&db, "SELECT length(repeat('ab', 300000))") == 600000, @src());
    try check(try integer(&db, "SELECT length(upper(repeat('ab', 1000)) || lower('XY'))") == 2002, @src());
    try run(&db, "SELECT right(upper(repeat('ab', 1000)), 3), left(replace(repeat('ab', 1000), 'b', 'cd'), 5), length(lpad('x', 5000, 'yz'))");
    try check(std.mem.eql(u8, try text(&result.row(0)[0]), "BAB"), @src());
    try check(std.mem.eql(u8, try text(&result.row(0)[1]), "acdac"), @src());
    try check(result.row(0)[2].integer == 5000, @src());
    try logged("CREATE TABLE items (id INT PRIMARY KEY, name TEXT)");
    var at: usize = 0;
    at += (try std.fmt.bufPrint(statement[at..], "INSERT INTO items VALUES ", .{})).len;
    for (0..60) |index| at += (try std.fmt.bufPrint(statement[at..], "{s}({d}, 'name-{d}-abcdefghijklmnopqrstuvwxyz')", .{ if (index == 0) "" else ", ", index, index })).len;
    try logged(statement[0..at]);
    try run(&db, "SELECT length(string_agg(name, ',' ORDER BY id)), length(json_agg(name ORDER BY id)::text), jsonb_array_length(jsonb_agg(name)), string_agg(name, ',' ORDER BY id) FROM items");
    try check(result.row(0)[0].integer > 2000 and result.row(0)[1].integer > 2000 and result.row(0)[2].integer == 60, @src());
    try check(std.mem.startsWith(u8, try text(&result.row(0)[3]), "name-0-abcdefghijklmnopqrstuvwxyz,name-1-"), @src());
    // A computed value is stored out of line like a literal.
    try logged("INSERT INTO docs (id, body, data) SELECT 40, string_agg(name, ';' ORDER BY id), jsonb_agg(name ORDER BY id) FROM items");
    for ([_]*DB{ &db, &replica }) |target| {
        try run(target, "SELECT length(body), data->>59, jsonb_array_length(data) FROM docs WHERE id = 40");
        try check(result.row(0)[0].integer > 2000, @src());
        try check(std.mem.eql(u8, try text(&result.row(0)[1]), "name-59-abcdefghijklmnopqrstuvwxyz"), @src());
        try check(result.row(0)[2].integer == 60, @src());
    }
    // One value beyond the bound per-value limit (2 MB here) is 54000.
    try expectError(error.ProgramLimitExceeded, db.execute("SELECT repeat('x', 3000000)", &result), @src());
    try run(&db, "SELECT 1");
    // A SQL transition function's state longer than a cell stays out of
    // line like a built-in's (create_aggregate's aggfns).
    try run(&db, "CREATE FUNCTION grow(anyarray, anyelement) RETURNS anyarray AS 'SELECT array_append($1, $2)' LANGUAGE sql");
    try run(&db, "CREATE AGGREGATE grown (anyelement) (sfunc = grow, stype = anyarray, initcond = '{}')");
    try run(&db, "SELECT grown(id ORDER BY id), length(grown(id ORDER BY id)::text) FROM items");
    try check(std.mem.startsWith(u8, try text(&result.row(0)[0]), "{0,1,2,3,4,5,6,7,8,9,10,11,"), @src());
    try check(result.row(0)[1].integer == 171, @src());
    try run(&db, "DROP AGGREGATE grown(anyelement)");
    try run(&db, "DROP FUNCTION grow(anyarray, anyelement)");
    // SEARCH DEPTH FIRST's sequence (a record[]) longer than a cell stays
    // out of line across the recursion (with.sql's search + cycle graph).
    try run(&db, "WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3) SEARCH DEPTH FIRST BY n SET seq SELECT seq FROM t WHERE n = 3");
    try check(result.row_count == 1, @src());
    try check(std.mem.eql(u8, try text(&result.row(0)[0]), "{(1),(2),(3)}"), @src());
}

fn reclamation() !void {
    // Insert and delete far more than the heap holds: collections reclaim.
    try logged("CREATE TABLE churn (id INT PRIMARY KEY, v TEXT)");
    const before = db.valueHeapStats().collections;
    for (0..80) |round| {
        try logged(try std.fmt.bufPrint(&statement, "INSERT INTO churn VALUES ({d}, repeat('{c}', 200000))", .{ round, @as(u8, 'a' + @as(u8, @intCast(round % 26))) }));
        try logged(try std.fmt.bufPrint(&statement, "DELETE FROM churn WHERE id = {d}", .{round}));
    }
    try check(db.valueHeapStats().collections > before, @src());
    try check(try integer(&db, "SELECT count(*) FROM churn") == 0, @src());
    // Live data beyond the heap is 53200; the statement rolls back.
    var inserted: usize = 0;
    while (inserted < 100) : (inserted += 1) {
        db.execute(try std.fmt.bufPrint(&statement, "INSERT INTO churn VALUES ({d}, repeat('z', 1000000))", .{1000 + inserted}), &result) catch |err| {
            try check(err == error.ValueHeapCapacity, @src());
            break;
        };
    }
    try check(inserted > 2 and inserted < 9, @src());
    try check(try integer(&db, "SELECT count(*) FROM churn") == @as(i64, @intCast(inserted)), @src());
    try run(&db, "DELETE FROM churn");
    try run(&db, "INSERT INTO churn VALUES (1, repeat('y', 1000000))");
    try check(try integer(&db, "SELECT length(v) FROM churn WHERE id = 1") == 1000000, @src());
    try run(&db, "DELETE FROM churn");
    // Earlier documents survived every collection.
    try run(&db, "SELECT data FROM docs WHERE id = 10");
    try check(std.mem.eql(u8, try text(&result.row(0)[0]), try jsonDocument(&document, 1_000_000)), @src());
}

var fresh: DB = .{};
var fresh_heap: [4 << 20]u8 align(16) = undefined;
var side: DB = .{};
var side_heap: [1 << 20]u8 align(16) = undefined;
var side_scratch: [1 << 20]u8 align(16) = undefined;
var create_record: [8192]u8 = undefined;
var create_used: usize = 0;
var crafted: [64 << 10]u8 = undefined;

fn changeRecords() !void {
    // Small values keep their value tags: no tag 51 for an inline value.
    try logged("INSERT INTO docs (id, body) VALUES (50, 'short')");
    try check(std.mem.indexOf(u8, record[0..record_used], &[_]u8{ 51, 3 }) == null, @src());
    // A primary of its own, so the records name only its table.
    try side.bindValueMemory(&side_heap, &side_scratch, 1 << 20);
    var used: usize = 0;
    try side.executeChanges("CREATE TABLE t (id INT PRIMARY KEY, body TEXT)", &result, &create_record, &used, null, null);
    create_used = used;
    used = 0;
    var long: [5000]u8 = undefined;
    try side.executeChanges(try std.fmt.bufPrint(&statement, "INSERT INTO t VALUES (51, '{s}')", .{pattern(&long, 9)}), &result, &crafted, &used, null, null);
    const crafted_len = used;
    const marker = std.mem.indexOf(u8, crafted[0..crafted_len], &[_]u8{ 51, 3, 0x88, 0x13, 0, 0 }) orelse return error.ValueHeapContractFailed;
    // A database without value memory refuses the record (capacity).
    try fresh.applyChangeRecord(create_record[0..create_used], &scratch);
    try expectError(error.ChangeRecordConflict, fresh.applyChangeRecord(crafted[0..crafted_len], &scratch), @src());
    try fresh.bindValueMemory(&fresh_heap, &.{}, 1 << 20);
    // Malformed tag-51 values are InvalidChangeRecord before anything applies.
    crafted[marker + 1] = 99;
    try expectError(error.InvalidChangeRecord, fresh.applyChangeRecord(crafted[0..crafted_len], &scratch), @src());
    crafted[marker + 1] = 3;
    crafted[marker + 5] = 0x7f;
    try expectError(error.InvalidChangeRecord, fresh.applyChangeRecord(crafted[0..crafted_len], &scratch), @src());
    crafted[marker + 5] = 0;
    crafted[marker + 1] = 11;
    try expectError(error.InvalidChangeRecord, fresh.applyChangeRecord(crafted[0..crafted_len], &scratch), @src());
    crafted[marker + 1] = 3;
    try check(fresh.valueHeapStats().used_blocks == 0, @src());
    try fresh.applyChangeRecord(crafted[0..crafted_len], &scratch);
    try check(try integer(&fresh, "SELECT length(body) FROM t WHERE id = 51") == 5000, @src());
    try check(fresh.valueHeapStats().used_blocks == 1, @src());
}

/// Ranges and multiranges longer than a cell (round 18, types lane;
/// multirangetypes.sql's textrange of 200 bytes and its numeric
/// multirange): built out of line, stored in the value heap, logged as
/// tags 22 / 40 and replayed. Outputs as PostgreSQL 18.7 prints them.
fn storedRanges() !void {
    const a = "1000000000000000000000000001.5";
    const b = "2000000000000000000000000002.5";
    const c = "5000000000000000000000000005.5";
    const d = "6000000000000000000000000006.5";
    try logged("CREATE TABLE ranges (id INT PRIMARY KEY, r numrange, m nummultirange)");
    try logged("INSERT INTO ranges VALUES (1, numrange(" ++ a ++ ", " ++ d ++ "), '{[" ++ c ++ "," ++ d ++ "], [" ++ a ++ "," ++ b ++ "]}')");
    for ([_]*DB{ &db, &replica }) |target| {
        try run(target, "SELECT r, m, nummultirange(r), upper(r) FROM ranges WHERE id = 1");
        try check(result.row_count == 1, @src());
        try check(std.mem.eql(u8, try text(&result.row(0)[0]), "[" ++ a ++ "," ++ d ++ ")"), @src());
        try check(std.mem.eql(u8, try text(&result.row(0)[1]), "{[" ++ a ++ "," ++ b ++ "],[" ++ c ++ "," ++ d ++ "]}"), @src());
        try check(std.mem.eql(u8, try text(&result.row(0)[2]), "{[" ++ a ++ "," ++ d ++ ")}"), @src());
        try check(std.mem.eql(u8, try text(&result.row(0)[3]), d), @src());
        try run(target, "SELECT unnest(m) FROM ranges WHERE id = 1");
        try check(result.row_count == 2, @src());
        try check(std.mem.eql(u8, try text(&result.row(0)[0]), "[" ++ a ++ "," ++ b ++ "]"), @src());
        try check(std.mem.eql(u8, try text(&result.row(1)[0]), "[" ++ c ++ "," ++ d ++ "]"), @src());
    }
    // The constructor merges overlapping ranges (multirange_constructor2).
    try run(&db, "SELECT nummultirange(numrange(" ++ c ++ ", " ++ d ++ "), numrange(" ++ a ++ ", " ++ b ++ "), numrange(" ++ b ++ ", " ++ c ++ "))");
    try check(std.mem.eql(u8, try text(&result.row(0)[0]), "{[" ++ a ++ "," ++ d ++ ")}"), @src());
    try logged("UPDATE ranges SET m = '{[" ++ a ++ "," ++ b ++ "), [" ++ b ++ "," ++ c ++ "], (" ++ c ++ "," ++ d ++ "]}'");
    try run(&replica, "SELECT m FROM ranges");
    try check(std.mem.eql(u8, try text(&result.row(0)[0]), "{[" ++ a ++ "," ++ d ++ "]}"), @src());
    // multirangetypes.sql: one range of more than 65535 encoded bytes.
    try logged("DELETE FROM ranges");
    try logged("INSERT INTO ranges VALUES (2, NULL, '{[1e1000, 2e1000], [-9e131071, 9e131071]}'::nummultirange)");
    for ([_]*DB{ &db, &replica }) |target| {
        try run(target, "SELECT upper(m) = 9e131071 AND lower(m) = -9e131071 AND m @> 1e1000 AND m = nummultirange('[-9e131071, 9e131071]'), length(m::text) FROM ranges");
        try check(result.row(0)[0].boolean, @src());
        try check(result.row(0)[1].integer == 2 * 131072 + 6, @src());
        // Text output reads back.
        try run(target, "SELECT m::text::nummultirange = m, numrange(lower(m), 1)::text::numrange = numrange(lower(m), 1) FROM ranges");
        try check(result.row(0)[0].boolean and result.row(0)[1].boolean, @src());
        // array_out of numbers longer than one element's buffer.
        try run(target, "SELECT length(ARRAY[upper(m), lower(m), 1]::text), length(numrange(lower(m), 1)::text) FROM ranges");
        try check(result.row(0)[0].integer == 2 * 131072 + 6, @src());
        try check(result.row(0)[1].integer == 131072 + 5, @src());
    }
    try logged("DROP TABLE ranges");
}

/// numeric_out of 1e1000.
const ten_to_1000 = "1" ++ "0" ** 1000;

fn expectText(target: *DB, source: []const u8, expected: []const u8, src: std.builtin.SourceLocation) !void {
    try run(target, source);
    const actual = if (result.row_count == 1) try text(&result.row(0)[0]) else "(no single row)";
    if (!std.mem.eql(u8, actual, expected)) std.debug.print("{s}\n  expected {s}\n  got {s}\n", .{ source, expected, actual });
    try check(std.mem.eql(u8, actual, expected), src);
}

/// jsonb and jsonpath numbers beyond NUMERIC's inline coefficient
/// (round 20, types lane; jsonb.sql, jsonb_jsonpath.sql): stored, logged,
/// replayed, compared and computed with as PostgreSQL's numeric does.
fn longNumbers() !void {
    try expectText(&db, "SELECT '1e100'::jsonb", "1" ++ "0" ** 100, @src());
    try expectText(&db, "SELECT '1.3e100'::jsonb", "13" ++ "0" ** 99, @src());
    try expectText(&db, "SELECT '[1, -1e1000, 1e-200, \"a\"]'::jsonb", "[1, -" ++ ten_to_1000 ++ ", 0." ++ "0" ** 199 ++ "1, \"a\"]", @src());
    try expectText(&db, "SELECT ('{\"a\": 1e1000}'::jsonb)->>'a'", ten_to_1000, @src());
    try expectText(&db, "SELECT ('1e1000'::jsonb)::numeric = 1e1000", "t", @src());
    try expectText(&db, "SELECT to_jsonb(1e1000::numeric) = '10e999'::jsonb", "t", @src());
    try expectText(&db, "SELECT jsonb_build_array(1e1000::numeric, 2)", "[" ++ ten_to_1000 ++ ", 2]", @src());
    try expectText(&db, "SELECT '1e1000'::jsonb > '9e999'::jsonb AND '1e1000'::jsonb > '5'::jsonb AND '-1e1000'::jsonb < '5'::jsonb", "t", @src());
    try expectText(&db, "SELECT '{\"a\": [1e1000, 2]}'::jsonb @> '{\"a\": [1e1000]}'", "t", @src());
    try expectText(&db, "SELECT length('1e131071'::jsonb::text)", "131072", @src());
    try expectError(error.NumericValueOutOfRange, db.execute("SELECT '1e1000000'::jsonb", &result), @src());
    // jsonb_jsonpath.sql.
    try expectText(&db, "SELECT jsonb_path_query('1e1000', '$.decimal()')", ten_to_1000, @src());
    try expectText(&db, "SELECT jsonb_path_query('1e1000', '$.number()')", ten_to_1000, @src());
    try expectText(&db, "SELECT jsonb_path_query('\"1e1000\"', '$.number()')", ten_to_1000, @src());
    try expectText(&db, "SELECT jsonb_path_query('1e1000', '$.string()')", "\"" ++ ten_to_1000 ++ "\"", @src());
    for ([_][2][]const u8{ .{ "double", "double precision" }, .{ "bigint", "bigint" }, .{ "integer", "integer" }, .{ "boolean", "boolean" } }) |case| {
        const source = try std.fmt.bufPrint(&statement, "SELECT jsonb_path_query('1e1000', '$.{s}()')", .{case[0]});
        try expectError(error.NonNumericSqlJsonItem, db.execute(source, &result), @src());
        const wanted = try std.fmt.bufPrint(&document, "argument \"{s}\" of jsonpath item method .{s}() is invalid for type {s}", .{ ten_to_1000, case[0], case[1] });
        try check(std.mem.eql(u8, db.messages.text(.message), wanted), @src());
    }
    try expectText(&db, "SELECT jsonb_path_query('1e1000', '$ - 1e1000 + 7')", "7", @src());
    try expectText(&db, "SELECT jsonb_path_query('1e1000', '-$.abs()')", "-" ++ ten_to_1000, @src());
    try expectText(&db, "SELECT jsonb_path_query('[1, 1e1000]', '$[*] ? (@ > 9e999)')", ten_to_1000, @src());
    try expectText(&db, "SELECT '$.a == 1e100'::jsonpath", "($.\"a\" == 1" ++ "0" ** 100 ++ ")", @src());
    // Stored, replayed, grouped and joined by value.
    try logged("CREATE TABLE numbers (id INT PRIMARY KEY, j jsonb)");
    try logged("INSERT INTO numbers VALUES (1, '{\"n\": 1e1000}'), (2, '1e70'), (3, '{\"n\": 10e999}'), (4, '12')");
    for ([_]*DB{ &db, &replica }) |target| {
        try expectText(target, "SELECT j->>'n' FROM numbers WHERE id = 1", ten_to_1000, @src());
        try expectText(target, "SELECT j FROM numbers WHERE id = 2", "1" ++ "0" ** 70, @src());
        try expectText(target, "SELECT count(*) FROM (SELECT j FROM numbers GROUP BY j) g", "3", @src());
        try expectText(target, "SELECT count(*) FROM numbers a JOIN numbers b ON a.j = b.j", "6", @src());
    }
    try logged("DROP TABLE numbers");
}

var copy_result: DB.Result = .{};
var tiny: [256]u8 = undefined;

fn copiesAndResults() !void {
    // A logical copy owns its values in its own heap.
    try copy.bindValueMemory(&copy_heap, &copy_scratch, 2 << 20);
    try copy.copyFromInto(&db);
    try run(&db, "UPDATE docs SET body = 'replaced' WHERE id = 1");
    db.collectValues();
    var long: [3000]u8 = undefined;
    try check(try integer(&copy, try std.fmt.bufPrint(&statement, "SELECT id FROM docs WHERE body = '{s}'", .{pattern(&long, 3)})) == 1, @src());
    try check(copy.valueHeapStats().used_blocks > 0, @src());
    // A result whose value bytes cannot hold a value is 54000.
    copy_result.bindValueMemory(&tiny);
    try expectError(error.WorkspaceCapacity, copy.execute("SELECT body FROM docs WHERE id = 2", &copy_result), @src());
    try copy.execute("SELECT id FROM docs WHERE id = 2", &copy_result);
    try check(copy_result.row(0)[0].integer == 2, @src());
    // Rebinding while values live is refused.
    try expectError(error.InvalidParameterValue, db.bindValueMemory(&heap_bytes, &value_scratch, 1 << 20), @src());
}

const Image = struct {
    bytes: [4 << 20]u8 = undefined,
    used: usize = 0,

    pub fn appendAll(self: *Image, bytes: []const u8) !void {
        if (bytes.len > self.bytes.len - self.used) return error.ImageFixtureCapacity;
        @memcpy(self.bytes[self.used..][0..bytes.len], bytes);
        self.used += bytes.len;
    }

    pub fn length(self: *const Image) !u64 {
        return self.used;
    }

    pub fn readAt(self: *const Image, offset: u64, bytes: []u8) !usize {
        if (offset >= self.used) return 0;
        const start: usize = @intCast(offset);
        const count = @min(bytes.len, self.used - start);
        @memcpy(bytes[0..count], self.bytes[start..][0..count]);
        return count;
    }
};

var image: Image = .{};
var restored: DB = .{};
var restored_heap: [8 << 20]u8 align(16) = undefined;

fn checkpointImage() !void {
    // A checkpoint image carries tag-51 values and restores them exactly
    // (images hold tables without secondary indexes: the side primary).
    var hex: [4000]u8 = undefined;
    for (&hex, 0..) |*digit, index| digit.* = "0123456789abcdef"[(index * 7) % 16];
    const doc = try jsonDocument(&document, 300_000);
    try side.execute("CREATE TABLE img (id INT PRIMARY KEY, data JSONB, raw BYTEA)", &result);
    try side.execute(try std.fmt.bufPrint(&statement, "INSERT INTO img VALUES (1, '{s}', '\\x{s}')", .{ doc, &hex }), &result);
    try DB.BaseSnapshot.write(&side, &image, &record);
    try restored.bindValueMemory(&restored_heap, &.{}, 2 << 20);
    try DB.BaseSnapshot.restore(&restored, &image, side.csn, &record, &scratch);
    try run(&restored, "SELECT data, raw FROM img WHERE id = 1");
    try check(std.mem.eql(u8, try text(&result.row(0)[0]), doc), @src());
    try check(std.mem.eql(u8, (try text(&result.row(0)[1]))[2..], &hex), @src());
    try check(try integer(&restored, "SELECT length(body) FROM t WHERE id = 51") == 5000, @src());
    try check(restored.valueHeapStats().used_blocks == 3, @src());
}

var reader: DB.ReadContext = .{};
var reader_scratch: [1 << 20]u8 align(16) = undefined;
var reader_result: DB.Result = .{};
var reader_values: [1 << 20]u8 = undefined;

/// Detached reads (ReadContext) build computed out-of-line values in their
/// own statement value region once bound, as statements do (B12 wave 7
/// integration); stored values read back through the database's heap.
fn detachedReads() !void {
    try run(&db, "CREATE TABLE dr (id INT PRIMARY KEY, t TEXT)");
    try run(&db, "INSERT INTO dr VALUES (1, repeat('d', 1000))");
    reader_result.bindValueMemory(&reader_values);
    try reader.prepare(&db, "SELECT length(t) FROM dr", .{ .csn = db.csn });
    try reader.run(&reader_result);
    try check(reader_result.row_count == 1 and reader_result.row(0)[0].integer == 1000, @src());
    reader.bindValueMemory(&reader_scratch, 1 << 20);
    try reader.prepare(&db, "SELECT length(t || 'a'), upper(t) = repeat('D', 1000) FROM dr", .{ .csn = db.csn });
    try reader.run(&reader_result);
    try check(reader_result.row(0)[0].integer == 1001 and reader_result.row(0)[1].boolean, @src());
    try reader.prepare(&db, "SELECT t || 'a' FROM dr", .{ .csn = db.csn });
    try reader.run(&reader_result);
    const long = try text(&reader_result.row(0)[0]);
    try check(long.len == 1001 and long[1000] == 'a', @src());
    // A second run reuses the region from its start.
    try reader.run(&reader_result);
    try check((try text(&reader_result.row(0)[0])).len == 1001, @src());
    try run(&db, "DROP TABLE dr");
}

/// Both databases give `expected` for the query.
fn both(source: []const u8, expected: []const u8, src: std.builtin.SourceLocation) !void {
    try expectText(&db, source, expected, src);
    try expectText(&replica, source, expected, src);
}

/// Long values inside arrays and records (round 21, values lane): element
/// lengths past 16 bits, casts of a long record to a composite type, and
/// both replayed.
fn compositeValues() !void {
    try logged("CREATE TYPE lc AS (a INT, b TEXT)");
    try logged("CREATE TABLE cv (id INT PRIMARY KEY, c lc, ca lc[], ta TEXT[])");
    try logged("INSERT INTO cv VALUES (1, ROW(7, repeat('x', 200000)), ARRAY[ROW(1, repeat('y', 100000))::lc, ROW(2, 'z')::lc], ARRAY[repeat('w', 70000), 'v'])");
    try both("SELECT length((c).b) || ',' || (c).a FROM cv", "200000,7", @src());
    try both("SELECT length((ca[1]).b) || ',' || (ca[2]).b || ',' || array_length(ca, 1) FROM cv", "100000,z,2", @src());
    try both("SELECT length(ta[1]) || ',' || ta[2] FROM cv", "70000,v", @src());
    // The boundary itself, and the texts around it.
    try both("SELECT string_agg(length((ARRAY[repeat('q', n), 'end'])[1]) || (ARRAY[repeat('q', n), 'end'])[2], ',' ORDER BY n) FROM (VALUES (65534), (65535), (65536)) v(n)", "65534end,65535end,65536end", @src());
    // record_in and record_out of a long field.
    try logged(try std.fmt.bufPrint(&statement, "INSERT INTO cv VALUES (2, '(8,{s})', NULL, NULL)", .{pattern(document[0..5000], 3)}));
    try both("SELECT length((c).b) || ',' || length(c::text) FROM cv WHERE id = 2", "5000,5004", @src());
    // Assignment to one field keeps the other.
    try logged("UPDATE cv SET c.a = 9 WHERE id = 2");
    try both("SELECT (c).a || ',' || length((c).b) FROM cv WHERE id = 2", "9,5000", @src());
    // FieldStore inside an array of composites (arrays.sql).
    try logged("UPDATE cv SET ca[2].b = repeat('f', 400) WHERE id = 1");
    try both("SELECT length((ca[1]).b) || ',' || length((ca[2]).b) || ',' || (ca[2]).a FROM cv WHERE id = 1", "100000,400,2", @src());
    try both("SELECT length(string_agg((u).b, '')) FROM (SELECT unnest(ca) u FROM cv WHERE id = 1) s", "100400", @src());
    try both("SELECT row_to_json(r)->>'f1' = '1' AND length(row_to_json(r)->>'f2') = 300 FROM (SELECT ROW(1, repeat('j', 300)) r) s", "t", @src());
    try logged("DROP TABLE cv");
    try logged("DROP TYPE lc");
    // A value over 1 MiB, alone and as a composite's field (rowtypes.out 168).
    try logged("CREATE TYPE fullname AS (first TEXT, last TEXT)");
    try logged("CREATE TABLE people (fn fullname, bd DATE)");
    try logged("INSERT INTO people VALUES ('(Joe,Blow)', '1984-01-10')");
    try logged("CREATE TABLE pp (f1 TEXT)");
    try logged("INSERT INTO pp VALUES (repeat('abcdefghijkl', 100000))");
    try logged("INSERT INTO people SELECT ('Jim', f1)::fullname, DATE '2026-01-01' FROM pp");
    try both("SELECT string_agg((fn).first || ',' || substr((fn).last, 1, 20) || ',' || length((fn).last), ';' ORDER BY (fn).first) FROM people", "Jim,abcdefghijklabcdefgh,1200000;Joe,Blow,4", @src());
    try logged("UPDATE people SET fn.first = 'Jack'");
    try both("SELECT string_agg((fn).first || ',' || substr((fn).last, 1, 20) || ',' || length((fn).last), ';' ORDER BY length((fn).last)) FROM people", "Jack,Blow,4;Jack,abcdefghijklabcdefgh,1200000", @src());
    try logged("DROP TABLE people");
    try logged("DROP TABLE pp");
    try logged("DROP TYPE fullname");
}

/// ALTER TABLE ... ADD COLUMN with a long default fills the rows, in the
/// change record too (fast_default.sql).
fn longDefaults() !void {
    try logged("CREATE TABLE ld (id INT PRIMARY KEY)");
    try logged("INSERT INTO ld VALUES (1), (2)");
    try logged("ALTER TABLE ld ADD COLUMN b TEXT DEFAULT repeat('d', 3000)");
    try both("SELECT string_agg(length(b)::text, ',') FROM ld", "3000,3000", @src());
    try logged("INSERT INTO ld VALUES (3)");
    // Two long fills in one statement, and collections after it.
    try logged("ALTER TABLE ld ADD COLUMN c TEXT DEFAULT repeat('e', 90000), ADD COLUMN d TEXT DEFAULT repeat('f', 700)");
    _ = db.vacuum();
    try run(&db, "SELECT repeat('n', 50000)");
    _ = db.vacuum();
    try both("SELECT bool_and(b = repeat('d', 3000) AND c = repeat('e', 90000) AND d = repeat('f', 700)) FROM ld", "t", @src());
    try logged("CREATE TABLE le (id INT)");
    try logged("ALTER TABLE le ADD COLUMN b TEXT DEFAULT repeat('g', 3000)");
    try logged("INSERT INTO le VALUES (1)");
    try both("SELECT length(b) FROM le", "3000", @src());
    try logged("DROP TABLE le");
    try logged("DROP TABLE ld");
}

/// Definition texts past the inline size (round 22, limits lane): CHECK
/// and DEFAULT expressions, index expressions and predicates live in the
/// value heap while their table does. They are enforced, renamed,
/// replayed and copied as short ones are (temp.out 123, indexing.out 1748).
fn longDefinitions() !void {
    var digits: [60_000]u8 = undefined;
    var used: usize = 0;
    for (1..10001) |n| used += (try std.fmt.bufPrint(digits[used..], "{s}{d}", .{ if (n == 1) "" else ",", n })).len;
    const list = digits[0..used];
    // The suite's own statements: a CHECK over ~2 KB, made by EXECUTE.
    try logged("CREATE TABLE lt (col TEXT CHECK (col < 'x'))");
    try logged("DROP TABLE lt");
    try logged(
        \\do $$
        \\begin
        \\  execute format($cmd$
        \\    CREATE TABLE lt (col text CHECK (col < %L))
        \\  $cmd$,
        \\    (SELECT string_agg(g.i::text || ':' || random()::text, '|')
        \\     FROM generate_series(1, 100) g(i)));
        \\end$$
    );
    try both("SELECT count(*) FROM lt", "0", @src());
    db.collectValues();
    try logged("INSERT INTO lt VALUES ('0')");
    try expectError(error.CheckViolation, db.execute("INSERT INTO lt VALUES ('2')", &result), @src());
    try logged("ALTER TABLE lt RENAME COLUMN col TO other");
    try logged("ALTER TABLE lt ADD COLUMN extra TEXT DEFAULT 'e'");
    db.collectValues();
    replica.collectValues();
    try logged("INSERT INTO lt VALUES ('01')");
    try expectError(error.CheckViolation, db.execute("INSERT INTO lt VALUES ('2')", &result), @src());
    try both("SELECT string_agg(other || extra, ',') FROM lt", "0e,01e", @src());
    try logged("DROP TABLE lt");
    // An index over a call whose array literal takes 48 KB (test_pg_index_toast_func).
    try logged("create table it (a int)");
    try logged("create or replace function itf (a int, b int[]) returns bool as $$ select true $$ language sql immutable");
    try logged(try std.fmt.bufPrint(&statement, "create index concurrently iti on it (itf(a, '{{{s}}}'))", .{list}));
    try logged("reindex index concurrently iti");
    try logged("drop index concurrently iti");
    try logged(try std.fmt.bufPrint(&statement, "create index iti on it (itf(a, '{{{s}}}'))", .{list}));
    try logged("reindex index iti");
    try logged("INSERT INTO it VALUES (1)");
    db.collectValues();
    replica.collectValues();
    try both("SELECT length(pg_get_indexdef('iti'::regclass)) > 48000", "t", @src());
    try logged("drop index iti");
    try logged("drop function itf");
    try logged("drop table it");
    // DEFAULT, predicate and expression texts over the inline size.
    try logged("CREATE TABLE ix (a TEXT DEFAULT substr('aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 1, 5), b INT)");
    try logged("CREATE UNIQUE INDEX ixu ON ix ((a || 'bbbb' || 'cccc' || 'dddd')) WHERE a <> 'eeee' AND a IS NOT NULL");
    try logged("INSERT INTO ix (b) VALUES (1)");
    db.collectValues();
    try logged("ALTER TABLE ix RENAME COLUMN a TO long_name");
    try expectError(error.PrimaryKeyViolation, db.execute("INSERT INTO ix (b) VALUES (2)", &result), @src());
    try both("SELECT length(long_name) FROM ix", "5", @src());
    try both("SELECT pg_get_indexdef('ixu'::regclass)", "CREATE UNIQUE INDEX ixu ON public.ix USING btree (((((long_name || 'bbbb'::text) || 'cccc'::text) || 'dddd'::text))) WHERE ((long_name <> 'eeee'::text) AND (long_name IS NOT NULL))", @src());
    // The copy owns its texts.
    try copy.copyFromInto(&db);
    try logged("DROP TABLE ix");
    db.collectValues();
    try run(&db, "SELECT repeat('n', 50000)");
    try expectError(error.PrimaryKeyViolation, copy.execute("INSERT INTO ix (b) VALUES (2)", &result), @src());
}

/// Long values in routines: variables that outlive later statements, SQL
/// function results, RETURN QUERY, CALL outputs and long loops.
fn routineValues() !void {
    try logged("CREATE TABLE rv (id INT PRIMARY KEY, t TEXT)");
    try logged(
        \\DO $$DECLARE a TEXT; b TEXT; r RECORD; n INT;
        \\BEGIN
        \\  SELECT repeat('a', 900) INTO a;
        \\  b := format('%s-%s', a, repeat('b', 900));
        \\  SELECT 5 AS k, repeat('c', 900) AS v INTO r;
        \\  FOR i IN 1..20 LOOP SELECT length(repeat('z', 5000)) INTO n; END LOOP;
        \\  INSERT INTO rv VALUES (1, a), (2, b), (3, r.v);
        \\END$$
    );
    try both("SELECT bool_and(t = CASE id WHEN 1 THEN repeat('a', 900) WHEN 2 THEN repeat('a', 900) || '-' || repeat('b', 900) ELSE repeat('c', 900) END) FROM rv", "t", @src());
    // 200 turns of 100 kB do not fit the 8 MB region at once.
    try logged("CREATE FUNCTION lp(n INT) RETURNS INT LANGUAGE plpgsql AS $$DECLARE s TEXT := ''; k INT := 0; BEGIN FOR i IN 1..n LOOP s := repeat('l', 100000); k := k + length(s); END LOOP; RETURN k; END$$");
    try both("SELECT lp(200)", "20000000", @src());
    // A variable kept across the loop's reclaimed values.
    try logged("CREATE FUNCTION kp() RETURNS BOOLEAN LANGUAGE plpgsql AS $$DECLARE k TEXT := repeat('k', 5000); s TEXT; BEGIN FOR i IN 1..200 LOOP s := repeat('m', 100000); END LOOP; RETURN k = repeat('k', 5000) AND s = repeat('m', 100000); END$$");
    try both("SELECT kp()", "t", @src());
    // A query loop's rows, and a handler, across the same reclaiming.
    try logged("CREATE FUNCTION fq() RETURNS BOOLEAN LANGUAGE plpgsql AS $$DECLARE r RECORD; s TEXT; o BOOLEAN := true; k TEXT := repeat('k', 5000); BEGIN FOR r IN SELECT i, repeat(chr(96 + i), 300) AS v FROM generate_series(1, 10) i LOOP FOR j IN 1..30 LOOP s := repeat('m', 100000); END LOOP; BEGIN s := 'x'; RAISE EXCEPTION 'no'; EXCEPTION WHEN OTHERS THEN o := o AND SQLERRM = 'no'; END; o := o AND r.v = repeat(chr(96 + r.i), 300); END LOOP; RETURN o AND k = repeat('k', 5000); END$$");
    try both("SELECT fq()", "t", @src());
    try logged("CREATE FUNCTION fe() RETURNS TEXT LANGUAGE plpgsql AS $$DECLARE x TEXT; o TEXT := ''; BEGIN FOREACH x IN ARRAY ARRAY[repeat('1', 300), repeat('2', 400)] LOOP o := o || x; END LOOP; RETURN o; END$$");
    try both("SELECT fe() = repeat('1', 300) || repeat('2', 400)", "t", @src());
    try logged("CREATE FUNCTION sf(n INT) RETURNS TEXT LANGUAGE sql AS $$SELECT repeat('s', n)$$");
    try both("SELECT length(sf(4000)) + length(sf(6000))", "10000", @src());
    try logged("CREATE FUNCTION rq() RETURNS SETOF TEXT LANGUAGE plpgsql AS $$BEGIN RETURN QUERY SELECT t FROM rv ORDER BY id; RETURN NEXT repeat('n', 500); END$$");
    try both("SELECT string_agg(length(x)::text, ',') FROM rq() x", "900,1801,900,500", @src());
    try logged("CREATE PROCEDURE po(INOUT v TEXT) LANGUAGE plpgsql AS $$BEGIN v := v || repeat('o', 800); END$$");
    try run(&db, "CALL po('p')");
    const out = try text(&result.row(0)[0]);
    try check(out.len == 801 and out[0] == 'p' and out[800] == 'o', @src());
    for ([_][]const u8{ "DROP FUNCTION lp(INT)", "DROP FUNCTION kp()", "DROP FUNCTION fq()", "DROP FUNCTION fe()", "DROP FUNCTION sf(INT)", "DROP FUNCTION rq()", "DROP PROCEDURE po(TEXT)", "DROP TABLE rv" }) |source| try logged(source);
}

/// COPY fires triggers whose functions build long values (copy.sql's
/// progress row as jsonb).
fn copyTrigger() !void {
    try logged("CREATE TABLE cs (id INT, t TEXT)");
    try logged("CREATE TABLE cl (n INT, j TEXT)");
    try logged("CREATE FUNCTION ct() RETURNS TRIGGER LANGUAGE plpgsql AS $$DECLARE r RECORD; BEGIN IF TG_LEVEL = 'ROW' THEN NEW.t := NEW.t || repeat('+', 600); RETURN NEW; END IF; WITH d AS (SELECT count(*) AS n, repeat('r', 700) AS pad FROM cs) SELECT INTO r (to_jsonb(d)) AS value FROM d; INSERT INTO cl VALUES ((r.value->>'n')::int, r.value::text); RETURN NULL; END$$");
    try logged("CREATE TRIGGER cr BEFORE INSERT ON cs FOR EACH ROW EXECUTE FUNCTION ct()");
    try logged("CREATE TRIGGER ca AFTER INSERT ON cs FOR EACH STATEMENT EXECUTE FUNCTION ct()");
    const source = "COPY cs FROM STDIN";
    const slot = try db.begin();
    db.copyStorage(&result);
    _ = try db.copyBegin(slot, source, false);
    for ([_][]const u8{ "1", "2" }) |id| {
        var row: DB.Row = .{};
        try db.copyBuild(slot, source, &.{ id, "x" }, &row);
        try db.copyInsert(slot, &row);
    }
    try check(try db.copyEnd(slot) == 2, @src());
    try replica.applyChangeRecord(try db.prepareCommit(slot, &record), &scratch);
    db.publishCommit(slot);
    try both("SELECT bool_and(t = 'x' || repeat('+', 600)) FROM cs", "t", @src());
    try both("SELECT n || ',' || (j::jsonb->>'pad' = repeat('r', 700)) FROM cl", "2,true", @src());
    for ([_][]const u8{ "DROP TABLE cs", "DROP TABLE cl", "DROP FUNCTION ct()" }) |drop| try logged(drop);
}

/// CREATE / DROP FOREIGN TABLE over a wrapper without a handler.
fn refusedSaying(source: []const u8, expected: anyerror, message: []const u8, src: std.builtin.SourceLocation) !void {
    try expectError(expected, db.execute(source, &result), src);
    if (!std.mem.eql(u8, db.messages.text(.message), message)) std.debug.print("message: {s}\n", .{db.messages.text(.message)});
    try check(std.mem.eql(u8, db.messages.text(.message), message), src);
}

fn foreignTables() !void {
    try logged("CREATE FOREIGN DATA WRAPPER fw");
    try logged("CREATE SERVER fs FOREIGN DATA WRAPPER fw");
    try expectError(error.UndefinedObject, db.execute("CREATE FOREIGN TABLE ft (a INT) SERVER nosuch", &result), @src());
    try expectError(error.Syntax, db.execute("CREATE FOREIGN TABLE ft (a INT)", &result), @src());
    try expectError(error.UnsupportedStatement, db.execute("CREATE FOREIGN TABLE ft (a INT PRIMARY KEY) SERVER fs", &result), @src());
    try expectError(error.DuplicateObject, db.execute("CREATE FOREIGN TABLE ft (a INT) SERVER fs OPTIONS (x '1', x '2')", &result), @src());
    try logged("CREATE FOREIGN TABLE ft (a INT NOT NULL, b TEXT) SERVER fs OPTIONS (delimiter ',', \"be quoted\" 'it''s')");
    try logged("CREATE FOREIGN TABLE IF NOT EXISTS ft (a INT) SERVER fs");
    try both("SELECT c.relkind || ',' || s.srvname || ',' || f.ftoptions::text FROM pg_foreign_table f JOIN pg_class c ON c.oid = f.ftrelid JOIN pg_foreign_server s ON s.oid = f.ftserver", "f,fs,{\"delimiter=,\",\"be quoted=it's\"}", @src());
    try both("SELECT relfilenode::int + relam::int || coalesce(reloptions::text, '') FROM pg_class WHERE relname = 'ft'", "0", @src());
    // What the catalogs show of one (stats_ext.sql, foreign_data.sql).
    try logged("COMMENT ON FOREIGN TABLE ft IS 'remote'");
    try logged("CREATE STATISTICS fst ON a, b FROM ft");
    try both("SELECT obj_description('ft'::regclass) || ',' || (SELECT stxrelid::regclass::text FROM pg_statistic_ext) || ',' || (SELECT string_agg(conname || contype, ',') FROM pg_constraint WHERE conrelid = 'ft'::regclass)", "remote,ft,ft_a_not_nulln", @src());
    try both("SELECT table_type || ',' || is_insertable_into || ',' || (SELECT count(*) FROM information_schema.columns WHERE table_name = 'ft') FROM information_schema.tables WHERE table_name = 'ft'", "FOREIGN,NO,2", @src());
    try expectError(error.ObjectNotInPrerequisiteState, db.execute("ANALYZE ft", &result), @src());
    // GetFdwRoutineByServerId (55000), COPY FREEZE (0A000) and DROP TABLE.
    try expectError(error.ObjectNotInPrerequisiteState, db.execute("SELECT * FROM ft", &result), @src());
    try expectError(error.ObjectNotInPrerequisiteState, db.execute("INSERT INTO ft VALUES (1)", &result), @src());
    try expectError(error.ObjectNotInPrerequisiteState, db.execute("DELETE FROM ft", &result), @src());
    try expectError(error.WrongObjectType, db.execute("CREATE INDEX ON ft (a)", &result), @src());
    try expectError(error.WrongObjectType, db.execute("DROP TABLE ft", &result), @src());
    for ([_][]const u8{ "COPY ft (a) FROM STDIN (FREEZE)", "COPY ft (a) FROM STDIN" }, [_]anyerror{ error.UnsupportedStatement, error.ObjectNotInPrerequisiteState }) |source, expected| {
        const slot = try db.begin();
        db.copyStorage(&result);
        _ = try db.copyBegin(slot, source, false);
        var row: DB.Row = .{};
        try expectError(expected, db.copyBuild(slot, source, &.{"1"}, &row), @src());
        db.abort(slot);
    }
    // ALTER FOREIGN TABLE (foreign_data.sql, fast_default.sql).
    try logged("CREATE FOREIGN TABLE fa (c1 INT NOT NULL) SERVER fs OPTIONS (quote '~')");
    try logged("ALTER FOREIGN TABLE fa ADD COLUMN c8 INT DEFAULT 0, ADD COLUMN IF NOT EXISTS c1 INT");
    try check(result.command == .alter_foreign_table, @src());
    try logged("ALTER FOREIGN TABLE fa ALTER COLUMN c8 TYPE CHAR(10)");
    try both("SELECT string_agg(attname || ' ' || format_type(atttypid, atttypmod) || ' ' || atthasmissing::text, ',' ORDER BY attnum) FROM pg_attribute WHERE attrelid = 'fa'::regclass AND attnum > 0", "c1 integer false,c8 character(10) false", @src());
    try logged("ALTER FOREIGN TABLE fa ALTER c8 DROP DEFAULT, ALTER c1 DROP NOT NULL, ADD CONSTRAINT fa_c CHECK (c1 < 0)");
    try logged("ALTER FOREIGN TABLE fa ALTER c1 SET STATISTICS 100");
    try check(result.command == .alter_foreign_table, @src());
    try logged("ALTER FOREIGN TABLE fa ALTER c1 SET (n_distinct = 100)");
    try logged("ALTER FOREIGN TABLE fa RENAME COLUMN c1 TO c2");
    try logged("CREATE SCHEMA fsch");
    try logged("ALTER FOREIGN TABLE fa SET SCHEMA fsch");
    try logged("ALTER FOREIGN TABLE fsch.fa RENAME TO fb");
    try both("SELECT c.relkind || ',' || c.oid::regclass::text || ',' || relfilenode::text || ',' || ftoptions::text || ',' || (SELECT string_agg(attname || coalesce(attoptions::text, ''), ',' ORDER BY attnum) FROM pg_attribute WHERE attrelid = c.oid AND attnum > 0) || ',' || (SELECT string_agg(conname || contype, ',') FROM pg_constraint WHERE conrelid = c.oid) FROM pg_class c JOIN pg_foreign_table ON ftrelid = c.oid WHERE relname = 'fb'", "f,fsch.fb,0,{quote=~},c2{n_distinct=100},c8,fa_cc", @src());
    try logged("ALTER TABLE fsch.fb DROP COLUMN c8, DROP CONSTRAINT fa_c");
    try check(result.command == .alter_table, @src());
    try logged("ALTER FOREIGN TABLE IF EXISTS nosuch ADD COLUMN a INT");
    try check(result.command == .alter_foreign_table, @src());
    try logged("CREATE TABLE nf (a INT)");
    try refusedSaying("ALTER FOREIGN TABLE nf ADD COLUMN zz INT", error.WrongObjectType, "\"nf\" is not a foreign table", @src());
    try refusedSaying("ALTER FOREIGN TABLE fsch.fb ALTER COLUMN c2 TYPE CHAR(10) USING '0'", error.WrongObjectType, "\"fb\" is not a table", @src());
    try refusedSaying("ALTER FOREIGN TABLE fsch.fb ADD PRIMARY KEY (c2)", error.UnsupportedStatement, "primary key constraints are not supported on foreign tables", @src());
    try refusedSaying("ALTER FOREIGN TABLE fsch.fb ALTER CONSTRAINT fa_c DEFERRABLE", error.WrongObjectType, "ALTER action ALTER CONSTRAINT cannot be performed on relation \"fb\"", @src());
    try refusedSaying("ALTER FOREIGN TABLE fsch.fb SET UNLOGGED", error.WrongObjectType, "ALTER action SET UNLOGGED cannot be performed on relation \"fb\"", @src());
    try logged("DROP FOREIGN TABLE fsch.fb");
    try logged("DROP SCHEMA fsch");
    // The server's dependents: 2BP01, or dropped with CASCADE.
    try expectError(error.DependentObjects, db.execute("DROP SERVER fs", &result), @src());
    try expectError(error.DependentObjects, db.execute("DROP FOREIGN DATA WRAPPER fw", &result), @src());
    try logged("DROP FOREIGN TABLE ft");
    try both("SELECT count(*) FROM pg_foreign_table", "0", @src());
    try logged("CREATE FOREIGN TABLE f1 (a INT) SERVER fs");
    try logged("CREATE FOREIGN TABLE f2 (a INT) SERVER fs");
    try logged("DROP FOREIGN DATA WRAPPER fw CASCADE");
    try both("SELECT (SELECT count(*) FROM pg_class WHERE relkind = 'f') + (SELECT count(*) FROM pg_foreign_server)", "0", @src());
}

/// A result with no room for its long values names the limit and its option.
fn fullResult() !void {
    result.bindValueMemory(result_values[0..4096]);
    defer result.bindValueMemory(&result_values);
    const wanted = "the statement returns more than 4096 bytes at once in values longer than 32 bytes (the --max-value-bytes server option sizes both this and the longest value)";
    const source = "SELECT v.w FROM (VALUES (repeat('r', 100))) v(w), generate_series(1, 60) g";
    try refusedSaying(source, error.WorkspaceCapacity, wanted, @src());
    // Stored values are references until the result takes them.
    try run(&db, "CREATE TABLE fr (id INT PRIMARY KEY, w TEXT)");
    try run(&db, "INSERT INTO fr SELECT g, repeat('s', 100) FROM generate_series(1, 60) g");
    try refusedSaying("SELECT w FROM fr", error.WorkspaceCapacity, wanted, @src());
    try refusedSaying("SELECT a.w FROM fr a JOIN fr b ON b.id = a.id", error.WorkspaceCapacity, wanted, @src());
    try run(&db, "DROP TABLE fr");
    try run(&db, "SELECT v.w FROM (VALUES (repeat('r', 100))) v(w), generate_series(1, 30) g");
    try check(result.row_count == 30, @src());
}

pub fn main() !void {
    try heapUnits();
    try unboundDatabase();
    try db.bindValueMemory(&heap_bytes, &value_scratch, 2 << 20);
    try replica.bindValueMemory(&replica_heap, &replica_scratch, 2 << 20);
    result.bindValueMemory(&result_values);
    try storedText();
    try storedJson();
    try storedBytea();
    try indexes();
    try computed();
    try reclamation();
    try changeRecords();
    try copiesAndResults();
    try checkpointImage();
    try detachedReads();
    try fullResult();
    try storedRanges();
    try longNumbers();
    try compositeValues();
    try longDefaults();
    try longDefinitions();
    try routineValues();
    try copyTrigger();
    try foreignTables();
    std.debug.print("value-heap contract: {d} assertions passed\n", .{assertions});
}
