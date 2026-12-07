//! The pad model: Xbox 360 and GIP packets, and a HID gamepad (the test
//! descriptor of descriptor_test.sig) read through its layout.

const std = @import("std");
const t = std.testing;
const hid = @import("descriptor.sig");
const pad = @import("gamepad.sig");
const PAD = @import("descriptor_test.sig").PAD;

test "gamepad: interface classes name the protocol" {
    try t.expectEqual(pad.Protocol.xbox360, pad.protocolOf(0xFF, 0x5D, 0x01).?);
    try t.expectEqual(pad.Protocol.gip, pad.protocolOf(0xFF, 0x47, 0xD0).?);
    try t.expectEqual(pad.Protocol.hid, pad.protocolOf(0x03, 0, 0).?);
    try t.expect(pad.protocolOf(0x08, 6, 0x50) == null);
}

test "gamepad: an Xbox 360 report is the standard pad as it is" {
    var r = [_]u8{0} ** 20;
    r[1] = 0x14;
    std.mem.writeInt(u16, r[2..4], pad.A | pad.DPAD_LEFT | pad.GUIDE, .little);
    r[4] = 255;
    r[5] = 10;
    std.mem.writeInt(i16, r[6..8], -32768, .little);
    std.mem.writeInt(i16, r[12..14], 1234, .little);
    const p = pad.xbox360Input(&r).?;
    try t.expectEqual(pad.A | pad.DPAD_LEFT | pad.GUIDE, p.buttons);
    try t.expectEqual(@as(u8, 255), p.lt);
    try t.expectEqual(@as(i16, -32768), p.lx);
    try t.expectEqual(@as(i16, 1234), p.ry);
    r[0] = 0x01; // (an LED status report, not input)
    try t.expect(pad.xbox360Input(&r) == null);
    try t.expectEqualSlices(u8, &.{ 0, 8, 0, 200, 50, 0, 0, 0 }, &pad.xbox360Rumble(200, 50));
    try t.expectEqual(@as(u8, 6), pad.xbox360Led(1)[2]);
    try t.expectEqual(@as(u8, 0), pad.xbox360Led(0)[2]);
}

test "gamepad: GIP input, guide and rumble packets" {
    var p = [_]u8{0} ** 18;
    p[0] = pad.GIP_INPUT;
    // menu (bit 2), A (4), d-pad up (8), right stick pressed (15)
    std.mem.writeInt(u16, p[4..6], (1 << 2) | (1 << 4) | (1 << 8) | (1 << 15), .little);
    std.mem.writeInt(u16, p[6..8], 1023, .little);
    std.mem.writeInt(u16, p[8..10], 512, .little);
    std.mem.writeInt(i16, p[12..14], 32767, .little);
    const s = pad.gipInput(&p, true).?;
    try t.expectEqual(pad.START | pad.A | pad.DPAD_UP | pad.RIGHT_THUMB | pad.GUIDE, s.buttons);
    try t.expectEqual(@as(u8, 255), s.lt);
    try t.expectEqual(@as(u8, 128), s.rt);
    try t.expectEqual(@as(i16, 32767), s.ly);
    try t.expectEqual(true, pad.gipGuide(&.{ 0x07, 0x20, 1, 2, 0x01, 0x5B }).?);
    try t.expect(pad.gipGuide(&p) == null);
    try t.expectEqualSlices(u8, &.{ 0x05, 0x20, 7, 0x01, 0x00 }, &pad.gipPowerOn(7));
    const rum = pad.gipRumble(3, 0, 150, 100, 50);
    try t.expectEqual(@as(u8, 100), rum[7]);
    try t.expectEqual(@as(u8, 13), @as(u8, rum.len));
}

test "gamepad: a HID gamepad through its layout" {
    var d: hid.Descriptor = undefined;
    try hid.parse(&PAD, &d);
    const l = pad.hidLayout(&d, 0x1234);
    try t.expect(l.usable());
    try t.expectEqual(@as(u8, 0), l.button_field);
    try t.expectEqual(@as(u16, 2), l.rx.index); // Z
    try t.expectEqual(@as(u16, 4), l.lt.index); // Rx
    // buttons 1 (A) and 8 (Start), hat 6 (left), X 0 (full left), Y 0
    // (full up), Z 255, Rz 128, Rx 255, Ry 0
    const report = [_]u8{ 0x81, 0x60, 0x00, 0x00, 0xFF, 0x80, 0xFF, 0x00 };
    const p = pad.hidInput(&l, &d, &report).?;
    try t.expectEqual(pad.A | pad.START | pad.DPAD_LEFT, p.buttons);
    try t.expectEqual(@as(i16, -32768), p.lx);
    try t.expectEqual(@as(i16, 32767), p.ly); // (HID's Y grows down: up is positive here)
    try t.expectEqual(@as(i16, 32767), p.rx);
    try t.expectEqual(@as(u8, 255), p.lt);
    try t.expectEqual(@as(u8, 0), p.rt);
    // the hat's null state (8 and up: out of 0..7) is no direction
    const idle = [_]u8{ 0x00, 0xF0, 0x80, 0x80, 0x80, 0x80, 0, 0 };
    const q = pad.hidInput(&l, &d, &idle).?;
    try t.expectEqual(@as(u16, 0), q.buttons);
    try t.expect(@abs(@as(i32, q.lx)) < 200);
}

test "gamepad: Sony's buttons in their own order" {
    var d: hid.Descriptor = undefined;
    try hid.parse(&PAD, &d);
    const l = pad.hidLayout(&d, pad.SONY);
    // button 1 is square (X), 2 cross (A)
    const report = [_]u8{ 0x03, 0x80, 0x80, 0x80, 0x80, 0x80, 0, 0 };
    const p = pad.hidInput(&l, &d, &report).?;
    try t.expectEqual(pad.X | pad.A, p.buttons);
}
