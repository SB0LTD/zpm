//! Runtime scratch ownership, image size and selective three-way joins.
const std = @import("std");
const sql = @import("sql");
const cfg: sql.Config = .{ .external_storage=true, .external_workspace=true, .external_results=true, .tables=3,
    .columns=4, .rows_per_table=32, .result_rows=32, .work_rows=16, .text_bytes=16,
    .integer_bits=32, .nulls_first_ascending=false, .tx_writes=256, .compact_integral_scans=true };
const DB = sql.Database(cfg);
const Large = sql.Database(largeConfig());
fn largeConfig() sql.Config { var c=cfg; c.work_rows=1000000; return c; }
const bytes = DB.backingBytes(256,512,512) catch unreachable;
const budgets:[3]DB.TableBudget=.{ .{.rows=256,.versions=512}, .{.rows=16,.versions=32}, .{.rows=64,.versions=128} };
const asymmetric_bytes = DB.backingBytesFor(budgets,512) catch unreachable;
var memory:[asymmetric_bytes]u8 align(16)=undefined;
var other_memory:[bytes]u8 align(16)=undefined;
var scratch:[1024]DB.Cell=undefined;
var other_scratch:[1024]DB.Cell=undefined;
var db:DB=.{};
var copy:DB=.{};
var result:DB.Result=.{};
var result_bytes:[32*@sizeOf(DB.Row)]u8 align(16)=undefined;
var small_bytes:[@sizeOf(DB.Row)]u8 align(16)=undefined;
var assertions:usize=0;
fn check(ok:bool) !void { assertions+=1; if(!ok) return error.RuntimeWorkspaceContract; }
pub fn main(init:std.process.Init) !void {
    try result.bindMemory(&result_bytes,32);
    try check(@sizeOf(DB)==@sizeOf(Large));
    // The image stays near 1 MiB with tables, workspace and results bound
    // at run time. About 100 KiB of it is the embedded session state
    // (64 KiB of shared PREPARE text and 64 prepared statements, LIM-21);
    // binding those per session at run time is open (docs/SQL_CAPACITY.md).
    // Nested DDL (Config.ddl_depth, default 3) keeps a definition frame
    // per level in the image: about 7.6 KiB each at this shape. Each frame
    // also holds CREATE TABLE ... WITH (...) storage parameters (120 bytes),
    // which wait there until the nested statement runs.
    // pg_prepared_statements (viewsdml lane) keeps each prepared
    // statement's result types, PREPARE time and statement start in the
    // embedded session state (64 entries), and MERGE ... RETURNING its row
    // count: about 0.8 KiB. The psqlcopy lane's from_sql flag (named
    // protocol statements) sits in Prepared's padding. The round-2 lanes
    // together (viewsdml +1536 bytes, security +640, query +320, psqlcopy
    // +192, planner +128, tableddl with partitioning -640 against base
    // 1187a782's 1130816) put the image at 1133184 bytes; with types and routines it is
    // 1133248 bytes, hence 1107 KiB.
    try check(@sizeOf(DB)<1107*1024);
    try check(try DB.queryWorkspaceBytes(1000000)==1000000*2*cfg.columns*@sizeOf(DB.Cell));
    if(DB.queryWorkspaceBytes(0)) |_| return error.ZeroAccepted else |err| try check(err==error.InvalidParameterValue);
    try check(asymmetric_bytes<bytes);
    try db.bindMemoryFor(&memory,budgets,512);
    try check(db.tables[0].rows.len==256 and db.tables[1].rows.len==16 and db.tables[2].rows.len==64);
    if(db.execute("CREATE TABLE impossible(id INT)",&result)) |_| return error.UnboundAccepted else |err| try check(err==error.InvalidParameterValue);
    try db.bindWorkspace(&scratch);
    const original=db.workspace.query.cells.ptr;
    if(db.bindWorkspaceMemory(&memory,16)) |_| return error.AliasAccepted else |err| try check(err==error.InvalidParameterValue);
    try check(db.workspace.query.cells.ptr==original);
    try db.execute("CREATE TABLE facts(id INT PRIMARY KEY,p INT,shop INT)",&result);
    try db.execute("CREATE TABLE products(id INT PRIMARY KEY,unit INT)",&result);
    try db.execute("CREATE TABLE shops(id INT PRIMARY KEY)",&result);
    var text:[256]u8=undefined;
    for(0..128) |i| try db.execute(try std.fmt.bufPrint(&text,"INSERT INTO facts VALUES({d},{d},{d})",.{i,i%8,i%32}),&result);
    for(0..8) |i| try db.execute(try std.fmt.bufPrint(&text,"INSERT INTO products VALUES({d},{d})",.{i,10+i}),&result);
    for(0..32) |i| try db.execute(try std.fmt.bufPrint(&text,"INSERT INTO shops VALUES({d})",.{i}),&result);
    for(0..128) |i| {
        if(db.execute(try std.fmt.bufPrint(&text,"INSERT INTO facts VALUES({d},0,0)",.{i}),&result)) |_| return error.DuplicateAccepted
            else |err| try check(err==error.PrimaryKeyViolation);
    }
    if(db.execute("INSERT INTO products VALUES(7,99)",&result)) |_| return error.DuplicateAccepted
        else |err| try check(err==error.PrimaryKeyViolation);
    try db.execute("SELECT s.id,COUNT(*),SUM(f.id) FROM facts f JOIN products p ON p.id=f.p JOIN shops s ON s.id=f.shop WHERE f.shop=3 AND p.unit=13 GROUP BY s.id",&result);
    try check(result.row_count==1 and result.row(0)[0].integer==3 and result.row(0)[1].integer==4 and result.row(0)[2].integer==204);
    try db.execute("SELECT COUNT(*),SUM(f.id) FROM facts f JOIN products p ON p.id=f.p JOIN shops s ON s.id=f.shop WHERE f.shop=3 OR f.shop=4",&result);
    try check(result.row_count==1 and result.row(0)[0].integer==8 and result.row(0)[1].integer==412);
    // An OR depending on a later source must never discard earlier tuples.
    // Unique-key grouped joins now stream without the old intermediate bank.
    try db.execute("SELECT COUNT(*) FROM facts f JOIN products p ON p.id=f.p JOIN shops s ON s.id=f.shop WHERE f.shop=3 OR s.id=2",&result);
    try check(result.row_count==1 and result.row(0)[0].integer==8);
    // Unique-key projection streams exactly the surviving rows as well.
    try db.execute("SELECT f.id FROM facts f JOIN products p ON p.id=f.p JOIN shops s ON s.id=f.shop WHERE f.shop=3 OR s.id=2 ORDER BY f.id",&result);
    const expected = [_]i64{ 2, 3, 34, 35, 66, 67, 98, 99 };
    try check(result.row_count==expected.len and db.workspace.query.stream_stats.joined_projection_plans==1);
    for (expected, 0..expected.len) |id, row_index| try check(result.row(row_index)[0].integer==id);
    // General outer joins still require a bounded intermediate bank.
    result.row_count=27;
    if(db.execute("SELECT f.id FROM facts f LEFT JOIN products p ON p.id=f.p LEFT JOIN shops s ON s.id=f.shop WHERE f.shop=3 OR s.id=2",&result)) |_| return error.ExpectedCapacity
        else |err| try check(err==error.WorkspaceCapacity);
    try check(result.row_count==27);
    try db.execute("DELETE FROM facts WHERE id>=2",&result);
    try db.execute("INSERT INTO facts VALUES(200,99,31)",&result);
    try db.execute("SELECT COUNT(*) FROM facts f LEFT JOIN products p ON p.id=f.p LEFT JOIN shops s ON s.id=f.shop WHERE p.id IS NULL",&result);
    try check(result.row_count==1 and result.row(0)[0].integer==1);
    try copy.bindMemory(&other_memory,256,512,512);
    try copy.bindWorkspace(&other_scratch);
    const copied_cells=copy.workspace.query.cells.ptr;
    try copy.copyFromInto(&db);
    try check(copy.workspace.query.cells.ptr==copied_cells);
    try copy.execute("SELECT COUNT(*) FROM facts",&result);
    try check(result.row(0)[0].integer==3);
    try copy.execute("SELECT COUNT(*),SUM(unit) FROM products WHERE unit>=11",&result);
    try check(result.row(0)[0].integer==7 and result.row(0)[1].integer==98);
    try check(copy.workspace.query.stream_stats.compact_plans==1);
    var small:DB.Result=.{};
    try small.bindMemory(&small_bytes,1);
    // One default-width row (4 cells): three rows of three cells do not fit.
    if(copy.execute("UPDATE facts SET shop=0 RETURNING id,p,shop",&small)) |_| return error.SmallResultAccepted
        else |err| try check(err==error.RowCapacity);
    // Rows are as wide as the statement: four one-cell rows fit in it.
    try check(small.rowCapacityFor(1)==4 and small.boundRows()==1);
    try copy.execute("SELECT id FROM facts ORDER BY id",&small);
    try check(small.row_count==3 and small.row(2)[0].integer==200);
    try copy.execute("SELECT COUNT(*) FROM facts WHERE shop=0",&result);
    try check(result.row(0)[0].integer==1);
    try copy.execute("SELECT id,p FROM facts ORDER BY id",&result);
    try check(result.row_count==3 and result.row(2)[0].integer==200);
    small.clear(0); small.row_count=1; small.setColumns(1); small.rowMut(0)[0]=.{.integer=777};
    if(small.copyFromChecked(&result)) |_| return error.SmallCopyAccepted else |err| try check(err==error.RowCapacity);
    try check(small.row_count==1 and small.row(0)[0].integer==777);
    var output:[160]u8=undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io,try std.fmt.bufPrint(&output,"{{\"suite\":\"runtime-workspace\",\"passed\":true,\"assertions\":{d},\"inline_bytes\":{d}}}\n",.{assertions,@sizeOf(DB)}));
}
