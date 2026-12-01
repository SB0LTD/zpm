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
                    var text: [32]u8 = undefined;
                    try check(std.mem.eql(u8,values[3],try std.fmt.bufPrint(&text,"row-{d}",.{id})));
                }
            },
            's' => suspended += 1,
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
fn resetCounters() void { rows=0; commands=0; errors=0; suspended=0; seen=@splat(false); completion_len=0; last_sqlstate=@splat(0); }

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
