//! Executable PostgreSQL protocol contracts, including malformed framing.
//! Sessions, databases, stores, read contexts and packets (up to 2 MiB
//! each) live in per-declaration static storage
//! (`&struct { var static_fixture: T = undefined; }.static_fixture`), so
//! the contract runs on a 4 MiB stack like RAMSQL's threads (CI gate).
const std = @import("std");
const pg = @import("postgres");
const scram = @import("scram");
const sql = @import("sql");
const Raw = sql.Database(.{ .tables = 2, .columns = 4, .rows_per_table = 4, .text_bytes = 64 });
const DB = struct {
    pub const Result = Raw.Result;
    raw: Raw = .{},
    snapshot: Raw = .{},
    status: u8 = 'I',
    forced_error: ?anyerror = null,
    pub fn execute(self: *@This(), source: []const u8, result: *Result) !void {
        if (self.status == 'E') return error.TransactionFailed;
        if (self.forced_error) |err| {
            self.failTransaction();
            return err;
        }
        self.raw.execute(source, result) catch |err| {
            self.failTransaction();
            return err;
        };
    }
    pub fn beginTransaction(self: *@This()) !void {
        if (self.status == 'I') {
            self.snapshot = self.raw;
            self.status = 'T';
        }
    }
    pub fn commitTransaction(self: *@This()) !void {
        if (self.status == 'E') self.raw = self.snapshot;
        self.status = 'I';
    }
    pub fn rollbackTransaction(self: *@This()) !void {
        if (self.status != 'I') self.raw = self.snapshot;
        self.status = 'I';
    }
    pub fn failTransaction(self: *@This()) void {
        if (self.status == 'T') self.status = 'E';
    }
    pub fn transactionStatus(self: *@This()) u8 {
        return self.status;
    }
    /// Parse analysis of untyped parameters (U-02) by the engine's binder.
    pub fn describeParameters(self: *@This(), source: []const u8, oids: []u32, scratch: []u8, result: *Result) !void {
        return self.raw.describeParameters(null, source, oids, scratch, result);
    }
};
const Session = pg.Session(DB);
var assertions: usize = 0;
var packets: usize = 0;
var fuzz_inputs: usize = 0;
fn check(value: bool) !void {
    assertions += 1;
    if (!value) {
        std.debug.print("PostgreSQL contract assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.PostgresContractFailed;
    }
}
fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn u32be(b: []const u8) u32 {
    return (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | b[3];
}
fn put32(b: []u8, n: u32) void {
    b[0] = @truncate(n >> 24);
    b[1] = @truncate(n >> 16);
    b[2] = @truncate(n >> 8);
    b[3] = @truncate(n);
}
const Packet = struct {
    bytes: [pg.max_packet + 1]u8 = @splat(0),
    len: usize = 5,
    fn init(tag: u8) Packet {
        const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
        p.* = .{};
        p.bytes[0] = tag;
        return p.*;
    }
    fn append(self: *Packet, b: []const u8) void {
        @memcpy(self.bytes[self.len..][0..b.len], b);
        self.len += b.len;
    }
    fn byte(self: *Packet, b: u8) void {
        self.bytes[self.len] = b;
        self.len += 1;
    }
    fn string(self: *Packet, b: []const u8) void {
        self.append(b);
        self.byte(0);
    }
    fn number16(self: *Packet, n: u16) void {
        self.byte(@truncate(n >> 8));
        self.byte(@truncate(n));
    }
    fn number32(self: *Packet, n: u32) void {
        put32(self.bytes[self.len..][0..4], n);
        self.len += 4;
    }
    fn slice(self: *Packet) []const u8 {
        put32(self.bytes[1..5], @intCast(self.len - 1));
        return self.bytes[0..self.len];
    }
};
const Frames = struct {
    const Frame = struct { tag: u8, body: []const u8 };
    bytes: []const u8,
    at: usize = 0,
    fn next(self: *Frames) !?Frame {
        if (self.at == self.bytes.len) return null;
        try check(self.bytes.len - self.at >= 5);
        const n = u32be(self.bytes[self.at + 1 ..][0..4]);
        try check(n >= 4 and n <= self.bytes.len - self.at - 1);
        const result: Frame = .{ .tag = self.bytes[self.at], .body = self.bytes[self.at + 5 .. self.at + 1 + n] };
        self.at += 1 + n;
        return result;
    }
};
fn tags(bytes: []const u8, wanted: []const u8) !void {
    var frames: Frames = .{ .bytes = bytes };
    for (wanted) |tag| {
        const f = (try frames.next()) orelse return error.MissingFrame;
        try check(f.tag == tag);
    }
    try check((try frames.next()) == null);
}
/// `tags` with any NoticeResponse frames skipped (an IF NOT EXISTS that
/// skips sends PostgreSQL's NOTICE first; contract-sql-messages checks it).
fn tagsAfterNotices(bytes: []const u8, wanted: []const u8) !void {
    var frames: Frames = .{ .bytes = bytes };
    var position: usize = 0;
    while (try frames.next()) |f| {
        if (f.tag == 'N') continue;
        try check(position < wanted.len and f.tag == wanted[position]);
        position += 1;
    }
    try check(position == wanted.len);
}
/// `state` of the first ErrorResponse after the leading authentication frames.
fn stateAfterAuth(bytes: []const u8, wanted: []const u8) !void {
    var at: usize = 0;
    while (at + 5 <= bytes.len and bytes[at] == 'R') at += 1 + std.mem.readInt(u32, bytes[at + 1 ..][0..4], .big);
    try check(at < bytes.len);
    return state(bytes[at..], wanted);
}
fn state(bytes: []const u8, wanted: []const u8) !void {
    var f: Frames = .{ .bytes = bytes };
    const first = (try f.next()) orelse return error.MissingError;
    try check(first.tag == 'E');
    var i: usize = 0;
    while (i < first.body.len and first.body[i] != 0) {
        const kind = first.body[i];
        i += 1;
        const begin = i;
        while (i < first.body.len and first.body[i] != 0) : (i += 1) {}
        try check(i < first.body.len);
        if (kind == 'C') {
            try check(equal(first.body[begin..i], wanted));
            return;
        }
        i += 1;
    }
    return error.MissingSqlstate;
}
var output: [Session.responseCapacity()]u8 = undefined;
fn send(s: *Session, db: *DB, p: *Packet) ![]const u8 {
    const bytes = p.slice();
    const reply = try s.handle(db, bytes, &output);
    try check(reply.consumed == bytes.len and !reply.close);
    packets += 1;
    return output[0..reply.written];
}
fn query(s: *Session, db: *DB, source: []const u8) ![]const u8 {
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init('Q');
    p.string(source);
    return send(s, db, p);
}
fn sync(s: *Session, db: *DB) !void {
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init('S');
    try tags(try send(s, db, p), "Z");
}
fn startup(s: *Session, db: *DB) !void {
    const ssl = "\x00\x00\x00\x08\x04\xd2\x16\x2f";
    const reply = try s.handle(db, ssl, &output);
    try check(reply.consumed == 8 and reply.written == 1 and output[0] == 'N' and !s.startup);
    const gss = "\x00\x00\x00\x08\x04\xd2\x16\x30";
    const gss_reply = try s.handle(db, gss, &output);
    try check(gss_reply.written == 1 and output[0] == 'N');
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init(0);
    p.len = 4;
    p.number32(196608);
    p.string("user");
    p.string("ramsql");
    p.string("database");
    p.string("test");
    p.byte(0);
    put32(p.bytes[0..4], @intCast(p.len));
    for (0..p.len) |n| {
        const partial = try s.handle(db, p.bytes[0..n], &output);
        try check(partial.consumed == 0 and partial.written == 0 and !s.startup);
    }
    const ready = try s.handle(db, p.bytes[0..p.len], &output);
    try check(ready.consumed == p.len and s.startup and !ready.close);
    try tags(output[0..ready.written], "RSSSSSSSKZ");
}

fn startupFraming() !void {
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const requests = "\x00\x00\x00\x08\x04\xd2\x16\x2f" ++ // SSL
        "\x00\x00\x00\x08\x04\xd2\x16\x30" ++ // GSSENC
        "\x00\x00\x00\x10\x04\xd2\x16\x2e\x00\x00\x00\x07\x00\x00\x00\x09" ++ // Cancel
        "coalesced";
    for ([_]usize{ 0, 8, 16 }, [_]usize{ 8, 8, 16 }) |offset, length| {
        const bytes = requests[offset..];
        for (0..length) |used| {
            const partial = pg.classifyStartup(bytes[0..used]);
            try check(partial == .incomplete and partial.incomplete == (if (used < 4) @as(usize, 4) else if (used < 8) @as(usize, 8) else length));
            const reply = try session.handle(db, bytes[0..used], &output);
            try check(reply.consumed == 0 and reply.written == 0 and !reply.close and !session.startup);
        }
        const full = pg.classifyStartup(bytes);
        if (offset == 0) try check(full == .ssl_request);
        if (offset == 8) try check(full == .gss_request);
        const reply = try session.handle(db, bytes, &output);
        try check(reply.consumed == length and !session.startup);
        if (offset < 16) {
            try check(!reply.close and reply.written == 1 and output[0] == 'N' and reply.cancel == null);
        } else {
            try check(full == .cancel and full.cancel.pid == 7 and full.cancel.secret == 9);
            try check(reply.close and reply.written == 0 and reply.cancel != null);
            try check(reply.cancel.?.pid == 7 and reply.cancel.?.secret == 9);
        }
    }

    const invalid = [_]struct { bytes: []const u8, consumed: usize, code: []const u8 }{
        .{ .bytes = "\x00\x00\x00\x03", .consumed = 4, .code = "08P01" },
        .{ .bytes = "\x00\x01\x00\x00", .consumed = 4, .code = "08P01" },
        .{ .bytes = "\x00\x00\x00\x07\x00\x00\x00", .consumed = 7, .code = "08P01" },
        .{ .bytes = "\x00\x00\x00\x09\x04\xd2\x16\x2f\x00", .consumed = 9, .code = "08P01" },
        .{ .bytes = "\x00\x00\x00\x09\x04\xd2\x16\x30\x00", .consumed = 9, .code = "08P01" },
        .{ .bytes = "\x00\x00\x00\x08\x04\xd2\x16\x2e", .consumed = 8, .code = "0A000" },
    };
    for (invalid) |case| {
        const reply = try session.handle(db, case.bytes, &output);
        try check(reply.consumed == case.consumed and reply.close and reply.cancel == null and !session.startup);
        try state(output[0..reply.written], case.code);
    }

    const startup_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    startup_packet.* = Packet.init(0);
    startup_packet.len = 4;
    startup_packet.number32(196608);
    startup_packet.string("user");
    startup_packet.string("ramsql");
    startup_packet.byte(0);
    const length = startup_packet.len;
    put32(startup_packet.bytes[0..4], @intCast(length));
    startup_packet.append("coalesced");
    const bytes = startup_packet.bytes[0..startup_packet.len];
    const frame = pg.classifyStartup(bytes);
    try check(frame == .startup and equal(frame.startup, bytes[8..length]));
    const reply = try session.handle(db, bytes, &output);
    try check(reply.consumed == length and !reply.close and session.startup);
    try tags(output[0..reply.written], "RSSSSSSSKZ");
}
fn parse(s: *Session, db: *DB, name: []const u8, source: []const u8, oids: []const u32) ![]const u8 {
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init('P');
    p.string(name);
    p.string(source);
    p.number16(@intCast(oids.len));
    for (oids) |oid| p.number32(oid);
    return send(s, db, p);
}
fn bind(s: *Session, db: *DB, name: []const u8, statement: []const u8, values: []const ?[]const u8, format: u16, result_format: u16) ![]const u8 {
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init('B');
    p.string(name);
    p.string(statement);
    p.number16(1);
    p.number16(format);
    p.number16(@intCast(values.len));
    for (values) |v| {
        if (v) |b| {
            p.number32(@intCast(b.len));
            p.append(b);
        } else p.number32(0xffffffff);
    }
    p.number16(1);
    p.number16(result_format);
    return send(s, db, p);
}
fn describe(s: *Session, db: *DB, kind: u8, name: []const u8) ![]const u8 {
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init('D');
    p.byte(kind);
    p.string(name);
    return send(s, db, p);
}
fn execute(s: *Session, db: *DB, name: []const u8, limit: u32) ![]const u8 {
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init('E');
    p.string(name);
    p.number32(limit);
    return send(s, db, p);
}
fn close(s: *Session, db: *DB, kind: u8, name: []const u8) ![]const u8 {
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init('C');
    p.byte(kind);
    p.string(name);
    return send(s, db, p);
}

/// A Raw adapter with describe() that counts executions (design §5.10(d)).
const Counting = struct {
    pub const Result = Raw.Result;
    raw: Raw = .{},
    executions: usize = 0,
    pub fn execute(self: *@This(), source: []const u8, result: *Result) !void {
        self.executions += 1;
        return self.raw.execute(source, result);
    }
    pub fn describe(self: *@This(), source: []const u8, result: *Result) !void {
        return self.raw.describe(source, result);
    }
};
const CountingSession = pg.Session(Counting);
var counting_output: [CountingSession.responseCapacity()]u8 = undefined;
fn countingSend(s: *CountingSession, db: *Counting, p: *Packet) ![]const u8 {
    const bytes = p.slice();
    const reply = try s.handle(db, bytes, &counting_output);
    try check(reply.consumed == bytes.len and !reply.close);
    packets += 1;
    return counting_output[0..reply.written];
}
/// Reuse one Describe buffer across different result shapes without executing SQL.
fn characterDescriptions() !void {
    const db = &struct { var static_fixture: Counting = undefined; }.static_fixture;
    db.* = .{};
    const session = &struct { var static_fixture: CountingSession = undefined; }.static_fixture;
    session.* = .{};
    const start = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    start.* = Packet.init(0);
    start.len = 4;
    start.number32(196608);
    start.string("user");
    start.string("ramsql");
    start.byte(0);
    put32(start.bytes[0..4], @intCast(start.len));
    _ = try session.handle(db, start.bytes[0..start.len], &counting_output);

    const cases = [_]struct { source: []const u8, parameter: bool, oids: []const u32, modifiers: []const i32 }{
        .{ .source = "SELECT $1::varchar(2)", .parameter = true, .oids = &.{1043}, .modifiers = &.{6} },
        .{ .source = "SELECT 1 AS id,'x'::varchar(3) AS v", .parameter = false, .oids = &.{23, 1043}, .modifiers = &.{-1, 7} },
    };
    for (cases) |case| {
        const parse_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
        parse_packet.* = Packet.init('P');
        parse_packet.string("");
        parse_packet.string(case.source);
        parse_packet.number16(if (case.parameter) 1 else 0);
        if (case.parameter) parse_packet.number32(1043);
        try tags(try countingSend(session, db, parse_packet), "1");

        const describe_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
        describe_packet.* = Packet.init('D');
        describe_packet.byte('S');
        describe_packet.string("");
        const bytes = try countingSend(session, db, describe_packet);
        try tags(bytes, "tT");
        var frames: Frames = .{ .bytes = bytes };
        _ = try frames.next();
        const row = (try frames.next()).?;
        try check(row.body.len >= 2 and row.body[0] == 0 and row.body[1] == case.oids.len);
        var at: usize = 2;
        for (case.oids, case.modifiers) |oid, modifier| {
            while (at < row.body.len and row.body[at] != 0) at += 1;
            at += 1;
            try check(at + 18 <= row.body.len);
            try check(u32be(row.body[at + 6 ..][0..4]) == oid);
            try check(@as(i32, @bitCast(u32be(row.body[at + 12 ..][0..4]))) == modifier);
            at += 18;
        }
        try check(at == row.body.len and db.executions == 0);
    }
}

fn internalCharWire() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    try startup(session, db);
    try tags(try parse(session, db, "internal_char", "SELECT $1::pg_catalog.\"char\" AS c", &.{18}), "1");
    const description = try describe(session, db, 'S', "internal_char");
    try tags(description, "tT");
    var frames: Frames = .{ .bytes = description };
    _ = try frames.next();
    const descriptor = (try frames.next()).?;
    try check(u32be(descriptor.body[10..14]) == 18 and equal(descriptor.body[14..16], "\x00\x01"));
    const examples = [_]struct { format: u16, input: []const u8, output: []const u8 }{
        .{ .format = 0, .input = "", .output = "" },
        .{ .format = 0, .input = "abc", .output = "a" },
        .{ .format = 0, .input = "é", .output = "\\303" },
        .{ .format = 1, .input = "\x00", .output = "\x00" },
        .{ .format = 1, .input = "\xff", .output = "\xff" },
    };
    // Text values are client text: NUL and invalid UTF-8 are 22021 (RB-16).
    try state(try bind(session, db, "", "internal_char", &.{"a\x00\xff"}, 0, 0), "22021");
    try sync(session, db);
    for (examples) |example| {
        try tags(try bind(session, db, "", "internal_char", &.{example.input}, example.format, example.format), "2");
        const bytes = try execute(session, db, "", 0);
        try tags(bytes, "DC");
        frames = .{ .bytes = bytes };
        const row = (try frames.next()).?;
        try check(u32be(row.body[2..6]) == example.output.len and equal(row.body[6..], example.output));
        try sync(session, db);
    }
    for ([_][]const u8{ "\xff", "\xc0\xaf", "\xed\xa0\x80", "\xf0\x9f", "\xf4\x90\x80\x80" }) |invalid| {
        try state(try bind(session, db, "", "internal_char", &.{invalid}, 0, 0), "22021");
        try sync(session, db);
    }
    try state(try bind(session, db, "", "internal_char", &.{""}, 1, 1), "08P01");
    try sync(session, db);
    try state(try bind(session, db, "", "internal_char", &.{"ab"}, 1, 1), "22P03");
    try sync(session, db);
    try tags(try parse(session, db, "char_bpchar", "SELECT (-1)::\"char\"::CHAR(2), 0::\"char\"::CHAR(2)", &.{}), "1");
    try tags(try bind(session, db, "", "char_bpchar", &.{}, 0, 1), "2");
    const cast_bytes = try execute(session, db, "", 0);
    try tags(cast_bytes, "DC");
    frames = .{ .bytes = cast_bytes };
    const cast_row = (try frames.next()).?;
    try check(equal(cast_row.body, "\x00\x02\x00\x00\x00\x02\xff \x00\x00\x00\x03\x00  "));
    try sync(session, db);
}

fn commandText(bytes: []const u8, wanted: []const u8) !void {
    var frames: Frames = .{ .bytes = bytes };
    while (try frames.next()) |f| if (f.tag == 'C') {
        const actual = f.body[0 .. f.body.len - 1];
        if (!equal(actual, wanted)) std.debug.print("command completion: expected {s}, got {s}\n", .{ wanted, actual });
        try check(equal(actual, wanted));
        return;
    };
    return error.MissingCommandComplete;
}
/// Prepared INSERT ... RETURNING: Parse (with inference), Describe
/// statement and portal, Bind, then Execute twice: the engine executes it
/// exactly once and reports RowDescription, the row and INSERT 0 1.
fn returningOnce() !void {
    const db = &struct { var static_fixture: Counting = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: CountingSession = undefined; }.static_fixture;
    s.* = .{};
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init(0);
    p.len = 4;
    p.number32(196608);
    p.string("user");
    p.string("ramsql");
    p.byte(0);
    put32(p.bytes[0..4], @intCast(p.len));
    const ready = try s.handle(db, p.bytes[0..p.len], &counting_output);
    try check(ready.consumed == p.len and s.startup);
    const q = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    q.* = Packet.init('Q');
    q.string("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)");
    try tags(try countingSend(s, db, q), "CZ");
    db.executions = 0;
    const parse_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    parse_packet.* = Packet.init('P');
    parse_packet.string("ins");
    parse_packet.string("INSERT INTO notes VALUES ($1, $2) RETURNING id, body || '!' AS shout");
    parse_packet.number16(2);
    parse_packet.number32(0);
    parse_packet.number32(0);
    try tags(try countingSend(s, db, parse_packet), "1");
    const describe_statement = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    describe_statement.* = Packet.init('D');
    describe_statement.byte('S');
    describe_statement.string("ins");
    try tags(try countingSend(s, db, describe_statement), "tT");
    try check(s.result.column_count == 2 and equal(s.result.column_names[1].slice(), "shout"));
    const bind_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    bind_packet.* = Packet.init('B');
    bind_packet.string("");
    bind_packet.string("ins");
    bind_packet.number16(0);
    bind_packet.number16(2);
    bind_packet.number32(1);
    bind_packet.append("7");
    bind_packet.number32(5);
    bind_packet.append("hello");
    bind_packet.number16(0);
    try tags(try countingSend(s, db, bind_packet), "2");
    const describe_portal = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    describe_portal.* = Packet.init('D');
    describe_portal.byte('P');
    describe_portal.string("");
    try tags(try countingSend(s, db, describe_portal), "T");
    try check(db.executions == 0);
    const execute_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    execute_packet.* = Packet.init('E');
    execute_packet.string("");
    execute_packet.number32(0);
    const executed = try countingSend(s, db, execute_packet);
    try tags(executed, "DC");
    try commandText(executed, "INSERT 0 1");
    var frames: Frames = .{ .bytes = executed };
    const row = (try frames.next()).?;
    try check(equal(row.body, "\x00\x02\x00\x00\x00\x017\x00\x00\x00\x06hello!"));
    try check(db.executions == 1);
    // A completed portal replays its tag without executing again.
    const again = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    again.* = Packet.init('E');
    again.string("");
    again.number32(0);
    try tags(try countingSend(s, db, again), "C");
    try check(db.executions == 1);
    const sync_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    sync_packet.* = Packet.init('S');
    try tags(try countingSend(s, db, sync_packet), "Z");
    const count = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    count.* = Packet.init('Q');
    count.string("SELECT COUNT(*) FROM notes");
    const counted = try countingSend(s, db, count);
    try tags(counted, "TDCZ");
    try check(s.result.row(0)[0].integer == 1);
}
fn normal() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try startup(s, db);
    try tags(try query(s, db, "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT, ok BOOLEAN)"), "CZ");
    try tags(try query(s, db, "INSERT INTO notes VALUES (1, 'hello', TRUE)"), "CZ");
    const selected = try query(s, db, "SELECT * FROM notes");
    try tags(selected, "TDCZ");
    var frames: Frames = .{ .bytes = selected };
    const description = (try frames.next()).?;
    try check(description.body[0] == 0 and description.body[1] == 3);
    const row = (try frames.next()).?;
    try check(equal(row.body, "\x00\x03\x00\x00\x00\x011\x00\x00\x00\x05hello\x00\x00\x00\x01t"));
    try tags(try query(s, db, "SELECT * FROM notes WHERE id = 999"), "TCZ");
    try tags(try query(s, db, " ; \t\n"), "IZ");
    const duplicate = try query(s, db, "INSERT INTO notes VALUES (1,'bad',FALSE)");
    try tags(duplicate, "EZ");
    try state(duplicate, "23505");
    try tags(try query(s, db, "SELECT body FROM notes"), "TDCZ");
    try check(equal(s.result.row(0)[0].text.slice(), "hello"));
    const missing = try query(s, db, "SELECT * FROM missing");
    try state(missing, "42P01");
    try tags(try query(s, db, "BEGIN"), "CZ");
    try check(db.status == 'T');
    try tags(try query(s, db, "DELETE FROM notes"), "CZ");
    try tags(try query(s, db, "ROLLBACK"), "CZ");
    try check(db.status == 'I');
    try tags(try query(s, db, "SELECT * FROM notes"), "TDCZ");
    _ = try query(s, db, "BEGIN");
    _ = try query(s, db, "SELECT * FROM missing");
    try check(db.status == 'E');
    try state(try query(s, db, "SELECT * FROM notes"), "25P02");
    _ = try query(s, db, "ROLLBACK");
    try state(try query(s, db, "BEGIN; DELETE FROM notes"), "0A000");
    try check(db.status == 'I');
    try state(try query(s, db, "COMMIT junk"), "0A000");
    try check(db.status == 'I');
    const terminate = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    terminate.* = Packet.init('X');
    const reply = try s.handle(db, terminate.slice(), &output);
    try check(reply.close and reply.written == 0);
}
fn extended() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try startup(s, db);
    _ = try query(s, db, "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT, ok BOOLEAN)");
    try tags(try parse(s, db, "insert", "INSERT INTO notes VALUES ($1,$2,$3)", &.{ 20, 25, 16 }), "1");
    try tags(try bind(s, db, "", "insert", &.{ "42", "a'b; -- $1", "t" }, 0, 0), "2");
    try tags(try describe(s, db, 'P', ""), "n");
    try tags(try execute(s, db, "", 0), "C");
    try sync(s, db);
    try tags(try parse(s, db, "select", "SELECT * FROM notes WHERE id = $1", &.{20}), "1");
    try tags(try describe(s, db, 'S', "select"), "tT");
    try tags(try bind(s, db, "", "select", &.{"\x00\x00\x00\x00\x00\x00\x00\x2a"}, 1, 1), "2");
    const description = try describe(s, db, 'P', "");
    try tags(description, "T");
    const result = try execute(s, db, "", 0);
    try tags(result, "DC");
    var frames: Frames = .{ .bytes = result };
    const row = (try frames.next()).?;
    // INTEGER is int4 on the PostgreSQL path whatever integer_bits says.
    try check(u32be(row.body[2..6]) == 4 and equal(row.body[6..10], "\x00\x00\x00\x2a"));
    try check(equal(row.body[10..], "\x00\x00\x00\x0a" ++ "a'b; -- $1" ++ "\x00\x00\x00\x01\x01"));
    try check(equal(s.result.row(0)[1].text.slice(), "a'b; -- $1"));
    try sync(s, db);
    try tags(try close(s, db, 'S', "insert"), "3");
    try tags(try parse(s, db, "null", "INSERT INTO notes VALUES ($1,$2,$3)", &.{ 20, 25, 16 }), "1");
    try tags(try bind(s, db, "", "null", &.{ "-1", null, null }, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "C");
    try sync(s, db);
    try tags(try parse(s, db, "all", "SELECT * FROM notes ORDER BY id", &.{}), "1");
    try tags(try bind(s, db, "", "all", &.{}, 0, 0), "2");
    try tags(try bind(s, db, "other", "all", &.{}, 0, 0), "2");
    try tags(try describe(s, db, 'P', ""), "T");
    try tags(try execute(s, db, "", 1), "Ds");
    try check(s.active_portal != null);
    try tags(try close(s, db, 'P', "other"), "3");
    try check(s.active_portal != null);
    try tags(try execute(s, db, "", 1), "DC");
    try check(s.active_portal == null);
    try sync(s, db);
    try tags(try parse(s, db, "quoted", "SELECT * FROM notes WHERE body = '$9' -- $7", &.{}), "1");
    try state(try parse(s, db, "all", "SELECT * FROM notes", &.{}), "42P05");
    const ignored = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    ignored.* = Packet.init('P');
    ignored.string("");
    ignored.string("SELECT * FROM notes");
    ignored.number16(0);
    try tags(try send(s, db, ignored), "");
    try sync(s, db);
    try state(try bind(s, db, "", "absent", &.{}, 0, 0), "26000");
    try sync(s, db);
    try state(try execute(s, db, "absent", 0), "34000");
    try sync(s, db);
}
/// NET-02: comment text must never participate in counting, interpolation or inference.
fn parameterLexicalRegions() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try startup(s, db);
    const sources = [_][]const u8{
        "SELECT /* $32 */ $1::int",
        "SELECT /* outer /* $32 */ $0 */ $1::int",
        "SELECT /* ' -- \" $999999999999999999999 */ $1::int",
        "SELECT $1::int /* ' */ + $1::int",
        "SELECT /* $2 /* ' */ $3 */ $1::int",
        "SELECT $1::int -- ' $32\n + $1::int",
    };
    for (sources) |source| {
        try tags(try parse(s, db, "", source, &.{23}), "1");
        try check(s.statementSlots()[0].count == 1);
        try tags(try bind(s, db, "", "", &.{"7"}, 0, 0), "2");
        const bound=try portalText(s);
        try check(std.mem.indexOf(u8,bound,"/*")!=null or std.mem.indexOf(u8,bound,"--")!=null);
        try tags(try execute(s, db, "", 0), "DC");
        try check(s.result.row(0)[0].integer == (if(std.mem.indexOf(u8,source," + ")!=null) @as(i64,14) else @as(i64,7)));
        try sync(s, db);
    }
    // Nested depth is bounded by input length, without a separate nesting grant.
    var template: [2048]u8 = undefined;
    for (0..65) |depth| {
        @memcpy(template[0..7],"SELECT ");
        var at:usize=7;
        for(0..depth) |_| { const part="/* ' $32 ";@memcpy(template[at..][0..part.len],part);at+=part.len; }
        for(0..depth) |_| { const part=" */";@memcpy(template[at..][0..part.len],part);at+=part.len; }
        const tail="$1::int";@memcpy(template[at..][0..tail.len],tail);
        try tags(try parse(s,db,"",template[0..at+tail.len],&.{23}),"1");
        for(0..2) |format| {
            const value=if(format==0) "7" else "\x00\x00\x00\x07";
            try tags(try bind(s,db,"","",&.{value},@intCast(format),@intCast(format)),"2");
            const bound=try portalText(s);
            try check(equal(bound[0..at],template[0..at]));
            try check(equal(bound[at..],"7::int"));
            try tags(try execute(s,db,"",0),"DC");
            try check(s.result.row(0)[0].integer==7);
            try sync(s,db);
        }
    }
    try tags(try parse(s,db,"","SELECT 'it''s $32', $1::int AS \"out$31\"",&.{23}),"1");
    try tags(try bind(s,db,"","",&.{"7"},0,0),"2");
    try tags(try execute(s,db,"",0),"DC");
    try check(equal(s.result.row(0)[0].text.slice(),"it's $32"));
    try check(s.result.row(0)[1].integer==7);
    try sync(s,db);
    // Identifier dollars and quoted regions are not parameter references.
    try tags(try query(s,db,"CREATE TABLE lex (a$2 INT, v INT)"),"CZ");
    try tags(try query(s,db,"INSERT INTO lex VALUES(7,100)"),"CZ");
    try tags(try parse(s,db,"","SELECT a$2 FROM lex WHERE a$2=$1 /* v=$32 */",&.{23}),"1");
    try tags(try bind(s,db,"","",&.{"7"},0,0),"2");
    try tags(try execute(s,db,"",0),"DC");
    try check(s.result.row(0)[0].integer==7);
    try sync(s,db);
    // OID-0 inference must skip an entire nested comment, including FROM and values.
    try tags(try parse(s,db,"","/* FROM missing $32 */ UPDATE lex SET v=$1 WHERE a$2=$2",&.{}),"1");
    try check(s.statementOids(&s.statementSlots()[0])[0]==23 and s.statementOids(&s.statementSlots()[0])[1]==23);
    try tags(try bind(s,db,"","",&.{"-5","7"},0,0),"2");
    try commandText(try execute(s,db,"",0),"UPDATE 1");
    try sync(s,db);
    try tags(try query(s,db,"SELECT v FROM lex"),"TDCZ");
    try check(s.result.row(0)[0].integer == -5);
    // exec_parse_message drops the unnamed statement before parsing: after
    // a lexical failure there is none (native 18.7: 26000).
    try tags(try parse(s,db,"","SELECT $1::int",&.{23}),"1");
    try state(try parse(s,db,"","SELECT /* unterminated $1",&.{}),"42601");
    try sync(s,db);
    try state(try bind(s,db,"","",&.{"9"},0,0),"26000");
    try sync(s,db);
}
fn parameterConstantSelect() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try startup(s, db);
    // A parameterized constant SELECT has no relation from which to infer.
    // Unknown inputs use the existing text fallback; SQL casts determine
    // expression types without requiring a fictitious FROM relation.
    try tags(try parse(s, db, "", "SELECT $1::json -> $2, $3::jsonb || $4::jsonb", &.{}), "1");
    try tags(try bind(s, db, "", "", &.{ "{\"x\":2.50}", "x", "{\"a\":1}", "{\"b\":2}" }, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "DC");
    try check(equal(s.result.row(0)[0].text.slice(), "2.50"));
    try check(s.result.column_types[0]==.json and s.result.column_types[1]==.jsonb);
    try sync(s, db);
}
fn inference() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try startup(s, db);
    _ = try query(s, db, "CREATE TABLE t (id INTEGER PRIMARY KEY, body TEXT, ok BOOLEAN)");
    try tags(try parse(s, db, "insert", "INSERT INTO t (body,id,ok) VALUES ($1,$2,$3)", &.{}), "1");
    try tags(try describe(s, db, 'S', "insert"), "tn");
    const insert_oids = s.statementOids(for (s.statementSlots()) |*statement_value| {
        if (statement_value.live and equal(statement_value.name.slice(), "insert")) break statement_value;
    } else return error.MissingStatement);
    try check(insert_oids[0] == 25 and insert_oids[1] == 23 and insert_oids[2] == 16);
    try tags(try bind(s, db, "", "insert", &.{ "123", "7", "true" }, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "C");
    try sync(s, db);
    try tags(try parse(s, db, "where", "SELECT * FROM t WHERE body = $1 AND id = $2", &.{}), "1");
    try tags(try bind(s, db, "", "where", &.{ "123", "7" }, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "DC");
    try check(equal(s.result.row(0)[1].text.slice(), "123"));
    try sync(s, db);
    try tags(try parse(s, db, "update", "UPDATE t SET body = $1 WHERE id = $2", &.{}), "1");
    try tags(try bind(s, db, "", "update", &.{ "456", "7" }, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "C");
    try sync(s, db);
    try tags(try parse(s, db, "mixed", "INSERT INTO t VALUES ($1,$2,$3)", &.{ 21, 0, 16 }), "1");
    try tags(try bind(s, db, "", "mixed", &.{ "\x00\x08", "999", "\x00" }, 1, 0), "2");
    try tags(try execute(s, db, "", 0), "C");
    try sync(s, db);
    try tags(try query(s, db, "SELECT body FROM t ORDER BY id"), "TDDCZ");
    try check(equal(s.result.row(0)[0].text.slice(), "456") and equal(s.result.row(1)[0].text.slice(), "999"));
    _ = try query(s, db, "CREATE SCHEMA \"Archive Names\"");
    _ = try query(s, db, "CREATE TABLE \"Archive Names\".\"Records\" (id INTEGER PRIMARY KEY, \"short\"\"note\" TEXT)");
    try tags(try parse(s, db, "scoped", "INSERT INTO \"Archive Names\".\"Records\" VALUES ($1,$2)", &.{}), "1");
    try tags(try bind(s, db, "", "scoped", &.{ "1", "archived" }, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "C");
    try sync(s, db);
    try tags(try query(s, db, "SELECT \"short\"\"note\" FROM \"Archive Names\".\"Records\""), "TDCZ");
    try check(equal(s.result.row(0)[0].text.slice(), "archived"));
}
/// The unnamed portal's SQL after Bind: the statement with parameters spliced.
fn portalText(s: *Session) ![]const u8 {
    for (s.portalSlots()) |*p| if (p.live and p.name.len == 0) return s.portalSource(p);
    return error.MissingPortal;
}
/// Parse, Bind and Execute `source` as the unnamed statement; check its tag.
fn boundCommand(s: *Session, db: *DB, source: []const u8, oids: []const u32, values: []const ?[]const u8, format: u16, tag: []const u8) !void {
    try tags(try parse(s, db, "", source, oids), "1");
    try tags(try bind(s, db, "", "", values, format, 0), "2");
    const executed = try execute(s, db, "", 0);
    try tags(executed, "C");
    try commandText(executed, tag);
    try sync(s, db);
}
fn columnValues(s: *Session, db: *DB, source: []const u8, wanted: [3]i64) !void {
    try tags(try query(s, db, source), "TDDDCZ");
    for (wanted, 0..) |value, i| try check(s.result.row(i)[0].integer == value);
}
/// NET-01: a bound integer is spliced as a self-contained token sequence. A
/// negative value after `-` must not open a `--` comment that drops the rest
/// of the statement, so `v-$1 ... WHERE id = $2` changes exactly one row.
fn negativeParameters() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try startup(s, db);
    _ = try query(s, db, "CREATE TABLE a (id INTEGER PRIMARY KEY, v INTEGER, w INTEGER)");
    _ = try query(s, db, "INSERT INTO a VALUES (1, 100, 0)");
    _ = try query(s, db, "INSERT INTO a VALUES (2, 100, 0)");
    _ = try query(s, db, "INSERT INTO a VALUES (3, 100, 0)");
    const update = "UPDATE a SET v = v-$1 WHERE id = $2";
    // int4, text then binary.
    try boundCommand(s, db, update, &.{ 23, 23 }, &.{ "-5", "1" }, 0, "UPDATE 1");
    try boundCommand(s, db, update, &.{ 23, 23 }, &.{ "\xff\xff\xff\xfb", "\x00\x00\x00\x01" }, 1, "UPDATE 1");
    try columnValues(s, db, "SELECT v FROM a ORDER BY id", .{ 110, 100, 100 });
    // int8, text then binary.
    try boundCommand(s, db, update, &.{ 20, 20 }, &.{ "-5", "2" }, 0, "UPDATE 1");
    try boundCommand(s, db, update, &.{ 20, 20 }, &.{ "\xff\xff\xff\xff\xff\xff\xff\xfb", "\x00\x00\x00\x00\x00\x00\x00\x02" }, 1, "UPDATE 1");
    try columnValues(s, db, "SELECT v FROM a ORDER BY id", .{ 110, 110, 100 });
    // int2 control: pg_types renders it as the quoted literal '-5'::smallint.
    try boundCommand(s, db, update, &.{ 21, 23 }, &.{ "-5", "3" }, 0, "UPDATE 1");
    try boundCommand(s, db, update, &.{ 21, 23 }, &.{ "\xff\xfb", "\x00\x00\x00\x03" }, 1, "UPDATE 1");
    try columnValues(s, db, "SELECT v FROM a ORDER BY id", .{ 110, 110, 110 });
    // OID 0: `v = $1` infers int4 for $1, which `w-$1` reuses.
    try tags(try parse(s, db, "", "UPDATE a SET v = $1, w = w-$1 WHERE id = $2", &.{}), "1");
    const described = try describe(s, db, 'S', "");
    try tags(described, "tn");
    var frames: Frames = .{ .bytes = described };
    try check(equal((try frames.next()).?.body, "\x00\x02\x00\x00\x00\x17\x00\x00\x00\x17"));
    try tags(try bind(s, db, "", "", &.{ "-5", "2" }, 0, 0), "2");
    try commandText(try execute(s, db, "", 0), "UPDATE 1");
    try sync(s, db);
    try columnValues(s, db, "SELECT v FROM a ORDER BY id", .{ 110, -5, 110 });
    try columnValues(s, db, "SELECT w FROM a ORDER BY id", .{ 0, 5, 0 });
    // A negative second operand: 10-(-3), not the comment 10--3.
    try tags(try parse(s, db, "", "SELECT $1-$2", &.{ 23, 23 }), "1");
    try tags(try bind(s, db, "", "", &.{ "10", "-3" }, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "DC");
    try check(s.result.row(0)[0].integer == 13);
    try sync(s, db);
    try tags(try parse(s, db, "", "SELECT $1-$2", &.{ 20, 20 }), "1");
    try tags(try bind(s, db, "", "", &.{ "\x00\x00\x00\x00\x00\x00\x00\x0a", "\xff\xff\xff\xff\xff\xff\xff\xfd" }, 1, 0), "2");
    try tags(try execute(s, db, "", 0), "DC");
    try check(s.result.row(0)[0].integer == 13);
    try sync(s, db);
    // A cast applies to the whole value: (-5)::text is '-5'.
    try tags(try parse(s, db, "", "SELECT $1::text", &.{23}), "1");
    try tags(try bind(s, db, "", "", &.{"-5"}, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "DC");
    try check(equal(s.result.row(0)[0].text.slice(), "-5"));
    try sync(s, db);
    // LIMIT/OFFSET accept only an integer token: non-negative values stay bare.
    try tags(try parse(s, db, "", "SELECT id FROM a ORDER BY id LIMIT $1 OFFSET $2", &.{ 23, 20 }), "1");
    try tags(try bind(s, db, "", "", &.{ "2", "1" }, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "DDC");
    try check(s.result.row(0)[0].integer == 2 and s.result.row(1)[0].integer == 3);
    try sync(s, db);
    try tags(try bind(s, db, "", "", &.{ "\x00\x00\x00\x01", "\x00\x00\x00\x00\x00\x00\x00\x00" }, 1, 0), "2");
    try tags(try execute(s, db, "", 0), "DC");
    try check(s.result.row(0)[0].integer == 1);
    try sync(s, db);
    // The spliced text: a negative is parenthesized, and a value is spaced
    // from any neighbor it would otherwise merge with into one token.
    try tags(try parse(s, db, "", update, &.{ 23, 20 }), "1");
    try tags(try bind(s, db, "", "", &.{ "-5", "2" }, 0, 0), "2");
    try check(equal(try portalText(s), "UPDATE a SET v = v-(-5) WHERE id = 2"));
    try sync(s, db);
    // This former interpolation-only probe is not a valid SQL template:
    // PostgreSQL rejects $2e1 as trailing junk; x$3 is one identifier.
    try state(try parse(s, db, "", "SELECT 'a'$1,$2e1,x$3,$4.5", &.{ 25, 23, 16, 20 }), "42601");
    try sync(s, db);
    try tags(try parse(s,db,"","SELECT $1/*$32*/,$2--$32\n,$3,$4",&.{25,23,16,20}),"1");
    try tags(try bind(s,db,"","",&.{"b","5","t","1"},0,0),"2");
    try check(equal(try portalText(s),"SELECT 'b'/*$32*/,5--$32\n,TRUE,1"));
    try sync(s,db);
    // An exponent sign on the left: `1e-$1` is not the decimal token 1e-5.
    // Native PostgreSQL rejects this malformed template at Parse (42601).
    // The shared tokenizer now catches it before Bind, rather than constructing
    // a different invalid SQL string. NET-01 valid-boundary coverage stays above.
    try state(try parse(s, db, "", "SELECT 1e-$1", &.{23}), "42601");
    try sync(s, db);
}
var capacity_template: [65000]u8 = undefined;
/// NET-01 review probes: the int8 minimum, negatives around operators, text
/// carrying quote and comment metacharacters, inferred int8 parameters, IN
/// and BETWEEN, NULL after `-`, and the capacity limit after splicing.
fn splicedParameterValues() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try startup(s, db);
    _ = try query(s, db, "CREATE TABLE a (id INTEGER PRIMARY KEY, v INTEGER, t TEXT)");
    _ = try query(s, db, "CREATE TABLE b (id INTEGER PRIMARY KEY, big BIGINT, w BIGINT)");
    _ = try query(s, db, "INSERT INTO a VALUES (1, 100, 'x')");
    _ = try query(s, db, "INSERT INTO a VALUES (2, 100, 'y')");
    _ = try query(s, db, "INSERT INTO a VALUES (3, 100, 'z')");
    _ = try query(s, db, "INSERT INTO b VALUES (1, 0, 0)");
    _ = try query(s, db, "INSERT INTO b VALUES (2, 0, 0)");
    // R1: the int8 minimum, binary and text, bare and cast.
    try tags(try parse(s, db, "", "SELECT $1, $1::text", &.{20}), "1");
    const minimums = [_][]const u8{ "\x80\x00\x00\x00\x00\x00\x00\x00", "-9223372036854775808" };
    const minimum_formats = [_]u16{ 1, 0 };
    for (minimums, minimum_formats) |value, format| {
        const values = [_]?[]const u8{value};
        try tags(try bind(s, db, "", "", &values, format, 0), "2");
        try tags(try execute(s, db, "", 0), "DC");
        const cell = s.result.row(0)[0];
        try check(cell == .integer and cell.integer == std.math.minInt(i64));
        try check(equal(s.result.row(0)[1].text.slice(), "-9223372036854775808"));
        try check(equal(try portalText(s), "SELECT (-9223372036854775808), (-9223372036854775808)::text"));
        try sync(s, db);
    }
    // R2: two negatives, unary minus, modulo and `*-`.
    try tags(try parse(s, db, "", "SELECT $1-$2, -$1, $1 % 3, $2*-$1", &.{ 23, 23 }), "1");
    try tags(try bind(s, db, "", "", &.{ "-5", "-3" }, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "DC");
    try check(equal(try portalText(s), "SELECT (-5)-(-3), -(-5), (-5) % 3, (-3)*-(-5)"));
    try check(s.result.row(0)[0].integer == -2);
    try check(s.result.row(0)[1].integer == 5);
    try check(s.result.row(0)[2].integer == -2);
    try check(s.result.row(0)[3].integer == -15);
    try sync(s, db);
    // R3: text carrying quote and comment metacharacters changes exactly one
    // row and round-trips byte for byte.
    const nasty = [_][]const u8{ "'--", "x'; DELETE FROM a; --", "/*", "*/", "\\'", "$1", "''", "a\nb--c", "' OR 1=1 --" };
    for (nasty) |text| {
        try tags(try parse(s, db, "", "UPDATE a SET t = $1 WHERE id = $2", &.{ 25, 23 }), "1");
        const values = [_]?[]const u8{ text, "2" };
        try tags(try bind(s, db, "", "", &values, 0, 0), "2");
        try commandText(try execute(s, db, "", 0), "UPDATE 1");
        try sync(s, db);
        try tags(try query(s, db, "SELECT t FROM a ORDER BY id"), "TDDDCZ");
        try check(equal(s.result.row(0)[0].text.slice(), "x"));
        try check(equal(s.result.row(1)[0].text.slice(), text));
        try check(equal(s.result.row(2)[0].text.slice(), "z"));
    }
    // R4: OID 0 inferred as int8 from `big = $1`, text then binary, `w-$1`.
    try tags(try parse(s, db, "", "UPDATE b SET big = $1, w = w-$1 WHERE id = $2", &.{}), "1");
    const described = try describe(s, db, 'S', "");
    var frames: Frames = .{ .bytes = described };
    try check(equal((try frames.next()).?.body, "\x00\x02\x00\x00\x00\x14\x00\x00\x00\x17"));
    try tags(try bind(s, db, "", "", &.{ "-5", "2" }, 0, 0), "2");
    try commandText(try execute(s, db, "", 0), "UPDATE 1");
    try sync(s, db);
    try tags(try bind(s, db, "", "", &.{ "\xff\xff\xff\xff\xff\xff\xff\xfb", "\x00\x00\x00\x02" }, 1, 0), "2");
    try commandText(try execute(s, db, "", 0), "UPDATE 1");
    try sync(s, db);
    try tags(try query(s, db, "SELECT big, w FROM b ORDER BY id"), "TDDCZ");
    try check(s.result.row(0)[0].integer == 0 and s.result.row(0)[1].integer == 0);
    try check(s.result.row(1)[0].integer == -5 and s.result.row(1)[1].integer == 10);
    // R5: parenthesized negatives inside IN lists and BETWEEN.
    _ = try query(s, db, "UPDATE a SET v = -7 WHERE id = 3");
    try tags(try parse(s, db, "", "SELECT id FROM a WHERE v IN ($1, $2) AND v BETWEEN $3 AND $4", &.{ 23, 23, 23, 23 }), "1");
    try tags(try bind(s, db, "", "", &.{ "-7", "-8", "-10", "-5" }, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "DC");
    try check(s.result.row(0)[0].integer == 3);
    try sync(s, db);
    // R6: NULL after `-` stays a NULL operand.
    try tags(try parse(s, db, "", "SELECT 1-$1", &.{23}), "1");
    try tags(try bind(s, db, "", "", &.{null}, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "DC");
    try check(s.result.row(0)[0] == .null_value);
    try sync(s, db);
    // R7: parentheses push a near-limit template past the old 64 KiB
    // portal buffer; the session heap (U-03) holds it now.
    const head = "SELECT $1";
    @memcpy(capacity_template[0..head.len], head);
    var at: usize = head.len;
    for (2..33) |n| {
        const part = try std.fmt.bufPrint(capacity_template[at..], "-${d}", .{n});
        at += part.len;
    }
    const tail = " --";
    @memcpy(capacity_template[at..][0..tail.len], tail);
    at += tail.len;
    @memset(capacity_template[at..], 'x');
    const oids: [32]u32 = @splat(20);
    try tags(try parse(s, db, "", &capacity_template, &oids), "1");
    const minimum_values: [32]?[]const u8 = @splat("\x80\x00\x00\x00\x00\x00\x00\x00");
    try tags(try bind(s, db, "", "", &minimum_values, 1, 0), "2");
    try check((try portalText(s)).len > capacity_template.len);
    try sync(s, db);
}
/// A negative bound LIMIT or OFFSET is spliced as `(-1)` (NET-01) and still
/// reports 2201W / 2201X, as PostgreSQL does. Non-negative counts stay bare.
fn negativeCounts() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try startup(s, db);
    _ = try query(s, db, "CREATE TABLE a (id INTEGER PRIMARY KEY)");
    _ = try query(s, db, "INSERT INTO a VALUES (1)");
    _ = try query(s, db, "INSERT INTO a VALUES (2)");
    const Case = struct { source: []const u8, spliced: []const u8, state: []const u8 };
    const cases = [_]Case{
        .{ .source = "SELECT id FROM a ORDER BY id LIMIT $1", .spliced = "SELECT id FROM a ORDER BY id LIMIT (-1)", .state = "2201W" },
        .{ .source = "SELECT id FROM a ORDER BY id OFFSET $1", .spliced = "SELECT id FROM a ORDER BY id OFFSET (-1)", .state = "2201X" },
        // FETCH FIRST is a row-count limit, reported as LIMIT is.
        .{ .source = "SELECT id FROM a ORDER BY id FETCH FIRST $1 ROWS ONLY", .spliced = "SELECT id FROM a ORDER BY id FETCH FIRST (-1) ROWS ONLY", .state = "2201W" },
    };
    const negatives = [_][]const u8{ "-1", "\xff\xff\xff\xff" };
    const formats = [_]u16{ 0, 1 };
    for (cases) |case| {
        try tags(try parse(s, db, "", case.source, &.{23}), "1");
        for (negatives, formats) |value, format| {
            const values = [_]?[]const u8{value};
            try tags(try bind(s, db, "", "", &values, format, 0), "2");
            try check(equal(try portalText(s), case.spliced));
            try state(try execute(s, db, "", 0), case.state);
            try sync(s, db);
        }
    }
    // FETCH FIRST shares the count path; a non-negative count stays bare.
    try tags(try parse(s, db, "", "SELECT id FROM a ORDER BY id FETCH FIRST $1 ROWS ONLY", &.{23}), "1");
    const ones = [_][]const u8{ "1", "\x00\x00\x00\x01" };
    for (ones, formats) |value, format| {
        const values = [_]?[]const u8{value};
        try tags(try bind(s, db, "", "", &values, format, 0), "2");
        try tags(try execute(s, db, "", 0), "DC");
        try check(s.result.row_count == 1 and s.result.row(0)[0].integer == 1);
        try sync(s, db);
    }
}
fn statementLifecycle() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try startup(s, db);
    _ = try query(s, db, "CREATE TABLE t (id INTEGER)");
    for (0..24) |i| {
        var names: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&names, "_pg3_{d}", .{i});
        try tags(try parse(s, db, name, "SELECT * FROM t", &.{}), "1");
        try tags(try bind(s, db, "", name, &.{}, 0, 0), "2");
        try tags(try execute(s, db, "", 0), "C");
        try sync(s, db);
        if (i % 2 == 0) {
            var sql_text: [128]u8 = undefined;
            const dealloc = try std.fmt.bufPrint(&sql_text, "DEALLOCATE \"{s}\"", .{name});
            try tags(try query(s, db, dealloc), "CZ");
        } else try tags(try close(s, db, 'S', name), "3");
    }
    try tags(try parse(s, db, "a", "SELECT * FROM t", &.{}), "1");
    try tags(try parse(s, db, "b", "SELECT * FROM t", &.{}), "1");
    try tags(try query(s, db, "DEALLOCATE PREPARE ALL;"), "CZ");
    for (s.statementSlots()) |statement| try check(!statement.live);
    try state(try query(s, db, "DEALLOCATE absent"), "26000");
    try tags(try parse(s, db, "c", "SELECT * FROM t", &.{}), "1");
    try state(try query(s, db, "DEALLOCATE c; DROP TABLE t"), "42601");
    try tags(try close(s, db, 'S', "c"), "3");

    // A and a share a hint bucket. Neither a collision nor a slot reused
    // after Close can change which prepared statement executes.
    try tags(try parse(s, db, "a", "SELECT 11", &.{}), "1");
    try tags(try parse(s, db, "A", "SELECT 22", &.{}), "1");
    for ([_][]const u8{ "a", "A", "a", "a" }, [_]i64{ 11, 22, 11, 11 }) |name, want| {
        try tags(try bind(s, db, "", name, &.{}, 0, 0), "2");
        try tags(try execute(s, db, "", 0), "DC");
        try check(s.result.row(0)[0].integer == want);
        try sync(s, db);
    }
    try tags(try close(s, db, 'S', "a"), "3");
    try tags(try parse(s, db, "fresh", "SELECT 33", &.{}), "1");
    try state(try bind(s, db, "", "a", &.{}, 0, 0), "26000");
    try sync(s, db);
    try tags(try parse(s, db, "a", "SELECT 44", &.{}), "1");
    try tags(try bind(s, db, "", "a", &.{}, 0, 0), "2");
    try tags(try execute(s, db, "", 0), "DC");
    try check(s.result.row(0)[0].integer == 44);
    try sync(s, db);
}
fn malformed() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try startup(s, db);
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init('Q');
    p.string("CREATE TABLE t (id INTEGER)");
    const packet = p.slice();
    for (0..packet.len) |i| {
        const reply = try s.handle(db, packet[0..i], &output);
        try check(reply.consumed == 0 and reply.written == 0);
    }
    var tiny: [8]u8 = undefined;
    if (s.handle(db, packet, &tiny)) |_| return error.SmallOutputAccepted else |err| try check(err == error.BufferTooSmall);
    try tags(try send(s, db, p), "CZ");
    const nozero = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    nozero.* = Packet.init('Q');
    nozero.append("SELECT * FROM t");
    try state(try send(s, db, nozero), "08P01");
    const extra = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    extra.* = Packet.init('S');
    extra.byte(0);
    try state(try send(s, db, extra), "08P01");
    try sync(s, db);
    const unknown = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    unknown.* = Packet.init('?');
    try state(try send(s, db, unknown), "0A000");
    try sync(s, db);
    const bad = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    bad.* = Packet.init('B');
    bad.string("");
    bad.string("");
    bad.number16(0xffff);
    try state(try send(s, db, bad), "26000");
    try sync(s, db);
    try tags(try parse(s, db, "p", "SELECT * FROM t WHERE id = $1", &.{20}), "1");
    try state(try bind(s, db, "", "p", &.{"\x00"}, 1, 0), "08P01");
    try sync(s, db);
    try state(try bind(s, db, "", "p", &.{"1; DROP TABLE t"}, 0, 0), "42804");
    try sync(s, db);
    try tags(try bind(s, db, "", "p", &.{"1"}, 0, 0), "2");
    // pq_getmsgint reads max_rows as signed: -1 fetches every row (RB-30).
    const every = try execute(s, db, "", 0xffffffff);
    try check(every.len != 0 and every[0] != 'E');
    try sync(s, db);
    try tags(try query(s, db, "SELECT * FROM t"), "TCZ");
    var invalid: [5]u8 = .{ 'Q', 0, 0, 0, 3 };
    const reply = try s.handle(db, &invalid, &output);
    try check(reply.close);
    try state(output[0..reply.written], "08P01");
    var oversized: [5]u8 = .{ 'Q', 0x7f, 0xff, 0xff, 0xff };
    const big = try s.handle(db, &oversized, &output);
    try check(big.close and big.consumed == 5);
    const s2 = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s2.* = .{};
    const missing = "\x00\x00\x00\x09\x00\x03\x00\x00\x00";
    const missing_reply = try s2.handle(db, missing, &output);
    try check(missing_reply.close and !s2.startup);
}
const scram_verifier = "SCRAM-SHA-256$4096:W22ZaJ0SNY7soEsUEjb6gQ==$WG5d8oPm3OtcPnkdi4Uo7BkeZkBFzpcXkuLmtbsT4qY=:wfPLwcE6nTWhTAmQ7tl2KeoiWGPlZqQxSrmfPwDl2dU=";
const scram_nonce = "%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0";
const scram_first = "n,,n=user,r=rOprNGfwEbeRWgbNEkqO";
const scram_final = "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=";
fn authStartup(s: anytype, db: anytype, username: []const u8) !void {
    try authStartupMechanisms(s, db, username, "SCRAM-SHA-256\x00\x00");
}

fn authStartupMechanisms(s: anytype, db: anytype, username: []const u8, mechanisms: []const u8) !void {
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init(0);
    p.len = 4;
    p.number32(196608);
    p.string("user");
    p.string(username);
    p.byte(0);
    put32(p.bytes[0..4], @intCast(p.len));
    const reply = try s.handle(db, p.bytes[0..p.len], &output);
    try check(reply.consumed == p.len and s.startup and !reply.close);
    var frames: Frames = .{ .bytes = output[0..reply.written] };
    const request = (try frames.next()) orelse return error.MissingAuthenticationRequest;
    try check(request.tag == 'R' and u32be(request.body[0..4]) == 10);
    try check(equal(request.body[4..], mechanisms));
    try check((try frames.next()) == null);
    try check(s.authentication.?.state == .initial);
}
fn authChallenge(s: anytype, db: anytype) ![]const u8 {
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init('p');
    p.string(scram.mechanism);
    p.number32(scram_first.len);
    p.append(scram_first);
    const bytes = p.slice();
    for (0..bytes.len) |i| {
        const partial = try s.handle(db, bytes[0..i], &output);
        try check(partial.consumed == 0 and partial.written == 0 and s.authentication.?.state == .initial);
    }
    const reply = try s.handle(db, bytes, &output);
    try check(!reply.close and reply.consumed == bytes.len);
    var frames: Frames = .{ .bytes = output[0..reply.written] };
    const challenge = (try frames.next()) orelse return error.MissingChallenge;
    try check(challenge.tag == 'R' and u32be(challenge.body[0..4]) == 11);
    try check((try frames.next()) == null);
    return challenge.body[4..];
}
fn authFirst(s: anytype, db: anytype) !void {
    try check(equal(try authChallenge(s, db), "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096"));
}
const RoutedDB = struct {
    pub const Result = DB.Result;
    calls: usize = 0,
    sql_calls: usize = 0,
    method: ?pg.StartupMethod = null,
    default_database: bool = false,
    expected_option: bool = false,

    pub fn execute(self: *@This(), _: []const u8, _: *Result) !void {
        self.sql_calls += 1;
        return error.UnsupportedStatement;
    }

    pub fn startupParameter(_: *@This(), _: []const u8, _: []const u8) !void {
        return error.LegacyStartupParameterCalled;
    }

    pub fn admitPostgresStartup(self: *@This(), request: pg.StartupAdmission) !void {
        self.calls += 1;
        self.method = request.method;
        if (!equal(request.user, "user")) return error.AdmissionDenied;
        self.default_database = equal(request.database, request.user);
        if (!self.default_database and !equal(request.database, "beta")) return error.DatabaseNotFound;
        var params = request.parameters();
        while (try params.next()) |param| {
            if (equal(param.key, "application_name") and equal(param.value, "registry")) self.expected_option = true;
            if (equal(param.key, "application_name") and equal(param.value, "refused")) return error.InvalidSettingValue;
        }
    }
};

fn routedStartup(database: ?[]const u8, duplicate: bool) Packet {
    return routedStartupNamed(database, duplicate, "registry");
}

fn routedStartupNamed(database: ?[]const u8, duplicate: bool, application: []const u8) Packet {
    const packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    packet.* = Packet.init(0);
    packet.len = 4;
    packet.number32(196608);
    packet.string("user");
    packet.string("user");
    if (database) |name| {
        packet.string("database");
        packet.string(name);
        if (duplicate) {
            packet.string("database");
            packet.string("beta");
        }
    }
    packet.string("application_name");
    packet.string(application);
    packet.byte(0);
    put32(packet.bytes[0..4], @intCast(packet.len));
    return packet.*;
}

fn routedStartupContracts() !void {
    const RoutedSession = pg.Session(RoutedDB);
    const verifier = try scram.Verifier.parse("user", scram_verifier);
    const proof = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    proof.* = Packet.init('p');
    proof.append(scram_final);
    const query_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    query_packet.* = Packet.init('Q');
    query_packet.string("SELECT 1");

    for ([_][]const u8{ "beta", "missing" }) |database| {
        var db: RoutedDB = .{};
        const session = &struct { var static_fixture: RoutedSession = undefined; }.static_fixture;
        session.* = .{};
        try session.configureAuthentication(&verifier, scram_nonce);
        var startup_packet = routedStartup(database, false);
        const frame_len = startup_packet.len;
        startup_packet.append(query_packet.slice());
        for (0..frame_len) |prefix| {
            const partial = try session.handle(&db, startup_packet.bytes[0..prefix], &output);
            try check(partial.consumed == 0 and partial.written == 0 and !partial.close and db.calls == 0);
        }
        const initial = try session.handle(&db, startup_packet.bytes[0..startup_packet.len], &output);
        try check(initial.consumed == frame_len and !initial.close and db.calls == 0 and db.sql_calls == 0);
        try tags(output[0..initial.written], "R");
        @memset(startup_packet.bytes[0..startup_packet.len], 0);
        try authFirst(session, &db);
        try check(db.calls == 0);
        const final = try session.handle(&db, proof.slice(), &output);
        try check(db.calls == 1 and db.method == .scram and !db.default_database);
        if (equal(database, "beta")) {
            try check(!final.close and db.expected_option);
            try tags(output[0..final.written], "RRSSSSSSSKZ");
        } else {
            try check(final.close);
            try tags(output[0..final.written], "E");
            try state(output[0..final.written], "3D000");
            try check((try session.handle(&db, query_packet.slice(), &output)).close and db.sql_calls == 0);
        }
    }

    var db: RoutedDB = .{};
    const wrong = &struct { var static_fixture: RoutedSession = undefined; }.static_fixture;
    wrong.* = .{};
    try wrong.configureAuthentication(&verifier, scram_nonce);
    try authStartup(wrong, &db, "wrong");
    try authFirst(wrong, &db);
    const denied = try wrong.handle(&db, proof.slice(), &output);
    try check(denied.close and db.calls == 0);
    try state(output[0..denied.written], "28P01");
    try check(equal(wrong.loginUser(), "wrong"));

    const trusted = &struct { var static_fixture: RoutedSession = undefined; }.static_fixture;
    trusted.* = .{};
    const startup_packet = routedStartup(null, false);
    const accepted = try trusted.handle(&db, startup_packet.bytes[0..startup_packet.len], &output);
    try check(!accepted.close and db.calls == 1 and db.method == .trusted and db.default_database and db.expected_option);
    try tags(output[0..accepted.written], "RSSSSSSSKZ");

    // A refused startup setting follows AuthenticationOk (after SASLFinal
    // under SCRAM), as PostgreSQL applies startup options in InitPostgres.
    var refused_db: RoutedDB = .{};
    const refused_trusted = &struct { var static_fixture: RoutedSession = undefined; }.static_fixture;
    refused_trusted.* = .{};
    const refused_packet = routedStartupNamed(null, false, "refused");
    const refused = try refused_trusted.handle(&refused_db, refused_packet.bytes[0..refused_packet.len], &output);
    try check(refused.close);
    try tags(output[0..refused.written], "RE");
    try stateAfterAuth(output[0..refused.written], "22023");
    const refused_scram = &struct { var static_fixture: RoutedSession = undefined; }.static_fixture;
    refused_scram.* = .{};
    try refused_scram.configureAuthentication(&verifier, scram_nonce);
    const refused_scram_packet = routedStartupNamed("beta", false, "refused");
    _ = try refused_scram.handle(&refused_db, refused_scram_packet.bytes[0..refused_scram_packet.len], &output);
    try authFirst(refused_scram, &refused_db);
    const refused_final = try refused_scram.handle(&refused_db, proof.slice(), &output);
    try check(refused_final.close);
    try tags(output[0..refused_final.written], "RRE");
    try stateAfterAuth(output[0..refused_final.written], "22023");

    const invalid_startup = &struct { var static_fixture: RoutedSession = undefined; }.static_fixture;
    invalid_startup.* = .{};
    const duplicate = routedStartup("beta", true);
    const rejected = try invalid_startup.handle(&db, duplicate.bytes[0..duplicate.len], &output);
    try check(rejected.close and db.calls == 1);
    try state(output[0..rejected.written], "08P01");
    try check((try invalid_startup.handle(&db, startup_packet.bytes[0..startup_packet.len], &output)).close and db.calls == 1);
}

fn channelBindingContracts() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    const verifier = try scram.Verifier.parse("user", scram_verifier);
    var digest: [32]u8 = undefined;
    for (&digest, 0..) |*byte, index| byte.* = @intCast(index);
    const first_plus = "p=tls-server-end-point,,n=user,r=rOprNGfwEbeRWgbNEkqO";
    const final_plus = "c=cD10bHMtc2VydmVyLWVuZC1wb2ludCwsAAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=nY1Wus9a+gM2DrbQ1msXFgyhW6KM5ktOxWiU+/P/EGY=";
    const wrong_binding = "c=cD10bHMtc2VydmVyLWVuZC1wb2ludCwsHx4dHBsaGRgXFhUUExIREA8ODQwLCgkIBwYFBAMCAQA=,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=TkrYLyZRx5vvXT58wSDsPw8PDJ6ElWOrU3s3Ur5v1Nc=";
    for ([_]bool{ false, true }) |required| {
        session.* = .{};
        try session.configureAuthentication(&verifier, scram_nonce);
        try session.configureChannelBinding(&digest, required);
        try authStartupMechanisms(session, db, "user", if (required)
            "SCRAM-SHA-256-PLUS\x00\x00"
        else
            "SCRAM-SHA-256-PLUS\x00SCRAM-SHA-256\x00\x00");
        const initial = &struct { var static_fixture: Packet = undefined; }.static_fixture;
        initial.* = Packet.init('p');
        initial.string(scram.mechanism_plus);
        initial.number32(first_plus.len);
        initial.append(first_plus);
        try tags(try send(session, db, initial), "R");
        const final = &struct { var static_fixture: Packet = undefined; }.static_fixture;
        final.* = Packet.init('p');
        final.append(if (required) wrong_binding else final_plus);
        const reply = try session.handle(db, final.slice(), &output);
        if (required) {
            try check(reply.close and session.authentication.?.state == .failed);
            try state(output[0..reply.written], "28P01");
        } else {
            try check(!reply.close and session.authentication.?.state == .complete);
            try tags(output[0..reply.written], "RRSSSSSSSKZ");
        }
    }

    session.* = .{};
    try session.configureAuthentication(&verifier, scram_nonce);
    try session.configureChannelBinding(&digest, true);
    try authStartupMechanisms(session, db, "user", "SCRAM-SHA-256-PLUS\x00\x00");
    const initial = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    initial.* = Packet.init('p');
    initial.string(scram.mechanism);
    initial.number32(scram_first.len);
    initial.append(scram_first);
    const rejected = try session.handle(db, initial.slice(), &output);
    try check(rejected.close and session.authentication.?.state == .failed);
    try state(output[0..rejected.written], "28P01");
    // The login a server logs for the failure: the StartupMessage user, and
    // the database defaulting to it (no secrets are kept).
    try check(equal(session.loginUser(), "user") and equal(session.loginDatabase(), "user"));
}

fn authenticationContracts() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    var v = try scram.Verifier.parse("user", scram_verifier);
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try s.configureAuthentication(&v, scram_nonce);
    // Configuration owns credential bytes, rather than borrowing caller state.
    v.stored_key[0] ^= 1;
    try authStartup(s, db, "user");
    try authFirst(s, db);
    const final = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    final.* = Packet.init('p');
    final.append(scram_final);
    const success = try send(s, db, final);
    try tags(success, "RRSSSSSSSKZ");
    var frames: Frames = .{ .bytes = success };
    const signature = (try frames.next()).?;
    try check(u32be(signature.body[0..4]) == 12);
    try check(equal(signature.body[4..], "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="));
    const ok = (try frames.next()).?;
    try check(u32be(ok.body[0..4]) == 0 and s.authentication.?.state == .complete);
    try tags(try query(s, db, "CREATE TABLE authenticated (id INTEGER PRIMARY KEY)"), "CZ");
    if (s.configureAuthentication(&v, scram_nonce)) |_| return error.AuthenticationReconfigured else |err| try check(err == error.AuthenticationState);
    v = try scram.Verifier.parse("user", scram_verifier);
    const wrong_user = &struct { var static_fixture: Session = undefined; }.static_fixture;
    wrong_user.* = .{};
    try wrong_user.configureAuthentication(&v, scram_nonce);
    try authStartup(wrong_user, db, "unknown-user");
    try authFirst(wrong_user, db);
    const invalid = try wrong_user.handle(db, final.slice(), &output);
    try check(invalid.close and wrong_user.authentication.?.state == .failed);
    try state(output[0..invalid.written], "28P01");
    try tags(output[0..invalid.written], "E");
    // No SQL, synchronization, prepared statement or replay can bypass auth.
    for ([_]u8{ 'Q', 'P', 'S', 'X', '?' }) |tag| {
        const pending = &struct { var static_fixture: Session = undefined; }.static_fixture;
        pending.* = .{};
        try pending.configureAuthentication(&v, scram_nonce);
        try authStartup(pending, db, "user");
        const packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
        packet.* = Packet.init(tag);
        if (tag == 'Q') packet.string("DROP TABLE authenticated");
        const rejected = try pending.handle(db, packet.slice(), &output);
        try check(rejected.close and pending.authentication.?.state == .failed);
        try state(output[0..rejected.written], "28P01");
        const closed = try pending.handle(db, final.slice(), &output);
        try check(closed.close and closed.written == 0);
    }
    for (0..5) |case| {
        const pending = &struct { var static_fixture: Session = undefined; }.static_fixture;
        pending.* = .{};
        try pending.configureAuthentication(&v, scram_nonce);
        try authStartup(pending, db, "user");
        const packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
        packet.* = Packet.init('p');
        packet.string(if (case == 0) "PLAIN" else scram.mechanism);
        packet.number32(if (case == 1) 0xffffffff else if (case == 2) 10000 else if (case == 3) 0 else scram_first.len);
        packet.append(if (case == 4) "bad-client-first" else scram_first);
        const rejected = try pending.handle(db, packet.slice(), &output);
        try check(rejected.close);
        try state(output[0..rejected.written], "28P01");
    }
    const bad_password = &struct { var static_fixture: Session = undefined; }.static_fixture;
    bad_password.* = .{};
    try bad_password.configureAuthentication(&v, scram_nonce);
    try authStartup(bad_password, db, "user");
    try authFirst(bad_password, db);
    final.bytes[final.len - 4] ^= 1;
    const failed = try bad_password.handle(db, final.slice(), &output);
    try check(failed.close);
    try state(output[0..failed.written], "28P01");
    try tags(try query(s, db, "SELECT * FROM authenticated"), "TCZ");
}
fn backendErrorStates() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try startup(s, db);
    const Case = struct { err: anyerror, state: []const u8 };
    const errors = [_]Case{
        .{ .err = error.QueryWorkLimit, .state = "54000" },
        .{ .err = error.QueryCanceled, .state = "57014" },
        .{ .err = error.SerializationFailure, .state = "40001" },
        .{ .err = error.TransactionCapacity, .state = "53200" },
        .{ .err = error.TransactionLogCapacity, .state = "53200" },
        .{ .err = error.StorageUnavailable, .state = "58030" },
        .{ .err = error.StorageFailure, .state = "58030" },
        .{ .err = error.FileWriteFailed, .state = "58030" },
        .{ .err = error.FileSyncFailed, .state = "58030" },
        .{ .err = error.FileTruncateFailed, .state = "58030" },
        .{ .err = error.WriterPoisoned, .state = "58030" },
    };
    for (errors) |case| {
        db.forced_error = case.err;
        const response = try query(s, db, "CREATE TABLE rejected (id INTEGER)");
        try state(response, case.state);
        try tags(response, "EZ");
        try check(db.raw.tableCount() == 0);
    }
}
fn fuzz() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    s.startup = true;
    var seed: u32 = 0x52a70d33;
    var packet: [128]u8 = undefined;
    for (0..4096) |case| {
        const length = 5 + case % 123;
        for (packet[0..length]) |*b| {
            seed = seed *% 1664525 +% 1013904223;
            b.* = @truncate(seed >> 24);
        }
        if (case % 2 == 0) put32(packet[1..5], @intCast(length - 1));
        s.failed = false;
        const reply = try s.handle(db, packet[0..length], &output);
        try check(reply.consumed <= length and reply.written <= output.len);
        if (reply.written != 0) {
            var frames: Frames = .{ .bytes = output[0..reply.written] };
            while (try frames.next()) |_| {}
        }
        fuzz_inputs += 1;
    }
}
/// Every engine error has an explicit SQLSTATE; none falls back to 54000.
fn errorStates() !void {
    inline for (@typeInfo(sql.Error).error_set.error_names.?) |name| {
        const err = @field(sql.Error, name);
        try check(pg.knownSqlstate(err) != null);
    }
    const expected = .{
        .{ error.UndefinedFunction, "42883" },         .{ error.TypeMismatch, "42804" },
        .{ error.InvalidTextRepresentation, "22P02" }, .{ error.IntegerOverflow, "22003" },
        .{ error.DivisionByZero, "22012" },            .{ error.AmbiguousFunction, "42725" },
        .{ error.InvalidArgumentForNthValue, "22016" },
        .{ error.InvalidArgumentForPowerFunction, "2201F" },
        .{ error.CannotCoerce, "42846" },              .{ error.StatementTooComplex, "54001" },
        .{ error.VersionCapacity, "53200" },           .{ error.InvalidColumnReference, "42P10" },
        .{ error.InvalidObjectDefinition, "42P17" },
    };
    inline for (expected) |pair| try check(equal(pg.knownSqlstate(pair[0]).?, pair[1]));
    try check(pg.knownSqlstate(error.SomethingUnknown) == null);
}

const stores = @import("db_store");
const Store = stores.Store(Raw);
const StoreSession = pg.Session(Store.Connection);
var store_output: [StoreSession.responseCapacity()]u8 = undefined;

fn storeSend(s: *StoreSession, db: *Store.Connection, p: *Packet) !pg.Reply {
    const reply = try s.handle(db, p.slice(), &store_output);
    packets += 1;
    return reply;
}

fn storeQuery(s: *StoreSession, db: *Store.Connection, source: []const u8) ![]const u8 {
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init('Q');
    p.string(source);
    const reply = try storeSend(s, db, p);
    try check(!reply.blocked and reply.consumed == p.len);
    return store_output[0..reply.written];
}

fn storeStartup(s: *StoreSession, db: *Store.Connection, options: []const u8) ![]const u8 {
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init(0);
    p.len = 4;
    p.number32(196608);
    p.string("user");
    p.string("ramsql");
    p.string("options");
    p.string(options);
    p.byte(0);
    put32(p.bytes[0..4], @intCast(p.len));
    const reply = try s.handle(db, p.bytes[0..p.len], &store_output);
    try check(reply.consumed == p.len and s.startup);
    return store_output[0..reply.written];
}

/// Whether `bytes` holds a ParameterStatus for `name` (with `value` when given).
fn parameterStatus(bytes: []const u8, name: []const u8, value: ?[]const u8) bool {
    var frames: Frames = .{ .bytes = bytes };
    while (frames.next() catch return false) |f| if (f.tag == 'S') {
        const key_end = std.mem.indexOfScalar(u8, f.body, 0) orelse return false;
        if (!equal(f.body[0..key_end], name)) continue;
        const rest = f.body[key_end + 1 ..];
        const value_end = std.mem.indexOfScalar(u8, rest, 0) orelse return false;
        return if (value) |wanted| equal(rest[0..value_end], wanted) else true;
    };
    return false;
}

fn detachedPrimaryKeys() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const db = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    db.* = .{ .store = store, .id = 1 };
    const s = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
    s.* = .{};
    const context = &struct { var static_fixture: Raw.ReadContext = undefined; }.static_fixture;
    context.* = .{};
    _ = try storeStartup(s, db, "");
    _ = try storeQuery(s, db, "CREATE TABLE pk (id BIGINT PRIMARY KEY)");
    _ = try storeQuery(s, db, "INSERT INTO pk VALUES (-9),(7)");
    const template = "SELECT id FROM pk WHERE id=$1";
    const replacement = "SELECT id FROM pk WHERE id=$1 AND 1=0";
    const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    p.* = Packet.init('P');
    p.string("");
    p.string(template);
    p.number16(1);
    p.number32(20);
    try tags(store_output[0..(try storeSend(s, db, p)).written], "1");
    p.* = Packet.init('B');
    p.string("held");
    p.string("");
    p.number16(1);
    p.number16(1);
    p.number16(1);
    p.number32(8);
    p.append("\xff\xff\xff\xff\xff\xff\xff\xf7");
    p.number16(1);
    p.number16(1);
    try tags(store_output[0..(try storeSend(s, db, p)).written], "2");

    // The unnamed Parse slot can be replaced before the named portal runs.
    p.* = Packet.init('P');
    p.string("");
    p.string(replacement);
    p.number16(1);
    p.number32(20);
    try tags(store_output[0..(try storeSend(s, db, p)).written], "1");
    p.* = Packet.init('D');
    p.byte('P');
    p.string("held");
    try tags(store_output[0..(try storeSend(s, db, p)).written], "T");
    p.* = Packet.init('E');
    p.string("held");
    p.number32(1);
    try check(s.detachedPrimaryKey(p.slice()) == null);
    p.* = Packet.init('E');
    p.string("held");
    p.number32(0);
    const frame = p.slice();
    try check(s.detachedPrimaryKey(frame[0..frame.len-1]) == null);
    const hint = s.detachedPrimaryKey(frame) orelse return error.MissingPrimaryKeyHint;
    try check(equal(hint.source, template) and hint.oid == 20 and hint.key == -9);
    const snap: Raw.Snapshot = .{.csn=store.database.csn};
    try check(db.detachedReadEligible());
    try check(try context.preparePrimaryKey(&store.database, hint.source, snap, .integer));
    db.read_context = context;
    db.running_statement = true;
    const wire = store_output[0..(try storeSend(s, db, p)).written];
    db.read_context = null;
    db.running_statement = false;
    try tags(wire, "DC");
    var frames: Frames = .{ .bytes = wire };
    const row = (try frames.next()).?;
    try check(u32be(row.body[2..6]) == 8 and equal(row.body[6..14], "\xff\xff\xff\xff\xff\xff\xff\xf7"));
    try check(s.detachedPrimaryKey(frame) == null);

    // NULL and signed text use the same owned candidate record. If no
    // matching read plan is installed, Execute continues through plain SQL.
    p.* = Packet.init('B');
    p.string("empty");
    p.string("");
    p.number16(1);
    p.number16(0);
    p.number16(1);
    p.number32(0xffffffff);
    p.number16(0);
    try tags(store_output[0..(try storeSend(s, db, p)).written], "2");
    p.* = Packet.init('E');
    p.string("empty");
    p.number32(0);
    const null_hint = s.detachedPrimaryKey(p.slice()) orelse return error.MissingPrimaryKeyHint;
    try check(null_hint.key == null and equal(null_hint.source, replacement));
    try tags(store_output[0..(try storeSend(s, db, p)).written], "C");
    const sync_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    sync_packet.* = Packet.init('S');
    try tags(store_output[0..(try storeSend(s, db, sync_packet)).written], "Z");

    p.* = Packet.init('B');
    p.string("text");
    p.string("");
    p.number16(0);
    p.number16(1);
    p.number32(2);
    p.append("+7");
    p.number16(0);
    try tags(store_output[0..(try storeSend(s, db, p)).written], "2");
    p.* = Packet.init('E');
    p.string("text");
    p.number32(0);
    try check((s.detachedPrimaryKey(p.slice()) orelse return error.MissingPrimaryKeyHint).key == 7);
    try tags(store_output[0..(try storeSend(s, db, p)).written], "C");
    try tags(store_output[0..(try storeSend(s, db, sync_packet)).written], "Z");

    // Describe uses the same worker AST workspace. A second Bind with the
    // original template can still hit the independent owned plan.
    try context.describe(&store.database, "SELECT 1", snap, &s.result);
    p.* = Packet.init('P');
    p.string("");
    p.string(template);
    p.number16(1);
    p.number32(20);
    try tags(store_output[0..(try storeSend(s, db, p)).written], "1");
    p.* = Packet.init('B');
    p.string("reused");
    p.string("");
    p.number16(0);
    p.number16(1);
    p.number32(1);
    p.byte('7');
    p.number16(0);
    try tags(store_output[0..(try storeSend(s, db, p)).written], "2");
    p.* = Packet.init('E');
    p.string("reused");
    p.number32(0);
    const repeated = s.detachedPrimaryKey(p.slice()) orelse return error.MissingPrimaryKeyHint;
    try check(try context.preparePrimaryKey(&store.database, repeated.source, snap, .integer));
    try check(context.primary_key_cache_hits == 1);
    db.read_context = context;
    db.running_statement = true;
    db.engine_session.values.role = 2468;
    try check(!try db.executeDetachedPrimaryKey(repeated.source, 20, repeated.key, "SELECT 7", &s.result));
    db.engine_session.values.role = 0;
    try tags(store_output[0..(try storeSend(s, db, p)).written], "DC");
    db.read_context = null;
    db.running_statement = false;
    try check(s.result.row_count == 1 and s.result.row(0)[0].integer == 7);

    try tags(store_output[0..(try storeSend(s, db, sync_packet)).written], "Z");
    const fused_bind = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    fused_bind.* = Packet.init('B');
    fused_bind.string("");
    fused_bind.string("");
    fused_bind.number16(1);
    fused_bind.number16(1);
    fused_bind.number16(1);
    fused_bind.number32(8);
    fused_bind.append("\xff\xff\xff\xff\xff\xff\xff\xf7");
    fused_bind.number16(1);
    fused_bind.number16(1);
    const fused_execute = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    fused_execute.* = Packet.init('E');
    fused_execute.string("");
    fused_execute.number32(0);
    var exchange_bytes: [128]u8 = undefined;
    var request_len: usize = 0;
    for ([_][]const u8{ fused_bind.slice(), fused_execute.slice(), sync_packet.slice() }) |item| {
        @memcpy(exchange_bytes[request_len..][0..item.len], item);
        request_len += item.len;
    }
    const request = exchange_bytes[0..request_len];
    try check(s.detachedKeyExchange(request[0 .. request.len - 1]) == null);
    const exchange = s.detachedKeyExchange(request) orelse return error.MissingPrimaryKeyExchange;
    const local = exchange.localRequest(request) orelse return error.MissingLocalKeyShape;
    try check(local.match(request) == -9);
    try check(exchange.localRequest(request[0 .. request.len - 1]) == null);
    var other_key: [128]u8 = undefined;
    @memcpy(other_key[0..request_len], request);
    std.mem.writeInt(i64, other_key[local.key_offset..][0..8], 7, .big);
    const changed = s.detachedKeyExchange(other_key[0..request_len]) orelse return error.MissingPrimaryKeyExchange;
    try check(local.match(other_key[0..request_len]) == changed.key.key and changed.key.key == 7);
    other_key[request_len - 1] = 5;
    try check(local.match(other_key[0..request_len]) == null);
    s.result.row_count = 0;
    db.read_context = context;
    db.running_statement = true;
    const fused = (try s.handleDetachedKeyExchange(db, exchange, &store_output)) orelse return error.MissedRetainedKeyExchange;
    db.read_context = null;
    db.running_statement = false;
    try check(fused.consumed == request.len and context.primary_key_cache_hits == 2 and s.result.row_count == 0);
    try tags(store_output[0..fused.written], "2DCZ");
    var fused_frames: Frames = .{ .bytes = store_output[0..fused.written] };
    _ = try fused_frames.next();
    const fused_row = (try fused_frames.next()).?;
    try check(equal(fused_row.body[6..14], "\xff\xff\xff\xff\xff\xff\xff\xf7"));

    _ = try storeQuery(s, db, "UPDATE pk SET id=8 WHERE id=7");
    const after: Raw.Snapshot = .{.csn=store.database.csn};
    const old_key: Raw.Cell = .{.integer=7};
    try check(!try context.runCachedPrimaryKey(&store.database, template, after, .integer, &old_key, &s.result));
    try check(!try context.runPrimaryKey(&store.database, after, &old_key, &s.result));
    try check(try context.preparePrimaryKey(&store.database, template, after, .integer));
    try check(context.primary_key_cache_hits == 2);
    try check(try context.runPrimaryKey(&store.database, after, &old_key, &s.result));
    try check(s.result.row_count == 0);

    // A detached statement Describe of an untyped parameter binds in the
    // read context, never in the Database's node pool: a writer holding
    // the store parses there at the same time (a regression run bound a
    // shorter statement's text with the writer's identifiers).
    p.* = Packet.init('P');
    p.string("typed");
    p.string("SELECT id, $1 AS other FROM pk WHERE id=8");
    p.number16(0);
    try tags(store_output[0..(try storeSend(s, db, p)).written], "1");
    const shared_nodes = store.database.workspace.nodes.len;
    const shared_first = store.database.workspace.nodes.nodes[0];
    p.* = Packet.init('D');
    p.byte('S');
    p.string("typed");
    db.read_context = context;
    db.running_statement = true;
    const described = store_output[0..(try storeSend(s, db, p)).written];
    db.read_context = null;
    db.running_statement = false;
    try tags(described, "tT");
    try check(store.database.workspace.nodes.len == shared_nodes);
    try check(std.mem.eql(u8, std.mem.asBytes(&store.database.workspace.nodes.nodes[0]), std.mem.asBytes(&shared_first)));
    var described_frames: Frames = .{ .bytes = described };
    const parameters = (try described_frames.next()).?;
    try check(std.mem.readInt(u16, parameters.body[0..2], .big) == 1 and std.mem.readInt(u32, parameters.body[2..6], .big) == 25);
    // The same for a statement without parameters (psql's \gdesc): the
    // reactor takes its Describe detached.
    p.* = Packet.init('P');
    p.string("plain");
    p.string("SELECT 1 AS x, id FROM pk");
    p.number16(0);
    try tags(store_output[0..(try storeSend(s, db, p)).written], "1");
    const plain_nodes = store.database.workspace.nodes.len;
    const plain_first = store.database.workspace.nodes.nodes[0];
    p.* = Packet.init('D');
    p.byte('S');
    p.string("plain");
    try check(s.detachedCandidate(p.slice()) != null);
    db.read_context = context;
    db.running_statement = true;
    const plain = store_output[0..(try storeSend(s, db, p)).written];
    db.read_context = null;
    db.running_statement = false;
    try tags(plain, "tT");
    try check(store.database.workspace.nodes.len == plain_nodes);
    try check(std.mem.eql(u8, std.mem.asBytes(&store.database.workspace.nodes.nodes[0]), std.mem.asBytes(&plain_first)));
}

fn commandTag(bytes: []const u8, wanted: []const u8) !void {
    var frames: Frames = .{ .bytes = bytes };
    while (try frames.next()) |f| if (f.tag == 'C') {
        try check(equal(f.body[0 .. f.body.len - 1], wanted));
        return;
    };
    return error.MissingCommandTag;
}

fn completedStoreCommand(s: *StoreSession, db: *Store.Connection, source: []const u8, expected: []const u8, extended_query: bool) !void {
    errdefer std.debug.print("{s} completion for {s}\n", .{ if (extended_query) "extended" else "simple", source });
    if (!extended_query) {
        const bytes = try storeQuery(s, db, source);
        try tagsAfterNotices(bytes, "CZ");
        try commandTag(bytes, expected);
        return;
    }
    const parse_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    parse_packet.* = Packet.init('P');
    parse_packet.string("");
    parse_packet.string(source);
    parse_packet.number16(0);
    const parsed = try storeSend(s, db, parse_packet);
    try tags(store_output[0..parsed.written], "1");

    const bind_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    bind_packet.* = Packet.init('B');
    bind_packet.string("");
    bind_packet.string("");
    bind_packet.number16(0);
    bind_packet.number16(0);
    bind_packet.number16(0);
    const bound = try storeSend(s, db, bind_packet);
    try tags(store_output[0..bound.written], "2");

    const execute_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    execute_packet.* = Packet.init('E');
    execute_packet.string("");
    execute_packet.number32(0);
    const executed = try storeSend(s, db, execute_packet);
    const bytes = store_output[0..executed.written];
    try tagsAfterNotices(bytes, "C");
    try commandTag(bytes, expected);

    const sync_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    sync_packet.* = Packet.init('S');
    const synchronized = try storeSend(s, db, sync_packet);
    try tags(store_output[0..synchronized.written], "Z");
}

/// PostgreSQL 18.3 reports affected rows for MERGE and the source rows of
/// populated CREATE AS statements. Their result sets remain empty.
fn nativeCommandCompletions(extended_query: bool) !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const db = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    db.* = .{ .store = store, .id = 1 };
    defer db.disconnect();
    const session = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
    session.* = .{};
    _ = try storeStartup(session, db, "");
    const fixture = [_]struct { source: []const u8, completion: []const u8 }{
        .{ .source = "CREATE TABLE completion_src (id INT PRIMARY KEY, value INT)", .completion = "CREATE TABLE" },
        .{ .source = "INSERT INTO completion_src VALUES (1,11),(2,22),(3,33)", .completion = "INSERT 0 3" },
        .{ .source = "BEGIN", .completion = "BEGIN" },
        .{ .source = "SET CONSTRAINTS ALL IMMEDIATE", .completion = "SET CONSTRAINTS" },
        .{ .source = "COMMIT", .completion = "COMMIT" },
        .{ .source = "CREATE INDEX completion_ix ON completion_src (value)", .completion = "CREATE INDEX" },
        .{ .source = "CREATE INDEX IF NOT EXISTS completion_ix ON completion_src (value)", .completion = "CREATE INDEX" },
        .{ .source = "CREATE INDEX completion_adv ON completion_src ((value+1)) INCLUDE (id) WHERE value IS NOT NULL", .completion = "CREATE INDEX" },
        .{ .source = "CREATE VIEW completion_view AS SELECT id FROM completion_src", .completion = "CREATE VIEW" },
    };
    for (fixture) |command| try completedStoreCommand(session, db, command.source, command.completion, extended_query);
    try tags(try storeQuery(session, db, "DROP VIEW completion_view"), "CZ");

    try completedStoreCommand(session, db, "CREATE TEMP TABLE completion_copy AS SELECT id FROM completion_src", "SELECT 3", extended_query);
    try completedStoreCommand(session, db, "DROP TABLE completion_copy", "DROP TABLE", extended_query);
    try completedStoreCommand(session, db, "CREATE TABLE completion_copy AS SELECT id FROM completion_src WHERE FALSE", "SELECT 0", extended_query);
    try completedStoreCommand(session, db, "CREATE TABLE IF NOT EXISTS completion_copy AS SELECT id FROM completion_src", "CREATE TABLE AS", extended_query);
    try completedStoreCommand(session, db, "DROP TABLE completion_copy", "DROP TABLE", extended_query);
    try completedStoreCommand(session, db, "CREATE TABLE completion_copy AS SELECT id FROM completion_src WITH NO DATA", "CREATE TABLE AS", extended_query);
    try completedStoreCommand(session, db, "DROP TABLE completion_copy", "DROP TABLE", extended_query);

    try completedStoreCommand(session, db, "CREATE MATERIALIZED VIEW completion_mv AS SELECT id FROM completion_src WHERE id <= 2", "SELECT 2", extended_query);
    try completedStoreCommand(session, db, "REFRESH MATERIALIZED VIEW completion_mv", "REFRESH MATERIALIZED VIEW", extended_query);
    try tags(try storeQuery(session, db, "DROP MATERIALIZED VIEW completion_mv"), "CZ");
    try completedStoreCommand(session, db, "CREATE MATERIALIZED VIEW completion_mv AS SELECT id FROM completion_src WHERE FALSE", "SELECT 0", extended_query);
    try tags(try storeQuery(session, db, "DROP MATERIALIZED VIEW completion_mv"), "CZ");
    try completedStoreCommand(session, db, "CREATE MATERIALIZED VIEW completion_mv AS SELECT id FROM completion_src WITH NO DATA", "CREATE MATERIALIZED VIEW", extended_query);
    try tags(try storeQuery(session, db, "DROP MATERIALIZED VIEW completion_mv"), "CZ");

    try completedStoreCommand(session, db, "CREATE TABLE completion_dst (id INT PRIMARY KEY, value INT)", "CREATE TABLE", extended_query);
    try completedStoreCommand(session, db, "INSERT INTO completion_dst VALUES (1,0),(2,0)", "INSERT 0 2", extended_query);
    const merge_source = "MERGE INTO completion_dst d USING completion_src s ON d.id=s.id ";
    try completedStoreCommand(session, db, merge_source ++
        "WHEN MATCHED AND s.id=2 THEN DELETE WHEN MATCHED THEN UPDATE SET value=s.value " ++
        "WHEN NOT MATCHED THEN INSERT (id,value) VALUES (s.id,s.value)", "MERGE 3", extended_query);
    try completedStoreCommand(session, db, merge_source ++
        "WHEN MATCHED THEN DO NOTHING WHEN NOT MATCHED THEN DO NOTHING", "MERGE 0", extended_query);
    try tags(try storeQuery(session, db, "SELECT id,value FROM completion_dst ORDER BY id"), "TDDCZ");
    try check(session.result.row_count == 2 and session.result.row(0)[1].integer == 11 and session.result.row(1)[1].integer == 33);
}

/// SCRAM proof and committed catalog policy both precede readiness. The
/// authenticated role stays connection-local across other sessions' statements.
fn roleAuthenticationContracts() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const admin = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    admin.* = .{ .store = store, .id = 1 };
    var result: Raw.Result = .{};
    const username = "wire_reader";
    // The SASL name in the known vector differs from the startup name.
    // PostgreSQL identifies the login by the StartupMessage user.
    const verifier = try scram.Verifier.parse(username, scram_verifier);
    try admin.execute("CREATE TABLE auth_rows (id INT PRIMARY KEY)", &result);
    try admin.execute("INSERT INTO auth_rows VALUES (7)", &result);
    const denied = [_][]const u8{
        "BEGIN",
        "ROLLBACK",
        "ALTER ROLE wire_reader LOGIN CONNECTION LIMIT 0",
        "ALTER ROLE wire_reader CONNECTION LIMIT -1",
    };
    const final = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    final.* = Packet.init('p');
    final.append(scram_final);
    for (denied, 0..) |setup, index| {
        try admin.execute(setup, &result);
        if (index == 0) try admin.execute("CREATE ROLE wire_reader LOGIN", &result);
        if (index == 1) try admin.execute("CREATE ROLE wire_reader NOLOGIN", &result);
        const conn = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
        conn.* = .{ .store = store, .id = 2 };
        defer conn.disconnect();
        const session = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
        session.* = .{};
        try session.configureRoleAuthentication(&verifier, scram_nonce);
        try authStartup(session, conn, username);
        try authFirst(session, conn);
        const reply = try storeSend(session, conn, final);
        const bytes = store_output[0..reply.written];
        if (index != denied.len - 1) {
            try check(reply.close and session.authentication.?.state == .failed);
            if (index == 0) {
                // No such role: the password exchange fails.
                try state(bytes, "28P01");
                try tags(bytes, "E");
            } else {
                // InitializeSessionUserId after AuthenticationOk: NOLOGIN
                // (28000), then CONNECTION LIMIT 0 (53300).
                try tags(bytes, "RRE");
                try check(std.mem.indexOf(u8, bytes, if (index == 1) "C28000\x00" else "C53300\x00") != null);
                try check(std.mem.indexOf(u8, bytes, if (index == 1) "role \"wire_reader\" is not permitted to log in" else "too many connections for role \"wire_reader\"") != null);
            }
            continue;
        }
        try check(!reply.close and session.authentication.?.state == .complete);
        try tags(bytes, "RRSSSSSSSSSKZ");
        try check(!conn.detachedReadEligible());
        try tags(try storeQuery(session, conn, "SELECT current_user,session_user"), "TDCZ");
        try check(equal(session.result.row(0)[0].text.slice(), username));
        try check(equal(session.result.row(0)[1].text.slice(), username));
        try state(try storeQuery(session, conn, "SELECT id FROM auth_rows"), "42501");
        try state(try storeQuery(session, conn, "SET ROLE ramsql"), "42501");
        try admin.execute("GRANT SELECT ON auth_rows TO wire_reader", &result);
        try tags(try storeQuery(session, conn, "SELECT id FROM auth_rows"), "TDCZ");
        try check(session.result.row(0)[0].integer == 7);
        try state(try storeQuery(session, conn, "INSERT INTO auth_rows VALUES (8)"), "42501");
        try admin.execute("REVOKE SELECT ON auth_rows FROM wire_reader", &result);
        try state(try storeQuery(session, conn, "SELECT id FROM auth_rows"), "42501");
        try tags(try storeQuery(session, conn, "SELECT current_user"), "TDCZ");
        try check(equal(session.result.row(0)[0].text.slice(), username));
    }
    // CONNECT on the database (privileges lane, wave 6): without it the
    // authenticated login ends with AuthenticationOk and FATAL 42501, as
    // PostgreSQL's CheckMyDatabase; a grant to the role admits it again.
    try admin.execute("REVOKE CONNECT ON DATABASE postgres FROM PUBLIC", &result);
    for (0..2) |attempt| {
        if (attempt == 1) try admin.execute("GRANT CONNECT ON DATABASE postgres TO wire_reader", &result);
        const conn = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
        conn.* = .{ .store = store, .id = 3 };
        defer conn.disconnect();
        const session = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
        session.* = .{};
        try session.configureRoleAuthentication(&verifier, scram_nonce);
        try authStartup(session, conn, username);
        try authFirst(session, conn);
        const reply = try storeSend(session, conn, final);
        const bytes = store_output[0..reply.written];
        if (attempt == 1) {
            try check(!reply.close and session.authentication.?.state == .complete);
            try tags(bytes, "RRSSSSSSSSSKZ");
            continue;
        }
        try check(reply.close and session.authentication.?.state == .failed);
        try tags(bytes, "RRE");
        var frames: Frames = .{ .bytes = bytes };
        _ = try frames.next();
        _ = try frames.next();
        try state(bytes[frames.at..], "42501");
    }
    admin.disconnect();
}

fn multiRoleAuthenticationContracts() !void {
    // RFC transcript mechanics with a different test password and salt for the
    // second verifiable role. Both use the same intentionally fixed nonce.
    const other_verifier = "SCRAM-SHA-256$4096:MDEyMzQ1Njc4OWFiY2RlZg==$GMpbT//rWKObQbSawPqvfUW4OmH321xfwSWfNehMw/Y=:5IIYX4OfSJA40uDIkR6wxPZaiTGxtpp9DmOzzZ+mWvU=";
    const other_challenge = "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=MDEyMzQ1Njc4OWFiY2RlZg==,i=4096";
    const other_final = "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=uWcRpP4Hd5GzkYzar749UqtUeVO8SfcFOV/MQSJVRfc=";
    const verifiers = [_]scram.Verifier{
        try scram.Verifier.parse("wire_reader", scram_verifier),
        try scram.Verifier.parse("WireOther", other_verifier),
    };
    const credentials = try scram.Credentials.init(&verifiers, @splat(0x67));
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const admin = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    admin.* = .{ .store = store, .id = 1 };
    defer admin.disconnect();
    var result: Raw.Result = .{};
    try admin.execute("CREATE ROLE wire_reader LOGIN", &result);
    try admin.execute("CREATE ROLE \"WireOther\" LOGIN", &result);
    try admin.execute("CREATE TABLE auth_rows (id INT PRIMARY KEY)", &result);
    try admin.execute("INSERT INTO auth_rows VALUES (7)", &result);
    try admin.execute("GRANT SELECT ON auth_rows TO wire_reader", &result);

    for (&verifiers, [_][]const u8{ scram_final, other_final }, 0..) |*verifier, proof, index| {
        const conn = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
        conn.* = .{ .store = store, .id = 2 };
        defer conn.disconnect();
        const session = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
        session.* = .{};
        try session.configureRoleCredentials(&credentials, scram_nonce);
        try authStartup(session, conn, verifier.identity());
        if (index == 0) try authFirst(session, conn) else try check(equal(try authChallenge(session, conn), other_challenge));
        const final = &struct { var static_fixture: Packet = undefined; }.static_fixture;
        final.* = Packet.init('p');
        final.append(proof);
        const reply = try storeSend(session, conn, final);
        try check(!reply.close and session.authentication.?.state == .complete);
        try tags(store_output[0..reply.written], "RRSSSSSSSSSKZ");
        try tags(try storeQuery(session, conn, "SELECT current_user,session_user"), "TDCZ");
        try check(equal(session.result.row(0)[0].text.slice(), verifier.identity()));
        try check(equal(session.result.row(0)[1].text.slice(), verifier.identity()));
        const read = try storeQuery(session, conn, "SELECT id FROM auth_rows");
        if (index == 0) try tags(read, "TDCZ") else try state(read, "42501");
    }

    var wrong: [128]u8 = undefined;
    var wrong_len: usize = 0;
    for ([_][]const u8{ "wire_reader", "wireother", "WireOther" }, 0..) |username, index| {
        const conn = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
        conn.* = .{ .store = store, .id = 2 };
        defer conn.disconnect();
        const session = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
        session.* = .{};
        try session.configureRoleCredentials(&credentials, scram_nonce);
        try authStartup(session, conn, username);
        const challenge = try authChallenge(session, conn);
        try check(challenge.len == other_challenge.len and std.mem.endsWith(u8, challenge, ",i=4096"));
        if (index == 1) try check(!equal(challenge, other_challenge));
        if (index == 2) try admin.execute("ALTER ROLE \"WireOther\" NOLOGIN", &result);
        const final = &struct { var static_fixture: Packet = undefined; }.static_fixture;
        final.* = Packet.init('p');
        final.append(other_final);
        const reply = try storeSend(session, conn, final);
        const bytes = store_output[0..reply.written];
        try check(reply.close and session.authentication.?.state == .failed);
        if (index == 2) {
            // The right password for a NOLOGIN role: AuthenticationOk, then
            // FATAL 28000 (PostgreSQL's InitializeSessionUserId).
            try tags(bytes, "RRE");
            try check(std.mem.indexOf(u8, bytes, "role \"WireOther\" is not permitted to log in") != null);
            continue;
        }
        try state(bytes, "28P01");
        try tags(bytes, "E");
        if (index == 0) {
            wrong_len = bytes.len;
            @memcpy(wrong[0..wrong_len], bytes);
        } else try check(equal(wrong[0..wrong_len], bytes));
    }

    const invalid = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
    invalid.* = .{};
    if (invalid.configureRoleCredentials(&credentials, "short")) |_| return error.InvalidNonceAccepted else |err| try check(err == error.InvalidNonce);
    const closed = try invalid.handle(admin, "", &store_output);
    try check(closed.close and closed.written == 0);
}

/// Catalog-stored role passwords (configureCatalogPasswords): a role whose
/// rolpassword is a SCRAM secret authenticates with it, other roles keep
/// the configured credentials; VALID UNTIL, md5 secrets, NOLOGIN and
/// CONNECTION LIMIT behave as PostgreSQL 18 with scram-sha-256.
var catalog_now: ?i64 = null;
fn catalogClock() ?i64 {
    return catalog_now;
}
var catalog_sessions: usize = 0;
fn catalogSessions(_: *const Store, _: u32) usize {
    return catalog_sessions;
}
var catalog_entropy: u8 = 0;
fn catalogEntropy(out: []u8) bool {
    for (out) |*byte| {
        catalog_entropy +%= 1;
        byte.* = catalog_entropy;
    }
    return true;
}

/// The SCRAM client's final message for `password` and a server-first message.
var client_final: [256]u8 = undefined;
fn clientFinal(password: []const u8, server_first: []const u8) ![]const u8 {
    const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
    const Sha256 = std.crypto.hash.sha2.Sha256;
    const b64 = std.base64.standard;
    var parts = std.mem.splitScalar(u8, server_first, ',');
    const nonce = (parts.next() orelse return error.BadChallenge)[2..];
    const salt_text = (parts.next() orelse return error.BadChallenge)[2..];
    const rounds = try std.fmt.parseInt(u32, (parts.next() orelse return error.BadChallenge)[2..], 10);
    var salt: [64]u8 = undefined;
    const salt_len = try b64.Decoder.calcSizeForSlice(salt_text);
    try b64.Decoder.decode(salt[0..salt_len], salt_text);
    var salted: [32]u8 = undefined;
    try std.crypto.pwhash.pbkdf2(&salted, password, salt[0..salt_len], rounds, Hmac);
    var client_key: [32]u8 = undefined;
    Hmac.create(&client_key, "Client Key", &salted);
    var stored_key: [32]u8 = undefined;
    Sha256.hash(&client_key, &stored_key, .{});
    var without_proof: [160]u8 = undefined;
    const final_bare = try std.fmt.bufPrint(&without_proof, "c=biws,r={s}", .{nonce});
    var message: [512]u8 = undefined;
    const auth_message = try std.fmt.bufPrint(&message, "{s},{s},{s}", .{ scram_first[3..], server_first, final_bare });
    var signature: [32]u8 = undefined;
    Hmac.create(&signature, auth_message, &stored_key);
    var proof: [32]u8 = undefined;
    for (&proof, client_key, signature) |*out, a, b| out.* = a ^ b;
    var encoded: [44]u8 = undefined;
    return std.fmt.bufPrint(&client_final, "{s},p={s}", .{ final_bare, b64.Encoder.encode(&encoded, &proof) });
}

var catalog_setting: [64]u8 = undefined;
var catalog_setting_len: usize = 0;

/// One role login with the configured credentials (and the catalog when
/// `catalog`): "ok" after a complete login, else the refusal bytes.
fn catalogLogin(store: *Store, credentials: *const scram.Credentials, catalog: bool, user: []const u8, password: []const u8) ![]const u8 {
    const conn = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    conn.* = .{ .store = store, .id = 2 };
    defer conn.disconnect();
    const session = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
    session.* = .{};
    try session.configureRoleCredentials(credentials, scram_nonce);
    if (catalog) try session.configureCatalogPasswords();
    try authStartup(session, conn, user);
    const final = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    final.* = Packet.init('p');
    final.append(try clientFinal(password, try authChallenge(session, conn)));
    const reply = try storeSend(session, conn, final);
    if (!reply.close) {
        try check(session.authentication.?.state == .complete);
        try tags(try storeQuery(session, conn, "SELECT session_user"), "TDCZ");
        try check(equal(session.result.row(0)[0].text.slice(), user));
        try tags(try storeQuery(session, conn, "SHOW search_path"), "TDCZ");
        const value = session.result.row(0)[0].text.slice();
        @memcpy(catalog_setting[0..value.len], value);
        catalog_setting_len = value.len;
        return "ok";
    }
    try check(session.authentication.?.state == .failed);
    return store_output[0..reply.written];
}

fn catalogPasswordContracts() !void {
    const other_verifier = "SCRAM-SHA-256$4096:MDEyMzQ1Njc4OWFiY2RlZg==$GMpbT//rWKObQbSawPqvfUW4OmH321xfwSWfNehMw/Y=:5IIYX4OfSJA40uDIkR6wxPZaiTGxtpp9DmOzzZ+mWvU=";
    // The configured credentials know only wire_file, with the RFC 7677
    // password "pencil".
    const verifiers = [_]scram.Verifier{
        try scram.Verifier.parse("wire_file", scram_verifier),
        try scram.Verifier.parse("wire_other", other_verifier),
    };
    const credentials = try scram.Credentials.init(&verifiers, @splat(0x5a));
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    catalog_now = 820_540_800_000_000; // 2026-01-01 in PostgreSQL microseconds
    store.wall_clock = &catalogClock;
    store.entropy = &catalogEntropy;
    const admin = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    admin.* = .{ .store = store, .id = 1 };
    defer admin.disconnect();
    var result: Raw.Result = .{};
    try admin.execute("CREATE ROLE wire_sql LOGIN PASSWORD 'sql-pass'", &result);
    try admin.execute("CREATE ROLE wire_file LOGIN", &result);
    try admin.execute("ALTER ROLE wire_sql SET search_path = 'catalog_path'", &result);

    // The SQL-set password; the credentials for a role without one.
    try check(equal(try catalogLogin(store, &credentials, true, "wire_sql", "sql-pass"), "ok"));
    try check(equal(catalog_setting[0..catalog_setting_len], "catalog_path"));
    var bytes = try catalogLogin(store, &credentials, true, "wire_sql", "pencil");
    try tags(bytes, "E");
    try state(bytes, "28P01");
    try check(equal(try catalogLogin(store, &credentials, true, "wire_file", "pencil"), "ok"));
    // Without configureCatalogPasswords the catalog is not consulted.
    bytes = try catalogLogin(store, &credentials, false, "wire_sql", "sql-pass");
    try state(bytes, "28P01");
    // A SQL-set password replaces the configured one.
    try admin.execute("ALTER ROLE wire_file PASSWORD 'file-now-sql'", &result);
    try check(equal(try catalogLogin(store, &credentials, true, "wire_file", "file-now-sql"), "ok"));
    try state(try catalogLogin(store, &credentials, true, "wire_file", "pencil"), "28P01");
    // VALID UNTIL: the future is accepted; the past, or no clock, fails like a wrong password.
    try admin.execute("ALTER ROLE wire_sql VALID UNTIL '2100-01-01 00:00:00+00'", &result);
    try check(equal(try catalogLogin(store, &credentials, true, "wire_sql", "sql-pass"), "ok"));
    try admin.execute("ALTER ROLE wire_sql VALID UNTIL '2001-01-01 00:00:00+00'", &result);
    bytes = try catalogLogin(store, &credentials, true, "wire_sql", "sql-pass");
    try tags(bytes, "E");
    try state(bytes, "28P01");
    try admin.execute("ALTER ROLE wire_sql VALID UNTIL '2100-01-01 00:00:00+00'", &result);
    store.wall_clock = null;
    try state(try catalogLogin(store, &credentials, true, "wire_sql", "sql-pass"), "28P01");
    store.wall_clock = &catalogClock;
    try admin.execute("ALTER ROLE wire_sql VALID UNTIL 'infinity'", &result);
    try check(equal(try catalogLogin(store, &credentials, true, "wire_sql", "sql-pass"), "ok"));
    // CONNECTION LIMIT counts the role's other sessions (role_sessions);
    // without a counter a positive limit cannot be enforced and refuses.
    try admin.execute("ALTER ROLE wire_sql CONNECTION LIMIT 2", &result);
    bytes = try catalogLogin(store, &credentials, true, "wire_sql", "sql-pass");
    try tags(bytes, "RRE");
    try check(std.mem.indexOf(u8, bytes, "too many connections for role \"wire_sql\"") != null);
    store.role_sessions = &catalogSessions;
    catalog_sessions = 1;
    try check(equal(try catalogLogin(store, &credentials, true, "wire_sql", "sql-pass"), "ok"));
    catalog_sessions = 2;
    bytes = try catalogLogin(store, &credentials, true, "wire_sql", "sql-pass");
    try tags(bytes, "RRE");
    try check(std.mem.indexOf(u8, bytes, "C53300") != null);
    // Superusers are exempt.
    try admin.execute("ALTER ROLE wire_sql SUPERUSER", &result);
    try check(equal(try catalogLogin(store, &credentials, true, "wire_sql", "sql-pass"), "ok"));
    try admin.execute("ALTER ROLE wire_sql NOSUPERUSER CONNECTION LIMIT -1", &result);
    // NOLOGIN after the right password: AuthenticationOk, then FATAL 28000.
    try admin.execute("ALTER ROLE wire_sql NOLOGIN", &result);
    bytes = try catalogLogin(store, &credentials, true, "wire_sql", "sql-pass");
    try tags(bytes, "RRE");
    try check(std.mem.indexOf(u8, bytes, "role \"wire_sql\" is not permitted to log in") != null);
    try admin.execute("ALTER ROLE wire_sql LOGIN", &result);
    // An md5 rolpassword cannot answer SCRAM (the scram-sha-256 method).
    try admin.execute("SET password_encryption = 'md5'", &result);
    try admin.execute("ALTER ROLE wire_sql PASSWORD 'sql-pass'", &result);
    try admin.execute("RESET password_encryption", &result);
    try state(try catalogLogin(store, &credentials, true, "wire_sql", "sql-pass"), "28P01");
    // Dropped: the stand-in verifier, then failure.
    try admin.execute("DROP ROLE wire_sql", &result);
    try state(try catalogLogin(store, &credentials, true, "wire_sql", "sql-pass"), "28P01");
    store.role_sessions = null;
    store.wall_clock = null;
}

// READ COMMITTED wire behavior over the real store: BackendKeyData,
// CancelRequest keys, startup options, control-command tags, SHOW rows, a
// parked Execute reported as blocked, and ROLLBACK TO closing newer portals.
fn storeContracts() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    a.* = .{ .store = store, .id = 1 };
    const b = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    b.* = .{ .store = store, .id = 2 };
    const sa = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
    sa.* = .{};
    const sb = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
    sb.* = .{};
    sa.configureBackendKey(7, 0xdeadbeef);
    const ready = try storeStartup(sa, a, "-c statement_timeout=1500");
    const startup_parameters = parameterStatus(ready, "TimeZone", "UTC") and parameterStatus(ready, "DateStyle", "ISO, MDY") and parameterStatus(ready, "IntervalStyle", "postgres") and parameterStatus(ready, "server_version", "18.7");
    var frames: Frames = .{ .bytes = ready };
    var saw_key = false;
    while (try frames.next()) |f| if (f.tag == 'K') {
        try check(u32be(f.body[0..4]) == 7 and u32be(f.body[4..8]) == 0xdeadbeef);
        saw_key = true;
    };
    try check(saw_key and a.settings.statement_timeout_ms == 1500);
    _ = try storeStartup(sb, b, "");
    // CancelRequest goes to the caller with its key; the codec looks nothing up.
    const fresh = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
    fresh.* = .{};
    var cancel_bytes: [16]u8 = undefined;
    put32(cancel_bytes[0..4], 16);
    put32(cancel_bytes[4..8], 80877102);
    put32(cancel_bytes[8..12], 7);
    put32(cancel_bytes[12..16], 0xdeadbeef);
    for (0..16) |len| try check(pg.parseCancel(cancel_bytes[0..len]) == null);
    try check(pg.isCancelHeader(cancel_bytes[0..8]));
    try check(pg.parseCancel(&cancel_bytes).?.secret == 0xdeadbeef);
    cancel_bytes[7] ^= 1;
    try check(!pg.isCancelHeader(&cancel_bytes) and pg.parseCancel(&cancel_bytes) == null);
    cancel_bytes[7] ^= 1;
    const cancel = try fresh.handle(a, &cancel_bytes, &store_output);
    try check(cancel.close and cancel.written == 0 and cancel.cancel.?.pid == 7 and cancel.cancel.?.secret == 0xdeadbeef);

    _ = try storeQuery(sa, a, "CREATE TABLE w (id INTEGER PRIMARY KEY, v INTEGER)");
    _ = try storeQuery(sa, a, "INSERT INTO w VALUES (1, 0)");
    try commandTag(try storeQuery(sa, a, "SHOW statement_timeout"), "SHOW");
    try check(equal(sa.result.row(0)[0].text.slice(), "1500ms"));
    try commandTag(try storeQuery(sa, a, "SET lock_timeout TO '2s'"), "SET");
    try commandTag(try storeQuery(sa, a, "RESET lock_timeout"), "RESET");
    // ParameterStatus: every reported setting at startup, then each changed
    // one before ReadyForQuery (SET, RESET, failed-block revert); unchanged
    // settings are not re-sent.
    try check(startup_parameters);
    const zoned = try storeQuery(sa, a, "SET TIME ZONE 'UTC+3'");
    try check(parameterStatus(zoned, "TimeZone", "UTC+3") and !parameterStatus(zoned, "DateStyle", null));
    try check(!parameterStatus(try storeQuery(sa, a, "SELECT 1"), "TimeZone", null));
    try check(parameterStatus(try storeQuery(sa, a, "SET TIME ZONE 5"), "TimeZone", "<+05>-05"));
    _ = try storeQuery(sa, a, "BEGIN");
    try check(parameterStatus(try storeQuery(sa, a, "SET TIME ZONE -3.5"), "TimeZone", "<-03:30>+03:30"));
    try check(parameterStatus(try storeQuery(sa, a, "SELECT missing FROM w"), "TimeZone", "<+05>-05"));
    _ = try storeQuery(sa, a, "ROLLBACK");
    try check(parameterStatus(try storeQuery(sa, a, "RESET TimeZone"), "TimeZone", "UTC"));
    try check(parameterStatus(try storeQuery(sa, a, "SET DateStyle = 'ISO, DMY'"), "DateStyle", "ISO, DMY"));
    try state(try storeQuery(sa, a, "SET TIME ZONE 'Mars/Base'"), "22023");
    try check(parameterStatus(try storeQuery(sa, a, "SET DateStyle = 'SQL'"), "DateStyle", "SQL, DMY"));
    try check(parameterStatus(try storeQuery(sa, a, "SET DateStyle = 'Postgres, MDY'"), "DateStyle", "Postgres, MDY"));
    try check(parameterStatus(try storeQuery(sa, a, "SET DateStyle = German"), "DateStyle", "German, DMY"));
    try state(try storeQuery(sa, a, "SET DateStyle = 'SQL, Postgres'"), "22023");
    try state(try storeQuery(sa, a, "SET DateStyle = 'Swatch'"), "22023");
    try check(parameterStatus(try storeQuery(sa, a, "SET DateStyle = 'ISO, DMY'"), "DateStyle", "ISO, DMY"));
    _ = try storeQuery(sa, a, "RESET ALL");
    try check(a.settings.statement_timeout_ms == 1500);
    try state(try storeQuery(sa, a, "SAVEPOINT outside"), "25P01");
    try commandTag(try storeQuery(sa, a, "BEGIN"), "BEGIN");
    try commandTag(try storeQuery(sa, a, "SAVEPOINT s"), "SAVEPOINT");
    try commandTag(try storeQuery(sa, a, "UPDATE w SET v = 1 WHERE id = 1"), "UPDATE 1");

    // b's extended-protocol Execute parks: nothing consumed or written.
    const parse_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    parse_packet.* = Packet.init('P');
    parse_packet.string("");
    parse_packet.string("UPDATE w SET v = 2 WHERE id = 1");
    parse_packet.number16(0);
    _ = try storeSend(sb, b, parse_packet);
    const bind_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    bind_packet.* = Packet.init('B');
    bind_packet.string("");
    bind_packet.string("");
    bind_packet.number16(0);
    bind_packet.number16(0);
    bind_packet.number16(0);
    _ = try storeSend(sb, b, bind_packet);
    const execute_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    execute_packet.* = Packet.init('E');
    execute_packet.string("");
    execute_packet.number32(0);
    const parked = try storeSend(sb, b, execute_packet);
    try check(parked.blocked and parked.consumed == 0 and parked.written == 0 and b.blocked());

    // A named portal bound after the savepoint is closed by ROLLBACK TO.
    const portal_parse = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    portal_parse.* = Packet.init('P');
    portal_parse.string("q");
    portal_parse.string("SELECT v FROM w");
    portal_parse.number16(0);
    _ = try storeSend(sa, a, portal_parse);
    const portal_bind = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    portal_bind.* = Packet.init('B');
    portal_bind.string("late");
    portal_bind.string("q");
    portal_bind.number16(0);
    portal_bind.number16(0);
    portal_bind.number16(0);
    _ = try storeSend(sa, a, portal_bind);
    var late_live = false;
    for (sa.portalSlots()) |*p| late_live = late_live or (p.live and equal(p.name.slice(), "late"));
    try check(late_live);
    try commandTag(try storeQuery(sa, a, "ROLLBACK TO SAVEPOINT s"), "ROLLBACK");
    for (sa.portalSlots()) |*p| try check(!(p.live and equal(p.name.bytes[0..p.name.len], "late")));
    // The row lock is gone: b's re-delivered Execute completes.
    try check(b.wakeReady());
    const resumed = try storeSend(sb, b, execute_packet);
    try check(!resumed.blocked and resumed.consumed == execute_packet.len);
    try commandTag(store_output[0..resumed.written], "UPDATE 1");
    try commandTag(try storeQuery(sa, a, "RELEASE SAVEPOINT s"), "RELEASE");
    try commandTag(try storeQuery(sa, a, "COMMIT"), "COMMIT");
    _ = try storeQuery(sa, a, "SELECT v FROM w");
    try check(sa.result.row(0)[0].integer == 0);
    try check(store.database.usage().pending_versions != 0);
    const sync_packet = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    sync_packet.* = Packet.init('S');
    try tags(store_output[0..(try storeSend(sb, b, sync_packet)).written], "Z");
    try check(b.transactionStatus() == 'I');
    _ = try storeQuery(sa, a, "SELECT v FROM w");
    try check(sa.result.row(0)[0].integer == 2);
    // Transaction modes are engine state now (tx-session lane).
    try commandTag(try storeQuery(sa, a, "BEGIN ISOLATION LEVEL SERIALIZABLE"), "BEGIN");
    _ = try storeQuery(sa, a, "SHOW transaction_isolation");
    try check(equal(sa.result.row(0)[0].text.slice(), "serializable"));
    try commandTag(try storeQuery(sa, a, "ROLLBACK"), "ROLLBACK");
    _ = try storeQuery(sa, a, "SHOW transaction_isolation");
    try check(equal(sa.result.row(0)[0].text.slice(), "read committed") and equal(sa.result.column_names[0].slice(), "transaction_isolation"));
    const usage = store.database.usage();
    try check(usage.row_locks == 0 and usage.pending_versions == 0);
}

var oversized_session: Session = .{};
var oversized_db: DB = .{};
fn vacuumContracts() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const connection = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    connection.* = .{ .store = store, .id = 1 };
    const session = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
    session.* = .{};
    _ = try storeStartup(session, connection, "");
    try commandTag(try storeQuery(session, connection, "CREATE SCHEMA upkeep"), "CREATE SCHEMA");
    try commandTag(try storeQuery(session, connection, "CREATE TABLE upkeep.fact(id INTEGER PRIMARY KEY,v INTEGER)"), "CREATE TABLE");
    try commandTag(try storeQuery(session, connection, "INSERT INTO upkeep.fact VALUES(1,10)"), "INSERT 0 1");

    const reader = try store.database.begin();
    try store.database.beginModes(reader, .{ .isolation = .repeatable_read });
    var held: DB.Result = .{};
    try store.database.statement(reader, "SELECT v FROM upkeep.fact WHERE id=1", &held, .{});
    try check(held.row_count == 1 and held.row(0)[0].integer == 10);
    try commandTag(try storeQuery(session, connection, "UPDATE upkeep.fact SET v=20 WHERE id=1"), "UPDATE 1");
    const before = store.database.tables[0].version_used;
    try check(before == 2);
    try commandTag(try storeQuery(session, connection, "VACUUM upkeep.fact"), "VACUUM");
    try check(store.database.tables[0].version_used == before);
    try store.database.statement(reader, "SELECT v FROM upkeep.fact WHERE id=1", &held, .{});
    try check(held.row_count == 1 and held.row(0)[0].integer == 10);
    store.database.abort(reader);

    var record: [1024]u8 = undefined;
    var used: usize = 0;
    try store.database.executeChanges("VACUUM upkeep.fact", &held, &record, &used, null, null);
    try check(used == 0 and held.command == .vacuum and store.database.tables[0].version_used == 1);
    _ = try storeQuery(session, connection, "SELECT v FROM upkeep.fact WHERE id=1");
    try check(session.result.row_count == 1 and session.result.row(0)[0].integer == 20);
    try commandTag(try storeQuery(session, connection, "BEGIN READ ONLY"), "BEGIN");
    try state(try storeQuery(session, connection, "VACUUM upkeep.fact"), "25001");
    try commandTag(try storeQuery(session, connection, "ROLLBACK"), "ROLLBACK");
    try state(try storeQuery(session, connection, "VACUUM upkeep.missing"), "42P01");
    // VACUUM's option list (B12 wave 7, ddl-compat).
    try commandTag(try storeQuery(session, connection, "VACUUM (FULL) upkeep.fact"), "VACUUM");

    try commandTag(try storeQuery(session, connection, "INSERT INTO upkeep.fact VALUES(2,100),(3,NULL)"), "INSERT 0 2");
    try commandTag(try storeQuery(session, connection, "DELETE FROM upkeep.fact WHERE id=3"), "DELETE 1");
    try check(store.database.tables[0].summary.primary_bounds.high == 3);
    {
        var budget: sql.ExecutionControl = .{ .max_work = 1 };
        store.database.session.control = &budget;
        defer store.database.session.control = null;
        if (store.database.execute("ANALYZE upkeep.fact", &held)) |_| return error.UnboundedAnalysis else |err| try check(err == error.QueryWorkLimit);
        try check(store.database.tables[0].summary.primary_bounds.high == 3);
    }
    try commandTag(try storeQuery(session, connection, "ANALYZE upkeep.fact"), "ANALYZE");
    const summary = &store.database.tables[0].summary;
    try check(summary.rows == 2 and summary.columns[1].nonnull == 2 and summary.columns[1].total == 120);
    try check(summary.primary_bounds.low == 1 and summary.primary_bounds.high == 2);
    try commandTag(try storeQuery(session, connection, "BEGIN READ ONLY"), "BEGIN");
    try commandTag(try storeQuery(session, connection, "ANALYSE upkeep.fact"), "ANALYZE");
    try commandTag(try storeQuery(session, connection, "ROLLBACK"), "ROLLBACK");
    try store.database.executeChanges("ANALYZE upkeep.fact", &held, &record, &used, null, null);
    try check(used == 0 and held.command == .analyze);
}

fn oversizedFrames() !void {
    try startup(&oversized_session, &oversized_db);
    var header:[5]u8=.{ 'Q',0,0,0,0 };
    put32(header[1..],80004);
    const beginning=try oversized_session.handle(&oversized_db,&header,&output);
    try check(beginning.consumed==5 and beginning.written==0 and !beginning.close);
    var remaining:usize=80000;
    var chunk:[8192]u8=@splat('x');
    while(remaining!=0) {
        const amount=@min(remaining,chunk.len);
        const reply=try oversized_session.handle(&oversized_db,chunk[0..amount],&output);
        try check(reply.consumed==amount and !reply.close);
        remaining-=amount;
        if(remaining==0) try state(output[0..reply.written],"54000") else try check(reply.written==0);
    }
    _=try query(&oversized_session,&oversized_db,"SELECT 1");
    try check(oversized_session.result.row_count==1 and oversized_session.result.row(0)[0].integer==1);
    var rejected:[256]u8=undefined;
    const used=try pg.connectionLimitError(&rejected);
    try state(rejected[0..used],"53300");
    try check(std.mem.indexOf(u8,rejected[0..used],"FATAL")!=null);
    const memory_used=try pg.memoryLimitError(&rejected);
    try state(rejected[0..memory_used],"53200");
    try check(std.mem.indexOf(u8,rejected[0..memory_used],"FATAL")!=null);
}

fn detachedCandidates() !void {
    const local = &struct { var static_fixture: Store = undefined; }.static_fixture;
    local.* = .{};
    const connection = &struct { var static_fixture: Store.Connection = undefined; }.static_fixture;
    connection.* = .{ .store = local, .id = 1 };
    defer connection.disconnect();
    const session = &struct { var static_fixture: StoreSession = undefined; }.static_fixture;
    session.* = .{};
    const message = &struct { var static_fixture: Packet = undefined; }.static_fixture; message.* = Packet.init('Q');message.string("SELECT 1");
    try check(session.detachedCandidate(message.slice())==null);
    _=try storeStartup(session,connection,"");
    const candidate=session.detachedCandidate(message.slice()) orelse return error.MissingReadCandidate;
    try check(candidate==.execute and equal(candidate.execute,"SELECT 1"));
    const full=message.slice();
    for(0..full.len) |length| try check(session.detachedCandidate(full[0..length])==null);
    const parse_message = &struct { var static_fixture: Packet = undefined; }.static_fixture; parse_message.* = Packet.init('P');parse_message.string("lookup");parse_message.string("SELECT $1::int");parse_message.number16(1);parse_message.number32(23);
    try check(session.detachedCandidate(parse_message.slice()).?==.metadata);
    // Parse then Sync alone is analysed at once (PQprepare): the caller gets
    // the statement, to send one its read context cannot bind elsewhere.
    for([_][]const u8{"INSERT INTO nowhere VALUES (1)","SELECT 1"}) |source| {
        const alone = &struct { var static_fixture: Packet = undefined; }.static_fixture; alone.* = Packet.init('P');alone.string("alone");alone.string(source);alone.number16(0);
        try check(session.detachedCandidate(alone.slice()).?==.metadata);
        var pair:[128]u8=undefined;const parsed=alone.slice();
        @memcpy(pair[0..parsed.len],parsed);@memcpy(pair[parsed.len..][0..5],"S\x00\x00\x00\x04");
        const candidate_alone=session.detachedCandidate(pair[0..parsed.len+5]).?;
        try check(candidate_alone==.describe and equal(candidate_alone.describe,source));
    }
    _=try storeSend(session,connection,parse_message);
    const bind_message = &struct { var static_fixture: Packet = undefined; }.static_fixture; bind_message.* = Packet.init('B');bind_message.string("bound");bind_message.string("lookup");bind_message.number16(0);bind_message.number16(1);bind_message.number32(1);bind_message.append("7");bind_message.number16(0);
    try check(session.detachedCandidate(bind_message.slice()).?==.metadata);
    _=try storeSend(session,connection,bind_message);
    const description = &struct { var static_fixture: Packet = undefined; }.static_fixture; description.* = Packet.init('D');description.byte('P');description.string("bound");
    const described=session.detachedCandidate(description.slice()).?;
    try check(described==.describe and equal(described.describe,"SELECT 7::int"));
    description.* = Packet.init('D');description.byte('S');description.string("lookup");
    try check(session.detachedCandidate(description.slice())==null);
    const execution = &struct { var static_fixture: Packet = undefined; }.static_fixture; execution.* = Packet.init('E');execution.string("bound");execution.number32(0);
    const frame = execution.slice();
    try check(session.detachedCandidate(frame) == null);
    const synchronization = &struct { var static_fixture: Packet = undefined; }.static_fixture; synchronization.* = Packet.init('S');
    const sync_frame = synchronization.slice();
    var pair: [64]u8 = undefined;
    @memcpy(pair[0..frame.len], frame);
    @memcpy(pair[frame.len..][0..sync_frame.len], sync_frame);
    const frames = pair[0..frame.len + sync_frame.len];
    for (frame.len..frames.len) |n| try check(session.detachedCandidate(frames[0..n]) == null);
    const executed=session.detachedCandidate(frames) orelse return error.MissingSynchronizedReadCandidate;
    try check(executed==.execute and equal(executed.execute,"SELECT 7::int"));
    pair[frame.len-1]=1;
    try check(session.detachedCandidate(frames)==null);
    try check(session.detachedCandidate(synchronization.slice()).?==.metadata);
    session.failed=true;try check(session.detachedCandidate(synchronization.slice())==null);session.failed=false;
    session.active_portal=0;try check(session.detachedCandidate(message.slice())==null);session.active_portal=null;
    session.oversize_remaining=5;try check(session.detachedCandidate(message.slice())==null);session.oversize_remaining=0;
    const transaction = &struct { var static_fixture: Packet = undefined; }.static_fixture; transaction.* = Packet.init('Q');transaction.string("BEGIN");
    // SQL text alone is never classified as a safe read: the caller must bind
    // this candidate and reject its non-query plan before taking the fast route.
    try check(session.detachedCandidate(transaction.slice()).?==.execute);
    const bad = &struct { var static_fixture: Packet = undefined; }.static_fixture; bad.* = Packet.init('D');bad.byte('P');bad.append("unterminated");
    try check(session.detachedCandidate(bad.slice())==null);
}

fn detachedTransactionDescriptions() !void {
    const store = &struct { var fixture: Store = undefined; }.fixture;
        store.* = .{};
    const db = &struct { var fixture: Store.Connection = undefined; }.fixture;
        db.* = .{ .store = store, .id = 1 };
    const session = &struct { var fixture: StoreSession = undefined; }.fixture;
        session.* = .{};
    const context = &struct { var fixture: Raw.ReadContext = undefined; }.fixture;
        context.* = .{};
    const result = &struct { var fixture: Raw.Result = undefined; }.fixture;
        result.* = .{};
    _ = try storeStartup(session, db, "");
    _ = try storeQuery(session, db, "CREATE TABLE described (id INT PRIMARY KEY)");
    _ = try storeQuery(session, db, "INSERT INTO described VALUES (1)");
    _ = try storeQuery(session, db, "BEGIN");
    try check(db.detachedReadEligible());
    context.session = db.detachedReadSession(&db.execution, null);
    db.read_context = context;
    try db.describe("SELECT id FROM described", result);
    try check(result.column_count == 1 and result.row_count == 0);
    db.read_context = null;
    _ = try storeQuery(session, db, "UPDATE described SET id=2");
    try check(!db.detachedReadEligible());
    db.read_context = context;
    if (db.describe("SELECT id FROM described", result)) |_| return error.DetachedOwnWritesDescribed else |err| try check(err == error.InvalidParameterValue);
    db.read_context = null;
    _ = try storeQuery(session, db, "ROLLBACK");
    _ = try storeQuery(session, db, "BEGIN ISOLATION LEVEL REPEATABLE READ");
    try check(!db.detachedReadEligible());
    db.read_context = context;
    if (db.describe("SELECT id FROM described", result)) |_| return error.DetachedOldSnapshotDescribed else |err| try check(err == error.InvalidParameterValue);
    db.read_context = null;
    _ = try storeQuery(session, db, "ROLLBACK");
    db.disconnect();
}

/// A search_path whose first schema is not public (pg_catalog, public)
/// keeps the detached read path: names resolve through the path and
/// current_schema answers the path's first schema without the serialized
/// catalog hook. A path without public resolves no public table.
fn detachedRun(db: *Store.Connection, context: *Raw.ReadContext, source: []const u8, result: *Raw.Result) !void {
    try context.prepare(&db.store.database, source, .{ .csn = db.store.database.csn });
    try db.execute(source, result);
}

fn detachedSearchPath() !void {
    const store = &struct { var fixture: Store = undefined; }.fixture;
        store.* = .{};
    const db = &struct { var fixture: Store.Connection = undefined; }.fixture;
        db.* = .{ .store = store, .id = 1 };
    const session = &struct { var fixture: StoreSession = undefined; }.fixture;
        session.* = .{};
    const context = &struct { var fixture: Raw.ReadContext = undefined; }.fixture;
        context.* = .{};
    const result = &struct { var fixture: Raw.Result = undefined; }.fixture;
        result.* = .{};
    _ = try storeStartup(session, db, "");
    _ = try storeQuery(session, db, "CREATE TABLE path_items (v INT)");
    _ = try storeQuery(session, db, "INSERT INTO path_items VALUES (7)");
    _ = try storeQuery(session, db, "SET search_path = pg_catalog, public");
    try check(db.detachedReadEligible());
    context.session = db.detachedReadSession(&db.execution, null);
    db.read_context = context;
    try detachedRun(db, context, "SELECT v FROM path_items", result);
    try check(db.valueSession() == &context.session);
    try check(result.row_count == 1 and result.row(0)[0].integer == 7);
    try detachedRun(db, context, "SELECT current_schema", result);
    try check(equal(result.row(0)[0].text.slice(), "pg_catalog"));
    db.read_context = null;
    _ = try storeQuery(session, db, "SET search_path = pg_catalog");
    try check(db.detachedReadEligible());
    context.session = db.detachedReadSession(&db.execution, null);
    db.read_context = context;
    if (context.prepare(&store.database, "SELECT v FROM path_items", .{ .csn = store.database.csn })) |_| return error.DetachedPathIgnored else |_| {}
    try detachedRun(db, context, "SELECT current_schema", result);
    try check(equal(result.row(0)[0].text.slice(), "pg_catalog"));
    db.read_context = null;
    _ = try storeQuery(session, db, "RESET search_path");
    context.session = db.detachedReadSession(&db.execution, null);
    db.read_context = context;
    try detachedRun(db, context, "SELECT current_schema", result);
    try check(equal(result.row(0)[0].text.slice(), "public"));
    db.read_context = null;
    db.disconnect();
}

/// bytea_output = escape formats bytea in escape form on both lanes: the
/// serialized lane (whose rows format through the database session after
/// the statement) and a detached read (its own session copy).
fn byteaOutputBothLanes() !void {
    const store = &struct { var fixture: Store = undefined; }.fixture;
        store.* = .{};
    const db = &struct { var fixture: Store.Connection = undefined; }.fixture;
        db.* = .{ .store = store, .id = 1 };
    const session = &struct { var fixture: StoreSession = undefined; }.fixture;
        session.* = .{};
    const context = &struct { var fixture: Raw.ReadContext = undefined; }.fixture;
        context.* = .{};
    _ = try storeStartup(session, db, "");
    _ = try storeQuery(session, db, "SET bytea_output = escape");
    const bytea_query = "SELECT E'\\\\000ab'::bytea";
    try check(std.mem.indexOf(u8, try storeQuery(session, db, bytea_query), "\\000ab") != null);
    try check(db.detachedReadEligible());
    context.session = db.detachedReadSession(&db.execution, null);
    try check(context.session.bytea_escape);
    try context.prepare(&store.database, bytea_query, .{ .csn = store.database.csn });
    db.read_context = context;
    db.running_statement = true;
    const wire = try storeQuery(session, db, bytea_query);
    db.read_context = null;
    db.running_statement = false;
    try check(std.mem.indexOf(u8, wire, "\\000ab") != null);
    _ = try storeQuery(session, db, "SET bytea_output = hex");
    try check(std.mem.indexOf(u8, try storeQuery(session, db, bytea_query), "\\x006162") != null);
    db.disconnect();
}

fn postgresVersionProfiles() !void {
    for ([_]stores.PostgresVersion{ .pg16, .pg18 }) |profile_version| {
        const store = &struct { var fixture: Store = undefined; }.fixture;
        store.* = .{};
        const db = &struct { var fixture: Store.Connection = undefined; }.fixture;
        db.* = .{ .store = store, .id = 1, .postgres_version = profile_version };
        const session = &struct { var fixture: StoreSession = undefined; }.fixture;
        session.* = .{};
        const result = &struct { var fixture: Raw.Result = undefined; }.fixture;
        result.* = .{};
        const context = &struct { var fixture: Raw.ReadContext = undefined; }.fixture;
        context.* = .{};
        _ = try storeStartup(session, db, "");
        var buffer: [Store.Connection.parameter_value_bytes]u8 = undefined;
        try check(equal(db.parameterValue(6, &buffer), profile_version.text()));
        for ([_][]const u8{ "SHOW server_version", "SELECT current_setting('server_version')" }) |source| {
            _ = try storeQuery(session, db, source);
            try check(equal(session.result.row(0)[0].text.slice(), profile_version.text()));
        }
        _ = try storeQuery(session, db, "SHOW server_version_num");
        try check(equal(session.result.row(0)[0].text.slice(), profile_version.numberText()));
        _ = try storeQuery(session, db, "SELECT current_setting('server_version_num')");
        try check(equal(session.result.row(0)[0].text.slice(), profile_version.numberText()));
        _ = try storeQuery(session, db, "SELECT version()");
        const prefix = if (profile_version == .pg16) "PostgreSQL 16.0 on " else "PostgreSQL 18.7 on ";
        try check(std.mem.startsWith(u8, session.result.row(0)[0].text.slice(), prefix));
        context.session = db.detachedReadSession(&db.execution, null);
        try check(context.session.postgres_version_num == profile_version.number());
        db.read_context = context;
        try context.prepare(&store.database, "SELECT version()", .{ .csn = store.database.csn });
        try db.execute("SELECT version()", result);
        try check(std.mem.startsWith(u8, result.row(0)[0].text.slice(), prefix));
        db.read_context = null;
        db.disconnect();
    }
}

fn initializedProtocolPrefixes() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    try startup(session, db);
    @memset(session.heapBytes(),0xa5);
    for(session.portalSlots()) |*portal_value| @memset(&portal_value.formats,0xffff);
    try tags(try parse(session,db,"p","SELECT $1::int AS answer",&.{23}),"1");
    for(0..32) |i| {
        var number:[24]u8=undefined;const value=try std.fmt.bufPrint(&number,"{d}",.{i});
        const format:u16=@intCast(i%2);
        try tags(try bind(session,db,"","p",&.{value},0,format),"2");
        try check(!session.portalSlots()[0].complete and session.portalSlots()[0].row==0 and session.portalSlots()[0].affected==0);
        try tags(try execute(session,db,"",0),"DC");
        try check(session.result.row_count==1 and session.result.row(0)[0].integer==i);
    }
    // Replacing a long unnamed statement with a short one cannot expose tails.
    try tags(try parse(session,db,"","SELECT 10                                 AS answer",&.{}),"1");
    try tags(try bind(session,db,"","",&.{},0,1),"2");
    try tags(try execute(session,db,"",0),"DC");
    try tags(try parse(session,db,"","SELECT 2",&.{}),"1");
    try tags(try bind(session,db,"","",&.{},0,0),"2");
    try tags(try execute(session,db,"",0),"DC");
    try check(session.result.row(0)[0].integer==2);
    const length=session.portalSlots()[0].len;var saved:[128]u8=undefined;
    @memcpy(saved[0..length],session.portalSource(&session.portalSlots()[0]));
    const invalid = &struct { var static_fixture: Packet = undefined; }.static_fixture; invalid.* = Packet.init('B');invalid.string("");invalid.string("p");invalid.number16(1);invalid.number16(2);
    try state(try send(session,db,invalid),"08P01");
    try check(session.portalSlots()[0].len==length and equal(session.portalSource(&session.portalSlots()[0]),saved[0..length]));
    try sync(session,db);
}

fn rejectsFunctionCall(body: []const u8) !void {
    if (pg.FunctionCall.decode(body)) |_| return error.MalformedFunctionCallAccepted else |err|
        try check(err == error.ProtocolViolation);
}

fn functionCallFrames() !void {
    const request = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    request.* = Packet.init('F');
    request.number32(12345);
    request.number16(3);
    request.number16(0);
    request.number16(1);
    request.number16(0);
    request.number16(3);
    request.number32(0xffff_ffff);
    request.number32(0);
    request.number32(2);
    request.append("ok");
    request.number16(1);
    const body = request.slice()[5..];
    const call = try pg.FunctionCall.decode(body);
    try check(call.oid == 12345 and call.count == 3 and call.result_format == .binary);
    var args = call.arguments();
    const first = args.next().?;
    try check(first.format == .text and first.value == null);
    const second = args.next().?;
    try check(second.format == .binary and second.value.?.len == 0);
    const third = args.next().?;
    try check(third.format == .text and equal(third.value.?, "ok") and args.next() == null);
    for (0..body.len) |len| try rejectsFunctionCall(body[0..len]);

    request.bytes[12] = 2;
    try rejectsFunctionCall(body);
    request.bytes[12] = 0;
    request.bytes[18] = 2;
    try rejectsFunctionCall(body);
    request.bytes[18] = 3;
    request.bytes[22] = 0xfe;
    try rejectsFunctionCall(body);
    request.bytes[22] = 0xff;
    request.bytes[request.len - 1] = 2;
    try rejectsFunctionCall(body);
    request.bytes[request.len - 1] = 1;
    request.byte(0);
    try rejectsFunctionCall(request.slice()[5..]);

    const transfer = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    transfer.* = Packet.init('F');
    transfer.number32(12345);
    transfer.number16(1);
    transfer.number16(1);
    transfer.number16(2);
    transfer.number32(4);
    transfer.number32(7);
    var data: [16384]u8 = @splat(42);
    data[data.len - 1] = 127;
    transfer.number32(data.len);
    transfer.append(&data);
    transfer.number16(1);
    const binary = try pg.FunctionCall.decode(transfer.slice()[5..]);
    var binary_args = binary.arguments();
    const descriptor = binary_args.next().?;
    try check(descriptor.format == .binary and u32be(descriptor.value.?) == 7);
    const payload = binary_args.next().?;
    try check(payload.format == .binary and equal(payload.value.?, &data));

    const defaults = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    defaults.* = Packet.init('F');
    defaults.number32(12345);
    defaults.number16(0);
    defaults.number16(1);
    defaults.number32(3);
    defaults.append("123");
    defaults.number16(0);
    const text = try pg.FunctionCall.decode(defaults.slice()[5..]);
    var text_args = text.arguments();
    const argument = text_args.next().?;
    try check(argument.format == .text and equal(argument.value.?, "123") and text.result_format == .text);

    var response: [24]u8 = @splat(0xa5);
    if (pg.encodeFunctionCallResponse(response[0..10], "ok")) |_| return error.TruncatedFunctionResponseAccepted else |err|
        try check(err == error.BufferTooSmall and response[0] == 0xa5);
    const null_len = try pg.encodeFunctionCallResponse(&response, null);
    try check(null_len == 9 and response[0] == 'V' and u32be(response[1..5]) == 8 and u32be(response[5..9]) == 0xffff_ffff);
    const empty_len = try pg.encodeFunctionCallResponse(&response, "");
    try check(empty_len == 9 and u32be(response[5..9]) == 0);
    const binary_len = try pg.encodeFunctionCallResponse(&response, &.{ 0, 0xff });
    try check(binary_len == 11 and u32be(response[1..5]) == 10 and u32be(response[5..9]) == 2);
    try check(equal(response[9..11], &.{ 0, 0xff }) and response[11] == 0xa5);
}

fn functionCallRecovery() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const session = &struct { var static_fixture: Session = undefined; }.static_fixture;
    session.* = .{};
    try startup(session, db);
    const call = &struct { var static_fixture: Packet = undefined; }.static_fixture;
    call.* = Packet.init('F');
    call.number32(715);
    call.number16(1);
    call.number16(1);
    call.number16(1);
    call.number32(4);
    call.number32(55000);
    call.number16(1);
    const rejected = try send(session, db, call);
    try state(rejected, "0A000");
    try tags(rejected, "EZ");
    try check(rejected[rejected.len - 1] == 'I');
    try tags(try query(session, db, "BEGIN"), "CZ");
    call.len -= 1;
    const bad_call = try send(session, db, call);
    try state(bad_call, "08P01");
    try tags(bad_call, "EZ");
    try check(bad_call[bad_call.len - 1] == 'E');
    try tags(try query(session, db, "ROLLBACK"), "CZ");
    try tags(try query(session, db, "SELECT 1"), "TDCZ");
}

/// exec_parse_message analyses the statement: PQprepare's Parse, with its
/// Sync behind it, fails for one that does not parse or bind. In a pipeline
/// the Describe or Bind that follows reports the error.
fn preparedAnalysis() !void {
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{};
    const s = &struct { var static_fixture: Session = undefined; }.static_fixture;
    s.* = .{};
    try startup(s, db);
    const cases = [_]struct { source: []const u8, code: []const u8 }{
        .{ .source = "SELECT 1 + ", .code = "42601" },
        .{ .source = "SELECT 4 AS ", .code = "42601" },
        .{ .source = "SELECT * FROM absent", .code = "42P01" },
        .{ .source = "SELECT 1", .code = "" },
        .{ .source = "BEGIN", .code = "" },
    };
    for (cases) |case| {
        const p = &struct { var static_fixture: Packet = undefined; }.static_fixture;
        p.* = Packet.init('P');
        p.string("");
        p.string(case.source);
        p.number16(0);
        const length = p.slice().len;
        p.append(&.{ 'S', 0, 0, 0, 4 });
        const reply = try s.handle(db, p.bytes[0..p.len], &output);
        try check(reply.consumed == length and !reply.close);
        packets += 1;
        if (case.code.len == 0) try tags(output[0..reply.written], "1") else try state(output[0..reply.written], case.code);
        try sync(s, db);
    }
    try tags(try parse(s, db, "", "SELECT 1 + ", &.{}), "1");
    try state(try describe(s, db, 'S', ""), "42601");
    try sync(s, db);
}

pub fn main(init: std.process.Init) !void {
    try functionCallFrames();
    try functionCallRecovery();
    try startupFraming();
    try initializedProtocolPrefixes();
    try detachedCandidates();
    try detachedTransactionDescriptions();
    try detachedSearchPath();
    try byteaOutputBothLanes();
    try postgresVersionProfiles();
    try detachedPrimaryKeys();
    try oversizedFrames();
    try roleAuthenticationContracts();
    try nativeCommandCompletions(false);
    try nativeCommandCompletions(true);
    try multiRoleAuthenticationContracts();
    try catalogPasswordContracts();
    try storeContracts();
    try vacuumContracts();
    try returningOnce();
    try characterDescriptions();
    try internalCharWire();
    try normal();
    try extended();
    try parameterLexicalRegions();
    try parameterConstantSelect();
    try inference();
    try negativeParameters();
    try splicedParameterValues();
    try negativeCounts();
    try errorStates();
    try statementLifecycle();
    try preparedAnalysis();
    try malformed();
    try authenticationContracts();
    try channelBindingContracts();
    try routedStartupContracts();
    try backendErrorStates();
    try fuzz();
    var report: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(&report, "{{\"suite\":\"postgres\",\"pass\":true,\"assertions\":{d},\"packets\":{d},\"fuzz_inputs\":{d},\"session_bytes\":{d}}}\n", .{ assertions, packets, fuzz_inputs, @sizeOf(Session) });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}
