//! Data-modifying statements whose source query outgrows the query
//! workspace (work_rows): INSERT ... SELECT and CREATE TABLE AS read their
//! source in windows of its first FROM item within one statement, under
//! one snapshot. Every statement runs on a database with a 64-row
//! workspace and on a reference whose workspace holds the whole source;
//! the tables must agree (count, sums and extremes over every column).
//! Also: statement atomicity (unique and row-security violations deep in
//! the source, ROLLBACK), BEFORE ROW triggers with nested statements,
//! serial defaults and nextval in the source, ON CONFLICT across windows,
//! the Halloween problem (the same table as source and target), and a
//! replica built only from the change records must match.
const std = @import("std");
const sql = @import("sql");

const rows = 3000;
const Raw = sql.Database(.{ .tables = 18, .columns = 10, .rows_per_table = 8192,
    .versions_per_table = 16384, .result_rows = 8, .work_rows = 64,
    .text_bytes = 32, .transactions = 4, .tx_writes = 16384 });
const Ref = sql.Database(.{ .tables = 18, .columns = 10, .rows_per_table = 8192,
    .versions_per_table = 16384, .result_rows = 8, .work_rows = 8192,
    .text_bytes = 32, .transactions = 4, .tx_writes = 16384 });
var db: Raw = .{};
var rep: Raw = .{};
var ref: Ref = .{};
var result: Raw.Result = .{};
var rep_result: Raw.Result = .{};
var ref_result: Ref.Result = .{};
var scratch: Raw.ReplayScratch = .{};
var record: [1 << 20]u8 = undefined;
var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.DmlStreamContractFailed;
}

/// Runs `source` on the windowed database (through a change record that
/// the replica applies) and on the reference: both succeed with the same
/// row count. Returns the windows the statement read its source in.
fn both(source: []const u8) !usize {
    var used: usize = 0;
    db.executeChanges(source, &result, &record, &used, null, null) catch |err| {
        std.debug.print("windowed database refused {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    const windows = db.dml_source_windows;
    if (used != 0) try rep.applyChangeRecord(record[0..used], &scratch);
    ref.execute(source, &ref_result) catch |err| {
        std.debug.print("reference refused {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try check(result.affected_rows == ref_result.affected_rows);
    return windows;
}

/// A statement both databases refuse with `expected`.
fn bothFail(source: []const u8, expected: anyerror) !void {
    var used: usize = 0;
    if (db.executeChanges(source, &result, &record, &used, null, null)) |_| {
        std.debug.print("windowed database accepted {s}\n", .{source});
        return error.ExpectedFailure;
    } else |err| {
        if (err != expected) std.debug.print("windowed database: {s} for {s}\n", .{ @errorName(err), source });
        try check(err == expected);
    }
    if (ref.execute(source, &ref_result)) |_| return error.ExpectedFailure else |err| try check(err == expected);
}

const Line = struct { bytes: [256]u8 = undefined, len: usize = 0 };
fn render(cells: anytype, count: usize, line: *Line) !void {
    var writer = std.Io.Writer.fixed(&line.bytes);
    for (cells[0..count], 0..) |*cell, index| {
        if (index != 0) try writer.writeAll("|");
        switch (cell.*) {
            .null_value => try writer.writeAll("NULL"),
            .integer => |n| try writer.print("{d}", .{n}),
            .boolean => |b| try writer.writeAll(if (b) "t" else "f"),
            .text => |*t| try writer.writeAll(t.slice()),
            .numeric => try writer.writeAll("<numeric>"),
            else => return error.UnexpectedCellKind,
        }
    }
    line.len = writer.end;
}

/// Count, sums and extremes of table `name` (id int, v text, g int).
fn fingerprintQuery(name: []const u8, buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "SELECT count(*), sum(id), sum(g), sum(length(v)), sum((id % 997) * length(v)), min(v), max(v), min(id), max(id) FROM {s}", .{name});
}

/// The table agrees on the windowed database, its replica and the
/// reference. Returns its row count.
fn same(name: []const u8) !i64 {
    var buffer: [256]u8 = undefined;
    const query = try fingerprintQuery(name, &buffer);
    try db.execute(query, &result);
    try rep.execute(query, &rep_result);
    try ref.execute(query, &ref_result);
    var a: Line = .{};
    var b: Line = .{};
    var c: Line = .{};
    try render(&result.rows[0].cells, result.column_count, &a);
    try render(&rep_result.rows[0].cells, rep_result.column_count, &b);
    try render(&ref_result.rows[0].cells, ref_result.column_count, &c);
    if (!std.mem.eql(u8, a.bytes[0..a.len], c.bytes[0..c.len]) or !std.mem.eql(u8, a.bytes[0..a.len], b.bytes[0..b.len]))
        std.debug.print("{s}\n  windowed {s}\n  replica  {s}\n  ref      {s}\n", .{ name, a.bytes[0..a.len], b.bytes[0..b.len], c.bytes[0..c.len] });
    try check(std.mem.eql(u8, a.bytes[0..a.len], c.bytes[0..c.len]));
    try check(std.mem.eql(u8, a.bytes[0..a.len], b.bytes[0..b.len]));
    return result.rows[0].cells[0].integer;
}

/// One row of values, the same on all three databases.
fn sameScalar(query: []const u8) !bool {
    try db.execute(query, &result);
    try rep.execute(query, &rep_result);
    try ref.execute(query, &ref_result);
    var a: Line = .{};
    var b: Line = .{};
    var c: Line = .{};
    try render(&result.rows[0].cells, result.column_count, &a);
    try render(&rep_result.rows[0].cells, rep_result.column_count, &b);
    try render(&ref_result.rows[0].cells, ref_result.column_count, &c);
    return std.mem.eql(u8, a.bytes[0..a.len], c.bytes[0..c.len]) and std.mem.eql(u8, a.bytes[0..a.len], b.bytes[0..b.len]);
}

// ---- A test embedder's memory for sorted row slots ----------------------
const Grants = struct {
    entries: [2][8192]u32 = undefined,
    used: [2]bool = @splat(false),
    charged: usize = 0,
    budget: usize = 0,
    acquired: usize = 0,
};
var grants: Grants = .{};
fn acquire(context: ?*anyopaque, count: usize) ?[]u32 {
    const g: *Grants = @ptrCast(@alignCast(context.?));
    if (count > 8192 or g.charged + count > g.budget) return null;
    for (&g.used, 0..) |*used, index| if (!used.*) {
        used.* = true;
        g.charged += count;
        g.acquired += 1;
        return g.entries[index][0..count];
    };
    return null;
}
fn release(context: ?*anyopaque, entries: []u32) void {
    const g: *Grants = @ptrCast(@alignCast(context.?));
    for (&g.entries, &g.used) |*block, *used| if (used.* and block[0..].ptr == entries.ptr) {
        used.* = false;
        g.charged -= entries.len;
        return;
    };
    unreachable;
}
const memory: Raw.ResultOrderMemory = .{ .context = &grants, .acquire = &acquire, .release = &release };

fn scalar(source: []const u8) !i64 {
    try db.execute(source, &result);
    return result.rows[0].cells[0].integer;
}

fn schema(source: []const u8) !void {
    _ = try both(source);
}

pub fn main() !void {
    for ([_][]const u8{ "a", "b", "b2", "b3", "u", "s", "s2", "tr", "r", "r2", "w" }) |name| {
        var buffer: [128]u8 = undefined;
        try schema(try std.fmt.bufPrint(&buffer, "CREATE TABLE {s} (id int PRIMARY KEY, v text, g int)", .{name}));
    }

    // generate_series as the source: windows of the series.
    var windows = try both("INSERT INTO a SELECT i, 'row ' || i, i % 7 FROM generate_series(1, 3000) i");
    try check(windows > 1);
    try check(try same("a") == rows);

    // A base table with WHERE and expressions.
    windows = try both("INSERT INTO b SELECT id, v || '/b', g * 3 FROM a WHERE g <> 3");
    try check(windows > 1);
    try check(try same("b") == rows - 429);

    // Joins after the first item: a primary-key probe and a LEFT JOIN.
    windows = try both("INSERT INTO b2 SELECT a.id, b.v, a.g FROM a JOIN b ON b.id = a.id");
    try check(windows > 1);
    try check(try same("b2") == rows - 429);
    windows = try both("INSERT INTO b3 SELECT a.id, b.v, a.g FROM a LEFT JOIN b ON b.id = a.id");
    try check(windows > 1);
    try check(try same("b3") == rows);

    // CREATE TABLE AS from a table and from a series.
    windows = try both("CREATE TABLE c AS SELECT id, v, g * 2 AS g FROM a");
    try check(windows > 1);
    try check(try same("c") == rows);
    windows = try both("CREATE TABLE e AS SELECT i AS id, 'e' || i AS v, i % 5 AS g FROM generate_series(1, 3000) i");
    try check(windows > 1);
    try check(try same("e") == rows);

    // The Halloween problem: the source is the target. No window sees a
    // row the statement wrote.
    windows = try both("INSERT INTO a SELECT id + 100000, v || '/h', g FROM a");
    try check(windows > 1);
    try check(try same("a") == 2 * rows);
    _ = try both("UPDATE a SET id = id + 1000000, g = g + 1 WHERE id > 100000");
    try check(result.affected_rows == rows);
    try check(try same("a") == 2 * rows);
    _ = try both("DELETE FROM a WHERE id > 1000000");
    try check(result.affected_rows == rows);
    try check(try same("a") == rows);

    // A unique violation deep in the source rolls the whole statement back.
    try bothFail("INSERT INTO u SELECT i % 2000, 'u' || i, 0 FROM generate_series(1, 3000) i", error.PrimaryKeyViolation);
    try check(db.dml_source_windows > 1);
    try check(try same("u") == 0);
    try bothFail("INSERT INTO u SELECT id % 2000, v, g FROM a", error.PrimaryKeyViolation);
    try check(try same("u") == 0);

    // ON CONFLICT across windows: the first row of each key wins; a key
    // DO UPDATE meets twice is 21000 even when the two are windows apart.
    windows = try both("INSERT INTO u SELECT i % 1000, 'u' || i, i FROM generate_series(1, 3000) i ON CONFLICT DO NOTHING");
    try check(windows > 1);
    try check(try same("u") == 1000);
    windows = try both("INSERT INTO u SELECT id % 1500, v, g FROM a WHERE id <= 1500 ON CONFLICT (id) DO UPDATE SET v = excluded.v, g = excluded.g + u.g");
    try check(windows > 1);
    try check(try same("u") == 1500);
    try bothFail("INSERT INTO u SELECT id % 1500, v, g FROM a ON CONFLICT (id) DO UPDATE SET v = excluded.v", error.CardinalityViolation);
    try check(try same("u") == 1500);

    // Serial defaults and nextval in the source: one value per row, in
    // order, no gap.
    try schema("CREATE TABLE q (id serial PRIMARY KEY, v text, g int DEFAULT 42)");
    windows = try both("INSERT INTO q (v) SELECT 'q' || i FROM generate_series(1, 3000) i");
    try check(windows > 1);
    try check(try same("q") == rows);
    try check(try scalar("SELECT sum(id) FROM q") == rows * (rows + 1) / 2);
    try check(try scalar("SELECT count(*) FROM q WHERE g = 42") == rows);
    try schema("CREATE SEQUENCE seq START 10");
    windows = try both("INSERT INTO s SELECT nextval('seq'), v, g FROM a");
    try check(windows > 1);
    try check(try same("s") == rows);
    try check(try scalar("SELECT max(id) - min(id) + 1 FROM s") == rows);
    try check(try scalar("SELECT nextval('seq')") == 10 + rows);
    _ = try ref.execute("SELECT nextval('seq')", &ref_result);
    windows = try both("INSERT INTO s2 SELECT nextval('seq'), 'n' || i, i FROM generate_series(1, 3000) i");
    try check(windows > 1);
    try check(try same("s2") == rows);
    try check(try scalar("SELECT min(id) FROM s2") == 11 + rows);

    // BEFORE ROW triggers run a statement of their own for every row
    // while the window's rows wait in the workspace.
    try schema("CREATE TABLE counter (n int)");
    try schema("INSERT INTO counter VALUES (0)");
    try schema("CREATE FUNCTION bump() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN UPDATE counter SET n = n + 1; NEW.v := upper(NEW.v); NEW.g := NEW.g + 1000; RETURN NEW; END$$");
    try schema("CREATE TRIGGER tr_bump BEFORE INSERT ON tr FOR EACH ROW EXECUTE FUNCTION bump()");
    windows = try both("INSERT INTO tr SELECT id, v, g FROM a");
    try check(windows > 1);
    try check(try same("tr") == rows);
    try check(try scalar("SELECT n FROM counter") == rows);
    try check(try scalar("SELECT count(*) FROM tr WHERE g >= 1000 AND v LIKE 'ROW %'") == rows);
    // A failing row deep in the source undoes every trigger's statement.
    try bothFail("INSERT INTO tr SELECT i + 5000, 'x', 1 / (3000 - i) FROM generate_series(1, 3000) i", error.DivisionByZero);
    try check(try same("tr") == rows);
    try check(try scalar("SELECT n FROM counter") == rows);

    // Row security: a USING policy filters the source in every window; a
    // WITH CHECK violation deep in the source rolls the statement back.
    try schema("CREATE ROLE app");
    try schema("GRANT ALL ON r, r2, a TO app");
    try schema("ALTER TABLE r ENABLE ROW LEVEL SECURITY");
    try schema("CREATE POLICY r_read ON r FOR SELECT USING (g <> 3)");
    try schema("CREATE POLICY r_write ON r FOR INSERT WITH CHECK (g <> 5)");
    try schema("SET ROLE app");
    windows = try both("INSERT INTO r SELECT id, v, g FROM a WHERE g <> 5");
    try check(windows > 1);
    try bothFail("INSERT INTO r SELECT id + 100000, v, g FROM a", error.InsufficientPrivilege);
    windows = try both("INSERT INTO r2 SELECT id, v, g FROM r");
    try check(windows > 1);
    try schema("RESET ROLE");
    try check(try same("r") == rows - 428);
    try check(try same("r2") == rows - 428 - 429);

    // ROLLBACK takes back every window's rows.
    {
        const slot = try db.begin();
        try db.statement(slot, "INSERT INTO w SELECT id, v, g FROM a", &result, .{});
        try check(result.affected_rows == rows);
        try check(db.dml_source_windows > 1);
        try db.statement(slot, "SELECT count(*) FROM w", &result, .{});
        try check(result.rows[0].cells[0].integer == rows);
        db.abort(slot);
        try check(try same("w") == 0);
    }

    // A lock wait deep in the source parks the statement; resumed, it
    // continues after the rows it already inserted (each row once).
    {
        _ = try db.execute("CREATE TABLE pk (id int PRIMARY KEY, v text, g int)", &result);
        const holder = try db.begin();
        try db.statement(holder, "INSERT INTO pk VALUES (2500, 'held', 0)", &result, .{});
        const waiter = try db.begin();
        const source = "INSERT INTO pk SELECT i, 'p' || i, i FROM generate_series(1, 3000) i";
        if (db.statement(waiter, source, &result, .{})) |_| return error.ExpectedPark else |err| try check(err == error.WouldBlock);
        try check(db.parked(waiter));
        db.abort(holder);
        try db.statement(waiter, source, &result, .{ .@"resume" = true });
        try check(result.affected_rows == rows);
        db.publishCommit(waiter);
        try check(try scalar("SELECT count(*) FROM pk") == rows);
        try check(try scalar("SELECT sum(id) FROM pk") == rows * (rows + 1) / 2);
        try check(try scalar("SELECT count(*) FROM pk WHERE v = 'p' || id AND g = id") == rows);
    }

    // ORDER BY: without embedder memory for the sorted row slots the
    // windowed database keeps its 54000; with it, the rows arrive in the
    // sort's order (serial values follow it), ties in scan order.
    if (db.execute("INSERT INTO w SELECT id, v, g FROM a ORDER BY id DESC", &result)) |_| return error.ExpectedFailure else |err|
        try check(err == error.WorkspaceCapacity);
    try check(try scalar("SELECT count(*) FROM w") == 0);
    grants.budget = 100;
    db.bindResultOrderMemory(&memory);
    rep.bindResultOrderMemory(&memory);
    if (db.execute("INSERT INTO w SELECT id, v, g FROM a ORDER BY id DESC", &result)) |_| return error.ExpectedFailure else |err|
        try check(err == error.WorkspaceCapacity);
    try check(grants.charged == 0);
    grants.budget = 2 * 8192;
    try schema("CREATE TABLE q2 (id serial PRIMARY KEY, v text, g int)");
    windows = try both("INSERT INTO q2 (v, g) SELECT v, id FROM a ORDER BY id DESC");
    try check(windows > 1 and grants.acquired != 0 and grants.charged == 0);
    try check(try same("q2") == rows);
    try check(try scalar("SELECT count(*) FROM q2 WHERE id + g = 3001") == rows);
    windows = try both("INSERT INTO q2 (v, g) SELECT v || '/2', g FROM a WHERE id % 3 <> 0 ORDER BY g, length(v) DESC");
    try check(windows > 1);
    try check(try same("q2") == rows + 2000);
    try check(try sameScalar("SELECT sum((id % 1009) * g), sum((id % 991) * length(v)) FROM q2"));
    windows = try both("CREATE TABLE f AS SELECT id, v, g FROM a ORDER BY v");
    try check(windows > 1 and grants.charged == 0);
    try check(try same("f") == rows);
    windows = try both("INSERT INTO w SELECT id, v, g FROM a ORDER BY g DESC, id");
    try check(windows > 1);
    try check(try same("w") == rows);
    // A volatile call in a sorted source is computed once per row: that
    // source still holds its rows whole.
    if (db.execute("INSERT INTO q2 (v, g) SELECT v, nextval('seq') FROM a ORDER BY id", &result)) |_| return error.ExpectedFailure else |err|
        try check(err == error.WorkspaceCapacity);

    for ([_][]const u8{ "a", "b", "b2", "b3", "c", "e", "f", "u", "q", "q2", "s", "s2", "tr", "r", "r2", "w" }) |name| _ = try same(name);
    std.debug.print("windowed data-modifying source contracts passed: {d} assertions\n", .{assertions});
}
