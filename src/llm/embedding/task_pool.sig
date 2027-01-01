//! A fixed set of threads that share out numbered parts of one job at a time:
//! the starter works too, and returns when every part is done. Idle threads
//! spin for a moment and then sleep.
const std = @import("std");
const builtin = @import("builtin");
const worker = @import("worker_thread");

pub const max_threads = 32;
const mac = builtin.os.tag == .macos;

/// Of a Mac, how many of its fast cores there are: parts of equal size on a
/// slow one would hold up all the others. Null elsewhere.
pub fn fast() ?usize {
    if (comptime !mac) return null;
    // (processors of Intel have cores of one kind, and only the second name)
    for ([_][*:0]const u8{ "hw.perflevel0.physicalcpu", "hw.physicalcpu" }) |name| {
        var n: u32 = 0;
        var size: usize = @sizeOf(u32);
        if (std.c.sysctlbyname(name, &n, &size, null, 0) == 0 and size == @sizeOf(u32) and n > 0) return n;
    }
    return null;
}

/// `run(context, part)`; parts run in any order, on any thread.
pub const Work = struct {
    context: *const anyopaque,
    parts: usize,
    run: *const fn (context: *const anyopaque, part: usize) void,
};

pub const Pool = struct {
    threads: [max_threads - 1]worker.Thread = @splat(.{}),
    /// Threads besides the caller's.
    helpers: usize = 0,
    work: ?*const Work = null,
    stopping: std.atomic.Value(bool) = .init(false),
    generation: std.atomic.Value(u32) align(64) = .init(0),
    /// Parts of the job in the upper half, the next one to take in the lower.
    next: std.atomic.Value(u64) align(64) = .init(0),
    done: std.atomic.Value(u32) align(64) = .init(0),

    /// `threads` counts the caller. The pool stays where it is until `stop`.
    /// From here on the caller's thread too takes numbers too small for a
    /// normal f32 as zero: a network that ends in such numbers ran thirty
    /// times slower with them.
    pub fn start(self: *Pool, threads: usize) !void {
        dropTiny();
        errdefer self.stop();
        for (self.threads[0..@min(threads, max_threads) -| 1]) |*thread| {
            try thread.start(&main, self);
            self.helpers += 1;
        }
    }
    pub fn stop(self: *Pool) void {
        self.stopping.store(true, .release);
        _ = self.generation.fetchAdd(1, .seq_cst);
        worker.wakeAll(&self.generation);
        for (self.threads[0..self.helpers]) |*thread| thread.join() catch {};
        self.helpers = 0;
        self.stopping.store(false, .release);
    }

    pub fn run(self: *Pool, work: *const Work) void {
        if (self.helpers == 0 or work.parts < 2) {
            for (0..work.parts) |i| work.run(work.context, i);
            return;
        }
        self.work = work;
        self.done.store(0, .monotonic);
        self.next.store(@as(u64, work.parts) << 32, .release);
        _ = self.generation.fetchAdd(1, .seq_cst);
        worker.wakeAll(&self.generation);
        self.drain();
        while (self.done.load(.acquire) != work.parts) std.atomic.spinLoopHint();
    }

    /// `context` is a pointer to a struct with `run(self, part)`.
    pub fn each(self: *Pool, parts: usize, context: anytype) void {
        const Context = @typeInfo(@TypeOf(context)).pointer.child;
        const Adapter = struct {
            fn call(raw: *const anyopaque, part: usize) void {
                const it: *const Context = @ptrCast(@alignCast(raw));
                it.run(part);
            }
        };
        self.run(&.{ .context = context, .parts = parts, .run = &Adapter.call });
    }

    fn drain(self: *Pool) void {
        while (true) {
            const claim = self.next.fetchAdd(1, .acq_rel);
            const i: u32 = @truncate(claim);
            if (i >= claim >> 32) return;
            const work = self.work.?;
            work.run(work.context, i);
            _ = self.done.fetchAdd(1, .release);
        }
    }

    fn main(raw: ?*anyopaque) void {
        const self: *Pool = @ptrCast(@alignCast(raw.?));
        // Somebody waits for the answer: the fast cores.
        if (mac) _ = std.c.pthread_set_qos_class_self_np(.USER_INITIATED, 0);
        dropTiny();
        var seen: u32 = 0;
        while (true) {
            var spins: u32 = 0;
            while (self.generation.load(.acquire) == seen) {
                spins += 1;
                if (spins < 20_000) std.atomic.spinLoopHint() else worker.waitForChange(&self.generation, seen, 1000);
            }
            seen = self.generation.load(.acquire);
            if (self.stopping.load(.acquire)) return;
            self.drain();
        }
    }
};

fn dropTiny() void {
    if (comptime mac and builtin.cpu.arch == .aarch64) {
        // FZ of the control register, and FZ16 for numbers of 16 bits stays
        // off: half precision lives on small ones.
        const now = asm ("mrs %[now], fpcr"
            : [now] "=r" (-> u64),
        );
        asm volatile ("msr fpcr, %[new]"
            :
            : [new] "r" (now | (1 << 24)),
        );
        return;
    }
    if (comptime builtin.cpu.arch != .x86_64) return;
    var state: u32 = 0;
    asm volatile ("stmxcsr (%[at])"
        :
        : [at] "r" (&state),
        : .{ .memory = true });
    // Flush results to zero, take operands as zero.
    state |= 0x8040;
    asm volatile ("ldmxcsr (%[at])"
        :
        : [at] "r" (&state),
        : .{ .memory = true });
}

test "every part runs once, job after job" {
    const Job = struct {
        seen: *[1000]std.atomic.Value(u32),
        fn run(self: *const @This(), part: usize) void {
            _ = self.seen[part].fetchAdd(1, .monotonic);
        }
    };
    const Static = struct {
        var pool: Pool = .{};
        var seen: [1000]std.atomic.Value(u32) = @splat(.init(0));
    };
    try Static.pool.start(4);
    defer Static.pool.stop();
    const job: Job = .{ .seen = &Static.seen };
    for (0..200) |_| Static.pool.each(1000, &job);
    for (&Static.seen) |*s| try std.testing.expectEqual(200, s.load(.monotonic));
}
