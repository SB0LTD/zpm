//! B12 wave 7 functions lane (production readiness): built-ins (U-08),
//! JSON set-returning functions (U-13), extensions (U-11), index operator
//! classes and access methods (U-07), unique partial and expression indexes
//! (U-10) and full-text ranking (U-30).
//!
//! Each section runs on a fresh database and reports its own failures.
//! Expected values come from native PostgreSQL 18.7 (C.UTF-8, TimeZone
//! UTC), recorded by the lane's oracle scripts.
const std=@import("std");const sql=@import("sql");
// work_rows 192: pg_class lists the system catalogs and pg_toast relations
// (round 10), more than 128 rows for the index-kinds pg_index JOIN pg_class.
const DB=sql.Database(.{.tables=8,.columns=8,.rows_per_table=64,.text_bytes=256,.expr_nodes=1024,.work_rows=192,.result_rows=128,.nulls_first_ascending=false});
var db:DB=.{};var r:DB.Result=.{};
var replica:DB=.{};var replay_scratch:DB.ReplayScratch=.{};
var assertions:usize=0;var failures:usize=0;var section:[]const u8="";

fn fail(source:[]const u8,comptime fmt:[]const u8,args:anytype) void {
    failures+=1;
    std.debug.print("[{s}] {s}: ",.{section,source});
    std.debug.print(fmt++"\n",args);
}
fn check(source:[]const u8,ok:bool) void {
    assertions+=1;
    if(!ok) fail(source,"assertion failed",.{});
}
fn run(source:[]const u8) bool {
    db.execute(source,&r) catch |err| {fail(source,"{s}",.{@errorName(err)});return false;};
    return true;
}
fn formatted(cell:*const DB.Cell,buffer:[]u8) ![]const u8 {
    return DB.Io.format(cell,false,&db.session,buffer);
}
fn cellIs(source:[]const u8,row_index:usize,column:usize,wanted:?[]const u8) void {
    assertions+=1;
    if(row_index>=r.row_count or column>=r.column_count) return fail(source,"no cell {d},{d} in {d}x{d}",.{row_index,column,r.row_count,r.column_count});
    const cell=&r.row(row_index)[column];
    if(wanted) |text| {
        if(cell.*==.null_value) return fail(source,"NULL, expected {s}",.{text});
        var buffer:[DB.Io.format_bytes]u8=undefined;
        const actual=formatted(cell,&buffer) catch |err| return fail(source,"format {s}",.{@errorName(err)});
        if(!std.mem.eql(u8,text,actual)) fail(source,"column {d}: '{s}', expected '{s}'",.{column,actual,text});
    } else if(cell.*!=.null_value) {
        var buffer:[DB.Io.format_bytes]u8=undefined;
        fail(source,"expected NULL, got '{s}'",.{formatted(cell,&buffer) catch ""});
    }
}
/// One row, one column: type OID and formatted value (null for SQL NULL).
fn value(source:[]const u8,oid:u32,wanted:?[]const u8) void {
    if(!run(source)) return;
    assertions+=1;
    if(r.row_count!=1 or r.column_count!=1) return fail(source,"shape {d}x{d}",.{r.row_count,r.column_count});
    assertions+=1;
    if(sql.typeOid(r.column_types[0])!=oid) return fail(source,"type oid {d}, expected {d}",.{sql.typeOid(r.column_types[0]),oid});
    cellIs(source,0,0,wanted);
}
/// One row: every column's formatted value.
fn row(source:[]const u8,wanted:[]const ?[]const u8) void {
    if(!run(source)) return;
    assertions+=1;
    if(r.row_count!=1 or r.column_count!=wanted.len) return fail(source,"shape {d}x{d}",.{r.row_count,r.column_count});
    for(wanted,0..) |text,index| cellIs(source,0,index,text);
}
/// Rows of a result, each `|`-joined.
fn rows(source:[]const u8,wanted:[]const []const u8) void {
    if(!run(source)) return;
    assertions+=1;
    if(r.row_count!=wanted.len) return fail(source,"{d} rows, expected {d}",.{r.row_count,wanted.len});
    for(wanted,0..) |line,index| {
        var joined:[1024]u8=undefined;var len:usize=0;
        for(0..r.column_count) |column| {
            if(column!=0) {joined[len]='|';len+=1;}
            const cell=&r.row(index)[column];
            if(cell.*==.null_value) continue;
            var buffer:[DB.Io.format_bytes]u8=undefined;
            const text=formatted(cell,&buffer) catch "?";
            @memcpy(joined[len..][0..text.len],text);len+=text.len;
        }
        assertions+=1;
        if(!std.mem.eql(u8,joined[0..len],line)) fail(source,"row {d}: '{s}', expected '{s}'",.{index,joined[0..len],line});
    }
}
/// The statement fails with `wanted` (and PostgreSQL's message when given).
fn rejects(source:[]const u8,wanted:anyerror,message:?[]const u8) void {
    assertions+=1;
    if(db.execute(source,&r)) |_| {
        return fail(source,"accepted, expected {s}",.{@errorName(wanted)});
    } else |err| {
        if(err!=wanted) return fail(source,"{s}, expected {s}",.{@errorName(err),@errorName(wanted)});
        if(message) |text| {
            assertions+=1;
            const actual=if(db.messages.describes(err)) db.messages.text(.message) else "";
            if(!std.mem.eql(u8,actual,text)) fail(source,"message '{s}', expected '{s}'",.{actual,text});
        }
    }
}
fn setup(statements:[]const []const u8) void {
    for(statements) |statement| _=run(statement);
}

// Deterministic test hooks: a counter-driven entropy source and a clock
// that advances a millisecond per reading.
var entropy_counter:u8=0;
fn testEntropy(out:[]u8) bool {
    for(out) |*byte| {entropy_counter+%=37;byte.*=entropy_counter;}
    return true;
}
var fake_us:i64=838_000_000_000_000;
fn testClock() ?i64 {
    fake_us+=1000;
    return fake_us;
}
fn begin(name:[]const u8) usize {
    section=name;db=.{};r=.{};
    db.session.entropy=&testEntropy;
    db.session.clock=&testClock;
    return failures;
}
fn report(name:[]const u8,before:usize) void {
    std.debug.print("section {s}: {s}\n",.{name,if(failures==before) "pass" else "FAIL"});
}

// ---- U-08: hashes and encodings ----------------------------------------------

fn hashes() void {
    const before=begin("hashes");
    value("SELECT md5('a')",25,"0cc175b9c0f1b6a831c399e269772661");
    value("SELECT md5('')",25,"d41d8cd98f00b204e9800998ecf8427e");
    value("SELECT md5('\\x00ff'::bytea)",25,"d07d34efac6328007ad67c7e0a985e00");
    value("SELECT md5(NULL)",25,null);
    value("SELECT sha224('abc')",17,"\\x23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7");
    value("SELECT sha256('abc'::bytea)",17,"\\xba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    value("SELECT sha384('')",17,"\\x38b060a751ac96384cd9327eb1b1e36a21fdb71114be07434c0cc7bf63f6e1da274edebfe76f65fbd51ad2f14898b95b");
    value("SELECT sha512('abc')",17,"\\xddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f");
    rejects("SELECT sha256('abc'::text)",error.UndefinedFunction,null);
    value("SELECT encode(sha256('a'),'hex')",25,"ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb");
    value("SELECT encode('\\x0001ff'::bytea,'hex')",25,"0001ff");
    value("SELECT encode('hello'::bytea,'base64')",25,"aGVsbG8=");
    value("SELECT encode('\\x00'::bytea,'escape')",25,"\\000");
    value("SELECT encode('a\\\\b'::bytea,'ESCAPE')",25,"a\\\\b");
    value("SELECT encode(repeat('x',60)::bytea,'base64')",25,"eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4eHh4\neHh4");
    value("SELECT decode('0001FF','hex')",17,"\\x0001ff");
    value("SELECT decode('aGVsbG8=','base64')",17,"\\x68656c6c6f");
    value("SELECT decode('a\\134b\\000','escape')",17,"\\x615c6200");
    value("SELECT decode('  aGVs bG8= ','base64')",17,"\\x68656c6c6f");
    rejects("SELECT decode('abc','hex')",error.InvalidParameterValue,"invalid hexadecimal data: odd number of digits");
    rejects("SELECT decode('zz','hex')",error.InvalidParameterValue,"invalid hexadecimal digit: \"z\"");
    rejects("SELECT decode('a','base64')",error.InvalidParameterValue,"invalid base64 end sequence");
    rejects("SELECT decode('a===','base64')",error.InvalidParameterValue,"unexpected \"=\" while decoding base64 sequence");
    rejects("SELECT decode('a!','base64')",error.InvalidParameterValue,"invalid symbol \"!\" found while decoding base64 sequence");
    rejects("SELECT encode('a','foo')",error.InvalidParameterValue,"unrecognized encoding: \"foo\"");
    rejects("SELECT decode('a','base64url')",error.InvalidParameterValue,"unrecognized encoding: \"base64url\"");
    report("hashes",before);
}

// ---- U-08: format(), quoting, counting -----------------------------------------

fn formats() void {
    const before=begin("format");
    row("SELECT format('%s|%I|%L','a b','A b','it''s'), format('%L',NULL), format('%s',NULL), format('%I','abc')",&.{"a b|\"A b\"|'it''s'","NULL","","abc"});
    row("SELECT format('%2$s %1$s','a','b'), format('%-5s|','ab'), format('%5s|','ab'), format('%*s|',4,'x'), format('%-*s|',4,'x')",&.{"b a","ab   |","   ab|","   x|","x   |"});
    row("SELECT format('|%1$*2$s|','foo',10,'bar'), format('|%*s|%s|',4,'a','b'), format('|%3$*2$s|','a',5,'c'), format('%s',1.5::float8), format('%L',true)",&.{"|       foo|","|   a|b|","|    c|","1.5","'t'"});
    rejects("SELECT format('|%*2$s|','x',3)",error.InvalidParameterValue,"too few arguments for format()");
    row("SELECT format('%%'), format('abc'), format(NULL), format('%s %s',1,2.5), format('%s',ARRAY[1,2]), format('%s',true)",&.{"%","abc",null,"1 2.5","{1,2}","t"});
    row("SELECT format('%s %3$s',1,2,3), format('%1$s %s',1,2)",&.{"1 3","1 2"});
    row("SELECT format('%s',VARIADIC ARRAY['a','b']), format('%2$s',VARIADIC ARRAY['a','b'])",&.{"a","b"});
    value("SELECT format('%s,%s',VARIADIC ARRAY[1,2])",25,"1,2");
    value("SELECT format('%*s|',-3,'x')",25,"x  |");
    rejects("SELECT format('%s')",error.InvalidParameterValue,"too few arguments for format()");
    rejects("SELECT format('%x',1)",error.InvalidParameterValue,"unrecognized format() type specifier \"x\"");
    rejects("SELECT format('%0$s',1)",error.InvalidParameterValue,"format specifies argument 0, but arguments are numbered from 1");
    rejects("SELECT format('%1$',1)",error.InvalidParameterValue,"unterminated format() type specifier");
    rejects("SELECT format('abc%')",error.InvalidParameterValue,"unterminated format() type specifier");
    rejects("SELECT format('%I',NULL)",error.NullValueNotAllowed,"null values cannot be formatted as an SQL identifier");
    row("SELECT quote_nullable(NULL), quote_nullable('a''b'), quote_nullable(42), quote_nullable('a\\b')",&.{"NULL","'a''b'","'42'","E'a\\\\b'"});
    row("SELECT num_nulls(1,NULL,'a'::text), num_nonnulls(1,NULL,2), num_nulls(VARIADIC ARRAY[1,NULL]), num_nulls(VARIADIC NULL::int[])",&.{"1","2","1",null});
    rejects("SELECT num_nulls()",error.UndefinedFunction,null);
    report("format",before);
}

// ---- U-08: intervals, JSON helpers ---------------------------------------------

fn intervalsJson() void {
    const before=begin("intervals-json");
    row("SELECT make_interval(1,2,3,4,5,6,7.5), make_interval(days => 10), make_interval(), make_interval(secs => 1.25), make_interval(hours=>-1)",&.{"1 year 2 mons 25 days 05:06:07.5","10 days","00:00:00","00:00:01.25","-01:00:00"});
    value("SELECT make_interval(1, months => 2)",1186,"1 year 2 mons");
    rejects("SELECT make_interval(2147483647)",error.DatetimeFieldOverflow,null);
    row("SELECT array_to_json(ARRAY[1,2]), array_to_json(ARRAY[[1,2],[3,4]]), array_to_json(ARRAY['a','b\"']), array_to_json(ARRAY[1,2],true), array_to_json('{}'::int[]), array_to_json(ARRAY[NULL::int])",&.{"[1,2]","[[1,2],[3,4]]","[\"a\",\"b\\\"\"]","[1,\n 2]","[]","[null]"});
    row("SELECT json_typeof('1'), json_typeof('\"a\"'), json_typeof('{}'), json_typeof('[]'), json_typeof('null'), json_typeof(' true '), json_typeof(NULL)",&.{"number","string","object","array","null","boolean",null});
    row("SELECT json_array_length('[1,2,[3]]'), jsonb_array_length('[]')",&.{"3","0"});
    rejects("SELECT json_array_length('{}')",error.InvalidParameterValue,"cannot get array length of a non-array");
    rejects("SELECT json_array_length('1')",error.InvalidParameterValue,"cannot get array length of a scalar");
    row("SELECT jsonb_extract_path('{\"a\":{\"b\":[1,2]}}','a','b','1'), jsonb_extract_path_text('{\"a\":{\"b\":\"x\"}}','a','b'), json_extract_path('{\"a\": {\"b\" : 1 } }','a'), json_extract_path_text('{\"a\":\"x\\ny\"}','a'), jsonb_extract_path('{\"a\":1}','b')",&.{"2","x","{\"b\" : 1 }","x\ny",null});
    row("SELECT jsonb_extract_path('{\"a\":1}', VARIADIC ARRAY['a']), jsonb_extract_path('{\"a\":1}', NULL), jsonb_extract_path('[1,2]','-1')",&.{"1",null,"2"});
    rejects("SELECT jsonb_extract_path('{\"a\":1}')",error.UndefinedFunction,null);
    report("intervals-json",before);
}

// ---- U-08: random, UUIDs, sleeping, transaction ids ------------------------------

fn randoms() void {
    const before=begin("random");
    _=run("SELECT setseed(0.5)");
    row("SELECT random(), random(), random()",&.{"0.9851677175347999","0.825301858027981","0.12974610012450416"});
    _=run("SELECT setseed(0)");
    value("SELECT random()",701,"0.8702553105818676");
    _=run("SELECT setseed(-1)");
    value("SELECT random()",701,"0.725656831544149");
    _=run("SELECT setseed(1)");
    value("SELECT random()",701,"0.3978842227698167");
    rejects("SELECT setseed(1.5)",error.InvalidParameterValue,"setseed parameter 1.5 is out of allowed range [-1,1]");
    rejects("SELECT setseed(2)",error.InvalidParameterValue,"setseed parameter 2 is out of allowed range [-1,1]");
    rejects("SELECT setseed(-1.0000001)",error.InvalidParameterValue,"setseed parameter -1 is out of allowed range [-1,1]");
    _=run("SELECT setseed(0.25)");
    row("SELECT random(1,10), random(-5,5), random(1::bigint,1000000000000)",&.{"4","-2","168944648232"});
    _=run("SELECT setseed(0.25)");
    value("SELECT random_normal()",701,"-0.6426370410475342");
    rejects("SELECT random(10,1)",error.InvalidParameterValue,"lower bound must be less than or equal to upper bound");
    rejects("SELECT random(1.5,'NaN')",error.InvalidParameterValue,"upper bound cannot be NaN");
    row("SELECT random(5,5), random(5.0,5.0)",&.{"5","5.0"});
    value("SELECT pg_typeof(random(1.5,2.25))",2206,"numeric");
    value("SELECT random() < 1.0 AND random() >= 0",16,"t");
    value("SELECT pg_typeof(setseed(0.1))",2206,"void");
    // gen_random_uuid / uuidv7: version and variant bits, monotonic v7.
    row("SELECT length(gen_random_uuid()::text), uuid_extract_version(gen_random_uuid()), uuid_extract_version(uuidv4()), uuid_extract_version(uuidv7())",&.{"36","4","4","7"});
    value("SELECT uuidv7() < uuidv7()",16,"t");
    value("SELECT uuidv7('1 day') > uuidv7()",16,"t");
    row("SELECT uuid_extract_version('00000000-0000-0000-0000-000000000000'), uuid_extract_timestamp('017f22e2-79b0-7cc3-98c4-dc0c0c07398f')",&.{null,"2022-02-22 19:22:22+00"});
    row("SELECT uuid_extract_version('5a7f8e4c-0000-1000-8000-000000000000'), uuid_extract_timestamp('5a7f8e4c-0000-1000-8000-000000000000'), uuid_extract_version('5a7f8e4c-0000-1000-c000-000000000000')",&.{"1","1582-10-15 00:02:31.830894+00",null});
    // A column default: one value per row.
    setup(&.{"CREATE TABLE u(id uuid PRIMARY KEY DEFAULT gen_random_uuid(), n int)","INSERT INTO u(n) VALUES (1),(2),(3)"});
    value("SELECT count(DISTINCT id) FROM u",20,"3");
    value("SELECT count(*) FROM u WHERE uuid_extract_version(id) = 4",20,"3");
    // No strong random source: XX000 as PostgreSQL without one.
    db.session.entropy=null;
    rejects("SELECT gen_random_uuid()",error.InternalError,"could not generate random values");
    db.session.entropy=&testEntropy;
    row("SELECT pg_sleep(0), pg_sleep(-1), pg_sleep(NULL), pg_typeof(pg_sleep(0))",&.{"","",null,"void"});
    row("SELECT pg_sleep(0.01), pg_sleep_for('10 ms'), pg_sleep_until('2000-01-01 00:00:00+00')",&.{"","",""});
    row("SELECT pg_typeof(txid_current()), pg_typeof(pg_current_xact_id()), txid_current_if_assigned() IS NULL",&.{"bigint","xid8","f"});
    row("SELECT txid_current_if_assigned() IS NULL, txid_current() = txid_current(), txid_current_if_assigned() IS NOT NULL, pg_current_xact_id()::text::bigint = txid_current()",&.{"t","t","t","t"});
    report("random",before);
}

// Relative delays use elapsed time even when wall time is corrected. These
// hooks deliberately jump wall time and return early from a sleep operation;
// no host timing tolerance can hide an early SQL completion.
var sleep_wall_us:i64=0;
var sleep_elapsed_ns:i64=0;
var sleep_jump_us:i64=0;
var sleep_calls:usize=0;
var sleep_short_first:bool=false;
var sleep_max_request:u64=0;
fn sleepWall() ?i64 { return sleep_wall_us; }
fn sleepMonotonic() i64 { return sleep_elapsed_ns; }
fn sleepPause(us:u64) void {
    sleep_calls+=1;
    sleep_max_request=@max(sleep_max_request,us);
    const advanced:i64=@intCast(if(sleep_short_first and sleep_calls==1) us/2 else us);
    sleep_elapsed_ns+=advanced*1000;
    sleep_wall_us+=advanced;
    if(sleep_calls==1) sleep_wall_us+=sleep_jump_us;
}
fn sleepCancel(_: ?*anyopaque) sql.Error!void {
    if(sleep_calls!=0) return error.QueryCanceled;
}
fn resetSleep(jump:i64,short:bool) void {
    sleep_wall_us=0;sleep_elapsed_ns=0;sleep_calls=0;
    sleep_jump_us=jump;sleep_short_first=short;sleep_max_request=0;
    db.session.clock=&sleepWall;
    db.session.monotonic_clock=&sleepMonotonic;
    db.session.sleep=&sleepPause;
}
fn relativeSleeps() void {
    const before=begin("relative-sleeps");
    for([_]i64{-100000,100000}) |jump| {
        for([_]bool{false,true}) |short| {
            for([_][]const u8{"SELECT pg_sleep(0.02)","SELECT pg_sleep_for('20 ms')"}) |source| {
                resetSleep(jump,short);
                value(source,2278,"");
                check(source,sleep_elapsed_ns==20000000);
                check(source,sleep_max_request<=10000);
                check(source,sleep_calls>=2);
            }
        }
    }
    resetSleep(100000,false);
    value("SELECT pg_sleep(0.0000001)",2278,"");
    check("positive sub-microsecond delay rounds up",sleep_elapsed_ns==1000);
    resetSleep(0,false);
    row("SELECT pg_sleep(0),pg_sleep(-1),pg_sleep(NULL)",&.{"","",null});
    check("nonpositive/null delays do not sleep",sleep_calls==0);
    for([_]i64{-100000,100000}) |jump| {
        resetSleep(jump,false);
        value("SELECT pg_sleep_until('2000-01-01 00:00:00.020+00')",2278,"");
        check("absolute deadline is reached",sleep_wall_us>=20000);
        check("absolute delay follows wall time",sleep_elapsed_ns==if(jump<0) @as(i64,120000000) else @as(i64,10000000));
    }
    resetSleep(100000,false);
    var control:sql.ExecutionControl=.{.poll=&sleepCancel,.poll_interval=1};
    db.session.control=&control;
    rejects("SELECT pg_sleep(1000000000000)",error.QueryCanceled,null);
    db.session.control=null;
    check("huge relative delay remains cancellable",sleep_calls==1 and sleep_elapsed_ns==10000000);
    value("SELECT 1",23,"1");
    report("relative-sleeps",before);
}

// ---- U-08: the built-ins in DDL (defaults, generated columns, indexes, views) --

fn builtinDdl() void {
    const before=begin("builtin-ddl");
    setup(&.{
        "CREATE TABLE t4(id uuid DEFAULT gen_random_uuid(), a text, h text GENERATED ALWAYS AS (md5(a)) STORED, j jsonb)",
        "CREATE INDEX t4_md5 ON t4 (md5(a))",
        "CREATE VIEW v4 AS SELECT md5(a) AS m, encode(sha256(a::bytea),'hex') AS s, format('%s-%s', a, 1) AS f, random() AS r FROM t4",
        "CREATE VIEW v5 AS SELECT jsonb_extract_path_text(j,'k') AS k FROM t4",
        "INSERT INTO t4(a, j) VALUES ('x','{\"k\":\"v\"}')",
    });
    rows("SELECT pg_get_expr(adbin, adrelid) FROM pg_attrdef WHERE adrelid='t4'::regclass ORDER BY adnum",&.{"gen_random_uuid()","md5(a)"});
    rows("SELECT column_name, column_default, generation_expression FROM information_schema.columns WHERE table_name='t4' ORDER BY ordinal_position",&.{"id|gen_random_uuid()|","a||","h||md5(a)","j||"});
    value("SELECT pg_get_indexdef('t4_md5'::regclass)",25,"CREATE INDEX t4_md5 ON public.t4 USING btree (md5(a))");
    row("SELECT h, (SELECT k FROM v5) FROM t4",&.{"9dd4e461268c8034f5c8564e155c67a6","v"});
    value("SELECT count(*) FROM t4 WHERE md5(a) = '9dd4e461268c8034f5c8564e155c67a6'",20,"1");
    value("SELECT pg_get_viewdef('v4'::regclass)",25," SELECT md5(a) AS m,\n    encode(sha256((a)::bytea), 'hex'::text) AS s,\n    format('%s-%s'::text, a, 1) AS f,\n    random() AS r\n   FROM t4;");
    rows("SELECT proname, provolatile, proisstrict, prorettype FROM pg_proc WHERE proname IN ('md5','gen_random_uuid','format','setseed','uuidv7') ORDER BY oid",&.{"setseed|v|t|2278","md5|i|t|25","md5|i|t|25","gen_random_uuid|v|t|2950","format|s|f|25","format|s|f|25","uuidv7|v|t|2950","uuidv7|v|t|2950"});
    report("builtin-ddl",before);
}

// ---- U-13: JSON set-returning functions and string_to_table --------------------

fn jsonSets() void {
    const before=begin("json-sets");
    rows("SELECT * FROM jsonb_array_elements('[1,\"a\",null,{\"b\":2}]')",&.{"1","\"a\"","null","{\"b\": 2}"});
    value("SELECT pg_typeof(value) FROM jsonb_array_elements('[1]')",2206,"jsonb");
    rows("SELECT * FROM jsonb_array_elements('[1,2]') AS e",&.{"1","2"});
    check("column value",std.mem.eql(u8,r.column_names[0].slice(),"value"));
    rows("SELECT v FROM jsonb_array_elements('[1,2]') AS e(v)",&.{"1","2"});
    rows("SELECT * FROM jsonb_array_elements_text('[1,\"a\",null,{\"b\":2}]')",&.{"1","a","","{\"b\": 2}"});
    rows("SELECT value IS NULL FROM jsonb_array_elements_text('[null]')",&.{"t"});
    rows("SELECT * FROM json_array_elements('[1, \"a\" ,null,{\"b\" : 2}]')",&.{"1","\"a\"","null","{\"b\" : 2}"});
    rows("SELECT * FROM json_array_elements_text('[1, \"a\\nb\" ,null]')",&.{"1","a\nb",""});
    rows("SELECT * FROM jsonb_each('{\"b\":2,\"a\":{\"c\":1},\"n\":null}')",&.{"a|{\"c\": 1}","b|2","n|null"});
    rows("SELECT * FROM jsonb_each_text('{\"b\":2,\"a\":{\"c\":1},\"n\":null,\"s\":\"x\"}')",&.{"a|{\"c\": 1}","b|2","n|","s|x"});
    rows("SELECT * FROM json_each('{\"b\":2, \"a\" : {\"c\":1},\"b\":3}')",&.{"b|2","a|{\"c\":1}","b|3"});
    rows("SELECT * FROM json_each_text('{\"b\":\"x\\\"y\",\"n\":null}')",&.{"b|x\"y","n|"});
    rows("SELECT * FROM jsonb_object_keys('{\"b\":1,\"a\":2}')",&.{"a","b"});
    check("column jsonb_object_keys",std.mem.eql(u8,r.column_names[0].slice(),"jsonb_object_keys"));
    rows("SELECT * FROM jsonb_object_keys('{\"b\":1,\"a\":2}') AS k",&.{"a","b"});
    check("column k",std.mem.eql(u8,r.column_names[0].slice(),"k"));
    rows("SELECT * FROM json_object_keys('{\"b\":1,\"a\":2,\"b\":3}')",&.{"b","a","b"});
    rows("SELECT jsonb_array_elements('[1,2]'), jsonb_array_elements_text('[\"x\",\"y\",\"z\"]')",&.{"1|x","2|y","|z"});
    rows("SELECT jsonb_each('{\"a\":1,\"b\":\"x\"}')",&.{"(a,1)","(b,\"\"\"x\"\"\")"});
    rows("SELECT json_each_text('{\"a\":1,\"b\":\"x\"}')",&.{"(a,1)","(b,x)"});
    // Their OUT key / value as fields of the select-list record.
    rows("SELECT (jsonb_each('{\"a\":1,\"b\":\"x\"}')).*",&.{"a|1","b|\"x\""});
    check("column key",std.mem.eql(u8,r.column_names[0].slice(),"key") and std.mem.eql(u8,r.column_names[1].slice(),"value"));
    rows("SELECT (json_each_text('{\"a\":1}')).value",&.{"1"});
    rejects("SELECT (json_each('{\"a\":1}')).nosuch",error.ColumnNotFound,"could not identify column \"nosuch\" in record data type");
    rows("SELECT jsonb_object_keys('{\"a\":1,\"b\":2}')",&.{"a","b"});
    rejects("SELECT * FROM jsonb_array_elements('{\"a\":1}')",error.InvalidParameterValue,"cannot extract elements from an object");
    rejects("SELECT * FROM jsonb_array_elements('1')",error.InvalidParameterValue,"cannot extract elements from a scalar");
    rejects("SELECT * FROM jsonb_each('[1]')",error.InvalidParameterValue,"cannot call jsonb_each on a non-object");
    rejects("SELECT * FROM jsonb_each_text('1')",error.InvalidParameterValue,"cannot call jsonb_each_text on a non-object");
    rejects("SELECT * FROM jsonb_object_keys('[1]')",error.InvalidParameterValue,"cannot call jsonb_object_keys on an array");
    rejects("SELECT * FROM jsonb_object_keys('1')",error.InvalidParameterValue,"cannot call jsonb_object_keys on a scalar");
    rejects("SELECT * FROM json_array_elements('{\"a\":1}')",error.InvalidParameterValue,"cannot call json_array_elements on a non-array");
    rejects("SELECT * FROM json_array_elements('1')",error.InvalidParameterValue,"cannot call json_array_elements on a scalar");
    rejects("SELECT * FROM json_each('[1]')",error.InvalidParameterValue,"cannot deconstruct an array as an object");
    rejects("SELECT * FROM json_each('1')",error.InvalidParameterValue,"cannot deconstruct a scalar");
    rejects("SELECT * FROM json_object_keys('1')",error.InvalidParameterValue,"cannot call json_object_keys on a scalar");
    rows("SELECT * FROM jsonb_array_elements(NULL)",&.{});
    rows("SELECT * FROM jsonb_array_elements('[]')",&.{});
    rows("SELECT * FROM jsonb_to_record('{\"a\":1,\"b\":\"x\",\"c\":[1,2],\"d\":{\"e\":1},\"f\":\"2020-01-01\"}') AS x(a int, b text, c int[], d jsonb, f date, g text)",&.{"1|x|{1,2}|{\"e\": 1}|2020-01-01|"});
    rows("SELECT * FROM jsonb_to_recordset('[{\"a\":1,\"b\":\"x\"},{\"a\":2,\"b\":null},{\"c\":3}]') AS x(a int, b text)",&.{"1|x","2|","|"});
    rows("SELECT * FROM json_to_record('{\"a\":\"1.5\",\"b\":true}') AS x(a numeric, b boolean)",&.{"1.5|t"});
    rows("SELECT * FROM json_to_recordset('[{\"a\":1},{\"a\":2}]') AS x(a int)",&.{"1","2"});
    rows("SELECT * FROM jsonb_to_record('{\"a\":[1,2],\"b\":{\"x\":1},\"c\":\"t\",\"d\":1.5}') AS x(a text, b text, c boolean, d text)",&.{"[1, 2]|{\"x\": 1}|t|1.5"});
    rows("SELECT * FROM json_to_record('{\"a\":[1, 2],\"b\":{\"x\" : 1},\"c\":\"t\"}') AS x(a text, b text, c boolean)",&.{"[1, 2]|{\"x\" : 1}|t"});
    rows("SELECT * FROM jsonb_to_record('{\"a\":[[1,2],[3,4]],\"b\":[\"x\",\"y z\",null]}') AS x(a int[], b text[])",&.{"{{1,2},{3,4}}|{x,\"y z\",NULL}"});
    rows("SELECT * FROM jsonb_to_record('{\"a\":\"{1,2}\"}') AS x(a int[])",&.{"{1,2}"});
    rows("SELECT * FROM json_to_record('{\"a\":1,\"b\": [1, 2] }') AS x(a jsonb, b json)",&.{"1|[1, 2]"});
    rows("SELECT * FROM jsonb_to_record(NULL) AS x(a int)",&.{""});
    rows("SELECT * FROM jsonb_to_recordset(NULL) AS x(a int)",&.{});
    rejects("SELECT * FROM jsonb_to_record('{\"a\":\"x\"}') AS x(a int)",error.InvalidTextRepresentation,null);
    rejects("SELECT * FROM jsonb_to_record('{\"a\":{\"b\":1}}') AS x(a int[])",error.InvalidTextRepresentation,"expected JSON array");
    rejects("SELECT * FROM jsonb_to_record('{\"a\":\"abcd\"}') AS x(a varchar(2))",error.StringDataRightTruncation,null);
    rejects("SELECT * FROM jsonb_to_record('{\"a\":1}')",error.Syntax,"a column definition list is required for functions returning \"record\"");
    rejects("SELECT * FROM jsonb_array_elements('[1]') AS x(a int)",error.Syntax,"a column definition list is only allowed for functions returning \"record\"");
    rejects("SELECT * FROM jsonb_to_recordset('{\"a\":1}') AS x(a int)",error.InvalidParameterValue,"cannot call jsonb_to_recordset on a non-array");
    rejects("SELECT * FROM jsonb_to_recordset('[1]') AS x(a int)",error.InvalidParameterValue,"argument of jsonb_to_recordset must be an array of objects");
    rejects("SELECT * FROM jsonb_to_record('[1]') AS x(a int)",error.InvalidParameterValue,"cannot call populate_composite on an array");
    rejects("SELECT * FROM json_to_recordset('{\"a\":1}') AS x(a int)",error.InvalidParameterValue,"cannot call json_to_recordset on an object");
    setup(&.{"CREATE TYPE jp AS (a int, b text)"});
    rows("SELECT * FROM jsonb_populate_record(NULL::jp, '{\"a\":5,\"b\":\"q\",\"z\":1}')",&.{"5|q"});
    rows("SELECT * FROM jsonb_populate_record(ROW(1,'base')::jp, '{\"a\":5}')",&.{"5|base"});
    rows("SELECT * FROM jsonb_populate_recordset(NULL::jp, '[{\"a\":1},{\"b\":\"x\"}]')",&.{"1|","|x"});
    rows("SELECT * FROM json_populate_record(NULL::jp, '{\"a\":\"7\"}')",&.{"7|"});
    rows("SELECT c1, c2 FROM jsonb_populate_record(NULL::jp, '{\"a\":5,\"b\":\"q\"}') AS x(c1, c2)",&.{"5|q"});
    rows("SELECT * FROM string_to_table('a,b,,c', ','), string_to_table('x', NULL) AS s2",&.{"a|x","b|x","|x","c|x"});
    rows("SELECT string_to_table('a|b|N', '|', 'N') IS NULL",&.{"f","f","t"});
    rows("SELECT * FROM string_to_table('abc', '')",&.{"abc"});
    rows("SELECT * FROM string_to_table(NULL, ',')",&.{});
    setup(&.{"CREATE TABLE jt(id int, doc jsonb)","INSERT INTO jt VALUES (1,'{\"tags\":[\"a\",\"b\"],\"m\":{\"x\":1}}'),(2,'{\"tags\":[],\"m\":{}}'),(3,'{\"tags\":[\"c\"]}')"});
    rows("SELECT id, t FROM jt, jsonb_array_elements_text(doc->'tags') AS t ORDER BY 1,2",&.{"1|a","1|b","3|c"});
    rows("SELECT id, k, v FROM jt CROSS JOIN LATERAL jsonb_each(doc->'m') AS e(k, v) ORDER BY 1",&.{"1|x|1"});
    rows("SELECT id, jsonb_array_elements_text(doc->'tags') FROM jt ORDER BY 1, 2",&.{"1|a","1|b","3|c"});
    rows("SELECT id, e.value FROM jt LEFT JOIN LATERAL jsonb_array_elements(doc->'tags') e ON true ORDER BY 1, 2",&.{"1|\"a\"","1|\"b\"","2|","3|\"c\""});
    rows("SELECT * FROM jsonb_array_elements('[1,2]') WITH ORDINALITY",&.{"1|1","2|2"});
    rows("SELECT * FROM jsonb_each('{\"a\":1}') WITH ORDINALITY AS t(k,v,n)",&.{"a|1|1"});
    rows("SELECT count(*) FROM jt, jsonb_array_elements(doc->'tags') WHERE value = '\"a\"'",&.{"1"});
    report("json-sets",before);
}

// ---- U-10: unique partial and expression indexes ---------------------------------

fn uniquePartial() void {
    const before=begin("unique-partial");
    setup(&.{
        "CREATE TABLE pu(id int primary key, email text, deleted_at timestamptz, status text, doc jsonb)",
        "CREATE UNIQUE INDEX pu_live ON pu(email) WHERE deleted_at IS NULL",
        "INSERT INTO pu VALUES (1,'a','2020-01-01',NULL,NULL),(2,'a','2020-01-02',NULL,NULL),(3,'a',NULL,NULL,NULL)",
    });
    rejects("INSERT INTO pu VALUES (4,'a',NULL,NULL,NULL)",error.PrimaryKeyViolation,"duplicate key value violates unique constraint \"pu_live\"");
    rejects("UPDATE pu SET deleted_at = NULL WHERE id = 1",error.PrimaryKeyViolation,"duplicate key value violates unique constraint \"pu_live\"");
    _=run("INSERT INTO pu VALUES (5,'a',NULL,NULL,NULL) ON CONFLICT (email) WHERE deleted_at IS NULL DO NOTHING");
    check("on conflict do nothing",r.affected_rows==0);
    rejects("INSERT INTO pu VALUES (5,'a',NULL,NULL,NULL) ON CONFLICT (email) DO NOTHING",error.InvalidColumnReference,null);
    _=run("INSERT INTO pu VALUES (5,'a',NULL,NULL,NULL) ON CONFLICT (email) WHERE deleted_at IS NULL DO UPDATE SET status = 'dup'");
    rows("SELECT id, status FROM pu ORDER BY id",&.{"1|","2|","3|dup"});
    setup(&.{"UPDATE pu SET deleted_at = '2021-01-01' WHERE id = 3","INSERT INTO pu VALUES (6,'a',NULL,NULL,NULL)"});
    value("SELECT count(*) FROM pu WHERE deleted_at IS NULL",20,"1");
    setup(&.{"CREATE UNIQUE INDEX pu_status ON pu(email) WHERE status = 'active' AND deleted_at IS NULL","INSERT INTO pu VALUES (7,'b',NULL,'active',NULL),(8,'b','2020-01-01','active',NULL)"});
    rejects("INSERT INTO pu VALUES (9,'b',NULL,'active',NULL)",error.PrimaryKeyViolation,"duplicate key value violates unique constraint \"pu_live\"");
    setup(&.{"CREATE UNIQUE INDEX pu_doc ON pu((doc->>'k'))","INSERT INTO pu VALUES (10,'c',NULL,NULL,'{\"k\":\"x\"}')"});
    rejects("INSERT INTO pu VALUES (11,'c','2020-01-01',NULL,'{\"k\":\"x\"}')",error.PrimaryKeyViolation,"duplicate key value violates unique constraint \"pu_doc\"");
    setup(&.{"CREATE UNIQUE INDEX pu_trim ON pu(btrim(status)) WHERE id > 100"});
    rejects("INSERT INTO pu VALUES (101,'d',NULL,' t ',NULL),(102,'d','2020-01-01','t',NULL)",error.PrimaryKeyViolation,"duplicate key value violates unique constraint \"pu_trim\"");
    // BuildIndexValueDescription: an expression key's deparsed text and value (PostgreSQL 18.7).
    assertions+=1;
    if(!std.mem.eql(u8,db.messages.text(.detail),"Key (btrim(status))=(t) already exists.")) fail("pu_trim detail","detail '{s}'",.{db.messages.text(.detail)});
    setup(&.{"DROP INDEX pu_trim","DROP INDEX pu_doc"});
    rejects("CREATE UNIQUE INDEX pu_dup ON pu(email)",error.PrimaryKeyViolation,null);
    rows("SELECT indexdef FROM pg_indexes WHERE indexname IN ('pu_live','pu_status') ORDER BY 1",&.{"CREATE UNIQUE INDEX pu_live ON public.pu USING btree (email) WHERE (deleted_at IS NULL)","CREATE UNIQUE INDEX pu_status ON public.pu USING btree (email) WHERE ((status = 'active'::text) AND (deleted_at IS NULL))"});
    // A rolled-back duplicate leaves the index usable; md5 elements.
    setup(&.{"CREATE TABLE pm(id int, body text)","CREATE UNIQUE INDEX pm_md5 ON pm(md5(body))","INSERT INTO pm VALUES (1,'x')"});
    rejects("INSERT INTO pm VALUES (2,'x')",error.PrimaryKeyViolation,"duplicate key value violates unique constraint \"pm_md5\"");
    setup(&.{"INSERT INTO pm VALUES (3,'y')"});
    value("SELECT count(*) FROM pm",20,"2");
    // create_index.out (concur_exprs_tab): boolean to text in a unique
    // index's predicate.
    setup(&.{"CREATE TABLE pb(c1 int, c2 boolean)","INSERT INTO pb VALUES (5, false), (7, true)","CREATE UNIQUE INDEX pb_pg ON pb ((1 / c1)) WHERE ('-H') >= (c2::TEXT) COLLATE \"C\"","CREATE UNIQUE INDEX pb_pred ON pb ((1 / c1)) WHERE ('g') >= (c2::TEXT) COLLATE \"C\""});
    rejects("INSERT INTO pb VALUES (6, false)",error.PrimaryKeyViolation,"duplicate key value violates unique constraint \"pb_pred\"");
    setup(&.{"INSERT INTO pb VALUES (6, true)"});
    // Durability: the change log carries a unique partial index; a
    // replica rebuilt from it enforces the same predicate.
    replica=.{};
    db=.{};
    for ([_][]const u8{
        "CREATE TABLE lp(id int primary key, email text, deleted_at date)",
        "CREATE UNIQUE INDEX lp_live ON lp(email) WHERE deleted_at IS NULL",
        "INSERT INTO lp VALUES (1,'a',NULL),(2,'a','2020-01-01')",
    }) |source| {
        var record:[4096]u8=undefined;var used:usize=0;
        db.executeChanges(source,&r,&record,&used,null,null) catch |err| {fail(source,"{s}",.{@errorName(err)});continue;};
        replica.applyChangeRecord(record[0..used],&replay_scratch) catch |err| fail(source,"replay {s}",.{@errorName(err)});
    }
    replica.execute("INSERT INTO lp VALUES (3,'a','2021-01-01')",&r) catch |err| fail("replica insert deleted","{s}",.{@errorName(err)});
    assertions+=1;
    if(replica.execute("INSERT INTO lp VALUES (4,'a',NULL)",&r)) |_| fail("replica insert live","accepted",.{}) else |err| {
        if(err!=error.PrimaryKeyViolation) fail("replica insert live","{s}",.{@errorName(err)});
    }
    report("unique-partial",before);
}

// ---- U-07: operator classes and access methods -----------------------------------

fn indexKinds() void {
    const before=begin("index-kinds");
    setup(&.{
        "CREATE TABLE ix(id bigint, username varchar(150), slug text, tags text[], doc jsonb)",
        "CREATE TABLE iy(id bigint, doc jsonb, tsv tsvector, r int4range)",
        "CREATE TABLE iz(id bigint, slug text, code char(3), body text, tags text[])",
        "CREATE INDEX ix_u ON ix(username varchar_pattern_ops)",
        "CREATE INDEX ix_s ON ix(slug text_pattern_ops DESC)",
        "CREATE INDEX ix_t ON ix USING gin(tags)",
        "CREATE INDEX ix_d ON ix USING gin(doc jsonb_path_ops)",
        "CREATE INDEX iy_d2 ON iy USING gin(doc)",
        "CREATE INDEX iy_v ON iy USING gin(tsv)",
        "CREATE INDEX iy_b ON iy USING brin(id)",
        "CREATE INDEX iy_r ON iy USING gist(r)",
        "CREATE INDEX iz_sp ON iz USING spgist(slug)",
        "CREATE INDEX iz_c ON iz(code bpchar_pattern_ops)",
        "CREATE INDEX iz_z ON iz(slug text_ops)",
    });
    rows("SELECT indexname, indexdef FROM pg_indexes WHERE tablename IN ('ix','iy','iz') ORDER BY indexname",&.{
        "ix_d|CREATE INDEX ix_d ON public.ix USING gin (doc jsonb_path_ops)",
        "ix_s|CREATE INDEX ix_s ON public.ix USING btree (slug text_pattern_ops DESC)",
        "ix_t|CREATE INDEX ix_t ON public.ix USING gin (tags)",
        "ix_u|CREATE INDEX ix_u ON public.ix USING btree (username varchar_pattern_ops)",
        "iy_b|CREATE INDEX iy_b ON public.iy USING brin (id)",
        "iy_d2|CREATE INDEX iy_d2 ON public.iy USING gin (doc)",
        "iy_r|CREATE INDEX iy_r ON public.iy USING gist (r)",
        "iy_v|CREATE INDEX iy_v ON public.iy USING gin (tsv)",
        "iz_c|CREATE INDEX iz_c ON public.iz USING btree (code bpchar_pattern_ops)",
        "iz_sp|CREATE INDEX iz_sp ON public.iz USING spgist (slug)",
        "iz_z|CREATE INDEX iz_z ON public.iz USING btree (slug)",
    });
    rows("SELECT c.relname, c.relam, i.indclass::text FROM pg_index i JOIN pg_class c ON c.oid=i.indexrelid WHERE i.indrelid IN ('ix'::regclass,'iy'::regclass,'iz'::regclass) ORDER BY 1",&.{
        "ix_d|2742|10091","ix_s|403|4217","ix_t|2742|10064","ix_u|403|4218",
        "iy_b|3580|10098","iy_d2|2742|10090","iy_r|783|10078","iy_v|2742|10073",
        "iz_c|403|4219","iz_sp|4000|10086","iz_z|403|3126",
    });
    rows("SELECT oid, amname FROM pg_am WHERE amtype = 'i' ORDER BY oid",&.{"403|btree","405|hash","783|gist","2742|gin","3580|brin","4000|spgist"});
    rejects("CREATE INDEX iz_e1 ON iz USING gin(body)",error.UndefinedObject,"data type text has no default operator class for access method \"gin\"");
    rejects("CREATE INDEX iz_e2 ON iz USING gin(body gin_trgm_ops)",error.UndefinedObject,"operator class \"gin_trgm_ops\" does not exist for access method \"gin\"");
    rejects("CREATE INDEX iz_e3 ON iz(body foo_ops)",error.UndefinedObject,"operator class \"foo_ops\" does not exist for access method \"btree\"");
    rejects("CREATE UNIQUE INDEX iz_e4 ON iz USING gin(tags)",error.UnsupportedStatement,"access method \"gin\" does not support unique indexes");
    rejects("CREATE INDEX iz_e5 ON iz USING gin(tags DESC)",error.UnsupportedStatement,"access method \"gin\" does not support ASC/DESC options");
    rejects("CREATE INDEX iz_e6 ON iz USING gin(tags) INCLUDE (id)",error.UnsupportedStatement,"access method \"gin\" does not support included columns");
    rejects("CREATE INDEX iz_e7 ON iz USING gist(body)",error.UndefinedObject,"data type text has no default operator class for access method \"gist\"");
    rejects("CREATE INDEX iz_e8 ON iz(id jsonb_path_ops)",error.UndefinedObject,"operator class \"jsonb_path_ops\" does not exist for access method \"btree\"");
    rejects("CREATE INDEX iz_e9 ON iz USING brin(tags)",error.UndefinedObject,"data type text[] has no default operator class for access method \"brin\"");
    rejects("CREATE INDEX iz_e10 ON iz(id text_pattern_ops)",error.TypeMismatch,"operator class \"text_pattern_ops\" does not accept data type bigint");
    rejects("CREATE INDEX iz_e12 ON iz USING foo(id)",error.UndefinedObject,null);
    // create_index.out: a hash class named for the column's default.
    setup(&.{"CREATE TABLE hn (n name)","CREATE INDEX hn_n ON hn USING hash (n name_ops) WITH (fillfactor = 10)"});
    rows("SELECT i.indclass::text FROM pg_index i WHERE i.indexrelid = 'hn_n'::regclass",&.{"10029"});
    rejects("CREATE INDEX hn_e ON hn USING hash (n int4_ops)",error.TypeMismatch,"operator class \"int4_ops\" does not accept data type name");
    // btree_index.out: bpchar_ops over text (binary coercible to bpchar);
    // btree classes take no options (index_opclass_options, 22023).
    setup(&.{"CREATE INDEX iz_bp ON iz(slug bpchar_ops)"});
    rows("SELECT pg_get_indexdef('iz_bp'::regclass), (SELECT indclass::text FROM pg_index WHERE indexrelid = 'iz_bp'::regclass)",&.{"CREATE INDEX iz_bp ON public.iz USING btree (slug bpchar_ops)|10004"});
    rejects("CREATE INDEX iz_e13 ON iz(id bpchar_ops)",error.TypeMismatch,"operator class \"bpchar_ops\" does not accept data type bigint");
    rejects("CREATE INDEX iz_e14 ON iz(id int8_ops(foo=1))",error.InvalidParameterValue,"operator class int8_ops has no options");
    rejects("CREATE INDEX iz_e15 ON iz(id foo_ops(foo=1))",error.UndefinedObject,"operator class \"foo_ops\" does not exist for access method \"btree\"");
    // Queries stay exact over catalog-only indexes (they are never used).
    setup(&.{"INSERT INTO ix(id, username, slug, tags, doc) VALUES (1,'abc','x','{a,b}','{\"k\":1}'),(2,'abd','y','{c}','{\"k\":2}'),(3,'b','z','{a}',NULL)"});
    rows("SELECT id FROM ix WHERE tags @> '{a}' ORDER BY id",&.{"1","3"});
    rows("SELECT id FROM ix WHERE doc @> '{\"k\":2}' ORDER BY id",&.{"2"});
    rows("SELECT id FROM ix WHERE username LIKE 'ab%' ORDER BY id",&.{"1","2"});
    // Django's auth migration: a pattern-ops "_like" index beside UNIQUE.
    setup(&.{"CREATE TABLE auth_user(id serial PRIMARY KEY, username varchar(150) NOT NULL UNIQUE)","CREATE INDEX auth_user_username_6821ab7c_like ON auth_user (username varchar_pattern_ops)"});
    value("SELECT indexdef FROM pg_indexes WHERE indexname = 'auth_user_username_6821ab7c_like'",25,"CREATE INDEX auth_user_username_6821ab7c_like ON public.auth_user USING btree (username varchar_pattern_ops)");
    // Durability: method and operator classes replay.
    replica=.{};
    db=.{};
    for ([_][]const u8{
        "CREATE TABLE lk(id int, s text, t text[])",
        "CREATE INDEX lk_s ON lk(s text_pattern_ops)",
        "CREATE INDEX lk_t ON lk USING gin(t)",
        "INSERT INTO lk VALUES (1,'a','{x}')",
    }) |source| {
        var record:[4096]u8=undefined;var used:usize=0;
        db.executeChanges(source,&r,&record,&used,null,null) catch |err| {fail(source,"{s}",.{@errorName(err)});continue;};
        replica.applyChangeRecord(record[0..used],&replay_scratch) catch |err| fail(source,"replay {s}",.{@errorName(err)});
    }
    replica.execute("SELECT indexdef FROM pg_indexes WHERE tablename='lk' ORDER BY 1",&r) catch |err| fail("replica indexdef","{s}",.{@errorName(err)});
    assertions+=1;
    if(r.row_count!=2) fail("replica indexdef","{d} rows",.{r.row_count}) else {
        var buffer:[DB.Io.format_bytes]u8=undefined;
        const first=DB.Io.format(&r.row(0)[0],false,&replica.session,&buffer) catch "";
        if(!std.mem.eql(u8,first,"CREATE INDEX lk_s ON public.lk USING btree (s text_pattern_ops)")) fail("replica indexdef","'{s}'",.{first});
        const second=DB.Io.format(&r.row(1)[0],false,&replica.session,&buffer) catch "";
        if(!std.mem.eql(u8,second,"CREATE INDEX lk_t ON public.lk USING gin (t)")) fail("replica indexdef","'{s}'",.{second});
    }
    report("index-kinds",before);
}

// ---- U-11: CREATE EXTENSION (pgcrypto, uuid-ossp, pg_trgm) ---------------------------

fn extensionsSection() void {
    const before=begin("extensions");
    rejects("SELECT digest('abc','sha1')",error.UndefinedFunction,null);
    rejects("CREATE EXTENSION nosuch",error.UnsupportedStatement,"extension \"nosuch\" is not available");
    rejects("CREATE EXTENSION citext",error.UnsupportedStatement,"extension \"citext\" is not available");
    rejects("CREATE EXTENSION pgcrypto VERSION '9.9'",error.InvalidParameterValue,"extension \"pgcrypto\" has no installation script nor update path for version \"9.9\"");
    rejects("CREATE EXTENSION pgcrypto WITH SCHEMA nosuchschema",error.UndefinedSchema,"schema \"nosuchschema\" does not exist");
    rejects("DROP EXTENSION nosuch",error.UndefinedObject,"extension \"nosuch\" does not exist");
    setup(&.{"DROP EXTENSION IF EXISTS nosuch","CREATE EXTENSION pgcrypto","CREATE EXTENSION IF NOT EXISTS \"uuid-ossp\"","CREATE EXTENSION pg_trgm WITH SCHEMA public VERSION '1.6'"});
    rejects("CREATE EXTENSION pgcrypto",error.DuplicateObject,"extension \"pgcrypto\" already exists");
    setup(&.{"CREATE EXTENSION IF NOT EXISTS pgcrypto","CREATE EXTENSION IF NOT EXISTS plpgsql"});
    rows("SELECT e.extname, e.extversion, e.extrelocatable, n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace ORDER BY 1",&.{"pg_trgm|1.6|t|public","pgcrypto|1.4|t|public","plpgsql|1.0|f|pg_catalog","uuid-ossp|1.1|t|public"});
    rows("SELECT name, default_version, installed_version FROM pg_available_extensions WHERE name IN ('pgcrypto','uuid-ossp','pg_trgm','plpgsql') ORDER BY 1",&.{"pg_trgm|1.6|1.6","pgcrypto|1.4|1.4","plpgsql|1.0|1.0","uuid-ossp|1.1|1.1"});
    // pgcrypto.
    row("SELECT encode(digest('abc','sha1'),'hex'), encode(digest('abc'::bytea,'sha256'),'hex'), encode(digest('abc','md5'),'hex')",&.{"a9993e364706816aba3e25717850c26c9cd0d89d","ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad","900150983cd24fb0d6963f7d28e17f72"});
    value("SELECT encode(digest('abc','SHA512'),'hex')",25,"ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f");
    row("SELECT encode(hmac('data','key','sha256'),'hex'), encode(hmac('data'::bytea,'key'::bytea,'md5'),'hex')",&.{"5031fe3d989c6d1537a013fa6e739da23463fdaec3b70137d828e36ace221bd0","9d5c73ef85594d34ec4438b7c97e51d8"});
    rejects("SELECT digest('abc','nosuch')",error.InvalidParameterValue,"Cannot use \"nosuch\": No such hash algorithm");
    value("SELECT length(encode(gen_random_bytes(16),'hex'))",23,"32");
    value("SELECT pg_typeof(gen_random_bytes(1))",2206,"bytea");
    rejects("SELECT gen_random_bytes(0)",error.InvalidParameterValue,"Length not in range");
    rejects("SELECT gen_random_bytes(1025)",error.InvalidParameterValue,"Length not in range");
    value("SELECT crypt('password', '$2a$06$abcdefghijklmnopqrstuu')",25,"$2a$06$abcdefghijklmnopqrstuuNBpXtlux7FnXJE0fnrtkSXNhdOGmWHu");
    value("SELECT crypt('password', '$1$saltsalt')",25,"$1$saltsalt$qjXMvbEw8oaL.CzflDtaK/");
    value("SELECT crypt('p\xc3\xa4ssw\xc3\xb6rd', '$2a$04$abcdefghijklmnopqrstuu')",25,"$2a$04$abcdefghijklmnopqrstuuyx2n0Zzopyr9QuYTMCfOJJOj526QVoC");
    value("SELECT crypt(repeat('x',80), '$2a$04$abcdefghijklmnopqrstuu')",25,"$2a$04$abcdefghijklmnopqrstuubzadhGtS2zEF.gu0yd0opP6cVzb.e0i");
    value("SELECT crypt('', '$2a$04$abcdefghijklmnopqrstuu')",25,"$2a$04$abcdefghijklmnopqrstuubyCG3zY1GIXMyxfivm.ClDiInHzxjiq");
    value("SELECT crypt('password', '$2x$04$abcdefghijklmnopqrstuu')",25,"$2x$04$abcdefghijklmnopqrstuughE8Ev8uGFaUgY2cNEySvxngrb/Jzdm");
    rejects("SELECT crypt('password', '$2a$03$abcdefghijklmnopqrstuu')",error.InvalidParameterValue,"invalid salt");
    value("SELECT crypt('password', crypt('password', '$2a$04$abcdefghijklmnopqrstuu')) = crypt('password', '$2a$04$abcdefghijklmnopqrstuu')",16,"t");
    row("SELECT length(gen_salt('bf')), substr(gen_salt('bf'),1,7), substr(gen_salt('bf', 10),1,7), length(gen_salt('md5')), substr(gen_salt('md5'),1,3)",&.{"29","$2a$06$","$2a$10$","11","$1$"});
    value("SELECT crypt('x', gen_salt('bf', 4)) LIKE '$2a$04$%'",16,"t");
    rejects("SELECT gen_salt('foo')",error.InvalidParameterValue,"gen_salt: Unknown salt algorithm");
    rejects("SELECT gen_salt('bf', 3)",error.InvalidParameterValue,"gen_salt: Incorrect number of rounds");
    rejects("SELECT pgp_sym_encrypt('a','b')",error.UnsupportedStatement,null);
    // uuid-ossp.
    row("SELECT uuid_nil(), uuid_ns_dns(), uuid_ns_url(), uuid_ns_oid(), uuid_ns_x500()",&.{"00000000-0000-0000-0000-000000000000","6ba7b810-9dad-11d1-80b4-00c04fd430c8","6ba7b811-9dad-11d1-80b4-00c04fd430c8","6ba7b812-9dad-11d1-80b4-00c04fd430c8","6ba7b814-9dad-11d1-80b4-00c04fd430c8"});
    row("SELECT uuid_generate_v3(uuid_ns_dns(), 'www.example.com'), uuid_generate_v5(uuid_ns_url(), 'http://x/')",&.{"5df41881-3aed-3515-88a7-2f4a814cf09e","be3eb191-c297-5830-bbd0-33d52c04f8fc"});
    row("SELECT uuid_extract_version(uuid_generate_v1()), uuid_extract_version(uuid_generate_v1mc()), uuid_extract_version(uuid_generate_v4()), uuid_extract_version(public.uuid_generate_v4())",&.{"1","1","4","4"});
    // pg_trgm.
    value("SELECT show_trgm('Hello World')",1009,"{\"  h\",\"  w\",\" he\",\" wo\",ell,hel,\"ld \",llo,\"lo \",orl,rld,wor}");
    row("SELECT show_trgm('a'), show_trgm(''), show_trgm('ab-cd  e1')",&.{"{\"  a\",\" a \"}","{}","{\"  a\",\"  c\",\"  e\",\" ab\",\" cd\",\" e1\",\"ab \",\"cd \",\"e1 \"}"});
    value("SELECT show_trgm('\xc3\x9cn\xc3\xafc\xc3\xb6d\xc3\xa9')",1009,"{0x8c1b15,0x9ab6cb,0xabe363,0x006375,0x0d7f89,0x4fd16d,0x57ba36,0x57bc55}");
    row("SELECT similarity('word','two words'), similarity('abc','abd'), similarity('',''), similarity('Hello','hello')",&.{"0.36363637","0.33333334","0","1"});
    row("SELECT 'abc' % 'abd', 'abc' % 'xyz', show_limit(), 'abc' <-> 'abd'",&.{"t","f","0.3","0.6666666"});
    setup(&.{"SELECT set_limit(0.1)"});
    row("SELECT 'abc' % 'xbc', show_limit()",&.{"t","0.1"});
    rejects("SELECT word_similarity('word','two words')",error.UnsupportedStatement,null);
    setup(&.{"CREATE TABLE tr(id int, body text)","INSERT INTO tr VALUES (1,'hello world'),(2,'goodbye')","CREATE INDEX tr_trgm ON tr USING gin (body gin_trgm_ops)"});
    rows("SELECT id FROM tr WHERE body % 'hello wrld' ORDER BY id",&.{"1"});
    value("SELECT indexdef FROM pg_indexes WHERE indexname = 'tr_trgm'",25,"CREATE INDEX tr_trgm ON public.tr USING gin (body gin_trgm_ops)");
    // Dependencies.
    setup(&.{"CREATE TABLE dep(id uuid DEFAULT uuid_generate_v4())","INSERT INTO dep DEFAULT VALUES"});
    value("SELECT count(*) FROM dep WHERE uuid_extract_version(id) = 4",20,"1");
    rejects("DROP EXTENSION \"uuid-ossp\"",error.DependentObjects,"cannot drop extension uuid-ossp because other objects depend on it");
    rejects("DROP EXTENSION pg_trgm",error.DependentObjects,"cannot drop extension pg_trgm because other objects depend on it");
    setup(&.{"DROP TABLE dep","DROP EXTENSION \"uuid-ossp\"","DROP EXTENSION pgcrypto CASCADE"});
    rejects("SELECT uuid_generate_v4()",error.UndefinedFunction,null);
    rows("SELECT extname FROM pg_extension ORDER BY 1",&.{"pg_trgm","plpgsql"});
    // Durability: the extension object replays.
    replica=.{};
    db=.{};
    for ([_][]const u8{"CREATE EXTENSION pgcrypto","CREATE TABLE pw(h text DEFAULT crypt('x','$1$ab'))"}) |source| {
        var record:[4096]u8=undefined;var used:usize=0;
        db.executeChanges(source,&r,&record,&used,null,null) catch |err| {fail(source,"{s}",.{@errorName(err)});continue;};
        replica.applyChangeRecord(record[0..used],&replay_scratch) catch |err| fail(source,"replay {s}",.{@errorName(err)});
    }
    replica.execute("INSERT INTO pw DEFAULT VALUES",&r) catch |err| fail("replica insert","{s}",.{@errorName(err)});
    replica.execute("SELECT h FROM pw",&r) catch |err| fail("replica select","{s}",.{@errorName(err)});
    assertions+=1;
    if(r.row_count!=1) fail("replica select","{d} rows",.{r.row_count}) else {
        var buffer:[DB.Io.format_bytes]u8=undefined;
        const shown=DB.Io.format(&r.row(0)[0],false,&replica.session,&buffer) catch "";
        if(!std.mem.eql(u8,shown,"$1$ab$e2KlfqG5YBMTjSz7XF.Eu1")) fail("replica crypt","'{s}'",.{shown});
    }
    report("extensions",before);
}

// ---- ts_headline (text_search_headline.sig) -------------------------------

fn ftsHeadline() void {
    const before=begin("fts-headline");
    value("SELECT ts_headline('english', 'the fat rats ate the fat cats', to_tsquery('english', 'rat & cat'))",25,"the fat <b>rats</b> ate the fat <b>cats</b>");
    value("SELECT ts_headline('simple', 'a b c d e f', 'c <-> d'::tsquery, 'StartSel=[, StopSel=]')",25,"a b [c] [d] e f");
    value("SELECT ts_headline('english', 'Lorem ipsum urna. Nullam nullam ullamcorper urna', to_tsquery('english','Lorem') && phraseto_tsquery('english','ullamcorper urna'), 'MaxWords=100, MinWords=1')",25,"<b>Lorem</b> ipsum <b>urna</b>. Nullam nullam <b>ullamcorper</b> <b>urna</b>");
    value("SELECT ts_headline('english', 'one two three four five six seven', to_tsquery('english','six'), 'MaxWords=3, MinWords=2, ShortWord=0')",25,"<b>six</b> seven");
    value("SELECT ts_headline('english', 'xxx yyy zzz aaa bbb ccc ddd eee fff ggg', to_tsquery('english','bbb | eee'), 'MaxFragments=2, MaxWords=2, MinWords=1, FragmentDelimiter=\" | \"')",25,"<b>bbb</b> | <b>eee</b>");
    value("SELECT ts_headline('english', '<b>bold</b> word', to_tsquery('english','word'), 'HighlightAll=true')",25,"<b>bold</b> <b>word</b>");
    value("SELECT ts_headline('simple', 'foo bar', ''::tsquery)",25,"foo bar");
    value("SELECT ts_headline('{\"a\": \"aaa bbb\", \"b\": [\"ccc\", 1]}'::json, 'bbb'::tsquery)",114,"{\"a\":\"aaa <b>bbb</b>\",\"b\":[\"ccc\",1]}");
    value("SELECT ts_headline('english', '{\"a\": \"aaa bbb\", \"b\": [\"ccc\", 1]}'::jsonb, 'ccc'::tsquery, 'StartSel=<, StopSel=>')",3802,"{\"a\": \"aaa bbb\", \"b\": [\"<ccc>\", 1]}");
    rejects("SELECT ts_headline('english', 'a', 'a'::tsquery, 'MinWords=5, MaxWords=5')",error.InvalidParameterValue,"MinWords must be less than MaxWords");
    rejects("SELECT ts_headline('english', 'a', 'a'::tsquery, 'MinWords=0')",error.InvalidParameterValue,"MinWords must be positive");
    rejects("SELECT ts_headline('english', 'a', 'a'::tsquery, 'ShortWord=-1')",error.InvalidParameterValue,"ShortWord must be >= 0");
    rejects("SELECT ts_headline('english', 'a', 'a'::tsquery, 'MaxFragments=-1')",error.InvalidParameterValue,"MaxFragments must be >= 0");
    rejects("SELECT ts_headline('english', 'a', 'a'::tsquery, 'Foo=1')",error.InvalidParameterValue,"unrecognized headline parameter: \"Foo\"");
    rejects("SELECT ts_headline('english', 'a', 'a'::tsquery, 'MaxWords x')",error.Syntax,"invalid parameter list format: \"MaxWords x\"");
    row("SELECT ts_headline('a', NULL::tsquery), ts_headline(NULL::text, 'a'::tsquery)",&.{null,null});
    // ts_rewrite: one target, and a query of (target, substitute) rows.
    value("SELECT ts_rewrite('foo & bar & qq & new & york', 'new & york'::tsquery, 'big & apple | nyc | new & york & city')",3615,"'foo' & 'bar' & 'qq' & ( 'city' & 'new' & 'york' | 'nyc' | 'big' & 'apple' )");
    value("SELECT ts_rewrite(ts_rewrite('new & !york ', 'york', '!jersey'), 'jersey', 'mexico')",3615,"'new' & !!'mexico'");
    value("SELECT ts_rewrite('5 & (6 | 5)'::tsquery, '5'::tsquery, ''::tsquery)",3615,"'6'");
    value("SELECT ts_rewrite('!5'::tsquery, '5'::tsquery, ''::tsquery)",3615,"");
    value("SELECT ts_rewrite(tsquery_phrase('foo', 'foo'), 'foo', 'bar | baz')",3615,"( 'bar' | 'baz' ) <-> ( 'bar' | 'baz' )");
    setup(&.{"CREATE TABLE rw(keyword tsquery, sample tsquery)","INSERT INTO rw VALUES ('new & york', 'big & apple | nyc | new & york'), ('moscow', 'moskva | moscow'), ('1 & (2 <-> 3)', '2 <-> 4')"});
    value("SELECT ts_rewrite('moscow & hotel', 'SELECT keyword, sample FROM rw'::text)",3615,"'hotel' & ( 'moskva' | 'moscow' )");
    value("SELECT ts_rewrite('1 & (2 <-> 3)', 'SELECT keyword, sample FROM rw')",3615,"'2' <-> '4'");
    rejects("SELECT ts_rewrite('a', 'SELECT keyword FROM rw')",error.InvalidParameterValue,"ts_rewrite query must return two tsquery columns");
    setup(&.{"DROP TABLE rw"});
    // ts_stat: documents and positions per lexeme, optionally by weight.
    setup(&.{"CREATE TABLE st(a tsvector)","INSERT INTO st VALUES ('DFG:1A,2B,6C,10 FGH'), ('DFG:3 abc:1A'), (NULL), ('abc')"});
    rows("SELECT word || ':' || ndoc || ':' || nentry FROM ts_stat('SELECT a FROM st')",&.{"DFG:2:5","FGH:1:1","abc:2:2"});
    rows("SELECT word || ':' || ndoc || ':' || nentry FROM ts_stat('SELECT a FROM st', 'ab')",&.{"DFG:1:2","abc:1:1"});
    rejects("SELECT * FROM ts_stat('SELECT 1')",error.InvalidParameterValue,"ts_stat query must return one tsvector column");
    setup(&.{"DROP TABLE st"});
    report("fts-headline",before);
}

// ---- U-30: ts_rank, ts_rank_cd, websearch_to_tsquery ---------------------

fn ftsRanking() void {
    const before=begin("fts-ranking");
    const doc="to_tsvector('english','the fat rats ate the fat cats')";
    value("SELECT ts_rank("++doc++", to_tsquery('english','fat & rat'))",700,"0.18681316");
    value("SELECT ts_rank("++doc++", to_tsquery('english','fat | rat'))",700,"0.0683918");
    value("SELECT ts_rank(to_tsvector('english','a fat cat'), to_tsquery('english','fat'))",700,"0.06079271");
    row("SELECT ts_rank(to_tsvector('english','a fat cat'), to_tsquery('english','fat'), 1), ts_rank(to_tsvector('english','a fat cat'), to_tsquery('english','fat'), 2), ts_rank(to_tsvector('english','a fat cat'), to_tsquery('english','fat'), 32), ts_rank(to_tsvector('english','a fat cat'), to_tsquery('english','fat'), 8|16)",
        &.{"0.03835593","0.030396355","0.057308756","0.019177966"});
    value("SELECT ts_rank('{0.1,0.2,0.4,1.0}', 'fat:1A cat:2A'::tsvector, 'fat & cat'::tsquery)",700,"0.9910322");
    row("SELECT ts_rank('a:1A b:2 c', 'a & b'), ts_rank('a b c', 'a & b'), ts_rank('a:1,3 b:2', 'a:* | b'), ts_rank('a:1 b:2', 'a <-> b'), ts_rank('a:1 b:2', '!a'), ts_rank('', 'a'), ts_rank('a:1', '')",
        &.{"0.3133919","1e-16","0.0683918","0.09910322","0.06079271","0","0"});
    value("SELECT ts_rank_cd("++doc++", to_tsquery('english','fat & rat'))",700,"0.13333334");
    value("SELECT ts_rank_cd("++doc++", to_tsquery('english','fat | rat'))",700,"0.3");
    row("SELECT ts_rank_cd(to_tsvector('english','a fat cat sat on a fat mat'), to_tsquery('english','fat & (cat | mat)'), 4), ts_rank_cd(to_tsvector('english','a fat cat sat on a fat mat'), to_tsquery('english','fat & (cat | mat)'), 1|2)",
        &.{"0.060000002","0.025114978"});
    row("SELECT ts_rank_cd('a:1 b:2 c:3'::tsvector, 'a <-> b'), ts_rank_cd('a:1 b:3'::tsvector, 'a <-> b'), ts_rank_cd('a b'::tsvector, 'a & b'), ts_rank_cd('{1,1,1,1}'::float4[], 'a:1A b:2B', 'a & b'), ts_rank_cd('a:1,5 b:2,9'::tsvector, 'a & !b')",
        &.{"0.1","0","0","1","0.1"});
    row("SELECT ts_rank_cd('a:1,4 b:2,6 c:3'::tsvector, 'a & b', 32), ts_rank_cd('a:1,4 b:2,6 c:3'::tsvector, 'a & b', 8), ts_rank_cd('a:1,4 b:2,6 c:3'::tsvector, 'a & b', 16), ts_rank_cd('a:1,4 b:2,6 c:3'::tsvector, 'a & b', 4)",
        &.{"0.16666667","0.06666667","0.1","0.07777778"});
    row("SELECT ts_rank_cd('ab:1 ac:3 b:2'::tsvector, 'a:* & b'), ts_rank_cd('a:1A,3 b:2'::tsvector, 'a:A & b'), ts_rank_cd('a:1 b:2'::tsvector, 'c'), ts_rank_cd('a:1'::tsvector, '')",
        &.{"0.2","0.18181819","0","0"});
    // Weights: {D, C, B, A}; negative takes the default.
    rejects("SELECT ts_rank('{0.1,0.2}'::float4[], 'a', 'a')",error.ArraySubscriptError,"array of weight is too short");
    rejects("SELECT ts_rank('{0.1,0.2,0.4,1.5}'::float4[], 'a', 'a')",error.InvalidParameterValue,"weight out of range");
    rejects("SELECT ts_rank('{0.1,0.2,0.4,NULL}'::float4[], 'a', 'a')",error.NullValueNotAllowed,"array of weight must not contain nulls");
    rejects("SELECT ts_rank_cd('{{0.1,0.2},{0.4,1.0}}'::float4[], 'a', 'a')",error.ArraySubscriptError,"array of weight must be one-dimensional");
    row("SELECT ts_rank('{-1,0.2,0.4,1.0}'::float4[], 'a:1', 'a'), ts_rank('{0,0,0,0}'::float4[], 'a:1', 'a'), ts_rank_cd('{0,0,0,0}'::float4[], 'a:1', 'a')",
        &.{"0.06079271","0","0"});
    row("SELECT ts_rank('{0.1,0.2,0.4,1.0,7}'::float4[], 'a:1A', 'a'), ts_rank(array[0.5,0.5,0.5,0.5], 'a:1', 'a'::tsquery, 1)",
        &.{"0.6079271","0.30396354"});
    // Signatures: three untyped arguments fit two forms (42725).
    rejects("SELECT ts_rank('{0.1,0.2,0.4,1.0}', 'a', 'a')",error.AmbiguousFunction,null);
    rejects("SELECT ts_rank_cd('{1,1,1,1}', 'a:1A b:2B', 'a & b')",error.AmbiguousFunction,null);
    rejects("SELECT ts_rank('a:1'::tsvector, 'a', 1::int8)",error.UndefinedFunction,null);
    row("SELECT ts_rank(NULL, 'a'), ts_rank('a'::tsvector, 'a', NULL)",&.{null,null});
    row("SELECT ts_rank('a', 'a', 1), pg_typeof(ts_rank('a', 'a'))",&.{"0.06079271","real"});
    // websearch_to_tsquery.
    value("SELECT websearch_to_tsquery('english', 'The fat rats')",3615,"'fat' & 'rat'");
    value("SELECT websearch_to_tsquery('english', '\"supernovae stars\" -crab')",3615,"'supernova' <-> 'star' & !'crab'");
    value("SELECT websearch_to_tsquery('english', '\"sad cat\" or \"fat rat\"')",3615,"'sad' <-> 'cat' | 'fat' <-> 'rat'");
    value("SELECT websearch_to_tsquery('english', 'signal -\"segmentation fault\"')",3615,"'signal' & !( 'segment' <-> 'fault' )");
    value("SELECT websearch_to_tsquery('english', '\"\"\" )( dummy \\ query <->')",3615,"'dummi' <-> 'queri'");
    row("SELECT websearch_to_tsquery('simple', 'a or b c'), websearch_to_tsquery('simple', 'a OR b or c -d'), websearch_to_tsquery('simple', 'or a or'), websearch_to_tsquery('simple', 'a or or b')",
        &.{"'a' | 'b' & 'c'","'a' | 'b' | 'c' & !'d'","'or' & 'a' & 'or'","'a' | 'or' & 'b'"});
    row("SELECT websearch_to_tsquery('simple', '-a'), websearch_to_tsquery('simple', '- a'), websearch_to_tsquery('simple', 'a -'), websearch_to_tsquery('simple', 'a--b'), websearch_to_tsquery('simple', 'a-b')",
        &.{"!'a'","!'a'","'a'","'a' <-> 'b'","'a-b' <-> 'a' <-> 'b'"});
    value("SELECT websearch_to_tsquery('simple', 'a:b c&d e|f (g) h!i')",3615,"'a' & 'b' & 'c' & 'd' & 'e' & 'f' & 'g' & 'h' & 'i'");
    row("SELECT websearch_to_tsquery('simple', '\"a b'), websearch_to_tsquery('simple', '\"\" a'), websearch_to_tsquery('simple', 'a \"b c\" or d'), websearch_to_tsquery('english', 'the or a'), websearch_to_tsquery('english', 'cat or the')",
        &.{"'a' <-> 'b'","'a'","'a' & 'b' <-> 'c' | 'd'","","'cat'"});
    row("SELECT websearch_to_tsquery('simple', 'orange or'), websearch_to_tsquery('simple', 'a o r b'), websearch_to_tsquery('simple', ''), websearch_to_tsquery('simple', '  '), websearch_to_tsquery('simple', '-\"a b\" c'), websearch_to_tsquery('simple', 'a \"or\" b')",
        &.{"'orange' & 'or'","'a' & 'o' & 'r' & 'b'","","","!( 'a' <-> 'b' ) & 'c'","'a' & 'or' & 'b'"});
    row("SELECT websearch_to_tsquery('simple', 'foo.bar@example.com 1.5 x'), websearch_to_tsquery('english', 'cats'), websearch_to_tsquery('english', 'fat-cat \"rats ate\" -\"the cats\"')",
        &.{"'foo.bar@example.com' & '1.5' & 'x'","'cat'","'fat-cat' <-> 'fat' <-> 'cat' & 'rat' <-> 'ate' & !'cat'"});
    row("SELECT websearch_to_tsquery('simple', '\"a  the b\"'), websearch_to_tsquery('english', '\"a the b\"'), websearch_to_tsquery('english', '\"cat the rat\"')",
        &.{"'a' <-> 'the' <-> 'b'","'b'","'cat' <2> 'rat'"});
    row("SELECT websearch_to_tsquery('simple', 'a or -b'), websearch_to_tsquery('simple', '-a or b'), websearch_to_tsquery('simple', 'a or (b)'), websearch_to_tsquery('simple', 'a or\"b\"')",
        &.{"'a' | !'b'","!'a' | 'b'","'a' | 'b'","'a' | 'b'"});
    row("SELECT websearch_to_tsquery(NULL), websearch_to_tsquery('english', NULL)",&.{null,null});
    rejects("SELECT websearch_to_tsquery('nope', 'a')",error.UndefinedObject,null);
    _=run("SET default_text_search_config = 'pg_catalog.simple'");
    value("SELECT websearch_to_tsquery('Cats AND dogs')",3615,"'cats' & 'and' & 'dogs'");
    _=run("SET default_text_search_config = 'pg_catalog.english'");
    value("SELECT websearch_to_tsquery('Cats AND dogs')",3615,"'cat' & 'dog'");
    // Ranking with web-search queries.
    const sentence="to_tsvector('english', 'The quick brown fox jumps over the lazy dog. The dog sleeps; the fox runs.')";
    value("SELECT ts_rank_cd("++sentence++", websearch_to_tsquery('english', 'fox dog'))",700,"0.053333335");
    value("SELECT ts_rank("++sentence++", websearch_to_tsquery('english', '\"lazy dog\" or fox'), 1)",700,"0.020501873");
    value("SELECT ts_rank('a:1 b:2'::tsvector, 'a & b'::tsquery) = ts_rank('{0.1,0.2,0.4,1.0}', 'a:1 b:2'::tsvector, 'a & b'::tsquery)",16,"t");
    // pg_proc rows and volatility (5007, the regconfig form, has no row:
    // there is no regconfig type).
    rows("SELECT oid, pronargs, prorettype, provolatile, prosrc FROM pg_proc WHERE proname IN ('ts_rank', 'ts_rank_cd', 'websearch_to_tsquery') AND oid <> 5007 ORDER BY oid",
        &.{"3703|4|700|i|ts_rank_wttf","3704|3|700|i|ts_rank_wtt","3705|3|700|i|ts_rank_ttf","3706|2|700|i|ts_rank_tt",
           "3707|4|700|i|ts_rankcd_wttf","3708|3|700|i|ts_rankcd_wtt","3709|3|700|i|ts_rankcd_ttf","3710|2|700|i|ts_rankcd_tt",
           "5009|1|3615|s|websearch_to_tsquery"});
    // A ranked search over a table.
    setup(&.{
        "CREATE TABLE docs (id int PRIMARY KEY, body text)",
        "INSERT INTO docs VALUES (1, 'a fat cat sat on a mat'), (2, 'the fat rats ate the fat cats'), (3, 'a lean dog'), (4, 'cats and rats and more fat cats')",
    });
    rows("SELECT id, ts_rank_cd(to_tsvector('english', body), q) AS rank FROM docs, websearch_to_tsquery('english', 'fat cats') q WHERE to_tsvector('english', body) @@ q ORDER BY rank DESC, id",
        &.{"4|0.120000005","1|0.1","2|0.1"});
    report("fts-ranking",before);
}

// ---- U-30: tsvector and tsquery comparison operators ----------------------

fn ftsOrder() void {
    const before=begin("fts-order");
    // tsquery_cmp ignores operand weights and prefix marks.
    row("SELECT 'a:A'::tsquery = 'a'::tsquery, 'a:*'::tsquery = 'a'::tsquery, 'a & b'::tsquery = 'b & a'::tsquery, 'a & b'::tsquery < 'a | b'::tsquery, 'a <-> b'::tsquery < 'a <2> b'::tsquery",
        &.{"t","t","f","f","f"});
    row("SELECT 'a'::tsquery < 'b'::tsquery, 'b'::tsquery < 'a'::tsquery, 'aa'::tsquery < 'b'::tsquery, 'a'::tsquery < 'a & b'::tsquery, '!a'::tsquery < 'a'::tsquery, ''::tsquery < 'a'::tsquery",
        &.{"t","f","f","t","f","t"});
    row("SELECT 'a <-> b'::tsquery > 'a <2> b'::tsquery, '!a'::tsquery < '!b'::tsquery, 'a & !b'::tsquery < '!a & b'::tsquery",&.{"t","t","t"});
    rows("SELECT x FROM (VALUES ('b'::tsquery), ('a & b'), ('a | b'), ('a <-> b'), ('!a'), ('zz'), ('a'), ('ab'), ('a <2> b'), ('b <-> a'), ('!b'), ('a & !b'), ('fat:* & rat:AB')) v(x) ORDER BY x",
        &.{"'a'","'b'","'zz'","'ab'","!'a'","!'b'","'b' <-> 'a'","'a' <2> 'b'","'a' <-> 'b'","'a' | 'b'","'a' & 'b'","'fat':* & 'rat':AB","'a' & !'b'"});
    rows("SELECT count(*) FROM (VALUES ('a:A'::tsquery), ('a'), ('a:*'), ('b')) v(x) GROUP BY x ORDER BY 1",&.{"1","3"});
    value("SELECT count(DISTINCT x) FROM (VALUES ('a:A'::tsquery), ('a'), ('a:*'), ('b')) v(x)",20,"2");
    // tsvector_cmp: stored size, lexeme count, then entries.
    row("SELECT 'a'::tsvector < 'b'::tsvector, 'b'::tsvector < 'a'::tsvector, 'a:1'::tsvector < 'a'::tsvector, 'a:1'::tsvector < 'a:2'::tsvector, 'a:1A'::tsvector < 'a:1'::tsvector, 'a b'::tsvector < 'abc'::tsvector, 'ab'::tsvector < 'b c'::tsvector, 'a:1,2'::tsvector < 'a:1'::tsvector",
        &.{"t","f","f","f","t","f","t","f"});
    row("SELECT 'a'::tsvector = 'a'::tsvector, 'a:1'::tsvector <> 'a'::tsvector, 'a:1A'::tsvector >= 'a:1'::tsvector, 'a b'::tsvector <= 'b a'::tsvector",&.{"t","t","f","t"});
    row("SELECT 'it''s:1 b\\\\c'::tsvector < 'it''s:2 b\\\\c'::tsvector, 'x:5,6,7'::tsvector > 'x:5,6,8'::tsvector, 'x:5,6,7'::tsvector > 'x:5,6,7B'::tsvector",&.{"f","t","t"});
    rows("SELECT x FROM (VALUES ('b'::tsvector), ('a b'), ('a:1'), ('a:2'), ('a:1A'), ('a'), ('zz'), ('a:1,3'), ('ab:1'), ('')) v(x) ORDER BY x",
        &.{"","'a'","'b'","'zz'","'a':2","'a':1A","'a':1","'ab':1","'a' 'b'","'a':1,3"});
    rows("SELECT x FROM (VALUES ('b c'::tsvector), ('abc'), ('a:3 b'), ('a b:3'), ('ab:1,2'), ('c:1 d:1')) v(x) ORDER BY x",
        &.{"'abc'","'b' 'c'","'ab':1,2","'a' 'b':3","'a':3 'b'","'c':1 'd':1"});
    value("SELECT count(DISTINCT x) FROM (VALUES ('a:1'::tsvector), ('a:1'), ('a:1A'), ('a')) v(x)",20,"3");
    // Only same-type operators exist (42883).
    rejects("SELECT 'a'::tsvector = 'a'::tsquery",error.UndefinedFunction,null);
    rejects("SELECT 'a'::tsvector < 'a'::text",error.UndefinedFunction,null);
    report("fts-order",before);
}

// ---- textcat (round 13, near lane: create_index's functional index) --------

fn textcatSection() void {
    const before=begin("textcat");
    row("SELECT textcat('ab','cd'), textcat(NULL,'x')",&.{"abcd",null});
    setup(&.{
        "CREATE TABLE fh(f1 text, f2 text)",
        "CREATE UNIQUE INDEX fh_idx ON fh (textcat(f1,f2))",
        "INSERT INTO fh VALUES ('ABC','DEF'), ('AB','CDEFG'), ('QWERTY',NULL)",
    });
    rejects("INSERT INTO fh VALUES ('ABCD','EF')",error.PrimaryKeyViolation,"duplicate key value violates unique constraint \"fh_idx\"");
    value("SELECT indexdef FROM pg_indexes WHERE indexname = 'fh_idx'",25,"CREATE UNIQUE INDEX fh_idx ON public.fh USING btree (textcat(f1, f2))");
    value("SELECT attname FROM pg_attribute WHERE attrelid = 'fh_idx'::regclass",19,"textcat");
    report("textcat",before);
}

// ---- int4mul (round 14, query lane: tsrf's int4mul(generate_series(1,2), 10)) --

fn int4mulSection() void {
    const before=begin("int4mul");
    value("SELECT int4mul(6, 7)",23,"42");
    row("SELECT int4mul(NULL, 2)",&.{null});
    rows("SELECT int4mul(generate_series(1,2), 10)",&.{"10","20"});
    rejects("SELECT int4mul(2147483647, 2)",error.IntegerOverflow,"integer out of range");
    report("int4mul",before);
}

pub fn main(init:std.process.Init) !void {
    hashes();
    formats();
    intervalsJson();
    randoms();
    relativeSleeps();
    builtinDdl();
    jsonSets();
    uniquePartial();
    indexKinds();
    extensionsSection();
    ftsRanking();
    ftsHeadline();
    ftsOrder();
    textcatSection();
    int4mulSection();
    var buffer:[160]u8=undefined;
    const line=try std.fmt.bufPrint(&buffer,"{{\"suite\":\"sql-functions\",\"pass\":{s},\"assertions\":{d},\"failures\":{d}}}\n",.{if(failures==0) "true" else "false",assertions,failures});
    try std.Io.File.stdout().writeStreamingAll(init.io,line);
    if(failures!=0) return error.FunctionsContractFailed;
}
