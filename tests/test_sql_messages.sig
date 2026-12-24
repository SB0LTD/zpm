//! Messages contract (conformance lane B11, wave 6): PostgreSQL clients see
//! PostgreSQL's own ErrorResponse and NoticeResponse fields: the primary
//! message, DETAIL, HINT, statement position, CONTEXT and the schema,
//! table, column, datatype and constraint names, and every notice of a
//! statement in order before its CommandComplete.
//!
//! The programs of sql_messages_oracle.sig were recorded from native
//! PostgreSQL 18.7 (tests/sql_conformance/record_messages.py) and run here
//! through the PostgreSQL wire session over store connections, one simple
//! Query per statement: the canonical head (message order, command tags,
//! every ErrorResponse / NoticeResponse field except the server's F, L and
//! R, in wire order, as bytes) and the rows must match. A program line may
//! limit the compared fields (`-- fields`) where ZPM cannot reproduce one
//! (a server process id, a heap tuple id). Direct sections check the
//! report API, field order and bounds (cut at UTF-8 boundaries, notice
//! queue capacity), client_min_messages, extended-protocol positions and
//! the MySQL / TDS sessions, which keep their codes.
const std = @import("std");
const sql = @import("sql");
const pg = @import("postgres");
const oracle = @import("sql_messages_oracle.sig");

const DB = sql.Database(.{ .tables = 16, .columns = 16, .rows_per_table = 64, .name_bytes = 63, .text_bytes = 512,
    .nulls_first_ascending = false, .integer_bits = 32, .expr_nodes = 2048, .work_rows = 256, .result_rows = 128,
    .relations = 8, .subqueries = 32, .ctes = 8, .schemas = 8, .transactions = 4, .predicates = 32, .sequences = 8,
    .routines = 32, .triggers = 16, .rules = 8, .catalog_objects = 128, .cursors = 8, .cursor_rows = 128,
    .table_indexes = 4, .table_constraints = 8 });
const Store = @import("db_store").Store(DB);
const Session = pg.Session(Store.Connection);

var assertions: usize = 0;
var mismatches: usize = 0;
var store: Store = .{};
var conns: [2]Store.Connection = undefined;
var wires: [2]Session = .{ .{}, .{} };
var output: [Session.responseCapacity()]u8 = undefined;
var packets: [2][16384]u8 = undefined;
var parked: [2]usize = .{ 0, 0 };
var head: [16384]u8 = undefined;
var head_len: usize = 0;
var rows_text: [65536]u8 = undefined;
var row_ends: [512]usize = undefined;
var row_count: usize = 0;
var used: [512]bool = undefined;
var wanted_buffer: [16384]u8 = undefined;
var got_buffer: [16384]u8 = undefined;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("messages contract failed at assertion {d}\n", .{assertions});
        return error.MessagesContractFailed;
    }
}

const Out = struct {
    buf: []u8,
    len: usize = 0,
    fn put(self: *Out, bytes: []const u8) !void {
        if (bytes.len > self.buf.len - self.len) return error.CanonicalCapacity;
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }
    fn byte(self: *Out, value: u8) !void {
        if (self.len == self.buf.len) return error.CanonicalCapacity;
        self.buf[self.len] = value;
        self.len += 1;
    }
    fn esc(self: *Out, bytes: []const u8) !void {
        const hex = "0123456789abcdef";
        for (bytes) |b| switch (b) {
            '\\', '|', ',', '/', ';', '#' => {
                try self.byte('\\');
                try self.byte(b);
            },
            else => if (b < 0x20 or b == 0x7f) {
                try self.put("\\x");
                try self.byte(hex[b >> 4]);
                try self.byte(hex[b & 15]);
            } else try self.byte(b),
        };
    }
};

fn be32(bytes: []const u8) u32 {
    return (@as(u32, bytes[0]) << 24) | (@as(u32, bytes[1]) << 16) | (@as(u32, bytes[2]) << 8) | bytes[3];
}

fn be16(bytes: []const u8) u16 {
    return (@as(u16, bytes[0]) << 8) | bytes[1];
}

fn put32(bytes: []u8, value: u32) void {
    bytes[0] = @truncate(value >> 24);
    bytes[1] = @truncate(value >> 16);
    bytes[2] = @truncate(value >> 8);
    bytes[3] = @truncate(value);
}

fn startup(session: usize) !void {
    const packet = &packets[session];
    var at: usize = 4;
    put32(packet[at..], 196608);
    at += 4;
    for ([_][]const u8{ "user", "ramsql", "database", "w6_messages_probe", "client_encoding", "UTF8", "TimeZone", "UTC" }) |item| {
        @memcpy(packet[at..][0..item.len], item);
        at += item.len;
        packet[at] = 0;
        at += 1;
    }
    packet[at] = 0;
    at += 1;
    put32(packet[0..4], @intCast(at));
    const reply = try wires[session].handle(&conns[session], packet[0..at], &output);
    if (reply.consumed != at or !wires[session].startup or reply.close) return error.StartupFailed;
}

/// Sends one simple Query; null when the statement waits for a lock.
fn query(session: usize, source: []const u8) !?[]const u8 {
    const packet = &packets[session];
    if (source.len + 6 > packet.len) return error.StatementTooLong;
    packet[0] = 'Q';
    @memcpy(packet[5..][0..source.len], source);
    packet[5 + source.len] = 0;
    const length = 4 + source.len + 1;
    put32(packet[1..5], @intCast(length));
    return deliver(session, 1 + length);
}

fn deliver(session: usize, length: usize) !?[]const u8 {
    const reply = try wires[session].handle(&conns[session], packets[session][0..length], &output);
    if (reply.blocked) {
        parked[session] = length;
        return null;
    }
    parked[session] = 0;
    if (reply.close) return error.ConnectionClosed;
    if (reply.consumed != length) return error.PartialFrame;
    return output[0..reply.written];
}

const Frame = struct { kind: u8, body: []const u8 };

fn nextFrame(bytes: []const u8, at: *usize) !?Frame {
    if (at.* == bytes.len) return null;
    if (bytes.len - at.* < 5) return error.TruncatedFrame;
    const length = be32(bytes[at.* + 1 ..][0..4]);
    if (length < 4 or length > bytes.len - at.* - 1) return error.TruncatedFrame;
    const frame: Frame = .{ .kind = bytes[at.*], .body = bytes[at.* + 5 .. at.* + 1 + length] };
    at.* += 1 + length;
    return frame;
}

fn zeroEnd(body: []const u8, from: usize) !usize {
    return std.mem.indexOfScalarPos(u8, body, from, 0) orelse error.MalformedFrame;
}

/// One reply's canonical head (record_messages.py) and rows. A
/// RowDescription right before an ErrorResponse is dropped on both sides.
fn canonical(bytes: []const u8) !void {
    var raw: Out = .{ .buf = &head };
    var rows: Out = .{ .buf = &rows_text };
    row_count = 0;
    var at: usize = 0;
    var status: u8 = 0;
    while (try nextFrame(bytes, &at)) |frame| {
        const body = frame.body;
        switch (frame.kind) {
            'T' => {
                if (raw.len != 0) try raw.byte(';');
                try raw.byte('T');
            },
            'D' => {
                if (row_count == row_ends.len) return error.CanonicalCapacity;
                var offset: usize = 2;
                for (0..be16(body[0..2])) |cell| {
                    if (cell != 0) try rows.byte('|');
                    const size: i32 = @bitCast(be32(body[offset..][0..4]));
                    offset += 4;
                    if (size < 0) {
                        try rows.put("\\N");
                    } else {
                        try rows.esc(body[offset..][0..@intCast(size)]);
                        offset += @intCast(size);
                    }
                }
                row_ends[row_count] = rows.len;
                row_count += 1;
            },
            'C' => {
                if (raw.len != 0) try raw.byte(';');
                try raw.put("C:");
                try raw.esc(body[0..try zeroEnd(body, 0)]);
            },
            'E', 'N' => {
                // PostgreSQL sends a query's RowDescription before running
                // it; ZPM runs first, so an execution error has none.
                if (frame.kind == 'E' and raw.len >= 1 and raw.buf[raw.len - 1] == 'T' and (raw.len == 1 or raw.buf[raw.len - 2] == ';'))
                    raw.len -= if (raw.len == 1) 1 else 2;
                if (raw.len != 0) try raw.byte(';');
                try raw.byte(frame.kind);
                try raw.byte(':');
                var offset: usize = 0;
                var first = true;
                while (offset < body.len and body[offset] != 0) {
                    const end = try zeroEnd(body, offset + 1);
                    const tag = body[offset];
                    if (tag != 'F' and tag != 'L' and tag != 'R') {
                        if (!first) try raw.byte(',');
                        first = false;
                        try raw.byte(tag);
                        try raw.esc(body[offset + 1 .. end]);
                    }
                    offset = end + 1;
                }
            },
            'I' => {
                if (raw.len != 0) try raw.byte(';');
                try raw.byte('I');
            },
            'Z' => {
                if (raw.len != 0) try raw.byte(';');
                try raw.put("Z:");
                try raw.byte(body[0]);
                status = body[0];
            },
            else => {},
        }
    }
    if (status == 0) return error.MissingReadyForQuery;
    head_len = raw.len;
}

/// `text` split at `separator` bytes that are not escaped.
fn nextPart(text: []const u8, at: *usize, separator: u8) ?[]const u8 {
    if (at.* > text.len) return null;
    const start = at.*;
    var index = start;
    while (index < text.len) : (index += 1) {
        if (text[index] == '\\') {
            index += 1;
            continue;
        }
        if (text[index] == separator) break;
    }
    at.* = index + 1;
    return text[start..@min(index, text.len)];
}

/// The head with only `fields` kept in its E / N frames (all when empty).
fn filtered(text: []const u8, fields: []const u8, buffer: []u8) ![]const u8 {
    if (fields.len == 0) return text;
    var out: Out = .{ .buf = buffer };
    var at: usize = 0;
    var first_frame = true;
    while (nextPart(text, &at, ';')) |frame| {
        if (!first_frame) try out.byte(';');
        first_frame = false;
        if (frame.len < 2 or (frame[0] != 'E' and frame[0] != 'N') or frame[1] != ':') {
            try out.put(frame);
            continue;
        }
        try out.put(frame[0..2]);
        var field_at: usize = 2;
        var first_field = true;
        while (nextPart(frame, &field_at, ',')) |item| {
            if (item.len == 0 or std.mem.indexOfScalar(u8, fields, item[0]) == null) continue;
            if (!first_field) try out.byte(',');
            first_field = false;
            try out.put(item);
        }
    }
    return out.buf[0..out.len];
}

fn row(index: usize) []const u8 {
    return rows_text[if (index == 0) 0 else row_ends[index - 1]..row_ends[index]];
}

fn rowsMatch(expected: []const []const u8) bool {
    if (expected.len != row_count) return false;
    @memset(used[0..row_count], false);
    outer: for (expected) |wanted| {
        for (0..row_count) |candidate| {
            if (!used[candidate] and std.mem.eql(u8, wanted, row(candidate))) {
                used[candidate] = true;
                continue :outer;
            }
        }
        return false;
    }
    return true;
}

/// The oracle head without a RowDescription right before an error.
fn withoutErrorDescription(text: []const u8, buffer: []u8) []const u8 {
    const marker = "T;E:";
    const at = std.mem.indexOf(u8, text, marker) orelse return text;
    if (at != 0 and text[at - 1] != ';') return text;
    @memcpy(buffer[0..at], text[0..at]);
    const rest = text[at + 2 ..];
    @memcpy(buffer[at..][0..rest.len], rest);
    return buffer[0 .. at + rest.len];
}

var stripped_buffer: [16384]u8 = undefined;

fn compare(program: []const u8, index: usize, statement: *const oracle.Statement) !void {
    const wanted = try filtered(withoutErrorDescription(statement.head, &stripped_buffer), statement.fields, &wanted_buffer);
    const got = try filtered(head[0..head_len], statement.fields, &got_buffer);
    const head_ok = std.mem.eql(u8, wanted, got);
    const rows_ok = rowsMatch(statement.rows);
    assertions += 2;
    if (head_ok and rows_ok) return;
    mismatches += 1;
    std.debug.print("{s} #{d}: {s}\n  wanted {s}", .{ program, index, statement.source, wanted });
    for (statement.rows) |item| std.debug.print(" [{s}]", .{item});
    std.debug.print("\n  got    {s}", .{got});
    for (0..row_count) |item| std.debug.print(" [{s}]", .{row(item)});
    std.debug.print("\n", .{});
}

fn runProgram(program: *const oracle.Program) !void {
    store = .{};
    for (&conns, 0..) |*conn, index| conn.* = .{ .store = &store, .id = index + 1 };
    wires = .{ .{}, .{} };
    parked = .{ 0, 0 };
    var started: [2]bool = .{ false, false };
    var waiting: [2]?usize = .{ null, null };
    for (program.statements, 0..) |*statement, index| {
        const session: usize = statement.session - 1;
        if (!started[session]) {
            try startup(session);
            started[session] = true;
        }
        switch (statement.mode) {
            .wait => {
                const bytes = (try query(session, statement.source)) orelse {
                    std.debug.print("{s} #{d}: {s} waits\n", .{ program.name, index, statement.source });
                    return error.UnexpectedWait;
                };
                try canonical(bytes);
                if (!statement.skip) try compare(program.name, index, statement);
            },
            .send => {
                if (try query(session, statement.source)) |bytes| {
                    // It did not wait: compare its reply now.
                    try canonical(bytes);
                    if (!statement.skip) try compare(program.name, index, statement);
                } else waiting[session] = index;
            },
            .collect => {
                const pending = waiting[session] orelse continue;
                waiting[session] = null;
                const bytes = (try deliver(session, parked[session])) orelse return error.StillWaiting;
                try canonical(bytes);
                if (!program.statements[pending].skip) try compare(program.name, pending, &program.statements[pending]);
            },
        }
    }
}

// ---- direct sections ----------------------------------------------------------

/// The field `tag` of the first ErrorResponse (or NoticeResponse) in `bytes`.
fn responseField(bytes: []const u8, kind: u8, tag: u8) ![]const u8 {
    var at: usize = 0;
    while (try nextFrame(bytes, &at)) |frame| {
        if (frame.kind != kind) continue;
        var offset: usize = 0;
        while (offset < frame.body.len and frame.body[offset] != 0) {
            const end = try zeroEnd(frame.body, offset + 1);
            if (frame.body[offset] == tag) return frame.body[offset + 1 .. end];
            offset = end + 1;
        }
        return "";
    }
    return error.MissingResponse;
}

fn frameCount(bytes: []const u8, kind: u8) !usize {
    var at: usize = 0;
    var count: usize = 0;
    while (try nextFrame(bytes, &at)) |frame| count += @intFromBool(frame.kind == kind);
    return count;
}

fn fresh() !void {
    store = .{};
    for (&conns, 0..) |*conn, index| conn.* = .{ .store = &store, .id = index + 1 };
    wires = .{ .{}, .{} };
    parked = .{ 0, 0 };
    try startup(0);
    try startup(1);
}

fn run(session: usize, source: []const u8) ![]const u8 {
    return (try query(session, source)) orelse error.UnexpectedWait;
}

/// lock_timeout, statement_timeout and the deadlock victim through the
/// wire (the store's clock drives the timers). Texts as native PostgreSQL
/// 18.7 sends them; its DETAIL (process ids) and CONTEXT (heap tuple id)
/// name things ZPM does not have.
fn timers() !void {
    try fresh();
    const ms: i64 = 1000000;
    _ = try run(0, "CREATE TABLE t (id int PRIMARY KEY, n int)");
    _ = try run(0, "INSERT INTO t VALUES (1, 0), (2, 0)");
    _ = try run(1, "SET lock_timeout = '200ms'");
    _ = try run(0, "BEGIN");
    _ = try run(0, "UPDATE t SET n = 1 WHERE id = 1");
    store.now_ns = 1000 * ms;
    try check((try query(1, "UPDATE t SET n = 2 WHERE id = 1")) == null);
    store.now_ns = 1200 * ms;
    var bytes = (try deliver(1, parked[1])) orelse return error.StillWaiting;
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'C'), "55P03"));
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'M'), "canceling statement due to lock timeout"));
    _ = try run(1, "RESET lock_timeout");
    _ = try run(1, "SET statement_timeout = 1000");
    try check((try query(1, "UPDATE t SET n = 3 WHERE id = 1")) == null);
    store.now_ns += 1000 * ms;
    bytes = (try deliver(1, parked[1])) orelse return error.StillWaiting;
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'C'), "57014"));
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'M'), "canceling statement due to statement timeout"));
    _ = try run(1, "SET statement_timeout = 0");
    _ = try run(0, "COMMIT");
    // The first waiter is the deadlock victim after deadlock_timeout.
    _ = try run(0, "BEGIN");
    _ = try run(1, "BEGIN");
    _ = try run(0, "UPDATE t SET n = 10 WHERE id = 1");
    _ = try run(1, "UPDATE t SET n = 20 WHERE id = 2");
    store.now_ns = 5000 * ms;
    try check((try query(0, "UPDATE t SET n = 11 WHERE id = 2")) == null);
    store.now_ns = 5300 * ms;
    try check((try query(1, "UPDATE t SET n = 21 WHERE id = 1")) == null);
    store.now_ns = 6000 * ms;
    bytes = (try deliver(0, parked[0])) orelse return error.StillWaiting;
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'C'), "40P01"));
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'M'), "deadlock detected"));
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'H'), "See server log for query details."));
    bytes = (try deliver(1, parked[1])) orelse return error.StillWaiting;
    try check((try frameCount(bytes, 'E')) == 0);
    _ = try run(0, "ROLLBACK");
    _ = try run(1, "ROLLBACK");
}

/// Notices past Config.notices (16 here) are dropped; the statement
/// completes and the first ones arrive in order.
fn noticeCapacity() !void {
    try fresh();
    const bytes = try run(0, "DO $$ DECLARE i int; BEGIN FOR i IN 1..40 LOOP RAISE NOTICE 'n%', i; END LOOP; END $$");
    try check((try frameCount(bytes, 'N')) == 40);
    try check((try frameCount(bytes, 'C')) == 1 and (try frameCount(bytes, 'E')) == 0);
    try check(std.mem.eql(u8, try responseField(bytes, 'N', 'M'), "n1"));
    // A notice longer than a text value (512 bytes here) is cut at a
    // UTF-8 boundary instead of failing the statement.
    const long = try run(0, "DO $$ BEGIN RAISE NOTICE 'xxx%', repeat('é', 255); END $$");
    const text = try responseField(long, 'N', 'M');
    try check(text.len == 511 and std.unicode.utf8ValidateSlice(text));
    try check((try frameCount(long, 'C')) == 1);
}

/// Releasing an advisory lock the session does not hold: false and
/// PostgreSQL's WARNING naming the lock mode, one per call.
fn advisoryUnlockWarnings() !void {
    try fresh();
    const bytes = try run(0, "SELECT pg_advisory_unlock(1), pg_advisory_unlock_shared(2)");
    try check((try frameCount(bytes, 'N')) == 2 and (try frameCount(bytes, 'E')) == 0);
    try check(std.mem.eql(u8, try responseField(bytes, 'N', 'M'), "you don't own a lock of type ExclusiveLock"));
    try check(std.mem.eql(u8, try responseField(bytes, 'N', 'V'), "WARNING"));
    const held = try run(0, "SELECT pg_advisory_lock(3), pg_advisory_unlock(3)");
    try check((try frameCount(held, 'N')) == 0);
}

/// A function's own SET client_min_messages holds for the call, in and
/// outside a transaction block, and after an error; an unknown level is
/// refused at CREATE (privileges.sql's terminate_nothrow).
fn functionMessages() !void {
    try fresh();
    var bytes = try run(0, "CREATE FUNCTION quiet(i int) RETURNS bool LANGUAGE plpgsql SECURITY DEFINER SET client_min_messages = error AS $$ BEGIN RAISE NOTICE 'inside'; RETURN 1 / i > 0; EXCEPTION WHEN OTHERS THEN RETURN false; END $$");
    try check((try frameCount(bytes, 'E')) == 0);
    _ = try run(0, "CREATE FUNCTION breaks() RETURNS int LANGUAGE plpgsql SET client_min_messages = error AS $$ BEGIN RAISE EXCEPTION 'stop'; END $$");
    _ = try run(0, "CREATE FUNCTION loud() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RAISE NOTICE 'outside'; RETURN 1; END $$");
    for ([_][]const u8{ "", "BEGIN", "" }) |begin| {
        if (begin.len != 0) _ = try run(0, begin);
        bytes = try run(0, "SELECT quiet(1), quiet(0)");
        try check((try frameCount(bytes, 'N')) == 0 and (try frameCount(bytes, 'E')) == 0 and (try frameCount(bytes, 'D')) == 1);
        bytes = try run(0, "SELECT quiet(1), loud()");
        try check((try frameCount(bytes, 'N')) == 1);
        if (begin.len != 0) _ = try run(0, "COMMIT");
        bytes = try run(0, "SELECT breaks()");
        try check(std.mem.eql(u8, try responseField(bytes, 'E', 'M'), "stop"));
        bytes = try run(0, "SELECT loud()");
        try check((try frameCount(bytes, 'N')) == 1);
    }
    bytes = try run(0, "CREATE FUNCTION bad() RETURNS int LANGUAGE sql SET client_min_messages = nosuch AS 'SELECT 1'");
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'C'), "22023"));
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'M'), "invalid value for parameter \"client_min_messages\": \"nosuch\""));
}

/// The report itself: fields cut at UTF-8 boundaries, appends, positions,
/// a SQLSTATE override and the cleared state.
fn reportBounds() !void {
    var bytes: [7]u8 = undefined;
    var report: sql.messages.Report = .{ .bytes = &bytes };
    _ = report.begin(error.PrimaryKeyViolation).message("{s}", .{"ééééé"}).state("23505").position(4);
    try check(std.mem.eql(u8, report.text(.message), "ééé"));
    try check(report.describes(error.PrimaryKeyViolation) and !report.describes(error.CheckViolation));
    try check(std.mem.eql(u8, report.sqlstate().?, "23505") and report.position == 5);
    report.append(.message, "x");
    try check(std.mem.eql(u8, report.text(.message), "éééx"));
    report.reset();
    try check(!report.describes(error.PrimaryKeyViolation) and report.text(.message).len == 0);
    var none: sql.messages.Report = .{};
    _ = none.begin(error.Syntax).message("dropped", .{}).detail("dropped", .{});
    try check(none.text(.message).len == 0 and none.text(.detail).len == 0);
    try check(sql.messages.characterPosition("SELECT 'ü', x", 13) == 13);
    try check(sql.messages.levenshtein("ab", "abc", 3) == 1 and sql.messages.levenshtein("kitten", "sitting", 3) == 3);
}

const Packet = struct {
    bytes: [4096]u8 = undefined,
    len: usize = 5,
    fn init(tag: u8) Packet {
        var p: Packet = .{};
        p.bytes[0] = tag;
        return p;
    }
    fn string(self: *Packet, text: []const u8) void {
        @memcpy(self.bytes[self.len..][0..text.len], text);
        self.bytes[self.len + text.len] = 0;
        self.len += text.len + 1;
    }
    fn number16(self: *Packet, value: u16) void {
        self.bytes[self.len] = @truncate(value >> 8);
        self.bytes[self.len + 1] = @truncate(value);
        self.len += 2;
    }
    fn number32(self: *Packet, value: u32) void {
        put32(self.bytes[self.len..], value);
        self.len += 4;
    }
    fn finish(self: *Packet) []const u8 {
        put32(self.bytes[1..5], @intCast(self.len - 1));
        return self.bytes[0..self.len];
    }
};

fn extendedReply(source: []const u8) ![]const u8 {
    var parse: Packet = .init('P');
    parse.string("");
    parse.string(source);
    parse.number16(0);
    var bind: Packet = .init('B');
    bind.string("");
    bind.string("");
    bind.number16(0);
    bind.number16(0);
    bind.number16(0);
    var execute: Packet = .init('E');
    execute.string("");
    execute.number32(0);
    var sync: Packet = .init('S');
    var total: usize = 0;
    for ([_]*Packet{ &parse, &bind, &execute, &sync }) |packet| {
        const frame = packet.finish();
        @memcpy(packets[0][total..][0..frame.len], frame);
        total += frame.len;
    }
    var consumed: usize = 0;
    var written: usize = 0;
    while (consumed < total) {
        const reply = try wires[0].handle(&conns[0], packets[0][consumed..total], &output);
        if (reply.consumed == 0) return error.PartialFrame;
        if (reply.written > extended_out.len - written) return error.CanonicalCapacity;
        @memcpy(extended_out[written..][0..reply.written], output[0..reply.written]);
        consumed += reply.consumed;
        written += reply.written;
    }
    return extended_out[0..written];
}

var extended_out: [16384]u8 = undefined;

/// Extended protocol (Parse, Bind, Execute, Sync): an error's position
/// counts in the statement text (native 18.7: `SELEC 1` P1, `  SELECT
/// nope` P10) and the error precedes ReadyForQuery.
fn extendedPositions() !void {
    try fresh();
    var bytes = try extendedReply("SELEC 1");
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'C'), "42601"));
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'M'), "syntax error at or near \"SELEC\""));
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'P'), "1"));
    try check((try frameCount(bytes, 'Z')) == 1);
    bytes = try extendedReply("  SELECT nope");
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'C'), "42703"));
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'M'), "column \"nope\" does not exist"));
    try check(std.mem.eql(u8, try responseField(bytes, 'E', 'P'), "10"));
}

/// Near lane (round 11): error positions PostgreSQL reports. The ORDER BY
/// column error comes before the GROUP BY one (transformSelectStmt's
/// order), a boolean literal locates EXECUTE's coercion error, and a
/// regtype name's grammar error is located in the type string.
fn nearPositions() !void {
    try fresh();
    _ = try run(0, "CREATE TABLE tmt (a int, b int)");
    var bytes = try run(0, "SELECT count(*) FROM tmt x, tmt y WHERE x.a = y.a GROUP BY b ORDER BY b");
    try check(std.mem.eql(u8, try nearField(bytes, 'M'), "column reference \"b\" is ambiguous"));
    try check(std.mem.eql(u8, try nearField(bytes, 'P'), "71"));
    bytes = try run(0, "SELECT count(x.a) FROM tmt x, tmt y WHERE x.a = y.a GROUP BY b/2 ORDER BY b/2");
    try check(std.mem.eql(u8, try nearField(bytes, 'P'), "75"));
    _ = try run(0, "PREPARE q3(smallint, float8) AS SELECT $1, $2");
    bytes = try run(0, "EXECUTE q3(5::smallint, false)");
    try check(std.mem.eql(u8, try nearField(bytes, 'M'), "parameter $2 of type boolean cannot be coerced to the expected type double precision"));
    try check(std.mem.eql(u8, try nearField(bytes, 'P'), "25"));
    bytes = try run(0, "SELECT * FROM pg_input_error_info('incorrect type name syntax', 'regtype')");
    try check(std.mem.eql(u8, try nearField(bytes, 'C'), "42601"));
    try check(std.mem.eql(u8, try nearField(bytes, 'M'), "syntax error at or near \"type\""));
    try check(std.mem.eql(u8, try nearField(bytes, 'P'), "11"));
    try check(std.mem.eql(u8, try nearField(bytes, 'W'), "invalid type name \"incorrect type name syntax\""));
}

/// An ErrorResponse field of a near-lane statement (the reply printed
/// when it has none).
fn nearField(bytes: []const u8, tag: u8) ![]const u8 {
    return responseField(bytes, 'E', tag) catch |err| {
        std.debug.print("no ErrorResponse: {s}\n", .{bytes});
        return err;
    };
}

/// MySQL and TDS sessions share the engine errors with their own codes and
/// receive no PostgreSQL notices.
fn otherDialects() !void {
    store = .{};
    var mysql: Store.Connection = .{ .store = &store, .id = 1, .dialect = .mysql };
    var result: DB.Result = .{};
    try mysql.execute("CREATE TABLE m (a INT PRIMARY KEY)", &result);
    try mysql.execute("CREATE TABLE IF NOT EXISTS m (a INT PRIMARY KEY)", &result);
    try check(mysql.takeNotice() == null);
    try mysql.execute("INSERT INTO m VALUES (1)", &result);
    if (mysql.execute("INSERT INTO m VALUES (1)", &result)) |_| return error.DuplicateAccepted else |err| try check(err == error.PrimaryKeyViolation);
    var postgres: Store.Connection = .{ .store = &store, .id = 2 };
    try postgres.execute("CREATE TABLE IF NOT EXISTS m (a INT PRIMARY KEY)", &result);
    const notice = postgres.takeNotice() orelse return error.MissingNotice;
    try check(std.mem.eql(u8, notice.state, "42P07") and std.mem.eql(u8, notice.message, "relation \"m\" already exists, skipping"));
    try check(postgres.takeNotice() == null);
}

pub fn main(init: std.process.Init) !void {
    for (&oracle.programs) |*program| {
        runProgram(program) catch |err| {
            std.debug.print("program {s}: {s}\n", .{ program.name, @errorName(err) });
            return err;
        };
    }
    if (mismatches != 0) {
        std.debug.print("{d} statements differ from native PostgreSQL 18.7\n", .{mismatches});
        return error.MessagesContractFailed;
    }
    try reportBounds();
    try timers();
    try noticeCapacity();
    try functionMessages();
    try advisoryUnlockWarnings();
    try extendedPositions();
    try nearPositions();
    try otherDialects();
    var summary: [160]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&summary,
        "messages: {d} programs, {d} assertions\n", .{ oracle.programs.len, assertions }));
}
