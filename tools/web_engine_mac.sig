//! What web_engine.sig takes from the system, on a Mac.
//!
//! The process puts itself into a sandbox that allows nothing before it reads
//! a byte from anybody, and does not run without it. What it can still do:
//!   - read, write and map what it was given: the two lines to the app (3, 4),
//!     the socket over which memory of a camera comes (5), the memory of its
//!     pictures (6) and the font files, to read;
//!   - take memory, make threads, look at the clock, get random numbers, and
//!     end itself;
//!   - ask the kernel what it tells every program, such as its own name or
//!     which version of the system runs, as far as no rule is asked for it.
//! It can open no file, no connection and no device, reach no service of the
//! system (so no window, clipboard, keychain or sound), start no program, and
//! send no signal to another one. It can use up the processor; its memory is
//! watched by the app (src/web/client_mac.sig).
const std = @import("std");
const wire = @import("web_wire");
const c = std.c;

const Time = extern struct { parts: [9]c_int, ahead: c_long, zone: ?[*:0]const u8 };
extern "c" fn tzset() void;
extern "c" fn localtime_r(*const c_long, *Time) ?*Time;
extern "c" fn sandbox_init(profile: [*:0]const u8, flags: u64, why: *?[*:0]u8) c_int;
extern "c" fn sandbox_check(pid: c_int, operation: ?[*:0]const u8, kind: c_int, ...) c_int;

/// Memory of a camera arrives as an open file that was made by the app under
/// a name that is gone; mapping it asks for this right. Names of other
/// programs do not begin so, and none of ours can still be opened.
const profile =
    \\(version 1)
    \\(deny default)
    \\(allow ipc-posix-shm-read-data (ipc-posix-name-regex #"^/?sbai\."))
;
/// Both halves of the pictures (`half` in client.sig).
pub const shared = 80 << 20;
pub const gifts = 5;
pub var in: wire.Handle = undefined;
pub var out: wire.Handle = undefined;
pub var pixels: [*]u8 = undefined;

pub fn quit(code: u32) noreturn {
    c._exit(@intCast(code));
}
/// What has to be there before the sandbox, then the sandbox.
pub fn begin() void {
    in = wire.mac.handleOf(3);
    out = wire.mac.handleOf(4);
    pixels = wire.view(wire.mac.handleOf(6), shared, true) orelse quit(2);
    // These read files at their first use. (The app names the zone, so it is
    // not looked for again.)
    tzset();
    _ = offset(0);
    _ = random();

    var why: ?[*:0]u8 = null;
    if (sandbox_init(profile, 0, &why) != 0) quit(6);
    // It is there, and it holds.
    if (sandbox_check(c.getpid(), null, 0) <= 0) quit(6);
    if (c.open("/", .{}) >= 0) quit(6);
    // No file grows, no other process, no picture of its memory when it fails.
    const none = c.rlimit{ .cur = 0, .max = 0 };
    const few = c.rlimit{ .cur = 128, .max = 128 };
    if (c.setrlimit(.CORE, &none) != 0 or c.setrlimit(.FSIZE, &none) != 0 or c.setrlimit(.NPROC, &none) != 0 or c.setrlimit(.NOFILE, &few) != 0) quit(6);
}

fn clock(which: c.clockid_t) f64 {
    var t: c.timespec = undefined;
    if (c.clock_gettime(which, &t) != 0) quit(4);
    return @as(f64, @floatFromInt(t.sec)) * 1000 + @as(f64, @floatFromInt(t.nsec)) / 1e6;
}
/// Milliseconds since some moment; also while the Mac sleeps, as on Windows.
pub fn now() f64 {
    return clock(.MONOTONIC_RAW);
}
/// Since 1970.
pub fn wall() f64 {
    return @floor(clock(.REALTIME));
}
pub fn random() u64 {
    var b: [8]u8 = undefined;
    c.arc4random_buf(&b, 8);
    return @bitCast(b);
}
/// Minutes that the clock on the wall is ahead at a moment.
pub fn offset(ms: f64) i32 {
    const at: c_long = @intFromFloat(@floor(std.math.clamp(ms, -8.64e15, 8.64e15) / 1000));
    var t: Time = undefined;
    if (localtime_r(&at, &t) == null) return 0;
    return @intCast(@divTrunc(t.ahead, 60));
}
