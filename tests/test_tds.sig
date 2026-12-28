//! Executable TDS contracts with fragmented packets, typed rows and malformed input.
//! Sessions, databases, stores, read contexts and packets (up to 2 MiB
//! each) live in per-declaration static storage
//! (`&struct { var static_fixture: T = undefined; }.static_fixture`), so
//! the contract runs on a 4 MiB stack like RAMSQL's threads (CI gate).
const std = @import("std");
const sql = @import("sql");
const tds = @import("tds");
const scram = @import("scram");
const db_store = @import("db_store");
// Batches are T-SQL (core/sql/tsql.sig): room for its `sys` schema and views,
// as in test_tsql_dialect.sig.
const Raw = sql.Database(.{
    .tables = 16, .columns = 16, .rows_per_table = 32, .versions_per_table = 128, .text_bytes = 512, .integer_bits = 32, .nulls_first_ascending = true,
    .name_bytes = 63, .expr_nodes = 16384, .relations = 48, .projection_columns = 64, .result_rows = 16, .work_rows = 4096, .sequences = 40,
    .catalog_objects = 128, .schemas = 8, .object_text_bytes = 2048, .expansion_bytes = 65536, .subqueries = 128, .ctes = 32, .expr_depth = 128,
});
const Store = db_store.Store(Raw);
const DB = Store.Connection;
const Session = tds.Session(DB);
var assertions: usize = 0;
var fuzz_inputs: usize = 0;
var output: [Session.responseCapacity()]u8 = undefined;
var flattened: [Session.responseCapacity()]u8 = undefined;
var request: [4096]u8 = undefined;
var store: Store = undefined;
var plain_result: Raw.Result = undefined;

fn clock() ?i64 {
    // 2026-12-28 10:20:30.123456 in PostgreSQL's epoch.
    return 851768430123456;
}

/// An empty store, whose image is not in the program (mem_init.sig).
fn fresh() void {
    Raw.mem_init.initInPlace(Store, &store);
    store.wall_clock = &clock;
}

/// The result of a statement that goes past the wire.
fn pgResult() *Raw.Result {
    plain_result.initInPlace();
    return &plain_result;
}

fn exists(name: []const u8) bool {
    return store.database.tsqlTable(null, null, name) != null;
}

fn check(value: bool) !void {
    assertions += 1;
    if (!value) {
        std.debug.print("TDS assertion {d} failed\n", .{assertions});
        return error.TdsContractFailed;
    }
}

fn same(a: []const u8, b: []const u8) !void {
    try check(std.mem.eql(u8, a, b));
}

fn number(target: []u8, value: u64) void {
    for (target, 0..) |*byte, index| byte.* = @truncate(value >> @intCast(index * 8));
}

fn packet(kind: u8, status: u8, id: u8, payload: []const u8) []const u8 {
    request[0] = kind;
    request[1] = status;
    request[2] = @intCast((payload.len + 8) >> 8);
    request[3] = @truncate(payload.len + 8);
    request[4] = 0;
    request[5] = 0;
    request[6] = id;
    request[7] = 0;
    @memcpy(request[8..][0..payload.len], payload);
    return request[0 .. payload.len + 8];
}

fn flatten(reply: tds.Reply) ![]const u8 {
    var position: usize = 0;
    var written: usize = 0;
    var id: u8 = 1;
    while (position < reply.written) {
        try check(reply.written - position >= 8);
        const header = output[position..][0..8];
        const length: usize = @as(usize, header[2]) * 256 + header[3];
        try check(length >= 8 and length <= reply.written - position and length <= 4096 and header[0] == 4 and header[6] == id);
        id +%= 1;
        try check(header[1] == (if (position + length == reply.written) @as(u8, 1) else 0));
        @memcpy(flattened[written..][0 .. length - 8], output[position + 8 ..][0 .. length - 8]);
        written += length - 8;
        position += length;
    }
    return flattened[0..written];
}

const prelogin = [_]u8{ 0, 0, 11, 0, 6, 1, 0, 17, 0, 1, 0xff, 16, 0, 0, 0, 0, 0, 2 };

fn login(buffer: []u8, password_chars: usize, database: []const u8) []const u8 {
    const length = 94 + database.len * 2 + password_chars * 2;
    @memset(buffer[0..length], 0);
    number(buffer[0..4], length);
    number(buffer[4..8], 0x74000004);
    number(buffer[8..12], 512);
    inline for (.{ 36, 40, 44, 48, 52, 60, 64, 68, 82, 86 }) |offset| number(buffer[offset..][0..2], 94);
    number(buffer[68..70], 94);
    number(buffer[70..72], database.len);
    for (database, 0..) |byte, index| buffer[94 + index * 2] = byte;
    number(buffer[44..46], 94 + database.len * 2);
    number(buffer[46..48], password_chars);
    return buffer[0..length];
}

/// LOGIN7 for "ramsql" with a requested packet size and, when given, a
/// FeatureExt block (fExtension, ibExtension -> DWORD offset -> features).
fn loginWithFeatures(buffer: []u8, packet_size: u32, features: []const u8) []const u8 {
    var length = login(buffer, 0, "ramsql").len;
    number(buffer[8..12], packet_size);
    if (features.len != 0) {
        buffer[27] |= 0x10;
        number(buffer[56..58], length);
        number(buffer[58..60], 4);
        number(buffer[length..][0..4], length + 4);
        @memcpy(buffer[length + 4 ..][0..features.len], features);
        length += 4 + features.len;
        number(buffer[0..4], length);
    }
    return buffer[0..length];
}

fn loginWith(session: *Session, db: *DB, packet_size: u32, features: []const u8) ![]const u8 {
    session.initInPlace();
    try check(try session.begin(&output) == 0);
    _ = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    var buffer: [256]u8 = undefined;
    return flatten(try session.handle(db, packet(0x10, 1, 1, loginWithFeatures(&buffer, packet_size, features)), &output));
}

/// Microsoft's drivers set fExtension for UTF-8 and other features and may
/// ask for any packet size: features are acknowledged as off, FEDAUTH is a
/// refused federated login, and sizes are clamped and reported (ENVCHANGE 4).
fn loginExtensionsAndPacketSize() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    const utf8 = [_]u8{ 0x0a, 1, 0, 0, 0, 1, 0x01, 0, 0, 0, 0, 0xff }; // UTF8_SUPPORT, SESSIONRECOVERY (empty)
    const accepted = try loginWith(session, db, 0, &utf8);
    try check(accepted[0] == 0xad and session.packet_size == 4096);
    // FEATUREEXTACK: UTF8_SUPPORT on, nothing about SESSIONRECOVERY.
    try same(accepted[accepted.len - 21 ..][0..9], &.{ 0xae, 0x0a, 1, 0, 0, 0, 1, 0xff, 0xfd });
    // ENVCHANGE 4: new "4096", old "0".
    const envchange = [_]u8{ 0xe3, 13, 0, 4, 4, '4', 0, '0', 0, '9', 0, '6', 0, 1, '0', 0 };
    try check(std.mem.indexOf(u8, accepted, &envchange) != null);
    try check(session.state == .ready);
    _ = try loginWith(session, db, 100, &.{});
    try check(session.packet_size == 512 and session.state == .ready);
    const large = try loginWith(session, db, 100000, &.{});
    try check(session.packet_size == 32767 and large[large.len - 13] == 0xfd and large[large.len - 15] != 0xae);
    const fedauth = [_]u8{ 0x02, 2, 0, 0, 0, 0x02, 0x00, 0xff };
    const refused = try loginWith(session, db, 4096, &fedauth);
    try check(refused[0] == 0xaa and session.state != .ready);
    // A FeatureExt block that runs past the packet, or has no terminator, is malformed.
    for ([_][]const u8{ &.{ 0x0a, 9, 0, 0, 0, 1 }, &.{ 0x0a, 1, 0, 0, 0, 1 }, &.{0x0a} }) |bad| {
        if (loginWith(session, db, 4096, bad)) |_| try check(false) else |err| try check(err == error.MalformedPacket);
    }
}

fn connect(session: anytype, db: anytype) !void {
    try check(try session.begin(&output) == 0);
    const pre = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    const prebody = try flatten(pre);
    try check(!pre.close and prebody.len == 24 and prebody[22] == 2 and prebody[23] == 0);
    var buffer: [256]u8 = undefined;
    const reply = try session.handle(db, packet(0x10, 1, 1, login(&buffer, 0, "ramsql")), &output);
    const body = try flatten(reply);
    try check(!reply.close and body[0] == 0xad and body[1] == 22 and body[4] == 0x74);
    try check(body[25] == 0xe3 and body[body.len - 13] == 0xfd);
}

fn headers(target: []u8) void {
    @memset(target[0..22], 0);
    number(target[0..4], 22);
    number(target[4..8], 18);
    number(target[8..10], 2);
    number(target[18..22], 1);
}

fn batch(buffer: []u8, query: []const u8) ![]const u8 {
    headers(buffer);
    var units: [1024]u16 = undefined;
    const count = try std.unicode.utf8ToUtf16Le(&units, query);
    for (units[0..count], 0..) |unit, index| number(buffer[22 + index * 2 ..][0..2], unit);
    return buffer[0 .. 22 + count * 2];
}

fn execute(session: *Session, db: *DB, query: []const u8) ![]const u8 {
    var buffer: [2048]u8 = undefined;
    return flatten(try session.handle(db, packet(1, 1, 2, try batch(&buffer, query)), &output));
}

fn session_handle_batch(session: *Session, db: *DB, buffer: *[2048]u8, query: []const u8) !tds.Reply {
    return session.handle(db, packet(1, 1, 2, try batch(buffer, query)), &output);
}

const Reader = struct {
    source: []const u8,
    pos: usize = 0,
    fn take(self: *Reader, count: usize) ![]const u8 {
        try check(count <= self.source.len - self.pos);
        const bytes = self.source[self.pos..][0..count];
        self.pos += count;
        return bytes;
    }
    fn numeric(self: *Reader, count: usize) !u64 {
        const bytes = try self.take(count);
        var value: u64 = 0;
        for (bytes, 0..) |byte, index| value |= @as(u64, byte) << @intCast(index * 8);
        return value;
    }
};

/// `flags`: fNullable; a plain result set adds "updatability unknown" (8).
fn readColumn(reader: *Reader, flags: u16, kind: u8, size: ?u8, name: []const u8) !void {
    try check(try reader.numeric(4) == 0 and try reader.numeric(2) == (flags | 8));
    try check(try reader.numeric(1) == kind);
    if (size) |length| try check(try reader.numeric(1) == length);
    try check(try reader.numeric(1) == name.len);
    for (name) |byte| try check(try reader.numeric(2) == byte);
}

fn loginAndFragmentation() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    const pre = packet(0x12, 1, 1, &prelogin);
    for (0..pre.len) |cut| {
        const reply = try session.handle(db, pre[0..cut], &output);
        try check(reply.consumed == 0 and reply.written == 0);
    }
    session.initInPlace();
    try connect(session, db);
    var buffer: [2048]u8 = undefined;
    const source = try batch(&buffer, "CREATE TABLE fragmented (id INTEGER)");
    const split = 31; // deliberately split a UTF-16 code unit across packets
    // Both packets have one number, as FreeTDS sends them.
    // SqlClient sets 0x04 in the first one.
    const first = try session.handle(db, packet(1, 4, 40, source[0..split]), &output);
    try check(first.consumed == split + 8 and first.written == 0 and !exists("fragmented"));
    const last = try session.handle(db, packet(1, 1, 40, source[split..]), &output);
    const body = try flatten(last);
    try check(body[0] == 0xfd and exists("fragmented"));
    const attention = try session.handle(db, packet(6, 1, 42, &.{}), &output);
    const cancelled = try flatten(attention);
    try check(cancelled[0] == 0xfd and cancelled[1] == 0x20);
}

fn typedRowsAndErrors() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    const created = try execute(session, db, "CREATE TABLE data (id BIGINT PRIMARY KEY, name NVARCHAR(MAX), active BIT, note NVARCHAR(MAX))");
    try check(created[0] == 0xfd and created[1] == 0);
    const inserted = try execute(session, db, "INSERT INTO data VALUES (-9223372036854775808, N'עברית😀', 1, NULL)");
    try check(inserted[0] == 0xfd and inserted[5] == 1);
    const selected = try execute(session, db, "SELECT * FROM data");
    var reader: Reader = .{ .source = selected };
    try check(try reader.numeric(1) == 0x81 and try reader.numeric(2) == 4);
    // The primary key is NOT NULL; the other columns are nullable.
    for ([_]u8{ 0x26, 0xe7, 0x68, 0xe7 }, 0..) |kind, index| {
        try check(try reader.numeric(4) == 0 and try reader.numeric(2) == (@as(u64, @intFromBool(index != 0)) | 8));
        try check(try reader.numeric(1) == kind);
        _ = try reader.take(if (kind == 0xe7) 7 else 1);
        const name_len: usize = @intCast(try reader.numeric(1));
        _ = try reader.take(name_len * 2);
    }
    try check(try reader.numeric(1) == 0xd1);
    try check(try reader.numeric(1) == 8 and try reader.numeric(8) == 0x8000000000000000);
    // NVARCHAR(MAX): the length, one chunk with its own, the terminator.
    const text_bytes: usize = @intCast(try reader.numeric(8));
    try check(try reader.numeric(4) == text_bytes);
    var units: [32]u16 = undefined;
    const count = try std.unicode.utf8ToUtf16Le(&units, "עברית😀");
    try check(text_bytes == count * 2);
    for (units[0..count]) |unit| try check(try reader.numeric(2) == unit);
    try check(try reader.numeric(4) == 0);
    try check(try reader.numeric(1) == 1 and try reader.numeric(1) == 1 and try reader.numeric(8) == 0xffffffffffffffff);
    try check(try reader.numeric(1) == 0xfd and try reader.numeric(2) == 0x10);
    _ = try reader.take(2);
    try check(try reader.numeric(8) == 1 and reader.pos == selected.len);
    const duplicate = try execute(session, db, "INSERT INTO data VALUES (-9223372036854775808, 'dup', 0, NULL)");
    try check(duplicate[0] == 0xaa and duplicate[3] == 0x43 and duplicate[4] == 0x0a); // 2627
    const absent = try execute(session, db, "SELECT * FROM absent");
    try check(absent[0] == 0xaa and absent[3] == 208);
    const rpc = try session.handle(db, packet(3, 1, 3, &.{}), &output);
    try check((try flatten(rpc))[0] == 0xaa);
    const empty = try execute(session, db, "SELECT * FROM data WHERE id = 7");
    try check(empty[0] == 0x81 and session.result.row_count == 0 and session.result.column_types[0] == .integer);
}

fn outputFragmentation() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    _ = try execute(session, db, "CREATE TABLE many (a NVARCHAR(64), b NVARCHAR(64), c NVARCHAR(64), d NVARCHAR(64))");
    const value = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZab";
    var source: [1024]u8 = undefined;
    const statement = try std.fmt.bufPrint(&source, "INSERT INTO many VALUES ('{s}', '{s}', '{s}', '{s}')", .{ value, value, value, value });
    for (0..4) |_| _ = try execute(session, db, statement);
    const selected = try execute(session, db, "SELECT * FROM many");
    try check(selected.len > 2048 and output[1] == 0); // multiple 512-byte packets
    var position: usize = 0;
    var packets: usize = 0;
    while (true) {
        const length: usize = @as(usize, output[position + 2]) * 256 + output[position + 3];
        try check(length <= 512);
        packets += 1;
        if (output[position + 1] == 1) break;
        position += length;
    }
    try check(packets >= 5);
}

fn dateResults() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    const payload = try execute(session, db,
        "SELECT CAST('0001-01-01' AS DATE) AS lo, CAST('2000-01-01' AS DATE) AS epoch, CAST('9999-12-31' AS DATE) AS hi, CAST(NULL AS DATE) AS empty");
    var reader: Reader = .{ .source = payload };
    try check(try reader.numeric(1) == 0x81 and try reader.numeric(2) == 4);
    for ([_][]const u8{ "lo", "epoch", "hi", "empty" }) |name| {
        _ = try reader.take(6);
        try check(try reader.numeric(1) == 0x28);
        try check(try reader.numeric(1) == name.len);
        for (name) |byte| try check(try reader.numeric(2) == byte);
    }
    try check(try reader.numeric(1) == 0xd1);
    for ([_]u32{ 0, 730119, 3652058 }) |date| {
        try check(try reader.numeric(1) == 3);
        try check(try reader.numeric(3) == date);
    }
    try check(try reader.numeric(1) == 0 and try reader.numeric(1) == 0xfd);
    // Values DATE cannot hold: the row's error follows the metadata.
    for ([_][]const u8{ "SELECT CAST('infinity' AS DATE)", "SELECT CAST('10000-01-01' AS DATE)" }) |statement| {
        const failed = try execute(session, db, statement);
        try check(failed[0] == 0x81 and std.mem.indexOfScalar(u8, failed, 0xd1) == null);
        try check(failed[failed.len - 13] == 0xfd and failed[failed.len - 12] == 2);
    }
    try check((try execute(session, db, "SELECT CAST('2024-02-29' AS DATE)"))[0] == 0x81);

    const old = &struct { var static_fixture: Session = undefined; }.static_fixture;
    old.initInPlace();
    const old_db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    old_db.initInPlace(&store, 2);
    _ = try old.handle(old_db, packet(0x12, 1, 0, &prelogin), &output);
    var buffer: [256]u8 = undefined;
    const login_packet = login(&buffer, 0, "ramsql");
    number(buffer[4..8], 0x72090002);
    try check(!(try old.handle(old_db, packet(0x10, 1, 1, login_packet), &output)).close);
    const legacy = try execute(old, old_db, "SELECT CAST('2000-01-01' AS DATE) AS epoch");
    try check(legacy[0] == 0x81 and legacy[9] == 0xe7);
    var date_text: [20]u8 = @splat(0);
    for ("2000-01-01", 0..) |byte, index| date_text[index * 2] = byte;
    try check(std.mem.indexOf(u8, legacy, &date_text) != null);
}

fn nativeIdentifiersAndTop() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    var literal: Reader = .{ .source = try execute(session, db, "SELECT 1 AS [value]") };
    try check(try literal.numeric(1) == 0x81 and try literal.numeric(2) == 1);
    try readColumn(&literal, 0, 0x38, null, "value");
    try check(try literal.numeric(1) == 0xd1 and try literal.numeric(4) == 1 and try literal.numeric(1) == 0xfd);
    try same(session.result.column_names[0].slice(), "value");
    try check(session.result.row(0)[0].integer == 1);
    try check((try execute(session, db, "CREATE TABLE [a]]b] ([x]]y] INT PRIMARY KEY, priority INT)"))[0] == 0xfd);
    try check((try execute(session, db, "INSERT INTO [a]]b] VALUES (3,7),(1,7),(4,NULL),(2,7)"))[0] == 0xfd);
    var top: Reader = .{ .source = try execute(session, db, "SELECT TOP(2) [a]]b].[x]]y] AS [x]]z] FROM [a]]b] ORDER BY [x]]y]") };
    try check(try top.numeric(1) == 0x81 and try top.numeric(2) == 1);
    try readColumn(&top, 0, 0x38, null, "x]z");
    try check(try top.numeric(1) == 0xd1 and try top.numeric(4) == 1);
    try check(try top.numeric(1) == 0xd1 and try top.numeric(4) == 2 and try top.numeric(1) == 0xfd);
    try check(session.result.row_count == 2 and session.result.row(0)[0].integer == 1 and session.result.row(1)[0].integer == 2);
    try same(session.result.column_names[0].slice(), "x]z");
    var empty: Reader = .{ .source = try execute(session, db, "SELECT TOP 0 [x]]y] FROM [a]]b]") };
    try check(try empty.numeric(1) == 0x81 and try empty.numeric(2) == 1);
    try readColumn(&empty, 0, 0x38, null, "x]y");
    try check(try empty.numeric(1) == 0xfd);
    try check(session.result.row_count == 0);
    try check((try execute(session, db, "SELECT TOP 1 [x]]y] FROM [a]]b] ORDER BY priority ASC"))[0] == 0x81);
    try check(session.result.row_count == 1 and session.result.row(0)[0].integer == 4);
    try check((try execute(session, db, "SELECT TOP (2) WITH TIES priority FROM [a]]b] ORDER BY priority DESC"))[0] == 0x81);
    try check(session.result.row_count == 3);
    for (0..3) |row_index| try check(session.result.row(row_index)[0].integer == 7);
    try check((try execute(session, db, "SELECT TOP 1 2 UNION ALL SELECT TOP 1 1 ORDER BY 1"))[0] == 0x81);
    try check(session.result.row_count == 2 and session.result.row(0)[0].integer == 1 and session.result.row(1)[0].integer == 2);
    const negative = try execute(session, db, "SELECT TOP (-1) 1");
    try check(negative[0] == 0xaa);
    var reader: Reader = .{ .source = negative, .pos = 3 };
    try check(try reader.numeric(4) == 1014);
    for ([_][]const u8{
        "SELECT TOP (1) WITH TIES 1", "SELECT TOP (1) 1 LIMIT 1",
        "SELECT TOP (1) 1 ORDER BY 1 OFFSET 1 ROWS", "SELECT 1 AS [unterminated",
    }) |statement| try check((try execute(session, db, statement))[0] == 0xaa);
    try check((try execute(session, db, "SELECT TOP (1) PERCENT 1"))[0] == 0x81 and session.result.row_count == 1);
    try check((try execute(session, db, "CREATE VIEW scoped_view AS SELECT TOP (1) [x]]y] AS [x] FROM [a]]b] ORDER BY [x]]y] DESC"))[0] == 0xfd);
    try check((try execute(session, db, "SELECT [x] FROM scoped_view"))[0] == 0x81);
    try check(session.result.row_count == 1 and session.result.row(0)[0].integer == 4);
    const other = &struct { var static_fixture: DB = undefined; }.static_fixture;
    other.initInPlace(&store, 2);
    const result = pgResult();
    if (other.execute("SELECT 1 AS [value]", result)) |_| return error.TdsContractFailed else |err| try check(err == error.Syntax);
    try other.execute("SELECT (ARRAY[1,2])[1]", result);
    try check(result.row(0)[0].integer == 1);
}

fn nativeDateAddAndIsNull() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    var metadata: Reader = .{ .source = try execute(session, db, "SELECT ISNULL(NULL,2), DATEADD(day,1,CAST('2025-01-01' AS date))") };
    try check(try metadata.numeric(1) == 0x81 and try metadata.numeric(2) == 2);
    try readColumn(&metadata, 0, 0x38, null, "");
    try readColumn(&metadata, 1, 0x28, null, "");
    try check(try metadata.numeric(1) == 0xd1 and try metadata.numeric(4) == 2);
    try check(try metadata.numeric(1) == 3 and try metadata.numeric(3) == 739252 and try metadata.numeric(1) == 0xfd);
    try check(session.result.column_types[0] == .integer32 and session.result.column_types[1] == .date);
    try check(session.result.row(0)[0].integer == 2 and session.result.row(0)[1].date == 9133);
    var aliases: Reader = .{ .source = try execute(session, db, "SELECT ISNULL(CAST(NULL AS INT),NULL) AS [value],DATEADD(day,0,CAST(NULL AS DATE)) AS [day]") };
    try check(try aliases.numeric(1) == 0x81 and try aliases.numeric(2) == 2);
    try readColumn(&aliases, 1, 0x26, 4, "value");
    try readColumn(&aliases, 1, 0x28, null, "day");
    try check(try aliases.numeric(1) == 0xd1 and try aliases.numeric(1) == 0 and try aliases.numeric(1) == 0);
    for ([_][]const u8{
        "DATEADD(week,-1,CAST('2025-01-05' AS DATE))=CAST('2024-12-29' AS DATE)",
        "DATEADD(month,1,CAST('2024-01-31' AS DATE))=CAST('2024-02-29' AS DATE)",
        "DATEADD(qq,1,CAST('2024-01-31' AS DATE))=CAST('2024-04-30' AS DATE)",
        "DATEADD(year,1,CAST('2024-02-29' AS DATE))=CAST('2025-02-28' AS DATE)",
        "DATEADD(day,0,CAST('9999-12-31' AS DATE))=CAST('9999-12-31' AS DATE)",
        "DATEADD(day,NULL,CAST('2024-02-29' AS DATE)) IS NULL",
        "DATEADD(day,0,CAST(NULL AS DATE)) IS NULL",
        "ISNULL(CAST(NULL AS INT),NULL) IS NULL",
        "ISNULL(CAST(NULL AS BIGINT),2147483648)=2147483648",
    }) |expression| {
        var statement: [160]u8 = undefined;
        const query = try std.fmt.bufPrint(&statement, "SELECT CASE WHEN {s} THEN 1 ELSE 0 END", .{expression});
        try check((try execute(session, db, query))[0] == 0x81);
        try check(session.result.row(0)[0].integer == 1);
    }
    const date_overflow = try execute(session, db, "SELECT DATEADD(day,-1,CAST('0001-01-01' AS DATE))");
    try check(date_overflow[0] == 0xaa);
    var date_error: Reader = .{ .source = date_overflow, .pos = 3 };
    try check(try date_error.numeric(4) == 517);
    const integer_overflow = try execute(session, db, "SELECT DATEADD(day,2147483648,CAST('2025-01-01' AS DATE))");
    try check(integer_overflow[0] == 0xaa);
    var integer_error: Reader = .{ .source = integer_overflow, .pos = 3 };
    try check(try integer_error.numeric(4) == 8115);
    try check((try execute(session, db, "SELECT DATEADD(second,1,CAST('2025-01-01' AS DATE))"))[0] == 0xaa);
    // A string is a DATETIME there.
    var datetime: Reader = .{ .source = try execute(session, db, "SELECT DATEADD(day,1,'2025-01-01') AS d") };
    try check(try datetime.numeric(1) == 0x81 and session.result.row_count == 1);
    try check((try execute(session, db, "CREATE VIEW scoped_view AS SELECT DATEADD(day,1,CAST('2025-01-01' AS DATE)) AS d, ISNULL(NULL,1) AS n"))[0] == 0xfd);
    try check((try execute(session, db, "SELECT d, n FROM scoped_view"))[0] == 0x81);
    try check(session.result.row(0)[0].date == 9133 and session.result.row(0)[1].integer == 1);
}

fn nativeIntNullability() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    var signed: Reader = .{ .source = try execute(session, db, "SELECT -9 AS lo,+7 AS hi") };
    try check(try signed.numeric(1) == 0x81 and try signed.numeric(2) == 2);
    try readColumn(&signed, 0, 0x38, null, "lo");
    try readColumn(&signed, 0, 0x38, null, "hi");
    try check(try signed.numeric(1) == 0xd1 and try signed.numeric(4) == 0xfffffff7 and try signed.numeric(4) == 7);
    const created = try execute(session, db, "CREATE TABLE int_meta(id INT PRIMARY KEY,optional INT,must INT NOT NULL)");
    try check(created[0] == 0xfd and created[1] == 0);
    const inserted = try execute(session, db, "INSERT INTO int_meta VALUES(-1,NULL,8),(2,6,9)");
    try check(inserted[0] == 0xfd and inserted[1] == 0x10 and inserted[5] == 2);
    var mixed: Reader = .{ .source = try execute(session, db, "SELECT TOP (2) id,optional,must FROM int_meta ORDER BY id") };
    try check(try mixed.numeric(1) == 0x81 and try mixed.numeric(2) == 3);
    try readColumn(&mixed, 0, 0x38, null, "id");
    try readColumn(&mixed, 1, 0x26, 4, "optional");
    try readColumn(&mixed, 0, 0x38, null, "must");
    try check(try mixed.numeric(1) == 0xd1 and try mixed.numeric(4) == 0xffffffff);
    try check(try mixed.numeric(1) == 0 and try mixed.numeric(4) == 8);
    try check(try mixed.numeric(1) == 0xd1 and try mixed.numeric(4) == 2);
    try check(try mixed.numeric(1) == 4 and try mixed.numeric(4) == 6 and try mixed.numeric(4) == 9);
    var outer_join: Reader = .{ .source = try execute(session, db,
        "SELECT TOP (1) a.id,b.id AS absent FROM int_meta a LEFT JOIN int_meta b ON a.id=b.id+100 ORDER BY a.id") };
    try check(try outer_join.numeric(1) == 0x81 and try outer_join.numeric(2) == 2);
    try readColumn(&outer_join, 0, 0x38, null, "id");
    try readColumn(&outer_join, 1, 0x26, 4, "absent");
    try check(try outer_join.numeric(1) == 0xd1 and try outer_join.numeric(4) == 0xffffffff);
    try check(try outer_join.numeric(1) == 0 and try outer_join.numeric(1) == 0xfd);
}

fn nativeApply() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    _ = try execute(session, db, "CREATE TABLE apply_left(id INT PRIMARY KEY)");
    _ = try execute(session, db, "INSERT INTO apply_left VALUES(1),(3)");
    _ = try execute(session, db, "CREATE TABLE apply_right(id INT PRIMARY KEY)");
    _ = try execute(session, db, "INSERT INTO apply_right VALUES(1),(2)");

    const statement = "SELECT a.id,x.v FROM apply_left a CROSS APPLY(SELECT a.id+1 AS v)x";
    var cross: Reader = .{ .source = try execute(session, db, statement) };
    try check(try cross.numeric(1) == 0x81 and try cross.numeric(2) == 2);
    try readColumn(&cross, 0, 0x38, null, "id");
    try readColumn(&cross, 1, 0x26, 4, "v");
    try check(try cross.numeric(1) == 0xd1 and try cross.numeric(4) == 1);
    try check(try cross.numeric(1) == 4 and try cross.numeric(4) == 2);
    try check(try cross.numeric(1) == 0xd1 and try cross.numeric(4) == 3);
    try check(try cross.numeric(1) == 4 and try cross.numeric(4) == 4 and try cross.numeric(1) == 0xfd);

    const outer = "SELECT a.id,x.v FROM apply_left a OUTER APPLY(SELECT a.id+1 AS v WHERE a.id=1)x ORDER BY a.id";
    _ = try execute(session, db, outer);
    try check(session.result.row_count == 2 and session.result.row(0)[1].integer == 2);
    try check(session.result.row(1)[0].integer == 3 and session.result.row(1)[1] == .null_value);
    _ = try execute(session, db, "SELECT a.id,x.v FROM apply_left a CROSS APPLY(SELECT a.id+1 AS v WHERE a.id=1)x");
    try check(session.result.row_count == 1 and session.result.row(0)[0].integer == 1);

    _ = try execute(session, db,
        "SELECT a.id,x.k FROM apply_left a CROSS APPLY(SELECT b.id AS k FROM apply_right b WHERE b.id<=a.id) AS x ORDER BY a.id,x.k");
    try check(session.result.row_count == 3);
    try check(session.result.non_null_columns.isSet(0) and session.result.non_null_columns.isSet(1));
    for ([_][2]i64{ .{ 1, 1 }, .{ 3, 1 }, .{ 3, 2 } }, 0..3) |wanted, row_index| {
        try check(session.result.row(row_index)[0].integer == wanted[0] and session.result.row(row_index)[1].integer == wanted[1]);
    }
    for ([_][]const u8{
        "SELECT a.id FROM apply_left a CROSS APPLY(SELECT a.id AS v)",
        "SELECT a.id FROM apply_left a OUTER APPLY(SELECT a.id AS v)",
    }) |invalid| try check((try execute(session, db, invalid))[0] == 0xaa);
    _ = try execute(session, db, "SELECT a.id FROM apply_left a OUTER APPLY apply_right b");
    try check(session.result.row_count == 4);
    try check((try execute(session, db, "CREATE VIEW saved_apply AS SELECT x.v FROM apply_left a CROSS APPLY(SELECT a.id AS v)x"))[0] == 0xfd);
    _ = try execute(session, db, "SELECT v FROM saved_apply ORDER BY v");
    try check(session.result.row_count == 2 and session.result.row(1)[0].integer == 3);

    store.database.dialect = .postgres;
    const result = pgResult();
    if (store.database.execute(statement, result)) |_| return error.UnexpectedDialectSyntax else |err| try check(err == error.Syntax);
    try store.database.execute("SELECT a.id,x.v FROM apply_left a CROSS JOIN LATERAL(SELECT a.id+1 AS v)x", result);
    try check(result.row_count == 2 and result.row(0)[1].integer == 2 and result.row(1)[1].integer == 4);
}

fn nativeIntegerDeclarations() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    var result: Reader = .{ .source = try execute(session, db, "DECLARE @x INT=1; SELECT @x") };
    // DECLARE answers nothing, not even a DONE.
    try check(try result.numeric(1) == 0x81 and try result.numeric(2) == 1);
    try readColumn(&result, 1, 0x26, 4, "");
    try check(try result.numeric(1) == 0xd1 and try result.numeric(1) == 4 and try result.numeric(4) == 1);
    try check(try result.numeric(1) == 0xfd and try result.numeric(2) == 0x10);

    var uninitialized: Reader = .{ .source = try execute(session, db, "DECLARE @unset INT; SELECT @unset") };
    try check(try uninitialized.numeric(1) == 0x81 and try uninitialized.numeric(2) == 1);
    try readColumn(&uninitialized, 1, 0x26, 4, "");
    try check(try uninitialized.numeric(1) == 0xd1 and try uninitialized.numeric(1) == 0);

    _ = try execute(session, db,
        "declare @lo INT=-2147483648; DECLARE @hi INTEGER=2147483647; DECLARE @_maybe INT=NULL; SELECT @LO lo,@hi hi,@_maybe n,'@lo; @hi' s /* @unused */");
    try check(session.result.column_count == 4 and session.result.row_count == 1);
    try check(session.result.row(0)[0].integer == -2147483648 and session.result.row(0)[1].integer == 2147483647);
    try check(session.result.row(0)[2] == .null_value);
    try same(session.result.row(0)[3].text.slice(), "@lo; @hi");
    try check((try execute(session, db, "SELECT @lo"))[0] == 0xaa);
    for ([_]struct { source: []const u8, code: u32 }{
        .{ .source = "DECLARE @x INT=2147483648; SELECT @x", .code = 8115 },
        .{ .source = "DECLARE @x INT=-2147483649; SELECT @x", .code = 8115 },
        .{ .source = "DECLARE @x INT=1; DECLARE @X INT=2; SELECT @x", .code = 134 },
        .{ .source = "DECLARE @x INT=1; SELECT @not_declared", .code = 137 },
    }) |failure| {
        var rejected: Reader = .{ .source = try execute(session, db, failure.source) };
        try check(try rejected.numeric(1) == 0xaa);
        _ = try rejected.numeric(2);
        try check(try rejected.numeric(4) == failure.code);
    }
    _ = try execute(session, db, "DECLARE @x INT=2; SELECT @x+3 AS total");
    try check(session.result.row_count == 1 and session.result.row(0)[0].integer == 5);
    // Any statement may follow, and a string keeps its length.
    try check((try execute(session, db, "DECLARE @x INT=1; CREATE TABLE x(id INT); INSERT x VALUES (@x)"))[0] == 0xfd and exists("x"));
    var string: Reader = .{ .source = try execute(session, db, "DECLARE @s NVARCHAR(10)=N'ab'; SELECT @s AS s") };
    try check(try string.numeric(1) == 0x81 and try string.numeric(2) == 1 and try string.numeric(4) == 0 and try string.numeric(2) == 9);
    try check(try string.numeric(1) == 0xe7 and try string.numeric(2) == 20);
}

fn nativeOutput() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    try check((try execute(session, db, "CREATE TABLE image_data(id INT PRIMARY KEY,v INT)"))[0] == 0xfd);
    var inserted: Reader = .{ .source = try execute(session, db,
        "INSERT INTO image_data OUTPUT INSERTED.* VALUES(1,10),(2,NULL)") };
    try check(try inserted.numeric(1) == 0x81 and try inserted.numeric(2) == 2);
    // OUTPUT's columns are all told as nullable (docs/tsql.md).
    try readColumn(&inserted, 1, 0x26, 4, "id");
    try readColumn(&inserted, 1, 0x26, 4, "v");
    try check(try inserted.numeric(1) == 0xd1 and try inserted.numeric(1) == 4 and try inserted.numeric(4) == 1);
    try check(try inserted.numeric(1) == 4 and try inserted.numeric(4) == 10);
    try check(try inserted.numeric(1) == 0xd1 and try inserted.numeric(1) == 4 and try inserted.numeric(4) == 2 and try inserted.numeric(1) == 0);
    try check(try inserted.numeric(1) == 0xfd and session.result.affected_rows == 2);

    var native: Reader = .{ .source = try execute(session, db,
        "UPDATE image_data SET v=2 OUTPUT inserted.id WHERE id=1") };
    try check(try native.numeric(1) == 0x81 and try native.numeric(2) == 1);
    try readColumn(&native, 1, 0x26, 4, "id");
    try check(try native.numeric(1) == 0xd1 and try native.numeric(1) == 4 and try native.numeric(4) == 1 and try native.numeric(1) == 0xfd);
    try check(session.result.affected_rows == 1);

    var updated: Reader = .{ .source = try execute(session, db,
        "UPDATE image_data SET v=20 OUTPUT [DELETED].v AS old_v, inserted.v AS new_v WHERE id=1") };
    try check(try updated.numeric(1) == 0x81 and try updated.numeric(2) == 2);
    try readColumn(&updated, 1, 0x26, 4, "old_v");
    try readColumn(&updated, 1, 0x26, 4, "new_v");
    try check(try updated.numeric(1) == 0xd1 and try updated.numeric(1) == 4 and try updated.numeric(4) == 2);
    try check(try updated.numeric(1) == 4 and try updated.numeric(4) == 20 and try updated.numeric(1) == 0xfd);

    var empty: Reader = .{ .source = try execute(session, db,
        "UPDATE image_data SET v=99 OUTPUT deleted.id WHERE id=0") };
    try check(try empty.numeric(1) == 0x81 and try empty.numeric(2) == 1);
    try readColumn(&empty, 1, 0x26, 4, "id");
    try check(try empty.numeric(1) == 0xfd and session.result.affected_rows == 0);

    for ([_][]const u8{
        "UPDATE image_data SET v=100 OUTPUT inserted.id INTO sink WHERE id=1",
        "INSERT INTO image_data OUTPUT deleted.id VALUES(3,30)",
        "DELETE FROM image_data OUTPUT inserted.id WHERE id=2",
        "UPDATE image_data SET id=1 OUTPUT deleted.id WHERE id=2",
    }) |statement| try check((try execute(session, db, statement))[0] == 0xaa);
    try check((try execute(session, db, "SELECT id,v FROM image_data ORDER BY id"))[0] == 0x81);
    try check(session.result.row_count == 2 and session.result.row(0)[1].integer == 20 and
        session.result.row(1)[0].integer == 2 and session.result.row(1)[1] == .null_value);

    _ = try execute(session, db, "UPDATE image_data SET v=20 OUTPUT inserted.v+1 WHERE id=1");
    try check(session.result.row_count == 1 and session.result.row(0)[0].integer == 21);

    var deleted: Reader = .{ .source = try execute(session, db,
        "DELETE FROM image_data OUTPUT DELETED.* WHERE id=2") };
    try check(try deleted.numeric(1) == 0x81 and try deleted.numeric(2) == 2);
    try readColumn(&deleted, 1, 0x26, 4, "id");
    try readColumn(&deleted, 1, 0x26, 4, "v");
    try check(try deleted.numeric(1) == 0xd1 and try deleted.numeric(1) == 4 and try deleted.numeric(4) == 2 and try deleted.numeric(1) == 0);
    try check(try deleted.numeric(1) == 0xfd and session.result.affected_rows == 1);

    const postgres = &struct { var static_fixture: DB = undefined; }.static_fixture;
    postgres.initInPlace(&store, 2);
    const result = pgResult();
    if (postgres.execute("UPDATE image_data SET v=3 OUTPUT inserted.id", result)) |_| {
        return error.TdsContractFailed;
    } else |err| try check(err == error.Syntax);
    try postgres.execute("UPDATE image_data SET v=21 RETURNING id,v", result);
    try check(result.row_count == 1 and result.row(0)[0].integer == 1 and result.row(0)[1].integer == 21);
    // The parent goes with its children, whose keys OUTPUT does not name.
    try check((try execute(session, db, "CREATE TABLE image_child(id INT PRIMARY KEY, parent INT REFERENCES image_data(id) ON DELETE CASCADE); INSERT image_child VALUES(10,1)"))[0] == 0xfd);
    _ = try execute(session, db, "DELETE FROM image_data OUTPUT deleted.v WHERE id=1");
    try check(session.result.row_count == 1 and session.result.row(0)[0].integer == 21);
    try postgres.execute("SELECT parent FROM image_child", result);
    try check(result.row_count == 0);
}

fn transactionManagerAndPreflight() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    var buffer: [256]u8 = undefined;
    headers(&buffer);
    number(buffer[22..24], 5);
    buffer[24] = 2;
    buffer[25] = 0;
    const begin = try session.handle(db, packet(0x0e, 1, 2, buffer[0..26]), &output);
    const begin_body = try flatten(begin);
    try check(begin_body[0] == 0xe3 and begin_body[3] == 8 and db.transactionStatus() == 'T');
    _ = try execute(session, db, "CREATE TABLE rolled (id INTEGER)");
    headers(&buffer);
    number(buffer[22..24], 8);
    buffer[24] = 0;
    buffer[25] = 0;
    const rollback = try session.handle(db, packet(0x0e, 1, 3, buffer[0..26]), &output);
    const rollback_body = try flatten(rollback);
    try check(rollback_body[3] == 10 and db.transactionStatus() == 'I' and !exists("rolled"));
    _ = try execute(session, db, "BEGIN TRAN");
    try check(db.transactionStatus() == 'T');
    _ = try execute(session, db, "CREATE TABLE committed (id INTEGER)");
    const committed = try execute(session, db, "COMMIT");
    try check(committed[0] == 0xe3 and committed[3] == 9 and exists("committed"));
    var querybuf: [2048]u8 = undefined;
    const message = packet(1, 1, 4, try batch(&querybuf, "CREATE TABLE untouched (id INTEGER)"));
    if (session.handle(db, message, output[0 .. output.len - 1])) |_| return error.ShortOutputAccepted else |err| try check(err == error.BufferTooSmall);
    try check(!exists("untouched"));
    _ = try session.handle(db, message, &output);
    try check(exists("untouched"));
}

fn concurrentCommittedVisibility() !void {
    fresh();
    const first = &struct { var static_fixture: DB = undefined; }.static_fixture;
    first.initInPlace(&store, 1);
    const second = &struct { var static_fixture: DB = undefined; }.static_fixture;
    second.initInPlace(&store, 2);
    const a = &struct { var static_fixture: Session = undefined; }.static_fixture;
    a.initInPlace();
    const b = &struct { var static_fixture: Session = undefined; }.static_fixture;
    b.initInPlace();
    try connect(a, first);
    try connect(b, second);
    _ = try execute(a, first, "CREATE TABLE views (id INTEGER PRIMARY KEY)");
    _ = try execute(a, first, "INSERT INTO views VALUES (1)");
    _ = try execute(a, first, "BEGIN TRAN");
    try check(first.transactionStatus() == 'T');
    _ = try execute(a, first, "UPDATE views SET id = 2 WHERE id = 1");
    _ = try execute(b, second, "SELECT id FROM views");
    try check(b.result.row_count == 1 and b.result.row(0)[0].integer == 1);
    // READ COMMITTED: the same-row writer waits (the request is read, then
    // blocked with nothing written), then re-checks the committed row: id
    // is now 2, 0 rows.
    var parked_buffer: [2048]u8 = undefined;
    const taken = try session_handle_batch(b, second, &parked_buffer, "UPDATE views SET id = 3 WHERE id = 1");
    try check(!taken.blocked and taken.consumed != 0 and taken.written == 0 and b.continuing());
    const parked = try b.handle(second, &.{}, &output);
    try check(parked.blocked and parked.consumed == 0 and parked.written == 0 and second.blocked());
    _ = try execute(a, first, "SELECT id FROM views");
    try check(a.result.row(0)[0].integer == 2);
    const committed = try execute(a, first, "COMMIT");
    try check(committed[0] != 0xaa and first.transactionStatus() == 'I');
    const resumed = try flatten(try b.handle(second, &.{}, &output));
    try check(!b.continuing());
    try check(!second.blocked() and second.transactionStatus() == 'I' and b.result.affected_rows == 0);
    try check(resumed[0] != 0xaa);
    const usage = store.database.usage();
    try check(usage.transactions == 0 and usage.row_locks == 0 and usage.table_locks == 0);
    try check(usage.pending_versions == 0);
    _ = try execute(a, first, "SELECT id FROM views");
    try check(first.transactionStatus() == 'I' and a.result.row(0)[0].integer == 2);
    _ = try execute(a, first, "BEGIN TRAN");
    _ = try execute(a, first, "UPDATE views SET id = 4 WHERE id = 2");
    _ = try execute(a, first, "COMMIT");
    try check(first.transactionStatus() == 'I');
    _ = try execute(b, second, "SELECT id FROM views");
    try check(b.result.row(0)[0].integer == 4);
}

const RpcBuilder = struct {
    target: []u8,
    pos: usize = 22,
    fn numeric(self: *RpcBuilder, value: u64, count: usize) void {
        number(self.target[self.pos..][0..count], value);
        self.pos += count;
    }
    fn unicode(self: *RpcBuilder, value: []const u8) !usize {
        var units: [1024]u16 = undefined;
        const count = try std.unicode.utf8ToUtf16Le(&units, value);
        for (units[0..count]) |unit| self.numeric(unit, 2);
        return count;
    }
    fn name(self: *RpcBuilder, value: []const u8) !void {
        self.numeric(value.len, 1);
        _ = try self.unicode(value);
        self.numeric(0, 1); // StatusFlags
    }
    fn text(self: *RpcBuilder, parameter: []const u8, value: ?[]const u8, split: bool) !void {
        try self.name(parameter);
        self.numeric(0xe7, 1);
        self.numeric(0xffff, 2);
        self.numeric(0, 5); // collation
        if (value) |string| {
            var units: [1024]u16 = undefined;
            const count = try std.unicode.utf8ToUtf16Le(&units, string);
            self.numeric(0xfffffffffffffffe, 8); // unknown PLP length
            if (split and count != 0) {
                self.numeric(1, 4); // split the first UTF-16 code unit
                self.numeric(units[0] & 255, 1);
                self.numeric(count * 2 - 1, 4);
                self.numeric(units[0] >> 8, 1);
                for (units[1..count]) |unit| self.numeric(unit, 2);
            } else if (count != 0) {
                self.numeric(count * 2, 4);
                for (units[0..count]) |unit| self.numeric(unit, 2);
            }
            self.numeric(0, 4);
        } else self.numeric(0xffffffffffffffff, 8);
    }
    fn integer(self: *RpcBuilder, parameter: []const u8, value: i64) !void {
        try self.name(parameter);
        self.numeric(0x26, 1);
        self.numeric(8, 1);
        self.numeric(8, 1);
        self.numeric(@bitCast(value), 8);
    }
    /// INTN of `size` bytes: SMALLINT (2), INT (4) or BIGINT (8).
    fn sized(self: *RpcBuilder, parameter: []const u8, value: i64, size: usize) !void {
        try self.name(parameter);
        self.numeric(0x26, 1);
        self.numeric(size, 1);
        self.numeric(size, 1);
        self.numeric(@bitCast(value), size);
    }
    fn boolean(self: *RpcBuilder, parameter: []const u8, value: bool) !void {
        try self.name(parameter);
        self.numeric(0x68, 1);
        self.numeric(1, 1);
        self.numeric(1, 1);
        self.numeric(if (value) 1 else 0, 1);
    }
    fn bytes(self: *RpcBuilder, value: []const u8) void {
        @memcpy(self.target[self.pos..][0..value.len], value);
        self.pos += value.len;
    }
    /// The next call of a request: a procedure by number, no options.
    fn call(self: *RpcBuilder, procedure: u16) void {
        self.numeric(0xffff, 2);
        self.numeric(procedure, 2);
        self.numeric(0, 2);
    }
    /// An INT argument, maybe NULL; `flags` 1: by reference.
    fn int(self: *RpcBuilder, parameter: []const u8, value: ?i64, flags: u8) !void {
        try self.name(parameter);
        self.target[self.pos - 1] = flags;
        self.bytes(&.{ 0x26, 4 });
        if (value) |integer_value| {
            self.numeric(4, 1);
            self.numeric(@as(u32, @bitCast(@as(i32, @intCast(integer_value)))), 4);
        } else self.numeric(0, 1);
    }
    /// ASCII text of any length in one chunk.
    fn longText(self: *RpcBuilder, parameter: []const u8, value: []const u8) !void {
        try self.name(parameter);
        self.bytes(&.{ 0xe7, 0xff, 0xff, 0, 0, 0, 0, 0 });
        self.numeric(value.len * 2, 8);
        self.numeric(value.len * 2, 4);
        for (value) |byte| self.numeric(byte, 2);
        self.numeric(0, 4);
    }
    fn begin(self: *RpcBuilder, query: []const u8, declarations: []const u8) !void {
        headers(self.target);
        self.numeric(0xffff, 2);
        self.numeric(10, 2); // sp_executesql
        self.numeric(0, 2); // OptionFlags
        try self.text("", query, true);
        try self.text("", declarations, false);
    }
};

fn rpcParameters() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    _ = try execute(session, db, "CREATE TABLE binds (id BIGINT PRIMARY KEY, name NVARCHAR(MAX), active BIT, note NVARCHAR(MAX))");
    var buffer: [4096]u8 = undefined;
    var builder: RpcBuilder = .{ .target = &buffer };
    try builder.begin("INSERT INTO binds VALUES (@P1, @P2, @P3, @P4)", "@P1 BIGINT,@P2 NVARCHAR(MAX),@P3 BIT,@P4 NVARCHAR(32)");
    try builder.integer("@P1", -9223372036854775808);
    const injection = "x'); DROP TABLE binds; -- 😀 @P1";
    try builder.text("@P2", injection, true);
    try builder.boolean("@P3", true);
    try builder.text("@P4", null, false);
    const inserted = try session.handle(db, packet(3, 1, 2, buffer[0..builder.pos]), &output);
    const inserted_body = try flatten(inserted);
    try check(inserted_body[0] == 0xff and inserted_body[1] == 0x11 and inserted_body[5] == 1);
    try check(inserted_body[13] == 0x79 and inserted_body[18] == 0xfe and inserted_body[19] == 0);
    _ = try execute(session, db, "SELECT * FROM binds");
    try check(session.result.row_count == 1 and session.result.row(0)[0].integer == -9223372036854775808);
    try same(session.result.row(0)[1].text.slice(), injection);
    try check(session.result.row(0)[2].boolean and session.result.row(0)[3] == .null_value);
    // Named parameters may arrive out of declaration order; repeated references
    // bind identically and @P2 inside a quoted SQL literal remains literal text.
    builder = .{ .target = &buffer };
    try builder.begin("INSERT INTO binds VALUES (@P1, '@P2', @P3, NULL)", "@P1 INT,@P2 NVARCHAR(MAX),@P3 BIT");
    try builder.boolean("@P3", false);
    try builder.integer("@P1", 7);
    try builder.text("@P2", "unused", false);
    const quoted = try session.handle(db, packet(3, 1, 3, buffer[0..builder.pos]), &output);
    try check((try flatten(quoted))[0] == 0xff);
    _ = try execute(session, db, "SELECT * FROM binds WHERE id = 7");
    try same(session.result.row(0)[1].text.slice(), "@P2");
    builder = .{ .target = &buffer };
    try builder.begin("SELECT * FROM binds WHERE id = @P1", "@P1 BIGINT");
    try builder.integer("@p1", -9223372036854775808);
    const selected = try session.handle(db, packet(3, 1, 4, buffer[0..builder.pos]), &output);
    const selected_body = try flatten(selected);
    try check(selected_body[0] == 0x81 and selected_body[selected_body.len - 13] == 0xfe and session.result.row_count == 1);
    // Duplicate/missing parameters and unsupported types fail before execution.
    builder = .{ .target = &buffer };
    try builder.begin("DELETE FROM binds WHERE id = @P1", "@P1 INT,@P2 INT");
    try builder.integer("@P1", 7);
    try builder.integer("@P1", 8);
    const duplicate = try session.handle(db, packet(3, 1, 5, buffer[0..builder.pos]), &output);
    try check((try flatten(duplicate))[0] == 0xaa);
    builder = .{ .target = &buffer };
    try builder.begin("DELETE FROM binds WHERE id = @P1", "@P1 INT");
    const missing = try session.handle(db, packet(3, 1, 6, buffer[0..builder.pos]), &output);
    try check((try flatten(missing))[0] == 0xaa);
    builder = .{ .target = &buffer };
    try builder.begin("DELETE FROM binds WHERE id = @P1", "@P1 INT");
    try builder.name("@P1");
    builder.numeric(0x3e, 1); // FLOAT
    const unsupported = try session.handle(db, packet(3, 1, 7, buffer[0..builder.pos]), &output);
    try check((try flatten(unsupported))[0] == 0xaa);
    _ = try execute(session, db, "SELECT * FROM binds");
    try check(session.result.row_count == 2);
    // All truncations of a complete RPC parameter stream reject safely without
    // making the INSERT observable, even if the outer packet claims completion.
    builder = .{ .target = &buffer };
    try builder.begin("INSERT INTO binds VALUES (@P1, @P2, @P3, NULL)", "@P1 INT,@P2 NVARCHAR(MAX),@P3 BIT");
    try builder.integer("@P1", 8);
    try builder.text("@P2", "safe", false);
    try builder.boolean("@P3", true);
    for (0..builder.pos) |cut| {
        const reply = try session.handle(db, packet(3, 1, 8, buffer[0..cut]), &output);
        const body = try flatten(reply);
        try check(body[0] == 0xaa);
        fuzz_inputs += 1;
    }
    _ = try execute(session, db, "SELECT * FROM binds");
    try check(session.result.row_count == 2);
}

/// NET-01: `bal-@d` with a negative SMALLINT, INT or BIGINT must not form a
/// `--` comment that drops the WHERE clause, so exactly one row changes.
fn rpcNegativeIntegers() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    _ = try execute(session, db, "CREATE TABLE accounts (id INTEGER PRIMARY KEY, bal INTEGER)");
    _ = try execute(session, db, "INSERT INTO accounts VALUES (1, 100)");
    _ = try execute(session, db, "INSERT INTO accounts VALUES (2, 100)");
    _ = try execute(session, db, "INSERT INTO accounts VALUES (3, 100)");
    var buffer: [4096]u8 = undefined;
    const declarations = [_][]const u8{ "@d SMALLINT,@id INT", "@d INT,@id INT", "@d BIGINT,@id INT" };
    const widths = [_]usize{ 2, 4, 8 };
    for (declarations, widths, 0..) |declaration, width, index| {
        var builder: RpcBuilder = .{ .target = &buffer };
        try builder.begin("UPDATE accounts SET bal = bal-@d WHERE id = @id", declaration);
        try builder.sized("@d", -5, width);
        try builder.sized("@id", @intCast(index + 1), 4);
        const updated = try flatten(try session.handle(db, packet(3, 1, 2, buffer[0..builder.pos]), &output));
        try check(updated[0] == 0xff and session.result.affected_rows == 1);
    }
    _ = try execute(session, db, "SELECT bal FROM accounts ORDER BY id");
    try check(session.result.row_count == 3);
    for (0..3) |row| try check(session.result.row(row)[0].integer == 105);
    // A negative second operand: 10-(-3), not the comment 10--3.
    var builder: RpcBuilder = .{ .target = &buffer };
    try builder.begin("SELECT @a-@b", "@a INT,@b INT");
    try builder.sized("@a", 10, 4);
    try builder.sized("@b", -3, 4);
    const difference = try flatten(try session.handle(db, packet(3, 1, 3, buffer[0..builder.pos]), &output));
    try check(difference[0] == 0x81 and session.result.row(0)[0].integer == 13);
    // The BIGINT minimum, unary minus, negatives of mixed widths and `*-`.
    builder = .{ .target = &buffer };
    try builder.begin("SELECT @a, -@b, @b-@c, @c*-@b", "@a BIGINT,@b INT,@c SMALLINT");
    try builder.sized("@a", std.math.minInt(i64), 8);
    try builder.sized("@b", -5, 4);
    try builder.sized("@c", -3, 2);
    const selected = try flatten(try session.handle(db, packet(3, 1, 6, buffer[0..builder.pos]), &output));
    try check(selected[0] == 0x81);
    const row = session.result.row(0);
    try check(row[0].integer == std.math.minInt(i64));
    try check(row[1].integer == 5 and row[2].integer == -2 and row[3].integer == -15);
    // NULL (INTN with length 0) after `-`.
    builder = .{ .target = &buffer };
    try builder.begin("SELECT 1-@n", "@n INT");
    try builder.name("@n");
    builder.numeric(0x26, 1);
    builder.numeric(4, 1);
    builder.numeric(0, 1);
    const nulled = try flatten(try session.handle(db, packet(3, 1, 7, buffer[0..builder.pos]), &output));
    try check(nulled[0] == 0x81 and session.result.row(0)[0] == .null_value);
    // Text carrying comment and quote metacharacters stays one literal.
    builder = .{ .target = &buffer };
    try builder.begin("SELECT 'a'+@s", "@s NVARCHAR(MAX)");
    try builder.text("@s", "'--/*", false);
    _ = try flatten(try session.handle(db, packet(3, 1, 8, buffer[0..builder.pos]), &output));
    try same(session.result.row(0)[0].text.slice(), "a'--/*");
    // A value is not glued to what stands before it.
    builder = .{ .target = &buffer };
    try builder.begin("SELECT 'a'@s", "@s NVARCHAR(MAX)");
    try builder.text("@s", "b", false);
    const glued = try flatten(try session.handle(db, packet(3, 1, 9, buffer[0..builder.pos]), &output));
    try check(glued[0] == 0xaa and glued[3] == 102 and glued[4] == 0);
}

fn malformedAndFuzz() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    var pre = prelogin;
    pre[17] = 1;
    const encrypted = try session.handle(db, packet(0x12, 1, 0, &pre), &output);
    try check(encrypted.close and (try flatten(encrypted))[22] == 2);
    var buffer: [256]u8 = undefined;
    session.initInPlace();
    _ = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    const password = try session.handle(db, packet(0x10, 1, 1, login(&buffer, 2, "ramsql")), &output);
    try check(password.close and (try flatten(password))[0] == 0xaa);
    session.initInPlace();
    _ = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    const unknown = try session.handle(db, packet(0x10, 1, 1, login(&buffer, 0, "unknown")), &output);
    try check(unknown.close and (try flatten(unknown))[0] == 0xaa);
    session.initInPlace();
    try connect(session, db);
    headers(&buffer);
    buffer[22] = 0;
    buffer[23] = 0xd8; // unpaired high surrogate
    const unicode_error = try session.handle(db, packet(1, 1, 2, buffer[0..24]), &output);
    try check((try flatten(unicode_error))[0] == 0xaa);
    headers(&buffer);
    buffer[4] = 0; // zero header length
    if (session.handle(db, packet(1, 1, 2, buffer[0..22]), &output)) |_| return error.HeaderAccepted else |err| try check(err == error.MalformedPacket);
    _ = try session.handle(db, packet(1, 0, 90, &.{ 22, 0, 0, 0 }), &output);
    if (session.handle(db, packet(3, 1, 91, &.{0}), &output)) |_| return error.SequenceAccepted else |err| try check(err == error.InvalidSequence);
    var state: u32 = 0x5aabc123;
    for (0..1024) |iteration| {
        session.initInPlace();
        var fuzz: [128]u8 = undefined;
        const len = 1 + (iteration % fuzz.len);
        for (fuzz[0..len]) |*byte| {
            state = state *% 1664525 +% 1013904223;
            byte.* = @truncate(state >> 24);
        }
        if (session.handle(db, packet(0x12, 1, @truncate(iteration), fuzz[0..len]), &output)) |_| {
            try check(false); // arbitrary payload never meets required option table
        } else |err| try check(err == error.MalformedPacket);
        fuzz_inputs += 1;
    }
}

/// What an answer says, whatever number of handle() calls it took.
const Answer = struct {
    parts: usize = 0,
    result_sets: usize = 0,
    rows: usize = 0,
    compact_rows: usize = 0,
    errors: usize = 0,
    first_error: u32 = 0,
    first_line: u32 = 0,
    infos: usize = 0,
    dones: usize = 0,
    last_flags: u16 = 0,
    last_token: u8 = 0,
    last_count: u64 = 0,
    counts: [8]u64 = @splat(0),
    status: ?i32 = null,
    /// ENVCHANGE types in order.
    changes: [8]u8 = @splat(0),
    change_count: usize = 0,
    /// Values of INTN return parameters (null: NULL).
    outputs: [8]?i64 = @splat(null),
    output_count: usize = 0,
    /// UTF-16 units in the last output's name.
    output_name: usize = 0,
    /// The first column of every row that has an integer there.
    integers: [16]?i64 = @splat(null),
    integer_count: usize = 0,
    /// The last result set's columns: flags, COLINFO's table and status.
    flags: [16]u16 = @splat(0),
    origin_tables: [16]u8 = @splat(0),
    origin_status: [16]u8 = @splat(0),
    /// TABNAME's tables, COLINFO's columns, ORDER's columns.
    tables: usize = 0,
    origins: usize = 0,
    order: [8]u16 = @splat(0),
    order_count: usize = 0,
};
const Kind = struct { token: u8 = 0, long: bool = false };
var answer_bytes: [1 << 23]u8 = undefined;
var big_request: [1 << 18]u8 = undefined;

fn typeInfo(reader: *Reader) !Kind {
    const token: u8 = @intCast(try reader.numeric(1));
    switch (token) {
        0x38, 0x28 => return .{ .token = token },
        0x26, 0x68, 0x6d, 0x6e, 0x6f, 0x24, 0x29, 0x2a, 0x2b => _ = try reader.take(1),
        0x6a, 0x6c => _ = try reader.take(3),
        0xe7, 0xef, 0xa7, 0xaf, 0xa5, 0xad => {
            const size = try reader.numeric(2);
            if (token != 0xa5 and token != 0xad) _ = try reader.take(5);
            return .{ .token = token, .long = size == 0xffff };
        },
        else => try check(false),
    }
    return .{ .token = token };
}

/// The value, when it is an integer.
fn readCell(reader: *Reader, kind: Kind) !?i64 {
    if (kind.token == 0x38) return @as(i32, @bitCast(@as(u32, @intCast(try reader.numeric(4)))));
    if (kind.long) {
        if (try reader.numeric(8) == 0xffffffffffffffff) return null;
        while (true) {
            const length: usize = @intCast(try reader.numeric(4));
            if (length == 0) return null;
            _ = try reader.take(length);
        }
    }
    if (kind.token >= 0xa0) {
        const length: usize = @intCast(try reader.numeric(2));
        if (length != 0xffff) _ = try reader.take(length);
        return null;
    }
    const length: usize = @intCast(try reader.numeric(1));
    if (kind.token != 0x26) {
        _ = try reader.take(length);
        return null;
    }
    if (length == 0) return null;
    const bits = try reader.numeric(length);
    const shift: u6 = @intCast(64 - length * 8);
    return if (length == 1) @as(i64, @intCast(bits)) else @as(i64, @bitCast(bits << shift)) >> shift;
}

fn readAnswer(source: []const u8, answer: *Answer) !void {
    var reader: Reader = .{ .source = source };
    var kinds: [64]Kind = undefined;
    var columns: usize = 0;
    while (reader.pos < source.len) {
        const token: u8 = @intCast(try reader.numeric(1));
        // Nothing follows a DONE that did not announce it.
        if (answer.dones != 0) try check(answer.last_flags & 1 != 0 or token == 0x79);
        switch (token) {
            0x81 => {
                const count: usize = @intCast(try reader.numeric(2));
                answer.result_sets += 1;
                if (count == 0xffff) continue;
                try check(count <= kinds.len);
                columns = count;
                for (kinds[0..columns], 0..) |*kind, index| {
                    _ = try reader.take(4);
                    const flags: u16 = @intCast(try reader.numeric(2));
                    if (index < answer.flags.len) answer.flags[index] = flags;
                    kind.* = try typeInfo(&reader);
                    _ = try reader.take(@intCast(try reader.numeric(1) * 2));
                }
            },
            0xd1, 0xd2 => {
                const bitmap = if (token == 0xd2) try reader.take((columns + 7) / 8) else "";
                answer.rows += 1;
                if (token == 0xd2) answer.compact_rows += 1;
                for (kinds[0..columns], 0..) |kind, index| {
                    const absent = bitmap.len != 0 and (bitmap[index / 8] >> @intCast(index % 8)) & 1 != 0;
                    const value = if (absent) null else try readCell(&reader, kind);
                    if (index == 0 and answer.integer_count < answer.integers.len) {
                        answer.integers[answer.integer_count] = value;
                        answer.integer_count += 1;
                    }
                }
            },
            0xa4 => {
                const end = @as(usize, @intCast(try reader.numeric(2))) + reader.pos;
                answer.tables = 0;
                while (reader.pos < end) : (answer.tables += 1) {
                    const parts: usize = @intCast(try reader.numeric(1));
                    try check(parts != 0 and parts <= 4);
                    for (0..parts) |_| _ = try reader.take(@intCast(try reader.numeric(2) * 2));
                }
                try check(reader.pos == end);
            },
            0xa5 => {
                const end = @as(usize, @intCast(try reader.numeric(2))) + reader.pos;
                for (0..columns) |index| {
                    try check(try reader.numeric(1) == index + 1);
                    const table = try reader.numeric(1);
                    const status: u8 = @intCast(try reader.numeric(1));
                    try check(table <= answer.tables and (table == 0) == (status & 4 != 0));
                    if (status & 0x20 != 0) _ = try reader.take(@intCast(try reader.numeric(1) * 2));
                    if (index < answer.origin_status.len) {
                        answer.origin_tables[index] = @intCast(table);
                        answer.origin_status[index] = status;
                    }
                }
                answer.origins = columns;
                try check(reader.pos == end);
            },
            0xa9 => {
                const count: usize = @intCast(try reader.numeric(2) / 2);
                try check(count != 0 and count <= answer.order.len);
                for (answer.order[0..count]) |*column| column.* = @intCast(try reader.numeric(2));
                answer.order_count = count;
            },
            0xaa, 0xab => {
                const length: usize = @intCast(try reader.numeric(2));
                const body = try reader.take(length);
                if (token == 0xab) {
                    answer.infos += 1;
                    continue;
                }
                if (answer.errors == 0) {
                    answer.first_error = std.mem.readInt(u32, body[0..4], .little);
                    answer.first_line = std.mem.readInt(u32, body[length - 4 ..][0..4], .little);
                }
                answer.errors += 1;
            },
            0xe3 => {
                const length: usize = @intCast(try reader.numeric(2));
                const body = try reader.take(length);
                if (answer.change_count < answer.changes.len) answer.changes[answer.change_count] = body[0];
                answer.change_count += 1;
            },
            0x79 => answer.status = @bitCast(@as(u32, @intCast(try reader.numeric(4)))),
            0xac => {
                _ = try reader.take(2);
                answer.output_name = @intCast(try reader.numeric(1));
                _ = try reader.take(answer.output_name * 2);
                _ = try reader.take(1 + 4 + 2);
                const kind = try typeInfo(&reader);
                answer.outputs[answer.output_count] = try readCell(&reader, kind);
                answer.output_count += 1;
            },
            0xfd, 0xfe, 0xff => {
                answer.last_token = token;
                answer.last_flags = @intCast(try reader.numeric(2));
                _ = try reader.take(2);
                answer.last_count = try reader.numeric(8);
                if (answer.dones < answer.counts.len) answer.counts[answer.dones] = answer.last_count;
                answer.dones += 1;
            },
            else => try check(false),
        }
    }
    if (answer.dones != 0) try check(answer.last_flags & 1 == 0);
}

/// Sends one message (split into packets of the client's size) and reads
/// the whole answer. A blocked session ends the reading.
fn exchange(session: anytype, db: anytype, kind: u8, payload: []const u8) !Answer {
    return exchangeStatus(session, db, kind, payload, 1);
}

fn exchangeStatus(session: anytype, db: anytype, kind: u8, payload: []const u8, status: u8) !Answer {
    var answer: Answer = .{};
    var used: usize = 0;
    var id: u8 = 1;
    var ended = false;
    var sent: usize = 0;
    var input_id: u8 = 1;
    while (true) {
        const more = sent < payload.len or (payload.len == 0 and input_id == 1);
        const size = @min(payload.len - sent, 4000);
        const input = if (!more or session.continuing()) "" else packet(kind, if (sent + size == payload.len) status else status & 0x18, input_id, payload[sent..][0..size]);
        const reply = try session.handle(db, input, &output);
        if (reply.consumed != 0) {
            try check(reply.consumed == input.len);
            sent += size;
            input_id +%= 1;
        }
        var position: usize = 0;
        if (reply.written != 0) answer.parts += 1;
        while (position < reply.written) {
            const header = output[position..][0..8];
            const length: usize = @as(usize, header[2]) * 256 + header[3];
            try check(!ended and length > 8 and length <= reply.written - position and header[0] == 4 and header[6] == id);
            id +%= 1;
            ended = header[1] == 1;
            @memcpy(answer_bytes[used..][0 .. length - 8], output[position + 8 ..][0 .. length - 8]);
            used += length - 8;
            position += length;
        }
        if (reply.blocked) return answer;
        if (!session.continuing() and sent == payload.len) break;
        try check(reply.consumed != 0 or reply.written != 0);
    }
    try check(ended or used == 0);
    try readAnswer(answer_bytes[0..used], &answer);
    return answer;
}

fn batchText(session: anytype, db: anytype, query: []const u8) !Answer {
    headers(&big_request);
    for (query, 0..) |byte, index| number(big_request[22 + index * 2 ..][0..2], byte);
    return exchange(session, db, 1, big_request[0 .. 22 + query.len * 2]);
}

fn open(session: *Session, db: *DB, id: u64) !void {
    db.initInPlace(&store, id);
    session.initInPlace();
    try connect(session, db);
}

/// Several statements, settings and transactions in one batch.
fn batches() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    try open(session, db, 1);
    // What drivers send right after LOGIN7.
    for ([_][]const u8{
        "SET TEXTSIZE 2147483647",
        "SET ANSI_NULLS ON; SET QUOTED_IDENTIFIER ON; SET ANSI_WARNINGS ON",
        "SET ANSI_NULLS, QUOTED_IDENTIFIER, ANSI_PADDING ON",
        "set transaction isolation level read committed",
        "SET CURSOR_CLOSE_ON_COMMIT OFF",
        "SET LOCK_TIMEOUT -1",
        "SET ROWCOUNT 0",
        "IF @@TRANCOUNT > 0 ROLLBACK TRAN",
        "USE ramsql",
        "",
    }) |setting| {
        const answer = try batchText(session, db, setting);
        try check(answer.errors == 0 and answer.dones >= 1 and answer.last_flags == 0);
    }
    try check((try batchText(session, db, "SET ROWCOUNT 5")).first_error == 40510);
    try check((try batchText(session, db, "USE [other]")).first_error == 911);
    const several = try batchText(session, db, "CREATE TABLE b (id INT PRIMARY KEY, v INT); INSERT INTO b VALUES (1, 10), (2, 20); SELECT id FROM b ORDER BY id; UPDATE b SET v = 0");
    try check(several.errors == 0 and several.dones == 4 and several.result_sets == 1 and several.rows == 2);
    try check(several.counts[1] == 2 and several.counts[2] == 2 and several.counts[3] == 2);
    // NOCOUNT drops the counts, not the rows.
    const quiet = try batchText(session, db, "SET NOCOUNT ON; UPDATE b SET v = 1; SELECT id FROM b; SET NOCOUNT OFF");
    try check(quiet.errors == 0 and quiet.rows == 2 and quiet.last_count == 0);
    // A constraint error ends its statement, not the batch.
    const goes_on = try batchText(session, db, "INSERT INTO b VALUES (1, 1); SELECT id FROM b WHERE id = 2");
    try check(goes_on.errors == 1 and goes_on.first_error == 2627 and goes_on.rows == 1 and goes_on.integers[0].? == 2);
    // A name error ends the batch.
    const stops = try batchText(session, db, "SELECT id FROM absent; SELECT id FROM b");
    try check(stops.errors == 1 and stops.first_error == 208 and stops.rows == 0 and stops.last_flags == 2);
    // BEGIN TRAN nests; only the outermost COMMIT ends the transaction.
    const nested = try batchText(session, db, "BEGIN TRAN; BEGIN TRAN; INSERT INTO b VALUES (3, 3); COMMIT TRAN");
    try check(nested.errors == 0 and nested.change_count == 1 and nested.changes[0] == 8 and db.transactionStatus() == 'T');
    const undone = try batchText(session, db, "ROLLBACK TRAN");
    try check(undone.errors == 0 and undone.changes[0] == 10 and db.transactionStatus() == 'I');
    try check((try batchText(session, db, "COMMIT TRAN")).first_error == 3902);
    try check((try batchText(session, db, "SELECT id FROM b")).rows == 2);
    // Implicit transactions: the first statement opens one.
    _ = try batchText(session, db, "SET IMPLICIT_TRANSACTIONS ON");
    const implicit = try batchText(session, db, "INSERT INTO b VALUES (4, 4)");
    try check(implicit.errors == 0 and implicit.changes[0] == 8 and db.transactionStatus() == 'T');
    try check((try batchText(session, db, "IF @@TRANCOUNT > 0 ROLLBACK TRAN")).changes[0] == 10);
    _ = try batchText(session, db, "SET IMPLICIT_TRANSACTIONS OFF");
    try check((try batchText(session, db, "SELECT id FROM b")).change_count == 0);
    // The error's line is the statement's line in the batch.
    const line = (try batchText(session, db, "SELECT 1;\nSELECT id\nFROM absent")).first_line;
    try check(line == 2);
    // The client hears how a transaction ended, whatever comes after it.
    const ended = try batchText(session, db, "BEGIN TRAN; ROLLBACK; SELECT 1; BEGIN TRAN; COMMIT; SELECT 2");
    try check(ended.errors == 0 and ended.rows == 2 and ended.change_count == 4);
    try same(ended.changes[0..4], &.{ 8, 10, 8, 9 });
    const undone_by_error = try batchText(session, db, "SET XACT_ABORT ON; BEGIN TRAN; INSERT INTO b VALUES (1, 1)");
    try check(undone_by_error.first_error == 2627 and undone_by_error.changes[1] == 10 and db.transactionStatus() == 'I');
    _ = try batchText(session, db, "SET XACT_ABORT OFF");
    // A handle of sp_prepare that T-SQL gives back.
    try check((try batchText(session, db, "EXEC sp_unprepare 77")).first_error == 8179);
}

/// sp_reset_connection on the next request (status bits 0x08 and 0x10).
fn connectionReset() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    try open(session, db, 1);
    _ = try batchText(session, db, "CREATE TABLE r (id INT PRIMARY KEY)");
    _ = try batchText(session, db, "SET NOCOUNT ON; BEGIN TRAN; INSERT INTO r VALUES (1)");
    try check(db.transactionStatus() == 'T' and session.front.nocount);
    headers(&big_request);
    const query = "SELECT id FROM r";
    for (query, 0..) |byte, index| number(big_request[22 + index * 2 ..][0..2], byte);
    const reset = try exchangeStatus(session, db, 1, big_request[0 .. 22 + query.len * 2], 1 | 0x08);
    // ENVCHANGE 18 answers the reset, 10 the transaction it rolled back.
    try check(reset.changes[0] == 18 and reset.errors == 0 and reset.rows == 0 and !session.front.nocount);
    try check(db.transactionStatus() == 'I');
    _ = try batchText(session, db, "BEGIN TRAN; INSERT INTO r VALUES (2)");
    headers(&big_request);
    for (query, 0..) |byte, index| number(big_request[22 + index * 2 ..][0..2], byte);
    const kept = try exchangeStatus(session, db, 1, big_request[0 .. 22 + query.len * 2], 1 | 0x10);
    try check(kept.changes[0] == 18 and kept.rows == 1 and db.transactionStatus() == 'T');
    _ = try batchText(session, db, "ROLLBACK TRAN");
}

/// Prepared handles, defaults, output parameters, several calls at once.
fn preparedCalls() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    try open(session, db, 1);
    _ = try batchText(session, db, "CREATE TABLE p (id INT PRIMARY KEY, v INT)");
    _ = try batchText(session, db, "INSERT INTO p VALUES (1, 10), (2, 20), (3, 30)");
    var builder: RpcBuilder = .{ .target = &big_request };
    // sp_prepare @handle OUTPUT, @params, @stmt, @options = 1 (metadata).
    headers(&big_request);
    builder.call(11);
    try builder.int("handle", null, 1); // as tedious names it
    try builder.text("", "@id INT", false);
    try builder.text("", "SELECT TOP (5) [v] FROM [dbo].[p] WHERE [id] = @id", false);
    try builder.int("", 1, 0);
    const prepared = try exchange(session, db, 3, big_request[0..builder.pos]);
    try check(prepared.errors == 0 and prepared.result_sets == 1 and prepared.rows == 0 and prepared.output_count == 1 and prepared.output_name == 6);
    try check(prepared.status.? == 0 and prepared.last_token == 0xfe);
    const handle = prepared.outputs[0].?;
    // Two sp_execute and one of an unknown handle in one request.
    builder = .{ .target = &big_request };
    headers(&big_request);
    for ([_]i64{ 1, 3 }) |id| {
        builder.call(12);
        try builder.int("", handle, 0);
        try builder.int("", id, 0);
        builder.numeric(0xff, 1);
    }
    builder.call(12);
    try builder.int("", handle + 1000, 0);
    try builder.int("", 1, 0);
    const executed = try exchange(session, db, 3, big_request[0..builder.pos]);
    try check(executed.result_sets == 2 and executed.rows == 2 and executed.integers[0].? == 10 and executed.integers[1].? == 30);
    try check(executed.errors == 1 and executed.first_error == 8179 and executed.last_token == 0xfe and executed.last_flags & 2 != 0);
    // sp_unprepare, and the handle is gone.
    for ([_]usize{ 0, 1 }) |errors| {
        builder = .{ .target = &big_request };
        headers(&big_request);
        builder.call(15);
        try builder.int("", handle, 0);
        const released = try exchange(session, db, 3, big_request[0..builder.pos]);
        try check(released.errors == errors);
    }
    // sp_prepexec prepares and runs.
    builder = .{ .target = &big_request };
    headers(&big_request);
    builder.call(13);
    try builder.int("", null, 1);
    try builder.text("", "@id INT", false);
    try builder.text("", "SELECT v FROM p WHERE id = @id", false);
    try builder.int("@id", 2, 0);
    const both = try exchange(session, db, 3, big_request[0..builder.pos]);
    try check(both.errors == 0 and both.integers[0].? == 20 and both.output_count == 1 and both.outputs[0].? != handle);
    // Output parameters: SET and SELECT assign them; @b keeps its default.
    builder = .{ .target = &big_request };
    try builder.begin("SET @a = @a * 2; SELECT @c = v, @a = @a + @b FROM p WHERE id = 3", "@a INT OUTPUT, @b INT = 5, @c INT OUTPUT");
    try builder.int("@a", 7, 1);
    try builder.int("@c", null, 1);
    const outputs = try exchange(session, db, 3, big_request[0..builder.pos]);
    try check(outputs.errors == 0 and outputs.result_sets == 0 and outputs.output_count == 2);
    try check(outputs.outputs[0].? == 19 and outputs.outputs[1].? == 30);
    // An unknown stored procedure.
    builder = .{ .target = &big_request };
    headers(&big_request);
    builder.numeric(7, 2);
    _ = try builder.unicode("no_proc");
    builder.numeric(0, 2);
    try check((try exchange(session, db, 3, big_request[0..builder.pos])).first_error == 2812);
}

/// 2,100 parameters run; one more is refused.
fn parameterLimit() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    try open(session, db, 1);
    const text = &struct { var static_fixture: [65536]u8 = undefined; }.static_fixture;
    for ([_]usize{ tds.max_parameters, tds.max_parameters + 1 }) |count| {
        var length: usize = 0;
        for (0..count) |index| {
            const piece = try std.fmt.bufPrint(text[length..], "{s}@P{d} INT", .{ if (index == 0) "" else ",", index + 1 });
            length += piece.len;
        }
        var statement: [64]u8 = undefined;
        var builder: RpcBuilder = .{ .target = &big_request };
        headers(&big_request);
        builder.call(10);
        try builder.text("", try std.fmt.bufPrint(&statement, "SELECT @P1 + @P{d}", .{count}), false);
        try builder.longText("", text[0..length]);
        for (0..count) |index| try builder.int("", @as(i64, @intCast(index + 1)), 0);
        const answer = try exchange(session, db, 3, big_request[0..builder.pos]);
        if (count == tds.max_parameters) {
            try check(answer.errors == 0 and answer.integers[0].? == 1 + @as(i64, @intCast(count)));
        } else try check(answer.errors == 1 and answer.first_error == 8623 and answer.rows == 0);
    }
}

/// Every type a client can bind comes back as itself.
fn typesBothWays() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    try open(session, db, 1);
    // TYPE_INFO and value (with its length) as the client sends them; the
    // answer's column has the same TYPE_INFO and value bytes.
    const Case = struct { declared: []const u8, info: []const u8, value: []const u8 };
    for ([_]Case{
        .{ .declared = "BIGINT", .info = &.{ 0x26, 8 }, .value = &.{ 8, 0, 0, 0, 0, 0, 0, 0, 0x80 } },
        .{ .declared = "BIT", .info = &.{ 0x68, 1 }, .value = &.{ 1, 1 } },
        .{ .declared = "FLOAT", .info = &.{ 0x6d, 8 }, .value = &.{ 8, 0, 0, 0, 0, 0, 0, 0xf8, 0x3f } },
        .{ .declared = "REAL", .info = &.{ 0x6d, 4 }, .value = &.{ 4, 0, 0, 0xc0, 0x3f } },
        .{ .declared = "DATE", .info = &.{0x28}, .value = &.{ 3, 0x07, 0x24, 0x0b } },
        .{ .declared = "UNIQUEIDENTIFIER", .info = &.{ 0x24, 16 }, .value = &.{ 16, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 } },
    }) |case| {
        var builder: RpcBuilder = .{ .target = &big_request };
        headers(&big_request);
        builder.call(10);
        try builder.text("", "SELECT @p AS v", false);
        var declaration: [64]u8 = undefined;
        try builder.text("", try std.fmt.bufPrint(&declaration, "@p {s}", .{case.declared}), false);
        try builder.name("@p");
        builder.bytes(case.info);
        builder.bytes(case.value);
        const reply = try flatten(try session.handle(db, packet(3, 1, 1, big_request[0..builder.pos]), &output));
        // COLMETADATA, one column: user type 4, flags 2, TYPE_INFO, 'v', ROW.
        try check(reply[0] == 0x81);
        try same(reply[9..][0..case.info.len], case.info);
        const row = 9 + case.info.len + 3;
        try check(reply[row] == 0xd1);
        try same(reply[row + 1 ..][0..case.value.len], case.value);
    }
    // NVARCHAR(4000) and VARBINARY(8000), short length forms.
    var builder: RpcBuilder = .{ .target = &big_request };
    headers(&big_request);
    builder.call(10);
    try builder.text("", "SELECT @n AS n, @b AS b, @m AS m", false);
    try builder.text("", "@n NVARCHAR(4000), @b VARBINARY(8000), @m MONEY", false);
    try builder.name("@n");
    builder.bytes(&.{ 0xe7, 0x40, 0x1f, 9, 4, 0xd0, 0, 0x34, 4, 0, 0xd0, 0x05, 'x', 0 });
    try builder.name("@b");
    builder.bytes(&.{ 0xa5, 0x40, 0x1f, 3, 0, 0, 0xff, 7 });
    try builder.name("@m");
    builder.bytes(&.{ 0x6e, 8, 8, 0xff, 0xff, 0xff, 0xff, 0xf0, 0xd8, 0xff, 0xff }); // -1.0000
    const mixed = try exchange(session, db, 3, big_request[0..builder.pos]);
    try check(mixed.errors == 0 and mixed.rows == 1);
    try check(std.mem.indexOf(u8, &answer_bytes, &.{ 0xd0, 0x05, 'x', 0 }) != null);
    try check(std.mem.indexOf(u8, &answer_bytes, &.{ 0, 0xff, 7 }) != null);
    // A table-valued parameter is refused before anything runs.
    builder = .{ .target = &big_request };
    try builder.begin("SELECT 1", "@v INT");
    try builder.name("@v");
    builder.bytes(&.{ 0xf3, 0, 0, 0, 0, 0 });
    const refused = try exchange(session, db, 3, big_request[0..builder.pos]);
    try check(refused.errors == 1 and refused.rows == 0);
    // Mostly NULL rows of 8 columns or more come as NBCROW.
    const compact = try batchText(session, db, "SELECT CAST(NULL AS INT), NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 5");
    try check(compact.compact_rows == 1 and compact.integers[0] == null);
}

/// API server cursors: static and forward only.
fn serverCursors() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    try open(session, db, 1);
    _ = try batchText(session, db, "CREATE TABLE c (id INT PRIMARY KEY)");
    _ = try batchText(session, db, "INSERT INTO c VALUES (1), (2), (3), (4)");
    const Step = struct { fetch: i64, row: i64 = 0, count: i64, first: i64, rows: usize };
    for ([_]i64{ 8, 4 }) |scroll| {
        var builder: RpcBuilder = .{ .target = &big_request };
        headers(&big_request);
        builder.call(2);
        try builder.int("", null, 1);
        try builder.text("", "SELECT TOP (10) [id] FROM [dbo].[c] ORDER BY [id]", false);
        try builder.int("", scroll, 1);
        try builder.int("", 1, 1);
        try builder.int("", 0, 1);
        const opened = try exchange(session, db, 3, big_request[0..builder.pos]);
        try check(opened.errors == 0 and opened.result_sets == 1 and opened.rows == 0 and opened.output_count == 4);
        // A read only cursor over c's key; ROWSTAT is a hidden expression.
        try check(opened.flags[0] & 0x400c == 0x4000 and opened.flags[1] == 0 and opened.tables == 1 and opened.origins == 2);
        try check(opened.origin_status[0] == 8 and opened.origin_status[1] == 0x14 and opened.order_count == 1 and opened.order[0] == 1);
        const cursor = opened.outputs[0].?;
        try check(cursor != 0 and opened.outputs[1].? == scroll and opened.outputs[2].? == 1);
        try check(opened.outputs[3].? == (if (scroll == 8) @as(i64, 4) else -1));
        const static_steps = [_]Step{
            .{ .fetch = 2, .count = 3, .first = 1, .rows = 3 },
            .{ .fetch = 2, .count = 3, .first = 4, .rows = 1 },
            .{ .fetch = 2, .count = 3, .first = 0, .rows = 0 },
            .{ .fetch = 8, .count = 2, .first = 3, .rows = 2 },
            .{ .fetch = 4, .count = 1, .first = 2, .rows = 1 },
            .{ .fetch = 0x10, .row = 2, .count = 2, .first = 2, .rows = 2 },
            .{ .fetch = 0x20, .row = 1, .count = 1, .first = 3, .rows = 1 },
            .{ .fetch = 1, .count = 4, .first = 1, .rows = 4 },
        };
        const steps: []const Step = if (scroll == 8) &static_steps else static_steps[0..3];
        for (steps) |step| {
            builder = .{ .target = &big_request };
            headers(&big_request);
            builder.call(7);
            try builder.int("", cursor, 0);
            try builder.int("", step.fetch, 0);
            try builder.int("", step.row, 0);
            try builder.int("", step.count, 0);
            const fetched = try exchange(session, db, 3, big_request[0..builder.pos]);
            try check(fetched.errors == 0 and fetched.rows == step.rows and fetched.last_token == 0xfe);
            if (step.rows != 0) try check(fetched.integers[0].? == step.first);
        }
        for ([_]u32{ 0, 16916 }) |wanted| {
            builder = .{ .target = &big_request };
            headers(&big_request);
            builder.call(9);
            try builder.int("", cursor, 0);
            try check((try exchange(session, db, 3, big_request[0..builder.pos])).first_error == wanted);
        }
    }
}

/// INSERT BULK and its rows, cut anywhere.
fn bulkLoad() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    try open(session, db, 1);
    _ = try batchText(session, db, "CREATE TABLE loaded (id INT PRIMARY KEY, name NVARCHAR(MAX))");
    const stream = [_]u8{
        0x81, 2, 0, // two columns
        0, 0, 0, 0, 0, 0, 0x26, 4, 2, 'i', 0, 'd', 0, // INT
        0, 0, 0, 0, 1, 0, 0xe7, 20, 0, 9, 4, 0xd0, 0, 0x34, 1, 'n', 0, // NVARCHAR(10)
        0xd1, 4, 1, 0, 0, 0, 4, 0, 'a', 0, '\\', 0,
        0xd1, 4, 2, 0, 0, 0, 0xff, 0xff,
        0xd2, 2, 4, 3, 0, 0, 0,
        0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    };
    for (0..stream.len) |cut| {
        const ready = try batchText(session, db, "INSERT BULK [dbo].[loaded] ([id] int, [name] nvarchar(10) COLLATE Latin1_General_CI_AS) WITH (TABLOCK, KEEP_NULLS)");
        try check(ready.errors == 0 and ready.dones == 1);
        if (cut != 0) {
            const part = try session.handle(db, packet(7, 0, 1, stream[0..cut]), &output);
            try check(part.consumed == cut + 8 and part.written == 0 and !session.continuing());
        }
        const done = try exchange(session, db, 7, stream[cut..]);
        try check(done.errors == 0 and done.last_count == 3 and db.transactionStatus() == 'I');
        const rows = try batchText(session, db, "SELECT id FROM loaded WHERE name IS NULL ORDER BY id");
        try check(rows.rows == 2 and rows.integers[0].? == 2 and rows.integers[1].? == 3);
        try check((try batchText(session, db, "SELECT id FROM loaded WHERE name = 'a\\'")).rows == 1);
        try check((try batchText(session, db, "DELETE FROM loaded")).last_count == 3);
    }
    // SqlBulkCopy's DONE has a row count of 4 bytes.
    _ = try batchText(session, db, "INSERT BULK loaded (id int, name nvarchar(10))");
    try check((try exchange(session, db, 7, stream[0 .. stream.len - 4])).last_count == 3);
    try check((try batchText(session, db, "DELETE FROM loaded")).last_count == 3);
    // A failed row rolls the whole load back; the connection goes on.
    _ = try batchText(session, db, "INSERT INTO loaded VALUES (2, 'there')");
    _ = try batchText(session, db, "INSERT BULK loaded (id int, name nvarchar(10))");
    const failed = try exchange(session, db, 7, &stream);
    try check(failed.errors == 1 and failed.first_error == 2627);
    try check((try batchText(session, db, "SELECT id FROM loaded")).rows == 1);
    // Unknown columns are the INSERT BULK statement's own error, and rows
    // without one are a protocol error.
    try check((try batchText(session, db, "INSERT BULK loaded (nope int)")).first_error == 207);
    try check((try exchange(session, db, 7, &stream)).first_error == 4002);
    try check((try batchText(session, db, "SELECT id FROM loaded")).rows == 1);
}

/// Attention ends a statement parked on a lock, and an idle session
/// answers one too.
fn attentionAndSavepoints() !void {
    fresh();
    const first = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const second = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const a = &struct { var static_fixture: Session = undefined; }.static_fixture;
    const b = &struct { var static_fixture: Session = undefined; }.static_fixture;
    try open(a, first, 1);
    try open(b, second, 2);
    _ = try batchText(a, first, "CREATE TABLE l (id INT PRIMARY KEY, v INT)");
    _ = try batchText(a, first, "INSERT INTO l VALUES (1, 1)");
    _ = try batchText(a, first, "BEGIN TRAN; UPDATE l SET v = 2");
    _ = try batchText(b, second, "UPDATE l SET v = 3; SELECT v FROM l");
    try check(second.blocked() and b.continuing());
    // Two messages, each of one packet: the end of the canceled request's
    // and the acknowledgement.
    const canceled = try b.handle(second, packet(6, 1, 1, &.{}), &output);
    try check(canceled.written == 2 * 21);
    for ([_]u8{ 2, 0x20 }, 0..) |state, index| {
        const message = output[index * 21 ..][0..21];
        try check(message[0] == 4 and message[1] == 1 and message[3] == 21 and message[6] == 1 and message[8] == 0xfd and message[9] == state);
    }
    try check(!second.blocked() and !b.continuing() and second.transactionStatus() == 'I');
    try check((try batchText(b, second, "SELECT v FROM l")).integers[0].? == 1);
    _ = try batchText(a, first, "COMMIT TRAN");
    try check((try batchText(b, second, "SELECT v FROM l")).integers[0].? == 2);
    // Transaction manager: begin, save, change, roll back to it, commit
    // and begin the next one at once.
    const Request = struct { body: []const u8, change: u8 };
    for ([_]Request{
        .{ .body = &.{ 5, 0, 2, 0 }, .change = 8 },
        .{ .body = &.{ 9, 0, 2, 's', 0, 'p', 0 }, .change = 0 },
        .{ .body = &.{}, .change = 0 },
        .{ .body = &.{ 8, 0, 2, 's', 0, 'p', 0, 0 }, .change = 0 },
        .{ .body = &.{ 7, 0, 0, 1, 2, 0 }, .change = 9 },
        .{ .body = &.{ 7, 0, 0, 0 }, .change = 9 },
    }) |step| {
        if (step.body.len == 0) {
            _ = try batchText(a, first, "UPDATE l SET v = 9");
            continue;
        }
        headers(&big_request);
        @memcpy(big_request[22..][0..step.body.len], step.body);
        const answer = try exchange(a, first, 0x0e, big_request[0 .. 22 + step.body.len]);
        try check(answer.errors == 0 and answer.changes[0] == step.change);
    }
    try check(first.transactionStatus() == 'I');
    try check((try batchText(b, second, "SELECT v FROM l")).integers[0].? == 2);
}

/// An answer larger than the output buffer comes in parts.
fn answersInParts() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    try open(session, db, 1);
    const statement = "SELECT @a,@a,@a,@a,@a,@a,@a,@a,@a,@a;";
    const count = 3000;
    const text = &struct { var static_fixture: [statement.len * count]u8 = undefined; }.static_fixture;
    for (0..count) |index| @memcpy(text[index * statement.len ..][0..statement.len], statement);
    var builder: RpcBuilder = .{ .target = &big_request };
    headers(&big_request);
    builder.call(10);
    try builder.longText("", text);
    try builder.text("", "@a NVARCHAR(60)", false);
    try builder.text("@a", "x" ** 60, false);
    const answer = try exchange(session, db, 3, big_request[0..builder.pos]);
    try check(answer.errors == 0 and answer.result_sets == count and answer.rows == count and answer.parts > 1);
    // tedious names sp_executesql's own arguments its own way.
    var named: RpcBuilder = .{ .target = &big_request };
    headers(&big_request);
    named.call(10);
    try named.text("@statement", "SELECT @a", false);
    try named.text("@params", "@a NVARCHAR(60)", false);
    try named.text("@a", "x", false);
    const other = try exchange(session, db, 3, big_request[0..named.pos]);
    try check(other.errors == 0 and other.rows == 1);
}

/// sp_describe_first_result_set and sp_describe_undeclared_parameters.
fn descriptions() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    try open(session, db, 1);
    _ = try batchText(session, db, "CREATE TABLE d (id INT PRIMARY KEY, name NVARCHAR(MAX))");
    _ = try batchText(session, db, "INSERT INTO d VALUES (1, 'x')");
    // SET FMTONLY: columns only, and nothing runs.
    const shape = try batchText(session, db, "SET FMTONLY ON SELECT * FROM d SET FMTONLY OFF");
    try check(shape.errors == 0 and shape.result_sets == 1 and shape.rows == 0);
    // The columns' flags are known then, without their table.
    try check(shape.flags[0] == 4 and shape.flags[1] == 5 and shape.tables == 0 and shape.origins == 0);
    _ = try batchText(session, db, "SET FMTONLY ON");
    const unrun = try batchText(session, db, "DELETE FROM d SET FMTONLY OFF");
    try check(unrun.errors == 0 and unrun.last_count == 0);
    try check((try batchText(session, db, "SELECT id FROM d")).rows == 1);
    for ([_][]const u8{ "sp_describe_first_result_set", "sys.sp_describe_undeclared_parameters" }, [_][]const u8{ "SELECT TOP (1) [id], [name] FROM [dbo].[d]", "SELECT [id] FROM [dbo].[d] WHERE [id] = @x AND [name] = @y" }) |procedure, text| {
        var builder: RpcBuilder = .{ .target = &big_request };
        headers(&big_request);
        builder.numeric(procedure.len, 2);
        _ = try builder.unicode(procedure);
        builder.numeric(0, 2);
        try builder.text("", text, false);
        const answer = try exchange(session, db, 3, big_request[0..builder.pos]);
        try check(answer.errors == 0 and answer.result_sets == 1 and answer.rows == 2 and answer.last_token == 0xfe);
    }
}

/// `text` as UTF-16 in the last answer.
fn answered(text: []const u8) bool {
    var units: [256]u8 = undefined;
    for (text, 0..) |byte, index| number(units[index * 2 ..][0..2], byte);
    return std.mem.indexOf(u8, &answer_bytes, units[0 .. text.len * 2]) != null;
}

/// Browse mode: the tables, keys and order behind the columns.
fn browseMode() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    try open(session, db, 1);
    _ = try batchText(session, db, "CREATE TABLE b (id INT IDENTITY PRIMARY KEY, v INT, twice AS (v * 2) PERSISTED)");
    _ = try batchText(session, db, "CREATE TABLE two (a INT, b INT, PRIMARY KEY (a, b))");
    try check((try batchText(session, db, "INSERT INTO b (v) VALUES (5)")).errors == 0);
    // A plain SELECT does not ask for origins and says so.
    const plain = try batchText(session, db, "SELECT id FROM b ORDER BY id");
    try check(plain.rows == 1 and plain.flags[0] == 8 and plain.tables == 0 and plain.origins == 0 and plain.order_count == 0);
    const all = try batchText(session, db, "SELECT id, v AS other, twice, v + 1 AS more FROM b ORDER BY v DESC, id FOR BROWSE");
    try check(all.errors == 0 and all.rows == 1 and all.tables == 1 and all.origins == 4);
    try check(all.flags[0] == 0x4010 and all.flags[1] == 5 and all.flags[2] == 0x21 and all.flags[3] == 1);
    try check(all.origin_status[0] == 8 and all.origin_status[1] == 0x20 and all.origin_status[2] == 0 and all.origin_status[3] == 4);
    try check(all.order_count == 2 and all.order[0] == 2 and all.order[1] == 1);
    // Half a key identifies nothing.
    const half = try batchText(session, db, "SELECT a FROM two FOR BROWSE");
    try check(half.errors == 0 and half.flags[0] == 4 and half.origin_status[0] == 0);
    const whole = try batchText(session, db, "SELECT b, a FROM two FOR BROWSE");
    try check(whole.flags[0] == 0x4004 and whole.flags[1] == 0x4004 and whole.origin_status[0] == 8 and whole.origin_status[1] == 8);
    // SqlClient's CommandBehavior.KeyInfo writes no semicolon at the end.
    const option = try batchText(session, db, "SET NO_BROWSETABLE ON; SELECT v FROM b SET NO_BROWSETABLE OFF");
    try check(option.errors == 0 and option.rows == 1 and option.tables == 1 and option.flags[0] == 5);
    try check((try batchText(session, db, "SELECT v FROM b")).tables == 0);
    // sp_describe_first_result_set: the source only when asked for.
    for ([_]i64{ 0, 1 }) |mode| {
        const procedure = "sp_describe_first_result_set";
        var builder: RpcBuilder = .{ .target = &big_request };
        headers(&big_request);
        builder.numeric(procedure.len, 2);
        _ = try builder.unicode(procedure);
        builder.numeric(0, 2);
        try builder.text("", "SELECT id, v AS other FROM b", false);
        try builder.text("", null, false);
        try builder.int("", mode, 0);
        @memset(&answer_bytes, 0);
        const answer = try exchange(session, db, 3, big_request[0..builder.pos]);
        try check(answer.errors == 0 and answer.rows == 2 and answered("dbo") == (mode == 1));
    }
}

/// The batches SqlBulkCopy sends before a load: old drivers, the newest
/// without catalog discovery, version 7 and version 8.
fn bulkCopyBatches() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    try open(session, db, 1);
    _ = try batchText(session, db, "CREATE TABLE copied (id INT IDENTITY PRIMARY KEY, name NVARCHAR(MAX))");
    const tail = "SET FMTONLY OFF;\nEXEC ..sp_tablecollations_100 N'[dbo].[copied]';";
    const forms = [_][]const u8{
        "select @@trancount; SET FMTONLY ON select * from [dbo].[copied] SET FMTONLY OFF exec ..sp_tablecollations_90 N'[dbo].[copied]'",
        "SELECT @@TRANCOUNT;\nSET FMTONLY ON;\nSELECT * FROM [dbo].[copied];\n" ++ tail,
        "SELECT @@TRANCOUNT;\nDECLARE @Column_Names NVARCHAR(MAX) = NULL;\n" ++
            "IF EXISTS (SELECT TOP 1 * FROM sys.all_columns WHERE [object_id] = OBJECT_ID('sys.all_columns') AND [name] = 'graph_type')\n" ++
            "BEGIN\n SELECT @Column_Names = COALESCE(@Column_Names + ', ', '') + QUOTENAME([name]) FROM [sys].[all_columns] WHERE [object_id] = OBJECT_ID('[dbo].[copied]');\nEND\n" ++
            "SELECT @Column_Names = COALESCE(@Column_Names, '*');\nSET FMTONLY ON;\nEXEC(N'SELECT ' + @Column_Names + N' FROM [dbo].[copied]');\n" ++ tail,
        "SELECT @@TRANCOUNT;\nDECLARE @Object_ID INT = OBJECT_ID('[dbo].[copied]');\nDECLARE @Column_Name_Query NVARCHAR(MAX);\nDECLARE @Column_Names NVARCHAR(MAX) = NULL;\n" ++
            "SET @Column_Name_Query = 'SELECT 1';\nIF EXISTS (SELECT TOP 1 * FROM [sys].[all_columns])\nBEGIN\n" ++
            "EXEC sp_executesql @Column_Name_Query, N'@Object_ID INT', @Object_ID = @Object_ID;\nEND\n" ++
            "SET FMTONLY ON;\nEXEC(N'SELECT ' + @Column_Names + N' FROM [dbo].[copied]');\n" ++ tail,
    };
    for (forms) |text| {
        const answer = try batchText(session, db, text);
        // The count, the columns (none of their rows) and two collations.
        try check(answer.errors == 0 and answer.result_sets == 3 and answer.rows == 3 and answer.integers[0].? == 0);
        try check(answer.integers[1].? == 1 and answer.integers[2].? == 2 and !session.front.format_only);
    }
    // The metadata alone tells the driver which column is the identity.
    const shape = try batchText(session, db, "SET FMTONLY ON SELECT * FROM copied SET FMTONLY OFF");
    try check(shape.flags[0] == 0x10 and shape.flags[1] == 5);
    // @@TRANCOUNT is the session's count.
    try check((try batchText(session, db, "BEGIN TRAN; BEGIN TRAN; SELECT @@TRANCOUNT")).integers[0].? == 2);
    try check((try batchText(session, db, "ROLLBACK; SELECT @@TRANCOUNT;")).integers[0].? == 0);
    // No such table, no rows; and a batch that does more does all of it.
    try check((try batchText(session, db, "EXEC ..sp_tablecollations_100 N'[missing]'")).rows == 0);
    _ = try batchText(session, db, "INSERT copied (name) VALUES (N'x')");
    const other = "SELECT @@TRANCOUNT; DELETE FROM copied; DECLARE @Column_Names NVARCHAR(MAX); SELECT TOP 1 OBJECT_ID('copied') FROM sys.all_columns; " ++
        "SET FMTONLY ON; EXEC(N'SELECT ' + @Column_Names + N' FROM copied'); SET FMTONLY OFF; EXEC ..sp_tablecollations_100 N'copied'";
    const all = try batchText(session, db, other);
    try check(all.errors == 0 and all.rows == 4 and !session.front.format_only);
    try check((try batchText(session, db, "SELECT COUNT(*) FROM copied")).integers[0].? == 0);
}

/// LOGIN7's client names, and the database the login says it is in.
fn clientNames() !void {
    fresh();
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 1);
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try check(try session.begin(&output) == 0);
    _ = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    var buffer: [256]u8 = undefined;
    var length = login(&buffer, 0, "ramsql").len;
    inline for (.{ .{ 36, "station" }, .{ 48, "loader" } }) |item| {
        number(buffer[item[0]..][0..2], length);
        number(buffer[item[0] + 2 ..][0..2], item[1].len);
        for (item[1]) |byte| {
            number(buffer[length..][0..2], byte);
            length += 2;
        }
    }
    number(buffer[0..4], length);
    try check((try flatten(try session.handle(db, packet(0x10, 1, 1, buffer[0..length]), &output)))[0] == 0xad);
    try check((try execute(session, db, "SELECT HOST_NAME(), APP_NAME(), DB_NAME()"))[0] == 0x81);
    try same(session.result.row(0)[0].text.slice(), "station");
    try same(session.result.row(0)[1].text.slice(), "loader");
    try same(session.result.row(0)[2].text.slice(), "ramsql");
    try check((try batchText(session, db, "USE [RamSQL]")).errors == 0);
}

/// A connection with a T-SQL front end: a runner that plays a script and
/// keeps what the session declared.
const FrontDB = struct {
    inner: DB,
    pub const Result = DB.Result;
    pub const runs_tsql = true;
    pub const TsqlRunner = ScriptRunner;
    pub fn execute(self: *FrontDB, source: []const u8, result: *Result) !void {
        try self.inner.execute(source, result);
    }
    pub fn bindAuthenticatedRole(self: *FrontDB, identity: anytype) !void {
        try self.inner.bindAuthenticatedRole(identity);
    }
};
const FrontSession = tds.Session(FrontDB);

const ScriptRunner = struct {
    pub const Scratch = struct { bytes: [64]u8 };
    const Words = struct {
        bytes: []const u8 = "",
        pub fn slice(self: *const Words) []const u8 {
            return self.bytes;
        }
    };
    const Failure = struct { number: i32, severity: u8, state: u8 = 1, line: u32 = 1, message: Words, procedure: Words = .{} };
    const Event = union(enum) {
        rows, done: struct { count: ?u64 }, message: *const Failure, failure: *const Failure, return_status: i32,
        statement: struct { text: []const u8, browse: bool, last: bool }, unprepare: i64, transaction: bool, paused, finished,
    };
    pub const Buffers = struct { text: *[65536]u8, values: *[65536]u8, sources: *[65536]u8 };
    const Request = struct { buffers: Buffers, scoped: bool = false, preview: bool = false, undeclared: bool = false };
    pub const Saved = void;
    const Isolation = enum {
        read_committed, repeatable_read, serializable,
        pub fn begin(_: Isolation) []const u8 {
            return "BEGIN";
        }
    };
    const Kept = struct {
        bytes: [96]u8 = undefined,
        len: usize = 0,
        absent: bool = false,
        pub fn set(self: *Kept, what: []const u8) void {
            self.keep(what);
        }
        fn keep(self: *Kept, what: ?[]const u8) void {
            const given = what orelse "";
            self.absent = what == null;
            self.len = @min(given.len, self.bytes.len);
            @memcpy(self.bytes[0..self.len], given[0..self.len]);
        }
        fn slice(self: *const Kept) []const u8 {
            return self.bytes[0..self.len];
        }
    };
    source: Kept = .{},
    names: [4]Kept = @splat(.{}),
    kinds: [4]Kept = @splat(.{}),
    values: [4]Kept = @splat(.{}),
    count: usize = 0,
    step: usize = 0,
    trancount: u32 = 0,
    isolation: Isolation = .read_committed,
    text_size: i32 = 0x7fffffff,
    nocount: bool = false,
    close_cursors: bool = false,
    known: bool = false,
    undeclared_count: usize = 0,
    workstation: Kept = .{},
    application: Kept = .{},
    failure: Failure = .{ .number = 0, .severity = 0, .message = .{} },

    pub fn start(self: *ScriptRunner, _: *FrontDB, source: []const u8, asked: Request) void {
        // The session lends what no byte of its own is read from.
        @memset(asked.buffers.values, 0xaa);
        @memset(asked.buffers.sources, 0xaa);
        self.source.keep(source);
        self.count = 0;
        self.step = 0;
    }
    pub fn declare(self: *ScriptRunner, name: []const u8, type_text: []const u8, given: ?[]const u8) error{TooMany}!void {
        if (self.count == self.names.len) return error.TooMany;
        self.names[self.count].keep(name);
        self.kinds[self.count].keep(type_text);
        self.values[self.count].keep(given);
        self.count += 1;
    }
    /// The name comes without its @.
    pub fn parameterAt(self: *const ScriptRunner, index: usize) struct { name: []const u8, text: ?[]const u8 } {
        const kept = &self.values[index];
        return .{ .name = self.names[index].slice()[1..], .text = if (kept.absent) null else kept.slice() };
    }
    pub fn undeclaredName(_: *const ScriptRunner, _: usize) []const u8 {
        return "";
    }
    pub fn open(_: *ScriptRunner, _: *FrontDB) void {}
    pub fn close(_: *FrontDB, _: void) void {}
    pub fn clean(_: *FrontDB.Result) void {}
    pub fn next(self: *ScriptRunner, conn: *FrontDB, _: *Scratch, result: *FrontDB.Result) error{WouldBlock}!Event {
        const calls = std.mem.startsWith(u8, self.source.slice(), "EXEC work");
        const step = self.step;
        self.step += 1;
        if (std.mem.startsWith(u8, self.source.slice(), "EXEC broken")) {
            if (step != 0) return .finished;
            self.failure = .{ .number = 50001, .severity = 16, .message = .{ .bytes = "broken" } };
            return .{ .failure = &self.failure };
        }
        switch (step) {
            0 => {
                conn.execute("SELECT 7 AS id", result) catch return .finished;
                return .rows;
            },
            1 => return .{ .done = .{ .count = 1 } },
            2 => {
                if (!calls) return .finished;
                self.failure = .{ .number = 0, .severity = 0, .message = .{ .bytes = "said" } };
                return .{ .message = &self.failure };
            },
            3 => return .paused,
            4 => return .{ .return_status = 5 },
            else => {
                if (self.count > 1) self.values[1].keep("12");
                return .finished;
            },
        }
    }
    pub fn moreRows(_: *ScriptRunner, _: *FrontDB, _: *Scratch, _: *FrontDB.Result) bool {
        return false;
    }
    pub fn cancel(_: *ScriptRunner, _: *FrontDB) void {}
    pub fn reset(_: *ScriptRunner, _: *FrontDB, _: bool) void {}
};

/// Batches and procedure calls through a T-SQL runner: its events as
/// tokens, arguments as variables, OUTPUT values as return parameters.
fn frontEnd() !void {
    fresh();
    const db = &struct { var static_fixture: FrontDB = undefined; }.static_fixture;
    db.inner.initInPlace(&store, 1);
    const session = &struct { var static_fixture: FrontSession = undefined; }.static_fixture;
    session.initInPlace();
    try connect(session, db);
    const plain = try batchText(session, db, "PRINT 'anything'");
    try same(session.front.source.slice(), "PRINT 'anything'");
    try check(plain.errors == 0 and plain.rows == 1 and plain.integers[0].? == 7 and plain.dones == 1 and plain.last_count == 1);
    for ([_][]const u8{ "work", "broken" }) |procedure| {
        var builder: RpcBuilder = .{ .target = &big_request };
        headers(&big_request);
        builder.numeric(procedure.len, 2);
        _ = try builder.unicode(procedure);
        builder.numeric(0, 2);
        try builder.int("", -3, 0);
        try builder.int("@b", null, 1);
        try builder.text("@c", "it's", false);
        const answer = try exchange(session, db, 3, big_request[0..builder.pos]);
        const front = &session.front;
        try check(front.count == 3 and answer.last_token == 0xfe);
        try same(front.source.slice()[5 + procedure.len ..], " @_argument1, @b = @b OUTPUT, @c = @c");
        try same(front.names[0].slice(), "@_argument1");
        try same(front.kinds[0].slice(), "INT");
        try same(front.values[0].slice(), "-3");
        try same(front.kinds[2].slice(), "NVARCHAR(MAX)");
        try same(front.values[2].slice(), "it's");
        if (procedure.len == 4) {
            try check(answer.errors == 0 and answer.rows == 1 and answer.infos == 1 and answer.status.? == 5);
            try check(answer.output_count == 1 and answer.outputs[0].? == 12 and answer.last_flags & 2 == 0);
        } else {
            try check(answer.first_error == 50001 and answer.errors == 1 and answer.output_count == 0 and answer.last_flags & 2 != 0);
            try check(front.values[1].absent);
        }
    }
}

/// LOGIN7 with a SQL login: user (offset 40) and obfuscated password (44).
fn passwordLogin(buffer: []u8, user: []const u8, password: []const u8) []const u8 {
    const length = 94 + user.len * 2 + password.len * 2;
    @memset(buffer[0..length], 0);
    number(buffer[0..4], length);
    number(buffer[4..8], 0x74000004);
    number(buffer[8..12], 4096);
    inline for (.{ 36, 40, 44, 48, 52, 60, 64, 68, 82, 86 }) |offset| number(buffer[offset..][0..2], 94);
    number(buffer[40..42], 94);
    number(buffer[42..44], user.len);
    for (user, 0..) |byte, index| buffer[94 + index * 2] = byte;
    const start = 94 + user.len * 2;
    number(buffer[44..46], start);
    number(buffer[46..48], password.len);
    for (password, 0..) |byte, index| {
        // Obfuscate: swap nibbles, then XOR 0xA5 (MS-TDS 2.2.6.4).
        for ([_]u8{ byte, 0 }, 0..) |unit, half| {
            const swapped = (unit << 4) | (unit >> 4);
            buffer[start + index * 2 + half] = swapped ^ 0xa5;
        }
    }
    return buffer[0..length];
}

fn preloginWith(encryption: u8) [18]u8 {
    var bytes = prelogin;
    bytes[17] = encryption;
    return bytes;
}

fn passwordAuthentication() !void {
    // Deobfuscation inverts the client's nibble swap and XOR.
    var obfuscated: [4]u8 = undefined;
    for ("aZ\x00\xff", 0..) |byte, index| obfuscated[index] = ((byte << 4) | (byte >> 4)) ^ 0xa5;
    var plain: [4]u8 = undefined;
    tds.deobfuscate(&obfuscated, &plain);
    try same(&plain, "aZ\x00\xff");

    var salt: [16]u8 = undefined;
    for (&salt, 0..) |*byte, index| byte.* = @intCast(index + 1);
    const verifiers = [_]scram.Verifier{ try scram.Verifier.fromPassword("app", "s3cret-pass", &salt, 4096) };
    const credentials = try scram.Credentials.init(&verifiers, @splat(7));
    const auth: tds.Authentication = .{ .source = scram.Source.fromCredentials(&credentials) };
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    var buffer: [512]u8 = undefined;
    for ([_]struct { user: []const u8, password: []const u8, ok: bool }{
        .{ .user = "app", .password = "s3cret-pass", .ok = true },
        .{ .user = "app", .password = "wrong-pass", .ok = false },
        .{ .user = "ghost", .password = "s3cret-pass", .ok = false },
        .{ .user = "app", .password = "", .ok = false },
    }) |case| {
        fresh();
        db.initInPlace(&store, 1);
        session.initInPlace();
        try session.configureAuthentication(auth);
        try session.offerEncryption();
        try check(session.awaitingPrelogin());
        const pre = try session.handle(db, packet(0x12, 1, 0, &preloginWith(1)), &output);
        const body = try flatten(pre);
        try check(pre.start_tls and !pre.close and body[22] == 1 and session.encrypted);
        const reply = try session.handle(db, packet(0x10, 1, 1, passwordLogin(&buffer, case.user, case.password)), &output);
        const answer = try flatten(reply);
        try check(reply.close == !case.ok and !reply.start_tls);
        if (case.ok) try check(answer[0] == 0xad) else try check(answer[0] == 0xaa and answer[3] == 0x18 and answer[4] == 0x48);
    }
    // ENCRYPT_OFF still encrypts the whole session (server ENCRYPT_REQ).
    session.initInPlace();
    try session.configureAuthentication(auth);
    try session.offerEncryption();
    const off = try session.handle(db, packet(0x12, 1, 0, &preloginWith(0)), &output);
    try check(off.start_tls and (try flatten(off))[22] == 3);
    // A client that cannot encrypt is refused before it sends a password.
    session.initInPlace();
    try session.configureAuthentication(auth);
    try session.offerEncryption();
    const refused = try session.handle(db, packet(0x12, 1, 0, &preloginWith(2)), &output);
    try check(refused.close and !refused.start_tls and (try flatten(refused))[22] == 3);
    // Without TLS the password login itself is refused.
    fresh();
    db.initInPlace(&store, 1);
    session.initInPlace();
    try session.configureAuthentication(auth);
    _ = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    const cleartext = try session.handle(db, packet(0x10, 1, 1, passwordLogin(&buffer, "app", "s3cret-pass")), &output);
    try check(cleartext.close and (try flatten(cleartext))[0] == 0xaa);
    // TDS 8 strict: TLS came first; PRELOGIN negotiates nothing further.
    fresh();
    db.initInPlace(&store, 1);
    session.initInPlace();
    try session.configureAuthentication(auth);
    try session.offerEncryption();
    try session.enterStrict();
    try check(!session.awaitingPrelogin());
    const strict = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    try check(!strict.start_tls and !strict.close and (try flatten(strict))[22] == 2);
    const strict_login = try session.handle(db, packet(0x10, 1, 1, passwordLogin(&buffer, "app", "s3cret-pass")), &output);
    try check(!strict_login.close and (try flatten(strict_login))[0] == 0xad);
    // Local trust is unchanged: a password is refused.
    fresh();
    db.initInPlace(&store, 1);
    session.initInPlace();
    _ = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    const trust = try session.handle(db, packet(0x10, 1, 1, passwordLogin(&buffer, "app", "s3cret-pass")), &output);
    try check(trust.close);
}

var catalog_entropy: u8 = 0;
fn catalogEntropy(out: []u8) bool {
    for (out) |*byte| {
        catalog_entropy +%= 1;
        byte.* = catalog_entropy;
    }
    return true;
}
var catalog_sessions: usize = 0;
fn catalogSessions(_: *const Store, _: u32) usize {
    return catalog_sessions;
}
var catalog_setting: [64]u8 = undefined;
var catalog_setting_len: usize = 0;

/// One encrypted LOGIN7 against `store` (not reset): 0 for a login, else
/// the ERROR token's number.
fn catalogLogin(auth: tds.Authentication, user: []const u8, password: []const u8) !u32 {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.initInPlace(&store, 2);
    defer db.disconnect();
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.initInPlace();
    try session.configureAuthentication(auth);
    try session.offerEncryption();
    const pre = try session.handle(db, packet(0x12, 1, 0, &preloginWith(1)), &output);
    try check(pre.start_tls);
    var buffer: [512]u8 = undefined;
    const reply = try session.handle(db, packet(0x10, 1, 1, passwordLogin(&buffer, user, password)), &output);
    const answer = try flatten(reply);
    if (answer[0] == 0xad) {
        try check(!reply.close);
        // ALTER ROLE ... SET applies to TDS sessions too.
        const result = pgResult();
        try db.execute("SELECT current_setting('search_path')", result);
        const value = result.row(0)[0].text.slice();
        @memcpy(catalog_setting[0..value.len], value);
        catalog_setting_len = value.len;
        return 0;
    }
    try check(answer[0] == 0xaa and reply.close);
    return @intCast(@as(u32, answer[3]) | (@as(u32, answer[4]) << 8) | (@as(u32, answer[5]) << 16) | (@as(u32, answer[6]) << 24));
}

/// Catalog-stored role passwords for SQL logins: the SQL-set password, the
/// configured credentials as fallback, VALID UNTIL, NOLOGIN (a disabled
/// login, 18470), CONNECTION LIMIT and md5 secrets.
fn catalogLogins() !void {
    var salt: [16]u8 = undefined;
    for (&salt, 0..) |*byte, index| byte.* = @intCast(index + 9);
    const verifiers = [_]scram.Verifier{try scram.Verifier.fromPassword("file_app", "file-pass", &salt, 4096)};
    const credentials = try scram.Credentials.init(&verifiers, @splat(4));
    const auth: tds.Authentication = .{ .source = scram.Source.fromCredentials(&credentials), .bind_role = true, .catalog = true };
    fresh();
    store.entropy = &catalogEntropy;
    const admin = &struct { var static_fixture: DB = undefined; }.static_fixture;
    admin.initInPlace(&store, 1);
    defer admin.disconnect();
    const result = pgResult();
    try admin.execute("CREATE ROLE sql_app LOGIN PASSWORD 'sql-pass'", result);
    try admin.execute("CREATE ROLE file_app LOGIN", result);
    try admin.execute("ALTER ROLE sql_app SET search_path = 'tds_path'", result);

    try check(try catalogLogin(auth, "sql_app", "sql-pass") == 0);
    try same(catalog_setting[0..catalog_setting_len], "tds_path");
    try check(try catalogLogin(auth, "sql_app", "file-pass") == 18456);
    try check(try catalogLogin(auth, "file_app", "file-pass") == 0);
    var plain = auth;
    plain.catalog = false;
    try check(try catalogLogin(plain, "sql_app", "sql-pass") == 18456);
    try admin.execute("ALTER ROLE sql_app PASSWORD 'sql-pass-2'", result);
    try check(try catalogLogin(auth, "sql_app", "sql-pass") == 18456);
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 0);
    try admin.execute("ALTER ROLE sql_app VALID UNTIL '2001-01-01 00:00:00+00'", result);
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 18456);
    try admin.execute("ALTER ROLE sql_app VALID UNTIL 'infinity'", result);
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 0);
    store.role_sessions = &catalogSessions;
    try admin.execute("ALTER ROLE sql_app CONNECTION LIMIT 1", result);
    catalog_sessions = 1;
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 18456);
    catalog_sessions = 0;
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 0);
    store.role_sessions = null;
    try admin.execute("ALTER ROLE sql_app CONNECTION LIMIT -1 NOLOGIN", result);
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 18470);
    try admin.execute("ALTER ROLE sql_app LOGIN", result);
    try admin.execute("SET password_encryption = 'md5'", result);
    try admin.execute("ALTER ROLE sql_app PASSWORD 'sql-pass-2'", result);
    try admin.execute("RESET password_encryption", result);
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 18456);
    try admin.execute("DROP ROLE sql_app", result);
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 18456);
    fresh();
}

pub fn main(init: std.process.Init) !void {
    try passwordAuthentication();
    try catalogLogins();
    try loginAndFragmentation();
    try loginExtensionsAndPacketSize();
    try typedRowsAndErrors();
    try dateResults();
    try nativeIdentifiersAndTop();
    try nativeDateAddAndIsNull();
    try nativeIntNullability();
    try nativeApply();
    try nativeIntegerDeclarations();
    try nativeOutput();
    try outputFragmentation();
    try transactionManagerAndPreflight();
    try concurrentCommittedVisibility();
    try rpcParameters();
    try rpcNegativeIntegers();
    try malformedAndFuzz();
    try batches();
    try connectionReset();
    try preparedCalls();
    try parameterLimit();
    try typesBothWays();
    try serverCursors();
    try bulkLoad();
    try attentionAndSavepoints();
    try answersInParts();
    try descriptions();
    try browseMode();
    try bulkCopyBatches();
    try clientNames();
    try frontEnd();
    var buffer: [256]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"tds\",\"pass\":true,\"assertions\":{d},\"fuzz_inputs\":{d}}}\n", .{ assertions, fuzz_inputs });
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
