//! PostgreSQL numeric functions: overloads, exact decimals and strict evaluation.
const std=@import("std");const sql=@import("sql");
const DB=sql.Database(.{.tables=3,.columns=6,.rows_per_table=16,.text_bytes=256});
var db:DB=.{};var r:DB.Result=.{};var assertions:usize=0;var matrix_queries:usize=0;
fn check(ok:bool) !void {assertions+=1;if(!ok)return error.NumericFunctionContractFailed;}
fn row(source:[]const u8,oid:u32,wanted:?[]const u8) !void {
    db.execute(source,&r) catch |err| {std.debug.print("{s}: {s}\n",.{source,@errorName(err)});return err;};
    try check(r.row_count==1 and r.column_count==1);
    try check(sql.typeOid(r.column_types[0])==oid);
    try check(r.column_typmods[0]==-1);
    const cell=&r.row(0)[0];
    if(wanted)|text| {
        var buffer:[DB.Io.format_bytes]u8=undefined;
        const actual=try DB.Io.format(cell,false,&db.session,&buffer);
        if(!std.mem.eql(u8,text,actual))std.debug.print("{s}: {s}, expected {s}\n",.{source,actual,text});
        try check(std.mem.eql(u8,text,actual));
    } else try check(cell.*==.null_value);
}
fn rejects(source:[]const u8,wanted:anyerror) !void {
    const before=r;
    if(db.execute(source,&r)) |_|return error.InvalidNumericCallAccepted else |err| {if(err!=wanted)std.debug.print("{s}: {s}\n",.{source,@errorName(err)});try check(err==wanted);}
    try check(r.row_count==before.row_count and r.column_count==before.column_count);
    for(0..r.row_count)|i|for(0..r.column_count)|j|try check(std.meta.eql(r.row(i)[j],before.row(i)[j]));
}
fn decimal(buffer:[]u8,coefficient:i64,scale:usize) ![]const u8 {
    const magnitude:u64=@intCast(if(coefficient<0)-coefficient else coefficient);
    var unit:u64=1;for(0..scale)|_|unit*=10;
    if(scale==0)return std.fmt.bufPrint(buffer,"{d}",.{coefficient});
    const head=try std.fmt.bufPrint(buffer,"{s}{d}.",.{if(coefficient<0) "-" else "",magnitude/unit});
    var rest=magnitude%unit;var place=unit/10;
    for(0..scale)|i|{buffer[head.len+i]=@as(u8,@intCast(rest/place))+'0';rest%=place;place/=10;}
    return buffer[0..head.len+scale];
}
fn matrix() !void {
    const values=[_]i64{-12345,-10001,-9999,-101,-100,-99,-10,-1,0,1,10,99,100,101,9999,10001,12345};
    for(values)|n| {
        var input:[40]u8=undefined;const text=try decimal(&input,n,2);
        for([_] []const u8{"abs","ceil","floor","sign","trunc"},0..)|name,kind| {
            const coefficient=switch(kind){0=>if(n<0)-n else n,1=>-@divFloor(-n,100),2=>@divFloor(n,100),3=>@as(i64,if(n<0)-1 else if(n>0)1 else 0),else=>@divTrunc(n,100)};
            var expected:[40]u8=undefined;const wanted=try decimal(&expected,coefficient,if(kind==0)2 else 0);
            var query:[128]u8=undefined;try row(try std.fmt.bufPrint(&query,"SELECT {s}({s}::numeric)",.{name,text}),1700,wanted);matrix_queries+=1;
        }
        for([_]i32{-3,-2,-1,0,1,2,3})|scale| {
            var coefficient=n;
            if(scale>=2){var k:i32=2;while(k<scale):(k+=1)coefficient*=10;} else {
                var unit:i64=1;var k=scale;while(k<2):(k+=1)unit*=10;
                coefficient=@divTrunc(n,unit);k=scale;while(k<0):(k+=1)coefficient*=10;
            }
            var expected:[40]u8=undefined;const wanted=try decimal(&expected,coefficient,@intCast(@max(scale,0)));
            var query:[128]u8=undefined;try row(try std.fmt.bufPrint(&query,"SELECT trunc({s}::numeric,{d})",.{text,scale}),1700,wanted);matrix_queries+=1;
        }
    }
}
const Numerics = DB.Io.Numerics;
const Number = @TypeOf(Numerics.fromInt(0));

fn referenceMagnitude(number: *const Number, scale: u16) u1024 {
    var value: u1024 = number.coef();
    for (number.dscale..scale) |_| value *= 10;
    return value;
}

fn referenceNumericOrder(a: *const Number, b: *const Number) i8 {
    const scale = @max(a.dscale, b.dscale);
    const left: i1024 = @intCast(referenceMagnitude(a, scale));
    const right: i1024 = @intCast(referenceMagnitude(b, scale));
    const signed_left = if (a.negative) -left else left;
    const signed_right = if (b.negative) -right else right;
    return if (signed_left < signed_right) -1 else if (signed_left > signed_right) 1 else 0;
}

fn numericComparisonLanes() !void {
    const literal = [_][]const u8{
        "-18446744073709551615", "-999999999999999999999999999999999999999.11120",
        "-12", "-12.0000000000000000000", "-12.00000000000000000001",
        "-0.0000000000000000000000000000000000000000000000000000001",
        "-0.000", "0", "0.000000000000000000000000000000000000000000000000000001",
        "1e-19", "1e-20", "0.00011", "7.125000", "7.125", "12",
        "12.0000000000000000000", "18446744073709551615", "18446744073709551616",
        "999999999999999999999999999999999999999.1112",
        "999999999999999999999999999999999999999.11120",
    };
    var values: [literal.len]Number = undefined;
    for (literal, &values) |text, *value| value.* = try Numerics.parse(text);
    for (&values) |*left| for (&values) |*right| {
        const wanted = referenceNumericOrder(left, right);
        try check(Numerics.compare(left, right) == wanted);
        if (wanted == 0) try check(std.mem.eql(u64, &Numerics.hashKey(left), &Numerics.hashKey(right)));
    };
    try row("SELECT '-Infinity'::numeric < -1e-20::numeric", 16, "t");
    try row("SELECT 'Infinity'::numeric < 'NaN'::numeric", 16, "t");
    try row("SELECT 'NaN'::numeric = 'NaN'::numeric", 16, "t");
    try db.execute("CREATE TABLE numeric_keys (id NUMERIC PRIMARY KEY)", &r);
    try db.execute("INSERT INTO numeric_keys VALUES (7.125000),(999999999999999999999999999999999999999.1112)", &r);
    try rejects("INSERT INTO numeric_keys VALUES (7.125)", error.PrimaryKeyViolation);
    try rejects("INSERT INTO numeric_keys VALUES (999999999999999999999999999999999999999.11120)", error.PrimaryKeyViolation);
    try row("SELECT COUNT(*) FROM numeric_keys WHERE id = 7.125", 20, "1");
    try db.execute("DROP TABLE numeric_keys", &r);
}

pub fn main(init:std.process.Init) !void {
    errdefer std.debug.print("numeric-function assertions={d}\n",.{assertions});
    try row("SELECT abs(-17)",23,"17");
    try matrix();
    try numericComparisonLanes();
    try row("SELECT abs('-32767'::int2)",21,"32767");
    try row("SELECT abs('-2147483647'::int4)",23,"2147483647");
    try row("SELECT abs('-9223372036854775807'::int8)",20,"9223372036854775807");
    try row("SELECT abs(-1.25::real)",700,"1.25");
    try row("SELECT abs(-1.25::float8)",701,"1.25");
    try row("SELECT abs(-1.2300::numeric)",1700,"1.2300");
    try row("SELECT abs('-0'::float8)",701,"0");
    try row("SELECT abs('-0'::real)",700,"0");
    try row("SELECT abs('-Infinity'::numeric)",1700,"Infinity");
    try row("SELECT abs('-Infinity'::float8)",701,"Infinity");
    try row("SELECT abs('-Infinity'::real)",700,"Infinity");
    try row("SELECT abs('NaN'::numeric)",1700,"NaN");
    try row("SELECT abs('NaN'::float8)",701,"NaN");
    try row("SELECT abs('NaN'::real)",700,"NaN");
    try row("SELECT abs(NULL)",701,null);
    try row("SELECT abs(NULL::int2)",21,null);
    try row("SELECT abs(NULL::numeric)",1700,null);
    try row("SELECT abs('-1.25')",701,"1.25");
    try row("SELECT ceil(17)",701,"17");
    try row("SELECT ceiling(-1.25)",1700,"-1");
    try row("SELECT floor(-1.25::real)",701,"-2");
    try row("SELECT trunc(-1.25::real)",701,"-1");
    try row("SELECT sign(-1::int2)",701,"-1");
    try row("SELECT ceil('1.25')",701,"2");
    try row("SELECT ceil('-0.1'::float8)",701,"-0");
    try row("SELECT ceil('-0'::float8)",701,"-0");
    try row("SELECT floor('0'::float8)",701,"0");
    try row("SELECT floor('-0'::float8)",701,"-0");
    try row("SELECT trunc('-0.1'::float8)",701,"-0");
    try row("SELECT trunc('-0'::float8)",701,"-0");
    try row("SELECT sign('-0'::float8)",701,"0");
    try row("SELECT sign('NaN'::float8)",701,"0");
    try row("SELECT sign('NaN'::numeric)",1700,"NaN");
    try row("SELECT sign('-Infinity'::numeric)",1700,"-1");
    try row("SELECT sign('Infinity'::float8)",701,"1");
    try row("SELECT ceil('NaN'::float8)",701,"NaN");
    try row("SELECT floor('-Infinity'::numeric)",1700,"-Infinity");
    try row("SELECT trunc('Infinity'::float8)",701,"Infinity");
    try row("SELECT trunc('NaN'::numeric,-2147483648)",1700,"NaN");
    try row("SELECT trunc(-123.45,-2147483648)",1700,"0");
    try row("SELECT trunc(12,2)",1700,"12.00");
    try row("SELECT trunc('1.234',2::int2)",1700,"1.23");
    try row("SELECT trunc(1.23,NULL)",1700,null);
    try row("SELECT trunc(NULL,2)",1700,null);
    try row("SELECT ceil(NULL)",701,null);
    try row("SELECT floor(NULL::numeric)",1700,null);
    try row("SELECT sign(NULL::float8)",701,null);
    // Native TRUNC also has MACADDR overloads, so unknown is ambiguous.
    try rejects("SELECT trunc(NULL)",error.AmbiguousFunction);
    try rejects("SELECT abs()",error.UndefinedFunction);
    try rejects("SELECT abs(1,2)",error.UndefinedFunction);
    try rejects("SELECT abs('a'::text)",error.UndefinedFunction);
    try rejects("SELECT abs(TRUE)",error.UndefinedFunction);
    try rejects("SELECT abs(1::oid)",error.UndefinedFunction);
    try rejects("SELECT ceil(1,2)",error.UndefinedFunction);
    try rejects("SELECT floor(TRUE)",error.UndefinedFunction);
    try rejects("SELECT sign()",error.UndefinedFunction);
    try rejects("SELECT trunc(1.2::float8,2)",error.UndefinedFunction);
    try rejects("SELECT trunc(1.2,2::int8)",error.UndefinedFunction);
    try rejects("SELECT abs('not a number')",error.InvalidTextRepresentation);
    try rejects("SELECT abs('-32768'::int2)",error.NumericValueOutOfRange);
    try rejects("SELECT abs('-2147483648'::int4)",error.IntegerOverflow);
    try rejects("SELECT abs('-9223372036854775808'::int8)",error.IntegerOverflow);
    try db.execute("CREATE SEQUENCE nf_seq",&r);
    try row("SELECT abs(-nextval('nf_seq'))",20,"1");
    try row("SELECT currval('nf_seq')",20,"1");
    try row("SELECT trunc(NULL::numeric,nextval('nf_seq')::int4)",1700,null);
    // A known NULL argument lets the planner eliminate the strict call.
    try row("SELECT currval('nf_seq')",20,"1");
    try row("SELECT CASE WHEN FALSE THEN abs('-2147483648'::int4) ELSE 7 END",23,"7");
    try db.execute("CREATE TABLE nf(id INT PRIMARY KEY,v INT,n NUMERIC,g INT GENERATED ALWAYS AS(abs(v)) STORED)",&r);
    try db.execute("INSERT INTO nf(id,v,n) VALUES(1,-3,-1.25),(2,4,2.75),(3,NULL,NULL)",&r);
    // Literal NULL is a planning fact; a NULL row value is not.
    try row("SELECT trunc(n,nextval('nf_seq')::int4) FROM nf WHERE id=3",1700,null);
    try row("SELECT currval('nf_seq')",20,"2");
    try row("SELECT trunc(NULL::numeric,sum(nextval('nf_seq'))::int4) FROM nf",1700,null);
    try row("SELECT currval('nf_seq')",20,"2");
    try row("SELECT trunc(NULL::numeric,sum(nextval('nf_seq')) OVER()::int4) FROM nf WHERE id=1",1700,null);
    try row("SELECT currval('nf_seq')",20,"2");
    try row("SELECT trunc(nextval('nf_seq')::numeric,NULL::int4)",1700,null);
    try row("SELECT currval('nf_seq')",20,"2");
    try rejects("SELECT trunc(NULL::numeric,(1/0)::int4)",error.DivisionByZero);
    try row("SELECT CASE WHEN FALSE THEN trunc(NULL::numeric,(1/0)::int4) ELSE 7 END",1700,"7");
    try row("SELECT CASE WHEN FALSE THEN CASE WHEN 1/0=0 THEN trunc(NULL::numeric,2) ELSE 8 END ELSE 7 END",1700,"7");
    try row("SELECT COALESCE(7::numeric,trunc(NULL::numeric,(1/0)::int4))",1700,"7");
    try rejects("SELECT trunc(NULL::numeric,v),sum(id) FROM nf",error.GroupingError);
    try rejects("SELECT DISTINCT trunc(NULL::numeric,nextval('nf_seq')::int4) FROM nf ORDER BY id",error.InvalidColumnReference);
    try row("SELECT currval('nf_seq')",20,"2");
    try rejects("SELECT trunc(NULL::numeric,grouping(v)) FROM nf GROUP BY id",error.GroupingError);
    try rejects("SELECT trunc(NULL::numeric,sum(v) OVER(ORDER BY id)::int4),count(*) FROM nf",error.GroupingError);
    try row("SELECT trunc(NULL::numeric,grouping(id)) FROM nf GROUP BY id HAVING id=1",1700,null);
    try row("SELECT trunc(NULL::numeric,2)+(row_number() OVER())::numeric FROM nf WHERE id=1",1700,null);
    try row("SELECT abs(trunc(NULL::numeric,nextval('nf_seq')::int4))",1700,null);
    try row("SELECT currval('nf_seq')",20,"2");
    try row("SELECT trunc(nextval('nf_seq')::numeric,v) FROM nf WHERE id=3",1700,null);
    try row("SELECT currval('nf_seq')",20,"3");
    try rejects("SELECT trunc(n,(1/0)::int4) FROM nf WHERE id=3",error.DivisionByZero);
    try row("SELECT ceil('999999999999999999999999999999999999999999999999999999999999999.9'::numeric)",1700,"1000000000000000000000000000000000000000000000000000000000000000");
    try row("SELECT floor('-999999999999999999999999999999999999999999999999999999999999999.9'::numeric)",1700,"-1000000000000000000000000000000000000000000000000000000000000000");
    try db.execute("CREATE TABLE nd(id INT PRIMARY KEY,n NUMERIC DEFAULT trunc(NULL::numeric,nextval('nf_seq')::int4))",&r);
    try db.execute("INSERT INTO nd(id) VALUES(1)",&r);
    try row("SELECT n FROM nd",1700,null);
    try row("SELECT currval('nf_seq')",20,"3");
    try db.execute("UPDATE nd SET n=trunc(NULL::numeric,nextval('nf_seq')::int4)",&r);
    try row("SELECT currval('nf_seq')",20,"3");
    try row("SELECT trunc(NULL::numeric,(SELECT trunc(NULL::numeric,(1/0)::int4))::int4)",1700,null);
    try row("SELECT (SELECT trunc(NULL::numeric,nextval('nf_seq')::int4))",1700,null);
    try row("SELECT currval('nf_seq')",20,"3");
    try rejects("SELECT row_number() OVER(ROWS BETWEEN trunc(NULL::numeric,(1/0)::int4)::int8 PRECEDING AND CURRENT ROW) FROM nf",error.DivisionByZero);
    try rejects("SELECT trunc(NULL::numeric,row_number() OVER(ROWS BETWEEN trunc(NULL::numeric,(1/0)::int4)::int8 PRECEDING AND CURRENT ROW)::int4) FROM nf",error.DivisionByZero);
    try rejects("SELECT row_number() OVER(ROWS BETWEEN CURRENT ROW AND trunc(NULL::numeric,(1/0)::int4)::int8 FOLLOWING) FROM nf",error.DivisionByZero);
    try row("SELECT CASE WHEN FALSE THEN SUM(trunc(NULL::numeric,(1/0)::int4)) ELSE 7 END FROM nf",1700,"7");
    try row("SELECT CASE WHEN FALSE THEN FIRST_VALUE(trunc(NULL::numeric,(1/0)::int4)) OVER() ELSE 7 END FROM nf WHERE id=1",1700,"7");
    try rejects("SELECT CASE WHEN FALSE THEN row_number() OVER(ROWS BETWEEN trunc(NULL::numeric,(1/0)::int4)::int8 PRECEDING AND CURRENT ROW) ELSE 7 END FROM nf",error.DivisionByZero);
    try rejects("SELECT 7 FROM nf WINDOW w AS(ROWS BETWEEN trunc(NULL::numeric,(1/0)::int4)::int8 PRECEDING AND CURRENT ROW)",error.DivisionByZero);
    try rejects("SELECT 7 FROM nf WINDOW w AS(ORDER BY trunc(NULL::numeric,(1/0)::int4))",error.DivisionByZero);
    try row("SELECT SUM(abs(v)) FROM nf",20,"7");
    try row("SELECT SUM(ceil(n)) FROM nf",1700,"2");
    try row("SELECT COUNT(*) FROM nf WHERE floor(n)<0",20,"1");
    try row("SELECT g FROM nf WHERE id=1",23,"3");
    try rejects("UPDATE nf SET v=CASE WHEN id=2 THEN '-2147483648'::int4 ELSE -8 END",error.IntegerOverflow);
    try row("SELECT SUM(g) FROM nf",20,"7");
    try rejects("INSERT INTO nf(id,v) VALUES(4,-8),(5,'-2147483648'::int4)",error.IntegerOverflow);
    try row("SELECT COUNT(*) FROM nf",20,"3");
    var primary:DB=.{};var replayed:DB=.{};var scratch:DB.ReplayScratch=.{};
    var bytes:[32768]u8=undefined;var used:usize=0;
    try primary.executeChanges("CREATE TABLE replay(id INT PRIMARY KEY,v NUMERIC,g NUMERIC GENERATED ALWAYS AS(trunc(abs(v),1)) STORED)",&r,&bytes,&used,null,null);
    try replayed.applyChangeRecord(bytes[0..used],&scratch);
    @memset(&bytes,0xa5);
    try replayed.execute("INSERT INTO replay(id,v) VALUES(1,-1.29)",&r);try replayed.execute("SELECT g FROM replay",&r);
    var format:[DB.Io.format_bytes]u8=undefined;try check(std.mem.eql(u8,"1.2",try DB.Io.format(&r.row(0)[0],false,&replayed.session,&format)));
    try row("SELECT pg_catalog.sind(30)",701,"0.5");
    try row("SELECT sind(-150.0::numeric)",701,"-0.5");
    try row("SELECT sind(270::float4)",701,"-1");
    try row("SELECT sind('-0'::float8)",701,"-0");
    try row("SELECT sind(-360)",701,"-0");
    try row("SELECT cosd(60)",701,"0.5");
    try row("SELECT cosd(120)",701,"-0.5");
    try row("SELECT cosd(270)",701,"0");
    try row("SELECT cosd('1e300'::float8)",701,"1");
    try row("SELECT cosd(NULL::float8)",701,null);
    try row("SELECT sind('NaN'::float8)",701,"NaN");
    try row("SELECT abs(sind(720.25)-0.004363309284746572::float8)<1e-15::float8",16,"t");
    try row("SELECT abs(cosd(720.25)-0.9999904807207345::float8)<1e-15::float8",16,"t");
    try rejects("SELECT sind('Infinity'::float8)",error.NumericValueOutOfRange);
    try rejects("SELECT cosd('-Infinity'::float8)",error.NumericValueOutOfRange);
    try rejects("SELECT sind(true)",error.UndefinedFunction);
    try row("SELECT 17",23,"17");
    var control:sql.ExecutionControl=.{.max_work=1};db.session.control=&control;
    try rejects("UPDATE nf SET v=-abs(v)",error.QueryWorkLimit);db.session.control=null;
    try row("SELECT SUM(g) FROM nf",20,"7");
    try rejects("SELECT trunc(1.2,121)",error.NumericCapacity);
    try longValues();
    var out:[192]u8=undefined;const report=try std.fmt.bufPrint(&out,"{{\"suite\":\"sql-numeric-functions\",\"pass\":true,\"assertions\":{d},\"matrix_queries\":{d}}}\n",.{assertions,matrix_queries});
    try std.Io.File.stdout().writeStreamingAll(init.io,report);
}

// Long NUMERIC values (past the inline u256 coefficient): kept out of line
// like long text, up to PostgreSQL's limits (131072 digits before the
// point, display scale 16383). Expected texts come from Python decimal with
// PostgreSQL's scale rules (half away from zero), as length and md5.
const pg_types=@import("pg_types");
const Wire=pg_types.Types(DB.Result);
const LongCase=struct{sql:[]const u8,length:usize,md5:*const [32]u8};
var long_db:DB=.{};var long_replica:DB=.{};var small_db:DB=.{};var long_scratch:DB.ReplayScratch=.{};var lr:DB.Result=.{};
var long_heap:[8<<20]u8 align(16)=undefined;var long_values:[8<<20]u8 align(16)=undefined;
var replica_heap:[8<<20]u8 align(16)=undefined;var replica_values:[4<<20]u8 align(16)=undefined;
var small_heap:[1<<20]u8 align(16)=undefined;var small_values:[16384]u8 align(16)=undefined;
var long_result_values:[4<<20]u8=undefined;var long_text:[1<<20]u8=undefined;var long_wire:[1<<20]u8=undefined;var long_wire_text:[1<<20]u8=undefined;
var long_record:[1<<20]u8=undefined;
fn longRun(target:*DB,source:[]const u8) !void {
    target.execute(source,&lr) catch |err| {std.debug.print("{s}: {s}\n",.{source[0..@min(source.len,160)],@errorName(err)});return err;};
}
fn longLogged(source:[]const u8) !void {
    var used:usize=0;
    long_db.executeChanges(source,&lr,&long_record,&used,null,null) catch |err| {std.debug.print("{s}: {s}\n",.{source,@errorName(err)});return err;};
    if(used!=0)try long_replica.applyChangeRecord(long_record[0..used],&long_scratch);
}
fn longCellText(cell:*const DB.Cell) ![]const u8 {return DB.Io.format(cell,false,DB.Result.default_session,&long_text);}
fn md5Hex(bytes:[]const u8) [32]u8 {
    var digest:[16]u8=undefined;std.crypto.hash.Md5.hash(bytes,&digest,.{});
    return std.fmt.bytesToHex(digest,.lower);
}
fn longCase(case:LongCase) !void {
    try longRun(&long_db,case.sql);
    try check((lr.row_count==1 and lr.row(0)[0]==.numeric) or lr.row(0)[0]==.text);
    const text=try longCellText(&lr.row(0)[0]);
    const hex=md5Hex(text);
    if(text.len!=case.length or !std.mem.eql(u8,&hex,case.md5))std.debug.print("{s}: length {d} md5 {s}, expected {d} {s}\n  got {s}\n",.{case.sql[0..@min(case.sql.len,160)],text.len,&hex,case.length,case.md5,text[0..@min(text.len,200)]});
    try check(text.len==case.length and std.mem.eql(u8,&hex,case.md5));
}
fn longInteger(target:*DB,source:[]const u8) !i64 {
    try longRun(target,source);try check(lr.row_count==1);
    return switch(lr.row(0)[0]){.integer=>|value|value,else=>error.NumericFunctionContractFailed};
}
fn longText(target:*DB,source:[]const u8,wanted:[]const u8) !void {
    try longRun(target,source);
    var at:usize=0;var cell_text:[DB.Io.format_bytes]u8=undefined;var joined:[4096]u8=undefined;
    for(0..lr.row_count)|i|{
        if(i!=0){joined[at]=',';at+=1;}
        const text=if(lr.row(i)[0]==.null_value) "NULL" else try DB.Io.format(&lr.row(i)[0],false,DB.Result.default_session,&cell_text);
        @memcpy(joined[at..][0..text.len],text);at+=text.len;
    }
    if(!std.mem.eql(u8,joined[0..at],wanted))std.debug.print("{s}: {s}, expected {s}\n",.{source,joined[0..at],wanted});
    try check(std.mem.eql(u8,joined[0..at],wanted));
}
fn longRejects(target:*DB,source:[]const u8,wanted:anyerror) !void {
    if(target.execute(source,&lr))|_|{std.debug.print("{s}: accepted\n",.{source});return error.NumericFunctionContractFailed;} else |err| {
        if(err!=wanted)std.debug.print("{s}: {s}, expected {s}\n",.{source[0..@min(source.len,160)],@errorName(err),@errorName(wanted)});
        try check(err==wanted);
    }
}
fn longValues() !void {
    // Without value memory a long value is 54000, as before.
    try rejects("SELECT repeat('9',100)::numeric",error.NumericCapacity);
    try long_db.bindValueMemory(&long_heap,&long_values,2<<20);
    try long_replica.bindValueMemory(&replica_heap,&replica_values,2<<20);
    try small_db.bindValueMemory(&small_heap,&small_values,2<<20);
    lr.bindValueMemory(&long_result_values);
    try longRun(&long_db,"CREATE TABLE agg(id INT PRIMARY KEY,n NUMERIC)");
    try longRun(&long_db,"INSERT INTO agg VALUES(1,repeat('9',1000)::numeric),(2,repeat('9',1000)::numeric+1),(3,-repeat('9',1000)::numeric),(4,('0.'||repeat('0',4999)||'1')::numeric)");
    for(long_cases)|case|try longCase(case);
    // Limits: 131072 digits before the point, display scale 16383 (22003).
    try check(try longInteger(&long_db,"SELECT length(repeat('9',131072)::numeric::text)")==131072);
    try check(try longInteger(&long_db,"SELECT scale(('0.'||repeat('0',16382)||'1')::numeric)")==16383);
    try longRejects(&long_db,"SELECT ('1'||repeat('0',131072))::numeric",error.NumericValueOutOfRange);
    try longRejects(&long_db,"SELECT ('0.'||repeat('0',16383)||'1')::numeric",error.NumericValueOutOfRange);
    try longRejects(&long_db,"SELECT repeat('9',131072)::numeric*10",error.NumericValueOutOfRange);
    try longText(&long_db,"SELECT round(('0.'||repeat('0',16382)||'1')::numeric*('0.'||repeat('0',10)||'1')::numeric,5)","0.00000");
    try check(try longInteger(&long_db,"SELECT scale(('0.'||repeat('0',16382)||'1')::numeric*('0.'||repeat('0',10)||'1')::numeric)")==16383);
    // do_numeric_accum keeps X*X at twice the input scale and beyond the
    // stored weight limit (numeric.sql num_variance, PostgreSQL 18.7).
    try longRun(&long_db,"CREATE TABLE num_variance(a numeric)");
    try longRun(&long_db,"INSERT INTO num_variance VALUES (0),(3e-500),(-3e-500),(4e-500 - 1e-16383),(-4e-500 + 1e-16383)");
    try longText(&long_db,"SELECT trim_scale(variance(a) * 1e1000) FROM num_variance","12");
    try longRun(&long_db,"DELETE FROM num_variance");
    try longRun(&long_db,"INSERT INTO num_variance SELECT 9e131071 + x FROM generate_series(1, 5) x");
    try longText(&long_db,"SELECT variance(a) FROM num_variance","2.5000000000000000");
    try longRun(&long_db,"DROP TABLE num_variance");
    // generate_series(numeric) ends when a step passes the numeric
    // limits (numeric.sql: 6..9 * 10^131071).
    try longText(&long_db,"SELECT (i / (10::numeric ^ 131071))::numeric(1,0) FROM generate_series(6 * (10::numeric ^ 131071), 9 * (10::numeric ^ 131071), 10::numeric ^ 131071) AS a(i)","6,7,8,9");
    // Casts to and from text and integers; typmod precision up to 1000.
    try longText(&long_db,"SELECT (repeat('9',1000)::numeric-repeat('9',1000)::numeric+5)::int, length((repeat('9',999)::numeric)::text)","5");
    try longRejects(&long_db,"SELECT repeat('9',100)::numeric::bigint",error.IntegerOverflow);
    try longText(&long_db,"SELECT ('1'||repeat('0',100))::numeric::float8","1e+100");
    try longText(&long_db,"SELECT 9223372036854775807::bigint::numeric*1e80::numeric=('9223372036854775807'||repeat('0',80))::numeric","t");
    try check(try longInteger(&long_db,"SELECT length(repeat('7',900)::numeric(1000,2)::text)")==903);
    try longRejects(&long_db,"SELECT repeat('7',999)::numeric(1000,2)",error.NumericValueOutOfRange);
    // Stored rows, an index, ORDER BY, equality across display scales.
    try longLogged("CREATE TABLE big(id INT PRIMARY KEY,n NUMERIC)");
    try longLogged("CREATE INDEX big_n ON big(n)");
    try longLogged("INSERT INTO big VALUES(1,repeat('9',1000)::numeric),(2,('1'||repeat('0',1000))::numeric),(3,-repeat('9',1000)::numeric),(4,('0.'||repeat('0',4999)||'1')::numeric),(5,0),(6,power(2::numeric,3000)),(7,(repeat('9',1000)||'.000')::numeric),(8,-('0.'||repeat('0',4999)||'1')::numeric),(9,12.5)");
    try longText(&long_db,"SELECT id FROM big ORDER BY n,id","3,8,5,4,9,6,1,7,2");
    try longText(&long_db,"SELECT id FROM big ORDER BY n DESC,id","2,1,7,6,9,4,5,8,3");
    try longText(&long_db,"SELECT id FROM big WHERE n=repeat('9',1000)::numeric ORDER BY id","1,7");
    try longText(&long_db,"SELECT id FROM big WHERE n>repeat('9',999)::numeric ORDER BY id","1,2,7");
    try longText(&long_db,"SELECT count(DISTINCT n),count(*) FROM big","8");
    try longText(&long_db,"SELECT count(*) FROM (SELECT n FROM big GROUP BY n) g","8");
    try longText(&long_db,"SELECT a.id FROM big a JOIN big b ON a.n=b.n AND a.id<b.id","1");
    try longText(&long_db,"SELECT sum(n)=repeat('9',1000)::numeric+('1'||repeat('0',1000))::numeric+power(2::numeric,3000)+12.5 FROM big","t");
    try longText(&long_db,"SELECT scale(sum(n)),scale(avg(n)) FROM big","5000");
    try longText(&long_db,"SELECT min(n)=-repeat('9',1000)::numeric,max(n)=('1'||repeat('0',1000))::numeric FROM big","t");
    try longLogged("UPDATE big SET n=n+1 WHERE id IN (1,4)");
    try longLogged("DELETE FROM big WHERE id=3");
    try longText(&long_db,"SELECT n=('1'||repeat('0',1000))::numeric FROM big WHERE id=1","t");
    try longText(&long_db,"SELECT id FROM big WHERE n=('1'||repeat('0',1000))::numeric ORDER BY id","1,2");
    // Change-log replay rebuilds the same values on the replica.
    try longRun(&long_db,"SELECT n FROM big ORDER BY id");
    var primary_hashes:[16][32]u8=undefined;const rows=lr.row_count;
    for(0..rows)|i|primary_hashes[i]=md5Hex(try longCellText(&lr.row(i)[0]));
    try longRun(&long_replica,"SELECT n FROM big ORDER BY id");
    try check(lr.row_count==rows);
    for(0..rows)|i|try check(std.mem.eql(u8,&primary_hashes[i],&md5Hex(try longCellText(&lr.row(i)[0]))));
    try longText(&long_replica,"SELECT id FROM big WHERE n=repeat('9',1000)::numeric ORDER BY id","7");
    // Values survive a collection of the value heap.
    long_db.collectValues();
    try longRun(&long_db,"SELECT n FROM big ORDER BY id");
    for(0..rows)|i|try check(std.mem.eql(u8,&primary_hashes[i],&md5Hex(try longCellText(&lr.row(i)[0]))));
    // Binary wire format (base 10000) and text output round trip.
    try longRun(&long_db,"SELECT n FROM big WHERE id IN (1,4,6,8) ORDER BY id");
    for(0..lr.row_count)|i|{
        const cell=&lr.row(i)[0];
        try check(Wire.outOfLine(cell));
        const text=try longCellText(cell);
        const sent=try Wire.sendText(cell,&long_db.session,&long_wire);
        try check(std.mem.eql(u8,long_wire[0..sent],text));
        const length=try Wire.sendBinary(cell,.numeric,&long_db.session,&long_wire);
        const received=try Wire.receiveText(long_wire[0..length],.numeric,&long_wire_text);
        try check(std.mem.eql(u8,received,text));
    }
    // A result larger than the statement value region is a clean 54000.
    try longRejects(&small_db,"SELECT power(10::numeric,60000)",error.NumericCapacity);
    try check(try longInteger(&small_db,"SELECT length(power(10::numeric,1000)::text)")==1001);
}

// Generated by gen_long.py: PostgreSQL scale rules, half away from zero.
const long_cases = [_]LongCase{
    .{ .sql = "SELECT repeat('9', 1000)::numeric + 1", .length = 1001, .md5 = "694000b6ed601bcb505c0906ce4b4610" },
    .{ .sql = "SELECT repeat('9', 1000)::numeric - 1", .length = 1000, .md5 = "8d39cce1fa735a967504c17bc41ec724" },
    .{ .sql = "SELECT -repeat('9', 1000)::numeric - repeat('9', 1000)::numeric", .length = 1002, .md5 = "cc2c925c9cbb1fffc8096939c4a80906" },
    .{ .sql = "SELECT repeat('9', 1000)::numeric * repeat('9', 1000)::numeric", .length = 2000, .md5 = "91f6c7c8e463cc46fde51db3e477e5fc" },
    .{ .sql = "SELECT repeat('9', 1000)::numeric * 0.5", .length = 1002, .md5 = "462046c7fb156a06234d7b0fdd9061ff" },
    .{ .sql = "SELECT repeat('9', 1000)::numeric / 7", .length = 1000, .md5 = "1826fe983bb743ee43a7906af23cd930" },
    .{ .sql = "SELECT 7 / repeat('9', 1000)::numeric", .length = 1002, .md5 = "3ae999d4a0373902ad9b11edb4424d21" },
    .{ .sql = "SELECT repeat('9', 1000)::numeric % 7", .length = 1, .md5 = "eccbc87e4b5ce2fe28308fd9f2a7baf3" },
    .{ .sql = "SELECT repeat('9', 1000)::numeric % (repeat('9', 1000)::numeric / 3 - 5)", .length = 2, .md5 = "9bf31c7ff062936a96d3c8bd1f8f2ff3" },
    .{ .sql = "SELECT ('0.' || repeat('0', 4999) || '1')::numeric", .length = 5002, .md5 = "6fb7bf89c1f7288578519be68e48a5ed" },
    .{ .sql = "SELECT ('0.' || repeat('0', 4999) || '1')::numeric * 3", .length = 5002, .md5 = "734fdc532de178828fba78aa7987bd75" },
    .{ .sql = "SELECT ('0.' || repeat('0', 4999) || '1')::numeric + 1", .length = 5002, .md5 = "6b290a6cb5eb1255b83893ff8fad261c" },
    .{ .sql = "SELECT ('0.' || repeat('0', 4999) || '1')::numeric * 6 / 3", .length = 1002, .md5 = "1a5a255cc4b0646f8cb27448a2df2310" },
    .{ .sql = "SELECT round(('0.' || repeat('0', 4999) || '1')::numeric * 6, 4999)", .length = 5001, .md5 = "0f4c5fbe9a6e91f0d8b745458b60cdd0" },
    .{ .sql = "SELECT round(('0.' || repeat('0', 4999) || '1')::numeric * 4, 4999)", .length = 5001, .md5 = "59b1432dccc54afe23c38f4973588b38" },
    .{ .sql = "SELECT trunc(('0.' || repeat('0', 4999) || '1')::numeric * 6, 4999)", .length = 5001, .md5 = "59b1432dccc54afe23c38f4973588b38" },
    .{ .sql = "SELECT round(repeat('9', 1000)::numeric, -3)", .length = 1001, .md5 = "694000b6ed601bcb505c0906ce4b4610" },
    .{ .sql = "SELECT trunc(repeat('9', 1000)::numeric, -3)", .length = 1000, .md5 = "55864dea1861b0fada4ce01e899b091c" },
    .{ .sql = "SELECT round(('1' || repeat('4', 1000) || '.5')::numeric)", .length = 1001, .md5 = "a0545e91eb5557859832844fc6d49c68" },
    .{ .sql = "SELECT round(-('1' || repeat('4', 1000) || '.5')::numeric)", .length = 1002, .md5 = "f5fadfc0d4fb1327094eb0d21d59ceff" },
    .{ .sql = "SELECT trunc(('1' || repeat('4', 1000) || '.5')::numeric)", .length = 1001, .md5 = "385dc8337ab350f9fea1dc5b0fb9015a" },
    .{ .sql = "SELECT ceil(('0.' || repeat('0', 4999) || '1')::numeric)", .length = 1, .md5 = "c4ca4238a0b923820dcc509a6f75849b" },
    .{ .sql = "SELECT floor(-('0.' || repeat('0', 4999) || '1')::numeric)", .length = 2, .md5 = "6bb61e3b7bce0931da574d19d1d82c88" },
    .{ .sql = "SELECT abs(-repeat('9', 1000)::numeric)", .length = 1000, .md5 = "b94b3d17458ecf6559f4f65b67a2e99d" },
    .{ .sql = "SELECT sqrt(repeat('9', 1000)::numeric)", .length = 501, .md5 = "434b20a891c85a4b2a14de73c21afca5" },
    .{ .sql = "SELECT sqrt(('2.' || repeat('0', 1999))::numeric)", .length = 1002, .md5 = "38db443347cfe007f366606742fca719" },
    .{ .sql = "SELECT exp(('1.' || repeat('5', 999))::numeric)", .length = 1001, .md5 = "9d91afcfaaf9cb228ebf2124d71eefac" },
    .{ .sql = "SELECT ln(('2.' || repeat('0', 1999))::numeric)", .length = 1002, .md5 = "640088ce1f2b92eccc0c04cf69f561db" },
    .{ .sql = "SELECT log(('100.' || repeat('0', 1500))::numeric)", .length = 1002, .md5 = "d3f07675fcd4dc9ba44ba2a1d70bc19e" },
    .{ .sql = "SELECT power(2::numeric, 3000)", .length = 904, .md5 = "ade298149867ea508a1ff40ed4a7f8dd" },
    .{ .sql = "SELECT power(2::numeric, -3000)", .length = 921, .md5 = "d5094a1206cfdbc7e8ba34134d5ea357" },
    .{ .sql = "SELECT (repeat('9', 1000)::numeric)::text", .length = 1000, .md5 = "b94b3d17458ecf6559f4f65b67a2e99d" },
    .{ .sql = "SELECT ('1e1000')::numeric", .length = 1001, .md5 = "694000b6ed601bcb505c0906ce4b4610" },
    .{ .sql = "SELECT 1.5e-2000::numeric", .length = 2003, .md5 = "1690aa2571801e5c16820f3f0b58369c" },
    .{ .sql = "SELECT (12345::bigint * repeat('9', 1000)::numeric)", .length = 1005, .md5 = "d57d04980de68635483c7d2a53e53072" },
    .{ .sql = "SELECT (repeat('9', 1000)::numeric - repeat('9', 1000)::numeric + 5)", .length = 1, .md5 = "e4da3b7fbbce2345d7772b0674a318d5" },
    .{ .sql = "SELECT (('0.' || repeat('0', 4999) || '1')::numeric * 0)", .length = 5002, .md5 = "0ea1acb3c681e0d71bf630a54bb15dae" },
    .{ .sql = "SELECT (SELECT sum(n) FROM agg)", .length = 6002, .md5 = "e9635943397c523e36ed7c0c472fe86a" },
    .{ .sql = "SELECT (SELECT avg(n) FROM agg)", .length = 2001, .md5 = "f3a3f74daa31a6e135a7274b1d3b8435" },
    .{ .sql = "SELECT (SELECT var_samp(n) FROM agg WHERE id <= 2)", .length = 22, .md5 = "582d8b1d022bac8bbbb7ea72ee6add82" },
    .{ .sql = "SELECT (SELECT stddev_pop(n) FROM agg WHERE id <= 2)", .length = 22, .md5 = "582d8b1d022bac8bbbb7ea72ee6add82" },
};
