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

// Linux uapi struct sched_attr through SCHED_ATTR_SIZE_VER1. A fair task's
// runtime is its requested time slice on kernels that support custom slices.
const SchedulingAttributes = extern struct {
    size: u32 = @sizeOf(SchedulingAttributes),
    policy: u32 = 0,
    flags: u64 = 0,
    nice: i32 = 0,
    priority: u32 = 0,
    runtime: u64 = 0,
    deadline: u64 = 0,
    period: u64 = 0,
    util_min: u32 = 0,
    util_max: u32 = 0,
};

fn schedulingAttributes() !SchedulingAttributes {
    var settings: SchedulingAttributes = .{};
    const result = linux.syscall4(.sched_getattr, 0, @intFromPtr(&settings), @sizeOf(SchedulingAttributes), 0);
    if (linux.errno(result) != .SUCCESS) return error.FairSliceUnavailable;
    return settings;
}

/// Requests a slice for the current SCHED_OTHER thread. The scheduler class,
/// nice value and CPU affinity are preserved. Older Linux kernels can ignore
/// the request, so check the kernel's effective value before reporting success.
pub fn setCurrentFairSlice(nanoseconds: u64) !void {
    if (comptime !available) return error.FairSliceUnavailable;
    var settings = try schedulingAttributes();
    if (settings.policy != 0 or settings.runtime == 0 or nanoseconds == 0)
        return error.FairSliceUnavailable;
    if (settings.runtime == nanoseconds) return;
    settings.size = @sizeOf(SchedulingAttributes);
    settings.runtime = nanoseconds;
    const result = linux.syscall3(.sched_setattr, 0, @intFromPtr(&settings), 0);
    if (linux.errno(result) != .SUCCESS) return error.FairSliceUnavailable;
    if ((try schedulingAttributes()).runtime != nanoseconds) return error.FairSliceUnavailable;
}
