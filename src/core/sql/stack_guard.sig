//! PostgreSQL's check_stack_depth (tcop/postgres.c) for every thread that
//! runs statements (B12 wave 7, safety lane, RB-01). Recursive engine code
//! (expression evaluation, routine calls, nested statements, binding,
//! parsing, view expansion, subqueries, nested records, JSON and regular
//! expressions) compares its frame address with the calling thread's stack
//! floor and fails with 54001 "stack depth limit exceeded" instead of
//! overflowing the native stack, whatever the Config depth limits allow.
//!
//! The floor is the lowest address of the thread's stack plus `slop`
//! (PostgreSQL's STACK_DEPTH_SLOP): room for the deepest call chain between
//! two checks. A thread finds its bounds once, on its first check:
//! - Windows: GetCurrentThreadStackLimits, for any thread (the main thread,
//!   RAMSQL's reactors and workers).
//! - Linux, the main thread: the top of the stack (the page holding the
//!   AT_EXECFN string the kernel copies there, read from libc's getauxval
//!   when libc is linked) minus RLIMIT_STACK. With no limit (`ulimit -s
//!   unlimited`) or a very large one, minus a size the kernel always has
//!   room for (mainStackSize).
//! - Linux, other threads: the /proc/self/maps mapping that holds the stack
//!   pointer (it starts above the thread's guard page). Its upper end may
//!   include adjacent mappings, so report only depth below the initial frame.
//! - macOS with libc: pthread_get_stackaddr_np/pthread_get_stacksize_np on
//!   the calling pthread, including the main thread and caller-mapped stacks.
//! - Elsewhere, or when the bounds cannot be read: no floor (the Config
//!   depth limits still apply). An embedder that runs statements on a stack
//!   of its own sets the bounds with `setThreadStack`.
//! After that a check is one thread-local load and a pointer compare.
const std = @import("std");
const builtin = @import("builtin");

/// Bytes kept free below the deepest check: the largest chain of frames
/// between two checks (one nested function call with its arguments, a
/// statement's binder or executor entry) and the operating system's own
/// guard pages. Debug frames are several times larger: the largest Debug
/// chain measured between two checks is about 83 KiB (an inline arm of
/// expr.evalFunction, whose frame alone is 77 KiB; a parser leaf below
/// expression() is about 75 KiB). Debug keeps 96 KiB, well inside the 4 MiB
/// Debug stack gate's headroom (Debug workers run on 16 MiB stacks).
pub const margin: usize = if (builtin.mode == .debug) 96 * 1024 else 256 * 1024;

/// A large stack keeps a sixteenth of itself free instead when that is more:
/// wide builds (1,600 stored columns) hold a few stored rows in the frames
/// between two checks, about 1 MiB, and size their stacks by the same rows
/// (RamSQL: 25.6 MiB, so 1.6 MiB kept). Stacks up to 4 MiB (1.5 MiB in
/// Debug) keep `margin`.
pub fn slop(size: usize) usize {
    return @max(margin, size / 16);
}

const unknown: usize = std.math.maxInt(usize);
const thread_local = switch (builtin.os.tag) {
    .windows, .linux => true,
    .macos => builtin.link_libc,
    else => false,
};

const State = if (thread_local) struct {
    /// Lowest frame address checks accept; `unknown` until the thread's
    /// first check, 0 when the bounds are unknown (no check).
    threadlocal var floor: usize = unknown;
    /// The usable depth in KiB (the HINT's "currently").
    threadlocal var depth_kib: usize = 0;
} else struct {
    var floor: usize = 0;
    var depth_kib: usize = 0;
};

/// check_stack_depth: StackDepthExceeded (54001) when the caller's frame
/// lies below the thread's floor.
pub inline fn check() error{StackDepthExceeded}!void {
    if (@frameAddress() < State.floor) return slow(@frameAddress());
}

noinline fn slow(frame: usize) error{StackDepthExceeded}!void {
    if (State.floor == unknown) {
        discover(frame);
        if (frame >= State.floor) return;
    }
    return error.StackDepthExceeded;
}

/// The usable stack depth of the calling thread in KiB (0: unknown).
pub fn depthKib() usize {
    if (State.floor == unknown) discover(@frameAddress());
    return State.depth_kib;
}

/// Sets the calling thread's stack bounds (`low` its lowest usable
/// address, `high` its top); low 0 turns the check off for the thread.
pub fn setThreadStack(low: usize, high: usize) void {
    if (low == 0 or high <= low) {
        State.floor = 0;
        State.depth_kib = 0;
        return;
    }
    // A known stack with no safe headroom must reject entry, not disable the
    // guard. Subtraction also avoids overflow for caller-provided bounds.
    const keep = slop(high - low);
    if (high - low <= keep) {
        State.floor = high;
        State.depth_kib = 0;
        return;
    }
    State.floor = low + keep;
    State.depth_kib = (high - State.floor) / 1024;
}

/// Reads the calling thread's bounds again at its next check: for a program
/// that changes its own RLIMIT_STACK while it runs.
pub fn forgetThreadStack() void {
    State.floor = if (thread_local) unknown else 0;
}

fn discover(frame: usize) void {
    const bounds = threadStack(frame) orelse return setThreadStack(0, 0);
    // The frame must lie inside the bounds read; otherwise they are wrong.
    if (frame < bounds[0] or frame >= bounds[1]) return setThreadStack(0, 0);
    setThreadStack(bounds[0], bounds[1]);
}

const Windows = struct {
    extern "kernel32" fn GetCurrentThreadStackLimits(low: *usize, high: *usize) callconv(.winapi) void;
};

const Darwin = struct {
    extern "c" fn pthread_get_stackaddr_np(thread: std.c.pthread_t) callconv(.c) ?*anyopaque;
    extern "c" fn pthread_get_stacksize_np(thread: std.c.pthread_t) callconv(.c) usize;
};

fn threadStack(frame: usize) ?[2]usize {
    switch (builtin.os.tag) {
        .windows => {
            var low: usize = 0;
            var high: usize = 0;
            Windows.GetCurrentThreadStackLimits(&low, &high);
            if (low == 0 or high <= low) return null;
            return .{ low, high };
        },
        .linux => {
            const linux = std.os.linux;
            if (linux.gettid() == linux.getpid()) return mainStack(frame);
            const bounds = mappingAt(frame) orelse return null;
            // Linux can merge the readable stack with adjacent mappings.
            // The guard page fixes its low end, but the mapping's high end
            // need not be the thread's stack top. Only the initial frame and
            // the pages below it are known usable stack. This keeps the same
            // safety floor without overstating max_stack_depth in the HINT.
            // high is exclusive; keep the discovery frame inside the bounds.
            return .{ bounds[0], frame +| 1 };
        },
        .macos => {
            if (!builtin.link_libc) return null;
            const thread = std.c.pthread_self();
            const high = @intFromPtr(Darwin.pthread_get_stackaddr_np(thread) orelse return null);
            const size = Darwin.pthread_get_stacksize_np(thread);
            // Darwin returns the high address; the stack grows downward.
            // See Apple's libpthread src/pthread.c stack introspection APIs.
            if (size == 0 or size >= high) return null;
            return .{ high - size, high };
        },
        else => return null,
    }
}

/// The main thread's stack grows down from the top of its mapping to
/// RLIMIT_STACK below it (the kernel's acct_stack_growth). The top is the
/// page above the AT_EXECFN string the kernel copies there, or else the end
/// of the mapping that holds the caller's frame.
fn mainStack(frame: usize) ?[2]usize {
    const linux = std.os.linux;
    const page: usize = 4096;
    const execfn = auxiliaryValue(std.elf.AT.EXECFN);
    const top = if (execfn != 0) std.mem.alignForward(usize, execfn + 1, page) else (mappingAt(frame) orelse return null)[1];
    var limits: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.STACK, &limits)) != .SUCCESS) return null;
    const size = mainStackSize(if (limits.cur == linux.RLIM.INFINITY) null else limits.cur, top -| frame);
    if (size <= page or size >= top) return null;
    return .{ top - size + page, top };
}

/// The room a main thread without a stack limit is given below its first
/// check: Sig's own main stack size. Its startup raises RLIMIT_STACK to
/// that size but leaves an unlimited one alone, so the usual 8 MiB would
/// refuse a program that needs what it was linked for, only when the
/// limit is unlimited.
const unlimited_room: u64 = 16 * 1024 * 1024;

/// The most a main stack is trusted to grow. No limit is no promise: the
/// stack ends at the next mapping below it. Linux keeps at least 128 MiB
/// (less its random offset) free there, whatever the limit was when the
/// program started or is raised to later.
const largest_main_stack: u64 = 64 * 1024 * 1024;

/// Usable bytes below the main stack's top under RLIMIT_STACK `limit`
/// (null: unlimited), when `used` bytes are in use at the first check.
pub fn mainStackSize(limit: ?u64, used: usize) usize {
    const wanted: u64 = limit orelse (unlimited_room +| used);
    return @intCast(@min(wanted, largest_main_stack));
}

/// getauxval. With libc linked (Linux contracts and servers link glibc),
/// libc's startup code receives the auxiliary vector and Sig's startup never
/// runs, so std.os.linux.getauxval (which reads the copy Sig's startup
/// records) answers 0 for every entry: ask libc instead.
fn auxiliaryValue(kind: usize) usize {
    if (builtin.link_libc) return std.c.getauxval(kind);
    return std.os.linux.getauxval(kind);
}

/// The /proc/self/maps entry holding `address` (a thread's stack mapping).
fn mappingAt(address: usize) ?[2]usize {
    const linux = std.os.linux;
    const opened = linux.open("/proc/self/maps", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);
    var buffer: [512]u8 = undefined;
    // Per line: the start address, '-', the end address, then the rest.
    var field: u2 = 0;
    var start: usize = 0;
    var end: usize = 0;
    var digits: usize = 0;
    while (true) {
        const count = linux.read(fd, &buffer, buffer.len);
        if (linux.errno(count) != .SUCCESS or count == 0) return null;
        for (buffer[0..count]) |byte| {
            if (byte == '\n') {
                field = 0;
                start = 0;
                end = 0;
                digits = 0;
                continue;
            }
            switch (field) {
                0, 1 => {
                    const value: ?usize = switch (byte) {
                        '0'...'9' => byte - '0',
                        'a'...'f' => byte - 'a' + 10,
                        else => null,
                    };
                    if (value) |nibble| {
                        if (digits == @sizeOf(usize) * 2) {
                            field = 3;
                            continue;
                        }
                        digits += 1;
                        if (field == 0) start = (start << 4) | nibble else end = (end << 4) | nibble;
                    } else if (field == 0 and byte == '-') {
                        field = 1;
                        digits = 0;
                    } else {
                        if (field == 1 and start <= address and address < end) return .{ start, end };
                        field = 3;
                    }
                },
                else => {},
            }
        }
    }
}
