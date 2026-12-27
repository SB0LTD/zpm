//! The rows of what a voice has said when it was taught, to look for ones
//! like those of a recording: the file that RVC's training writes with faiss
//! ("added_IVF..._Flat_nprobe_..."), read and searched here without it.
//!
//! All rows lie in lists, each around a middle. A row is compared with the
//! lists whose middles are nearest (as many as the file says, usually one),
//! and the eight nearest rows in them are mixed, near ones more.
//!
//! The layout after faiss 1.7.4, impl/index_write.cpp and index_read.cpp
//! (MIT License, Copyright (c) Facebook, Inc. and its affiliates); how the
//! rows are mixed after RVC's infer/vc/pipeline.py (MIT License, Copyright
//! (c) 2023 liujing04, 源文雨, Ftps). Written anew here.
const std = @import("std");
const Pool = @import("task_pool").Pool;

pub const Error = error{
    /// Not such a file, or cut off.
    NotIndex,
    /// It holds the middles only: training writes two files.
    Empty,
    /// More lists than there is room for.
    TooMany,
};
const max_lists = 1 << 16;
const max_wide = 1024;
/// Lists that are looked through for a row, at most.
const max_near = 64;
const nearest = 8;

/// Large: keep it static.
pub const Index = struct {
    wide: usize = 0,
    count: usize = 0,
    lists: usize = 0,
    near: usize = 1,
    middles: []const u8 = "",
    /// The rows of each list, one after the other.
    rows: [max_lists][]const u8 = undefined,

    /// The bytes stay where they are as long as this is used.
    pub fn open(self: *Index, bytes: []const u8) Error!void {
        var r: Reader = .{ .b = bytes };
        try r.word("IwFl");
        const top = try r.header();
        if (top.wide == 0 or top.wide > max_wide or top.wide % 8 != 0) return error.NotIndex;
        self.wide = top.wide;
        self.count = top.count;
        self.lists = try r.size();
        self.near = std.math.clamp(try r.size(), 1, max_near);
        if (self.lists == 0) return error.NotIndex;
        if (self.lists > max_lists) return error.TooMany;
        // The middles, a file of its own kind inside. Files of old versions
        // call it by its general name.
        const kind = try r.take(4);
        if (!std.mem.eql(u8, kind, "IxF2") and !std.mem.eql(u8, kind, "IxFl")) return error.NotIndex;
        const middle = try r.header();
        if (middle.wide != self.wide or middle.count != self.lists or try r.size() != self.lists * self.wide) return error.NotIndex;
        self.middles = try r.take(self.lists * self.wide * 4);
        // Where each row lies, if it was asked for: not needed.
        const map = (try r.take(1))[0];
        if (map > 2) return error.NotIndex;
        try r.skip(try r.size(), 8);
        if (map == 2) try r.skip(try r.size(), 16);

        try r.word("ilar");
        const line = self.wide * 4;
        if (try r.size() != self.lists or try r.size() != line) return error.NotIndex;
        const form = try r.take(4);
        const n = try r.size();
        for (self.rows[0..self.lists]) |*x| x.* = "";
        // First how long each list is, then what they hold.
        var sizes = r;
        try r.skip(n, 8);
        const full = std.mem.eql(u8, form, "full");
        if (full) {
            if (n != self.lists) return error.NotIndex;
        } else if (!std.mem.eql(u8, form, "sprs") or n % 2 != 0) return error.NotIndex;
        var all: usize = 0;
        var before: ?usize = null;
        for (0..if (full) n else n / 2) |i| {
            const which = if (full) i else try sizes.size();
            const some = try sizes.size();
            if (which >= self.lists or (before != null and which <= before.?)) return error.NotIndex;
            before = which;
            self.rows[which] = try r.take(std.math.mul(usize, some, line) catch return error.NotIndex);
            // (the numbers of the rows)
            try r.skip(some, 8);
            all = std.math.add(usize, all, some) catch return error.NotIndex;
        }
        if (all != self.count) return error.NotIndex;
        if (all == 0) return error.Empty;
    }

    /// x[row][wide] becomes share * (what is like it) + (1 - share) * x.
    pub fn blend(self: *const Index, pool: *Pool, x: []f32, share: f32) void {
        std.debug.assert(x.len % self.wide == 0);
        const Job = struct {
            index: *const Index,
            x: []f32,
            share: f32,
            pub fn run(j: *const @This(), row: usize) void {
                j.index.one(j.x[row * j.index.wide ..][0..j.index.wide], j.share);
            }
        };
        pool.each(x.len / self.wide, &Job{ .index = self, .x = x, .share = share });
    }
    fn one(self: *const Index, x: []f32, share: f32) void {
        const line = self.wide * 4;
        var middles: Best(max_near) = .{ .room = self.near };
        for (0..self.lists) |i| middles.add(far(x, self.middles[i * line ..][0..line]), i, 0);
        var rows: Best(nearest) = .{ .room = nearest };
        for (middles.items[0..middles.n]) |m| {
            const list = self.rows[m.list];
            for (0..list.len / line) |i| rows.add(far(x, list[i * line ..][0..line]), m.list, i);
        }
        // Nothing there: the row stays as it is.
        if (rows.n == 0) return;
        var weights: [nearest]f64 = undefined;
        var whole: f64 = 0;
        for (rows.items[0..rows.n], weights[0..rows.n]) |r, *w| {
            // (a row found again as it was would weigh without end)
            const d = @max(@as(f64, r.far), 1e-12);
            w.* = 1 / (d * d);
            whole += w.*;
        }
        var mixed: [max_wide]f32 = @splat(0);
        for (rows.items[0..rows.n], weights[0..rows.n]) |r, w| {
            const from = self.rows[r.list][r.row * line ..][0..line];
            const by: f32 = @floatCast(w / whole);
            for (mixed[0..self.wide], 0..) |*y, i| y.* += by * numberAt(from, i);
        }
        for (x, mixed[0..x.len]) |*v, y| v.* = share * y + (1 - share) * v.*;
    }
};

/// The nearest ones, nearest first.
fn Best(comptime most: usize) type {
    return struct {
        items: [most]struct { far: f32, list: usize, row: usize } = undefined,
        n: usize = 0,
        room: usize,

        fn add(b: *@This(), distance: f32, list: usize, row: usize) void {
            if (!(b.n < b.room or distance < b.items[b.n - 1].far)) return;
            var i = if (b.n < b.room) b.n else b.n - 1;
            b.n = i + 1;
            while (i != 0 and distance < b.items[i - 1].far) : (i -= 1) b.items[i] = b.items[i - 1];
            b.items[i] = .{ .far = distance, .list = list, .row = row };
        }
    };
}
/// Numbers in the file need not begin at a multiple of four bytes.
fn numberAt(bytes: []const u8, i: usize) f32 {
    return @bitCast(std.mem.readInt(u32, bytes[4 * i ..][0..4], .little));
}
/// The square of the distance.
fn far(x: []const f32, bytes: []const u8) f32 {
    const Eight = @Vector(8, f32);
    var sum: Eight = @splat(0);
    var i: usize = 0;
    while (i < x.len) : (i += 8) {
        const a: Eight = x[i..][0..8].*;
        const b: Eight = @bitCast(bytes[4 * i ..][0..32].*);
        sum += (a - b) * (a - b);
    }
    return @reduce(.Add, sum);
}

const Reader = struct {
    b: []const u8,
    at: usize = 0,

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.b.len - r.at) return error.NotIndex;
        defer r.at += n;
        return r.b[r.at..][0..n];
    }
    fn skip(r: *Reader, n: usize, each: usize) Error!void {
        _ = try r.take(std.math.mul(usize, n, each) catch return error.NotIndex);
    }
    fn size(r: *Reader) Error!usize {
        const x = std.mem.readInt(u64, (try r.take(8))[0..8], .little);
        // (so that no product with a length of a row runs over)
        return if (x < 1 << 40) @intCast(x) else error.NotIndex;
    }
    fn word(r: *Reader, comptime x: *const [4]u8) Error!void {
        if (!std.mem.eql(u8, try r.take(4), x)) return error.NotIndex;
    }
    const Header = struct { wide: usize, count: usize };
    /// Width, how many, two numbers of old, whether it was taught, and by
    /// what it measures: 1 is the distance.
    fn header(r: *Reader) Error!Header {
        const wide = std.mem.readInt(i32, (try r.take(4))[0..4], .little);
        const count = try r.size();
        try r.skip(2, 8);
        _ = try r.take(1);
        if (std.mem.readInt(i32, (try r.take(4))[0..4], .little) != 1 or wide < 0) return error.NotIndex;
        return .{ .wide = @intCast(wide), .count = count };
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const Made = struct {
    bytes: [4096]u8 = undefined,
    n: usize = 0,
    fn put(m: *Made, x: []const u8) void {
        @memcpy(m.bytes[m.n..][0..x.len], x);
        m.n += x.len;
    }
    fn int(m: *Made, comptime T: type, x: T) void {
        std.mem.writeInt(T, m.bytes[m.n..][0..@sizeOf(T)], x, .little);
        m.n += @sizeOf(T);
    }
    fn row(m: *Made, first: f32, others: f32) void {
        for (0..8) |i| m.int(u32, @bitCast(if (i == 0) first else others));
    }
    fn header(m: *Made, count: u64) void {
        m.int(i32, 8);
        m.int(u64, count);
        m.int(u64, 1 << 20);
        m.int(u64, 1 << 20);
        m.put(&.{1});
        m.int(i32, 1);
    }
    /// Three lists: around 0 with two rows, around 10 with none, around 20
    /// with one.
    fn index(m: *Made, sparse: bool) void {
        m.n = 0;
        m.put("IwFl");
        m.header(3);
        m.int(u64, 3);
        m.int(u64, 1);
        m.put("IxF2");
        m.header(3);
        m.int(u64, 24);
        for ([_]f32{ 0, 10, 20 }) |x| m.row(x, 0);
        m.put(&.{0});
        m.int(u64, 0);
        m.put("ilar");
        m.int(u64, 3);
        m.int(u64, 32);
        m.put(if (sparse) "sprs" else "full");
        const sizes: []const u64 = if (sparse) &.{ 4, 0, 2, 2, 1 } else &.{ 3, 2, 0, 1 };
        for (sizes) |x| m.int(u64, x);
        m.row(1, 0);
        m.row(-2, 0);
        m.int(u64, 0);
        m.int(u64, 2);
        m.row(21, 3);
        m.int(u64, 1);
    }
};
test "rvc: an index is read and searched" {
    const t = std.testing;
    const S = struct {
        var made: Made = .{};
        var index: Index = .{};
        var pool: Pool = .{};
    };
    for ([_]bool{ false, true }) |sparse| {
        S.made.index(sparse);
        const bytes = S.made.bytes[0..S.made.n];
        try S.index.open(bytes);
        var x: [16]f32 = @splat(0);
        x[8] = 19;
        S.index.blend(&S.pool, &x, 0.5);
        // Squares of the distances 1 and 4, so weights of 1 and 1/16:
        // (1 - 2/16) / (17/16) = 14/17, and half of it.
        try t.expectApproxEqAbs(@as(f32, 7.0 / 17.0), x[0], 1e-6);
        try t.expectEqual(@as(f32, 0), x[1]);
        // One row alone counts whole.
        try t.expectApproxEqAbs(@as(f32, 20), x[8], 1e-6);
        try t.expectApproxEqAbs(@as(f32, 1.5), x[9], 1e-6);
        // Cut off anywhere it is refused.
        for (0..bytes.len) |n| try t.expectError(error.NotIndex, S.index.open(bytes[0..n]));
    }
}
test "rvc: the nearest ones are kept in their order" {
    const t = std.testing;
    var b: Best(8) = .{ .room = 3 };
    for ([_]f32{ 5, 1, 4, 2, 9, 0.5 }, 0..) |x, i| b.add(x, 0, i);
    try t.expectEqual(@as(usize, 3), b.n);
    for ([_]usize{ 5, 1, 3 }, b.items[0..3]) |want, got| try t.expectEqual(want, got.row);
}
