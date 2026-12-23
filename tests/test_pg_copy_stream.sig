//! COPY TO STDOUT streamed in result batches across many output buffers:
//! the table's rows need several responses, so the codec suspends COPY at
//! a full buffer and continues when the frame is delivered again.
const std = @import("std");
const sql = @import("sql");
const stores = @import("db_store");
const pg = @import("postgres");
const Raw = sql.Database(.{ .tables = 1, .columns = 4, .rows_per_table = 1024,
    .versions_per_table = 2048, .work_rows = 4, .result_rows = 3, .text_bytes = 32,
    .transactions = 4, .tx_writes = 2048 });
const Store = stores.Store(Raw);
const Session = pg.Session(Store.Connection);
var store: Store = .{};
var session: Session = .{};
var connection: Store.Connection = .{ .store = &store, .id = 1 };
var request: [1024]u8 = undefined;
var output: [Session.responseCapacity()]u8 = undefined;
var used: usize = 0;
var assertions: usize = 0;
const total_rows = 1000;

var grants: struct { entries: [2][total_rows]u32 = undefined, taken: [2]bool = @splat(false), charged: usize = 0 } = .{};
fn acquire(_: ?*anyopaque, count: usize) ?[]u32 {
    if (count > total_rows) return null;
    for (&grants.taken, 0..) |*taken, index| if (!taken.*) {
        taken.* = true;
        grants.charged += count;
        return grants.entries[index][0..count];
    };
    return null;
}
fn release(_: ?*anyopaque, entries: []u32) void {
    for (&grants.entries, &grants.taken) |*block, *taken| if (taken.* and block[0..].ptr == entries.ptr) {
        taken.* = false;
        grants.charged -= entries.len;
        return;
    };
    unreachable;
}
const order_memory: Raw.ResultOrderMemory = .{ .acquire = &acquire, .release = &release };

fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.CopyStreamContractFailed;
}
fn be(data: []const u8) usize {
    var n: usize = 0;
    for (data) |b| n = n * 256 + b;
    return n;
}
fn bytes(value: []const u8) void {
    @memcpy(request[used..][0..value.len], value);
    used += value.len;
}
fn number(value: usize, width: usize) void {
    for (0..width) |i| {
        request[used] = @truncate(value >> @intCast(8 * (width - i - 1)));
        used += 1;
    }
}
fn string(value: []const u8) void {
    bytes(value);
    bytes("\x00");
}
fn begin(tag: u8) void {
    used = 0;
    bytes(&.{tag});
    number(0, 4);
}

var data_rows: usize = 0;
var copy_rows: usize = 0;
var copy_done: usize = 0;
var errors: usize = 0;
var turns: usize = 0;
var seen: [total_rows]bool = @splat(false);
var last_id: usize = 0;
var descending = false;
var binary_rows = false;
var completion: [32]u8 = undefined;
var completion_len: usize = 0;

fn consume(count: usize) !void {
    var at: usize = 0;
    while (at < count) {
        const tag = output[at];
        const size = be(output[at + 1 ..][0..4]);
        try check(size >= 4 and size + 1 <= count - at);
        const body = output[at + 5 ..][0 .. size - 4];
        switch (tag) {
            'D' => data_rows += 1,
            'd' => if (binary_rows) {
                // Header, rows (4 fields) and the trailer.
                if (body.len >= 6 and be(body[0..2]) == 3) {
                    const width = be(body[2..6]);
                    try check(width == 4 or width == 8);
                    const id = be(body[6..][0..width]);
                    try check(id >= 1 and id <= total_rows and !seen[id - 1]);
                    seen[id - 1] = true;
                    copy_rows += 1;
                }
            } else {
                const tab = std.mem.indexOfScalar(u8, body, '\t') orelse return error.InvalidCopyRow;
                const id = try std.fmt.parseInt(usize, body[0..tab], 10);
                try check(id >= 1 and id <= total_rows and !seen[id - 1]);
                seen[id - 1] = true;
                var line: [96]u8 = undefined;
                try check(std.mem.eql(u8, body, try std.fmt.bufPrint(&line, "{d}\t{d}\tline {d} of the table\n", .{ id, id % 13, id })));
                if (descending) try check(copy_rows == 0 or id < last_id);
                last_id = id;
                copy_rows += 1;
            },
            'c' => copy_done += 1,
            'E' => errors += 1,
            'C' => {
                completion_len = body.len - 1;
                @memcpy(completion[0..completion_len], body[0..completion_len]);
            },
            else => {},
        }
        at += size + 1;
    }
}

fn send() !void {
    const size = used - 1;
    for (0..4) |i| request[1 + i] = @truncate(size >> @intCast((3 - i) * 8));
    turns = 0;
    while (true) {
        const response = try session.handle(&connection, request[0..used], &output);
        try check(!response.close and !response.blocked);
        try consume(response.written);
        turns += 1;
        try check(turns < 4096);
        if (response.consumed != 0) {
            try check(response.consumed == used);
            break;
        }
        try check(response.written != 0 and session.continuingResponse());
    }
}
fn query(source: []const u8) !void {
    begin('Q');
    string(source);
    try send();
}
fn reset() void {
    data_rows = 0;
    copy_rows = 0;
    copy_done = 0;
    errors = 0;
    seen = @splat(false);
    last_id = 0;
    completion_len = 0;
}
fn completed(text: []const u8) bool {
    return std.mem.eql(u8, completion[0..completion_len], text);
}

pub fn runTests() !void {
    session.startup = true;
    store.database.bindResultOrderMemory(&order_memory);
    var result: Raw.Result = .{};
    try connection.execute("CREATE TABLE t(id INT PRIMARY KEY, grp INT, label TEXT)", &result);
    var buffer: [128]u8 = undefined;
    for (1..total_rows + 1) |id| try connection.execute(try std.fmt.bufPrint(&buffer,
        "INSERT INTO t VALUES({d},{d},'line {d} of the table')", .{ id, id % 13, id }), &result);

    for ([_][]const u8{ "COPY t TO STDOUT", "COPY (SELECT id, grp, label FROM t WHERE id > 0 ORDER BY id DESC) TO STDOUT" }, 0..) |source, index| {
        reset();
        descending = index == 1;
        try query(source);
        try check(errors == 0 and copy_rows == total_rows and copy_done == 1 and completed("COPY 1000"));
        // More than one output buffer: COPY suspended and continued.
        try check(turns > 1);
        try check(!connection.resultStreamActive() and connection.transactionStatus() == 'I' and grants.charged == 0);
        std.debug.print("  COPY of {d} rows took {d} output buffers\n", .{ total_rows, turns });
    }
    descending = false;
    // Binary format, inside an explicit block.
    reset();
    binary_rows = true;
    try query("BEGIN");
    try query("COPY (SELECT id, grp, label FROM t WHERE grp <> 5) TO STDOUT WITH (FORMAT binary)");
    try check(errors == 0 and copy_rows == total_rows - 77 and copy_done == 1 and completed("COPY 923") and turns > 1);
    try query("COMMIT");
    binary_rows = false;
    // A streamed SELECT of the same size, one result batch per response.
    reset();
    try query("SELECT id, grp, label FROM t WHERE label LIKE 'line %' ORDER BY grp, id");
    try check(errors == 0 and data_rows == total_rows and completed("SELECT 1000") and grants.charged == 0);
    std.debug.print("streamed COPY contracts passed: {d} assertions\n", .{assertions});
}
