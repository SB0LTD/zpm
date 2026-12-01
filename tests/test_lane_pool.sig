//! Lane pool contract: every chunk runs exactly once, every granted lane runs,
//! the CPU budget limits grants, concurrent requesters share helpers safely,
//! and stop joins every helper.
const std = @import("std");
const lanes_module = @import("lane_pool");
const workers = @import("worker_thread");
const Pool = lanes_module.LanePool(8);
var pool: Pool = .{};
var running: std.atomic.Value(u32) = .init(1);
var assertions: usize = 0;
fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) {
        std.debug.print("lane pool assertion {d}\n", .{assertions});
        return error.LanePoolContract;
    }
}

const Sum = struct {
    next: std.atomic.Value(usize) = .init(0),
    total: std.atomic.Value(usize) = .init(0),
    calls: std.atomic.Value(usize) = .init(0),
    lane_bits: std.atomic.Value(u64) = .init(0),
    chunks: usize = 1000,
    fn task(raw: *anyopaque, lane: usize, lanes: usize) void {
        const self: *Sum = @ptrCast(@alignCast(raw));
        _ = self.calls.fetchAdd(lanes, .monotonic);
        _ = self.lane_bits.fetchOr(@as(u64, 1) << @intCast(lane), .monotonic);
        while (true) {
            const chunk = self.next.fetchAdd(1, .monotonic);
            if (chunk >= self.chunks) break;
            _ = self.total.fetchAdd(chunk + 1, .monotonic);
        }
    }
    fn expected(self: *const Sum) usize {
        return self.chunks * (self.chunks + 1) / 2;
    }
};

var concurrent_failures: std.atomic.Value(u32) = .init(0);
fn requester(_: ?*anyopaque) void {
    for (0..500) |_| {
        var sum: Sum = .{ .chunks = 257 };
        const lanes = pool.run(7, &Sum.task, &sum);
        if (sum.total.load(.acquire) != sum.expected() or lanes == 0 or lanes > 8 or
            sum.calls.load(.acquire) != lanes * lanes or sum.lane_bits.load(.acquire) != (@as(u64, 1) << @intCast(lanes)) - 1)
            _ = concurrent_failures.fetchAdd(1, .monotonic);
    }
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    // Not started: every run stays on the caller.
    var alone: Sum = .{};
    try check(pool.run(4, &Sum.task, &alone) == 1 and alone.total.load(.acquire) == alone.expected());
    try pool.start(7, 8, &running);
    try check(pool.count == (if (workers.available) @as(usize, 7) else 0));
    for (0..300) |round| {
        var sum: Sum = .{ .chunks = 1 + round * 7 };
        const lanes = pool.run(7, &Sum.task, &sum);
        try check(sum.total.load(.acquire) == sum.expected());
        try check(sum.calls.load(.acquire) == lanes * lanes);
        try check(sum.lane_bits.load(.acquire) == (@as(u64, 1) << @intCast(lanes)) - 1);
        if (workers.available) try check(lanes == 8);
    }
    // A smaller request is honored exactly.
    var two: Sum = .{};
    try check(pool.run(2, &Sum.task, &two) == (if (workers.available) @as(usize, 3) else 1));
    // Concurrent statements get no helpers (8, 5 or 2 running), and a lone
    // statement waits out the contention window before helpers return.
    running.store(8, .release);
    var busy: Sum = .{};
    try check(pool.run(7, &Sum.task, &busy) == 1 and busy.total.load(.acquire) == busy.expected());
    running.store(5, .release);
    var half: Sum = .{};
    try check(pool.run(7, &Sum.task, &half) == 1 and half.total.load(.acquire) == half.expected());
    running.store(2, .release);
    var pair: Sum = .{};
    try check(pool.run(7, &Sum.task, &pair) == 1 and pair.total.load(.acquire) == pair.expected());
    running.store(1, .release);
    for (0..lanes_module.contention_window) |_| {
        var waiting: Sum = .{};
        try check(pool.run(7, &Sum.task, &waiting) == 1 and waiting.total.load(.acquire) == waiting.expected());
    }
    var lone: Sum = .{};
    try check(pool.run(7, &Sum.task, &lone) == (if (workers.available) @as(usize, 8) else 1));
    // Concurrent requesters share the helpers; no lane is lost or duplicated.
    if (workers.available) {
        var threads: [4]workers.Thread = @splat(.{});
        var started: usize = 0;
        defer for (threads[0..started]) |*thread| thread.join() catch {};
        for (&threads) |*thread| {
            try thread.start(&requester, null);
            started += 1;
        }
        for (threads[0..started]) |*thread| try thread.join();
        started = 0;
        try check(concurrent_failures.load(.acquire) == 0);
        try check(pool.busy.load(.acquire) == 0 and pool.idle.load(.acquire) == 0x7f);
    }
    pool.stop();
    try check(pool.count == 0);
    var after: Sum = .{};
    try check(pool.run(4, &Sum.task, &after) == 1 and after.total.load(.acquire) == after.expected());
    // Distributed activity uses the same admission/contention policy. Deliberately
    // leave the legacy counter at 8: observed mode must use only its own source.
    running.store(8, .release);
    var activity: workers.WorkerActivity(8) = .init(8);
    activity.enter(0);
    pool = .{};
    try pool.startObserved(7, 8, .{ .ptr = &activity, .count = &@TypeOf(activity).countOpaque });
    defer pool.stop();
    var observed_lone: Sum = .{};
    try check(pool.run(7, &Sum.task, &observed_lone) == (if (workers.available) @as(usize, 8) else 1));
    try check(observed_lone.total.load(.acquire) == observed_lone.expected());
    activity.enter(7);
    var observed_pair: Sum = .{};
    try check(pool.run(7, &Sum.task, &observed_pair) == 1);
    try check(observed_pair.total.load(.acquire) == observed_pair.expected());
    activity.leave(7);
    for (0..lanes_module.contention_window) |_| {
        var waiting: Sum = .{};
        try check(pool.run(7, &Sum.task, &waiting) == 1);
        try check(waiting.total.load(.acquire) == waiting.expected());
    }
    var observed_recovered: Sum = .{};
    try check(pool.run(7, &Sum.task, &observed_recovered) == (if (workers.available) @as(usize, 8) else 1));
    try check(observed_recovered.total.load(.acquire) == observed_recovered.expected());
    activity.leave(0);
    try check(activity.count() == 0);
    std.debug.print("lane pool contract: {d} assertions\n", .{assertions});
}
