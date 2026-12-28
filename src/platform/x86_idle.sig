//! How deeply an idle x86 core can wait, and what tells that it did: pure
//! rules over CPUID and the residency counters, for a kernel's idle loop.
//!
//! HLT reaches C1. Deeper states are asked for with MONITOR/MWAIT and a hint
//! whose high half is the state (Intel SDM, MWAIT; CPUID leaf 5 says which
//! exist). Only for Intel client CPUs whose deep states are known to keep the
//! timer and the time-stamp counter running (Skylake-U to Raptor Lake); any
//! other CPU, and every virtual machine, keeps HLT.
const std = @import("std");

pub const Cpu = struct {
    vendor: [12]u8 = @splat(0),
    max_leaf: u32 = 0,
    /// CPUID.01H's EAX and ECX.
    signature: u32 = 0,
    features: u32 = 0,
    /// CPUID.05H's ECX and EDX.
    mwait_extensions: u32 = 0,
    mwait_states: u32 = 0,
    /// CPUID.06H's EAX.
    power: u32 = 0,
    /// CPUID.80000007H's EDX.
    advanced_power: u32 = 0,

    pub fn model(c: Cpu) u32 {
        return ((c.signature >> 4) & 0xf) | ((c.signature >> 12) & 0xf0);
    }

    /// An Intel client CPU this knows, on the bare machine.
    fn known(c: Cpu) bool {
        if (!std.mem.eql(u8, &c.vendor, "GenuineIntel") or (c.signature >> 8) & 0xf != 6) return false;
        if (c.features & (1 << 31) != 0) return false; // (a virtual machine)
        return switch (c.model()) {
            0x4E, 0x8E, 0x9E, 0xA5, 0xA6 => true, // Skylake-U, Kaby to Comet Lake
            0x7E, 0x8C, 0x8D => true, // Ice Lake-U, Tiger Lake
            0x97, 0x9A, 0xB7, 0xBA, 0xBF => true, // Alder and Raptor Lake
            else => false,
        };
    }
};

/// MWAIT's hint for the deepest state, or null: wait with HLT.
pub fn deepest(c: Cpu) ?u32 {
    if (!c.known() or c.max_leaf < 6) return null;
    if (c.features & (1 << 3) == 0 or c.mwait_extensions & 1 == 0) return null;
    // The local APIC's timer and the time-stamp counter run on in it.
    if (c.power & (1 << 2) == 0 or c.advanced_power & (1 << 8) == 0) return null;
    var state: u5 = 7;
    while (state >= 2) : (state -= 1) {
        // (hint 0x00 is C1; the first sub-state, which always exists)
        if ((c.mwait_states >> (state * 4)) & 0xf != 0) return (@as(u32, state) - 1) << 4;
    }
    return null;
}

/// The model-specific registers that count the time spent in deep states, in
/// time-stamp ticks. Core ones are the calling core's.
pub const Counters = struct {
    pub const core = [_]u32{ 0x3FD, 0x3FE }; // C6, C7 and deeper
    pub const package = [_]u32{ 0x60D, 0x3F8, 0x3F9, 0x3FA, 0x630, 0x631, 0x632 }; // C2 C3 C6 C7 C8 C9 C10
    pub const package_states = [_]u8{ 2, 3, 6, 7, 8, 9, 10 };
};

/// Whether those registers exist (reading one that does not faults).
pub fn countable(c: Cpu) bool {
    return switch (c.model()) {
        // (Skylake-U's list upstream stops at package C7; Alder Lake's and
        // later have no package C7 and C9)
        0x8E, 0x9E, 0xA5, 0xA6, 0x7E, 0x8C, 0x8D => c.known(),
        else => false,
    };
}

/// `part` of `whole`, in percent.
pub fn percent(part: u64, whole: u64) u32 {
    if (whole == 0) return 0;
    return @intCast(@min(100, @as(u128, part) * 100 / whole));
}

// ── Tests: CPUID as real CPUs answer it (InstLatx64's published dumps) ──────

const tiger_lake = Cpu{
    .vendor = "GenuineIntel".*,
    .max_leaf = 0x1b,
    .signature = 0x000806C1,
    .features = 0x7FFAFBBF,
    .mwait_extensions = 3,
    .mwait_states = 0x11121020,
    .power = 0x0017EFF7,
    .advanced_power = 0x100,
};

test "Tiger Lake waits in C10, and counts it" {
    try std.testing.expectEqual(@as(u32, 0x8C), tiger_lake.model());
    try std.testing.expectEqual(@as(?u32, 0x60), deepest(tiger_lake));
    try std.testing.expect(countable(tiger_lake));
}

test "Alder Lake waits in C10; its counters are not all there" {
    var c = tiger_lake;
    c.signature = 0x00090672;
    c.mwait_states = 0x10102020;
    try std.testing.expectEqual(@as(?u32, 0x60), deepest(c));
    try std.testing.expect(!countable(c));
}

test "a state missing from CPUID is not asked for" {
    var c = tiger_lake;
    c.mwait_states = 0x00001020;
    try std.testing.expectEqual(@as(?u32, 0x20), deepest(c));
    c.mwait_states = 0x00000020; // C1 alone: HLT does that
    try std.testing.expectEqual(@as(?u32, null), deepest(c));
}

test "HLT for virtual machines, other CPUs and missing guarantees" {
    const T = struct {
        fn hlt(c: Cpu) !void {
            try std.testing.expectEqual(@as(?u32, null), deepest(c));
        }
    };
    var c = tiger_lake;
    c.features |= 1 << 31;
    try T.hlt(c);
    try std.testing.expect(!countable(c));
    c = tiger_lake;
    c.features &= ~@as(u32, 1 << 3); // no MONITOR (as hypervisors say)
    try T.hlt(c);
    c = tiger_lake;
    c.mwait_extensions = 0;
    try T.hlt(c);
    c = tiger_lake;
    c.power &= ~@as(u32, 1 << 2); // the timer stops in deep states
    try T.hlt(c);
    c = tiger_lake;
    c.advanced_power = 0; // the time-stamp counter does
    try T.hlt(c);
    c = tiger_lake;
    c.vendor = "AuthenticAMD".*;
    try T.hlt(c);
    c = tiger_lake;
    c.signature = 0x000006FD; // a Core 2
    try T.hlt(c);
    c = tiger_lake;
    c.max_leaf = 4;
    try T.hlt(c);
}

test "percent" {
    try std.testing.expectEqual(@as(u32, 0), percent(5, 0));
    try std.testing.expectEqual(@as(u32, 97), percent(97, 100));
    try std.testing.expectEqual(@as(u32, 100), percent(std.math.maxInt(u64), 3));
}
