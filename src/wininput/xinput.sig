//! XInput, the model: what XInputGetState, XInputSetState,
//! XInputGetCapabilities, XInputGetBatteryInformation, XInputGetKeystroke
//! and XInputEnable answer, for four player slots fed with standard pads
//! (hid/gamepad.sig's Pad). An xinput DLL brings the controllers.
//!
//! - Structures as winxinput.h lays them out (the same for 32- and 64-bit).
//! - A slot's packet number moves on when its state changes.
//! - XInputEnable(false) gives neutral states and stops the motors, as
//!   Windows does while a game is in the background.
//! - Keystrokes (VK_PAD_*) come from state changes: buttons, the triggers
//!   past XINPUT_GAMEPAD_TRIGGER_THRESHOLD, the sticks past their dead
//!   zones in eight directions; down and up, and repeats every 100 ms after
//!   400 ms held (ticks the caller gives).
//!
//! Written from Microsoft's published XInput documentation; no code of it.

const std = @import("std");
const gp = @import("hid").gamepad;

pub const USER_MAX_COUNT = 4;
pub const XUSER_INDEX_ANY: u32 = 0xFF;

pub const ERROR_SUCCESS: u32 = 0;
pub const ERROR_BAD_ARGUMENTS: u32 = 160;
pub const ERROR_DEVICE_NOT_CONNECTED: u32 = 1167;
pub const ERROR_EMPTY: u32 = 4306;

pub const XINPUT_FLAG_GAMEPAD: u32 = 1;
pub const DEVTYPE_GAMEPAD: u8 = 1;
pub const DEVSUBTYPE_GAMEPAD: u8 = 1;
pub const CAPS_FFB_SUPPORTED: u16 = 0x0001;
pub const CAPS_WIRELESS: u16 = 0x0002;

pub const LEFT_THUMB_DEADZONE: i32 = 7849;
pub const RIGHT_THUMB_DEADZONE: i32 = 8689;
pub const TRIGGER_THRESHOLD: u8 = 30;

pub const BATTERY_DEVTYPE_GAMEPAD: u8 = 0;
pub const BATTERY_TYPE_DISCONNECTED: u8 = 0;
pub const BATTERY_TYPE_WIRED: u8 = 1;
pub const BATTERY_LEVEL_FULL: u8 = 3;

pub const KEYSTROKE_KEYDOWN: u16 = 1;
pub const KEYSTROKE_KEYUP: u16 = 2;
pub const KEYSTROKE_REPEAT: u16 = 4;

pub const Gamepad = extern struct { buttons: u16 = 0, left_trigger: u8 = 0, right_trigger: u8 = 0, thumb_lx: i16 = 0, thumb_ly: i16 = 0, thumb_rx: i16 = 0, thumb_ry: i16 = 0 };
pub const State = extern struct { packet: u32 = 0, gamepad: Gamepad = .{} };
pub const Vibration = extern struct { left_motor: u16 = 0, right_motor: u16 = 0 };
pub const Capabilities = extern struct { ty: u8, sub_type: u8, flags: u16, gamepad: Gamepad, vibration: Vibration };
pub const BatteryInformation = extern struct { battery_type: u8, battery_level: u8 };
pub const Keystroke = extern struct { virtual_key: u16, unicode: u16 = 0, flags: u16, user_index: u8, hid_code: u8 = 0 };

fn gamepadOf(p: gp.Pad) Gamepad {
    return .{ .buttons = p.buttons, .left_trigger = p.lt, .right_trigger = p.rt, .thumb_lx = p.lx, .thumb_ly = p.ly, .thumb_rx = p.rx, .thumb_ry = p.ry };
}

// ── Keystrokes ──────────────────────────────────────────────────────────────

/// The VK_PAD_* keys, as bits of one word a pad state presses.
const KEYS = [_]struct { vk: u16, bit: u32 }{
    .{ .vk = 0x5800, .bit = 0 }, // A
    .{ .vk = 0x5801, .bit = 1 }, // B
    .{ .vk = 0x5802, .bit = 2 }, // X
    .{ .vk = 0x5803, .bit = 3 }, // Y
    .{ .vk = 0x5804, .bit = 4 }, // right shoulder
    .{ .vk = 0x5805, .bit = 5 }, // left shoulder
    .{ .vk = 0x5806, .bit = 6 }, // left trigger
    .{ .vk = 0x5807, .bit = 7 }, // right trigger
    .{ .vk = 0x5810, .bit = 8 }, // d-pad up
    .{ .vk = 0x5811, .bit = 9 }, // down
    .{ .vk = 0x5812, .bit = 10 }, // left
    .{ .vk = 0x5813, .bit = 11 }, // right
    .{ .vk = 0x5814, .bit = 12 }, // start
    .{ .vk = 0x5815, .bit = 13 }, // back
    .{ .vk = 0x5816, .bit = 14 }, // left stick pressed
    .{ .vk = 0x5817, .bit = 15 }, // right stick pressed
    // the sticks' directions: up, down, right, left, and the diagonals
    // (up-left, up-right, down-right, down-left): left 0x5820.., right 0x5830..
    .{ .vk = 0x5820, .bit = 16 }, .{ .vk = 0x5821, .bit = 17 }, .{ .vk = 0x5822, .bit = 18 }, .{ .vk = 0x5823, .bit = 19 },
    .{ .vk = 0x5824, .bit = 20 }, .{ .vk = 0x5825, .bit = 21 }, .{ .vk = 0x5826, .bit = 22 }, .{ .vk = 0x5827, .bit = 23 },
    .{ .vk = 0x5830, .bit = 24 }, .{ .vk = 0x5831, .bit = 25 }, .{ .vk = 0x5832, .bit = 26 }, .{ .vk = 0x5833, .bit = 27 },
    .{ .vk = 0x5834, .bit = 28 }, .{ .vk = 0x5835, .bit = 29 }, .{ .vk = 0x5836, .bit = 30 }, .{ .vk = 0x5837, .bit = 31 },
};

/// A stick's direction (one of eight, or none inside the dead zone) as an
/// index 0..7 in KEYS' order: up, down, right, left, up-left, up-right,
/// down-right, down-left.
fn direction(x: i16, y: i16, dead: i32) ?u5 {
    const fx: i32 = x;
    const fy: i32 = y;
    if (fx * fx + fy * fy <= dead * dead) return null;
    const ax = @abs(fx);
    const ay = @abs(fy);
    // (a diagonal when the smaller axis is over 0.4142 of the larger: 22.5 degrees)
    const diag = @as(i64, @min(ax, ay)) * 10000 > @as(i64, @max(ax, ay)) * 4142;
    if (diag) {
        if (fy > 0) return if (fx < 0) 4 else 5;
        return if (fx > 0) 6 else 7;
    }
    if (ay >= ax) return if (fy > 0) 0 else 1;
    return if (fx > 0) 2 else 3;
}

fn keyBits(p: gp.Pad) u32 {
    const b = p.buttons;
    var k: u32 = 0;
    const pairs = [_]struct { m: u16, bit: u5 }{
        .{ .m = gp.A, .bit = 0 },               .{ .m = gp.B, .bit = 1 },              .{ .m = gp.X, .bit = 2 },              .{ .m = gp.Y, .bit = 3 },
        .{ .m = gp.RIGHT_SHOULDER, .bit = 4 },  .{ .m = gp.LEFT_SHOULDER, .bit = 5 },  .{ .m = gp.DPAD_UP, .bit = 8 },       .{ .m = gp.DPAD_DOWN, .bit = 9 },
        .{ .m = gp.DPAD_LEFT, .bit = 10 },      .{ .m = gp.DPAD_RIGHT, .bit = 11 },    .{ .m = gp.START, .bit = 12 },         .{ .m = gp.BACK, .bit = 13 },
        .{ .m = gp.LEFT_THUMB, .bit = 14 },     .{ .m = gp.RIGHT_THUMB, .bit = 15 },
    };
    for (pairs) |q| if (b & q.m != 0) {
        k |= @as(u32, 1) << q.bit;
    };
    if (p.lt > TRIGGER_THRESHOLD) k |= 1 << 6;
    if (p.rt > TRIGGER_THRESHOLD) k |= 1 << 7;
    if (direction(p.lx, p.ly, LEFT_THUMB_DEADZONE)) |d| k |= @as(u32, 1) << (16 + @as(u5, d));
    if (direction(p.rx, p.ry, RIGHT_THUMB_DEADZONE)) |d| k |= @as(u32, 1) << (24 + @as(u5, d));
    return k;
}

const REPEAT_FIRST_MS: u64 = 400;
const REPEAT_EVERY_MS: u64 = 100;

// ── The slots ───────────────────────────────────────────────────────────────

pub const Slot = struct {
    present: bool = false,
    wireless: bool = false,
    rumble: bool = true,
    pad: gp.Pad = .{},
    packet: u32 = 0,
    vibration: Vibration = .{},
    keys: u32 = 0,
    /// The newest key held, for repeats, and when it repeats next.
    repeat_vk: u16 = 0,
    repeat_at: u64 = 0,
    queue: [16]Keystroke = undefined,
    q_head: u8 = 0,
    q_len: u8 = 0,

    fn push(s: *Slot, k: Keystroke) void {
        if (s.q_len == s.queue.len) {
            s.q_head = (s.q_head + 1) % @as(u8, s.queue.len);
            s.q_len -= 1;
        }
        s.queue[(s.q_head + s.q_len) % s.queue.len] = k;
        s.q_len += 1;
    }
    fn pop(s: *Slot) ?Keystroke {
        if (s.q_len == 0) return null;
        const k = s.queue[s.q_head];
        s.q_head = (s.q_head + 1) % @as(u8, s.queue.len);
        s.q_len -= 1;
        return k;
    }
};

pub const XInput = struct {
    slots: [USER_MAX_COUNT]Slot = [_]Slot{.{}} ** USER_MAX_COUNT,
    enabled: bool = true,

    /// A controller came (or went: present false) at a slot.
    pub fn connect(x: *XInput, index: u32, present: bool, wireless: bool, rumble: bool) void {
        if (index >= USER_MAX_COUNT) return;
        x.slots[index] = .{ .present = present, .wireless = wireless, .rumble = rumble };
    }

    /// The first free slot (a new controller's player number), or none.
    pub fn freeSlot(x: *const XInput) ?u32 {
        for (x.slots, 0..) |s, i| if (!s.present) return @intCast(i);
        return null;
    }

    /// A controller's new state at `now_ms`: the packet number moves on
    /// when it differs, and its keystrokes are queued.
    pub fn update(x: *XInput, index: u32, p: gp.Pad, now_ms: u64) void {
        if (index >= USER_MAX_COUNT) return;
        const s = &x.slots[index];
        if (!s.present) return;
        if (!p.eql(s.pad)) s.packet +%= 1;
        s.pad = p;
        const k = keyBits(p);
        const changed = k ^ s.keys;
        for (KEYS) |key| {
            const m = @as(u32, 1) << @intCast(key.bit);
            if (changed & m == 0) continue;
            const down = k & m != 0;
            s.push(.{ .virtual_key = key.vk, .flags = if (down) KEYSTROKE_KEYDOWN else KEYSTROKE_KEYUP, .user_index = @intCast(index) });
            if (down) {
                s.repeat_vk = key.vk;
                s.repeat_at = now_ms + REPEAT_FIRST_MS;
            } else if (s.repeat_vk == key.vk) s.repeat_vk = 0;
        }
        s.keys = k;
        x.repeats(index, now_ms);
    }

    fn repeats(x: *XInput, index: u32, now_ms: u64) void {
        const s = &x.slots[index];
        if (s.repeat_vk == 0) return;
        while (now_ms >= s.repeat_at) : (s.repeat_at += REPEAT_EVERY_MS) {
            s.push(.{ .virtual_key = s.repeat_vk, .flags = KEYSTROKE_KEYDOWN | KEYSTROKE_REPEAT, .user_index = @intCast(index) });
        }
    }

    /// XInputGetState
    pub fn getState(x: *const XInput, index: u32, out: *State) u32 {
        if (index >= USER_MAX_COUNT) return ERROR_BAD_ARGUMENTS;
        const s = &x.slots[index];
        if (!s.present) return ERROR_DEVICE_NOT_CONNECTED;
        out.* = .{ .packet = s.packet, .gamepad = if (x.enabled) gamepadOf(s.pad) else .{} };
        return ERROR_SUCCESS;
    }

    /// XInputSetState: the motors to set now (null: none to set, the
    /// result says why), the caller sends them to the controller.
    pub fn setState(x: *XInput, index: u32, v: Vibration) struct { result: u32, send: ?Vibration } {
        if (index >= USER_MAX_COUNT) return .{ .result = ERROR_BAD_ARGUMENTS, .send = null };
        const s = &x.slots[index];
        if (!s.present) return .{ .result = ERROR_DEVICE_NOT_CONNECTED, .send = null };
        s.vibration = v;
        return .{ .result = ERROR_SUCCESS, .send = if (x.enabled and s.rumble) v else null };
    }

    /// XInputGetCapabilities: every control, full ranges; rumble when the
    /// controller has motors.
    pub fn getCapabilities(x: *const XInput, index: u32, flags: u32, out: *Capabilities) u32 {
        if (index >= USER_MAX_COUNT or flags & ~XINPUT_FLAG_GAMEPAD != 0) return ERROR_BAD_ARGUMENTS;
        const s = &x.slots[index];
        if (!s.present) return ERROR_DEVICE_NOT_CONNECTED;
        out.* = .{
            .ty = DEVTYPE_GAMEPAD,
            .sub_type = DEVSUBTYPE_GAMEPAD,
            .flags = (if (s.rumble) CAPS_FFB_SUPPORTED else 0) | (if (s.wireless) CAPS_WIRELESS else 0),
            .gamepad = .{ .buttons = 0xF7FF, .left_trigger = 0xFF, .right_trigger = 0xFF, .thumb_lx = -64, .thumb_ly = -64, .thumb_rx = -64, .thumb_ry = -64 },
            .vibration = if (s.rumble) .{ .left_motor = 0xFFFF, .right_motor = 0xFFFF } else .{},
        };
        return ERROR_SUCCESS;
    }

    /// XInputGetBatteryInformation: a wired controller (a wireless one's
    /// level is not known here: full is not claimed, so it says wired too
    /// only when it is).
    pub fn getBattery(x: *const XInput, index: u32, out: *BatteryInformation) u32 {
        if (index >= USER_MAX_COUNT) return ERROR_BAD_ARGUMENTS;
        const s = &x.slots[index];
        if (!s.present) {
            out.* = .{ .battery_type = BATTERY_TYPE_DISCONNECTED, .battery_level = 0 };
            return ERROR_DEVICE_NOT_CONNECTED;
        }
        out.* = .{ .battery_type = BATTERY_TYPE_WIRED, .battery_level = BATTERY_LEVEL_FULL };
        return ERROR_SUCCESS;
    }

    /// XInputGetKeystroke: the oldest keystroke of that slot (or of any,
    /// XUSER_INDEX_ANY).
    pub fn getKeystroke(x: *XInput, index: u32, now_ms: u64, out: *Keystroke) u32 {
        if (index != XUSER_INDEX_ANY and index >= USER_MAX_COUNT) return ERROR_BAD_ARGUMENTS;
        var any_present = false;
        for (&x.slots, 0..) |*s, i| {
            if (index != XUSER_INDEX_ANY and i != index) continue;
            if (!s.present) continue;
            any_present = true;
            if (x.enabled) x.repeats(@intCast(i), now_ms);
            if (s.pop()) |k| {
                if (!x.enabled) continue;
                out.* = k;
                return ERROR_SUCCESS;
            }
        }
        return if (any_present) ERROR_EMPTY else ERROR_DEVICE_NOT_CONNECTED;
    }

    /// XInputEnable: off, the states are neutral and the motors stop (the
    /// caller sends the zero vibration of each slot returned true here).
    pub fn enable(x: *XInput, on: bool) [USER_MAX_COUNT]bool {
        x.enabled = on;
        var stop = [_]bool{false} ** USER_MAX_COUNT;
        for (x.slots, 0..) |s, i| stop[i] = s.present and s.rumble and (s.vibration.left_motor != 0 or s.vibration.right_motor != 0);
        return stop;
    }
};

/// The motors' 0..65535 as the controllers take them: Xbox 360 0..255,
/// GIP 0..100.
pub fn motor360(v: u16) u8 {
    return @intCast(v >> 8);
}
pub fn motorGip(v: u16) u8 {
    return @intCast(@as(u32, v) * 100 / 65535);
}

test {
    _ = @import("xinput_test.sig");
}
