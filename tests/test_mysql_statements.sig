//! MySQL wire contracts of the commands drivers and ORMs use: prepared
//! statements with every parameter type, cursors, long data, column
//! metadata, multi-statements, session state, character sets, KILL and
//! oversize packets. Large values live in static storage: the contract
//! runs on a 4 MiB stack like RAMSQL's threads.
const std = @import("std");
const sql = @import("sql");
const mysql = @import("mysql");
const db_store = @import("db_store");
// As RAMSQL runs MySQL clients: with the dialect layer.
const Raw = sql.Database(.{ .mysql_dialect = true, .tables = 8, .columns = 24, .rows_per_table = 64, .name_bytes = 63, .text_bytes = 256, .integer_bits = 32, .nulls_first_ascending = false, .expr_nodes = 8192, .relations = 16, .subqueries = 48, .catalog_objects = 64, .object_text_bytes = 1024 });
const Store = db_store.Store(Raw);
const DB = Store.Connection;
const Session = mysql.Session(DB);

var assertions: usize = 0;
var output: [Session.responseCapacity()]u8 = undefined;
var request: [70000]u8 = undefined;
var store: Store = .{};
var workspace: Store.MysqlWorkspace = undefined;
var session_slots: [2]Store.MysqlSessionSlot = @splat(.{});
var connection: DB = undefined;
var other: DB = undefined;
var session: Session = undefined;

fn check(value: bool) !void {
    assertions += 1;
    if (!value) {
        std.debug.print("MySQL statement assertion {d} failed\n", .{assertions});
        return error.MySqlContractFailed;
    }
}

fn same(a: []const u8, b: []const u8) !void {
    try check(std.mem.eql(u8, a, b));
}

/// A packet built from parts.
const Packet = struct {
    len: usize = 4,

    fn add(self: *Packet, value: []const u8) void {
        @memcpy(request[self.len..][0..value.len], value);
        self.len += value.len;
    }

    fn number(self: *Packet, value: u64, comptime count: usize) void {
        for (0..count) |index| {
            request[self.len] = @truncate(value >> @intCast(index * 8));
            self.len += 1;
        }
    }

    fn finish(self: *Packet, sequence: u8) []const u8 {
        for (0..3) |index| request[index] = @truncate((self.len - 4) >> @intCast(index * 8));
        request[3] = sequence;
        return request[0..self.len];
    }
};

const Reader = struct {
    source: []const u8,
    pos: usize = 0,
    sequence: u8 = 1,

    fn next(self: *Reader) ![]const u8 {
        try check(self.source.len - self.pos >= 4);
        const header = self.source[self.pos..][0..4];
        const length = @as(usize, header[0]) | (@as(usize, header[1]) << 8) | (@as(usize, header[2]) << 16);
        try check(header[3] == self.sequence and length <= self.source.len - self.pos - 4);
        self.sequence +%= 1;
        self.pos += 4;
        const body = self.source[self.pos..][0..length];
        self.pos += length;
        return body;
    }

    fn done(self: *const Reader) bool {
        return self.pos == self.source.len;
    }
};

const base_flags: u32 = 0x200 | 0x8000 | 0x80000 | 8;
const found_rows: u32 = 0x2;
const multi_statements: u32 = 0x10000;
const session_track: u32 = 0x800000;
const deprecate_eof: u32 = 0x1000000;

/// 2026-12-28 10:20:30.123456 in PostgreSQL's epoch.
fn clock() ?i64 {
    return 851768430123456;
}

/// An empty database with the MySQL dialect layer bound, as RAMSQL starts.
fn fresh() void {
    store = .{};
    store.wall_clock = &clock;
    workspace.init(&session_slots);
    store.bindMysqlWorkspace(&workspace);
}

/// Logs in with extra capabilities and a collation id.
fn open(flags: u32, collation: u8) !void {
    fresh();
    connection = .{ .store = &store, .id = 1 };
    session = .{};
    session.id = 7;
    try login(flags, collation);
}

fn login(flags: u32, collation: u8) !void {
    const n = try session.begin(&output);
    try check(n > 70 and output[4] == 10);
    var p: Packet = .{};
    p.number(base_flags | flags, 4);
    p.number(0, 4);
    p.number(collation, 1);
    for (0..23) |_| p.number(0, 1);
    p.add("app\x00\x00ramsql\x00mysql_native_password\x00");
    const reply = try session.handle(&connection, p.finish(1), &output);
    try check(!reply.close and output[4] == 0 and session.authenticated);
}

fn send(message: []const u8) !Reader {
    const reply = try session.handle(&connection, message, &output);
    try check(reply.consumed == message.len and !reply.blocked);
    return .{ .source = output[0..reply.written] };
}

fn query(text: []const u8) !Reader {
    var p: Packet = .{};
    p.number(3, 1);
    p.add(text);
    return send(p.finish(0));
}

fn succeeds(text: []const u8) !void {
    var reader = try query(text);
    const body = try reader.next();
    if (body[0] != 0) std.debug.print("{s}\n -> {s}\n", .{ text, body });
    try check(body[0] == 0);
}

fn errorCode(body: []const u8) u16 {
    return if (body.len > 3 and body[0] == 0xff) @as(u16, body[1]) | (@as(u16, body[2]) << 8) else 0;
}

fn failsWith(text: []const u8, code: u16, state: []const u8) !void {
    var reader = try query(text);
    const body = try reader.next();
    if (errorCode(body) != code) std.debug.print("{s}\n -> {d} {s}\n", .{ text, errorCode(body), body });
    try check(errorCode(body) == code);
    try same(body[4..9], state);
}

/// A column definition's fields.
const Column = struct {
    table: []const u8,
    org_table: []const u8,
    name: []const u8,
    org_name: []const u8,
    charset: u16,
    length: u32,
    kind: u8,
    flags: u16,
    decimals: u8,

    fn read(body: []const u8) !Column {
        var at: usize = 0;
        var strings: [6][]const u8 = undefined;
        for (&strings) |*string| {
            string.* = body[at + 1 ..][0..body[at]];
            at += 1 + body[at];
        }
        try same(strings[0], "def");
        // An expression has no schema and no table.
        try same(strings[1], if (strings[3].len == 0) "" else "ramsql");
        try check(body[at] == 0x0c);
        const rest = body[at + 1 ..];
        return .{
            .table = strings[2],
            .org_table = strings[3],
            .name = strings[4],
            .org_name = strings[5],
            .charset = std.mem.readInt(u16, rest[0..2], .little),
            .length = std.mem.readInt(u32, rest[2..6], .little),
            .kind = rest[6],
            .flags = std.mem.readInt(u16, rest[7..9], .little),
            .decimals = rest[9],
        };
    }
};

const Prepared = struct { id: u32, columns: u16, parameters: u16 };

/// The unsigned parameters of the last `prepare`.
var unsigned: u64 = 0;

fn unsignedParameters(text: []const u8, wanted: u64) !void {
    _ = try prepare(text);
    if (unsigned != wanted) std.debug.print("{s}\n -> {b}\n", .{ text, unsigned });
    try check(unsigned == wanted);
}

fn prepare(text: []const u8) !Prepared {
    var p: Packet = .{};
    p.number(0x16, 1);
    p.add(text);
    var reader = try send(p.finish(0));
    const body = try reader.next();
    if (body[0] != 0) std.debug.print("{s}\n -> {s}\n", .{ text, body });
    try check(body.len == 12 and body[0] == 0);
    const out: Prepared = .{
        .id = std.mem.readInt(u32, body[1..5], .little),
        .columns = std.mem.readInt(u16, body[5..7], .little),
        .parameters = std.mem.readInt(u16, body[7..9], .little),
    };
    if (out.parameters != 0) {
        unsigned = 0;
        for (0..out.parameters) |index| {
            const column = try Column.read(try reader.next());
            try check(column.kind == 8 or column.kind == 3 or column.kind == 1 or (column.flags & 32) == 0);
            if ((column.flags & 32) != 0) unsigned |= @as(u64, 1) << @intCast(index);
        }
        try check((try reader.next())[0] == 0xfe);
    }
    if (out.columns != 0) {
        for (0..out.columns) |_| _ = try Column.read(try reader.next());
        try check((try reader.next())[0] == 0xfe);
    }
    try check(reader.done());
    return out;
}

/// COM_STMT_EXECUTE up to its parameters.
fn executing(statement: u32, flags: u8) Packet {
    var p: Packet = .{};
    p.number(0x17, 1);
    p.number(statement, 4);
    p.number(flags, 1);
    p.number(1, 4);
    return p;
}

/// COM_STMT_EXECUTE of a statement without parameters.
fn bare(statement: u32, flags: u8) []const u8 {
    var p = executing(statement, flags);
    return p.finish(0);
}

/// Skips definitions up to the rows.
fn rows(reader: *Reader, columns: u8) !void {
    try same(try reader.next(), &.{columns});
    for (0..columns) |_| _ = try reader.next();
    try check((try reader.next())[0] == 0xfe);
}

fn everyParameterType() !void {
    try open(0, 45);
    try succeeds("CREATE TABLE kinds (id INT PRIMARY KEY, t SMALLINT, b BIGINT, f FLOAT, d DOUBLE, n DECIMAL(10,2)," ++
        " day DATE, at DATETIME(6), clock TIME, words TEXT, short VARCHAR(20), raw BLOB, doc JSON, flag BOOLEAN)");
    const insert = try prepare("INSERT INTO kinds VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)");
    try check(insert.parameters == 14 and insert.columns == 0);
    var p = executing(insert.id, 0);
    p.number(0, 2); // no NULLs
    p.number(1, 1);
    for ([_]u8{ 3, 2, 8, 4, 5, 246, 10, 12, 11, 253, 254, 252, 245, 1 }) |kind| p.number(kind, 2);
    p.number(1, 4);
    p.number(@as(u16, @bitCast(@as(i16, -5))), 2);
    p.number(@bitCast(@as(i64, -9000000000)), 8);
    p.number(@as(u32, @bitCast(@as(f32, 1.5))), 4);
    p.number(@as(u64, @bitCast(@as(f64, -0.25))), 8);
    p.add("\x0612.340");
    p.add("\x04\xe8\x07\x02\x1d"); // 2024-02-29
    p.add("\x0b\xe8\x07\x02\x1d\x0d\x0e\x0f");
    p.number(123456, 4);
    p.add("\x08\x00");
    p.number(0, 4);
    p.add("\x01\x02\x03");
    p.add("\x0eit's \\ \"\xd7\xa9\" ?;");
    p.add("\x03abc");
    p.add("\x03\x00\xff'");
    p.add("\x02[]");
    p.number(1, 1);
    var reader = try send(p.finish(0));
    var body = try reader.next();
    if (body[0] != 0) std.debug.print("INSERT -> {s}\n", .{body});
    try check(body[0] == 0 and body[1] == 1 and reader.done());

    const select = try prepare("SELECT * FROM kinds WHERE id = ?");
    try check(select.parameters == 1 and select.columns == 14);
    p = executing(select.id, 0);
    p.number(0, 1);
    p.number(1, 1);
    p.number(3, 2);
    p.number(1, 4);
    reader = try send(p.finish(0));
    try same(try reader.next(), &.{14});
    for ([_]u8{ 3, 2, 8, 4, 5, 246, 10, 12, 11, 252, 253, 252, 245, 1 }) |kind| {
        const column = try Column.read(try reader.next());
        try check(column.kind == kind);
        try same(column.org_table, "kinds");
    }
    try check((try reader.next())[0] == 0xfe);
    body = try reader.next();
    try same(body[0..3], "\x00\x00\x00");
    var at: usize = 3;
    const expected = [_][]const u8{
        "\x01\x00\x00\x00",               "\xfb\xff",
        "\x00\xe6\x8e\xe7\xfd\xff\xff\xff", "\x00\x00\xc0\x3f",
        "\x00\x00\x00\x00\x00\x00\xd0\xbf", "\x0512.34",
        "\x04\xe8\x07\x02\x1d",           "\x0b\xe8\x07\x02\x1d\x0d\x0e\x0f\x40\xe2\x01\x00",
        "\x08\x00\x00\x00\x00\x00\x01\x02\x03", "\x0eit's \\ \"\xd7\xa9\" ?;",
        "\x03abc",                        "\x03\x00\xff'",
        "\x02[]",                  "\x01",
    };
    for (expected) |part| {
        try same(body[at..][0..part.len], part);
        at += part.len;
    }
    try check(at == body.len);
    try check((try reader.next())[0] == 0xfe and reader.done());

    // NULLs: the bitmap alone decides; the types stay bound.
    p = executing(insert.id, 0);
    p.number(0x3ffe, 2);
    p.number(0, 1);
    p.number(2, 4);
    reader = try send(p.finish(0));
    try check((try reader.next())[0] == 0);
    p = executing(select.id, 0);
    p.number(0, 1);
    p.number(0, 1);
    p.number(2, 4);
    reader = try send(p.finish(0));
    try rows(&reader, 14);
    body = try reader.next();
    // Row bitmaps start at bit 2.
    try same(body, "\x00\xf8\xff\x02\x00\x00\x00");
}

fn statementLifecycle() !void {
    try open(0, 45);
    try succeeds("CREATE TABLE items (id INT PRIMARY KEY, words TEXT)");
    // Placeholders in strings, names and comments are text.
    const literal = try prepare("SELECT '?', `a?` FROM (SELECT 1 AS `a?`) q /* ? */ -- ?\n WHERE ? = 1");
    try check(literal.parameters == 1);
    const insert = try prepare("INSERT INTO items VALUES (?, ?);");
    try check(insert.parameters == 2 and insert.id != literal.id);

    // Executing before any types were sent.
    var p = executing(insert.id, 0);
    p.number(0, 1);
    p.number(0, 1);
    var reader = try send(p.finish(0));
    try check(errorCode(try reader.next()) == 1210);

    // Long data in two parts, for the second parameter only.
    for ([_][]const u8{ "first, ", "second" }) |part| {
        p = .{};
        p.number(0x18, 1);
        p.number(insert.id, 4);
        p.number(1, 2);
        p.add(part);
        const reply = try session.handle(&connection, p.finish(0), &output);
        try check(reply.written == 0 and reply.consumed != 0);
    }
    p = executing(insert.id, 0);
    p.number(0, 1);
    p.number(1, 1);
    p.number(8, 2);
    p.number(252, 2);
    p.number(4, 8);
    reader = try send(p.finish(0));
    try check((try reader.next())[0] == 0);
    reader = try query("SELECT words FROM items WHERE id = 4");
    try rows(&reader, 1);
    try same(try reader.next(), "\x0dfirst, second");

    // RESET keeps the statement, CLOSE frees it and answers nothing.
    p = .{};
    p.number(0x1a, 1);
    p.number(insert.id, 4);
    reader = try send(p.finish(0));
    try check((try reader.next())[0] == 0);
    p = .{};
    p.number(0x19, 1);
    p.number(insert.id, 4);
    const closed = try session.handle(&connection, p.finish(0), &output);
    try check(closed.written == 0 and !closed.close);
    p = executing(insert.id, 0);
    reader = try send(p.finish(0));
    try check(errorCode(try reader.next()) == 1243);
    // The slot is used again under another id, the kept one still runs.
    const again = try prepare("SELECT 5");
    try check(again.id != insert.id and again.parameters == 0 and again.columns == 1);
    p = executing(literal.id, 0);
    p.number(0, 1);
    p.number(1, 1);
    p.number(3, 2);
    p.number(1, 4);
    reader = try send(p.finish(0));
    try rows(&reader, 2);
    try same((try reader.next())[0..5], "\x00\x00\x01?\x01");

    // Every slot in use, then room again.
    var last: Prepared = undefined;
    for (0..254) |_| last = try prepare("SELECT 1");
    p = .{};
    p.number(0x16, 1);
    p.add("SELECT 1");
    reader = try send(p.finish(0));
    try check(errorCode(try reader.next()) == 1461);
    p = .{};
    p.number(0x19, 1);
    p.number(last.id, 4);
    _ = try send(p.finish(0));
    // An error prepares nothing: the slot stays free.
    p = .{};
    p.number(0x16, 1);
    p.add("SELECT missing FROM items");
    reader = try send(p.finish(0));
    try check(errorCode(try reader.next()) == 1054);
    _ = try prepare("SELECT 1");
}

fn cursors() !void {
    try open(0, 45);
    try succeeds("CREATE TABLE counted (id INT PRIMARY KEY)");
    try succeeds("INSERT INTO counted VALUES (1),(2),(3),(4),(5)");
    const select = try prepare("SELECT id FROM counted ORDER BY id");
    var reader = try send(bare(select.id, 1));
    try same(try reader.next(), &.{1});
    _ = try reader.next();
    const opened = try reader.next();
    // SERVER_STATUS_CURSOR_EXISTS and no rows.
    try check(opened[0] == 0xfe and (opened[3] & 0x40) != 0 and reader.done());
    var next: u8 = 1;
    for ([_]u8{ 2, 2, 2 }, 0..) |count, round| {
        var p: Packet = .{};
        p.number(0x1c, 1);
        p.number(select.id, 4);
        p.number(count, 4);
        reader = try send(p.finish(0));
        while (true) {
            const body = try reader.next();
            if (body[0] == 0xfe) {
                try check(((body[3] & 0x80) != 0) == (round == 2) and reader.done());
                break;
            }
            try same(body, &.{ 0, 0, next, 0, 0, 0 });
            next += 1;
        }
        // Another statement in between leaves the cursor alone.
        try succeeds("UPDATE counted SET id = id WHERE id = 1");
    }
    try check(next == 6);
    var p: Packet = .{};
    p.number(0x1c, 1);
    p.number(select.id, 4);
    p.number(1, 4);
    reader = try send(p.finish(0));
    try check(errorCode(try reader.next()) == 1421);
}

fn columnMetadata() !void {
    try open(0, 45);
    try succeeds("CREATE TABLE people (id INT AUTO_INCREMENT PRIMARY KEY, email VARCHAR(40) NOT NULL UNIQUE, balance DECIMAL(12,3), born DATE)");
    try succeeds("INSERT INTO people(email, balance, born) VALUES ('a@b', 1.5, DATE '2001-02-03')");
    var reader = try query("SELECT p.id, p.email AS mail, p.balance, p.born, p.id + 1 AS next FROM people AS p");
    try same(try reader.next(), &.{5});
    const id = try Column.read(try reader.next());
    try same(id.table, "p");
    try same(id.org_table, "people");
    try same(id.org_name, "id");
    // NOT NULL, primary, auto increment, numeric.
    try check(id.kind == 3 and (id.flags & 0x0283) == 0x0283 and id.charset == 63 and id.length == 11);
    const mail = try Column.read(try reader.next());
    try same(mail.name, "mail");
    try same(mail.org_name, "email");
    try check(mail.kind == 253 and (mail.flags & 5) == 5 and mail.charset == 45 and mail.length == 160);
    const balance = try Column.read(try reader.next());
    try check(balance.kind == 246 and balance.decimals == 3 and balance.length == 14 and (balance.flags & 1) == 0);
    const born = try Column.read(try reader.next());
    try check(born.kind == 10 and born.length == 10);
    const next = try Column.read(try reader.next());
    try same(next.org_name, "");
    try same(next.org_table, "");
    try same(next.name, "next");
    _ = try reader.next();
    try same(try reader.next(), "\x011\x03a@b\x051.500\x0a2001-02-03\x012");
    // An outer join can null a NOT NULL column.
    reader = try query("SELECT r.id FROM people l LEFT JOIN people r ON r.id = l.id + 1");
    _ = try reader.next();
    const nullable = try Column.read(try reader.next());
    try check((nullable.flags & 1) == 0 and (nullable.flags & 2) != 0);
    _ = try reader.next();
    try same(try reader.next(), "\xfb");

    // MySQL's own types, which the engine keeps as others with a domain.
    try succeeds("CREATE TABLE typed (a TINYINT(1), b TINYINT UNSIGNED, c INT UNSIGNED, d BIGINT UNSIGNED, e ENUM('x','y'), f SET('x','y'), g YEAR, h MEDIUMINT)");
    try succeeds("INSERT INTO typed VALUES (1, 200, 4000000000, 18446744073709551615, 'y', 'x,y', 2026, -5)");
    reader = try query("SELECT * FROM typed");
    try same(try reader.next(), &.{8});
    for ([_][3]u16{ .{ 1, 1, 0 }, .{ 1, 3, 32 }, .{ 3, 10, 32 }, .{ 8, 20, 32 }, .{ 254, 0, 256 }, .{ 254, 0, 2048 }, .{ 13, 4, 32 }, .{ 9, 9, 0 } }) |wanted| {
        const typed = try Column.read(try reader.next());
        try check(typed.kind == wanted[0] and (wanted[1] == 0 or typed.length == wanted[1]) and (typed.flags & 0x920) == wanted[2]);
    }
    _ = try reader.next();
    try same(try reader.next(), "\x011\x03200\x0a4000000000\x1418446744073709551615\x01y\x03x,y\x042026\x02-5");

    // A parameter is described as the column it is for: unsigned or not.
    try unsignedParameters("INSERT INTO typed VALUES (?, ?, ?, ?, ?, ?, ?, ?), (1, 2, ? + 1, ?, 'x', 'x', ?, ?)", 0b1000001110);
    try unsignedParameters("insert ignore into `typed` (d, `a`, c) values (?, ?, ?) on duplicate key update b = ?, a = ?", 0b1101);
    try unsignedParameters("INSERT INTO typed SET a = ?, d = ?", 0b10);
    try unsignedParameters("UPDATE typed SET d = ?, h = ? /* ? */ WHERE c >= ? AND h = ?", 0b101);
    try unsignedParameters("SELECT x.a FROM typed x JOIN typed AS y ON x.a = y.a WHERE y.d = ? AND x.h <> ? AND 'c = ?' <> ? LIMIT ?", 0b1);
    try unsignedParameters("DELETE FROM typed WHERE `d` = ?", 0b1);
    try unsignedParameters("SELECT (SELECT d FROM typed WHERE d = ? LIMIT 1), ?", 0);

    // COM_FIELD_LIST: definitions with a default, filtered by a pattern.
    var p: Packet = .{};
    p.add("\x04people\x00b%");
    reader = try send(p.finish(0));
    const first = try reader.next();
    try check(first[first.len - 1] == 0xfb);
    try same((try Column.read(first)).name, "balance");
    try same((try Column.read(try reader.next())).name, "born");
    try check((try reader.next())[0] == 0xfe and reader.done());
    p = .{};
    p.add("\x04missing\x00");
    reader = try send(p.finish(0));
    try check(errorCode(try reader.next()) == 1146);
}

fn changedAndFoundRows() !void {
    for ([_]u32{ 0, found_rows }) |flags| {
        try open(flags, 45);
        try succeeds("CREATE TABLE changed (id INT PRIMARY KEY, v INT)");
        try succeeds("INSERT INTO changed VALUES (1,10),(2,20),(3,20)");
        var reader = try query("UPDATE changed SET v = 20");
        const body = try reader.next();
        try check(body[0] == 0 and body[1] == @as(u8, if (flags == 0) 1 else 3));
        try check(std.mem.endsWith(u8, body, "Rows matched: 3  Changed: 1  Warnings: 0"));
        reader = try query("UPDATE changed SET v = 5 WHERE id = 99");
        try check((try reader.next())[1] == 0);
    }
}

fn multipleStatements() !void {
    try open(0, 45);
    // Not enabled: the parser's syntax error, and nothing ran.
    try failsWith("SELECT 1; SELECT 2", 1064, "42000");
    try succeeds("CREATE TABLE steps (id INT PRIMARY KEY);");
    // COM_SET_OPTION turns them on.
    var p: Packet = .{};
    p.number(0x1b, 1);
    p.number(0, 2);
    var reader = try send(p.finish(0));
    try check((try reader.next())[0] == 0xfe);
    p = .{};
    p.add("\x03INSERT INTO steps VALUES (1); SELECT ';' AS a, id FROM steps; -- done;\nDELETE FROM steps ;; ");
    const message = p.finish(0);
    var sequence: u8 = 1;
    for (0..3) |step| {
        const reply = try session.handle(&connection, message, &output);
        // The packet is consumed with its last statement.
        try check(reply.consumed == if (step == 2) message.len else 0);
        try check(session.continuingResponse() == (step != 2));
        reader = .{ .source = output[0..reply.written], .sequence = sequence };
        const body = try reader.next();
        if (step == 1) {
            try same(body, &.{2});
            _ = try reader.next();
            _ = try reader.next();
            try check((try reader.next())[0] == 0xfe);
            try same(try reader.next(), "\x01;\x011");
            const ending = try reader.next();
            try check(ending[0] == 0xfe and (ending[3] & 8) != 0);
        } else {
            // SERVER_MORE_RESULTS_EXISTS on all but the last.
            try check(body[0] == 0 and body[1] == 1 and ((body[3] & 8) != 0) == (step == 0));
        }
        try check(reader.done());
        sequence = reader.sequence;
    }
    // An error ends the packet: the third statement does not run.
    p = .{};
    p.add("\x03INSERT INTO steps VALUES (7); SELECT nothing; DELETE FROM steps");
    const failing = p.finish(0);
    var reply = try session.handle(&connection, failing, &output);
    try check(reply.consumed == 0 and output[4] == 0);
    reply = try session.handle(&connection, failing, &output);
    try check(reply.consumed == failing.len and output[4] == 0xff and !session.continuingResponse());
    reader = try query("SELECT count(*) FROM steps");
    try rows(&reader, 1);
    try same(try reader.next(), "\x011");
}

fn sessionState() !void {
    try open(session_track | deprecate_eof, 45);
    // No EOF after the definitions; the ending is an OK packet with 0xfe.
    var reader = try query("SELECT 1");
    try same(try reader.next(), &.{1});
    _ = try reader.next();
    try same(try reader.next(), "\x011");
    const ending = try reader.next();
    try check(ending[0] == 0xfe and ending.len == 7 and reader.done());

    // SET NAMES is tracked and seen by the variables.
    reader = try query("SET NAMES latin1");
    var body = try reader.next();
    try check(body[0] == 0 and (body[4] & 0x40) != 0);
    try check(std.mem.indexOf(u8, body, "\x14character_set_client\x06latin1") != null);
    reader = try query("SELECT @@character_set_client, @@session.collation_connection AS c, @@autocommit");
    try same(try reader.next(), &.{3});
    try same((try Column.read(try reader.next())).name, "@@character_set_client");
    try same((try Column.read(try reader.next())).name, "c");
    _ = try reader.next();
    try same(try reader.next(), "\x06latin1\x11latin1_swedish_ci\x011");
    // Text is converted both ways: 0xe9 is e with an acute accent.
    reader = try query("SELECT 'caf\xe9', octet_length('caf\xe9')");
    _ = try reader.next();
    _ = try reader.next();
    _ = try reader.next();
    try same(try reader.next(), "\x04caf\xe9\x015");
    try succeeds("SET NAMES 'utf8mb4' COLLATE 'utf8mb4_unicode_ci'");
    try failsWith("SET NAMES koi8r", 1115, "42000");
    try failsWith("SET NAMES latin1 COLLATE utf8mb4_bin", 1253, "42000");

    reader = try query("SET @@session.autocommit = OFF");
    body = try reader.next();
    try check(body[0] == 0 and (body[3] & 2) == 0 and std.mem.indexOf(u8, body, "\x0aautocommit\x03OFF") != null);
    try check(!connection.isAutocommit());
    try succeeds("SET autocommit=1");
    try check(connection.isAutocommit());

    // COM_INIT_DB tracks the schema.
    var p: Packet = .{};
    p.add("\x02ramsql");
    reader = try send(p.finish(0));
    body = try reader.next();
    try check(body[0] == 0 and std.mem.endsWith(u8, body, "\x01\x07\x06ramsql"));

    // COM_RESET_CONNECTION: rolled back, statements gone, settings initial.
    try succeeds("CREATE TABLE kept (id INT PRIMARY KEY)");
    const statement = try prepareDeprecated("SELECT 1");
    try succeeds("BEGIN");
    try succeeds("INSERT INTO kept VALUES (1)");
    try succeeds("SET NAMES latin1");
    reader = try send("\x01\x00\x00\x00\x1f");
    body = try reader.next();
    try check(body[0] == 0 and (body[3] & 1) == 0 and connection.transactionStatus() == 'I');
    reader = try send(bare(statement, 0));
    try check(errorCode(try reader.next()) == 1243);
    reader = try query("SELECT @@character_set_client");
    _ = try reader.next();
    _ = try reader.next();
    try same(try reader.next(), "\x07utf8mb4");
    reader = try query("SELECT count(*) FROM kept");
    _ = try reader.next();
    _ = try reader.next();
    try same(try reader.next(), "\x010");

    // COM_CHANGE_USER under local trust.
    p = .{};
    p.add("\x11other\x00\x00ramsql\x00\x21\x00mysql_native_password\x00");
    reader = try send(p.finish(0));
    try check((try reader.next())[0] == 0 and session.authenticated);
    try same(session.user[0..session.user_len], "other");
    reader = try query("SELECT @@character_set_client");
    _ = try reader.next();
    _ = try reader.next();
    try same(try reader.next(), "\x07utf8mb3");
}

/// The id of a prepared statement for a CLIENT_DEPRECATE_EOF client.
fn prepareDeprecated(text: []const u8) !u32 {
    var p: Packet = .{};
    p.number(0x16, 1);
    p.add(text);
    var reader = try send(p.finish(0));
    const body = try reader.next();
    try check(body[0] == 0);
    // One definition and nothing after it.
    _ = try reader.next();
    try check(reader.done());
    return std.mem.readInt(u32, body[1..5], .little);
}

fn errorsAndWarnings() !void {
    try open(0, 45);
    try succeeds("CREATE TABLE parents (id INT PRIMARY KEY, name VARCHAR(5) NOT NULL)");
    try succeeds("CREATE TABLE children (id INT PRIMARY KEY, parent INT, FOREIGN KEY (parent) REFERENCES parents(id))");
    try succeeds("INSERT INTO parents VALUES (1,'a')");
    try succeeds("INSERT INTO children VALUES (1,1)");
    try failsWith("SELEC 1", 1064, "42000");
    try failsWith("SELECT * FROM nowhere", 1146, "42S02");
    try failsWith("SELECT nothing FROM parents", 1054, "42S22");
    try failsWith("CREATE TABLE parents (id INT)", 1050, "42S01");
    try failsWith("INSERT INTO parents VALUES (1,'b')", 1062, "23000");
    try check(std.mem.indexOf(u8, output[13..80], "Duplicate entry '1' for key 'parents.PRIMARY'") != null);
    try failsWith("INSERT INTO parents VALUES (2,NULL)", 1048, "23000");
    try failsWith("INSERT INTO parents VALUES (2,'toolong')", 1406, "22001");
    try failsWith("INSERT INTO children VALUES (2,9)", 1452, "23000");
    try failsWith("DELETE FROM parents WHERE id = 1", 1451, "23000");
    // The error is what SHOW WARNINGS lists, until the next statement.
    var reader = try query("SHOW COUNT(*) WARNINGS");
    try rows(&reader, 1);
    try same(try reader.next(), "\x011");
    reader = try query("SHOW WARNINGS");
    try rows(&reader, 3);
    const row = try reader.next();
    try same(row[0..11], "\x05Error\x041451");
    try succeeds("INSERT INTO parents VALUES (3,'c')");
    reader = try query("SHOW WARNINGS LIMIT 1");
    try rows(&reader, 3);
    try check((try reader.next())[0] == 0xfe and reader.done());
    try failsWith("", 1065, "42000");
    try failsWith(" ;", 1065, "42000");
    try succeeds("/* nothing */ -- here");
    try succeeds("/*!99999 of another version */");
    try failsWith("LOAD DATA LOCAL INFILE '/etc/passwd' INTO TABLE parents", 3948, "42000");
}

var killed: u64 = 0;
fn kill(_: *anyopaque, id: u64, query_only: bool, user: []const u8) mysql.KillResult {
    if (!std.mem.eql(u8, user, "app")) return .denied;
    if (id == 9) return .denied;
    if (id != 8) return .unknown;
    killed = id * 10 + @intFromBool(query_only);
    return .killed;
}
fn statistics(_: *anyopaque, out: []u8) []const u8 {
    return std.fmt.bufPrint(out, "Uptime: 1  Threads: 2", .{}) catch unreachable;
}
fn freshNonce(_: *anyopaque, out: *[mysql.nonce_bytes]u8) bool {
    @memset(out, 'n');
    return true;
}

fn killAndStatistics() !void {
    fresh();
    connection = .{ .store = &store, .id = 1 };
    session = .{};
    try session.configureConnection(7, .{ .context = &store, .kill = &kill, .statistics = &statistics, .nonce = &freshNonce });
    try login(0, 45);
    try succeeds("KILL QUERY 8");
    try check(killed == 81);
    try succeeds("KILL 8");
    try check(killed == 80);
    try failsWith("KILL CONNECTION 5", 1094, "HY000");
    try failsWith("KILL 9", 1095, "HY000");
    var reader = try send("\x01\x00\x00\x00\x09");
    try same(try reader.next(), "Uptime: 1  Threads: 2");
    // Killing itself: the interruption is reported, then it closes.
    try failsWith("KILL QUERY 7", 1317, "70100");
    const reply = try session.handle(&connection, "\x05\x00\x00\x00\x0c\x07\x00\x00\x00", &output);
    try check(reply.close and errorCode(output[4..]) == 1317);
}

fn largeResultsAndPackets() !void {
    try open(0, 45);
    // Longer than the input buffer: dropped as it arrives, then answered.
    @memset(&request, 'x');
    var left: usize = 100000 + 4;
    @memcpy(request[0..5], "\xa0\x86\x01\x00\x03");
    var written: usize = 0;
    while (left != 0) {
        const size = @min(left, 30000);
        const reply = try session.handle(&connection, request[0..size], &output);
        try check(reply.consumed == size and !reply.close);
        left -= size;
        written = reply.written;
        try check((written != 0) == (left == 0));
        @memset(request[0..5], 'x');
    }
    try check(errorCode(output[4..written]) == 1153 and output[3] == 1);
    // The connection goes on.
    try succeeds("CREATE TABLE wide (id INT PRIMARY KEY, a TEXT, b TEXT, c TEXT)");
    for (0..60) |index| {
        var text: [900]u8 = undefined;
        const filler: [250]u8 = @splat('z');
        try succeeds(try std.fmt.bufPrint(&text, "INSERT INTO wide VALUES ({d},'{s}','{s}','{s}')", .{ index, filler, filler, filler }));
    }
    // A result that outgrows the output goes on over several replies.
    var p: Packet = .{};
    p.add("\x03SELECT a.id, a.a, a.b, a.c, b.a, b.b, b.c FROM wide a CROSS JOIN wide b");
    const message = p.finish(0);
    var received: usize = 0;
    var sequence: u8 = 1;
    while (true) {
        const reply = try session.handle(&connection, message, &output);
        try check(reply.written != 0);
        var reader: Reader = .{ .source = output[0..reply.written], .sequence = sequence };
        while (!reader.done()) {
            const body = try reader.next();
            if (errorCode(body) != 0) {
                // A database this small may refuse the join's size; the
                // reply must still be one complete error.
                try check(reply.consumed == message.len and reader.done());
                return;
            }
            received += @intFromBool(body.len > 1500);
        }
        sequence = reader.sequence;
        if (reply.consumed != 0) break;
        try check(session.continuingResponse());
    }
    try check(received == 3600 and !session.continuingResponse());
}

fn parkedExecute() !void {
    try open(0, 45);
    other = .{ .store = &store, .id = 2 };
    try succeeds("CREATE TABLE locked (id INT PRIMARY KEY, v TEXT)");
    try succeeds("INSERT INTO locked VALUES (1,'a')");
    const update = try prepare("UPDATE locked SET v = ? WHERE id = 1");
    const result = &struct { var static_fixture: Raw.Result = .{}; }.static_fixture;
    try other.execute("BEGIN", result);
    try other.execute("UPDATE locked SET v = 'b' WHERE id = 1", result);
    var p: Packet = .{};
    p.number(0x18, 1);
    p.number(update.id, 4);
    p.number(0, 2);
    p.add("long");
    _ = try send(p.finish(0));
    p = executing(update.id, 0);
    p.number(0, 1);
    p.number(1, 1);
    p.number(252, 2);
    const message = p.finish(0);
    const parked = try session.handle(&connection, message, &output);
    try check(parked.blocked and parked.consumed == 0 and parked.written == 0);
    try other.execute("COMMIT", result);
    // Delivered again: the long value is still there.
    var reader = try send(message);
    const body = try reader.next();
    try check(body[0] == 0 and body[1] == 1);
    reader = try query("SELECT v FROM locked");
    try rows(&reader, 1);
    try same(try reader.next(), "\x04long");
    other.disconnect();
}

pub fn main(init: std.process.Init) !void {
    try everyParameterType();
    try statementLifecycle();
    try cursors();
    try columnMetadata();
    try changedAndFoundRows();
    try multipleStatements();
    try sessionState();
    try errorsAndWarnings();
    try killAndStatistics();
    try largeResultsAndPackets();
    try parkedExecute();
    var buffer: [256]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"mysql_statements\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
