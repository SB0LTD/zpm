//! Brotli (RFC 7932), unpacking only, for fonts in WOFF2 files.
//! brotli.bin holds what the format fixes: the dictionary, the three context
//! tables and the changes of words, as the RFC has them.
const std = @import("std");
const Arena = @import("js").heap.Arena;

const fixed = @embedFile("brotli.bin");
const words = fixed[0..122784];
const lut0 = fixed[122784..][0..256];
const lut1 = fixed[122784 + 256 ..][0..256];
const lut2 = fixed[122784 + 512 ..][0..256];
const changes = fixed[122784 + 768 ..];
const word_bits = [25]u5{ 0, 0, 0, 0, 10, 10, 11, 11, 10, 10, 10, 10, 10, 9, 9, 8, 7, 7, 8, 7, 7, 6, 6, 5, 5 };

pub const Error = error{ Invalid, OutOfMemory };

const Bits = struct {
    d: []const u8,
    i: usize = 0,
    hold: u64 = 0,
    n: u7 = 0,
    fn fill(b: *Bits) void {
        while (b.n <= 56) : (b.n += 8) {
            // (nothing but zeros after the end; how far is watched)
            if (b.i < b.d.len) b.hold |= @as(u64, b.d[b.i]) << @intCast(b.n);
            b.i += 1;
        }
    }
    fn get(b: *Bits, k: u5) u32 {
        if (k == 0) return 0;
        if (b.n < k) b.fill();
        const r: u32 = @intCast(b.hold & ((@as(u64, 1) << k) - 1));
        b.hold >>= k;
        b.n -= k;
        return r;
    }
    fn bad(b: *const Bits) bool {
        return b.i > b.d.len + 16;
    }
    /// The place in d, at the next whole byte.
    fn byte(b: *Bits) usize {
        const at = b.i - b.n / 8;
        b.hold = 0;
        b.n = 0;
        b.i = at;
        return at;
    }
};

/// A prefix code: how many of each length, and the letters in their order.
const Code = struct {
    count: [16]u16,
    letters: []u16,
    fn from(c: *Code, len: []const u8) void {
        c.count = @splat(0);
        for (len) |l| c.count[l] += 1;
        c.count[0] = 0;
        var at: [16]u16 = undefined;
        at[0] = 0;
        var s: u16 = 0;
        for (1..16) |i| {
            at[i] = s;
            s += c.count[i];
        }
        for (len, 0..) |l, i| if (l != 0) {
            c.letters[at[l]] = @intCast(i);
            at[l] += 1;
        };
    }
    fn next(c: *const Code, b: *Bits) Error!u32 {
        if (c.count[0] == 1) return c.letters[0]; // the only one
        if (b.n < 15) b.fill();
        var code: i32 = 0;
        var first: i32 = 0;
        var index: i32 = 0;
        var hold = b.hold;
        for (1..16) |l| {
            code |= @intCast(hold & 1);
            hold >>= 1;
            const n: i32 = c.count[l];
            if (code - n < first) {
                b.hold = hold;
                b.n -= @intCast(l);
                return c.letters[@intCast(index + (code - first))];
            }
            index += n;
            first = (first + n) << 1;
            code <<= 1;
        }
        return error.Invalid;
    }
};

const Reader = struct {
    b: Bits,
    a: *Arena,

    fn code(r: *Reader, size: u32) Error!Code {
        const b = &r.b;
        if (b.bad()) return error.Invalid;
        var c = Code{ .count = @splat(0), .letters = try r.a.alloc(u16, size) };
        var len: [1200]u8 = undefined;
        const l = len[0..size];
        @memset(l, 0);
        const skip = b.get(2);
        if (skip == 1) {
            const n = b.get(2) + 1;
            const wide: u5 = @intCast(32 - @clz(size - 1));
            var s: [4]u32 = undefined;
            for (s[0..n], 0..) |*x, i| {
                x.* = b.get(wide);
                if (x.* >= size) return error.Invalid;
                for (s[0..i]) |y| if (y == x.*) return error.Invalid;
            }
            const how: [4]u8 = switch (n) {
                1 => {
                    c.letters[0] = @intCast(s[0]);
                    c.count[0] = 1;
                    return c;
                },
                2 => .{ 1, 1, 0, 0 },
                3 => .{ 1, 2, 2, 0 },
                else => if (b.get(1) == 1) .{ 1, 2, 3, 3 } else .{ 2, 2, 2, 2 },
            };
            for (s[0..n], how[0..n]) |x, y| l[x] = y;
            c.from(l);
            return c;
        }
        // The lengths of the code that the lengths are written in
        var cl: [18]u8 = @splat(0);
        var space: i32 = 32;
        var many: u32 = 0;
        var only: u16 = 0;
        const order = [18]u8{ 1, 2, 3, 4, 0, 5, 17, 6, 16, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
        for (order[skip..]) |k| {
            const v: u8 = switch (b.get(2)) {
                0 => 0,
                1 => 4,
                2 => 3,
                else => if (b.get(1) == 0) 2 else if (b.get(1) == 0) 1 else 5,
            };
            cl[k] = v;
            if (v == 0) continue;
            many += 1;
            only = k;
            space -= @as(i32, 32) >> @intCast(v);
            if (space <= 0) break;
        }
        if (space < 0 or many == 0 or (many > 1 and space != 0)) return error.Invalid;
        var lm: [18]u16 = undefined;
        var lc = Code{ .count = undefined, .letters = &lm };
        lc.from(&cl);
        if (many == 1) {
            lm[0] = only;
            lc.count[0] = 1;
        }
        var left: i32 = 32768;
        var i: u32 = 0;
        var was: u8 = 8;
        var again: u32 = 0;
        var kind: u32 = 0;
        while (i < size and left > 0) {
            const s = try lc.next(b);
            if (b.bad()) return error.Invalid;
            if (s < 16) {
                l[i] = @intCast(s);
                i += 1;
                again = 0;
                if (s != 0) {
                    was = @intCast(s);
                    left -= @as(i32, 32768) >> @intCast(s);
                }
                continue;
            }
            const before = if (kind == s) again else 0;
            kind = s;
            const wide: u5 = if (s == 16) 2 else 3;
            again = (if (before > 0) (before - 2) << wide else 0) + b.get(wide) + 3;
            const n = again - before;
            if (i + n > size) return error.Invalid;
            if (s == 16) {
                @memset(l[i..][0..n], was);
                left -= @as(i32, @intCast(n)) * (@as(i32, 32768) >> @intCast(was));
            }
            i += n;
        }
        if (left != 0) return error.Invalid;
        c.from(l);
        return c;
    }
    fn codes(r: *Reader, n: u32, size: u32) Error![]Code {
        const l = try r.a.alloc(Code, n);
        for (l) |*c| c.* = try r.code(size);
        return l;
    }
    /// 1 to 256
    fn number(r: *Reader) u32 {
        if (r.b.get(1) == 0) return 1;
        const n: u5 = @intCast(r.b.get(3));
        return 1 + (@as(u32, 1) << n) + r.b.get(n);
    }
    fn map(r: *Reader, m: []u8, trees: u32) Error!void {
        @memset(m, 0);
        if (trees < 2) return;
        const most = if (r.b.get(1) == 0) 0 else r.b.get(4) + 1;
        const c = try r.code(trees + most);
        var i: usize = 0;
        while (i < m.len) {
            const s = try c.next(&r.b);
            if (r.b.bad()) return error.Invalid;
            if (s > most) {
                m[i] = @intCast(s - most);
                i += 1;
            } else if (s == 0) i += 1 else {
                const n = (@as(usize, 1) << @intCast(s)) + r.b.get(@intCast(s));
                if (i + n > m.len) return error.Invalid;
                i += n;
            }
        }
        if (r.b.get(1) == 0) return;
        var front: [256]u8 = undefined;
        for (&front, 0..) |*x, k| x.* = @intCast(k);
        for (m) |*x| {
            const k = x.*;
            const v = front[k];
            x.* = v;
            std.mem.copyBackwards(u8, front[1 .. @as(usize, k) + 1], front[0..k]);
            front[0] = v;
        }
    }
};

/// Letters, commands and distances each come in blocks of kinds.
const Blocks = struct {
    kinds: u32 = 1,
    kind: u32 = 0,
    was: u32 = 1,
    left: u32 = 1 << 28,
    types: Code = undefined,
    counts: Code = undefined,
    fn read(k: *Blocks, r: *Reader) Error!void {
        k.* = .{ .kinds = r.number() };
        if (k.kinds < 2) return;
        k.types = try r.code(k.kinds + 2);
        k.counts = try r.code(26);
        k.left = try k.length(&r.b);
    }
    fn length(k: *Blocks, b: *Bits) Error!u32 {
        const base = [26]u16{ 1, 5, 9, 13, 17, 25, 33, 41, 49, 65, 81, 97, 113, 145, 177, 209, 241, 305, 369, 497, 753, 1265, 2289, 4337, 8433, 16625 };
        const more = [26]u5{ 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 7, 8, 9, 10, 11, 12, 13, 24 };
        const s = try k.counts.next(b);
        return base[s] + b.get(more[s]);
    }
    fn step(k: *Blocks, b: *Bits) Error!void {
        if (k.left == 0) {
            if (k.kinds < 2) return error.Invalid;
            const s = try k.types.next(b);
            const n = switch (s) {
                0 => k.was,
                1 => (k.kind + 1) % k.kinds,
                else => s - 2,
            };
            k.was = k.kind;
            k.kind = n;
            k.left = try k.length(b);
        }
        k.left -= 1;
    }
};

const in_base = [24]u16{ 0, 1, 2, 3, 4, 5, 6, 8, 10, 14, 18, 26, 34, 50, 66, 98, 130, 194, 322, 578, 1090, 2114, 6210, 22594 };
const in_more = [24]u5{ 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 12, 14, 24 };
const copy_base = [24]u16{ 2, 3, 4, 5, 6, 7, 8, 9, 10, 12, 14, 18, 22, 30, 38, 54, 70, 102, 134, 198, 326, 582, 1094, 2118 };
const copy_more = [24]u5{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 8, 9, 10, 24 };

/// Unpacks into `out`; how much of it came.
pub fn unpack(d: []const u8, out: []u8, a: *Arena) Error!usize {
    var r = Reader{ .b = .{ .d = d }, .a = a };
    const b = &r.b;
    const window: usize = (@as(usize, 1) << @intCast(w: {
        if (b.get(1) == 0) break :w 16;
        const n = b.get(3);
        if (n != 0) break :w 17 + n;
        const m = b.get(3);
        if (m == 1) return error.Invalid;
        break :w if (m == 0) 17 else 8 + m;
    })) - 16;
    var at: usize = 0;
    var ring = [4]u32{ 4, 11, 15, 16 }; // the last first
    while (true) {
        const mark = a.used;
        defer a.used = mark;
        const last = b.get(1) == 1;
        if (last and b.get(1) == 1) return at;
        const nibbles = b.get(2) + 4;
        if (nibbles == 7) {
            if (last or b.get(1) != 0) return error.Invalid;
            const n = b.get(@intCast(b.get(2) * 8));
            const from = b.byte();
            const skip: usize = if (n == 0) 0 else n + 1;
            if (from + skip > d.len) return error.Invalid;
            b.i = from + skip;
            continue;
        }
        const len = @as(usize, b.get(@intCast(nibbles * 4))) + 1;
        if (at + len > out.len) return error.Invalid;
        if (!last and b.get(1) == 1) {
            const from = b.byte();
            if (from + len > d.len) return error.Invalid;
            @memcpy(out[at..][0..len], d[from..][0..len]);
            b.i = from + len;
            at += len;
            continue;
        }
        var kl: Blocks = .{};
        var ki: Blocks = .{};
        var kd: Blocks = .{};
        try kl.read(&r);
        try ki.read(&r);
        try kd.read(&r);
        const post: u5 = @intCast(b.get(2));
        const direct = b.get(4) << post;
        const modes = try a.alloc(u8, kl.kinds);
        for (modes) |*m| m.* = @intCast(b.get(2));
        const nl = r.number();
        const ml = try a.alloc(u8, kl.kinds * 64);
        try r.map(ml, nl);
        const nd = r.number();
        const md = try a.alloc(u8, kd.kinds * 4);
        try r.map(md, nd);
        const cl = try r.codes(nl, 256);
        const ci = try r.codes(ki.kinds, 704);
        const cd = try r.codes(nd, 16 + direct + (@as(u32, 48) << post));
        const end = at + len;
        while (at < end) {
            if (b.bad()) return error.Invalid;
            try ki.step(b);
            const s = try ci[ki.kind].next(b);
            const cell = ([11][2]u8{ .{ 0, 0 }, .{ 0, 8 }, .{ 0, 0 }, .{ 0, 8 }, .{ 8, 0 }, .{ 8, 8 }, .{ 0, 16 }, .{ 16, 0 }, .{ 8, 16 }, .{ 16, 8 }, .{ 16, 16 } })[s >> 6];
            const i = cell[0] + ((s >> 3) & 7);
            const c = cell[1] + (s & 7);
            const n_in = @as(usize, in_base[i]) + b.get(in_more[i]);
            const n_copy = @as(usize, copy_base[c]) + b.get(copy_more[c]);
            if (at + n_in > end) return error.Invalid;
            for (0..n_in) |_| {
                try kl.step(b);
                const p1: u8 = if (at > 0) out[at - 1] else 0;
                const p2: u8 = if (at > 1) out[at - 2] else 0;
                const ctx: u32 = switch (modes[kl.kind]) {
                    0 => p1 & 63,
                    1 => p1 >> 2,
                    2 => lut0[p1] | lut1[p2],
                    else => (@as(u32, lut2[p1]) << 3) | lut2[p2],
                };
                out[at] = @intCast(try cl[ml[kl.kind * 64 + ctx]].next(b));
                at += 1;
            }
            if (at == end) break;
            var dist: usize = ring[0];
            var known = true;
            if (s >= 128) {
                try kd.step(b);
                const q = try cd[md[kd.kind * 4 + @min(3, n_copy - 2)]].next(b);
                known = q == 0;
                if (q < 16) {
                    const of = if (q < 4) ring[q] else ring[@intFromBool(q >= 10)];
                    const add = ([16]i8{ 0, 0, 0, 0, -1, 1, -2, 2, -3, 3, -1, 1, -2, 2, -3, 3 })[q];
                    const x = @as(i64, of) + add;
                    if (x <= 0) return error.Invalid;
                    dist = @intCast(x);
                } else if (q < 16 + direct) {
                    dist = q - 15;
                } else {
                    const x = q - direct - 16;
                    const h = x >> post;
                    const wide: u5 = @intCast(1 + (h >> 1));
                    const from = (@as(usize, 2 + (h & 1)) << wide) - 4;
                    dist = ((from + b.get(wide)) << post) + (x & ((@as(u32, 1) << post) - 1)) + direct + 1;
                }
            }
            const far = @min(window, at);
            if (dist <= far) {
                if (at + n_copy > end) return error.Invalid;
                for (0..n_copy) |_| {
                    out[at] = out[at - dist];
                    at += 1;
                }
                if (!known) {
                    std.mem.copyBackwards(u32, ring[1..], ring[0..3]);
                    ring[0] = @intCast(dist);
                }
            } else {
                if (n_copy < 4 or n_copy > 24) return error.Invalid;
                at += try word(n_copy, dist - far - 1, out[at..end]);
            }
        }
        if (last) return at;
    }
}

/// A word of the dictionary, changed in one of 121 ways.
fn word(len: usize, id: usize, out: []u8) Error!usize {
    const bits = word_bits[len];
    var from: usize = 0;
    for (4..len) |l| from += l << word_bits[l];
    var w: [24]u8 = undefined;
    @memcpy(w[0..len], words[from + (id & ((@as(usize, 1) << bits) - 1)) * len ..][0..len]);
    const how = id >> bits;
    if (how > 120) return error.Invalid;
    var i: usize = 0;
    for (0..how) |_| {
        i = std.mem.indexOfScalarPos(u8, changes, i, 0).? + 2;
        i = std.mem.indexOfScalarPos(u8, changes, i, 0).? + 1;
    }
    const pre = std.mem.sliceTo(changes[i..], 0);
    const kind = changes[i + pre.len + 1];
    const post = std.mem.sliceTo(changes[i + pre.len + 2 ..], 0);
    var s: []u8 = w[0..len];
    switch (kind) {
        0 => {},
        1 => _ = upper(s, 0),
        2 => {
            var k: usize = 0;
            while (k < len) k += upper(s, k);
        },
        3...11 => s = s[@min(len, kind - 2)..],
        else => s = s[0 .. len - @min(len, kind - 11)],
    }
    const all = pre.len + s.len + post.len;
    if (all > out.len) return error.Invalid;
    @memcpy(out[0..pre.len], pre);
    @memcpy(out[pre.len..][0..s.len], s);
    @memcpy(out[pre.len + s.len ..][0..post.len], post);
    return all;
}
fn upper(s: []u8, i: usize) usize {
    if (s[i] < 192) {
        if (std.ascii.isLower(s[i])) s[i] ^= 32;
        return 1;
    }
    if (s[i] < 224) {
        if (i + 1 < s.len) s[i + 1] ^= 32;
        return 2;
    }
    if (i + 2 < s.len) s[i + 2] ^= 5;
    return 3;
}

test "words of the dictionary, blocks and copies" {
    // Made with zlib's own brotli.
    const d = "1bba08c01c077663d742b8dc78b584980e0e49036caf936f66722de27387072cdd84104bd5649d2179c8ac5d260928240e71c203e5363e5cfa908732c4e270e25c5e35bd60f3a45acaac933796f628a41d7f1ef2b7aa4b35e2d7d8b7131c7dabd627cc15f0a4a5893d87456fdd64e5b8f406401735b752cf77c3dedcbbdc888d2418639eb4f107c024019ab689ccbdc0661bc47c2063c181b624009627a10d1fc86606d8b64562eb0663bb0bda0e26b00b00edee80ec1962fb2188fd3f98345ab3bd84d12bc2009a34e0250c9c09830469304718fc108644d2d03c61b887206c01";
    var in: [225]u8 = undefined;
    var out: [2235]u8 = undefined;
    var a = Arena{ .region = try @import("js").heap.Region.reserve(16 << 20) };
    defer a.region.release();
    try std.testing.expectEqual(out.len, try unpack(try std.fmt.hexToBytes(&in, d), &out, &a));
    try std.testing.expectEqual(@as(u32, 2554597108), std.hash.Crc32.hash(&out));
}
