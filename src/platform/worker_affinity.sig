//! Read and narrow the current Linux worker affinity without allocating.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const available = builtin.os.tag == .linux;
const word_bits = @bitSizeOf(usize);

/// Returns the complete effective mask, or null when the caller cannot
/// represent it. Pinning may fail if the OS subsequently changes the mask.
pub fn current(cpus: []usize) ?[]usize {
    if (comptime !available) return null;
    var mask: linux.cpu_set_t = @splat(0);
    const status = linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &mask);
    if (linux.errno(status) != .SUCCESS) return null;
    var count: usize = 0;
    for (mask, 0..) |word, index| {
        var bits = word;
        while (bits != 0) {
            if (count == cpus.len) return null;
            cpus[count] = index * word_bits + @ctz(bits);
            count += 1;
            bits &= bits - 1;
        }
    }
    return cpus[0..count];
}

pub fn pinCurrent(cpu: usize) !void {
    if (comptime !available) return error.AffinityUnavailable;
    var mask: linux.cpu_set_t = @splat(0);
    if (cpu >= mask.len * word_bits) return error.AffinityUnavailable;
    mask[cpu / word_bits] = @as(usize, 1) << @intCast(cpu % word_bits);
    try linux.sched_setaffinity(0, &mask);
}

/// Moves the calling thread to SCHED_IDLE. Its CPU then counts as idle
/// when the kernel places a woken task, so a thread this one wakes over a
/// local socket (a client waiting for its reply) runs on this CPU at once
/// instead of being woken on another, idle one. Any normal thread runnable
/// on the same CPU runs first, and an unprivileged thread cannot return to
/// SCHED_OTHER (that needs RLIMIT_NICE >= 20 or CAP_SYS_NICE): one way.
pub fn idlePriorityCurrent() !void {
    if (comptime !available) return error.SchedulingUnavailable;
    const SCHED_IDLE: usize = 5;
    var param: extern struct { priority: i32 } = .{ .priority = 0 };
    const status = linux.syscall3(.sched_setscheduler, 0, SCHED_IDLE, @intFromPtr(&param));
    if (linux.errno(status) != .SUCCESS) return error.SchedulingUnavailable;
}

/// Whether the calling thread runs under SCHED_IDLE.
pub fn idlePriority() bool {
    if (comptime !available) return false;
    const status = linux.syscall1(.sched_getscheduler, 0);
    return linux.errno(status) == .SUCCESS and status == 5;
}
