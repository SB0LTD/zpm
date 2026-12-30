//! Registers of the Gen8 to Gen12 GT and the fields the driver uses.
//!
//! Sources: Intel's PRMs ("Command Reference: Registers", Broadwell,
//! Skylake, Ice Lake, Tiger Lake) and i915's intel_gt_regs.h,
//! intel_engine_regs.h and i915_reg.h (Linux v6.12, MIT). "Masked"
//! registers take the bits to change in the upper half of the word.

pub fn maskedOn(bits: u32) u32 {
    return (bits << 16) | bits;
}
pub fn maskedOff(bits: u32) u32 {
    return bits << 16;
}
/// Sets the masked field `mask` to `value`.
pub fn maskedField(mask: u32, value: u32) u32 {
    return (mask << 16) | value;
}

/// The GGTT's entries in the register BAR (16 MiB, the second half).
pub const GTT_AT = 0x80_0000;
/// PCI configuration, GMCH graphics control: bits 7:6 the GGTT's size.
pub const PCI_GGC = 0x50;

pub const RCS = 0x2000;
pub const BCS = 0x2_2000;

/// Offsets from an engine's base.
pub const ring = struct {
    pub const TAIL = 0x30;
    pub const HEAD = 0x34;
    pub const START = 0x38;
    pub const CTL = 0x3c;
    pub const PSMI_CTL = 0x50;
    pub const IPEIR = 0x64;
    pub const IPEHR = 0x68;
    pub const INSTDONE = 0x6c;
    pub const ACTHD = 0x74;
    pub const HWS_PGA = 0x80;
    pub const HWSTAM = 0x98;
    pub const MI_MODE = 0x9c; // masked
    pub const IMR = 0xa8;
    pub const EIR = 0xb0;
    pub const EMR = 0xb4;
    pub const RESET_CTL = 0xd0; // masked
    pub const BLIT_CCTL = 0x204;
    pub const ELSP = 0x230;
    pub const EXECLIST_STATUS = 0x234;
    pub const CONTEXT_CONTROL = 0x244;
    pub const MODE = 0x29c; // masked
    pub const TIMESTAMP = 0x358;
    pub const CONTEXT_STATUS_PTR = 0x3a0;
    pub const EXECLIST_SQ = 0x510;
    pub const EXECLIST_CONTROL = 0x550;
};

pub const MI_MODE_STOP_RING: u32 = 1 << 8;
pub const MI_MODE_IDLE: u32 = 1 << 9;
pub const MODE_RUN_LIST_ENABLE: u32 = 1 << 15; // Gen8 to Gen10
pub const MODE_DISABLE_LEGACY: u32 = 1 << 3; // Gen11 and Gen12
pub const RESET_REQUEST: u32 = 1 << 0;
pub const RESET_READY: u32 = 1 << 1;
pub const RESET_CAT_ERROR: u32 = 1 << 2;

/// EXECLIST_STATUS, low word. Gen8/9: either execlist valid (4:3), queue
/// full (2), an element active (15:14). Gen11+: bit 0, nothing to run.
pub fn execlistsIdle(ver: u8, status: u32) bool {
    return if (ver >= 11) status & 1 != 0 else status & ((3 << 14) | (7 << 2)) == 0;
}

pub const GDRST = 0x941c;
/// Reset domains: render, blitter.
pub fn resetDomain(ver: u8, base: u32) u32 {
    return if (base == RCS) 1 << 1 else if (ver >= 11) 1 << 2 else 1 << 3;
}

pub const GFX_FLSH_CNTL = 0x10_1008;
pub const GAM_ECOCHK = 0x4090;
pub const FAULT_GEN8 = 0x4094;
pub const FAULT_GEN12 = 0xcec4;
pub const FAULT_DATA0_GEN8 = 0x4b10;
pub const FAULT_DATA0_GEN12 = 0xceb8;

pub const PAT_GEN8 = 0x40e0; // 8 bytes, or a register an entry on Gen11
pub const PAT_GEN12 = 0x4800;
pub const MOCS_RCS_GEN9 = 0xc800;
pub const MOCS_BCS_GEN9 = 0xcc00;
pub const MOCS_GLOBAL_GEN12 = 0x4000;
pub const LNCFCMOCS = 0xb020;

/// What keeps the GT awake: a request register a domain, masked, a bit for
/// each user; the answer has the same bits.
pub const Forcewake = struct { set: u32, ack: u32 };
pub const FORCEWAKE_GT: Forcewake = .{ .set = 0xa188, .ack = 0x13_0044 };
pub const FORCEWAKE_RENDER: Forcewake = .{ .set = 0xa278, .ack = 0xd84 };
/// The bit drivers use, and the spare one (WaRsForcewakeAddDelayForAck).
pub const FORCEWAKE_KERNEL: u32 = 1 << 0;
pub const FORCEWAKE_FALLBACK: u32 = 1 << 15;
/// Gen8: the threads are awake when these bits are clear.
pub const GT_THREAD_STATUS = 0x13_805c;

pub const RPNSWREQ = 0xa008;
pub const RP_INTERRUPT_LIMITS = 0xa014;
pub const RPSTAT = 0xa01c;
pub const RPSTAT_GEN12 = 0x13_81b4;
pub const RP_CONTROL = 0xa024;
pub const RP_STATE_CAP = 0x14_5998;

/// The first pipe's primary plane; the others follow each 0x1000 (pipe),
/// 0x100 (plane, Gen9 and later).
pub const PLANE_CTL = 0x7_0180;
pub const PLANE_STRIDE = 0x7_0188;
pub const PLANE_SIZE = 0x7_0190;
pub const PLANE_SURF = 0x7_019c;
pub const CURSOR_CTL = 0x7_0080;
pub const CURSOR_BASE = 0x7_0084;
pub const FBC_CTL = 0x4_3208;
