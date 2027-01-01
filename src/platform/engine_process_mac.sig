//! A child process with its three pipes on macOS, for engine_process.sig.
//!
//! It has a process group of its own, ended as a whole, and inherits nothing
//! but its pipes. One thread calls `reap`: it waits for the end, ends what is
//! left of the group while the group's number still is the child's, and only
//! then takes the child's entry away. Nobody else waits for the process, and
//! a number that may belong to somebody else by now gets no signal.
const std = @import("std");
const worker = @import("worker_thread");
const c = std.c;

pub const SpawnError = error{ NotFound, BadPath, CommandTooLong, StartFailed };
/// The most arguments, the program's name among them.
const max_args = 256;
const no_sigpipe = 73; // F_SETNOSIGPIPE, <sys/fcntl.h>
const dup_cloexec = 67; // F_DUPFD_CLOEXEC

const C = struct {
    /// idtype_t is an enum: P_PID is 1. WEXITED 4, WNOWAIT 0x20 (<sys/wait.h>).
    extern "c" fn waitid(kind: c_int, id: c_uint, info: *anyopaque, options: c_int) c_int;
    extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;
    extern "c" fn posix_spawnattr_setsigmask(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;
};

pub const Child = struct {
    pid: c_int = 0,
    input: c_int = -1,
    output: c_int = -1,
    errors: c_int = -1,

    lock: worker.Mutex = .{},
    /// Its number is no longer ours.
    reaped: bool = false,
    gone: std.atomic.Value(bool) = .init(false),
    left: worker.Signal = .{},
    /// Valid once `gone`: the exit code, or 128 and the signal.
    code: u32 = 0,
    signalled: bool = false,

    /// `text` holds the arguments while the process is started. `program` is a
    /// whole path: it is not searched for, and a short one would be looked up
    /// in `directory`.
    pub fn start(self: *Child, program: []const u8, args: []const []const u8, directory: ?[]const u8, text: []u8) SpawnError!void {
        self.* = .{};
        var used: usize = 0;
        var argv: [max_args + 1]?[*:0]const u8 = undefined;
        if (args.len + 1 > max_args) return error.CommandTooLong;
        const path = try put(program, text, &used);
        if (program.len == 0) return error.BadPath;
        argv[0] = path;
        for (args, argv[1..][0..args.len]) |arg, *to| to.* = try put(arg, text, &used);
        argv[args.len + 1] = null;

        var theirs: [3]c_int = .{ -1, -1, -1 };
        defer for (theirs) |fd| shut(fd);
        errdefer self.close();
        try pipe(&theirs[0], &self.input);
        try pipe(&self.output, &theirs[1]);
        try pipe(&self.errors, &theirs[2]);
        // Our writing neither raises a signal nor waits for ever.
        const at_once: c_int = @bitCast(@as(c.O, .{ .NONBLOCK = true }));
        if (c.fcntl(self.input, no_sigpipe, @as(c_int, 1)) < 0) return error.StartFailed;
        const flags = c.fcntl(self.input, c.F.GETFL);
        if (flags < 0 or c.fcntl(self.input, c.F.SETFL, flags | at_once) < 0) return error.StartFailed;

        var actions: c.posix_spawn_file_actions_t = undefined;
        if (c.posix_spawn_file_actions_init(&actions) != 0) return error.StartFailed;
        defer _ = c.posix_spawn_file_actions_destroy(&actions);
        for (theirs, 0..) |fd, to| if (c.posix_spawn_file_actions_adddup2(&actions, fd, @intCast(to)) != 0) return error.StartFailed;
        if (directory) |d| {
            if (d.len == 0) return error.BadPath;
            if (c.posix_spawn_file_actions_addchdir_np(&actions, try put(d, text, &used)) != 0) return error.StartFailed;
        }
        var attr: c.posix_spawnattr_t = undefined;
        if (c.posix_spawnattr_init(&attr) != 0) return error.StartFailed;
        defer _ = c.posix_spawnattr_destroy(&attr);
        // A group of its own, everything else closed, and signals as a
        // program expects them, whatever this one ignores.
        // (9 and 17, KILL and STOP, can not be anything else)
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
    }

    pub fn close(self: *Child) void {
        for ([_]*c_int{ &self.input, &self.output, &self.errors }) |fd| {
            shut(fd.*);
            fd.* = -1;
        }
    }
    pub fn closeInput(self: *Child) void {
        shut(self.input);
        self.input = -1;
    }

    /// Waits for the end, whatever it takes; once, by one thread.
    pub fn reap(self: *Child) void {
        var info: [32]u64 = undefined; // (siginfo_t is 104 bytes; not read)
        while (C.waitid(1, @intCast(self.pid), &info, 4 | 0x20) != 0) {
            if (c.errno(@as(c_int, -1)) != .INTR) break;
        }
        self.lock.lock();
        _ = c.kill(-self.pid, .KILL);
        var status: c_int = 0;
        while (c.waitpid(self.pid, &status, 0) < 0) {
            if (c.errno(@as(c_int, -1)) != .INTR) break;
        }
        self.reaped = true;
        self.lock.unlock();
        const s: u32 = @bitCast(status);
        self.signalled = s & 0x7f != 0;
        self.code = if (self.signalled) 128 + (s & 0x7f) else (s >> 8) & 0xff;
        self.gone.store(true, .release);
        self.left.notify();
    }

    /// The child and all in its group.
    pub fn end(self: *Child) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (!self.reaped and self.pid > 0) _ = c.kill(-self.pid, .KILL);
    }

    /// False: it still runs after `ms`. Null waits for ever.
    pub fn wait(self: *Child, ms: ?u32) bool {
        const began = now();
        while (true) {
            const epoch = self.left.epoch.load(.acquire);
            if (self.gone.load(.acquire)) return true;
            var most: u32 = 1000;
            if (ms) |limit| {
                const passed = now() -| began;
                if (passed >= limit) return false;
                most = @intCast(@min(most, limit - passed));
            }
            self.left.wait(epoch, most);
        }
    }

    /// Bytes from `output` or `errors`; 0: the end. Something that left the
    /// group may hold a pipe open: with the child gone, silence is the end.
    pub fn read(self: *Child, fd: c_int, out: []u8) usize {
        while (true) {
            const gone = self.gone.load(.acquire);
            if (!ready(fd, c.POLL.IN, 250)) {
                if (gone) return 0;
                continue;
            }
            const n = c.read(fd, out.ptr, @min(out.len, 1 << 30));
            if (n >= 0) return @intCast(n);
            if (c.errno(n) != .INTR) return 0;
        }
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
                .AGAIN => if (!ready(self.input, c.POLL.OUT, 250) and self.gone.load(.acquire)) return false,
                else => return false,
            }
        }
        return true;
    }
};

fn ready(fd: c_int, events: i16, ms: c_int) bool {
    var item: [1]c.pollfd = .{.{ .fd = fd, .events = events, .revents = 0 }};
    return c.poll(&item, 1, ms) > 0;
}
fn now() u64 {
    var t: c.timespec = undefined;
    if (c.clock_gettime(.MONOTONIC_RAW, &t) != 0) return 0;
    return @as(u64, @intCast(t.sec)) * 1000 + @as(u64, @intCast(t.nsec)) / 1_000_000;
}
fn put(text: []const u8, out: []u8, used: *usize) error{ BadPath, CommandTooLong }![*:0]const u8 {
    if (std.mem.findScalar(u8, text, 0) != null) return error.BadPath;
    if (text.len + 1 > out.len - used.*) return error.CommandTooLong;
    const to = out[used.*..][0 .. text.len + 1];
    @memcpy(to[0..text.len], text);
    to[text.len] = 0;
    used.* += to.len;
    return to[0..text.len :0].ptr;
}
fn shut(fd: c_int) void {
    if (fd >= 0) _ = c.close(fd);
}
/// Neither end is inherited, and neither is 0, 1 or 2, which the child's
/// own are put over.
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

test "engine_process on macOS: folder, arguments, end of the whole group" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const testing = std.testing;
    const S = struct {
        var child: Child = .{};
        var text: [4096]u8 = undefined;
        fn reaper(_: ?*anyopaque) void {
            child.reap();
        }
    };
    try testing.expectError(error.NotFound, S.child.start("/no/such/program", &.{}, null, &S.text));
    // What it started in the background would sleep on with our pipe in hand.
    try S.child.start("/bin/sh", &.{ "-c", "pwd; read x; echo \"$x$1\"; sleep 60 & exit 7", "sh", " two words" }, "/usr/lib", &S.text);
    var t: worker.Thread = .{};
    try t.start(S.reaper, null);
    try testing.expect(!S.child.wait(50));
    try testing.expect(S.child.write("one\n"));
    var got: [64]u8 = undefined;
    var n: usize = 0;
    while (n < got.len) {
        const more = S.child.read(S.child.output, got[n..]);
        if (more == 0) break;
        n += more;
    }
    try testing.expectEqualStrings("/usr/lib\none two words\n", got[0..n]);
    try testing.expect(S.child.wait(5000));
    try t.join();
    try testing.expect(S.child.code == 7 and !S.child.signalled);
    S.child.close();

    try S.child.start("/bin/sleep", &.{"60"}, null, &S.text);
    try t.start(S.reaper, null);
    S.child.end();
    try testing.expect(S.child.wait(5000));
    try t.join();
    try testing.expect(S.child.code == 128 + 9 and S.child.signalled);
    S.child.close();
}
