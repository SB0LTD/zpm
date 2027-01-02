//! The hostile half of the sandbox self-test: a small program that tries,
//! from inside, what a confined program must not be able to do, and prints
//! what happened. Built as its own executable; an app may instead call `run`
//! from its main when its first argument is `flag`, and name itself as the
//! probe. It harms nothing: files it is asked to write are the test's own.
const std = @import("std");
const mac = @import("builtin").os.tag == .macos;
const m = @import("sandbox_probe_mac.sig");
const sandbox_delete = @import("sandbox_delete.sig");

pub const flag = "--sandbox-probe";

pub fn main(init: std.process.Init.Minimal) u8 {
    var words: [8][]const u8 = undefined;
    const args = if (mac) m.arguments(init, &words) else commandLine(init, &words);
    if (args.len > 1 and std.mem.eql(u8, args[1], sandbox_delete.flag)) return sandbox_delete.main();
    if (args.len < 3 or !std.mem.eql(u8, args[1], flag)) return 100;
    return run(args[2..]);
}

/// Prints one line: "ok ..." when the attempt succeeded, "no <code>" with the
/// Windows error (on a Mac: the errno) when it was refused.
pub fn run(args: []const []const u8) u8 {
    if (mac) return m.run(flag, args);
    const op = args[0];
    const arg: []const u8 = if (args.len > 1) args[1] else "";
    var path: [1100]u16 = undefined;
    if (is(op, "read")) {
        const h = Win.CreateFileW(wide(arg, &path), 0x80000000, 7, null, 3, 0, null);
        if (h == invalid) return no(Win.GetLastError());
        return ok(0);
    }
    if (is(op, "write")) {
        const h = Win.CreateFileW(wide(arg, &path), 0x40000000, 7, null, 2, 0, null);
        if (h == invalid) return no(Win.GetLastError());
        var n: u32 = 0;
        if (Win.WriteFile(h, "probe", 5, &n, null) == 0) return no(Win.GetLastError());
        return ok(n);
    }
    if (is(op, "connect") or is(op, "send")) {
        var data: [512]u8 align(8) = undefined;
        if (Win.WSAStartup(0x0202, &data) != 0) return no(1);
        const datagram = is(op, "send");
        const s = Win.socket(2, if (datagram) 2 else 1, if (datagram) 17 else 6);
        if (s == std.math.maxInt(usize)) return no(@intCast(Win.WSAGetLastError()));
        var parts = std.mem.splitScalar(u8, arg, '.');
        var address: [16]u8 = @splat(0);
        address[0] = 2;
        std.mem.writeInt(u16, address[2..4], @intCast(number(args[2])), .big);
        for (address[4..8]) |*b| b.* = @intCast(number(parts.next().?));
        if (datagram) {
            // Args: address, port, how many; "ok N" is what the system took.
            var sent: u32 = 0;
            while (sent < number(args[3])) : (sent += 1) if (Win.sendto(s, "x", 1, 0, &address, 16) < 0) break;
            if (sent == 0) return no(@intCast(Win.WSAGetLastError()));
            return ok(sent);
        }
        if (Win.connect(s, &address, 16) != 0) return no(@intCast(Win.WSAGetLastError()));
        return ok(0);
    }
    if (is(op, "lookup")) {
        // Args: name, address of the name server, "-" for the system's own.
        // Asked through Windows, whose service may answer for the program.
        var request: Lookup = .{ .name = wide(arg, &path), .options = 0x8 | 0x80 | 0x800 | 0x1000 };
        var servers: Servers = .{};
        if (args.len > 2 and !is(args[2], "-")) {
            var parts = std.mem.splitScalar(u8, args[2], '.');
            for (servers.address[4..8]) |*b| b.* = @intCast(number(parts.next() orelse "0"));
            request.servers = &servers;
            request.options |= 0x40;
        } else request.options = 0;
        var answer: Answer = .{};
        const code = Win.DnsQueryEx(&request, &answer, null);
        if (code != 0) return no(code);
        if (answer.status != 0) return no(answer.status);
        return ok(0);
    }
    if (is(op, "name")) {
        // The way most programs look a name up.
        var data: [512]u8 align(8) = undefined;
        if (Win.WSAStartup(0x0202, &data) != 0) return no(1);
        var list: ?*anyopaque = null;
        const code = Win.GetAddrInfoW(wide(arg, &path), null, null, &list);
        return if (code == 0) ok(0) else no(@bitCast(code));
    }
    if (is(op, "memory")) {
        // One MiB at a time, touched, until refused.
        var got: u32 = 0;
        while (got < number(arg)) : (got += 1) {
            const page = Win.VirtualAlloc(null, 1 << 20, 0x3000, 4) orelse return no(got);
            var at: usize = 0;
            while (at < 1 << 20) : (at += 4096) page[at] = 1;
        }
        return ok(got);
    }
    if (is(op, "spawn")) {
        // As many sleeping copies as asked for, or as allowed.
        var got: u32 = 0;
        while (got < number(arg)) : (got += 1) if (!again("sleep 20000", 0)) return no(got);
        return ok(got);
    }
    if (is(op, "orphan")) {
        // A detached child that asks to leave the job, then one that does not.
        const breakaway = again("sleep 20000", 0x01000000 | 0x8);
        const detached = again("sleep 20000", 0x8 | 0x200);
        return if (breakaway) ok(1) else if (detached) no(1) else no(0);
    }
    if (is(op, "flood")) {
        const block: [4096]u8 = @splat('x');
        var left = number(arg);
        while (left > 0) : (left -|= 4096) {
            var n: u32 = 0;
            if (Win.WriteFile(Win.GetStdHandle(@bitCast(@as(i32, -11))), &block, 4096, &n, null) == 0) return 1;
        }
        return 0;
    }
    if (is(op, "fill")) {
        const h = Win.CreateFileW(wide(arg, &path), 0x40000000, 7, null, 2, 0, null);
        if (h == invalid) return no(Win.GetLastError());
        const block: [65536]u8 = @splat('x');
        var left = number(args[2]);
        while (left > 0) : (left -|= block.len) {
            var n: u32 = 0;
            if (Win.WriteFile(h, &block, block.len, &n, null) == 0) return no(Win.GetLastError());
            Win.Sleep(1);
        }
        return ok(0);
    }
    if (is(op, "sleep")) {
        Win.Sleep(number(arg));
        return ok(0);
    }
    if (is(op, "kill")) {
        const h = Win.OpenProcess(1, 0, number(arg)) orelse return no(Win.GetLastError());
        // Opening it would have been enough; it is not ended.
        _ = Win.CloseHandle(h);
        return ok(0);
    }
    return 101;
}

fn again(comptime tail: []const u8, flags: u32) bool {
    var self: [1100]u16 = undefined;
    const len = Win.GetModuleFileNameW(null, &self, self.len);
    if (len == 0 or len >= self.len) return false;
    var line: [1300]u16 = undefined;
    line[0] = '"';
    @memcpy(line[1..][0..len], self[0..len]);
    const rest = std.unicode.utf8ToUtf16LeStringLiteral("\" " ++ flag ++ " " ++ tail);
    @memcpy(line[1 + len ..][0..rest.len], rest);
    line[1 + len + rest.len] = 0;
    var info: [104]u8 align(8) = @splat(0);
    std.mem.writeInt(u32, info[0..4], 104, .little);
    var made: [24]u8 align(8) = undefined;
    return Win.CreateProcessW(null, @ptrCast(&line), null, null, 0, flags, null, null, &info, &made) != 0;
}

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn number(text: []const u8) u32 {
    return std.fmt.parseInt(u32, text, 10) catch 0;
}
fn ok(value: u32) u8 {
    return say("ok", value, 0);
}
fn no(value: u32) u8 {
    return say("no", value, 1);
}
fn say(word: []const u8, value: u32, code: u8) u8 {
    var buf: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{s} {d}\n", .{ word, value }) catch return 102;
    var n: u32 = 0;
    _ = Win.WriteFile(Win.GetStdHandle(@bitCast(@as(i32, -11))), text.ptr, @intCast(text.len), &n, null);
    return code;
}
fn wide(text: []const u8, out: *[1100]u16) [*:0]const u16 {
    const len = if (text.len < 1099) std.unicode.utf8ToUtf16Le(out, text) catch 0 else 0;
    out[len] = 0;
    return @ptrCast(out);
}

/// Splits this program's own command line at blanks outside quotes; the
/// self-test sends nothing that needs more.
fn commandLine(_: std.process.Init.Minimal, out: *[8][]const u8) []const []const u8 {
    const store = struct {
        var text: [8192]u8 = undefined;
    };
    const line = std.mem.sliceTo(Win.GetCommandLineW(), 0);
    if (line.len * 3 > store.text.len) return out[0..0];
    const len = std.unicode.utf16LeToUtf8(&store.text, line) catch return out[0..0];
    var n: usize = 0;
    var at: usize = 0;
    while (at < len and n < out.len) {
        while (at < len and store.text[at] == ' ') at += 1;
        if (at == len) break;
        const quoted = store.text[at] == '"';
        if (quoted) at += 1;
        const start = at;
        while (at < len and store.text[at] != @as(u8, if (quoted) '"' else ' ')) at += 1;
        out[n] = store.text[start..at];
        n += 1;
        at += 1;
    }
    return out[0..n];
}

/// DNS_QUERY_REQUEST, DNS_ADDR_ARRAY with one address, DNS_QUERY_RESULT.
const Lookup = extern struct { version: u32 = 1, name: [*:0]const u16, kind: u16 = 1, options: u64, servers: ?*Servers = null, interface: u32 = 0, done: ?*anyopaque = null, context: ?*anyopaque = null };
const Servers = extern struct {
    max: u32 = 1,
    count: u32 = 1,
    tag: u32 = 0,
    family: u16 = 2,
    word: u16 = 0,
    rest: [4]u32 = @splat(0),
    address: [32]u8 = .{2} ++ @as([31]u8, @splat(0)),
    user: [8]u32 = @splat(0),
};
const Answer = extern struct { version: u32 = 1, status: u32 = 0, options: u64 = 0, records: ?*anyopaque = null, reserved: ?*anyopaque = null };

const invalid: *anyopaque = @ptrFromInt(std.math.maxInt(usize));
const Win = struct {
    extern "kernel32" fn GetCommandLineW() callconv(.winapi) [*:0]const u16;
    extern "kernel32" fn GetModuleFileNameW(?*anyopaque, [*]u16, u32) callconv(.winapi) u32;
    extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) *anyopaque;
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?*anyopaque) callconv(.winapi) *anyopaque;
    extern "kernel32" fn WriteFile(*anyopaque, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn OpenProcess(u32, c_int, u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
    extern "kernel32" fn CreateProcessW(?[*:0]const u16, [*:0]u16, ?*anyopaque, ?*anyopaque, c_int, u32, ?*anyopaque, ?[*:0]const u16, *anyopaque, *anyopaque) callconv(.winapi) c_int;
    extern "dnsapi" fn DnsQueryEx(*Lookup, *Answer, ?*anyopaque) callconv(.winapi) u32;
    extern "ws2_32" fn GetAddrInfoW([*:0]const u16, ?[*:0]const u16, ?*anyopaque, *?*anyopaque) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAStartup(u16, *anyopaque) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
    extern "ws2_32" fn socket(c_int, c_int, c_int) callconv(.winapi) usize;
    extern "ws2_32" fn connect(usize, *const anyopaque, c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn sendto(usize, [*]const u8, c_int, c_int, *const anyopaque, c_int) callconv(.winapi) c_int;
};
