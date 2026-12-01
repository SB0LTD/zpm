//! Long chains (planner lane; docs/SQL_CAPACITY.md, "Expression depth and
//! chains"): the depth of an expression counts nesting (parentheses,
//! function arguments, subqueries), not the length of a chain of AND, OR,
//! arithmetic or `||`. Generated SQL writes WHERE clauses of hundreds of
//! predicates and long concatenations; they parse, bind and run here at
//! the default depth (64) and are bounded only by expr_nodes:
//!
//! - 1,000-operand chains of AND, OR, `+ -`, `*` and `||`, checked against
//!   values computed here;
//! - three-valued logic: NULL, FALSE and TRUE in every position of long AND
//!   and OR chains;
//! - operators applied as written, left to right: integer overflow where
//!   the written order overflows, mixed types resolved step by step, mixed
//!   chains with parentheses;
//! - chains through the binder's rewrites and the executor's operators
//!   (WHERE over a table, join conditions, grouping, IN lists merged from
//!   OR chains);
//! - nesting past expr_depth is still refused, with the message that names
//!   the limit.
//!
//! The contract is one of the 4 MiB stack gates (Debug and ReleaseSafe).
const std = @import("std");
const sql = @import("sql");

const config: sql.Config = .{
    .tables = 4,
    .columns = 8,
    .rows_per_table = 512,
    .work_rows = 1024,
    .result_rows = 512,
    .text_bytes = 256,
    .expr_nodes = 8192,
    .expr_depth = 64,
    .relations = 4,
    .subqueries = 128,
};
const DB = sql.Database(config);
var db: DB = .{};
var r: DB.Result = .{};
var checks: usize = 0;
var phase: []const u8 = "setup";
var verbose = false;
var text: [1 << 17]u8 = undefined;
var len: usize = 0;

fn check(ok: bool) !void {
    checks += 1;
    if (!ok) {
        std.debug.print("chains assertion {d} failed in {s}\n", .{ checks, phase });
        return error.ChainsContractFailed;
    }
}

fn run(source: []const u8) !void {
    if (verbose) std.debug.print("{s}: {d} bytes\n", .{ phase, source.len });
    db.execute(source, &r) catch |err| {
        const message = if (db.messages.describes(err)) db.messages.text(.message) else "";
        std.debug.print("{s}: {s}: {s} {s}\n", .{ phase, source[0..@min(source.len, 160)], @errorName(err), message });
        return err;
    };
}

fn begin(head: []const u8) void {
    len = 0;
    put(head);
}

fn put(piece: []const u8) void {
    @memcpy(text[len..][0..piece.len], piece);
    len += piece.len;
}

fn putInt(value: i64) void {
    const piece = std.fmt.bufPrint(text[len..], "{d}", .{value}) catch unreachable;
    len += piece.len;
}

fn integer() i64 {
    return r.rows[0].cells[0].integer;
}

/// The truth value of the statement's one boolean cell: null, false, true.
fn truth() ?bool {
    return switch (r.rows[0].cells[0]) {
        .null_value => null,
        .boolean => |value| value,
        else => unreachable,
    };
}

fn setup() !void {
    try run("CREATE TABLE t (id int PRIMARY KEY, a int, b int, s text)");
    var buffer: [128]u8 = undefined;
    for (0..300) |index| try run(try std.fmt.bufPrint(&buffer, "INSERT INTO t VALUES ({d}, {d}, {d}, 'v{d}')", .{ index, index % 7, index % 11, index }));
    try run("CREATE TABLE u (id int PRIMARY KEY, a int)");
    for (0..20) |index| try run(try std.fmt.bufPrint(&buffer, "INSERT INTO u VALUES ({d}, {d})", .{ index, index % 7 }));
}

const terms = 1000;

fn arithmetic() !void {
    phase = "arithmetic chain";
    // 1 + 2 - 3 + 4 - 5 ... over 1,000 terms.
    begin("SELECT 1");
    var expected: i64 = 1;
    for (2..terms + 1) |index| {
        const value: i64 = @intCast(index);
        if (index % 2 == 0) {
            put(" + ");
            expected += value;
        } else {
            put(" - ");
            expected -= value;
        }
        putInt(value);
    }
    try run(text[0..len]);
    try check(r.row_count == 1 and integer() == expected);
    // Over a column: one value per row.
    begin("SELECT sum(a");
    for (0..terms) |_| put(" + 1");
    put(") FROM t");
    try run(text[0..len]);
    var sum: i64 = 0;
    for (0..300) |index| sum += @as(i64, @intCast(index % 7)) + terms;
    try check(integer() == sum);
    phase = "multiplication chain";
    // 1,000 factors of 1 and -1: the sign of the product.
    begin("SELECT 1");
    for (0..terms) |index| put(if (index % 3 == 0) " * -1" else " * 1");
    try run(text[0..len]);
    try check(integer() == 1);
    begin("SELECT 7");
    for (0..terms) |_| put(" * 3 / 3 % 1000");
    try run(text[0..len]);
    try check(integer() == 7);
    phase = "written order";
    // Applied left to right, as written: 2147483647 + 1 overflows int4
    // whatever follows, and (1 - 1) + 2147483647 does not.
    begin("SELECT 9223372036854775807 + 1");
    for (0..100) |_| put(" - 1");
    if (db.execute(text[0..len], &r)) |_| try check(false) else |err| try check(err == error.IntegerOverflow);
    begin("SELECT 1 - 1 + 9223372036854775807");
    for (0..50) |_| put(" - 1 + 1");
    try run(text[0..len]);
    try check(integer() == 9223372036854775807);
    // The overflow is found in the run it happens in, wherever that is.
    begin("SELECT 9223372036854775800");
    for (0..40) |_| put(" + 0");
    for (0..7) |_| put(" + 1");
    try run(text[0..len]);
    try check(integer() == 9223372036854775807);
    put(" + 1");
    for (0..40) |_| put(" - 1");
    if (db.execute(text[0..len], &r)) |_| try check(false) else |err| try check(err == error.IntegerOverflow);
    // The type the chain has reached decides each operator: integer
    // division until a numeric operand joins, after the 40th term.
    begin("SELECT 7 / 2");
    for (0..40) |_| put(" + 0");
    put(" + 0.5");
    for (0..40) |_| put(" + 0");
    try run(text[0..len]);
    try check(std.mem.eql(u8, try DB.Io.format(&r.rows[0].cells[0], false, DB.Result.default_session, &format), "3.5"));
    // NULL in any run is the value of the whole chain.
    for ([_]usize{ 0, 3, 31, 32, 40, 99 }) |position| {
        begin("SELECT ");
        for (0..100) |index| {
            if (index != 0) put(" + ");
            put(if (index == position) "NULL" else "1");
        }
        put(" IS NULL FROM t WHERE id = 3");
        try run(text[0..len]);
        try check(same(truth(), true));
    }
    phase = "mixed chains";
    // Parentheses nest; chains inside them do not.
    begin("SELECT (1");
    for (0..200) |_| put(" + 1");
    put(") * (2");
    for (0..200) |_| put(" - 1");
    put(") + (");
    for (0..100) |_| put("(3 - 2) * ");
    put("5) % 1000");
    for (0..100) |_| put(" + (2 * 3 - 4)");
    try run(text[0..len]);
    // 201 * -198, then (1 * ... * 5) % 1000, then 100 times 2.
    try check(integer() == 201 * -198 + 5 + 200);
}

var format: [DB.Io.format_bytes]u8 = undefined;

fn concatenation() !void {
    phase = "concatenation chain";
    // 1,000 operands: a letter in every eighth, the empty string between
    // them (a value holds text_bytes).
    begin("SELECT 'a'");
    for (1..terms) |index| put(if (index % 8 != 0) " || ''" else if (index / 8 % 2 == 0) " || 'a'" else " || 'b'");
    try run(text[0..len]);
    const got = try DB.Io.format(&r.rows[0].cells[0], false, DB.Result.default_session, &format);
    try check(got.len == terms / 8);
    for (got, 0..) |byte, index| try check(byte == @as(u8, if (index % 2 == 0) 'a' else 'b'));
    // Mixed operand types, resolved step by step: text || integer.
    begin("SELECT length(s");
    for (0..200) |index| {
        put(" || ");
        putInt(@intCast(index % 10));
    }
    put(") FROM t WHERE id = 7");
    try run(text[0..len]);
    try check(integer() == 2 + 200);
}

/// One value of three-valued logic as SQL text: a comparison over a
/// column so nothing folds.
fn literal(value: ?bool) []const u8 {
    return if (value) |known| (if (known) "a >= 0" else "a < 0") else "a = NULL";
}

fn logic() !void {
    phase = "and chain";
    // 1,000 predicates, all true: every row. One false: none.
    begin("SELECT count(*) FROM t WHERE a >= 0");
    for (1..terms) |index| {
        put(" AND b <> ");
        putInt(@intCast(1000 + index));
    }
    try run(text[0..len]);
    try check(integer() == 300);
    for ([_]usize{ 0, 1, 31, 32, 33, 499, 998 }) |position| {
        begin("SELECT count(*) FROM t WHERE a >= 0");
        for (0..terms - 1) |index| put(if (index == position) " AND b < 0" else " AND b >= 0");
        try run(text[0..len]);
        try check(integer() == 0);
    }
    phase = "or chain";
    // 1,000 predicates of one column: an IN list of 1,000 values after the
    // binder merges them, and the same rows.
    begin("SELECT count(*) FROM t WHERE id = 1000");
    for (1..terms) |index| {
        put(" OR id = ");
        putInt(@intCast(if (index % 100 == 0) index / 100 else 1000 + index));
    }
    try run(text[0..len]);
    try check(integer() == 9);
    // And of different columns: nothing merges.
    begin("SELECT count(*) FROM t WHERE a = 100");
    for (1..terms) |index| put(if (index == 700) " OR b = 3" else if (index % 2 == 0) " OR a = 100" else " OR b = 100");
    try run(text[0..len]);
    var matching: i64 = 0;
    for (0..300) |index| matching += @intFromBool(index % 11 == 3);
    try check(integer() == matching);
    phase = "three-valued logic";
    // A chain of 200 TRUE operands with NULL, then FALSE, in every
    // position: AND is NULL with a NULL and no FALSE, FALSE with a FALSE;
    // OR of FALSE operands is NULL with a NULL and no TRUE, TRUE with one.
    const operands = 200;
    for ([_]bool{ true, false }) |conjunction| {
        const joiner: []const u8 = if (conjunction) " AND " else " OR ";
        const neutral: ?bool = conjunction;
        const deciding: ?bool = !conjunction;
        for (0..operands) |position| {
            for ([_]?bool{ null, deciding }) |special| {
                begin("SELECT ");
                for (0..operands) |index| {
                    if (index != 0) put(joiner);
                    put(literal(if (index == position) special else neutral));
                }
                put(" FROM t WHERE id = 3");
                try run(text[0..len]);
                try check(same(truth(), if (special == null) null else deciding));
            }
        }
        // A NULL and the deciding value together: the deciding value wins
        // on either side of the NULL.
        for ([_][2]usize{ .{ 5, 150 }, .{ 150, 5 }, .{ 0, 199 }, .{ 199, 0 }, .{ 31, 32 }, .{ 64, 63 } }) |pair| {
            begin("SELECT ");
            for (0..operands) |index| {
                if (index != 0) put(joiner);
                put(literal(if (index == pair[0]) null else if (index == pair[1]) deciding else neutral));
            }
            put(" FROM t WHERE id = 3");
            try run(text[0..len]);
            try check(same(truth(), deciding));
        }
    }
    // Operands are evaluated left to right up to the one that decides:
    // the division by zero after it is not reached, before it it is.
    for ([_]bool{ true, false }) |conjunction| {
        const joiner: []const u8 = if (conjunction) " AND " else " OR ";
        for ([_]bool{ true, false }) |decided_first| {
            begin("SELECT ");
            for (0..100) |_| {
                put(literal(conjunction));
                put(joiner);
            }
            put(if (decided_first) literal(!conjunction) else "1 / (a - a) = 1");
            put(joiner);
            put(if (decided_first) "1 / (a - a) = 1" else literal(!conjunction));
            for (0..100) |_| {
                put(joiner);
                put(literal(conjunction));
            }
            put(" FROM t WHERE id = 3");
            if (decided_first) {
                try run(text[0..len]);
                try check(same(truth(), !conjunction));
            } else if (db.execute(text[0..len], &r)) |_| try check(false) else |err| try check(err == error.DivisionByZero);
        }
    }
}

fn operators() !void {
    phase = "chains in operators";
    // A join condition and a grouping key that are long chains.
    begin("SELECT count(*) FROM t JOIN u ON t.a = u.a");
    for (0..100) |_| put(" AND t.id + u.id >= 0");
    try run(text[0..len]);
    try check(integer() == joinPairs());
    begin("SELECT a");
    for (0..100) |_| put(" + 1 - 1");
    put(" AS k, count(*) FROM t GROUP BY a");
    for (0..100) |_| put(" + 1 - 1");
    put(" ORDER BY k");
    try run(text[0..len]);
    try check(r.row_count == 7 and r.rows[0].cells[0].integer == 0 and r.rows[6].cells[0].integer == 6);
    // A chain as a key bound: the constant is one value, the lookup a probe.
    begin("SELECT s FROM t WHERE id = 1");
    for (0..120) |_| put(" + 1");
    try run(text[0..len]);
    try check(r.row_count == 1 and std.mem.eql(u8, try DB.Io.format(&r.rows[0].cells[0], false, DB.Result.default_session, &format), "v121"));
    // A prepared statement keeps its chain.
    begin("PREPARE long_chain (int) AS SELECT $1");
    for (0..200) |_| put(" + 2");
    try run(text[0..len]);
    try run("EXECUTE long_chain (5)");
    try check(integer() == 405);
    // Aggregates as operands, and a chain over a grouped row.
    begin("SELECT sum(a)");
    for (0..50) |_| put(" + count(*) - min(b) - 300");
    put(" FROM t");
    try run(text[0..len]);
    {
        var total: i64 = 0;
        for (0..300) |index| total += @intCast(index % 7);
        try check(integer() == total);
    }
    begin("SELECT a, count(*)");
    for (0..60) |_| put(" + max(b) - max(b)");
    put(" FROM t GROUP BY a ORDER BY a");
    for (0..60) |_| put(" + 0");
    try run(text[0..len]);
    try check(r.row_count == 7 and r.rows[0].cells[1].integer == 43 and r.rows[6].cells[1].integer == 42);
    // ORDER BY a chain, and a chain inside a call inside a chain.
    begin("SELECT id FROM t WHERE id < 5 ORDER BY 0 - id");
    for (0..80) |_| put(" - 1 + 1");
    try run(text[0..len]);
    try check(r.row_count == 5 and r.rows[0].cells[0].integer == 4 and r.rows[4].cells[0].integer == 0);
    begin("SELECT abs(0 - id");
    for (0..70) |_| put(" - 1");
    put(")");
    for (0..70) |_| put(" + abs(a - 10 - 1 - 1 - 1)");
    put(" FROM t WHERE id = 20");
    try run(text[0..len]);
    try check(integer() == 90 + 70 * 7);
    // CASE arms and their conditions.
    begin("SELECT CASE WHEN a >= 0");
    for (0..70) |_| put(" AND b >= 0");
    put(" THEN 1");
    for (0..70) |_| put(" + 1");
    put(" ELSE 0");
    for (0..70) |_| put(" - 1");
    put(" END FROM t WHERE id = 3");
    try run(text[0..len]);
    try check(integer() == 71);
    // Scalar subqueries added together: one block each, no depth.
    begin("SELECT 0");
    var counted: i64 = 0;
    for (1..71) |bound| {
        put(" + (SELECT count(*) FROM u WHERE id < ");
        putInt(@intCast(bound));
        put(")");
        counted += @intCast(@min(bound, 20));
    }
    try run(text[0..len]);
    try check(integer() == counted);
    // Statements that change rows.
    begin("UPDATE u SET a = a");
    for (0..40) |_| put(" + 2 - 1");
    put(" WHERE id >= 0");
    for (0..40) |_| put(" AND a < 1000");
    try run(text[0..len]);
    try run("SELECT sum(a) FROM u");
    {
        var total: i64 = 0;
        for (0..20) |index| total += @as(i64, @intCast(index % 7)) + 40;
        try check(integer() == total);
    }
    begin("DELETE FROM u WHERE id = 100");
    for (0..200) |index| {
        put(" OR id = ");
        putInt(@intCast(10 + index));
    }
    try run(text[0..len]);
    try run("SELECT count(*) FROM u");
    try check(integer() == 10);
}

/// Pairs of the join whose a values match: 20 rows of u over 7 values, 300
/// rows of t.
fn joinPairs() i64 {
    var pairs: i64 = 0;
    for (0..300) |left| {
        for (0..20) |right| pairs += @intFromBool(left % 7 == right % 7);
    }
    return pairs;
}

fn same(a: ?bool, b: ?bool) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.? == b.?;
}

fn nesting() !void {
    phase = "nesting";
    // Parentheses, function arguments and NOT nest: a few levels run, 80
    // are refused with the limit named. A chain inside does not add to
    // it. (Calls and NOT run 6 deep here: the engine's Debug frames for
    // a nested call are tens of KiB each, whatever the chain.)
    for ([_][2][]const u8{ .{ "(", ")" }, .{ "abs(", ")" }, .{ "NOT (", ")" } }, 0..) |pair, which| {
        for ([_]usize{ if (which == 0) 40 else 6, 80 }) |depth| {
            begin("SELECT ");
            for (0..depth) |_| put(pair[0]);
            put(if (which == 2) "a >= 0" else "a + 1 + 1 + 1");
            for (0..depth) |_| put(pair[1]);
            put(" FROM t WHERE id = 3");
            if (depth != 80) {
                try run(text[0..len]);
                try check(r.row_count == 1);
            } else if (db.execute(text[0..len], &r)) |_| try check(false) else |err| {
                try check(err == error.StatementTooComplex);
                try check(std.mem.indexOf(u8, db.messages.text(.message), "deeper than 64 (the expr_depth limit, a build option)") != null);
            }
        }
    }
    // A chain is bounded by expr_nodes alone, with its own message.
    begin("SELECT 1");
    for (0..9000) |_| put(" + 1");
    if (db.execute(text[0..len], &r)) |_| try check(false) else |err| {
        try check(err == error.StatementTooComplex);
        try check(std.mem.indexOf(u8, db.messages.text(.message), "more than 8192 expression nodes (the expr_nodes limit, a build option)") != null);
    }
}

pub fn main(init: std.process.Init) !void {
    verbose = @import("builtin").os.tag != .windows and init.minimal.args.vector.len > 1;
    try setup();
    try arithmetic();
    try concatenation();
    try logic();
    try operators();
    try nesting();
    std.debug.print("{{\"suite\":\"sql-chains\",\"pass\":true,\"assertions\":{d}}}\n", .{checks});
}
