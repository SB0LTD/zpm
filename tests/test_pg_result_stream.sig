//! Real SQL/store/codec with results larger than both caller budgets.
const std = @import("std");
const sql = @import("sql");
const stores = @import("db_store");
const pg = @import("postgres");
const Raw = sql.Database(.{ .tables = 2, .columns = 4, .rows_per_table = 128,
    .versions_per_table = 512, .work_rows = 4, .result_rows = 3, .text_bytes = 32,
    .transactions = 4, .tx_writes = 256 });
const Store = stores.Store(Raw);
const Session = pg.Session(Store.Connection);
var store: Store = .{};
var session: Session = .{};
var connection: Store.Connection = .{ .store = &store, .id = 1 };
var request: [1024]u8 = undefined;
var output: [Session.responseCapacity()]u8 = undefined;
var used: usize = 0;
var assertions: usize = 0;
var rows: usize = 0;
var suspended: usize = 0;
var commands: usize = 0;
var errors: usize = 0;
var seen: [128]bool = @splat(false);
var validate_rows = false;
var binary = false;
var completion: [32]u8 = undefined;
var completion_len: usize = 0;
var last_sqlstate: [5]u8 = @splat(0);
var interrupt_batch: enum { none, cancel, timeout } = .none;
/// Statement-bound scans: rows arrive in ascending (`.ascending`) or
/// descending val order; COPY rows ("id\tgrp\tval\tname").
var row_order: enum { any, ascending, descending } = .any;
var last_val: usize = 0;
var copy_rows: usize = 0;
var copy_headers: usize = 0;
var copy_done: usize = 0;
var copy_last_id: usize = 0;
var copy_ordered = false;
var turns_seen: usize = 0;
const Grants = struct { entries: [2][128]u32 = undefined, used: [2]bool = @splat(false), charged: usize = 0 };
var grants: Grants = .{};
fn acquire(context: ?*anyopaque, count: usize) ?[]u32 {
    const g: *Grants = @ptrCast(@alignCast(context.?));
    if (count > 128) return null;
    for (&g.used, 0..) |*taken, index| if (!taken.*) {
        taken.* = true;
        g.charged += count;
        return g.entries[index][0..count];
    };
    return null;
}
fn release(context: ?*anyopaque, entries: []u32) void {
    const g: *Grants = @ptrCast(@alignCast(context.?));
    for (&g.entries, &g.used) |*block, *taken| if (taken.* and block[0..].ptr == entries.ptr) {
        taken.* = false;
        g.charged -= entries.len;
        return;
    };
    unreachable;
}
const order_memory: Raw.ResultOrderMemory = .{ .context = &grants, .acquire = &acquire, .release = &release };
fn check(ok: bool) !void { assertions += 1; if (!ok) return error.ResultStreamProtocolFailed; }
fn be(data: []const u8) usize { var n: usize = 0; for (data) |b| n = n*256+b; return n; }
fn bytes(value: []const u8) void { @memcpy(request[used..][0..value.len],value); used += value.len; }
fn number(value: usize, width: usize) void {
    for (0..width) |i| { request[used] = @truncate(value >> @intCast(8*(width-i-1))); used += 1; }
}
fn string(value: []const u8) void { bytes(value); bytes("\x00"); }
fn begin(tag: u8) void { used=0; bytes(&.{tag}); number(0,4); }
fn consume() !void {
    var at: usize = 0;
    while (at < output_count) {
        const tag = output[at];
        const size = be(output[at+1..][0..4]);
        try check(size >= 4 and size+1 <= output_count-at);
        const body = output[at+5..][0..size-4];
        switch (tag) {
            'D' => {
                rows += 1;
                if (validate_rows) {
                    try check(be(body[0..2])==4);
                    var values: [4][]const u8 = undefined;
                    var pos: usize = 2;
                    for (&values) |*value| {
                        const len = be(body[pos..][0..4]); pos += 4;
                        try check(len <= body.len-pos);
                        value.* = body[pos..][0..len]; pos += len;
                    }
                    const id = if (binary) be(values[0]) else try std.fmt.parseInt(usize,values[0],10);
                    const val = if (binary) be(values[2]) else try std.fmt.parseInt(usize,values[2],10);
                    try check(id>=1 and id<=128 and !seen[id-1]); seen[id-1]=true;
                    try check(val==id*7);
                    switch (row_order) {
                        .any => {},
                        .ascending => try check(rows == 1 or val > last_val),
                        .descending => try check(rows == 1 or val < last_val),
                    }
                    last_val = val;
                    var text: [32]u8 = undefined;
                    try check(std.mem.eql(u8,values[3],try std.fmt.bufPrint(&text,"row-{d}",.{id})));
                }
            },
            's' => suspended += 1,
            'H' => copy_headers += 1,
            'c' => copy_done += 1,
            'd' => {
                copy_rows += 1;
                const tab = std.mem.indexOfScalar(u8, body, '\t') orelse return error.InvalidCopyRow;
                const id = try std.fmt.parseInt(usize, body[0..tab], 10);
                try check(id >= 1 and id <= 128 and !seen[id-1]);
                seen[id-1] = true;
                var line: [64]u8 = undefined;
                try check(std.mem.eql(u8, body, try std.fmt.bufPrint(&line, "{d}\t{d}\t{d}\trow-{d}\n", .{ id, id % 10, id * 7, id })));
                if (copy_ordered) try check(id > copy_last_id);
                copy_last_id = id;
            },
            'C' => { commands += 1; completion_len = body.len-1; @memcpy(completion[0..completion_len],body[0..completion_len]); },
            'E' => {
                errors += 1;
                var pos: usize = 0;
                while (pos < body.len and body[pos] != 0) {
                    const field = body[pos]; pos += 1;
                    const end = std.mem.indexOfScalar(u8,body[pos..],0) orelse return error.InvalidErrorFrame;
                    if (field=='C' and end==5) @memcpy(&last_sqlstate,body[pos..][0..5]);
                    pos += end+1;
                }
            },
            else => {},
        }
        at += size+1;
    }
}
var output_count: usize = 0;
fn send() !void {
    const size = used-1;
    for (0..4) |i| request[1+i]=@truncate(size >> @intCast((3-i)*8));
    var turns: usize = 0;
    while (true) {
        const response = try session.handle(&connection,request[0..used],&output);
        try check(!response.close and !response.blocked);
        output_count=response.written; try consume();
        if (response.consumed==0 and connection.resultStreamActive() and interrupt_batch!=.none) {
            if (interrupt_batch==.cancel) connection.requestCancel() else {
                connection.execution_deadline_ns=store.now_ns+1;
                store.now_ns += 2;
            }
            connection.pollResultStream();
            // Simulated blocked output: pins are gone before the transport
            // drains its already encoded frames or asks for the next batch.
            try check(!connection.resultStreamActive());
            for (&store.database.txs) |*tx| try check(tx.result_scan==null);
            interrupt_batch=.none;
        }
        turns += 1; try check(turns<256);
        turns_seen = turns;
        if (response.consumed != 0) { try check(response.consumed==used); break; }
        try check(response.written!=0 and session.continuingResponse());
    }
}
fn query(source: []const u8) !void { begin('Q'); string(source); try send(); }
fn prepare() !void {
    begin('P'); string(""); string("SELECT id,grp,val,name FROM t"); number(0,2); try send();
    begin('B'); string(""); string(""); number(0,2); number(0,2); number(1,2); number(@intFromBool(binary),2); try send();
}
fn execute(limit: usize) !void { begin('E'); string(""); number(limit,4); try send(); }
fn sync() !void { begin('S'); try send(); }
fn resetCounters() void { rows=0; commands=0; errors=0; suspended=0; seen=@splat(false); completion_len=0; last_sqlstate=@splat(0);
    copy_rows=0; copy_headers=0; copy_done=0; copy_last_id=0; last_val=0; }
fn prepareSql(source: []const u8) !void {
    begin('P'); string(""); string(source); number(0,2); try send();
    begin('B'); string(""); string(""); number(0,2); number(0,2); number(1,2); number(@intFromBool(binary),2); try send();
}
fn completed(text: []const u8) bool { return std.mem.eql(u8, completion[0..completion_len], text); }

/// Statement-bound scans and COPY TO over the wire: WHERE, ORDER BY and
/// COPY results larger than work_rows and result_rows.
fn statementScans() !void {
    store.database.bindResultOrderMemory(&order_memory);
    defer store.database.bindResultOrderMemory(null);
    binary=false; validate_rows=true;
    for ([_][]const u8{ "SELECT id,grp,val,name FROM t WHERE id > 0", "  SELECT id,grp,val,name FROM t WHERE val >= 7 ;  " }) |source| {
        resetCounters();
        try query(source);
        try check(errors==0 and rows==128 and commands==1 and !connection.resultStreamActive() and completed("SELECT 128"));
    }
    resetCounters(); row_order = .descending;
    try query("SELECT id,grp,val,name FROM t ORDER BY val DESC");
    try check(errors==0 and rows==128 and commands==1 and completed("SELECT 128") and grants.charged == 0);
    row_order = .any;
    // Text and expression keys: count and uniqueness.
    resetCounters();
    try query("SELECT id,grp,val,name FROM t WHERE grp <> 3 ORDER BY name || '', id LIMIT 200");
    try check(errors==0 and rows==115 and completed("SELECT 115"));
    // A streamed statement that fails: the rows its last batch finished
    // are sent too (3 rows a batch, the 101st row divides by zero).
    resetCounters(); validate_rows=false;
    try query("SELECT 1 / (101 - id) FROM t WHERE id > 0");
    try check(errors==1 and rows==100 and commands==0 and std.mem.eql(u8,&last_sqlstate,"22012"));
    try check(connection.transactionStatus()=='I' and !connection.resultStreamActive() and grants.charged == 0);
    // A simple-query batch of streamed statements (ids repeat across them).
    resetCounters(); validate_rows=false;
    try query("SELECT id,grp,val,name FROM t WHERE id > 0; SELECT id,grp,val,name FROM t WHERE id <= 60 ORDER BY val");
    try check(errors==0 and commands==2 and connection.transactionStatus()=='I' and completed("SELECT 60"));
    try check(rows==188);
    validate_rows=true;
    // Extended protocol, suspended and resumed in a block.
    for ([_]bool{false,true}) |format| {
        binary=format; resetCounters();
        try query("BEGIN");
        try prepareSql("SELECT id,grp,val,name FROM t WHERE grp >= 0 ORDER BY val");
        try execute(5); try sync();
        try check(errors==0 and rows==5 and suspended==1 and connection.resultStreamActive());
        row_order = .ascending;
        try execute(0);
        row_order = .any;
        try check(errors==0 and rows==128 and !connection.resultStreamActive() and completed("SELECT 123"));
        try query("COMMIT");
        try check(grants.charged == 0);
    }
    binary=false; validate_rows=false;
    // COPY TO: plain, through a query with ORDER BY, in a batch, extended.
    for ([_][]const u8{ "COPY t TO STDOUT", "COPY (SELECT id,grp,val,name FROM t WHERE id > 0 ORDER BY id) TO STDOUT" }, 0..) |source, index| {
        resetCounters(); copy_ordered = index == 1;
        try query(source);
        try check(errors==0 and copy_headers==1 and copy_rows==128 and copy_done==1 and completed("COPY 128"));
        try check(!connection.resultStreamActive() and connection.transactionStatus()=='I');
        std.debug.print("  streamed COPY took {d} output buffers\n", .{turns_seen});
    }
    resetCounters(); copy_ordered = true;
    try query("COPY (SELECT id,grp,val,name FROM t ORDER BY id) TO STDOUT; SELECT 1");
    try check(errors==0 and copy_rows==128 and copy_done==1 and commands==2 and completed("SELECT 1"));
    resetCounters(); copy_ordered = false;
    try prepareSql("COPY t TO STDOUT");
    try execute(0); try sync();
    try check(errors==0 and copy_rows==128 and copy_done==1 and completed("COPY 128") and connection.transactionStatus()=='I');
    copy_ordered = false;
    try check(grants.charged == 0);
    // A driver's server-side cursor: DECLARE with a parameter over the
    // extended protocol (Parse describes the DECLARE's query).
    resetCounters();
    try query("BEGIN");
    begin('P'); string(""); string("DECLARE \"c1\" NO SCROLL CURSOR WITHOUT HOLD FOR SELECT id,grp,val,name FROM t WHERE id > $1"); number(0,2); try send();
    begin('B'); string(""); string(""); number(0,2); number(1,2); number(3,4); bytes("125"); number(0,2); try send();
    try execute(0); try sync();
    try check(errors==0 and completed("DECLARE CURSOR"));
    // Describe of the cursor as a portal, as psycopg does after DECLARE.
    begin('D'); bytes("P"); string("c1"); try send();
    try check(errors==0);
    try query("FETCH FORWARD 100 FROM \"c1\"");
    try check(errors==0 and rows==3 and completed("FETCH 3"));
    // Its rows outgrow result_rows and the cursor row pool: the cursor
    // streams its scan and each FETCH streams its rows (FETCH n tags).
    resetCounters();
    begin('P'); string(""); string("DECLARE \"c2\" NO SCROLL CURSOR WITHOUT HOLD FOR SELECT id,grp,val,name FROM t WHERE id > $1"); number(0,2); try send();
    begin('B'); string(""); string(""); number(0,2); number(1,2); number(2,4); bytes("10"); number(0,2); try send();
    try execute(0); try sync();
    try check(errors==0 and completed("DECLARE CURSOR"));
    resetCounters();
    try query("FETCH FORWARD 50 FROM \"c2\"");
    try check(errors==0 and rows==50 and completed("FETCH 50"));
    try query("FETCH FORWARD ALL FROM \"c2\"");
    try check(errors==0 and rows==118 and completed("FETCH 68"));
    try query("FETCH NEXT FROM \"c2\"");
    try check(errors==0 and rows==118 and completed("FETCH 0"));
    // Extended FETCH of a sorted streamed cursor, suspended and resumed.
    resetCounters(); row_order = .descending;
    try query("DECLARE c3 NO SCROLL CURSOR FOR SELECT id,grp,val,name FROM t ORDER BY val DESC");
    try prepareSql("FETCH ALL FROM c3");
    try execute(7); try sync();
    try check(errors==0 and rows==7 and suspended==1);
    try execute(0); try sync();
    row_order = .any;
    try check(errors==0 and rows==128 and completed("FETCH 121"));
    // A prepared FETCH (psycopg prepares a statement it ran five times):
    // its Describe reports the cursor's columns.
    resetCounters();
    try query("DECLARE c4 NO SCROLL CURSOR FOR SELECT id,grp,val,name FROM t WHERE id > 100");
    begin('P'); string("pf"); string("FETCH 2 FROM c4"); number(0,2); try send();
    begin('D'); bytes("S"); string("pf"); try send(); try sync();
    try check(errors==0);
    for (0..3) |_| {
        begin('B'); string(""); string("pf"); number(0,2); number(0,2); number(1,2); number(@intFromBool(binary),2); try send();
        try execute(0); try sync();
    }
    try check(errors==0 and rows==6 and completed("FETCH 2"));
    try query("COMMIT");
    try check(grants.charged == 0);
}

pub fn runTests() !void {
    // Startup/authentication has separate stock-client gates. These contracts
    // start an established codec and exercise actual frontend wire frames.
    session.startup = true;
    var result: Raw.Result = .{};
    try connection.execute("CREATE TABLE t(id INT PRIMARY KEY,grp INT,val INT,name TEXT)",&result);
    var buffer: [128]u8 = undefined;
    for (1..129) |id| try connection.execute(try std.fmt.bufPrint(&buffer,
        "INSERT INTO t VALUES({d},{d},{d},'row-{d}')",.{id,id%10,id*7,id}),&result);
    validate_rows=true;
    try query("SELECT id,grp,val,name FROM t");
    try check(errors==0 and rows==128 and commands==1 and !connection.resultStreamActive());
    try check(std.mem.eql(u8,completion[0..completion_len],"SELECT 128"));
    resetCounters(); validate_rows=false;
    try query("SELECT id,grp,val,name FROM t; SELECT id,grp,val,name FROM t");
    try check(errors==0 and rows==256 and commands==2 and connection.transactionStatus()=='I');
    for ([_]bool{false,true}) |lazy| {
      store.lazy_blocks_enabled = lazy;
      for ([_]bool{false,true}) |format| {
        binary=format; resetCounters(); validate_rows=true;
        try query("BEGIN");
        try check(connection.lazy_block == lazy);
        if (format) connection.settings.statement_timeout_ms=1;
        try prepare(); try execute(5); try sync();
        if (format) store.now_ns += 2000000; // A suspended portal is idle.
        try check(errors==0 and rows==5 and suspended==1 and connection.resultStreamActive());
        try check(connection.transactionStatus()=='T');
        try execute(0);
        try check(errors==0 and rows==128 and !connection.resultStreamActive());
        try check(std.mem.eql(u8,completion[0..completion_len],"SELECT 123"));
        try query("COMMIT");
        try check(!connection.lazy_block and connection.tx == null);
      }
    }
    store.lazy_blocks_enabled = false;
    try statementScans();
    binary=false; validate_rows=false; resetCounters();
    try prepare(); interrupt_batch=.cancel; try execute(0); try sync();
    try check(errors==1 and !connection.resultStreamActive() and connection.transactionStatus()=='I');
    try check(std.mem.eql(u8,&last_sqlstate,"57014"));
    resetCounters(); try prepare(); try execute(5);
    begin('C'); bytes("P"); string(""); try send(); try sync();
    try check(errors==0 and !connection.resultStreamActive() and connection.transactionStatus()=='I');
    resetCounters(); try prepare(); try execute(5); try query("ROLLBACK");
    try check(errors==0 and !connection.resultStreamActive() and connection.transactionStatus()=='I');
    resetCounters(); try prepare(); interrupt_batch=.timeout; try execute(0); try sync();
    try check(errors==1 and !connection.resultStreamActive() and connection.transactionStatus()=='I');
    try check(std.mem.eql(u8,&last_sqlstate,"57014"));
    connection.execution_deadline_ns=null;
    try prepare(); try execute(5); connection.disconnect();
    try check(!connection.resultStreamActive() and connection.tx==null);
    for (&store.database.txs) |*tx| try check(!tx.active);
    std.debug.print("bounded PostgreSQL result stream contracts passed: {d} assertions\n", .{assertions});
}
