//! What a diagram is after its layout: boxes, ovals, polygons, lines and
//! text, in the order they are drawn, with colours that name a part of the
//! diagram (`Ink`) and not a value, so that one layout serves light and dark.
const std = @import("std");
const color = @import("color.sig");

pub const Error = error{TooLarge};

pub const Ink = enum(u8) {
    none, back, node, node_line, text, dim_text, line, label, group, group_line, note, note_line, note_text,
    strong, done, crit, grid,
    c0, c1, c2, c3, c4, c5, c6, c7, c8, c9,
    /// `Color.rgb`.
    own,
};
pub const Color = struct {
    ink: Ink = .none,
    rgb: u24 = 0,
    pub fn slice(i: usize) Color {
        return .{ .ink = @fromBackingInt(@as(u8, @intCast(@backingInt(Ink.c0) + i % 10))) };
    }
    pub fn own(rgb: u24) Color {
        return .{ .ink = .own, .rgb = rgb };
    }
};
pub const none: Color = .{};
pub fn ink(i: Ink) Color {
    return .{ .ink = i };
}

pub const Palette = struct {
    inks: [@typeInfo(Ink).@"enum".field_names.len]u24,
    pub fn get(p: *const Palette, c: Color) u24 {
        return if (c.ink == .own) c.rgb else p.inks[@backingInt(c.ink)];
    }
};
const slices = [10]u24{ 0x5B8FF9, 0x5AD8A6, 0xF6BD16, 0xE8684A, 0x6DC8EC, 0x9270CA, 0xFF9D4D, 0x269A99, 0xFF99C3, 0x8D9DB5 };
pub const light: Palette = .{ .inks = .{ 0, 0xFFFFFF, 0xEEF2FB, 0x7C8DB5, 0x1F2430, 0x5A6275, 0x59637A, 0xFFFFFF, 0xF6F7FA, 0xB9C0CF, 0xFFF6D6, 0xD9BE66, 0x4A3F18, 0xC9D8F8, 0xD5D9E2, 0xF6C6C0, 0xD9DDE6 } ++ slices ++ .{0} };
pub const dark: Palette = .{ .inks = .{ 0, 0x14161B, 0x252A36, 0x7584AB, 0xE8EAF0, 0xA4ABBB, 0x98A2B8, 0x1B1E25, 0x1C2028, 0x444C5E, 0x3A3420, 0x8A7736, 0xF2E8C8, 0x3A4E7E, 0x3A3F4B, 0x7A3833, 0x333946 } ++ slices ++ .{0} };

pub const Point = struct { x: f32, y: f32 };
pub const Dash = enum(u8) { solid, dashed, dotted };
pub const Anchor = enum(u8) { start, middle, end };

pub const Shape = struct {
    pub const Kind = enum(u8) {
        /// x, y, w, h with corners of radius r.
        box,
        /// Middle x, y; w and h are the radii.
        oval,
        /// points[first..][0..count]; seen whole from `hub`.
        area,
        /// points[first..][0..count], not filled.
        line,
        /// text[first..][0..count] on a line whose middle is y.
        text,
    };
    kind: Kind,
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    r: f32 = 0,
    first: u32 = 0,
    count: u32 = 0,
    hub: Point = .{ .x = 0, .y = 0 },
    fill: Color = .{},
    line: Color = .{},
    thick: f32 = 1.25,
    dash: Dash = .solid,
    anchor: Anchor = .middle,
    size: f32 = 14,
    bold: bool = false,
    italic: bool = false,
};

pub const Storage = struct { shapes: []Shape, points: []Point, text: []u8 };

pub fn Room(comptime shapes: usize, comptime points: usize, comptime text: usize) type {
    return struct {
        shapes: [shapes]Shape,
        points: [points]Point,
        text: [text]u8,
        pub fn storage(r: *@This()) Storage {
            return .{ .shapes = &r.shapes, .points = &r.points, .text = &r.text };
        }
    };
}

pub const Measure = struct {
    ctx: *anyopaque,
    width: *const fn (ctx: *anyopaque, text: []const u8, size: f32, bold: bool) f32,

    pub fn of(m: Measure, text: []const u8, size: f32, bold: bool) f32 {
        const w = m.width(m.ctx, text, size, bold);
        return if (std.math.isFinite(w)) std.math.clamp(w, 0, 4000) else 0;
    }
};

pub const Scene = struct {
    s: Storage,
    n: usize = 0,
    n_points: usize = 0,
    n_text: usize = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn init(s: Storage) Scene {
        return .{ .s = s };
    }
    pub fn shapes(c: *const Scene) []const Shape {
        return c.s.shapes[0..c.n];
    }
    pub fn pointsOf(c: *const Scene, s: Shape) []const Point {
        return c.s.points[s.first..][0..s.count];
    }
    pub fn textOf(c: *const Scene, s: Shape) []const u8 {
        return c.s.text[s.first..][0..s.count];
    }

    pub fn add(c: *Scene, s: Shape) Error!void {
        if (c.n == c.s.shapes.len) return error.TooLarge;
        c.s.shapes[c.n] = s;
        c.n += 1;
    }
    pub fn point(c: *Scene, x: f32, y: f32) Error!void {
        if (c.n_points == c.s.points.len) return error.TooLarge;
        c.s.points[c.n_points] = .{ .x = x, .y = y };
        c.n_points += 1;
    }
    /// The points since `first` as a shape.
    pub fn since(c: *Scene, first: usize, like: Shape) Error!void {
        var s = like;
        s.first = @intCast(first);
        s.count = @intCast(c.n_points - first);
        try c.add(s);
    }
    pub fn area(c: *Scene, points: []const Point, hub: Point, like: Shape) Error!void {
        const first = c.n_points;
        for (points) |p| try c.point(p.x, p.y);
        var s = like;
        s.kind = .area;
        s.hub = hub;
        try c.since(first, s);
    }
    pub fn segment(c: *Scene, x0: f32, y0: f32, x1: f32, y1: f32, like: Shape) Error!void {
        const first = c.n_points;
        try c.point(x0, y0);
        try c.point(x1, y1);
        var s = like;
        s.kind = .line;
        try c.since(first, s);
    }
    pub fn write(c: *Scene, x: f32, y: f32, text: []const u8, like: Shape) Error!void {
        if (text.len == 0) return;
        if (c.n_text + text.len > c.s.text.len) return error.TooLarge;
        const first = c.n_text;
        @memcpy(c.s.text[first..][0..text.len], text);
        c.n_text += text.len;
        var s = like;
        s.kind = .text;
        s.x = x;
        s.y = y;
        s.first = @intCast(first);
        s.count = @intCast(text.len);
        try c.add(s);
    }

    /// What was added since: moved by dx, dy.
    pub fn move(c: *Scene, shape: usize, pt: usize, dx: f32, dy: f32) void {
        for (c.s.shapes[shape..c.n]) |*s| {
            s.x += dx;
            s.y += dy;
            s.hub.x += dx;
            s.hub.y += dy;
        }
        for (c.s.points[pt..c.n_points]) |*p| {
            p.x += dx;
            p.y += dy;
        }
    }

    /// The frame around everything drawn so far, moved to begin at `pad`.
    pub fn close(c: *Scene, m: Measure, pad: f32) void {
        var b = [4]f32{ std.math.floatMax(f32), std.math.floatMax(f32), -std.math.floatMax(f32), -std.math.floatMax(f32) };
        for (c.shapes()) |s| {
            const r = c.bounds(s, m);
            b = .{ @min(b[0], r[0]), @min(b[1], r[1]), @max(b[2], r[2]), @max(b[3], r[3]) };
        }
        if (c.n == 0) b = .{ 0, 0, 0, 0 };
        c.move(0, 0, pad - b[0], pad - b[1]);
        c.w = @ceil(b[2] - b[0] + 2 * pad);
        c.h = @ceil(b[3] - b[1] + 2 * pad);
    }
    pub fn bounds(c: *const Scene, s: Shape, m: ?Measure) [4]f32 {
        const t = if (s.line.ink == .none) 0 else s.thick / 2;
        switch (s.kind) {
            .box => return .{ s.x - t, s.y - t, s.x + s.w + t, s.y + s.h + t },
            .oval => return .{ s.x - s.w - t, s.y - s.h - t, s.x + s.w + t, s.y + s.h + t },
            .area, .line => {
                var b = [4]f32{ std.math.floatMax(f32), std.math.floatMax(f32), -std.math.floatMax(f32), -std.math.floatMax(f32) };
                for (c.pointsOf(s)) |p| b = .{ @min(b[0], p.x - t), @min(b[1], p.y - t), @max(b[2], p.x + t), @max(b[3], p.y + t) };
                return b;
            },
            .text => {
                const w = if (m) |x| x.of(c.textOf(s), s.size, s.bold) else s.size * 0.7 * @as(f32, @floatFromInt(s.count));
                const x = switch (s.anchor) { .start => s.x, .middle => s.x - w / 2, .end => s.x - w };
                return .{ x, s.y - s.size * 0.7, x + w, s.y + s.size * 0.7 };
            },
        }
    }
};

// ── SVG ─────────────────────────────────────────────────────────────────────

const Out = struct {
    buf: []u8,
    n: usize = 0,
    full: bool = false,

    fn put(o: *Out, s: []const u8) void {
        if (o.full or o.n + s.len > o.buf.len) {
            o.full = true;
            return;
        }
        @memcpy(o.buf[o.n..][0..s.len], s);
        o.n += s.len;
    }
    fn print(o: *Out, comptime f: []const u8, args: anytype) void {
        if (o.full) return;
        const s = std.fmt.bufPrint(o.buf[o.n..], f, args) catch {
            o.full = true;
            return;
        };
        o.n += s.len;
    }
    fn escaped(o: *Out, s: []const u8) void {
        for (s) |c| switch (c) {
            '<' => o.put("&lt;"),
            '>' => o.put("&gt;"),
            '&' => o.put("&amp;"),
            '"' => o.put("&quot;"),
            0...8, 11...31 => o.put(" "),
            else => o.put(&.{c}),
        };
    }
    fn paint(o: *Out, p: *const Palette, s: Shape) void {
        if (s.fill.ink == .none or s.kind == .line) o.put(" fill=\"none\"") else o.print(" fill=\"#{x:0>6}\"", .{p.get(s.fill)});
        if (s.line.ink != .none) {
            o.print(" stroke=\"#{x:0>6}\" stroke-width=\"{d:.2}\" stroke-linejoin=\"round\"", .{ p.get(s.line), s.thick });
            switch (s.dash) {
                .solid => {},
                .dashed => o.put(" stroke-dasharray=\"6 4\""),
                .dotted => o.put(" stroke-dasharray=\"2 3\""),
            }
        }
        o.put("/>\n");
    }
};

/// The scene as an SVG file on its own background. Null when `out` is too small.
pub fn toSvg(c: *const Scene, p: *const Palette, out: []u8) ?[]const u8 {
    var o: Out = .{ .buf = out };
    o.print("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"{d:.0}\" height=\"{d:.0}\" viewBox=\"0 0 {d:.0} {d:.0}\" font-family=\"Segoe UI, Arial, sans-serif\">\n<rect width=\"100%\" height=\"100%\" fill=\"#{x:0>6}\"/>\n", .{ c.w, c.h, c.w, c.h, p.get(ink(.back)) });
    for (c.shapes()) |s| switch (s.kind) {
        .box => {
            o.print("<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"{d:.1}\"", .{ s.x, s.y, s.w, s.h, @min(s.r, @min(s.w, s.h) / 2) });
            o.paint(p, s);
        },
        .oval => {
            o.print("<ellipse cx=\"{d:.1}\" cy=\"{d:.1}\" rx=\"{d:.1}\" ry=\"{d:.1}\"", .{ s.x, s.y, s.w, s.h });
            o.paint(p, s);
        },
        .area, .line => {
            o.put(if (s.kind == .area) "<polygon points=\"" else "<polyline points=\"");
            for (c.pointsOf(s), 0..) |q, i| o.print("{s}{d:.1},{d:.1}", .{ if (i == 0) "" else " ", q.x, q.y });
            o.put("\"");
            o.paint(p, s);
        },
        .text => {
            o.print("<text x=\"{d:.1}\" y=\"{d:.1}\" font-size=\"{d:.1}\" text-anchor=\"{s}\" fill=\"#{x:0>6}\"{s}{s}>", .{ s.x, s.y + s.size * 0.35, s.size, @tagName(s.anchor), p.get(s.fill), if (s.bold) " font-weight=\"600\"" else "", if (s.italic) " font-style=\"italic\"" else "" });
            o.escaped(c.textOf(s));
            o.put("</text>\n");
        },
    };
    o.put("</svg>\n");
    return if (o.full) null else out[0..o.n];
}

// ── Labels ──────────────────────────────────────────────────────────────────

/// Text of a node or an edge, cut into lines. The lines lie in `Labels`.
pub const Label = struct {
    first: u32 = 0,
    count: u32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    size: f32 = 14,
    bold: bool = false,

    pub fn pitch(l: Label) f32 {
        return @round(l.size * 1.4);
    }
};

pub fn LabelsOf(comptime max_lines: usize, comptime max_text: usize) type {
    return struct {
        const Self = @This();
        const Line = struct { at: u32, len: u32 };
        lines: [max_lines]Line,
        n: usize,
        text: [max_text]u8,
        n_text: usize,

        pub fn reset(l: *Self) void {
            l.n = 0;
            l.n_text = 0;
        }

        fn char(l: *Self, c: u8) Error!void {
            if (l.n_text == max_text) return error.TooLarge;
            l.text[l.n_text] = c;
            l.n_text += 1;
        }

        /// Reads line marks (`<br>`, `\n` as two characters), entities and
        /// the marks of bold and italic, and breaks lines wider than `room`.
        pub fn make(l: *Self, m: Measure, raw: []const u8, size: f32, bold: bool, room: f32) Error!Label {
            var out: Label = .{ .first = @intCast(l.n), .size = size, .bold = bold };
            var s = std.mem.trim(u8, raw, " \t\r\n");
            if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') s = s[1 .. s.len - 1];
            const rich = s.len >= 2 and s[0] == '`' and s[s.len - 1] == '`';
            if (rich) s = s[1 .. s.len - 1];
            var from = l.n_text;
            var i: usize = 0;
            while (i < s.len) {
                const c = s[i];
                if (c == '\n' or (c == '\\' and i + 1 < s.len and s[i + 1] == 'n')) {
                    try l.wrap(m, &out, from, room);
                    from = l.n_text;
                    i += if (c == '\n') 1 else 2;
                    continue;
                }
                if (c == '<') {
                    const e = std.mem.findScalarPos(u8, s, i, '>');
                    if (e) |end| {
                        const tag = std.mem.trim(u8, s[i + 1 .. end], " /");
                        if (std.ascii.eqlIgnoreCase(tag, "br")) {
                            try l.wrap(m, &out, from, room);
                            from = l.n_text;
                            i = end + 1;
                            continue;
                        }
                        // (only the tags of text are left out)
                        const word = tag[0 .. std.mem.findAny(u8, tag, " \t\n") orelse tag.len];
                        for ([_][]const u8{ "b", "i", "u", "em", "strong", "small", "span", "sub", "sup", "code", "p", "div" }) |t| {
                            if (std.ascii.eqlIgnoreCase(word, t)) break;
                        } else {
                            try l.char(c);
                            i += 1;
                            continue;
                        }
                        i = end + 1;
                        continue;
                    }
                }
                if (c == '#' or c == '&') if (entity(s[i..])) |e| {
                    var b: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(e.cp, &b) catch 0;
                    for (b[0..n]) |x| try l.char(x);
                    i += e.len;
                    continue;
                };
                if (rich and (c == '*' or (c == '_' and (i == 0 or i + 1 == s.len or s[i - 1] == ' ' or s[i + 1] == ' ')))) {
                    i += 1;
                    continue;
                }
                try l.char(if (c < 0x20) ' ' else c);
                i += 1;
            }
            try l.wrap(m, &out, from, room);
            // Empty lines at the end say nothing.
            while (out.count > 0 and l.lines[out.first + out.count - 1].len == 0) {
                out.count -= 1;
                l.n -= 1;
            }
            out.h = @as(f32, @floatFromInt(out.count)) * out.pitch();
            return out;
        }

        fn line(l: *Self, m: Measure, out: *Label, a: usize, b: usize) Error!void {
            if (l.n == max_lines) return error.TooLarge;
            const t = std.mem.trimEnd(u8, l.text[a..b], " ");
            l.lines[l.n] = .{ .at = @intCast(a), .len = @intCast(t.len) };
            l.n += 1;
            out.count += 1;
            out.w = @max(out.w, m.of(t, out.size, out.bold));
        }

        fn wrap(l: *Self, m: Measure, out: *Label, from: usize, room: f32) Error!void {
            const end = l.n_text;
            var a = from;
            while (a < end and l.text[a] == ' ') a += 1;
            if (end - a <= 12 or m.of(l.text[a..end], out.size, out.bold) <= room) return l.line(m, out, a, end);
            while (a < end) {
                // The longest beginning that fits, found by halving; then
                // back to a space, or cut in the word.
                var lo: usize = a + 1;
                var hi: usize = @min(end, a + 400);
                while (lo < hi) {
                    const mid = (lo + hi + 1) / 2;
                    if (m.of(l.text[a..mid], out.size, out.bold) <= room) lo = mid else hi = mid - 1;
                }
                var cut = lo;
                if (cut < end) {
                    if (l.text[cut] != ' ') if (std.mem.findScalarLast(u8, l.text[a..cut], ' ')) |sp| {
                        if (sp > 0) cut = a + sp;
                    };
                    while (cut > a + 1 and l.text[cut] & 0xC0 == 0x80) cut -= 1;
                    while (cut < end and l.text[cut] & 0xC0 == 0x80) cut += 1;
                }
                try l.line(m, out, a, cut);
                a = cut;
                while (a < end and l.text[a] == ' ') a += 1;
            }
        }

        /// The lines around the middle `x`, `y`.
        pub fn draw(l: *const Self, c: *Scene, b: Label, x: f32, y: f32, anchor: Anchor, fill: Color) Error!void {
            var at = y - b.h / 2 + b.pitch() / 2;
            for (l.lines[b.first..][0..b.count]) |ln| {
                try c.write(x, at, l.text[ln.at..][0..ln.len], .{ .kind = .text, .fill = fill, .size = b.size, .bold = b.bold, .anchor = anchor });
                at += b.pitch();
            }
        }
    };
}
pub const Labels = LabelsOf(4096, 64 * 1024);

const Entity = struct { cp: u21, len: usize };
fn entity(s: []const u8) ?Entity {
    const end = std.mem.findScalar(u8, s[0..@min(s.len, 12)], ';') orelse return null;
    var w = s[1..end];
    if (s[0] == '&' and w.len > 0 and w[0] == '#') w = w[1..];
    if (w.len == 0) return null;
    const named = .{ .{ "quot", '"' }, .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "nbsp", ' ' }, .{ "apos", '\'' }, .{ "semi", ';' }, .{ "colon", ':' }, .{ "hearts", 0x2665 }, .{ "infin", 0x221E }, .{ "larr", 0x2190 }, .{ "rarr", 0x2192 } };
    inline for (named) |n| if (std.mem.eql(u8, w, n[0])) return .{ .cp = n[1], .len = end + 1 };
    const cp = if (w[0] == 'x' or w[0] == 'X') std.fmt.parseInt(u21, w[1..], 16) catch return null else std.fmt.parseInt(u21, w, 10) catch return null;
    if (cp < 0x20 or !std.unicode.utf8ValidCodepoint(cp)) return null;
    return .{ .cp = cp, .len = end + 1 };
}

pub const plain: Measure = .{ .ctx = @constCast(@ptrCast(&nothing)), .width = plainWidth };
const nothing: u8 = 0;
fn plainWidth(_: *anyopaque, text: []const u8, size: f32, bold: bool) f32 {
    return @as(f32, @floatFromInt(std.unicode.utf8CountCodepoints(text) catch text.len)) * size * @as(f32, if (bold) 0.58 else 0.54);
}

test "labels are cut into lines" {
    const T = struct {
        var l: Labels = undefined;
    };
    T.l.reset();
    const a = try T.l.make(plain, "\"one<br/>two #quot;x#quot; &amp; <b>b</b> a<c\"", 14, false, 200);
    try std.testing.expectEqual(@as(u32, 2), a.count);
    const x = T.l.lines[a.first + 1];
    try std.testing.expectEqualStrings("two \"x\" & b a<c", T.l.text[x.at..][0..x.len]);
    const b = try T.l.make(plain, "a long sentence that goes on for more than one line of the box it is in", 14, false, 100);
    try std.testing.expect(b.count > 4 and b.w <= 100);
    const c = try T.l.make(plain, "x" ** 100, 14, false, 100);
    try std.testing.expect(c.count > 4 and c.w <= 100);
    const d = try T.l.make(plain, "`**bold** and _it_ a_b`", 14, false, 300);
    const y = T.l.lines[d.first];
    try std.testing.expectEqualStrings("bold and it a_b", T.l.text[y.at..][0..y.len]);
}
