//! Joined OS workers with caller-owned control blocks. No language heap.
//! Backends:
//! - Windows: CreateThread (the OS owns the stack reservation), WaitOnAddress.
//! - Linux without libc: std.Thread maps its stack and TLS directly; futex.
//! - libc (Linux with libc, macOS): pthread_create on a stack this control
//!   block maps itself, with a PROT_NONE guard below it, so libc sets up its
//!   own thread-local storage and thread descriptor. Nothing here allocates;
//!   libc's internal thread bookkeeping is libc's own.
//! - Wait/wake: futex on Linux in both link modes (a kernel interface on our
//!   own word, independent of libc). macOS has no public futex: waits park on
//!   one of a fixed table of pthread mutex/condition-variable buckets chosen
//!   by address (POSIX API only; __ulock_wait is private, and
//!   os_sync_wait_on_address needs macOS 14.4).
//! - Native SB0: thread_create on a kernel-mapped stack (the kernel caps a
//!   native stack at 8 MiB, so stack_bytes is clamped there) and
//!   thread_join. OFF unless the root declares `pub const
//!   sb0_native_threads = true`: Sig 0.6.9's aarch64-sb0 backend is
//!   single-threaded (threadlocal lowers to a plain global), so a default
//!   SB0 build reports available = false and runs one reactor; waits and
//!   sleepMicroseconds still park on the kernel timer. The consolidated ABI has no address wait yet, so waits
//!   park the thread with thread_sleep_until in a bounded backoff (yield,
//!   then 50 us doubling to 1 ms, never past the caller's timeout) and
//!   wakeAll is a no-op: a woken word is seen within one backoff step.
const std = @import("std");
const builtin = @import("builtin");
const root = @import("root");
/// Named module so one file serves every platform module of an SB0 build.
const sb0 = if (builtin.os.tag == .sb0) @import("sb0_sys") else struct {};
const is_sb0 = builtin.os.tag == .sb0;
pub const affinity = @import("worker_affinity.sig");
/// libc-linked targets start workers with pthreads.
const posix_threads = builtin.link_libc and (builtin.os.tag == .linux or builtin.os.tag == .macos);
pub const available = builtin.os.tag == .windows or builtin.os.tag == .linux or builtin.os.tag == .macos or
    (is_sb0 and sb0_threads);
const sb0_threads = is_sb0 and @hasDecl(root, "sb0_native_threads") and root.sb0_native_threads;
/// The thread and wait backend of this build (contracts print it).
pub const backend: []const u8 = switch (builtin.os.tag) {
    .windows => "windows-thread+wait-on-address",
    .linux => if (builtin.link_libc) "pthread+futex" else "linux-thread+futex",
    .macos => "pthread+condvar-buckets",
    .sb0 => "sb0-thread+sleep-park",
    else => "none",
};
const Win = struct {
    extern "kernel32" fn CreateThread(?*anyopaque, usize, *const fn (?*anyopaque) callconv(.winapi) u32, ?*anyopaque, u32, ?*u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn WaitForSingleObject(*anyopaque, u32) callconv(.winapi) u32;
    extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) c_int;
    extern "ntdll" fn RtlAcquireSRWLockExclusive(*usize) callconv(.winapi) void;
    extern "ntdll" fn RtlTryAcquireSRWLockExclusive(*usize) callconv(.winapi) u8;
    extern "ntdll" fn RtlReleaseSRWLockExclusive(*usize) callconv(.winapi) void;
    extern "ntdll" fn RtlAcquireSRWLockShared(*usize) callconv(.winapi) void;
    extern "ntdll" fn RtlTryAcquireSRWLockShared(*usize) callconv(.winapi) u8;
    extern "ntdll" fn RtlReleaseSRWLockShared(*usize) callconv(.winapi) void;
    extern "ntdll" fn RtlWaitOnAddress(*const anyopaque, *const anyopaque, usize, *const i64) callconv(.winapi) i32;
    extern "ntdll" fn RtlWakeAddressAll(*const anyopaque) callconv(.winapi) void;
    extern "ntdll" fn RtlWakeAddressSingle(*const anyopaque) callconv(.winapi) void;
    extern "kernel32" fn SwitchToThread() callconv(.winapi) c_int;
    extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
};
pub const Entry = *const fn (?*anyopaque) void;
/// Worker stack size. Debug frames are far larger than optimized ones: no
/// slot reuse, and every by-value aggregate gets its own stack copy. One
/// RAMSQL dispatch frame alone exceeded 4 MiB in Debug. So Debug workers
/// match the executable's default 16 MiB main stack, and optimized builds
/// keep 4 MiB. Both are reservations that the OS commits as pages are touched.
/// Callers that budget memory per worker should count this.
/// An executable sizes its workers by declaring `pub const worker_stack_bytes`
/// in its root file (rows wider than the default frames assume need more).
/// Rounded up to `guard_bytes`, a multiple of every page size in use: macOS
/// refuses a pthread stack whose size is not a multiple of its page size
/// (16 KiB on Apple silicon), and an executable's `worker_stack_bytes` is
/// computed from row shapes, not pages.
pub const stack_bytes: usize = std.mem.alignForward(usize, if (is_sb0) @min(requested_stack_bytes, sb0.max_thread_stack) else requested_stack_bytes, guard_bytes);
const requested_stack_bytes: usize = if (@hasDecl(root, "worker_stack_bytes")) root.worker_stack_bytes else default_stack_bytes;
pub const default_stack_bytes: usize = if (builtin.mode == .debug) 16 * 1024 * 1024 else 4 * 1024 * 1024;
/// Inaccessible pages below a pthread worker's stack (a multiple of every
/// page size in use: 4 KiB and Apple silicon's 16 KiB).
pub const guard_bytes: usize = 64 * 1024;
pub const Error = error{ UnsupportedPlatform, AlreadyStarted, ThreadCreationFailed, ThreadJoinFailed };
const Stack = []align(std.heap.page_size_min) u8;

/// Must remain at a stable address until join returns. The context must also
/// outlive join. No detach operation: ownership never escapes the caller.
pub const Thread = struct {
    handle: if (builtin.os.tag == .windows) ?*anyopaque else if (is_sb0) ?sb0.Handle else if (posix_threads) ?std.c.pthread_t else ?std.Thread = null,
    /// pthread workers: the guard plus stack mapping, unmapped after join.
    stack: if (posix_threads) ?Stack else void = if (posix_threads) null else {},
    entry: Entry = undefined,
    context: ?*anyopaque = null,

    fn run(self: *Thread) void { self.entry(self.context); }
    fn windowsEntry(raw: ?*anyopaque) callconv(.winapi) u32 {
        const self: *Thread = @ptrCast(@alignCast(raw.?));
        self.run();
        return 0;
    }
    fn posixEntry(raw: ?*anyopaque) callconv(.c) ?*anyopaque {
        const self: *Thread = @ptrCast(@alignCast(raw.?));
        self.run();
        return null;
    }
    /// The kernel enters with x0 = arg on a fresh stack and no return
    /// address: the thread must leave through thread_exit.
    fn sb0Entry(raw: usize) callconv(.c) noreturn {
        const self: *Thread = @ptrFromInt(raw);
        self.run();
        sb0.threadExit(0);
    }
    pub fn start(self: *Thread, entry: Entry, context: ?*anyopaque) Error!void {
        if (!available) return error.UnsupportedPlatform;
        if (self.handle != null) return error.AlreadyStarted;
        self.entry = entry;
        self.context = context;
        if (builtin.os.tag == .windows) {
            // STACK_SIZE_PARAM_IS_A_RESERVATION; commit grows through OS faults.
            self.handle = Win.CreateThread(null, stack_bytes, &windowsEntry, self, 0x10000, null) orelse return error.ThreadCreationFailed;
        } else if (is_sb0) {
            const params: sb0.ThreadParams = .{
                .entry = @intFromPtr(&sb0Entry),
                .arg = @intFromPtr(self),
                .stack_size = @max(stack_bytes, sb0.min_thread_stack),
            };
            self.handle = sb0.threadCreate(&params) orelse return error.ThreadCreationFailed;
        } else if (posix_threads) {
            try self.startPosix();
        } else if (builtin.os.tag == .linux) {
            self.handle = std.Thread.spawn(.{ .stack_size = stack_bytes }, run, .{self}) catch return error.ThreadCreationFailed;
        }
    }
    /// pthread_create on a stack this control block maps: reserved pages
    /// (committed as touched), the lowest `guard_bytes` inaccessible. libc
    /// places its thread descriptor and static TLS at the stack's top.
    fn startPosix(self: *Thread) Error!void {
        if (comptime !posix_threads) unreachable;
        const mapping = std.posix.mmap(null, guard_bytes + stack_bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch
            return error.ThreadCreationFailed;
        errdefer std.posix.munmap(mapping);
        if (std.c.mprotect(@ptrCast(mapping.ptr), guard_bytes, .{}) != 0) return error.ThreadCreationFailed;
        var attr: std.c.pthread_attr_t = undefined;
        if (std.c.pthread_attr_init(&attr) != .SUCCESS) return error.ThreadCreationFailed;
        defer _ = std.c.pthread_attr_destroy(&attr);
        if (std.c.pthread_attr_setstack(&attr, @ptrCast(mapping.ptr + guard_bytes), stack_bytes) != .SUCCESS) return error.ThreadCreationFailed;
        var thread: std.c.pthread_t = undefined;
        if (std.c.pthread_create(&thread, &attr, &posixEntry, self) != .SUCCESS) return error.ThreadCreationFailed;
        self.handle = thread;
        self.stack = mapping;
    }
    /// A failed native wait retains ownership. Never close a live thread handle.
    pub fn join(self: *Thread) Error!void {
        if (self.handle) |handle| {
            if (builtin.os.tag == .windows) {
                if (Win.WaitForSingleObject(handle, 0xffffffff) != 0) return error.ThreadJoinFailed;
                if (Win.CloseHandle(handle) == 0) return error.ThreadJoinFailed;
            } else if (is_sb0) {
                if (!sb0.threadJoin(handle)) return error.ThreadJoinFailed;
            } else if (posix_threads) {
                if (std.c.pthread_join(handle, null) != .SUCCESS) return error.ThreadJoinFailed;
                // The thread has ended: its stack is ours again.
                if (self.stack) |mapping| std.posix.munmap(mapping);
                self.stack = null;
            } else if (builtin.os.tag == .linux) handle.join();
            self.handle = null;
        }
    }
};

/// macOS waits: a fixed table of pthread mutex/condition-variable buckets,
/// chosen by the word's address. A waiter announces itself in `waiters`,
/// then checks the word under the bucket's mutex and sleeps on its
/// condition variable; a waker changes the word first, then broadcasts to
/// the bucket only when it has waiters. Both sides touch `waiters` with
/// sequentially consistent read-modify-writes, so either the waker sees the
/// waiter (and its broadcast, taken under the mutex, reaches the sleeper) or
/// the waiter sees the changed word. Unrelated words sharing a bucket only
/// cause spurious wakeups, which every caller tolerates. Static storage with
/// the POSIX static initializers: nothing to set up or free.
const Park = struct {
    const Bucket = struct {
        mutex: std.c.pthread_mutex_t = .{},
        cond: std.c.pthread_cond_t = .{},
        waiters: std.atomic.Value(u32) = .init(0),
    };
    const bucket_count = 64;
    var buckets: [bucket_count]Bucket = @splat(.{});
    /// Public API of <pthread.h> on every macOS release (a relative timeout,
    /// so a wall-clock step cannot stretch the wait).
    extern "c" fn pthread_cond_timedwait_relative_np(cond: *std.c.pthread_cond_t, mutex: *std.c.pthread_mutex_t, relative: *const std.c.timespec) c_int;

    fn of(word: *const anyopaque) *Bucket {
        const address = @intFromPtr(word);
        return &buckets[((address >> 2) ^ (address >> 8) ^ (address >> 14)) % bucket_count];
    }
    fn wait(word: *const std.atomic.Value(u32), expected: u32, timeout_ms: u32) void {
        const bucket = of(word);
        _ = bucket.waiters.fetchAdd(1, .seq_cst);
        defer _ = bucket.waiters.fetchSub(1, .seq_cst);
        _ = std.c.pthread_mutex_lock(&bucket.mutex);
        defer _ = std.c.pthread_mutex_unlock(&bucket.mutex);
        if (word.load(.seq_cst) != expected) return;
        const relative: std.c.timespec = .{ .sec = @intCast(timeout_ms / 1000), .nsec = @intCast((timeout_ms % 1000) * 1000000) };
        _ = pthread_cond_timedwait_relative_np(&bucket.cond, &bucket.mutex, &relative);
    }
    fn wake(word: *const std.atomic.Value(u32)) void {
        const bucket = of(word);
        if (bucket.waiters.fetchAdd(0, .seq_cst) == 0) return;
        _ = std.c.pthread_mutex_lock(&bucket.mutex);
        _ = std.c.pthread_cond_broadcast(&bucket.cond);
        _ = std.c.pthread_mutex_unlock(&bucket.mutex);
    }
};

/// Bounded relative wait; callers must re-check their predicate in a loop.
/// The compare-and-sleep operation prevents a notification before sleep from
/// being lost. Spurious wakeups, interrupts and timeouts are all permitted.
pub fn waitForChange(word: *const std.atomic.Value(u32), expected: u32, timeout_ms: u32) void {
    if (word.load(.acquire) != expected or timeout_ms == 0) return;
    if (builtin.os.tag == .windows) {
        const timeout = -@as(i64, timeout_ms) * 10000;
        _ = Win.RtlWaitOnAddress(word, &expected, @sizeOf(u32), &timeout);
    } else if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const timeout: linux.timespec = .{ .sec = @intCast(timeout_ms / 1000), .nsec = @intCast((timeout_ms % 1000) * 1000000) };
        _ = linux.futex_4arg(word, .{ .cmd = .WAIT, .private = true }, expected, &timeout);
    } else if (builtin.os.tag == .macos) {
        Park.wait(word, expected, timeout_ms);
    } else if (is_sb0) {
        sb0Park(word, expected, timeout_ms);
    } else std.atomic.spinLoopHint();
}

/// SB0 park (sys.backoff): a few yields, then sleeps of 50 us doubling to
/// 1 ms until the word changes or the timeout passes.
fn sb0Park(word: *const std.atomic.Value(u32), expected: u32, timeout_ms: u32) void {
    const deadline = sb0.ticks() +| sb0.ticksFromMs(timeout_ms);
    var step: u64 = 0;
    while (word.load(.acquire) == expected) {
        if (!sb0.backoff(&step, deadline)) return;
    }
}

pub fn wakeAll(word: *const std.atomic.Value(u32)) void {
    if (builtin.os.tag == .windows) Win.RtlWakeAddressAll(word)
    else if (builtin.os.tag == .linux) {
        _ = std.os.linux.futex_3arg(word, .{ .cmd = .WAKE, .private = true }, 0x7fffffff);
    } else if (builtin.os.tag == .macos) Park.wake(word);
    // SB0: parked waiters re-check their word within one backoff step.
}

/// Wake at most one thread waiting on `word` (macOS parks: all of them).
pub fn wakeOne(word: *const std.atomic.Value(u32)) void {
    if (builtin.os.tag == .windows) Win.RtlWakeAddressSingle(word)
    else if (builtin.os.tag == .linux) {
        _ = std.os.linux.futex_3arg(word, .{ .cmd = .WAKE, .private = true }, 1);
    } else if (builtin.os.tag == .macos) Park.wake(word);
    // SB0: parked waiters re-check their word within one backoff step.
}

/// Sleep the calling thread for about `us` microseconds (at least one
/// scheduler tick on Windows, which rounds up to whole milliseconds).
/// Interrupted sleeps resume. SB0 parks on the kernel timer.
pub fn sleepMicroseconds(us: u64) void {
    if (us == 0) return;
    if (builtin.os.tag == .windows) {
        Win.Sleep(@intCast(@min((us + 999) / 1000, 0xfffffffe)));
    } else if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var request: linux.timespec = .{ .sec = @intCast(us / 1000000), .nsec = @intCast((us % 1000000) * 1000) };
        var remaining: linux.timespec = undefined;
        while (linux.errno(linux.nanosleep(&request, &remaining)) == .INTR) request = remaining;
    } else if (builtin.os.tag == .macos) {
        var request: std.c.timespec = .{ .sec = @intCast(us / 1000000), .nsec = @intCast((us % 1000000) * 1000) };
        var remaining: std.c.timespec = undefined;
        while (std.c.nanosleep(&request, &remaining) != 0) request = remaining;
    } else if (is_sb0) {
        const freq = sb0.timerFrequency();
        if (freq == 0) return sb0.yield();
        const whole = us / 1000000;
        const delta = whole *| freq +| (us % 1000000) * freq / 1000000;
        const deadline = sb0.ticks() +| @max(delta, 1);
        while (sb0.ticks() < deadline) sb0.sleepUntil(deadline);
    }
}

/// Offer the rest of this time slice to another runnable thread.
pub fn yieldProcessor() void {
    if (builtin.os.tag == .windows) {
        _ = Win.SwitchToThread();
    } else if (builtin.os.tag == .linux) {
        _ = std.os.linux.sched_yield();
    } else if (builtin.os.tag == .macos) {
        _ = std.c.sched_yield();
    } else if (is_sb0) {
        sb0.yield();
    } else std.atomic.spinLoopHint();
}

/// Publication epoch. Read the epoch, check the predicate, then wait using that
/// epoch. Publish data before notify; the predicate itself still needs ownership
/// or atomic access. Counter wrap does not replace a predicate check.
pub const Signal = struct {
    epoch: std.atomic.Value(u32) = .init(0),
    pub fn notify(self: *Signal) void { _ = self.epoch.fetchAdd(1, .release); wakeAll(&self.epoch); }
    pub fn wait(self: *Signal, expected: u32, timeout_ms: u32) void { waitForChange(&self.epoch, expected, timeout_ms); }
};

/// Non-recursive mutex. Linux states: 0 free, 1 held without known waiters,
/// 2 contended. All contended acquisitions preserve state 2 until unlock.
pub const Mutex = struct {
    native: if (builtin.os.tag == .windows) usize else std.atomic.Value(u32) = if (builtin.os.tag == .windows) 0 else .init(0),
    pub fn tryLock(self: *Mutex) bool {
        if (builtin.os.tag == .windows) return Win.RtlTryAcquireSRWLockExclusive(&self.native) != 0;
        return self.native.cmpxchgStrong(0, 1, .acquire, .monotonic) == null;
    }
    pub fn lock(self: *Mutex) void {
        if (builtin.os.tag == .windows) { Win.RtlAcquireSRWLockExclusive(&self.native); return; }
        if (self.native.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) return;
        // Short critical sections usually end within a brief spin, sparing
        // both this thread's sleep and the holder's wake syscall. Taking
        // state 1 here is safe: a sleeper woken later re-marks state 2.
        var spins: u32 = 0;
        while (spins < mutex_spins) : (spins += 1) {
            std.atomic.spinLoopHint();
            if (self.native.load(.monotonic) == 0 and self.native.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) return;
        }
        while (self.native.swap(2, .acquire) != 0) waitForChange(&self.native, 2, 1000);
    }
    pub fn unlock(self: *Mutex) void {
        if (builtin.os.tag == .windows) { Win.RtlReleaseSRWLockExclusive(&self.native); return; }
        // One waiter: it takes the lock in state 2, so its own unlock wakes
        // the next. Waking every waiter made each unlock a thundering herd.
        if (self.native.swap(0, .release) == 2) wakeOne(&self.native);
    }
    const mutex_spins: u32 = if (spin_before_sleep) 256 else 0;
};

/// A mutex whose holder can say that it will keep it for long (`pause`).
/// A thread in `lockUnlessPaused` then gives up instead of sleeping, also
/// when it was asleep already, and can do other work. States as Mutex on
/// Linux, on every platform (a wait on two words is not portable).
pub const PausableMutex = struct {
    state: std.atomic.Value(u32) = .init(0),
    paused: std.atomic.Value(bool) = .init(false),

    pub fn tryLock(self: *PausableMutex) bool {
        return self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null;
    }
    fn lockSpinning(self: *PausableMutex) bool {
        if (self.tryLock()) return true;
        var spins: u32 = 0;
        while (spins < Mutex.mutex_spins) : (spins += 1) {
            std.atomic.spinLoopHint();
            if (self.state.load(.monotonic) == 0 and self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) return true;
        }
        return false;
    }
    pub fn lock(self: *PausableMutex) void {
        if (self.lockSpinning()) return;
        while (self.state.swap(2, .acquire) != 0) waitForChange(&self.state, 2, 1000);
    }
    /// False: the holder is paused and the mutex was not taken.
    pub fn lockUnlessPaused(self: *PausableMutex) bool {
        if (self.lockSpinning()) return true;
        while (self.state.swap(2, .acquire) != 0) {
            if (self.paused.load(.acquire)) return false;
            // `pause` does not change `state`: its wake can come between
            // the test above and the sleep, so the sleep is short.
            waitForChange(&self.state, 2, 20);
        }
        return true;
    }
    pub fn unlock(self: *PausableMutex) void {
        if (self.state.swap(0, .release) == 2) wakeOne(&self.state);
    }
    /// The holder only. `proceed` before it unlocks.
    pub fn pause(self: *PausableMutex) void {
        self.paused.store(true, .release);
        wakeAll(&self.state);
    }
    pub fn proceed(self: *PausableMutex) void {
        self.paused.store(false, .release);
    }
};

/// Caller-owned reader/writer gate. Linux writer intent prevents a stream of
/// new readers from indefinitely bypassing a queued writer. Windows uses SRW.
/// No recursive acquisition, upgrades, movable live state or heap allocation.
pub const RwLock=struct {
    native:usize=0,
    state:std.atomic.Value(u32)=.init(0),
    writers:std.atomic.Value(u32)=.init(0),
    /// Linux: readers parked in lockRead (for yieldWrite).
    readers_waiting:std.atomic.Value(u32)=.init(0),
    signal:Signal=.{},
    const exclusive:u32=0x80000000;

    /// Cooperative yield for a long exclusive holder (RB-12): when readers
    /// are queued, release the write lock, let them in, then take it back.
    /// The caller must keep every other writer out meanwhile (it holds a
    /// separate mutex that writers take before this lock), and must be at a
    /// point where the protected data is consistent for readers. Returns
    /// whether the lock was released. Windows SRW locks expose no waiter
    /// count: the lock is released and retaken around one scheduler yield.
    pub fn yieldWrite(self:*RwLock) bool {
        if(builtin.os.tag==.windows) {
            Win.RtlReleaseSRWLockExclusive(&self.native);
            _=Win.SwitchToThread();
            Win.RtlAcquireSRWLockExclusive(&self.native);
            return true;
        }
        if(self.readers_waiting.load(.seq_cst)==0) return false;
        self.unlockWrite();
        // Queued readers decrement readers_waiting once they hold the lock.
        // Bounded: a reader that never runs cannot stall the writer.
        var spins:usize=0;
        while(self.readers_waiting.load(.seq_cst)!=0 and spins<4096) : (spins+=1) {
            if(spins%64==63) yieldProcessor() else std.atomic.spinLoopHint();
        }
        self.lockWrite();
        return true;
    }
    pub fn tryLockRead(self:*RwLock) bool {
        if(builtin.os.tag==.windows) return Win.RtlTryAcquireSRWLockShared(&self.native)!=0;
        if(self.writers.load(.acquire)!=0) return false;
        const current=self.state.load(.monotonic);
        if(current>=exclusive-1) return false;
        return self.state.cmpxchgStrong(current,current+1,.acquire,.monotonic)==null;
    }
    pub fn lockRead(self:*RwLock) void {
        if(builtin.os.tag==.windows) {Win.RtlAcquireSRWLockShared(&self.native);return;}
        if(self.tryLockRead()) return;
        _=self.readers_waiting.fetchAdd(1,.seq_cst);
        defer _=self.readers_waiting.fetchSub(1,.seq_cst);
        while(true) {
            const epoch=self.signal.epoch.load(.acquire);
            if(self.tryLockRead()) return;
            if(self.writers.load(.acquire)==0 and self.state.load(.acquire)<exclusive-1) continue;
            self.signal.wait(epoch,100);
        }
    }
    pub fn unlockRead(self:*RwLock) void {
        if(builtin.os.tag==.windows) {Win.RtlReleaseSRWLockShared(&self.native);return;}
        const previous=self.state.fetchSub(1,.seq_cst);
        if(previous==0 or previous>=exclusive) @panic("invalid shared lock ownership");
        // With sequentially consistent intent and state operations, either this
        // sees an announced writer or that writer checks state after the release.
        if(previous==1 and self.writers.load(.seq_cst)!=0) self.signal.notify();
    }
    pub fn tryLockWrite(self:*RwLock) bool {
        if(builtin.os.tag==.windows) return Win.RtlTryAcquireSRWLockExclusive(&self.native)!=0;
        if(self.writers.load(.acquire)!=0) return false;
        return self.state.cmpxchgStrong(0,exclusive,.acquire,.monotonic)==null;
    }
    pub fn lockWrite(self:*RwLock) void {
        if(builtin.os.tag==.windows) {Win.RtlAcquireSRWLockExclusive(&self.native);return;}
        if(self.writers.fetchAdd(1,.seq_cst)==std.math.maxInt(u32)) @panic("writer count overflow");
        while(true) {
            const epoch=self.signal.epoch.load(.acquire);
            if(self.state.cmpxchgStrong(0,exclusive,.seq_cst,.seq_cst)==null) {
                _=self.writers.fetchSub(1,.release);return;
            }
            self.signal.wait(epoch,100);
        }
    }
    pub fn unlockWrite(self:*RwLock) void {
        if(builtin.os.tag==.windows) {Win.RtlReleaseSRWLockExclusive(&self.native);return;}
        if(self.state.swap(0,.release)!=exclusive) @panic("invalid exclusive lock ownership");
        self.signal.notify();
    }
};

/// One writer per slot, with room for a 128-byte coherency line (including
/// Apple Silicon). Distinct workers never modify the same cache line.
const WorkerFlag = struct {
    value: std.atomic.Value(u32) align(128) = .init(0),
};

/// Distributed reader indicators for a fixed set of caller-owned workers.
/// Each live reader has a unique slot; only its owner may acquire/release it.
/// No recursion, upgrades, moving live state or heap allocation. Writers are
/// serialized internally and announce intent before draining the reader slots.
///
/// Ordinary reads modify only their own slot, never a shared reader counter.
/// The entry store and writer-intent/slot checks are sequentially consistent:
/// a reader that sees no writer after publishing its slot cannot be missed by
/// that writer's drain. An acquire/release-only store-buffering handshake would
/// allow both sides to miss each other on weakly ordered machines.
/// Spins before a ReaderSlotGate waiter sleeps (a few microseconds).
// Spinning before a sleep is measured on Linux only. On macOS (3-CPU CI
// machines, more reactors than CPUs) a spinner kept a just-woken thread off
// its CPU for a scheduler quantum: lock waiters resumed after 5-33 ms.
const spin_before_sleep = builtin.os.tag == .linux;
const gate_spins: u32 = if (spin_before_sleep) 2048 else 0;

/// A reader's slot, on a cache line of its own.
const ReaderFlag = struct {
    /// Odd while the slot's reader is in. Each entry and exit adds one, so a
    /// writer can tell one long read from a stream of short ones, and what a
    /// reader declared (below) from what a later one did not: 64 bits never
    /// come round to a value they had before.
    value: std.atomic.Value(u64) align(128) = .init(0),
    /// What the reader with ticket `declared` reads (ReaderSlotGate.declare).
    /// Only a reader that has been in for long writes these.
    declared: std.atomic.Value(u64) = .init(0),
    reads: std.atomic.Value(u64) = .init(0),
};

pub fn ReaderSlotGate(comptime capacity: usize) type {
    if (capacity == 0) @compileError("reader slot gate needs at least one slot");
    return struct {
        const Self = @This();
        /// Parts of the guarded data, one bit each. A writer that changes
        /// only the parts of a scope passes the readers that declared others.
        pub const Scope = u64;
        /// The whole of it: every reader has to be out.
        pub const everything: Scope = ~@as(Scope, 0);
        slots: [capacity]ReaderFlag = @splat(.{}),
        reader_count: usize = capacity,
        writers: std.atomic.Value(u32) align(128) = .init(0),
        writer_mutex: Mutex = .{},
        readers_waiting: std.atomic.Value(u32) = .init(0),
        signal: Signal = .{},

        /// Initialize before any owner starts. Unused slots need not be scanned.
        pub fn init(reader_count: usize) Self {
            std.debug.assert(reader_count != 0 and reader_count <= capacity);
            return .{ .reader_count = reader_count };
        }

        pub fn tryLockRead(self: *Self, slot: usize) bool {
            std.debug.assert(slot < self.reader_count);
            const indicator = &self.slots[slot].value;
            const ticket = indicator.load(.monotonic);
            std.debug.assert(ticket & 1 == 0);
            if (self.writers.load(.seq_cst) != 0) return false;
            indicator.store(ticket +% 1, .seq_cst);
            if (self.writers.load(.seq_cst) == 0) return true;
            self.unlockRead(slot);
            return false;
        }

        pub fn lockRead(self: *Self, slot: usize) void {
            if (self.tryLockRead(slot)) return;
            // Writer sections are short (one statement under the gate): a
            // reader that spins through one usually enters without the
            // sleep and wake, which cost more than the section itself.
            var spins: u32 = 0;
            while (spins < gate_spins) : (spins += 1) {
                std.atomic.spinLoopHint();
                if (self.writers.load(.monotonic) == 0 and self.tryLockRead(slot)) return;
            }
            _ = self.readers_waiting.fetchAdd(1, .seq_cst);
            defer _ = self.readers_waiting.fetchSub(1, .seq_cst);
            while (true) {
                const epoch = self.signal.epoch.load(.acquire);
                if (self.tryLockRead(slot)) return;
                self.signal.wait(epoch, 100);
            }
        }

        pub fn unlockRead(self: *Self, slot: usize) void {
            std.debug.assert(slot < self.reader_count);
            const indicator = &self.slots[slot].value;
            const ticket = indicator.load(.monotonic);
            std.debug.assert(ticket & 1 == 1);
            indicator.store(ticket +% 1, .seq_cst);
            // SC pairs the clear/check with the writer's intent/scan. Either
            // the writer observes this release, or this owner wakes its drain.
            // In the usual reader-only case there is no epoch RMW or OS wake.
            if (self.writers.load(.seq_cst) != 0) self.signal.notify();
        }

        /// A reader that is in and turned out to be long says which parts it
        /// reads: from here to its unlockRead it touches guarded data of no
        /// other part, so writers of the others pass it (`passed`). It may
        /// repeat the same parts, never add to them: a writer may be at work
        /// already. Costs readers that never call it nothing.
        pub fn declare(self: *Self, slot: usize, reads: Scope) void {
            std.debug.assert(slot < self.reader_count);
            const flag = &self.slots[slot];
            const ticket = flag.value.load(.monotonic);
            std.debug.assert(ticket & 1 == 1);
            if (flag.declared.load(.monotonic) == ticket) return;
            flag.reads.store(reads, .monotonic);
            // SC as in unlockRead: a waiting writer sees the declaration, or
            // this owner sees the writer and wakes it. The release half
            // orders `reads` before it.
            flag.declared.store(ticket, .seq_cst);
            if (self.writers.load(.seq_cst) != 0) self.signal.notify();
        }

        /// Whether no reader that is in can be reading a part of `scope`.
        /// It stays so only while a writer is announced (the gate is shut):
        /// no reader enters then, and one that declared never widens.
        pub fn passed(self: *const Self, scope: Scope) bool {
            for (self.slots[0..self.reader_count]) |*slot| {
                const ticket = slot.value.load(.seq_cst);
                if (ticket & 1 != 0 and !clearOf(slot, ticket, scope)) return false;
            }
            return true;
        }

        fn clearOf(slot: *const ReaderFlag, ticket: u64, scope: Scope) bool {
            if (scope == everything) return false;
            // A declaration of an earlier entry names an earlier ticket.
            if (slot.declared.load(.seq_cst) != ticket) return false;
            return slot.reads.load(.monotonic) & scope == 0;
        }

        pub fn tryLockWrite(self: *Self) bool {
            return self.tryLockWriteFor(everything);
        }

        /// lockWrite for a writer of `scope` only (see `passed`), without
        /// waiting. The gate is shut to new readers either way.
        pub fn tryLockWriteFor(self: *Self, scope: Scope) bool {
            if (!self.writer_mutex.tryLock()) return false;
            if (self.writers.cmpxchgStrong(0, 1, .seq_cst, .seq_cst) != null) {
                self.writer_mutex.unlock();
                return false;
            }
            if (self.passed(scope)) return true;
            self.unlockWrite();
            return false;
        }

        pub fn lockWrite(self: *Self) void {
            self.lockWriteFor(everything);
        }

        pub fn lockWriteFor(self: *Self, scope: Scope) void {
            if (self.writers.fetchAdd(1, .seq_cst) == std.math.maxInt(u32)) @panic("writer count overflow");
            self.writer_mutex.lock();
            // Readers in flight usually finish within a brief spin; while
            // this writer waits, new readers queue behind it, so a shorter
            // wait helps both sides.
            self.awaitPassed(scope);
        }

        /// The owner of the shut gate waits until the readers of `scope` are
        /// out too (a writer that finds it changes more than it first said).
        pub fn awaitPassed(self: *Self, scope: Scope) void {
            var spins: u32 = 0;
            while (spins < gate_spins) : (spins += 1) {
                if (self.passed(scope)) return;
                std.atomic.spinLoopHint();
            }
            while (true) {
                const epoch = self.signal.epoch.load(.acquire);
                if (self.passed(scope)) return;
                self.signal.wait(epoch, 100);
            }
        }

        /// lockWrite that gives up at `deadline` (by `clock`) and lets the
        /// readers in again: one long read must not hold back every new one
        /// for as long as it lasts. Then `holders` and `awaitHolders` tell
        /// when the readers that outlasted it have left.
        pub fn lockWriteUntil(self: *Self, clock: *const fn () i64, deadline: i64) bool {
            return self.lockWriteUntilFor(clock, deadline, everything);
        }

        pub fn lockWriteUntilFor(self: *Self, clock: *const fn () i64, deadline: i64, scope: Scope) bool {
            if (self.writers.fetchAdd(1, .seq_cst) == std.math.maxInt(u32)) @panic("writer count overflow");
            self.writer_mutex.lock();
            var spins: u32 = 0;
            while (spins < gate_spins) : (spins += 1) {
                if (self.passed(scope)) return true;
                std.atomic.spinLoopHint();
            }
            while (true) {
                const epoch = self.signal.epoch.load(.acquire);
                if (self.passed(scope)) return true;
                const left = deadline -| clock();
                if (left <= 0) break;
                self.signal.wait(epoch, @intCast(@min(@divTrunc(left, 1000000) + 1, 100)));
            }
            self.unlockWrite();
            return false;
        }

        /// The slots with a reader in, each with its ticket.
        pub const Holders = [capacity]u64;
        pub fn holders(self: *const Self) Holders {
            return self.holdersOf(everything);
        }
        /// Those of them that a writer of `scope` has to wait for.
        pub fn holdersOf(self: *const Self, scope: Scope) Holders {
            var tickets: Holders = @splat(0);
            for (self.slots[0..self.reader_count], tickets[0..self.reader_count]) |*slot, *ticket| {
                const now = slot.value.load(.acquire);
                if (now & 1 != 0 and !clearOf(slot, now, scope)) ticket.* = now;
            }
            return tickets;
        }
        /// True once each of `tickets`' readers has left; false after about
        /// `turns` ms. No writer is announced meanwhile, so nobody signals a
        /// departure and this looks every millisecond (the reads it waits
        /// for are long).
        pub fn awaitHolders(self: *Self, tickets: *const Holders, turns: u32) bool {
            return self.awaitHoldersOf(tickets, turns, everything);
        }

        /// ... or has declared that it reads nothing of `scope`.
        pub fn awaitHoldersOf(self: *Self, tickets: *const Holders, turns: u32, scope: Scope) bool {
            var turn: u32 = 0;
            while (true) : (turn += 1) {
                const epoch = self.signal.epoch.load(.acquire);
                const left = for (self.slots[0..self.reader_count], tickets[0..self.reader_count]) |*slot, ticket| {
                    if (ticket != 0 and slot.value.load(.acquire) == ticket and !clearOf(slot, ticket, scope)) break true;
                } else false;
                if (!left) return true;
                if (turn >= turns) return false;
                self.signal.wait(epoch, 1);
            }
        }

        pub fn unlockWrite(self: *Self) void {
            if (self.writers.fetchSub(1, .seq_cst) == 0) @panic("invalid exclusive slot gate ownership");
            self.writer_mutex.unlock();
            // Only readers parked in lockRead wait on the signal here (other
            // writers queue on writer_mutex). SC: a reader counts itself in
            // readers_waiting before it sees `writers` nonzero, so after the
            // decrement above this load sees it. No reader: no epoch RMW and
            // no futex wake for each exclusive section.
            if (self.readers_waiting.load(.seq_cst) != 0) self.signal.notify();
        }

        /// Same cooperative contract as RwLock.yieldWrite: the caller keeps
        /// other writers out using a separate mutex and publishes consistent
        /// data before yielding. Slow/unrunnable readers cannot stall it.
        pub fn yieldWrite(self: *Self) bool {
            if (!self.openForReaders()) return false;
            self.lockWrite();
            return true;
        }

        /// The first half of yieldWrite: true when the gate was opened. The
        /// caller has to take it again (lockWrite or lockWriteUntil).
        pub fn openForReaders(self: *Self) bool {
            if (self.readers_waiting.load(.seq_cst) == 0) return false;
            self.unlockWrite();
            var spins: usize = 0;
            while (self.readers_waiting.load(.seq_cst) != 0 and spins < 4096) : (spins += 1) {
                if (spins % 64 == 63) yieldProcessor() else std.atomic.spinLoopHint();
            }
            return true;
        }
    };
}

/// Per-worker execution indicators for cold-path scheduling observations.
/// Only the owning worker enters/leaves its unique slot (no nesting). Counting
/// scans the slots, so the hot path has no shared RMW. The count is a scheduling
/// hint, not a linearizable snapshot or an exclusion/reclamation primitive;
/// workers can arrive/leave during the scan, just as after a shared count load.
pub fn WorkerActivity(comptime capacity: usize) type {
    if (capacity == 0) @compileError("worker activity needs at least one slot");
    return struct {
        const Self = @This();
        slots: [capacity]WorkerFlag = @splat(.{}),
        worker_count: usize = capacity,

        pub fn init(worker_count: usize) Self {
            std.debug.assert(worker_count != 0 and worker_count <= capacity);
            return .{ .worker_count = worker_count };
        }
        pub fn enter(self: *Self, slot: usize) void {
            std.debug.assert(slot < self.worker_count);
            std.debug.assert(self.slots[slot].value.load(.monotonic) == 0);
            self.slots[slot].value.store(1, .release);
        }
        pub fn leave(self: *Self, slot: usize) void {
            std.debug.assert(slot < self.worker_count);
            std.debug.assert(self.slots[slot].value.load(.monotonic) == 1);
            self.slots[slot].value.store(0, .release);
        }
        pub fn count(self: *const Self) u32 {
            var running: u32 = 0;
            for (self.slots[0..self.worker_count]) |*slot| running += slot.value.load(.acquire);
            return running;
        }
        pub fn countOpaque(raw: *const anyopaque) u32 {
            const self: *const Self = @ptrCast(@alignCast(raw));
            return self.count();
        }
    };
}
