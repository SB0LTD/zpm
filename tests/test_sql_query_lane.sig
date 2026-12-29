//! Query-lane semantics (regression round 2): GROUP BY errors and
//! functional dependency on primary keys, aggregate / window placement
//! errors, and RANGE frames with offsets over float, numeric and
//! date/time keys (PostgreSQL's in_range); ORDER BY ... USING, ordered-set
//! aggregate forms and errors, aggregate state functions, function-style
//! casts, degenerate HAVING, data-modifying WITH placement.
const std = @import("std");
const sql = @import("sql");
const DB = sql.Database(.{ .tables = 10, .columns = 8, .rows_per_table = 16, .text_bytes = 256, .expr_nodes = 1024, .work_rows = 64 });
var db: DB = .{};
var result: DB.Result = .{};
var assertions: usize = 0;

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.QueryLaneContractFailed;
}

/// Rows formatted as `a|b|...`, one string per row.
fn rows(source: []const u8, expected: []const []const u8) !void {
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s} {s}\n", .{ source, @errorName(err), if (db.messages.describes(err)) db.messages.text(.message) else "" });
        return err;
    };
    if (result.row_count != expected.len) std.debug.print("{s}: {d} rows, want {d}\n", .{ source, result.row_count, expected.len });
    try check(result.row_count == expected.len);
    for (expected, 0..) |wanted, i| {
        var line: [512]u8 = undefined;
        var used: usize = 0;
        for (result.row(i)[0..result.column_count], 0..) |*cell, column| {
            if (column != 0) {
                line[used] = '|';
                used += 1;
            }
            var buffer: [DB.Io.format_bytes]u8 = undefined;
            const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, &db.session, &buffer);
            @memcpy(line[used..][0..text.len], text);
            used += text.len;
        }
        if (!std.mem.eql(u8, line[0..used], wanted)) std.debug.print("{s}: row {d} got {s} want {s}\n", .{ source, i, line[0..used], wanted });
        try check(std.mem.eql(u8, line[0..used], wanted));
    }
}

/// The statement fails with `message` (and its position and hint when given).
fn fails(source: []const u8, message: []const u8, at: ?[]const u8, hint: ?[]const u8) !void {
    if (db.execute(source, &result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        return error.InvalidSqlAccepted;
    } else |err| {
        const described = db.messages.describes(err);
        const got = if (described) db.messages.text(.message) else @errorName(err);
        if (!std.mem.eql(u8, got, message)) std.debug.print("{s}: got \"{s}\" want \"{s}\"\n", .{ source, got, message });
        try check(std.mem.eql(u8, got, message));
        if (at) |marker| {
            const offset = std.mem.indexOf(u8, source, marker).?;
            if (db.messages.position != offset + 1) std.debug.print("{s}: position {d} want {d}\n", .{ source, db.messages.position, offset + 1 });
            try check(db.messages.position == offset + 1);
        }
        if (hint) |wanted| try check(std.mem.eql(u8, db.messages.text(.hint), wanted));
    }
    try check(db.usage().transactions == 0);
}

fn grouping() !void {
    try db.execute("CREATE TABLE g(a INTEGER, b INTEGER, c TEXT)", &result);
    try db.execute("INSERT INTO g VALUES (1, 1, 'x'), (2, 1, 'y'), (3, 2, 'z')", &result);
    try fails("SELECT a, count(*) FROM g GROUP BY b", "column \"g.a\" must appear in the GROUP BY clause or be used in an aggregate function", "a, count", null);
    try fails("SELECT g2.c FROM g AS g2 GROUP BY g2.b", "column \"g2.c\" must appear in the GROUP BY clause or be used in an aggregate function", "g2.c FROM", null);
    try fails("SELECT b FROM g GROUP BY 3", "GROUP BY position 3 is not in select list", "3", null);
    try fails("SELECT percentile_disc(a) WITHIN GROUP (ORDER BY b) FROM g GROUP BY b", "column \"g.a\" must appear in the GROUP BY clause or be used in an aggregate function", "a) WITHIN", null);
    try check(std.mem.eql(u8, db.messages.text(.detail), "Direct arguments of an ordered-set aggregate must use only grouped columns."));
    // Functional dependency: the primary key determines the other columns.
    try db.execute("CREATE TABLE fd(id INTEGER PRIMARY KEY, name TEXT, v INTEGER)", &result);
    try db.execute("CREATE TABLE fd_item(fd_id INTEGER, n INTEGER)", &result);
    try db.execute("INSERT INTO fd VALUES (1, 'one', 10), (2, 'two', 20)", &result);
    try db.execute("INSERT INTO fd_item VALUES (1, 5), (1, 6), (2, 7)", &result);
    try rows("SELECT id, name, v, count(*) FROM fd GROUP BY id ORDER BY id", &.{ "1|one|10|1", "2|two|20|1" });
    try rows("SELECT fd.id, fd.name, sum(i.n) FROM fd JOIN fd_item i ON i.fd_id = fd.id GROUP BY fd.id ORDER BY 1", &.{ "1|one|11", "2|two|7" });
    try rows("SELECT name FROM fd GROUP BY id HAVING v > 15", &.{"two"});
    try fails("SELECT fd.name, i.n FROM fd JOIN fd_item i ON i.fd_id = fd.id GROUP BY fd.id", "column \"i.n\" must appear in the GROUP BY clause or be used in an aggregate function", "i.n FROM", null);
    try fails("SELECT id, name FROM fd GROUP BY name", "column \"fd.id\" must appear in the GROUP BY clause or be used in an aggregate function", "id, name", null);
}

fn placement() !void {
    try fails("SELECT * FROM g WHERE row_number() OVER (ORDER BY a) < 10", "window functions are not allowed in WHERE", "row_number", null);
    try fails("SELECT * FROM g JOIN fd ON row_number() OVER (ORDER BY a) < 10", "window functions are not allowed in JOIN conditions", "row_number", null);
    try fails("SELECT count(*) FROM g GROUP BY rank() OVER (ORDER BY a)", "window functions are not allowed in GROUP BY", "rank", null);
    try fails("SELECT rank() OVER (ORDER BY rank() OVER (ORDER BY a)) FROM g", "window functions are not allowed in window definitions", "rank() OVER (ORDER BY a)", null);
    try fails("DELETE FROM g RETURNING rank() OVER (ORDER BY a)", "window functions are not allowed in RETURNING", "rank", null);
    try fails("SELECT * FROM g WHERE sum(a) > 1", "aggregate functions are not allowed in WHERE", "sum", null);
    try fails("SELECT * FROM g JOIN fd ON max(a) = 1", "aggregate functions are not allowed in JOIN conditions", "max", null);
    try fails("SELECT sum(max(a)) FROM g", "aggregate function calls cannot be nested", "max", null);
    try fails("SELECT sum(rank() OVER (ORDER BY a)) FROM g", "aggregate function calls cannot contain window function calls", "rank", null);
    try fails("SELECT count(*) FILTER (WHERE sum(a) > 0) FROM g", "aggregate functions are not allowed in FILTER", "sum(a) >", null);
    try fails("SELECT count() FROM g", "count(*) must be used to call a parameterless aggregate function", "count", null);
    try fails("SELECT count() OVER () FROM g", "count(*) must be used to call a parameterless aggregate function", "count", null);
    try fails("SELECT generate_series(1, 3) OVER () FROM g", "OVER specified, but generate_series is not a window function nor an aggregate function", "generate_series", null);
    try fails("SELECT count(*) OVER w FROM g WINDOW w AS (ORDER BY a), w AS (ORDER BY b)", "window \"w\" is already defined", "(ORDER BY b)", null);
    // OVER after a FROM-clause function is its alias (func_table).
    try fails("SELECT * FROM rank() OVER (ORDER BY a)", "syntax error at or near \"ORDER\"", "ORDER", null);
    try rows("SELECT over.x FROM generate_series(1, 2) over(x) ORDER BY 1", &.{ "1", "2" });
    // CREATE VIEW over VALUES with a column list.
    try db.execute("CREATE TEMP VIEW gv(a, b) AS VALUES (1, 10), (2, 20)", &result);
    try rows("SELECT b, a FROM gv ORDER BY a", &.{ "10|1", "20|2" });
    try db.execute("SELECT * FROM g", &result);
    try check(result.row_count == 3);
}

fn ranges() !void {
    try db.execute("CREATE TABLE r(id INTEGER, f FLOAT8, n NUMERIC, d DATE, ts TIMESTAMP, t TIME, iv INTERVAL)", &result);
    try db.execute(
        \\INSERT INTO r VALUES
        \\ (1, 1.0, 1.5, '2020-01-01', '2020-01-01 00:00', '10:00', '1 day'),
        \\ (2, 1.5, 2.0, '2020-01-03', '2020-01-01 12:00', '11:00', '2 days'),
        \\ (3, 3.0, 4.5, '2020-02-01', '2020-01-03 00:00', '12:30', '5 days'),
        \\ (4, 'NaN', 'NaN', 'infinity', 'infinity', '23:30', '1 month'),
        \\ (5, NULL, NULL, NULL, NULL, NULL, NULL)
    , &result);
    try rows("SELECT id, sum(id) OVER (ORDER BY f RANGE BETWEEN 0.5 PRECEDING AND 1 FOLLOWING) FROM r ORDER BY id", &.{ "1|3", "2|3", "3|3", "4|4", "5|5" });
    try rows("SELECT id, sum(id) OVER (ORDER BY f DESC RANGE BETWEEN 1 PRECEDING AND 0.5 FOLLOWING) FROM r ORDER BY id", &.{ "1|3", "2|3", "3|3", "4|4", "5|5" });
    try rows("SELECT id, sum(id) OVER (ORDER BY f RANGE BETWEEN 'inf' PRECEDING AND CURRENT ROW) FROM r ORDER BY id", &.{ "1|1", "2|3", "3|6", "4|4", "5|5" });
    try rows("SELECT id, sum(id) OVER (ORDER BY n RANGE BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM r ORDER BY id", &.{ "1|3", "2|3", "3|3", "4|4", "5|5" });
    try rows("SELECT id, sum(id) OVER (ORDER BY n RANGE BETWEEN CURRENT ROW AND 'infinity' FOLLOWING) FROM r ORDER BY id", &.{ "1|6", "2|5", "3|3", "4|4", "5|5" });
    try rows("SELECT id, sum(id) OVER (ORDER BY d RANGE BETWEEN '2 days' PRECEDING AND CURRENT ROW) FROM r ORDER BY id", &.{ "1|1", "2|3", "3|3", "4|4", "5|5" });
    try rows("SELECT id, sum(id) OVER (ORDER BY d RANGE BETWEEN CURRENT ROW AND 'infinity' FOLLOWING) FROM r ORDER BY id", &.{ "1|10", "2|9", "3|7", "4|4", "5|5" });
    try rows("SELECT id, sum(id) OVER (ORDER BY ts RANGE BETWEEN '12 hours' PRECEDING AND '12 hours' FOLLOWING) FROM r ORDER BY id", &.{ "1|3", "2|3", "3|3", "4|4", "5|5" });
    try rows("SELECT id, sum(id) OVER (ORDER BY t RANGE BETWEEN '1 hour' PRECEDING AND '1 hour' FOLLOWING) FROM r ORDER BY id", &.{ "1|3", "2|3", "3|3", "4|4", "5|5" });
    try rows("SELECT id, sum(id) OVER (ORDER BY t RANGE BETWEEN CURRENT ROW AND '10 hours' FOLLOWING) FROM r ORDER BY id", &.{ "1|6", "2|5", "3|3", "4|4", "5|5" });
    try rows("SELECT id, sum(id) OVER (ORDER BY iv RANGE BETWEEN '1 day' PRECEDING AND '1 day' FOLLOWING) FROM r ORDER BY id", &.{ "1|3", "2|3", "3|3", "4|4", "5|5" });
    try rows("SELECT id, sum(id) OVER (ORDER BY iv DESC RANGE BETWEEN '3 days' PRECEDING AND CURRENT ROW) FROM r ORDER BY id", &.{ "1|3", "2|5", "3|3", "4|4", "5|5" });
    try fails("SELECT sum(id) OVER (ORDER BY n RANGE BETWEEN 1 PRECEDING AND 1.1::float8 FOLLOWING) FROM r", "RANGE with offset PRECEDING/FOLLOWING is not supported for column type numeric and offset type double precision", "1.1::", "Cast the offset value to an appropriate type.");
    try fails("SELECT sum(id) OVER (ORDER BY d RANGE BETWEEN 1 PRECEDING AND 2 FOLLOWING) FROM r", "RANGE with offset PRECEDING/FOLLOWING is not supported for column type date and offset type integer", "1 PRECEDING", "Cast the offset value to an appropriate type.");
    try fails("SELECT sum(id) OVER (ORDER BY id RANGE BETWEEN '1 year'::interval PRECEDING AND CURRENT ROW) FROM r", "RANGE with offset PRECEDING/FOLLOWING is not supported for column type integer and offset type interval", "'1 year'", "Cast the offset value to an appropriate type.");
    try fails("SELECT sum(id) OVER (ORDER BY f, id RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) FROM r", "RANGE with offset PRECEDING/FOLLOWING requires exactly one ORDER BY column", "(ORDER", null);
    try fails("SELECT sum(id) OVER (ORDER BY 'a'::text RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) FROM r", "RANGE with offset PRECEDING/FOLLOWING is not supported for column type text", "1 PRECEDING", null);
    try fails("SELECT sum(id) OVER (PARTITION BY id GROUPS 1 PRECEDING) FROM r", "GROUPS mode requires an ORDER BY clause", "(PARTITION", null);
    try fails("SELECT sum(id) OVER (ORDER BY f RANGE BETWEEN -1 PRECEDING AND CURRENT ROW) FROM r", "invalid preceding or following size in window function", null, null);
    try fails("SELECT sum(id) OVER (ORDER BY f RANGE BETWEEN 'NaN' PRECEDING AND CURRENT ROW) FROM r", "invalid preceding or following size in window function", null, null);
    try fails("SELECT sum(id) OVER (ORDER BY d RANGE BETWEEN '-1 day' PRECEDING AND CURRENT ROW) FROM r", "invalid preceding or following size in window function", null, null);
    try fails("SELECT sum(id) OVER (ORDER BY id ROWS BETWEEN -1 PRECEDING AND CURRENT ROW) FROM r", "frame starting offset must not be negative", null, null);
    try fails("SELECT sum(id) OVER (ORDER BY id ROWS BETWEEN CURRENT ROW AND -1 FOLLOWING) FROM r", "frame ending offset must not be negative", null, null);
    try fails("SELECT sum(id) OVER (ORDER BY id ROWS BETWEEN NULL PRECEDING AND CURRENT ROW) FROM r", "frame starting offset must not be null", null, null);
    // UNBOUNDED is a frame keyword only before PRECEDING / FOLLOWING.
    try fails("SELECT sum(x) OVER (ROWS BETWEEN unbounded.x PRECEDING AND CURRENT ROW) FROM (VALUES (1)) AS unbounded(x)", "argument of ROWS must not contain variables", "unbounded.x", null);
    try rows("SELECT id, sum(id) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) FROM r ORDER BY id", &.{ "1|1", "2|3", "3|6", "4|10", "5|15" });
}

fn fixedClock() ?i64 {
    return 830000000000000;
}

fn withQueries() !void {
    try db.execute("CREATE TABLE graph(f INTEGER, t INTEGER, label TEXT)", &result);
    try db.execute("INSERT INTO graph VALUES (1, 2, 'a'), (2, 3, 'b'), (3, 1, 'c')", &result);
    const head = "WITH RECURSIVE sg(f, t, label) AS (SELECT * FROM graph g UNION ALL SELECT g.* FROM graph g, sg WHERE g.f = sg.t) ";
    try fails(head ++ "SEARCH DEPTH FIRST BY foo, t SET seq SELECT * FROM sg", "search column \"foo\" not in WITH query column list", "SEARCH", null);
    try fails(head ++ "SEARCH DEPTH FIRST BY f, t SET label SELECT * FROM sg", "search sequence column name \"label\" already used in WITH query column list", "SEARCH", null);
    try fails(head ++ "SEARCH DEPTH FIRST BY f, t, f SET seq SELECT * FROM sg", "search column \"f\" specified more than once", "SEARCH", null);
    try fails(head ++ "CYCLE foo SET c USING p SELECT * FROM sg", "cycle column \"foo\" not in WITH query column list", "CYCLE", null);
    try fails(head ++ "CYCLE f, t SET c TO true DEFAULT 55 USING p SELECT * FROM sg", "CYCLE types boolean and integer cannot be matched", "55", null);
    try fails(head ++ "CYCLE f, t SET label USING p SELECT * FROM sg", "cycle mark column name \"label\" already used in WITH query column list", "CYCLE", null);
    try fails(head ++ "CYCLE f, t SET c USING label SELECT * FROM sg", "cycle path column name \"label\" already used in WITH query column list", "CYCLE", null);
    try fails(head ++ "CYCLE f, t SET foo USING foo SELECT * FROM sg", "cycle mark column name and cycle path column name are the same", "CYCLE", null);
    try fails(head ++ "SEARCH DEPTH FIRST BY f SET foo CYCLE f SET foo USING p SELECT * FROM sg", "search sequence column name and cycle mark column name are the same", "SEARCH", null);
    try fails("WITH RECURSIVE sg(f, t, label) AS (SELECT * FROM graph UNION ALL SELECT * FROM graph UNION ALL SELECT g.* FROM graph g, sg WHERE g.f = sg.t) SEARCH DEPTH FIRST BY f SET seq SELECT * FROM sg", "with a SEARCH or CYCLE clause, the left side of the UNION must be a SELECT", null, null);
    try fails("WITH x(n, b) AS (SELECT 1) SELECT * FROM x", "WITH query \"x\" has 1 columns available but 2 columns specified", "x(n", null);
    try fails("WITH x AS (SELECT 1), x AS (SELECT 2) SELECT * FROM x", "WITH query name \"x\" specified more than once", "x AS (SELECT 2", null);
    try fails("WITH RECURSIVE x(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM x ORDER BY 1) SELECT * FROM x", "ORDER BY in a recursive query is not implemented", "1) SELECT", null);
    try fails("WITH RECURSIVE x(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM x LIMIT 10 OFFSET 1) SELECT * FROM x", "OFFSET in a recursive query is not implemented", null, null);
    try fails("WITH t AS (INSERT INTO graph VALUES (9, 9, 'z')) SELECT * FROM t", "WITH query \"t\" does not have a RETURNING clause", null, null);
    try rows(head ++ "CYCLE f, t SET c USING p SELECT f, c FROM sg WHERE c ORDER BY f", &.{ "1|t", "2|t", "3|t" });
    // The recursive term may read the cycle mark (with.sql: "redundant,
    // but legal").
    try rows("WITH RECURSIVE t AS (SELECT 0 AS x UNION ALL SELECT (x + 1) % 4 FROM t WHERE NOT is_cycle) CYCLE x SET is_cycle USING path SELECT * FROM t",
        &.{ "0|f|{(0)}", "1|f|{(0),(1)}", "2|f|{(0),(1),(2)}", "3|f|{(0),(1),(2),(3)}", "0|t|{(0),(1),(2),(3),(0)}" });
    // `*` over the query's own reference leaves its SEARCH / CYCLE
    // columns out (with.sql "star expansion"; p_dontexpand).
    try rows("with recursive a as (select 1 as b union all select * from a) cycle b set c using p select * from a", &.{ "1|f|{(1)}", "1|t|{(1),(1)}" });
    try fails("with recursive x(col) as (select 1 union (with x as (select * from x) select * from x)) search depth first by col set seq select * from x",
        "with a SEARCH or CYCLE clause, the recursive reference to WITH query \"x\" must be at the top level of its right-hand SELECT", null, null);
    // A recursive term reading an endless nested recursive WITH query: the
    // outer LIMIT bounds both (with.sql's sub-WITH corner case; PostgreSQL
    // pulls each recursive union lazily).
    try rows("WITH RECURSIVE q AS (SELECT f FROM graph UNION ALL (WITH RECURSIVE x AS (SELECT f FROM graph UNION ALL (SELECT * FROM q UNION ALL SELECT * FROM x)) SELECT * FROM x)) SELECT * FROM q LIMIT 12",
        &.{ "1", "2", "3", "1", "2", "3", "1", "2", "3", "1", "2", "3" });
}

fn exponents() !void {
    try rows("SELECT 10.0 ^ (-2), 2^3, 2^3^2, -2^2, 2*3^2, pg_typeof(2^3), pg_typeof(2.0^3)", &.{"0.010000000000000000|8|64|4|18|double precision|numeric"});
    try check(std.mem.eql(u8, result.column_names[0].slice(), "?column?"));
    try rows("SELECT n, trim_scale(abs(1 - 10.0^(-n))) FROM generate_series(-1, 1) n", &.{ "-1|9", "0|0", "1|0.9" });
}

fn orderingAndAggregates() !void {
    // ORDER BY ... USING: < / > and the text pattern operators.
    try rows("SELECT a FROM g ORDER BY a USING >", &.{ "3", "2", "1" });
    try rows("SELECT string_agg(c, ',' ORDER BY c USING ~>~) FROM g", &.{"z,y,x"});
    try rows("SELECT min(x), max(x) FROM (VALUES ('\\xaa'::bytea), ('\\xff'::bytea)) v(x)", &.{"\\xaa|\\xff"});
    // percentile_disc / percentile_cont over an array of fractions.
    try rows("SELECT percentile_disc(ARRAY[0, 0.5, 1]) WITHIN GROUP (ORDER BY a) FROM g", &.{"{1,2,3}"});
    try rows("SELECT percentile_cont(ARRAY[0.25, NULL]::float8[]) WITHIN GROUP (ORDER BY a) FROM g", &.{"{1.5,NULL}"});
    try rows("SELECT rank(3) WITHIN GROUP (ORDER BY x) FROM (VALUES (1), (5)) v(x)", &.{"2"});
    try fails("SELECT sum() WITHIN GROUP (ORDER BY a) FROM g", "sum is not an ordered-set aggregate, so it cannot have WITHIN GROUP", "sum", null);
    try fails("SELECT percentile_cont(a, a) FROM g", "WITHIN GROUP is required for ordered-set aggregate percentile_cont", "percentile_cont", null);
    try fails("SELECT rank(3) WITHIN GROUP (ORDER BY c) FROM g", "WITHIN GROUP types text and integer cannot be matched", "3)", null);
    try fails("SELECT rank(3) WITHIN GROUP (ORDER BY c, c) FROM g", "function rank(integer, text, text) does not exist", "rank", "To use the hypothetical-set aggregate rank, the number of hypothetical direct arguments (here 1) must match the number of ordering columns (here 2).");
    // DISTINCT: ORDER BY keys must be arguments (implicit casts looked through).
    try rows("SELECT string_agg(DISTINCT x, ',' ORDER BY x) FROM (VALUES ('b'::varchar), ('a'), ('b')) v(x)", &.{"a,b"});
    try fails("SELECT string_agg(DISTINCT c, ',' ORDER BY a) FROM g", "in an aggregate with DISTINCT, ORDER BY expressions must appear in argument list", "a) FROM", null);
    try fails("SELECT GROUPING(c) FROM g GROUP BY a", "arguments to GROUPING must be grouping expressions of the associated query level", "c) FROM", null);
    // erf / erfc and the float8 / bool aggregate state functions.
    try rows("SELECT erf(0.5), erf(0), erfc(0)", &.{"0.5204998778130465|0|1"});
    try rows("SELECT float8_accum('{0,0,0}'::float8[], 2), float8_combine('{1,2,0}'::float8[], '{1,4,0}'::float8[])", &.{"{1,2,0}|{2,6,2}"});
    try rows("SELECT float8_regr_accum('{0,0,0,0,0,0}'::float8[], 1, 2)", &.{"{1,2,0,1,0,0}"});
    try fails("SELECT float8_accum('{0,0}'::float8[], 2)", "float8_accum: expected 3-element float8 array", null, null);
    try rows("SELECT booland_statefunc(true, false), boolor_statefunc(true, false), booland_statefunc(NULL, true) IS NULL", &.{"f|t|t"});
    // Function-style casts to a type name.
    try rows("SELECT int4(2.5), int8(4.5), text(1), float8(3::bigint), pg_catalog.int4('7')", &.{"3|5|1|3|7"});
    try fails("SELECT nosuch(1)", "function nosuch(integer) does not exist", "nosuch", null);
    // bit varying || bit varying.
    try rows("SELECT B'101' || B'0011', pg_typeof(B'1' || B'1'), B'10101010' || B'1'", &.{"1010011|bit varying|101010101"});
}

fn outerAggregates() !void {
    // Sub-selects of a grouped block read its grouped row; an aggregate
    // whose arguments read only the enclosing block is that block's.
    try rows("SELECT b, (SELECT b + 0) FROM g GROUP BY b ORDER BY b", &.{ "1|1", "2|2" });
    try rows("SELECT b, (SELECT sum(g.a)) FROM g GROUP BY b ORDER BY b", &.{ "1|3", "2|3" });
    try rows("SELECT (SELECT sum(g.a)) FROM g", &.{"6"});
    try rows("SELECT b, EXISTS (SELECT 1 FROM fd HAVING max(g.a) > 2) FROM g GROUP BY b ORDER BY b", &.{ "1|f", "2|t" });
    try rows("SELECT b, (SELECT count(*) + sum(g.a) FROM fd WHERE fd.id = g.b) FROM g GROUP BY b ORDER BY b", &.{ "1|4", "2|4" });
    try rows("SELECT (SELECT max((SELECT f.v FROM fd f WHERE f.id = o.b)) FILTER (WHERE o.a < 3)) FROM g o", &.{"10"});
    // A sublink argument counts with the enclosing columns it reads
    // (check_agg_arguments_walker): max belongs to o's block, one row.
    try rows("SELECT (SELECT max((SELECT f.v FROM fd f WHERE f.id = o.b))) FROM g o", &.{"20"});
    try rows("SELECT (SELECT sum(DISTINCT (SELECT f.v FROM fd f WHERE f.id = o.b)) + count(*)) FROM g o", &.{"31"});
    // A sublink reading only its own blocks leaves the aggregate local.
    try rows("SELECT b, (SELECT count((SELECT f.v FROM fd f WHERE f.id = 2))) FROM g o ORDER BY b", &.{ "1|1", "1|1", "2|1" });
    try fails("SELECT b, (SELECT a) FROM g GROUP BY b", "subquery uses ungrouped column \"g.a\" from outer query", "a) FROM", null);
    try fails("SELECT (SELECT max(min(a)) FROM fd) FROM g", "aggregate function calls cannot be nested", "min", null);
    try fails("SELECT * FROM g WHERE (SELECT sum(g.a)) > 1", "aggregate functions are not allowed in WHERE", "sum", null);
}

fn recursiveForms() !void {
    // CREATE RECURSIVE VIEW is WITH RECURSIVE name (columns) AS (...).
    try db.execute("CREATE RECURSIVE VIEW nums (n) AS VALUES (1) UNION ALL SELECT n + 1 FROM nums WHERE n < 3", &result);
    try rows("SELECT * FROM nums", &.{ "1", "2", "3" });
    try db.execute("CREATE OR REPLACE RECURSIVE VIEW nums (n) AS VALUES (1) UNION ALL SELECT n + 1 FROM nums WHERE n < 4", &result);
    try rows("SELECT count(*), max(n) FROM nums", &.{"4|4"});
    try db.execute("DROP VIEW nums", &result);
    try fails("WITH RECURSIVE x(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM x FOR UPDATE) SELECT * FROM x", "FOR UPDATE/SHARE in a recursive query is not implemented", null, null);
    try fails("SELECT 1 UNION SELECT 2 FOR SHARE", "FOR SHARE is not allowed with UNION/INTERSECT/EXCEPT", null, null);
    // The target list is typed before WHERE (transformSelectStmt), and an
    // operator error points at the operator.
    try fails("WITH RECURSIVE t(n) AS (SELECT '7' UNION ALL SELECT n+1 FROM t WHERE n < 10) SELECT n FROM t", "operator does not exist: text + integer", "+1", "No operator matches the given name and argument types. You might need to add explicit type casts.");
    try fails("SELECT a * 'x'::text FROM g", "operator does not exist: integer * text", "* 'x'", null);
    // WITH (data-modifying ... RETURNING) INSERT ... SELECT runs the WITH first.
    try db.execute("CREATE TABLE wq(i INTEGER)", &result);
    try db.execute("INSERT INTO wq VALUES (1), (2), (3)", &result);
    try db.execute("WITH t1 AS (DELETE FROM wq RETURNING *) INSERT INTO wq SELECT i * 10 FROM t1", &result);
    try rows("SELECT i FROM wq ORDER BY i", &.{ "10", "20", "30" });
    try db.execute("WITH t AS (UPDATE wq SET i = i + 1 WHERE i = 10 RETURNING i) INSERT INTO fd_item SELECT 9, i FROM t", &result);
    try rows("SELECT n FROM fd_item WHERE fd_id = 9", &.{"11"});
    try db.execute("DROP TABLE wq", &result);
    try fails("WITH RECURSIVE t AS (INSERT INTO graph SELECT * FROM t) VALUES (false)", "recursive query \"t\" must not contain data-modifying statements", "t AS", null);
    // A recursive UNION removes duplicates by hashing (with.sql): varbit
    // has no hash class; UNION ALL needs none.
    try fails("WITH RECURSIVE t(n) AS (VALUES ('01'::varbit) UNION SELECT n || '10'::varbit FROM t WHERE n < '100'::varbit) SELECT n FROM t", "could not implement recursive UNION", null, null);
    try check(std.mem.eql(u8, db.messages.text(.detail), "All column datatypes must be hashable."));
    try rows("WITH RECURSIVE t(n) AS (VALUES ('01'::varbit) UNION ALL SELECT n || '1'::varbit FROM t WHERE length(n) < 4) SELECT n FROM t", &.{ "01", "011", "0111" });
    // An inlined SQL function body names relations on the search path,
    // the temporary schema first (rangefuncs' get_users, returning's foo_f).
    try db.execute("CREATE TEMP TABLE tusers(id INTEGER, name TEXT)", &result);
    try db.execute("INSERT INTO tusers VALUES (2, 'b'), (1, 'a')", &result);
    try db.execute("CREATE FUNCTION get_tusers() RETURNS SETOF tusers AS $$ SELECT * FROM tusers ORDER BY id $$ LANGUAGE sql STABLE", &result);
    try rows("SELECT * FROM get_tusers()", &.{ "1|a", "2|b" });
    try rows("SELECT id FROM get_tusers() WITH ORDINALITY AS t(id, name, n) WHERE n = 2", &.{"2"});
    try db.execute("UPDATE tusers SET name = f.name || '!' FROM get_tusers() f WHERE f.id = tusers.id AND f.id = 1", &result);
    try rows("SELECT name FROM tusers ORDER BY id", &.{ "a!", "b" });
    try db.execute("DROP FUNCTION get_tusers()", &result);
    try db.execute("DROP TABLE tusers", &result);
    // An empty target list ends at RETURNING; stars over a zero-column
    // table leave RETURNING no column (returning.sql's zerocol).
    try db.execute("CREATE TABLE zc()", &result);
    try fails("INSERT INTO zc SELECT RETURNING old.*, new.*, *", "RETURNING must have at least one column", "old.*", null);
    try db.execute("INSERT INTO zc SELECT", &result);
    try rows("SELECT count(*) FROM zc", &.{"1"});
    try fails("DELETE FROM zc RETURNING *", "RETURNING must have at least one column", null, null);
    try db.execute("DROP TABLE zc", &result);
    // MERGE as a WITH entry (merge.sql, with.sql): read without RETURNING,
    // or reading its own name under RECURSIVE.
    try db.execute("CREATE TABLE mt(a INTEGER)", &result);
    try db.execute("INSERT INTO mt VALUES (1), (2), (3)", &result);
    try fails("WITH foo AS (MERGE INTO mt USING (VALUES (1)) s(a) ON (true) WHEN MATCHED THEN DELETE) SELECT * FROM foo", "WITH query \"foo\" does not have a RETURNING clause", null, null);
    try check(db.messages.position == "WITH foo AS (MERGE INTO mt USING (VALUES (1)) s(a) ON (true) WHEN MATCHED THEN DELETE) SELECT * FROM ".len + 1);
    try fails("WITH RECURSIVE t(a) AS (MERGE INTO mt USING (VALUES (11)) v(a) ON mt.a = v.a WHEN NOT MATCHED THEN INSERT VALUES (v.a) RETURNING (SELECT a FROM t)) SELECT * FROM t", "recursive query \"t\" must not contain data-modifying statements", "t(a)", null);
    try rows("SELECT count(*) FROM mt", &.{"3"});
    try db.execute("DROP TABLE mt", &result);
}

fn havingAndIn() !void {
    // HAVING without aggregates or GROUP BY: one group, FROM/WHERE unread.
    try rows("SELECT 1 AS one FROM g WHERE 1 / (a - a) = 1 HAVING 1 < 2", &.{"1"});
    try rows("SELECT 1 AS one FROM g WHERE 1 / (a - a) = 1 HAVING 1 > 2", &.{});
    try fails("SELECT point '(1,1)' IN (box '(0,0),(1,1)', point '(1,1)')", "operator does not exist: point = box", "IN (", null);
    // Precision above 6 is reduced to 6 (with a WARNING).
    db.session.transaction_us = fixedClock();
    try rows("SELECT localtimestamp(7) = localtimestamp(6), current_time(9) = current_time", &.{"t|t"});
    db.session.transaction_us = null;
    // Shared RANGE offset frames over interval keys, with LIMIT (this
    // configuration sorts NULLs first ascending).
    try rows("SELECT id, sum(id) OVER w, count(*) OVER w FROM r WINDOW w AS (ORDER BY iv RANGE BETWEEN '1 day' PRECEDING AND '1 day' FOLLOWING) ORDER BY id LIMIT 2", &.{ "1|3|2", "2|3|2" });
    try rows("SELECT id, lag(id) OVER w, sum(id) OVER w FROM r WINDOW w AS (ORDER BY f RANGE BETWEEN 0.5 PRECEDING AND CURRENT ROW) ORDER BY id LIMIT 3", &.{ "1|5|1", "2|1|3", "3|2|3" });
    // Data-modifying WITH only at the top level.
    try fails("SELECT * FROM (WITH t AS (DELETE FROM graph RETURNING *) SELECT * FROM t) s", "WITH clause containing a data-modifying statement must be at the top level", "t AS", null);
    try rows("SELECT count(*) FROM graph", &.{"3"});
}

fn unusedOutputs() !void {
    // remove_unused_subquery_outputs: an unread, non-volatile output of a
    // FROM sub-select is never computed, even a correlated sub-select or
    // one that would return more than one row.
    try rows("SELECT count(*) FROM (SELECT a, (SELECT b.a FROM g b) AS s FROM g) ss", &.{"3"});
    try rows("SELECT count(*) FROM (WITH c AS (SELECT * FROM g) SELECT a, (SELECT c.a FROM c WHERE c.a >= g.a) AS s FROM g) ss", &.{"3"});
    // Read outputs, DISTINCT and set operations still compute them.
    try fails("SELECT s FROM (SELECT a, (SELECT b.a FROM g b) AS s FROM g) ss", "CardinalityViolation", null, null);
    try fails("SELECT count(*) FROM (SELECT DISTINCT a, (SELECT b.a FROM g b) AS s FROM g) ss", "CardinalityViolation", null, null);
    try fails("SELECT count(*) FROM (SELECT a FROM g UNION ALL SELECT (SELECT b.a FROM g b)) ss", "CardinalityViolation", null, null);
    try rows("SELECT a, (SELECT max(b.a) FROM g b WHERE b.a < g.a) FROM g ORDER BY 1", &.{ "1|NULL", "2|1", "3|2" });
}

fn primaryKeyViews() !void {
    // A view grouping by the primary key and reading other columns through
    // it depends on the constraint (check_functional_grouping).
    try db.execute("CREATE TABLE pk(id INTEGER PRIMARY KEY, v TEXT)", &result);
    try db.execute("CREATE VIEW pkv AS SELECT id, v FROM pk GROUP BY id", &result);
    try db.execute("CREATE VIEW pkw AS SELECT id, v FROM pk", &result);
    try fails("ALTER TABLE pk DROP CONSTRAINT pk_pkey", "cannot drop constraint pk_pkey on table pk because other objects depend on it", null, "Use DROP ... CASCADE to drop the dependent objects too.");
    try check(std.mem.eql(u8, db.messages.text(.detail), "view pkv depends on constraint pk_pkey on table pk"));
    try db.execute("DROP VIEW pkv", &result);
    try db.execute("ALTER TABLE pk DROP CONSTRAINT pk_pkey", &result);
    try fails("CREATE VIEW pkv AS SELECT id, v FROM pk GROUP BY id", "column \"pk.v\" must appear in the GROUP BY clause or be used in an aggregate function", null, null);
}

fn correlatedFrames() !void {
    // A frame offset may read the enclosing query (only this level's
    // variables are refused); it is evaluated once per outer row.
    try db.execute("CREATE TABLE fw(id INTEGER, v INTEGER)", &result);
    try db.execute("INSERT INTO fw VALUES (1, 10), (2, 20), (3, 30), (4, 40)", &result);
    try rows("SELECT o.id, (SELECT array_agg(s) FROM (SELECT sum(v) OVER (ORDER BY id ROWS BETWEEN o.id PRECEDING AND CURRENT ROW) AS s FROM fw) x) FROM fw o ORDER BY 1", &.{ "1|{10,30,50,70}", "2|{10,30,60,90}", "3|{10,30,60,100}", "4|{10,30,60,100}" });
    try rows("SELECT o.id, (SELECT array_agg(s) FROM (SELECT sum(v) OVER (ORDER BY id RANGE BETWEEN CURRENT ROW AND o.id - 1 FOLLOWING) AS s FROM fw) x) FROM fw o ORDER BY 1", &.{ "1|{10,20,30,40}", "2|{30,50,70,40}", "3|{60,90,70,40}", "4|{100,90,70,40}" });
    try rows("SELECT o.id, (SELECT sum(v) OVER (ORDER BY id ROWS BETWEEN o.id PRECEDING AND CURRENT ROW) FROM fw ORDER BY id DESC LIMIT 1) FROM fw o ORDER BY 1", &.{ "1|70", "2|90", "3|100", "4|100" });
    try fails("SELECT sum(v) OVER (ORDER BY id ROWS BETWEEN id PRECEDING AND CURRENT ROW) FROM fw", "argument of ROWS must not contain variables", "id PRECEDING", null);
    try fails("SELECT (SELECT sum(v) OVER (ORDER BY id ROWS BETWEEN o.id - 2 PRECEDING AND CURRENT ROW) FROM fw LIMIT 1) FROM fw o", "frame starting offset must not be negative", null, null);
}

fn usingOperators() !void {
    // ORDER BY ... USING: the operator must exist for the key's type and
    // be a btree `<` or `>` (addTargetToSortList).
    try rows("SELECT a FROM g ORDER BY a USING >", &.{ "3", "2", "1" });
    try rows("SELECT a FROM g ORDER BY ROW(a, c) USING *>", &.{ "3", "2", "1" });
    try rows("SELECT a FROM g UNION SELECT 4 ORDER BY 1 USING >", &.{ "4", "3", "2", "1" });
    const hint = "Ordering operators must be \"<\" or \">\" members of btree operator families.";
    try fails("SELECT a FROM g ORDER BY a USING =", "operator = is not a valid ordering operator", null, hint);
    try fails("SELECT a FROM g ORDER BY a USING >=", "operator >= is not a valid ordering operator", null, hint);
    try fails("SELECT a FROM g UNION SELECT 4 ORDER BY 1 USING <>", "operator <> is not a valid ordering operator", null, hint);
    try fails("SELECT a FROM g ORDER BY a USING *<", "operator does not exist: integer *< integer", null, null);
    try fails("SELECT a FROM g ORDER BY a USING @@", "operator does not exist: integer @@ integer", null, null);
}

/// A function with OUT parameters whose body returns one row value
/// (rangefuncs.sql, bug #5777): the validator accepts it and each call
/// spreads the row's fields by position (convert_tuples_by_position).
fn returnedRows() !void {
    try db.execute("CREATE FUNCTION rowbar(OUT integer, OUT numeric) AS $$ SELECT (1, 2.1) $$ LANGUAGE sql", &result);
    try rows("SELECT * FROM rowbar()", &.{"1|2.1"});
    try db.execute("CREATE OR REPLACE FUNCTION rowbar(OUT integer, OUT numeric) AS $$ SELECT (1, 2) $$ LANGUAGE sql", &result);
    try fails("SELECT * FROM rowbar()", "function return row and query-specified return row do not match", null, null);
    try check(std.mem.eql(u8, db.messages.text(.detail), "Returned type integer at ordinal position 2, but query expects numeric."));
    try db.execute("CREATE OR REPLACE FUNCTION rowbar(OUT integer, OUT numeric) AS $$ SELECT (1, 2.1, 3) $$ LANGUAGE sql", &result);
    try fails("SELECT * FROM rowbar()", "function return row and query-specified return row do not match", null, null);
    try check(std.mem.eql(u8, db.messages.text(.detail), "Returned row contains 3 attributes, but query expects 2."));
    try db.execute("DROP FUNCTION rowbar()", &result);
}

/// GROUPING() of a grouped sub-select names the same query text as the
/// grouping expression (groupingsets.sql, gstest5).
fn groupingSublinks() !void {
    try db.execute("CREATE TABLE gs5(id INTEGER PRIMARY KEY, v INTEGER)", &result);
    try db.execute("INSERT INTO gs5 VALUES (1, 1), (2, 2)", &result);
    try rows("SELECT grouping((SELECT t1.v FROM gs5 t2 WHERE id = t1.id)), (SELECT t1.v FROM gs5 t2 WHERE id = t1.id) AS s FROM gs5 t1 GROUP BY GROUPING SETS (v, s) ORDER BY 1, 2", &.{ "0|1", "0|2", "1|NULL", "1|NULL" });
    try fails("SELECT grouping((SELECT t1.id FROM gs5 t2 WHERE id = t1.id)) FROM gs5 t1 GROUP BY v", "arguments to GROUPING must be grouping expressions of the associated query level", "(SELECT t1.id", null);
    try db.execute("DROP TABLE gs5", &result);
    // check_agg_arguments: an ordered-set aggregate belongs to its WITHIN
    // GROUP keys' level; a direct argument of a lower level is 42803.
    try fails("SELECT array(SELECT percentile_disc(a) WITHIN GROUP (ORDER BY x) FROM (VALUES (0.3), (0.7)) v(a) GROUP BY a) FROM generate_series(1, 5) g(x)", "outer-level aggregate cannot contain a lower-level variable in its direct arguments", "a) WITHIN", null);
    // assign_hypothetical_collations: two explicit collations are 42P21.
    try fails("SELECT rank('adam'::text COLLATE \"C\") WITHIN GROUP (ORDER BY x COLLATE \"POSIX\") FROM (VALUES ('fred'), ('jim')) v(x)", "collation mismatch between explicit collations \"C\" and \"POSIX\"", "COLLATE \"POSIX\"", null);
    try rows("SELECT rank('adam'::text COLLATE \"C\") WITHIN GROUP (ORDER BY x COLLATE \"C\") FROM (VALUES ('fred'), ('jim')) v(x)", &.{"1"});
    // xid = int4 / xid <> int4 (xideqint4, update.sql's xmax = 0).
    try rows("SELECT '5'::xid = 5, '5'::xid <> 5, '5'::xid = 6::smallint", &.{"t|f|f"});
}

/// Round 14 (close lane): a set operation over a hash-only type (xid:
/// union.sql's HashAggregate), and nextval's untyped literal read by
/// regclassin while parsing (truncate.sql: the literal's position),
/// ALTER INDEX column options and XMLTABLE's reserved option name.
fn closeLane() !void {
    try rows("SELECT '123'::xid UNION SELECT '123'::xid", &.{"123"});
    try fails("SELECT nextval('close_no_seq')", "relation \"close_no_seq\" does not exist", "'close_no_seq'", null);
    // ALTER INDEX ... ALTER COLUMN ... SET (btree_index.sql).
    try db.execute("CREATE INDEX close_g_idx ON g (a)", &result);
    try fails("ALTER INDEX close_g_idx ALTER COLUMN a SET (n_distinct=100)", "ALTER action ALTER COLUMN ... SET cannot be performed on relation \"close_g_idx\"", null, null);
    try check(std.mem.eql(u8, db.messages.text(.detail), "This operation is not supported for indexes."));
    try db.execute("DROP INDEX close_g_idx", &result);
    // XMLTABLE's reserved column option name (xml.sql).
    try fails("SELECT * FROM XMLTABLE (ROW () PASSING null COLUMNS v1 timestamp __pg__is_not_null 1) AS f (v1)", "option name \"__pg__is_not_null\" cannot be used in XMLTABLE", "__pg__is_not_null", null);
}

/// Round 15 (query lane): RETURNING OLD of a row an UPDATE moved to
/// another partition names the partition it left and its ctid there
/// (returning.sql foo_parted).
fn queryLane15() !void {
    try db.execute("DROP VIEW pkw", &result);
    try db.execute("DROP TABLE fw", &result);
    try db.execute("CREATE TABLE fp(a int, b text) PARTITION BY LIST (a)", &result);
    try db.execute("CREATE TABLE fp1 PARTITION OF fp FOR VALUES IN (1)", &result);
    try db.execute("CREATE TABLE fp2 PARTITION OF fp FOR VALUES IN (2)", &result);
    try db.execute("INSERT INTO fp VALUES (1, 'x')", &result);
    try rows("UPDATE fp SET a = 2 WHERE a = 1 RETURNING old.tableoid::regclass::text, old.ctid, old.a, new.tableoid::regclass::text, new.ctid, new.a", &.{"fp1|(0,1)|1|fp2|(0,1)|2"});
    try db.execute("DROP TABLE fp", &result);
}

/// Round 16 (query lane): a `t.*` item of a VALUES row expands into t's
/// columns (transformExpressionList; select.sql nocols).
fn queryLane16() !void {
    try db.execute("CREATE TABLE nc16()", &result);
    try db.execute("INSERT INTO nc16 DEFAULT VALUES", &result);
    try db.execute("SELECT * FROM nc16 n, LATERAL (VALUES (n.*)) v", &result);
    try check(result.row_count == 1 and result.column_count == 0);
    try db.execute("DROP TABLE nc16", &result);
    try rows("SELECT v.* FROM g, LATERAL (VALUES (g.*)) v(x, y, z) ORDER BY 1", &.{ "1|1|x", "2|1|y", "3|2|z" });
    try rows("SELECT v.column3 FROM g, LATERAL (VALUES (g.*, 0)) v WHERE v.column1 = 2", &.{"y"});
    // A SETOF record function without OUT parameters in a select list:
    // one anonymous record per body row (rangefuncs.sql array_to_set).
    try db.execute("CREATE FUNCTION a2s16(anyarray) RETURNS SETOF record AS $$ SELECT i AS \"index\", $1[i] AS \"value\" FROM generate_subscripts($1, 1) i $$ LANGUAGE sql STRICT IMMUTABLE", &result);
    try rows("SELECT a2s16(ARRAY['one', 'two'])", &.{ "(1,one)", "(2,two)" });
    try rows("SELECT * FROM a2s16(ARRAY['one', 'two']) AS t(f1 int, f2 text)", &.{ "1|one", "2|two" });
    // check_sql_fn_retval: a listed type the body's column cannot be
    // coerced to (42P13).
    try fails("SELECT * FROM a2s16(ARRAY['one', 'two']) AS t(f1 point, f2 text)", "return type mismatch in function declared to return record", null, null);
    try check(std.mem.eql(u8, db.messages.text(.detail), "Final statement returns integer instead of point at column 1."));
    try db.execute("DROP FUNCTION a2s16(anyarray)", &result);
    // check_agg_arguments: an outer-level aggregate reading a WITH query
    // of its own block through a sub-select (with.sql cte1; 0A000).
    try fails("SELECT a, (WITH c16(x) AS (SELECT 1) SELECT count((SELECT g.a FROM c16))) FROM g", "outer-level aggregate cannot use a nested CTE", "count((", null);
    try check(std.mem.eql(u8, db.messages.text(.detail), "CTE \"c16\" is below the aggregate's semantic level."));
    // A WITH query of the sub-select itself is its own.
    try rows("SELECT (SELECT count((WITH c16(x) AS (SELECT 1) SELECT x FROM c16)) FROM g) AS n", &.{"3"});
    // ROWS FROM: each function its own column definition list
    // (rangefuncs.sql getrngfunc7 / vw_rngfunc).
    try db.execute("CREATE FUNCTION rf16(int) RETURNS SETOF record AS $$ SELECT $1, 'a'::text UNION ALL SELECT $1 + 1, 'b' $$ LANGUAGE sql", &result);
    try rows("SELECT * FROM ROWS FROM(rf16(1) AS (x int, y text), generate_series(1, 3)) WITH ORDINALITY AS t(a, b, c, n)", &.{ "1|a|1|1", "2|b|2|2", "NULL|NULL|3|3" });
    try rows("SELECT y, x FROM ROWS FROM(generate_series(1, 2), rf16(5) AS (x int, y text))", &.{ "a|5", "b|6" });
    try fails("SELECT * FROM ROWS FROM(generate_series(1, 2), generate_series(1, 3)) AS t(x int, y int)", "ROWS FROM() with multiple functions cannot have a column definition list", "x int", "Put a separate column definition list for each function inside ROWS FROM().");
    try fails("SELECT * FROM ROWS FROM(generate_series(1, 2) AS (x int), rf16(1) AS (x int, y text))", "a column definition list is only allowed for functions returning \"record\"", "x int)", null);
    try db.execute("CREATE VIEW rfv16 AS SELECT * FROM ROWS FROM(rf16(1) AS (x int, y text), generate_series(1, 3)) WITH ORDINALITY AS t(a, b, c, n)", &result);
    try rows("SELECT a, c, n FROM rfv16 WHERE n = 2", &.{"2|2|2"});
    try rows("SELECT pg_get_viewdef('rfv16')", &.{" SELECT a,\n    b,\n    c,\n    n\n   FROM ROWS FROM(rf16(1) AS (x integer, y text), generate_series(1, 3)) WITH ORDINALITY t(a, b, c, n);"});
    try db.execute("DROP VIEW rfv16", &result);
    try db.execute("DROP FUNCTION rf16(int)", &result);
    // ARRAY[]::composite[]: the cast types the empty array (rangefuncs.sql
    // rngfunc2).
    try db.execute("CREATE TYPE ct16 AS (a int, b text)", &result);
    try rows("SELECT cardinality(ARRAY[]::ct16[])", &.{"0"});
    try db.execute("SELECT * FROM unnest(ARRAY[]::ct16[]) u", &result);
    try check(result.row_count == 0 and result.column_count == 2);
    try db.execute("DROP TYPE ct16", &result);
    // resolve_unique_index_expr: a misspelled inference column is a
    // ColumnRef at the clause's `(`, seen with EXCLUDED (insert_conflict.sql).
    try db.execute("CREATE TABLE ic16 (key int PRIMARY KEY, fruit text)", &result);
    try fails("INSERT INTO ic16 VALUES (1, 'Apple') ON CONFLICT (keyy) DO UPDATE SET fruit = excluded.fruit", "column \"keyy\" does not exist", "(keyy)", "Perhaps you meant to reference the column \"ic16.key\" or the column \"excluded.key\".");
    try db.execute("DROP TABLE ic16", &result);
    // pg_relation_size(regclass, fork) (insert.sql large_tuple_test): the
    // main fork is the relation; RamSQL keeps no fsm, vm or init fork.
    try db.execute("CREATE TABLE rs16 (a int)", &result);
    try db.execute("INSERT INTO rs16 VALUES (1)", &result);
    try rows("SELECT pg_relation_size('rs16'::regclass, 'main') = pg_relation_size('rs16'), pg_relation_size('rs16', 'fsm'), pg_relation_size(0, 'heap') IS NULL", &.{"t|0|t"});
    try fails("SELECT pg_relation_size('rs16'::regclass, 'heap')", "invalid fork name", null, "Valid fork names are \"main\", \"fsm\", \"vm\", and \"init\".");
    try db.execute("DROP TABLE rs16", &result);
}

// MERGE ... RETURNING into a two-level partitioned table (merge.sql
// "Sub-partitioning"): old, new and the target's columns of every row.
// Its own database: the main one has no free table slots.
const MergeDB = sql.Database(.{ .tables = 8, .columns = 16, .rows_per_table = 16, .text_bytes = 256, .expr_nodes = 1024, .work_rows = 64, .relations = 8 });
var merge_db: MergeDB = .{};
var merge_result: MergeDB.Result = .{};
fn mergeSubPartitions() !void {
    const setup = [_][]const u8{
        "CREATE TABLE pa_target (logts timestamp, tid integer, balance float, val text) PARTITION BY RANGE (logts)",
        "CREATE TABLE part_m01 PARTITION OF pa_target FOR VALUES FROM ('2017-01-01') TO ('2017-02-01') PARTITION BY LIST (tid)",
        "CREATE TABLE part_m01_odd PARTITION OF part_m01 FOR VALUES IN (1,3,5,7,9) WITH (autovacuum_enabled=off)",
        "CREATE TABLE part_m01_even PARTITION OF part_m01 FOR VALUES IN (2,4,6,8) WITH (autovacuum_enabled=off)",
        "CREATE TABLE part_m02 PARTITION OF pa_target FOR VALUES FROM ('2017-02-01') TO ('2017-03-01') PARTITION BY LIST (tid)",
        "CREATE TABLE part_m02_odd PARTITION OF part_m02 FOR VALUES IN (1,3,5,7,9) WITH (autovacuum_enabled=off)",
        "CREATE TABLE part_m02_even PARTITION OF part_m02 FOR VALUES IN (2,4,6,8) WITH (autovacuum_enabled=off)",
        "CREATE TABLE pa_source (sid integer, delta float) WITH (autovacuum_enabled=off)",
        "INSERT INTO pa_source SELECT id, id * 10  FROM generate_series(1,14) AS id",
        "INSERT INTO pa_target SELECT '2017-01-31', id, id * 100, 'initial' FROM generate_series(1,9,3) AS id",
        "INSERT INTO pa_target SELECT '2017-02-28', id, id * 100, 'initial' FROM generate_series(2,9,3) AS id",
    };
    for (setup) |text| try merge_db.execute(text, &merge_result);
    const source = "MERGE INTO pa_target t USING (SELECT '2017-01-15' AS slogts, * FROM pa_source WHERE sid < 10) s ON t.tid = s.sid WHEN MATCHED THEN UPDATE SET balance = balance + delta, val = val || ' updated by merge' WHEN NOT MATCHED THEN INSERT VALUES (slogts::timestamp, sid, delta, 'inserted by merge') RETURNING merge_action(), old, new, t.*";
    const expected = [_][]const u8{
        "UPDATE|(\"2017-01-31 00:00:00\",1,100,initial)|(\"2017-01-31 00:00:00\",1,110,\"initial updated by merge\")|2017-01-31 00:00:00|1|110|initial updated by merge",
    };
    merge_db.execute(source, &merge_result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    if (merge_result.row_count != 9) std.debug.print("merge returning: {d} rows\n", .{merge_result.row_count});
    try check(merge_result.row_count == 9);
    for (expected, 0..) |wanted, i| {
        var line: [512]u8 = undefined;
        var used: usize = 0;
        for (merge_result.row(i)[0..merge_result.column_count], 0..) |*cell, column| {
            if (column != 0) {
                line[used] = '|';
                used += 1;
            }
            var buffer: [MergeDB.Io.format_bytes]u8 = undefined;
            const text = if (cell.* == .null_value) "NULL" else try MergeDB.Io.format(cell, false, &merge_db.session, &buffer);
            @memcpy(line[used..][0..text.len], text);
            used += text.len;
        }
        if (!std.mem.eql(u8, line[0..used], wanted)) std.debug.print("merge returning row {d} got {s} want {s}\n", .{ i, line[0..used], wanted });
        try check(std.mem.eql(u8, line[0..used], wanted));
    }
}

// MERGE ... RETURNING whose rows are written while the statement holds
// workspace cells above them (round 17): a self-join source
// (generated_stored.sql gtestm) and an UPDATE that moves the row to a
// partition the statement had not scanned yet (merge.sql "update partition
// key to partition not initially scanned"). Its own database.
var merge_db2: MergeDB = .{};
fn mergeLines(target: *MergeDB, source: []const u8, expected: []const []const u8) !void {
    target.execute(source, &merge_result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
    if (merge_result.row_count != expected.len) std.debug.print("{s}: {d} rows, want {d}\n", .{ source, merge_result.row_count, expected.len });
    try check(merge_result.row_count == expected.len);
    for (expected, 0..) |wanted, i| {
        var line: [512]u8 = undefined;
        var used: usize = 0;
        for (merge_result.row(i)[0..merge_result.column_count], 0..) |*cell, column| {
            if (column != 0) {
                line[used] = '|';
                used += 1;
            }
            var buffer: [MergeDB.Io.format_bytes]u8 = undefined;
            const text = if (cell.* == .null_value) "NULL" else try MergeDB.Io.format(cell, false, &target.session, &buffer);
            @memcpy(line[used..][0..text.len], text);
            used += text.len;
        }
        if (!std.mem.eql(u8, line[0..used], wanted)) std.debug.print("{s}: row {d} got {s} want {s}\n", .{ source, i, line[0..used], wanted });
        try check(std.mem.eql(u8, line[0..used], wanted));
    }
}

fn mergeReturningCells() !void {
    merge_db2.execute("CREATE TABLE gtestm (a int PRIMARY KEY, b int GENERATED ALWAYS AS (a * 2) STORED)", &merge_result) catch |err| {
        std.debug.print("gtestm setup: {s}\n", .{@errorName(err)});
        return err;
    };
    merge_db2.execute("INSERT INTO gtestm (a) SELECT g FROM generate_series(1, 10) g", &merge_result) catch |err| {
        std.debug.print("gtestm setup: {s}\n", .{@errorName(err)});
        return err;
    };
    try mergeLines(&merge_db2, "MERGE INTO gtestm t USING gtestm AS s ON 2 * t.a = s.b WHEN MATCHED THEN DELETE RETURNING *", &.{
        "1|2|1|2", "2|4|2|4", "3|6|3|6", "4|8|4|8", "5|10|5|10", "6|12|6|12", "7|14|7|14", "8|16|8|16", "9|18|9|18", "10|20|10|20",
    });
    try merge_db2.execute("DROP TABLE gtestm", &merge_result);
    const setup = [_][]const u8{
        "CREATE TABLE pa_target (tid integer, balance float, val text) PARTITION BY LIST (tid)",
        "CREATE TABLE part1 PARTITION OF pa_target FOR VALUES IN (1,4)",
        "CREATE TABLE part2 PARTITION OF pa_target FOR VALUES IN (2,5,6)",
        "CREATE TABLE part3 PARTITION OF pa_target FOR VALUES IN (3,8,9)",
        "CREATE TABLE part4 PARTITION OF pa_target DEFAULT",
        "CREATE TABLE pa_source (sid integer, delta float)",
        "INSERT INTO pa_source SELECT id, id * 10  FROM generate_series(1,14) AS id",
        "INSERT INTO pa_target SELECT id, id * 100, 'initial' FROM generate_series(1,15,2) AS id",
    };
    for (setup) |text| merge_db2.execute(text, &merge_result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ text, @errorName(err) });
        return err;
    };
    try mergeLines(&merge_db2, "MERGE INTO pa_target t USING pa_source s ON t.tid = s.sid AND t.tid = 1 WHEN MATCHED THEN UPDATE SET tid = tid + 1, balance = balance + delta, val = val || ' updated by merge' RETURNING merge_action(), old, new, t.*", &.{
        "UPDATE|(1,100,initial)|(2,110,\"initial updated by merge\")|2|110|initial updated by merge",
    });
}

// MERGE ... RETURNING with sub-selects (merge.sql "RETURNING"): each
// returned row's sub-selects read merge_action(), OLD and NEW of its
// action, under the statement's snapshot.
var merge_db3: MergeDB = .{};
fn mergeReturningSubqueries() !void {
    const setup = [_][]const u8{
        "CREATE TABLE sq_target (tid integer NOT NULL, balance integer)",
        "CREATE TABLE sq_source (delta integer, sid integer, balance integer DEFAULT 0)",
        "INSERT INTO sq_target(tid, balance) VALUES (1,100), (2,200), (3,300)",
        "INSERT INTO sq_source(sid, delta) VALUES (1,10), (2,20), (4,40)",
        "CREATE TABLE merge_actions(action text, abbrev text)",
        "INSERT INTO merge_actions VALUES ('INSERT', 'ins'), ('UPDATE', 'upd'), ('DELETE', 'del')",
    };
    for (setup) |text| merge_db3.execute(text, &merge_result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ text, @errorName(err) });
        return err;
    };
    try mergeLines(&merge_db3, "MERGE INTO sq_target t USING sq_source s ON tid = sid WHEN MATCHED AND tid >= 2 THEN UPDATE SET balance = t.balance + delta WHEN NOT MATCHED THEN INSERT (balance, tid) VALUES (balance + delta, sid) WHEN MATCHED AND tid < 2 THEN DELETE " ++
        "RETURNING (SELECT abbrev FROM merge_actions WHERE action = merge_action()) AS action, old.tid AS old_tid, old.balance AS old_balance, new.tid AS new_tid, new.balance AS new_balance, (SELECT new.balance - old.balance AS delta_balance), " ++
        "CASE merge_action() WHEN 'INSERT' THEN 'Inserted '||t WHEN 'UPDATE' THEN 'Added '||delta||' to balance' WHEN 'DELETE' THEN 'Removed '||t END AS description", &.{
        "del|1|100|NULL|NULL|NULL|Removed (1,100)",
        "upd|2|200|2|220|20|Added 20 to balance",
        "ins|NULL|NULL|4|40|NULL|Inserted (4,40)",
    });
    // A sub-select is named after its only column (FigureColname).
    try check(std.mem.eql(u8, merge_result.column_names[5].slice(), "delta_balance"));
}

/// Round 17 (query lane): UPDATE ... FROM / DELETE ... USING naming the
/// target again (checkNameSpaceConflicts, join.sql: 42712 without a
/// position); an alias keeps them apart.
fn queryLane17() !void {
    try db.execute("CREATE TABLE xx1 (x1 int, x2 int)", &result);
    try db.execute("INSERT INTO xx1 VALUES (1, 0)", &result);
    try fails("UPDATE xx1 SET x2 = f1 FROM xx1, LATERAL (SELECT * FROM (VALUES (1)) AS v(f1) WHERE f1 = x1) ss", "table name \"xx1\" specified more than once", null, null);
    try fails("DELETE FROM xx1 USING xx1", "table name \"xx1\" specified more than once", null, null);
    try fails("UPDATE xx1 AS t SET x2 = 1 FROM xx1 AS t", "table name \"t\" specified more than once", null, null);
    try db.execute("UPDATE xx1 SET x2 = y.x1 + 1 FROM xx1 AS y WHERE y.x1 = xx1.x1", &result);
    try rows("SELECT x1, x2 FROM xx1", &.{"1|2"});
    // GROUP BY n counts the select list with its stars expanded
    // (rangefuncs.sql: SELECT * FROM rngfunc() GROUP BY 1).
    try rows("SELECT * FROM xx1 GROUP BY 1, 2", &.{"1|2"});
    try rows("SELECT xx1.*, 7 FROM xx1 GROUP BY 3, 2, 1", &.{"1|2|7"});
    try fails("SELECT * FROM xx1 GROUP BY 3", "GROUP BY position 3 is not in select list", "3", null);
    try db.execute("CREATE FUNCTION rngfunc17() RETURNS TABLE(a varchar(5)) AS $$ SELECT 'hello'::varchar(5) $$ LANGUAGE sql STABLE", &result);
    try rows("SELECT * FROM rngfunc17() GROUP BY 1", &.{"hello"});
    try db.execute("DROP FUNCTION rngfunc17()", &result);
    try db.execute("DROP TABLE xx1", &result);
}

// SQL/JSON constructors and IS JSON in views (sqljson.sql \sv): the
// deparser prints PostgreSQL's get_json_constructor / JsonIsPredicate text,
// JSON_ARRAY(query) as the sub-select transformJsonArrayQueryConstructor
// builds. Views one at a time (the database has few free table slots).
fn viewsLane18() !void {
    const cases = [_]struct { create: []const u8, text: []const u8 }{
        .{ .create = "CREATE VIEW jv18 AS SELECT JSON_OBJECT('foo' : '1' FORMAT JSON, 'bar' : 'baz' RETURNING json)",
            .text = " SELECT JSON_OBJECT('foo' : '1'::text FORMAT JSON, 'bar' : 'baz'::text RETURNING json) AS \"json_object\";" },
        .{ .create = "CREATE VIEW jv18 AS SELECT JSON_ARRAY('1' FORMAT JSON, 2 RETURNING json)",
            .text = " SELECT JSON_ARRAY('1'::text FORMAT JSON, 2 RETURNING json) AS \"json_array\";" },
        .{ .create = "CREATE VIEW jv18 AS SELECT JSON_OBJECTAGG(i: ('111' || i)::bytea FORMAT JSON WITH UNIQUE RETURNING text) FILTER (WHERE i > 3) FROM generate_series(1,5) i",
            .text = " SELECT JSON_OBJECTAGG(i : ('111'::text || i)::bytea FORMAT JSON WITH UNIQUE KEYS RETURNING text) FILTER (WHERE i > 3) AS \"json_objectagg\"\n   FROM generate_series(1, 5) i(i);" },
        .{ .create = "CREATE VIEW jv18 AS SELECT JSON_ARRAYAGG(('111' || i)::bytea FORMAT JSON NULL ON NULL RETURNING text) FILTER (WHERE i > 3) FROM generate_series(1,5) i",
            .text = " SELECT JSON_ARRAYAGG(('111'::text || i)::bytea FORMAT JSON NULL ON NULL RETURNING text) FILTER (WHERE i > 3) AS \"json_arrayagg\"\n   FROM generate_series(1, 5) i(i);" },
        .{ .create = "CREATE VIEW jv18 AS SELECT JSON_ARRAY(SELECT i FROM (VALUES (1), (2), (NULL), (4)) foo(i) RETURNING jsonb)",
            .text = " SELECT ( SELECT JSON_ARRAYAGG(q.a RETURNING jsonb) AS \"json_arrayagg\"\n           FROM ( SELECT foo.i\n                   FROM ( VALUES (1), (2), (NULL::integer), (4)) foo(i)) q(a)) AS \"json_array\";" },
        .{ .create = "CREATE VIEW jv18 AS SELECT '1' IS JSON AS \"any\", ('1' || i) IS JSON SCALAR AS \"scalar\", '[]' IS NOT JSON ARRAY AS \"array\", '{}' IS JSON OBJECT WITH UNIQUE AS \"object\" FROM generate_series(1, 3) i",
            .text = " SELECT '1'::text IS JSON AS \"any\",\n    ('1'::text || i) IS JSON SCALAR AS scalar,\n    NOT '[]'::text IS JSON ARRAY AS \"array\",\n    '{}'::text IS JSON OBJECT WITH UNIQUE KEYS AS object\n   FROM generate_series(1, 3) i(i);" },
    };
    for (cases) |case| {
        try db.execute(case.create, &result);
        try rows("SELECT pg_get_viewdef('jv18', true)", &.{case.text});
        try db.execute("DROP VIEW jv18", &result);
    }
}

fn queryLane18() !void {
    try db.execute("CREATE TABLE ag18 (g int, v int, f float8)", &result);
    try db.execute("INSERT INTO ag18 VALUES (1, 3, 1.5), (1, 1, 0.5), (2, NULL, NULL), (2, 2, 2.0)", &result);
    // An ordinary aggregate with ORDER BY folds its argument's type
    // (int4_avg_accum, int4_sum, float8_accum), not the sorted input's
    // (aggregates.sql: avg(c1.f ORDER BY c1.x, c1.y)).
    try rows("SELECT g, avg(v ORDER BY v), sum(v ORDER BY v DESC), avg(f ORDER BY g, v) FROM ag18 GROUP BY g ORDER BY g", &.{ "1|2.0000000000000000|4|1", "2|2.0000000000000000|2|2" });
    // assign_ordered_set_collations: a single WITHIN GROUP key's
    // collation is the result's (aggregates.sql).
    try rows("SELECT pg_collation_for(percentile_disc(1) WITHIN GROUP (ORDER BY x COLLATE \"POSIX\")) FROM (VALUES ('fred'), ('jim')) v(x)", &.{"\"POSIX\""});
    try db.execute("DROP TABLE ag18", &result);
}

/// UPDATE ... FROM and DELETE ... USING whose RETURNING reads the source,
/// at the top and in WITH, and joined by the target's ctid.
fn returnedSources() !void {
    try db.execute("CREATE TABLE rs_t (k text PRIMARY KEY, v int)", &result);
    try db.execute("CREATE TABLE rs_e (k text, w int)", &result);
    try db.execute("INSERT INTO rs_t VALUES ('a', 100), ('b', 200)", &result);
    try db.execute("INSERT INTO rs_e VALUES ('a', 1), ('b', 2)", &result);
    try rows("UPDATE rs_t t SET v = s.w + 1 FROM (SELECT ctid AS c, w FROM rs_e) s WHERE t.ctid = s.c RETURNING t.k, t.v, s.w, t.ctid, old.ctid", &.{ "a|2|1|(0,3)|(0,1)", "b|3|2|(0,4)|(0,2)" });
    try rows("WITH u AS (UPDATE rs_t t SET v = 7 FROM rs_e e WHERE e.k = t.k RETURNING t.k, e.w, old.v, new.v AS n) SELECT * FROM u ORDER BY 1", &.{ "a|1|2|7", "b|2|3|7" });
    try rows("WITH s AS (SELECT t.ctid AS c, e.w FROM rs_t t JOIN rs_e e USING (k)), u AS (UPDATE rs_t t SET v = s.w FROM s WHERE t.ctid = s.c RETURNING t.*, s.w) SELECT * FROM u ORDER BY 1", &.{ "a|1|1", "b|2|2" });
    try rows("WITH u AS (UPDATE rs_t t SET v = 8 FROM rs_e e WHERE e.k = t.k RETURNING t.k, e.w), d AS (DELETE FROM rs_e e USING rs_t t WHERE t.k = e.k RETURNING e.k, t.v) SELECT * FROM u JOIN d USING (k) ORDER BY 1", &.{ "a|1|1", "b|2|2" });
    try rows("SELECT (SELECT count(*) FROM rs_e), array_agg(v) FROM rs_t", &.{"0|{8,8}"});
    try db.execute("INSERT INTO rs_e VALUES ('a', 1), ('b', 2)", &result);
    try rows("WITH u AS (UPDATE rs_t t SET v = 9 FROM rs_e e WHERE e.k = t.k RETURNING t.k, e.w) INSERT INTO rs_e SELECT k || 'x', w * 10 FROM u RETURNING *", &.{ "ax|10", "bx|20" });
    try rows("DELETE FROM rs_t t USING (SELECT t.ctid AS c, e.w FROM rs_t t JOIN rs_e e USING (k)) s WHERE t.ctid = s.c RETURNING t.k, s.w", &.{ "a|1", "b|2" });
    try db.execute("DROP TABLE rs_t, rs_e", &result);
}

/// UPDATE ... FROM / DELETE ... USING over enough rows to be hashed: the
/// same rows as with a condition that is judged for every pair (`+ 0`).
const HashDB = sql.Database(.{ .tables = 8, .columns = 8, .rows_per_table = 160, .text_bytes = 256, .expr_nodes = 1024, .work_rows = 2048, .relations = 6 });

fn hashedSources() !void {
    const hashed = struct {
        var hash_db: HashDB = .{};
        var hash_result: HashDB.Result = .{};

        fn run(source: []const u8) !void {
            hash_db.execute(source, &hash_result) catch |err| {
                std.debug.print("{s}\n  {s}\n", .{ source, @errorName(err) });
                return err;
            };
        }

        fn rows(source: []const u8, expected: []const []const u8) !void {
            try run(source);
            try check(hash_result.row_count == expected.len);
            var buffer: [HashDB.Io.format_bytes]u8 = undefined;
            for (expected, 0..) |line, row| {
                var fields = std.mem.splitScalar(u8, line, '|');
                for (0..hash_result.column_count) |column| {
                    const text = try HashDB.Io.format(&hash_result.row(row)[column], false, HashDB.Result.default_session, &buffer);
                    const wanted = fields.next() orelse return error.QueryLaneContractFailed;
                    if (!std.mem.eql(u8, text, wanted)) std.debug.print("{s}\n  got {s} want {s}\n", .{ source, text, wanted });
                    try check(std.mem.eql(u8, text, wanted));
                }
            }
        }
    };
    for ([_][]const u8{ "hj_a", "hj_b" }) |name| {
        var text: [160]u8 = undefined;
        try hashed.run(try std.fmt.bufPrint(&text, "CREATE TABLE {s} (id int, k text, v int)", .{name}));
        try hashed.run(try std.fmt.bufPrint(&text, "INSERT INTO {s} SELECT g, CASE WHEN g % 7 = 0 THEN NULL ELSE 'k' || g % 40 END, 0 FROM generate_series(1, 120) g", .{name}));
    }
    try hashed.run("CREATE TABLE hj_s (id int, k text, w bigint)");
    // Every key twice, some of them NULL.
    try hashed.run("INSERT INTO hj_s SELECT g % 60, CASE WHEN g % 11 = 0 THEN NULL ELSE 'k' || g % 60 END, g FROM generate_series(1, 120) g");
    const same = "SELECT count(*), count(*) FILTER (WHERE a.v <> 0) > 0 FROM hj_a a JOIN hj_b b ON b.id = a.id AND b.k IS NOT DISTINCT FROM a.k AND b.v = a.v";
    try hashed.run("UPDATE hj_a t SET v = s.w FROM hj_s s WHERE t.id = s.id");
    try hashed.run("UPDATE hj_b t SET v = s.w FROM hj_s s WHERE t.id + 0 = s.id");
    try hashed.rows(same, &.{"120|t"});
    // The first source row of the key, in the source's order.
    try hashed.rows("SELECT id, v FROM hj_a WHERE id IN (1, 59, 60) ORDER BY 1", &.{ "1|1", "59|59", "60|0" });
    try hashed.run("UPDATE hj_a t SET v = s.w * 2 FROM hj_s s JOIN hj_s o ON o.w = s.w WHERE t.k = s.k AND t.id = o.id AND s.w > 60");
    try hashed.run("UPDATE hj_b t SET v = s.w * 2 FROM hj_s s JOIN hj_s o ON o.w = s.w WHERE t.k || '' = s.k AND t.id + 0 = o.id AND s.w > 60");
    try hashed.rows(same, &.{"120|t"});
    try hashed.rows("SELECT count(*) FROM (SELECT 1) q, hj_a WHERE k IS NULL AND v > 120", &.{"0"});
    try hashed.rows("WITH u AS (UPDATE hj_a t SET v = -1 FROM hj_s s WHERE s.k = t.k AND s.w = 1 RETURNING t.id, s.w) SELECT * FROM u ORDER BY 1", &.{ "1|1", "41|1", "81|1" });
    try hashed.rows("UPDATE hj_b t SET v = -1 FROM hj_s s WHERE s.k = t.k AND s.w = 1 AND t.id < 50 RETURNING t.id, s.w, s.k", &.{ "1|1|k1", "41|1|k1" });
    try hashed.run("UPDATE hj_b SET v = -1 WHERE id = 81");
    try hashed.rows(same, &.{"120|t"});
    // A correlated subquery asked by many rows of an UPDATE / DELETE.
    try hashed.run("UPDATE hj_a t SET v = (SELECT s.w FROM hj_s s WHERE s.id = t.id AND s.w > 60)");
    try hashed.run("UPDATE hj_b t SET v = (SELECT s.w FROM hj_s s WHERE s.id + 0 = t.id AND s.w > 60)");
    try hashed.rows("SELECT count(*), count(*) FILTER (WHERE a.v IS NULL), sum(a.v) FROM hj_a a JOIN hj_b b ON b.id = a.id AND b.v IS NOT DISTINCT FROM a.v", &.{"120|61|5310"});
    // It reads the table as it was before the statement.
    try hashed.run("UPDATE hj_a t SET v = (SELECT count(*) FROM hj_a o WHERE o.k = t.k AND o.v IS NULL)");
    try hashed.run("UPDATE hj_b t SET v = (SELECT count(*) FROM hj_b o WHERE o.k || '' = t.k AND o.v IS NULL)");
    try hashed.rows(same, &.{"120|t"});
    try hashed.run("DELETE FROM hj_a t USING hj_s s WHERE s.id = t.id AND s.w % 2 = 0");
    try hashed.run("DELETE FROM hj_b t USING hj_s s WHERE s.id = t.id AND s.w > 90");
    try hashed.rows("SELECT (SELECT count(*) FROM hj_a), (SELECT count(*) FROM hj_b)", &.{"91|91"});
    for ([_][]const u8{ "hj_a", "hj_b" }) |name| {
        var text: [160]u8 = undefined;
        try hashed.run(try std.fmt.bufPrint(&text, "DELETE FROM {s}", .{name}));
        try hashed.run(try std.fmt.bufPrint(&text, "INSERT INTO {s} SELECT g, CASE WHEN g % 7 = 0 THEN NULL ELSE 'k' || g % 40 END, 0 FROM generate_series(1, 120) g", .{name}));
    }
    try hashed.run("DELETE FROM hj_a t WHERE EXISTS (SELECT 1 FROM hj_a o WHERE o.k = t.k AND o.id < t.id)");
    try hashed.run("DELETE FROM hj_b t WHERE EXISTS (SELECT 1 FROM hj_b o WHERE o.k || '' = t.k AND o.id < t.id)");
    try hashed.rows("SELECT (SELECT count(*) FROM hj_a), (SELECT count(*) FROM hj_a a JOIN hj_b b USING (id)), (SELECT count(*) FROM hj_b)", &.{"57|57|57"});
    try hashed.run("DROP TABLE hj_a, hj_b, hj_s");
}

/// Round 19 (query lane): ctid follows PostgreSQL's heap without VACUUM:
/// a new version takes the next position, not a reclaimed one, and a
/// truncated table starts again at (0,1) (returning.sql after TRUNCATE).
fn queryLane19() !void {
    try db.execute("CREATE TABLE ct19 (a int)", &result);
    try db.execute("INSERT INTO ct19 VALUES (1), (2), (3)", &result);
    try db.execute("DELETE FROM ct19 WHERE a = 2", &result);
    try rows("INSERT INTO ct19 VALUES (4) RETURNING ctid", &.{"(0,4)"});
    try rows("UPDATE ct19 SET a = 5 WHERE a = 4 RETURNING old.ctid, new.ctid", &.{"(0,4)|(0,5)"});
    try db.execute("TRUNCATE ct19", &result);
    try db.execute("INSERT INTO ct19 VALUES (1), (2), (3)", &result);
    try rows("INSERT INTO ct19 VALUES (4) RETURNING ctid", &.{"(0,4)"});
    try db.execute("DROP TABLE ct19", &result);
    // record_image operators quantified over a record array
    // (aggregates.sql: a *= any (array[row(1.0)::avg_rec])).
    try rows("SELECT row(1.0) *= ANY (ARRAY[row(1.00)]), row(1.0) *= ANY (ARRAY[row(1.00), row(1.0)]), row(1.0) *= ALL (ARRAY[row(1.0), row(1.00)])", &.{"f|t|f"});
}

/// Round 20 (answers lane): results that differed from PostgreSQL 18.7's in
/// join.sql, tsrf.sql, update.sql, insert.sql, merge.sql, aggregates.sql and
/// window.sql. Its own databases: the main one has no free table slots.
var answers_db: MergeDB = .{};
var answers_parts: MergeDB = .{};
var answers_merge: MergeDB = .{};
/// Cases of this round that failed; every one is reported before the
/// contract fails.
var answers_failures: usize = 0;
fn setUp(target: *MergeDB, statements: []const []const u8) void {
    for (statements) |text| target.execute(text, &merge_result) catch |err| {
        std.debug.print("{s}: {s} {s}\n", .{ text, @errorName(err), if (target.messages.describes(err)) target.messages.text(.message) else "" });
        answers_failures += 1;
    };
}
fn answersLines(target: *MergeDB, source: []const u8, expected: []const []const u8) void {
    mergeLines(target, source, expected) catch |err| {
        if (target.messages.describes(err)) std.debug.print("  {s}\n", .{target.messages.text(.message)});
        answers_failures += 1;
    };
}
fn refuses(target: *MergeDB, source: []const u8, message: []const u8, detail: []const u8) void {
    assertions += 2;
    if (target.execute(source, &merge_result)) |_| {
        std.debug.print("accepted: {s}\n", .{source});
        answers_failures += 1;
    } else |err| {
        const described = target.messages.describes(err);
        const got = if (described) target.messages.text(.message) else @errorName(err);
        const got_detail = if (described) target.messages.text(.detail) else "";
        if (std.mem.eql(u8, got, message) and std.mem.eql(u8, got_detail, detail)) return;
        std.debug.print("{s}: got \"{s}\" / \"{s}\"\n", .{ source, got, got_detail });
        answers_failures += 1;
    }
}

fn answersQueries() void {
    const d = &answers_db;
    // DISTINCT ON runs below the select list's set-returning calls unless
    // ORDER BY reads one (make_sort_input_target).
    const t = "FROM (VALUES (3, 2), (3,1), (1,1), (1,4), (5,3), (5,1)) AS t(a, b)";
    answersLines(d, "SELECT DISTINCT ON (a) a, b, generate_series(1,3) g " ++ t ++ " ORDER BY a, b DESC", &.{ "1|4|1", "1|4|2", "1|4|3", "3|2|1", "3|2|2", "3|2|3", "5|3|1", "5|3|2", "5|3|3" });
    answersLines(d, "SELECT DISTINCT ON (a) a, b, generate_series(1,3) g " ++ t ++ " ORDER BY a, b DESC, g DESC", &.{ "1|4|3", "3|2|3", "5|3|3" });
    answersLines(d, "SELECT DISTINCT ON (a) a, b, generate_series(1,3) g " ++ t, &.{ "1|1|1", "3|2|1", "5|3|1" });
    answersLines(d, "SELECT DISTINCT ON (g) a, b, generate_series(1,3) g " ++ t, &.{ "3|2|1", "5|1|2", "3|1|3" });
    setUp(d, &.{
        "CREATE TABLE b (id int PRIMARY KEY, c_id int)", "CREATE TABLE d (a int, b int)",
        "INSERT INTO b VALUES (0, 0), (1, NULL)",         "INSERT INTO d VALUES (1, 3), (2, 2), (3, 1)",
    });
    answersLines(d, "select d.* from d left join (select distinct on (id) id, generate_series(1, 2) as g from b order by id) s on d.a = s.id order by 1, 2", &.{ "1|3", "1|3", "2|2", "3|1" });
    // A JOIN ... USING alias is a row of the merged columns by name.
    answersLines(d, "SELECT row_to_json(x.*) FROM (VALUES (1, 'one')) j1(i, t) JOIN (VALUES (1, -1)) j2(i, k) USING (i) AS x", &.{"{\"i\":1}"});
    // LATERAL inside a joined operand reads the items before the operand
    // (join.sql: 80 rows).
    setUp(d, &.{
        "CREATE TABLE int4_tbl (f1 int4)", "INSERT INTO int4_tbl VALUES (0), (123456), (-123456), (2147483647), (-2147483647)",
        "CREATE TABLE int8_tbl (q1 int8, q2 int8)",
        "INSERT INTO int8_tbl VALUES (123, 456), (123, 4567890123456789), (4567890123456789, 123), (4567890123456789, 4567890123456789), (4567890123456789, -4567890123456789)",
    });
    answersLines(d, "select t1.f1, s1.f1, t3.q2 from (values (1), (2)) t1(f1), lateral (select t1.f1 offset 0) s1 full join (values (2, 20), (3, 30)) t3(q1, q2) on s1.f1 = t3.q1 order by 1, 2 nulls last, 3", &.{ "1|1|NULL", "1|NULL|20", "1|NULL|30", "2|2|20", "2|NULL|30" });
    answersLines(d, "select a.x, s.y, b.z from (values (1), (2)) a(x) left join ((values (1), (2)) b(z) cross join lateral (select a.x * 10 + b.z) s(y)) on b.z >= a.x order by 1, 2", &.{ "1|11|1", "1|12|2", "2|22|2" });
    answersLines(d, "select ss1.d1 from int4_tbl as t1 inner join int4_tbl as t2 on t1.f1 = t2.f1 inner join int8_tbl as i8 left join int4_tbl as i4 inner join (select 64::int4 as d1 from int4_tbl t3, lateral (select abs(t3.f1) + random()) ss0(x) where t3.f1 < 0) as ss1 on i4.f1 = ss1.d1 on i8.q1 = i4.f1 on t1.f1 = ss1.d1 where t1.f1 < i4.f1", &.{});
    // Casts to information_schema's own domains (information_schema.sql):
    // the base type's conversion, then the domain's CHECK.
    answersLines(d, "select 1::information_schema.cardinal_number, 'l'::information_schema.character_data, 'n'::information_schema.sql_identifier, 'YES'::information_schema.yes_or_no, null::information_schema.cardinal_number", &.{"1|l|n|YES|NULL"});
    answersLines(d, "select x from (select f1::information_schema.cardinal_number + 1 as x from int4_tbl where f1 between 0 and 200000) s order by x", &.{ "1", "123457" });
    answersLines(d, "select x from (select '{3,4}'::information_schema.cardinal_number[] as x) s", &.{"{3,4}"});
    answersLines(d, "select tname from (select nspname::information_schema.sql_identifier as tname from pg_namespace) s where tname = 'pg_catalog'", &.{"pg_catalog"});
    refuses(d, "select (-1)::information_schema.cardinal_number", "value for domain information_schema.cardinal_number violates check constraint \"cardinal_number_domain_check\"", "");
    refuses(d, "select min(f1::information_schema.cardinal_number) from int4_tbl", "value for domain information_schema.cardinal_number violates check constraint \"cardinal_number_domain_check\"", "");
    refuses(d, "select '{3,-4}'::information_schema.cardinal_number[]", "value for domain information_schema.cardinal_number violates check constraint \"cardinal_number_domain_check\"", "");
    refuses(d, "select 'no'::information_schema.yes_or_no", "value for domain information_schema.yes_or_no violates check constraint \"yes_or_no_check\"", "");
    // join.sql: the same over a domain column (int4 = cardinal_number).
    answersLines(d, "select ss1.d1 from int4_tbl as t1 inner join int4_tbl as t2 on t1.f1 = t2.f1 inner join int8_tbl as i8 left join int4_tbl as i4 inner join (select 64::information_schema.cardinal_number as d1 from int4_tbl t3, lateral (select abs(t3.f1) + random()) ss0(x) where t3.f1 < 0) as ss1 on i4.f1 = ss1.d1 on i8.q1 = i4.f1 on t1.f1 = ss1.d1 where t1.f1 < i4.f1", &.{});
    refuses(d, "select * from int8_tbl x cross join (int4_tbl x cross join lateral (select x.f1) ss)", "table reference \"x\" is ambiguous", "");
    refuses(d, "select * from int8_tbl x cross join (int4_tbl x cross join int4_tbl y)", "table name \"x\" specified more than once", "");
    // A foreign key onto its own table's unique index.
    setUp(d, &.{
        "CREATE TABLE fkest (x integer, x10 integer, x10b integer, x100 integer)", "INSERT INTO fkest VALUES (1, 0, 0, 0), (10, 1, 1, 0)",
        "CREATE UNIQUE INDEX ON fkest(x, x10, x100)", "ALTER TABLE fkest ADD CONSTRAINT fk FOREIGN KEY (x, x10b, x100) REFERENCES fkest (x, x10, x100)",
    });
    refuses(d, "INSERT INTO fkest VALUES (2, 0, 1, 0)", "insert or update on table \"fkest\" violates foreign key constraint \"fk\"", "Key (x, x10b, x100)=(2, 1, 0) is not present in table \"fkest\".");
    setUp(d, &.{ "DROP TABLE fkest", "DROP TABLE int8_tbl", "DROP TABLE b" });
    // ORDER BY r USING *< tells -0 from 0; DISTINCT keeps both.
    answersLines(d, "select array_agg(distinct r order by r using <, r using *<) from (values (row(-0.0::float8)), (row(0.0::float8))) v(r), generate_series(1,2) i", &.{"{(0),(-0)}"});
    answersLines(d, "select array_agg(r order by r using <, r using *<) from (values (row(-0.0::float8)), (row(0.0::float8))) v(r)", &.{"{(0),(-0)}"});
    // ON CONFLICT DO UPDATE locks the row it updates: xmax is its own.
    setUp(d, &.{ "CREATE TABLE upsert_test (a int primary key, b text)", "INSERT INTO upsert_test VALUES (1, 'Foo')" });
    answersLines(d, "INSERT INTO upsert_test VALUES (1, 'Bar') ON CONFLICT(a) DO UPDATE SET b = excluded.b RETURNING b, xmin = pg_current_xact_id()::xid, xmax = pg_current_xact_id()::xid", &.{"Bar|t|t"});
    // A user window function (window.sql nth_value_def).
    setUp(d, &.{"CREATE FUNCTION nth_value_def(val anyelement, n integer = 1) RETURNS anyelement LANGUAGE internal WINDOW IMMUTABLE STRICT AS 'window_nth_value'"});
    const ten = " OVER (PARTITION BY four), ten, four FROM (VALUES (0, 0), (0, 0), (4, 0), (1, 1), (1, 1), (7, 1), (9, 1), (0, 2), (1, 3), (3, 3)) s(ten, four) ORDER BY four, ten";
    answersLines(d, "SELECT nth_value_def(n := 2, val := ten)" ++ ten, &.{ "0|0|0", "0|0|0", "0|4|0", "1|1|1", "1|1|1", "1|7|1", "1|9|1", "NULL|0|2", "3|1|3", "3|3|3" });
    answersLines(d, "SELECT nth_value_def(ten)" ++ ten, &.{ "0|0|0", "0|0|0", "0|4|0", "1|1|1", "1|1|1", "1|7|1", "1|9|1", "0|0|2", "1|1|3", "1|3|3" });
    answersLines(d, "SELECT prokind FROM pg_proc WHERE proname = 'nth_value_def'", &.{"w"});
    refuses(d, "SELECT nth_value_def(1)", "window function nth_value_def requires an OVER clause", "");
}

/// Round 21 (answers lane): joins whose product must not be made, the sizes
/// of pg_class and a child's row where a parent's row type is declared. The
/// databases hold 64 row references, less than either join's product.
var answers21_db: MergeDB = .{};
var answers21_sizes: MergeDB = .{};
fn answersJoins21() void {
    const d = &answers21_db;
    setUp(d, &.{
        "CREATE TABLE ta (unique1 int, unique2 int)",
        "CREATE TABLE tb (unique1 int, unique2 int)",
        "INSERT INTO ta SELECT g, 15 - g FROM generate_series(0, 15) g",
        "INSERT INTO tb SELECT g, 15 - g FROM generate_series(0, 15) g",
    });
    // join.sql: "lateral with VALUES" (tenk1: 10000 rows each).
    answersLines(d, "select count(*) from ta a, tb b join lateral (values(a.unique1)) ss(x) on b.unique2 = ss.x", &.{"16"});
    answersLines(d, "select count(*) from ta a, tb b join lateral (values(a.unique1),(-1)) ss(x) on b.unique2 = ss.x", &.{"16"});
    answersLines(d, "select a.unique1, b.unique1, ss.x from ta a, tb b join lateral (values(a.unique1),(null::int),(a.unique1 + 2)) ss(x) on b.unique2 = ss.x where b.unique1 > a.unique1 and a.unique1 < 7 and b.unique1 <> 10 order by 1, 2", &.{ "0|13|2", "0|15|0", "1|12|3", "1|14|1", "2|11|4", "2|13|2", "3|12|3", "4|9|6", "4|11|4", "5|8|7", "6|7|8", "6|9|6" });
    // groupingsets.sql: a condition on a subquery's product.
    answersLines(d, "select x, y from (select t1.unique1 as x, t1.unique2 as y from ta t1, tb t2) as t where x = 1 group by grouping sets (x, y) order by 1 nulls last", &.{ "1|NULL", "NULL|14" });
    answersLines(d, "select x, y from (select a.unique1 as x, b.unique2 as y from ta a, tb b) as t where x = 1 and y < 3 order by 1, 2", &.{ "1|0", "1|1", "1|2" });
    answersLines(d, "select x, not x as not_x, q2 from (select a.unique1 = 1 as x, b.unique1 as q1, b.unique2 as q2 from ta a, tb b) as t where x and q2 > 13 group by grouping sets (x, q2) order by 3 nulls last", &.{ "NULL|NULL|14", "NULL|NULL|15", "t|f|NULL" });
    // A condition that can fail stays above the product: PostgreSQL's
    // own order for a leakproof and a leaky condition is not promised,
    // but the rows are.
    answersLines(d, "select x from (select a.unique1 as x, b.unique1 as y from (values (0), (2)) a(unique1), (values (1)) b(unique1)) t where x <> 0 and 4 / x = 2", &.{"2"});
    // inherit.sql: a function of a parent's row type, columns by name.
    setUp(d, &.{
        "DROP TABLE ta",                                                                "DROP TABLE tb",
        "CREATE TABLE p1(ff1 int)",                                                     "CREATE TABLE p2(f1 text)",
        "CREATE FUNCTION p2text(p2) RETURNS text AS 'select $1.f1' LANGUAGE sql",       "CREATE TABLE c1(f3 int) INHERITS (p1, p2)",
        "INSERT INTO c1 VALUES (123456789, 'hi', 42)",
    });
    answersLines(d, "select p2text(c1.*) from c1", &.{"hi"});
    answersLines(d, "select p2text(c1) from c1", &.{"hi"});
    answersLines(d, "select c1::p1, c1::p2, c1::p1::text from c1", &.{"(123456789)|(hi)|(123456789)"});
    setUp(d, &.{"CREATE TABLE lone(ff1 int)"});
    refuses(d, "select p2text(lone) from lone", "function p2text(lone) does not exist", "");
}

/// groupingsets.sql writes pg_class.reltuples as superuser.
fn answersSizes21() void {
    const d = &answers21_sizes;
    const read = "SELECT reltuples, relpages FROM pg_class WHERE relname = 'gs'";
    setUp(d, &.{ "CREATE TABLE gs (a int)", "CREATE TABLE other (a int)", "UPDATE pg_class SET reltuples = 10 WHERE relname = 'gs'" });
    answersLines(d, "SELECT relname::text, reltuples FROM pg_class WHERE relname IN ('gs', 'other') ORDER BY 1", &.{ "gs|10", "other|-1" });
    setUp(d, &.{"UPDATE pg_catalog.pg_class c SET reltuples = c.reltuples + 1, relpages = v.n FROM (VALUES (7)) v(n) WHERE c.oid = 'gs'::regclass"});
    answersLines(d, read, &.{"11|7"});
    // Undone with the transaction and with a savepoint; other
    // transactions see the change after the commit.
    sizesInTransaction(d, 50, .abort, 11);
    sizesInTransaction(d, 60, .rollback_to, 11);
    sizesInTransaction(d, 70, .commit, 70);
    // Every other catalog write stays refused, and so does this one for a
    // role that is not a superuser.
    refuses(d, "UPDATE pg_class SET relname = 'x' WHERE relname = 'gs'", "permission denied for table pg_class", "");
    refuses(d, "UPDATE pg_class SET reltuples = 1, relname = 'x' WHERE relname = 'gs'", "permission denied for table pg_class", "");
    refuses(d, "DELETE FROM pg_class WHERE relname = 'gs'", "permission denied for table pg_class", "");
    setUp(d, &.{ "CREATE ROLE plain21", "SET ROLE plain21" });
    refuses(d, "UPDATE pg_class SET reltuples = 1 WHERE relname = 'gs'", "permission denied for table pg_class", "");
    setUp(d, &.{"RESET ROLE"});
    answersLines(d, read, &.{"70|7"});
}


const SizesEnd = enum { abort, rollback_to, commit };
fn sizesInTransaction(d: *MergeDB, wanted: f32, end: SizesEnd, after: f32) void {
    changeSizes(d, wanted, end, after) catch |err| {
        std.debug.print("pg_class sizes, {s}: {s}\n", .{ @tagName(end), @errorName(err) });
        answers_failures += 1;
    };
}
fn changeSizes(d: *MergeDB, wanted: f32, end: SizesEnd, after: f32) !void {
    const read = "SELECT reltuples FROM pg_class WHERE relname = 'gs'";
    try d.execute(read, &merge_result);
    const before = merge_result.row(0)[0].float4;
    const slot = try d.begin();
    var open = true;
    errdefer if (open) d.abort(slot);
    try d.savepoint(slot, "s");
    var text: [96]u8 = undefined;
    try d.statement(slot, try std.fmt.bufPrint(&text, "UPDATE pg_class SET reltuples = {d} WHERE relname = 'gs'", .{wanted}), &merge_result, .{});
    try d.statement(slot, read, &merge_result, .{});
    try check(merge_result.row(0)[0].float4 == wanted);
    try d.execute(read, &merge_result);
    try check(merge_result.row(0)[0].float4 == before);
    switch (end) {
        .abort => d.abort(slot),
        .rollback_to => {
            _ = try d.rollbackTo(slot, "s");
            try d.statement(slot, read, &merge_result, .{});
            try check(merge_result.row(0)[0].float4 == before);
            d.publishCommit(slot);
        },
        .commit => d.publishCommit(slot),
    }
    open = false;
    try d.execute(read, &merge_result);
    try check(merge_result.row(0)[0].float4 == after);
}

fn answersPartitions() void {
    const d = &answers_parts;
    // update.sql: a row the UPDATE moves meets the view's check option.
    setUp(d, &.{
        "CREATE TABLE range_parted (a text, b bigint, c numeric) PARTITION BY RANGE (a, b)",
        "CREATE TABLE part_b_10_b_20 PARTITION OF range_parted FOR VALUES FROM ('b', 10) TO ('b', 20)",
        "CREATE TABLE part_a_1_a_10 PARTITION OF range_parted FOR VALUES FROM ('a', 1) TO ('a', 10)",
        "CREATE TABLE part_def PARTITION OF range_parted DEFAULT",
        "CREATE VIEW upview AS SELECT * FROM range_parted WHERE (select c > 100) WITH CHECK OPTION",
        "INSERT INTO range_parted VALUES ('a', 4, 200)",
    });
    refuses(d, "UPDATE upview set a = 'b', b = 15, c = 90 WHERE b = 4", "new row violates check option for view \"upview\"", "Failing row contains (b, 15, 90).");
    setUp(d, &.{"UPDATE upview set a = 'b', b = 15 WHERE b = 4"});
    answersLines(d, "SELECT tableoid::regclass::text, * FROM range_parted", &.{"part_b_10_b_20|b|15|200"});
    // The default partition's constraint lists its siblings in bound order.
    answersLines(d, "SELECT pg_get_partition_constraintdef('part_def'::regclass)", &.{"(NOT ((a IS NOT NULL) AND (b IS NOT NULL) AND (((a = 'a'::text) AND (b >= '1'::bigint) AND (b < '10'::bigint)) OR ((a = 'b'::text) AND (b >= '10'::bigint) AND (b < '20'::bigint)))))"});
    setUp(d, &.{ "DROP VIEW upview", "DROP TABLE range_parted" });
    // insert.sql: a routed row's failing partition constraint shows the
    // columns of the table the statement names.
    setUp(d, &.{
        "create table mlparted5 (c text, a int not null, b int not null) partition by list (c)",
        "create table mlparted5a (a int not null, c text, b int not null)",
        "alter table mlparted5 attach partition mlparted5a for values in ('a')",
        "create function mlparted5abrtrig_func() returns trigger as $$ begin new.c = 'b'; return new; end; $$ language plpgsql",
        "create trigger mlparted5abrtrig before insert on mlparted5a for each row execute procedure mlparted5abrtrig_func()",
    });
    refuses(d, "insert into mlparted5 (a, b, c) values (1, 40, 'a')", "new row for relation \"mlparted5a\" violates partition constraint", "Failing row contains (b, 1, 40).");
}

fn answersMerge() void {
    const d = &answers_merge;
    setUp(d, &.{
        "CREATE TABLE sq_target (tid integer NOT NULL, balance integer)", "CREATE TABLE sq_source (delta integer, sid integer)",
        "INSERT INTO sq_target VALUES (1,100), (2,200), (3,300)",         "INSERT INTO sq_source VALUES (10, 1), (20, 2), (40, 4)",
        "CREATE TABLE merge_log (tid integer NOT NULL, last_change text)", "INSERT INTO merge_log VALUES (1, 'Original value')",
        "UPDATE sq_source SET delta = 20 WHERE sid = 2",
    });
    // merge.sql "RETURNING in CTEs": MERGE as a data-modifying WITH entry.
    const m = "WITH m AS (MERGE INTO sq_target t USING sq_source s ON tid = sid WHEN MATCHED AND tid >= 2 THEN UPDATE SET balance = t.balance + delta WHEN NOT MATCHED THEN INSERT (balance, tid) VALUES (delta, sid) WHEN MATCHED AND tid < 2 THEN DELETE " ++
        "RETURNING merge_action() AS action, old AS old_data, new AS new_data, t.*, CASE merge_action() WHEN 'INSERT' THEN 'Inserted '||t WHEN 'UPDATE' THEN 'Added '||delta||' to balance' WHEN 'DELETE' THEN 'Removed '||t END AS description), " ++
        "m2 AS (MERGE INTO merge_log l USING m ON l.tid = m.tid WHEN MATCHED THEN UPDATE SET last_change = description WHEN NOT MATCHED THEN INSERT VALUES (m.tid, description) RETURNING m.*, merge_action() AS log_action, old AS old_log, new AS new_log, l.*) ";
    answersLines(d, m ++ "SELECT * FROM m2 ORDER BY tid", &.{
        "DELETE|(1,100)|NULL|1|100|Removed (1,100)|UPDATE|(1,\"Original value\")|(1,\"Removed (1,100)\")|1|Removed (1,100)",
        "UPDATE|(2,200)|(2,220)|2|220|Added 20 to balance|INSERT|NULL|(2,\"Added 20 to balance\")|2|Added 20 to balance",
        "INSERT|NULL|(4,40)|4|40|Inserted (4,40)|INSERT|NULL|(4,\"Inserted (4,40)\")|4|Inserted (4,40)",
    });
    answersLines(d, "SELECT * FROM merge_log ORDER BY tid", &.{ "1|Removed (1,100)", "2|Added 20 to balance", "4|Inserted (4,40)" });
    answersLines(d, "SELECT * FROM sq_target ORDER BY tid", &.{ "2|220", "3|300", "4|40" });
    // The entry's own privileges are checked (ACL_DELETE of its target).
    setUp(d, &.{ "CREATE ROLE answers_reader", "GRANT SELECT ON sq_target, sq_source TO answers_reader", "SET ROLE answers_reader" });
    refuses(d, "WITH x AS (DELETE FROM sq_target RETURNING tid) SELECT * FROM x", "permission denied for table sq_target", "");
    refuses(d, "WITH x AS (MERGE INTO sq_target t USING sq_source s ON tid = sid WHEN MATCHED THEN DELETE RETURNING tid) SELECT * FROM x", "permission denied for table sq_target", "");
    setUp(d, &.{ "RESET ROLE", "DROP TABLE merge_log", "DROP TABLE sq_target" });
    // MERGE ... RETURNING over an inheritance family: `m.*` is the named
    // table's columns, whichever child a row is in.
    setUp(d, &.{
        "CREATE TABLE measurement (city_id int not null, logdate date not null, peaktemp int, unitsales int)",
        "CREATE TABLE measurement_y2007 (filler text, peaktemp int, logdate date not null, city_id int not null, unitsales int)",
        "ALTER TABLE measurement_y2007 INHERIT measurement",
        "INSERT INTO measurement_y2007 VALUES ('x', 10, '2007-01-15', 1, 10)",
    });
    answersLines(d, "MERGE INTO measurement m USING (VALUES (1, 5)) nm(city_id, peaktemp) ON m.city_id = nm.city_id WHEN MATCHED THEN UPDATE SET peaktemp = greatest(m.peaktemp, nm.peaktemp) + 1, unitsales = 7 RETURNING merge_action(), m.*, m", &.{"UPDATE|1|2007-01-15|11|7|(1,2007-01-15,11,7)"});
    setUp(d, &.{"DROP TABLE measurement CASCADE"});
    // merge.sql "test RLS enforcement": the partitioned table's policies.
    setUp(d, &.{
        "CREATE TABLE pa_target (tid integer, balance float, val text) PARTITION BY LIST (tid)",
        "CREATE TABLE part1 PARTITION OF pa_target FOR VALUES IN (0,1,2)", "CREATE TABLE part2 PARTITION OF pa_target DEFAULT",
        "INSERT INTO pa_target SELECT id, id * 100, 'initial' FROM generate_series(1,4) AS id",
        "ALTER TABLE pa_target ENABLE ROW LEVEL SECURITY",                 "ALTER TABLE pa_target FORCE ROW LEVEL SECURITY",
        "CREATE POLICY pa_target_pol ON pa_target USING (tid != 0)",       "GRANT ALL ON pa_target TO answers_reader",
        "SET ROLE answers_reader",
    });
    refuses(d, "MERGE INTO pa_target t USING sq_source s ON t.tid = s.sid AND t.tid IN (1,2,3,4) WHEN MATCHED THEN UPDATE SET tid = tid - 1", "new row violates row-level security policy for table \"pa_target\"", "");
    setUp(d, &.{"RESET ROLE"});
}

var value_heap: [2 << 20]u8 align(16) = undefined;
var value_scratch: [2 << 20]u8 align(16) = undefined;
var result_values: [1 << 20]u8 = undefined;

/// The DETAIL of the last failure.
fn detailIs(expected: []const u8) !void {
    const got = db.messages.text(.detail);
    if (!std.mem.eql(u8, got, expected)) std.debug.print("detail \"{s}\" want \"{s}\"\n", .{ got, expected });
    try check(std.mem.eql(u8, got, expected));
}

/// Round 20 (query lane): rangefuncs, subselect, with, returning and
/// SQL/JSON statements that differed from PostgreSQL 18.7.
fn queryLane20() !void {
    // FULL JOIN of items that read only outer blocks (bug #15741).
    try rows("SELECT * FROM (VALUES (1),(2)) v1(r1) LEFT JOIN LATERAL (SELECT * FROM generate_series(1, v1.r1) AS gs1 LEFT JOIN LATERAL (SELECT * FROM generate_series(1, gs1) AS gs2 LEFT JOIN generate_series(1, gs2) AS gs3 ON TRUE) AS ss1 ON TRUE FULL JOIN generate_series(1, v1.r1) AS gs4 ON FALSE) AS ss0 ON TRUE ORDER BY r1, gs1 NULLS LAST, gs2, gs3, gs4", &.{
        "1|1|1|1|NULL", "1|NULL|NULL|NULL|1", "2|1|1|1|NULL", "2|2|1|1|NULL", "2|2|2|1|NULL", "2|2|2|2|NULL", "2|NULL|NULL|NULL|1", "2|NULL|NULL|NULL|2",
    });
    // ROWS FROM: only the function whose arguments changed is called again.
    try db.execute("CREATE TYPE r20 AS (i int, s bigint)", &result);
    try db.execute("CREATE SEQUENCE s20a", &result);
    try db.execute("CREATE SEQUENCE s20b", &result);
    try db.execute("CREATE FUNCTION f20a(int, int) RETURNS TABLE (i int, s bigint) AS $$ SELECT i, nextval('s20a') FROM generate_series($1, $2) i $$ LANGUAGE sql", &result);
    try db.execute("CREATE FUNCTION f20b(int, int) RETURNS SETOF r20 AS $$ begin for i in $1..$2 loop return next (i, nextval('s20b')); end loop; end; $$ LANGUAGE plpgsql", &result);
    try rows("SELECT * FROM (VALUES (1),(2),(3)) v(r), ROWS FROM (f20a(11,11), f20b(10+r,13))", &.{ "1|11|1|11|1", "1|NULL|NULL|12|2", "1|NULL|NULL|13|3", "2|11|1|12|4", "2|NULL|NULL|13|5", "3|11|1|13|6" });
    try db.execute("DROP FUNCTION f20a(int, int)", &result);
    try db.execute("DROP FUNCTION f20b(int, int)", &result);
    try db.execute("DROP TYPE r20", &result);
    // COALESCE of records in FROM with a column definition list.
    try rows("WITH a(b) AS (VALUES (row(1,2,3))) SELECT c.* FROM a, coalesce(b) AS c(d int, e int, f int)", &.{"1|2|3"});
    try fails("WITH a(b) AS (VALUES (row(1,2,3))) SELECT * FROM a, coalesce(b) AS c(d int, e int)", "function return row and query-specified return row do not match", null, null);
    try detailIs("Returned row contains 3 attributes, but query expects 2.");
    try fails("WITH a(b) AS (VALUES (row(1,2,3))) SELECT * FROM a, coalesce(b) AS c(d int, e int, f float)", "function return row and query-specified return row do not match", null, null);
    try detailIs("Returned type integer at ordinal position 3, but query expects double precision.");
    try fails("WITH RECURSIVE x(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM x LIMIT 10 OFFSET 1) SELECT * FROM x", "OFFSET in a recursive query is not implemented", "1) SELECT * FROM x", null);
    // A LATERAL block's ON key reads the block's output for each outer row.
    try db.execute("CREATE TABLE t20 (a int, b int)", &result);
    try db.execute("INSERT INTO t20 VALUES (1, 1), (2, 2), (3, 9)", &result);
    try rows("SELECT t1.a, ss.x, ss.b FROM t20 t1 LEFT JOIN LATERAL (SELECT t1.a + t2.a AS x, t2.b FROM t20 t2) ss ON t1.a = ss.b ORDER BY 1", &.{ "1|2|1", "2|4|2", "3|NULL|NULL" });
    // x IN (SELECT ...) over a user `=` operator.
    try fails("SELECT * FROM t20 WHERE a::int8 IN (SELECT '1'::text)", "operator does not exist: bigint = text", "IN (", "No operator matches the given name and argument types. You might need to add explicit type casts.");
    try db.execute("CREATE FUNCTION eq20(int8, text) RETURNS boolean AS $$ SELECT $1::text = $2 $$ LANGUAGE sql", &result);
    try db.execute("CREATE OPERATOR = (procedure = eq20, leftarg = int8, rightarg = text)", &result);
    try rows("SELECT q FROM (VALUES (1::int8), (2), (NULL)) v(q) WHERE q IN (SELECT a::text FROM t20 WHERE a <> 2)", &.{"1"});
    try rows("SELECT q, q IN (SELECT x FROM (VALUES ('1'), (NULL)) w(x)), q NOT IN (SELECT a::text FROM t20) FROM (VALUES (1::int8), (7)) v(q)", &.{ "1|t|f", "7|NULL|t" });
    try db.execute("DROP OPERATOR = (int8, text)", &result);
    try db.execute("DROP FUNCTION eq20(int8, text)", &result);
    // Sub-selects in statements a view's rule rewrites.
    try db.execute("CREATE VIEW v20 AS SELECT * FROM t20 WHERE a > 0", &result);
    try db.execute("CREATE RULE v20_ins AS ON INSERT TO v20 DO INSTEAD INSERT INTO t20 VALUES (new.a, new.b)", &result);
    try db.execute("INSERT INTO v20 (a, b) VALUES (4, (SELECT max(b) FROM t20))", &result);
    try rows("SELECT b FROM t20 WHERE a = 4", &.{"9"});
    try db.execute("CREATE RULE v20_upd AS ON UPDATE TO v20 DO INSTEAD UPDATE t20 SET b = new.b WHERE a = new.a", &result);
    try db.execute("UPDATE v20 SET b = 11 FROM int4(4) i WHERE a = i AND a = (SELECT max(a) FROM t20)", &result);
    try rows("SELECT b FROM t20 WHERE a = 4", &.{"11"});
    try db.execute("DROP VIEW v20", &result);
    // A rule action that reads neither OLD nor NEW runs once; as the
    // rewrite of a WITH entry it supplies the entry's rows.
    try db.execute("CREATE RULE t20_del AS ON DELETE TO t20 DO INSTEAD INSERT INTO t20 VALUES (42, 0) RETURNING *", &result);
    try rows("WITH t AS (DELETE FROM t20 RETURNING *) SELECT * FROM t", &.{"42|0"});
    try rows("SELECT count(*) FROM t20", &.{"5"});
    try db.execute("DROP RULE t20_del ON t20", &result);
    // RETURNING new.x in a trigger function: the trigger's row or the
    // written one (42702).
    try db.execute("CREATE VIEW v20 AS SELECT * FROM t20", &result);
    try db.execute("CREATE FUNCTION trg20() RETURNS trigger AS $$ begin update t20 set b = new.b where a = old.a returning new.a into new.a; return new; end $$ LANGUAGE plpgsql", &result);
    try db.execute("CREATE TRIGGER v20_trg INSTEAD OF UPDATE ON v20 FOR EACH ROW EXECUTE FUNCTION trg20()", &result);
    try fails("UPDATE v20 SET b = 5 WHERE a = 1", "column reference \"new.a\" is ambiguous", null, null);
    try detailIs("It could refer to either a PL/pgSQL variable or a table column.");
    try db.execute("CREATE OR REPLACE FUNCTION trg20() RETURNS trigger AS $$ begin update t20 set b = new.b where a = old.a returning with (new as n) n.a into new.a; return new; end $$ LANGUAGE plpgsql", &result);
    try rows("UPDATE v20 SET b = 5 WHERE a = 1 RETURNING a, b", &.{"1|5"});
    try db.execute("DROP VIEW v20", &result);
    try db.execute("DROP FUNCTION trg20()", &result);
    // JSON_QUERY RETURNING an array of a composite type or a domain.
    try db.execute("CREATE TYPE rec20 AS (a int, t text)", &result);
    try rows("SELECT * FROM unnest(JSON_QUERY(jsonb '[{\"a\": 1, \"t\": \"x\"}, {\"a\": 2}]', '$' RETURNING rec20[]))", &.{ "1|x", "2|NULL" });
    try db.execute("DROP TYPE rec20", &result);
    try db.execute("CREATE DOMAIN dom20 AS int CHECK (VALUE > 0)", &result);
    try rows("SELECT JSON_QUERY(jsonb '[1, 2]', '$' RETURNING dom20[]), JSON_QUERY(jsonb '[\"x\"]', '$' RETURNING dom20[] DEFAULT '{11}' ON ERROR), JSON_QUERY(jsonb '[-1]', '$' RETURNING dom20[])", &.{"{1,2}|{11}|NULL"});
    try db.execute("DROP DOMAIN dom20", &result);
    // With value memory: documents longer than a cell.
    try db.bindValueMemory(&value_heap, &value_scratch, 1 << 20);
    result.bindValueMemory(&result_values);
    try rows("SELECT count(*) FROM (SELECT json_object_keys(json_object(array_agg(g))) FROM (SELECT unnest(array[repeat('f', 100) || n, n::text]) AS g FROM generate_series(1, 25) AS n) x) y", &.{"25"});
    try rows("SELECT xpath('/t/z/text()', ('<t><g>' || repeat('<r><c>1</c></r>', 2000) || '</g><z>7</z></t>')::xml)", &.{"{7}"});
    try db.execute("SET max_stack_depth = '100kB'", &result);
    for ([_][]const u8{ "SELECT repeat('[', 10000)::json", "SELECT repeat('{\"a\":', 10000)::jsonb" }) |source|
        try fails(source, "stack depth limit exceeded", null, "Increase the configuration parameter \"max_stack_depth\" (currently 100kB), after ensuring the platform's stack depth limit is adequate.");
    try db.execute("RESET max_stack_depth", &result);
    try db.execute("CREATE TABLE ck20 (js text, i int, CONSTRAINT ck20_c CHECK (JSON_QUERY(js::jsonb, '$.a' RETURNING char(5) OMIT QUOTES EMPTY ARRAY ON EMPTY) > 'a' COLLATE \"C\"))", &result);
    try rows("SELECT check_clause FROM information_schema.check_constraints WHERE constraint_name = 'ck20_c'", &.{"(JSON_QUERY((js)::jsonb, '$.\"a\"' RETURNING character(5) WITHOUT WRAPPER OMIT QUOTES EMPTY ARRAY ON EMPTY) > ('a'::bpchar COLLATE \"C\"))"});
    try db.execute("DROP TABLE ck20", &result);
}

pub fn main() !void {
    db.session.clock = &fixedClock;
    try grouping();
    try placement();
    try ranges();
    try withQueries();
    try exponents();
    try orderingAndAggregates();
    try havingAndIn();
    try outerAggregates();
    try recursiveForms();
    try unusedOutputs();
    try primaryKeyViews();
    try correlatedFrames();
    try usingOperators();
    try returnedRows();
    try groupingSublinks();
    try closeLane();
    try queryLane15();
    try queryLane16();
    try queryLane17();
    try queryLane18();
    try queryLane19();
    try returnedSources();
    try hashedSources();
    try mergeSubPartitions();
    try mergeReturningCells();
    try mergeReturningSubqueries();
    try viewsLane18();
    answers_db.session.clock = &fixedClock;
    answersQueries();
    answersPartitions();
    answersMerge();
    answersJoins21();
    answersSizes21();
    if (answers_failures != 0) return error.QueryLaneContractFailed;
    try queryLane20();
    std.debug.print("{{\"suite\":\"query-lane\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
}
