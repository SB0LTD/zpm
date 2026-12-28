//! Zone-map skipping (docs/SQL_ZONE_MAPS.md) versus MVCC row scans and an
//! independent live-row model, under updates, deletes, private writes,
//! retained snapshots, failed flushes, compaction, copies and replay.
const std=@import("std");const sql=@import("sql");
fn config(comptime fast_paths:bool) sql.Config {return .{.external_storage=true,.compact_integral_scans=fast_paths,.block_presence_filters=fast_paths,.block_zone_maps=fast_paths,
    .factorized_aggregates=fast_paths,.typed_grouped_aggregates=fast_paths,.path_stats=true,
    .tables=2,.columns=6,.rows_per_table=2,.work_rows=256,.result_rows=64,.tx_writes=16384,.text_bytes=16,.name_bytes=16,.integer_bits=32};}
const Fast=sql.Database(config(true));const Slow=sql.Database(config(false));
const rows_cap=8200;const versions_cap=16400;const refs_cap=32768;
var fast:Fast=.{};var slow:Slow=.{};var twin:Fast=.{};var fr:Fast.Result=.{};var sr:Slow.Result=.{};var tr:Fast.Result=.{};
var memory:[3][24*1024*1024]u8 align(64)=undefined;var reader:Fast.ReadContext=.{};var refs:[refs_cap]u32=undefined;
const Item=struct {alive:bool=false,k:i64=0,g:i64=0,v:?i64=null,d:i64=0};var items:[9000]Item=@splat(.{});var used_items:usize=0;
var assertions:usize=0;var line:u32=0;var text:[1024]u8=undefined;var rng=std.Random.DefaultPrng.init(0x5ca1ab1e);
fn check(ok:bool) !void {assertions+=1;if(!ok) {std.debug.print("zone assertion {d} after line {d}\n",.{assertions,line});return error.ZoneMapContract;}}
fn sameFast(a:*const Fast.Result,b:*const Fast.Result) !void {
    try check(a.row_count==b.row_count and a.column_count==b.column_count);
    for (0..a.row_count,0..b.row_count) |x_index, y_index| for(0..a.column_count) |c| try check(Fast.compareCells(&a.row(x_index)[c],&b.row(y_index)[c])==0);
}
fn equal() !void {
    try check(fr.row_count==sr.row_count and fr.column_count==sr.column_count);
    for (0..fr.row_count,0..sr.row_count) |a_index, b_index| for(0..fr.column_count) |column| {
        const x=fr.row(a_index)[column];const y=sr.row(b_index)[column];try check(std.meta.activeTag(x)==std.meta.activeTag(y));
        switch(x) {.null_value=>{},.integer=>|v|try check(v==y.integer),.numeric=>|v|try check(std.meta.eql(v,y.numeric)),.date=>|v|try check(v==y.date),else=>return error.UnexpectedValue}
    };
}
fn execute(source:[]const u8) !void {
    fast.execute(source,&fr) catch |err| {std.debug.print("zone fast {s}: {s}\n",.{@errorName(err),source});return err;};
    slow.execute(source,&sr) catch |err| {std.debug.print("zone slow {s}: {s}\n",.{@errorName(err),source});return err;};
    equal() catch |err| {std.debug.print("zone mismatch: {s}\n",.{source});return err;};
}
fn both(comptime format:[]const u8,args:anytype) !void {try execute(try std.fmt.bufPrint(&text,format,args));}
/// Every live non-NULL projected value lies inside its zone's hull.
fn hullsCover(db:*const Fast) !void {
    const table=&db.tables[0];const zones=(table.rows.len+Fast.zone_rows-1)/Fast.zone_rows;
    for(0..table.scan_high) |slot| {
        if(table.scan_live[slot]==0) continue;
        for(0..table.column_count) |column| {
            const ty=table.columns[column].data_type;
            if(ty!=.integer and ty!=.integer32 and ty!=.smallint and ty!=.date and ty!=.oid) continue;
            if(table.scan_nonnull[slot]&(@as(u64,1)<<@intCast(column))==0) continue;
            const v=Fast.scanValue(table,column,slot);const at=(column*zones+slot/Fast.zone_rows)*2;
            try check(table.scan_zones[at]<=v and v<=table.scan_zones[at+1]);
        }
    }
}
/// COUNT/COUNT(v)/SUM(v) by g over live rows with lo <= k <= hi.
fn model(lo:i64,hi:i64) !void {
    var counts:[3]i64=@splat(0);var nonnull:[3]i64=@splat(0);var sums:[3]i64=@splat(0);
    for(items[0..used_items]) |item| {
        if(!item.alive or item.k<lo or item.k>hi) continue;
        const g:usize=@intCast(item.g);counts[g]+=1;if(item.v) |v| {nonnull[g]+=1;sums[g]+=v;}
    }
    var row:usize=0;for(0..3) |g| {
        if(counts[g]==0) continue;const cells=fr.row(row);row+=1;
        try check(cells[0].integer==g and cells[1].integer==counts[g] and cells[2].integer==nonnull[g]);
        if(nonnull[g]==0) try check(cells[3]==.null_value) else try check(cells[3]==.integer and cells[3].integer==sums[g]);
    }try check(fr.row_count==row);
}
const ranged="SELECT g,COUNT(*),COUNT(v),SUM(v) FROM facts WHERE k BETWEEN {d} AND {d} GROUP BY g ORDER BY g";
fn rangeRound(lo:i64,hi:i64) !void {try both(ranged,.{lo,hi});try model(lo,hi);}
/// A mix of comparison shapes over clustered and unclustered columns.
fn shapes(round:usize) !void {
    const span:i64=@intCast(rng.random().uintLessThan(u64,900));const lo:i64=@as(i64,@intCast(rng.random().uintLessThan(u64,9000)))-200;
    try rangeRound(lo,lo+span);
    try both("SELECT COUNT(*),SUM(v),MIN(k),MAX(k) FROM facts WHERE k>={d} AND k<{d}",.{lo,lo+span});
    try both("SELECT g,COUNT(*) FROM facts WHERE k<{d} GROUP BY g ORDER BY g",.{lo});
    try both("SELECT g,COUNT(*) FROM facts WHERE k>{d} GROUP BY g ORDER BY g",.{lo});
    try both("SELECT COUNT(*),SUM(v) FROM facts WHERE k<={d}",.{lo});
    try both("SELECT g,COUNT(*),SUM(v) FROM facts WHERE k={d} GROUP BY g ORDER BY g",.{@divTrunc(lo,3)});
    try both("SELECT g,COUNT(*),SUM(v) FROM facts WHERE k<>{d} GROUP BY g ORDER BY g",.{@divTrunc(lo,3)});
    try both("SELECT g,COUNT(*),SUM(k) FROM facts WHERE d>=DATE '2020-01-01'+{d} AND d<DATE '2020-01-01'+{d} GROUP BY g ORDER BY g",.{@divTrunc(lo,4),@divTrunc(lo+span,4)});
    try both("SELECT COUNT(*),SUM(k) FROM facts WHERE v>{d} AND k<{d}",.{@as(i64,@intCast(round%60))-30,lo+span});
    try both("SELECT d2.id,COUNT(*),SUM(f.v) FROM facts f JOIN dims d2 ON d2.id=f.g WHERE f.k BETWEEN {d} AND {d} GROUP BY d2.id ORDER BY d2.id",.{lo,lo+span});
}
fn insert(id:usize,k:i64,g:i64,v:?i64,day:i64) !void {
    var vtext:[32]u8=undefined;const value=if(v) |x| try std.fmt.bufPrint(&vtext,"{d}",.{x}) else "NULL";
    try both("INSERT INTO facts VALUES({d},{d},{d},{s},DATE '2020-01-01'+{d})",.{id,k,g,value,day});
    items[id]=.{.alive=true,.k=k,.g=g,.v=v,.d=day};used_items=@max(used_items,id+1);
}
fn failFlush(_: ?*anyopaque,_:[]const u8) anyerror!void {return error.InjectedFlushFailure;}
pub fn main() !void {
    @memset(std.mem.asBytes(&memory),0xa5);
    line=83;try fast.bindMemory(&memory[0],rows_cap,versions_cap,refs_cap);try slow.bindMemory(&memory[1],rows_cap,versions_cap,refs_cap);
    // The zone backing is charged like any other caller-owned span.
    line=85;try check((Fast.zoneWords(rows_cap) catch 0)==((rows_cap+1023)/1024)*6*2);
    line=86;try check(fast.tables[0].scan_zones.len==((rows_cap+1023)/1024)*6*2);
    line=87;try execute("CREATE TABLE facts(id INT PRIMARY KEY,k BIGINT NOT NULL,g INT NOT NULL,v INT,d DATE NOT NULL,t TEXT)");
    line=88;try execute("CREATE TABLE dims(id INT PRIMARY KEY)");try execute("INSERT INTO dims VALUES(0),(1),(2)");
    // Clustered k and d (append order), unclustered v with NULLs.
    line=90;for(0..7000) |i| {
        const v:?i64=if(i%17==0) null else @as(i64,@intCast((i*37)%101))-50;
        try insert(i,@intCast(i),@intCast(i%3),v,@intCast(i/4));
    }
    line=94;try hullsCover(&fast);
    Fast.zoneDecided().*=.{0,0};
    line=96;for(0..40) |round| try shapes(round);
    line=97;try check(Fast.zoneDecided()[0]>0 and Fast.zoneDecided()[1]>0);
    // A range inside one zone rejects every other zone.
    Fast.zoneDecided().*=.{0,0};try rangeRound(3000,3100);try check(Fast.zoneDecided()[0]>=5);
    // Skipped zones are still charged: the work of a statement does not
    // depend on where its range falls.
    line=101;{var a:sql.ExecutionControl=.{};var b:sql.ExecutionControl=.{};
        fast.session.control=&a;try rangeRound(100,200);fast.session.control=&b;try rangeRound(-5000,-4900);fast.session.control=null;
        try check(a.used>=7000 and b.used>=7000);}
    // Updates move values across zones: far values widen the hull, never narrow it.
    line=104;try execute("UPDATE facts SET k=9000 WHERE id=5");items[5].k=9000;try hullsCover(&fast);
    line=105;try execute("UPDATE facts SET k=-50 WHERE id=6500");items[6500].k=-50;try hullsCover(&fast);
    line=106;try rangeRound(8990,9010);try rangeRound(-60,-40);try rangeRound(0,10);try rangeRound(6490,6510);
    line=107;try execute("UPDATE facts SET k=k+20000 WHERE id>=1000 AND id<1100");for(items[1000..1100]) |*item| item.k+=20000;
    line=108;try rangeRound(1000,1100);try rangeRound(21000,21100);try hullsCover(&fast);
    // Deletes leave stale hull bounds: still exact.
    line=110;try execute("DELETE FROM facts WHERE id>=2048 AND id<3072");for(items[2048..3072]) |*item| item.alive=false;
    Fast.zoneDecided().*=.{0,0};try rangeRound(2100,2900);try rangeRound(2000,3100);try hullsCover(&fast);
    line=112;try execute("DELETE FROM facts WHERE id=4000");items[4000].alive=false;try rangeRound(4000,4000);
    line=113;for(0..40) |round| try shapes(round);
    // Private writes and their own snapshot keep MVCC visibility.
    line=115;{const ft=try fast.begin();const st=try slow.begin();
        const update="UPDATE facts SET k=-777 WHERE id>=10 AND id<20";
        try fast.statement(ft,update,&fr,.{});try slow.statement(st,update,&sr,.{});
        for([_][]const u8{"SELECT g,COUNT(*),SUM(v) FROM facts WHERE k=-777 GROUP BY g ORDER BY g","SELECT COUNT(*) FROM facts WHERE k BETWEEN 0 AND 30"}) |q| {
            try fast.statement(ft,q,&fr,.{});try slow.statement(st,q,&sr,.{});try equal();
        }
        fast.abort(ft);slow.abort(st);try hullsCover(&fast);try rangeRound(-800,-700);try rangeRound(0,30);}
    // A retained snapshot reads the values it saw before a committed update.
    line=123;{const pin=try fast.begin();const snap:Fast.Snapshot=.{.csn=fast.csn};fast.txs[pin].pin=snap;
        try fast.execute("UPDATE facts SET k=55555 WHERE id>=4100 AND id<4200",&fr);
        reader.workspace.query.refs=&refs;try reader.execute(&fast,"SELECT g,COUNT(*),COUNT(v),SUM(v) FROM facts WHERE k BETWEEN 4100 AND 4199 GROUP BY g ORDER BY g",snap,&fr);
        try model(4100,4199);
        try reader.execute(&fast,"SELECT g,COUNT(*),COUNT(v),SUM(v) FROM facts WHERE k BETWEEN 55555 AND 55555 GROUP BY g ORDER BY g",snap,&fr);try check(fr.row_count==0);
        fast.abort(pin);
        try slow.execute("UPDATE facts SET k=55555 WHERE id>=4100 AND id<4200",&sr);for(items[4100..4200]) |*item| item.k=55555;
        try rangeRound(55555,55555);try rangeRound(4100,4199);try hullsCover(&fast);}
    // A failed flush publishes nothing, hulls included.
    line=132;{var record:[65536]u8=undefined;var used:usize=0;var before:[((rows_cap+1023)/1024)*6*2]i64=undefined;@memcpy(&before,fast.tables[0].scan_zones);
        if(fast.executeChanges("UPDATE facts SET k=99999999 WHERE id=7",&fr,&record,&used,null,failFlush)) |_| return error.ExpectedFlushFailure else |err| try check(err==error.InjectedFlushFailure);
        try check(used==0 and std.mem.eql(i64,&before,fast.tables[0].scan_zones));try rangeRound(99999999,99999999);try rangeRound(0,10);
        // Copies and replay carry hulls into a different capacity.
        try twin.bindMemory(&memory[2],rows_cap+1500,versions_cap+3000,refs_cap);try twin.copyFromInto(&fast);try hullsCover(&twin);
        try fast.executeChanges("UPDATE facts SET k=31337 WHERE id=8",&fr,&record,&used,null,null);try slow.execute("UPDATE facts SET k=31337 WHERE id=8",&sr);items[8].k=31337;
        var replay:Fast.ReplayScratch=.{};try twin.applyChangeRecord(record[0..used],&replay);try hullsCover(&twin);
        for([_][2]i64{.{31337,31337},.{0,10},.{5000,6000},.{-100,100000}}) |r| {
            const source=try std.fmt.bufPrint(&text,ranged,.{r[0],r[1]});try execute(source);try model(r[0],r[1]);try twin.execute(source,&tr);try sameFast(&fr,&tr);
        }}
    // Directory compaction moves slots across zones and rebuilds the hulls.
    line=143;try execute("DELETE FROM facts WHERE id<1500");for(items[0..1500]) |*item| item.alive=false;
    line=144;{var id:usize=7000;while(fast.tables[0].row_high>=6000 or id<8200) : (id+=1) {
        if(id>=9000) break;
        try insert(id,@intCast(id%50),@intCast(id%3),@intCast(id%7),@intCast(id/4));
    }}
    line=148;try check(fast.tables[0].row_high<6000);try hullsCover(&fast);
    line=149;for(0..40) |round| try shapes(round);
    line=150;try rangeRound(0,49);try rangeRound(7000,9000);
    // i64 extremes at the hull edges.
    line=152;try execute("UPDATE facts SET k=-9223372036854775808 WHERE id=6000");items[6000].k=-9223372036854775808;
    line=153;try execute("UPDATE facts SET k=9223372036854775807 WHERE id=6001");items[6001].k=9223372036854775807;try hullsCover(&fast);
    line=154;try rangeRound(-9223372036854775808,-9223372036854775808);try rangeRound(9223372036854775807,9223372036854775807);
    line=155;try both("SELECT COUNT(*) FROM facts WHERE k<{d}",.{-9223372036854775807});try both("SELECT COUNT(*) FROM facts WHERE k>={d}",.{9223372036854775807});
    var limited:sql.ExecutionControl=.{.max_work=100};fast.session.control=&limited;
    if(fast.execute("SELECT g,COUNT(*) FROM facts WHERE k BETWEEN 1 AND 2 GROUP BY g",&fr)) |_| return error.ExpectedWorkLimit else |err| try check(err==error.QueryWorkLimit);
    fast.session.control=null;
    std.debug.print("PASS SQL zone maps: {d} assertions, exact under updates/deletes/private writes/snapshots/flush failure/copy/replay/compaction\n",.{assertions});
}
