//! Statements over 600-column tables (runtime-sized schemas, step 4): CREATE
//! TABLE, ALTER TABLE ADD / DROP / RENAME / TYPE, INSERT, INSERT ... SELECT,
//! UPDATE of 300 columns, DELETE, COPY FROM, MERGE, CREATE INDEX, views and
//! nested SELECTs, each answer checked against a model of the data.
//!
//! Each statement runs on a painted stack and its high-water mark is
//! printed per statement kind. The statement column lists live in the AST
//! pool and the binders write their result in place, so the stack no
//! longer grows with the table width the way it did (255 columns needed
//! about 17 MiB in Debug for CREATE TABLE alone). The thread has the
//! default 16 MiB in every mode. Measured: 600 columns 1.7 MiB ReleaseSafe,
//! 2.4 MiB Debug; the same workload at 1600 columns (expansion_bytes 65000,
//! expr_nodes 16384) 4.1 MiB ReleaseSafe, 6.1 MiB Debug.
const std = @import("std");
const builtin = @import("builtin");
const sql = @import("sql");

const width = 600;
/// Columns of the created tables (ALTER TABLE ADD COLUMN takes one more).
const created = width - 2;
/// The last created column (renamed), the added one and the retyped one.
const last = created - 1;
const added = created;
const typed = created - 2;
const c_last = std.fmt.comptimePrint("c{d}", .{last});
const z_last = std.fmt.comptimePrint("z{d}", .{last});
const c_added = std.fmt.comptimePrint("c{d}", .{added});
const c_typed = std.fmt.comptimePrint("c{d}", .{typed});
const rows = 8;
const depth = 8;

const config: sql.Config = .{
    .tables = 16, .columns = width, .rows_per_table = 16, .work_rows = 256, .result_rows = 16,
    .text_bytes = 24, .name_bytes = 32, .integer_bits = 64, .subqueries = 24, .relations = 4,
    .expr_nodes = 8192, .expr_depth = 128, .expansion_bytes = 32768, .tx_writes = 4096,
    // Eight nested views of 600 columns (each level a full plan) take more
    // select-list entries and plan columns than the default's four.
    .statement_targets = 16 * width,
    .nulls_first_ascending = false,
};
const DB = sql.Database(config);

var db: DB = .{};
var result: DB.Result = .{};
var assertions: usize = 0;

const stack_bytes: usize = 16 << 20;
/// What is painted below the statement's caller (the thread's own start
/// frames and this harness stay above it).
const painted: usize = stack_bytes - (1 << 20);
const paint_word: usize = 0x5a5a_c3c3_5a5a_c3c3;

noinline fn paint(top: usize) void {
    var at = (@frameAddress() - 512) & ~@as(usize, 7);
    const floor = top - painted;
    while (at > floor) : (at -= 8) @as(*volatile usize, @ptrFromInt(at)).* = paint_word;
}

noinline fn used(top: usize) usize {
    var at = (top - painted + 8) & ~@as(usize, 7);
    while (at < top and @as(*volatile usize, @ptrFromInt(at)).* == paint_word) at += 8;
    return top - at;
}

/// Deepest stack per statement kind, in KiB.
const Kind = struct { label: []const u8, kib: usize = 0 };
var kinds: [32]Kind = undefined;
var kind_count: usize = 0;

fn note(label: []const u8, bytes: usize) void {
    const kib = (bytes + 1023) / 1024;
    for (kinds[0..kind_count]) |*kind| if (std.mem.eql(u8, kind.label, label)) {
        kind.kib = @max(kind.kib, kib);
        return;
    };
    kinds[kind_count] = .{ .label = label, .kib = kib };
    kind_count += 1;
}

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.WideDdlContract;
}

/// Cell k of row i (c0 is the key).
fn cell(i: usize, k: usize) i64 {
    return if (k == 0) @intCast(i) else @intCast((i * 7 + k) % 13);
}

var text: [1 << 16]u8 = undefined;
var wanted_text: [4096]u8 = undefined;
var got_text: [4096]u8 = undefined;

fn render(out: []u8) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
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
            const value = &result.row(row)[column];
            const piece = if (value.* == .null_value) "NULL" else try DB.Io.format(value, false, DB.Result.default_session, &cell_buffer);
            @memcpy(out[at..][0..piece.len], piece);
            at += piece.len;
        }
    }
    return out[0..at];
}

/// Runs `q` on a painted stack, recording its depth under `label`.
fn run(label: []const u8, q: []const u8) !void {
    const top = @frameAddress();
    paint(top);
    db.execute(q, &result) catch |err| {
        std.debug.print("wide ddl: {s} failed: {s}\n", .{ label, @errorName(err) });
        return err;
    };
    note(label, used(top));
}

fn expect(label: []const u8, q: []const u8, wanted: []const u8) !void {
    try run(label, q);
    const got = try render(&got_text);
    if (!std.mem.eql(u8, got, wanted)) {
        std.debug.print("wide ddl: {s}\n  query:  {s}\n  got:    {s}\n  wanted: {s}\n", .{ label, q[0..@min(q.len, 200)], got, wanted });
        return error.WideDdlContract;
    }
    assertions += 1;
}

fn statement(comptime f: anytype, args: anytype) []const u8 {
    var w: std.Io.Writer = .fixed(&text);
    @call(.auto, f, .{&w} ++ args) catch unreachable;
    return w.buffered();
}

fn print(comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(&wanted_text, format, args) catch unreachable;
}

fn createTable(w: *std.Io.Writer, name: []const u8) !void {
    try w.print("CREATE TABLE {s}(c0 INTEGER PRIMARY KEY", .{name});
    for (1..created) |k| try w.print(", c{d} INTEGER", .{k});
    try w.writeAll(", CONSTRAINT ");
    try w.print("{s}_small CHECK (c{d} < 100))", .{ name, created - 1 });
}

fn insertRow(w: *std.Io.Writer, name: []const u8, i: usize) !void {
    try w.print("INSERT INTO {s} VALUES ({d}", .{ name, i });
    for (1..created) |k| try w.print(", {d}", .{cell(i, k)});
    try w.writeAll(")");
}

/// UPDATE of the even columns from c2 and the added column (300
/// assignments at 600 columns) on one row.
fn updateMany(w: *std.Io.Writer, key: usize) !void {
    try w.writeAll("UPDATE t SET c2 = c2 + 1");
    var k: usize = 4;
    while (k < created - 1) : (k += 2) try w.print(", c{d} = c{d} + 1", .{ k, k });
    try w.print(", " ++ c_added ++ " = " ++ c_added ++ " + 1 WHERE c0 = {d}", .{key});
}

/// INSERT with an explicit list of every column of u.
fn insertList(w: *std.Io.Writer, i: usize) !void {
    try w.writeAll("INSERT INTO u (c0");
    for (1..created) |k| try w.print(", c{d}", .{k});
    try w.print(") VALUES ({d}", .{i});
    for (1..created) |k| try w.print(", {d}", .{cell(i, k)});
    try w.writeAll(")");
}

fn derived(w: *std.Io.Writer) !void {
    try w.writeAll("SELECT count(*), sum(c3), sum(c595) FROM ");
    for (0..depth) |_| try w.writeAll("(SELECT * FROM ");
    try w.writeAll("u");
    for (0..depth) |i| try w.print(" WHERE c0 > {d}) AS d{d}", .{ i % 3, i });
}

fn nestedIn(w: *std.Io.Writer) !void {
    try w.writeAll("SELECT count(*), sum(c595) FROM u WHERE c0 IN ");
    for (0..depth) |i| try w.print("(SELECT c0 FROM u AS s{d} WHERE c0 > {d} AND c0 IN ", .{ i, i % 2 });
    try w.writeAll("(SELECT c0 FROM u)");
    for (0..depth) |_| try w.writeAll(")");
}

var fields_text: [created][8]u8 = undefined;
var fields: [created]?[]const u8 = undefined;

fn copyRows() !void {
    const source = "COPY u FROM STDIN";
    const top = @frameAddress();
    paint(top);
    const slot = try db.begin();
    _ = try db.copyBegin(slot, source, false);
    var row: DB.Row = undefined;
    for (rows..rows + 2) |i| {
        for (0..created) |k| fields[k] = std.fmt.bufPrint(&fields_text[k], "{d}", .{cell(i, k)}) catch unreachable;
        try db.copyBuild(slot, source, &fields, &row);
        try db.copyInsert(slot, &row);
    }
    try check(try db.copyEnd(slot) == 2);
    db.publishCommit(slot);
    note("COPY FROM", used(top));
}

/// The keys of u after the MERGE.
const u_keys = [_]usize{ 0, 1, 2, 3, 4, 5, 7, 8, 9, 100, 101 };

/// Column k of u's row i after the MERGE (null: NULL).
fn uCell(i: usize, k: usize) ?i64 {
    if (k == 0) return @intCast(i);
    return switch (i) {
        // INSERT with a column list, then MERGE matched (t's row 2 had its
        // even columns raised by one).
        0...3 => if (k == 5) cell(i, 5) + 1000 else if (k == 590) cell(i, 590) + @intFromBool(i == 2) else cell(i, k),
        // MERGE not matched.
        4, 5, 7 => if (k == 5 or k == 590) cell(i, k) else null,
        // COPY FROM.
        8, 9 => cell(i, k),
        // INSERT ... SELECT c0 + 100, c2, z597 FROM t.
        100, 101 => if (k == 1) cell(i - 100, 2) else if (k == last) cell(i - 100, last) else null,
        else => unreachable,
    };
}

fn modelRows(columns: []const usize, low: usize, high: usize) ![]const u8 {
    var w: std.Io.Writer = .fixed(&wanted_text);
    var first = true;
    for (u_keys) |i| if (i >= low and i < high) {
        if (!first) try w.writeAll(";");
        first = false;
        for (columns, 0..) |k, at| {
            if (at != 0) try w.writeAll("|");
            if (uCell(i, k)) |v| try w.print("{d}", .{v}) else try w.writeAll("NULL");
        }
    };
    return w.buffered();
}

/// count(*)|sum(c3)|sum(c595) over u's keys in [low, high) (without
/// sum(c3) unless `c3`).
fn aggregate(low: usize, high: usize, c3: bool) []const u8 {
    var count: i64 = 0;
    var s3: i64 = 0;
    var s595: i64 = 0;
    for (u_keys) |i| if (i >= low and i < high) {
        count += 1;
        s3 += uCell(i, 3) orelse 0;
        s595 += uCell(i, 595) orelse 0;
    };
    return if (c3) print("{d}|{d}|{d}", .{ count, s3, s595 }) else print("{d}|{d}", .{ count, s595 });
}

fn workload() !void {
    // CREATE TABLE (width - 2 columns and a table constraint), INSERT.
    try run("CREATE TABLE", statement(createTable, .{"t"}));
    try run("CREATE TABLE", statement(createTable, .{"u"}));
    for (0..rows) |i| try run("INSERT VALUES", statement(insertRow, .{ "t", i }));
    for (0..rows / 2) |i| try run("INSERT column list", statement(insertList, .{i}));
    try expect("SELECT", "SELECT count(*), sum(c1), sum(" ++ c_last ++ ") FROM t", blk: {
        var s1: i64 = 0;
        var s_last: i64 = 0;
        for (0..rows) |i| {
            s1 += cell(i, 1);
            s_last += cell(i, last);
        }
        break :blk print("{d}|{d}|{d}", .{ rows, s1, s_last });
    });

    // ALTER TABLE: ADD (column 599), RENAME, TYPE, DROP, ADD CONSTRAINT.
    try run("ALTER ADD COLUMN", "ALTER TABLE t ADD COLUMN " ++ c_added ++ " INTEGER DEFAULT 7");
    try expect("SELECT", "SELECT c0, " ++ c_last ++ ", " ++ c_added ++ " FROM t WHERE c0 = 3", print("3|{d}|7", .{cell(3, last)}));
    try run("ALTER RENAME COLUMN", "ALTER TABLE t RENAME COLUMN " ++ c_last ++ " TO " ++ z_last);
    try expect("SELECT", "SELECT " ++ z_last ++ " FROM t WHERE c0 = 4", print("{d}", .{cell(4, last)}));
    try run("ALTER TYPE", "ALTER TABLE t ALTER COLUMN " ++ c_typed ++ " TYPE BIGINT");
    try expect("SELECT", "SELECT " ++ c_typed ++ ", " ++ c_typed ++ " * 1000000000000 FROM t WHERE c0 = 5", print("{d}|{d}", .{ cell(5, typed), cell(5, typed) * 1000000000000 }));
    try run("ALTER DROP COLUMN", "ALTER TABLE t DROP COLUMN c1");
    try expect("SELECT", "SELECT count(*) FROM information_schema.columns WHERE table_name = 't'", print("{d}", .{created}));
    try run("ALTER ADD CONSTRAINT", "ALTER TABLE t ADD CONSTRAINT t_c2 CHECK (c2 >= 0)");
    try check(db.execute("UPDATE t SET c2 = -1 WHERE c0 = 1", &result) == error.CheckViolation);

    // UPDATE of 300 columns, DELETE.
    try run("UPDATE half the columns", statement(updateMany, .{2}));
    try expect("SELECT", "SELECT c2, c4, c300, " ++ c_typed ++ ", " ++ c_added ++ " FROM t WHERE c0 = 2", print("{d}|{d}|{d}|{d}|8", .{ cell(2, 2) + 1, cell(2, 4) + 1, cell(2, 300) + 1, cell(2, typed) + 1 }));
    try run("DELETE", "DELETE FROM t WHERE c0 = 6");
    try expect("SELECT", "SELECT count(*) FROM t", print("{d}", .{rows - 1}));

    // INSERT ... SELECT, COPY FROM.
    try run("INSERT SELECT", "INSERT INTO u (c0, c1, " ++ c_last ++ ") SELECT c0 + 100, c2, " ++ z_last ++ " FROM t WHERE c0 < 2");
    try expect("SELECT", "SELECT c0, c1, c2, " ++ c_last ++ " FROM u WHERE c0 >= 100 ORDER BY c0", print("100|{d}|NULL|{d};101|{d}|NULL|{d}", .{ cell(0, 2), cell(0, last), cell(1, 2), cell(1, last) }));
    try copyRows();
    try expect("SELECT", "SELECT c0, c1, " ++ c_last ++ " FROM u WHERE c0 >= 8 AND c0 < 100 ORDER BY c0", print("8|{d}|{d};9|{d}|{d}", .{ cell(8, 1), cell(8, last), cell(9, 1), cell(9, last) }));

    // MERGE: matched rows of u (0..3) get t's c5 + 1000 and c590, t's
    // other rows (4, 5, 7) are inserted with only c0, c5 and c590.
    try run("MERGE", "MERGE INTO u USING t ON u.c0 = t.c0 WHEN MATCHED THEN UPDATE SET c5 = t.c5 + 1000, c590 = t.c590 WHEN NOT MATCHED THEN INSERT (c0, c5, c590) VALUES (t.c0, t.c5, t.c590)");
    try expect("SELECT", "SELECT c0, c5, c590 FROM u WHERE c0 < 8 ORDER BY c0", try modelRows(&.{ 0, 5, 590 }, 0, 8));

    // CREATE INDEX on wide columns, read through it.
    try run("CREATE INDEX", "CREATE INDEX u_wide ON u (c590, c595)");
    try expect("SELECT", "SELECT c0 FROM u WHERE c590 = 2 AND c595 >= 0 ORDER BY c0", blk: {
        var w: std.Io.Writer = .fixed(&wanted_text);
        var first = true;
        for (u_keys) |i| if (uCell(i, 590) == 2 and uCell(i, 595) != null) {
            if (!first) try w.writeAll(";");
            first = false;
            try w.print("{d}", .{i});
        };
        break :blk w.buffered();
    });

    // Views and nested SELECTs over the wide rows: the view chain keeps
    // 1 <= c0 < 100, the derived tables c0 > 2, the IN chain c0 > 1.
    try run("CREATE VIEW", "CREATE VIEW v0 AS SELECT * FROM u WHERE c0 < 100");
    var buffer: [128]u8 = undefined;
    for (1..depth) |i| try run("CREATE VIEW", try std.fmt.bufPrint(&buffer, "CREATE VIEW v{d} AS SELECT * FROM v{d} WHERE c0 >= {d}", .{ i, i - 1, i % 2 }));
    try expect("SELECT view x8", "SELECT count(*), sum(c3), sum(c595) FROM v7", aggregate(1, 100, true));
    try expect("SELECT derived x8", statement(derived, .{}), aggregate(3, 1000, true));
    try expect("SELECT IN x8", statement(nestedIn, .{}), aggregate(2, 1000, false));
    try run("DROP VIEW", "DROP VIEW v7");
    try run("DROP TABLE", "DROP TABLE t");
}

fn body() !void {
    try workload();
    std.debug.print("wide ddl, {d} columns, {s}, {d} MiB thread; deepest stack per statement:\n", .{ width, @tagName(builtin.mode), stack_bytes >> 20 });
    for (kinds[0..kind_count]) |*kind| std.debug.print("  {s:<24} {d} KiB\n", .{ kind.label, kind.kib });
    std.debug.print("wide ddl contract: {d} assertions\n", .{assertions});
}

fn runOn(outcome: *anyerror!void) void {
    outcome.* = body();
}

pub fn main() !void {
    var outcome: anyerror!void = {};
    const thread = try std.Thread.spawn(.{ .stack_size = stack_bytes }, runOn, .{&outcome});
    thread.join();
    return outcome;
}
