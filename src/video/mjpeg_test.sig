//! mjpeg.sig against libjpeg's files: the pictures in testdata/ were made
//! with Pillow (libjpeg-turbo) from the formula in `want`.
const std = @import("std");
const mjpeg = @import("mjpeg.sig");
const testing = std.testing;

const nodht = @embedFile("testdata/yuv422_nodht.jpg");
const rst420 = @embedFile("testdata/yuv420_rst.jpg");
const yuv444 = @embedFile("testdata/yuv444.jpg");
const grey = @embedFile("testdata/grey.jpg");
const odd420 = @embedFile("testdata/odd420.jpg");
const progressive = @embedFile("testdata/progressive.jpg");

var dec: mjpeg.Decoder = .{};
var out: [160 * 96 * 2]u8 = undefined;

fn want(x: u32, y: u32, w: u32, h: u32) [3]f64 {
    const l = ((x * 3 + y * 2) / 4) % 100 + 28 + ((x / 5 + y / 5) & 1) * 110;
    return .{ @floatFromInt(l), @floatFromInt(64 + x * 128 / w), @floatFromInt(64 + y * 128 / h) };
}

/// The mean error of luma and of chroma, against the formula.
fn errors(s: mjpeg.Size, colour: bool, video: bool) [2]f64 {
    const stride = ((s.w + 1) & ~@as(u32, 1)) * 2;
    var sum = [2]f64{ 0, 0 };
    var n = [2]f64{ 0, 0 };
    for (0..s.h) |yy| for (0..s.w) |xx| {
        const x: u32 = @intCast(xx);
        const y: u32 = @intCast(yy);
        const e = want(x, y, s.w, s.h);
        const got: f64 = @floatFromInt(out[y * stride + x * 2]);
        const l = if (video) 16 + e[0] * 219 / 255 else e[0];
        sum[0] += @abs(got - l);
        n[0] += 1;
        if (x & 1 != 0) continue;
        for (1..3) |k| {
            const c: f64 = @floatFromInt(out[y * stride + x * 2 + (if (k == 1) @as(usize, 1) else 3)]);
            const ec = if (!colour) 128 else if (video) 128 + (e[k] - 128) * 224 / 255 else e[k];
            sum[1] += @abs(c - ec);
            n[1] += 1;
        }
    };
    return .{ sum[0] / n[0], sum[1] / n[1] };
}

fn check(data: []const u8, w: u32, h: u32, colour: bool, video: bool) !void {
    @memset(&out, 0xaa);
    try testing.expectEqual(mjpeg.Size{ .w = w, .h = h }, try mjpeg.sizeOf(data));
    const s = try dec.decode(data, &out, .{ .video_range = video });
    try testing.expectEqual(mjpeg.Size{ .w = w, .h = h }, s);
    const e = errors(s, colour, video);
    errdefer std.debug.print("mean errors {d:.2} {d:.2}\n", .{ e[0], e[1] });
    try testing.expect(e[0] < 3.0);
    try testing.expect(e[1] < 1.6);
}

test "a camera's frame without Huffman tables, 4:2:2" {
    try testing.expect(std.mem.indexOf(u8, nodht, "\xff\xc4") == null);
    try check(nodht, 160, 96, true, true);
    try check(nodht, 160, 96, true, false);
}

test "4:2:0 with restart intervals and its own tables; 4:4:4; grey; a size that is no whole number of MCUs" {
    try check(rst420, 160, 96, true, true);
    try check(yuv444, 160, 96, true, true);
    try check(grey, 150, 90, false, true);
    try check(odd420, 75, 45, true, true);
    // (and the typical tables again after another frame's own)
    try check(nodht, 160, 96, true, true);
}

test "what is not a baseline JPEG says so" {
    try testing.expectError(error.Unsupported, dec.decode(progressive, &out, .{}));
    try testing.expectError(error.NotJpeg, dec.decode("no picture here, only words", &out, .{}));
    try testing.expectError(error.NotJpeg, dec.decode("", &out, .{}));
    try testing.expectError(error.TooLarge, dec.decode(nodht, out[0 .. out.len - 1], .{}));
}

test "bytes before the start of image" {
    var b: [3 + nodht.len]u8 = undefined;
    b[0..3].* = .{ 0, 0, 0 };
    @memcpy(b[3..], nodht);
    try check(&b, 160, 96, true, true);
}

test "a frame cut short anywhere is an error, and nothing is written past the picture" {
    // (its last two bytes are the end marker: without it the picture is
    // whole, as many cameras send it)
    _ = try dec.decode(nodht[0 .. nodht.len - 2], &out, .{});
    for (0..nodht.len - 3) |n| {
        // (up to seven bits of padding: the last byte may hold nothing)
        if (dec.decode(nodht[0..n], &out, .{})) |_| {
            try testing.expect(n >= nodht.len - 4);
        } else |_| {}
    }
}

test "damage anywhere never does more than an error" {
    var r = std.Random.DefaultPrng.init(7);
    var b: [16384]u8 = undefined;
    var guarded: [160 * 96 * 2 + 64]u8 = undefined;
    var bad: u32 = 0;
    for ([_][]const u8{ nodht, rst420, yuv444, grey, odd420 }) |file| {
        for (0..400) |_| {
            @memcpy(b[0..file.len], file);
            for (0..1 + r.random().uintLessThan(usize, 6)) |_| {
                b[r.random().uintLessThan(usize, file.len)] = r.random().int(u8);
            }
            @memset(guarded[out.len..], 0x5a);
            if (dec.decode(b[0..file.len], guarded[0..out.len], .{})) |_| {} else |_| bad += 1;
            for (guarded[out.len..]) |g| try testing.expectEqual(@as(u8, 0x5a), g);
        }
    }
    try testing.expect(bad > 100);
}

test "a missing piece in the middle: the restart markers catch it" {
    var b: [rst420.len]u8 = undefined;
    const cut = 100;
    const at = rst420.len / 2;
    @memcpy(b[0..at], rst420[0..at]);
    @memcpy(b[at .. b.len - cut], rst420[at + cut ..]);
    try testing.expect(std.meta.isError(dec.decode(b[0 .. b.len - cut], &out, .{})));
}
