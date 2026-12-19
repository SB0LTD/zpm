//! Host function contracts (docs/SQL_HOST_FUNCTIONS.md): functions the
//! embedding program defines through Database.setHostFunctions. Scalars in
//! plain statements, with their type taken from context (a comparison,
//! arithmetic, LIMIT, an INSERT column) or text, every argument kind, a
//! host error with its message, calls from SQL and PL/pgSQL routines and
//! from trigger functions (PERFORM), aggregates over groups (NULL inputs,
//! FILTER, DISTINCT, ORDER BY, an empty group, a failing step), and names
//! no hook takes (42883). The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 16, .columns = 8, .rows_per_table = 32, .name_bytes = 32, .text_bytes = 256, .nulls_first_ascending = false, .integer_bits = 64, .transactions = 4, .sequences = 4, .expr_nodes = 512, .routines = 16, .triggers = 8, .routine_depth = 16, .nested_statements = 8, .work_rows = 256 });

var assertions: usize = 0;
var db: DB = .{};

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("host-functions contract failed at assertion {d}\n", .{assertions});
        std.debug.dumpCurrentStackTrace(.{ .first_address = @returnAddress() });
        return error.HostFunctionsContractFailed;
    }
}

var text_buffer: [16384]u8 = undefined;
var query_values: [DB.Result.value_bytes]u8 = undefined;
var result_slot: DB.Result = .{};

fn render(result: *const DB.Result) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| {
        if (row != 0) {
            text_buffer[at] = ';';
            at += 1;
        }
        for (0..result.column_count) |column| {
            if (column != 0) {
                text_buffer[at] = '|';
                at += 1;
            }
            const cell = &result.row(row)[column];
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
            @memcpy(text_buffer[at..][0..text.len], text);
            at += text.len;
        }
    }
    return text_buffer[0..at];
}

fn query(source: []const u8) !*DB.Result {
    const result = &result_slot;
    result.* = .{};
    result.bindValueMemory(&query_values);
    db.execute(source, result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    return result;
}

fn run(source: []const u8) !void {
    _ = try query(source);
}

fn expect(source: []const u8, wanted: []const u8) !void {
    const got = try render(try query(source));
    if (!std.mem.eql(u8, got, wanted)) std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ source, got, wanted });
    try check(std.mem.eql(u8, got, wanted));
}

fn fails(source: []const u8, wanted: anyerror) !void {
    const result = &result_slot;
    result.* = .{};
    result.bindValueMemory(&query_values);
    if (db.execute(source, result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidStatementAccepted;
    } else |err| {
        if (err != wanted) std.debug.print("{s}: {s} (wanted {s})\n", .{ source, @errorName(err), @errorName(wanted) });
        try check(err == wanted);
    }
}

/// The result's column `index` has this type OID.
fn columnType(source: []const u8, index: usize, oid: u32) !void {
    const result = try query(source);
    const got = sql.typeOid(result.column_types[index]);
    if (got != oid) std.debug.print("{s}: column {d} type {d} (wanted {d})\n", .{ source, index, got, oid });
    try check(got == oid);
}

// ---- the host ---------------------------------------------------------------

const Id = enum(u16) { twice, greet, kind, fail, note, count_args, my_sum, my_count, my_concat, bad_step };

/// Calls `note` saw, as `a,b;` text.
var notes: [1024]u8 = undefined;
var notes_len: usize = 0;
var out_text: [512]u8 = undefined;
/// Folds in progress (one word of state each: an index here, plus one).
var sums: [8]i64 = undefined;
var sum_used: [8]bool = @splat(false);
var concat_text: [8][256]u8 = undefined;
var concat_len: [8]usize = undefined;
var finals: usize = 0;
var calls: usize = 0;

fn resolve(ptr: *anyopaque, name: []const u8, args: usize) ?sql.HostFunction {
    _ = ptr;
    const Entry = struct { name: []const u8, id: Id, args: ?usize, aggregate: bool = false, result: sql.Type = .unknown };
    const table = [_]Entry{
        .{ .name = "twice", .id = .twice, .args = 1 },
        .{ .name = "greet", .id = .greet, .args = 1, .result = .text },
        .{ .name = "kind", .id = .kind, .args = 1, .result = .text },
        .{ .name = "fail", .id = .fail, .args = 0 },
        .{ .name = "note", .id = .note, .args = null },
        .{ .name = "count_args", .id = .count_args, .args = null, .result = .int8 },
        .{ .name = "my_sum", .id = .my_sum, .args = 1, .aggregate = true, .result = .int8 },
        .{ .name = "my_count", .id = .my_count, .args = 1, .aggregate = true },
        .{ .name = "my_concat", .id = .my_concat, .args = 2, .aggregate = true },
        .{ .name = "bad_step", .id = .bad_step, .args = 1, .aggregate = true },
    };
    for (table) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.name, name)) continue;
        if (entry.args) |wanted| if (wanted != args) continue;
        return .{ .id = @intFromEnum(entry.id), .aggregate = entry.aggregate, .result = entry.result };
    }
    return null;
}

fn call(ptr: *anyopaque, id: u16, args: []const sql.HostValue, out: *sql.HostResult) sql.Error!void {
    _ = ptr;
    calls += 1;
    switch (@as(Id, @enumFromInt(id))) {
        .twice => out.value = switch (args[0]) {
            .integer => |i| .{ .integer = i * 2 },
            .float => |f| .{ .float = f * 2 },
            else => .null_value,
        },
        .greet => {
            const name = switch (args[0]) {
                .text => |s| s,
                else => "nobody",
            };
            const text = std.fmt.bufPrint(&out_text, "hello {s}", .{name}) catch return error.TextCapacity;
            out.value = .{ .text = text };
        },
        .kind => {
            const text = switch (args[0]) {
                .null_value => "null",
                .integer => |i| std.fmt.bufPrint(&out_text, "integer {d}", .{i}) catch return error.TextCapacity,
                .float => |f| std.fmt.bufPrint(&out_text, "float {d}", .{f}) catch return error.TextCapacity,
                .text => |s| std.fmt.bufPrint(&out_text, "text {s}", .{s}) catch return error.TextCapacity,
                .bytes => |b| std.fmt.bufPrint(&out_text, "bytes {d}", .{b.len}) catch return error.TextCapacity,
                .numeric => |s| std.fmt.bufPrint(&out_text, "numeric {s}", .{s}) catch return error.TextCapacity,
            };
            out.value = .{ .text = text };
        },
        .fail => {
            out.message = "the host says no";
            return error.RaiseException;
        },
        .note => {
            for (args, 0..) |arg, index| {
                if (index != 0) append(",");
                switch (arg) {
                    .null_value => append("NULL"),
                    .integer => |i| {
                        var digits: [24]u8 = undefined;
                        append(std.fmt.bufPrint(&digits, "{d}", .{i}) catch "?");
                    },
                    .text => |s| append(s),
                    else => append("?"),
                }
            }
            append(";");
            out.value = .{ .integer = 1 };
        },
        .count_args => out.value = .{ .integer = @intCast(args.len) },
        else => return error.UndefinedFunction,
    }
}

fn append(bytes: []const u8) void {
    @memcpy(notes[notes_len..][0..bytes.len], bytes);
    notes_len += bytes.len;
}

fn fold(state: *u64) usize {
    if (state.* == 0) {
        const slot = std.mem.indexOfScalar(bool, &sum_used, false).?;
        sum_used[slot] = true;
        sums[slot] = 0;
        concat_len[slot] = 0;
        state.* = slot + 1;
    }
    return @intCast(state.* - 1);
}

fn step(ptr: *anyopaque, id: u16, state: *u64, args: []const sql.HostValue, out: *sql.HostResult) sql.Error!void {
    _ = ptr;
    const slot = fold(state);
    switch (@as(Id, @enumFromInt(id))) {
        .my_sum => switch (args[0]) {
            .integer => |i| sums[slot] += i,
            else => {},
        },
        .my_count => sums[slot] += 1,
        .my_concat => {
            const text = switch (args[0]) {
                .text => |s| s,
                .null_value => "~",
                else => "?",
            };
            if (concat_len[slot] != 0) {
                const separator = switch (args[1]) {
                    .text => |s| s,
                    else => "",
                };
                @memcpy(concat_text[slot][concat_len[slot]..][0..separator.len], separator);
                concat_len[slot] += separator.len;
            }
            @memcpy(concat_text[slot][concat_len[slot]..][0..text.len], text);
            concat_len[slot] += text.len;
        },
        .bad_step => {
            sums[slot] += 1;
            if (sums[slot] == 2) {
                out.message = "second row refused";
                return error.RaiseException;
            }
        },
        else => return error.UndefinedFunction,
    }
}

fn final(ptr: *anyopaque, id: u16, state: *u64, out: *sql.HostResult) sql.Error!void {
    _ = ptr;
    finals += 1;
    // An empty group: no state was ever made.
    if (state.* == 0) {
        out.value = if (@as(Id, @enumFromInt(id)) == .my_count) .{ .integer = 0 } else .null_value;
        return;
    }
    const slot: usize = @intCast(state.* - 1);
    sum_used[slot] = false;
    switch (@as(Id, @enumFromInt(id))) {
        .my_sum, .my_count, .bad_step => out.value = .{ .integer = sums[slot] },
        .my_concat => {
            @memcpy(out_text[0..concat_len[slot]], concat_text[slot][0..concat_len[slot]]);
            out.value = .{ .text = out_text[0..concat_len[slot]] };
        },
        else => return error.UndefinedFunction,
    }
}

var host_state: u8 = 0;
const hook: sql.HostFunctionHook = .{ .ptr = &host_state, .resolve = &resolve, .call = &call, .step = &step, .final = &final };

// ---- contracts --------------------------------------------------------------

fn scalars() !void {
    try run("CREATE TABLE t (id INT PRIMARY KEY, name TEXT, v INT)");
    try run("INSERT INTO t VALUES (1, 'ann', 10), (2, 'bob', NULL), (3, 'cy', 30)");
    // Type from context, else text.
    try expect("SELECT twice(21)", "42");
    try columnType("SELECT twice(21)", 0, 25);
    try expect("SELECT twice(21) + 1", "43");
    try expect("SELECT id FROM t WHERE twice(id) = 4", "2");
    try expect("SELECT id FROM t ORDER BY id LIMIT twice(1)", "1;2");
    try expect("SELECT twice(v) FROM t ORDER BY id", "20;NULL;60");
    // Under a built-in aggregate (sum / avg: numeric), quoted names.
    try expect("SELECT sum(twice(v)), avg(twice(v)), max(twice(v)) FROM t", "80|40.0000000000000000|60");
    try expect("SELECT \"twice\"(3), \"TWICE\"(4)", "6|8");
    // A declared result type.
    try expect("SELECT greet(name) FROM t ORDER BY id", "hello ann;hello bob;hello cy");
    try expect("SELECT id FROM t WHERE greet(name) = 'hello cy'", "3");
    try expect("SELECT count_args(), count_args(1, 'a', NULL)", "0|3");
    try columnType("SELECT count_args()", 0, 20);
    // Every argument kind.
    try expect("SELECT kind(NULL), kind(7), kind(true), kind(2.5::float8)", "null|integer 7|integer 1|float 2.5");
    try expect("SELECT kind('x'), kind('\\x0102'::bytea), kind(1.50::numeric), kind(DATE '2020-01-02')", "text x|bytes 2|numeric 1.50|text 2020-01-02");
    // The host's value into an INSERT column, and in a CHECK-free UPDATE.
    try run("INSERT INTO t VALUES (4, greet('dee'), twice(20))");
    try expect("SELECT name, v FROM t WHERE id = 4", "hello dee|40");
    try run("UPDATE t SET v = twice(v) WHERE id = 1");
    try expect("SELECT v FROM t WHERE id = 1", "20");
    // Evaluated every time, never folded.
    const before = calls;
    try expect("SELECT count(*) FROM t WHERE twice(1) = 2", "4");
    try check(calls - before >= 4);
    // A host error, with its message.
    try fails("SELECT fail()", error.RaiseException);
    const report = db.errorReport(error.RaiseException) orelse return check(false);
    try check(std.mem.indexOf(u8, report.text(.message), "the host says no") != null);
    // Names nobody takes, and argument counts the host refuses.
    try fails("SELECT nosuch(1)", error.UndefinedFunction);
    try fails("SELECT twice(1, 2)", error.UndefinedFunction);
    try fails("SELECT twice(1) OVER ()", error.UndefinedFunction);
    // A qualified name is never the host's.
    try fails("SELECT public.twice(1)", error.UndefinedFunction);
}

fn routines() !void {
    try run("CREATE FUNCTION plus_twice(x int) RETURNS int LANGUAGE sql AS $$SELECT twice(x) + 1$$");
    try expect("SELECT plus_twice(4)", "9");
    try run("CREATE FUNCTION pl(x int) RETURNS text LANGUAGE plpgsql AS $$DECLARE r text; BEGIN PERFORM note('pl', x); r := greet('p' || x); RETURN r; END$$");
    notes_len = 0;
    try expect("SELECT pl(5)", "hello p5");
    try check(std.mem.eql(u8, notes[0..notes_len], "pl,5;"));
    // Trigger functions: PERFORM of a host function, NEW and OLD values.
    try run("CREATE TABLE watched (id INT PRIMARY KEY, label TEXT)");
    try run("CREATE FUNCTION watched_ins() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN PERFORM note('watched', NEW.id, NEW.label, 18); RETURN NULL; END$$");
    try run("CREATE TRIGGER watched_ai AFTER INSERT ON watched FOR EACH ROW EXECUTE FUNCTION watched_ins()");
    try run("CREATE FUNCTION watched_del() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN IF note('gone', OLD.id) = 1 THEN RETURN OLD; END IF; RETURN NULL; END$$");
    try run("CREATE TRIGGER watched_bd BEFORE DELETE ON watched FOR EACH ROW EXECUTE FUNCTION watched_del()");
    notes_len = 0;
    try run("INSERT INTO watched VALUES (1, 'a'), (2, NULL)");
    try check(std.mem.eql(u8, notes[0..notes_len], "watched,1,a,18;watched,2,NULL,18;"));
    notes_len = 0;
    try run("DELETE FROM watched WHERE id = 2");
    try check(std.mem.eql(u8, notes[0..notes_len], "gone,2;"));
    try expect("SELECT id FROM watched", "1");
    // A failing host call inside a trigger fails the statement (atomic).
    try run("CREATE FUNCTION watched_upd() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN PERFORM fail(); RETURN NEW; END$$");
    try run("CREATE TRIGGER watched_bu BEFORE UPDATE ON watched FOR EACH ROW EXECUTE FUNCTION watched_upd()");
    try fails("UPDATE watched SET label = 'b'", error.RaiseException);
    try expect("SELECT label FROM watched", "a");
}

fn aggregates() !void {
    try run("CREATE TABLE g (k INT, v INT, s TEXT)");
    try run("INSERT INTO g VALUES (1, 1, 'a'), (1, 2, 'b'), (2, 5, 'c'), (2, NULL, NULL), (2, 5, 'd')");
    try expect("SELECT my_sum(v) FROM g", "13");
    try columnType("SELECT my_sum(v) FROM g", 0, 20);
    try expect("SELECT k, my_sum(v), my_count(v) FROM g GROUP BY k ORDER BY k", "1|3|2;2|10|3");
    // An undeclared aggregate result is text.
    try columnType("SELECT my_count(v) FROM g", 0, 25);
    try expect("SELECT my_sum(DISTINCT v) FROM g", "8");
    try expect("SELECT my_count(v) FILTER (WHERE k = 2) FROM g", "3");
    try expect("SELECT my_concat(s, '-' ORDER BY s DESC) FROM g WHERE k = 2", "~-d-c");
    try expect("SELECT k FROM g GROUP BY k HAVING my_sum(v) > 5", "2");
    // An empty input: final with no state.
    try expect("SELECT my_sum(v), my_count(v) FROM g WHERE k = 9", "NULL|0");
    try check(std.mem.indexOfScalar(bool, &sum_used, true) == null);
    // A failing step: the statement fails, final still releases the state.
    const finals_before = finals;
    try fails("SELECT bad_step(v) FROM g", error.RaiseException);
    try check(finals == finals_before + 1);
    try check(std.mem.indexOfScalar(bool, &sum_used, true) == null);
    try fails("SELECT my_sum(v) OVER () FROM g", error.UnsupportedStatement);
    // In a subquery, a derived table and INSERT ... SELECT.
    try expect("SELECT (SELECT my_sum(v) FROM g WHERE g.k = 1)", "3");
    try expect("SELECT x.total FROM (SELECT k, my_sum(v) AS total FROM g GROUP BY k) AS x ORDER BY x.k", "3;10");
    try run("CREATE TABLE totals (k INT, total BIGINT)");
    try run("INSERT INTO totals SELECT k, my_sum(v) FROM g GROUP BY k");
    try expect("SELECT k, total FROM totals ORDER BY k", "1|3;2|10");
}

/// Side effects: one call per row and evaluation, whatever the statement.
fn sideEffects() !void {
    try run("CREATE TABLE once (id INT PRIMARY KEY, n INT)");
    try run("INSERT INTO once VALUES (1, 0), (2, 0), (3, 0)");
    notes_len = 0;
    try expect("SELECT note('s', id) FROM once ORDER BY id", "1;1;1");
    try check(std.mem.eql(u8, notes[0..notes_len], "s,1;s,2;s,3;"));
    notes_len = 0;
    try run("UPDATE once SET n = note('u', id) WHERE id < 3");
    try check(std.mem.eql(u8, notes[0..notes_len], "u,1;u,2;"));
    notes_len = 0;
    try run("INSERT INTO once SELECT id + 10, note('i', id) FROM once WHERE id = 3");
    try check(std.mem.eql(u8, notes[0..notes_len], "i,3;"));
    notes_len = 0;
    try run("DELETE FROM once WHERE note('d', id) = 1 AND id > 10");
    try expect("SELECT count(*) FROM once", "3");
    // A row source bounded by a host value (LIMIT f(?)) feeding
    // host-typed columns, as an embedding's array helpers do.
    try expect("WITH idx (i) AS (SELECT i FROM generate_series(0, 9) AS s (i) ORDER BY i LIMIT twice(2)) SELECT i, greet('n' || i) FROM idx", "0|hello n0;1|hello n1;2|hello n2;3|hello n3");
    // A sub-select's undecided output is text, as an untyped literal's.
    try expect("SELECT id FROM once WHERE id::text IN (SELECT twice(i) FROM (VALUES (1), (3)) AS v (i)) ORDER BY id", "2");
}

fn withoutHook() !void {
    db.setHostFunctions(null);
    try fails("SELECT twice(1)", error.UndefinedFunction);
    try fails("SELECT my_sum(v) FROM g", error.UndefinedFunction);
    db.setHostFunctions(&hook);
    try expect("SELECT twice(2)", "4");
}

pub fn main() !void {
    db.setHostFunctions(&hook);
    try scalars();
    try routines();
    try aggregates();
    try sideEffects();
    try withoutHook();
    std.debug.print("host-functions: {d} assertions\n", .{assertions});
}
