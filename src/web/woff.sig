//! WOFF and WOFF2 files: gives the TrueType or OpenType font that is in them.
const std = @import("std");
const Arena = @import("js").heap.Arena;
const inflate = @import("inflate");
const brotli = @import("brotli.sig");

pub const Error = error{ Invalid, OutOfMemory };
const most = 64 << 20;

const In = struct {
    d: []const u8,
    i: usize = 0,
    fn take(r: *In, n: usize) Error![]const u8 {
        if (r.i > r.d.len or n > r.d.len - r.i) return error.Invalid;
        defer r.i += n;
        return r.d[r.i..][0..n];
    }
    fn int(r: *In, T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }
    fn base128(r: *In) Error!u32 {
        var v: u32 = 0;
        for (0..5) |_| {
            const b = try r.int(u8);
            if (v >> 25 != 0) return error.Invalid;
            v = (v << 7) | (b & 127);
            if (b < 128) return v;
        }
        return error.Invalid;
    }
    fn short(r: *In) Error!u16 {
        const b = try r.int(u8);
        return switch (b) {
            253 => r.int(u16),
            254 => @as(u16, try r.int(u8)) + 506,
            255 => @as(u16, try r.int(u8)) + 253,
            else => b,
        };
    }
};
const Table = struct { tag: [4]u8, len: u32, packed_len: u32 = 0, at: u32 = 0, turned: bool = false, bytes: []const u8 = &.{} };
const tags = "cmapheadhheahmtxmaxpnameOS/2postcvt fpgmglyflocaprepCFF VORGEBDTEBLCgasphdmxkernLTSHPCLTVDMXvheavmtxBASEGDEFGPOSGSUBEBSCJSTFMATHCBDTCBLCCOLRCPALSVG sbixacntavarbdatblocbslncvarfdscfeatfmtxfvargvarhstyjustlcarmortmorxopbdproptrakZapfSilfGlatGlocFeatSill";

/// The font, in `a`; `work` is for what is needed on the way.
pub fn open(d: []const u8, a: *Arena, work: *Arena) Error![]const u8 {
    const mark = work.used;
    defer work.used = mark;
    return if (std.mem.startsWith(u8, d, "wOFF")) first(d, a, work) else second(d, a, work);
}
fn first(d: []const u8, a: *Arena, work: *Arena) Error![]const u8 {
    var r = In{ .d = d, .i = 4 };
    const flavor = try r.int(u32);
    r.i = 12;
    const l = try work.alloc(Table, try r.int(u16));
    r.i = 44;
    const z = &(try work.alloc(inflate.Inflate, 1))[0];
    var total: usize = 0;
    for (l) |*t| {
        t.* = .{ .tag = (try r.take(4))[0..4].*, .at = try r.int(u32), .packed_len = try r.int(u32), .len = try r.int(u32) };
        _ = try r.int(u32);
        total += t.len;
        if (total > most or @as(usize, t.at) + t.packed_len > d.len) return error.Invalid;
        const s = d[t.at..][0..t.packed_len];
        t.bytes = s;
        if (t.packed_len >= t.len) continue;
        const o = try work.alloc(u8, t.len);
        if (s.len < 2) return error.Invalid;
        z.* = .init();
        const n = z.decompress(s[2..], o) catch return error.Invalid;
        if (n.out_produced != t.len) return error.Invalid;
        t.bytes = o;
    }
    return join(flavor, l, a);
}
fn second(d: []const u8, a: *Arena, work: *Arena) Error![]const u8 {
    var r = In{ .d = d, .i = 4 };
    const flavor = try r.int(u32);
    if (flavor == 0x74746366) return error.Invalid; // a collection
    r.i = 12;
    const l = try work.alloc(Table, try r.int(u16));
    r.i = 20;
    const size = try r.int(u32);
    r.i = 48;
    var total: usize = 0;
    for (l) |*t| {
        const f = try r.int(u8);
        const k = f & 63;
        t.* = .{ .tag = if (k == 63) (try r.take(4))[0..4].* else tags[k * 4 ..][0..4].*, .len = try r.base128() };
        const shapes = is(t, "glyf") or is(t, "loca");
        t.turned = if (shapes) f >> 6 != 3 else f >> 6 != 0;
        t.packed_len = if (t.turned) try r.base128() else t.len;
        t.at = @intCast(total);
        total += t.packed_len;
        if (total > most) return error.Invalid;
    }
    const all = try work.alloc(u8, total);
    if (try brotli.unpack(try r.take(size), all, work) != total) return error.Invalid;
    for (l) |*t| t.bytes = all[t.at..][0..t.packed_len];
    var g: ?Glyphs = null;
    for (l) |*t| if (t.turned and is(t, "glyf")) {
        g = try glyphs(t.bytes, work);
        t.bytes = g.?.shapes;
    };
    for (l) |*t| if (t.turned and !is(t, "glyf")) {
        const q = g orelse return error.Invalid;
        if (is(t, "loca")) t.bytes = q.places else if (is(t, "hmtx")) {
            const h = for (l) |*x| {
                if (is(x, "hhea")) break x.bytes;
            } else return error.Invalid;
            if (h.len < 36) return error.Invalid;
            t.bytes = try widths(t.bytes, std.mem.readInt(u16, h[34..36], .big), q, work);
        } else return error.Invalid;
    };
    const o = try join(flavor, l, a);
    // The places are written long.
    if (g != null) {
        const n = std.mem.readInt(u16, o[4..6], .big);
        for (0..n) |i| if (std.mem.eql(u8, o[12 + i * 16 ..][0..4], "head")) {
            const at = std.mem.readInt(u32, o[12 + i * 16 + 8 ..][0..4], .big);
            if (at + 54 > o.len) return error.Invalid;
            std.mem.writeInt(u16, o[at + 50 ..][0..2], 1, .big);
        };
    }
    return o;
}
fn is(t: *const Table, tag: *const [4]u8) bool {
    return std.mem.eql(u8, &t.tag, tag);
}
fn join(flavor: u32, l: []const Table, a: *Arena) Error![]u8 {
    var n: usize = 12 + l.len * 16;
    for (l) |t| n += std.mem.alignForward(usize, t.bytes.len, 4);
    const o = try a.alloc(u8, n);
    @memset(o, 0);
    std.mem.writeInt(u32, o[0..4], flavor, .big);
    std.mem.writeInt(u16, o[4..6], @intCast(l.len), .big);
    n = 12 + l.len * 16;
    for (l, 0..) |t, i| {
        const e = o[12 + i * 16 ..][0..16];
        e[0..4].* = t.tag;
        std.mem.writeInt(u32, e[8..12], @intCast(n), .big);
        std.mem.writeInt(u32, e[12..16], @intCast(t.bytes.len), .big);
        @memcpy(o[n..][0..t.bytes.len], t.bytes);
        n += std.mem.alignForward(usize, t.bytes.len, 4);
    }
    return o;
}

const Glyphs = struct { shapes: []u8, places: []u8, left: []i16 };
const Out = struct {
    o: []u8,
    n: usize = 0,
    fn put(w: *Out, s: []const u8) Error!void {
        if (s.len > w.o.len - w.n) return error.Invalid;
        @memcpy(w.o[w.n..][0..s.len], s);
        w.n += s.len;
    }
    fn int(w: *Out, T: type, v: T) Error!void {
        var b: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &b, v, .big);
        try w.put(&b);
    }
};
/// The shapes of the letters, which WOFF2 keeps apart by what they are of.
fn glyphs(d: []const u8, a: *Arena) Error!Glyphs {
    var h = In{ .d = d, .i = 2 };
    const more = try h.int(u16);
    const n: usize = try h.int(u16);
    _ = try h.int(u16);
    var part: [7]In = undefined;
    var size: [7]usize = undefined;
    for (&size) |*x| x.* = try h.int(u32);
    for (&part, size) |*p, s| p.* = .{ .d = try h.take(s) };
    const contours, const points, const flags, const glyph, const composite, const boxes_, const instructions = .{ &part[0], &part[1], &part[2], &part[3], &part[4], &part[5], &part[6] };
    const bits = try boxes_.take((n + 31) / 32 * 4);
    const laps: []const u8 = if (more & 1 != 0) try h.take((n + 7) / 8) else &.{};
    var w = Out{ .o = try a.alloc(u8, flags.d.len * 5 + points.d.len * 2 + composite.d.len + instructions.d.len + n * 18) };
    const places = try a.alloc(u8, (n + 1) * 4);
    const left = try a.alloc(i16, n);
    for (0..n) |i| {
        std.mem.writeInt(u32, places[i * 4 ..][0..4], @intCast(w.n), .big);
        left[i] = 0;
        const c = try contours.int(i16);
        const boxed = (bits[i / 8] >> @intCast(7 - i % 8)) & 1 != 0;
        if (c == 0) continue;
        const at = w.n;
        try w.int(i16, c);
        try w.put(if (boxed) try boxes_.take(8) else &@as([8]u8, @splat(0)));
        if (c < 0) {
            if (!boxed) return error.Invalid;
            var told = false;
            while (true) {
                const from = composite.i;
                const f = try composite.int(u16);
                const s: usize = 2 + @as(usize, if (f & 1 != 0) 4 else 2) + @as(usize, if (f & 8 != 0) 2 else if (f & 0x40 != 0) 4 else if (f & 0x80 != 0) 8 else 0);
                _ = try composite.take(s);
                try w.put(composite.d[from..composite.i]);
                told = told or f & 0x100 != 0;
                if (f & 0x20 == 0) break;
            }
            if (told) {
                const k = try glyph.short();
                try w.int(u16, k);
                try w.put(try instructions.take(k));
            }
        } else {
            var np: usize = 0;
            for (0..@intCast(c)) |_| {
                np += try points.short();
                if (np == 0 or np > 65535) return error.Invalid;
                try w.int(u16, @intCast(np - 1));
            }
            const fl = try flags.take(np);
            // Room first; the count of instructions stands before the points.
            const xy = try a.alloc([2]i16, np);
            var x: i32 = 0;
            var y: i32 = 0;
            var box = [4]i32{ 32767, 32767, -32768, -32768 };
            for (fl, xy) |f0, *p| {
                const f: i32 = f0 & 127;
                var dx: i32 = 0;
                var dy: i32 = 0;
                if (f < 10) {
                    dy = sign(f, ((f & 14) << 7) + try glyph.int(u8));
                } else if (f < 20) {
                    dx = sign(f, (((f - 10) & 14) << 7) + try glyph.int(u8));
                } else if (f < 84) {
                    const k = f - 20;
                    const b: i32 = try glyph.int(u8);
                    dx = sign(f, 1 + (k & 0x30) + (b >> 4));
                    dy = sign(f >> 1, 1 + ((k & 0x0C) << 2) + (b & 15));
                } else if (f < 120) {
                    const k = f - 84;
                    dx = sign(f, 1 + (@divFloor(k, 12) << 8) + try glyph.int(u8));
                    dy = sign(f >> 1, 1 + ((@mod(k, 12) >> 2) << 8) + try glyph.int(u8));
                } else if (f < 124) {
                    const b: [3]u8 = (try glyph.take(3))[0..3].*;
                    dx = sign(f, (@as(i32, b[0]) << 4) + (b[1] >> 4));
                    dy = sign(f >> 1, (@as(i32, b[1] & 15) << 8) + b[2]);
                } else {
                    dx = sign(f, try glyph.int(u16));
                    dy = sign(f >> 1, try glyph.int(u16));
                }
                x += dx;
                y += dy;
                if (x != @as(i16, @truncate(x)) or y != @as(i16, @truncate(y))) return error.Invalid;
                p.* = .{ @truncate(dx), @truncate(dy) };
                box = .{ @min(box[0], x), @min(box[1], y), @max(box[2], x), @max(box[3], y) };
            }
            const k = try glyph.short();
            try w.int(u16, k);
            try w.put(try instructions.take(k));
            const lap: u8 = if (laps.len > 0 and (laps[i / 8] >> @intCast(7 - i % 8)) & 1 != 0) 0x40 else 0;
            for (fl, 0..) |f, j| try w.put(&.{(if (f < 128) @as(u8, 1) else 0) | if (j == 0) lap else 0});
            for (0..2) |q| for (xy) |p| try w.int(i16, p[q]);
            if (!boxed and np > 0) for (box, 0..) |b, q| std.mem.writeInt(i16, w.o[at + 2 + q * 2 ..][0..2], @intCast(b), .big);
        }
        left[i] = std.mem.readInt(i16, w.o[at + 2 ..][0..2], .big);
        while (w.n % 4 != 0) try w.put(&.{0});
    }
    std.mem.writeInt(u32, places[n * 4 ..][0..4], @intCast(w.n), .big);
    return .{ .shapes = w.o[0..w.n], .places = places, .left = left };
}
fn sign(f: i32, v: i32) i32 {
    return if (f & 1 != 0) v else -v;
}
/// Widths whose left sides are those of the shapes.
fn widths(d: []const u8, k: usize, g: Glyphs, a: *Arena) Error![]const u8 {
    var r = In{ .d = d };
    const f = try r.int(u8);
    const n = g.left.len;
    if (k == 0 or k > n) return error.Invalid;
    const wide = try r.take(k * 2);
    var w = Out{ .o = try a.alloc(u8, k * 4 + (n - k) * 2) };
    for (g.left, 0..) |l, i| {
        if (i < k) try w.put(wide[i * 2 ..][0..2]);
        const kept = f & @as(u8, if (i < k) 1 else 2) == 0;
        try w.int(i16, if (kept) try r.int(i16) else l);
    }
    return w.o;
}
