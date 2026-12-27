//! Temporary relations and DML gaps (conformance lane B11 wave 5, temp):
//! CREATE [LOCAL | GLOBAL] TEMP TABLE / VIEW / SEQUENCE in the session's
//! pg_temp_N schema, search_path resolution, ON COMMIT PRESERVE ROWS /
//! DELETE ROWS / DROP, PREPARE TRANSACTION, persistence rules between
//! temporary and permanent relations, the session end and the catalog
//! (F531); RETURNING subqueries, multi-column IN / NOT IN and three-part
//! column references.
//!
//! Every statement runs through the PostgreSQL wire over store
//! connections, one simple Query each; a response reduces to its column
//! names, rows, command tags, SQLSTATEs and NOTICE / WARNING levels. Every
//! expectation of the scenarios was recorded from native PostgreSQL 18.7
//! (several sessions, one fresh database). Durability is checked against
//! the engine itself: no change record, checkpoint image or replica ever
//! sees a temporary object, a transaction that only touched temporary
//! objects publishes nothing, and a mixed transaction's record is byte for
//! byte the record of its permanent statements alone.
const std = @import("std");
const sql = @import("sql");
const pg = @import("postgres");
const config: sql.Config = .{ .tables = 48, .columns = 8, .rows_per_table = 64, .name_bytes = 63, .text_bytes = 256,
    .nulls_first_ascending = false, .integer_bits = 32, .expr_nodes = 2048, .work_rows = 512, .result_rows = 128,
    .relations = 8, .subqueries = 32, .ctes = 8, .schemas = 8, .transactions = 4, .predicates = 32, .sequences = 16,
    .routines = 8, .triggers = 8, .rules = 4, .catalog_objects = 64, .cursors = 4, .cursor_rows = 64, .tx_writes = 512,
    .temp_relations = 24, .temp_sessions = 3 };
const DB = sql.Database(config);
const Store = @import("db_store").Store(DB);
const Session = pg.Session(Store.Connection);

var assertions: usize = 0;
var store: Store = .{};
var twin: Store = .{};
var replica: DB = .{};
var restored: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record_buffer: [65536]u8 = undefined;
var twin_buffer: [65536]u8 = undefined;
var replayed: usize = 0;
/// Every committed record, concatenated (scanned for temporary names).
var journal: [262144]u8 = undefined;
var journal_len: usize = 0;
/// The last record each store committed.
var last_primary: [8192]u8 = undefined;
var last_primary_len: usize = 0;
var last_twin: [8192]u8 = undefined;
var last_twin_len: usize = 0;
var twin_commits: usize = 0;
var conns: [4]Store.Connection = undefined;
var wires: [4]Session = undefined;
var record_mark: usize = 0;
var image: Image = .{};
var image_scratch: [4096]u8 = undefined;
var copy_state: DB.SessionState = .{};
var twin_conn: Store.Connection = undefined;
var twin_wire: Session = undefined;
var next_id: u64 = 1;
var output: [Session.responseCapacity()]u8 = undefined;
var packet: [16384]u8 = undefined;
var canonical: [16384]u8 = undefined;
var result: DB.Result = .{};
var text_primary: [8192]u8 = undefined;
var text_replica: [8192]u8 = undefined;

/// An in-memory checkpoint image (BaseSnapshot sink and reader).
const Image = struct {
    bytes: [65536]u8 = undefined,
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

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("temp contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.TempContractFailed;
    }
}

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

/// The primary's WAL sink: every record replays into the replica and is
/// kept for the scans below.
fn replicate(_: ?*anyopaque, payload: []const u8) anyerror!void {
    try replica.applyChangeRecord(payload, &scratch);
    replayed += 1;
    if (payload.len <= journal.len - journal_len) {
        @memcpy(journal[journal_len..][0..payload.len], payload);
        journal_len += payload.len;
    }
    if (payload.len <= last_primary.len) {
        @memcpy(last_primary[0..payload.len], payload);
        last_primary_len = payload.len;
    }
}

/// The twin's WAL sink: the permanent statements alone.
fn twinCommit(_: ?*anyopaque, payload: []const u8) anyerror!void {
    twin_commits += 1;
    if (payload.len <= last_twin.len) {
        @memcpy(last_twin[0..payload.len], payload);
        last_twin_len = payload.len;
    }
}

/// A fixed wall clock (PostgreSQL-epoch microseconds of 2024-06-01 UTC).
fn fixedClock() ?i64 {
    return 770_515_200_000_000;
}

fn reset() !void {
    store = .{};
    replica = .{};
    replayed = 0;
    journal_len = 0;
    store.commit_fn = &replicate;
    store.encode_buffer = &record_buffer;
    store.wall_clock = &fixedClock;
    for (0..conns.len) |index| try startup(index);
}

fn handshake(wire: *Session, connection: *Store.Connection) !void {
    wire.* = .{};
    var at: usize = 4;
    put32(packet[at..], 196608);
    at += 4;
    for ([_][]const u8{ "user", "ramsql", "database", "w5_temp", "client_encoding", "UTF8", "TimeZone", "UTC" }) |item| {
        @memcpy(packet[at..][0..item.len], item);
        at += item.len;
        packet[at] = 0;
        at += 1;
    }
    packet[at] = 0;
    at += 1;
    put32(packet[0..4], @intCast(at));
    const reply = try wire.handle(connection, packet[0..at], &output);
    if (reply.consumed != at or !wire.startup or reply.close) return error.StartupFailed;
}

fn startup(index: usize) !void {
    conns[index] = .{ .store = &store, .id = next_id };
    next_id += 1;
    try handshake(&wires[index], &conns[index]);
}

const Out = struct {
    len: usize = 0,
    fn put(self: *Out, bytes: []const u8) void {
        const n = @min(bytes.len, canonical.len - self.len);
        @memcpy(canonical[self.len..][0..n], bytes[0..n]);
        self.len += n;
    }
};

/// One simple Query, reduced to `T:names` (column names), `;cells|...`
/// per data row (NULL as \N), ` C:tag` and ` E:state`, then
/// ` N:SEVERITY:state` per NOTICE or WARNING.
fn query(wire: *Session, connection: *Store.Connection, source: []const u8) ![]const u8 {
    packet[0] = 'Q';
    @memcpy(packet[5..][0..source.len], source);
    packet[5 + source.len] = 0;
    const length = 4 + source.len + 1;
    put32(packet[1..5], @intCast(length));
    const reply = try wire.handle(connection, packet[0 .. 1 + length], &output);
    if (reply.blocked) return error.Blocked;
    const bytes = output[0..reply.written];
    var out: Out = .{};
    var notices: [256]u8 = undefined;
    var notices_len: usize = 0;
    // A failing statement's RowDescription and DataRows are dropped, as
    // clients drop them (libpq returns only the error).
    var mark: usize = 0;
    var at: usize = 0;
    while (at + 5 <= bytes.len) {
        const kind = bytes[at];
        const n = be32(bytes[at + 1 ..][0..4]);
        const body = bytes[at + 5 .. at + 1 + n];
        at += 1 + n;
        switch (kind) {
            'T' => {
                out.put("T:");
                var offset: usize = 2;
                for (0..be16(body[0..2])) |column| {
                    const end = std.mem.indexOfScalarPos(u8, body, offset, 0) orelse return error.MalformedFrame;
                    if (column != 0) out.put(",");
                    out.put(body[offset..end]);
                    offset = end + 19;
                }
            },
            'D' => {
                out.put(";");
                var offset: usize = 2;
                for (0..be16(body[0..2])) |cell| {
                    if (cell != 0) out.put("|");
                    const size: i32 = @bitCast(be32(body[offset..][0..4]));
                    offset += 4;
                    if (size < 0) out.put("\\N") else {
                        out.put(body[offset..][0..@intCast(size)]);
                        offset += @intCast(size);
                    }
                }
            },
            'C' => {
                if (out.len != 0) out.put(" ");
                out.put("C:");
                out.put(body[0 .. body.len - 1]);
                mark = out.len;
            },
            'E', 'N' => {
                var severity: []const u8 = "";
                var state: []const u8 = "";
                var offset: usize = 0;
                while (offset < body.len and body[offset] != 0) {
                    const end = std.mem.indexOfScalarPos(u8, body, offset + 1, 0) orelse return error.MalformedFrame;
                    if (body[offset] == 'C') state = body[offset + 1 .. end];
                    if (body[offset] == 'V') severity = body[offset + 1 .. end];
                    offset = end + 1;
                }
                if (kind == 'E') {
                    out.len = mark;
                    if (out.len != 0) out.put(" ");
                    out.put("E:");
                    out.put(state);
                } else {
                    const parts = [_][]const u8{ " N:", severity, ":", state };
                    for (parts) |part| {
                        @memcpy(notices[notices_len..][0..part.len], part);
                        notices_len += part.len;
                    }
                }
            },
            else => {},
        }
    }
    out.put(notices[0..notices_len]);
    return canonical[0..out.len];
}

fn run(index: usize, source: []const u8) ![]const u8 {
    return query(&wires[index], &conns[index], source);
}

const Step = struct { usize, []const u8, []const u8 };

/// Runs steps, each checked against its native PostgreSQL 18.7 response;
/// `\disconnect` ends a session as RAMSQL's connection close does and
/// `\connect` starts a new one in its place.
/// `\mark` remembers the committed record count, `\unchanged` checks no
/// record was published since and `\published` that exactly one was,
/// byte for byte the twin's last record.
fn steps(list: []const Step) !void {
    for (list) |step| {
        if (std.mem.eql(u8, step[1], "\\disconnect")) {
            conns[step[0]].disconnect();
            continue;
        }
        if (std.mem.eql(u8, step[1], "\\connect")) {
            try startup(step[0]);
            continue;
        }
        if (std.mem.eql(u8, step[1], "\\mark")) {
            record_mark = replayed;
            continue;
        }
        if (std.mem.eql(u8, step[1], "\\unchanged")) {
            if (replayed != record_mark) std.debug.print("temporary work published {d} records\n", .{replayed - record_mark});
            try check(replayed == record_mark);
            continue;
        }
        if (std.mem.eql(u8, step[1], "\\published")) {
            try check(replayed == record_mark + 1);
            const same = std.mem.eql(u8, last_primary[0..last_primary_len], last_twin[0..last_twin_len]);
            if (!same) std.debug.print("mixed record ({d} bytes) differs from the twin's ({d} bytes)\n", .{ last_primary_len, last_twin_len });
            try check(same);
            continue;
        }
        const got = try run(step[0], step[1]);
        if (!std.mem.eql(u8, got, step[2])) std.debug.print("{d}> {s}\n  got  {s}\n  want {s}\n", .{ step[0], step[1], got, step[2] });
        try check(std.mem.eql(u8, got, step[2]));
    }
}

/// Rows as `a|b;c|d` (NULL), engine text output.
fn render(target: *const DB.Result, buffer: []u8) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..target.row_count) |row| {
        if (row != 0) {
            buffer[at] = ';';
            at += 1;
        }
        for (0..target.column_count) |column| {
            if (column != 0) {
                buffer[at] = '|';
                at += 1;
            }
            const cell = &target.row(row)[column];
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
            @memcpy(buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return buffer[0..at];
}

fn read(db: *DB, source: []const u8, buffer: []u8) ![]const u8 {
    db.session_state = null;
    const slot = try db.begin();
    defer db.abort(slot);
    try db.statement(slot, source, &result, .{});
    return render(&result, buffer);
}

/// The replica answers like the primary (read without any session's
/// temporary schema).
fn sameOnReplica(source: []const u8) !void {
    const primary_rows = try read(&store.database, source, &text_primary);
    const replica_rows = try read(&replica, source, &text_replica);
    if (!std.mem.eql(u8, primary_rows, replica_rows)) std.debug.print("replica differs: {s}\n  primary {s}\n  replica {s}\n", .{ source, primary_rows, replica_rows });
    try check(std.mem.eql(u8, primary_rows, replica_rows));
}

fn expectRows(db: *DB, source: []const u8, want: []const u8) !void {
    const got = try read(db, source, &text_primary);
    if (!std.mem.eql(u8, got, want)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, want });
    try check(std.mem.eql(u8, got, want));
}

/// No committed record names a temporary relation (durable names are the
/// only bytes a record copies from the catalog).
fn journalLacks(names: []const []const u8) !void {
    for (names) |name| {
        const found = std.mem.indexOf(u8, journal[0..journal_len], name) != null;
        if (found) std.debug.print("a change record names temporary {s}\n", .{name});
        try check(!found);
    }
}

// ---- F531: temporary tables, views and sequences ----------------------

const scenario = [_]Step{
        // Temporary tables are private to their session (pg_temp_N)
        .{ 0, "CREATE TABLE perm (id int PRIMARY KEY, v text)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO perm VALUES (1, 'one'), (2, 'two')", "C:INSERT 0 2" },
        .{ 0, "CREATE TEMP TABLE tq (a int PRIMARY KEY, b text)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO tq VALUES (1, 'x'), (2, 'y')", "C:INSERT 0 2" },
        .{ 0, "SELECT a, b FROM tq ORDER BY a", "T:a,b;1|x;2|y C:SELECT 2" },
        .{ 1, "SELECT a FROM tq", "E:42P01" },
        .{ 1, "CREATE TEMPORARY TABLE tq (z int)", "C:CREATE TABLE" },
        .{ 1, "INSERT INTO tq VALUES (7)", "C:INSERT 0 1" },
        .{ 1, "SELECT * FROM tq", "T:z;7 C:SELECT 1" },
        .{ 0, "SELECT a, b FROM pg_temp.tq ORDER BY a", "T:a,b;1|x;2|y C:SELECT 2" },
        .{ 0, "SELECT relpersistence, count(*) FROM pg_class WHERE relname = 'tq' GROUP BY 1", "T:relpersistence,count;t|2 C:SELECT 1" },
        .{ 0, "SELECT relnamespace = pg_my_temp_schema() AS mine, pg_is_other_temp_schema(relnamespace) AS other FROM pg_class WHERE relname = 'tq' ORDER BY 1", "T:mine,other;f|t;t|f C:SELECT 2" },
        .{ 0, "SELECT pg_is_other_temp_schema(2200), pg_is_other_temp_schema(NULL), pg_is_other_temp_schema(pg_my_temp_schema())", "T:pg_is_other_temp_schema,pg_is_other_temp_schema,pg_is_other_temp_schema;f|\\N|f C:SELECT 1" },
        .{ 0, "SELECT count(*) FROM pg_namespace WHERE oid = pg_my_temp_schema() AND nspname LIKE 'pg_temp_%'", "T:count;1 C:SELECT 1" },
        .{ 2, "SELECT pg_my_temp_schema()", "T:pg_my_temp_schema;0 C:SELECT 1" },
        .{ 0, "SELECT relpersistence FROM pg_class WHERE relname = 'tq_pkey' AND relnamespace = pg_my_temp_schema()", "T:relpersistence;t C:SELECT 1" },
        .{ 0, "SELECT table_type FROM information_schema.tables WHERE table_name = 'tq'", "T:table_type;LOCAL TEMPORARY C:SELECT 1" },
        .{ 2, "SELECT count(*) FROM information_schema.tables WHERE table_name = 'tq'", "T:count;0 C:SELECT 1" },
        .{ 2, "SELECT count(*) FROM pg_class WHERE relname = 'tq'", "T:count;2 C:SELECT 1" },
        // A temporary relation hides a permanent one of the same name
        .{ 0, "CREATE TABLE shadow (s text)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO shadow VALUES ('public')", "C:INSERT 0 1" },
        .{ 0, "CREATE TEMP TABLE shadow (s text)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO shadow VALUES ('temp')", "C:INSERT 0 1" },
        .{ 0, "SELECT s FROM shadow", "T:s;temp C:SELECT 1" },
        .{ 0, "SELECT s FROM public.shadow", "T:s;public C:SELECT 1" },
        .{ 0, "SET search_path = public", "C:SET" },
        .{ 0, "SELECT s FROM shadow", "T:s;temp C:SELECT 1" },
        .{ 0, "SET search_path = public, pg_temp", "C:SET" },
        .{ 0, "SELECT s FROM shadow", "T:s;public C:SELECT 1" },
        .{ 0, "SELECT relpersistence, pg_table_is_visible(oid) FROM pg_class WHERE relname = 'shadow' ORDER BY 1", "T:relpersistence,pg_table_is_visible;p|t;t|f C:SELECT 2" },
        .{ 0, "SET search_path = pg_temp, public", "C:SET" },
        .{ 0, "CREATE TABLE made_temp (a int)", "C:CREATE TABLE" },
        .{ 0, "SELECT relpersistence FROM pg_class WHERE relname = 'made_temp'", "T:relpersistence;t C:SELECT 1" },
        .{ 0, "RESET search_path", "C:RESET" },
        .{ 0, "CREATE TABLE pg_temp.qualified_temp (a int)", "C:CREATE TABLE" },
        .{ 0, "SELECT relpersistence FROM pg_class WHERE relname = 'qualified_temp'", "T:relpersistence;t C:SELECT 1" },
        .{ 0, "CREATE TEMP TABLE public.bad_temp (a int)", "E:42P16" },
        .{ 0, "CREATE TEMP TABLE nosuch.bad_temp (a int)", "E:3F000" },
        .{ 0, "SELECT * FROM pg_temp.nosuch", "E:42P01" },
        .{ 2, "SELECT * FROM pg_temp.shadow", "E:42P01" },
        .{ 2, "CREATE TABLE pg_temp.other_made (a int)", "C:CREATE TABLE" },
        .{ 2, "SELECT relpersistence FROM pg_class WHERE relname = 'other_made'", "T:relpersistence;t C:SELECT 1" },
        // GLOBAL and LOCAL
        .{ 0, "CREATE GLOBAL TEMPORARY TABLE g1 (a int)", "C:CREATE TABLE N:WARNING:01000" },
        .{ 0, "CREATE LOCAL TEMP TABLE l1 (a int)", "C:CREATE TABLE" },
        .{ 0, "SELECT relname, relpersistence FROM pg_class WHERE relname IN ('g1', 'l1') ORDER BY 1", "T:relname,relpersistence;g1|t;l1|t C:SELECT 2" },
        // ON COMMIT
        .{ 0, "CREATE TABLE oc_perm (a int) ON COMMIT DELETE ROWS", "E:42P16" },
        .{ 0, "CREATE TABLE oc_perm (a int) ON COMMIT PRESERVE ROWS", "E:42P16" },
        .{ 0, "CREATE TEMP TABLE oc_keep (a int) ON COMMIT PRESERVE ROWS", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO oc_keep VALUES (1)", "C:INSERT 0 1" },
        .{ 0, "SELECT count(*) FROM oc_keep", "T:count;1 C:SELECT 1" },
        .{ 0, "CREATE TEMP TABLE oc_del (a int) ON COMMIT DELETE ROWS", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO oc_del VALUES (1)", "C:INSERT 0 1" },
        .{ 0, "SELECT count(*) FROM oc_del", "T:count;0 C:SELECT 1" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "INSERT INTO oc_del VALUES (1), (2)", "C:INSERT 0 2" },
        .{ 0, "SELECT count(*) FROM oc_del", "T:count;2 C:SELECT 1" },
        .{ 0, "SAVEPOINT s1", "C:SAVEPOINT" },
        .{ 0, "INSERT INTO oc_del VALUES (3)", "C:INSERT 0 1" },
        .{ 0, "ROLLBACK TO s1", "C:ROLLBACK" },
        .{ 0, "SELECT count(*) FROM oc_del", "T:count;2 C:SELECT 1" },
        .{ 0, "COMMIT", "C:COMMIT" },
        .{ 0, "SELECT count(*) FROM oc_del", "T:count;0 C:SELECT 1" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE TEMP TABLE oc_drop (a int) ON COMMIT DROP", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO oc_drop VALUES (5)", "C:INSERT 0 1" },
        .{ 0, "SELECT a FROM oc_drop", "T:a;5 C:SELECT 1" },
        .{ 0, "CREATE TEMP VIEW oc_drop_view AS SELECT a FROM oc_drop", "C:CREATE VIEW" },
        .{ 0, "SELECT a FROM oc_drop_view", "T:a;5 C:SELECT 1" },
        .{ 0, "COMMIT", "C:COMMIT" },
        .{ 0, "SELECT * FROM oc_drop", "E:42P01" },
        .{ 0, "SELECT * FROM oc_drop_view", "E:42P01" },
        .{ 0, "CREATE TEMP TABLE oc_auto (a int) ON COMMIT DROP", "C:CREATE TABLE" },
        .{ 0, "SELECT * FROM oc_auto", "E:42P01" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE TEMP TABLE oc_gone (a int) ON COMMIT DROP", "C:CREATE TABLE" },
        .{ 0, "ROLLBACK", "C:ROLLBACK" },
        .{ 0, "SELECT * FROM oc_gone", "E:42P01" },
        .{ 0, "CREATE TEMP TABLE oc_as ON COMMIT DROP AS SELECT 1 AS a", "C:SELECT 1" },
        .{ 0, "SELECT * FROM oc_as", "E:42P01" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE TEMP TABLE oc_as2 (n) ON COMMIT DELETE ROWS AS SELECT 1", "C:SELECT 1" },
        .{ 0, "SELECT n FROM oc_as2", "T:n;1 C:SELECT 1" },
        .{ 0, "COMMIT", "C:COMMIT" },
        .{ 0, "SELECT count(*) FROM oc_as2", "T:count;0 C:SELECT 1" },
        .{ 0, "CREATE TEMP TABLE oc_parent (id int PRIMARY KEY) ON COMMIT DELETE ROWS", "C:CREATE TABLE" },
        .{ 0, "CREATE TEMP TABLE oc_child (id int REFERENCES oc_parent)", "E:0A000" },
        .{ 0, "SELECT count(*) FROM pg_class WHERE relname = 'oc_child'", "T:count;0 C:SELECT 1" },
        .{ 0, "CREATE TEMP TABLE oc_child (id int REFERENCES oc_parent) ON COMMIT DELETE ROWS", "C:CREATE TABLE" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "INSERT INTO oc_parent VALUES (1)", "C:INSERT 0 1" },
        .{ 0, "INSERT INTO oc_child VALUES (1)", "C:INSERT 0 1" },
        .{ 0, "COMMIT", "C:COMMIT" },
        .{ 0, "SELECT (SELECT count(*) FROM oc_parent), (SELECT count(*) FROM oc_child)", "T:count,count;0|0 C:SELECT 1" },
        .{ 0, "CREATE TEMP TABLE oc_bad ON COMMIT DROP (a int)", "E:42601" },
        // Temporary views
        .{ 0, "CREATE TEMP VIEW tv_perm AS SELECT id, v FROM perm", "C:CREATE VIEW" },
        .{ 0, "SELECT relpersistence FROM pg_class WHERE relname = 'tv_perm'", "T:relpersistence;t C:SELECT 1" },
        .{ 0, "SELECT id, v FROM tv_perm ORDER BY id", "T:id,v;1|one;2|two C:SELECT 2" },
        .{ 0, "CREATE VIEW tv_auto AS SELECT a, b FROM tq", "C:CREATE VIEW N:NOTICE:00000" },
        .{ 0, "SELECT relpersistence, relnamespace = pg_my_temp_schema() FROM pg_class WHERE relname = 'tv_auto'", "T:relpersistence,?column?;t|t C:SELECT 1" },
        .{ 0, "SELECT a, b FROM tv_auto ORDER BY a", "T:a,b;1|x;2|y C:SELECT 2" },
        .{ 0, "CREATE VIEW public.tv_bad AS SELECT a FROM tq", "E:42P16 N:NOTICE:00000" },
        .{ 0, "CREATE MATERIALIZED VIEW tv_mat AS SELECT a FROM tq", "E:0A000" },
        .{ 0, "CREATE VIEW tv_nested AS SELECT a FROM tv_auto WHERE a > 1", "C:CREATE VIEW N:NOTICE:00000" },
        .{ 0, "SELECT relpersistence FROM pg_class WHERE relname = 'tv_nested'", "T:relpersistence;t C:SELECT 1" },
        .{ 0, "SELECT a FROM tv_nested", "T:a;2 C:SELECT 1" },
        .{ 0, "CREATE OR REPLACE TEMP VIEW tv_perm AS SELECT id, v FROM perm WHERE id = 2", "C:CREATE VIEW" },
        .{ 0, "SELECT id, v FROM tv_perm", "T:id,v;2|two C:SELECT 1" },
        .{ 0, "SELECT table_type FROM information_schema.tables WHERE table_name = 'tv_perm'", "T:table_type;LOCAL TEMPORARY C:SELECT 1" },
        .{ 1, "SELECT * FROM tv_perm", "E:42P01" },
        .{ 0, "CREATE TEMP VIEW tv_shadow AS SELECT s FROM shadow", "C:CREATE VIEW" },
        .{ 0, "SELECT s FROM tv_shadow", "T:s;temp C:SELECT 1" },
        .{ 0, "CREATE TABLE perm_copy AS SELECT a, b FROM tq", "C:SELECT 2" },
        .{ 0, "SELECT relpersistence, (SELECT count(*) FROM perm_copy) FROM pg_class WHERE relname = 'perm_copy'", "T:relpersistence,count;p|2 C:SELECT 1" },
        // Temporary sequences
        .{ 0, "CREATE TEMP SEQUENCE ts1", "C:CREATE SEQUENCE" },
        .{ 0, "SELECT relpersistence, relkind FROM pg_class WHERE relname = 'ts1'", "T:relpersistence,relkind;t|S C:SELECT 1" },
        .{ 0, "SELECT nextval('ts1'), nextval('ts1')", "T:nextval,nextval;1|2 C:SELECT 1" },
        .{ 1, "SELECT nextval('ts1')", "E:42P01" },
        .{ 0, "SELECT setval('ts1', 10), nextval('ts1')", "T:setval,nextval;10|11 C:SELECT 1" },
        .{ 0, "CREATE TEMP TABLE tser (id serial, v text)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO tser (v) VALUES ('a'), ('b')", "C:INSERT 0 2" },
        .{ 0, "SELECT id, v FROM tser ORDER BY id", "T:id,v;1|a;2|b C:SELECT 2" },
        .{ 0, "SELECT relname, relpersistence FROM pg_class WHERE relname LIKE 'tser%' ORDER BY 1", "T:relname,relpersistence;tser|t;tser_id_seq|t C:SELECT 2" },
        .{ 0, "SELECT column_default FROM information_schema.columns WHERE table_name = 'tser' AND column_name = 'id'", "T:column_default;nextval('tser_id_seq'::regclass) C:SELECT 1" },
        // READ ONLY transactions write temporary tables and sequences only
        .{ 0, "BEGIN READ ONLY", "C:BEGIN" },
        .{ 0, "INSERT INTO tq VALUES (3, 'z')", "C:INSERT 0 1" },
        .{ 0, "UPDATE tq SET b = 'zz' WHERE a = 3", "C:UPDATE 1" },
        .{ 0, "SELECT a, b FROM tq ORDER BY a", "T:a,b;1|x;2|y;3|zz C:SELECT 3" },
        .{ 0, "DELETE FROM tq WHERE a = 3", "C:DELETE 1" },
        .{ 0, "SELECT nextval('ts1')", "T:nextval;12 C:SELECT 1" },
        .{ 0, "INSERT INTO perm VALUES (9, 'nine')", "E:25006" },
        .{ 0, "ROLLBACK", "C:ROLLBACK" },
        .{ 0, "BEGIN READ ONLY", "C:BEGIN" },
        .{ 0, "CREATE TEMP TABLE ro_temp (a int)", "E:25006" },
        .{ 0, "ROLLBACK", "C:ROLLBACK" },
        .{ 0, "BEGIN READ ONLY", "C:BEGIN" },
        .{ 0, "DROP TABLE l1", "E:25006" },
        .{ 0, "ROLLBACK", "C:ROLLBACK" },
        // Temporary and permanent relations do not mix
        .{ 0, "CREATE TABLE fk_perm (a int REFERENCES tq)", "E:42P16" },
        .{ 0, "CREATE TEMP TABLE fk_temp (a int REFERENCES perm)", "E:42P16" },
        .{ 0, "INSERT INTO fk_temp VALUES (1)", "E:42P01" },
        .{ 0, "INSERT INTO fk_temp VALUES (5)", "E:42P01" },
        .{ 0, "CREATE TABLE fk_perm2 (a int)", "C:CREATE TABLE" },
        .{ 0, "ALTER TABLE fk_perm2 ADD FOREIGN KEY (a) REFERENCES tq", "E:42P16" },
        .{ 0, "CREATE TABLE inh_perm () INHERITS (l1)", "E:42809" },
        .{ 0, "CREATE TEMP TABLE inh_temp (c int) INHERITS (shadow)", "C:CREATE TABLE" },
        .{ 0, "SELECT relpersistence FROM pg_class WHERE relname = 'inh_temp'", "T:relpersistence;t C:SELECT 1" },
        .{ 0, "CREATE TABLE part_root (k int) PARTITION BY RANGE (k)", "C:CREATE TABLE" },
        .{ 0, "CREATE TEMP TABLE part_temp PARTITION OF part_root FOR VALUES FROM (1) TO (10)", "E:42809" },
        .{ 0, "CREATE TEMP TABLE tpart_root (k int) PARTITION BY RANGE (k)", "C:CREATE TABLE" },
        .{ 0, "CREATE TABLE tpart_perm PARTITION OF tpart_root FOR VALUES FROM (1) TO (10)", "E:42809" },
        .{ 0, "CREATE TEMP TABLE tpart_temp PARTITION OF tpart_root FOR VALUES FROM (1) TO (10)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO tpart_root VALUES (3)", "C:INSERT 0 1" },
        .{ 0, "SELECT k FROM tpart_temp", "T:k;3 C:SELECT 1" },
        // indexing.out: DROP INDEX CONCURRENTLY of a temporary partitioned
        // index runs as a plain drop (RemoveRelations).
        .{ 0, "CREATE INDEX ON tpart_root (k)", "C:CREATE INDEX" },
        .{ 0, "DROP INDEX CONCURRENTLY tpart_root_k_idx", "C:DROP INDEX" },
        .{ 0, "SELECT count(*) FROM pg_class WHERE relname = 'tpart_root_k_idx'", "T:count;0 C:SELECT 1" },
        // PREPARE TRANSACTION after touching a temporary object
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "SELECT count(*) FROM tq", "T:count;2 C:SELECT 1" },
        .{ 0, "PREPARE TRANSACTION 'temp_read'", "E:0A000" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "INSERT INTO oc_keep VALUES (2)", "C:INSERT 0 1" },
        .{ 0, "PREPARE TRANSACTION 'temp_write'", "E:0A000" },
        .{ 0, "SELECT count(*) FROM oc_keep", "T:count;1 C:SELECT 1" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "INSERT INTO perm VALUES (3, 'three')", "C:INSERT 0 1" },
        .{ 0, "PREPARE TRANSACTION 'perm_only'", "E:55000" },
        .{ 0, "SELECT count(*) FROM perm", "T:count;2 C:SELECT 1" },
        // DDL and objects on temporary tables
        .{ 0, "CREATE INDEX tq_b ON tq (b)", "C:CREATE INDEX" },
        .{ 0, "SELECT relpersistence FROM pg_class WHERE relname = 'tq_b'", "T:relpersistence;t C:SELECT 1" },
        .{ 0, "ALTER TABLE tq ADD COLUMN c int DEFAULT 4", "C:ALTER TABLE" },
        .{ 0, "SELECT a, b, c FROM tq ORDER BY a", "T:a,b,c;1|x|4;2|y|4 C:SELECT 2" },
        .{ 0, "SELECT relpersistence FROM pg_class WHERE relname = 'tq'", "T:relpersistence;t;t C:SELECT 2" },
        .{ 0, "COMMENT ON TABLE tq IS 'temporary'", "C:COMMENT" },
        .{ 0, "SELECT obj_description('tq'::regclass, 'pg_class')", "T:obj_description;temporary C:SELECT 1" },
        .{ 0, "GRANT SELECT ON tq TO PUBLIC", "C:GRANT" },
        .{ 0, "CREATE FUNCTION upper_b() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.b := upper(NEW.b); RETURN NEW; END $$", "C:CREATE FUNCTION" },
        .{ 0, "CREATE TRIGGER tq_upper BEFORE INSERT ON tq FOR EACH ROW EXECUTE FUNCTION upper_b()", "C:CREATE TRIGGER" },
        .{ 0, "INSERT INTO tq VALUES (5, 'low')", "C:INSERT 0 1" },
        .{ 0, "SELECT a, b, c FROM tq WHERE a = 5", "T:a,b,c;5|LOW|4 C:SELECT 1" },
        .{ 0, "TRUNCATE tq", "C:TRUNCATE TABLE" },
        .{ 0, "SELECT count(*) FROM tq", "T:count;0 C:SELECT 1" },
        .{ 0, "DROP VIEW tv_nested", "C:DROP VIEW" },
        .{ 0, "DROP VIEW tv_auto", "C:DROP VIEW" },
        .{ 0, "DROP TABLE tq", "C:DROP TABLE" },
        .{ 0, "SELECT count(*) FROM pg_class WHERE relname = 'tq'", "T:count;1 C:SELECT 1" },
        // Session end drops the session's temporary relations
        .{ 1, "\\disconnect", "" },
        .{ 0, "SELECT count(*) FROM pg_class WHERE relname = 'tq'", "T:count;0 C:SELECT 1" },
        .{ 1, "\\connect", "" },
        .{ 1, "SELECT pg_my_temp_schema()", "T:pg_my_temp_schema;0 C:SELECT 1" },
        .{ 1, "SELECT * FROM tq", "E:42P01" },
        .{ 1, "CREATE TEMP TABLE tq (y int)", "C:CREATE TABLE" },
        .{ 1, "SELECT count(*) FROM pg_class WHERE relname = 'tq'", "T:count;1 C:SELECT 1" },
};

fn temporaryScenario() !void {
    try reset();
    try steps(&scenario);
    // Replicated state: the permanent relations only, answering like the
    // primary; no temporary relation, row, sequence or object reached it.
    try check(replayed != 0);
    try sameOnReplica("SELECT id, v FROM perm ORDER BY id");
    try sameOnReplica("SELECT s FROM shadow");
    try sameOnReplica("SELECT a, b FROM perm_copy ORDER BY a");
    try sameOnReplica("SELECT relname, relkind, relpersistence FROM pg_class WHERE relnamespace = 2200 ORDER BY 1");
    try sameOnReplica("SELECT proname FROM pg_proc WHERE proname = 'upper_b'");
    try expectRows(&replica, "SELECT count(*) FROM pg_class WHERE relpersistence = 't'", "0");
    try expectRows(&replica, "SELECT count(*) FROM pg_trigger", "0");
    // User comments only: pg_description also holds initdb's built-in
    // access-method and operator descriptions (91841ab4), as PostgreSQL's.
    try expectRows(&replica, "SELECT count(*) FROM pg_description WHERE objoid >= 16384", "0");
    try journalLacks(&.{ "tq", "made_temp", "qualified_temp", "other_made", "oc_keep", "oc_del", "oc_parent", "oc_child", "tv_perm", "tv_auto", "tv_shadow", "ts1", "tser", "inh_temp", "tpart", "tq_upper", "temporary" });
}

const durable_scenario = [_]Step{
        // Durable history first: a permanent table, function and sequence
        .{ 0, "CREATE TABLE keep (id int PRIMARY KEY, v text)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO keep VALUES (1, 'a'), (2, 'b')", "C:INSERT 0 2" },
        .{ 0, "CREATE SEQUENCE keep_s", "C:CREATE SEQUENCE" },
        .{ 0, "CREATE FUNCTION mark_v() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.v := NEW.v || '+'; RETURN NEW; END $$", "C:CREATE FUNCTION" },
        .{ 0, "CREATE FUNCTION mark_stmt() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$", "C:CREATE FUNCTION" },
        // Work on temporary objects alone publishes nothing
        .{ 1, "\\mark", "" },
        .{ 1, "CREATE TEMP TABLE only_t (a int PRIMARY KEY, v text)", "C:CREATE TABLE" },
        .{ 1, "CREATE INDEX only_i ON only_t (v)", "C:CREATE INDEX" },
        .{ 1, "INSERT INTO only_t VALUES (1, 'x'), (2, 'y'), (3, 'z')", "C:INSERT 0 3" },
        .{ 1, "UPDATE only_t SET v = upper(v) WHERE a > 1", "C:UPDATE 2" },
        .{ 1, "DELETE FROM only_t WHERE a = 3", "C:DELETE 1" },
        .{ 1, "ALTER TABLE only_t ADD COLUMN c int DEFAULT 7", "C:ALTER TABLE" },
        .{ 1, "ALTER TABLE only_t RENAME COLUMN c TO d", "C:ALTER TABLE" },
        .{ 1, "COMMENT ON TABLE only_t IS 'scratch'", "C:COMMENT" },
        .{ 1, "COMMENT ON COLUMN only_t.v IS 'value'", "C:COMMENT" },
        .{ 1, "GRANT SELECT ON only_t TO PUBLIC", "C:GRANT" },
        .{ 1, "CREATE TRIGGER only_mark BEFORE INSERT ON only_t FOR EACH ROW EXECUTE FUNCTION mark_v()", "C:CREATE TRIGGER" },
        .{ 1, "INSERT INTO only_t VALUES (4, 'w')", "C:INSERT 0 1" },
        .{ 1, "CREATE TRIGGER only_ref AFTER INSERT ON only_t REFERENCING NEW TABLE AS fresh FOR EACH STATEMENT EXECUTE FUNCTION mark_stmt()", "C:CREATE TRIGGER" },
        .{ 1, "CREATE CONSTRAINT TRIGGER only_ct AFTER INSERT ON only_t DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION mark_stmt()", "C:CREATE TRIGGER" },
        .{ 1, "BEGIN", "C:BEGIN" },
        .{ 1, "INSERT INTO only_t VALUES (6, 'v')", "C:INSERT 0 1" },
        .{ 1, "COMMIT", "C:COMMIT" },
        .{ 1, "SELECT tgname FROM pg_trigger WHERE tgrelid = 'only_t'::regclass ORDER BY 1", "T:tgname;only_ct;only_mark;only_ref C:SELECT 3" },
        .{ 1, "DROP TRIGGER only_ref ON only_t", "C:DROP TRIGGER" },
        .{ 1, "DROP TRIGGER only_ct ON only_t", "C:DROP TRIGGER" },
        .{ 1, "ALTER TABLE only_t ENABLE ROW LEVEL SECURITY", "C:ALTER TABLE" },
        .{ 1, "CREATE POLICY only_p ON only_t USING (a < 10)", "C:CREATE POLICY" },
        .{ 1, "CREATE TEMP SEQUENCE only_s START 5", "C:CREATE SEQUENCE" },
        .{ 1, "SELECT nextval('only_s'), nextval('only_s')", "T:nextval,nextval;5|6 C:SELECT 1" },
        .{ 1, "SELECT setval('only_s', 20)", "T:setval;20 C:SELECT 1" },
        .{ 1, "ALTER SEQUENCE only_s INCREMENT BY 2", "C:ALTER SEQUENCE" },
        .{ 1, "SELECT nextval('only_s')", "T:nextval;22 C:SELECT 1" },
        .{ 1, "CREATE TEMP VIEW only_v AS SELECT a, v FROM only_t", "C:CREATE VIEW" },
        .{ 1, "SELECT a, v, d FROM only_t ORDER BY a", "T:a,v,d;1|x|7;2|Y|7;4|w+|7;6|v+|7 C:SELECT 4" },
        .{ 1, "BEGIN", "C:BEGIN" },
        .{ 1, "INSERT INTO only_t VALUES (5, 'q')", "C:INSERT 0 1" },
        .{ 1, "SAVEPOINT p", "C:SAVEPOINT" },
        .{ 1, "TRUNCATE only_t", "C:TRUNCATE TABLE" },
        .{ 1, "ROLLBACK TO p", "C:ROLLBACK" },
        .{ 1, "SELECT count(*) FROM only_v", "T:count;5 C:SELECT 1" },
        .{ 1, "COMMIT", "C:COMMIT" },
        .{ 1, "CREATE TEMP TABLE only_d (a int) ON COMMIT DELETE ROWS", "C:CREATE TABLE" },
        .{ 1, "BEGIN", "C:BEGIN" },
        .{ 1, "INSERT INTO only_d VALUES (1)", "C:INSERT 0 1" },
        .{ 1, "SELECT count(*) FROM only_d", "T:count;1 C:SELECT 1" },
        .{ 1, "COMMIT", "C:COMMIT" },
        .{ 1, "CREATE TEMP TABLE only_x ON COMMIT DROP AS SELECT a FROM only_t", "C:SELECT 5" },
        .{ 1, "DROP POLICY only_p ON only_t", "C:DROP POLICY" },
        .{ 1, "DROP TRIGGER only_mark ON only_t", "C:DROP TRIGGER" },
        .{ 1, "DROP VIEW only_v", "C:DROP VIEW" },
        .{ 1, "DROP SEQUENCE only_s", "C:DROP SEQUENCE" },
        .{ 1, "TRUNCATE only_t", "C:TRUNCATE TABLE" },
        .{ 1, "DROP TABLE only_t", "C:DROP TABLE" },
        .{ 1, "CREATE TEMP TABLE only_end (a int)", "C:CREATE TABLE" },
        .{ 1, "INSERT INTO only_end VALUES (1)", "C:INSERT 0 1" },
        .{ 1, "\\unchanged", "" },
        .{ 1, "\\disconnect", "" },
        .{ 0, "\\unchanged", "" },
        .{ 0, "SELECT count(*) FROM pg_class WHERE relname LIKE 'only%'", "T:count;0 C:SELECT 1" },
        // A transaction mixing permanent and temporary writes
        .{ 0, "CREATE TEMP TABLE mix_t (id int PRIMARY KEY, v text) ON COMMIT DELETE ROWS", "C:CREATE TABLE" },
        .{ 0, "CREATE TEMP SEQUENCE mix_ts", "C:CREATE SEQUENCE" },
        .{ 0, "CREATE TEMP TABLE mix_keep (x int)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO mix_keep VALUES (0)", "C:INSERT 0 1" },
        .{ 0, "\\mark", "" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "INSERT INTO keep VALUES (3, 'c')", "C:INSERT 0 1" },
        .{ 0, "INSERT INTO mix_t VALUES (1, 't')", "C:INSERT 0 1" },
        .{ 0, "UPDATE keep SET v = v || '!' WHERE id <= 2", "C:UPDATE 2" },
        .{ 0, "UPDATE mix_keep SET x = nextval('mix_ts')", "C:UPDATE 1" },
        .{ 0, "DELETE FROM mix_t", "C:DELETE 1" },
        .{ 0, "INSERT INTO mix_t SELECT id, v FROM keep ORDER BY id", "C:INSERT 0 3" },
        .{ 0, "SELECT nextval('keep_s')", "T:nextval;1 C:SELECT 1" },
        .{ 0, "DELETE FROM keep WHERE id = 1", "C:DELETE 1" },
        .{ 0, "SELECT id, v FROM mix_t ORDER BY id", "T:id,v;1|a!;2|b!;3|c C:SELECT 3" },
        .{ 0, "COMMIT", "C:COMMIT" },
        .{ 0, "\\published", "" },
        .{ 0, "SELECT count(*) FROM mix_t", "T:count;0 C:SELECT 1" },
        .{ 0, "SELECT x FROM mix_keep", "T:x;1 C:SELECT 1" },
        .{ 0, "SELECT id, v FROM keep ORDER BY id", "T:id,v;2|b!;3|c C:SELECT 2" },
        // Permanent DDL beside temporary DDL in one transaction
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE TABLE mix_c (a int)", "C:CREATE TABLE" },
        .{ 0, "CREATE TEMP TABLE mix_tc (a int)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO mix_c VALUES (1)", "C:INSERT 0 1" },
        .{ 0, "INSERT INTO mix_tc VALUES (2)", "C:INSERT 0 1" },
        .{ 0, "CREATE TEMP VIEW mix_tv AS SELECT a FROM mix_c", "C:CREATE VIEW" },
        .{ 0, "COMMIT", "C:COMMIT" },
        .{ 0, "SELECT (SELECT a FROM mix_c), (SELECT a FROM mix_tc), (SELECT a FROM mix_tv)", "T:a,a,a;1|2|1 C:SELECT 1" },
};

fn twinRun(source: []const u8, want: []const u8) !void {
    const got = try query(&twin_wire, &twin_conn, source);
    if (!std.mem.eql(u8, got, want)) std.debug.print("twin> {s}\n  got  {s}\n  want {s}\n", .{ source, got, want });
    try check(std.mem.eql(u8, got, want));
}

/// Temporary work publishes nothing (rows, DDL, indexes, sequences,
/// comments, grants, policies, row and statement triggers, transition-table
/// and deferred constraint triggers), the session end publishes nothing,
/// and a transaction mixing permanent and temporary writes publishes the
/// record of its permanent statements alone: the twin store runs only
/// those (same durable history, so same OIDs and rowids).
fn durabilityScenario() !void {
    try reset();
    twin = .{};
    twin.commit_fn = &twinCommit;
    twin.encode_buffer = &twin_buffer;
    twin.wall_clock = &fixedClock;
    twin_commits = 0;
    last_twin_len = 0;
    twin_conn = .{ .store = &twin, .id = next_id };
    next_id += 1;
    try handshake(&twin_wire, &twin_conn);
    try twinRun("CREATE TABLE keep (id int PRIMARY KEY, v text)", "C:CREATE TABLE");
    try twinRun("INSERT INTO keep VALUES (1, 'a'), (2, 'b')", "C:INSERT 0 2");
    try twinRun("CREATE SEQUENCE keep_s", "C:CREATE SEQUENCE");
    try twinRun("CREATE FUNCTION mark_v() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.v := NEW.v || '+'; RETURN NEW; END $$", "C:CREATE FUNCTION");
    try twinRun("CREATE FUNCTION mark_stmt() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$", "C:CREATE FUNCTION");
    try twinRun("BEGIN", "C:BEGIN");
    try twinRun("INSERT INTO keep VALUES (3, 'c')", "C:INSERT 0 1");
    try twinRun("UPDATE keep SET v = v || '!' WHERE id <= 2", "C:UPDATE 2");
    try twinRun("SELECT nextval('keep_s')", "T:nextval;1 C:SELECT 1");
    try twinRun("DELETE FROM keep WHERE id = 1", "C:DELETE 1");
    try twinRun("COMMIT", "C:COMMIT");
    try check(twin_commits == 6);
    try steps(&durable_scenario);
    try sameOnReplica("SELECT id, v FROM keep ORDER BY id");
    try sameOnReplica("SELECT a FROM mix_c");
    try sameOnReplica("SELECT relname, relkind, relpersistence FROM pg_class WHERE relnamespace = 2200 ORDER BY 1");
    try expectRows(&replica, "SELECT count(*) FROM pg_class WHERE relpersistence = 't'", "0");
    try expectRows(&replica, "SELECT count(*) FROM pg_trigger", "0");
    try expectRows(&replica, "SELECT count(*) FROM pg_policy", "0");
    try journalLacks(&.{ "only_", "mix_t", "mix_keep", "scratch", "value" });
}

/// Another session's pg_temp_N (its name read from the catalog, as a
/// client would): reads and writes are 0A000, creating there 42P16.
fn otherSessions() !void {
    try reset();
    try steps(&.{.{ 1, "CREATE TEMP TABLE dyn (z int)", "C:CREATE TABLE" }});
    const named = try run(1, "SELECT nspname FROM pg_namespace WHERE oid = pg_my_temp_schema()");
    try check(std.mem.startsWith(u8, named, "T:nspname;pg_temp_"));
    var schema_buffer: [32]u8 = undefined;
    const end = std.mem.indexOfScalarPos(u8, named, 10, ' ') orelse return error.MalformedFrame;
    const schema = schema_buffer[0 .. end - 10];
    @memcpy(schema, named[10..end]);
    // Checked against native PostgreSQL 18.7 with its pg_temp_N name.
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "SELECT * FROM ", ".dyn", "E:0A000" },
        .{ "INSERT INTO ", ".dyn VALUES (1)", "E:0A000" },
        .{ "CREATE TABLE ", ".x (a int)", "E:42P16" },
        .{ "CREATE TEMP TABLE ", ".x (a int)", "E:42P16" },
        .{ "CREATE VIEW ", ".v AS SELECT 1", "E:42P16" },
        .{ "CREATE SEQUENCE ", ".s", "E:42P16" },
    };
    var source_buffer: [128]u8 = undefined;
    for (cases) |case| {
        const source = source_buffer[0 .. case[0].len + schema.len + case[1].len];
        @memcpy(source[0..case[0].len], case[0]);
        @memcpy(source[case[0].len..][0..schema.len], schema);
        @memcpy(source[case[0].len + schema.len ..], case[1]);
        const got = try run(0, source);
        if (!std.mem.eql(u8, got, case[2])) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, case[2] });
        try check(std.mem.eql(u8, got, case[2]));
    }
    try steps(&.{.{ 1, "SELECT * FROM dyn", "T:z C:SELECT 0" }});
}

/// Claiming pg_temp_N is transactional (PostgreSQL's AtEOXact_Namespace and
/// AtEOSubXact_Namespace; checked against native PostgreSQL 18.7): a rolled
/// back transaction, or a savepoint rolled back past the claim, leaves no
/// temporary schema, and other sessions see only a committed one.
/// RAMSQL's inventory runs each case in BEGIN and disconnects, so a
/// leftover pg_temp_N broke PG.CATALOG's pg_namespace listing.
fn claimRollback() !void {
    try reset();
    const listed = "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'pg_temp_%'";
    const toast = "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'pg_toast_temp_%'";
    try steps(&.{
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE TEMP TABLE x (a int)", "C:CREATE TABLE" },
        .{ 0, listed, "T:count;1 C:SELECT 1" },
        .{ 1, listed, "T:count;0 C:SELECT 1" },
        .{ 0, "ROLLBACK", "C:ROLLBACK" },
        .{ 0, listed, "T:count;0 C:SELECT 1" },
        .{ 0, toast, "T:count;0 C:SELECT 1" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "SAVEPOINT s", "C:SAVEPOINT" },
        .{ 0, "CREATE TEMP TABLE x (a int)", "C:CREATE TABLE" },
        .{ 0, "ROLLBACK TO s", "C:ROLLBACK" },
        .{ 0, listed, "T:count;0 C:SELECT 1" },
        .{ 0, "CREATE TEMP TABLE y (a int)", "C:CREATE TABLE" },
        .{ 1, listed, "T:count;0 C:SELECT 1" },
        .{ 0, "COMMIT", "C:COMMIT" },
        .{ 0, listed, "T:count;1 C:SELECT 1" },
        .{ 1, listed, "T:count;1 C:SELECT 1" },
        // pg_toast_temp_N comes with it at the next OID, owned by the
        // bootstrap superuser; it is another session's for session 1 only.
        .{ 0, toast, "T:count;1 C:SELECT 1" },
        .{ 0, "SELECT n.oid::bigint - pg_my_temp_schema()::bigint, n.nspowner = 10, n.nspacl IS NULL FROM pg_namespace n WHERE n.nspname LIKE 'pg_toast_temp_%'", "T:?column?,?column?,?column?;1|t|t C:SELECT 1" },
        .{ 0, "SELECT pg_is_other_temp_schema(oid) FROM pg_namespace WHERE nspname LIKE 'pg_toast_temp_%'", "T:pg_is_other_temp_schema;f C:SELECT 1" },
        .{ 1, "SELECT pg_is_other_temp_schema(oid) FROM pg_namespace WHERE nspname LIKE 'pg_toast_temp_%'", "T:pg_is_other_temp_schema;t C:SELECT 1" },
        .{ 0, "SELECT count(*) FROM information_schema.schemata WHERE schema_name LIKE 'pg_toast_temp_%'", "T:count;1 C:SELECT 1" },
        .{ 0, "SELECT count(*) FROM pg_namespace WHERE oid = (SELECT nspname FROM pg_namespace WHERE nspname LIKE 'pg_toast_temp_%')::regnamespace", "T:count;1 C:SELECT 1" },
    });
}

fn countRows(index: usize, source: []const u8, want: []const u8) !void {
    const got = try run(index, source);
    if (!std.mem.eql(u8, got, want)) std.debug.print("{d}> {s}\n  got  {s}\n  want {s}\n", .{ index, source, got, want });
    try check(std.mem.eql(u8, got, want));
}

/// The session end drops its relations in a transaction of its own; with
/// no transaction slot free the schema stays orphaned (nobody resolves
/// into it) until the next claim of a temporary schema empties it.
/// Temporary schemas and relations are bounded (Config.temp_sessions,
/// Config.temp_relations: 54000).
fn sessionEnd() !void {
    try reset();
    try steps(&.{
        .{ 0, "CREATE TEMP TABLE gone_a (a int)", "C:CREATE TABLE" },
        .{ 0, "CREATE TEMP SEQUENCE gone_s", "C:CREATE SEQUENCE" },
        .{ 0, "CREATE TEMP VIEW gone_v AS SELECT a FROM gone_a", "C:CREATE VIEW" },
    });
    try countRows(1, "SELECT count(*) FROM pg_class WHERE relname LIKE 'gone%'", "T:count;3 C:SELECT 1");
    const before = replayed;
    store.database.session_state = null;
    var held: [config.transactions]u16 = undefined;
    for (&held) |*slot| slot.* = try store.database.begin();
    conns[0].disconnect();
    var orphans: usize = 0;
    for (&store.database.temp_spaces) |*space| orphans += @intFromBool(space.orphaned and space.session == 0);
    try check(orphans == 1);
    store.database.session_state = null;
    for (held) |slot| store.database.abort(slot);
    try countRows(1, "SELECT count(*) FROM pg_class WHERE relname LIKE 'gone%'", "T:count;3 C:SELECT 1");
    try countRows(1, "SELECT * FROM gone_a", "E:42P01");
    try countRows(1, "CREATE TEMP TABLE fresh (a int)", "C:CREATE TABLE");
    try countRows(1, "SELECT count(*) FROM pg_class WHERE relname LIKE 'gone%'", "T:count;0 C:SELECT 1");
    try check(replayed == before);
    // Config.temp_relations relations per schema (sequences and views
    // count), then 54000.
    try startup(0);
    var name_buffer: [64]u8 = undefined;
    for (0..config.temp_relations) |index| {
        const prefix = "CREATE TEMP TABLE cap_";
        @memcpy(name_buffer[0..prefix.len], prefix);
        name_buffer[prefix.len] = @intCast('a' + index / 10);
        name_buffer[prefix.len + 1] = @intCast('a' + index % 10);
        const suffix = " (a int)";
        @memcpy(name_buffer[prefix.len + 2 ..][0..suffix.len], suffix);
        try countRows(0, name_buffer[0 .. prefix.len + 2 + suffix.len], "C:CREATE TABLE");
    }
    try countRows(0, "CREATE TEMP TABLE cap_over (a int)", "E:54000");
    try countRows(0, "CREATE TEMP SEQUENCE cap_seq", "E:54000");
    try countRows(0, "CREATE TEMP VIEW cap_view AS SELECT 1", "E:54000");
    try countRows(0, "DROP TABLE cap_aa", "C:DROP TABLE");
    try countRows(0, "CREATE TEMP SEQUENCE cap_seq", "C:CREATE SEQUENCE");
    // Config.temp_sessions schemas at once (sessions 0, 1 and 2), then 54000.
    try countRows(2, "CREATE TEMP TABLE third (a int)", "C:CREATE TABLE");
    try countRows(3, "CREATE TEMP TABLE fourth (a int)", "E:54000");
    try countRows(3, "SELECT pg_my_temp_schema()", "T:pg_my_temp_schema;0 C:SELECT 1");
    conns[2].disconnect();
    try countRows(3, "CREATE TEMP TABLE fourth (a int)", "C:CREATE TABLE");
    try check(replayed == before);
}

/// Checkpoint images hold the permanent relations only and restore like
/// the replica; a database copy orphans the temporary schemas it copies.
fn checkpointAndCopy() !void {
    try reset();
    try steps(&.{
        .{ 0, "CREATE TEMP TABLE before_perm (a int PRIMARY KEY, b text)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO before_perm VALUES (1, 'temporary row')", "C:INSERT 0 1" },
        .{ 0, "CREATE TABLE durable (id int PRIMARY KEY, v text)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO durable VALUES (1, 'one'), (2, 'two')", "C:INSERT 0 2" },
        .{ 0, "CREATE TEMP SEQUENCE after_seq", "C:CREATE SEQUENCE" },
        .{ 0, "SELECT nextval('after_seq')", "T:nextval;1 C:SELECT 1" },
        .{ 1, "CREATE TEMP TABLE after_perm (c int)", "C:CREATE TABLE" },
    });
    // Detached reads serve sessions without a temporary schema only.
    try check(!conns[0].detachedReadEligible() and !conns[1].detachedReadEligible() and conns[2].detachedReadEligible());
    image.used = 0;
    store.database.session_state = null;
    try DB.BaseSnapshot.write(&store.database, &image, &image_scratch);
    for ([_][]const u8{ "before_perm", "after_seq", "after_perm", "temporary row" }) |name| {
        try check(std.mem.indexOf(u8, image.bytes[0..image.used], name) == null);
    }
    restored = .{};
    try DB.BaseSnapshot.restore(&restored, &image, store.database.csn, &image_scratch, &scratch);
    try expectRows(&restored, "SELECT id, v FROM durable ORDER BY id", "1|one;2|two");
    try expectRows(&restored, "SELECT count(*) FROM pg_class WHERE relpersistence = 't'", "0");
    try sameOnReplica("SELECT relname FROM pg_class WHERE relnamespace = 2200 ORDER BY 1");
    // A copy has no sessions: its temporary schemas are orphaned, so no
    // session of the copy resolves into them, and the first claim there
    // empties them.
    restored = .{};
    store.database.session_state = null;
    restored.copyFrom(&store.database);
    copy_state = .{};
    restored.session_state = &copy_state;
    const slot = try restored.begin();
    try restored.statement(slot, "SELECT count(*) FROM pg_class WHERE relpersistence = 't'", &result, .{});
    // before_perm, its pkey, after_seq, after_perm, and before_perm's TOAST
    // table and index (text column): PostgreSQL gives a temporary table's
    // TOAST relations its persistence, so they count too.
    try check(result.row(0)[0].integer == 6);
    if (restored.statement(slot, "SELECT * FROM before_perm", &result, .{})) |_| return error.OrphanVisible else |err| try check(err == error.TableNotFound);
    restored.abort(slot);
    const create = try restored.begin();
    try restored.statement(create, "CREATE TEMP TABLE copy_temp (a int)", &result, .{});
    try restored.statement(create, "SELECT count(*) FROM pg_class WHERE relpersistence = 't'", &result, .{});
    try check(result.row(0)[0].integer == 1);
    restored.publishCommit(create);
    restored.endSession();
    restored.session_state = null;
    try expectRows(&restored, "SELECT count(*) FROM pg_class WHERE relpersistence = 't'", "0");
}

const routine_scenario = [_]Step{
        // Temporary relations created by routines
        .{ 0, "CREATE FUNCTION make_scratch() RETURNS int LANGUAGE plpgsql AS $$ BEGIN CREATE TEMP TABLE scratch (n int); INSERT INTO scratch VALUES (1), (2); RETURN (SELECT count(*) FROM scratch); END $$", "C:CREATE FUNCTION" },
        .{ 0, "SELECT make_scratch()", "T:make_scratch;2 C:SELECT 1" },
        .{ 0, "SELECT make_scratch()", "E:42P07" },
        .{ 0, "SELECT relpersistence, count(*) FROM pg_class WHERE relname = 'scratch' GROUP BY 1", "T:relpersistence,count;t|1 C:SELECT 1" },
        .{ 1, "SELECT make_scratch()", "T:make_scratch;2 C:SELECT 1" },
        .{ 1, "SELECT n FROM scratch ORDER BY n", "T:n;1;2 C:SELECT 2" },
        .{ 0, "\\mark", "" },
        .{ 0, "DO $$ BEGIN CREATE TEMP TABLE do_tmp AS SELECT 2 AS k; INSERT INTO do_tmp VALUES (3); END $$", "C:DO" },
        .{ 0, "SELECT k FROM do_tmp ORDER BY k", "T:k;2;3 C:SELECT 2" },
        .{ 0, "\\unchanged", "" },
        .{ 0, "CREATE PROCEDURE fill_scratch(v int) LANGUAGE sql AS $$ INSERT INTO scratch VALUES (v) $$", "C:CREATE PROCEDURE" },
        .{ 0, "CALL fill_scratch(7)", "C:CALL" },
        .{ 0, "SELECT n FROM scratch ORDER BY n", "T:n;1;2;7 C:SELECT 3" },
};

/// Temporary relations created and used by PL/pgSQL functions, DO blocks
/// and SQL procedures, per session and never durable.
fn temporaryRoutines() !void {
    try reset();
    try steps(&routine_scenario);
    try journalLacks(&.{ "do_tmp" });
    try expectRows(&replica, "SELECT count(*) FROM pg_class WHERE relpersistence = 't'", "0");
}

const proc_scenario = [_]Step{
        // ON COMMIT actions at a COMMIT inside a procedure
        .{ 0, "CREATE TABLE pc_log (step int, n int)", "C:CREATE TABLE" },
        .{ 0, "CREATE TEMP TABLE pc_del (a int) ON COMMIT DELETE ROWS", "C:CREATE TABLE" },
        .{ 0, "CREATE PROCEDURE pc_proc() LANGUAGE plpgsql AS $$ BEGIN INSERT INTO pc_del VALUES (1); INSERT INTO pc_log SELECT 1, count(*) FROM pc_del; COMMIT; INSERT INTO pc_log SELECT 2, count(*) FROM pc_del; CREATE TEMP TABLE pc_drop (b int) ON COMMIT DROP; INSERT INTO pc_drop VALUES (2); INSERT INTO pc_log SELECT 3, count(*) FROM pc_drop; COMMIT; INSERT INTO pc_log SELECT 4, count(*) FROM pg_class WHERE relname = 'pc_drop'; INSERT INTO pc_del VALUES (5); END $$", "C:CREATE PROCEDURE" },
        .{ 0, "CALL pc_proc()", "C:CALL" },
        .{ 0, "SELECT step, n FROM pc_log ORDER BY step", "T:step,n;1|1;2|0;3|1;4|0 C:SELECT 4" },
        .{ 0, "SELECT count(*) FROM pc_del", "T:count;0 C:SELECT 1" },
        .{ 0, "SELECT * FROM pc_drop", "E:42P01" },
        .{ 0, "CREATE PROCEDURE pc_late() LANGUAGE plpgsql AS $$ BEGIN CREATE TEMP TABLE pc_gone (c int) ON COMMIT DROP; COMMIT; INSERT INTO pc_gone VALUES (1); END $$", "C:CREATE PROCEDURE" },
        .{ 0, "CALL pc_late()", "E:42P01" },
        .{ 0, "SELECT count(*) FROM pg_class WHERE relname = 'pc_gone'", "T:count;0 C:SELECT 1" },
        .{ 0, "CREATE INDEX pc_del_a ON pc_del (a)", "C:CREATE INDEX" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "INSERT INTO pc_del VALUES (3), (1), (2)", "C:INSERT 0 3" },
        .{ 0, "SELECT a FROM pc_del WHERE a >= 2 ORDER BY a", "T:a;2;3 C:SELECT 2" },
        .{ 0, "COMMIT", "C:COMMIT" },
        .{ 0, "SELECT a FROM pc_del WHERE a >= 2 ORDER BY a", "T:a C:SELECT 0" },
};

/// ON COMMIT DELETE ROWS and DROP also run at a COMMIT inside a CALL (the
/// store's statement transaction hook), and an index on a temporary table
/// serves ordered reads; the replica sees the permanent rows only.
fn procedureCommits() !void {
    try reset();
    try steps(&proc_scenario);
    try sameOnReplica("SELECT step, n FROM pc_log ORDER BY step");
    try expectRows(&replica, "SELECT count(*) FROM pg_class WHERE relpersistence = 't'", "0");
}

const composite_scenario = [_]Step{
        // A composite type is durable; its use in a temporary table is not
        .{ 0, "CREATE TYPE pair AS (x int, y text)", "C:CREATE TYPE" },
        .{ 0, "\\mark", "" },
        .{ 0, "CREATE TEMP TABLE tcomp (id int PRIMARY KEY, p pair)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO tcomp VALUES (1, ROW(2, 'two')), (2, NULL)", "C:INSERT 0 2" },
        .{ 0, "UPDATE tcomp SET p = ROW(3, 'three') WHERE id = 2", "C:UPDATE 1" },
        .{ 0, "SELECT id, p, (p).x FROM tcomp ORDER BY id", "T:id,p,x;1|(2,two)|2;2|(3,three)|3 C:SELECT 2" },
        .{ 0, "CREATE TEMP TABLE tcomp_copy AS SELECT p FROM tcomp", "C:SELECT 2" },
        .{ 0, "SELECT (p).y FROM tcomp_copy ORDER BY 1", "T:y;three;two C:SELECT 2" },
        .{ 0, "DELETE FROM tcomp WHERE (p).x = 2", "C:DELETE 1" },
        .{ 0, "\\unchanged", "" },
        .{ 1, "CREATE TABLE pcomp (id int, p pair)", "C:CREATE TABLE" },
        .{ 1, "INSERT INTO pcomp VALUES (1, ROW(9, 'nine'))", "C:INSERT 0 1" },
        .{ 1, "\\disconnect", "" },
        .{ 0, "\\disconnect", "" },
        .{ 0, "\\connect", "" },
        .{ 0, "SELECT count(*) FROM pg_class WHERE relname LIKE 'tcomp%'", "T:count;0 C:SELECT 1" },
        .{ 0, "SELECT id, p FROM pcomp", "T:id,p;1|(9,nine) C:SELECT 1" },
};

/// A composite type is a durable object; a temporary table using it (rows
/// carrying record values included) writes no record, and the permanent
/// table using it replicates.
fn compositeTemporary() !void {
    try reset();
    try steps(&composite_scenario);
    try sameOnReplica("SELECT id, p FROM pcomp");
    try expectRows(&replica, "SELECT count(*) FROM pg_class WHERE relpersistence = 't'", "0");
    try journalLacks(&.{ "tcomp", "three", "two" });
}

const privilege_scenario = [_]Step{
        // TEMP privilege on the database: no CREATE on the schema needed
        .{ 0, "CREATE ROLE w5_temp_user", "C:CREATE ROLE" },
        .{ 0, "CREATE TABLE shared (a int)", "C:CREATE TABLE" },
        .{ 0, "SET ROLE w5_temp_user", "C:SET" },
        .{ 0, "CREATE TABLE nope (a int)", "E:42501" },
        .{ 0, "CREATE TEMP TABLE mine (a int PRIMARY KEY, b text)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO mine VALUES (1, 'x'), (2, 'y')", "C:INSERT 0 2" },
        .{ 0, "UPDATE mine SET b = 'z' WHERE a = 2", "C:UPDATE 1" },
        .{ 0, "CREATE TABLE pg_temp.mine_too (b int)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO mine_too SELECT a FROM mine", "C:INSERT 0 2" },
        .{ 0, "SELECT a, b FROM mine ORDER BY a", "T:a,b;1|x;2|z C:SELECT 2" },
        .{ 0, "SELECT count(*) FROM mine_too", "T:count;2 C:SELECT 1" },
        .{ 0, "SELECT * FROM shared", "E:42501" },
        .{ 0, "SELECT table_name, table_type FROM information_schema.tables WHERE table_name LIKE 'mine%' ORDER BY 1", "T:table_name,table_type;mine|LOCAL TEMPORARY;mine_too|LOCAL TEMPORARY C:SELECT 2" },
        .{ 0, "SELECT count(*) FROM information_schema.schemata WHERE schema_name = (SELECT nspname FROM pg_namespace WHERE oid = pg_my_temp_schema())", "T:count;1 C:SELECT 1" },
        .{ 0, "SELECT relname, pg_get_userbyid(relowner) FROM pg_class WHERE relname IN ('mine', 'mine_too') ORDER BY 1", "T:relname,pg_get_userbyid;mine|w5_temp_user;mine_too|w5_temp_user C:SELECT 2" },
        .{ 0, "DROP TABLE mine_too", "C:DROP TABLE" },
        .{ 0, "RESET ROLE", "C:RESET" },
        .{ 0, "SELECT count(*) FROM mine", "T:count;2 C:SELECT 1" },
        // TEMPORARY revoked from PUBLIC: 42501 when the schema would be
        // made, and on every later CREATE there (pg_namespace_aclmask);
        // reads and writes of existing temporary tables go on
        .{ 1, "CREATE ROLE w5t_r", "C:CREATE ROLE" },
        .{ 1, "REVOKE TEMPORARY ON DATABASE w5_temp FROM PUBLIC", "C:REVOKE" },
        .{ 1, "SET ROLE w5t_r", "C:SET" },
        .{ 1, "CREATE TEMP TABLE t_denied (a int)", "E:42501" },
        .{ 1, "CREATE TABLE pg_temp.t_denied (a int)", "E:42501" },
        .{ 1, "CREATE TEMP VIEW v_denied AS SELECT 1", "E:42501" },
        .{ 1, "CREATE TEMP SEQUENCE s_denied", "E:42501" },
        .{ 1, "CREATE COLLATION pg_temp.c_denied (provider = libc, locale = 'C')", "E:42501" },
        .{ 1, "SELECT pg_my_temp_schema()", "T:pg_my_temp_schema;0 C:SELECT 1" },
        .{ 1, "RESET ROLE", "C:RESET" },
        .{ 1, "GRANT TEMP ON DATABASE w5_temp TO w5t_r", "C:GRANT" },
        .{ 1, "SET ROLE w5t_r", "C:SET" },
        .{ 1, "CREATE TEMP TABLE t_ok (a int)", "C:CREATE TABLE" },
        .{ 1, "RESET ROLE", "C:RESET" },
        .{ 1, "REVOKE TEMP ON DATABASE w5_temp FROM w5t_r", "C:REVOKE" },
        .{ 1, "SET ROLE w5t_r", "C:SET" },
        .{ 1, "CREATE TEMP TABLE t_after (a int)", "E:42501" },
        .{ 1, "CREATE TEMP VIEW v_after AS SELECT 1", "E:42501" },
        .{ 1, "INSERT INTO t_ok VALUES (1)", "C:INSERT 0 1" },
        .{ 1, "SELECT count(*) FROM t_ok", "T:count;1 C:SELECT 1" },
        .{ 1, "RESET ROLE", "C:RESET" },
        .{ 1, "CREATE TEMP TABLE t_super (a int)", "C:CREATE TABLE" },
        .{ 1, "GRANT TEMPORARY ON DATABASE w5_temp TO PUBLIC", "C:GRANT" },
        .{ 1, "DROP TABLE t_ok", "C:DROP TABLE" },
        .{ 1, "DROP TABLE t_super", "C:DROP TABLE" },
};

/// A role without CREATE on public creates temporary relations: TEMP on
/// the database (PUBLIC's) is what pg_temp needs, with no schema check.
/// Checked against native PostgreSQL 18.7 (database w5_temp).
fn temporaryPrivileges() !void {
    try reset();
    try steps(&privilege_scenario);
    try expectRows(&replica, "SELECT count(*) FROM pg_class WHERE relpersistence = 't'", "0");
    // The temporary tables' owner rows are not durable either.
    try journalLacks(&.{"mine"});
}

const alter_scenario = [_]Step{
        // ALTER COLUMN TYPE and DROP COLUMN CASCADE on temporary tables
        .{ 0, "CREATE TABLE alt_keep (id int PRIMARY KEY, n int)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO alt_keep VALUES (1, 10)", "C:INSERT 0 1" },
        .{ 0, "\\mark", "" },
        .{ 0, "CREATE TEMP TABLE alt_t (id int PRIMARY KEY, n int NOT NULL, s text)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO alt_t VALUES (1, 10, 'a'), (2, 20, 'b')", "C:INSERT 0 2" },
        .{ 0, "ALTER TABLE alt_t ALTER COLUMN n TYPE bigint", "C:ALTER TABLE" },
        .{ 0, "ALTER TABLE alt_t ALTER COLUMN s TYPE varchar(5)", "C:ALTER TABLE" },
        .{ 0, "CREATE TEMP VIEW alt_v AS SELECT id, s FROM alt_t", "C:CREATE VIEW" },
        // NOTICE 00000 "drop cascades to view alt_v" (messages lane)
        .{ 0, "ALTER TABLE alt_t DROP COLUMN s CASCADE", "C:ALTER TABLE N:NOTICE:00000" },
        .{ 0, "SELECT id, n, pg_typeof(n) FROM alt_t ORDER BY id", "T:id,n,pg_typeof;1|10|bigint;2|20|bigint C:SELECT 2" },
        .{ 0, "SELECT count(*) FROM pg_class WHERE relname = 'alt_v'", "T:count;0 C:SELECT 1" },
        .{ 0, "SELECT contype, count(*) FROM pg_constraint WHERE conrelid = 'alt_t'::regclass GROUP BY 1 ORDER BY 1", "T:contype,count;n|2;p|1 C:SELECT 2" },
        .{ 0, "\\unchanged", "" },
        .{ 0, "ALTER TABLE alt_keep ALTER COLUMN n TYPE bigint", "C:ALTER TABLE" },
        .{ 0, "SELECT id, n, pg_typeof(n) FROM alt_keep", "T:id,n,pg_typeof;1|10|bigint C:SELECT 1" },
        // Temporary schemas are not user schemas
        .{ 0, "CREATE SCHEMA pg_temp", "E:42939" },
        .{ 0, "CREATE SCHEMA pg_temp_1", "E:42939" },
        .{ 0, "CREATE SCHEMA pg_temp CREATE TABLE x (a int)", "E:42939" },
};

/// ALTER COLUMN TYPE (op 105 when durable) and DROP COLUMN ... CASCADE on
/// a temporary table publish nothing; its NOT NULL constraints show in
/// pg_constraint; a temporary schema name is no user schema (42939).
fn temporaryAlters() !void {
    try reset();
    try steps(&alter_scenario);
    try sameOnReplica("SELECT id, n, pg_typeof(n) FROM alt_keep");
    try expectRows(&replica, "SELECT count(*) FROM pg_class WHERE relpersistence = 't'", "0");
    try journalLacks(&.{"alt_t"});
}

// ---- DML gaps: RETURNING subqueries, multi-column IN, three-part names

const dml_scenario = [_]Step{
        .{ 0, "CREATE TABLE r (id int PRIMARY KEY, v text, n int)", "C:CREATE TABLE" },
        .{ 0, "CREATE TABLE s (id int, w text)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO s VALUES (1, 'one'), (2, 'two'), (2, 'deux'), (NULL, 'null')", "C:INSERT 0 4" },
        .{ 0, "INSERT INTO r VALUES (1, 'a', 10), (2, 'b', 20) RETURNING id, (SELECT w FROM s WHERE s.id = r.id LIMIT 1) AS w", "T:id,w;1|one;2|two C:INSERT 0 2" },
        .{ 0, "INSERT INTO r VALUES (3, 'c', 30) RETURNING (SELECT count(*) FROM s) AS c, (SELECT max(n) FROM r) AS m", "T:c,m;4|20 C:INSERT 0 1" },
        .{ 0, "UPDATE r SET n = n + 1 WHERE id <= 2 RETURNING id, n, (SELECT count(*) FROM s WHERE s.id = r.id) AS c", "T:id,n,c;1|11|1;2|21|2 C:UPDATE 2" },
        .{ 0, "UPDATE r SET v = 'x' WHERE id = 3 RETURNING id, (SELECT v FROM r WHERE id = 3) AS old_v, EXISTS (SELECT 1 FROM s WHERE s.id = r.id) AS e", "T:id,old_v,e;3|c|f C:UPDATE 1" },
        .{ 0, "DELETE FROM r WHERE id = 3 RETURNING id, (SELECT count(*) FROM r) AS before_count, id IN (SELECT id FROM s) AS i", "T:id,before_count,i;3|3|\\N C:DELETE 1" },
        .{ 0, "UPDATE r SET n = 0 WHERE id = 1 RETURNING (SELECT w FROM s WHERE s.id = 2)", "E:21000" },
        .{ 0, "SELECT id, v, n FROM r ORDER BY id", "T:id,v,n;1|a|11;2|b|21 C:SELECT 2" },
        .{ 0, "INSERT INTO r VALUES (4, 'd', 40) RETURNING (SELECT id FROM s)", "E:21000" },
        .{ 0, "SELECT id, n FROM r ORDER BY id", "T:id,n;1|11;2|21 C:SELECT 2" },
        .{ 0, "SELECT (1::bigint, 'a'::varchar) IN (SELECT id, v FROM r), (2.0, 'b') IN (SELECT id, v FROM r), (2, 'b') NOT IN (SELECT id, v FROM r)", "T:?column?,?column?,?column?;t|t|f C:SELECT 1" },
        .{ 0, "SELECT id FROM r WHERE (id, 'one') IN (SELECT s.id, s.w FROM s) ORDER BY id", "T:id;1 C:SELECT 1" },
        .{ 0, "SELECT id, (id, v) IN (SELECT s.id, s.w FROM s WHERE s.id = r.id) FROM r ORDER BY id", "T:id,?column?;1|f;2|f C:SELECT 2" },
        .{ 0, "CREATE TABLE p (a int, b int)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO p VALUES (1, 1), (1, 2), (2, NULL), (NULL, 1), (3, 3)", "C:INSERT 0 5" },
        .{ 0, "CREATE TABLE q (x int, y int)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO q VALUES (1, 1), (2, 2), (NULL, 3), (3, NULL)", "C:INSERT 0 4" },
        .{ 0, "SELECT a, b, (a, b) IN (SELECT x, y FROM q) AS in_q, (a, b) NOT IN (SELECT x, y FROM q) AS not_in_q FROM p ORDER BY a NULLS LAST, b NULLS LAST", "T:a,b,in_q,not_in_q;1|1|t|f;1|2|f|t;2|\\N|\\N|\\N;3|3|\\N|\\N;\\N|1|\\N|\\N C:SELECT 5" },
        .{ 0, "SELECT a, b FROM p WHERE (a, b) IN (SELECT x, y FROM q) ORDER BY 1, 2", "T:a,b;1|1 C:SELECT 1" },
        .{ 0, "SELECT a, b FROM p WHERE (a, b) NOT IN (SELECT x, y FROM q) ORDER BY 1, 2", "T:a,b;1|2 C:SELECT 1" },
        .{ 0, "SELECT a, b FROM p WHERE (a, b) NOT IN (SELECT x, y FROM q WHERE x IS NOT NULL AND y IS NOT NULL) ORDER BY 1, 2", "T:a,b;1|2;3|3 C:SELECT 2" },
        .{ 0, "SELECT (1, 2) IN (SELECT x, y FROM q WHERE false), (1, 2) NOT IN (SELECT x, y FROM q WHERE false)", "T:?column?,?column?;f|t C:SELECT 1" },
        .{ 0, "SELECT (1, NULL) IN (SELECT 1, 2), (1, NULL) NOT IN (SELECT 1, 2), (1, NULL) IN (SELECT 2, 2), (1, NULL) NOT IN (SELECT 2, 2)", "T:?column?,?column?,?column?,?column?;\\N|\\N|f|t C:SELECT 1" },
        .{ 0, "SELECT (1, 2) IN (SELECT x FROM q)", "E:42601" },
        .{ 0, "SELECT (1, 2, 3) IN (SELECT x, y FROM q)", "E:42601" },
        .{ 0, "SELECT 1 IN (SELECT x, y FROM q)", "E:42601" },
        .{ 0, "SELECT (1, 'a') IN (SELECT x, y FROM q)", "E:22P02" },
        .{ 0, "SELECT (1, 2) = ANY (SELECT x, y FROM q), (1, 2) <> ALL (SELECT x, y FROM q)", "T:?column?,?column?;f|t C:SELECT 1" },
        .{ 0, "SELECT ROW(1, 1) IN (SELECT x, y FROM q)", "T:?column?;t C:SELECT 1" },
        .{ 0, "UPDATE p SET b = 9 WHERE (a, b) IN (SELECT x, y FROM q)", "C:UPDATE 1" },
        .{ 0, "WITH d AS (DELETE FROM p WHERE (a, b) NOT IN (SELECT x, y FROM q WHERE y IS NOT NULL) RETURNING a, b) SELECT a, b FROM d ORDER BY a, b", "T:a,b;1|2;1|9 C:SELECT 2" },
        .{ 0, "SELECT a, b FROM p ORDER BY 1 NULLS LAST, 2 NULLS LAST", "T:a,b;2|\\N;3|3;\\N|1 C:SELECT 3" },
        .{ 0, "SELECT public.p.a FROM p ORDER BY 1 LIMIT 1", "T:a;2 C:SELECT 1" },
        .{ 0, "SELECT nosuch.p.a FROM p", "E:42P01" },
        .{ 0, "SELECT pg_catalog.p.a FROM p", "E:42P01" },
        .{ 0, "SELECT public.p.nosuch FROM p", "E:42703" },
        .{ 0, "SELECT public.q.x FROM p", "E:42P01" },
        .{ 0, "CREATE SCHEMA s2", "C:CREATE SCHEMA" },
        .{ 0, "CREATE TABLE s2.p (a int)", "C:CREATE TABLE" },
        .{ 0, "SELECT s2.p.a FROM p", "E:42P01" },
        .{ 0, "SELECT public.p.a FROM s2.p", "E:42P01" },
        .{ 0, "SELECT s2.p.a FROM s2.p", "T:a C:SELECT 0" },
        .{ 0, "SELECT public.p.a, s2.p.a FROM public.p, s2.p", "T:a,a C:SELECT 0" },
        .{ 0, "UPDATE p SET a = a WHERE nosuch.p.a = 1", "E:42P01" },
        .{ 0, "SELECT p.a FROM p AS x", "E:42P01" },
        .{ 0, "SELECT public.x.a FROM p AS x", "E:42P01" },
};

/// RETURNING subqueries read the statement snapshot (rows the statement
/// writes are invisible to them), (a, b) [NOT] IN (SELECT x, y ...) has
/// PostgreSQL's NULL semantics, and a schema.table.column reference must
/// name the FROM item's schema (42P01).
fn dmlGaps() !void {
    try reset();
    try steps(&dml_scenario);
    try sameOnReplica("SELECT id, v, n FROM r ORDER BY id");
    try sameOnReplica("SELECT a, b FROM p ORDER BY a, b");
}

// ---- Collations in pg_temp (B11 wave 6 collations lane on F531)

const collation_scenario = [_]Step{
        // CREATE COLLATION pg_temp.x makes the session's temporary schema
        .{ 0, "\\mark", "" },
        .{ 0, "CREATE COLLATION pg_temp.tcoll (provider = libc, locale = 'C')", "C:CREATE COLLATION" },
        .{ 0, "CREATE COLLATION pg_temp.tcoll (provider = libc, locale = 'C')", "E:42710" },
        .{ 0, "CREATE COLLATION IF NOT EXISTS pg_temp.tcoll (provider = libc, locale = 'C')", "C:CREATE COLLATION N:NOTICE:42710" },
        .{ 0, "SELECT collname, collnamespace = pg_my_temp_schema() FROM pg_collation WHERE collname = 'tcoll'", "T:collname,?column?;tcoll|t C:SELECT 1" },
        .{ 0, "\\unchanged", "" },
        .{ 0, "CREATE COLLATION ucoll (provider = libc, locale = 'C')", "C:CREATE COLLATION" },
        // Temporary tables with user collations, permanent and temporary
        .{ 0, "\\mark", "" },
        .{ 0, "CREATE TEMP TABLE tcoll_tab (s text COLLATE ucoll, t text COLLATE pg_temp.tcoll)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO tcoll_tab VALUES ('b', 'B'), ('a', 'a'), ('B', 'b')", "C:INSERT 0 3" },
        .{ 0, "SELECT s, t FROM tcoll_tab ORDER BY t", "T:s,t;b|B;a|a;B|b C:SELECT 3" },
        .{ 0, "SELECT s FROM tcoll_tab ORDER BY s COLLATE pg_temp.tcoll", "T:s;B;a;b C:SELECT 3" },
        .{ 0, "SELECT s FROM tcoll_tab ORDER BY s COLLATE ucoll", "T:s;B;a;b C:SELECT 3" },
        .{ 0, "SELECT attname, collname FROM pg_attribute a JOIN pg_collation c ON c.oid = a.attcollation WHERE attrelid = 'tcoll_tab'::regclass AND attnum > 0 ORDER BY attnum", "T:attname,collname;s|ucoll;t|tcoll C:SELECT 2" },
        // Never searched unqualified, even with pg_temp on the path
        .{ 0, "SELECT 'x' COLLATE tcoll", "E:42704" },
        .{ 0, "SET search_path = pg_temp, public", "C:SET" },
        .{ 0, "SELECT 'x' COLLATE tcoll", "E:42704" },
        .{ 0, "DROP COLLATION tcoll", "E:42704" },
        .{ 0, "RESET search_path", "C:RESET" },
        // Private to the session
        .{ 1, "SELECT 'x' COLLATE pg_temp.tcoll", "E:3F000" },
        .{ 1, "CREATE TEMP TABLE other_tab (a int)", "C:CREATE TABLE" },
        .{ 1, "SELECT 'x' COLLATE pg_temp.tcoll", "E:42704" },
        // Dependencies, comments, renames; no moves in or out (0A000)
        .{ 0, "DROP COLLATION ucoll", "E:2BP01" },
        .{ 0, "DROP COLLATION pg_temp.tcoll", "E:2BP01" },
        // PostgreSQL adds NOTICE "drop cascades to column t of table
        // tcoll_tab"; DROP COLLATION ... CASCADE raises none yet (any
        // collation, not this lane).
        .{ 0, "DROP COLLATION pg_temp.tcoll CASCADE", "C:DROP COLLATION" },
        .{ 0, "SELECT attname FROM pg_attribute WHERE attrelid = 'tcoll_tab'::regclass AND attnum > 0 AND NOT attisdropped ORDER BY attnum", "T:attname;s C:SELECT 1" },
        .{ 0, "CREATE COLLATION pg_temp.tcoll (provider = libc, locale = 'C')", "C:CREATE COLLATION" },
        .{ 0, "COMMENT ON COLLATION pg_temp.tcoll IS 'temp comment'", "C:COMMENT" },
        .{ 0, "SELECT obj_description(oid, 'pg_collation') FROM pg_collation WHERE collname = 'tcoll'", "T:obj_description;temp comment C:SELECT 1" },
        .{ 0, "ALTER COLLATION pg_temp.tcoll RENAME TO tcoll_r", "C:ALTER COLLATION" },
        .{ 0, "ALTER COLLATION pg_temp.tcoll_r SET SCHEMA public", "E:0A000" },
        .{ 0, "ALTER COLLATION ucoll SET SCHEMA pg_temp", "E:0A000" },
        .{ 0, "ALTER COLLATION pg_temp.tcoll_r SET SCHEMA pg_temp", "C:ALTER COLLATION" },
        .{ 1, "ALTER COLLATION ucoll SET SCHEMA pg_temp", "E:0A000" },
        .{ 0, "SELECT 'b' < 'B' COLLATE pg_temp.tcoll_r, 'b' < 'B' COLLATE ucoll", "T:?column?,?column?;f|f C:SELECT 1" },
        .{ 0, "ALTER TABLE tcoll_tab ADD COLUMN u text COLLATE pg_temp.tcoll_r", "C:ALTER TABLE" },
        .{ 0, "CREATE TEMP VIEW tcoll_v AS SELECT u FROM tcoll_tab", "C:CREATE VIEW" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE COLLATION pg_temp.tcoll_p (provider = libc, locale = 'C')", "C:CREATE COLLATION" },
        .{ 0, "PREPARE TRANSACTION 'temp_coll'", "E:0A000" },
        .{ 0, "SELECT count(*) FROM pg_collation WHERE collname = 'tcoll_p'", "T:count;0 C:SELECT 1" },
        .{ 0, "\\unchanged", "" },
        // Deviations from PostgreSQL 18.7 (docs/SQL_TEMP.md): a permanent
        // column or view of a temporary collation (natively dropped at the
        // session end) fails at COMMIT.
        .{ 0, "CREATE TABLE pcoll (k int, s text COLLATE pg_temp.tcoll_r)", "E:0A000" },
        .{ 0, "CREATE VIEW pcoll_v AS SELECT 'x' COLLATE pg_temp.tcoll_r AS c", "E:0A000" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE TABLE pcoll (k int)", "C:CREATE TABLE" },
        .{ 0, "ALTER TABLE pcoll ADD COLUMN s text COLLATE pg_temp.tcoll_r", "C:ALTER TABLE" },
        .{ 0, "PREPARE TRANSACTION 'perm_coll'", "E:0A000" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE TABLE pcoll (k int, s text COLLATE pg_temp.tcoll_r)", "C:CREATE TABLE" },
        .{ 0, "COMMIT", "E:0A000" },
        .{ 0, "SELECT count(*) FROM pg_class WHERE relname = 'pcoll'", "T:count;0 C:SELECT 1" },
        // Domains and types in pg_temp (temp.sql, round 21): a type name
        // called as a function is a cast, and pg_temp is searched for
        // neither functions nor casts to a bare name.
        .{ 0, "CREATE DOMAIN pg_temp.nonempty AS text CHECK (value <> '')", "C:CREATE DOMAIN" },
        .{ 0, "SELECT nonempty('')", "E:42883" },
        .{ 0, "SELECT pg_temp.nonempty('')", "E:23514" },
        .{ 0, "SELECT ''::nonempty", "E:23514" },
        .{ 0, "SELECT pg_temp.nonempty('a')", "T:nonempty;a C:SELECT 1" },
        .{ 1, "SELECT count(*) FROM pg_type WHERE typname = 'nonempty' AND typnamespace = pg_my_temp_schema()", "T:count;0 C:SELECT 1" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE TYPE pg_temp.twophase_type AS (a int)", "C:CREATE TYPE" },
        .{ 0, "PREPARE TRANSACTION 'twophase_type'", "E:0A000" },
        .{ 0, "\\unchanged", "" },
        // The session end drops its collations and publishes nothing
        .{ 0, "\\disconnect", "" },
        .{ 1, "SELECT count(*) FROM pg_collation WHERE collname LIKE 'tcoll%'", "T:count;0 C:SELECT 1" },
        .{ 1, "SELECT count(*) FROM pg_description WHERE description = 'temp comment'", "T:count;0 C:SELECT 1" },
        .{ 1, "SELECT count(*) FROM pg_type WHERE typname IN ('nonempty', 'twophase_type')", "T:count;0 C:SELECT 1" },
        .{ 0, "\\unchanged", "" },
        .{ 1, "DROP COLLATION ucoll", "C:DROP COLLATION" },
        // temp.sql: pg_temp first in the path makes current_schema()
        // create the temporary schema (fetch_search_path), and PREPARE
        // TRANSACTION then refuses (XACT_FLAGS_ACCESSEDTEMPNAMESPACE).
        .{ 2, "\\disconnect", "" },
        .{ 2, "\\connect", "" },
        .{ 2, "SET search_path TO 'pg_temp'", "C:SET" },
        .{ 2, "BEGIN", "C:BEGIN" },
        .{ 2, "SELECT current_schema() ~ 'pg_temp' AS is_temp_schema", "T:is_temp_schema;t C:SELECT 1" },
        .{ 2, "PREPARE TRANSACTION 'twophase_search'", "E:0A000" },
        .{ 2, "RESET search_path", "C:RESET" },
};

/// Collations in pg_temp (checked against native PostgreSQL 18.7): made
/// with the schema, used by temporary tables beside permanent user
/// collations, never searched unqualified, private to the session, no
/// moves in or out, never durable, dropped at the session end.
fn temporaryCollations() !void {
    try reset();
    try steps(&collation_scenario);
    try sameOnReplica("SELECT collname FROM pg_collation WHERE oid >= 16384 ORDER BY 1");
    try expectRows(&replica, "SELECT count(*) FROM pg_collation WHERE collname LIKE 'tcoll%'", "0");
    try journalLacks(&.{ "tcoll", "temp comment" });
}

// ---- Row types of temporary relations (B11 wave 6 records lane on F531)

const row_type_scenario = [_]Step{
        .{ 0, "\\mark", "" },
        .{ 0, "CREATE TEMP TABLE trow (a int, b text)", "C:CREATE TABLE" },
        .{ 0, "INSERT INTO trow VALUES (1, 'x')", "C:INSERT 0 1" },
        .{ 0, "SELECT t FROM trow t", "T:t;(1,x) C:SELECT 1" },
        .{ 0, "SELECT typname, typtype, typnamespace = pg_my_temp_schema() FROM pg_type WHERE typrelid = 'trow'::regclass", "T:typname,typtype,?column?;trow|c|t C:SELECT 1" },
        .{ 0, "SELECT ROW(2, 'y')::trow", "T:row;(2,y) C:SELECT 1" },
        .{ 0, "SELECT ROW(2, 'y')::pg_temp.trow", "T:row;(2,y) C:SELECT 1" },
        .{ 0, "SELECT '(3,z)'::trow", "T:trow;(3,z) C:SELECT 1" },
        .{ 0, "SELECT 'trow'::regtype::text, 'pg_temp.trow'::regtype::text, 'trow[]'::regtype::text", "T:text,text,text;trow|trow|trow[] C:SELECT 1" },
        .{ 0, "SELECT pg_typeof(ROW(1, 'q')::trow)::text", "T:pg_typeof;trow C:SELECT 1" },
        .{ 0, "SET search_path = public, pg_temp", "C:SET" },
        .{ 0, "SELECT 'trow'::regtype::text", "T:text;trow C:SELECT 1" },
        .{ 0, "RESET search_path", "C:RESET" },
        .{ 1, "SELECT 'pg_temp.trow'::regtype", "E:3F000" },
        .{ 0, "CREATE TEMP TABLE trow_holder (r trow, rs trow[])", "C:CREATE TABLE" },
        // ARRAY[t] into a row-type array column is 42804 for any table
        // (records lane), so the array column stays empty here.
        .{ 0, "INSERT INTO trow_holder (r) SELECT t FROM trow t", "C:INSERT 0 1" },
        .{ 0, "SELECT r, (r).b, rs FROM trow_holder", "T:r,b,rs;(1,x)|x|\\N C:SELECT 1" },
        .{ 0, "\\unchanged", "" },
        // Deviations from PostgreSQL 18.7 (docs/SQL_TEMP.md): permanent
        // definitions of a temporary row type (natively dropped at the
        // session end) fail at COMMIT with 0A000
        .{ 0, "CREATE TABLE prow (k int, r trow)", "E:0A000" },
        .{ 0, "CREATE TABLE prow (k int, r pg_temp.trow)", "E:0A000" },
        .{ 0, "CREATE TABLE prow2 (k int)", "C:CREATE TABLE" },
        .{ 0, "ALTER TABLE prow2 ADD COLUMN rs trow[]", "E:0A000" },
        .{ 0, "CREATE TYPE crow AS (x pg_temp.trow)", "E:0A000" },
        // A domain over it is created and is temporary itself.
        .{ 0, "CREATE DOMAIN drow AS trow", "C:CREATE DOMAIN" },
        .{ 0, "SELECT (ROW(1, 'x')::trow::drow)::text", "T:row;(1,x) C:SELECT 1" },
        // A routine naming a temporary row type is created, as in
        // PostgreSQL, and is temporary itself: never durable, dropped with
        // the temporary schema (PostgreSQL's pg_depend on the type).
        .{ 0, "CREATE FUNCTION frow(r pg_temp.trow) RETURNS int LANGUAGE sql AS 'SELECT 1'", "C:CREATE FUNCTION" },
        .{ 0, "SELECT frow(ROW(1, 'x')::trow)", "T:frow;1 C:SELECT 1" },
        // Unqualified composite fields and routine arguments find the
        // temporary schema's type, as PostgreSQL does.
        .{ 0, "CREATE TYPE crow AS (x trow)", "E:0A000" },
        .{ 0, "CREATE FUNCTION frow2() RETURNS SETOF trow LANGUAGE sql AS 'SELECT * FROM trow'", "C:CREATE FUNCTION" },
        .{ 0, "SELECT * FROM frow2()", "T:a,b;1|x C:SELECT 1" },
        .{ 0, "SELECT count(*) FROM pg_proc WHERE proname IN ('frow', 'frow2')", "T:count;2 C:SELECT 1" },
        .{ 0, "CREATE VIEW vrow AS SELECT ROW(1, 'q')::trow AS r", "E:0A000" },
        .{ 0, "SELECT count(*) FROM pg_class WHERE relname IN ('prow', 'vrow')", "T:count;0 C:SELECT 1" },
        .{ 0, "SELECT count(*) FROM pg_attribute WHERE attrelid = 'prow2'::regclass AND attnum > 0", "T:count;1 C:SELECT 1" },
        .{ 0, "\\mark", "" },
        .{ 0, "\\disconnect", "" },
        .{ 1, "SELECT count(*) FROM pg_type WHERE typname IN ('trow', 'trow_holder')", "T:count;0 C:SELECT 1" },
        .{ 1, "SELECT count(*) FROM pg_proc WHERE proname IN ('frow', 'frow2')", "T:count;0 C:SELECT 1" },
        .{ 0, "\\unchanged", "" },
};

/// Row types of temporary tables (records lane; checked against native
/// PostgreSQL 18.7): usable in the session, in its pg_temp_N, never
/// durable, gone with the session.
fn temporaryRowTypes() !void {
    try reset();
    try steps(&row_type_scenario);
    try expectRows(&replica, "SELECT count(*) FROM pg_type WHERE typname LIKE 'trow%'", "0");
    try journalLacks(&.{"trow"});
}

// ---- Routines and operators in pg_temp (round 16, security lane; temp.sql)

const temp_routine_scenario = [_]Step{
        .{ 0, "CREATE FUNCTION whoami() RETURNS text LANGUAGE sql AS $$ SELECT 'public'::text $$", "C:CREATE FUNCTION" },
        .{ 0, "\\mark", "" },
        .{ 0, "CREATE FUNCTION pg_temp.whoami() RETURNS text LANGUAGE sql AS $$ SELECT 'temp'::text $$", "C:CREATE FUNCTION" },
        .{ 0, "SET search_path = pg_temp, public", "C:SET" },
        // Functions are never found in pg_temp unqualified.
        .{ 0, "SELECT whoami()", "T:whoami;public C:SELECT 1" },
        .{ 0, "SELECT pg_temp.whoami()", "T:whoami;temp C:SELECT 1" },
        .{ 0, "RESET search_path", "C:RESET" },
        .{ 0, "SELECT count(*) FROM pg_proc WHERE proname = 'whoami' AND pronamespace = pg_my_temp_schema()", "T:count;1 C:SELECT 1" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE FUNCTION pg_temp.twophase_func() RETURNS void LANGUAGE sql AS $$ SELECT '2pc_func'::text $$", "C:CREATE FUNCTION" },
        .{ 0, "PREPARE TRANSACTION 'twophase_func'", "E:0A000" },
        .{ 0, "CREATE FUNCTION pg_temp.twophase_func() RETURNS void LANGUAGE sql AS $$ SELECT '2pc_func'::text $$", "C:CREATE FUNCTION" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "DROP FUNCTION pg_temp.twophase_func()", "C:DROP FUNCTION" },
        .{ 0, "PREPARE TRANSACTION 'twophase_func'", "E:0A000" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE OPERATOR pg_temp.@@ (leftarg = int4, rightarg = int4, procedure = int4mi)", "C:CREATE OPERATOR" },
        .{ 0, "PREPARE TRANSACTION 'twophase_operator'", "E:0A000" },
        .{ 0, "CREATE OPERATOR pg_temp.@@ (leftarg = int4, rightarg = int4, procedure = int4mi)", "C:CREATE OPERATOR" },
        .{ 0, "\\unchanged", "" },
        // The session end drops them and publishes nothing.
        .{ 0, "\\disconnect", "" },
        .{ 1, "SELECT count(*) FROM pg_proc WHERE proname IN ('whoami', 'twophase_func')", "T:count;1 C:SELECT 1" },
        .{ 1, "SELECT count(*) FROM pg_operator WHERE oprname = '@@' AND oprnamespace >= 16384", "T:count;0 C:SELECT 1" },
        .{ 0, "\\unchanged", "" },
};

/// Routines and operators created in pg_temp (temp.sql): explicitly
/// qualified calls only, PREPARE TRANSACTION refused, never durable,
/// dropped with the session.
fn temporaryRoutineObjects() !void {
    try reset();
    try steps(&temp_routine_scenario);
    try expectRows(&replica, "SELECT count(*) FROM pg_proc WHERE proname = 'whoami'", "1");
    try journalLacks(&.{ "twophase_func", "'temp'" });
}

fn namespaceRollback() !void {
    try reset();
    // Parse analysis must not publish a schema before execution.
    try conns[0].describe("CREATE TEMP TABLE ns_described(id INT)", &result);
    try steps(&.{
        .{ 0, "SELECT pg_my_temp_schema()", "T:pg_my_temp_schema;0 C:SELECT 1" },
        .{ 0, "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'pg_temp_%'", "T:count;0 C:SELECT 1" },
        .{ 0, "SELECT to_regnamespace('pg_temp') IS NULL,to_regnamespace('pg_temp_1') IS NULL", "T:?column?,?column?;t|t C:SELECT 1" },
        .{ 0, "SELECT count(*) FROM information_schema.schemata WHERE schema_name LIKE 'pg_temp_%'", "T:count;0 C:SELECT 1" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "SAVEPOINT bad_ns", "C:SAVEPOINT" },
        .{ 0, "CREATE TEMP TABLE ns_bad(id INT,id INT)", "E:42701" },
        .{ 0, "ROLLBACK TO bad_ns", "C:ROLLBACK" },
        .{ 0, "SELECT pg_my_temp_schema()", "T:pg_my_temp_schema;0 C:SELECT 1" },
        .{ 0, "COMMIT", "C:COMMIT" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE TEMP TABLE ns_aborted(id INT)", "C:CREATE TABLE" },
        .{ 0, "SELECT pg_my_temp_schema()<>0", "T:?column?;t C:SELECT 1" },
        .{ 1, "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'pg_temp_%'", "T:count;0 C:SELECT 1" },
        .{ 1, "SELECT count(*) FROM information_schema.schemata WHERE schema_name LIKE 'pg_temp_%'", "T:count;0 C:SELECT 1" },
        .{ 0, "ROLLBACK", "C:ROLLBACK" },
        .{ 0, "SELECT pg_my_temp_schema()", "T:pg_my_temp_schema;0 C:SELECT 1" },
        .{ 0, "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'pg_temp_%'", "T:count;0 C:SELECT 1" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "SAVEPOINT before_ns", "C:SAVEPOINT" },
        .{ 0, "CREATE TEMP TABLE ns_savepoint(id INT)", "C:CREATE TABLE" },
        .{ 0, "ROLLBACK TO before_ns", "C:ROLLBACK" },
        .{ 0, "SELECT pg_my_temp_schema()", "T:pg_my_temp_schema;0 C:SELECT 1" },
        .{ 0, "COMMIT", "C:COMMIT" },
        .{ 1, "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'pg_temp_%'", "T:count;0 C:SELECT 1" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE TEMP TABLE ns_kept(id INT)", "C:CREATE TABLE" },
        .{ 0, "SAVEPOINT after_ns", "C:SAVEPOINT" },
        .{ 0, "CREATE TEMP TABLE ns_later(id INT)", "C:CREATE TABLE" },
        .{ 0, "ROLLBACK TO after_ns", "C:ROLLBACK" },
        .{ 0, "SELECT pg_my_temp_schema()<>0", "T:?column?;t C:SELECT 1" },
        .{ 0, "COMMIT", "C:COMMIT" },
        .{ 1, "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'pg_temp_%'", "T:count;1 C:SELECT 1" },
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE TEMP TABLE ns_old_schema(id INT)", "C:CREATE TABLE" },
        .{ 0, "ROLLBACK", "C:ROLLBACK" },
        .{ 0, "SELECT pg_my_temp_schema()<>0", "T:?column?;t C:SELECT 1" },
        .{ 0, "\\disconnect", "" },
        .{ 1, "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'pg_temp_%'", "T:count;1 C:SELECT 1" },
    });
}

fn rejectNamespaceCommit(_: ?*anyopaque, _: []const u8) anyerror!void {
    return error.StorageFailure;
}

fn namespacePublicationFailure() !void {
    try reset();
    try steps(&.{
        .{ 0, "BEGIN", "C:BEGIN" },
        .{ 0, "CREATE TABLE ns_permanent(id INT)", "C:CREATE TABLE" },
        .{ 0, "CREATE TEMP TABLE ns_unflushed(id INT)", "C:CREATE TABLE" },
    });
    store.commit_fn = &rejectNamespaceCommit;
    try steps(&.{.{ 0, "COMMIT", "E:58030" }});
    try check(store.storage_failed);
    try check(store.database.pending_temp_namespaces == 0);
    try expectRows(&store.database, "SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'pg_temp_%'", "0");
    try expectRows(&store.database, "SELECT count(*) FROM pg_class WHERE relname='ns_permanent'", "0");
}

pub fn main() !void {
    try namespaceRollback();
    try namespacePublicationFailure();
    try temporaryScenario();
    try durabilityScenario();
    try otherSessions();
    try sessionEnd();
    try checkpointAndCopy();
    try temporaryRoutines();
    try procedureCommits();
    try compositeTemporary();
    try temporaryPrivileges();
    try temporaryAlters();
    try dmlGaps();
    try temporaryCollations();
    try claimRollback();
    try temporaryRowTypes();
    try temporaryRoutineObjects();
    std.debug.print("temp contract: {d} assertions, {d} records replayed\n", .{ assertions, replayed });
}
