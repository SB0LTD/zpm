//! XInput's answers: slots, packet numbers, capabilities, rumble, the
//! enable switch, and keystrokes with their repeats.

const std = @import("std");
const t = std.testing;
const xi = @import("xinput.sig");
const gp = @import("hid").gamepad;

test "xinput: structure sizes as winxinput.h lays them out" {
    try t.expectEqual(@as(usize, 12), @sizeOf(xi.Gamepad));
    try t.expectEqual(@as(usize, 16), @sizeOf(xi.State));
    try t.expectEqual(@as(usize, 4), @sizeOf(xi.Vibration));
    try t.expectEqual(@as(usize, 20), @sizeOf(xi.Capabilities));
    try t.expectEqual(@as(usize, 2), @sizeOf(xi.BatteryInformation));
    try t.expectEqual(@as(usize, 8), @sizeOf(xi.Keystroke));
}

test "xinput: slots, states and packet numbers" {
    var x: xi.XInput = .{};
    var s: xi.State = undefined;
    try t.expectEqual(xi.ERROR_DEVICE_NOT_CONNECTED, x.getState(0, &s));
    try t.expectEqual(xi.ERROR_BAD_ARGUMENTS, x.getState(4, &s));
    x.connect(0, true, false, true);
    try t.expectEqual(@as(u32, 1), x.freeSlot().?);
    try t.expectEqual(xi.ERROR_SUCCESS, x.getState(0, &s));
    const p0 = s.packet;
    x.update(0, .{ .buttons = gp.A, .lx = -20000, .rt = 255 }, 0);
    try t.expectEqual(xi.ERROR_SUCCESS, x.getState(0, &s));
    try t.expect(s.packet != p0);
    try t.expectEqual(gp.A, s.gamepad.buttons);
    try t.expectEqual(@as(i16, -20000), s.gamepad.thumb_lx);
    try t.expectEqual(@as(u8, 255), s.gamepad.right_trigger);
    // the same state again: the same packet
    const p1 = s.packet;
    x.update(0, .{ .buttons = gp.A, .lx = -20000, .rt = 255 }, 10);
    _ = x.getState(0, &s);
    try t.expectEqual(p1, s.packet);
}

test "xinput: capabilities, battery, rumble and the enable switch" {
    var x: xi.XInput = .{};
    x.connect(1, true, false, true);
    var c: xi.Capabilities = undefined;
    try t.expectEqual(xi.ERROR_SUCCESS, x.getCapabilities(1, xi.XINPUT_FLAG_GAMEPAD, &c));
    try t.expectEqual(xi.DEVTYPE_GAMEPAD, c.ty);
    try t.expectEqual(xi.CAPS_FFB_SUPPORTED, c.flags);
    try t.expectEqual(@as(u16, 0xFFFF), c.vibration.left_motor);
    try t.expectEqual(xi.ERROR_BAD_ARGUMENTS, x.getCapabilities(1, 2, &c));
    var b: xi.BatteryInformation = undefined;
    try t.expectEqual(xi.ERROR_SUCCESS, x.getBattery(1, &b));
    try t.expectEqual(xi.BATTERY_TYPE_WIRED, b.battery_type);

    const r = x.setState(1, .{ .left_motor = 0x8000, .right_motor = 0x100 });
    try t.expectEqual(xi.ERROR_SUCCESS, r.result);
    try t.expectEqual(@as(u16, 0x8000), r.send.?.left_motor);
    try t.expectEqual(@as(u8, 0x80), xi.motor360(0x8000));
    try t.expectEqual(@as(u8, 100), xi.motorGip(0xFFFF));

    x.update(1, .{ .buttons = gp.B }, 0);
    const stop = x.enable(false);
    try t.expect(stop[1] and !stop[0]);
    var s: xi.State = undefined;
    try t.expectEqual(xi.ERROR_SUCCESS, x.getState(1, &s));
    try t.expectEqual(@as(u16, 0), s.gamepad.buttons);
    try t.expect(x.setState(1, .{ .left_motor = 1 }).send == null);
    _ = x.enable(true);
    _ = x.getState(1, &s);
    try t.expectEqual(gp.B, s.gamepad.buttons);
}

test "xinput: keystrokes, sticks' directions and repeats" {
    var x: xi.XInput = .{};
    var k: xi.Keystroke = undefined;
    try t.expectEqual(xi.ERROR_DEVICE_NOT_CONNECTED, x.getKeystroke(xi.XUSER_INDEX_ANY, 0, &k));
    x.connect(2, true, false, false);
    try t.expectEqual(xi.ERROR_EMPTY, x.getKeystroke(2, 0, &k));

    x.update(2, .{ .buttons = gp.A }, 0);
    try t.expectEqual(xi.ERROR_SUCCESS, x.getKeystroke(xi.XUSER_INDEX_ANY, 0, &k));
    try t.expectEqual(@as(u16, 0x5800), k.virtual_key);
    try t.expectEqual(xi.KEYSTROKE_KEYDOWN, k.flags);
    try t.expectEqual(@as(u8, 2), k.user_index);
    try t.expectEqual(xi.ERROR_EMPTY, x.getKeystroke(2, 100, &k));
    // held: repeats from 400 ms, every 100
    try t.expectEqual(xi.ERROR_SUCCESS, x.getKeystroke(2, 450, &k));
    try t.expectEqual(xi.KEYSTROKE_KEYDOWN | xi.KEYSTROKE_REPEAT, k.flags);
    try t.expectEqual(xi.ERROR_EMPTY, x.getKeystroke(2, 460, &k));
    x.update(2, .{}, 470);
    try t.expectEqual(xi.ERROR_SUCCESS, x.getKeystroke(2, 470, &k));
    try t.expectEqual(xi.KEYSTROKE_KEYUP, k.flags);

    // the left stick up-right past its dead zone; the right one inside its own
    x.update(2, .{ .lx = 20000, .ly = 20000, .rx = 5000 }, 500);
    try t.expectEqual(xi.ERROR_SUCCESS, x.getKeystroke(2, 500, &k));
    try t.expectEqual(@as(u16, 0x5825), k.virtual_key);
    try t.expectEqual(xi.ERROR_EMPTY, x.getKeystroke(2, 500, &k));
    // a trigger past its threshold
    x.update(2, .{ .lx = 20000, .ly = 20000, .lt = 200 }, 510);
    _ = x.getKeystroke(2, 510, &k);
    try t.expectEqual(@as(u16, 0x5806), k.virtual_key);
}
