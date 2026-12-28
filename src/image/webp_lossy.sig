//! WebP's pictures with loss: one key frame of VP8, after RFC 6386. Numbers in
//! brackets are its sections. Colours are made as every browser and Pillow
//! make them: chroma between its samples, weighed 9, 3, 3 and 1, and BT.601
//! in fixed point.
//!
//! No heap. Bytes are untrusted: a stream that ends early or contradicts
//! itself is an error.
const std = @import("std");
const tables = @import("vp8_tables");
const Room = @import("webp_lossless.sig").Room;
pub const Error = @import("webp_lossless.sig").Error;

pub const Size = struct { width: u32, height: u32 };
/// From the frame's first ten bytes (9.1).
pub fn sizeOf(data: []const u8) Error!Size {
    if (data.len < 10) return error.Truncated;
    // A key frame that is shown, of a version that there is.
    if (data[0] & 1 != 0 or (data[0] >> 4) & 1 == 0 or (data[0] >> 1) & 7 > 3 or !std.mem.eql(u8, data[3..6], "\x9d\x01\x2a")) return error.Corrupt;
    const size: Size = .{ .width = std.mem.readInt(u16, data[6..8], .little) & 0x3fff, .height = std.mem.readInt(u16, data[8..10], .little) & 0x3fff };
    return if (size.width == 0 or size.height == 0) error.Corrupt else size;
}
/// Bytes `decode` takes from its room.
pub fn workBytes(width: usize, height: usize) usize {
    const across = (width + 15) / 16;
    const down = (height + 15) / 16;
    return (across * 16 + 1) * (down * 16 + 1) + 2 * (across * 8 + 1) * (down * 8 + 1) + across * down + across * (4 + 9) + 8 * 8;
}

/// The arithmetic decoder (7.3). Zeros follow the end.
const Bool = struct {
    data: []const u8,
    at: usize = 0,
    /// The highest 8 of its `8 + more` bits are compared.
    value: u64 = 0,
    more: i32 = -8,
    range: u32 = 255,

    fn read(b: *Bool, chance: u8) u1 {
        while (b.more < 0) {
            const byte: u64 = if (b.at < b.data.len) b.data[b.at] else 0;
            b.at += 1;
            b.value = (b.value << 8) | byte;
            b.more += 8;
        }
        const split = 1 + (((b.range - 1) * chance) >> 8);
        const high = @as(u64, split) << @intCast(b.more);
        const one = b.value >= high;
        if (one) {
            b.value -= high;
            b.range -= split;
        } else b.range = split;
        const shift = @clz(@as(u8, @intCast(b.range)));
        b.range <<= @intCast(shift);
        b.more -= shift;
        return @intFromBool(one);
    }
    fn flag(b: *Bool) bool {
        return b.read(128) == 1;
    }
    fn number(b: *Bool, bits: usize) i32 {
        var x: i32 = 0;
        for (0..bits) |_| x = (x << 1) | b.read(128);
        return x;
    }
    /// Its size, then its sign.
    fn signed(b: *Bool, bits: usize) i32 {
        const x = b.number(bits);
        return if (b.flag()) -x else x;
    }
    fn maybe(b: *Bool, bits: usize) i32 {
        return if (b.flag()) b.signed(bits) else 0;
    }
    fn walk(b: *Bool, tree: []const i8, chances: []const u8) u8 {
        var i: usize = 0;
        while (true) {
            const x = tree[i + b.read(chances[i >> 1])];
            if (x <= 0) return @intCast(-x);
            i = @intCast(x);
        }
    }
    /// The coder's end takes some bytes more than what it says.
    fn over(b: *const Bool) bool {
        return b.at > b.data.len + 3;
    }
};

/// With a line above and a column to the left of the picture.
const Plane = struct {
    px: []u8,
    line: usize,

    fn init(room: *Room, width: usize, height: usize) Error!Plane {
        const p: Plane = .{ .px = try room.take(u8, (width + 1) * (height + 1)), .line = width + 1 };
        // What a block sees beyond the picture (12.2).
        @memset(p.px[0..p.line], 127);
        for (1..height + 1) |y| p.px[y * p.line] = 129;
        return p;
    }
    inline fn at(p: *const Plane, x: usize, y: usize) usize {
        return (y + 1) * p.line + x + 1;
    }
};

const Frame = struct {
    across: usize,
    down: usize,
    y: Plane,
    u: Plane,
    v: Plane,
    chances: [4][8][3][11]u8 = tables.DEFAULT_COEF_PROBS,
    /// Of each segment: for Y, Y2 and chroma, the first coefficient's step and
    /// that of the others.
    steps: [4][3][2]i32 = undefined,
    levels: [4]i32 = undefined,

    fn index(q: i32) usize {
        return @intCast(std.math.clamp(q, 0, 127));
    }
    fn setSteps(f: *Frame, segment: usize, q: i32, more: *const [5]i32) void {
        const dc = &tables.DC_QLOOKUP;
        const ac = &tables.AC_QLOOKUP;
        f.steps[segment] = .{
            .{ dc[index(q + more[0])], ac[index(q)] },
            .{ dc[index(q + more[1])] * 2, @max(8, @divTrunc(ac[index(q + more[2])] * 155, 100)) },
            .{ @min(132, dc[index(q + more[3])]), ac[index(q + more[4])] },
        };
    }

    /// The coefficients of a block from `first` on (13). Where they end.
    fn block(f: *const Frame, b: *Bool, kind: usize, near: usize, first: usize, steps: *const [2]i32, out: *[16]i32) usize {
        const chances = &f.chances[kind];
        var n = first;
        var p = &chances[tables.COEF_BANDS[n]][near];
        if (b.read(p[0]) == 0) return first;
        while (true) {
            while (b.read(p[1]) == 0) {
                n += 1;
                if (n == 16) return 16;
                p = &chances[tables.COEF_BANDS[n]][0];
            }
            const size: i32 = if (b.read(p[2]) == 0) 1 else large(b, p);
            const x = size * steps[@intFromBool(n > 0)];
            out[tables.ZIGZAG[n]] = short(if (b.flag()) -x else x);
            n += 1;
            if (n == 16) return 16;
            p = &chances[tables.COEF_BANDS[n]][if (size == 1) 1 else 2];
            if (b.read(p[0]) == 0) return n;
        }
    }
    fn large(b: *Bool, p: *const [11]u8) i32 {
        if (b.read(p[3]) == 0) return if (b.read(p[4]) == 0) 2 else @as(i32, 3) + b.read(p[5]);
        if (b.read(p[6]) == 0) {
            if (b.read(p[7]) == 0) return @as(i32, 5) + b.read(159);
            const two = @as(i32, b.read(165)) * 2;
            return 7 + two + b.read(145);
        }
        const far = b.read(p[8]);
        const kind = @as(usize, far) * 2 + b.read(p[@as(usize, 9) + far]);
        const own: []const u8 = switch (kind) {
            0 => &tables.CAT3,
            1 => &tables.CAT4,
            2 => &tables.CAT5,
            else => &tables.CAT6,
        };
        var x: i32 = 0;
        for (own) |chance| x = (x << 1) | b.read(chance);
        return x + 3 + (@as(i32, 8) << @intCast(kind));
    }
};
/// The numbers between the steps have 16 bits.
inline fn short(x: i32) i32 {
    return @as(i16, @truncate(x));
}
inline fn pixel(x: i32) u8 {
    return @intCast(std.math.clamp(x, 0, 255));
}

/// The first coefficients of all blocks of Y, from a block of their own (14.3).
fn spread(in: *const [16]i32, out: *[25][16]i32) void {
    var t: [16]i32 = undefined;
    for (0..4) |i| {
        const a = in[i] + in[12 + i];
        const b = in[4 + i] + in[8 + i];
        const c = in[4 + i] - in[8 + i];
        const d = in[i] - in[12 + i];
        t[i] = short(a + b);
        t[4 + i] = short(c + d);
        t[8 + i] = short(a - b);
        t[12 + i] = short(d - c);
    }
    for (0..4) |i| {
        const x = t[i * 4 ..][0..4];
        const a = x[0] + x[3];
        const b = x[1] + x[2];
        const c = x[1] - x[2];
        const d = x[0] - x[3];
        for ([_]i32{ a + b, c + d, a - b, d - c }, 0..) |v, k| out[i * 4 + k][0] = short((v + 3) >> 3);
    }
}
/// Four numbers through the inverse cosine transform (14.4).
inline fn wave(x: [4]i32) [4]i32 {
    const cos = 20091;
    const sin = 35468;
    const a = x[0] + x[2];
    const b = x[0] - x[2];
    const c = ((x[1] * sin) >> 16) - (x[3] + ((x[3] * cos) >> 16));
    const d = x[1] + ((x[1] * cos) >> 16) + ((x[3] * sin) >> 16);
    return .{ a + d, b + c, b - c, a - d };
}
/// Adds what the coefficients make to a block of 4 by 4 pixels.
fn addBlock(p: *const Plane, start: usize, in: *const [16]i32) void {
    var t: [16]i32 = undefined;
    for (0..4) |i| for (wave(.{ in[i], in[4 + i], in[8 + i], in[12 + i] }), 0..) |v, k| {
        t[k * 4 + i] = short(v);
    };
    for (0..4) |y| {
        const row = p.px[start + y * p.line ..][0..4];
        for (row, wave(t[y * 4 ..][0..4].*)) |*o, v| o.* = pixel(o.* + ((v + 4) >> 3));
    }
}

/// A square of 16 or 8 pixels from what is above and left of it (12.2).
fn square(p: *const Plane, x: usize, y: usize, size: usize, mode: u8) void {
    const px = p.px;
    const start = p.at(x, y);
    const above = px[start - p.line ..][0..size];
    switch (mode) {
        tables.DC_PRED => {
            var sum: usize = 0;
            var count: usize = 0;
            if (y > 0) {
                for (above) |v| sum += v;
                count += size;
            }
            if (x > 0) {
                for (0..size) |i| sum += px[start + i * p.line - 1];
                count += size;
            }
            const mean: u8 = if (count == 0) 128 else @intCast((sum + count / 2) / count);
            for (0..size) |i| @memset(px[start + i * p.line ..][0..size], mean);
        },
        tables.V_PRED => for (0..size) |i| @memcpy(px[start + i * p.line ..][0..size], above),
        tables.H_PRED => for (0..size) |i| @memset(px[start + i * p.line ..][0..size], px[start + i * p.line - 1]),
        else => {
            const corner: i32 = px[start - p.line - 1];
            for (0..size) |i| {
                const row = px[start + i * p.line ..][0..size];
                const left = @as(i32, px[start + i * p.line - 1]) - corner;
                for (row, above) |*o, v| o.* = pixel(left + v);
            }
        },
    }
}
/// 4 by 4 pixels (12.3). `more`: the four pixels above and to the right.
fn small(p: *const Plane, start: usize, mode: u8, more: *const [4]u8) void {
    // Around the corner: 4 to the left from the lowest, the corner, 8 above.
    var e: [13]u32 = undefined;
    for (0..4) |i| {
        e[3 - i] = p.px[start + i * p.line - 1];
        e[5 + i] = p.px[start + i - p.line];
        e[9 + i] = more[i];
    }
    e[4] = p.px[start - p.line - 1];
    const E = struct {
        inline fn three(x: *const [13]u32, i: usize) u8 {
            return @intCast((x[i - 1] + 2 * x[i] + x[i + 1] + 2) >> 2);
        }
        inline fn two(x: *const [13]u32, i: usize) u8 {
            return @intCast((x[i] + x[i + 1] + 1) >> 1);
        }
    };
    var out: [4][4]u8 = undefined;
    switch (mode) {
        tables.B_DC_PRED => {
            var sum: u32 = 4;
            for (e[0..4], e[5..9]) |a, b| sum += a + b;
            out = @splat(@splat(@intCast(sum >> 3)));
        },
        tables.B_TM_PRED => for (0..4) |r| for (0..4) |c| {
            out[r][c] = pixel(@as(i32, @intCast(e[3 - r] + e[5 + c])) - @as(i32, @intCast(e[4])));
        },
        tables.B_VE_PRED => for (0..4) |c| for (0..4) |r| {
            out[r][c] = E.three(&e, 5 + c);
        },
        tables.B_HE_PRED => for (0..4) |r| {
            out[r] = @splat(if (r < 3) E.three(&e, 3 - r) else @intCast((e[1] + 3 * e[0] + 2) >> 2));
        },
        // Along the lines down to the left.
        tables.B_LD_PRED => for (0..4) |r| for (0..4) |c| {
            out[r][c] = if (r + c < 6) E.three(&e, 6 + r + c) else @intCast((e[11] + 3 * e[12] + 2) >> 2);
        },
        // Down to the right.
        tables.B_RD_PRED => for (0..4) |r| for (0..4) |c| {
            out[r][c] = E.three(&e, 4 + c - r);
        },
        tables.B_VR_PRED => for (0..4) |r| for (0..4) |c| {
            out[r][c] = if (2 * c + 1 < r) E.three(&e, 5 - r) else if (r % 2 == 0) E.two(&e, 4 + c - r / 2) else E.three(&e, 4 + c - r / 2);
        },
        tables.B_VL_PRED => for (0..4) |r| for (0..4) |c| {
            // The last two do not follow the pattern.
            out[r][c] = if (c == 3 and r > 1) E.three(&e, 8 + r) else if (r % 2 == 0) E.two(&e, 5 + c + r / 2) else E.three(&e, 6 + c + r / 2);
        },
        tables.B_HD_PRED => for (0..4) |r| for (0..4) |c| {
            out[r][c] = if (c > 2 * r + 1) E.three(&e, 3 + c) else if (c % 2 == 0) E.two(&e, 3 + c / 2 - r) else E.three(&e, 4 + c / 2 - r);
        },
        // Up to the right, from the left column alone.
        else => for (0..4) |r| for (0..4) |c| {
            const k = 2 * r + c;
            out[r][c] = if (k > 5) @intCast(e[0]) else if (k == 5) @intCast((e[1] + 3 * e[0] + 2) >> 2) else if (k % 2 == 0) E.two(&e, 2 - k / 2) else E.three(&e, 2 - k / 2);
        },
    }
    for (out, 0..) |row, r| p.px[start + r * p.line ..][0..4].* = row;
}

/// Where edges are smoothed (15). `s` leads across the edge.
const Edge = struct {
    kind: enum { simple, inner, outer },
    limit: i32,
    inside: i32 = 0,
    high: i32 = 0,

    inline fn cut(x: i32) i32 {
        return std.math.clamp(x, -128, 127);
    }
    inline fn put(o: *u8, x: i32) void {
        o.* = @intCast(cut(x) + 128);
    }
    fn run(e: *const Edge, px: []u8, start: usize, along: usize, s: usize, n: usize) void {
        for (0..n) |i| e.one(px, start + i * along, s);
    }
    inline fn one(e: *const Edge, px: []u8, at: usize, s: usize) void {
        const p1 = @as(i32, px[at - 2 * s]) - 128;
        const p0 = @as(i32, px[at - s]) - 128;
        const q0 = @as(i32, px[at]) - 128;
        const q1 = @as(i32, px[at + s]) - 128;
        if (@as(i32, @intCast(@abs(p0 - q0) * 2 + @abs(p1 - q1) / 2)) > e.limit) return;
        var rough = true;
        var p2: i32 = 0;
        var q2: i32 = 0;
        if (e.kind != .simple) {
            const p3 = @as(i32, px[at - 4 * s]) - 128;
            const q3 = @as(i32, px[at + 3 * s]) - 128;
            p2 = @as(i32, px[at - 3 * s]) - 128;
            q2 = @as(i32, px[at + 2 * s]) - 128;
            for ([_]i32{ p3 - p2, p2 - p1, p1 - p0, q3 - q2, q2 - q1, q1 - q0 }) |x| if (@abs(x) > e.inside) return;
            rough = @abs(p1 - p0) > e.high or @abs(q1 - q0) > e.high;
        }
        if (e.kind == .outer and !rough) {
            const w = cut(cut(p1 - q1) + 3 * (q0 - p0));
            const a = (27 * w + 63) >> 7;
            const b = (18 * w + 63) >> 7;
            const c = (9 * w + 63) >> 7;
            put(&px[at], q0 - a);
            put(&px[at - s], p0 + a);
            put(&px[at + s], q1 - b);
            put(&px[at - 2 * s], p1 + b);
            put(&px[at + 2 * s], q2 - c);
            put(&px[at - 3 * s], p2 + c);
            return;
        }
        const w = cut((if (rough) cut(p1 - q1) else 0) + 3 * (q0 - p0));
        const a = cut(w + 4) >> 3;
        put(&px[at], q0 - a);
        put(&px[at - s], p0 + (cut(w + 3) >> 3));
        if (rough) return;
        const half = (a + 1) >> 1;
        put(&px[at + s], q1 - half);
        put(&px[at - 2 * s], p1 + half);
    }
};

/// Level of the filter and, above it, whether a block's own edges are smoothed.
const has_inner = 0x40;

fn smooth(f: *const Frame, marks: []const u8, simple: bool, sharp: i32) void {
    for (0..f.down) |my| for (0..f.across) |mx| {
        const mark = marks[my * f.across + mx];
        const level: i32 = mark & 63;
        if (level == 0) continue;
        var inside = level;
        if (sharp > 0) inside = @min(level >> (if (sharp > 4) 2 else 1), 9 - sharp);
        inside = @max(1, inside);
        const high: i32 = if (level >= 40) 2 else if (level >= 15) 1 else 0;
        const outer: Edge = .{ .kind = if (simple) .simple else .outer, .limit = (level + 2) * 2 + inside, .inside = inside, .high = high };
        const inner: Edge = .{ .kind = if (simple) .simple else .inner, .limit = level * 2 + inside, .inside = inside, .high = high };
        for ([_]*const Plane{ &f.y, &f.u, &f.v }, 0..) |p, k| {
            if (k > 0 and simple) break;
            const size: usize = if (k == 0) 16 else 8;
            const start = p.at(mx * size, my * size);
            // First the edges between columns, then those between rows.
            for ([_][2]usize{ .{ p.line, 1 }, .{ 1, p.line } }, [_]bool{ mx > 0, my > 0 }) |step, has| {
                if (has) outer.run(p.px, start, step[0], step[1], size);
                if (mark & has_inner == 0) continue;
                var i: usize = 4;
                while (i < size) : (i += 4) inner.run(p.px, start + i * step[1], step[0], step[1], size);
            }
        }
    };
}

/// `out` gets red, green, blue and 255 for each pixel.
pub fn decode(data: []const u8, room: *Room, out: []u8) Error!void {
    const size = try sizeOf(data);
    std.debug.assert(out.len == @as(usize, size.width) * size.height * 4);
    const across = (size.width + 15) / 16;
    const down = (size.height + 15) / 16;
    var f: Frame = .{ .across = across, .down = down, .y = try .init(room, across * 16, down * 16), .u = try .init(room, across * 8, down * 8), .v = try .init(room, across * 8, down * 8) };
    const marks = try room.take(u8, across * down);
    // Of the blocks above: how they were made, and whether something was in
    // them. 4 of Y, 2 of each colour, 1 of Y2.
    const modes_above = try room.take([4]u8, across);
    const full_above = try room.take([9]u8, across);
    @memset(modes_above, @as([4]u8, @splat(tables.B_DC_PRED)));
    @memset(full_above, @as([9]u8, @splat(0)));

    // The frame's header (9.2 to 9.11, 19.2).
    const first: usize = (@as(u32, data[0]) | (@as(u32, data[1]) << 8) | (@as(u32, data[2]) << 16)) >> 5;
    const rest = data[10..];
    if (first > rest.len) return error.Truncated;
    var b: Bool = .{ .data = rest[0..first] };
    _ = b.number(2);
    const segments = b.flag();
    var by_map = false;
    var absolute = false;
    var segment_q: [4]i32 = @splat(0);
    var segment_level: [4]i32 = @splat(0);
    var map_chances: [3]u8 = @splat(255);
    if (segments) {
        by_map = b.flag();
        if (b.flag()) {
            absolute = b.flag();
            for (&segment_q) |*x| x.* = b.maybe(7);
            for (&segment_level) |*x| x.* = b.maybe(6);
        }
        if (by_map) for (&map_chances) |*x| if (b.flag()) {
            x.* = @intCast(b.number(8));
        };
    }
    const simple = b.flag();
    const level = b.number(6);
    const sharp = b.number(3);
    // For blocks made from the picture itself, and for those in 16 parts.
    var level_more: [2]i32 = @splat(0);
    if (b.flag() and b.flag()) {
        for (0..8) |i| if (b.flag()) {
            const x = b.signed(6);
            if (i % 4 == 0) level_more[i / 4] = x;
        };
    }
    const parts = @as(usize, 1) << @intCast(b.number(2));
    const q = b.number(7);
    var q_more: [5]i32 = undefined;
    for (&q_more) |*x| x.* = b.maybe(4);
    for (0..4) |i| {
        f.setSteps(i, below(segments, absolute, q, segment_q[i], 127), &q_more);
        f.levels[i] = below(segments, absolute, level, segment_level[i], 63);
    }
    _ = b.flag();
    for (&f.chances, &tables.COEF_UPDATE_PROBS) |*x1, *y1| for (x1, y1) |*x2, *y2| for (x2, y2) |*x3, *y3| for (x3, y3) |*x, y| {
        if (b.read(y) == 1) x.* = @intCast(b.number(8));
    };
    const skips = b.flag();
    const skip_chance: u8 = if (skips) @intCast(b.number(8)) else 0;

    // The coefficients lie in 1 to 8 parts, whose rows take turns (9.5).
    var streams: [8]Bool = undefined;
    var at = first + 3 * (parts - 1);
    if (at > rest.len) return error.Truncated;
    for (streams[0..parts], 0..) |*s, i| {
        const left = rest.len - at;
        const own = if (i + 1 < parts) std.mem.readInt(u24, rest[first + 3 * i ..][0..3], .little) else left;
        if (own > left) return error.Truncated;
        s.* = .{ .data = rest[at..][0..own] };
        at += own;
    }

    for (0..down) |my| {
        const s = &streams[my & (parts - 1)];
        var modes_left: [4]u8 = @splat(tables.B_DC_PRED);
        var full_left: [9]u8 = @splat(0);
        for (0..across, modes_above, full_above) |mx, *modes_up, *full_up| {
            // How the block is made (11).
            const segment: usize = if (!by_map) 0 else if (b.read(map_chances[0]) == 0) b.read(map_chances[1]) else @as(usize, 2) + b.read(map_chances[2]);
            var empty = skips and b.read(skip_chance) == 1;
            const mode = b.walk(&tables.KF_YMODE_TREE, &tables.KF_YMODE_PROB);
            const in_parts = mode == tables.B_PRED;
            var modes: [16]u8 = undefined;
            if (in_parts) {
                for (0..4) |r| for (0..4) |c| {
                    const m = b.walk(&tables.BMODE_TREE, &tables.KF_BMODE_PROB[modes_up[c]][modes_left[r]]);
                    modes[r * 4 + c] = m;
                    modes_up[c] = m;
                    modes_left[r] = m;
                };
            } else {
                const like: u8 = switch (mode) {
                    tables.DC_PRED => tables.B_DC_PRED,
                    tables.V_PRED => tables.B_VE_PRED,
                    tables.H_PRED => tables.B_HE_PRED,
                    else => tables.B_TM_PRED,
                };
                modes_up.* = @splat(like);
                modes_left = @splat(like);
            }
            const color_mode = b.walk(&tables.UV_MODE_TREE, &tables.KF_UV_MODE_PROB);

            // What is added to it (13).
            var c: [25][16]i32 = undefined;
            var full: [24]bool = @splat(false);
            if (empty) {
                @memset(full_up[0..8], 0);
                @memset(full_left[0..8], 0);
                if (!in_parts) {
                    full_up[8] = 0;
                    full_left[8] = 0;
                }
            } else {
                c = @splat(@splat(0));
                const steps = &f.steps[segment];
                var any = false;
                if (!in_parts) {
                    const end = f.block(s, 1, full_up[8] + full_left[8], 0, &steps[1], &c[24]);
                    full_up[8] = @intFromBool(end > 0);
                    full_left[8] = full_up[8];
                    if (end > 0) {
                        any = true;
                        spread(&c[24], &c);
                        full = @as([16]bool, @splat(true)) ++ @as([8]bool, @splat(false));
                    }
                }
                const from: usize = @intFromBool(!in_parts);
                for (0..24) |i| {
                    // Its places in the lists of neighbours.
                    const up, const left = if (i < 16) .{ i % 4, i / 4 } else .{ 4 + (i - 16) / 4 * 2 + i % 2, 4 + (i - 16) / 4 * 2 + (i % 4) / 2 };
                    const start: usize = if (i < 16) from else 0;
                    const end = f.block(s, if (i >= 16) 2 else if (in_parts) 3 else 0, full_up[up] + full_left[left], start, &steps[if (i < 16) 0 else 2], &c[i]);
                    full_up[up] = @intFromBool(end > start);
                    full_left[left] = full_up[up];
                    if (end > start) {
                        any = true;
                        full[i] = true;
                    }
                }
                empty = !any;
            }

            // Its pixels.
            const x = mx * 16;
            const y = my * 16;
            const line = f.y.line;
            if (in_parts) {
                const above = f.y.at(x, y) - line;
                var corner: [4]u8 = @splat(127);
                if (my > 0) corner = if (mx + 1 < across) f.y.px[above + 16 ..][0..4].* else @splat(f.y.px[above + 15]);
                for (modes, 0..) |m, i| {
                    const start = f.y.at(x + (i % 4) * 4, y + i / 4 * 4);
                    const more: [4]u8 = if (i % 4 == 3) corner else f.y.px[start - line + 4 ..][0..4].*;
                    small(&f.y, start, m, &more);
                    if (full[i]) addBlock(&f.y, start, &c[i]);
                }
            } else {
                square(&f.y, x, y, 16, mode);
                for (0..16) |i| if (full[i]) addBlock(&f.y, f.y.at(x + (i % 4) * 4, y + i / 4 * 4), &c[i]);
            }
            for ([_]*const Plane{ &f.u, &f.v }, 0..) |p, k| {
                square(p, x / 2, y / 2, 8, color_mode);
                for (0..4) |i| if (full[16 + k * 4 + i]) addBlock(p, p.at(x / 2 + (i % 2) * 4, y / 2 + i / 2 * 4), &c[16 + k * 4 + i]);
            }

            // How strongly its edges are smoothed (9.3, 9.6).
            const own = f.levels[segment] + level_more[0] + (if (in_parts) level_more[1] else 0);
            marks[my * across + mx] = @as(u8, @intCast(std.math.clamp(own, 0, 63))) | @as(u8, if (empty and !in_parts) 0 else has_inner);
        }
        if (b.over() or s.over()) return error.Truncated;
    }
    if (level > 0) smooth(&f, marks, simple, sharp);
    colors(&f, size.width, size.height, out);
}
/// A number of the frame, or what its segment has instead or more.
fn below(segments: bool, absolute: bool, all: i32, own: i32, most: i32) i32 {
    if (!segments) return all;
    return std.math.clamp(if (absolute) own else all + own, 0, most);
}

fn colors(f: *const Frame, width: usize, height: usize, out: []u8) void {
    const wide = (width + 1) / 2;
    const high = (height + 1) / 2;
    for (0..height) |y| {
        // The nearest line of colours, and the next nearest.
        const near = y / 2;
        const far = if (y % 2 == 1) @min(near + 1, high - 1) else near -| 1;
        const light = f.y.px[f.y.at(0, y)..][0..width];
        var u: [2][]const u8 = undefined;
        var v: [2][]const u8 = undefined;
        for ([_]usize{ near, far }, &u, &v) |row, *a, *b| {
            a.* = f.u.px[f.u.at(0, row)..][0..wide];
            b.* = f.v.px[f.v.at(0, row)..][0..wide];
        }
        const to = out[y * width * 4 ..][0 .. width * 4];
        for (light, 0..) |l, x| {
            const a = x / 2;
            const b = if (x % 2 == 1) @min(a + 1, wide - 1) else a -| 1;
            const blue = weigh(&u, a, b);
            const red = weigh(&v, a, b);
            const s = (@as(i32, l) * 19077) >> 8;
            to[x * 4 ..][0..4].* = .{
                pixel((s + ((red * 26149) >> 8) - 14234) >> 6),
                pixel((s - ((blue * 6419) >> 8) - ((red * 13320) >> 8) + 8708) >> 6),
                pixel((s + ((blue * 33050) >> 8) - 17685) >> 6),
                255,
            };
        }
    }
}
inline fn weigh(rows: *const [2][]const u8, a: usize, b: usize) i32 {
    return @intCast((9 * @as(u32, rows[0][a]) + 3 * @as(u32, rows[0][b]) + 3 * @as(u32, rows[1][a]) + rows[1][b] + 8) >> 4);
}
