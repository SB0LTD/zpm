//! Hosted contracts for helpers RamSQL's platform layer prefers:
//! worker_thread.sleepMicroseconds, db_file.readNamed, tcp_server.peerIpv4,
//! wall_clock.monotonicNs.
const std = @import("std");
const builtin = @import("builtin");
const threads = @import("worker_thread");
const db_file = @import("db_file");
const tcp = @import("tcp_server");
const wall_clock = @import("wall_clock");

var assertions: usize = 0;
fn check(ok: bool, what: []const u8) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("host helper contract failed: {s}\n", .{what});
        return error.HostHelperContract;
    }
}

pub fn main() !void {
    // Timer sleep on the monotonic clock.
    const before = try wall_clock.monotonicNs();
    threads.sleepMicroseconds(20_000);
    const after = try wall_clock.monotonicNs();
    try check(after - before >= 19_000_000, "sleepMicroseconds sleeps at least the request");
    try check(after - before < 2_000_000_000, "sleepMicroseconds returns");
    threads.sleepMicroseconds(0);

    // Whole small named files.
    var name_buffer: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "host-helpers-{d}.conf", .{@intFromPtr(&name_buffer) & 0xffffff});
    db_file.remove(name) catch {};
    {
        var file = try db_file.File.createExclusive(name);
        defer file.close();
        try file.appendAll("verifier=SCRAM-SHA-256$4096");
        try file.sync();
    }
    defer db_file.remove(name) catch {};
    var buffer: [64]u8 = undefined;
    const n = try db_file.readNamed(name, &buffer);
    try check(std.mem.eql(u8, buffer[0..n], "verifier=SCRAM-SHA-256$4096"), "readNamed returns the whole file");
    var small: [4]u8 = undefined;
    try check(db_file.readNamed(name, &small) == error.FileReadFailed, "a file larger than the buffer is refused");
    try check(db_file.readNamed("host-helpers-absent.conf", &buffer) == error.FileNotFound, "a missing file is FileNotFound");

    // A listener has no peer.
    try tcp.init();
    defer tcp.deinit();
    const listener = try tcp.listen(.{ 127, 0, 0, 1 }, 0);
    defer tcp.close(listener);
    try check(tcp.peerIpv4(listener) == null, "a listener has no IPv4 peer");
    try check(tcp.peerIpv4(tcp.invalid_socket) == null, "an invalid socket has no peer");

    std.debug.print("{{\"suite\":\"platform_host_helpers\",\"pass\":true,\"assertions\":{d},\"os\":\"{s}\"}}\n", .{ assertions, @tagName(builtin.os.tag) });
}
