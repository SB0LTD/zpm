//! Windows bitmaps (BMP) into RGBA: 1, 4, 8, 16, 24 and 32 bits a pixel, with
//! masks of any place, and packed in runs (RLE8, RLE4), as Microsoft's "Bitmap
//! Storage" describes them.
//!
//! No heap and no memory beside the output. Bytes are untrusted.
const std = @import("std");

pub const Error = error{ NotBmp, Unsupported, Corrupt, Truncated, NoRoom };

const Packing = enum { plain, runs_8, runs_4 };

pub const Info = struct {
    width: u32,
    height: u32,
    from_top: bool = false,
    bits: u16,
    packing: Packing = .plain,
    /// Of 16 and 32 bits: red, green, blue, alpha.
    masks: [4]u32 = @splat(0),
    colors: []const u8 = "",
    color_bytes: usize = 4,
    pixels: []const u8,

    pub fn outBytes(self: *const Info) usize {
        return @as(usize, self.width) * self.height * 4;
    }
    /// Lines end at a multiple of 4 bytes.
    fn line(self: *const Info) usize {
        return (@as(usize, self.width) * self.bits + 31) / 32 * 4;
    }
};

fn int(comptime T: type, data: []const u8, at: usize) T {
    return std.mem.readInt(T, data[at..][0..@sizeOf(T)], .little);
}

pub fn readInfo(data: []const u8) Error!Info {
    if (data.len < 26 or !std.mem.eql(u8, data[0..2], "BM")) return error.NotBmp;
    const start = int(u32, data, 10);
    const head = int(u32, data, 14);
    if (head != 12 and head != 40 and head != 52 and head != 56 and head != 64 and head != 108 and head != 124) return error.Unsupported;
    if (data.len < 14 + @as(usize, head) or start > data.len) return error.Truncated;
    var info: Info = .{ .width = 0, .height = 0, .bits = 0, .pixels = data[start..] };
    const at = 14 + @as(usize, head);
    var used: usize = 0;
    var kind: u32 = 0;
    if (head == 12) {
        info.width = int(u16, data, 18);
        info.height = int(u16, data, 20);
        info.bits = int(u16, data, 24);
        info.color_bytes = 3;
    } else {
        const wide = int(i32, data, 18);
        const high = int(i32, data, 22);
        if (wide <= 0) return error.Corrupt;
        info.width = @intCast(wide);
        info.height = @abs(high);
        info.from_top = high < 0;
        info.bits = int(u16, data, 28);
        kind = int(u32, data, 30);
        used = int(u32, data, 46);
    }
    if (info.width == 0 or info.height == 0) return error.Corrupt;
    if (@as(u64, info.width) * info.height > 1 << 40) return error.Unsupported;
    switch (info.bits) {
        1, 4, 8 => {
            const most = @as(usize, 1) << @intCast(info.bits);
            if (used == 0 or used > most) used = most;
            // Files that hold fewer colours than they say are common.
            const room = if (start > at) start - at else 0;
            info.colors = data[at..][0..@min(used * info.color_bytes, room)];
        },
        16, 32 => {
            if (kind == 3 or kind == 6) {
                // Behind the short header or inside the longer ones: the same place.
                const count: usize = if (head > 52 or kind == 6) 4 else 3;
                if (data.len < 54 + count * 4) return error.Truncated;
                for (info.masks[0..count], 0..) |*m, i| m.* = int(u32, data, 54 + i * 4);
                for (info.masks) |m| if (m != 0) {
                    // One run of bits.
                    const low = m >> @intCast(@ctz(m));
                    if (low & (low +% 1) != 0) return error.Corrupt;
                };
                kind = 0;
            } else info.masks = if (info.bits == 16) .{ 0x7c00, 0x3e0, 0x1f, 0 } else .{ 0xff0000, 0xff00, 0xff, 0 };
        },
        24 => {},
        // 0: a JPEG or a PNG for a printer.
        else => return error.Unsupported,
    }
    if (kind == 1 and info.bits == 8) info.packing = .runs_8 else if (kind == 2 and info.bits == 4) info.packing = .runs_4 else if (kind != 0) return error.Unsupported;
    if (info.packing == .plain and info.pixels.len / info.height < info.line()) {
        // The last line may miss the bytes that fill it.
        const last = (@as(usize, info.width) * info.bits + 7) / 8;
        if (info.pixels.len < info.line() * (info.height - 1) + last) return error.Truncated;
    }
    return info;
}

/// `out` gets red, green, blue and alpha of each pixel, from the top left.
pub fn decode(info: *const Info, out: []u8) Error!void {
    if (out.len < info.outBytes()) return error.NoRoom;
    const w: usize = info.width;
    if (info.packing != .plain) return runs(info, out[0..info.outBytes()]);
    var clear = info.masks[3] != 0;
    for (0..info.height) |y| {
        const row = info.pixels[y * info.line() ..];
        const to = rowOf(info, out, y);
        for (0..w) |x| {
            const o = to[x * 4 ..][0..4];
            switch (info.bits) {
                24 => o.* = .{ row[x * 3 + 2], row[x * 3 + 1], row[x * 3], 255 },
                16, 32 => {
                    const v: u32 = if (info.bits == 16) int(u16, row, x * 2) else int(u32, row, x * 4);
                    for (o[0..3], info.masks[0..3]) |*c, m| c.* = spread(v, m);
                    o[3] = if (info.masks[3] == 0) 255 else spread(v, info.masks[3]);
                    if (o[3] != 0) clear = false;
                },
                else => {
                    const each = 8 / info.bits;
                    const shift: u3 = @intCast(8 - info.bits - (x % each) * info.bits);
                    o.* = colorOf(info, (row[x / each] >> shift) & @as(u8, @intCast((@as(u16, 1) << @intCast(info.bits)) - 1)));
                },
            }
        }
    }
    // Some programs leave alpha at 0 and mean a whole picture.
    if (clear) for (0..w * info.height) |i| {
        out[i * 4 + 3] = 255;
    };
}
fn rowOf(info: *const Info, out: []u8, y: usize) []u8 {
    const line = @as(usize, info.width) * 4;
    return out[(if (info.from_top) y else info.height - 1 - y) * line ..][0..line];
}
/// The bits of a mask as 0 to 255.
fn spread(v: u32, m: u32) u8 {
    if (m == 0) return 0;
    const low: u5 = @intCast(@ctz(m));
    const most: u64 = m >> low;
    return @intCast((@as(u64, (v & m) >> low) * 255 + most / 2) / most);
}
fn colorOf(info: *const Info, i: usize) [4]u8 {
    const at = i * info.color_bytes;
    if (at + 3 > info.colors.len) return .{ 0, 0, 0, 255 };
    return .{ info.colors[at + 2], info.colors[at + 1], info.colors[at], 255 };
}
/// Pairs of a count and a colour. A count of 0 ends a line or the picture,
/// moves on, or says that colours follow one by one. What is left out has the
/// first colour.
fn runs(info: *const Info, out: []u8) Error!void {
    const w: usize = info.width;
    const first = colorOf(info, 0);
    for (0..w * info.height) |i| out[i * 4 ..][0..4].* = first;
    const from = info.pixels;
    const four = info.packing == .runs_4;
    var at: usize = 0;
    var x: usize = 0;
    var y: usize = 0;
    while (y < info.height) {
        if (from.len - at < 2) return error.Truncated;
        const count: usize = from[at];
        const what: usize = from[at + 1];
        at += 2;
        if (count > 0) {
            for (0..count) |k| put(info, out, x + k, y, if (four) (if (k % 2 == 0) what >> 4 else what & 15) else what);
            x += count;
        } else switch (what) {
            0 => {
                x = 0;
                y += 1;
            },
            1 => return,
            2 => {
                if (from.len - at < 2) return error.Truncated;
                x += from[at];
                y += from[at + 1];
                at += 2;
            },
            else => {
                const bytes = if (four) (what + 1) / 2 else what;
                if (from.len - at < bytes) return error.Truncated;
                for (0..what) |k| {
                    const v = from[at + (if (four) k / 2 else k)];
                    put(info, out, x + k, y, if (four) (if (k % 2 == 0) v >> 4 else v & 15) else v);
                }
                x += what;
                at = @min(from.len, at + bytes + bytes % 2);
            },
        }
    }
}
fn put(info: *const Info, out: []u8, x: usize, y: usize, color: usize) void {
    if (x < info.width) rowOf(info, out, y)[x * 4 ..][0..4].* = colorOf(info, color);
}

const known = [_]struct { what: []const u8, width: u32, height: u32, crc: u32, hex: []const u8 }{
    .{ .what = "24 bits", .width = 7, .height = 5, .crc = 0x101704db, .hex = "424dae0000000000000036000000280000000700000005000000010018000000000078000000c40e0000c40e000000000000000000006e0c7f771393741aa6ff21b7ff28c75c2fd37836dd00000060097f731094ff17a9ff1ebcff25cdff2cda7c33e40000007b067f6d0d95ff14abff1bc0ff22d1ff29df7330ea0000007b037f640a966311adff18c2ff1fd48126e26c2ded00000063007f6f0796680ead7215c2731cd55c23e35a2aee000000" },
    .{ .what = "8 bits", .width = 9, .height = 5, .crc = 0xcdecb52d, .hex = "424d8a000000000000004e00000028000000090000000500000001000800000000003c000000c40e0000c40e00000600000006000000e3cada00c6f2890031bb44000f9a1500df846f00fd451200040404030005030004000000020202050300050302000000010101000503000501000000030303010204010203000000030303010204010203000000" },
    .{ .what = "1 bit", .width = 21, .height = 4, .crc = 0x90df87f5, .hex = "424d4e000000000000003e000000280000001500000004000000010001000000000010000000c40e0000c40e0000020000000200000000000000ffffff0049554000125558004aaa400012aaa800" },
    .{ .what = "32 bits", .width = 6, .height = 4, .crc = 0xfdaa210b, .hex = "424d960000000000000036000000280000000600000004000000010020000000000060000000c40e0000c40e0000000000000000000061097f00611094007817a900ff1ebc007b25cd00642cda0073067f00650d9500ff14ab00ff1bc000ff22d1007229df006d037f00710a96008011ad00ff18c2005a1fd4006826e20073007f0067079600680ead007e15c200721cd5006523e300" },
    .{ .what = "16 bits, from the top", .width = 5, .height = 3, .crc = 0x967a81f6, .hex = "424d6600000000000000420000002800000005000000fdffffff0100100003000000240000000000000000000000000000000000000000f80000e00700001f00000000007017e02e5046c05d00002823983a08527869e88000005046c05d3075a08c10a40000" },
    .{ .what = "runs of 8 bits", .width = 6, .height = 3, .crc = 0xa1ad4e4c, .hex = "424d5c000000000000004600000028000000060000000300000001000800010000001600000000000000000000000400000000000000030201001e0ac8003cfa0900f050460003010003020301000000000201000203000006020001" },
    .{ .what = "runs of 4 bits", .width = 6, .height = 2, .crc = 0x20210d83, .hex = "424d52000000000000004600000028000000060000000200000001000400020000000c00000000000000000000000400000000000000030201001e0ac8003cfa0900f0504600051200000003312002330001" },
};

test "bmp: the pixels that Pillow makes of them, and damage" {
    const t = std.testing;
    const S = struct {
        var file: [4096]u8 = undefined;
        var out: [64 << 10]u8 = undefined;
        fn go(data: []const u8) Error!Info {
            const info = try readInfo(data);
            if (info.outBytes() > out.len) return error.NoRoom;
            try decode(&info, &out);
            return info;
        }
    };
    for (known) |x| {
        const data = try std.fmt.hexToBytes(&S.file, x.hex);
        const info = S.go(data) catch |e| {
            std.debug.print("{s}: {t}\n", .{ x.what, e });
            return e;
        };
        try t.expect(info.width == x.width and info.height == x.height);
        t.expectEqual(x.crc, std.hash.Crc32.hash(S.out[0..info.outBytes()])) catch |e| {
            std.debug.print("{s}\n", .{x.what});
            return e;
        };
        // Whatever is in it, it ends.
        for (0..data.len) |n| _ = S.go(data[0..n]) catch {};
        for (data) |*byte| for ([_]u8{ 0x01, 0x10, 0x80, 0xff }) |flip| {
            byte.* ^= flip;
            _ = S.go(data) catch {};
            byte.* ^= flip;
        };
    }
}
