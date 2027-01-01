//! Threads for one picture: started when it comes, gone when it is done, at
//! low priority, so that nothing else on the computer waits for them. A crew
//! starts once: make a new one (`.{}`) for the next picture.
const std = @import("std");
const builtin = @import("builtin");
const worker = @import("worker_thread");

pub const most = 8;

/// One part of a job, on the thread that has the scratch of this number.
pub const Call = *const fn (*const anyopaque, usize, usize) void;

/// Whoever does the work on a picture: a crew, or threads that are there
/// already. Nobody else may give them work meanwhile.
pub const Hands = struct {
    owner: *anyopaque,
    /// Threads besides the caller's.
    count: usize,
    share: *const fn (*anyopaque, usize, *const anyopaque, Call) void,
    /// Asked between two jobs, on the caller's thread; true: give up.
    asked: *const fn (*anyopaque) bool,

    /// `context.run(part, slot)` for every part, on all threads; `slot` is at
    /// most `count` and belongs to one thread at a time.
    pub fn each(self: Hands, parts: usize, context: anytype) void {
        const Context = @typeInfo(@TypeOf(context)).pointer.child;
        const Adapter = struct {
            fn call(raw: *const anyopaque, part: usize, slot: usize) void {
                const it: *const Context = @ptrCast(@alignCast(raw));
                it.run(part, slot);
            }
        };
        self.share(self.owner, parts, context, &Adapter.call);
    }
    pub fn stopped(self: Hands) bool {
        return self.asked(self.owner);
    }
};

pub const Crew = struct {
    threads: [most]worker.Thread = @splat(.{}),
    count: usize = 0,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Set from outside: what is left of the work is to be passed over.
    cancelled: std.atomic.Value(bool) = .init(false),
    generation: std.atomic.Value(u32) align(64) = .init(0),
    next: std.atomic.Value(u32) align(64) = .init(0),
    idle: std.atomic.Value(u32) align(64) = .init(0),
    /// Threads that have their number.
    slots: std.atomic.Value(u32) = .init(0),
    parts: u32 = 0,
    context: *const anyopaque = undefined,
    call: Call = undefined,

    /// All but the caller's thread, which leads: see `Hands.each`.
    pub fn start(self: *Crew, count: usize) worker.Error!void {
        errdefer self.stop();
        for (self.threads[0 .. std.math.clamp(count, 1, most) - 1]) |*thread| {
            try thread.start(&main, self);
            self.count += 1;
        }
    }
    pub fn stop(self: *Crew) void {
        self.stopping.store(true, .release);
        _ = self.generation.fetchAdd(1, .seq_cst);
        worker.wakeAll(&self.generation);
        for (self.threads[0..self.count]) |*thread| thread.join() catch {};
        self.count = 0;
        self.stopping.store(false, .release);
    }
    pub fn stopped(self: *const Crew) bool {
        return self.cancelled.load(.monotonic);
    }

    /// Of a crew that was started, until it stops.
    pub fn hands(self: *Crew) Hands {
        return .{ .owner = self, .count = self.count, .share = &spread, .asked = &wasStopped };
    }
    fn wasStopped(raw: *anyopaque) bool {
        const self: *Crew = @ptrCast(@alignCast(raw));
        return self.stopped();
    }
    fn spread(raw: *anyopaque, parts: usize, context: *const anyopaque, call: Call) void {
        const self: *Crew = @ptrCast(@alignCast(raw));
        self.context = context;
        self.call = call;
        self.parts = @intCast(parts);
        self.next.store(0, .monotonic);
        self.idle.store(0, .monotonic);
        _ = self.generation.fetchAdd(1, .seq_cst);
        worker.wakeAll(&self.generation);
        self.drain(0);
        while (true) {
            const seen = self.idle.load(.acquire);
            if (seen == self.count) return;
            pause(&self.idle, seen);
        }
    }

    fn drain(self: *Crew, slot: usize) void {
        while (!self.stopped()) {
            const part = self.next.fetchAdd(1, .monotonic);
            if (part >= self.parts) return;
            self.call(self.context, part, slot);
        }
    }

    fn main(raw: ?*anyopaque) void {
        const self: *Crew = @ptrCast(@alignCast(raw.?));
        lowerPriority();
        var slot: usize = 0;
        var seen: u32 = 0;
        while (true) {
            const now = self.generation.load(.acquire);
            if (now == seen) {
                pause(&self.generation, seen);
                continue;
            }
            seen = now;
            if (self.stopping.load(.acquire)) return;
            if (slot == 0) slot = self.slots.fetchAdd(1, .monotonic) + 1;
            self.drain(slot);
            _ = self.idle.fetchAdd(1, .release);
            worker.wakeAll(&self.idle);
        }
    }
};

/// A moment awake, for the short gaps between two parts of a layer, then
/// asleep until `word` changes.
fn pause(word: *const std.atomic.Value(u32), seen: u32) void {
    for (0..2000) |_| {
        if (word.load(.acquire) != seen) return;
        std.atomic.spinLoopHint();
    }
    worker.waitForChange(word, seen, 100);
}

extern "kernel32" fn GetCurrentThread() callconv(.winapi) *anyopaque;
extern "kernel32" fn SetThreadPriority(*anyopaque, c_int) callconv(.winapi) c_int;

pub fn lowerPriority() void {
    // THREAD_PRIORITY_LOWEST. Elsewhere the threads keep theirs.
    if (builtin.os.tag == .windows) _ = SetThreadPriority(GetCurrentThread(), -2);
}
