const std = @import("std");
const usb = @import("usb.sig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

// The AX201's configuration (lsusb of an 8087:0026): interrupt IN 0x81,
// bulk OUT 0x02, bulk IN 0x82, then the SCO interface.
const ax201 = [_]u8{
    9,    2,    0xc8, 0,    2,    1,    0, 0xe0, 0,
    9,    4,    0,    0,    3,    0xe0, 1, 1,    0,
    7,    5,    0x81, 3,    0x40, 0,    1, 7,    5,
    0x02, 2,    0x40, 0,    1,    7,    5, 0x82, 2,
    0x40, 0,    1,    9,    4,    1,    0, 2,    0xe0,
    1,    1,    0,    7,    5,    0x03, 1, 0,    0,
    1,    7,    5,    0x83, 1,    0,    0, 1,    9,
    4,    1,    1,    2,    0xe0, 1,    1, 0,    7,
    5,    0x03, 1,    9,    0,    1,    7, 5,    0x83,
    1,    9,    0,    1,
};

test "the adapter's interface and its three endpoints" {
    const a = usb.find(&ax201, 0).?;
    try expectEqual(@as(u8, 0x81), a.events.address);
    try expectEqual(@as(u8, 0x82), a.acl_in.address);
    try expectEqual(@as(u8, 0x02), a.acl_out.address);
    try expectEqual(@as(u16, 64), a.events.max_packet);
    try expect(usb.find(&ax201, 1) == null); // (SCO only)
    var n: usize = 0;
    while (n < 39) : (n += 1) try expect(usb.find(ax201[0..n], 0) == null);
}

const Sink = struct {
    n: usize = 0,
    bytes: usize = 0,
    last: [usb.ACL_MAX]u8 = undefined,
    last_len: usize = 0,
    fn packet(s: *Sink, p: []const u8) void {
        s.n += 1;
        s.bytes += p.len;
        s.last_len = p.len;
        @memcpy(s.last[0..p.len], p);
    }
};

test "events come whole however the endpoint cuts them" {
    var stream: [600]u8 = undefined;
    var len: usize = 0;
    var want: usize = 0;
    for ([_]u8{ 4, 0, 255, 14, 62 }) |n| {
        stream[len] = 0x0e;
        stream[len + 1] = n;
        for (stream[len + 2 ..][0..n], 0..) |*b, i| b.* = @truncate(i);
        len += 2 + @as(usize, n);
        want += 1;
    }
    for ([_]usize{ 1, 2, 3, 16, 64, 600 }) |cut| {
        var p = usb.Events{};
        var s = Sink{};
        var at: usize = 0;
        while (at < len) : (at += cut) p.take(stream[at..@min(at + cut, len)], &s, Sink.packet);
        try expectEqual(want, s.n);
        try expectEqual(len, s.bytes);
        try expectEqual(@as(usize, 64), s.last_len);
        try expectEqual(@as(u8, 61), s.last[63]);
    }
}

test "ACL: a packet over several transfers, and one too long to be real" {
    var p = usb.Acl{};
    var s = Sink{};
    var pkt = [_]u8{7} ** 104;
    pkt[0..4].* = .{ 0x40, 0x20, 100, 0 };
    p.take(pkt[0..64], &s, Sink.packet);
    try expectEqual(@as(usize, 0), s.n);
    p.take(pkt[64..], &s, Sink.packet);
    try expectEqual(@as(usize, 1), s.n);
    try std.testing.expectEqualSlices(u8, &pkt, s.last[0..s.last_len]);
    p.take(&.{ 0x40, 0x20, 0xff, 0xff, 1, 2, 3 }, &s, Sink.packet);
    try expectEqual(@as(u32, 1), p.dropped);
    p.take(&pkt, &s, Sink.packet);
    try expectEqual(@as(usize, 2), s.n);
}
