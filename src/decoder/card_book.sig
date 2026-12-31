//! The memory of conversations when they share it. Each has addresses for all
//! of its context, so that the kernels find a place as if all of it were
//! there, but the card's memory stands behind them only as far as the
//! conversation goes: in pieces of 2 MB that are put there as it grows, and
//! given to another when it is over. No kernel reads or writes a place that
//! has not been read.
const std = @import("std");
const card = @import("card.sig");
const page_region = @import("page_region");
const Card = card.Card;

/// Of cuda.h.
pub const Location = extern struct { type: c_int = 1, id: c_int };
pub const Property = extern struct {
    /// Pinned; no handle for other programs.
    type: c_int = 1,
    handles: c_int = 0,
    location: Location,
    windows: ?*anyopaque = null,
    flags: extern struct { compression: u8 = 0, direct: u8 = 0, usage: u16 = 0, reserved: [4]u8 = @splat(0) } = .{},
};
pub const Access = extern struct { location: Location, flags: c_int = 3 };
const attribute_virtual = 102;
const smallest_piece = 0;

pub const Book = struct {
    pub const most_slots = 64;
    /// Which memory stands behind a piece of the addresses (its number + 1,
    /// 0: none), and how many ranges need it.
    const Page = struct { memory: u32 = 0, users: u32 = 0 };

    region: page_region.Region = undefined,
    on: bool = false,
    base: u64 = 0,
    piece: u64 = 0,
    pages: []Page = &.{},
    memory: []u64 = &.{},
    made: usize = 0,
    /// The numbers of those that stand nowhere.
    idle: []u32 = &.{},
    left: usize = 0,
    /// How far each conversation has memory.
    grown: [most_slots]usize = @splat(0),
    card: *Card = undefined,

    /// Takes the addresses.
    pub fn reserve(b: *Book, c: *Card, bytes: u64) !void {
        const d = &c.driver;
        var can: c_int = 0;
        try c.check("cuDeviceGetAttribute", d.cuDeviceGetAttribute(&can, attribute_virtual, c.device));
        if (can == 0) {
            c.call = "cuMemAddressReserve";
            return error.CardFailed;
        }
        var piece: usize = 0;
        const what: Property = .{ .location = .{ .id = c.device } };
        try c.check("cuMemGetAllocationGranularity", d.cuMemGetAllocationGranularity(&piece, &what, smallest_piece));
        b.* = .{ .card = c, .piece = piece };
        const count = std.mem.alignForward(u64, bytes, piece) / piece;
        // No card has more than this.
        const most = (@as(u64, 256) << 30) / piece;
        var at: usize = @sizeOf(Page) * count;
        const memory_at = at;
        at += 8 * most;
        b.region = page_region.reserve(at + 4 * most) catch return error.CardFull;
        errdefer b.region.close();
        try c.check("cuMemAddressReserve", d.cuMemAddressReserve(&b.base, count * piece, 0, 0, 0));
        const room = b.region.bytes;
        b.pages = @as([*]Page, @ptrCast(@alignCast(room.ptr)))[0..count];
        b.memory = @as([*]u64, @ptrCast(@alignCast(room.ptr + memory_at)))[0..most];
        b.idle = @as([*]u32, @ptrCast(@alignCast(room.ptr + at)))[0..most];
        @memset(b.pages, .{});
        b.on = true;
    }
    /// Takes the memory that the conversations share. The card may have less
    /// than it says: then what there is.
    pub fn fill(b: *Book, bytes: u64) card.Error!void {
        const d = &b.card.driver;
        const what: Property = .{ .location = .{ .id = b.card.device } };
        const want = @min(b.memory.len, bytes / b.piece);
        while (b.made < want) {
            if (d.cuMemCreate(&b.memory[b.made], b.piece, &what, 0) != 0) break;
            b.idle[b.left] = @intCast(b.made);
            b.made += 1;
            b.left += 1;
        }
    }
    pub fn close(b: *Book) void {
        if (!b.on) return;
        const d = &b.card.driver;
        _ = d.cuCtxSynchronize();
        for (b.pages, 0..) |x, i| if (x.memory != 0) {
            _ = d.cuMemUnmap(b.base + i * b.piece, b.piece);
        };
        for (b.memory[0..b.made]) |m| _ = d.cuMemRelease(m);
        _ = d.cuMemAddressFree(b.base, b.pages.len * b.piece);
        b.region.close();
        b.on = false;
    }

    /// The pieces that a range which begins at `from` needs more when it grows
    /// from `old` bytes to `new`.
    pub fn more(piece: u64, from: u64, old: u64, new: u64) [2]usize {
        const end = std.math.divCeil(u64, from + new, piece) catch unreachable;
        const first = if (old == 0) from / piece else std.math.divCeil(u64, from + old, piece) catch unreachable;
        return .{ @intCast(first), @intCast(@max(first, if (new == 0) first else end)) };
    }
    /// How many of these have no memory yet.
    pub fn lacking(b: *const Book, run: [2]usize) usize {
        var n: usize = 0;
        for (b.pages[run[0]..run[1]]) |x| n += @intFromBool(x.memory == 0);
        return n;
    }
    pub fn give(b: *Book, run: [2]usize) card.Error!void {
        const d = &b.card.driver;
        for (b.pages[run[0]..run[1]], run[0]..) |*x, i| {
            if (x.memory == 0) {
                if (b.left == 0) return error.CardFull;
                const number = b.idle[b.left - 1];
                const at = b.base + i * b.piece;
                try b.card.check("cuMemMap", d.cuMemMap(at, b.piece, 0, b.memory[number], 0));
                b.left -= 1;
                x.memory = number + 1;
                const who: Access = .{ .location = .{ .id = b.card.device } };
                try b.card.check("cuMemSetAccess", d.cuMemSetAccess(at, b.piece, &who, 1));
            }
            x.users += 1;
        }
    }
    /// The card must be done with them.
    pub fn take(b: *Book, run: [2]usize) card.Error!void {
        for (b.pages[run[0]..run[1]], run[0]..) |*x, i| {
            x.users -= 1;
            if (x.users > 0) continue;
            try b.card.check("cuMemUnmap", b.card.driver.cuMemUnmap(b.base + i * b.piece, b.piece));
            b.idle[b.left] = x.memory - 1;
            b.left += 1;
            x.memory = 0;
        }
    }
};

test "a range needs a piece once, however it grows" {
    const t = std.testing;
    try t.expectEqual([2]usize{ 0, 1 }, Book.more(100, 0, 0, 1));
    try t.expectEqual([2]usize{ 1, 1 }, Book.more(100, 0, 1, 100));
    try t.expectEqual([2]usize{ 1, 2 }, Book.more(100, 0, 100, 101));
    try t.expectEqual([2]usize{ 0, 3 }, Book.more(100, 50, 0, 160));
    try t.expectEqual([2]usize{ 3, 4 }, Book.more(100, 50, 160, 350));
    try t.expectEqual([2]usize{ 2, 2 }, Book.more(100, 200, 0, 0));
    // In steps as at once.
    var random: std.Random.DefaultPrng = .init(5);
    const r = random.random();
    for (0..200) |_| {
        const from = r.uintLessThan(u64, 1000);
        var old: u64 = 0;
        var sum: usize = 0;
        for (0..5) |_| {
            const new = old + r.uintLessThan(u64, 300);
            const run = Book.more(100, from, old, new);
            sum += run[1] - run[0];
            old = new;
        }
        const all = Book.more(100, from, 0, old);
        try t.expectEqual(all[1] - all[0], sum);
    }
}
