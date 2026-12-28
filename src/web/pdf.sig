//! A PDF: what the page engine paints is a picture on each page, and on top
//! of it stand its words, drawn with their own fonts. Only the glyphs that
//! are used go into the file.
const std = @import("std");
const js = @import("js");
const deflate = @import("deflate");
const text = @import("text.sig");
const tape = @import("tape.sig");
const Arena = js.heap.Arena;
const Oom = error{OutOfMemory};

/// In pixels of CSS, 96 an inch. The usual: A4 with a centimetre around.
pub const Paper = struct {
    w: f32 = 794,
    h: f32 = 1123,
    margin: f32 = 38,
    /// Points of the picture to a pixel.
    dpr: f32 = 2,
};
pub const most_pages = 500;
const block = 1 << 20;
/// The first page's number; before it: catalog, pages, fonts, opacities.
const first = 5;

/// What a glyph reads as, in UTF-16.
const Name = struct { n: u8 = 0, u: [11]u16 = undefined };
/// A font in the file. Of each glyph: 1 used, 2 drawn, 4 its parts are in.
const Use = struct { marks: []u8, names: []Name, ok: bool };

pub const Writer = struct {
    /// What was made last in it must be `b`: that grows in place.
    a: *Arena,
    paper: Paper,
    rgb: []u8,
    tokens: []deflate.LzToken,
    out: []u8,
    b: []u8 = &.{},
    at: [first + 3 * most_pages + 5 * text.max_fonts]usize = undefined,
    pages: usize = 0,
    /// For what is kept until the end.
    mem: *Arena,
    words: ?*text.Text = null,
    fonts: [text.max_fonts]?*Use = @splat(null),
    /// Opacities that were used, in hundredths.
    faint: [101]bool = @splat(false),

    pub fn init(a: *Arena, mem: *Arena, paper: Paper, words: ?*text.Text) Oom!Writer {
        var w = Writer{ .a = a, .mem = mem, .words = words, .paper = paper, .rgb = try a.alloc(u8, block), .tokens = try a.alloc(deflate.LzToken, block + 16), .out = try a.alloc(u8, block + block / 4) };
        try w.add("%PDF-1.4\n%\xE2\xE3\xCF\xD3\n");
        return w;
    }
    fn add(w: *Writer, s: []const u8) Oom!void {
        const n = w.b.len;
        w.b = try w.a.grow(u8, w.b, n + s.len);
        @memcpy(w.b[n..], s);
    }
    fn print(w: *Writer, comptime f: []const u8, args: anytype) Oom!void {
        var t: [400]u8 = undefined;
        try w.add(std.fmt.bufPrint(&t, f, args) catch unreachable);
    }
    fn object(w: *Writer, n: usize) Oom!void {
        w.at[n] = w.b.len;
        try w.print("{d} 0 obj\n", .{n});
    }
    /// An object with bytes; where they begin.
    fn open(w: *Writer, n: usize, comptime dict: []const u8, args: anytype) Oom!usize {
        try w.object(n);
        try w.print("<< " ++ dict ++ " /Length 0000000000 >>\nstream\n", args);
        return w.b.len;
    }
    fn close(w: *Writer, from: usize) Oom!void {
        var d: [10]u8 = undefined;
        @memcpy(w.b[from - 21 ..][0..10], std.fmt.bufPrint(&d, "{d:0>10}", .{w.b.len - from}) catch unreachable);
        try w.add("\nendstream\nendobj\n");
    }
    /// `px`: blue, green, red, alpha; `h` rows of it are the page.
    pub fn page(w: *Writer, px: []const u8, wide: usize, h: usize, words: ?*const tape.Tape) Oom!void {
        const n = first + 3 * w.pages;
        w.pages += 1;
        const k: f32 = 0.75;
        const m = w.paper.margin * k;
        const in = (w.paper.w - 2 * w.paper.margin) * k;
        const high = in * @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(wide));
        try w.object(n);
        try w.print("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {d:.2} {d:.2}] /Resources << /XObject << /I {d} 0 R >> /Font 3 0 R /ExtGState 4 0 R >> /Contents {d} 0 R >>\nendobj\n", .{ w.paper.w * k, w.paper.h * k, n + 2, n + 1 });
        const how = try w.open(n + 1, "", .{});
        try w.print("q {d:.2} 0 0 {d:.2} {d:.2} {d:.2} cm /I Do Q\n", .{ in, high, m, w.paper.h * k - m - high });
        if (words) |x| if (x.runs.n > 0) {
            // From here on in points of the picture, y down
            const z = in / @as(f32, @floatFromInt(wide));
            try w.print("q {d:.6} 0 0 {d:.6} {d:.2} {d:.2} cm 0 0 {d} {d} re W n\n", .{ z, -z, m, w.paper.h * k - m, wide, h });
            var o: usize = 100;
            for (x.runs.slice()) |*r| try w.run(r, x.letters.items[r.from..r.to], &o);
            try w.add("Q\n");
        };
        try w.close(how);
        const from = try w.open(n + 2, "/Type /XObject /Subtype /Image /Width {d} /Height {d} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode", .{ wide, h });
        try w.pack(px[0 .. wide * h * 4], true);
        try w.close(from);
    }

    // ── Words ───────────────────────────────────────────────────────────────

    /// `o`: the opacity that is set.
    fn run(w: *Writer, r: *const tape.Run, l: []const tape.Letter, o: *usize) Oom!void {
        const t = w.words orelse return;
        const size = r.s.size;
        if (r.real) {
            const c = r.c;
            const q: usize = @intFromFloat(@round(std.math.clamp(c[3], 0, 1) * 100));
            if (q != o.*) try w.print("/G{d} gs ", .{q});
            o.* = q;
            w.faint[q] = true;
            for ([2][]const u8{ "rg", "RG" }) |op| {
                for (c[0..3]) |x| try w.print("{d:.3} ", .{std.math.clamp(x, 0, 1)});
                try w.print("{s} ", .{op});
            }
        }
        var i: usize = 0;
        while (i < l.len) {
            const g = l[i].g;
            const u = try w.use(g.face) orelse {
                i += 1;
                continue;
            };
            const f = t.face(g.face).?;
            const look = t.lookOf(g.face, r.s);
            const seen = r.real and !l[i].pic;
            const mode: u8 = if (!seen) 3 else if (look.bold) 2 else 0;
            // (made bold by a line around it, about as much as in the picture)
            if (mode == 2) try w.print("{d:.3} w 1 j ", .{@max(0.6, size * r.m.meanScale() / 28) * 0.7});
            const at = r.m.apply(.{ .x = g.x, .y = g.y });
            const k: f32 = if (look.slant) 0.2 else 0;
            const m = r.m;
            try w.print("BT /F{d} {d:.3} Tf {d} Tr {d:.4} {d:.4} {d:.4} {d:.4} {d:.3} {d:.3} Tm [<", .{ g.face, size, mode, m.a, m.b, k * m.a - m.c, k * m.b - m.d, at.x, at.y });
            var pen = g.x;
            while (i < l.len and l[i].g.face == g.face and l[i].g.y == g.y and (r.real and !l[i].pic) == seen) : (i += 1) {
                const x = &l[i];
                if (x.g.id >= u.marks.len) continue;
                const off = @round((pen - x.g.x) * 1000 / size);
                if (@abs(off) >= 1 and @abs(off) < 1e7) {
                    try w.print(">{d}<", .{@as(i32, @intFromFloat(off))});
                    pen -= off * size / 1000;
                }
                try w.print("{x:0>4}", .{x.g.id});
                pen += @as(f32, @floatFromInt(wide1000(f.font.advance(x.g.id), f.em()))) * size / 1000;
                u.marks[x.g.id] |= if (seen) 3 else 1;
                const name = &u.names[x.g.id];
                if (name.n == 0 and x.g.id != 0 and x.n > 0 and x.cps[0] >= 32) for (x.cps[0..x.n]) |cp| {
                    if (name.n + 2 > name.u.len or cp > 0x10FFFF) break;
                    if (cp < 0x10000) {
                        name.u[name.n] = @intCast(cp);
                        name.n += 1;
                    } else {
                        name.u[name.n] = @intCast(0xD800 + ((cp - 0x10000) >> 10));
                        name.u[name.n + 1] = @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF));
                        name.n += 2;
                    }
                };
            }
            try w.add(">] TJ ET\n");
        }
    }
    fn wide1000(n: u16, em: f32) i32 {
        return @intFromFloat(@round(@as(f32, @floatFromInt(n)) * 1000 / em));
    }
    fn use(w: *Writer, id: u8) Oom!?*Use {
        if (w.fonts[id]) |u| return u;
        const t = w.words orelse return null;
        const f = &(t.face(id) orelse return null).font;
        const n = @max(1, f.num_glyphs);
        const u = &(try w.mem.alloc(Use, 1))[0];
        u.* = .{ .marks = try w.mem.alloc(u8, n), .names = try w.mem.alloc(Name, n), .ok = mayKeep(&t.fonts[id]) };
        @memset(u.marks, 0);
        @memset(u.names, .{});
        w.fonts[id] = u;
        return u;
    }
    /// Whether the glyphs of a font can go into the file: its parts are all
    /// there, and its maker allows it (OS/2 fsType).
    pub fn keeps(w: *Writer, id: u8) bool {
        const u = (w.use(id) catch return false) orelse return false;
        return u.ok;
    }
    fn mayKeep(f: *const text.Font) bool {
        for ([_]*const [4]u8{ "head", "hhea", "maxp" }, [_]usize{ 54, 36, 6 }) |tag, n| if ((part(f, tag) orelse return false).len < n) return false;
        const o = part(f, "OS/2") orelse return true;
        const how = be16(o, 8);
        return how & 0xF != 2 and how & 0x300 == 0;
    }
    /// A font of only those glyphs. They keep their numbers.
    fn subset(w: *Writer, f: *const text.Font, u: *Use) Oom![]const u8 {
        const t = &f.face.font;
        u.marks[0] |= 2;
        var more = true;
        while (more) {
            more = false;
            for (u.marks, 0..) |*m, g| {
                if (m.* & 6 != 2) continue;
                m.* |= 4;
                const b = glyf(f, g);
                if (b.len < 10 or be16(b, 0) < 0x8000) continue;
                // Put together from others
                var at: usize = 10;
                for (0..64) |_| {
                    const how = be16(b, at);
                    const c = be16(b, at + 2);
                    if (c < u.marks.len and u.marks[c] & 2 == 0) {
                        u.marks[c] |= 2;
                        more = true;
                    }
                    at += if (how & 1 != 0) 8 else 6;
                    at += if (how & 8 != 0) 2 else if (how & 0x40 != 0) 4 else if (how & 0x80 != 0) 8 else 0;
                    if (how & 0x20 == 0) break;
                }
            }
        }
        var n = u.marks.len;
        while (n > 1 and u.marks[n - 1] == 0) n -= 1;
        n = @min(n, 0xFFFF);
        var size: usize = 0;
        for (u.marks[0..n], 0..) |m, g| if (m & 2 != 0) {
            size += std.mem.alignForward(usize, glyf(f, g).len, 4);
        };
        const shapes = try w.mem.alloc(u8, @max(4, size));
        @memset(shapes, 0);
        const loca = try w.mem.alloc(u8, 4 * (n + 1));
        const hmtx = try w.mem.alloc(u8, 4 * n);
        var at: usize = 0;
        for (0..n) |g| {
            put32(loca, 4 * g, @intCast(at));
            const b = if (u.marks[g] & 2 != 0) glyf(f, g) else "";
            @memcpy(shapes[at..][0..b.len], b);
            at += std.mem.alignForward(usize, b.len, 4);
            put16(hmtx, 4 * g, t.advance(@intCast(g)));
            // (as it is painted here: its points as they are)
            put16(hmtx, 4 * g + 2, be16(b, 2));
        }
        put32(loca, 4 * n, @intCast(at));
        const head = try w.mem.dupe(part(f, "head").?[0..54]);
        put16(head, 50, 1);
        const hhea = try w.mem.dupe(part(f, "hhea").?[0..36]);
        put16(hhea, 34, @intCast(n));
        const maxp = try w.mem.dupe(part(f, "maxp").?);
        put16(maxp, 4, @intCast(n));
        return try sfnt(w.mem, &.{
            .{ "cvt ", part(f, "cvt ") orelse "" },
            .{ "fpgm", part(f, "fpgm") orelse "" },
            .{ "glyf", shapes },
            .{ "head", head },
            .{ "hhea", hhea },
            .{ "hmtx", hmtx },
            .{ "loca", loca },
            .{ "maxp", maxp },
            .{ "prep", part(f, "prep") orelse "" },
        });
    }
    /// Five objects from number `n` on.
    fn font(w: *Writer, id: usize, n: usize) Oom!void {
        const u = w.fonts[id].?;
        const f = &w.words.?.fonts[id];
        const t = &f.face.font;
        const em = f.face.em();
        var b: [48]u8 = undefined;
        b[0..7].* = "AAAAAA+".*;
        b[4] = 'A' + @as(u8, @intCast(id / 26));
        b[5] = 'A' + @as(u8, @intCast(id % 26));
        var l: usize = 7;
        for (f.family) |c| if (l < b.len and std.ascii.isAlphanumeric(c)) {
            b[l] = c;
            l += 1;
        };
        if (l == 7) {
            b[l] = 'F';
            l += 1;
        }
        const name = b[0..l];
        try w.object(n);
        try w.print("<< /Type /Font /Subtype /Type0 /BaseFont /{s} /Encoding /Identity-H /DescendantFonts [{d} 0 R] /ToUnicode {d} 0 R >>\nendobj\n", .{ name, n + 1, n + 4 });
        try w.object(n + 1);
        try w.print("<< /Type /Font /Subtype /CIDFontType2 /BaseFont /{s} /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor {d} 0 R /CIDToGIDMap /Identity /W [", .{ name, n + 2 });
        var named: usize = 0;
        for (u.marks, u.names, 0..) |m, *x, g| {
            if (m & 1 != 0) try w.print("{d} [{d}] ", .{ g, wide1000(t.advance(@intCast(g)), em) });
            if (x.n > 0) named += 1;
        }
        try w.add("] >>\nendobj\n");
        try w.object(n + 2);
        const head = part(f, "head") orelse "";
        try w.print("<< /Type /FontDescriptor /FontName /{s} /Flags 4 /FontBBox [", .{name});
        for (0..4) |i| try w.print("{d:.0} ", .{thousand(@bitCast(be16(head, 36 + 2 * i)), em)});
        try w.print("] /ItalicAngle 0 /Ascent {d:.0} /Descent {d:.0} /CapHeight {d:.0} /StemV 80", .{ thousand(t.ascender, em), thousand(t.descender, em), thousand(t.ascender, em) * 0.75 });
        // (nothing is drawn with a font that must stay out)
        if (u.ok) try w.print(" /FontFile2 {d} 0 R", .{n + 3});
        try w.add(" >>\nendobj\n");
        const file = if (u.ok) try w.subset(f, u) else "none";
        var from = try w.open(n + 3, "/Length1 {d} /Filter /FlateDecode", .{file.len});
        try w.pack(file, false);
        try w.close(from);
        from = try w.open(n + 4, "", .{});
        try w.add("/CIDInit /ProcSet findresource begin\n12 dict begin\nbegincmap\n/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def\n/CMapName /Adobe-Identity-UCS def\n/CMapType 2 def\n1 begincodespacerange\n<0000> <FFFF>\nendcodespacerange\n");
        var i: usize = 0;
        for (u.names, 0..) |*x, g| if (x.n > 0) {
            // (a hundred at a time)
            if (i % 100 == 0) try w.print("{d} beginbfchar\n", .{@min(100, named - i)});
            try w.print("<{x:0>4}> <", .{g});
            for (x.u[0..x.n]) |c| try w.print("{x:0>4}", .{c});
            try w.add(">\n");
            i += 1;
            if (i % 100 == 0 or i == named) try w.add("endbfchar\n");
        };
        try w.add("endcmap\nCMapName currentdict /CMap defineresource pop\nend\nend\n");
        try w.close(from);
    }
    fn thousand(n: i16, em: f32) f32 {
        return @as(f32, @floatFromInt(n)) * 1000 / em;
    }

    // ── The file ────────────────────────────────────────────────────────────

    /// Bytes as a zlib stream; of pixels the colours.
    fn pack(w: *Writer, px: []const u8, comptime colors: bool) Oom!void {
        try w.add("\x78\x9C");
        const lz = deflate.LzState.getStatic();
        lz.reset();
        var bits = deflate.BitWriter.init(w.out);
        var s = [2]u32{ 1, 0 };
        var i: usize = 0;
        while (i < px.len) {
            var n: usize = 0;
            while (i < px.len and n + 3 <= w.rgb.len) : (i += if (colors) 4 else 1) {
                const some = if (colors) [3]u8{ px[i + 2], px[i + 1], px[i] } else [1]u8{px[i]};
                for (some, 0..) |c, k| {
                    w.rgb[n + k] = c;
                    s[0] += c;
                    s[1] += s[0];
                }
                n += some.len;
                // (far below what fits in 32 bits)
                if (n % 3072 == 0) for (&s) |*x| {
                    x.* %= 65521;
                };
            }
            for (&s) |*x| x.* %= 65521;
            deflate.writeFixedBlock(&bits, w.tokens, lz.compress(w.rgb[0..n], w.tokens), i >= px.len);
            if (i >= px.len) bits.flushByte();
            try w.add(w.out[0..bits.pos]);
            bits.pos = 0;
        }
        var e: [4]u8 = undefined;
        std.mem.writeInt(u32, &e, (s[1] << 16) | s[0], .big);
        try w.add(&e);
    }
    pub fn end(w: *Writer) Oom![]const u8 {
        try w.object(1);
        try w.add("<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
        try w.object(2);
        try w.print("<< /Type /Pages /Count {d} /Kids [", .{w.pages});
        for (0..w.pages) |i| try w.print("{d} 0 R ", .{first + 3 * i});
        try w.add("] >>\nendobj\n");
        var n = first + 3 * w.pages;
        try w.object(3);
        try w.add("<< ");
        for (w.fonts, 0..) |u, id| if (u != null) {
            try w.print("/F{d} {d} 0 R ", .{ id, n });
            n += 5;
        };
        try w.add(">>\nendobj\n");
        w.faint[100] = true;
        try w.object(4);
        try w.add("<< ");
        for (w.faint, 0..) |on, i| if (on) try w.print("/G{d} << /ca {d}.{d:0>2} /CA {d}.{d:0>2} >> ", .{ i, i / 100, i % 100, i / 100, i % 100 });
        try w.add(">>\nendobj\n");
        n = first + 3 * w.pages;
        for (w.fonts, 0..) |u, id| if (u != null) {
            try w.font(id, n);
            n += 5;
        };
        const table = w.b.len;
        try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{n});
        for (w.at[1..n]) |x| try w.print("{d:0>10} 00000 n \n", .{x});
        try w.print("trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ n, table });
        return w.b;
    }
};

// ── Font files ──────────────────────────────────────────────────────────────

fn be16(b: []const u8, at: usize) u16 {
    return if (at + 2 > b.len) 0 else std.mem.readInt(u16, b[at..][0..2], .big);
}
fn be32(b: []const u8, at: usize) u32 {
    return if (at + 4 > b.len) 0 else std.mem.readInt(u32, b[at..][0..4], .big);
}
fn put16(b: []u8, at: usize, x: u16) void {
    std.mem.writeInt(u16, b[at..][0..2], x, .big);
}
fn put32(b: []u8, at: usize, x: u32) void {
    std.mem.writeInt(u32, b[at..][0..4], x, .big);
}
/// A table of a font, also of one in a collection.
pub fn part(f: *const text.Font, tag: *const [4]u8) ?[]const u8 {
    const b = f.bytes;
    const base: usize = if (std.mem.startsWith(u8, b, "ttcf")) be32(b, 12 + 4 * @as(usize, f.index)) else 0;
    for (0..be16(b, base + 4)) |i| {
        const at = base + 12 + 16 * i;
        if (at + 16 > b.len) return null;
        if (!std.mem.eql(u8, b[at..][0..4], tag)) continue;
        const from: usize = be32(b, at + 8);
        const n: usize = be32(b, at + 12);
        return if (from + n > b.len) null else b[from..][0..n];
    }
    return null;
}
/// The bytes of a glyph; none: an empty one.
fn glyf(f: *const text.Font, g: usize) []const u8 {
    const t = &f.face.font;
    if (g >= t.num_glyphs) return "";
    const from: usize = if (t.loca_long) be32(t.data, t.loca + 4 * g) else @as(usize, be16(t.data, t.loca + 2 * g)) * 2;
    const to: usize = if (t.loca_long) be32(t.data, t.loca + 4 * g + 4) else @as(usize, be16(t.data, t.loca + 2 * g + 2)) * 2;
    return if (to <= from or t.glyf + to > t.data.len) "" else t.data[t.glyf + from .. t.glyf + to];
}
pub const Part = struct { *const [4]u8, []const u8 };
/// A font file of these tables, which come in the order of their names;
/// empty ones are left out.
pub fn sfnt(a: *Arena, parts: []const Part) Oom![]u8 {
    var n: usize = 0;
    var size: usize = 12;
    for (parts) |p| if (p[1].len > 0) {
        n += 1;
        size += 16 + std.mem.alignForward(usize, p[1].len, 4);
    };
    const b = try a.alloc(u8, size);
    @memset(b, 0);
    const two = std.math.log2_int(usize, n);
    put32(b, 0, 0x10000);
    put16(b, 4, @intCast(n));
    put16(b, 6, @intCast(@as(usize, 16) << two));
    put16(b, 8, two);
    put16(b, 10, @intCast(n * 16 - (@as(usize, 16) << two)));
    var at = 12 + 16 * n;
    var i: usize = 12;
    var head: ?usize = null;
    for (parts) |p| if (p[1].len > 0) {
        const to = std.mem.alignForward(usize, p[1].len, 4);
        @memcpy(b[at..][0..p[1].len], p[1]);
        if (std.mem.eql(u8, p[0], "head")) {
            head = at;
            put32(b, at + 8, 0);
        }
        @memcpy(b[i..][0..4], p[0]);
        put32(b, i + 4, sum(b[at..][0..to]));
        put32(b, i + 8, @intCast(at));
        put32(b, i + 12, @intCast(p[1].len));
        i += 16;
        at += to;
    };
    if (head) |x| put32(b, x + 8, 0xB1B0AFBA -% sum(b));
    return b;
}
fn sum(b: []const u8) u32 {
    var s: u32 = 0;
    var i: usize = 0;
    while (i < b.len) : (i += 4) s +%= be32(b, i);
    return s;
}

test "a picture comes out of the PDF as it went in" {
    var a = Arena{ .region = try js.heap.Region.reserve(64 << 20) };
    defer a.region.release();
    // More than one block; flat, noisy, and like the row above
    const wide = 700;
    const h = 600;
    const px = try a.alloc(u8, wide * h * 4);
    var x: u32 = 1;
    for (0..wide * h) |i| {
        x = x *% 1664525 +% 1013904223;
        const c: u8 = if (i / wide < 200) 255 else if (i / wide < 300) @truncate(x >> 24) else @truncate(i % wide);
        px[i * 4 ..][0..4].* = .{ c, c ^ 1, c +% 7, 255 };
    }
    var mem = Arena{ .region = try js.heap.Region.reserve(1 << 20) };
    defer mem.region.release();
    var w = try Writer.init(&a, &mem, .{}, null);
    try w.page(px, wide, h, null);
    try w.page(px, wide, 10, null);
    const b = try w.end();
    try std.testing.expect(std.mem.startsWith(u8, b, "%PDF-") and std.mem.indexOf(u8, b, "/Count 2 ") != null);
    for (w.at[1..11], 1..) |at, n| {
        var t: [20]u8 = undefined;
        try std.testing.expect(std.mem.startsWith(u8, b[at..], try std.fmt.bufPrint(&t, "{d} 0 obj\n", .{n})));
    }
    const key = "/FlateDecode /Length ";
    const l = std.mem.indexOf(u8, b, key).? + key.len;
    const size = try std.fmt.parseInt(usize, b[l..][0..10], 10);
    const s = b[l + 21 ..][0..size];
    try std.testing.expect(std.mem.startsWith(u8, b[l + 21 + size ..], "\nendstream"));
    const inflate = @import("inflate");
    const z = &(try a.alloc(inflate.Inflate, 1))[0];
    z.* = .init();
    const back = try a.alloc(u8, wide * h * 3);
    const r = try z.decompress(s[2 .. s.len - 4], back);
    try std.testing.expectEqual(back.len, r.out_produced);
    for (0..wide * h) |i| if (back[i * 3] != px[i * 4 + 2] or back[i * 3 + 1] != px[i * 4 + 1] or back[i * 3 + 2] != px[i * 4]) return error.Wrong;
    var s1: u32 = 1;
    var s2: u32 = 0;
    for (back) |c| {
        s1 = (s1 + c) % 65521;
        s2 = (s2 + s1) % 65521;
    }
    try std.testing.expectEqual((s2 << 16) | s1, std.mem.readInt(u32, s[s.len - 4 ..][0..4], .big));
}
