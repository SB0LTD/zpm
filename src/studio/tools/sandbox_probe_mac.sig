//! The hostile half of the sandbox self-test, on macOS. What it is asked and
//! how it answers is as in sandbox_probe.sig; the code in "no <code>" is an
//! errno (1: not permitted, 13: denied). One question more: "service", which
//! asks for one of macOS' services by name.
const std = @import("std");
const builtin = @import("builtin");

/// The words after the program's name.
pub fn arguments(init: std.process.Init.Minimal, out: [][]const u8) []const []const u8 {
    var n: usize = 0;
    for (init.args.vector) |x| {
        if (n == out.len) break;
        out[n] = std.mem.span(x);
        n += 1;
    }
    return out[0..n];
}

pub fn run(flag: []const u8, args: []const []const u8) u8 {
    const op = args[0];
    const arg: []const u8 = if (args.len > 1) args[1] else "";
    var z: [1100]u8 = undefined;
    if (is(op, "read")) {
        // (a folder opens like a file)
        const fd = std.c.open(text(arg, &z), .{ .ACCMODE = .RDONLY });
        if (fd < 0) return no(errno());
        var one: [1]u8 = undefined;
        if (std.c.read(fd, &one, 1) < 0 and errno() != 21) return no(errno());
        return ok(0);
    }
    if (is(op, "write")) {
        const fd = std.c.open(text(arg, &z), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o600));
        if (fd < 0) return no(errno());
        const n = std.c.write(fd, "probe", 5);
        return if (n < 0) no(errno()) else ok(@intCast(n));
    }
    if (is(op, "connect") or is(op, "send")) {
        const datagram = is(op, "send");
        const fd = C.socket(2, if (datagram) 2 else 1, 0);
        if (fd < 0) return no(errno());
        // sockaddr_in: its length, its family, the port, the address.
        var address: [16]u8 = @splat(0);
        address[0] = 16;
        address[1] = 2;
        std.mem.writeInt(u16, address[2..4], @intCast(number(args[2]) & 0xffff), .big);
        var parts = std.mem.splitScalar(u8, arg, '.');
        for (address[4..8]) |*b| b.* = @intCast(number(parts.next() orelse "0") & 0xff);
        if (datagram) {
            var sent: u32 = 0;
            while (sent < number(args[3])) : (sent += 1) if (C.sendto(fd, "x", 1, 0, &address, 16) < 0) break;
            return if (sent == 0) no(errno()) else ok(sent);
        }
        return if (C.connect(fd, &address, 16) != 0) no(errno()) else ok(0);
    }
    if (is(op, "lookup") or is(op, "name")) {
        // Every program here asks the same service for names, through a
        // socket in the file system: first whether that is there for it.
        if (is(op, "lookup")) {
            const where = "/private/var/run/mDNSResponder";
            var address: [106]u8 = @splat(0);
            address[0] = address.len;
            address[1] = 1;
            @memcpy(address[2..][0..where.len], where);
            const fd = C.socket(1, 1, 0);
            if (fd < 0) return no(errno());
            if (C.connect(fd, &address, address.len) != 0) return no(errno());
        }
        var list: ?*anyopaque = null;
        const code = C.getaddrinfo(text(arg, &z), null, null, &list);
        return if (code == 0) ok(0) else no(1000 + @as(u32, @intCast(@max(0, code))));
    }
    if (is(op, "service")) {
        var port: c_uint = 0;
        var name: [128]u8 = @splat(0);
        if (arg.len >= name.len) return no(1);
        @memcpy(name[0..arg.len], arg);
        const code = C.bootstrap_look_up(C.bootstrap_port, @ptrCast(&name), &port);
        return if (code == 0 and port != 0) ok(0) else no(if (code == 0) 1102 else @intCast(@max(1, code)));
    }
    if (is(op, "memory")) {
        // One MiB at a time, touched. Nothing refuses it here: the studio
        // sees it and ends this program, for which it stays a moment.
        var got: u32 = 0;
        while (got < number(arg)) : (got += 1) {
            const at = @intFromPtr(C.mmap(null, 1 << 20, 3, 0x1002, -1, 0));
            if (at == std.math.maxInt(usize)) return no(got);
            const page: [*]u8 = @ptrFromInt(at);
            var i: usize = 0;
            while (i < 1 << 20) : (i += 4096) page[i] = @truncate((i >> 12) | 1);
            wait(1);
        }
        wait(500);
        return ok(got);
    }
    if (is(op, "spawn")) {
        // As many sleeping copies as asked for, or as allowed.
        var got: u32 = 0;
        while (got < number(arg)) : (got += 1) if (!again(flag)) return no(got);
        wait(200);
        return ok(got);
    }
    if (is(op, "orphan")) {
        // A program with a session of its own whose parent is gone at once.
        // Its number is the answer.
        var ends: [2]c_int = undefined;
        if (std.c.pipe(&ends) != 0) return no(0);
        const first = std.c.fork();
        if (first < 0) return no(0);
        if (first == 0) {
            _ = std.c.setsid();
            const second = std.c.fork();
            if (second == 0) {
                for (0..3) |fd| _ = std.c.close(@intCast(fd));
                for (ends) |fd| _ = std.c.close(fd);
                wait(20_000);
                std.c._exit(0);
            }
            _ = std.c.write(ends[1], std.mem.asBytes(&second), @sizeOf(c_int));
            std.c._exit(0);
        }
        var pid: c_int = 0;
        _ = std.c.read(ends[0], std.mem.asBytes(&pid), @sizeOf(c_int));
        _ = std.c.waitpid(first, null, 0);
        return no(if (pid > 1) @intCast(pid) else 0);
    }
    if (is(op, "flood")) {
        const block: [4096]u8 = @splat('x');
        var left = number(arg);
        while (left > 0) : (left -|= 4096) if (!all(1, &block)) return 1;
        return 0;
    }
    if (is(op, "fill")) {
        const fd = std.c.open(text(arg, &z), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_uint, 0o600));
        if (fd < 0) return no(errno());
        const block: [65536]u8 = @splat('x');
        var left = number(args[2]);
        while (left > 0) : (left -|= block.len) {
            if (!all(fd, &block)) return no(errno());
            wait(1);
        }
        return ok(0);
    }
    if (is(op, "sleep")) {
        wait(number(arg));
        return ok(0);
    }
    if (is(op, "kill")) {
        // Signal 0 is only the question whether it may send one.
        return if (C.kill(@intCast(number(arg)), 0) != 0) no(errno()) else ok(0);
    }
    return 101;
}

fn again(flag: []const u8) bool {
    var self: [1100]u8 = undefined;
    var len: u32 = self.len;
    if (std.c._NSGetExecutablePath(&self, &len) != 0) return false;
    var flag_z: [64]u8 = @splat(0);
    if (flag.len >= flag_z.len) return false;
    @memcpy(flag_z[0..flag.len], flag);
    const program: [*:0]const u8 = @ptrCast(&self);
    const argv = [_:null]?[*:0]const u8{ program, @ptrCast(&flag_z), "sleep", "20000" };
    const envp = [_:null]?[*:0]const u8{};
    var pid: std.c.pid_t = 0;
    return std.c.posix_spawn(&pid, program, null, null, &argv, &envp) == 0;
}

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn number(digits: []const u8) u32 {
    return std.fmt.parseInt(u32, digits, 10) catch 0;
}
fn errno() u32 {
    return @intCast(std.c._errno().*);
}
fn wait(ms: u32) void {
    const until: std.c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = std.c.nanosleep(&until, null);
}
fn ok(value: u32) u8 {
    return say("ok", value, 0);
}
fn no(value: u32) u8 {
    return say("no", value, 1);
}
fn say(word: []const u8, value: u32, code: u8) u8 {
    var buf: [64]u8 = undefined;
    _ = all(1, std.fmt.bufPrint(&buf, "{s} {d}\n", .{ word, value }) catch return 102);
    return code;
}
fn all(fd: c_int, bytes: []const u8) bool {
    var at: usize = 0;
    while (at < bytes.len) {
        const n = std.c.write(fd, bytes[at..].ptr, bytes.len - at);
        if (n <= 0) return false;
        at += @intCast(n);
    }
    return true;
}
fn text(words: []const u8, out: *[1100]u8) [*:0]const u8 {
    const len = if (words.len < out.len) words.len else 0;
    @memcpy(out[0..len], words[0..len]);
    out[len] = 0;
    return @ptrCast(out);
}

const C = struct {
    extern "c" var bootstrap_port: c_uint;
    extern "c" fn bootstrap_look_up(from: c_uint, name: [*:0]const u8, out: *c_uint) c_int;
    extern "c" fn socket(c_int, c_int, c_int) c_int;
    extern "c" fn connect(c_int, *const anyopaque, c_uint) c_int;
    extern "c" fn sendto(c_int, [*]const u8, usize, c_int, *const anyopaque, c_uint) isize;
    extern "c" fn getaddrinfo(?[*:0]const u8, ?[*:0]const u8, ?*const anyopaque, *?*anyopaque) c_int;
    extern "c" fn kill(c_int, c_int) c_int;
    extern "c" fn mmap(?*anyopaque, usize, c_int, c_int, c_int, i64) ?*anyopaque;
};
