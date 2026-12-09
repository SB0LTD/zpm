//! Statement-bound result scans (ResultScan `.query`): single-table SELECTs
//! with WHERE, expression targets, LIMIT and ORDER BY that match more rows
//! than work_rows and return more than result_rows, compared with the same
//! statements on a database large enough to run them bounded.
const std = @import("std");
const sql = @import("sql");
const Raw = sql.Database(.{ .tables = 2, .columns = 4, .rows_per_table = 128,
    .versions_per_table = 512, .result_rows = 3, .work_rows = 4,
    .text_bytes = 32, .transactions = 4, .tx_writes = 256 });
const Ref = sql.Database(.{ .tables = 2, .columns = 4, .rows_per_table = 128,
    .versions_per_table = 512, .result_rows = 128, .work_rows = 128,
    .text_bytes = 32, .transactions = 4, .tx_writes = 256 });
var db: Raw = .{};
var ref: Ref = .{};
var result: Raw.Result = .{};
var ref_result: Ref.Result = .{};
var assertions: usize = 0;
fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.ResultStreamQueryContractFailed;
}

// ---- A test embedder's memory for sorted row lists --------------------
const Grants = struct {
    entries: [4][128]u32 = undefined,
    used: [4]bool = @splat(false),
    charged: usize = 0,
    budget: usize = 1024,
    acquired: usize = 0,
};
var grants: Grants = .{};
fn acquire(context: ?*anyopaque, count: usize) ?[]u32 {
    const g: *Grants = @ptrCast(@alignCast(context.?));
    if (count > 128 or g.charged + count > g.budget) return null;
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

// ---- Row text ----------------------------------------------------------
const Line = struct { bytes: [160]u8 = undefined, len: usize = 0 };
fn render(cells: anytype, count: usize, line: *Line) !void {
    var writer = std.Io.Writer.fixed(&line.bytes);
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
    line.len = writer.end;
}

var expected: [128]Line = undefined;
var expected_count: usize = 0;
var got: [128]Line = undefined;
var got_count: usize = 0;

fn reference(source: []const u8) !void {
    try ref.execute(source, &ref_result);
    expected_count = ref_result.row_count;
    for (0..expected_count) |row| try render(&ref_result.rows[row].cells, ref_result.column_count, &expected[row]);
}

/// Streams `source` in batches of at most `batch` rows; `between` runs
/// after the first batch.
fn stream(source: []const u8, batch: usize, between: ?*const fn () anyerror!void) !void {
    const slot = try db.begin();
    defer db.abort(slot);
    var scan: Raw.ResultScan = .{};
    defer db.closeResultScan(&scan);
    try db.statementStreaming(slot, source, &result, &scan, .{});
    try check(scan.active and scan.kind == .query and result.row_count == 0);
    got_count = 0;
    var batches: usize = 0;
    while (true) {
        const done = try db.nextResultScanFor(&scan, source, &result, batch);
        try check(result.row_count <= batch);
        for (0..result.row_count) |row| {
            try check(got_count < got.len);
            try render(&result.rows[row].cells, result.column_count, &got[got_count]);
            got_count += 1;
        }
        batches += 1;
        if (batches == 1) if (between) |run| try run();
        if (done) break;
        try check(batches < 512);
    }
    try check(scan.total == got_count);
}

fn lineLess(_: void, a: Line, b: Line) bool {
    return std.mem.lessThan(u8, a.bytes[0..a.len], b.bytes[0..b.len]);
}

/// Same rows in the same order (`ordered`) or as the same multiset.
fn same(ordered: bool) !void {
    try check(got_count == expected_count);
    if (!ordered) {
        std.mem.sort(Line, got[0..got_count], {}, lineLess);
        std.mem.sort(Line, expected[0..expected_count], {}, lineLess);
    }
    for (got[0..got_count], expected[0..expected_count]) |*a, *b| try check(std.mem.eql(u8, a.bytes[0..a.len], b.bytes[0..b.len]));
}

fn compare(source: []const u8, ordered: bool) !void {
    try reference(source);
    // Every statement here returns more rows than result_rows.
    try check(expected_count > 3);
    try stream(source, 3, null);
    try same(ordered);
    // A caller batch smaller than the result.
    try stream(source, 2, null);
    try same(ordered);
}

fn both(source: []const u8) !void {
    try db.execute(source, &result);
    try ref.execute(source, &ref_result);
}

/// Commits between batches of the first scan of `q` (another session).
fn concurrentWrites() !void {
    var other: Raw.Result = .{};
    try db.execute("UPDATE q SET v = -1, name = 'changed' WHERE id % 3 = 0", &other);
    try db.execute("DELETE FROM q WHERE id % 5 = 0", &other);
    try db.execute("INSERT INTO q VALUES (500, 1, 'new', 7)", &other);
}

fn dropWaits() !void {
    const other = try db.begin();
    var other_result: Raw.Result = .{};
    if (db.statement(other, "DROP TABLE q", &other_result, .{})) |_| return error.ExpectedLockWait else |err|
        try check(err == error.WouldBlock);
    db.abort(other);
}

pub fn runTests() !void {
    db.bindResultOrderMemory(&memory);
    try both("CREATE TABLE q(id INT PRIMARY KEY, k INT, name TEXT, v INT)");
    var buffer: [160]u8 = undefined;
    for (1..121) |id| {
        const k: ?usize = if (id % 11 == 0) null else id % 7;
        const name = (id * 37) % 23;
        const source = if (k) |value|
            try std.fmt.bufPrint(&buffer, "INSERT INTO q VALUES({d},{d},'n{d}',{d})", .{ id, value, name, id * 3 })
        else
            try std.fmt.bufPrint(&buffer, "INSERT INTO q VALUES({d},NULL,'n{d}',{d})", .{ id, name, id * 3 });
        try both(source);
    }
    // Bounded, these exceed work_rows (the original failures).
    if (db.execute("SELECT * FROM q WHERE id > 0", &result)) |_| return error.ExpectedCapacity else |err|
        try check(err == error.WorkspaceCapacity or err == error.ProgramLimitExceeded);

    // WHERE, plain and expression targets, LIMIT.
    try compare("SELECT * FROM q WHERE id > 0", false);
    try compare("SELECT id, name FROM q WHERE id > 10 AND k <> 2", false);
    try compare("SELECT id, v * 2 + 1, name || '!', upper(name) FROM q WHERE k = 3 OR k IS NULL", false);
    try compare("SELECT id, k IS NULL, v FROM q WHERE v % 2 = 0 LIMIT 37", false);
    // ORDER BY: int and text keys, ASC / DESC, NULLs either end, ties,
    // expression keys, with and without LIMIT.
    try compare("SELECT * FROM q ORDER BY v", true);
    try compare("SELECT * FROM q ORDER BY name, id", true);
    try compare("SELECT * FROM q ORDER BY name DESC, id DESC", true);
    try compare("SELECT id, k FROM q ORDER BY k, id", true);
    try compare("SELECT id, k FROM q ORDER BY k DESC, id", true);
    try compare("SELECT id, k FROM q ORDER BY k NULLS FIRST, id DESC LIMIT 40", true);
    try compare("SELECT id, k FROM q WHERE k IS NULL OR k > 4 ORDER BY k DESC NULLS LAST, id", true);
    try compare("SELECT id, v % 10, name FROM q ORDER BY v % 10, id", true);
    try compare("SELECT id, name FROM q WHERE id > 20 ORDER BY lower(name) DESC, id LIMIT 60", true);
    // Pure ties: the key sequence and the rows agree.
    try compare("SELECT name, k FROM q ORDER BY name", false);
    {
        try stream("SELECT name FROM q ORDER BY name", 3, null);
        for (1..got_count) |row| try check(!lineLess({}, got[row], got[row - 1]));
    }
    try check(grants.charged == 0 and grants.acquired != 0);

    // Commits between batches are invisible to the scan's snapshot.
    for ([_][]const u8{ "SELECT id, name, v FROM q WHERE id > 1", "SELECT id, name, v FROM q ORDER BY name DESC, id" }, 0..) |source, index| {
        try reference(source);
        try stream(source, 3, &concurrentWrites);
        try same(index == 1);
        try check(grants.charged == 0);
        // Restore the shared data for the next statement.
        try db.execute("DELETE FROM q", &result);
        try db.execute("DELETE FROM q", &result);
        for (1..121) |id| {
            const k: ?usize = if (id % 11 == 0) null else id % 7;
            const name = (id * 37) % 23;
            const source_row = if (k) |value|
                try std.fmt.bufPrint(&buffer, "INSERT INTO q VALUES({d},{d},'n{d}',{d})", .{ id, value, name, id * 3 })
            else
                try std.fmt.bufPrint(&buffer, "INSERT INTO q VALUES({d},NULL,'n{d}',{d})", .{ id, name, id * 3 });
            db.execute(source_row, &result) catch |err| {
                // Slot reuse can need compaction; the rows are back once
                // the reclaimable versions are gone.
                if (err != error.RowCapacity) return err;
                db.reclaimForValues();
                try db.execute(source_row, &result);
            };
        }
    }
    try compare("SELECT * FROM q WHERE id > 0", false);

    // DROP from another transaction waits for the scan's transaction.
    try reference("SELECT id FROM q WHERE v > 30 ORDER BY id DESC");
    try stream("SELECT id FROM q WHERE v > 30 ORDER BY id DESC", 3, &dropWaits);
    try same(true);

    // A batch binds exactly the statement it started with; a change of
    // its output in the same transaction is refused.
    {
        const slot = try db.begin();
        var scan: Raw.ResultScan = .{};
        try db.statementStreaming(slot, "SELECT * FROM q WHERE id > 0", &result, &scan, .{});
        try check(scan.kind == .query);
        if (db.nextResultScanFor(&scan, "SELECT * FROM q WHERE id > 1", &result, 3)) |_| return error.ExpectedRefusal else |err|
            try check(err == error.ObjectNotInPrerequisiteState);
        _ = try db.nextResultScanFor(&scan, "SELECT * FROM q WHERE id > 0", &result, 3);
        try check(result.row_count == 3 and result.column_count == 4);
        var other: Raw.Result = .{};
        try db.statement(slot, "ALTER TABLE q DROP COLUMN v", &other, .{});
        if (db.nextResultScanFor(&scan, "SELECT * FROM q WHERE id > 0", &result, 3)) |_| return error.ExpectedRefusal else |err|
            try check(err == error.ObjectNotInPrerequisiteState);
        db.closeResultScan(&scan);
        db.abort(slot);
    }

    // Without memory for its row list an ORDER BY runs bounded (refused
    // past work_rows, as before); a refusing embedder does the same.
    grants.budget = 0;
    if (db.execute("SELECT * FROM q ORDER BY v", &result)) |_| return error.ExpectedCapacity else |err|
        try check(err == error.WorkspaceCapacity or err == error.ProgramLimitExceeded);
    {
        const slot = try db.begin();
        var scan: Raw.ResultScan = .{};
        if (db.statementStreaming(slot, "SELECT * FROM q ORDER BY v", &result, &scan, .{})) |_| return error.ExpectedCapacity else |err|
            try check(err == error.WorkspaceCapacity or err == error.ProgramLimitExceeded);
        try check(!scan.active);
        db.abort(slot);
    }
    grants.budget = 1024;
    db.bindResultOrderMemory(null);
    {
        const slot = try db.begin();
        var scan: Raw.ResultScan = .{};
        if (db.statementStreaming(slot, "SELECT * FROM q ORDER BY v", &result, &scan, .{})) |_| return error.ExpectedCapacity else |err|
            try check(err == error.WorkspaceCapacity or err == error.ProgramLimitExceeded);
        db.abort(slot);
    }
    db.bindResultOrderMemory(&memory);
    // Unfinished scans give their memory back when closed.
    {
        const slot = try db.begin();
        var scan: Raw.ResultScan = .{};
        try db.statementStreaming(slot, "SELECT * FROM q ORDER BY name", &result, &scan, .{});
        try check(grants.charged != 0);
        _ = try db.nextResultScanFor(&scan, "SELECT * FROM q ORDER BY name", &result, 3);
        db.closeResultScan(&scan);
        try check(grants.charged == 0);
        db.abort(slot);
    }
    // Results that fit and key lookups keep the bounded executor.
    {
        const slot = try db.begin();
        var scan: Raw.ResultScan = .{};
        try db.statementStreaming(slot, "SELECT * FROM q WHERE id = 7", &result, &scan, .{});
        try check(!scan.active and result.row_count == 1);
        try db.statementStreaming(slot, "SELECT * FROM q ORDER BY v LIMIT 2", &result, &scan, .{});
        try check(!scan.active and result.row_count == 2);
        db.abort(slot);
    }
    std.debug.print("statement-bound result scan contracts passed: {d} assertions\n", .{assertions});
}
