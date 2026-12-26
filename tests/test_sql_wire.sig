//! PostgreSQL drivers and poolers over the wire (B12 wave 7, wire lane).
//!
//! Byte-level wire checks over store connections: what mainstream drivers
//! (libpq, pgJDBC, Npgsql, asyncpg, psycopg, node-postgres, pgx) and
//! PgBouncer send at startup, during setup and on reset, and how the
//! server answers. Every exchange reduces to a line of frames:
//! `R:code`, `S:name=value`, `K`, `Z:status`, `T:name/oid,...`, `;cells`,
//! `C:tag`, `E:severity:sqlstate:message`, `N:sqlstate:message`,
//! `v:minor:options`, `t:oids`, and the bare tags `1 2 3 n s I`.
//! Expectations follow native PostgreSQL 18.7 (database w7_wire).
const std = @import("std");
const sql = @import("sql");
const pg = @import("postgres");
const DB = sql.Database(.{ .tables = 16, .columns = 16, .rows_per_table = 64, .name_bytes = 63, .text_bytes = 512,
    .expr_nodes = 2048, .work_rows = 8192, .result_rows = 1024, .relations = 16, .subqueries = 32, .ctes = 8,
    .schemas = 8, .transactions = 8, .predicates = 32, .routines = 16, .catalog_objects = 64, .cursors = 8, .sequences = 8 });
const Store = @import("db_store").Store(DB);
const Session = pg.Session(Store.Connection);

var assertions: usize = 0;
var store: Store = .{};
var conn: Store.Connection = undefined;
var wire: Session = undefined;
var output: [Session.responseCapacity()]u8 = undefined;
var packet: [70000]u8 = undefined;
var reduced: [16384]u8 = undefined;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("wire contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.WireContractFailed;
    }
}

var failures: usize = 0;

/// A mismatch is reported and counted; main fails at the end, so one run
/// shows every difference.
fn expect(got: []const u8, wanted: []const u8) !void {
    assertions += 1;
    if (std.mem.eql(u8, got, wanted)) return;
    failures += 1;
    std.debug.print("wire mismatch at assertion {d}: got\n  {s}\nwanted\n  {s}\n", .{ assertions, got, wanted });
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

/// A frontend message being built in `packet` (several may follow).
const Builder = struct {
    at: usize = 0,
    start: usize = 0,

    fn begin(self: *Builder, tag: u8) void {
        packet[self.at] = tag;
        self.start = self.at + 1;
        self.at += 5;
    }
    fn bytes(self: *Builder, value: []const u8) void {
        @memcpy(packet[self.at..][0..value.len], value);
        self.at += value.len;
    }
    fn string(self: *Builder, value: []const u8) void {
        self.bytes(value);
        packet[self.at] = 0;
        self.at += 1;
    }
    fn int16(self: *Builder, value: u16) void {
        packet[self.at] = @truncate(value >> 8);
        packet[self.at + 1] = @truncate(value);
        self.at += 2;
    }
    fn int32(self: *Builder, value: u32) void {
        put32(packet[self.at..][0..4], value);
        self.at += 4;
    }
    fn end(self: *Builder) void {
        put32(packet[self.start..][0..4], @intCast(self.at - self.start));
    }
    fn query(self: *Builder, source: []const u8) void {
        self.begin('Q');
        self.string(source);
        self.end();
    }
    /// Parse with the given parameter type OIDs (0: unspecified).
    fn parse(self: *Builder, name: []const u8, source: []const u8, oids: []const u32) void {
        self.begin('P');
        self.string(name);
        self.string(source);
        self.int16(@intCast(oids.len));
        for (oids) |oid| self.int32(oid);
        self.end();
    }
    /// Bind with text parameters (null: NULL) and text results.
    fn bind(self: *Builder, portal: []const u8, statement: []const u8, values: []const ?[]const u8) void {
        self.begin('B');
        self.string(portal);
        self.string(statement);
        self.int16(0);
        self.int16(@intCast(values.len));
        for (values) |value| {
            if (value) |text| {
                self.int32(@intCast(text.len));
                self.bytes(text);
            } else self.int32(0xffffffff);
        }
        self.int16(0);
        self.end();
    }
    fn describe(self: *Builder, kind: u8, name: []const u8) void {
        self.begin('D');
        self.bytes(&.{kind});
        self.string(name);
        self.end();
    }
    fn execute(self: *Builder, portal: []const u8, rows: u32) void {
        self.begin('E');
        self.string(portal);
        self.int32(rows);
        self.end();
    }
    fn close(self: *Builder, kind: u8, name: []const u8) void {
        self.begin('C');
        self.bytes(&.{kind});
        self.string(name);
        self.end();
    }
    fn sync(self: *Builder) void {
        self.begin('S');
        self.end();
    }
};

/// Reduces backend frames to one comparable line.
fn reduce(bytes: []const u8) ![]const u8 {
    var used: usize = 0;
    const put = struct {
        fn call(at: *usize, value: []const u8) void {
            const n = @min(value.len, reduced.len - at.*);
            @memcpy(reduced[at.*..][0..n], value[0..n]);
            at.* += n;
        }
    }.call;
    var at: usize = 0;
    var digits: [16]u8 = undefined;
    while (at + 5 <= bytes.len) {
        const kind = bytes[at];
        const n = be32(bytes[at + 1 ..][0..4]);
        if (n < 4 or at + 1 + n > bytes.len) return error.MalformedFrame;
        const body = bytes[at + 5 .. at + 1 + n];
        at += 1 + n;
        if (used != 0) put(&used, " ");
        switch (kind) {
            'R' => {
                put(&used, "R:");
                put(&used, try std.fmt.bufPrint(&digits, "{d}", .{be32(body[0..4])}));
            },
            'S' => {
                const name_end = std.mem.indexOfScalar(u8, body, 0) orelse return error.MalformedFrame;
                put(&used, "S:");
                put(&used, body[0..name_end]);
                put(&used, "=");
                put(&used, body[name_end + 1 .. body.len - 1]);
            },
            'K' => put(&used, "K"),
            'Z' => {
                put(&used, "Z:");
                put(&used, body[0..1]);
            },
            'T' => {
                put(&used, "T:");
                var offset: usize = 2;
                for (0..be16(body[0..2])) |column| {
                    const end = std.mem.indexOfScalarPos(u8, body, offset, 0) orelse return error.MalformedFrame;
                    if (column != 0) put(&used, ",");
                    put(&used, body[offset..end]);
                    put(&used, "/");
                    put(&used, try std.fmt.bufPrint(&digits, "{d}", .{be32(body[end + 7 ..][0..4])}));
                    offset = end + 19;
                }
            },
            'D' => {
                put(&used, ";");
                var offset: usize = 2;
                for (0..be16(body[0..2])) |cell| {
                    if (cell != 0) put(&used, "|");
                    const size: i32 = @bitCast(be32(body[offset..][0..4]));
                    offset += 4;
                    if (size < 0) put(&used, "\\N") else {
                        put(&used, body[offset..][0..@intCast(size)]);
                        offset += @intCast(size);
                    }
                }
            },
            'C' => {
                put(&used, "C:");
                put(&used, body[0 .. body.len - 1]);
            },
            'E', 'N' => {
                put(&used, if (kind == 'E') "E:" else "N:");
                var severity: []const u8 = "";
                var code: []const u8 = "";
                var message: []const u8 = "";
                var offset: usize = 0;
                while (offset < body.len and body[offset] != 0) {
                    const end = std.mem.indexOfScalarPos(u8, body, offset + 1, 0) orelse return error.MalformedFrame;
                    const value = body[offset + 1 .. end];
                    switch (body[offset]) {
                        'S' => severity = value,
                        'C' => code = value,
                        'M' => message = value,
                        else => {},
                    }
                    offset = end + 1;
                }
                if (kind == 'E') {
                    put(&used, severity);
                    put(&used, ":");
                }
                put(&used, code);
                put(&used, ":");
                put(&used, message);
            },
            'v' => {
                put(&used, "v:");
                put(&used, try std.fmt.bufPrint(&digits, "{d}", .{be32(body[0..4])}));
                put(&used, ":");
                var offset: usize = 8;
                for (0..be32(body[4..8])) |index| {
                    const end = std.mem.indexOfScalarPos(u8, body, offset, 0) orelse return error.MalformedFrame;
                    if (index != 0) put(&used, ",");
                    put(&used, body[offset..end]);
                    offset = end + 1;
                }
            },
            't' => {
                put(&used, "t:");
                for (0..be16(body[0..2])) |index| {
                    if (index != 0) put(&used, ",");
                    put(&used, try std.fmt.bufPrint(&digits, "{d}", .{be32(body[2 + 4 * index ..][0..4])}));
                }
            },
            else => put(&used, &.{kind}),
        }
    }
    return reduced[0..used];
}

var line_bytes: [16384]u8 = undefined;

/// Sends `packet[0..length]` and reduces the replies (all input consumed).
fn send(length: usize) ![]const u8 {
    var consumed: usize = 0;
    var used: usize = 0;
    while (consumed < length) {
        const reply = try wire.handle(&conn, packet[consumed..length], &output);
        if (reply.consumed == 0 and reply.written == 0) return error.Stalled;
        consumed += reply.consumed;
        const part = try reduce(output[0..reply.written]);
        if (part.len != 0) {
            if (used != 0) {
                line_bytes[used] = ' ';
                used += 1;
            }
            @memcpy(line_bytes[used..][0..part.len], part);
            used += part.len;
        }
        if (reply.close) break;
    }
    return line_bytes[0..used];
}

fn query(source: []const u8) ![]const u8 {
    var b: Builder = .{};
    b.query(source);
    return send(b.at);
}

var small_storage: [64 * 1024]u8 align(8) = undefined;

/// A StartupMessage with `pairs` (protocol 3.`minor`).
fn startupWith(minor: u16, pairs: []const []const u8) ![]const u8 {
    conn = .{ .store = &store, .id = 1 };
    wire = .{};
    return startupKeep(minor, pairs);
}

/// A StartupMessage on the session as configured.
fn startupKeep(minor: u16, pairs: []const []const u8) ![]const u8 {
    var at: usize = 4;
    put32(packet[at..], 0x30000 | @as(u32, minor));
    at += 4;
    for (pairs) |item| {
        @memcpy(packet[at..][0..item.len], item);
        at += item.len;
        packet[at] = 0;
        at += 1;
    }
    packet[at] = 0;
    at += 1;
    put32(packet[0..4], @intCast(at));
    const reply = try wire.handle(&conn, packet[0..at], &output);
    try check(reply.consumed == at);
    return reduce(output[0..reply.written]);
}

fn startup(pairs: []const []const u8) ![]const u8 {
    return startupWith(0, pairs);
}

fn close() void {
    conn.disconnect();
}

const default_status = "S:application_name= S:client_encoding=UTF8 S:DateStyle=ISO, MDY S:integer_datetimes=on S:IntervalStyle=postgres S:server_encoding=UTF8 S:server_version=18.7 S:standard_conforming_strings=on S:TimeZone=UTC K Z:I";

/// U-01 / RB-07 / U-04 / U-42: startup-packet settings apply as
/// PostgreSQL applies them; unknown ones are FATAL 42704.
fn startupSettings() !void {
    try expect(try startup(&.{ "user", "app", "database", "w7_wire" }), "R:0 " ++ default_status);
    try expect(try query("SHOW server_version_num"), "T:server_version_num/25 ;180007 C:SHOW Z:I");
    close();
    // pgJDBC: TimeZone, DateStyle, extra_float_digits and currentSchema
    // (sent as search_path); libpq: PGTZ / PGDATESTYLE; node-postgres:
    // statement_timeout and lock_timeout.
    try expect(try startup(&.{ "user", "app", "database", "w7_wire", "client_encoding", "UTF8", "DateStyle", "ISO, DMY", "TimeZone", "EST5EDT",
        "extra_float_digits", "0", "search_path", "tenant_x,public", "statement_timeout", "5s", "lock_timeout", "250", "application_name", "jdbc",
        "idle_in_transaction_session_timeout", "1min", "standard_conforming_strings", "on" }),
        "R:0 S:application_name=jdbc S:client_encoding=UTF8 S:DateStyle=ISO, DMY S:integer_datetimes=on S:IntervalStyle=postgres S:server_encoding=UTF8 S:server_version=18.7 S:standard_conforming_strings=on S:TimeZone=EST5EDT K Z:I");
    try expect(try query("SHOW search_path"), "T:search_path/25 ;tenant_x, public C:SHOW Z:I");
    try expect(try query("SHOW statement_timeout"), "T:statement_timeout/25 ;5s C:SHOW Z:I");
    try expect(try query("SHOW lock_timeout"), "T:lock_timeout/25 ;250ms C:SHOW Z:I");
    try expect(try query("SHOW idle_in_transaction_session_timeout"), "T:idle_in_transaction_session_timeout/25 ;1min C:SHOW Z:I");
    try expect(try query("SHOW extra_float_digits"), "T:extra_float_digits/25 ;0 C:SHOW Z:I");
    try expect(try query("SELECT '2026-11-28'::date::text, 1::float8 / 3, (1::float8 / 3)::text"), "T:text/25,?column?/701,text/25 ;2026-11-28|0.333333333333333|0.333333333333333 C:SELECT 1 Z:I");
    // currentSchema: an unqualified name resolves in tenant_x.
    try expect(try query("CREATE SCHEMA tenant_x"), "C:CREATE SCHEMA Z:I");
    try expect(try query("CREATE TABLE accounts (id int)"), "C:CREATE TABLE Z:I");
    try expect(try query("SELECT schemaname FROM pg_tables WHERE tablename = 'accounts'"), "T:schemaname/19 ;tenant_x C:SELECT 1 Z:I");
    // RESET returns to the startup value (PGC_S_CLIENT is the reset value).
    try expect(try query("SET search_path = public"), "C:SET Z:I");
    try expect(try query("RESET search_path"), "C:RESET Z:I");
    try expect(try query("SHOW search_path"), "T:search_path/25 ;tenant_x, public C:SHOW Z:I");
    close();

    // options: -c and -- items, backslash escapes, '-' in names.
    try expect(try startup(&.{ "user", "app", "options", "-c search_path=tenant_x --intervalstyle=iso_8601 -cextra-float-digits=2 -c application_name=two\\ words" }),
        "R:0 S:application_name=two words S:client_encoding=UTF8 S:DateStyle=ISO, MDY S:integer_datetimes=on S:IntervalStyle=iso_8601 S:server_encoding=UTF8 S:server_version=18.7 S:standard_conforming_strings=on S:TimeZone=UTC K Z:I");
    try expect(try query("SELECT current_schema(), current_setting('extra_float_digits')"), "T:current_schema/19,current_setting/25 ;tenant_x|2 C:SELECT 1 Z:I");
    close();

    // Unknown parameters are FATAL; placeholders are accepted.
    try expect(try startup(&.{ "user", "app", "no_such_setting", "1" }), "R:0 E:FATAL:42704:unrecognized configuration parameter \"no_such_setting\"");
    try expect(try startup(&.{ "user", "app", "options", "-c no_such_setting=1" }), "R:0 E:FATAL:42704:unrecognized configuration parameter \"no_such_setting\"");
    try expect(try startup(&.{ "user", "app", "server_version", "9" }), "R:0 E:FATAL:55P02:parameter \"server_version\" cannot be changed");
    try expect(try startup(&.{ "user", "app", "TimeZone", "Nowhere/Zone" }), "R:0 E:FATAL:22023:invalid value for parameter \"TimeZone\": \"Nowhere/Zone\"");
    try expect(try startup(&.{ "user", "app", "replication", "database" }), "R:0 E:FATAL:0A000:replication connections are not supported");
    try expect(try startup(&.{ "user", "app", "replication", "false", "app.tenant", "42" }), "R:0 " ++ default_status);
    try expect(try query("SELECT current_setting('app.tenant')"), "T:current_setting/25 ;42 C:SELECT 1 Z:I");
    close();

    // U-04: every spelling of UTF8, and SQL_ASCII (asyncpg sends 'utf-8'
    // in quotes; Rails `encoding: unicode`).
    for ([_][]const u8{ "'utf-8'", "utf-8", "unicode", "UTF_8", "utf8" }) |spelling| {
        try expect(try startup(&.{ "user", "app", "client_encoding", spelling }), "R:0 " ++ default_status);
        close();
    }
    try expect(try startup(&.{ "user", "app", "client_encoding", "SQL_ASCII" }),
        "R:0 S:application_name= S:client_encoding=SQL_ASCII S:DateStyle=ISO, MDY S:integer_datetimes=on S:IntervalStyle=postgres S:server_encoding=UTF8 S:server_version=18.7 S:standard_conforming_strings=on S:TimeZone=UTC K Z:I");
    try expect(try query("SET client_encoding = 'utf-8'"), "C:SET S:client_encoding=UTF8 Z:I");
    try expect(try query("SET client_encoding = unicode"), "C:SET Z:I");
    try expect(try query("SET client_encoding = win1252"), "E:ERROR:0A000:invalid value for parameter \"client_encoding\": \"win1252\" Z:I");
    try expect(try query("SET client_encoding = latin1"), "C:SET S:client_encoding=LATIN1 Z:I");
    try expect(try query("SET client_encoding = nosuch"), "E:ERROR:22023:invalid value for parameter \"client_encoding\": \"nosuch\" Z:I");
    close();
    try expect(try startup(&.{ "user", "app", "client_encoding", "LATIN1" }), "R:0 S:application_name= S:client_encoding=LATIN1 S:DateStyle=ISO, MDY S:integer_datetimes=on S:IntervalStyle=postgres S:server_encoding=UTF8 S:server_version=18.7 S:standard_conforming_strings=on S:TimeZone=UTC K Z:I");
    try expect(try query("SELECT 'caf\xe9'"), "T:?column?/25 ;caf\xe9 C:SELECT 1 Z:I");
    close();
    try expect(try startup(&.{ "user", "app", "client_encoding", "WIN1252" }), "E:FATAL:0A000:conversion between the requested client_encoding and UTF8 is not supported");

    // Protocol 3.2 and `_pq_.` options: NegotiateProtocolVersion 3.0.
    try expect(try startupWith(2, &.{ "user", "app", "_pq_.test_option", "x" }), "v:196608:_pq_.test_option R:0 " ++ default_status);
    close();
}

/// U-05: IntervalStyle (Rails sets iso_8601 on every connection).
fn intervalStyles() !void {
    _ = try startup(&.{ "user", "app" });
    const values = "SELECT interval '1 year 2 mons 3 days 04:05:06.7', interval '-1 year -2 mons +3 days -04:05:06', interval '0', interval '-0.5 sec', interval '1 mon -1 day'";
    try expect(try query("SET intervalstyle = iso_8601"), "C:SET S:IntervalStyle=iso_8601 Z:I");
    try expect(try query("SHOW IntervalStyle"), "T:IntervalStyle/25 ;iso_8601 C:SHOW Z:I");
    try expect(try query(values), "T:interval/1186,interval/1186,interval/1186,interval/1186,interval/1186 ;P1Y2M3DT4H5M6.7S|P-1Y-2M3DT-4H-5M-6S|PT0S|PT-0.5S|P1M-1D C:SELECT 1 Z:I");
    try expect(try query("SET intervalstyle = sql_standard"), "C:SET S:IntervalStyle=sql_standard Z:I");
    try expect(try query(values), "T:interval/1186,interval/1186,interval/1186,interval/1186,interval/1186 ;+1-2 +3 +4:05:06.7|-1-2 +3 -4:05:06|0|-0:00:00.5|+0-1 -1 +0:00:00 C:SELECT 1 Z:I");
    try expect(try query("SELECT interval '1 year 2 mons', interval '-3 days -04:00:00', interval '1 day'"), "T:interval/1186,interval/1186,interval/1186 ;1-2|-3 4:00:00|1 0:00:00 C:SELECT 1 Z:I");
    try expect(try query("SET intervalstyle = postgres_verbose"), "C:SET S:IntervalStyle=postgres_verbose Z:I");
    try expect(try query(values), "T:interval/1186,interval/1186,interval/1186,interval/1186,interval/1186 ;@ 1 year 2 mons 3 days 4 hours 5 mins 6.7 secs|@ 1 year 2 mons -3 days 4 hours 5 mins 6 secs ago|@ 0|@ 0.5 secs ago|@ 1 mon -1 days C:SELECT 1 Z:I");
    try expect(try query("SELECT interval '00:00:01', interval '-00:00:01', interval '3 days'"), "T:interval/1186,interval/1186,interval/1186 ;@ 1 sec|@ 1 sec ago|@ 3 days C:SELECT 1 Z:I");
    try expect(try query("SET intervalstyle = bogus"), "E:ERROR:22023:invalid value for parameter \"IntervalStyle\": \"bogus\" Z:I");
    try expect(try query("RESET intervalstyle"), "C:RESET S:IntervalStyle=postgres Z:I");
    try expect(try query("SET server_version = '1'"), "E:ERROR:55P02:parameter \"server_version\" cannot be changed Z:I");
    close();
}

/// U-12: DISCARD (Npgsql pooled reuse, PgBouncer's server_reset_query).
fn discard() !void {
    _ = try startup(&.{ "user", "app" });
    try expect(try query("BEGIN"), "C:BEGIN Z:T");
    try expect(try query("DISCARD ALL"), "E:ERROR:25001:DISCARD ALL cannot run inside a transaction block Z:E");
    try expect(try query("ROLLBACK"), "C:ROLLBACK Z:I");
    try expect(try query("CREATE SEQUENCE discard_seq"), "C:CREATE SEQUENCE Z:I");
    try expect(try query("SELECT nextval('discard_seq')"), "T:nextval/20 ;1 C:SELECT 1 Z:I");
    try expect(try query("CREATE TEMP TABLE scratch (id int)"), "C:CREATE TABLE Z:I");
    try expect(try query("PREPARE q AS SELECT 1"), "C:PREPARE Z:I");
    try expect(try query("SET extra_float_digits = 0"), "C:SET Z:I");
    try expect(try query("SET application_name = 'pooled'"), "C:SET S:application_name=pooled Z:I");
    var b: Builder = .{};
    b.parse("named", "SELECT 2", &.{});
    b.sync();
    try expect(try send(b.at), "1 Z:I");
    try expect(try query("BEGIN; DISCARD TEMP; DISCARD PLANS; DISCARD SEQUENCES; COMMIT"), "C:BEGIN C:DISCARD TEMP C:DISCARD PLANS C:DISCARD SEQUENCES C:COMMIT Z:I");
    try expect(try query("SELECT count(*) FROM pg_class WHERE relname = 'scratch'"), "T:count/20 ;0 C:SELECT 1 Z:I");
    try expect(try query("SELECT currval('discard_seq')"), "E:ERROR:55000:currval of sequence \"discard_seq\" is not yet defined in this session Z:I");
    try expect(try query("DISCARD ALL"), "C:DISCARD ALL S:application_name= Z:I");
    try expect(try query("EXECUTE q"), "E:ERROR:26000:prepared statement \"q\" does not exist Z:I");
    try expect(try query("SHOW extra_float_digits"), "T:extra_float_digits/25 ;1 C:SHOW Z:I");
    b = .{};
    b.bind("", "named", &.{});
    b.sync();
    try expect(try send(b.at), "E:ERROR:26000:prepared statement \"named\" does not exist Z:I");
    // Extended-protocol DISCARD ALL (Npgsql) at the start of a group.
    b = .{};
    b.parse("", "DISCARD ALL", &.{});
    b.bind("", "", &.{});
    b.execute("", 0);
    b.sync();
    try expect(try send(b.at), "1 2 C:DISCARD ALL Z:I");
    // Close of a statement or portal that does not exist is not an error.
    b = .{};
    b.close('S', "never_prepared");
    b.close('P', "never_bound");
    b.sync();
    try expect(try send(b.at), "3 3 Z:I");
    close();
}

/// Parse, then Describe the statement: ParameterDescription and the rows.
fn describeStatement(source: []const u8, oids: []const u32) ![]const u8 {
    var b: Builder = .{};
    b.parse("", source, oids);
    b.describe('S', "");
    b.sync();
    return send(b.at);
}

/// Parse, Bind (text values) and Execute the unnamed statement.
fn run(source: []const u8, oids: []const u32, values: []const ?[]const u8) ![]const u8 {
    var b: Builder = .{};
    b.parse("", source, oids);
    b.bind("", "", values);
    b.execute("", 0);
    b.sync();
    return send(b.at);
}

/// U-02: untyped parameters take their types from parse analysis
/// (node-postgres sends OID 0 for every one; asyncpg, pgx and sqlx read
/// ParameterDescription).
fn parameterTypes() !void {
    _ = try startup(&.{ "user", "app" });
    try expect(try query("CREATE TABLE items (id int PRIMARY KEY, label text, price numeric, born date)"), "C:CREATE TABLE Z:I");
    try expect(try query("INSERT INTO items VALUES (1, 'one', 1.5, '2026-01-02'), (2, 'two', 2.5, '2026-02-03')"), "C:INSERT 0 2 Z:I");
    try expect(try describeStatement("SELECT id FROM items WHERE label = $1 AND id > $2 LIMIT $3", &.{ 0, 0, 0 }), "1 t:25,23,20 T:id/23 Z:I");
    try expect(try describeStatement("WITH x AS (SELECT $1::int AS v) SELECT v FROM x", &.{0}), "1 t:23 T:v/23 Z:I");
    try expect(try describeStatement("SELECT * FROM (SELECT $1::int AS a) s WHERE a = $2", &.{ 0, 0 }), "1 t:23,23 T:a/23 Z:I");
    try expect(try describeStatement("VALUES ($1)", &.{0}), "1 t:25 T:column1/25 Z:I");
    try expect(try describeStatement("SELECT $1", &.{0}), "1 t:25 T:?column?/25 Z:I");
    try expect(try describeStatement("SELECT $1 = id FROM items", &.{0}), "1 t:23 T:?column?/16 Z:I");
    try expect(try describeStatement("SELECT id FROM items WHERE id IN ($1, $2)", &.{ 0, 0 }), "1 t:23,23 T:id/23 Z:I");
    try expect(try describeStatement("INSERT INTO items (id, label) SELECT $1, $2", &.{ 0, 0 }), "1 t:23,25 n Z:I");
    try expect(try describeStatement("INSERT INTO items AS t (id, born) VALUES ($1, $2) RETURNING t.price", &.{ 0, 0 }), "1 t:23,1082 T:price/1700 Z:I");
    try expect(try describeStatement("UPDATE items SET label = $1 WHERE id = $2", &.{ 0, 0 }), "1 t:25,23 n Z:I");
    try expect(try describeStatement("SELECT generate_series(1, $1)", &.{0}), "1 t:23 T:generate_series/23 Z:I");
    try expect(try describeStatement("SELECT * FROM generate_series(1, $1) AS g", &.{0}), "1 t:23 T:g/23 Z:I");
    // Fewer declared types than parameters: the rest are inferred.
    try expect(try describeStatement("SELECT $1::int8 + $2", &.{20}), "1 t:20,20 T:?column?/20 Z:I");
    try expect(try run("SELECT id FROM items WHERE label = $1 LIMIT $2", &.{ 0, 0 }, &.{ "two", "5" }), "1 2 ;2 C:SELECT 1 Z:I");
    try expect(try run("WITH x AS (SELECT $1::int AS v) SELECT v + 1 FROM x", &.{0}, &.{"41"}), "1 2 ;42 C:SELECT 1 Z:I");
    try expect(try run("INSERT INTO items (id, label) SELECT $1, $2", &.{ 0, 0 }, &.{ "3", "three" }), "1 2 C:INSERT 0 1 Z:I");
    try expect(try run("MERGE INTO items USING (VALUES ($1::int)) v(id) ON items.id = v.id WHEN MATCHED THEN UPDATE SET label = $2", &.{ 0, 0 }, &.{ "3", "drei" }), "1 2 C:MERGE 1 Z:I");
    try expect(try query("SELECT label FROM items WHERE id = 3"), "T:label/25 ;drei C:SELECT 1 Z:I");
    try expect(try run("SELECT count(*) FROM items WHERE born < $1", &.{0}, &.{"2026-02-01"}), "1 2 ;1 C:SELECT 1 Z:I");
    // A parse error is reported at Parse, as PostgreSQL's parse analysis.
    try expect(try describeStatement("SELECT * FROM no_such_table WHERE id = $1", &.{0}), "E:ERROR:42P01:relation \"no_such_table\" does not exist Z:I");
    close();
}

/// U-03 / LIM-02 / LIM-06: driver statement caches and wide binds.
fn statementCaches() !void {
    _ = try startup(&.{ "user", "app" });
    // pgx / pgJDBC / asyncpg keep hundreds of named statements.
    var names: [257][8]u8 = undefined;
    for (0..257) |index| {
        const name = try std.fmt.bufPrint(&names[index], "s{d}", .{index});
        var text: [64]u8 = undefined;
        const source = try std.fmt.bufPrint(&text, "SELECT {d} + $1::int", .{index});
        var b: Builder = .{};
        b.parse(name, source, &.{0});
        b.sync();
        try expect(try send(b.at), if (index < 256) "1 Z:I" else "E:ERROR:54000:too many prepared statements (at most 256); deallocate one first Z:I");
    }
    // The unnamed statement still works with every named one live.
    try expect(try run("SELECT 7", &.{}, &.{}), "1 2 ;7 C:SELECT 1 Z:I");
    for ([_]usize{ 0, 150, 255 }) |index| {
        var b: Builder = .{};
        var value: [8]u8 = undefined;
        b.bind("", std.fmt.bufPrint(&names[index], "s{d}", .{index}) catch unreachable, &.{try std.fmt.bufPrint(&value, "{d}", .{index})});
        b.execute("", 0);
        b.sync();
        var wanted: [48]u8 = undefined;
        try expect(try send(b.at), try std.fmt.bufPrint(&wanted, "2 ;{d} C:SELECT 1 Z:I", .{2 * index}));
    }
    try expect(try query("DEALLOCATE ALL"), "C:DEALLOCATE ALL Z:I");
    // 1000 parameters in one statement (bulk inserts: Prisma createMany,
    // SQLAlchemy insertmanyvalues, Django bulk_create).
    var source: [8192]u8 = undefined;
    var at: usize = 0;
    const head = "SELECT coalesce(";
    @memcpy(source[0..head.len], head);
    at = head.len;
    var values: [1000]?[]const u8 = @splat(null);
    var oids: [1000]u32 = @splat(23);
    _ = &oids;
    for (0..1000) |index| {
        at += (try std.fmt.bufPrint(source[at..], "{s}${d}", .{ if (index == 0) "" else ",", index + 1 })).len;
    }
    source[at] = ')';
    at += 1;
    values[999] = "7";
    try expect(try run(source[0..at], &oids, &values), "1 2 ;7 C:SELECT 1 Z:I");
    close();

    // Run-time sized storage: every limit is a clean 54000.
    conn = .{ .store = &store, .id = 1 };
    wire = .{};
    const limits: pg.Limits = .{ .statements = 2, .portals = 1, .heap_bytes = 2048, .parameters = 4 };
    try wire.configureStorage(try Session.Storage.carve(small_storage[0..Session.Storage.bytesFor(limits)], limits));
    _ = try startupKeep(0, &.{ "user", "app" });
    var b: Builder = .{};
    b.parse("a", "SELECT 1", &.{});
    b.parse("b", "SELECT 2", &.{});
    b.parse("c", "SELECT 3", &.{});
    b.sync();
    try expect(try send(b.at), "1 1 E:ERROR:54000:too many prepared statements (at most 2); deallocate one first Z:I");
    try expect(try run("SELECT $1::int + $2 + $3 + $4 + $5", &.{}, &.{}), "E:ERROR:54000:too many parameters (at most 4) Z:I");
    var long: [3000]u8 = @splat(' ');
    @memcpy(long[0..8], "SELECT 1");
    try expect(try run(&long, &.{}, &.{}), "E:ERROR:54000:prepared statement memory exhausted (2048 bytes) Z:I");
    // The unnamed statement and Close keep working at the limit.
    try expect(try run("SELECT 4", &.{}, &.{}), "1 2 ;4 C:SELECT 1 Z:I");
    b = .{};
    b.close('S', "a");
    b.parse("c", "SELECT 3", &.{});
    b.bind("", "c", &.{});
    b.execute("", 0);
    b.sync();
    try expect(try send(b.at), "3 1 2 ;3 C:SELECT 1 Z:I");
    close();
}

/// RB-18: another statement while a portal is suspended (pgJDBC
/// setFetchSize, Npgsql and pgx streaming).
fn suspendedPortals() !void {
    _ = try startup(&.{ "user", "app" });
    try expect(try query("BEGIN"), "C:BEGIN Z:T");
    var b: Builder = .{};
    b.parse("rows", "SELECT generate_series(1, 5) AS n", &.{});
    b.bind("cursor", "rows", &.{});
    b.execute("cursor", 2);
    b.sync();
    try expect(try send(b.at), "1 2 ;1 ;2 s Z:T");
    try expect(try run("SELECT 7", &.{}, &.{}), "1 2 ;7 C:SELECT 1 Z:T");
    b = .{};
    b.execute("cursor", 2);
    b.sync();
    try expect(try send(b.at), ";3 ;4 s Z:T");
    try expect(try query("SELECT 8"), "T:?column?/23 ;8 C:SELECT 1 Z:T");
    b = .{};
    b.execute("cursor", 0);
    b.sync();
    try expect(try send(b.at), ";5 C:SELECT 1 Z:T");
    try expect(try query("COMMIT"), "C:COMMIT Z:I");
    close();
}

/// Npgsql 8's LoadBackendTypes query (PostgresDatabaseInfo.cs), verbatim.
const npgsql_types =
    \\SELECT ns.nspname, t.oid, t.typname, t.typtype, t.typnotnull, t.elemtypoid
    \\FROM (
    \\    -- Arrays have typtype=b - this subquery identifies them by their typreceive and converts their typtype to a
    \\    -- We first do this for the type (innerest-most subquery), and then for its element type
    \\    -- This also returns the array element, range subtype and domain base type as elemtypoid
    \\    SELECT
    \\        typ.oid, typ.typnamespace, typ.typname, typ.typtype, typ.typrelid, typ.typnotnull, typ.relkind,
    \\        elemtyp.oid AS elemtypoid, elemtyp.typname AS elemtypname, elemcls.relkind AS elemrelkind,
    \\        CASE WHEN elemproc.proname='array_recv' THEN 'a' ELSE elemtyp.typtype END AS elemtyptype
    \\    FROM (
    \\        SELECT typ.oid, typnamespace, typname, typrelid, typnotnull, relkind, typelem AS elemoid,
    \\            CASE WHEN proc.proname='array_recv' THEN 'a' ELSE typ.typtype END AS typtype,
    \\            CASE
    \\                WHEN proc.proname='array_recv' THEN typ.typelem
    \\                WHEN typ.typtype='r' THEN rngsubtype
    \\                WHEN typ.typtype='m' THEN (SELECT rngtypid FROM pg_range WHERE rngmultitypid = typ.oid)
    \\                WHEN typ.typtype='d' THEN typ.typbasetype
    \\            END AS elemtypoid
    \\        FROM pg_type AS typ
    \\        LEFT JOIN pg_class AS cls ON (cls.oid = typ.typrelid)
    \\        LEFT JOIN pg_proc AS proc ON proc.oid = typ.typreceive
    \\        LEFT JOIN pg_range ON (pg_range.rngtypid = typ.oid)
    \\    ) AS typ
    \\    LEFT JOIN pg_type AS elemtyp ON elemtyp.oid = elemtypoid
    \\    LEFT JOIN pg_class AS elemcls ON (elemcls.oid = elemtyp.typrelid)
    \\    LEFT JOIN pg_proc AS elemproc ON elemproc.oid = elemtyp.typreceive
    \\) AS t
    \\JOIN pg_namespace AS ns ON (ns.oid = typnamespace)
    \\WHERE
    \\    typtype IN ('b', 'r', 'm', 'e', 'd') OR -- Base, range, multirange, enum, domain
    \\    (typtype = 'c' AND relkind='c') OR -- User-defined free-standing composites (not table composites) by default
    \\    (typtype = 'p' AND typname IN ('record', 'void', 'unknown')) OR -- Some special supported pseudo-types
    \\    (typtype = 'a' AND (  -- Array of...
    \\        elemtyptype IN ('b', 'r', 'm', 'e', 'd') OR -- Array of base, range, multirange, enum, domain
    \\        (elemtyptype = 'p' AND elemtypname IN ('record', 'void')) OR -- Arrays of special supported pseudo-types
    \\        (elemtyptype = 'c' AND elemrelkind='c') -- Array of user-defined free-standing composites (not table composites) by default
    \\    ))
    \\ORDER BY CASE
    \\       WHEN typtype IN ('b', 'e', 'p') THEN 0           -- First base types, enums, pseudo-types
    \\       WHEN typtype = 'c' THEN 1                        -- Composites after (fields loaded later in 2nd pass)
    \\       WHEN typtype = 'r' THEN 2                        -- Ranges after
    \\       WHEN typtype = 'm' THEN 3                        -- Multiranges after
    \\       WHEN typtype = 'd' AND elemtyptype <> 'a' THEN 4 -- Domains over non-arrays after
    \\       WHEN typtype = 'a' THEN 5                        -- Arrays after
    \\       WHEN typtype = 'd' AND elemtyptype = 'a' THEN 6  -- Domains over arrays last
    \\END
;

/// U-06: the pg_type columns Npgsql's type load reads.
fn npgsqlTypes() !void {
    _ = try startup(&.{ "user", "app" });
    try expect(try query("SELECT typname, typreceive::oid, typsend::oid, typoutput::oid, typalign, typbyval FROM pg_type WHERE oid IN (23, 1007) ORDER BY oid"),
        "T:typname/19,typreceive/26,typsend/26,typoutput/26,typalign/18,typbyval/16 ;int4|2406|2407|43|i|t ;_int4|2400|2401|751|i|f C:SELECT 2 Z:I");
    try expect(try query("SELECT proname FROM pg_proc WHERE oid = 2400"), "T:proname/19 ;array_recv C:SELECT 1 Z:I");
    const line = try query(npgsql_types);
    if (!std.mem.startsWith(u8, line, "T:nspname") or std.mem.indexOf(u8, line, "E:") != null) std.debug.print("npgsql: {s}\n", .{line[0..@min(line.len, 600)]});
    try check(std.mem.startsWith(u8, line, "T:nspname/19,oid/26,typname/19,typtype/18,typnotnull/16,elemtypoid/26 ;") and std.mem.endsWith(u8, line, " Z:I") and
        std.mem.indexOf(u8, line, "E:") == null);
    try check(std.mem.indexOf(u8, line, ";pg_catalog|1007|_int4|a|f|23 ") != null);
    try check(std.mem.indexOf(u8, line, ";pg_catalog|23|int4|b|f|\\N ") != null);
    try check(std.mem.indexOf(u8, line, ";pg_catalog|3904|int4range|r|f|23 ") != null);
    close();
}

fn bindBinary(b: *Builder, statement: []const u8, value: []const u8) void {
    b.begin('B');
    b.string("");
    b.string(statement);
    b.int16(1);
    b.int16(1);
    b.int16(1);
    b.int32(@intCast(value.len));
    b.bytes(value);
    b.int16(0);
    b.end();
}

/// RB-16 / RB-19 / RB-24 / RB-28 / RB-29 / RB-30: malformed client input
/// gets PostgreSQL's error and the session stays usable.
fn clientInput() !void {
    _ = try startup(&.{ "user", "app" });
    try expect(try query("SELECT 'ok\xff'"), "E:ERROR:22021:invalid byte sequence for encoding \"UTF8\": 0xff Z:I");
    try expect(try query("SELECT length('\xc3\x28\xc3\x28')"), "E:ERROR:22021:invalid byte sequence for encoding \"UTF8\": 0xc3 0x28 Z:I");
    try expect(try run("SELECT $1::text", &.{25}, &.{"a\x00b"}), "1 E:ERROR:22021:invalid byte sequence for encoding \"UTF8\": 0x00 Z:I");
    try expect(try run("SELECT $1::text", &.{0}, &.{"caf\xc3\xa9"}), "1 2 ;caf\xc3\xa9 C:SELECT 1 Z:I");
    // timestamp_recv's range (22008), not signed overflow.
    var b: Builder = .{};
    b.parse("", "SELECT $1::timestamp", &.{1114});
    bindBinary(&b, "", "\x80\x00\x00\x00\x00\x00\x00\x01");
    b.sync();
    try expect(try send(b.at), "1 E:ERROR:22008:timestamp out of range Z:I");
    // A binary value short of its width is 08P01, a longer one 22P03.
    b = .{};
    b.parse("", "SELECT $1::int4", &.{23});
    bindBinary(&b, "", "\x00\x01");
    b.sync();
    try expect(try send(b.at), "1 E:ERROR:08P01:insufficient data left in message Z:I");
    b = .{};
    b.parse("", "SELECT $1::int4", &.{23});
    bindBinary(&b, "", "\x00\x00\x00\x00\x01\x02");
    b.sync();
    try expect(try send(b.at), "1 E:ERROR:22P03:incorrect binary data format in bind parameter 1 Z:I");
    b = .{};
    b.parse("", "SELECT $1", &.{16});
    bindBinary(&b, "", "\x02");
    b.execute("", 0);
    b.sync();
    try expect(try send(b.at), "1 2 ;t C:SELECT 1 Z:I");
    // max_rows past 2^31 is every row (pq_getmsgint is signed).
    b = .{};
    b.parse("", "SELECT generate_series(1, 3)", &.{});
    b.bind("", "", &.{});
    b.execute("", 0x80000000);
    b.sync();
    try expect(try send(b.at), "1 2 ;1 ;2 ;3 C:SELECT 3 Z:I");
    // A failed simple-query COPY answers a following Sync.
    try expect(try query("CREATE TABLE copied (id int)"), "C:CREATE TABLE Z:I");
    try expect(try query("COPY copied FROM STDIN"), "G");
    b = .{};
    b.begin('d');
    b.bytes("not a number\n");
    b.end();
    b.begin('c');
    b.end();
    b.sync();
    const failed = try send(b.at);
    try check(std.mem.startsWith(u8, failed, "E:ERROR:22P02:") and std.mem.endsWith(u8, failed, "Z:I Z:I"));
    // A CopyData longer than 1 GB is FATAL 08P01.
    try expect(try query("COPY copied FROM STDIN"), "G");
    b = .{};
    packet[0] = 'd';
    put32(packet[1..5], 0x7ffffff0);
    try expect(try send(5), "E:FATAL:08P01:invalid message length");
    close();
    // A FunctionCall beyond the frame limit is drained: 54000, still in sync.
    _ = try startup(&.{ "user", "app" });
    const size = pg.max_packet + 100;
    packet[0] = 'F';
    put32(packet[1..5], @intCast(size));
    @memset(packet[5 .. 1 + size], 0);
    b = .{ .at = 1 + size };
    b.query("SELECT 1");
    try expect(try send(b.at), "E:ERROR:54000:SQL message exceeds the configured packet capacity Z:I T:?column?/23 ;1 C:SELECT 1 Z:I");
    close();
}

/// U-16 / LIM-19: every PostgreSQL parameter clients and poolers set, and
/// long values (JWT claims, long search paths).
fn parameters() !void {
    _ = try startup(&.{ "user", "app", "options", "-c work_mem=64MB -c statement_timeout=5min" });
    try expect(try query("SHOW work_mem"), "T:work_mem/25 ;64MB C:SHOW Z:I");
    try expect(try query("SHOW max_identifier_length"), "T:max_identifier_length/25 ;63 C:SHOW Z:I");
    try expect(try query("SHOW maintenance_work_mem"), "T:maintenance_work_mem/25 ;64MB C:SHOW Z:I");
    try expect(try query("SET work_mem = 262144"), "C:SET Z:I");
    try expect(try query("SHOW work_mem"), "T:work_mem/25 ;256MB C:SHOW Z:I");
    try expect(try query("SET work_mem = '1GB'"), "C:SET Z:I");
    try expect(try query("SELECT current_setting('work_mem')"), "T:current_setting/25 ;1GB C:SELECT 1 Z:I");
    try expect(try query("SET work_mem = 1"), "E:ERROR:22023:1 kB is outside the valid range for parameter \"work_mem\" (64 kB .. 2147483647 kB) Z:I");
    try expect(try query("SET work_mem = 'lots'"), "E:ERROR:22023:invalid value for parameter \"work_mem\": \"lots\" Z:I");
    try expect(try query("RESET work_mem"), "C:RESET Z:I");
    try expect(try query("SHOW work_mem"), "T:work_mem/25 ;64MB C:SHOW Z:I");
    try expect(try query("BEGIN"), "C:BEGIN Z:T");
    try expect(try query("SET LOCAL synchronous_commit = OFF"), "C:SET Z:T");
    try expect(try query("SHOW synchronous_commit"), "T:synchronous_commit/25 ;off C:SHOW Z:T");
    try expect(try query("COMMIT"), "C:COMMIT Z:I");
    try expect(try query("SHOW synchronous_commit"), "T:synchronous_commit/25 ;on C:SHOW Z:I");
    try expect(try query("SET jit = off; SET random_page_cost = 1.10; SET session_replication_role = replica; SET idle_session_timeout = '90s'"), "C:SET C:SET C:SET C:SET Z:I");
    try expect(try query("SELECT current_setting('jit'), current_setting('random_page_cost'), current_setting('session_replication_role'), current_setting('idle_session_timeout')"),
        "T:current_setting/25,current_setting/25,current_setting/25,current_setting/25 ;off|1.1|replica|90s C:SELECT 1 Z:I");
    try expect(try query("SET max_connections = 5"), "E:ERROR:55P02:parameter \"max_connections\" cannot be changed without restarting the server Z:I");
    try expect(try query("SET block_size = 1"), "E:ERROR:55P02:parameter \"block_size\" cannot be changed Z:I");
    // bytea_output = escape is supported now, as in PostgreSQL.
    try expect(try query("SET bytea_output = escape"), "C:SET Z:I");
    try expect(try query("SET bytea_output = hex"), "C:SET Z:I");
    try expect(try query("SET no_such_parameter = 1"), "E:ERROR:42704:unrecognized configuration parameter \"no_such_parameter\" Z:I");
    // search_path longer than 64 bytes.
    try expect(try query("SET search_path = tenant_with_a_rather_long_schema_name, another_long_schema_name_here, public"), "C:SET Z:I");
    try expect(try query("SHOW search_path"), "T:search_path/25 ;tenant_with_a_rather_long_schema_name, another_long_schema_name_here, public C:SHOW Z:I");
    // PostgREST: JWT claims as a transaction-local placeholder.
    var claims: [400]u8 = undefined;
    @memcpy(claims[0..9], "{\"role\":\"");
    @memset(claims[9 .. claims.len - 2], 'a');
    @memcpy(claims[claims.len - 2 ..], "\"}");
    var text: [2200]u8 = undefined;
    for (0..3) |_| {
        try expect(try query("BEGIN"), "C:BEGIN Z:T");
        const sent = try std.fmt.bufPrint(&text, "SELECT length(set_config('request.jwt.claims', '{s}', true))", .{claims});
        try expect(try query(sent), "T:length/23 ;400 C:SELECT 1 Z:T");
        try expect(try query("SELECT length(current_setting('request.jwt.claims'))"), "T:length/23 ;400 C:SELECT 1 Z:T");
        try expect(try query("COMMIT"), "C:COMMIT Z:I");
    }
    try expect(try query("SELECT current_setting('request.jwt.claims')"), "T:current_setting/25 ; C:SELECT 1 Z:I");
    // Many application settings at once.
    for (0..20) |index| {
        const sent = try std.fmt.bufPrint(&text, "SET app.key{d} = 'value {d}'", .{ index, index });
        try expect(try query(sent), "C:SET Z:I");
    }
    try expect(try query("SELECT current_setting('app.key0'), current_setting('app.key19')"), "T:current_setting/25,current_setting/25 ;value 0|value 19 C:SELECT 1 Z:I");
    close();
}

/// No DataRow precedes the error (PostgreSQL's RowDescription, which this
/// server leaves out when no row was finished, is not asserted).
fn noRows(line: []const u8) !void {
    try check(std.mem.indexOf(u8, line, "E:ERROR:22012:division by zero") != null);
    try check(std.mem.indexOfScalar(u8, line, ';') == null);
}

/// The rows a SELECT computed before the one that failed reach the client
/// before the error, as PostgreSQL's executor sends them one by one.
fn rowsBeforeError() !void {
    _ = try startup(&.{ "user", "app" });
    try expect(try query("CREATE TABLE fin (id int PRIMARY KEY, v int, s text)"), "C:CREATE TABLE Z:I");
    try expect(try query("INSERT INTO fin VALUES (1, 2, 'a'), (2, 1, 'b'), (3, 0, 'c'), (4, 5, 'd')"), "C:INSERT 0 4 Z:I");
    const failed = "T:?column?/23 ;5 ;10 E:ERROR:22012:division by zero Z:I";
    try expect(try query("SELECT 10 / v FROM fin"), failed);
    // An index gives the order: no Sort holds the rows back.
    try expect(try query("SELECT 10 / v FROM fin ORDER BY id LIMIT 4"), failed);
    try expect(try query("SELECT s, 10 / v AS q FROM fin ORDER BY id DESC LIMIT 4"), "T:s/25,q/23 ;d|2 E:ERROR:22012:division by zero Z:I");
    // PostgreSQL computes this select list below its Sort.
    try noRows(try query("SELECT 10 / v FROM fin ORDER BY v DESC"));
    // The first row fails; and a later failure repeats nothing.
    try noRows(try query("SELECT 10 / v FROM fin WHERE id = 3"));
    // In a simple-query batch and in a transaction block.
    try expect(try query("SELECT 7 AS a; SELECT 10 / v FROM fin"), "T:a/23 ;7 C:SELECT 1 T:?column?/23 ;5 ;10 E:ERROR:22012:division by zero Z:I");
    try expect(try query("BEGIN"), "C:BEGIN Z:T");
    try expect(try query("SELECT 10 / v FROM fin"), "T:?column?/23 ;5 ;10 E:ERROR:22012:division by zero Z:E");
    try expect(try query("ROLLBACK"), "C:ROLLBACK Z:I");
    // Extended: the rows of an Execute without a row limit.
    var b: Builder = .{};
    b.parse("", "SELECT 10 / v FROM fin", &.{});
    b.bind("", "", &.{});
    b.execute("", 0);
    b.sync();
    try expect(try send(b.at), "1 2 ;5 ;10 E:ERROR:22012:division by zero Z:I");
    // EXECUTE's rows go through a tuplestore and COPY's are CopyData.
    try expect(try query("PREPARE fin_rows AS SELECT 10 / v FROM fin"), "C:PREPARE Z:I");
    try noRows(try query("EXECUTE fin_rows"));
    try noRows(try query("COPY (SELECT 10 / v FROM fin) TO STDOUT"));
    try expect(try query("SELECT count(*) FROM fin"), "T:count/20 ;4 C:SELECT 1 Z:I");
    // A value whose output fails gives its own error: here a range whose
    // bounds' row type was altered after they were formed.
    try expect(try query("CREATE TABLE old_row (a text, b bytea)"), "C:CREATE TABLE Z:I");
    try expect(try query("CREATE TYPE old_rows AS RANGE (SUBTYPE = old_row)"), "C:CREATE TYPE Z:I");
    try expect(try query("DECLARE old_c CURSOR WITH HOLD FOR SELECT old_rows('(a,)', '(b,)')"), "C:DECLARE CURSOR Z:I");
    try expect(try query("ALTER TABLE old_row ALTER COLUMN b TYPE text"), "C:ALTER TABLE Z:I");
    try noRows(try query("SELECT 10 / v FROM fin WHERE id = 3"));
    const altered = try query("FETCH NEXT FROM old_c");
    try check(std.mem.indexOf(u8, altered, "22P07:row type of datum tuple was altered") != null);
    close();
}

pub fn main(init: std.process.Init) !void {
    store.wall_clock = null;
    try startupSettings();
    try intervalStyles();
    try discard();
    try parameterTypes();
    try statementCaches();
    try suspendedPortals();
    try npgsqlTypes();
    try clientInput();
    try parameters();
    try rowsBeforeError();
    if (failures != 0) {
        std.debug.print("{d} wire mismatches\n", .{failures});
        return error.WireContractFailed;
    }
    var report: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(&report, "{{\"suite\":\"sql-wire\",\"pass\":true,\"assertions\":{d},\"session_bytes\":{d}}}\n", .{ assertions, @sizeOf(Session) });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}
