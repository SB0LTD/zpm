//! Streamed SQL cursors (Database.CursorStream): DECLARE of a single-table
//! query keeps a scan continuation instead of its rows, so FETCH / MOVE work
//! over more rows than result_rows, work_rows and cursor_rows. Every FETCH
//! is compared with the same statements on a database large enough to keep
//! every cursor's rows (its cursors are materialized, the pre-existing path).
const std = @import("std");
const sql = @import("sql");
const Raw = sql.Database(.{ .tables = 3, .columns = 4, .rows_per_table = 160,
    .versions_per_table = 640, .result_rows = 4, .work_rows = 6, .cursors = 8, .cursor_rows = 16,
    .text_bytes = 32, .transactions = 4, .tx_writes = 512 });
const Ref = sql.Database(.{ .tables = 3, .columns = 4, .rows_per_table = 160,
    .versions_per_table = 640, .result_rows = 160, .work_rows = 160, .cursors = 8, .cursor_rows = 1280,
    .text_bytes = 32, .transactions = 4, .tx_writes = 512 });
var db: Raw = .{};
var ref: Ref = .{};
var result: Raw.Result = .{};
var ref_result: Ref.Result = .{};
var assertions: usize = 0;
fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.CursorStreamContractFailed;
}

// ---- A test embedder's memory for sorted row lists --------------------
const Grants = struct {
    entries: [8][160]u32 = undefined,
    used: [8]bool = @splat(false),
    charged: usize = 0,
    budget: usize = 4096,
};
var grants: Grants = .{};
fn acquire(context: ?*anyopaque, count: usize) ?[]u32 {
    const g: *Grants = @ptrCast(@alignCast(context.?));
    if (count > 160 or g.charged + count > g.budget) return null;
    for (&g.used, 0..) |*used, index| if (!used.*) {
        used.* = true;
        g.charged += count;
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

// ---- Row text ----------------------------------------------------------
const Text = struct { bytes: [8192]u8 = undefined, len: usize = 0 };
fn render(cells: anytype, count: usize, writer: *std.Io.Writer) !void {
    for (cells[0..count], 0..) |*cell, index| {
        if (index != 0) try writer.writeAll("|");
        switch (cell.*) {
            .null_value => try writer.writeAll("NULL"),
            .integer => |n| try writer.print("{d}", .{n}),
            .boolean => |b| try writer.writeAll(if (b) "t" else "f"),
            .text => |*t| try writer.writeAll(t.slice()),
            else => return error.UnexpectedCellKind,
        }
    }
    try writer.writeAll(";");
}
fn rowsOf(res: anytype, text: *Text) !void {
    var writer = std.Io.Writer.fixed(&text.bytes);
    for (0..res.row_count) |row| try render(res.row(row), res.column_count, &writer);
    text.len = writer.end;
}

var got: Text = .{};
var wanted: Text = .{};

/// The reference statement: NO SCROLL dropped, so the reference keeps the
/// cursor's rows (its capacities hold them all).
fn refText(source: []const u8, buffer: []u8) []const u8 {
    const marker = "NO SCROLL ";
    const at = std.mem.indexOf(u8, source, marker) orelse return source;
    @memcpy(buffer[0..at], source[0..at]);
    @memcpy(buffer[at..][0 .. source.len - at - marker.len], source[at + marker.len ..]);
    return buffer[0 .. source.len - marker.len];
}

var tx: u16 = 0;
var ref_tx: u16 = 0;

/// Runs `source` in both open transactions; FETCH rows and MOVE counts agree.
fn both(source: []const u8) !void {
    var buffer: [512]u8 = undefined;
    db.statement(tx, source, &result, .{}) catch |err| {
        std.debug.print("raw {s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    try ref.statement(ref_tx, refText(source, &buffer), &ref_result, .{});
    try rowsOf(&result, &got);
    try rowsOf(&ref_result, &wanted);
    const same = std.mem.eql(u8, got.bytes[0..got.len], wanted.bytes[0..wanted.len]) and
        result.affected_rows == ref_result.affected_rows and result.column_count == ref_result.column_count;
    if (!same) std.debug.print("{s}\n  got  {s} ({d})\n  want {s} ({d})\n", .{ source, got.bytes[0..got.len], result.affected_rows, wanted.bytes[0..wanted.len], ref_result.affected_rows });
    try check(same);
}

fn fails(source: []const u8, err: anyerror) !void {
    if (db.statement(tx, source, &result, .{})) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.ExpectedRefusal;
    } else |actual| {
        if (actual != err) std.debug.print("{s}: {s}\n", .{ source, @errorName(actual) });
        try check(actual == err);
    }
}

fn begin() !void {
    tx = try db.begin();
    ref_tx = try ref.begin();
}

fn rollback() void {
    db.abort(tx);
    ref.abort(ref_tx);
}

fn commit() void {
    db.publishCommit(tx);
    ref.publishCommit(ref_tx);
}

fn exec(source: []const u8) !void {
    try db.execute(source, &result);
    try ref.execute(source, &ref_result);
}

/// Reads `source` (a FETCH) through the protocol's result stream in
/// batches of `batch` rows; the rows are appended to `got`.
fn streamFetch(source: []const u8, batch: usize) !usize {
    var scan: Raw.ResultScan = .{};
    defer db.closeResultScan(&scan);
    try db.statementStreaming(tx, source, &result, &scan, .{});
    var writer = std.Io.Writer.fixed(&got.bytes);
    var rows: usize = 0;
    if (!scan.active) {
        for (0..result.row_count) |row| try render(result.row(row), result.column_count, &writer);
        got.len = writer.end;
        return result.row_count;
    }
    try check(scan.kind == .cursor and result.row_count == 0 and result.command == .fetch);
    var batches: usize = 0;
    while (true) {
        const done = try db.nextResultScanFor(&scan, source, &result, batch);
        try check(result.row_count <= batch and result.command == .fetch);
        for (0..result.row_count) |row| try render(result.row(row), result.column_count, &writer);
        rows += result.row_count;
        batches += 1;
        if (done) break;
        try check(batches < 400);
    }
    got.len = writer.end;
    return rows;
}

fn seed() !void {
    try exec("CREATE TABLE q(id INT PRIMARY KEY, k INT, name TEXT, v INT)");
    try exec("CREATE TABLE s(id INT PRIMARY KEY, w INT)");
    var buffer: [160]u8 = undefined;
    for (1..121) |id| {
        const k: ?usize = if (id % 11 == 0) null else id % 7;
        const name = (id * 37) % 23;
        const source = if (k) |value|
            try std.fmt.bufPrint(&buffer, "INSERT INTO q VALUES({d},{d},'n{d}',{d})", .{ id, value, name, id * 3 })
        else
            try std.fmt.bufPrint(&buffer, "INSERT INTO q VALUES({d},NULL,'n{d}',{d})", .{ id, name, id * 3 });
        try exec(source);
    }
    for (1..4) |id| {
        const source = try std.fmt.bufPrint(&buffer, "INSERT INTO s VALUES({d},{d})", .{ id, id * 10 });
        try exec(source);
    }
}

fn streamed() usize {
    return db.cursor_streams_open;
}

pub fn main() !void {
    db.bindResultOrderMemory(&memory);
    try seed();

    // ---- Many cursors in one transaction, FETCHes interleaved --------
    try begin();
    try both("DECLARE a NO SCROLL CURSOR FOR SELECT * FROM q WHERE id > 10");
    try both("DECLARE \"b\" NO SCROLL CURSOR WITHOUT HOLD FOR SELECT id, name FROM q ORDER BY name, id");
    try both("DECLARE c CURSOR FOR SELECT id, v * 2 + 1, upper(name) FROM q WHERE k = 3 OR k IS NULL");
    try both("DECLARE d NO SCROLL CURSOR FOR SELECT id, k FROM q ORDER BY k DESC NULLS LAST, id LIMIT 50");
    try both("DECLARE e CURSOR FOR SELECT id FROM q WHERE v % 2 = 0 LIMIT 37");
    try check(streamed() == 5 and db.sessionUsage().cursor_rows == 0 and grants.charged != 0);
    var round: usize = 0;
    while (round < 40) : (round += 1) {
        try both("FETCH FORWARD 3 FROM a");
        try both("FETCH \"b\"");
        try both("FETCH 2 FROM c");
        try both("FETCH FORWARD 4 FROM d");
        try both("FETCH NEXT FROM e");
        if (round % 7 == 3) {
            try both("MOVE FORWARD 5 FROM a");
            try both("MOVE 3 IN \"b\"");
        }
    }
    // The ends: no rows, and the cursors stay after their last row.
    try both("FETCH FORWARD 4 FROM a");
    try both("FETCH FORWARD 4 FROM d");
    try both("MOVE FORWARD ALL FROM e");
    try both("FETCH NEXT FROM e");
    // NO SCROLL never looks back.
    try fails("FETCH PRIOR FROM a", error.ObjectNotInPrerequisiteState);
    try fails("FETCH ABSOLUTE 1 FROM d", error.ObjectNotInPrerequisiteState);
    try fails("FETCH RELATIVE 0 FROM \"b\"", error.ObjectNotInPrerequisiteState);
    try both("CLOSE a");
    try check(streamed() == 4);
    try both("CLOSE \"b\"");
    try both("CLOSE d");
    try check(streamed() == 2);
    rollback();
    try check(streamed() == 0 and grants.charged == 0);

    // ---- More rows than any capacity in one FETCH -------------------
    try begin();
    try both("DECLARE big NO SCROLL CURSOR FOR SELECT id, name, v FROM q WHERE id % 3 <> 0");
    try fails("FETCH ALL FROM big", error.RowCapacity);
    rollback();
    try begin();
    try both("DECLARE big NO SCROLL CURSOR FOR SELECT id, name, v FROM q WHERE id % 3 <> 0");
    try both("FETCH 2 FROM big");
    try ref.statement(ref_tx, "FETCH ALL FROM big", &ref_result, .{});
    try rowsOf(&ref_result, &wanted);
    try check(ref_result.row_count > 70);
    try check(try streamFetch("FETCH ALL FROM big", 3) == ref_result.row_count);
    try check(std.mem.eql(u8, got.bytes[0..got.len], wanted.bytes[0..wanted.len]));
    // The cursor is after its last row now.
    try both("FETCH NEXT FROM big");
    try both("DECLARE big2 NO SCROLL CURSOR FOR SELECT id, name FROM q ORDER BY name DESC, id");
    try both("FETCH 4 FROM big2");
    try ref.statement(ref_tx, "FETCH FORWARD 50 FROM big2", &ref_result, .{});
    try rowsOf(&ref_result, &wanted);
    try check(try streamFetch("FETCH FORWARD 50 FROM big2", 4) == 50);
    try check(std.mem.eql(u8, got.bytes[0..got.len], wanted.bytes[0..wanted.len]));
    try both("FETCH 3 FROM big2");
    // A FETCH that fits is no stream.
    try check(try streamFetch("FETCH 2 FROM big2", 4) == 2);
    try ref.statement(ref_tx, "FETCH 2 FROM big2", &ref_result, .{});
    try rowsOf(&ref_result, &wanted);
    try check(std.mem.eql(u8, got.bytes[0..got.len], wanted.bytes[0..wanted.len]));
    try ref.statement(ref_tx, "FETCH ALL FROM big2", &ref_result, .{});
    try rowsOf(&ref_result, &wanted);
    _ = try streamFetch("FETCH ALL FROM big2", 2);
    try check(std.mem.eql(u8, got.bytes[0..got.len], wanted.bytes[0..wanted.len]));
    commit();
    try check(streamed() == 0 and grants.charged == 0);

    // ---- Scrolling a streamed cursor (it reads its scan again) ------
    try begin();
    try both("DECLARE sc SCROLL CURSOR FOR SELECT id, v FROM q WHERE k <> 1");
    try both("DECLARE so CURSOR FOR SELECT id, name FROM q ORDER BY v DESC");
    try check(streamed() == 2);
    for ([_][]const u8{ "sc", "so" }) |name| {
        var buffer: [80]u8 = undefined;
        inline for (.{ "FETCH NEXT FROM {s}", "FETCH FORWARD 3 FROM {s}", "FETCH PRIOR FROM {s}", "FETCH LAST FROM {s}",
            "FETCH {s}", "FETCH BACKWARD 3 FROM {s}", "FETCH ABSOLUTE -4 FROM {s}", "FETCH RELATIVE -2 FROM {s}",
            "FETCH RELATIVE 0 FROM {s}", "FETCH FIRST FROM {s}", "FETCH ABSOLUTE 0 FROM {s}", "FETCH ABSOLUTE 50 FROM {s}",
            "MOVE BACKWARD ALL FROM {s}", "MOVE ABSOLUTE 20 FROM {s}", "FETCH 1 FROM {s}", "FETCH -1 FROM {s}",
            "MOVE FORWARD 500 FROM {s}", "FETCH BACKWARD 2 FROM {s}", "MOVE RELATIVE -3 FROM {s}", "FETCH FORWARD 0 FROM {s}",
            "FETCH ABSOLUTE 999 FROM {s}", "FETCH RELATIVE -1 FROM {s}", "MOVE ABSOLUTE -1 FROM {s}", "FETCH NEXT FROM {s}" }) |form| {
            try both(try std.fmt.bufPrint(&buffer, form, .{name}));
        }
    }
    // First steps that need the row count before the scan reached its end.
    try both("DECLARE f1 SCROLL CURSOR FOR SELECT id FROM q WHERE k <> 2");
    try both("FETCH LAST FROM f1");
    try both("FETCH PRIOR FROM f1");
    try both("DECLARE f2 CURSOR FOR SELECT id, name FROM q ORDER BY name, id");
    try both("FETCH ABSOLUTE -7 FROM f2");
    try both("FETCH NEXT FROM f2");
    try both("DECLARE f3 SCROLL CURSOR FOR SELECT id FROM q WHERE id > 3");
    try both("MOVE ABSOLUTE -1 FROM f3");
    try both("FETCH NEXT FROM f3");
    try both("DECLARE f4 SCROLL CURSOR FOR SELECT id FROM q WHERE id < 100");
    try both("FETCH BACKWARD 2 FROM f4");
    try both("MOVE ABSOLUTE 98 FROM f4");
    try both("FETCH NEXT FROM f4");
    try both("FETCH NEXT FROM f4");
    rollback();
    try check(streamed() == 0 and grants.charged == 0);

    // ---- WHERE CURRENT OF on a streamed cursor ----------------------
    try begin();
    try both("DECLARE u NO SCROLL CURSOR FOR SELECT id, v FROM q WHERE id > 5");
    try fails("UPDATE q SET v = 0 WHERE CURRENT OF u", error.InvalidCursorState);
    round = 0;
    while (round < 25) : (round += 1) {
        try both("FETCH FORWARD 3 FROM u");
        try both("UPDATE q SET v = -v WHERE CURRENT OF u");
        try both("MOVE 1 FROM u");
        try both("DELETE FROM q WHERE CURRENT OF u");
    }
    // The cursor reads its snapshot: rows it already passed changed, the
    // rest it returns as they were.
    try both("FETCH FORWARD 4 FROM u");
    try both("SELECT count(*), sum(v) FROM q");
    try both("MOVE FORWARD ALL FROM u");
    try fails("DELETE FROM q WHERE CURRENT OF u", error.InvalidCursorState);
    // A sorted scan is not simply updatable.
    try both("DECLARE uo NO SCROLL CURSOR FOR SELECT id FROM q ORDER BY v");
    try both("FETCH uo");
    try fails("DELETE FROM q WHERE CURRENT OF uo", error.InvalidCursorState);
    // A scroll cursor's current row after looking back.
    try both("DECLARE us SCROLL CURSOR FOR SELECT id, v FROM q WHERE id < 40");
    try both("MOVE 2 FROM us");
    try both("FETCH FORWARD 4 FROM us");
    try both("FETCH BACKWARD 2 FROM us");
    try both("UPDATE q SET v = 1000 WHERE CURRENT OF us");
    try both("FETCH ABSOLUTE 2 FROM us");
    try both("DELETE FROM q WHERE CURRENT OF us");
    try both("SELECT count(*), sum(v), sum(id * v) FROM q WHERE id < 40");
    // Same-session DDL on a table an open streamed cursor reads.
    try fails("DROP TABLE q", error.ObjectInUse);
    commit();
    try check(streamed() == 0 and grants.charged == 0);
    try begin();
    try both("SELECT count(*), sum(v), sum(id) FROM q");
    rollback();
    // A cursor that is no simple scan (an aggregate) still holds the
    // relations its query reads: same-session DDL on one is 55006
    // (CheckTableNotInUse; the portal keeps them referenced).
    try begin();
    try both("DECLARE agg CURSOR FOR SELECT count(*) FROM q");
    try both("FETCH 1 FROM agg");
    try fails("TRUNCATE q", error.ObjectInUse);
    rollback();

    // ---- Snapshot isolation against other transactions' commits ----
    try begin();
    try both("DECLARE iso NO SCROLL CURSOR FOR SELECT id, name, v FROM q WHERE id > 2");
    try both("DECLARE iso2 NO SCROLL CURSOR FOR SELECT id, v FROM q ORDER BY v, id");
    try both("FETCH 3 FROM iso");
    try both("FETCH 3 FROM iso2");
    {
        // Another session commits on the streamed database only.
        var other: Raw.Result = .{};
        try db.execute("UPDATE q SET v = -1, name = 'changed' WHERE id % 3 = 0", &other);
        try db.execute("DELETE FROM q WHERE id % 5 = 0", &other);
        try db.execute("INSERT INTO q VALUES (500, 1, 'new', 7)", &other);
        // Reclamation keeps every version a streamed cursor reads.
        db.reclaimForValues();
        try db.execute("VACUUM q", &other);
    }
    round = 0;
    while (round < 40) : (round += 1) {
        try both("FETCH FORWARD 3 FROM iso");
        try both("FETCH FORWARD 2 FROM iso2");
    }
    try both("FETCH ALL FROM iso");
    rollback();
    try check(streamed() == 0 and grants.charged == 0);
    // Bring the reference to the same data.
    try ref.execute("UPDATE q SET v = -1, name = 'changed' WHERE id % 3 = 0", &ref_result);
    try ref.execute("DELETE FROM q WHERE id % 5 = 0", &ref_result);
    try ref.execute("INSERT INTO q VALUES (500, 1, 'new', 7)", &ref_result);

    // ---- Release: CLOSE, COMMIT, ROLLBACK, ROLLBACK TO, CLOSE ALL --
    try begin();
    try both("DECLARE r1 NO SCROLL CURSOR FOR SELECT id FROM q ORDER BY name");
    try db.savepoint(tx, "s");
    try ref.savepoint(ref_tx, "s");
    try both("DECLARE r2 NO SCROLL CURSOR FOR SELECT id FROM q ORDER BY v");
    try both("DECLARE r3 NO SCROLL CURSOR FOR SELECT id FROM q");
    try check(streamed() == 3);
    _ = try db.rollbackTo(tx, "s");
    _ = try ref.rollbackTo(ref_tx, "s");
    try check(streamed() == 1);
    try fails("FETCH r2", error.PortalNotFound);
    try both("FETCH r1");
    try both("DECLARE r4 NO SCROLL CURSOR FOR SELECT id FROM q ORDER BY k, id");
    try both("CLOSE ALL");
    try check(streamed() == 0 and grants.charged == 0 and db.sessionUsage().cursors == 0);
    // Cursor slots and their text bytes are reused many times over.
    round = 0;
    while (round < 100) : (round += 1) {
        try both("DECLARE again NO SCROLL CURSOR FOR SELECT id, name FROM q WHERE id > 100 ORDER BY name");
        try both("FETCH 2 FROM again");
        try both("CLOSE again");
    }
    rollback();
    try check(streamed() == 0 and grants.charged == 0);

    // ---- Materialized fallbacks keep their rows ---------------------
    try begin();
    // A join, FOR UPDATE, WITH HOLD and a query without a table (a join
    // scrolls only when declared SCROLL: ExecSupportsBackwardScan).
    try both("DECLARE j SCROLL CURSOR FOR SELECT q.id, s.w FROM q JOIN s ON s.id = q.k WHERE q.id < 9");
    try both("DECLARE f CURSOR FOR SELECT id FROM s FOR UPDATE");
    try both("DECLARE h CURSOR WITH HOLD FOR SELECT id, w FROM s");
    try both("DECLARE one CURSOR FOR SELECT 1, 'x'");
    try check(streamed() == 0 and db.sessionUsage().cursor_rows != 0);
    try both("FETCH 2 FROM j");
    try both("FETCH BACKWARD 1 FROM j");
    try both("FETCH f");
    try both("UPDATE s SET w = w + 1 WHERE CURRENT OF f");
    try both("FETCH ALL FROM h");
    try both("FETCH ALL FROM one");
    // Too few rows for the pool's share: a small default cursor keeps its
    // rows, and so does an ORDER BY without memory for its row list.
    try both("DECLARE small CURSOR FOR SELECT id FROM s");
    try check(streamed() == 0);
    grants.budget = 0;
    if (db.statement(tx, "DECLARE big CURSOR FOR SELECT id FROM q ORDER BY v", &result, .{})) |_| return error.ExpectedRefusal else |err|
        try check(err == error.WorkspaceCapacity or err == error.ProgramLimitExceeded or err == error.RowCapacity);
    grants.budget = 4096;
    rollback();

    // ---- A FROM-less query runs at its first FETCH ------------------
    // DECLARE starts the portal without running it (PortalStart): FETCH
    // computes the row, so its error comes there, and a portal that failed
    // cannot run again after ROLLBACK TO (PostgreSQL 18.7 transactions.out:
    // portal "c" cannot be run, 55000).
    tx = try db.begin();
    _ = try db.statement(tx, "DECLARE lazy CURSOR FOR SELECT 1 / (random() * 0)::int", &result, .{});
    try check(db.sessionUsage().cursor_rows == 0);
    _ = try db.statement(tx, "DECLARE two CURSOR FOR SELECT 7, 'x'", &result, .{});
    try db.savepoint(tx, "s");
    try fails("FETCH lazy", error.DivisionByZero);
    _ = try db.rollbackTo(tx, "s");
    try fails("FETCH lazy", error.ObjectNotInPrerequisiteState);
    _ = try db.rollbackTo(tx, "s");
    _ = try db.statement(tx, "FETCH ALL FROM two", &result, .{});
    try check(result.row_count == 1 and result.column_count == 2 and result.row(0)[0] == .integer and result.row(0)[0].integer == 7);
    db.abort(tx);

    // ---- A row error of a table cursor belongs to its FETCH ---------
    // transactions.sql: DECLARE c CURSOR FOR SELECT unique2/0 FROM tenk1
    // ORDER BY unique2 succeeds, FETCH fails, the portal is dead then.
    tx = try db.begin();
    _ = try db.statement(tx, "DECLARE late CURSOR FOR SELECT id / 0 FROM q ORDER BY id", &result, .{});
    try db.savepoint(tx, "s");
    try fails("FETCH 10 FROM late", error.DivisionByZero);
    _ = try db.rollbackTo(tx, "s");
    try fails("FETCH 10 FROM late", error.ObjectNotInPrerequisiteState);
    db.abort(tx);
    std.debug.print("{{\"suite\":\"sql-cursor-stream\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
}
