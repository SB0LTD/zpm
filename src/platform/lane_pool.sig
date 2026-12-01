//! Helper threads for intra-query scan lanes (SQL `Work.lanes`). No heap: the
//! pool, its helper control blocks and thread handles live at one stable
//! caller-owned address, and every job lives on the requesting thread's stack
//! until all of its lanes have returned.
//!
//! A statement asks for helpers; the pool grants only idle helpers, only to a
//! statement running alone (`running`, the caller's count of statements
//! executing now including the requester, is 1), only when no request in the
//! last `contention_window` saw another statement running, and only while at
//! most half of the CPU budget is occupied by statements plus helpers already
//! working; grants then fill the rest of `cpu_budget`. A server with several
//! clients therefore runs every scan on the statement's own thread (helpers
//! there only add dispatch and merge work to a CPU-bound load), and a lone
//! client's statements use the idle CPUs.
const std = @import("std");
const threads = @import("worker_thread");

pub const available = threads.available;
/// `task(arg, lane, lanes)` runs once per lane, lane in [0, lanes).
pub const Task = *const fn (arg: *anyopaque, lane: usize, lanes: usize) void;
/// Pause iterations a helper keeps polling after a job (tens of microseconds).
const linger_spins: usize = 2000;
/// Lane requests refused after one saw concurrent statements.
pub const contention_window: u32 = 32;

/// Cold-path observation of executing statements. It need not be a
/// linearizable snapshot: arrivals after sampling are always possible.
pub const ActivitySource = struct {
    ptr: *const anyopaque,
    count: *const fn (*const anyopaque) u32,
};

pub fn LanePool(comptime capacity: usize) type {
    if (capacity > 64) @compileError("lane pools track idle helpers in one 64-bit word");
    return struct {
        const Pool = @This();

        const Job = struct {
            task: Task,
            arg: *anyopaque,
            lanes: usize,
            pending: std.atomic.Value(u32),
        };

        const Helper = struct {
            thread: threads.Thread = .{},
            /// Bumped (release) after `job` and `lane` are published.
            posted: std.atomic.Value(u32) = .init(0),
            job: ?*Job = null,
            lane: usize = 0,
            pool: ?*Pool = null,
        };

        helpers: [capacity]Helper = @splat(.{}),
        /// Helpers started (the most any statement can be granted).
        count: usize = 0,
        cpu_budget: usize = 1,
        running: ?*const std.atomic.Value(u32) = null,
        activity: ?ActivitySource = null,
        idle: std.atomic.Value(u64) = .init(0),
        busy: std.atomic.Value(u32) = .init(0),
        /// Requests still refused since the last one that saw concurrency.
        contention: std.atomic.Value(u32) = .init(0),
        stopping: std.atomic.Value(u32) = .init(0),
        /// Jobs that received helpers, and helper lanes granted in total.
        jobs: std.atomic.Value(u64) = .init(0),
        granted: std.atomic.Value(u64) = .init(0),

        /// Starts `helpers` threads (at most `capacity`). The pool must stay
        /// at this address until `stop` returns. On a platform without native
        /// workers nothing starts and every run stays on the caller's thread.
        pub fn start(self: *Pool, helpers: usize, cpu_budget: usize, running: ?*const std.atomic.Value(u32)) threads.Error!void {
            self.running = running;
            self.activity = null;
            try self.startWorkers(helpers, cpu_budget);
        }

        /// Use caller-owned per-worker activity slots without changing a
        /// global counter on every request. Source must outlive stop().
        pub fn startObserved(self: *Pool, helpers: usize, cpu_budget: usize, activity: ActivitySource) threads.Error!void {
            self.running = null;
            self.activity = activity;
            try self.startWorkers(helpers, cpu_budget);
        }

        fn startWorkers(self: *Pool, helpers: usize, cpu_budget: usize) threads.Error!void {
            self.cpu_budget = @max(cpu_budget, 1);
            self.stopping.store(0, .release);
            if (!threads.available) return;
            const wanted = @min(helpers, capacity);
            errdefer self.stop();
            while (self.count < wanted) {
                const helper = &self.helpers[self.count];
                helper.* = .{ .pool = self };
                try helper.thread.start(&main, helper);
                self.count += 1;
                _ = self.idle.fetchOr(@as(u64, 1) << @intCast(self.count - 1), .release);
            }
        }

        /// Stops and joins every helper. No run may be in progress.
        pub fn stop(self: *Pool) void {
            self.stopping.store(1, .release);
            for (self.helpers[0..self.count]) |*helper| {
                _ = helper.posted.fetchAdd(1, .release);
                threads.wakeAll(&helper.posted);
            }
            for (self.helpers[0..self.count]) |*helper| helper.thread.join() catch @panic("cannot release live lane helper ownership");
            self.count = 0;
            self.idle.store(0, .release);
        }

        fn main(raw: ?*anyopaque) void {
            const helper: *Helper = @ptrCast(@alignCast(raw.?));
            const pool = helper.pool.?;
            // `posted` starts at 0 before the thread does; a job may already
            // be waiting when this thread first runs.
            var seen: u32 = 0;
            // A statement often runs several lane phases back to back. Stay
            // awake briefly after a job so the next one skips a wakeup.
            var linger: usize = 0;
            while (true) {
                const posted = helper.posted.load(.acquire);
                if (posted == seen) {
                    if (linger != 0) {
                        linger -= 1;
                        std.atomic.spinLoopHint();
                        continue;
                    }
                    threads.waitForChange(&helper.posted, seen, 1000);
                    continue;
                }
                seen = posted;
                if (pool.stopping.load(.acquire) != 0) return;
                const job = helper.job orelse continue;
                helper.job = null;
                job.task(job.arg, helper.lane, job.lanes);
                if (job.pending.fetchSub(1, .acq_rel) == 1) threads.wakeAll(&job.pending);
                linger = linger_spins;
            }
        }

        fn claim(self: *Pool, wanted: usize) u64 {
            if (wanted == 0 or self.count == 0) return 0;
            const running: u32 = @max(if (self.activity) |source| source.count(source.ptr) else
                if (self.running) |counter| counter.load(.monotonic) else 1, 1);
            if (running > 1) {
                self.contention.store(contention_window, .monotonic);
                return 0;
            }
            const recent = self.contention.load(.monotonic);
            if (recent != 0) {
                _ = self.contention.cmpxchgWeak(recent, recent - 1, .monotonic, .monotonic);
                return 0;
            }
            const working = self.busy.load(.monotonic);
            const occupied = @as(usize, running) + working;
            // Statements arrive in bursts: a server already using half of its
            // budget is about to need the rest for its own statements.
            if (occupied * 2 > self.cpu_budget) return 0;
            var allowed = @min(wanted, self.cpu_budget - occupied);
            var claimed: u64 = 0;
            while (allowed != 0) {
                const idle = self.idle.load(.monotonic);
                if (idle == 0) break;
                const bit = idle & (~idle +% 1);
                if (self.idle.cmpxchgWeak(idle, idle & ~bit, .acquire, .monotonic) == null) {
                    claimed |= bit;
                    allowed -= 1;
                }
            }
            return claimed;
        }

        /// Runs `task` on lane 0 here and on every granted helper lane, at
        /// most `wanted` helpers, and returns the lane count once all lanes
        /// have returned.
        pub fn run(self: *Pool, wanted: usize, task: Task, arg: *anyopaque) usize {
            const claimed = self.claim(wanted);
            const helpers: usize = @popCount(claimed);
            if (helpers == 0) {
                task(arg, 0, 1);
                return 1;
            }
            _ = self.busy.fetchAdd(@intCast(helpers), .monotonic);
            _ = self.jobs.fetchAdd(1, .monotonic);
            _ = self.granted.fetchAdd(helpers, .monotonic);
            var job: Job = .{ .task = task, .arg = arg, .lanes = helpers + 1, .pending = .init(@intCast(helpers)) };
            var bits = claimed;
            var lane: usize = 1;
            while (bits != 0) : (lane += 1) {
                const helper = &self.helpers[@ctz(bits)];
                bits &= bits - 1;
                helper.job = &job;
                helper.lane = lane;
                _ = helper.posted.fetchAdd(1, .release);
                threads.wakeAll(&helper.posted);
            }
            task(arg, 0, helpers + 1);
            var spins: usize = 0;
            while (true) {
                const left = job.pending.load(.acquire);
                if (left == 0) break;
                if (spins < 4096) {
                    spins += 1;
                    std.atomic.spinLoopHint();
                    continue;
                }
                threads.waitForChange(&job.pending, left, 1000);
            }
            _ = self.busy.fetchSub(@intCast(helpers), .monotonic);
            _ = self.idle.fetchOr(claimed, .release);
            return helpers + 1;
        }

        /// `run` behind an opaque pointer, the shape of SQL `LaneHook.run`.
        pub fn runOpaque(ptr: *anyopaque, wanted: usize, task: Task, arg: *anyopaque) usize {
            const self: *Pool = @ptrCast(@alignCast(ptr));
            return self.run(wanted, task, arg);
        }
    };
}

