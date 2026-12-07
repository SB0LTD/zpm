//! Raw input's model on its own: layouts for both pointer sizes, the
//! registration rules, routes, the ring's handles, the buffer packing and
//! the devices' answers.

const std = @import("std");
const t = std.testing;
const ri = @import("rawinput.sig");

const W64 = ri.Types(u64);
const W32 = ri.Types(u32);

fn always(_: u64) bool {
    return true;
}
fn never(_: u64) bool {
    return false;
}
fn always32(_: u32) bool {
    return true;
}

test "raw input: the structures have Windows' layouts for 32- and 64-bit programs" {
    try t.expectEqual(@as(usize, 24), @sizeOf(W64.Header));
    try t.expectEqual(@as(usize, 16), @sizeOf(W32.Header));
    try t.expectEqual(@as(usize, 24), @sizeOf(W64.Mouse));
    try t.expectEqual(@as(usize, 16), @sizeOf(W64.Keyboard));
    try t.expectEqual(@as(usize, 48), @sizeOf(W64.Report));
    try t.expectEqual(@as(usize, 40), @sizeOf(W32.Report));
    try t.expectEqual(@as(usize, 16), @sizeOf(W64.Device));
    try t.expectEqual(@as(usize, 12), @sizeOf(W32.Device));
    try t.expectEqual(@as(usize, 16), @sizeOf(W64.ListEntry));
    try t.expectEqual(@as(usize, 8), @sizeOf(W32.ListEntry));
    try t.expectEqual(@as(usize, 32), @sizeOf(ri.DeviceInfo));
    // RAWMOUSE's button flags sit at 4, the motion at 12 and 16
    try t.expectEqual(@as(usize, 4), @offsetOf(W64.Mouse, "button_flags"));
    try t.expectEqual(@as(usize, 12), @offsetOf(W64.Mouse, "last_x"));
    try t.expectEqual(@as(usize, 6), @offsetOf(W64.Keyboard, "vkey"));
}

test "raw input: reports say their size, device and contents" {
    const m = W64.mouseReport(ri.buttonFlags(1, true), 0, 3, -2);
    try t.expectEqual(@as(u32, 48), m.header.size);
    try t.expectEqual(ri.RIM_TYPEMOUSE, m.header.ty);
    try t.expectEqual(@as(u64, ri.MOUSE_DEV), m.header.device);
    try t.expectEqual(@as(u16, 1), m.data.mouse.button_flags);
    try t.expectEqual(@as(i32, -2), m.data.mouse.last_y);
    const k = W32.keyReport(0x48, true, false, 0x26, 0x101);
    try t.expectEqual(@as(u32, 32), k.header.size);
    try t.expectEqual(ri.RI_KEY_BREAK | ri.RI_KEY_E0, k.data.keyboard.flags);
    try t.expectEqual(@as(usize, 32), W32.bytes(&k).len);
    try t.expectEqual(@as(u16, 0x2), ri.buttonFlags(1, false));
    try t.expectEqual(@as(u16, 0x8), ri.buttonFlags(2, false));
    try t.expectEqual(@as(u16, 0x200), ri.buttonFlags(6, false));
    try t.expectEqual(@as(u16, 0), ri.buttonFlags(3, true));
}

test "raw input: registering takes all of a call or none" {
    var r: W64.Registry = .{};
    try r.register(&.{.{ .page = 1, .usage = 2, .flags = 0, .target = 0x20 }}, always);
    try t.expect(r.route(ri.USAGE_MOUSE) != null);
    try t.expect(r.route(ri.USAGE_KEYBOARD) == null);
    // a sink with no window, then a remove naming a window: refused whole
    try t.expectError(error.InvalidParameter, r.register(&.{ .{ .page = 1, .usage = 6, .flags = 0, .target = 0 }, .{ .page = 1, .usage = 4, .flags = ri.RIDEV_INPUTSINK, .target = 0 } }, always));
    try t.expect(r.route(ri.USAGE_KEYBOARD) == null);
    try t.expectError(error.InvalidParameter, r.register(&.{.{ .page = 1, .usage = 2, .flags = ri.RIDEV_REMOVE, .target = 0x20 }}, always));
    try t.expectError(error.InvalidWindow, r.register(&.{.{ .page = 1, .usage = 6, .flags = 0, .target = 0x30 }}, never));
    try t.expectError(error.InvalidParameter, r.register(&.{}, always));
    // a new registration of the same usage replaces it; a remove takes it
    try r.register(&.{.{ .page = 1, .usage = 2, .flags = ri.RIDEV_NOLEGACY, .target = 0 }}, always);
    try t.expectEqual(@as(u32, 1), r.n);
    const rt = r.route(ri.USAGE_MOUSE).?;
    try t.expect(rt.no_legacy and !rt.sink and rt.target == 0);
    try r.register(&.{.{ .page = 1, .usage = 2, .flags = ri.RIDEV_REMOVE, .target = 0 }}, always);
    try t.expectEqual(@as(u32, 0), r.n);
}

test "raw input: a whole page, an excluded usage, a sink" {
    var r: W32.Registry = .{};
    try r.register(&.{
        .{ .page = 1, .usage = 0, .flags = ri.RIDEV_PAGEONLY, .target = 0 },
        .{ .page = 1, .usage = 6, .flags = ri.RIDEV_EXCLUDE, .target = 0 },
    }, always32);
    try t.expect(r.route(ri.USAGE_MOUSE) != null);
    try t.expect(r.route(ri.USAGE_KEYBOARD) == null);
    try t.expectError(error.InvalidParameter, r.register(&.{.{ .page = 1, .usage = 2, .flags = ri.RIDEV_PAGEONLY, .target = 0 }}, always32));
    try r.register(&.{.{ .page = 1, .usage = 6, .flags = ri.RIDEV_INPUTSINK, .target = 0x44 }}, always32);
    const k = r.route(ri.USAGE_KEYBOARD).?;
    try t.expect(k.sink and k.target == 0x44);
    var out: [1]W32.Device = undefined;
    var n: u32 = 0;
    try t.expectEqual(@as(u32, 0), try r.copy(null, &n));
    try t.expectEqual(@as(u32, 2), n);
    try t.expectError(error.InsufficientBuffer, r.copy(&out, &n));
    var out2: [4]W32.Device = undefined;
    try t.expectEqual(@as(u32, 2), try r.copy(&out2, &n));
}

test "raw input: the ring refuses a handle it has gone past" {
    var ring: W64.Ring(4) = .{};
    const first = ring.put(W64.mouseReport(0, 0, 1, 0));
    try t.expectEqual(@as(i32, 1), ring.get(first).?.data.mouse.last_x);
    var i: i32 = 2;
    while (i <= 5) : (i += 1) _ = ring.put(W64.mouseReport(0, 0, i, 0));
    try t.expect(ring.get(first) == null);
    try t.expect(ring.get(0) == null);
    try t.expect(ring.get(0x7400) == null);
}

test "raw input: GetRawInputData sizes, headers and short buffers" {
    const k = W64.keyReport(0x1E, false, true, 0x41, 0x100);
    var size: u32 = 0;
    try t.expectEqual(@as(u32, 0), try W64.getData(&k, ri.RID_INPUT, null, &size, 24));
    try t.expectEqual(@as(u32, 40), size);
    var buf: [64]u8 = undefined;
    try t.expectEqual(@as(u32, 24), try W64.getData(&k, ri.RID_HEADER, &buf, &size, 24));
    try t.expectEqual(@as(u32, 40), try W64.getData(&k, ri.RID_INPUT, &buf, &size, 24));
    try t.expectEqual(@as(u16, 0x41), std.mem.readInt(u16, buf[24 + 6 ..][0..2], .little));
    try t.expectError(error.InsufficientBuffer, W64.getData(&k, ri.RID_INPUT, buf[0..30], &size, 24));
    try t.expectError(error.InvalidParameter, W64.getData(&k, ri.RID_INPUT, &buf, &size, 16));
}

test "raw input: the buffer packs reports at 8-byte boundaries" {
    var out: [100]u8 = undefined;
    var used: u32 = 0;
    const k = W32.keyReport(1, false, true, 0x1B, 0x100); // 32 bytes
    const m = W32.mouseReport(0, 0, 1, 1); // 40 bytes
    try t.expect(W32.place(&out, &used, &k));
    try t.expectEqual(@as(u32, 32), used);
    try t.expect(W32.place(&out, &used, &m));
    try t.expectEqual(@as(u32, 72), used);
    try t.expect(!W32.place(&out, &used, &m));
    try t.expectEqual(@as(u32, 8), ri.nextBlock(5));
}

test "raw input: one mouse and one keyboard, named and described" {
    var list: [2]W64.ListEntry = undefined;
    var n: u32 = 0;
    try t.expectEqual(@as(u32, 0), try W64.deviceList(null, &n));
    try t.expectEqual(@as(u32, 2), n);
    try t.expectError(error.InsufficientBuffer, W64.deviceList(list[0..1], &n));
    try t.expectEqual(@as(u32, 2), try W64.deviceList(&list, &n));
    try t.expectEqual(ri.RIM_TYPEKEYBOARD, list[1].ty);

    var size: u32 = 0;
    try t.expectEqual(@as(u32, 0), try ri.deviceInfo(ri.MOUSE_DEV, ri.RIDI_DEVICENAME, null, &size, true));
    try t.expectEqual(@as(u32, ri.MOUSE_NAME.len + 1), size);
    var name: [256]u8 = undefined;
    try t.expectEqual(size, try ri.deviceInfo(ri.MOUSE_DEV, ri.RIDI_DEVICENAME, &name, &size, true));
    try t.expectEqual(@as(u16, '\\'), std.mem.readInt(u16, name[0..2], .little));
    try t.expectEqual(@as(u16, 0), std.mem.readInt(u16, name[(size - 1) * 2 ..][0..2], .little));
    var small: u32 = 4;
    try t.expectError(error.InsufficientBuffer, ri.deviceInfo(ri.KEYBOARD_DEV, ri.RIDI_DEVICENAME, &name, &small, false));
    try t.expectEqual(@as(u32, ri.KEYBOARD_NAME.len + 1), small);

    var info: ri.DeviceInfo = undefined;
    size = @sizeOf(ri.DeviceInfo);
    try t.expectEqual(@as(u32, 32), try ri.deviceInfo(ri.KEYBOARD_DEV, ri.RIDI_DEVICEINFO, @ptrCast(&info), &size, true));
    try t.expectEqual(ri.RIM_TYPEKEYBOARD, info.ty);
    try t.expectEqual(@as(u32, 12), info.f[3]);
    try t.expectError(error.InvalidHandle, ri.deviceInfo(0x1234, ri.RIDI_DEVICEINFO, null, &size, true));
    try t.expectError(error.InvalidParameter, ri.deviceInfo(ri.MOUSE_DEV, 0x1234, null, &size, true));
    try t.expectEqual(@as(u32, 87), ri.code(error.InvalidParameter));
}
