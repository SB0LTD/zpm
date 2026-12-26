const std = @import("std");
const wifi = @import("intel_wifi.sig");
const fake = @import("intel_wifi_fake.sig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Device = wifi.Device(fake.Chip);

var ram: [fake.Chip.ram_bytes]u8 align(4096) = undefined;
var chip: fake.Chip = undefined;
var file: [16384]u8 = undefined;
var firmware: wifi.Firmware = .{};
var device: Device = undefined;

fn setup() !void {
    @memset(&ram, 0xee);
    chip = .{ .ram = &ram };
    device = .{ .io = &chip, .mem = chip.memory(), .platform = wifi.platform(0xa0f0).?, .link_ltr = true };
    try firmware.parse(fake.firmwareFile(&file));
}

const bssid = [6]u8{ 2, 6, 7, 8, 9, 10 };
fn testLink(channel: u8, aid: u16) wifi.Link {
    return .{
        .mac = device.mac,
        .bssid = bssid,
        .channel = channel,
        .rates = wifi.rates_24[2..10],
        .timing = .{ .tsf = 5_000_000, .heard_at = 700, .interval = 100, .dtim_count = 1, .dtim_period = 2 },
        .aid = aid,
    };
}

test "each chipset revision gets its own firmware" {
    try expectEqual(@as(u32, 0x338), wifi.normalizeRevision(0x332));
    try expect(std.mem.endsWith(u8, wifi.firmwarePath(0x338), "Qu-c0-hr-b0-77.ucode"));
    try expect(std.mem.endsWith(u8, wifi.firmwarePath(wifi.normalizeRevision(0x351)), "QuZ-a0-hr-b0-77.ucode"));
    try expect(std.mem.endsWith(u8, wifi.firmwarePath(0x334), "Qu-b0-hr-b0-77.ucode"));
    try expect(wifi.olderRadio(0x105110) and !wifi.olderRadio(0x10a100));
    try expect(wifi.platform(0x2723) == null);
}

test "firmware file: sections, capabilities, versions, and damaged files" {
    const f = fake.firmwareFile(&file);
    try firmware.parse(f);
    try expect(firmware.lmac == 2 and firmware.umac == 1 and firmware.paging == 1 and firmware.pages() == 5);
    try expect(firmware.txAntennas() == 3 and firmware.rxAntennas() == 3);
    try expect(firmware.hasCapa(1) and firmware.hasCapa(74) and firmware.hasCapa(89) and !firmware.hasCapa(12) and !firmware.hasApi(68));
    var n: usize = 0;
    while (n < f.len) : (n += 37) {
        firmware.parse(f[0..n]) catch continue;
        return error.TestUnexpectedResult;
    }
    f[f.len - 2] = 2; // another key command
    try std.testing.expectError(error.UnsupportedFirmware, firmware.parse(f));
}

test "start: firmware loaded, address and permitted channels read" {
    try setup();
    try device.start(&firmware);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x11, 0x22, 0x33, 0x44, 0x55 }, &device.mac);
    // (the regulatory answer replaces the wider table of the chip)
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 36, 40, 44, 48 }, device.channels[0..device.channel_count]);
    try expect(chip.count(0x1ee) == 1 and chip.count(0x500) == 0);
    // Too hot is a fault; and again from a running state, as after any.
    chip.notice(4, 0xfe, &.{ 0, 0, 0, 0 });
    device.poll();
    try expect(device.faulted);
    chip.fault();
    device.poll();
    try expect(device.faulted);
    try std.testing.expectError(error.FirmwareFault, device.scan());
    device.stop();
    try device.start(&firmware);
    try expect(!device.faulted and chip.boots == 2);
}

test "start: a radio switched off, dead firmware, refused and lost commands are told apart" {
    try setup();
    chip.radio_switch_off = true;
    try std.testing.expectError(error.RadioOff, device.start(&firmware));
    try setup();
    chip.never_alive = true;
    try std.testing.expectError(error.AliveTimeout, device.start(&firmware));
    try setup();
    chip.refuse = 0x201;
    try std.testing.expectError(error.CommandRefused, device.start(&firmware));
    try expectEqual([2]u8{ 2, 1 }, device.last_command);
    try setup();
    chip.mute = 0x19b;
    try std.testing.expectError(error.CommandTimeout, device.start(&firmware));
}

var frame_header: [24]u8 = undefined;
var frame_body: [2048]u8 = undefined;
var frame_len: usize = 0;
var frame_encrypted = false;
fn onSent(h: []const u8, b: []const u8, encrypt: bool) void {
    frame_header = h[0..24].*;
    @memcpy(frame_body[0..b.len], b);
    frame_len = b.len;
    frame_encrypted = encrypt;
}
var heard: ?wifi.Mpdu = null;
var heard_body: [2048]u8 = undefined;
fn onHeard(m: wifi.Mpdu) void {
    heard = m;
    @memcpy(heard_body[0..m.body.len], m.body);
    heard.?.body = heard_body[0..m.body.len];
}

test "scan: permitted channels in both bands, and a stop" {
    try setup();
    try device.start(&firmware);
    try device.scan();
    try expect(device.scanning and chip.scan_count == 15 and chip.scan_channels[11] == 36);
    chip.scanDone();
    device.poll();
    try expect(!device.scanning);
    try device.scan();
    try device.stopScan();
    try expect(!device.scanning and chip.count(0x10e) == 1);
}

test "an access point's whole life, on both bands, twice" {
    try setup();
    try device.start(&firmware);
    chip.sent = onSent;
    for ([_]u8{ 6, 44, 6 }) |channel| {
        try device.attach(testLink(channel, 0));
        device.poll();
        try expect(chip.phy == channel and chip.queues[0].on and !chip.queues[1].on and device.protection == .held);
        const h = [_]u8{0xb0} ++ [_]u8{0} ** 23;
        try expect(device.send(&h, .{ &.{ 0, 0, 1 }, &.{ 0, 0, 0 } }, false));
        try expect(frame_header[0] == 0xb0 and frame_len == 6 and frame_body[2] == 1 and !frame_encrypted);
        try device.associated(testLink(channel, 1));
        try expect(chip.associated and chip.count(0x1d1) != 0);
        try device.installKey(0, false, @splat(7));
        try device.installKey(1, true, @splat(8));
        try device.installKey(2, true, @splat(9));
        try device.installKey(1, true, @splat(10)); // the group key turns over
        try expect(chip.group[1].?[0] == 10 and chip.group[2].?[0] == 9);
        // More than a whole ring, so every index wraps.
        for (0..600) |i| {
            var d = [_]u8{ 8, 0x41 } ++ [_]u8{0} ** 22;
            d[22] = @truncate(i);
            const body = [_]u8{@truncate(i)} ** 1400;
            try expect(device.send(&d, .{ body[0..8], body[8 .. i + 8] }, false));
            try expect(frame_encrypted and frame_len == i + 8 and frame_body[i + 7] == @as(u8, @truncate(i)));
            if (i % 100 == 99) device.poll();
        }
        try expect(device.queued() == 0);
        try device.detach(testLink(channel, 1));
        try expect(chip.phy == 0 and !chip.mac and !chip.station and chip.pairwise == null and chip.group[2] == null);
        try expect(!device.send(&h, .{ &.{}, &.{} }, false));
    }
}

const n_ap = [_]u8{ 45, 26, 0xef, 0x09, 0x17, 0xff, 0xff } ++ [_]u8{0} ** 21 ++ [_]u8{ 61, 22, 44, 0, 3 } ++ [_]u8{0} ** 19;
const wmm_ap = [_]u8{ 221, 24, 0, 0x50, 0xf2, 2, 1, 1, 0x8a, 0, 0x03, 0xa4, 0, 0, 0x27, 0xa4, 0, 0, 0x42, 0x43, 0x5e, 0, 0x62, 0x32, 0x2f, 0 };

test "802.11n: said by the access point, told to the firmware, frames with a class" {
    try setup();
    try device.start(&firmware);
    chip.sent = onSent;
    var e = wifi.Bss.parse(beacon(&([_]u8{ 0, 2, 'h', 'i' } ++ wifi.rates_5 ++ n_ap ++ wmm_ap ++ psk), 0x11, 44)).?;
    try expect(e.wmm and e.ht.?.capability == 0x09ef and e.ht.?.ampdu == 0x17 and e.ht.?.mcs[1] == 0xff and e.ht.?.protect);
    try expect(e.turns[1].aifs == 7 and e.turns[3].min == 3 and e.turns[3].max == 7 and e.turns[3].txop == 1504 and e.turns[2].txop == 3008);
    e.timing.dtim_period = 1;
    for (0..2) |_| {
        try device.attach(e.link(device.mac, 0));
        try expect(chip.queues[0].on and chip.queues[1].on);
        try device.associated(e.link(device.mac, 5));
        try expect(chip.station_flags == 1 << 28 | 3 << 19 | 5 << 23 and chip.qos_flags == 3);
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 1, 3, 1, 0, 0, 0xf0, 0x0f, 0xff, 0, 0, 0, 0, 0, 0xff, 0, 0, 0, 0, 0, 0xff, 0x0e, 0, 0 }, &chip.rates);
        try device.installKey(0, false, @splat(7));
        // Past the firmware's count of 4096, both queues in turn.
        for (0..4500) |i| {
            const d = [_]u8{ 0x88, 0x41 } ++ [_]u8{0} ** 24;
            const body = [_]u8{@truncate(i)} ** 1400;
            try expect(device.send(&d, .{ body[0..8], body[8 .. 8 + i % 1300] }, false));
            try expect(frame_encrypted and frame_len == 8 + i % 1300 and frame_body[7] == @as(u8, @truncate(i)));
            const h = [_]u8{0xd0} ++ [_]u8{0} ** 23;
            if (i % 7 == 0) try expect(device.send(&h, .{ &.{1}, &.{} }, true));
            if (i % 100 == 99) device.poll();
        }
        device.poll();
        try expect(device.queued() == 0);
        try device.detach(e.link(device.mac, 5));
        try expect(!chip.queues[0].on and !chip.queues[1].on);
    }
    // Sent several in one all the same: their reports empty the queue too.
    try device.attach(e.link(device.mac, 0));
    try device.associated(e.link(device.mac, 5));
    try device.installKey(0, false, @splat(7));
    chip.joins = true;
    for (0..1000) |i| {
        const d = [_]u8{ 0x88, 0x41 } ++ [_]u8{0} ** 24;
        try expect(device.send(&d, .{ &.{ 1, 2 }, &.{3} }, false));
        if (i % 50 == 49) device.poll();
    }
    try expect(device.queued() == 0 and device.tx_joined == 1000);
    chip.joins = false;
    // Nothing leaves any more: noticed once it lasts, not when idle.
    chip.now += 60_000_000;
    try expect(!device.stuck(5_000_000));
    chip.stuck = true;
    const last = [_]u8{ 0x88, 0x41 } ++ [_]u8{0} ** 24;
    try expect(device.send(&last, .{ &.{1}, &.{} }, false));
    try expect(!device.stuck(5_000_000));
    chip.now += 6_000_000;
    device.poll();
    try expect(device.stuck(5_000_000));
    // Without WMM there is no 802.11n.
    e.wmm = false;
    try expect(e.link(device.mac, 0).ht == null);
}

test "a queue nobody empties fills up and refuses, without losing count" {
    try setup();
    try device.start(&firmware);
    try device.attach(testLink(6, 0));
    const h = [_]u8{0xb0} ++ [_]u8{0} ** 23;
    var n: usize = 0;
    while (device.send(&h, .{ &.{1}, &.{} }, false)) n += 1;
    try expect(n == 240);
    device.poll();
    try expect(device.queued() == 0 and device.send(&h, .{ &.{1}, &.{} }, false));
}

test "an association the firmware refuses halfway is taken back" {
    for ([_]u16{ 0x508, 0x128, 0x517 }) |step| {
        try setup();
        try device.start(&firmware);
        chip.refuse = step;
        try std.testing.expectError(error.CommandRefused, device.attach(testLink(6, 0)));
        chip.refuse = null;
        if (step != 0x517) try expect(chip.phy == 0 and !chip.mac);
    }
}

test "received frames: plain, decrypted, several to a buffer, 2000 in a row" {
    try setup();
    try device.start(&firmware);
    chip.heard = onHeard;
    var f: [100]u8 = undefined;
    for (&f, 0..) |*b, i| b.* = @truncate(i);
    f[0] = 8;
    f[1] = 2;
    for (0..2000) |i| {
        chip.pack = i & 1 != 0;
        f[24] = @truncate(i);
        heard = null;
        const pn: ?u48 = if (i & 2 != 0) 0x123400000000 + @as(u48, @intCast(i)) else null;
        chip.air(&f, 36, 60, pn);
        device.poll();
        const m = heard orelse return error.TestUnexpectedResult;
        try expect(m.rssi == -60 and m.channel == 36 and m.encrypted == (pn != null) and m.pn == pn orelse 0);
        try std.testing.expectEqualSlices(u8, f[24..], m.body);
        try expect(m.part == null);
    }
    // With a traffic class: two bytes longer, two of filling.
    f[0] = 0x88;
    for ([_]?u48{ null, 77 }) |pn| {
        chip.part = if (pn == null) null else 3;
        chip.air(&f, 36, 60, pn);
        device.poll();
        try expect(heard.?.header.len == 26 and heard.?.part == @as(?u7, if (pn == null) null else 3));
        try std.testing.expectEqualSlices(u8, f[26..], heard.?.body);
    }
}

test "frames that failed a check never reach the station" {
    var d: [120]u8 = @splat(0);
    d[0] = 60;
    d[12] = 3;
    d[48] = 8;
    try expect(wifi.Mpdu.parse(&d) != null);
    d[12] = 1; // overrun
    try expect(wifi.Mpdu.parse(&d) == null);
    d[12] = 2; // checksum
    try expect(wifi.Mpdu.parse(&d) == null);
    d[12] = 3;
    d[49] = 0x40; // encrypted, not decrypted
    d[75] = 0x20;
    try expect(wifi.Mpdu.parse(&d) == null);
    std.mem.writeInt(u32, d[12..16], 0xa03, .little); // integrity check failed
    try expect(wifi.Mpdu.parse(&d) == null);
    std.mem.writeInt(u32, d[12..16], 0xa43, .little);
    try expect(wifi.Mpdu.parse(&d) != null);
    d[0] = 73; // longer than the packet
    try expect(wifi.Mpdu.parse(&d) == null);
}

fn beacon(ies: []const u8, capability: u8, channel: u8) wifi.Mpdu {
    const S = struct {
        var h: [24]u8 = undefined;
        var b: [600]u8 = undefined;
    };
    S.h = [_]u8{ 0x80, 0, 0, 0 } ++ [_]u8{0xff} ** 6 ++ bssid ++ bssid ++ [_]u8{ 0, 0 };
    @memset(&S.b, 0);
    S.b[8] = 100;
    S.b[10] = capability;
    @memcpy(S.b[12..][0..ies.len], ies);
    return .{ .header = &S.h, .body = S.b[0 .. 12 + ies.len], .rssi = -50, .channel = channel, .heard_at = 9, .encrypted = false };
}
const psk = [_]u8{ 48, 20, 1, 0, 0, 15, 172, 4, 1, 0, 0, 15, 172, 4, 1, 0, 0, 15, 172, 2, 0, 0 };

test "beacons: names, bands, timing and what can be joined" {
    const name = [_]u8{ 0, 2, 'h', 'i' };
    const e = wifi.Bss.parse(beacon(&(name ++ [_]u8{ 1, 2, 0x8c, 0x12, 5, 4, 1, 3, 0, 0, 61, 2, 44, 0 } ++ psk), 0x11, 40)).?;
    try expect(std.mem.eql(u8, e.ssid(), "hi") and e.channel == 44 and e.security == .wpa2 and e.rsn_len == 22);
    try expect(e.timing.dtim_period == 3 and e.timing.dtim_count == 1 and wifi.rateBits(e.rates[0..e.rates_len], false) == 0x30);
    try expect(wifi.Bss.parse(beacon(&name, 1, 6)).?.security == .open);
    try expect(wifi.Bss.parse(beacon(&name, 0x11, 6)).?.security == .unsupported); // WEP
    try expect(wifi.Bss.parse(beacon(&(name ++ [_]u8{ 3, 1, 7 }), 1, 6)).?.channel == 7);
    try expect(wifi.Bss.parse(beacon(&.{ 0, 0 }, 1, 6)) == null); // hidden
    var bad = name ++ psk;
    bad[4 + 19] = 8; // SAE only
    try expect(wifi.Bss.parse(beacon(&bad, 0x11, 6)).?.security == .unsupported);
    bad = name ++ psk;
    bad[4 + 20] = 0x40; // protected management frames required
    try expect(wifi.Bss.parse(beacon(&bad, 0x11, 6)).?.security == .unsupported);
    bad = name ++ psk;
    bad[4 + 7] = 2; // TKIP group key
    try expect(wifi.Bss.parse(beacon(&bad, 0x11, 6)).?.security == .unsupported);
    // Every cut, and every length byte wrong: no read past the end.
    const whole = name ++ psk ++ n_ap ++ wmm_ap;
    for (0..whole.len) |n| _ = wifi.Bss.parse(beacon(whole[0..n], 0x11, 6));
    for (0..whole.len) |i| for ([_]u8{ 0, 1, 254, 255 }) |v| {
        var m = whole;
        m[i] = v;
        _ = wifi.Bss.parse(beacon(&m, 0x11, 6));
    };
}

test "the firmware learns the beacon timing only once it is known" {
    var b: [148]u8 = @splat(0);
    device.mac = .{ 2, 0, 0, 0, 0, 1 };
    wifi.macCommand(&b, .modify, testLink(6, 5));
    try expect(b[100] == 1 and b[136] == 5 and b[52] == 4);
    try expectEqual(@as(u32, 700 + 102400), std.mem.readInt(u32, b[104..108], .little));
    try expectEqual(@as(u64, 5_000_000 + 102400), std.mem.readInt(u64, b[108..116], .little));
    b = @splat(0);
    var l = testLink(6, 5);
    l.timing.dtim_period = 0;
    wifi.macCommand(&b, .modify, l);
    try expect(b[100] == 0 and b[52] == 0x44);
}
