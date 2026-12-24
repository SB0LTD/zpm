//! uvc.sig against real cameras' descriptors and payload streams built from
//! the specification (UVC 1.5, 2.4.3).
//!
//! The descriptors in testdata/ were put back into bytes from `lsusb -v`
//! listings people published; each comes to exactly its own wTotalLength.
//!   asus:    04f2:b57a "USB2.0 HD UVC WebCam" in an ASUS VivoBook N580VD
//!   dell:    0bda:58f4 a laptop's colour and infrared cameras
//!   philips: 04f2:b612 a monitor's colour and infrared cameras, UVC 1.5
//!   foxlink: 05c8:0808 a laptop's colour and infrared cameras, UVC 1.5
//!   c920, c930e: 046d:082d and 046d:0843, Logitech's
//!   arc:     05a3:9420 a bare camera board
const std = @import("std");
const uvc = @import("uvc.sig");
const testing = std.testing;

const asus = @embedFile("testdata/uvc_asus.bin");
const dell = @embedFile("testdata/uvc_dell.bin");
const philips = @embedFile("testdata/uvc_philips.bin");
const foxlink = @embedFile("testdata/uvc_foxlink.bin");
const c920 = @embedFile("testdata/uvc_c920.bin");
const c930e = @embedFile("testdata/uvc_c930e.bin");
const arc = @embedFile("testdata/uvc_arc.bin");
const picture = @embedFile("testdata/yuv422_nodht.jpg");

var cams: uvc.Cameras = .{};

const Expect = struct {
    cfg: []const u8,
    cameras: u8,
    streaming: u8,
    version: u16,
    modes: u8,
    alts: u8,
    /// Format and frame index for 640 x 480 and for 1280 x 720.
    vga: [2]u8,
    hd: [2]u8,
};

test "seven real cameras: the colour one, its modes and its alternates" {
    // (counted in the listings)
    const all = [_]Expect{
        .{ .cfg = asus, .cameras = 1, .streaming = 1, .version = 0x100, .modes = 12, .alts = 7, .vga = .{ 1, 6 }, .hd = .{ 1, 1 } },
        .{ .cfg = dell, .cameras = 2, .streaming = 1, .version = 0x100, .modes = 10, .alts = 7, .vga = .{ 1, 1 }, .hd = .{ 1, 4 } },
        .{ .cfg = philips, .cameras = 2, .streaming = 1, .version = 0x150, .modes = 12, .alts = 11, .vga = .{ 1, 1 }, .hd = .{ 1, 3 } },
        .{ .cfg = foxlink, .cameras = 2, .streaming = 1, .version = 0x150, .modes = 13, .alts = 7, .vga = .{ 2, 1 }, .hd = .{ 2, 8 } },
        .{ .cfg = c920, .cameras = 1, .streaming = 1, .version = 0x100, .modes = 36, .alts = 11, .vga = .{ 3, 1 }, .hd = .{ 3, 15 } },
        .{ .cfg = c930e, .cameras = 1, .streaming = 1, .version = 0x100, .modes = 36, .alts = 11, .vga = .{ 2, 1 }, .hd = .{ 2, 15 } },
        .{ .cfg = arc, .cameras = 1, .streaming = 1, .version = 0x100, .modes = 9, .alts = 6, .vga = .{ 1, 3 }, .hd = .{ 1, 1 } },
    };
    for (all) |e| {
        uvc.parse(e.cfg, 3, &cams);
        try testing.expectEqual(e.cameras, cams.n);
        const c = cams.best().?;
        try testing.expectEqual(e.streaming, c.streaming);
        try testing.expectEqual(e.version, c.version);
        try testing.expectEqual(e.modes, c.nmodes);
        try testing.expectEqual(e.alts, c.nalts);
        const vga = uvc.choose(c, .{ .w = 640, .h = 480 }).?;
        try testing.expectEqual(e.vga, [2]u8{ vga.format, vga.frame });
        const hd = uvc.choose(c, .{ .w = 1280, .h = 720 }).?;
        try testing.expectEqual(e.hd, [2]u8{ hd.format, hd.frame });
        try testing.expectEqual(@as(u32, 30), hd.fps());
        try testing.expectEqual(uvc.Pixels.mjpeg, hd.pixels);
    }
}

test "an infrared camera alone is no camera to look through" {
    uvc.parse(dell, 3, &cams);
    try testing.expectEqual(uvc.Pixels.grey, cams.list[1].modes[0].pixels);
    try testing.expectEqual(@as(u32, 0), cams.list[1].score());
    cams.n = 1;
    cams.list[0] = cams.list[1];
    try testing.expect(cams.best() == null);
    // One that calls its picture YUY2 loses to one with MJPEG, larger or not.
    uvc.parse(dell, 3, &cams);
    cams.list[1].modes[0].pixels = .yuy2;
    cams.list[1].modes[0].w = 4000;
    try testing.expectEqual(@as(u8, 1), cams.best().?.streaming);
}

test "the endpoint: high-bandwidth packets, the smallest alternate that carries the payload" {
    uvc.parse(asus, 3, &cams);
    const c = cams.best().?;
    // 7: 3 x 1024; 6: 3 x 896; 4: 2 x 768 (wMaxPacketSize 0x1400, 0x1380, 0x0b00)
    try testing.expectEqual(@as(u32, 3072), c.alts[6].bytes);
    try testing.expectEqual(@as(u8, 3), c.alts[6].packets);
    try testing.expectEqual(@as(u16, 1024), c.alts[6].packet);
    try testing.expectEqual(@as(u8, 7), uvc.alternate(c, 3072, 4096).?.alt);
    try testing.expectEqual(@as(u8, 4), uvc.alternate(c, 1100, 4096).?.alt);
    try testing.expectEqual(@as(u8, 1), uvc.alternate(c, 128, 4096).?.alt);
    // (none carries it: the largest; nor may a host's limit be passed)
    try testing.expectEqual(@as(u8, 7), uvc.alternate(c, 9000, 4096).?.alt);
    try testing.expectEqual(@as(u8, 3), uvc.alternate(c, 9000, 1024).?.alt);
    try testing.expect(uvc.alternate(c, 100, 64) == null);
}

test "the mode: without MJPEG, within the bus, larger when the size is not there" {
    uvc.parse(asus, 3, &cams);
    const c = cams.best().?;
    const yuv = uvc.choose(c, .{ .w = 640, .h = 480, .no_mjpeg = true }).?;
    try testing.expectEqual(uvc.Pixels.yuy2, yuv.pixels);
    try testing.expectEqual(@as(u16, 640), yuv.w);
    // (30 a second at 640 x 480 before 10 a second at 1280 x 720)
    try testing.expectEqual(@as(u16, 640), uvc.choose(c, .{ .w = 1280, .h = 720, .no_mjpeg = true }).?.w);
    // A full-speed bus: only the small pictures.
    const small = uvc.choose(c, .{ .w = 640, .h = 480, .no_mjpeg = true, .bytes_per_second = 6_000_000 }).?;
    try testing.expect(@as(u32, small.w) * small.h <= 352 * 288);
    // 848 x 480 covers 800 x 450, and is the smallest that does.
    uvc.parse(dell, 3, &cams);
    try testing.expectEqual(@as(u16, 848), uvc.choose(cams.best().?, .{ .w = 800, .h = 450 }).?.w);
    try testing.expect(uvc.choose(&cams.list[1], .{ .w = 640, .h = 480 }) == null);
}

/// A configuration made here: one camera, SuperSpeed or bulk.
const Made = struct {
    b: [512]u8 = undefined,
    n: usize = 0,

    fn add(m: *Made, d: []const u8) void {
        m.b[m.n] = @intCast(d.len + 1);
        @memcpy(m.b[m.n + 1 ..][0..d.len], d);
        m.n += d.len + 1;
    }

    fn head(m: *Made) void {
        m.add(&.{ 2, 0, 0, 2, 1, 0, 0x80, 250 });
        m.add(&.{ 4, 0, 0, 0, 0x0e, 1, 0, 0 });
        m.add(&.{ 0x24, 1, 0x10, 0x01, 13, 0, 0, 0, 0, 0, 1, 1 });
    }

    fn formats(m: *Made) void {
        m.add(&.{ 0x24, 1, 1, 0, 0, 0x81, 0, 2, 0, 0, 0, 1, 0 });
        // MJPEG, 1280 x 720, any interval from 1/60 s to 1 s by 1 ms
        m.add(&.{ 0x24, 6, 1, 1, 1, 1, 0, 0, 0, 0 });
        var f = [_]u8{0} ** 37;
        f[0..5].* = .{ 0x24, 7, 1, 0, 0 };
        std.mem.writeInt(u16, f[4..6], 1280, .little);
        std.mem.writeInt(u16, f[6..8], 720, .little);
        std.mem.writeInt(u32, f[20..24], 333333, .little);
        std.mem.writeInt(u32, f[25..29], 166666, .little);
        std.mem.writeInt(u32, f[29..33], 10_000_000, .little);
        std.mem.writeInt(u32, f[33..37], 10_000, .little);
        m.add(&f);
    }
};

test "a SuperSpeed camera: the companion's burst; any interval of a range" {
    var m = Made{};
    m.head();
    m.add(&.{ 4, 1, 0, 0, 0x0e, 2, 0, 0 });
    m.formats();
    m.add(&.{ 4, 1, 1, 1, 0x0e, 2, 0, 0 });
    m.add(&.{ 5, 0x81, 5, 0x00, 0x04, 1 });
    m.add(&.{ 0x30, 2, 0, 0x00, 0x0c });
    m.add(&.{ 4, 1, 2, 1, 0x0e, 2, 0, 0 });
    m.add(&.{ 5, 0x81, 5, 0x00, 0x04, 1 });
    m.add(&.{ 0x30, 15, 2, 0x00, 0xc0 });
    uvc.parse(m.b[0..m.n], 4, &cams);
    const c = cams.best().?;
    try testing.expectEqual(@as(u8, 34), c.controlBytes());
    try testing.expectEqual(@as(u8, 2), c.nalts);
    try testing.expectEqual(@as(u8, 3), c.alts[0].packets);
    try testing.expectEqual(@as(u32, 3072), c.alts[0].bytes);
    try testing.expectEqual(@as(u32, 49152), c.alts[1].bytes);
    try testing.expectEqual(@as(u8, 2), c.alts[1].mult);
    try testing.expectEqual(@as(u8, 1), uvc.alternate(c, 40000, 4096).?.alt);
    try testing.expectEqual(@as(u32, 326666), c.modes[0].interval);
}

test "a camera that streams over bulk" {
    var m = Made{};
    m.head();
    m.add(&.{ 4, 1, 0, 1, 0x0e, 2, 0, 0 });
    m.formats();
    m.add(&.{ 5, 0x81, 2, 0x00, 0x02, 0 });
    uvc.parse(m.b[0..m.n], 3, &cams);
    const c = cams.best().?;
    const a = uvc.alternate(c, 1 << 20, 3072).?;
    try testing.expect(a.bulk());
    try testing.expectEqual(@as(u8, 0), a.alt);
    try testing.expectEqual(@as(u16, 512), a.packet);
}

test "descriptors cut short or damaged: never past the end" {
    var b: [4096]u8 = undefined;
    var r = std.Random.DefaultPrng.init(3);
    for ([_][]const u8{ asus, philips, c920 }) |cfg| {
        for (0..cfg.len) |n| uvc.parse(cfg[0..n], 3, &cams);
        for (0..2000) |_| {
            @memcpy(b[0..cfg.len], cfg);
            for (0..4) |_| b[r.random().uintLessThan(usize, cfg.len)] = r.random().int(u8);
            uvc.parse(b[0..cfg.len], r.random().uintLessThan(u8, 6), &cams);
            if (cams.best()) |c| {
                _ = uvc.choose(c, .{ .w = 640, .h = 480 });
                _ = uvc.alternate(c, 3072, 4096);
            }
        }
    }
}

test "PROBE and COMMIT, byte by byte (UVC 1.5, table 4-75)" {
    var b: [48]u8 = undefined;
    const p = uvc.Probe{ .format = 1, .frame = 6, .interval = 333333, .max_frame = 0x11223344, .payload = 0xc00 };
    const got = p.write(&b, 26);
    try testing.expectEqualSlices(u8, &.{
        1, 0, 1, 6, // bmHint, bFormatIndex, bFrameIndex
        0x15, 0x16, 0x05, 0, // dwFrameInterval
        0,    0,    0,    0,
        0,    0,    0,    0,
        0,    0,
        0x44, 0x33, 0x22, 0x11, // dwMaxVideoFrameSize
        0x00, 0x0c, 0x00, 0x00, // dwMaxPayloadTransferSize
    }, got);
    const m = uvc.Mode{ .pixels = .yuy2, .w = 640, .h = 480, .interval = 333333 };
    const back = uvc.Probe.read(got, m).?;
    try testing.expectEqual(@as(u32, 0xc00), back.payload);
    // (an uncompressed frame has the size it has, whatever the camera says)
    try testing.expectEqual(@as(u32, 614400), back.max_frame);
    b[24] = 0xff;
    b[25] = 0xff;
    try testing.expectEqual(@as(u32, 0xc00), uvc.Probe.read(b[0..26], m).?.payload);
    try testing.expect(uvc.Probe.read(b[0..25], m) == null);
}

// ── Streams ─────────────────────────────────────────────────────────────────

/// Two buffers in turn, and what came.
const Sink = struct {
    bufs: [2][40000]u8 = undefined,
    at: u1 = 0,
    n: u32 = 0,
    last: []const u8 = &.{},

    pub fn done(s: *Sink, frame: []u8) []u8 {
        s.last = frame;
        s.n += 1;
        s.at ^= 1;
        return &s.bufs[s.at];
    }
};
var sink: Sink = .{};

fn fresh(exact: u32) uvc.Assembler {
    sink = .{};
    return .{ .buf = &sink.bufs[0], .exact = exact };
}

/// A camera's stream: frames cut into payloads, headers with a presentation
/// time and a source clock (12 bytes), FID turning with every frame, empty
/// payloads (header only) between frames.
const Camera = struct {
    fid: u1 = 0,
    payload: usize = 3072,
    /// Which packet of the frame is dropped, or damaged.
    drop: ?usize = null,
    err: ?usize = null,
    no_eof: bool = false,
    fixed_fid: bool = false,
    pkt: [3072]u8 = undefined,

    fn header(c: *Camera, eof: bool, err: bool) void {
        c.pkt[0] = 12;
        c.pkt[1] = 0x80 | 0x0c | @as(u8, c.fid) | (if (eof) @as(u8, 2) else 0) | (if (err) @as(u8, 0x40) else 0);
        @memset(c.pkt[2..12], 0x77);
    }

    fn send(c: *Camera, a: *uvc.Assembler, frame: []const u8) void {
        var at: usize = 0;
        var k: usize = 0;
        while (at < frame.len) : (k += 1) {
            const n = @min(frame.len - at, c.payload - 12);
            const end = at + n == frame.len;
            c.header(end and !c.no_eof, c.err != null and c.err.? == k);
            @memcpy(c.pkt[12..][0..n], frame[at..][0..n]);
            at += n;
            if (c.drop != null and c.drop.? == k) a.lost() else a.packet(c.pkt[0 .. 12 + n], &sink);
            if (k & 1 == 1) a.packet(&.{}, &sink); // an interval with nothing
        }
        if (!c.no_eof) for (0..3) |_| {
            c.header(false, false);
            a.packet(c.pkt[0..12], &sink);
        };
        if (!c.fixed_fid) c.fid ^= 1;
    }
};

test "frames come out whole" {
    var a = fresh(0);
    var c = Camera{ .payload = 1024 };
    for (0..5) |k| {
        c.send(&a, picture);
        try testing.expectEqual(@as(u32, @intCast(k + 1)), sink.n);
        try testing.expectEqualSlices(u8, picture, sink.last);
    }
    try testing.expectEqual(uvc.Counts{ .frames = 5 }, a.counts);
}

test "a dropped packet costs its frame and no other" {
    const packets = (picture.len + 1011) / 1012;
    for (0..packets) |k| {
        var a = fresh(0);
        var c = Camera{ .payload = 1024 };
        c.send(&a, picture);
        c.drop = k;
        c.send(&a, picture);
        c.drop = null;
        c.send(&a, picture);
        c.send(&a, picture);
        // (the first packet lost: the frame starts without its beginning)
        try testing.expectEqual(@as(u32, 3), sink.n);
        try testing.expectEqual(@as(u32, 1), a.counts.bad);
        try testing.expectEqualSlices(u8, picture, sink.last);
    }
}

test "the camera's error bit, a header that makes no sense, a frame too long" {
    var a = fresh(0);
    var c = Camera{ .err = 1 };
    c.send(&a, picture);
    c.err = null;
    try testing.expectEqual(@as(u32, 0), sink.n);
    try testing.expectEqual(@as(u32, 1), a.counts.errors);
    c.send(&a, picture);
    try testing.expectEqual(@as(u32, 1), sink.n);
    // Header lengths of 0, 1 and past the packet's end.
    c.header(false, false);
    for ([_]u8{ 0, 1, 200 }) |n| {
        c.pkt[0] = n;
        a.packet(c.pkt[0..100], &sink);
    }
    a.packet(c.pkt[0..1], &sink);
    try testing.expectEqual(@as(u32, 4), a.counts.headers);
    c.send(&a, picture);
    try testing.expectEqual(@as(u32, 2), sink.n);
    var long: [50000]u8 = undefined;
    @memset(&long, 1);
    long[0..2].* = .{ 0xff, 0xd8 };
    c.send(&a, &long);
    try testing.expectEqual(@as(u32, 2), sink.n);
    c.send(&a, picture);
    try testing.expectEqual(@as(u32, 3), sink.n);
}

test "no end marks: the turn of FID ends a frame; a FID that never turns: the start of image begins one" {
    var a = fresh(0);
    var c = Camera{ .no_eof = true };
    for (0..4) |_| c.send(&a, picture);
    try testing.expectEqual(@as(u32, 3), sink.n);
    try testing.expectEqualSlices(u8, picture, sink.last);
    a = fresh(0);
    c = .{ .fixed_fid = true };
    for (0..4) |_| c.send(&a, picture);
    try testing.expectEqual(@as(u32, 4), sink.n);
    try testing.expectEqualSlices(u8, picture, sink.last);
}

test "an uncompressed frame is its exact size or nothing" {
    var raw: [96 * 64 * 2]u8 = undefined;
    for (&raw, 0..) |*x, i| x.* = @truncate(i * 7);
    var a = fresh(raw.len);
    var c = Camera{};
    c.send(&a, raw[0 .. raw.len - 2]);
    try testing.expectEqual(@as(u32, 0), sink.n);
    c.send(&a, &raw);
    try testing.expectEqual(@as(u32, 1), sink.n);
    try testing.expectEqualSlices(u8, &raw, sink.last);
    c.drop = 1;
    c.send(&a, &raw);
    try testing.expectEqual(@as(u32, 1), sink.n);
}

test "bulk: a payload over several transfers, ended by a short one or by its full size" {
    // One payload a frame, larger than a transfer.
    var whole: [picture.len + 12]u8 = undefined;
    @memcpy(whole[12..], picture);
    var a = fresh(0);
    for (0..3) |k| {
        whole[0] = 12;
        whole[1] = 0x82 | @as(u8, @intCast(k & 1));
        var at: usize = 0;
        while (at < whole.len) {
            const n = @min(4096, whole.len - at);
            a.chunk(whole[at..][0..n], 4096, 1 << 20, &sink);
            at += n;
        }
    }
    try testing.expectEqual(@as(u32, 3), sink.n);
    try testing.expectEqualSlices(u8, picture, sink.last);
    // Payloads of 8192 bytes, two transfers each, the last one short.
    a = fresh(0);
    for (0..2) |f| {
        var at: usize = 0;
        while (at < picture.len) {
            var pay: [8192]u8 = undefined;
            const n: usize = @min(8180, picture.len - at);
            pay[0] = 12;
            pay[1] = 0x80 | @as(u8, @intCast(f)) | (if (at + n == picture.len) @as(u8, 2) else 0);
            @memcpy(pay[12..][0..n], picture[at..][0..n]);
            at += n;
            a.chunk(pay[0..@min(4096, n + 12)], 4096, 8192, &sink);
            if (n + 12 > 4096) a.chunk(pay[4096 .. n + 12], 4096, 8192, &sink);
        }
    }
    try testing.expectEqual(@as(u32, 2), sink.n);
    try testing.expectEqualSlices(u8, picture, sink.last);
}

test "any bytes at all" {
    var r = std.Random.DefaultPrng.init(11);
    var a = fresh(0);
    var p: [600]u8 = undefined;
    for (0..20000) |_| {
        r.random().bytes(&p);
        if (r.random().boolean()) p[0] = 12;
        const n = r.random().uintLessThan(usize, p.len);
        switch (r.random().uintLessThan(u8, 8)) {
            0 => a.lost(),
            1...4 => a.packet(p[0..n], &sink),
            else => a.chunk(p[0..n], 512, r.random().uintLessThan(u32, 3000), &sink),
        }
    }
}

test "NV12, I420, UYVY and grey as YUYV" {
    const four = uvc.Mode{ .pixels = .nv12, .w = 4, .h = 2 };
    var out: [16]u8 = undefined;
    const want = [_]u8{ 1, 50, 2, 60, 3, 51, 4, 61, 5, 50, 6, 60, 7, 51, 8, 61 };
    try testing.expect(uvc.toYuyv(four, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 50, 60, 51, 61 }, &out));
    try testing.expectEqual(want, out);
    try testing.expect(uvc.toYuyv(.{ .pixels = .i420, .w = 4, .h = 2 }, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 50, 51, 60, 61 }, &out));
    try testing.expectEqual(want, out);
    var uy: [16]u8 = undefined;
    for (0..8) |i| uy[i * 2 ..][0..2].* = .{ want[i * 2 + 1], want[i * 2] };
    try testing.expect(uvc.toYuyv(.{ .pixels = .uyvy, .w = 4, .h = 2 }, &uy, &out));
    try testing.expectEqual(want, out);
    try testing.expect(!uvc.toYuyv(four, uy[0..11], &out));
}

test "another size: the middle in the new shape, a flat picture stays flat" {
    var in: [64 * 48 * 2]u8 = undefined;
    var out: [128 * 72 * 2]u8 = undefined;
    for (0..64 * 48 / 2) |i| in[i * 4 ..][0..4].* = .{ 90, 40, 90, 200 };
    try testing.expect(uvc.scale(&in, 64, 48, &out, 128, 72));
    for (0..128 * 72 / 2) |i| try testing.expectEqual([4]u8{ 90, 40, 90, 200 }, out[i * 4 ..][0..4].*);
    // The same size: the same picture. (A ramp, so any slip shows.)
    for (0..64 * 48) |i| in[i * 2] = @truncate((i % 64) * 3 + i / 64);
    try testing.expect(uvc.scale(&in, 64, 48, &out, 64, 48));
    try testing.expectEqualSlices(u8, &in, out[0..in.len]);
    try testing.expect(!uvc.scale(&in, 64, 48, out[0..100], 128, 72));
}
