//! Child programs with fixed limits and live pipes, on Windows.
//!
//! Every child starts inside a job object, so nothing it starts can outlive
//! `close`; it inherits three pipe ends and no other handle; and it gets
//! exactly the environment given here, nothing of the app's own. Reads and
//! writes never block, so one thread can serve a child, a clock and a cancel
//! flag together.
//!
//! This file confines nothing by itself: see sandbox.sig.
//!
//! On macOS the same names are those of child_mac.sig.
const std = @import("std");
const mac = @import("builtin").os.tag == .macos;
const m = @import("child_mac.sig");
const services = @import("studio_services");
const sys = services.sys;

pub const Error = error{ BadPath, CommandTooLong, EnvironmentTooLong, NotFound, NotAllowed, StartFailed };

pub const Var = if (mac) m.Var else struct { name: []const u8, value: []const u8 };

pub const Limits = if (mac) m.Limits else struct {
    /// Programs alive at once, the first included. 0: no limit.
    processes: u32 = 0,
    /// Committed memory of all of them together, in bytes. 0: no limit.
    memory: u64 = 0,
    /// Processor time of all of them together. 0: no limit.
    cpu_ms: u64 = 0,
    /// No clipboard, no other program's windows, no logging off.
    no_desktop: bool = false,
};

pub const Launch = if (mac) m.Launch else struct {
    /// Absolute path of the program. Never looked up on the PATH.
    program: []const u8,
    args: []const []const u8 = &.{},
    /// Added to the command line as it is (cmd.exe has its own quoting).
    raw_tail: []const u8 = "",
    directory: []const u8,
    /// The whole environment.
    environment: []const Var = &.{},
    limits: Limits = .{},
    /// What it writes to its error stream comes in `output` too, in the
    /// order it was written; `errors` is closed from the start.
    joined: bool = false,
    /// Primary token to run with, such as a container's; null: as this user.
    token: ?*anyopaque = null,
};

pub const Usage = if (mac) m.Usage else struct { peak_memory: u64 = 0, written: u64 = 0, processes: u32 = 0, active: u32 = 0 };

/// About 150 KB: static or caller-owned storage.
pub const Child = if (mac) m.Child else struct {
    job: ?Handle = null,
    process: ?Handle = null,
    process_id: u32 = 0,
    input: ?Handle = null,
    output: ?Handle = null,
    errors: ?Handle = null,
    command: [32 << 10]u16 = undefined,
    environment: [32 << 10]u16 = undefined,

    pub fn start(self: *Child, launch: Launch) Error!void {
        self.close();
        errdefer self.close();
        var application: [sys.path_max + 1]u16 = undefined;
        var directory: [sys.path_max + 1]u16 = undefined;
        if (launch.program.len < 4 or launch.program[1] != ':') return error.BadPath;
        _ = try wide(launch.program, &application);
        _ = try wide(launch.directory, &directory);
        var line: Line = .{ .out = &self.command };
        try line.add(launch.program);
        for (launch.args) |arg| try line.add(arg);
        if (launch.raw_tail.len > 0) {
            try line.put(' ');
            try line.text(launch.raw_tail);
        }
        self.command[line.len] = 0;
        try self.fillEnvironment(launch.environment);

        const job = Win.CreateJobObjectW(null, null) orelse return error.StartFailed;
        self.job = job;
        var limits: JobLimits = std.mem.zeroes(JobLimits);
        // Everything ends with the last handle to the job; a crash shows no
        // dialog; leaving the job is not permitted.
        limits.flags = kill_on_close | die_on_exception;
        if (launch.limits.processes > 0) {
            limits.flags |= 0x8;
            limits.processes = launch.limits.processes;
        }
        if (launch.limits.memory > 0) {
            limits.flags |= 0x200;
            limits.job_memory = @intCast(launch.limits.memory);
        }
        if (launch.limits.cpu_ms > 0) {
            limits.flags |= 0x4;
            limits.job_time = @intCast(launch.limits.cpu_ms * 10_000);
        }
        if (Win.SetInformationJobObject(job, 9, &limits, @sizeOf(JobLimits)) == 0) return error.StartFailed;
        if (launch.limits.no_desktop) {
            var ui: u32 = 0xff;
            if (Win.SetInformationJobObject(job, 4, &ui, 4) == 0) return error.StartFailed;
        }

        var ends: [3]?Handle = .{ null, null, null };
        defer for (ends) |end| if (end) |h| {
            _ = Win.CloseHandle(h);
        };
        if (Win.CreatePipe(&ends[0], &self.input, null, 1 << 16) == 0) return error.StartFailed;
        if (Win.CreatePipe(&self.output, &ends[1], null, 1 << 16) == 0) return error.StartFailed;
        if (!launch.joined and Win.CreatePipe(&self.errors, &ends[2], null, 1 << 16) == 0) return error.StartFailed;
        // No handle may stand in the list twice.
        const given: []const ?Handle = ends[0..if (launch.joined) 2 else 3];
        for (given) |end| if (Win.SetHandleInformation(end.?, 1, 1) == 0) return error.StartFailed;
        var no_wait: u32 = 1;
        if (Win.SetNamedPipeHandleState(self.input.?, &no_wait, null, null) == 0) return error.StartFailed;

        var attributes: [512]u8 align(16) = undefined;
        var size: usize = attributes.len;
        if (Win.InitializeProcThreadAttributeList(&attributes, 2, 0, &size) == 0) return error.StartFailed;
        defer Win.DeleteProcThreadAttributeList(&attributes);
        var jobs = [1]Handle{job};
        if (Win.UpdateProcThreadAttribute(&attributes, 0, 0x00020002, @ptrCast(given.ptr), given.len * @sizeOf(?Handle), null, null) == 0) return error.StartFailed;
        // In the job from its first instruction.
        if (Win.UpdateProcThreadAttribute(&attributes, 0, 0x0002000D, &jobs, @sizeOf(@TypeOf(jobs)), null, null) == 0) return error.StartFailed;
        var info: StartupInfo = std.mem.zeroes(StartupInfo);
        info.size = @sizeOf(StartupInfo);
        info.flags = 0x100;
        info.handles = .{ ends[0], ends[1], if (launch.joined) ends[1] else ends[2] };
        info.attributes = &attributes;
        var made: ProcessInformation = undefined;
        // No window, Unicode environment, extended startup information.
        const flags: u32 = 0x08000000 | 0x00000400 | 0x00080000;
        // A null token means the caller's own.
        if (Win.CreateProcessAsUserW(launch.token, @ptrCast(&application), @ptrCast(&self.command), null, null, 1, flags, &self.environment, @ptrCast(&directory), &info, &made) == 0)
            return switch (Win.GetLastError()) {
                2, 3, 267 => error.NotFound,
                5, 740 => error.NotAllowed,
                else => error.StartFailed,
            };
        _ = Win.CloseHandle(made.thread);
        self.process = made.process;
        self.process_id = made.process_id;
    }

    fn fillEnvironment(self: *Child, list: []const Var) Error!void {
        var n: usize = 0;
        for (list) |entry| {
            if (entry.name.len == 0 or std.mem.findAny(u8, entry.name, "=\x00") != null or std.mem.findScalar(u8, entry.value, 0) != null) return error.BadPath;
            if (n + entry.name.len + entry.value.len + 4 > self.environment.len) return error.EnvironmentTooLong;
            n += std.unicode.utf8ToUtf16Le(self.environment[n..], entry.name) catch return error.BadPath;
            self.environment[n] = '=';
            n += 1;
            n += std.unicode.utf8ToUtf16Le(self.environment[n..], entry.value) catch return error.BadPath;
            self.environment[n] = 0;
            n += 1;
        }
        if (n == 0) {
            self.environment[0] = 0;
            n = 1;
        }
        self.environment[n] = 0;
    }

    pub const Stream = enum { output, errors };

    /// What is waiting, 0 when nothing is, error.Closed after the last byte.
    pub fn read(self: *Child, which: Stream, out: []u8) error{Closed}!usize {
        const pipe = (if (which == .output) self.output else self.errors) orelse return error.Closed;
        var waiting: u32 = 0;
        if (Win.PeekNamedPipe(pipe, null, 0, null, &waiting, null) == 0) return error.Closed;
        if (waiting == 0 or out.len == 0) return 0;
        var n: u32 = 0;
        if (Win.ReadFile(pipe, out.ptr, @intCast(@min(out.len, waiting)), &n, null) == 0) return error.Closed;
        return n;
    }

    /// How many bytes the pipe took; 0 while the child is not reading.
    pub fn write(self: *Child, bytes: []const u8) error{Closed}!usize {
        const pipe = self.input orelse return error.Closed;
        if (bytes.len == 0) return 0;
        var n: u32 = 0;
        if (Win.WriteFile(pipe, bytes.ptr, @intCast(@min(bytes.len, 32 << 10)), &n, null) == 0) return error.Closed;
        return n;
    }

    pub fn closeInput(self: *Child) void {
        drop(&self.input);
    }

    /// The exit code once the first program has ended.
    pub fn exitCode(self: *Child) ?u32 {
        const process = self.process orelse return null;
        if (Win.WaitForSingleObject(process, 0) != 0) return null;
        var code: u32 = 0;
        _ = Win.GetExitCodeProcess(process, &code);
        return code;
    }

    pub fn waitExit(self: *Child, ms: u32) bool {
        const process = self.process orelse return true;
        return Win.WaitForSingleObject(process, ms) == 0;
    }

    pub fn usage(self: *Child) Usage {
        const job = self.job orelse return .{};
        var limits: JobLimits = std.mem.zeroes(JobLimits);
        var account: JobAccounting = std.mem.zeroes(JobAccounting);
        _ = Win.QueryInformationJobObject(job, 9, &limits, @sizeOf(JobLimits), null);
        _ = Win.QueryInformationJobObject(job, 8, &account, @sizeOf(JobAccounting), null);
        return .{ .peak_memory = limits.peak_job, .written = account.io[4], .processes = account.total, .active = account.active };
    }

    /// End every program of the job and wait until none is left. False if
    /// some still were after `ms`.
    pub fn terminate(self: *Child, ms: u32) bool {
        const job = self.job orelse return true;
        const until = sys.monotonicMs() + ms;
        while (true) {
            _ = Win.TerminateJobObject(job, 1);
            if (self.usage().active == 0) return true;
            if (sys.monotonicMs() >= until) return false;
            Win.Sleep(5);
        }
    }

    pub fn close(self: *Child) void {
        if (self.job) |job| _ = Win.TerminateJobObject(job, 1);
        for ([_]*?Handle{ &self.input, &self.output, &self.errors, &self.process, &self.job }) |slot| drop(slot);
        self.process_id = 0;
    }

    fn drop(slot: *?Handle) void {
        if (slot.*) |h| _ = Win.CloseHandle(h);
        slot.* = null;
    }
};

pub const sleepMs = if (mac) m.sleepMs else pause;
fn pause(ms: u32) void {
    Win.Sleep(ms);
}

/// The PATH of this person's login shell; only on a Mac, where a program
/// started from the Dock does not have it.
pub const loginPath = if (mac) m.loginPath else {};

/// The few variables Windows programs cannot start without, from this
/// system, never from the app's own environment block as a whole.
pub const Base = if (mac) m.Base else struct {
    root_buf: [260]u8 = undefined,
    path_buf: [1024]u8 = undefined,
    shell_buf: [300]u8 = undefined,
    root: []const u8 = "",
    system32: []const u8 = "",

    /// `out` gets the variables; returns how many.
    pub fn fill(self: *Base, out: []Var) usize {
        self.root = sys.env("SystemRoot", &self.root_buf) orelse "C:\\Windows";
        self.system32 = std.fmt.bufPrint(&self.shell_buf, "{s}\\System32", .{self.root}) catch unreachable;
        const path = std.fmt.bufPrint(&self.path_buf, "{s}\\System32;{s};{s}\\System32\\WindowsPowerShell\\v1.0", .{ self.root, self.root, self.root }) catch unreachable;
        const list = [_]Var{
            .{ .name = "SystemRoot", .value = self.root },
            .{ .name = "windir", .value = self.root },
            .{ .name = "SystemDrive", .value = self.root[0..2] },
            .{ .name = "PATH", .value = path },
            .{ .name = "PATHEXT", .value = ".COM;.EXE;.BAT;.CMD" },
            .{ .name = "OS", .value = "Windows_NT" },
        };
        @memcpy(out[0..list.len], &list);
        return list.len;
    }
};

pub fn wide(text: []const u8, out: *[sys.path_max + 1]u16) Error![:0]const u16 {
    if (text.len == 0 or text.len > sys.path_max or std.mem.findScalar(u8, text, 0) != null) return error.BadPath;
    const len = std.unicode.utf8ToUtf16Le(out[0..sys.path_max], text) catch return error.BadPath;
    out[len] = 0;
    return out[0..len :0];
}

/// Arguments joined the way Windows programs take them apart again.
const Line = struct {
    out: *[32 << 10]u16,
    len: usize = 0,

    fn add(self: *Line, arg: []const u8) Error!void {
        if (std.mem.findScalar(u8, arg, 0) != null) return error.BadPath;
        if (self.len != 0) try self.put(' ');
        const quote = arg.len == 0 or std.mem.findAny(u8, arg, " \t\r\n\x0b\"") != null;
        if (quote) try self.put('"');
        var slashes: usize = 0;
        var at: usize = 0;
        while (at < arg.len) {
            const c = arg[at];
            if (c == '\\') {
                slashes += 1;
                at += 1;
                try self.put('\\');
                continue;
            }
            // Before a quote every backslash counts double.
            if (c == '"') for (0..slashes + 1) |_| try self.put('\\');
            slashes = 0;
            const n = std.unicode.utf8ByteSequenceLength(c) catch return error.BadPath;
            if (at + n > arg.len) return error.BadPath;
            try self.text(arg[at..][0..n]);
            at += n;
        }
        if (quote) {
            for (0..slashes) |_| try self.put('\\');
            try self.put('"');
        }
    }
    fn text(self: *Line, bytes: []const u8) Error!void {
        if (std.mem.findScalar(u8, bytes, 0) != null) return error.BadPath;
        // UTF-16 never takes more units than UTF-8 takes bytes.
        if (bytes.len > self.out.len - 1 - self.len) return error.CommandTooLong;
        self.len += std.unicode.utf8ToUtf16Le(self.out[self.len..], bytes) catch return error.BadPath;
    }
    fn put(self: *Line, unit: u16) Error!void {
        if (self.len >= self.out.len - 1) return error.CommandTooLong;
        self.out[self.len] = unit;
        self.len += 1;
    }
};

const Handle = *anyopaque;
const kill_on_close: u32 = 0x2000;
const die_on_exception: u32 = 0x400;
const StartupInfo = extern struct {
    size: u32,
    reserved: ?*anyopaque,
    desktop: ?*anyopaque,
    title: ?*anyopaque,
    place: [7]u32,
    flags: u32,
    show: u16,
    reserved_size: u16,
    reserved_bytes: ?*anyopaque,
    handles: [3]?Handle,
    attributes: ?*anyopaque,
};
const ProcessInformation = extern struct { process: Handle, thread: Handle, process_id: u32, thread_id: u32 };
/// JOBOBJECT_EXTENDED_LIMIT_INFORMATION
const JobLimits = extern struct {
    process_time: i64,
    job_time: i64,
    flags: u32,
    min_set: usize,
    max_set: usize,
    processes: u32,
    affinity: usize,
    priority: u32,
    scheduling: u32,
    io: [6]u64,
    process_memory: usize,
    job_memory: usize,
    peak_process: usize,
    peak_job: usize,
};
/// JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION
const JobAccounting = extern struct { times: [4]i64, faults: u32, total: u32, active: u32, terminated: u32, io: [6]u64 };
comptime {
    if (@sizeOf(JobLimits) != 144) @compileError("JOBOBJECT_EXTENDED_LIMIT_INFORMATION");
    if (@sizeOf(JobAccounting) != 96) @compileError("JOBOBJECT_BASIC_AND_IO_ACCOUNTING_INFORMATION");
    if (@sizeOf(StartupInfo) != 112) @compileError("STARTUPINFOEXW");
}
const Win = struct {
    extern "kernel32" fn CreatePipe(*?Handle, *?Handle, ?*anyopaque, u32) callconv(.winapi) c_int;
    extern "kernel32" fn PeekNamedPipe(Handle, ?*anyopaque, u32, ?*u32, ?*u32, ?*u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetNamedPipeHandleState(Handle, ?*u32, ?*u32, ?*u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetHandleInformation(Handle, u32, u32) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) c_int;
    extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?*anyopaque) callconv(.winapi) ?Handle;
    extern "kernel32" fn SetInformationJobObject(Handle, u32, *const anyopaque, u32) callconv(.winapi) c_int;
    extern "kernel32" fn QueryInformationJobObject(Handle, u32, *anyopaque, u32, ?*u32) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateJobObject(Handle, u32) callconv(.winapi) c_int;
    extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) c_int;
    extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, u32, usize, *const anyopaque, usize, ?*anyopaque, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
    extern "advapi32" fn CreateProcessAsUserW(?Handle, [*:0]const u16, [*:0]u16, ?*anyopaque, ?*anyopaque, c_int, u32, ?*const anyopaque, ?[*:0]const u16, *StartupInfo, *ProcessInformation) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
    extern "kernel32" fn GetExitCodeProcess(Handle, *u32) callconv(.winapi) c_int;
    extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
};

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;
test {
    if (mac) _ = m;
}

fn lineOf(args: []const []const u8, out: []u8) ![]const u8 {
    const buffer = struct {
        var units: [32 << 10]u16 = undefined;
    };
    var line: Line = .{ .out = &buffer.units };
    for (args) |arg| try line.add(arg);
    return out[0..try std.unicode.utf16LeToUtf8(out, buffer.units[0..line.len])];
}

test "child: arguments survive the command line" {
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings("a \"b c\" \"\" \"q\\\"x\" end\\ \u{5d0}", try lineOf(&.{ "a", "b c", "", "q\"x", "end\\", "\u{5d0}" }, &out));
    try testing.expectEqualStrings("\"a b\\\\\"", try lineOf(&.{"a b\\"}, &out));
    try testing.expectError(error.BadPath, lineOf(&.{"a\x00b"}, &out));
}

test "child: talks both ways and ends with its job" {
    if (mac) return error.SkipZigTest;
    const s = struct {
        var child: Child = .{};
        var base: Base = .{};
    };
    var vars: [16]Var = undefined;
    const n = s.base.fill(&vars);
    var exe: [300]u8 = undefined;
    const sort = try std.fmt.bufPrint(&exe, "{s}\\sort.exe", .{s.base.system32});
    try s.child.start(.{ .program = sort, .directory = s.base.root, .environment = vars[0..n] });
    defer s.child.close();
    try testing.expect(try s.child.write("b\r\na\r\n") == 6);
    s.child.closeInput();
    var got: [64]u8 = undefined;
    var len: usize = 0;
    const until = sys.monotonicMs() + 20_000;
    while (sys.monotonicMs() < until) {
        len += s.child.read(.output, got[len..]) catch break;
        sleepMs(5);
    }
    try testing.expectEqualStrings("a\r\nb\r\n", got[0..len]);
    try testing.expect(s.child.waitExit(5000));
    try testing.expectEqual(@as(?u32, 0), s.child.exitCode());
    try testing.expect(s.child.terminate(2000));
}
