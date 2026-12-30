//! Which Intel GPU: platform, generation and size by PCI device id, and
//! what the fuses left enabled.
//!
//! Sources: i915_pciids.h, intel_sseu.c, intel_gt_clock_utils.c (Linux
//! v6.12, MIT) and Mesa 24.0's intel_device_info.c (MIT) for the L3 banks.
//! The fuse registers are in the PRMs' "Command Reference: Registers"
//! (FUSE2 0x9120, EU_DISABLE 0x9134 and after).

const std = @import("std");
const Info = @import("device.sig").Info;

pub const VENDOR = 0x8086;

pub const Family = enum { bdw, skl, kbl, cfl, cml, icl, tgl, rkl, adls, adlp, adln, rpls, rplp };

pub const Platform = struct {
    family: Family,
    /// 80, 90, 95, 110, 120.
    gen: u8,
    /// Graphics size class, 1 to 4 (GT1 to GT4).
    gt: u8,

    pub fn ver(p: Platform) u8 {
        return p.gen / 10;
    }
    pub fn name(p: Platform) []const u8 {
        return @tagName(p.family);
    }
    /// Kaby, Coffee and Comet Lake (Gen9.5).
    pub fn isGen95(p: Platform) bool {
        return p.gen == 95;
    }
};

/// Found but not driven: parts whose GPU does not share the processor's
/// last level cache (their memory rules are different), and later ones.
pub const Declined = enum { no_shared_cache, too_new, unknown };

pub const Lookup = union(enum) { known: Platform, declined: Declined };

const Row = struct { f: Family, gen: u8, gt: u8, ids: []const u16 };

const table = [_]Row{
    .{ .f = .bdw, .gen = 80, .gt = 1, .ids = &.{ 0x1606, 0x160b, 0x160e, 0x1602, 0x160a, 0x160d } },
    .{ .f = .bdw, .gen = 80, .gt = 2, .ids = &.{ 0x1616, 0x161b, 0x161e, 0x1612, 0x161a, 0x161d } },
    .{ .f = .bdw, .gen = 80, .gt = 3, .ids = &.{ 0x1626, 0x162b, 0x162e, 0x1622, 0x162a, 0x162d, 0x1636, 0x163b, 0x163e, 0x1632, 0x163a, 0x163d } },
    .{ .f = .skl, .gen = 90, .gt = 1, .ids = &.{ 0x1906, 0x1913, 0x190e, 0x1915, 0x1902, 0x190a, 0x190b, 0x1917 } },
    .{ .f = .skl, .gen = 90, .gt = 2, .ids = &.{ 0x1916, 0x1921, 0x191e, 0x1912, 0x191a, 0x191b, 0x191d } },
    .{ .f = .skl, .gen = 90, .gt = 3, .ids = &.{ 0x1923, 0x1926, 0x1927, 0x192a, 0x192b, 0x192d } },
    .{ .f = .skl, .gen = 90, .gt = 4, .ids = &.{ 0x1932, 0x193a, 0x193b, 0x193d } },
    .{ .f = .kbl, .gen = 95, .gt = 1, .ids = &.{ 0x5906, 0x5913, 0x590e, 0x5915, 0x5902, 0x5908, 0x590a, 0x590b } },
    .{ .f = .kbl, .gen = 95, .gt = 2, .ids = &.{ 0x5916, 0x5921, 0x591e, 0x5912, 0x5917, 0x591a, 0x591b, 0x591d, 0x591c, 0x87c0 } },
    .{ .f = .kbl, .gen = 95, .gt = 3, .ids = &.{ 0x5926, 0x5923, 0x5927 } },
    .{ .f = .kbl, .gen = 95, .gt = 4, .ids = &.{0x593b} },
    // (Whiskey and Amber Lake are Coffee Lake's GPU)
    .{ .f = .cfl, .gen = 95, .gt = 1, .ids = &.{ 0x3e90, 0x3e93, 0x3e99, 0x3e9c, 0x3ea1, 0x3ea4 } },
    .{ .f = .cfl, .gen = 95, .gt = 2, .ids = &.{ 0x3e91, 0x3e92, 0x3e96, 0x3e98, 0x3e9a, 0x3e94, 0x3e9b, 0x3ea9, 0x3ea0, 0x3ea3, 0x87ca } },
    .{ .f = .cfl, .gen = 95, .gt = 3, .ids = &.{ 0x3ea5, 0x3ea6, 0x3ea7, 0x3ea8, 0x3ea2 } },
    .{ .f = .cml, .gen = 95, .gt = 1, .ids = &.{ 0x9ba2, 0x9ba4, 0x9ba5, 0x9ba8, 0x9b21, 0x9baa, 0x9bac } },
    .{ .f = .cml, .gen = 95, .gt = 2, .ids = &.{ 0x9bc2, 0x9bc4, 0x9bc5, 0x9bc6, 0x9bc8, 0x9be6, 0x9bf6, 0x9b41, 0x9bca, 0x9bcc } },
    .{ .f = .icl, .gen = 110, .gt = 1, .ids = &.{ 0x8a54, 0x8a56, 0x8a57, 0x8a58, 0x8a59, 0x8a5a, 0x8a5b, 0x8a5c, 0x8a5d, 0x8a70, 0x8a71 } },
    .{ .f = .icl, .gen = 110, .gt = 2, .ids = &.{ 0x8a50, 0x8a51, 0x8a52, 0x8a53 } },
    .{ .f = .tgl, .gen = 120, .gt = 1, .ids = &.{ 0x9a60, 0x9a68, 0x9a70 } },
    .{ .f = .tgl, .gen = 120, .gt = 2, .ids = &.{ 0x9a40, 0x9a49, 0x9a59, 0x9a78, 0x9ac0, 0x9ac9, 0x9ad9, 0x9af8 } },
    .{ .f = .rkl, .gen = 120, .gt = 1, .ids = &.{ 0x4c80, 0x4c8a, 0x4c8b, 0x4c8c, 0x4c90, 0x4c9a } },
    .{ .f = .adls, .gen = 120, .gt = 1, .ids = &.{ 0x4680, 0x4682, 0x4688, 0x468a, 0x468b, 0x4690, 0x4692, 0x4693 } },
    .{ .f = .adlp, .gen = 120, .gt = 2, .ids = &.{ 0x46a0, 0x46a1, 0x46a2, 0x46a3, 0x46a6, 0x46a8, 0x46aa, 0x462a, 0x4626, 0x4628, 0x46b0, 0x46b1, 0x46b2, 0x46b3, 0x46c0, 0x46c1, 0x46c2, 0x46c3 } },
    .{ .f = .adln, .gen = 120, .gt = 1, .ids = &.{ 0x46d0, 0x46d1, 0x46d2, 0x46d3, 0x46d4 } },
    .{ .f = .rpls, .gen = 120, .gt = 1, .ids = &.{ 0xa780, 0xa781, 0xa782, 0xa783, 0xa788, 0xa789, 0xa78a, 0xa78b } },
    .{ .f = .rplp, .gen = 120, .gt = 2, .ids = &.{ 0xa720, 0xa7a0, 0xa7a8, 0xa7aa, 0xa7ab, 0xa721, 0xa7a1, 0xa7a9, 0xa7ac, 0xa7ad } },
};

/// Cherry Trail, Apollo Lake, Gemini Lake, Elkhart and Jasper Lake.
const without_llc = [_]u16{
    0x22b0, 0x22b1, 0x22b2, 0x22b3, 0x0a84, 0x1a84, 0x1a85, 0x5a84, 0x5a85, 0x3184, 0x3185,
    0x4541, 0x4551, 0x4555, 0x4557, 0x4570, 0x4571, 0x4e51, 0x4e55, 0x4e57, 0x4e61, 0x4e71,
};

/// The first byte of ids of later graphics: DG2, Meteor, Arrow and Lunar
/// Lake, Battlemage.
const later = [_]u8{ 0x56, 0x7d, 0x64, 0xe2, 0x49 };

pub fn lookup(pci_id: u16) Lookup {
    for (table) |r| {
        if (std.mem.indexOfScalar(u16, r.ids, pci_id) != null) return .{ .known = .{ .family = r.f, .gen = r.gen, .gt = r.gt } };
    }
    if (std.mem.indexOfScalar(u16, &without_llc, pci_id) != null) return .{ .declined = .no_shared_cache };
    if (std.mem.indexOfScalar(u8, &later, @intCast(pci_id >> 8)) != null) return .{ .declined = .too_new };
    return .{ .declined = .unknown };
}

pub const Topology = struct {
    slices: u8 = 0,
    subslices: u8 = 0,
    eus: u16 = 0,
    /// Enabled subslices of the first slice, a bit each.
    subslice_mask: u32 = 0,
    max_eus_per_subslice: u8 = 0,

    /// EUs of one subslice, rounded up (one may be fused off anywhere).
    pub fn eusPerSubslice(t: Topology) u8 {
        return if (t.subslices == 0) 0 else @intCast((t.eus + t.subslices - 1) / t.subslices);
    }
};

/// `read(offset)` is a register read with the GPU awake.
pub fn topology(p: Platform, ctx: anytype, comptime read: fn (@TypeOf(ctx), u32) u32) Topology {
    var t: Topology = .{};
    switch (p.ver()) {
        8, 9 => {
            const fuse2 = read(ctx, 0x9120);
            const slice_mask: u3 = @truncate(fuse2 >> 25);
            const most: u5 = if (p.ver() == 8) 3 else 4;
            const off = if (p.ver() == 8) (fuse2 >> 21) & 7 else (fuse2 >> 20) & 0xf;
            t.subslice_mask = ((@as(u32, 1) << most) - 1) & ~off;
            t.max_eus_per_subslice = 8;
            // Gen8 packs 24 bits a slice across three registers; Gen9 has a
            // register a slice.
            var disabled: [3]u32 = undefined;
            const d: [3]u32 = .{ read(ctx, 0x9134), read(ctx, 0x9138), read(ctx, 0x913c) };
            if (p.ver() == 8) {
                disabled = .{ d[0] & 0xff_ffff, (d[0] >> 24) | ((d[1] & 0xffff) << 8), (d[1] >> 16) | ((d[2] & 0xff) << 16) };
            } else disabled = d;
            for (0..3) |s| {
                if ((slice_mask >> @intCast(s)) & 1 == 0) continue;
                t.slices += 1;
                for (0..most) |ss| {
                    if ((t.subslice_mask >> @intCast(ss)) & 1 == 0) continue;
                    t.subslices += 1;
                    t.eus += 8 - @popCount(@as(u8, @truncate(disabled[s] >> @intCast(ss * 8))));
                }
            }
        },
        11 => {
            t.slices = 1;
            t.subslice_mask = ~read(ctx, 0x913c) & 0xff;
            t.subslices = @popCount(t.subslice_mask);
            t.max_eus_per_subslice = 8;
            t.eus = @as(u16, t.subslices) * (8 - @popCount(@as(u8, @truncate(read(ctx, 0x9134)))));
        },
        else => {
            // Dual subslices of 16 EUs; a fuse bit takes a pair of EUs away.
            t.slices = 1;
            t.subslice_mask = read(ctx, 0x913c) & 0x3f;
            t.subslices = @popCount(t.subslice_mask);
            t.max_eus_per_subslice = 16;
            t.eus = @as(u16, t.subslices) * 2 * (8 - @popCount(@as(u8, @truncate(read(ctx, 0x9134)))));
        },
    }
    return t;
}

/// Ticks a second of the render engine's timestamp.
pub fn timestampHz(p: Platform, ctx: anytype, comptime read: fn (@TypeOf(ctx), u32) u32) u64 {
    if (p.ver() == 8) return 12_500_000; // (one tick each 80 ns)
    const ctc = read(ctx, 0xa26c);
    if (ctc & 1 != 0) { // divide logic: TIMESTAMP_OVERRIDE
        const o = read(ctx, 0x44074);
        return @as(u64, (o & 0x3ff) + 1) * 1_000_000 + 1_000_000 / (((o >> 12) & 0xf) + 1);
    }
    if (p.ver() == 9) return @as(u64, 24_000_000) >> @intCast(3 - ((ctc >> 1) & 3));
    const c = read(ctx, 0xd00);
    const crystal: u64 = switch ((c >> 3) & 7) {
        0 => 24_000_000,
        1 => 19_200_000,
        2 => 38_400_000,
        3 => 25_000_000,
        else => return 0,
    };
    return crystal >> @intCast(3 - ((c >> 1) & 3));
}

/// L3 cache: banks by size class, 96 ways of 2 KB each on Gen8 and Gen9,
/// 96 of 4 KB on Gen11, 120 of 4 KB on Gen12.
pub fn l3Bytes(p: Platform) u32 {
    const kb: u32 = switch (p.ver()) {
        8, 9 => @as(u32, switch (p.gt) {
            1 => 2,
            2 => 4,
            3 => 8,
            else => 12,
        }) * 192,
        11 => @as(u32, if (p.gt == 1) 6 else 8) * 384,
        else => @as(u32, if (p.gt == 1) 4 else 8) * 480,
    };
    return kb * 1024;
}

pub fn info(p: Platform, pci_id: u16, stepping: u8, t: Topology, hz: u64) Info {
    var i: Info = .{
        .pci_id = pci_id,
        .stepping = stepping,
        .gen = p.gen,
        .slices = t.slices,
        .subslices = t.subslices,
        .eus = t.eus,
        .threads_per_eu = 7,
        .slm_in_l3 = @intFromBool(p.ver() < 11),
        .timestamp_hz = hz,
        .max_threads = @as(u32, t.eus) * 7,
        .max_group_threads = @min(64, @as(u32, t.eusPerSubslice()) * 7),
        .l3_bytes = l3Bytes(p),
        .slm_bytes = 65536,
        // Gen8 has no table: the field is the setting itself, write back in
        // L3 and the last level cache, or uncached (MEMORY_OBJECT_CONTROL_STATE).
        .mocs_wb = if (p.ver() == 8) 0x78 else 2 << 1,
        .mocs_uc = if (p.ver() == 8) 0x20 else if (p.ver() == 9) 0 else 3 << 1,
    };
    const n = p.name();
    @memcpy(i.platform[0..n.len], n);
    return i;
}
