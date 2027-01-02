//! Plays the threads of a block of the card on the processor, for the tests of
//! the teams in card_kernels.sig: each is a fiber of Windows (elsewhere one of
//! our own: a stack and where it stands in it) that runs until it waits for
//! the others. A kernel then runs as it is written. Threads of 32 that do not
//! wait for the same thing are an error on the card, and stop the test here.
//! Kernels that multiply on the card's tensor cores are not played.
const std = @import("std");
const builtin = @import("builtin");
const kernels = @import("card_kernels.sig");

const windows = builtin.os.tag == .windows;
const Fiber = *anyopaque;
extern "kernel32" fn ConvertThreadToFiber(?*anyopaque) callconv(.winapi) ?Fiber;
extern "kernel32" fn ConvertFiberToThread() callconv(.winapi) c_int;
extern "kernel32" fn CreateFiberEx(usize, usize, u32, *const fn (?*anyopaque) callconv(.winapi) void, ?*anyopaque) callconv(.winapi) ?Fiber;
extern "kernel32" fn SwitchToFiber(Fiber) callconv(.winapi) void;
extern "kernel32" fn DeleteFiber(Fiber) callconv(.winapi) void;

const count = kernels.threads;
/// What takes the place of those fibers on other systems.
const Own = if (windows) struct {} else struct {
    const fiber = std.Io.fiber;
    const bytes = 1 << 18;
    /// (only what a kernel touches takes memory)
    var stacks: [count][bytes]u8 align(16) = undefined;
    var at: [count]fiber.Context = undefined;
    var caller: fiber.Context = undefined;

    fn begin() void {
        for (&stacks, &at) |*s, *c| {
            const top = @intFromPtr(s) + bytes - 64;
            // A function begins as if somebody had called it.
            c.* = if (builtin.cpu.arch == .x86_64)
                .{ .rsp = top - 8, .rbp = 0, .rip = @intFromPtr(&first) }
            else
                .{ .sp = top, .fp = 0, .pc = @intFromPtr(&first) };
        }
    }
    fn first() callconv(.c) noreturn {
        liveAs(current);
    }
    noinline fn enter(t: u32) void {
        _ = fiber.contextSwitch(&.{ .old = &caller, .new = &at[t] });
    }
    noinline fn leave() void {
        _ = fiber.contextSwitch(&.{ .old = &at[current], .new = &caller });
    }
};
const Why = union(enum) { wait, done, other: u32 };
var home: Fiber = undefined;
var fibers: [count]Fiber = undefined;
var why: [count]Why = undefined;
var current: u32 = 0;
var number: [count]f32 = undefined;
/// More than the kernels here have, so that one that writes past its own is
/// caught.
const most_words = 4096;
var shared: [most_words + 64]f32 align(16) = undefined;
/// Not a number: what nobody wrote is seen.
const nothing: u32 = 0x7fc1_7fc1;
var team: *const fn (u32) void = undefined;
var group: u32 = 0;
var args: *const kernels.Args = undefined;

fn sleep(reason: Why) void {
    why[current] = reason;
    if (comptime windows) SwitchToFiber(home) else Own.leave();
}
pub fn wait() void {
    sleep(.wait);
}
pub fn other(x: f32, by: u32) f32 {
    const t = current;
    number[t] = x;
    sleep(.{ .other = by });
    return number[t];
}

fn live(raw: ?*anyopaque) callconv(.winapi) void {
    liveAs(@intCast(@intFromPtr(raw)));
}
fn liveAs(t: u32) noreturn {
    while (true) {
        team(t);
        sleep(.done);
    }
}
pub fn open() void {
    if (comptime !windows) return Own.begin();
    home = ConvertThreadToFiber(null) orelse @panic("no fibers");
    for (&fibers, 0..) |*f, t| f.* = CreateFiberEx(64 << 10, 1 << 20, 0, live, @ptrFromInt(t)) orelse @panic("no fiber");
}
pub fn close() void {
    if (comptime !windows) return;
    for (fibers) |f| DeleteFiber(f);
    _ = ConvertFiberToThread();
}
/// All blocks of a launch, one after the other.
pub fn run(comptime which: kernels.Team, a: *const kernels.Args) void {
    const own = comptime kernels.wordsOf(which);
    comptime std.debug.assert(own <= most_words);
    const One = struct {
        fn body(t: u32) void {
            kernels.body(which, t, group, args.*, &shared);
        }
    };
    team = &One.body;
    args = a;
    for (0..kernels.launchOf(which, a.*)) |g| {
        group = @intCast(g);
        @memset(&shared, @bitCast(nothing));
        while (true) {
            var ended: u32 = 0;
            for (0..count / 32) |w| ended += @intFromBool(warp(@intCast(w * 32)));
            for (shared[own..]) |x| if (@as(u32, @bitCast(x)) != nothing) @panic("a kernel wrote past its shared memory");
            if (ended == count / 32) break;
            if (ended != 0) @panic("some threads ended while others wait");
        }
    }
}
/// Goes on with 32 threads up to their next wait for all; true: they ended.
fn warp(first: u32) bool {
    while (true) {
        for (first..first + 32) |t| {
            current = @intCast(t);
            if (comptime windows) SwitchToFiber(fibers[t]) else Own.enter(current);
        }
        const reason = why[first];
        for (why[first..][0..32]) |r| if (!std.meta.eql(r, reason)) @panic("threads of 32 wait for different things");
        switch (reason) {
            .wait => return false,
            .done => return true,
            .other => |by| {
                const old = number;
                for (first..first + 32) |t| number[t] = old[t ^ by];
            },
        }
    }
}
