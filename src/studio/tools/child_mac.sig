//! Child programs with limits and live pipes, on macOS: what child.sig is
//! on Windows, with the same names.
//!
//! macOS has no job objects. In their place: every child leads a process
//! group of its own; the group and every other descendant that was seen (a
//! program may leave its group, but not hide who started it) end together;
//! and memory, processor time and the number of programs are measured while
//! the child is asked about, so an excess is ended shortly after it began,
//! not refused beforehand. `over` says which limit ended it.
//!
//! A child inherits three pipe ends and nothing else, and gets exactly the
//! environment given here. Nothing blocks but `start` and `close`, both
//! briefly.
//!
//! This file confines nothing by itself: see sandbox_mac.sig.
const std = @import("std");
const builtin = @import("builtin");
const services = @import("studio_services");
const sys = services.sys;

pub const Error = error{ BadPath, CommandTooLong, EnvironmentTooLong, NotFound, NotAllowed, StartFailed };

pub const Var = struct { name: []const u8, value: []const u8 };

pub const Limits = struct {
    /// Programs alive at once, the first included. 0: no limit.
    processes: u32 = 0,
    /// Memory of all of them together, in bytes. 0: no limit.
    memory: u64 = 0,
    /// Processor time of all of them together. 0: no limit.
    cpu_ms: u64 = 0,
    /// On Windows a job's limit. Here only the sandbox's profile can hold
    /// it, so this is for a child that has one.
    no_desktop: bool = false,
    /// Bytes written to the disk by all of them together. 0: no limit. No
    /// single file can grow beyond it either.
    written: u64 = 0,
};

pub const Launch = struct {
    /// Absolute path of the program. Never looked up on the PATH.
    program: []const u8,
    args: []const []const u8 = &.{},
    /// Only Windows has command lines of one piece; refused here.
    raw_tail: []const u8 = "",
    directory: []const u8,
    /// The whole environment.
    environment: []const Var = &.{},
    limits: Limits = .{},
    /// What it writes to its error stream comes in `output` too, in the
    /// order it was written; `errors` is closed from the start.
    joined: bool = false,
    /// Only Windows; refused here.
    token: ?*anyopaque = null,
    /// The child runs in a sandbox: a sandboxed program that has lost its
    /// parents and came after this child is its own too.
    boxed: bool = false,
};

pub const Usage = struct { peak_memory: u64 = 0, written: u64 = 0, processes: u32 = 0, active: u32 = 0 };

const most_args = 1024;
const most_vars = 1024;
/// Descendants remembered at once; more than that is ended as an excess.
const most_known = 1024;
const most_pids = 16 << 10;

/// A program of this child: its process number may be given to another one
/// later, its unique one never.
const Known = struct {
    pid: c_int = 0,
    unique: u64 = 0,
    live: bool = false,
    cpu: u64 = 0,
    written: u64 = 0,
};

pub const Over = enum { nothing, memory, processes, cpu, written };

/// About 350 KB: static or caller-owned storage.
pub const Child = struct {
    process: ?c_int = null,
    process_id: u32 = 0,
    input: ?c_int = null,
    output: ?c_int = null,
    errors: ?c_int = null,
    limits: Limits = .{},
    /// The limit it was ended for.
    over: Over = .nothing,
    boxed: bool = false,
    known: [most_known]Known = undefined,
    known_n: usize = 0,
    /// Programs that are gone and no longer in `known`.
    gone: Usage = .{},
    gone_cpu: u64 = 0,
    peak: u64 = 0,
    looked: u64 = 0,
    /// No program of this child has a unique number up to this one.
    began: u64 = 0,
    started: u64 = 0,
    /// The family of programs the app itself belongs to.
    family: u64 = 0,
    pids: [most_pids]c_int = undefined,
    argv: [most_args + 2]?[*:0]const u8 = undefined,
    envp: [most_vars + 1]?[*:0]const u8 = undefined,
    command: [96 << 10]u8 = undefined,
    environment: [128 << 10]u8 = undefined,

    pub fn start(self: *Child, launch: Launch) Error!void {
        self.close();
        errdefer self.close();
        if (launch.token != null or launch.raw_tail.len != 0) return error.NotAllowed;
        if (launch.program.len < 2 or launch.program[0] != '/') return error.BadPath;
        var program: [sys.path_max + 1]u8 = undefined;
        var directory: [sys.path_max + 1]u8 = undefined;
        const program_z = try zero(launch.program, &program);
        const directory_z = try zero(launch.directory, &directory);
        try self.fillCommand(launch);
        try self.fillEnvironment(launch.environment);
        self.limits = launch.limits;
        self.boxed = launch.boxed;
        self.over = .nothing;
        self.known_n = 0;
        self.gone = .{};
        self.gone_cpu = 0;
        self.peak = 0;
        self.looked = 0;

        var in = try pipe();
        defer shut(&in[0]);
        self.input = in[1];
        var out = try pipe();
        defer shut(&out[1]);
        self.output = out[0];
        var err: [2]?c_int = .{ null, null };
        defer shut(&err[1]);
        if (!launch.joined) {
            err = try pipe();
            self.errors = err[0];
        }
        // Says why the program did not start; closed by the start itself.
        var word = try pipe();
        defer for (&word) |*end| shut(end);
        for ([_]?c_int{ self.input, self.output, self.errors }) |end| if (end) |fd| {
            if (std.c.fcntl(fd, set_flags, no_block) < 0) return error.StartFailed;
        };
        // Writing to a child that is gone is an answer here, not a signal.
        _ = std.c.fcntl(self.input.?, no_sigpipe, @as(c_int, 1));

        var attributes: std.c.posix_spawnattr_t = undefined;
        if (std.c.posix_spawnattr_init(&attributes) != 0) return error.StartFailed;
        defer _ = std.c.posix_spawnattr_destroy(&attributes);
        // Become the program; no handle but those named below; every signal
        // as a new program expects it.
        if (std.c.posix_spawnattr_setflags(&attributes, .{ .SETEXEC = true, .CLOEXEC_DEFAULT = true, .SETSIGDEF = true, .SETSIGMASK = true }) != 0) return error.StartFailed;
        var all: u32 = 0xffff_ffff;
        var none: u32 = 0;
        if (C.posix_spawnattr_setsigdefault(&attributes, &all) != 0 or C.posix_spawnattr_setsigmask(&attributes, &none) != 0) return error.StartFailed;
        var actions: std.c.posix_spawn_file_actions_t = undefined;
        if (std.c.posix_spawn_file_actions_init(&actions) != 0) return error.StartFailed;
        defer _ = std.c.posix_spawn_file_actions_destroy(&actions);
        for (0..3) |fd| if (std.c.posix_spawn_file_actions_addinherit_np(&actions, @intCast(fd)) != 0) return error.StartFailed;

        const plan: Plan = .{
            .program = program_z,
            .directory = directory_z,
            .argv = @ptrCast(&self.argv),
            .envp = @ptrCast(&self.envp),
            .ends = .{ in[0].?, out[1].?, err[1] orelse out[1].? },
            .word = word[1].?,
            .attributes = &attributes,
            .actions = &actions,
            .cpu_s = if (launch.limits.cpu_ms == 0) 0 else (launch.limits.cpu_ms + 999) / 1000,
            .file = launch.limits.written,
            // More than the limit, as other programs of this person count
            // too; the exact number is held by `look`.
            .programs = if (launch.limits.processes == 0) 0 else self.ofThisUser() + launch.limits.processes + 64,
        };
        self.started = sys.monotonicMs();
        self.family = familyOf(C.getpid());
        const pid = std.c.fork();
        if (pid < 0) return error.StartFailed;
        if (pid == 0) become(&plan);
        // Both sides do it, so it is done whoever comes first.
        _ = C.setpgid(pid, pid);
        self.process = pid;
        self.process_id = @intCast(pid);
        shut(&word[1]);
        var why: [2]i32 = .{ 0, 0 };
        const raw = std.mem.asBytes(&why);
        var n: usize = 0;
        while (n < raw.len) {
            const got = std.c.read(word[0].?, raw[n..].ptr, raw.len - n);
            if (got < 0 and errnoNow() == eintr) continue;
            if (got <= 0) break;
            n += @intCast(got);
        }
        if (n == raw.len) return switch (why[1]) {
            2, 20 => error.NotFound,
            1, 13 => error.NotAllowed,
            7 => error.CommandTooLong,
            63 => error.BadPath,
            else => error.StartFailed,
        };
        // Unique numbers only grow, so what is not greater is not its own. A
        // child that ended already has none any more.
        const own = if (uniqueOf(pid)) |u| u.own else 0;
        self.began = if (own != 0) own - 1 else (uniqueOf(C.getpid()) orelse Unique{}).own;
        self.known[0] = .{ .pid = pid, .unique = own, .live = true };
        self.known_n = 1;
    }

    fn fillCommand(self: *Child, launch: Launch) Error!void {
        if (launch.args.len > most_args) return error.CommandTooLong;
        var n: usize = 0;
        for (0..launch.args.len + 1) |i| {
            const arg = if (i == 0) launch.program else launch.args[i - 1];
            if (std.mem.findScalar(u8, arg, 0) != null) return error.BadPath;
            if (arg.len + 1 > self.command.len - n) return error.CommandTooLong;
            @memcpy(self.command[n..][0..arg.len], arg);
            self.command[n + arg.len] = 0;
            self.argv[i] = @ptrCast(&self.command[n]);
            n += arg.len + 1;
        }
        self.argv[launch.args.len + 1] = null;
    }
    fn fillEnvironment(self: *Child, list: []const Var) Error!void {
        if (list.len > most_vars) return error.EnvironmentTooLong;
        var n: usize = 0;
        for (list, 0..) |entry, i| {
            if (entry.name.len == 0 or std.mem.findAny(u8, entry.name, "=\x00") != null or std.mem.findScalar(u8, entry.value, 0) != null) return error.BadPath;
            const len = entry.name.len + entry.value.len + 2;
            if (len > self.environment.len - n) return error.EnvironmentTooLong;
            const at = self.environment[n..][0..len];
            @memcpy(at[0..entry.name.len], entry.name);
            at[entry.name.len] = '=';
            @memcpy(at[entry.name.len + 1 ..][0..entry.value.len], entry.value);
            at[len - 1] = 0;
            self.envp[i] = @ptrCast(at.ptr);
            n += len;
        }
        self.envp[list.len] = null;
    }

    pub const Stream = enum { output, errors };

    /// What is waiting, 0 when nothing is, error.Closed after the last byte.
    pub fn read(self: *Child, which: Stream, out: []u8) error{Closed}!usize {
        self.look(false);
        const fd = (if (which == .output) self.output else self.errors) orelse return error.Closed;
        if (out.len == 0) return 0;
        while (true) {
            const n = std.c.read(fd, out.ptr, out.len);
            if (n > 0) return @intCast(n);
            if (n == 0) return error.Closed;
            switch (errnoNow()) {
                eintr => continue,
                eagain => return 0,
                else => return error.Closed,
            }
        }
    }

    /// How many bytes the pipe took; 0 while the child is not reading.
    pub fn write(self: *Child, bytes: []const u8) error{Closed}!usize {
        const fd = self.input orelse return error.Closed;
        if (bytes.len == 0) return 0;
        while (true) {
            const n = std.c.write(fd, bytes.ptr, @min(bytes.len, 32 << 10));
            if (n >= 0) return @intCast(n);
            switch (errnoNow()) {
                eintr => continue,
                eagain => return 0,
                else => return error.Closed,
            }
        }
    }

    pub fn closeInput(self: *Child) void {
        shut(&self.input);
    }

    /// The exit code once the first program has ended; 128 and the signal's
    /// number when a signal ended it, as shells say it.
    pub fn exitCode(self: *Child) ?u32 {
        self.look(false);
        const pid = self.process orelse return null;
        // It stays unburied until `close`: so its number, which is also its
        // group's, can not be given to another program meanwhile.
        var info: SigInfo = .{};
        while (C.waitid(1, @intCast(pid), &info, no_hang | exited | leave) != 0) if (errnoNow() != eintr) return 1;
        if (info.pid == 0) return null;
        const status: u32 = @bitCast(info.status);
        return if (info.code == 1) status & 0xff else 128 + (status & 0x7f);
    }

    pub fn waitExit(self: *Child, ms: u32) bool {
        if (self.process == null) return true;
        const until = sys.monotonicMs() + ms;
        while (self.exitCode() == null) {
            if (sys.monotonicMs() >= until) return false;
            sleepMs(2);
        }
        return true;
    }

    pub fn usage(self: *Child) Usage {
        if (self.process == null) return .{};
        self.look(true);
        var u = self.gone;
        for (self.known[0..self.known_n]) |k| {
            u.written += k.written;
            u.processes += 1;
            u.active += @intFromBool(k.live);
        }
        u.peak_memory = self.peak;
        return u;
    }

    /// End every program of the child and wait until none is left. False if
    /// some still were after `ms`.
    pub fn terminate(self: *Child, ms: u32) bool {
        if (self.process == null) return true;
        const until = sys.monotonicMs() + ms;
        while (true) {
            self.strike();
            if (self.usage().active == 0) return true;
            if (sys.monotonicMs() >= until) return false;
            sleepMs(5);
        }
    }

    pub fn close(self: *Child) void {
        if (self.process) |pid| {
            _ = self.terminate(1000);
            // Buried at last. A program that the system itself holds up can
            // be late; then it stays a dead entry of the list of programs.
            var tries: usize = 0;
            while (tries < 400) : (tries += 1) {
                const got = std.c.waitpid(pid, null, no_hang);
                if (got == pid or (got < 0 and errnoNow() != eintr)) break;
                sleepMs(5);
            }
        }
        self.process = null;
        self.process_id = 0;
        for ([_]*?c_int{ &self.input, &self.output, &self.errors }) |slot| shut(slot);
        self.known_n = 0;
    }

    /// Ends what there is now: the group, and who left it.
    fn strike(self: *Child) void {
        const pid = self.process orelse return;
        _ = C.kill(-pid, kill_signal);
        for (self.known[0..self.known_n]) |k| if (k.live) {
            // Only if that number is still that program.
            const now = uniqueOf(k.pid) orelse continue;
            if (now.own == k.unique) _ = C.kill(k.pid, kill_signal);
        };
    }

    /// Finds the programs of this child and what they use. A parent's unique
    /// number stays with a program after that parent is gone, so a program
    /// that left the group is found as long as one look saw its parent.
    fn look(self: *Child, now: bool) void {
        const first = self.process orelse return;
        const ms = sys.monotonicMs();
        // Close together in the beginning, when helpers come and go; rarely
        // for a server that runs for hours.
        const age = ms - self.started;
        const every: u64 = if (self.limits.memory != 0 or self.limits.processes != 0) 15 else if (age < 5_000) 60 else if (age < 60_000) 250 else 1000;
        if (!now and ms - self.looked < every) return;
        self.looked = ms;
        const all = self.everyone();
        for (self.known[0..self.known_n]) |*k| k.live = false;
        var more = true;
        // Parents come before their children mostly; again until no more.
        var rounds: usize = 0;
        while (more and rounds < 8) : (rounds += 1) {
            more = false;
            for (all) |*pid| {
                if (pid.* <= 1) continue;
                const u = uniqueOf(pid.*) orelse {
                    pid.* = 0;
                    continue;
                };
                // Older than this child: not its own.
                if (u.own <= self.began) {
                    pid.* = 0;
                    continue;
                }
                const mine = self.has(u.own) or self.has(u.parent) or C.getpgid(pid.*) == first or (self.boxed and self.lost(pid.*, u));
                if (!mine) continue;
                more = true;
                const live = alive(pid.*);
                self.remember(pid.*, u.own, live);
                pid.* = 0;
            }
        }
        self.measure();
    }
    /// A sandboxed program of the app's family whose parents are all gone.
    fn lost(self: *const Child, pid: c_int, u: Unique) bool {
        const short = shortOf(pid) orelse return false;
        if (short.parent != 1 or short.uid != std.c.getuid()) return false;
        if (u.parent <= self.began) return false;
        if (self.family != 0 and familyOf(pid) != self.family) return false;
        return C.sandbox_check(pid, null, 0) != 0;
    }
    fn has(self: *const Child, unique: u64) bool {
        if (unique == 0) return false;
        for (self.known[0..self.known_n]) |k| if (k.unique == unique) return true;
        return false;
    }
    fn remember(self: *Child, pid: c_int, unique: u64, live: bool) void {
        for (self.known[0..self.known_n]) |*k| if (k.unique == unique) {
            k.live = live;
            return;
        };
        if (self.known_n == self.known.len) {
            // The oldest that is gone makes room. Its children are looked
            // for by their group only from now on.
            var i: usize = 1;
            while (i < self.known_n and self.known[i].live) i += 1;
            if (i == self.known_n) return self.exceed(.processes);
            self.gone.written += self.known[i].written;
            self.gone.processes += 1;
            self.gone_cpu += self.known[i].cpu;
            std.mem.copyForwards(Known, self.known[i .. self.known_n - 1], self.known[i + 1 .. self.known_n]);
            self.known_n -= 1;
        }
        self.known[self.known_n] = .{ .pid = pid, .unique = unique, .live = live };
        self.known_n += 1;
    }
    fn measure(self: *Child) void {
        var memory: u64 = 0;
        var most: u64 = 0;
        var cpu = self.gone_cpu;
        var written = self.gone.written;
        var live: u32 = 0;
        for (self.known[0..self.known_n]) |*k| {
            if (k.live) {
                live += 1;
                var r: [rusage_words]u64 = undefined;
                if (C.proc_pid_rusage(k.pid, 4, &r) == 0) {
                    memory += r[rusage_memory];
                    most = @max(most, r[rusage_most]);
                    k.cpu = nanoseconds(r[rusage_user] +| r[rusage_system]);
                    k.written = @max(r[rusage_logical], r[rusage_disk]);
                }
            }
            cpu +|= k.cpu;
            written +|= k.written;
        }
        self.peak = @max(self.peak, memory, most);
        const l = self.limits;
        if (l.memory != 0 and memory > l.memory) return self.exceed(.memory);
        if (l.processes != 0 and live > l.processes) return self.exceed(.processes);
        if (l.cpu_ms != 0 and cpu / std.time.ns_per_ms > l.cpu_ms) return self.exceed(.cpu);
        if (l.written != 0 and written > l.written) return self.exceed(.written);
    }
    fn exceed(self: *Child, why: Over) void {
        if (self.over == .nothing) self.over = why;
        self.strike();
    }

    fn everyone(self: *Child) []c_int {
        const n = C.proc_listallpids(&self.pids, @sizeOf(@TypeOf(self.pids)));
        return self.pids[0..@intCast(std.math.clamp(n, 0, most_pids))];
    }
    fn ofThisUser(self: *Child) u64 {
        const me = std.c.getuid();
        var n: u64 = 0;
        for (self.everyone()) |pid| if (shortOf(pid)) |s| {
            n += @intFromBool(s.uid == me);
        };
        return n;
    }
};

const Plan = struct {
    program: [*:0]const u8,
    directory: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    ends: [3]c_int,
    word: c_int,
    attributes: *std.c.posix_spawnattr_t,
    actions: *std.c.posix_spawn_file_actions_t,
    cpu_s: u64,
    file: u64,
    programs: u64,
};

/// The new process between its birth and its program. Another thread may
/// have held any lock at the birth, so only bare system calls are made here.
fn become(p: *const Plan) noreturn {
    _ = C.setpgid(0, 0);
    for (p.ends, 0..) |fd, i| if (std.c.dup2(fd, @intCast(i)) < 0) refuse(p.word, 1);
    if (std.c.chdir(p.directory) != 0) refuse(p.word, 2);
    // A crash leaves no memory image behind.
    bound(4, 0);
    if (p.cpu_s != 0) bound(0, p.cpu_s);
    if (p.file != 0) bound(1, p.file);
    if (p.programs != 0) bound(7, p.programs);
    var pid: c_int = 0;
    const code = std.c.posix_spawn(@ptrCast(&pid), p.program, p.actions, p.attributes, p.argv, p.envp);
    say(p.word, 3, code);
}
fn refuse(word: c_int, stage: i32) noreturn {
    say(word, stage, errnoNow());
}
fn say(word: c_int, stage: i32, code: i32) noreturn {
    const both = [2]i32{ stage, code };
    _ = std.c.write(word, std.mem.asBytes(&both), 8);
    std.c._exit(127);
}
fn bound(what: c_int, most: u64) void {
    const both = [2]u64{ most, most };
    _ = C.setrlimit(what, &both);
}

pub fn sleepMs(ms: u32) void {
    var left: std.c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    while (std.c.nanosleep(&left, &left) != 0 and errnoNow() == eintr) {}
}

// ── The person's environment ────────────────────────────────────────────────

/// The few variables programs here expect. Never the app's own environment
/// as a whole. The buffers hold what was read, so it stays in place.
pub const Base = struct {
    home_buf: [sys.path_max]u8 = undefined,
    temp_buf: [sys.path_max]u8 = undefined,
    user_buf: [256]u8 = undefined,
    /// A folder that is always there.
    root: []const u8 = "/",
    /// Where the system's own programs are.
    system32: []const u8 = "/usr/bin",

    /// `out` gets the variables; returns how many.
    pub fn fill(self: *Base, out: []Var) usize {
        const user = userName(&self.user_buf);
        const list = [_]Var{
            .{ .name = "PATH", .value = loginPath() },
            .{ .name = "HOME", .value = home(&self.home_buf) },
            .{ .name = "USER", .value = user },
            .{ .name = "LOGNAME", .value = user },
            .{ .name = "SHELL", .value = "/bin/zsh" },
            .{ .name = "TMPDIR", .value = tempFolder(&self.temp_buf) },
            .{ .name = "LANG", .value = "en_US.UTF-8" },
        };
        @memcpy(out[0..list.len], &list);
        return list.len;
    }
};

fn copied(text: [*:0]const u8, out: []u8) ?[]const u8 {
    const t = std.mem.span(text);
    if (t.len == 0 or t.len > out.len) return null;
    @memcpy(out[0..t.len], t);
    return out[0..t.len];
}
/// The person's own folder; "/" when the system names none.
pub fn home(out: []u8) []const u8 {
    if (std.c.getenv("HOME")) |x| if (x[0] == '/') if (copied(x, out)) |got| return std.mem.trimEnd(u8, got, "/");
    if (std.c.getpwuid(std.c.getuid())) |who| if (who.dir) |x| if (copied(x, out)) |got| return got;
    return "/";
}
pub fn userName(out: []u8) []const u8 {
    if (std.c.getpwuid(std.c.getuid())) |who| if (who.name) |x| if (copied(x, out)) |got| return got;
    if (std.c.getenv("USER")) |x| if (copied(x, out)) |got| return got;
    return "user";
}
/// The temporary folder of this person ("/var/folders/…/T").
pub fn tempFolder(out: []u8) []const u8 {
    // 65537: _CS_DARWIN_USER_TEMP_DIR
    const n = C.confstr(65537, out.ptr, out.len);
    if (n > 1 and n <= out.len) return std.mem.trimEnd(u8, out[0 .. n - 1], "/");
    return "/tmp";
}

const Login = struct {
    /// 0: not asked yet, 1: being asked, 2: known.
    var state = std.atomic.Value(u8).init(0);
    var path: [8192]u8 = undefined;
    var len: usize = 0;
    var child: Child = .{};
    var raw: [16 << 10]u8 = undefined;
    var home_buf: [sys.path_max]u8 = undefined;
    var user_buf: [256]u8 = undefined;
    var temp_buf: [sys.path_max]u8 = undefined;
    const mark = "\x02login-path\x03";
    const plain = "/usr/bin:/bin:/usr/sbin:/sbin";
};

/// The PATH a new window of Terminal would have: a program started from the
/// Dock has a much shorter one. Asked from the login shell once, for five
/// seconds at most; the folders where tools are mostly installed are added
/// when it does not name them. Holds until the app ends.
pub fn loginPath() []const u8 {
    while (true) switch (Login.state.load(.acquire)) {
        2 => return Login.path[0..Login.len],
        1 => sleepMs(5),
        else => if (Login.state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
            askLogin();
            Login.state.store(2, .release);
        },
    };
}
fn askLogin() void {
    const own = home(&Login.home_buf);
    var n: usize = 0;
    const user = userName(&Login.user_buf);
    const vars = [_]Var{
        .{ .name = "PATH", .value = Login.plain },
        .{ .name = "HOME", .value = own },
        .{ .name = "USER", .value = user },
        .{ .name = "LOGNAME", .value = user },
        .{ .name = "SHELL", .value = "/bin/zsh" },
        .{ .name = "TMPDIR", .value = tempFolder(&Login.temp_buf) },
        .{ .name = "LANG", .value = "en_US.UTF-8" },
        .{ .name = "TERM", .value = "dumb" },
    };
    const c = &Login.child;
    if (c.start(.{ .program = "/bin/zsh", .args = &.{ "-lc", "printf '\\002login-path\\003%s\\002login-path\\003' \"$PATH\"" }, .directory = own, .environment = &vars })) |_| {
        c.closeInput();
        var drop: [1024]u8 = undefined;
        const until = sys.monotonicMs() + 5000;
        while (sys.monotonicMs() < until) {
            _ = c.read(.errors, &drop) catch 0;
            const got = c.read(.output, Login.raw[n..]) catch break;
            n += got;
            if (n == Login.raw.len) break;
            if (got == 0) {
                // Something the profile started may hold the pipe open.
                if (told(Login.raw[0..n]) != null) break;
                sleepMs(3);
            }
        }
        c.close();
    } else |_| {}
    Login.len = joinPath(&Login.path, told(Login.raw[0..n]) orelse Login.plain, own);
}
/// What stands between the marks: a profile may print things of its own.
fn told(text: []const u8) ?[]const u8 {
    const end = std.mem.findLast(u8, text, Login.mark) orelse return null;
    const at = std.mem.findLast(u8, text[0..end], Login.mark) orelse return null;
    return text[at + Login.mark.len .. end];
}
/// The folders of `path` and the usual ones, each once; only whole ones from
/// the root on, so no folder of a project can put a program in the way.
fn joinPath(out: []u8, path: []const u8, own: []const u8) usize {
    var n: usize = 0;
    var local: [sys.path_max]u8 = undefined;
    const mine = std.fmt.bufPrint(&local, "{s}/.local/bin", .{own}) catch "";
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |x| n = addFolder(out, n, x);
    for ([_][]const u8{ "/opt/homebrew/bin", "/usr/local/bin", mine, "/usr/bin", "/bin", "/usr/sbin", "/sbin" }) |x| n = addFolder(out, n, x);
    return n;
}
fn addFolder(out: []u8, n: usize, raw: []const u8) usize {
    const x = if (raw.len > 1) std.mem.trimEnd(u8, raw, "/") else raw;
    if (x.len < 2 or x[0] != '/') return n;
    for (x) |c| if (c < 0x20) return n;
    var it = std.mem.splitScalar(u8, out[0..n], ':');
    while (it.next()) |have| if (std.mem.eql(u8, have, x)) return n;
    if (n + x.len + 1 > out.len) return n;
    var at = n;
    if (at != 0) {
        out[at] = ':';
        at += 1;
    }
    @memcpy(out[at..][0..x.len], x);
    return at + x.len;
}

// ── The system ──────────────────────────────────────────────────────────────

fn zero(text: []const u8, out: *[sys.path_max + 1]u8) Error![*:0]const u8 {
    if (text.len == 0 or text.len > sys.path_max or std.mem.findScalar(u8, text, 0) != null) return error.BadPath;
    @memcpy(out[0..text.len], text);
    out[text.len] = 0;
    return @ptrCast(out);
}
/// Both ends above the three standard ones and closed in other children.
fn pipe() Error![2]?c_int {
    var low: [2]c_int = undefined;
    if (std.c.pipe(&low) != 0) return error.StartFailed;
    var high: [2]?c_int = .{ null, null };
    for (low, 0..) |fd, i| {
        const up = std.c.fcntl(fd, dup_above, @as(c_int, 10));
        if (up >= 0) high[i] = up;
        _ = std.c.close(fd);
    }
    if (high[0] == null or high[1] == null) {
        for (&high) |*end| shut(end);
        return error.StartFailed;
    }
    return high;
}
fn shut(slot: *?c_int) void {
    if (slot.*) |fd| _ = std.c.close(fd);
    slot.* = null;
}
fn errnoNow() c_int {
    return std.c._errno().*;
}

const Unique = struct { own: u64 = 0, parent: u64 = 0 };
fn uniqueOf(pid: c_int) ?Unique {
    // 17: PROC_PIDUNIQIDENTIFIERINFO. An id of the program's file (16
    // bytes), its own and its parent's unique number, and three words more.
    var info: [7]u64 = undefined;
    if (C.proc_pidinfo(pid, 17, 0, &info, @sizeOf(@TypeOf(info))) != @sizeOf(@TypeOf(info))) return null;
    return .{ .own = info[2], .parent = info[3] };
}
const Short = struct { parent: u32, status: u32, uid: u32 };
fn shortOf(pid: c_int) ?Short {
    // 13: PROC_PIDT_SHORTBSDINFO. Process, parent, group, status, a name of
    // 16 bytes, flags, user and six words more.
    var info: [16]u32 = undefined;
    if (C.proc_pidinfo(pid, 13, 0, &info, @sizeOf(@TypeOf(info))) != @sizeOf(@TypeOf(info))) return null;
    return .{ .parent = info[1], .status = info[3], .uid = info[9] };
}
fn alive(pid: c_int) bool {
    const s = shortOf(pid) orelse return false;
    // 5: dead, and not buried yet.
    return s.status != 5;
}
fn familyOf(pid: c_int) u64 {
    // 20: PROC_PIDCOALITIONINFO. Two coalitions and three words more.
    var info: [5]u64 = undefined;
    if (C.proc_pidinfo(pid, 20, 0, &info, @sizeOf(@TypeOf(info))) != @sizeOf(@TypeOf(info))) return 0;
    return info[0];
}
/// rusage_info_v4: 16 bytes of an id, then 35 words; the ones read here.
const rusage_words = 2 + 35;
const rusage_user = 2 + 0;
const rusage_system = 2 + 1;
const rusage_memory = 2 + 7;
const rusage_disk = 2 + 17;
const rusage_logical = 2 + 27;
const rusage_most = 2 + 28;
comptime {
    if (rusage_words * 8 != 296) @compileError("rusage_info_v4");
}
/// The system counts processor time in the ticks of its clock.
fn nanoseconds(ticks: u64) u64 {
    const S = struct {
        var both = std.atomic.Value(u64).init(0);
    };
    var v = S.both.load(.monotonic);
    if (v == 0) {
        var info: [2]u32 = .{ 1, 1 };
        _ = C.mach_timebase_info(&info);
        v = (@as(u64, info[0]) << 32) | @max(1, info[1]);
        S.both.store(v, .monotonic);
    }
    return @intCast(@min(std.math.maxInt(u64), @as(u128, ticks) * (v >> 32) / (v & 0xffff_ffff)));
}

/// The beginning of siginfo_t, the same on both processors (104 bytes).
const SigInfo = extern struct { signal: i32 = 0, err: i32 = 0, code: i32 = 0, pid: i32 = 0, uid: u32 = 0, status: i32 = 0, rest: [20]u32 = @splat(0) };
comptime {
    if (@sizeOf(SigInfo) != 104) @compileError("siginfo_t");
}

const eintr = 4;
const eagain = 35;
const set_flags = 4; // F_SETFL
const no_block: c_int = 4; // O_NONBLOCK
const no_sigpipe = 73; // F_SETNOSIGPIPE
const dup_above = 67; // F_DUPFD_CLOEXEC
const no_hang = 1;
const exited = 4;
const leave = 0x20; // WNOWAIT
const kill_signal = 9;

const C = struct {
    extern "c" fn getpid() c_int;
    extern "c" fn setpgid(pid: c_int, group: c_int) c_int;
    extern "c" fn getpgid(pid: c_int) c_int;
    extern "c" fn kill(pid: c_int, signal: c_int) c_int;
    extern "c" fn waitid(what: c_uint, id: c_uint, info: *SigInfo, options: c_int) c_int;
    extern "c" fn setrlimit(what: c_int, both: *const [2]u64) c_int;
    extern "c" fn confstr(name: c_int, out: [*]u8, len: usize) usize;
    extern "c" fn posix_spawnattr_setsigdefault(attr: *std.c.posix_spawnattr_t, set: *const u32) c_int;
    extern "c" fn posix_spawnattr_setsigmask(attr: *std.c.posix_spawnattr_t, set: *const u32) c_int;
    extern "c" fn proc_listallpids(out: ?*anyopaque, size: c_int) c_int;
    extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, out: *anyopaque, size: c_int) c_int;
    extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, out: *anyopaque) c_int;
    extern "c" fn mach_timebase_info(out: *[2]u32) c_int;
    extern "c" fn sandbox_check(pid: c_int, operation: ?[*:0]const u8, kind: c_int, ...) c_int;
};

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

test "child on a Mac: the PATH" {
    var out: [512]u8 = undefined;
    const n = joinPath(&out, "/usr/local/bin:.:bin:/usr/local/bin/:/Users/me/go/bin::/a\nb", "/Users/me");
    try testing.expectEqualStrings("/usr/local/bin:/Users/me/go/bin:/opt/homebrew/bin:/Users/me/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin", out[0..n]);
    try testing.expectEqualStrings("/x", told("hello\n" ++ Login.mark ++ "/x" ++ Login.mark ++ "bye").?);
    try testing.expect(told("hello " ++ Login.mark) == null);
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const path = loginPath();
    try testing.expect(std.mem.find(u8, path, "/usr/bin") != null);
    // Asked once.
    try testing.expect(path.ptr == loginPath().ptr);
}

const T = struct {
    var child: Child = .{};
    var base: Base = .{};
    var vars: [16]Var = undefined;
    fn sh(line: []const u8, limits: Limits) !void {
        const n = base.fill(&vars);
        try child.start(.{ .program = "/bin/sh", .args = &.{ "-c", line }, .directory = "/", .environment = vars[0..n], .limits = limits });
    }
    fn all(out: []u8) []const u8 {
        var len: usize = 0;
        const until = sys.monotonicMs() + 20_000;
        while (sys.monotonicMs() < until and len < out.len) {
            len += child.read(.output, out[len..]) catch break;
            sleepMs(3);
        }
        return out[0..len];
    }
};

test "child on a Mac: talks both ways, and tells how it ended" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    defer T.child.close();
    const n = T.base.fill(&T.vars);
    try T.child.start(.{ .program = "/usr/bin/sort", .directory = "/", .environment = T.vars[0..n] });
    try testing.expect(try T.child.write("b\na\n") == 4);
    T.child.closeInput();
    var got: [256]u8 = undefined;
    try testing.expectEqualStrings("a\nb\n", T.all(&got));
    try testing.expect(T.child.waitExit(5000));
    try testing.expectEqual(@as(?u32, 0), T.child.exitCode());
    try testing.expect(T.child.terminate(2000));
    try T.sh("echo \"$0 $#\"; pwd; exit 7", .{});
    try testing.expectEqualStrings("/bin/sh 0\n/\n", T.all(&got));
    try testing.expect(T.child.waitExit(5000) and T.child.exitCode().? == 7);
    try T.sh("kill -9 $$", .{});
    try testing.expect(T.child.waitExit(5000) and T.child.exitCode().? == 137);
    try testing.expectError(error.NotFound, T.child.start(.{ .program = "/no/such/program", .directory = "/" }));
    try testing.expectError(error.NotFound, T.child.start(.{ .program = "/bin/sh", .directory = "/no/such/folder" }));
    try testing.expectError(error.NotAllowed, T.child.start(.{ .program = "/etc/hosts", .directory = "/" }));
}

test "child on a Mac: the whole tree ends, and limits hold" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    defer T.child.close();
    try T.sh("sleep 60 & sleep 60 & wait", .{});
    const until = sys.monotonicMs() + 10_000;
    while (T.child.usage().active < 3 and sys.monotonicMs() < until) sleepMs(5);
    try testing.expectEqual(@as(u32, 3), T.child.usage().active);
    try testing.expect(T.child.terminate(5000));
    try testing.expectEqual(@as(u32, 0), T.child.usage().active);
    // One that leaves the group is still its own.
    try T.sh("perl -e 'use POSIX; if (fork) { sleep 1; exit } setsid; sleep 60'; sleep 60", .{});
    while (T.child.usage().active < 3 and sys.monotonicMs() < until) sleepMs(5);
    try testing.expect(T.child.terminate(5000));
    try testing.expectEqual(@as(u32, 0), T.child.usage().active);
    try T.sh("for i in 1 2 3 4 5 6 7 8; do sleep 60 & done; wait", .{ .processes = 4 });
    try testing.expect(T.child.waitExit(10_000) and T.child.over == .processes);
    try T.sh("perl -e '$x = \"a\" x 400000000; sleep 60'", .{ .memory = 100 << 20 });
    try testing.expect(T.child.waitExit(20_000) and T.child.over == .memory);
    try T.sh("while :; do :; done", .{ .cpu_ms = 500 });
    try testing.expect(T.child.waitExit(20_000) and (T.child.over == .cpu or T.child.exitCode().? == 152));
}
