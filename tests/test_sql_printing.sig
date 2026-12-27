//! Definitions printed as PostgreSQL prints them (regression round 22):
//! pg_get_viewdef, pg_get_ruledef, pg_get_functiondef and pg_get_indexdef
//! over the aggregate calls, `*` lists, WITH ... RETURNING rule actions,
//! BEGIN ATOMIC bodies and function settings of PostgreSQL 18.7's
//! aggregates, alter_table, rules, returning and alter_column_type files.
//! Every expected text is that file's own output for the same statements.
const std = @import("std");
const sql = @import("sql");

const DB = sql.Database(.{ .tables = 16, .columns = 16, .rows_per_table = 16, .work_rows = 128, .name_bytes = 63, .text_bytes = 2048,
    .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 8, .expr_nodes = 4096, .result_rows = 64,
    .relations = 8, .routine_args = 16, .routine_bytes = 4096, .subqueries = 24, .ctes = 8, .rules = 8 });

var assertions: usize = 0;
var failed: usize = 0;
var db: DB = .{};
var text_buffer: [65536]u8 = undefined;

fn run(source: []const u8) !void {
    var result: DB.Result = .{};
    assertions += 1;
    db.execute(source, &result) catch |err| {
        failed += 1;
        std.debug.print("{s}\n  {s}: {s}\n", .{ source, @errorName(err), if (db.messages.describes(err)) db.messages.text(.message) else "" });
    };
}

/// The rows of `source` as `a|b;c|d`.
fn text(source: []const u8, wanted: []const u8) !void {
    var result: DB.Result = .{};
    assertions += 1;
    db.execute(source, &result) catch |err| {
        failed += 1;
        std.debug.print("{s}\n  {s}: {s}\n", .{ source, @errorName(err), if (db.messages.describes(err)) db.messages.text(.message) else "" });
        return;
    };
    var at: usize = 0;
    var cell_buffer: [DB.Io.format_bytes]u8 = undefined;
    for (0..result.row_count) |row| for (0..result.column_count) |column| {
        if (row + column != 0) {
            text_buffer[at] = if (column == 0) ';' else '|';
            at += 1;
        }
        const cell = &result.row(row)[column];
        const written = if (cell.* == .null_value) "NULL" else try DB.Io.format(cell, false, DB.Result.default_session, &cell_buffer);
        @memcpy(text_buffer[at..][0..written.len], written);
        at += written.len;
    };
    if (std.mem.eql(u8, std.mem.trimEnd(u8, text_buffer[0..at], "\n"), std.mem.trimEnd(u8, wanted, "\n"))) return;
    failed += 1;
    std.debug.print("{s}\n--- got\n{s}\n--- want\n{s}\n---\n", .{ source, text_buffer[0..at], wanted });
}


var printed: [65536]u8 = undefined;

/// The definition `query` shows, run again after `before` (null: it is a
/// CREATE OR REPLACE), shows the same definition: printed text parses back
/// to the same query.
fn again(before: ?[]const u8, prefix: []const u8, query: []const u8) !void {
    var result: DB.Result = .{};
    try db.execute(query, &result);
    const cell = result.row(0)[0].text.slice();
    @memcpy(printed[0..prefix.len], prefix);
    @memcpy(printed[prefix.len..][0..cell.len], cell);
    const definition = printed[prefix.len..][0..cell.len];
    if (before) |statement| try run(statement);
    try run(printed[0 .. prefix.len + cell.len]);
    try text(query, definition);
}

fn aggregateCalls() !void {
    try run(
        \\create type aggtype as (a integer, b integer, c text)
    );
    try run(
        \\create function aggfns_trans(aggtype[],integer,integer,text) returns aggtype[] as 'select array_append($1,ROW($2,$3,$4)::aggtype)' language sql immutable
    );
    try run(
        \\create aggregate aggfns(integer,integer,text) (sfunc = aggfns_trans, stype = aggtype[], sspace = 10000, initcond = '{}')
    );
    try run(
        \\create or replace view agg_view1 as select aggfns(a,b,c) from (values (1,3,'foo'),(0,null,null),(2,2,'bar'),(3,1,'baz')) v(a,b,c)
    );
    try text("select pg_get_viewdef('agg_view1'::regclass)", 
        \\ SELECT aggfns(a, b, c) AS aggfns
        \\   FROM ( VALUES (1,3,'foo'::text), (0,NULL::integer,NULL::text), (2,2,'bar'::text), (3,1,'baz'::text)) v(a, b, c);
    );
    try text("select * from agg_view1", 
        \\{"(1,3,foo)","(0,,)","(2,2,bar)","(3,1,baz)"}
    );
    try run(
        \\create or replace view agg_view1 as select aggfns(distinct a,b,c) from (values (1,3,'foo'),(0,null,null),(2,2,'bar'),(3,1,'baz')) v(a,b,c), generate_series(1,3) i
    );
    try text("select pg_get_viewdef('agg_view1'::regclass)", 
        \\ SELECT aggfns(DISTINCT v.a, v.b, v.c) AS aggfns
        \\   FROM ( VALUES (1,3,'foo'::text), (0,NULL::integer,NULL::text), (2,2,'bar'::text), (3,1,'baz'::text)) v(a, b, c),
        \\    generate_series(1, 3) i(i);
    );
    try text("select * from agg_view1", 
        \\{"(0,,)","(1,3,foo)","(2,2,bar)","(3,1,baz)"}
    );
    try run(
        \\create or replace view agg_view1 as select aggfns(distinct a,b,c order by b) from (values (1,3,'foo'),(0,null,null),(2,2,'bar'),(3,1,'baz')) v(a,b,c), generate_series(1,3) i
    );
    try text("select pg_get_viewdef('agg_view1'::regclass)", 
        \\ SELECT aggfns(DISTINCT v.a, v.b, v.c ORDER BY v.b) AS aggfns
        \\   FROM ( VALUES (1,3,'foo'::text), (0,NULL::integer,NULL::text), (2,2,'bar'::text), (3,1,'baz'::text)) v(a, b, c),
        \\    generate_series(1, 3) i(i);
    );
    try text("select * from agg_view1", 
        \\{"(3,1,baz)","(2,2,bar)","(1,3,foo)","(0,,)"}
    );
    try run(
        \\create or replace view agg_view1 as select aggfns(a,b,c order by b+1) from (values (1,3,'foo'),(0,null,null),(2,2,'bar'),(3,1,'baz')) v(a,b,c)
    );
    try text("select pg_get_viewdef('agg_view1'::regclass)", 
        \\ SELECT aggfns(a, b, c ORDER BY (b + 1)) AS aggfns
        \\   FROM ( VALUES (1,3,'foo'::text), (0,NULL::integer,NULL::text), (2,2,'bar'::text), (3,1,'baz'::text)) v(a, b, c);
    );
    try text("select * from agg_view1", 
        \\{"(3,1,baz)","(2,2,bar)","(1,3,foo)","(0,,)"}
    );
    try run(
        \\create or replace view agg_view1 as select aggfns(a,a,c order by b) from (values (1,3,'foo'),(0,null,null),(2,2,'bar'),(3,1,'baz')) v(a,b,c)
    );
    try text("select pg_get_viewdef('agg_view1'::regclass)", 
        \\ SELECT aggfns(a, a, c ORDER BY b) AS aggfns
        \\   FROM ( VALUES (1,3,'foo'::text), (0,NULL::integer,NULL::text), (2,2,'bar'::text), (3,1,'baz'::text)) v(a, b, c);
    );
    try text("select * from agg_view1", 
        \\{"(3,3,baz)","(2,2,bar)","(1,1,foo)","(0,0,)"}
    );
    try run(
        \\create or replace view agg_view1 as select aggfns(a,b,c order by c using ~<~) from (values (1,3,'foo'),(0,null,null),(2,2,'bar'),(3,1,'baz')) v(a,b,c)
    );
    try text("select pg_get_viewdef('agg_view1'::regclass)", 
        \\ SELECT aggfns(a, b, c ORDER BY c USING ~<~ NULLS LAST) AS aggfns
        \\   FROM ( VALUES (1,3,'foo'::text), (0,NULL::integer,NULL::text), (2,2,'bar'::text), (3,1,'baz'::text)) v(a, b, c);
    );
    try text("select * from agg_view1", 
        \\{"(2,2,bar)","(3,1,baz)","(1,3,foo)","(0,,)"}
    );
    try run(
        \\create or replace view agg_view1 as select aggfns(distinct a,b,c order by a,c using ~<~,b) from (values (1,3,'foo'),(0,null,null),(2,2,'bar'),(3,1,'baz')) v(a,b,c), generate_series(1,2) i
    );
    try text("select pg_get_viewdef('agg_view1'::regclass)", 
        \\ SELECT aggfns(DISTINCT v.a, v.b, v.c ORDER BY v.a, v.c USING ~<~ NULLS LAST, v.b) AS aggfns
        \\   FROM ( VALUES (1,3,'foo'::text), (0,NULL::integer,NULL::text), (2,2,'bar'::text), (3,1,'baz'::text)) v(a, b, c),
        \\    generate_series(1, 2) i(i);
    );
    try text("select * from agg_view1", 
        \\{"(0,,)","(1,3,foo)","(2,2,bar)","(3,1,baz)"}
    );
    try run(
        \\create table tenk1 (ten int, hundred int, thousand int, string4 name)
    );
    try run(
        \\create view aggordview1 as select ten, percentile_disc(0.5) within group (order by thousand) as p50, percentile_disc(0.5) within group (order by thousand) filter (where hundred=1) as px, rank(5,'AZZZZ',50) within group (order by hundred, string4 desc, hundred) from tenk1 group by ten order by ten
    );
    try text("select pg_get_viewdef('aggordview1')", 
        \\ SELECT ten,
        \\    percentile_disc((0.5)::double precision) WITHIN GROUP (ORDER BY thousand) AS p50,
        \\    percentile_disc((0.5)::double precision) WITHIN GROUP (ORDER BY thousand) FILTER (WHERE (hundred = 1)) AS px,
        \\    rank(5, 'AZZZZ'::name, 50) WITHIN GROUP (ORDER BY hundred, string4 DESC, hundred) AS rank
        \\   FROM tenk1
        \\  GROUP BY ten
        \\  ORDER BY ten;
    );
}

fn usingViews() !void {
    try run(
        \\create temp table t1(f1 int, f2 int)
    );
    try run(
        \\create temp table t2(f1 bigint, f2 oid)
    );
    try run(
        \\create temp view v1 as select f1::int from t1 left join t2 using (f1) group by f1
    );
    try text("select pg_get_viewdef('v1'::regclass)", 
        \\ SELECT (f1)::integer AS f1
        \\   FROM (t1
        \\     LEFT JOIN t2 USING (f1))
        \\  GROUP BY f1;
    );
    try run(
        \\drop view v1
    );
    try run(
        \\drop table t1, t2
    );
}

fn starsFrozen() !void {
    try run(
        \\create table at_base_table(id int, stuff text)
    );
    try run(
        \\insert into at_base_table values (23, 'skidoo')
    );
    try run(
        \\create view at_view_1 as select * from at_base_table bt
    );
    try run(
        \\create view at_view_2 as select *, to_json(v1) as j from at_view_1 v1
    );
    try text("select pg_get_viewdef('at_view_1'::regclass, true)", 
        \\ SELECT id,
        \\    stuff
        \\   FROM at_base_table bt;
    );
    try text("select pg_get_viewdef('at_view_2'::regclass, true)", 
        \\ SELECT id,
        \\    stuff,
        \\    to_json(v1.*) AS j
        \\   FROM at_view_1 v1;
    );
    try text("select * from at_view_2", 
        \\23|skidoo|{"id":23,"stuff":"skidoo"}
    );
    try run(
        \\create or replace view at_view_1 as select *, 2+2 as more from at_base_table bt
    );
    try text("select pg_get_viewdef('at_view_1'::regclass, true)", 
        \\ SELECT id,
        \\    stuff,
        \\    2 + 2 AS more
        \\   FROM at_base_table bt;
    );
    try text("select pg_get_viewdef('at_view_2'::regclass, true)", 
        \\ SELECT id,
        \\    stuff,
        \\    to_json(v1.*) AS j
        \\   FROM at_view_1 v1;
    );
    try text("select * from at_view_2", 
        \\23|skidoo|{"id":23,"stuff":"skidoo","more":4}
    );
    try run(
        \\drop view at_view_2
    );
    try run(
        \\drop view at_view_1
    );
    try run(
        \\drop table at_base_table
    );
    try run(
        \\create temp table t1 (q1 int8, q2 int8)
    );
    try run(
        \\insert into t1 values (123, 456), (123, 4567890123456789), (4567890123456789, 123)
    );
    try run(
        \\create temp view v1 as select 1::int8 as q1
    );
    try run(
        \\create temp view v2 as select * from v1
    );
    try run(
        \\create or replace temp view v1 with (security_barrier = true) as select * from t1
    );
    try run(
        \\create temp table log (q1 int8, q2 int8)
    );
    try run(
        \\create rule v1_upd_rule as on update to v1 do also insert into log values (new.*)
    );
    try run(
        \\update v2 set q1 = q1 + 1 where q1 = 123
    );
    try text("select * from t1 order by 1, 2", 
        \\124|456;124|4567890123456789;4567890123456789|123
    );
    try text("select * from log order by 1, 2", 
        \\124|456;124|4567890123456789
    );
    try run(
        \\create rule v1_ins_rule as on insert to v1 do also insert into log values (new.*)
    );
    try run(
        \\insert into v2 values (7)
    );
    try text("select * from log order by 1, 2", 
        \\7|NULL;124|456;124|4567890123456789
    );
    try run(
        \\drop view v2
    );
    try run(
        \\drop view v1
    );
    try run(
        \\drop table t1, log
    );
}

fn usingKeys() !void {
    try run(
        \\create table uk (a text, b text)
    );
    try run(
        \\create view uk_v as select a, b from uk order by a using ~<~, b collate "C" using ~>~
    );
    try text("select pg_get_viewdef('uk_v'::regclass, true)", 
        \\ SELECT a,
        \\    b
        \\   FROM uk
        \\  ORDER BY a USING ~<~ NULLS LAST, (b COLLATE "C") USING ~>~ NULLS FIRST;
    );
    try again("drop view uk_v", "create view uk_v as ", "select pg_get_viewdef('uk_v'::regclass)");
}

fn ruleWithDml() !void {
    try run(
        \\create table int4_tbl (f1 int4)
    );
    try run(
        \\create table rules_src(f1 int, f2 int default 0)
    );
    try run(
        \\create table rules_log(f1 int, f2 int, tag text, id serial)
    );
    try run(
        \\create rule r7 as on delete to rules_src do instead
        \\  with wins as (insert into int4_tbl as trgt values (0) returning *),
        \\       wupd as (update int4_tbl trgt set f1 = f1+1 returning *),
        \\       wdel as (delete from int4_tbl trgt where f1 = 0 returning *)
        \\  insert into rules_log AS trgt select old.* from wins, wupd, wdel
        \\  returning trgt.f1, trgt.f2;
    );
    try text("select pg_get_ruledef(oid, true) from pg_rewrite where rulename = 'r7'", 
        \\CREATE RULE r7 AS
        \\    ON DELETE TO rules_src DO INSTEAD  WITH wins AS (
        \\         INSERT INTO int4_tbl AS trgt_1 (f1)
        \\          VALUES (0)
        \\          RETURNING trgt_1.f1
        \\        ), wupd AS (
        \\         UPDATE int4_tbl AS trgt_1 SET f1 = trgt_1.f1 + 1
        \\          RETURNING trgt_1.f1
        \\        ), wdel AS (
        \\         DELETE FROM int4_tbl AS trgt_1
        \\          WHERE trgt_1.f1 = 0
        \\          RETURNING trgt_1.f1
        \\        )
        \\ INSERT INTO rules_log AS trgt (f1, f2)  SELECT old.f1,
        \\            old.f2
        \\           FROM wins,
        \\            wupd,
        \\            wdel
        \\  RETURNING trgt.f1,
        \\    trgt.f2;
    );
    try again("drop rule r7 on rules_src", "", "select pg_get_ruledef(oid) from pg_rewrite where rulename = 'r7'");
    try run(
        \\insert into rules_src values (1,2)
    );
}

fn functionSettings() !void {
    try run(
        \\CREATE FUNCTION func_with_set_params() RETURNS integer
        \\    AS 'select 1;'
        \\    LANGUAGE SQL
        \\    SET search_path TO PG_CATALOG
        \\    SET extra_float_digits TO 2
        \\    SET work_mem TO '4MB'
        \\    SET datestyle to iso, mdy
        \\    SET local_preload_libraries TO "Mixed/Case", 'c:/''a"/path', '', '0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789'
        \\    IMMUTABLE STRICT;
    );
    try text("select pg_get_functiondef('func_with_set_params()'::regprocedure)",
        \\CREATE OR REPLACE FUNCTION public.func_with_set_params()
        \\ RETURNS integer
        \\ LANGUAGE sql
        \\ IMMUTABLE STRICT
        \\ SET search_path TO 'pg_catalog'
        \\ SET extra_float_digits TO '2'
        \\ SET work_mem TO '4MB'
        \\ SET "DateStyle" TO 'iso, mdy'
        \\ SET local_preload_libraries TO 'Mixed/Case', 'c:/''a"/path', '', '0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789'
        \\AS $function$select 1;$function$
    );
    try again(null, "", "select pg_get_functiondef('func_with_set_params()'::regprocedure)");
}

/// `source` is refused with 2BP01.
fn dependent(source: []const u8) !void {
    var result: DB.Result = .{};
    assertions += 1;
    if (db.execute(source, &result)) |_| {} else |err| if (err == error.DependentObjects) return;
    failed += 1;
    std.debug.print("{s}\n  not refused as other objects depend on it\n", .{source});
}

const Wide = struct {
    const run = printing.run;
    const text = printing.text;
    const again = printing.again;
    const dependent = printing.dependent;
};
const printing = @This();

/// The server's inline text size (RamSQL's default -Dtext-bytes): every
/// body below is longer than a cell, and its printed text is in value memory.
const ServerDB = sql.Database(.{ .tables = 16, .columns = 16, .rows_per_table = 16, .work_rows = 128, .name_bytes = 63, .text_bytes = 128,
    .nulls_first_ascending = false, .integer_bits = 32, .transactions = 4, .sequences = 8, .expr_nodes = 4096, .result_rows = 64,
    .relations = 8, .routine_args = 16, .routine_bytes = 4096, .subqueries = 24, .ctes = 8, .rules = 8 });
var server_db: ServerDB = .{};
var server_heap: [1 << 20]u8 align(16) = undefined;
var server_scratch: [1 << 20]u8 align(16) = undefined;
var server_values: [1 << 18]u8 = undefined;

const Server = struct {
    fn execute(source: []const u8, result: *ServerDB.Result) !void {
        result.bindValueMemory(&server_values);
        try server_db.execute(source, result);
    }

    fn report(source: []const u8, err: anyerror) void {
        failed += 1;
        std.debug.print("text_bytes 128: {s}\n  {s}\n", .{ source, @errorName(err) });
    }

    fn run(source: []const u8) !void {
        var result: ServerDB.Result = .{};
        assertions += 1;
        execute(source, &result) catch |err| report(source, err);
    }

    /// The one text `source` selects.
    fn text(source: []const u8, wanted: []const u8) !void {
        var result: ServerDB.Result = .{};
        assertions += 1;
        execute(source, &result) catch |err| return report(source, err);
        const got = result.row(0)[0].text.slice();
        if (std.mem.eql(u8, std.mem.trimEnd(u8, got, "\n"), std.mem.trimEnd(u8, wanted, "\n"))) return;
        failed += 1;
        std.debug.print("text_bytes 128: {s}\n--- got\n{s}\n--- want\n{s}\n---\n", .{ source, got, wanted });
    }

    fn again(before: ?[]const u8, prefix: []const u8, query: []const u8) !void {
        var result: ServerDB.Result = .{};
        try execute(query, &result);
        const cell = result.row(0)[0].text.slice();
        @memcpy(printed[0..prefix.len], prefix);
        @memcpy(printed[prefix.len..][0..cell.len], cell);
        const definition = printed[prefix.len..][0..cell.len];
        if (before) |statement| try Server.run(statement);
        try Server.run(printed[0 .. prefix.len + cell.len]);
        try Server.text(query, definition);
    }

    fn dependent(source: []const u8) !void {
        var result: ServerDB.Result = .{};
        assertions += 1;
        if (execute(source, &result)) |_| {} else |err| if (err == error.DependentObjects) return;
        failed += 1;
        std.debug.print("text_bytes 128: {s}\n  not refused as other objects depend on it\n", .{source});
    }
};

/// rules.sql's merge_sf_test and merge_sf_test2, with the drops after them.
fn mergeBodies(comptime on: type) !void {
    try on.run(
        \\CREATE TABLE rule_merge1 (a int, b text)
    );
    try on.run(
        \\CREATE TABLE sf_target(id int, data text, filling int[])
    );
    try on.run(
        \\CREATE FUNCTION merge_sf_test()
        \\ RETURNS TABLE(action text, a int, b text,
        \\               id int, data text, filling int[],
        \\               old_id int, old_data text, old_filling int[],
        \\               new_id int, new_data text, new_filling int[])
        \\ LANGUAGE sql
        \\BEGIN ATOMIC
        \\ MERGE INTO sf_target t
        \\   USING rule_merge1 s
        \\   ON (s.a = t.id)
        \\WHEN MATCHED
        \\   AND (s.a + t.id) = 42
        \\   THEN UPDATE SET data = repeat(t.data, s.a) || s.b, id = length(s.b)
        \\WHEN NOT MATCHED
        \\   AND (s.b IS NOT NULL)
        \\   THEN INSERT (data, id)
        \\   VALUES (s.b, s.a)
        \\WHEN MATCHED
        \\   AND length(s.b || t.data) > 10
        \\   THEN UPDATE SET data = s.b
        \\WHEN MATCHED
        \\   AND s.a > 200
        \\   THEN UPDATE SET filling[s.a] = t.id
        \\WHEN MATCHED
        \\   AND s.a > 100
        \\   THEN DELETE
        \\WHEN MATCHED
        \\   THEN DO NOTHING
        \\WHEN NOT MATCHED
        \\   AND s.a > 200
        \\   THEN INSERT DEFAULT VALUES
        \\WHEN NOT MATCHED
        \\   AND s.a > 100
        \\   THEN INSERT (id, data) OVERRIDING USER VALUE
        \\   VALUES (s.a, DEFAULT)
        \\WHEN NOT MATCHED
        \\   AND s.a > 0
        \\   THEN INSERT
        \\   VALUES (s.a, s.b, DEFAULT)
        \\WHEN NOT MATCHED
        \\   THEN INSERT (filling[1], id)
        \\   VALUES (s.a, s.a)
        \\RETURNING
        \\   WITH (OLD AS o, NEW AS n)
        \\   merge_action() AS action, *, o.*, n.*;
        \\END;
    );
    try on.text("select pg_get_functiondef('merge_sf_test()'::regprocedure)",
        \\CREATE OR REPLACE FUNCTION public.merge_sf_test()
        \\ RETURNS TABLE(action text, a integer, b text, id integer, data text, filling integer[], old_id integer, old_data text, old_filling integer[], new_id integer, new_data text, new_filling integer[])
        \\ LANGUAGE sql
        \\BEGIN ATOMIC
        \\ MERGE INTO sf_target AS t
        \\    USING rule_merge1 s
        \\    ON (s.a = t.id)
        \\    WHEN MATCHED
        \\     AND ((s.a + t.id) = 42)
        \\     THEN UPDATE SET data = (repeat(t.data, s.a) || s.b), id = length(s.b)
        \\    WHEN NOT MATCHED
        \\     AND (s.b IS NOT NULL)
        \\     THEN INSERT (data, id)
        \\      VALUES (s.b, s.a)
        \\    WHEN MATCHED
        \\     AND (length((s.b || t.data)) > 10)
        \\     THEN UPDATE SET data = s.b
        \\    WHEN MATCHED
        \\     AND (s.a > 200)
        \\     THEN UPDATE SET filling[s.a] = t.id
        \\    WHEN MATCHED
        \\     AND (s.a > 100)
        \\     THEN DELETE
        \\    WHEN MATCHED
        \\     THEN DO NOTHING
        \\    WHEN NOT MATCHED
        \\     AND (s.a > 200)
        \\     THEN INSERT DEFAULT VALUES
        \\    WHEN NOT MATCHED
        \\     AND (s.a > 100)
        \\     THEN INSERT (id, data) OVERRIDING USER VALUE
        \\      VALUES (s.a, DEFAULT)
        \\    WHEN NOT MATCHED
        \\     AND (s.a > 0)
        \\     THEN INSERT (id, data, filling)
        \\      VALUES (s.a, s.b, DEFAULT)
        \\    WHEN NOT MATCHED
        \\     THEN INSERT (filling[1], id)
        \\      VALUES (s.a, s.a)
        \\   RETURNING WITH (OLD AS o, NEW AS n) MERGE_ACTION() AS action,
        \\     s.a,
        \\     s.b,
        \\     t.id,
        \\     t.data,
        \\     t.filling,
        \\     o.id,
        \\     o.data,
        \\     o.filling,
        \\     n.id,
        \\     n.data,
        \\     n.filling;
        \\END
    );
    try on.again(null, "", "select pg_get_functiondef('merge_sf_test()'::regprocedure)");
    try on.run(
        \\CREATE FUNCTION merge_sf_test2()
        \\ RETURNS void
        \\ LANGUAGE sql
        \\BEGIN ATOMIC
        \\ MERGE INTO sf_target t
        \\   USING rule_merge1 s
        \\   ON (s.a = t.id)
        \\WHEN NOT MATCHED
        \\   THEN INSERT (data, id)
        \\   VALUES (s.a, s.a)
        \\WHEN MATCHED
        \\   THEN UPDATE SET data = s.b
        \\WHEN NOT MATCHED BY SOURCE
        \\   THEN DELETE;
        \\END;
    );
    try on.text("select pg_get_functiondef('merge_sf_test2()'::regprocedure)",
        \\CREATE OR REPLACE FUNCTION public.merge_sf_test2()
        \\ RETURNS void
        \\ LANGUAGE sql
        \\BEGIN ATOMIC
        \\ MERGE INTO sf_target AS t
        \\    USING rule_merge1 s
        \\    ON (s.a = t.id)
        \\    WHEN NOT MATCHED BY TARGET
        \\     THEN INSERT (data, id)
        \\      VALUES (s.a, s.a)
        \\    WHEN MATCHED
        \\     THEN UPDATE SET data = s.b
        \\    WHEN NOT MATCHED BY SOURCE
        \\     THEN DELETE;
        \\END
    );
    try on.again(null, "", "select pg_get_functiondef('merge_sf_test2()'::regprocedure)");
    // The bodies depend on the tables they read and write.
    try on.dependent("DROP TABLE sf_target");
    try on.dependent("DROP TABLE rule_merge1");
    try on.run("DROP FUNCTION merge_sf_test");
    try on.dependent("DROP TABLE sf_target");
    try on.run("DROP FUNCTION merge_sf_test2");
    try on.run("DROP TABLE sf_target");
}

/// returning.sql's foo_update over the table `foo` that `setup` makes.
fn dmlBodies(comptime on: type, setup: []const []const u8) !void {
    for (setup) |statement| try on.run(statement);
    try on.run(
        \\CREATE FUNCTION foo_update()
        \\  RETURNS void
        \\  LANGUAGE sql
        \\BEGIN ATOMIC
        \\  WITH u1 AS (
        \\    UPDATE foo SET f1 = f1 + 1 RETURNING old.*, new.*
        \\  ), u2 AS (
        \\    UPDATE foo SET f1 = f1 + 1 RETURNING WITH (OLD AS "old foo") "old foo".*, new.*
        \\  ), u3 AS (
        \\    UPDATE foo SET f1 = f1 + 1 RETURNING WITH (NEW AS "new foo") old.*, "new foo".*
        \\  )
        \\  UPDATE foo SET f1 = f1 + 1
        \\    RETURNING WITH (OLD AS o, NEW AS n)
        \\              o.*, n.*, o, n, o.f1 = n.f1, o = n,
        \\              (SELECT o.f2 = n.f2),
        \\              (SELECT count(*) FROM foo WHERE foo.f1 = o.f4),
        \\              (SELECT count(*) FROM foo WHERE foo.f4 = n.f4),
        \\              (SELECT count(*) FROM foo WHERE foo = o),
        \\              (SELECT count(*) FROM foo WHERE foo = n);
        \\END;
    );
    try on.text("select pg_get_functiondef('foo_update()'::regprocedure)",
        \\CREATE OR REPLACE FUNCTION public.foo_update()
        \\ RETURNS void
        \\ LANGUAGE sql
        \\BEGIN ATOMIC
        \\ WITH u1 AS (
        \\          UPDATE foo AS foo_1 SET f1 = (foo_1.f1 + 1)
        \\           RETURNING old.f1,
        \\             old.f2,
        \\             old.f4,
        \\             new.f1,
        \\             new.f2,
        \\             new.f4
        \\         ), u2 AS (
        \\          UPDATE foo AS foo_1 SET f1 = (foo_1.f1 + 1)
        \\           RETURNING WITH (OLD AS "old foo") "old foo".f1,
        \\             "old foo".f2,
        \\             "old foo".f4,
        \\             new.f1,
        \\             new.f2,
        \\             new.f4
        \\         ), u3 AS (
        \\          UPDATE foo AS foo_1 SET f1 = (foo_1.f1 + 1)
        \\           RETURNING WITH (NEW AS "new foo") old.f1,
        \\             old.f2,
        \\             old.f4,
        \\             "new foo".f1,
        \\             "new foo".f2,
        \\             "new foo".f4
        \\         )
        \\  UPDATE foo SET f1 = (foo.f1 + 1)
        \\   RETURNING WITH (OLD AS o, NEW AS n) o.f1,
        \\     o.f2,
        \\     o.f4,
        \\     n.f1,
        \\     n.f2,
        \\     n.f4,
        \\     o.*::foo AS o,
        \\     n.*::foo AS n,
        \\     (o.f1 = n.f1),
        \\     (o.* = n.*),
        \\     ( SELECT (o.f2 = n.f2)),
        \\     ( SELECT count(*) AS count
        \\            FROM foo foo_1
        \\           WHERE (foo_1.f1 = o.f4)) AS count,
        \\     ( SELECT count(*) AS count
        \\            FROM foo foo_1
        \\           WHERE (foo_1.f4 = n.f4)) AS count,
        \\     ( SELECT count(*) AS count
        \\            FROM foo foo_1
        \\           WHERE (foo_1.* = o.*)) AS count,
        \\     ( SELECT count(*) AS count
        \\            FROM foo foo_1
        \\           WHERE (foo_1.* = n.*)) AS count;
        \\END
    );
    try on.again(null, "", "select pg_get_functiondef('foo_update()'::regprocedure)");
    try on.dependent("DROP TABLE foo");
    try on.run("DROP FUNCTION foo_update");
    try on.run("DROP TABLE foo");
}

fn fieldOfCall() !void {
    try run(
        \\create table attbl(a numeric)
    );
    try run(
        \\create table atref(data text)
    );
    try run(
        \\create function atconst() RETURNS attbl LANGUAGE sql IMMUTABLE AS $$
        \\  SELECT '(1)'::public.attbl;
        \\$$
    );
    try run(
        \\create index atref_idx on atref (((atconst()).a + length(data)))
    );
    try run(
        \\alter table attbl alter column a type bigint
    );
    try text("select pg_get_indexdef('atref_idx'::regclass)", 
        \\CREATE INDEX atref_idx ON public.atref USING btree (((((atconst()).a)::numeric + (length(data))::numeric)))
    );
    try again("drop index atref_idx", "", "select pg_get_indexdef('atref_idx'::regclass)");
}

pub fn main() !void {
    try aggregateCalls();
    try usingViews();
    try starsFrozen();
    try usingKeys();
    try ruleWithDml();
    try functionSettings();
    try mergeBodies(Wide);
    try dmlBodies(Wide, &.{"CREATE TABLE foo (f1 int, f2 text, f4 int8)"});
    try server_db.bindValueMemory(&server_heap, &server_scratch, 1 << 18);
    try mergeBodies(Server);
    // returning.sql's own table, temporary and altered.
    try dmlBodies(Server, &.{
        "CREATE TEMP TABLE foo (f1 serial, f2 text, f3 int default 42)",
        "ALTER TABLE foo ADD COLUMN f4 int8 DEFAULT 99",
        "ALTER TABLE foo DROP COLUMN f3 CASCADE",
    });
    try fieldOfCall();
    if (failed != 0) {
        std.debug.print("printing contract: {d} of {d} assertions failed\n", .{ failed, assertions });
        return error.PrintingContractFailed;
    }
    std.debug.print("{{\"suite\":\"sql-printing\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
}
