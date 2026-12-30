//! Settings Intel asks drivers to make before work runs: the ones that
//! matter for compute batches and copies. What only touches drawing,
//! samplers, tessellation or the display is left out.
//!
//! Source of every name, register and bit: i915's intel_workarounds.c and
//! intel_clock_gating.c (Linux v6.12, MIT), which name the PRM/BSpec
//! entries; the PRMs' "Workarounds" volumes have most of them too.

const ids = @import("ids.sig");
const regs = @import("regs.sig");

pub const Setting = struct {
    reg: u32,
    /// `set` keeps the rest of the register, `write` does not, `masked`
    /// carries its own mask (regs.masked*).
    how: enum { set, write, masked } = .set,
    clear: u32 = 0,
    value: u32,
};

fn on(reg: u32, bits: u32) Setting {
    return .{ .reg = reg, .how = .masked, .value = regs.maskedOn(bits) };
}
fn off(reg: u32, bits: u32) Setting {
    return .{ .reg = reg, .how = .masked, .value = regs.maskedOff(bits) };
}
fn or_(reg: u32, bits: u32) Setting {
    return .{ .reg = reg, .value = bits };
}

const L3SQCREG4 = 0xb118;
const CS_CHICKEN1 = 0x2580;
const PREEMPT_MASK: u32 = 3 << 1;

const gt8 = [_]Setting{
    or_(regs.GAM_ECOCHK, 1 << 6), // WaSwitchSolVfFArbitrationPriority:bdw
    or_(0x9430, 1 << 14), // WaDisableSDEUnitClockGating:bdw
    or_(0x9400, 1 << 16), // WaDisableDopClockGating:bdw (the EU's part)
    on(regs.RCS + regs.ring.PSMI_CTL, 1 << 12), // no idle message while a semaphore waits
};
const gt9 = [_]Setting{
    or_(regs.GAM_ECOCHK, 1 << 25), // WaDisableHDCInvalidation:skl,kbl,cfl
    or_(0x940c, 1 << 14), // WaDisableGafsUnitClkGating:skl,kbl,cfl
    or_(0xb004, 1 << 7), // WaEnableGapsTsvCreditFix:skl,kbl,cfl
    on(0x20d4, 1 << 2), // WaContextSwitchWithConcurrentTLBInvalidate:skl,kbl,cfl
    .{ .reg = 0xb11c, .clear = 1 << 8, .value = 1 << 2 }, // WaEnableLbsSlaRetryTimerDecrement; no L3 atomics
    .{ .reg = L3SQCREG4, .clear = 1 << 22, .value = 1 << 21 }, // WaOCLCoherentLineFlush; no L3 atomics
    .{ .reg = 0xb008, .clear = 1 << 0, .value = 0 }, // atomics in L3 can hang for good
    on(0x20e0, 1 << 14), // preemption is set a context at a time (CS_CHICKEN1)
};
const gt9_skl_kbl = [_]Setting{
    or_(regs.GAM_ECOCHK, 1 << 8), // WaDisableKillLogic:skl,kbl
};
const gt9_skl = [_]Setting{
    .{ .reg = 0x9424, .clear = 1 << 0, .value = 0 }, // WaDisableDopClockGating:skl
};
const gt11 = [_]Setting{
    .{ .reg = 0x4b80, .clear = (3 << 12) | 0xf, .value = (1 << 12) | 1 }, // WaModifyGamTlbPartitioning:icl
    or_(0x4080, 1 << 7), // Wa_220166154:icl
    or_(0x4ab8, 1 << 31), // Wa_1406463099:icl
    or_(0x9524, 1 << 16), // Wa_1406680159:icl
    or_(0x94d4, (1 << 16) | (1 << 17)), // Wa_1607087056:icl
    .{ .reg = 0xb004, .clear = 0x7f, .value = (0x3f << 22) | 1 }, // Wa_1405543622, Wa_1604223664:icl
    .{ .reg = 0xb404, .clear = 0x7f << 5, .value = 1 << 5 }, // Wa_1604223664:icl
    or_(L3SQCREG4, 1 << 6), // Wa_1405733216:icl
    .{ .reg = 0xb140, .clear = 1 << 19, .value = 0 }, // Wa_1409178092:icl
    on(0x20ec, 1 << 1), // Wa_22010271021
    on(0x20e0, 1 << 14),
};
const gt12 = [_]Setting{
    or_(0x9550, 1 << 9), // Wa_14011059788:tgl,rkl,adl
    .{ .reg = 0x9424, .clear = 1 << 1, .value = 0 }, // Wa_14015795083 (some firmware locks it)
    on(0x20ec, 1 << 1), // Wa_1606700617, Wa_22010271021, Wa_14010826681
    on(0xe4f4, (1 << 14) | (1 << 8)), // Wa_1606931601, Wa_1409804808
    on(0xe48c, 1 << 9), // Wa_14010229206
    on(0x20e0, 1 << 14),
};
const gt12_psmi = [_]Setting{
    on(regs.RCS + regs.ring.PSMI_CTL, (1 << 7) | (1 << 12)), // Wa_1607297627:tgl,rkl,adl-p
};

/// Registers of the GT and the render engine: written from the processor,
/// again after a reset. Two lists, the second may be empty.
pub fn gt(p: ids.Platform) [2][]const Setting {
    return switch (p.ver()) {
        8 => .{ &gt8, &.{} },
        9 => .{ &gt9, switch (p.family) {
            .skl => &(gt9_skl_kbl ++ gt9_skl),
            .kbl => &gt9_skl_kbl,
            else => &.{},
        } },
        11 => .{ &gt11, &.{} },
        else => .{ &gt12, switch (p.family) {
            .tgl, .rkl, .adlp, .adln, .rplp => &gt12_psmi,
            else => &.{},
        } },
    };
}

/// Registers that belong to a render context: loaded by its first request.
/// The last one is the L3 split, which has to follow a full flush.
pub fn context(p: ids.Platform) []const [2]u32 {
    const S = struct {
        const m = regs.maskedOn;
        const hdc8: u32 = (1 << 11) | (1 << 4) | (1 << 5);
        const c8 = [_][2]u32{
            .{ 0x20c0, m(1 << 7) }, // stores to memory stay in order
            .{ 0xe4f0, m((1 << 8) | (1 << 5)) }, // WaDisablePartialInstShootdown, WaDisableThreadStallDopClockGating
            .{ 0xe4f4, m(1 << 0) }, // WaDisableDopClockGating
            // WaHdcDisableFetchWhenMasked, WaForceEnableNonCoherent,
            // WaForceContextSaveRestoreNonCoherent
            .{ 0x7300, m(hdc8) },
            .{ 0x7034, l3(8) },
        };
        const c8gt3 = c8[0..3].* ++ [_][2]u32{
            .{ 0x7300, m(hdc8 | (1 << 14)) }, // (and WaDisableFenceDestinationToSLM on GT3)
            c8[4],
        };
        const c9 = [_][2]u32{
            .{ 0xe4f0, m((1 << 15) | (1 << 8)) }, // WaClearFlowControlGpgpuContextSave, WaDisablePartialInstShootdown
            .{ 0xe194, m(1 << 2) }, // WaEnableSamplerGPGPUPreemptionSupport
            .{ 0xe188, regs.maskedOff(1 << 3) }, // WaCcsTlbPrefetchDisable
            .{ 0x7300, m((1 << 5) | (1 << 15) | (1 << 4)) }, // WaForceContextSaveRestoreNonCoherent, WaForceEnableNonCoherent
            .{ CS_CHICKEN1, regs.maskedField(PREEMPT_MASK, 1 << 2) }, // WaDisableGPGPUMidCmdPreemption
            .{ 0x7034, l3(9) },
        };
        const c11 = [_][2]u32{
            .{ 0xe5f4, m(1 << 4) }, // WaForceEnableNonCoherent:icl
            .{ CS_CHICKEN1, regs.maskedField(PREEMPT_MASK, 1 << 1) }, // WaDisableGPGPUMidThreadPreemption:icl
            .{ 0xe18c, m(1 << 5) }, // messages without a header in preemptible contexts
            .{ 0xe48c, m(1 << 7) }, // Wa_1406306137:icl
            .{ 0x7034, l3(11) }, // with Wa_1406697149's bit
        };
        const c12 = [_][2]u32{
            .{ CS_CHICKEN1, regs.maskedField(PREEMPT_MASK, 1 << 1) }, // WaDisableGPGPUMidThreadPreemption:gen12
            .{ 0xb134, l3(12) },
        };
    };
    return switch (p.ver()) {
        8 => if (p.gt == 3) &S.c8gt3 else &S.c8,
        9 => &S.c9,
        11 => &S.c11,
        else => &S.c12,
    };
}

/// How the L3's ways are shared out: Mesa's validated tables
/// (intel_l3_config.c, MIT): shared memory and 16 for the URB, 48 for all
/// else on Gen8/9; 32 and 64 on Gen11; 32 and 88 on Gen12.
pub fn l3(ver: u8) u32 {
    return switch (ver) {
        8, 9 => (48 << 25) | (16 << 1) | 1,
        11 => (64 << 25) | (32 << 1) | (1 << 9) | (1 << 10),
        else => (88 << 25) | (32 << 1),
    };
}
