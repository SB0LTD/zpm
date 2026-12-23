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
    return .{ .tables = 16, .columns = 6, .rows_per_table = 400, .versions_per_table = 1600, .name_bytes = 32, .text_bytes = 128, .nulls_first_ascending = false, .integer_bits = 32, .transactions = 6, .expr_nodes = 1024, .predicates = 16, .index_fanout = 8, .result_rows = 400, .work_rows = 800, .tx_writes = 1200, .table_indexes = 6 };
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
var keyed_buffer: [1024]u8 = undefined;
const tie_order = @import("sql_tie_order.sig");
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
            const cell = &result.row(row)[column];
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

/// The same rows, in the same order, with and without the indexes; where
/// ORDER BY keys tie, what PostgreSQL promises (sql_tie_order): the same
/// keys in order and the same rows, whatever order the plan gives equal
/// keys.
fn agree(source: []const u8) !void {
    const left = try query(&with, source, &text_buffer);
    @memcpy(saved_buffer[0..left.len], left);
    const right = try query(&without, source, &text_buffer);
    if (std.mem.eql(u8, saved_buffer[0..left.len], right)) return check(true);
    if (tie_order.keyed(source, &keyed_buffer)) |k| {
        const keyed_left = try query(&with, k.text, &text_buffer);
        @memcpy(saved_buffer[0..keyed_left.len], keyed_left);
        const keyed_right = try query(&without, k.text, &text_buffer);
        const ok = tie_order.sameKeyed(saved_buffer[0..keyed_left.len], keyed_right, k.keys, k.bounded, k.offset);
        if (!ok) std.debug.print("index path differs beyond ties: {s}\n  with    {s}\n  without {s}\n", .{ k.text, saved_buffer[0..keyed_left.len], keyed_right });
        // The statement itself ran last on `with`: callers read its
        // index statistics.
        _ = try query(&with, source, &text_buffer);
        return check(ok);
    }
    std.debug.print("index path differs: {s}\n  with    {s}\n  without {s}\n", .{ source, saved_buffer[0..left.len], right });
    try check(false);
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

// ---- expression indexes ----------------------------------------------------

const x_rows = "SELECT id, email, a, b, v FROM x ORDER BY id";

/// Expression elements ordered by their values: equality, ranges, IN,
/// IS NULL, ORDER BY with LIMIT, a plain-column prefix, parameters, UPDATE
/// and DELETE, admission errors, replay and every maintenance path.
fn expressionIndexes() !void {
    try both("CREATE TABLE x (id INT PRIMARY KEY, email TEXT, a INT, b INT, v VARCHAR(20))");
    try both("INSERT INTO x SELECT g, CASE WHEN g % 17 = 0 THEN NULL WHEN g % 2 = 0 THEN 'User' || (g % 40) || '@Example.COM' ELSE 'user' || (g % 40) || '@example.com' END, " ++
        "CASE WHEN g % 13 = 0 THEN NULL ELSE g % 9 END, g % 5, 'v' || (g % 11) FROM generate_series(1, 240) g");
    try primary("CREATE INDEX x_lower ON x (lower(email))");
    try primary("CREATE INDEX x_ab ON x ((a + b))");
    try primary("CREATE INDEX x_mix ON x (b, (a * 2) DESC)");
    try primary("CREATE INDEX x_up ON x (upper(v) DESC NULLS LAST)");
    try valid(&with, "x");
    // Checked against native PostgreSQL 18.7.
    for ([_][2][]const u8{
        .{ "SELECT id FROM x WHERE lower(email) = 'user7@example.com' ORDER BY id", "7;47;87;127;167;207" },
        .{ "SELECT id FROM x WHERE lower(email) > 'user38' AND lower(email) < 'user4' ORDER BY id", "3;38;39;43;78;79;83;118;123;158;159;163;198;199;203;239" },
        .{ "SELECT id, a, b FROM x WHERE (a + b) = 5 ORDER BY id", "5|5|0;12|3|2;19|1|4;31|4|1;38|2|3;50|5|0;57|3|2;64|1|4;76|4|1;83|2|3;95|5|0;102|3|2;109|1|4;121|4|1;128|2|3;140|5|0;147|3|2;154|1|4;166|4|1;173|2|3;185|5|0;192|3|2;199|1|4;211|4|1;218|2|3;230|5|0;237|3|2" },
        .{ "SELECT id FROM x WHERE (a + b) IS NULL ORDER BY id", "13;26;39;52;65;78;91;104;117;130;143;156;169;182;195;208;221;234" },
        .{ "SELECT id, a FROM x WHERE b = 3 AND a * 2 < 6 ORDER BY id", "18|0;28|1;38|2;63|0;73|1;83|2;108|0;118|1;128|2;153|0;163|1;173|2;198|0;218|2" },
        .{ "SELECT id, email FROM x ORDER BY lower(email), id LIMIT 7", "40|User0@Example.COM;80|User0@Example.COM;120|User0@Example.COM;160|User0@Example.COM;200|User0@Example.COM;240|User0@Example.COM;10|User10@Example.COM" },
        .{ "SELECT id, email FROM x ORDER BY lower(email) DESC, id LIMIT 7", "17|NULL;34|NULL;51|NULL;68|NULL;85|NULL;102|NULL;119|NULL" },
        .{ "SELECT count(*), sum(id) FROM x WHERE a + b IN (0, 12)", "10|1345" },
    }) |case| try expect(&with, case[0], case[1]);
    for ([_][]const u8{
        "SELECT id FROM x WHERE lower(email) = 'user7@example.com'",
        "SELECT id, email FROM x WHERE lower(email) IN ('user8@example.com', 'user9@example.com', 'none')",
        "SELECT id FROM x WHERE lower(email) > 'user38' AND lower(email) < 'user4'",
        "SELECT id FROM x WHERE lower(email) IS NULL",
        "SELECT id, email FROM x WHERE lower(email) >= 'user39' ORDER BY lower(email), id",
        "SELECT id, a, b FROM x WHERE (a + b) = 5",
        "SELECT id FROM x WHERE a + b > 10",
        "SELECT id FROM x WHERE a + b BETWEEN 2 AND 3",
        "SELECT id FROM x WHERE a + b IN (0, 12)",
        "SELECT id FROM x WHERE (a + b) IS NULL",
        "SELECT id FROM x WHERE a + b = 4::bigint",
        "SELECT id, a FROM x WHERE b = 3 AND a * 2 = 8",
        "SELECT id, a FROM x WHERE b = 3 AND a * 2 < 6",
        "SELECT id, v FROM x WHERE upper(v) = 'V3'",
        "SELECT id, v FROM x WHERE upper(v) BETWEEN 'V2' AND 'V5'",
    }) |source| try agreeIndexed(source, true);
    // ORDER BY the expression walks the tree; LIMIT stops the walk.
    for ([_][]const u8{
        "SELECT id, email FROM x ORDER BY lower(email) LIMIT 7",
        "SELECT id, email FROM x ORDER BY lower(email) DESC LIMIT 7",
        "SELECT id, a, b FROM x ORDER BY a + b DESC LIMIT 9",
        "SELECT id, a FROM x WHERE b = 2 ORDER BY a * 2 DESC",
        "SELECT id, v FROM x ORDER BY upper(v) DESC NULLS LAST LIMIT 5",
    }) |source| try agreeIndexed(source, true);
    _ = try query(&with, "SELECT id, email FROM x ORDER BY lower(email) LIMIT 3", &text_buffer);
    try check(indexScans(&with) == 1 and indexEntries(&with) <= 16);
    try explains(&with, "SELECT id FROM x WHERE lower(email) = 'user7@example.com'", "Bitmap Heap Scan");
    try explains(&with, "SELECT id, email FROM x ORDER BY lower(email) LIMIT 7", "Limit");
    try explains(&with, "SELECT id, a FROM x WHERE b = 2 ORDER BY a * 2 DESC", "Index Scan");
    // Not the indexed expression: scans.
    for ([_][]const u8{
        "SELECT id FROM x WHERE upper(email) = 'USER7@EXAMPLE.COM'",
        "SELECT id FROM x WHERE b + a = 5",
        "SELECT id FROM x WHERE lower(email) LIKE 'user1%'",
        "SELECT id FROM x WHERE a * 2 = 8",
        "SELECT id FROM x ORDER BY lower(email) DESC NULLS LAST LIMIT 3",
        // An explicit collation is part of the expression (collations lane).
        "SELECT id, email FROM x ORDER BY lower(email) COLLATE \"C\" LIMIT 3",
    }) |source| try agreeIndexed(source, false);
    // Parameters bind as bounds.
    try both("PREPARE xp(text) AS SELECT id FROM x WHERE lower(email) = $1");
    try agreeIndexed("EXECUTE xp('user12@example.com')", true);
    try both("DEALLOCATE xp");
    // UPDATE / DELETE through the expression; new versions take their place.
    try modify("UPDATE x SET email = upper(email) WHERE lower(email) = 'user21@example.com' RETURNING id, email", true, x_rows);
    try modify("UPDATE x SET b = b + 1 WHERE a + b = 9 RETURNING id, a, b", true, x_rows);
    try modify("DELETE FROM x WHERE lower(email) BETWEEN 'user30' AND 'user31' RETURNING id", true, x_rows);
    try agreeIndexed("SELECT id, email FROM x WHERE lower(email) = 'user21@example.com'", true);
    try valid(&with, "x");
    // A value the expression cannot compute fails the write (PostgreSQL
    // evaluates index expressions as the row enters the index): 22003.
    try rejects(&with, "INSERT INTO x VALUES (1000, 'big', 2147483647, 1, 'w')", error.IntegerOverflow);
    try rejects(&with, "UPDATE x SET a = 2147483647 WHERE id = 1", error.IntegerOverflow);
    // CREATE INDEX evaluates every live row (22012), and creates nothing.
    try rejects(&with, "CREATE INDEX x_div ON x ((100 / b))", error.DivisionByZero);
    try expect(&with, "SELECT count(*) FROM pg_indexes WHERE tablename = 'x'", "5");
    // Writers in open transactions, rollback and savepoints.
    const w1 = try with.begin();
    const w2 = try without.begin();
    var left: [4096]u8 = undefined;
    var right: [4096]u8 = undefined;
    for ([_][]const u8{
        "INSERT INTO x VALUES (500, 'NEW@example.com', 4, 4, 'q'), (501, 'new@EXAMPLE.com', NULL, 2, 'Q')",
        "UPDATE x SET email = 'moved@example.com' WHERE lower(email) = 'user5@example.com'",
        "SELECT id, email FROM x WHERE lower(email) IN ('new@example.com', 'moved@example.com') ORDER BY id",
        "SELECT id FROM x WHERE lower(email) = 'user5@example.com'",
        "SELECT id, a, b FROM x WHERE a + b = 8 ORDER BY id",
    }) |source| {
        const got = try statementOn(&with, w1, source, &left);
        try same(got, try statementOn(&without, w2, source, &right));
    }
    // Other snapshots see none of it.
    try agree("SELECT id FROM x WHERE lower(email) = 'new@example.com'");
    try agree("SELECT id FROM x WHERE lower(email) = 'user5@example.com'");
    with.abort(w1);
    without.abort(w2);
    try valid(&with, "x");
    try agree(x_rows);
    // Reclamation of dead versions keeps the trees valid.
    try both("UPDATE x SET email = email || '.' WHERE id % 3 = 0");
    _ = with.vacuum();
    _ = without.vacuum();
    try valid(&with, "x");
    try agreeIndexed("SELECT id, email FROM x WHERE lower(email) >= 'user1' AND lower(email) < 'user2' ORDER BY lower(email), id", true);
    try expect(&with, "SELECT count(*), sum(id * coalesce(a, 7)), sum(id * b), sum(length(coalesce(email, 'zz')) * id) FROM x", "234|120018|60251|480769");
    // The replica rebuilt its trees in the same order and plans the same.
    try replicated(x_rows);
    try valid(&replica, "x");
    try replicated("SELECT id, email FROM x WHERE lower(email) = 'user7@example.com'");
    try check(indexScans(&replica) != 0);
    try replicated("SELECT id, a, b FROM x ORDER BY a + b, id LIMIT 12");
}

/// ALTER COLUMN TYPE re-binds index expressions over the column (as
/// PostgreSQL re-parses the index definition): 42883 when one no longer
/// resolves; otherwise the index is rebuilt in the new type's order.
/// RENAME and DROP COLUMN keep the expressions bound.
fn expressionAlter() !void {
    try rejects(&with, "ALTER TABLE x ALTER COLUMN email TYPE int USING length(email)", error.UndefinedFunction);
    try rejects(&with, "ALTER TABLE x ALTER COLUMN a TYPE text", error.UndefinedFunction);
    try agreeIndexed("SELECT id FROM x WHERE lower(email) = 'user7@example.com'", true);
    try both("ALTER TABLE x ALTER COLUMN a TYPE bigint");
    try both("ALTER TABLE x ALTER COLUMN b TYPE numeric");
    try valid(&with, "x");
    try valid(&replica, "x");
    for ([_][]const u8{
        "SELECT id, a, b FROM x WHERE a + b = 5",
        "SELECT id, a, b FROM x WHERE a + b > 9.5",
        "SELECT id, a, b FROM x ORDER BY a + b DESC LIMIT 6",
        "SELECT id, a FROM x WHERE b = 3 AND a * 2 = 8",
    }) |source| try agreeIndexed(source, true);
    try replicated("SELECT id, a, b FROM x WHERE a + b = 5");
    // Checked against native PostgreSQL 18.7.
    for ([_][2][]const u8{
        .{ "SELECT id, a, b FROM x WHERE a + b = 5 ORDER BY id", "5|5|0;12|3|2;19|1|4;31|4|1;38|2|3;50|5|0;57|3|2;64|1|4;76|4|1;83|2|3;95|5|0;102|3|2;109|1|4;121|4|1;128|2|3;140|5|0;147|3|2;154|1|4;166|4|1;173|2|3;185|5|0;192|3|2;199|1|4;211|4|1;218|2|3;237|3|2" },
        .{ "SELECT count(*), sum(id) FROM x WHERE a + b > 9.5", "47|5882" },
        .{ "SELECT id, a, b FROM x ORDER BY a + b DESC NULLS LAST, id LIMIT 6", "44|8|4;89|8|4;134|8|4;179|8|4;224|8|4;8|8|3" },
        .{ "SELECT id, a FROM x WHERE b = 3 AND a * 2 = 8 ORDER BY id", "58|4;103|4;148|4;193|4;238|4" },
    }) |case| try expect(&with, case[0], case[1]);
    try both("ALTER TABLE x RENAME COLUMN email TO mail");
    try agreeIndexed("SELECT id FROM x WHERE lower(mail) = 'user7@example.com'", true);
    try both("ALTER TABLE x ALTER COLUMN v TYPE text");
    try agreeIndexed("SELECT id, v FROM x WHERE upper(v) = 'V4'", true);
    try expect(&with, "SELECT id, v FROM x WHERE upper(v) = 'V4' ORDER BY id", "4|v4;15|v4;26|v4;37|v4;48|v4;59|v4;81|v4;92|v4;103|v4;114|v4;125|v4;136|v4;147|v4;158|v4;169|v4;180|v4;191|v4;202|v4;213|v4;224|v4;235|v4");
    try both("ALTER TABLE x DROP COLUMN b");
    try expect(&with, "SELECT indexname FROM pg_indexes WHERE tablename = 'x' ORDER BY 1", "x_lower;x_pkey;x_up");
    try agreeIndexed("SELECT id FROM x WHERE lower(mail) = 'user8@example.com'", true);
    try expect(&with, "SELECT id FROM x WHERE lower(mail) = 'user8@example.com' ORDER BY id", "8;88;128;208");
    try valid(&with, "x");
    try valid(&replica, "x");
    try replicated("SELECT id, mail, a, v FROM x ORDER BY id");
}

// ---- ALTER COLUMN TYPE on families and new columns ---------------------------

fn rejectsBoth(source: []const u8, wanted: anyerror) !void {
    try rejects(&with, source, wanted);
    try rejects(&without, source, wanted);
}

/// ALTER COLUMN TYPE recurses from an inheritance parent or a partitioned
/// table into every descendant (USING over each member's own row, each
/// member's indexes re-bound and rebuilt, one op 105 rewrite per member);
/// ONLY on a parent, an inherited column of a child and a partition key
/// column are 42P16; a column added by the same statement is 42703.
/// Checked against native PostgreSQL 18.7.
fn alterFamilies() !void {
    try both("CREATE TABLE ip (id INT, a INT, t TEXT)");
    try both("CREATE TABLE ic (x INT) INHERITS (ip)");
    try both("CREATE TABLE ic2 (y INT) INHERITS (ic)");
    try both("INSERT INTO ip VALUES (1, 10, 'p'), (2, 20, 'qq')");
    try both("INSERT INTO ic VALUES (3, 30, 'rrr', 1)");
    try both("INSERT INTO ic2 VALUES (4, 40, 'ssss', 2, 3)");
    try both("CREATE INDEX ic_a ON ic (a)");
    try both("CREATE INDEX ic2_t ON ic2 (lower(t))");
    const types_a = "SELECT table_name, data_type FROM information_schema.columns WHERE column_name = 'a' AND table_name IN ('ip', 'ic', 'ic2') ORDER BY table_name";
    try rejectsBoth("ALTER TABLE ONLY ip ALTER COLUMN a TYPE bigint", error.InvalidTableDefinition);
    try rejectsBoth("ALTER TABLE ic ALTER COLUMN a TYPE bigint", error.InvalidTableDefinition);
    try expect(&with, types_a, "ic|integer;ic2|integer;ip|integer");
    try both("ALTER TABLE ip ALTER COLUMN a TYPE bigint");
    try expect(&with, types_a, "ic|bigint;ic2|bigint;ip|bigint");
    try replicated(types_a);
    try both("ALTER TABLE ip ALTER COLUMN a TYPE text USING a::text || '!'");
    try expect(&with, "SELECT id, a, t FROM ip ORDER BY id", "1|10!|p;2|20!|qq;3|30!|rrr;4|40!|ssss");
    // ic2's index expression lower(t) no longer resolves (42883): the
    // whole recursion fails and nothing changes.
    try rejectsBoth("ALTER TABLE ip ALTER COLUMN t TYPE int USING length(t)", error.UndefinedFunction);
    try expect(&with, "SELECT id, a, t FROM ip ORDER BY id", "1|10!|p;2|20!|qq;3|30!|rrr;4|40!|ssss");
    // A child's own column recurses into its children.
    try both("ALTER TABLE ic ALTER COLUMN x TYPE bigint USING x * 100");
    try expect(&with, "SELECT table_name, data_type FROM information_schema.columns WHERE column_name = 'x' AND table_name IN ('ic', 'ic2') ORDER BY table_name", "ic|bigint;ic2|bigint");
    try expect(&with, "SELECT id, x FROM ic ORDER BY id", "3|100;4|200");
    try rejectsBoth("ALTER TABLE ic2 ALTER COLUMN x TYPE int", error.InvalidTableDefinition);
    try both("ALTER TABLE ic2 ALTER COLUMN y TYPE text");
    try expect(&with, "SELECT id, a, t, x, y FROM ic2", "4|40!|ssss|200|3");
    try rejectsBoth("ALTER TABLE ip ALTER COLUMN a TYPE int", error.TypeMismatch);
    try both("ALTER TABLE ip ALTER COLUMN a TYPE int USING length(a)");
    try expect(&with, "SELECT id, a FROM ip WHERE a = 3 ORDER BY id", "1|3;2|3;3|3;4|3");
    try agreeIndexed("SELECT id, a FROM ONLY ic WHERE a = 3", true);
    try agreeIndexed("SELECT id FROM ic2 WHERE lower(t) = 'ssss'", true);
    try valid(&with, "ic");
    try valid(&with, "ic2");
    try replicated("SELECT id, a, t FROM ip ORDER BY id");
    try replicated("SELECT id, a, t, x, y FROM ic2");
    try valid(&replica, "ic2");
    // Partitioned tables recurse into their partitions.
    try both("CREATE TABLE pt (k INT, v INT) PARTITION BY RANGE (k)");
    try both("CREATE TABLE pt1 PARTITION OF pt FOR VALUES FROM (0) TO (10)");
    try both("CREATE TABLE pt2 PARTITION OF pt FOR VALUES FROM (10) TO (20)");
    try both("INSERT INTO pt VALUES (1, 1), (15, 2)");
    try rejectsBoth("ALTER TABLE ONLY pt ALTER COLUMN v TYPE bigint", error.InvalidTableDefinition);
    try rejectsBoth("ALTER TABLE pt1 ALTER COLUMN v TYPE bigint", error.InvalidTableDefinition);
    try rejectsBoth("ALTER TABLE pt ALTER COLUMN k TYPE bigint", error.InvalidTableDefinition);
    try both("ALTER TABLE pt ALTER COLUMN v TYPE bigint");
    const types_v = "SELECT table_name, data_type FROM information_schema.columns WHERE column_name = 'v' AND table_name IN ('pt', 'pt1', 'pt2') ORDER BY table_name";
    try expect(&with, types_v, "pt|bigint;pt1|bigint;pt2|bigint");
    try both("ALTER TABLE pt ALTER COLUMN v TYPE text USING (v * 7)::text");
    try expect(&with, "SELECT k, v FROM pt ORDER BY k", "1|7;15|14");
    try expect(&with, "SELECT k, v FROM pt2", "15|14");
    try both("INSERT INTO pt VALUES (5, 'five')");
    try expect(&with, "SELECT k, v FROM pt ORDER BY k", "1|7;5|five;15|14");
    try replicated(types_v);
    try replicated("SELECT k, v FROM pt ORDER BY k");
    // A column the same statement adds does not exist yet for ALTER TYPE.
    try both("CREATE TABLE s1 (id INT)");
    try both("INSERT INTO s1 VALUES (1)");
    try rejectsBoth("ALTER TABLE s1 ADD COLUMN c INT DEFAULT 5, ALTER COLUMN c TYPE text", error.ColumnNotFound);
    try rejectsBoth("ALTER TABLE s1 ADD COLUMN d INT, ALTER COLUMN d TYPE bigint USING d + 1", error.ColumnNotFound);
    try rejectsBoth("ALTER TABLE s1 ALTER COLUMN e TYPE text, ADD COLUMN e INT", error.ColumnNotFound);
    try expect(&with, "SELECT * FROM s1", "1");
}

/// UNIQUE indexes over expressions: 23505 on INSERT and UPDATE through the
/// expression's values, NULLs distinct unless NULLS NOT DISTINCT, an
/// UPDATE keeping the value, CREATE over duplicates, ON CONFLICT with no
/// target and with an expression target, waits for a concurrent writer of
/// the same value. Checked against native PostgreSQL 18.7.
fn uniqueExpressions() !void {
    try both("CREATE TABLE ux (id INT PRIMARY KEY, email TEXT, n INT)");
    try both("INSERT INTO ux VALUES (1, 'A@x', 1), (2, 'b@x', 2), (3, NULL, 3), (4, NULL, 4)");
    try both("CREATE UNIQUE INDEX ux_email ON ux (lower(email))");
    try rejectsBoth("INSERT INTO ux VALUES (5, 'a@X', 1)", error.PrimaryKeyViolation);
    try rejectsBoth("UPDATE ux SET email = 'B@X' WHERE id = 1", error.PrimaryKeyViolation);
    try both("UPDATE ux SET email = 'a@X' WHERE id = 1");
    try both("INSERT INTO ux VALUES (6, NULL, 1)");
    try rejectsBoth("INSERT INTO ux VALUES (7, 'C@x', 7), (8, 'c@X', 8)", error.PrimaryKeyViolation);
    const rows = "SELECT id, email, n FROM ux ORDER BY id";
    try modify("INSERT INTO ux VALUES (7, 'B@x', 7), (8, 'd@x', 8) ON CONFLICT DO NOTHING RETURNING id", true, rows);
    try expect(&with, "SELECT id, email FROM ux ORDER BY id", "1|a@X;2|b@x;3|NULL;4|NULL;6|NULL;8|d@x");
    try rejectsBoth("CREATE UNIQUE INDEX ux_odd ON ux ((n % 2))", error.PrimaryKeyViolation);
    try rejectsBoth("CREATE UNIQUE INDEX ux_nn ON ux (lower(email)) NULLS NOT DISTINCT", error.PrimaryKeyViolation);
    try both("CREATE UNIQUE INDEX ux_pair ON ux (n, upper(email))");
    try both("INSERT INTO ux VALUES (9, 'Z', 4)");
    try rejectsBoth("INSERT INTO ux VALUES (10, 'z', 4)", error.PrimaryKeyViolation);
    try expect(&with, "SELECT indexname FROM pg_indexes WHERE tablename = 'ux' ORDER BY 1", "ux_email;ux_pair;ux_pkey");
    try modify("INSERT INTO ux VALUES (11, 'e@x', 1) ON CONFLICT (lower(email)) DO NOTHING RETURNING id", true, rows);
    try modify("INSERT INTO ux VALUES (12, 'E@X', 1) ON CONFLICT (lower(email)) DO UPDATE SET n = ux.n + 100 RETURNING id, n", true, rows);
    try expect(&with, rows, "1|a@X|1;2|b@x|2;3|NULL|3;4|NULL|4;6|NULL|1;8|d@x|8;9|Z|4;11|e@x|101");
    // An inference target no unique index matches is 42P10.
    try rejectsBoth("INSERT INTO ux VALUES (13, 'q', 1) ON CONFLICT (upper(email)) DO NOTHING", error.InvalidColumnReference);
    // A concurrent writer of the same value: the second waits, then fails
    // after the first commits.
    const first = try with.begin();
    const second = try with.begin();
    var out: [256]u8 = undefined;
    _ = try statementOn(&with, first, "INSERT INTO ux VALUES (20, 'Same@x', 20)", &out);
    try parks(&with, second, "INSERT INTO ux VALUES (21, 'same@X', 21)");
    try commitWith(first);
    if (resumed(&with, second, "INSERT INTO ux VALUES (21, 'same@X', 21)", &out)) |_| return error.InvalidStatementAccepted else |err| try check(err == error.PrimaryKeyViolation);
    with.abort(second);
    try plain("INSERT INTO ux VALUES (20, 'Same@x', 20)");
    try agree(rows);
    try replicated(rows);
    try valid(&with, "ux");
    try valid(&replica, "ux");
    try agreeIndexed("SELECT id FROM ux WHERE lower(email) = 'same@x'", true);
    // length() is checked now: the rows' duplicate lengths ('b@x', 'd@x')
    // fail the build as PostgreSQL's (23505, "could not create unique index").
    try rejects(&with, "CREATE UNIQUE INDEX ux_len ON ux (length(email))", error.PrimaryKeyViolation);
}

/// Names of unnamed expression indexes (PostgreSQL ChooseIndexColumnNames)
/// and CREATE TABLE ... LIKE INCLUDING INDEXES: copied expression indexes
/// re-bind at the copy's column positions and keep ordering, uniqueness
/// and admission. Checked against native PostgreSQL 18.7.
fn expressionCatalog() !void {
    try both("CREATE TABLE nm (id INT, t TEXT, u TEXT, g INT)");
    try both("CREATE UNIQUE INDEX ON nm (id)");
    try both("CREATE INDEX ON nm (lower(t), lower(u))");
    try both("CREATE INDEX ON nm ((g::text), (g + 1), (id * 2))");
    try both("CREATE INDEX ON nm (coalesce(t, u))");
    try both("CREATE INDEX ON nm (upper(t), t)");
    try both("CREATE INDEX ON nm ((1::text || t))");
    try both("CREATE TABLE nm2 (z INT, LIKE nm INCLUDING INDEXES)");
    try expect(&with, "SELECT indexname FROM pg_indexes WHERE tablename IN ('nm', 'nm2') ORDER BY 1", "nm2_coalesce_idx;nm2_expr_idx;nm2_g_expr_expr1_idx;nm2_id_idx;nm2_lower_lower1_idx;nm2_upper_t_idx;" ++
        "nm_coalesce_idx;nm_expr_idx;nm_g_expr_expr1_idx;nm_id_idx;nm_lower_lower1_idx;nm_upper_t_idx");
    try replicated("SELECT indexname FROM pg_indexes WHERE tablename IN ('nm', 'nm2') ORDER BY 1");
    try both("DROP TABLE nm2");
    try both("DROP TABLE nm");
    try both("CREATE TABLE lx (id INT PRIMARY KEY, email TEXT, a INT)");
    try both("CREATE INDEX lx_lower ON lx (lower(email))");
    try both("CREATE UNIQUE INDEX lx_ua ON lx ((a * 10))");
    try both("CREATE TABLE ly (z INT, LIKE lx INCLUDING INDEXES)");
    try expect(&with, "SELECT indexname FROM pg_indexes WHERE tablename = 'ly' ORDER BY 1", "ly_expr_idx;ly_lower_idx;ly_pkey");
    try both("INSERT INTO ly VALUES (0, 1, 'Q@x', 1), (0, 2, 'q@X', 2), (0, 3, 'r', 3)");
    try rejectsBoth("INSERT INTO ly VALUES (0, 4, 's', 3)", error.PrimaryKeyViolation);
    try agreeIndexed("SELECT id FROM ly WHERE lower(email) = 'q@x'", true);
    try expect(&with, "SELECT id FROM ly WHERE lower(email) = 'q@x' ORDER BY id", "1;2");
    try rejectsBoth("INSERT INTO ly VALUES (0, 5, 'big', 214748365)", error.IntegerOverflow);
    try expect(&with, "SELECT count(*) FROM ly", "3");
    try valid(&with, "ly");
    try valid(&replica, "ly");
    try replicated("SELECT z, id, email, a FROM ly ORDER BY id");
    try both("DROP TABLE ly");
    try both("DROP TABLE lx");
}

/// Index elements with a COLLATE clause (collations lane: every supported
/// collation orders by code point) are expression elements the key
/// program orders: a WHERE or ORDER BY with the same collation walks them,
/// one with the column's own collation does not, lower() follows the
/// clause's C ctype, and UNIQUE ones are checked. Checked against native
/// PostgreSQL 18.7.
fn collatedElements() !void {
    try both("CREATE TABLE cx (id INT PRIMARY KEY, name TEXT)");
    try both("INSERT INTO cx VALUES (1, 'É'), (2, 'é'), (3, 'b'), (4, 'B'), (5, 'a'), (6, NULL), (7, 'Éa')");
    try primary("CREATE INDEX cx_c ON cx (name COLLATE \"C\")");
    try primary("CREATE INDEX cx_l ON cx (lower(name COLLATE \"C\"))");
    for ([_][2][]const u8{
        .{ "SELECT id FROM cx WHERE name COLLATE \"C\" = 'b' ORDER BY id", "3" },
        .{ "SELECT id, name FROM cx ORDER BY name COLLATE \"C\", id LIMIT 3", "4|B;5|a;3|b" },
        .{ "SELECT id FROM cx WHERE lower(name COLLATE \"C\") = 'É' ORDER BY id", "1" },
        .{ "SELECT id FROM cx WHERE lower(name) = 'é' ORDER BY id", "1;2" },
        .{ "SELECT id FROM cx WHERE lower(name COLLATE \"C\") > 'b' ORDER BY id", "1;2;7" },
    }) |case| try expect(&with, case[0], case[1]);
    try agreeIndexed("SELECT id FROM cx WHERE name COLLATE \"C\" = 'b'", true);
    try agreeIndexed("SELECT id, name FROM cx ORDER BY name COLLATE \"C\" LIMIT 3", true);
    try agreeIndexed("SELECT id FROM cx WHERE lower(name COLLATE \"C\") > 'b'", true);
    try agreeIndexed("SELECT id FROM cx WHERE name = 'b'", false);
    try agreeIndexed("SELECT id FROM cx WHERE lower(name) = 'é'", false);
    try rejectsBoth("CREATE UNIQUE INDEX cx_u ON cx (lower(name COLLATE \"C\"))", error.PrimaryKeyViolation);
    try both("CREATE UNIQUE INDEX cx_u2 ON cx (name COLLATE \"C\")");
    try rejectsBoth("INSERT INTO cx VALUES (8, 'b')", error.PrimaryKeyViolation);
    try valid(&with, "cx");
    try valid(&replica, "cx");
    try replicated("SELECT id, name FROM cx ORDER BY id");
    try both("DROP TABLE cx");
}

/// Privileges are checked before any row is read, whatever the access
/// path: an UPDATE or DELETE through an index needs SELECT on the columns
/// its WHERE reads, as on a scan (42501). Checked against native
/// PostgreSQL 18.7.
fn dmlPrivileges() !void {
    try both("CREATE TABLE pv (id INT PRIMARY KEY, a INT, c TEXT)");
    try both("INSERT INTO pv SELECT g, g % 10, 'x' FROM generate_series(1, 50) g");
    try primary("CREATE INDEX pv_a ON pv (a)");
    try both("CREATE ROLE w6p_r");
    try both("GRANT UPDATE (c) ON pv TO w6p_r");
    try both("SET ROLE w6p_r");
    try rejectsBoth("UPDATE pv SET c = 'z' WHERE a = 3", error.InsufficientPrivilege);
    try rejectsBoth("DELETE FROM pv WHERE a = 3", error.InsufficientPrivilege);
    try both("RESET ROLE");
    try both("GRANT SELECT (a) ON pv TO w6p_r");
    try both("SET ROLE w6p_r");
    try modify("UPDATE pv SET c = 'z' WHERE a = 3", true, "SELECT 1");
    try both("RESET ROLE");
    try expect(&with, "SELECT count(*) FROM pv WHERE c = 'z'", "5");
    try agree("SELECT id, a, c FROM pv ORDER BY id");
    try replicated("SELECT id, a, c FROM pv ORDER BY id");
    try both("REVOKE ALL ON pv FROM w6p_r");
    try both("DROP TABLE pv");
    try both("DROP ROLE w6p_r");
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    try dmlPrivileges();
    try collatedElements();
    try expressionCatalog();
    try uniqueExpressions();
    try alterFamilies();
    try expressionIndexes();
    try expressionAlter();
    try dmlPaths();
    try dmlConcurrent();
    try dmlTriggersAndFamilies();
    try conflictArbiters();
    var buffer: [512]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"sql-planner\",\"pass\":true,\"assertions\":{d},\"statements\":{d}}}\n", .{ assertions, statements });
    std.debug.print("{s}", .{report});
}
