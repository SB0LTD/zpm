//! What a server sends a client whose login did not complete in time, in
//! each protocol's own error packet (postgres.authenticationTimeoutError,
//! postgres.idleSessionTimeoutError, mysql and tds Session.loginTimeout).
//! Sessions live in per-declaration static storage, so the contract runs on
//! a 4 MiB stack like RAMSQL's threads.
const std = @import("std");
const sql = @import("sql");
const db_store = @import("db_store");
const postgres = @import("postgres");
const mysql = @import("mysql");
const tds = @import("tds");
const Raw = sql.Database(.{ .tables = 2, .columns = 4, .rows_per_table = 4, .name_bytes = 63, .text_bytes = 64, .integer_bits = 32 });
const Store = db_store.Store(Raw);
const DB = Store.Connection;
const MySql = mysql.Session(DB);
const Tds = tds.Session(DB);
var assertions: usize = 0;
var store: Store = .{};
var my_output: [MySql.responseCapacity()]u8 = undefined;
var tds_output: [Tds.responseCapacity()]u8 = undefined;

fn check(value: bool) !void {
    assertions += 1;
    if (!value) {
        std.debug.print("login timeout assertion {d} failed\n", .{assertions});
        return error.LoginTimeoutContractFailed;
    }
}

fn postgresErrors() !void {
    var output: [256]u8 = undefined;
    const login = "E\x00\x00\x00\x43SFATAL\x00VFATAL\x00C57014\x00Mcanceling authentication due to timeout\x00\x00";
    const login_bytes = output[0..try postgres.authenticationTimeoutError(&output)];
    try check(login_bytes.len == login.len);
    // The length counts itself and everything after the type byte.
    try check(std.mem.readInt(u32, login_bytes[1..5], .big) == login_bytes.len - 1);
    try check(login_bytes[0] == 'E' and std.mem.eql(u8, login_bytes[5..], login[5..]));
    const idle_bytes = output[0..try postgres.idleSessionTimeoutError(&output)];
    try check(std.mem.readInt(u32, idle_bytes[1..5], .big) == idle_bytes.len - 1);
    try check(std.mem.eql(u8, idle_bytes[5..], "SFATAL\x00VFATAL\x00C57P05\x00Mterminating connection due to idle-session timeout\x00\x00"));
    var small: [16]u8 = undefined;
    try check(if (postgres.authenticationTimeoutError(&small)) |_| false else |err| err == error.BufferTooSmall);
}

fn mysqlError() !void {
    const session = &struct { var static_fixture: MySql = undefined; }.static_fixture;
    session.* = .{};
    // Nothing to say before the greeting: the client expects that first.
    try check(if (session.loginTimeout(&my_output)) |_| false else |err| err == error.InvalidState);
    _ = try session.begin(&my_output);
    // A buffer that is too small leaves the session as it was.
    var small: [8]u8 = undefined;
    try check(if (session.loginTimeout(&small)) |_| false else |err| err == error.BufferTooSmall);
    try check(!session.closed);
    const wanted = "\x16\x00\x00\x01\xff\x13\x04#08S01Bad handshake";
    try check(std.mem.eql(u8, my_output[0..try session.loginTimeout(&my_output)], wanted));
    try check(session.closed and !session.authenticated);
    try check(if (session.loginTimeout(&my_output)) |_| false else |err| err == error.InvalidState);
}

fn tdsError() !void {
    store = .{};
    const db = &struct { var static_fixture: DB = undefined; }.static_fixture;
    db.* = .{ .store = &store, .id = 1 };
    const session = &struct { var static_fixture: Tds = undefined; }.static_fixture;
    for ([_]usize{ 0, 3 }) |received| {
        session.* = .{};
        // A PRELOGIN header whose rest never arrives.
        const partial = [_]u8{ 0x12, 1, 0 };
        if (received != 0) {
            const reply = try session.handle(db, partial[0..received], &tds_output);
            try check(reply.written == 0 and !reply.close);
        }
        const packet = tds_output[0..try session.loginTimeout(&tds_output)];
        try check(packet.len > 8 + 20 and packet[0] == 4 and packet[1] == 1);
        try check(std.mem.readInt(u16, packet[2..4], .big) == packet.len);
        try check(packet[8] == 0xaa); // ERROR
        try check(std.mem.readInt(u32, packet[11..15], .little) == 17830);
        // The token's length reaches exactly to the DONE token after it.
        const token: usize = std.mem.readInt(u16, packet[9..11], .little);
        try check(packet.len == 8 + 3 + token + 13 and packet[11 + token] == 0xfd);
        // DONE says the request failed.
        try check(packet[12 + token] & 2 != 0);
        try check(session.state == .closed);
        try check(if (session.loginTimeout(&tds_output)) |_| false else |err| err == error.InvalidState);
    }
}

pub fn main(init: std.process.Init) !void {
    try postgresErrors();
    try mysqlError();
    try tdsError();
    var buffer: [128]u8 = undefined;
    const report = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"login-timeout\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
