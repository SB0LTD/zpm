//! Client introspection and deparse contract (B11 wave 6, catalog lane).
//!
//! Part 1 runs the scripts of tests/sql_conformance/introspection/ through
//! the PostgreSQL wire session over a store connection, one simple Query per
//! statement, continuing after errors, and compares every response with the
//! native PostgreSQL 18.7 recording in test_sql_introspection_cases.sig
//! (tools/capture_sql_introspection.py): message order, RowDescription
//! name/type/typlen/typmod, command tags, SQLSTATEs, ReadyForQuery status and
//! DataRow text with NULLs. Rows are compared in order when the statement has
//! ORDER BY (and is not marked unordered). Every script starts on a fresh
//! store with the shared schema; `{{oid:schema.relation}}` placeholders in a
//! statement become that relation's OID, and user OIDs in DataRow cells
//! become `<kind:name>` on both sides.
//!
//! The scripts are the deparse functions (pg_get_viewdef, pg_get_constraintdef,
//! pg_get_indexdef, pg_get_triggerdef, pg_get_functiondef, pg_get_expr,
//! pg_get_ruledef, pg_get_serial_sequence), the index catalogs (pg_index
//! vectors, constraint indexes in pg_class), and the exact catalog queries of
//! psql 18.7, pgJDBC 42.7.4, Npgsql 8.0.5, SQLAlchemy 2.0.36 and Django 5.1.4
//! with psycopg 3.2.3 (each script names its source).
//!
//! Part 2 checks what the recording cannot: a replica built from the change
//! records of each script answers the deparse and index probes like the
//! primary (same OIDs, same text, MATCH FULL included), and the capacity
//! bounds: definitions wider than a text cell use the statement's value
//! region, a session result keeps at most DB.Result.inline_value_bytes of
//! wide values (54000 beyond, never truncated text).
const std = @import("std");
const sql = @import("sql");
const pg = @import("postgres");
const cases = @import("test_sql_introspection_cases.sig");

const DB = sql.Database(.{ .tables = 48, .columns = 24, .projection_columns = 96, .rows_per_table = 64, .name_bytes = 63, .text_bytes = 256,
    .nulls_first_ascending = false, .integer_bits = 32, .expr_nodes = 4096, .work_rows = 4096, .result_rows = 1024,
    .relations = 16, .subqueries = 32, .ctes = 8, .schemas = 8, .transactions = 4, .predicates = 64, .table_indexes = 8, .table_constraints = 16,
    .routines = 32, .triggers = 16, .rules = 8, .catalog_objects = 128, .cursors = 8, .cursor_rows = 128 });
const Store = @import("db_store").Store(DB);
const Session = pg.Session(Store.Connection);

var store: Store = .{};
var conn: Store.Connection = undefined;
var wire: Session = .{};
var output: [Session.responseCapacity()]u8 = undefined;
var packet: [65536]u8 = undefined;
var raw_head: [8192]u8 = undefined;
var head: [8192]u8 = undefined;
var head_len: usize = 0;
var rows_text: [1 << 20]u8 = undefined;
var row_ends: [4096]usize = undefined;
var row_count: usize = 0;
var used_rows: [4096]bool = undefined;
var assertions: usize = 0;
var failures: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("introspection contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.IntrospectionContractFailed;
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

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn startup() !void {
    var at: usize = 4;
    put32(packet[at..], 196608);
    at += 4;
    for ([_][]const u8{ "user", "ramsql", "database", cases.database, "client_encoding", "UTF8", "TimeZone", "UTC" }) |item| {
        @memcpy(packet[at..][0..item.len], item);
        at += item.len;
        packet[at] = 0;
        at += 1;
    }
    packet[at] = 0;
    at += 1;
    put32(packet[0..4], @intCast(at));
    const reply = try wire.handle(&conn, packet[0..at], &output);
    if (reply.consumed != at or !wire.startup or reply.close) return error.StartupFailed;
}

fn query(source: []const u8) ![]const u8 {
    if (source.len + 6 > packet.len) return error.StatementTooLong;
    packet[0] = 'Q';
    @memcpy(packet[5..][0..source.len], source);
    packet[5 + source.len] = 0;
    const length = 4 + source.len + 1;
    put32(packet[1..5], @intCast(length));
    const reply = try wire.handle(&conn, packet[0 .. 1 + length], &output);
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

// ---- user OIDs ---------------------------------------------------------------

const max_oids = 256;
var oid_values: [max_oids]u32 = undefined;
var oid_names: [max_oids][96]u8 = undefined;
var oid_name_lens: [max_oids]usize = undefined;
var oid_count: usize = 0;

fn oidName(value: u32) ?[]const u8 {
    for (oid_values[0..oid_count], 0..) |candidate, index| {
        if (candidate == value) return oid_names[index][0..oid_name_lens[index]];
    }
    return null;
}

/// The OID map query's rows (oid|kind:name) through the same session.
fn loadOids() !void {
    oid_count = 0;
    const bytes = try query(cases.oid_map);
    var at: usize = 0;
    while (try nextFrame(bytes, &at)) |frame| {
        if (frame.kind == 'E') return error.OidMapFailed;
        if (frame.kind != 'D') continue;
        const body = frame.body;
        if (body.len < 2 or be16(body[0..2]) != 2) return error.MalformedFrame;
        var offset: usize = 2;
        var cells: [2][]const u8 = undefined;
        for (&cells) |*cell| {
            const size: i32 = @bitCast(be32(body[offset..][0..4]));
            offset += 4;
            if (size < 0) return error.OidMapNull;
            cell.* = body[offset..][0..@intCast(size)];
            offset += @intCast(size);
        }
        if (oid_count == max_oids or cells[1].len > 96) return error.OidMapCapacity;
        oid_values[oid_count] = try std.fmt.parseInt(u32, cells[0], 10);
        @memcpy(oid_names[oid_count][0..cells[1].len], cells[1]);
        oid_name_lens[oid_count] = cells[1].len;
        oid_count += 1;
    }
}

var statement_text: [65536]u8 = undefined;

/// `{{oid:schema.relation}}` -> the relation's OID.
fn substitute(source: []const u8) ![]const u8 {
    var out: Out = .{ .buf = &statement_text };
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, source, at, "{{oid:")) |start| {
        try out.put(source[at..start]);
        const end = std.mem.indexOfPos(u8, source, start, "}}") orelse return error.BadPlaceholder;
        var key: [96]u8 = undefined;
        const wanted = try std.fmt.bufPrint(&key, "class:{s}", .{source[start + 6 .. end]});
        var found: ?u32 = null;
        for (oid_values[0..oid_count], 0..) |value, index| {
            if (same(oid_names[index][0..oid_name_lens[index]], wanted)) found = value;
        }
        try out.int(found orelse {
            std.debug.print("no OID for {s}\n", .{wanted});
            return error.MissingOid;
        });
        at = end + 2;
    }
    try out.put(source[at..]);
    return statement_text[0..out.len];
}

/// A DataRow cell as the recorder writes it: the oracle user is `ramsql`
/// already; runs of 5-10 digits that are user OIDs become `<kind:name>`.
fn cellText(rows: *Out, cell: []const u8) !void {
    var at: usize = 0;
    while (at < cell.len) {
        if (!std.ascii.isDigit(cell[at])) {
            try rows.esc(cell[at .. at + 1]);
            at += 1;
            continue;
        }
        var end = at;
        while (end < cell.len and std.ascii.isDigit(cell[end])) end += 1;
        const run = cell[at..end];
        const name = if (run.len >= 5 and run.len <= 10) if (std.fmt.parseInt(u32, run, 10)) |value| oidName(value) else |_| null else null;
        if (name) |text| {
            try rows.byte('<');
            try rows.esc(text);
            try rows.byte('>');
        } else try rows.esc(run);
        at = end;
    }
}

/// Runs one statement and leaves its canonical head and rows in the buffers
/// (the canonical form of tests/sql_conformance/feature_probes.py).
fn execute(source: []const u8) !void {
    const bytes = try query(try substitute(source));
    var raw: Out = .{ .buf = &raw_head };
    var rows: Out = .{ .buf = &rows_text };
    row_count = 0;
    var status: u8 = 0;
    var at: usize = 0;
    var mark_head: usize = 0;
    var mark_rows: usize = 0;
    while (try nextFrame(bytes, &at)) |frame| {
        const body = frame.body;
        if (frame.kind == 'E') {
            raw.len = mark_head;
            row_count = mark_rows;
            rows.len = if (mark_rows == 0) 0 else row_ends[mark_rows - 1];
        }
        switch (frame.kind) {
            'T' => {
                if (raw.len != 0) try raw.byte(';');
                try raw.put("T:");
                if (body.len < 2) return error.MalformedFrame;
                var offset: usize = 2;
                for (0..be16(body[0..2])) |column| {
                    if (column != 0) try raw.byte(',');
                    const end = try zeroEnd(body, offset);
                    if (body.len - end < 19) return error.MalformedFrame;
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
                if (body.len < 2) return error.MalformedFrame;
                var offset: usize = 2;
                for (0..be16(body[0..2])) |cell| {
                    if (cell != 0) try rows.byte('|');
                    if (body.len - offset < 4) return error.MalformedFrame;
                    const size: i32 = @bitCast(be32(body[offset..][0..4]));
                    offset += 4;
                    if (size < 0) {
                        try rows.put("\\N");
                    } else {
                        if (@as(usize, @intCast(size)) > body.len - offset) return error.MalformedFrame;
                        try cellText(&rows, body[offset..][0..@intCast(size)]);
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
            'E' => {
                if (raw.len != 0) try raw.byte(';');
                try raw.put("E:");
                var offset: usize = 0;
                while (offset < body.len and body[offset] != 0) {
                    const end = try zeroEnd(body, offset + 1);
                    if (body[offset] == 'C') try raw.put(body[offset + 1 .. end]);
                    offset = end + 1;
                }
            },
            'I' => {
                if (raw.len != 0) try raw.byte(';');
                try raw.byte('I');
            },
            'Z' => {
                if (body.len != 1) return error.MalformedFrame;
                if (raw.len != 0) try raw.byte(';');
                try raw.put("Z:");
                try raw.byte(body[0]);
                status = body[0];
            },
            'G', 'H', 'W' => return error.UnexpectedCopy,
            else => {},
        }
        if (frame.kind == 'C' or frame.kind == 'E' or frame.kind == 'I' or frame.kind == 'Z') {
            mark_head = raw.len;
            mark_rows = row_count;
        }
    }
    if (status == 0) return error.MissingReadyForQuery;
    @memcpy(head[0..raw.len], raw_head[0..raw.len]);
    head_len = raw.len;
}

fn row(index: usize) []const u8 {
    return rows_text[if (index == 0) 0 else row_ends[index - 1]..row_ends[index]];
}

fn rowsMatch(expected: []const []const u8, ordered: bool) bool {
    if (expected.len != row_count) return false;
    if (ordered) {
        for (expected, 0..) |wanted, index| {
            if (!same(wanted, row(index))) return false;
        }
        return true;
    }
    @memset(used_rows[0..row_count], false);
    outer: for (expected) |wanted| {
        for (0..row_count) |candidate| {
            if (!used_rows[candidate] and same(wanted, row(candidate))) {
                used_rows[candidate] = true;
                continue :outer;
            }
        }
        return false;
    }
    return true;
}

fn report(script: []const u8, statement: *const cases.Statement) void {
    std.debug.print("{s}: {s}\n  head {s}\n  want {s}\n", .{ script, statement.source, head[0..head_len], statement.head });
    var shown: usize = 0;
    for (0..row_count) |index| {
        var expected = false;
        for (statement.rows) |wanted| expected = expected or same(wanted, row(index));
        if (expected) continue;
        if (shown == 12) break;
        std.debug.print("  got  {s}\n", .{row(index)});
        shown += 1;
    }
    shown = 0;
    for (statement.rows) |wanted| {
        var found = false;
        for (0..row_count) |index| found = found or same(wanted, row(index));
        if (found) continue;
        if (shown == 12) break;
        std.debug.print("  want {s}\n", .{wanted});
        shown += 1;
    }
}

fn freshSession() !void {
    store = .{};
    conn = .{ .store = &store, .id = 1 };
    wire = .{};
    try startup();
    for (cases.schema) |source| {
        try execute(source);
        if (std.mem.indexOf(u8, head[0..head_len], "E:") != null) {
            std.debug.print("schema: {s}\n  {s}\n", .{ source, head[0..head_len] });
            failures += 1;
        }
    }
    try loadOids();
}

/// Part 1: every recorded statement on a fresh store per script. All
/// mismatches are listed before the contract fails.
fn recordedScripts() !usize {
    var statements: usize = 0;
    for (&cases.scripts) |*script| {
        try freshSession();
        for (script.statements) |*statement| {
            try execute(statement.source);
            const head_ok = same(head[0..head_len], statement.head);
            const rows_ok = rowsMatch(statement.rows, statement.ordered);
            assertions += 1;
            if (!head_ok or !rows_ok) {
                report(script.name, statement);
                failures += 1;
            }
            statements += 1;
            // DDL in a script can add objects later statements name.
            try loadOids();
        }
    }
    if (failures != 0) {
        std.debug.print("introspection: {d} of {d} statements differ from native PostgreSQL 18.7\n", .{ failures, statements });
        return error.IntrospectionContractFailed;
    }
    return statements;
}

// ---- Part 2: replay and capacity ----------------------------------------

var primary: DB = .{};
var replica: DB = .{};
var scratch: DB.ReplayScratch = .{};
var record: [65536]u8 = undefined;
var text_buffer: [1 << 16]u8 = undefined;
var primary_text: [1 << 16]u8 = undefined;
/// Results live in globals: DB.Result is megabytes (a stack local overflows).
var probe_result: DB.Result = .{};
var statement_result: DB.Result = .{};
var probe_values: [1 << 16]u8 = undefined;

fn render(result: *const DB.Result) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |index| {
        if (index != 0) {
            text_buffer[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                text_buffer[at] = '|';
                at += 1;
            }
            const cell = &result.rows[index].cells[column];
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
            if (text.len + 2 > text_buffer.len - at) return error.RenderCapacity;
            @memcpy(text_buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return text_buffer[0..at];
}

fn rowsOf(target: *DB, source: []const u8) ![]const u8 {
    target.execute(source, &probe_result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(&probe_result);
}

/// Autocommit on the primary; its change record goes to the replica.
fn durable(source: []const u8) !void {
    var used: usize = 0;
    primary.executeChanges(source, &statement_result, &record, &used, null, null) catch |err| {
        std.debug.print("replay source {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    if (used != 0) try replica.applyChangeRecord(record[0..used], &scratch);
}

/// What a client reads back through the deparse functions and the index
/// catalogs; OIDs are compared raw, so the replica must assign the same.
const replay_probes = [_][]const u8{
    "SELECT oid, relname, relkind, relnamespace, relpages FROM pg_class WHERE oid >= 16384 ORDER BY oid",
    "SELECT c.relname, pg_get_viewdef(c.oid), pg_get_viewdef(c.oid, true) FROM pg_class c WHERE c.relkind IN ('v', 'm') AND c.oid >= 16384 ORDER BY c.relname",
    "SELECT oid, conname, contype, conindid, confmatchtype, confupdtype, confdeltype, pg_get_constraintdef(oid), pg_get_constraintdef(oid, true) FROM pg_constraint WHERE oid >= 16384 ORDER BY conname",
    "SELECT conname, pg_get_expr(conbin, conrelid) FROM pg_constraint WHERE contype = 'c' AND conrelid >= 16384 ORDER BY conname",
    "SELECT indexrelid, indrelid, indnatts, indnkeyatts, indisunique, indisprimary, indkey::text, indclass::text, indcollation::text, indoption::text, pg_get_expr(indexprs, indrelid), pg_get_expr(indpred, indrelid, true), pg_get_indexdef(indexrelid), pg_get_indexdef(indexrelid, 1, true) FROM pg_index WHERE indrelid >= 16384 ORDER BY indexrelid",
    "SELECT schemaname, tablename, indexname, indexdef FROM pg_indexes WHERE schemaname IN ('public', 'app') ORDER BY indexname",
    "SELECT d.adrelid, d.adnum, pg_get_expr(d.adbin, d.adrelid), pg_get_expr(d.adbin, d.adrelid, true) FROM pg_attrdef d ORDER BY d.adrelid, d.adnum",
    "SELECT tgname, pg_get_triggerdef(oid), pg_get_triggerdef(oid, true) FROM pg_trigger ORDER BY tgname",
    "SELECT oid, proname, pg_get_function_arguments(oid), pg_get_function_result(oid), pg_get_functiondef(oid) FROM pg_proc WHERE oid >= 16384 ORDER BY oid",
    "SELECT rulename, ev_class, pg_get_ruledef(oid), pg_get_ruledef(oid, true) FROM pg_rewrite WHERE ev_class >= 16384 ORDER BY rulename",
    "SELECT schemaname, tablename, rulename, definition FROM pg_rules WHERE schemaname = 'public' ORDER BY rulename",
    "SELECT pg_get_serial_sequence('child', 'cid'), pg_get_serial_sequence('app.item', 'k')",
    "SELECT table_name, view_definition FROM information_schema.views WHERE table_schema = 'public' ORDER BY table_name",
    "SELECT constraint_name, check_clause FROM information_schema.check_constraints WHERE constraint_schema IN ('public', 'app') ORDER BY constraint_name",
    "SELECT constraint_name, match_option, update_rule, delete_rule FROM information_schema.referential_constraints ORDER BY constraint_name",
    "SELECT table_name, column_name, column_default, generation_expression FROM information_schema.columns WHERE table_schema IN ('public', 'app') ORDER BY table_name, ordinal_position",
};

fn sameState(script: []const u8) !void {
    for (replay_probes) |probe| {
        const left = try rowsOf(&primary, probe);
        @memcpy(primary_text[0..left.len], left);
        const right = try rowsOf(&replica, probe);
        const equal = same(primary_text[0..left.len], right);
        if (!equal) std.debug.print("replay {s}: {s}\n  primary {s}\n  replica {s}\n", .{ script, probe, primary_text[0..left.len], right });
        try check(equal);
    }
}

/// A recorded statement that natively committed on its own (autocommit,
/// no error): it is replayed on the primary, with its change record.
fn replayable(statement: *const cases.Statement) bool {
    const tail = ";Z:I";
    if (!std.mem.startsWith(u8, statement.head, "C:") or !std.mem.endsWith(u8, statement.head, tail)) return false;
    if (std.mem.indexOf(u8, statement.source, "{{") != null) return false;
    for ([_][]const u8{ "C:SET", "C:RESET", "C:BEGIN", "C:COMMIT", "C:ROLLBACK", "C:SELECT", "C:SHOW" }) |tag| {
        if (std.mem.startsWith(u8, statement.head, tag)) return false;
    }
    return true;
}

fn replayScripts() !usize {
    probe_result.bindValueMemory(&probe_values);
    var replayed: usize = 0;
    for (&cases.scripts) |*script| {
        primary = .{};
        replica = .{};
        for (cases.schema) |source| try durable(source);
        for (script.statements) |*statement| {
            if (!replayable(statement)) continue;
            try durable(statement.source);
            replayed += 1;
        }
        try sameState(script.name);
    }
    return replayed;
}

/// Wide definitions through the wire session: up to the session's bounded
/// wide-value memory they come back whole; beyond it the statement is
/// 54000 and the session goes on.
fn capacity() !void {
    try freshSession();
    try execute("CREATE TABLE wide_cap (first_rather_long_column_name_here integer, second_rather_long_column_name_here integer, third_rather_long_column_name_here text, fourth_rather_long_column_name_here text, fifth_rather_long_column_name_here text, sixth_rather_long_column_name_here text)");
    try execute("CREATE VIEW wide_cap_view AS SELECT * FROM wide_cap WHERE first_rather_long_column_name_here > 0");
    try execute("SELECT length(pg_get_viewdef('wide_cap_view'::regclass, true))");
    try check(same(head[0..head_len], "T:length/23/4/-1;C:SELECT 1;Z:I"));
    const one = std.fmt.parseInt(usize, rows_text[0..row_ends[0]], 10) catch return error.IntrospectionContractFailed;
    try check(one > 256);
    const fits = DB.Result.inline_value_bytes / one;
    try check(fits >= 1);
    var source: [160]u8 = undefined;
    try execute(try std.fmt.bufPrint(&source, "SELECT pg_get_viewdef('wide_cap_view'::regclass, true) FROM generate_series(1, {d})", .{fits}));
    try check(row_count == fits and row_ends[0] >= one);
    try execute(try std.fmt.bufPrint(&source, "SELECT pg_get_viewdef('wide_cap_view'::regclass, true) FROM generate_series(1, {d})", .{fits + 1}));
    try check(same(head[0..head_len], "E:54000;Z:I"));
    try execute("SELECT table_to_xmlschema('wide_cap', false, false, '') IS NOT NULL");
    try check(same(head[0..head_len], "T:?column?/16/1/-1;C:SELECT 1;Z:I"));
    try execute("SELECT 1");
    try check(same(head[0..head_len], "T:?column?/23/4/-1;C:SELECT 1;Z:I"));
}

pub fn main(init: std.process.Init) !void {
    const statements = try recordedScripts();
    const replayed = try replayScripts();
    try capacity();
    std.debug.print("introspection: {d} recorded statements, {d} replayed on a replica\n", .{ statements, replayed });
    var summary: [160]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&summary,
        "{{\"suite\":\"sql-introspection\",\"pass\":true,\"scripts\":{d},\"statements\":{d},\"assertions\":{d}}}\n",
        .{ cases.scripts.len, statements, assertions }));
}
