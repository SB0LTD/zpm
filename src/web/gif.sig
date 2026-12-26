//! The first picture of a GIF.
const std = @import("std");
const Arena = @import("js").heap.Arena;

pub const Info = struct { w: usize, h: usize };
pub fn info(d: []const u8) error{Truncated}!Info {
    if (d.len < 13) return error.Truncated;
    return .{ .w = std.mem.readInt(u16, d[6..8], .little), .h = std.mem.readInt(u16, d[8..10], .little) };
}
pub fn decode(d: []const u8, px: []u8, a: *Arena) error{ Truncated, Invalid, OutOfMemory }!void {
    const z = try info(d);
    @memset(px[0 .. z.w * z.h * 4], 0);
    var i: usize = 13;
    var table: []const u8 = &.{};
    if (d[10] & 0x80 != 0) {
        const n = @as(usize, 6) << @intCast(d[10] & 7);
        if (i + n > d.len) return error.Truncated;
        table = d[i..][0..n];
        i += n;
    }
    var clear: ?u8 = null;
    while (i < d.len) switch (d[i]) {
        0x21 => {
            if (i + 8 <= d.len and d[i + 1] == 0xF9 and d[i + 3] & 1 != 0) clear = d[i + 6];
            i += 2;
            while (i < d.len and d[i] != 0) i += 1 + @as(usize, d[i]);
            i += 1;
        },
        0x2C => break,
        else => return error.Invalid,
    };
    if (i + 11 > d.len) return error.Truncated;
    const x0: usize = std.mem.readInt(u16, d[i + 1 ..][0..2], .little);
    const y0: usize = std.mem.readInt(u16, d[i + 3 ..][0..2], .little);
    const w: usize = std.mem.readInt(u16, d[i + 5 ..][0..2], .little);
    const h: usize = std.mem.readInt(u16, d[i + 7 ..][0..2], .little);
    const how = d[i + 9];
    i += 10;
    if (how & 0x80 != 0) {
        const n = @as(usize, 6) << @intCast(how & 7);
        if (i + n > d.len) return error.Truncated;
        table = d[i..][0..n];
        i += n;
    }
    if (i >= d.len) return error.Truncated;
    const first = d[i];
    i += 1;
    if (first < 1 or first > 8) return error.Invalid;

    // Strings of colours: each is one before it and one more colour.
    const stop = @as(u16, 1) << @intCast(first);
    const prev = try a.alloc(u16, 4096);
    const tail = try a.alloc(u8, 4096);
    const stack = try a.alloc(u8, 4097);
    var n: u16 = stop + 2;
    var bits: u5 = @intCast(first + 1);
    var old: ?u16 = null;
    var lead: u8 = 0;
    var hold: u32 = 0;
    var have: u6 = 0;
    var left: usize = 0;
    var at: usize = 0;
    const all = w * h;
    while (at < all) {
        while (have < bits) {
            if (left == 0) {
                if (i >= d.len or d[i] == 0) return;
                left = d[i];
                i += 1;
            }
            if (i >= d.len) return;
            hold |= @as(u32, d[i]) << @intCast(have);
            i += 1;
            left -= 1;
            have += 8;
        }
        const code: u16 = @intCast(hold & ((@as(u32, 1) << bits) - 1));
        hold >>= bits;
        have -= bits;
        if (code == stop) {
            n = stop + 2;
            bits = @intCast(first + 1);
            old = null;
            continue;
        }
        if (code == stop + 1) return;
        var k: usize = 0;
        var c = code;
        if (c >= n) {
            if (c > n or old == null) return error.Invalid;
            stack[0] = lead;
            k = 1;
            c = old.?;
        }
        while (c > stop) {
            stack[k] = tail[c];
            k += 1;
            c = prev[c];
        }
        lead = @intCast(c);
        stack[k] = lead;
        k += 1;
        if (old) |o| if (n < 4096) {
            prev[n] = o;
            tail[n] = lead;
            n += 1;
            if (n == @as(u16, 1) << @intCast(bits) and bits < 12) bits += 1;
        };
        old = code;
        while (k > 0 and at < all) {
            k -= 1;
            const y = y0 + line(at / w, h, how & 0x40 != 0);
            const x = x0 + at % w;
            at += 1;
            const s = stack[k];
            if (x >= z.w or y >= z.h or s == clear or @as(usize, s) * 3 + 3 > table.len) continue;
            px[(y * z.w + x) * 4 ..][0..4].* = .{ table[@as(usize, s) * 3], table[@as(usize, s) * 3 + 1], table[@as(usize, s) * 3 + 2], 255 };
        }
    }
}
/// Interlaced pictures have every eighth line first.
fn line(y0: usize, h: usize, laced: bool) usize {
    if (!laced) return y0;
    var y = y0;
    inline for (.{ .{ 0, 8 }, .{ 4, 8 }, .{ 2, 4 }, .{ 1, 2 } }) |p| {
        const n = if (h > p[0]) (h - p[0] + p[1] - 1) / p[1] else 0;
        if (y < n) return p[0] + y * p[1];
        y -= n;
    }
    return 0;
}
