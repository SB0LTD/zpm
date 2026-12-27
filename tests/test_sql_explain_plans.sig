//! EXPLAIN plan shapes as PostgreSQL 18 chooses them (round 2, planner
//! lane): explain_plan.sig's statistics, selectivities, join search and
//! upper planning over tables shaped like the regression suite's (tenk1,
//! onek, int4_tbl, the join tests' small tables). Expected plans are
//! PostgreSQL 18.7's text for the same statements (EXPLAIN (COSTS OFF))
//! where RamSQL's executor runs that plan; where it does not, the
//! expectation is the plan the executor really runs (owner, 12-17): its
//! own Sort for ORDER BY / DISTINCT whatever the scan, Unique for
//! DISTINCT ON, set operations as Append + Sort + Unique / SetOp, no
//! presorting for an aggregate's own ORDER BY; joins left-deep in FROM
//! order (Hash Join on the later item's keys, Nested Loop with a probing
//! Index Scan or over Materialize), sublinks as SubPlans, index reads as
//! Bitmap Heap Scans, partitioned tables as a Subquery Scan over their
//! members' Append. The assertion counter proves this suite ran.
const std = @import("std");
const sql = @import("sql");

/// Sized to stay under 2 GB: a larger static image links but cannot start.
const DB = sql.Database(.{ .tables = 24, .columns = 32, .rows_per_table = 10000, .versions_per_table = 10400, .name_bytes = 64, .text_bytes = 120, .nulls_first_ascending = false, .transactions = 4, .expr_nodes = 4096, .relations = 16, .subqueries = 32, .result_rows = 64, .tx_writes = 10400, .table_indexes = 6, .work_rows = 20000 });

var assertions: usize = 0;
var failures: usize = 0;
var db: DB = .{};
var result: DB.Result = .{};

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) failures += 1;
}

var text_buffer: [16384]u8 = undefined;
/// Plan lines joined by newlines.
fn render(r: *const DB.Result) ![]const u8 {
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..r.row_count) |row| {
        if (row != 0) {
            text_buffer[at] = '\n';
            at += 1;
        }
        const cell = &r.row(row)[0];
        const text = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
        @memcpy(text_buffer[at..][0..text.len], text);
        at += text.len;
    }
    return text_buffer[0..at];
}

fn exec(source: []const u8) !void {
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        return err;
    };
}

/// EXPLAIN (COSTS OFF) `query` must print `wanted` (PostgreSQL's lines).
fn plan(query: []const u8, wanted: []const u8) !void {
    var statement: [2048]u8 = undefined;
    const source = try std.fmt.bufPrint(&statement, "EXPLAIN (COSTS OFF) {s}", .{query});
    db.execute(source, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ source, @errorName(err) });
        try check(false);
        return;
    };
    const got = try render(&result);
    const ok = std.mem.eql(u8, got, wanted);
    if (!ok) std.debug.print("--- {s}\n{s}\n+++ got\n{s}\n\n", .{ query, wanted, got });
    try check(ok);
}

fn setup() !void {
    try exec("CREATE TABLE int4_tbl (f1 int4)");
    try exec("INSERT INTO int4_tbl VALUES (0), (123456), (-123456), (2147483647), (-2147483647)");
    try exec("VACUUM int4_tbl");
    try exec("CREATE TABLE tenk1 (unique1 int4, unique2 int4, two int4, four int4, ten int4, twenty int4, hundred int4, thousand int4, twothousand int4, fivethous int4, tenthous int4, odd int4, even int4, stringu1 name, stringu2 name, string4 name)");
    try exec("INSERT INTO tenk1 SELECT u, i, u % 2, u % 4, u % 10, u % 20, u % 100, u % 1000, u % 2000, u % 5000, u, (u % 100) * 2, (u % 100) * 2 + 1, 'AAAA' || (u % 26)::text || 'xx', 'BBBB' || (i % 26)::text || 'xx', 'OOOOxx' FROM (SELECT (i * 7919) % 10000 AS u, i FROM generate_series(0, 9999) i) s");
    try exec("CREATE INDEX tenk1_unique1 ON tenk1 USING btree (unique1)");
    try exec("CREATE INDEX tenk1_unique2 ON tenk1 USING btree (unique2)");
    try exec("CREATE INDEX tenk1_hundred ON tenk1 USING btree (hundred)");
    try exec("CREATE INDEX tenk1_thous_tenthous ON tenk1 (thousand, tenthous)");
    try exec("VACUUM ANALYZE tenk1");
    try exec("CREATE TABLE onek (unique1 int4, unique2 int4, two int4, four int4, ten int4, twenty int4, hundred int4, thousand int4, twothousand int4, fivethous int4, tenthous int4, odd int4, even int4, stringu1 name, stringu2 name, string4 name)");
    try exec("INSERT INTO onek SELECT u, i, u % 2, u % 4, u % 10, u % 20, u % 100, u, u, u, u, (u % 100) * 2, (u % 100) * 2 + 1, 'AAAA' || (u % 26)::text || 'xx', 'BBBB' || (i % 26)::text || 'xx', 'OOOOxx' FROM (SELECT (i * 7) % 1000 AS u, i FROM generate_series(0, 999) i) s");
    try exec("CREATE INDEX onek_unique1 ON onek USING btree (unique1 int4_ops)");
    try exec("CREATE INDEX onek_unique2 ON onek USING btree (unique2 int4_ops)");
    try exec("CREATE INDEX onek_hundred ON onek USING btree (hundred int4_ops)");
    try exec("VACUUM ANALYZE onek");
    try exec("CREATE TABLE J1_TBL (i integer, j integer, t text)");
    try exec("CREATE TABLE J2_TBL (i integer, k integer)");
    try exec("INSERT INTO J1_TBL VALUES (1, 4, 'one'), (2, 3, 'two'), (3, 2, 'three'), (4, 1, 'four'), (5, 0, 'five'), (6, 6, 'six'), (7, 7, 'seven'), (8, 8, 'eight'), (0, NULL, 'zero'), (NULL, NULL, 'null'), (NULL, 0, 'zero')");
    try exec("INSERT INTO J2_TBL VALUES (1, -1), (2, 2), (3, -3), (2, 4), (5, -5), (5, -5), (0, NULL), (NULL, NULL), (NULL, 0)");
}

fn scans() !void {
    try plan("SELECT * FROM tenk1", "Seq Scan on tenk1");
    try plan("SELECT * FROM tenk1 WHERE unique1 = 42", "Bitmap Heap Scan on tenk1\n  Recheck Cond: (unique1 = 42)\n  ->  Bitmap Index Scan on tenk1_unique1\n        Index Cond: (unique1 = 42)");
    try plan("SELECT * FROM tenk1 WHERE unique1 < 10", "Bitmap Heap Scan on tenk1\n  Recheck Cond: (unique1 < 10)\n  ->  Bitmap Index Scan on tenk1_unique1\n        Index Cond: (unique1 < 10)");
    try plan("SELECT unique1 FROM tenk1 WHERE unique1 < 10", "Bitmap Heap Scan on tenk1\n  Recheck Cond: (unique1 < 10)\n  ->  Bitmap Index Scan on tenk1_unique1\n        Index Cond: (unique1 < 10)");
    try plan("SELECT * FROM tenk1 WHERE hundred = 1", "Bitmap Heap Scan on tenk1\n  Recheck Cond: (hundred = 1)\n  ->  Bitmap Index Scan on tenk1_hundred\n        Index Cond: (hundred = 1)");
    try plan("SELECT * FROM tenk1 WHERE ten = 1", "Seq Scan on tenk1\n  Filter: (ten = 1)");
    try plan("SELECT * FROM int4_tbl WHERE f1 > 0", "Seq Scan on int4_tbl\n  Filter: (f1 > 0)");
    try plan("SELECT count(*) FROM tenk1 WHERE ten = 1", "Aggregate\n  ->  Seq Scan on tenk1\n        Filter: (ten = 1)");
    // IN (subquery): a hashed SubPlan, not a semi join.
    try plan("SELECT a.* FROM tenk1 a WHERE unique1 IN (SELECT unique2 FROM tenk1 b)", "Seq Scan on tenk1 a\n  Filter: (ANY (unique1 = (hashed SubPlan 1).col1))\n  SubPlan 1\n    ->  Seq Scan on tenk1 b");
    try plan("SELECT ten, count(*) FROM tenk1 GROUP BY ten", "HashAggregate\n  Group Key: ten\n  ->  Seq Scan on tenk1");
}

fn joins() !void {
    try plan("SELECT * FROM J1_TBL CROSS JOIN J2_TBL", "Nested Loop\n  ->  Seq Scan on j2_tbl\n  ->  Materialize\n        ->  Seq Scan on j1_tbl");
    try plan("SELECT t1.ten, t2.two FROM onek t1 LEFT JOIN onek t2 ON t1.unique1 = t2.unique1", "Nested Loop Left Join\n  ->  Seq Scan on onek t1\n  ->  Index Scan using onek_unique1 on onek t2\n        Index Cond: (unique1 = t1.unique1)");
    try plan("SELECT a.ten, b.ten FROM tenk1 a, tenk1 b WHERE a.unique1 = b.unique2", "Hash Join\n  Hash Cond: (a.unique1 = b.unique2)\n  ->  Seq Scan on tenk1 a\n  ->  Hash\n        ->  Seq Scan on tenk1 b");
    try plan("SELECT a.ten, i.f1 FROM tenk1 a JOIN int4_tbl i ON a.unique1 = i.f1", "Hash Join\n  Hash Cond: (a.unique1 = i.f1)\n  ->  Seq Scan on tenk1 a\n  ->  Hash\n        ->  Seq Scan on int4_tbl i");
    try plan("SELECT * FROM int4_tbl a WHERE EXISTS (SELECT 1 FROM tenk1 b WHERE b.unique2 = a.f1)", "Seq Scan on int4_tbl a\n  Filter: EXISTS(SubPlan 1)\n  SubPlan 1\n    ->  Bitmap Heap Scan on tenk1 b\n          Recheck Cond: (unique2 = a.f1)\n          ->  Bitmap Index Scan on tenk1_unique2\n                Index Cond: (unique2 = a.f1)");
    // FULL JOIN ON true: a nested loop over the materialized inner rows
    // (the planner once found no path and EXPLAIN read path 0xffff).
    // LEFT JOINs under a WHERE `t3.a IS NULL` (outer join reduction once
    // read relation 0xff's bit; the executor runs the written joins).
    try exec("CREATE TABLE tbl_anti_pk (a int PRIMARY KEY)");
    if (db.execute("EXPLAIN (COSTS OFF) SELECT 1 FROM tbl_anti_pk t1 LEFT JOIN (tbl_anti_pk t2 LEFT JOIN tbl_anti_pk t3 ON t3.a = t2.a) ON t2.a = t1.a WHERE t3.a IS NULL", &result)) |_| {} else |_| {}
    try check(true);
    try plan("SELECT * FROM J1_TBL FULL JOIN J2_TBL ON true", "Nested Loop Full Join\n  Join Filter: true\n  ->  Seq Scan on j1_tbl\n  ->  Materialize\n        ->  Seq Scan on j2_tbl");
}

fn subplans() !void {
    // A recursive CTE whose recursive term reads itself through an inlined
    // CTE: planning the union must not plan the union again inside itself
    // (it recursed until the stack overflowed). A plan or an error is fine.
    if (db.execute("EXPLAIN (COSTS OFF) WITH RECURSIVE x(a) AS ((VALUES ('a'), ('b')) UNION ALL (WITH z AS NOT MATERIALIZED (SELECT * FROM x) SELECT z.a || z.a AS a FROM z WHERE length(z.a || z.a) < 5)) SELECT * FROM x", &result)) |_| {} else |_| {}
    try check(true);
    try plan("SELECT * FROM int4_tbl WHERE f1 = (SELECT max(f1) FROM int4_tbl)", "Seq Scan on int4_tbl\n  Filter: (f1 = (InitPlan 1).col1)\n  InitPlan 1\n    ->  Aggregate\n          ->  Seq Scan on int4_tbl int4_tbl_1");
    try plan("SELECT f1, (SELECT count(*) FROM tenk1 t WHERE t.ten = i.f1) FROM int4_tbl i", "Seq Scan on int4_tbl i\n  SubPlan 1\n    ->  Aggregate\n          ->  Seq Scan on tenk1 t\n                Filter: (ten = i.f1)");
    try plan("SELECT * FROM int4_tbl WHERE f1 NOT IN (SELECT ten FROM tenk1)", "Seq Scan on int4_tbl\n  Filter: (NOT (ANY (f1 = (hashed SubPlan 1).col1)))\n  SubPlan 1\n    ->  Seq Scan on tenk1");
}

fn partitions() !void {
    try exec("SET enable_partitionwise_join to true");
    try exec("CREATE TABLE prt1 (a int, b int, c varchar) PARTITION BY RANGE(a)");
    try exec("CREATE TABLE prt1_p1 PARTITION OF prt1 FOR VALUES FROM (0) TO (250)");
    try exec("CREATE TABLE prt1_p3 PARTITION OF prt1 FOR VALUES FROM (500) TO (600)");
    try exec("CREATE TABLE prt1_p2 PARTITION OF prt1 FOR VALUES FROM (250) TO (500)");
    try exec("INSERT INTO prt1 SELECT i, i % 25, to_char(i, 'FM0000') FROM generate_series(0, 599) i WHERE i % 2 = 0");
    try exec("CREATE INDEX iprt1_p1_a on prt1_p1(a)");
    try exec("CREATE INDEX iprt1_p2_a on prt1_p2(a)");
    try exec("CREATE INDEX iprt1_p3_a on prt1_p3(a)");
    try exec("ANALYZE prt1");
    try exec("CREATE TABLE prt2 (a int, b int, c varchar) PARTITION BY RANGE(b)");
    try exec("CREATE TABLE prt2_p1 PARTITION OF prt2 FOR VALUES FROM (0) TO (250)");
    try exec("CREATE TABLE prt2_p2 PARTITION OF prt2 FOR VALUES FROM (250) TO (500)");
    try exec("CREATE TABLE prt2_p3 PARTITION OF prt2 FOR VALUES FROM (500) TO (600)");
    try exec("INSERT INTO prt2 SELECT i % 25, i, to_char(i, 'FM0000') FROM generate_series(0, 599) i WHERE i % 3 = 0");
    try exec("CREATE INDEX iprt2_p1_b on prt2_p1(b)");
    try exec("CREATE INDEX iprt2_p2_b on prt2_p2(b)");
    try exec("CREATE INDEX iprt2_p3_b on prt2_p3(b)");
    try exec("ANALYZE prt2");
    try plan("SELECT t1.a, t1.c, t2.b, t2.c FROM prt1 t1, prt2 t2 WHERE t1.a = t2.b AND t1.b = 0 ORDER BY t1.a, t2.b", "Sort\n  Sort Key: t1.a, t2.b\n  ->  Hash Join\n        Hash Cond: (t1.a = t2.b)\n        ->  Subquery Scan on t1\n              Filter: (t1.b = 0)\n              ->  Append\n                    ->  Seq Scan on prt1_p1\n                    ->  Seq Scan on prt1_p3\n                    ->  Seq Scan on prt1_p2\n        ->  Hash\n              ->  Subquery Scan on t2\n                    ->  Append\n                          ->  Seq Scan on prt2_p1\n                          ->  Seq Scan on prt2_p2\n                          ->  Seq Scan on prt2_p3");
    try plan("SELECT * FROM prt1 WHERE b = 0", "Subquery Scan on prt1\n  Filter: (prt1.b = 0)\n  ->  Append\n        ->  Seq Scan on prt1_p1\n        ->  Seq Scan on prt1_p3\n        ->  Seq Scan on prt1_p2");
    // Partitions the WHERE's key terms rule out are not scanned
    // (Database.pruneFamily); WHERE still filters the rows read.
    try plan("SELECT * FROM prt1 WHERE a = 300 AND b = 0", "Subquery Scan on prt1\n  Filter: ((prt1.a = 300) AND (prt1.b = 0))\n  ->  Seq Scan on prt1_p2");
    try plan("SELECT * FROM prt1 WHERE a > 600", "Subquery Scan on prt1\n  Filter: (prt1.a > 600)\n  ->  Seq Scan on prt1 prt1_1");
    try plan("SELECT * FROM prt1 WHERE a >= 240 AND a < 260", "Subquery Scan on prt1\n  Filter: ((prt1.a >= 240) AND (prt1.a < 260))\n  ->  Append\n        ->  Seq Scan on prt1_p1\n        ->  Seq Scan on prt1_p2");
    try pruning();
}

/// `query`'s count(*) must be `wanted`.
fn count(query: []const u8, wanted: i64) !void {
    var buffer: [32]u8 = undefined;
    try rows(query, try std.fmt.bufPrint(&buffer, "{d}", .{wanted}));
}

/// Partition pruning returns exactly the rows a full scan does: every
/// count is checked against the same table read through a key
/// expression no pruning looks at (`a + 0`).
fn pruning() !void {
    const ranges = [_][]const u8{ "a = 300", "a > 600", "a >= 248 AND a < 252", "a BETWEEN 490 AND 510", "250 <= a AND a <= 250", "a = -1", "a < 0", "a <= 0", "a > 598", "a >= 598", "a = 250 AND a = 252", "a > 100 AND a < 120 AND b = 4", "600 > a AND a > 499" };
    for (ranges) |where| {
        var pruned: [256]u8 = undefined;
        var full: [256]u8 = undefined;
        const fast = try std.fmt.bufPrint(&pruned, "SELECT count(*) FROM prt1 WHERE {s}", .{where});
        var replaced: [256]u8 = undefined;
        const n = std.mem.replace(u8, where, "a ", "a + 0 ", &replaced);
        _ = n;
        const slow_where = replaced[0 .. where.len + 4 * std.mem.count(u8, where, "a ")];
        const slow = try std.fmt.bufPrint(&full, "SELECT count(*)::text FROM (SELECT * FROM prt1 WHERE {s}) s", .{slow_where});
        try exec(slow);
        const want = try render(&result);
        var copy: [64]u8 = undefined;
        @memcpy(copy[0..want.len], want);
        try rows(fast, copy[0..want.len]);
    }
    try count("SELECT count(*) FROM prt1 WHERE a = 300", 1);
    try count("SELECT count(*) FROM prt1 x WHERE x.a = 300", 1);
    try count("SELECT count(*) FROM prt1 WHERE a > 600", 0);
    try count("SELECT count(*) FROM prt1 WHERE a BETWEEN 490 AND 510", 11);
    try count("SELECT count(*) FROM prt1 t1 JOIN prt2 t2 ON t1.a = t2.b WHERE t1.a = 300", 1);
    try count("SELECT count(*) FROM prt2 t2 LEFT JOIN prt1 t1 ON t1.a = t2.b WHERE t1.a = 300", 1);
    try count("SELECT count(*) FROM prt2 WHERE b IN (SELECT a FROM prt1 WHERE a = 300)", 1);
    // A text LIST family with a DEFAULT partition.
    try exec("CREATE TABLE lp (k text, v int) PARTITION BY LIST (k)");
    try exec("CREATE TABLE lp_ab PARTITION OF lp FOR VALUES IN ('a', 'b')");
    try exec("CREATE TABLE lp_c PARTITION OF lp FOR VALUES IN ('c', NULL)");
    try exec("CREATE TABLE lp_d PARTITION OF lp DEFAULT");
    try exec("INSERT INTO lp VALUES ('a', 1), ('b', 2), ('c', 3), ('d', 4), ('e', 5), (NULL, 6)");
    try count("SELECT count(*) FROM lp WHERE k = 'a'", 1);
    try count("SELECT count(*) FROM lp WHERE k = 'c'", 1);
    try count("SELECT count(*) FROM lp WHERE k = 'd'", 1);
    try count("SELECT count(*) FROM lp WHERE k = 'z'", 0);
    try count("SELECT count(*) FROM lp WHERE k > 'a'", 4);
    try count("SELECT count(*) FROM lp WHERE k IS NULL", 1);
    try plan("SELECT * FROM lp WHERE k = 'd'", "Subquery Scan on lp\n  Filter: (lp.k = 'd'::text)\n  ->  Seq Scan on lp_d");
    try exec("DROP TABLE lp");
    // An integer LIST family read by a range.
    try exec("CREATE TABLE li (k int) PARTITION BY LIST (k)");
    try exec("CREATE TABLE li_1 PARTITION OF li FOR VALUES IN (1, 2, 3)");
    try exec("CREATE TABLE li_2 PARTITION OF li FOR VALUES IN (10, 20)");
    try exec("INSERT INTO li VALUES (1), (2), (3), (10), (20)");
    try count("SELECT count(*) FROM li WHERE k > 3", 2);
    try count("SELECT count(*) FROM li WHERE k >= 3 AND k <= 10", 2);
    try count("SELECT count(*) FROM li WHERE k BETWEEN 4 AND 9", 0);
    try exec("DROP TABLE li");
    // HASH: every key value finds its one row.
    try exec("CREATE TABLE hp (id int, v int) PARTITION BY HASH (id)");
    try exec("CREATE TABLE hp_0 PARTITION OF hp FOR VALUES WITH (MODULUS 4, REMAINDER 0)");
    try exec("CREATE TABLE hp_1 PARTITION OF hp FOR VALUES WITH (MODULUS 4, REMAINDER 1)");
    try exec("CREATE TABLE hp_2 PARTITION OF hp FOR VALUES WITH (MODULUS 4, REMAINDER 2)");
    try exec("CREATE TABLE hp_3 PARTITION OF hp FOR VALUES WITH (MODULUS 4, REMAINDER 3)");
    try exec("INSERT INTO hp SELECT i, i FROM generate_series(-20, 80) i");
    var id: i64 = -20;
    while (id <= 80) : (id += 1) {
        var statement: [96]u8 = undefined;
        try count(try std.fmt.bufPrint(&statement, "SELECT count(*) FROM hp WHERE id = {d}", .{id}), 1);
    }
    try count("SELECT count(*) FROM hp WHERE id > 70", 10);
    try exec("DROP TABLE hp");
    // DATE and TIMESTAMP ranges by ISO literals.
    try exec("CREATE TABLE dp (d date, t timestamp) PARTITION BY RANGE (d)");
    try exec("CREATE TABLE dp_jan PARTITION OF dp FOR VALUES FROM ('2024-01-01') TO ('2024-02-01')");
    try exec("CREATE TABLE dp_feb PARTITION OF dp FOR VALUES FROM ('2024-02-01') TO ('2024-03-01')");
    try exec("CREATE TABLE dp_rest PARTITION OF dp DEFAULT");
    try exec("INSERT INTO dp SELECT d, d FROM generate_series('2023-12-25'::date, '2024-03-05'::date, '1 day') d");
    try count("SELECT count(*) FROM dp WHERE d = '2024-02-15'", 1);
    try count("SELECT count(*) FROM dp WHERE d >= '2024-02-01' AND d < '2024-03-01'", 29);
    try count("SELECT count(*) FROM dp WHERE d = '2023-12-31'", 1);
    try count("SELECT count(*) FROM dp WHERE d > '2024-02-28'", 6);
    try count("SELECT count(*) FROM dp WHERE d = '01/15/2024'", 1);
    try plan("SELECT * FROM dp WHERE d = '2024-02-15'", "Subquery Scan on dp\n  Filter: (dp.d = '2024-02-15'::date)\n  ->  Seq Scan on dp_feb");
    try exec("DROP TABLE dp");
    try exec("CREATE TABLE tp (t timestamp) PARTITION BY RANGE (t)");
    try exec("CREATE TABLE tp_1 PARTITION OF tp FOR VALUES FROM ('2024-01-01 00:00') TO ('2024-01-01 12:00')");
    try exec("CREATE TABLE tp_2 PARTITION OF tp FOR VALUES FROM ('2024-01-01 12:00') TO ('2024-01-02')");
    try exec("INSERT INTO tp SELECT t FROM generate_series('2024-01-01'::timestamp, '2024-01-01 23:00'::timestamp, '1 hour') t");
    try count("SELECT count(*) FROM tp WHERE t = '2024-01-01 12:00:00'", 1);
    try count("SELECT count(*) FROM tp WHERE t < '2024-01-01 12:00'", 12);
    try count("SELECT count(*) FROM tp WHERE t >= '2024-01-01T11:00:00' AND t <= '2024-01-01 13:00'", 3);
    try exec("DROP TABLE tp");
    // Two key columns, and a second partitioning level.
    try exec("CREATE TABLE mk (a int, b int) PARTITION BY RANGE (a, b)");
    try exec("CREATE TABLE mk_1 PARTITION OF mk FOR VALUES FROM (0, 0) TO (10, 0)");
    try exec("CREATE TABLE mk_2 PARTITION OF mk FOR VALUES FROM (10, 0) TO (20, 0)");
    try exec("INSERT INTO mk SELECT 10, i FROM generate_series(-5, 5) i");
    try count("SELECT count(*) FROM mk WHERE a = 10", 11);
    try count("SELECT count(*) FROM mk WHERE a = 10 AND b = -3", 1);
    try count("SELECT count(*) FROM mk WHERE a >= 10", 11);
    try count("SELECT count(*) FROM mk WHERE a > 9 AND a < 11", 11);
    try exec("DROP TABLE mk");
    try exec("CREATE TABLE ml (a int, b text) PARTITION BY RANGE (a)");
    try exec("CREATE TABLE ml_1 PARTITION OF ml FOR VALUES FROM (0) TO (100) PARTITION BY LIST (b)");
    try exec("CREATE TABLE ml_1x PARTITION OF ml_1 FOR VALUES IN ('x')");
    try exec("CREATE TABLE ml_1y PARTITION OF ml_1 FOR VALUES IN ('y')");
    try exec("CREATE TABLE ml_2 PARTITION OF ml FOR VALUES FROM (100) TO (200)");
    try exec("INSERT INTO ml VALUES (1, 'x'), (2, 'y'), (150, 'x')");
    try count("SELECT count(*) FROM ml WHERE a < 100 AND b = 'y'", 1);
    try count("SELECT count(*) FROM ml WHERE b = 'x'", 2);
    try count("SELECT count(*) FROM ml WHERE a = 150", 1);
    try plan("SELECT * FROM ml WHERE a < 100 AND b = 'y'", "Subquery Scan on ml\n  Filter: ((ml.a < 100) AND (ml.b = 'y'::text))\n  ->  Seq Scan on ml_1y");
    // Values whose type a literal does not fix are not pruned by: a
    // parameter, an OR, a cast.
    try count("SELECT count(*) FROM prt1 WHERE a = 300 OR a = 2", 2);
    try count("SELECT count(*) FROM prt1 WHERE a = 300::bigint", 1);
    try exec("DROP TABLE ml");
}

/// `query`'s first column, one row per line, must be `wanted`.
fn rows(query: []const u8, wanted: []const u8) !void {
    db.execute(query, &result) catch |err| {
        std.debug.print("{s}: {s}\n", .{ query, @errorName(err) });
        try check(false);
        return;
    };
    const got = try render(&result);
    const ok = std.mem.eql(u8, got, wanted);
    if (!ok) std.debug.print("--- {s}\n{s}\n+++ got\n{s}\n\n", .{ query, wanted, got });
    try check(ok);
}

fn distinctOn() !void {
    // ORDER BY ... USING < / > (sortby's USING operator).
    try rows("SELECT unique1 FROM onek WHERE unique1 < 4 ORDER BY unique1 USING >", "3\n2\n1\n0");
    try rows("SELECT unique1 FROM onek WHERE unique1 < 4 ORDER BY two USING <, unique1 USING >", "2\n0\n3\n1");
    try plan("SELECT DISTINCT ON (four) four,two FROM tenk1 WHERE four = 0 ORDER BY 1", "Unique\n  ->  Sort\n        Sort Key: four\n        ->  Seq Scan on tenk1\n              Filter: (four = 0)");
    try plan("SELECT DISTINCT ON (four) four,two FROM tenk1 WHERE four = 0 ORDER BY 1,2", "Unique\n  ->  Sort\n        Sort Key: four, two\n        ->  Seq Scan on tenk1\n              Filter: (four = 0)");
    try plan("SELECT DISTINCT ON (four) four,hundred FROM tenk1 WHERE four = 0 ORDER BY 1,2", "Unique\n  ->  Sort\n        Sort Key: four, hundred\n        ->  Seq Scan on tenk1\n              Filter: (four = 0)");
}

/// PostgreSQL 18.7's plans for statements of the regression files (their
/// expected output), with the planner settings in force there; where the
/// executor runs another plan, that plan.
const pg_cases = [_][4][]const u8{
    .{ "select_distinct", "SELECT DISTINCT four,1,2,3 FROM tenk1 WHERE four = 0", "Sort\n  Sort Key: four, (1), (2), (3)\n  ->  HashAggregate\n        Group Key: four, 1, 2, 3\n        ->  Seq Scan on tenk1\n              Filter: (four = 0)", "set work_mem = default;set enable_hashagg = true;set jit_above_cost = default;set enable_sort = true" },
    .{ "select_distinct_on", "SELECT DISTINCT ON (four) four,two FROM tenk1 WHERE four = 0 ORDER BY 1", "Unique\n  ->  Sort\n        Sort Key: four\n        ->  Seq Scan on tenk1\n              Filter: (four = 0)", "" },
    .{ "select_distinct_on", "SELECT DISTINCT ON (four) four,two FROM tenk1 WHERE four = 0 ORDER BY 1,2", "Unique\n  ->  Sort\n        Sort Key: four, two\n        ->  Seq Scan on tenk1\n              Filter: (four = 0)", "" },
    .{ "select_distinct_on", "SELECT DISTINCT ON (four) four,hundred FROM tenk1 WHERE four = 0 ORDER BY 1,2", "Unique\n  ->  Sort\n        Sort Key: four, hundred\n        ->  Seq Scan on tenk1\n              Filter: (four = 0)", "" },
    .{ "union", "select * from int8_tbl intersect select q2, q1 from int8_tbl order by 1, 2", "Sort\n  Sort Key: int8_tbl.q1, int8_tbl.q2\n  ->  SetOp Intersect\n        ->  Sort\n              Sort Key: int8_tbl.q1, int8_tbl.q2\n              ->  Append\n                    ->  Seq Scan on int8_tbl\n                    ->  Seq Scan on int8_tbl int8_tbl_1", "set enable_hashagg = on" },
    .{ "subselect", "select * from int4_tbl o where exists (select 1 from int4_tbl i where i.f1=o.f1 limit null)", "Seq Scan on int4_tbl o\n  Filter: EXISTS(SubPlan 1)\n  SubPlan 1\n    ->  Seq Scan on int4_tbl i\n          Filter: (f1 = o.f1)", "" },
    .{ "subselect", "select * from int4_tbl o where not exists (select 1 from int4_tbl i where i.f1=o.f1 limit 1)", "Seq Scan on int4_tbl o\n  Filter: (NOT EXISTS(SubPlan 1))\n  SubPlan 1\n    ->  Limit\n          ->  Seq Scan on int4_tbl i\n                Filter: (f1 = o.f1)", "" },
    .{ "subselect", "select * from int4_tbl o where exists (select 1 from int4_tbl i where i.f1=o.f1 limit 0)", "Seq Scan on int4_tbl o\n  Filter: EXISTS(SubPlan 1)\n  SubPlan 1\n    ->  Limit\n          ->  Seq Scan on int4_tbl i\n                Filter: (f1 = o.f1)", "" },
    .{ "subselect", "select (1 = any(array_agg(f1))) = any (select false) from int4_tbl", "Aggregate\n  ->  Seq Scan on int4_tbl\n  SubPlan 1\n    ->  Result", "" },
    .{ "join", "select * from tenk1 a, tenk1 b where exists(select * from tenk1 c where b.twothousand = c.twothousand and b.fivethous <> c.fivethous) and a.tenthous = b.tenthous and a.tenthous < 5000", "Nested Loop\n  Join Filter: (EXISTS(SubPlan 1) AND (a.tenthous = b.tenthous) AND (a.tenthous < 5000))\n  ->  Seq Scan on tenk1 a\n  ->  Materialize\n        ->  Seq Scan on tenk1 b\n  SubPlan 1\n    ->  Seq Scan on tenk1 c\n          Filter: ((b.twothousand = twothousand) AND (b.fivethous <> fivethous))", "" },
    .{ "join", "select * from int4_tbl t1 left join (select now() from int4_tbl t2 left join int4_tbl t3 on t2.f1 = t3.f1 left join int4_tbl t4 on t3.f1 = t4.f1) s on true inner join int4_tbl t5 on true", "Nested Loop\n  Join Filter: true\n  ->  Nested Loop Left Join\n        Join Filter: true\n        ->  Seq Scan on int4_tbl t1\n        ->  Materialize\n              ->  Nested Loop Left Join\n                    Join Filter: (t3.f1 = t4.f1)\n                    ->  Nested Loop Left Join\n                          Join Filter: (t2.f1 = t3.f1)\n                          ->  Seq Scan on int4_tbl t2\n                          ->  Materialize\n                                ->  Seq Scan on int4_tbl t3\n                    ->  Materialize\n                          ->  Seq Scan on int4_tbl t4\n  ->  Materialize\n        ->  Seq Scan on int4_tbl t5", "set geqo = on;set geqo_threshold = 2" },
    .{ "join", "select * from int4_tbl t1 left join int4_tbl t2 on true left join int4_tbl t3 on true left join int4_tbl t4 on t2.f1 = t3.f1", "Nested Loop Left Join\n  Join Filter: (t2.f1 = t3.f1)\n  ->  Nested Loop Left Join\n        Join Filter: true\n        ->  Nested Loop Left Join\n              Join Filter: true\n              ->  Seq Scan on int4_tbl t1\n              ->  Materialize\n                    ->  Seq Scan on int4_tbl t2\n        ->  Materialize\n              ->  Seq Scan on int4_tbl t3\n  ->  Materialize\n        ->  Seq Scan on int4_tbl t4", "set geqo = on;set geqo_threshold = 2" },
    .{ "join", "select count(*) from tenk1 a, tenk1 b where a.hundred = b.thousand and (b.fivethous % 10) < 10", "Aggregate\n  ->  Nested Loop\n        Join Filter: ((a.hundred = b.thousand) AND ((b.fivethous % 10) < 10))\n        ->  Seq Scan on tenk1 a\n        ->  Materialize\n              ->  Seq Scan on tenk1 b", "set geqo = on;set geqo_threshold = 2;set parallel_setup_cost = 0;set parallel_tuple_cost = 0;set min_parallel_table_scan_size = 0;set max_parallel_workers_per_gather = 4;set work_mem = '64kb';set enable_mergejoin = off;set enable_memoize = off" },
    .{ "join", "select a.* from tenk1 a where unique1 in (select unique2 from tenk1 b)", "Seq Scan on tenk1 a\n  Filter: (ANY (unique1 = (hashed SubPlan 1).col1))\n  SubPlan 1\n    ->  Seq Scan on tenk1 b", "set geqo = on;set geqo_threshold = 2;set parallel_setup_cost = 0;set parallel_tuple_cost = 0;set min_parallel_table_scan_size = 0;set max_parallel_workers_per_gather = 4" },
    .{ "join", "select a.* from tenk1 a where unique1 not in (select unique2 from tenk1 b)", "Seq Scan on tenk1 a\n  Filter: (NOT (ANY (unique1 = (hashed SubPlan 1).col1)))\n  SubPlan 1\n    ->  Seq Scan on tenk1 b", "set geqo = on;set geqo_threshold = 2;set parallel_setup_cost = 0;set parallel_tuple_cost = 0;set min_parallel_table_scan_size = 0;set max_parallel_workers_per_gather = 4" },
    .{ "join", "select a.* from tenk1 a where exists (select 1 from tenk1 b where a.unique1 = b.unique2)", "Seq Scan on tenk1 a\n  Filter: EXISTS(SubPlan 1)\n  SubPlan 1\n    ->  Bitmap Heap Scan on tenk1 b\n          Recheck Cond: (unique2 = a.unique1)\n          ->  Bitmap Index Scan on tenk1_unique2\n                Index Cond: (unique2 = a.unique1)", "set geqo = on;set geqo_threshold = 2;set parallel_setup_cost = 0;set parallel_tuple_cost = 0;set min_parallel_table_scan_size = 0;set max_parallel_workers_per_gather = 4" },
    .{ "join", "select a.* from tenk1 a where not exists (select 1 from tenk1 b where a.unique1 = b.unique2)", "Seq Scan on tenk1 a\n  Filter: (NOT EXISTS(SubPlan 1))\n  SubPlan 1\n    ->  Bitmap Heap Scan on tenk1 b\n          Recheck Cond: (unique2 = a.unique1)\n          ->  Bitmap Index Scan on tenk1_unique2\n                Index Cond: (unique2 = a.unique1)", "set geqo = on;set geqo_threshold = 2;set parallel_setup_cost = 0;set parallel_tuple_cost = 0;set min_parallel_table_scan_size = 0;set max_parallel_workers_per_gather = 4" },
    .{ "join", "select a.* from tenk1 a left join tenk1 b on a.unique1 = b.unique2 where b.unique2 is null", "Nested Loop Left Join\n  Filter: (b.unique2 IS NULL)\n  ->  Seq Scan on tenk1 a\n  ->  Index Scan using tenk1_unique2 on tenk1 b\n        Index Cond: (unique2 = a.unique1)", "set geqo = on;set geqo_threshold = 2;set parallel_setup_cost = 0;set parallel_tuple_cost = 0;set min_parallel_table_scan_size = 0;set max_parallel_workers_per_gather = 4" },
    .{ "join", "select a.* from tenk1 a where exists (select 1 from tenk1 b where a.unique1 = b.unique2 group by b.unique1)", "Seq Scan on tenk1 a\n  Filter: EXISTS(SubPlan 1)\n  SubPlan 1\n    ->  HashAggregate\n          Group Key: b.unique1\n          ->  Bitmap Heap Scan on tenk1 b\n                Recheck Cond: (unique2 = a.unique1)\n                ->  Bitmap Index Scan on tenk1_unique2\n                      Index Cond: (unique2 = a.unique1)", "set geqo = on;set geqo_threshold = 2;set parallel_setup_cost = 0;set parallel_tuple_cost = 0;set min_parallel_table_scan_size = 0;set max_parallel_workers_per_gather = 4" },
    .{ "join", "select count(*) from tenk1 a join tenk1 b on a.unique1 = b.unique2 left join tenk1 c on a.unique2 = b.unique1 and c.thousand = a.thousand join int4_tbl on b.thousand = f1", "Aggregate\n  ->  Hash Join\n        Hash Cond: (b.thousand = int4_tbl.f1)\n        ->  Nested Loop Left Join\n              Join Filter: (a.unique2 = b.unique1)\n              ->  Nested Loop\n                    ->  Seq Scan on tenk1 a\n                    ->  Index Scan using tenk1_unique2 on tenk1 b\n                          Index Cond: (unique2 = a.unique1)\n              ->  Index Scan using tenk1_thous_tenthous on tenk1 c\n                    Index Cond: (thousand = a.thousand)\n        ->  Hash\n              ->  Seq Scan on int4_tbl", "set geqo = on;set geqo_threshold = 2;set parallel_setup_cost = 0;set parallel_tuple_cost = 0;set min_parallel_table_scan_size = 0;set max_parallel_workers_per_gather = 4;set enable_mergejoin = 0;set enable_hashjoin = 0;set enable_nestloop = 0;set from_collapse_limit = 2" },
    .{ "join", "select * from int4_tbl a left join tenk1 b on f1 = unique2 where f1 = 0", "Nested Loop Left Join\n  ->  Seq Scan on int4_tbl a\n        Filter: (f1 = 0)\n  ->  Index Scan using tenk1_unique2 on tenk1 b\n        Index Cond: (unique2 = a.f1)", "set geqo = on;set geqo_threshold = 2;set parallel_setup_cost = 0;set parallel_tuple_cost = 0;set min_parallel_table_scan_size = 0;set max_parallel_workers_per_gather = 4;set enable_mergejoin = 0;set enable_hashjoin = 0;set enable_nestloop = 0" },
    .{ "aggregates", "select sum(two order by two),max(four order by four), min(four order by four) from tenk1", "Aggregate\n  ->  Seq Scan on tenk1", "set max_parallel_workers_per_gather = 0;set enable_sort = off" },
    .{ "aggregates", "select sum(two order by two), max(four order by four), min(four order by four), max(two order by two) from tenk1", "Aggregate\n  ->  Seq Scan on tenk1", "set max_parallel_workers_per_gather = 0;set enable_sort = off" },
    .{ "aggregates", "select max(four order by four), sum(two order by two), min(four order by four), max(two order by two) from tenk1", "Aggregate\n  ->  Seq Scan on tenk1", "set max_parallel_workers_per_gather = 0;set enable_sort = off" },
    .{ "aggregates", "select max(four order by four), sum(two order by two), min(four order by four), max(two order by two), sum(ten order by ten), min(ten order by ten), max(ten order by ten) from tenk1", "Aggregate\n  ->  Seq Scan on tenk1", "set max_parallel_workers_per_gather = 0;set enable_sort = off" },
    .{ "aggregates", "select sum(unique1 order by ten, two), sum(unique1 order by four), sum(unique1 order by two, four) from tenk1 group by ten", "GroupAggregate\n  Group Key: ten\n  ->  Sort\n        Sort Key: ten\n        ->  Seq Scan on tenk1", "set max_parallel_workers_per_gather = 0;set enable_sort = off" },
    .{ "aggregates", "select sum(two order by two) from tenk1", "Aggregate\n  ->  Seq Scan on tenk1", "set max_parallel_workers_per_gather = 0;set enable_sort = off;set enable_presorted_aggregate = off" },
    .{ "aggregates", "select sum(two order by two) filter (where two > 1) from tenk1", "Aggregate\n  ->  Seq Scan on tenk1", "set max_parallel_workers_per_gather = 0;set enable_sort = off" },
    .{ "select", "select unique2 from onek2 where unique2 = 11 and stringu1 < 'C'", "Seq Scan on onek2\n  Filter: ((unique2 = 11) AND (stringu1 < 'C'::name))", "set enable_sort = false" },
    .{ "create_index", "SELECT * FROM tenk1 WHERE thousand = 42 AND (tenthous = 1 OR tenthous = 3 OR tenthous = 42 OR tenthous = 0)", "Bitmap Heap Scan on tenk1\n  Recheck Cond: ((thousand = 42) AND (tenthous = ANY ('{1,3,42,0}'::integer[])))\n  ->  Bitmap Index Scan on tenk1_thous_tenthous\n        Index Cond: ((thousand = 42) AND (tenthous = ANY ('{1,3,42,0}'::integer[])))", "" },
    .{ "create_index", "SELECT * FROM tenk1 WHERE thousand = 42 AND (tenthous = 1 OR tenthous = 3 OR tenthous = 42)", "Bitmap Heap Scan on tenk1\n  Recheck Cond: ((thousand = 42) AND (tenthous = ANY ('{1,3,42}'::integer[])))\n  ->  Bitmap Index Scan on tenk1_thous_tenthous\n        Index Cond: ((thousand = 42) AND (tenthous = ANY ('{1,3,42}'::integer[])))", "" },
    .{ "create_index", "SELECT count(*) FROM tenk1, tenk2 WHERE tenk1.hundred = 42 AND (tenk2.thousand = 42 OR tenk1.thousand = 41 OR tenk2.tenthous = 2) AND tenk2.hundred = tenk1.hundred", "Aggregate\n  ->  Hash Join\n        Hash Cond: (tenk2.hundred = tenk1.hundred)\n        Join Filter: ((tenk2.thousand = 42) OR (tenk1.thousand = 41) OR (tenk2.tenthous = 2))\n        ->  Seq Scan on tenk1\n              Filter: (hundred = 42)\n        ->  Hash\n              ->  Seq Scan on tenk2", "" },
    .{ "create_index", "SELECT unique1 FROM tenk1 WHERE unique1 IN (1,42,7) ORDER BY unique1", "Sort\n  Sort Key: unique1\n  ->  Bitmap Heap Scan on tenk1\n        Recheck Cond: (unique1 = ANY ('{1,42,7}'::integer[]))\n        ->  Bitmap Index Scan on tenk1_unique1\n              Index Cond: (unique1 = ANY ('{1,42,7}'::integer[]))", "" },
    .{ "create_index", "SELECT thousand, tenthous FROM tenk1 WHERE thousand < 2 AND tenthous IN (1001,3000) ORDER BY thousand", "Sort\n  Sort Key: thousand\n  ->  Bitmap Heap Scan on tenk1\n        Recheck Cond: (thousand < 2)\n        Filter: (tenthous = ANY ('{1001,3000}'::integer[]))\n        ->  Bitmap Index Scan on tenk1_thous_tenthous\n              Index Cond: (thousand < 2)", "" },
    .{ "create_index", "SELECT thousand, tenthous FROM tenk1 WHERE thousand > 995 and tenthous in (998, 999) ORDER BY thousand desc", "Sort\n  Sort Key: thousand DESC\n  ->  Bitmap Heap Scan on tenk1\n        Recheck Cond: (thousand > 995)\n        Filter: (tenthous = ANY ('{998,999}'::integer[]))\n        ->  Bitmap Index Scan on tenk1_thous_tenthous\n              Index Cond: (thousand > 995)", "" },
    .{ "create_index", "SELECT unique1 FROM tenk1 WHERE unique1 IS NULL AND unique1 IS NULL", "Bitmap Heap Scan on tenk1\n  Recheck Cond: ((unique1 IS NULL) AND (unique1 IS NULL))\n  ->  Bitmap Index Scan on tenk1_unique1\n        Index Cond: ((unique1 IS NULL) AND (unique1 IS NULL))", "" },
    .{ "create_index", "SELECT unique1 FROM tenk1 WHERE unique1 IN (1, 42, 7) and unique1 = 1", "Bitmap Heap Scan on tenk1\n  Recheck Cond: (unique1 = 1)\n  Filter: (unique1 = ANY ('{1,42,7}'::integer[]))\n  ->  Bitmap Index Scan on tenk1_unique1\n        Index Cond: (unique1 = 1)", "" },
    .{ "create_index", "SELECT unique1 FROM tenk1 WHERE unique1 IN (1, 42, 7) and unique1 = 12345", "Bitmap Heap Scan on tenk1\n  Recheck Cond: (unique1 = 12345)\n  Filter: (unique1 = ANY ('{1,42,7}'::integer[]))\n  ->  Bitmap Index Scan on tenk1_unique1\n        Index Cond: (unique1 = 12345)", "" },
    .{ "create_index", "SELECT unique1 FROM tenk1 WHERE unique1 IN (1, 42, 7) and unique1 >= 42", "Bitmap Heap Scan on tenk1\n  Recheck Cond: (unique1 = ANY ('{1,42,7}'::integer[]))\n  Filter: (unique1 >= 42)\n  ->  Bitmap Index Scan on tenk1_unique1\n        Index Cond: (unique1 = ANY ('{1,42,7}'::integer[]))", "" },
    .{ "create_index", "SELECT unique1 FROM tenk1 WHERE unique1 IN (1, 42, 7) and unique1 > 42", "Bitmap Heap Scan on tenk1\n  Recheck Cond: (unique1 = ANY ('{1,42,7}'::integer[]))\n  Filter: (unique1 > 42)\n  ->  Bitmap Index Scan on tenk1_unique1\n        Index Cond: (unique1 = ANY ('{1,42,7}'::integer[]))", "" },
    .{ "create_index", "SELECT unique1 FROM tenk1 WHERE unique1 > 9996 and unique1 >= 9999", "Bitmap Heap Scan on tenk1\n  Recheck Cond: (unique1 > 9996)\n  Filter: (unique1 >= 9999)\n  ->  Bitmap Index Scan on tenk1_unique1\n        Index Cond: (unique1 > 9996)", "" },
    .{ "create_index", "SELECT unique1 FROM tenk1 WHERE unique1 < 3 and unique1 <= 3", "Bitmap Heap Scan on tenk1\n  Recheck Cond: (unique1 < 3)\n  Filter: (unique1 <= 3)\n  ->  Bitmap Index Scan on tenk1_unique1\n        Index Cond: (unique1 < 3)", "" },
    .{ "create_index", "SELECT thousand, tenthous FROM tenk1 WHERE thousand > -1 and thousand >= 0 AND tenthous = 3000 ORDER BY thousand", "Sort\n  Sort Key: thousand\n  ->  Bitmap Heap Scan on tenk1\n        Recheck Cond: (thousand > '-1'::integer)\n        Filter: ((thousand >= 0) AND (tenthous = 3000))\n        ->  Bitmap Index Scan on tenk1_thous_tenthous\n              Index Cond: (thousand > '-1'::integer)", "" },
    .{ "create_index", "SELECT thousand, tenthous FROM tenk1 WHERE thousand < 3 and thousand <= 2 AND tenthous = 1001 ORDER BY thousand", "Sort\n  Sort Key: thousand\n  ->  Bitmap Heap Scan on tenk1\n        Recheck Cond: (thousand < 3)\n        Filter: ((thousand <= 2) AND (tenthous = 1001))\n        ->  Bitmap Index Scan on tenk1_thous_tenthous\n              Index Cond: (thousand < 3)", "" },
    .{ "create_index", "SELECT thousand, tenthous FROM tenk1 WHERE thousand > -1 AND tenthous IN (1001,3000) ORDER BY thousand limit 2", "Limit\n  ->  Sort\n        Sort Key: thousand\n        ->  Bitmap Heap Scan on tenk1\n              Recheck Cond: (thousand > '-1'::integer)\n              Filter: (tenthous = ANY ('{1001,3000}'::integer[]))\n              ->  Bitmap Index Scan on tenk1_thous_tenthous\n                    Index Cond: (thousand > '-1'::integer)", "" },
    .{ "btree_index", "SELECT thousand, tenthous FROM tenk1 WHERE thousand IN (182, 183) AND tenthous > 7550", "Bitmap Heap Scan on tenk1\n  Recheck Cond: (thousand = ANY ('{182,183}'::integer[]))\n  Filter: (tenthous > 7550)\n  ->  Bitmap Index Scan on tenk1_thous_tenthous\n        Index Cond: (thousand = ANY ('{182,183}'::integer[]))", "" },
    .{ "btree_index", "select hundred, twenty from tenk1 where hundred < 48 order by hundred desc limit 1", "Limit\n  ->  Sort\n        Sort Key: hundred DESC\n        ->  Bitmap Heap Scan on tenk1\n              Recheck Cond: (hundred < 48)\n              ->  Bitmap Index Scan on tenk1_hundred\n                    Index Cond: (hundred < 48)", "set enable_seqscan = false;set enable_indexscan = true;set enable_bitmapscan = false" },
    .{ "btree_index", "select hundred, twenty from tenk1 where hundred <= 48 order by hundred desc limit 1", "Limit\n  ->  Sort\n        Sort Key: hundred DESC\n        ->  Bitmap Heap Scan on tenk1\n              Recheck Cond: (hundred <= 48)\n              ->  Bitmap Index Scan on tenk1_hundred\n                    Index Cond: (hundred <= 48)", "set enable_seqscan = false;set enable_indexscan = true;set enable_bitmapscan = false" },
    .{ "btree_index", "select thousand from tenk1 where thousand in (364, 366,380) and tenthous = 200000", "Bitmap Heap Scan on tenk1\n  Recheck Cond: (thousand = ANY ('{364,366,380}'::integer[]))\n  Filter: (tenthous = 200000)\n  ->  Bitmap Index Scan on tenk1_thous_tenthous\n        Index Cond: (thousand = ANY ('{364,366,380}'::integer[]))", "set enable_seqscan = false;set enable_indexscan = true;set enable_bitmapscan = false" },
};

fn pgCorpus() !void {
    try exec("CREATE TABLE int8_tbl (q1 int8, q2 int8)");
    try exec("INSERT INTO int8_tbl VALUES ('  123   ','  456'), ('123   ','4567890123456789'), ('4567890123456789','123'), (+4567890123456789,'4567890123456789'), ('+4567890123456789','-4567890123456789')");
    try exec("VACUUM int8_tbl");
    try exec("CREATE TABLE tenk2 AS SELECT * FROM tenk1");
    try exec("CREATE INDEX tenk2_unique1 ON tenk2 USING btree (unique1)");
    try exec("CREATE INDEX tenk2_unique2 ON tenk2 USING btree (unique2)");
    try exec("CREATE INDEX tenk2_hundred ON tenk2 USING btree (hundred)");
    try exec("VACUUM ANALYZE tenk2");
    try exec("CREATE TABLE onek2 AS SELECT * FROM onek");
    try exec("CREATE INDEX onek2_u1_prtl ON onek2 USING btree(unique1 int4_ops) where unique1 < 20 or unique1 > 980");
    try exec("CREATE INDEX onek2_u2_prtl ON onek2 USING btree(unique2 int4_ops) where stringu1 < 'B'");
    try exec("CREATE INDEX onek2_stu1_prtl ON onek2 USING btree(stringu1 name_ops) where onek2.stringu1 >= 'J' and onek2.stringu1 < 'K'");
    try exec("VACUUM ANALYZE onek2");
    try exec("CREATE INDEX onek_stringu1 ON onek USING btree(stringu1 name_ops)");
    try exec("CREATE TABLE int2_tbl (f1 int2)");
    try exec("INSERT INTO int2_tbl VALUES (0), (1234), (-1234), (32767), (-32767)");
    try exec("VACUUM int2_tbl");
    try exec("CREATE TABLE float8_tbl (f1 float8)");
    try exec("INSERT INTO float8_tbl VALUES ('0.0'), ('-34.84'), ('-1004.30'), ('-1.2345678901234e+200'), ('-1.2345678901234e-200')");
    try exec("VACUUM float8_tbl");
    try exec("CREATE TABLE text_tbl (f1 text)");
    try exec("INSERT INTO text_tbl VALUES ('doh!'), ('hi de ho neighbor')");
    try exec("VACUUM text_tbl");
    try exec("RESET enable_partitionwise_join");
    var bad: usize = 0;
    var by_file: [16]struct { name: []const u8 = "", bad: usize = 0, all: usize = 0 } = @splat(.{});
    for (pg_cases) |c| {
        _ = db.execute("RESET ALL", &result) catch {};
        var sets = std.mem.splitScalar(u8, c[3], ';');
        while (sets.next()) |set| {
            if (set.len != 0) _ = db.execute(set, &result) catch |err| std.debug.print("SET {s}: {s}\n", .{ set, @errorName(err) });
        }
        var slot: usize = 0;
        while (slot < by_file.len and by_file[slot].name.len != 0 and !std.mem.eql(u8, by_file[slot].name, c[0])) slot += 1;
        if (slot < by_file.len) {
            by_file[slot].name = c[0];
            by_file[slot].all += 1;
        }
        var statement: [4096]u8 = undefined;
        const source = try std.fmt.bufPrint(&statement, "EXPLAIN (COSTS OFF) {s}", .{c[1]});
        var ok = false;
        if (db.execute(source, &result)) |_| {
            const got = try render(&result);
            ok = std.mem.eql(u8, got, c[2]);
            if (!ok) std.debug.print("--- [{s}] {s}\n{s}\n+++ got\n{s}\n\n", .{ c[0], c[1], c[2], got });
        } else |err| std.debug.print("[{s}] {s}: {s}\n", .{ c[0], c[1], @errorName(err) });
        try check(ok);
        if (!ok) {
            bad += 1;
            if (slot < by_file.len) by_file[slot].bad += 1;
        }
    }
    _ = db.execute("RESET ALL", &result) catch {};
    for (by_file) |f| if (f.bad != 0) std.debug.print("pg plans {s}: {d} of {d} differ\n", .{ f.name, f.bad, f.all });
}

pub fn main() !void {
    try setup();
    try scans();
    try joins();
    try subplans();
    try partitions();
    try distinctOn();
    try pgCorpus();
    std.debug.print("explain-plans: {d} assertions, {d} differ\n", .{ assertions, failures });
    if (failures != 0) return error.ExplainPlansContractFailed;
}
