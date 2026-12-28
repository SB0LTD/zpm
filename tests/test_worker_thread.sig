//! Assert ownership, reusable joined workers, contended increments and signals.
//! Every desktop target has native workers in either link mode (Windows,
//! Linux with or without libc, macOS with libc), so a regression to a
//! single-threaded build fails here instead of skipping.
const std = @import("std");
const builtin = @import("builtin");
const workers = @import("worker_thread");
var mutex: workers.Mutex = .{};
var signal: workers.Signal = .{};
var ready: std.atomic.Value(u32) = .init(0);
var go: std.atomic.Value(u32) = .init(0);
var count: u64 = 0;
var assertions: usize = 0;
fn check(ok: bool) !void { assertions += 1; if (!ok) return error.WorkerContract; }
fn entry(_: ?*anyopaque) void {
    _ = ready.fetchAdd(1, .release); signal.notify();
    while (go.load(.acquire) == 0) workers.waitForChange(&go, 0, 1000);
    for (0..20000) |_| { mutex.lock(); count += 1; mutex.unlock(); }
}
var deep_sum: std.atomic.Value(u64) = .init(0);
/// A waiter parked with a long timeout must wake on wakeAll, not on timeout.
var parked: std.atomic.Value(u32) = .init(0);
var parked_ready: std.atomic.Value(u32) = .init(0);
var parked_rounds: std.atomic.Value(u32) = .init(0);
fn sleeper(_: ?*anyopaque) void {
    var seen: u32 = 0;
    while (seen < 50) {
        _ = parked_ready.fetchAdd(1, .release);
        while (parked.load(.acquire) == seen) workers.waitForChange(&parked, seen, 10000);
        seen = parked.load(.acquire);
        _ = parked_rounds.fetchAdd(1, .release);
    }
}
/// Uses all but 1 MiB of the reserved stack, writing one byte per page. It
/// overflows unless the worker really received `stack_bytes`.
fn deep(_: ?*anyopaque) void {
    var frame: [workers.stack_bytes - 1024 * 1024]u8 = undefined;
    var at: usize = 0;
    while (at < frame.len) : (at += 4096) frame[at] = @truncate(at >> 12);
    std.mem.doNotOptimizeAway(&frame);
    var sum: u64 = 0;
    at = 0;
    while (at < frame.len) : (at += 4096) sum += frame[at];
    deep_sum.store(sum, .release);
}
const Pin = struct {
    target: usize,
    pinned: bool = false,

    fn entry(raw: ?*anyopaque) void {
        const self: *Pin = @ptrCast(@alignCast(raw.?));
        workers.affinity.pinCurrent(self.target) catch return;
        var one: [1]usize = undefined;
        const active = workers.affinity.current(&one) orelse return;
        self.pinned = active.len == 1 and active[0] == self.target;
    }
};

fn affinityContract() !void {
    var before_buffer: [1024]usize = undefined;
    const before = workers.affinity.current(&before_buffer) orelse return error.NoEffectiveAffinity;
    try check(before.len != 0);
    var worker: workers.Thread = .{};
    var plan: Pin = .{ .target = before[before.len - 1] };
    try worker.start(&Pin.entry, &plan);
    try worker.join();
    try check(plan.pinned);
    var after_buffer: [1024]usize = undefined;
    const after = workers.affinity.current(&after_buffer) orelse return error.NoEffectiveAffinity;
    try check(std.mem.eql(usize, before, after));
}

const Idle = struct {
    idle: bool = false,
    fn entry(raw: ?*anyopaque) void {
        const self: *Idle = @ptrCast(@alignCast(raw.?));
        workers.affinity.idlePriorityCurrent() catch return;
        self.idle = workers.affinity.idlePriority();
    }
};

/// SCHED_IDLE applies to the calling thread only, not to the process.
fn idlePriorityContract() !void {
    var worker: workers.Thread = .{};
    var plan: Idle = .{};
    try worker.start(&Idle.entry, &plan);
    try worker.join();
    try check(plan.idle);
    try check(!workers.affinity.idlePriority());
}

pub fn main(init: std.process.Init) !void {
    if (comptime workers.affinity.available) try affinityContract();
    if (comptime workers.affinity.available) try idlePriorityContract();
    try check(mutex.tryLock());
    try check(!mutex.tryLock());
    mutex.unlock();
    try check(workers.available == (builtin.os.tag == .windows or builtin.os.tag == .linux or builtin.os.tag == .macos));
    if (!workers.available) {
        var unavailable: workers.Thread = .{};
        if (unavailable.start(&entry, null)) |_| return error.UnexpectedWorker else |err| try check(err == error.UnsupportedPlatform);
    } else {
        var threads: [8]workers.Thread = @splat(.{});
        var started: usize = 0;
        // Even failure must release and join all successfully started workers.
        defer {
            go.store(1, .release); workers.wakeAll(&go);
            for (threads[0..started]) |*thread| thread.join() catch @panic("join failed: control block remains owned");
        }
        for (&threads) |*thread| { try thread.start(&entry, null); started += 1; }
        while (ready.load(.acquire) != threads.len) {
            const epoch = signal.epoch.load(.acquire);
            if (ready.load(.acquire) != threads.len) signal.wait(epoch, 1000);
        }
        if (threads[0].start(&entry, null)) |_| return error.DoubleStart else |err| try check(err == error.AlreadyStarted);
        go.store(1, .release); workers.wakeAll(&go);
        for (&threads) |*thread| try thread.join();
        started = 0;
        try check(count == threads.len * 20000);
        try threads[0].join(); // joined handles are reusable and join is idempotent.
        try threads[0].start(&entry, null); started = 1;
        try threads[0].join(); started = 0;
        try check(count == (threads.len + 1) * 20000);
        const before = signal.epoch.load(.acquire);
        signal.notify();
        signal.wait(before, 1000); // already changed: must not sleep for timeout.
        try check(signal.epoch.load(.acquire) != before);
        // Debug workers get the 16 MiB main-thread default; optimized builds 4 MiB.
        try check(workers.stack_bytes == if (@import("builtin").mode == .debug) 16 * 1024 * 1024 else 4 * 1024 * 1024);
        var deep_thread: workers.Thread = .{};
        try deep_thread.start(&deep, null);
        try deep_thread.join();
        var expected: u64 = 0;
        var at: usize = 0;
        while (at < workers.stack_bytes - 1024 * 1024) : (at += 4096) expected += @as(u8, @truncate(at >> 12));
        try check(deep_sum.load(.acquire) == expected);
        // 50 park/wake rounds with a 10 s timeout: a lost wakeup would cost
        // 10 s per round, so the whole exchange must finish within 5 s.
        const io = init.io;
        const began = std.Io.Timestamp.now(io, .awake);
        var parker: workers.Thread = .{};
        try parker.start(&sleeper, null);
        var round: u32 = 0;
        while (round < 50) : (round += 1) {
            while (parked_ready.load(.acquire) <= round) workers.yieldProcessor();
            // Let the sleeper reach its wait (or not: both orders must work).
            for (0..(round % 4) * 2000) |_| std.atomic.spinLoopHint();
            parked.store(round + 1, .release);
            workers.wakeAll(&parked);
        }
        try parker.join();
        const elapsed_ns = began.untilNow(io, .awake).nanoseconds;
        try check(parked_rounds.load(.acquire) == 50);
        try check(elapsed_ns < 5 * std.time.ns_per_s);
    }
    var buffer: [192]u8 = undefined;
    const message = try std.fmt.bufPrint(&buffer, "PASS native worker ownership/mutex/signal ({s}, libc={}): {d} assertions\n", .{ workers.backend, builtin.link_libc, assertions });
    try std.Io.File.stdout().writeStreamingAll(init.io, message);
}
