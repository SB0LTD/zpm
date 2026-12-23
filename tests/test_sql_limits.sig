//! Named limits (planner lane; docs/SQL_CAPACITY.md, "What a refusal
//! says"): a statement refused for a capacity (SQLSTATE 54000 or 54001)
//! says which limit it met and which option raises it. Every limit a
//! statement can meet in the parser, the binder and the executor is
//! provoked here in a small configuration, at its edge where it has one:
//! the largest statement that fits runs, one more is refused with the
//! error it always had, no SQLSTATE override, and a message that names
//! the right option. A site that stops recording its limit fails here.
const std = @import("std");
const sql = @import("sql");

const config: sql.Config = .{
    .tables = 4,
    .columns = 6,
    .projection_columns = 8,
    .list_keys = 6,
    .rows_per_table = 256,
    .work_rows = 32,
    .result_rows = 16,
    .text_bytes = 32,
    .name_bytes = 16,
    .relations = 3,
    .subqueries = 4,
    .ctes = 2,
    .expr_nodes = 96,
    .expr_depth = 12,
    .statement_parameters = 2,
    .table_constraints = 2,
};
const DB = sql.Database(config);
var db: DB = .{};
var r: DB.Result = .{};
/// A detached read context over the same database: the read path of a
/// server's workers. It has its own workspace, of the same size.
var context: DB.ReadContext = .{};
var read: DB.Result = .{};
var checks: usize = 0;
var phase: []const u8 = "setup";
var verbose = false;
var text: [8192]u8 = undefined;

fn check(ok: bool) !void {
    checks += 1;
    if (!ok) {
        std.debug.print("limits assertion {d} failed in {s}\n", .{ checks, phase });
        return error.LimitsContractFailed;
    }
}

fn has(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

fn run(source: []const u8) !void {
    db.execute(source, &r) catch |err| {
        std.debug.print("{s}: {s}: {s}\n", .{ phase, source[0..@min(source.len, 200)], @errorName(err) });
        return err;
    };
}

/// `source` is refused with `expected`, its own SQLSTATE, and a message
/// that holds every one of `needles`.
fn refused(source: []const u8, expected: anyerror, needles: []const []const u8) !void {
    if (db.execute(source, &r)) |_| {
        std.debug.print("{s}: ran, but {s} was expected: {s}\n", .{ phase, @errorName(expected), source[0..@min(source.len, 200)] });
        return error.LimitsContractFailed;
    } else |err| {
        const message = if (db.messages.describes(err)) db.messages.text(.message) else "";
        if (verbose) std.debug.print("{s}\t{s}\t{s}\n", .{ phase, @errorName(err), message });
        var ok = err == expected and db.messages.sqlstate() == null;
        for (needles) |needle| ok = ok and has(message, needle);
        if (!ok) std.debug.print("{s}: {s}: \"{s}\"\n  for: {s}\n", .{ phase, @errorName(err), message, source[0..@min(source.len, 200)] });
        try check(ok);
    }
}

/// `head`, `count` times `piece` joined by `between`, `tail`.
fn repeated(head: []const u8, piece: []const u8, between: []const u8, count: usize, tail: []const u8) []const u8 {
    var len: usize = head.len;
    @memcpy(text[0..len], head);
    for (0..count) |index| {
        if (index != 0) {
            @memcpy(text[len..][0..between.len], between);
            len += between.len;
        }
        @memcpy(text[len..][0..piece.len], piece);
        len += piece.len;
    }
    @memcpy(text[len..][0..tail.len], tail);
    return text[0 .. len + tail.len];
}

/// `SELECT ((((1))))`, `count` deep.
fn nested(count: usize) []const u8 {
    const head = "SELECT ";
    @memcpy(text[0..head.len], head);
    @memset(text[head.len..][0..count], '(');
    text[head.len + count] = '1';
    @memset(text[head.len + count + 1 ..][0..count], ')');
    return text[0 .. head.len + 2 * count + 1];
}

/// The largest `count` for which the repeated statement runs.
fn largest(head: []const u8, piece: []const u8, between: []const u8, tail: []const u8, limit: usize) !usize {
    var count: usize = 1;
    while (count < limit) : (count += 1) {
        db.execute(repeated(head, piece, between, count, tail), &r) catch break;
    }
    try check(count > 1 and count < limit);
    return count - 1;
}

const nodes = "more than 96 expression nodes (the expr_nodes limit, a build option)";
const work = "(the work_rows limit, the --work-rows server option)";
const result = "more than 16 rows at once (the result_rows limit, the --result-rows server option)";

fn setup() !void {
    try run("CREATE TABLE t (a int PRIMARY KEY, b int, c int, d int)");
    try run("INSERT INTO t VALUES (1, 10, 100, 1000), (2, 20, 200, 2000), (3, 30, 300, 3000)");
    try run("CREATE TABLE big (id int PRIMARY KEY, v int, w int)");
    var buffer: [96]u8 = undefined;
    for (0..240) |index| try run(try std.fmt.bufPrint(&buffer, "INSERT INTO big VALUES ({d}, {d}, {d})", .{ index, index % 7, index * 31 % 101 }));
    try run("CREATE TABLE mid (id int PRIMARY KEY, v int, w int)");
    for (0..200) |index| try run(try std.fmt.bufPrint(&buffer, "INSERT INTO mid VALUES ({d}, {d}, {d})", .{ index, index % 7, index * 31 % 101 }));
}

fn expressionNodes() !void {
    // The parser: the operands of an expression, the members of an IN
    // list and the cells of VALUES all take nodes from one pool.
    phase = "expression nodes: operands";
    var fit = try largest("SELECT coalesce(", "1", ", ", ")", 200);
    try refused(repeated("SELECT coalesce(", "1", ", ", fit + 1, ")"), error.StatementTooComplex, &.{nodes});
    phase = "expression nodes: in list";
    fit = try largest("SELECT a FROM t WHERE b IN (", "7", ", ", ")", 200);
    try refused(repeated("SELECT a FROM t WHERE b IN (", "7", ", ", fit + 1, ")"), error.StatementTooComplex, &.{nodes});
    phase = "expression nodes: values";
    fit = try largest("SELECT count(*) FROM (VALUES ", "(1, 1, 1, 1, 1, 1)", ", ", ") v", 200);
    try refused(repeated("SELECT count(*) FROM (VALUES ", "(1, 1, 1, 1, 1, 1)", ", ", fit + 1, ") v"), error.StatementTooComplex, &.{nodes});
    // The binder: `*` is one node for the parser and one per column once
    // bound, so the largest statement that fits with a literal in its
    // place is refused with the star, while it is lowered.
    phase = "expression nodes: lowering";
    fit = try largest("SELECT 0 FROM t x, t y WHERE x.a IN (", "1", ", ", ")", 200);
    try refused(repeated("SELECT * FROM t x, t y WHERE x.a IN (", "1", ", ", fit, ")"), error.StatementTooComplex, &.{nodes});
}

fn statementShape() !void {
    phase = "expression depth";
    // Nesting counts: parentheses here. The length of a chain does not
    // (tests/test_sql_chains.sig): three times the limit in one chain runs.
    var deep: usize = 1;
    while (deep < 40) : (deep += 1) db.execute(nested(deep), &r) catch break;
    try check(deep > 1 and deep < 40);
    try refused(nested(deep), error.StatementTooComplex, &.{"deeper than 12 (the expr_depth limit, a build option)"});
    try run(repeated("SELECT 1", " + 1", "", 36, ""));
    try check(r.row(0)[0].integer == 37);
    phase = "relations";
    try run("SELECT count(*) FROM t x, t y, t z");
    try refused("SELECT count(*) FROM t x, t y, t z, t u", error.StatementTooComplex, &.{"more than 3 FROM items (the relations limit, a build option)"});
    phase = "targets";
    try run("SELECT 1, 2, 3, 4, 5, 6, 7, 8");
    try refused("SELECT 1, 2, 3, 4, 5, 6, 7, 8, 9", error.ColumnCapacity, &.{"more than 8 output columns (the projection_columns limit, a build option)"});
    // Bound: the columns of the FROM items through `*`.
    try run("SELECT * FROM t x, t y");
    try refused("SELECT * FROM t x, t y, t z", error.ColumnCapacity, &.{"more than 8 output columns (the projection_columns limit, a build option)"});
    phase = "grouping keys";
    try run("SELECT count(*) FROM t GROUP BY a, b, c, d, a + b, a + c");
    try refused("SELECT count(*) FROM t GROUP BY a, b, c, d, a + b, a + c, a + d", error.ColumnCapacity, &.{"more than 6 GROUP BY, ORDER BY or DISTINCT ON keys in one list (the list_keys limit, a build option)"});
    phase = "ordering keys";
    try run("SELECT a FROM t ORDER BY a, b, c, d, a + b, a + c");
    try refused("SELECT a FROM t ORDER BY a, b, c, d, a + b, a + c, a + d", error.ColumnCapacity, &.{"more than 6 GROUP BY, ORDER BY or DISTINCT ON keys in one list (the list_keys limit, a build option)"});
    phase = "table columns";
    try refused("CREATE TABLE wide (c1 int, c2 int, c3 int, c4 int, c5 int, c6 int, c7 int)", error.ColumnCapacity, &.{"more than 6 entries (the columns limit, a build option)"});
    phase = "table constraints";
    try refused("CREATE TABLE held (a int, CHECK (a > 0), CHECK (a > 1), CHECK (a > 2))", error.ColumnCapacity, &.{"more than 2 constraints (the table_constraints limit, a build option)"});
    phase = "parameters";
    try run("PREPARE two (int, int) AS SELECT $1 + $2");
    try refused("PREPARE three (int, int, int) AS SELECT $1 + $2 + $3", error.SessionCapacity, &.{"more than 2 parameters (the statement_parameters limit, a build option)"});
    phase = "tables named";
    try refused("TRUNCATE t, t, t, t, t", error.TableCapacity, &.{"more than 4 tables (the tables limit, a build option)"});
    phase = "query blocks";
    try run("SELECT (SELECT 1) + (SELECT 2) + (SELECT 3)");
    try refused("SELECT (SELECT 1) + (SELECT 2) + (SELECT 3) + (SELECT 4)", error.StatementTooComplex, &.{"more than 4 query blocks (the subqueries limit)"});
    try refused("SELECT (SELECT 1) + (SELECT 1) + (SELECT 1) + (SELECT 1) + (SELECT 1) + (SELECT 1) + (SELECT 1) + (SELECT 1)", error.StatementTooComplex, &.{"more than 8 query blocks (twice the subqueries limit)"});
    // A set operation is a block and so is each of its branches: two
    // branches are three blocks, three are five.
    try run("SELECT 1 UNION ALL SELECT 2");
    try refused("SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3", error.StatementTooComplex, &.{ "more than 4 query blocks (the subqueries limit)", "set operation and set-operation branch is one" });
    phase = "with queries";
    try run("WITH p AS (SELECT 1 AS v), q AS (SELECT 2 AS v) SELECT p.v + q.v FROM p, q");
    try refused("WITH p AS (SELECT 1 AS v), q AS (SELECT 2 AS v), s AS (SELECT 3 AS v) SELECT p.v FROM p, q, s", error.StatementTooComplex, &.{"more than 2 WITH queries (the ctes limit)"});
    // Lists with no option of their own say so, and what they hold.
    phase = "lists without an option";
    try run("ANALYZE t, t, t, t, t, t, t, t");
    try refused("ANALYZE t, t, t, t, t, t, t, t, t", error.StatementTooComplex, &.{ "more than 8 tables in one maintenance statement", "no option of its own" });
    try refused("MERGE INTO t USING big ON t.a = big.id WHEN MATCHED AND big.v = 1 THEN DELETE WHEN MATCHED AND big.v = 2 THEN DELETE WHEN MATCHED AND big.v = 3 THEN DELETE WHEN MATCHED AND big.v = 4 THEN DELETE WHEN MATCHED AND big.v = 5 THEN DELETE WHEN MATCHED AND big.v = 6 THEN DELETE WHEN MATCHED AND big.v = 7 THEN DELETE WHEN MATCHED AND big.v = 8 THEN DELETE WHEN MATCHED AND big.v = 9 THEN DELETE", error.StatementTooComplex, &.{ "more than 8 WHEN clauses in one MERGE", "no option of its own" });
}

fn workspace() !void {
    // The result: room for 16 rows of 8 cells (result_rows at the full
    // output width), from the single-table path and from the general one.
    // Narrower rows take fewer cells: one-column rows fit 128 times.
    phase = "result rows";
    try run("SELECT id, v, w, id, v, w, id, v FROM big WHERE id < 16");
    try refused("SELECT id, v, w, id, v, w, id, v FROM big WHERE id < 17", error.RowCapacity, &.{result});
    try run("SELECT id FROM big WHERE id < 17");
    try run("SELECT x.id, x.id, x.id, x.id, x.id, x.id, x.id, x.id FROM big x, t WHERE x.id < 16 AND t.a = 1");
    try refused("SELECT x.id, x.id, x.id, x.id, x.id, x.id, x.id, x.id FROM big x, t WHERE x.id < 17 AND t.a = 1", error.RowCapacity, &.{result});
    try refused("DELETE FROM big WHERE id >= 0 RETURNING id", error.RowCapacity, &.{result});
    // A single-table query holds every row it matched: work_rows of them.
    phase = "work rows: matched rows";
    try run("SELECT count(*) FROM (SELECT id FROM big WHERE id < 32 OFFSET 0) q");
    try refused("SELECT id FROM big", error.WorkspaceCapacity, &.{ "matched more than 32 rows", work });
    // The filtered and the ordered scans fill the same list.
    try refused("SELECT id FROM big WHERE v >= 0", error.WorkspaceCapacity, &.{ "matched more than 32 rows", work });
    try refused("SELECT id, v FROM big WHERE w > 3 ORDER BY v", error.WorkspaceCapacity, &.{ "matched more than 32 rows", work });
    // The workspace: 384 value cells and 896 row references. Which of
    // the two was short and what the statement was holding are named
    // with the option.
    phase = "work rows: a FROM item";
    try refused("SELECT count(*) FROM generate_series(1, 100000) g", error.WorkspaceCapacity, &.{ "384 value cells", "to hold the rows of a FROM item", work });
    phase = "work rows: join";
    try refused("SELECT count(*) FROM (SELECT x.id + y.id AS s FROM big x, big y OFFSET 0) q", error.WorkspaceCapacity, &.{ "896 row references", "to hold the rows of a join", work });
    phase = "work rows: groups";
    try refused("SELECT count(*) FROM (SELECT DISTINCT id, v, w FROM big) q", error.WorkspaceCapacity, &.{ "384 value cells", "to hold the groups of a GROUP BY or DISTINCT", work });
    // An operator that fills a table of its own names the workspace and
    // the stage it ran in.
    try refused("SELECT count(*) FROM (SELECT v, w, id, count(*) FROM big GROUP BY ROLLUP (v, w, id)) q", error.WorkspaceCapacity, &.{ "384 value cells and 896 row references", "to hold the groups of a GROUP BY or DISTINCT", work });
    phase = "work rows: a block's rows";
    try refused("SELECT count(*) FROM (SELECT id FROM big ORDER BY w, v, id OFFSET 0) q", error.WorkspaceCapacity, &.{ "384 value cells", "to hold a query block's rows", work });
    // INSERT ... SELECT reads a plain source in windows (sourceRowBatches,
    // tests/test_sql_dml_stream.sig); a LIMIT still holds the block whole.
    try refused("INSERT INTO big SELECT id + 1000, v, w FROM big LIMIT 100000", error.WorkspaceCapacity, &.{ "to hold a query block's rows", work });
    phase = "work rows: order";
    try refused("SELECT count(*) FROM (SELECT id FROM big ORDER BY id DESC OFFSET 0) q", error.WorkspaceCapacity, &.{ "896 row references", "to sort its rows", work });
    phase = "work rows: with query";
    try refused("WITH RECURSIVE s(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM s WHERE n < 2000) SELECT count(*) FROM s", error.WorkspaceCapacity, &.{ "896 row references", "to hold the rows of a WITH query", work });
    phase = "work rows: subquery";
    try refused("SELECT count(*) FROM t WHERE a IN (SELECT x.id + y.id FROM big x, big y)", error.WorkspaceCapacity, &.{ "to hold the rows of a join", work });
    // The planner lane's own refusals say what did not fit themselves.
    phase = "work rows: a join in passes";
    try refused("SELECT count(*) FROM big x JOIN big y ON x.v = y.v", error.WorkspaceCapacity, &.{ "a join's ", " did not fit the query workspace of 384 value cells and 896 row references", work });
    phase = "work rows: correlated subquery";
    try refused("SELECT count(*) FROM mid x WHERE EXISTS (SELECT 1 FROM mid y, mid z WHERE y.w = x.w AND z.w = y.v)", error.WorkspaceCapacity, &.{ "a correlated subquery did not fit", "for 16 outer rows", work });
    // A refusal a statement recovered from words no later one: this
    // statement runs after the refusals above, and a result refusal after
    // it names the result.
    phase = "no stale record";
    try run("SELECT count(*) FROM big");
    try refused("SELECT id, v, w, id, v, w, id, v FROM big WHERE id < 17", error.RowCapacity, &.{result});
}

fn fromTheError() !void {
    // Refusals that record no limit are worded from their error: values,
    // names and the database's own slots.
    phase = "from the error";
    try refused("SELECT repeat('x', 100)", error.TextCapacity, &.{"a value holds 32 bytes inline (the text_bytes limit, a build option)"});
    try refused("CREATE TABLE a_name_longer_than_sixteen_bytes (a int)", error.NameCapacity, &.{"longer than 16 bytes (the name_bytes limit, a build option)"});
    try refused("SELECT 1e400::numeric * 1e400::numeric * 1e400::numeric", error.NumericCapacity, &.{"more than 64 digits or scale above 120 is kept out of line"});
    try run("CREATE TABLE n1 (a int)");
    try refused("CREATE TABLE n2 (a int)", error.TableCapacity, &.{"(the tables limit, a build option: 4)"});
    var control: sql.ExecutionControl = .{ .max_work = 50 };
    db.session.control = &control;
    defer db.session.control = null;
    try refused("SELECT count(*) FROM big x, big y", error.QueryWorkLimit, &.{"the query work limit of 50 units (the --max-query-work server option)"});
}

/// `source` is refused on the database path and on a read context with
/// the same error and the same words: a read cannot write the database's
/// report, so its context keeps the description (ReadContext.errorReport,
/// which db_store hands the protocol for a detached statement).
fn detached(source: []const u8, expected: anyerror, needle: []const u8) !void {
    var wanted: [512]u8 = undefined;
    var wanted_len: usize = 0;
    if (db.execute(source, &r)) |_| {
        std.debug.print("{s}: ran, but {s} was expected: {s}\n", .{ phase, @errorName(expected), source[0..@min(source.len, 200)] });
        return error.LimitsContractFailed;
    } else |err| {
        const message = if (db.messages.describes(err)) db.messages.text(.message) else "";
        try check(err == expected and has(message, needle) and message.len <= wanted.len);
        wanted_len = message.len;
        @memcpy(wanted[0..wanted_len], message);
    }
    if (context.execute(&db, source, .{ .csn = db.csn }, &read)) |_| {
        std.debug.print("{s}: ran on the read context, but {s} was expected: {s}\n", .{ phase, @errorName(expected), source[0..@min(source.len, 200)] });
        return error.LimitsContractFailed;
    } else |err| {
        const report = context.errorReport(err);
        const message = if (report) |found| found.text(.message) else "";
        if (verbose) std.debug.print("{s}\tread context\t{s}\t{d} bytes\n", .{ phase, @errorName(err), message.len });
        const ok = err == expected and report != null and report.?.sqlstate() == null and std.mem.eql(u8, message, wanted[0..wanted_len]);
        if (!ok) std.debug.print("{s}: read context: {s}: '{s}'\n  database: '{s}'\n  for: {s}\n", .{ phase, @errorName(err), message, wanted[0..wanted_len], source[0..@min(source.len, 200)] });
        try check(ok);
    }
}

fn readContext() !void {
    phase = "read context: statement shape";
    try detached(repeated("SELECT coalesce(", "1", ", ", 200, ")"), error.StatementTooComplex, nodes);
    try detached(nested(20), error.StatementTooComplex, "(the expr_depth limit, a build option)");
    try detached("SELECT count(*) FROM t x, t y, t z, t u", error.StatementTooComplex, "(the relations limit, a build option)");
    try detached("SELECT 1, 2, 3, 4, 5, 6, 7, 8, 9", error.ColumnCapacity, "(the projection_columns limit, a build option)");
    try detached("SELECT * FROM t x, t y, t z", error.ColumnCapacity, "(the projection_columns limit, a build option)");
    try detached("SELECT count(*) FROM t GROUP BY a, b, c, d, a + b, a + c, a + d", error.ColumnCapacity, "(the list_keys limit, a build option)");
    phase = "read context: query blocks";
    try detached("SELECT (SELECT 1) + (SELECT 2) + (SELECT 3) + (SELECT 4)", error.StatementTooComplex, "more than 4 query blocks (the subqueries limit)");
    try detached("SELECT (SELECT 1) + (SELECT 1) + (SELECT 1) + (SELECT 1) + (SELECT 1) + (SELECT 1) + (SELECT 1) + (SELECT 1)", error.StatementTooComplex, "more than 8 query blocks (twice the subqueries limit)");
    try detached("SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3", error.StatementTooComplex, "more than 4 query blocks (the subqueries limit)");
    try detached("WITH p AS (SELECT 1 AS v), q AS (SELECT 2 AS v), s AS (SELECT 3 AS v) SELECT p.v FROM p, q, s", error.StatementTooComplex, "more than 2 WITH queries (the ctes limit)");
    phase = "read context: result rows";
    try detached("SELECT id, v, w, id, v, w, id, v FROM big WHERE id < 17", error.RowCapacity, result);
    try detached("SELECT x.id, x.id, x.id, x.id, x.id, x.id, x.id, x.id FROM big x, t WHERE x.id < 17 AND t.a = 1", error.RowCapacity, result);
    phase = "read context: work rows";
    try detached("SELECT id FROM big", error.WorkspaceCapacity, "matched more than 32 rows");
    try detached("SELECT id, v FROM big WHERE w > 3 ORDER BY v", error.WorkspaceCapacity, "matched more than 32 rows");
    try detached("SELECT count(*) FROM (SELECT x.id + y.id AS s FROM big x, big y OFFSET 0) q", error.WorkspaceCapacity, "to hold the rows of a join");
    try detached("SELECT count(*) FROM (SELECT DISTINCT id, v, w FROM big) q", error.WorkspaceCapacity, "to hold the groups of a GROUP BY or DISTINCT");
    try detached("SELECT count(*) FROM (SELECT v, w, id, count(*) FROM big GROUP BY ROLLUP (v, w, id)) q", error.WorkspaceCapacity, "to hold the groups of a GROUP BY or DISTINCT");
    try detached("SELECT count(*) FROM (SELECT id FROM big ORDER BY w, v, id OFFSET 0) q", error.WorkspaceCapacity, "to hold a query block's rows");
    try detached("SELECT count(*) FROM (SELECT id FROM big ORDER BY id DESC OFFSET 0) q", error.WorkspaceCapacity, "to sort its rows");
    try detached("WITH RECURSIVE s(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM s WHERE n < 2000) SELECT count(*) FROM s", error.WorkspaceCapacity, "to hold the rows of a WITH query");
    try detached("SELECT count(*) FROM big x JOIN big y ON x.v = y.v", error.WorkspaceCapacity, " did not fit the query workspace of 384 value cells and 896 row references");
    try detached("SELECT count(*) FROM mid x WHERE EXISTS (SELECT 1 FROM mid y, mid z WHERE y.w = x.w AND z.w = y.v)", error.WorkspaceCapacity, "for 16 outer rows");
    phase = "read context: from the error";
    try detached("SELECT repeat('x', 100)", error.TextCapacity, "(the text_bytes limit, a build option)");
    try detached("SELECT 1e400::numeric * 1e400::numeric * 1e400::numeric", error.NumericCapacity, "no out-of-line value memory has room for it");
    // A statement that runs leaves no description behind, and the next
    // refusal is its own.
    phase = "read context: no stale record";
    try context.execute(&db, "SELECT count(*) FROM big", .{ .csn = db.csn }, &read);
    try check(context.errorReport(error.WorkspaceCapacity) == null and read.row(0)[0].integer == 240);
    try detached("SELECT id, v, w, id, v, w, id, v FROM big WHERE id < 17", error.RowCapacity, result);
}

pub fn main(init: std.process.Init) !void {
    verbose = @import("builtin").os.tag != .windows and init.minimal.args.vector.len > 1;
    try setup();
    try expressionNodes();
    try statementShape();
    try workspace();
    try readContext();
    try fromTheError();
    std.debug.print("{{\"suite\":\"sql-limits\",\"pass\":true,\"assertions\":{d}}}\n", .{checks});
}
