//! The engine process behind client.sig on macOS. One thread owns it: that
//! thread starts it, reads and writes without waiting, and takes its entry
//! away in `end`. Until then its number belongs to nobody else. An engine
//! whose app is gone sees the end of its input and leaves by itself.
const std = @import("std");
const c = std.c;

pub const SpawnError = error{ NotFound, BadPath, StartFailed };
const no_sigpipe = 73; // F_SETNOSIGPIPE, <sys/fcntl.h>
const dup_cloexec = 67; // F_DUPFD_CLOEXEC

const C = struct {
    extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;
    extern "c" fn posix_spawnattr_setsigmask(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;
    extern "c" fn setpriority(which: c_int, who: c_uint, value: c_int) c_int;
};

pub const Child = struct {
    pid: c_int = 0,
    input: c_int = -1,
    output: c_int = -1,
    errors: c_int = -1,

    pub fn start(self: *Child, program: []const u8, model: []const u8, threads: u32) SpawnError!void {
        self.* = .{};
        var text: [4096]u8 = undefined;
        var used: usize = 0;
        if (program.len == 0 or model.len == 0) return error.BadPath;
        const path = try put(program, &text, &used);
        var number: [12]u8 = undefined;
        const argv = [_]?[*:0]const u8{
            path,
            "--model",
            try put(model, &text, &used),
            "--threads",
            try put(std.fmt.bufPrint(&number, "{d}", .{threads}) catch unreachable, &text, &used),
            null,
        };
        var theirs: [3]c_int = .{ -1, -1, -1 };
        defer for (theirs) |fd| shut(fd);
        errdefer self.end();
        try pipe(&theirs[0], &self.input);
        try pipe(&self.output, &theirs[1]);
        try pipe(&self.errors, &theirs[2]);
        if (c.fcntl(self.input, no_sigpipe, @as(c_int, 1)) < 0) return error.StartFailed;
        const at_once: c_int = @bitCast(@as(c.O, .{ .NONBLOCK = true }));
        for ([_]c_int{ self.input, self.output, self.errors }) |fd| {
            const flags = c.fcntl(fd, c.F.GETFL);
            if (flags < 0 or c.fcntl(fd, c.F.SETFL, flags | at_once) < 0) return error.StartFailed;
        }

        var actions: c.posix_spawn_file_actions_t = undefined;
        if (c.posix_spawn_file_actions_init(&actions) != 0) return error.StartFailed;
        defer _ = c.posix_spawn_file_actions_destroy(&actions);
        for (theirs, 0..) |fd, to| if (c.posix_spawn_file_actions_adddup2(&actions, fd, @intCast(to)) != 0) return error.StartFailed;
        var attr: c.posix_spawnattr_t = undefined;
        if (c.posix_spawnattr_init(&attr) != 0) return error.StartFailed;
        defer _ = c.posix_spawnattr_destroy(&attr);
        // A group of its own, everything else closed, signals as a program
        // expects them. (9 and 17, KILL and STOP, can not be anything else)
        const every: c.sigset_t = ~@as(c.sigset_t, (1 << 8) | (1 << 16));
        const none: c.sigset_t = 0;
        if (c.posix_spawnattr_setflags(&attr, .{ .SETPGROUP = true, .CLOEXEC_DEFAULT = true, .SETSIGDEF = true, .SETSIGMASK = true }) != 0 or
            c.posix_spawnattr_setpgroup(&attr, 0) != 0 or
            C.posix_spawnattr_setsigdefault(&attr, &every) != 0 or
            C.posix_spawnattr_setsigmask(&attr, &none) != 0) return error.StartFailed;
        var pid: c.pid_t = 0;
        const failed = c.posix_spawn(&pid, path, &actions, &attr, @ptrCast(&argv), @ptrCast(c.environ));
        if (failed != 0) return if (failed == 2 or failed == 20) error.NotFound else error.StartFailed; // ENOENT, ENOTDIR
        self.pid = pid;
        // The app and what the user does come first.
        _ = C.setpriority(0, @intCast(pid), 5);
    }

    /// What is there now, 0 when nothing is; null: the other side is gone.
    pub fn read(fd: c_int, out: []u8) ?usize {
        if (fd < 0) return null;
        const n = c.read(fd, out.ptr, out.len);
        if (n > 0) return @intCast(n);
        if (n == 0) return null;
        return switch (c.errno(n)) {
            .INTR, .AGAIN => 0,
            else => null,
        };
    }
    /// False: nobody reads it any more.
    pub fn write(self: *Child, bytes: []const u8) bool {
        var rest = bytes;
        while (rest.len != 0) {
            const n = c.write(self.input, rest.ptr, rest.len);
            if (n > 0) {
                rest = rest[@intCast(n)..];
                continue;
            }
            switch (c.errno(n)) {
                .INTR => {},
                .AGAIN => _ = poll(self.input, c.POLL.OUT, 250),
                else => return false,
            }
        }
        return true;
    }
    /// Until an answer is there, a millisecond at most.
    pub fn pause(self: *Child) void {
        _ = poll(self.output, c.POLL.IN, 1);
    }

    /// Gives it `ms` to leave by itself.
    pub fn leave(self: *Child, ms: u32) void {
        const from = now();
        while (self.pid > 0) {
            const got = c.waitpid(self.pid, null, 1); // (WNOHANG)
            if (got == self.pid) {
                self.pid = 0;
                return;
            }
            if (now() -| from >= ms) return;
            _ = c.poll(&none_to_ask, 0, 2);
        }
    }
    /// Ends it if it still runs.
    pub fn end(self: *Child) void {
        for ([_]*c_int{ &self.input, &self.output, &self.errors }) |fd| {
            shut(fd.*);
            fd.* = -1;
        }
        if (self.pid <= 0) return;
        _ = c.kill(-self.pid, .KILL);
        while (c.waitpid(self.pid, null, 0) < 0) {
            if (c.errno(@as(c_int, -1)) != .INTR) break;
        }
        self.pid = 0;
    }
};

var none_to_ask: [1]c.pollfd = .{.{ .fd = -1, .events = 0, .revents = 0 }};
fn poll(fd: c_int, events: i16, ms: c_int) bool {
    var item: [1]c.pollfd = .{.{ .fd = fd, .events = events, .revents = 0 }};
    return c.poll(&item, 1, ms) > 0;
}
/// Milliseconds of a clock that never goes back.
pub fn now() u64 {
    var t: c.timespec = undefined;
    if (c.clock_gettime(.MONOTONIC_RAW, &t) != 0) return 0;
    return @as(u64, @intCast(t.sec)) * 1000 + @as(u64, @intCast(t.nsec)) / std.time.ns_per_ms;
}
fn put(text: []const u8, out: []u8, used: *usize) error{BadPath}![*:0]const u8 {
    if (std.mem.findScalar(u8, text, 0) != null or text.len + 1 > out.len - used.*) return error.BadPath;
    const to = out[used.*..][0 .. text.len + 1];
    @memcpy(to[0..text.len], text);
    to[text.len] = 0;
    used.* += to.len;
    return to[0..text.len :0].ptr;
}
fn shut(fd: c_int) void {
    if (fd >= 0) _ = c.close(fd);
}
/// Neither end is inherited, and neither is 0, 1 or 2, which the child's own
/// are put over.
fn pipe(reading: *c_int, writing: *c_int) error{StartFailed}!void {
    var ends: [2]c_int = undefined;
    if (c.pipe(&ends) != 0) return error.StartFailed;
    for (&ends) |*fd| {
        if (fd.* > 2) {
            _ = c.fcntl(fd.*, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
            continue;
        }
        const higher = c.fcntl(fd.*, dup_cloexec, @as(c_int, 3));
        if (higher < 0) {
            for (ends) |x| shut(x);
            return error.StartFailed;
        }
        shut(fd.*);
        fd.* = higher;
    }
    reading.* = ends[0];
    writing.* = ends[1];
}

test "a process that answers, leaves, or is ended" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    var child: Child = .{};
    try t.expectError(error.NotFound, child.start("/no/such/program", "x", 1));
    // (it says its arguments and goes)
    try child.start("/bin/echo", "a b", 3);
    var got: [64]u8 = undefined;
    var n: usize = 0;
    while (Child.read(child.output, got[n..])) |more| {
        n += more;
        child.pause();
    }
    try t.expectEqualStrings("--model a b --threads 3\n", got[0..n]);
    child.leave(2000);
    try t.expectEqual(0, child.pid);
    child.end();
}
