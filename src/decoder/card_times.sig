//! How long each kind of kernel takes, for people who tune them: `--times`.
//! An event is put into the card's queue before each kernel, and what lies
//! between two of them belongs to the first. That costs a few microseconds for
//! each kernel. The first card only.
const std = @import("std");
const Card = @import("card.sig").Card;

pub const Times = struct {
    const most = 8192;
    const most_names = 128;
    /// The card has nothing to do: it waits for the processor.
    pub const idle = "(waiting for the processor)";
    pub const copy = "(copies to the processor)";

    /// Passes between two reports; 0: no times are taken.
    every: usize = 0,
    passes: usize = 0,
    rows: usize = 0,
    /// Kernels that got no event because there were too many.
    lost: usize = 0,
    events: [most]?*anyopaque = @splat(null),
    /// Which name begins at each.
    marks: [most]u8 = undefined,
    count: usize = 0,
    names: [most_names][]const u8 = undefined,
    ms: [most_names]f64 = undefined,
    calls: [most_names]usize = undefined,
    known: usize = 0,

    fn numberOf(t: *Times, name: []const u8) ?u8 {
        for (t.names[0..t.known], 0..) |x, i| if (x.ptr == name.ptr or std.mem.eql(u8, x, name)) return @intCast(i);
        if (t.known == most_names) return null;
        t.names[t.known] = name;
        t.ms[t.known] = 0;
        t.calls[t.known] = 0;
        t.known += 1;
        return @intCast(t.known - 1);
    }
    /// What the card is asked for next has this name.
    pub fn mark(t: *Times, c: *const Card, name: []const u8) void {
        const d = &c.driver;
        const number = t.numberOf(name) orelse return;
        if (t.count == most) {
            t.lost += 1;
            return;
        }
        const event = &t.events[t.count];
        if (event.* == null and d.cuEventCreate(event, 0) != 0) {
            event.* = null;
            return;
        }
        if (d.cuEventRecord(event.*, null) != 0) return;
        t.marks[t.count] = number;
        t.count += 1;
    }
    /// A pass with so many rows begins; those before it are waited for.
    pub fn turn(t: *Times, c: *Card, rows: usize) !void {
        try c.wait();
        const d = &c.driver;
        if (t.count > 1) {
            for (t.marks[0 .. t.count - 1], t.events[0 .. t.count - 1], t.events[1..t.count]) |number, from, to| {
                var ms: f32 = 0;
                if (d.cuEventElapsedTime(&ms, from, to) != 0) continue;
                t.ms[number] += ms;
                t.calls[number] += 1;
            }
            // The last goes on to the first of the new pass.
            std.mem.swap(?*anyopaque, &t.events[0], &t.events[t.count - 1]);
            t.marks[0] = t.marks[t.count - 1];
            t.count = 1;
        }
        if (t.passes == t.every) t.tell();
        t.passes += 1;
        t.rows += rows;
    }
    fn tell(t: *Times) void {
        const n: f64 = @floatFromInt(t.passes);
        var sum: f64 = 0;
        for (t.ms[0..t.known]) |x| sum += x;
        std.debug.print("times: {d} passes of {d:.1} rows, {d:.2} ms each\n", .{ t.passes, @as(f64, @floatFromInt(t.rows)) / n, sum / n });
        // The dearest first.
        var done: [most_names]bool = @splat(false);
        for (0..t.known) |_| {
            var best: usize = most_names;
            for (t.ms[0..t.known], 0..) |x, i| if (!done[i] and (best == most_names or x > t.ms[best])) {
                best = i;
            };
            done[best] = true;
            if (t.calls[best] == 0) continue;
            std.debug.print("times:   {d:>8.3} ms {d:>7.1} calls  {s}\n", .{ t.ms[best] / n, @as(f64, @floatFromInt(t.calls[best])) / n, t.names[best] });
        }
        if (t.lost > 0) std.debug.print("times:   {d} kernels had no event of their own\n", .{t.lost});
        @memset(t.ms[0..t.known], 0);
        @memset(t.calls[0..t.known], 0);
        t.passes = 0;
        t.rows = 0;
        t.lost = 0;
    }
    pub fn close(t: *Times, c: *const Card) void {
        for (&t.events) |*x| if (x.*) |event| {
            _ = c.driver.cuEventDestroy_v2(event);
            x.* = null;
        };
        t.count = 0;
    }
};
/// Of the engine's own model; one for the program, since it is large.
pub var all: Times = .{};
