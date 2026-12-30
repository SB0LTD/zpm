//! Whether a PCI Express function can be unplugged from outside, as the
//! bridges above it tell. Read only.
//!
//! Clear evidence: a bridge that is part of a Thunderbolt or USB4 controller
//! or dock (Intel's vendor-specific capability 0x1234, as Linux's probe.c
//! reads it, or a root port known to be one: pci.ids, Linux's quirks.c), or a
//! CardBus bridge. A slot that says it is hot-plug capable is only a hint:
//! many boards say so of an ordinary M.2 slot. (Firmware also marks external
//! ports, in ACPI methods, which nothing here can run.)
const std = @import("std");

pub const Evidence = struct {
    external: bool = false,
    maybe: bool = false,
    /// The number of the slot, as the board counts.
    slot: ?u16 = null,

    /// What a bridge says, and then one below it.
    pub fn below(above: Evidence, own: Evidence) Evidence {
        return .{ .external = above.external or own.external, .maybe = above.maybe or own.maybe, .slot = own.slot };
    }
};

const INTEL_PORTS = [_]u16{
    0x8a1d, 0x8a1f, 0x8a21, 0x8a23, // Ice Lake
    0x9a23, 0x9a25, 0x9a27, 0x9a29, 0x9a2b, 0x9a2d, 0x9a2f, 0x9a31, // Tiger Lake
    0x461f, 0x462f, 0x463f, 0x466e, // Alder Lake
    0xa71f, 0xa72f, 0xa73f, 0xa76e, // Raptor Lake
    0x7ec4, 0x7ec5, 0x7ec6, 0x7ec7, // Meteor Lake
    0xd34e, 0xd34f, 0xd360, 0xd44e, 0xd44f, 0xd460, // Nova Lake
};
/// Rembrandt, Phoenix, Strix, Krackan.
const AMD_PORTS = [_]u16{ 0x14cd, 0x14ef, 0x150a, 0x1125 };

fn known(id: u32) bool {
    const device: u16 = @truncate(id >> 16);
    return switch (id & 0xffff) {
        0x8086 => std.mem.indexOfScalar(u16, &INTEL_PORTS, device) != null,
        0x1022 => std.mem.indexOfScalar(u16, &AMD_PORTS, device) != null,
        else => false,
    };
}

/// One bridge. `config`: read32(offset) of its configuration space (all ones
/// where there is none).
pub fn bridge(config: anytype) Evidence {
    var e = Evidence{};
    const id = config.read32(0);
    if (config.read32(8) >> 16 == 0x0607 or known(id)) e.external = true;
    if (config.read32(4) & 0x0010_0000 == 0) return e;
    var at = config.read32(0x34) & 0xfc;
    const express = for (0..48) |_| {
        if (at < 0x40) return e;
        const head = config.read32(at);
        if (head & 0xff == 0x10) break at;
        at = (head >> 8) & 0xfc;
    } else return e;
    // (Slot Implemented: else the slot's registers mean nothing)
    if (config.read32(express) & (1 << 24) != 0) {
        const slot = config.read32(express + 0x14);
        if (slot & 0x40 != 0) e.maybe = true;
        if (slot >> 19 != 0 and slot != 0xffff_ffff) e.slot = @intCast(slot >> 19);
    }
    // Vendor-specific extended capabilities.
    if (id & 0xffff != 0x8086) return e;
    var far: u32 = 0x100;
    for (0..96) |_| {
        const head = config.read32(far);
        if (head == 0 or head == 0xffff_ffff) return e;
        if (head & 0xffff == 0x000b and config.read32(far + 4) & 0xffff == 0x1234) {
            e.external = true;
            return e;
        }
        far = (head >> 20) & 0xffc;
        if (far < 0x100) return e;
    }
    return e;
}

const Fake = struct {
    space: [0x400]u8 = @splat(0),
    fn put(f: *Fake, at: u32, v: u32) void {
        std.mem.writeInt(u32, f.space[at..][0..4], v, .little);
    }
    pub fn read32(f: *const Fake, at: u32) u32 {
        return std.mem.readInt(u32, f.space[at..][0..4], .little);
    }
    fn port(id: u32, slot: ?u32) Fake {
        var f = Fake{};
        f.put(0, id);
        f.put(4, 0x0010_0006);
        f.put(8, 0x0604_0001);
        f.put(0x34, 0x40);
        f.put(0x40, 0x0003_5001);
        f.put(0x50, if (slot != null) 0x0142_0010 else 0x0042_0010);
        f.put(0x64, slot orelse 0xffff_ffff);
        return f;
    }
};

test "an ordinary slot, a hot-plug one, none" {
    const t = std.testing;
    try t.expectEqual(Evidence{ .slot = 3 }, bridge(&Fake.port(0xa33c_8086, 3 << 19)));
    try t.expectEqual(Evidence{ .slot = 9, .maybe = true }, bridge(&Fake.port(0xa33c_8086, (9 << 19) | 0x60)));
    try t.expectEqual(Evidence{}, bridge(&Fake.port(0xa33c_8086, null)));
}

test "Thunderbolt and USB4: by the port's name, by Intel's capability; CardBus" {
    const t = std.testing;
    try t.expect(bridge(&Fake.port(0x9a23_8086, 0)).external);
    try t.expect(bridge(&Fake.port(0x14cd_1022, 0)).external);
    try t.expect(!bridge(&Fake.port(0x9a23_1022, 0)).external);
    var dock = Fake.port(0x15d3_8086, null);
    dock.put(0x100, 0x2001_0003); // a serial number first
    dock.put(0x200, 0x0001_000b);
    dock.put(0x204, 0x01c1_1234);
    try t.expect(bridge(&dock).external);
    dock.put(0x204, 0x01c1_1235);
    try t.expect(!bridge(&dock).external);
    dock.put(0x204, 0x01c1_1234);
    dock.put(0, 0x15d3_1b21); // (another vendor's number means nothing)
    try t.expect(!bridge(&dock).external);
    dock.put(0x100, 0x1001_0003); // a list that never ends
    dock.put(0, 0x15d3_8086);
    try t.expect(!bridge(&dock).external);
    var card = Fake{};
    card.put(0, 0x8039_104c);
    card.put(8, 0x0607_0000);
    try t.expect(bridge(&card).external);
}
