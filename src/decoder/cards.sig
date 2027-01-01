//! The last layers of a model on one or more NVIDIA cards. Each card has a
//! run of layers, the first card the first of them, and hands what it made of
//! the tokens to the next by way of system memory. The last has the output
//! matrix. The scores are those of a single card, bit for bit.
//!
//! Or each card has a piece of every layer (`Wish.each_layer`): its heads and
//! its part of the forward matrices. What they give is added up twice in each
//! layer, on the first card when the cards can copy from each other and else
//! in system memory. The sums are not made in the order of a single card, so
//! that the scores differ from its in the last bits.
const std = @import("std");
const builtin = @import("builtin");
const exported = @import("model_export");
const Pool = @import("task_pool").Pool;
const model = @import("model.sig");
const card = @import("card.sig");
const decoder = @import("decoder.sig");
const Storage = exported.Storage;
const Part = card.Part;

pub const most = 8;
/// Left to others on each card.
const spare = 400 << 20;

/// Which cards, in the order of the layers. When none is named, the one with
/// the most free memory, and more only when the model needs them. A card
/// named twice counts as two that share its memory; the tests use that.
pub const Wish = struct {
    list: [most]Name = undefined,
    count: usize = 0,
    /// How the layers are shared among them; when not given, by free memory.
    shares: [most]f32 = @splat(0),
    share_count: usize = 0,
    /// Every card has a piece of every layer, in place of whole layers.
    each_layer: bool = false,
    /// Then: what they give is added up in system memory, also when the cards
    /// can copy from each other.
    in_memory: bool = false,
    /// Bytes of each card that are left to a drafter that is to go there.
    aside: u64 = 0,

    /// Its place in the driver's list, or the number that Windows or, on
    /// other systems, the driver has for it.
    pub const Name = union(enum) { index: usize, luid: u64, uuid: [16]u8 };

    /// As "1,0" or "luid:000000000000F2A1,0"; not on Windows also as
    /// "GPU-" and the rest of what nvidia-smi -L calls the card.
    pub fn readNames(w: *Wish, text: []const u8) error{Wrong}!void {
        w.count = 0;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |x| {
            if (w.count == most) return error.Wrong;
            const luid = "luid:";
            w.list[w.count] = if (builtin.os.tag != .windows and std.mem.startsWith(u8, x, "GPU-"))
                .{ .uuid = uuidOf(x["GPU-".len..]) orelse return error.Wrong }
            else if (std.mem.startsWith(u8, x, luid))
                .{ .luid = std.fmt.parseInt(u64, x[luid.len..], 16) catch return error.Wrong }
            else
                .{ .index = std.fmt.parseInt(usize, x, 10) catch return error.Wrong };
            w.count += 1;
        }
    }
    /// Of "8a56a4bc-e184-a047-2620-be19fdf913d5".
    fn uuidOf(text: []const u8) ?[16]u8 {
        if (text.len != 36) return null;
        var hex: [32]u8 = undefined;
        var n: usize = 0;
        for (text, 0..) |c, i| switch (i) {
            8, 13, 18, 23 => if (c != '-') return null,
            else => {
                hex[n] = c;
                n += 1;
            },
        };
        var out: [16]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, &hex) catch return null;
        return out;
    }
    /// As "70,30".
    pub fn readShares(w: *Wish, text: []const u8) error{Wrong}!void {
        w.share_count = 0;
        var sum: f32 = 0;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |x| {
            if (w.share_count == most) return error.Wrong;
            const share = std.fmt.parseFloat(f32, x) catch return error.Wrong;
            if (!(share >= 0 and share <= 1e6)) return error.Wrong;
            w.shares[w.share_count] = share;
            w.share_count += 1;
            sum += share;
        }
        if (sum == 0) return error.Wrong;
    }
    /// Shares belong to named cards, one to each.
    pub fn fits(w: *const Wish) bool {
        return w.share_count == 0 or w.share_count == w.count;
    }
};

/// Which layers each card gets.
pub const Layout = struct {
    /// Where the run of each begins; the runs follow each other to the end.
    from: [most + 1]usize,

    /// `sizes.of(i)`: bytes of layer i. `rooms`: bytes for layers on each
    /// card. As many layers as fit, at most `wanted`, near the shares.
    pub fn of(sizes: anytype, count: usize, rooms: []const u64, shares: []const f32, wanted: usize) Layout {
        var l: Layout = .{ .from = @splat(count) };
        // The first layer from which this card and those after it hold all.
        var reach: [most + 1]usize = @splat(count);
        var k = rooms.len;
        while (k > 0) {
            k -= 1;
            var at = reach[k + 1];
            var left = rooms[k];
            while (at > 0 and sizes.of(at - 1) <= left) {
                at -= 1;
                left -= sizes.of(at);
            }
            reach[k] = at;
        }
        var sum: f64 = 0;
        for (shares) |x| sum += x;
        const first = @max(reach[0], count - @min(wanted, count));
        const all: f64 = @floatFromInt(count - first);
        var at = first;
        var done: f64 = 0;
        for (rooms, shares, 0..) |room, share, i| {
            l.from[i] = at;
            done += share;
            const goal: usize = if (sum > 0) @intFromFloat(@round(all * done / sum)) else 0;
            const end = if (i + 1 == rooms.len) count else @max(@min(first + goal, count), reach[i + 1]);
            var left = room;
            while (at < end and sizes.of(at) <= left) : (at += 1) left -= sizes.of(at);
        }
        return l;
    }
};

pub const Cards = struct {
    parts: [most]Part = @splat(.{}),
    count: usize = 0,
    /// Null when nothing runs on a card.
    m: ?*const model.Model = null,
    /// The first layer on a card.
    first: usize = 0,
    /// Why nothing, or not all, is there.
    why: []const u8 = "",
    said: [400]u8 = undefined,
    /// Cards that were named and got nothing.
    idle: [most]Idle = undefined,
    idle_count: usize = 0,
    /// Each has a piece of every layer; whether they copy from each other,
    /// and a room for what one of them gave.
    each_layer: bool = false,
    direct: bool = false,
    piece: []f32 = &.{},
    /// Why they have whole layers although pieces were asked for.
    undivided: []const u8 = "",

    pub const Idle = struct {
        name: [128]u8,
        why: []const u8,
        pub fn label(i: *const Idle) []const u8 {
            return std.mem.sliceTo(&i.name, 0);
        }
    };

    /// `limit`: bytes that may be taken of each card, with what `other` has
    /// there. The weights come with `load`.
    pub fn open(c: *Cards, m: *const model.Model, plan: decoder.Plan, wish: *const Wish, limit: u64, wanted: usize, other: ?*const Cards, space: *Storage) error{ WorkspaceFull, NoSuchCard }!void {
        c.* = .{};
        errdefer c.close();
        if (!Part.knows(m, plan)) return c.none("its heads have a length the kernels do not know");
        const driver = card.Driver.load() orelse return c.none("there is no NVIDIA card");
        const real = driver.devices();
        if (real == 0) return c.none("there is no NVIDIA card");
        const named = wish.count > 0;
        for (0..if (named) wish.count else @min(real, most)) |i| {
            const p = &c.parts[c.count];
            p.begin(m, plan);
            p.share = wish.shares[i];
            const place = if (named) driver.find(wish.list[i], real) orelse return error.NoSuchCard else i;
            p.card.spin = plan.spin;
            p.card.open(driver, place) catch |err| {
                if (err == error.TooOld) c.say("the card has no tensor cores for bf16") else c.say(p.card.trouble());
                if (named) c.leave(p, if (err == error.TooOld) "it has no tensor cores for bf16" else "its driver refused");
                continue;
            };
            c.count += 1;
        }
        if (c.count == 0) return c.none(c.why);
        var taken = true;
        for (c.parts[0..c.count]) |*p| {
            var same: u64 = 0;
            for (c.parts[0..c.count]) |*q| same += @intFromBool(q.card.device == p.card.device);
            const free = p.card.free() catch return c.none(c.trouble());
            const allowed = limit -| if (other) |o| o.usedOn(p.card.device) else 0;
            if (allowed > 0) taken = false;
            p.room = @min(allowed, free / same -| spare) -| wish.aside;
        }
        if (!named) std.sort.insertion(Part, c.parts[0..c.count], {}, roomier);
        if (wish.each_layer and try c.divide(m, wish, named, wanted, space)) return;
        while (c.count > 0) {
            var use: usize = if (named) c.count else 1;
            var l = c.layout(m, use, wanted, wish.share_count > 0);
            while (use < c.count and l.from[0] > m.layers.len -| wanted) {
                use += 1;
                l = c.layout(m, use, wanted, wish.share_count > 0);
            }
            const empty = for (0..use) |i| {
                if (l.from[i] == l.from[i + 1]) break i;
            } else null;
            if (empty) |i| {
                const p = &c.parts[i];
                if (named) c.leave(p, if (p.room -| p.fixed(m) < p.layerBytes(m, m.layers.len - 1)) "it has not enough free memory for a layer" else "its share is less than a layer");
                c.drop(i);
                continue;
            }
            while (c.count > use) c.drop(c.count - 1);
            const full = for (c.parts[0..use], 0..) |*p, i| {
                p.first = l.from[i];
                p.reserve(m, l.from[i + 1]) catch |err| {
                    if (err != error.CardFull) return c.none(c.trouble());
                    break p;
                };
            } else null;
            const p = full orelse {
                for (c.parts[0..use], 0..) |*x, i| {
                    x.card.prepare() catch return c.none(c.trouble());
                    try x.settle(m, l.from[i + 1] - l.from[i], space);
                }
                c.first = l.from[0];
                c.why = if (c.first == 0 or m.layers.len - c.first >= wanted) "" else if (use == 1) "the card is too small for all layers" else "the cards are too small for all layers";
                c.m = m;
                return;
            };
            // Others took some in the meantime.
            p.room = p.used / 8 * 7;
            for (c.parts[0..use]) |*x| x.card.release();
        }
        c.none(if (taken) "the model that guesses takes all that may be taken of the card" else "the card has not enough free memory for a single layer");
    }
    /// Gives each card a piece of the last layers, as many of them as fit on
    /// all. False when that can not be, with the reason in `undivided`; then
    /// the cards are as they were before.
    fn divide(c: *Cards, m: *const model.Model, wish: *const Wish, named: bool, wanted: usize, space: *Storage) error{WorkspaceFull}!bool {
        if (m.experts > 0) {
            c.undivided = "this model is made of experts, and only layers without them are split over the cards";
            return false;
        }
        // Those without a share have no piece.
        if (wish.share_count > 0) {
            var i: usize = 0;
            while (i < c.count) {
                if (c.parts[i].share > 0) {
                    i += 1;
                } else {
                    if (named) c.leave(&c.parts[i], "its share is nothing");
                    c.drop(i);
                }
            }
        }
        if (c.count == 1) c.undivided = "with one graphics card there is nothing to split";
        while (c.count > 1) {
            // Without shares the pieces are alike: the cards wait for the
            // slowest.
            var shares: [most]f32 = @splat(1);
            if (wish.share_count > 0) for (c.parts[0..c.count], shares[0..c.count]) |*p, *to| {
                to.* = p.share;
            };
            for (c.parts[0..c.count], 0..) |*p, i| p.cutTo(m, card.Cut.of(m, i, shares[0..c.count]) orelse {
                c.undivided = "its layers can not be split over so many cards";
                break;
            }) else {
                var on = @min(wanted, m.layers.len);
                var tight: usize = 0;
                for (c.parts[0..c.count], 0..) |*p, i| {
                    p.last = true;
                    var left = p.room -| p.fixed(m);
                    var fit: usize = 0;
                    while (fit < on) : (fit += 1) {
                        const size = p.layerBytes(m, m.layers.len - 1 - fit);
                        if (size > left) break;
                        left -= size;
                    }
                    if (fit < on) {
                        on = fit;
                        tight = i;
                    }
                }
                if (on == 0) {
                    if (named) c.leave(&c.parts[tight], "it has not enough free memory for a layer");
                    c.drop(tight);
                    c.undivided = "only one of the graphics cards has enough free memory";
                    continue;
                }
                var refused = false;
                const full = for (c.parts[0..c.count]) |*p| {
                    p.first = m.layers.len - on;
                    p.reserve(m, m.layers.len) catch |err| {
                        if (err != error.CardFull) {
                            refused = true;
                            break p;
                        }
                        // Others took some in the meantime.
                        p.room = p.used / 8 * 7;
                        break p;
                    };
                } else null;
                if (full) |_| {
                    for (c.parts[0..c.count]) |*p| p.card.release();
                    if (!refused) continue;
                    c.undivided = "a graphics card refused its memory";
                    break;
                }
                for (c.parts[0..c.count]) |*p| {
                    p.card.prepare() catch {
                        c.none(c.trouble());
                        return true;
                    };
                    try p.settle(m, on, space);
                }
                c.piece = try space.take(f32, c.parts[0].batch * m.width);
                c.direct = !wish.in_memory and Part.neighbours(c.parts[0..c.count]);
                c.first = m.layers.len - on;
                c.why = if (on >= wanted or c.first == 0) "" else "the cards are too small for all layers";
                c.undivided = "";
                c.each_layer = true;
                c.m = m;
                return true;
            }
            break;
        }
        for (c.parts[0..c.count]) |*p| {
            p.cutTo(m, .whole(m));
            p.last = true;
        }
        return false;
    }
    fn roomier(_: void, a: Part, b: Part) bool {
        return a.room > b.room;
    }
    fn layout(c: *Cards, m: *const model.Model, use: usize, wanted: usize, shared: bool) Layout {
        const Sizes = struct {
            p: *const Part,
            m: *const model.Model,
            fn of(s: @This(), i: usize) u64 {
                return s.p.layerBytes(s.m, i);
            }
        };
        var rooms: [most]u64 = undefined;
        var shares: [most]f32 = undefined;
        for (c.parts[0..use], 0..) |*p, i| {
            p.last = i + 1 == use;
            rooms[i] = p.room -| p.fixed(m);
            shares[i] = if (shared) p.share else @floatFromInt(rooms[i] >> 20);
        }
        return .of(Sizes{ .p = &c.parts[0], .m = m }, m.layers.len, rooms[0..use], shares[0..use], wanted);
    }
    fn say(c: *Cards, why: []const u8) void {
        const n = @min(why.len, c.said.len);
        @memmove(c.said[0..n], why[0..n]);
        c.why = c.said[0..n];
    }
    fn none(c: *Cards, why: []const u8) void {
        c.say(why);
        c.close();
    }
    fn leave(c: *Cards, p: *const Part, why: []const u8) void {
        c.idle[c.idle_count] = .{ .name = p.card.name_room, .why = why };
        c.idle_count += 1;
    }
    fn drop(c: *Cards, i: usize) void {
        c.parts[i].card.close();
        c.count -= 1;
        for (i..c.count) |k| c.parts[k] = c.parts[k + 1];
    }

    pub fn load(c: *Cards, pool: *Pool, room: []u8, progress: anytype) !void {
        for (c.parts[0..c.count]) |*p| try p.load(pool, room, progress);
    }
    /// See `Part.read`.
    pub fn read(c: *Cards, x: []f32, turns: []const [2]f32, table_line: usize, ask: decoder.Ask, strengths: []const decoder.Strengths, host: anytype, taps: ?*const @import("head.sig").Taps, stop: anytype, to: []f32) (error{Cancelled} || card.Error)!void {
        if (c.each_layer) return Part.readTogether(c.parts[0..c.count], c.direct, c.piece, x, turns, table_line, ask, strengths, taps, stop, to);
        for (c.parts[0..c.count]) |*p| try p.read(x, turns, table_line, ask, strengths, host, taps, stop, to);
    }
    /// Of a pass that was asked for with `Ask.few`; see there.
    pub fn takeFew(c: *Cards, to: []@import("card_rounds.sig").Few) card.Error!void {
        try c.parts[c.count - 1].takeFew(to);
    }
    pub fn takeScores(c: *Cards, row: usize, to: []f32) card.Error!void {
        try c.parts[c.count - 1].takeScores(row, to);
    }
    /// How many places of a conversation have memory; all of them when it is
    /// not shared.
    pub fn grownTo(c: *const Cards, slot: usize) usize {
        return if (c.count > 0 and c.parts[0].book.on) c.parts[0].book.grown[slot] else std.math.maxInt(usize);
    }
    /// Whether every card has what a conversation of `end` places lacks.
    pub fn fits(c: *const Cards, slot: usize, end: usize) bool {
        return for (c.parts[0..c.count]) |*p| {
            if (p.lacks(slot, end) > p.book.left) break false;
        } else true;
    }
    pub fn grow(c: *Cards, slot: usize, end: usize) card.Error!void {
        for (c.parts[0..c.count]) |*p| try p.grow(slot, end);
    }
    pub fn shrink(c: *Cards, slot: usize, end: usize) card.Error!void {
        for (c.parts[0..c.count]) |*p| try p.shrink(slot, end);
    }
    /// The memory that the conversations share, on each card: `bytes`, or all
    /// but `spare` that is still free.
    pub fn fill(c: *Cards, bytes: u64) card.Error!void {
        for (c.parts[0..c.count]) |*p| if (p.book.on) {
            const free = (try p.card.free()) -| spare / 2;
            try p.book.fill(@min(bytes, free));
        };
    }
    /// See `Part.copy`.
    pub fn copy(c: *Cards, from: usize, to: usize, first: usize, end: usize) card.Error!void {
        for (c.parts[0..c.count]) |*p| try p.copy(from, to, first, end);
    }
    /// See `Part.wordsOf`.
    pub fn wordsOf(c: *Cards, n: usize, x: []const f32, to: []f32) card.Error!void {
        if (!c.each_layer) return c.parts[c.count - 1].wordsOf(n, x, to);
        for (c.parts[0..c.count]) |*p| try p.wordsOf(n, x, to);
    }
    /// Who has this group of a layer, and which of its own it is there; the
    /// values are counted after the keys.
    fn holder(c: *Cards, layer: usize, group: usize) struct { *Part, usize } {
        if (c.each_layer) {
            const groups = c.m.?.groups;
            const g = group % groups;
            for (c.parts[0..c.count]) |*p| if (g < p.cut.first_group + p.cut.groups) return .{ p, g - p.cut.first_group + if (group >= groups) p.cut.groups else 0 };
        } else for (c.parts[0..c.count]) |*p| if (layer < p.first + p.layers.len) return .{ p, group };
        unreachable;
    }
    pub fn take(c: *Cards, layer: usize, slot: usize, group: usize, at: usize, to: []u8) card.Error!void {
        const p, const own = c.holder(layer, group);
        try p.take(layer, slot, own, at, to);
    }
    pub fn put(c: *Cards, layer: usize, slot: usize, group: usize, at: usize, from: []const u8) card.Error!void {
        const p, const own = c.holder(layer, group);
        try p.put(layer, slot, own, at, from);
    }

    pub fn layers(c: *const Cards) usize {
        return if (c.m) |m| m.layers.len - c.first else 0;
    }
    /// Of the first card, also when nothing runs there.
    pub fn name(c: *const Cards) []const u8 {
        return c.parts[0].card.label();
    }
    pub fn used(c: *const Cards) u64 {
        var all: u64 = 0;
        for (c.parts[0..c.count]) |*p| all += p.used;
        return all;
    }
    pub fn work(c: *const Cards) u64 {
        var all: u64 = 0;
        for (c.parts[0..c.count]) |*p| all += p.work;
        return all;
    }
    fn usedOn(c: *const Cards, device: c_int) u64 {
        var all: u64 = 0;
        for (c.parts[0..c.count]) |*p| if (p.card.device == device) {
            all += p.used;
        };
        return all;
    }
    pub fn weightBytes(c: *const Cards) u64 {
        var all: u64 = 0;
        for (c.parts[0..c.count]) |*p| all += p.weightBytes();
        return all;
    }
    /// What failed last, for people who look for the reason.
    pub fn trouble(c: *Cards) []const u8 {
        for (&c.parts) |*p| if (p.card.code != 0) return p.card.trouble();
        return "";
    }
    pub fn close(c: *Cards) void {
        for (c.parts[0..c.count]) |*p| p.close();
        c.count = 0;
        c.m = null;
    }
};

test "layers follow the shares and what each card holds" {
    const Even = struct {
        fn of(_: @This(), _: usize) u64 {
            return 10;
        }
    };
    const t = std.testing;
    const runs = struct {
        fn of(count: usize, rooms: []const u64, shares: []const f32, wanted: usize) [4]usize {
            return Layout.of(Even{}, count, rooms, shares, wanted).from[0..4].*;
        }
    }.of;
    // One card, all or a part.
    try t.expectEqual([4]usize{ 0, 32, 32, 32 }, runs(32, &.{1000}, &.{1}, 99));
    try t.expectEqual([4]usize{ 27, 32, 32, 32 }, runs(32, &.{59}, &.{1}, 99));
    try t.expectEqual([4]usize{ 32, 32, 32, 32 }, runs(32, &.{0}, &.{0}, 99));
    // Shares, and fewer layers than would fit.
    try t.expectEqual([4]usize{ 0, 7, 10, 10 }, runs(10, &.{ 1000, 1000 }, &.{ 70, 30 }, 99));
    try t.expectEqual([4]usize{ 4, 7, 10, 10 }, runs(10, &.{ 1000, 1000 }, &.{ 1, 1 }, 6));
    try t.expectEqual([4]usize{ 0, 0, 10, 10 }, runs(10, &.{ 1000, 1000 }, &.{ 0, 1 }, 99));
    // What one has no room for goes to the other, either way.
    try t.expectEqual([4]usize{ 0, 3, 10, 10 }, runs(10, &.{ 30, 1000 }, &.{ 70, 30 }, 99));
    try t.expectEqual([4]usize{ 0, 8, 10, 10 }, runs(10, &.{ 1000, 20 }, &.{ 1, 1 }, 99));
    // Both are full: the first layers stay with the processor.
    try t.expectEqual([4]usize{ 4, 7, 9, 10 }, runs(10, &.{ 30, 20, 10 }, &.{ 1, 1, 1 }, 99));

    var w: Wish = .{};
    try w.readNames("1,luid:00000000000F2A10");
    try t.expect(w.count == 2 and w.list[0].index == 1 and w.list[1].luid == 0xF2A10 and w.fits());
    const known = "8a56a4bc-e184-a047-2620-be19fdf913d5";
    try t.expectEqualSlices(u8, "\x8a\x56\xa4\xbc\xe1\x84\xa0\x47\x26\x20\xbe\x19\xfd\xf9\x13\xd5", &Wish.uuidOf(known).?);
    for ([_][]const u8{ "", known[1..], known ++ "0", "8a56a4bc0e184-a047-2620-be19fdf913d5", "8a56a4bx-e184-a047-2620-be19fdf913d5" }) |bad| try t.expect(Wish.uuidOf(bad) == null);
    if (builtin.os.tag != .windows) {
        try w.readNames("GPU-" ++ known ++ ",0");
        try t.expect(w.count == 2 and w.list[0].uuid[0] == 0x8a and w.list[1].index == 0);
        try t.expectError(error.Wrong, w.readNames("GPU-8a56"));
    } else try t.expectError(error.Wrong, w.readNames("GPU-" ++ known));
    try w.readNames("1,0");
    try w.readShares("70,30");
    try t.expect(w.fits() and w.shares[0] == 70);
    try w.readShares("1");
    try t.expect(!w.fits());
    for ([_][]const u8{ "", "0,", "x", "-1", "0,1,2,3,4,5,6,7,8" }) |bad| try t.expectError(error.Wrong, w.readNames(bad));
    for ([_][]const u8{ "", "0,0", "nan", "-1,2" }) |bad| try t.expectError(error.Wrong, w.readShares(bad));
}
