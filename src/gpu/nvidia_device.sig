//! @zpm/gpu nvidia_device — an NVIDIA GPU (zpm's nvidia.gpu.Device:
//! Galaxy's GSP-RM driver, or the emulated RTX) as a gpu.Device, running
//! kir_sm120's binaries.
//!
//! `over(adapter, vram, host, caps)` wraps the raw devices Galaxy's driver
//! already gives (nv_dev's VRAM device and its system-memory one), so the
//! driver needs no change. Each `run` is one pushbuffer, as lfm3_nv.sig and
//! Galaxy's gfx_gpu.sig make them: the compute class bound and its windows
//! set (push.computeSetup), the shader caches invalidated (the code, the
//! QMDs and their constant buffers the CPU wrote since the SMs last ran),
//! a timestamp, then each dispatch's QMD (QMD v05_00, qmd.build: the
//! binary's registers and shared bytes, the dispatch's grid, the kernel's
//! group as the block) launched from a slot of its own with constant
//! buffer 0 beside it (qmd.cbuf0: the bindings' 64-bit addresses, then the
//! parameter words, from 0x380), a dispatch after the first preceded by
//! WAIT_FOR_IDLE and INVALIDATE_SHADER_CACHES (each sees the one before's
//! writes), a timestamp, WAIT_FOR_IDLE. The driver's own semaphore release
//! after the pushbuffer is the fence.
//!
//! # Memory (discrete)
//!
//! - `.device`: VRAM (the main device). The CPU view the driver gives is
//!   kept (BAR1, write-combined: slow to read).
//! - `.host`: system memory the GPU maps (the host device; VRAM when there
//!   is none). What the CPU reads after a run goes here.
//! - `.upload`: VRAM written by the CPU through BAR1 (write-combined).
//! - `import`: none (the GPU does not map arbitrary CPU memory here).
//! - `toDevice`/`fromDevice`: the owning raw device's, which make CPU writes
//!   visible to the GPU and GPU writes to the CPU (on the emulated RTX they
//!   copy between its two views, so a missing call gives wrong results in
//!   tests too).
//!
//! `Emu` is the same adapter over nvidia.device.EmuDevice: the pushbuffer,
//! the QMDs and the code decoded and run by sm120_emu, its hazard checks at
//! NAK's level (strict).
//!
//! # Turing (sm_75)
//!
//! The caps' target says which generation the adapter drives: `rtx5070`
//! (sm_120) or `tu102` (sm_75: the RTX 2080 Ti). For sm_75 the run is the
//! same pushbuffer with TURING_COMPUTE_A's methods (push.Push.sm) and each
//! QMD is version 02_02 (qmd.buildFor); constant buffer 0 keeps this
//! layout. An indirect dispatch's patch kernel is the same KIR compiled
//! for sm_75, writing a version 02_02 QMD's words (indirectPatchKernel75).
//! The 3D engine (withGraphics) is TURING_A there: gl3d's Turing stream
//! (Draw.sm), the stage programs compiled for sm_75. `Emu.setSm` makes the
//! emulated card a Turing one (its 3D engine too). Nothing sm_75 has run
//! on a card.
//!
//! Allocation-free: the adapter's state is the caller's (Adapter, Emu).

const std = @import("std");
const gpu = @import("device.sig");
/// The backend whose binaries the adapter runs.
pub const kir_sm120 = @import("kir_sm120.sig");
const nvidia = @import("nvidia");
const nv = nvidia.device;
const qmd = nvidia.qmd;
const push = nvidia.push;
const emu = nvidia.sm120_emu;
const gl3d = nvidia.gl3d;
const sph = nvidia.sph;

/// Buffers an adapter tracks (allocated and not freed).
pub const MAX_BUFFERS = 512;
/// Dispatches one run takes (LFM3-Audio's decode step is ~280: one run, not
/// two with a wait between).
pub const DEFAULT_DISPATCHES = 512;
pub const MAX_DISPATCHES = 2048;
/// A dispatch's slot: its QMD at 0 (256-aligned), constant buffer 0 at
/// 0x200 (64-aligned), room for the biggest (qmd.CBUF0_MAX_BYTES: GL's
/// kernels have more parameters than 1 KiB holds; a launch's QMD gives its
/// own size, so only that much is written).
pub const SLOT_BYTES = CBUF_AT + qmd.CBUF0_MAX_BYTES;
const CBUF_AT = 0x200;
/// A launch slot in a run that copies them (keepNear): constant buffer 0
/// as small as a kernel with a few dozen parameters needs.
const NEAR_SLOT_BYTES = 0x600;
/// Pushbuffer dwords: the set-up, then a dispatch's wait, invalidation and
/// launch, then the end.
const SETUP_DWORDS = 64;
const DWORDS_PER_DISPATCH = 8;
/// Graphics dispatches a run takes (Caps.max_graphics), and the dwords
/// each takes (the 3D engine's whole state, the draw, the waits). As many
/// as the engine's batch holds (gfxapi's MAX_OPS): each run starts and ends
/// waiting for idle, and at 64 Unigine Superposition's 490 shadow draws a
/// frame were eight runs, the GPU drained between each (a run's pushbuffer
/// is then 1.2 MiB of host memory, a set's).
pub const MAX_GRAPHICS = 256;
const DWORDS_PER_GRAPHICS = gl3d.MAX_DWORDS + 16;
const PB_DWORDS = SETUP_DWORDS + DWORDS_PER_DISPATCH * MAX_DISPATCHES + DWORDS_PER_GRAPHICS * MAX_GRAPHICS;
/// Zeros after a program (the SMs' prefetch reads past its end; the
/// emulated RTX reads to its first all-zero instruction).
const CODE_GAP = 256;
/// Mapped bytes after the last program of a buffer: the instruction cache
/// fetches ahead by up to 2 KiB (NVIDIA's word to NVK), and a fetch from an
/// unmapped page is a page fault that loses the device.
const CODE_TAIL = 2048;
/// Programs' code shares heaps (each one buffer of the
/// device's), up to CODE_HEAPS: a program a buffer of its own took a
/// render-node buffer (2 MiB on the RTX) for a few KiB, and a Direct3D
/// game's hundreds of programs filled the process's table (Unigine
/// Superposition's). A program larger than CODE_HEAP_BYTES / 4 is a buffer
/// of its own still. Code at an address used before is safe: each run
/// invalidates the shader caches first. (The tables stay small: the
/// Adapter's default value is a constant in every program that embeds it,
/// and 128 KiB of it broke the compiler's debug info.)
const CODE_HEAP_BYTES: u64 = 16 << 20;
/// The first heap's bytes, each next one twice the last's up to
/// CODE_HEAP_BYTES: a program with few shaders takes one 2 MiB unit, not
/// 16 MiB (an emulated device's memory ran out).
const CODE_HEAP_FIRST: u64 = 2 << 20;

fn codeHeapBytes(i: usize) u64 {
    return @min(CODE_HEAP_FIRST << @intCast(@min(i, 8)), CODE_HEAP_BYTES);
}
const CODE_HEAPS = 8;
const CODE_SPANS = 512;
const CODE_ALIGN: u64 = 256;

const CodeHeap = struct {
    buf: gpu.Buffer = .{},
    /// the programs' places: offset and size, by offset
    spans: [CODE_SPANS][2]u32 = undefined,
    n: u32 = 0,

    /// Room for `bytes` (first fit), its offset.
    fn take(h: *CodeHeap, bytes: u64) ?u64 {
        if (h.n == CODE_SPANS) return null;
        const size = std.mem.alignForward(u64, bytes, CODE_ALIGN);
        var at: u64 = 0;
        var i: u32 = 0;
        while (i <= h.n) : (i += 1) {
            const end: u64 = if (i < h.n) h.spans[i][0] else h.buf.bytes -| CODE_TAIL;
            if (at <= end and end - at >= size) {
                std.mem.copyBackwards([2]u32, h.spans[i + 1 .. h.n + 1], h.spans[i..h.n]);
                h.spans[i] = .{ @intCast(at), @intCast(size) };
                h.n += 1;
                return at;
            }
            if (i < h.n) at = @as(u64, h.spans[i][0]) + h.spans[i][1];
        }
        return null;
    }

    /// The program at `off` gone; false: none is there.
    fn give(h: *CodeHeap, off: u64) bool {
        for (h.spans[0..h.n], 0..) |sp, i| {
            if (sp[0] != off) continue;
            std.mem.copyForwards([2]u32, h.spans[i .. h.n - 1], h.spans[i + 1 .. h.n]);
            h.n -= 1;
            return true;
        }
        return false;
    }
};
/// clcec0.h's WAIT_FOR_IDLE.
const WAIT_FOR_IDLE: u32 = 0x0110;
/// Run slots in flight: a run reuses a set only after its fence.
const SETS = 4;

/// The RTX 5070 Laptop's (GB206) caps, `vram` bytes of VRAM.
pub fn rtx5070(vram: u64) gpu.Caps {
    return .{
        .vendor = .nvidia,
        .target = .sm_120,
        .name = "RTX 5070 Laptop (GB206, sm_120)",
        .memory = .discrete,
        .coherent = false,
        .device_bytes = vram,
        .subgroup = 32,
        .max_group = 1024,
        // (the SM's largest split less the reserved 1 KiB)
        .shared_bytes = qmd.MAX_SHARED - qmd.RESERVED_SHARED,
        .fused_fma = true,
        .mad = .fused,
        .denormals = .preserve,
        .dot4 = true,
        .mma = true,
        .import = false,
        .timestamp_hz = push.TIMESTAMP_HZ,
        // (a dispatch's stamp is its QMD's four-word release)
        .stamps = true,
        // (a patch kernel writes the counts into the dispatch's QMD)
        .indirect = true,
        .max_run = DEFAULT_DISPATCHES,
    };
}

/// The RTX 2080 Ti's (TU102, Turing) caps, `vram` bytes of VRAM: compute
/// kernels compiled for sm_75, stamps and indirect dispatches as on the
/// RTX 5070; graphics with withGraphics (TURING_A). Proven on the emulated
/// card only.
pub fn tu102(vram: u64) gpu.Caps {
    var c = rtx5070(vram);
    c.target = .sm_75;
    c.name = "RTX 2080 Ti (TU102, sm_75)";
    // (a Turing SM's largest split, 64 KiB, none of it reserved)
    c.shared_bytes = qmd.maxKernelShared(.sm_75);
    return c;
}

/// A shader model's caps: `tu102` for sm_75, `rtx5070` for sm_120.
pub fn capsFor(sm: push.Sm, vram: u64) gpu.Caps {
    return if (sm == .sm_75) tu102(vram) else rtx5070(vram);
}

/// The shader model a caps' target is (sm_120 for any but sm_75).
pub fn smOf(t: gpu.Target) push.Sm {
    return if (t == .sm_75) .sm_75 else .sm_120;
}

/// The same with the 3D engine offered (Caps.graphics: a channel with the
/// generation's 3D object on it, BLACKWELL_B or Turing's TURING_A).
pub fn withGraphics(c: gpu.Caps) gpu.Caps {
    if (c.target != .sm_120 and c.target != .sm_75) return c;
    var x = c;
    x.graphics = true;
    x.max_graphics = MAX_GRAPHICS;
    x.tex = true;
    return x;
}

const Slot = struct {
    raw: nv.Buffer = .{},
    /// From the host device (else VRAM).
    on_host: bool = false,
    /// From the GPU-only device (VRAM no CPU reaches: Adapter.gpu_only).
    gpu_only: bool = false,
    used: bool = false,
    /// Its reuses: a buffer's handle carries the generation it was made
    /// in (bits 16..31), so a handle kept past its free (a double free)
    /// names no buffer made in the slot since.
    gen: u16 = 0,
};

/// Slot i's buffer's handle: its index + 1, the slot's generation above.
fn handleAt(a: *const Adapter, i: usize) u32 {
    return @as(u32, @intCast(i + 1)) | (@as(u32, a.bufs[i].gen) << 16);
}

const Set = struct {
    slots: nv.Buffer = .{},
    pb: nv.Buffer = .{},
    /// Two timestamp reports (four words each).
    stamps: nv.Buffer = .{},
    /// Profiling: each dispatch's QMD release (four words: its index, then
    /// its completion timestamp), MAX_DISPATCHES of them.
    ends: nv.Buffer = .{},
    profiled: bool = false,
    fence: ?nv.Fence = null,
    dispatches: u32 = 0,
    /// This run's launch slots are copied to and read from Adapter.near.
    near: bool = false,
    /// Its last run's GPU time not yet in Adapter.gpu_ns.
    uncounted: bool = false,
};

/// What the 3D engine's draws since its last wait for idle write (their
/// colour, depth and stencil targets: a target's rows, block linear to its
/// whole blocks) and read (their bindings: textures, buffers). A later
/// draw that reads what they write, or writes what they read (a texture
/// drawn into after a draw sampled it), waits for them.
const Drawn = struct {
    const MAX = 32;
    writes: [MAX][2]u64 = undefined,
    nw: usize = 0,
    reads: [MAX][2]u64 = undefined,
    nr: usize = 0,
    /// more ranges than room: the next draw waits
    full: bool = false,

    /// [lo, hi) into `set`, merged with a range it meets or nearly meets
    /// (a draw's uniforms follow the one before's in the engine's ring).
    fn note(dn: *Drawn, set: *[MAX][2]u64, n: *usize, lo: u64, hi: u64) void {
        const GAP = 4096;
        for (set[0..n.*]) |*x| {
            if (lo <= x[1] + GAP and x[0] <= hi + GAP) {
                x[0] = @min(x[0], lo);
                x[1] = @max(x[1], hi);
                return;
            }
        }
        if (n.* == MAX) {
            dn.full = true;
            return;
        }
        set[n.*] = .{ lo, hi };
        n.* += 1;
    }

    fn meets(set: []const [2]u64, lo: u64, hi: u64) bool {
        for (set) |x| if (lo < x[1] and x[0] < hi) return true;
        return false;
    }

    /// Draw g's targets' memory: colour (and the others), depth, stencil.
    fn targets(g: *const gpu.Graphics, out: *[10][2]u64) []const [2]u64 {
        // (block linear: rows to a whole block of GOBs, 8 rows a GOB, 2^n
        // GOBs a block)
        const rows: u64 = if (g.gobs_log2) |b| std.mem.alignForward(u64, g.height, @as(u64, 8) << b) else g.height;
        var n: usize = 0;
        out[n] = .{ g.va, g.va + @as(u64, g.stride) * rows };
        n += 1;
        for (g.more) |m| if (m) |c| {
            out[n] = .{ c.va, c.va + @as(u64, c.stride) * rows };
            n += 1;
        };
        if (g.depth) |z| {
            const zrows: u64 = std.mem.alignForward(u64, z.height, @as(u64, 8) << z.gobs_log2);
            out[n] = .{ z.va, z.va + std.mem.alignForward(u64, @as(u64, z.width) * 4, 64) * zrows };
            n += 1;
            if (z.stencil_va) |sv| {
                out[n] = .{ sv, sv + std.mem.alignForward(u64, z.width, 64) * zrows };
                n += 1;
            }
        }
        return out[0..n];
    }

    /// Whether draw d (g its state) must wait for the draws noted.
    fn hazard(dn: *const Drawn, d: gpu.Dispatch, g: *const gpu.Graphics) bool {
        if (dn.full) return true;
        for (d.buffers) |b| {
            if (meets(dn.writes[0..dn.nw], b.gpu, b.gpu +| @max(b.bytes, 1))) return true;
        }
        var t: [10][2]u64 = undefined;
        for (targets(g, &t)) |x| {
            if (meets(dn.reads[0..dn.nr], x[0], x[1])) return true;
        }
        return false;
    }

    fn add(dn: *Drawn, d: gpu.Dispatch, g: *const gpu.Graphics) void {
        var t: [10][2]u64 = undefined;
        for (targets(g, &t)) |x| dn.note(&dn.writes, &dn.nw, x[0], x[1]);
        for (d.buffers) |b| {
            if (b.gpu == 0) continue;
            dn.note(&dn.reads, &dn.nr, b.gpu, b.gpu +| @max(b.bytes, 1));
        }
    }
};

/// A graphics dispatch whose programs store to memory (a storage buffer,
/// a query's word): it waits for the draws before it, and they for it.
fn writesMemory(d: gpu.Dispatch, g: *const gpu.Graphics) bool {
    return d.prog.bin.writes != 0 or g.vertex.bin.writes != 0;
}

pub const Adapter = struct {
    vram: nv.Device = undefined,
    host: ?nv.Device = null,
    /// VRAM with no CPU view, for gpu.Kind.device (cpu empty); null: such
    /// buffers come from `vram`.
    gpu_only: ?nv.Device = null,
    caps: gpu.Caps = undefined,
    bufs: [MAX_BUFFERS]Slot = [_]Slot{.{}} ** MAX_BUFFERS,
    /// programs' code (load, unload)
    code_heaps: [CODE_HEAPS]CodeHeap = [_]CodeHeap{.{}} ** CODE_HEAPS,
    /// Frees (and lookups) of a handle whose buffer had gone: refused.
    stale_frees: u32 = 0,
    sets: [SETS]Set = [_]Set{.{}} ** SETS,
    next_set: usize = 0,
    last_set: ?usize = null,
    timer_push: nv.Buffer = .{},
    timer_value: nv.Buffer = .{},
    timer_fence: ?nv.Fence = null,
    /// Runs submitted, and the ones whose dispatches failed on the GPU.
    runs: u64 = 0,
    /// The waits for idle the last run took between its dispatches.
    barriers: u32 = 0,
    /// Every run's waits for idle, added up (a trace's: draws that waited
    /// for each other or for a kernel between them).
    barriers_all: u64 = 0,
    /// Each dispatch's end timed (Device.profile).
    profiling: bool = false,
    indirect_progs: ?IndirectProgs = null,
    /// A page of zeros for the 3D engine (made at the first graphics
    /// dispatch).
    zero: nv.Buffer = .{},
    /// Graphics dispatches run.
    draws: u64 = 0,
    /// Code and launch slots in the GPU's own memory (keepNear), where
    /// `vram` is system memory: a kernel whose code left the instruction
    /// cache otherwise fetches it over PCIe, a few lines at a time.
    near: ?Near = null,
    near_on: bool = true,
    /// Every graphics dispatch waits for the one before it to be done
    /// (as before draws overlapped: to compare).
    serial_draws: bool = false,
    /// Every dispatch waits for the ones before it (a diagnosis: a fault
    /// that goes away so is a barrier Hazards missed).
    barrier_all: bool = false,
    /// Registers added to each dispatch's count in its QMD (a diagnosis:
    /// a fault that goes away so is a kernel using more than it says).
    pad_regs: u8 = 0,
    /// Why the last graphics dispatch was refused (gl3d.whyNot:
    /// the 3D engine would lose the channel to it), or null.
    refused: ?[]const u8 = null,
    lost: u64 = 0,
    last_error: ?anyerror = null,
    /// Device.busy: the GPU's time on the runs done (each run's stamps,
    /// counted when its set is next used), and the runs that waited for
    /// their set (all SETS in flight: the GPU behind).
    gpu_ns: u64 = 0,
    blocked: u64 = 0,

    const Near = struct { code: nv.Buffer, slots: nv.Buffer, copy: gpu.Program };
    /// Shorter runs fetch their slots where the CPU wrote them.
    const near_min_dispatches = 16;

    /// Copy the programs' code into `gpu_only` memory and run them from
    /// there, and copy each longer run's launch slots there first. `copy`
    /// is a loaded 16-byte copy kernel: bindings from and to, params the
    /// 16-byte words and both byte offsets, 64 threads a group. The
    /// programs stay loaded and at their addresses until release. False,
    /// and nothing changed, where there is no such memory.
    pub fn keepNear(a: *Adapter, programs: []?gpu.Program, copy: *const gpu.Program) gpu.Error!bool {
        const own = a.gpu_only orelse return false;
        if (a.near != null or copy.bin.bindings != 2 or copy.bin.param_words != 3) return false;
        var total: u64 = 0;
        for (programs) |p| {
            if (p) |x| total += std.mem.alignForward(u64, x.bin.code.len + CODE_GAP, 256);
        }
        if (total == 0) return false;
        const code = own.alloc(@intCast(total + CODE_TAIL)) catch return false;
        errdefer own.free(code);
        if (code.va & 0xff != 0) return error.Unsupported;
        const slots = own.alloc(NEAR_SLOT_BYTES * a.caps.max_run) catch {
            own.free(code);
            return false;
        };
        errdefer own.free(slots);
        const far = copy.*;
        const d = a.device();
        var at: u64 = 0;
        for (programs) |*p| {
            const x = if (p.*) |*y| y else continue;
            const bytes = x.bin.code.len + CODE_GAP;
            const words: u32 = @intCast(bytes / 16);
            const from = x.code;
            const to = gpu.external(code.va + at, bytes, &.{});
            const ds = [_]gpu.Dispatch{.{ .prog = &far, .groups = .{ (words + 63) / 64, 1, 1 }, .buffers = &.{ from, to }, .params = &.{ words, 0, 0 } }};
            try d.runWait(&ds, std.math.maxInt(u64));
            at += std.mem.alignForward(u64, bytes, 256);
        }
        at = 0;
        for (programs) |*p| if (p.*) |*x| {
            x.near = code.va + at;
            at += std.mem.alignForward(u64, x.bin.code.len + CODE_GAP, 256);
        };
        a.near = .{ .code = code, .slots = slots, .copy = far };
        return true;
    }

    /// Where this run's launch slots are read from.
    fn slotBase(a: *const Adapter, s: *const Set) u64 {
        return if (s.near) a.near.?.slots.va else s.slots.va;
    }

    fn codeVa(a: *const Adapter, p: *const gpu.Program) u64 {
        return if (a.near != null and a.near_on and p.near != 0) p.near else p.code.gpu;
    }

    pub fn device(a: *Adapter) gpu.Device {
        return .{ .ctx = a, .vtable = &vtable, .caps = a.caps };
    }

    /// The shader model the adapter drives (its caps' target).
    fn sm(a: *const Adapter) push.Sm {
        return smOf(a.caps.target);
    }

    /// The raw device's handle of `b`, one of this adapter's buffers: what
    /// the driver under it (gfxapi's node: Galaxy's render node) knows it
    /// by, which a dma-buf export names. A gpu.Buffer's own handle is the
    /// adapter's slot, not that. Null for a buffer not this adapter's.
    pub fn rawHandle(a: *Adapter, b: gpu.Buffer) ?u32 {
        const s = a.slotOf(b) orelse return null;
        if (s.raw.cpu.ptr != b.cpu.ptr) return null;
        return s.raw.handle;
    }

    /// Track an imported buffer from the same host device as an allocation.
    /// On failure the caller still owns the raw reference.
    pub fn adoptHost(a: *Adapter, raw: nv.Buffer) ?gpu.Buffer {
        if (a.host == null or raw.cpu.len == 0) return null;
        for (&a.bufs, 0..) |*slot, i| {
            if (slot.used) continue;
            slot.* = .{ .raw = raw, .on_host = true, .used = true, .gen = slot.gen };
            return .{ .gpu = raw.va, .cpu = raw.cpu, .bytes = raw.cpu.len, .handle = handleAt(a, i), .kind = .host };
        }
        return null;
    }

    /// Every buffer the adapter took given back (its run sets, its page of
    /// zeros, its prebuilt programs, the buffers still allocated through
    /// it), nothing waited for: for an adapter whose channel is gone (GSP-RM
    /// recovered it), before another adapter over a fresh channel. The
    /// adapter is empty after (`.{}`).
    pub fn release(a: *Adapter) void {
        const host = a.rawOf(true);
        if (a.near) |n| {
            a.gpu_only.?.free(n.code);
            a.gpu_only.?.free(n.slots);
        }
        for (&a.sets) |*s| {
            if (s.slots.cpu.len != 0) a.vram.free(s.slots);
            for ([_]nv.Buffer{ s.pb, s.stamps, s.ends }) |b| if (b.cpu.len != 0) host.free(b);
        }
        for ([_]nv.Buffer{ a.timer_push, a.timer_value }) |b| if (b.cpu.len != 0) host.free(b);
        if (a.zero.cpu.len != 0) a.vram.free(a.zero);
        // (the programs' code, the indirect patch's too, are slots here)
        for (&a.bufs) |*s| if (s.used) a.rawOf(s.on_host).free(s.raw);
        a.* = .{};
    }

    const vtable = gpu.Device.VTable{
        .alloc = alloc,
        .free = free,
        .import = import_,
        .toDevice = toDevice,
        .fromDevice = fromDevice,
        .load = load,
        .unload = unload,
        .run = run,
        .wait = wait,
        .done = done,
        .lastRunNs = lastRunNs,
        .profile = profile,
        .dispatchNs = dispatchNs,
        .timestampNs = timestampNs,
        .busy = busy,
    };

    fn self(ctx: *anyopaque) *Adapter {
        return @ptrCast(@alignCast(ctx));
    }

    fn rawOf(a: *Adapter, on_host: bool) nv.Device {
        return if (on_host) (a.host orelse a.vram) else a.vram;
    }

    fn alloc(ctx: *anyopaque, bytes: u64, kind: gpu.Kind) ?gpu.Buffer {
        const a = self(ctx);
        if (bytes == 0 or bytes > std.math.maxInt(usize)) return null;
        const on_host = kind == .host and a.host != null;
        for (&a.bufs, 0..) |*s, i| {
            if (s.used) continue;
            // (.device: VRAM with no CPU view where there is such a device:
            // the type says cpu may be empty)
            if (kind == .device) if (a.gpu_only) |go| {
                if (go.alloc(@intCast(bytes))) |raw| {
                    s.* = .{ .raw = raw, .gpu_only = true, .used = true, .gen = s.gen };
                    return .{ .gpu = raw.va, .cpu = raw.cpu, .bytes = bytes, .handle = handleAt(a, i), .kind = kind };
                } else |_| {}
            };
            const raw = a.rawOf(on_host).alloc(@intCast(bytes)) catch return null;
            s.* = .{ .raw = raw, .on_host = on_host, .used = true, .gen = s.gen };
            return .{ .gpu = raw.va, .cpu = raw.cpu, .bytes = bytes, .handle = handleAt(a, i), .kind = kind };
        }
        return null;
    }

    /// The raw device slot `s`'s buffer came from.
    fn rawFor(a: *Adapter, s: *const Slot) nv.Device {
        return if (s.gpu_only) a.gpu_only.? else a.rawOf(s.on_host);
    }

    /// The slot buffer `b` is in, if it is still that buffer's: a handle
    /// from before the slot's last free names nothing (its double free is
    /// counted in stale_frees and does nothing). Legion 1110x: Firefox's
    /// channel read memory just unmapped and mapped again; a buffer freed
    /// twice through a reused slot frees whatever took the slot.
    fn slotOf(a: *Adapter, b: gpu.Buffer) ?*Slot {
        const idx = b.handle & 0xffff;
        if (idx == 0 or idx > MAX_BUFFERS) return null;
        const s = &a.bufs[idx - 1];
        if (s.gen != @as(u16, @truncate(b.handle >> 16))) {
            a.stale_frees +%= 1;
            return null;
        }
        return if (s.used) s else null;
    }

    fn free(ctx: *anyopaque, b: gpu.Buffer) void {
        const a = self(ctx);
        const s = a.slotOf(b) orelse return;
        a.rawFor(s).free(s.raw);
        s.* = .{ .gen = s.gen +% 1 };
    }

    fn import_(ctx: *anyopaque, cpu: []u8) ?gpu.Buffer {
        _ = ctx;
        _ = cpu;
        return null;
    }

    fn toDevice(ctx: *anyopaque, b: gpu.Buffer, off: u64, len: u64) void {
        const a = self(ctx);
        const s = a.slotOf(b) orelse return;
        a.rawFor(s).toDevice(s.raw, @intCast(off), @intCast(len));
    }

    fn fromDevice(ctx: *anyopaque, b: gpu.Buffer, off: u64, len: u64) void {
        const a = self(ctx);
        const s = a.slotOf(b) orelse return;
        a.rawFor(s).fromDevice(s.raw, @intCast(off), @intCast(len));
    }

    /// Why the last program load was refused as BadProgram (said with the
    /// error by the engine).
    pub var bad_why: []const u8 = "";

    fn bad(why: []const u8) gpu.Error {
        bad_why = why;
        return error.BadProgram;
    }

    fn load(ctx: *anyopaque, bin: *const gpu.Binary) gpu.Error!gpu.Program {
        const a = self(ctx);
        // (the card's own generation's code only: sm_120 words are not
        // sm_75's)
        if (bin.target != a.caps.target or kir_sm120.genOf(bin.target) == null) return bad("code for another GPU generation");
        if (bin.code.len == 0 or bin.code.len % 16 != 0) return bad("no code, or code not in whole instructions");
        if (bin.regs == 0 or bin.regs > 255) return bad("its registers 0 or past 255");
        if (bin.extra[kir_sm120.EXTRA_STACK] != 0) return error.Unsupported;
        if (8 * @as(u32, bin.bindings) + 4 * @as(u32, bin.param_words) > qmd.MAX_BIG_PARAMS) return bad("its bindings and parameters past the launch's constant buffer");
        const bytes = bin.code.len + CODE_GAP;
        const code = a.codeAlloc(bytes) orelse alloc(ctx, bytes + CODE_TAIL, .upload) orelse return error.OutOfMemory;
        @memcpy(code.cpu[0..bin.code.len], bin.code);
        @memset(code.cpu[bin.code.len..][0..CODE_GAP], 0);
        a.codeToDevice(code);
        if (code.gpu & 0xff != 0) {
            a.codeFree(ctx, code);
            return bad("its code not on 256 bytes");
        }
        // (its code the copy loaded, as amd_device's and emu_device's: the
        // caller's bytes may be a compiler buffer it reuses, as
        // Engine.loadStages's for the vertex stage after the pixel one)
        var b = bin.*;
        b.code = code.cpu[0..bin.code.len];
        return .{ .bin = b, .code = code };
    }

    fn unload(ctx: *anyopaque, p: *const gpu.Program) void {
        self(ctx).codeFree(ctx, p.code);
    }

    /// A program's place in a code heap (made at its first use), or null:
    /// the program is large, or the heaps are full.
    fn codeAlloc(a: *Adapter, bytes: u64) ?gpu.Buffer {
        if (bytes > CODE_HEAP_BYTES / 4) return null;
        for (&a.code_heaps, 0..) |*h, hi| {
            if (h.buf.bytes == 0) {
                const size = codeHeapBytes(hi);
                const b = alloc(a, size, .upload) orelse return null;
                if (b.gpu & 0xff != 0 or b.cpu.len < size) {
                    free(a, b);
                    return null;
                }
                h.* = .{ .buf = b };
            }
            const at = h.take(bytes) orelse continue;
            return .{ .gpu = h.buf.gpu + at, .cpu = h.buf.cpu[@intCast(at)..][0..@intCast(bytes)], .bytes = bytes, .handle = h.buf.handle, .kind = h.buf.kind };
        }
        return null;
    }

    /// The heap a program's code is in, if it is in one, and its offset.
    fn codeHeapOf(a: *Adapter, b: gpu.Buffer) ?struct { h: *CodeHeap, off: u64 } {
        for (&a.code_heaps) |*h| {
            if (h.buf.bytes == 0 or h.buf.handle != b.handle) continue;
            if (b.gpu < h.buf.gpu or b.gpu >= h.buf.gpu + h.buf.bytes) continue;
            return .{ .h = h, .off = b.gpu - h.buf.gpu };
        }
        return null;
    }

    fn codeToDevice(a: *Adapter, b: gpu.Buffer) void {
        if (a.codeHeapOf(b)) |at| return toDevice(a, at.h.buf, at.off, b.bytes);
        toDevice(a, b, 0, b.bytes);
    }

    fn codeFree(a: *Adapter, ctx: *anyopaque, b: gpu.Buffer) void {
        if (a.codeHeapOf(b)) |at| {
            _ = at.h.give(at.off);
            return;
        }
        free(ctx, b);
    }

    fn setUp(a: *Adapter, s: *Set) gpu.Error!void {
        if (s.pb.cpu.len != 0) return;
        const host = a.rawOf(true);
        const slots = a.vram.alloc(SLOT_BYTES * a.caps.max_run) catch return error.OutOfMemory;
        errdefer a.vram.free(slots);
        // Fetch the command stream from coherent system memory, like the
        // kernel's channel. QMDs and shader data can still live in VRAM.
        const pb = host.alloc(PB_DWORDS * 4) catch return error.OutOfMemory;
        errdefer host.free(pb);
        const stamps = host.alloc(64) catch return error.OutOfMemory;
        s.* = .{ .slots = slots, .pb = pb, .stamps = stamps };
    }

    fn run(ctx: *anyopaque, ds: []const gpu.Dispatch) gpu.Error!gpu.Fence {
        const a = self(ctx);
        if (ds.len == 0 or ds.len > a.caps.max_run) return error.Unsupported;
        const si = a.next_set;
        const s = &a.sets[si];
        // (a set still in flight is waited for first)
        if (s.fence) |f| {
            a.vram.wait(f, 0) catch {
                a.blocked += 1;
                a.vram.wait(f, std.math.maxInt(u64)) catch {};
            };
            s.fence = null;
        }
        if (s.uncounted) {
            a.gpu_ns += a.setNs(s);
            s.uncounted = false;
        }
        try a.setUp(s);
        if (a.profiling and s.ends.cpu.len == 0) s.ends = a.rawOf(true).alloc(16 * a.caps.max_run) catch return error.OutOfMemory;
        s.profiled = a.profiling;
        var p = push.Push{ .buf = s.pb.words(), .sm = a.sm() };
        p.computeSetup(.{});
        p.invalidateShaderCaches();
        p.reportTimestamp(s.stamps.va, 1);
        var hz = gpu.Hazards{};
        a.barriers = 0;
        var slots_used: usize = ds.len;
        var small = true;
        for (ds) |d| {
            slots_used += @intFromBool(d.indirect != null);
            small = small and d.graphics == null and CBUF_AT + @as(u64, qmd.cbuf0Bytes(8 * d.buffers.len + 4 * @as(usize, d.prog.bin.param_words))) <= NEAR_SLOT_BYTES;
        }
        s.near = a.near != null and a.near_on and small and ds.len >= near_min_dispatches and slots_used < a.caps.max_run;
        if (s.near) {
            // (the channel runs in order: the run before is done with the
            // copy once the engine is idle)
            const last = a.caps.max_run - 1; // of the whole-size slots
            const bytes = slots_used * NEAR_SLOT_BYTES;
            const words: u32 = @intCast(bytes / 16);
            const pair = [_]gpu.Buffer{ gpu.external(s.slots.va, bytes, &.{}), gpu.external(a.near.?.slots.va, bytes, &.{}) };
            s.near = false;
            try a.buildSlot(s, last, .{ .prog = &a.near.?.copy, .groups = .{ (words + 63) / 64, 1, 1 }, .buffers = &pair, .params = &.{ words, 0, 0 } }, null);
            s.near = true;
            a.vram.toDevice(s.slots, last * SLOT_BYTES, SLOT_BYTES);
            p.method(push.SUBCH_COMPUTE, WAIT_FOR_IDLE, &.{0});
            p.launch(s.slots.va + last * SLOT_BYTES);
            p.method(push.SUBCH_COMPUTE, WAIT_FOR_IDLE, &.{0});
            p.invalidateShaderCaches();
        }
        const base = a.slotBase(s);
        const stride: usize = if (s.near) NEAR_SLOT_BYTES else SLOT_BYTES;
        // (the patch kernels' QMDs, in the slots after the dispatches')
        var extra: usize = 0;
        var graphics: u32 = 0;
        // The 3D engine's draws since its last wait for idle (`drawn`:
        // what they write), when the dispatch before was one of them.
        var drawn = Drawn{};
        var after_draw = false;
        for (ds, 0..) |d0, i| {
            var d = d0;
            if (d.graphics) |g| {
                // (the 3D engine draws in the dispatch's place: what came
                // before it done first, and done itself before what comes
                // after: WAIT_FOR_IDLE on either side. Between two draws
                // the engine keeps their order itself (its blending and
                // depth tests are in order): a draw waits for the ones
                // before only when it reads what they write (a texture
                // drawn into), or writes memory beside its targets.
                // tools/drawbench: 200 small textured draws a frame took
                // the GPU 15 ms one at a time, each its warps alone.)
                if (!a.caps.graphics) return error.Unsupported;
                graphics += 1;
                if (graphics > MAX_GRAPHICS) return error.Unsupported;
                const draw = a.drawOf(s, i, d, g);
                // (a draw the engine would refuse is never sent: a class
                // error loses the whole channel, Xid 69)
                if (gl3d.whyNot(&draw)) |why| {
                    a.refused = why;
                    return error.Unsupported;
                }
                try a.graphicsSlot(s, i, d, g);
                if (!after_draw) {
                    p.method(push.SUBCH_COMPUTE, WAIT_FOR_IDLE, &.{0});
                    a.barriers += 1;
                } else if (a.serial_draws or drawn.hazard(d, g) or writesMemory(d, g)) {
                    p.method(gl3dSubch(), WAIT_FOR_IDLE, &.{0});
                    p.invalidateShaderCaches();
                    // (a texture the draws before drew into, sampled by
                    // this one through the texture unit: its cache too)
                    if (g.tex != null) p.method(gl3dSubch(), gl3d.INVALIDATE_TEXTURE_DATA_CACHE_NO_WFI, &.{0});
                    a.barriers += 1;
                    drawn = .{};
                }
                // (the 3D engine's whole state at the run's first draw; a
                // later one's own state alone, but each whole with serial_draws)
                if (graphics == 1 or a.serial_draws) gl3d.emit(&p, &draw) else gl3d.emitNext(&p, &draw);
                // (a profiled run: each draw's end stamped in the pipeline,
                // the draws after it going on, so the differences are what
                // each adds to the run as it runs unprofiled. Turing's: the
                // draw alone, done, stamped as a dispatch is; the next on
                // an idle engine. Waiting at each draw made cheap draws look
                // many times their cost: the engine filled and drained for
                // each)
                if (s.profiled and a.sm() == .sm_75) {
                    p.method(gl3dSubch(), WAIT_FOR_IDLE, &.{0});
                    p.reportTimestamp(s.ends.va + i * 16, @intCast(i));
                    a.barriers += 1;
                } else {
                    if (s.profiled) gl3d.stamp(&p, s.ends.va + i * 16, @intCast(i));
                    drawn.add(d, g);
                }
                after_draw = true;
                hz = .{};
                a.draws += 1;
                continue;
            }
            if (after_draw) {
                // (what the draws wrote done before a dispatch reads it)
                p.method(gl3dSubch(), WAIT_FOR_IDLE, &.{0});
                p.invalidateShaderCaches();
                a.barriers += 1;
                after_draw = false;
                drawn = .{};
            }
            if (d.indirect) |ind| {
                if (!a.caps.indirect) return error.Unsupported;
                // the counts into this dispatch's QMD and cbuf0, by the
                // patch kernel, once what came before is done; its launch
                // then reads them (the QMD built here with a 1x1x1 grid)
                d.groups = .{ 1, 1, 1 };
                const pp = try a.indirectProgs(ctx);
                const ps = ds.len + extra;
                if (ps >= a.caps.max_run) return error.Unsupported;
                extra += 1;
                const qva = base + i * stride;
                const nop_va = pp.nop.code.gpu;
                const on_turing = a.sm() == .sm_75;
                // (the patch writes the program address's low words only:
                // version 05_00's two shifted ones, version 02_02's low 32
                // bits)
                if (on_turing) {
                    if (nop_va >> 32 != a.codeVa(d.prog) >> 32) return error.Unsupported;
                } else if (nop_va >> 36 != a.codeVa(d.prog) >> 36 or nop_va >> 40 != a.codeVa(d.prog) >> 40) return error.Unsupported;
                const pb = [3]gpu.Buffer{ ind.buf, .{ .gpu = qva, .bytes = stride }, .{ .gpu = qva + CBUF_AT + qmd.CB_GRID, .bytes = 12 } };
                const pw = if (on_turing) [3]u32{ @intCast(ind.off), @truncate(nop_va), 0 } else [3]u32{ @intCast(ind.off), @truncate(nop_va >> 4), @truncate(nop_va >> 8) };
                try a.buildSlot(s, ps, .{ .prog = &pp.patch, .groups = .{ 1, 1, 1 }, .buffers = &pb, .params = &pw }, null);
                p.method(push.SUBCH_COMPUTE, WAIT_FOR_IDLE, &.{0});
                p.invalidateShaderCaches();
                p.launch(base + ps * stride);
                p.method(push.SUBCH_COMPUTE, WAIT_FOR_IDLE, &.{0});
                p.invalidateShaderCaches();
                a.barriers += 2;
                hz = .{};
            }
            try a.buildSlot(s, i, d, if (s.profiled) i else null);
            // (each dispatch sees the writes of those before it that it
            // meets; the others run with it)
            if ((hz.barrierBefore(&d) or a.barrier_all) and i > 0 and d.indirect == null) {
                p.method(push.SUBCH_COMPUTE, WAIT_FOR_IDLE, &.{0});
                // (the code is the run's, as at its start: the SMs keep it)
                p.invalidateDataCaches();
                a.barriers += 1;
            }
            p.launch(base + i * stride);
        }
        if (after_draw) {
            p.method(gl3dSubch(), WAIT_FOR_IDLE, &.{0});
            p.invalidateShaderCaches();
            a.barriers += 1;
        }
        p.method(push.SUBCH_COMPUTE, WAIT_FOR_IDLE, &.{0});
        p.reportTimestamp(s.stamps.va + 16, 2);
        a.barriers_all += a.barriers;
        p.check() catch return error.Unsupported;
        a.vram.toDevice(s.slots, 0, (ds.len + extra) * stride);
        const host = a.rawOf(true);
        host.toDevice(s.pb, 0, p.len * 4);
        const f = host.submit(s.pb, @intCast(p.len)) catch |e| return mapError(e);
        s.fence = f;
        s.dispatches = @intCast(ds.len);
        s.uncounted = true;
        a.last_set = si;
        a.next_set = (si + 1) % SETS;
        a.runs += 1;
        return f;
    }

    /// Dispatch d's QMD and cbuf0 into slot `slot` of set s (`profile`:
    /// its end timed into ends[profile]).
    fn buildSlot(a: *Adapter, s: *Set, slot: usize, d: gpu.Dispatch, timed: ?usize) gpu.Error!void {
        const model = a.sm();
        const bin = &d.prog.bin;
        // (a dispatch may pass more words than its kernel reads, as on
        // the Adreno and the interpreter: GL hands every draw kernel
        // the pipeline's whole block; the kernel's own are copied)
        if (d.buffers.len != bin.bindings or d.params.len < bin.param_words) return error.BadProgram;
        const words = d.params[0..bin.param_words];
        {
            const i = timed orelse 0;
            const stride: usize = if (s.near) NEAR_SLOT_BYTES else SLOT_BYTES;
            const at = slot * stride;
            const q: *[qmd.QMD_WORDS]u32 = @ptrCast(@alignCast(s.slots.cpu[at..][0..qmd.QMD_BYTES]));
            const param_bytes = 8 * d.buffers.len + 4 * words.len;
            qmd.buildFor(model, q, .{
                .cbuf_bytes = qmd.cbuf0Bytes(param_bytes),
                .prog_va = a.codeVa(d.prog),
                .prog_bytes = bin.code.len,
                .cbuf_va = a.slotBase(s) + at + CBUF_AT,
                .registers = @min(@as(u32, bin.regs) + a.pad_regs, 255),
                .grid = d.groups,
                .block = bin.group,
                .shared_bytes = bin.shared_bytes,
            }) catch return error.BadProgram;
            if (d.stamp) |st| {
                qmd.releaseStampFor(model, q, st.buf.gpu + st.off, 1);
            } else if (timed != null) qmd.releaseStampFor(model, q, s.ends.va + i * 16, @intCast(i));
            var params: [qmd.MAX_BIG_PARAMS]u8 = undefined;
            var n: usize = 0;
            for (d.buffers) |b| {
                std.mem.writeInt(u64, params[n..][0..8], b.gpu, .little);
                n += 8;
            }
            for (words) |w| {
                std.mem.writeInt(u32, params[n..][0..4], w, .little);
                n += 4;
            }
            const cb: []u32 = @alignCast(std.mem.bytesAsSlice(u32, s.slots.cpu[at + CBUF_AT ..][0..stride - CBUF_AT]));
            _ = qmd.cbuf0Into(cb, d.groups, bin.group, params[0..n]) catch return error.BadProgram;
        }
    }

    /// A graphics dispatch's constant buffer 0 (both stages') into slot
    /// `slot`'s place for it, laid out as a launch's: the bindings, then the
    /// parameter words.
    fn graphicsSlot(a: *Adapter, s: *Set, slot: usize, d: gpu.Dispatch, g: *const gpu.Graphics) gpu.Error!void {
        const vb = &g.vertex.bin;
        const pb = &d.prog.bin;
        if (vb.extra[EXTRA_STAGE] != 1 or pb.extra[EXTRA_STAGE] != 2) return error.BadProgram;
        if (d.buffers.len != vb.bindings or d.buffers.len != pb.bindings) return error.BadProgram;
        const nw = @max(vb.param_words, pb.param_words);
        if (d.params.len < nw) return error.BadProgram;
        if (a.zero.cpu.len == 0) {
            a.zero = a.vram.alloc(4096) catch return error.OutOfMemory;
            @memset(a.zero.cpu, 0);
            a.vram.toDevice(a.zero, 0, 4096);
        }
        var params: [qmd.MAX_BIG_PARAMS]u8 = undefined;
        var n: usize = 0;
        if (8 * d.buffers.len + 4 * nw > params.len) return error.BadProgram;
        for (d.buffers) |b| {
            std.mem.writeInt(u64, params[n..][0..8], b.gpu, .little);
            n += 8;
        }
        for (d.params[0..nw]) |w| {
            std.mem.writeInt(u32, params[n..][0..4], w, .little);
            n += 4;
        }
        const at = slot * SLOT_BYTES + CBUF_AT;
        const cb: []u32 = @alignCast(std.mem.bytesAsSlice(u32, s.slots.cpu[at..][0..qmd.CBUF0_MAX_BYTES]));
        _ = qmd.cbuf0Into(cb, .{ 1, 1, 1 }, .{ 1, 1, 1 }, params[0..n]) catch return error.BadProgram;
    }

    /// The bytes of binding 1 (raster's uniforms) a draw's programs read
    /// as constant buffer 1 (kir_sm120.EXTRA_BANK1), whole 256s; 0 when
    /// they read none so, or the buffer cannot be bound (not on 256 bytes).
    fn bank1Bytes(g: *const gpu.Graphics, d: gpu.Dispatch) u32 {
        const n = @max(g.vertex.bin.extra[kir_sm120.EXTRA_BANK1], d.prog.bin.extra[kir_sm120.EXTRA_BANK1]);
        if (n == 0 or d.buffers.len < 2 or d.buffers[1].gpu % 256 != 0) return 0;
        return @min(std.mem.alignForward(u32, n, 256), 0x1_0000);
    }

    /// A graphics dispatch as the 3D engine's state.
    fn drawOf(a: *const Adapter, s: *const Set, slot: usize, d: gpu.Dispatch, g: *const gpu.Graphics) gl3d.Draw {
        const nw = @max(g.vertex.bin.param_words, d.prog.bin.param_words);
        return .{
            .vertex = .{ .va = g.vertex.code.gpu, .registers = @max(g.vertex.bin.regs, 16), .bytes = g.vertex.bin.code.len },
            .pixel = .{ .va = d.prog.code.gpu, .registers = @max(d.prog.bin.regs, 16), .bytes = d.prog.bin.code.len },
            .cb_va = s.slots.va + slot * SLOT_BYTES + CBUF_AT,
            .cb_bytes = qmd.cbuf0Bytes(8 * d.buffers.len + 4 * nw),
            // (constant buffer 1: the uniforms binding the programs read
            // with LDC, as many bytes as they read, whole 256s)
            .cb1_va = if (bank1Bytes(g, d) != 0) d.buffers[1].gpu else 0,
            .cb1_bytes = bank1Bytes(g, d),
            .zero_va = a.zero.va,
            .target = .{ .va = g.va, .width = g.width, .height = g.height, .pitch = g.stride },
            .format = formatOf(g.format),
            .color_gobs = g.gobs_log2,
            .color_off = g.color_off,
            .index = if (g.index) |ix| .{ .va = ix.va, .bytes = ix.bytes, .size = ix.size, .first = ix.first, .restart = ix.restart } else null,
            .tex = if (g.tex) |t| .{ .headers_va = t.headers_va, .headers = t.headers, .samplers_va = t.samplers_va, .samplers = t.samplers, .fresh = t.fresh } else null,
            .more = more: {
                var m: [7]?gl3d.More = @splat(null);
                for (g.more, 0..) |x, t| {
                    if (x) |c| m[t] = .{ .va = c.va, .pitch = c.stride, .format = formatOf(c.format), .mask = c.mask, .blend = c.blend };
                }
                break :more m;
            },
            .mask = g.mask,
            .blend = if (g.blend) |b| .{
                .src_rgb = factorOf(b.src_rgb),
                .dst_rgb = factorOf(b.dst_rgb),
                .src_a = factorOf(b.src_a),
                .dst_a = factorOf(b.dst_a),
                .eq_rgb = equationOf(b.eq_rgb),
                .eq_a = equationOf(b.eq_a),
                .constant = b.constant,
            } else null,
            .scale = g.scale,
            .offset = g.offset,
            .scissor = g.scissor,
            .topology = switch (g.topology) {
                .triangles => .triangles,
                .strip => .strip,
                .fan => .fan,
            },
            .count = g.count,
            .instances = g.instances,
            .cull = g.cull,
            .front_ccw = g.front_ccw,
            .bias = g.bias,
            .depth_clamp = g.depth_clamp,
            .clip_zero = g.clip_zero,
            .sm = a.sm(),
            .depth = if (g.depth) |z| .{
                .va = z.va,
                .stencil_va = z.stencil_va,
                .float = z.float,
                .width = z.width,
                .height = z.height,
                .gobs_log2 = z.gobs_log2,
                .tested = z.tested,
                .write = z.write,
                .func = z.func,
                .stencil = if (z.stencil) |zs| stencilOf(zs) else null,
                .back = if (z.back_stencil) |zs| stencilOf(zs) else null,
            } else null,
        };
    }

    const IndirectProgs = struct { patch: gpu.Program, nop: gpu.Program };

    /// The indirect dispatch's patch kernel and the program a zero count
    /// launches instead (both prebuilt: indirect_patch_code, nop_code),
    /// loaded at the first indirect dispatch.
    fn indirectProgs(a: *Adapter, ctx: *anyopaque) gpu.Error!*const IndirectProgs {
        if (a.indirect_progs == null) {
            const patch = try load(ctx, &indirectPatchBinaryFor(a.sm()));
            const nop = load(ctx, &nopBinaryFor(a.sm())) catch |e| {
                unload(ctx, &patch);
                return e;
            };
            a.indirect_progs = .{ .patch = patch, .nop = nop };
        }
        return &a.indirect_progs.?;
    }

    fn mapError(e: nv.Error) gpu.Error {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Timeout => error.Timeout,
            error.DeviceLost => error.DeviceLost,
            else => error.SubmitFailed,
        };
    }

    fn wait(ctx: *anyopaque, f: gpu.Fence, timeout_us: u64) gpu.Error!void {
        const a = self(ctx);
        a.vram.wait(f, timeout_us) catch |e| {
            if (e == error.DeviceLost) a.lost += 1;
            a.last_error = e;
            return mapError(e);
        };
        for (&a.sets) |*s| {
            if (s.fence == f) s.fence = null;
        }
    }

    fn done(ctx: *anyopaque, f: gpu.Fence) bool {
        const a = self(ctx);
        a.vram.wait(f, 0) catch return false;
        return true;
    }

    fn timestampNs(ctx: *anyopaque, timeout_us: u64) gpu.Error!u64 {
        const a = self(ctx);
        const host = a.rawOf(true);
        if (a.timer_fence) |f| {
            host.wait(f, timeout_us) catch |e| return mapError(e);
            a.timer_fence = null;
        }
        if (a.timer_push.cpu.len == 0) {
            const commands = host.alloc(256) catch return error.OutOfMemory;
            errdefer host.free(commands);
            a.timer_value = host.alloc(16) catch return error.OutOfMemory;
            a.timer_push = commands;
        }
        var p = push.Push{ .buf = a.timer_push.words(), .sm = a.sm() };
        p.computeSetup(.{});
        p.method(push.SUBCH_COMPUTE, WAIT_FOR_IDLE, &.{0});
        p.reportTimestamp(a.timer_value.va, 1);
        p.check() catch return error.Unsupported;
        host.toDevice(a.timer_push, 0, p.len * 4);
        const f = host.submit(a.timer_push, @intCast(p.len)) catch |e| return mapError(e);
        a.timer_fence = f;
        host.wait(f, timeout_us) catch |e| return mapError(e);
        a.timer_fence = null;
        host.fromDevice(a.timer_value, 0, 16);
        const tick = std.mem.readInt(u64, a.timer_value.cpu[8..16], .little);
        return @intCast(@as(u128, tick) * 1_000_000_000 / host.timestamp_hz);
    }

    fn lastRunNs(ctx: *anyopaque) u64 {
        const a = self(ctx);
        const si = a.last_set orelse return 0;
        return a.setNs(&a.sets[si]);
    }

    fn busy(ctx: *anyopaque) gpu.Busy {
        const a = self(ctx);
        return .{ .gpu_ns = a.gpu_ns, .blocked = a.blocked };
    }

    /// Set s's last run's GPU time (its two stamps), 0 when unknown.
    fn setNs(a: *Adapter, s: *Set) u64 {
        const host = a.rawOf(true);
        host.fromDevice(s.stamps, 0, 32);
        const w = s.stamps.cpu;
        const t0 = std.mem.readInt(u64, w[8..16], .little);
        const t1 = std.mem.readInt(u64, w[24..32], .little);
        return if (t1 > t0) (t1 - t0) * 1_000_000_000 / a.vram.timestamp_hz else 0;
    }

    fn profile(ctx: *anyopaque, on: bool) bool {
        const a = self(ctx);
        // (the ends' buffers here, not in the first profiled run: an
        // allocation is a GSP-RM call, and legion31's profiled step showed
        // 27 ms of CPU side against 11.8 ms unprofiled)
        if (on) for (&a.sets) |*s| {
            if (s.ends.cpu.len == 0) s.ends = a.rawOf(true).alloc(16 * a.caps.max_run) catch return false;
        };
        a.profiling = on;
        return true;
    }

    fn dispatchNs(ctx: *anyopaque, out: []u64) usize {
        const a = self(ctx);
        const si = a.last_set orelse return 0;
        const s = &a.sets[si];
        if (!s.profiled or s.ends.cpu.len == 0) return 0;
        const host = a.rawOf(true);
        host.fromDevice(s.stamps, 0, 32);
        const n = @min(out.len, s.dispatches);
        host.fromDevice(s.ends, 0, n * 16);
        const t0 = std.mem.readInt(u64, s.stamps.cpu[8..16], .little);
        const hz = a.vram.timestamp_hz;
        for (out[0..n], 0..) |*o, i| {
            const t = std.mem.readInt(u64, s.ends.cpu[i * 16 + 8 ..][0..8], .little);
            o.* = if (t > t0) (t - t0) * 1_000_000_000 / hz else 0;
        }
        return n;
    }
};

/// A gpu.Device over Galaxy's raw NVIDIA devices: `vram` (the GPU's own
/// memory, which also submits) and `host` (system memory the GPU maps, or
/// none). `a` holds the adapter's state and must outlive the Device.
/// The 3D engine's subchannel (nvidia/draw.sig's: NVK's).
fn gl3dSubch() u32 {
    return nvidia.draw.SUBCH;
}

/// Binary.extra's stage word (gpu/nvidia_gl: 1 vertex, 2 pixel).
const EXTRA_STAGE = 6;

/// GL's factor as the 3D engine takes it.
fn factorOf(f: gpu.BlendFactor) gl3d.Factor {
    return switch (f) {
        .zero => .zero,
        .one => .one,
        .src_color => .src_color,
        .one_minus_src_color => .one_minus_src_color,
        .src_alpha => .src_alpha,
        .one_minus_src_alpha => .one_minus_src_alpha,
        .dst_alpha => .dst_alpha,
        .one_minus_dst_alpha => .one_minus_dst_alpha,
        .dst_color => .dst_color,
        .one_minus_dst_color => .one_minus_dst_color,
        .src_alpha_saturate => .src_alpha_saturate,
        .constant_color => .constant_color,
        .one_minus_constant_color => .one_minus_constant_color,
        .constant_alpha => .constant_alpha,
        .one_minus_constant_alpha => .one_minus_constant_alpha,
    };
}

fn formatOf(f: gpu.Graphics.TargetFormat) gl3d.Format {
    return switch (f) {
        .rgba8 => .rgba8,
        .bgra8 => .bgra8,
        .r8 => .r8,
        .rg8 => .rg8,
        .r32f => .r32f,
        .rg32f => .rg32f,
        .rgba32f => .rgba32f,
    };
}

fn stencilOf(s: gpu.Graphics.Stencil) gl3d.Stencil {
    return .{
        .func = s.func,
        .reference = s.reference,
        .value_mask = s.value_mask,
        .write_mask = s.write_mask,
        .fail = stencilOpOf(s.fail),
        .zfail = stencilOpOf(s.zfail),
        .zpass = stencilOpOf(s.zpass),
    };
}

fn stencilOpOf(o: gpu.Graphics.StencilOp) gl3d.StencilOp {
    return switch (o) {
        .keep => .keep,
        .zero => .zero,
        .replace => .replace,
        .incr => .incr,
        .decr => .decr,
        .invert => .invert,
        .incr_wrap => .incr_wrap,
        .decr_wrap => .decr_wrap,
    };
}

fn equationOf(e: gpu.BlendEquation) gl3d.Equation {
    return switch (e) {
        .add => .add,
        .subtract => .subtract,
        .reverse_subtract => .reverse_subtract,
        .min => .min,
        .max => .max,
    };
}

pub fn over(a: *Adapter, vram: nv.Device, host: ?nv.Device, caps: gpu.Caps) gpu.Device {
    a.* = .{ .vram = vram, .host = host, .caps = caps };
    a.caps.max_run = @min(caps.max_run, MAX_DISPATCHES);
    return a.device();
}

// ── The emulated RTX ────────────────────────────────────────────────────────

/// The adapter over an emulated RTX (nvidia.device.EmuDevice), with the
/// hazard checks at NAK's level: what kir_sm120 emits runs here as it
/// would on the Legion, checked. The caller gives the memory: `arena` the
/// CPU's view, `gpu_view` the GPU's (as long, apart, as VRAM behind BAR1),
/// `work` the emulator's (about 9 MB).
pub const Emu = struct {
    raw: nv.EmuDevice,
    adapter: Adapter = .{},
    /// The emulated 3D engine, when there is one (withEngine): the device's
    /// caps then offer graphics dispatches.
    engine: ?*nvidia.emu3d.Engine = null,

    /// The emulated RTX with its 3D engine (`g`, the caller's: about 2 MB).
    pub fn withEngine(e: *Emu, g: *nvidia.emu3d.Engine) void {
        g.* = .{};
        e.engine = g;
        e.raw.gr3d = g;
    }

    /// `work` may be undefined memory (a static `= undefined`): its
    /// control fields are set here (the step budget, the hazard checks at
    /// NAK's level, no trap); its big arrays are the emulator's to fill.
    pub fn init(e: *Emu, arena: []u8, gpu_view: []u8, work: *emu.Work) void {
        // (not `gen`: the emulator's per-CTA tracking keys on it, and a
        // fresh value only has to differ from what its arrays hold)
        work.n_ops = 0;
        work.top = null;
        work.trap = .{};
        work.check_hazards = true;
        work.strict = true;
        work.reverse_warps = false;
        work.max_steps = emu.DEFAULT_MAX_STEPS;
        work.sm = .sm_120;
        e.* = .{ .raw = .{ .arena = arena, .gpu_view = gpu_view, .work = work, .tpcs = 1 } };
    }

    /// The emulated card's generation, before `device`: sm_75 makes it a
    /// Turing one (an RTX 2080 Ti's SMs: sm_75 words and latencies,
    /// TURING_COMPUTE_A's methods, version 02_02 QMDs).
    pub fn setSm(e: *Emu, model: push.Sm) void {
        e.raw.sm = model;
    }

    pub fn device(e: *Emu) gpu.Device {
        e.raw.work.strict = true;
        const caps = emuCapsFor(e.raw.sm);
        return over(&e.adapter, e.raw.device(), null, if (e.engine != null) withGraphics(caps) else caps);
    }

    /// What went wrong in the last run's kernel, as a sentence.
    pub fn explain(e: *Emu, buf: []u8) []const u8 {
        return emu.explain(e.raw.work, buf);
    }

    /// The emulated RTX's own error for the last run (Timeout, Fault,
    /// Hazard ...: the kernel's, with `explain`), or null.
    pub fn lastError(e: *const Emu) ?anyerror {
        return e.raw.last_error;
    }
};

/// The emulated RTX's caps: the RTX 5070's, a 64 MiB emulated VRAM.
pub fn emuCaps() gpu.Caps {
    return emuCapsFor(.sm_120);
}

/// The emulated card's caps as a generation's: the RTX 5070's, or the RTX
/// 2080 Ti's for sm_75.
pub fn emuCapsFor(model: push.Sm) gpu.Caps {
    var c = capsFor(model, 64 << 20);
    c.name = if (model == .sm_75) "emulated RTX 2080 Ti (sm120_emu, sm_75)" else "emulated RTX (sm120_emu)";
    return c;
}

// ── Tests ───────────────────────────────────────────────────────────────────
//
// Kernels built in KIR, compiled by kir_sm120 and run on the emulated RTX
// (Emu: the pushbuffer, the QMDs, the code decoded and run with the hazard
// checks at NAK's level), against the interpreter (the same caps, the same
// bits) and against the hand-written sm_120 kernels they rewrite.

const testing = std.testing;
const kir = @import("kir.sig");
const r = kir.r;
const u = kir.u;
const kf = kir.f;
const no = kir.no;

const T = struct {
    var arena: [24 << 20]u8 align(4096) = undefined;
    var view: [24 << 20]u8 align(4096) = undefined;
    var work: emu.Work = .{};
    var dev: Emu = undefined;
    var st: kir_sm120.State = .{};
    var code: [256 * 1024]u8 align(16) = undefined;
    var insts: [4096]kir.Inst = undefined;
    var tys: [8192]kir.Ty = undefined;
    var asm_work: nvidia.sm120_asm.Work = .{};
    var words: [2 * nvidia.sm120_asm.MAX_INSTRS]u64 = undefined;
    /// The generation the emulated card is in the test running (sm_75 in
    /// the Turing tests at the end, which set it back).
    var sm: push.Sm = .sm_120;
};

fn freshEmu() gpu.Device {
    T.dev.init(&T.arena, &T.view, &T.work);
    T.dev.setSm(T.sm);
    return T.dev.device();
}

test "kir_sm120's work fits the 16 MiB Galaxy's gfx_render compiles in (WebRender's kernels' limits)" {
    const S = kir_sm120.State;
    const parts = .{ "insts", "tys", "mi", "text", "words", "asm_work" };
    var rest: usize = @sizeOf(S);
    inline for (parts) |f| {
        const n = @sizeOf(@FieldType(S, f));
        rest -= n;
        std.debug.print("{s} {d} KiB; ", .{ f, n >> 10 });
    }
    std.debug.print("the rest {d} KiB; WORK_BYTES {d} KiB\n", .{ rest >> 10, kir_sm120.WORK_BYTES >> 10 });
    try testing.expect(kir_sm120.WORK_BYTES <= 16 << 20);
}

// ── Graphics dispatches: the 3D engine (nvidia_gl's programs, gl3d's state) ──

const GT = struct {
    var engine: nvidia.emu3d.Engine = .{};
    var vcode: [64 * 1024]u8 align(16) = undefined;
    var pcode: [64 * 1024]u8 align(16) = undefined;
};

/// A vertex program: vertex i's x, y and color from a buffer of six
/// floats a vertex (binding 1), stored as the position and generic 0.
fn glVertex(k: *kir.Kernel) void {
    const gl = @import("nvidia_gl.sig");
    const io = k.binding();
    const vb = k.binding();
    const vid = k.load(.u32, gl.ioMem(io, gl.VERTEX_ID, false), u(0));
    const base = k.op2(.imul, .u32, r(vid), u(24));
    var v: [6]kir.V = undefined;
    for (&v, 0..) |*x, j| {
        var m = kir.global(vb, 32);
        m.imm = @intCast(4 * j);
        x.* = k.load(.f32, m, r(base));
    }
    for (0..4) |c| k.store(.f32, gl.ioMem(io, gl.POSITION + 4 * @as(u32, @intCast(c)), false), u(0), switch (c) {
        0 => r(v[0]),
        1 => r(v[1]),
        2 => kf(0),
        else => kf(1),
    });
    for (0..4) |c| k.store(.f32, gl.ioMem(io, gl.generic(0, @intCast(c)), false), u(0), r(v[2 + c]));
}

/// The pixel program: generic 0 in perspective, as the color.
fn glPixel(k: *kir.Kernel) void {
    const gl = @import("nvidia_gl.sig");
    const io = k.binding();
    _ = k.binding();
    const iw = k.load(.f32, gl.ioMem(io, gl.POSITION + 12, false), u(0));
    const w = k.div(kf(1), r(iw));
    for (0..4) |c| {
        const x = k.op2(.fmul, .f32, r(k.load(.f32, gl.ioMem(io, gl.generic(0, @intCast(c)), false), u(0))), r(w));
        k.store(.f32, gl.ioMem(io, gl.OUT_AT + 4 * @as(u32, @intCast(c)), false), u(0), r(x));
    }
}

test "a pixel program's branches on its inputs diverge: their regions reconverge, and the whole program reconverges before its KILL and EXIT" {
    // (an input, a load through the stage's IO binding, is each pixel's
    // own: taken as uniform, no branch on it reconverged, and a warp
    // still split at the 3D engine's EXIT hung the RTX: Unigine's light
    // loop, its continue inside an if)
    const gl = @import("nvidia_gl.sig");
    const S = struct {
        var st: kir_sm120.State = .{};
        var insts: [1024]kir.Inst = undefined;
        var tys: [1024]kir.Ty = undefined;
    };
    const caps = rtx5070(1 << 30);
    var k = kir.Kernel.init(.{ .insts = &S.insts, .tys = &S.tys }, "ps", .{ 1, 1, 1 });
    const io = k.binding();
    _ = k.binding();
    const x = k.load(.f32, gl.ioMem(io, gl.generic(0, 0), false), u(0));
    // a divergent if (with a loop in it: not predicated)
    const acc = k.reg(.f32);
    k.set(acc, .mov, kf(0), kir.no, kir.no);
    k.ifp(r(k.cmp(.f32, .gt, r(x), kf(0.5))));
    {
        const j = k.reg(.u32);
        k.set(j, .mov, u(0), kir.no, kir.no);
        k.loop();
        k.set(acc, .fadd, r(acc), kf(0.125), kir.no);
        k.set(j, .iadd, r(j), u(1), kir.no);
        k.brk(r(k.cmp(.u32, .ge, r(j), u(2))));
        k.endloop();
    }
    k.endif();
    // a loop a continue in a divergent if leaves (it desyncs: no BSSY of
    // its own)
    const i = k.reg(.u32);
    k.set(i, .mov, u(0), kir.no, kir.no);
    k.loop();
    {
        k.brk(r(k.cmp(.u32, .ge, r(i), u(3))));
        const fi = k.cvt(.u32, .f32, .rne, r(i));
        k.ifp(r(k.cmp(.f32, .gt, r(x), r(k.op2(.fmul, .f32, r(fi), kf(0.25))))));
        k.set(i, .iadd, r(i), u(1), kir.no);
        k.cont(u(1));
        k.endif();
        k.set(acc, .fadd, r(acc), r(x), kir.no);
        k.set(i, .iadd, r(i), u(1), kir.no);
    }
    k.endloop();
    // a discard, then the colour
    k.ifp(r(k.cmp(.f32, .lt, r(acc), kf(0.1))));
    k.store(.u32, gl.ioMem(io, gl.KILL_AT, false), u(0), u(0));
    k.endif();
    for (0..4) |c| k.store(.f32, gl.ioMem(io, gl.OUT_AT + 4 * @as(u32, @intCast(c)), false), u(0), r(acc));
    try k.finish();
    S.st.asm_work.sched = .{};
    const text = try kir_sm120.compileText(&k, caps, &S.st, .{ .stage = .pixel, .stage_io = 0 });
    // the whole program's region: opened first, closed before KILL and EXIT
    const open = std.mem.indexOf(u8, text, "BSSY.RECONVERGENT B0,") orelse return error.NoTopRegion;
    const close = std.mem.indexOf(u8, text, "BSYNC.RECONVERGENT B0") orelse return error.NoTopRegion;
    const kill = std.mem.indexOf(u8, text, "KILL") orelse return error.NoKill;
    const exit = std.mem.lastIndexOf(u8, text, "EXIT") orelse return error.NoExit;
    try testing.expect(open < close and close < kill and close < exit);
    try testing.expect(std.mem.indexOf(u8, text[0..open], "BRA") == null);
    // the divergent if, a region of its own inside it
    try testing.expect(std.mem.indexOf(u8, text, "BSSY.RECONVERGENT B1,") != null);
    try testing.expect(S.st.stats.bssy >= 2);
}

test "graphics dispatches: a quad's colors carried across it by the emulated 3D engine, then blended over" {
    try graphicsQuad();
}

/// An emulated card of T.sm's generation with its 3D engine.
fn freshGraphics() gpu.Device {
    T.dev.init(&T.arena, &T.view, &T.work);
    T.dev.setSm(T.sm);
    T.dev.withEngine(&GT.engine);
    return T.dev.device();
}

fn graphicsQuad() !void {
    const gl = @import("nvidia_gl.sig");
    const d = freshGraphics();
    try testing.expect(d.caps.graphics);
    var vk = newKernel("vs", .{ 1, 1, 1 });
    glVertex(&vk);
    try vk.finish();
    T.st.asm_work.sched = .{};
    const vbin = try gl.compileStage(&vk, d.caps, &T.st, .vertex, 0, &GT.vcode);
    var pk = newKernel("ps", .{ 1, 1, 1 });
    glPixel(&pk);
    try pk.finish();
    T.st.asm_work.sched = .{};
    const pbin = try gl.compileStage(&pk, d.caps, &T.st, .pixel, 0, &GT.pcode);
    const vp = try d.load(&vbin);
    const pp = try d.load(&pbin);
    const W = 32;
    const H = 16;
    const target = try d.alloc(W * H * 4, .host);
    const vb = try d.alloc(6 * 6 * 4, .host);
    // two triangles over the whole target: red 0 at the left edge to 1 at
    // the right, green 0.5, blue 1 at the top to 0 at the bottom, alpha 1
    const quad = [6][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } };
    const fl: []f32 = @alignCast(std.mem.bytesAsSlice(f32, vb.cpu[0 .. 6 * 6 * 4]));
    for (quad, 0..) |q, i| fl[6 * i ..][0..6].* = .{ q[0], q[1], (q[0] + 1) / 2, 0.5, (1 - q[1]) / 2, 1 };
    d.toDevice(vb, 0, 6 * 6 * 4);
    @memset(target.cpu[0 .. W * H * 4], 0x11);
    d.toDevice(target, 0, W * H * 4);
    var g = gpu.Graphics{
        .vertex = &vp,
        .va = target.gpu,
        .width = W,
        .height = H,
        .stride = W * 4,
        .format = .rgba8,
        .scale = .{ W / 2, H / 2, 0.5 },
        .offset = .{ W / 2, H / 2, 0.5 },
        .scissor = .{ 0, 0, W, H },
        .count = 6,
    };
    try runWait(d, &.{.{ .prog = &pp, .groups = .{ 1, 1, 1 }, .buffers = &.{ vb, vb }, .params = &.{}, .graphics = &g }});
    d.fromDevice(target, 0, W * H * 4);
    for (0..H) |y| for (0..W) |x| {
        const px = target.cpu[(y * W + x) * 4 ..][0..4];
        const want_r: f32 = (@as(f32, @floatFromInt(x)) + 0.5) / W * 255;
        // (y down in the target: clip y -1 is row 0, where blue is 1)
        const want_b: f32 = (1 - (@as(f32, @floatFromInt(y)) + 0.5) / H) * 255;
        try testing.expect(@abs(@as(f32, @floatFromInt(px[0])) - want_r) <= 1);
        try testing.expect(@abs(@as(i32, px[1]) - 128) <= 1);
        try testing.expect(@abs(@as(f32, @floatFromInt(px[2])) - want_b) <= 1);
        try testing.expectEqual(@as(u8, 255), px[3]);
    };
    // Over it: a half-transparent black quad, GL's SRC_ALPHA,
    // ONE_MINUS_SRC_ALPHA for color and ONE, ONE_MINUS_SRC_ALPHA for alpha,
    // only red and alpha written.
    for (0..6) |i| fl[6 * i + 2 ..][0..4].* = .{ 0, 0, 0, 0.5 };
    d.toDevice(vb, 0, 6 * 6 * 4);
    g.blend = .{ .src_rgb = .src_alpha, .dst_rgb = .one_minus_src_alpha, .src_a = .one, .dst_a = .one_minus_src_alpha };
    g.mask = 0b1001;
    const before = target.cpu[0..4].*;
    try runWait(d, &.{.{ .prog = &pp, .groups = .{ 1, 1, 1 }, .buffers = &.{ vb, vb }, .params = &.{}, .graphics = &g }});
    d.fromDevice(target, 0, W * H * 4);
    try testing.expect(@abs(@as(i32, target.cpu[0]) - @divTrunc(@as(i32, before[0]), 2)) <= 1);
    try testing.expectEqual(before[1], target.cpu[1]);
    try testing.expectEqual(before[2], target.cpu[2]);
    try testing.expectEqual(@as(u8, 255), target.cpu[3]);
    try testing.expect(T.dev.adapter.draws == 2);
    d.free(target);
    d.free(vb);
    d.unload(&vp);
    d.unload(&pp);
}

test "graphics dispatches in one run: the 3D engine's state once, a draw waiting for those before only where it reads what they drew" {
    try graphicsRun();
}

fn graphicsRun() !void {
    const gl = @import("nvidia_gl.sig");
    const d = freshGraphics();
    var vk = newKernel("vs", .{ 1, 1, 1 });
    glVertex(&vk);
    try vk.finish();
    T.st.asm_work.sched = .{};
    const vbin = try gl.compileStage(&vk, d.caps, &T.st, .vertex, 0, &GT.vcode);
    var pk = newKernel("ps", .{ 1, 1, 1 });
    glPixel(&pk);
    try pk.finish();
    T.st.asm_work.sched = .{};
    const pbin = try gl.compileStage(&pk, d.caps, &T.st, .pixel, 0, &GT.pcode);
    // (the stages store only their outputs: nothing in memory)
    try testing.expectEqual(@as(u32, 0), vbin.writes);
    try testing.expectEqual(@as(u32, 0), pbin.writes);
    const vp = try d.load(&vbin);
    const pp = try d.load(&pbin);
    const W = 32;
    const H = 16;
    const target = try d.alloc(W * H * 4, .host);
    const vb = try d.alloc(6 * 6 * 4, .host);
    const vb2 = try d.alloc(6 * 6 * 4, .host);
    const quad = [6][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } };
    const f1: []f32 = @alignCast(std.mem.bytesAsSlice(f32, vb.cpu[0 .. 6 * 6 * 4]));
    const f2: []f32 = @alignCast(std.mem.bytesAsSlice(f32, vb2.cpu[0 .. 6 * 6 * 4]));
    // the first: colours across the target; the second half-transparent
    // black over the left half, red and alpha written, blended
    for (quad, 0..) |q, i| f1[6 * i ..][0..6].* = .{ q[0], q[1], (q[0] + 1) / 2, 0.5, (1 - q[1]) / 2, 1 };
    for (quad, 0..) |q, i| f2[6 * i ..][0..6].* = .{ @min(q[0], 0), q[1], 0, 0, 0, 0.5 };
    d.toDevice(vb, 0, 6 * 6 * 4);
    d.toDevice(vb2, 0, 6 * 6 * 4);
    const g1 = gpu.Graphics{
        .vertex = &vp,
        .va = target.gpu,
        .width = W,
        .height = H,
        .stride = W * 4,
        .format = .rgba8,
        .scale = .{ W / 2, H / 2, 0.5 },
        .offset = .{ W / 2, H / 2, 0.5 },
        .scissor = .{ 0, 0, W, H },
        .count = 6,
    };
    var g2 = g1;
    g2.blend = .{ .src_rgb = .src_alpha, .dst_rgb = .one_minus_src_alpha, .src_a = .one, .dst_a = .one_minus_src_alpha };
    g2.mask = 0b1001;
    const a1 = gpu.Dispatch{ .prog = &pp, .groups = .{ 1, 1, 1 }, .buffers = &.{ vb, vb }, .params = &.{}, .graphics = &g1 };
    const a2 = gpu.Dispatch{ .prog = &pp, .groups = .{ 1, 1, 1 }, .buffers = &.{ vb2, vb2 }, .params = &.{}, .graphics = &g2 };
    // (the first drawn again after the second: its state, blend off and
    // every channel, set again over the second's)
    const a3 = a1;
    // the draws a run each: what one run of all three must draw
    var want: [W * H * 4]u8 = undefined;
    @memset(target.cpu[0 .. W * H * 4], 0x11);
    d.toDevice(target, 0, W * H * 4);
    try runWait(d, &.{a1});
    try runWait(d, &.{a2});
    d.fromDevice(target, 0, W * H * 4);
    const mid = target.cpu[0 .. W * H * 4].*;
    try runWait(d, &.{a3});
    d.fromDevice(target, 0, W * H * 4);
    @memcpy(&want, target.cpu[0 .. W * H * 4]);
    try testing.expect(!std.mem.eql(u8, &mid, &want));
    // one run: a wait before the first draw and after the last, none
    // between (no draw reads the target)
    @memset(target.cpu[0 .. W * H * 4], 0x11);
    d.toDevice(target, 0, W * H * 4);
    try runWait(d, &.{ a1, a2, a3 });
    try testing.expectEqual(@as(u32, 2), T.dev.adapter.barriers);
    d.fromDevice(target, 0, W * H * 4);
    try testing.expectEqualSlices(u8, &want, target.cpu[0 .. W * H * 4]);
    // (the second blended over the first in the same run: its blend and
    // channels set over the first's state)
    @memset(target.cpu[0 .. W * H * 4], 0x11);
    d.toDevice(target, 0, W * H * 4);
    try runWait(d, &.{ a1, a2 });
    d.fromDevice(target, 0, W * H * 4);
    try testing.expectEqualSlices(u8, &mid, target.cpu[0 .. W * H * 4]);
    // a draw whose bindings meet the target (a texture drawn into) waits
    var a4 = a2;
    a4.buffers = &.{ target, vb2 };
    @memset(target.cpu[0 .. W * H * 4], 0x11);
    d.toDevice(target, 0, W * H * 4);
    try runWait(d, &.{ a1, a4, a3 });
    // (and the third, drawing into what the second read, waits for it)
    try testing.expectEqual(@as(u32, 4), T.dev.adapter.barriers);
    d.fromDevice(target, 0, W * H * 4);
    try testing.expectEqualSlices(u8, &want, target.cpu[0 .. W * H * 4]);
    // serial_draws: each waits, each with the whole state
    T.dev.adapter.serial_draws = true;
    @memset(target.cpu[0 .. W * H * 4], 0x11);
    d.toDevice(target, 0, W * H * 4);
    try runWait(d, &.{ a1, a2, a3 });
    try testing.expectEqual(@as(u32, 4), T.dev.adapter.barriers);
    d.fromDevice(target, 0, W * H * 4);
    try testing.expectEqualSlices(u8, &want, target.cpu[0 .. W * H * 4]);
    T.dev.adapter.serial_draws = false;
    // profiled: each draw stamped in the pipeline (Blackwell's), no wait
    // between them, the same pixels; the stamps in the draws' order
    if (d.caps.target != .sm_75) {
        try testing.expect(d.profile(true));
        defer _ = d.profile(false);
        @memset(target.cpu[0 .. W * H * 4], 0x11);
        d.toDevice(target, 0, W * H * 4);
        try runWait(d, &.{ a1, a2, a3 });
        try testing.expectEqual(@as(u32, 2), T.dev.adapter.barriers);
        d.fromDevice(target, 0, W * H * 4);
        try testing.expectEqualSlices(u8, &want, target.cpu[0 .. W * H * 4]);
        var ends: [4]u64 = undefined;
        try testing.expectEqual(@as(usize, 3), d.dispatchNs(&ends));
        try testing.expect(ends[0] > 0 and ends[0] < ends[1] and ends[1] < ends[2]);
    }
    d.free(target);
    d.free(vb);
    d.free(vb2);
    d.unload(&vp);
    d.unload(&pp);
}

test "a code heap keeps mapped bytes after its last program for the instruction prefetch" {
    var h = CodeHeap{ .buf = .{ .gpu = 0x10000, .bytes = 0x4000 } };
    var end: u64 = 0;
    while (h.take(0x700)) |at| end = @max(end, at + 0x700);
    try testing.expect(end != 0 and end + CODE_TAIL <= h.buf.bytes);
    try testing.expect(h.take(CODE_ALIGN) == null or end + CODE_ALIGN + CODE_TAIL <= h.buf.bytes);
}

test "keepNear: code and launch slots copied to the GPU's own memory give the same results" {
    const d = freshEmu();
    var ck = newKernel("copy16", .{ 64, 1, 1 });
    const from = ck.binding();
    const to = ck.binding();
    ck.param_words = 3;
    const w = ck.op2(.iadd, .u32, r(ck.op2(.shl, .u32, r(ck.gid(0)), u(6))), r(ck.tid(0)));
    ck.ifp(r(ck.cmp(.u32, .lt, r(w), r(ck.param(.u32, 0)))));
    const off = ck.op2(.shl, .u32, r(w), u(4));
    const src = ck.op2(.iadd, .u32, r(ck.param(.u32, 1)), r(off));
    const dst = ck.op2(.iadd, .u32, r(ck.param(.u32, 2)), r(off));
    for (0..4) |i| {
        const word = u(@intCast(i * 4));
        const v = ck.load(.u32, kir.global(from, 32), r(ck.op2(.iadd, .u32, r(src), word)));
        ck.store(.u32, kir.global(to, 32), r(ck.op2(.iadd, .u32, r(dst), word)), r(v));
    }
    ck.endif();
    try ck.finish();
    const cbin = try kir_sm120.compileIn(&ck, d.caps, &T.st, &T.code, .{});
    var programs = [_]?gpu.Program{ null, try d.load(&cbin) };
    const x = try d.alloc(4096, .host);
    defer d.free(x);
    const words: []u32 = @alignCast(std.mem.bytesAsSlice(u32, x.cpu[0..4096]));
    const a = &T.dev.adapter;
    // (the emulated card has one memory: its code and slots still move)
    a.gpu_only = T.dev.raw.device();
    try testing.expect(try a.keepNear(&programs, &(programs[1].?)));
    defer {
        // (freeing is the raw device's here)
        d.unload(&programs[1].?);
    }
    try testing.expect(programs[1].?.near != 0 and programs[1].?.near != programs[1].?.code.gpu);
    const copied = a.near.?.code;
    try testing.expect(programs[1].?.near + cbin.code.len + CODE_TAIL <= copied.va + copied.cpu.len);
    var want: [1024]u32 = undefined;
    for ([_]bool{ false, true }) |on| {
        a.near_on = on;
        for (words, 0..) |*v, i| v.* = if (i < 16) @as(u32, @intCast(i)) *% 0x9e3779b9 else 0;
        d.toDevice(x, 0, 4096);
        // each copies what the one before wrote, 64 bytes on
        var ds: [40]gpu.Dispatch = undefined;
        var params: [40][3]u32 = undefined;
        for (&ds, &params, 0..) |*q, *p, i| {
            p.* = .{ 4, @intCast(i * 64), @intCast(i * 64 + 64) };
            q.* = .{ .prog = &programs[1].?, .groups = .{ 1, 1, 1 }, .buffers = &.{ x, x }, .params = p };
        }
        try runWait(d, &ds);
        d.fromDevice(x, 0, 4096);
        try testing.expectEqual(on, a.sets[a.last_set.?].near);
        if (!on) @memcpy(&want, words) else try testing.expectEqualSlices(u32, &want, words);
        try testing.expectEqual(want[3], words[40 * 16 + 3]);
    }
}

test "a buffer's raw handle: the device under the adapter's, not the adapter's slot" {
    const d = freshEmu();
    const a = try d.alloc(4096, .host);
    const b = try d.alloc(4096, .host);
    d.free(a);
    // (slot 1 again, a new raw buffer under it, the slot's next generation)
    const c = try d.alloc(8192, .host);
    try testing.expectEqual(a.handle & 0xffff, c.handle & 0xffff);
    try testing.expect(a.handle != c.handle);
    const ad = &T.dev.adapter;
    try testing.expectEqual(ad.bufs[(c.handle & 0xffff) - 1].raw.handle, ad.rawHandle(c).?);
    try testing.expectEqual(ad.bufs[(b.handle & 0xffff) - 1].raw.handle, ad.rawHandle(b).?);
    try testing.expect(ad.rawHandle(b).? != ad.rawHandle(c).?);
    // (no buffer of this adapter's: none)
    var x = b;
    x.handle = 999;
    try testing.expectEqual(@as(?u32, null), ad.rawHandle(x));
    x.handle = 0;
    try testing.expectEqual(@as(?u32, null), ad.rawHandle(x));
    d.free(b);
    d.free(c);
}

test "a buffer freed twice: the second free names nothing, and the buffer made in its slot since stays" {
    const d = freshEmu();
    const ad = &T.dev.adapter;
    const a = try d.alloc(4096, .host);
    d.free(a);
    const c = try d.alloc(4096, .host);
    try testing.expectEqual(a.handle & 0xffff, c.handle & 0xffff);
    const before = ad.stale_frees;
    d.free(a); // (a's handle again: c's slot, an older generation)
    try testing.expectEqual(before + 1, ad.stale_frees);
    try testing.expect(ad.bufs[(c.handle & 0xffff) - 1].used);
    try testing.expect(ad.rawHandle(c) != null);
    try testing.expect(ad.rawHandle(a) == null);
    d.free(c);
    try testing.expect(!ad.bufs[(c.handle & 0xffff) - 1].used);
}

test "Emu over an emulator Work left undefined (a static `= undefined`): its controls are set by init" {
    // (the shader model too: a Work that says sm_75 from an earlier use, or
    // from memory nothing set, is this device's again at its first stream)
    T.work.sm = .sm_75;
    @memset(std.mem.asBytes(&T.work.max_steps), 0);
    T.work.check_hazards = false;
    T.work.trap = .{ .what = .timeout };
    const d = freshEmu();
    try testing.expectEqual(emu.DEFAULT_MAX_STEPS, T.work.max_steps);
    try testing.expect(T.work.check_hazards and T.work.strict);
    try testing.expectEqual(push.Sm.sm_120, T.work.sm);
    var k = newKernel("one", .{ 32, 1, 1 });
    const o = k.binding();
    const t = k.tid(0);
    k.store(.u32, kir.global(o, 32), r(k.op2(.shl, .u32, r(t), u(2))), r(t));
    try k.finish();
    const bin = try kir_sm120.compileIn(&k, d.caps, &T.st, &T.code, .{});
    const prog = try d.load(&bin);
    const b = try d.alloc(128, .host);
    try runWait(d, &.{.{ .prog = &prog, .groups = .{ 1, 1, 1 }, .buffers = &.{b}, .params = &.{} }});
    d.fromDevice(b, 0, 128);
    for (words32(b), 0..) |x, i| try testing.expectEqual(@as(u32, @intCast(i)), x);
    try testing.expect(T.dev.lastError() == null);
}

fn newKernel(name: []const u8, group: [3]u32) kir.Kernel {
    return kir.Kernel.init(.{ .insts = &T.insts, .tys = &T.tys }, name, group);
}

/// A run and its wait, the emulator's sentence printed when it fails.
fn runWait(d: gpu.Device, ds: []const gpu.Dispatch) !void {
    const fence = try d.run(ds);
    d.wait(fence, 10_000_000) catch |e| {
        var buf: [256]u8 = undefined;
        std.debug.print("emulated RTX: {s}: {s}\n", .{ @errorName(e), T.dev.explain(&buf) });
        return e;
    };
}

/// One dispatch run alone: the emulated RTX's warp instructions issued and
/// its longest warp's cycles.
fn runCounted(d: gpu.Device, ds: gpu.Dispatch) !emu.Stats {
    T.dev.raw.stats = .{};
    try runWait(d, &.{ds});
    return T.dev.raw.stats;
}

fn words32(b: gpu.Buffer) []u32 {
    return @alignCast(std.mem.bytesAsSlice(u32, b.cpu[0 .. b.cpu.len & ~@as(usize, 3)]));
}

test "an opted-in run can submit and profile more than the default dispatch capacity" {
    try testing.expectEqual(@as(u32, DEFAULT_DISPATCHES), rtx5070(64 << 20).max_run);
    _ = freshEmu();
    var caps = emuCaps();
    caps.max_run = 600;
    const d = over(&T.dev.adapter, T.dev.raw.device(), null, caps);
    try testing.expectEqual(@as(u32, 600), d.caps.max_run);
    var k = newKernel("extended_run", .{ 32, 1, 1 });
    const output = k.binding();
    const offset = k.op2(.shl, .u32, r(k.tid(0)), u(2));
    k.store(.u32, kir.global(output, 32), r(offset), r(k.param(.u32, 0)));
    try k.finish();
    const binary = try kir_sm120.compileIn(&k, d.caps, &T.st, &T.code, .{});
    const program = try d.load(&binary);
    const buffer = try d.alloc(128, .host);
    const bindings = [_]gpu.Buffer{buffer};
    var params: [DEFAULT_DISPATCHES + 1][1]u32 = undefined;
    var dispatches: [DEFAULT_DISPATCHES + 1]gpu.Dispatch = undefined;
    for (&dispatches, &params, 0..) |*dispatch, *words, i| {
        words.* = .{@intCast(i)};
        dispatch.* = .{ .prog = &program, .groups = .{ 1, 1, 1 }, .buffers = &bindings, .params = words };
    }
    try testing.expect(d.profile(true));
    defer _ = d.profile(false);
    try runWait(d, &dispatches);
    d.fromDevice(buffer, 0, 128);
    for (words32(buffer)) |value| try testing.expectEqual(@as(u32, DEFAULT_DISPATCHES), value);
    var ends: [DEFAULT_DISPATCHES + 1]u64 = undefined;
    try testing.expectEqual(ends.len, d.dispatchNs(&ends));
    try testing.expect(ends[ends.len - 1] > ends[0]);
}

test "a first kernel: out[i] = b[i] * 2.5 + a[i] + n through the adapter, QMDs and pushbuffer on the emulated RTX" {
    try firstKernel();
}

fn firstKernel() !void {
    const d = freshEmu();
    var k = newKernel("axpy", .{ 64, 1, 1 });
    const A = k.binding();
    const Bb = k.binding();
    const O = k.binding();
    const t = k.tid(0);
    const g = k.gid(0);
    const i = k.op3(.imad, .u32, r(g), u(64), r(t));
    const off = k.op2(.shl, .u32, r(i), u(2));
    const x = k.load(.f32, kir.global(A, 32), r(off));
    const y = k.load(.f32, kir.global(Bb, 32), r(off));
    const n = k.param(.u32, 0);
    const nf = k.cvt(.u32, .f32, .rne, r(n));
    const z = k.op3(.ffma, .f32, r(y), kf(2.5), r(x));
    const z2 = k.op2(.fadd, .f32, r(z), r(nf));
    k.store(.f32, kir.global(O, 32), r(off), r(z2));
    try k.finish();
    // (static: the work is megabytes, too much for a stack)
    const W = struct {
        var mem: [kir_sm120.WORK_BYTES]u8 align(64) = undefined;
    };
    var work = gpu.Work.init(&W.mem);
    const bin = try gpu.compile(&k, d.caps, &work, &T.code);
    try testing.expectEqual(if (T.sm == .sm_75) gpu.Target.sm_75 else gpu.Target.sm_120, bin.target);
    const prog = try d.load(&bin);
    const ba = try d.alloc(512, .upload);
    const bb = try d.alloc(512, .upload);
    const bo = try d.alloc(512, .host);
    const fa: []f32 = @alignCast(std.mem.bytesAsSlice(f32, ba.cpu[0..512]));
    const fb: []f32 = @alignCast(std.mem.bytesAsSlice(f32, bb.cpu[0..512]));
    for (0..128) |j| {
        fa[j] = @floatFromInt(j);
        fb[j] = @as(f32, @floatFromInt(j)) * 0.5;
    }
    d.toDevice(ba, 0, 512);
    d.toDevice(bb, 0, 512);
    try runWait(d, &.{.{ .prog = &prog, .groups = .{ 2, 1, 1 }, .buffers = &.{ ba, bb, bo }, .params = &.{7} }});
    d.fromDevice(bo, 0, 512);
    const fo: []f32 = @alignCast(std.mem.bytesAsSlice(f32, bo.cpu[0..512]));
    for (0..128) |j| {
        const want = @mulAdd(f32, fb[j], 2.5, fa[j]) + 7;
        try testing.expectEqual(want, fo[j]);
    }
    try testing.expect(d.lastRunNs() > 0);
    const clock = d.vtable.timestampNs.?;
    const before = try clock(d.ctx, 2_000_000);
    // Profiled: three dispatches, each one's end after the one before's
    // (each reads what the one before wrote), the last within the run.
    try testing.expect(d.profile(true));
    defer _ = d.profile(false);
    try runWait(d, &.{
        .{ .prog = &prog, .groups = .{ 2, 1, 1 }, .buffers = &.{ ba, bb, bo }, .params = &.{7} },
        .{ .prog = &prog, .groups = .{ 2, 1, 1 }, .buffers = &.{ bo, bb, ba }, .params = &.{1} },
        .{ .prog = &prog, .groups = .{ 2, 1, 1 }, .buffers = &.{ ba, bb, bo }, .params = &.{2} },
    });
    var ends: [4]u64 = undefined;
    try testing.expectEqual(@as(usize, 3), d.dispatchNs(&ends));
    try testing.expect(ends[0] > 0 and ends[0] < ends[1] and ends[1] < ends[2]);
    try testing.expect(ends[2] <= d.lastRunNs());
    const after = try clock(d.ctx, 2_000_000);
    try testing.expect(after > before);
}

test "a kernel past the State's limits compiles in the LargeState when the work has room for it, and runs right" {
    // 9,000 live FADDs in a chain and 9,000 dead FMULs: about 18,000 KIR
    // instructions and values (past MAX_INSTS and MAX_VREGS), about 9,000
    // machine instructions once the dead are dropped (inside the
    // emulator's)
    const N = 9000;
    const S = struct {
        var insts: [kir_sm120.LARGE.insts]kir.Inst = undefined;
        var tys: [kir_sm120.LARGE.vregs]kir.Ty = undefined;
        var small: [kir_sm120.WORK_BYTES]u8 align(64) = undefined;
        var large: [kir_sm120.LARGE_WORK_BYTES]u8 align(64) = undefined;
        var code: [1 << 20]u8 align(16) = undefined;
    };
    const d = freshEmu();
    var k = kir.Kernel.init(.{ .insts = &S.insts, .tys = &S.tys }, "large", .{ 64, 1, 1 });
    const A = k.binding();
    const O = k.binding();
    const off = k.op2(.shl, .u32, r(k.tid(0)), u(2));
    var v = k.load(.f32, kir.global(A, 32), r(off));
    for (0..N) |_| {
        _ = k.op2(.fmul, .f32, r(v), kf(3));
        v = k.op2(.fadd, .f32, r(v), kf(0.375));
    }
    k.store(.f32, kir.global(O, 32), r(off), r(v));
    try k.finish();
    try testing.expect(k.n > kir_sm120.MAX_INSTS and k.nv > kir_sm120.MAX_VREGS);
    // (work for the State alone: refused, as before)
    var small = gpu.Work.init(&S.small);
    try testing.expectError(error.TooBig, gpu.compile(&k, d.caps, &small, &S.code));
    var large = gpu.Work.init(&S.large);
    const bin = try gpu.compile(&k, d.caps, &large, &S.code);
    try testing.expect(bin.extra[kir_sm120.EXTRA_KIR] > kir_sm120.MAX_INSTS);
    const prog = try d.load(&bin);
    const ba = try d.alloc(256, .upload);
    const bo = try d.alloc(256, .host);
    const fa: []f32 = @alignCast(std.mem.bytesAsSlice(f32, ba.cpu[0..256]));
    for (fa, 0..) |*x, j| x.* = @as(f32, @floatFromInt(j)) * 0.1 - 2;
    d.toDevice(ba, 0, 256);
    try runWait(d, &.{.{ .prog = &prog, .groups = .{ 1, 1, 1 }, .buffers = &.{ ba, bo }, .params = &.{} }});
    d.fromDevice(bo, 0, 256);
    const fo: []f32 = @alignCast(std.mem.bytesAsSlice(f32, bo.cpu[0..256]));
    for (fa, fo) |x, got| {
        var want = x;
        for (0..N) |_| want += 0.375;
        try testing.expectEqual(want, got);
    }
}

// ── LFM3's Q4_K matrix, rewritten in KIR ────────────────────────────────────
//
// lfm3_nv_matrix's q4kMatrix(1), op for op: 64 threads a CTA, two a row
// (h = tid & 1 has the CPU's lanes 4h..4h+3), the activations staged in
// shared memory a tile of 2048 columns at a time, the block's integer dots
// by IDP.4A, the float epilogue in the CPU's order, the row's lanes added
// across the pair by a shuffle. Bindings and parameters are MatrixParams'.

const matrix = @import("lfm3_nv_matrix");

fn q4kKir(k: *kir.Kernel) void {
    const W = k.binding();
    const AQ = k.binding();
    const AD = k.binding();
    const AS = k.binding();
    const OUT = k.binding();
    const tid = k.tid(0);
    const cta = k.gid(0);
    const rb = k.param(.u32, 0);
    const nblk = k.param(.u32, 1);
    const rows = k.param(.u32, 2);
    _ = k.param(.u32, 3); // (out_stride: one token)
    const h = k.op2(.@"and", .u32, r(tid), u(1));
    const p2 = k.cmp(.u32, .ne, r(h), u(0));
    const half = k.op2(.shr, .u32, r(tid), u(1));
    const row = k.op2(.iadd, .u32, r(k.op2(.shl, .u32, r(cta), u(5))), r(half));
    const last = k.op2(.isub, .u32, r(rows), u(1));
    const rrow = k.op2(.imin, .u32, r(row), r(last));
    const wp = k.op2(.imul, .u32, r(rrow), r(rb));
    const h16 = k.op2(.shl, .u32, r(h), u(4));
    const wh = k.op2(.iadd, .u32, r(wp), r(h16));
    const tid16 = k.op2(.shl, .u32, r(tid), u(4));
    const tid4 = k.op2(.shl, .u32, r(tid), u(2));
    const tb = k.mov(.u32, u(0));
    var sum: [4]kir.V = undefined;
    for (&sum) |*s| s.* = k.mov(.f32, kf(0));
    const TILE: u32 = matrix.TILE_COLUMNS;
    const BS: u32 = TILE; // the sums' shared offset (one token)
    const ADS: u32 = TILE + 256; // the scales'
    k.loop();
    {
        // the tile's activations to shared memory
        const nb0 = k.op2(.isub, .u32, r(nblk), r(tb));
        const nb = k.op2(.imin, .u32, r(nb0), u(TILE / 256));
        const qlen = k.op2(.shl, .u32, r(nb), u(8));
        const p3 = k.cmp(.u32, .lt, r(tid16), r(qlen));
        const t2 = k.op2(.iadd, .u32, r(tid16), u(0x400));
        const p4 = k.cmp(.u32, .lt, r(t2), r(qlen));
        const slen = k.op2(.shl, .u32, r(nb), u(5));
        const p5 = k.cmp(.u32, .lt, r(tid16), r(slen));
        const p6 = k.cmp(.u32, .lt, r(tid), r(nb));
        const qo = k.op3(.imad, .u32, r(tb), u(256), r(tid16));
        var m_hi = kir.global(AQ, 128);
        m_hi.imm = 0x400;
        const v0 = k.vec(.u32, 4);
        const v1 = k.vec(.u32, 4);
        const v2 = k.vec(.u32, 4);
        const v3 = k.reg(.u32);
        k.ifp(r(p3));
        k.setAux(v0, .ld, r(qo), no, no, @bitCast(kir.global(AQ, 128)));
        k.endif();
        k.ifp(r(p4));
        k.setAux(v1, .ld, r(qo), no, no, @bitCast(m_hi));
        k.endif();
        const so = k.op3(.imad, .u32, r(tb), u(32), r(tid16));
        k.ifp(r(p5));
        k.setAux(v2, .ld, r(so), no, no, @bitCast(kir.global(AS, 128)));
        k.endif();
        const dof = k.op2(.iadd, .u32, r(tb), r(tid));
        const do4 = k.op2(.shl, .u32, r(dof), u(2));
        k.ifp(r(p6));
        k.setAux(v3, .ld, r(do4), no, no, @bitCast(kir.global(AD, 32)));
        k.endif();
        var sm = kir.shared(128);
        k.ifp(r(p3));
        k.store(.u32, sm, r(tid16), r(v0));
        k.endif();
        sm.imm = 0x400;
        k.ifp(r(p4));
        k.store(.u32, sm, r(tid16), r(v1));
        k.endif();
        sm.imm = BS;
        k.ifp(r(p5));
        k.store(.u32, sm, r(tid16), r(v2));
        k.endif();
        var sd32 = kir.shared(32);
        sd32.imm = ADS;
        k.ifp(r(p6));
        k.store(.u32, sd32, r(tid4), r(v3));
        k.endif();
        k.barrier();
        // this thread's first block in the tile
        const sa = k.mov(.u32, r(h16));
        const sb = k.op2(.iadd, .u32, r(h16), u(BS));
        const sd = k.mov(.u32, u(ADS));
        const bi = k.mov(.u32, u(0));
        k.loop();
        q4kBlock(k, W, wp, wh, sa, sb, sd, p2, &sum);
        k.set(wp, .iadd, r(wp), u(matrix.Q4_K_BLOCK), no);
        k.set(wh, .iadd, r(wh), u(matrix.Q4_K_BLOCK), no);
        k.set(sa, .iadd, r(sa), u(256), no);
        k.set(sb, .iadd, r(sb), u(32), no);
        k.set(sd, .iadd, r(sd), u(4), no);
        k.set(bi, .iadd, r(bi), u(1), no);
        const more = k.cmp(.u32, .lt, r(bi), r(nb));
        k.brk(r(k.op1(.pnot, .pred, r(more))));
        k.endloop();
        k.barrier();
        k.set(tb, .iadd, r(tb), u(TILE / 256), no);
        const again = k.cmp(.u32, .lt, r(tb), r(nblk));
        k.brk(r(k.op1(.pnot, .pred, r(again))));
    }
    k.endloop();
    // the row's lanes, as the CPU adds them, stored by h = 0
    const p1 = k.op2(.pand, .pred, r(k.cmp(.u32, .lt, r(row), r(rows))), r(k.cmp(.u32, .eq, r(h), u(0))));
    const oo = k.op2(.shl, .u32, r(row), u(2));
    var g: [4]kir.V = undefined;
    for (0..4) |j| g[j] = k.shfl(.f32, .xor, r(sum[j]), u(1));
    var fsum = k.op2(.fadd, .f32, r(sum[0]), r(sum[1]));
    fsum = k.op2(.fadd, .f32, r(fsum), r(sum[2]));
    fsum = k.op2(.fadd, .f32, r(fsum), r(sum[3]));
    for (0..4) |j| fsum = k.op2(.fadd, .f32, r(fsum), r(g[j]));
    k.ifp(r(p1));
    k.store(.f32, kir.global(OUT, 32), r(oo), r(fsum));
    k.endif();
}

fn q4kBlock(k: *kir.Kernel, W: u8, wp: kir.V, wh: kir.V, sa: kir.V, sb: kir.V, sd: kir.V, p2: kir.V, sum: *[4]kir.V) void {
    const hd = k.load(.u32, kir.global(W, 128), r(wp));
    var qw: [16]kir.V = undefined;
    for (0..4) |p| {
        var m = kir.global(W, 128);
        m.imm = @intCast(0x10 + 0x20 * p);
        const v = k.load(.u32, m, r(wh));
        for (0..4) |j| qw[4 * p + j] = kir.Kernel.at(v, @intCast(j));
    }
    const s0 = kir.Kernel.at(hd, 1);
    const s1 = kir.Kernel.at(hd, 2);
    const s2 = kir.Kernel.at(hd, 3);
    // the 6-bit scales and minimums (GGML's masks)
    const t0 = k.op2(.@"and", .u32, r(s0), u(0x3f3f3f3f));
    const t1a = k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(s0), u(2))), u(0x30303030));
    const t1 = k.op2(.@"or", .u32, r(k.op2(.@"and", .u32, r(s2), u(0x0f0f0f0f))), r(t1a));
    var sc: [8]kir.V = undefined;
    for (0..4) |j| sc[j] = k.op3(.bfe, .u32, r(t0), u(@intCast(8 * j)), u(8));
    for (0..4) |j| sc[4 + j] = k.op3(.bfe, .u32, r(t1), u(@intCast(8 * j)), u(8));
    const m0 = k.op2(.@"and", .u32, r(s1), u(0x3f3f3f3f));
    const m1a = k.op2(.shr, .u32, r(s2), u(4));
    const m1b = k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(s1), u(2))), u(0x30303030));
    const m1 = k.op2(.@"or", .u32, r(k.op2(.@"and", .u32, r(m1a), u(0x0f0f0f0f))), r(m1b));
    const mm = k.sel(.u32, r(p2), r(m1), r(m0));
    var mn: [4]kir.V = undefined;
    for (0..4) |j| mn[j] = k.op3(.bfe, .u32, r(mm), u(@intCast(8 * j)), u(8));
    const dd = k.cvt(.f16, .f32, .rne, r(k.mov(.f16, r(hd))));
    const dm = k.cvt(.f16, .f32, .rne, r(k.mov(.f16, r(k.op2(.shr, .u32, r(hd), u(16))))));
    // nibbles: low and high
    var lo: [16]kir.V = undefined;
    var hi: [16]kir.V = undefined;
    for (0..16) |j| {
        lo[j] = k.op2(.@"and", .u32, r(qw[j]), u(0x0f0f0f0f));
        hi[j] = k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(qw[j]), u(4))), u(0x0f0f0f0f));
    }
    // the token's activations
    var a: [8]kir.V = undefined;
    for (0..4) |p| {
        var m = kir.shared(128);
        m.imm = @intCast(64 * p);
        a[2 * p] = k.load(.u32, m, r(sa));
        m.imm = @intCast(64 * p + 32);
        a[2 * p + 1] = k.load(.u32, m, r(sa));
    }
    const bs = k.load(.u32, kir.shared(128), r(sb));
    const adv = k.load(.f32, kir.shared(32), r(sd));
    var ia: [4]kir.V = undefined;
    for (0..4) |p| {
        for (0..4) |j| {
            // (s8u8: the activations signed, the nibbles unsigned)
            const dt = k.opAux(.dot4, .i32, r(kir.Kernel.at(a[2 * p], @intCast(j))), r(lo[4 * p + j]), u(0), @intFromEnum(kir.Dot4.s8u8));
            if (p == 0) {
                ia[j] = k.op2(.imul, .i32, r(dt), r(sc[2 * p]));
            } else k.set(ia[j], .imad, r(dt), r(sc[2 * p]), r(ia[j]));
            const dt2 = k.opAux(.dot4, .i32, r(kir.Kernel.at(a[2 * p + 1], @intCast(j))), r(hi[4 * p + j]), u(0), @intFromEnum(kir.Dot4.s8u8));
            k.set(ia[j], .imad, r(dt2), r(sc[2 * p + 1]), r(ia[j]));
        }
    }
    const xv = k.op2(.fmul, .f32, r(dd), r(adv));
    const yv = k.op2(.fmul, .f32, r(dm), r(adv));
    for (0..4) |j| {
        const bsj = kir.Kernel.at(bs, @intCast(j));
        const mt0 = k.op3(.imad, .i32, r(bsj), u(0x10000), r(bsj));
        const mt1 = k.op2(.shr, .i32, r(mt0), u(16));
        const mt = k.op2(.imul, .i32, r(mt1), r(mn[j]));
        const ft = k.op2(.fmul, .f32, r(xv), r(k.cvt(.i32, .f32, .rne, r(ia[j]))));
        const mf = k.op2(.fmul, .f32, r(yv), r(k.cvt(.i32, .f32, .rne, r(mt))));
        const df = k.op2(.fsub, .f32, r(ft), r(mf));
        k.set(sum[j], .fadd, r(sum[j]), r(df), no);
    }
}

/// Random Q4_K rows with sane f16 scales, random Q8_K activations.
fn fillQ4K(w: []u8, aq: []u8, ad: []f32, sums: []i16, rows: u32, blocks: u32, seed0: u32) void {
    var seed = seed0;
    for (w) |*b| b.* = @truncate(lcg(&seed) >> 13);
    for (0..rows * blocks) |blk| {
        const b = w[blk * matrix.Q4_K_BLOCK ..][0..matrix.Q4_K_BLOCK];
        std.mem.writeInt(u16, b[0..2], @intCast(0x1400 + (lcg(&seed) >> 22)), .little);
        std.mem.writeInt(u16, b[2..4], @intCast(0x1400 + (lcg(&seed) >> 22)), .little);
        if (blk % 7 == 3) @memset(b, 0);
    }
    for (aq) |*q| q.* = @truncate(lcg(&seed) >> 11);
    for (ad) |*x| x.* = @as(f32, @floatFromInt(lcg(&seed) >> 8)) / 16777216.0 * 0.02;
    for (sums) |*x| x.* = @bitCast(@as(u16, @truncate(lcg(&seed) >> 9)));
}

fn lcg(seed: *u32) u32 {
    seed.* = seed.* *% 1664525 +% 1013904223;
    return seed.*;
}

/// An assembled hand-written kernel as a Binary.
fn handBinary(text: []const u8, group: [3]u32, shared: u32, bindings: u8, param_words: u16) !gpu.Binary {
    const ak = try nvidia.sm120_asm.assemble(text, &T.words, &T.asm_work);
    return .{
        .target = .sm_120,
        .code = std.mem.sliceAsBytes(ak.code),
        .regs = ak.registers,
        .shared_bytes = shared,
        .group = group,
        .bindings = bindings,
        .param_words = param_words,
        .extra = blk: {
            var e = [_]u32{0} ** 16;
            e[kir_sm120.EXTRA_INSTRUCTIONS] = ak.count;
            break :blk e;
        },
    };
}

test "Q4_K x Q8_K in KIR: the hand kernel's bits (33 rows, 9 blocks: two tiles, a last CTA of one), within 10% of its instructions" {
    const d = freshEmu();
    var k = newKernel("q4k_kir", .{ matrix.MATRIX_THREADS, 1, 1 });
    q4kKir(&k);
    k.shared_bytes = matrix.Q8K_TILE_BYTES;
    try k.finish();
    const text = try kir_sm120.compileText(&k, d.caps, &T.st, .{});
    const bin = kir_sm120.compileIn(&k, d.caps, &T.st, &T.code, .{}) catch |e| {
        std.debug.print("{s}\n", .{text});
        return e;
    };
    const kir_count = bin.extra[kir_sm120.EXTRA_INSTRUCTIONS];
    const kir_regs = bin.regs;
    const prog = try d.load(&bin);
    const hbin = try handBinary(matrix.q4kMatrix(1), .{ matrix.MATRIX_THREADS, 1, 1 }, matrix.Q8K_TILE_BYTES, 5, 4);
    const hand = try d.load(&hbin);
    const rows: u32 = 33;
    const blocks: u32 = 9;
    const row_bytes = blocks * matrix.Q4_K_BLOCK;
    const kc = blocks * 256;
    const w = try d.alloc(rows * row_bytes + 16, .device);
    const aq = try d.alloc(kc, .upload);
    const ad = try d.alloc(blocks * 4, .upload);
    const as = try d.alloc(blocks * 32, .upload);
    const out1 = try d.alloc(rows * 4, .host);
    const out2 = try d.alloc(rows * 4, .host);
    fillQ4K(w.cpu[0 .. rows * row_bytes], aq.cpu, @alignCast(std.mem.bytesAsSlice(f32, ad.cpu)), @alignCast(std.mem.bytesAsSlice(i16, as.cpu)), rows, blocks, 0x5eed);
    for ([_]gpu.Buffer{ w, aq, ad, as }) |b| d.toDevice(b, 0, b.bytes);
    const shape = try matrix.matrixLaunch(.q4_k, 1, rows, blocks);
    const params = [_]u32{ row_bytes, blocks, rows, rows * 4 };
    const hs = try runCounted(d, .{ .prog = &hand, .groups = shape.grid, .buffers = &.{ w, aq, ad, as, out1 }, .params = &params });
    const ksx = try runCounted(d, .{ .prog = &prog, .groups = shape.grid, .buffers = &.{ w, aq, ad, as, out2 }, .params = &params });
    std.debug.print("Q4_K emulated: KIR {d} warp instructions, {d} cycles; hand {d}, {d}\n", .{ ksx.instructions, ksx.cycles, hs.instructions, hs.cycles });
    d.fromDevice(out1, 0, out1.bytes);
    d.fromDevice(out2, 0, out2.bytes);
    try testing.expectEqualSlices(u32, words32(out1), words32(out2));
    // (and not all zeros)
    var nonzero: usize = 0;
    for (words32(out1)) |x| nonzero += @intFromBool(x != 0);
    try testing.expect(nonzero > rows / 2);
    const hand_count = hbin.extra[kir_sm120.EXTRA_INSTRUCTIONS];
    std.debug.print("Q4_K, one token: KIR {d} instructions, {d} registers; hand {d} instructions, {d} registers\n", .{ kir_count, kir_regs, hand_count, hbin.regs });
    try testing.expect(kir_count * 10 <= hand_count * 11);
}

// ── Every KIR op against the interpreter ────────────────────────────────────
//
// Each case is a kernel of 128 threads (two groups of 64): thread t reads
// a[t], b[t], c[t] (registers, or immediates in their place), computes one
// op and stores it; the same kernel runs in the interpreter with the same
// caps, and every word must be the same (NaNs as NaNs: the interpreter's
// NaN is 0x7fffffff, the GPU's may be any). The approximate ops are
// compared within their documented bounds instead.

const interp = @import("kir_interp.sig");

const NT = 128;

const X = struct {
    var in: [3][NT]u32 = undefined;
    var ref: [16 * NT]u32 = undefined;
    var iwork: [8 << 20]u8 align(64) = undefined;
    var cases: usize = 0;
};

const Src = union(enum) { reg, imm: u32, pred };

fn caseCaps(flush: bool) gpu.Caps {
    var c = emuCapsFor(T.sm);
    if (flush) c.denormals = .flush;
    return c;
}

/// The float inputs: specials first (zeros, infinities, NaNs, denormals,
/// the sqrt and division paths' edges), then random bits.
fn fillFloats(seed: u32) void {
    const specials = [_]u32{
        0x0000_0000, 0x8000_0000, 0x3f80_0000, 0xbf80_0000, 0x7f80_0000, 0xff80_0000, 0x7fc0_0000, 0xffc0_0001,
        0x0000_0001, 0x8000_0001, 0x007f_ffff, 0x807f_ffff, 0x0080_0000, 0x7f7f_ffff, 0xff7f_ffff, 0x0d00_0000,
        0x0cff_ffff, 0x3fc0_0000, 0x4049_0fdb, 0xc049_0fdb, 0x3eaa_aaab, 0x4b00_0000, 0xcb00_0001, 0x4f00_0000,
        0xcf00_0000, 0x4f80_0000, 0x3f00_0000, 0xbf00_0000, 0x3fc0_0001, 0x4040_0000, 0x2780_0000, 0x5880_0000,
    };
    var s = seed;
    for (0..3) |j| {
        for (0..NT) |i| {
            X.in[j][i] = if (i < specials.len) specials[(i + 7 * j) % specials.len] else lcg(&s);
            // (some sane magnitudes too)
            if (i >= 96) X.in[j][i] = @bitCast(@as(f32, @floatFromInt(@as(i32, @bitCast(lcg(&s))) >> 12)) / 1024.0);
        }
    }
}

fn fillInts(seed: u32) void {
    const specials = [_]u32{ 0, 1, 2, 31, 32, 33, 63, 0xffff_ffff, 0x8000_0000, 0x7fff_ffff, 0xffff, 0x10000, 0x80, 0xff, 0x7f, 0xfffe, 5, 7, 8, 16, 24, 0xdead_beef, 0x0102_0304, 0x8081_7f7e };
    var s = seed;
    for (0..3) |j| {
        for (0..NT) |i| {
            X.in[j][i] = if (i < specials.len) specials[(i + 5 * j) % specials.len] else lcg(&s);
            if (i >= 100) X.in[j][i] = lcg(&s) % 40; // (small: shift amounts, widths)
        }
    }
}

const OpCase = struct {
    op: kir.Op,
    ty: kir.Ty,
    aux: u32 = 0,
    a: Src = .reg,
    b: Src = .{ .imm = 0 },
    c: Src = .{ .imm = 0 },
    /// the inputs' register types (the op's ty when null)
    in_ty: ?kir.Ty = null,
    /// compare within this relative error (approximate ops)
    tol: ?f64 = null,
};

fn unused(op: kir.Op, which: u2) bool {
    return switch (op) {
        .mov, .ineg, .iabs, .not, .pnot, .fabs, .fneg, .ffloor, .fceil, .ftrunc, .frne, .fsqrt, .frcp, .frsq, .fexp2, .flog2, .fsin, .fcos, .cvt => which >= 1,
        .sel, .imad, .bfe, .dot4, .ffma, .fmad => false,
        else => which >= 2,
    };
}

/// The case's kernel into `k`.
fn buildCase(k: *kir.Kernel, cs: OpCase) void {
    const A = k.binding();
    const Bb = k.binding();
    const C = k.binding();
    const O = k.binding();
    const t = k.op3(.imad, .u32, r(k.gid(0)), u(64), r(k.tid(0)));
    const off = k.op2(.shl, .u32, r(t), u(2));
    const bins = [3]u8{ A, Bb, C };
    const srcs = [3]Src{ cs.a, cs.b, cs.c };
    var args: [3]kir.Arg = .{ no, no, no };
    const in_ty = cs.in_ty orelse cs.ty;
    for (0..3) |j| {
        if (unused(cs.op, @intCast(j))) continue;
        args[j] = switch (srcs[j]) {
            .imm => |x| u(x),
            .pred => r(k.cmp(.u32, .ne, r(k.op2(.@"and", .u32, r(k.load(.u32, kir.global(bins[j], 32), r(off))), u(1))), u(0))),
            .reg => blk: {
                const want: kir.Ty = if (cs.op == .sel and j == 2) .pred else if (j == 2 and cs.op == .dot4) .u32 else in_ty;
                if (want == .pred) break :blk r(k.cmp(.u32, .ne, r(k.op2(.@"and", .u32, r(k.load(.u32, kir.global(bins[j], 32), r(off))), u(1))), u(0)));
                if (want == .f16) break :blk r(k.mov(.f16, r(k.load(.u32, kir.global(bins[j], 32), r(off)))));
                break :blk r(k.load(want, kir.global(bins[j], 32), r(off)));
            },
        };
    }
    // (sel's predicate is c; a pred op's operands are preds)
    var res = k.opAux(cs.op, cs.ty, args[0], args[1], args[2], cs.aux);
    const out_ty = k.tys[@intFromEnum(res)];
    if (out_ty == .pred) res = k.sel(.u32, r(res), u(1), u(0));
    const st_ty: kir.Ty = if (out_ty == .pred) .u32 else out_ty;
    if (st_ty == .f16) {
        k.store(.f16, kir.global(O, 16), r(k.op2(.shl, .u32, r(t), u(1))), r(res));
    } else k.store(st_ty, kir.global(O, 32), r(off), r(res));
}

/// The interpreter's and the emulated RTX's outputs of `k` on X.in.
fn runBoth(caps: gpu.Caps, k: *kir.Kernel, groups: [3]u32, params: []const u32, out_bytes: usize, emu_out: []u8, opts: kir_sm120.Options) !void {
    try k.finish();
    // the interpreter
    var iw = gpu.Work.init(&X.iwork);
    var trap: interp.Trap = .{};
    var ina: [3][NT]u32 = X.in;
    @memset(std.mem.sliceAsBytes(&X.ref), 0);
    const bindings = [_][]u8{ std.mem.sliceAsBytes(&ina[0]), std.mem.sliceAsBytes(&ina[1]), std.mem.sliceAsBytes(&ina[2]), std.mem.sliceAsBytes(&X.ref)[0..out_bytes] };
    _ = interp.runKernel(k, caps, groups, bindings[0..k.bindings], params, &iw, &trap) catch |e| {
        std.debug.print("interp: {s} at {d} ({s})\n", .{ @errorName(e), trap.pc, @tagName(trap.what) });
        return e;
    };
    // the emulated RTX
    const d = freshEmu();
    const bin = kir_sm120.compileIn(k, caps, &T.st, &T.code, opts) catch |e| {
        std.debug.print("compile {s}: {s}\n", .{ k.name, @errorName(e) });
        return e;
    };
    const prog = try d.load(&bin);
    var bufs: [4]gpu.Buffer = undefined;
    for (0..3) |j| {
        bufs[j] = try d.alloc(NT * 4, .upload);
        @memcpy(bufs[j].cpu[0 .. NT * 4], std.mem.sliceAsBytes(&X.in[j]));
        d.toDevice(bufs[j], 0, NT * 4);
    }
    bufs[3] = try d.alloc(@max(out_bytes, 16), .host);
    @memset(bufs[3].cpu, 0);
    d.toDevice(bufs[3], 0, bufs[3].bytes);
    const used: []const gpu.Buffer = if (k.bindings == 4) &bufs else bufs[0..k.bindings];
    runWait(d, &.{.{ .prog = &prog, .groups = groups, .buffers = used, .params = params }}) catch |e| {
        var buf: [96 * 1024]u8 = undefined;
        std.debug.print("{s}\n", .{kir_sm120.compileText(k, caps, &T.st, opts) catch &buf});
        return e;
    };
    d.fromDevice(bufs[3], 0, out_bytes);
    @memcpy(emu_out[0..out_bytes], bufs[3].cpu[0..out_bytes]);
    X.cases += 1;
}

fn isNan32(x: u32) bool {
    return x & 0x7fff_ffff > 0x7f80_0000;
}

fn runCase(caps: gpu.Caps, cs: OpCase) !void {
    var k = newKernel(@tagName(cs.op), .{ 64, 1, 1 });
    buildCase(&k, cs);
    var got: [NT * 4]u8 align(4) = undefined;
    const half = k.tys[@intFromEnum(k.code()[k.n - 1].b.reg)] == .f16;
    const bytes: usize = if (half) NT * 2 else NT * 4;
    try runBoth(caps, &k, .{ 2, 1, 1 }, &.{}, bytes, &got, .{});
    var bad: usize = 0;
    const words: usize = if (half) NT / 2 else NT;
    const g32: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, got[0 .. words * 4]));
    for (0..words) |i| {
        const want = X.ref[i];
        const have = g32[i];
        if (want == have) continue;
        const float_out = (!half and cs.ty == .f32 and cs.op != .cvt) or (cs.op == .cvt and @as(kir.Cvt, @bitCast(cs.aux)).to == .f32);
        if (float_out and isNan32(want) and isNan32(have)) continue;
        if (half) {
            // (two halves a word: NaNs as NaNs)
            var ok = true;
            for (0..2) |h| {
                const wv: u16 = @truncate(want >> @intCast(16 * h));
                const hv: u16 = @truncate(have >> @intCast(16 * h));
                if (wv != hv and !(wv & 0x7fff > 0x7c00 and hv & 0x7fff > 0x7c00)) ok = false;
            }
            if (ok) continue;
        }
        if (cs.tol) |tol| {
            const wf: f64 = @as(f32, @bitCast(want));
            const hf: f64 = @as(f32, @bitCast(have));
            if (std.math.isInf(wf) and wf == hf) continue;
            const absolute = cs.op == .fsin or cs.op == .fcos;
            if (@abs(wf - hf) <= tol * (if (absolute) 1.0 else @max(@abs(wf), 1e-30))) continue;
            // (the SFU flushes denormals, in and out; the interpreter's
            // approximations do not)
            if (@abs(wf) < 1.2e-38 and @abs(hf) < 1.2e-38) continue;
            const ax = X.in[0][i] & 0x7fff_ffff;
            if (ax != 0 and ax < 0x0080_0000) continue;
        }
        if (bad < 4) std.debug.print("{s} ({s}, aux {x}) lane {d}: a {x} b {x} c {x}: interp {x}, RTX {x}\n", .{ @tagName(cs.op), @tagName(cs.ty), cs.aux, i, X.in[0][i], X.in[1][i], X.in[2][i], want, have });
        bad += 1;
    }
    if (bad != 0) {
        std.debug.print("{s}\n", .{try kir_sm120.compileText(&k, caps, &T.st, .{})});
        return error.TestUnexpectedResult;
    }
}

fn cvtAux(from: kir.Ty, to: kir.Ty, round: kir.Round) u32 {
    return @bitCast(kir.Cvt{ .from = from, .to = to, .round = round });
}

test "every integer op equals the interpreter (registers and immediates in each slot)" {
    try intOps();
}

fn intOps() !void {
    for ([_]bool{ false, true }) |flush| {
        const caps = caseCaps(flush);
        fillInts(0x1234);
        const int_ops = [_]kir.Op{ .iadd, .isub, .imul, .imulhi, .imin, .imax, .@"and", .@"or", .xor, .shl, .shr };
        for ([_]kir.Ty{ .u32, .i32 }) |ty| {
            for (int_ops) |op| {
                try runCase(caps, .{ .op = op, .ty = ty });
                try runCase(caps, .{ .op = op, .ty = ty, .b = .reg });
                try runCase(caps, .{ .op = op, .ty = ty, .b = .{ .imm = 0xffff_fff3 } });
                try runCase(caps, .{ .op = op, .ty = ty, .b = .{ .imm = 37 } });
                try runCase(caps, .{ .op = op, .ty = ty, .a = .{ .imm = 0x8000_0005 }, .b = .reg });
            }
            try runCase(caps, .{ .op = .imad, .ty = ty, .b = .reg, .c = .reg });
            try runCase(caps, .{ .op = .imad, .ty = ty, .b = .{ .imm = 0x10000 }, .c = .reg });
            try runCase(caps, .{ .op = .imad, .ty = ty, .b = .reg, .c = .{ .imm = 0x7fff_fff0 } });
            try runCase(caps, .{ .op = .imad, .ty = ty, .b = .{ .imm = 3 }, .c = .{ .imm = 5 } });
            try runCase(caps, .{ .op = .ineg, .ty = ty });
            try runCase(caps, .{ .op = .not, .ty = ty });
            try runCase(caps, .{ .op = .mov, .ty = ty });
            for ([_]u32{ 0, 1, 8, 13, 16, 24, 31, 32 }) |off| {
                for ([_]u32{ 0, 1, 5, 8, 16, 31, 32, 40 }) |len| try runCase(caps, .{ .op = .bfe, .ty = ty, .b = .{ .imm = off }, .c = .{ .imm = len } });
            }
            try runCase(caps, .{ .op = .bfe, .ty = ty, .b = .reg, .c = .reg });
            try runCase(caps, .{ .op = .bfe, .ty = ty, .b = .reg, .c = .{ .imm = 7 } });
            try runCase(caps, .{ .op = .sel, .ty = ty, .b = .reg, .c = .reg });
            try runCase(caps, .{ .op = .sel, .ty = ty, .a = .{ .imm = 77 }, .b = .reg, .c = .reg });
            try runCase(caps, .{ .op = .sel, .ty = ty, .a = .reg, .b = .{ .imm = 99 }, .c = .reg });
            try runCase(caps, .{ .op = .sel, .ty = ty, .a = .{ .imm = 1 }, .b = .{ .imm = 2 }, .c = .reg });
            for (0..6) |cmp| {
                try runCase(caps, .{ .op = .icmp, .ty = ty, .aux = @intCast(cmp), .b = .reg });
                try runCase(caps, .{ .op = .icmp, .ty = ty, .aux = @intCast(cmp), .b = .{ .imm = 0x8000_0000 } });
                try runCase(caps, .{ .op = .icmp, .ty = ty, .aux = @intCast(cmp), .a = .{ .imm = 31 }, .b = .reg });
            }
            for (0..3) |m| {
                try runCase(caps, .{ .op = .dot4, .ty = ty, .aux = @intCast(m), .b = .reg, .c = .reg });
                try runCase(caps, .{ .op = .dot4, .ty = ty, .aux = @intCast(m), .b = .{ .imm = 0x80ff_7f01 }, .c = .{ .imm = 0x1234_5678 } });
            }
        }
        try runCase(caps, .{ .op = .iabs, .ty = .i32 });
        // predicates
        for ([_]kir.Op{ .pand, .por }) |op| {
            try runCase(caps, .{ .op = op, .ty = .pred, .a = .pred, .b = .pred });
            try runCase(caps, .{ .op = op, .ty = .pred, .a = .pred, .b = .{ .imm = 1 } });
            try runCase(caps, .{ .op = op, .ty = .pred, .a = .pred, .b = .{ .imm = 0 } });
        }
        try runCase(caps, .{ .op = .pnot, .ty = .pred, .a = .pred });
        try runCase(caps, .{ .op = .mov, .ty = .pred, .a = .pred });
        try runCase(caps, .{ .op = .sel, .ty = .pred, .a = .pred, .b = .pred, .c = .reg });
    }
    std.debug.print("integer ops: {d} kernels\n", .{X.cases});
}

test "every float op equals the interpreter, denormals kept and flushed" {
    try floatOps();
}

fn floatOps() !void {
    for ([_]bool{ false, true }) |flush| {
        const caps = caseCaps(flush);
        fillFloats(0x51ce);
        for ([_]kir.Op{ .fadd, .fsub, .fmul, .fmin, .fmax }) |op| {
            try runCase(caps, .{ .op = op, .ty = .f32, .b = .reg });
            try runCase(caps, .{ .op = op, .ty = .f32, .b = .{ .imm = 0x3fc0_0000 } });
            try runCase(caps, .{ .op = op, .ty = .f32, .b = .{ .imm = 0x8000_0000 } });
            try runCase(caps, .{ .op = op, .ty = .f32, .b = .{ .imm = 0x0000_0003 } });
            try runCase(caps, .{ .op = op, .ty = .f32, .a = .{ .imm = 0xc0a0_0000 }, .b = .reg });
        }
        for ([_]kir.Op{ .ffma, .fmad }) |op| {
            try runCase(caps, .{ .op = op, .ty = .f32, .b = .reg, .c = .reg });
            try runCase(caps, .{ .op = op, .ty = .f32, .b = .{ .imm = 0xbf80_0000 }, .c = .reg });
            try runCase(caps, .{ .op = op, .ty = .f32, .b = .reg, .c = .{ .imm = 0x3400_0000 } });
            try runCase(caps, .{ .op = op, .ty = .f32, .b = .{ .imm = 0x4000_0000 }, .c = .{ .imm = 0x0000_0001 } });
        }
        for ([_]kir.Op{ .fabs, .fneg, .ffloor, .fceil, .ftrunc, .frne, .mov }) |op| try runCase(caps, .{ .op = op, .ty = .f32 });
        try runCase(caps, .{ .op = .sel, .ty = .f32, .b = .reg, .c = .reg });
        for (0..6) |cmp| {
            try runCase(caps, .{ .op = .fcmp, .ty = .f32, .aux = @intCast(cmp), .b = .reg });
            try runCase(caps, .{ .op = .fcmp, .ty = .f32, .aux = @intCast(cmp), .b = .{ .imm = 0x0000_0001 } });
            try runCase(caps, .{ .op = .fcmp, .ty = .f32, .aux = @intCast(cmp), .a = .{ .imm = 0x7fc0_0000 }, .b = .reg });
        }
        // the approximate ops: within 2^-21 relative (the emulator's SFU is
        // exact to f64; the hardware's bounds are docs/GPU.md's)
        for ([_]kir.Op{ .frcp, .frsq, .fexp2, .flog2 }) |op| try runCase(caps, .{ .op = op, .ty = .f32, .tol = 1.0 / 2097152.0 });
    }
    std.debug.print("float ops: {d} kernels so far\n", .{X.cases});
}

test "fsin and fcos within their bounds" {
    try sinCos();
}

fn sinCos() !void {
    const caps = caseCaps(false);
    var s: u32 = 9;
    for (0..3) |j| {
        for (0..NT) |i| X.in[j][i] = @bitCast((@as(f32, @floatFromInt(lcg(&s) >> 8)) / 16777216.0 - 0.5) * 20.0);
    }
    for ([_]kir.Op{ .fsin, .fcos }) |op| try runCase(caps, .{ .op = op, .ty = .f32, .tol = 1.0 / 65536.0 });
}

test "every conversion equals the interpreter, in each rounding" {
    try conversions();
}

fn conversions() !void {
    for ([_]bool{ false, true }) |flush| {
        const caps = caseCaps(flush);
        const tys = [_]kir.Ty{ .u32, .i32, .f32, .f16 };
        for (tys) |from| {
            for (tys) |to| {
                const c0 = kir.Cvt{ .from = from, .to = to, .round = .rne };
                // (the pairs the verifier takes)
                if (from == to) continue;
                if ((from == .u32 or from == .i32) and to == .f16) continue;
                if (from == .f16 and (to == .u32 or to == .i32)) continue;
                _ = c0;
                for ([_]kir.Round{ .rne, .rz, .rd, .ru }) |rd| {
                    if (from == .f32 or from == .f16) fillFloats(0x77 + @intFromEnum(rd)) else fillInts(0x99 + @intFromEnum(rd));
                    if (from == .f32 and (to == .u32 or to == .i32)) {
                        // (and the values around the integers' limits)
                        for ([_]u32{ 0x4f00_0000, 0x4eff_ffff, 0xcf00_0000, 0xcf00_0001, 0x4f80_0000, 0x4f7f_ffff, 0xbf00_0000, 0x3f00_0000, 0xbfc0_0000, 0x3fc0_0000 }, 0..) |v, i| X.in[0][60 + i] = v;
                    }
                    try runCase(caps, .{ .op = .cvt, .ty = to, .aux = cvtAux(from, to, rd), .in_ty = from });
                }
            }
        }
    }
}

test "fdiv and fsqrt bit-exact: kir.expandDiv's fused path, sqrt native and expanded, denormals kept and flushed" {
    try divSqrt();
}

fn divSqrt() !void {
    var s: u32 = 0xd1;
    for ([_]bool{ false, true }) |flush| {
        const caps = caseCaps(flush);
        for (0..12) |round| {
            fillFloats(0x2000 + @as(u32, @intCast(round)));
            // (random magnitudes over the whole range in later rounds)
            if (round >= 4) {
                for (0..3) |j| {
                    for (32..NT) |i| X.in[j][i] = lcg(&s) & if (round % 2 == 0) @as(u32, 0x7fff_ffff) else 0xffff_ffff;
                }
            }
            try runCase(caps, .{ .op = .fdiv, .ty = .f32, .b = .reg });
            try runCase(caps, .{ .op = .fsqrt, .ty = .f32 });
            var k = newKernel("fsqrt-expanded", .{ 64, 1, 1 });
            buildCase(&k, .{ .op = .fsqrt, .ty = .f32 });
            var got: [NT * 4]u8 align(4) = undefined;
            try runBoth(caps, &k, .{ 2, 1, 1 }, &.{}, NT * 4, &got, .{ .native_sqrt = false });
            const g32: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, &got));
            for (0..NT) |i| {
                if (X.ref[i] != g32[i] and !(isNan32(X.ref[i]) and isNan32(g32[i]))) {
                    std.debug.print("expanded fsqrt({x}): interp {x}, RTX {x}\n", .{ X.in[0][i], X.ref[i], g32[i] });
                    return error.TestUnexpectedResult;
                }
            }
        }
        try runCase(caps, .{ .op = .fdiv, .ty = .f32, .b = .{ .imm = 0x4040_0000 } });
        try runCase(caps, .{ .op = .fdiv, .ty = .f32, .a = .{ .imm = 0x3f80_0000 }, .b = .reg });
    }
}

/// `k` on both, every output word the same (or only those `pick` says).
fn same(caps: gpu.Caps, k: *kir.Kernel, groups: [3]u32, params: []const u32, out_words: usize, pick: ?[]const usize) !void {
    return sameWith(caps, k, groups, params, out_words, pick, .{});
}

fn sameWith(caps: gpu.Caps, k: *kir.Kernel, groups: [3]u32, params: []const u32, out_words: usize, pick: ?[]const usize, opts: kir_sm120.Options) !void {
    var got: [16 * NT * 4]u8 align(4) = undefined;
    try runBoth(caps, k, groups, params, out_words * 4, &got, opts);
    const g32: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, got[0 .. out_words * 4]));
    var bad: usize = 0;
    if (pick) |idx| {
        for (idx) |i| {
            if (X.ref[i] != g32[i]) {
                if (bad < 6) std.debug.print("{s} word {d}: interp {x}, RTX {x}\n", .{ k.name, i, X.ref[i], g32[i] });
                bad += 1;
            }
        }
    } else for (0..out_words) |i| {
        if (X.ref[i] != g32[i]) {
            if (bad < 6) std.debug.print("{s} word {d}: interp {x}, RTX {x}\n", .{ k.name, i, X.ref[i], g32[i] });
            bad += 1;
        }
    }
    if (bad != 0) {
        std.debug.print("{s}\n", .{try kir_sm120.compileText(k, caps, &T.st, .{})});
        return error.TestUnexpectedResult;
    }
}

fn lin(k: *kir.Kernel) kir.V {
    return k.op3(.imad, .u32, r(k.gid(0)), u(64), r(k.tid(0)));
}

test "memory: 8- to 128-bit loads and stores, signed, global and shared, immediate and register addresses" {
    try memoryForms();
}

fn memoryForms() !void {
    const caps = caseCaps(false);
    fillInts(0x3e3);
    var k = newKernel("memory", .{ 64, 1, 1 });
    const A = k.binding();
    const Bb = k.binding();
    _ = k.binding();
    const O = k.binding();
    const t = lin(&k);
    const tid = k.tid(0);
    var m8 = kir.global(A, 8);
    const b8 = k.load(.u32, m8, r(k.op2(.iadd, .u32, r(t), u(3))));
    m8.signed = true;
    const s8 = k.load(.i32, m8, r(k.op2(.@"and", .u32, r(k.op2(.imul, .u32, r(t), u(5))), u(511))));
    var m16 = kir.global(A, 16);
    const h16 = k.load(.u32, m16, r(k.op2(.shl, .u32, r(t), u(1))));
    m16.signed = true;
    m16.imm = 6;
    const s16 = k.load(.i32, m16, r(k.op2(.shl, .u32, r(t), u(1))));
    const v2 = k.load(.u32, kir.global(Bb, 64), r(k.op2(.@"and", .u32, r(k.op2(.shl, .u32, r(t), u(3))), u(0x1f8))));
    const v4 = k.load(.u32, kir.global(Bb, 128), r(k.op2(.@"and", .u32, r(k.op2(.shl, .u32, r(t), u(4))), u(0x1f0))));
    const f16v = k.load(.f16, kir.global(A, 16), u(10));
    const ob = k.op2(.shl, .u32, r(t), u(5));
    k.store(.i32, kir.global(O, 32), r(ob), r(s8));
    var m = kir.global(O, 16);
    m.imm = 4;
    k.store(.u32, m, r(ob), r(h16));
    m = kir.global(O, 8);
    m.imm = 6;
    k.store(.u32, m, r(ob), r(b8));
    m = kir.global(O, 8);
    m.imm = 7;
    k.store(.u32, m, r(ob), r(s16));
    m = kir.global(O, 64);
    m.imm = 8;
    k.store(.u32, m, r(ob), r(v2));
    m = kir.global(O, 128);
    m.imm = 16;
    k.store(.u32, m, r(ob), r(v4));
    // shared: each thread's quad at 16 tid, the neighbour's read back, its
    // bytes and halves too
    k.shared_bytes = 64 * 16 + 16;
    const st16 = k.op2(.shl, .u32, r(tid), u(4));
    k.store(.u32, kir.shared(128), r(st16), r(v4));
    var sm = kir.shared(16);
    sm.imm = 64 * 16;
    k.ifp(r(k.cmp(.u32, .eq, r(tid), u(0))));
    k.store(.f16, sm, u(0), r(f16v));
    k.endif();
    k.barrier();
    const nb = k.op2(.shl, .u32, r(k.op2(.xor, .u32, r(tid), u(1))), u(4));
    const w4 = k.load(.u32, kir.shared(128), r(nb));
    var sb = kir.shared(8);
    sb.signed = true;
    sb.imm = 5;
    const sbyte = k.load(.i32, sb, r(nb));
    var sh = kir.shared(16);
    sh.imm = 10;
    const shalf = k.load(.u32, sh, r(nb));
    var shf = kir.shared(16);
    shf.imm = 64 * 16;
    const f16b = k.load(.f16, shf, u(0));
    const f32b = k.cvt(.f16, .f32, .rne, r(f16b));
    // O's second and third regions: the neighbour's quad; the signed
    // byte, the half and the f16 as f32
    const ob2 = k.op2(.iadd, .u32, r(k.op2(.shl, .u32, r(t), u(4))), u(32 * NT));
    k.store(.u32, kir.global(O, 128), r(ob2), r(w4));
    const ob3 = k.op2(.iadd, .u32, r(ob2), u(16 * NT));
    k.store(.i32, kir.global(O, 32), r(ob3), r(sbyte));
    m = kir.global(O, 32);
    m.imm = 4;
    k.store(.u32, m, r(ob3), r(shalf));
    m.imm = 8;
    k.store(.f32, m, r(ob3), r(f32b));
    try same(caps, &k, .{ 2, 1, 1 }, &.{}, 16 * NT, null);
}

test "atomics, barriers, shuffles, votes" {
    try atomicsWarp();
}

fn atomicsWarp() !void {
    const caps = caseCaps(false);
    fillInts(0xa70);
    {
        // global and shared atomics: the final words (the old values depend on
        // the order lanes run in, and are not compared)
        var k = newKernel("atomics", .{ 64, 1, 1 });
        const A = k.binding();
        _ = k.binding();
        _ = k.binding();
        const O = k.binding();
        k.shared_bytes = 16;
        const t = lin(&k);
        const tid = k.tid(0);
        const x = k.load(.u32, kir.global(A, 32), r(k.op2(.shl, .u32, r(t), u(2))));
        const g = kir.global(O, 32);
        _ = k.atomic(.u32, .add, g, u(0), r(x));
        var g4 = g;
        g4.imm = 4;
        _ = k.atomic(.u32, .min, g4, u(0), r(x));
        _ = k.atomic(.i32, .max, g, u(8), r(x));
        _ = k.atomic(.i32, .min, g, u(12), r(x));
        _ = k.atomic(.u32, .xchg, g, u(16), r(x));
        // (thread 0 sets the shared words)
        const first = k.cmp(.u32, .eq, r(tid), u(0));
        k.ifp(r(first));
        k.store(.u32, kir.shared(32), u(0), u(0));
        k.store(.u32, kir.shared(32), u(4), u(0xffff_ffff));
        k.store(.u32, kir.shared(32), u(8), u(0x8000_0000));
        k.endif();
        k.barrier();
        _ = k.atomic(.u32, .add, kir.shared(32), u(0), r(x));
        _ = k.atomic(.u32, .min, kir.shared(32), u(4), r(x));
        _ = k.atomic(.i32, .max, kir.shared(32), u(8), r(x));
        _ = k.atomic(.u32, .xchg, kir.shared(32), u(12), r(tid));
        k.barrier();
        k.ifp(r(first));
        const ob = k.op2(.iadd, .u32, r(k.op2(.shl, .u32, r(k.gid(0)), u(4))), u(32));
        const s0 = k.load(.u32, kir.shared(128), u(0));
        k.store(.u32, kir.global(O, 128), r(ob), r(s0));
        k.endif();
        // (O starts zeroed: min's starting 0 stays; give it a start)
        try same(caps, &k, .{ 2, 1, 1 }, &.{}, 16, &.{ 0, 1, 2, 3, 8, 9, 10, 12, 13, 14 });
    }
    {
        // shuffles in each mode, lanes as immediates and registers; votes
        var k = newKernel("warp", .{ 64, 1, 1 });
        const A = k.binding();
        const Bb = k.binding();
        _ = k.binding();
        const O = k.binding();
        const t = lin(&k);
        const off = k.op2(.shl, .u32, r(t), u(2));
        const x = k.load(.u32, kir.global(A, 32), r(off));
        const y = k.load(.u32, kir.global(Bb, 32), r(off));
        const ob = k.op2(.shl, .u32, r(t), u(5));
        var vals: [8]kir.V = undefined;
        vals[0] = k.shfl(.u32, .idx, r(x), r(y));
        vals[1] = k.shfl(.u32, .idx, r(x), u(5));
        vals[2] = k.shfl(.u32, .xor, r(x), u(1));
        vals[3] = k.shfl(.u32, .xor, r(x), r(k.op2(.@"and", .u32, r(y), u(31))));
        vals[4] = k.shfl(.u32, .up, r(x), u(3));
        vals[5] = k.shfl(.u32, .down, r(x), u(7));
        vals[6] = k.shfl(.f32, .down, r(k.load(.f32, kir.global(A, 32), r(off))), r(k.op2(.@"and", .u32, r(y), u(15))));
        const p = k.cmp(.u32, .ne, r(k.op2(.@"and", .u32, r(x), u(1))), u(0));
        const q = k.cmp(.u32, .lt, r(k.lane()), u(31));
        const any = k.vote(.any, r(p));
        const all = k.vote(.all, r(q));
        vals[7] = k.op2(.iadd, .u32, r(k.sel(.u32, r(any), u(1), u(0))), r(k.sel(.u32, r(all), u(2), u(0))));
        for (vals, 0..) |v, j| {
            var m = kir.global(O, 32);
            m.imm = @intCast(4 * j);
            k.store(if (j == 6) .f32 else .u32, m, r(ob), r(v));
        }
        try same(caps, &k, .{ 2, 1, 1 }, &.{}, 8 * NT, null);
    }
}

test "atomics and, or, xor and compare-and-swap (CAS loops, global and shared); ballots" {
    try casBallots();
}

fn casBallots() !void {
    const caps = caseCaps(false);
    fillInts(0xca5);
    var k = newKernel("cas", .{ 64, 1, 1 });
    const A = k.binding();
    const Bb = k.binding();
    _ = k.binding();
    const O = k.binding();
    k.shared_bytes = 16;
    const t = lin(&k);
    const tid = k.tid(0);
    const off = k.op2(.shl, .u32, r(t), u(2));
    const x = k.load(.u32, kir.global(A, 32), r(off));
    const y = k.load(.u32, kir.global(Bb, 32), r(off));
    const g = kir.global(O, 32);
    _ = k.atomic(.u32, .@"or", g, u(0), r(x));
    _ = k.atomic(.u32, .xor, g, u(4), r(x));
    // (thread 0 sets the shared words: and's all ones)
    const first = k.cmp(.u32, .eq, r(tid), u(0));
    k.ifp(r(first));
    k.store(.u32, kir.shared(32), u(0), u(0xffff_ffff));
    k.store(.u32, kir.shared(32), u(4), u(0));
    k.store(.u32, kir.shared(32), u(8), u(0));
    k.store(.u32, kir.shared(32), u(12), u(0));
    k.endif();
    k.barrier();
    _ = k.atomic(.u32, .@"and", kir.shared(32), u(0), r(x));
    _ = k.atomic(.u32, .@"or", kir.shared(32), u(4), r(y));
    _ = k.atomic(.u32, .xor, kir.shared(32), u(8), r(y));
    // an increment by compare-and-swap, every lane contending (the
    // returned word is the next guess)
    for ([_]kir.Mem{ g, kir.shared(32) }, [_]u32{ 8, 12 }) |m, at| {
        const exp = k.mov(.u32, u(0));
        k.loop();
        const got = k.cas(.u32, m, u(at), r(exp), r(k.op2(.iadd, .u32, r(exp), u(1))));
        k.brk(r(k.cmp(.u32, .eq, r(got), r(exp))));
        k.set(exp, .mov, r(got), kir.no, kir.no);
        k.endloop();
    }
    k.barrier();
    k.ifp(r(first));
    const ob = k.op2(.iadd, .u32, r(k.op2(.shl, .u32, r(k.gid(0)), u(4))), u(16));
    const s0 = k.load(.u32, kir.shared(128), u(0));
    k.store(.u32, kir.global(O, 128), r(ob), r(s0));
    k.endif();
    // each lane's own word: stored, then swapped where it matches (odd
    // lanes) and kept (even ones); the old word returned
    var own = kir.global(O, 32);
    own.imm = 64;
    k.store(.u32, own, r(off), r(x));
    const odd = k.cmp(.u32, .ne, r(k.op2(.@"and", .u32, r(t), u(1))), u(0));
    const want = k.sel(.u32, r(odd), r(x), r(k.op2(.iadd, .u32, r(x), u(1))));
    const old = k.cas(.u32, own, r(off), r(want), r(y));
    var m = kir.global(O, 32);
    m.imm = 64 + 4 * NT;
    k.store(.u32, m, r(off), r(old));
    // ballots: the whole warp, the second word (none on a warp of 32), and
    // in a divergent if
    const p = k.cmp(.u32, .ne, r(k.op2(.@"and", .u32, r(x), u(1))), u(0));
    m.imm = 64 + 8 * NT;
    k.store(.u32, m, r(off), r(k.ballot(r(p), 0)));
    m.imm = 64 + 12 * NT;
    k.store(.u32, m, r(off), r(k.ballot(r(p), 1)));
    k.ifp(r(k.cmp(.u32, .ne, r(k.op2(.@"and", .u32, r(y), u(2))), u(0))));
    m.imm = 64 + 16 * NT;
    k.store(.u32, m, r(off), r(k.ballot(r(p), 0)));
    k.endif();
    try same(caps, &k, .{ 2, 1, 1 }, &.{}, 16 + 5 * NT, null);
    try std.testing.expectEqual(@as(u32, 2 * 64), X.ref[2]);
    try std.testing.expectEqual(@as(u32, 64), X.ref[4 + 3]);
}

test "control flow: divergent ifs, loops with brk and cont, nesting, an early ret" {
    try controlFlow();
}

fn controlFlow() !void {
    for ([_]bool{ false, true }) |flush| {
        const caps = caseCaps(flush);
        fillInts(0xc0f);
        var k = newKernel("flow", .{ 64, 1, 1 });
        const A = k.binding();
        const Bb = k.binding();
        _ = k.binding();
        const O = k.binding();
        const t = lin(&k);
        const off = k.op2(.shl, .u32, r(t), u(2));
        const x = k.load(.u32, kir.global(A, 32), r(off));
        const y = k.load(.u32, kir.global(Bb, 32), r(off));
        const acc = k.mov(.u32, u(0));
        const i = k.mov(.u32, u(0));
        const n = k.op2(.@"and", .u32, r(x), u(15));
        // a loop whose trip count differs by lane, an if/else in it, a cont
        k.loop();
        {
            k.brk(r(k.cmp(.u32, .ge, r(i), r(n))));
            k.set(i, .iadd, r(i), u(1), no);
            const odd = k.cmp(.u32, .ne, r(k.op2(.@"and", .u32, r(i), u(1))), u(0));
            k.ifp(r(odd));
            k.set(acc, .imad, r(i), u(3), r(acc));
            k.els();
            k.set(acc, .xor, r(acc), r(k.op2(.shl, .u32, r(i), u(4))), no);
            // (a nested if with a long body: branched)
            const big = k.cmp(.u32, .gt, r(y), u(0x8000_0000));
            k.ifp(r(big));
            var z = k.op2(.imul, .u32, r(acc), r(y));
            for (0..8) |j| z = k.op2(.iadd, .u32, r(z), r(k.op2(.shr, .u32, r(z), u(@intCast(j + 1)))));
            k.set(acc, .mov, r(z), no, no);
            k.endif();
            k.endif();
            const skip = k.cmp(.u32, .eq, r(k.op2(.@"and", .u32, r(i), u(3))), u(2));
            k.cont(r(skip));
            k.set(acc, .iadd, r(acc), u(100), no);
        }
        k.endloop();
        // nested loops, the inner one's trip count by lane
        const s = k.mov(.u32, u(0));
        const a = k.mov(.u32, u(0));
        k.loop();
        {
            const b = k.mov(.u32, u(0));
            k.loop();
            {
                k.set(s, .iadd, r(s), r(k.op2(.imul, .u32, r(a), r(b))), no);
                k.set(b, .iadd, r(b), u(1), no);
                k.brk(r(k.cmp(.u32, .gt, r(b), r(k.op2(.@"and", .u32, r(y), u(7))))));
            }
            k.endloop();
            k.set(a, .iadd, r(a), u(1), no);
            k.brk(r(k.cmp(.u32, .ge, r(a), u(4))));
        }
        k.endloop();
        const ob = k.op2(.shl, .u32, r(t), u(3));
        k.store(.u32, kir.global(O, 32), r(ob), r(acc));
        var m = kir.global(O, 32);
        m.imm = 4;
        k.store(.u32, m, r(ob), r(s));
        // an early return for some lanes after their first store
        const early = k.cmp(.u32, .lt, r(k.op2(.@"and", .u32, r(x), u(0xff))), u(0x40));
        k.ifp(r(early));
        k.ret();
        k.endif();
        // (a float tail: some ifs on float compares)
        const f = k.cvt(.u32, .f32, .rne, r(acc));
        const g = k.op2(.fmul, .f32, r(f), kir.f(0.5));
        const fp = k.cmp(.f32, .lt, r(g), kir.f(1000.0));
        const h = k.sel(.f32, r(fp), r(g), r(k.op1(.fneg, .f32, r(g))));
        m.imm = 4;
        k.store(.f32, m, r(ob), r(h));
        try same(caps, &k, .{ 2, 1, 1 }, &.{}, 2 * NT, null);
    }
}

test "copies dropped where nothing between needs them (kir_sm120.forward), kept where a value they hold is overwritten first: a swap, a snapshot, a copy across a loop" {
    const caps = caseCaps(false);
    fillInts(0xc09);
    var k = newKernel("copies", .{ 64, 1, 1 });
    const A = k.binding();
    const Bb = k.binding();
    _ = k.binding();
    const O = k.binding();
    const t = lin(&k);
    const off = k.op2(.shl, .u32, r(t), u(2));
    const a = k.reg(.u32);
    const b = k.reg(.u32);
    k.set(a, .mov, r(k.load(.u32, kir.global(A, 32), r(off))), no, no);
    k.set(b, .mov, r(k.load(.u32, kir.global(Bb, 32), r(off))), no, no);
    // a swap, as DXBC writes `iadd r0.xy, r0.yx, l(1, 2)`: each value
    // computed before either copy (forwarding the first would clobber a
    // before the second reads it)
    const ta = k.op2(.iadd, .u32, r(b), u(1));
    const tb = k.op2(.iadd, .u32, r(a), u(2));
    k.set(a, .mov, r(ta), no, no);
    k.set(b, .mov, r(tb), no, no);
    // a snapshot of a, then a written, then the snapshot read
    const snap = k.mov(.u32, r(a));
    k.set(a, .imul, r(a), u(3), no);
    const mix = k.op2(.xor, .u32, r(snap), r(a));
    // a float result copied into a typeless register (forwarded)
    const fr = k.reg(.u32);
    k.set(fr, .mov, r(k.op2(.fmul, .f32, r(k.cvt(.u32, .f32, .rne, r(b))), kir.f(0.5))), no, no);
    // a copy made before a loop and read after it, its source changed in it
    const before = k.mov(.u32, r(b));
    const i = k.mov(.u32, u(0));
    k.loop();
    {
        k.set(b, .iadd, r(b), r(i), no);
        k.set(i, .iadd, r(i), u(1), no);
        k.brk(r(k.cmp(.u32, .ge, r(i), r(k.op2(.@"and", .u32, r(a), u(7))))));
    }
    k.endloop();
    const ob = k.op2(.shl, .u32, r(t), u(3));
    k.store(.u32, kir.global(O, 32), r(ob), r(k.op2(.iadd, .u32, r(mix), r(fr))));
    var m = kir.global(O, 32);
    m.imm = 4;
    k.store(.u32, m, r(ob), r(k.op2(.xor, .u32, r(before), r(b))));
    try same(caps, &k, .{ 2, 1, 1 }, &.{}, 2 * NT, null);
}

test "a register reused in a stretch (kir_sm120.rename) and the same computation again (kir_sm120.cse): taps through one register, repeats kept apart where an operand or the first result was written between" {
    const caps = caseCaps(false);
    fillInts(0x5e1);
    var k = newKernel("reuse", .{ 64, 1, 1 });
    const A = k.binding();
    const Bb = k.binding();
    _ = k.binding();
    const O = k.binding();
    const t = lin(&k);
    const off = k.op2(.shl, .u32, r(t), u(2));
    // a shadow map's taps as DXBC writes them: one register the tap's
    // address, then its value, then the next tap's address; the sum in
    // one register too
    const x = k.reg(.u32);
    const sum = k.reg(.u32);
    k.set(sum, .mov, u(0), no, no);
    for (0..6) |tap| {
        k.set(x, .iadd, r(off), u(@intCast(tap * 4)), no);
        k.set(x, .@"and", r(x), u(0xff), no);
        k.set(x, .mov, r(k.load(.u32, kir.global(A, 32), r(x))), no, no);
        // (the same level-like work each tap, through copies)
        const c0 = k.mov(.u32, u(7));
        const c1 = k.mov(.u32, r(c0));
        const lvl = k.op2(.imax, .u32, r(k.op2(.imin, .u32, r(c1), r(k.load(.u32, kir.global(Bb, 32), u(16))))), u(1));
        k.set(sum, .iadd, r(sum), r(k.op2(.xor, .u32, r(x), r(lvl))), no);
    }
    // the same op twice with an operand written between: two values
    const y = k.mov(.u32, r(sum));
    const p1 = k.op2(.imul, .u32, r(y), u(3));
    k.set(y, .iadd, r(y), u(5), no);
    const p2 = k.op2(.imul, .u32, r(y), u(3));
    // the same op twice with the first's result written between
    const q = k.op2(.@"or", .u32, r(sum), u(0x30));
    const keep = k.mov(.u32, r(q));
    k.set(q, .iadd, r(q), u(1), no);
    const q2 = k.op2(.@"or", .u32, r(sum), u(0x30));
    // a register read and written by one op, again and again, then read
    // after a loop that changes it
    const z = k.mov(.u32, r(t));
    for (0..4) |_| k.set(z, .imad, r(z), u(5), u(3));
    const i = k.mov(.u32, u(0));
    k.loop();
    {
        k.set(z, .xor, r(z), r(i), no);
        k.set(i, .iadd, r(i), u(1), no);
        k.brk(r(k.cmp(.u32, .ge, r(i), u(3))));
    }
    k.endloop();
    const ob = k.op2(.shl, .u32, r(t), u(4));
    const outs = [_]kir.V{ sum, k.op2(.xor, .u32, r(p1), r(p2)), k.op2(.iadd, .u32, r(keep), r(k.op2(.xor, .u32, r(q), r(q2)))), z };
    for (outs, 0..) |v, j| {
        var m = kir.global(O, 32);
        m.imm = @intCast(4 * j);
        k.store(.u32, m, r(ob), r(v));
    }
    try same(caps, &k, .{ 2, 1, 1 }, &.{}, 4 * NT, null);
}

test "temporaries written again past branches (kir_sm120.webs): each web a unit of its own, two sets used in turn in one set's registers, the same bits" {
    const caps = caseCaps(false);
    fillInts(0x3eb);
    var k = newKernel("webs", .{ 64, 1, 1 });
    const A = k.binding();
    _ = k.binding();
    _ = k.binding();
    const O = k.binding();
    const t = lin(&k);
    const seed = k.load(.u32, kir.global(A, 32), r(k.op2(.shl, .u32, r(t), u(2))));
    const odd = k.cmp(.u32, .ne, r(k.op2(.@"and", .u32, r(t), u(1))), u(0));
    // two sets of temporaries as a shader's r0..r5: set a written and read,
    // then b, then a again, then b, each written behind a branch (rename
    // splits a register only inside a straight-line stretch)
    const N = 12;
    var a: [N]kir.V = undefined;
    var b: [N]kir.V = undefined;
    for (&a) |*x| x.* = k.reg(.u32);
    for (&b) |*x| x.* = k.reg(.u32);
    const acc = k.reg(.u32);
    k.set(acc, .mov, u(0), no, no);
    for (0..4) |pass| {
        const set = if (pass % 2 == 0) &a else &b;
        k.ifp(r(odd));
        for (set, 0..) |x, j| k.set(x, .imad, r(t), u(@intCast(j * 3 + pass + 1)), r(seed));
        k.els();
        for (set, 0..) |x, j| k.set(x, .iadd, r(t), u(@intCast(j * 7 + pass)), no);
        k.endif();
        // (the whole set live at once: each times the next)
        for (set, 0..) |x, j| k.set(acc, .imad, r(x), r(set[(j + 1) % N]), r(acc));
    }
    k.store(.u32, kir.global(O, 32), r(k.op2(.shl, .u32, r(t), u(2))), r(acc));
    try same(caps, &k, .{ 2, 1, 1 }, &.{}, 2 * 64, null);
    const bin = try kir_sm120.compileIn(&k, caps, &T.st, &T.code, .{});
    // (a pass's webs: each set twice, one unit each time)
    try testing.expect(T.st.stats.webs >= 2 * N);
    // (one set, the sum, the lane's values; both sets held through the
    // whole program took 2N and more)
    try testing.expect(bin.regs < 2 * N);
}

test "constants in uniform registers (kir_sm120.uniformConsts): every read shape, a's place swapped into b's, the same bits" {
    const caps = caseCaps(false);
    fillFloats(0x7c3);
    var k = newKernel("uconsts", .{ 64, 1, 1 });
    const A = k.binding();
    _ = k.binding();
    _ = k.binding();
    const O = k.binding();
    const t = lin(&k);
    const off = k.op2(.shl, .u32, r(t), u(2));
    const x = k.load(.f32, kir.global(A, 32), r(off));
    const y = k.op2(.fadd, .f32, r(x), kf(0.75));
    const xi = k.op2(.@"and", .u32, r(t), u(0x3f));
    // (each parameter read in one shape: an LDC each, then an LDCU)
    const pf = [_]kir.V{ k.param(.f32, 0), k.param(.f32, 1), k.param(.f32, 2), k.param(.f32, 3), k.param(.f32, 4), k.param(.f32, 5) };
    const pi = [_]kir.V{ k.param(.u32, 6), k.param(.u32, 7), k.param(.u32, 8), k.param(.u32, 9) };
    const pair = [_]kir.V{ k.param(.f32, 10), k.param(.f32, 11) };
    var outs: [16]kir.V = undefined;
    var n: usize = 0;
    // b's place, a's (swapped), c's
    outs[n] = k.op2(.fmul, .f32, r(x), r(pf[0]));
    n += 1;
    outs[n] = k.op2(.fadd, .f32, r(pf[1]), r(y));
    n += 1;
    outs[n] = k.op3(.ffma, .f32, r(x), r(y), r(pf[2]));
    n += 1;
    outs[n] = k.op2(.fmax, .f32, r(pf[3]), r(x));
    n += 1;
    outs[n] = k.sel(.f32, r(k.cmp(.f32, .lt, r(x), r(pf[4]))), r(x), r(y));
    n += 1;
    outs[n] = k.op2(.@"and", .u32, r(pi[0]), r(xi));
    n += 1;
    outs[n] = k.op2(.shl, .u32, r(xi), r(pi[1]));
    n += 1;
    outs[n] = k.op3(.imad, .u32, r(pi[2]), r(xi), r(t));
    n += 1;
    outs[n] = k.sel(.u32, r(k.cmp(.u32, .ge, r(xi), r(pi[3]))), r(t), r(xi));
    n += 1;
    // two constants in one instruction (one stays general), and one read
    // twice there (it stays general)
    outs[n] = k.op2(.fmul, .f32, r(pf[5]), r(k.op2(.fmul, .f32, r(pf[5]), r(pf[5]))));
    n += 1;
    outs[n] = k.op2(.fmul, .f32, r(pair[0]), r(pair[1]));
    n += 1;
    for (outs[0..n], 0..) |v, j| {
        var m = kir.global(O, 32);
        m.imm = @intCast(4 * j);
        k.store(if (j < 5 or j >= 9) .f32 else .u32, m, r(k.op2(.shl, .u32, r(t), u(6))), r(v));
    }
    const params = [_]u32{ @bitCast(@as(f32, 1.5)), @bitCast(@as(f32, -0.375)), @bitCast(@as(f32, 3.0e-3)), @bitCast(@as(f32, 0.5)), @bitCast(@as(f32, 0.25)), @bitCast(@as(f32, -2.0)), 0x2a, 3, 7, 33, @bitCast(@as(f32, 0.625)), @bitCast(@as(f32, -12.5)) };
    try same(caps, &k, .{ 2, 1, 1 }, &params, 16 * 2 * 64, null);
    _ = try kir_sm120.compileIn(&k, caps, &T.st, &T.code, .{});
    // (all but pf[5], read twice by one instruction, and one of the pair)
    try testing.expectEqual(@as(u32, 10), T.st.stats.uconsts);
    const text = try kir_sm120.compileText(&k, caps, &T.st, .{});
    try testing.expect(std.mem.indexOf(u8, text, "LDCU UR") != null);
}

test "ids, parameters and predicates past the six registers" {
    try idsParams();
}

fn idsParams() !void {
    const caps = caseCaps(false);
    fillInts(0x1d5);
    {
        var k = newKernel("ids", .{ 8, 4, 2 });
        _ = k.binding();
        _ = k.binding();
        _ = k.binding();
        const O = k.binding();
        const tx = k.tid(0);
        const ty = k.tid(1);
        const tz = k.tid(2);
        const lin3 = k.op3(.imad, .u32, r(tz), u(32), r(k.op3(.imad, .u32, r(ty), u(8), r(tx))));
        const g = k.op3(.imad, .u32, r(k.gid(1)), u(2), r(k.gid(0)));
        const t = k.op3(.imad, .u32, r(g), u(64), r(lin3));
        const ob = k.op2(.shl, .u32, r(t), u(5));
        const vals = [_]kir.V{ tx, ty, tz, k.gid(0), k.gid(1), k.op3(.imad, .u32, r(k.gsize(1)), u(16), r(k.gsize(0))), k.op2(.iadd, .u32, r(k.lane()), r(k.op2(.shl, .u32, r(k.subgroupWidth()), u(8)))), k.op2(.xor, .u32, r(k.param(.u32, 0)), r(k.param(.u32, 1))) };
        for (vals, 0..) |v, j| {
            var m = kir.global(O, 32);
            m.imm = @intCast(4 * j);
            k.store(.u32, m, r(ob), r(v));
        }
        // (2 x 2 groups of 64: 256 threads, 8 words each)
        try same(caps, &k, .{ 2, 2, 1 }, &.{ 0x1234, 0xff00 }, 16 * NT, null);
    }
    {
        // ten predicates live at once: four of them in registers
        var k = newKernel("preds", .{ 64, 1, 1 });
        const A = k.binding();
        _ = k.binding();
        _ = k.binding();
        const O = k.binding();
        const t = lin(&k);
        const off = k.op2(.shl, .u32, r(t), u(2));
        const x = k.load(.u32, kir.global(A, 32), r(off));
        var p: [10]kir.V = undefined;
        for (&p, 0..) |*q, j| q.* = k.cmp(.u32, .ne, r(k.op2(.@"and", .u32, r(x), u(@as(u32, 1) << @intCast(j)))), u(0));
        var acc = k.mov(.u32, u(0));
        for (p, 0..) |q, j| acc = k.sel(.u32, r(q), r(k.op2(.iadd, .u32, r(acc), u(@intCast(j * j + 1)))), r(acc));
        var pp = p[0];
        for (p[1..]) |q| pp = k.op2(if (@intFromEnum(q) % 2 == 0) .pand else .por, .pred, r(pp), r(q));
        acc = k.op2(.iadd, .u32, r(acc), r(k.sel(.u32, r(pp), u(0x1000), u(0))));
        // (and the predicates read again, in reverse, after all are made)
        for (0..10) |j| acc = k.op2(.xor, .u32, r(acc), r(k.sel(.u32, r(p[9 - j]), u(@as(u32, 1) << @intCast(16 + j)), u(0))));
        k.store(.u32, kir.global(O, 32), r(off), r(acc));
        // (in KIR's order: scheduled, the predicates are used as they are
        // made, and none needs a register)
        try sameWith(caps, &k, .{ 2, 1, 1 }, &.{}, NT, null, .{ .schedule = false });
        try testing.expect(T.st.stats.spills > 0);
    }
}

test "fneg and fabs: source modifiers where the op takes them (FADD, FMNMX, FSETP, F2I), instructions where not (FMUL, FFMA)" {
    try modifiers();
}

fn modifiers() !void {
    for ([_]bool{ false, true }) |flush| {
        const caps = caseCaps(flush);
        fillFloats(0xab5);
        var k = newKernel("modifiers", .{ 64, 1, 1 });
        const A = k.binding();
        const Bb = k.binding();
        const C = k.binding();
        const O = k.binding();
        const t = lin(&k);
        const off = k.op2(.shl, .u32, r(t), u(2));
        const x = k.load(.f32, kir.global(A, 32), r(off));
        const y = k.load(.f32, kir.global(Bb, 32), r(off));
        const z = k.load(.f32, kir.global(C, 32), r(off));
        const ax = k.op1(.fabs, .f32, r(x));
        const ny = k.op1(.fneg, .f32, r(y));
        const az = k.op1(.fabs, .f32, r(z));
        const nax = k.op1(.fneg, .f32, r(ax));
        const vals = [_]kir.V{
            k.op2(.fmul, .f32, r(ax), r(ny)),
            k.op3(.ffma, .f32, r(ax), r(ny), r(az)),
            k.op3(.fmad, .f32, r(ny), kir.f(1.25), r(az)),
            k.op2(.fadd, .f32, r(ax), r(ny)),
            k.op2(.fsub, .f32, r(nax), r(az)),
            k.op2(.fmax, .f32, r(ax), r(ny)),
            k.sel(.f32, r(k.cmp(.f32, .lt, r(ax), r(ny))), r(az), r(nax)),
            k.cvt(.f32, .i32, .rz, r(nax)),
        };
        const ob = k.op2(.shl, .u32, r(t), u(5));
        for (vals, 0..) |v, j| {
            var m = kir.global(O, 32);
            m.imm = @intCast(4 * j);
            k.store(if (j == 7) .i32 else .f32, m, r(ob), r(v));
        }
        var got: [16 * NT * 4]u8 align(4) = undefined;
        try runBoth(caps, &k, .{ 2, 1, 1 }, &.{}, 8 * NT * 4, &got, .{});
        const g32: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, got[0 .. 8 * NT * 4]));
        for (0..8 * NT) |i| {
            if (X.ref[i] != g32[i] and !(isNan32(X.ref[i]) and isNan32(g32[i]) and i % 8 != 7)) {
                std.debug.print("modifiers word {d}: interp {x}, RTX {x}\n", .{ i, X.ref[i], g32[i] });
                return error.TestUnexpectedResult;
            }
        }
    }
}

// ── A frame-kernel piece, rewritten in KIR ──────────────────────────────────
//
// Galaxy's sdRoundRect then blendOver (galaxy/ui/gfx_kernels.sig's sdRR and
// blendOver: the sm_120 text its emitter makes for them, between the
// piece's comments below), in a harness: thread t reads px, py (f32), p, c,
// al (u32) from in[8t..], the rounded rect's record (gfx_kernels.Sd: cx,
// cy, kx, ky, rad) from rec, and writes the blended pixel to out[t] and the
// distance to out[64 + t]. The KIR version does the same maths op for op,
// with KIR's fsqrt (sm_120's sqrt.rn, the hand text's root) and an if/else
// for blendOver.

/// The hand text: the harness (16 instructions: S2R, LDCU, MOV of mul255's
/// rounding, 3 LDC.64, 2 IMAD.WIDE, 5 LDG, 2 STG, EXIT) around the piece.
const HAND_PIECE =
    \\.params 24
    \\S2R R0, SR_TID.X
    \\LDCU.64 UR4, c[0x0][0x358]
    \\MOV R1, 0x800080
    \\LDC.64 R2, c[0x0][0x380]
    \\LDC.64 R4, c[0x0][0x388]
    \\LDC.64 R6, c[0x0][0x390]
    \\IMAD.WIDE.U32 R2, R0, 0x20, R2
    \\IMAD.WIDE.U32 R6, R0, 0x4, R6
    \\LDG.E R8, desc[UR4][R2.64]
    \\LDG.E R9, desc[UR4][R2.64+0x4]
    \\LDG.E R10, desc[UR4][R2.64+0x8]
    \\LDG.E R11, desc[UR4][R2.64+0xc]
    \\LDG.E R12, desc[UR4][R2.64+0x10]
    \\// piece
    \\LDG.E.CONSTANT R16, desc[UR4][R4.64]
    \\FADD R14, R8, -R16
    \\LDG.E.CONSTANT R16, desc[UR4][R4.64+0x8]
    \\FADD R14, |R14|, -R16
    \\LDG.E.CONSTANT R16, desc[UR4][R4.64+0x4]
    \\FADD R15, R9, -R16
    \\LDG.E.CONSTANT R16, desc[UR4][R4.64+0xc]
    \\FADD R15, |R15|, -R16
    \\FMNMX R17, R14, RZ, !PT
    \\FMNMX R18, R15, RZ, !PT
    \\FMUL R17, R17, R17
    \\FMUL R18, R18, R18
    \\FADD R17, R17, R18
    \\IADD R19, R17, -0xd000000
    \\ISETP.GT.U32.AND P0, PT, R19, 0x727fffff, PT
    \\@P0 BRA `(L2)
    \\MUFU.RSQ R19, R17
    \\FMUL R20, R17, R19
    \\FMUL R19, R19, 0.5
    \\FFMA R18, -R20, R20, R17
    \\FFMA R18, R18, R19, R20
    \\BRA `(L1)
    \\L2:
    \\ISETP.GE.U32.AND P0, PT, R17, 0xd000000, PT
    \\@P0 BRA `(L3)
    \\ISETP.EQ.U32.AND P0, PT, R17, RZ, PT
    \\@P0 MOV R18, RZ
    \\@P0 BRA `(L1)
    \\FMUL R21, R17, 18446744073709552000
    \\MUFU.RSQ R19, R21
    \\FMUL R20, R21, R19
    \\FMUL R19, R19, 0.5
    \\FFMA R18, -R20, R20, R21
    \\FFMA R18, R18, R19, R20
    \\FMUL R18, R18, 0.00000000023283064365386963
    \\BRA `(L1)
    \\L3:
    \\MUFU.SQRT R18, R17
    \\L1:
    \\FMNMX R14, R14, R15, !PT
    \\FMNMX R14, R14, RZ, PT
    \\FADD R18, R18, R14
    \\LDG.E.CONSTANT R16, desc[UR4][R4.64+0x10]
    \\FADD R13, R18, -R16
    \\ISETP.GE.U32.AND P0, PT, R12, 0xff, PT
    \\@P0 LOP3.LUT R10, R11, 0xff000000, RZ, 0xfc, !PT
    \\@P0 BRA `(L4)
    \\IADD R14, -R12, 0xff
    \\LOP3.LUT R15, R11, 0xff00ff, RZ, 0xc0, !PT
    \\IMAD R18, R15, R12, R1
    \\SHF.R.U32.HI R19, RZ, 0x8, R18
    \\LOP3.LUT R19, R19, 0xff00ff, RZ, 0xc0, !PT
    \\IADD R18, R18, R19
    \\SHF.R.U32.HI R15, RZ, 0x8, R18
    \\LOP3.LUT R15, R15, 0xff00ff, RZ, 0xc0, !PT
    \\LOP3.LUT R16, R10, 0xff00ff, RZ, 0xc0, !PT
    \\IMAD R18, R16, R14, R1
    \\SHF.R.U32.HI R19, RZ, 0x8, R18
    \\LOP3.LUT R19, R19, 0xff00ff, RZ, 0xc0, !PT
    \\IADD R18, R18, R19
    \\SHF.R.U32.HI R16, RZ, 0x8, R18
    \\LOP3.LUT R16, R16, 0xff00ff, RZ, 0xc0, !PT
    \\IADD R17, R15, R16
    \\SHF.R.U32.HI R15, RZ, 0x8, R11
    \\LOP3.LUT R15, R15, 0xff00ff, RZ, 0xc0, !PT
    \\IMAD R18, R15, R12, R1
    \\SHF.R.U32.HI R19, RZ, 0x8, R18
    \\LOP3.LUT R19, R19, 0xff00ff, RZ, 0xc0, !PT
    \\IADD R18, R18, R19
    \\SHF.R.U32.HI R15, RZ, 0x8, R18
    \\LOP3.LUT R15, R15, 0xff00ff, RZ, 0xc0, !PT
    \\SHF.R.U32.HI R16, RZ, 0x8, R10
    \\LOP3.LUT R16, R16, 0xff00ff, RZ, 0xc0, !PT
    \\IMAD R18, R16, R14, R1
    \\SHF.R.U32.HI R19, RZ, 0x8, R18
    \\LOP3.LUT R19, R19, 0xff00ff, RZ, 0xc0, !PT
    \\IADD R18, R18, R19
    \\SHF.R.U32.HI R16, RZ, 0x8, R18
    \\LOP3.LUT R16, R16, 0xff00ff, RZ, 0xc0, !PT
    \\IADD R15, R15, R16
    \\LOP3.LUT R15, R15, 0xff, RZ, 0xc0, !PT
    \\SHF.L.U32 R15, R15, 0x8, RZ
    \\LOP3.LUT R10, R17, 0xff000000, R15, 0xfe, !PT
    \\L4:
    \\// end
    \\STG.E desc[UR4][R6.64], R10
    \\STG.E desc[UR4][R6.64+0x100], R13
    \\EXIT
;
const HAND_HARNESS = 16;
/// The KIR harness's: S2R, LDCU, 3 LDC.64, 2 IMAD.WIDE, 5 LDG, 2 STG, EXIT.
const KIR_HARNESS = 15;

fn mulLanes(k: *kir.Kernel, x: kir.V, y: kir.V) kir.V {
    const t = k.op3(.imad, .u32, r(x), r(y), u(0x0080_0080));
    const s = k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(t), u(8))), u(0x00ff_00ff));
    const t2 = k.op2(.iadd, .u32, r(t), r(s));
    return k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(t2), u(8))), u(0x00ff_00ff));
}

fn recField(k: *kir.Kernel, rec: u8, off: u32) kir.V {
    var m = kir.global(rec, 32);
    m.imm = @intCast(off);
    return k.load(.f32, m, u(0));
}

fn pieceKir(k: *kir.Kernel) void {
    const IN = k.binding();
    const REC = k.binding();
    const OUT = k.binding();
    const t = k.tid(0);
    const io = k.op2(.shl, .u32, r(t), u(5));
    var m = kir.global(IN, 32);
    const px = k.load(.f32, m, r(io));
    m.imm = 4;
    const py = k.load(.f32, m, r(io));
    m.imm = 8;
    const p = k.load(.u32, m, r(io));
    m.imm = 12;
    const c = k.load(.u32, m, r(io));
    m.imm = 16;
    const al = k.load(.u32, m, r(io));
    // sdRoundRect: sqrt(max(qx,0)^2 + max(qy,0)^2) + min(max(qx,qy),0) - rad
    const qx = k.op2(.fsub, .f32, r(k.op1(.fabs, .f32, r(k.op2(.fsub, .f32, r(px), r(recField(k, REC, 0)))))), r(recField(k, REC, 8)));
    const qy = k.op2(.fsub, .f32, r(k.op1(.fabs, .f32, r(k.op2(.fsub, .f32, r(py), r(recField(k, REC, 4)))))), r(recField(k, REC, 12)));
    const ox = k.op2(.fmax, .f32, r(qx), kir.f(0));
    const oy = k.op2(.fmax, .f32, r(qy), kir.f(0));
    const ss = k.op2(.fadd, .f32, r(k.op2(.fmul, .f32, r(ox), r(ox))), r(k.op2(.fmul, .f32, r(oy), r(oy))));
    const root = k.sqrt(r(ss));
    const mn = k.op2(.fmin, .f32, r(k.op2(.fmax, .f32, r(qx), r(qy))), kir.f(0));
    const d = k.op2(.fsub, .f32, r(k.op2(.fadd, .f32, r(root), r(mn))), r(recField(k, REC, 16)));
    // blendOver(p, c, al)
    k.ifp(r(k.cmp(.u32, .ge, r(al), u(0xff))));
    k.set(p, .@"or", r(c), u(0xff00_0000), no);
    k.els();
    {
        const inv = k.op2(.isub, .u32, u(0xff), r(al));
        const x = mulLanes(k, k.op2(.@"and", .u32, r(c), u(0x00ff_00ff)), al);
        const y = mulLanes(k, k.op2(.@"and", .u32, r(p), u(0x00ff_00ff)), inv);
        const rb = k.op2(.iadd, .u32, r(x), r(y));
        const x2 = mulLanes(k, k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(c), u(8))), u(0x00ff_00ff)), al);
        const y2 = mulLanes(k, k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(p), u(8))), u(0x00ff_00ff)), inv);
        const g = k.op2(.shl, .u32, r(k.op2(.@"and", .u32, r(k.op2(.iadd, .u32, r(x2), r(y2))), u(0xff))), u(8));
        k.set(p, .@"or", r(k.op2(.@"or", .u32, r(rb), u(0xff00_0000))), r(g), no);
    }
    k.endif();
    const oo = k.op2(.shl, .u32, r(t), u(2));
    k.store(.u32, kir.global(OUT, 32), r(oo), r(p));
    var mo = kir.global(OUT, 32);
    mo.imm = 0x100;
    k.store(.f32, mo, r(oo), r(d));
}

test "sdRoundRect + blendOver in KIR: the hand text's bits, within 10% of its instructions" {
    const d = freshEmu();
    var k = newKernel("sd_blend", .{ 64, 1, 1 });
    pieceKir(&k);
    try k.finish();
    const bin = try kir_sm120.compileIn(&k, d.caps, &T.st, &T.code, .{});
    const kir_count = bin.extra[kir_sm120.EXTRA_INSTRUCTIONS];
    const kir_regs = bin.regs;
    const prog = try d.load(&bin);
    const hbin = try handBinary(HAND_PIECE, .{ 64, 1, 1 }, 0, 3, 0);
    const hand = try d.load(&hbin);
    const in = try d.alloc(64 * 32, .upload);
    const rec = try d.alloc(64, .upload);
    const out1 = try d.alloc(128 * 4, .host);
    const out2 = try d.alloc(128 * 4, .host);
    var s: u32 = 0x5d;
    const w = words32(in);
    for (0..64) |t| {
        // (pixels around and inside a 30 x 20 rect at (10, 12), radius 6;
        // alphas across 0..300: some opaque)
        w[8 * t + 0] = @bitCast(@as(f32, @floatFromInt(lcg(&s) % 640)) / 10.0 + 0.5);
        w[8 * t + 1] = @bitCast(@as(f32, @floatFromInt(lcg(&s) % 520)) / 10.0 + 0.5);
        w[8 * t + 2] = lcg(&s);
        w[8 * t + 3] = lcg(&s);
        w[8 * t + 4] = if (t % 9 == 0) 255 else lcg(&s) % 300;
    }
    // (gfx_kernels.sdOf for the rect: cx, cy, kx, ky, rad)
    const recf: []f32 = @alignCast(std.mem.bytesAsSlice(f32, rec.cpu[0..20]));
    recf[0] = 10 + 15;
    recf[1] = 12 + 10;
    recf[2] = 15 - 6;
    recf[3] = 10 - 6;
    recf[4] = 6;
    d.toDevice(in, 0, in.bytes);
    d.toDevice(rec, 0, rec.bytes);
    const hs = try runCounted(d, .{ .prog = &hand, .groups = .{ 1, 1, 1 }, .buffers = &.{ in, rec, out1 }, .params = &.{} });
    const ksx = try runCounted(d, .{ .prog = &prog, .groups = .{ 1, 1, 1 }, .buffers = &.{ in, rec, out2 }, .params = &.{} });
    std.debug.print("sdRoundRect + blendOver emulated: KIR {d} warp instructions, {d} cycles; hand {d}, {d}\n", .{ ksx.instructions, ksx.cycles, hs.instructions, hs.cycles });
    d.fromDevice(out1, 0, out1.bytes);
    d.fromDevice(out2, 0, out2.bytes);
    try testing.expectEqualSlices(u32, words32(out1), words32(out2));
    const hand_count = hbin.extra[kir_sm120.EXTRA_INSTRUCTIONS];
    const hp = hand_count - HAND_HARNESS;
    const kp = kir_count - KIR_HARNESS;
    std.debug.print("sdRoundRect + blendOver: KIR {d} instructions ({d} the piece), {d} registers; hand {d} ({d} the piece), {d} registers\n", .{ kir_count, kp, kir_regs, hand_count, hp, hbin.regs });
    try testing.expect(kp * 10 <= hp * 11);
}

// ── Indirect dispatch: the patch kernel ────────────────────────────────────
//
// A dispatch whose counts the GPU wrote (Dispatch.indirect) is launched
// after the patch kernel: it reads the three counts (binding 0, at param
// 0) and writes them into the dispatch's QMD (binding 1: GRID_WIDTH,
// word 39; GRID_HEIGHT and GRID_DEPTH, the low halves of words 40 and 41)
// and into its cbuf0's %nctaid words (binding 2, qmd.CB_GRID); a zero
// count makes the grid 1x1x1 of the nop program instead (the program
// address's low word 32, its prefetch address's word 59: params 1, 2).
// Prebuilt (kir_sm120's binaries below: the device compiles nothing), a
// test keeping them kir_sm120's.

/// The patch kernel's KIR (what indirect_patch_code is compiled from).
pub fn indirectPatchKernel(k: *kir.Kernel) void {
    const cnt = k.binding();
    const q = k.binding();
    const cb = k.binding();
    const off = k.param(.u32, 0);
    var m = kir.global(cnt, 32);
    const x = k.load(.u32, m, r(off));
    m.imm = 4;
    const y = k.load(.u32, m, r(off));
    m.imm = 8;
    const z = k.load(.u32, m, r(off));
    const zero = k.op2(.por, .pred, r(k.cmp(.u32, .eq, r(x), u(0))), r(k.op2(.por, .pred, r(k.cmp(.u32, .eq, r(y), u(0))), r(k.cmp(.u32, .eq, r(z), u(0))))));
    const gx = k.sel(.u32, r(zero), u(1), r(x));
    const gy = k.sel(.u32, r(zero), u(1), r(y));
    const gz = k.sel(.u32, r(zero), u(1), r(z));
    k.store(.u32, kir.global(q, 32), u(39 * 4), r(gx));
    k.store(.u32, kir.global(q, 16), u(40 * 4), r(gy));
    k.store(.u32, kir.global(q, 16), u(41 * 4), r(gz));
    k.store(.u32, kir.global(cb, 32), u(0), r(gx));
    k.store(.u32, kir.global(cb, 32), u(4), r(gy));
    k.store(.u32, kir.global(cb, 32), u(8), r(gz));
    k.ifp(r(zero));
    k.store(.u32, kir.global(q, 32), u(32 * 4), r(k.param(.u32, 1)));
    k.store(.u32, kir.global(q, 32), u(59 * 4), r(k.param(.u32, 2)));
    k.endif();
}

/// The same for a version 02_02 QMD (Turing): CTA_RASTER_WIDTH is word
/// 12, CTA_RASTER_HEIGHT and CTA_RASTER_DEPTH the low halves of words 13
/// and 14; a zero count's nop program goes into PROGRAM_ADDRESS_LOWER,
/// word 48 (param 1: the address's low 32 bits; its upper bits are the
/// dispatch's own program's, which run() checks).
pub fn indirectPatchKernel75(k: *kir.Kernel) void {
    const cnt = k.binding();
    const q = k.binding();
    const cb = k.binding();
    const off = k.param(.u32, 0);
    var m = kir.global(cnt, 32);
    const x = k.load(.u32, m, r(off));
    m.imm = 4;
    const y = k.load(.u32, m, r(off));
    m.imm = 8;
    const z = k.load(.u32, m, r(off));
    const zero = k.op2(.por, .pred, r(k.cmp(.u32, .eq, r(x), u(0))), r(k.op2(.por, .pred, r(k.cmp(.u32, .eq, r(y), u(0))), r(k.cmp(.u32, .eq, r(z), u(0))))));
    const gx = k.sel(.u32, r(zero), u(1), r(x));
    const gy = k.sel(.u32, r(zero), u(1), r(y));
    const gz = k.sel(.u32, r(zero), u(1), r(z));
    k.store(.u32, kir.global(q, 32), u(12 * 4), r(gx));
    k.store(.u32, kir.global(q, 16), u(13 * 4), r(gy));
    k.store(.u32, kir.global(q, 16), u(14 * 4), r(gz));
    k.store(.u32, kir.global(cb, 32), u(0), r(gx));
    k.store(.u32, kir.global(cb, 32), u(4), r(gy));
    k.store(.u32, kir.global(cb, 32), u(8), r(gz));
    k.ifp(r(zero));
    k.store(.u32, kir.global(q, 32), u(48 * 4), r(k.param(.u32, 1)));
    k.endif();
}
comptime {
    // (the words the two patch kernels write are these fields')
    if (qmd.F.GRID_WIDTH[1] != 39 * 32 or qmd.F.GRID_HEIGHT[1] != 40 * 32 or qmd.F.GRID_DEPTH[1] != 41 * 32) @compileError("the patch kernel's grid words are not version 05_00's");
    if (qmd.F.PROGRAM_ADDRESS_LOWER_SHIFTED4[1] != 32 * 32 or qmd.F.PROGRAM_PREFETCH_ADDR_LOWER_SHIFTED[1] != 59 * 32) @compileError("the patch kernel's program words are not version 05_00's");
    if (qmd.F2.CTA_RASTER_WIDTH[1] != 12 * 32 or qmd.F2.CTA_RASTER_HEIGHT[1] != 13 * 32 or qmd.F2.CTA_RASTER_DEPTH[1] != 14 * 32) @compileError("the patch kernel's grid words are not version 02_02's");
    if (qmd.F2.PROGRAM_ADDRESS_LOWER[1] != 48 * 32) @compileError("the patch kernel's program word is not version 02_02's");
}

/// kir_sm120's binaries of indirectPatchKernel75 and of the nop program
/// for sm_75 (the test below keeps them so).
const indirect_patch_code75 = [_]u64{
    0x0000e000ff007b82, 0x000e020000000a00, 0x0000e600ff027b82, 0x000e420000000800,
    0x0000e200ff047b82, 0x000e820000000a00, 0x0000e400ff067b82, 0x000ec20000000a00,
    0x0000000102007825, 0x003fcc00078e0000, 0x0000043f00027981, 0x000a02000c1ee900,
    0x0000003f00037981, 0x000a44000c1ee900, 0x0000083f00007981, 0x020b02000c1ee900,
    0x000000ff0200720c, 0x001fc20003f02070, 0x000000ff0300720c, 0x002fd80003f22070,
    0x000000ff0000720c, 0x010fda0000702470, 0x000000000000781c, 0x000fda0000f01f74,
    0x0000000103017807, 0x020fc20004000000, 0x0000000102027807, 0x000fc20004000000,
    0x0000000100007807, 0x000fc40004000000, 0x0000e700ff030b82, 0x000e040000000800,
    0x0000300104007986, 0x004bc2000c10e93f, 0x0000340204007986, 0x000bc2000c10e53f,
    0x0000380004007986, 0x000bc2000c10e53f, 0x0000000106007986, 0x008bc2000c10e93f,
    0x0000040206007986, 0x000bc2000c10e93f, 0x0000080006007986, 0x000bc2000c10e93f,
    0x0000c00304000986, 0x001bc4000c10e93f, 0x000000000000794d, 0x020fc20003800000,
};
const indirect_patch_regs75: u32 = 10;
const nop_code75 = [_]u64{
    0x000000000000794d, 0x000fc20003800000, 0x000000000000794d, 0x000fc20003800000,
    0x0000000000007918, 0x000fc00000000000, 0x0000000000007918, 0x000fc00000000000,
    0x0000000000007918, 0x000fc00000000000, 0x0000000000007918, 0x000fc00000000000,
    0x0000000000007918, 0x000fc00000000000, 0x0000000000007918, 0x000fc00000000000,
};
const nop_regs75: u32 = 3;

const indirect_patch_code = [_]u64{
    0x0000e000ff007b82, 0x000e020000000a00, 0x0000e600ff027b82, 0x000e420000000800,
    0x0000e200ff047b82, 0x000e820000000a00, 0x0000e400ff067b82, 0x000ec20000000a00,
    0x00006b00ff0477ac, 0x000f020008000a00, 0x0000000102007825, 0x003fcc00078e0000,
    0x0000040400027981, 0x010a02000c1e1900, 0x0000000400037981, 0x000a44000c1e1900,
    0x0000080400007981, 0x020b02000c1e1900, 0x000000ff0200720c, 0x001fc20003f02070,
    0x000000ff0300720c, 0x002fc80003f22070, 0x000000ff0000720c, 0x010fca0000702470,
    0x000000000000781c, 0x000fca0000f01f74, 0x0000000103017807, 0x020fc20004000000,
    0x0000000102027807, 0x000fc20004000000, 0x0000000100007807, 0x000fce0004000000,
    0x0000e700ff030b82, 0x000e020000000800, 0x0000e800ff080b82, 0x000e420000000800,
    0x00009c0104007986, 0x004bc2000c101904, 0x0000a00204007986, 0x000bc2000c101504,
    0x0000a40004007986, 0x000bc2000c101504, 0x0000000106007986, 0x008bc2000c101904,
    0x0000040206007986, 0x000bc2000c101904, 0x0000080006007986, 0x000bc2000c101904,
    0x0000800304000986, 0x001bc2000c101904, 0x0000ec0804000986, 0x002bc4000c101904,
    0x000000000000794d, 0x020fc20003800000, 0x0000000000007918, 0x000fc00000000000,
    0x0000000000007918, 0x000fc00000000000, 0x0000000000007918, 0x000fc00000000000,
    0x0000000000007918, 0x000fc00000000000, 0x0000000000007918, 0x000fc00000000000,
};
const indirect_patch_regs: u32 = 11;
const nop_code = [_]u64{
    0x000000000000794d, 0x000fc20003800000, 0x000000000000794d, 0x000fc20003800000,
    0x0000000000007918, 0x000fc00000000000, 0x0000000000007918, 0x000fc00000000000,
    0x0000000000007918, 0x000fc00000000000, 0x0000000000007918, 0x000fc00000000000,
    0x0000000000007918, 0x000fc00000000000, 0x0000000000007918, 0x000fc00000000000,
};
const nop_regs: u32 = 3;

fn prebuilt(target: gpu.Target, code: []const u64, regs: u32, bindings: u8, params: u16) gpu.Binary {
    return .{ .target = target, .code = std.mem.sliceAsBytes(code), .regs = regs, .shared_bytes = 0, .group = .{ 1, 1, 1 }, .bindings = bindings, .param_words = params };
}
fn indirectPatchBinary() gpu.Binary {
    return prebuilt(.sm_120, &indirect_patch_code, indirect_patch_regs, 3, 3);
}
fn nopBinary() gpu.Binary {
    return prebuilt(.sm_120, &nop_code, nop_regs, 0, 0);
}
/// The patch kernel and the nop program for a shader model.
fn indirectPatchBinaryFor(model: push.Sm) gpu.Binary {
    return if (model == .sm_75) prebuilt(.sm_75, &indirect_patch_code75, indirect_patch_regs75, 3, 2) else indirectPatchBinary();
}
fn nopBinaryFor(model: push.Sm) gpu.Binary {
    return if (model == .sm_75) prebuilt(.sm_75, &nop_code75, nop_regs75, 0, 0) else nopBinary();
}

test "indirect dispatch: the prebuilt patch and nop kernels are kir_sm120's, for sm_120 and for sm_75" {
    var bad = false;
    for ([_]push.Sm{ .sm_120, .sm_75 }) |model| {
        const caps = emuCapsFor(model);
        for (0..2) |which| {
            var k = newKernel(if (which == 0) "vk_indirect_patch" else "vk_nop", .{ 1, 1, 1 });
            if (which != 0) k.ret() else if (model == .sm_75) indirectPatchKernel75(&k) else indirectPatchKernel(&k);
            try k.finish();
            const bin = try kir_sm120.compileIn(&k, caps, &T.st, &T.code, .{});
            const words: []const u64 = @alignCast(std.mem.bytesAsSlice(u64, bin.code));
            const want = if (which == 0) indirectPatchBinaryFor(model) else nopBinaryFor(model);
            const matches = std.mem.eql(u8, bin.code, want.code) and bin.regs == want.regs and bin.target == want.target and bin.param_words == want.param_words and bin.extra[kir_sm120.EXTRA_STACK] == 0;
            if (!matches) {
                std.debug.print("{s} for {s}: regs {d}, params {d}, code:\n", .{ k.name, model.name(), bin.regs, bin.param_words });
                for (words, 0..) |w, i| std.debug.print("0x{x:0>16},{s}", .{ w, if (i % 4 == 3) "\n" else " " });
                std.debug.print("\n", .{});
                bad = true;
            }
        }
    }
    if (bad) return error.TestUnexpectedResult;
}

/// An indirect dispatch on the emulated card of the test's generation: a
/// kernel marks each group that ran and counts them; the counts come from
/// a buffer (as a GPU would have written them), three shapes, one of them
/// zero (nothing runs: the nop program's one group).
fn indirectDispatch() !void {
    const d = freshEmu();
    try testing.expect(d.caps.indirect);
    var k = newKernel("marks", .{ 1, 1, 1 });
    const O = k.binding();
    const g = k.op3(.imad, .u32, r(k.gid(1)), u(8), r(k.gid(0)));
    k.store(.u32, kir.global(O, 32), r(k.op2(.shl, .u32, r(g), u(2))), r(k.op2(.iadd, .u32, r(g), u(0x1000))));
    _ = k.atomic(.u32, .add, kir.global(O, 32), u(63 * 4), u(1));
    // (the grid as the kernel reads it: %nctaid, patched in cbuf0 too)
    k.store(.u32, kir.global(O, 32), u(62 * 4), r(k.op3(.imad, .u32, r(k.gsize(1)), u(256), r(k.gsize(0)))));
    try k.finish();
    const bin = try kir_sm120.compileIn(&k, d.caps, &T.st, &T.code, .{});
    const prog = try d.load(&bin);
    const out = try d.alloc(256, .host);
    const cnt = try d.alloc(64, .host);
    for ([_][3]u32{ .{ 3, 2, 1 }, .{ 0, 5, 1 }, .{ 8, 1, 1 }, .{ 2, 2, 0 } }) |c| {
        @memset(out.cpu, 0);
        d.toDevice(out, 0, out.bytes);
        @memset(cnt.cpu, 0xee);
        for (c, 0..) |v, j| std.mem.writeInt(u32, cnt.cpu[16 + 4 * j ..][0..4], v, .little);
        d.toDevice(cnt, 0, cnt.bytes);
        // (the dispatch's own counts are not read: the buffer's are)
        try runWait(d, &.{.{ .prog = &prog, .groups = .{ 7, 7, 7 }, .buffers = &.{out}, .params = &.{}, .indirect = .{ .buf = cnt, .off = 16 } }});
        d.fromDevice(out, 0, out.bytes);
        const w = words32(out);
        const n = c[0] * c[1] * c[2];
        try testing.expectEqual(n, w[63]);
        for (0..62) |i| {
            const ran = n != 0 and i % 8 < c[0] and i / 8 < c[1];
            try testing.expectEqual(if (ran) @as(u32, @intCast(i)) + 0x1000 else 0, w[i]);
        }
        try testing.expectEqual(if (n != 0) c[0] | (c[1] << 8) else 0, w[62]);
    }
}

test "indirect dispatch on the emulated RTX: the counts the buffer holds run, a zero count runs nothing" {
    try indirectDispatch();
}

// ── sm_75 (Turing: the RTX 2080 Ti) ─────────────────────────────────────────
//
// The kernels above compiled for sm_75 (kir_sm120's SM75) and run on the
// emulated card as a Turing one (EmuDevice.sm: sm_75's decoder and
// latencies, TURING_COMPUTE_A's methods, version 02_02 QMDs), against the
// interpreter. They show the compiler, the encoder, the decoder, the
// scheduler and the launch agree with each other and with KIR's meaning.
// They do not show a TU102 takes the words: nothing here has run on one,
// and there is no ptxas output for sm_75 to compare with (sm75.sig).

fn turing() void {
    T.sm = .sm_75;
}

fn blackwell() void {
    T.sm = .sm_120;
}

test "sm_75: a first kernel through the adapter, version 02_02 QMDs and Turing's pushbuffer, timed and profiled" {
    turing();
    defer blackwell();
    try firstKernel();
}

test "sm_75: every integer and float op and every conversion equals the interpreter" {
    turing();
    defer blackwell();
    const before = X.cases;
    try intOps();
    try floatOps();
    try sinCos();
    try conversions();
    try divSqrt();
    try modifiers();
    std.debug.print("sm_75 ops: {d} kernels equal the interpreter\n", .{X.cases - before});
}

test "sm_75: memory forms, atomics, barriers, shuffles, votes, control flow, ids and parameters equal the interpreter" {
    turing();
    defer blackwell();
    try memoryForms();
    try atomicsWarp();
    try casBallots();
    try controlFlow();
    try idsParams();
}

test "sm_75: an indirect dispatch on the emulated Turing card: its patch kernel writes the version 02_02 QMD" {
    turing();
    defer blackwell();
    try indirectDispatch();
}

test "sm_75: Turing's forms in the text; the other generation's binary refused; a divergent collective without WARPSYNC" {
    turing();
    defer blackwell();
    const d = freshEmu();
    try testing.expectEqual(gpu.Target.sm_75, d.caps.target);
    // (graphics only where the card has its 3D engine: withGraphics)
    try testing.expect(d.caps.indirect and !d.caps.graphics);
    try testing.expect(withGraphics(d.caps).graphics);
    try testing.expectEqual(qmd.MAX_SHARED_SM75, d.caps.shared_bytes);
    var k = newKernel("one", .{ 32, 1, 1 });
    const o = k.binding();
    const t = k.tid(0);
    const sum = k.op2(.iadd, .u32, r(t), r(k.op2(.imin, .u32, r(t), u(7))));
    k.store(.u32, kir.global(o, 32), r(k.op2(.shl, .u32, r(t), u(2))), r(sum));
    try k.finish();
    const text = try kir_sm120.compileText(&k, d.caps, &T.st, .{});
    for ([_][]const u8{ "desc[", "LDCU", "VIMNMX", "IADD R", ".RECONVERGENT" }) |not| {
        if (std.mem.indexOf(u8, text, not) != null) {
            std.debug.print("sm_75 text has {s}:\n{s}\n", .{ not, text });
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "STG.E.SYS [", "IADD3 ", "IMNMX.U32 " }) |has| {
        if (std.mem.indexOf(u8, text, has) == null) {
            std.debug.print("sm_75 text lacks {s}:\n{s}\n", .{ has, text });
            return error.TestUnexpectedResult;
        }
    }
    const bin = try kir_sm120.compileIn(&k, d.caps, &T.st, &T.code, .{});
    try testing.expectEqual(gpu.Target.sm_75, bin.target);
    const prog = try d.load(&bin);
    const b = try d.alloc(128, .host);
    try runWait(d, &.{.{ .prog = &prog, .groups = .{ 1, 1, 1 }, .buffers = &.{b}, .params = &.{} }});
    d.fromDevice(b, 0, 128);
    for (words32(b), 0..) |x, i| try testing.expectEqual(@as(u32, @intCast(i + @min(i, 7))), x);
    // the kernel compiled for sm_120 does not load on the Turing card ...
    const bin120 = try kir_sm120.compileIn(&k, emuCaps(), &T.st, &T.code, .{});
    try testing.expectEqual(gpu.Target.sm_120, bin120.target);
    try testing.expectError(error.BadProgram, d.load(&bin120));
    // ... nor Turing's on a Blackwell one
    blackwell();
    const d120 = freshEmu();
    const bin75 = try kir_sm120.compileIn(&k, emuCapsFor(.sm_75), &T.st, &T.code, .{});
    try testing.expectError(error.BadProgram, d120.load(&bin75));
    // a collective in divergent flow: sm_120 makes it safe with WARPSYNC;
    // sm_75 has it where it stands, as NAK does (its results against the
    // interpreter are the control-flow and ballot kernels' above)
    var k2 = newKernel("divergent", .{ 32, 1, 1 });
    const o2 = k2.binding();
    const t2 = k2.tid(0);
    const p = k2.cmp(.u32, .ne, r(k2.op2(.@"and", .u32, r(t2), u(1))), u(0));
    const acc = k2.mov(.u32, u(0));
    k2.loop();
    k2.brk(r(k2.cmp(.u32, .ge, r(acc), r(t2))));
    k2.set(acc, .iadd, r(acc), r(k2.ballot(r(p), 0)), no);
    k2.endloop();
    k2.store(.u32, kir.global(o2, 32), r(k2.op2(.shl, .u32, r(t2), u(2))), r(acc));
    try k2.finish();
    _ = try kir_sm120.compileIn(&k2, emuCaps(), &T.st, &T.code, .{});
    try testing.expect(T.st.stats.div_collectives > 0);
    try testing.expect(std.mem.indexOf(u8, try kir_sm120.compileText(&k2, emuCaps(), &T.st, .{}), "WARPSYNC") != null);
    const text75 = try kir_sm120.compileText(&k2, emuCapsFor(.sm_75), &T.st, .{});
    try testing.expect(T.st.stats.div_collectives > 0);
    try testing.expect(std.mem.indexOf(u8, text75, "WARPSYNC") == null);
    try testing.expect(std.mem.indexOf(u8, text75, "VOTE.ANY") != null);
    // (and it runs: each thread's sum of the ballots it saw, as the
    // interpreter's)
    turing();
    var got: [NT * 4]u8 align(4) = undefined;
    try runBoth(emuCapsFor(.sm_75), &k2, .{ 1, 1, 1 }, &.{}, 32 * 4, &got, .{});
    const g32: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, got[0 .. 32 * 4]));
    for (0..32) |i| try testing.expectEqual(X.ref[i], g32[i]);
}

test "sm_75: graphics dispatches on the emulated RTX 2080 Ti's 3D engine (TURING_A): the quad's colours, the blend, a run of draws" {
    turing();
    defer blackwell();
    try graphicsQuad();
    // (the stage programs are sm_75's, the class Turing's)
    try testing.expectEqual(push.Sm.sm_75, T.work.sm);
    try graphicsRun();
}
