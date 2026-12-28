//! @zpm/gfxapi dxbc/gen — a Direct3D shader (DXBC, Shader Model 4 and 5)
//! as KIR, emitted into a raster kernel (raster.sig) where its vertex or
//! pixel code runs: the same emitters GLSL's programs are (glsl/gen.sig),
//! so Direct3D's draws run on the same engine, GPU or CPU, bit for bit.
//!
//! - **Registers.** DXBC's are typeless vectors of four 32-bit words. Each
//!   temp's and output's component is a KIR u32 register of its own, `set`
//!   by every write; an instruction reads it as the type it computes in
//!   (KIR's `mov` reinterprets any 32-bit value). An instruction reads all
//!   its sources before it writes (`mov r0.yx, r0.xy` swaps).
//! - **Inputs.** A vertex shader's v# are its input layout's attributes; a
//!   pixel shader's are varyings, by their signature element's semantic,
//!   component by component (one register may pack two elements);
//!   SV_Position is the fragment's coordinate, SV_IsFrontFace its facing,
//!   SV_VertexID and SV_InstanceID the vertex's ids.
//! - **Outputs.** SV_Position is the clip-space position; the other
//!   outputs are varyings by semantic; a pixel shader's SV_Target0 is the
//!   color.
//! - **Constant buffers** are words of the uniform binding
//!   (Layout.cbuffer): an immediate index reads its word, a relative one
//!   loads it at run time, clamped to the buffer (no read past it). The
//!   immediate constant buffer is the shader's own: a constant index is an
//!   immediate, a relative one a select chain.
//! - **Flow.** if/else, loops with break and continue (conditional too),
//!   discard (the raster's discard pred), and a return at the end. An
//!   early return, switch, subroutines and indexable temps are refused,
//!   with a log, for now.
//! - **Textures.** sample, sample_l, sample_b, sample_d, sample_c,
//!   sample_c_lz, ld and resinfo on 1D, 2D and 3D textures, 1D and 2D
//!   texture arrays and cube maps, float, sint and uint (as the resource
//!   declares), through texture.sig: a resource and sampler pair is one
//!   texture slot (Layout.texture); a comparison sampler's function is the
//!   slot's descriptor's (texture.State.compare). A pixel shader's
//!   implicit level of detail comes from its coordinates' derivatives
//!   across the quad (so it runs whole quads: needsQuads), inside flow
//!   too (in a quad an if splits, 0 from a neighbour that does not run
//!   it: Direct3D leaves it undefined). Multisampled textures and cube
//!   arrays: not yet.
//!
//! - **Compute** (`compute`): a compute shader as a KIR kernel of its own
//!   (its workgroup `threadGroup`'s): vThreadID and the other thread ids;
//!   typed UAVs read and written through texture.sig (a UAV's descriptor
//!   is a texture's: its level, its format); raw and structured buffers
//!   (UAVs, t#, groupshared g#) as words at byte offsets, bounds-checked
//!   (past the end: reads 0, writes and atomics dropped, as Direct3D
//!   does); atomics (global and groupshared); sync's group barrier; and a
//!   return anywhere. Not yet: append and consume buffers' counters
//!   (imm_atomic_alloc, imm_atomic_consume), UAVs of 8- and 16-bit one- or
//!   two-channel formats written.
//!
//! Allocation-free: its tables are the Gen's, on the caller's stack.

const std = @import("std");
const gpu = @import("gpu");
const kir = gpu.kir;
const raster = @import("../raster.sig");
const texture = @import("../texture.sig");
const dxbc = @import("dxbc.sig");

const V = kir.V;
const Arg = kir.Arg;
const r = kir.r;
const u = kir.u;
const f = kir.f;
const no = kir.no;

pub const MAX_TEMPS = 128;
pub const MAX_REGS = 32;
pub const MAX_ICB = 1024;
/// An immediate constant buffer read by a relative index: a select over
/// its entries, up to this many.
pub const MAX_ICB_SELECT = 256;
/// Up to this many entries an immediate constant buffer's relative read
/// is a select chain even when it is placed (Layout.icb): cheaper than a
/// load.
const ICB_INLINE = 16;

/// A constant buffer's place in the uniform binding.
pub const CBuffer = struct {
    /// its first word
    word: u32,
    /// its size in 16-byte vectors
    vecs: u32,
};

/// ld and resinfo read their resource with no sampler.
pub const NO_SAMPLER: u32 = 0xffff_ffff;

/// What the pipeline gives the shader: where its inputs, varyings,
/// constant buffers and textures are.
pub const Layout = struct {
    ctx: ?*const anyopaque = null,
    /// a vertex shader's input register v#: the raster attribute it reads
    /// (null: none bound: 0, 0, 0, 1)
    attr: *const fn (?*const anyopaque, u32) ?u32 = attrSame,
    /// a varying's first word: a vertex shader's output or a pixel
    /// shader's input element, by its semantic (null: not linked)
    varying: *const fn (?*const anyopaque, []const u8, u32) ?u32,
    /// a constant buffer slot's words (null: none bound: reads 0)
    cbuffer: *const fn (?*const anyopaque, u32) ?CBuffer,
    /// the texture slot resource t# is read through with sampler s#
    /// (NO_SAMPLER: ld, resinfo)
    texture: *const fn (?*const anyopaque, u32, u32) ?u32 = noTexture,
    /// where the slots' descriptors start in the uniform binding
    desc_base: u32 = 0,
    /// u#: its memory's binding, and its descriptor's first word in the
    /// uniform binding: a typed UAV's a texture descriptor
    /// (texture.DESC_WORDS, level 0 the view's level; a typed buffer is a
    /// 1D texture of its elements), a raw or structured one's two words:
    /// its bytes and its stride (null: none bound: reads 0, writes dropped)
    uav: *const fn (?*const anyopaque, u32) ?Mem = noMem,
    /// t# declared raw or structured (ByteAddressBuffer,
    /// StructuredBuffer): its memory's binding and its bytes and stride
    /// words (a typed buffer, Buffer<T>, is a texture slot: `texture`)
    tbuffer: *const fn (?*const anyopaque, u32) ?Mem = noMem,
    /// the shader's immediate constant buffer in the uniform binding: its
    /// first word, its entries 4 words each as immediateConstants gives
    /// them (null: none placed: a relative read of it is a select over
    /// its entries, up to MAX_ICB_SELECT)
    icb: *const fn (?*const anyopaque) ?u32 = noIcb,
};

fn noIcb(_: ?*const anyopaque) ?u32 {
    return null;
}

/// A shader's immediate constant buffer: its words, 4 an entry (empty: it
/// has none). The caller puts them in the uniform binding where
/// Layout.icb says, for a relative read to load.
pub fn immediateConstants(blob: []const u8) []align(1) const u32 {
    const c = dxbc.Container.parse(blob) catch return &.{};
    const p = c.program() catch return &.{};
    var rd = p.reader();
    while (rd.next() catch return &.{}) |i| {
        if (i.op == .customdata and i.nonzero) return i.data;
    }
    return &.{};
}

/// A buffer's or a typed UAV's memory: its binding, and its descriptor's
/// first word in the uniform binding.
pub const Mem = struct { b: u8, word: u32 };

fn noMem(_: ?*const anyopaque, _: u32) ?Mem {
    return null;
}

fn attrSame(_: ?*const anyopaque, reg: u32) ?u32 {
    return if (reg < raster.MAX_ATTRS) reg else null;
}

fn noTexture(_: ?*const anyopaque, _: u32, _: u32) ?u32 {
    return null;
}

/// A failed generation's reason.
pub const Log = struct {
    buf: [192]u8 = undefined,
    len: usize = 0,

    pub fn text(l: *const Log) []const u8 {
        return l.buf[0..l.len];
    }
};

// ── What a pipeline needs to know before it builds ─────────────────────────

/// A pixel shader takes derivatives (an implicit-LOD sample, or deriv_*):
/// the raster runs it for whole quads (raster.Shaders.quads).
pub fn needsQuads(blob: []const u8) bool {
    const c = dxbc.Container.parse(blob) catch return false;
    const p = c.program() catch return false;
    if (p.stage != .pixel) return false;
    var rd = p.reader();
    while (rd.next() catch return false) |i| switch (i.op) {
        .sample, .sample_b, .sample_c, .lod, .deriv_rtx, .deriv_rty, .deriv_rtx_coarse, .deriv_rtx_fine, .deriv_rty_coarse, .deriv_rty_fine => return true,
        else => {},
    };
    return false;
}

/// Whether a pixel shader writes its depth (oDepth, SV_Depth and the
/// conservative SV_DepthGreaterEqual/LessEqual): raster.Shaders.frag_depth.
pub fn writesDepth(blob: []const u8) bool {
    const c = dxbc.Container.parse(blob) catch return false;
    const p = c.program() catch return false;
    if (p.stage != .pixel) return false;
    var rd = p.reader();
    while (rd.next() catch return false) |i| {
        for (i.operands[0..i.n]) |o| switch (o.reg) {
            .output_depth, .output_depth_greater_equal, .output_depth_less_equal => return true,
            else => {},
        };
    }
    return false;
}

/// The varyings a pixel shader interpolates flat (D3D's `constant`
/// interpolation): bit i for varying word i (raster.Shaders.flat).
pub fn flatVaryings(blob: []const u8, lay: Layout) u64 {
    const c = dxbc.Container.parse(blob) catch return 0;
    const p = c.program() catch return 0;
    const sig = c.signature(false) orelse return 0;
    var bits: u64 = 0;
    var rd = p.reader();
    while (rd.next() catch return bits) |i| {
        if (i.op != .dcl_input_ps or i.n == 0) continue;
        // (the interpolation mode: bits 11-14 of the opcode token; 1: constant)
        if ((i.raw[0] >> 11) & 0xf != 1) continue;
        const o = i.operands[0];
        for (0..4) |c_| {
            if (o.mask & (@as(u4, 1) << @intCast(c_)) == 0) continue;
            if (wordOf(sig, lay, o.index[0].imm, @intCast(c_))) |w| {
                if (w < 64) bits |= @as(u64, 1) << @intCast(w);
            }
        }
    }
    return bits;
}

/// The constant buffers a shader declares: bit i for slot i, and each
/// one's size in 16-byte vectors in `vecs`.
pub fn constantBuffers(blob: []const u8, vecs: *[MAX_CBUFFERS]u32) u16 {
    @memset(vecs, 0);
    const c = dxbc.Container.parse(blob) catch return 0;
    const p = c.program() catch return 0;
    var bits: u16 = 0;
    var rd = p.reader();
    while (rd.next() catch return bits) |i| {
        if (i.op != .dcl_constant_buffer or i.n == 0) continue;
        const o = i.operands[0];
        const slot = o.index[0].imm;
        if (slot >= MAX_CBUFFERS) continue;
        bits |= @as(u16, 1) << @intCast(slot);
        vecs[slot] = o.index[1].imm;
    }
    return bits;
}

pub const MAX_CBUFFERS = 14;

/// The (resource, sampler) pairs a shader reads, in the order it first
/// reads them (NO_SAMPLER for ld and resinfo): at most out.len.
pub fn texturePairs(blob: []const u8, out: [][2]u32) usize {
    const c = dxbc.Container.parse(blob) catch return 0;
    const p = c.program() catch return 0;
    var n: usize = 0;
    var rd = p.reader();
    while (rd.next() catch return n) |i| {
        const pair: [2]u32 = switch (i.op) {
            .sample, .sample_l, .sample_b, .sample_d, .sample_c, .sample_c_lz, .gather4 => .{ i.operands[2].index[0].imm, i.operands[3].index[0].imm },
            .ld, .resinfo => .{ i.operands[2].index[0].imm, NO_SAMPLER },
            else => continue,
        };
        var seen = false;
        for (out[0..n]) |q| seen = seen or (q[0] == pair[0] and q[1] == pair[1]);
        if (seen) continue;
        if (n == out.len) break;
        out[n] = pair;
        n += 1;
    }
    return n;
}

/// One past a vertex shader's highest declared input register.
pub fn inputRegisters(blob: []const u8) u32 {
    const c = dxbc.Container.parse(blob) catch return 0;
    const p = c.program() catch return 0;
    var top: u32 = 0;
    var rd = p.reader();
    while (rd.next() catch return top) |i| switch (i.op) {
        .dcl_input, .dcl_input_sgv, .dcl_input_siv => if (i.n > 0 and i.operands[0].reg == .input) {
            top = @max(top, i.operands[0].index[0].imm + 1);
        },
        else => {},
    };
    return top;
}

/// The varying word of a signature's register `reg`, component `c`: its
/// element's semantic's first word, plus the component's place in it.
fn wordOf(sig: dxbc.Signature, lay: Layout, reg: u32, c: u2) ?u32 {
    var i: u32 = 0;
    while (i < sig.count) : (i += 1) {
        const e = sig.get(i) orelse return null;
        if (e.register != reg or e.mask & (@as(u8, 1) << c) == 0) continue;
        if (e.sys != .none and e.sys != .clip_distance and e.sys != .cull_distance) return null;
        const base = lay.varying(lay.ctx, e.name, e.index) orelse return null;
        const first: u32 = @ctz(e.mask);
        return base + @as(u32, c) - first;
    }
    return null;
}

// ── The emitters ───────────────────────────────────────────────────────────

/// The vertex shader `blob` as the raster's vertex code: io's position and
/// varyings set. False (with `log`) when it can't be generated.
pub fn vertex(blob: []const u8, lay: Layout, k: *kir.Kernel, io: *raster.VertexIO, log: *Log) bool {
    var g: Gen = undefined;
    if (!g.begin(blob, lay, k, log, .vertex, io.uniforms, io.textures)) return false;
    g.vio = io;
    g.run();
    if (g.failed) return false;
    // the outputs: the position, and the varyings by semantic
    const sig = g.c.signature(true) orelse return g.fail("no output signature", .{});
    var i: u32 = 0;
    while (i < sig.count) : (i += 1) {
        const e = sig.get(i) orelse break;
        if (e.register >= MAX_REGS) continue;
        for (0..4) |c_| {
            const c: u2 = @intCast(c_);
            if (e.mask & (@as(u8, 1) << c) == 0) continue;
            const v = g.outs[e.register][c];
            if (v == .none) continue;
            if (e.sys == .position) {
                io.position[c] = k.mov(.f32, r(v));
            } else if (wordOf(sig, lay, e.register, c)) |w| {
                if (w < raster.MAX_VARYINGS) io.varying[w] = k.mov(.f32, r(v));
            }
        }
    }
    for (0..4) |c| {
        if (io.position[c] == .none) io.position[c] = k.mov(.f32, f(if (c == 3) 1 else 0));
    }
    return true;
}

/// The pixel shader `blob` as the raster's fragment code: io's color
/// (SV_Target0) and discard set.
pub fn fragment(blob: []const u8, lay: Layout, k: *kir.Kernel, io: *raster.FragmentIO, log: *Log) bool {
    var g: Gen = undefined;
    if (!g.begin(blob, lay, k, log, .pixel, io.uniforms, io.textures)) return false;
    g.fio = io;
    g.quads = io.quads and io.odd_x != .none and io.odd_y != .none;
    g.discard = k.reg(.pred);
    k.set(g.discard, .mov, u(0), no, no);
    g.run();
    if (g.failed) return false;
    const sig = g.c.signature(true) orelse return g.fail("no output signature", .{});
    var i: u32 = 0;
    while (i < sig.count) : (i += 1) {
        const e = sig.get(i) orelse break;
        // (fxc writes SV_Target's system value as 0: it is known by name)
        const target = e.sys == .target or std.ascii.eqlIgnoreCase(e.name, "SV_Target");
        if (!target or e.index >= raster.MAX_TARGETS or e.register >= MAX_REGS) continue;
        // (SV_Target0 is the color; SV_Target1..7 the other targets')
        for (0..4) |c| {
            const v = g.outs[e.register][c];
            const x = k.mov(.f32, if (v == .none) f(if (c == 3) 1 else 0) else r(v));
            if (e.index == 0) io.color[c] = x else io.colors[e.index][c] = x;
        }
    }
    if (g.depth_out != .none) io.depth = k.mov(.f32, r(g.depth_out));
    for (0..4) |c| {
        if (io.color[c] == .none) io.color[c] = k.mov(.f32, f(if (c == 3) 1 else 0));
    }
    io.discard = g.discard;
    io.derivatives = g.quads;
    return true;
}

/// A declared buffer or UAV: its register (u# or t#), its kind, a
/// structured one's stride.
pub const Decl = struct { reg: u32, kind: enum { typed, raw, structured }, stride: u32 = 0 };

/// The UAVs a shader declares (`uavs`), or its t# declared raw or
/// structured: at most out.len, in the order declared.
pub fn bufferDecls(blob: []const u8, uavs: bool, out: []Decl) usize {
    const c = dxbc.Container.parse(blob) catch return 0;
    const p = c.program() catch return 0;
    var n: usize = 0;
    var rd = p.reader();
    while (rd.next() catch return n) |i| {
        if (n == out.len) break;
        const d: Decl = switch (i.op) {
            .dcl_uav_typed => if (uavs) .{ .reg = i.operands[0].index[0].imm, .kind = .typed } else continue,
            .dcl_uav_raw => if (uavs) .{ .reg = i.operands[0].index[0].imm, .kind = .raw } else continue,
            .dcl_uav_structured => if (uavs) .{ .reg = i.operands[0].index[0].imm, .kind = .structured, .stride = i.raw[i.raw.len - 1] } else continue,
            .dcl_resource_raw => if (!uavs) .{ .reg = i.operands[0].index[0].imm, .kind = .raw } else continue,
            .dcl_resource_structured => if (!uavs) .{ .reg = i.operands[0].index[0].imm, .kind = .structured, .stride = i.raw[i.raw.len - 1] } else continue,
            else => continue,
        };
        out[n] = d;
        n += 1;
    }
    return n;
}

/// A compute shader's workgroup (dcl_thread_group), or null: not a
/// compute shader, or none declared.
pub fn threadGroup(blob: []const u8) ?[3]u32 {
    const c = dxbc.Container.parse(blob) catch return null;
    const p = c.program() catch return null;
    if (p.stage != .compute) return null;
    var rd = p.reader();
    while (rd.next() catch return null) |i| {
        if (i.op == .dcl_thread_group and i.raw.len >= 4) return .{ i.raw[1], i.raw[2], i.raw[3] };
    }
    return null;
}

/// The compute shader `blob` as kernel k's code (k made with the
/// shader's threadGroup()); its bindings are `uni` (the uniform words:
/// constant buffers, descriptors), the texture slots from `texb`, and
/// whatever `lay.uav` and `lay.tbuffer` name. False (with `log`) when it
/// can't be generated.
pub fn compute(blob: []const u8, lay: Layout, k: *kir.Kernel, uni: u8, texb: u8, log: *Log) bool {
    var g: Gen = undefined;
    if (!g.begin(blob, lay, k, log, .compute, uni, texb)) return false;
    g.run();
    return !g.failed;
}

// ── The generator ──────────────────────────────────────────────────────────

const MAX_FLOW = 32;
/// indexable temps: arrays, and their components in all (registers)
const MAX_XARRAYS = 16;
const MAX_XREGS = 512;

/// A loop, or a switch: a loop once round (so its cases' `break` leaves
/// it), each run of case labels an if on its selector, `default` taken
/// when no label matches; a `continue` inside it leaves it with `cont`
/// set, the enclosing loop continued after it.
const Flow = struct {
    sw: bool,
    val: V = .none,
    /// any of the switch's labels matched (a pred)
    any: V = .none,
    /// the labels read since the last body (a pred), and a `default` among them
    pending: V = .none,
    default: bool = false,
    /// a case's body is open (its if)
    open: bool = false,
    cont: V = .none,
    cont_used: bool = false,
};

const Gen = struct {
    k: *kir.Kernel,
    lay: Layout,
    log: *Log,
    stage: dxbc.Stage,
    c: dxbc.Container,
    prog: dxbc.Program,
    insig: ?dxbc.Signature,
    uni: u8,
    texb: u8,
    vio: ?*raster.VertexIO = null,
    fio: ?*raster.FragmentIO = null,
    /// temps' and outputs' components (u32 registers; none: not declared)
    temps: [MAX_TEMPS][4]V,
    ntemps: u32,
    outs: [MAX_REGS][4]V,
    /// inputs' components, as u32 operands (read at the start)
    ins: [MAX_REGS][4]Arg,
    /// the components of each input register declared (a relative read
    /// selects among those)
    in_comps: [MAX_REGS]u4,
    /// the immediate constant buffer's words
    icb: []align(1) const u32,
    /// each t#'s declared dimension (D3D10_SB_RESOURCE_DIMENSION; 0:
    /// undeclared) and what it returns
    res_dim: [128]u8,
    res_kind: [128]texture.Kind,
    discard: V,
    /// oDepth (SV_Depth): the depth the pixel shader writes, none if not
    depth_out: V,
    quads: bool,
    /// if and loop nesting: derivatives only at 0
    depth: u32,
    failed: bool,
    /// a compute shader's: each u#'s and t#'s kind (Buf), a typed one's
    /// dimension and what it returns, a structured one's stride; each
    /// g#'s place in shared memory
    uav_buf: [MAX_UAVS]Buf,
    uav_dim: [MAX_UAVS]u8,
    uav_kind: [MAX_UAVS]texture.Kind,
    uav_stride: [MAX_UAVS]u32,
    res_buf: [128]Buf,
    res_stride: [128]u32,
    tgsm: [MAX_TGSM]Tgsm,
    /// the reader `run` steps (a switch reads ahead for its labels)
    rd: ?*dxbc.Reader = null,
    /// loops and switches, innermost last: what break and continue leave
    flow: [MAX_FLOW]Flow = undefined,
    nflow: u32 = 0,
    /// indexable temps (x#[n]): each array's first register in `xregs`
    /// (4 an entry) and its entries; a relative index a select chain
    xat: [MAX_XARRAYS]u32 = @splat(0),
    xlen: [MAX_XARRAYS]u32 = @splat(0),
    xregs: [MAX_XREGS]V = undefined,
    nxregs: u32 = 0,
    /// a vertex or pixel shader that returns early: its body inside a
    /// once-round loop, `done` set where it returns and every loop and
    /// switch left after it while set (its outputs are taken at the end)
    done: V = .none,

    fn begin(g: *Gen, blob: []const u8, lay: Layout, k: *kir.Kernel, log: *Log, want: dxbc.Stage, uni: u8, texb: u8) bool {
        g.* = .{
            .k = k,
            .lay = lay,
            .log = log,
            .stage = want,
            .c = undefined,
            .prog = undefined,
            .insig = null,
            .uni = uni,
            .texb = texb,
            .temps = undefined,
            .ntemps = 0,
            .outs = undefined,
            .ins = undefined,
            .in_comps = @splat(0),
            .icb = &.{},
            .res_dim = [_]u8{0} ** 128,
            .res_kind = [_]texture.Kind{.float} ** 128,
            .discard = .none,
            .depth_out = .none,
            .quads = false,
            .depth = 0,
            .failed = false,
            .uav_buf = [_]Buf{.none} ** MAX_UAVS,
            .uav_dim = [_]u8{0} ** MAX_UAVS,
            .uav_kind = [_]texture.Kind{.float} ** MAX_UAVS,
            .uav_stride = [_]u32{0} ** MAX_UAVS,
            .res_buf = [_]Buf{.none} ** 128,
            .res_stride = [_]u32{0} ** 128,
            .tgsm = [_]Tgsm{.{}} ** MAX_TGSM,
        };
        for (&g.outs) |*o| o.* = .{ .none, .none, .none, .none };
        for (&g.ins) |*i| i.* = .{ u(0), u(0), u(0), u(0x3f80_0000) };
        g.c = dxbc.Container.parse(blob) catch return g.fail("not a DXBC shader", .{});
        g.prog = g.c.program() catch return g.fail("no shader program in the DXBC", .{});
        if (g.prog.stage != want) return g.fail("a {s} shader where a {s} one was wanted", .{ @tagName(g.prog.stage), @tagName(want) });
        g.insig = g.c.signature(false);
        return true;
    }

    fn fail(g: *Gen, comptime fmt: []const u8, args: anytype) bool {
        if (!g.failed) {
            const s = std.fmt.bufPrint(&g.log.buf, "dxbc: " ++ fmt, args) catch g.log.buf[0..];
            g.log.len = s.len;
        }
        g.failed = true;
        return false;
    }

    fn run(g: *Gen) void {
        var rd = g.prog.reader();
        g.rd = &rd;
        const k = g.k;
        const wrap = g.stage != .compute and returnsEarly(g.prog);
        if (wrap) {
            g.done = k.reg(.u32);
            k.set(g.done, .mov, u(0), no, no);
            k.loop();
        }
        while (true) {
            const one = (rd.next() catch {
                _ = g.fail("a damaged instruction", .{});
                return;
            }) orelse break;
            g.inst(&one);
            if (g.failed) return;
        }
        if (g.depth != 0) _ = g.fail("unbalanced flow", .{});
        if (wrap) {
            k.brk(u(1));
            k.endloop();
        }
    }

    /// A ret inside flow, or a retc.
    fn returnsEarly(p: dxbc.Program) bool {
        var rd = p.reader();
        var depth: u32 = 0;
        while (rd.next() catch return false) |i| switch (i.op) {
            .@"if", .loop, .@"switch" => depth += 1,
            .endif, .endloop, .endswitch => depth -|= 1,
            .retc => return true,
            .ret => if (depth != 0) return true,
            else => {},
        };
        return false;
    }

    /// An early return (c: where it is taken): `done` set, the innermost
    /// loop (the body's own, at worst) left.
    fn returnIf(g: *Gen, c: Arg) void {
        const k = g.k;
        k.set(g.done, .sel, u(1), r(g.done), c);
        k.brk(c);
    }

    /// After a loop or switch inside an early-returning body: left too
    /// when the return was taken inside it.
    fn leaveIfDone(g: *Gen) void {
        if (g.done == .none) return;
        g.k.brk(r(g.k.cmp(.u32, .ne, r(g.done), u(0))));
    }

    // ── Declarations ──

    fn declare(g: *Gen, i: *const dxbc.Inst) void {
        const k = g.k;
        switch (i.op) {
            .dcl_temps => {
                const n = if (i.raw.len > 1) i.raw[1] else 0;
                if (n > MAX_TEMPS) {
                    _ = g.fail("{d} temps (at most {d})", .{ n, MAX_TEMPS });
                    return;
                }
                for (0..n) |t| {
                    for (0..4) |c| {
                        const v = k.reg(.u32);
                        k.set(v, .mov, u(0), no, no);
                        g.temps[t][c] = v;
                    }
                }
                g.ntemps = n;
            },
            .dcl_output, .dcl_output_sgv, .dcl_output_siv => {
                const o = i.operands[0];
                if (o.reg != .output) return; // (oDepth, oMask: not yet)
                const n = o.index[0].imm;
                if (n >= MAX_REGS) {
                    _ = g.fail("output o{d}", .{n});
                    return;
                }
                for (0..4) |c| {
                    if (g.outs[n][c] != .none) continue;
                    const v = k.reg(.u32);
                    k.set(v, .mov, u(if (c == 3) 0x3f80_0000 else 0), no, no);
                    g.outs[n][c] = v;
                }
            },
            .dcl_input, .dcl_input_sgv, .dcl_input_siv, .dcl_input_ps, .dcl_input_ps_sgv, .dcl_input_ps_siv => g.declareInput(i),
            .customdata => if (i.nonzero) {
                g.icb = i.data;
            },
            .dcl_indexable_temp => {
                // (the array's number, its entries, the components each)
                const xn = if (i.raw.len > 1) i.raw[1] else 0;
                const len = if (i.raw.len > 2) i.raw[2] else 0;
                if (xn >= MAX_XARRAYS or g.nxregs + len * 4 > MAX_XREGS) {
                    _ = g.fail("indexable temp x{d}[{d}]: past {d} arrays or {d} components in all", .{ xn, len, MAX_XARRAYS, MAX_XREGS });
                    return;
                }
                g.xat[xn] = g.nxregs;
                g.xlen[xn] = len;
                for (0..len * 4) |j| {
                    const v = k.reg(.u32);
                    k.set(v, .mov, u(0), no, no);
                    g.xregs[g.nxregs + j] = v;
                }
                g.nxregs += len * 4;
            },
            .dcl_resource => {
                // (bits 11-15: the dimension: 1 a buffer, 2 1D, 3 2D, 5 3D,
                // 6 cube, 7 1D array, 8 2D array; then a return type per
                // component)
                const dim = (i.raw[0] >> 11) & 0x1f;
                switch (dim) {
                    1, 2, 3, 5, 6, 7, 8 => {},
                    else => {
                        _ = g.fail("a resource of dimension {d} (buffers, multisampled textures and cube arrays not yet)", .{dim});
                        return;
                    },
                }
                const tn = i.operands[0].index[0].imm;
                if (tn >= g.res_dim.len) return;
                g.res_dim[tn] = @intCast(dim);
                g.res_kind[tn] = switch (i.raw[i.raw.len - 1] & 0xf) {
                    3 => .int,
                    4 => .uint,
                    else => .float,
                };
            },
            .dcl_uav_typed => {
                const n = i.operands[0].index[0].imm;
                if (n >= MAX_UAVS) return;
                const dim = (i.raw[0] >> 11) & 0x1f;
                switch (dim) {
                    1, 2, 3, 5, 7, 8 => {},
                    else => {
                        _ = g.fail("a UAV of dimension {d}", .{dim});
                        return;
                    },
                }
                g.uav_buf[n] = .typed;
                g.uav_dim[n] = @intCast(dim);
                g.uav_kind[n] = switch (i.raw[i.raw.len - 1] & 0xf) {
                    3 => .int,
                    4 => .uint,
                    else => .float,
                };
            },
            .dcl_uav_raw, .dcl_uav_structured => {
                const n = i.operands[0].index[0].imm;
                if (n >= MAX_UAVS) return;
                g.uav_buf[n] = if (i.op == .dcl_uav_raw) .raw else .structured;
                if (i.op == .dcl_uav_structured) g.uav_stride[n] = i.raw[i.raw.len - 1];
            },
            .dcl_resource_raw, .dcl_resource_structured => {
                const n = i.operands[0].index[0].imm;
                if (n >= g.res_buf.len) return;
                g.res_buf[n] = if (i.op == .dcl_resource_raw) .raw else .structured;
                if (i.op == .dcl_resource_structured) g.res_stride[n] = i.raw[i.raw.len - 1];
            },
            .dcl_tgsm_raw, .dcl_tgsm_structured => {
                const n = i.operands[0].index[0].imm;
                if (n >= MAX_TGSM) {
                    _ = g.fail("groupshared g{d}", .{n});
                    return;
                }
                const structured = i.op == .dcl_tgsm_structured;
                const stride: u32 = if (structured) i.raw[i.raw.len - 2] else 4;
                const bytes: u32 = if (structured) stride * i.raw[i.raw.len - 1] else i.raw[i.raw.len - 1];
                if (bytes == 0 or bytes > 32768) {
                    _ = g.fail("{d} bytes of groupshared memory", .{bytes});
                    return;
                }
                g.tgsm[n] = .{ .base = k.sharedAlloc(bytes, 16), .bytes = bytes, .stride = stride, .structured = structured };
            },
            else => {}, // constant buffers, samplers, global flags, the thread group: nothing to emit
        }
    }

    fn declareInput(g: *Gen, i: *const dxbc.Inst) void {
        const k = g.k;
        const o = i.operands[0];
        const sys: dxbc.SysValue = switch (i.op) {
            .dcl_input_sgv, .dcl_input_siv, .dcl_input_ps_sgv, .dcl_input_ps_siv => @enumFromInt(i.raw[i.raw.len - 1] & 0xffff),
            else => .none,
        };
        switch (o.reg) {
            .input => {},
            // (a compute shader's thread ids: read where they are used)
            .input_thread_id, .input_thread_group_id, .input_thread_id_in_group, .input_thread_id_in_group_flattened => return,
            else => {
                _ = g.fail("input register {s}", .{@tagName(o.reg)});
                return;
            },
        }
        const n = o.index[0].imm;
        if (n >= MAX_REGS) {
            _ = g.fail("input v{d}", .{n});
            return;
        }
        g.in_comps[n] |= o.mask;
        for (0..4) |c_| {
            const c: u2 = @intCast(c_);
            if (o.mask & (@as(u4, 1) << c) == 0) continue;
            g.ins[n][c] = switch (g.stage) {
                .vertex => blk: {
                    const io = g.vio.?;
                    if (sys == .vertex_id and io.vertex_id != .none) break :blk r(k.mov(.u32, r(io.vertex_id)));
                    if (sys == .instance_id and io.instance_id != .none) break :blk r(k.mov(.u32, r(io.instance_id)));
                    const a = g.lay.attr(g.lay.ctx, n) orelse break :blk u(if (c == 3) 0x3f80_0000 else 0);
                    if (a >= raster.MAX_ATTRS or io.attr[a][c] == .none) break :blk u(if (c == 3) 0x3f80_0000 else 0);
                    break :blk r(k.mov(.u32, r(io.attr[a][c])));
                },
                .pixel => blk: {
                    const io = g.fio.?;
                    if (sys == .position) break :blk r(k.mov(.u32, r(io.frag_coord[c])));
                    if (sys == .is_front_face) {
                        if (io.front_facing == .none) break :blk u(0xffff_ffff);
                        break :blk r(k.sel(.u32, r(io.front_facing), u(0xffff_ffff), u(0)));
                    }
                    const sig = g.insig orelse break :blk u(0);
                    const w = wordOf(sig, g.lay, n, c) orelse break :blk u(0);
                    if (w >= raster.MAX_VARYINGS or io.varying[w] == .none) break :blk u(0);
                    break :blk r(k.mov(.u32, r(io.varying[w])));
                },
                else => u(0),
            };
        }
    }

    // ── Operands ──

    /// A source's component `c` (after its swizzle) as raw bits: a u32
    /// operand, no modifier applied.
    fn bits(g: *Gen, o: *const dxbc.Operand, c: u2) Arg {
        const sc = o.swizzle[c];
        switch (o.reg) {
            .temp => {
                const t = o.index[0].imm;
                if (t >= g.ntemps) {
                    _ = g.fail("r{d} read but not declared", .{t});
                    return u(0);
                }
                return r(g.temps[t][sc]);
            },
            .output => {
                const n = o.index[0].imm;
                if (n >= MAX_REGS or g.outs[n][sc] == .none) return u(0);
                return r(g.outs[n][sc]);
            },
            .input => {
                const ix = o.index[0];
                if (!ix.rel) {
                    if (ix.imm >= MAX_REGS) {
                        _ = g.fail("input v{d}", .{ix.imm});
                        return u(0);
                    }
                    return g.ins[ix.imm][sc];
                }
                // (v[r + n], over a dcl_indexrange: a select among the
                // declared inputs' component; an index past them reads 0.
                // Final Fantasy XIV's vertex shaders pick a skinning
                // input so)
                const at = g.k.op2(.iadd, .u32, g.relValue(ix), u(ix.imm));
                var acc: Arg = u(0);
                for (0..MAX_REGS) |e| {
                    if (g.in_comps[e] & (@as(u4, 1) << sc) == 0) continue;
                    const hit = g.k.cmp(.u32, .eq, r(at), u(@intCast(e)));
                    acc = r(g.k.sel(.u32, r(hit), g.ins[e][sc], acc));
                }
                return acc;
            },
            .input_thread_id, .input_thread_group_id, .input_thread_id_in_group, .input_thread_id_in_group_flattened => return g.threadId(o.reg, sc),
            .immediate32 => return u(if (o.comps == 1) o.imm[0] else o.imm[c]),
            .indexable_temp => {
                const xn = o.index[0].imm;
                if (xn >= MAX_XARRAYS or g.xlen[xn] == 0) {
                    _ = g.fail("x{d} read but not declared", .{xn});
                    return u(0);
                }
                const ix = o.index[1];
                const base = g.xat[xn];
                if (!ix.rel) return if (ix.imm < g.xlen[xn]) r(g.xregs[base + ix.imm * 4 + sc]) else u(0);
                // (an index past the array reads 0)
                const at = g.k.op2(.iadd, .u32, g.relValue(ix), u(ix.imm));
                var acc: Arg = u(0);
                for (0..g.xlen[xn]) |e| {
                    const hit = g.k.cmp(.u32, .eq, r(at), u(@intCast(e)));
                    acc = r(g.k.sel(.u32, r(hit), r(g.xregs[base + e * 4 + sc]), acc));
                }
                return acc;
            },
            .constant_buffer => return g.cbuf(o, sc),
            .immediate_constant_buffer => return g.icbRead(o, sc),
            else => {
                _ = g.fail("a source register {s}", .{@tagName(o.reg)});
                return u(0);
            },
        }
    }

    /// A relative index's value: its register's component, as a u32.
    fn relValue(g: *Gen, ix: dxbc.Index) Arg {
        const o = dxbc.Operand{ .reg = ix.rel_reg, .comps = 4, .swizzle = .{ ix.rel_comp, ix.rel_comp, ix.rel_comp, ix.rel_comp }, .dims = 1, .index = .{ .{ .imm = ix.rel_num }, .{}, .{} } };
        return g.bits(&o, 0);
    }

    fn cbuf(g: *Gen, o: *const dxbc.Operand, comp: u2) Arg {
        const k = g.k;
        const slot = o.index[0].imm;
        const cb = g.lay.cbuffer(g.lay.ctx, slot) orelse return u(0);
        const ix = o.index[1];
        if (!ix.rel) {
            if (ix.imm >= cb.vecs) return u(0);
            return r(raster.uniform(k, .u32, g.uni, cb.word + ix.imm * 4 + comp));
        }
        if (cb.vecs == 0) return u(0);
        // vec = clamp(rel + imm, 0, vecs - 1): never past the buffer
        const vec = k.op2(.imin, .u32, r(k.op2(.iadd, .u32, g.relValue(ix), u(ix.imm))), u(cb.vecs - 1));
        const off = k.op2(.shl, .u32, r(vec), u(4));
        var m = kir.global(g.uni, 32);
        m.imm = @intCast((cb.word + comp) * 4);
        return r(k.load(.u32, m, r(off)));
    }

    fn icbRead(g: *Gen, o: *const dxbc.Operand, comp: u2) Arg {
        const k = g.k;
        const ix = o.index[0];
        const entries = g.icb.len / 4;
        if (!ix.rel) {
            if (ix.imm >= entries) return u(0);
            return u(g.icb[ix.imm * 4 + comp]);
        }
        if (entries == 0) return u(0);
        // (placed in the uniform binding: one load, the index clamped, an
        // index past the entries 0; Final Fantasy XIV's pixel shaders
        // index 157, whose select chains were past the instructions a
        // program may have)
        if (entries > ICB_INLINE) if (g.lay.icb(g.lay.ctx)) |word| {
            const at = k.op2(.iadd, .u32, g.relValue(ix), u(ix.imm));
            const in = k.cmp(.u32, .lt, r(at), u(@intCast(entries)));
            const e = k.op2(.imin, .u32, r(at), u(@intCast(entries - 1)));
            var m = kir.global(g.uni, 32);
            m.imm = @intCast((word + comp) * 4);
            const v = k.load(.u32, m, r(k.op2(.shl, .u32, r(e), u(4))));
            return r(k.sel(.u32, r(in), r(v), u(0)));
        };
        // (a select chain: its code grows with the entries)
        if (entries > MAX_ICB_SELECT) {
            _ = g.fail("an immediate constant buffer of {d} entries read by a relative index (at most {d} yet)", .{ entries, MAX_ICB_SELECT });
            return u(0);
        }
        // a select chain over the entries (an index past them reads 0)
        const at = k.op2(.iadd, .u32, g.relValue(ix), u(ix.imm));
        var acc: Arg = u(0);
        for (0..entries) |e| {
            const hit = k.cmp(.u32, .eq, r(at), u(@intCast(e)));
            acc = r(k.sel(.u32, r(hit), u(g.icb[e * 4 + comp]), acc));
        }
        return acc;
    }

    /// A float source: the bits as f32, its modifiers applied.
    fn fsrc(g: *Gen, o: *const dxbc.Operand, c: u2) Arg {
        const k = g.k;
        var a = g.bits(o, c);
        if (a == .reg) a = r(k.mov(.f32, a));
        if (o.abs) a = r(k.op1(.fabs, .f32, a));
        if (o.neg) a = r(k.op1(.fneg, .f32, a));
        return a;
    }

    /// An integer source (`ty` i32 or u32), its modifiers applied as two's
    /// complement (D3D's integer negate).
    fn isrc(g: *Gen, o: *const dxbc.Operand, c: u2, ty: kir.Ty) Arg {
        const k = g.k;
        var a = g.bits(o, c);
        if (a == .reg and ty != .u32) a = r(k.mov(ty, a));
        if (o.abs) a = r(k.op1(.iabs, .i32, if (ty == .i32) a else r(k.mov(.i32, a))));
        if (o.neg) a = r(k.op1(.ineg, ty, a));
        return a;
    }

    /// A u32 condition's pred: nonzero (`nz`) or zero.
    fn cond(g: *Gen, o: *const dxbc.Operand, nz: bool) Arg {
        return r(g.k.cmp(.u32, if (nz) .ne else .eq, g.bits(o, 0), u(0)));
    }

    /// The destination's component register (none: not written).
    fn dstReg(g: *Gen, o: *const dxbc.Operand, c: u2) V {
        if (o.mask & (@as(u4, 1) << c) == 0) return .none;
        switch (o.reg) {
            .null => return .none,
            .temp => {
                const t = o.index[0].imm;
                if (t >= g.ntemps) {
                    _ = g.fail("r{d} written but not declared", .{t});
                    return .none;
                }
                return g.temps[t][c];
            },
            .output => {
                const n = o.index[0].imm;
                if (n >= MAX_REGS) return .none;
                if (g.outs[n][c] == .none) {
                    const v = g.k.reg(.u32);
                    g.k.set(v, .mov, u(0), no, no);
                    g.outs[n][c] = v;
                }
                return g.outs[n][c];
            },
            .indexable_temp => {
                const xn = o.index[0].imm;
                if (xn >= MAX_XARRAYS or o.index[1].imm >= g.xlen[xn]) {
                    _ = g.fail("x{d}[{d}] written but not declared", .{ xn, o.index[1].imm });
                    return .none;
                }
                return g.xregs[g.xat[xn] + o.index[1].imm * 4 + c];
            },
            .output_depth, .output_depth_greater_equal, .output_depth_less_equal => {
                if (c != 0) return .none;
                if (g.depth_out == .none) {
                    const v = g.k.reg(.u32);
                    g.k.set(v, .mov, u(0), no, no);
                    g.depth_out = v;
                }
                return g.depth_out;
            },
            else => {
                _ = g.fail("a destination register {s}", .{@tagName(o.reg)});
                return .none;
            },
        }
    }

    /// Writes each component's value (after all are read), a float's
    /// clamped to [0, 1] when the instruction saturates.
    fn write(g: *Gen, o: *const dxbc.Operand, vals: [4]?Arg, sat: bool) void {
        const k = g.k;
        // (x#[relative]: every entry, the one the index names changed)
        var at: V = .none;
        if (o.reg == .indexable_temp and o.index[1].rel) at = k.op2(.iadd, .u32, g.relValue(o.index[1]), u(o.index[1].imm));
        for (0..4) |c_| {
            const c: u2 = @intCast(c_);
            const v = vals[c] orelse continue;
            if (at != .none) {
                if (o.mask & (@as(u4, 1) << c) == 0) continue;
                const xn = o.index[0].imm;
                if (xn >= MAX_XARRAYS or g.xlen[xn] == 0) {
                    _ = g.fail("x{d} written but not declared", .{xn});
                    return;
                }
                var x = v;
                if (sat) {
                    const fx = if (x == .reg) r(k.mov(.f32, x)) else x;
                    x = r(k.op2(.fmin, .f32, r(k.op2(.fmax, .f32, fx, f(0))), f(1)));
                }
                const xv = k.mov(.u32, x);
                for (0..g.xlen[xn]) |e| {
                    const reg = g.xregs[g.xat[xn] + e * 4 + c];
                    k.set(reg, .sel, r(xv), r(reg), r(k.cmp(.u32, .eq, r(at), u(@intCast(e)))));
                }
                continue;
            }
            const d = g.dstReg(o, c);
            if (d == .none) continue;
            var x = v;
            if (sat) {
                const fx = if (x == .reg) r(k.mov(.f32, x)) else x;
                x = r(k.op2(.fmin, .f32, r(k.op2(.fmax, .f32, fx, f(0))), f(1)));
            }
            k.set(d, .mov, x, no, no);
        }
    }

    fn masked(o: *const dxbc.Operand, c: u2) bool {
        return o.reg != .null and o.mask & (@as(u4, 1) << c) != 0;
    }

    // ── Instructions ──

    fn inst(g: *Gen, i: *const dxbc.Inst) void {
        const k = g.k;
        const op = i.op;
        const n = @intFromEnum(op);
        if (op == .customdata or (n >= @intFromEnum(dxbc.Op.dcl_resource) and n <= @intFromEnum(dxbc.Op.dcl_global_flags)) or
            (n >= @intFromEnum(dxbc.Op.dcl_thread_group) and n <= @intFromEnum(dxbc.Op.dcl_resource_structured))) return g.declare(i);
        const sat = i.saturate;
        // (a switch's labels read, its body not yet open: opened here)
        if (g.nflow != 0 and op != .case and op != .default and op != .endswitch) {
            const fl = &g.flow[g.nflow - 1];
            if (fl.sw and (fl.pending != .none or fl.default)) {
                var c = fl.pending;
                if (fl.default) {
                    const none = k.op1(.pnot, .pred, r(fl.any));
                    c = if (c == .none) none else k.op2(.por, .pred, r(c), r(none));
                }
                k.ifp(r(c));
                fl.open = true;
                fl.pending = .none;
                fl.default = false;
            }
        }
        switch (op) {
            .nop, .label => {},
            .@"switch" => g.switchBegin(i),
            .case, .default => {
                if (g.nflow == 0 or !g.flow[g.nflow - 1].sw) {
                    _ = g.fail("a case outside a switch", .{});
                    return;
                }
                const fl = &g.flow[g.nflow - 1];
                if (fl.open) {
                    k.endif();
                    fl.open = false;
                }
                if (op == .default) {
                    fl.default = true;
                } else {
                    const m = k.cmp(.u32, .eq, r(fl.val), u(i.operands[0].imm[0]));
                    fl.pending = if (fl.pending == .none) m else k.op2(.por, .pred, r(fl.pending), r(m));
                }
            },
            .endswitch => g.switchEnd(),
            // float ops, componentwise
            .add, .mul, .div, .min, .max, .mad, .mov, .frc, .round_ne, .round_ni, .round_pi, .round_z, .exp, .log, .rsq, .sqrt, .rcp, .eq, .ne, .lt, .ge => {
                const d = &i.operands[0];
                var vals: [4]?Arg = .{ null, null, null, null };
                for (0..4) |c_| {
                    const c: u2 = @intCast(c_);
                    if (!masked(d, c)) continue;
                    vals[c] = g.floatOp(op, i, c);
                }
                g.write(d, vals, sat and !isCompare(op));
            },
            .movc => {
                const d = &i.operands[0];
                var vals: [4]?Arg = .{ null, null, null, null };
                for (0..4) |c_| {
                    const c: u2 = @intCast(c_);
                    if (!masked(d, c)) continue;
                    const p = k.cmp(.u32, .ne, g.bits(&i.operands[1], c), u(0));
                    // (sources with modifiers move as floats)
                    const a = if (i.operands[2].neg or i.operands[2].abs) g.fsrc(&i.operands[2], c) else g.bits(&i.operands[2], c);
                    const b = if (i.operands[3].neg or i.operands[3].abs) g.fsrc(&i.operands[3], c) else g.bits(&i.operands[3], c);
                    vals[c] = r(k.sel(.u32, r(p), asU32(k, a), asU32(k, b)));
                }
                g.write(d, vals, sat);
            },
            .dp2, .dp3, .dp4 => {
                const len: usize = switch (op) {
                    .dp2 => 2,
                    .dp3 => 3,
                    else => 4,
                };
                var acc = k.op2(.fmul, .f32, g.fsrc(&i.operands[1], 0), g.fsrc(&i.operands[2], 0));
                for (1..len) |c| acc = k.op3(.fmad, .f32, g.fsrc(&i.operands[1], @intCast(c)), g.fsrc(&i.operands[2], @intCast(c)), r(acc));
                const d = &i.operands[0];
                var vals: [4]?Arg = .{ null, null, null, null };
                for (0..4) |c| {
                    if (masked(d, @intCast(c))) vals[c] = r(acc);
                }
                g.write(d, vals, sat);
            },
            .sincos => {
                // two destinations: sin, cos (either null)
                var vs: [4]?Arg = .{ null, null, null, null };
                var vc: [4]?Arg = .{ null, null, null, null };
                for (0..4) |c_| {
                    const c: u2 = @intCast(c_);
                    if (masked(&i.operands[0], c)) vs[c] = r(k.op1(.fsin, .f32, g.fsrc(&i.operands[2], c)));
                    if (masked(&i.operands[1], c)) vc[c] = r(k.op1(.fcos, .f32, g.fsrc(&i.operands[2], c)));
                }
                g.write(&i.operands[0], vs, sat);
                g.write(&i.operands[1], vc, sat);
            },
            // integer ops, componentwise
            .iadd, .@"and", .@"or", .xor, .not, .ishl, .ishr, .ushr, .imin, .imax, .umin, .umax, .ineg, .ieq, .ine, .ilt, .ige, .ult, .uge, .imad, .umad, .ftoi, .ftou, .itof, .utof, .ubfe, .ibfe, .bfi, .bfrev, .countbits, .firstbit_hi, .firstbit_lo, .firstbit_shi, .f32tof16, .f16tof32 => {
                const d = &i.operands[0];
                var vals: [4]?Arg = .{ null, null, null, null };
                for (0..4) |c_| {
                    const c: u2 = @intCast(c_);
                    if (!masked(d, c)) continue;
                    vals[c] = g.intOp(op, i, c);
                }
                g.write(d, vals, sat and (op == .itof or op == .utof));
            },
            .imul, .umul => {
                // dst0: the high 32 bits, dst1: the low
                const ty: kir.Ty = if (op == .imul) .i32 else .u32;
                var hi: [4]?Arg = .{ null, null, null, null };
                var lo: [4]?Arg = .{ null, null, null, null };
                for (0..4) |c_| {
                    const c: u2 = @intCast(c_);
                    const a = g.isrc(&i.operands[2], c, ty);
                    const b = g.isrc(&i.operands[3], c, ty);
                    if (masked(&i.operands[0], c)) hi[c] = r(k.mov(.u32, r(k.op2(.imulhi, ty, a, b))));
                    if (masked(&i.operands[1], c)) lo[c] = r(k.mov(.u32, r(k.op2(.imul, ty, a, b))));
                }
                g.write(&i.operands[0], hi, false);
                g.write(&i.operands[1], lo, false);
            },
            .uaddc, .usubb => {
                // dst0: the sum (difference), dst1: the carry (borrow), 1 or 0
                var v0: [4]?Arg = .{ null, null, null, null };
                var v1: [4]?Arg = .{ null, null, null, null };
                for (0..4) |c_| {
                    const c: u2 = @intCast(c_);
                    const a = g.isrc(&i.operands[2], c, .u32);
                    const b = g.isrc(&i.operands[3], c, .u32);
                    const res = k.op2(if (op == .uaddc) .iadd else .isub, .u32, a, b);
                    // (a carry: the sum below an addend; a borrow: a below b)
                    const flag = if (op == .uaddc) k.cmp(.u32, .lt, r(res), a) else k.cmp(.u32, .lt, a, b);
                    if (masked(&i.operands[0], c)) v0[c] = r(res);
                    if (masked(&i.operands[1], c)) v1[c] = r(k.sel(.u32, r(flag), u(1), u(0)));
                }
                g.write(&i.operands[0], v0, false);
                g.write(&i.operands[1], v1, false);
            },
            .swapc => {
                // dst0 = cond ? src2 : src1, dst1 = cond ? src1 : src2
                var v0: [4]?Arg = .{ null, null, null, null };
                var v1: [4]?Arg = .{ null, null, null, null };
                for (0..4) |c_| {
                    const c: u2 = @intCast(c_);
                    const which = k.cmp(.u32, .ne, g.isrc(&i.operands[2], c, .u32), u(0));
                    const a = g.isrc(&i.operands[3], c, .u32);
                    const b = g.isrc(&i.operands[4], c, .u32);
                    if (masked(&i.operands[0], c)) v0[c] = r(k.sel(.u32, r(which), b, a));
                    if (masked(&i.operands[1], c)) v1[c] = r(k.sel(.u32, r(which), a, b));
                }
                g.write(&i.operands[0], v0, false);
                g.write(&i.operands[1], v1, false);
            },
            .udiv => {
                // dst0: the quotient, dst1: the remainder
                var q: [4]?Arg = .{ null, null, null, null };
                var rm: [4]?Arg = .{ null, null, null, null };
                for (0..4) |c_| {
                    const c: u2 = @intCast(c_);
                    if (!masked(&i.operands[0], c) and !masked(&i.operands[1], c)) continue;
                    const qr = g.udivmod(g.isrc(&i.operands[2], c, .u32), g.isrc(&i.operands[3], c, .u32));
                    if (masked(&i.operands[0], c)) q[c] = r(qr[0]);
                    if (masked(&i.operands[1], c)) rm[c] = r(qr[1]);
                }
                g.write(&i.operands[0], q, false);
                g.write(&i.operands[1], rm, false);
            },
            // flow
            .@"if" => {
                k.ifp(g.cond(&i.operands[0], i.nonzero));
                g.depth += 1;
            },
            .@"else" => k.els(),
            .endif => {
                k.endif();
                g.depth -|= 1;
            },
            .loop => {
                k.loop();
                g.depth += 1;
                if (g.nflow == MAX_FLOW) {
                    _ = g.fail("flow nested past {d}", .{MAX_FLOW});
                    return;
                }
                g.flow[g.nflow] = .{ .sw = false };
                g.nflow += 1;
            },
            .endloop => {
                k.endloop();
                g.depth -|= 1;
                g.nflow -|= 1;
                g.leaveIfDone();
            },
            .@"break" => k.brk(u(1)),
            .breakc => k.brk(g.cond(&i.operands[0], i.nonzero)),
            .@"continue" => g.continueIf(u(1)),
            .continuec => g.continueIf(g.cond(&i.operands[0], i.nonzero)),
            .discard => {
                const p = g.cond(&i.operands[0], i.nonzero);
                if (g.discard != .none) k.set(g.discard, .por, r(g.discard), p, no);
            },
            .ret => if (g.depth != 0) {
                // (a compute shader's lanes leave where they return; the
                // other stages' outputs are taken at the end: the body
                // left, `done` set)
                if (g.stage == .compute) k.ret() else g.returnIf(u(1));
            },
            .retc => {
                const c = g.cond(&i.operands[0], i.nonzero);
                if (g.stage == .compute) {
                    k.ifp(c);
                    k.ret();
                    k.endif();
                } else g.returnIf(c);
            },
            .deriv_rtx, .deriv_rty, .deriv_rtx_coarse, .deriv_rtx_fine, .deriv_rty_coarse, .deriv_rty_fine => {
                const up = op == .deriv_rty or op == .deriv_rty_coarse or op == .deriv_rty_fine;
                const d = &i.operands[0];
                var vals: [4]?Arg = .{ null, null, null, null };
                for (0..4) |c_| {
                    const c: u2 = @intCast(c_);
                    if (masked(d, c)) vals[c] = g.deriv(g.fsrc(&i.operands[1], c), up);
                }
                g.write(d, vals, sat);
            },
            .sample, .sample_l, .sample_b, .sample_d, .sample_c, .sample_c_lz => g.sample(i),
            .gather4, .gather4_c => g.gather(i),
            .ld => g.ld(i),
            .resinfo => g.resinfo(i),
            .ld_uav_typed => g.ldUav(i),
            .store_uav_typed => g.storeUav(i),
            .ld_raw, .ld_structured => g.ldBuf(i),
            .store_raw, .store_structured => g.storeBuf(i),
            .bufinfo => g.bufinfo(i),
            .atomic_and, .atomic_or, .atomic_xor, .atomic_cmp_store, .atomic_iadd, .atomic_imax, .atomic_imin, .atomic_umax, .atomic_umin, .imm_atomic_iadd, .imm_atomic_and, .imm_atomic_or, .imm_atomic_xor, .imm_atomic_exch, .imm_atomic_cmp_exch, .imm_atomic_imax, .imm_atomic_imin, .imm_atomic_umax, .imm_atomic_umin => g.atomic(i),
            // (D3D11_SB_SYNC_THREADS_IN_GROUP: a barrier; the memory fences
            // alone are the order a lane's own accesses have already)
            .sync => if (i.raw[0] & 0x800 != 0) k.barrier(),
            else => _ = g.fail("instruction {s} not yet", .{@tagName(op)}),
        }
    }

    /// switch: its selector kept, its labels read ahead (to its endswitch,
    /// nested switches' left out) for `default`, the once-round loop
    /// opened.
    fn switchBegin(g: *Gen, i: *const dxbc.Inst) void {
        const k = g.k;
        if (g.nflow == MAX_FLOW) {
            _ = g.fail("flow nested past {d}", .{MAX_FLOW});
            return;
        }
        const val = k.mov(.u32, g.isrc(&i.operands[0], 0, .u32));
        var any: V = k.cmp(.u32, .ne, r(val), r(val));
        if (g.rd) |live| {
            var ahead = live.*;
            var nest: u32 = 0;
            while (ahead.next() catch null) |j| switch (j.op) {
                .@"switch" => nest += 1,
                .endswitch => {
                    if (nest == 0) break;
                    nest -= 1;
                },
                .case => if (nest == 0) {
                    any = k.op2(.por, .pred, r(any), r(k.cmp(.u32, .eq, r(val), u(j.operands[0].imm[0]))));
                },
                else => {},
            };
        }
        const cont = k.reg(.u32);
        k.set(cont, .mov, u(0), no, no);
        k.loop();
        g.depth += 1;
        g.flow[g.nflow] = .{ .sw = true, .val = val, .any = any, .cont = cont };
        g.nflow += 1;
    }

    /// endswitch: the last body closed, the once-round loop left; a
    /// `continue` taken inside it continues the enclosing loop (or leaves
    /// an enclosing switch with its own flag set).
    fn switchEnd(g: *Gen) void {
        const k = g.k;
        if (g.nflow == 0 or !g.flow[g.nflow - 1].sw) {
            _ = g.fail("an endswitch with no switch", .{});
            return;
        }
        const fl = g.flow[g.nflow - 1];
        if (fl.open) k.endif();
        k.brk(u(1));
        k.endloop();
        g.depth -|= 1;
        g.nflow -= 1;
        if (fl.cont_used) g.continueIf(r(k.cmp(.u32, .ne, r(fl.cont), u(0))));
        g.leaveIfDone();
    }

    /// continue(c): the innermost loop's; out of a switch first (its flag
    /// set, the switch left).
    fn continueIf(g: *Gen, c: Arg) void {
        const k = g.k;
        if (g.nflow != 0 and g.flow[g.nflow - 1].sw) {
            const fl = &g.flow[g.nflow - 1];
            k.set(fl.cont, .sel, u(1), r(fl.cont), c);
            fl.cont_used = true;
            k.brk(c);
        } else k.cont(c);
    }

    fn isCompare(op: dxbc.Op) bool {
        return op == .eq or op == .ne or op == .lt or op == .ge;
    }

    fn floatOp(g: *Gen, op: dxbc.Op, i: *const dxbc.Inst, c: u2) Arg {
        const k = g.k;
        const s = i.operands[1..];
        return switch (op) {
            // (a copy: `mov r0.xyzw, r0.wzyx` reads every source before it writes)
            .mov => if (s[0].neg or s[0].abs) g.fsrc(&s[0], c) else asU32(k, g.bits(&s[0], c)),
            .add => r(k.op2(.fadd, .f32, g.fsrc(&s[0], c), g.fsrc(&s[1], c))),
            .mul => r(k.op2(.fmul, .f32, g.fsrc(&s[0], c), g.fsrc(&s[1], c))),
            // (Direct3D's div is within 2.5 ulp for divisors in 2^-126..2^126,
            // as fxc and the drivers make it: a times rcp(b), rcp as Direct3D's
            // own (within 1 ulp; MUFU.RCP on the RTX), x/0 infinite and x/inf
            // 0 as Direct3D has them. KIR's fdiv is correctly rounded on every
            // target, so expanded: about 80 instructions and two branches on
            // the RTX, half of Superposition's ps1825.)
            .div => r(k.op2(.fmul, .f32, g.fsrc(&s[0], c), r(k.op1(.frcp, .f32, g.fsrc(&s[1], c))))),
            .min => r(k.op2(.fmin, .f32, g.fsrc(&s[0], c), g.fsrc(&s[1], c))),
            .max => r(k.op2(.fmax, .f32, g.fsrc(&s[0], c), g.fsrc(&s[1], c))),
            .mad => r(k.op3(.fmad, .f32, g.fsrc(&s[0], c), g.fsrc(&s[1], c), g.fsrc(&s[2], c))),
            .frc => blk: {
                const x = g.fsrc(&s[0], c);
                break :blk r(k.op2(.fsub, .f32, x, r(k.op1(.ffloor, .f32, x))));
            },
            .round_ne => r(k.op1(.frne, .f32, g.fsrc(&s[0], c))),
            .round_ni => r(k.op1(.ffloor, .f32, g.fsrc(&s[0], c))),
            .round_pi => r(k.op1(.fceil, .f32, g.fsrc(&s[0], c))),
            .round_z => r(k.op1(.ftrunc, .f32, g.fsrc(&s[0], c))),
            .exp => r(k.op1(.fexp2, .f32, g.fsrc(&s[0], c))),
            .log => r(k.op1(.flog2, .f32, g.fsrc(&s[0], c))),
            .rsq => r(k.op1(.frsq, .f32, g.fsrc(&s[0], c))),
            .sqrt => r(k.sqrt(g.fsrc(&s[0], c))),
            .rcp => r(k.op1(.frcp, .f32, g.fsrc(&s[0], c))),
            .eq, .ne, .lt, .ge => blk: {
                const cmp: kir.Cmp = switch (op) {
                    .eq => .eq,
                    .ne => .ne,
                    .lt => .lt,
                    else => .ge,
                };
                const p = k.cmp(.f32, cmp, g.fsrc(&s[0], c), g.fsrc(&s[1], c));
                break :blk r(k.sel(.u32, r(p), u(0xffff_ffff), u(0)));
            },
            else => u(0),
        };
    }

    fn intOp(g: *Gen, op: dxbc.Op, i: *const dxbc.Inst, c: u2) Arg {
        const k = g.k;
        const s = i.operands[1..];
        return switch (op) {
            .iadd => r(k.op2(.iadd, .u32, g.isrc(&s[0], c, .u32), g.isrc(&s[1], c, .u32))),
            .@"and" => r(k.op2(.@"and", .u32, g.isrc(&s[0], c, .u32), g.isrc(&s[1], c, .u32))),
            .@"or" => r(k.op2(.@"or", .u32, g.isrc(&s[0], c, .u32), g.isrc(&s[1], c, .u32))),
            .xor => r(k.op2(.xor, .u32, g.isrc(&s[0], c, .u32), g.isrc(&s[1], c, .u32))),
            .not => r(k.op1(.not, .u32, g.isrc(&s[0], c, .u32))),
            // (shift counts are their low 5 bits)
            .ishl => r(k.op2(.shl, .u32, g.isrc(&s[0], c, .u32), r(k.op2(.@"and", .u32, g.isrc(&s[1], c, .u32), u(31))))),
            .ushr => r(k.op2(.shr, .u32, g.isrc(&s[0], c, .u32), r(k.op2(.@"and", .u32, g.isrc(&s[1], c, .u32), u(31))))),
            .ishr => r(k.mov(.u32, r(k.op2(.shr, .i32, g.isrc(&s[0], c, .i32), r(k.mov(.i32, r(k.op2(.@"and", .u32, g.isrc(&s[1], c, .u32), u(31))))))))),
            .imin => r(k.mov(.u32, r(k.op2(.imin, .i32, g.isrc(&s[0], c, .i32), g.isrc(&s[1], c, .i32))))),
            .imax => r(k.mov(.u32, r(k.op2(.imax, .i32, g.isrc(&s[0], c, .i32), g.isrc(&s[1], c, .i32))))),
            .umin => r(k.op2(.imin, .u32, g.isrc(&s[0], c, .u32), g.isrc(&s[1], c, .u32))),
            .umax => r(k.op2(.imax, .u32, g.isrc(&s[0], c, .u32), g.isrc(&s[1], c, .u32))),
            .ineg => r(k.op1(.ineg, .u32, g.isrc(&s[0], c, .u32))),
            .imad => r(k.mov(.u32, r(k.op3(.imad, .i32, g.isrc(&s[0], c, .i32), g.isrc(&s[1], c, .i32), g.isrc(&s[2], c, .i32))))),
            .umad => r(k.op3(.imad, .u32, g.isrc(&s[0], c, .u32), g.isrc(&s[1], c, .u32), g.isrc(&s[2], c, .u32))),
            .ieq, .ine, .ilt, .ige, .ult, .uge => blk: {
                const ty: kir.Ty = if (op == .ult or op == .uge) .u32 else .i32;
                const cmp: kir.Cmp = switch (op) {
                    .ieq => .eq,
                    .ine => .ne,
                    .ilt, .ult => .lt,
                    else => .ge,
                };
                const p = k.cmp(ty, cmp, g.isrc(&s[0], c, ty), g.isrc(&s[1], c, ty));
                break :blk r(k.sel(.u32, r(p), u(0xffff_ffff), u(0)));
            },
            // (D3D's float to integer rounds toward zero)
            .ftoi => r(k.mov(.u32, r(k.cvt(.f32, .i32, .rz, g.fsrc(&s[0], c))))),
            .ftou => r(k.mov(.u32, r(k.cvt(.f32, .u32, .rz, g.fsrc(&s[0], c))))),
            .itof => r(k.cvt(.i32, .f32, .rne, g.isrc(&s[0], c, .i32))),
            .utof => r(k.cvt(.u32, .f32, .rne, g.isrc(&s[0], c, .u32))),
            // bit fields: width (low 5 bits), offset, value
            .ubfe => r(k.op3(.bfe, .u32, g.isrc(&s[2], c, .u32), r(k.op2(.@"and", .u32, g.isrc(&s[1], c, .u32), u(31))), r(k.op2(.@"and", .u32, g.isrc(&s[0], c, .u32), u(31))))),
            .ibfe => r(k.mov(.u32, r(k.op3(.bfe, .i32, g.isrc(&s[2], c, .i32), r(k.mov(.i32, r(k.op2(.@"and", .u32, g.isrc(&s[1], c, .u32), u(31))))), r(k.mov(.i32, r(k.op2(.@"and", .u32, g.isrc(&s[0], c, .u32), u(31))))))))),
            // bfi width, offset, insert, base: mask = ((1 << width) - 1) <<
            // offset (each the low 5 bits); (insert << offset) & mask |
            // base & ~mask
            .bfi => blk: {
                const w = k.op2(.@"and", .u32, g.isrc(&s[0], c, .u32), u(31));
                const o = k.op2(.@"and", .u32, g.isrc(&s[1], c, .u32), u(31));
                const ones = k.op2(.isub, .u32, r(k.op2(.shl, .u32, u(1), r(w))), u(1));
                const mask = k.op2(.shl, .u32, r(ones), r(o));
                const ins = k.op2(.@"and", .u32, r(k.op2(.shl, .u32, g.isrc(&s[2], c, .u32), r(o))), r(mask));
                const keep = k.op2(.@"and", .u32, g.isrc(&s[3], c, .u32), r(k.op1(.not, .u32, r(mask))));
                break :blk r(k.op2(.@"or", .u32, r(ins), r(keep)));
            },
            .bfrev => r(bitReverse(k, g.isrc(&s[0], c, .u32))),
            .countbits => r(popCount(k, g.isrc(&s[0], c, .u32))),
            // the lowest set bit's index; none: 0xffffffff
            .firstbit_lo => blk: {
                const x = g.isrc(&s[0], c, .u32);
                const low = k.op2(.@"and", .u32, x, r(k.op1(.ineg, .u32, x)));
                const n = popCount(k, r(k.op2(.isub, .u32, r(low), u(1))));
                break :blk r(k.sel(.u32, r(k.cmp(.u32, .eq, x, u(0))), u(0xffff_ffff), r(n)));
            },
            // the highest set bit counted from the top (bit 31: 0); for
            // shi a negative value's highest clear bit; none: 0xffffffff
            .firstbit_hi, .firstbit_shi => blk: {
                var x = g.isrc(&s[0], c, .u32);
                if (op == .firstbit_shi) {
                    const neg = k.cmp(.i32, .lt, r(k.mov(.i32, x)), r(k.mov(.i32, u(0))));
                    x = r(k.sel(.u32, r(neg), r(k.op1(.not, .u32, x)), x));
                }
                var y = k.mov(.u32, x);
                for ([_]u32{ 1, 2, 4, 8, 16 }) |sh| y = k.op2(.@"or", .u32, r(y), r(k.op2(.shr, .u32, r(y), u(sh))));
                const lead = popCount(k, r(k.op1(.not, .u32, r(y))));
                break :blk r(k.sel(.u32, r(k.cmp(.u32, .eq, x, u(0))), u(0xffff_ffff), r(lead)));
            },
            // a float as a half's bits (the low 16, nearest even), and back
            .f32tof16 => r(k.op2(.@"and", .u32, r(k.mov(.u32, r(k.cvt(.f32, .f16, .rne, g.fsrc(&s[0], c))))), u(0xffff))),
            .f16tof32 => r(k.mov(.u32, r(k.cvt(.f16, .f32, .rne, r(k.mov(.f16, r(k.op2(.@"and", .u32, g.isrc(&s[0], c, .u32), u(0xffff))))))))),
            else => u(0),
        };
    }

    /// The set bits of a u32 (SWAR: pairs, nibbles, bytes, then the bytes
    /// summed by a multiply).
    fn popCount(k: *kir.Kernel, a: Arg) V {
        var x = k.op2(.isub, .u32, a, r(k.op2(.@"and", .u32, r(k.op2(.shr, .u32, a, u(1))), u(0x5555_5555))));
        x = k.op2(.iadd, .u32, r(k.op2(.@"and", .u32, r(x), u(0x3333_3333))), r(k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(x), u(2))), u(0x3333_3333))));
        x = k.op2(.@"and", .u32, r(k.op2(.iadd, .u32, r(x), r(k.op2(.shr, .u32, r(x), u(4))))), u(0x0f0f_0f0f));
        return k.op2(.shr, .u32, r(k.op2(.imul, .u32, r(x), u(0x0101_0101))), u(24));
    }

    /// A u32's bits in the other order (swaps of halves, bytes, nibbles,
    /// pairs, bits).
    fn bitReverse(k: *kir.Kernel, a: Arg) V {
        var x = k.op2(.@"or", .u32, r(k.op2(.shr, .u32, a, u(16))), r(k.op2(.shl, .u32, a, u(16))));
        for ([_]struct { u32, u32 }{ .{ 8, 0x00ff_00ff }, .{ 4, 0x0f0f_0f0f }, .{ 2, 0x3333_3333 }, .{ 1, 0x5555_5555 } }) |st| {
            const hi = k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(x), u(st[0]))), u(st[1]));
            const lo = k.op2(.shl, .u32, r(k.op2(.@"and", .u32, r(x), u(st[1]))), u(st[0]));
            x = k.op2(.@"or", .u32, r(hi), r(lo));
        }
        return x;
    }

    /// a / b and a % b, unsigned: 32 steps of long division (D3D: by 0,
    /// both are 0xffffffff).
    fn udivmod(g: *Gen, a: Arg, b: Arg) [2]V {
        const k = g.k;
        const q = k.reg(.u32);
        const rem = k.reg(.u32);
        const bit = k.reg(.u32);
        k.set(q, .mov, u(0), no, no);
        k.set(rem, .mov, u(0), no, no);
        k.set(bit, .mov, u(32), no, no);
        k.loop();
        k.brk(r(k.cmp(.u32, .eq, r(bit), u(0))));
        k.set(bit, .isub, r(bit), u(1), no);
        const top = k.op2(.@"and", .u32, r(k.op2(.shr, .u32, a, r(bit))), u(1));
        k.set(rem, .@"or", r(k.op2(.shl, .u32, r(rem), u(1))), r(top), no);
        const ge = k.cmp(.u32, .ge, r(rem), b);
        k.set(rem, .sel, r(k.op2(.isub, .u32, r(rem), b)), r(rem), r(ge));
        k.set(q, .sel, r(k.op2(.@"or", .u32, r(q), r(k.op2(.shl, .u32, u(1), r(bit))))), r(q), r(ge));
        k.endloop();
        const zero = k.cmp(.u32, .eq, b, u(0));
        return .{ k.sel(.u32, r(zero), u(0xffff_ffff), r(q)), k.sel(.u32, r(zero), u(0xffff_ffff), r(rem)) };
    }

    /// x's difference across the quad (x: right minus left; up: top minus
    /// bottom); 0 outside whole quads. Inside flow too, as the GPU's and
    /// GLSL's are: a quad that takes an if one way runs it together, so a
    /// derivative there is right; in one split by it, a neighbour that
    /// does not run it gives 0 (Direct3D leaves it undefined). (0 for every
    /// derivative in flow made every sample in an if or a loop
    /// read its base level: Unigine's materials, minified, sparkled).
    /// The neighbours are the lanes the pipeline's quads put them in
    /// (FragmentIO.quad_x, quad_y): the tile kernel's QUAD_X and QUAD_Y,
    /// the 3D engine's 1 and 2 (QUAD_Y there was another quad's pixel).
    fn deriv(g: *Gen, x: Arg, up: bool) Arg {
        if (!g.quads or x == .imm) return f(0);
        const k = g.k;
        const io = g.fio.?;
        const xv = asF32(k, x);
        const q: u32 = if (up) io.quad_y else io.quad_x;
        const o = k.shfl(.f32, .xor, r(xv), u(q));
        const odd = if (up) io.odd_y else io.odd_x;
        const d = k.sel(.f32, r(odd), r(k.op2(.fsub, .f32, r(xv), r(o))), r(k.op2(.fsub, .f32, r(o), r(xv))));
        if (g.depth == 0) return r(d);
        // (inside flow: a neighbour that does not run it here (the quad
        // split by it) gave whatever its register last held, an undefined
        // derivative that could be NaN or huge (a shader that makes a
        // count or a step of a level of detail could loop for ever on it;
        // the RTX hung now and then in Superposition's loading with it so):
        // 0 there, as before)
        const nb = k.op2(.xor, .u32, r(k.lane()), u(q));
        const word = k.sel(.u32, r(k.cmp(.u32, .lt, r(nb), u(32))), r(k.ballot(r(k.mov(.pred, u(1))), 0)), r(k.ballot(r(k.mov(.pred, u(1))), 1)));
        const bit = k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(word), r(k.op2(.@"and", .u32, r(nb), u(31))))), u(1));
        return r(k.sel(.f32, r(k.cmp(.u32, .ne, r(bit), u(0))), r(d), f(0)));
    }

    // ── Textures ──

    fn slotOf(g: *Gen, t: *const dxbc.Operand, s: ?*const dxbc.Operand) ?texture.Slot {
        if (t.reg != .resource) {
            _ = g.fail("a texture read of {s}", .{@tagName(t.reg)});
            return null;
        }
        const tn = t.index[0].imm;
        const sn = if (s) |x| x.index[0].imm else NO_SAMPLER;
        const slot = g.lay.texture(g.lay.ctx, tn, sn) orelse return null;
        if (slot >= texture.MAX_TEX) return null;
        const dim = g.dimOf(t);
        // (a pixel stage's 2D samples through the GPU's texture unit,
        // where its builder says: raster.pixelStage)
        const hw = if (g.fio) |io| io.tex_hw else null;
        return .{ .b = g.texb + @as(u8, @intCast(slot)), .uni = g.uni, .word = g.lay.desc_base + slot * texture.DESC_WORDS, .volume = dim == 5, .cube = dim == 6, .hw = hw };
    }

    /// A resource's declared dimension (2D when undeclared).
    fn dimOf(g: *Gen, t: *const dxbc.Operand) u8 {
        const tn = t.index[0].imm;
        if (tn >= g.res_dim.len or g.res_dim[tn] == 0) return 3;
        return g.res_dim[tn];
    }

    /// A typed UAV's dimension, as dimOf's (2D when undeclared).
    fn uavDimOf(g: *Gen, o: *const dxbc.Operand) u8 {
        const n = o.index[0].imm;
        if (n >= MAX_UAVS or g.uav_dim[n] == 0) return 3;
        return g.uav_dim[n];
    }

    fn kindOf(g: *Gen, t: *const dxbc.Operand) texture.Kind {
        const tn = t.index[0].imm;
        return if (tn < g.res_kind.len) g.res_kind[tn] else .float;
    }

    /// The four results to the destination, through the resource's swizzle.
    fn writeTexel(g: *Gen, d: *const dxbc.Operand, res: *const dxbc.Operand, t: [4]Arg) void {
        var vals: [4]?Arg = .{ null, null, null, null };
        for (0..4) |c_| {
            const c: u2 = @intCast(c_);
            if (masked(d, c)) vals[c] = asU32(g.k, t[res.swizzle[c]]);
        }
        g.write(d, vals, false);
    }

    fn sample(g: *Gen, i: *const dxbc.Inst) void {
        const k = g.k;
        const d = &i.operands[0];
        const c = &i.operands[1];
        const res = &i.operands[2];
        const smp = &i.operands[3];
        const dim = g.dimOf(res);
        const one_d = dim == 2 or dim == 7;
        // the coordinates: (s, t) and a layer (an array's), a depth (3D),
        // or a cube's face from its direction
        const x = g.fsrc(c, 0);
        var s = x;
        var t = if (one_d) f(0.5) else g.fsrc(c, 1);
        var layer: ?Arg = switch (dim) {
            7 => g.fsrc(c, 1),
            5, 8 => g.fsrc(c, 2),
            else => null,
        };
        var projection: ?texture.CubeProjection = null;
        if (dim == 6) {
            const p = texture.cubeProject(k, x, g.fsrc(c, 1), g.fsrc(c, 2));
            s = p.s;
            t = p.t;
            layer = p.face;
            projection = p;
        }
        const off = [2]i32{ i.offset[0], i.offset[1] };
        const compare = i.op == .sample_c or i.op == .sample_c_lz;
        const lod: texture.Lod = switch (i.op) {
            .sample_l => .{ .level = g.fsrc(&i.operands[4], 0) },
            .sample_c_lz => .{ .level = f(0) },
            .sample_d => blk: {
                const gx = &i.operands[4];
                const gy = &i.operands[5];
                if (projection) |p| {
                    const a = texture.cubeGradient(k, p, g.fsrc(gx, 0), g.fsrc(gx, 1), g.fsrc(gx, 2));
                    const b = texture.cubeGradient(k, p, g.fsrc(gy, 0), g.fsrc(gy, 1), g.fsrc(gy, 2));
                    break :blk .{ .grad = .{ .dsdx = a[0], .dtdx = a[1], .dsdy = b[0], .dtdy = b[1], .bias = f(0) } };
                }
                break :blk .{ .grad = .{
                    .dsdx = g.fsrc(gx, 0),
                    .dtdx = if (one_d) f(0) else g.fsrc(gx, 1),
                    .dsdy = g.fsrc(gy, 0),
                    .dtdy = if (one_d) f(0) else g.fsrc(gy, 1),
                    .bias = f(0),
                    .drdx = if (dim == 5) g.fsrc(gx, 2) else f(0),
                    .drdy = if (dim == 5) g.fsrc(gy, 2) else f(0),
                } };
            },
            else => if (g.stage == .pixel) blk: {
                const bias = if (i.op == .sample_b) g.fsrc(&i.operands[4], 0) else f(0);
                if (projection) |p| {
                    const cx = [3]Arg{ g.deriv(x, false), g.deriv(g.fsrc(c, 1), false), g.deriv(g.fsrc(c, 2), false) };
                    const cy = [3]Arg{ g.deriv(x, true), g.deriv(g.fsrc(c, 1), true), g.deriv(g.fsrc(c, 2), true) };
                    const a = texture.cubeGradient(k, p, cx[0], cx[1], cx[2]);
                    const b = texture.cubeGradient(k, p, cy[0], cy[1], cy[2]);
                    break :blk .{ .grad = .{ .dsdx = a[0], .dtdx = a[1], .dsdy = b[0], .dtdy = b[1], .bias = bias } };
                }
                break :blk .{ .grad = .{
                    .dsdx = g.deriv(s, false),
                    .dtdx = if (one_d) f(0) else g.deriv(t, false),
                    .dsdy = g.deriv(s, true),
                    .dtdy = if (one_d) f(0) else g.deriv(t, true),
                    .bias = bias,
                    .drdx = if (dim == 5) g.deriv(layer.?, false) else f(0),
                    .drdy = if (dim == 5) g.deriv(layer.?, true) else f(0),
                } };
            } else .base,
        };
        var slot = g.slotOf(res, smp) orelse {
            g.writeTexel(d, res, .{ f(0), f(0), f(0), f(1) });
            return;
        };
        // (a comparison: the reference against the texel, the descriptor's function)
        if (compare) slot.shadow = g.fsrc(&i.operands[4], 0);
        g.writeTexel(d, res, texture.sampleArray(k, slot, s, t, layer, if (compare) .float else g.kindOf(res), off, lod));
    }

    /// gather4 dst, address, t#, s# (its component: the channel), and
    /// gather4_c's reference after: a 2D texture's or array's four texels.
    fn gather(g: *Gen, i: *const dxbc.Inst) void {
        const d = &i.operands[0];
        const c = &i.operands[1];
        const res = &i.operands[2];
        const smp = &i.operands[3];
        const dim = g.dimOf(res);
        if (dim != 3 and dim != 8) {
            _ = g.fail("gather from a texture of dimension {d} (2D textures and arrays alone yet)", .{dim});
            return;
        }
        const compare = i.op == .gather4_c;
        var slot = g.slotOf(res, smp) orelse {
            g.writeTexel(d, res, .{ f(0), f(0), f(0), f(0) });
            return;
        };
        if (compare) slot.shadow = g.fsrc(&i.operands[4], 0);
        const layer: ?Arg = if (dim == 8) g.fsrc(c, 2) else null;
        const off = [2]i32{ i.offset[0], i.offset[1] };
        // (a comparison's result is its texel's first channel)
        const comp: u2 = if (compare) 0 else smp.swizzle[0];
        g.writeTexel(d, res, texture.gather(g.k, slot, g.fsrc(c, 0), g.fsrc(c, 1), layer, if (compare) .float else g.kindOf(res), off, comp));
    }

    fn ld(g: *Gen, i: *const dxbc.Inst) void {
        const k = g.k;
        const d = &i.operands[0];
        const res = &i.operands[2];
        const slot = g.slotOf(res, null) orelse {
            g.writeTexel(d, res, .{ f(0), f(0), f(0), f(1) });
            return;
        };
        // (x, y, a layer or depth, the level at w; a 1D array's layer at y)
        const dim = g.dimOf(res);
        const a = &i.operands[1];
        const x = g.isrc(a, 0, .u32);
        const y = if (dim == 1 or dim == 2 or dim == 7) u(0) else g.isrc(a, 1, .u32);
        const layer: ?Arg = switch (dim) {
            7 => g.isrc(a, 1, .u32),
            5, 8 => g.isrc(a, 2, .u32),
            else => null,
        };
        // (a buffer has no levels: its coordinate is x alone)
        const lvl = if (dim == 1) u(0) else g.isrc(a, 3, .u32);
        g.writeTexel(d, res, texture.fetchArray(k, slot, x, y, layer, g.kindOf(res), .{ i.offset[0], i.offset[1] }, lvl));
    }

    fn resinfo(g: *Gen, i: *const dxbc.Inst) void {
        const k = g.k;
        const d = &i.operands[0];
        const res = &i.operands[2];
        // (a typed UAV's (GetDimensions of a RWTexture): its view's one
        // level, the level operand 0; Final Fantasy XIV's compute passes
        // size their work so, and were not run)
        const uav = res.reg == .unordered_access_view;
        const slot = (if (uav) g.uavSlot(res) else g.slotOf(res, null)) orelse return;
        const lod = if (uav) u(0) else g.isrc(&i.operands[1], 0, .u32);
        const sz = texture.size(k, slot, lod);
        // (x width; y height, a 1D array's layers; z a 2D array's layers,
        // a 3D texture's depth; w the levels)
        const dim = if (uav) g.uavDimOf(res) else g.dimOf(res);
        var raw: [4]Arg = .{ sz[0], sz[1], u(0), texture.levelCount(k, slot) };
        switch (dim) {
            2 => raw[1] = u(0),
            7 => raw[1] = texture.layerSize(k, slot, lod),
            5, 8 => raw[2] = texture.layerSize(k, slot, lod),
            else => {},
        }
        // (bits 11-12: the return type: 0 float, 1 1/float, 2 uint)
        const rt = (i.raw[0] >> 11) & 3;
        var t: [4]Arg = undefined;
        for (0..4) |c| {
            const w = asU32(k, raw[c]);
            t[c] = switch (rt) {
                2 => w,
                1 => if (c < 3) r(k.op1(.frcp, .f32, r(k.cvt(.u32, .f32, .rne, w)))) else r(k.cvt(.u32, .f32, .rne, w)),
                else => r(k.cvt(.u32, .f32, .rne, w)),
            };
        }
        g.writeTexel(d, res, t);
    }

    // ── Compute ──

    /// A thread id's component: vThreadID (the group's id times its size,
    /// plus the thread's place in it), vThreadGroupID, vThreadIDInGroup,
    /// vThreadIDInGroupFlattened.
    fn threadId(g: *Gen, reg: dxbc.Reg, c: u2) Arg {
        const k = g.k;
        if (g.stage != .compute) {
            _ = g.fail("a thread id outside a compute shader", .{});
            return u(0);
        }
        const dim: u2 = @min(c, 2);
        return switch (reg) {
            .input_thread_group_id => r(k.gid(dim)),
            .input_thread_id_in_group => r(k.tid(dim)),
            .input_thread_id => r(k.op3(.imad, .u32, r(k.gid(dim)), u(k.group[dim]), r(k.tid(dim)))),
            else => blk: {
                // ((z * height + y) * width + x)
                const zy = k.op3(.imad, .u32, r(k.tid(2)), u(k.group[1]), r(k.tid(1)));
                break :blk r(k.op3(.imad, .u32, r(zy), u(k.group[0]), r(k.tid(0))));
            },
        };
    }

    /// A raw or structured buffer's memory: a UAV's, a t#'s, or
    /// groupshared g#'s: where it is, its bytes and its stride.
    const Place = struct { mem: kir.Mem, base: Arg, bytes: Arg, stride: Arg };

    fn bufPlace(g: *Gen, o: *const dxbc.Operand) ?Place {
        const k = g.k;
        const n = o.index[0].imm;
        switch (o.reg) {
            .unordered_access_view => {
                if (n >= MAX_UAVS or g.uav_buf[n] == .typed) return g.failNull("u{d} read or written as a buffer", .{n});
                const m = g.lay.uav(g.lay.ctx, n) orelse return null;
                return .{ .mem = kir.global(m.b, 32), .base = u(0), .bytes = r(raster.uniform(k, .u32, g.uni, m.word)), .stride = if (g.uav_stride[n] != 0) u(g.uav_stride[n]) else r(raster.uniform(k, .u32, g.uni, m.word + 1)) };
            },
            .resource => {
                if (n >= g.res_buf.len or g.res_buf[n] == .none) return g.failNull("t{d} read as a buffer, not declared one", .{n});
                const m = g.lay.tbuffer(g.lay.ctx, n) orelse return null;
                // (a draw's: the pipeline's buffer m.b, after the stage's
                // first binding; a compute kernel's: the binding itself)
                const first: u8 = if (g.vio) |io| io.buffers else if (g.fio) |io| io.buffers else 0;
                return .{ .mem = kir.global(first + m.b, 32), .base = u(0), .bytes = r(raster.uniform(k, .u32, g.uni, m.word)), .stride = if (g.res_stride[n] != 0) u(g.res_stride[n]) else r(raster.uniform(k, .u32, g.uni, m.word + 1)) };
            },
            .thread_group_shared_memory => {
                if (n >= MAX_TGSM or g.tgsm[n].bytes == 0) return g.failNull("g{d} not declared", .{n});
                const t = g.tgsm[n];
                return .{ .mem = kir.shared(32), .base = u(t.base), .bytes = u(t.bytes), .stride = u(t.stride) };
            },
            else => return g.failNull("a buffer access of {s}", .{@tagName(o.reg)}),
        }
    }

    fn failNull(g: *Gen, comptime fmt: []const u8, args: anytype) ?Place {
        _ = g.fail(fmt, args);
        return null;
    }

    /// The byte offset an instruction addresses: a raw buffer's operand
    /// .x; a structured one's element (.x) times the stride, plus the
    /// offset in it (the next operand's .x).
    fn bufAddr(g: *Gen, pl: Place, structured: bool, a: *const dxbc.Operand, b: ?*const dxbc.Operand) V {
        const k = g.k;
        if (!structured) return k.mov(.u32, g.isrc(a, 0, .u32));
        const off = if (b) |x| g.isrc(x, 0, .u32) else g.isrc(a, 1, .u32);
        return k.op3(.imad, .u32, g.isrc(a, 0, .u32), pl.stride, off);
    }

    /// The word at byte `at` + 4 * w (past the end: 0).
    fn loadWord(g: *Gen, pl: Place, at: V, w: u32) V {
        const k = g.k;
        const off = k.op2(.iadd, .u32, r(at), u(4 * w));
        const inside = k.cmp(.u32, .lt, r(off), r(k.op2(.isub, .u32, r(k.op2(.imax, .u32, pl.bytes, u(4))), u(3))));
        const clamped = k.op2(.imin, .u32, r(off), r(k.op2(.isub, .u32, r(k.op2(.imax, .u32, pl.bytes, u(4))), u(4))));
        const v = k.load(.u32, pl.mem, r(k.op2(.iadd, .u32, pl.base, r(clamped))));
        return k.sel(.u32, r(inside), r(v), u(0));
    }

    /// ld_raw and ld_structured: words from the address on, the source's
    /// swizzle choosing which go where.
    fn ldBuf(g: *Gen, i: *const dxbc.Inst) void {
        const structured = i.op == .ld_structured;
        const d = &i.operands[0];
        const src = &i.operands[if (structured) 3 else 2];
        const pl = g.bufPlace(src) orelse {
            g.write(d, .{ u(0), u(0), u(0), u(0) }, false);
            return;
        };
        const at = g.bufAddr(pl, structured, &i.operands[1], if (structured) &i.operands[2] else null);
        var words: [4]?V = .{ null, null, null, null };
        var vals: [4]?Arg = .{ null, null, null, null };
        for (0..4) |c_| {
            const c: u2 = @intCast(c_);
            if (!masked(d, c)) continue;
            const w = src.swizzle[c];
            if (words[w] == null) words[w] = g.loadWord(pl, at, w);
            vals[c] = r(words[w].?);
        }
        g.write(d, vals, false);
    }

    /// store_raw and store_structured: the destination's components, x up,
    /// to consecutive words (past the end: dropped).
    fn storeBuf(g: *Gen, i: *const dxbc.Inst) void {
        const k = g.k;
        const structured = i.op == .store_structured;
        const d = &i.operands[0];
        const pl = g.bufPlace(d) orelse return;
        const at = g.bufAddr(pl, structured, &i.operands[1], if (structured) &i.operands[2] else null);
        const v = &i.operands[if (structured) 3 else 2];
        for (0..4) |c_| {
            const c: u2 = @intCast(c_);
            if (d.mask & (@as(u4, 1) << c) == 0) continue;
            const off = k.op2(.iadd, .u32, r(at), u(4 * @as(u32, c)));
            k.ifp(r(k.cmp(.u32, .lt, r(k.op2(.iadd, .u32, r(off), u(3))), pl.bytes)));
            k.store(.u32, pl.mem, r(k.op2(.iadd, .u32, pl.base, r(off))), g.bits(v, c));
            k.endif();
        }
    }

    /// A typed UAV's texture slot (its descriptor in the uniform words).
    fn uavSlot(g: *Gen, o: *const dxbc.Operand) ?texture.Slot {
        const n = o.index[0].imm;
        if (o.reg != .unordered_access_view or n >= MAX_UAVS or g.uav_buf[n] != .typed) {
            _ = g.fail("a typed UAV access of {s} {d}", .{ @tagName(o.reg), n });
            return null;
        }
        const m = g.lay.uav(g.lay.ctx, n) orelse return null;
        return .{ .b = m.b, .uni = g.uni, .word = m.word, .volume = g.uav_dim[n] == 5 };
    }

    /// A typed UAV's coordinates: x, y and a layer (or a 3D one's depth),
    /// by its dimension (a buffer and 1D: x; a 1D array's layer at y).
    fn uavCoords(g: *Gen, n: u32, a: *const dxbc.Operand) struct { x: Arg, y: Arg, layer: ?Arg } {
        const dim = g.uav_dim[n];
        const x = g.isrc(a, 0, .u32);
        return switch (dim) {
            1, 2 => .{ .x = x, .y = u(0), .layer = null },
            7 => .{ .x = x, .y = u(0), .layer = g.isrc(a, 1, .u32) },
            5, 8 => .{ .x = x, .y = g.isrc(a, 1, .u32), .layer = g.isrc(a, 2, .u32) },
            else => .{ .x = x, .y = g.isrc(a, 1, .u32), .layer = null },
        };
    }

    fn ldUav(g: *Gen, i: *const dxbc.Inst) void {
        const d = &i.operands[0];
        const res = &i.operands[2];
        const slot = g.uavSlot(res) orelse {
            g.writeTexel(d, res, .{ u(0), u(0), u(0), u(0) });
            return;
        };
        const n = res.index[0].imm;
        const cd = g.uavCoords(n, &i.operands[1]);
        g.writeTexel(d, res, texture.fetchArray(g.k, slot, cd.x, cd.y, cd.layer, g.uav_kind[n], .{ 0, 0 }, u(0)));
    }

    fn storeUav(g: *Gen, i: *const dxbc.Inst) void {
        const d = &i.operands[0];
        const slot = g.uavSlot(d) orelse return;
        const cd = g.uavCoords(d.index[0].imm, &i.operands[1]);
        const v = &i.operands[2];
        texture.store(g.k, slot, cd.x, cd.y, cd.layer, .{ g.bits(v, 0), g.bits(v, 1), g.bits(v, 2), g.bits(v, 3) });
    }

    /// bufinfo: a structured buffer's elements, a raw one's bytes, a typed
    /// buffer's elements (its texture's width), in every component.
    fn bufinfo(g: *Gen, i: *const dxbc.Inst) void {
        const k = g.k;
        const d = &i.operands[0];
        const res = &i.operands[1];
        const n = res.index[0].imm;
        const typed = (res.reg == .unordered_access_view and n < MAX_UAVS and g.uav_buf[n] == .typed) or
            (res.reg == .resource and n < g.res_buf.len and g.res_buf[n] == .none);
        var v: Arg = u(0);
        if (typed) {
            const slot = if (res.reg == .resource) g.slotOf(res, null) else g.uavSlot(res);
            if (slot) |sl| v = asU32(k, texture.size(k, sl, u(0))[0]);
        } else if (g.bufPlace(res)) |pl| {
            const structured = if (res.reg == .resource) g.res_buf[n] == .structured else g.uav_buf[n] == .structured;
            v = if (structured) r(g.udivmod(pl.bytes, pl.stride)[0]) else pl.bytes;
        }
        g.write(d, .{ v, v, v, v }, false);
    }

    /// atomic_* (no result) and imm_atomic_* (the old value to its first
    /// operand): on a raw or structured buffer (a UAV's, groupshared), or a
    /// typed UAV's 32-bit texel; past the end: nothing, the result 0.
    fn atomic(g: *Gen, i: *const dxbc.Inst) void {
        const k = g.k;
        const imm = @intFromEnum(i.op) >= @intFromEnum(dxbc.Op.imm_atomic_iadd);
        const ops = i.operands[0..i.n];
        const target = &ops[if (imm) 1 else 0];
        const addr = &ops[if (imm) 2 else 1];
        const val = &ops[if (imm) 3 else 2];
        const cmp_ = i.op == .atomic_cmp_store or i.op == .imm_atomic_cmp_exch;
        // (the place: its memory, a byte offset, whether inside)
        var mem: kir.Mem = undefined;
        var off: V = undefined;
        var inside: V = undefined;
        const n = target.index[0].imm;
        const typed = target.reg == .unordered_access_view and n < MAX_UAVS and g.uav_buf[n] == .typed;
        if (typed) {
            const slot = g.uavSlot(target) orelse return;
            const cd = g.uavCoords(n, addr);
            const pl = texture.texelPlace(k, slot, cd.x, cd.y, cd.layer);
            mem = kir.global(slot.b, 32);
            off = pl.addr;
            inside = pl.inside;
        } else {
            const pl = g.bufPlace(target) orelse return;
            const structured = if (target.reg == .thread_group_shared_memory) g.tgsm[n].structured else g.uav_buf[n] == .structured;
            const at = if (structured) k.op3(.imad, .u32, g.isrc(addr, 0, .u32), pl.stride, g.isrc(addr, 1, .u32)) else k.mov(.u32, g.isrc(addr, 0, .u32));
            mem = pl.mem;
            off = k.op2(.iadd, .u32, pl.base, r(at));
            inside = k.cmp(.u32, .lt, r(k.op2(.iadd, .u32, r(at), u(3))), pl.bytes);
        }
        const result = k.reg(.u32);
        k.set(result, .mov, u(0), no, no);
        k.ifp(r(inside));
        {
            const a = g.isrc(val, 0, .u32);
            const old: V = if (cmp_)
                // (compare: the operand before the value; store where equal)
                k.cas(.u32, mem, r(off), a, g.isrc(&ops[if (imm) 4 else 3], 0, .u32))
            else blk: {
                const kind: kir.Atom = switch (i.op) {
                    .atomic_iadd, .imm_atomic_iadd => .add,
                    .atomic_and, .imm_atomic_and => .@"and",
                    .atomic_or, .imm_atomic_or => .@"or",
                    .atomic_xor, .imm_atomic_xor => .xor,
                    .imm_atomic_exch => .xchg,
                    .atomic_imax, .imm_atomic_imax, .atomic_umax, .imm_atomic_umax => .max,
                    else => .min,
                };
                const signed = switch (i.op) {
                    .atomic_imax, .imm_atomic_imax, .atomic_imin, .imm_atomic_imin => true,
                    else => false,
                };
                break :blk if (signed) k.mov(.u32, r(k.atomic(.i32, kind, mem, r(off), r(k.mov(.i32, a))))) else k.atomic(.u32, kind, mem, r(off), a);
            };
            k.set(result, .mov, r(old), no, no);
        }
        k.endif();
        if (imm) {
            const d = &ops[0];
            g.write(d, .{ r(result), r(result), r(result), r(result) }, false);
        }
    }
};

const MAX_UAVS = 64;
const MAX_TGSM = 32;

/// A u#'s or t#'s kind as declared: none, a typed UAV, a raw or a
/// structured buffer.
const Buf = enum(u2) { none, typed, raw, structured };

/// Groupshared g#: its first byte in shared memory, its bytes, its stride
/// (a raw one's 4), and whether it was declared structured (its addresses
/// an element and an offset).
const Tgsm = struct { base: u32 = 0, bytes: u32 = 0, stride: u32 = 0, structured: bool = false };

fn asU32(k: *kir.Kernel, a: Arg) Arg {
    return if (a == .reg) r(k.mov(.u32, a)) else a;
}

fn asF32(k: *kir.Kernel, a: Arg) kir.V {
    return k.mov(.f32, a);
}

// ── A pipeline's shaders ───────────────────────────────────────────────────

/// A Direct3D pipeline's vertex and pixel shaders and their layouts (each
/// stage has its own constant buffer and texture slots), as the raster's
/// Shaders (ctx: this Pair, which must outlive the pipeline). A shader that
/// can't be generated draws nothing useful: its log says why (check it
/// once, at the pipeline's first build).
pub const Pair = struct {
    vs: []const u8,
    ps: []const u8,
    lay: Layout,
    /// the pixel shader's (null: `lay`, as the vertex shader's)
    ps_lay: ?Layout = null,
    log: *Log,

    pub fn shaders(p: *const Pair, attrs: u8, varyings: u8, textures: u8) raster.Shaders {
        return .{
            .ctx = p,
            .attrs = attrs,
            .varyings = varyings,
            .textures = textures,
            .flat = flatVaryings(p.ps, p.ps_lay orelse p.lay),
            .quads = needsQuads(p.ps),
            .frag_depth = writesDepth(p.ps),
            .vertex = vtx,
            .fragment = frag,
        };
    }

    fn vtx(ctx: ?*const anyopaque, k: *kir.Kernel, io: *raster.VertexIO) void {
        const p: *const Pair = @ptrCast(@alignCast(ctx.?));
        _ = vertex(p.vs, p.lay, k, io, p.log);
    }

    fn frag(ctx: ?*const anyopaque, k: *kir.Kernel, io: *raster.FragmentIO) void {
        const p: *const Pair = @ptrCast(@alignCast(ctx.?));
        _ = fragment(p.ps, p.ps_lay orelse p.lay, k, io, p.log);
    }
};

test {
    _ = @import("draw_test.sig");
    _ = @import("compute_test.sig");
}
