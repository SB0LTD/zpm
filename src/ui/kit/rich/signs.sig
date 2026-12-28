//! Mathematical signs drawn from strokes, for those the bundled fonts lack:
//! relations, set and logic operators, harpoons, large operators and the
//! common double-struck letters. They match the weight of the interface font
//! and need no font file.
//!
//! A sign is a short path in hundredths of an em: x from its left edge, y up
//! from the axis (the height of the minus sign). M and L are moves and
//! lines, C a cubic curve, Z closes, O a circle (centre, radius), D a dot.

const std = @import("std");
const math = @import("math.sig");

pub const Sign = struct {
    /// Advance width, and reach above and below the axis, in em.
    advance: f32,
    up: f32,
    down: f32,
    path: []const u8,
    /// Large operators are the small ones, enlarged.
    scale: f32 = 1,
};

const Entry = struct { u21, u8, u8, []const u8 };
const TILDE = "M7 -5C12 12 24 12 32 2C40 -8 52 -8 57 9";
const SLASH = "M44 34L20 -34";
const ELEMENT = "M55 24L32 24C2 24 2 -24 32 -24L55 -24M8 0L52 0";
const OWNS = "M9 24L32 24C62 24 62 -24 32 -24L9 -24M12 0L56 0";
const SUBSET = "M57 23L32 23C2 23 2 -23 32 -23L57 -23";
const SUPSET = "M7 23L32 23C62 23 62 -23 32 -23L7 -23";
const SUBSET_UP = "M57 30L32 30C4 30 4 -10 32 -10L57 -10M8 -24L57 -24";
const SUPSET_UP = "M7 30L32 30C60 30 60 -10 32 -10L7 -10M7 -24L56 -24";
const LESS = "M55 25L9 0L55 -25";
const MORE = "M9 25L55 0L9 -25";
const LESS_UP = "M55 32L9 11L55 -10M9 -24L55 -24";
const MORE_UP = "M9 32L55 11L9 -10M9 -24L55 -24";
const LESS_SLANT = "M55 32L9 11L55 -10M9 -4L55 -25";
const MORE_SLANT = "M9 32L55 11L9 -10M55 -4L9 -25";
const BEFORE = "M54 25C48 8 28 1 9 0C28 -1 48 -8 54 -25";
const AFTER = "M10 25C16 8 36 1 55 0C36 -1 16 -8 10 -25";
const BEFORE_UP = "M54 33C48 18 28 12 9 11C28 10 48 4 54 -11M9 -24L55 -24";
const AFTER_UP = "M10 33C16 18 36 12 55 11C36 10 16 4 10 -11M9 -24L55 -24";
const RIGHT = "M6 0L90 0M72 16L90 0L72 -16";
const PLUS_BOX = "M8 28L64 28L64 -28L8 -28Z";

/// Code point, width, half height, path.
const table = [_]Entry{
    // Sets and logic
    .{ 0x2208, 63, 26, ELEMENT },
    .{ 0x2209, 63, 36, ELEMENT ++ SLASH },
    .{ 0x220B, 63, 26, OWNS },
    .{ 0x220C, 63, 36, OWNS ++ SLASH },
    .{ 0x2282, 64, 25, SUBSET },
    .{ 0x2283, 64, 25, SUPSET },
    .{ 0x2284, 64, 36, SUBSET ++ SLASH },
    .{ 0x2285, 64, 36, SUPSET ++ SLASH },
    .{ 0x2286, 64, 32, SUBSET_UP },
    .{ 0x2287, 64, 32, SUPSET_UP },
    .{ 0x2288, 64, 38, SUBSET_UP ++ "M46 40L18 -36" },
    .{ 0x2289, 64, 38, SUPSET_UP ++ "M46 40L18 -36" },
    .{ 0x228A, 64, 36, SUBSET_UP ++ "M39 -14L25 -36" },
    .{ 0x228B, 64, 36, SUPSET_UP ++ "M39 -14L25 -36" },
    .{ 0x2291, 64, 32, "M57 30L10 30L10 -10L57 -10M8 -24L57 -24" },
    .{ 0x2292, 64, 32, "M7 30L54 30L54 -10L7 -10M7 -24L56 -24" },
    .{ 0x2229, 64, 27, "M9 -27L9 3C9 34 55 34 55 3L55 -27" },
    .{ 0x222A, 64, 27, "M9 27L9 -3C9 -34 55 -34 55 -3L55 27" },
    .{ 0x228E, 64, 27, "M9 27L9 -3C9 -34 55 -34 55 -3L55 27M32 16L32 -10M19 3L45 3" },
    .{ 0x2293, 64, 27, "M9 -27L9 27L55 27L55 -27" },
    .{ 0x2294, 64, 27, "M9 27L9 -27L55 -27L55 27" },
    .{ 0x2227, 64, 27, "M9 -27L32 27L55 -27" },
    .{ 0x2228, 64, 27, "M9 27L32 -27L55 27" },
    .{ 0x2200, 66, 37, "M6 37L33 -36L60 37M15 12L51 12" },
    .{ 0x2203, 58, 37, "M9 37L48 37L48 -36L9 -36M13 1L48 1" },
    .{ 0x2204, 58, 44, "M9 37L48 37L48 -36L9 -36M13 1L48 1M42 46L16 -45" },
    .{ 0x22A2, 66, 34, "M10 33L10 -36M10 -2L58 -2" },
    .{ 0x22A3, 66, 34, "M56 33L56 -36M56 -2L8 -2" },
    .{ 0x22A4, 66, 36, "M7 34L59 34M33 34L33 -36" },
    .{ 0x22A5, 66, 36, "M7 -36L59 -36M33 -36L33 34" },
    .{ 0x27C2, 66, 36, "M7 -36L59 -36M33 -36L33 34" },
    .{ 0x22A8, 66, 34, "M10 33L10 -36M10 9L58 9M10 -12L58 -12" },
    // Relations
    .{ 0x223C, 64, 10, TILDE },
    .{ 0x2241, 64, 26, TILDE ++ "M42 26L22 -26" },
    .{ 0x2243, 64, 20, "M7 5C12 22 24 22 32 12C40 2 52 2 57 19M7 -14L57 -14" },
    .{ 0x2245, 64, 26, "M7 13C12 30 24 30 32 20C40 10 52 10 57 27M7 -4L57 -4M7 -22L57 -22" },
    .{ 0x2247, 64, 34, "M7 13C12 30 24 30 32 20C40 10 52 10 57 27M7 -4L57 -4M7 -22L57 -22M44 36L20 -36" },
    .{ 0x2249, 64, 30, "M7 5C12 22 24 22 32 12C40 2 52 2 57 19M7 -19C12 -2 24 -2 32 -12C40 -22 52 -22 57 -5M43 32L21 -32" },
    .{ 0x2261, 64, 20, "M8 19L56 19M8 0L56 0M8 -19L56 -19" },
    .{ 0x2262, 64, 34, "M8 19L56 19M8 0L56 0M8 -19L56 -19M43 36L21 -36" },
    .{ 0x224D, 64, 20, "M8 22C18 4 46 4 56 22M8 -22C18 -4 46 -4 56 -22" },
    .{ 0x2250, 64, 28, "M8 9L56 9M8 -9L56 -9D32 26 5" },
    .{ 0x2254, 76, 14, "M24 9L70 9M24 -9L70 -9D9 9 5D9 -9 5" },
    .{ 0x225C, 64, 42, "M8 2L56 2M8 -16L56 -16M19 16L45 16L32 40Z" },
    .{ 0x221D, 68, 17, "M61 15C46 15 38 -15 21 -15C3 -15 3 15 21 15C38 15 46 -15 61 -15" },
    .{ 0x226A, 86, 26, "M50 25L8 0L50 -25M78 25L36 0L78 -25" },
    .{ 0x226B, 86, 26, "M8 25L50 0L8 -25M36 25L78 0L36 -25" },
    .{ 0x226E, 64, 36, LESS ++ SLASH },
    .{ 0x226F, 64, 36, MORE ++ SLASH },
    .{ 0x2270, 64, 38, LESS_UP ++ "M46 40L18 -36" },
    .{ 0x2271, 64, 38, MORE_UP ++ "M46 40L18 -36" },
    .{ 0x2A7D, 64, 33, LESS_SLANT },
    .{ 0x2A7E, 64, 33, MORE_SLANT },
    .{ 0x2272, 64, 34, "M55 36L9 16L55 -4M7 -24C12 -10 24 -10 32 -18C40 -26 52 -26 57 -12" },
    .{ 0x2273, 64, 34, "M9 36L55 16L9 -4M7 -24C12 -10 24 -10 32 -18C40 -26 52 -26 57 -12" },
    .{ 0x227A, 64, 26, BEFORE },
    .{ 0x227B, 64, 26, AFTER },
    .{ 0x2AAF, 64, 34, BEFORE_UP },
    .{ 0x2AB0, 64, 34, AFTER_UP },
    .{ 0x2223, 28, 40, "M14 38L14 -40" },
    .{ 0x2224, 32, 40, "M16 38L16 -40M26 12L6 -12" },
    .{ 0x2225, 42, 40, "M12 38L12 -40M30 38L30 -40" },
    .{ 0x2226, 46, 40, "M14 38L14 -40M32 38L32 -40M40 14L6 -14" },
    .{ 0x22C8, 80, 22, "M8 22L8 -22L72 22L72 -22Z" },
    .{ 0x2322, 80, 10, "M8 -9C22 13 58 13 72 -9" },
    .{ 0x2323, 80, 10, "M8 9C22 -13 58 -13 72 9" },
    .{ 0x2234, 64, 22, "D32 17 5D14 -15 5D50 -15 5" },
    .{ 0x2235, 64, 22, "D32 -15 5D14 17 5D50 17 5" },
    // Operators
    .{ 0x2213, 64, 32, "M8 30L56 30M32 18L32 -30M8 -6L56 -6" },
    .{ 0x2216, 48, 36, "M8 34L40 -34" },
    .{ 0x2217, 48, 18, "M24 18L24 -18M8 9L40 -9M8 -9L40 9" },
    .{ 0x2218, 46, 14, "O23 0 13" },
    .{ 0x2219, 32, 8, "D16 0 8" },
    .{ 0x22C5, 28, 6, "D14 0 5.5" },
    .{ 0x22C6, 48, 18, "M24 18L28 5L41 5L31 -3L35 -16L24 -8L13 -16L17 -3L7 5L20 5Z" },
    .{ 0x22C4, 48, 18, "M24 18L41 0L24 -18L7 0Z" },
    // (the bundled font's own circles are larger than the big operators)
    .{ 0x2295, 76, 31, "O38 0 30M38 30L38 -30M8 0L68 0" },
    .{ 0x2296, 76, 31, "O38 0 30M8 0L68 0" },
    .{ 0x2297, 76, 31, "O38 0 30M17 21L59 -21M17 -21L59 21" },
    .{ 0x2298, 76, 31, "O38 0 30M17 -21L59 21" },
    .{ 0x2299, 76, 31, "O38 0 30D38 0 5.5" },
    .{ 0x229E, 72, 29, PLUS_BOX ++ "M36 28L36 -28M8 0L64 0" },
    .{ 0x22A0, 72, 29, PLUS_BOX ++ "M8 28L64 -28M8 -28L64 28" },
    .{ 0x2240, 28, 28, "M9 28C25 14 23 8 14 0C5 -8 3 -14 19 -28" },
    .{ 0x22C9, 72, 24, "M8 24L64 -24M8 -24L64 24M10 24L10 -24" },
    .{ 0x22CA, 72, 24, "M8 24L64 -24M8 -24L64 24M62 24L62 -24" },
    .{ 0x2A3F, 72, 36, "M5 34L27 34M45 34L67 34M16 34L16 -36M56 34L56 -36M5 -36L67 -36" },
    // Others
    .{ 0x2207, 72, 36, "M6 34L66 34L36 -36Z" },
    .{ 0x2220, 70, 32, "M54 30L8 -30L62 -30" },
    .{ 0x2221, 70, 32, "M54 30L8 -30L62 -30M28 -4C38 -10 42 -20 42 -30" },
    .{ 0x22EE, 28, 30, "D14 25 5D14 0 5D14 -25 5" },
    .{ 0x22EF, 96, 6, "D16 0 5D48 0 5D80 0 5" },
    .{ 0x22F1, 88, 28, "D16 22 5D44 0 5D72 -22 5" },
    // Arrows
    .{ 0x21A6, 96, 17, RIGHT ++ "M6 14L6 -14" },
    .{ 0x27FC, 150, 17, "M6 0L144 0M126 16L144 0L126 -16M6 14L6 -14" },
    .{ 0x21A0, 96, 17, RIGHT ++ "M56 16L74 0L56 -16" },
    .{ 0x21BC, 96, 17, "M90 0L6 0L26 16" },
    .{ 0x21BD, 96, 17, "M90 0L6 0L26 -16" },
    .{ 0x21C0, 96, 17, "M6 0L90 0L70 16" },
    .{ 0x21C1, 96, 17, "M6 0L90 0L70 -16" },
    .{ 0x21CC, 96, 24, "M6 7L90 7L70 22M90 -7L6 -7L26 -22" },
    .{ 0x21C4, 96, 30, "M6 14L90 14M75 27L90 14L75 1M90 -14L6 -14M21 -1L6 -14L21 -27" },
    .{ 0x21DD, 96, 17, "M6 0C10 14 16 14 20 0C24 -14 30 -14 34 0C38 14 44 14 48 0L88 0M71 15L88 0L71 -15" },
    .{ 0x21D1, 56, 38, "M20 18L20 -38M36 18L36 -38M6 16L28 38L50 16" },
    .{ 0x21D3, 56, 38, "M20 -18L20 38M36 -18L36 38M6 -16L28 -38L50 -16" },
    // Double-struck letters
    .{ 0x2102, 70, 37, "M60 24C48 42 8 44 8 0C8 -44 48 -42 60 -24M20 29L20 -29" },
    .{ 0x210D, 74, 37, "M10 36L10 -36M21 36L21 -36M53 36L53 -36M64 36L64 -36M21 1L53 1M10 36L21 36M10 -36L21 -36M53 36L64 36M53 -36L64 -36" },
    .{ 0x2115, 74, 37, "M10 -36L10 36L21 36L64 -36L64 36L53 36L53 -18M21 36L21 -36L10 -36" },
    .{ 0x2119, 64, 37, "M10 -36L10 36L36 36C62 36 62 -2 36 -2L21 -2M21 36L21 -36L10 -36" },
    .{ 0x211A, 78, 46, "M38 37C-2 37 -2 -37 38 -37C78 -37 78 37 38 37M21 31L21 -31M42 -20L68 -45" },
    .{ 0x211D, 68, 37, "M10 -36L10 36L36 36C62 36 62 0 36 0L21 0M21 36L21 -36L10 -36M34 0L56 -36L62 -36" },
    .{ 0x2124, 64, 37, "M8 36L56 36L19 -36L58 -36M45 36L8 -36L19 -36" },
    .{ 0x1D53C, 60, 37, "M52 36L10 36L10 -36L52 -36M21 36L21 -36M21 1L46 1" },
    .{ 0x1D53D, 58, 37, "M52 36L10 36L10 -36L21 -36L21 36M21 1L46 1" },
    .{ 0x1D7D9, 44, 37, "M8 24L24 36L24 -36M35 36L35 -36M24 36L35 36M12 -36L44 -36" },
};

const Alias = struct { u21, u21, f32 };
const large = [_]Alias{
    .{ 0x22C0, 0x2227, 1.5 }, .{ 0x22C1, 0x2228, 1.5 }, .{ 0x22C2, 0x2229, 1.5 }, .{ 0x22C3, 0x222A, 1.5 },
    .{ 0x2A00, 0x2299, 1.4 }, .{ 0x2A01, 0x2295, 1.4 }, .{ 0x2A02, 0x2297, 1.4 }, .{ 0x2A04, 0x228E, 1.5 },
    .{ 0x2A06, 0x2294, 1.5 }, .{ 0x2210, 0x2A3F, 1.2 },
};

const SLOTS = 512;
const index = blk: {
    @setEvalBranchQuota(100_000);
    var t: [SLOTS]u8 = @splat(0xFF);
    for (table, 0..) |e, i| {
        var k = hash(e[0]);
        while (t[k] != 0xFF) k = (k + 1) % SLOTS;
        t[k] = i;
    }
    break :blk t;
};
fn hash(cp: u21) usize {
    return ((@as(usize, cp) *% 0x9E37_79B1) >> 7) % SLOTS;
}

pub fn find(cp: u21) ?Sign {
    for (large) |a| if (a[0] == cp) {
        var s = find(a[1]).?;
        s.scale = a[2];
        s.advance *= a[2];
        s.up *= a[2];
        s.down *= a[2];
        return s;
    };
    var k = hash(cp);
    while (index[k] != 0xFF) : (k = (k + 1) % SLOTS) {
        const e = table[index[k]];
        if (e[0] != cp) continue;
        const h = @as(f32, @floatFromInt(e[2])) / 100 + 0.035;
        return .{ .advance = @as(f32, @floatFromInt(e[1])) / 100, .up = h, .down = h, .path = e[3] };
    }
    return null;
}

/// The lines of a sign, one at a time.
pub const Lines = struct {
    s: Sign,
    i: usize = 0,

    pub const Line = struct {
        points: []const math.Point,
        /// A filled dot around the only point.
        dot: f32 = 0,
    };

    /// The next line in em, y down from the axis; `buf` holds its points.
    pub fn next(l: *Lines, buf: *[64]math.Point) ?Line {
        const p = l.s.path;
        var n: usize = 0;
        while (l.i < p.len) {
            const op = p[l.i];
            if (n > 0 and (op == 'M' or op == 'O' or op == 'D')) break;
            l.i += 1;
            switch (op) {
                'M', 'L' => n = push(buf, n, l.point()),
                'Z' => n = push(buf, n, buf[0]),
                'C' => {
                    const a = buf[n - 1];
                    const b = l.point();
                    const c = l.point();
                    const d = l.point();
                    for (1..13) |k| {
                        const u = @as(f32, @floatFromInt(k)) / 12;
                        const v = 1 - u;
                        const w = [4]f32{ v * v * v, 3 * v * v * u, 3 * v * u * u, u * u * u };
                        n = push(buf, n, .{ .x = w[0] * a.x + w[1] * b.x + w[2] * c.x + w[3] * d.x, .y = w[0] * a.y + w[1] * b.y + w[2] * c.y + w[3] * d.y });
                    }
                },
                'O' => {
                    const c = l.point();
                    const r = l.number();
                    for (0..33) |k| {
                        const a = @as(f32, @floatFromInt(k)) * std.math.tau / 32;
                        n = push(buf, n, .{ .x = c.x + r * @cos(a), .y = c.y + r * @sin(a) });
                    }
                    break;
                },
                'D' => {
                    buf[0] = l.point();
                    return .{ .points = buf[0..1], .dot = l.number() };
                },
                else => unreachable,
            }
        }
        return if (n == 0) null else .{ .points = buf[0..n] };
    }

    fn push(buf: *[64]math.Point, n: usize, p: math.Point) usize {
        buf[n] = p;
        return n + 1;
    }
    fn point(l: *Lines) math.Point {
        const x = l.number();
        return .{ .x = x, .y = -l.number() };
    }
    fn number(l: *Lines) f32 {
        const p = l.s.path;
        while (p[l.i] == ' ') l.i += 1;
        const from = l.i;
        while (l.i < p.len and (p[l.i] == '-' or p[l.i] == '.' or std.ascii.isDigit(p[l.i]))) l.i += 1;
        const v = std.fmt.parseFloat(f32, p[from..l.i]) catch unreachable;
        return v / 100 * l.s.scale;
    }
};

test "every sign can be read and stays in its box" {
    var buf: [64]math.Point = undefined;
    for (table) |e| {
        const s = find(e[0]).?;
        try std.testing.expectEqualStrings(e[3], s.path);
        var it: Lines = .{ .s = s };
        var n: usize = 0;
        while (it.next(&buf)) |line| : (n += 1) for (line.points) |p| {
            errdefer std.debug.print("sign {x}: {d} {d}\n", .{ e[0], p.x, p.y });
            try std.testing.expect(p.x >= 0 and p.x <= s.advance and p.y >= -s.up - 0.02 and p.y <= s.down + 0.02);
        };
        try std.testing.expect(n > 0);
    }
    for (large) |a| try std.testing.expect(find(a[0]).?.up > find(a[1]).?.up);
    try std.testing.expect(find('x') == null);
}
