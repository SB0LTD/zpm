//! Executable COPY contracts (design §5.17): text/csv/binary row formats,
//! streamed CopyData larger than any input buffer, rows split across
//! messages (carry), CopyFail, malformed data, write-set limits, COPY TO
//! output, and a COPY row parked on a key wait then resumed (insert or
//! 23505) - every failure leaves zero uncommitted versions and locks.
//! Sessions, databases, stores, read contexts and packets (up to 2 MiB
//! each) live in per-declaration static storage
//! (`&struct { var static_fixture: T = undefined; }.static_fixture`), so
//! the contract runs on a 4 MiB stack like RAMSQL's threads (CI gate).
const std = @import("std");
const pg = @import("postgres");
const sql = @import("sql");
const stores = @import("db_store");
const fmt = pg.copy_format;

// psql's catalog queries hold pg_class (system, TOAST and index relations).
const Raw = sql.Database(.{ .tables = 4, .columns = 4, .rows_per_table = 600, .work_rows = 4096, .text_bytes = 64, .tx_writes = 512, .transactions = 4 });
const Store = stores.Store(Raw);
const Session = pg.Session(Store.Connection);

var assertions: usize = 0;
var output: [Session.responseCapacity()]u8 = undefined;
var message: [200 * 1024]u8 = undefined;

fn check(value: bool) !void {
    assertions += 1;
    if (!value) return error.CopyContractFailed;
}

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn put32(b: []u8, n: u32) void {
    b[0] = @truncate(n >> 24);
    b[1] = @truncate(n >> 16);
    b[2] = @truncate(n >> 8);
    b[3] = @truncate(n);
}

fn read32(b: []const u8) u32 {
    return (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | b[3];
}

/// One frontend message `tag` + length + body in `out`.
fn frame(out: []u8, tag: u8, body: []const u8) []const u8 {
    out[0] = tag;
    put32(out[1..5], @intCast(body.len + 4));
    if (@intFromPtr(body.ptr) != @intFromPtr(out[5..].ptr)) @memcpy(out[5..][0..body.len], body);
    return out[0 .. body.len + 5];
}

const Frames = struct {
    const Frame = struct { tag: u8, body: []const u8 };
    bytes: []const u8,
    at: usize = 0,
    fn next(self: *Frames) !?Frame {
        if (self.at == self.bytes.len) return null;
        try check(self.bytes.len - self.at >= 5);
        const n = read32(self.bytes[self.at + 1 ..][0..4]);
        try check(n >= 4 and n <= self.bytes.len - self.at - 1);
        const out: Frame = .{ .tag = self.bytes[self.at], .body = self.bytes[self.at + 5 .. self.at + 1 + n] };
        self.at += 1 + n;
        return out;
    }
};

fn sqlstate(bytes: []const u8) ?[]const u8 {
    var frames: Frames = .{ .bytes = bytes };
    while (frames.next() catch return null) |f| if (f.tag == 'E') {
        var i: usize = 0;
        while (i < f.body.len and f.body[i] != 0) {
            const kind = f.body[i];
            i += 1;
            const begin = i;
            while (i < f.body.len and f.body[i] != 0) : (i += 1) {}
            if (kind == 'C') return f.body[begin..i];
            i += 1;
        }
    };
    return null;
}

fn tagOf(bytes: []const u8) ?[]const u8 {
    var frames: Frames = .{ .bytes = bytes };
    while (frames.next() catch return null) |f| if (f.tag == 'C') return f.body[0 .. f.body.len - 1];
    return null;
}

fn readyStatus(bytes: []const u8) ?u8 {
    var frames: Frames = .{ .bytes = bytes };
    var out: ?u8 = null;
    while (frames.next() catch return null) |f| if (f.tag == 'Z') {
        out = f.body[0];
    };
    return out;
}

/// Concatenated CopyData bodies of a COPY TO response.
fn copyOut(bytes: []const u8, out: []u8) ![]const u8 {
    var frames: Frames = .{ .bytes = bytes };
    var used: usize = 0;
    var saw_h = false;
    while (try frames.next()) |f| switch (f.tag) {
        'H' => saw_h = true,
        'd' => {
            @memcpy(out[used..][0..f.body.len], f.body);
            used += f.body.len;
        },
        else => {},
    };
    try check(saw_h);
    return out[0..used];
}

const Client = struct {
    session: Session = .{},
    connection: Store.Connection,

    fn handle(self: *Client, bytes: []const u8) !pg.Reply {
        return self.session.handle(&self.connection, bytes, &output);
    }

    fn query(self: *Client, source: []const u8) ![]const u8 {
        var buffer: [4096]u8 = undefined;
        @memcpy(buffer[5..][0..source.len], source);
        buffer[5 + source.len] = 0;
        const bytes = frame(&buffer, 'Q', buffer[5..][0 .. source.len + 1]);
        const reply = try self.handle(bytes);
        try check(!reply.blocked and reply.consumed == bytes.len);
        return output[0..reply.written];
    }

    /// A Query of several statements: the last statement's responses (each
    /// statement answers in its own reply; the frame stays until the last).
    fn script(self: *Client, source: []const u8) ![]const u8 {
        var buffer: [4096]u8 = undefined;
        @memcpy(buffer[5..][0..source.len], source);
        buffer[5 + source.len] = 0;
        const bytes = frame(&buffer, 'Q', buffer[5..][0 .. source.len + 1]);
        for (0..64) |_| {
            const reply = try self.handle(bytes);
            try check(!reply.blocked);
            if (reply.consumed == bytes.len) return output[0..reply.written];
            try check(reply.consumed == 0 and reply.written != 0);
        }
        return error.CopyContractFailed;
    }

    fn startup(self: *Client) !void {
        var p: [64]u8 = undefined;
        var at: usize = 4;
        put32(p[at..][0..4], 196608);
        at += 4;
        for ([_][]const u8{ "user", "ramsql" }) |item| {
            @memcpy(p[at..][0..item.len], item);
            at += item.len;
            p[at] = 0;
            at += 1;
        }
        p[at] = 0;
        at += 1;
        put32(p[0..4], @intCast(at));
        const reply = try self.handle(p[0..at]);
        try check(reply.consumed == at and self.session.startup);
    }

    fn count(self: *Client, table: []const u8) !i64 {
        var buffer: [128]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "SELECT count(*) FROM {s}", .{table});
        _ = try self.query(text);
        return self.session.result.row(0)[0].integer;
    }

    /// Sends one CopyData message whole and returns the reply.
    fn data(self: *Client, body: []const u8) !pg.Reply {
        return self.handle(frame(&message, 'd', body));
    }

    fn done(self: *Client) ![]const u8 {
        var buffer: [8]u8 = undefined;
        const reply = try self.handle(frame(&buffer, 'c', ""));
        try check(reply.consumed == 5);
        return output[0..reply.written];
    }
};

fn quiet(store: *Store) !void {
    const usage = store.database.usage();
    try check(usage.transactions == 0 and usage.row_locks == 0 and usage.table_locks == 0 and usage.pending_versions == 0);
}

fn forceQuotes(client: *Client, out: []u8) !void {
    const all = try client.query("COPY o TO STDOUT WITH (FORMAT CSV, FORCE_QUOTE *, HEADER)");
    try check(equal(tagOf(all).?, "COPY 3") and readyStatus(all).? == 'I');
    try check(equal(try copyOut(all, out), "id,label\n\"1\",\"a\tb\"\n\"2\",\n\"3\",\"\"\n"));
    const selected = try client.query("COPY o (label,id) TO STDOUT (FORCE_QUOTE (id), FORMAT CSV, NULL 'nil')");
    try check(equal(try copyOut(selected, out), "a\tb,\"1\"\nnil,\"2\"\n,\"3\"\n"));
    const legacy = try client.query("COPY o TO STDOUT CSV FORCE QUOTE label");
    try check(equal(try copyOut(legacy, out), "1,\"a\tb\"\n2,\n3,\"\"\n"));
    const query = try client.query("COPY (SELECT id AS \"Id\",label AS value FROM o ORDER BY id) TO STDOUT (FORMAT CSV, FORCE_QUOTE (\"Id\"))");
    try check(equal(tagOf(query).?, "COPY 3"));
    try check(equal(try copyOut(query, out), "\"1\",a\tb\n\"2\",\n\"3\",\"\"\n"));
    const custom = try client.query(
        "COPY (SELECT 'A!#' AS \"Part\", 'nil' AS mask, NULL::TEXT AS absent) TO STDOUT " ++
            "(FORMAT CSV, FORCE_QUOTE ('Part'), QUOTE '!', ESCAPE '#', DELIMITER ';', NULL 'nil')",
    );
    try check(equal(try copyOut(custom, out), "!A#!##!;!nil!;nil\n"));
    const first_name = try client.query("COPY (SELECT 1 AS val,2 AS val) TO STDOUT (FORMAT CSV, FORCE_QUOTE (val))");
    try check(equal(try copyOut(first_name, out), "\"1\",2\n"));
    const boolean_name = try client.query("COPY (SELECT 1 AS \"true\") TO STDOUT (FORMAT CSV, FORCE_QUOTE (TRUE))");
    try check(equal(try copyOut(boolean_name, out), "\"1\"\n"));

    for ([_]struct { source: []const u8, state: []const u8 }{
        .{ .source = "COPY o TO STDOUT (FORMAT TEXT, FORCE_QUOTE *)", .state = "0A000" },
        .{ .source = "COPY o TO STDOUT (FORMAT BINARY, FORCE_QUOTE *)", .state = "0A000" },
        .{ .source = "COPY o FROM STDIN (FORMAT CSV, FORCE_QUOTE *)", .state = "0A000" },
        .{ .source = "COPY o TO STDOUT (FORMAT CSV, FORCE_QUOTE)", .state = "22023" },
        .{ .source = "COPY o TO STDOUT (FORMAT CSV, FORCE_QUOTE 'id')", .state = "22023" },
        .{ .source = "COPY o TO STDOUT (FORMAT CSV, FORCE_QUOTE ())", .state = "42601" },
        .{ .source = "COPY o TO STDOUT (FORMAT CSV, FORCE_QUOTE *, FORCE_QUOTE (id))", .state = "42601" },
        .{ .source = "COPY o TO STDOUT (FORMAT CSV, FORCE_QUOTE (missing))", .state = "42703" },
        .{ .source = "COPY o TO STDOUT (FORMAT CSV, FORCE_QUOTE (id,id))", .state = "42701" },
        .{ .source = "COPY o (label) TO STDOUT (FORMAT CSV, FORCE_QUOTE (id))", .state = "42P10" },
        .{ .source = "COPY (SELECT id AS named FROM o WHERE false) TO STDOUT (FORMAT CSV, FORCE_QUOTE (id))", .state = "42703" },
        .{ .source = "COPY (SELECT 1 AS \"select\") TO STDOUT (FORMAT CSV, FORCE_QUOTE (SELECT))", .state = "42601" },
    }) |test_case| {
        const response = try client.query(test_case.source);
        try check(equal(sqlstate(response) orelse "", test_case.state) and readyStatus(response).? == 'I');
        var frames: Frames = .{ .bytes = response };
        while (try frames.next()) |item| try check(item.tag != 'H' and item.tag != 'G' and item.tag != 'd');
    }
    _ = try client.query("CREATE SEQUENCE copy_quote_seq START 10");
    const never_run = try client.query("COPY (SELECT nextval('copy_quote_seq') AS present) TO STDOUT (FORMAT CSV, FORCE_QUOTE (missing))");
    try check(equal(sqlstate(never_run) orelse "", "42703"));
    _ = try client.query("SELECT nextval('copy_quote_seq')");
    try check(client.session.result.row_count == 1 and client.session.result.row(0)[0].integer == 10);
    _ = try client.query("DROP SEQUENCE copy_quote_seq");
}

fn formats() !void {
    var scratch: [256]u8 = undefined;
    var fields: [4]?[]const u8 = undefined;
    const text: fmt.Options = .{};
    // \N is NULL (raw comparison); escapes decode; \<delimiter> is data.
    var n = try fmt.textFields(&text, "a\\tb\t\\N\t\\\\x\\n\\101\\x41\t\\\t", &scratch, &fields);
    try check(n == 4 and equal(fields[0].?, "a\tb") and fields[1] == null and equal(fields[2].?, "\\x\nAA") and equal(fields[3].?, "\t"));
    try check(fmt.textFields(&text, "1\t2\t3\t4\t5", &scratch, &fields) == error.BadCopyFormat);
    const csv: fmt.Options = .{ .format = .csv, .delimiter = ',', .null_string = "" };
    n = try fmt.csvFields(&csv, "1,,\"\",\"a,\"\"b\"\"\nc\"", &scratch, &fields);
    try check(n == 4 and equal(fields[0].?, "1") and fields[1] == null and equal(fields[2].?, "") and equal(fields[3].?, "a,\"b\"\nc"));
    try check(fmt.csvFields(&csv, "1,\"open", &scratch, &fields) == error.BadCopyFormat);
    const escaped: fmt.Options = .{ .format = .csv, .delimiter = ',', .null_string = "", .escape = '\\' };
    n = try fmt.csvFields(&escaped, "\"x\\\"y\",z", &scratch, &fields);
    try check(n == 2 and equal(fields[0].?, "x\"y") and equal(fields[1].?, "z"));
    // Framing: a text backslash escapes a newline; CSV quotes span lines.
    try check(fmt.lineEnd(&text, "a\\\nb\nc").? == 5);
    try check(fmt.lineEnd(&text, "abc") == null and fmt.lineEnd(&text, "ab\\") == null);
    try check(fmt.lineEnd(&csv, "\"a\nb\",c\nx").? == 8);
    try check(fmt.lineEnd(&csv, "\"a\nb") == null);
    var eol: fmt.Eol = .unknown;
    try check(equal(try fmt.stripLine("a\r\n", &eol, true), "a") and eol == .crnl);
    try check(fmt.stripLine("b\n", &eol, true) == error.BadCopyFormat);
    // Binary header and tuple framing.
    var header: [19]u8 = undefined;
    @memcpy(header[0..11], fmt.signature);
    @memset(header[11..19], 0);
    try check((try fmt.binaryHeader(&header)).? == 19);
    try check((try fmt.binaryHeader(header[0..7])) == null);
    header[0] = 'X';
    try check(fmt.binaryHeader(&header) == error.BadCopyFormat);
    header[0] = 'P';
    header[12] = 1; // WITH OIDS
    try check(fmt.binaryHeader(&header) == error.BadCopyFormat);
    const tuple = [_]u8{ 0, 2, 0, 0, 0, 4, 0, 0, 0, 7, 0xff, 0xff, 0xff, 0xff };
    try check((try fmt.tupleEnd(&tuple, 2)).? == tuple.len);
    try check((try fmt.tupleEnd(tuple[0..9], 2)) == null);
    try check(fmt.tupleEnd(&tuple, 3) == error.BadCopyFormat);
    try check((try fmt.tupleEnd(&[_]u8{ 0xff, 0xff }, 2)).? == 2);
    n = fmt.tupleFields(&tuple, &fields);
    try check(n == 2 and fields[0].?.len == 4 and fields[1] == null);
    // Output escaping.
    var out: [64]u8 = undefined;
    var sink: fmt.Sink = .{ .bytes = &out };
    try fmt.appendText(&text, "a\tb\\c\nd", &sink);
    try check(equal(sink.bytes[0..sink.at], "a\\tb\\\\c\\nd"));
    sink = .{ .bytes = &out };
    try fmt.appendCsv(&csv, "a\"b", false, &sink);
    try fmt.appendCsv(&csv, "", false, &sink);
    try fmt.appendCsv(&csv, "plain", false, &sink);
    try check(equal(sink.bytes[0..sink.at], "\"a\"\"b\"\"\"plain"));
}

fn protocol() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Client = undefined; }.static_fixture;
    a.* = .{ .connection = .{ .store = store, .id = 1 } };
    const b = &struct { var static_fixture: Client = undefined; }.static_fixture;
    b.* = .{ .connection = .{ .store = store, .id = 2 } };
    try a.startup();
    try b.startup();
    _ = try a.query("CREATE TABLE t (id INTEGER PRIMARY KEY, label TEXT, n INTEGER GENERATED BY DEFAULT AS IDENTITY, d TEXT DEFAULT 'dflt')");

    // Column subset: identity and DEFAULT fill the rest; a row split across
    // two CopyData messages is carried.
    var reply = try a.handle(frame(&message, 'Q', "COPY t (id, label) FROM STDIN\x00"));
    var frames: Frames = .{ .bytes = output[0..reply.written] };
    const g = (try frames.next()).?;
    try check(g.tag == 'G' and g.body[0] == 0 and g.body[2] == 2);
    reply = try a.data("1\tone\n2\t\\N\n3\tth");
    try check(!reply.blocked and reply.written == 0);
    reply = try a.data("ree\n");
    try check(reply.written == 0);
    var bytes = try a.done();
    try check(equal(tagOf(bytes).?, "COPY 3") and readyStatus(bytes).? == 'I');
    _ = try a.query("SELECT id, label, n, d FROM t ORDER BY id");
    const r = &a.session.result;
    try check(r.row_count == 3 and equal(r.row(2)[1].text.slice(), "three") and r.row(1)[1] == .null_value);
    try check(r.row(0)[2].integer == 1 and r.row(2)[2].integer == 3 and equal(r.row(0)[3].text.slice(), "dflt"));
    try quiet(store);

    // CSV with HEADER and quotes.
    _ = try a.handle(frame(&message, 'Q', "COPY t (id, label) FROM STDIN WITH (FORMAT csv, HEADER true)\x00"));
    _ = try a.data("id,label\n10,\"x,\"\"y\"\"\"\n11,\n");
    bytes = try a.done();
    try check(equal(tagOf(bytes).?, "COPY 2"));
    _ = try a.query("SELECT label FROM t WHERE id = 10");
    try check(equal(a.session.result.row(0)[0].text.slice(), "x,\"y\""));
    _ = try a.query("SELECT label FROM t WHERE id = 11");
    try check(a.session.result.row(0)[0] == .null_value);

    // Binary: header, one tuple, trailer.
    _ = try a.handle(frame(&message, 'Q', "COPY t (id, label) FROM STDIN (FORMAT binary)\x00"));
    var bin: [64]u8 = undefined;
    var at: usize = 0;
    @memcpy(bin[0..11], fmt.signature);
    @memset(bin[11..19], 0);
    at = 19;
    const tuple = [_]u8{ 0, 2, 0, 0, 0, 4, 0, 0, 0, 20, 0, 0, 0, 3, 'b', 'i', 'n', 0xff, 0xff };
    @memcpy(bin[at..][0..tuple.len], &tuple);
    at += tuple.len;
    _ = try a.data(bin[0..at]);
    bytes = try a.done();
    try check(equal(tagOf(bytes).?, "COPY 1"));
    _ = try a.query("SELECT label FROM t WHERE id = 20");
    try check(equal(a.session.result.row(0)[0].text.slice(), "bin"));
    // A wrong field count is 22P04; an int4 field of 2 bytes is 22P03.
    _ = try a.handle(frame(&message, 'Q', "COPY t (id, label) FROM STDIN (FORMAT binary)\x00"));
    bin[20] = 3;
    reply = try a.data(bin[0..at]);
    try check(equal(sqlstate(output[0..reply.written]).?, "22P04"));
    try check((try a.done()).len == 0);
    _ = try a.handle(frame(&message, 'Q', "COPY t (id, label) FROM STDIN (FORMAT binary)\x00"));
    const short = [_]u8{ 0, 2, 0, 0, 0, 2, 0, 21, 0, 0, 0, 1, 'x', 0xff, 0xff };
    @memcpy(bin[19..][0..short.len], &short);
    reply = try a.data(bin[0 .. 19 + short.len]);
    try check(equal(sqlstate(output[0..reply.written]).?, "22P03"));
    _ = try a.done();
    try check(try a.count("t") == 6);

    // Malformed rows: everything rolls back, later copy messages are dropped.
    const bad = [_]struct { data: []const u8, state: []const u8 }{
        .{ .data = "30\ta\n31\n", .state = "22P04" },
        .{ .data = "30\ta\n31\tb\textra\n", .state = "22P04" },
        .{ .data = "30\ta\nzz\tb\n", .state = "22P02" },
        .{ .data = "30\ta\n1\tdup\n", .state = "23505" },
    };
    for (bad) |case| {
        _ = try a.handle(frame(&message, 'Q', "COPY t (id, label) FROM STDIN\x00"));
        reply = try a.data(case.data);
        try check(equal(sqlstate(output[0..reply.written]).?, case.state) and readyStatus(output[0..reply.written]).? == 'I');
        reply = try a.data("40\tdropped\n");
        try check(reply.written == 0);
        try check((try a.done()).len == 0);
        try check(try a.count("t") == 6);
        try quiet(store);
    }
    // CopyFail is 57014.
    _ = try a.handle(frame(&message, 'Q', "COPY t (id, label) FROM STDIN\x00"));
    _ = try a.data("50\tx\n");
    reply = try a.handle(frame(&message, 'f', "client abort\x00"));
    try check(equal(sqlstate(output[0..reply.written]).?, "57014"));
    try check(try a.count("t") == 6);
    try quiet(store);
    // Option errors.
    for ([_]struct { sql: []const u8, state: []const u8 }{
        .{ .sql = "COPY t FROM STDIN (FORMAT binary, DELIMITER ',')\x00", .state = "42601" },
        .{ .sql = "COPY t FROM STDIN (DELIMITER 'ab')\x00", .state = "0A000" },
        .{ .sql = "COPY t FROM STDIN (FORMAT xml)\x00", .state = "22023" },
        .{ .sql = "COPY t FROM STDIN (QUOTE '\"')\x00", .state = "0A000" },
        .{ .sql = "COPY t (n, n) FROM STDIN\x00", .state = "42701" },
        .{ .sql = "COPY missing FROM STDIN\x00", .state = "42P01" },
        .{ .sql = "COPY t FROM '/etc/passwd'\x00", .state = "0A000" },
    }) |case| {
        reply = try a.handle(frame(&message, 'Q', case.sql));
        try check(equal(sqlstate(output[0..reply.written]).?, case.state) and readyStatus(output[0..reply.written]).? == 'I');
    }

    // COPY inside a block, then ROLLBACK; an error inside a block fails it.
    _ = try a.query("BEGIN");
    _ = try a.handle(frame(&message, 'Q', "COPY t (id) FROM STDIN\x00"));
    _ = try a.data("60\n61\n");
    bytes = try a.done();
    try check(equal(tagOf(bytes).?, "COPY 2") and readyStatus(bytes).? == 'T');
    _ = try a.query("ROLLBACK");
    try check(try a.count("t") == 6);
    _ = try a.query("BEGIN");
    _ = try a.handle(frame(&message, 'Q', "COPY t (id) FROM STDIN\x00"));
    reply = try a.data("x\n");
    try check(readyStatus(output[0..reply.written]).? == 'E');
    _ = try a.done();
    _ = try a.query("ROLLBACK");
    try quiet(store);

    // A CopyData message larger than any input buffer, delivered in small
    // slices with the message header split from its body; each row is 245
    // input bytes decoding to 60 (octal escapes), so rows cross slices.
    _ = try a.query("CREATE TABLE narrow (id INTEGER PRIMARY KEY, body TEXT)");
    var big: [100 * 1024]u8 = undefined;
    var used: usize = 0;
    for (0..300) |row| {
        used += (try std.fmt.bufPrint(big[used..], "{d}\t", .{row})).len;
        for (0..60) |_| {
            @memcpy(big[used..][0..4], "\\101");
            used += 4;
        }
        big[used] = '\n';
        used += 1;
    }
    try check(used > 65536);
    _ = try a.handle(frame(&message, 'Q', "COPY narrow FROM STDIN\x00"));
    var stream: [5]u8 = undefined;
    stream[0] = 'd';
    put32(stream[1..5], @intCast(used + 4));
    reply = try a.handle(&stream);
    try check(reply.consumed == 5 and reply.written == 0);
    var offset: usize = 0;
    while (offset < used) {
        const piece = @min(used - offset, 700);
        reply = try a.handle(big[offset..][0..piece]);
        try check(reply.consumed == piece and reply.written == 0);
        offset += piece;
    }
    bytes = try a.done();
    try check(equal(tagOf(bytes).?, "COPY 300"));
    try check(try a.count("narrow") == 300);
    _ = try a.query("SELECT body FROM narrow WHERE id = 299");
    try check(a.session.result.row(0)[0].text.len == 60 and a.session.result.row(0)[0].text.bytes[59] == 'A');
    _ = try a.query("DELETE FROM narrow");
    // A row longer than copy_line_bytes is 54000.
    _ = try a.handle(frame(&message, 'Q', "COPY narrow FROM STDIN\x00"));
    @memset(big[0 .. Raw.copy_line_bytes + 10], 'y');
    reply = try a.data(big[0 .. Raw.copy_line_bytes + 10]);
    try check(equal(sqlstate(output[0..reply.written]).?, "54000"));
    _ = try a.done();
    try check(try a.count("narrow") == 0);
    // With CopyLines the buffers grow for a longer row (sent in pieces
    // and whole), and are returned when the COPY ends.
    const Lines = struct {
        var block: [3 * 65536]u8 = undefined;
        var held: bool = false;
        var grants: usize = 0;
        var limit: usize = block.len;
        fn acquire(_: *anyopaque, size: usize) ?[]u8 {
            if (held or size > limit) return null;
            held = true;
            grants += 1;
            return block[0..size];
        }
        fn release(_: *anyopaque, given: []u8) void {
            if (!held or given.ptr != &block) @panic("released COPY memory never given");
            held = false;
        }
    };
    a.session.copy_lines = .{ .context = @ptrCast(&Lines.block), .acquire = Lines.acquire, .release = Lines.release };
    used = 0;
    for (0..3) |row| {
        // Leading zeros make a row longer than copy_line_bytes whose
        // fields still fit a cell.
        @memset(big[used..][0 .. Raw.copy_line_bytes + 500], '0');
        used += Raw.copy_line_bytes + 500;
        used += (try std.fmt.bufPrint(big[used..], "{d}\tlong row\n", .{row + 1})).len;
    }
    _ = try a.handle(frame(&message, 'Q', "COPY narrow FROM STDIN\x00"));
    put32(stream[1..5], @intCast(used + 4));
    reply = try a.handle(&stream);
    offset = 0;
    while (offset < used) {
        const piece = @min(used - offset, 3000);
        reply = try a.handle(big[offset..][0..piece]);
        try check(reply.consumed == piece and reply.written == 0);
        offset += piece;
    }
    try check(Lines.held);
    bytes = try a.done();
    try check(equal(tagOf(bytes).?, "COPY 3"));
    try check(!Lines.held and Lines.grants >= 1);
    try check(try a.count("narrow") == 3);
    _ = try a.query("DELETE FROM narrow");
    _ = try a.handle(frame(&message, 'Q', "COPY narrow FROM STDIN\x00"));
    reply = try a.data(big[0..used]);
    try check(reply.written == 0 or sqlstate(output[0..reply.written]) == null);
    bytes = try a.done();
    try check(equal(tagOf(bytes).?, "COPY 3") and !Lines.held);
    try check(try a.count("narrow") == 3);
    // A grant the embedder refuses is 53200, nothing inserted.
    Lines.limit = 1024;
    _ = try a.handle(frame(&message, 'Q', "COPY narrow FROM STDIN\x00"));
    reply = try a.data(big[0..used]);
    try check(equal(sqlstate(output[0..reply.written]).?, "53200"));
    _ = try a.done();
    try check(try a.count("narrow") == 3 and !Lines.held);
    a.session.copy_lines = null;
    _ = try a.query("DELETE FROM narrow");
    // Write-set capacity (tx_writes 512): 53200 with nothing inserted.
    _ = try a.handle(frame(&message, 'Q', "COPY narrow FROM STDIN\x00"));
    used = 0;
    for (0..520) |index| used += (try std.fmt.bufPrint(big[used..], "{d}\tw\n", .{1000 + index})).len;
    reply = try a.data(big[0..used]);
    try check(equal(sqlstate(output[0..reply.written]).?, "53200"));
    _ = try a.done();
    try check(try a.count("narrow") == 0);
    try quiet(store);
    _ = try a.query("DROP TABLE narrow");

    // COPY TO STDOUT text / csv / binary.
    _ = try a.query("CREATE TABLE o (id INTEGER PRIMARY KEY, label TEXT)");
    _ = try a.query("INSERT INTO o VALUES (1, 'a\tb'), (2, NULL), (3, '')");
    var out: [4096]u8 = undefined;
    try check(equal(try copyOut(try a.query("COPY o TO STDOUT"), &out), "1\ta\\tb\n2\t\\N\n3\t\n"));
    bytes = try a.query("COPY o TO STDOUT (FORMAT csv, HEADER)");
    try check(equal(tagOf(bytes).?, "COPY 3") and readyStatus(bytes).? == 'I');
    try check(equal(try copyOut(bytes, &out), "id,label\n1,a\tb\n2,\n3,\"\"\n"));
    try forceQuotes(a, &out);
    try check(equal(try copyOut(try a.query("COPY (SELECT label FROM o WHERE id = 1) TO STDOUT"), &out), "a\\tb\n"));
    const binary_out = try copyOut(try a.query("COPY o (id) TO STDOUT (FORMAT binary)"), &out);
    try check(binary_out.len == 19 + 3 * 10 + 2 and equal(binary_out[0..11], fmt.signature) and binary_out[19 + 9] == 1 and binary_out[binary_out.len - 1] == 0xff);

    // Table COPY retains its schema and excludes rows inherited by SELECT.
    _ = try a.query("CREATE SCHEMA \"Copy Source\"");
    _ = try a.query("CREATE TABLE \"Copy Source\".o (id INTEGER PRIMARY KEY, label TEXT)");
    _ = try a.query("INSERT INTO \"Copy Source\".o VALUES (9, 'other')");
    try check(equal(try copyOut(try a.query("COPY \"Copy Source\".o TO STDOUT"), &out), "9\tother\n"));
    _ = try a.query("DROP TABLE \"Copy Source\".o");
    _ = try a.query("DROP SCHEMA \"Copy Source\"");
    _ = try a.query("CREATE TABLE o_child () INHERITS (o)");
    _ = try a.query("INSERT INTO o_child VALUES (80, 'inherited')");
    try check(equal(try copyOut(try a.query("COPY o (id) TO STDOUT"), &out), "1\n2\n3\n"));
    _ = try a.query("DROP TABLE o_child");

    // Disconnect mid-COPY rolls it back.
    _ = try b.handle(frame(&message, 'Q', "COPY o FROM STDIN\x00"));
    _ = try b.data("70\tgone\n");
    b.connection.disconnect();
    b.* = .{ .connection = .{ .store = store, .id = 3 } };
    try b.startup();
    try check(try a.count("o") == 3);
    try quiet(store);

    // Row-level parking (CP1): A inserts key 5 in an open block; B's COPY
    // parks at row 5 with the input through that row consumed.
    for ([_]bool{ true, false }) |commit| {
        _ = try a.query("DELETE FROM o WHERE id >= 4");
        _ = try a.query("BEGIN");
        _ = try a.query("INSERT INTO o VALUES (5, 'a')");
        _ = try b.handle(frame(&message, 'Q', "COPY o FROM STDIN\x00"));
        const rows_text = "4\tb\n5\tb\n6\tb\n";
        var input: [64]u8 = undefined;
        const first = frame(&input, 'd', rows_text);
        reply = try b.handle(first);
        try check(reply.blocked and reply.written == 0 and reply.consumed == 5 + 8 and b.connection.blocked());
        // Still parked: nothing happens without progress.
        reply = try b.handle(first[reply.consumed..]);
        try check(reply.blocked and reply.consumed == 0);
        try check(!b.connection.wakeReady());
        _ = try a.query(if (commit) "COMMIT" else "ROLLBACK");
        try check(b.connection.wakeReady());
        reply = try b.handle(first[13..]);
        if (commit) {
            try check(equal(sqlstate(output[0..reply.written]).?, "23505") and reply.consumed == 0);
            // The rest of the message is discarded, then CopyDone.
            reply = try b.handle(first[13..]);
            try check(reply.consumed == first.len - 13 and reply.written == 0);
            try check((try b.done()).len == 0);
            _ = try a.query("SELECT id FROM o WHERE id >= 4");
            try check(a.session.result.row_count == 1 and a.session.result.row(0)[0].integer == 5);
        } else {
            try check(reply.consumed == first.len - 13 and reply.written == 0);
            bytes = try b.done();
            try check(equal(tagOf(bytes).?, "COPY 3"));
            try check(try a.count("o") == 6);
        }
        try quiet(store);
    }
    // Parked COPY canceled: 57014 and nothing inserted.
    _ = try a.query("DELETE FROM o WHERE id >= 4");
    _ = try a.query("BEGIN");
    _ = try a.query("INSERT INTO o VALUES (8, 'a')");
    _ = try b.handle(frame(&message, 'Q', "COPY o FROM STDIN\x00"));
    reply = try b.data("7\tb\n8\tb\n");
    try check(reply.blocked);
    b.connection.requestCancel();
    reply = try b.handle("");
    try check(equal(sqlstate(output[0..reply.written]).?, "57014"));
    _ = try b.done();
    _ = try a.query("ROLLBACK");
    try check(try a.count("o") == 3);
    try quiet(store);
}

/// In-memory server files for COPY FROM / TO 'file' (sql.LargeObjectFiles):
/// reads come back `chunk` bytes at a time so rows cross reads.
const Files = struct {
    const Entry = struct { name: [32]u8 = undefined, name_len: usize = 0, bytes: [8192]u8 = undefined, len: usize = 0, used: bool = false };
    const Open = struct { entry: usize = 0, at: usize = 0, live: bool = false };
    var entries: [12]Entry = @splat(.{});
    var handles: [4]Open = @splat(.{});
    var chunk: usize = 7;
    var opens: usize = 0;
    var closes: usize = 0;

    fn find(name: []const u8) ?usize {
        for (&entries, 0..) |*entry, index| if (entry.used and equal(entry.name[0..entry.name_len], name)) return index;
        return null;
    }

    fn put(name: []const u8, bytes: []const u8) void {
        const index = find(name) orelse for (&entries, 0..) |*entry, index| {
            if (!entry.used) break index;
        } else unreachable;
        const entry = &entries[index];
        entry.used = true;
        @memcpy(entry.name[0..name.len], name);
        entry.name_len = name.len;
        @memcpy(entry.bytes[0..bytes.len], bytes);
        entry.len = bytes.len;
    }

    fn get(name: []const u8) []const u8 {
        const entry = &entries[find(name).?];
        return entry.bytes[0..entry.len];
    }

    fn open(name: []const u8, writing: bool) sql.Error!usize {
        if (equal(name, "/denied")) return error.InsufficientPrivilege;
        if (equal(name, "/dir")) return error.WrongObjectType;
        if (!writing and find(name) == null) return error.UndefinedFile;
        if (writing) put(name, "");
        for (&handles, 0..) |*h, index| if (!h.live) {
            h.* = .{ .entry = find(name).?, .live = true };
            opens += 1;
            return index;
        };
        return error.FileAccessFailure;
    }

    fn read(handle: usize, out: []u8) sql.Error!usize {
        const h = &handles[handle];
        const entry = &entries[h.entry];
        const n = @min(@min(out.len, chunk), entry.len - h.at);
        @memcpy(out[0..n], entry.bytes[h.at..][0..n]);
        h.at += n;
        return n;
    }

    fn write(handle: usize, bytes: []const u8) sql.Error!void {
        const entry = &entries[handles[handle].entry];
        if (entry.len + bytes.len > entry.bytes.len) return error.FileAccessFailure;
        @memcpy(entry.bytes[entry.len..][0..bytes.len], bytes);
        entry.len += bytes.len;
    }

    fn close(handle: usize) sql.Error!void {
        handles[handle].live = false;
        closes += 1;
    }

    fn size(handle: usize) sql.Error!u64 {
        return entries[handles[handle].entry].len;
    }

    const access: sql.LargeObjectFiles = .{ .open = &open, .read = &read, .write = &write, .close = &close, .more = &.{ .size = &size } };
};

/// The 'M' field of the first ErrorResponse.
fn messageOf(bytes: []const u8) ?[]const u8 {
    return errorField(bytes, 'M');
}

/// The ErrorResponse field `kind` ('M' message, 'D' detail, ...).
fn errorField(bytes: []const u8, kind: u8) ?[]const u8 {
    var frames: Frames = .{ .bytes = bytes };
    while (frames.next() catch return null) |f| if (f.tag == 'E') {
        var i: usize = 0;
        while (i < f.body.len and f.body[i] != 0) {
            const field = f.body[i];
            i += 1;
            const begin = i;
            while (i < f.body.len and f.body[i] != 0) : (i += 1) {}
            if (field == kind) return f.body[begin..i];
            i += 1;
        }
    };
    return null;
}

/// No CopyInResponse / CopyOutResponse / CopyData: the server moves the rows.
fn noCopyMessages(bytes: []const u8) !void {
    var frames: Frames = .{ .bytes = bytes };
    while (try frames.next()) |item| try check(item.tag != 'H' and item.tag != 'G' and item.tag != 'd');
}

/// pg_stat_progress_copy (copy.sql's check_after_tab_progress_reporting):
/// an AFTER STATEMENT trigger reads its own COPY's row.
fn progress() !void {
    const Watch = struct {
        var client: *Client = undefined;
        fn sessions(_: *anyopaque, visit: Raw.ActivityVisit) sql.Error!void {
            var session: Raw.ActivitySession = .{};
            client.connection.activitySession(&session);
            try visit.each(visit.context, &session);
        }
        fn signal(_: *anyopaque, _: i32, _: Raw.ActivitySignal) bool {
            return false;
        }
    };
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    store.database.setLargeObjectFiles(Files.access);
    const a = &struct { var static_fixture: Client = undefined; }.static_fixture;
    a.* = .{ .connection = .{ .store = store, .id = 1 } };
    try a.startup();
    Watch.client = a;
    var anchor: u8 = 0;
    store.database.activity_registry = .{ .ptr = &anchor, .sessions = &Watch.sessions, .signal = &Watch.signal };
    defer store.database.activity_registry = null;
    _ = try a.query("CREATE TABLE pr (id INTEGER, label TEXT)");
    _ = try a.query("CREATE TABLE seen (line TEXT)");
    _ = try a.query("CREATE FUNCTION look() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN INSERT INTO seen SELECT relid::regclass::text || ' ' || command || ' ' || type || ' ' || (bytes_processed > 0)::text || ' ' || bytes_total::text || ' ' || tuples_processed::text || ' ' || tuples_excluded::text || ' ' || tuples_skipped::text FROM pg_stat_progress_copy WHERE pid = pg_backend_pid(); RETURN NULL; END$$");
    _ = try a.query("CREATE TRIGGER look AFTER INSERT ON pr FOR EACH STATEMENT EXECUTE FUNCTION look()");
    _ = try copyIn(a, "COPY pr FROM STDIN WHERE id > 1", "1\tx\n2\ty\n3\tz\n");
    _ = try copyIn(a, "COPY pr FROM STDIN (on_error ignore)", "1\tx\nq\ty\n");
    Files.put("/data/pr.data", "7\tsix\n");
    _ = try a.query("COPY pr FROM '/data/pr.data'");
    _ = try a.query("SELECT line FROM seen");
    for ([_][]const u8{ "pr COPY FROM PIPE true 0 2 1 0", "pr COPY FROM PIPE true 0 1 0 1", "pr COPY FROM FILE true 6 1 0 0" }, 0..) |wanted, row| {
        const got = a.session.result.row(row)[0].text.slice();
        if (!equal(got, wanted)) std.debug.print("  got  {s}\n  want {s}\n", .{ got, wanted });
        try check(equal(got, wanted));
    }
    _ = try a.query("SELECT count(*) FROM pg_stat_progress_copy");
    try check(a.session.result.row(0)[0].integer == 0);
    try quiet(store);
}

/// The response tags of one simple COPY: `notices` NoticeResponses, then
/// `last` ('C' or 'E'), then ReadyForQuery.
fn noticesBefore(bytes: []const u8, notices: usize, last: u8) !void {
    var frames: Frames = .{ .bytes = bytes };
    for (0..notices) |_| try check(((try frames.next()) orelse return error.CopyContractFailed).tag == 'N');
    try check(((try frames.next()) orelse return error.CopyContractFailed).tag == last);
    try check(((try frames.next()) orelse return error.CopyContractFailed).tag == 'Z');
    try check((try frames.next()) == null);
}

/// Messages raised by a server-file COPY arrive in its own response, before
/// CommandComplete or the error (copy.sql's progress trigger).
fn fileNotices() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    store.database.setLargeObjectFiles(Files.access);
    const a = &struct { var static_fixture: Client = undefined; }.static_fixture;
    a.* = .{ .connection = .{ .store = store, .id = 1 } };
    const b = &struct { var static_fixture: Client = undefined; }.static_fixture;
    b.* = .{ .connection = .{ .store = store, .id = 2 } };
    try a.startup();
    try b.startup();
    _ = try a.query("CREATE TABLE n (id INTEGER PRIMARY KEY, label TEXT)");
    _ = try a.query("CREATE FUNCTION told() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN IF TG_LEVEL = 'ROW' THEN RAISE NOTICE 'row %', NEW.id; RETURN NEW; END IF; RAISE INFO 'done'; RETURN NULL; END$$");
    _ = try a.query("CREATE TRIGGER told_row BEFORE INSERT ON n FOR EACH ROW EXECUTE FUNCTION told()");
    _ = try a.query("CREATE TRIGGER told_end AFTER INSERT ON n FOR EACH STATEMENT EXECUTE FUNCTION told()");

    // Row and statement triggers.
    Files.put("/data/n", "1\ta\n2\tb\n");
    var bytes = try a.query("COPY n FROM '/data/n'");
    try noticesBefore(bytes, 3, 'C');
    try check(equal(tagOf(bytes).?, "COPY 2"));
    try check(equal(noticeField(bytes, 0, 'M').?, "row 1") and equal(noticeField(bytes, 1, 'M').?, "row 2"));
    try check(equal(noticeField(bytes, 2, 'M').?, "done") and equal(noticeField(bytes, 2, 'S').?, "INFO"));
    try noticesBefore(try a.query("DELETE FROM n"), 0, 'C');

    // ON_ERROR IGNORE's summary.
    Files.put("/data/n", "x\ta\n3\tb\n");
    bytes = try a.query("COPY n FROM '/data/n' (on_error ignore)");
    try noticesBefore(bytes, 3, 'C');
    try check(equal(tagOf(bytes).?, "COPY 1"));
    var summary = false;
    for (0..3) |index| summary = summary or equal(noticeField(bytes, index, 'M').?, "1 row was skipped due to data type incompatibility");
    try check(summary);

    // An error after a row's NOTICE: the NOTICE first, nothing left over.
    Files.put("/data/n", "4\ta\nx\tb\n");
    bytes = try a.query("COPY n FROM '/data/n'");
    try noticesBefore(bytes, 1, 'E');
    try check(equal(sqlstate(bytes).?, "22P02") and equal(noticeField(bytes, 0, 'M').?, "row 4"));
    try noticesBefore(try a.query("DELETE FROM n"), 0, 'C');

    // A parked row: every message once the COPY ends.
    Files.put("/data/n", "5\ta\n6\tb\n");
    _ = try a.query("BEGIN");
    _ = try a.query("INSERT INTO n VALUES (6, 'a')");
    var reply = try b.handle(frame(&message, 'Q', "COPY n FROM '/data/n'\x00"));
    try check(reply.blocked and reply.written == 0);
    _ = try a.query("ROLLBACK");
    try check(b.connection.wakeReady());
    reply = try b.handle("");
    bytes = output[0..reply.written];
    try check(equal(tagOf(bytes).?, "COPY 2"));
    try check(equal(noticeField(bytes, 0, 'M').?, "row 5"));
    try noticesBefore(try b.query("DELETE FROM n WHERE id = 99"), 0, 'C');

    // TO 'file': what the query's functions raise.
    _ = try a.query("CREATE FUNCTION tell() RETURNS INTEGER LANGUAGE plpgsql AS $$BEGIN RAISE NOTICE 'told'; RETURN 1; END$$");
    bytes = try a.query("COPY (SELECT tell()) TO '/out/n'");
    try noticesBefore(bytes, 1, 'C');
    try check(equal(tagOf(bytes).?, "COPY 1") and equal(Files.get("/out/n"), "1\n"));
    try quiet(store);
}

/// COPY FROM / TO 'file' (PostgreSQL's server-side files): the same row
/// codecs as STDIN / STDOUT, the engine's file streams, PostgreSQL's
/// privilege checks and messages, a row parked on a key wait resumed.
fn files() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    store.database.setLargeObjectFiles(Files.access);
    const a = &struct { var static_fixture: Client = undefined; }.static_fixture;
    a.* = .{ .connection = .{ .store = store, .id = 1 } };
    const b = &struct { var static_fixture: Client = undefined; }.static_fixture;
    b.* = .{ .connection = .{ .store = store, .id = 2 } };
    try a.startup();
    try b.startup();
    _ = try a.query("CREATE TABLE f (id INTEGER PRIMARY KEY, label TEXT)");
    _ = try a.query("CREATE TABLE g (id INTEGER PRIMARY KEY, label TEXT)");

    // Text, the last row unterminated, read 7 bytes at a time.
    Files.put("/data/f.data", "1\tone\n2\t\\N\n3\tthree with a longer label\n4\tlast");
    var bytes = try a.query("COPY f FROM '/data/f.data'");
    try check(equal(tagOf(bytes).?, "COPY 4") and readyStatus(bytes).? == 'I');
    try noCopyMessages(bytes);
    try check(try a.count("f") == 4);
    _ = try a.query("SELECT label FROM f WHERE id = 2");
    try check(a.session.result.row(0)[0] == .null_value);
    // CSV with HEADER, a column list and E'' file names.
    Files.put("/data/f.csv", "id,label\n10,\"x,\"\"y\"\"\"\n11,\n");
    bytes = try a.query("COPY f (id, label) FROM E'/data/f.csv' WITH (FORMAT csv, HEADER)");
    try check(equal(tagOf(bytes).?, "COPY 2"));
    _ = try a.query("SELECT label FROM f WHERE id = 10");
    try check(equal(a.session.result.row(0)[0].text.slice(), "x,\"y\""));

    // TO 'file' (table, query, csv header, binary), then binary back in.
    bytes = try a.query("COPY f TO '/out/f.txt'");
    try check(equal(tagOf(bytes).?, "COPY 6") and readyStatus(bytes).? == 'I');
    try noCopyMessages(bytes);
    _ = try a.query("SELECT count(*) FROM f");
    try check(equal(Files.get("/out/f.txt")[0..6], "1\tone\n") and std.mem.count(u8, Files.get("/out/f.txt"), "\n") == 6);
    bytes = try a.query("COPY (SELECT id, label FROM f WHERE id < 3 ORDER BY id) TO '/out/q.csv' (FORMAT csv, HEADER)");
    try check(equal(tagOf(bytes).?, "COPY 2"));
    try check(equal(Files.get("/out/q.csv"), "id,label\n1,one\n2,\n"));
    bytes = try a.query("COPY f TO '/out/f.bin' (FORMAT binary)");
    try check(equal(tagOf(bytes).?, "COPY 6"));
    try check(equal(Files.get("/out/f.bin")[0..11], fmt.signature));
    bytes = try a.query("COPY BINARY g FROM '/out/f.bin'");
    try check(equal(tagOf(bytes).?, "COPY 6"));
    _ = try a.query("SELECT count(*) FROM f JOIN g ON f.id = g.id AND f.label IS NOT DISTINCT FROM g.label");
    try check(a.session.result.row(0)[0].integer == 6);
    // Text written by TO reads back unchanged.
    _ = try a.query("DELETE FROM g");
    bytes = try a.query("COPY g FROM '/out/f.txt'");
    try check(equal(tagOf(bytes).?, "COPY 6"));
    try quiet(store);

    // PostgreSQL's file errors (BeginCopyFrom / BeginCopyTo).
    for ([_]struct { sql: []const u8, state: []const u8, message: []const u8 }{
        .{ .sql = "COPY f FROM '/data/absent'", .state = "58P01", .message = "could not open file \"/data/absent\" for reading: No such file or directory" },
        .{ .sql = "COPY f FROM '/denied'", .state = "42501", .message = "could not open file \"/denied\" for reading: Permission denied" },
        .{ .sql = "COPY f FROM '/dir'", .state = "42809", .message = "\"/dir\" is a directory" },
        .{ .sql = "COPY f TO '/dir'", .state = "42809", .message = "could not open file \"/dir\" for writing: Is a directory" },
        .{ .sql = "COPY f TO 'relative.data'", .state = "42602", .message = "relative path not allowed for COPY to file" },
        .{ .sql = "COPY f FROM PROGRAM 'cat /data/f.data'", .state = "0A000", .message = "COPY to or from an external program is not supported" },
        .{ .sql = "COPY f TO PROGRAM 'cat'", .state = "0A000", .message = "COPY to or from an external program is not supported" },
        .{ .sql = "COPY f FROM 'relative.data'", .state = "58P01", .message = "could not open file \"relative.data\" for reading: No such file or directory" },
    }) |case| {
        bytes = try a.query(case.sql);
        try check(equal(sqlstate(bytes) orelse "", case.state) and equal(messageOf(bytes) orelse "", case.message) and readyStatus(bytes).? == 'I');
        try noCopyMessages(bytes);
    }
    try check(try a.count("f") == 6);
    try quiet(store);

    // Malformed file data rolls the whole COPY back; in a block it fails it.
    Files.put("/data/bad", "30\ta\n31\n");
    bytes = try a.query("COPY f FROM '/data/bad'");
    try check(equal(sqlstate(bytes).?, "22P04") and readyStatus(bytes).? == 'I');
    _ = try a.query("BEGIN");
    bytes = try a.query("COPY f FROM '/data/bad'");
    try check(readyStatus(bytes).? == 'E');
    _ = try a.query("ROLLBACK");
    try check(try a.count("f") == 6);
    try quiet(store);

    // Privileges: pg_read_server_files / pg_write_server_files.
    _ = try a.query("CREATE ROLE copier");
    _ = try a.query("GRANT ALL ON f TO copier");
    _ = try a.query("SET ROLE copier");
    const opened = Files.opens;
    bytes = try a.query("COPY f FROM '/data/f.data'");
    try check(equal(sqlstate(bytes).?, "42501") and equal(messageOf(bytes).?, "permission denied to COPY from a file"));
    bytes = try a.query("COPY f TO '/out/x'");
    try check(equal(sqlstate(bytes).?, "42501") and equal(messageOf(bytes).?, "permission denied to COPY to a file"));
    bytes = try a.query("COPY f FROM PROGRAM 'x'");
    try check(equal(messageOf(bytes).?, "permission denied to COPY to or from an external program"));
    try check(Files.opens == opened);
    _ = try a.query("RESET ROLE");
    _ = try a.query("GRANT pg_read_server_files TO copier");
    _ = try a.query("SET ROLE copier");
    Files.put("/data/more", "40\tforty\n");
    bytes = try a.query("COPY f FROM '/data/more'");
    try check(equal(tagOf(bytes).?, "COPY 1"));
    bytes = try a.query("COPY f TO '/out/x'");
    try check(equal(sqlstate(bytes).?, "42501"));
    _ = try a.query("RESET ROLE");
    try check(Files.opens == Files.closes);

    // A row parked on another transaction's key: the frame reports
    // blocked, the COPY resumes from the file when woken (insert or 23505).
    for ([_]bool{ false, true }) |commit| {
        _ = try a.query("DELETE FROM f WHERE id >= 50");
        Files.put("/data/keys", "50\tb\n51\tb\n52\tb\n");
        _ = try a.query("BEGIN");
        _ = try a.query("INSERT INTO f VALUES (51, 'a')");
        var reply = try b.handle(frame(&message, 'Q', "COPY f FROM '/data/keys'\x00"));
        try check(reply.blocked and reply.written == 0);
        try check(b.session.waitingForCopyInput());
        reply = try b.handle("");
        try check(reply.blocked);
        _ = try a.query(if (commit) "COMMIT" else "ROLLBACK");
        try check(b.connection.wakeReady());
        reply = try b.handle("");
        bytes = output[0..reply.written];
        try check(readyStatus(bytes).? == 'I');
        if (commit) {
            try check(equal(sqlstate(bytes).?, "23505"));
            _ = try a.query("SELECT count(*) FROM f WHERE id >= 50");
            try check(a.session.result.row(0)[0].integer == 1);
        } else {
            try check(equal(tagOf(bytes).?, "COPY 3"));
            _ = try a.query("SELECT count(*) FROM f WHERE id >= 50");
            try check(a.session.result.row(0)[0].integer == 3);
        }
        try check(!b.session.waitingForCopyInput());
        try quiet(store);
    }
    try check(Files.opens == Files.closes);
}

/// CopyData and CopyDone are frames of their own: an error the COPY hits
/// there is worded from what this frame described, never from what the
/// database's report still holds from an earlier writer section (another
/// session's statement, under RamSQL's writer lane).
fn copyFramesStartClean() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Client = undefined; }.static_fixture;
    a.* = .{ .connection = .{ .store = store, .id = 1 } };
    try a.startup();
    _ = try a.query("CREATE TABLE f (id INTEGER, label TEXT)");
    for ([_]bool{ false, true }) |done_frame| {
        var reply = try a.handle(frame(&message, 'Q', "COPY f FROM STDIN\x00"));
        var frames: Frames = .{ .bytes = output[0..reply.written] };
        try check((try frames.next()).?.tag == 'G');
        reply = try a.data("1\tone\n");
        try check(reply.written == 0);
        // Another session's statement failed with the same condition in
        // its writer section and described it in the database's report.
        _ = store.database.raiseWith(error.BadCopyFormat).message("planted by another session", .{});
        // A row with one field too many (or an unterminated last row at
        // CopyDone): 22P04 with the COPY's own text.
        const bytes = if (done_frame) blk: {
            reply = try a.data("2\ttwo\textra");
            try check(reply.written == 0);
            break :blk try a.done();
        } else blk: {
            reply = try a.data("2\ttwo\textra\n");
            break :blk output[0..reply.written];
        };
        try check(equal(sqlstate(bytes) orelse "", "22P04") and readyStatus(bytes).? == 'I');
        const text = errorField(bytes, 'M') orelse return error.CopyContractFailed;
        try check(std.mem.indexOf(u8, text, "planted") == null);
        try check(try a.count("f") == 0);
    }
    try quiet(store);
}

/// Field `kind` of the `index`-th NoticeResponse (null: none).
fn noticeField(bytes: []const u8, index: usize, kind: u8) ?[]const u8 {
    var frames: Frames = .{ .bytes = bytes };
    var seen: usize = 0;
    while (frames.next() catch return null) |f| if (f.tag == 'N') {
        defer seen += 1;
        if (seen != index) continue;
        var i: usize = 0;
        while (i < f.body.len and f.body[i] != 0) {
            const field = f.body[i];
            i += 1;
            const begin = i;
            while (i < f.body.len and f.body[i] != 0) : (i += 1) {}
            if (field == kind) return f.body[begin..i];
            i += 1;
        }
    };
    return null;
}

/// A COPY FROM STDIN of `rows` (one CopyData, then CopyDone); returns
/// every response after the CopyInResponse.
fn copyIn(client: *Client, statement: []const u8, rows: []const u8) ![]const u8 {
    var buffer: [512]u8 = undefined;
    @memcpy(buffer[5..][0..statement.len], statement);
    buffer[5 + statement.len] = 0;
    var reply = try client.handle(frame(&buffer, 'Q', buffer[5..][0 .. statement.len + 1]));
    var frames: Frames = .{ .bytes = output[0..reply.written] };
    try check((try frames.next()).?.tag == 'G');
    reply = try client.data(rows);
    if (reply.written != 0) {
        // The COPY failed on a row: the rest of the stream is discarded.
        const failed = output[0..reply.written];
        @memcpy(saved[0..failed.len], failed);
        _ = try client.done();
        return saved[0..failed.len];
    }
    return client.done();
}

var saved: [64 * 1024]u8 = undefined;

fn expectError(bytes: []const u8, state: []const u8, text: []const u8, context: ?[]const u8) !void {
    try check(equal(sqlstate(bytes) orelse "", state));
    try check(equal(messageOf(bytes) orelse "", text));
    if (context) |wanted| try check(equal(errorField(bytes, 'W') orelse "", wanted));
}

/// PostgreSQL 18's COPY semantics (psqlcopy lane): ProcessCopyOptions'
/// errors, CopyFromErrorCallback's CONTEXT lines, HEADER MATCH, the
/// end-of-copy marker, ON_ERROR IGNORE / LOG_VERBOSITY / REJECT_LIMIT,
/// DEFAULT markers, FORCE_NULL / FORCE_NOT_NULL, WHERE, FREEZE, views,
/// and CREATE TABLE ... AS VALUES plus psql's catalog helpers.
fn postgresSemantics() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Client = undefined; }.static_fixture;
    a.* = .{ .connection = .{ .store = store, .id = 1 } };
    try a.startup();
    _ = try a.query("CREATE TABLE t (id INTEGER, label TEXT DEFAULT 'dflt', n INTEGER)");
    // Option errors, first error of the option list, with positions.
    var bytes = try a.query("COPY t FROM STDIN (format CSV, FORMAT CSV)");
    try expectError(bytes, "42601", "conflicting or redundant options", null);
    try check(equal(errorField(bytes, 'P') orelse "", "32"));
    try expectError(try a.query("COPY t FROM STDIN (on_error unsupported)"), "22023", "COPY ON_ERROR \"unsupported\" not recognized", null);
    try expectError(try a.query("COPY t FROM STDIN (reject_limit 1)"), "22023", "COPY REJECT_LIMIT requires ON_ERROR to be set to IGNORE", null);
    try expectError(try a.query("COPY t FROM STDIN (format TEXT, force_quote *)"), "0A000", "COPY FORCE_QUOTE requires CSV mode", null);
    try expectError(try a.query("COPY t TO STDOUT (format CSV, force_null (id))"), "22023", "COPY FORCE_NULL cannot be used with COPY TO", null);
    try expectError(try a.query("COPY t FROM STDIN (format BINARY, null 'x')"), "42601", "cannot specify NULL in BINARY mode", null);
    try expectError(try a.query("COPY t FROM STDIN (DELIMITER 'a')"), "22023", "COPY delimiter cannot be \"a\"", null);
    try expectError(try a.query("COPY t TO STDOUT (header match)"), "0A000", "cannot use \"match\" with HEADER in COPY TO", null);
    try expectError(try a.query("COPY t (id, id) FROM STDIN"), "42701", "column \"id\" specified more than once", null);
    try expectError(try a.query("COPY t (nope) FROM STDIN"), "42703", "column \"nope\" of relation \"t\" does not exist", null);
    try expectError(try a.query("COPY t TO STDOUT WHERE id = 1"), "0A000", "WHERE clause not allowed with COPY TO", null);
    try expectError(try a.query("COPY t FROM STDIN WHERE id = max(n)"), "42803", "aggregate functions are not allowed in COPY FROM WHERE conditions", null);
    try expectError(try a.query("COPY t FROM STDIN WHERE id IN (SELECT 1)"), "0A000", "cannot use subquery in COPY FROM WHERE condition", null);
    // A whole-row reference uses every column, generated ones too (DoCopy;
    // generated_stored.out).
    _ = try a.query("CREATE TABLE gwr (a INTEGER, b INTEGER GENERATED ALWAYS AS (a * 2) STORED)");
    try expectError(try a.query("COPY gwr FROM STDIN WHERE gwr IS NULL"), "42P10", "generated columns are not supported in COPY FROM WHERE conditions", null);
    try expectError(try a.query("COPY (SELECT id FROM t INTO x) TO STDOUT"), "0A000", "COPY (SELECT INTO) is not supported", null);
    // Data errors and their CONTEXT lines.
    try expectError(try copyIn(a, "COPY t FROM STDIN", "1\tx\t2\nzz\ty\t3\n"), "22P02", "invalid input syntax for type integer: \"zz\"", "COPY t, line 2, column id: \"zz\"");
    try expectError(try copyIn(a, "COPY t FROM STDIN", "1\tx\n"), "22P04", "missing data for column \"n\"", "COPY t, line 1: \"1\tx\"");
    try expectError(try copyIn(a, "COPY t FROM STDIN", "1\tx\t2\t3\n"), "22P04", "extra data after last expected column", "COPY t, line 1: \"1\tx\t2\t3\"");
    try expectError(try copyIn(a, "COPY t FROM STDIN", "1\tx\t2\nfoo\\.\n"), "22P04", "end-of-copy marker is not alone on its line", "COPY t, line 2");
    try expectError(try copyIn(a, "COPY t FROM STDIN (header match)", "id\tlabel\tm\n"), "22P04", "column name mismatch in header line field 3: got \"m\", expected \"n\"", "COPY t, line 1: \"id\tlabel\tm\"");
    try expectError(try copyIn(a, "COPY t FROM STDIN (header match)", "id\tlabel\n"), "22P04", "wrong number of fields in header line: got 2, expected 3", null);
    try expectError(try copyIn(a, "COPY t FROM STDIN (default '\\D')", "\\D\tx\t1\n"), "22P04", "unexpected default marker in COPY data", "COPY t, line 1: \"\\D\tx\t1\"");
    try check(equal(errorField(try copyIn(a, "COPY t FROM STDIN (default '\\D')", "\\D\tx\t1\n"), 'D') orelse "", "Column \"id\" has no default value."));
    try check(try a.count("t") == 0);
    // DEFAULT marker on a column with a default; header match accepted.
    bytes = try copyIn(a, "COPY t FROM STDIN (header match, default '\\D')", "id\tlabel\tn\n1\t\\D\t10\n");
    try check(equal(tagOf(bytes) orelse "", "COPY 1"));
    _ = try a.query("SELECT label FROM t WHERE id = 1");
    try check(equal(a.session.result.row(0)[0].text.slice(), "dflt"));
    // ON_ERROR IGNORE: verbose NOTICEs, the summary, then COPY n.
    bytes = try copyIn(a, "COPY t FROM STDIN (on_error ignore, log_verbosity verbose)", "2\ta\t1\nx\tb\t2\n3\tc\ty\n4\td\t4\n");
    try check(equal(tagOf(bytes) orelse "", "COPY 2"));
    try check(equal(noticeField(bytes, 0, 'M') orelse "", "skipping row due to data type incompatibility at line 2 for column \"id\": \"x\""));
    try check(equal(noticeField(bytes, 0, 'W') orelse "", "COPY t"));
    try check(equal(noticeField(bytes, 1, 'M') orelse "", "skipping row due to data type incompatibility at line 3 for column \"n\": \"y\""));
    try check(equal(noticeField(bytes, 2, 'M') orelse "", "2 rows were skipped due to data type incompatibility"));
    bytes = try copyIn(a, "COPY t FROM STDIN (on_error ignore, log_verbosity silent)", "x\tb\t2\n");
    try check(equal(tagOf(bytes) orelse "", "COPY 0") and noticeField(bytes, 0, 'M') == null);
    try expectError(try copyIn(a, "COPY t FROM STDIN (on_error ignore, reject_limit 1)", "x\tb\t2\ny\tb\t2\n"), "22P02", "skipped more than REJECT_LIMIT (1) rows due to data type incompatibility", "COPY t, line 2: \"y\tb\t2\"");
    try check(try a.count("t") == 3);
    // FORCE_NOT_NULL / FORCE_NULL (CSV) and WHERE.
    bytes = try copyIn(a, "COPY t FROM STDIN (format csv, force_not_null (label))", "5,,5\n");
    try check(equal(tagOf(bytes) orelse "", "COPY 1"));
    _ = try a.query("SELECT label IS NULL, label FROM t WHERE id = 5");
    try check(!a.session.result.row(0)[0].boolean and a.session.result.row(0)[1].text.slice().len == 0);
    bytes = try copyIn(a, "COPY t FROM STDIN (format csv, force_null (label))", "6,\"\",6\n");
    _ = try a.query("SELECT label IS NULL FROM t WHERE id = 6");
    try check(a.session.result.row(0)[0].boolean);
    try expectError(try a.query("COPY t (id) FROM STDIN (format csv, force_null (label))"), "42P10", "FORCE_NULL column \"label\" not referenced by COPY", null);
    bytes = try copyIn(a, "COPY t FROM STDIN WHERE n > 100", "7\ta\t1\n8\tb\t200\n");
    try check(equal(tagOf(bytes) orelse "", "COPY 1"));
    try check(try a.count("t") == 6);
    // FREEZE: only after CREATE or TRUNCATE in the subtransaction.
    try expectError(try copyIn(a, "COPY t FROM STDIN (freeze)", "9\ta\t1\n"), "55000", "cannot perform COPY FREEZE because the table was not created or truncated in the current subtransaction", null);
    _ = try a.query("BEGIN");
    _ = try a.query("TRUNCATE t");
    try check(equal(tagOf(try copyIn(a, "COPY t FROM STDIN (freeze)", "9\ta\t1\n")) orelse "", "COPY 1"));
    _ = try a.query("COMMIT");
    try check(try a.count("t") == 1);
    // Views: COPY TO and COPY FROM without INSTEAD OF triggers.
    _ = try a.query("CREATE VIEW v AS SELECT id FROM t");
    bytes = try a.query("COPY v TO STDOUT");
    try expectError(bytes, "42809", "cannot copy from view \"v\"", null);
    try check(equal(errorField(bytes, 'H') orelse "", "Try the COPY (SELECT ...) TO variant."));
    try expectError(try copyIn(a, "COPY v FROM STDIN", "1\n"), "42809", "cannot copy to view \"v\"", null);
    // CREATE TABLE ... AS VALUES and psql's catalog helpers.
    _ = try a.query("CREATE TABLE c (x, y) AS VALUES (1, 'a'), (2, 'b')");
    try check(try a.count("c") == 2);
    bytes = try a.query("SELECT pg_size_pretty(10240::bigint), pg_char_to_encoding('latin1'), pg_char_to_encoding('none')");
    try check(sqlstate(bytes) == null);
    var row = a.session.result.row(0);
    try check(equal(row[0].text.slice(), "10 kB") and row[1].integer == 8 and row[2].integer == -1);
    bytes = try a.query("SELECT pg_notification_queue_usage(), pg_table_size('t'::regclass), pg_size_pretty(0::bigint)");
    try check(sqlstate(bytes) == null);
    row = a.session.result.row(0);
    // One stored row: one 8192-byte block, and one of the TOAST index a text
    // column brings; a view has no storage.
    try check(row[0].float8 == 0 and row[1].integer == 16384 and equal(row[2].text.slice(), "0 bytes"));
    bytes = try a.query("SELECT pg_relation_size('v'::regclass), pg_relation_size(0) IS NULL, pg_total_relation_size('c'::regclass)");
    try check(sqlstate(bytes) == null);
    row = a.session.result.row(0);
    try check(row[0].integer == 0 and row[1].boolean and row[2].integer == 16384);
    bytes = try a.query("SELECT pg_opfamily_is_visible(f.oid), pg_opfamily_is_visible(0) IS NULL, pg_collation_is_visible(100) FROM pg_opfamily f LIMIT 1");
    try check(sqlstate(bytes) == null);
    row = a.session.result.row(0);
    try check(row[0].boolean and row[1].boolean and row[2].boolean);
    try quiet(store);
}

/// Sends extended-protocol frames whole (a handler stops after an error
/// and leaves the rest), returning the first error's SQLSTATE.
fn extended(client: *Client, bytes: []const u8, state: *[5]u8) !bool {
    var at: usize = 0;
    var failed = false;
    while (at < bytes.len) {
        const reply = try client.handle(bytes[at..]);
        try check(!reply.blocked and reply.consumed != 0);
        if (!failed) if (sqlstate(output[0..reply.written])) |code| {
            @memcpy(state, code[0..5]);
            failed = true;
        };
        at += reply.consumed;
    }
    return failed;
}

/// A RowDescription body parses to exactly its length.
fn wellFormedRowDescription(body: []const u8) !void {
    try check(body.len >= 2);
    const fields = (@as(usize, body[0]) << 8) | body[1];
    var at: usize = 2;
    for (0..fields) |_| {
        const end = std.mem.indexOfScalarPos(u8, body, at, 0) orelse return error.CopyContractFailed;
        at = end + 1 + 18;
    }
    try check(at == body.len);
}

/// psql_pipeline: a Bind that fails (wrong parameter count), Sync, then
/// the same statement bound right: one error, then a clean result.
fn pipelineAfterFailedBind() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Client = undefined; }.static_fixture;
    a.* = .{ .connection = .{ .store = store, .id = 1 } };
    try a.startup();
    var buffer: [512]u8 = undefined;
    var used: usize = 0;
    used += frame(buffer[used..], 'P', "\x00SELECT $1\x00\x00\x00").len;
    used += frame(buffer[used..], 'B', "\x00\x00\x00\x00\x00\x00\x00\x00").len;
    used += frame(buffer[used..], 'D', "P\x00").len;
    used += frame(buffer[used..], 'E', "\x00\x00\x00\x00\x00").len;
    used += frame(buffer[used..], 'S', "").len;
    used += frame(buffer[used..], 'P', "\x00SELECT $1\x00\x00\x00").len;
    used += frame(buffer[used..], 'B', "\x00\x00\x00\x00\x00\x01\x00\x00\x00\x011\x00\x00").len;
    used += frame(buffer[used..], 'D', "P\x00").len;
    used += frame(buffer[used..], 'E', "\x00\x00\x00\x00\x00").len;
    used += frame(buffer[used..], 'S', "").len;
    var at: usize = 0;
    var errors: usize = 0;
    var rows: usize = 0;
    var descriptions: usize = 0;
    while (at < used) {
        const reply = try a.handle(buffer[at..used]);
        try check(reply.consumed != 0);
        var frames: Frames = .{ .bytes = output[0..reply.written] };
        while (try frames.next()) |f| switch (f.tag) {
            'E' => errors += 1,
            'T' => {
                try wellFormedRowDescription(f.body);
                descriptions += 1;
            },
            'D' => {
                try check(descriptions == 1);
                rows += 1;
            },
            else => {},
        };
        at += reply.consumed;
    }
    try check(errors == 1 and descriptions == 1 and rows == 1);
}

const PipelineOutcome = struct { errors: usize = 0, notices: usize = 0, message: [128]u8 = undefined, message_len: usize = 0, rows: usize = 0 };

/// Each statement as psql's \bind \sendpipeline (Parse, Bind, Describe
/// portal, Execute), then one Sync.
fn pipeline(a: *Client, statements: []const []const u8) !PipelineOutcome {
    var buffer: [2048]u8 = undefined;
    var used: usize = 0;
    for (statements) |statement| {
        var body: [256]u8 = undefined;
        body[0] = 0;
        @memcpy(body[1..][0..statement.len], statement);
        @memcpy(body[1 + statement.len ..][0..3], "\x00\x00\x00");
        used += frame(buffer[used..], 'P', body[0 .. statement.len + 4]).len;
        used += frame(buffer[used..], 'B', "\x00\x00\x00\x00\x00\x00\x00\x00").len;
        used += frame(buffer[used..], 'D', "P\x00").len;
        used += frame(buffer[used..], 'E', "\x00\x00\x00\x00\x00").len;
    }
    used += frame(buffer[used..], 'S', "").len;
    var out: PipelineOutcome = .{};
    var at: usize = 0;
    while (at < used) {
        const reply = try a.handle(buffer[at..used]);
        try check(reply.consumed != 0);
        const bytes = output[0..reply.written];
        var frames: Frames = .{ .bytes = bytes };
        while (try frames.next()) |f| switch (f.tag) {
            'E' => {
                if (out.errors == 0) if (errorField(bytes, 'M')) |text| {
                    out.message_len = @min(text.len, out.message.len);
                    @memcpy(out.message[0..out.message_len], text[0..out.message_len]);
                };
                out.errors += 1;
            },
            'N' => out.notices += 1,
            'D' => out.rows += 1,
            else => {},
        };
        at += reply.consumed;
    }
    return out;
}

/// psql_pipeline's transaction-block rules: the first statement of a
/// pipeline runs outside a block, later ones inside (XACT_FLAGS_PIPELINING).
fn pipelineBlocks() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Client = undefined; }.static_fixture;
    a.* = .{ .connection = .{ .store = store, .id = 1 } };
    try a.startup();
    _ = try a.query("CREATE TABLE pp (x INTEGER)");
    var got = try pipeline(a, &.{ "LOCK pp", "SELECT 2" });
    try check(got.errors == 1 and equal(got.message[0..got.message_len], "LOCK TABLE can only be used in transaction blocks"));
    got = try pipeline(a, &.{ "SELECT 1", "LOCK pp", "SELECT 2" });
    try check(got.errors == 0 and got.rows == 2);
    got = try pipeline(a, &.{"VACUUM pp"});
    try check(got.errors == 0);
    got = try pipeline(a, &.{ "SELECT 1", "VACUUM pp" });
    try check(got.errors == 1 and equal(got.message[0..got.message_len], "VACUUM cannot run inside a transaction block"));
    got = try pipeline(a, &.{ "SET LOCAL statement_timeout='1h'", "SHOW statement_timeout" });
    try check(got.errors == 0 and got.notices == 1 and got.rows == 1);
    got = try pipeline(a, &.{ "SHOW statement_timeout", "SET LOCAL statement_timeout='2h'", "SHOW statement_timeout" });
    try check(got.errors == 0 and got.notices == 0 and got.rows == 2);
    try quiet(store);
}

/// COPY FROM ... ENCODING: LATIN1 bytes become UTF-8; invalid EUC_JP is
/// 22021 with the line's CONTEXT.
fn copyEncodings() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Client = undefined; }.static_fixture;
    a.* = .{ .connection = .{ .store = store, .id = 1 } };
    try a.startup();
    _ = try a.query("CREATE TABLE enc (t TEXT)");
    var bytes = try copyIn(a, "COPY enc FROM STDIN (ENCODING 'LATIN1')", "caf\xe9\n");
    try check(equal(tagOf(bytes) orelse "", "COPY 1"));
    _ = try a.query("SELECT t FROM enc");
    try check(equal(a.session.result.row(0)[0].text.slice(), "caf\xc3\xa9"));
    bytes = try copyIn(a, "COPY enc FROM STDIN (FORMAT csv, ENCODING 'EUC_JP')", "\xe3\x81\x82\n");
    try expectError(bytes, "22021", "invalid byte sequence for encoding \"EUC_JP\": 0xe3 0x81", "COPY enc, line 1");
    bytes = try copyIn(a, "COPY enc FROM STDIN (ENCODING 'EUC_JP')", "abc\n");
    try check(equal(tagOf(bytes) orelse "", "COPY 1"));
    try check(try a.count("enc") == 2);
    // A partitioned target without a partition for the row (23514).
    _ = try a.query("CREATE TABLE pt (a INTEGER, b TEXT) PARTITION BY LIST (a)");
    _ = try a.query("CREATE TABLE pt1 PARTITION OF pt FOR VALUES IN (1)");
    bytes = try copyIn(a, "COPY pt FROM STDIN", "1\tx\n2\ty\n");
    try expectError(bytes, "23514", "no partition of relation \"pt\" found for row", "COPY pt, line 2: \"2\ty\"");
    try check(equal(errorField(bytes, 'D') orelse "", "Partition key of the failing row contains (a) = (2)."));
    try quiet(store);
}

/// The first `tag` frame's body in a response.
fn bodyOf(bytes: []const u8, tag: u8) []const u8 {
    var frames: Frames = .{ .bytes = bytes };
    while (frames.next() catch return "") |f| if (f.tag == tag) return f.body;
    return "";
}

/// The first row's first field.
fn fieldOf(bytes: []const u8) []const u8 {
    const body = bodyOf(bytes, 'D');
    return if (body.len < 6) "" else body[6..][0..read32(body[2..6])];
}

/// client_encoding: query text, parameters, names, values, messages and
/// COPY data convert from and to the client's encoding (copyencoding.sql,
/// pg_client_to_server / pg_server_to_client).
fn clientEncodings() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Client = undefined; }.static_fixture;
    a.* = .{ .connection = .{ .store = store, .id = 1 } };
    try a.startup();
    _ = try a.query("CREATE TABLE ce (t TEXT)");
    var bytes = try a.query("SET client_encoding TO LATIN1");
    try check(equal(tagOf(bytes) orelse "", "SET") and equal(bodyOf(bytes, 'S'), "client_encoding\x00LATIN1\x00"));
    bytes = try a.query("SHOW client_encoding");
    try check(equal(fieldOf(bytes), "LATIN1"));
    // The query's text, a column's name and a value.
    bytes = try a.query("SELECT 'caf\xe9' AS \"\xe9t\xe9\"");
    try check(equal(a.session.result.row(0)[0].text.slice(), "caf\xc3\xa9"));
    try check(equal(bodyOf(bytes, 'T')[2..6], "\xe9t\xe9\x00") and equal(fieldOf(bytes), "caf\xe9"));
    bytes = try a.query("SELECT length('\xc3\xa9')");
    try check(equal(fieldOf(bytes), "2"));
    // Messages: the names in them; a character LATIN1 lacks is `?`.
    bytes = try a.query("SELECT \"n\xe9\"");
    try check(equal(errorField(bytes, 'M') orelse "", "column \"n\xe9\" does not exist") and equal(errorField(bytes, 'P') orelse "", "8"));
    bytes = try a.query("SELECT chr(8364)");
    try check(equal(sqlstate(bytes) orelse "", "22P05"));
    try check(equal(errorField(bytes, 'M') orelse "", "character with byte sequence 0xe2 0x82 0xac in encoding \"UTF8\" has no equivalent in encoding \"LATIN1\""));
    bytes = try a.query("SELECT (chr(8364) || chr(233))::int");
    try check(equal(errorField(bytes, 'M') orelse "", "invalid input syntax for type integer: \"?\xe9\""));
    // COPY without ENCODING reads and writes the client's encoding.
    bytes = try copyIn(a, "COPY ce FROM STDIN (FORMAT csv)", "caf\xe9\n\xe3\x81\x82\n");
    try check(equal(tagOf(bytes) orelse "", "COPY 2"));
    var out: [256]u8 = undefined;
    try check(equal(try copyOut(try a.query("COPY ce TO STDOUT"), &out), "caf\xe9\n\xe3\x81\x82\n"));
    try check(equal(try copyOut(try a.query("COPY ce TO STDOUT (ENCODING 'UTF8')"), &out), "caf\xc3\xa9\n\xc3\xa3\xc2\x81\xc2\x82\n"));
    bytes = try copyIn(a, "COPY ce FROM STDIN (ENCODING 'UTF8')", "\xc3\xbc\n");
    try check(equal(tagOf(bytes) orelse "", "COPY 1"));
    // Extended protocol: a statement's text and a text parameter.
    var packet: [512]u8 = undefined;
    const parse_body = "s\xe9\x00SELECT $1 || '\xe9'\x00\x00\x01\x00\x00\x00\x19";
    var reply = try a.handle(frame(&packet, 'P', parse_body));
    try check(output[0] == '1' and reply.written == 5);
    reply = try a.handle(frame(&packet, 'B', "\x00s\xe9\x00\x00\x00\x00\x01\x00\x00\x00\x02\xfcx\x00\x01\x00\x01"));
    try check(output[0] == '2' and reply.written == 5);
    reply = try a.handle(frame(&packet, 'E', "\x00\x00\x00\x00\x00"));
    try check(equal(fieldOf(output[0..reply.written]), "\xfcx\xe9"));
    reply = try a.handle(frame(&packet, 'S', ""));
    try check(readyStatus(output[0..reply.written]).? == 'I');
    // A SET inside a Query changes the output after it, not the text read.
    bytes = try a.script("SET client_encoding TO UTF8; SELECT 'x\xe9'");
    try check(equal(fieldOf(bytes), "x\xc3\xa9"));
    bytes = try a.query("SELECT '\xe9'");
    try check(equal(sqlstate(bytes) orelse "", "22021"));
    // EUC_JP: two and three byte characters, and invalid input.
    _ = try a.query("SET client_encoding TO EUC_JP");
    bytes = try copyIn(a, "COPY ce FROM STDIN (FORMAT csv)", "\xe3\x81\x82\n");
    try expectError(bytes, "22021", "invalid byte sequence for encoding \"EUC_JP\": 0xe3 0x81", "COPY ce, line 1");
    bytes = try a.query("SELECT chr(12354) || '\xa4\xa2' || chr(233)");
    try check(equal(fieldOf(bytes), "\xa4\xa2\xa4\xa2\x8f\xab\xb1"));
    try check(equal(a.session.result.row(0)[0].text.slice(), "\xe3\x81\x82\xe3\x81\x82\xc3\xa9"));
    bytes = try a.query("SELECT '\xa4'");
    try expectError(bytes, "22021", "invalid byte sequence for encoding \"EUC_JP\": 0xa4 0x27", "");
    // A rolled back SET takes the conversion with it.
    _ = try a.query("BEGIN");
    _ = try a.query("SET client_encoding TO LATIN1");
    _ = try a.query("ROLLBACK");
    bytes = try a.query("SELECT chr(12354)");
    try check(equal(fieldOf(bytes), "\xa4\xa2"));
    bytes = try a.query("RESET client_encoding");
    try check(equal(bodyOf(bytes, 'S'), "client_encoding\x00UTF8\x00"));
    bytes = try a.query("SELECT t FROM ce LIMIT 1");
    try check(equal(fieldOf(bytes), "caf\xc3\xa9"));
    try quiet(store);
}

/// pg_prepared_statements lists PREPAREd and named protocol statements
/// (one namespace); Close and DEALLOCATE remove them.
fn preparedStatements() !void {
    const store = &struct { var static_fixture: Store = undefined; }.static_fixture;
    store.* = .{};
    const a = &struct { var static_fixture: Client = undefined; }.static_fixture;
    a.* = .{ .connection = .{ .store = store, .id = 1 } };
    try a.startup();
    var bytes = try a.query("SELECT count(*) FROM pg_prepared_statements");
    try check(sqlstate(bytes) == null and a.session.result.row(0)[0].integer == 0);
    _ = try a.query("PREPARE q1(int) AS SELECT $1 + 1 AS a, 'x'::text AS b;");
    bytes = try a.query("SELECT name, statement, from_sql FROM pg_prepared_statements");
    try check(sqlstate(bytes) == null and a.session.result.row_count == 1);
    var row = a.session.result.row(0);
    try check(equal(row[0].text.slice(), "q1") and equal(row[1].text.slice(), "PREPARE q1(int) AS SELECT $1 + 1 AS a, 'x'::text AS b;") and row[2].boolean);
    bytes = try a.query("SELECT parameter_types::text, result_types::text FROM pg_prepared_statements");
    try check(sqlstate(bytes) == null);
    row = a.session.result.row(0);
    try check(equal(row[0].text.slice(), "{integer}") and equal(row[1].text.slice(), "{integer,text}"));
    // \gdesc of EXECUTE: Describe gives the prepared statement's columns.
    var buffer: [256]u8 = undefined;
    var state: [5]u8 = undefined;
    var used: usize = 0;
    used += frame(buffer[used..], 'P', "\x00EXECUTE q1(1)\x00\x00\x00").len;
    used += frame(buffer[used..], 'D', "S\x00").len;
    used += frame(buffer[used..], 'S', "").len;
    var described: ?u16 = null;
    var at: usize = 0;
    while (at < used) {
        const reply = try a.handle(buffer[at..used]);
        var frames: Frames = .{ .bytes = output[0..reply.written] };
        while (try frames.next()) |f| if (f.tag == 'T') {
            described = (@as(u16, f.body[0]) << 8) | f.body[1];
        };
        try check(sqlstate(output[0..reply.written]) == null);
        at += reply.consumed;
    }
    try check(described != null and described.? == 2);
    // A named Parse joins the list; the unnamed one does not.
    used = 0;
    used += frame(buffer[used..], 'P', "stmt1\x00SELECT 2\x00\x00\x00").len;
    used += frame(buffer[used..], 'P', "\x00SELECT 3\x00\x00\x00").len;
    used += frame(buffer[used..], 'S', "").len;
    try check(!try extended(a, buffer[0..used], &state));
    bytes = try a.query("SELECT name, statement, from_sql FROM pg_prepared_statements ORDER BY name");
    try check(a.session.result.row_count == 2);
    row = a.session.result.row(1);
    try check(equal(row[0].text.slice(), "stmt1") and equal(row[1].text.slice(), "SELECT 2") and !row[2].boolean);
    // EXECUTE runs a protocol statement; PREPARE of its name is 42P05,
    // and so is a Parse of a PREPAREd name.
    bytes = try a.query("EXECUTE stmt1");
    try check(sqlstate(bytes) == null and a.session.result.row(0)[0].integer == 2);
    try check(equal(sqlstate(try a.query("PREPARE stmt1 AS SELECT 1")) orelse "", "42P05"));
    used = frame(&buffer, 'P', "q1\x00SELECT 4\x00\x00\x00").len;
    used += frame(buffer[used..], 'S', "").len;
    try check(try extended(a, buffer[0..used], &state) and equal(&state, "42P05"));
    used = frame(&buffer, 'C', "Sstmt1\x00").len;
    used += frame(buffer[used..], 'S', "").len;
    try check(!try extended(a, buffer[0..used], &state));
    try check(sqlstate(try a.query("DEALLOCATE q1")) == null);
    _ = try a.query("SELECT count(*) FROM pg_prepared_statements");
    try check(a.session.result.row(0)[0].integer == 0);
    try quiet(store);
    try sequenceDescribe(a);
}

/// The three catalog queries psql 18 sends for \d of a sequence (the
/// table-info one split for this contract's 4-column projection limit).
fn sequenceDescribe(a: *Client) !void {
    _ = try a.query("create table psql_serial_tab (id serial)");
    _ = try a.query("CREATE SEQUENCE sequence_test4");
    const qs = [_][]const u8{
        "SELECT c.oid, n.nspname, c.relname FROM pg_catalog.pg_class c\n     LEFT JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace\nWHERE c.relname OPERATOR(pg_catalog.~) '^(psql_serial_tab_id_seq)$' COLLATE pg_catalog.default\n  AND pg_catalog.pg_table_is_visible(c.oid)\nORDER BY 2, 3;",
        "SELECT c.relchecks, c.relkind, c.relhasindex, c.relhasrules FROM pg_catalog.pg_class c\n LEFT JOIN pg_catalog.pg_class tc ON (c.reltoastrelid = tc.oid)\nLEFT JOIN pg_catalog.pg_am am ON (c.relam = am.oid)\nWHERE c.oid = 'psql_serial_tab_id_seq'::regclass;",
        "SELECT c.relhastriggers, c.relrowsecurity, c.relforcerowsecurity, false AS relhasoids FROM pg_catalog.pg_class c WHERE c.oid = 'psql_serial_tab_id_seq'::regclass",
        "SELECT c.relispartition, '', c.reltablespace, CASE WHEN c.reloftype = 0 THEN '' ELSE c.reloftype::pg_catalog.regtype::pg_catalog.text END FROM pg_catalog.pg_class c WHERE c.oid = 'psql_serial_tab_id_seq'::regclass",
        "SELECT c.relpersistence, c.relreplident, am.amname FROM pg_catalog.pg_class c LEFT JOIN pg_catalog.pg_am am ON (c.relam = am.oid) WHERE c.oid = 'psql_serial_tab_id_seq'::regclass",
        "SELECT pg_catalog.format_type(seqtypid, NULL) AS \"Type\", seqstart AS \"Start\", seqmin AS \"Minimum\", seqmax AS \"Maximum\" FROM pg_catalog.pg_sequence WHERE seqrelid = 'psql_serial_tab_id_seq'::regclass",
        "SELECT seqincrement AS \"Increment\", CASE WHEN seqcycle THEN 'yes' ELSE 'no' END AS \"Cycles?\", seqcache AS \"Cache\" FROM pg_catalog.pg_sequence WHERE seqrelid = 'psql_serial_tab_id_seq'::regclass",
        "SELECT pg_catalog.quote_ident(nspname) || '.' ||\n   pg_catalog.quote_ident(relname) || '.' ||\n   pg_catalog.quote_ident(attname),\n   d.deptype\nFROM pg_catalog.pg_class c\nINNER JOIN pg_catalog.pg_depend d ON c.oid=d.refobjid\nINNER JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace\nINNER JOIN pg_catalog.pg_attribute a ON (\n a.attrelid=c.oid AND\n a.attnum=d.refobjsubid)\nWHERE d.classid='pg_catalog.pg_class'::pg_catalog.regclass\n AND d.refclassid='pg_catalog.pg_class'::pg_catalog.regclass\n AND d.objid='psql_serial_tab_id_seq'::regclass\n AND d.deptype IN ('a', 'i')",
        "SELECT pg_catalog.format_type(seqtypid, NULL) FROM pg_catalog.pg_sequence WHERE seqrelid = 'sequence_test4'::regclass",
    };
    _ = try a.query("SELECT 'psql_serial_tab_id_seq'::regclass::oid");
    const oid = a.session.result.row(0)[0].integer;
    var qb: [512]u8 = undefined;
    // psql's quoted-literal OIDs.
    var bytes = try a.query(try std.fmt.bufPrint(&qb, "SELECT pg_catalog.format_type(seqtypid, NULL) FROM pg_catalog.pg_sequence WHERE seqrelid = '{d}';", .{oid}));
    try check(sqlstate(bytes) == null and a.session.result.row_count == 1 and equal(a.session.result.row(0)[0].text.slice(), "integer"));
    bytes = try a.query(try std.fmt.bufPrint(&qb, "SELECT d.deptype FROM pg_catalog.pg_depend d WHERE d.classid='pg_catalog.pg_class'::pg_catalog.regclass AND d.objid='{d}' AND d.deptype IN ('a', 'i')", .{oid}));
    try check(sqlstate(bytes) == null and a.session.result.row_count == 1);
    for (qs) |q| {
        bytes = try a.query(q);
        try check(sqlstate(bytes) == null and a.session.result.row_count == 1);
    }
}

/// COPY FROM into a table slot past 255 (temporary tables take the last
/// slots): the open COPY keeps its target's whole slot index.
const WideRaw = sql.Database(.{ .tables = 300, .columns = 2, .rows_per_table = 4, .text_bytes = 16, .transactions = 2 });
const WideStore = stores.Store(WideRaw);
const WideSession = pg.Session(WideStore.Connection);
var wide_output: [WideSession.responseCapacity()]u8 = undefined;

fn wideSlots() !void {
    const store = &struct { var static_fixture: WideStore = undefined; }.static_fixture;
    store.* = .{};
    const session = &struct { var static_fixture: WideSession = undefined; }.static_fixture;
    session.* = .{};
    const connection = &struct { var static_fixture: WideStore.Connection = undefined; }.static_fixture;
    connection.* = .{ .store = store, .id = 1 };
    const send = struct {
        fn call(s: *WideSession, c: *WideStore.Connection, bytes: []const u8) ![]const u8 {
            const reply = try s.handle(c, bytes, &wide_output);
            try check(!reply.blocked and reply.consumed == bytes.len);
            return wide_output[0..reply.written];
        }
    }.call;
    var p: [64]u8 = undefined;
    var at: usize = 4;
    put32(p[at..][0..4], 196608);
    at += 4;
    for ([_][]const u8{ "user", "ramsql" }) |item| {
        @memcpy(p[at..][0..item.len], item);
        at += item.len;
        p[at] = 0;
        at += 1;
    }
    p[at] = 0;
    at += 1;
    put32(p[0..4], @intCast(at));
    _ = try send(session, connection, p[0..at]);
    _ = try send(session, connection, frame(&message, 'Q', "CREATE TEMP TABLE w (id INTEGER, label TEXT)\x00"));
    const slot = for (&store.database.tables, 0..) |*table, index| {
        if (table.live and equal(table.name.slice(), "w")) break index;
    } else return error.CopyContractFailed;
    try check(slot > 255);
    _ = try send(session, connection, frame(&message, 'Q', "COPY w FROM STDIN\x00"));
    _ = try send(session, connection, frame(&message, 'd', "1\tone\n2\ttwo\n"));
    const bytes = try send(session, connection, frame(&message, 'c', ""));
    if (tagOf(bytes) == null) std.debug.print("wide COPY: {s}\n", .{errorField(bytes, 'M') orelse "?"});
    try check(equal(tagOf(bytes) orelse "", "COPY 2") and readyStatus(bytes).? == 'I');
    _ = try send(session, connection, frame(&message, 'Q', "SELECT count(*) FROM w\x00"));
    try check(session.result.row(0)[0].integer == 2);
}

pub fn main(init: std.process.Init) !void {
    try formats();
    try protocol();
    try files();
    try progress();
    try fileNotices();
    try copyFramesStartClean();
    try wideSlots();
    try postgresSemantics();
    try preparedStatements();
    try pipelineAfterFailedBind();
    try pipelineBlocks();
    try copyEncodings();
    try clientEncodings();
    var report: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(&report, "{{\"suite\":\"pg-copy\",\"pass\":true,\"assertions\":{d},\"session_bytes\":{d}}}\n", .{ assertions, @sizeOf(Session) });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}
