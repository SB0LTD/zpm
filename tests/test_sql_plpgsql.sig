//! PL/pgSQL completeness, routine leftovers, rules and views (conformance
//! lane B11 wave 6, routines; docs/SQL_ROUTINES.md, "Wave 6").
//!
//! Covered: refcursor values and PL/pgSQL cursors (bound and unbound,
//! OPEN / FETCH / MOVE / CLOSE with every direction, portals returned to the
//! client and fetched there, cursor arguments, WHERE CURRENT OF), FOR loops
//! over queries, EXECUTE and cursors, FOREACH ... IN ARRAY [SLICE], RAISE
//! with any SQLSTATE and runtime ERRCODE, plpgsql.check_asserts, %TYPE and
//! ALIAS FOR, LANGUAGE internal routines, schema CREATE privilege for
//! routines, deferred trigger events behind RETURNING, the order of
//! referential actions and user triggers, rule actions (SELECT, NOTIFY,
//! RETURNING) and ALTER VIEW.
//!
//! Every statement runs through the PostgreSQL wire over store connections
//! and reduces to `T:name/type-oid`, `;cell|cell` rows, `C:tag` and
//! `E:sqlstate` (a failing command's rows are dropped; message texts belong
//! to the messages lane). Every expectation was recorded from native
//! PostgreSQL 18.7; after each step the replica, fed every committed change
//! record, answers the section's probe like the primary.
const std = @import("std");
const sql = @import("sql");
const pg = @import("postgres");
const DB = sql.Database(.{ .tables = 16, .columns = 16, .rows_per_table = 128, .name_bytes = 63, .text_bytes = 512,
    .nulls_first_ascending = false, .integer_bits = 32, .expr_nodes = 2048, .work_rows = 256, .result_rows = 128,
    .relations = 8, .subqueries = 32, .ctes = 8, .schemas = 8, .transactions = 4, .predicates = 32,
    .routines = 64, .triggers = 16, .rules = 16, .catalog_objects = 128, .cursors = 16, .cursor_rows = 256 });
const Store = @import("db_store").Store(DB);
const Session = pg.Session(Store.Connection);

var assertions: usize = 0;
var store: Store = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record_buffer: [65536]u8 = undefined;
var replayed: usize = 0;
var conns: [2]Store.Connection = undefined;
var wires: [2]Session = undefined;
var output: [Session.responseCapacity()]u8 = undefined;
var packet: [16384]u8 = undefined;
var canonical: [16384]u8 = undefined;
var result: DB.Result = .{};
var text_primary: [8192]u8 = undefined;
var text_replica: [8192]u8 = undefined;
/// What the replica is compared on after every step.
var probe: []const u8 = "";

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("plpgsql contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.PlpgsqlContractFailed;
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

fn replicate(_: ?*anyopaque, payload: []const u8) anyerror!void {
    try replica.applyChangeRecord(payload, &scratch);
    replayed += 1;
}

/// A fixed wall clock (PostgreSQL-epoch microseconds of 2024-06-01 UTC).
fn fixedClock() ?i64 {
    return 770_515_200_000_000;
}

fn reset() !void {
    store = .{};
    replica = .{};
    probe = "";
    store.commit_fn = &replicate;
    store.encode_buffer = &record_buffer;
    store.wall_clock = &fixedClock;
    for (0..2) |index| try startup(index);
}

fn startup(index: usize) !void {
    conns[index] = .{ .store = &store, .id = index + 1 };
    wires[index] = .{};
    var at: usize = 4;
    put32(packet[at..], 196608);
    at += 4;
    for ([_][]const u8{ "user", "ramsql", "database", "w6_routines", "client_encoding", "UTF8", "TimeZone", "UTC" }) |item| {
        @memcpy(packet[at..][0..item.len], item);
        at += item.len;
        packet[at] = 0;
        at += 1;
    }
    packet[at] = 0;
    at += 1;
    put32(packet[0..4], @intCast(at));
    const reply = try wires[index].handle(&conns[index], packet[0..at], &output);
    if (reply.consumed != at or !wires[index].startup or reply.close) return error.StartupFailed;
}

const Out = struct {
    len: usize = 0,
    fn put(self: *Out, bytes: []const u8) void {
        const n = @min(bytes.len, canonical.len - self.len);
        @memcpy(canonical[self.len..][0..n], bytes[0..n]);
        self.len += n;
    }
};

/// Reduces backend messages to `T:name/oid,...`, `;cells|...` per row
/// (NULL as \N), ` C:tag`, ` E:state` (a failing command's rows are
/// dropped; notices are not compared) and ` A:channel:payload`.
fn reduce(bytes: []const u8, out: *Out) !void {
    var mark: usize = out.len;
    var at: usize = 0;
    while (at + 5 <= bytes.len) {
        const kind = bytes[at];
        const n = be32(bytes[at + 1 ..][0..4]);
        const body = bytes[at + 5 .. at + 1 + n];
        at += 1 + n;
        switch (kind) {
            'T' => {
                if (out.len != 0) out.put(" ");
                out.put("T:");
                var offset: usize = 2;
                for (0..be16(body[0..2])) |column| {
                    const end = std.mem.indexOfScalarPos(u8, body, offset, 0) orelse return error.MalformedFrame;
                    if (column != 0) out.put(",");
                    out.put(body[offset..end]);
                    out.put("/");
                    var digits: [12]u8 = undefined;
                    out.put(std.fmt.bufPrint(&digits, "{d}", .{be32(body[end + 7 ..][0..4])}) catch "?");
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
            'E' => {
                out.len = mark;
                if (out.len != 0) out.put(" ");
                out.put("E:");
                var offset: usize = 0;
                while (offset < body.len and body[offset] != 0) {
                    const end = std.mem.indexOfScalarPos(u8, body, offset + 1, 0) orelse return error.MalformedFrame;
                    if (body[offset] == 'C') out.put(body[offset + 1 .. end]);
                    offset = end + 1;
                }
                mark = out.len;
            },
            'A' => {
                // NotificationResponse: pid, channel, payload.
                const channel_end = std.mem.indexOfScalarPos(u8, body, 4, 0) orelse return error.MalformedFrame;
                const payload_end = std.mem.indexOfScalarPos(u8, body, channel_end + 1, 0) orelse return error.MalformedFrame;
                if (out.len != 0) out.put(" ");
                out.put("A:");
                out.put(body[4..channel_end]);
                out.put(":");
                out.put(body[channel_end + 1 .. payload_end]);
            },
            else => {},
        }
    }
}

/// One simple Query on connection `index` (BLOCKED while it is parked).
fn run(index: usize, source: []const u8) ![]const u8 {
    packet[0] = 'Q';
    @memcpy(packet[5..][0..source.len], source);
    packet[5 + source.len] = 0;
    const length = 4 + source.len + 1;
    put32(packet[1..5], @intCast(length));
    const reply = try wires[index].handle(&conns[index], packet[0 .. 1 + length], &output);
    if (reply.blocked) return "BLOCKED";
    var out: Out = .{};
    try reduce(output[0..reply.written], &out);
    return canonical[0..out.len];
}

const Step = struct { []const u8, []const u8 };

/// Runs steps on connection `index`, each checked against its native
/// PostgreSQL 18.7 response; the replica answers `probe` like the primary
/// after each one.
fn steps(index: usize, list: []const Step) !void {
    for (list) |step| {
        const got = try run(index, step[0]);
        if (!std.mem.eql(u8, got, step[1])) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ step[0], got, step[1] });
        try check(std.mem.eql(u8, got, step[1]));
        if (probe.len != 0 and !conns[0].in_transaction and !conns[1].in_transaction) try sameOnReplica(probe);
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
    const slot = try db.begin();
    defer db.abort(slot);
    try db.statement(slot, source, &result, .{});
    return render(&result, buffer);
}

/// The replica answers like the primary.
fn sameOnReplica(source: []const u8) !void {
    const primary_rows = try read(&store.database, source, &text_primary);
    const replica_rows = try read(&replica, source, &text_replica);
    if (!std.mem.eql(u8, primary_rows, replica_rows)) std.debug.print("replica differs: {s}\n  primary {s}\n  replica {s}\n", .{ source, primary_rows, replica_rows });
    try check(std.mem.eql(u8, primary_rows, replica_rows));
}

// ---- recorded from native PostgreSQL 18.7 ------------------------------
// GENERATED-BEGIN
fn section_cursors() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TABLE t (id int primary key, v text)", "C:CREATE TABLE" },
        .{ "INSERT INTO t VALUES (1,'a'),(2,'b'),(3,'c'),(4,'d')", "C:INSERT 0 4" },
        .{ "CREATE FUNCTION c1() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c refcursor; i int; s text; acc text := '';\nBEGIN\n  OPEN c FOR SELECT id, v FROM t ORDER BY id;\n  LOOP\n    FETCH c INTO i, s;\n    EXIT WHEN NOT FOUND;\n    acc := acc || i || s;\n  END LOOP;\n  CLOSE c;\n  RETURN acc || ':' || c;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c1()", "T:c1/25;1a2b3c4d:<unnamed portal 1> C:SELECT 1" },
        .{ "CREATE FUNCTION c2(k int) RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c CURSOR (lo int) FOR SELECT v FROM t WHERE id > lo ORDER BY id; s text; acc text := '';\nBEGIN\n  OPEN c(k);\n  LOOP\n    FETCH NEXT FROM c INTO s;\n    EXIT WHEN NOT FOUND;\n    acc := acc || s;\n  END LOOP;\n  CLOSE c;\n  OPEN c(lo := k + 1);\n  FETCH c INTO s;\n  acc := acc || '/' || s;\n  CLOSE c;\n  RETURN acc || ':' || c;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c2(1)", "T:c2/25;bcd/c:<unnamed portal 2> C:SELECT 1" },
        .{ "CREATE FUNCTION c3() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c SCROLL CURSOR FOR SELECT v FROM t ORDER BY id; s text; acc text := '';\nBEGIN\n  OPEN c;\n  FETCH LAST FROM c INTO s; acc := acc || s;\n  FETCH PRIOR FROM c INTO s; acc := acc || s;\n  FETCH FIRST FROM c INTO s; acc := acc || s;\n  FETCH ABSOLUTE 3 FROM c INTO s; acc := acc || s;\n  FETCH RELATIVE -1 FROM c INTO s; acc := acc || s;\n  FETCH BACKWARD FROM c INTO s; acc := acc || s;\n  FETCH FORWARD FROM c INTO s; acc := acc || s;\n  MOVE LAST FROM c; acc := acc || FOUND::text;\n  MOVE FORWARD FROM c; acc := acc || FOUND::text;\n  FETCH c INTO s; acc := acc || coalesce(s, 'null') || FOUND::text;\n  MOVE ABSOLUTE 2 IN c;\n  FETCH c INTO s; acc := acc || s;\n  MOVE FORWARD 5 FROM c; acc := acc || FOUND::text;\n  CLOSE c;\n  RETURN acc;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c3()", "T:c3/25;dcacbabtruefalsenullfalsectrue C:SELECT 1" },
        .{ "CREATE FUNCTION c4() RETURNS refcursor LANGUAGE plpgsql AS $$\nDECLARE c refcursor;\nBEGIN\n  OPEN c FOR SELECT id, v FROM t WHERE id < 3 ORDER BY id;\n  RETURN c;\nEND $$", "C:CREATE FUNCTION" },
        .{ "BEGIN", "C:BEGIN" },
        .{ "SELECT c4()", "T:c4/1790;<unnamed portal 4> C:SELECT 1" },
        .{ "FETCH ALL IN \"<unnamed portal 4>\"", "T:id/23,v/25;1|a;2|b C:FETCH 2" },
        .{ "SELECT name, is_holdable, is_scrollable, statement FROM pg_cursors ORDER BY name", "T:name/25,is_holdable/16,is_scrollable/16,statement/25;<unnamed portal 4>|f|t|SELECT id, v FROM t WHERE id < 3 ORDER BY id C:SELECT 1" },
        .{ "SELECT c4()", "T:c4/1790;<unnamed portal 5> C:SELECT 1" },
        .{ "FETCH 1 FROM \"<unnamed portal 5>\"", "T:id/23,v/25;1|a C:FETCH 1" },
        .{ "CLOSE \"<unnamed portal 5>\"", "C:CLOSE CURSOR" },
        .{ "COMMIT", "C:COMMIT" },
        .{ "SELECT c4()", "T:c4/1790;<unnamed portal 6> C:SELECT 1" },
        .{ "FETCH ALL FROM \"<unnamed portal 6>\"", "E:34000" },
        .{ "SELECT count(*) FROM pg_cursors", "T:count/20;0 C:SELECT 1" },
        .{ "CREATE FUNCTION c5(c refcursor) RETURNS refcursor LANGUAGE plpgsql AS $$\nBEGIN\n  OPEN c FOR SELECT v FROM t ORDER BY id DESC;\n  RETURN c;\nEND $$", "C:CREATE FUNCTION" },
        .{ "BEGIN", "C:BEGIN" },
        .{ "SELECT c5('mycur')", "T:c5/1790;mycur C:SELECT 1" },
        .{ "FETCH 2 FROM mycur", "T:v/25;d;c C:FETCH 2" },
        .{ "FETCH PRIOR FROM mycur", "T:v/25;d C:FETCH 1" },
        .{ "CLOSE mycur", "C:CLOSE CURSOR" },
        .{ "SELECT name FROM pg_cursors", "T:name/25 C:SELECT 0" },
        .{ "COMMIT", "C:COMMIT" },
        .{ "CREATE FUNCTION c6() RETURNS refcursor LANGUAGE plpgsql AS $$\nDECLARE c refcursor := 'named';\nBEGIN\n  OPEN c FOR EXECUTE 'SELECT v FROM t WHERE id > $1 ORDER BY id' USING 2;\n  RETURN c;\nEND $$", "C:CREATE FUNCTION" },
        .{ "BEGIN", "C:BEGIN" },
        .{ "SELECT c6()", "T:c6/1790;named C:SELECT 1" },
        .{ "FETCH ALL FROM named", "T:v/25;c;d C:FETCH 2" },
        .{ "SELECT c6()", "E:42P03" },
        .{ "ROLLBACK", "C:ROLLBACK" },
        .{ "CREATE FUNCTION c7() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE c CURSOR FOR SELECT 1;\nBEGIN\n  OPEN c;\n  OPEN c;\n  RETURN 1;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c7()", "E:42P03" },
        .{ "CREATE FUNCTION c8() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE c refcursor; i int;\nBEGIN\n  FETCH c INTO i;\n  RETURN i;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c8()", "E:22004" },
        .{ "CREATE FUNCTION c10() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE c NO SCROLL CURSOR FOR SELECT id FROM t ORDER BY id; i int;\nBEGIN\n  OPEN c;\n  FETCH c INTO i;\n  FETCH PRIOR FROM c INTO i;\n  RETURN i;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c10()", "E:55000" },
        .{ "CREATE FUNCTION c11() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE c CURSOR FOR SELECT id FROM t WHERE id > 2 FOR UPDATE; i int; n int := 0;\nBEGIN\n  OPEN c;\n  LOOP\n    FETCH c INTO i;\n    EXIT WHEN NOT FOUND;\n    UPDATE t SET v = v || 'x' WHERE CURRENT OF c;\n    n := n + 1;\n  END LOOP;\n  CLOSE c;\n  RETURN n;\nEND $$", "C:CREATE FUNCTION" },
    });
    probe = "SELECT id, v FROM t ORDER BY id";
    try steps(0, &.{
        .{ "SELECT c11()", "T:c11/23;2 C:SELECT 1" },
        .{ "SELECT * FROM t ORDER BY id", "T:id/23,v/25;1|a;2|b;3|cx;4|dx C:SELECT 4" },
        .{ "CREATE FUNCTION c11b() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE c CURSOR FOR SELECT id FROM t; i int; n int := 0;\nBEGIN\n  OPEN c;\n  FETCH c INTO i;\n  DELETE FROM t WHERE CURRENT OF c;\n  GET DIAGNOSTICS n = ROW_COUNT;\n  RETURN n;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c11b()", "T:c11b/23;1 C:SELECT 1" },
        .{ "SELECT count(*) FROM t", "T:count/20;3 C:SELECT 1" },
        .{ "CREATE FUNCTION c12() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c CURSOR (lo int) FOR SELECT id, v FROM t WHERE id >= lo ORDER BY id; acc text := '';\nBEGIN\n  FOR r IN c(2) LOOP\n    acc := acc || r.id || r.v || ',';\n  END LOOP;\n  RETURN acc || coalesce(c, 'null');\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c12()", "T:c12/25;2b,3cx,4dx,null C:SELECT 1" },
        .{ "CREATE FUNCTION c13() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE c refcursor; i int; n int;\nBEGIN\n  OPEN c FOR SELECT id FROM t ORDER BY id;\n  MOVE FORWARD ALL FROM c;\n  GET DIAGNOSTICS n = ROW_COUNT;\n  RETURN n;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c13()", "T:c13/23;3 C:SELECT 1" },
        .{ "CREATE FUNCTION c14() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE c refcursor; i int; n int;\nBEGIN\n  OPEN c FOR SELECT id FROM t ORDER BY id;\n  MOVE 2 FROM c;\n  GET DIAGNOSTICS n = ROW_COUNT;\n  FETCH c INTO i;\n  GET DIAGNOSTICS n = ROW_COUNT;\n  RETURN i * 10 + n;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c14()", "T:c14/23;41 C:SELECT 1" },
        .{ "CREATE FUNCTION c15() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE c refcursor; i int; d int := 2;\nBEGIN\n  OPEN c SCROLL FOR SELECT id FROM t ORDER BY id;\n  FETCH RELATIVE d FROM c INTO i;\n  FETCH ABSOLUTE d + 1 FROM c INTO i;\n  FETCH ABSOLUTE -1 FROM c INTO i;\n  RETURN i;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c15()", "T:c15/23;4 C:SELECT 1" },
        .{ "CREATE FUNCTION c16() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c CURSOR (a int, b text) FOR SELECT a || b || v FROM t WHERE id = a; s text;\nBEGIN\n  OPEN c(2, 'x');\n  FETCH c INTO s;\n  CLOSE c;\n  OPEN c(b := 'y', a := 3);\n  FETCH c INTO s;\n  RETURN s;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c16()", "T:c16/25;3ycx C:SELECT 1" },
        .{ "CREATE FUNCTION c17() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c CURSOR (a int) FOR SELECT a;\nBEGIN\n  OPEN c;\n  RETURN 'x';\nEND $$", "E:42601" },
        .{ "CREATE FUNCTION c18() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c CURSOR FOR SELECT 1;\nBEGIN\n  OPEN c(1);\n  RETURN 'x';\nEND $$", "E:42601" },
        .{ "CREATE FUNCTION c19() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c refcursor;\nBEGIN\n  OPEN c;\n  RETURN 'x';\nEND $$", "E:42601" },
        .{ "CREATE FUNCTION c20() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c CURSOR FOR SELECT 1;\nBEGIN\n  OPEN c FOR SELECT 2;\n  RETURN 'x';\nEND $$", "E:42601" },
        .{ "CREATE FUNCTION c21() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c refcursor;\nBEGIN\n  OPEN c FOR SELECT id FROM t ORDER BY id;\n  CLOSE c;\n  CLOSE c;\n  RETURN 'x';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c21()", "E:34000" },
        .{ "CREATE FUNCTION c22() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c refcursor; a int; b text;\nBEGIN\n  OPEN c FOR SELECT id, v FROM t ORDER BY id;\n  FETCH c INTO a;\n  FETCH c INTO a, b;\n  FETCH c INTO a, b, b;\n  RETURN a || coalesce(b, 'null');\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c22()", "T:c22/25;4null C:SELECT 1" },
        .{ "CREATE FUNCTION c23() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c refcursor; r record;\nBEGIN\n  OPEN c FOR SELECT id, v FROM t ORDER BY id;\n  FETCH c INTO r;\n  RETURN r.id || r.v;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c23()", "T:c23/25;2b C:SELECT 1" },
        .{ "CREATE FUNCTION c24() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE c refcursor; i int;\nBEGIN\n  OPEN c FOR SELECT id FROM t ORDER BY id;\n  FETCH 2 FROM c INTO i;\n  RETURN i;\nEND $$", "E:0A000" },
        .{ "CREATE FUNCTION c25() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c refcursor := 'dupname'; d refcursor := 'dupname';\nBEGIN\n  OPEN c FOR SELECT 1;\n  OPEN d FOR SELECT 2;\n  RETURN 'x';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c25()", "E:42P03" },
        .{ "CREATE FUNCTION c26() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c refcursor := 'blk'; i int;\nBEGIN\n  BEGIN\n    OPEN c FOR SELECT id FROM t ORDER BY id;\n    RAISE EXCEPTION 'x';\n  EXCEPTION WHEN others THEN\n    NULL;\n  END;\n  FETCH c INTO i;\n  RETURN i;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c26()", "E:34000" },
        .{ "CREATE FUNCTION c27(c refcursor) RETURNS int LANGUAGE plpgsql AS $$\nDECLARE i int;\nBEGIN\n  FETCH c INTO i;\n  RETURN i;\nEND $$", "C:CREATE FUNCTION" },
        .{ "BEGIN", "C:BEGIN" },
        .{ "DECLARE cc SCROLL CURSOR FOR SELECT id FROM t ORDER BY id", "C:DECLARE CURSOR" },
        .{ "SELECT c27('cc'), c27('cc')", "T:c27/23,c27/23;2|3 C:SELECT 1" },
        .{ "FETCH PRIOR FROM cc", "T:id/23;2 C:FETCH 1" },
        .{ "SELECT c27('nosuch')", "E:34000" },
        .{ "ROLLBACK", "C:ROLLBACK" },
        .{ "CREATE FUNCTION c28() RETURNS SETOF refcursor LANGUAGE plpgsql AS $$\nDECLARE a refcursor := 'ca'; b refcursor := 'cb';\nBEGIN\n  OPEN a FOR SELECT 1 AS one;\n  RETURN NEXT a;\n  OPEN b FOR SELECT 2 AS two;\n  RETURN NEXT b;\nEND $$", "C:CREATE FUNCTION" },
        .{ "BEGIN", "C:BEGIN" },
        .{ "SELECT * FROM c28()", "T:c28/1790;ca;cb C:SELECT 2" },
        .{ "FETCH ALL FROM ca", "T:one/23;1 C:FETCH 1" },
        .{ "FETCH ALL FROM cb", "T:two/23;2 C:FETCH 1" },
        .{ "COMMIT", "C:COMMIT" },
        .{ "CREATE FUNCTION c29() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE c CURSOR FOR SELECT id FROM t ORDER BY id; i int;\nBEGIN\n  OPEN c;\n  FETCH c INTO i;\n  RETURN i;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE FUNCTION c30() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c refcursor; r record; n text;\nBEGIN\n  FOR r IN SELECT id FROM t ORDER BY id LOOP\n    SELECT string_agg(name || ':' || is_holdable || is_scrollable, ',') INTO n FROM pg_cursors;\n    EXIT;\n  END LOOP;\n  OPEN c FOR SELECT 1;\n  RETURN n || ' ' || c;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT c30()", "T:c30/25;<unnamed portal 19>:falsefalse <unnamed portal 20> C:SELECT 1" },
    });
}

fn section_refcursor() !void {
    try reset();
    try steps(0, &.{
        .{ "SELECT 'abc'::refcursor, pg_typeof('abc'::refcursor), 'x'::refcursor || 'y', 'abc'::refcursor::text", "T:refcursor/1790,pg_typeof/2206,?column?/25,text/25;abc|refcursor|xy|abc C:SELECT 1" },
        .{ "CREATE TABLE rc (id int, c refcursor)", "C:CREATE TABLE" },
    });
    probe = "SELECT id, c::text FROM rc ORDER BY id";
    try steps(0, &.{
        .{ "INSERT INTO rc VALUES (1, 'p'), (2, NULL)", "C:INSERT 0 2" },
        .{ "SELECT c, pg_typeof(c) FROM rc ORDER BY id", "T:c/1790,pg_typeof/2206;p|refcursor;\\N|refcursor C:SELECT 2" },
        .{ "SELECT 'a'::refcursor = 'a'::refcursor", "E:42883" },
        .{ "SELECT 'a'::refcursor::text = 'a'", "T:?column?/16;t C:SELECT 1" },
        .{ "SELECT c FROM rc ORDER BY c", "E:42883" },
        .{ "INSERT INTO rc SELECT 3, 'q'::text", "E:42804" },
        .{ "INSERT INTO rc SELECT 3, 'q'::varchar::refcursor", "C:INSERT 0 1" },
        .{ "UPDATE rc SET c = c::text || '2' WHERE id = 1", "E:42804" },
        .{ "SELECT id, c FROM rc ORDER BY id", "T:id/23,c/1790;1|p;2|\\N;3|q C:SELECT 3" },
        .{ "SELECT column_name, data_type, udt_name FROM information_schema.columns WHERE table_name = 'rc' ORDER BY ordinal_position", "T:column_name/19,data_type/1043,udt_name/19;id|integer|int4;c|refcursor|refcursor C:SELECT 2" },
        .{ "SELECT typname, typlen, typcategory, typarray FROM pg_type WHERE oid = 1790", "T:typname/19,typlen/21,typcategory/18,typarray/26;refcursor|-1|U|2201 C:SELECT 1" },
        .{ "SELECT format_type(1790, -1), 'refcursor'::regtype::oid", "T:format_type/25,oid/26;refcursor|1790 C:SELECT 1" },
        .{ "CREATE FUNCTION rf(x refcursor) RETURNS text LANGUAGE sql AS 'SELECT x::text || ''!'''", "C:CREATE FUNCTION" },
        .{ "SELECT rf('cur')", "T:rf/25;cur! C:SELECT 1" },
    });
}

fn section_loops() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TABLE t (id int primary key, v text)", "C:CREATE TABLE" },
        .{ "INSERT INTO t VALUES (1,'a'),(2,'b'),(3,'c'),(4,'d')", "C:INSERT 0 4" },
        .{ "CREATE FUNCTION l1() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE acc text := ''; r record;\nBEGIN\n  FOR r IN SELECT id, v FROM t ORDER BY id LOOP\n    acc := acc || r.id || r.v;\n  END LOOP;\n  RETURN acc || FOUND::text || r.v;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l1()", "T:l1/25;1a2b3c4dtrued C:SELECT 1" },
        .{ "CREATE FUNCTION l2() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE acc text := ''; i int; s text;\nBEGIN\n  <<outer>>\n  FOR i, s IN SELECT id, v FROM t ORDER BY id LOOP\n    CONTINUE WHEN i = 2;\n    EXIT outer WHEN i = 4;\n    acc := acc || i || s;\n  END LOOP;\n  RETURN acc || ':' || i;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l2()", "T:l2/25;1a3c:4 C:SELECT 1" },
        .{ "CREATE FUNCTION l3() RETURNS boolean LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  FOR r IN SELECT * FROM t WHERE id > 10 LOOP\n  END LOOP;\n  RETURN FOUND;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l3()", "T:l3/16;f C:SELECT 1" },
        .{ "CREATE FUNCTION l4(lo int) RETURNS text LANGUAGE plpgsql AS $$\nDECLARE acc text := ''; r record;\nBEGIN\n  FOR r IN EXECUTE 'SELECT id, v FROM t WHERE id >= $1 ORDER BY id DESC' USING lo LOOP\n    acc := acc || r.v;\n  END LOOP;\n  FOR r IN EXECUTE 'SELECT ' || quote_literal('q') || '::text AS w' LOOP\n    acc := acc || r.w;\n  END LOOP;\n  RETURN acc;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l4(2)", "T:l4/25;dcbq C:SELECT 1" },
        .{ "CREATE FUNCTION l5() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE n int := 0; a record; b record;\nBEGIN\n  FOR a IN SELECT id FROM t LOOP\n    FOR b IN SELECT id FROM t WHERE id <= a.id LOOP\n      n := n + 1;\n    END LOOP;\n  END LOOP;\n  RETURN n;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l5()", "T:l5/23;10 C:SELECT 1" },
        .{ "CREATE FUNCTION l6() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE n int := 0; r record;\nBEGIN\n  FOR r IN SELECT id FROM t ORDER BY id LOOP\n    UPDATE t SET v = v || r.id WHERE id = r.id;\n    n := n + 1;\n  END LOOP;\n  RETURN n;\nEND $$", "C:CREATE FUNCTION" },
    });
    probe = "SELECT id, v FROM t ORDER BY id";
    try steps(0, &.{
        .{ "SELECT l6()", "T:l6/23;4 C:SELECT 1" },
        .{ "SELECT * FROM t ORDER BY id", "T:id/23,v/25;1|a1;2|b2;3|c3;4|d4 C:SELECT 4" },
        .{ "CREATE FUNCTION l8() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE acc text := ''; x int;\nBEGIN\n  FOR x IN SELECT id FROM t ORDER BY id LOOP acc := acc || x; END LOOP;\n  RETURN acc || x;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l8()", "T:l8/25;12344 C:SELECT 1" },
        .{ "CREATE FUNCTION l9() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE acc text := ''; x int := 99;\nBEGIN\n  FOR x IN 1..3 LOOP acc := acc || x; END LOOP;\n  FOR x IN REVERSE 3..1 LOOP acc := acc || x; END LOOP;\n  FOR x IN 1..10 BY 4 LOOP acc := acc || x; END LOOP;\n  RETURN acc || x;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l9()", "T:l9/25;12332115999 C:SELECT 1" },
        .{ "CREATE FUNCTION l10() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE acc text := '';\nBEGIN\n  FOR r IN SELECT id FROM t ORDER BY id LOOP acc := acc || r.id; END LOOP;\n  RETURN acc;\nEND $$", "E:42601" },
        .{ "CREATE FUNCTION l11() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c refcursor; acc text := '';\nBEGIN\n  FOR r IN c LOOP acc := acc || r.id; END LOOP;\n  RETURN acc;\nEND $$", "E:42601" },
        .{ "CREATE FUNCTION l12() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c CURSOR FOR SELECT id FROM t ORDER BY id; r record;\nBEGIN\n  OPEN c;\n  FOR r IN c LOOP END LOOP;\n  RETURN 'x';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l12()", "E:42P03" },
        .{ "CREATE FUNCTION l13() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE i int;\nBEGIN\n  FOR i IN SELECT id, v FROM t ORDER BY id LOOP\n  END LOOP;\n  RETURN i;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l13()", "T:l13/23;4 C:SELECT 1" },
        .{ "CREATE FUNCTION l14() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE i int; s text; z text := 'z';\nBEGIN\n  FOR i, s, z IN SELECT id, v FROM t ORDER BY id LOOP\n  END LOOP;\n  RETURN i || s || coalesce(z, 'null');\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l14()", "T:l14/25;4d4null C:SELECT 1" },
        .{ "CREATE FUNCTION l15() RETURNS SETOF text LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  FOR r IN SELECT v FROM t ORDER BY id DESC LOOP\n    RETURN NEXT r.v;\n  END LOOP;\n  RETURN QUERY EXECUTE 'SELECT v || $1 FROM t WHERE id < $2 ORDER BY id' USING '!', 3;\n  RETURN QUERY SELECT 'end';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT * FROM l15()", "T:l15/25;d4;c3;b2;a1;a1!;b2!;end C:SELECT 7" },
        .{ "CREATE FUNCTION l16() RETURNS TABLE (k int, w text) LANGUAGE plpgsql AS $$\nBEGIN\n  FOR k, w IN SELECT id, v FROM t WHERE id % 2 = 0 ORDER BY id LOOP\n    RETURN NEXT;\n  END LOOP;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT * FROM l16()", "T:k/23,w/25;2|b2;4|d4 C:SELECT 2" },
        .{ "CREATE FUNCTION l17() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE r record; acc text := '';\nBEGIN\n  FOR r IN SELECT id FROM t ORDER BY id LOOP\n    BEGIN\n      IF r.id = 2 THEN RAISE EXCEPTION 'skip'; END IF;\n      acc := acc || r.id;\n    EXCEPTION WHEN raise_exception THEN\n      acc := acc || '-';\n    END;\n  END LOOP;\n  RETURN acc;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l17()", "T:l17/25;1-34 C:SELECT 1" },
        .{ "CREATE FUNCTION l18() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  FOR r IN SELECT id FROM t ORDER BY id LOOP\n    IF r.id = 3 THEN RETURN 'found ' || r.id; END IF;\n  END LOOP;\n  RETURN 'none';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l18(), l18()", "T:l18/25,l18/25;found 3|found 3 C:SELECT 1" },
        .{ "SELECT count(*) FROM pg_cursors", "T:count/20;0 C:SELECT 1" },
        .{ "CREATE FUNCTION l19() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE r record; n int := 0;\nBEGIN\n  FOR r IN SELECT id FROM t WHERE id < 3 FOR UPDATE LOOP\n    n := n + r.id;\n  END LOOP;\n  RETURN n;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l19()", "T:l19/23;3 C:SELECT 1" },
        .{ "CREATE FUNCTION l20() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE n int; m int;\nBEGIN\n  SELECT id INTO STRICT n FROM t WHERE id = 2 FOR UPDATE;\n  SELECT count(*) INTO m FROM t;\n  RETURN n * 10 + m;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l20()", "T:l20/23;24 C:SELECT 1" },
        .{ "CREATE FUNCTION l21() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE n int;\nBEGIN\n  SELECT id INTO STRICT n FROM t FOR SHARE;\n  RETURN n;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l21()", "E:P0003" },
    });
}

fn section_procloops() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TABLE t (id int primary key, v text)", "C:CREATE TABLE" },
        .{ "INSERT INTO t VALUES (1,'a'),(2,'b'),(3,'c'),(4,'d')", "C:INSERT 0 4" },
        .{ "CREATE TABLE log (n int, c int)", "C:CREATE TABLE" },
        .{ "CREATE PROCEDURE p1() LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  FOR r IN SELECT id FROM t ORDER BY id LOOP\n    INSERT INTO log VALUES (r.id, (SELECT count(*) FROM pg_cursors));\n    IF r.id % 2 = 0 THEN COMMIT; ELSE ROLLBACK; END IF;\n  END LOOP;\nEND $$", "C:CREATE PROCEDURE" },
    });
    probe = "SELECT n, c FROM log ORDER BY n";
    try steps(0, &.{
        .{ "CALL p1()", "C:CALL" },
        .{ "SELECT * FROM log ORDER BY n", "T:n/23,c/23;2|1;4|1 C:SELECT 2" },
        .{ "SELECT count(*) FROM pg_cursors", "T:count/20;0 C:SELECT 1" },
        .{ "CREATE PROCEDURE p2() LANGUAGE plpgsql AS $$\nDECLARE c refcursor := 'held'; i int;\nBEGIN\n  OPEN c FOR SELECT id FROM t ORDER BY id;\n  FETCH c INTO i;\n  COMMIT;\n  FETCH c INTO i;\nEND $$", "C:CREATE PROCEDURE" },
        .{ "CALL p2()", "E:34000" },
        .{ "CREATE PROCEDURE p3() LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  FOR r IN EXECUTE 'SELECT id FROM t ORDER BY id DESC' LOOP\n    INSERT INTO log VALUES (r.id * 10, 0);\n    COMMIT;\n    IF r.id = 2 THEN EXIT; END IF;\n  END LOOP;\n  INSERT INTO log VALUES (-1, (SELECT count(*) FROM pg_cursors));\nEND $$", "C:CREATE PROCEDURE" },
        .{ "CALL p3()", "C:CALL" },
        .{ "SELECT * FROM log ORDER BY n", "T:n/23,c/23;-1|0;2|1;4|1;20|0;30|0;40|0 C:SELECT 6" },
        .{ "DO $$\nDECLARE r record;\nBEGIN\n  FOR r IN SELECT id FROM t WHERE id > 2 LOOP\n    DELETE FROM log WHERE n = r.id * 10;\n    COMMIT;\n  END LOOP;\nEND $$", "C:DO" },
        .{ "SELECT * FROM log ORDER BY n", "T:n/23,c/23;-1|0;2|1;4|1;20|0 C:SELECT 4" },
    });
}

fn section_foreach() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE FUNCTION f1(a int[]) RETURNS int LANGUAGE plpgsql AS $$\nDECLARE s int := 0; x int;\nBEGIN\n  FOREACH x IN ARRAY a LOOP\n    s := s + x;\n  END LOOP;\n  RETURN s;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT f1(ARRAY[1,2,3]), f1('{}'), f1(ARRAY[[1,2],[3,4]])", "T:f1/23,f1/23,f1/23;6|0|10 C:SELECT 1" },
        .{ "SELECT f1(NULL)", "E:22004" },
        .{ "CREATE FUNCTION f2(a int[]) RETURNS text LANGUAGE plpgsql AS $$\nDECLARE x int[]; acc text := '';\nBEGIN\n  FOREACH x SLICE 1 IN ARRAY a LOOP\n    acc := acc || x::text || ';';\n  END LOOP;\n  RETURN acc;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT f2(ARRAY[[1,2],[3,4]]), f2(ARRAY[1,2,3]), f2(ARRAY[[[1,2],[3,4]],[[5,6],[7,8]]])", "T:f2/25,f2/25,f2/25;{1,2};{3,4};|{1,2,3};|{1,2};{3,4};{5,6};{7,8}; C:SELECT 1" },
        .{ "CREATE FUNCTION f3(a text[]) RETURNS text LANGUAGE plpgsql AS $$\nDECLARE x text; acc text := '';\nBEGIN\n  <<l>>\n  FOREACH x IN ARRAY a LOOP\n    CONTINUE l WHEN x IS NULL;\n    EXIT WHEN x = 'stop';\n    acc := acc || x;\n  END LOOP;\n  RETURN acc || FOUND::text;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT f3(ARRAY['a', NULL, 'b', 'stop', 'c']), f3('{}')", "T:f3/25,f3/25;abtrue|false C:SELECT 1" },
        .{ "CREATE FUNCTION f4(a int[]) RETURNS text LANGUAGE plpgsql AS $$\nDECLARE x int[];\nBEGIN\n  FOREACH x SLICE 2 IN ARRAY a LOOP\n    RETURN x::text;\n  END LOOP;\n  RETURN 'none';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT f4(ARRAY[1,2])", "E:2202E" },
        .{ "SELECT f4(ARRAY[[1,2],[3,4]])", "T:f4/25;{{1,2},{3,4}} C:SELECT 1" },
        .{ "CREATE FUNCTION f5() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE x int;\nBEGIN\n  FOREACH x IN ARRAY 5 LOOP\n  END LOOP;\n  RETURN 1;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT f5()", "E:42804" },
        .{ "CREATE FUNCTION f6(a int[]) RETURNS text LANGUAGE plpgsql AS $$\nDECLARE y int;\nBEGIN\n  FOREACH y SLICE 1 IN ARRAY a LOOP\n  END LOOP;\n  RETURN 'x';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT f6(ARRAY[1,2])", "E:42804" },
        .{ "CREATE FUNCTION f7(a int[]) RETURNS text LANGUAGE plpgsql AS $$\nDECLARE y int[];\nBEGIN\n  FOREACH y IN ARRAY a LOOP\n  END LOOP;\n  RETURN 'x';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT f7(ARRAY[1,2])", "E:42804" },
        .{ "CREATE FUNCTION f8(a numeric[]) RETURNS text LANGUAGE plpgsql AS $$\nDECLARE x int; acc text := '';\nBEGIN\n  FOREACH x IN ARRAY a LOOP\n    acc := acc || x || ',';\n  END LOOP;\n  RETURN acc;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT f8(ARRAY[1.4, 2.6])", "T:f8/25;1,3, C:SELECT 1" },
        .{ "DO $$\nDECLARE t text; n int := 0;\nBEGIN\n  FOREACH t IN ARRAY string_to_array('x,y,z', ',') LOOP\n    n := n + 1;\n  END LOOP;\n  IF n <> 3 THEN RAISE EXCEPTION 'bad %', n; END IF;\nEND $$", "C:DO" },
    });
}

fn section_raise() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE FUNCTION x2() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE s text; m text; d text; h text;\nBEGIN\n  BEGIN\n    RAISE EXCEPTION 'boom %', 42 USING DETAIL = 'det', HINT = 'hnt', ERRCODE = 'P0099';\n  EXCEPTION WHEN OTHERS THEN\n    GET STACKED DIAGNOSTICS s = RETURNED_SQLSTATE, m = MESSAGE_TEXT, d = PG_EXCEPTION_DETAIL, h = PG_EXCEPTION_HINT;\n    RETURN s || '|' || m || '|' || d || '|' || h;\n  END;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x2()", "T:x2/25;P0099|boom 42|det|hnt C:SELECT 1" },
        .{ "CREATE FUNCTION x3() RETURNS text LANGUAGE plpgsql AS $$\nBEGIN\n  RAISE EXCEPTION USING ERRCODE = 'U0001', MESSAGE = 'custom';\nEXCEPTION WHEN SQLSTATE 'U0001' THEN\n  RETURN 'caught ' || SQLSTATE || ' ' || SQLERRM;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x3()", "T:x3/25;caught U0001 custom C:SELECT 1" },
        .{ "CREATE FUNCTION x4() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  RAISE SQLSTATE 'U0002' USING MESSAGE = 'uncaught custom', DETAIL = 'd2';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x4()", "E:U0002" },
        .{ "CREATE FUNCTION x5() RETURNS text LANGUAGE plpgsql AS $$\nBEGIN\n  RAISE SQLSTATE '22999';\nEXCEPTION WHEN data_exception THEN RETURN 'class ' || SQLSTATE;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x5()", "T:x5/25;class 22999 C:SELECT 1" },
        .{ "CREATE FUNCTION x6() RETURNS text LANGUAGE plpgsql AS $$\nBEGIN\n  BEGIN\n    RAISE SQLSTATE 'AB123';\n  EXCEPTION WHEN SQLSTATE 'AB000' THEN RETURN 'class';\n  END;\nEXCEPTION WHEN others THEN RETURN 'others ' || SQLSTATE;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x6()", "T:x6/25;class C:SELECT 1" },
        .{ "CREATE FUNCTION x7() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  RAISE EXCEPTION 'x' USING ERRCODE = '22012';\nEXCEPTION WHEN division_by_zero THEN RETURN 2;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x7()", "T:x7/23;2 C:SELECT 1" },
        .{ "CREATE FUNCTION x8() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  BEGIN\n    RAISE SQLSTATE 'U0003';\n  EXCEPTION WHEN SQLSTATE 'U0003' THEN\n    RAISE;\n  END;\n  RETURN 0;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x8()", "E:U0003" },
        .{ "CREATE FUNCTION x9() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  RAISE EXCEPTION 'x' USING ERRCODE = 'XX';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x9()", "E:42704" },
        .{ "CREATE FUNCTION x10() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  RAISE EXCEPTION 'x' USING ERRCODE = 'no_such_condition';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x10()", "E:42704" },
        .{ "CREATE FUNCTION x11() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE code text := '22P02';\nBEGIN\n  RAISE EXCEPTION 'dyn' USING ERRCODE = code;\nEXCEPTION WHEN invalid_text_representation THEN RETURN 7;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x11()", "T:x11/23;7 C:SELECT 1" },
        .{ "CREATE FUNCTION x12() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE code text := 'unique_violation';\nBEGIN\n  RAISE EXCEPTION 'dyn' USING ERRCODE = code;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x12()", "E:23505" },
        .{ "CREATE FUNCTION x13() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  RAISE SQLSTATE 'u0001';\nEND $$", "E:42601" },
        .{ "CREATE FUNCTION x14() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  RETURN 1;\nEXCEPTION WHEN SQLSTATE '1234' THEN RETURN 2;\nEND $$", "E:42601" },
        .{ "CREATE FUNCTION x15() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  RAISE NOTICE 'note %', 1 USING HINT = 'nh';\n  RAISE WARNING 'warn';\n  RAISE EXCEPTION 'E' USING ERRCODE = 'U9999', HINT = 'eh';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x15()", "E:U9999" },
        .{ "CREATE TABLE log (msg text)", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION x16() RETURNS text LANGUAGE plpgsql AS $$\nBEGIN\n  INSERT INTO log VALUES ('kept');\n  BEGIN\n    INSERT INTO log VALUES ('undone');\n    RAISE SQLSTATE 'U0004';\n  EXCEPTION WHEN others THEN\n    INSERT INTO log VALUES ('handler ' || SQLSTATE);\n  END;\n  RETURN (SELECT string_agg(msg, ',' ORDER BY msg) FROM log);\nEND $$", "C:CREATE FUNCTION" },
    });
    probe = "SELECT msg FROM log ORDER BY msg";
    try steps(0, &.{
        .{ "SELECT x16()", "T:x16/25;handler U0004,kept C:SELECT 1" },
        .{ "SELECT msg FROM log ORDER BY msg", "T:msg/25;handler U0004;kept C:SELECT 2" },
        .{ "CREATE FUNCTION x17() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  ASSERT 1 = 2, 'math is broken';\n  RETURN 1;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x17()", "E:P0004" },
        .{ "SET plpgsql.check_asserts = off", "C:SET" },
        .{ "SELECT x17()", "T:x17/23;1 C:SELECT 1" },
        .{ "RESET plpgsql.check_asserts", "C:RESET" },
        .{ "SELECT x17()", "E:P0004" },
        .{ "CREATE FUNCTION x18() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  ASSERT NULL;\n  RETURN 1;\nEXCEPTION WHEN others THEN RETURN 2;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x18()", "E:P0004" },
        .{ "CREATE FUNCTION x19() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  ASSERT false;\n  RETURN 1;\nEXCEPTION WHEN assert_failure THEN RETURN 3;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT x19()", "T:x19/23;3 C:SELECT 1" },
        .{ "CREATE FUNCTION k2(x int) RETURNS text LANGUAGE plpgsql AS $$\nBEGIN\n  CASE WHEN x < 0 THEN RETURN 'neg'; WHEN x > 0 THEN RETURN 'pos'; END CASE;\nEXCEPTION WHEN case_not_found THEN RETURN 'zero ' || SQLSTATE;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT k2(-1), k2(0), k2(5)", "T:k2/25,k2/25,k2/25;neg|zero 20000|pos C:SELECT 1" },
        .{ "CREATE FUNCTION k3(x int) RETURNS text LANGUAGE plpgsql AS $$\nBEGIN\n  CASE x WHEN 1, 2 THEN RETURN 'low'; WHEN 3 THEN RETURN 'three'; END CASE;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT k3(2), k3(3)", "T:k3/25,k3/25;low|three C:SELECT 1" },
        .{ "SELECT k3(5)", "E:20000" },
    });
}

fn section_declarations() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TABLE t (id int primary key, v varchar(10), n numeric(6,2))", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION d1() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE a int := 1; b int DEFAULT a + 1; c CONSTANT text := 'k'; d int NOT NULL := 5; e numeric(5,2) := 3.14159;\nBEGIN\n  RETURN a || ',' || b || ',' || c || ',' || d || ',' || e;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT d1()", "T:d1/25;1,2,k,5,3.14 C:SELECT 1" },
        .{ "CREATE FUNCTION d2() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE c CONSTANT int := 1;\nBEGIN\n  c := 2;\n  RETURN c;\nEND $$", "E:22005" },
        .{ "CREATE FUNCTION d3() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE d int NOT NULL := 1;\nBEGIN\n  d := NULL;\n  RETURN d;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT d3()", "E:22004" },
        .{ "CREATE FUNCTION d4() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE d int NOT NULL;\nBEGIN\n  RETURN d;\nEND $$", "E:22004" },
        .{ "CREATE FUNCTION d5(x int) RETURNS int LANGUAGE plpgsql AS $$\nDECLARE d int NOT NULL := x;\nBEGIN\n  RETURN d;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT d5(1)", "T:d5/23;1 C:SELECT 1" },
        .{ "SELECT d5(NULL)", "E:22004" },
        .{ "CREATE FUNCTION d6() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE v t.v%TYPE := 'typed'; i t.id%TYPE := 7; n public.t.n%TYPE := 1.234; w v%TYPE := 'xx';\nBEGIN\n  RETURN v || i || n || pg_typeof(i) || pg_typeof(v) || pg_typeof(n) || pg_typeof(w);\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT d6()", "T:d6/25;typed71.23integercharacter varyingnumericcharacter varying C:SELECT 1" },
        .{ "CREATE FUNCTION d6b() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE v t.nope%TYPE;\nBEGIN\n  RETURN 'x';\nEND $$", "E:42703" },
        .{ "CREATE FUNCTION d6c() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE v nosuch.col%TYPE;\nBEGIN\n  RETURN 'x';\nEND $$", "E:42P01" },
        .{ "CREATE FUNCTION d6d() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE v t.v%TYPE := 'longer than ten';\nBEGIN\n  RETURN v;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT d6d()", "E:22001" },
        .{ "CREATE FUNCTION d7(int, text) RETURNS text LANGUAGE plpgsql AS $$\nDECLARE n ALIAS FOR $1; s ALIAS FOR $2; s2 ALIAS FOR s;\nBEGIN\n  n := n + 1;\n  RETURN n || s || $1 || s2;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT d7(3, 'z')", "T:d7/25;4z4z C:SELECT 1" },
        .{ "CREATE FUNCTION d8() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE n ALIAS FOR $1;\nBEGIN\n  RETURN 'x';\nEND $$", "E:42704" },
        .{ "CREATE FUNCTION d11(p int) RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  p := p * 2;\n  RETURN d11.p + 1;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT d11(4)", "T:d11/23;9 C:SELECT 1" },
        .{ "CREATE FUNCTION d12() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE x int := 1; y int := 2;\nBEGIN\n  SELECT 10, 20 INTO x, y;\n  RETURN x + y;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT d12()", "T:d12/23;30 C:SELECT 1" },
        .{ "CREATE FUNCTION d13() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE a int := 1;\nBEGIN\n  DECLARE a int := 2; b int := a * 10;\n  BEGIN\n    RETURN a || ',' || b;\n  END;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT d13()", "T:d13/25;2,20 C:SELECT 1" },
    });
}

fn section_internal() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE FUNCTION myadd(int, int) RETURNS int LANGUAGE internal IMMUTABLE STRICT AS 'int4pl'", "C:CREATE FUNCTION" },
    });
    probe = "SELECT proname, prosrc FROM pg_proc WHERE pronamespace = 2200 ORDER BY proname";
    try steps(0, &.{
        .{ "SELECT myadd(2, 3), myadd(NULL, 1)", "T:myadd/23,myadd/23;5|\\N C:SELECT 1" },
        .{ "SELECT proname, prolang, prosrc, provolatile, proisstrict FROM pg_proc WHERE proname = 'myadd'", "T:proname/19,prolang/26,prosrc/25,provolatile/18,proisstrict/16;myadd|12|int4pl|i|t C:SELECT 1" },
        .{ "SELECT l.lanname, p.prosrc FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang WHERE proname = 'myadd'", "T:lanname/19,prosrc/25;internal|int4pl C:SELECT 1" },
        .{ "CREATE FUNCTION mylen(text) RETURNS int LANGUAGE internal AS 'textlen'", "C:CREATE FUNCTION" },
        .{ "SELECT mylen('hello')", "T:mylen/23;5 C:SELECT 1" },
        .{ "CREATE FUNCTION bad1(int) RETURNS int LANGUAGE internal AS 'no_such_symbol'", "E:42883" },
        .{ "CREATE FUNCTION myupper(text) RETURNS text LANGUAGE internal AS 'upper'", "C:CREATE FUNCTION" },
        .{ "SELECT myupper('abc')", "T:myupper/25;ABC C:SELECT 1" },
        .{ "CREATE FUNCTION myabs(int) RETURNS int LANGUAGE internal AS 'int4abs'", "C:CREATE FUNCTION" },
        .{ "SELECT myabs(-4)", "T:myabs/23;4 C:SELECT 1" },
        .{ "CREATE FUNCTION myeq(int, int) RETURNS boolean LANGUAGE internal AS 'int4eq'", "C:CREATE FUNCTION" },
        .{ "SELECT myeq(1, 1), myeq(1, 2)", "T:myeq/16,myeq/16;t|f C:SELECT 1" },
        .{ "CREATE FUNCTION mycat(text, text) RETURNS text LANGUAGE internal STRICT AS 'textcat'", "C:CREATE FUNCTION" },
        .{ "SELECT mycat('a', 'b'), mycat('a', NULL)", "T:mycat/25,mycat/25;ab|\\N C:SELECT 1" },
        .{ "CREATE FUNCTION mynum(numeric, numeric) RETURNS numeric LANGUAGE internal AS 'numeric_add'", "C:CREATE FUNCTION" },
        .{ "SELECT mynum(1.5, 2.25)", "T:mynum/1700;3.75 C:SELECT 1" },
        .{ "CREATE FUNCTION myf8(float8, float8) RETURNS float8 LANGUAGE internal AS 'float8mul'", "C:CREATE FUNCTION" },
        .{ "SELECT myf8(1.5, 4)", "T:myf8/701;6 C:SELECT 1" },
        .{ "CREATE FUNCTION mysub(text, int, int) RETURNS text LANGUAGE internal AS 'text_substr'", "C:CREATE FUNCTION" },
        .{ "SELECT mysub('abcdef', 2, 3)", "T:mysub/25;bcd C:SELECT 1" },
        .{ "CREATE PROCEDURE proc_internal(int) LANGUAGE internal AS 'int4abs'", "C:CREATE PROCEDURE" },
        .{ "SELECT prokind, prosrc FROM pg_proc WHERE proname = 'proc_internal'", "T:prokind/18,prosrc/25;p|int4abs C:SELECT 1" },
        .{ "CREATE FUNCTION wrong_body() RETURNS int LANGUAGE internal RETURN 1", "E:42P13" },
        .{ "SELECT routine_name, routine_body, external_language FROM information_schema.routines WHERE routine_name IN ('myadd', 'mylen') ORDER BY 1", "T:routine_name/19,routine_body/1043,external_language/1043;myadd|EXTERNAL|INTERNAL;mylen|EXTERNAL|INTERNAL C:SELECT 2" },
        .{ "DROP FUNCTION myadd(int, int)", "C:DROP FUNCTION" },
        .{ "SELECT count(*) FROM pg_proc WHERE proname = 'myadd'", "T:count/20;0 C:SELECT 1" },
    });
}

fn section_returning_deferred() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TABLE d (id int, note text)", "C:CREATE TABLE" },
        .{ "CREATE TABLE dlog (msg text)", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION dtrig() RETURNS trigger LANGUAGE plpgsql AS $$\nBEGIN\n  INSERT INTO dlog VALUES ('deferred ' || NEW.id || ' ' || NEW.note);\n  RETURN NULL;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE CONSTRAINT TRIGGER dct AFTER INSERT OR UPDATE ON d DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION dtrig()", "C:CREATE TRIGGER" },
    });
    probe = "SELECT msg FROM dlog ORDER BY msg";
    try steps(0, &.{
        .{ "INSERT INTO d VALUES (1, 'a'), (2, 'b') RETURNING id, note", "T:id/23,note/25;1|a;2|b C:INSERT 0 2" },
        .{ "SELECT * FROM dlog ORDER BY msg", "T:msg/25;deferred 1 a;deferred 2 b C:SELECT 2" },
        .{ "UPDATE d SET note = note || '!' WHERE id = 2 RETURNING *", "T:id/23,note/25;2|b! C:UPDATE 1" },
        .{ "DELETE FROM dlog WHERE msg LIKE '%a' RETURNING msg", "T:msg/25;deferred 1 a C:DELETE 1" },
        .{ "WITH x AS (INSERT INTO d VALUES (3, 'c') RETURNING id) SELECT id * 10 FROM x", "T:?column?/23;30 C:SELECT 1" },
        .{ "SELECT * FROM dlog ORDER BY msg", "T:msg/25;deferred 2 b;deferred 2 b!;deferred 3 c C:SELECT 3" },
        .{ "CREATE FUNCTION dfail() RETURNS trigger LANGUAGE plpgsql AS $$\nBEGIN\n  IF NEW.id = 9 THEN RAISE EXCEPTION 'deferred failure %', NEW.id; END IF;\n  RETURN NULL;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE CONSTRAINT TRIGGER dct2 AFTER INSERT ON d DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION dfail()", "C:CREATE TRIGGER" },
        .{ "INSERT INTO d VALUES (9, 'z') RETURNING id", "E:P0001" },
        .{ "INSERT INTO d VALUES (8, 'y') RETURNING id, note || '?'", "T:id/23,?column?/25;8|y? C:INSERT 0 1" },
        .{ "SELECT count(*) FROM d", "T:count/20;4 C:SELECT 1" },
        .{ "SELECT * FROM dlog ORDER BY msg", "T:msg/25;deferred 2 b;deferred 2 b!;deferred 3 c;deferred 8 y C:SELECT 4" },
    });
}

fn section_schema_create() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE SCHEMA s1", "C:CREATE SCHEMA" },
        .{ "CREATE ROLE w6r_alice LOGIN", "C:CREATE ROLE" },
        .{ "SET ROLE w6r_alice", "C:SET" },
        .{ "CREATE FUNCTION s1.f1() RETURNS int LANGUAGE sql AS 'SELECT 1'", "E:42501" },
        .{ "CREATE PROCEDURE s1.p1() LANGUAGE sql AS 'SELECT 1'", "E:42501" },
        .{ "CREATE FUNCTION public.f2() RETURNS int LANGUAGE sql AS 'SELECT 2'", "E:42501" },
        .{ "CREATE FUNCTION f3() RETURNS int LANGUAGE plpgsql AS $$ BEGIN RETURN 3; END $$", "E:42501" },
        .{ "RESET ROLE", "C:RESET" },
        .{ "GRANT CREATE ON SCHEMA s1 TO w6r_alice", "C:GRANT" },
        .{ "SET ROLE w6r_alice", "C:SET" },
        .{ "CREATE FUNCTION s1.f1() RETURNS int LANGUAGE sql AS 'SELECT 1'", "C:CREATE FUNCTION" },
        .{ "CREATE OR REPLACE FUNCTION s1.f1() RETURNS int LANGUAGE sql AS 'SELECT 11'", "C:CREATE FUNCTION" },
        .{ "RESET ROLE", "C:RESET" },
        .{ "SELECT s1.f1()", "T:f1/23;11 C:SELECT 1" },
        .{ "REVOKE CREATE ON SCHEMA s1 FROM w6r_alice", "C:REVOKE" },
        .{ "SET ROLE w6r_alice", "C:SET" },
        .{ "CREATE OR REPLACE FUNCTION s1.f1() RETURNS int LANGUAGE sql AS 'SELECT 111'", "E:42501" },
        .{ "RESET ROLE", "C:RESET" },
        .{ "SELECT s1.f1()", "T:f1/23;11 C:SELECT 1" },
        .{ "GRANT CREATE ON SCHEMA public TO w6r_alice", "C:GRANT" },
        .{ "SET ROLE w6r_alice", "C:SET" },
        .{ "CREATE FUNCTION public.f2() RETURNS int LANGUAGE sql AS 'SELECT 2'", "C:CREATE FUNCTION" },
        .{ "CREATE PROCEDURE p3() LANGUAGE plpgsql AS $$ BEGIN NULL; END $$", "C:CREATE PROCEDURE" },
        .{ "RESET ROLE", "C:RESET" },
        .{ "SELECT p.proname, r.rolname FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner WHERE p.proname IN ('f1', 'f2', 'p3') ORDER BY 1", "T:proname/19,rolname/19;f1|w6r_alice;f2|w6r_alice;p3|w6r_alice C:SELECT 3" },
    });
}

fn section_alter_view() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TABLE t (id int primary key, v text)", "C:CREATE TABLE" },
        .{ "INSERT INTO t VALUES (1, 'a'), (2, 'b')", "C:INSERT 0 2" },
        .{ "CREATE VIEW v1 AS SELECT id, v FROM t WHERE id > 0", "C:CREATE VIEW" },
    });
    probe = "SELECT relname, relnamespace, reloptions::text FROM pg_class WHERE relkind = 'v' ORDER BY relname";
    try steps(0, &.{
        .{ "ALTER VIEW v1 SET (check_option = local)", "C:ALTER VIEW" },
        .{ "SELECT relname, reloptions FROM pg_class WHERE relname = 'v1'", "T:relname/19,reloptions/1009;v1|{check_option=local} C:SELECT 1" },
        .{ "SELECT table_name, check_option FROM information_schema.views WHERE table_name = 'v1'", "T:table_name/19,check_option/1043;v1|LOCAL C:SELECT 1" },
        .{ "INSERT INTO v1 VALUES (-1, 'neg')", "E:44000" },
        .{ "ALTER VIEW v1 SET (security_barrier = true, security_invoker)", "C:ALTER VIEW" },
        .{ "SELECT reloptions FROM pg_class WHERE relname = 'v1'", "T:reloptions/1009;{check_option=local,security_barrier=true,security_invoker=true} C:SELECT 1" },
        .{ "ALTER VIEW v1 RESET (check_option)", "C:ALTER VIEW" },
        .{ "SELECT reloptions FROM pg_class WHERE relname = 'v1'", "T:reloptions/1009;{security_barrier=true,security_invoker=true} C:SELECT 1" },
        .{ "INSERT INTO v1 VALUES (-1, 'neg')", "C:INSERT 0 1" },
        .{ "ALTER VIEW v1 SET (check_option = bogus)", "E:22023" },
        .{ "ALTER VIEW v1 SET (unknown_opt = 1)", "E:22023" },
        .{ "ALTER VIEW v1 SET (security_barrier = maybe)", "E:22023" },
        .{ "ALTER VIEW v1 SET (security_invoker = false)", "C:ALTER VIEW" },
        .{ "SELECT reloptions FROM pg_class WHERE relname = 'v1'", "T:reloptions/1009;{security_barrier=true,security_invoker=false} C:SELECT 1" },
        .{ "ALTER VIEW v1 RESET (security_barrier, security_invoker)", "C:ALTER VIEW" },
        .{ "SELECT reloptions FROM pg_class WHERE relname = 'v1'", "T:reloptions/1009;\\N C:SELECT 1" },
        .{ "ALTER VIEW v1 SET (check_option = 'cascaded')", "C:ALTER VIEW" },
        .{ "SELECT reloptions FROM pg_class WHERE relname = 'v1'", "T:reloptions/1009;{check_option=cascaded} C:SELECT 1" },
        .{ "ALTER VIEW v1 RESET (check_option)", "C:ALTER VIEW" },
        .{ "CREATE VIEW v2 WITH (security_barrier) AS SELECT * FROM t", "C:CREATE VIEW" },
        .{ "CREATE VIEW v3 WITH (check_option = local, security_invoker = true) AS SELECT * FROM t WHERE v <> 'x'", "C:CREATE VIEW" },
        .{ "SELECT relname, reloptions FROM pg_class WHERE relname IN ('v2', 'v3') ORDER BY 1", "T:relname/19,reloptions/1009;v2|{security_barrier=true};v3|{check_option=local,security_invoker=true} C:SELECT 2" },
        .{ "INSERT INTO v3 VALUES (3, 'x')", "E:44000" },
        .{ "ALTER VIEW v1 ALTER COLUMN v SET DEFAULT 'dflt'", "C:ALTER VIEW" },
        .{ "SELECT column_name, column_default FROM information_schema.columns WHERE table_name = 'v1' ORDER BY ordinal_position", "T:column_name/19,column_default/1043;id|\\N;v|'dflt'::text C:SELECT 2" },
        .{ "INSERT INTO v1 (id) VALUES (20)", "C:INSERT 0 1" },
        .{ "INSERT INTO v1 VALUES (22)", "C:INSERT 0 1" },
        .{ "INSERT INTO v1 VALUES (23, DEFAULT), (24, 'given')", "C:INSERT 0 2" },
        .{ "SELECT * FROM t WHERE id >= 20 ORDER BY id", "T:id/23,v/25;20|dflt;22|dflt;23|dflt;24|given C:SELECT 4" },
        .{ "ALTER VIEW v1 ALTER COLUMN v DROP DEFAULT", "C:ALTER VIEW" },
        .{ "INSERT INTO v1 (id) VALUES (21)", "C:INSERT 0 1" },
        .{ "SELECT * FROM t WHERE id = 21", "T:id/23,v/25;21|\\N C:SELECT 1" },
        .{ "ALTER VIEW v1 ALTER COLUMN nope SET DEFAULT 1", "E:42703" },
        .{ "ALTER VIEW v1 ALTER v SET DEFAULT 'again'", "C:ALTER VIEW" },
        .{ "INSERT INTO v1 (id) VALUES (25) RETURNING *", "T:id/23,v/25;25|again C:INSERT 0 1" },
        .{ "ALTER VIEW v1 RENAME TO v1r", "C:ALTER VIEW" },
        .{ "SELECT count(*) FROM v1r", "T:count/20;8 C:SELECT 1" },
        .{ "SELECT count(*) FROM v1", "E:42P01" },
        .{ "ALTER VIEW v1r RENAME COLUMN v TO vv", "C:ALTER VIEW" },
        .{ "SELECT vv FROM v1r WHERE id = 1", "T:vv/25;a C:SELECT 1" },
        .{ "INSERT INTO v1r (id) VALUES (26)", "C:INSERT 0 1" },
        .{ "SELECT v FROM t WHERE id = 26", "T:v/25;again C:SELECT 1" },
        .{ "CREATE ROLE w6r_bob", "C:CREATE ROLE" },
        .{ "ALTER VIEW v1r OWNER TO w6r_bob", "C:ALTER VIEW" },
        .{ "GRANT SELECT ON t TO w6r_bob", "C:GRANT" },
        .{ "SELECT viewowner FROM pg_views WHERE viewname = 'v1r'", "T:viewowner/19;w6r_bob C:SELECT 1" },
        .{ "CREATE SCHEMA vs", "C:CREATE SCHEMA" },
        .{ "ALTER VIEW v1r SET SCHEMA vs", "C:ALTER VIEW" },
        .{ "SELECT schemaname, viewname FROM pg_views WHERE viewname = 'v1r'", "T:schemaname/19,viewname/19;vs|v1r C:SELECT 1" },
        .{ "SELECT count(*) FROM vs.v1r", "T:count/20;9 C:SELECT 1" },
        .{ "SELECT count(*) FROM v1r", "E:42P01" },
        .{ "ALTER VIEW IF EXISTS nosuch RENAME TO x", "C:ALTER VIEW" },
        .{ "ALTER VIEW t RENAME TO tt", "E:42809" },
        .{ "ALTER VIEW v2 RENAME TO v3", "E:42P07" },
        .{ "ALTER TABLE v2 RENAME TO v2t", "C:ALTER TABLE" },
        .{ "SELECT count(*) FROM v2t", "T:count/20;10 C:SELECT 1" },
        .{ "ALTER TABLE v2t ALTER COLUMN v SET DEFAULT 'via table'", "C:ALTER TABLE" },
        .{ "INSERT INTO v2t (id) VALUES (30)", "C:INSERT 0 1" },
        .{ "SELECT v FROM t WHERE id = 30", "T:v/25;via table C:SELECT 1" },
        .{ "ALTER VIEW nosuch OWNER TO w6r_bob", "E:42P01" },
        .{ "ALTER VIEW t OWNER TO w6r_bob", "E:42809" },
        .{ "CREATE VIEW v4 AS SELECT id FROM v3", "C:CREATE VIEW" },
        .{ "DROP VIEW v4", "C:DROP VIEW" },
        .{ "ALTER VIEW v3 RENAME TO v3x", "C:ALTER VIEW" },
        .{ "SELECT count(*) FROM v3x", "T:count/20;10 C:SELECT 1" },
    });
}

fn section_rules() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TABLE t (id int primary key, v text)", "C:CREATE TABLE" },
        .{ "INSERT INTO t VALUES (1,'a'),(2,'b'),(3,'c')", "C:INSERT 0 3" },
        .{ "CREATE TABLE audit (op text, id int)", "C:CREATE TABLE" },
        .{ "LISTEN tchan", "C:LISTEN" },
        .{ "CREATE RULE r1 AS ON DELETE TO t DO ALSO NOTIFY tchan", "C:CREATE RULE" },
    });
    probe = "SELECT id, v FROM t ORDER BY id";
    try steps(0, &.{
        .{ "DELETE FROM t WHERE id = 99", "C:DELETE 0 A:tchan:" },
        .{ "DELETE FROM t WHERE id = 3", "C:DELETE 1 A:tchan:" },
        .{ "SELECT definition FROM pg_rules WHERE rulename = 'r1'", "T:definition/25;CREATE RULE r1 AS\n    ON DELETE TO public.t DO\n NOTIFY tchan; C:SELECT 1" },
        .{ "CREATE RULE r2 AS ON UPDATE TO t DO INSTEAD NOTIFY tchan, 'payload'", "C:CREATE RULE" },
        .{ "UPDATE t SET v = 'z'", "C:UPDATE 0 A:tchan:payload" },
        .{ "SELECT * FROM t ORDER BY id", "T:id/23,v/25;1|a;2|b C:SELECT 2" },
        .{ "DROP RULE r2 ON t", "C:DROP RULE" },
        .{ "CREATE RULE r3 AS ON INSERT TO t DO ALSO (INSERT INTO audit VALUES ('ins', NEW.id); NOTIFY tchan)", "C:CREATE RULE" },
        .{ "INSERT INTO t VALUES (4, 'd'), (5, 'e')", "C:INSERT 0 2 A:tchan:" },
        .{ "SELECT * FROM audit ORDER BY id", "T:op/25,id/23;ins|4;ins|5 C:SELECT 2" },
        .{ "CREATE RULE r4 AS ON INSERT TO audit WHERE NEW.id > 100 DO ALSO NOTIFY big", "E:42P17" },
        .{ "CREATE RULE r5 AS ON INSERT TO audit DO ALSO INSERT INTO t VALUES (NEW.id + 100, 'x') RETURNING *", "E:0A000" },
    });
}

fn section_var_star() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TABLE t (id int primary key, v text)", "C:CREATE TABLE" },
        .{ "CREATE TABLE t2 (id int, v text)", "C:CREATE TABLE" },
        .{ "CREATE TABLE log2 (id int, v text)", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION trg() RETURNS trigger LANGUAGE plpgsql AS $$\nBEGIN\n  INSERT INTO log2 SELECT NEW.*;\n  INSERT INTO log2 VALUES (NEW.*);\n  RETURN NEW;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE TRIGGER tb AFTER INSERT ON t FOR EACH ROW EXECUTE FUNCTION trg()", "C:CREATE TRIGGER" },
        .{ "INSERT INTO t VALUES (1,'a'),(2,'b')", "C:INSERT 0 2" },
        .{ "SELECT * FROM log2 ORDER BY id", "T:id/23,v/25;1|a;1|a;2|b;2|b C:SELECT 4" },
        .{ "CREATE FUNCTION s2() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE r t;\nBEGIN\n  FOR r IN SELECT * FROM t ORDER BY id LOOP\n    INSERT INTO t2 VALUES (r.*);\n    INSERT INTO t2 SELECT r.*;\n    INSERT INTO t2 VALUES (r.id + 10, r.v), (r.*);\n  END LOOP;\n  RETURN (SELECT count(*) FROM t2);\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT s2()", "T:s2/23;8 C:SELECT 1" },
        .{ "SELECT * FROM t2 ORDER BY id, v", "T:id/23,v/25;1|a;1|a;1|a;2|b;2|b;2|b;11|a;12|b C:SELECT 8" },
        .{ "CREATE FUNCTION s4() RETURNS SETOF t LANGUAGE plpgsql AS $$\nDECLARE r t;\nBEGIN\n  FOR r IN SELECT * FROM t ORDER BY id LOOP\n    RETURN QUERY SELECT r.*;\n    RETURN QUERY SELECT r.* FROM t WHERE t.id = r.id;\n  END LOOP;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT * FROM s4()", "T:id/23,v/25;1|a;1|a;2|b;2|b C:SELECT 4" },
        .{ "CREATE FUNCTION s5() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE r t; x int; y text;\nBEGIN\n  SELECT * INTO r FROM t WHERE id = 2;\n  SELECT r.* INTO x, y;\n  RETURN x || y;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT s5()", "T:s5/25;2b C:SELECT 1" },
        .{ "CREATE FUNCTION s6() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE r t; x int; y text;\nBEGIN\n  SELECT r.* INTO x, y;\n  RETURN coalesce(x::text, 'n') || coalesce(y, 'n');\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT s6()", "T:s6/25;nn C:SELECT 1" },
        .{ "CREATE FUNCTION s7() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE i int := 3; x int;\nBEGIN\n  SELECT i.* INTO x;\n  RETURN x;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT s7()", "E:42P01" },
        .{ "CREATE FUNCTION s9() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE r t; q text;\nBEGIN\n  r := ROW(8, 'k');\n  PERFORM r.*;\n  SELECT string_agg(u::text, ';') INTO q FROM (SELECT r.*, r.id + 1 AS n) u;\n  RETURN q;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT s9()", "T:s9/25;(8,k,9) C:SELECT 1" },
        .{ "CREATE FUNCTION s10() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  SELECT * INTO r FROM t WHERE id = 1;\n  INSERT INTO t2 VALUES (r.*);\n  RETURN 'x';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT s10()", "E:42809" },
        .{ "DO $$ DECLARE r t; BEGIN SELECT * INTO r FROM t WHERE id = 1; PERFORM r.*; END $$", "C:DO" },
        .{ "CREATE FUNCTION s1() RETURNS SETOF t LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  FOR r IN SELECT * FROM t ORDER BY id LOOP\n    RETURN QUERY SELECT r.*;\n  END LOOP;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT * FROM s1()", "E:42809" },
        .{ "CREATE FUNCTION s3r() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE r record; x int; y text;\nBEGIN\n  SELECT * INTO r FROM t WHERE id = 2;\n  SELECT r.* INTO x, y;\n  RETURN x || y;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT s3r()", "E:42809" },
        .{ "SELECT t.*", "E:42P01" },
        .{ "SELECT *", "E:42601" },
    });
}

fn section_view_temp_schema() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TABLE t (id int primary key, v text)", "C:CREATE TABLE" },
        .{ "CREATE SCHEMA s1", "C:CREATE SCHEMA" },
        .{ "CREATE VIEW pv AS SELECT * FROM t", "C:CREATE VIEW" },
        .{ "ALTER VIEW pv SET SCHEMA pg_temp", "E:0A000" },
        .{ "CREATE TEMP VIEW tv AS SELECT * FROM t", "C:CREATE VIEW" },
        .{ "ALTER VIEW tv SET SCHEMA s1", "E:0A000" },
        .{ "ALTER VIEW tv SET SCHEMA pg_temp", "E:0A000" },
        .{ "ALTER VIEW pv SET SCHEMA pg_temp", "E:0A000" },
        .{ "ALTER VIEW pv SET SCHEMA s1", "C:ALTER VIEW" },
        .{ "SELECT n.nspname = 's1' FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE relname = 'pv'", "T:?column?/16;t C:SELECT 1" },
        .{ "ALTER VIEW tv RENAME TO tv2", "C:ALTER VIEW" },
        .{ "ALTER VIEW tv2 SET (security_barrier)", "C:ALTER VIEW" },
        .{ "SELECT relname, reloptions FROM pg_class WHERE relname = 'tv2'", "T:relname/19,reloptions/1009;tv2|{security_barrier=true} C:SELECT 1" },
    });
}

// GENERATED-END
/// Round 11 (plpgsql lane): RETURNS record, composite RETURN / RETURN NEXT
/// of record values by position (convert_tuples_by_position), rows assigned
/// to composite variables (exec_move_row), $n and record.field[...]
/// targets, FOREACH into several targets, record shapes reused across
/// loops, unknown statements, reg values into string variables and
/// ROW(t.*) in row-wise comparisons.
fn section_r11_records() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TYPE pair AS (a int, b text)", "C:CREATE TYPE" },
        .{ "CREATE FUNCTION r1() RETURNS pair LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  SELECT 1 AS x, 'q'::text AS y INTO r;\n  RETURN r;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT * FROM r1()", "T:a/23,b/25;1|q C:SELECT 1" },
        .{ "CREATE FUNCTION r1b() RETURNS pair LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  SELECT 1 AS x, 2 AS y INTO r;\n  RETURN r;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT * FROM r1b()", "E:42804" },
        .{ "CREATE FUNCTION r1c() RETURNS pair LANGUAGE plpgsql AS $$\nBEGIN\n  RETURN 1;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT * FROM r1c()", "E:42804" },
        .{ "CREATE FUNCTION r2() RETURNS record LANGUAGE plpgsql AS $$\nBEGIN\n  RETURN (1, 'x'::text);\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT r2()", "T:r2/2249;(1,x) C:SELECT 1" },
        .{ "CREATE FUNCTION r3() RETURNS SETOF pair LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  FOR r IN SELECT * FROM (VALUES (1, 'u'::text), (2, 'v')) v(a, b) ORDER BY a LOOP\n    RETURN NEXT r;\n  END LOOP;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT * FROM r3()", "T:a/23,b/25;1|u;2|v C:SELECT 2" },
        .{ "CREATE FUNCTION r4() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE p pair;\nBEGIN\n  p := ROW(5, 'z');\n  RETURN p.a || p.b;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT r4()", "T:r4/25;5z C:SELECT 1" },
        .{ "CREATE FUNCTION p1(int) RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  $1 := $1 + 1;\n  RETURN $1;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT p1(4)", "T:p1/23;5 C:SELECT 1" },
        .{ "CREATE FUNCTION p2() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  SELECT ARRAY[1,2,3] AS ar INTO r;\n  r.ar[2] := 9;\n  RETURN r.ar::text;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT p2()", "T:p2/25;{1,9,3} C:SELECT 1" },
        .{ "CREATE FUNCTION e1() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE x int; y text; acc text := '';\nBEGIN\n  FOREACH x, y IN ARRAY ARRAY[ROW(1, 'a')::pair, ROW(2, 'b')::pair] LOOP\n    acc := acc || x || y;\n  END LOOP;\n  RETURN acc;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT e1()", "T:e1/25;1a2b C:SELECT 1" },
        .{ "CREATE FUNCTION e2() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE x int; y int;\nBEGIN\n  FOREACH x, y IN ARRAY ARRAY[1, 2] LOOP\n    RETURN 'loop';\n  END LOOP;\n  RETURN 'none';\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT e2()", "E:42804" },
        .{ "CREATE FUNCTION l1() RETURNS int LANGUAGE plpgsql AS $$\nDECLARE n int := 0; r record;\nBEGIN\n  FOR k IN 1..6 LOOP\n    FOR r IN SELECT i AS a, 'x'::text AS b FROM generate_series(1, 2) i LOOP\n      n := n + r.a;\n    END LOOP;\n  END LOOP;\n  RETURN n;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT l1()", "T:l1/23;18 C:SELECT 1" },
        .{ "CREATE FUNCTION b1() RETURNS int LANGUAGE plpgsql AS $$\nBEGIN\n  foo bar;\n  RETURN 1;\nEND $$", "E:42601" },
        .{ "CREATE TABLE rr (a int, b text)", "C:CREATE TABLE" },
        .{ "INSERT INTO rr VALUES (1, 'x'), (2, NULL)", "C:INSERT 0 2" },
        .{ "CREATE FUNCTION g1() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE s text;\nBEGIN\n  s := 'rr'::regclass;\n  RETURN s;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT g1()", "T:g1/25;rr C:SELECT 1" },
        .{ "SELECT p.a, ROW(p.*) = ROW(q.*) FROM rr p JOIN rr q ON p.a = q.a ORDER BY p.a", "T:a/23,?column?/16;1|t;2|\\N C:SELECT 2" },
    });
}


/// Near lane (round 11, portals_inflight): the portal an OPEN sets up is
/// visible to the statements its query runs (pg_cursors) and cannot be
/// closed by them (PortalDrop, 24000).
fn section_portal_setup() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TABLE cl_p (a int)", "C:CREATE TABLE" },
        .{ "INSERT INTO cl_p SELECT generate_series(0, 19)", "C:INSERT 0 20" },
        .{ "CREATE FUNCTION cl_run(stmt text, late bool) RETURNS int LANGUAGE plpgsql VOLATILE AS $$ BEGIN\n  IF NOT late OR EXISTS (SELECT 1 FROM pg_cursors WHERE name IN ('c', '')) THEN\n    EXECUTE stmt;\n  END IF;\n  RETURN 1;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE FUNCTION cl_stab(stmt text, late bool) RETURNS int LANGUAGE sql STABLE AS $$ SELECT cl_run(stmt, late) $$", "C:CREATE FUNCTION" },
        .{ "BEGIN", "C:BEGIN" },
        .{ "DO $$\nDECLARE r refcursor := 'c';\nBEGIN\n  OPEN r FOR SELECT * FROM cl_p WHERE a < cl_stab('CLOSE c', true) + 5;\nEND $$", "E:24000" },
        .{ "ROLLBACK", "C:ROLLBACK" },
        .{ "BEGIN", "C:BEGIN" },
        .{ "DO $$\nDECLARE r refcursor := 'c';\nBEGIN\n  OPEN r FOR SELECT * FROM cl_p WHERE a < cl_stab('CLOSE c', false) + 5;\nEND $$", "E:24000" },
        .{ "ROLLBACK", "C:ROLLBACK" },
    });
}

/// Round 13 (plpgsql lane): a bound cursor's arguments in the error
/// context as read_cursor_args' one query, RETURN of a row with an untyped
/// literal (unknown) under "while casting return value", EXECUTE INTO a
/// composite variable, regclass input of a missing schema (42P01, regclassin), an event
/// trigger's own expressions reading the table_rewrite state, and the
/// commands CREATE SCHEMA collects (pg_event_trigger_ddl_commands order).
fn section_r13() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TABLE r13c (a int)", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION r13_cur() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE c1 CURSOR (p1 int, p2 int) FOR SELECT * FROM r13c WHERE a = p1 AND a = p2; c text;\nBEGIN\n  OPEN c1 (p2 := 77, p1 := 42/0);\n  RETURN 'opened';\nEXCEPTION WHEN division_by_zero THEN\n  GET STACKED DIAGNOSTICS c = PG_EXCEPTION_CONTEXT;\n  RETURN c;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT r13_cur()", "T:r13_cur/25;PL/pgSQL expression \"42/0 AS p1, 77 AS p2\"\nPL/pgSQL function r13_cur() line 4 at OPEN C:SELECT 1" },
        .{ "CREATE TYPE r13ct AS (x int, y varchar)", "C:CREATE TYPE" },
        .{ "CREATE FUNCTION r13_comp() RETURNS r13ct LANGUAGE plpgsql AS $$\nBEGIN\n  RETURN (1, 'hello');\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE FUNCTION r13_try(q text) RETURNS text LANGUAGE plpgsql AS $$\nDECLARE d text; c text;\nBEGIN\n  EXECUTE q;\n  RETURN 'ok';\nEXCEPTION WHEN OTHERS THEN\n  GET STACKED DIAGNOSTICS d = PG_EXCEPTION_DETAIL, c = PG_EXCEPTION_CONTEXT;\n  RETURN d || '|' || split_part(c, E'\\n', 1);\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT r13_try('SELECT r13_comp()')", "T:r13_try/25;Returned type unknown does not match expected type character varying in column \"y\" (position 2).|PL/pgSQL function r13_comp() while casting return value to function's return type C:SELECT 1" },
        .{ "CREATE FUNCTION r13_poly(x anyelement) RETURNS anyelement LANGUAGE sql AS $$\n  select x + 1\n$$", "C:CREATE FUNCTION" },
        .{ "SELECT r13_poly(41)", "T:r13_poly/23;42 C:SELECT 1" },
        .{ "SELECT r13_try('SELECT r13_poly(point(3,4))')", "T:r13_try/25;|SQL function \"r13_poly\" during inlining C:SELECT 1" },
        .{ "CREATE TABLE r13w (a int)", "C:CREATE TABLE" },
        .{ "INSERT INTO r13w VALUES (1)", "C:INSERT 0 1" },
        .{ "CREATE TABLE r13wlog (n int)", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION r13_wt() RETURNS trigger LANGUAGE plpgsql AS $$\nBEGIN\n  INSERT INTO r13wlog VALUES (NEW.a);\n  RETURN NULL;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE TRIGGER r13_wt AFTER UPDATE ON r13w FOR EACH ROW WHEN (new.tableoid = old.tableoid AND new.tableoid <> 0) EXECUTE FUNCTION r13_wt()", "C:CREATE TRIGGER" },
        .{ "UPDATE r13w SET a = a + 1", "C:UPDATE 1" },
        .{ "SELECT n FROM r13wlog", "T:n/23;2 C:SELECT 1" },
        .{ "CREATE TABLE r13n (k int, v int NOT NULL)", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION r13_nt() RETURNS trigger LANGUAGE plpgsql AS $$\nBEGIN\n  RETURN ROW(NEW.k, NEW.v + 1)::r13n;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE TRIGGER r13_nt BEFORE INSERT ON r13n FOR EACH ROW EXECUTE FUNCTION r13_nt()", "C:CREATE TRIGGER" },
        .{ "INSERT INTO r13n VALUES (1, 10) RETURNING *", "T:k/23,v/23;1|11 C:INSERT 0 1" },
        .{ "CREATE FUNCTION r13_nt2() RETURNS trigger LANGUAGE plpgsql AS $$\nBEGIN\n  RETURN ROW(NEW.a, 1);\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE TRIGGER r13_nt2 BEFORE INSERT ON r13w FOR EACH ROW EXECUTE FUNCTION r13_nt2()", "C:CREATE TRIGGER" },
        .{ "INSERT INTO r13w VALUES (5)", "E:42804" },
        .{ "CREATE TABLE r13e (i int, y int)", "C:CREATE TABLE" },
        .{ "INSERT INTO r13e VALUES (10, 15)", "C:INSERT 0 1" },
        .{ "CREATE TYPE r13et AS (i int, y int)", "C:CREATE TYPE" },
        .{ "CREATE FUNCTION r13_ex() RETURNS text LANGUAGE plpgsql AS $$\nDECLARE rt r13e%rowtype; v r13et;\nBEGIN\n  EXECUTE 'SELECT * FROM r13e LIMIT 1' INTO rt;\n  EXECUTE 'SELECT 1, 2' INTO v;\n  RETURN rt.i || ',' || rt.y || ',' || v::text;\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT r13_ex()", "T:r13_ex/25;10,15,(1,2) C:SELECT 1" },
        .{ "SELECT 'r13_nonexistent.stuffs'::regclass", "E:42P01" },
        // text_regclass (a text value): the missing schema first (3F000).
        .{ "SELECT 'r13_nonexistent.stuffs'::text::regclass", "E:3F000" },
        .{ "SELECT 'public.r13_nonexistent'::text::regclass", "E:42P01" },
        .{ "CREATE FUNCTION r14_error1(text) RETURNS text LANGUAGE sql AS $$ SELECT relname::text FROM pg_class c WHERE c.oid = $1::regclass $$", "C:CREATE FUNCTION" },
        .{ "SELECT r14_error1('r13_nonexistent.stuffs')", "E:3F000" },
        // guc.sql's myfunc: a routine's SET clause and SET LOCAL end with
        // the call; a plain SET inside it survives (AtEOXact_GUC).
        .{ "SET work_mem = '3MB'", "C:SET" },
        .{ "CREATE FUNCTION r14_gf(int) RETURNS text LANGUAGE plpgsql SET work_mem = '1MB' AS $$\nBEGIN\n  SET LOCAL work_mem = '2MB';\n  RETURN current_setting('work_mem');\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT r14_gf(0), current_setting('work_mem')", "T:r14_gf/25,current_setting/25;2MB|3MB C:SELECT 1" },
        .{ "CREATE OR REPLACE FUNCTION r14_gf(int) RETURNS text LANGUAGE plpgsql SET work_mem = '1MB' AS $$\nBEGIN\n  SET work_mem = '2MB';\n  RETURN current_setting('work_mem');\nEND $$", "C:CREATE FUNCTION" },
        .{ "SELECT r14_gf(0), current_setting('work_mem')", "T:r14_gf/25,current_setting/25;2MB|2MB C:SELECT 1" },
        .{ "SELECT current_setting('work_mem')", "T:current_setting/25;2MB C:SELECT 1" },
        .{ "RESET work_mem", "C:RESET" },
        // guc.sql: check_output_plugin_libraries splits the value as a list.
        .{ "SELECT set_config('output_plugin_libraries', 'pgoutput,', true)", "E:22023" },
        .{ "SELECT set_config('output_plugin_libraries', 'pgoutput, \"a b\"', true)", "T:set_config/25;pgoutput, \"a b\" C:SELECT 1" },
        .{ "CREATE FUNCTION r13_rw() RETURNS event_trigger LANGUAGE plpgsql AS $$\nBEGIN\n  RAISE NOTICE 'rewriting % %', pg_event_trigger_table_rewrite_oid()::regclass, pg_event_trigger_table_rewrite_reason();\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE EVENT TRIGGER r13_rw ON table_rewrite EXECUTE FUNCTION r13_rw()", "C:CREATE EVENT TRIGGER" },
        .{ "CREATE TABLE r13rw (a int)", "C:CREATE TABLE" },
        .{ "ALTER TABLE r13rw ALTER COLUMN a TYPE bigint", "C:ALTER TABLE" },
        .{ "DROP EVENT TRIGGER r13_rw", "C:DROP EVENT TRIGGER" },
        // fast_default.sql (round 16): a virtual column rewrites nothing;
        // an added stored one is AT_REWRITE_DEFAULT_VAL (2).
        .{ "CREATE TABLE r16rwlog (n serial, r int)", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION r16_rw() RETURNS event_trigger LANGUAGE plpgsql AS $$\nBEGIN\n  INSERT INTO r16rwlog (r) VALUES (pg_event_trigger_table_rewrite_reason());\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE EVENT TRIGGER r16_rw ON table_rewrite EXECUTE FUNCTION r16_rw()", "C:CREATE EVENT TRIGGER" },
        .{ "CREATE TABLE r16v (a int, b int)", "C:CREATE TABLE" },
        .{ "INSERT INTO r16v VALUES (1, 2)", "C:INSERT 0 1" },
        .{ "ALTER TABLE r16v ADD COLUMN v int GENERATED ALWAYS AS (a + 1) VIRTUAL", "C:ALTER TABLE" },
        .{ "ALTER TABLE r16v ALTER COLUMN v TYPE bigint", "C:ALTER TABLE" },
        .{ "ALTER TABLE r16v ADD COLUMN s int GENERATED ALWAYS AS (55) STORED", "C:ALTER TABLE" },
        .{ "ALTER TABLE r16v ALTER COLUMN b TYPE bigint", "C:ALTER TABLE" },
        // AT_REWRITE_ACCESS_METHOD (8), for a materialized view too.
        .{ "CREATE ACCESS METHOD r20am TYPE TABLE HANDLER heap_tableam_handler", "C:CREATE ACCESS METHOD" },
        .{ "CREATE MATERIALIZED VIEW r20mv AS SELECT 1 AS a", "C:SELECT 1" },
        .{ "ALTER MATERIALIZED VIEW r20mv SET ACCESS METHOD r20am", "C:ALTER MATERIALIZED VIEW" },
        // fast_default.sql (round 21): USING with the column's own value
        // cast to a longer varchar rewrites nothing; a domain's volatile
        // DEFAULT and a volatile default argument each rewrite (2).
        .{ "CREATE TABLE r21v (a int)", "C:CREATE TABLE" },
        .{ "INSERT INTO r21v VALUES (1), (2)", "C:INSERT 0 2" },
        .{ "ALTER TABLE r21v ADD COLUMN b varchar(10) DEFAULT 'xxx'", "C:ALTER TABLE" },
        .{ "ALTER TABLE r21v ALTER COLUMN b TYPE varchar(20) USING b::varchar(20)", "C:ALTER TABLE" },
        .{ "CREATE DOMAIN r21dv AS int DEFAULT random(min=>10, max=>100)", "C:CREATE DOMAIN" },
        .{ "CREATE DOMAIN r21dc AS int DEFAULT 11", "C:CREATE DOMAIN" },
        .{ "ALTER TABLE r21v ADD COLUMN c r21dc", "C:ALTER TABLE" },
        .{ "SELECT string_agg(r::text, ',' ORDER BY n) FROM r16rwlog", "T:string_agg/25;2,4,8 C:SELECT 1" },
        .{ "ALTER TABLE r21v ADD COLUMN d r21dv", "C:ALTER TABLE" },
        .{ "CREATE FUNCTION r21fool(float8 DEFAULT random()) RETURNS float8 IMMUTABLE LANGUAGE sql AS 'select $1'", "C:CREATE FUNCTION" },
        .{ "ALTER TABLE r21v ADD COLUMN e float8 DEFAULT r21fool()", "C:ALTER TABLE" },
        .{ "SELECT string_agg(a || b || c || (d BETWEEN 10 AND 100), ',' ORDER BY a), count(DISTINCT e) FROM r21v", "T:string_agg/25,count/20;1xxx11true,2xxx11true|2 C:SELECT 1" },
        .{ "DROP TABLE r21v", "C:DROP TABLE" },
        .{ "DROP DOMAIN r21dv, r21dc", "C:DROP DOMAIN" },
        .{ "DROP EVENT TRIGGER r16_rw", "C:DROP EVENT TRIGGER" },
        .{ "SELECT string_agg(r::text, ',' ORDER BY n) FROM r16rwlog", "T:string_agg/25;2,4,8,2,2 C:SELECT 1" },
        .{ "DROP MATERIALIZED VIEW r20mv", "C:DROP MATERIALIZED VIEW" },
        .{ "CREATE TABLE r13log (n serial, line text)", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION r13_end() RETURNS event_trigger LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  FOR r IN SELECT * FROM pg_event_trigger_ddl_commands() LOOP\n    INSERT INTO r13log (line) VALUES (r.command_tag || ' ' || r.object_identity);\n  END LOOP;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE EVENT TRIGGER r13_end ON ddl_command_end EXECUTE FUNCTION r13_end()", "C:CREATE EVENT TRIGGER" },
        .{ "CREATE SCHEMA r13s CREATE TABLE one (a serial PRIMARY KEY, b text) CREATE INDEX one_b ON one (b) CREATE TABLE two (c int REFERENCES one)", "C:CREATE SCHEMA" },
        .{ "DROP EVENT TRIGGER r13_end", "C:DROP EVENT TRIGGER" },
        .{ "SELECT string_agg(line, ';' ORDER BY n) FROM r13log", "T:string_agg/25;CREATE SCHEMA r13s;CREATE SEQUENCE r13s.one_a_seq;CREATE TABLE r13s.one;CREATE INDEX r13s.one_pkey;ALTER SEQUENCE r13s.one_a_seq;CREATE TABLE r13s.two;ALTER TABLE r13s.two;CREATE INDEX r13s.one_b C:SELECT 1" },
    });
}

/// Round 14 (plpgsql lane): standard_conforming_strings off inside
/// PL/pgSQL (plpgsql.sql strtest), a user concat(text, VARIADIC anyarray)
/// before the built-in, a polymorphic DEFAULT's type (polymorphism.sql).
fn section_r14() !void {
    try reset();
    try steps(0, &.{
        .{ "SET standard_conforming_strings = off", "C:SET" },
        .{ "CREATE FUNCTION r14_str() RETURNS text AS $$\nbegin\n  raise notice 'foo\\\\bar\\041baz';\n  return 'foo\\\\bar\\041baz';\nend\n$$ LANGUAGE plpgsql", "C:CREATE FUNCTION" },
        .{ "SELECT r14_str()", "T:r14_str/25;foo\\bar!baz C:SELECT 1" },
        .{ "SET standard_conforming_strings = on", "C:SET" },
        .{ "CREATE FUNCTION concat(text, VARIADIC anyarray) RETURNS text AS $$ select array_to_string($2, $1); $$ LANGUAGE sql IMMUTABLE STRICT", "C:CREATE FUNCTION" },
        .{ "SELECT concat('%', 1, 2, 3, 4, 5)", "T:concat/25;1%2%3%4%5 C:SELECT 1" },
        .{ "SELECT concat('|', 'a'::text, 'b', 'c')", "T:concat/25;a|b|c C:SELECT 1" },
        .{ "SELECT concat('|', VARIADIC array[1,2,33])", "T:concat/25;1|2|33 C:SELECT 1" },
        .{ "DROP FUNCTION concat(text, anyarray)", "C:DROP FUNCTION" },
        .{ "SELECT concat('|', 'a', 'b')", "T:concat/25;|ab C:SELECT 1" },
        .{ "CREATE FUNCTION r14_dfunc(anyelement = 'World'::text) RETURNS text AS $$ select 'Hello, ' || $1::text; $$ LANGUAGE sql", "C:CREATE FUNCTION" },
        .{ "SELECT r14_dfunc()", "T:r14_dfunc/25;Hello, World C:SELECT 1" },
        .{ "SELECT r14_dfunc(0)", "T:r14_dfunc/25;Hello, 0 C:SELECT 1" },
        .{ "SET check_function_bodies = off", "C:SET" },
        .{ "CREATE FUNCTION r14_empty(anyelement) RETURNS anyarray LANGUAGE sql AS ''", "C:CREATE FUNCTION" },
        .{ "SELECT r14_empty(0)", "E:42P13" },
        .{ "RESET check_function_bodies", "C:RESET" },
        .{ "CREATE FUNCTION r14_v5(a int) RETURNS SETOF void LANGUAGE sql AS $$ SELECT generate_series(1, a) $$ STABLE", "C:CREATE FUNCTION" },
        .{ "SELECT * FROM r14_v5(3)", "T:r14_v5/2278 C:SELECT 0" },
        // suppress_redundant_updates_trigger (triggers.sql min_updates;
        // a 34-byte name: here, where names hold 63 bytes).
        .{ "CREATE TABLE r14_min (f1 text, f2 int, f3 int)", "C:CREATE TABLE" },
        .{ "INSERT INTO r14_min VALUES ('a', 1, 2), ('b', '2', null)", "C:INSERT 0 2" },
        .{ "CREATE TRIGGER z_min_update BEFORE UPDATE ON r14_min FOR EACH ROW EXECUTE PROCEDURE suppress_redundant_updates_trigger()", "C:CREATE TRIGGER" },
        .{ "UPDATE r14_min SET f1 = f1", "C:UPDATE 0" },
        .{ "UPDATE r14_min SET f2 = f2 + 1", "C:UPDATE 2" },
        .{ "UPDATE r14_min SET f3 = 2 WHERE f3 is null", "C:UPDATE 1" },
        .{ "SELECT * FROM r14_min ORDER BY f1", "T:f1/25,f2/23,f3/23;a|2|2;b|3|2 C:SELECT 2" },
        .{ "SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE tgname = 'z_min_update'", "T:pg_get_triggerdef/25;CREATE TRIGGER z_min_update BEFORE UPDATE ON public.r14_min FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger() C:SELECT 1" },
        .{ "CREATE TRIGGER r14_after AFTER UPDATE ON r14_min FOR EACH ROW EXECUTE FUNCTION suppress_redundant_updates_trigger()", "C:CREATE TRIGGER" },
        .{ "UPDATE r14_min SET f2 = f2 + 1", "E:39P01" },
        .{ "DROP TABLE r14_min", "C:DROP TABLE" },
        .{ "CREATE TABLE r14ev1 (id int PRIMARY KEY)", "C:CREATE TABLE" },
        .{ "CREATE TABLE r14ev (a int, b text DEFAULT 'x', c int CHECK (c > 0) REFERENCES r14ev1 DEFAULT 42)", "C:CREATE TABLE" },
        .{ "CREATE INDEX r14ev_idx ON r14ev (b)", "C:CREATE INDEX" },
        .{ "CREATE TABLE r14evlog (n serial, line text)", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION r14_drop() RETURNS event_trigger LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  FOR r IN SELECT * FROM pg_event_trigger_dropped_objects() LOOP\n    IF r.original OR r.normal THEN\n      INSERT INTO r14evlog (line) VALUES (r.object_type || ':' || r.object_identity || ':' || r.original || ':' || r.normal);\n    END IF;\n  END LOOP;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE EVENT TRIGGER r14_drop ON sql_drop EXECUTE FUNCTION r14_drop()", "C:CREATE EVENT TRIGGER" },
        .{ "ALTER TABLE r14ev DROP COLUMN c", "C:ALTER TABLE" },
        .{ "ALTER TABLE r14ev ALTER COLUMN b DROP DEFAULT", "C:ALTER TABLE" },
        .{ "DROP INDEX r14ev_idx", "C:DROP INDEX" },
        .{ "ALTER TABLE r14ev ADD COLUMN d int", "C:ALTER TABLE" },
        .{ "DROP EVENT TRIGGER r14_drop", "C:DROP EVENT TRIGGER" },
        .{ "SELECT string_agg(line, ';' ORDER BY n) FROM r14evlog", "T:string_agg/25;table column:public.r14ev.c:true:false;table constraint:r14ev_c_check on public.r14ev:false:true;default value:for public.r14ev.b:true:false;index:public.r14ev_idx:true:false C:SELECT 1" },
    });
}

/// Round 15 (plpgsql lane): a DROP run inside an sql_drop event trigger
/// fires the event triggers again (event_trigger.sql's 2nd-level
/// recursive invocation), and DROP SCHEMA a, b lists the schemas in
/// reverse statement order, each before its members in creation order,
/// as PostgreSQL 18.7.
fn section_r15() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE SCHEMA r15a", "C:CREATE SCHEMA" },
        .{ "CREATE SCHEMA r15b", "C:CREATE SCHEMA" },
        .{ "CREATE SCHEMA r15aud", "C:CREATE SCHEMA" },
        .{ "CREATE TABLE r15a.t1 (a int)", "C:CREATE TABLE" },
        .{ "CREATE TABLE r15a.t2 (a int)", "C:CREATE TABLE" },
        .{ "CREATE TABLE r15b.t3 (a int)", "C:CREATE TABLE" },
        .{ "CREATE TABLE r15aud.r15b_t3 (v text)", "C:CREATE TABLE" },
        .{ "ALTER TABLE r15a.t1 ADD COLUMN b int", "C:ALTER TABLE" },
        .{ "CREATE TABLE r15log (n serial, line text)", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION r15_drop() RETURNS event_trigger LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  FOR r IN SELECT * FROM pg_event_trigger_dropped_objects() LOOP\n    IF r.object_type = 'table' THEN\n      EXECUTE format('DROP TABLE IF EXISTS r15aud.%I', r.schema_name || '_' || r.object_name);\n    END IF;\n    IF r.object_type IN ('schema', 'table') THEN\n      INSERT INTO r15log (line) VALUES (r.object_type || ':' || r.object_identity);\n    END IF;\n  END LOOP;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE EVENT TRIGGER r15_drop ON sql_drop WHEN TAG IN ('DROP SCHEMA', 'DROP TABLE') EXECUTE FUNCTION r15_drop()", "C:CREATE EVENT TRIGGER" },
        .{ "DROP SCHEMA r15a, r15b CASCADE", "C:DROP SCHEMA" },
        .{ "DROP EVENT TRIGGER r15_drop", "C:DROP EVENT TRIGGER" },
        .{ "SELECT string_agg(line, ';' ORDER BY n) FROM r15log", "T:string_agg/25;schema:r15b;table:r15aud.r15b_t3;table:r15b.t3;schema:r15a;table:r15a.t1;table:r15a.t2 C:SELECT 1" },
        .{ "SELECT count(*) FROM pg_tables WHERE schemaname = 'r15aud'", "T:count/20;0 C:SELECT 1" },
    });
}

/// Round 16 (plpgsql lane), as PostgreSQL 18.7: ALTER TABLE DROP COLUMN
/// drops the column's owned sequence (its default reported through it),
/// an identity column's SET DATA TYPE reports ALTER SEQUENCE, CREATE
/// OPERATOR CLASS without FAMILY reports the family first
/// (event_trigger.sql); a BEFORE ROW trigger's row routed to a partition
/// meets the partition's NOT NULL (triggers.sql trignulldiff); MERGE into
/// a partition of another column order (triggers.sql merge_conv_table);
/// a BEGIN ATOMIC INSERT and a RETURN subscript deparsed
/// (create_function_sql.sql functest_s_16, functest_s_2).
fn section_r16() !void {
    try reset();
    try steps(0, &.{
        .{ "CREATE TABLE r16one (a int, c serial)", "C:CREATE TABLE" },
        .{ "CREATE TABLE r16id (d int GENERATED BY DEFAULT AS IDENTITY)", "C:CREATE TABLE" },
        .{ "CREATE TABLE r16log (n serial, line text)", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION r16_end() RETURNS event_trigger LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  FOR r IN SELECT * FROM pg_event_trigger_ddl_commands() LOOP\n    INSERT INTO r16log (line) VALUES ('END:' || r.command_tag || ':' || r.object_identity);\n  END LOOP;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE FUNCTION r16_drop() RETURNS event_trigger LANGUAGE plpgsql AS $$\nDECLARE r record;\nBEGIN\n  FOR r IN SELECT * FROM pg_event_trigger_dropped_objects() LOOP\n    IF r.original OR r.normal THEN\n      INSERT INTO r16log (line) VALUES ('DROP:' || r.object_type || ':' || r.object_identity || ':' || r.original || ':' || r.normal);\n    END IF;\n  END LOOP;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE EVENT TRIGGER r16_end ON ddl_command_end EXECUTE FUNCTION r16_end()", "C:CREATE EVENT TRIGGER" },
        .{ "CREATE EVENT TRIGGER r16_drop ON sql_drop EXECUTE FUNCTION r16_drop()", "C:CREATE EVENT TRIGGER" },
        .{ "ALTER TABLE r16one DROP COLUMN c", "C:ALTER TABLE" },
        .{ "ALTER TABLE r16id ALTER COLUMN d SET DATA TYPE bigint", "C:ALTER TABLE" },
        .{ "CREATE OPERATOR CLASS r16opc FOR TYPE int USING btree AS STORAGE int", "C:CREATE OPERATOR CLASS" },
        .{ "DROP EVENT TRIGGER r16_end", "C:DROP EVENT TRIGGER" },
        .{ "DROP EVENT TRIGGER r16_drop", "C:DROP EVENT TRIGGER" },
        .{ "SELECT string_agg(line, ';' ORDER BY n) FROM r16log", "T:string_agg/25;DROP:table column:public.r16one.c:true:false;DROP:default value:for public.r16one.c:false:true;END:ALTER TABLE:public.r16one;END:ALTER SEQUENCE:public.r16id_d_seq;END:ALTER TABLE:public.r16id;END:CREATE OPERATOR FAMILY:public.r16opc USING btree;END:CREATE OPERATOR CLASS:public.r16opc USING btree C:SELECT 1" },
        .{ "SELECT count(*) FROM pg_class WHERE relname = 'r16one_c_seq'", "T:count/20;0 C:SELECT 1" },
        .{ "CREATE TABLE r16np (key int, childnotnull int, parentnotnull int NOT NULL) PARTITION BY LIST (key)", "C:CREATE TABLE" },
        .{ "CREATE TABLE r16np1 PARTITION OF r16np FOR VALUES IN (1, 2)", "C:CREATE TABLE" },
        .{ "ALTER TABLE r16np1 ALTER COLUMN childnotnull SET NOT NULL", "C:ALTER TABLE" },
        .{ "CREATE FUNCTION r16_ret() RETURNS trigger LANGUAGE plpgsql AS $$\nBEGIN\n  RETURN ROW(NEW.key, NEW.childnotnull, NEW.parentnotnull)::r16np;\nEND $$", "C:CREATE FUNCTION" },
        .{ "CREATE TRIGGER r16_ret BEFORE INSERT ON r16np FOR EACH ROW EXECUTE FUNCTION r16_ret()", "C:CREATE TRIGGER" },
        .{ "INSERT INTO r16np VALUES (1, 11, 111)", "C:INSERT 0 1" },
        .{ "INSERT INTO r16np VALUES (2, NULL, 111)", "E:23502" },
        .{ "INSERT INTO r16np VALUES (2, 33, NULL)", "E:23502" },
        .{ "SELECT count(*) FROM r16np", "T:count/20;1 C:SELECT 1" },
        .{ "CREATE TABLE r16mp (a int, b text) PARTITION BY LIST (a)", "C:CREATE TABLE" },
        .{ "CREATE TABLE r16mp1 (b text, a int)", "C:CREATE TABLE" },
        .{ "ALTER TABLE r16mp ATTACH PARTITION r16mp1 FOR VALUES IN (1)", "C:ALTER TABLE" },
        .{ "CREATE TABLE r16src (a int, b text)", "C:CREATE TABLE" },
        .{ "INSERT INTO r16src VALUES (1, 'x')", "C:INSERT 0 1" },
        .{ "MERGE INTO r16mp t USING r16src s ON t.a = s.a WHEN NOT MATCHED THEN INSERT VALUES (s.a, s.b)", "C:MERGE 1" },
        .{ "SELECT a, b FROM r16mp", "T:a/23,b/25;1|x C:SELECT 1" },
        .{ "CREATE TABLE r16f (i int)", "C:CREATE TABLE" },
        .{ "CREATE FUNCTION r16_ins(a int, b int) RETURNS void LANGUAGE sql BEGIN ATOMIC INSERT INTO r16f SELECT a + b; END", "C:CREATE FUNCTION" },
        .{ "SELECT pg_get_function_sqlbody('r16_ins'::regproc)", "T:pg_get_function_sqlbody/25;BEGIN ATOMIC\n INSERT INTO r16f (i)  SELECT (r16_ins.a + r16_ins.b);\nEND C:SELECT 1" },
        .{ "CREATE FUNCTION r16_sub(a text[]) RETURNS int LANGUAGE sql RETURN a[1]::int", "C:CREATE FUNCTION" },
        .{ "SELECT pg_get_function_sqlbody('r16_sub'::regproc)", "T:pg_get_function_sqlbody/25;RETURN ((a)[1])::integer C:SELECT 1" },
        .{ "SELECT r16_sub(ARRAY['7'])", "T:r16_sub/23;7 C:SELECT 1" },
    });
}

pub fn main() !void {
    try section_cursors();
    try section_refcursor();
    try section_loops();
    try section_procloops();
    try section_foreach();
    try section_raise();
    try section_declarations();
    try section_internal();
    try section_returning_deferred();
    try section_schema_create();
    try section_alter_view();
    try section_rules();
    try section_var_star();
    try section_view_temp_schema();
    try section_portal_setup();
    try section_r11_records();
    try section_r13();
    try section_r14();
    try section_r15();
    try section_r16();
    try check(replayed != 0);
    std.debug.print("plpgsql contract: {d} assertions, {d} records replayed\n", .{ assertions, replayed });
}
