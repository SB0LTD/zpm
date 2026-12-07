//! The descriptor parser on descriptors written for these tests: a
//! gamepad (buttons, a hat, sticks, triggers, a rumble output), the HID
//! specification's boot mouse layout, and a device with report IDs.

const std = @import("std");
const t = std.testing;
const hid = @import("descriptor.sig");

/// A gamepad: 12 buttons, a hat switch (4 bits, null state), X Y Z Rz
/// sticks (8 bits each, 0..255), Rx Ry triggers (8 bits), and a 2-byte
/// rumble output (vendor page).
pub const PAD = [_]u8{
    0x05, 0x01, // Usage Page (Generic Desktop)
    0x09, 0x05, // Usage (Game Pad)
    0xA1, 0x01, // Collection (Application)
    0x05, 0x09, //   Usage Page (Button)
    0x19, 0x01, //   Usage Minimum (1)
    0x29, 0x0C, //   Usage Maximum (12)
    0x15, 0x00, //   Logical Minimum (0)
    0x25, 0x01, //   Logical Maximum (1)
    0x75, 0x01, //   Report Size (1)
    0x95, 0x0C, //   Report Count (12)
    0x81, 0x02, //   Input (Data, Variable, Absolute)
    0x05, 0x01, //   Usage Page (Generic Desktop)
    0x09, 0x39, //   Usage (Hat switch)
    0x15, 0x00, //   Logical Minimum (0)
    0x25, 0x07, //   Logical Maximum (7)
    0x35, 0x00, //   Physical Minimum (0)
    0x46, 0x3B, 0x01, // Physical Maximum (315)
    0x65, 0x14, //   Unit (degrees)
    0x75, 0x04, //   Report Size (4)
    0x95, 0x01, //   Report Count (1)
    0x81, 0x42, //   Input (Data, Variable, Absolute, Null State)
    0x65, 0x00, //   Unit (none)
    0x09, 0x30, //   Usage (X)
    0x09, 0x31, //   Usage (Y)
    0x09, 0x32, //   Usage (Z)
    0x09, 0x35, //   Usage (Rz)
    0x09, 0x33, //   Usage (Rx)
    0x09, 0x34, //   Usage (Ry)
    0x15, 0x00, //   Logical Minimum (0)
    0x26, 0xFF, 0x00, // Logical Maximum (255)
    0x35, 0x00, //   Physical Minimum (0)
    0x45, 0x00, //   Physical Maximum (0)
    0x75, 0x08, //   Report Size (8)
    0x95, 0x06, //   Report Count (6)
    0x81, 0x02, //   Input (Data, Variable, Absolute)
    0x06, 0x00, 0xFF, // Usage Page (Vendor)
    0x09, 0x01, //   Usage (1)
    0x95, 0x02, //   Report Count (2)
    0x91, 0x02, //   Output (Data, Variable, Absolute)
    0xC0, // End Collection
};

/// The boot mouse layout (HID 1.11, Appendix B.2's report, described).
const MOUSE = [_]u8{
    0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x09, 0x01, 0xA1, 0x00,
    0x05, 0x09, 0x19, 0x01, 0x29, 0x03, 0x15, 0x00, 0x25, 0x01,
    0x95, 0x03, 0x75, 0x01, 0x81, 0x02, 0x95, 0x01, 0x75, 0x05,
    0x81, 0x01, 0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x15, 0x81,
    0x25, 0x7F, 0x75, 0x08, 0x95, 0x02, 0x81, 0x06, 0xC0, 0xC0,
};

/// Two reports by ID: 1 has 8 buttons, 2 a 16-bit signed axis.
const IDS = [_]u8{
    0x05, 0x01, 0x09, 0x04, 0xA1, 0x01, // Joystick, Application
    0x85, 0x01, 0x05, 0x09, 0x19, 0x01, 0x29, 0x08, 0x15, 0x00, 0x25, 0x01,
    0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
    0x85, 0x02, 0x05, 0x01, 0x09, 0x30, 0x16, 0x00, 0x80, 0x26, 0xFF, 0x7F,
    0x75, 0x10, 0x95, 0x01, 0x81, 0x02,
    0xC0,
};

test "hid: a gamepad's fields, places and ranges" {
    var d: hid.Descriptor = undefined;
    try hid.parse(&PAD, &d);
    const top = d.topUsage();
    try t.expectEqual(@as(u16, 1), top.page);
    try t.expectEqual(@as(u16, 5), top.usage);
    try t.expect(!d.uses_ids);
    try t.expectEqual(@as(u8, 4), d.field_n);
    const buttons = d.fields[0];
    try t.expect(buttons.is_range and buttons.isVariable());
    try t.expectEqual(@as(u16, 12), buttons.usageAt(11));
    try t.expectEqual(@as(u32, 0), buttons.bit);
    const hat = d.fields[1];
    try t.expectEqual(@as(u32, 12), hat.bit);
    try t.expect(hat.flags & hid.NULL_STATE != 0);
    try t.expectEqual(@as(i32, 315), hat.physical_max);
    const axes = d.fields[2];
    try t.expectEqual(@as(u32, 16), axes.bit);
    try t.expectEqual(@as(i32, 255), axes.logical_max);
    try t.expect(!axes.signed());
    try t.expectEqual(@as(u16, 0x35), axes.usageAt(3));
    try t.expectEqual(@as(u16, 0x34), axes.usageAt(5));
    // (no physical range given: the logical one)
    try t.expectEqual(@as(i32, 255), axes.physical_max);
    const rumble = d.fields[3];
    try t.expectEqual(hid.Kind.output, rumble.kind);
    try t.expectEqual(@as(u16, 0xFF00), rumble.page);
    // Windows' lengths: 8 bytes of input plus the zero ID byte, 2 + 1 out
    try t.expectEqual(@as(u32, 9), d.reportBytes(.input, null));
    try t.expectEqual(@as(u32, 3), d.reportBytes(.output, null));
    try t.expectEqual(@as(u32, 0), d.reportBytes(.feature, null));
}

test "hid: reading and writing a gamepad report" {
    var d: hid.Descriptor = undefined;
    try hid.parse(&PAD, &d);
    // buttons 1 and 12 down, hat 2 (right), X 0, Y 255, Z 128, Rz 1, Rx 200, Ry 3
    const report = [_]u8{ 0x01, 0x28, 0x00, 0xFF, 0x80, 0x01, 200, 3 };
    try t.expectEqual(@as(i32, 1), d.fields[0].value(&report, 0));
    try t.expectEqual(@as(i32, 0), d.fields[0].value(&report, 1));
    try t.expectEqual(@as(i32, 1), d.fields[0].value(&report, 11));
    try t.expectEqual(@as(i32, 2), d.fields[1].value(&report, 0));
    try t.expectEqual(@as(i32, 255), d.fields[2].value(&report, 1));
    try t.expectEqual(@as(i32, 200), d.fields[2].value(&report, 4));
    var out = [_]u8{ 0, 0 };
    d.fields[3].put(&out, 0, 0xAB);
    d.fields[3].put(&out, 1, 0x12);
    try t.expectEqualSlices(u8, &.{ 0xAB, 0x12 }, &out);
}

test "hid: the boot mouse: padding, relative signed axes, nested collections" {
    var d: hid.Descriptor = undefined;
    try hid.parse(&MOUSE, &d);
    try t.expectEqual(@as(u8, 2), d.collection_n);
    try t.expectEqual(@as(u8, 0), d.collections[1].parent);
    try t.expectEqual(@as(u16, 2), d.topUsage().usage);
    try t.expectEqual(@as(u8, 3), d.field_n);
    try t.expect(d.fields[1].isConstant());
    const xy = d.fields[2];
    try t.expect(xy.flags & hid.RELATIVE != 0);
    try t.expectEqual(@as(i32, -127), xy.logical_min);
    const report = [_]u8{ 0x05, 0xFE, 0x03 };
    try t.expectEqual(@as(i32, -2), xy.value(&report, 0));
    try t.expectEqual(@as(i32, 3), xy.value(&report, 1));
    try t.expectEqual(@as(u32, 4), d.reportBytes(.input, null));
}

test "hid: report IDs: each report its own places, the ID byte first" {
    var d: hid.Descriptor = undefined;
    try hid.parse(&IDS, &d);
    try t.expect(d.uses_ids);
    try t.expectEqual(@as(u8, 2), d.id_n);
    try t.expectEqual(@as(u32, 8), d.fields[0].bit);
    try t.expectEqual(@as(u32, 8), d.fields[1].bit);
    try t.expectEqual(@as(u32, 2), d.reportBytes(.input, 1));
    try t.expectEqual(@as(u32, 3), d.reportBytes(.input, 2));
    try t.expectEqual(@as(u32, 3), d.reportBytes(.input, null));
    const axis = d.fields[1];
    try t.expect(axis.signed());
    try t.expectEqual(@as(i32, -32768), axis.logical_min);
    try t.expectEqual(@as(i32, 32767), axis.logical_max);
    const r2 = [_]u8{ 2, 0x00, 0x80 };
    try t.expectEqual(@as(i32, -32768), axis.value(&r2, 0));
    var it = d.fieldsOf(.input, 2);
    try t.expectEqual(@as(u16, 0x30), it.next().?.usageAt(0));
    try t.expect(it.next() == null);
}

test "hid: malformed and oversized descriptors are refused" {
    var d: hid.Descriptor = undefined;
    try t.expectError(error.Malformed, hid.parse(&.{ 0xA1, 0x01 }, &d)); // unclosed
    try t.expectError(error.Malformed, hid.parse(&.{0xC0}, &d)); // nothing to close
    try t.expectError(error.Malformed, hid.parse(&.{ 0x26, 0xFF }, &d)); // cut short
    try t.expectError(error.Malformed, hid.parse(&.{ 0x85, 0x00 }, &d)); // ID 0
    var big: [3 * (hid.MAX_FIELDS + 1)]u8 = undefined;
    for (0..hid.MAX_FIELDS + 1) |i| {
        big[i * 3] = 0x75; // Report Size (1) ...
        big[i * 3 + 1] = 0x01;
        big[i * 3 + 2] = 0x80; // ... Input with no data byte: 0x80
    }
    try t.expectError(error.TooBig, hid.parse(&big, &d));
}
