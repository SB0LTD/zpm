//! @zpm/gpu kir_sm120 — KIR kernels compiled for NVIDIA's sm_120 (Blackwell
//! GeForce: the RTX 50 series, the Legion 5's RTX 5070 Laptop GPU).
//!
//! `compile` takes a finished kir.Kernel and gives a device.Binary: the
//! code words a QMD points at (zpm's src/nvidia/sm120_asm: the control
//! fields worked out by NAK's latency model, sm120_sched), the registers a
//! thread needs and what a launch needs. It is the twin of kir_ir3; the
//! device side is nvidia_device.sig.
//!
//! # How a kernel is compiled
//!
//! 1. **Expansion.** fdiv and fsqrt become kir.expandDiv's and expandSqrt's
//!    KIR (Markstein's corrections: sm_120's FFMA is fused), into the
//!    Work's own copy of the kernel.
//! 2. **Analysis**, over the structured KIR:
//!    - each register's reads and writes;
//!    - which values are warp-uniform: params, group ids, immediates, and
//!      what is computed from them outside divergent control flow. An `if`
//!      on a uniform predicate, or a loop whose every exit is uniform,
//!      needs no convergence barrier;
//!    - folds: and/or/xor/not trees of up to three leaves (one of them an
//!      immediate) become one LOP3; a shift left added to a value becomes
//!      LEA; and of an icmp/fcmp result with a predicate becomes the
//!      compare's own accumulator; fneg and fabs become source modifiers
//!      of the float ops that read them; a half's cvt reads the half where
//!      it is (.H1_H1 for a shift right by 16).
//! 3. **Selection** into machine instructions over virtual registers
//!    (`MI`): one or a few sm_120 instructions a KIR op, the binding bases
//!    loaded once (LDC.64 from the parameter block in constant buffer 0 at
//!    0x380, as CUDA has it), global addresses made once per straight-line
//!    run (IMAD.WIDE.U32 base + offset, the offset's scale folded in), the
//!    memory descriptor in UR4 (LDCU.64 c[0x0][0x358]).
//! 4. **Control flow.** if/else/endif and loop/endloop become branches.
//!    A divergent region gets BSSY.RECONVERGENT/BSYNC.RECONVERGENT on a
//!    convergence barrier of its nesting depth (B0..B15), except one that
//!    a brk or cont leaves (its lanes would never reach the BSYNC). A small
//!    `if` (a few ALU or memory ops, no control flow or collectives) is
//!    predicated instead of branched (@P on each instruction, as ptxas
//!    does); a short then-branch before a long else is predicated and the
//!    else branched around. A loop whose last op is `brk` branches back on
//!    the negated predicate (one branch an iteration).
//! 5. **Register allocation:** linear scan over live intervals in program
//!    order, extended over a whole loop for a value live across its back
//!    edge. Vectors (64- and 128-bit loads and stores) get aligned runs of
//!    2 or 4 registers, addresses aligned pairs. Predicates get P0..P5;
//!    when more are live, the rest live in general registers (0 or 1) and
//!    are moved through scratch predicates (P6 down) where an instruction
//!    reads or writes one: P5 and P6 at first, and as many more (P3..P6
//!    at most) as the instruction reading the most of them needs (a
//!    PLOP3's three and a guard), taken from the allocation.
//! 6. **Dead code** (results nothing reads, after the folds) is dropped,
//!    and the text goes to sm120_asm.
//!
//! # Exactness
//!
//! fadd, fsub, fmul, ffma (FFMA: fused) and fmad (fused too: Caps.mad is
//! .fused on sm_120) are IEEE binary32, round to nearest even; with
//! Caps.denormals == .flush every float op carries .FTZ. fmin/fmax are
//! FMNMX (IEEE minNum/maxNum, -0 below +0). ffloor .. frne are FRND.
//! cvt to an integer is F2I...NTZ (saturating, NaN to 0), from one I2FP or I2F
//! with the rounding; f32 to f16 F2FP (nearest even) or F2F (directed),
//! f16 to f32 HADD2.F32 (exact). The approximate ops are MUFU (sin and cos
//! of the angle times 1/2pi, as ptxas does).
//!
//! # Other SM generations
//!
//! Selection reads `Gen`, what a generation has; the lowering above it is
//! the same for every SM from Volta on (one 128-bit format, the control
//! fields in 105..125, BSSY/BSYNC, SHFL, IDP.4A, the uniform datapath from
//! sm_75). sm_120 and sm_75 (Turing: the RTX 20 series) have encoders in
//! zpm (src/nvidia/sm120.sig, by shader model). A generation joins as: its
//! encoder (NAK's sm70_encode.rs documents each field by `e.sm`), its
//! latency tables for sm120_sched, a Gen, and its constant buffer 0 (QMD
//! and cbuf0 in nvidia_device). What differs:
//!
//! For sm_75, selection is the same and `emit` respells what Turing has
//! another form for, with only forms NAK emits for it: IADD3 for the
//! two-source add, IMNMX, plain BSSY and BSYNC, BAR.SYNC, F2F for a half's
//! rounding to nearest, global addresses without a descriptor (and so no
//! descriptor loaded), ptxas's .SYS scope on global loads and stores. A
//! collective (a shuffle, vote or ballot) in divergent control flow stands
//! where it is, as NAK compiles Vulkan's subgroup operations (from_nir.rs:
//! OpVote and OpShfl pushed with nothing before them; NVK passes the
//! conformance tests on Turing so): the convergence barriers of structured
//! flow keep a region's lanes together, and the collective is among them.
//! sm_120 adds ptxas's WARPSYNC on the active mask first; sm_75 does not,
//! because NAK never emits one and its encoder's has the mask register in
//! bits 32..39 where ptxas's sm_120 word (sm120.sig's) has it in 24..31.
//! Constant buffer 0 keeps Galaxy's
//! layout on both (parameters from 0x380: it is this compiler's own
//! convention, not CUDA's for the chip). Nothing sm_75 has run on a card.
//!
//! (read off ptxas 13.4's output for sm_75, 80, 89, 90 and 120, and NAK)
//!
//! - sm_100/120: two-source IADD and IADD.64 (sm_90: VIADD; before:
//!   IADD3 a, b, RZ), LDCU (else ULDC.64), a branch's offset split over
//!   16..23 and 34..81, the atomics' 64-bit address bit at 63; sm_120 sets
//!   no yield or reuse bits.
//! - sm_90 and later: desc[UR][R.64] addresses, VIMNMX (VIADDMNMX; before:
//!   IMNMX), the CGA shared window with its reserved 1 KiB
//!   (Gen.shared_base 0 before).
//! - sm_89 and later: I2FP (else I2F).
//! - sm_75 to sm_89: ALU ops read c[bank][offset] directly (sm_120 loads
//!   constants with LDC/LDCU), addresses are plain [R.64] (sm_80/89 load
//!   the implicit descriptor, ULDC.64 c[0x0][0x118]), sm_75 has
//!   BAR.SYNC without DEFER_BLOCKING and LDG.E.SYS.
//! - Constant buffer 0: parameters from 0x160 (sm_75..89), 0x210 (sm_90),
//!   0x380 (sm_100/120); the stack top at 0x28 (to sm_90), 0x37c; the
//!   descriptor at 0x118, 0x208, 0x358. QMD v02_02 (Volta, Turing),
//!   v03_00 (Ampere, Ada), v04_00 (Hopper), v05_00 (Blackwell).
//!
//! Allocation-free: the State comes from the caller's device.Work
//! (WORK_BYTES: 13.6 MiB, inside the 16 MiB Galaxy's gfx_render gives: kernels
//! of up to 16384 KIR instructions after the expansions, as WebRender's
//! largest need about 8800), the code goes to the caller's bytes.

const std = @import("std");
const kir = @import("kir.sig");
const device = @import("device.sig");
const nvidia = @import("nvidia");
const sm120_asm = nvidia.sm120_asm;

/// KIR instructions after expansion, and virtual registers (KIR's and the
/// backend's own).
pub const MAX_INSTS = 16384;
/// Why the last compile was TooBig (which limit), for the caller to say.
pub var too_big_why: []const u8 = "";
fn tooBig(why: []const u8) error{TooBig} {
    too_big_why = why;
    return error.TooBig;
}
/// The programs refused for their size (more than MAX_INSTS or MAX_VREGS),
/// for the caller to say how far past the limits they go: how many, the
/// largest (its instructions, values and name), and how many by size
/// (up to 2x, up to 4x, past 4x the limit in instructions or values).
pub const TooBigSizes = struct {
    n: u32 = 0,
    insts: u32 = 0,
    values: u32 = 0,
    name: [48]u8 = @splat(0),
    by_size: [3]u32 = @splat(0),
};
pub var too_big_sizes: TooBigSizes = .{};
fn noteSize(k: *const kir.Kernel) void {
    const t = &too_big_sizes;
    t.n += 1;
    const over: usize = @max((k.n + MAX_INSTS - 1) / MAX_INSTS, (k.nv + MAX_VREGS - 1) / MAX_VREGS);
    t.by_size[if (over <= 2) 0 else if (over <= 4) 1 else 2] += 1;
    if (k.n + k.nv > @as(usize, t.insts) + t.values) {
        t.insts = @intCast(k.n);
        t.values = @intCast(k.nv);
        t.name = @splat(0);
        const m = @min(k.name.len, t.name.len);
        @memcpy(t.name[0..m], k.name[0..m]);
    }
}
pub const MAX_VREGS = 16384;
/// Machine instructions and labels before the text.
pub const MAX_MI = 20480;
pub const MAX_LOOPS = 256;
pub const MAX_DEPTH = 32;
pub const TEXT_BYTES = 1536 * 1024;
/// The highest general register handed out: sm120_asm counts the highest
/// plus 3, and a QMD takes up to 255.
pub const MAX_GPR: u8 = 252;
/// Predicates allocated (P6 is the scratch for those in registers).
const PREDS: u8 = 6;
const SCRATCH_P: u8 = 6;
/// Predicates allocated at least when some live in registers: P3..P6 are
/// then scratch, enough for a PLOP3's three and a guard.
const MIN_PREDS: u8 = 3;

pub const Error = kir.Error || sm120_asm.Error || error{
    /// A KIR form this backend does not compile (see the op's lowering).
    Unsupported,
    /// Too many machine instructions, labels, loops or nesting levels.
    TooBig,
    /// The output buffer is too small for the code.
    BufferTooSmall,
};

// ── Generations ─────────────────────────────────────────────────────────────

/// What an SM generation's instruction set has, as selection uses it.
pub const Gen = struct {
    sm: u32,
    /// IADD with two sources (else IADD3 a, b, RZ).
    iadd2: bool,
    /// VIMNMX (else IMNMX).
    vimnmx: bool,
    /// I2FP.F32.S32/U32 (else I2F).
    i2fp: bool,
    /// The memory descriptor through LDCU.64 (else ULDC.64).
    ldcu: bool,
    /// Warp size.
    warp: u32 = 32,
    /// Shared memory reserved before a kernel's own (sm_90 and later: 1 KiB).
    shared_base: u32,
    /// Global addresses go through a memory descriptor, desc[UR4][R.64]
    /// (sm_90 and later; else plain [R.64], and none is loaded).
    desc: bool = true,
    /// F2FP for a half rounded to nearest (sm_80 and later; else F2F).
    f2fp: bool = true,
    /// BSSY and BSYNC carry .RECONVERGENT, BAR.SYNC .DEFER_BLOCKING, and a
    /// collective in divergent flow is made safe with WARPSYNC (ptxas's
    /// forms on sm_120; NAK's for Turing have none of the three).
    ptxas_sync: bool = true,
    /// Global loads and stores name the system scope, .SYS (ptxas's on
    /// sm_75, where the scope is a field of its own).
    global_sys: bool = false,
    /// IMAD.HI for a product's high word (ptxas's on sm_120; NAK has no
    /// such form: the wide product's high register instead).
    imad_hi: bool = true,

    /// The shader model's name in zpm's encoder.
    pub fn smOf(g: Gen) nvidia.sm120.Sm {
        return if (g.sm == 75) .sm_75 else .sm_120;
    }
};

pub const SM120 = Gen{ .sm = 120, .iadd2 = true, .vimnmx = true, .i2fp = true, .ldcu = true, .shared_base = 0x400 };
/// Turing (the RTX 20 series; TU102 is the RTX 2080 Ti).
pub const SM75 = Gen{ .sm = 75, .iadd2 = false, .vimnmx = false, .i2fp = false, .ldcu = false, .shared_base = 0, .desc = false, .f2fp = false, .ptxas_sync = false, .global_sys = true, .imad_hi = false };

/// The generations the backend selects and assembles for.
pub fn genOf(t: device.Target) ?Gen {
    return switch (t) {
        .sm_120 => SM120,
        .sm_75 => SM75,
        else => null,
    };
}

// ── Machine instructions ────────────────────────────────────────────────────

const NOV: u16 = 0xffff;

/// A unit's register file: general, predicate, or uniform (a constant the
/// warp holds once: uniformConsts).
const Cls = enum(u8) { none, r, p, u };

/// The uniform registers uniformConsts' units get (UR4 and UR5 hold the
/// memory descriptor; UR63 is URZ).
const UR_FIRST: u8 = 6;
const UR_LAST: u8 = 62;

/// A machine operand.
const Opd = union(enum) {
    none,
    /// A general register (a virtual one): its sign bits, its half (.H0_H0
    /// 1, .H1_H1 2).
    reg: struct { v: u16, neg: bool = false, abs: bool = false, half: u2 = 0 },
    rz,
    /// A predicate read or written.
    pred: struct { v: u16, not: bool = false },
    /// PT (true) or !PT.
    pt: bool,
    imm: u32,
    cbuf: u32,
    sreg: []const u8,
    /// [base(.64)+off], desc[UR4][base.64+off]; base NOV is RZ.
    mem: struct { base: u16 = NOV, wide: bool = false, desc: bool = false, off: i32 = 0 },
    label: u16,
    bar: u8,
    ur4,
    /// An attribute word's byte address (a graphics stage's a[...]).
    attr: u32,
};

const Kind = enum(u8) { inst, label, dead };

/// What an instruction does besides writing its results (it may not be
/// dropped as dead code).
const Effect = enum(u8) { none, effect };

const MI = struct {
    kind: Kind = .inst,
    op: []const u8 = "",
    guard: Opd = .none,
    /// Leading operands written.
    nd: u8 = 0,
    n: u8 = 0,
    effect: Effect = .none,
    o: [7]Opd = undefined,
};

// ── The work area ───────────────────────────────────────────────────────────

const IfMode = enum(u8) { branch, predicate, partial };

const Region = struct {
    /// Convergence barrier (B0..), or none.
    bssy: ?u8 = null,
    mode: IfMode = .branch,
    l_else: u16 = 0,
    l_end: u16 = 0,
    l_top: u16 = 0,
    l_cont: u16 = 0,
    has_else: bool = false,
    cond: Opd = .none,
    /// Loop: the MI index of its top, and the KIR index of its endloop.
    top_at: u32 = 0,
    loop: bool = false,
    has_cont: bool = false,
    /// The region diverges (counted in Ctx.div_depth while open).
    div: bool = false,
    /// A loop that desyncs (counted in Ctx.nobar while open).
    desync: bool = false,
    rotated: bool = false,
    single_pass: bool = false,
    /// The address-reuse depth outside the region.
    rdepth: u8 = 0,
};

/// What a compile works in: State for programs up to the limits above
/// (Galaxy's gfx_render gives 16 MiB: WORK_BYTES fits), LargeState for
/// larger ones (a Direct3D program's: Unigine's largest about 37,000 KIR
/// instructions: LARGE_WORK_BYTES, for callers whose memory is given a
/// page at a time as it is touched; only what a program needs is).
pub const Limits = struct {
    insts: usize = MAX_INSTS,
    vregs: usize = MAX_VREGS,
    mi: usize = MAX_MI,
    text: usize = TEXT_BYTES,
    /// Machine instructions the assembler takes.
    instrs: usize = sm120_asm.MAX_INSTRS,
};
/// Three times the limits (virtual registers stay below NOV; machine
/// instructions below label_at's u16).
pub const LARGE: Limits = .{ .insts = 3 * MAX_INSTS, .vregs = 3 * MAX_VREGS, .mi = 3 * MAX_MI, .text = 3 * TEXT_BYTES, .instrs = 3 * sm120_asm.MAX_INSTRS };
comptime {
    std.debug.assert(LARGE.vregs < NOV and LARGE.mi < 1 << 16);
}

pub fn StateOf(comptime L: Limits) type {
    return struct {
        // the expanded kernel
        insts: [L.insts]kir.Inst = undefined,
        tys: [L.vregs]kir.Ty = undefined,
        // analysis of KIR registers
        reads: [L.vregs]u16 = undefined,
        writes: [L.vregs]u16 = undefined,
        def_at: [L.vregs]u32 = undefined,
        uniform: [L.vregs]bool = undefined,
        /// A KIR instruction not lowered (none now: an op folded into a later
        /// one is lowered too, and dropped as dead code when nothing else
        /// reads it, so a fold can never leave a value undefined).
        folded: [L.insts]bool = undefined,
        /// For if and loop: whether the region diverges; whether a brk or cont
        /// leaves it; the matching else/endif/endloop.
        diverge: [L.insts]bool = undefined,
        exits: [L.insts]bool = undefined,
        has_cont: [L.insts]bool = undefined,
        /// A loop whose lanes can fall out of step (a cont, or a brk or cont
        /// inside an if): no convergence barrier inside it (see openLoop).
        desync: [L.insts]bool = undefined,
        match: [L.insts]u32 = undefined,
        // machine instructions over virtual registers
        mi: [L.mi]MI = undefined,
        n_mi: usize = 0,
        /// KIR instructions after the expansions.
        n_kir: u32 = 0,
        /// Options.uni_bank's bytes the program reads through constant
        /// buffer 1 (0: none).
        bank1: u32 = 0,
        nv: u32 = 0,
        cls: [L.vregs]Cls = undefined,
        /// A register's unit (an aligned run it is allocated in) and place.
        lead: [L.vregs]u16 = undefined,
        off: [L.vregs]u8 = undefined,
        size: [L.vregs]u8 = undefined,
        first: [L.vregs]u32 = undefined,
        last: [L.vregs]u32 = undefined,
        uses: [L.vregs]u16 = undefined,
        phys: [L.vregs]u8 = undefined,
        /// A predicate kept in a general register (its `home`).
        spilled: [L.vregs]bool = undefined,
        /// Predicates allocated (P0 up); the rest to P6 are scratch.
        npreds: u8 = PREDS,
        /// liveness's scratch: a unit's definitions in a loop so far, and
        /// whether the loop carries it (Ctx.carriedIn).
        defs: [L.vregs]u16 = undefined,
        carry: [L.vregs]bool = undefined,
        label_at: [1 << 16]u16 = undefined,
        order: [L.vregs]u16 = undefined,
        loops: [MAX_LOOPS][2]u32 = undefined,
        n_loops: usize = 0,
        text: [L.text]u8 = undefined,
        words: [2 * L.instrs]u64 = undefined,
        asm_work: sm120_asm.WorkOf(L.instrs) = .{},
        /// The scheduler's (schedule): a window's dependences, its order.
        sched_succ: [SCHED_WINDOW][SCHED_WORDS]u64 = undefined,
        sched_npred: [SCHED_WINDOW]u16 = undefined,
        sched_ready: [SCHED_WINDOW]u32 = undefined,
        sched_prio: [SCHED_WINDOW]u32 = undefined,
        sched_done: [SCHED_WINDOW]bool = undefined,
        sched_order: [SCHED_WINDOW]u16 = undefined,
        sched_tmp: [SCHED_WINDOW]MI = undefined,
        /// Reads of each unit in the kernel, and in the window, not yet placed;
        /// its definitions.
        use_total: [L.vregs]u16 = undefined,
        use_win: [L.vregs]u16 = undefined,
        def_count: [L.vregs]u16 = undefined,
        /// What the last compile made (for tests and reports).
        stats: Stats = .{},
        /// A stage's: what its program loads and stores (Stage).
        io: StageIO = .{},
        /// A pixel program's output registers (virtual: copied at EXIT to the
        /// registers `outreg` names, NAK's order: see stageOutputs).
        outv: [MAX_OUTPUTS]u16 = @splat(NOV),
        outreg: [MAX_OUTPUTS]u8 = @splat(0),
    };
}
pub const State = StateOf(.{});
pub const LargeState = StateOf(LARGE);

/// The bytes of a device.Work that `compile` takes (its State, aligned),
/// and with room for programs past the limits (its LargeState).
pub const WORK_BYTES = @sizeOf(State) + 64;
pub const LARGE_WORK_BYTES = @sizeOf(LargeState) + 64;

pub const Stats = struct {
    /// sm120_asm's instruction count (scheduler NOPs included, padding not).
    instructions: u32 = 0,
    registers: u32 = 0,
    /// Predicates that lived in general registers.
    spills: u32 = 0,
    bssy: u32 = 0,
    predicated: u32 = 0,
    /// SHFL/VOTE in divergent code, and those in a loop out of step.
    div_collectives: u32 = 0,
    nobar_collectives: u32 = 0,
    /// Units split off a temporary's first web (Ctx.webs).
    webs: u32 = 0,
    /// Constants loaded into uniform registers (Ctx.uniformConsts), less
    /// those the allocation had no uniform register for.
    uconsts: u32 = 0,
    /// Copies whose reads read their source instead (copies).
    copies: u32 = 0,
};

/// How `compile` compiles.
pub const ScheduleOptions = struct {
    pressure: i32 = SCHED_PRESSURE,
    window: u32 = SCHED_WINDOW,
    /// Prefer an instruction that can issue sooner even when register
    /// pressure is high. Break ties using the live-register delta.
    prefer_ready: bool = false,
};

pub const Options = struct {
    /// fsqrt as ptxas's sqrt.rn (MUFU.RSQ and one FFMA correction on
    /// [2^-101, 2^128), the small, zero and special inputs on their own
    /// paths: Galaxy's frame kernels' square root), else kir.expandSqrt's
    /// (exact for any frsq within its bound, about twice as long).
    native_sqrt: bool = true,
    /// What the kernel is: a compute kernel (a QMD launches it), or the
    /// 3D engine's vertex or pixel program (see Stage).
    stage: Stage = .compute,
    /// A stage's attribute words and outputs: the binding its loads and
    /// stores name (one the kernel declares, never bound to memory).
    stage_io: u8 = 0xff,
    /// A graphics stage's binding the draw binds as constant buffer 1
    /// (raster's uniforms): its loads at a fixed place in the first 32 KiB
    /// are LDC c[0x1][..], the constant cache's (a word each warp reads
    /// once, helper lanes too), not LDG; EXTRA_BANK1 says the bytes read.
    uni_bank: u8 = 0xff,
    /// A kernel's or a stage's straight-line runs list-scheduled (see
    /// Ctx.schedule: a pixel program's texture samples issued together, not
    /// each waited for where it is used); off, the machine instructions
    /// stay in KIR's order. A program the registers cannot hold scheduled
    /// is compiled again without.
    schedule: bool = true,
    schedule_options: ScheduleOptions = .{},
};

/// A graphics stage's program (the 3D engine's; its header, sph.sig, is the
/// caller's, made from what State.io says the program does). Its inputs
/// and outputs are KIR loads and stores through Options.stage_io, at the
/// byte address `imm` (the address 0 register-free: `u(0)`), 32 bits each:
///
/// - **vertex**: a load is ALD a[imm] (the vertex's index 0x2fc, the
///   instance's 0x2f8), a store AST a[imm] (the position 0x70..0x7c, generic
///   vector n's component c at 0x80 + 16n + 4c).
/// - **pixel**: a load is IPA a[imm]: .PASS (carried across the triangle,
///   as the header says: in perspective a varying arrives over w, and the
///   KIR multiplies by w itself), or .CONSTANT where the address has FLAT
///   (flat: the provoking vertex's). The position's words are the
///   pixel's centre, its depth and 1/w. A store at OUT_AT + 4r is output
///   r (target t's channel c is r = 4t + c; DEPTH_OUT, gl_FragDepth),
///   whatever is stored last before EXIT (an output never stored is 0).
///   At EXIT the outputs are in the registers NAK leaves them in: four
///   for each target with any channel stored (in the targets' order,
///   packed: a target never stored takes none), then the sample mask's,
///   then the depth's. A store at KILL_AT
///   (any value) discards the pixel (KILL: the thread runs on, its outputs
///   unwritten).
///
/// Ids, groups, shared memory, barriers and collectives are compute's
/// alone (Unsupported in a stage).
pub const Stage = enum(u8) { compute, vertex, pixel };
pub const OUT_AT: u32 = 0x1000;
pub const KILL_AT: u32 = 0x2000;
/// A pixel program's load of a word flat (IPA.CONSTANT): its address | FLAT.
pub const FLAT: u32 = 0x10000;
/// Pixel outputs: eight targets of four channels, then the depth.
pub const MAX_OUTPUTS = 33;
/// gl_FragDepth's output (window depth, 0..1: the engine clamps it).
pub const DEPTH_OUT = 32;
pub const DEPTH_AT: u32 = OUT_AT + 4 * DEPTH_OUT;

/// What a stage's program loads and stores (after dead code is dropped):
/// attribute words (bit i: the word at byte 4i), those loaded flat, the
/// colour outputs written (bit 4t + c; all four of a target written at
/// all), whether it writes the depth, whether it discards.
pub const StageIO = struct {
    loads: [8]u32 = @splat(0),
    flat: [8]u32 = @splat(0),
    stores: [8]u32 = @splat(0),
    outputs: u32 = 0,
    depth: bool = false,
    kills: bool = false,

    pub fn has(set: *const [8]u32, at: u32) bool {
        const i = at / 4;
        return i < 256 and (set[i / 32] >> @intCast(i % 32)) & 1 != 0;
    }

    fn add(set: *[8]u32, at: u32) void {
        const i = at / 4;
        if (i < 256) set[i / 32] |= @as(u32, 1) << @intCast(i % 32);
    }
};

/// Binary.extra's words for sm_120.
pub const EXTRA_INSTRUCTIONS = 0;
pub const EXTRA_STACK = 1;
pub const EXTRA_BARRIERS = 2;
pub const EXTRA_PARAM_BYTES = 3;
/// The kernel's size inside the backend, for its limits: KIR instructions
/// after the expansions (MAX_INSTS), and machine instructions and labels
/// before the text (MAX_MI) << 16 | virtual registers / 2 (MAX_VREGS).
pub const EXTRA_KIR = 4;
/// A graphics stage's bytes of Options.uni_bank's binding it reads as
/// constant buffer 1 (0: it reads none so; the draw need not bind it).
pub const EXTRA_BANK1 = 8;
pub const EXTRA_MI_VREGS = 5;

// ── Compiling ───────────────────────────────────────────────────────────────

/// `k` for sm_120 into `out` (code words, as bytes): device.compile's
/// backend for .sm_120. The Binary's code is a slice of `out`; the State
/// is taken from `work` and given back.
pub fn compile(k: *const kir.Kernel, caps: device.Caps, work: *device.Work, out: []u8) Error!device.Binary {
    return compileWithOptions(k, caps, work, out, .{});
}

pub fn compileWithOptions(k: *const kir.Kernel, caps: device.Caps, work: *device.Work, out: []u8, options: Options) Error!device.Binary {
    const mark = work.mark();
    defer work.release(mark);
    // (a work with room for the large state takes it: its pages untouched
    // past what the program needs)
    if (work.take(LargeState, 1)) |large| {
        const st = &large[0];
        st.asm_work.sched = .{};
        return compileIn(k, caps, st, out, options);
    }
    const st = &(work.take(State, 1) orelse return tooBig("no work memory for the compiler's state"))[0];
    st.asm_work.sched = .{};
    return compileIn(k, caps, st, out, options);
}

/// The same with a State of the caller's (tests, and callers that keep one).
pub fn compileIn(k: *const kir.Kernel, caps: device.Caps, st: anytype, out: []u8, opts: Options) Error!device.Binary {
    const text = try compileText(k, caps, st, opts);
    const gen = genOf(caps.target) orelse SM120;
    const ak = try sm120_asm.assembleFor(gen.smOf(), text, &st.words, &st.asm_work);
    const bytes = ak.code.len * 8;
    if (out.len < bytes) return error.BufferTooSmall;
    @memcpy(out[0..bytes], std.mem.sliceAsBytes(ak.code));
    st.stats.instructions = ak.count;
    st.stats.registers = ak.registers;
    var bin = device.Binary{
        .target = if (gen.sm == 75) .sm_75 else .sm_120,
        .code = out[0..bytes],
        .regs = ak.registers,
        .shared_bytes = k.shared_bytes,
        .group = k.group,
        .bindings = k.bindings,
        .param_words = k.param_words,
    };
    bin.extra[EXTRA_INSTRUCTIONS] = ak.count;
    bin.extra[EXTRA_STACK] = ak.stack;
    bin.extra[EXTRA_BARRIERS] = 1;
    bin.extra[EXTRA_PARAM_BYTES] = ak.params;
    bin.extra[EXTRA_KIR] = st.n_kir;
    bin.extra[EXTRA_MI_VREGS] = (@as(u32, @intCast(st.n_mi)) << 16) | (st.nv >> 1);
    bin.extra[EXTRA_BANK1] = st.bank1;
    return bin;
}

/// The assembly text `compile` assembles (for reading and tests); it
/// lives in `st`.
pub fn compileText(k: *const kir.Kernel, caps: device.Caps, st: anytype, opts: Options) Error![]const u8 {
    return compileTextOnce(k, caps, st, opts) catch |e| {
        // (scheduled, it needed more registers than there are: as written)
        if (e != error.TooManyRegs or !opts.schedule) return e;
        var o = opts;
        o.schedule = false;
        return compileTextOnce(k, caps, st, o);
    };
}

fn compileTextOnce(k: *const kir.Kernel, caps: device.Caps, st: anytype, opts: Options) Error![]const u8 {
    const gen = genOf(caps.target) orelse SM120;
    st.bank1 = 0;
    var c = CtxOf(@TypeOf(st.*)){ .w = st, .caps = caps, .gen = gen, .k = k, .opts = opts };
    try c.expand();
    c.rename();
    c.cse();
    c.forward();
    try c.analyze();
    try c.lower();
    c.dce();
    c.uniformConsts();
    if (opts.schedule) c.schedule();
    c.webs();
    // (a web whose writes reach no read: dead once split, as a whole
    // register it was not)
    c.dce();
    c.copies();
    try c.liveness();
    c.stageLive();
    try c.allocate();
    c.stageIO();
    return c.emitText();
}

/// The compile of one kernel over a State of size St (StateOf).
fn CtxOf(comptime St: type) type {
    return struct {
        const Ctx = @This();
        w: *St,
        caps: device.Caps,
        gen: Gen,
        /// The kernel as given, then its expansion (in the Work).
        k: *const kir.Kernel,
        opts: Options = .{},
        n: usize = 0,
        nv_kir: u32 = 0,
        labels: u16 = 0,
        guard: Opd = .none,
        /// The binding bases (pairs), loaded in the prologue.
        base: [256]u16 = [_]u16{NOV} ** 256,
        global: bool = false,
        /// Straight-line address reuse: (binding, offset register, scale) to
        /// the address pair.
        addrs: [32]struct { b: u8, a: u16, scale: u32, pair: u16, depth: u8 } = undefined,
        n_addrs: usize = 0,
        /// Convergence barriers open, and branched regions open (an address
        /// made inside one is not reused after it).
        depth: u8 = 0,
        rdepth: u8 = 0,
        /// Divergent regions open (a collective in one drains first).
        div_depth: u8 = 0,
        /// Loops open whose lanes can fall out of step: nothing inside them
        /// gets a convergence barrier.
        nobar: u8 = 0,

        fn insts(c: *const Ctx) []const kir.Inst {
            return c.w.insts[0..c.n];
        }

        fn ftz(c: *const Ctx) bool {
            return c.caps.denormals == .flush;
        }

        // ── 1. Expansion ────────────────────────────────────────────────────

        /// fdiv as kir.expandDiv's KIR; fsqrt too unless `native_sqrt`
        /// (then it is lowered here, as ptxas's sqrt.rn).
        fn expand(c: *Ctx) Error!void {
            const k = c.k;
            if (k.err) |e| return e;
            if (k.n > c.w.insts.len or k.nv > c.w.tys.len) {
                noteSize(k);
                return tooBig(if (c.w.insts.len > MAX_INSTS) "more than LARGE's instructions or values (three times MAX_INSTS, MAX_VREGS)" else "more than MAX_INSTS instructions or MAX_VREGS values (and no work memory for LargeState)");
            }
            var x = kir.Kernel.init(.{ .insts = &c.w.insts, .tys = &c.w.tys }, k.name, k.group);
            x.shared_bytes = k.shared_bytes;
            x.bindings = k.bindings;
            x.param_words = k.param_words;
            @memcpy(c.w.tys[0..k.nv], k.tys[0..k.nv]);
            x.nv = k.nv;
            for (k.insts[0..k.n]) |in| {
                switch (in.op) {
                    .fdiv => kir.expandDiv(&x, c.caps, in.dst, in.a, in.b),
                    .fsqrt => if (c.opts.native_sqrt) x.emit(in) else kir.expandSqrt(&x, c.caps, in.dst, in.a),
                    else => x.emit(in),
                }
            }
            if (x.err) |e| return e;
            c.n = x.n;
            c.nv_kir = x.nv;
            c.w.n_kir = @intCast(x.n);
        }

        /// A register written more than once in a straight-line stretch (no
        /// control flow): each write before the stretch's last writes a new
        /// register, and the reads up to the next write read it. The value
        /// coming in and the one going out keep the register's name, so
        /// nothing outside the stretch changes. DXBC reuses its temporaries
        /// (a shadow map's taps: one register a tap's coordinate, then its
        /// sample, then the next tap's coordinate): as one register, each
        /// write waits for the reads before it, and the scheduler could
        /// not start a tap's sample before the last tap's was used.
        /// Registers of a vector (a sample's coordinates and channels, a
        /// wide load's or store's) keep theirs. (Scratch: reads as the map,
        /// writes as the last write's index + 1, def_at as the stamp.)
        fn rename(c: *Ctx) void {
            const w = c.w;
            const code = w.insts[0..c.n];
            var nv = c.nv_kir;
            @memset(w.uniform[0..nv], false);
            for (code) |in| {
                if (vecWidth(in)) |n| {
                    const base: ?u16 = if (in.op == .st) readsOf(in)[1] else if (in.dst != .none) @intFromEnum(in.dst) else null;
                    if (base) |b| for (0..n) |j| {
                        w.uniform[b + j] = true;
                    };
                }
                if (in.op == .tex) if (readsOf(in)[1]) |b| for (0..kir.texCoords(in.aux)) |j| {
                    w.uniform[b + j] = true;
                };
                if (in.op == .mma) for (readsOf(in)) |v| {
                    w.uniform[v.?] = true;
                };
            }
            const map = w.reads[0..w.reads.len];
            const last = w.writes[0..w.writes.len];
            const stamp = w.def_at[0..w.def_at.len];
            @memset(stamp[0..nv], std.math.maxInt(u32));
            var start: usize = 0;
            var run: u32 = 0;
            while (start < code.len) {
                var end = start;
                while (end < code.len and !stretchEnd(code[end])) end += 1;
                // (the stretch [start, end): each register's last write in it)
                for (code[start..end], start..) |in, i| {
                    if (!renamable(w, in)) continue;
                    const d = @intFromEnum(in.dst);
                    stamp[d] = run;
                    last[d] = @intCast(@min(i - start + 1, std.math.maxInt(u16)));
                    map[d] = d;
                }
                if (end - start < std.math.maxInt(u16)) {
                    for (code[start..end], start..) |*in, i| {
                        // (the operands readsOf says it reads)
                        const rd = readsOf(in.*);
                        for ([_]*kir.Arg{ &in.a, &in.b, &in.c }) |arg| {
                            if (arg.* != .reg or arg.reg == .none) continue;
                            const v = @intFromEnum(arg.reg);
                            if (stamp[v] != run or w.uniform[v]) continue;
                            const read = for (rd) |x| {
                                if (x == v) break true;
                            } else false;
                            if (read) arg.* = .{ .reg = @enumFromInt(map[v]) };
                        }
                        if (!renamable(w, in.*)) continue;
                        const d = @intFromEnum(in.dst);
                        if (last[d] == i - start + 1 or nv >= w.tys.len or nv + 1 >= NOV) {
                            map[d] = d;
                            continue;
                        }
                        const fresh: u16 = @intCast(nv);
                        w.tys[fresh] = w.tys[d];
                        w.uniform[fresh] = false;
                        stamp[fresh] = std.math.maxInt(u32);
                        nv += 1;
                        map[d] = fresh;
                        in.dst = @enumFromInt(fresh);
                    }
                }
                run += 1;
                start = end + 1;
            }
            c.nv_kir = nv;
        }

        /// The same computation again in a straight-line stretch (the same
        /// op, type and operands, no operand written between, the first's
        /// result still in its register, at most CSE_WINDOW ops back): a
        /// copy of the first (`forward` then drops the copy). Pure ops
        /// only, and a stage's loads of its constant buffer 1 (the draw's
        /// uniforms, which nothing writes while it draws): a sample's
        /// level and header, computed from its texture's descriptor each
        /// sample, once a texture in a stretch (a shadow map's 36 taps).
        /// A read of a copy whose source still holds the value reads the
        /// source (so two samples' copies of one constant are the same
        /// operand). (Scratch: def_at as each register's last write's index
        /// + 1; reads as a copy's source, writes as the copy's index + 1.)
        fn cse(c: *Ctx) void {
            const w = c.w;
            const code = w.insts[0..c.n];
            if (code.len >= std.math.maxInt(u16)) return;
            const lastw = w.def_at[0..w.def_at.len];
            const alias = w.reads[0..w.reads.len];
            const alias_at = w.writes[0..w.writes.len];
            @memset(lastw[0..c.nv_kir], 0);
            @memset(alias_at[0..c.nv_kir], 0);
            var start: usize = 0;
            for (code, 0..) |*in, j| {
                if (stretchEnd(in.*)) {
                    start = j + 1;
                    continue;
                }
                defer if (writesDst(in.*)) {
                    const n = vecWidth(in.*) orelse 1;
                    const d = @intFromEnum(in.dst);
                    for (0..n) |x| lastw[d + x] = @intCast(j + 1);
                    if (in.op == .mov and in.a == .reg and in.a.reg != .none and n == 1 and !w.uniform[d] and w.tys[@intFromEnum(in.a.reg)] == w.tys[d]) {
                        alias[d] = @intFromEnum(in.a.reg);
                        alias_at[d] = @intCast(j + 1);
                    } else alias_at[d] = 0;
                };
                // (reads of copies: their sources, while both hold)
                const rd = readsOf(in.*);
                for ([_]*kir.Arg{ &in.a, &in.b, &in.c }) |arg| {
                    if (arg.* != .reg or arg.reg == .none) continue;
                    const v = @intFromEnum(arg.reg);
                    if (w.uniform[v] or alias_at[v] == 0 or alias_at[v] <= start) continue;
                    if (lastw[v] != alias_at[v] or lastw[alias[v]] >= alias_at[v]) continue;
                    const read = for (rd) |x| {
                        if (x == v) break true;
                    } else false;
                    if (read) arg.* = .{ .reg = @enumFromInt(alias[v]) };
                }
                if (!c.pureOp(in.*) or !renamable(w, in.*)) continue;
                const lo = if (j - start > CSE_WINDOW) j - CSE_WINDOW else start;
                var i = j;
                while (i > lo) {
                    i -= 1;
                    const e = code[i];
                    if (e.op != in.op or e.ty != in.ty or e.aux != in.aux) continue;
                    if (!sameArg(e.a, in.a) or !sameArg(e.b, in.b) or !sameArg(e.c, in.c)) continue;
                    if (!renamable(w, e)) continue;
                    if (w.tys[@intFromEnum(e.dst)] != w.tys[@intFromEnum(in.dst)]) continue;
                    if (lastw[@intFromEnum(e.dst)] != i + 1) continue;
                    const unchanged = for ([_]kir.Arg{ in.a, in.b, in.c }) |arg| {
                        if (arg == .reg and arg.reg != .none and lastw[@intFromEnum(arg.reg)] > i) break false;
                    } else true;
                    if (!unchanged) continue;
                    in.* = .{ .op = .mov, .ty = w.tys[@intFromEnum(in.dst)], .dst = in.dst, .a = .{ .reg = e.dst }, .b = kir.no, .c = kir.no, .aux = 0 };
                    break;
                }
            }
        }

        /// What `cse` may compute once: an op whose result is its operands'
        /// alone (no memory, no lanes'), or a stage's load of constant
        /// buffer 1.
        fn pureOp(c: *const Ctx, in: kir.Inst) bool {
            return switch (in.op) {
                .mov, .sel, .iadd, .isub, .imul, .imulhi, .imad, .ineg, .iabs, .imin, .imax, .@"and", .@"or", .xor, .not, .shl, .shr, .bfe, .dot4, .icmp, .fcmp, .pand, .por, .pnot, .fadd, .fsub, .fmul, .ffma, .fmad, .hmad, .fmin, .fmax, .fabs, .fneg, .ffloor, .fceil, .ftrunc, .frne, .frcp, .frsq, .fexp2, .flog2, .fsin, .fcos, .cvt, .param => true,
                .ld => blk: {
                    if (c.opts.stage == .compute or c.opts.uni_bank == 0xff) break :blk false;
                    const m: kir.Mem = @bitCast(in.aux);
                    break :blk m.space == .global and m.binding == c.opts.uni_bank;
                },
                else => false,
            };
        }

        /// A write `rename` may give a register of its own: a scalar's.
        fn renamable(w: anytype, in: kir.Inst) bool {
            if (!writesDst(in) or vecWidth(in) != null) return false;
            return !w.uniform[@intFromEnum(in.dst)];
        }

        /// Copies of a value made only to be copied (`t = op ...; d = mov
        /// t`, the copy t's one read and t written once): the op writes d
        /// itself and the copy goes, when no control flow and nothing that
        /// reads or writes d is between them. DXBC's destination writes are
        /// such copies (each component computed first, then moved, in case a
        /// source is the destination): Superposition's largest pixel program
        /// was 38% MOVs. Registers of a vector (a 64- or 128-bit load's or
        /// store's, a sample's coordinates and channels) are left as they
        /// are. (Scratch here, set anew by `analyze`: reads, writes, def_at;
        /// `uniform` a register of a vector, `folded` a copy dropped.)
        fn forward(c: *Ctx) void {
            const w = c.w;
            const nv = c.nv_kir;
            const code = w.insts[0..c.n];
            @memset(w.reads[0..nv], 0);
            @memset(w.writes[0..nv], 0);
            @memset(w.def_at[0..nv], std.math.maxInt(u32));
            @memset(w.uniform[0..nv], false);
            @memset(w.folded[0..c.n], false);
            for (code, 0..) |in, idx| {
                for (readsOf(in)) |a| {
                    if (a) |v| w.reads[v] +|= 1;
                }
                if (vecWidth(in)) |n| {
                    const base: ?u16 = if (in.op == .st) readsOf(in)[1] else if (in.dst != .none) @intFromEnum(in.dst) else null;
                    if (base) |b| for (0..n) |j| {
                        w.uniform[b + j] = true;
                    };
                }
                if (in.op == .tex) if (readsOf(in)[1]) |b| for (0..kir.texCoords(in.aux)) |j| {
                    w.uniform[b + j] = true;
                };
                if (in.op == .mma) for (readsOf(in)) |v| {
                    w.uniform[v.?] = true;
                };
                if (writesDst(in)) {
                    const d = @intFromEnum(in.dst);
                    w.writes[d] +|= 1;
                    w.def_at[d] = @intCast(idx);
                }
            }
            var dropped: usize = 0;
            for (code, 0..) |in, j| {
                if (in.op != .mov or in.a != .reg or in.a.reg == .none or in.dst == .none) continue;
                const t = @intFromEnum(in.a.reg);
                const d = @intFromEnum(in.dst);
                if (t == d or w.uniform[t] or w.uniform[d] or w.reads[t] != 1 or w.writes[t] != 1) continue;
                if (!sameRegs(w.tys[t], w.tys[d])) continue;
                const i = w.def_at[t];
                if (i >= j or j - i > 256) continue;
                if (!writesDst(code[i]) or vecWidth(code[i]) != null) continue;
                const clear = scan: for (code[i + 1 .. j], i + 1..) |between, x| {
                    if (w.folded[x]) continue;
                    switch (between.op) {
                        .@"if", .@"else", .endif, .loop, .endloop, .brk, .cont, .ret => break :scan false,
                        else => {},
                    }
                    if (writesDst(between) and @intFromEnum(between.dst) == d) break :scan false;
                    for (readsOf(between)) |a| {
                        if (a == d) break :scan false;
                    }
                } else true;
                if (!clear) continue;
                code[i].dst = in.dst;
                w.def_at[d] = i;
                w.folded[j] = true;
                dropped += 1;
            }
            // A copy read in its stretch alone (`d = mov s`, d written
            // once, every read of d after it with no control flow between,
            // s not written before the last): those reads read s, and the
            // copy goes (DXBC's sources read from its registers, copied in
            // case the instruction writes the register it reads).
            for (code, 0..) |in, j| {
                if (w.folded[j] or in.op != .mov or in.a != .reg or in.a.reg == .none or in.dst == .none) continue;
                const s = @intFromEnum(in.a.reg);
                const d = @intFromEnum(in.dst);
                if (s == d or w.uniform[s] or w.uniform[d] or w.writes[d] != 1 or w.reads[d] == 0) continue;
                if (!sameRegs(w.tys[s], w.tys[d])) continue;
                var found: u32 = 0;
                const last = scan: for (code[j + 1 ..], j + 1..) |later, x| {
                    if (found == w.reads[d]) break :scan x;
                    if (x - j > 256) break :scan null;
                    if (w.folded[x]) continue;
                    switch (later.op) {
                        .@"if", .@"else", .endif, .loop, .endloop, .brk, .cont, .ret => break :scan null,
                        else => {},
                    }
                    for (readsOf(later)) |a| {
                        if (a != d) continue;
                        found += 1;
                        // (a predicate op's type is its operands': kept)
                        if (later.ty == .pred and w.tys[s] != w.tys[d]) break :scan null;
                    }
                    if (found < w.reads[d] and writesDst(later) and @intFromEnum(later.dst) == s) break :scan null;
                } else if (found == w.reads[d]) code.len else null;
                const end = last orelse continue;
                const sv: kir.V = @enumFromInt(s);
                for (code[j + 1 .. end], j + 1..) |*later, x| {
                    if (w.folded[x]) continue;
                    for ([_]*kir.Arg{ &later.a, &later.b, &later.c }) |arg| {
                        if (arg.* == .reg and arg.reg == in.dst) arg.* = .{ .reg = sv };
                    }
                }
                w.reads[s] = w.reads[s] - 1 + w.reads[d];
                w.reads[d] = 0;
                w.folded[j] = true;
                dropped += 1;
            }
            if (dropped == 0) return;
            var n: usize = 0;
            for (0..c.n) |x| {
                if (w.folded[x]) continue;
                w.insts[n] = w.insts[x];
                n += 1;
            }
            c.n = n;
            c.w.n_kir = @intCast(n);
        }

        // ── 2. Analysis ─────────────────────────────────────────────────────

        fn analyze(c: *Ctx) Error!void {
            const w = c.w;
            const nv = c.nv_kir;
            @memset(w.reads[0..nv], 0);
            @memset(w.writes[0..nv], 0);
            @memset(w.def_at[0..nv], std.math.maxInt(u32));
            @memset(w.folded[0..c.n], false);
            @memset(w.diverge[0..c.n], false);
            @memset(w.exits[0..c.n], false);
            // reads, writes, and the structure
            var stack: [MAX_DEPTH * 2]u32 = undefined;
            var else_at: [MAX_DEPTH * 2]?u32 = undefined;
            var sp: usize = 0;
            @memset(w.has_cont[0..c.n], false);
            @memset(w.desync[0..c.n], false);
            for (c.insts(), 0..) |in, idx| {
                for (readsOf(in)) |a| {
                    if (a) |v| w.reads[v] += 1;
                }
                if (writesDst(in)) {
                    const d = @intFromEnum(in.dst);
                    w.writes[d] += 1;
                    w.def_at[d] = @intCast(idx);
                    if (vecWidth(in)) |n| {
                        for (1..n) |j| {
                            w.writes[d + j] += 1;
                            w.def_at[d + j] = @intCast(idx);
                        }
                    }
                }
                switch (in.op) {
                    .@"if", .loop => {
                        if (sp == stack.len) return tooBig("a control stack past its room");
                        stack[sp] = @intCast(idx);
                        else_at[sp] = null;
                        sp += 1;
                    },
                    .@"else" => {
                        if (sp == 0 or w.insts[stack[sp - 1]].op != .@"if" or else_at[sp - 1] != null) return error.Unbalanced;
                        w.match[stack[sp - 1]] = @intCast(idx);
                        else_at[sp - 1] = @intCast(idx);
                    },
                    .endif, .endloop => {
                        if (sp == 0) return error.Unbalanced;
                        sp -= 1;
                        const open = stack[sp];
                        if (in.op == .endif) {
                            if (w.insts[open].op != .@"if") return error.Unbalanced;
                            // (an if's match is its else, the else's its endif)
                            if (else_at[sp]) |e| w.match[e] = @intCast(idx) else w.match[open] = @intCast(idx);
                        } else {
                            if (w.insts[open].op != .loop) return error.Unbalanced;
                            w.match[open] = @intCast(idx);
                        }
                    },
                    .brk, .cont => {
                        // every if between here and the loop is left
                        var s = sp;
                        var found = false;
                        var in_if = false;
                        while (s > 0) {
                            s -= 1;
                            if (w.insts[stack[s]].op == .loop) {
                                found = true;
                                if (in.op == .cont) w.has_cont[stack[s]] = true;
                                // (lanes out of step: a cont, or a way out of an if)
                                if (in.op == .cont or in_if) w.desync[stack[s]] = true;
                                break;
                            }
                            w.exits[stack[s]] = true;
                            in_if = true;
                        }
                        if (!found) return error.Unbalanced;
                    },
                    else => {},
                }
            }
            if (sp != 0) return error.Unbalanced;
            try c.uniformity();
        }

        /// Warp-uniform registers, and the divergent regions, to a fixpoint.
        /// An if diverges when its predicate is not uniform; a loop when one
        /// of its exits is not, or sits in an if of the loop that diverges.
        /// What is written inside a divergent region (some lanes skip it) is
        /// not uniform.
        fn uniformity(c: *Ctx) Error!void {
            const w = c.w;
            @memset(w.uniform[0..c.nv_kir], true);
            var changed = true;
            var rounds: usize = 0;
            while (changed and rounds < 64) : (rounds += 1) {
                changed = false;
                // per open region: whether code in it may run on part of the
                // warp (values), and whether it diverged since the innermost
                // open loop began (exits); the open loops
                var div: [MAX_DEPTH * 2]bool = undefined;
                var rel: [MAX_DEPTH * 2]bool = undefined;
                var loops: [MAX_DEPTH * 2]u32 = undefined;
                var dsp: usize = 0;
                var lsp: usize = 0;
                var in_div = false;
                var in_rel = false;
                for (c.insts(), 0..) |in, idx| {
                    switch (in.op) {
                        .@"if" => {
                            const d = !c.uniformArg(in.a);
                            if (d != w.diverge[idx]) {
                                w.diverge[idx] = d;
                                changed = true;
                            }
                            div[dsp] = in_div;
                            rel[dsp] = in_rel;
                            dsp += 1;
                            in_div = in_div or d;
                            in_rel = in_rel or d;
                            continue;
                        },
                        .@"else" => continue,
                        .endif, .endloop => {
                            dsp -= 1;
                            in_div = div[dsp];
                            in_rel = rel[dsp];
                            if (in.op == .endloop) lsp -= 1;
                            continue;
                        },
                        .loop => {
                            div[dsp] = in_div;
                            rel[dsp] = in_rel;
                            dsp += 1;
                            in_div = in_div or w.diverge[idx];
                            in_rel = false;
                            loops[lsp] = @intCast(idx);
                            lsp += 1;
                            continue;
                        },
                        .brk, .cont => {
                            if (lsp > 0 and (in_rel or !c.uniformArg(in.a))) {
                                const l = loops[lsp - 1];
                                if (!w.diverge[l]) {
                                    w.diverge[l] = true;
                                    changed = true;
                                }
                            }
                            continue;
                        },
                        else => {},
                    }
                    if (!writesDst(in)) continue;
                    const u = !in_div and c.uniformOp(in);
                    const d = @intFromEnum(in.dst);
                    const n = vecWidth(in) orelse 1;
                    for (0..n) |j| {
                        if (!u and w.uniform[d + j]) {
                            w.uniform[d + j] = false;
                            changed = true;
                        }
                    }
                }
            }
        }

        fn uniformArg(c: *const Ctx, a: kir.Arg) bool {
            return switch (a) {
                .imm => true,
                .reg => |v| v == .none or c.w.uniform[@intFromEnum(v)],
            };
        }

        fn uniformOp(c: *const Ctx, in: kir.Inst) bool {
            switch (in.op) {
                .tid, .lane, .atom, .cas, .tex, .mma => return false,
                // (a graphics stage's input, a load through its IO binding
                // at a fixed word: each lane's own vertex or pixel; taken as
                // uniform, a pixel program's branches never diverged, so
                // none reconverged)
                .ld => if (c.isStageIO(@bitCast(in.aux))) return false,
                .gid, .gsize, .subgroup, .param => return true,
                .vote, .ballot => return true,
                .shfl => return @as(kir.Shfl, @enumFromInt(in.aux)) == .idx and c.uniformArg(in.b),
                else => {},
            }
            for (readsOf(in)) |a| {
                if (a) |v| {
                    if (!c.w.uniform[v]) return false;
                }
            }
            return true;
        }

        /// A value `v` defined once, read once, at instruction `def` before
        /// `use` with nothing in between that its sources could be changed by.
        fn foldable(c: *const Ctx, v: u16, use: usize) ?usize {
            const w = c.w;
            if (v >= c.nv_kir) return null;
            if (w.writes[v] != 1 or w.reads[v] != 1) return null;
            const d = w.def_at[v];
            if (d >= use) return null;
            // straight line from d to use, no source redefined
            const din = w.insts[d];
            var j = d + 1;
            while (j < use) : (j += 1) {
                const o = w.insts[j];
                switch (o.op) {
                    .@"if", .@"else", .endif, .loop, .endloop, .brk, .cont, .ret, .barrier => return null,
                    else => {},
                }
                if (writesDst(o)) {
                    for (readsOf(din)) |a| {
                        if (a) |s| {
                            if (s == @intFromEnum(o.dst)) return null;
                        }
                    }
                }
            }
            return d;
        }

        // ── LOP3 trees ──────────────────────────────────────────────────────

        const Lop = struct {
            /// Up to three leaves (a register or one immediate), and the truth
            /// table over them (leaf i is 0xf0, 0xcc, 0xaa).
            leaf: [3]kir.Arg = undefined,
            n: u8 = 0,
            lut: u8 = 0,
            folded: [4]u32 = undefined,
            n_folded: u8 = 0,
        };

        const LEAF_LUT = [3]u8{ 0xf0, 0xcc, 0xaa };

        fn leafOf(t: *Lop, a: kir.Arg) ?u8 {
            for (t.leaf[0..t.n], 0..) |x, i| {
                if (argEql(x, a)) return LEAF_LUT[i];
            }
            if (t.n == 3) return null;
            if (a == .imm) {
                for (t.leaf[0..t.n]) |x| {
                    if (x == .imm) return null;
                }
            }
            t.leaf[t.n] = a;
            t.n += 1;
            return LEAF_LUT[t.n - 1];
        }

        /// The tree of bitwise ops rooted at instruction `idx`, its
        /// single-use bitwise sources folded in while the leaves fit (else
        /// none folded), in `t`; null for constants only (two immediates).
        fn lopTop(c: *const Ctx, t: *Lop, idx: usize, in: kir.Inst) ?u8 {
            var x = Lop{};
            if (c.lopOf(&x, idx, in, true)) |l| {
                t.* = x;
                return l;
            }
            x = Lop{};
            if (c.lopOf(&x, idx, in, false)) |l| {
                t.* = x;
                return l;
            }
            return null;
        }

        fn lopTree(c: *const Ctx, t: *Lop, idx: usize, top: bool) bool {
            _ = top;
            const l = c.lopTop(t, idx, c.w.insts[idx]) orelse return false;
            t.lut = l;
            return t.n_folded > 0;
        }

        fn lopOf(c: *const Ctx, t: *Lop, idx: usize, in: kir.Inst, fold: bool) ?u8 {
            const a = c.lopArg(t, idx, in.a, fold) orelse return null;
            if (in.op == .not) return ~a;
            const b = c.lopArg(t, idx, in.b, fold) orelse return null;
            return switch (in.op) {
                .@"and" => a & b,
                .@"or" => a | b,
                else => a ^ b,
            };
        }

        /// An operand of a bitwise op: a folded source op's table, or a leaf.
        fn lopArg(c: *const Ctx, t: *Lop, idx: usize, a: kir.Arg, fold: bool) ?u8 {
            if (fold and a == .reg and a.reg != .none) {
                const v = @intFromEnum(a.reg);
                if (c.foldable(v, idx)) |d| {
                    const din = c.w.insts[d];
                    const is_bit = switch (din.op) {
                        .@"and", .@"or", .xor, .not => true,
                        else => false,
                    };
                    if (is_bit and t.n_folded < t.folded.len) {
                        const save = t.*;
                        t.folded[t.n_folded] = @intCast(d);
                        t.n_folded += 1;
                        if (c.lopOf(t, d, din, true)) |x| return x;
                        t.* = save;
                    }
                }
            }
            return leafOf(t, a);
        }

        // ── 3. Selection ────────────────────────────────────────────────────

        fn newV(c: *Ctx, cls: Cls) Error!u16 {
            const w = c.w;
            if (w.nv >= w.tys.len) return error.TooManyRegs;
            const v: u16 = @intCast(w.nv);
            w.nv += 1;
            w.cls[v] = cls;
            w.lead[v] = v;
            w.off[v] = 0;
            w.size[v] = 1;
            return v;
        }

        /// A new aligned run of `n` registers, its first.
        fn newRun(c: *Ctx, n: u8) Error!u16 {
            const v = try c.newV(.r);
            for (1..n) |j| {
                const x = try c.newV(.r);
                c.w.lead[x] = v;
                c.w.off[x] = @intCast(j);
            }
            c.w.size[v] = n;
            return v;
        }

        fn label(c: *Ctx) u16 {
            c.labels += 1;
            return c.labels;
        }

        fn put(c: *Ctx, m: MI) Error!void {
            return c.putG(m, true);
        }

        fn putG(c: *Ctx, m: MI, guarded: bool) Error!void {
            const w = c.w;
            if (w.n_mi >= w.mi.len) return tooBig("more machine instructions than the state takes (MAX_MI, or LARGE's)");
            var x = m;
            if (guarded and x.kind == .inst and c.guard != .none and x.guard == .none) x.guard = c.guard;
            w.mi[w.n_mi] = x;
            w.n_mi += 1;
        }

        fn ins(c: *Ctx, name: []const u8, nd: u8, ops: []const Opd) Error!void {
            return c.emit(name, nd, ops, .none);
        }

        fn eff(c: *Ctx, name: []const u8, nd: u8, ops: []const Opd) Error!void {
            return c.emit(name, nd, ops, .effect);
        }

        /// One machine instruction, as selection named it for sm_120; for a
        /// generation that spells it another way (sm_75: Gen's flags), that
        /// spelling.
        fn emit(c: *Ctx, name0: []const u8, nd: u8, ops: []const Opd, effect: Effect) Error!void {
            var name = name0;
            var m = MI{ .nd = nd, .n = @intCast(ops.len), .effect = effect };
            for (ops, 0..) |o, i| m.o[i] = o;
            if (!c.gen.iadd2 and eq(name, "IADD")) {
                // IADD d, a, b is IADD3 d, PT, PT, a, b, RZ (no carries out)
                name = "IADD3";
                m.o[1] = .{ .pt = true };
                m.o[2] = .{ .pt = true };
                m.o[3] = ops[1];
                m.o[4] = ops[2];
                m.o[5] = .rz;
                m.n = 6;
            } else if (!c.gen.vimnmx and eq(name, "VIMNMX.S32")) {
                name = "IMNMX.S32";
            } else if (!c.gen.vimnmx and eq(name, "VIMNMX.U32")) {
                name = "IMNMX.U32";
            } else if (!c.gen.ptxas_sync and eq(name, "BSSY.RECONVERGENT")) {
                name = "BSSY";
            } else if (!c.gen.ptxas_sync and eq(name, "BSYNC.RECONVERGENT")) {
                name = "BSYNC";
            } else if (!c.gen.ptxas_sync and eq(name, "BAR.SYNC.DEFER_BLOCKING")) {
                name = "BAR.SYNC";
            } else if (!c.gen.ptxas_sync and eq(name, "WARPSYNC")) {
                return error.Unsupported;
            }
            m.op = name;
            try c.put(m);
        }

        fn eq(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }

        fn at(c: *Ctx, l: u16) Error!void {
            var m = MI{ .kind = .label, .n = 1, .effect = .effect };
            m.o[0] = .{ .label = l };
            try c.put(m);
        }

        fn bra(c: *Ctx, g: Opd, l: u16) Error!void {
            var m = MI{ .op = "BRA", .n = 1, .effect = .effect, .guard = g };
            m.o[0] = .{ .label = l };
            const save = c.guard;
            c.guard = .none;
            defer c.guard = save;
            try c.put(m);
        }

        fn R(v: u16) Opd {
            return .{ .reg = .{ .v = v } };
        }

        fn vOf(a: kir.Arg) u16 {
            return @intFromEnum(a.reg);
        }

        fn isReg(a: kir.Arg) bool {
            return a == .reg and a.reg != .none;
        }

        /// An operand as a register or an immediate.
        fn src(c: *Ctx, a: kir.Arg) Opd {
            _ = c;
            return switch (a) {
                .reg => |v| if (v == .none) .rz else R(@intFromEnum(v)),
                .imm => |x| if (x == 0) .rz else .{ .imm = x },
            };
        }

        /// An operand that must be a register: an immediate moved into one.
        fn reg(c: *Ctx, a: kir.Arg) Error!Opd {
            switch (a) {
                .reg => |v| return if (v == .none) .rz else R(@intFromEnum(v)),
                .imm => |x| {
                    if (x == 0) return .rz;
                    const t = try c.newV(.r);
                    try c.ins("MOV", 1, &.{ R(t), .{ .imm = x } });
                    return R(t);
                },
            }
        }

        /// A float operand, fneg/fabs folded in as sign bits: FADD, FMNMX,
        /// FSETP and F2I take both, FMUL and FFMA only the negation (a fabs
        /// then stays an instruction of its own).
        fn fsrc(c: *Ctx, a: kir.Arg) Opd {
            return c.fsrcM(a, true);
        }

        fn fsrcNeg(c: *Ctx, a: kir.Arg) Opd {
            return c.fsrcM(a, false);
        }

        fn fsrcM(c: *Ctx, a: kir.Arg, abs_ok: bool) Opd {
            var o = c.src(a);
            if (o == .reg) o = c.fmods(o, abs_ok);
            return o;
        }

        fn fmods(c: *Ctx, o: Opd, abs_ok: bool) Opd {
            var x = o;
            var guard: usize = 0;
            while (x.reg.v < c.nv_kir and guard < 8) : (guard += 1) {
                const d = c.w.def_at[x.reg.v];
                if (d == std.math.maxInt(u32) or c.w.writes[x.reg.v] != 1) break;
                const din = c.w.insts[d];
                if (din.op != .fneg and din.op != .fabs) break;
                if (!isReg(din.a) or c.w.writes[vOf(din.a)] != 1) break;
                // (outermost first: a sign inside an |..| does not matter, an
                // |..| inside a sign keeps it: -|x|)
                if (din.op == .fneg) {
                    if (!x.reg.abs) x.reg.neg = !x.reg.neg;
                } else {
                    if (!abs_ok) break;
                    x.reg.abs = true;
                }
                x.reg.v = vOf(din.a);
            }
            return x;
        }

        fn pred(c: *Ctx, a: kir.Arg) Error!Opd {
            switch (a) {
                .reg => |v| {
                    if (v == .none) return .{ .pt = true };
                    return c.pnots(.{ .pred = .{ .v = @intFromEnum(v) } });
                },
                .imm => |x| return .{ .pt = x != 0 },
            }
        }

        /// pnot of a predicate read as !P.
        fn pnots(c: *Ctx, o: Opd) Opd {
            var x = o;
            var guard: usize = 0;
            while (x.pred.v < c.nv_kir and guard < 8) : (guard += 1) {
                const d = c.w.def_at[x.pred.v];
                if (d == std.math.maxInt(u32) or c.w.writes[x.pred.v] != 1) break;
                const din = c.w.insts[d];
                if (din.op != .pnot or !isReg(din.a) or c.w.writes[vOf(din.a)] != 1) break;
                x.pred.not = !x.pred.not;
                x.pred.v = vOf(din.a);
            }
            return x;
        }

        fn dst(c: *const Ctx, in: kir.Inst) Opd {
            _ = c;
            return R(@intFromEnum(in.dst));
        }

        fn pdst(in: kir.Inst) Opd {
            return .{ .pred = .{ .v = @intFromEnum(in.dst) } };
        }

        fn lower(c: *Ctx) Error!void {
            const w = c.w;
            w.n_mi = 0;
            w.n_loops = 0;
            w.nv = c.nv_kir;
            w.stats = .{};
            for (0..c.nv_kir) |v| {
                w.cls[v] = if (w.tys[v] == .pred) .p else .r;
                w.lead[v] = @intCast(v);
                w.off[v] = 0;
                w.size[v] = 1;
            }
            try c.groups();
            try c.prologue();
            try c.stageOutputs();
            var regions: [MAX_DEPTH * 2]Region = undefined;
            var sp: usize = 0;
            // A pixel program whose control flow diverges: the whole of it
            // in one convergence region (B0, the others one deeper), its
            // BSYNC right after the last control flow at the top, so the
            // outputs, a KILL and EXIT run with the warp whole again. A
            // loop a brk or cont leaves from an if gets no BSSY of its own
            // (it desyncs), and the 3D engine's EXIT of a warp still split
            // by one never came back (Unigine's light loop: the RTX hung
            // until Windows reset it, 20 s, nvlddmkm 153).
            const top_sync: ?usize = if (c.opts.stage == .pixel) topSyncAt(w, c.n) else null;
            var l_top: u16 = 0;
            if (top_sync != null) {
                l_top = c.label();
                c.depth = 1;
                w.stats.bssy += 1;
                try c.eff("BSSY.RECONVERGENT", 0, &.{ .{ .bar = 0 }, .{ .label = l_top } });
            }
            var top_open = top_sync != null;
            var idx: usize = 0;
            while (idx < c.n) : (idx += 1) {
                const in = w.insts[idx];
                if (w.folded[idx]) continue;
                // (a KILL in straight-line code, every open region a
                // predicated one: the top region closed before it, the warp
                // whole when it discards)
                if (top_open and in.op == .st and c.isKill(in) and allPredicated(regions[0..sp])) {
                    const g = c.guard;
                    c.guard = .none;
                    try c.at(l_top);
                    try c.eff("BSYNC.RECONVERGENT", 0, &.{.{ .bar = 0 }});
                    c.guard = g;
                    top_open = false;
                }
                switch (in.op) {
                    .@"if" => {
                        if (sp == regions.len) return tooBig("regions past their room");
                        regions[sp] = try c.openIf(idx, in);
                        sp += 1;
                    },
                    .@"else" => {
                        const r = &regions[sp - 1];
                        try c.elseIf(r);
                    },
                    .endif => {
                        sp -= 1;
                        try c.closeIf(&regions[sp]);
                    },
                    .loop => {
                        if (sp == regions.len) return tooBig("regions past their room");
                        regions[sp] = try c.openLoop(idx);
                        sp += 1;
                    },
                    .endloop => {
                        sp -= 1;
                        try c.closeLoop(&regions[sp]);
                    },
                    .brk, .cont => {
                        // the innermost loop
                        var s = sp;
                        while (s > 0) {
                            s -= 1;
                            if (regions[s].loop) break;
                        }
                        if (!regions[s].loop) return error.Unbalanced;
                        const r = &regions[s];
                        const p = try c.pred(in.a);
                        // (a brk right before its endloop: the back edge on !p)
                        if (in.op == .brk and idx + 1 < c.n and w.insts[idx + 1].op == .endloop and s + 1 == sp and !r.has_cont) {
                            r.rotated = true;
                            if (p == .pt) {
                                if (p.pt) r.single_pass = true else try c.bra(.none, r.l_top);
                            } else try c.bra(negate(p), r.l_top);
                            continue;
                        }
                        const l = if (in.op == .brk) r.l_end else r.l_cont;
                        if (p == .pt) {
                            if (p.pt) try c.bra(.none, l);
                        } else try c.bra(p, l);
                    },
                    .ret => try c.eff("EXIT", 0, &.{}),
                    else => try c.op(idx, in),
                }
                // (the top region's end: the last control flow closed, at
                // the top; an endif or endloop, never a branch's continue)
                if (top_sync == idx) {
                    if (sp != 0) return error.Unbalanced;
                    if (top_open) {
                        try c.at(l_top);
                        try c.eff("BSYNC.RECONVERGENT", 0, &.{.{ .bar = 0 }});
                        top_open = false;
                    }
                    c.depth = 0;
                }
            }
            if (sp != 0) return error.Unbalanced;
            try c.eff("EXIT", 0, &.{});
        }

        /// A store that discards the pixel (a pixel program's KILL).
        fn isKill(c: *const Ctx, in: kir.Inst) bool {
            const m: kir.Mem = @bitCast(in.aux);
            return c.isStageIO(m) and m.imm >= KILL_AT;
        }

        fn allPredicated(rs: []const Region) bool {
            for (rs) |r| if (r.mode != .predicate) return false;
            return true;
        }

        /// Where a pixel program's top convergence region ends: its last
        /// control-flow op (lowered at the top, outside every region), or
        /// null when no region diverges (the warp never splits).
        fn topSyncAt(w: anytype, n: usize) ?usize {
            var last: ?usize = null;
            var diverges = false;
            for (w.insts[0..n], 0..) |in, i| {
                if (w.folded[i]) continue;
                switch (in.op) {
                    .@"if", .@"else", .endif, .loop, .endloop, .brk, .cont => {
                        last = i;
                        if (w.diverge[i]) diverges = true;
                    },
                    else => {},
                }
            }
            return if (diverges) last else null;
        }

        fn negate(p: Opd) Opd {
            return switch (p) {
                .pred => |x| .{ .pred = .{ .v = x.v, .not = !x.not } },
                .pt => |b| .{ .pt = !b },
                else => p,
            };
        }

        /// The vectors of 64- and 128-bit memory ops: aligned runs.
        fn groups(c: *Ctx) Error!void {
            for (c.insts()) |in| {
                // (a texture sample: its coordinates a pair too, TEX's Ra)
                if (in.op == .tex) try c.group(if (isReg(in.b)) vOf(in.b) else return error.BadOperand, 2);
                if (in.op == .mma) {
                    try c.vecRun(if (isReg(in.a)) vOf(in.a) else return error.BadOperand, 4);
                    try c.vecRun(if (isReg(in.b)) vOf(in.b) else return error.BadOperand, 2);
                    try c.vecRun(@intFromEnum(in.dst), 4);
                    continue;
                }
                const n = vecWidth(in) orelse continue;
                const v: u16 = switch (in.op) {
                    .ld, .tex => @intFromEnum(in.dst),
                    .st => if (isReg(in.b)) vOf(in.b) else return error.BadOperand,
                    else => continue,
                };
                try c.vecRun(v, @intCast(n));
            }
        }

        /// Registers v .. v + n - 1 as an aligned run, which may already be
        /// one or lie inside one.
        fn vecRun(c: *Ctx, v: u16, n: u8) Error!void {
            const w = c.w;
            if (@as(usize, v) + n > c.nv_kir) return error.BadOperand;
            const l = w.lead[v];
            if (l != v or w.size[v] != 1) {
                const o = w.off[v];
                if (o % n != 0 or o + n > w.size[l]) return error.Unsupported;
                return;
            }
            return c.group(v, n);
        }

        /// Registers v .. v + n - 1 as an aligned run (none of them in
        /// another).
        fn group(c: *Ctx, v: u16, n: u8) Error!void {
            const w = c.w;
            if (@as(usize, v) + n > c.nv_kir) return error.BadOperand;
            for (0..n) |j| {
                const x = v + @as(u16, @intCast(j));
                if (w.lead[x] != x or w.size[x] != 1) return error.Unsupported;
            }
            w.size[v] = n;
            for (1..n) |j| {
                const x = v + @as(u16, @intCast(j));
                w.lead[x] = v;
                w.off[x] = @intCast(j);
            }
        }

        fn prologue(c: *Ctx) Error!void {
            const w = c.w;
            var used = [_]bool{false} ** 256;
            for (c.insts()) |in| {
                switch (in.op) {
                    .ld, .st, .atom, .cas => {
                        const m: kir.Mem = @bitCast(in.aux);
                        // (a stage's inputs and outputs are not memory)
                        if (m.space == .global and !c.isStageIO(m)) {
                            used[m.binding] = true;
                            c.global = true;
                        }
                    },
                    else => {},
                }
            }
            // (the memory descriptor, where the generation has one)
            if (c.global and c.gen.desc) try c.ins(if (c.gen.ldcu) "LDCU.64" else "ULDC.64", 1, &.{ .ur4, .{ .cbuf = 0x358 } });
            for (0..256) |b| {
                if (!used[b]) continue;
                if (b >= c.k.bindings) return error.BadBinding;
                const p = try c.newRun(2);
                c.base[b] = p;
                try c.ins("LDC.64", 1, &.{ R(p), .{ .cbuf = 0x380 + 8 * @as(u32, @intCast(b)) } });
            }
            _ = w;
        }

        // ── Control flow ────────────────────────────────────────────────────

        /// Whether the region from `from` to `to` (KIR, exclusive) is small and
        /// simple enough to predicate: ALU and memory ops only, no control
        /// flow, collectives or barriers.
        fn predicable(c: *const Ctx, from: usize, to: usize, limit: usize) bool {
            if (to <= from) return true;
            if (to - from > limit) return false;
            for (c.w.insts[from..to]) |in| {
                switch (in.op) {
                    .@"if", .@"else", .endif, .loop, .endloop, .brk, .cont, .ret, .barrier, .shfl, .vote, .ballot, .fdiv, .fsqrt, .tex, .mma => return false,
                    .sel, .pand, .por, .pnot, .icmp, .fcmp => return false,
                    else => {},
                }
                // (a few ops lower to several instructions with predicates of
                // their own)
                if (in.op == .bfe and !(in.b == .imm and in.c == .imm)) return false;
                if (in.op == .atom or in.op == .cas) return false;
            }
            return true;
        }

        const SMALL = 6;

        /// Addresses made in regions deeper than `d` dropped.
        fn dropAddrs(c: *Ctx, d: u8) void {
            var i: usize = 0;
            while (i < c.n_addrs) {
                if (c.addrs[i].depth > d) {
                    c.addrs[i] = c.addrs[c.n_addrs - 1];
                    c.n_addrs -= 1;
                } else i += 1;
            }
        }

        fn openIf(c: *Ctx, idx: usize, in: kir.Inst) Error!Region {
            const w = c.w;
            var r = Region{ .rdepth = c.rdepth, .div = w.diverge[idx] };
            if (r.div) c.div_depth += 1;
            const m = w.match[idx];
            r.has_else = w.insts[m].op == .@"else";
            const end = if (r.has_else) w.match[m] else m;
            r.cond = try c.pred(in.a);
            if (c.guard != .none) return error.Unsupported;
            const small_then = c.predicable(idx + 1, m, SMALL);
            const small_else = !r.has_else or c.predicable(m + 1, end, SMALL);
            if (r.cond == .pt) {
                // (a constant condition: the branch not taken is still lowered,
                // under a false guard)
            }
            if (small_then and small_else and r.cond != .pt) {
                r.mode = .predicate;
                c.guard = r.cond;
                c.w.stats.predicated += 1;
                return r;
            }
            r.l_end = c.label();
            r.l_else = if (r.has_else) c.label() else r.l_end;
            if (w.diverge[idx] and !w.exits[idx] and c.nobar == 0) {
                if (c.depth >= MAX_DEPTH) return tooBig("nesting past MAX_DEPTH");
                r.bssy = c.depth;
                c.depth += 1;
                w.stats.bssy += 1;
                try c.eff("BSSY.RECONVERGENT", 0, &.{ .{ .bar = r.bssy.? }, .{ .label = r.l_end } });
            }
            if (r.has_else and small_then and r.cond != .pt) {
                // the then-branch predicated, the else branched around
                r.mode = .partial;
                c.guard = r.cond;
                return r;
            }
            if (r.cond == .pt) {
                if (!r.cond.pt) try c.bra(.none, r.l_else);
            } else try c.bra(negate(r.cond), r.l_else);
            c.rdepth += 1;
            return r;
        }

        fn elseIf(c: *Ctx, r: *Region) Error!void {
            c.dropAddrs(r.rdepth);
            switch (r.mode) {
                .predicate => c.guard = negate(r.cond),
                .partial => {
                    c.guard = .none;
                    try c.bra(r.cond, r.l_end);
                    c.rdepth = r.rdepth + 1;
                },
                .branch => {
                    try c.bra(.none, r.l_end);
                    try c.at(r.l_else);
                },
            }
        }

        fn closeIf(c: *Ctx, r: *Region) Error!void {
            c.dropAddrs(r.rdepth);
            c.rdepth = r.rdepth;
            if (r.div) c.div_depth -= 1;
            if (r.mode == .predicate) {
                c.guard = .none;
                return;
            }
            c.guard = .none;
            try c.at(r.l_end);
            if (r.bssy) |b| {
                try c.eff("BSYNC.RECONVERGENT", 0, &.{.{ .bar = b }});
                c.depth -= 1;
            }
        }

        fn openLoop(c: *Ctx, idx: usize) Error!Region {
            const w = c.w;
            // (an address from before the loop may be stale on its next
            // iteration, one from inside it after the loop)
            c.n_addrs = 0;
            if (c.guard != .none) return error.Unsupported;
            var r = Region{ .loop = true, .has_cont = w.has_cont[idx], .div = w.diverge[idx], .desync = w.desync[idx] };
            if (r.div) c.div_depth += 1;
            r.l_top = c.label();
            r.l_cont = c.label();
            r.l_end = c.label();
            if (w.diverge[idx] and c.nobar == 0) {
                if (c.depth >= MAX_DEPTH) return tooBig("nesting past MAX_DEPTH");
                r.bssy = c.depth;
                c.depth += 1;
                w.stats.bssy += 1;
                try c.eff("BSSY.RECONVERGENT", 0, &.{ .{ .bar = r.bssy.? }, .{ .label = r.l_end } });
            }
            // (lanes out of step inside this loop may run two regions that
            // share a barrier register at once: one's BSSY would overwrite the
            // other's lanes, and its BSYNC wait for ever. None inside, then;
            // the loop's own, at its exit, every lane reaches)
            if (r.desync) c.nobar += 1;
            try c.at(r.l_top);
            r.top_at = @intCast(w.n_mi - 1);
            return r;
        }

        fn closeLoop(c: *Ctx, r: *Region) Error!void {
            const w = c.w;
            c.n_addrs = 0;
            if (r.div) c.div_depth -= 1;
            if (r.desync) c.nobar -= 1;
            try c.at(r.l_cont);
            if (!r.rotated) try c.bra(.none, r.l_top);
            // Switches and inlined returns use a loop with an unconditional
            // exit. With no back edge their temporaries are not loop-carried.
            if (!r.single_pass) {
                if (w.n_loops == MAX_LOOPS) return tooBig("more than MAX_LOOPS loops");
                w.loops[w.n_loops] = .{ r.top_at, @intCast(w.n_mi - 1) };
                w.n_loops += 1;
            }
            try c.at(r.l_end);
            if (r.bssy) |b| {
                try c.eff("BSYNC.RECONVERGENT", 0, &.{.{ .bar = b }});
                c.depth -= 1;
            }
        }

        // ── Ops ─────────────────────────────────────────────────────────────

        fn opTy(c: *const Ctx, in: kir.Inst) kir.Ty {
            if (in.ty != .pred) return in.ty;
            if (isReg(in.a)) return c.w.tys[vOf(in.a)];
            if (isReg(in.b)) return c.w.tys[vOf(in.b)];
            return .u32;
        }

        fn signed(c: *const Ctx, in: kir.Inst) bool {
            return c.opTy(in) == .i32;
        }

        fn op(c: *Ctx, idx: usize, in: kir.Inst) Error!void {
            const w = c.w;
            // a write ends the straight-line reuse of addresses made from it
            if (writesDst(in)) c.forget(@intFromEnum(in.dst));
            switch (in.op) {
                .mov => {
                    if (in.ty == .pred) {
                        const p = try c.pred(in.a);
                        try c.plop(pdst(in), p, .{ .pt = true }, .{ .pt = true }, 0xf0);
                    } else try c.ins("MOV", 1, &.{ c.dst(in), c.src(in.a) });
                },
                .sel => {
                    const p = try c.pred(in.c);
                    if (in.ty == .pred) {
                        try c.plop(pdst(in), try c.pred(in.a), try c.pred(in.b), p, 0xe4);
                    } else if (p == .pt) {
                        try c.ins("MOV", 1, &.{ c.dst(in), c.src(if (p.pt) in.a else in.b) });
                    } else if (isReg(in.a)) {
                        try c.ins("SEL", 1, &.{ c.dst(in), c.src(in.a), c.src(in.b), p });
                    } else if (isReg(in.b)) {
                        try c.ins("SEL", 1, &.{ c.dst(in), c.src(in.b), c.src(in.a), negate(p) });
                    } else {
                        try c.ins("SEL", 1, &.{ c.dst(in), try c.reg(in.a), c.src(in.b), p });
                    }
                },
                .iadd => try c.iadd(c.dst(in), in.a, in.b, idx),
                .isub => {
                    if (in.b == .imm) {
                        try c.iadd(c.dst(in), in.a, .{ .imm = 0 -% in.b.imm }, idx);
                    } else if (in.a == .imm) {
                        try c.ins("IADD", 1, &.{ c.dst(in), negR(c.src(in.b)), c.src(in.a) });
                    } else try c.ins("IADD", 1, &.{ c.dst(in), c.src(in.a), negR(c.src(in.b)) });
                },
                .ineg => try c.ins("IADD", 1, &.{ c.dst(in), .rz, negR(try c.reg(in.a)) }),
                .imul => {
                    var a = in.a;
                    var b = in.b;
                    if (!isReg(a)) std.mem.swap(kir.Arg, &a, &b);
                    if (!isReg(a)) return c.ins("MOV", 1, &.{ c.dst(in), c.src(.{ .imm = in.a.imm *% in.b.imm }) });
                    try c.ins(imadName(b, false), 1, &.{ c.dst(in), c.src(a), c.src(b), .rz });
                },
                .imulhi => {
                    var a = in.a;
                    var b = in.b;
                    if (!isReg(a)) std.mem.swap(kir.Arg, &a, &b);
                    const ra = try c.reg(a);
                    if (!c.gen.imad_hi) {
                        const p = try c.newRun(2);
                        try c.ins(if (c.signed(in)) "IMAD.WIDE" else "IMAD.WIDE.U32", 1, &.{ R(p), ra, c.src(b), .rz });
                        return c.ins("MOV", 1, &.{ c.dst(in), R(p + 1) });
                    }
                    try c.ins(if (c.signed(in)) "IMAD.HI" else "IMAD.HI.U32", 1, &.{ c.dst(in), ra, c.src(b), .rz });
                },
                .imad => {
                    var a = in.a;
                    var b = in.b;
                    if (!isReg(a)) std.mem.swap(kir.Arg, &a, &b);
                    const ra = try c.reg(a);
                    var cc = c.src(in.c);
                    if (b == .imm and in.c == .imm and cc != .rz) cc = try c.reg(in.c);
                    try c.ins("IMAD", 1, &.{ c.dst(in), ra, c.src(b), cc });
                },
                .iabs => {
                    if (c.signed(in)) try c.ins("IABS", 1, &.{ c.dst(in), try c.reg(in.a) }) else try c.ins("MOV", 1, &.{ c.dst(in), c.src(in.a) });
                },
                .imin, .imax => {
                    var a = in.a;
                    var b = in.b;
                    if (!isReg(a)) std.mem.swap(kir.Arg, &a, &b);
                    const ra = try c.reg(a);
                    try c.ins(if (c.signed(in)) "VIMNMX.S32" else "VIMNMX.U32", 1, &.{ c.dst(in), ra, c.src(b), .{ .pt = in.op == .imin } });
                },
                .@"and", .@"or", .xor, .not => {
                    var t = Lop{};
                    if (c.lopTop(&t, idx, in)) |lut| return c.lop3(c.dst(in), &t, lut);
                    // (two immediates)
                    const x = if (in.a == .imm) in.a.imm else return error.BadOperand;
                    const y = if (in.b == .imm) in.b.imm else 0;
                    const v: u32 = switch (in.op) {
                        .@"and" => x & y,
                        .@"or" => x | y,
                        .xor => x ^ y,
                        else => ~x,
                    };
                    try c.ins("MOV", 1, &.{ c.dst(in), c.src(.{ .imm = v }) });
                },
                .shl => {
                    // (the amount & 31: SHF.W wraps a register's, an immediate's is masked)
                    if (!isReg(in.a) and in.b == .imm) return c.ins("MOV", 1, &.{ c.dst(in), c.src(.{ .imm = in.a.imm << @intCast(in.b.imm & 31) }) });
                    try c.ins(if (in.b == .imm) "SHF.L.U32" else "SHF.L.W.U32", 1, &.{ c.dst(in), try c.reg(in.a), c.shamt(in.b), .rz });
                },
                .shr => {
                    const name = if (in.b == .imm)
                        (if (c.signed(in)) "SHF.R.S32.HI" else "SHF.R.U32.HI")
                    else if (c.signed(in)) "SHF.R.W.S32.HI" else "SHF.R.W.U32.HI";
                    try c.ins(name, 1, &.{ c.dst(in), .rz, c.shamt(in.b), try c.reg(in.a) });
                },
                .bfe => try c.bfe(in),
                .dot4 => {
                    const kind: kir.Dot4 = @enumFromInt(in.aux);
                    const name = switch (kind) {
                        .s8u8 => "IDP.4A.S8.U8",
                        .s8s8 => "IDP.4A.S8.S8",
                        .u8u8 => "IDP.4A.U8.U8",
                    };
                    // (IDP.4A reads registers only: GB206 takes no immediate)
                    try c.ins(name, 1, &.{ c.dst(in), try c.reg(in.a), try c.reg(in.b), try c.reg(in.c) });
                },
                .icmp => try c.cmp(in, .{ .pt = true }, true),
                .fcmp => try c.cmp(in, .{ .pt = true }, true),
                .pand, .por => {
                    // a compare's result read once, right here: its accumulator
                    const a = try c.pred(in.a);
                    const b = try c.pred(in.b);
                    if (try c.cmpAcc(idx, in, a, b)) return;
                    try c.plop(pdst(in), a, b, .{ .pt = true }, if (in.op == .pand) 0xc0 else 0xfc);
                },
                .pnot => try c.plop(pdst(in), try c.pred(in.a), .{ .pt = true }, .{ .pt = true }, 0x0f),
                .fadd, .fsub, .fmul => {
                    const abs_ok = in.op != .fmul;
                    var a = c.fsrcM(in.a, abs_ok);
                    var b = c.fsrcM(in.b, abs_ok);
                    if (in.op == .fsub) b = fnegO(b);
                    if (a != .reg) std.mem.swap(Opd, &a, &b);
                    if (a != .reg) a = try c.reg(in.a);
                    const name = switch (in.op) {
                        .fmul => if (c.ftz()) "FMUL.FTZ" else "FMUL",
                        else => if (c.ftz()) "FADD.FTZ" else "FADD",
                    };
                    try c.ins(name, 1, &.{ c.dst(in), a, b });
                },
                .ffma, .fmad => {
                    var a = c.fsrcNeg(in.a);
                    var b = c.fsrcNeg(in.b);
                    if (a != .reg) std.mem.swap(Opd, &a, &b);
                    if (a != .reg) a = try c.reg(in.a);
                    var cc = c.fsrcNeg(in.c);
                    if (b != .reg and cc != .reg) cc = try c.reg(in.c);
                    try c.ins(if (c.ftz()) "FFMA.FTZ" else "FFMA", 1, &.{ c.dst(in), a, b, cc });
                },
                .hmad => {
                    if (!c.caps.mma) return error.Unsupported;
                    try c.ins("HFMA2", 1, &.{ c.dst(in), try c.reg(in.a), try c.reg(in.b), try c.reg(in.c) });
                },
                .fmin, .fmax => {
                    var a = c.fsrc(in.a);
                    var b = c.fsrc(in.b);
                    if (a != .reg) std.mem.swap(Opd, &a, &b);
                    if (a != .reg) a = try c.reg(in.a);
                    try c.ins(if (c.ftz()) "FMNMX.FTZ" else "FMNMX", 1, &.{ c.dst(in), a, b, .{ .pt = in.op == .fmin } });
                },
                .fabs => try c.ins("LOP3.LUT", 1, &.{ c.dst(in), try c.reg(in.a), .{ .imm = 0x7fffffff }, .rz, .{ .imm = 0xc0 }, .{ .pt = false } }),
                .fneg => try c.ins("LOP3.LUT", 1, &.{ c.dst(in), try c.reg(in.a), .{ .imm = 0x80000000 }, .rz, .{ .imm = 0x3c }, .{ .pt = false } }),
                .ffloor, .fceil, .ftrunc, .frne => {
                    const name: []const u8 = switch (in.op) {
                        .ffloor => if (c.ftz()) "FRND.FTZ.FLOOR" else "FRND.FLOOR",
                        .fceil => if (c.ftz()) "FRND.FTZ.CEIL" else "FRND.CEIL",
                        .ftrunc => if (c.ftz()) "FRND.FTZ.TRUNC" else "FRND.TRUNC",
                        else => if (c.ftz()) "FRND.FTZ" else "FRND",
                    };
                    try c.ins(name, 1, &.{ c.dst(in), c.src(in.a) });
                },
                .frcp, .frsq, .fexp2, .flog2 => {
                    const name: []const u8 = switch (in.op) {
                        .frcp => "MUFU.RCP",
                        .frsq => "MUFU.RSQ",
                        .fexp2 => "MUFU.EX2",
                        else => "MUFU.LG2",
                    };
                    try c.ins(name, 1, &.{ c.dst(in), try c.reg(in.a) });
                },
                .fsin, .fcos => {
                    const t = try c.newV(.r);
                    try c.ins("FMUL.RZ", 1, &.{ R(t), try c.reg(in.a), .{ .imm = @bitCast(@as(f32, 0.15915493667125701904)) } });
                    try c.ins(if (in.op == .fsin) "MUFU.SIN" else "MUFU.COS", 1, &.{ c.dst(in), R(t) });
                },
                .cvt => try c.cvt(idx, in),
                .tid, .gid => {
                    const names = if (in.op == .tid) [3][]const u8{ "SR_TID.X", "SR_TID.Y", "SR_TID.Z" } else [3][]const u8{ "SR_CTAID.X", "SR_CTAID.Y", "SR_CTAID.Z" };
                    if (in.aux > 2) return error.BadOperand;
                    try c.ins("S2R", 1, &.{ c.dst(in), .{ .sreg = names[in.aux] } });
                },
                .gsize => {
                    if (in.aux > 2) return error.BadOperand;
                    try c.ins("LDC", 1, &.{ c.dst(in), .{ .cbuf = nvidia.qmd.CB_GRID + 4 * in.aux } });
                },
                .lane => try c.ins("S2R", 1, &.{ c.dst(in), .{ .sreg = "SR_LANEID" } }),
                .subgroup => try c.ins("MOV", 1, &.{ c.dst(in), .{ .imm = c.gen.warp } }),
                .param => {
                    if (in.aux >= c.k.param_words) return error.BadOperand;
                    try c.ins("LDC", 1, &.{ c.dst(in), .{ .cbuf = paramAt(c.k.bindings, in.aux) } });
                },
                .ld => try c.load(in),
                .st => try c.store(in),
                .atom => try c.atom(in),
                .cas => try c.cas(in),
                .barrier => try c.eff("BAR.SYNC.DEFER_BLOCKING", 0, &.{.{ .imm = 0 }}),
                .shfl => {
                    const mode: kir.Shfl = @enumFromInt(in.aux);
                    const name = switch (mode) {
                        .idx => "SHFL.IDX",
                        .xor => "SHFL.BFLY",
                        .up => "SHFL.UP",
                        .down => "SHFL.DOWN",
                    };
                    const clamp: Opd = if (mode == .up) .rz else .{ .imm = 0x1f };
                    // (up and down by 32 or more give the lane its own value;
                    // SHFL reads the delta's low 5 bits: a register is clamped
                    // to 32, which SHFL reads as 0, an immediate decided here)
                    if ((mode == .up or mode == .down) and in.b == .imm and in.b.imm >= 32)
                        return c.ins("MOV", 1, &.{ c.dst(in), c.src(in.a) });
                    var lane = c.src(in.b);
                    if (lane == .rz) lane = .{ .imm = 0 };
                    if ((mode == .up or mode == .down) and lane == .reg) {
                        const t = try c.newV(.r);
                        try c.ins("VIMNMX.U32", 1, &.{ R(t), lane, .{ .imm = 32 }, .{ .pt = true } });
                        lane = R(t);
                    }
                    const value = try c.reg(in.a);
                    try c.drainIfDivergent();
                    try c.eff(name, 2, &.{ .{ .pt = true }, c.dst(in), value, lane, clamp });
                },
                .vote => {
                    const name = if (@as(kir.Vote, @enumFromInt(in.aux)) == .any) "VOTE.ANY" else "VOTE.ALL";
                    const p = try c.pred(in.a);
                    try c.drainIfDivergent();
                    try c.eff(name, 1, &.{ pdst(in), p });
                },
                .ballot => {
                    // (a warp of 32: words past the first are 0)
                    if (in.aux != 0) return c.ins("MOV", 1, &.{ c.dst(in), .{ .imm = 0 } });
                    const p = try c.pred(in.a);
                    try c.drainIfDivergent();
                    try c.eff("VOTE.ANY", 2, &.{ c.dst(in), .{ .pt = true }, p });
                },
                .fsqrt => try c.sqrtNative(in),
                .tex => try c.texture(in),
                .mma => {
                    if (!c.caps.mma) return error.Unsupported;
                    try c.ins("HMMA.16816.F32", 1, &.{ c.dst(in), try c.reg(in.a), try c.reg(in.b), c.dst(in) });
                },
                .fdiv => return error.Unsupported,
                .@"if", .@"else", .endif, .loop, .brk, .cont, .endloop, .ret => unreachable,
            }
            _ = w;
        }

        /// d = sqrt(x), correctly rounded: ptxas's sqrt.rn. x in [2^-101,
        /// 2^128): MUFU.RSQ and one FFMA correction (Markstein's, with the
        /// fused FFMA); a small x scaled by 2^64 first (exactly) and the root
        /// back by 2^-32; +0 itself; the rest (negative, infinite, NaN) MUFU's
        /// SQRT, a negative denormal (which MUFU flushes to -0) NaN. Under
        /// flushing the input is flushed first. A divergent one between
        /// BSSY/BSYNC.
        fn sqrtNative(c: *Ctx, in: kir.Inst) Error!void {
            const d = c.dst(in);
            var x = try c.reg(in.a);
            if (c.ftz()) {
                const t = try c.newV(.r);
                try c.ins("FADD.FTZ", 1, &.{ R(t), x, .{ .reg = .{ .v = NOV, .neg = true } } });
                x = R(t);
            }
            const done = c.label();
            const slow = c.label();
            const special = c.label();
            var bar: ?u8 = null;
            if (c.guard != .none) return error.Unsupported;
            if (!c.uniformArg(in.a) and c.nobar == 0) {
                if (c.depth >= MAX_DEPTH) return tooBig("nesting past MAX_DEPTH");
                bar = c.depth;
                c.depth += 1;
                c.w.stats.bssy += 1;
                try c.eff("BSSY.RECONVERGENT", 0, &.{ .{ .bar = bar.? }, .{ .label = done } });
            }
            const off = try c.newV(.r);
            const p = try c.newV(.p);
            const P = Opd{ .pred = .{ .v = p } };
            try c.ins("IADD", 1, &.{ R(off), x, .{ .imm = 0xf300_0000 } });
            try c.ins("ISETP.GT.U32.AND", 2, &.{ P, .{ .pt = true }, R(off), .{ .imm = 0x727f_ffff }, .{ .pt = true } });
            try c.bra(P, slow);
            try c.rsqStep(d, x);
            try c.bra(.none, done);
            try c.at(slow);
            const q = try c.newV(.p);
            const Q = Opd{ .pred = .{ .v = q } };
            try c.ins("ISETP.GE.U32.AND", 2, &.{ Q, .{ .pt = true }, x, .{ .imm = 0x0d00_0000 }, .{ .pt = true } });
            try c.bra(Q, special);
            const z = try c.newV(.p);
            const Z = Opd{ .pred = .{ .v = z } };
            try c.ins("ISETP.EQ.U32.AND", 2, &.{ Z, .{ .pt = true }, x, .rz, .{ .pt = true } });
            var m = MI{ .op = "MOV", .nd = 1, .n = 2, .guard = Z };
            m.o[0] = d;
            m.o[1] = .rz;
            try c.put(m);
            try c.bra(Z, done);
            const t = try c.newV(.r);
            try c.ins("FMUL", 1, &.{ R(t), x, .{ .imm = 0x5f80_0000 } }); // 2^64
            try c.rsqStep(d, R(t));
            try c.ins("FMUL", 1, &.{ d, d, .{ .imm = 0x2f80_0000 } }); // 2^-32
            try c.bra(.none, done);
            try c.at(special);
            // (x read before d is written: d may be x)
            if (c.ftz()) {
                try c.ins("MUFU.SQRT", 1, &.{ d, x });
            } else {
                const n = try c.newV(.p);
                const N = Opd{ .pred = .{ .v = n } };
                try c.ins("ISETP.GT.U32.AND", 2, &.{ N, .{ .pt = true }, x, .{ .imm = 0x8000_0000 }, .{ .pt = true } });
                try c.ins("MUFU.SQRT", 1, &.{ d, x });
                var nan = MI{ .op = "MOV", .nd = 1, .n = 2, .guard = N };
                nan.o[0] = d;
                nan.o[1] = .{ .imm = 0x7fff_ffff };
                try c.put(nan);
            }
            try c.at(done);
            if (bar) |b| {
                try c.eff("BSYNC.RECONVERGENT", 0, &.{.{ .bar = b }});
                c.depth -= 1;
            }
        }

        /// d = x * rsq(x), corrected once: s = x*r, h = r/2, d = fma(fma(-s,
        /// s, x), h, s).
        fn rsqStep(c: *Ctx, d: Opd, x: Opd) Error!void {
            const r0 = try c.newV(.r);
            const s0 = try c.newV(.r);
            const h = try c.newV(.r);
            const e = try c.newV(.r);
            try c.ins("MUFU.RSQ", 1, &.{ R(r0), x });
            try c.ins("FMUL", 1, &.{ R(s0), x, R(r0) });
            try c.ins("FMUL", 1, &.{ R(h), R(r0), .{ .imm = 0x3f00_0000 } });
            try c.ins("FFMA", 1, &.{ R(e), .{ .reg = .{ .v = s0, .neg = true } }, R(s0), x });
            try c.ins("FFMA", 1, &.{ d, R(e), R(h), R(s0) });
        }

        /// A SHFL or VOTE not in uniform control flow, made safe on the
        /// hardware as ptxas makes __shfl_sync(__activemask(), ..): the lanes
        /// here are the active mask (VOTE.ANY R, PT, PT), and WARPSYNC on it
        /// has them converged before the collective. A branch to the next
        /// instruction first drains (as sm120_sched drains at every branch):
        /// the collective's lanes may wait while the warp's other path runs
        /// (sm120_emu runs it so), and nothing of theirs may be pending then.
        fn drainIfDivergent(c: *Ctx) Error!void {
            if (c.nobar > 0) c.w.stats.nobar_collectives += 1;
            if (c.div_depth == 0) return;
            c.w.stats.div_collectives += 1;
            // (sm_75, NAK's way: the collective where it stands, among the
            // lanes the region's convergence barrier keeps together)
            if (!c.gen.ptxas_sync) return;
            const next = c.label();
            try c.bra(.none, next);
            try c.at(next);
            const mask = try c.newV(.r);
            try c.eff("VOTE.ANY", 2, &.{ R(mask), .{ .pt = true }, .{ .pt = true } });
            try c.eff("WARPSYNC", 0, &.{R(mask)});
        }

        fn iadd(c: *Ctx, d: Opd, a0: kir.Arg, b0: kir.Arg, idx: usize) Error!void {
            var a = a0;
            var b = b0;
            if (!isReg(a)) std.mem.swap(kir.Arg, &a, &b);
            if (!isReg(a)) return c.ins("MOV", 1, &.{ d, c.src(.{ .imm = a.imm +% b.imm }) });
            // shl(x, k) + y, the shift read only here: LEA
            for ([_]struct { s: kir.Arg, o: kir.Arg }{ .{ .s = a, .o = b }, .{ .s = b, .o = a } }) |p| {
                if (!isReg(p.s)) continue;
                const dv = c.foldable(vOf(p.s), idx) orelse continue;
                const din = c.w.insts[dv];
                if (din.op != .shl or din.b != .imm or din.b.imm == 0 or din.b.imm > 31 or !isReg(din.a)) continue;
                if (!isReg(p.o) and p.o != .imm) continue;
                try c.ins("LEA", 1, &.{ d, R(vOf(din.a)), try c.reg(p.o), .{ .imm = din.b.imm } });
                return;
            }
            try c.ins("IADD", 1, &.{ d, c.src(a), c.src(b) });
        }

        fn shamt(c: *Ctx, b: kir.Arg) Opd {
            return switch (b) {
                .imm => |x| if (x & 31 == 0) .rz else .{ .imm = x & 31 },
                .reg => c.src(b),
            };
        }

        /// One LOP3 for a tree's leaves: leaf i in slot i (a, b, c), the
        /// immediate moved to b (the only slot that takes one), a constant
        /// tree a MOV.
        fn lop3(c: *Ctx, d: Opd, t: *const Lop, lut0: u8) Error!void {
            var leaf = [3]kir.Arg{ .{ .imm = 0 }, .{ .imm = 0 }, .{ .imm = 0 } };
            for (t.leaf[0..t.n], 0..) |x, i| leaf[i] = x;
            var lut = lut0;
            var all_imm = true;
            for (leaf[0..t.n]) |x| {
                if (x != .imm) all_imm = false;
            }
            if (all_imm) {
                // (evaluate the table over the constants, bit by bit)
                var v: u32 = 0;
                for (0..32) |bit| {
                    var k: u8 = 0;
                    for (0..3) |i| {
                        if ((leaf[i].imm >> @intCast(bit)) & 1 != 0) k |= @as(u8, 4) >> @intCast(i);
                    }
                    if ((lut >> @intCast(k)) & 1 != 0) v |= @as(u32, 1) << @intCast(bit);
                }
                return c.ins("MOV", 1, &.{ d, c.src(.{ .imm = v }) });
            }
            // the immediate (at most one, not zero) to slot 1
            for (0..3) |i| {
                if (i != 1 and leaf[i] == .imm and leaf[i].imm != 0) {
                    std.mem.swap(kir.Arg, &leaf[i], &leaf[1]);
                    lut = permuteLut(lut, @intCast(i), 1);
                    break;
                }
            }
            const sa = c.src(leaf[0]);
            const sb = c.src(leaf[1]);
            const sc = c.src(leaf[2]);
            try c.ins("LOP3.LUT", 1, &.{ d, sa, sb, sc, .{ .imm = lut }, .{ .pt = false } });
        }

        fn plop(c: *Ctx, d: Opd, a: Opd, b: Opd, cc: Opd, lut: u8) Error!void {
            try c.ins("PLOP3.LUT", 2, &.{ d, .{ .pt = true }, a, b, cc, .{ .imm = lut }, .{ .imm = 0 } });
        }

        fn bfe(c: *Ctx, in: kir.Inst) Error!void {
            const sgn = c.signed(in);
            const d = c.dst(in);
            if (in.b == .imm and in.c == .imm) {
                const off = in.b.imm & 31;
                const len = in.c.imm;
                if (len == 0) return c.ins("MOV", 1, &.{ d, .rz });
                const a = try c.reg(in.a);
                if (len >= 32 or off + len >= 32) {
                    // to the top: a shift
                    if (off == 0 and len >= 32) return c.ins("MOV", 1, &.{ d, a });
                    return c.ins(if (sgn) "SHF.R.S32.HI" else "SHF.R.U32.HI", 1, &.{ d, .rz, .{ .imm = off }, a });
                }
                // bytes and halves: PRMT
                if (off % 8 == 0 and (len == 8 or (len == 16 and off % 16 == 0))) {
                    const k = off / 8;
                    const sext8 = [4]u32{ 0x8880, 0x9991, 0xaaa2, 0xbbb3 };
                    const sel: u32 = if (len == 8)
                        (if (sgn) sext8[k] else 0x4440 | k)
                    else if (sgn)
                        (if (k == 0) @as(u32, 0x9910) else 0xbb32)
                    else
                        (if (k == 0) @as(u32, 0x4410) else 0x4432);
                    return c.ins("PRMT", 1, &.{ d, a, .{ .imm = sel }, .rz });
                }
                if (!sgn) {
                    if (off == 0) return c.ins("LOP3.LUT", 1, &.{ d, a, .{ .imm = (@as(u32, 1) << @intCast(len)) - 1 }, .rz, .{ .imm = 0xc0 }, .{ .pt = false } });
                    const t = try c.newV(.r);
                    try c.ins("SHF.R.U32.HI", 1, &.{ R(t), .rz, .{ .imm = off }, a });
                    return c.ins("LOP3.LUT", 1, &.{ d, R(t), .{ .imm = (@as(u32, 1) << @intCast(len)) - 1 }, .rz, .{ .imm = 0xc0 }, .{ .pt = false } });
                }
                const t = try c.newV(.r);
                try c.ins("SHF.L.U32", 1, &.{ R(t), a, .{ .imm = 32 - off - len }, .rz });
                return c.ins("SHF.R.S32.HI", 1, &.{ d, .rz, .{ .imm = 32 - len }, R(t) });
            }
            // registers: off = b & 31, w = min(c, 32 - off); the field shifted
            // to the top and back (arithmetically for i32), 0 when w is 0
            const a = try c.reg(in.a);
            const off = try c.newV(.r);
            if (in.b == .imm) {
                try c.ins("MOV", 1, &.{ R(off), c.src(.{ .imm = in.b.imm & 31 }) });
            } else try c.ins("LOP3.LUT", 1, &.{ R(off), c.src(in.b), .{ .imm = 31 }, .rz, .{ .imm = 0xc0 }, .{ .pt = false } });
            const x = try c.newV(.r);
            try c.ins("SHF.R.U32.HI", 1, &.{ R(x), .rz, R(off), a });
            const room = try c.newV(.r);
            try c.ins("IADD", 1, &.{ R(room), negR(R(off)), .{ .imm = 32 } });
            const wv = try c.newV(.r);
            try c.ins("VIMNMX.U32", 1, &.{ R(wv), R(room), c.src(in.c), .{ .pt = true } });
            const s = try c.newV(.r);
            try c.ins("IADD", 1, &.{ R(s), negR(R(wv)), .{ .imm = 32 } });
            const y = try c.newV(.r);
            try c.ins("SHF.L.U32", 1, &.{ R(y), R(x), R(s), .rz });
            const z = try c.newV(.r);
            try c.ins(if (sgn) "SHF.R.S32.HI" else "SHF.R.U32.HI", 1, &.{ R(z), .rz, R(s), R(y) });
            const p = try c.newV(.p);
            try c.ins("ISETP.EQ.U32.AND", 2, &.{ .{ .pred = .{ .v = p } }, .{ .pt = true }, R(wv), .rz, .{ .pt = true } });
            try c.ins("SEL", 1, &.{ d, .rz, R(z), .{ .pred = .{ .v = p } } });
        }

        fn cmpName(cc: kir.Cmp, float: bool, sgn: bool, fz: bool, acc_or: bool) []const u8 {
            const T = struct {
                fn n(comptime pre: []const u8, comptime suf: []const u8) [6][]const u8 {
                    return .{ pre ++ ".EQ" ++ suf, pre ++ ".NE" ++ suf, pre ++ ".LT" ++ suf, pre ++ ".LE" ++ suf, pre ++ ".GT" ++ suf, pre ++ ".GE" ++ suf };
                }
            };
            const i = @intFromEnum(cc);
            if (float) {
                // (ne is unordered: true for NaN)
                const F = if (acc_or) (if (fz) [6][]const u8{ "FSETP.EQ.FTZ.OR", "FSETP.NEU.FTZ.OR", "FSETP.LT.FTZ.OR", "FSETP.LE.FTZ.OR", "FSETP.GT.FTZ.OR", "FSETP.GE.FTZ.OR" } else [6][]const u8{ "FSETP.EQ.OR", "FSETP.NEU.OR", "FSETP.LT.OR", "FSETP.LE.OR", "FSETP.GT.OR", "FSETP.GE.OR" }) else (if (fz) [6][]const u8{ "FSETP.EQ.FTZ.AND", "FSETP.NEU.FTZ.AND", "FSETP.LT.FTZ.AND", "FSETP.LE.FTZ.AND", "FSETP.GT.FTZ.AND", "FSETP.GE.FTZ.AND" } else [6][]const u8{ "FSETP.EQ.AND", "FSETP.NEU.AND", "FSETP.LT.AND", "FSETP.LE.AND", "FSETP.GT.AND", "FSETP.GE.AND" });
                return F[i];
            }
            const I = if (acc_or) (if (sgn) T.n("ISETP", ".OR") else T.n("ISETP", ".U32.OR")) else (if (sgn) T.n("ISETP", ".AND") else T.n("ISETP", ".U32.AND"));
            return I[i];
        }

        fn mirror(cc: kir.Cmp) kir.Cmp {
            return switch (cc) {
                .lt => .gt,
                .le => .ge,
                .gt => .lt,
                .ge => .le,
                else => cc,
            };
        }

        /// d = a cmp b (and-ed or or-ed with `acc`).
        fn cmpInto(c: *Ctx, in: kir.Inst, d: Opd, acc: Opd, and_: bool) Error!void {
            const float = in.op == .fcmp;
            var how: kir.Cmp = @enumFromInt(in.aux);
            var a = if (float) c.fsrc(in.a) else c.src(in.a);
            var b = if (float) c.fsrc(in.b) else c.src(in.b);
            if (a != .reg and b == .reg) {
                std.mem.swap(Opd, &a, &b);
                how = mirror(how);
            }
            if (a != .reg) a = try c.reg(if (in.a == .imm) in.a else in.b);
            const name = cmpName(how, float, c.signed(in), c.ftz(), !and_);
            try c.ins(name, 2, &.{ d, .{ .pt = true }, a, b, acc });
        }

        fn cmp(c: *Ctx, in: kir.Inst, acc: Opd, and_: bool) Error!void {
            try c.cmpInto(in, pdst(in), acc, and_);
        }

        /// pand/por of a compare's single-use result: the compare with it as
        /// accumulator. True when done.
        fn cmpAcc(c: *Ctx, idx: usize, in: kir.Inst, a: Opd, b: Opd) Error!bool {
            const pairs = [_]struct { x: kir.Arg, other: Opd, xo: Opd }{ .{ .x = in.b, .other = a, .xo = b }, .{ .x = in.a, .other = b, .xo = a } };
            for (pairs) |p| {
                if (!isReg(p.x) or p.xo != .pred or p.xo.pred.not) continue;
                const dv = c.foldable(vOf(p.x), idx) orelse continue;
                const din = c.w.insts[dv];
                if (din.op != .icmp and din.op != .fcmp) continue;
                // (it must be the instruction just lowered: the last one)
                const w = c.w;
                if (w.n_mi == 0) continue;
                const last = &w.mi[w.n_mi - 1];
                if (last.kind != .inst or last.nd != 2 or last.o[0] != .pred or last.o[0].pred.v != vOf(p.x)) continue;
                if (last.o[4] != .pt or !last.o[4].pt) continue;
                if (last.guard != .none or c.guard != .none) continue;
                if (p.other == .pred and p.other.pred.v == vOf(p.x)) continue;
                // the compare again, writing the and/or into this result
                w.n_mi -= 1;
                try c.cmpInto(din, pdst(in), p.other, in.op == .pand);
                return true;
            }
            return false;
        }

        fn cvt(c: *Ctx, idx: usize, in: kir.Inst) Error!void {
            const cv: kir.Cvt = @bitCast(in.aux);
            const d = c.dst(in);
            const from = cv.from;
            const to = cv.to;
            const intTy = struct {
                fn is(t: kir.Ty) bool {
                    return t == .u32 or t == .i32;
                }
            };
            if (from == .f32 and intTy.is(to)) {
                const u = to == .u32;
                const fz = c.ftz();
                // (.NTZ: NaN to 0, as ptxas has every cvt to an integer;
                // without it the RTX gives NaN as 0x80000000, signed or not)
                const name: []const u8 = switch (cv.round) {
                    .rz => if (u) (if (fz) "F2I.FTZ.U32.TRUNC.NTZ" else "F2I.U32.TRUNC.NTZ") else (if (fz) "F2I.FTZ.TRUNC.NTZ" else "F2I.TRUNC.NTZ"),
                    .rd => if (u) (if (fz) "F2I.FTZ.U32.FLOOR.NTZ" else "F2I.U32.FLOOR.NTZ") else (if (fz) "F2I.FTZ.FLOOR.NTZ" else "F2I.FLOOR.NTZ"),
                    .ru => if (u) (if (fz) "F2I.FTZ.U32.CEIL.NTZ" else "F2I.U32.CEIL.NTZ") else (if (fz) "F2I.FTZ.CEIL.NTZ" else "F2I.CEIL.NTZ"),
                    .rne => if (u) (if (fz) "F2I.FTZ.U32.NTZ" else "F2I.U32.NTZ") else (if (fz) "F2I.FTZ.NTZ" else "F2I.NTZ"),
                };
                return c.ins(name, 1, &.{ d, c.fsrc(in.a) });
            }
            if (intTy.is(from) and to == .f32) {
                const u = from == .u32;
                if (cv.round == .rne and c.gen.i2fp) return c.ins(if (u) "I2FP.F32.U32" else "I2FP.F32.S32", 1, &.{ d, try c.reg(in.a) });
                const name: []const u8 = switch (cv.round) {
                    .rz => if (u) "I2F.U32.RZ" else "I2F.RZ",
                    .rd => if (u) "I2F.U32.RM" else "I2F.RM",
                    .ru => if (u) "I2F.U32.RP" else "I2F.RP",
                    .rne => if (u) "I2F.U32" else "I2F",
                };
                return c.ins(name, 1, &.{ d, try c.reg(in.a) });
            }
            if (from == .f32 and to == .f16) {
                if (cv.round == .rne and c.gen.f2fp) return c.ins("F2FP.F16.F32.PACK_AB", 1, &.{ d, .rz, try c.reg(in.a) });
                const fz = c.ftz();
                const name: []const u8 = switch (cv.round) {
                    .rz => if (fz) "F2F.FTZ.F16.F32.RZ" else "F2F.F16.F32.RZ",
                    .rd => if (fz) "F2F.FTZ.F16.F32.RM" else "F2F.F16.F32.RM",
                    .ru => if (fz) "F2F.FTZ.F16.F32.RP" else "F2F.F16.F32.RP",
                    // (before sm_80: F2F rounds to nearest even by default)
                    .rne => if (fz) "F2F.FTZ.F16.F32" else "F2F.F16.F32",
                };
                return c.ins(name, 1, &.{ d, try c.reg(in.a) });
            }
            if (from == .f16 and to == .f32) {
                // the half where it is: shr(w, 16) read here reads w's high half
                var o = try c.reg(in.a);
                var half: u2 = 1;
                // (through a mov to f16, and a shift right by 16: the high half)
                var at_ix = idx;
                var cur = in.a;
                var hops: usize = 0;
                while (isReg(cur) and hops < 4) : (hops += 1) {
                    const dv = c.foldable(vOf(cur), at_ix) orelse break;
                    const din = c.w.insts[dv];
                    if (din.op == .mov and isReg(din.a) and c.w.tys[vOf(din.a)] != .pred) {
                        o = R(vOf(din.a));
                        cur = din.a;
                        at_ix = dv;
                        continue;
                    }
                    if (half == 1 and din.op == .shr and din.b == .imm and din.b.imm == 16 and isReg(din.a) and c.opTy(din) == .u32) {
                        o = R(vOf(din.a));
                        half = 2;
                        cur = din.a;
                        at_ix = dv;
                        continue;
                    }
                    break;
                }
                if (o == .reg) o.reg.half = half;
                // (an f16 is never flushed: its denormals are normal f32s)
                return c.ins("HADD2.F32", 1, &.{ d, .{ .reg = .{ .v = NOV, .neg = true } }, o });
            }
            if (intTy.is(from) and intTy.is(to)) return c.ins("MOV", 1, &.{ d, c.src(in.a) });
            if (from == .f32 and to == .f32) {
                const name: []const u8 = switch (cv.round) {
                    .rne => "FRND",
                    .rz => "FRND.TRUNC",
                    .rd => "FRND.FLOOR",
                    .ru => "FRND.CEIL",
                };
                return c.ins(name, 1, &.{ d, c.src(in.a) });
            }
            return error.Unsupported;
        }

        // ── Memory ──────────────────────────────────────────────────────────

        fn forget(c: *Ctx, v: u16) void {
            var i: usize = 0;
            while (i < c.n_addrs) {
                if (c.addrs[i].a == v) {
                    c.addrs[i] = c.addrs[c.n_addrs - 1];
                    c.n_addrs -= 1;
                } else i += 1;
            }
        }

        /// A global address: desc[UR4][pair.64+off].
        fn gaddr(c: *Ctx, m: kir.Mem, a: kir.Arg) Error!Opd {
            const b = m.binding;
            const base = c.base[b];
            if (base == NOV) return error.BadBinding;
            const imm: i64 = m.imm;
            if (a == .imm) {
                const off = imm + a.imm;
                if (off < (1 << 23)) return .{ .mem = .{ .base = base, .wide = true, .desc = c.gen.desc, .off = @intCast(off) } };
                const t = try c.newV(.r);
                try c.ins("MOV", 1, &.{ R(t), .{ .imm = a.imm } });
                const p = try c.newRun(2);
                try c.ins("IMAD.WIDE.U32", 1, &.{ R(p), R(t), .{ .imm = 1 }, R(base) });
                return .{ .mem = .{ .base = p, .wide = true, .desc = c.gen.desc, .off = @intCast(imm) } };
            }
            var x = vOf(a);
            var scale: u32 = 1;
            // a = x * k or x << k, x and a written once: the scale in the IMAD
            if (x < c.nv_kir and c.w.writes[x] == 1) {
                const d = c.w.def_at[x];
                const din = c.w.insts[d];
                if ((din.op == .imul or din.op == .shl) and isReg(din.a) and din.b == .imm and c.w.writes[vOf(din.a)] == 1) {
                    const k = if (din.op == .imul) din.b.imm else if (din.b.imm < 32) @as(u32, 1) << @intCast(din.b.imm) else 0;
                    if (k != 0) {
                        x = vOf(din.a);
                        scale = k;
                    }
                }
            }
            for (c.addrs[0..c.n_addrs]) |e| {
                if (e.b == b and e.a == x and e.scale == scale) return .{ .mem = .{ .base = e.pair, .wide = true, .desc = c.gen.desc, .off = @intCast(imm) } };
            }
            // (pure arithmetic: made unguarded in a predicated region, so the
            // address serves after it too)
            const p = try c.newRun(2);
            var mw = MI{ .op = "IMAD.WIDE.U32", .nd = 1, .n = 4 };
            mw.o[0] = R(p);
            mw.o[1] = R(x);
            mw.o[2] = .{ .imm = scale };
            mw.o[3] = R(base);
            try c.putG(mw, false);
            if (c.n_addrs < c.addrs.len) {
                c.addrs[c.n_addrs] = .{ .b = b, .a = x, .scale = scale, .pair = p, .depth = c.rdepth };
                c.n_addrs += 1;
            }
            return .{ .mem = .{ .base = p, .wide = true, .desc = c.gen.desc, .off = @intCast(imm) } };
        }

        fn saddr(c: *Ctx, m: kir.Mem, a: kir.Arg) Error!Opd {
            const off: i64 = @as(i64, m.imm) + c.gen.shared_base;
            if (a == .imm) return .{ .mem = .{ .off = @intCast(off + a.imm) } };
            return .{ .mem = .{ .base = vOf(a), .off = @intCast(off) } };
        }

        /// sizeName with the system scope after the size (sm_75's global
        /// memory: its scope is a field of its own, and ptxas names SYS).
        fn sizeNameSys(comptime pre: []const u8, m: kir.Mem) []const u8 {
            return switch (m.width_log2) {
                3 => if (m.signed) pre ++ ".S8.SYS" else pre ++ ".U8.SYS",
                4 => if (m.signed) pre ++ ".S16.SYS" else pre ++ ".U16.SYS",
                6 => pre ++ ".64.SYS",
                7 => pre ++ ".128.SYS",
                else => pre ++ ".SYS",
            };
        }

        fn sizeName(comptime pre: []const u8, m: kir.Mem) []const u8 {
            return switch (m.width_log2) {
                3 => if (m.signed) pre ++ ".S8" else pre ++ ".U8",
                4 => if (m.signed) pre ++ ".S16" else pre ++ ".U16",
                6 => pre ++ ".64",
                7 => pre ++ ".128",
                else => pre,
            };
        }

        // ── A graphics stage's inputs and outputs (Stage) ───────────────────

        fn isStageIO(c: *const Ctx, m: kir.Mem) bool {
            return c.opts.stage != .compute and m.space == .global and m.binding == c.opts.stage_io;
        }

        /// A pixel program's outputs: a register each, 0 from the start, kept
        /// to the end (stageLive) and copied at each EXIT (emitText) to where
        /// NAK leaves them (`outreg`): the four channels of each target the
        /// program stores to at all, packed in the targets' order (a channel
        /// never stored is 0: the header names whole targets, as NAK's does),
        /// then the sample mask's register (never written here), then the
        /// depth's.
        fn stageOutputs(c: *Ctx) Error!void {
            const w = c.w;
            w.outv = @splat(NOV);
            w.outreg = @splat(0);
            if (c.opts.stage != .pixel) return;
            var targets: u8 = 0;
            var depth = false;
            for (c.insts()) |in| {
                if (in.op != .st) continue;
                const m: kir.Mem = @bitCast(in.aux);
                if (!c.isStageIO(m) or m.imm < OUT_AT or m.imm >= KILL_AT) continue;
                const r = (m.imm - OUT_AT) / 4;
                if (r >= MAX_OUTPUTS) return error.Unsupported;
                if (r == DEPTH_OUT) depth = true else targets |= @as(u8, 1) << @intCast(r / 4);
            }
            var next: u8 = 0;
            for (0..8) |t| {
                if ((targets >> @intCast(t)) & 1 == 0) continue;
                for (0..4) |ch| {
                    const v = try c.newV(.r);
                    w.outv[4 * t + ch] = v;
                    w.outreg[4 * t + ch] = next;
                    next += 1;
                    try c.eff("MOV", 1, &.{ R(v), .rz });
                }
            }
            if (depth) {
                const v = try c.newV(.r);
                w.outv[DEPTH_OUT] = v;
                w.outreg[DEPTH_OUT] = next + 1;
                try c.eff("MOV", 1, &.{ R(v), .rz });
            }
        }

        fn stageLoad(c: *Ctx, in: kir.Inst, m: kir.Mem) Error!void {
            if (m.width_log2 != 5 or isReg(in.a)) return error.Unsupported;
            const addr: u32 = m.imm + switch (in.a) {
                .imm => |x| x,
                else => 0,
            };
            const flat = addr & FLAT != 0;
            switch (c.opts.stage) {
                .vertex => try c.ins("ALD", 1, &.{ c.dst(in), .{ .attr = addr & ~FLAT } }),
                .pixel => try c.ins(if (flat) "IPA.CONSTANT" else "IPA.PASS", 1, &.{ c.dst(in), .{ .attr = addr & ~FLAT } }),
                .compute => unreachable,
            }
        }

        /// A hardware sample: TEX.B.LZ (.DC: a comparison), NAK's operands
        /// on sm_120: Ra the coordinates' pair (KIR's b, b + 1), Rb the
        /// handle and then the reference (b + 2), the four channels into
        /// the destination's run of four (red and green from Rd0, blue and
        /// alpha from Rd1). Level zero of the header: no derivatives, so a
        /// helper lane's sample matters to nothing. A graphics stage's
        /// alone (a compute launch has no texture pools). A fetch
        /// (Tex.fetch): TLD.B.LZ, the same operands with the integers.
        fn texture(c: *Ctx, in: kir.Inst) Error!void {
            if (c.opts.stage == .compute) return error.Unsupported;
            const t: kir.Tex = @bitCast(in.aux);
            const xy = vOf(in.b);
            const d = @intFromEnum(in.dst);
            const hb = try c.newRun(if (t.compare) 2 else 1);
            try c.ins("MOV", 1, &.{ R(hb), c.src(in.a) });
            if (t.compare) try c.ins("MOV", 1, &.{ R(hb + 1), c.src(.{ .reg = @enumFromInt(xy + 2) }) });
            const name = if (t.fetch) "TLD.B.LZ" else if (t.compare) "TEX.B.LZ.DC" else "TEX.B.LZ";
            try c.ins(name, 2, &.{ R(d + 2), R(d), R(xy), R(hb), .{ .sreg = "2D" } });
        }

        fn stageStore(c: *Ctx, in: kir.Inst, m: kir.Mem) Error!void {
            if (m.width_log2 != 5 or isReg(in.a)) return error.Unsupported;
            const addr: u32 = m.imm + switch (in.a) {
                .imm => |x| x,
                else => 0,
            };
            switch (c.opts.stage) {
                .vertex => try c.eff("AST", 0, &.{ .{ .attr = addr }, try c.reg(in.b) }),
                .pixel => {
                    if (addr >= KILL_AT) return c.eff("KILL", 0, &.{});
                    if (addr < OUT_AT) return error.Unsupported;
                    try c.eff("MOV", 1, &.{ R(c.w.outv[(addr - OUT_AT) / 4]), c.src(in.b) });
                },
                .compute => unreachable,
            }
        }

        /// The outputs live to the program's end: nothing else takes their
        /// registers, whichever EXIT a thread leaves by.
        fn stageLive(c: *Ctx) void {
            const w = c.w;
            if (c.opts.stage != .pixel) return;
            for (w.outv) |v| {
                if (v == NOV) continue;
                if (w.first[v] == std.math.maxInt(u32)) w.first[v] = 0;
                w.last[v] = @intCast(w.n_mi);
            }
        }

        /// What the program loads and stores, from its live instructions.
        fn stageIO(c: *Ctx) void {
            const w = c.w;
            w.io = .{};
            if (c.opts.stage == .compute) return;
            for (w.mi[0..w.n_mi]) |*m| {
                if (m.kind != .inst) continue;
                if (std.mem.eql(u8, m.op, "KILL")) w.io.kills = true;
                for (m.o[0..m.n]) |o| {
                    if (o != .attr) continue;
                    if (std.mem.startsWith(u8, m.op, "AST")) {
                        StageIO.add(&w.io.stores, o.attr);
                    } else {
                        StageIO.add(&w.io.loads, o.attr);
                        if (std.mem.eql(u8, m.op, "IPA.CONSTANT")) StageIO.add(&w.io.flat, o.attr);
                    }
                }
            }
            for (w.outv[0..DEPTH_OUT], 0..) |v, r| {
                if (v != NOV) w.io.outputs |= @as(u32, 1) << @intCast(r);
            }
            w.io.depth = w.outv[DEPTH_OUT] != NOV;
        }

        /// The highest general register allocated.
        fn topRegister(c: *const Ctx) u8 {
            const w = c.w;
            var top: u8 = 0;
            for (0..w.nv) |vi| {
                if (w.lead[vi] != vi or w.first[vi] == std.math.maxInt(u32)) continue;
                if ((w.cls[vi] == .p and !w.spilled[vi]) or w.cls[vi] == .u) continue;
                const sz: u8 = if (w.cls[vi] == .p) 1 else w.size[vi];
                top = @max(top, w.phys[vi] + sz - 1);
            }
            return top;
        }

        fn load(c: *Ctx, in: kir.Inst) Error!void {
            const m: kir.Mem = @bitCast(in.aux);
            if (c.isStageIO(m)) return c.stageLoad(in, m);
            if (m.width_log2 < 3) return error.BadOperand;
            if (try c.bankLoad(in, m)) return;
            if (m.space == .global) {
                const ad = try c.gaddr(m, in.a);
                // A pixel program's helper lanes (a 2x2 quad's pixels the
                // triangle does not cover, along its edges) do no global
                // load on the RTX's 3D engine: the register keeps what an
                // earlier warp left there. Unigine Superposition's light
                // loop, whose count is a uniform, then ran for ever on the
                // edge of its screen quad (the RTX hung, 20 s, until
                // Windows reset it; one triangle past the target's edges
                // never did). So the destination is 0 first, each register
                // of a 64- or 128-bit load's: what a helper lane reads (its
                // results only feed derivatives).
                if (c.opts.stage == .pixel) {
                    const d = @intFromEnum(in.dst);
                    for (0..vecWidth(in) orelse 1) |j| try c.eff("MOV", 1, &.{ R(d + @as(u16, @intCast(j))), .rz });
                }
                try c.ins(if (c.gen.global_sys) sizeNameSys("LDG.E", m) else sizeName("LDG.E", m), 1, &.{ c.dst(in), ad });
                if (c.opts.stage == .pixel and c.w.uniform[@intFromEnum(in.dst)]) try c.helpersGet(in, ad);
            } else {
                const ad = try c.saddr(m, in.a);
                try c.ins(sizeName("LDS", m), 1, &.{ c.dst(in), ad });
            }
        }

        /// A graphics stage's load from Options.uni_bank's binding at a fixed
        /// place in its first 32 KiB (LDC's offset is 16 bits, signed): LDC
        /// c[0x1][..] (a 128-bit one two LDC.64), the constant cache's,
        /// which every lane of a warp reads at once and helper lanes too.
        /// Superposition's composite pass made 1,055 LDG (its constants and
        /// its textures' descriptor words, again for each of 72 samples),
        /// each a load from memory per pixel. False: not such a load.
        fn bankLoad(c: *Ctx, in: kir.Inst, m: kir.Mem) Error!bool {
            if (c.opts.stage == .compute or m.space != .global or m.binding != c.opts.uni_bank or in.a != .imm) return false;
            const off: i64 = @as(i64, m.imm) + in.a.imm;
            const bytes: i64 = @as(i64, 1) << @intCast(m.width_log2 - 3);
            if (off < 0 or off + bytes > 0x8000 or m.width_log2 < 5 or @rem(off, @min(bytes, 8)) != 0) return false;
            const place: u32 = @intCast(off);
            const d = @intFromEnum(in.dst);
            const bank: u32 = 1 << 24;
            switch (m.width_log2) {
                5 => try c.ins("LDC", 1, &.{ c.dst(in), .{ .cbuf = bank | place } }),
                6 => try c.ins("LDC.64", 1, &.{ c.dst(in), .{ .cbuf = bank | place } }),
                7 => {
                    try c.ins("LDC.64", 1, &.{ R(d), .{ .cbuf = bank | place } });
                    try c.ins("LDC.64", 1, &.{ R(d + 2), .{ .cbuf = bank | (place + 8) } });
                },
                else => return false,
            }
            c.w.bank1 = @max(c.w.bank1, place + @as(u32, @intCast(bytes)));
            return true;
        }

        /// A pixel program's uniform global load (its address the same in
        /// every lane, so the analysis takes its value as uniform) made so
        /// for the helper lanes too: they load nothing (`load`), so a
        /// uniform's 0 sent them the other way at an if or out of a loop on
        /// it while the pixels went on: the region not reconverged (taken as
        /// uniform), a derivative there read a helper that never ran it
        /// (Unigine's materials under an if on a constant: their quads on a
        /// triangle's edge read the wrong level), and a loop with a
        /// derivative in it hung the RTX. So each lane learns whether its
        /// load landed (the first word loaded again over a 1: a helper keeps
        /// 0 and 1, a pixel the word twice), the warp picks a lane whose did
        /// (VOTE, FLO), and every lane takes the value from it (SHFL.IDX):
        /// a lane demoted by a discard since is a helper here too.
        fn helpersGet(c: *Ctx, in: kir.Inst, ad: Opd) Error!void {
            const d = @intFromEnum(in.dst);
            const again = try c.newV(.r);
            try c.eff("MOV", 1, &.{ R(again), .{ .imm = 1 } });
            try c.ins("LDG.E", 1, &.{ R(again), ad });
            const p = try c.newV(.p);
            try c.ins("ISETP.EQ.U32.AND", 2, &.{ .{ .pred = .{ .v = p } }, .{ .pt = true }, R(d), R(again), .{ .pt = true } });
            try c.drainIfDivergent();
            const landed = try c.newV(.r);
            try c.eff("VOTE.ANY", 2, &.{ R(landed), .{ .pt = true }, .{ .pred = .{ .v = p } } });
            const from = try c.newV(.r);
            try c.ins("FLO.U32", 1, &.{ R(from), R(landed) });
            for (0..vecWidth(in) orelse 1) |j| {
                const v = R(d + @as(u16, @intCast(j)));
                try c.eff("SHFL.IDX", 2, &.{ .{ .pt = true }, v, v, R(from), .{ .imm = 0x1f } });
            }
        }

        fn store(c: *Ctx, in: kir.Inst) Error!void {
            var m: kir.Mem = @bitCast(in.aux);
            if (c.isStageIO(m)) return c.stageStore(in, m);
            m.signed = false;
            if (m.width_log2 < 3) return error.BadOperand;
            const v: Opd = if (m.width_log2 >= 6) R(vOf(in.b)) else try c.reg(in.b);
            if (m.space == .global) {
                const ad = try c.gaddr(m, in.a);
                try c.eff(if (c.gen.global_sys) sizeNameSys("STG.E", m) else sizeName("STG.E", m), 0, &.{ ad, v });
            } else {
                const ad = try c.saddr(m, in.a);
                try c.eff(sizeName("STS", m), 0, &.{ ad, v });
            }
        }

        fn atom(c: *Ctx, in: kir.Inst) Error!void {
            const m: kir.Mem = @bitCast(in.aux);
            const kind = atomKind(in);
            const sgn = c.signed(in);
            const v = try c.reg(in.b);
            if (m.space == .global) {
                const ad = try c.gaddr(m, in.a);
                const name: []const u8 = switch (kind) {
                    .add => "ATOMG.E.ADD.STRONG.GPU",
                    .min => if (sgn) "ATOMG.E.MIN.S32.STRONG.GPU" else "ATOMG.E.MIN.STRONG.GPU",
                    .max => if (sgn) "ATOMG.E.MAX.S32.STRONG.GPU" else "ATOMG.E.MAX.STRONG.GPU",
                    .xchg => "ATOMG.E.EXCH.STRONG.GPU",
                    .@"and" => "ATOMG.E.AND.STRONG.GPU",
                    .@"or" => "ATOMG.E.OR.STRONG.GPU",
                    .xor => "ATOMG.E.XOR.STRONG.GPU",
                };
                try c.eff(name, 2, &.{ .{ .pt = true }, c.dst(in), ad, v });
            } else {
                const ad = try c.saddr(m, in.a);
                const name: []const u8 = switch (kind) {
                    .add => "ATOMS.ADD",
                    .min => if (sgn) "ATOMS.MIN.S32" else "ATOMS.MIN",
                    .max => if (sgn) "ATOMS.MAX.S32" else "ATOMS.MAX",
                    .xchg => "ATOMS.EXCH",
                    .@"and" => "ATOMS.AND",
                    .@"or" => "ATOMS.OR",
                    .xor => "ATOMS.XOR",
                };
                try c.eff(name, 1, &.{ c.dst(in), ad, v });
            }
        }

        /// A compare-and-swap: ptxas's atom.cas.b32. The global form has no
        /// descriptor (its Rc takes the descriptor's bits): the plain 64-bit
        /// address, [Ra+offset].
        fn cas(c: *Ctx, in: kir.Inst) Error!void {
            const m: kir.Mem = @bitCast(in.aux);
            const expect = try c.reg(in.b);
            const v = try c.reg(in.c);
            if (m.space == .global) {
                var ad = try c.gaddr(m, in.a);
                ad.mem.desc = false;
                ad.mem.wide = false;
                try c.eff("ATOMG.E.CAS.STRONG.GPU", 2, &.{ .{ .pt = true }, c.dst(in), ad, expect, v });
            } else {
                const ad = try c.saddr(m, in.a);
                try c.eff("ATOMS.CAS", 1, &.{ c.dst(in), ad, expect, v });
            }
        }

        // ── 6. Dead code ────────────────────────────────────────────────────

        fn dce(c: *Ctx) void {
            const w = c.w;
            const mis = w.mi[0..w.n_mi];
            @memset(w.uses[0..w.nv], 0);
            for (mis) |*m| visitReads(m, w, 1);
            var changed = true;
            while (changed) {
                changed = false;
                for (mis) |*m| {
                    if (m.kind != .inst or m.effect == .effect or m.nd == 0) continue;
                    var live = false;
                    for (m.o[0..m.nd]) |o| {
                        switch (o) {
                            .reg => |r| {
                                if (r.v != NOV and w.uses[w.lead[r.v]] > 0) live = true;
                                // (a run: any member read keeps it)
                                if (r.v != NOV) {
                                    const l = w.lead[r.v];
                                    for (0..w.size[l]) |j| {
                                        if (w.uses[l + j] > 0) live = true;
                                    }
                                }
                            },
                            .pred => |p| if (w.uses[p.v] > 0) {
                                live = true;
                            },
                            .ur4 => live = true,
                            else => {},
                        }
                    }
                    if (live) continue;
                    visitReads(m, w, -1);
                    m.kind = .dead;
                    changed = true;
                }
            }
        }

        // ── 4b. Scheduling ──────────────────────────────────────────────────
        //
        // The hardware issues in order and waits for what an instruction
        // reads (sm120_sched's stalls and scoreboards): a load used by the
        // next instruction holds the warp for its whole round trip, and the
        // load after it is not even issued until then. KIR's order is the
        // source's (a value used where it is made), so each straight-line run
        // of machine instructions is list-scheduled as kir_ir3 does it: by
        // cycle, the earliest ready first, then the longest latency path to
        // the run's end (loads, constant loads, special registers and MUFU
        // first, their users last), and, past SCHED_PRESSURE values started
        // in a window, what frees registers. The order of every register's
        // writes and reads, of stores against all other memory accesses, and
        // of everything against labels, branches, barriers, convergence,
        // shuffles, votes, atomics and other effects is kept: the same
        // operations on the same values in another order, so the same bits.

        fn schedule(c: *Ctx) void {
            const w = c.w;
            const mis = w.mi[0..w.n_mi];
            @memset(w.use_total[0..w.nv], 0);
            @memset(w.use_win[0..w.nv], 0);
            @memset(w.def_count[0..w.nv], 0);
            for (mis) |*m| {
                if (m.kind != .inst) continue;
                schedUses(w, m, &w.use_total, 1);
                var it = SchedOps{ .m = m, .lead = &w.lead, .writes = true };
                while (it.next()) |u| {
                    if (u < w.nv) w.def_count[u] +|= 1;
                }
            }
            var start: usize = 0;
            while (start < mis.len) {
                if (schedFence(&mis[start])) {
                    start += 1;
                    continue;
                }
                var end = start;
                while (end < mis.len and !schedFence(&mis[end])) end += 1;
                var from = start;
                while (from < end) {
                    const window = std.math.clamp(c.opts.schedule_options.window, 3, SCHED_WINDOW);
                    const stop = @min(end, from + window);
                    if (stop - from > 2) c.scheduleRun(from, stop);
                    from = stop;
                }
                start = end;
            }
        }

        fn scheduleRun(c: *Ctx, start: usize, end: usize) void {
            const w = c.w;
            const n = end - start;
            const blk = w.mi[start..end];
            for (blk) |*m| schedUses(w, m, &w.use_win, 1);
            for (0..n) |i| {
                w.sched_succ[i] = @splat(0);
                w.sched_npred[i] = 0;
                w.sched_done[i] = false;
                w.sched_ready[i] = 0;
            }
            for (0..n) |i| {
                for (i + 1..n) |j| {
                    if (schedDepends(w, &blk[i], &blk[j])) {
                        w.sched_succ[i][j >> 6] |= @as(u64, 1) << @intCast(j & 63);
                        w.sched_npred[j] += 1;
                    }
                }
            }
            // priorities: the longest latency path to the run's end
            var i: usize = n;
            while (i > 0) {
                i -= 1;
                var best: u32 = 0;
                var it = SchedSucc{ .bits = &w.sched_succ[i], .n = n };
                while (it.next()) |j| best = @max(best, schedLatency(&blk[i]) + w.sched_prio[j]);
                w.sched_prio[i] = best + 1;
            }
            var cycle: u32 = 0;
            var placed: usize = 0;
            var pressure: i32 = 0;
            while (placed < n) {
                var pick: ?usize = null;
                var pick_ready: u32 = std.math.maxInt(u32);
                var pick_delta: i32 = 0;
                const tight = pressure >= c.opts.schedule_options.pressure;
                for (0..n) |k| {
                    if (w.sched_done[k] or w.sched_npred[k] != 0) continue;
                    const rdy = @max(w.sched_ready[k], cycle);
                    const dl = schedDelta(w, &blk[k]);
                    const better = if (pick == null) true else if (tight and dl != pick_delta and (!c.opts.schedule_options.prefer_ready or rdy == pick_ready))
                        dl < pick_delta
                    else
                        rdy < pick_ready or (rdy == pick_ready and (w.sched_prio[k] > w.sched_prio[pick.?] or (w.sched_prio[k] == w.sched_prio[pick.?] and k < pick.?)));
                    if (better) {
                        pick = k;
                        pick_ready = rdy;
                        pick_delta = dl;
                    }
                }
                const sel = pick.?;
                pressure += pick_delta;
                schedUses(w, &blk[sel], &w.use_win, -1);
                schedUses(w, &blk[sel], &w.use_total, -1);
                w.sched_done[sel] = true;
                w.sched_order[placed] = @intCast(sel);
                var it = SchedSucc{ .bits = &w.sched_succ[sel], .n = n };
                while (it.next()) |j| {
                    w.sched_npred[j] -= 1;
                    w.sched_ready[j] = @max(w.sched_ready[j], pick_ready + schedLatency(&blk[sel]));
                }
                cycle = pick_ready + 1;
                placed += 1;
            }
            for (0..n) |k| w.sched_tmp[k] = blk[w.sched_order[k]];
            @memcpy(blk, w.sched_tmp[0..n]);
        }

        // ── 4b'. Constants in uniform registers ─────────────────────────────
        //
        // sm_120's ALU instructions read no constant-buffer operand (nvdisasm
        // calls those forms illegal): ptxas loads a constant with LDCU into a
        // uniform register, which the warp holds once, and the ALU reads it
        // there (form 6: b uniform; form 7: c uniform, for the ops that have
        // it). So here: a 32-bit LDC whose every read can take a uniform
        // register is an LDCU into a unit of class .u, one general register
        // less while it lives (Superposition's lighting pass loads 273
        // constants, mostly into FMUL, FFMA, FMNMX and FSETP). An instruction
        // reads one uniform register at most; a constant in a's place of an
        // op whose a and b commute is swapped into b's (LOP3 permutes its
        // table). `allocate` gives the units UR_FIRST..UR_LAST and turns back
        // into an LDC and a general register any it has no room for.

        /// What an ALU op takes, for uniformConsts: whether its third source
        /// is a general register (else none, or a predicate), whether that
        /// one may be uniform (form 7), and how a and b swap.
        const UShape = struct { c: bool = false, c_ureg: bool = false, swap: enum { none, plain, lop3 } = .none };

        fn ushape(name: []const u8) ?UShape {
            const eql = std.mem.eql;
            const starts = std.mem.startsWith;
            if (eql(u8, name, "FMUL") or eql(u8, name, "FMUL.FTZ") or eql(u8, name, "FADD") or eql(u8, name, "FADD.FTZ")) return .{ .swap = .plain };
            if (eql(u8, name, "FMNMX") or eql(u8, name, "FMNMX.FTZ") or starts(u8, name, "VIMNMX.")) return .{ .swap = .plain };
            if (eql(u8, name, "FFMA") or eql(u8, name, "FFMA.FTZ") or eql(u8, name, "IMAD")) return .{ .c = true, .c_ureg = true, .swap = .plain };
            if (starts(u8, name, "SHF.")) return .{ .c = true, .c_ureg = true };
            if (eql(u8, name, "LOP3.LUT")) return .{ .c = true, .swap = .lop3 };
            if (starts(u8, name, "FSETP.") or starts(u8, name, "ISETP.") or eql(u8, name, "FSEL") or eql(u8, name, "SEL")) return .{};
            return null;
        }

        /// The general registers an ALU source may be (RZ among them).
        fn plainReg(o: Opd) bool {
            return o == .rz or o == .reg;
        }

        fn unsigned(o: Opd) bool {
            return o == .rz or (o == .reg and !o.reg.neg and !o.reg.abs and o.reg.half == 0);
        }

        /// The unit `m` defines when it is a plain 32-bit constant load
        /// (LDC c[..][imm] into a register of its own, unguarded).
        fn constLoad(c: *const Ctx, m: *const MI) ?u16 {
            const w = c.w;
            if (m.n != 2 or m.nd != 1 or m.guard != .none or !std.mem.eql(u8, m.op, "LDC")) return null;
            const d = m.o[0];
            if (d != .reg or m.o[1] != .cbuf or d.reg.v == NOV or d.reg.half != 0) return null;
            const v = d.reg.v;
            if (w.lead[v] != v or w.size[v] != 1 or w.cls[v] != .r) return null;
            if (std.mem.indexOfScalar(u16, &w.outv, v) != null) return null;
            return v;
        }

        /// Whether source `j` (0 a, 1 b, 2 c) of `m` may be a uniform
        /// register, with nothing else of `m` changed but a and b swapped.
        fn uniformSlot(m: *const MI, j: usize) bool {
            const sh = ushape(m.op) orelse return false;
            const s = m.o[m.nd..m.n];
            if (s.len < 2) return false;
            if (s[j] == .reg and s[j].reg.half != 0) return false;
            const c_ok = !sh.c or (s.len > 2 and plainReg(s[2]));
            return switch (j) {
                1 => c_ok,
                2 => sh.c and sh.c_ureg and plainReg(s[1]),
                0 => switch (sh.swap) {
                    .none => false,
                    .plain => c_ok and unsigned(s[0]) and unsigned(s[1]),
                    .lop3 => c_ok and s.len > 3 and s[3] == .imm and unsigned(s[0]) and unsigned(s[1]),
                },
                else => false,
            };
        }

        fn uniformConsts(c: *Ctx) void {
            if (c.gen.sm != 120) return;
            const w = c.w;
            const nv = w.nv;
            const mis = w.mi[0..w.n_mi];
            // (scratch, before the allocation sets them: spilled = a
            // candidate, def_count = its definitions)
            @memset(w.spilled[0..nv], false);
            @memset(w.def_count[0..nv], 0);
            var any = false;
            for (mis) |*m| {
                if (m.kind != .inst) continue;
                for (m.o[0..m.nd]) |o| {
                    if (o == .reg and o.reg.v != NOV) w.def_count[w.lead[o.reg.v]] +|= 1;
                }
                if (c.constLoad(m)) |v| {
                    w.spilled[v] = true;
                    any = true;
                }
            }
            if (!any) return;
            // every read fits a uniform register's place, one a candidate's in
            // each instruction (a second candidate there, or the same one
            // read twice, stays general: nothing dropped is ever undone, so
            // a dropped one only costs what it would have saved)
            for (mis) |*m| {
                if (m.kind != .inst) continue;
                const self = c.constLoad(m);
                var hits: u8 = 0;
                for (m.o[0..m.n], 0..) |o, k| {
                    const v: u16 = switch (o) {
                        .reg => |r| if (r.v != NOV) w.lead[r.v] else continue,
                        .mem => |x| if (x.base != NOV) w.lead[x.base] else continue,
                        else => continue,
                    };
                    if (!w.spilled[v]) continue;
                    if (k < m.nd) {
                        if (self != v or w.def_count[v] != 1) w.spilled[v] = false;
                        continue;
                    }
                    if (o == .mem or w.def_count[v] != 1 or !uniformSlot(m, k - m.nd)) {
                        w.spilled[v] = false;
                        continue;
                    }
                    hits += 1;
                    if (hits > 1) w.spilled[v] = false;
                }
            }
            // the rewrite: a's constant into b's place, the loads to LDCU
            var made: u32 = 0;
            for (mis) |*m| {
                if (m.kind != .inst) continue;
                if (c.constLoad(m)) |v| {
                    if (w.spilled[v]) {
                        m.op = "LDCU";
                        w.cls[v] = .u;
                        made += 1;
                    }
                    continue;
                }
                if (m.n <= m.nd) continue;
                const s = m.o[m.nd..m.n];
                if (!(s[0] == .reg and s[0].reg.v != NOV and w.spilled[w.lead[s[0].reg.v]])) continue;
                const t = s[0];
                s[0] = s[1];
                s[1] = t;
                if (ushape(m.op).?.swap == .lop3) s[3] = .{ .imm = lutSwapAB(s[3].imm) };
            }
            @memset(w.spilled[0..nv], false);
            w.stats.uconsts = made;
        }

        // ── 4c. Webs ────────────────────────────────────────────────────────
        //
        // The allocation gives each unit one interval, its first access to
        // its last. A temporary the source writes in many places (a Direct3D
        // shader's r3.x, reused for unrelated values from top to bottom:
        // rename splits it only inside a straight-line stretch) so holds a
        // register through the whole program: Superposition's lighting pass
        // had 128 such units, 144 of its 176 registers, live at its peak.
        // Each is split into its webs: the writes a read can see (the
        // reaching definitions over the program's labels and branches)
        // joined, with the reads they reach, each web a unit of its own. A
        // guarded write, or one of half a register, keeps the old value
        // where it does not write: it joins the writes that reach it.

        /// A unit split into webs is written this many times at most (a bit
        /// each in a word; bit 63 the program's entry, for reads that no
        /// write reaches).
        const WEB_DEFS = 63;
        const WEB_ENTRY: u6 = 63;
        const WebMode = enum { reach, join, rename };

        fn webs(c: *Ctx) void {
            const w = c.w;
            const nv0 = w.nv;
            // (the labels' reaching writes, the control points and each
            // unit's touches live in the assembler's words, unused until
            // emitText; the touch lists' starts and lengths in first and
            // last, which liveness sets anew)
            const n_lab: usize = @as(usize, c.labels) + 1;
            if (n_lab >= w.words.len) return;
            const ctl_at = n_lab;
            var n_ctl: usize = 0;
            for (w.mi[0..w.n_mi], 0..) |*m, i| {
                if (!webControl(m)) continue;
                if (ctl_at + n_ctl >= w.words.len) return;
                w.words[ctl_at + n_ctl] = i;
                n_ctl += 1;
            }
            const touches = w.def_at[0..nv0];
            const defs = w.def_count[0..nv0];
            @memset(touches, 0);
            @memset(defs, 0);
            for (w.mi[0..w.n_mi]) |*m| {
                if (m.kind != .inst) continue;
                for (m.o[0..m.n], 0..) |o, k| {
                    const v = webOperand(o) orelse continue;
                    if (k < m.nd and o == .reg) defs[v] +|= 1;
                    touches[v] +|= 1;
                }
            }
            var total: usize = 0;
            for (0..nv0) |vi| {
                if (!c.webCandidate(@intCast(vi), defs[vi])) touches[vi] = 0;
                w.first[vi] = @intCast(total);
                total += touches[vi];
            }
            const tch_at = ctl_at + n_ctl;
            if (total == 0 or tch_at + total > w.words.len) return;
            @memset(w.last[0..nv0], 0);
            for (w.mi[0..w.n_mi], 0..) |*m, i| {
                if (m.kind != .inst) continue;
                for (m.o[0..m.n]) |o| {
                    const v = webOperand(o) orelse continue;
                    if (touches[v] == 0) continue;
                    const list = tch_at + w.first[v];
                    const k = w.last[v];
                    if (k > 0 and w.words[list + k - 1] == i) continue;
                    w.words[list + k] = i;
                    w.last[v] = k + 1;
                }
            }
            for (0..nv0) |vi| {
                if (touches[vi] == 0) continue;
                const t = w.words[tch_at + w.first[vi] ..][0..w.last[vi]];
                c.splitWebs(@intCast(vi), defs[vi], w.words[0..n_lab], w.words[ctl_at..][0..n_ctl], t);
            }
        }

        /// Copies, once webs split the registers: an unguarded `MOV u, s`
        /// with u written there alone and read only further down the same
        /// straight line, and s written at most once and before it, has
        /// its reads read s and is dead (nothing on that line writes s
        /// again, and control does not leave it: no earlier s comes round
        /// a loop). Fewer registers live, never more.
        fn copies(c: *Ctx) void {
            const w = c.w;
            const nv = w.nv;
            const defs = w.def_count[0..nv];
            const def_pos = w.def_at[0..nv];
            @memset(defs, 0);
            for (w.mi[0..w.n_mi], 0..) |*m, i| {
                if (m.kind != .inst) continue;
                for (m.o[0..m.nd]) |o| {
                    if (o != .reg or o.reg.v == NOV) continue;
                    const l = w.lead[o.reg.v];
                    defs[l] +|= 1;
                    def_pos[l] = @intCast(i);
                }
            }
            var n_copies: u32 = 0;
            for (0..w.n_mi) |i| {
                const m = &w.mi[i];
                if (m.kind != .inst or m.n != 2 or m.nd != 1 or m.guard != .none or !eq(m.op, "MOV")) continue;
                const d = m.o[0];
                const s = m.o[1];
                if (d != .reg or s != .reg or d.reg.v == NOV or s.reg.v == NOV) continue;
                if (s.reg.neg or s.reg.abs or s.reg.half != 0 or d.reg.half != 0) continue;
                const u = d.reg.v;
                if (w.lead[u] != u or w.size[u] != 1 or w.cls[u] != .r or defs[u] != 1) continue;
                const sl = w.lead[s.reg.v];
                if (sl == u or w.cls[sl] != .r or defs[sl] > 1) continue;
                if (defs[sl] == 1 and def_pos[sl] >= i) continue;
                const out = for (w.outv) |v| {
                    if (v != NOV and w.lead[v] == u) break true;
                } else false;
                if (out or w.uses[u] == 0) continue;
                // every read of u down the line, none as an address
                var seen: u32 = 0;
                var bad = false;
                var j = i + 1;
                while (j < w.n_mi and seen < w.uses[u]) : (j += 1) {
                    const x = &w.mi[j];
                    if (x.kind == .label) break;
                    if (x.kind != .inst) continue;
                    for (x.o[x.nd..x.n]) |o| {
                        switch (o) {
                            .reg => |r| if (r.v == u) {
                                seen += 1;
                            },
                            .mem => |mm| if (mm.base == u or (mm.base != NOV and mm.base + 1 == u)) {
                                bad = true;
                            },
                            else => {},
                        }
                    }
                    if (bad or webControl(x)) break;
                }
                if (bad or seen != w.uses[u]) continue;
                const reads = seen;
                j = i + 1;
                seen = 0;
                while (seen < reads) : (j += 1) {
                    const x = &w.mi[j];
                    if (x.kind != .inst) continue;
                    for (x.o[x.nd..x.n]) |*o| {
                        if (o.* == .reg and o.reg.v == u) {
                            o.reg.v = s.reg.v;
                            seen += 1;
                        }
                    }
                }
                w.uses[s.reg.v] +|= @intCast(reads);
                w.uses[s.reg.v] -|= 1;
                w.uses[u] = 0;
                m.kind = .dead;
                n_copies += 1;
            }
            w.stats.copies = n_copies;
        }

        /// A size-1 general register written 2..WEB_DEFS times, not a pixel
        /// program's output (those stay put to EXIT).
        fn webCandidate(c: *const Ctx, u: u16, defs: u16) bool {
            const w = c.w;
            if (defs < 2 or defs > WEB_DEFS) return false;
            if (w.lead[u] != u or w.size[u] != 1 or w.cls[u] != .r) return false;
            for (w.outv) |v| {
                if (v != NOV and w.lead[v] == u) return false;
            }
            return true;
        }

        /// The register an operand reads or writes (a memory operand's base
        /// is read), or null.
        fn webOperand(o: Opd) ?u16 {
            return switch (o) {
                .reg => |r| if (r.v != NOV) r.v else null,
                .mem => |x| if (x.base != NOV) x.base else null,
                else => null,
            };
        }

        /// Where control may leave the straight line: a label, a branch, an
        /// end (EXIT, and a pixel's KILL).
        fn webControl(m: *const MI) bool {
            if (m.kind == .label) return true;
            if (m.kind != .inst) return false;
            return eq(m.op, "BRA") or eq(m.op, "EXIT") or eq(m.op, "KILL");
        }

        fn webRoot(parent: *[64]u8, x: u6) u6 {
            var r = x;
            while (parent[r] != r) r = @intCast(parent[r]);
            var y = x;
            while (parent[y] != r) {
                const next: u6 = @intCast(parent[y]);
                parent[y] = r;
                y = next;
            }
            return r;
        }

        /// The writes in `bits` one web.
        fn webJoin(parent: *[64]u8, bits: u64) void {
            if (bits == 0) return;
            const first = webRoot(parent, @intCast(@ctz(bits)));
            var b = bits;
            while (b != 0) : (b &= b - 1) {
                const r = webRoot(parent, @intCast(@ctz(b)));
                if (r != first) parent[r] = first;
            }
        }

        /// Unit u's webs (u keeps the first write's; each other a new unit),
        /// if there are two or more and the units have room.
        fn splitWebs(c: *Ctx, u: u16, ndefs: u16, lin: []u64, ctl: []const u64, t: []const u64) void {
            const w = c.w;
            var parent: [64]u8 = undefined;
            for (&parent, 0..) |*p, i| p.* = @intCast(i);
            var map: [64]u16 = @splat(u);
            @memset(lin, 0);
            // the writes reaching each label, to a fixed point (each back
            // edge may need a round more)
            var rounds: usize = 0;
            while (c.webWalk(u, lin, ctl, t, &parent, &map, .reach)) {
                rounds += 1;
                if (rounds > 2 * WEB_DEFS) return;
            }
            // (true: a read no write reaches on some path)
            const entry_read = c.webWalk(u, lin, ctl, t, &parent, &map, .join);
            // a unit for each web: u for the first write's
            const keep = webRoot(&parent, 0);
            var want: [64]bool = @splat(false);
            var fresh: usize = 0;
            for (0..ndefs) |d| {
                const r = webRoot(&parent, @intCast(d));
                if (r != keep and !want[r]) {
                    want[r] = true;
                    fresh += 1;
                }
            }
            const er = webRoot(&parent, WEB_ENTRY);
            if (entry_read and er != keep and !want[er]) {
                want[er] = true;
                fresh += 1;
            }
            if (fresh == 0) return;
            if (w.nv + fresh > w.cls.len or w.nv + fresh >= NOV) return;
            for (&map, 0..) |*m, i| {
                if (!want[i]) continue;
                const n: u16 = @intCast(w.nv);
                w.nv += 1;
                w.cls[n] = .r;
                w.size[n] = 1;
                w.lead[n] = n;
                w.off[n] = 0;
                w.tys[n] = w.tys[u];
                w.uniform[n] = w.uniform[u];
                m.* = n;
            }
            _ = c.webWalk(u, lin, ctl, t, &parent, &map, .rename);
            w.stats.webs += @intCast(fresh);
        }

        /// One walk over unit u's touches and the control points in program
        /// order. `reach`: the writes reaching each label into `lin` (true
        /// if any grew); `join`: each read's reaching writes, and each
        /// merging write with those, one web (true if a read sees the
        /// entry's); `rename`: each operand of u its web's unit (`map`, by
        /// root; the entry's web, never written, keeps u).
        fn webWalk(c: *Ctx, u: u16, lin: []u64, ctl: []const u64, t: []const u64, parent: *[64]u8, map: *const [64]u16, mode: WebMode) bool {
            const w = c.w;
            const END = std.math.maxInt(u64);
            const entry_bit = @as(u64, 1) << WEB_ENTRY;
            var changed = false;
            var cur: u64 = entry_bit;
            var live = true;
            var d: u8 = 0;
            var a: usize = 0;
            var b: usize = 0;
            while (a < ctl.len or b < t.len) {
                const pc = if (a < ctl.len) ctl[a] else END;
                const pt = if (b < t.len) t[b] else END;
                const pos = @min(pc, pt);
                const m = &w.mi[pos];
                if (m.kind == .label) {
                    const l = m.o[0].label;
                    cur = if (live) cur | lin[l] else lin[l];
                    live = true;
                    a += 1;
                    continue;
                }
                if (pt == pos) {
                    // (reads first: an instruction reads before it writes)
                    for (m.o[0..m.n], 0..) |*o, k| {
                        if (k < m.nd and o.* != .mem) continue;
                        if (webOperand(o.*) != u) continue;
                        switch (mode) {
                            .reach => {},
                            .join => {
                                webJoin(parent, cur);
                                if (cur & entry_bit != 0) changed = true;
                            },
                            .rename => {
                                const r = if (cur == 0) webRoot(parent, WEB_ENTRY) else webRoot(parent, @intCast(@ctz(cur)));
                                switch (o.*) {
                                    .reg => o.reg.v = map[r],
                                    .mem => o.mem.base = map[r],
                                    else => {},
                                }
                            },
                        }
                    }
                    for (m.o[0..m.nd]) |*o| {
                        if (o.* != .reg or o.reg.v != u) continue;
                        // (u has WEB_DEFS writes at most: bits 0..62)
                        const bit = @as(u64, 1) << @intCast(d);
                        const merge = m.guard != .none or o.reg.half != 0;
                        switch (mode) {
                            .reach => {},
                            .join => if (merge) {
                                webJoin(parent, cur | bit);
                                if (cur & entry_bit != 0) changed = true;
                            },
                            .rename => o.reg.v = map[webRoot(parent, @intCast(d))],
                        }
                        if (live) cur = if (merge) cur | bit else bit;
                        d += 1;
                    }
                    b += 1;
                }
                if (pc == pos) {
                    if (eq(m.op, "BRA")) {
                        const l = m.o[0].label;
                        if (live and lin[l] | cur != lin[l]) {
                            lin[l] |= cur;
                            changed = true;
                        }
                    }
                    if (m.guard == .none) live = false;
                    a += 1;
                }
            }
            return changed;
        }

        // ── 5. Liveness and allocation ──────────────────────────────────────

        fn liveness(c: *Ctx) Error!void {
            const w = c.w;
            const nv = w.nv;
            @memset(w.first[0..nv], std.math.maxInt(u32));
            @memset(w.last[0..nv], 0);
            for (w.mi[0..w.n_mi], 0..) |*m, i| {
                if (m.kind == .label) w.label_at[m.o[0].label] = @intCast(i);
                if (m.kind != .inst) continue;
                const pos: u32 = @intCast(i);
                const S = struct {
                    fn mark(wk: *St, v: u16, p: u32) void {
                        if (v == NOV) return;
                        const l = wk.lead[v];
                        wk.first[l] = @min(wk.first[l], p);
                        wk.last[l] = @max(wk.last[l], p);
                    }
                };
                for (m.o[0..m.n]) |o| {
                    switch (o) {
                        .reg => |r| S.mark(w, r.v, pos),
                        .pred => |p| S.mark(w, p.v, pos),
                        .mem => |x| S.mark(w, x.base, pos),
                        else => {},
                    }
                }
                switch (m.guard) {
                    .pred => |p| S.mark(w, p.v, pos),
                    else => {},
                }
            }
            // a value live across a loop's edges lives through the whole loop
            var changed = true;
            while (changed) {
                changed = false;
                for (w.loops[0..w.n_loops]) |lp| {
                    const s = lp[0];
                    const e = lp[1];
                    c.carriedIn(s, e);
                    // (tests: the one-unit form agrees, where it is cheap)
                    const check = @import("builtin").is_test and @as(u64, nv) * (e - s + 1) < 1_000_000;
                    for (0..nv) |vi| {
                        if (w.lead[vi] != vi) continue;
                        const f = w.first[vi];
                        const l = w.last[vi];
                        if (f == std.math.maxInt(u32)) continue;
                        // referenced inside, and live before or after it
                        if (l < s or f > e) continue;
                        if (check and w.carry[vi] != c.carried(@intCast(vi), s, e)) @panic("kir_sm120: carriedIn and carried disagree");
                        if (f >= s and l <= e and w.carry[vi] and c.blockTemporary(@intCast(vi), f, l)) continue;
                        if (f < s or l > e or w.carry[vi]) {
                            if (f > s or l < e) {
                                w.first[vi] = @min(f, s);
                                w.last[vi] = @max(l, e);
                                changed = true;
                            }
                        }
                    }
                }
            }
        }

        /// A scalar whose first access defines it cannot read an earlier
        /// iteration's value unless a branch enters after that definition.
        fn blockTemporary(c: *const Ctx, v: u16, first: u32, last: u32) bool {
            const w = c.w;
            if (w.size[v] != 1 or w.mi[first].guard != .none or !c.writtenAt(v, first) or c.readAt(v, first)) return false;
            for (w.mi[0..w.n_mi], 0..) |m, pos| {
                if (m.kind != .inst or (pos >= first and pos <= last)) continue;
                for (m.o[0..m.n]) |operand| {
                    if (operand != .label) continue;
                    const target = w.label_at[operand.label];
                    if (target > first and target <= last) return false;
                }
            }
            return true;
        }

        /// `carried` for every unit at once (w.carry), in one pass over the
        /// loop [s, e]: each operand in the order `carried` looks at them, a
        /// count of each unit's definitions so far. (WebRender's tile loops
        /// hold most of their kernel: `carried` a unit at a time took seconds.)
        fn carriedIn(c: *const Ctx, s: u32, e: u32) void {
            const w = c.w;
            const nv = w.nv;
            @memset(w.defs[0..nv], 0);
            @memset(w.carry[0..nv], false);
            var i = s;
            while (i <= e) : (i += 1) {
                const m = &w.mi[i];
                if (m.kind != .inst) continue;
                for (m.o[0..m.n], 0..) |o, k| {
                    const v: u16 = switch (o) {
                        .reg => |r| if (r.v != NOV) w.lead[r.v] else NOV,
                        .pred => |p| p.v,
                        .mem => |x| if (x.base != NOV) w.lead[x.base] else NOV,
                        else => NOV,
                    };
                    if (v == NOV) continue;
                    if (k < m.nd and o != .mem) {
                        w.defs[v] +|= 1;
                        if (m.guard != .none) w.carry[v] = true;
                    } else if (w.defs[v] == 0) w.carry[v] = true;
                }
                switch (m.guard) {
                    .pred => |p| if (p.v != NOV and w.defs[p.v] == 0) {
                        w.carry[p.v] = true;
                    },
                    else => {},
                }
            }
            for (w.defs[0..nv], w.carry[0..nv]) |d, *cy| {
                if (d > 1) cy.* = true;
            }
        }

        /// A value read in the loop [s, e] before it is written there (in
        /// order), or written more than once: carried around the back edge.
        /// (One unit; carriedIn does them all, the same way: tests compare.)
        fn carried(c: *const Ctx, v: u16, s: u32, e: u32) bool {
            const w = c.w;
            var defs: usize = 0;
            var i = s;
            while (i <= e) : (i += 1) {
                const m = &w.mi[i];
                if (m.kind != .inst) continue;
                for (m.o[0..m.n], 0..) |o, k| {
                    const hit = switch (o) {
                        .reg => |r| r.v != NOV and w.lead[r.v] == v,
                        .pred => |p| p.v == v,
                        .mem => |x| x.base != NOV and w.lead[x.base] == v,
                        else => false,
                    };
                    if (!hit) continue;
                    if (k < m.nd and o != .mem) {
                        defs += 1;
                        if (m.guard != .none) return true;
                    } else if (defs == 0) return true;
                }
                switch (m.guard) {
                    .pred => |p| if (p.v == v and defs == 0) return true,
                    else => {},
                }
            }
            return defs > 1;
        }

        fn allocate(c: *Ctx) Error!void {
            const w = c.w;
            const nv = w.nv;
            // units in order of their first position
            var n: usize = 0;
            for (0..nv) |vi| {
                if (w.lead[vi] != vi or w.first[vi] == std.math.maxInt(u32)) continue;
                w.order[n] = @intCast(vi);
                n += 1;
            }
            const units = w.order[0..n];
            std.sort.pdq(u16, units, w, struct {
                fn lt(wk: *St, a: u16, b: u16) bool {
                    if (wk.first[a] != wk.first[b]) return wk.first[a] < wk.first[b];
                    return a < b;
                }
            }.lt);
            @memset(w.spilled[0..nv], false);
            // predicates
            var preds = PREDS;
            while (true) {
                var spills: u32 = 0;
                var active: [8]u16 = undefined;
                var n_active: usize = 0;
                for (units) |u| {
                    if (w.cls[u] != .p) continue;
                    w.spilled[u] = false;
                    // expire
                    var i: usize = 0;
                    while (i < n_active) {
                        if (w.last[active[i]] < w.first[u] or (w.last[active[i]] == w.first[u] and c.readAt(active[i], w.first[u]))) {
                            active[i] = active[n_active - 1];
                            n_active -= 1;
                        } else i += 1;
                    }
                    var free: u8 = (@as(u8, 1) << @intCast(preds)) - 1;
                    for (active[0..n_active]) |a| free &= ~(@as(u8, 1) << @intCast(w.phys[a]));
                    if (free != 0) {
                        w.phys[u] = @ctz(free);
                        active[n_active] = u;
                        n_active += 1;
                        continue;
                    }
                    // the one ending last goes to a register
                    var far: usize = n_active;
                    var far_end = w.last[u];
                    for (active[0..n_active], 0..) |a, k| {
                        if (w.last[a] > far_end) {
                            far = k;
                            far_end = w.last[a];
                        }
                    }
                    spills += 1;
                    if (far == n_active) {
                        w.spilled[u] = true;
                    } else {
                        const a = active[far];
                        w.spilled[a] = true;
                        w.phys[u] = w.phys[a];
                        active[far] = u;
                    }
                }
                if (spills > 0 and preds == PREDS) {
                    // (two scratch predicates once any is spilled: an op may read two)
                    preds = PREDS - 1;
                    continue;
                }
                // An instruction reads its spilled predicates through scratch
                // ones (P6 down), its guard too: one reading more than the
                // scratch left (a PLOP3 of three, a compare's accumulator and
                // a guard) takes another predicate from the allocation.
                if (spills > 0 and c.scratchNeed() > SCRATCH_P + 1 - preds and preds > MIN_PREDS) {
                    preds -= 1;
                    continue;
                }
                w.stats.spills = spills;
                break;
            }
            w.npreds = preds;
            // uniform registers (uniformConsts' constants): one with none
            // free is loaded into a general register after all
            {
                var uactive: [UR_LAST - UR_FIRST + 1]u16 = undefined;
                var n_u: usize = 0;
                var uused: u64 = 0;
                for (units) |u| {
                    if (w.cls[u] != .u) continue;
                    var i: usize = 0;
                    while (i < n_u) {
                        const a = uactive[i];
                        if (w.last[a] < w.first[u] or (w.last[a] == w.first[u] and c.readAt(a, w.first[u]) and !c.writtenAt(a, w.first[u]))) {
                            uused &= ~(@as(u64, 1) << @intCast(w.phys[a]));
                            uactive[i] = uactive[n_u - 1];
                            n_u -= 1;
                        } else i += 1;
                    }
                    const free = ~uused & (((@as(u64, 1) << (UR_LAST + 1)) - 1) & ~((@as(u64, 1) << UR_FIRST) - 1));
                    if (free == 0) {
                        w.cls[u] = .r;
                        for (w.mi[0..w.n_mi]) |*m| {
                            if (m.kind == .inst and m.nd == 1 and m.o[0] == .reg and m.o[0].reg.v == u and std.mem.eql(u8, m.op, "LDCU")) m.op = "LDC";
                        }
                        w.stats.uconsts -= 1;
                        continue;
                    }
                    w.phys[u] = @ctz(free);
                    uused |= @as(u64, 1) << @intCast(w.phys[u]);
                    uactive[n_u] = u;
                    n_u += 1;
                }
            }
            // general registers: spilled predicates are homed in them
            var active: [MAX_GPR + 1]u16 = undefined;
            var n_active: usize = 0;
            var used = [_]u64{ 0, 0, 0, 0 };
            // (a pixel program's output registers R0.. are the outputs' alone:
            // nothing else ever writes them, so the copies into them at EXIT
            // never race a write still in flight on another path)
            if (c.opts.stage == .pixel) {
                for (w.outv, 0..) |v, r| {
                    if (v == NOV) continue;
                    for (0..@as(usize, w.outreg[r]) + 1) |x| setBit(&used, @intCast(x));
                }
            }
            for (units) |u| {
                if ((w.cls[u] == .p and !w.spilled[u]) or w.cls[u] == .u) continue;
                var i: usize = 0;
                while (i < n_active) {
                    const a = active[i];
                    if (w.last[a] < w.first[u] or (w.last[a] == w.first[u] and c.readAt(a, w.first[u]) and !c.writtenAt(a, w.first[u]))) {
                        const sz = if (w.cls[a] == .p) 1 else w.size[a];
                        for (0..sz) |j| clearBit(&used, w.phys[a] + @as(u8, @intCast(j)));
                        active[i] = active[n_active - 1];
                        n_active -= 1;
                    } else i += 1;
                }
                const sz: u8 = if (w.cls[u] == .p) 1 else w.size[u];
                // (a copy of a value ending where it starts: its register,
                // and the MOV is gone)
                const hint = if (sz == 1) c.copyHint(u) else null;
                const r = if (hint != null and !bitSet(&used, hint.?)) hint.? else findRun(&used, sz) orelse return error.TooManyRegs;
                w.phys[u] = r;
                for (0..sz) |j| setBit(&used, r + @as(u8, @intCast(j)));
                if (n_active == active.len) return error.TooManyRegs;
                active[n_active] = u;
                n_active += 1;
            }
        }

        /// The register of the value unit `u` starts as a plain copy of (an
        /// unguarded MOV), when that value is already placed, or null.
        fn copyHint(c: *const Ctx, u: u16) ?u8 {
            const w = c.w;
            const pos = w.first[u];
            if (pos >= w.n_mi) return null;
            const m = &w.mi[pos];
            if (m.kind != .inst or m.n != 2 or m.nd != 1 or m.guard != .none) return null;
            if (!std.mem.eql(u8, m.op, "MOV")) return null;
            const d = m.o[0];
            const s = m.o[1];
            if (d != .reg or s != .reg or d.reg.v == NOV or s.reg.v == NOV) return null;
            if (w.lead[d.reg.v] != u or s.reg.neg or s.reg.abs or s.reg.half != 0 or d.reg.half != 0) return null;
            const sl = w.lead[s.reg.v];
            if (sl == u or w.cls[sl] != .r or w.spilled[sl]) return null;
            if (w.first[sl] >= pos) return null;
            return c.physOf(s.reg.v);
        }

        /// The most scratch predicates an instruction needs: its distinct
        /// spilled predicates read, its guard's among them.
        fn scratchNeed(c: *const Ctx) u8 {
            const w = c.w;
            var most: u8 = 0;
            for (w.mi[0..w.n_mi]) |*m| {
                if (m.kind != .inst) continue;
                var seen: [8]u16 = undefined;
                var n: u8 = 0;
                const reads = m.o[m.nd..m.n];
                for (reads) |o| {
                    if (o != .pred or o.pred.v == NOV or !w.spilled[o.pred.v]) continue;
                    if (std.mem.indexOfScalar(u16, seen[0..n], o.pred.v) == null and n < seen.len) {
                        seen[n] = o.pred.v;
                        n += 1;
                    }
                }
                if (m.guard == .pred and w.spilled[m.guard.pred.v]) {
                    if (std.mem.indexOfScalar(u16, seen[0..n], m.guard.pred.v) == null) n += 1;
                }
                most = @max(most, n);
            }
            return most;
        }

        /// Whether unit `u` is read by the instruction at `pos` (so a value
        /// written there may take its register).
        fn readAt(c: *const Ctx, u: u16, pos: u32) bool {
            const w = c.w;
            const m = &w.mi[pos];
            for (m.o[m.nd..m.n]) |o| {
                switch (o) {
                    .reg => |r| if (r.v != NOV and w.lead[r.v] == u) return true,
                    .pred => |p| if (p.v == u) return true,
                    .mem => |x| if (x.base != NOV and w.lead[x.base] == u) return true,
                    else => {},
                }
            }
            switch (m.guard) {
                .pred => |p| if (p.v == u) return true,
                else => {},
            }
            return false;
        }

        fn writtenAt(c: *const Ctx, u: u16, pos: u32) bool {
            const w = c.w;
            const m = &w.mi[pos];
            for (m.o[0..m.nd]) |o| {
                switch (o) {
                    .reg => |r| if (r.v != NOV and w.lead[r.v] == u) return true,
                    .pred => |p| if (p.v == u) return true,
                    else => {},
                }
            }
            return false;
        }

        // ── The text ────────────────────────────────────────────────────────

        const Scratch = struct { v: u16, p: u8 };

        /// The assembly text, written by hand (no formatting library: Galaxy
        /// builds kernels freestanding through this path).
        const Text = struct {
            buf: []u8,
            len: usize = 0,
            full: bool = false,

            fn str(t: *Text, x: []const u8) void {
                if (t.full) return;
                if (t.buf.len - t.len < x.len) {
                    t.full = true;
                    return;
                }
                @memcpy(t.buf[t.len..][0..x.len], x);
                t.len += x.len;
            }

            fn digits(t: *Text, v: u32, base: u32) void {
                var tmp: [10]u8 = undefined;
                var n: usize = 0;
                var x = v;
                while (true) {
                    const dgt: u8 = @intCast(x % base);
                    tmp[n] = if (dgt < 10) '0' + dgt else 'a' + dgt - 10;
                    n += 1;
                    x /= base;
                    if (x == 0) break;
                }
                var out: [10]u8 = undefined;
                for (0..n) |i| out[i] = tmp[n - 1 - i];
                t.str(out[0..n]);
            }

            fn dec(t: *Text, v: u32) void {
                t.digits(v, 10);
            }

            /// 0x and the hex digits.
            fn hex(t: *Text, v: u32) void {
                t.str("0x");
                t.digits(v, 16);
            }

            /// A letter and a register number (R5, P0, B1, L12).
            fn reg(t: *Text, prefix: []const u8, v: u32) void {
                t.str(prefix);
                t.dec(v);
            }
        };

        fn physOf(c: *const Ctx, v: u16) u8 {
            const w = c.w;
            const l = w.lead[v];
            return w.phys[l] + w.off[v];
        }

        fn emitText(c: *Ctx) Error![]const u8 {
            const w = c.w;
            const top = c.topRegister();
            var t = Text{ .buf = &w.text };
            t.str(".params ");
            t.dec(8 * @as(u32, c.k.bindings) + 4 * @as(u32, c.k.param_words));
            t.str("\n");
            for (w.mi[0..w.n_mi]) |*m| {
                switch (m.kind) {
                    .dead => continue,
                    .label => {
                        t.reg("L", m.o[0].label);
                        t.str(":\n");
                        continue;
                    },
                    .inst => {},
                }
                // (a copy the allocation gave its source's register: nothing
                // to do, guarded or not. Superposition's lighting pass had
                // 123 of its 1,252 MOVs so)
                if (c.selfMove(m)) continue;
                // predicates in registers: read through P6 (and P5), written
                // through P6
                var scratch: u8 = SCRATCH_P;
                var map: [8]Scratch = undefined;
                var n_map: usize = 0;
                const reads = m.o[m.nd..m.n];
                for (reads) |o| {
                    if (o == .pred and o.pred.v != NOV and w.spilled[o.pred.v]) {
                        try c.spillRead(&t, o.pred.v, scratch, &map, &n_map);
                        scratch -= 1;
                    }
                }
                if (m.guard == .pred and w.spilled[m.guard.pred.v]) {
                    var have = false;
                    for (map[0..n_map]) |x| {
                        if (x.v == m.guard.pred.v) have = true;
                    }
                    if (!have) {
                        if (scratch < w.npreds) return error.TooManyRegs;
                        try c.spillRead(&t, m.guard.pred.v, scratch, &map, &n_map);
                        scratch -= 1;
                    }
                }
                if (scratch + 1 < w.npreds) return error.TooManyRegs;
                var spilled_dst: ?u16 = null;
                // (a pixel program's outputs into R0.., which the allocation
                // keeps for them: no copy overwrites another's source)
                if (c.opts.stage == .pixel and std.mem.eql(u8, m.op, "EXIT")) {
                    _ = top;
                    for (w.outv, 0..) |v, r| {
                        if (v == NOV) continue;
                        if (m.guard != .none) {
                            t.str("@");
                            c.printOpd(&t, m.guard, map[0..n_map], null);
                            t.str(" ");
                        }
                        t.reg("MOV R", w.outreg[r]);
                        t.reg(", R", c.physOf(v));
                        t.str("\n");
                    }
                }
                if (m.guard != .none) {
                    t.str("@");
                    c.printOpd(&t, m.guard, map[0..n_map], null);
                    t.str(" ");
                }
                t.str(m.op);
                for (m.o[0..m.n], 0..) |o, i| {
                    t.str(if (i == 0) " " else ", ");
                    if (i < m.nd and o == .pred and o.pred.v != NOV and w.spilled[o.pred.v]) {
                        spilled_dst = o.pred.v;
                        t.reg("P", SCRATCH_P);
                        continue;
                    }
                    c.printOpd(&t, o, map[0..n_map], m);
                }
                t.str("\n");
                if (spilled_dst) |v| {
                    // (a guarded write keeps the old value when the guard is off)
                    if (m.guard != .none) {
                        t.str("@");
                        c.printOpd(&t, m.guard, map[0..n_map], null);
                        t.str(" ");
                    }
                    t.reg("SEL R", c.physOf(v));
                    t.reg(", RZ, 0x1, !P", SCRATCH_P);
                    t.str("\n");
                }
            }
            if (t.full) return tooBig("a table full");
            return w.text[0..t.len];
        }

        /// MOV Rd, Rs with both in one register (no sign, no half).
        fn selfMove(c: *const Ctx, m: *const MI) bool {
            if (m.n != 2 or !std.mem.eql(u8, m.op, "MOV")) return false;
            const d = m.o[0];
            const s = m.o[1];
            if (d != .reg or s != .reg or d.reg.v == NOV or s.reg.v == NOV) return false;
            if (s.reg.neg or s.reg.abs or s.reg.half != 0 or d.reg.half != 0) return false;
            return c.physOf(d.reg.v) == c.physOf(s.reg.v);
        }

        fn spillRead(c: *Ctx, t: *Text, v: u16, p: u8, map: *[8]Scratch, n_map: *usize) Error!void {
            for (map[0..n_map.*]) |x| {
                if (x.v == v) return;
            }
            if (n_map.* == map.len) return error.TooManyRegs;
            t.reg("ISETP.NE.U32.AND P", p);
            t.reg(", PT, R", c.physOf(v));
            t.str(", RZ, PT\n");
            map[n_map.*] = .{ .v = v, .p = p };
            n_map.* += 1;
        }

        fn printOpd(c: *const Ctx, t: *Text, o: Opd, map: []const Scratch, m: ?*const MI) void {
            _ = m;
            switch (o) {
                .none => {},
                .reg => |r| {
                    if (r.neg) t.str("-");
                    if (r.abs) t.str("|");
                    if (r.v == NOV) t.str("RZ") else t.reg(if (c.w.cls[c.w.lead[r.v]] == .u) "UR" else "R", c.physOf(r.v));
                    if (r.abs) t.str("|");
                    switch (r.half) {
                        1 => t.str(".H0_H0"),
                        2 => t.str(".H1_H1"),
                        else => {},
                    }
                },
                .rz => t.str("RZ"),
                .pred => |p| {
                    if (p.not) t.str("!");
                    var n: u8 = c.physOf(p.v);
                    if (c.w.spilled[p.v]) {
                        for (map) |x| {
                            if (x.v == p.v) n = x.p;
                        }
                    }
                    t.reg("P", n);
                },
                .pt => |b| t.str(if (b) "PT" else "!PT"),
                .imm => |x| t.hex(x),
                .cbuf => |x| {
                    // (the bank in the top byte: Options.uni_bank's 1)
                    t.str("c[");
                    t.hex(x >> 24);
                    t.str("][");
                    t.hex(x & 0xff_ffff);
                    t.str("]");
                },
                .attr => |x| {
                    t.str("a[");
                    t.hex(x);
                    t.str("]");
                },
                .sreg => |x| t.str(x),
                .mem => |x| {
                    if (x.desc) t.str("desc[UR4]");
                    t.str("[");
                    if (x.base == NOV) t.str("RZ") else t.reg("R", c.physOf(x.base));
                    if (x.wide) t.str(".64");
                    if (x.off > 0) {
                        t.str("+");
                        t.hex(@intCast(x.off));
                    } else if (x.off < 0) {
                        t.str("+-");
                        t.hex(@intCast(-x.off));
                    }
                    t.str("]");
                },
                .label => |l| {
                    t.reg("`(L", l);
                    t.str(")");
                },
                .bar => |b| t.reg("B", b),
                .ur4 => t.str("UR4"),
            }
        }
    };
}

// ── Helpers ─────────────────────────────────────────────────────────────────

fn argEql(a: kir.Arg, b: kir.Arg) bool {
    return switch (a) {
        .reg => |x| b == .reg and b.reg == x,
        .imm => |x| b == .imm and b.imm == x,
    };
}

/// A LOP3 table with its a and b inputs swapped (a's bit is the index's
/// 4s, b's its 2s: a = 0xf0, b = 0xcc, c = 0xaa).
fn lutSwapAB(lut: u32) u32 {
    var out: u32 = lut & ~@as(u32, 0xff);
    for (0..8) |i| {
        const a = (i >> 2) & 1;
        const b = (i >> 1) & 1;
        const cc = i & 1;
        if ((lut >> @intCast(i)) & 1 == 1) out |= @as(u32, 1) << @intCast((b << 2) | (a << 1) | cc);
    }
    return out;
}

test "lutSwapAB" {
    try std.testing.expectEqual(@as(u32, 0xcc), lutSwapAB(0xf0));
    try std.testing.expectEqual(@as(u32, 0xf0), lutSwapAB(0xcc));
    try std.testing.expectEqual(@as(u32, 0xaa), lutSwapAB(0xaa));
    // a & b, a | b, a ^ b commute; a & ~b becomes ~a & b
    try std.testing.expectEqual(@as(u32, 0xc0), lutSwapAB(0xc0));
    try std.testing.expectEqual(@as(u32, 0xfc), lutSwapAB(0xfc));
    try std.testing.expectEqual(@as(u32, 0x3c), lutSwapAB(0x3c));
    try std.testing.expectEqual(@as(u32, 0x0c), lutSwapAB(0x30));
}

fn negR(o: Opd) Opd {
    return switch (o) {
        .reg => |r| .{ .reg = .{ .v = r.v, .neg = !r.neg, .abs = r.abs, .half = r.half } },
        .imm => |x| .{ .imm = 0 -% x },
        else => o,
    };
}

fn fnegO(o: Opd) Opd {
    return switch (o) {
        .reg => |r| .{ .reg = .{ .v = r.v, .neg = !r.neg, .abs = r.abs, .half = r.half } },
        .imm => |x| .{ .imm = x ^ 0x8000_0000 },
        .rz => .{ .reg = .{ .v = NOV, .neg = true } },
        else => o,
    };
}

fn imadName(b: kir.Arg, wide: bool) []const u8 {
    _ = b;
    return if (wide) "IMAD.WIDE.U32" else "IMAD";
}

/// A truth table with leaves i and j swapped.
fn permuteLut(lut: u8, i: u8, j: u8) u8 {
    var out: u8 = 0;
    for (0..8) |bit| {
        // bit = (a << 2 | b << 1 | c) of the inputs (a = 0xf0's bit 2)
        var x: [3]u1 = .{ @intCast((bit >> 2) & 1), @intCast((bit >> 1) & 1), @intCast(bit & 1) };
        const tmp = x[i];
        x[i] = x[j];
        x[j] = tmp;
        const src_bit = (@as(u8, x[0]) << 2) | (@as(u8, x[1]) << 1) | x[2];
        if ((lut >> @intCast(src_bit)) & 1 != 0) out |= @as(u8, 1) << @intCast(bit);
    }
    return out;
}

fn setBit(u: *[4]u64, r: u8) void {
    u[r >> 6] |= @as(u64, 1) << @intCast(r & 63);
}

fn clearBit(u: *[4]u64, r: u8) void {
    u[r >> 6] &= ~(@as(u64, 1) << @intCast(r & 63));
}

fn bitSet(u: *const [4]u64, r: u8) bool {
    return u[r >> 6] & (@as(u64, 1) << @intCast(r & 63)) != 0;
}

/// The lowest free run of `n` registers aligned to `n`.
fn findRun(u: *const [4]u64, n: u8) ?u8 {
    var r: u16 = 0;
    while (r + n - 1 <= MAX_GPR) : (r += n) {
        var ok = true;
        for (0..n) |j| {
            if (bitSet(u, @intCast(r + j))) ok = false;
        }
        if (ok) return @intCast(r);
    }
    return null;
}

fn paramAt(bindings: u8, word: u32) u32 {
    return 0x380 + 8 * @as(u32, bindings) + 4 * word;
}

/// Whether a value of type `a` may live in a register of type `b` and
/// the reverse (a copy between them dropped): the same, or 32 bits each.
fn sameRegs(a: kir.Ty, b: kir.Ty) bool {
    const word = struct {
        fn is(t: kir.Ty) bool {
            return t == .u32 or t == .i32 or t == .f32;
        }
    }.is;
    return a == b or (word(a) and word(b));
}

/// The registers an instruction reads (KIR's).
fn readsOf(in: kir.Inst) [10]?u16 {
    var out: [10]?u16 = @splat(null);
    const S = struct {
        fn of(a: kir.Arg) ?u16 {
            return if (a == .reg and a.reg != .none) @intFromEnum(a.reg) else null;
        }
    };
    switch (in.op) {
        .tid, .gid, .gsize, .lane, .subgroup, .param, .barrier, .loop, .endloop, .@"else", .endif, .ret => {},
        .@"if", .brk, .cont => out[0] = S.of(in.a),
        .st => {
            out[0] = S.of(in.a);
            out[1] = S.of(in.b);
        },
        // (both fragments, and the sums it adds to)
        .mma => for ([_]?u16{ S.of(in.a), S.of(in.b), S.of(.{ .reg = in.dst }) }, [_]usize{ 4, 2, 4 }, [_]usize{ 0, 4, 6 }) |v, count, first| {
            for (0..count) |j| out[first + j] = v.? + @as(u16, @intCast(j));
        },
        // (a sample's coordinates, and a comparison's reference)
        .tex => {
            out[0] = S.of(in.a);
            if (S.of(in.b)) |b| {
                for (0..kir.texCoords(in.aux)) |j| out[1 + j] = b + @as(u16, @intCast(j));
            }
        },
        else => {
            out[0] = S.of(in.a);
            out[1] = S.of(in.b);
            out[2] = S.of(in.c);
        },
    }
    return out;
}

/// How far back `cse` looks for the same computation (a shadow map's tap
/// is about 50 ops).
const CSE_WINDOW = 512;

fn sameArg(a: kir.Arg, b: kir.Arg) bool {
    return switch (a) {
        .imm => |x| b == .imm and b.imm == x,
        .reg => |v| b == .reg and b.reg == v,
    };
}

/// Control flow: where `rename`'s straight-line stretches end.
fn stretchEnd(in: kir.Inst) bool {
    return switch (in.op) {
        .@"if", .@"else", .endif, .loop, .endloop, .brk, .cont, .ret, .barrier => true,
        else => false,
    };
}

fn writesDst(in: kir.Inst) bool {
    return switch (in.op) {
        .st, .barrier, .@"if", .@"else", .endif, .loop, .brk, .cont, .endloop, .ret => false,
        else => in.dst != .none,
    };
}

/// A 64- or 128-bit load's or store's registers.
fn vecWidth(in: kir.Inst) ?usize {
    // (a texture sample's four channels)
    if (in.op == .tex or in.op == .mma) return 4;
    if (in.op != .ld and in.op != .st) return null;
    const m: kir.Mem = @bitCast(in.aux);
    return switch (m.width_log2) {
        6 => 2,
        7 => 4,
        else => null,
    };
}

fn atomKind(in: kir.Inst) kir.Atom {
    return switch (in.c) {
        .imm => |x| @enumFromInt(@as(u8, @truncate(x))),
        .reg => .add,
    };
}

/// The reads of a machine instruction counted into `w.uses` (by `d`).
// ── The scheduler's helpers ─────────────────────────────────────────────────

/// Machine instructions list-scheduled together at most (the work is
/// quadratic in a window's length).
pub const SCHED_WINDOW = 192;
const SCHED_WORDS = (SCHED_WINDOW + 63) / 64;
/// Registers started in a window past which the scheduler prefers what
/// frees them (a predicate counts SCHED_PRED_COST: there are six).
pub const SCHED_PRESSURE = 48;
const SCHED_PRED_COST = 6;
/// UR4 (the memory descriptor) as a unit of its own.
const SCHED_UR4: u16 = NOV - 1;

/// A run's end: what nothing moves across (labels, branches, convergence,
/// barriers, shuffles, votes, atomics, every effect but a plain store).
fn schedFence(m: *const MI) bool {
    if (m.kind == .label) return true;
    if (m.kind == .dead) return false;
    if (m.effect == .effect) return !schedStore(m);
    return std.mem.startsWith(u8, m.op, "SHFL") or std.mem.startsWith(u8, m.op, "VOTE");
}

fn schedStore(m: *const MI) bool {
    return std.mem.startsWith(u8, m.op, "STG") or std.mem.startsWith(u8, m.op, "STS");
}

fn schedMem(m: *const MI) bool {
    return std.mem.startsWith(u8, m.op, "LDG") or std.mem.startsWith(u8, m.op, "LDS") or schedStore(m);
}

/// Cycles from issuing `m` until its result may be read without waiting
/// (NAK's figures, rounded; a global load a VRAM round trip).
fn schedLatency(m: *const MI) u32 {
    const op = m.op;
    if (std.mem.startsWith(u8, op, "LDG")) return 400;
    // (a texture unit's sample or fetch: a memory round trip, and its
    // filter's)
    if (std.mem.startsWith(u8, op, "TEX") or std.mem.startsWith(u8, op, "TLD")) return 400;
    if (std.mem.startsWith(u8, op, "IPA") or std.mem.startsWith(u8, op, "ALD")) return 20;
    if (std.mem.startsWith(u8, op, "LDS")) return 30;
    if (std.mem.startsWith(u8, op, "LDC")) return 20;
    if (std.mem.startsWith(u8, op, "S2R")) return 20;
    if (std.mem.startsWith(u8, op, "MUFU")) return 20;
    if (std.mem.startsWith(u8, op, "HMMA")) return 28;
    if (std.mem.startsWith(u8, op, "F2I") or std.mem.startsWith(u8, op, "I2F") or std.mem.startsWith(u8, op, "F2F")) return 12;
    return 6;
}

/// The units an instruction writes (`writes`), or reads: its sources, an
/// address's pair, its guard.
const SchedOps = struct {
    m: *const MI,
    /// Each register's unit (State.lead).
    lead: []const u16,
    writes: bool,
    i: usize = 0,
    extra: u16 = NOV,
    guard_done: bool = false,

    fn unit(self: *const SchedOps, v: u16) u16 {
        if (v == NOV) return NOV;
        return self.lead[v];
    }

    fn next(self: *SchedOps) ?u16 {
        if (self.extra != NOV) {
            const e = self.extra;
            self.extra = NOV;
            return e;
        }
        const m = self.m;
        if (m.kind != .inst) return null;
        const lo: usize = if (self.writes) 0 else m.nd;
        const hi: usize = if (self.writes) m.nd else m.n;
        while (lo + self.i < hi) {
            const o = m.o[lo + self.i];
            self.i += 1;
            switch (o) {
                .reg => |r| if (r.v != NOV) return self.unit(r.v),
                .pred => |p| if (p.v != NOV) return self.unit(p.v),
                .mem => |x| if (x.base != NOV) {
                    const a = self.unit(x.base);
                    const b = self.unit(x.base + 1);
                    if (b != a) self.extra = b;
                    return a;
                },
                .ur4 => return SCHED_UR4,
                else => {},
            }
        }
        if (!self.writes and !self.guard_done) {
            self.guard_done = true;
            switch (m.guard) {
                .pred => |p| if (p.v != NOV) return self.unit(p.v),
                else => {},
            }
        }
        return null;
    }
};

fn schedHas(m: *const MI, w: anytype, writes: bool, u: u16) bool {
    var it = SchedOps{ .m = m, .lead = &w.lead, .writes = writes };
    while (it.next()) |x| {
        if (x == u) return true;
    }
    return false;
}

/// Must `b` stay after `a` (a before it in the run)? A guarded write keeps
/// the old value where its guard is false, so it is ordered with the
/// writes and reads around it as any write is.
fn schedDepends(w: anytype, a: *const MI, b: *const MI) bool {
    if (a.kind != .inst or b.kind != .inst) return false;
    var wa = SchedOps{ .m = a, .lead = &w.lead, .writes = true };
    while (wa.next()) |u| {
        if (schedHas(b, w, false, u) or schedHas(b, w, true, u)) return true;
    }
    var wb = SchedOps{ .m = b, .lead = &w.lead, .writes = true };
    while (wb.next()) |u| {
        if (schedHas(a, w, false, u)) return true;
    }
    // memory: a store stays in order with every access
    if (schedMem(a) and schedMem(b) and (schedStore(a) or schedStore(b))) return true;
    return false;
}

fn schedUses(w: anytype, m: *const MI, counts: []u16, d: i32) void {
    var it = SchedOps{ .m = m, .lead = &w.lead, .writes = false };
    while (it.next()) |u| {
        if (u >= w.nv) continue;
        counts[u] = @intCast(@max(0, @as(i32, counts[u]) + d));
    }
}

/// A unit's weight in the scheduler's count of live general registers (a
/// uniform one holds none).
fn schedCost(w: anytype, u: u16) i32 {
    return switch (w.cls[u]) {
        .p => SCHED_PRED_COST,
        .u => 0,
        else => w.size[u],
    };
}

/// Registers placing `m` starts, less those it frees (its sources' last
/// reads: every read of theirs in this window, and defined once).
fn schedDelta(w: anytype, m: *const MI) i32 {
    var d: i32 = 0;
    var wr = SchedOps{ .m = m, .lead = &w.lead, .writes = true };
    while (wr.next()) |u| {
        if (u >= w.nv) continue;
        d += schedCost(w, u);
    }
    var rd = SchedOps{ .m = m, .lead = &w.lead, .writes = false };
    var seen: [16]u16 = undefined;
    var ns: usize = 0;
    outer: while (rd.next()) |u| {
        if (u >= w.nv) continue;
        for (seen[0..ns]) |x| {
            if (x == u) continue :outer;
        }
        if (ns < seen.len) {
            seen[ns] = u;
            ns += 1;
        }
        var mine: u16 = 0;
        var again = SchedOps{ .m = m, .lead = &w.lead, .writes = false };
        while (again.next()) |x| {
            if (x == u) mine += 1;
        }
        if (w.use_total[u] == w.use_win[u] and w.use_win[u] == mine and w.def_count[u] <= 1)
            d -= schedCost(w, u);
    }
    return d;
}

const SchedSucc = struct {
    bits: *const [SCHED_WORDS]u64,
    n: usize,
    word: usize = 0,
    cur: u64 = 0,
    started: bool = false,

    fn next(it: *SchedSucc) ?usize {
        if (!it.started) {
            it.started = true;
            it.cur = it.bits[0];
        }
        while (true) {
            if (it.cur != 0) {
                const b: usize = @ctz(it.cur);
                it.cur &= it.cur - 1;
                const j = it.word * 64 + b;
                if (j < it.n) return j;
                continue;
            }
            it.word += 1;
            if (it.word >= SCHED_WORDS) return null;
            it.cur = it.bits[it.word];
        }
    }
};

fn visitReads(m: *const MI, w: anytype, d: i32) void {
    if (m.kind != .inst) return;
    const S = struct {
        fn add(wk: anytype, v: u16, by: i32) void {
            if (v == NOV) return;
            const x: i32 = wk.uses[v];
            wk.uses[v] = @intCast(@max(0, x + by));
        }
    };
    for (m.o[m.nd..m.n]) |o| {
        switch (o) {
            .reg => |r| {
                if (r.v == NOV) continue;
                // (a run read through its first register: all of it)
                const l = w.lead[r.v];
                if (w.size[l] > 1 and r.v == l) {
                    for (0..w.size[l]) |j| S.add(w, l + @as(u16, @intCast(j)), d);
                } else S.add(w, r.v, d);
            },
            .pred => |p| S.add(w, p.v, d),
            .mem => |x| if (x.base != NOV) {
                S.add(w, x.base, d);
                S.add(w, x.base + 1, d);
            },
            else => {},
        }
    }
    // (an address pair or a run written as a whole: its other registers
    // are read by whatever reads the first)
    switch (m.guard) {
        .pred => |p| S.add(w, p.v, d),
        else => {},
    }
}
