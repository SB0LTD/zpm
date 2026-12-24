//! uvc.sig and mjpeg.sig together: a camera's payloads made a frame, and the
//! frame a picture. Run on its own (`sig test src/video/camera_test.sig`):
//! no module may import it, for each of the two is a module of its own in
//! the programs that use them.
const std = @import("std");
const uvc = @import("uvc.sig");
const mjpeg = @import("mjpeg.sig");
const testing = std.testing;

const picture = @embedFile("testdata/yuv422_nodht.jpg");

var bufs: [2][16384]u8 = undefined;
const Sink = struct {
    frame: []const u8 = &.{},
    pub fn done(s: *Sink, f: []u8) []u8 {
        s.frame = f;
        return if (f.ptr == &bufs[0]) &bufs[1] else &bufs[0];
    }
};

test "payloads to a picture" {
    var sink = Sink{};
    var a = uvc.Assembler{ .buf = &bufs[0] };
    var dec: mjpeg.Decoder = .{};
    var out: [160 * 96 * 2]u8 = undefined;
    for (0..3) |f| {
        var at: usize = 0;
        while (at < picture.len) {
            var p: [1024]u8 = undefined;
            const n: usize = @min(p.len - 2, picture.len - at);
            p[0..2].* = .{ 2, 0x80 | @as(u8, @intCast(f & 1)) | (if (at + n == picture.len) @as(u8, 2) else 0) };
            @memcpy(p[2..][0..n], picture[at..][0..n]);
            a.packet(p[0 .. n + 2], &sink);
            at += n;
        }
        try testing.expectEqual(@as(u32, @intCast(f + 1)), a.counts.frames);
        try testing.expectEqual(mjpeg.Size{ .w = 160, .h = 96 }, try dec.decode(sink.frame, &out, .{}));
    }
}
