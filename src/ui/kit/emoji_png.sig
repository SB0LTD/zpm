//! Reads the bundled emoji pictures: PNGs as Noto ships them, 72 x 72 RGBA,
//! one IDAT chunk, not interlaced. Nothing else: image/png_decode.sig reads
//! any PNG, but it cannot share a program with image/png_encode.sig as a
//! named module (that file's test imports it by path), and the kit needs the
//! encoder.

const std = @import("std");
const inflate = @import("inflate");

pub const SIDE = 72;
const ROW = SIDE * 4;

/// `raw` is scratch space. Straight (not premultiplied) RGBA.
pub fn decode(png: []const u8, inf: *inflate.Inflate, raw: *[(ROW + 1) * SIDE]u8, out: *[ROW * SIDE]u8) error{BadImage}!void {
    const at = 8 + 25; // the signature, then IHDR
    if (png.len < at + 8 + 6 or !std.mem.eql(u8, png[12..16], "IHDR") or !std.mem.eql(u8, png[at + 4 ..][0..4], "IDAT")) return error.BadImage;
    if (std.mem.readInt(u32, png[16..20], .big) != SIDE or std.mem.readInt(u32, png[20..24], .big) != SIDE) return error.BadImage;
    if (!std.mem.eql(u8, png[24..29], &.{ 8, 6, 0, 0, 0 })) return error.BadImage;
    const len: usize = std.mem.readInt(u32, png[at..][0..4], .big);
    if (len < 6 or len > png.len - at - 8) return error.BadImage;
    inf.* = inflate.Inflate.init();
    const r = inf.decompress(png[at + 10 ..][0 .. len - 6], raw) catch return error.BadImage;
    if (r.out_produced != raw.len) return error.BadImage;
    for (0..SIDE) |y| {
        const filter = raw[y * (ROW + 1)];
        const src = raw[y * (ROW + 1) + 1 ..][0..ROW];
        for (0..ROW) |x| {
            const a: i32 = if (x >= 4) out[y * ROW + x - 4] else 0;
            const b: i32 = if (y > 0) out[(y - 1) * ROW + x] else 0;
            const c: i32 = if (x >= 4 and y > 0) out[(y - 1) * ROW + x - 4] else 0;
            const guess: i32 = switch (filter) {
                0 => 0,
                1 => a,
                2 => b,
                3 => @divFloor(a + b, 2),
                4 => paeth(a, b, c),
                else => return error.BadImage,
            };
            out[y * ROW + x] = src[x] +% @as(u8, @intCast(guess));
        }
    }
}

fn paeth(a: i32, b: i32, c: i32) i32 {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    if (pa <= pb and pa <= pc) return a;
    return if (pb <= pc) b else c;
}
