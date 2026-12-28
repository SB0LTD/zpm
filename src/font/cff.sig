//! OpenType fonts whose outlines are in a `CFF ` table (cubic curves, Type 2
//! charstrings) into the same font with a `glyf` table (quadratic curves), for
//! readers of TrueType outlines. Every other table stays as it is.
//!
//! After Adobe's Technical Notes 5176 (the Compact Font Format, 16 March 2000)
//! and 5177 (the Type 2 Charstring Format). Hints are left out. A letter made
//! of two others in the old way (`endchar` with four numbers, which OpenType
//! does not have) stays empty. Fonts with a `CFF2` table are not read.
//!
//! No heap: the new font goes to the caller's memory. Bytes are untrusted:
//! every place is looked up within the file, and the work one file can ask for
//! has an end.
const std = @import("std");

pub const Error = error{
    /// Damaged, or no font with a `CFF ` table.
    Invalid,
    /// `out` is too small, or a letter has more points than `Work` holds.
    NoRoom,
};

/// Points of one letter on the way, about 330 KB.
pub const Work = struct {
    points: [most_points]Point,
    ends: [most_contours]u16,

    const most_points = 65535;
    const most_contours = 4096;
};
const Point = struct { x: i16, y: i16, on: bool };

/// Memory that is enough for all but strange fonts.
pub fn roomFor(size: usize) usize {
    return size * 10 + (1 << 20);
}

fn int(comptime T: type, d: []const u8, at: usize) Error!T {
    if (at > d.len or d.len - at < @sizeOf(T)) return error.Invalid;
    return std.mem.readInt(T, d[at..][0..@sizeOf(T)], .big);
}
fn part(d: []const u8, at: usize, len: usize) Error![]const u8 {
    if (at > d.len or len > d.len - at) return error.Invalid;
    return d[at..][0..len];
}

/// A list of pieces of bytes.
const Index = struct {
    d: []const u8 = &.{},
    count: usize = 0,
    size: usize = 1,
    offsets: usize = 0,
    /// Behind its last piece.
    end: usize = 0,

    fn at(d: []const u8, from: usize) Error!Index {
        var x: Index = .{ .d = d, .count = try int(u16, d, from), .end = from + 2 };
        if (x.count == 0) return x;
        x.size = try int(u8, d, from + 2);
        if (x.size < 1 or x.size > 4) return error.Invalid;
        x.offsets = from + 3;
        x.end = x.base() + try x.offset(x.count);
        if (x.end > d.len) return error.Invalid;
        return x;
    }
    /// Offsets count from the byte before the pieces.
    fn base(x: *const Index) usize {
        return x.offsets + (x.count + 1) * x.size - 1;
    }
    fn offset(x: *const Index, i: usize) Error!usize {
        var v: usize = 0;
        for (try part(x.d, x.offsets + i * x.size, x.size)) |b| v = (v << 8) | b;
        return v;
    }
    fn get(x: *const Index, i: usize) Error![]const u8 {
        if (i >= x.count) return error.Invalid;
        const a = try x.offset(i);
        const b = try x.offset(i + 1);
        if (a < 1 or b < a) return error.Invalid;
        return part(x.d, x.base() + a, b - a);
    }
};

/// The whole numbers in front of an operator of a DICT; of the two-byte
/// operators the second byte + 256. Null when it is not there.
fn entry(d: []const u8, wanted: u16, out: []i32) Error!?[]i32 {
    var i: usize = 0;
    var n: usize = 0;
    while (i < d.len) {
        const b = d[i];
        i += 1;
        const v: i32 = switch (b) {
            0...21 => {
                var op: u16 = b;
                if (b == 12) {
                    op = 256 + @as(u16, try int(u8, d, i));
                    i += 1;
                }
                if (op == wanted) return out[0..@min(n, out.len)];
                n = 0;
                continue;
            },
            28 => blk: {
                defer i += 2;
                break :blk try int(i16, d, i);
            },
            29 => blk: {
                defer i += 4;
                break :blk try int(i32, d, i);
            },
            30 => blk: {
                // A number with a point: two signs a byte, 15 is the end.
                while (true) {
                    const x = try int(u8, d, i);
                    i += 1;
                    if (x >> 4 == 15 or x & 15 == 15) break;
                }
                break :blk 0;
            },
            32...246 => @as(i32, b) - 139,
            247...250 => blk: {
                defer i += 1;
                break :blk (@as(i32, b) - 247) * 256 + try int(u8, d, i) + 108;
            },
            251...254 => blk: {
                defer i += 1;
                break :blk -(@as(i32, b) - 251) * 256 - try int(u8, d, i) - 108;
            },
            else => return error.Invalid,
        };
        if (n < out.len) out[n] = v;
        n += 1;
    }
    return null;
}
/// One place in the table that a DICT names.
fn place(d: []const u8, wanted: u16) Error!?usize {
    var v: [1]i32 = undefined;
    const got = try entry(d, wanted, &v) orelse return null;
    if (got.len < 1 or got[0] < 0) return error.Invalid;
    return @intCast(got[0]);
}
/// The pieces that the letters of one DICT share.
fn shared(cff: []const u8, dict: []const u8) Error!Index {
    var v: [2]i32 = undefined;
    const got = try entry(dict, 18, &v) orelse return .{};
    if (got.len < 2 or got[0] < 0 or got[1] < 0) return error.Invalid;
    const from: usize = @intCast(got[1]);
    const private = try part(cff, from, @intCast(got[0]));
    return if (try place(private, 19)) |p| Index.at(cff, from + p) else .{};
}

/// Which DICT a letter belongs to, in fonts that have several.
const Select = struct {
    d: []const u8,
    fn of(s: *const Select, glyph: usize) Error!usize {
        switch (try int(u8, s.d, 0)) {
            0 => return try int(u8, s.d, 1 + glyph),
            3 => {
                const n: usize = try int(u16, s.d, 1);
                // The last one that begins at or before the letter.
                var low: usize = 0;
                var high = n;
                while (low + 1 < high) {
                    const mid = (low + high) / 2;
                    if (try int(u16, s.d, 3 + mid * 3) <= glyph) low = mid else high = mid;
                }
                return try int(u8, s.d, 3 + low * 3 + 2);
            },
            else => return error.Invalid,
        }
    }
};

/// Draws one charstring into `Work`.
const Pen = struct {
    w: *Work,
    global: *const Index,
    local: *const Index = undefined,
    /// Operators the file may still ask for.
    left: *u64,
    stack: [513]f32 = undefined,
    n: usize = 0,
    kept: [32]f32 = @splat(0),
    stems: usize = 0,
    /// The width may stand in front of the first operator.
    wide: bool = true,
    x: f32 = 0,
    y: f32 = 0,
    points: usize = 0,
    contours: usize = 0,
    start: usize = 0,

    fn push(p: *Pen, v: f32) Error!void {
        if (p.n == p.stack.len) return error.Invalid;
        p.stack[p.n] = v;
        p.n += 1;
    }
    fn pop(p: *Pen) Error!f32 {
        if (p.n == 0) return error.Invalid;
        p.n -= 1;
        return p.stack[p.n];
    }
    fn whole(v: f32) Error!i16 {
        // (also what is no number at all)
        if (!(@abs(v) <= 32000)) return error.Invalid;
        return @intFromFloat(@round(v));
    }
    fn mark(p: *Pen, x: f32, y: f32, on: bool) Error!void {
        if (p.points == p.w.points.len) return error.NoRoom;
        p.w.points[p.points] = .{ .x = try whole(x), .y = try whole(y), .on = on };
        p.points += 1;
    }
    fn close(p: *Pen) Error!void {
        const all = p.w.points[p.start..p.points];
        if (all.len == 0) return;
        const first = all[0];
        const last = all[all.len - 1];
        if (all.len > 1 and last.on and last.x == first.x and last.y == first.y) p.points -= 1;
        if (p.points - p.start < 2) {
            p.points = p.start;
            return;
        }
        if (p.contours == p.w.ends.len) return error.NoRoom;
        p.w.ends[p.contours] = @intCast(p.points - 1);
        p.contours += 1;
        p.start = p.points;
    }
    fn move(p: *Pen, dx: f32, dy: f32) Error!void {
        try p.close();
        p.x += dx;
        p.y += dy;
        try p.mark(p.x, p.y, true);
    }
    fn line(p: *Pen, dx: f32, dy: f32) Error!void {
        if (p.points == p.start) try p.mark(p.x, p.y, true);
        p.x += dx;
        p.y += dy;
        try p.mark(p.x, p.y, true);
    }
    /// A cubic curve as so many quadratic ones that they stay within a third
    /// of a unit of it.
    fn curve(p: *Pen, d: [6]f32) Error!void {
        if (p.points == p.start) try p.mark(p.x, p.y, true);
        const x0 = p.x;
        const y0 = p.y;
        const x1 = x0 + d[0];
        const y1 = y0 + d[1];
        const x2 = x1 + d[2];
        const y2 = y1 + d[3];
        const x3 = x2 + d[4];
        const y3 = y2 + d[5];
        p.x = x3;
        p.y = y3;
        // The third difference tells how far one quadratic curve is off:
        // sqrt(3) / 36 of it, and an eighth of that for each halving.
        const ex = x3 - 3 * x2 + 3 * x1 - x0;
        const ey = y3 - 3 * y2 + 3 * y1 - y0;
        const off = @sqrt(ex * ex + ey * ey) * 0.0481125;
        if (!(off < 1e6)) return error.Invalid;
        var parts: usize = 1;
        while (parts < 12 and off > @as(f32, @floatFromInt(parts * parts * parts)) / 3.0) parts += 1;
        const step = 1 / @as(f32, @floatFromInt(parts));
        for (0..parts) |i| {
            const a = @as(f32, @floatFromInt(i)) * step;
            const b = if (i + 1 == parts) 1 else a + step;
            // Its tangents meet where the two inner points say.
            const from = at(x0, x1, x2, x3, a);
            const to = at(x0, x1, x2, x3, b);
            const from_y = at(y0, y1, y2, y3, a);
            const to_y = at(y0, y1, y2, y3, b);
            const third = (b - a) / 3;
            const cx = (3 * (from + slope(x0, x1, x2, x3, a) * third + to - slope(x0, x1, x2, x3, b) * third) - from - to) / 4;
            const cy = (3 * (from_y + slope(y0, y1, y2, y3, a) * third + to_y - slope(y0, y1, y2, y3, b) * third) - from_y - to_y) / 4;
            try p.mark(cx, cy, false);
            try p.mark(to, to_y, true);
        }
    }
    fn at(a: f32, b: f32, c: f32, d: f32, t: f32) f32 {
        const u = 1 - t;
        return u * u * u * a + 3 * u * u * t * b + 3 * u * t * t * c + t * t * t * d;
    }
    fn slope(a: f32, b: f32, c: f32, d: f32, t: f32) f32 {
        const u = 1 - t;
        return 3 * (u * u * (b - a) + 2 * u * t * (c - b) + t * t * (d - c));
    }
    /// The arguments without the width, which only the first operator has.
    fn arguments(p: *Pen, with_width: bool) []const f32 {
        const skip: usize = @intFromBool(p.wide and with_width and p.n > 0);
        p.wide = false;
        return p.stack[skip..p.n];
    }
    fn stem(p: *Pen) void {
        p.stems += p.arguments(p.n % 2 == 1).len / 2;
        p.n = 0;
    }
    /// Curves that start level and end upright, and the other way round.
    fn swing(p: *Pen, level_first: bool) Error!void {
        const a = p.arguments(false);
        var level = level_first;
        var i: usize = 0;
        while (a.len - i >= 4) {
            const last = if (a.len - i == 5) a[i + 4] else 0;
            try p.curve(if (level) .{ a[i], 0, a[i + 1], a[i + 2], last, a[i + 3] } else .{ 0, a[i], a[i + 1], a[i + 2], a[i + 3], last });
            level = !level;
            i += 4;
        }
    }
    fn piece(p: *Pen, from: *const Index) Error![]const u8 {
        const bias: f32 = if (from.count < 1240) 107 else if (from.count < 33900) 1131 else 32768;
        const v = try p.pop() + bias;
        if (!(v >= 0 and v < 65536)) return error.Invalid;
        return from.get(@intFromFloat(v));
    }

    /// True when the letter is finished.
    fn run(p: *Pen, code: []const u8, depth: usize) Error!bool {
        if (depth > 10) return error.Invalid;
        var i: usize = 0;
        while (i < code.len) {
            if (p.left.* == 0) return error.Invalid;
            p.left.* -= 1;
            const b = code[i];
            i += 1;
            switch (b) {
                28 => {
                    try p.push(@floatFromInt(try int(i16, code, i)));
                    i += 2;
                },
                32...246 => try p.push(@floatFromInt(@as(i32, b) - 139)),
                247...250 => {
                    try p.push(@floatFromInt((@as(i32, b) - 247) * 256 + try int(u8, code, i) + 108));
                    i += 1;
                },
                251...254 => {
                    try p.push(@floatFromInt(-(@as(i32, b) - 251) * 256 - try int(u8, code, i) - 108));
                    i += 1;
                },
                255 => {
                    // Sixteen bits behind the point.
                    try p.push(@floatCast(@as(f64, @floatFromInt(try int(i32, code, i))) / 65536));
                    i += 4;
                },
                1, 3, 18, 23 => p.stem(),
                19, 20 => {
                    p.stem();
                    i += (p.stems + 7) / 8;
                },
                21 => {
                    const a = p.arguments(p.n > 2);
                    if (a.len < 2) return error.Invalid;
                    try p.move(a[0], a[1]);
                    p.n = 0;
                },
                22, 4 => {
                    const a = p.arguments(p.n > 1);
                    if (a.len < 1) return error.Invalid;
                    try if (b == 22) p.move(a[0], 0) else p.move(0, a[0]);
                    p.n = 0;
                },
                5 => {
                    const a = p.arguments(false);
                    var k: usize = 0;
                    while (k + 2 <= a.len) : (k += 2) try p.line(a[k], a[k + 1]);
                    p.n = 0;
                },
                6, 7 => {
                    for (p.arguments(false), 0..) |v, k| try if ((k % 2 == 0) == (b == 6)) p.line(v, 0) else p.line(0, v);
                    p.n = 0;
                },
                8, 24, 25 => {
                    const a = p.arguments(false);
                    var k: usize = 0;
                    // Lines in front of the last curve, or one behind them all.
                    if (b == 25) while (k + 8 <= a.len) : (k += 2) try p.line(a[k], a[k + 1]);
                    while (k + 6 <= a.len) : (k += 6) try p.curve(a[k..][0..6].*);
                    if (b == 24 and k + 2 <= a.len) try p.line(a[k], a[k + 1]);
                    p.n = 0;
                },
                26, 27 => {
                    const a = p.arguments(false);
                    var k: usize = (a.len % 4) & 1;
                    var aside: f32 = if (k == 1) a[0] else 0;
                    while (k + 4 <= a.len) : (k += 4) {
                        try p.curve(if (b == 27) .{ a[k], aside, a[k + 1], a[k + 2], a[k + 3], 0 } else .{ aside, a[k], a[k + 1], a[k + 2], 0, a[k + 3] });
                        aside = 0;
                    }
                    p.n = 0;
                },
                30, 31 => {
                    try p.swing(b == 31);
                    p.n = 0;
                },
                10, 29 => {
                    const from = if (b == 10) p.local else p.global;
                    if (try p.run(try p.piece(from), depth + 1)) return true;
                },
                11 => return false,
                14 => {
                    try p.close();
                    return true;
                },
                12 => {
                    const c = try int(u8, code, i);
                    i += 1;
                    try p.escape(c);
                },
                else => return error.Invalid,
            }
        }
        // (a letter without its last operator ends here all the same)
        return false;
    }

    fn escape(p: *Pen, c: u8) Error!void {
        const yes: f32 = 1;
        switch (c) {
            // dotsection, a hint of old
            0 => p.n = 0,
            3 => {
                const v = try p.pop();
                const u = try p.pop();
                try p.push(if (u != 0 and v != 0) yes else 0);
            },
            4 => {
                const v = try p.pop();
                const u = try p.pop();
                try p.push(if (u != 0 or v != 0) yes else 0);
            },
            5 => try p.push(if (try p.pop() == 0) yes else 0),
            9 => try p.push(@abs(try p.pop())),
            10 => try p.push(try p.pop() + try p.pop()),
            11 => {
                const v = try p.pop();
                try p.push(try p.pop() - v);
            },
            12 => {
                const v = try p.pop();
                if (v == 0) return error.Invalid;
                try p.push(try p.pop() / v);
            },
            14 => try p.push(-try p.pop()),
            15 => try p.push(if (try p.pop() == try p.pop()) yes else 0),
            18 => _ = try p.pop(),
            20 => {
                const k = try p.kept_at(try p.pop());
                k.* = try p.pop();
            },
            21 => try p.push((try p.kept_at(try p.pop())).*),
            22 => {
                const v2 = try p.pop();
                const v1 = try p.pop();
                const s2 = try p.pop();
                const s1 = try p.pop();
                try p.push(if (v1 <= v2) s1 else s2);
            },
            // Any number between 0 and 1 will do.
            23 => try p.push(0.5),
            24 => try p.push(try p.pop() * try p.pop()),
            26 => {
                const v = try p.pop();
                if (!(v >= 0)) return error.Invalid;
                try p.push(@sqrt(v));
            },
            27 => {
                const v = try p.pop();
                try p.push(v);
                try p.push(v);
            },
            28 => {
                const v = try p.pop();
                const u = try p.pop();
                try p.push(v);
                try p.push(u);
            },
            29 => {
                const v = try p.pop();
                if (p.n == 0 or !(v < 513)) return error.Invalid;
                const back: usize = if (v < 0) 0 else @intFromFloat(v);
                if (back >= p.n) return error.Invalid;
                try p.push(p.stack[p.n - 1 - back]);
            },
            30 => {
                const j = try p.pop();
                const v = try p.pop();
                if (!(v >= 1 and v <= 513 and @abs(j) < 65536)) return error.Invalid;
                const n: usize = @intFromFloat(v);
                if (n > p.n) return error.Invalid;
                const by: usize = @intCast(@mod(@as(i64, @intFromFloat(j)), @as(i64, @intCast(n))));
                std.mem.rotate(f32, p.stack[p.n - n .. p.n], n - by);
            },
            34...37 => {
                const a = p.arguments(false);
                if (a.len < @as(usize, switch (c) {
                    34 => 7,
                    35 => 12,
                    36 => 9,
                    else => 11,
                })) return error.Invalid;
                switch (c) {
                    34 => {
                        try p.curve(.{ a[0], 0, a[1], a[2], a[3], 0 });
                        try p.curve(.{ a[4], 0, a[5], -a[2], a[6], 0 });
                    },
                    35 => {
                        try p.curve(a[0..6].*);
                        try p.curve(a[6..12].*);
                    },
                    36 => {
                        try p.curve(.{ a[0], a[1], a[2], a[3], a[4], 0 });
                        try p.curve(.{ a[5], 0, a[6], a[7], a[8], -(a[1] + a[3] + a[7]) });
                    },
                    else => {
                        const dx = a[0] + a[2] + a[4] + a[6] + a[8];
                        const dy = a[1] + a[3] + a[5] + a[7] + a[9];
                        try p.curve(a[0..6].*);
                        try p.curve(if (@abs(dx) > @abs(dy)) .{ a[6], a[7], a[8], a[9], a[10], -dy } else .{ a[6], a[7], a[8], a[9], -dx, a[10] });
                    },
                }
                p.n = 0;
            },
            else => return error.Invalid,
        }
    }
    fn kept_at(p: *Pen, v: f32) Error!*f32 {
        if (!(v >= 0 and v < 32)) return error.Invalid;
        return &p.kept[@intFromFloat(v)];
    }
};

const Out = struct {
    o: []u8,
    n: usize = 0,
    fn put(w: *Out, comptime T: type, v: T) Error!void {
        if (w.o.len - w.n < @sizeOf(T)) return error.NoRoom;
        std.mem.writeInt(T, w.o[w.n..][0..@sizeOf(T)], v, .big);
        w.n += @sizeOf(T);
    }
    fn bytes(w: *Out, s: []const u8) Error!void {
        if (w.o.len - w.n < s.len) return error.NoRoom;
        @memcpy(w.o[w.n..][0..s.len], s);
        w.n += s.len;
    }
    fn even(w: *Out) Error!void {
        while (w.n % 4 != 0) try w.put(u8, 0);
    }
};

/// Whether a font has cubic outlines and no others.
pub fn needed(font: []const u8) bool {
    const t = @import("opentype.sig").table;
    return t(font, "glyf") == null and t(font, "CFF ") != null;
}

/// `font` with quadratic outlines, in `out`.
pub fn convert(font: []const u8, out: []u8, w: *Work) Error![]const u8 {
    const count: usize = try int(u16, font, 4);
    if (count == 0 or count > 64) return error.Invalid;
    const Row = struct { tag: [4]u8, at: u32 = 0, len: u32 = 0 };
    var rows: [66]Row = undefined;
    var n: usize = 0;
    var cff: []const u8 = &.{};
    var o: Out = .{ .o = out };
    for (0..count) |i| {
        const e = try part(font, 12 + i * 16, 16);
        const tag = e[0..4].*;
        if (std.mem.eql(u8, &tag, "CFF ")) cff = try part(font, try int(u32, e, 8), try int(u32, e, 12));
        // What only the old outlines need, and what will be new.
        for ([_]*const [4]u8{ "CFF ", "VORG", "glyf", "loca" }) |x| {
            if (std.mem.eql(u8, &tag, x)) break;
        } else {
            rows[n] = .{ .tag = tag };
            n += 1;
        }
    }
    if (cff.len == 0) return error.Invalid;
    rows[n] = .{ .tag = "glyf".* };
    rows[n + 1] = .{ .tag = "loca".* };
    n += 2;
    std.mem.sort(Row, rows[0..n], {}, struct {
        fn less(_: void, a: Row, b: Row) bool {
            return std.mem.order(u8, &a.tag, &b.tag) == .lt;
        }
    }.less);

    // The font inside the table.
    const names = try Index.at(cff, try int(u8, cff, 2));
    const tops = try Index.at(cff, names.end);
    const strings = try Index.at(cff, tops.end);
    const global = try Index.at(cff, strings.end);
    const top = try tops.get(0);
    if (try place(top, 256 + 6)) |kind| if (kind != 2) return error.Invalid;
    const letters = try Index.at(cff, try place(top, 17) orelse return error.Invalid);
    if (letters.count == 0 or letters.count == 65535) return error.Invalid;
    var one: Index = .{};
    var dicts: Index = .{};
    var select: ?Select = null;
    if (try place(top, 256 + 36)) |at| {
        dicts = try Index.at(cff, at);
        const s = try place(top, 256 + 37) orelse return error.Invalid;
        if (s >= cff.len) return error.Invalid;
        select = .{ .d = cff[s..] };
    } else one = try shared(cff, top);

    try o.put(u32, 0x00010000);
    try o.put(u16, @intCast(n));
    const log = std.math.log2_int(usize, n);
    try o.put(u16, @as(u16, 16) << @intCast(log));
    try o.put(u16, log);
    try o.put(u16, @intCast(n * 16 - (@as(usize, 16) << log)));
    const directory = o.n;
    for (0..n * 4) |_| try o.put(u32, 0);
    var head: ?usize = null;
    var maxp: ?usize = null;
    var places: usize = 0;
    var shapes: usize = 0;
    for (rows[0..n]) |*r| {
        // The outlines come last: they grow.
        if (std.mem.eql(u8, &r.tag, "glyf")) continue;
        try o.even();
        r.at = std.math.cast(u32, o.n) orelse return error.NoRoom;
        if (std.mem.eql(u8, &r.tag, "loca")) {
            places = o.n;
            for (0..letters.count + 1) |_| try o.put(u32, 0);
        } else if (std.mem.eql(u8, &r.tag, "maxp")) {
            maxp = o.n;
            // Version 1 has room for what TrueType wants to know.
            try o.put(u32, 0x00010000);
            try o.put(u16, @intCast(letters.count));
            for (0..13) |_| try o.put(u16, 0);
        } else {
            const old = for (0..count) |i| {
                const e = try part(font, 12 + i * 16, 16);
                if (std.mem.eql(u8, e[0..4], &r.tag)) break e;
            } else unreachable;
            if (std.mem.eql(u8, &r.tag, "head")) head = o.n;
            try o.bytes(try part(font, try int(u32, old, 8), try int(u32, old, 12)));
        }
        r.len = @intCast(o.n - r.at);
    }
    try o.even();
    shapes = o.n;
    if (maxp == null) return error.Invalid;
    const h = head orelse return error.Invalid;
    if (o.n - h < 54) return error.Invalid;
    // Places are written long.
    std.mem.writeInt(u16, out[h + 50 ..][0..2], 1, .big);

    var left: u64 = cff.len * 64 + (4 << 20);
    var most_points: usize = 0;
    var most_contours: usize = 0;
    var last_dict: usize = std.math.maxInt(usize);
    for (0..letters.count) |g| {
        if (select) |s| {
            const d = try s.of(g);
            if (d != last_dict) {
                one = try shared(cff, try dicts.get(d));
                last_dict = d;
            }
        }
        var p: Pen = .{ .w = w, .global = &global, .local = &one, .left = &left };
        if (!try p.run(try letters.get(g), 0)) try p.close();
        const at = std.math.cast(u32, o.n - shapes) orelse return error.NoRoom;
        std.mem.writeInt(u32, out[places + g * 4 ..][0..4], at, .big);
        if (p.contours == 0) continue;
        most_points = @max(most_points, p.points);
        most_contours = @max(most_contours, p.contours);
        try shape(&o, w.points[0..p.points], w.ends[0..p.contours]);
    }
    const len = std.math.cast(u32, o.n - shapes) orelse return error.NoRoom;
    std.mem.writeInt(u32, out[places + letters.count * 4 ..][0..4], len, .big);
    const m = out[maxp.?..][0..32];
    std.mem.writeInt(u16, m[6..8], @intCast(most_points), .big);
    std.mem.writeInt(u16, m[8..10], @intCast(most_contours), .big);
    std.mem.writeInt(u16, m[14..16], 1, .big);
    for (rows[0..n], 0..) |*r, i| {
        if (std.mem.eql(u8, &r.tag, "glyf")) r.* = .{ .tag = r.tag, .at = @intCast(shapes), .len = len };
        const e = out[directory + i * 16 ..][0..16];
        e[0..4].* = r.tag;
        std.mem.writeInt(u32, e[8..12], r.at, .big);
        std.mem.writeInt(u32, e[12..16], r.len, .big);
    }
    return out[0..o.n];
}

/// One letter as `glyf` has it.
fn shape(o: *Out, points: []const Point, ends: []const u16) Error!void {
    var box = [4]i16{ 32767, 32767, -32768, -32768 };
    for (points) |p| box = .{ @min(box[0], p.x), @min(box[1], p.y), @max(box[2], p.x), @max(box[3], p.y) };
    try o.put(i16, @intCast(ends.len));
    for (box) |v| try o.put(i16, v);
    for (ends) |e| try o.put(u16, e);
    try o.put(u16, 0);
    var before: Point = .{ .x = 0, .y = 0, .on = true };
    for (points) |p| {
        // (differences of at most 64000 stay whole, as the format counts)
        const x = @as(i32, p.x) - before.x;
        const y = @as(i32, p.y) - before.y;
        try o.put(u8, @as(u8, @intFromBool(p.on)) | flag(x, 0x02, 0x10) | flag(y, 0x04, 0x20));
        before = p;
    }
    before = .{ .x = 0, .y = 0, .on = true };
    for (points) |p| {
        try difference(o, @as(i32, p.x) - before.x);
        before = p;
    }
    before = .{ .x = 0, .y = 0, .on = true };
    for (points) |p| {
        try difference(o, @as(i32, p.y) - before.y);
        before = p;
    }
    try o.even();
}
/// In one byte with its sign apart, not at all, or in two.
fn flag(v: i32, short: u8, same: u8) u8 {
    return if (v == 0) same else if (@abs(v) < 256) short | (if (v > 0) same else 0) else 0;
}
fn difference(o: *Out, v: i32) Error!void {
    if (v == 0) return;
    if (@abs(v) < 256) try o.put(u8, @intCast(@abs(v))) else try o.put(i16, @truncate(v));
}

const Tests = struct {
    const opentype = @import("opentype.sig");
    var work: Work = undefined;
    var file: [4096]u8 = undefined;
    var other: [4096]u8 = undefined;
    var out: [64 << 10]u8 = undefined;

    /// Three letters: nothing, a square with a hint and a width, and a round
    /// one from a shared piece.
    fn font() []const u8 {
        // 107 is the number of the first shared piece: written -107, 0x20.
        const square = "\xef\x95\xef\x01" ++ // 100 10 100 hstem: a width in front
            "\xef\xef\x15" ++ // 100 100 rmoveto
            "\xf8\x88\xf8\x88\xfc\x88\x06" ++ // 500 500 -500 hlineto
            "\x0e";
        const round = "\x8b\x16\x20\x0a\x0e"; // 0 hmoveto, piece 0, endchar
        const piece = "\xef\xef\xef\xef\x1f\x0b"; // 100 100 100 100 hvcurveto, return
        var b: Out = .{ .o = &file };
        const T = struct {
            fn pieces(to: *Out, list: []const []const u8) void {
                to.put(u16, @intCast(list.len)) catch unreachable;
                to.put(u8, 1) catch unreachable;
                var sum: u8 = 1;
                to.put(u8, sum) catch unreachable;
                for (list) |x| {
                    sum += @intCast(x.len);
                    to.put(u8, sum) catch unreachable;
                }
                for (list) |x| to.bytes(x) catch unreachable;
            }
            fn number(to: *Out, v: usize) void {
                to.put(u8, 28) catch unreachable;
                to.put(u16, @intCast(v)) catch unreachable;
            }
        };
        const cut = struct {
            var bytes: [512]u8 = undefined;
        };
        // Twice: the places are known after the first time.
        var letters: usize = 0;
        var private: usize = 0;
        var c: Out = undefined;
        for (0..2) |_| {
            c = .{ .o = &cut.bytes };
            c.bytes("\x01\x00\x04\x01") catch unreachable;
            T.pieces(&c, &.{"a"});
            var dict_bytes: [16]u8 = undefined;
            var dict: Out = .{ .o = &dict_bytes };
            T.number(&dict, letters);
            dict.put(u8, 17) catch unreachable;
            T.number(&dict, 4);
            T.number(&dict, private);
            dict.put(u8, 18) catch unreachable;
            T.pieces(&c, &.{dict_bytes[0..dict.n]});
            c.put(u32, 0) catch unreachable;
            letters = c.n;
            T.pieces(&c, &.{ "\x0e", square, round });
            private = c.n;
            // Its shared pieces begin behind it.
            T.number(&c, 4);
            c.put(u8, 19) catch unreachable;
            T.pieces(&c, &.{piece});
        }
        const cmap = "\x00\x00\x00\x01\x00\x03\x00\x01\x00\x00\x00\x0c" ++ "\x00\x04\x00\x20\x00\x00\x00\x04\x00\x04\x00\x01\x00\x00\x00\x42\xff\xff\x00\x00\x00\x41\xff\xff\xff\xc0\x00\x01\x00\x00\x00\x00";
        const head = "\x00\x01\x00\x00" ++ "\x00" ** 14 ++ "\x03\xe8" ++ "\x00" ** 34;
        const hhea = "\x00\x01\x00\x00\x03\x20\xff\x38" ++ "\x00" ** 26 ++ "\x00\x01";
        const hmtx = "\x02\x58\x00\x00\x00\x00\x00\x00";
        const tables = [_]struct { *const [4]u8, []const u8 }{ .{ "CFF ", cut.bytes[0..c.n] }, .{ "cmap", cmap }, .{ "head", head }, .{ "hhea", hhea }, .{ "hmtx", hmtx }, .{ "maxp", "\x00\x00\x50\x00\x00\x03" } };
        b.bytes("OTTO\x00\x06\x00\x40\x00\x02\x00\x20") catch unreachable;
        var at: u32 = 12 + 16 * tables.len;
        for (tables) |t| {
            b.bytes(t[0]) catch unreachable;
            b.put(u32, 0) catch unreachable;
            b.put(u32, at) catch unreachable;
            b.put(u32, @intCast(t[1].len)) catch unreachable;
            at += @intCast(t[1].len);
        }
        for (tables) |t| b.bytes(t[1]) catch unreachable;
        return file[0..b.n];
    }
    const Matrix = struct {
        a: f32 = 1,
        b: f32 = 0,
        c: f32 = 0,
        d: f32 = 1,
        tx: f32 = 0,
        ty: f32 = 0,
        pub fn mul(x: @This(), _: @This()) @This() {
            return x;
        }
    };
    /// What a reader of TrueType outlines draws.
    const Path = struct {
        xform: Matrix = .{},
        lines: usize = 0,
        curves: usize = 0,
        x: f32 = 0,
        y: f32 = 0,
        area: f32 = 0,
        sx: f32 = 0,
        sy: f32 = 0,
        fn to(p: *Path, x: f32, y: f32) void {
            p.area += (p.x * y - x * p.y) / 2;
            p.x = x;
            p.y = y;
        }
        pub fn moveTo(p: *Path, x: f32, y: f32) void {
            p.x = x;
            p.y = y;
            p.sx = x;
            p.sy = y;
        }
        pub fn lineTo(p: *Path, x: f32, y: f32) void {
            p.lines += 1;
            p.to(x, y);
        }
        pub fn quadTo(p: *Path, cx: f32, cy: f32, x: f32, y: f32) void {
            p.curves += 1;
            const ox = p.x;
            const oy = p.y;
            for (1..17) |i| {
                const t = @as(f32, @floatFromInt(i)) / 16;
                p.to((1 - t) * (1 - t) * ox + 2 * t * (1 - t) * cx + t * t * x, (1 - t) * (1 - t) * oy + 2 * t * (1 - t) * cy + t * t * y);
            }
        }
        pub fn close(p: *Path) void {
            p.to(p.sx, p.sy);
        }
    };
};

test "a font with cubic outlines becomes one with quadratic ones" {
    const T = Tests;
    const from = T.font();
    try std.testing.expect(needed(from));
    const made = try convert(from, &T.out, &T.work);
    try std.testing.expect(!needed(made));
    const f = T.opentype.Font.init(made).?;
    try std.testing.expectEqual(3, f.num_glyphs);
    const square = f.glyphIndex('A');
    try std.testing.expectEqual(1, square);
    try std.testing.expectEqual([4]i16{ 100, 100, 600, 600 }, f.glyphBox(square).?);
    try std.testing.expectEqual(null, f.glyphBox(0));
    var p: T.Path = .{};
    f.outline(square, &p, T.Matrix{}, 0);
    try std.testing.expectEqual(0, p.curves);
    try std.testing.expectApproxEqAbs(250_000, @abs(p.area), 1);
    // From (0, 0) over (100, 0) and (200, 100) to (200, 200), closed with a line.
    p = .{};
    f.outline(f.glyphIndex('B'), &p, T.Matrix{}, 0);
    try std.testing.expect(p.curves >= 1);
    // The area that the cubic curve itself encloses.
    var cubic: f32 = 0;
    var x: f32 = 0;
    var y: f32 = 0;
    for (1..1001) |i| {
        const t = @as(f32, @floatFromInt(i)) / 1000;
        const nx = Pen.at(0, 100, 200, 200, t);
        const ny = Pen.at(0, 0, 100, 200, t);
        cubic += (x * ny - nx * y) / 2;
        x = nx;
        y = ny;
    }
    try std.testing.expectApproxEqAbs(cubic, p.area, 150);
}

test "a font as people have it" {
    const T = Tests;
    // Ostrich Sans Black by The League of Moveable Type (Open Font License).
    const from = @embedFile("samples/OstrichSans-Black.otf");
    const S = struct {
        var out: [256 << 10]u8 = undefined;
        var bad: [16 << 10]u8 = undefined;
    };
    const f = T.opentype.Font.init(try convert(from, &S.out, &T.work)).?;
    for ("AHOSaeo08&") |letter| {
        const g = f.glyphIndex(letter);
        try std.testing.expect(g != 0);
        const box = f.glyphBox(g).?;
        // As tall as a letter is, and no wider than the place it takes.
        const tall = @as(i32, box[3]) - box[1];
        try std.testing.expect(tall > f.units_per_em / 4 and tall < f.units_per_em * 3 / 2);
        try std.testing.expect(box[2] <= @as(i32, f.advance(g)) + f.units_per_em / 10 and box[0] >= -@as(i32, f.units_per_em / 10));
        var p: T.Path = .{};
        f.outline(g, &p, T.Matrix{}, 0);
        try std.testing.expect(@abs(p.area) > 1000);
    }
    var i: usize = 0;
    while (i < from.len) : (i += 13) for ([_]u8{ 0, 0xff, 0x1d }) |v| {
        const bad = S.bad[0..from.len];
        @memcpy(bad, from);
        bad[i] = v;
        if (convert(bad, &S.out, &T.work)) |_| {} else |_| {}
    };
}

test "damaged fonts are refused, and no more than that" {
    const T = Tests;
    const whole = T.font();
    for (0..whole.len) |i| {
        if (convert(whole[0..i], &T.out, &T.work)) |_| {} else |_| {}
        for ([_]u8{ 0, 0xff, 0x1d, 0x0a, whole[i] +% 1 }) |v| {
            const bad = T.other[0..whole.len];
            @memcpy(bad, whole);
            bad[i] = v;
            const made = convert(bad, &T.out, &T.work) catch continue;
            const f = T.opentype.Font.init(made) orelse continue;
            for (0..@min(4, f.num_glyphs)) |g| {
                var p: T.Path = .{};
                f.outline(@intCast(g), &p, T.Matrix{}, 0);
            }
        }
    }
    try std.testing.expectError(error.NoRoom, convert(whole, T.out[0..300], &T.work));
}
