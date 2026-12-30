//! Game controllers, one standard pad: whatever a controller speaks, its
//! state comes out as Pad (the layout XInput made the common one: a b x y,
//! shoulders, sticks, triggers, d-pad, start, back, guide).
//!
//! - HID gamepads and joysticks (descriptor.sig parses them): their
//!   fields found by usage (Generic Desktop X Y Z Rz Rx Ry, the hat switch,
//!   the Button page), with Sony's controllers' known order and a generic
//!   one for the rest (hidLayout).
//! - Xbox 360 wired controllers (USB class FF/5D/01): their fixed 20-byte
//!   report, whose button bits are XInput's own, and rumble/LED packets.
//! - Xbox One and Series controllers (GIP, USB class FF/47/D0): the power-on
//!   packet, input (0x20) and guide (0x07) packets, rumble (0x09).
//!
//! Written from the published protocol descriptions (HID usage tables;
//! the Xbox controllers' documented USB packets); no driver's code.

const std = @import("std");
const hid = @import("descriptor.sig");

// ── The standard pad ────────────────────────────────────────────────────────

pub const DPAD_UP: u16 = 0x0001;
pub const DPAD_DOWN: u16 = 0x0002;
pub const DPAD_LEFT: u16 = 0x0004;
pub const DPAD_RIGHT: u16 = 0x0008;
pub const START: u16 = 0x0010;
pub const BACK: u16 = 0x0020;
pub const LEFT_THUMB: u16 = 0x0040;
pub const RIGHT_THUMB: u16 = 0x0080;
pub const LEFT_SHOULDER: u16 = 0x0100;
pub const RIGHT_SHOULDER: u16 = 0x0200;
pub const GUIDE: u16 = 0x0400;
pub const A: u16 = 0x1000;
pub const B: u16 = 0x2000;
pub const X: u16 = 0x4000;
pub const Y: u16 = 0x8000;

/// Sticks -32768..32767 (up and right positive), triggers 0..255.
pub const Pad = struct {
    buttons: u16 = 0,
    lt: u8 = 0,
    rt: u8 = 0,
    lx: i16 = 0,
    ly: i16 = 0,
    rx: i16 = 0,
    ry: i16 = 0,

    pub fn eql(a: Pad, b: Pad) bool {
        return a.buttons == b.buttons and a.lt == b.lt and a.rt == b.rt and a.lx == b.lx and a.ly == b.ly and a.rx == b.rx and a.ry == b.ry;
    }
};

pub const Protocol = enum { hid, xbox360, gip };

/// What a USB interface's class triple says the controller speaks (HID is
/// class 3 and found by its descriptor instead).
pub fn protocolOf(class: u8, sub: u8, proto: u8) ?Protocol {
    if (class == 0xFF and sub == 0x5D and proto == 0x01) return .xbox360;
    if (class == 0xFF and sub == 0x47 and proto == 0xD0) return .gip;
    if (class == 0x03) return .hid;
    return null;
}

// ── Xbox 360 (wired) ────────────────────────────────────────────────────────

/// The 20-byte input report (type 0, length 0x14): button bits as Pad's,
/// triggers, then four little-endian sticks.
pub fn xbox360Input(r: []const u8) ?Pad {
    if (r.len < 14 or r[0] != 0x00 or r[1] != 0x14) return null;
    return .{
        .buttons = std.mem.readInt(u16, r[2..4], .little),
        .lt = r[4],
        .rt = r[5],
        .lx = std.mem.readInt(i16, r[6..8], .little),
        .ly = std.mem.readInt(i16, r[8..10], .little),
        .rx = std.mem.readInt(i16, r[10..12], .little),
        .ry = std.mem.readInt(i16, r[12..14], .little),
    };
}

/// Rumble: the big (left, low-frequency) and small (right) motors, 0..255.
pub fn xbox360Rumble(big: u8, small: u8) [8]u8 {
    return .{ 0x00, 0x08, 0x00, big, small, 0x00, 0x00, 0x00 };
}

/// The ring of lights: player 1..4 lit alone (patterns 6..9), 0 all off.
pub fn xbox360Led(player: u8) [3]u8 {
    return .{ 0x01, 0x03, if (player >= 1 and player <= 4) 5 + player else 0 };
}

// ── Xbox One / Series (GIP) ─────────────────────────────────────────────────

pub const GIP_INPUT: u8 = 0x20;
pub const GIP_GUIDE: u8 = 0x07;
pub const GIP_RUMBLE: u8 = 0x09;
pub const GIP_POWER: u8 = 0x05;

/// The controller starts sending input after this.
pub fn gipPowerOn(seq: u8) [5]u8 {
    return .{ GIP_POWER, 0x20, seq, 0x01, 0x00 };
}

/// An input packet (0x20): menu, view, a b x y, d-pad, shoulders, sticks
/// pressed in two bytes; triggers 0..1023; four sticks. The guide button
/// comes apart (gipGuide), so `guide` carries its last state.
pub fn gipInput(p: []const u8, guide: bool) ?Pad {
    if (p.len < 18 or p[0] != GIP_INPUT) return null;
    const b = std.mem.readInt(u16, p[4..6], .little);
    const map = [_]struct { bit: u4, to: u16 }{
        .{ .bit = 2, .to = START },        .{ .bit = 3, .to = BACK },
        .{ .bit = 4, .to = A },            .{ .bit = 5, .to = B },
        .{ .bit = 6, .to = X },            .{ .bit = 7, .to = Y },
        .{ .bit = 8, .to = DPAD_UP },      .{ .bit = 9, .to = DPAD_DOWN },
        .{ .bit = 10, .to = DPAD_LEFT },   .{ .bit = 11, .to = DPAD_RIGHT },
        .{ .bit = 12, .to = LEFT_SHOULDER }, .{ .bit = 13, .to = RIGHT_SHOULDER },
        .{ .bit = 14, .to = LEFT_THUMB },  .{ .bit = 15, .to = RIGHT_THUMB },
    };
    var buttons: u16 = if (guide) GUIDE else 0;
    for (map) |m| if ((b >> m.bit) & 1 != 0) {
        buttons |= m.to;
    };
    return .{
        .buttons = buttons,
        .lt = @intCast(@min(std.mem.readInt(u16, p[6..8], .little), 1023) >> 2),
        .rt = @intCast(@min(std.mem.readInt(u16, p[8..10], .little), 1023) >> 2),
        .lx = std.mem.readInt(i16, p[10..12], .little),
        .ly = std.mem.readInt(i16, p[12..14], .little),
        .rx = std.mem.readInt(i16, p[14..16], .little),
        .ry = std.mem.readInt(i16, p[16..18], .little),
    };
}

/// The guide packet (0x07): whether the guide button is down.
pub fn gipGuide(p: []const u8) ?bool {
    if (p.len < 5 or p[0] != GIP_GUIDE) return null;
    return p[4] & 1 != 0;
}

/// Rumble: the trigger motors and the big and small ones, 0..100.
pub fn gipRumble(seq: u8, left_trigger: u8, right_trigger: u8, strong: u8, weak: u8) [13]u8 {
    return .{ GIP_RUMBLE, 0x00, seq, 0x09, 0x00, 0x0F, @min(left_trigger, 100), @min(right_trigger, 100), @min(strong, 100), @min(weak, 100), 0xFF, 0x00, 0xFF };
}

// ── HID gamepads ────────────────────────────────────────────────────────────

/// One element of one field.
pub const Ref = struct { field: u8 = 0xFF, index: u16 = 0 };

pub const Layout = struct {
    lx: Ref = .{},
    ly: Ref = .{},
    rx: Ref = .{},
    ry: Ref = .{},
    lt: Ref = .{},
    rt: Ref = .{},
    hat: Ref = .{},
    /// Button n (1-based, of the Button page) to Pad's bits.
    buttons: [16]u16 = [_]u16{0} ** 16,
    button_field: u8 = 0xFF,
    report_id: u8 = 0,

    pub fn usable(l: *const Layout) bool {
        return l.button_field != 0xFF or l.lx.field != 0xFF;
    }
};

pub const SONY: u16 = 0x054C;

/// Sony's order: square, cross, circle, triangle, L1, R1, L2, R2, share,
/// options, L3, R3, PS.
const SONY_BUTTONS = [16]u16{ X, A, B, Y, LEFT_SHOULDER, RIGHT_SHOULDER, 0, 0, BACK, START, LEFT_THUMB, RIGHT_THUMB, GUIDE, 0, 0, 0 };
/// A generic order (most controllers that are not Sony's): a b x y, the
/// shoulders, back, start, the sticks, guide.
const GENERIC_BUTTONS = [16]u16{ A, B, X, Y, LEFT_SHOULDER, RIGHT_SHOULDER, BACK, START, LEFT_THUMB, RIGHT_THUMB, GUIDE, 0, 0, 0, 0, 0 };

/// Where a HID gamepad's controls are: by usage, in the input report that
/// holds the left stick (or the buttons). The left stick is X Y; the right
/// one Z Rz, with Rx Ry as triggers (Sony's, and most controllers' with
/// both); with no Z Rz the right stick is Rx Ry and the triggers Z.
pub fn hidLayout(d: *const hid.Descriptor, vendor: u16) Layout {
    var l: Layout = .{};
    var z: Ref = .{};
    var rz: Ref = .{};
    var rx: Ref = .{};
    var ry: Ref = .{};
    var i: u8 = 0;
    while (i < d.field_n) : (i += 1) {
        const f = &d.fields[i];
        if (f.kind != .input or f.isConstant()) continue;
        if (f.page == 9 and f.is_range and l.button_field == 0xFF) {
            l.button_field = i;
            l.report_id = f.report_id;
            continue;
        }
        if (!f.isVariable()) continue;
        var k: u16 = 0;
        while (k < f.count) : (k += 1) {
            if (f.pageAt(k) != 1) continue;
            const r: Ref = .{ .field = i, .index = k };
            switch (f.usageAt(k)) {
                0x30 => if (l.lx.field == 0xFF) {
                    l.lx = r;
                    l.report_id = f.report_id;
                },
                0x31 => if (l.ly.field == 0xFF) {
                    l.ly = r;
                },
                0x32 => if (z.field == 0xFF) {
                    z = r;
                },
                0x35 => if (rz.field == 0xFF) {
                    rz = r;
                },
                0x33 => if (rx.field == 0xFF) {
                    rx = r;
                },
                0x34 => if (ry.field == 0xFF) {
                    ry = r;
                },
                0x39 => if (l.hat.field == 0xFF) {
                    l.hat = r;
                },
                else => {},
            }
        }
    }
    if (z.field != 0xFF and rz.field != 0xFF) {
        l.rx = z;
        l.ry = rz;
        l.lt = rx;
        l.rt = ry;
    } else {
        l.rx = rx;
        l.ry = ry;
        l.lt = z;
    }
    l.buttons = if (vendor == SONY) SONY_BUTTONS else GENERIC_BUTTONS;
    return l;
}

/// A value in the field's logical range as -32768..32767.
fn stick(f: *const hid.Field, v: i32, invert: bool) i16 {
    const lo: i64 = f.logical_min;
    const hi: i64 = f.logical_max;
    if (hi <= lo) return 0;
    const c = std.math.clamp(@as(i64, v), lo, hi);
    var s = @divTrunc((c - lo) * 65535, hi - lo) - 32768;
    if (invert) s = -1 - s;
    return @intCast(std.math.clamp(s, -32768, 32767));
}

/// A value in the field's logical range as 0..255.
fn trigger(f: *const hid.Field, v: i32) u8 {
    const lo: i64 = f.logical_min;
    const hi: i64 = f.logical_max;
    if (hi <= lo) return 0;
    const c = std.math.clamp(@as(i64, v), lo, hi);
    return @intCast(@divTrunc((c - lo) * 255, hi - lo));
}

/// The hat's eight directions (0 up, clockwise) as d-pad bits; a value out
/// of range (its null state) is none.
fn hatBits(f: *const hid.Field, v: i32) u16 {
    const dir = v - f.logical_min;
    const span = f.logical_max - f.logical_min + 1;
    if (dir < 0 or dir >= span or span < 4) return 0;
    const eight: i32 = if (span == 4) dir * 2 else dir;
    return switch (eight) {
        0 => DPAD_UP,
        1 => DPAD_UP | DPAD_RIGHT,
        2 => DPAD_RIGHT,
        3 => DPAD_RIGHT | DPAD_DOWN,
        4 => DPAD_DOWN,
        5 => DPAD_DOWN | DPAD_LEFT,
        6 => DPAD_LEFT,
        7 => DPAD_LEFT | DPAD_UP,
        else => 0,
    };
}

/// A HID gamepad's input report (as the device sends it) as a Pad; null
/// for a report of another ID.
pub fn hidInput(l: *const Layout, d: *const hid.Descriptor, report: []const u8) ?Pad {
    if (d.uses_ids and (report.len == 0 or report[0] != l.report_id)) return null;
    var p: Pad = .{};
    if (l.button_field != 0xFF) {
        const f = &d.fields[l.button_field];
        var k: u16 = 0;
        while (k < f.count) : (k += 1) {
            const n = f.usageAt(k);
            if (n == 0 or n > 16) continue;
            if (f.value(report, k) != 0) p.buttons |= l.buttons[n - 1];
        }
    }
    const R = struct {
        fn get(dd: *const hid.Descriptor, r: Ref, rep: []const u8) ?struct { f: *const hid.Field, v: i32 } {
            if (r.field == 0xFF) return null;
            const f = &dd.fields[r.field];
            return .{ .f = f, .v = f.value(rep, r.index) };
        }
    };
    if (R.get(d, l.lx, report)) |e| p.lx = stick(e.f, e.v, false);
    if (R.get(d, l.ly, report)) |e| p.ly = stick(e.f, e.v, true);
    if (R.get(d, l.rx, report)) |e| p.rx = stick(e.f, e.v, false);
    if (R.get(d, l.ry, report)) |e| p.ry = stick(e.f, e.v, true);
    if (R.get(d, l.lt, report)) |e| p.lt = trigger(e.f, e.v);
    if (R.get(d, l.rt, report)) |e| p.rt = trigger(e.f, e.v);
    if (R.get(d, l.hat, report)) |e| p.buttons |= hatBits(e.f, e.v);
    return p;
}

test {
    _ = @import("gamepad_test.sig");
}
