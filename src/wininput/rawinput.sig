//! Windows raw input, the model: what RegisterRawInputDevices,
//! GetRegisteredRawInputDevices, GetRawInputData, GetRawInputBuffer,
//! GetRawInputDeviceList and GetRawInputDeviceInfo answer, without the
//! windows and queues around them (a user32 brings those).
//!
//! - Types(Ptr): RAWINPUTHEADER, RAWMOUSE, RAWKEYBOARD, RAWINPUT,
//!   RAWINPUTDEVICE, RAWINPUTDEVICELIST and RID_DEVICE_INFO as a program of
//!   that pointer size lays them out (u32: a 32-bit program, u64: a 64-bit
//!   one); Native is this build's.
//! - Registry: a process's registrations under Windows' rules (all of a
//!   call's devices or none; RIDEV_REMOVE; a whole page; an excluded
//!   usage; RIDEV_NOLEGACY; a sink needs its window) and where a device's
//!   reports go (route).
//! - Ring: reports waiting for their program, in fixed storage; a report's
//!   handle names its slot and its number, so a handle the ring has gone
//!   past is refused, never read as a newer report.
//! - The reports a mouse and a keyboard make (mouseReport, keyReport), and
//!   GetRawInputBuffer's packing (each report at an 8-byte boundary,
//!   NEXTRAWINPUTBLOCK).
//! - One mouse and one keyboard device: their handles, names and
//!   descriptions (deviceList, deviceInfo).
//!
//! The caller serializes access (user32 holds its lock). No heap.
//! Written from Microsoft's published API documentation and headers'
//! layouts; no Windows code.

const std = @import("std");

// ── Constants (winuser.h) ───────────────────────────────────────────────────

pub const RIM_TYPEMOUSE: u32 = 0;
pub const RIM_TYPEKEYBOARD: u32 = 1;
pub const RIM_TYPEHID: u32 = 2;
/// WM_INPUT's wParam: the program's window has the input, or it is a sink
/// and another window has it.
pub const RIM_INPUT: u32 = 0;
pub const RIM_INPUTSINK: u32 = 1;

pub const PAGE_GENERIC_DESKTOP: u16 = 1;
pub const USAGE_MOUSE: u16 = 2;
pub const USAGE_KEYBOARD: u16 = 6;

pub const RIDEV_REMOVE: u32 = 0x1;
pub const RIDEV_EXCLUDE: u32 = 0x10;
pub const RIDEV_PAGEONLY: u32 = 0x20;
pub const RIDEV_NOLEGACY: u32 = 0x30;
pub const RIDEV_INPUTSINK: u32 = 0x100;
pub const RIDEV_EXINPUTSINK: u32 = 0x1000;
pub const RIDEV_DEVNOTIFY: u32 = 0x2000;

pub const RID_INPUT: u32 = 0x10000003;
pub const RID_HEADER: u32 = 0x10000005;
pub const RIDI_PREPARSEDDATA: u32 = 0x20000005;
pub const RIDI_DEVICENAME: u32 = 0x20000007;
pub const RIDI_DEVICEINFO: u32 = 0x2000000b;

pub const RI_MOUSE_WHEEL: u16 = 0x400;
pub const RI_MOUSE_HWHEEL: u16 = 0x800;
pub const RI_KEY_BREAK: u16 = 1;
pub const RI_KEY_E0: u16 = 2;

/// The two devices' handles.
pub const MOUSE_DEV: u64 = 0x7400;
pub const KEYBOARD_DEV: u64 = 0x7401;

/// What a call fails with, and its Windows error code (SetLastError's).
pub const Error = error{ InvalidParameter, InvalidHandle, InvalidWindow, InsufficientBuffer, TooMany };
pub fn code(e: Error) u32 {
    return switch (e) {
        error.InvalidParameter => 87,
        error.InvalidHandle => 6,
        error.InvalidWindow => 1400,
        error.InsufficientBuffer => 122,
        error.TooMany => 8, // ERROR_NOT_ENOUGH_MEMORY
    };
}

// ── The structures ──────────────────────────────────────────────────────────

pub fn Types(comptime Ptr: type) type {
    return struct {
        pub const Header = extern struct { ty: u32, size: u32, device: Ptr, wparam: Ptr };
        pub const Mouse = extern struct { flags: u16 = 0, pad: u16 = 0, button_flags: u16 = 0, button_data: u16 = 0, raw_buttons: u32 = 0, last_x: i32 = 0, last_y: i32 = 0, extra: u32 = 0 };
        pub const Keyboard = extern struct { make_code: u16 = 0, flags: u16 = 0, reserved: u16 = 0, vkey: u16 = 0, message: u32 = 0, extra: u32 = 0 };
        pub const Report = extern struct { header: Header, data: extern union { mouse: Mouse, keyboard: Keyboard } };
        pub const Device = extern struct { page: u16, usage: u16, flags: u32, target: Ptr };
        pub const ListEntry = extern struct { device: Ptr, ty: u32 };

        /// A mouse report: RI_MOUSE_* button flags (the wheel's turn in
        /// `data`) and the distance moved (relative, as a mouse reports).
        pub fn mouseReport(button_flags: u16, button_data: u16, dx: i32, dy: i32) Report {
            return .{
                .header = .{ .ty = RIM_TYPEMOUSE, .size = @sizeOf(Header) + @sizeOf(Mouse), .device = @intCast(MOUSE_DEV), .wparam = RIM_INPUT },
                .data = .{ .mouse = .{ .button_flags = button_flags, .button_data = button_data, .last_x = dx, .last_y = dy } },
            };
        }

        /// A keyboard report: the key's set-1 scan code (E0 for an extended
        /// key), its virtual key (Shift, Ctrl and Alt as the generic ones,
        /// as Windows reports them) and the message it makes.
        pub fn keyReport(scan: u16, ext: bool, down: bool, vk: u16, message: u32) Report {
            return .{
                .header = .{ .ty = RIM_TYPEKEYBOARD, .size = @sizeOf(Header) + @sizeOf(Keyboard), .device = @intCast(KEYBOARD_DEV), .wparam = RIM_INPUT },
                .data = .{ .keyboard = .{ .make_code = scan, .flags = (if (down) 0 else RI_KEY_BREAK) | (if (ext) RI_KEY_E0 else 0), .vkey = vk, .message = message } },
            };
        }

        /// The report's bytes (its header's size of them).
        pub fn bytes(r: *const Report) []const u8 {
            return std.mem.asBytes(r)[0..r.header.size];
        }

        pub const Route = struct {
            /// The window named, 0: the window with the keyboard.
            target: Ptr,
            sink: bool,
            no_legacy: bool,
        };

        /// A process's registrations.
        pub const Registry = struct {
            regs: [16]Device = undefined,
            n: u32 = 0,

            /// RegisterRawInputDevices: all of `list` or none. A device
            /// with a window must name one that is there (`exists`).
            pub fn register(r: *Registry, list: []const Device, exists: *const fn (Ptr) bool) Error!void {
                if (list.len == 0) return error.InvalidParameter;
                var adds: u32 = 0;
                for (list) |d| {
                    const sink = d.flags & (RIDEV_INPUTSINK | RIDEV_EXINPUTSINK) != 0;
                    if (d.flags & RIDEV_REMOVE != 0) {
                        if (d.target != 0) return error.InvalidParameter;
                        continue;
                    }
                    if (sink and d.target == 0) return error.InvalidParameter;
                    if (d.flags & RIDEV_NOLEGACY == RIDEV_PAGEONLY and d.usage != 0) return error.InvalidParameter;
                    if (d.target != 0 and !exists(d.target)) return error.InvalidWindow;
                    if (r.find(d.page, d.usage) == null) adds += 1;
                }
                if (r.n + adds > r.regs.len) return error.TooMany;
                for (list) |d| {
                    const at = r.find(d.page, d.usage);
                    if (d.flags & RIDEV_REMOVE != 0) {
                        if (at) |i| {
                            r.regs[i] = r.regs[r.n - 1];
                            r.n -= 1;
                        }
                    } else if (at) |i| {
                        r.regs[i] = d;
                    } else {
                        r.regs[r.n] = d;
                        r.n += 1;
                    }
                }
            }

            fn find(r: *const Registry, page: u16, usage: u16) ?u32 {
                for (r.regs[0..r.n], 0..) |d, i| if (d.page == page and d.usage == usage) return @intCast(i);
                return null;
            }

            /// Where a generic-desktop usage's reports go: its own
            /// registration, else its page's; none when excluded or not
            /// registered.
            pub fn route(r: *const Registry, usage: u16) ?Route {
                const d = blk: {
                    if (r.find(PAGE_GENERIC_DESKTOP, usage)) |i| {
                        const d = r.regs[i];
                        if (d.flags & RIDEV_NOLEGACY == RIDEV_EXCLUDE) return null;
                        break :blk d;
                    }
                    for (r.regs[0..r.n]) |d| {
                        if (d.page == PAGE_GENERIC_DESKTOP and d.flags & RIDEV_NOLEGACY == RIDEV_PAGEONLY) break :blk d;
                    }
                    return null;
                };
                return .{ .target = d.target, .sink = d.flags & (RIDEV_INPUTSINK | RIDEV_EXINPUTSINK) != 0, .no_legacy = d.flags & RIDEV_NOLEGACY == RIDEV_NOLEGACY };
            }

            /// GetRegisteredRawInputDevices: with no list, the count.
            pub fn copy(r: *const Registry, out: ?[]Device, n: *u32) Error!u32 {
                const o = out orelse {
                    n.* = r.n;
                    return 0;
                };
                if (o.len < r.n) {
                    n.* = r.n;
                    return error.InsufficientBuffer;
                }
                @memcpy(o[0..r.n], r.regs[0..r.n]);
                return r.n;
            }
        };

        /// Reports waiting for their program: N slots (a power of two).
        pub fn Ring(comptime N: u32) type {
            std.debug.assert(N & (N - 1) == 0 and N <= 0x100_0000);
            return struct {
                const Self = @This();
                const TAG: u64 = 0x0100_0000;
                const MASK: u32 = 0xFF_FFFF;

                slots: [N]Report = undefined,
                seq: [N]u32 = [_]u32{0} ** N,
                next: u32 = 1,

                /// Keeps a report: its handle (HRAWINPUT).
                pub fn put(s: *Self, rep: Report) Ptr {
                    const n = s.next;
                    s.next = if (n >= MASK) 1 else n + 1;
                    s.slots[n % N] = rep;
                    s.seq[n % N] = n;
                    return @intCast(TAG | n);
                }

                /// The report a handle names, while it is still kept.
                pub fn get(s: *Self, h: u64) ?*Report {
                    if (h & ~@as(u64, MASK) != TAG) return null;
                    const n: u32 = @intCast(h & MASK);
                    if (n == 0 or s.seq[n % N] != n) return null;
                    return &s.slots[n % N];
                }
            };
        }

        /// GetRawInputData: the report (RID_INPUT) or its header
        /// (RID_HEADER) into `out`; with no buffer, the size it needs.
        pub fn getData(rep: *const Report, cmd: u32, out: ?[]u8, size: *u32, header_size: u32) Error!u32 {
            if (header_size != @sizeOf(Header) or (cmd != RID_INPUT and cmd != RID_HEADER)) return error.InvalidParameter;
            const need: u32 = if (cmd == RID_HEADER) @sizeOf(Header) else rep.header.size;
            const o = out orelse {
                size.* = need;
                return 0;
            };
            if (o.len < need) return error.InsufficientBuffer;
            @memcpy(o[0..need], std.mem.asBytes(rep)[0..need]);
            return need;
        }

        /// GetRawInputBuffer's packing: puts `rep` at `used.*` in `out`
        /// when it fits, and moves `used.*` to the next 8-byte boundary.
        pub fn place(out: []u8, used: *u32, rep: *const Report) bool {
            const b = bytes(rep);
            if (used.* + b.len > out.len) return false;
            @memcpy(out[used.*..][0..b.len], b);
            used.* = nextBlock(used.* + @as(u32, @intCast(b.len)));
            return true;
        }

        /// GetRawInputDeviceList: the mouse and the keyboard.
        pub fn deviceList(out: ?[]ListEntry, n: *u32) Error!u32 {
            const o = out orelse {
                n.* = 2;
                return 0;
            };
            if (o.len < 2) {
                n.* = 2;
                return error.InsufficientBuffer;
            }
            o[0] = .{ .device = @intCast(MOUSE_DEV), .ty = RIM_TYPEMOUSE };
            o[1] = .{ .device = @intCast(KEYBOARD_DEV), .ty = RIM_TYPEKEYBOARD };
            return 2;
        }
    };
}

pub const Native = Types(usize);

/// NEXTRAWINPUTBLOCK: reports in a buffer start at 8-byte boundaries.
pub fn nextBlock(at: u32) u32 {
    return (at + 7) & ~@as(u32, 7);
}

/// RI_MOUSE_*_BUTTON_DOWN / _UP of a button (1 left, 2 right, 4 middle, 5
/// and 6 the side ones, as Windows numbers VK_LBUTTON..VK_XBUTTON2).
pub fn buttonFlags(btn: u8, down: bool) u16 {
    const d: u16 = switch (btn) {
        1 => 0x1,
        2 => 0x4,
        4 => 0x10,
        5 => 0x40,
        6 => 0x100,
        else => return 0,
    };
    return if (down) d else d << 1;
}

/// The wheel's report: a turn in WHEEL_DELTA units (120 a notch).
pub fn wheelFlags(horizontal: bool) u16 {
    return if (horizontal) RI_MOUSE_HWHEEL else RI_MOUSE_WHEEL;
}

// ── The devices' descriptions ───────────────────────────────────────────────

/// Device names in the interface form, under Galaxy's own bus, with the
/// mouse's and the keyboard's interface classes (GUID_DEVINTERFACE_MOUSE,
/// GUID_DEVINTERFACE_KEYBOARD).
pub const MOUSE_NAME = "\\\\?\\GALAXY#MOUSE#0#{378de44c-56ef-11d1-bc8c-00a0c91405dd}";
pub const KEYBOARD_NAME = "\\\\?\\GALAXY#KEYBOARD#0#{884b96c3-56ef-11d1-bc8c-00a0c91405dd}";

/// RID_DEVICE_INFO
pub const DeviceInfo = extern struct { size: u32, ty: u32, f: [6]u32 };

/// GetRawInputDeviceInfo(W or A): the name (*size in characters, the
/// ending zero with them), the description, or the HID description (none:
/// not HID devices). `out` is the caller's buffer, *size long in the
/// command's unit; null asks the size.
pub fn deviceInfo(dev: u64, cmd: u32, out: ?[*]u8, size: *u32, wide: bool) Error!u32 {
    if (dev != MOUSE_DEV and dev != KEYBOARD_DEV) return error.InvalidHandle;
    const is_mouse = dev == MOUSE_DEV;
    switch (cmd) {
        RIDI_DEVICENAME => {
            const name: []const u8 = if (is_mouse) MOUSE_NAME else KEYBOARD_NAME;
            const need: u32 = @intCast(name.len + 1);
            const o = out orelse {
                size.* = need;
                return 0;
            };
            if (size.* < need) {
                size.* = need;
                return error.InsufficientBuffer;
            }
            if (wide) {
                for (name, 0..) |ch, i| std.mem.writeInt(u16, o[i * 2 ..][0..2], ch, .little);
                std.mem.writeInt(u16, o[name.len * 2 ..][0..2], 0, .little);
            } else {
                @memcpy(o[0..name.len], name);
                o[name.len] = 0;
            }
            return need;
        },
        RIDI_DEVICEINFO => {
            const need: u32 = @sizeOf(DeviceInfo);
            const o = out orelse {
                size.* = need;
                return 0;
            };
            if (size.* < need) {
                size.* = need;
                return error.InsufficientBuffer;
            }
            const info: DeviceInfo = if (is_mouse)
                // id, buttons, sample rate (none: not a PS/2 mouse), horizontal wheel
                .{ .size = need, .ty = RIM_TYPEMOUSE, .f = .{ 0x100, 5, 0, 1, 0, 0 } }
            else
                // type (enhanced 101/102-key), subtype, mode, function keys, lights, keys
                .{ .size = need, .ty = RIM_TYPEKEYBOARD, .f = .{ 4, 0, 1, 12, 3, 101 } };
            @memcpy(o[0..need], std.mem.asBytes(&info));
            return need;
        },
        RIDI_PREPARSEDDATA => {
            size.* = 0;
            return 0;
        },
        else => return error.InvalidParameter,
    }
}

test {
    _ = @import("rawinput_test.sig");
}
