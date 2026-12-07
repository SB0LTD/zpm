//! HidP's answers for a gamepad descriptor written for these tests (the
//! same device as hid/descriptor_test.sig's PAD): caps, button and value
//! caps, reading buttons and axes from a Windows report, and making an
//! output report.

const std = @import("std");
const t = std.testing;
const hid = @import("hid").descriptor;
const hidp = @import("hidp.sig");

/// 12 buttons, a 4-bit hat (null state, 0..315 degrees), X Y Z Rz Rx Ry
/// (8 bits, 0..255), a 2-byte vendor output.
const PAD = [_]u8{
    0x05, 0x01, 0x09, 0x05, 0xA1, 0x01,
    0x05, 0x09, 0x19, 0x01, 0x29, 0x0C, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x0C, 0x81, 0x02,
    0x05, 0x01, 0x09, 0x39, 0x15, 0x00, 0x25, 0x07, 0x35, 0x00, 0x46, 0x3B, 0x01, 0x65, 0x14, 0x75, 0x04, 0x95, 0x01, 0x81, 0x42,
    0x65, 0x00, 0x09, 0x30, 0x09, 0x31, 0x09, 0x32, 0x09, 0x35, 0x09, 0x33, 0x09, 0x34,
    0x15, 0x00, 0x26, 0xFF, 0x00, 0x35, 0x00, 0x45, 0x00, 0x75, 0x08, 0x95, 0x06, 0x81, 0x02,
    0x06, 0x00, 0xFF, 0x09, 0x01, 0x95, 0x02, 0x91, 0x02,
    0xC0,
};

fn pad() !hid.Descriptor {
    var d: hid.Descriptor = undefined;
    try hid.parse(&PAD, &d);
    return d;
}

test "hidp: a gamepad's caps" {
    const d = try pad();
    var c: hidp.Caps = undefined;
    try t.expectEqual(hidp.STATUS_SUCCESS, hidp.getCaps(&d, &c));
    try t.expectEqual(@as(u16, 1), c.usage_page);
    try t.expectEqual(@as(u16, 5), c.usage);
    try t.expectEqual(@as(u16, 9), c.input_report_bytes);
    try t.expectEqual(@as(u16, 3), c.output_report_bytes);
    try t.expectEqual(@as(u16, 0), c.feature_report_bytes);
    try t.expectEqual(@as(u16, 1), c.link_collection_nodes);
    // input: one button caps (1..12), 7 value caps (hat + six axes); 12 + 7 indices
    try t.expectEqual(@as(u16, 1), c.counts[0][0]);
    try t.expectEqual(@as(u16, 7), c.counts[0][1]);
    try t.expectEqual(@as(u16, 19), c.counts[0][2]);
    try t.expectEqual(@as(u16, 0), c.counts[1][0]);
    try t.expectEqual(@as(u16, 1), c.counts[1][1]);
}

test "hidp: button and value caps" {
    const d = try pad();
    var bc: [4]hidp.ButtonCaps = undefined;
    var n: u16 = 4;
    try t.expectEqual(hidp.STATUS_SUCCESS, hidp.getButtonCaps(&d, .input, &bc, &n));
    try t.expectEqual(@as(u16, 1), n);
    try t.expectEqual(@as(u16, 9), bc[0].head.usage_page);
    try t.expectEqual(@as(u8, 1), bc[0].head.is_range);
    try t.expectEqual(@as(u16, 1), bc[0].range.usage_min);
    try t.expectEqual(@as(u16, 12), bc[0].range.usage_max);
    try t.expectEqual(@as(u16, 0), bc[0].range.data_index_min);
    try t.expectEqual(@as(u16, 11), bc[0].range.data_index_max);
    try t.expectEqual(@as(u16, 5), bc[0].head.link_usage);

    var vc: [8]hidp.ValueCaps = undefined;
    var m: u16 = 8;
    try t.expectEqual(hidp.STATUS_SUCCESS, hidp.getValueCaps(&d, .input, &vc, &m));
    try t.expectEqual(@as(u16, 7), m);
    const hat = vc[0];
    try t.expectEqual(@as(u16, 0x39), hat.range.usage_min);
    try t.expectEqual(@as(u8, 1), hat.has_null);
    try t.expectEqual(@as(i32, 315), hat.physical_max);
    try t.expectEqual(@as(u16, 12), hat.range.data_index_min);
    const rz = vc[4];
    try t.expectEqual(@as(u16, 0x35), rz.range.usage_min);
    try t.expectEqual(@as(u16, 8), rz.bit_size);
    try t.expectEqual(@as(u16, 1), rz.report_count);
    try t.expectEqual(@as(u16, 16), rz.range.data_index_min);
    // too little room: what fits, and the status says so
    var one: [1]hidp.ValueCaps = undefined;
    var k: u16 = 1;
    try t.expectEqual(hidp.STATUS_BUFFER_TOO_SMALL, hidp.getValueCaps(&d, .input, &one, &k));
    try t.expectEqual(@as(u16, 1), k);
    // no feature report at all
    var z: u16 = 4;
    try t.expectEqual(hidp.STATUS_USAGE_NOT_FOUND, hidp.getButtonCaps(&d, .feature, &bc, &z));
}

test "hidp: buttons and values from a Windows report" {
    const d = try pad();
    // the zero ID byte, then buttons 1 and 12, hat 2, X 0, Y 255, Z 128, Rz 1, Rx 200, Ry 3
    const report = [_]u8{ 0, 0x01, 0x28, 0x00, 0xFF, 0x80, 0x01, 200, 3 };
    var u: [16]u16 = undefined;
    var n: u32 = 16;
    try t.expectEqual(hidp.STATUS_SUCCESS, hidp.getUsages(&d, .input, 9, 0, &u, &n, &report));
    try t.expectEqualSlices(u16, &.{ 1, 12 }, u[0..n]);
    try t.expectEqual(@as(u32, 12), hidp.maxUsageListLength(&d, .input, 9));

    var v: u32 = 0;
    try t.expectEqual(hidp.STATUS_SUCCESS, hidp.getUsageValue(&d, .input, 1, 0, 0x31, &v, &report));
    try t.expectEqual(@as(u32, 255), v);
    try t.expectEqual(hidp.STATUS_SUCCESS, hidp.getUsageValue(&d, .input, 1, 0, 0x33, &v, &report));
    try t.expectEqual(@as(u32, 200), v);
    var s: i32 = 0;
    try t.expectEqual(hidp.STATUS_SUCCESS, hidp.getScaledUsageValue(&d, .input, 1, 0, 0x39, &s, &report));
    try t.expectEqual(@as(i32, 90), s); // (hat 2 of 0..7 over 0..315 degrees)
    // the hat at rest: its null state
    const idle = [_]u8{ 0, 0, 0xF0, 0x80, 0x80, 0x80, 0x80, 0, 0 };
    try t.expectEqual(hidp.STATUS_NULL, hidp.getScaledUsageValue(&d, .input, 1, 0, 0x39, &s, &idle));
    // wrong length, wrong ID, no such usage
    try t.expectEqual(hidp.STATUS_INVALID_REPORT_LENGTH, hidp.getUsageValue(&d, .input, 1, 0, 0x30, &v, report[0..8]));
    var bad = report;
    bad[0] = 3;
    try t.expectEqual(hidp.STATUS_INCOMPATIBLE_REPORT_ID, hidp.getUsageValue(&d, .input, 1, 0, 0x30, &v, &bad));
    try t.expectEqual(hidp.STATUS_USAGE_NOT_FOUND, hidp.getUsageValue(&d, .input, 1, 0, 0x36, &v, &report));
}

test "hidp: specific caps and data lists" {
    const d = try pad();
    var vc: [8]hidp.ValueCaps = undefined;
    var m: u16 = 8;
    try t.expectEqual(hidp.STATUS_SUCCESS, hidp.getSpecificValueCaps(&d, .input, .{ .page = 1, .usage = 0x35 }, &vc, &m));
    try t.expectEqual(@as(u16, 1), m);
    try t.expectEqual(@as(u16, 0x35), vc[0].range.usage_min);
    try t.expectEqual(@as(u16, 16), vc[0].range.data_index_min);
    var bc: [2]hidp.ButtonCaps = undefined;
    var k: u16 = 2;
    try t.expectEqual(hidp.STATUS_SUCCESS, hidp.getSpecificButtonCaps(&d, .input, .{ .usage = 7 }, &bc, &k));
    try t.expectEqual(@as(u16, 1), k);
    k = 2;
    try t.expectEqual(hidp.STATUS_USAGE_NOT_FOUND, hidp.getSpecificButtonCaps(&d, .input, .{ .usage = 13 }, &bc, &k));

    try t.expectEqual(@as(u32, 19), hidp.maxDataListLength(&d, .input));
    // buttons 1 and 12, hat 2, X 0, Y 255, Z 128, Rz 1, Rx 200, Ry 3
    const report = [_]u8{ 0, 0x01, 0x28, 0x00, 0xFF, 0x80, 0x01, 200, 3 };
    var data: [32]hidp.Data = undefined;
    var n: u32 = 32;
    try t.expectEqual(hidp.STATUS_SUCCESS, hidp.getData(&d, .input, &data, &n, &report));
    // two buttons (indices 0 and 11), then the hat and six axes
    try t.expectEqual(@as(u32, 9), n);
    try t.expectEqual(@as(u16, 0), data[0].index);
    try t.expectEqual(@as(u16, 11), data[1].index);
    try t.expectEqual(@as(u32, 1), data[1].value);
    try t.expectEqual(@as(u16, 12), data[2].index);
    try t.expectEqual(@as(u32, 2), data[2].value);
    try t.expectEqual(@as(u16, 14), data[4].index);
    try t.expectEqual(@as(u32, 255), data[4].value);
    var few: [3]hidp.Data = undefined;
    var f: u32 = 3;
    try t.expectEqual(hidp.STATUS_BUFFER_TOO_SMALL, hidp.getData(&d, .input, &few, &f, &report));
    try t.expectEqual(@as(u32, 3), f);
}

test "hidp: an output report made" {
    const d = try pad();
    var out: [3]u8 = .{ 9, 9, 9 };
    try t.expectEqual(hidp.STATUS_SUCCESS, hidp.initializeReport(&d, .output, 0, &out));
    try t.expectEqualSlices(u8, &.{ 0, 0, 0 }, &out);
    try t.expectEqual(hidp.STATUS_SUCCESS, hidp.setUsageValue(&d, .output, 0xFF00, 0, 1, 0xAB, &out));
    try t.expectEqualSlices(u8, &.{ 0, 0xAB, 0 }, &out);
    try t.expectEqual(hidp.STATUS_REPORT_DOES_NOT_EXIST, hidp.initializeReport(&d, .feature, 0, &out));
}
