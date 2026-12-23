//! Roles and authentication contract (RamSQL 0.5.0 gate): role passwords
//! (SCRAM-SHA-256 verifiers, verifiers and md5 strings stored as written,
//! password_encryption = md5, PASSWORD NULL / '', the md5 rename rule),
//! VALID UNTIL, ALTER ROLE [IN DATABASE] SET / RESET / RESET ALL in
//! pg_db_role_setting and their application at login (startup parameters
//! win), pg_user / pg_shadow / pg_group, privilege inquiry functions
//! (PUBLIC, built-in functions, row_security_active, makeaclitem,
//! aclexplode in FROM and select lists, acldefault, regrole / to_regrole),
//! the information_schema role views and REASSIGN
//! OWNED, plus the login API (roleLogin, rolePasswordMatches,
//! roleAuthGeneration, roleSettingAt).
//!
//! Expected heads and rows follow PostgreSQL 18 (checked against a local
//! PostgreSQL server; time zone UTC). Statements run through the PostgreSQL
//! wire session over a store connection; every committed change record is
//! applied to a replica that must give the same login facts and settings.
const std = @import("std");
const sql = @import("sql");
const pg = @import("postgres");

const DB = sql.Database(.{ .tables = 16, .columns = 16, .rows_per_table = 64, .name_bytes = 63, .text_bytes = 512,
    .nulls_first_ascending = false, .integer_bits = 32, .expr_nodes = 2048, .work_rows = 512, .result_rows = 128,
    .relations = 8, .subqueries = 32, .ctes = 8, .schemas = 8, .transactions = 4, .predicates = 32, .sequences = 8,
    .routines = 32, .triggers = 16, .rules = 8, .catalog_objects = 128, .cursors = 8, .cursor_rows = 128 });
const Store = @import("db_store").Store(DB);
const Session = pg.Session(Store.Connection);

var assertions: usize = 0;
var store: Store = .{};
var replica: DB = .{};
var conn: Store.Connection = undefined;
var wire: Session = .{};
var conn2: Store.Connection = undefined;
var scratch: DB.ReplayScratch = .{};
var encode: [65536]u8 = undefined;
var records_applied: usize = 0;
var output: [Session.responseCapacity()]u8 = undefined;
var packet: [16384]u8 = undefined;
var head: [8192]u8 = undefined;
var head_len: usize = 0;
var rows_text: [65536]u8 = undefined;
var row_ends: [512]usize = undefined;
var row_count: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("roles-auth contract failed at assertion {d}\n", .{assertions});
        return error.RolesAuthContractFailed;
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
    fn int(self: *Out, value: i64) !void {
        var digits: [24]u8 = undefined;
        try self.put(try std.fmt.bufPrint(&digits, "{d}", .{value}));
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

fn persist(_: ?*anyopaque, payload: []const u8) anyerror!void {
    replica.applyChangeRecord(payload, &scratch) catch |err| {
        std.debug.print("replay failed: {s}\n", .{@errorName(err)});
        return err;
    };
    records_applied += 1;
}

fn startup(session: *Session, connection: *Store.Connection, user: []const u8) !void {
    var at: usize = 4;
    put32(packet[at..], 196608);
    at += 4;
    for ([_][]const u8{ "user", user, "database", "w6_roles_auth", "client_encoding", "UTF8", "TimeZone", "UTC" }) |item| {
        @memcpy(packet[at..][0..item.len], item);
        at += item.len;
        packet[at] = 0;
        at += 1;
    }
    packet[at] = 0;
    at += 1;
    put32(packet[0..4], @intCast(at));
    const reply = try session.handle(connection, packet[0..at], &output);
    if (reply.consumed != at or !session.startup or reply.close) return error.StartupFailed;
}

fn query(session: *Session, connection: *Store.Connection, source: []const u8) ![]const u8 {
    if (source.len + 6 > packet.len) return error.StatementTooLong;
    packet[0] = 'Q';
    @memcpy(packet[5..][0..source.len], source);
    packet[5 + source.len] = 0;
    const length = 4 + source.len + 1;
    put32(packet[1..5], @intCast(length));
    const reply = try session.handle(connection, packet[0 .. 1 + length], &output);
    if (reply.blocked) return error.Blocked;
    if (reply.close) return error.ConnectionClosed;
    if (reply.consumed != 1 + length) return error.PartialFrame;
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

fn field(body: []const u8, wanted: u8) ![]const u8 {
    var offset: usize = 0;
    while (offset < body.len and body[offset] != 0) {
        const end = try zeroEnd(body, offset + 1);
        if (body[offset] == wanted) return body[offset + 1 .. end];
        offset = end + 1;
    }
    return "";
}

/// One statement's canonical head and rows: T (name/type/len/typmod),
/// N and E (SQLSTATE and message), C (tag), Z (status); rows as cells
/// joined by `|` (NULL is \N).
fn execute(session: *Session, connection: *Store.Connection, source: []const u8) !void {
    const bytes = try query(session, connection, source);
    var raw: Out = .{ .buf = &head };
    var rows: Out = .{ .buf = &rows_text };
    row_count = 0;
    var status: u8 = 0;
    var at: usize = 0;
    while (try nextFrame(bytes, &at)) |frame| {
        const body = frame.body;
        switch (frame.kind) {
            'T' => {
                if (raw.len != 0) try raw.byte(';');
                try raw.put("T:");
                var offset: usize = 2;
                for (0..be16(body[0..2])) |column| {
                    if (column != 0) try raw.byte(',');
                    const end = try zeroEnd(body, offset);
                    try raw.esc(body[offset..end]);
                    try raw.byte('/');
                    try raw.int(be32(body[end + 7 ..][0..4]));
                    try raw.byte('/');
                    try raw.int(@as(i16, @bitCast(be16(body[end + 11 ..][0..2]))));
                    try raw.byte('/');
                    try raw.int(@as(i32, @bitCast(be32(body[end + 13 ..][0..4]))));
                    offset = end + 19;
                }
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
            'N', 'E' => {
                if (raw.len != 0) try raw.byte(';');
                try raw.byte(frame.kind);
                try raw.byte(':');
                try raw.put(try field(body, 'C'));
                try raw.byte(':');
                try raw.esc(try field(body, 'M'));
            },
            'C' => {
                if (raw.len != 0) try raw.byte(';');
                try raw.put("C:");
                try raw.esc(body[0..try zeroEnd(body, 0)]);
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

fn row(index: usize) []const u8 {
    return rows_text[if (index == 0) 0 else row_ends[index - 1]..row_ends[index]];
}

const Case = struct { sql: []const u8, head: []const u8, rows: []const []const u8 = &.{} };

fn expectOn(session: *Session, connection: *Store.Connection, case: Case) !void {
    try execute(session, connection, case.sql);
    const head_ok = std.mem.eql(u8, head[0..head_len], case.head);
    var rows_ok = row_count == case.rows.len;
    if (rows_ok) for (case.rows, 0..) |wanted, index| {
        if (!std.mem.eql(u8, wanted, row(index))) rows_ok = false;
    };
    if (!head_ok or !rows_ok) {
        std.debug.print("{s}\n  head: {s}\n  want: {s}\n", .{ case.sql, head[0..head_len], case.head });
        for (0..row_count) |index| std.debug.print("  row: {s}\n", .{row(index)});
        for (case.rows) |wanted| std.debug.print("  want row: {s}\n", .{wanted});
    }
    try check(head_ok);
    try check(rows_ok);
}

fn expectAll(cases: []const Case) !void {
    for (cases) |case| try expectOn(&wire, &conn, case);
}

const ok_role = "C:CREATE ROLE;Z:I";
const ok_alter = "C:ALTER ROLE;Z:I";

/// Passwords and VALID UNTIL.
const password_cases = [_]Case{
    .{ .sql = "CREATE ROLE g1", .head = ok_role },
    .{ .sql = "CREATE ROLE a1 LOGIN IN ROLE g1", .head = ok_role },
    .{ .sql = "CREATE ROLE r1 LOGIN PASSWORD 'secret1' VALID UNTIL '2030-01-01 00:00:00+00' CONNECTION LIMIT 3", .head = ok_role },
    .{ .sql = "SELECT rolpassword LIKE 'SCRAM-SHA-256$4096:%', length(rolpassword), rolvaliduntil, rolconnlimit FROM pg_authid WHERE rolname = 'r1'", .head = "T:?column?/16/1/-1,length/23/4/-1,rolvaliduntil/1184/8/-1,rolconnlimit/23/4/-1;C:SELECT 1;Z:I", .rows = &.{"t|133|2030-01-01 00:00:00+00|3"} },
    .{ .sql = "SELECT rolpassword, rolvaliduntil, rolconnlimit FROM pg_roles WHERE rolname = 'r1'", .head = "T:rolpassword/25/-1/-1,rolvaliduntil/1184/8/-1,rolconnlimit/23/4/-1;C:SELECT 1;Z:I", .rows = &.{"********|2030-01-01 00:00:00+00|3"} },
    // A verifier is stored as written.
    .{ .sql = "CREATE ROLE r2 ENCRYPTED PASSWORD 'SCRAM-SHA-256$4096:AQIDBAUGBwgJCgsMDQ4PEA==$NxJMdQVMw93E1A8DLDmMDklrxEkwEngY+l1Wi5JFi6I=:Q+pS8MM2+MvgtSe/QcGiwAZBz96PBxCkTgCbYFG8wGk='", .head = ok_role },
    .{ .sql = "SELECT rolpassword FROM pg_authid WHERE rolname = 'r2'", .head = "T:rolpassword/25/-1/-1;C:SELECT 1;Z:I", .rows = &.{"SCRAM-SHA-256$4096:AQIDBAUGBwgJCgsMDQ4PEA==$NxJMdQVMw93E1A8DLDmMDklrxEkwEngY+l1Wi5JFi6I=:Q+pS8MM2+MvgtSe\\/QcGiwAZBz96PBxCkTgCbYFG8wGk="} },
    // md5 strings: stored as written with PostgreSQL 18's deprecation warning.
    .{ .sql = "CREATE ROLE r3 PASSWORD 'md5a6343a14a2b7b4b4bd2ef0f4d3a6f1d0'", .head = "N:01P01:setting an MD5-encrypted password;C:CREATE ROLE;Z:I" },
    .{ .sql = "SELECT rolpassword FROM pg_authid WHERE rolname = 'r3'", .head = "T:rolpassword/25/-1/-1;C:SELECT 1;Z:I", .rows = &.{"md5a6343a14a2b7b4b4bd2ef0f4d3a6f1d0"} },
    .{ .sql = "ALTER ROLE r3 RENAME TO r3b", .head = "N:00000:MD5 password cleared because of role rename;C:ALTER ROLE;Z:I" },
    .{ .sql = "SELECT rolpassword IS NULL FROM pg_authid WHERE rolname = 'r3b'", .head = "T:?column?/16/1/-1;C:SELECT 1;Z:I", .rows = &.{"t"} },
    .{ .sql = "SET password_encryption = 'md5'", .head = "C:SET;Z:I" },
    .{ .sql = "CREATE ROLE r4 PASSWORD 'pw'", .head = "N:01P01:setting an MD5-encrypted password;C:CREATE ROLE;Z:I" },
    .{ .sql = "SELECT rolpassword = 'md5' || md5('pwr4') FROM pg_authid WHERE rolname = 'r4'", .head = "T:?column?/16/1/-1;C:SELECT 1;Z:I", .rows = &.{"t"} },
    .{ .sql = "RESET password_encryption", .head = "C:RESET;Z:I" },
    .{ .sql = "CREATE ROLE r5 PASSWORD 'pw' VALID UNTIL 'infinity'", .head = ok_role },
    .{ .sql = "SELECT rolvaliduntil FROM pg_authid WHERE rolname = 'r5'", .head = "T:rolvaliduntil/1184/8/-1;C:SELECT 1;Z:I", .rows = &.{"infinity"} },
    .{ .sql = "ALTER ROLE r5 VALID UNTIL '2031-06-01 12:00:00+00' PASSWORD NULL", .head = ok_alter },
    .{ .sql = "SELECT rolpassword IS NULL, rolvaliduntil FROM pg_authid WHERE rolname = 'r5'", .head = "T:?column?/16/1/-1,rolvaliduntil/1184/8/-1;C:SELECT 1;Z:I", .rows = &.{"t|2031-06-01 12:00:00+00"} },
    .{ .sql = "ALTER ROLE r5 PASSWORD ''", .head = "N:00000:empty string is not a valid password\\, clearing password;C:ALTER ROLE;Z:I" },
    .{ .sql = "CREATE ROLE r6 VALID UNTIL 'never'", .head = "E:22007:invalid input syntax for type timestamp with time zone: \"never\";Z:I" },
    .{ .sql = "CREATE ROLE r6 UNENCRYPTED PASSWORD 'x'", .head = "E:0A000:feature not supported;Z:I" },
    .{ .sql = "SET ROLE a1", .head = "C:SET;Z:I" },
    .{ .sql = "ALTER ROLE r1 PASSWORD 'x'", .head = "E:42501:permission denied to alter role;Z:I" },
    .{ .sql = "ALTER ROLE a1 PASSWORD 'mine'", .head = ok_alter },
    .{ .sql = "SELECT count(*) FROM pg_shadow", .head = "E:42501:permission denied for view pg_shadow;Z:I" },
    .{ .sql = "RESET ROLE", .head = "C:RESET;Z:I" },
};

/// ALTER ROLE ... SET / RESET in pg_db_role_setting.
const setting_cases = [_]Case{
    .{ .sql = "ALTER ROLE a1 SET work_mem = '8MB'", .head = ok_alter },
    .{ .sql = "ALTER ROLE a1 SET TimeZone = 'Asia/Tokyo'", .head = ok_alter },
    .{ .sql = "ALTER ROLE a1 IN DATABASE w6_roles_auth SET statement_timeout = '5s'", .head = ok_alter },
    .{ .sql = "ALTER ROLE ALL SET lock_timeout = '7s'", .head = ok_alter },
    .{ .sql = "ALTER ROLE a1 SET search_path = a, \"B\", public", .head = ok_alter },
    .{ .sql = "SELECT setdatabase <> 0, CASE WHEN setrole = 0 THEN '-' ELSE pg_get_userbyid(setrole) END, setconfig FROM pg_db_role_setting ORDER BY 1, 2", .head = "T:?column?/16/1/-1,pg_get_userbyid/19/64/-1,setconfig/1009/-1/-1;C:SELECT 3;Z:I", .rows = &.{
        "f|-|{lock_timeout=7s}",
        "f|a1|{work_mem=8MB\\,TimeZone=Asia\\/Tokyo\\,\"search_path=a\\, \\\\\"B\\\\\"\\, public\"}",
        "t|a1|{statement_timeout=5s}",
    } },
    .{ .sql = "ALTER ROLE a1 SET work_mem = 'abc'", .head = "E:22023:invalid value for parameter \"work_mem\": \"abc\";Z:I" },
    .{ .sql = "ALTER ROLE a1 SET shared_buffers = '1MB'", .head = "E:55P02:parameter \"shared_buffers\" cannot be changed without restarting the server;Z:I" },
    .{ .sql = "ALTER ROLE a1 RESET no_such_parameter", .head = "E:42704:unrecognized configuration parameter \"no_such_parameter\";Z:I" },
    .{ .sql = "ALTER ROLE a1 IN DATABASE no_such_db SET work_mem = '1MB'", .head = "E:3D000:database \"no_such_db\" does not exist;Z:I" },
    .{ .sql = "ALTER ROLE a1 RESET search_path", .head = ok_alter },
    .{ .sql = "ALTER ROLE ALL RESET ALL", .head = ok_alter },
    .{ .sql = "ALTER ROLE ALL SET work_mem = '1MB'", .head = ok_alter },
    .{ .sql = "ALTER ROLE ALL SET lock_timeout = '7s'", .head = ok_alter },
    .{ .sql = "SELECT rolconfig FROM pg_roles WHERE rolname = 'a1'", .head = "T:rolconfig/1009/-1/-1;C:SELECT 1;Z:I", .rows = &.{"{work_mem=8MB\\,TimeZone=Asia\\/Tokyo}"} },
};

/// pg_user, pg_shadow, pg_group.
const view_cases = [_]Case{
    .{ .sql = "SELECT usename, usecreatedb, usesuper, passwd, valuntil, useconfig FROM pg_user WHERE usename IN ('r1', 'a1') ORDER BY 1", .head = "T:usename/19/64/-1,usecreatedb/16/1/-1,usesuper/16/1/-1,passwd/25/-1/-1,valuntil/1184/8/-1,useconfig/1009/-1/-1;C:SELECT 2;Z:I", .rows = &.{
        "a1|f|f|********|\\N|{work_mem=8MB\\,TimeZone=Asia\\/Tokyo}",
        "r1|f|f|********|2030-01-01 00:00:00+00|\\N",
    } },
    .{ .sql = "SELECT usename, passwd LIKE 'SCRAM-SHA-256$%', valuntil FROM pg_shadow WHERE usename = 'r1'", .head = "T:usename/19/64/-1,?column?/16/1/-1,valuntil/1184/8/-1;C:SELECT 1;Z:I", .rows = &.{"r1|t|2030-01-01 00:00:00+00"} },
    .{ .sql = "SELECT groname, grolist = ARRAY[(SELECT oid FROM pg_roles WHERE rolname = 'a1')] FROM pg_group WHERE groname = 'g1'", .head = "T:groname/19/64/-1,?column?/16/1/-1;C:SELECT 1;Z:I", .rows = &.{"g1|t"} },
};

/// Privilege inquiry functions and ACL helpers.
const inquiry_cases = [_]Case{
    .{ .sql = "CREATE TABLE t (x int, y int)", .head = "C:CREATE TABLE;Z:I" },
    .{ .sql = "CREATE TABLE r (x int)", .head = "C:CREATE TABLE;Z:I" },
    .{ .sql = "ALTER TABLE r ENABLE ROW LEVEL SECURITY", .head = "C:ALTER TABLE;Z:I" },
    .{ .sql = "CREATE TABLE f (x int)", .head = "C:CREATE TABLE;Z:I" },
    .{ .sql = "ALTER TABLE f ENABLE ROW LEVEL SECURITY", .head = "C:ALTER TABLE;Z:I" },
    .{ .sql = "ALTER TABLE f FORCE ROW LEVEL SECURITY", .head = "C:ALTER TABLE;Z:I" },
    .{ .sql = "GRANT SELECT ON t TO PUBLIC", .head = "C:GRANT;Z:I" },
    .{ .sql = "GRANT UPDATE (y) ON t TO PUBLIC", .head = "C:GRANT;Z:I" },
    .{ .sql = "GRANT SELECT, UPDATE ON t TO a1 WITH GRANT OPTION", .head = "C:GRANT;Z:I" },
    .{ .sql = "SELECT has_table_privilege('public', 't', 'SELECT'), has_table_privilege('public', 't', 'INSERT'), has_column_privilege('public', 't', 'y', 'UPDATE'), has_column_privilege('public', 't', 'x', 'UPDATE')", .head = "T:has_table_privilege/16/1/-1,has_table_privilege/16/1/-1,has_column_privilege/16/1/-1,has_column_privilege/16/1/-1;C:SELECT 1;Z:I", .rows = &.{"t|f|t|f"} },
    .{ .sql = "SELECT has_schema_privilege('public', 'public', 'USAGE'), has_database_privilege('public', current_database(), 'CONNECT,TEMP')", .head = "T:has_schema_privilege/16/1/-1,has_database_privilege/16/1/-1;C:SELECT 1;Z:I", .rows = &.{"t|t"} },
    .{ .sql = "SELECT has_table_privilege('Public', 't', 'SELECT')", .head = "E:42704:role \"Public\" does not exist;Z:I" },
    .{ .sql = "SELECT pg_has_role('nosuchrole', 'MEMBER')", .head = "E:42704:role \"nosuchrole\" does not exist;Z:I" },
    .{ .sql = "SELECT has_function_privilege('now()', 'EXECUTE'), has_function_privilege('a1', 'pg_catalog.lower(text)', 'EXECUTE'), has_function_privilege('a1', 'abs(integer)', 'EXECUTE')", .head = "T:has_function_privilege/16/1/-1,has_function_privilege/16/1/-1,has_function_privilege/16/1/-1;C:SELECT 1;Z:I", .rows = &.{"t|t|t"} },
    .{ .sql = "SELECT has_function_privilege('nosuchfn()', 'EXECUTE')", .head = "E:42883:function \"nosuchfn()\" does not exist;Z:I" },
    .{ .sql = "SELECT row_security_active('t'), row_security_active('r'), row_security_active('f'), row_security_active('r'::regclass), row_security_active(0)", .head = "T:row_security_active/16/1/-1,row_security_active/16/1/-1,row_security_active/16/1/-1,row_security_active/16/1/-1,row_security_active/16/1/-1;C:SELECT 1;Z:I", .rows = &.{"f|f|f|f|f"} },
    // convert_table_name: RangeVarGetRelid's "relation \"nosuch\" does not exist".
    .{ .sql = "SELECT row_security_active('nosuch')", .head = "E:42P01:relation \"nosuch\" does not exist;Z:I" },
    .{ .sql = "SET ROLE a1", .head = "C:SET;Z:I" },
    .{ .sql = "SELECT row_security_active('t'), row_security_active('r'), row_security_active('f')", .head = "T:row_security_active/16/1/-1,row_security_active/16/1/-1,row_security_active/16/1/-1;C:SELECT 1;Z:I", .rows = &.{"f|t|t"} },
    .{ .sql = "RESET ROLE", .head = "C:RESET;Z:I" },
    .{ .sql = "SELECT pg_get_userbyid(a.grantor), CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END, a.privilege_type, a.is_grantable FROM pg_class c, aclexplode(c.relacl) a WHERE c.relname = 't' ORDER BY 2, 3", .head = "T:pg_get_userbyid/19/64/-1,pg_get_userbyid/19/64/-1,privilege_type/25/-1/-1,is_grantable/16/1/-1;C:SELECT 11;Z:I", .rows = &.{
        "ramsql|PUBLIC|SELECT|f",
        "ramsql|a1|SELECT|t",
        "ramsql|a1|UPDATE|t",
        "ramsql|ramsql|DELETE|f",
        "ramsql|ramsql|INSERT|f",
        "ramsql|ramsql|MAINTAIN|f",
        "ramsql|ramsql|REFERENCES|f",
        "ramsql|ramsql|SELECT|f",
        "ramsql|ramsql|TRIGGER|f",
        "ramsql|ramsql|TRUNCATE|f",
        "ramsql|ramsql|UPDATE|f",
    } },
    .{ .sql = "SELECT * FROM aclexplode(NULL)", .head = "T:grantor/26/4/-1,grantee/26/4/-1,privilege_type/25/-1/-1,is_grantable/16/1/-1;C:SELECT 0;Z:I" },
    .{ .sql = "SELECT count(*) FROM aclexplode(acldefault('r', 10))", .head = "T:count/20/8/-1;C:SELECT 1;Z:I", .rows = &.{"8"} },
    .{ .sql = "SELECT acldefault('r', 10), acldefault('s', 10), acldefault('f', 10), acldefault('n', 10)", .head = "T:acldefault/1034/-1/-1,acldefault/1034/-1/-1,acldefault/1034/-1/-1,acldefault/1034/-1/-1;C:SELECT 1;Z:I", .rows = &.{"{ramsql=arwdDxtm\\/ramsql}|{ramsql=rwU\\/ramsql}|{=X\\/ramsql\\,ramsql=X\\/ramsql}|{ramsql=UC\\/ramsql}"} },
    .{ .sql = "SELECT makeaclitem(0, 10, 'SELECT, insert', false), makeaclitem((SELECT oid FROM pg_roles WHERE rolname = 'a1'), 10, 'UPDATE', true)", .head = "T:makeaclitem/1033/16/-1,makeaclitem/1033/16/-1;C:SELECT 1;Z:I", .rows = &.{"=ar\\/ramsql|a1=w*\\/ramsql"} },
    .{ .sql = "SELECT makeaclitem(0, 10, 'bogus', false)", .head = "E:22023:unrecognized privilege type: \"bogus\";Z:I" },
    .{ .sql = "SELECT makeaclitem(0, 10, 'SELECT WITH GRANT OPTION', false)", .head = "E:22023:unrecognized privilege type: \"SELECT WITH GRANT OPTION\";Z:I" },
    // regrole: role names in, quoted role names out (regrolein / regroleout).
    .{ .sql = "SELECT 'a1'::regrole, 'A1'::regrole::text, 'a1'::regrole::oid = (SELECT oid FROM pg_roles WHERE rolname = 'a1'), pg_typeof('a1'::regrole)", .head = "T:regrole/4096/4/-1,text/25/-1/-1,?column?/16/1/-1,pg_typeof/2206/4/-1;C:SELECT 1;Z:I", .rows = &.{"a1|a1|t|regrole"} },
    .{ .sql = "SELECT 'nosuch'::regrole", .head = "E:42704:role \"nosuch\" does not exist;Z:I" },
    .{ .sql = "SELECT 'public'::regrole", .head = "E:42704:role \"public\" does not exist;Z:I" },
    .{ .sql = "SELECT 'a.b'::regrole", .head = "E:42602:invalid name syntax;Z:I" },
    .{ .sql = "SELECT to_regrole('nosuch') IS NULL, to_regrole('a.b') IS NULL, to_regrole('a1')::text, pg_typeof(to_regrole('a1'))", .head = "T:?column?/16/1/-1,?column?/16/1/-1,to_regrole/25/-1/-1,pg_typeof/2206/4/-1;C:SELECT 1;Z:I", .rows = &.{"t|t|a1|regrole"} },
    .{ .sql = "SELECT '-'::regrole, 0::regrole, 10::regrole, 999999::regrole, ' ramsql '::regrole", .head = "T:regrole/4096/4/-1,regrole/4096/4/-1,regrole/4096/4/-1,regrole/4096/4/-1,regrole/4096/4/-1;C:SELECT 1;Z:I", .rows = &.{"-|-|ramsql|999999|ramsql"} },
    .{ .sql = "SELECT rolname, oid = 'ramsql'::regrole FROM pg_roles WHERE oid = 'a1'::regrole", .head = "T:rolname/19/64/-1,?column?/16/1/-1;C:SELECT 1;Z:I", .rows = &.{"a1|f"} },
    .{ .sql = "SELECT typname, typarray, typlen, typcategory, typinput FROM pg_type WHERE oid IN ('regrole'::regtype, 4097) ORDER BY oid", .head = "T:typname/19/64/-1,typarray/26/4/-1,typlen/21/2/-1,typcategory/18/1/-1,typinput/25/-1/-1;C:SELECT 2;Z:I", .rows = &.{ "regrole|4097|4|N|regrolein", "_regrole|0|-1|A|array_in" } },
    .{ .sql = "SELECT format_type(4096, NULL), format_type(4097, NULL), 'regrole'::regtype::oid", .head = "T:format_type/25/-1/-1,format_type/25/-1/-1,oid/26/4/-1;C:SELECT 1;Z:I", .rows = &.{"regrole|regrole[]|4096"} },
    .{ .sql = "CREATE ROLE \"Mixed Case\"", .head = "C:CREATE ROLE;Z:I" },
    .{ .sql = "SELECT '\"Mixed Case\"'::regrole, to_regrole('\"Mixed Case\"')::text, to_regrole('Mixed Case') IS NULL", .head = "T:regrole/4096/4/-1,to_regrole/25/-1/-1,?column?/16/1/-1;C:SELECT 1;Z:I", .rows = &.{"\"Mixed Case\"|\"Mixed Case\"|t"} },
    .{ .sql = "SELECT 'Mixed Case'::regrole", .head = "E:42602:invalid name syntax;Z:I" },
    .{ .sql = "DROP ROLE \"Mixed Case\"", .head = "C:DROP ROLE;Z:I" },
    // aclexplode in the select list: its record, a field or every field.
    .{ .sql = "SELECT (aclexplode(c.relacl)).grantee::regrole, (aclexplode(c.relacl)).privilege_type, (aclexplode(c.relacl)).is_grantable FROM pg_class c WHERE c.relname = 't' ORDER BY 1, 2", .head = "T:grantee/4096/4/-1,privilege_type/25/-1/-1,is_grantable/16/1/-1;C:SELECT 11;Z:I", .rows = &.{
        "-|SELECT|f",
        "ramsql|DELETE|f",
        "ramsql|INSERT|f",
        "ramsql|MAINTAIN|f",
        "ramsql|REFERENCES|f",
        "ramsql|SELECT|f",
        "ramsql|TRIGGER|f",
        "ramsql|TRUNCATE|f",
        "ramsql|UPDATE|f",
        "a1|SELECT|t",
        "a1|UPDATE|t",
    } },
    .{ .sql = "SELECT (aclexplode(acldefault('n', 10))).*", .head = "T:grantor/26/4/-1,grantee/26/4/-1,privilege_type/25/-1/-1,is_grantable/16/1/-1;C:SELECT 2;Z:I", .rows = &.{ "10|10|USAGE|f", "10|10|CREATE|f" } },
    .{ .sql = "SELECT aclexplode(acldefault('n', 10))", .head = "T:aclexplode/2249/-1/-1;C:SELECT 2;Z:I", .rows = &.{ "(10\\,10\\,USAGE\\,f)", "(10\\,10\\,CREATE\\,f)" } },
    .{ .sql = "SELECT (aclexplode(NULL)).*", .head = "T:grantor/26/4/-1,grantee/26/4/-1,privilege_type/25/-1/-1,is_grantable/16/1/-1;C:SELECT 0;Z:I" },
    .{ .sql = "SELECT (aclexplode(acldefault('n', 10))).nosuch", .head = "E:42703:could not identify column \"nosuch\" in record data type;Z:I" },
};

/// information_schema role views (as a1) and REASSIGN OWNED.
const schema_cases = [_]Case{
    .{ .sql = "GRANT g1 TO a1 WITH ADMIN OPTION", .head = "C:GRANT ROLE;Z:I" },
    .{ .sql = "GRANT SELECT ON r TO g1", .head = "C:GRANT;Z:I" },
    .{ .sql = "GRANT UPDATE (y) ON t TO a1 WITH GRANT OPTION", .head = "C:GRANT;Z:I" },
    .{ .sql = "CREATE SEQUENCE s", .head = "C:CREATE SEQUENCE;Z:I" },
    .{ .sql = "GRANT USAGE ON SEQUENCE s TO g1", .head = "C:GRANT;Z:I" },
    .{ .sql = "CREATE FUNCTION f1() RETURNS int LANGUAGE sql AS 'SELECT 1'", .head = "C:CREATE FUNCTION;Z:I" },
    .{ .sql = "REVOKE EXECUTE ON FUNCTION f1() FROM PUBLIC", .head = "C:REVOKE;Z:I" },
    .{ .sql = "GRANT EXECUTE ON FUNCTION f1() TO a1", .head = "C:GRANT;Z:I" },
    .{ .sql = "SET ROLE a1", .head = "C:SET;Z:I" },
    .{ .sql = "SELECT grantee, role_name, is_grantable FROM information_schema.applicable_roles ORDER BY 1, 2", .head = "T:grantee/19/64/-1,role_name/19/64/-1,is_grantable/1043/-1/7;C:SELECT 1;Z:I", .rows = &.{"a1|g1|YES"} },
    .{ .sql = "SELECT grantee, role_name, is_grantable FROM information_schema.administrable_role_authorizations ORDER BY 1, 2", .head = "T:grantee/19/64/-1,role_name/19/64/-1,is_grantable/1043/-1/7;C:SELECT 1;Z:I", .rows = &.{"a1|g1|YES"} },
    .{ .sql = "SELECT grantor, grantee, table_name, privilege_type, is_grantable, with_hierarchy FROM information_schema.role_table_grants WHERE table_schema = 'public' AND grantee <> 'PUBLIC' ORDER BY 2, 3, 4", .head = "T:grantor/19/64/-1,grantee/19/64/-1,table_name/19/64/-1,privilege_type/1043/-1/-1,is_grantable/1043/-1/7,with_hierarchy/1043/-1/7;C:SELECT 3;Z:I", .rows = &.{
        "ramsql|a1|t|SELECT|YES|YES",
        "ramsql|a1|t|UPDATE|YES|NO",
        "ramsql|g1|r|SELECT|NO|YES",
    } },
    .{ .sql = "SELECT grantor, grantee, routine_name, privilege_type, is_grantable FROM information_schema.routine_privileges WHERE routine_schema = 'public' ORDER BY 2, 3", .head = "T:grantor/19/64/-1,grantee/19/64/-1,routine_name/19/64/-1,privilege_type/1043/-1/-1,is_grantable/1043/-1/7;C:SELECT 1;Z:I", .rows = &.{"ramsql|a1|f1|EXECUTE|NO"} },
    .{ .sql = "SELECT grantor, grantee, object_name, object_type, privilege_type, is_grantable FROM information_schema.usage_privileges WHERE object_schema = 'public' ORDER BY 2, 3", .head = "T:grantor/19/64/-1,grantee/19/64/-1,object_name/19/64/-1,object_type/1043/-1/-1,privilege_type/1043/-1/-1,is_grantable/1043/-1/7;C:SELECT 1;Z:I", .rows = &.{"ramsql|g1|s|SEQUENCE|USAGE|NO"} },
    .{ .sql = "REASSIGN OWNED BY r1 TO a1", .head = "E:42501:permission denied to reassign objects;Z:I" },
    .{ .sql = "RESET ROLE", .head = "C:RESET;Z:I" },
    .{ .sql = "CREATE ROLE o1", .head = ok_role },
    .{ .sql = "CREATE ROLE o2", .head = ok_role },
    .{ .sql = "CREATE TABLE ot (x int)", .head = "C:CREATE TABLE;Z:I" },
    .{ .sql = "ALTER TABLE ot OWNER TO o1", .head = "C:ALTER TABLE;Z:I" },
    .{ .sql = "CREATE SCHEMA os AUTHORIZATION o1", .head = "C:CREATE SCHEMA;Z:I" },
    .{ .sql = "REASSIGN OWNED BY o1 TO o2", .head = "C:REASSIGN OWNED;Z:I" },
    .{ .sql = "SELECT pg_get_userbyid(relowner) FROM pg_class WHERE relname = 'ot'", .head = "T:pg_get_userbyid/19/64/-1;C:SELECT 1;Z:I", .rows = &.{"o2"} },
    .{ .sql = "SELECT pg_get_userbyid(nspowner) FROM pg_namespace WHERE nspname = 'os'", .head = "T:pg_get_userbyid/19/64/-1;C:SELECT 1;Z:I", .rows = &.{"o2"} },
    .{ .sql = "REASSIGN OWNED BY nosuch TO o2", .head = "E:42704:role \"nosuch\" does not exist;Z:I" },
    .{ .sql = "REASSIGN OWNED BY o1 TO nosuch", .head = "E:42704:role \"nosuch\" does not exist;Z:I" },
};

/// Role settings applied at a1's login (bindAuthenticatedRole, then
/// finalizePostgresLogin): role-specific over ALL, the database-specific
/// entry included; a startup parameter (TimeZone) wins.
const login_checks = [_][2][]const u8{
    .{ "SELECT current_user::text", "a1" },
    .{ "SHOW work_mem", "8MB" },
    .{ "SHOW statement_timeout", "5s" },
    .{ "SHOW lock_timeout", "7s" },
    .{ "SHOW TimeZone", "UTC" },
    .{ "SELECT current_setting('search_path')", "\"$user\", public" },
};
var login_result: DB.Result = .{};

fn databaseRow(_: ?*const anyopaque, index: usize) ?sql.DatabaseCatalogRow {
    if (index != 0) return null;
    return .{ .oid = 16300, .owner = 10, .name = "w6_roles_auth" };
}
const database_catalog: sql.DatabaseCatalogProvider = .{ .capacity = 1, .row = &databaseRow, .use_session_database_name = true };

/// Deterministic salts (the first role password gets 01..10).
var entropy_counter: u8 = 0;
fn entropy(out: []u8) bool {
    for (out) |*b| {
        entropy_counter +%= 1;
        b.* = entropy_counter;
    }
    return true;
}

var password_a: [DB.role_password_bytes]u8 = undefined;
var password_b: [DB.role_password_bytes]u8 = undefined;

fn sameLogin(a: ?DB.RoleLogin, b: ?DB.RoleLogin) bool {
    if (a == null or b == null) return a == null and b == null;
    const x = a.?;
    const y = b.?;
    if (x.oid != y.oid or x.can_login != y.can_login or x.superuser != y.superuser or x.connection_limit != y.connection_limit) return false;
    if ((x.valid_until == null) != (y.valid_until == null)) return false;
    if (x.valid_until != null and x.valid_until.? != y.valid_until.?) return false;
    if ((x.password == null) != (y.password == null)) return false;
    return x.password == null or std.mem.eql(u8, x.password.?, y.password.?);
}

pub fn main() !void {
    store = .{ .encode_buffer = &encode };
    store.commit_fn = persist;
    store.entropy = &entropy;
    store.database.setDatabaseCatalog(database_catalog);
    replica = .{};
    replica.setDatabaseCatalog(database_catalog);
    conn = .{ .store = &store, .id = 1 };
    wire = .{};
    try startup(&wire, &conn, "ramsql");

    const db = &store.database;
    const generation_start = db.roleAuthGeneration();
    try expectAll(&password_cases);
    try check(db.roleAuthGeneration() != generation_start);

    // The login API: rolpassword, rolcanlogin, rolconnlimit, rolvaliduntil.
    const r1 = db.roleLogin("r1", &password_a) orelse return error.MissingRole;
    try check(r1.can_login and !r1.superuser and r1.connection_limit == 3);
    // 2030-01-01 00:00:00 UTC in PostgreSQL microseconds.
    try check(r1.valid_until.? == 946_771_200_000_000);
    // expiredAt takes Unix microseconds (2030-01-01 = 1_893_456_000_000_000).
    try check(!r1.expiredAt(1_893_456_000_000_000) and r1.expiredAt(1_893_456_000_000_001));
    try check(std.mem.startsWith(u8, r1.password.?, "SCRAM-SHA-256$4096:"));
    try check(DB.rolePasswordMatches(r1.password.?, "r1", "secret1"));
    try check(!DB.rolePasswordMatches(r1.password.?, "r1", "secret2"));
    const r2 = db.roleLogin("r2", &password_b) orelse return error.MissingRole;
    try check(!r2.can_login and DB.rolePasswordMatches(r2.password.?, "r2", "secret1"));
    const r4 = db.roleLogin("r4", &password_b) orelse return error.MissingRole;
    try check(std.mem.startsWith(u8, r4.password.?, "md5") and DB.rolePasswordMatches(r4.password.?, "r4", "pw"));
    try check(!DB.rolePasswordMatches(r4.password.?, "r4", "pw2"));
    const r5 = db.roleLogin("r5", &password_b) orelse return error.MissingRole;
    try check(r5.password == null and r5.connection_limit == -1);
    const a1 = db.roleLogin("a1", &password_b) orelse return error.MissingRole;
    try check(a1.can_login and a1.valid_until == null and DB.rolePasswordMatches(a1.password.?, "a1", "mine"));
    const infinite = (db.roleLogin("r3b", &password_b) orelse return error.MissingRole);
    try check(infinite.password == null);
    try check(db.roleLogin("nosuch", &password_b) == null);
    const bootstrap = db.roleLogin("ramsql", &password_b) orelse return error.MissingRole;
    try check(bootstrap.superuser and bootstrap.can_login and bootstrap.password == null);
    // A verifier that does not fit the caller's buffer is left out.
    var tiny: [8]u8 = undefined;
    try check((db.roleLogin("r1", &tiny) orelse return error.MissingRole).password == null);

    var generation = db.roleAuthGeneration();
    try expectAll(&setting_cases);
    try check(db.roleAuthGeneration() != generation);
    generation = db.roleAuthGeneration();
    try expectAll(&view_cases);
    try check(db.roleAuthGeneration() == generation);

    // The settings a login applies, highest precedence first.
    const wanted = [_][2][]const u8{ .{ "statement_timeout", "5s" }, .{ "work_mem", "8MB" }, .{ "TimeZone", "Asia/Tokyo" }, .{ "lock_timeout", "7s" } };
    for (wanted, 0..) |pair, index| {
        const setting = db.roleSettingAt(a1.oid, index) orelse return error.MissingSetting;
        try check(std.mem.eql(u8, setting.name, pair[0]) and std.mem.eql(u8, setting.value, pair[1]));
    }
    try check(db.roleSettingAt(a1.oid, wanted.len) == null);

    try expectAll(&inquiry_cases);
    try expectAll(&schema_cases);

    // a1 logs in on a second connection.
    conn2 = .{ .store = &store, .id = 2 };
    try conn2.startupParameter("database", "w6_roles_auth");
    try conn2.startupParameter("TimeZone", "UTC");
    try conn2.bindAuthenticatedRole("a1");
    conn2.finalizePostgresLogin();
    for (login_checks) |pair| {
        try conn2.execute(pair[0], &login_result);
        const ok = login_result.row_count == 1 and login_result.row(0)[0] == .text and
            std.mem.eql(u8, login_result.row(0)[0].text.slice(), pair[1]);
        if (!ok) std.debug.print("{s}: want {s}\n", .{ pair[0], pair[1] });
        try check(ok);
    }

    // The replica rebuilt from the change records gives the same facts.
    for ([_][]const u8{ "r1", "r2", "r3b", "r4", "r5", "a1", "g1", "o1", "o2", "nosuch" }) |name| {
        try check(sameLogin(db.roleLogin(name, &password_a), replica.roleLogin(name, &password_b)));
    }
    for (0..wanted.len + 1) |index| {
        const primary = db.roleSettingAt(a1.oid, index);
        const copy = replica.roleSettingAt(a1.oid, index);
        try check((primary == null) == (copy == null));
        if (primary) |setting| try check(std.mem.eql(u8, setting.name, copy.?.name) and std.mem.eql(u8, setting.value, copy.?.value));
    }
    try check(records_applied != 0);
    std.debug.print("roles-auth contract: {d} assertions, {d} change records replayed\n", .{ assertions, records_applied });
}
