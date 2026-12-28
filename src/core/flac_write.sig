//! Samples of 16 bits to FLAC, written after RFC 9639: blocks of 4096, each
//! channel guessed from the samples before it (a fixed guess or a linear one
//! of up to twelve), two channels also as their middle and difference. Each
//! block takes what needs the fewest bits. No allocator, no platform.
//!
//! A file is `head`, then the frames in their order; `head` is written again
//! over the first one when all samples are known.
const std = @import("std");
const Md5 = std.crypto.hash.Md5;

/// Samples of a channel in a frame; only the last one may have fewer.
pub const block = 4096;
pub const head_bytes = 4 + 4 + 34;
/// No frame is longer: at worst the samples stand as they are.
pub const max_frame = 2 * (block * 17 / 8 + 8) + 32;
const max_order = 12;
/// Bits of a factor of the linear guess, its sign counted in.
const precision = 14;

pub const Encoder = struct {
    rate: u32,
    channels: u32,
    number: u32,
    samples: u64,
    least: u32,
    most: u32,
    sum: Md5,
    /// Left, right, their middle and their difference.
    rows: [4][block]i32,
    plans: [4]Plan,
    left: [block]i32,
    try_: [block]i32,
    slope: [block]f64,

    /// One or two channels. False: FLAC has no such rate.
    pub fn init(e: *Encoder, rate: u32, channels: u32) bool {
        if (rate == 0 or rate >= 1 << 20 or channels < 1 or channels > 2) return false;
        e.rate = rate;
        e.channels = channels;
        e.number = 0;
        e.samples = 0;
        e.least = 0;
        e.most = 0;
        e.sum = .init(.{});
        return true;
    }
    /// The beginning of the file, as far as it is known.
    pub fn head(e: *const Encoder) [head_bytes]u8 {
        var b: [head_bytes]u8 = @splat(0);
        b[0..4].* = "fLaC".*;
        // The last block of facts, and the only one.
        b[4] = 0x80;
        b[7] = 34;
        const s = b[8..];
        std.mem.writeInt(u16, s[0..2], block, .big);
        std.mem.writeInt(u16, s[2..4], block, .big);
        std.mem.writeInt(u24, s[4..7], @intCast(e.least), .big);
        std.mem.writeInt(u24, s[7..10], @intCast(e.most), .big);
        std.mem.writeInt(u64, s[10..18], (@as(u64, e.rate) << 44) | (@as(u64, e.channels - 1) << 41) | (15 << 36) | (e.samples & 0xF_FFFF_FFFF), .big);
        if (e.samples != 0) {
            var sum = e.sum;
            sum.final(s[18..34]);
        }
        return b;
    }
    /// The next frame of the file: `pcm` has the samples of all channels in
    /// turn, at most `block` of each. `out` has `max_frame` bytes.
    pub fn frame(e: *Encoder, pcm: []const i16, out: []u8) []const u8 {
        const n = pcm.len / e.channels;
        std.debug.assert(n != 0 and n <= block and out.len >= max_frame);
        for (pcm) |v| {
            var two: [2]u8 = undefined;
            std.mem.writeInt(i16, &two, v, .little);
            e.sum.update(&two);
        }
        for (0..e.channels) |c| for (e.rows[c][0..n], 0..) |*x, i| {
            x.* = pcm[i * e.channels + c];
        };
        e.plans[0] = e.plan(e.rows[0][0..n], 16);
        var pair: u4 = 0;
        var use = [2]usize{ 0, 1 };
        if (e.channels == 2) {
            for (e.rows[0][0..n], e.rows[1][0..n], e.rows[2][0..n], e.rows[3][0..n]) |l, r, *m, *d| {
                m.* = (l + r) >> 1;
                d.* = l - r;
            }
            e.plans[1] = e.plan(e.rows[1][0..n], 16);
            e.plans[2] = e.plan(e.rows[2][0..n], 16);
            e.plans[3] = e.plan(e.rows[3][0..n], 17);
            pair = 1;
            var best = e.plans[0].bits + e.plans[1].bits;
            for ([_][2]usize{ .{ 0, 3 }, .{ 3, 1 }, .{ 2, 3 } }, [_]u4{ 8, 9, 10 }) |two, how| {
                const bits = e.plans[two[0]].bits + e.plans[two[1]].bits;
                if (bits >= best) continue;
                best = bits;
                pair = how;
                use = two;
            }
        }
        var w: Bits = .{ .out = out };
        // Blocks of one length, counted.
        w.put(0xFFF8, 16);
        w.put(if (n == block) 12 else 7, 4);
        const rate: u4 = switch (e.rate) {
            8000 => 4,
            16000 => 5,
            22050 => 6,
            24000 => 7,
            32000 => 8,
            44100 => 9,
            48000 => 10,
            96000 => 11,
            else => if (e.rate < 1 << 16) 13 else 0,
        };
        w.put(rate, 4);
        w.put(pair, 4);
        w.put(4, 3);
        w.put(0, 1);
        number_(&w, e.number);
        if (n != block) w.put(@intCast(n - 1), 16);
        if (rate == 13) w.put(e.rate, 16);
        w.put(sum8(w.bytes()), 8);
        for (use[0..e.channels]) |k| e.write(&w, e.rows[k][0..n], if (k == 3) 17 else 16, &e.plans[k]);
        w.whole();
        w.put(sum16(w.bytes()), 16);
        const size: u32 = @intCast(w.bytes().len);
        e.least = if (e.number == 0) size else @min(e.least, size);
        e.most = @max(e.most, size);
        e.number += 1;
        e.samples += n;
        return w.bytes();
    }

    const Plan = struct {
        kind: enum { same, plain, fixed, linear } = .plain,
        order: usize = 0,
        shift: u5 = 0,
        factors: [max_order]i32 = @splat(0),
        /// Of the rests: two to the power of `parts` parts.
        parts: u4 = 0,
        bits: u64 = 0,
    };

    fn plan(e: *Encoder, x: []const i32, wide: u6) Plan {
        var p: Plan = .{ .bits = 8 + @as(u64, wide) * x.len };
        for (x[1..]) |v| {
            if (v != x[0]) break;
        } else return .{ .kind = .same, .bits = 8 + @as(u64, wide) };
        // The fixed guess with the smallest rests.
        var sums: [5]u64 = @splat(0);
        if (x.len > 5) {
            var last: [4]i64 = undefined;
            differences(x[0..4], &last);
            for (x[4..], 4..) |_, i| {
                var now: [5]i64 = undefined;
                now[0] = x[i];
                for (1..5) |k| now[k] = now[k - 1] - last[k - 1];
                for (&sums, now) |*s, v| s.* += @abs(v);
                last = now[0..4].*;
            }
            const order = std.mem.findMin(u64, &sums);
            rests(x, .{ .kind = .fixed, .order = order }, e.try_[0..]) catch unreachable;
            const r = parted(e.try_[order..x.len], x.len, order);
            const bits = 8 + @as(u64, wide) * order + 6 + r.bits;
            if (bits < p.bits) p = .{ .kind = .fixed, .order = order, .parts = r.parts, .bits = bits };
        }
        if (x.len > 4 * max_order) {
            var q = e.linear(x) orelse return p;
            rests(x, q, e.try_[0..]) catch return p;
            const r = parted(e.try_[q.order..x.len], x.len, q.order);
            q.parts = r.parts;
            q.bits = 8 + @as(u64, wide) * q.order + 9 + precision * q.order + 6 + r.bits;
            if (q.bits < p.bits) p = q;
        }
        return p;
    }
    /// x[3] and its differences of the first to third order.
    fn differences(x: *const [4]i32, out: *[4]i64) void {
        var d: [4]i64 = undefined;
        for (&d, x) |*a, b| a.* = b;
        out[0] = d[3];
        for (1..4) |k| {
            var i: usize = 3;
            while (i >= k) : (i -= 1) d[i] -= d[i - 1];
            out[k] = d[3];
        }
    }
    /// The factors that leave the least, by Levinson's and Durbin's way from
    /// the samples' likeness to themselves.
    fn linear(e: *Encoder, x: []const i32) ?Plan {
        const n: f64 = @floatFromInt(x.len);
        for (e.slope[0..x.len], x, 0..) |*s, v, i| {
            // Welch's window
            const k = (@as(f64, @floatFromInt(i)) - (n - 1) / 2) / ((n + 1) / 2);
            s.* = @as(f64, @floatFromInt(v)) * (1 - k * k);
        }
        var like: [max_order + 1]f64 = undefined;
        for (&like, 0..) |*l, k| {
            var sum: f64 = 0;
            for (e.slope[k..x.len], e.slope[0 .. x.len - k]) |a, b| sum += a * b;
            l.* = sum;
        }
        if (!(like[0] > 0)) return null;
        var a: [max_order]f64 = @splat(0);
        var err = like[0];
        var best: usize = 0;
        var least = std.math.inf(f64);
        var kept: [max_order]f64 = @splat(0);
        for (0..max_order) |i| {
            var r = like[i + 1];
            for (0..i) |j| r -= a[j] * like[i - j];
            r /= err;
            var next = a;
            next[i] = r;
            for (0..i) |j| next[j] = a[j] - r * a[i - 1 - j];
            a = next;
            err *= 1 - r * r;
            if (!(err > 0)) break;
            // Bits that this many factors are worth.
            const each = @max(0, 0.5 * @log2(err / n * 0.24));
            const bits = each * n + @as(f64, @floatFromInt((i + 1) * (precision + 16)));
            if (bits < least) {
                least = bits;
                best = i + 1;
                kept = a;
            }
        }
        if (best == 0) return null;
        var top: f64 = 0;
        for (kept[0..best]) |v| top = @max(top, @abs(v));
        if (!(top > 0)) return null;
        // The largest factor uses all its bits, and the shift is 0 to 15.
        const shift = std.math.clamp(@as(i32, precision - 1) - 1 - @as(i32, @intFromFloat(@floor(@log2(top)))), 0, 15);
        const scale = std.math.ldexp(@as(f64, 1), shift);
        const limit: f64 = (1 << (precision - 1)) - 1;
        if (top * scale >= limit + 1) return null;
        var p: Plan = .{ .kind = .linear, .order = best, .shift = @intCast(shift) };
        var over: f64 = 0;
        for (kept[0..best], p.factors[0..best]) |v, *f| {
            // What rounding took away goes on to the next one.
            over += v * scale;
            const whole = std.math.clamp(@round(over), -limit, limit);
            over -= whole;
            f.* = @intFromFloat(whole);
        }
        return p;
    }
    /// What the guess leaves over, from sample `order` on.
    fn rests(x: []const i32, p: Plan, out: []i32) error{TooLarge}!void {
        const factors: [4]i64 = switch (p.order) {
            1 => .{ 1, 0, 0, 0 },
            2 => .{ 2, -1, 0, 0 },
            3 => .{ 3, -3, 1, 0 },
            4 => .{ 4, -6, 4, -1 },
            else => @splat(0),
        };
        for (p.order..x.len) |i| {
            var sum: i64 = 0;
            if (p.kind == .fixed) {
                for (0..p.order) |k| sum += factors[k] * x[i - 1 - k];
            } else {
                for (0..p.order) |k| sum += @as(i64, p.factors[k]) * x[i - 1 - k];
                sum >>= p.shift;
            }
            const left = x[i] - sum;
            if (left > 1 << 28 or left < -(1 << 28)) return error.TooLarge;
            out[i] = @intCast(left);
        }
    }

    fn write(e: *Encoder, w: *Bits, x: []const i32, wide: u6, p: *const Plan) void {
        w.put(switch (p.kind) {
            .same => 0,
            .plain => 1,
            .fixed => 8 + @as(u32, @intCast(p.order)),
            .linear => 32 + @as(u32, @intCast(p.order)) - 1,
        } << 1, 8);
        switch (p.kind) {
            .same => return w.signed(x[0], wide),
            .plain => {
                for (x) |v| w.signed(v, wide);
                return;
            },
            else => {},
        }
        for (x[0..p.order]) |v| w.signed(v, wide);
        if (p.kind == .linear) {
            w.put(precision - 1, 4);
            w.put(p.shift, 5);
            for (p.factors[0..p.order]) |f| w.signed(f, precision);
        }
        rests(x, p.*, e.left[0..]) catch unreachable; // (it was tried)
        // Parts with one number each for how their rests are written.
        w.put(1, 2);
        w.put(p.parts, 4);
        const each = x.len >> p.parts;
        var at = p.order;
        for (0..@as(usize, 1) << p.parts) |k| {
            const part = e.left[at .. (k + 1) * each];
            at = (k + 1) * each;
            const rice = riceOf(part);
            w.put(rice.k, 5);
            for (part) |v| {
                const u = folded(v);
                w.zeros(u >> rice.k);
                w.put(1, 1);
                w.put(u & ((@as(u32, 1) << rice.k) - 1), rice.k);
            }
        }
    }
};

/// 0, -1, 1, -2, 2 ... as 0, 1, 2, 3, 4 ...
fn folded(v: i32) u32 {
    return @bitCast((v << 1) ^ (v >> 31));
}
const Rice = struct { k: u5, bits: u64 };
fn riceOf(x: []const i32) Rice {
    if (x.len == 0) return .{ .k = 0, .bits = 0 };
    var sum: u64 = 0;
    for (x) |v| sum += folded(v);
    const mean = sum / x.len;
    const near: u5 = if (mean == 0) 0 else @intCast(@min(28, std.math.log2_int(u64, mean)));
    var best: Rice = .{ .k = near, .bits = std.math.maxInt(u64) };
    var k: u5 = near -| 1;
    while (k <= near + 1) : (k += 1) {
        var bits: u64 = x.len * (@as(u64, k) + 1);
        for (x) |v| bits += folded(v) >> k;
        if (bits < best.bits) best = .{ .k = k, .bits = bits };
    }
    return best;
}
const Parted = struct { parts: u4, bits: u64 };
/// The number of parts that makes the rests shortest.
fn parted(left: []const i32, all: usize, order: usize) Parted {
    var best: Parted = .{ .parts = 0, .bits = std.math.maxInt(u64) };
    var parts: u4 = 0;
    while (parts <= 6) : (parts += 1) {
        const count = @as(usize, 1) << parts;
        if (all % count != 0 or all / count <= order) break;
        const each = all / count;
        var bits: u64 = 0;
        var at: usize = 0;
        for (0..count) |k| {
            const end = (k + 1) * each - order;
            bits += 5 + riceOf(left[at..end]).bits;
            at = end;
        }
        if (bits < best.bits) best = .{ .parts = parts, .bits = bits };
    }
    return best;
}

const Bits = struct {
    out: []u8,
    at: usize = 0,
    held: u64 = 0,
    n: u6 = 0,

    fn put(w: *Bits, v: u32, count: u6) void {
        std.debug.assert(count <= 32 and (count == 32 or v >> @as(u5, @intCast(count)) == 0));
        w.held = (w.held << count) | v;
        w.n += count;
        while (w.n >= 8) {
            w.n -= 8;
            w.out[w.at] = @truncate(w.held >> w.n);
            w.at += 1;
        }
    }
    fn signed(w: *Bits, v: i32, count: u6) void {
        const mask = (@as(u64, 1) << count) - 1;
        w.put(@intCast(@as(u32, @bitCast(v)) & mask), count);
    }
    fn zeros(w: *Bits, count: u32) void {
        var left = count;
        while (left > 0) {
            const n: u6 = @intCast(@min(left, 24));
            w.put(0, n);
            left -= n;
        }
    }
    fn whole(w: *Bits) void {
        if (w.n != 0) w.put(0, 8 - w.n);
    }
    fn bytes(w: *const Bits) []const u8 {
        return w.out[0..w.at];
    }
};
/// Written as UTF-8 writes letters, but up to 31 bits.
fn number_(w: *Bits, v: u32) void {
    if (v < 0x80) return w.put(v, 8);
    var more: u5 = 1;
    while (more < 5 and v >> (@as(u5, 6) * more + (6 - more)) != 0) more += 1;
    const first: u32 = (@as(u32, 0xFF00) >> (more + 1)) & 0xFF;
    w.put(first | (v >> (6 * more)), 8);
    while (more > 0) {
        more -= 1;
        w.put(0x80 | ((v >> (6 * more)) & 0x3F), 8);
    }
}
fn sum8(b: []const u8) u8 {
    var c: u8 = 0;
    for (b) |x| {
        c ^= x;
        for (0..8) |_| c = (c << 1) ^ (if (c & 0x80 != 0) @as(u8, 0x07) else 0);
    }
    return c;
}
const table16 = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]u16 = undefined;
    for (&t, 0..) |*x, i| {
        var c: u16 = @as(u16, @intCast(i)) << 8;
        for (0..8) |_| c = (c << 1) ^ (if (c & 0x8000 != 0) @as(u16, 0x8005) else 0);
        x.* = c;
    }
    break :blk t;
};
fn sum16(b: []const u8) u16 {
    var c: u16 = 0;
    for (b) |x| c = (c << 8) ^ table16[(c >> 8) ^ x];
    return c;
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const T = struct {
    const reader = @import("flac_read");
    var e: Encoder = undefined;
    var out: [200_000]u8 = undefined;
    var back: reader.Samples = undefined;

    fn round(rate: u32, channels: u32, pcm: []const i16) !usize {
        try testing.expect(e.init(rate, channels));
        var at: usize = head_bytes;
        var from: usize = 0;
        while (from < pcm.len) {
            const n: usize = @min(pcm.len - from, block * channels);
            var room: [max_frame]u8 = undefined;
            const f = e.frame(pcm[from..][0..n], &room);
            @memcpy(out[at..][0..f.len], f);
            at += f.len;
            from += n;
        }
        out[0..head_bytes].* = e.head();
        const info = reader.Info.read(out[8..][0..reader.Info.size]).?;
        try testing.expect(info.rate == rate and info.channels == channels and info.bits == 16 and info.samples == pcm.len / channels);
        var b: usize = head_bytes;
        var seen: usize = 0;
        while (b < at) {
            const f = try reader.frame(out[b..at], &info, &back);
            for (0..f.n) |i| for (0..channels) |c| {
                try testing.expectEqual(@as(i64, pcm[seen + i * channels + c]), back[c][i]);
            };
            seen += f.n * channels;
            b += f.size;
        }
        try testing.expectEqual(pcm.len, seen);
        return at;
    }
};
test "flac: every sample comes back, and most sounds are shorter" {
    const S = struct {
        var pcm: [2 * 10_000]i16 = undefined;
    };
    var r = std.Random.DefaultPrng.init(3);
    // Two like tones with a little noise.
    for (0..10_000) |i| {
        const x: f64 = @floatFromInt(i);
        const v = 9000 * @sin(x * 0.03) + 4000 * @sin(x * 0.11);
        S.pcm[2 * i] = @intFromFloat(v + @as(f64, @floatFromInt(r.random().intRangeAtMost(i32, -20, 20))));
        S.pcm[2 * i + 1] = @intFromFloat(v * 0.9);
    }
    const both = try T.round(44_100, 2, &S.pcm);
    try testing.expect(both < 2 * 10_000 * 2 * 6 / 10);
    _ = try T.round(24_000, 1, S.pcm[0..9000]);
    // A rate of its own, a short end, silence, and the worst there is.
    _ = try T.round(40_000, 1, S.pcm[0..4099]);
    _ = try T.round(48_000, 2, S.pcm[0..2]);
    @memset(&S.pcm, 0);
    try testing.expect(try T.round(48_000, 2, &S.pcm) < 200);
    for (&S.pcm) |*v| v.* = r.random().int(i16);
    try testing.expect(try T.round(48_000, 2, &S.pcm) < 2 * 10_000 * 2 + 400);
    for (&S.pcm, 0..) |*v, i| v.* = if (i % 3 == 0) std.math.minInt(i16) else std.math.maxInt(i16);
    _ = try T.round(48_000, 2, &S.pcm);
}
test "flac: numbers of many frames, and the sum of nothing" {
    var b: [8]u8 = undefined;
    for ([_]u32{ 0x7F, 0x80, 0x7FF, 0x800, 0xFFFF, 0x10000, 0x1FFFFF, 0x200000 }, [_]usize{ 1, 2, 2, 3, 3, 4, 4, 5 }) |v, n| {
        var w: Bits = .{ .out = &b };
        number_(&w, v);
        try testing.expectEqual(n, w.at);
    }
    var w: Bits = .{ .out = &b };
    number_(&w, 0x20AC);
    try testing.expectEqualSlices(u8, "\u{20ac}", w.bytes());
}
