//! Writes a moving GIF: 256 colours a frame, chosen by halving the box of
//! colours that spreads most, with an ordered dither. No allocator: the
//! caller brings an `Encoder` (about 600 KB) and a sink for the bytes.
const std = @import("std");

pub const Error = error{ TooLarge, WriteFailed };
const bins = 32 * 32 * 32;

pub const Encoder = struct {
    w: u32 = 0,
    h: u32 = 0,
    count: [bins]u32 = undefined,
    order: [bins]u16 = undefined,
    /// The palette's place for a colour of 5 bits a channel.
    place: [bins]u8 = undefined,
    palette: [256][3]u8 = undefined,
    // LZW
    keys: [table]u32 = undefined,
    codes: [table]u16 = undefined,
    block: [255]u8 = undefined,
    block_n: usize = 0,
    bits: u32 = 0,
    bits_n: u5 = 0,

    const table = 5003 * 2 + 1;

    /// `times`: how often it plays, 0 for ever.
    pub fn begin(e: *Encoder, out: *std.Io.Writer, w: u32, h: u32, times: u16) Error!void {
        if (w == 0 or h == 0 or w > 65535 or h > 65535) return error.TooLarge;
        e.w = w;
        e.h = h;
        var head: [13]u8 = undefined;
        head[0..6].* = "GIF89a".*;
        std.mem.writeInt(u16, head[6..8], @intCast(w), .little);
        std.mem.writeInt(u16, head[8..10], @intCast(h), .little);
        head[10..13].* = .{ 0x70, 0, 0 };
        try put(out, &head);
        try put(out, "\x21\xFF\x0BNETSCAPE2.0\x03\x01");
        try put(out, &.{ @truncate(times), @truncate(times >> 8), 0 });
    }

    /// One frame of `w` x `h` RGBA pixels, shown for `hundredths` of a second.
    pub fn frame(e: *Encoder, out: *std.Io.Writer, px: []const u8, hundredths: u16) Error!void {
        const n = @as(usize, e.w) * e.h;
        std.debug.assert(px.len >= n * 4);
        e.choose(px[0 .. n * 4]);
        try put(out, &.{ 0x21, 0xF9, 4, 0x04, @truncate(hundredths), @truncate(hundredths >> 8), 0, 0 });
        var head: [10]u8 = .{ 0x2C, 0, 0, 0, 0, 0, 0, 0, 0, 0x87 };
        std.mem.writeInt(u16, head[5..7], @intCast(e.w), .little);
        std.mem.writeInt(u16, head[7..9], @intCast(e.h), .little);
        try put(out, &head);
        for (&e.palette) |*c| try put(out, c);
        try put(out, &.{8});
        e.block_n = 0;
        e.bits = 0;
        e.bits_n = 0;
        // LZW with codes from 9 to 12 bits.
        const clear = 256;
        var next: u16 = 258;
        var size: u5 = 9;
        @memset(&e.keys, std.math.maxInt(u32));
        try e.code(out, clear, size);
        var prefix: u16 = e.at(px, 0);
        for (1..n) |i| {
            const c = e.at(px, i);
            const key = (@as(u32, prefix) << 8) | c;
            var k: usize = ((@as(usize, c) << 5) ^ (@as(usize, prefix) *% 7)) % table;
            while (e.keys[k] != key and e.keys[k] != std.math.maxInt(u32)) k = if (k + 1 == table) 0 else k + 1;
            if (e.keys[k] == key) {
                prefix = e.codes[k];
                continue;
            }
            try e.code(out, prefix, size);
            prefix = c;
            if (next == 4096) {
                try e.code(out, clear, size);
                @memset(&e.keys, std.math.maxInt(u32));
                next = 258;
                size = 9;
                continue;
            }
            e.keys[k] = key;
            e.codes[k] = next;
            // (the reader's table is one entry behind)
            if (next == @as(u16, 1) << @intCast(size) and size < 12) size += 1;
            next += 1;
        }
        try e.code(out, prefix, size);
        try e.code(out, 257, size);
        while (e.bits_n > 0) try e.byte(out);
        if (e.block_n != 0) try e.flush(out);
        try put(out, &.{0});
    }
    pub fn end(_: *Encoder, out: *std.Io.Writer) Error!void {
        try put(out, &.{0x3B});
    }

    fn put(out: *std.Io.Writer, bytes: []const u8) Error!void {
        out.writeAll(bytes) catch return error.WriteFailed;
    }
    fn code(e: *Encoder, out: *std.Io.Writer, v: u16, size: u5) Error!void {
        e.bits |= @as(u32, v) << e.bits_n;
        e.bits_n += size;
        while (e.bits_n >= 8) try e.byte(out);
    }
    fn byte(e: *Encoder, out: *std.Io.Writer) Error!void {
        e.block[e.block_n] = @truncate(e.bits);
        e.block_n += 1;
        e.bits >>= 8;
        e.bits_n -|= 8;
        if (e.block_n == e.block.len) try e.flush(out);
    }
    fn flush(e: *Encoder, out: *std.Io.Writer) Error!void {
        try put(out, &.{@intCast(e.block_n)});
        try put(out, e.block[0..e.block_n]);
        e.block_n = 0;
    }

    /// The palette's place for pixel `i`, with a fine pattern where colours
    /// between two of the palette are wanted.
    fn at(e: *const Encoder, px: []const u8, i: usize) u8 {
        const bayer = [16]i32{ 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 };
        const add = @divTrunc(bayer[((i / e.w) % 4) * 4 + (i % e.w) % 4] - 8, 2);
        var bin: usize = 0;
        for (px[i * 4 ..][0..3]) |v| bin = (bin << 5) | @as(usize, @intCast(std.math.clamp(@as(i32, v) + add, 0, 255) >> 3));
        return e.place[bin];
    }
    fn part(bin: u16, k: usize) u5 {
        return @truncate(bin >> @intCast(10 - 5 * k));
    }
    /// The colours of a frame, halved into 256 boxes.
    fn choose(e: *Encoder, px: []const u8) void {
        @memset(&e.count, 0);
        var i: usize = 0;
        while (i < px.len) : (i += 4) e.count[(@as(usize, px[i] >> 3) << 10) | (@as(usize, px[i + 1] >> 3) << 5) | (px[i + 2] >> 3)] += 1;
        var used: usize = 0;
        for (&e.count, 0..) |n, b| if (n != 0) {
            e.order[used] = @intCast(b);
            used += 1;
        };
        const Box = struct { from: usize, to: usize, sum: u64, wide: u32, side: usize };
        const S = struct {
            fn measure(x: *const Encoder, from: usize, to: usize) Box {
                var lo: [3]u32 = @splat(31);
                var hi: [3]u32 = @splat(0);
                var sum: u64 = 0;
                for (x.order[from..to]) |b| {
                    sum += x.count[b];
                    for (0..3) |k| {
                        lo[k] = @min(lo[k], part(b, k));
                        hi[k] = @max(hi[k], part(b, k));
                    }
                }
                // The eye sees green best, blue least.
                const wide: [3]u32 = .{ (hi[0] -| lo[0]) * 3, (hi[1] -| lo[1]) * 4, (hi[2] -| lo[2]) * 2 };
                const side: usize = if (wide[1] >= wide[0] and wide[1] >= wide[2]) 1 else if (wide[0] >= wide[2]) 0 else 2;
                return .{ .from = from, .to = to, .sum = sum, .wide = wide[side], .side = side };
            }
            fn less(side: usize, a: u16, b: u16) bool {
                return part(a, side) < part(b, side);
            }
        };
        var boxes: [256]Box = undefined;
        boxes[0] = S.measure(e, 0, used);
        var n: usize = 1;
        while (n < boxes.len) {
            var best: usize = 0;
            var most: u64 = 0;
            for (boxes[0..n], 0..) |*b, k| {
                const score = @as(u64, b.wide) * std.math.sqrt(b.sum);
                if (b.to - b.from > 1 and b.wide != 0 and score > most) {
                    most = score;
                    best = k;
                }
            }
            if (most == 0) break;
            const b = boxes[best];
            std.sort.pdq(u16, e.order[b.from..b.to], b.side, S.less);
            var half: u64 = 0;
            var cut = b.from;
            while (cut < b.to - 1) {
                half += e.count[e.order[cut]];
                cut += 1;
                if (half * 2 >= b.sum) break;
            }
            boxes[best] = S.measure(e, b.from, cut);
            boxes[n] = S.measure(e, cut, b.to);
            n += 1;
        }
        @memset(&e.palette, .{ 0, 0, 0 });
        for (boxes[0..n], e.palette[0..n]) |*b, *c| {
            var sum: [3]u64 = @splat(0);
            for (e.order[b.from..b.to]) |x| for (&sum, 0..) |*v, k| {
                v.* += @as(u64, part(x, k)) * e.count[x];
            };
            for (c, sum) |*v, s| v.* = @intCast((s * 255 + b.sum * 31 / 2) / (b.sum * 31));
        }
        // Each colour that can come, with the dither, to its nearest.
        for (&e.place, 0..) |*p, bin| {
            var near = std.mem.zeroes([3]i32);
            for (&near, 0..) |*v, k| v.* = @divTrunc(@as(i32, part(@intCast(bin), k)) * 255, 31);
            var least: i32 = std.math.maxInt(i32);
            for (e.palette[0..n], 0..) |c, k| {
                const dr = near[0] - c[0];
                const dg = near[1] - c[1];
                const db = near[2] - c[2];
                const d = 3 * dr * dr + 4 * dg * dg + 2 * db * db;
                if (d < least) {
                    least = d;
                    p.* = @intCast(k);
                }
            }
        }
    }
};

test "gif: frames that a reader can follow" {
    const t = std.testing;
    const S = struct {
        var e: Encoder = .{};
        var px: [90 * 70 * 4]u8 = undefined;
        var out: [200 << 10]u8 = undefined;
        var back: [90 * 70]u8 = undefined;
        var prefix: [4096]u16 = undefined;
        var last: [4096]u8 = undefined;
        var data: [100 << 10]u8 = undefined;
    };
    var w: std.Io.Writer = .fixed(&S.out);
    try S.e.begin(&w, 90, 70, 0);
    for (0..3) |k| {
        var prng: std.Random.DefaultPrng = .init(k);
        for (0..70) |y| for (0..90) |x| {
            S.px[(y * 90 + x) * 4 ..][0..4].* = if (k == 2) .{ prng.random().int(u8), prng.random().int(u8), prng.random().int(u8), 255 } else .{ @intCast(x * 2), @intCast(y * 3), @intCast(k * 100), 255 };
        };
        try S.e.frame(&w, &S.px, 8);
        // The first frame read back, code by code.
        const all = w.buffered();
        if (k != 0) continue;
        var i: usize = 32 + 8 + 10 + 768 + 1;
        var n: usize = 0;
        while (all[i] != 0) : (i += @as(usize, all[i]) + 1) {
            @memcpy(S.data[n..][0..all[i]], all[i + 1 ..][0..all[i]]);
            n += all[i];
        }
        var bit: usize = 0;
        var size: usize = 9;
        var next: usize = 258;
        var old: ?usize = null;
        var made: usize = 0;
        while (true) {
            var v: usize = 0;
            for (0..size) |b| v |= @as(usize, (S.data[(bit + b) / 8] >> @intCast((bit + b) % 8)) & 1) << @intCast(b);
            bit += size;
            if (v == 257) break;
            if (v == 256) {
                size = 9;
                next = 258;
                old = null;
                continue;
            }
            var c = if (v < next) v else old.?;
            var len: usize = 1;
            while (c >= 258) : (len += 1) c = S.prefix[c];
            const first: u8 = @intCast(c);
            if (v >= next) len += 1;
            if (old) |o| if (next < 4096) {
                S.prefix[next] = @intCast(o);
                S.last[next] = first;
                next += 1;
                if (next == @as(usize, 1) << @intCast(size) and size < 12) size += 1;
            };
            var j = made + len;
            c = v;
            while (c >= 258) : (c = S.prefix[c]) {
                j -= 1;
                S.back[j] = S.last[c];
            }
            S.back[made] = @intCast(c);
            made += len;
            old = v;
        }
        try t.expectEqual(S.back.len, made);
        for (S.back, 0..) |p, q| for (S.e.palette[p], S.px[q * 4 ..][0..3]) |a, b| try t.expect(@abs(@as(i32, a) - b) < 40);
    }
    try S.e.end(&w);
}
