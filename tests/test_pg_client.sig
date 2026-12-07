//! PostgreSQL frontend contract against an in-process scripted backend on
//! loopback: startup, pipelined extended requests, rows larger than half the
//! receive buffer (compaction), NULL fields, errors that leave the connection
//! usable, oversized messages, and the latency histogram. Linux only.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const pg = @import("pg_client");

var assertions: usize = 0;
fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.PgClientContract;
}

const big_field = 96 * 1024;
const Client = pg.Conn(128 * 1024, 4096);
var client: Client = .{};
var server_in: [65536]u8 = undefined;
var server_out: [1 << 20]u8 = undefined;
var server_out_len: usize = 0;
var listen_fd: i32 = -1;

fn put(b: []const u8) void {
    @memcpy(server_out[server_out_len..][0..b.len], b);
    server_out_len += b.len;
}
fn msg(kind: u8, body: []const u8) void {
    var head: [5]u8 = undefined;
    head[0] = kind;
    std.mem.writeInt(u32, head[1..5], @intCast(body.len + 4), .big);
    put(&head);
    put(body);
}
fn send(fd: i32) void {
    var sent: usize = 0;
    while (sent < server_out_len) sent += linux.sendto(fd, server_out[sent..server_out_len].ptr, server_out_len - sent, linux.MSG.NOSIGNAL, null, 0);
    server_out_len = 0;
}
/// Read frontend messages until one of kind `until` (startup has no kind).
fn readUntil(fd: i32, until: u8, startup: bool) usize {
    var have: usize = 0;
    var pos: usize = 0;
    var seen: usize = 0;
    while (true) {
        const head: usize = if (startup and seen == 0) 4 else 5;
        while (have - pos < head) have += linux.recvfrom(fd, server_in[have..].ptr, server_in.len - have, 0, null, null);
        const len_at = if (head == 4) pos else pos + 1;
        const len = std.mem.readInt(u32, server_in[len_at..][0..4], .big);
        const total = (head - 4) + len;
        while (have - pos < total) have += linux.recvfrom(fd, server_in[have..].ptr, server_in.len - have, 0, null, null);
        const kind = if (head == 4) 0 else server_in[pos];
        pos += total;
        seen += 1;
        if (startup or kind == until) return seen;
    }
}

fn row(fields: []const ?[]const u8) void {
    var body: [big_field + 256]u8 = undefined;
    std.mem.writeInt(u16, body[0..2], @intCast(fields.len), .big);
    var at: usize = 2;
    for (fields) |f| {
        if (f) |v| {
            std.mem.writeInt(i32, body[at..][0..4], @intCast(v.len), .big);
            @memcpy(body[at + 4 ..][0..v.len], v);
            at += 4 + v.len;
        } else {
            std.mem.writeInt(i32, body[at..][0..4], -1, .big);
            at += 4;
        }
    }
    msg('D', body[0..at]);
}

var filler: [big_field]u8 = undefined;
var too_big: [200 * 1024]u8 = undefined;

fn backend() void {
    const fd: i32 = @intCast(linux.accept4(listen_fd, null, null, linux.SOCK.CLOEXEC));
    _ = readUntil(fd, 0, true);
    msg('R', &.{ 0, 0, 0, 0 });
    msg('S', "server_version\x0018.0\x00");
    msg('K', &.{ 0, 0, 0, 1, 0, 0, 0, 2 });
    msg('Z', "I");
    send(fd);
    // 1: Parse + Bind + Execute + Sync -> three rows, two of them large.
    const n = readUntil(fd, 'S', false);
    _ = n;
    msg('1', "");
    msg('2', "");
    for (0..3) |i| {
        if (i == 1) row(&.{ "1", null, "x" }) else row(&.{ "7", &filler, null });
    }
    msg('C', "SELECT 3\x00");
    msg('Z', "I");
    send(fd);
    // 2: an error, then ReadyForQuery.
    _ = readUntil(fd, 'S', false);
    msg('E', "SERROR\x00C42P01\x00Mrelation \"nope\" does not exist\x00\x00");
    msg('Z', "I");
    send(fd);
    // 3: the connection is still usable.
    _ = readUntil(fd, 'S', false);
    msg('2', "");
    row(&.{"42"});
    msg('C', "SELECT 1\x00");
    msg('Z', "I");
    send(fd);
    // 4: a message larger than the client's receive buffer.
    _ = readUntil(fd, 'S', false);
    msg('D', &too_big);
    send(fd);
    _ = linux.close(fd);
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    if (!pg.available) {
        std.debug.print("pg_client contract skipped: not Linux\n", .{});
        return;
    }
    @memset(&filler, 'a');
    @memset(&too_big, 0);
    std.mem.writeInt(u16, too_big[0..2], 0, .big);
    listen_fd = @intCast(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP));
    var addr: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    try check(linux.errno(linux.bind(listen_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) == .SUCCESS);
    try check(linux.errno(linux.listen(listen_fd, 4)) == .SUCCESS);
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    _ = linux.getsockname(listen_fd, @ptrCast(&addr), &len);
    const port = std.mem.bigToNative(u16, addr.port);
    const thread = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, backend, .{});

    try client.connect(.{ 127, 0, 0, 1 }, port, "postgres", "ramsql", "");
    try check(client.status == 'I');

    // 1: pipelined extended request with large rows.
    try client.parse("s1", "SELECT $1, $2, $3", &.{ pg.oid_int8, pg.oid_int4, pg.oid_text });
    try client.bind("s1", &.{ .{ .int8 = -5 }, .{ .int4 = 9 }, .{ .text = "t" } }, false);
    try client.execute();
    try client.sync();
    try client.flush();
    var rows: usize = 0;
    var bytes: usize = 0;
    var nulls: usize = 0;
    while (true) {
        const m = try client.message();
        if (m.kind == 'Z') break;
        if (m.kind != 'D') continue;
        rows += 1;
        var f = try pg.Fields.init(m.body);
        try check(f.count() == 3);
        while (true) switch (try f.next()) {
            .end => break,
            .null => nulls += 1,
            .value => |v| bytes += v.len,
        };
    }
    try check(rows == 3 and nulls == 3 and bytes == 2 * (1 + big_field) + 2);

    // 2: an error leaves the connection usable.
    try client.bind("s1", &.{ .null, .{ .int4 = 1 }, .{ .text = "" } }, true);
    try client.execute();
    try client.sync();
    try client.flush();
    if (client.drain()) |_| try check(false) else |err| try check(err == error.ServerError);
    try check(std.mem.eql(u8, client.lastError().code, "42P01"));
    try check(std.mem.indexOf(u8, client.lastError().text, "nope") != null);

    // 3: next request answers.
    try client.bind("s1", &.{ .{ .int8 = 1 }, .{ .int4 = 1 }, .{ .text = "" } }, false);
    try client.execute();
    try client.sync();
    try client.flush();
    var answer: []const u8 = "";
    while (true) {
        const m = try client.message();
        if (m.kind == 'Z') break;
        if (m.kind == 'D') {
            var f = try pg.Fields.init(m.body);
            switch (try f.next()) {
                .value => |v| answer = v,
                else => {},
            }
            try check(std.mem.eql(u8, answer, "42"));
        }
    }
    try check(std.mem.eql(u8, answer, "42"));

    // 4: oversized message.
    try client.sync();
    try client.flush();
    if (client.message()) |_| try check(false) else |err| try check(err == error.MessageTooLarge);
    client.close();
    thread.join();

    // Histogram: quantiles within one bucket step (about 3%).
    var h: pg.Histogram = .{};
    for (1..100_001) |i| h.record(@intCast(i * 1000));
    try check(h.n == 100_000 and h.min_ns == 1000 and h.max_ns == 100_000_000);
    const p50 = h.quantile(0.5);
    const p99 = h.quantile(0.99);
    try check(p50 <= 50_000_000 and p50 >= 48_000_000);
    try check(p99 <= 99_000_000 and p99 >= 96_000_000);
    try check(h.mean() == 50_000_500);
    var g: pg.Histogram = .{};
    g.record(5);
    g.merge(&h);
    try check(g.n == 100_001 and g.min_ns == 5 and g.quantile(0) == 5);

    std.debug.print("pg_client contract: {d} assertions\n", .{assertions});
}
