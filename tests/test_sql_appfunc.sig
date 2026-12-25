//! Host functions under SQLite's semantics (Database.setSqliteSemantics),
//! as an embedding SQLite C interface uses them: an application's array
//! helpers (WhatsApp's CF_ARRAY_COUNT / CF_ARRAY_INT_AT / CF_ARRAY_STR_AT
//! shape: an array named by an argument, its length bounding a recursive
//! WITH through LIMIT and its items read per row) in WhatsApp's own
//! statement shapes: a WITH inside a WITH entry feeding IN, WITH ...
//! INSERT ... ON CONFLICT DO UPDATE, DELETE ... WHERE EXISTS (WITH ...).
//! A host value's undecided type is text; SQLite's affinity reads it as a
//! number beside a number (compared, IN, stored). LIMIT f(?) is evaluated
//! once per execution, an item call once per row. The assertion counter
//! proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 16, .columns = 8, .rows_per_table = 64, .name_bytes = 32, .text_bytes = 512, .nulls_first_ascending = false, .integer_bits = 64, .transactions = 4, .sequences = 4, .expr_nodes = 768, .routines = 4, .triggers = 4, .routine_depth = 8, .nested_statements = 4, .work_rows = 256 });

var assertions: usize = 0;
var db: DB = .{};

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("appfunc contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.AppFuncContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
var query_values: [DB.Result.value_bytes]u8 = undefined;
var result_slot: DB.Result = .{};

fn render(result: *const DB.Result) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| {
        if (row != 0) {
            text_buffer[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                text_buffer[at] = '|';
                at += 1;
            }
            const cell = &result.row(row)[column];
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
            @memcpy(text_buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return text_buffer[0..at];
}

fn query(source: []const u8) !*DB.Result {
    const result = &result_slot;
    result.* = .{};
    result.bindValueMemory(&query_values);
    db.execute(source, result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return result;
}

fn run(source: []const u8) !void {
    _ = try query(source);
}

fn expect(source: []const u8, wanted: []const u8) !void {
    const got = try render(try query(source));
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn fails(source: []const u8, wanted: anyerror) !void {
    const result = &result_slot;
    result.* = .{};
    result.bindValueMemory(&query_values);
    if (db.execute(source, result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

// ---- the host: arrays named 'a:<n>' ------------------------------------------

const Id = enum(u16) { count, int_at, str_at };
const ints = [_][]const i64{ &.{ 2, 5, 7 }, &.{ 11, 12 }, &.{} };
const strs = [_][]const []const u8{ &.{ "d1", "d2", "d3" }, &.{"m1"}, &.{} };
var count_calls: usize = 0;
var item_calls: usize = 0;
var out_text: [64]u8 = undefined;

fn resolve(ptr: *anyopaque, name: []const u8, args: usize) ?sql.HostFunction {
    _ = ptr;
    if (std.ascii.eqlIgnoreCase(name, "cf_array_count") and args == 1) return .{ .id = @intFromEnum(Id.count) };
    if (std.ascii.eqlIgnoreCase(name, "cf_array_int_at") and args == 2) return .{ .id = @intFromEnum(Id.int_at) };
    if (std.ascii.eqlIgnoreCase(name, "cf_array_str_at") and args == 2) return .{ .id = @intFromEnum(Id.str_at) };
    return null;
}

fn arrayOf(arg: sql.HostValue) ?usize {
    const s = switch (arg) {
        .text => |t| t,
        else => return null,
    };
    if (!std.mem.startsWith(u8, s, "a:")) return null;
    const k = std.fmt.parseInt(usize, s[2..], 10) catch return null;
    return if (k < ints.len) k else null;
}

fn indexOf(arg: sql.HostValue) ?usize {
    return switch (arg) {
        .integer => |i| if (i >= 0) @intCast(i) else null,
        else => null,
    };
}

fn call(ptr: *anyopaque, id: u16, args: []const sql.HostValue, out: *sql.HostResult) sql.Error!void {
    _ = ptr;
    const k = arrayOf(args[0]) orelse {
        out.value = .null_value;
        return;
    };
    switch (@as(Id, @enumFromInt(id))) {
        .count => {
            count_calls += 1;
            out.value = .{ .integer = @intCast(ints[k].len) };
        },
        .int_at => {
            item_calls += 1;
            const i = indexOf(args[1]) orelse return;
            out.value = if (i < ints[k].len) .{ .integer = ints[k][i] } else .null_value;
        },
        .str_at => {
            item_calls += 1;
            const i = indexOf(args[1]) orelse return;
            if (i >= strs[k].len) return;
            @memcpy(out_text[0..strs[k][i].len], strs[k][i]);
            out.value = .{ .text = out_text[0..strs[k][i].len] };
        },
    }
}

fn step(ptr: *anyopaque, id: u16, state: *u64, args: []const sql.HostValue, out: *sql.HostResult) sql.Error!void {
    _ = .{ ptr, id, state, args, out };
    return error.UndefinedFunction;
}

fn final(ptr: *anyopaque, id: u16, state: *u64, out: *sql.HostResult) sql.Error!void {
    _ = .{ ptr, id, state, out };
    return error.UndefinedFunction;
}

var host_state: u8 = 0;
const hook: sql.HostFunctionHook = .{ .ptr = &host_state, .resolve = &resolve, .call = &call, .step = &step, .final = &final };

// ---- contracts --------------------------------------------------------------

const status_query =
    \\WITH status_notify_types (type) AS (WITH indexes (i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM indexes
    \\LIMIT CF_ARRAY_COUNT('a:0')), values_to_include (value) AS (SELECT CF_ARRAY_INT_AT('a:0', i) FROM indexes)
    \\SELECT value FROM values_to_include) SELECT row_id FROM status_notify WHERE sender_user_jid <> 'status_me'
    \\AND type IN (SELECT type FROM status_notify_types)
;

fn status() !void {
    try run("CREATE TABLE status_notify (row_id BIGINT PRIMARY KEY, sender_user_jid TEXT, type BIGINT)");
    try run("INSERT INTO status_notify VALUES (1, 'a', 2), (2, 'b', 3), (3, 'status_me', 5), (4, 'c', 7), (5, 'd', 5)");
    // PostgreSQL's rules: `indexes` is no relation.
    db.setSqliteSemantics(false);
    try fails(status_query ++ " ORDER BY row_id", error.TableNotFound);
    db.setSqliteSemantics(true);
    count_calls = 0;
    item_calls = 0;
    try expect(status_query ++ " ORDER BY row_id", "1;4;5");
    // LIMIT's count once; one item call per index row.
    try check(count_calls == 1);
    try check(item_calls == 3);
    try expect("WITH indexes (i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM indexes LIMIT CF_ARRAY_COUNT('a:2')), v (value) AS (SELECT CF_ARRAY_INT_AT('a:2', i) FROM indexes) SELECT count(*) FROM v", "0");
    try expect("WITH indexes (i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM indexes LIMIT CF_ARRAY_COUNT('a:0')), v (value) AS (SELECT CF_ARRAY_STR_AT('a:0', i) FROM indexes) SELECT value FROM v", "d1;d2;d3");
    // An item value compared with a number, in WHERE and arithmetic.
    try expect("SELECT row_id FROM status_notify WHERE type = CF_ARRAY_INT_AT('a:0', 2)", "4");
    try expect("SELECT CF_ARRAY_INT_AT('a:1', 0) + 1", "12");
}

fn devices() !void {
    try run("CREATE TABLE device (pk BIGINT PRIMARY KEY, user_jid TEXT, device_jid TEXT, version BIGINT, key_index BIGINT, UNIQUE (user_jid, device_jid))");
    const upsert =
        \\WITH indexes (i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM indexes LIMIT CF_ARRAY_COUNT('a:0')),
        \\devices (n, device_jid, version, key_index) AS (SELECT i, CF_ARRAY_STR_AT('a:0', i), CF_ARRAY_INT_AT('a:0', i), CF_ARRAY_INT_AT('a:1', i) FROM indexes)
        \\INSERT INTO device (pk, user_jid, device_jid, version, key_index) SELECT n + 1, 'u', device_jid, version, key_index FROM devices WHERE TRUE
        \\ON CONFLICT (user_jid, device_jid) DO UPDATE SET version = excluded.version + 100, key_index = excluded.key_index
    ;
    try run(upsert);
    try expect("SELECT pk, device_jid, version, key_index FROM device ORDER BY pk", "1|d1|2|11;2|d2|5|12;3|d3|7|NULL");
    try run(upsert);
    try expect("SELECT device_jid, version, key_index FROM device ORDER BY pk", "d1|102|11;d2|105|12;d3|107|NULL");
    try expect("SELECT sum(version) FROM device", "314");
}

fn deletes() !void {
    try run("CREATE TABLE assoc (id BIGINT PRIMARY KEY, stanza_id TEXT, chat_jid TEXT)");
    try run("INSERT INTO assoc VALUES (1, 'd1', 'c'), (2, 'd2', 'c'), (3, 'd9', 'c'), (4, 'd3', 'x')");
    try run(
        \\DELETE FROM assoc WHERE EXISTS (WITH stanza_idx (i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM stanza_idx
        \\LIMIT CF_ARRAY_COUNT('a:0')), pairs (stanza_id, chat_jid) AS (SELECT CF_ARRAY_STR_AT('a:0', i), 'c' FROM stanza_idx)
        \\SELECT 1 FROM pairs AS t WHERE t.stanza_id = assoc.stanza_id AND t.chat_jid = assoc.chat_jid)
    );
    try expect("SELECT id FROM assoc ORDER BY id", "3;4");
}

pub fn main() !void {
    db.setHostFunctions(&hook);
    try status();
    try devices();
    try deletes();
    std.debug.print("appfunc: {d} assertions\n", .{assertions});
}
