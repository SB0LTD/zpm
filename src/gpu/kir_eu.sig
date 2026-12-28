//! @zpm/gpu kir_eu — KIR to Intel's execution units: Gen8 (Broadwell),
//! Gen9 and 9.5, Gen11 and Gen12 Xe-LP (Tiger Lake), as intel/eu.sig's
//! instructions.
//!
//! How KIR maps onto a thread of 16 channels:
//! - **Values** take two registers of 32 bytes (a dword a channel). A value
//!   the same in every channel, computed from parameters, group ids and
//!   constants, takes one dword instead and one channel's work (`uniform`
//!   has the rule). Parameters stay where the thread's payload put them.
//! - **Predicates** are 16-bit channel masks: in a flag register (f1.0,
//!   f1.1) or in a dword of a register, brought to f0.0 when used.
//! - **Control flow** is the EU's own: if, else, endif, break, cont, while,
//!   halt. Each channel has its instruction pointer in hardware; JIP and UIP
//!   say where the thread goes when none is left here and where they meet.
//! - **Memory** goes through binding table entries, one raw surface each
//!   (its size is the hardware's bounds check): untyped reads, writes and
//!   atomics for 32 bits and more, byte scattered ones for 8 and 16. Shared
//!   memory is entry 254. A barrier is a memory fence, then the gateway's.
//! - **The payload:** r0 (the hardware's: group ids), then the parameter
//!   words and, when the kernel reads them, the group counts (the same for
//!   every thread), then a register of 16-bit local ids per axis.
//! - **Floating point:** denormals kept (control register) unless Caps say
//!   flush. mad is the fused multiply-add. min and max are done twice with
//!   the operands swapped so that signed zeros come out as KIR's. The sines
//!   are polynomials: the hardware's are good to 0.0008 only.
//! - **Gen12's scoreboard:** `waits` annotates each instruction with what it
//!   must wait for: how many in-order instructions back, and the tokens of
//!   sends and math. Everything in flight is waited for where blocks meet.
//!
//! A kernel that does not fit the 128 registers is compiled once more with 8
//! channels a thread, if nothing in it depends on the subgroup.
//!
//! The Binary is the instructions; `Info` (in Binary.extra) has what a
//! dispatch needs. eu's emulator (intel/emu.sig) runs them in the tests.
//!
//! Allocation-free: the Work is the caller's (about 10 MB: keep it static or
//! take it from a device.Work).

const std = @import("std");
const kir = @import("kir.sig");
const device = @import("device.sig");
const eu = @import("intel").eu;

const Inst = kir.Inst;
const Op = kir.Op;
const Ty = kir.Ty;
const V = kir.V;
const Arg = kir.Arg;
const Gen = eu.Gen;
const Opd = eu.Operand;
const Region = eu.Region;
const Cond = eu.Cond;

pub const MAX_KIR = 16384;
pub const MAX_VREGS = 16384;
pub const MAX_MI = 24576;
/// Nesting of if/loop.
pub const MAX_DEPTH = 32;
/// Constants kept in registers for the whole kernel.
const MAX_POOL = 16;

pub const Error = kir.Error || error{ Unsupported, TooComplex, OutOfMemory, NoSpaceLeft };

/// The threads of a group the hardware takes at most.
pub const MAX_THREADS = 64;
/// Shared memory's binding table index, and the most bindings.
pub const BTI_SLM: u32 = 0xfe;
pub const MAX_BINDINGS = 200;

pub fn genOf(t: device.Target) ?Gen {
    return switch (t) {
        .eu_gen8 => .gen8,
        .eu_gen9 => .gen9,
        .eu_gen11 => .gen11,
        .eu_gen12 => .gen12,
        else => null,
    };
}
pub fn targetOf(g: Gen) device.Target {
    return switch (g) {
        .gen8 => .eu_gen8,
        .gen9 => .eu_gen9,
        .gen11 => .eu_gen11,
        .gen12 => .eu_gen12,
    };
}

/// What a generation gives a compute user. The group is held to 32 threads
/// of 16, which every part's subslice has.
pub fn capsOf(g: Gen, device_bytes: u64) device.Caps {
    return .{
        .vendor = .intel,
        .target = targetOf(g),
        .name = switch (g) {
            .gen8 => "Intel Gen8 graphics",
            .gen9 => "Intel Gen9 graphics",
            .gen11 => "Intel Gen11 graphics",
            .gen12 => "Intel Gen12 graphics",
        },
        .memory = .unified,
        .coherent = true,
        .device_bytes = device_bytes,
        .subgroup = 16,
        .max_group = 512,
        .shared_bytes = 64 * 1024,
        .fused_fma = true,
        .mad = .fused,
        .denormals = .preserve,
        .dot4 = g == .gen12,
        .import = true,
        .timestamp_hz = 12_000_000,
    };
}

// ── What a dispatch needs (Binary.extra) ────────────────────────────────────

pub const Info = struct {
    gen: Gen = .gen12,
    /// channels a thread
    simd: u8 = 16,
    barrier: bool = false,
    shared: bool = false,
    /// registers of the payload every thread gets, and the local ids' axes
    /// (a register of 16-bit ids each) that are its own
    cross_regs: u8 = 0,
    axes: u8 = 0,
    /// where in the common payload the group counts go, in dwords
    gsize_at: u16 = NO_GSIZE,
    instructions: u32 = 0,
    shared_bytes: u32 = 0,
    /// registers the kernel touches (of 128)
    regs: u32 = 0,

    pub const NO_GSIZE: u16 = 0xffff;

    pub fn toExtra(i: Info) [16]u32 {
        var e = [_]u32{0} ** 16;
        e[0] = i.instructions;
        e[1] = @backingInt(i.gen);
        e[2] = i.simd;
        e[3] = @as(u32, @intFromBool(i.barrier)) | (@as(u32, @intFromBool(i.shared)) << 1);
        e[4] = i.cross_regs;
        e[5] = i.axes;
        e[6] = i.gsize_at;
        e[7] = i.shared_bytes;
        e[8] = i.regs;
        e[15] = MAGIC;
        return e;
    }
    pub fn fromExtra(e: [16]u32) ?Info {
        if (e[15] != MAGIC or e[1] > 3 or (e[2] != 8 and e[2] != 16) or e[4] > 64 or e[5] > 3 or e[6] > 0xffff) return null;
        return .{
            .instructions = e[0],
            .gen = @fromBackingInt(@intCast(e[1])),
            .simd = @intCast(e[2]),
            .barrier = e[3] & 1 != 0,
            .shared = e[3] & 2 != 0,
            .cross_regs = @intCast(e[4]),
            .axes = @intCast(e[5]),
            .gsize_at = @intCast(e[6]),
            .shared_bytes = e[7],
            .regs = e[8],
        };
    }

    /// The threads of a group of `n` items.
    pub fn threads(i: Info, n: u32) u32 {
        return (n + i.simd - 1) / i.simd;
    }

    /// The channels of a group's last thread.
    pub fn lastMask(i: Info, n: u32) u32 {
        const rest = n % i.simd;
        const every: u32 = if (i.simd == 16) 0xffff else 0xff;
        return if (rest == 0) every else (@as(u32, 1) << @intCast(rest)) - 1;
    }

    /// The payload every thread gets: the parameters, the group counts.
    pub fn cross(i: Info, params: []const u32, groups: [3]u32, out: []u32) error{NoSpaceLeft}![]u32 {
        const n = @as(usize, i.cross_regs) * 8;
        if (out.len < n) return error.NoSpaceLeft;
        @memset(out[0..n], 0);
        const words = @min(params.len, n);
        @memcpy(out[0..words], params[0..words]);
        if (i.gsize_at != NO_GSIZE) {
            if (i.gsize_at + 3 > n) return error.NoSpaceLeft;
            @memcpy(out[i.gsize_at..][0..3], &groups);
        }
        return out[0..n];
    }

    /// Thread `t`'s own payload: its channels' local ids.
    pub fn own(i: Info, t: u32, group: [3]u32, out: []u16) error{NoSpaceLeft}![]u16 {
        const n = @as(usize, i.axes) * 16;
        if (out.len < n) return error.NoSpaceLeft;
        @memset(out[0..n], 0);
        for (0..i.axes) |axis| {
            for (0..i.simd) |c| {
                const at = t * i.simd + @as(u32, @intCast(c));
                out[axis * 16 + c] = @truncate(switch (axis) {
                    0 => at % group[0],
                    1 => (at / group[0]) % group[1],
                    else => at / group[0] / group[1],
                });
            }
        }
        return out[0..n];
    }
};

const MAGIC: u32 = 0x6575_6b72; // "eukr"

// ── Working storage ─────────────────────────────────────────────────────────

/// Where a register lives. vec: its first GRF; uni, slot: a dword, at a
/// byte of the register file; konst: its bits; flag: a flag subregister.
const LocKind = enum(u8) { none, vec, uni, konst, slot, flag };
const Loc = struct { kind: LocKind = .none, x: u32 = 0 };

const NONE: u32 = 0xffff_ffff;

/// A machine instruction. `to`, `to2`: what a branch goes to (an
/// instruction); `lo`, `n`: the registers an indirect source can reach.
const MI = struct { in: eu.Inst, to: u32 = NONE, to2: u32 = NONE, lo: u8 = 0, n: u8 = 0 };

const Frame = struct { loop: bool, at: u32, els: u32 = NONE };

pub const Stats = struct {
    instructions: u32 = 0,
    sends: u32 = 0,
    regs: u32 = 0,
    uniforms: u32 = 0,
    simd: u32 = 0,
    syncs: u32 = 0,
    /// shift and mask pairs made one bfe
    folded: u32 = 0,
};

pub const Work = struct {
    gen: Gen = .gen12,
    caps: device.Caps = device.interp_caps,
    k: kir.Kernel = undefined,
    insts: [MAX_KIR]Inst = undefined,
    tys: [MAX_VREGS]Ty = undefined,
    // the kernel's shape: each instruction's region (0: the whole kernel,
    // else the if, else or loop that opened it, plus 1), regions' ends and
    // parents, loops' ends
    region: [MAX_KIR]u32 = undefined,
    rend: [MAX_KIR + 1]u32 = undefined,
    rparent: [MAX_KIR + 1]u32 = undefined,
    // registers
    first: [MAX_VREGS]u32 = undefined,
    last: [MAX_VREGS]u32 = undefined,
    ndef: [MAX_VREGS]u16 = undefined,
    nuse: [MAX_VREGS]u32 = undefined,
    def_at: [MAX_VREGS]u32 = undefined,
    vbase: [MAX_VREGS]u16 = undefined,
    vlen: [MAX_VREGS]u8 = undefined,
    /// written once, read only where every channel that reads it ran that
    /// write in the same round of its loops
    local: [MAX_VREGS]bool = undefined,
    uni: [MAX_VREGS]bool = undefined,
    /// (copies folded: what each register's uses become)
    repl: [MAX_VREGS]Arg = undefined,
    dead: [MAX_KIR]bool = undefined,
    loc: [MAX_VREGS]Loc = undefined,
    dom: [MAX_VREGS]u32 = undefined,
    open: [MAX_KIR + 1]bool = undefined,
    loops: [MAX_KIR / 2]u32 = undefined,
    nloops: usize = 0,
    start_head: [MAX_KIR + 1]u16 = undefined,
    start_next: [MAX_VREGS]u16 = undefined,
    // the machine
    mi: [MAX_MI]MI = undefined,
    nmi: u32 = 0,
    mo: [MAX_MI]MI = undefined,
    nmo: u32 = 0,
    pos: [MAX_MI + 1]u32 = undefined,
    is_target: [MAX_MI + 1]bool = undefined,
    // the layout
    simd: u8 = 16,
    /// registers a dword vector takes
    vr: u8 = 2,
    axes: u8 = 0,
    cross_regs: u8 = 0,
    gsize_at: u16 = Info.NO_GSIZE,
    uses_lanes: bool = false,
    uses_shared: bool = false,
    uses_barrier: bool = false,
    uses_ret: bool = false,
    ids_at: u8 = 0,
    lanes_at: u8 = 0,
    tmp_at: u8 = 0,
    ntmp: u8 = 0,
    pool_at: u8 = 0,
    pool: [MAX_POOL]u32 = undefined,
    npool: u8 = 0,
    max_pool: u8 = 0,
    /// tests: one of the tries alone (compileWith)
    only: ?u8 = null,
    top: u32 = 0,
    uniforms: u32 = 0,
    // lowering
    cur: u32 = 0,
    scalar: bool = false,
    utmp: u8 = 0,
    vtmp: u8 = 0,
    frames: [MAX_DEPTH]Frame = undefined,
    nframes: usize = 0,
    stats: Stats = .{},
    diag_buf: [256]u8 = undefined,
    diag_len: usize = 0,

    fn fail(w: *Work, e: Error, comptime fmt: []const u8, args: anytype) Error {
        const s = std.fmt.bufPrint(&w.diag_buf, fmt, args) catch w.diag_buf[0..0];
        w.diag_len = s.len;
        @memcpy(last_diag_buf[0..s.len], s);
        last_diag_len = s.len;
        return e;
    }
};

pub const WORK_BYTES = @sizeOf(Work) + @alignOf(Work);

var last_diag_buf: [256]u8 = undefined;
var last_diag_len: usize = 0;

/// The last failed compile's diagnostic, whichever Work it ran in.
pub fn lastDiagnostic() []const u8 {
    return last_diag_buf[0..last_diag_len];
}

// ── Compile ─────────────────────────────────────────────────────────────────

pub fn compile(k: *const kir.Kernel, caps: device.Caps, work: *device.Work, out: []u8) Error!device.Binary {
    const m = work.mark();
    defer work.release(m);
    const w = work.take(Work, 1) orelse return error.OutOfMemory;
    w[0].only = null;
    return compileWith(k, caps, &w[0], out);
}

/// compile, with a Work of the caller's (static).
pub fn compileWith(k: *const kir.Kernel, caps: device.Caps, w: *Work, out: []u8) Error!device.Binary {
    w.diag_len = 0;
    if (k.err) |e| return e;
    w.gen = genOf(caps.target) orelse return error.Unsupported;
    if (caps.subgroup != 16) return w.fail(error.Unsupported, "threads are 16 channels (caps.subgroup {d})", .{caps.subgroup});
    const threads = @as(u64, k.group[0]) * k.group[1] * k.group[2];
    if (threads == 0 or threads > MAX_THREADS * 16) return error.Limits;
    if (k.shared_bytes > 65536) return error.Limits;
    if (k.bindings > MAX_BINDINGS) return error.BadBinding;
    if (k.n > MAX_KIR or k.nv > MAX_VREGS) return error.TooManyInsts;
    w.caps = caps;
    // as it is; without the registers its constants take; with 8 channels
    const tries = [_]struct { simd: u8, pool: u8 }{ .{ .simd = 16, .pool = MAX_POOL }, .{ .simd = 16, .pool = 0 }, .{ .simd = 8, .pool = MAX_POOL } };
    var err: Error = error.TooComplex;
    for (tries, 0..) |t, n| {
        if (w.only) |o| if (n != o) continue;
        if (t.simd == 8 and (threads > MAX_THREADS * 8 or subgroupDependent(k))) break;
        w.simd = t.simd;
        w.vr = t.simd / 8;
        w.max_pool = t.pool;
        if (once(k, w, out)) |bin| return bin else |e| {
            err = e;
            if (e != error.TooManyRegs) return e;
        }
    }
    return err;
}

fn subgroupDependent(k: *const kir.Kernel) bool {
    for (k.code()) |in| switch (in.op) {
        .lane, .subgroup, .shfl, .vote, .ballot => return true,
        else => {},
    };
    return false;
}

fn once(k: *const kir.Kernel, w: *Work, out: []u8) Error!device.Binary {
    w.stats = .{};
    // (the sines first: their expansion is ordinary KIR)
    var sines = false;
    for (k.code()) |in| sines = sines or in.op == .fsin or in.op == .fcos or (in.op == .sel and in.ty == .pred);
    w.k = try kir.expand(k, w.caps, .{ .insts = &w.insts, .tys = &w.tys });
    if (sines) try expandMore(w);
    try shape(w);
    try scan(w);
    fold(w);
    try shape(w);
    try scan(w);
    uniform(w);
    try extendLoops(w);
    try layout(w);
    try allocate(w);
    try lower(w);
    try waits(w);
    try targets(w);
    return binary(w, out);
}

fn binary(w: *Work, out: []u8) Error!device.Binary {
    const n = w.nmo * 16;
    if (out.len < n) return error.NoSpaceLeft;
    for (w.mo[0..w.nmo], 0..) |*m, i| {
        const words = eu.encode(w.gen, &m.in) catch |e| return w.fail(error.Unsupported, "instruction {d} ({s}): {s}", .{ i, @tagName(m.in.op), @errorName(e) });
        for (words, 0..) |x, j| std.mem.writeInt(u32, out[i * 16 + j * 4 ..][0..4], x, .little);
    }
    w.stats.instructions = w.nmo;
    w.stats.regs = w.top;
    w.stats.uniforms = w.uniforms;
    w.stats.simd = w.simd;
    const info = Info{
        .gen = w.gen,
        .simd = w.simd,
        .barrier = w.uses_barrier,
        .shared = w.uses_shared,
        .cross_regs = w.cross_regs,
        .axes = w.axes,
        .gsize_at = w.gsize_at,
        .instructions = w.nmo,
        .shared_bytes = w.k.shared_bytes,
        .regs = w.top,
    };
    return .{
        .target = w.caps.target,
        .code = out[0..n],
        .regs = w.top,
        .shared_bytes = w.k.shared_bytes,
        .group = w.k.group,
        .bindings = w.k.bindings,
        .param_words = w.k.param_words,
        .extra = info.toExtra(),
    };
}

/// The compiled kernel as iga64's text.
pub fn listing(w: *const Work, buf: []u8) []const u8 {
    var at: usize = 0;
    for (w.mo[0..w.nmo], 0..) |*m, i| {
        if (buf.len - at < 300) break;
        const head = std.fmt.bufPrint(buf[at..], "{d:>6}  ", .{i * 16}) catch break;
        at += head.len;
        at += eu.disassemble(w.gen, &m.in, buf[at..]).len;
        buf[at] = '\n';
        at += 1;
    }
    return buf[0..at];
}

// ── The sines ───────────────────────────────────────────────────────────────

/// fsin and fcos as fused multiply-adds: the quarter turn nearest x taken
/// away in two steps, then the two kernels' polynomials (the coefficients
/// are FreeBSD's k_sinf.c and k_cosf.c), picked and signed by the quarter.
/// The instructions move to the end of the storage and are written back
/// expanded.
fn expandMore(w: *Work) Error!void {
    const n = w.k.n;
    const from = MAX_KIR - n;
    std.mem.copyBackwards(Inst, w.insts[from..], w.insts[0..n]);
    const k = &w.k;
    k.n = 0;
    const r = kir.r;
    const u = kir.u;
    const f = kir.f;
    for (from..MAX_KIR) |i| {
        const in = w.insts[i];
        // (one expansion is under 40 instructions)
        if (k.n + 48 > i) return error.TooManyInsts;
        if (in.op == .sel and in.ty == .pred) {
            // (predicates have no select: (a and c) or (b and not c))
            const x = k.op2(.pand, .pred, in.a, in.c);
            const y = k.op2(.pand, .pred, in.b, r(k.op1(.pnot, .pred, in.c)));
            k.set(in.dst, .por, r(x), r(y), kir.no);
            continue;
        }
        if (in.op != .fsin and in.op != .fcos) {
            k.emit(in);
            continue;
        }
        const x = in.a;
        const q = k.op1(.frne, .f32, r(k.op2(.fmul, .f32, x, f(0.636619772367581343))));
        const nq = r(k.op1(.fneg, .f32, r(q)));
        const y0 = k.op3(.ffma, .f32, nq, f(0x1.921fb6p0), x);
        const y = k.op3(.ffma, .f32, nq, f(-0x1.777a5cp-25), r(y0));
        const z = k.op2(.fmul, .f32, r(y), r(y));
        // sine: y + y z (S1 + z (S2 + z (S3 + z S4)))
        var s = k.op3(.ffma, .f32, r(z), f(0.0000027183114939898219064), f(-0.000198393348360966317347));
        s = k.op3(.ffma, .f32, r(z), r(s), f(0.0083333293858894631756));
        s = k.op3(.ffma, .f32, r(z), r(s), f(-0.16666666641626524));
        const yz = k.op2(.fmul, .f32, r(y), r(z));
        s = k.op3(.ffma, .f32, r(yz), r(s), r(y));
        // cosine: 1 + z (C0 + z (C1 + z (C2 + z C3)))
        var c = k.op3(.ffma, .f32, r(z), f(0.0000243904487962774090654), f(-0.00138867637746099294692));
        c = k.op3(.ffma, .f32, r(z), r(c), f(0.0416666233237390631894));
        c = k.op3(.ffma, .f32, r(z), r(c), f(-0.499999997251031003120));
        c = k.op3(.ffma, .f32, r(z), r(c), f(1.0));
        var quarter = k.cvt(.f32, .i32, .rz, r(q));
        if (in.op == .fcos) quarter = k.op2(.iadd, .i32, r(quarter), u(1));
        const odd = k.cmp(.u32, .ne, r(k.op2(.@"and", .u32, r(quarter), u(1))), u(0));
        const v = k.sel(.f32, r(odd), r(c), r(s));
        const sign = k.op2(.shl, .u32, r(k.op2(.@"and", .u32, r(quarter), u(2))), u(30));
        const bits = k.op2(.xor, .u32, r(k.mov(.u32, r(v))), r(sign));
        k.set(in.dst, .mov, r(bits), kir.no, kir.no);
    }
    if (k.err) |e| return e;
}

// ── Analysis ────────────────────────────────────────────────────────────────

fn argReg(a: Arg) ?V {
    return switch (a) {
        .reg => |v| if (v == .none) null else v,
        .imm => null,
    };
}

fn ix(v: V) u16 {
    return @backingInt(v);
}

/// The registers `in` reads (vectors whole), then those it writes.
fn eachReg(in: Inst, ctx: anytype, comptime f: fn (@TypeOf(ctx), u16, bool) void) void {
    const m: kir.Mem = @bitCast(in.aux);
    for ([3]Arg{ in.a, in.b, in.c }, 0..) |a, i| {
        const v = argReg(a) orelse continue;
        const n: u16 = if (in.op == .st and i == 1) kir.memRegs(m) else 1;
        for (0..n) |j| f(ctx, @intCast(ix(v) + j), false);
    }
    if (in.dst != .none) {
        const n: u16 = if (in.op == .ld) kir.memRegs(m) else 1;
        for (0..n) |j| f(ctx, @intCast(ix(in.dst) + j), true);
    }
}

/// The regions, their parents and ends.
fn shape(w: *Work) Error!void {
    var stack: [MAX_DEPTH + 1]u32 = undefined;
    var sp: usize = 0;
    stack[0] = 0;
    w.rparent[0] = 0;
    w.rend[0] = @intCast(w.k.n);
    w.nloops = 0;
    for (w.k.code(), 0..) |in, i_| {
        const i: u32 = @intCast(i_);
        switch (in.op) {
            .@"else", .endif, .endloop => {
                if (sp == 0) return error.Unbalanced;
                w.rend[stack[sp]] = i;
                sp -= 1;
            },
            else => {},
        }
        w.region[i] = stack[sp];
        switch (in.op) {
            .@"if", .@"else", .loop => {
                if (sp == MAX_DEPTH) return w.fail(error.TooComplex, "flow nested over {d} deep", .{MAX_DEPTH});
                w.rparent[i + 1] = stack[sp];
                sp += 1;
                stack[sp] = i + 1;
                if (in.op == .loop) {
                    w.loops[w.nloops] = i;
                    w.nloops += 1;
                }
            },
            else => {},
        }
    }
    if (sp != 0) return error.Unbalanced;
}

const Scan = struct {
    w: *Work,
    i: u32,
    fn ref(s: Scan, x: u16, write: bool) void {
        const w = s.w;
        if (w.first[x] == NONE) w.first[x] = s.i;
        w.last[x] = s.i;
        if (write) {
            if (w.ndef[x] == 0) w.def_at[x] = s.i;
            w.ndef[x] +|= 1;
        } else w.nuse[x] += 1;
    }
};

fn scan(w: *Work) Error!void {
    const k = &w.k;
    const nv = k.nv;
    @memset(w.first[0..nv], NONE);
    @memset(w.last[0..nv], 0);
    @memset(w.ndef[0..nv], 0);
    @memset(w.nuse[0..nv], 0);
    for (0..nv) |x| {
        w.vbase[x] = @intCast(x);
        w.vlen[x] = 1;
    }
    for (k.code(), 0..) |in, i| {
        eachReg(in, Scan{ .w = w, .i = @intCast(i) }, Scan.ref);
        if (in.op == .ld or in.op == .st) {
            const m: kir.Mem = @bitCast(in.aux);
            const n = kir.memRegs(m);
            if (n > 1) if (if (in.op == .ld) in.dst else argReg(in.b)) |v| {
                const b = ix(v);
                for (0..n) |j| {
                    const x = b + j;
                    const free = w.vbase[x] == x and w.vlen[x] == 1;
                    if (!free and !(w.vbase[x] == b and w.vlen[b] == n)) return w.fail(error.Unsupported, "register %{d} in two vectors", .{x});
                }
                for (0..n) |j| w.vbase[b + j] = b;
                w.vlen[b] = n;
            };
        }
    }
    for (0..nv) |x| {
        w.local[x] = false;
        if (w.ndef[x] != 1) continue;
        const d = w.def_at[x];
        w.local[x] = w.first[x] == d and w.last[x] <= w.rend[w.region[d]] and !readsSelf(k.insts[d], @intCast(x));
    }
}

fn readsSelf(in: Inst, x: u16) bool {
    for ([3]Arg{ in.a, in.b, in.c }) |a| if (argReg(a)) |v| if (ix(v) == x) return true;
    return false;
}

fn inVector(w: *const Work, x: u16) bool {
    return w.vlen[w.vbase[x]] != 1;
}

/// Copies and constants folded into their uses, a shift and a mask made one
/// field extract, and what nobody reads dropped.
fn fold(w: *Work) void {
    const k = &w.k;
    const n = k.n;
    @memset(w.dead[0..n], false);
    for (0..k.nv) |x| w.repl[x] = .{ .reg = @fromBackingInt(@intCast(x)) };
    for (k.insts[0..n], 0..) |*in, i| {
        // (what stands for a stored vector must stay its registers)
        const vector = in.op == .st and kir.memRegs(@bitCast(in.aux)) > 1;
        in.a = replaced(w, in.a);
        if (!vector) in.b = replaced(w, in.b);
        in.c = replaced(w, in.c);
        if (in.op == .subgroup) {
            in.op = .mov;
            in.a = kir.u(16);
        }
        if (in.dst == .none) continue;
        const d = ix(in.dst);
        if (in.op == .mov and w.tys[d] != .pred and w.ndef[d] == 1 and !inVector(w, d)) switch (in.a) {
            .imm => w.repl[d] = in.a,
            .reg => |v| if (w.local[d] and w.local[ix(v)]) {
                // the copy lives as long as what it copies must, which
                // stays true only inside the source's own region
                if (w.last[d] <= w.rend[w.region[w.def_at[ix(v)]]]) w.repl[d] = in.a;
            },
        };
        if (in.op == .@"and" and in.a == .imm and in.b == .reg) std.mem.swap(Arg, &in.a, &in.b);
        if (in.op == .@"and" and in.b == .imm and in.a == .reg) shiftAndMask(w, in, @intCast(i));
    }
    // (uses counted again: the folds moved them)
    @memset(w.nuse[0..k.nv], 0);
    const Count = struct {
        w: *Work,
        step: i2,
        fn f(c: @This(), x: u16, write: bool) void {
            if (write) return;
            if (c.step > 0) c.w.nuse[x] += 1 else c.w.nuse[x] -= 1;
        }
    };
    for (k.insts[0..n]) |in| eachReg(in, Count{ .w = w, .step = 1 }, Count.f);
    var i = n;
    while (i > 0) {
        i -= 1;
        const in = k.insts[i];
        if (in.dst == .none or in.op == .atom or in.op == .cas) continue;
        const m: kir.Mem = @bitCast(in.aux);
        const nr: u16 = if (in.op == .ld) kir.memRegs(m) else 1;
        var used = false;
        for (0..nr) |j| used = used or w.nuse[ix(in.dst) + j] != 0;
        if (used) continue;
        w.dead[i] = true;
        eachReg(in, Count{ .w = w, .step = -1 }, Count.f);
    }
    var o: u32 = 0;
    for (0..n) |j| {
        if (w.dead[j]) continue;
        k.insts[o] = k.insts[j];
        o += 1;
    }
    k.n = o;
}

fn replaced(w: *const Work, a: Arg) Arg {
    const v = argReg(a) orelse return a;
    return w.repl[ix(v)];
}

/// (x >> s) & (2^n - 1) is one extract, which is one byte or word region
/// when it falls on one.
fn shiftAndMask(w: *Work, in: *Inst, i: u32) void {
    const m = in.b.imm;
    if (m == 0 or m & (m +% 1) != 0) return;
    const width: u32 = @popCount(m);
    const t = ix(in.a.reg);
    if (!w.local[t] or w.def_at[t] >= i) return;
    const sh = w.k.insts[w.def_at[t]];
    if (sh.op == .shr and sh.b == .imm and sh.b.imm < 32 and sh.b.imm + width <= 32) {
        // (the shift's operand must still hold what it held)
        const x = argReg(sh.a) orelse return;
        if (!w.local[ix(x)] or i > w.rend[w.region[w.def_at[ix(x)]]]) return;
        w.last[ix(x)] = @max(w.last[ix(x)], i);
        in.* = .{ .op = .bfe, .ty = .u32, .dst = in.dst, .a = sh.a, .b = sh.b, .c = kir.u(width), .aux = 0 };
        w.stats.folded += 1;
    } else if (width == 8 or width == 16) {
        in.* = .{ .op = .bfe, .ty = .u32, .dst = in.dst, .a = in.a, .b = kir.u(0), .c = kir.u(width), .aux = 0 };
    }
}

/// Which registers are the same in all of a thread's channels, and so take
/// one dword written once whatever channels run.
///
/// Such a write reaches channels that are off, and on Gen12 a thread can
/// even pass through code none of its channels are in (two threads share an
/// instruction pointer). So a uniform register's reads all come after its
/// first write, inside the region that write is in; other writes are in
/// that region itself or in a loop directly inside it that all channels
/// leave together, and then nothing reads it after the loop.
fn uniform(w: *Work) void {
    const k = &w.k;
    for (0..k.nv) |x_| {
        const x: u16 = @intCast(x_);
        w.uni[x] = w.ndef[x] != 0 and !inVector(w, x) and (w.ndef[x] == 1 or w.tys[x] != .pred);
    }
    var again = true;
    while (again) {
        again = false;
        for (k.code(), 0..) |in, i| {
            if (in.dst == .none) continue;
            const d = ix(in.dst);
            if (!w.uni[d]) continue;
            if (!uniformHere(w, in, @intCast(i))) {
                w.uni[d] = false;
                again = true;
            }
        }
    }
}

fn isUniform(w: *const Work, a: Arg) bool {
    const v = argReg(a) orelse return true;
    return w.uni[ix(v)];
}

fn uniformHere(w: *const Work, in: Inst, i: u32) bool {
    const d = ix(in.dst);
    switch (in.op) {
        // (read only: any place will do)
        .param, .gid, .gsize => if (w.ndef[d] == 1) return true,
        .vote => return w.local[d],
        .mov, .sel, .iadd, .isub, .imul, .imad, .ineg, .iabs, .imin, .imax, .@"and", .@"or", .xor, .not, .shl, .shr, .bfe, .icmp, .fcmp, .pand, .por, .pnot, .fadd, .fsub, .fmul, .fmin, .fmax, .fabs, .fneg, .ffloor, .fceil, .ftrunc, .frne, .cvt => {},
        else => return false,
    }
    if (!isUniform(w, in.a) or !isUniform(w, in.b) or !isUniform(w, in.c)) return false;
    if (w.ndef[d] == 1) return w.local[d];
    const def = w.def_at[d];
    const home = w.region[def];
    if (w.first[d] != def or w.last[d] > w.rend[home] or readsSelf(w.k.insts[def], d)) return false;
    const here = w.region[i];
    if (here == home) return true;
    if (w.rparent[here] != home or w.k.insts[here - 1].op != .loop) return false;
    if (w.last[d] > w.rend[here]) return false;
    // every way out of the loop taken by all or none
    var j = here;
    while (j < w.rend[here]) : (j += 1) {
        const x = w.k.insts[j];
        if (x.op != .brk and x.op != .cont) continue;
        // (of an inner loop: not this one's)
        var g = w.region[j];
        if (!isUniform(w, x.a)) {
            if (innermostLoop(w, g) == here) return false;
            continue;
        }
        while (g != here) : (g = w.rparent[g]) {
            const opener = w.k.insts[g - 1];
            if (opener.op == .loop) break;
            const cond = if (opener.op == .@"if") opener.a else condOfElse(w, g - 1);
            if (!isUniform(w, cond)) return false;
        }
    }
    return true;
}

fn innermostLoop(w: *const Work, from: u32) u32 {
    var g = from;
    while (g != 0) : (g = w.rparent[g]) if (w.k.insts[g - 1].op == .loop) return g;
    return 0;
}

/// The condition of the if an else belongs to.
fn condOfElse(w: *const Work, at: u32) Arg {
    var depth: u32 = 0;
    var i = at;
    while (i > 0) {
        i -= 1;
        switch (w.k.insts[i].op) {
            .endif => depth += 1,
            .@"if" => if (depth == 0) return w.k.insts[i].a else {
                depth -= 1;
            },
            else => {},
        }
    }
    return kir.no;
}

/// A register used in a loop and outside it, or read in the loop where this
/// round has not surely written it, lives through the whole loop.
fn extendLoops(w: *Work) Error!void {
    const nv = w.k.nv;
    // (inner loops end first; loops are in the order they open, so from the
    // last to the first an inner one comes before what holds it)
    var l = w.nloops;
    while (l > 0) {
        l -= 1;
        const s = w.loops[l];
        const e = w.rend[s + 1];
        @memset(w.dom[0..nv], NONE);
        const Ctx = struct {
            w: *Work,
            s: u32,
            e: u32,
            i: u32,
            fn ref(c: @This(), x: u16, write: bool) void {
                const ww = c.w;
                const covered = ww.dom[x] != NONE and c.i <= ww.rend[ww.region[ww.dom[x]]];
                const extend = ww.first[x] < c.s or ww.last[x] > c.e or (!write and !covered);
                if (write and !covered) ww.dom[x] = c.i;
                if (extend) {
                    ww.first[x] = @min(ww.first[x], c.s);
                    ww.last[x] = @max(ww.last[x], c.e);
                }
            }
        };
        for (s + 1..e) |i| eachReg(w.k.insts[i], Ctx{ .w = w, .s = s, .e = e, .i = @intCast(i) }, Ctx.ref);
    }
    // a vector lives as long as any of its registers
    for (0..nv) |x| {
        const b = w.vbase[x];
        if (b == x or w.first[x] == NONE) continue;
        w.first[b] = @min(w.first[b], w.first[x]);
        w.last[b] = @max(w.last[b], w.last[x]);
    }
}

// ── The register file ───────────────────────────────────────────────────────
//
// r0            the hardware's header, kept to the end
// r1..          the common payload, then the local ids; free for others
//               after their last use
// ..            the constant pool, then what allocate hands out
// ..r125        temporaries
// r126          the channels' numbers, 0..15 (when used)
// r127          a register of dword temporaries; the end's message

const LANES_REG = 126;
const UTMP_REG = 127;

/// The vector temporaries the lowering of `in` takes.
fn tempsFor(w: *const Work, in: Inst) u8 {
    return switch (in.op) {
        .ld => 1,
        .st => if (w.gen == .gen8) 1 + kir.memRegs(@bitCast(in.aux)) else 2,
        .atom => 2,
        .cas => 3,
        .imul => 2,
        .imad => 3,
        .imulhi => 5,
        .dot4 => if (w.gen == .gen12) 0 else 4,
        .fmin, .fmax => 4,
        .cvt, .shfl => 1,
        .barrier => 2,
        .bfe => 3,
        .icmp, .fcmp, .pand, .por, .pnot, .vote => 1,
        else => 0,
    };
}

fn layout(w: *Work) Error!void {
    const k = &w.k;
    w.axes = 0;
    w.gsize_at = Info.NO_GSIZE;
    w.uses_lanes = false;
    w.uses_shared = false;
    w.uses_barrier = false;
    w.uses_ret = false;
    w.npool = 0;
    var words: u32 = k.param_words;
    var temps: u8 = 0;
    for (k.code(), 0..) |in, i| {
        temps = @max(temps, tempsFor(w, in));
        switch (in.op) {
            .tid => w.axes = @max(w.axes, @as(u8, @intCast(in.aux)) + 1),
            .gsize => if (w.gsize_at == Info.NO_GSIZE) {
                w.gsize_at = @intCast(words);
                words += 3;
            },
            .lane => w.uses_lanes = true,
            .shfl => if (in.b == .reg or in.aux != @backingInt(kir.Shfl.idx)) {
                w.uses_lanes = true;
            },
            .ld, .st, .atom, .cas => {
                const m: kir.Mem = @bitCast(in.aux);
                if (m.space == .shared) w.uses_shared = true;
            },
            .barrier => w.uses_barrier = true,
            .ret => w.uses_ret = true,
            else => {},
        }
        poolConstants(w, in, w.region[i] != 0);
    }
    // (no scalar temporary is ever a pair of registers)
    w.ntmp = temps;
    w.cross_regs = @intCast(@min(255, (words + 7) / 8));
    if (w.cross_regs > 60) return w.fail(error.TooComplex, "{d} parameter words", .{words});
    w.ids_at = 1 + w.cross_regs;
    w.pool_at = w.ids_at + w.axes;
    w.tmp_at = @intCast(126 - temps * w.vr);
    w.lanes_at = LANES_REG;
}

/// Constants an instruction needs in a register, kept in one if there is
/// room (those in loops, mostly).
fn poolConstants(w: *Work, in: Inst, inside: bool) void {
    if (!inside) return;
    const three = in.op == .ffma or in.op == .fmad or in.op == .dot4;
    const first_only = switch (in.op) {
        .shl, .shr => true,
        else => false,
    };
    for ([3]Arg{ in.a, in.b, in.c }, 0..) |a, i| {
        if (a != .imm or !(three or (first_only and i == 0))) continue;
        for (w.pool[0..w.npool]) |x| {
            if (x == a.imm) break;
        } else if (w.npool < w.max_pool) {
            w.pool[w.npool] = a.imm;
            w.npool += 1;
        }
    }
}

/// Whether `in`'s lowering writes its result before it has read every
/// operand: then the result shares no register with them.
fn early(in: Inst) bool {
    return switch (in.op) {
        .shfl => true,
        else => false,
    };
}

const Alloc = struct {
    /// the instruction from which each register is free again
    free_at: [128]u32 = [_]u32{0} ** 128,
    /// a register of dwords, each with its own
    dwords: [128]bool = [_]bool{false} ** 128,
    slot: [128][8]u32 = undefined,
    flag: [2]u32 = .{ 0, 0 },
    lo: u32,
    hi: u32,

    /// `n` registers in a row (whole vectors: at even places, so that an
    /// operand and a result either coincide or are apart).
    fn regs(a: *Alloc, n: u32, step: u32, now: u32) ?u32 {
        var g = std.mem.alignForward(u32, a.lo, step);
        search: while (g + n <= a.hi) : (g += step) {
            for (g..g + n) |x| if (a.free_at[x] > now) continue :search;
            for (g..g + n) |x| a.dwords[x] = false;
            return g;
        }
        return null;
    }

    /// A dword; its byte in the register file.
    fn dword(a: *Alloc, now: u32, until: u32) ?u32 {
        for (a.lo..a.hi) |g| {
            if (!a.dwords[g] or a.free_at[g] <= now) continue;
            for (0..8) |s| if (a.slot[g][s] <= now) {
                a.slot[g][s] = until;
                a.free_at[g] = @max(a.free_at[g], until + 1);
                return @intCast(g * 32 + s * 4);
            };
        }
        // (from the top, away from the vectors)
        var g = a.hi;
        while (g > a.lo) {
            g -= 1;
            if (a.free_at[g] > now) continue;
            a.dwords[g] = true;
            a.slot[g] = [_]u32{0} ** 8;
            a.slot[g][0] = until;
            a.free_at[g] = until + 1;
            return g * 32;
        }
        return null;
    }
};

fn allocate(w: *Work) Error!void {
    const k = &w.k;
    const n = k.n;
    const nv = k.nv;
    var al = Alloc{ .lo = 1, .hi = w.tmp_at };
    // (free_at: position p is numbered 2p + 2 when an operand read there
    // dies, a result begins at 2p + 2, or 2p + 1 when it must not share)
    const pool_regs = (@as(u32, w.npool) + 7) / 8;
    for (w.pool_at..w.pool_at + pool_regs) |g| {
        if (g >= w.tmp_at) return error.TooManyRegs;
        al.free_at[g] = NONE;
    }
    w.uniforms = 0;
    @memset(w.start_head[0 .. n + 1], 0xffff);
    var x: usize = nv;
    while (x > 0) {
        x -= 1;
        w.loc[x] = .{};
        if (w.vbase[x] != x or w.first[x] == NONE) continue;
        const f = w.first[x];
        // what the payload holds stays there
        if (w.ndef[x] == 1 and w.uni[x]) {
            const in = k.insts[w.def_at[x]];
            const at: ?u32 = switch (in.op) {
                .gid => 4 * @as(u32, switch (in.aux) {
                    0 => 1,
                    1 => 6,
                    else => 7,
                }),
                .param => 32 + 4 * in.aux,
                .gsize => 32 + 4 * (w.gsize_at + in.aux),
                else => null,
            };
            if (at) |a| {
                w.loc[x] = .{ .kind = .uni, .x = a };
                w.uniforms += 1;
                if (a >= 32) al.free_at[a / 32] = @max(al.free_at[a / 32], 2 * w.last[x] + 3);
                continue;
            }
        }
        w.start_next[x] = w.start_head[f];
        w.start_head[f] = @intCast(x);
    }
    for (k.code(), 0..) |in, i| if (in.op == .tid) {
        const g = w.ids_at + in.aux;
        // (read again in every round of the loops around it)
        var until: u32 = @intCast(i);
        var g2 = w.region[i];
        while (g2 != 0) : (g2 = w.rparent[g2]) if (k.insts[g2 - 1].op == .loop) {
            until = @max(until, w.rend[g2]);
        };
        al.free_at[g] = @max(al.free_at[g], 2 * until + 3);
    };
    var top: u32 = w.pool_at + pool_regs;
    for (0..n) |i| {
        const share = !early(k.insts[i]);
        const now: u32 = 2 * @as(u32, @intCast(i)) + @as(u32, if (share) 2 else 1);
        var v = w.start_head[i];
        while (v != 0xffff) : (v = w.start_next[v]) {
            const until = 2 * w.last[v] + 2;
            if (w.tys[v] == .pred) {
                // a flag for those used soon, a dword for the others
                if (w.last[v] - w.first[v] < 64) {
                    const f: ?u32 = if (al.flag[0] <= now) 0 else if (al.flag[1] <= now) 1 else null;
                    if (f) |y| {
                        al.flag[y] = until;
                        w.loc[v] = .{ .kind = .flag, .x = 2 + y };
                        continue;
                    }
                }
                const at = al.dword(now, until) orelse return tooMany(w, i);
                w.loc[v] = .{ .kind = .slot, .x = at };
                continue;
            }
            if (w.uni[v]) {
                const at = al.dword(now, until) orelse return tooMany(w, i);
                w.loc[v] = .{ .kind = .uni, .x = at };
                w.uniforms += 1;
                continue;
            }
            const len = @as(u32, w.vlen[v]) * w.vr;
            const g = al.regs(len, w.vr, now) orelse return tooMany(w, i);
            for (g..g + len) |y| al.free_at[y] = until;
            top = @max(top, g + len);
            for (0..w.vlen[v]) |j| w.loc[v + j] = .{ .kind = .vec, .x = g + @as(u32, @intCast(j)) * w.vr };
        }
    }
    w.top = top;
}

fn tooMany(w: *Work, i: usize) Error {
    return w.fail(error.TooManyRegs, "out of registers at instruction {d} of {d} ({s})", .{ i, w.k.n, w.k.name });
}

// ── Lowering ────────────────────────────────────────────────────────────────

fn put(w: *Work, in: eu.Inst) Error!*MI {
    if (w.nmi == MAX_MI) return w.fail(error.TooComplex, "more than {d} instructions", .{MAX_MI});
    const m = &w.mi[w.nmi];
    m.* = .{ .in = in };
    w.nmi += 1;
    return m;
}

/// log2 of the thread's channels
fn wide(w: *const Work) u3 {
    return if (w.simd == 16) 4 else 3;
}

/// An instruction as wide as what is computed: every channel, or one.
fn alu(w: *Work, op: eu.Op, d: Opd, a: Opd, b: ?Opd) Error!*eu.Inst {
    const m = try put(w, .{
        .op = op,
        .exec = if (w.scalar) 0 else wide(w),
        .nomask = w.scalar,
        .dst = d,
        .src = .{ a, b orelse Opd{}, .{} },
    });
    return &m.in;
}

/// The same for all channels, whatever runs: `exec` (log2) of them.
fn always(w: *Work, exec: u3, op: eu.Op, d: Opd, a: Opd, b: ?Opd) Error!*eu.Inst {
    const m = try put(w, .{ .op = op, .exec = exec, .nomask = true, .dst = d, .src = .{ a, b orelse Opd{}, .{} } });
    return &m.in;
}

fn size(ty: eu.Type) u8 {
    return ty.bytes();
}

/// A vector's region for elements of `ty` in dwords.
fn vregion(ty: eu.Type) Region {
    return switch (size(ty)) {
        1 => Region.v8s4,
        2 => Region.v8s2,
        else => Region.v8,
    };
}

fn vecSrc(g: u32, ty: eu.Type) Opd {
    return eu.grf(g, ty, vregion(ty));
}
fn dwordSrc(at: u32, ty: eu.Type) Opd {
    var o = eu.grf(at / 32, ty, Region.scalar);
    o.sub = @intCast(at % 32);
    return o;
}
/// A dword-stride destination.
fn vecDst(g: u32, ty: eu.Type) Opd {
    var o = eu.dstGrf(g, ty);
    o.region.hs = if (size(ty) == 2) 2 else 1;
    return o;
}
fn dwordDst(at: u32, ty: eu.Type) Opd {
    var o = vecDst(at / 32, ty);
    o.sub = @intCast(at % 32);
    return o;
}
fn immOf(x: u32, ty: eu.Type) Opd {
    return switch (ty) {
        .f => eu.immF(x),
        .d => eu.immD(@bitCast(x)),
        .uw => eu.immUw(@truncate(x)),
        else => eu.immUd(x),
    };
}

/// A temporary dword: its byte.
fn utmp(w: *Work) Error!u32 {
    if (w.utmp == 8) return w.fail(error.TooComplex, "out of dword temporaries ({s})", .{@tagName(w.k.insts[w.cur].op)});
    w.utmp += 1;
    return UTMP_REG * 32 + 4 * @as(u32, w.utmp - 1);
}
/// `n` temporary vectors in a row: the first register.
fn vtmp(w: *Work, n: u8) Error!u32 {
    if (w.vtmp + n > w.ntmp) return w.fail(error.TooComplex, "out of vector temporaries ({s})", .{@tagName(w.k.insts[w.cur].op)});
    w.vtmp += n;
    return @as(u32, w.tmp_at) + (w.vtmp - n) * w.vr;
}
/// A temporary of the width being computed.
const Tmp = struct {
    at: u32,
    one: bool,
    fn src(t: Tmp, ty: eu.Type) Opd {
        return if (t.one) dwordSrc(t.at, ty) else vecSrc(t.at, ty);
    }
    /// the upper half word
    fn high(t: Tmp, ty: eu.Type) Opd {
        var o = t.src(ty);
        o.sub += 2;
        return o;
    }
    fn dst(t: Tmp, ty: eu.Type) Opd {
        return if (t.one) dwordDst(t.at, ty) else vecDst(t.at, ty);
    }
};
fn tmp(w: *Work) Error!Tmp {
    return if (w.scalar) .{ .at = try utmp(w), .one = true } else .{ .at = try vtmp(w, 1), .one = false };
}

/// A constant in a register: the pool's, or a temporary.
fn constant(w: *Work, x: u32, ty: eu.Type) Error!Opd {
    for (w.pool[0..w.npool], 0..) |p, i| if (p == x) return dwordSrc(@as(u32, w.pool_at) * 32 + 4 * @as(u32, @intCast(i)), ty);
    const t = try utmp(w);
    _ = try always(w, 0, .mov, dwordDst(t, .ud), eu.immUd(x), null);
    return dwordSrc(t, ty);
}

/// The operand, an immediate if it is a constant.
fn src(w: *Work, a: Arg, ty: eu.Type) Error!Opd {
    return switch (a) {
        .imm => |x| immOf(x, ty),
        .reg => |v| switch (w.loc[ix(v)].kind) {
            .vec => vecSrc(w.loc[ix(v)].x, ty),
            .uni => dwordSrc(w.loc[ix(v)].x, ty),
            else => w.fail(error.BadOperand, "register %{d} read as a value", .{ix(v)}),
        },
    };
}
/// The operand in a register.
fn reg(w: *Work, a: Arg, ty: eu.Type) Error!Opd {
    return if (a == .imm) constant(w, a.imm, ty) else src(w, a, ty);
}
fn dst(w: *Work, v: V, ty: eu.Type) Error!Opd {
    const l = w.loc[ix(v)];
    return switch (l.kind) {
        .vec => vecDst(l.x, ty),
        .uni => dwordDst(l.x, ty),
        else => w.fail(error.BadOperand, "register %{d} written as a value", .{ix(v)}),
    };
}

fn neg(o: Opd) Opd {
    var x = o;
    if (x.file == .imm) {
        x.imm = if (x.ty == .f) x.imm ^ 0x8000_0000 else @as(u32, 0) -% @as(u32, @truncate(x.imm));
    } else x.neg = !x.neg;
    return x;
}

fn intTy(ty: Ty) eu.Type {
    return if (ty == .i32) .d else .ud;
}

/// Two operands of an operation that does not mind their order: a constant
/// second, where an immediate may stand.
fn pair(w: *Work, a: Arg, b: Arg, ty: eu.Type) Error![2]Opd {
    if (a == .imm and b != .imm) return .{ try src(w, b, ty), try src(w, a, ty) };
    return .{ try reg(w, a, ty), try src(w, b, ty) };
}

// ── Predicates ──

fn flagReg(f: u2) Opd {
    return eu.arf(eu.Arf.f0 + @as(u8, f >> 1), @as(u8, f & 1) * 2, .uw, Region.scalar);
}
fn flagDst(f: u2) Opd {
    var o = flagReg(f);
    o.region.hs = 1;
    return o;
}
fn r0ud() Opd {
    return eu.grf(0, .ud, Region.scalar);
}

/// The flag that holds predicate `a` (brought to f0.0 if it lives in a
/// register).
fn flagOf(w: *Work, a: Arg) Error!u2 {
    const m = try maskOf(w, a);
    if (m.file == .arf) return @intCast((m.nr - eu.Arf.f0) * 2 + m.sub / 2);
    _ = try always(w, 0, .mov, flagDst(0), m, null);
    return 0;
}

/// A predicate's mask as an operand: a flag, a word of a register, or a
/// constant.
fn maskOf(w: *Work, a: Arg) Error!Opd {
    return switch (a) {
        .imm => |x| eu.immUw(if (x != 0) 0xffff else 0),
        .reg => |v| switch (w.loc[ix(v)].kind) {
            .flag => flagReg(@intCast(w.loc[ix(v)].x)),
            .slot => dwordSrc(w.loc[ix(v)].x, .uw),
            else => w.fail(error.BadOperand, "register %{d} read as a predicate", .{ix(v)}),
        },
    };
}

/// The same, never a flag (which only a first operand may be).
fn maskReg(w: *Work, a: Arg) Error!Opd {
    const m = try maskOf(w, a);
    if (m.file != .arf) return m;
    const t = try utmp(w);
    _ = try always(w, 0, .mov, dwordDst(t, .uw), m, null);
    return dwordSrc(t, .uw);
}

/// Writes predicate `v` from the mask `m` (all channels' bits known).
fn setMask(w: *Work, v: V, m: Opd) Error!void {
    const x = ix(v);
    const l = w.loc[x];
    if (w.local[x]) {
        const d = if (l.kind == .flag) flagDst(@intCast(l.x)) else dwordDst(l.x, .uw);
        _ = try always(w, 0, .mov, d, m, null);
        return;
    }
    // only the channels here: the mask as a number in each, then a compare
    _ = try always(w, 0, .mov, flagDst(0), m, null);
    const t = try vtmp(w, 1);
    _ = try always(w, wide(w), .mov, vecDst(t, .ud), eu.immUd(0), null);
    const set1 = try always(w, wide(w), .mov, vecDst(t, .ud), eu.immUd(1), null);
    set1.pred = eu.Pred.normal;
    try compareInto(w, v, Cond.ne, vecSrc(t, .ud), eu.immUd(0));
}

/// Predicate `v` = a <cond> b, in the channels here (the others keep theirs
/// where that matters).
fn compareInto(w: *Work, v: V, cond: u4, a: Opd, b: Opd) Error!void {
    const x = ix(v);
    const l = w.loc[x];
    const f: u2 = if (l.kind == .flag) @intCast(l.x) else 0;
    if (l.kind == .slot and !w.local[x]) _ = try always(w, 0, .mov, flagDst(0), dwordSrc(l.x, .uw), null);
    const m = try put(w, .{ .op = .cmp, .exec = wide(w), .nomask = w.uni[x], .cond = cond, .flag = f, .dst = eu.nullReg(a.ty), .src = .{ a, b, .{} } });
    _ = m;
    if (l.kind == .slot) _ = try always(w, 0, .mov, dwordDst(l.x, .uw), flagReg(0), null);
}

fn condOf(c: kir.Cmp, swapped: bool) u4 {
    return switch (c) {
        .eq => Cond.eq,
        .ne => Cond.ne,
        .lt => if (swapped) Cond.gt else Cond.lt,
        .le => if (swapped) Cond.ge else Cond.le,
        .gt => if (swapped) Cond.lt else Cond.gt,
        .ge => if (swapped) Cond.le else Cond.ge,
    };
}

// ── The kernel ──

fn lower(w: *Work) Error!void {
    w.nmi = 0;
    w.nframes = 0;
    try prologue(w);
    for (w.k.code(), 0..) |in, i| {
        w.cur = @intCast(i);
        w.utmp = 0;
        w.vtmp = 0;
        w.scalar = in.dst != .none and w.uni[ix(in.dst)] and w.tys[ix(in.dst)] != .pred;
        try one(w, in);
    }
    w.scalar = false;
    if (w.uses_ret) {
        // where the channels that returned meet
        const m = try put(w, .{ .op = .halt, .exec = wide(w) });
        m.to = NONE;
    }
    // the end: r0 to the thread spawner, from the last registers
    _ = try always(w, 3, .mov, eu.dstGrf(127, .ud), eu.grf(0, .ud, Region.v8), null);
    _ = try put(w, .{ .op = .send, .exec = if (w.gen == .gen12) 3 else 0, .nomask = true, .sfid = eu.Sfid.spawner, .desc = 0x0200_0010, .eot = true, .dst = eu.nullReg(.ud), .src = .{ eu.grf(127, .ud, Region.v8), .{}, .{} } });
}

fn prologue(w: *Work) Error!void {
    // (KIR flushes singles' denormals or keeps them; halves' are kept)
    try control(w, .@"or", if (w.caps.denormals == .preserve) 0x4c0 else 0x400);
    if (w.uses_lanes) {
        const lo = eu.dstGrf(w.lanes_at, .uw);
        var hi = lo;
        hi.sub = 16;
        _ = try always(w, 3, .mov, lo, .{ .file = .imm, .ty = .uv, .imm = 0x7654_3210 }, null);
        _ = try always(w, 3, .add, hi, eu.grf(w.lanes_at, .uw, Region.v8), eu.immUw(8));
    }
    for (w.pool[0..w.npool], 0..) |x, i| {
        _ = try always(w, 0, .mov, dwordDst(@as(u32, w.pool_at) * 32 + 4 * @as(u32, @intCast(i)), .ud), eu.immUd(x), null);
    }
}

/// The control register (rounding, denormals): the pipeline is emptied
/// around it.
fn control(w: *Work, op: eu.Op, x: u32) Error!void {
    var d = eu.arf(eu.Arf.cr0, 0, .ud, Region.scalar);
    const s = d;
    d.region.hs = 1;
    const in = try always(w, 0, op, d, s, eu.immUd(x));
    if (w.gen != .gen12) in.thread = 2;
}

fn one(w: *Work, in: Inst) Error!void {
    switch (in.op) {
        .mov => {
            if (w.tys[ix(in.dst)] == .pred) return setMask(w, in.dst, try maskOf(w, in.a));
            _ = try alu(w, .mov, try dst(w, in.dst, .ud), try src(w, in.a, .ud), null);
        },
        .sel => return select(w, in),
        .iadd => try simple(w, .add, in, .ud),
        .@"and" => try simple(w, .@"and", in, .ud),
        .@"or" => try simple(w, .@"or", in, .ud),
        .xor => try simple(w, .xor, in, .ud),
        .fadd => try simple(w, .add, in, .f),
        .fmul => try simple(w, .mul, in, .f),
        .isub, .fsub => {
            const ty: eu.Type = if (in.op == .isub) .d else .f;
            if (in.a == .imm and in.b != .imm) {
                // a - b = -b + a
                _ = try alu(w, .add, try dst(w, in.dst, ty), neg(try src(w, in.b, ty)), try src(w, in.a, ty));
            } else _ = try alu(w, .add, try dst(w, in.dst, ty), try reg(w, in.a, ty), neg(try src(w, in.b, ty)));
        },
        .imul => return multiply(w, try dst(w, in.dst, .ud), in.a, in.b, null),
        .imad => return multiply(w, try dst(w, in.dst, .ud), in.a, in.b, in.c),
        .imulhi => return multiplyHigh(w, in),
        .ineg => _ = try alu(w, .mov, try dst(w, in.dst, .d), neg(try reg(w, in.a, .d)), null),
        .iabs => {
            var a = try reg(w, in.a, .d);
            a.abs = true;
            _ = try alu(w, .mov, try dst(w, in.dst, .d), a, null);
        },
        .imin, .imax => {
            const ty = intTy(in.ty);
            const p = try pair(w, in.a, in.b, ty);
            (try alu(w, .sel, try dst(w, in.dst, ty), p[0], p[1])).cond = if (in.op == .imin) Cond.lt else Cond.ge;
        },
        .not => _ = try alu(w, .not, try dst(w, in.dst, .ud), try reg(w, in.a, .ud), null),
        .shl => _ = try alu(w, .shl, try dst(w, in.dst, .ud), try reg(w, in.a, .ud), try count(w, in.b)),
        .shr => {
            const ty = intTy(in.ty);
            _ = try alu(w, if (in.ty == .i32) .asr else .shr, try dst(w, in.dst, ty), try reg(w, in.a, ty), try count(w, in.b));
        },
        .bfe => return extract(w, in),
        .dot4 => return dot(w, in),
        .icmp, .fcmp => {
            const ty: eu.Type = if (in.op == .fcmp) .f else intTy(in.ty);
            const c: kir.Cmp = @fromBackingInt(@intCast(in.aux));
            const swap = in.a == .imm and in.b != .imm;
            const p = try pair(w, in.a, in.b, ty);
            return compareInto(w, in.dst, condOf(c, swap), p[0], p[1]);
        },
        .pand, .por => {
            const t = try utmp(w);
            const a = try maskOf(w, in.a);
            const b = try maskReg(w, in.b);
            const swap = a.file == .imm;
            const first = if (swap and b.file == .imm) try maskConst(w, a) else if (swap) b else a;
            _ = try always(w, 0, if (in.op == .pand) .@"and" else .@"or", dwordDst(t, .uw), first, if (swap and b.file != .imm) a else b);
            return setMask(w, in.dst, dwordSrc(t, .uw));
        },
        .pnot => {
            const t = try utmp(w);
            _ = try always(w, 0, .not, dwordDst(t, .uw), try maskReg(w, in.a), null);
            return setMask(w, in.dst, dwordSrc(t, .uw));
        },
        .vote => return vote(w, in),
        .ffma, .fmad => {
            // (operands first: a constant may take an instruction of its own)
            const b = try reg(w, in.b, .f);
            const m = try alu(w, .mad, try dst(w, in.dst, .f), try reg(w, in.c, .f), try reg(w, in.a, .f));
            m.src[2] = b;
        },
        .fmin, .fmax => return minMax(w, in),
        .fabs => _ = try alu(w, .@"and", try dst(w, in.dst, .ud), try reg(w, in.a, .ud), eu.immUd(0x7fff_ffff)),
        .fneg => _ = try alu(w, .xor, try dst(w, in.dst, .ud), try reg(w, in.a, .ud), eu.immUd(0x8000_0000)),
        .ffloor => try unary(w, .rndd, in),
        .fceil => try unary(w, .rndu, in),
        .ftrunc => try unary(w, .rndz, in),
        .frne => try unary(w, .rnde, in),
        .frcp => try math(w, eu.Math.inv, in),
        .frsq => try math(w, eu.Math.rsqt, in),
        .fexp2 => try math(w, eu.Math.exp, in),
        .flog2 => try math(w, eu.Math.log, in),
        .cvt => return convert(w, in),
        .tid => {
            const v = eu.grf(w.ids_at + in.aux, .uw, Region.v8);
            _ = try alu(w, .mov, try dst(w, in.dst, .ud), v, null);
        },
        .lane => _ = try alu(w, .mov, try dst(w, in.dst, .ud), eu.grf(w.lanes_at, .uw, Region.v8), null),
        .param, .gid, .gsize => {
            const at: u32 = switch (in.op) {
                .param => 32 + 4 * in.aux,
                .gsize => 32 + 4 * (w.gsize_at + in.aux),
                else => 4 * @as(u32, switch (in.aux) {
                    0 => 1,
                    1 => 6,
                    else => 7,
                }),
            };
            const l = w.loc[ix(in.dst)];
            if (l.kind == .uni and l.x == at) return;
            _ = try alu(w, .mov, try dst(w, in.dst, .ud), dwordSrc(at, .ud), null);
        },
        .ld, .st, .atom, .cas => return memory(w, in),
        .barrier => return barrier(w),
        .shfl => return shuffle(w, in),
        .@"if" => {
            const f = try flagOf(w, in.a);
            try push(w, .{ .loop = false, .at = w.nmi });
            const m = try put(w, .{ .op = .@"if", .exec = wide(w), .pred = eu.Pred.normal, .flag = f });
            m.to = NONE;
        },
        .@"else" => {
            w.frames[w.nframes - 1].els = w.nmi;
            _ = try put(w, .{ .op = .@"else", .exec = wide(w), .ctrl28 = w.gen == .gen8 or w.gen == .gen9 });
        },
        .endif => {
            w.nframes -= 1;
            const fr = w.frames[w.nframes];
            // (before Gen11 the else jumps to an instruction before the
            // endif, not to it: Wa_220160235)
            if (fr.els != NONE and (w.gen == .gen8 or w.gen == .gen9)) {
                w.mi[fr.els].to2 = w.nmi;
                _ = try put(w, .{ .op = .nop });
            }
            if (fr.els != NONE) w.mi[fr.els].to = w.nmi;
            w.mi[fr.at].to = w.nmi;
            w.mi[fr.at].to2 = fr.els;
            _ = try put(w, .{ .op = .endif, .exec = wide(w) });
        },
        .loop => try push(w, .{ .loop = true, .at = w.nmi }),
        .brk, .cont => {
            const f = try flagOf(w, in.a);
            const m = try put(w, .{ .op = if (in.op == .brk) .@"break" else .cont, .exec = wide(w), .pred = eu.Pred.normal, .flag = f });
            // (the loop's while, once it is known: chained from the frame)
            var i = w.nframes;
            while (i > 0 and !w.frames[i - 1].loop) i -= 1;
            if (i == 0) return error.Unbalanced;
            m.to2 = w.frames[i - 1].els;
            w.frames[i - 1].els = w.nmi - 1;
        },
        .endloop => {
            w.nframes -= 1;
            const fr = w.frames[w.nframes];
            var at = fr.els;
            while (at != NONE) {
                const next = w.mi[at].to2;
                w.mi[at].to = w.nmi;
                w.mi[at].to2 = NONE;
                at = next;
            }
            const m = try put(w, .{ .op = .@"while", .exec = wide(w) });
            m.to = fr.at;
        },
        .ret => _ = try put(w, .{ .op = .halt, .exec = wide(w) }),
        .fdiv, .fsqrt, .ballot, .fsin, .fcos, .subgroup => return w.fail(error.Unsupported, "{s} was not expanded", .{@tagName(in.op)}),
        .tex => return w.fail(error.Unsupported, "texture sampling", .{}),
    }
}

fn push(w: *Work, f: Frame) Error!void {
    if (w.nframes == MAX_DEPTH) return error.TooComplex;
    w.frames[w.nframes] = f;
    w.nframes += 1;
}

fn maskConst(w: *Work, a: Opd) Error!Opd {
    const t = try utmp(w);
    _ = try always(w, 0, .mov, dwordDst(t, .uw), a, null);
    return dwordSrc(t, .uw);
}

/// An operation of two operands whose order does not matter.
fn simple(w: *Work, op: eu.Op, in: Inst, ty: eu.Type) Error!void {
    const p = try pair(w, in.a, in.b, ty);
    _ = try alu(w, op, try dst(w, in.dst, ty), p[0], p[1]);
}

fn unary(w: *Work, op: eu.Op, in: Inst) Error!void {
    _ = try alu(w, op, try dst(w, in.dst, .f), try reg(w, in.a, .f), null);
}

fn math(w: *Work, f: u4, in: Inst) Error!void {
    const m = try alu(w, .math, try dst(w, in.dst, .f), try reg(w, in.a, .f), null);
    m.cond = f;
    // (Intel's compiler and assembler leave the second operand's bits zero:
    // on Gen12 those are a byte's type)
    if (w.gen == .gen12) m.src[1].ty = .ub;
}

/// A shift's count: the hardware reads its low 5 bits.
fn count(w: *Work, a: Arg) Error!Opd {
    return if (a == .imm) eu.immUd(a.imm & 31) else src(w, a, .ud);
}

fn select(w: *Work, in: Inst) Error!void {
    const d = try dst(w, in.dst, .ud);
    if (in.a == .imm and in.b == .imm) {
        const b = try reg(w, in.b, .ud);
        const f = try flagOf(w, in.c);
        // (the constant that has a register is what is kept)
        const m = try alu(w, .sel, d, b, eu.immUd(in.a.imm));
        m.pred = eu.Pred.normal;
        m.pred_inv = true;
        m.flag = f;
        return;
    }
    const swap = in.a == .imm;
    const a = try src(w, if (swap) in.b else in.a, .ud);
    const b = try src(w, if (swap) in.a else in.b, .ud);
    const f = try flagOf(w, in.c);
    const m = try alu(w, .sel, d, a, b);
    m.pred = eu.Pred.normal;
    m.pred_inv = swap;
    m.flag = f;
}

/// d = a * b + c, mod 2^32: the multiplier is 32 by 16 bits on every part
/// (32 by 32 is slow on the older ones, gone on the newer).
fn multiply(w: *Work, d: Opd, a_: Arg, b_: Arg, c: ?Arg) Error!void {
    var a = a_;
    var b = b_;
    if (a == .imm) std.mem.swap(Arg, &a, &b);
    if (b == .imm) {
        const x = if (a == .imm) a.imm *% b.imm else b.imm;
        if (a == .imm or x == 0) {
            const v = if (a == .imm) x else 0;
            if (c) |cc| {
                _ = try alu(w, .add, d, try reg(w, cc, .ud), eu.immUd(v));
            } else _ = try alu(w, .mov, d, eu.immUd(v), null);
            return;
        }
        if (x < 0x1_0000 or @popCount(x) == 1) {
            const t = if (c != null) try tmp(w) else null;
            const to = if (t) |y| y.dst(.ud) else d;
            if (@popCount(x) == 1) {
                _ = try alu(w, .shl, to, try src(w, a, .ud), eu.immUd(@ctz(x)));
            } else _ = try alu(w, .mul, to, try src(w, a, .ud), eu.immUw(@truncate(x)));
            if (c) |cc| _ = try alu(w, .add, d, t.?.src(.ud), try src(w, cc, .ud));
            return;
        }
    }
    const lo = try tmp(w);
    const hi = try tmp(w);
    _ = try alu(w, .mul, lo.dst(.ud), try src(w, a, .ud), try half(w, b, false));
    _ = try alu(w, .mul, hi.dst(.ud), try src(w, a, .ud), try half(w, b, true));
    _ = try alu(w, .shl, hi.dst(.ud), hi.src(.ud), eu.immUd(16));
    if (c) |cc| {
        _ = try alu(w, .add, lo.dst(.ud), lo.src(.ud), hi.src(.ud));
        _ = try alu(w, .add, d, lo.src(.ud), try src(w, cc, .ud));
    } else _ = try alu(w, .add, d, lo.src(.ud), hi.src(.ud));
}

/// The low or high 16 bits of an operand, unsigned.
fn half(w: *Work, a: Arg, high: bool) Error!Opd {
    if (a == .imm) return eu.immUw(@truncate(if (high) a.imm >> 16 else a.imm));
    var o = try src(w, a, .uw);
    if (high) o.sub += 2;
    return o;
}

/// The upper 32 bits of the product, from four 16 by 16-bit ones.
fn multiplyHigh(w: *Work, in: Inst) Error!void {
    const a = if (in.a == .imm) in.b else in.a;
    const b = if (in.a == .imm) in.a else in.b;
    if (a == .imm) {
        const x = if (in.ty == .i32)
            @as(u32, @truncate(@as(u64, @bitCast((@as(i64, @as(i32, @bitCast(a.imm))) * @as(i32, @bitCast(b.imm))) >> 32))))
        else
            @as(u32, @intCast((@as(u64, a.imm) * b.imm) >> 32));
        _ = try alu(w, .mov, try dst(w, in.dst, .ud), eu.immUd(x), null);
        return;
    }
    const al = try half(w, a, false);
    const ah = try half(w, a, true);
    const bl = try half(w, b, false);
    const bh = try half(w, b, true);
    const low = try tmp(w);
    const m1 = try tmp(w);
    const m2 = try tmp(w);
    _ = try alu(w, .mul, low.dst(.ud), al, bl);
    _ = try alu(w, .mul, m1.dst(.ud), ah, bl);
    // (neither sum can carry out of 32 bits)
    _ = try alu(w, .add, m1.dst(.ud), m1.src(.ud), low.high(.uw));
    _ = try alu(w, .mul, m2.dst(.ud), al, bh);
    _ = try alu(w, .add, m2.dst(.ud), m2.src(.ud), m1.src(.uw));
    _ = try alu(w, .mul, low.dst(.ud), ah, bh);
    _ = try alu(w, .add, low.dst(.ud), low.src(.ud), m1.high(.uw));
    if (in.ty != .i32) {
        _ = try alu(w, .add, try dst(w, in.dst, .ud), low.src(.ud), m2.high(.uw));
        return;
    }
    _ = try alu(w, .add, low.dst(.ud), low.src(.ud), m2.high(.uw));
    // signed: less b where a is negative, less a where b is
    for ([_][2]Arg{ .{ a, b }, .{ b, a } }) |p| {
        if (p[0] == .imm) {
            if (p[0].imm >> 31 != 0) _ = try alu(w, .add, low.dst(.d), low.src(.d), neg(try src(w, p[1], .d)));
            continue;
        }
        _ = try alu(w, .asr, m1.dst(.d), try src(w, p[0], .d), eu.immUd(31));
        _ = try alu(w, .@"and", m1.dst(.ud), m1.src(.ud), try src(w, p[1], .ud));
        _ = try alu(w, .add, low.dst(.d), low.src(.d), neg(m1.src(.d)));
    }
    _ = try alu(w, .mov, try dst(w, in.dst, .ud), low.src(.ud), null);
}

/// (a >> off) & (2^width - 1), the field's sign carried up for i32. off is
/// taken mod 32; a width past the top bit ends there.
fn extract(w: *Work, in: Inst) Error!void {
    const signed = in.ty == .i32;
    const ty = intTy(in.ty);
    const d = try dst(w, in.dst, ty);
    if (in.b == .imm and in.c == .imm) {
        const off = in.b.imm & 31;
        const width = @min(in.c.imm, 32 - off);
        if (width == 0) {
            _ = try alu(w, .mov, d, eu.immUd(0), null);
            return;
        }
        const a = try reg(w, in.a, ty);
        if (off + width == 32) {
            _ = try alu(w, if (signed) .asr else .shr, d, a, eu.immUd(off));
        } else if ((width == 8 or width == 16) and off % width == 0) {
            var o = try reg(w, in.a, if (width == 8) (if (signed) .b else .ub) else (if (signed) .w else .uw));
            o.sub += @intCast(off / 8);
            _ = try alu(w, .mov, d, o, null);
        } else if (signed) {
            const t = try tmp(w);
            _ = try alu(w, .shl, t.dst(.ud), try reg(w, in.a, .ud), eu.immUd(32 - off - width));
            _ = try alu(w, .asr, d, t.src(.d), eu.immUd(32 - width));
        } else if (off == 0) {
            _ = try alu(w, .@"and", d, a, eu.immUd((@as(u32, 1) << @intCast(width)) - 1));
        } else {
            const t = try tmp(w);
            _ = try alu(w, .shr, t.dst(.ud), a, eu.immUd(off));
            _ = try alu(w, .@"and", d, t.src(.ud), eu.immUd((@as(u32, 1) << @intCast(width)) - 1));
        }
        return;
    }
    // shift down (the sign comes along), then keep `width` bits: up and
    // down again by 32 - width, a width over 31 not at all
    const t = try tmp(w);
    _ = try alu(w, if (signed) .asr else .shr, t.dst(ty), try reg(w, in.a, ty), try count(w, in.b));
    if (in.c == .imm) {
        const width = @min(in.c.imm, 32);
        if (width == 0) {
            _ = try alu(w, .mov, d, eu.immUd(0), null);
        } else {
            _ = try alu(w, .shl, t.dst(.ud), t.src(.ud), eu.immUd(32 - width));
            _ = try alu(w, if (signed) .asr else .shr, d, t.src(ty), eu.immUd(32 - width));
        }
        return;
    }
    const s = try tmp(w);
    const width = try src(w, in.c, .ud);
    (try alu(w, .sel, s.dst(.ud), width, eu.immUd(32))).cond = Cond.lt;
    _ = try alu(w, .add, s.dst(.d), neg(s.src(.d)), eu.immD(32));
    // (32 - 0 = 32 shifts by 0: a width of 0 is cleared first)
    const f = 0;
    const m = try put(w, .{ .op = .cmp, .exec = if (w.scalar) 0 else wide(w), .nomask = w.scalar, .cond = Cond.eq, .flag = f, .dst = eu.nullReg(.ud), .src = .{ s.src(.ud), eu.immUd(32), .{} } });
    _ = m;
    const z = try alu(w, .mov, t.dst(.ud), eu.immUd(0), null);
    z.pred = eu.Pred.normal;
    _ = try alu(w, .shl, t.dst(.ud), t.src(.ud), s.src(.ud));
    _ = try alu(w, if (signed) .asr else .shr, d, t.src(ty), s.src(.ud));
}

/// c + the four products of a's and b's bytes.
fn dot(w: *Work, in: Inst) Error!void {
    const kind: kir.Dot4 = @fromBackingInt(@intCast(in.aux));
    const a_signed = kind != .u8u8;
    const b_signed = kind == .s8s8;
    if (w.gen == .gen12) {
        const ty: eu.Type = if (a_signed) .d else .ud;
        const b = try reg(w, in.b, if (b_signed) .d else .ud);
        const m = try alu(w, .dp4a, try dst(w, in.dst, ty), try reg(w, in.c, ty), try reg(w, in.a, ty));
        m.src[2] = b;
        return;
    }
    // products of bytes are words, packed: four in two vectors' registers
    const ty: eu.Type = if (a_signed) .w else .uw;
    const p = try vtmp(w, 2);
    const s0 = try tmp(w);
    const s1 = try tmp(w);
    const a = try reg(w, in.a, if (a_signed) .b else .ub);
    const b = try reg(w, in.b, if (b_signed) .b else .ub);
    var o: [4]Opd = undefined;
    for (0..4) |i| {
        var x = a;
        var y = b;
        x.sub += @intCast(i);
        y.sub += @intCast(i);
        const g = p + @as(u32, @intCast(i)) * w.vr / 2;
        var t = eu.dstGrf(g, ty);
        o[i] = eu.grf(g, ty, Region.v8);
        if (w.simd == 8) {
            // (half a register each)
            t.sub = @intCast((i % 2) * 16);
            o[i].sub = t.sub;
        }
        _ = try alu(w, .mul, t, x, y);
    }
    _ = try alu(w, .add, s0.dst(.d), o[0], o[1]);
    _ = try alu(w, .add, s1.dst(.d), o[2], o[3]);
    if (in.c == .imm and in.c.imm == 0) {
        _ = try alu(w, .add, try dst(w, in.dst, .d), s0.src(.d), s1.src(.d));
        return;
    }
    _ = try alu(w, .add, s0.dst(.d), s0.src(.d), s1.src(.d));
    _ = try alu(w, .add, try dst(w, in.dst, .d), s0.src(.d), try src(w, in.c, .d));
}

/// Whether a value comes out of arithmetic, which leaves no signaling NaN.
fn quiet(w: *const Work, a: Arg) bool {
    const v = argReg(a) orelse return false;
    if (w.ndef[ix(v)] != 1) return false;
    const d = &w.k.code()[w.def_at[ix(v)]];
    return switch (d.op) {
        .fadd, .fsub, .fmul, .ffma, .fmad, .ffloor, .fceil, .ftrunc, .frne, .frcp, .frsq => true,
        .cvt => switch (@as(kir.Cvt, @bitCast(d.aux)).from) {
            .u32, .i32 => true,
            else => false,
        },
        else => false,
    };
}

/// The operand that is a number, and -0 below +0: sel gives its second
/// operand when they are equal, so both orders are asked and joined.
fn minMax(w: *Work, in: Inst) Error!void {
    const min = in.op == .fmin;
    const cond = if (min) Cond.lt else Cond.ge;
    var p = try pair(w, in.a, in.b, .f);
    // a signaling NaN wins over the number, a quiet one does not
    for (&p, [2]Arg{ in.a, in.b }) |*o, arg| {
        if (o.file == .imm or quiet(w, arg)) continue;
        const t = try tmp(w);
        _ = try alu(w, .mul, t.dst(.f), o.*, eu.immF(0x3f80_0000));
        o.* = t.src(.f);
    }
    const d = try dst(w, in.dst, .f);
    if (p[1].file == .imm and p[1].imm & 0x7f80_0000 != 0) {
        // (equal then means the same bits)
        (try alu(w, .sel, d, p[0], p[1])).cond = cond;
        return;
    }
    const q = if (p[1].file == .imm) try constant(w, @truncate(p[1].imm), .f) else p[1];
    const x = try tmp(w);
    const y = try tmp(w);
    (try alu(w, .sel, x.dst(.f), p[0], q)).cond = cond;
    (try alu(w, .sel, y.dst(.f), q, p[0])).cond = cond;
    _ = try alu(w, if (min) .@"or" else .@"and", try dst(w, in.dst, .ud), x.src(.ud), y.src(.ud));
}

fn convert(w: *Work, in: Inst) Error!void {
    const c: kir.Cvt = @bitCast(in.aux);
    const euTy = struct {
        fn f(t: Ty) eu.Type {
            return switch (t) {
                .u32 => .ud,
                .i32 => .d,
                .f16 => .hf,
                else => .f,
            };
        }
    }.f;
    const from = euTy(c.from);
    const to = euTy(c.to);
    const to_int = c.to == .u32 or c.to == .i32;
    const from_int = c.from == .u32 or c.from == .i32;
    if (from_int and to_int) {
        _ = try alu(w, .mov, try dst(w, in.dst, .ud), try src(w, in.a, .ud), null);
        return;
    }
    const a = try reg(w, in.a, from);
    if (to_int) {
        // the conversion truncates; round first where asked
        const op: ?eu.Op = switch (c.round) {
            .rz => null,
            .rne => .rnde,
            .rd => .rndd,
            .ru => .rndu,
        };
        if (op) |o| {
            const t = try tmp(w);
            _ = try alu(w, o, t.dst(.f), a, null);
            _ = try alu(w, .mov, try dst(w, in.dst, to), t.src(.f), null);
        } else _ = try alu(w, .mov, try dst(w, in.dst, to), a, null);
        return;
    }
    // (f16 to f32 is exact)
    const mode: u32 = if (c.from == .f16) 0 else switch (c.round) {
        .rne => 0,
        .ru => 1,
        .rd => 2,
        .rz => 3,
    };
    if (mode != 0) try control(w, .@"or", mode << 4);
    _ = try alu(w, .mov, try dst(w, in.dst, to), a, null);
    if (mode != 0) try control(w, .@"and", ~@as(u32, 3 << 4));
    // (the upper half of the dword is not written)
    if (c.to == .f16) _ = try alu(w, .@"and", try dst(w, in.dst, .ud), try src(w, .{ .reg = in.dst }, .ud), eu.immUd(0xffff));
}

/// any: a channel here has it; all: none here lacks it.
fn vote(w: *Work, in: Inst) Error!void {
    const every = in.aux == @backingInt(kir.Vote.all);
    const p = try maskReg(w, in.a);
    _ = try always(w, 0, .mov, flagDst(0), eu.immUw(0), null);
    _ = try put(w, .{ .op = .cmp, .exec = wide(w), .cond = Cond.eq, .dst = eu.nullReg(.ud), .src = .{ r0ud(), r0ud(), .{} } });
    const t = try utmp(w);
    if (p.file == .imm) {
        const held = p.imm & 0xffff != 0;
        _ = try always(w, 0, .@"and", dwordDst(t, .uw), flagReg(0), eu.immUw(if (held != every) 0xffff else 0));
    } else {
        var q = p;
        q.neg = every;
        _ = try always(w, 0, .@"and", dwordDst(t, .uw), flagReg(0), q);
    }
    // all sixteen bits the answer
    const x = ix(in.dst);
    const l = w.loc[x];
    const f: u2 = if (l.kind == .flag and w.local[x]) @intCast(l.x) else 0;
    _ = try put(w, .{ .op = .cmp, .exec = wide(w), .nomask = true, .cond = if (every) Cond.eq else Cond.ne, .flag = f, .dst = eu.nullReg(.uw), .src = .{ dwordSrc(t, .uw), eu.immUw(0), .{} } });
    if (f == 0) try setMask(w, in.dst, flagReg(0));
}

/// The channels' numbers as an address each: `from` (words, one register)
/// into a0, for the dwords of the vector at `g`.
fn shuffle(w: *Work, in: Inst) Error!void {
    const mode: kir.Shfl = @fromBackingInt(@intCast(in.aux));
    const d = try dst(w, in.dst, .ud);
    const a = try src(w, in.a, .ud);
    if (a.file == .imm or a.region.isScalar()) {
        _ = try alu(w, .mov, d, a, null);
        return;
    }
    const every = wide(w);
    if (mode == .idx and in.b == .imm) {
        const c = in.b.imm & 15;
        _ = try alu(w, .mov, d, dwordSrc(@as(u32, a.nr) * 32 + c * 4, .ud), null);
        return;
    }
    const lanes = eu.grf(w.lanes_at, .uw, Region.v8);
    const t = try vtmp(w, 1);
    // (computed for every channel, those off included: some parts want all
    // sixteen addresses valid)
    var from: Opd = undefined;
    switch (mode) {
        .idx => {
            _ = try always(w, every, .@"and", vecDst(t, .ud), try reg(w, in.b, .ud), eu.immUd(15));
            from = vecSrc(t, .uw);
        },
        .xor => if (in.b == .imm) {
            _ = try always(w, every, .xor, eu.dstGrf(t, .uw), lanes, eu.immUw(@intCast(in.b.imm & 15)));
            from = eu.grf(t, .uw, Region.v8);
        } else {
            _ = try always(w, every, .xor, vecDst(t, .ud), try src(w, in.b, .ud), lanes);
            _ = try always(w, every, .@"and", vecDst(t, .ud), vecSrc(t, .ud), eu.immUd(15));
            from = vecSrc(t, .uw);
        },
        .up, .down => {
            // a channel with none there keeps its own
            const up = mode == .up;
            var room = lanes;
            if (!up) {
                _ = try always(w, every, .add, vecDst(t, .d), negWords(lanes), eu.immD(15));
                room = vecSrc(t, .ud);
            }
            const k = try reg(w, in.b, .ud);
            const m = try always(w, every, .cmp, eu.nullReg(.ud), k, room);
            m.cond = Cond.le;
            _ = try always(w, every, .add, vecDst(t, .d), if (up) neg(retype(k, .d)) else retype(k, .d), lanes);
            const s = try always(w, every, .sel, vecDst(t, .ud), vecSrc(t, .ud), lanes);
            s.pred = eu.Pred.normal;
            from = vecSrc(t, .uw);
        },
    }
    _ = try always(w, every, .shl, eu.dstGrf(t, .uw), from, eu.immUw(2));
    var a0 = eu.arf(eu.Arf.a0, 0, .uw, Region.scalar);
    a0.region.hs = 1;
    _ = try always(w, every, .add, a0, eu.grf(t, .uw, Region.v8), eu.immUw(@as(u16, a.nr) * 32));
    _ = try alu(w, .mov, d, .{ .file = .grf, .ty = .ud, .region = Region.vxh, .indirect = true }, null);
    w.mi[w.nmi - 1].lo = a.nr;
    w.mi[w.nmi - 1].n = w.vr;
}

fn retype(o: Opd, ty: eu.Type) Opd {
    var x = o;
    x.ty = ty;
    return x;
}
fn negWords(o: Opd) Opd {
    var x = o;
    x.ty = .w;
    x.neg = true;
    return x;
}

// ── Messages ──

/// `a` as a vector in registers of its own at `g`.
fn spread(w: *Work, g: u32, a: Opd) Error!void {
    _ = try put(w, .{ .op = .mov, .exec = wide(w), .dst = vecDst(g, .ud), .src = .{ a, .{}, .{} } });
}

/// Loads, stores and atomics: the byte offsets, then the data.
fn memory(w: *Work, in: Inst) Error!void {
    const m: kir.Mem = @bitCast(in.aux);
    const bti: u32 = if (m.space == .shared) BTI_SLM else m.binding;
    const n: u32 = if (in.op == .cas) 2 else kir.memRegs(m);
    const vr: u32 = w.vr;
    const store = in.op == .st;
    const has_data = in.op != .ld;
    // the data, where it can be read from
    var data: ?u32 = null;
    if (store or in.op == .atom) {
        const l: Loc = if (in.b == .reg) w.loc[ix(in.b.reg)] else .{};
        if (l.kind == .vec and w.gen != .gen8) data = l.x;
    }
    // the offsets
    var addr: u32 = undefined;
    const direct = in.a == .reg and w.loc[ix(in.a.reg)].kind == .vec and m.imm == 0 and (w.gen != .gen8 or !has_data);
    if (direct) addr = w.loc[ix(in.a.reg)].x else {
        // (before Gen9 the data follows the offsets)
        addr = try vtmp(w, if (has_data and data == null) @intCast(1 + n) else 1);
        const o = try src(w, in.a, .ud);
        if (o.file == .imm) {
            try spread(w, addr, eu.immUd(@truncate(o.imm +% m.imm)));
        } else if (m.imm == 0) {
            try spread(w, addr, o);
        } else _ = try put(w, .{ .op = .add, .exec = wide(w), .dst = vecDst(addr, .ud), .src = .{ o, eu.immUd(m.imm), .{} } });
        if (has_data and data == null) data = addr + vr;
    }
    if (has_data and data == null) data = try vtmp(w, @intCast(n));
    if (in.op == .cas) {
        try spread(w, data.?, try src(w, in.b, .ud));
        try spread(w, data.? + vr, try src(w, in.c, .ud));
    } else if (has_data) {
        const l: Loc = if (in.b == .reg) w.loc[ix(in.b.reg)] else .{};
        if (!(l.kind == .vec and l.x == data.?)) {
            for (0..n) |j| {
                const o = if (in.b == .imm) eu.immUd(in.b.imm) else try src(w, .{ .reg = kir.Kernel.at(in.b.reg, @intCast(j)) }, .ud);
                try spread(w, data.? + @as(u32, @intCast(j)) * vr, o);
            }
        }
    }
    const small = m.width_log2 < 5;
    const s16 = w.simd == 16;
    var desc: u32 = bti;
    var answer: u32 = 0;
    var sfid = eu.Sfid.dc1;
    if (small) {
        sfid = eu.Sfid.dc0;
        const ctl = @as(u32, @intFromBool(s16)) | ((@as(u32, m.width_log2) - 3) << 2);
        desc |= (ctl << 8) | (@as(u32, if (store) 12 else 4) << 14);
        if (!store) answer = vr;
    } else if (in.op == .ld or store) {
        // (a set bit leaves a channel out)
        const mask = 0xf & (@as(u32, 0xf) << @intCast(n));
        desc |= ((mask | (@as(u32, if (s16) 1 else 2) << 4)) << 8) | (@as(u32, if (store) 9 else 1) << 14);
        if (!store) answer = n * vr;
    } else {
        const signed = in.ty == .i32;
        const op: u32 = if (in.op == .cas) 14 else switch (@as(kir.Atom, @fromBackingInt(@intCast(in.c.imm)))) {
            .@"and" => 1,
            .@"or" => 2,
            .xor => 3,
            .xchg => 4,
            .add => 7,
            .max => if (signed) 10 else 12,
            .min => if (signed) 11 else 13,
        };
        desc |= ((op | (@as(u32, @intFromBool(!s16)) << 4) | (1 << 5)) << 8) | (2 << 14);
        answer = vr;
    }
    const size_: u32 = if (has_data) n * vr else 0;
    const joined = w.gen == .gen8;
    desc |= ((vr + if (joined) size_ else 0) << 25) | (answer << 20);
    const to: ?u32 = if (answer == 0) null else blk: {
        const l = w.loc[ix(in.dst)];
        // (a result nobody reads has no place)
        if (l.kind != .vec) break :blk null;
        break :blk l.x;
    };
    if (answer != 0 and to == null) return w.fail(error.BadOperand, "a load's result has no registers", .{});
    const split = has_data and !joined;
    var i = eu.Inst{
        .op = if (split and w.gen != .gen12) .sends else .send,
        .exec = wide(w),
        .sfid = sfid,
        .desc = desc,
        .ex_desc = if (split) size_ << 6 else 0,
        .dst = if (to) |g| eu.dstGrf(g, .ud) else eu.nullReg(.ud),
    };
    i.src[0] = eu.grf(addr, .ud, Region.v8);
    if (split) i.src[1] = eu.grf(data.?, .ud, Region.v8);
    _ = try put(w, i);
    w.stats.sends += 1;
    // the bits above a byte or a word are not defined
    if (small and !store) {
        const ty: eu.Type = if (m.width_log2 == 3) (if (m.signed) .b else .ub) else (if (m.signed) .w else .uw);
        _ = try alu(w, .mov, vecDst(to.?, if (m.signed) .d else .ud), vecSrc(to.?, ty), null);
    }
}

/// Every write made before it is seen after it, by the whole group.
fn barrier(w: *Work) Error!void {
    const t = try vtmp(w, 2);
    const answer = t;
    const header = t + 1;
    const g11 = w.gen == .gen11 or w.gen == .gen12;
    // the fences answer once all this thread wrote is there; from Gen11 on
    // shared memory has its own
    for ([_]u32{ 0, BTI_SLM }) |bti| {
        if (bti != 0 and !(g11 and w.uses_shared)) continue;
        _ = try put(w, .{ .op = .send, .exec = 3, .nomask = true, .sfid = eu.Sfid.dc0, .desc = 0x0219_e000 | bti, .dst = eu.dstGrf(answer, .ud), .src = .{ eu.grf(0, .ud, Region.v8), .{}, .{} } });
        _ = try always(w, 3, .mov, eu.nullReg(.ud), eu.grf(answer, .ud, Region.v8), null);
        w.stats.sends += 1;
    }
    // the gateway wants only the barrier's number of r0.2
    var from = eu.grf(0, .ud, Region.scalar);
    from.sub = 8;
    _ = try always(w, 3, .@"and", eu.dstGrf(header, .ud), from, eu.immUd(switch (w.gen) {
        .gen8 => 0x0f00_0000,
        .gen9 => 0x8f00_0000,
        else => 0x7f00_0000,
    }));
    _ = try put(w, .{ .op = .send, .exec = if (w.gen == .gen12) 3 else 0, .nomask = true, .sfid = eu.Sfid.gateway, .desc = 0x0200_0004, .dst = eu.nullReg(.ud), .src = .{ eu.grf(header, .ud, Region.v8), .{}, .{} } });
    w.stats.sends += 1;
    if (w.gen == .gen12) {
        _ = try put(w, .{ .op = .sync, .nomask = true, .cond = eu.Sync.bar, .dst = eu.nullReg(.ud) });
    } else _ = try put(w, .{ .op = .wait, .nomask = true, .src = .{ eu.arf(eu.Arf.n0, 0, .ud, Region.scalar), .{}, .{} } });
}

// ── Gen12's scoreboard ──────────────────────────────────────────────────────

const REGS = 128 + 1;
const A0 = 128;

const Track = struct {
    /// in-order instructions so far in this block, and how many of them
    /// something that surely ran has waited for
    issued: u32 = 0,
    done: u32 = 0,
    writer: [REGS]u32 = [_]u32{0} ** REGS,
    reader: [REGS]u32 = [_]u32{0} ** REGS,
    /// tokens still to write, or to read, each register
    writes: [REGS]u16 = [_]u16{0} ** REGS,
    reads: [REGS]u16 = [_]u16{0} ** REGS,
    flying: u16 = 0,
    next: u4 = 0,

    fn finished(t: *Track, tokens: u16, written: bool) void {
        if (tokens == 0) return;
        for (&t.writes, &t.reads) |*a, *b| {
            if (written) a.* &= ~tokens;
            b.* &= ~tokens;
        }
        if (written) t.flying &= ~tokens;
    }
};

const Span = struct { lo: u32 = 0, n: u32 = 0 };

/// The registers operand `o` takes over 2^exec channels.
fn spanOf(m: *const MI, o: *const Opd, is_dst: bool) Span {
    if (o.file == .imm) return .{};
    if (o.file == .arf) return if (o.nr & 0xf0 == eu.Arf.a0) .{ .lo = A0, .n = 1 } else .{};
    if (o.indirect) return .{ .lo = m.lo, .n = m.n };
    const c = @as(u32, 1) << m.in.exec;
    const sz: u32 = size(o.ty);
    const hs: u32 = if (o.region.hs == 0) 0 else @as(u32, 1) << (o.region.hs - 1);
    var end: u32 = undefined;
    if (is_dst) {
        end = o.sub + (c - 1) * hs * sz + sz;
    } else {
        const wd = @as(u32, 1) << o.region.w;
        const vs: u32 = if (o.region.vs == 0) 0 else @as(u32, 1) << @intCast(o.region.vs - 1);
        end = o.sub + ((c - 1) / wd * vs + ((c - 1) % wd) * hs) * sz + sz;
    }
    return .{ .lo = o.nr, .n = (end + 31) / 32 };
}

fn emitOut(w: *Work, m: MI) Error!*MI {
    if (w.nmo == MAX_MI) return w.fail(error.TooComplex, "more than {d} instructions", .{MAX_MI});
    w.mo[w.nmo] = m;
    w.nmo += 1;
    return &w.mo[w.nmo - 1];
}

fn sync(w: *Work, what: u4, swsb: u8) Error!void {
    _ = try emitOut(w, .{ .in = .{ .op = .sync, .nomask = true, .cond = what, .swsb = swsb, .dst = eu.nullReg(.ud) } });
    w.stats.syncs += 1;
}

fn isBranch(op: eu.Op) bool {
    return switch (op) {
        .@"if", .@"else", .endif, .@"while", .@"break", .cont, .halt => true,
        else => false,
    };
}

fn waits(w: *Work) Error!void {
    w.nmo = 0;
    if (w.gen != .gen12) {
        for (w.mi[0..w.nmi], 0..) |m, i| {
            w.pos[i] = w.nmo;
            _ = try emitOut(w, m);
        }
        w.pos[w.nmi] = w.nmo;
        return;
    }
    @memset(w.is_target[0 .. w.nmi + 1], false);
    for (w.mi[0..w.nmi]) |m| if (m.in.op == .@"while") {
        w.is_target[m.to] = true;
    };
    var t = Track{};
    var fresh = false;
    for (w.mi[0..w.nmi], 0..) |m0, i| {
        var m = m0;
        const branch = isBranch(m.in.op);
        if (w.is_target[i] or branch) {
            // where blocks end nothing stays in flight
            if (t.flying != 0) try sync(w, eu.Sync.allwr, 0);
            t = .{};
            fresh = true;
        }
        w.pos[i] = w.nmo;
        if (branch) {
            _ = try emitOut(w, m);
            continue;
        }
        if (fresh) {
            // (what came before, on whatever way, is waited for)
            try sync(w, eu.Sync.nop, eu.Swsb.dist(1));
            fresh = false;
        }
        const op = m.in.op;
        if (op == .sync or op == .nop) {
            _ = try emitOut(w, m);
            continue;
        }
        if (m.in.dst.file == .arf and m.in.dst.nr == eu.Arf.cr0) {
            m.in.swsb = eu.Swsb.dist(1);
            _ = try emitOut(w, m);
            try sync(w, eu.Sync.nop, eu.Swsb.dist(1));
            t.issued += 1;
            t.done = t.issued;
            continue;
        }
        if (m.in.eot) {
            if (t.flying != 0) try sync(w, eu.Sync.allwr, 0);
            m.in.swsb = eu.Swsb.dist(1);
            _ = try emitOut(w, m);
            continue;
        }
        const ooo = eu.outOfOrder(op);
        var srcs: [3]Span = .{ .{}, .{}, .{} };
        var ds = Span{};
        if (op == .send) {
            srcs[0] = .{ .lo = m.in.src[0].nr, .n = (m.in.desc >> 25) & 0xf };
            srcs[1] = .{ .lo = m.in.src[1].nr, .n = (m.in.ex_desc >> 6) & 0xf };
            ds = .{ .lo = m.in.dst.nr, .n = (m.in.desc >> 20) & 0x1f };
        } else {
            const k: usize = switch (eu.form(op)) {
                .one => 1,
                .two => 2,
                else => 3,
            };
            for (0..k) |j| srcs[j] = spanOf(&m, &m.in.src[j], false);
            ds = spanOf(&m, &m.in.dst, true);
        }
        var need: u32 = 0; // the latest in-order instruction to wait for
        var need_dst: u16 = 0;
        var need_src: u16 = 0;
        for (srcs) |s| for (s.lo..s.lo + s.n) |g| {
            need = @max(need, t.writer[g]);
            need_dst |= t.writes[g];
        };
        if (m.in.src[0].indirect) need = @max(need, t.writer[A0]);
        for (ds.lo..ds.lo + ds.n) |g| {
            need = @max(need, t.writer[g]);
            // (what runs out of order may overtake an earlier read)
            if (ooo) need = @max(need, t.reader[g]);
            need_dst |= t.writes[g];
            need_src |= t.reads[g];
        }
        need_src &= ~need_dst;
        const dist: u3 = if (need > t.done) @intCast(@min(7, t.issued + 1 - need)) else 0;
        // one token fits an in-order instruction beside the distance; the
        // others are waited for before it
        var own: ?u4 = null;
        if (!ooo and need_dst != 0) {
            own = @intCast(@ctz(need_dst));
            need_dst &= need_dst - 1;
        }
        const surely = m.in.pred == 0;
        var left = need_dst;
        while (left != 0) : (left &= left - 1) {
            const id: u4 = @intCast(@ctz(left));
            try sync(w, eu.Sync.nop, eu.Swsb.dst(id));
            t.finished(@as(u16, 1) << id, true);
        }
        left = need_src;
        while (left != 0) : (left &= left - 1) {
            const id: u4 = @intCast(@ctz(left));
            try sync(w, eu.Sync.nop, eu.Swsb.src(id));
            t.finished(@as(u16, 1) << id, false);
        }
        var token: u16 = 0;
        if (ooo) {
            const id = t.next;
            t.next +%= 1;
            token = @as(u16, 1) << id;
            // (the hardware waits for a token in use before giving it out,
            // if this instruction runs)
            if (t.flying & token != 0) {
                if (!surely) try sync(w, eu.Sync.nop, eu.Swsb.dst(id));
                t.finished(token, true);
            }
            t.flying |= token;
            m.in.swsb = if (dist != 0) eu.Swsb.both(dist, id) else eu.Swsb.set(id);
        } else if (own) |id| {
            m.in.swsb = if (dist != 0) eu.Swsb.both(dist, id) else eu.Swsb.dst(id);
            if (surely) t.finished(@as(u16, 1) << id, true);
        } else m.in.swsb = eu.Swsb.dist(dist);
        // a wait counts only where the instruction surely runs: one none of
        // whose channels do is dropped, its waits with it (Wa_1407528679)
        if (surely and dist != 0) t.done = @max(t.done, t.issued + 1 - dist);
        if (!ooo) t.issued += 1;
        for (srcs) |s| for (s.lo..s.lo + s.n) |g| {
            if (ooo) t.reads[g] |= token else t.reader[g] = t.issued;
        };
        for (ds.lo..ds.lo + ds.n) |g| {
            if (ooo) t.writes[g] |= token else t.writer[g] = t.issued;
        }
        _ = try emitOut(w, m);
    }
    w.pos[w.nmi] = w.nmo;
}

// ── Branches ────────────────────────────────────────────────────────────────

fn distance(from: u32, to: u32) i32 {
    return 16 * (@as(i32, @intCast(to)) - @as(i32, @intCast(from)));
}

/// The end of the block instruction `at` is in: the first else, endif or
/// halt after it at its own depth, or the while of the loop around it.
fn blockEnd(w: *const Work, at: u32) ?u32 {
    var depth: u32 = 0;
    var i = at + 1;
    while (i < w.nmo) : (i += 1) {
        const m = &w.mo[i];
        switch (m.in.op) {
            .@"if" => depth += 1,
            .endif => {
                if (depth == 0) return i;
                depth -= 1;
            },
            .@"while" => {
                // (one that starts later is a loop passed over)
                if (w.pos[m.to] > at) continue;
                if (depth == 0) return i;
            },
            .@"else", .halt => if (depth == 0) return i,
            else => {},
        }
    }
    return null;
}

fn targets(w: *Work) Error!void {
    var last_halt: u32 = NONE;
    if (w.uses_ret) for (w.mo[0..w.nmo], 0..) |m, i| if (m.in.op == .halt) {
        last_halt = @intCast(i);
    };
    for (0..w.nmo) |i_| {
        const i: u32 = @intCast(i_);
        const m = &w.mo[i];
        const in = &m.in;
        switch (in.op) {
            .@"if" => {
                in.uip = distance(i, w.pos[m.to]);
                in.jip = if (m.to2 == NONE) in.uip else distance(i, w.pos[m.to2] + 1);
            },
            .@"else" => {
                in.uip = distance(i, w.pos[m.to]);
                in.jip = if (m.to2 == NONE) in.uip else distance(i, w.pos[m.to2]);
            },
            .endif => in.jip = if (blockEnd(w, i)) |e| distance(i, e) else 16,
            .@"while" => in.jip = distance(i, w.pos[m.to]),
            .@"break", .cont => {
                in.jip = distance(i, blockEnd(w, i) orelse return error.Unbalanced);
                in.uip = distance(i, w.pos[m.to]);
            },
            .halt => {
                if (i == last_halt) {
                    in.jip = 16;
                    in.uip = 16;
                } else {
                    in.uip = distance(i, last_halt);
                    in.jip = distance(i, blockEnd(w, i) orelse last_halt);
                }
            },
            else => {},
        }
    }
}
