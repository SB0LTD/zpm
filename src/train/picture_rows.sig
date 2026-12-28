//! The pictures of a run and what is said about them: rows
//! {"image": file, "text": caption} (or "clip"), sizes that pictures of like shape share,
//! and the order of the steps, which only the seed decides.
const std = @import("std");
const Json = @import("json.sig").Value;
const random = @import("random.sig");
const Memory = @import("memory.sig").Memory;

/// Sides are multiples of this many pixels: a token is 16 by 16 of them.
pub const grid = 16;
pub const least_side = 64;
pub const most_side = 2048;
/// Pictures more than so many times longer than wide lose their ends.
const longest_shape = 2;

/// The steps of a run that names none. A picture teaches one level of noise
/// each time it is seen: 100 times cover them all closely. A few pictures need
/// some hundred steps nevertheless, and with many the adapter knows what they
/// share long before each was seen 100 times.
pub fn usualSteps(pictures: usize, lines: u64) u64 {
    return @max(1, std.math.clamp(@as(u64, pictures) * 100, 500, 3000) / @max(1, lines));
}

pub const Size = struct {
    wide: usize,
    high: usize,

    pub fn pixels(s: Size) usize {
        return s.wide * s.high;
    }
};

/// Sizes with no more pixels than a square of `side`, the square first.
pub const Sizes = struct {
    list: [64]Size = undefined,
    count: usize = 0,

    /// Null: no size of this kind. `shapes`: not only the square.
    pub fn of(side: usize, shapes: bool) ?Sizes {
        return on(side, shapes, grid);
    }
    /// The same for a model whose tokens are `own` by `own` pixels.
    pub fn on(side: usize, shapes: bool, own: usize) ?Sizes {
        if (side < least_side or side > most_side or side % own != 0) return null;
        var s: Sizes = .{ .count = 1 };
        s.list[0] = .{ .wide = side, .high = side };
        if (!shapes) return s;
        const step = @max(own, side / 16 / own * own);
        var long = side + step;
        while (long <= most_side) : (long += step) {
            const short = side * side / long / own * own;
            if (short == 0 or long > longest_shape * short or s.count + 2 > s.list.len) break;
            s.list[s.count] = .{ .wide = long, .high = short };
            s.list[s.count + 1] = .{ .wide = short, .high = long };
            s.count += 2;
        }
        return s;
    }
    pub fn all(s: *const Sizes) []const Size {
        return s.list[0..s.count];
    }
    /// The size whose shape is nearest to that of a picture.
    pub fn nearest(s: *const Sizes, wide: usize, high: usize) usize {
        var best: usize = 0;
        var least = std.math.inf(f64);
        for (s.all(), 0..) |x, i| {
            const off = @abs(@log(share(wide, high) / share(x.wide, x.high)));
            if (off < least - 1e-9) {
                least = off;
                best = i;
            }
        }
        return best;
    }
};
fn share(a: usize, b: usize) f64 {
    return @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(b));
}

/// The middle of a picture that has the shape of `to`.
pub const Cut = struct {
    x: usize,
    y: usize,
    wide: usize,
    high: usize,
    /// It is smaller than what it is to become.
    small: bool,

    pub fn of(wide: usize, high: usize, to: Size) Cut {
        const scale = @max(share(to.wide, wide), share(to.high, high));
        const w = std.math.clamp(@as(usize, @intFromFloat(@round(@as(f64, @floatFromInt(to.wide)) / scale))), 1, wide);
        const h = std.math.clamp(@as(usize, @intFromFloat(@round(@as(f64, @floatFromInt(to.high)) / scale))), 1, high);
        return .{ .x = (wide - w) / 2, .y = (high - h) / 2, .wide = w, .high = h, .small = scale > 1 };
    }
    /// Moves its RGB pixels to the front of `rgb`.
    pub fn take(c: Cut, rgb: []u8, wide: usize) []u8 {
        const line = c.wide * 3;
        for (0..c.high) |row| std.mem.copyForwards(u8, rgb[row * line ..][0..line], rgb[((c.y + row) * wide + c.x) * 3 ..][0..line]);
        return rgb[0 .. c.high * line];
    }
};

pub const Row = struct {
    /// With its folder.
    path: []const u8,
    caption: []const u8,
};
pub const Error = error{ NoRows, NoCaption, NotEnoughMemory };

pub const Rows = struct {
    list: []Row = &.{},
    /// Lines that name no picture.
    skipped: usize = 0,
    /// Pictures of which nothing is said: the trigger stands for it.
    bare: usize = 0,
    /// Captions that got the trigger put before them.
    led: usize = 0,

    /// Names of files count from `folder`. `trigger`: the words that will call
    /// what is learned; without them every picture needs a caption.
    pub fn read(r: *Rows, memory: *Memory, text: []const u8, folder: []const u8, trigger: []const u8) Error!void {
        var count: usize = 0;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |_| count += 1;
        r.list = try memory.take(Row, count);
        lines.reset();
        var n: usize = 0;
        var missing = false;
        while (lines.next()) |l| {
            const v = Json.parse(l);
            const image = for ([_][]const u8{ "image", "clip" }) |key| {
                if (v.get(key).there()) break v.get(key);
            } else v.get("file_name");
            const said = v.get("text");
            const room = try memory.take(u8, image.raw.len + folder.len + 1);
            const name = image.text(room[folder.len + 1 ..]) catch "";
            if (!safe(name) or (said.there() and !said.isString())) {
                r.skipped += 1;
                continue;
            }
            const path = if (std.fs.path.isAbsolute(name)) name else blk: {
                @memcpy(room[0..folder.len], folder);
                room[folder.len] = '/';
                std.mem.copyForwards(u8, room[folder.len + 1 ..][0..name.len], name);
                break :blk room[0 .. folder.len + 1 + name.len];
            };
            const words = try memory.take(u8, said.raw.len + trigger.len + 2);
            const own = std.mem.trim(u8, if (said.there()) said.text(words[trigger.len + 2 ..]) catch "" else "", " \t\r\n");
            var caption = own;
            if (own.len == 0) {
                missing = missing or trigger.len == 0;
                caption = trigger;
                r.bare += 1;
            } else if (trigger.len > 0 and std.ascii.findIgnoreCase(own, trigger) == null) {
                @memcpy(words[0..trigger.len], trigger);
                words[trigger.len..][0..2].* = ", ".*;
                std.mem.copyForwards(u8, words[trigger.len + 2 ..][0..own.len], own);
                caption = words[0 .. trigger.len + 2 + own.len];
                r.led += 1;
            }
            r.list[n] = .{ .path = path, .caption = caption };
            n += 1;
        }
        r.list = r.list[0..n];
        if (n == 0) return error.NoRows;
        if (missing) return error.NoCaption;
    }
    /// Data from others may not lead to other computers or out of its folder.
    fn safe(name: []const u8) bool {
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return false;
        if (name[0] == '/' or name[0] == '\\') return false;
        var parts = std.mem.tokenizeAny(u8, name, "/\\");
        while (parts.next()) |p| if (std.mem.eql(u8, p, "..")) return false;
        return true;
    }
};

/// Which pictures a step takes: all of one size, each once in a round.
pub const Order = struct {
    seed: u64,
    batch: usize,
    /// The size of each picture.
    sizes: []const u8,
    items: []u32,
    /// Where a step's pictures begin among `items`, and how many they are.
    steps: [][2]u32,
    round: u64 = std.math.maxInt(u64),

    pub fn init(memory: *Memory, seed: u64, batch: usize, sizes: []const u8) error{NotEnoughMemory}!Order {
        var counts: [256]usize = @splat(0);
        for (sizes) |s| counts[s] += 1;
        var steps: usize = 0;
        for (counts) |c| steps += (c + batch - 1) / batch;
        return .{ .seed = seed, .batch = batch, .sizes = sizes, .items = try memory.take(u32, sizes.len), .steps = try memory.take([2]u32, steps) };
    }
    pub fn at(o: *Order, step: u64) []const u32 {
        const round = step / o.steps.len;
        if (round != o.round) o.begin(round);
        const s = o.steps[@intCast(step % o.steps.len)];
        return o.items[s[0]..][0..s[1]];
    }
    fn begin(o: *Order, round: u64) void {
        o.round = round;
        var n: usize = 0;
        var step: usize = 0;
        for (0..256) |size| {
            const from = n;
            for (o.sizes, 0..) |s, i| if (s == size) {
                o.items[n] = @intCast(i);
                n += 1;
            };
            random.shuffle(u32, random.keyOf(o.seed, &.{ 31, round, size }), o.items[from..n]);
            var first = from;
            while (first < n) : (first += o.batch) {
                o.steps[step] = .{ @intCast(first), @intCast(@min(o.batch, n - first)) };
                step += 1;
            }
        }
        random.shuffle([2]u32, random.keyOf(o.seed, &.{ 32, round }), o.steps);
    }
};

test "pictures: sizes, the nearest one, what is cut" {
    const t = std.testing;
    try t.expect(Sizes.of(100, true) == null and Sizes.of(48, true) == null and Sizes.of(4096, true) == null);
    for ([_]usize{ 64, 512, 1024, 2048 }) |side| {
        const s = Sizes.of(side, true).?;
        for (s.all(), 0..) |x, i| {
            try t.expect(x.wide % grid == 0 and x.high % grid == 0 and x.pixels() <= side * side);
            try t.expect(x.wide <= 2 * x.high and x.high <= 2 * x.wide);
            try t.expectEqual(i, s.nearest(x.wide * 3, x.high * 3));
        }
    }
    try t.expect(Sizes.of(1024, true).?.count > 9 and Sizes.of(1024, false).?.count == 1);
    const c = Cut.of(300, 100, .{ .wide = 64, .high = 64 });
    try t.expectEqual(Cut{ .x = 100, .y = 0, .wide = 100, .high = 100, .small = false }, c);
    try t.expect(Cut.of(10, 40, .{ .wide = 64, .high = 64 }).small);
    var rgb: [4 * 2 * 3]u8 = undefined;
    for (&rgb, 0..) |*x, i| x.* = @intCast(i);
    try t.expectEqualSlices(u8, &.{ 3, 4, 5, 6, 7, 8, 15, 16, 17, 18, 19, 20 }, Cut.of(4, 2, .{ .wide = 64, .high = 64 }).take(&rgb, 4));
}
test "pictures: rows, captions and the trigger" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
    };
    defer S.memory.close();
    const text =
        \\{"image":"a.png","text":"a cat"}
        \\{"file_name":"in\\b.jpg"}
        \\{"image":"c.png","text":"SKS on a \"chair\""}
        \\{"image":"../d.png","text":"x"}
        \\{"image":"\\\\far\\e.png","text":"x"}
        \\{"text":"x"}
    ;
    var r: Rows = .{};
    try r.read(&S.memory, text, "C:/set", "sks");
    try t.expect(r.list.len == 3 and r.skipped == 3 and r.bare == 1 and r.led == 1);
    try t.expectEqualStrings("C:/set/a.png", r.list[0].path);
    try t.expectEqualStrings("sks, a cat", r.list[0].caption);
    try t.expectEqualStrings("C:/set/in\\b.jpg", r.list[1].path);
    try t.expectEqualStrings("sks", r.list[1].caption);
    try t.expectEqualStrings("SKS on a \"chair\"", r.list[2].caption);
    r = .{};
    try t.expectError(error.NoCaption, r.read(&S.memory, text, "C:/set", ""));
    r = .{};
    try t.expectError(error.NoRows, r.read(&S.memory, "{}\n[]", "C:/set", "sks"));
}
test "pictures: the usual number of steps" {
    for ([_][3]u64{ .{ 2, 1, 500 }, .{ 12, 1, 1200 }, .{ 12, 4, 300 }, .{ 500, 1, 3000 } }) |x| try std.testing.expectEqual(x[2], usualSteps(@intCast(x[0]), x[1]));
}
test "pictures: each once in a round, one size a step" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
    };
    defer S.memory.close();
    const sizes = [_]u8{ 0, 3, 0, 0, 3, 7, 0, 0 };
    var o = try Order.init(&S.memory, 5, 2, &sizes);
    try t.expectEqual(5, o.steps.len);
    var first: [5]u32 = undefined;
    for (0..3) |round| {
        var seen: u32 = 0;
        for (0..5) |i| {
            const list = o.at(round * 5 + i);
            for (list) |x| {
                try t.expect(sizes[x] == sizes[list[0]] and (seen >> @intCast(x)) & 1 == 0);
                seen |= @as(u32, 1) << @intCast(x);
            }
            if (round == 0) first[i] = list[0];
        }
        try t.expectEqual(0xff, seen);
    }
    // Going on in the middle gives the same.
    var again = try Order.init(&S.memory, 5, 2, &sizes);
    for (0..5) |i| try t.expectEqual(first[4 - i], again.at(4 - i)[0]);
}
