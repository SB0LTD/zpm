const std = @import("std");
const sql = @import("sql");
const Raw = sql.Database(.{ .tables = 2, .columns = 4, .rows_per_table = 128,
    .versions_per_table = 512, .result_rows = 3, .work_rows = 4,
    .text_bytes = 32, .transactions = 4, .tx_writes = 256 });
var db: Raw = .{};
var result: Raw.Result = .{};
var assertions: usize = 0;
fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.ResultStreamContractFailed;
}
fn run(source: []const u8) !void { try db.execute(source, &result); }

pub fn runTests() !void {
    try run("CREATE TABLE t(id INT PRIMARY KEY,grp INT,val INT,name TEXT)");
    var buffer: [160]u8 = undefined;
    for (1..129) |id| {
        const source = try std.fmt.bufPrint(&buffer, "INSERT INTO t VALUES({d},{d},{d},'row-{d}')", .{id,id%10,id*7,id});
        try run(source);
    }
    // This is the original failure: table size exceeds both budgets.
    if (db.execute("SELECT id,grp,val,name FROM t", &result)) |_| return error.ExpectedCapacity else |err|
        try check(err == error.WorkspaceCapacity or err == error.RowCapacity);
    const slot = try db.begin();
    var scan: Raw.ResultScan = .{};
    try db.statementStreaming(slot, "SELECT id,grp,val,name FROM t", &result, &scan, .{});
    try check(scan.active and result.column_count == 4 and result.row_count == 0);
    try check(db.txs[slot].result_scan != null);
    var seen: [128]bool = @splat(false);
    var count: usize = 0;
    var done = try db.nextResultScan(&scan, &result, 2);
    try check(!done and result.row_count == 2);
    while (true) {
        for (0..result.row_count) |row_index| {
            const id: usize = @intCast(result.row(row_index)[0].integer);
            try check(id >= 1 and id <= 128 and !seen[id-1]);
            seen[id-1] = true;
            try check(result.row(row_index)[1].integer == id%10 and result.row(row_index)[2].integer == id*7);
            const name = try std.fmt.bufPrint(&buffer, "row-{d}", .{id});
            try check(std.mem.eql(u8, result.row(row_index)[3].text.slice(), name));
            count += 1;
        }
        if (count == 2) {
            // Commits between batches cannot change the scan's statement view.
            var other: Raw.Result = .{};
            try db.execute("UPDATE t SET val=999 WHERE id=100", &other);
            try db.execute("DELETE FROM t WHERE id=101", &other);
            for (0..12) |_| try db.execute("UPDATE t SET val=val+1 WHERE id=100", &other);
            db.reclaimForValues(); // Exercise the merged interval-reclamation path.
            // Full row bank has holes after deletion: physical compaction must
            // not move the still-open scan's input. Reuse resumes after close.
            if (db.execute("INSERT INTO t VALUES(129,9,903,'row-129')", &other)) |_| return error.ExpectedPinnedCapacity else |err|
                try check(err == error.RowCapacity);
        }
        if (done) break;
        done = try db.nextResultScan(&scan, &result, 3);
        try check(result.row_count <= 3);
    }
    try check(count == 128 and scan.total == 128);
    db.closeResultScan(&scan);
    try check(!scan.active and db.txs[slot].result_scan == null);
    db.publishCommit(slot);
    try run("INSERT INTO t VALUES(129,9,903,'row-129')");
    try run("DELETE FROM t WHERE id=2");
    // The ordinary API keeps its bounded-result contract and the next scan
    // sees the latest committed rows after the old snapshot was released.
    const next = try db.begin();
    try db.statementStreaming(next, "SELECT name,id FROM t LIMIT 5", &result, &scan, .{});
    try check(scan.active);
    var other: Raw.Result = .{};
    // This hole predates the snapshot. It is reclaimable, but compaction would
    // move unconsumed physical slots and must wait for the scan to close.
    if (db.execute("INSERT INTO t VALUES(130,0,910,'row-130')", &other)) |_| return error.ExpectedPinnedCapacity else |err|
        try check(err == error.RowCapacity);
    var total: usize = 0;
    while (true) {
        const finished = try db.nextResultScan(&scan, &result, 3);
        total += result.row_count;
        if (finished) break;
    }
    try check(total == 5);
    db.closeResultScan(&scan);
    db.abort(next);
    try check(db.txs[next].result_scan == null or !db.txs[next].active);
    try run("INSERT INTO t VALUES(130,0,910,'row-130')");
    try wideRows();
    try @import("test_sql_result_stream_query.sig").runTests();
    try @import("test_pg_copy_stream.sig").runTests();
    try @import("test_pg_result_stream.sig").runTests();
    std.debug.print("bounded result scan contracts passed: {d} assertions\n", .{assertions});
}

const Wide = sql.Database(.{ .tables = 1, .columns = 2, .rows_per_table = 8,
    .result_rows = 3, .work_rows = 2, .text_bytes = 32 });
var wide: Wide = .{};
var heap: [8192]u8 align(16) = undefined;
var scratch: [4096]u8 = undefined;
var wide_result: Wide.Result = .{};
var values: [96]u8 = undefined;
fn wideRows() !void {
    try wide.bindValueMemory(&heap,&scratch,1024);
    wide_result.bindValueMemory(&values);
    try wide.execute("CREATE TABLE w(id INT PRIMARY KEY,payload TEXT)",&wide_result);
    var source: [96]u8 = undefined;
    for (1..6) |id| try wide.execute(try std.fmt.bufPrint(&source,
        "INSERT INTO w VALUES({d},repeat('a',80))",.{id}),&wide_result);
    const slot=try wide.begin();
    var scan: Wide.ResultScan = .{};
    try wide.statementStreaming(slot,"SELECT payload FROM w",&wide_result,&scan,.{});
    try check(scan.active);
    var count: usize=0;
    while (true) {
        const done=try wide.nextResultScan(&scan,&wide_result,3);
        try check(wide_result.row_count==1 and wide_result.values.used==80);
        const text=wide_result.row(0)[0].text.slice();
        try check(text.len==80);
        for (text) |byte| try check(byte=='a');
        const address=@intFromPtr(text.ptr);
        try check(address>=@intFromPtr(&values) and address+text.len<=@intFromPtr(&values)+values.len);
        count += wide_result.row_count;
        if (done) break;
    }
    try check(count==5);
    wide.closeResultScan(&scan);
    wide.abort(slot);
}
