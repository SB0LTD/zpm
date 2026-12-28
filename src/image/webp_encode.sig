//! Pictures as WebP without loss (VP8L): green taken from red and blue,
//! each pixel told from its left neighbour, runs of equal pixels, and
//! Huffman codes. Simple, and about as small as a PNG.
const std = @import("std");

pub const Error = error{ BadSize, BufferTooSmall };

pub fn maxSize(width: usize, height: usize) usize {
    return 4096 + width * height * 8;
}

const Out = struct {
    buf: []u8,
    n: usize = 0,
    acc: u64 = 0,
    bits: u6 = 0,
    full: bool = false,

    /// The lowest bit first.
    fn put(o: *Out, v: u32, n: u6) void {
        o.acc |= @as(u64, v) << o.bits;
        o.bits += n;
        while (o.bits >= 8) {
            if (o.n == o.buf.len) o.full = true else {
                o.buf[o.n] = @truncate(o.acc);
                o.n += 1;
            }
            o.acc >>= 8;
            o.bits -= 8;
        }
    }
    fn end(o: *Out) void {
        if (o.bits != 0) o.put(0, 8 - o.bits);
    }
};

fn Huffman(comptime n: usize, comptime most: u8) type {
    return struct {
        const Self = @This();
        count: [n]u32 = @splat(0),
        len: [n]u8 = @splat(0),
        code: [n]u16 = @splat(0),

        fn build(h: *Self) void {
            // Counts are flattened until no code is too long.
            var floor: u32 = 1;
            while (true) : (floor *= 2) {
                h.lengths(floor);
                if (std.mem.max(u8, &h.len) <= most) break;
            }
            var next: u32 = 0;
            for (1..most + 1) |l| {
                for (&h.len, &h.code) |x, *c| if (x == l) {
                    // Written with the lowest bit first: turned around.
                    c.* = @bitReverse(@as(u16, @intCast(next))) >> @intCast(16 - l);
                    next += 1;
                };
                next <<= 1;
            }
        }
        fn lengths(h: *Self, floor: u32) void {
            var weight: [2 * n]u32 = undefined;
            var parent: [2 * n]u16 = @splat(0);
            var heap: [n]u16 = undefined;
            var used: usize = 0;
            h.len = @splat(0);
            for (h.count, 0..) |c, i| if (c != 0) {
                weight[i] = @max(c, floor);
                heap[used] = @intCast(i);
                used += 1;
            };
            if (used == 0) {
                h.len[0] = 1;
                return;
            }
            if (used == 1) {
                h.len[heap[0]] = 1;
                return;
            }
            const leaves = heap;
            const leaves_n = used;
            var i = used / 2;
            while (i > 0) {
                i -= 1;
                sink(&heap, &weight, used, i);
            }
            var node: u16 = n;
            while (used > 1) {
                const a = take(&heap, &weight, &used);
                const b = take(&heap, &weight, &used);
                weight[node] = weight[a] +| weight[b];
                parent[a] = node;
                parent[b] = node;
                heap[used] = node;
                used += 1;
                var k = used - 1;
                while (k > 0 and weight[heap[k]] < weight[heap[(k - 1) / 2]]) : (k = (k - 1) / 2) std.mem.swap(u16, &heap[k], &heap[(k - 1) / 2]);
                node += 1;
            }
            const root = node - 1;
            for (leaves[0..leaves_n]) |leaf| {
                var at = leaf;
                var deep: u8 = 0;
                while (at != root) : (deep += 1) at = parent[at];
                h.len[leaf] = deep;
            }
        }
        fn sink(heap: *[n]u16, weight: *const [2 * n]u32, used: usize, from: usize) void {
            var i = from;
            while (true) {
                var k = 2 * i + 1;
                if (k >= used) return;
                if (k + 1 < used and weight[heap[k + 1]] < weight[heap[k]]) k += 1;
                if (weight[heap[i]] <= weight[heap[k]]) return;
                std.mem.swap(u16, &heap[i], &heap[k]);
                i = k;
            }
        }
        fn take(heap: *[n]u16, weight: *const [2 * n]u32, used: *usize) u16 {
            const x = heap[0];
            used.* -= 1;
            heap[0] = heap[used.*];
            sink(heap, weight, used.*, 0);
            return x;
        }
        fn put(h: *const Self, o: *Out, symbol: usize) void {
            // One symbol alone takes no bits.
            if (h.single()) return;
            o.put(h.code[symbol], @intCast(h.len[symbol]));
        }
        fn single(h: *const Self) bool {
            var k: usize = 0;
            for (h.len) |l| k += @intFromBool(l != 0);
            return k <= 1;
        }
        /// The code itself, before what is written with it.
        fn tell(h: *const Self, o: *Out) void {
            var used: [3]usize = undefined;
            var k: usize = 0;
            for (h.len, 0..) |l, i| if (l != 0) {
                if (k < 3) used[k] = i;
                k += 1;
            };
            if (k <= 2 and used[k - 1] < 256) {
                // One or two symbols.
                o.put(1, 1);
                o.put(@intCast(k - 1), 1);
                o.put(1, 1);
                o.put(@intCast(used[0]), 8);
                if (k == 2) o.put(@intCast(used[1]), 8);
                return;
            }
            o.put(0, 1);
            var lens: Huffman(19, 7) = .{};
            for (h.len) |l| lens.count[l] += 1;
            lens.build();
            const order = [19]u8{ 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
            o.put(19 - 4, 4);
            for (order) |i| o.put(lens.len[i], 3);
            o.put(0, 1);
            for (h.len) |l| lens.put(o, l);
        }
    };
}
const Green = Huffman(256 + 24, 15);
const Byte = Huffman(256, 15);
const Far = Huffman(40, 15);

/// How a length or a distance is written: a symbol and further bits.
fn split(v: u32) struct { symbol: u32, n: u6, more: u32 } {
    if (v <= 4) return .{ .symbol = v - 1, .n = 0, .more = 0 };
    const x = v - 1;
    const high: u5 = @intCast(31 - @clz(x));
    const second = (x >> (high - 1)) & 1;
    return .{ .symbol = 2 * @as(u32, high) + second, .n = high - 1, .more = x & ((@as(u32, 1) << (high - 1)) - 1) };
}
/// A copy of the pixel before, as often: distance 1 is code 2 of the format.
const left = 2;

const Pixels = struct {
    rgba: []const u8,
    width: usize,

    fn raw(p: *const Pixels, i: usize) [4]u8 {
        const x = p.rgba[i * 4 ..][0..4];
        return .{ x[0] -% x[1], x[1], x[2] -% x[1], x[3] };
    }
    /// What is left after the guess from the neighbour.
    fn at(p: *const Pixels, i: usize) [4]u8 {
        const x = p.raw(i);
        const guess: [4]u8 = if (i == 0) .{ 0, 0, 0, 255 } else p.raw(if (i % p.width == 0) i - p.width else i - 1);
        return .{ x[0] -% guess[0], x[1] -% guess[1], x[2] -% guess[2], x[3] -% guess[3] };
    }
    fn run(p: *const Pixels, i: usize, all: usize) u32 {
        if (i == 0) return 0;
        const x = p.at(i - 1);
        var n: u32 = 0;
        while (n < 4096 and i + n < all and std.mem.eql(u8, &p.at(i + n), &x)) n += 1;
        return n;
    }
};

pub fn encodeRGBA(rgba: []const u8, width: usize, height: usize, out: []u8) Error!usize {
    if (width == 0 or height == 0 or width > 16384 or height > 16384 or rgba.len < width * height * 4) return error.BadSize;
    if (out.len < 32) return error.BufferTooSmall;
    const all = width * height;
    const p: Pixels = .{ .rgba = rgba, .width = width };
    var green: Green = .{};
    var red: Byte = .{};
    var blue: Byte = .{};
    var alpha: Byte = .{};
    var far: Far = .{};
    var clear = false;
    for (0..all) |i| clear = clear or rgba[i * 4 + 3] != 255;
    // Counted first, then written, in the same way.
    var i: usize = 0;
    while (i < all) {
        const n = p.run(i, all);
        if (n >= 4) {
            green.count[256 + split(n).symbol] += 1;
            far.count[split(left).symbol] += 1;
            i += n;
            continue;
        }
        const x = p.at(i);
        red.count[x[0]] += 1;
        green.count[x[1]] += 1;
        blue.count[x[2]] += 1;
        alpha.count[x[3]] += 1;
        i += 1;
    }
    green.build();
    red.build();
    blue.build();
    alpha.build();
    far.build();

    @memcpy(out[0..4], "RIFF");
    @memcpy(out[8..16], "WEBPVP8L");
    var o: Out = .{ .buf = out, .n = 20 };
    o.put(0x2f, 8);
    o.put(@intCast(width - 1), 14);
    o.put(@intCast(height - 1), 14);
    o.put(@intFromBool(clear), 1);
    o.put(0, 3);
    // The changes, in the order they were made: green, then the neighbour
    // (one guess for the whole picture, told as a picture of its own).
    o.put(1, 1);
    o.put(2, 2);
    o.put(1, 1);
    o.put(0, 2);
    const block_bits = 9;
    o.put(block_bits - 2, 3);
    o.put(0, 1);
    {
        // Every pixel of that picture is the same: guess 1, in green.
        inline for (.{ 1, 0, 0, 255, 0 }) |v| {
            o.put(1, 1);
            o.put(0, 1);
            o.put(1, 1);
            o.put(v, 8);
        }
    }
    o.put(0, 1);
    // No cache of colours, one set of codes.
    o.put(0, 1);
    o.put(0, 1);
    green.tell(&o);
    red.tell(&o);
    blue.tell(&o);
    alpha.tell(&o);
    far.tell(&o);
    i = 0;
    const alone = .{ green.single(), red.single(), blue.single(), alpha.single() };
    while (i < all) {
        const n = p.run(i, all);
        if (n >= 4) {
            const s = split(n);
            green.put(&o, 256 + s.symbol);
            o.put(s.more, s.n);
            const d = split(left);
            far.put(&o, d.symbol);
            o.put(d.more, d.n);
            i += n;
            continue;
        }
        const x = p.at(i);
        if (!alone[0]) o.put(green.code[x[1]], @intCast(green.len[x[1]]));
        if (!alone[1]) o.put(red.code[x[0]], @intCast(red.len[x[0]]));
        if (!alone[2]) o.put(blue.code[x[2]], @intCast(blue.len[x[2]]));
        if (!alone[3]) o.put(alpha.code[x[3]], @intCast(alpha.len[x[3]]));
        i += 1;
        if (o.full) return error.BufferTooSmall;
    }
    o.end();
    const body = o.n - 20;
    if (body % 2 != 0) o.put(0, 8);
    if (o.full) return error.BufferTooSmall;
    std.mem.writeInt(u32, out[4..8], @intCast(o.n - 8), .little);
    std.mem.writeInt(u32, out[16..20], @intCast(body), .little);
    return o.n;
}

test "it writes something of the right shape" {
    const S = struct {
        var rgba: [40 * 30 * 4]u8 = undefined;
        var out: [maxSize(40, 30)]u8 = undefined;
    };
    for (0..1200) |i| S.rgba[i * 4 ..][0..4].* = .{ @truncate(i), @truncate(i / 7), 9, if (i % 40 < 20) 255 else 128 };
    const n = try encodeRGBA(&S.rgba, 40, 30, &S.out);
    try std.testing.expect(std.mem.eql(u8, S.out[0..4], "RIFF") and n % 2 == 0);
    try std.testing.expectError(error.BufferTooSmall, encodeRGBA(&S.rgba, 40, 30, S.out[0..100]));
}
