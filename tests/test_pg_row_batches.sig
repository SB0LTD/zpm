//! DataRow batches against the per-cell encoder: every response of a set of
//! simple and extended-protocol queries (text, binary and mixed result
//! formats; integers at their extremes, NULLs, text, dates, booleans,
//! numerics, timestamps, intervals, arrays, a nominal regclass column) must be
//! byte for byte the same with `pg.batch_rows` on and off.
const std = @import("std");
const sql = @import("sql");
const pg = @import("postgres");
const DB = sql.Database(.{ .tables = 4, .columns = 12, .rows_per_table = 600, .work_rows = 4096, .name_bytes = 64, .text_bytes = 64, .transactions = 4, .result_rows = 600 });
const Store = @import("db_store").Store(DB);
const Session = pg.Session(Store.Connection);

var store: Store = .{};
var response: [Session.responseCapacity()]u8 = undefined;
var batched: [Session.responseCapacity()]u8 = undefined;
var assertions: usize = 0;
var compared_bytes: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.RowBatchContractFailed;
}

fn message(session: *Session, connection: *Store.Connection, tag: u8, body: []const u8, out: []u8) ![]const u8 {
    var packet: [2048]u8 = undefined;
    packet[0] = tag;
    const length = body.len + 4;
    packet[1..5].* = .{ @truncate(length >> 24), @truncate(length >> 16), @truncate(length >> 8), @truncate(length) };
    @memcpy(packet[5..][0..body.len], body);
    const reply = try session.handle(connection, packet[0 .. length + 1], out);
    try check(reply.consumed == length + 1 and !reply.close and !reply.blocked);
    return out[0..reply.written];
}

/// The same message on two sessions, per-cell and batched: equal bytes.
fn same(sessions: *[2]Session, connections: *[2]Store.Connection, tag: u8, body: []const u8) !void {
    pg.batch_rows = false;
    const reference = try message(&sessions[0], &connections[0], tag, body, &response);
    pg.batch_rows = true;
    const fast = try message(&sessions[1], &connections[1], tag, body, &batched);
    if (!std.mem.eql(u8, reference, fast)) {
        std.debug.print("row batches differ ({c}): {s}\n", .{ tag, body });
        return error.RowBatchContractFailed;
    }
    compared_bytes += fast.len;
    try check(true);
}

fn query(sessions: *[2]Session, connections: *[2]Store.Connection, comptime source: []const u8) !void {
    try same(sessions, connections, 'Q', source ++ "\x00");
}

/// Parse, Bind with result formats, Describe, Execute, Sync.
fn extended(sessions: *[2]Session, connections: *[2]Store.Connection, comptime source: []const u8, comptime formats: []const u8) !void {
    try same(sessions, connections, 'P', "\x00" ++ source ++ "\x00\x00\x00");
    // portal "", statement "", no parameter formats, no parameters, result formats.
    var bind: [64]u8 = undefined;
    var at: usize = 0;
    for ("\x00\x00\x00\x00\x00\x00") |b| {
        bind[at] = b;
        at += 1;
    }
    bind[at] = 0;
    bind[at + 1] = @intCast(formats.len);
    at += 2;
    for (formats) |f| {
        bind[at] = 0;
        bind[at + 1] = f;
        at += 2;
    }
    try same(sessions, connections, 'B', bind[0..at]);
    try same(sessions, connections, 'D', "P\x00");
    try same(sessions, connections, 'E', "\x00\x00\x00\x00\x00");
    try same(sessions, connections, 'S', "");
}

pub fn main(init: std.process.Init) !void {
    var connections: [2]Store.Connection = .{ .{ .store = &store, .id = 1 }, .{ .store = &store, .id = 2 } };
    var sessions: [2]Session = .{ .{}, .{} };
    const startup = "\x00\x00\x00\x15\x00\x03\x00\x00user\x00ramsql\x00\x00";
    for (&sessions, &connections) |*session, *connection| {
        const initiated = try session.handle(connection, startup, &response);
        try check(initiated.consumed == startup.len and session.startup);
    }
    // One session creates the data; both read it.
    pg.batch_rows = true;
    _ = try message(&sessions[0], &connections[0], 'Q', "CREATE TABLE r(id INT PRIMARY KEY, a SMALLINT, b INT, c BIGINT, t TEXT, d DATE, f BOOLEAN, n NUMERIC, ts TIMESTAMP, iv INTERVAL, arr INT[])\x00", &response);
    _ = try message(&sessions[0], &connections[0], 'Q', "INSERT INTO r SELECT i, CASE WHEN i % 7 = 0 THEN NULL WHEN i = 1 THEN 32767 WHEN i = 2 THEN -32768 ELSE (i * 37 % 2001 - 1000)::smallint END, CASE WHEN i = 3 THEN 2147483647 WHEN i = 4 THEN -2147483648 WHEN i % 5 = 0 THEN NULL ELSE i * 7919 % 200001 - 100000 END, CASE WHEN i = 5 THEN 9223372036854775807 WHEN i = 6 THEN (-9223372036854775807 - 1) WHEN i % 11 = 0 THEN NULL ELSE i::bigint * 104729 - 50000000 END, CASE WHEN i % 13 = 0 THEN NULL WHEN i % 3 = 0 THEN '' ELSE 'row-' || i END, DATE '2024-12-01' + i % 400, i % 2 = 0, (i * 3.25)::numeric, TIMESTAMP '2025-01-01 00:00:00' + (i || ' minutes')::interval, (i || ' days')::interval, ARRAY[i, -i] FROM generate_series(1, 500) i\x00", &response);
    const shapes = [_][]const u8{
        "SELECT id, a, b, c FROM r",
        "SELECT * FROM r WHERE id < 40",
        "SELECT id, t, d, f FROM r WHERE id % 3 = 0",
        "SELECT a + b, c / 7, -c FROM r WHERE id < 100",
        "SELECT COUNT(*), SUM(b), MIN(c), MAX(a) FROM r",
        "SELECT 'r'::regclass, id FROM r WHERE id < 5",
        "SELECT id, n, ts, iv, arr FROM r WHERE id < 60",
        "SELECT NULL::int, 0, -1, 9223372036854775807, (-9223372036854775807 - 1)",
        "SELECT id FROM r WHERE b IS NULL",
        "SELECT f, COUNT(*) FROM r GROUP BY f",
    };
    inline for (shapes) |shape| {
        try query(&sessions, &connections, shape);
        try extended(&sessions, &connections, shape, "");
        try extended(&sessions, &connections, shape, "\x01");
        try extended(&sessions, &connections, shape, "\x00\x01\x00\x01");
    }
    var report: [160]u8 = undefined;
    const line = try std.fmt.bufPrint(&report, "{{\"suite\":\"pg-row-batches\",\"pass\":true,\"assertions\":{d},\"compared_bytes\":{d}}}\n", .{ assertions, compared_bytes });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}
