//! Leaves out most of a step that would say about the same as the last one:
//! First Block Cache, of ParaAttention and diffusers (first_block_cache.py).
//! What the first main layer changes is compared with what it changed when
//! all layers ran last. If that is close, the other layers' change of then is
//! added once more instead of running them.
//!
//! The numbers wait in main memory: the card has none to spare.
const std = @import("std");
const device = @import("device.sig");
const Device = device.Device;
const Error = device.Error;

pub const Cache = struct {
    /// Mean difference over mean size under which layers are left out.
    limit: f32 = 0,
    /// Four times what `x` holds; see `floats`.
    memory: []f32 = &.{},
    known: bool = false,
    skipped: u32 = 0,
    ran: u32 = 0,

    /// Numbers of main memory for `x` of `n`.
    pub fn floats(n: usize) usize {
        return 4 * n;
    }
    pub fn begin(self: *Cache) void {
        self.known = false;
        self.skipped = 0;
        self.ran = 0;
    }
    fn part(self: *Cache, comptime which: enum { head, tail, before, now }, n: usize) []f32 {
        return self.memory[@intFromEnum(which) * n ..][0..n];
    }

    /// `x`, n numbers on the device, before the first main layer.
    pub fn before(self: *Cache, d: *Device, x: u64, n: usize) Error!void {
        try d.get(std.mem.sliceAsBytes(self.part(.before, n)), x);
    }
    /// After it. True: the others are not needed, `x` is what they would give.
    pub fn enough(self: *Cache, d: *Device, x: u64, n: usize) Error!bool {
        const now = self.part(.now, n);
        const was = self.part(.before, n);
        try d.get(std.mem.sliceAsBytes(now), x);
        const Job = struct {
            now: []f32,
            was: []f32,
            head: []const f32,
            sums: *[chunks][2]f64,
            pub fn run(j: *const @This(), i: usize) void {
                const from, const to = span(i, j.now.len);
                var off: f64 = 0;
                var size: f64 = 0;
                for (j.now[from..to], j.was[from..to], j.head[from..to]) |a, *b, h| {
                    // `was` becomes the first layer's change.
                    b.* = a - b.*;
                    off += @abs(b.* - h);
                    size += @abs(h);
                }
                j.sums[i] = .{ off, size };
            }
        };
        if (!self.known) @memset(self.part(.head, n), 0);
        var sums: [chunks][2]f64 = undefined;
        d.pool.each(chunks, &Job{ .now = now, .was = was, .head = self.part(.head, n), .sums = &sums });
        var off: f64 = 0;
        var size: f64 = 0;
        for (sums) |s| {
            off += s[0];
            size += s[1];
        }
        // Never when the numbers are none.
        if (!self.known or !(off <= self.limit * size)) {
            self.ran += 1;
            @memcpy(self.part(.head, n), was);
            return false;
        }
        self.skipped += 1;
        const Add = struct {
            now: []f32,
            tail: []const f32,
            pub fn run(j: *const @This(), i: usize) void {
                const from, const to = span(i, j.now.len);
                for (j.now[from..to], j.tail[from..to]) |*a, t| a.* += t;
            }
        };
        d.pool.each(chunks, &Add{ .now = now, .tail = self.part(.tail, n) });
        try d.put(x, std.mem.sliceAsBytes(now));
        return true;
    }
    /// After the last layer, when all ran.
    pub fn after(self: *Cache, d: *Device, x: u64, n: usize) Error!void {
        const tail = self.part(.tail, n);
        try d.get(std.mem.sliceAsBytes(tail), x);
        const Job = struct {
            tail: []f32,
            now: []const f32,
            pub fn run(j: *const @This(), i: usize) void {
                const from, const to = span(i, j.tail.len);
                for (j.tail[from..to], j.now[from..to]) |*t, a| t.* -= a;
            }
        };
        d.pool.each(chunks, &Job{ .tail = tail, .now = self.part(.now, n) });
        self.known = true;
    }
};
const chunks = 64;
fn span(i: usize, n: usize) struct { usize, usize } {
    return .{ n * i / chunks, n * (i + 1) / chunks };
}

test "a step that changes little is not worked out again" {
    const t = std.testing;
    const Pool = @import("task_pool").Pool;
    var pool: Pool = .{};
    try pool.start(1);
    defer pool.stop();
    var room: [64]u8 align(4096) = undefined;
    var d: Device = .onProcessor(&pool, &room);
    const n = 100;
    var memory: [Cache.floats(n)]f32 = undefined;
    var x: [n]f32 = undefined;
    var c: Cache = .{ .limit = 0.05, .memory = &memory };
    c.begin();
    const Step = struct {
        /// The first layer adds `head`, the others 10 more. What comes out
        /// for a start at `from`.
        fn run(c_: *Cache, d_: *Device, x_: *[n]f32, from: f32, head: f32) !f32 {
            @memset(x_, from);
            try c_.before(d_, @intFromPtr(x_), n);
            for (x_) |*v| v.* += head;
            if (!try c_.enough(d_, @intFromPtr(x_), n)) {
                for (x_) |*v| v.* += 10;
                try c_.after(d_, @intFromPtr(x_), n);
            }
            return x_[n - 1];
        }
    };
    try t.expectEqual(@as(f32, 13), try Step.run(&c, &d, &x, 1, 2));
    // 1 in 40 is close; the layers' own change is that of before.
    try t.expectApproxEqAbs(@as(f32, 17.05), try Step.run(&c, &d, &x, 5, 2.05), 1e-5);
    // Compared with the last full step, not with the one left out.
    try t.expectApproxEqAbs(@as(f32, 17.2), try Step.run(&c, &d, &x, 5, 2.2), 1e-5);
    try t.expectEqual(@as(u32, 1), c.skipped);
    try t.expectEqual(@as(u32, 2), c.ran);
}
