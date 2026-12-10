//! Real-time (wall) clock in microseconds since the Unix epoch (Layer 1).
//! Per-OS structure follows entropy.sig: Windows uses
//! GetSystemTimePreciseAsFileTime and POSIX clock_gettime(CLOCK_REALTIME).
//! Linux libc uses the vDSO when available, retaining its syscall fallback.
//! Native SB0 asks the kernel's time_wall call (sb0/sys.sig); a kernel
//! without a wall clock reports ClockUnavailable, as does any other target:
//! callers fail statements that need the clock (SQL now(),
//! current_timestamp) instead of inventing a time. monotonicNs is the
//! boot-relative clock (SB0 time_now ticks over the BHB timer frequency).
const std = @import("std");
const builtin = @import("builtin");
/// Named module so one file serves every platform module of an SB0 build.
const sb0 = if (builtin.os.tag == .sb0) @import("sb0_sys") else struct {};

const Win = struct {
    extern "kernel32" fn GetSystemTimePreciseAsFileTime(*u64) callconv(.c) void;
};
const Posix = struct {
    const Timespec = extern struct { sec: isize, nsec: isize };
    extern "c" fn clock_gettime(c_int, *Timespec) c_int;
};

pub const Error = error{ClockUnavailable};

/// Whether this target has a wall clock at all.
pub const available = builtin.os.tag == .windows or builtin.os.tag == .linux or builtin.os.tag == .macos or builtin.os.tag == .sb0;

/// 100 ns FILETIME ticks between 1601-01-01 and 1970-01-01.
const filetime_unix_offset: u64 = 116444736000000000;

/// Microseconds since 1970-01-01 00:00:00 UTC.
pub fn nowUs() Error!i64 {
    if (builtin.os.tag == .windows) {
        var ticks: u64 = 0;
        Win.GetSystemTimePreciseAsFileTime(&ticks);
        if (ticks < filetime_unix_offset) return error.ClockUnavailable;
        return @intCast((ticks - filetime_unix_offset) / 10);
    } else if (builtin.os.tag == .linux and !builtin.link_libc) {
        // Standard Linux vDSO lookup and syscall fallback require no libc/TLS
        // allocation. This keeps caller-owned native workers usable.
        var ts: std.os.linux.timespec = undefined;
        if (std.os.linux.errno(std.os.linux.clock_gettime(.REALTIME, &ts)) != .SUCCESS) return error.ClockUnavailable;
        return @as(i64, @intCast(ts.sec)) * 1000000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1000);
    } else if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
        var ts: Posix.Timespec = undefined;
        if (Posix.clock_gettime(0, &ts) != 0) return error.ClockUnavailable; // CLOCK_REALTIME
        return @as(i64, @intCast(ts.sec)) * 1000000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1000);
    } else if (builtin.os.tag == .sb0) {
        const us = sb0.wallMicros() orelse return error.ClockUnavailable;
        if (us <= 0) return error.ClockUnavailable;
        return us;
    } else return error.ClockUnavailable;
}

/// Monotonic nanoseconds (arbitrary origin, never steps backwards). Hosted
/// targets use Sig's monotonic clock; native SB0 converts time_now ticks with
/// the BHB timer frequency and reports ClockUnavailable without one.
pub fn monotonicNs() Error!u64 {
    if (builtin.os.tag == .sb0) {
        const ns = sb0.monotonicNs();
        if (ns == 0) return error.ClockUnavailable;
        return ns;
    }
    const ns = @import("sig").os.clockMonotonicNs();
    if (ns <= 0) return error.ClockUnavailable;
    return @intCast(ns);
}
