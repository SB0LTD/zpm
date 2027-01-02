//! Plays the threads of a block of the card on the processor, for the tests:
//! each is a fiber of Windows (on a Mac one of our own: a stack and where it
//! stands in it) that runs until it waits for the others. A
//! kernel then runs as it is written. Threads of 32 that do not wait for the
//! same thing are an error on the card, and stop the test here.
const std = @import("std");
const teams = @import("card_teams.sig");
const kernels = @import("card_kernels.sig");

const mac = @import("builtin").os.tag == .macos;
const Fiber = *anyopaque;
extern "kernel32" fn ConvertThreadToFiber(?*anyopaque) callconv(.winapi) ?Fiber;
extern "kernel32" fn ConvertFiberToThread() callconv(.winapi) c_int;
extern "kernel32" fn CreateFiberEx(usize, usize, u32, *const fn (?*anyopaque) callconv(.winapi) void, ?*anyopaque) callconv(.winapi) ?Fiber;
extern "kernel32" fn SwitchToFiber(Fiber) callconv(.winapi) void;
extern "kernel32" fn DeleteFiber(Fiber) callconv(.winapi) void;

const count = teams.threads;
/// What takes the place of those fibers on a Mac.
const Own = if (mac) struct {
    const fiber = std.Io.fiber;
    const bytes = 1 << 20;
    /// (only what a kernel touches takes memory)
    var stacks: [count][bytes]u8 align(16) = undefined;
    var at: [count]fiber.Context = undefined;
    var caller: fiber.Context = undefined;

    fn begin() void {
        for (&stacks, &at) |*s, *c| {
            const top = @intFromPtr(s) + bytes - 64;
            // A function begins as if somebody had called it.
            c.* = if (@import("builtin").cpu.arch == .x86_64)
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
} else struct {};
const Why = union(enum) { wait, done, other: u32, tensor };
var home: Fiber = undefined;
var fibers: [count]Fiber = undefined;
var why: [count]Why = undefined;
var current: u32 = 0;
var number: [count]f32 = undefined;
var a_of: [count][4]u32 = undefined;
var b_of: [count][2]u32 = undefined;
var c_of: [count][4]f32 = undefined;
/// More than any kernel has, so that one that writes past its own is caught.
var shared: [teams.words(.queries_back_128) + 1024]u16 align(16) = undefined;
var team: teams.Team = undefined;
var group: u32 = 0;
var args: *const kernels.Args = undefined;

fn sleep(reason: Why) void {
    why[current] = reason;
    if (comptime mac) return Own.leave();
    SwitchToFiber(home);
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
pub fn tensor(a: [4]u32, b: [2]u32, c: *[4]f32) void {
    const t = current;
    a_of[t] = a;
    b_of[t] = b;
    c_of[t] = c.*;
    sleep(.tensor);
    c.* = c_of[t];
}

fn live(raw: ?*anyopaque) callconv(.winapi) void {
    liveAs(@intCast(@intFromPtr(raw)));
}
fn liveAs(t: u32) noreturn {
    while (true) {
        switch (team) {
            inline else => |k| teams.body(k, t, group, args.*, &shared),
        }
        sleep(.done);
    }
}
pub fn open() void {
    if (comptime mac) return Own.begin();
    home = ConvertThreadToFiber(null) orelse @panic("no fibers");
    for (&fibers, 0..) |*f, t| f.* = CreateFiberEx(64 << 10, 1 << 20, 0, live, @ptrFromInt(t)) orelse @panic("no fiber");
}
pub fn close() void {
    if (comptime mac) return;
    for (fibers) |f| DeleteFiber(f);
    _ = ConvertFiberToThread();
}
/// `groups` blocks from block `begins` on.
pub fn run(which: teams.Team, a: *const kernels.Args, begins: usize, groups: usize) void {
    team = which;
    args = a;
    for (begins..begins + groups) |g| {
        group = @intCast(g);
        // Not a number, in both widths: what nobody wrote is seen.
        @memset(&shared, 0x7fc1);
        while (true) {
            var ended: u32 = 0;
            for (0..count / 32) |w| ended += @intFromBool(warp(@intCast(w * 32)));
            const own = switch (team) {
                inline else => |k| teams.words(k),
            };
            for (shared[own..]) |x| if (x != 0x7fc1) @panic("a kernel wrote past its shared memory");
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
            if (mac) Own.enter(current) else SwitchToFiber(fibers[t]);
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
            .tensor => multiply(first),
        }
    }
}
/// `mma.sync` m16n8k16 for 32 threads, after the figures of the PTX manual.
fn multiply(first: u32) void {
    var x: [16][16]f32 = undefined;
    var y: [16][8]f32 = undefined;
    for (0..32) |lane| {
        const t = first + lane;
        const row = lane / 4;
        const col = (lane % 4) * 2;
        for (0..2) |i| {
            const shift: u5 = @intCast(i * 16);
            x[row][col + i] = half(a_of[t][0] >> shift);
            x[row + 8][col + i] = half(a_of[t][1] >> shift);
            x[row][col + 8 + i] = half(a_of[t][2] >> shift);
            x[row + 8][col + 8 + i] = half(a_of[t][3] >> shift);
            y[col + i][row] = half(b_of[t][0] >> shift);
            y[col + 8 + i][row] = half(b_of[t][1] >> shift);
        }
    }
    for (0..32) |lane| {
        const row = lane / 4;
        const col = (lane % 4) * 2;
        for (&c_of[first + lane], [4]usize{ row, row, row + 8, row + 8 }, [4]usize{ col, col + 1, col, col + 1 }) |*c, r, k| {
            for (0..16) |i| c.* += x[r][i] * y[i][k];
        }
    }
}
fn half(x: u32) f32 {
    return kernels.fromBrain(@truncate(x));
}
