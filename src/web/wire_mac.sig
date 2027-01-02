//! What wire.sig takes from Windows, on a Mac: the same names with the same
//! meaning, as far as the queues, the engine and its app need it.
//!
//! A handle is the number of an open file, never 0, or one of the objects
//! below, which lie in pages of their own and so at far higher addresses.
const std = @import("std");
const c = std.c;
pub const Handle = *anyopaque;

const page = 16 << 10;
extern "c" fn pthread_cond_timedwait_relative_np(*c.pthread_cond_t, *c.pthread_mutex_t, *const c.timespec) c_int;

pub fn handleOf(fd: c_int) Handle {
    return @ptrFromInt(@as(usize, @intCast(fd)));
}
/// The open file that a handle is; null: it is an object.
pub fn fileOf(h: Handle) ?c_int {
    return if (@intFromPtr(h) < 1 << 20) @intCast(@intFromPtr(h)) else null;
}

// ── Locks: the word itself is the lock, and 0 is an open one ────────────────

fn word(l: *?*anyopaque) *c.os_unfair_lock {
    return @ptrCast(l);
}
pub fn AcquireSRWLockExclusive(l: *?*anyopaque) void {
    c.os_unfair_lock_lock(word(l));
}
pub fn ReleaseSRWLockExclusive(l: *?*anyopaque) void {
    c.os_unfair_lock_unlock(word(l));
}
pub fn TryAcquireSRWLockExclusive(l: *?*anyopaque) u8 {
    return @intFromBool(c.os_unfair_lock_trylock(word(l)));
}

// ── Events and threads ──────────────────────────────────────────────────────

const Object = struct {
    lock: c.pthread_mutex_t = .{},
    change: c.pthread_cond_t = .{},
    /// Of a thread: it is done.
    set: bool,
    /// Stays set until somebody resets it.
    stays: bool,
    thread: ?c.pthread_t = null,
    code: ?*const fn (?*anyopaque) callconv(.c) u32 = null,
    with: ?*anyopaque = null,

    fn make(set: bool, stays: bool) ?*Object {
        const o: *Object = @ptrCast(@alignCast(map(null, page) orelse return null));
        o.* = .{ .set = set, .stays = stays };
        return o;
    }
    fn of(h: Handle) *Object {
        return @ptrCast(@alignCast(h));
    }
    fn free(o: *Object) void {
        _ = c.pthread_cond_destroy(&o.change);
        _ = c.pthread_mutex_destroy(&o.lock);
        _ = c.munmap(@ptrCast(@alignCast(o)), page);
    }
    fn raise(o: *Object) void {
        _ = c.pthread_mutex_lock(&o.lock);
        o.set = true;
        if (o.stays) _ = c.pthread_cond_broadcast(&o.change) else _ = c.pthread_cond_signal(&o.change);
        _ = c.pthread_mutex_unlock(&o.lock);
    }
};
pub fn CreateEventW(_: ?*anyopaque, stays: c_int, set: c_int, _: ?*anyopaque) ?Handle {
    return Object.make(set != 0, stays != 0);
}
pub fn SetEvent(h: Handle) c_int {
    Object.of(h).raise();
    return 1;
}
pub fn ResetEvent(h: Handle) c_int {
    const o = Object.of(h);
    _ = c.pthread_mutex_lock(&o.lock);
    o.set = false;
    _ = c.pthread_mutex_unlock(&o.lock);
    return 1;
}
/// 0: it is set, or the thread is done; 258: not after so many milliseconds.
pub fn WaitForSingleObject(h: Handle, ms: u32) u32 {
    const o = Object.of(h);
    const until = GetTickCount64() + ms;
    _ = c.pthread_mutex_lock(&o.lock);
    defer _ = c.pthread_mutex_unlock(&o.lock);
    while (!o.set) {
        if (ms == std.math.maxInt(u32)) {
            _ = c.pthread_cond_wait(&o.change, &o.lock);
            continue;
        }
        const left = until -| GetTickCount64();
        if (left == 0) return 258;
        const t = c.timespec{ .sec = @intCast(left / 1000), .nsec = @intCast((left % 1000) * 1_000_000) };
        _ = pthread_cond_timedwait_relative_np(&o.change, &o.lock, &t);
    }
    if (!o.stays) o.set = false;
    return 0;
}
fn begin(ctx: ?*anyopaque) callconv(.c) ?*anyopaque {
    const o = Object.of(ctx.?);
    _ = o.code.?(o.with);
    o.raise();
    return null;
}
pub fn CreateThread(_: ?*anyopaque, stack: usize, code: *const fn (?*anyopaque) callconv(.c) u32, with: ?*anyopaque, _: u32, _: ?*u32) ?Handle {
    const o = Object.make(false, true) orelse return null;
    o.code = code;
    o.with = with;
    var attr: c.pthread_attr_t = undefined;
    var made: c.pthread_t = undefined;
    const ok = c.pthread_attr_init(&attr) == .SUCCESS;
    defer if (ok) {
        _ = c.pthread_attr_destroy(&attr);
    };
    // Windows keeps at least as much as the program asks for its first
    // thread. Only what is used is taken.
    if (!ok or c.pthread_attr_setstacksize(&attr, @max(stack, 16 << 20)) != .SUCCESS or c.pthread_create(&made, &attr, begin, o) != .SUCCESS) {
        o.free();
        return null;
    }
    o.thread = made;
    return o;
}
pub fn CloseHandle(h: Handle) c_int {
    if (fileOf(h)) |fd| return @intFromBool(c.close(fd) == 0);
    const o = Object.of(h);
    if (o.thread) |t| {
        if (WaitForSingleObject(h, 0) != 0) {
            // It still runs and will speak to its object, which stays.
            _ = c.pthread_detach(t);
            return 1;
        }
        _ = c.pthread_join(t, null);
    }
    o.free();
    return 1;
}

// ── Pipes ───────────────────────────────────────────────────────────────────

fn again(n: isize) bool {
    return n < 0 and c.errno(n) == .INTR;
}
/// 0: it failed, or the other side closed it.
pub fn ReadFile(h: Handle, to: [*]u8, most: u32, got: *u32, _: ?*anyopaque) c_int {
    while (true) {
        const n = c.read(fileOf(h).?, to, most);
        if (again(n)) continue;
        if (n <= 0) return 0;
        got.* = @intCast(n);
        return 1;
    }
}
pub fn WriteFile(h: Handle, b: [*]const u8, len: u32, done: *u32, _: ?*anyopaque) c_int {
    while (true) {
        const n = c.write(fileOf(h).?, b, len);
        if (again(n)) continue;
        if (n <= 0) return 0;
        done.* = @intCast(n);
        return 1;
    }
}

// ── Memory ──────────────────────────────────────────────────────────────────

fn map(at: ?[*]u8, n: usize) ?[*]u8 {
    const p = c.mmap(@ptrCast(@alignCast(at)), n, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = at != null }, -1, 0);
    return if (p == c.MAP_FAILED) null else @ptrCast(p);
}
/// Pages are taken as they are first touched, so there is nothing to commit.
/// A page before the memory says how much there is.
pub fn VirtualAlloc(at: ?*anyopaque, n: usize, _: u32, _: u32) ?[*]u8 {
    if (at) |p| return @ptrCast(p);
    const all = std.mem.alignForward(usize, n, page) + page;
    const p = map(null, all) orelse return null;
    std.mem.writeInt(usize, p[0..@sizeOf(usize)], all, .little);
    return p + page;
}
/// how: 0x8000 all of it, 0x4000 only what stands in the first `n` bytes.
pub fn VirtualFree(at: ?*anyopaque, n: usize, how: u32) c_int {
    const p: [*]u8 = @ptrCast(at orelse return 0);
    if (how == 0x4000) return @intFromBool(map(p, std.mem.alignForward(usize, n, page)) != null);
    const first = p - page;
    const all = std.mem.readInt(usize, first[0..@sizeOf(usize)], .little);
    return @intFromBool(c.munmap(@ptrCast(@alignCast(first)), all) == 0);
}
/// An open file, or shared memory; null: it can not be.
pub fn view(h: Handle, size: usize, writes: bool) ?[*]u8 {
    if (size == 0) return null;
    const p = c.mmap(null, size, .{ .READ = true, .WRITE = writes }, .{ .TYPE = .SHARED }, fileOf(h) orelse return null, 0);
    return if (p == c.MAP_FAILED) null else @ptrCast(p);
}
pub fn unview(p: [*]const u8, size: usize) void {
    _ = c.munmap(@ptrCast(@alignCast(p)), size);
}

/// Milliseconds in which the Mac was awake: a page is not silent because
/// the lid was closed.
pub fn GetTickCount64() u64 {
    var t: c.timespec = undefined;
    if (c.clock_gettime(.UPTIME_RAW, &t) != 0) return 0;
    return @as(u64, @intCast(t.sec)) * 1000 + @as(u64, @intCast(t.nsec)) / 1_000_000;
}

// ── Handles for a program that runs already ─────────────────────────────────
//
// They go over a socket of their own, one in each message, and are counted:
// what the app says over the pipe is only the number.

const Head = extern struct { len: u32 = 16, level: i32 = 0xffff, kind: i32 = 1, fd: c_int = -1 }; // SOL_SOCKET, SCM_RIGHTS
/// Never waits. False: it did not go.
pub fn hand(socket: c_int, fd: c_int) bool {
    const b = [1]u8{0};
    const iov = [1]c.iovec_const{.{ .base = &b, .len = 1 }};
    const head = Head{ .fd = fd };
    const m = c.msghdr_const{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &head, .controllen = @sizeOf(Head), .flags = 0 };
    while (true) {
        const n = c.sendmsg(socket, &m, 0x80); // MSG_DONTWAIT
        if (!again(n)) return n == 1;
    }
}
/// The one with this number; those before it that nobody took are closed.
/// It was sent before its number was told, so it is here.
pub fn taken(socket: c_int, number: u64) ?Handle {
    while (n_taken < number) {
        var b: [1]u8 = undefined;
        var iov = [1]c.iovec{.{ .base = &b, .len = 1 }};
        var head = Head{};
        var m = c.msghdr{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &head, .controllen = @sizeOf(Head), .flags = 0 };
        const n = c.recvmsg(socket, &m, 0x80);
        if (again(n)) continue;
        if (n <= 0) return null;
        n_taken += 1;
        if (m.controllen < @sizeOf(Head) or head.level != 0xffff or head.kind != 1 or head.fd < 0) continue;
        if (n_taken == number and head.fd > 0) return handleOf(head.fd);
        _ = c.close(head.fd);
    }
    return null;
}
var n_taken: u64 = 0;
