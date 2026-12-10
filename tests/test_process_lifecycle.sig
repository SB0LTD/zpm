//! Process lifecycle contract: handlers install once; an application request
//! is graceful and never escalates; on POSIX a real SIGTERM reaches the
//! handler as a graceful request; outside the Service Control Manager the
//! Windows service dispatcher says so; systemd notification fails closed on
//! bad sockets. The bounded TCP client connects to a listener, exchanges
//! bytes, and reports a refused port as ConnectFailed.
const std = @import("std");
const builtin = @import("builtin");
const lifecycle = @import("process_lifecycle");
const tcp = @import("tcp_server");
const tcp_client = @import("tcp_client");
var assertions: usize = 0;
fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.ProcessLifecycleContractFailed;
}

fn serviceBody() u8 {
    return 7;
}

fn lifecycleContract() !void {
    try check(!lifecycle.requested());
    try check(lifecycle.event() == .none);
    if (!lifecycle.available) return;
    try lifecycle.install(.{ .immediate_status = 3, .immediate_notice = "contract: immediate exit\n" });
    if (lifecycle.install(.{})) |_| return error.SecondInstallAccepted else |err| try check(err == error.AlreadyInstalled);
    try check(lifecycle.processId() != 0);

    // Application requests are graceful: two of them do not exit.
    lifecycle.request(.application);
    lifecycle.request(.service_stop);
    try check(lifecycle.requests() == 2);
    try check(lifecycle.event() == .application);
    try check(std.mem.eql(u8, lifecycle.eventName(lifecycle.event()), "application request"));
    lifecycle.resetForTesting();
    try check(!lifecycle.requested());

    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            try check(linux.errno(linux.kill(linux.getpid(), .TERM)) == .SUCCESS);
            // Delivery to this (only) thread happens before kill returns
            // or at the next kernel exit; spin briefly to be certain.
            var spins: usize = 0;
            while (!lifecycle.requested() and spins < 1000000) : (spins += 1) std.atomic.spinLoopHint();
            try check(lifecycle.requests() == 1);
            try check(lifecycle.event() == .terminate);
            lifecycle.resetForTesting();
            if (lifecycle.systemdNotify("relative", "READY=1")) |_| return error.RelativeSocketAccepted else |err| try check(err == error.NotifyFailed);
            if (lifecycle.systemdNotify("/nonexistent/ramsql-notify", "READY=1")) |_| return error.MissingSocketAccepted else |err| try check(err == error.NotifyFailed);
        },
        .macos => {
            try check(std.c.kill(std.c.getpid(), .TERM) == 0);
            var spins: usize = 0;
            while (!lifecycle.requested() and spins < 1000000) : (spins += 1) std.atomic.spinLoopHint();
            try check(lifecycle.requests() == 1);
            try check(lifecycle.event() == .terminate);
            lifecycle.resetForTesting();
        },
        .windows => {
            if (lifecycle.serviceRun("ZpmContract", &serviceBody)) |_| return error.DispatcherOutsideScm else |err| try check(err == error.NotUnderServiceControlManager);
            if (lifecycle.serviceRun("", &serviceBody)) |_| return error.EmptyNameAccepted else |err| try check(err == error.InvalidName);
            // No service status handle: both are no-ops.
            lifecycle.serviceReady();
            lifecycle.serviceStopping(1000);
        },
        else => {},
    }
    if (builtin.os.tag != .linux) {
        if (lifecycle.systemdNotify("/run/systemd/notify", "READY=1")) |_| return error.NotifyOutsideLinux else |err| try check(err == error.UnsupportedPlatform);
    }
}

fn clientContract() !void {
    try tcp.init();
    defer tcp.deinit();
    const listener = try tcp.listen(.{ 127, 0, 0, 1 }, 0);
    const port = try tcp.localPort(listener);
    const client = try tcp_client.connect(.{ 127, 0, 0, 1 }, port, 5000);
    defer tcp.close(client);
    var accepted: ?tcp.Socket = null;
    var spins: usize = 0;
    while (accepted == null and spins < 500) : (spins += 1) {
        var readable = [1]bool{false};
        var writable = [1]bool{false};
        if (try tcp.waitMasked(listener, &.{tcp.invalid_socket}, &readable, &writable, 10)) accepted = try tcp.accept(listener);
    }
    const server = accepted orelse return error.ConnectionNotAccepted;
    defer tcp.close(server);
    try check(((try tcp.send(client, "ping")) orelse 0) == 4);
    var buffer: [8]u8 = undefined;
    var received: usize = 0;
    spins = 0;
    while (received < 4 and spins < 500) : (spins += 1) {
        received += (try tcp.recv(server, buffer[received..])) orelse {
            var readable = [1]bool{true};
            var writable = [1]bool{false};
            _ = try tcp.waitMasked(tcp.invalid_socket, &.{server}, &readable, &writable, 10);
            continue;
        };
    }
    try check(received == 4 and std.mem.eql(u8, buffer[0..4], "ping"));
    // Closing the listener frees its port: a connect there is refused.
    tcp.close(listener);
    if (tcp_client.connect(.{ 127, 0, 0, 1 }, port, 5000)) |socket| {
        tcp.close(socket);
        return error.ClosedPortAccepted;
    } else |err| try check(err == error.ConnectFailed or err == error.ConnectTimedOut);
}

pub fn main(init: std.process.Init) !void {
    try lifecycleContract();
    try clientContract();
    var buffer: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "{{\"suite\":\"process_lifecycle\",\"pass\":true,\"assertions\":{d},\"os\":\"{s}\"}}\n", .{ assertions, @tagName(builtin.os.tag) });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}
