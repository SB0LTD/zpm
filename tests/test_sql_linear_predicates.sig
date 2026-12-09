//! Linear one-column predicates (docs/SQL_FILTERED_FOLDS.md): rewritten
//! comparisons on the compact projection versus expression evaluation over
//! MVCC rows, including rounding, sign flips, constant forms, NULLs and the
//! overflow cases that must keep raising.
const std=@import("std");const sql=@import("sql");
fn config(comptime fast_paths:bool) sql.Config {return .{.external_storage=true,.compact_integral_scans=fast_paths,.block_presence_filters=fast_paths,
    .factorized_aggregates=fast_paths,.typed_grouped_aggregates=fast_paths,
    .tables=2,.columns=6,.rows_per_table=2,.work_rows=256,.result_rows=64,.tx_writes=8192,.text_bytes=16,.name_bytes=16,.integer_bits=32};}
const Fast=sql.Database(config(true));const Slow=sql.Database(config(false));
var fast:Fast=.{};var slow:Slow=.{};var fr:Fast.Result=.{};var sr:Slow.Result=.{};
var memory:[2][8*1024*1024]u8 align(64)=undefined;
var assertions:usize=0;var text:[1024]u8=undefined;var rng=std.Random.DefaultPrng.init(0x11ea5);
fn check(ok:bool) !void {assertions+=1;if(!ok) {std.debug.print("linear assertion {d}\n",.{assertions});return error.LinearPredicateContract;}}
fn equal() !void {
    try check(fr.row_count==sr.row_count and fr.column_count==sr.column_count);
    for (0..fr.row_count,0..sr.row_count) |a_index, b_index| for(0..fr.column_count) |column| {
        const x=fr.row(a_index)[column];const y=sr.row(b_index)[column];try check(std.meta.activeTag(x)==std.meta.activeTag(y));
        switch(x) {.null_value=>{},.integer=>|v|try check(v==y.integer),.numeric=>|v|try check(std.meta.eql(v,y.numeric)),else=>return error.UnexpectedValue}
    };
}
fn execute(source:[]const u8) !void {
    const f=fast.execute(source,&fr);const s=slow.execute(source,&sr);
    if(f) |_| {} else |err| {
        if(s) |_| {std.debug.print("linear fast-only {s}: {s}\n",.{@errorName(err),source});return error.LinearPredicateContract;} else |other| {try check(err==other);return;}
    }
    if(s) |_| {} else |err| {std.debug.print("linear slow-only {s}: {s}\n",.{@errorName(err),source});return error.LinearPredicateContract;}
    equal() catch |err| {std.debug.print("linear mismatch: {s}\n",.{source});return err;};
}
fn both(comptime format:[]const u8,args:anytype) !void {try execute(try std.fmt.bufPrint(&text,format,args));}
fn plans() usize {const s=fast.workspace.query.stream_stats;return s.factor_plans+s.groups;}
const ops=[_][]const u8{"=","<>","<","<=",">",">="};
const forms=[_][]const u8{"{s}+{d}","{d}+{s}","{s}-{d}","{d}-{s}","{s}*{d}","{d}*{s}","-{s}","({s}+{d})*{d}","-({s}*{d})+{d}","{s}*{d}-{d}"};
fn expression(buffer:[]u8,column:[]const u8,which:usize) ![]const u8 {
    const r=rng.random();const a=r.intRangeAtMost(i64,-7,7);const b=r.intRangeAtMost(i64,-7,7);
    return switch(which) {
        0=>std.fmt.bufPrint(buffer,"{s}+({d})",.{column,a}),
        1=>std.fmt.bufPrint(buffer,"({d})+{s}",.{a,column}),
        2=>std.fmt.bufPrint(buffer,"{s}-({d})",.{column,a}),
        3=>std.fmt.bufPrint(buffer,"({d})-{s}",.{a,column}),
        4=>std.fmt.bufPrint(buffer,"{s}*({d})",.{column,a}),
        5=>std.fmt.bufPrint(buffer,"({d})*{s}",.{a,column}),
        6=>std.fmt.bufPrint(buffer,"-{s}",.{column}),
        7=>std.fmt.bufPrint(buffer,"({s}+({d}))*({d})",.{column,a,b}),
        8=>std.fmt.bufPrint(buffer,"-({s}*({d}))+({d})",.{column,a,b}),
        else=>std.fmt.bufPrint(buffer,"{s}*({d})-({d})",.{column,a,b}),
    };
}
pub fn main() !void {
    @memset(std.mem.asBytes(&memory),0xa5);
    try fast.bindMemory(&memory[0],3000,6000,16384);try slow.bindMemory(&memory[1],3000,6000,16384);
    try execute("CREATE TABLE facts(id INT PRIMARY KEY,k BIGINT NOT NULL,g INT NOT NULL,v INT,s SMALLINT,d DATE)");
    try execute("CREATE TABLE dims(id INT PRIMARY KEY)");try execute("INSERT INTO dims VALUES(0),(1),(2)");
    for(0..2000) |i| {
        var vtext:[16]u8=undefined;const v=if(i%9==0) "NULL" else try std.fmt.bufPrint(&vtext,"{d}",.{@as(i64,@intCast((i*37)%41))-20});
        try both("INSERT INTO facts VALUES({d},{d},{d},{s},{d},DATE '2024-01-01'+{d})",.{i,@as(i64,@intCast(i))*3-3000,i%3,v,@as(i64,@intCast(i%200))-100,i%400});
    }
    const columns=[_][]const u8{"k","v","s","id"};
    var buffer:[128]u8=undefined;var used_compact:usize=0;
    for(0..600) |round| {
        const column=columns[round%columns.len];const e=try expression(&buffer,column,round%10);
        const op=ops[(round/10)%ops.len];const k=rng.random().intRangeAtMost(i64,-9000,9000);
        const before=plans();
        try both("SELECT g,COUNT(*),SUM(v) FROM facts WHERE {s} {s} {d} GROUP BY g ORDER BY g",.{e,op,k});
        used_compact+=@intFromBool(plans()!=before);
        try both("SELECT COUNT(*),SUM(k),MIN(v) FROM facts WHERE {d} {s} {s}",.{k,op,e});
        try both("SELECT d2.id,COUNT(*),SUM(f.v) FROM facts f JOIN dims d2 ON d2.id=f.g WHERE f.{s} {s} {d} AND f.id>=0 GROUP BY d2.id ORDER BY d2.id",.{e,op,k});
        try both("SELECT COUNT(*) FROM facts WHERE {s} {s} {d} AND k<{d}",.{e,op,@divTrunc(k,3),k});
    }
    try check(used_compact>0);
    // Expressions of several columns (scan_expr.sig): comparisons and
    // aggregate arguments, NULLs included (v is nullable).
    var expression_folds:usize=0;
    const multi=[_][]const u8{"k*g","v-s","(s+g)*3","v*s","g*s-k","-(id+v)*2","k-id*g","s*s+v"};
    for(0..160) |round| {
        const e=multi[round%multi.len];const a=multi[(round/multi.len)%multi.len];
        const op=ops[round%ops.len];const k=rng.random().intRangeAtMost(i64,-3000,3000);
        try both("SELECT COUNT(*),SUM({s}),MIN({s}),MAX({s}),COUNT({s}),AVG({s}) FROM facts WHERE {s} {s} {d}",.{a,a,a,a,a,e,op,k});
        expression_folds+=fast.workspace.query.stream_stats.filtered_fold_plans;
        try both("SELECT g,COUNT(*),SUM({s}) FROM facts WHERE {s} {s} {d} AND id>{d} GROUP BY g ORDER BY g",.{a,e,op,k,@mod(k,700)});
        try both("SELECT SUM({s}) FROM facts WHERE {d} {s} {s}",.{a,k,op,e});
    }
    if(expression_folds<150) std.debug.print("expression folds {d}\n",.{expression_folds});
    try check(expression_folds>=150);
    // The probe shape the summaries decline.
    for([_]i64{-1,-5,0,7,1999}) |k| try both("SELECT g,COUNT(*),SUM(v) FROM facts WHERE id + 0 <> {d} GROUP BY g ORDER BY g",.{k});
    // Rounding at exact and inexact multiples, with negative scales.
    for([_]i64{-9,-6,-3,-1,0,1,2,3,4,6,9}) |k| for(ops) |op| {
        try both("SELECT COUNT(*) FROM facts WHERE s*3 {s} {d}",.{op,k});try both("SELECT COUNT(*) FROM facts WHERE s*(-3) {s} {d}",.{op,k});
        try both("SELECT COUNT(*) FROM facts WHERE 0*s {s} {d}",.{op,k});try both("SELECT COUNT(*) FROM facts WHERE (s+1)*(-2) {s} {d}",.{op,k});
    };
    // Targets beyond i64 become constant predicates over non-NULL values.
    for(ops) |op| {try both("SELECT COUNT(*) FROM facts WHERE v*(-3) {s} 9223372036854775807",.{op});try both("SELECT COUNT(*) FROM facts WHERE v-5 {s} -9223372036854775808",.{op});}
    // Possible overflow keeps evaluation and its error (bounds of every version).
    try both("SELECT COUNT(*) FROM facts WHERE k*4611686018427387904 > 0",.{});
    try both("SELECT COUNT(*) FROM facts WHERE g*2147483647 > 0",.{});
    try both("SELECT COUNT(*) FROM facts WHERE s*1000 > 0",.{});
    try both("SELECT COUNT(*) FROM facts WHERE id+2147483000 > 0",.{});
    try both("SELECT COUNT(*) FROM facts WHERE s*id*1000000 > 0",.{});
    try both("SELECT SUM(g*2147483647) FROM facts WHERE id>3",.{});
    try execute("UPDATE facts SET s=32000 WHERE id=5");try both("SELECT COUNT(*) FROM facts WHERE s+1000 > 0",.{});try both("SELECT COUNT(*) FROM facts WHERE s+767 > 0",.{});
    // Bounds include aborted inserts and never narrow: still exact afterwards.
    {const tx=try fast.begin();try fast.statement(tx,"INSERT INTO facts VALUES(5000,9223372036854775000,0,0,0,DATE '2024-01-01')",&fr,.{});fast.abort(tx);}
    try both("SELECT COUNT(*) FROM facts WHERE k+1000 > 0",.{});try both("SELECT COUNT(*) FROM facts WHERE k-1000 > 0",.{});
    try execute("DELETE FROM facts WHERE id%5=0");for(0..60) |round| {
        const e=try expression(&buffer,columns[round%columns.len],round%10);
        try both("SELECT g,COUNT(*),SUM(v) FROM facts WHERE {s} {s} {d} GROUP BY g ORDER BY g",.{e,ops[round%ops.len],rng.random().intRangeAtMost(i64,-900,900)});
    }
    std.debug.print("PASS SQL linear predicates: {d} assertions, {d} compact-path rounds, {d} expression folds\n",.{assertions,used_compact,expression_folds});
}
