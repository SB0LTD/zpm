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
const Raw = sql.Database(.{ .tables = 2, .columns = 4, .rows_per_table = 4, .text_bytes = 64, .integer_bits = 32 });
const Store = db_store.Store(Raw);
const DB = Store.Connection;
const Session = tds.Session(DB);
var assertions: usize = 0;
var fuzz_inputs: usize = 0;
var output: [Session.responseCapacity()]u8 = undefined;
var flattened: [Session.responseCapacity()]u8 = undefined;
var request: [4096]u8 = undefined;
var store: Store = .{};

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
    session.* = .{};
    try check(try session.begin(&output) == 0);
    _ = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    var buffer: [256]u8 = undefined;
    return flatten(try session.handle(db, packet(0x10, 1, 1, loginWithFeatures(&buffer, packet_size, features)), &output));
}

/// Microsoft's drivers set fExtension for UTF-8 and other features and may
/// ask for any packet size: features are acknowledged as off, FEDAUTH is a
/// refused federated login, and sizes are clamped and reported (ENVCHANGE 4).
fn loginExtensionsAndPacketSize() !void {
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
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

fn connect(session: *Session, db: *DB) !void {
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

fn readColumn(reader: *Reader, flags: u16, kind: u8, size: ?u8, name: []const u8) !void {
    try check(try reader.numeric(4) == 0 and try reader.numeric(2) == flags);
    try check(try reader.numeric(1) == kind);
    if (size) |length| try check(try reader.numeric(1) == length);
    try check(try reader.numeric(1) == name.len);
    for (name) |byte| try check(try reader.numeric(2) == byte);
}

fn loginAndFragmentation() !void {
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    const pre = packet(0x12, 1, 1, &prelogin);
    for (0..pre.len) |cut| {
        const reply = try session.handle(db, pre[0..cut], &output);
        try check(reply.consumed == 0 and reply.written == 0);
    }
    session.* = .{};
    try connect(session, db);
    var buffer: [2048]u8 = undefined;
    const source = try batch(&buffer, "CREATE TABLE fragmented (id INTEGER)");
    const split = 31; // deliberately split a UTF-16 code unit across packets
    const first = try session.handle(db, packet(1, 0, 40, source[0..split]), &output);
    try check(first.consumed == split + 8 and first.written == 0 and store.database.tableCount() == 0);
    const last = try session.handle(db, packet(1, 1, 41, source[split..]), &output);
    const body = try flatten(last);
    try check(body[0] == 0xfd and store.database.tableCount() == 1);
    const attention = try session.handle(db, packet(6, 1, 42, &.{}), &output);
    const cancelled = try flatten(attention);
    try check(cancelled[0] == 0xfd and cancelled[1] == 0x20);
}

fn typedRowsAndErrors() !void {
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    try connect(session, db);
    const created = try execute(session, db, "CREATE TABLE data (id BIGINT PRIMARY KEY, name TEXT, active BOOLEAN, note TEXT)");
    try check(created[0] == 0xfd and created[1] == 0);
    const inserted = try execute(session, db, "INSERT INTO data VALUES (-9223372036854775808, 'עברית😀', TRUE, NULL)");
    try check(inserted[0] == 0xfd and inserted[5] == 1);
    const selected = try execute(session, db, "SELECT * FROM data");
    var reader: Reader = .{ .source = selected };
    try check(try reader.numeric(1) == 0x81 and try reader.numeric(2) == 4);
    // The primary key is NOT NULL; the other columns are nullable.
    for ([_]u8{ 0x26, 0xe7, 0x68, 0xe7 }, 0..) |kind, index| {
        try check(try reader.numeric(4) == 0 and try reader.numeric(2) == @intFromBool(index != 0));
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
    const duplicate = try execute(session, db, "INSERT INTO data VALUES (-9223372036854775808, 'dup', false, NULL)");
    try check(duplicate[0] == 0xaa and duplicate[3] == 0x43 and duplicate[4] == 0x0a); // 2627
    const absent = try execute(session, db, "SELECT * FROM absent");
    try check(absent[0] == 0xaa and absent[3] == 208);
    const rpc = try session.handle(db, packet(3, 1, 3, &.{}), &output);
    try check((try flatten(rpc))[0] == 0xaa);
    const empty = try execute(session, db, "SELECT * FROM data WHERE id = 7");
    try check(empty[0] == 0x81 and session.result.row_count == 0 and session.result.column_types[0] == .integer);
}

fn outputFragmentation() !void {
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    try connect(session, db);
    _ = try execute(session, db, "CREATE TABLE many (a TEXT, b TEXT, c TEXT, d TEXT)");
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
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    try connect(session, db);
    const payload = try execute(session, db,
        "SELECT DATE '0001-01-01' AS lo, DATE '2000-01-01' AS epoch, DATE '9999-12-31' AS hi, CAST(NULL AS DATE) AS empty");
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
    for ([_][]const u8{ "SELECT DATE 'infinity'", "SELECT DATE '10000-01-01'" }) |statement| {
        const failed = try execute(session, db, statement);
        try check(failed[0] == 0x81 and std.mem.indexOfScalar(u8, failed, 0xd1) == null);
        try check(failed[failed.len - 13] == 0xfd and failed[failed.len - 12] == 2);
    }
    try check((try execute(session, db, "SELECT DATE '2024-02-29'"))[0] == 0x81);

    const old = &struct { var static_fixture: Session = undefined; }.static_fixture;
    old.* = .{};
    const old_db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    old_db.* = .{ .store = &store, .id = 2 };
    _ = try old.handle(old_db, packet(0x12, 1, 0, &prelogin), &output);
    var buffer: [256]u8 = undefined;
    const login_packet = login(&buffer, 0, "ramsql");
    number(buffer[4..8], 0x72090002);
    try check(!(try old.handle(old_db, packet(0x10, 1, 1, login_packet), &output)).close);
    const legacy = try execute(old, old_db, "SELECT DATE '2000-01-01' AS epoch");
    try check(legacy[0] == 0x81 and legacy[9] == 0xe7);
    var date_text: [20]u8 = @splat(0);
    for ("2000-01-01", 0..) |byte, index| date_text[index * 2] = byte;
    try check(std.mem.indexOf(u8, legacy, &date_text) != null);
}

fn nativeIdentifiersAndTop() !void {
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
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
        "SELECT TOP (1) PERCENT 1", "SELECT TOP (1) WITH TIES 1", "SELECT TOP (1) 1 LIMIT 1",
        "SELECT TOP (1) 1 ORDER BY 1 OFFSET 1 ROWS", "SELECT 1 AS [unterminated",
        "CREATE VIEW scoped_view AS SELECT TOP (1) 1 AS x",
        "CREATE VIEW scoped_view AS SELECT 1 AS [x]",
    }) |statement| try check((try execute(session, db, statement))[0] == 0xaa);
    try check(store.database.tableCount() == 1);
    const other = &struct { var static_fixture: DB = undefined; }.static_fixture;
    other.* = .{ .store = &store, .id = 2 };
    var result: Raw.Result = .{};
    if (other.execute("SELECT 1 AS [value]", &result)) |_| return error.TdsContractFailed else |err| try check(err == error.Syntax);
    try other.execute("SELECT (ARRAY[1,2])[1]", &result);
    try check(result.row(0)[0].integer == 1);
}

fn nativeDateAddAndIsNull() !void {
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    try connect(session, db);
    var metadata: Reader = .{ .source = try execute(session, db, "SELECT ISNULL(NULL,2), DATEADD(day,1,CAST('2025-01-01' AS date))") };
    try check(try metadata.numeric(1) == 0x81 and try metadata.numeric(2) == 2);
    try readColumn(&metadata, 0, 0x38, null, "");
    try readColumn(&metadata, 1, 0x28, null, "");
    try check(try metadata.numeric(1) == 0xd1 and try metadata.numeric(4) == 2);
    try check(try metadata.numeric(1) == 3 and try metadata.numeric(3) == 739252 and try metadata.numeric(1) == 0xfd);
    try check(session.result.column_types[0] == .integer32 and session.result.column_types[1] == .date);
    try check(session.result.row(0)[0].integer == 2 and session.result.row(0)[1].date == 9133);
    var aliases: Reader = .{ .source = try execute(session, db, "SELECT ISNULL(NULL,NULL) AS [value],DATEADD(day,0,CAST(NULL AS DATE)) AS [day]") };
    try check(try aliases.numeric(1) == 0x81 and try aliases.numeric(2) == 2);
    try readColumn(&aliases, 1, 0x26, 4, "value");
    try readColumn(&aliases, 1, 0x28, null, "day");
    try check(try aliases.numeric(1) == 0xd1 and try aliases.numeric(1) == 0 and try aliases.numeric(1) == 0);
    for ([_][]const u8{
        "DATEADD(week,-1,DATE '2025-01-05')=DATE '2024-12-29'",
        "DATEADD(month,1,DATE '2024-01-31')=DATE '2024-02-29'",
        "DATEADD(qq,1,DATE '2024-01-31')=DATE '2024-04-30'",
        "DATEADD(year,1,DATE '2024-02-29')=DATE '2025-02-28'",
        "DATEADD(day,0,DATE '9999-12-31')=DATE '9999-12-31'",
        "DATEADD(day,NULL,DATE '2024-02-29') IS NULL",
        "DATEADD(day,0,CAST(NULL AS DATE)) IS NULL",
        "ISNULL(NULL,NULL) IS NULL",
        "ISNULL(CAST(NULL AS BIGINT),2147483648)=2147483648",
    }) |expression| {
        var statement: [128]u8 = undefined;
        const query = try std.fmt.bufPrint(&statement, "SELECT {s}", .{expression});
        try check((try execute(session, db, query))[0] == 0x81);
        try check(session.result.row(0)[0].boolean);
    }
    const date_overflow = try execute(session, db, "SELECT DATEADD(day,-1,DATE '0001-01-01')");
    try check(date_overflow[0] == 0xaa);
    var date_error: Reader = .{ .source = date_overflow, .pos = 3 };
    try check(try date_error.numeric(4) == 517);
    const integer_overflow = try execute(session, db, "SELECT DATEADD(day,2147483648,DATE '2025-01-01')");
    try check(integer_overflow[0] == 0xaa);
    var integer_error: Reader = .{ .source = integer_overflow, .pos = 3 };
    try check(try integer_error.numeric(4) == 8115);
    for ([_][]const u8{
        "SELECT DATEADD(second,1,DATE '2025-01-01')",
        "SELECT DATEADD(day,1,'2025-01-01')",
        "CREATE VIEW scoped_view AS SELECT DATEADD(day,1,DATE '2025-01-01') AS d",
        "CREATE VIEW scoped_view AS SELECT ISNULL(NULL,1) AS n",
    }) |statement| try check((try execute(session, db, statement))[0] == 0xaa);
    try check(store.database.tableCount() == 0);
}

fn nativeIntNullability() !void {
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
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
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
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
        "SELECT a.id FROM apply_left a OUTER APPLY apply_right b",
        "CREATE VIEW saved_apply AS SELECT a.id FROM apply_left a CROSS APPLY(SELECT a.id AS v)x",
    }) |invalid| try check((try execute(session, db, invalid))[0] == 0xaa);

    store.database.dialect = .postgres;
    var result: Raw.Result = .{};
    if (store.database.execute(statement, &result)) |_| return error.UnexpectedDialectSyntax else |err| try check(err == error.Syntax);
    try store.database.execute("SELECT a.id,x.v FROM apply_left a CROSS JOIN LATERAL(SELECT a.id+1 AS v)x", &result);
    try check(result.row_count == 2 and result.row(0)[1].integer == 2 and result.row(1)[1].integer == 4);
}

fn nativeIntegerDeclarations() !void {
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    try connect(session, db);
    var result: Reader = .{ .source = try execute(session, db, "DECLARE @x INT=1; SELECT @x") };
    try check(try result.numeric(1) == 0xfd and try result.numeric(2) == 0x11);
    try check(try result.numeric(2) == 0 and try result.numeric(8) == 1);
    try check(try result.numeric(1) == 0x81 and try result.numeric(2) == 1);
    try readColumn(&result, 1, 0x26, 4, "");
    try check(try result.numeric(1) == 0xd1 and try result.numeric(1) == 4 and try result.numeric(4) == 1);
    try check(try result.numeric(1) == 0xfd and try result.numeric(2) == 0x10);

    var uninitialized: Reader = .{ .source = try execute(session, db, "DECLARE @unset INT; SELECT @unset") };
    try check(try uninitialized.numeric(1) == 0xfd and try uninitialized.numeric(2) == 1);
    try check(try uninitialized.numeric(2) == 0 and try uninitialized.numeric(8) == 0);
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
        .{ .source = "DECLARE @x INT=1; CREATE TABLE x(id INT)", .code = 102 },
    }) |failure| {
        var rejected: Reader = .{ .source = try execute(session, db, failure.source) };
        try check(try rejected.numeric(1) == 0xaa);
        _ = try rejected.numeric(2);
        try check(try rejected.numeric(4) == failure.code);
    }
    try check(store.database.tableCount() == 0);
    _ = try execute(session, db, "DECLARE @x INT=2; SELECT @x+3 AS total");
    try check(session.result.row_count == 1 and session.result.row(0)[0].integer == 5);
}

fn nativeOutput() !void {
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    try connect(session, db);
    try check((try execute(session, db, "CREATE TABLE image_data(id INT PRIMARY KEY,v INT)"))[0] == 0xfd);
    var inserted: Reader = .{ .source = try execute(session, db,
        "INSERT INTO image_data OUTPUT INSERTED.* VALUES(1,10),(2,NULL)") };
    try check(try inserted.numeric(1) == 0x81 and try inserted.numeric(2) == 2);
    try readColumn(&inserted, 0, 0x38, null, "id");
    try readColumn(&inserted, 1, 0x26, 4, "v");
    try check(try inserted.numeric(1) == 0xd1 and try inserted.numeric(4) == 1);
    try check(try inserted.numeric(1) == 4 and try inserted.numeric(4) == 10);
    try check(try inserted.numeric(1) == 0xd1 and try inserted.numeric(4) == 2 and try inserted.numeric(1) == 0);
    try check(try inserted.numeric(1) == 0xfd and session.result.affected_rows == 2);

    var native: Reader = .{ .source = try execute(session, db,
        "UPDATE image_data SET v=2 OUTPUT inserted.id WHERE id=1") };
    try check(try native.numeric(1) == 0x81 and try native.numeric(2) == 1);
    try readColumn(&native, 0, 0x38, null, "id");
    try check(try native.numeric(1) == 0xd1 and try native.numeric(4) == 1 and try native.numeric(1) == 0xfd);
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
    try readColumn(&empty, 0, 0x38, null, "id");
    try check(try empty.numeric(1) == 0xfd and session.result.affected_rows == 0);

    for ([_][]const u8{
        "UPDATE image_data SET v=100 OUTPUT inserted.id INTO sink WHERE id=1",
        "UPDATE image_data SET v=100 OUTPUT v WHERE id=1",
        "UPDATE image_data SET v=100 OUTPUT inserted.v+1 WHERE id=1",
        "INSERT INTO image_data OUTPUT deleted.id VALUES(3,30)",
        "DELETE FROM image_data OUTPUT inserted.id WHERE id=2",
        "UPDATE image_data SET id=1 OUTPUT deleted.id WHERE id=2",
    }) |statement| try check((try execute(session, db, statement))[0] == 0xaa);
    try check((try execute(session, db, "SELECT id,v FROM image_data ORDER BY id"))[0] == 0x81);
    try check(session.result.row_count == 2 and session.result.row(0)[1].integer == 20 and
        session.result.row(1)[0].integer == 2 and session.result.row(1)[1] == .null_value);

    var deleted: Reader = .{ .source = try execute(session, db,
        "DELETE FROM image_data OUTPUT DELETED.* WHERE id=2") };
    try check(try deleted.numeric(1) == 0x81 and try deleted.numeric(2) == 2);
    try readColumn(&deleted, 0, 0x38, null, "id");
    try readColumn(&deleted, 1, 0x26, 4, "v");
    try check(try deleted.numeric(1) == 0xd1 and try deleted.numeric(4) == 2 and try deleted.numeric(1) == 0);
    try check(try deleted.numeric(1) == 0xfd and session.result.affected_rows == 1);

    const postgres = &struct { var static_fixture: DB = undefined; }.static_fixture;
    postgres.* = .{ .store = &store, .id = 2 };
    var result: Raw.Result = .{};
    if (postgres.execute("UPDATE image_data SET v=3 OUTPUT inserted.id", &result)) |_| {
        return error.TdsContractFailed;
    } else |err| try check(err == error.Syntax);
    try postgres.execute("UPDATE image_data SET v=21 RETURNING id,v", &result);
    try check(result.row_count == 1 and result.row(0)[0].integer == 1 and result.row(0)[1].integer == 21);
    try postgres.execute("CREATE FUNCTION image_passthrough() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RETURN NEW; END$$", &result);
    try postgres.execute("CREATE TRIGGER image_update BEFORE UPDATE ON image_data FOR EACH ROW EXECUTE FUNCTION image_passthrough()", &result);
    try check((try execute(session, db, "UPDATE image_data SET v=222 OUTPUT inserted.id WHERE id=1"))[0] == 0xaa);
    try postgres.execute("CREATE TABLE image_child(id INT PRIMARY KEY, parent INT REFERENCES image_data(id) ON DELETE CASCADE)", &result);
    try postgres.execute("INSERT INTO image_child VALUES(10,1)", &result);
    try check((try execute(session, db, "DELETE FROM image_data OUTPUT deleted.id WHERE id=1"))[0] == 0xaa);
    try postgres.execute("SELECT v FROM image_data WHERE id=1", &result);
    try check(result.row_count == 1 and result.row(0)[0].integer == 21);
    try postgres.execute("SELECT parent FROM image_child WHERE id=10", &result);
    try check(result.row_count == 1 and result.row(0)[0].integer == 1);
}

fn transactionManagerAndPreflight() !void {
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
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
    try check(rollback_body[3] == 10 and db.transactionStatus() == 'I' and store.database.tableCount() == 0);
    _ = try execute(session, db, "BEGIN");
    try check(db.transactionStatus() == 'T');
    _ = try execute(session, db, "CREATE TABLE committed (id INTEGER)");
    const committed = try execute(session, db, "COMMIT");
    try check(committed[0] == 0xe3 and committed[3] == 9 and store.database.tableCount() == 1);
    var querybuf: [2048]u8 = undefined;
    const message = packet(1, 1, 4, try batch(&querybuf, "CREATE TABLE untouched (id INTEGER)"));
    if (session.handle(db, message, output[0 .. output.len - 1])) |_| return error.ShortOutputAccepted else |err| try check(err == error.BufferTooSmall);
    try check(store.database.tableCount() == 1);
    _ = try session.handle(db, message, &output);
    try check(store.database.tableCount() == 2);
}

fn concurrentCommittedVisibility() !void {
    store = .{};
    const first = &struct { var static_fixture: DB = undefined; }.static_fixture;
    first.* = .{ .store = &store, .id = 1 };
    const second = &struct { var static_fixture: DB = undefined; }.static_fixture;
    second.* = .{ .store = &store, .id = 2 };
    const a = &struct { var static_fixture: Session = undefined; }.static_fixture;
    a.* = .{};
    const b = &struct { var static_fixture: Session = undefined; }.static_fixture;
    b.* = .{};
    try connect(a, first);
    try connect(b, second);
    _ = try execute(a, first, "CREATE TABLE views (id INTEGER PRIMARY KEY)");
    _ = try execute(a, first, "INSERT INTO views VALUES (1)");
    _ = try execute(a, first, "BEGIN");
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
    _ = try execute(a, first, "BEGIN");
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
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    try connect(session, db);
    _ = try execute(session, db, "CREATE TABLE binds (id BIGINT PRIMARY KEY, name TEXT, active BOOLEAN, note TEXT)");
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
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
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
        var text: [64]u8 = undefined;
        const expanded = try std.fmt.bufPrint(&text, "UPDATE accounts SET bal = bal-(-5) WHERE id = {d}", .{index + 1});
        try same(session.rpc_expanded[0..expanded.len], expanded);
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
    // A value is spaced from a neighbor it would otherwise merge with.
    builder = .{ .target = &buffer };
    try builder.begin("SELECT 'a'@s,@n.5", "@s NVARCHAR(MAX),@n INT");
    try builder.text("@s", "b", false);
    try builder.sized("@n", 7, 4);
    _ = try flatten(try session.handle(db, packet(3, 1, 4, buffer[0..builder.pos]), &output));
    const spaced = "SELECT 'a' 'b',7 .5";
    try same(session.rpc_expanded[0..spaced.len], spaced);
    // An exponent sign on the left: `1e-@n` is not the decimal token 1e-5.
    builder = .{ .target = &buffer };
    try builder.begin("SELECT 1e-@n", "@n INT");
    try builder.sized("@n", 5, 4);
    _ = try flatten(try session.handle(db, packet(3, 1, 5, buffer[0..builder.pos]), &output));
    const exponent = "SELECT 1e- 5";
    try same(session.rpc_expanded[0..exponent.len], exponent);
    // The BIGINT minimum, unary minus, negatives of mixed widths and `*-`.
    builder = .{ .target = &buffer };
    try builder.begin("SELECT @a, -@b, @b-@c, @c*-@b", "@a BIGINT,@b INT,@c SMALLINT");
    try builder.sized("@a", std.math.minInt(i64), 8);
    try builder.sized("@b", -5, 4);
    try builder.sized("@c", -3, 2);
    const selected = try flatten(try session.handle(db, packet(3, 1, 6, buffer[0..builder.pos]), &output));
    try check(selected[0] == 0x81);
    const mixed = "SELECT (-9223372036854775808), -(-5), (-5)-(-3), (-3)*-(-5)";
    try same(session.rpc_expanded[0..mixed.len], mixed);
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
    try same(session.rpc_expanded[0.."SELECT 1-NULL".len], "SELECT 1-NULL");
    // Text carrying comment and quote metacharacters stays one literal.
    builder = .{ .target = &buffer };
    try builder.begin("SELECT 'a'@s", "@s NVARCHAR(MAX)");
    try builder.text("@s", "'--/*", false);
    _ = try flatten(try session.handle(db, packet(3, 1, 8, buffer[0..builder.pos]), &output));
    try same(session.rpc_expanded[0.."SELECT 'a' '''--/*'".len], "SELECT 'a' '''--/*'");
}

fn malformedAndFuzz() !void {
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    var pre = prelogin;
    pre[17] = 1;
    const encrypted = try session.handle(db, packet(0x12, 1, 0, &pre), &output);
    try check(encrypted.close and (try flatten(encrypted))[22] == 2);
    var buffer: [256]u8 = undefined;
    session.* = .{};
    _ = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    const password = try session.handle(db, packet(0x10, 1, 1, login(&buffer, 2, "ramsql")), &output);
    try check(password.close and (try flatten(password))[0] == 0xaa);
    session.* = .{};
    _ = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    const unknown = try session.handle(db, packet(0x10, 1, 1, login(&buffer, 0, "unknown")), &output);
    try check(unknown.close and (try flatten(unknown))[0] == 0xaa);
    session.* = .{};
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
    if (session.handle(db, packet(1, 1, 92, &.{0}), &output)) |_| return error.SequenceAccepted else |err| try check(err == error.InvalidSequence);
    var state: u32 = 0x5aabc123;
    for (0..1024) |iteration| {
        session.* = .{};
        var fuzz: [128]u8 = undefined;
        const len = 1 + iteration % fuzz.len;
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
        store = .{};
        db.* = .{ .store = &store, .id = 1 };
        session.* = .{};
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
    session.* = .{};
    try session.configureAuthentication(auth);
    try session.offerEncryption();
    const off = try session.handle(db, packet(0x12, 1, 0, &preloginWith(0)), &output);
    try check(off.start_tls and (try flatten(off))[22] == 3);
    // A client that cannot encrypt is refused before it sends a password.
    session.* = .{};
    try session.configureAuthentication(auth);
    try session.offerEncryption();
    const refused = try session.handle(db, packet(0x12, 1, 0, &preloginWith(2)), &output);
    try check(refused.close and !refused.start_tls and (try flatten(refused))[22] == 3);
    // Without TLS the password login itself is refused.
    store = .{};
    db.* = .{ .store = &store, .id = 1 };
    session.* = .{};
    try session.configureAuthentication(auth);
    _ = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    const cleartext = try session.handle(db, packet(0x10, 1, 1, passwordLogin(&buffer, "app", "s3cret-pass")), &output);
    try check(cleartext.close and (try flatten(cleartext))[0] == 0xaa);
    // TDS 8 strict: TLS came first; PRELOGIN negotiates nothing further.
    store = .{};
    db.* = .{ .store = &store, .id = 1 };
    session.* = .{};
    try session.configureAuthentication(auth);
    try session.offerEncryption();
    try session.enterStrict();
    try check(!session.awaitingPrelogin());
    const strict = try session.handle(db, packet(0x12, 1, 0, &prelogin), &output);
    try check(!strict.start_tls and !strict.close and (try flatten(strict))[22] == 2);
    const strict_login = try session.handle(db, packet(0x10, 1, 1, passwordLogin(&buffer, "app", "s3cret-pass")), &output);
    try check(!strict_login.close and (try flatten(strict_login))[0] == 0xad);
    // Local trust is unchanged: a password is refused.
    store = .{};
    db.* = .{ .store = &store, .id = 1 };
    session.* = .{};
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
    db.* = .{ .store = &store, .id = 2 };
    defer db.disconnect();
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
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
        var result: Raw.Result = .{};
        try db.execute("SELECT current_setting('search_path')", &result);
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
    store = .{};
    store.entropy = &catalogEntropy;
    const admin = &struct { var static_fixture: DB = undefined; }.static_fixture;
    admin.* = .{ .store = &store, .id = 1 };
    defer admin.disconnect();
    var result: Raw.Result = .{};
    try admin.execute("CREATE ROLE sql_app LOGIN PASSWORD 'sql-pass'", &result);
    try admin.execute("CREATE ROLE file_app LOGIN", &result);
    try admin.execute("ALTER ROLE sql_app SET search_path = 'tds_path'", &result);

    try check(try catalogLogin(auth, "sql_app", "sql-pass") == 0);
    try same(catalog_setting[0..catalog_setting_len], "tds_path");
    try check(try catalogLogin(auth, "sql_app", "file-pass") == 18456);
    try check(try catalogLogin(auth, "file_app", "file-pass") == 0);
    var plain = auth;
    plain.catalog = false;
    try check(try catalogLogin(plain, "sql_app", "sql-pass") == 18456);
    try admin.execute("ALTER ROLE sql_app PASSWORD 'sql-pass-2'", &result);
    try check(try catalogLogin(auth, "sql_app", "sql-pass") == 18456);
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 0);
    try admin.execute("ALTER ROLE sql_app VALID UNTIL '2001-01-01 00:00:00+00'", &result);
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 18456);
    try admin.execute("ALTER ROLE sql_app VALID UNTIL 'infinity'", &result);
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 0);
    store.role_sessions = &catalogSessions;
    try admin.execute("ALTER ROLE sql_app CONNECTION LIMIT 1", &result);
    catalog_sessions = 1;
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 18456);
    catalog_sessions = 0;
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 0);
    store.role_sessions = null;
    try admin.execute("ALTER ROLE sql_app CONNECTION LIMIT -1 NOLOGIN", &result);
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 18470);
    try admin.execute("ALTER ROLE sql_app LOGIN", &result);
    try admin.execute("SET password_encryption = 'md5'", &result);
    try admin.execute("ALTER ROLE sql_app PASSWORD 'sql-pass-2'", &result);
    try admin.execute("RESET password_encryption", &result);
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 18456);
    try admin.execute("DROP ROLE sql_app", &result);
    try check(try catalogLogin(auth, "sql_app", "sql-pass-2") == 18456);
    store = .{};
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
    var buffer: [256]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"tds\",\"pass\":true,\"assertions\":{d},\"fuzz_inputs\":{d}}}\n", .{ assertions, fuzz_inputs });
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
