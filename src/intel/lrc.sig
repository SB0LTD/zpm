//! The logical ring context: the state the hardware loads when a context
//! starts and saves when it stops.
//!
//! Page 0 is the context's own status page; from page 1 the registers, as
//! MI_LOAD_REGISTER_IMM lists the hardware runs through. Which registers and
//! where: the PRMs' "Register State Context" tables (Broadwell Vol 7, Tiger
//! Lake Vol 9) and i915's intel_lrc.c (Linux v6.12, MIT), which agree. The
//! rest of the image is the engine's own; it writes it at the first save.

const std = @import("std");
const regs = @import("regs.sig");

pub const Engine = enum {
    render,
    copy,

    pub fn base(e: Engine) u32 {
        return switch (e) {
            .render => regs.RCS,
            .copy => regs.BCS,
        };
    }
};

/// Pages of a context, its status page included.
pub fn pages(ver: u8, e: Engine) u32 {
    return switch (e) {
        .copy => 2,
        .render => switch (ver) {
            8 => 20,
            9 => 22,
            else => 14,
        },
    };
}
pub const MAX_PAGES = 22;

/// Words of the register page (from the context's second page).
pub const at = struct {
    pub const CONTROL = 0x03;
    pub const RING_HEAD = 0x05;
    pub const RING_TAIL = 0x07;
    pub const RING_START = 0x09;
    pub const RING_CTL = 0x0b;
    pub const TIMESTAMP = 0x23;
    pub const PDP0_HIGH = 0x31;
    pub const PDP0_LOW = 0x33;
    pub const POWER = 0x43;
};

const List = struct { at: u16, posted: bool, regs: []const u16 };

const ring_a = [_]u16{ 0x244, 0x034, 0x030, 0x038, 0x03c, 0x168, 0x140, 0x110 };
const second = [_]u16{ 0x11c, 0x114, 0x118 };
const per_ctx = [_]u16{ 0x1c0, 0x1c4, 0x1c8 };
const tables = [_]u16{ 0x3a8, 0x28c, 0x288, 0x284, 0x280, 0x27c, 0x278, 0x274, 0x270 };
const tail_of_gprs = blk: {
    var r: [32]u16 = undefined;
    for (&r, 0..) |*x, i| x.* = 0x600 + 4 * i;
    break :blk r;
};
const wide = [_]u16{ 0x028, 0x09c, 0x0c0, 0x178, 0x17c, 0x358, 0x170, 0x150, 0x154, 0x158, 0x41c } ++ tail_of_gprs ++ [_]u16{0x068};

const gen8_render = [_]List{
    .{ .at = 0x01, .posted = true, .regs = &(ring_a ++ second ++ per_ctx) },
    .{ .at = 0x21, .posted = true, .regs = &tables },
    .{ .at = 0x41, .posted = false, .regs = &.{0x0c8} },
};
const gen9_render = gen8_render ++ [_]List{.{ .at = 0x51, .posted = true, .regs = &wide }};
const gen11_render = [_]List{
    .{ .at = 0x01, .posted = true, .regs = &(ring_a ++ second ++ per_ctx ++ [_]u16{0x180}) },
    .{ .at = 0x21, .posted = true, .regs = &tables },
    .{ .at = 0x34, .posted = true, .regs = &.{0x1b0} },
    .{ .at = 0x41, .posted = false, .regs = &.{0x0c8} },
};
const gen12_render = [_]List{
    .{ .at = 0x01, .posted = true, .regs = &(ring_a ++ per_ctx ++ [_]u16{ 0x180, 0x2b4 }) },
    .{ .at = 0x21, .posted = true, .regs = &tables },
    .{ .at = 0x34, .posted = true, .regs = &.{ 0x1b0, 0x5a8, 0x5ac } },
    .{ .at = 0x41, .posted = false, .regs = &.{0x0c8} },
    .{ .at = 0x51, .posted = true, .regs = &([_]u16{0x588} ** 6 ++ wide ++ [_]u16{0x084}) },
};
const gen8_copy = [_]List{
    .{ .at = 0x01, .posted = false, .regs = &(ring_a ++ second) },
    .{ .at = 0x21, .posted = false, .regs = &tables },
    .{ .at = 0x41, .posted = false, .regs = &.{ 0x200, 0x028 } },
};
const gen9_copy = [_]List{
    .{ .at = 0x01, .posted = true, .regs = &(ring_a ++ second ++ per_ctx) },
    .{ .at = 0x21, .posted = true, .regs = &tables },
    .{ .at = 0x41, .posted = true, .regs = &.{0x200} },
    .{ .at = 0x51, .posted = true, .regs = &wide },
};
const gen12_copy = [_]List{
    .{ .at = 0x01, .posted = true, .regs = &(ring_a ++ per_ctx ++ [_]u16{ 0x180, 0x2b4 }) },
    .{ .at = 0x21, .posted = true, .regs = &tables },
};

fn lists(ver: u8, e: Engine) []const List {
    return switch (e) {
        .render => switch (ver) {
            8 => &gen8_render,
            9 => &gen9_render,
            11 => &gen11_render,
            else => &gen12_render,
        },
        .copy => switch (ver) {
            8 => &gen8_copy,
            9, 11 => &gen9_copy,
            else => &gen12_copy,
        },
    };
}

pub const Setup = struct {
    /// GGTT address and bytes of the ring.
    ring: u32,
    ring_bytes: u32,
    /// Physical address of the context's top page table.
    tables: u64,
    /// R_PWR_CLK_STATE: how much of the GPU to power (0: all, Gen8).
    power: u32 = 0,
};

const CTL_INHIBIT_RESTORE: u32 = 1 << 0;
const CTL_RS_ENABLE: u32 = 1 << 1;
const CTL_INHIBIT_SAVE: u32 = 1 << 2;
const CTL_INHIBIT_SYNC_SWITCH: u32 = 1 << 3;

fn control(ver: u8, first: bool) u32 {
    var c = regs.maskedOn(CTL_INHIBIT_SYNC_SWITCH) | regs.maskedOff(CTL_INHIBIT_RESTORE);
    if (first) c |= CTL_INHIBIT_RESTORE;
    if (ver < 11) c |= regs.maskedOff(CTL_INHIBIT_SAVE | CTL_RS_ENABLE);
    return c;
}

/// Writes a new context's register page. The engine's own state is not
/// loaded the first time (there is none yet).
pub fn init(page: []u32, ver: u8, e: Engine, s: Setup) void {
    @memset(page, 0);
    var end: usize = 0;
    for (lists(ver, e)) |l| {
        var i: usize = l.at;
        page[i] = (0x22 << 23) | @as(u32, @intCast(2 * l.regs.len - 1)) | (@as(u32, @intFromBool(l.posted)) << 12) |
            (@as(u32, @intFromBool(ver >= 11)) << 19);
        i += 1;
        for (l.regs) |r| {
            page[i] = e.base() + r;
            i += 2;
        }
        end = i;
    }
    // (nothing after the lists is a register yet)
    page[end] = (0x0a << 23) | @as(u32, @intFromBool(ver >= 11));
    page[at.CONTROL] = control(ver, true);
    page[at.RING_START] = s.ring;
    page[at.RING_CTL] = (s.ring_bytes - 4096) | 1;
    page[at.PDP0_HIGH] = @truncate(s.tables >> 32);
    page[at.PDP0_LOW] = @truncate(s.tables);
    if (e == .render) page[at.POWER] = s.power;
    // MI_MODE is in the longer lists: do not start stopped.
    if (ver >= 9 and !(ver == 11 and e == .render) and !(ver >= 12 and e == .copy)) {
        const list = lists(ver, e);
        const last = list[list.len - 1];
        for (last.regs, 0..) |r, i| {
            if (r == 0x09c) page[last.at + 2 + 2 * i] = regs.maskedOff(regs.MI_MODE_STOP_RING);
        }
    }
}

/// From the second run on the engine loads its own state too.
pub fn ran(page: []u32, ver: u8) void {
    page[at.CONTROL] = control(ver, false);
}

/// Context descriptor. `id` tells contexts apart (not 0).
pub fn descriptor(ver: u8, e: Engine, lrca: u32, id: u11, restore: bool) u64 {
    var d: u64 = lrca | 1 // valid
    | (3 << 3) // 64-bit page tables, "legacy" (no shared memory)
    | (1 << 8); // privileged: its page tables are the driver's
    if (ver == 8) d |= 1 << 5; // L3 and LLC coherent
    if (restore) d |= 1 << 2; // even if it ran last
    if (ver >= 11) {
        d |= @as(u64, id) << 37;
        d |= @as(u64, if (e == .render) 0 else 3) << 61; // engine class
    } else d |= @as(u64, id) << 32;
    return d;
}

/// R_PWR_CLK_STATE: all that the fuses left.
pub fn power(ver: u8, slices: u8, subslices: u8, eus_per_subslice: u8) u32 {
    const ON: u32 = 1 << 31;
    if (ver == 8 or subslices == 0) return 0;
    if (ver == 9) {
        var v: u32 = 0;
        if (slices > 1) v |= ON | (1 << 18) | (@as(u32, slices) << 15);
        if (eus_per_subslice > 2) v |= ON | (@as(u32, eus_per_subslice) << 4) | eus_per_subslice;
        return v;
    }
    if (ver == 11) {
        // The subslice count has room for four, so all of them are asked for
        // as two slices (i915's intel_sseu_make_rpcs has the rule).
        var v = ON | (1 << 18) | (@as(u32, eus_per_subslice) << 4) | eus_per_subslice;
        if (subslices % 2 == 0) v |= 2 << 12 else v |= (1 << 12) | (1 << 11) | (@as(u32, @min(4, subslices)) << 8);
        return v;
    }
    return ON | (1 << 18) | (@as(u32, slices) << 12);
}
