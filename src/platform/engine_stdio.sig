//! Standard input and output for an engine process: whole lines out, bytes
//! in, and a look at the input that never waits. Windows and Linux, over
//! system calls. The Host that engine_serve asks for.
const std = @import("std");
const builtin = @import("builtin");
const windows = builtin.os.tag == .windows;
const linux = std.os.linux;

comptime {
    if (!windows and builtin.os.tag != .linux) @compileError("engine_stdio supports Windows and Linux");
}

const Win = struct {
    extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetFileType(*anyopaque) callconv(.winapi) u32;
    extern "kernel32" fn PeekNamedPipe(*anyopaque, ?*anyopaque, u32, ?*u32, ?*u32, ?*u32) callconv(.winapi) c_int;
    extern "kernel32" fn ReadFile(*anyopaque, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(*anyopaque, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
    extern "kernel32" fn SetErrorMode(u32) callconv(.winapi) u32;
    extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) c_int;
    extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
    const input: u32 = @bitCast(@as(i32, -10));
    const output: u32 = @bitCast(@as(i32, -11));
    const file_type_pipe = 3;
    const broken_pipe = 109;
    const handle_eof = 38;
};

pub const Host = struct {
    in: if (windows) *anyopaque else i32,
    out: if (windows) *anyopaque else i32,

    /// Also keeps Windows from showing a dialog should the engine crash:
    /// the app that started it says what happened.
    pub fn open() error{NoStandardStreams}!Host {
        if (!windows) return .{ .in = 0, .out = 1 };
        _ = Win.SetErrorMode(0x0001 | 0x0002);
        const in = Win.GetStdHandle(Win.input) orelse return error.NoStandardStreams;
        const out = Win.GetStdHandle(Win.output) orelse return error.NoStandardStreams;
        if (@intFromPtr(in) == std.math.maxInt(usize) or @intFromPtr(out) == std.math.maxInt(usize)) return error.NoStandardStreams;
        return .{ .in = in, .out = out };
    }

    pub fn write(self: *Host, bytes: []const u8) error{HostWrite}!void {
        var rest = bytes;
        while (rest.len != 0) {
            if (windows) {
                var written: u32 = 0;
                if (Win.WriteFile(self.out, rest.ptr, @intCast(rest.len), &written, null) == 0 or written == 0) return error.HostWrite;
                rest = rest[written..];
            } else {
                const result = linux.write(self.out, rest.ptr, rest.len);
                switch (linux.errno(result)) {
                    .SUCCESS => rest = rest[result..],
                    .INTR => {},
                    else => return error.HostWrite,
                }
            }
        }
    }

    /// Waits. 0: the end of input.
    pub fn waitRead(self: *Host, out: []u8) error{HostRead}!usize {
        if (windows) {
            var n: u32 = 0;
            while (true) {
                if (Win.ReadFile(self.in, out.ptr, @intCast(@min(out.len, 1 << 20)), &n, null) != 0) {
                    // A zero-byte write to a pipe reads as nothing, not as its end.
                    if (n == 0 and Win.GetFileType(self.in) == Win.file_type_pipe) continue;
                    return n;
                }
                return switch (Win.GetLastError()) {
                    Win.broken_pipe, Win.handle_eof => 0,
                    else => error.HostRead,
                };
            }
        }
        while (true) {
            const result = linux.read(self.in, out.ptr, out.len);
            switch (linux.errno(result)) {
                .SUCCESS => return result,
                .INTR => {},
                else => return error.HostRead,
            }
        }
    }

    /// Never waits. Null: nothing to read now. 0: the end of input.
    pub fn tryRead(self: *Host, out: []u8) error{HostRead}!?usize {
        if (windows) {
            // A console cannot be asked; a file always has its bytes ready.
            const kind = Win.GetFileType(self.in);
            if (kind == Win.file_type_pipe) {
                var ready: u32 = 0;
                if (Win.PeekNamedPipe(self.in, null, 0, null, &ready, null) == 0)
                    return if (Win.GetLastError() == Win.broken_pipe) 0 else error.HostRead;
                if (ready == 0) return null;
            } else if (kind != 1) return null;
            return try self.waitRead(out);
        }
        var poll: [1]linux.pollfd = .{.{ .fd = self.in, .events = linux.POLL.IN, .revents = 0 }};
        const result = linux.poll(&poll, 1, 0);
        switch (linux.errno(result)) {
            .SUCCESS => {},
            .INTR => return null,
            else => return error.HostRead,
        }
        if (result == 0) return null;
        return try self.waitRead(out);
    }

    pub fn nowNs(_: *Host) u64 {
        if (windows) {
            var count: i64 = 0;
            var frequency: i64 = 0;
            _ = Win.QueryPerformanceCounter(&count);
            _ = Win.QueryPerformanceFrequency(&frequency);
            return @intCast(@divTrunc(@as(i128, count) * std.time.ns_per_s, frequency));
        }
        var ts: linux.timespec = undefined;
        _ = linux.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }

    /// The reader sees the end of output now.
    pub fn closeOutput(self: *Host) void {
        if (windows) _ = Win.CloseHandle(self.out) else _ = linux.close(self.out);
    }

    pub fn sleepMs(_: *Host, ms: u32) void {
        if (ms == 0) return;
        if (windows) return Win.Sleep(ms);
        var ts: linux.timespec = .{ .sec = ms / 1000, .nsec = @as(isize, ms % 1000) * std.time.ns_per_ms };
        while (linux.errno(linux.nanosleep(&ts, &ts)) == .INTR) {}
    }
};
