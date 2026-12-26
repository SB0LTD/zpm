//! A PDF whose pages are pictures: what the page engine paints is what the
//! paper shows. Its words can't be marked or searched.
const std = @import("std");
const js = @import("js");
const deflate = @import("deflate");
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

pub const Writer = struct {
    /// What was made last in it must be `b`: that grows in place.
    a: *Arena,
    paper: Paper,
    rgb: []u8,
    tokens: []deflate.LzToken,
    out: []u8,
    b: []u8 = &.{},
    at: [3 + 3 * most_pages]usize = undefined,
    pages: usize = 0,

    pub fn init(a: *Arena, paper: Paper) Oom!Writer {
        var w = Writer{ .a = a, .paper = paper, .rgb = try a.alloc(u8, block), .tokens = try a.alloc(deflate.LzToken, block + 16), .out = try a.alloc(u8, block + block / 4) };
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
    /// `px`: blue, green, red, alpha; `h` rows of it are the page.
    pub fn page(w: *Writer, px: []const u8, wide: usize, h: usize) Oom!void {
        const n = 3 + 3 * w.pages;
        w.pages += 1;
        const k: f32 = 0.75;
        const m = w.paper.margin * k;
        const in = (w.paper.w - 2 * w.paper.margin) * k;
        const high = in * @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(wide));
        try w.object(n);
        try w.print("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {d:.2} {d:.2}] /Resources << /XObject << /I {d} 0 R >> >> /Contents {d} 0 R >>\nendobj\n", .{ w.paper.w * k, w.paper.h * k, n + 2, n + 1 });
        var t: [120]u8 = undefined;
        const how = std.fmt.bufPrint(&t, "q {d:.2} 0 0 {d:.2} {d:.2} {d:.2} cm /I Do Q", .{ in, high, m, w.paper.h * k - m - high }) catch unreachable;
        try w.object(n + 1);
        try w.print("<< /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ how.len, how });
        try w.object(n + 2);
        try w.print("<< /Type /XObject /Subtype /Image /Width {d} /Height {d} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode /Length ", .{ wide, h });
        const size = w.b.len;
        try w.add("0000000000 >>\nstream\n");
        const from = w.b.len;
        try w.pack(px[0 .. wide * h * 4]);
        var d: [10]u8 = undefined;
        @memcpy(w.b[size..][0..10], std.fmt.bufPrint(&d, "{d:0>10}", .{w.b.len - from}) catch unreachable);
        try w.add("\nendstream\nendobj\n");
    }
    /// The colours as a zlib stream.
    fn pack(w: *Writer, px: []const u8) Oom!void {
        try w.add("\x78\x9C");
        const lz = deflate.LzState.getStatic();
        lz.reset();
        var bits = deflate.BitWriter.init(w.out);
        var s = [2]u32{ 1, 0 };
        var i: usize = 0;
        while (i < px.len) {
            var n: usize = 0;
            while (i < px.len and n + 3 <= w.rgb.len) : (i += 4) {
                for ([3]u8{ px[i + 2], px[i + 1], px[i] }, 0..) |c, k| {
                    w.rgb[n + k] = c;
                    s[0] += c;
                    s[1] += s[0];
                }
                n += 3;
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
        std.mem.writeInt(u32, &e, s[1] << 16 | s[0], .big);
        try w.add(&e);
    }
    pub fn end(w: *Writer) Oom![]const u8 {
        try w.object(1);
        try w.add("<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");
        try w.object(2);
        try w.print("<< /Type /Pages /Count {d} /Kids [", .{w.pages});
        for (0..w.pages) |i| try w.print("{d} 0 R ", .{3 + 3 * i});
        try w.add("] >>\nendobj\n");
        const table = w.b.len;
        const n = 3 + 3 * w.pages;
        try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{n});
        for (w.at[1..n]) |x| try w.print("{d:0>10} 00000 n \n", .{x});
        try w.print("trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ n, table });
        return w.b;
    }
};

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
    var w = try Writer.init(&a, .{});
    try w.page(px, wide, h);
    try w.page(px, wide, 10);
    const b = try w.end();
    try std.testing.expect(std.mem.startsWith(u8, b, "%PDF-") and std.mem.indexOf(u8, b, "/Count 2 ") != null);
    for (w.at[1..9], 1..) |at, n| {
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
    try std.testing.expectEqual(s2 << 16 | s1, std.mem.readInt(u32, s[s.len - 4 ..][0..4], .big));
}
