//! Index paths of the planner (B11 wave 6, planner lane).
//!
//! Every query and data-modifying statement runs on a database with the
//! indexes (`with`) and on one without them (`without`): both must return
//! the same rows in the same order and leave the same table contents, so an
//! index path never changes a result. Read statistics prove the index path
//! is taken (`index_scans`, `index_entries`). Expected values and SQLSTATEs
//! were checked against native PostgreSQL 18.7. Every committed change is
//! replayed into `replica`, which must answer like the primary.
//!
//! Covered:
//! - UPDATE ... WHERE and DELETE ... WHERE through ordered and hash indexes:
//!   equality, multi-column prefixes, ranges, BETWEEN, IN lists, IS NULL,
//!   UNIQUE point lookups, partial indexes whose predicate the WHERE
//!   implies, parameters, FROM / USING, RETURNING, triggers, concurrent
//!   writers (waits and re-checks) and inheritance members;
//! - ON CONFLICT arbiters through unique btree indexes.
const std = @import("std");
const sql = @import("sql");

fn profile() sql.Config {
    return .{ .tables = 8, .columns = 6, .rows_per_table = 400, .versions_per_table = 1600, .name_bytes = 32, .text_bytes = 128, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 6, .expr_nodes = 1024, .predicates = 16, .index_fanout = 8, .result_rows = 400, .work_rows = 800, .tx_writes = 1200, .table_indexes = 6 };
}

const DB = sql.Database(profile());

var assertions: usize = 0;
var statements: usize = 0;
var with: DB = .{};
var without: DB = .{};
var replica: DB = .{};
var replay_scratch: DB.ReplayScratch = .{};
var record: [1 << 18]u8 = undefined;
var text_buffer: [1 << 16]u8 = undefined;
var saved_buffer: [1 << 16]u8 = undefined;
/// Index walks of the last statement `modify` ran on `with`.
var last_walks: usize = 0;

fn check(value: bool) !void {
    assertions += 1;
    if (!value) {
        std.debug.print("planner contract failed at assertion {d}\n", .{assertions});
        return error.PlannerContractFailed;
    }
}

fn render(comptime T: type, result: *const T.Result, out: []u8) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [T.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| {
        if (row != 0) {
            out[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                out[at] = '|';
                at += 1;
            }
            const cell = &result.rows[row].cells[column];
            const text = if (cell.* == .null_value) "NULL" else try T.Io.format(cell, false, T.Result.default_session, &cell_buffer);
            if (at + text.len + 2 > out.len) return error.RenderCapacity;
            @memcpy(out[at..][0..text.len], text);
            at += text.len;
        }
    }
    return out[0..at];
}

fn same(got: []const u8, wanted: []const u8) !void {
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("  got  {s}\n  want {s}\n", .{ got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn query(target: anytype, source: []const u8, out: []u8) ![]const u8 {
    const T = @TypeOf(target.*);
    var result: T.Result = .{};
    statements += 1;
    target.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return render(T, &result, out);
}

fn expect(target: anytype, source: []const u8, wanted: []const u8) !void {
    try same(try query(target, source, &text_buffer), wanted);
}

/// Runs a statement on the indexed primary (logging it into the replica)
/// and on the database without indexes.
fn both(source: []const u8) !void {
    try primary(source);
    try plain(source);
}

fn primary(source: []const u8) !void {
    var result: DB.Result = .{};
    var used: usize = 0;
    statements += 1;
    with.executeChanges(source, &result, &record, &used, null, null) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    if (used != 0) try replica.applyChangeRecord(record[0..used], &replay_scratch);
}

fn plain(source: []const u8) !void {
    var result: DB.Result = .{};
    statements += 1;
    without.execute(source, &result) catch |err| {
        std.debug.print("(plain) {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

fn indexScans(target: anytype) usize {
    return target.workspace.query.read_stats.index_scans;
}

fn indexEntries(target: anytype) usize {
    return target.workspace.query.read_stats.index_entries;
}

/// The same rows, in the same order, with and without the indexes.
fn agree(source: []const u8) !void {
    const left = try query(&with, source, &text_buffer);
    @memcpy(saved_buffer[0..left.len], left);
    const right = try query(&without, source, &text_buffer);
    if (!std.mem.eql(u8, saved_buffer[0..left.len], right)) std.debug.print("index path differs: {s}\n  with    {s}\n  without {s}\n", .{ source, saved_buffer[0..left.len], right });
    try check(std.mem.eql(u8, saved_buffer[0..left.len], right));
}

/// The same answer with and without indexes, and the index path taken
/// (`indexed`) or not.
fn agreeIndexed(source: []const u8, indexed: bool) !void {
    try agree(source);
    // `agree` ran `with` first; its statistics belong to that statement.
    _ = try query(&with, source, &text_buffer);
    if ((indexScans(&with) != 0) != indexed) std.debug.print("index use {s}: wanted {}\n", .{ source, indexed });
    try check((indexScans(&with) != 0) == indexed);
}

/// A data-modifying statement on both databases (logged into the
/// replica): the same RETURNING rows and the same affected count, the
/// index path taken (`indexed`) or not, and the same table contents after.
fn modify(source: []const u8, indexed: bool, contents: []const u8) !void {
    var left_result: DB.Result = .{};
    var used: usize = 0;
    statements += 2;
    with.executeChanges(source, &left_result, &record, &used, null, null) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    const scans = with.dml_index_walks;
    last_walks = scans;
    if (used != 0) try replica.applyChangeRecord(record[0..used], &replay_scratch);
    var right_result: DB.Result = .{};
    without.execute(source, &right_result) catch |err| {
        std.debug.print("(plain) {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    const left = try render(DB, &left_result, &text_buffer);
    @memcpy(saved_buffer[0..left.len], left);
    const right = try render(DB, &right_result, &text_buffer);
    if (!std.mem.eql(u8, saved_buffer[0..left.len], right)) std.debug.print("returning differs: {s}\n  with    {s}\n  without {s}\n", .{ source, saved_buffer[0..left.len], right });
    try check(std.mem.eql(u8, saved_buffer[0..left.len], right));
    try check(left_result.affected_rows == right_result.affected_rows);
    if ((scans != 0) != indexed) std.debug.print("index use {s}: wanted {}\n", .{ source, indexed });
    try check((scans != 0) == indexed);
    try agree(contents);
    try replicated(contents);
}

/// The same answer on the replica as on the primary.
fn replicated(source: []const u8) !void {
    const left = try query(&with, source, &text_buffer);
    @memcpy(saved_buffer[0..left.len], left);
    const right = try query(&replica, source, &text_buffer);
    if (!std.mem.eql(u8, saved_buffer[0..left.len], right)) std.debug.print("replica differs: {s}\n  primary {s}\n  replica {s}\n", .{ source, saved_buffer[0..left.len], right });
    try check(std.mem.eql(u8, saved_buffer[0..left.len], right));
}

fn rejects(target: anytype, source: []const u8, wanted: anyerror) !void {
    const T = @TypeOf(target.*);
    var result: T.Result = .{};
    statements += 1;
    if (target.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

fn valid(target: anytype, table: []const u8) !void {
    try check(target.indexTreesValid(table).?);
    try check(target.indexConsistent(table).?);
}

/// EXPLAIN (FORMAT JSON) top node.
fn explains(target: anytype, source: []const u8, node: []const u8) !void {
    var wanted: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&wanted, "[{{\"Plan\":{{\"Node Type\":\"{s}\"}}}}]", .{node});
    var statement_text: [512]u8 = undefined;
    const explain = try std.fmt.bufPrint(&statement_text, "EXPLAIN (FORMAT JSON) {s}", .{source});
    try expect(target, explain, text);
}

fn parks(target: anytype, slot: u16, source: []const u8) !void {
    const T = @TypeOf(target.*);
    var result: T.Result = .{};
    statements += 1;
    if (target.statement(slot, source, &result, .{})) |_| return error.InvalidStatementAccepted else |err| try check(err == error.WouldBlock);
    try check(target.parked(slot));
}

fn resumed(target: anytype, slot: u16, source: []const u8, out: []u8) ![]const u8 {
    const T = @TypeOf(target.*);
    var result: T.Result = .{};
    statements += 1;
    try target.statement(slot, source, &result, .{ .@"resume" = true });
    return render(T, &result, out);
}

fn statementOn(target: anytype, slot: u16, source: []const u8, out: []u8) ![]const u8 {
    const T = @TypeOf(target.*);
    var result: T.Result = .{};
    statements += 1;
    try target.statement(slot, source, &result, .{});
    return render(T, &result, out);
}

fn commitWith(slot: u16) !void {
    if (!with.readOnly(slot)) {
        const payload = try with.prepareCommit(slot, &record);
        try replica.applyChangeRecord(payload, &replay_scratch);
    }
    with.publishCommit(slot);
}

fn commitWithout(slot: u16) !void {
    _ = try without.prepareCommit(slot, &record);
    without.publishCommit(slot);
}

// ---- UPDATE / DELETE through indexes ---------------------------------------

/// Table digests checked against native PostgreSQL 18.7 after the same
/// statements (row order of RETURNING is unspecified there).
const d_digest = "SELECT count(*), sum(a * id), sum(b * id), sum(coalesce(e, 7) * id), sum(length(c) * id), sum(ascii(right(c, 1)) * id) FROM d";

fn dmlPaths() !void {
    try both("CREATE TABLE d (id INT PRIMARY KEY, a INT, b INT, c TEXT, e INT)");
    try both("INSERT INTO d SELECT g, g % 20, g % 7, 'c' || (g % 13), CASE WHEN g % 11 = 0 THEN NULL ELSE g END FROM generate_series(1, 300) g");
    try primary("CREATE INDEX d_a ON d (a)");
    try primary("CREATE INDEX d_bc ON d (b, c DESC)");
    try primary("CREATE UNIQUE INDEX d_e ON d (e)");
    try primary("CREATE INDEX d_h ON d USING hash (c)");
    try primary("CREATE INDEX d_p ON d (b) WHERE a > 15");
    const contents = "SELECT id, a, b, c, e FROM d ORDER BY id";
    // Equality, ranges, BETWEEN, IN lists and IS NULL: the rows a scan
    // changes, in its order (RETURNING), through the index.
    try modify("UPDATE d SET c = c || 'x' WHERE a = 3 RETURNING id, c", true, contents);
    try modify("UPDATE d SET b = b + 1 WHERE a > 17 AND id < 100 RETURNING id, a, b", true, contents);
    try modify("UPDATE d SET e = e * 1000 WHERE e BETWEEN 40 AND 45 RETURNING *", true, contents);
    try modify("UPDATE d SET a = a + 100 WHERE a IN (19, 5, 7, 5) RETURNING id, a", true, contents);
    try modify("DELETE FROM d WHERE e IS NULL AND b = 2 RETURNING id", true, contents);
    try modify("DELETE FROM d WHERE a BETWEEN 1 AND 2 AND id % 3 = 0 RETURNING id, a", true, contents);
    // Multi-column prefix (b, then c), a hash index, a UNIQUE point lookup.
    try modify("UPDATE d SET e = -e WHERE b = 4 AND c = 'c4' RETURNING id, e", true, contents);
    try modify("UPDATE d SET e = -e WHERE b = 4 AND c > 'c8' RETURNING id, e", true, contents);
    try modify("UPDATE d SET a = 0 WHERE c = 'c12x' RETURNING id", true, contents);
    try modify("UPDATE d SET c = 'one' WHERE e = 77 RETURNING id, c", true, contents);
    try modify("DELETE FROM d WHERE e = 78 RETURNING id", true, contents);
    // Partial index d_p: used when WHERE implies a > 15.
    try modify("UPDATE d SET c = 'p' WHERE b = 3 AND a > 16 RETURNING id", true, contents);
    // No usable index: a scan (an expression over the column, an implied
    // predicate missing, the primary key probe).
    try modify("UPDATE d SET c = 'q' WHERE a + 0 = 4 RETURNING id", false, contents);
    try modify("UPDATE d SET c = 'r' WHERE id = 8 RETURNING id", false, contents);
    try modify("DELETE FROM d WHERE c LIKE 'c1%' AND id > 280 RETURNING id", false, contents);
    // Nothing matches; a NULL bound matches nothing.
    try modify("UPDATE d SET c = 's' WHERE a = 999", true, contents);
    try modify("DELETE FROM d WHERE a = NULL", true, contents);
    // FROM / USING with a constant bound on the target.
    try both("CREATE TABLE src (k INT, v TEXT)");
    try both("INSERT INTO src VALUES (9, 'from9'), (10, 'from10'), (9, 'dup')");
    try modify("UPDATE d SET c = src.v FROM src WHERE d.a = 9 AND src.k = d.a RETURNING d.id, d.c", true, contents);
    try modify("DELETE FROM d USING src WHERE d.a = 10 AND src.k = d.a AND src.v = 'from10' RETURNING d.id", true, contents);
    try expect(&with, d_digest, "263|994662|118205|13738574|90177|2369225");
    try valid(&with, "d");
    try valid(&replica, "d");
}

/// A writer through an index waits for a row another transaction holds
/// and re-checks WHERE on the row's newest version (READ COMMITTED), like
/// a scan; rows it already changed count once after the resume.
fn dmlConcurrent() !void {
    const contents = "SELECT id, a, b, c, e FROM d ORDER BY id";
    var left: [4096]u8 = undefined;
    var right: [4096]u8 = undefined;
    inline for (.{ "UPDATE d SET b = b + 50 WHERE a = 11 RETURNING id, b", "DELETE FROM d WHERE a = 12 RETURNING id" }, .{ 31, 32 }) |source, row| {
        const holder_text = std.fmt.comptimePrint("UPDATE d SET a = 60 WHERE id = {d}", .{row});
        const h1 = try with.begin();
        const h2 = try without.begin();
        _ = try statementOn(&with, h1, holder_text, &left);
        _ = try statementOn(&without, h2, holder_text, &right);
        const w1 = try with.begin();
        const w2 = try without.begin();
        try parks(&with, w1, source);
        try parks(&without, w2, source);
        try commitWith(h1);
        try commitWithout(h2);
        const got = try resumed(&with, w1, source, &left);
        try check(with.dml_index_walks != 0);
        const wanted = try resumed(&without, w2, source, &right);
        try same(got, wanted);
        try commitWith(w1);
        try commitWithout(w2);
        try agree(contents);
        try replicated(contents);
    }
    // A writer's own uncommitted changes: the next statement of the same
    // transaction finds the moved keys through the index.
    const w1 = try with.begin();
    const w2 = try without.begin();
    for ([_][]const u8{ "UPDATE d SET a = 13 WHERE a = 14 RETURNING id", "UPDATE d SET b = -1 WHERE a = 13 RETURNING id, a", "DELETE FROM d WHERE a = 13 AND b = -1 AND id % 2 = 0 RETURNING id" }) |source| {
        const got = try statementOn(&with, w1, source, &left);
        try check(with.dml_index_walks != 0);
        try same(got, try statementOn(&without, w2, source, &right));
    }
    with.abort(w1);
    without.abort(w2);
    try agree(contents);
    try expect(&with, d_digest, "249|970741|222889|13297538|84973|2253021");
    try valid(&with, "d");
}

/// Row triggers and inheritance members on the index path.
fn dmlTriggersAndFamilies() !void {
    try both("CREATE TABLE dl (id INT, op TEXT, a INT)");
    try both("CREATE FUNCTION d_scale() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN NEW.c := NEW.c || '+'; RETURN NEW; END$$");
    try both("CREATE FUNCTION d_log() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN INSERT INTO dl VALUES (OLD.id, TG_OP, OLD.a); RETURN NULL; END$$");
    try both("CREATE TRIGGER d_before BEFORE UPDATE ON d FOR EACH ROW EXECUTE FUNCTION d_scale()");
    try both("CREATE TRIGGER d_after AFTER UPDATE OR DELETE ON d FOR EACH ROW EXECUTE FUNCTION d_log()");
    const contents = "SELECT id, a, b, c, e FROM d ORDER BY id";
    try modify("UPDATE d SET c = 'trig' WHERE a = 15 RETURNING id, c", true, contents);
    try modify("DELETE FROM d WHERE a = 16 AND b > 2 RETURNING id", true, contents);
    try agree("SELECT id, op, a FROM dl");
    try replicated("SELECT id, op, a FROM dl");
    try expect(&with, "SELECT id, op, a FROM dl ORDER BY id, op", "15|UPDATE|15;35|UPDATE|15;55|UPDATE|15;75|UPDATE|15;76|DELETE|16;95|UPDATE|15;96|DELETE|16;115|UPDATE|15;116|DELETE|16;135|UPDATE|15;136|DELETE|16;155|UPDATE|15;175|UPDATE|15;195|UPDATE|15;215|UPDATE|15;216|DELETE|16;235|UPDATE|15;236|DELETE|16;255|UPDATE|15;256|DELETE|16;276|DELETE|16;295|UPDATE|15");
    try expect(&with, d_digest, "241|948213|216753|13137602|87770|2158776");
    try both("DROP TRIGGER d_before ON d");
    try both("DROP TRIGGER d_after ON d");
    // An inheritance parent: every member through its own index.
    try both("CREATE TABLE fp (id INT, a INT, t TEXT)");
    try both("CREATE TABLE fc (x INT) INHERITS (fp)");
    try both("INSERT INTO fp SELECT g, g % 9, 'p' || g FROM generate_series(1, 60) g");
    try both("INSERT INTO fc SELECT g, g % 9, 'c' || g, g FROM generate_series(61, 120) g");
    try primary("CREATE INDEX fp_a ON fp (a)");
    try primary("CREATE INDEX fc_a ON fc (a)");
    const family = "SELECT id, a, t FROM fp ORDER BY id";
    try modify("UPDATE fp SET t = t || '!' WHERE a = 4 RETURNING id, t", true, family);
    try check(last_walks == 2);
    try modify("DELETE FROM fp WHERE a IN (2, 3) AND id > 50 RETURNING id", true, family);
    try modify("UPDATE ONLY fp SET a = a + 10 WHERE a = 5 RETURNING id", true, family);
    try check(last_walks == 1);
    try expect(&with, "SELECT count(*), sum(id), sum(a * id), sum(length(t) * id) FROM fp", "104|5852|27356|19912");
    try valid(&with, "fc");
}

/// ON CONFLICT arbitrates through the unique btree (dml_index_walks
/// counts the arbiter's probes), with the same rows as the scan.
fn conflictArbiters() !void {
    try both("CREATE TABLE oc (id INT PRIMARY KEY, k INT, n TEXT)");
    try both("INSERT INTO oc SELECT g, g * 2, 'n' || g FROM generate_series(1, 100) g");
    try primary("CREATE UNIQUE INDEX oc_k ON oc (k)");
    try plain("CREATE UNIQUE INDEX oc_k ON oc (k)");
    const contents = "SELECT id, k, n FROM oc ORDER BY id";
    try modify("INSERT INTO oc VALUES (200, 10, 'dup'), (201, 11, 'new') ON CONFLICT (k) DO UPDATE SET n = excluded.n || '+' RETURNING id, k, n", true, contents);
    try modify("INSERT INTO oc VALUES (202, 12, 'x'), (203, 13, 'y') ON CONFLICT (k) DO NOTHING RETURNING id", true, contents);
    try modify("INSERT INTO oc VALUES (204, 14, 'z') ON CONFLICT DO NOTHING RETURNING id", true, contents);
    try rejects(&with, "INSERT INTO oc VALUES (205, 16, 'w')", error.PrimaryKeyViolation);
    try expect(&with, "SELECT count(*), sum(id), sum(k * id), sum(length(n) * id) FROM oc", "102|5454|681550|16021");
    try valid(&with, "oc");
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    try dmlPaths();
    try dmlConcurrent();
    try dmlTriggersAndFamilies();
    try conflictArbiters();
    var buffer: [512]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"sql-planner\",\"pass\":true,\"assertions\":{d},\"statements\":{d}}}\n", .{ assertions, statements });
    std.debug.print("{s}", .{report});
}
