//! @zpm/lfm3-any — LFM3's forward pass on any GPU, in pure Sig: the
//! generalization of lfm3_gpu.sig (the Adreno's) and lfm3_nv.sig (the
//! RTX's), over a gpu.Device, with lfm3_kir's kernels compiled for the
//! device's target at `init`.
//!
//! The same work as lfm3_executor.forwardInput, as one ordered list of
//! dispatches per call: per layer the pre-mixer RMSNorm and Q8_K
//! quantization, the short convolution or attention mixer, the residual
//! (with LFM3's sandwich norms), the SwiGLU FFN; then the output norm and
//! the logits. The API is lfm3_gpu.Backend's: `init`, `newCache`, `forward`,
//! `toCpu`, `logits`, `hidden`, `source`, and the errors DeviceLost and
//! LongContext with the same meaning (the cache is as it was; toCpu, then
//! the CPU executor does the call).
//!
//! # Memory, by the device's memory model
//!
//! - Unified (the Surface's Adreno, Apple, Intel iGPUs): the weights are
//!   the model file itself, imported zero-copy (Device.import) when the
//!   device can and the file is mapped (galaxy-think's mmap); otherwise
//!   copied once into a `.device` buffer. Everything else is ordinary
//!   memory both sides see; toDevice/fromDevice are the cache maintenance a
//!   non-coherent GPU needs.
//! - Discrete (the Legion's RTX): the weights, activations, scratch and
//!   each sequence's KV cache are `.device` (VRAM). What the CPU reads after
//!   every call (the logits, the hidden row, the conv state) is `.host`;
//!   what it writes every call (RoPE tables, token rows) is `.upload`. When
//!   a `.device` buffer has no CPU view, data goes through a staging buffer
//!   and lfm3_kir's copy kernel (the model at init, token rows each call,
//!   the KV cache on toCpu and back).
//!
//! Between calls the conv state is the CPU's (a host keeps checkpoints of
//! it, as galaxy-think does): each call hands it to the GPU and takes it
//! back. The KV cache is the GPU's until toCpu hands it over.
//!
//! # Long context
//!
//! Attention runs split by keys (lfm3_kir's scores, softmax, values and
//! combine kernels) over any span up to Options.max_span positions (8192
//! by default: galaxy-think's slots), the scratch sized for
//! Options.attention_tokens tokens a launch. A call reaching further back
//! is error.LongContext.
//!
//! Allocation-free: buffers are the device's, the kernels' building and
//! the dispatch lists in the caller's Work (which must outlive the
//! backend).

const std = @import("std");
const gguf = @import("gguf");
const lfm3 = @import("lfm3_plan");
const executor = @import("lfm3_executor");
const quantized = @import("quantized_linear");
const gpu = @import("gpu");
pub const kernels = @import("lfm3_kir");

const kir = gpu.kir;
pub const Device = gpu.Device;
pub const Buffer = gpu.Buffer;
pub const Caps = gpu.Caps;
pub const Program = gpu.Program;

pub const Error = error{
    /// The model's shapes are outside what the kernels do (head size 128,
    /// widths in 256-lane blocks, Q4_K/Q6_K matrices, 2 to 8 conv taps,
    /// query groups in powers of two...), or the device's limits are.
    Unsupported,
    /// A kernel did not compile for the device (`compile_error` says why).
    CompileFailed,
    BatchCapacity,
    ContextCapacity,
    InvalidToken,
    /// More dispatches than the Work holds.
    StreamFull,
    /// The GPU did not finish the call (it hung or faulted): the cache is
    /// as it was before it, and the host runs the call on the CPU (toCpu
    /// first).
    DeviceLost,
    /// The call's attention reaches further back than Options.max_span:
    /// the host runs it on the CPU (toCpu first).
    LongContext,
} || gpu.Error || executor.Error;

pub const Options = struct {
    max_batch: u32 = 64,
    /// How long one call may take on the GPU before it counts as slow (it
    /// is waited for still: see `finish`).
    timeout_us: u64 = 10_000_000,
    /// The most positions one attention row reads on the GPU.
    max_span: u32 = 8192,
    /// Tokens one attention launch takes (its scratch: tokens x heads x
    /// max_span scores). null: 64 on the RTX 2080 Ti and the interpreter
    /// (sm_75: a launch of 16 kept too few workgroups in flight to hide
    /// its loads, and a 64-token call took 44 of each attention kernel),
    /// else 16.
    attention_tokens: ?u32 = null,
    /// Reuse the one-token workgroup for prefill, without splitting the
    /// dispatch or changing the model's batch size.
    tiled_attention: bool = true,
    /// Map the model file zero-copy where the device can (unified memory,
    /// caps.import, the file mapped).
    import: bool = true,
    /// Dispatches one Device.run takes at most, and never more than the
    /// device's caps.max_run (a call sends more as several runs, each
    /// waited for: one decode step is one run where the device takes it).
    max_run: u32 = MAX_DISPATCHES,
    /// Diagnose mode (lfm3_gpu's): every dispatch of a call is a run of its
    /// own, and `diagnose` is called with a line naming it before it is
    /// sent ("lfm3-any: dispatch 12, layer 2 of 24 (attention): matrix
    /// q4k, blk.2.attn_q.weight, tokens 0-7 of 16, groups 64x1x1"). Each is
    /// waited for diagnose_timeout_us, then a line says it is still running
    /// and the wait goes on until the device ends it; a failure is logged
    /// ("FAILED (<error>): <what>") and the call is error.DeviceLost with
    /// the cache as it was. So the last line before a fault or a hang names
    /// the kernel, the layer and the tensor. Slow: for checking a GPU.
    diagnose: ?*const fn (what: []const u8) void = null,
    diagnose_timeout_us: u64 = 2_000_000,
    /// Every fsqrt (and fdiv) expanded in KIR (kir.expand) before the
    /// backend sees it: MUFU only as the seed of an expansion proved exact
    /// for any seed within its bound. kir_sm120's own fsqrt is ptxas's
    /// sqrt.rn (MUFU.RSQ and one FFMA correction), checked only on
    /// sm120_emu, whose MUFU is exact: on hardware a wrong step would show
    /// only there. For checking a GPU against its emulator; slower.
    exact_sqrt: bool = false,
    /// The matrices' layout for one-token passes (decode): 0, each shape's
    /// fastest on this GPU, timed at init with the model's own weights (the
    /// target's default where the device keeps no timestamps); 1, 2 or 4,
    /// that many lanes a thread for every shape. Every layout is the CPU's
    /// bits (lfm3_kir): only the time differs.
    matrix_lanes: u32 = 0,
    /// With matrix_lanes: the blocks a slot takes an iteration (0 or 1:
    /// one; 2 or 4: LAYOUT_UNROLLS), where a shape has at least that many
    /// times matrix_slots blocks (one block, one slot where not).
    matrix_unroll: u32 = 0,
    /// With matrix_lanes: the blocks side by side (0 or 1: one; 2, 4 or 8:
    /// LAYOUT_SLOTS), as matrix_unroll.
    matrix_slots: u32 = 0,
    /// Matrix passes of at least this many tokens take the tiled kernels
    /// (lfm3_kir.matrixTiled: TILE_ROWS rows by up to TILE_TOKENS tokens a
    /// workgroup, each weight block read once for all of them); fewer take
    /// passes of up to 8 tokens (one: decode's tuned layouts). 0: never
    /// tiled. null: the target's default, 2 on sm_75 (the RTX 2080 Ti: a
    /// tile's weights are read once whatever its tokens, so even a call of
    /// a few tokens is quicker tiled) and on the interpreter, 0 elsewhere
    /// (the RTX 5070's and the Adreno's passes stay as they were timed).
    /// The same bits either way.
    tiled_tokens: ?u32 = null,
    /// The tiled passes of Q4_K matrices on the tensor cores where the GPU
    /// has them (Caps.mma: lfm3_kir.matrixMma, IMMA on Turing); the same
    /// bits. False: the tiled kernel's integer dot products (a host whose
    /// check of the tensor cores' path fails tries again without them).
    mma: bool = true,
    /// With mma: Q6_K's tiled passes on the tensor cores too
    /// (lfm3_kir.matrixMma6; the same bits). Off until timed faster than
    /// the tiled kernel on a card: on the emulated RTX 2080 Ti it issues a
    /// fifth fewer instructions but stalls more.
    mma_q6: bool = false,
    /// The caller's clock (ns), for profileStep's account of a call's CPU
    /// side (null: not timed).
    clock: ?*const fn () u64 = null,
    /// forwardSees calls it between two layers (a pass of a thousand tokens
    /// is seconds on the GPU): until it returns, the device and the Work
    /// are the caller's to lend to another backend's call (a voice's step
    /// that should not wait for the whole pass).
    yield: ?*const fn () void = null,
    /// Each call's Block Influence added here (see Influence): the call
    /// runs a layer at a time, each layer's rows read back (a measurement:
    /// slower). null: calls as they are. Diagnose mode does without it.
    influence: ?*Influence = null,
    /// The compact row kernels where they build (lfm3_kir's "Compact row
    /// kernels": the same bits with little code a launch, and conv's and
    /// attention's quantization inside them): on the RTX 2080 Ti a
    /// launch's time grew with its code, ~12 ns an instruction. False: the
    /// kernels as before.
    compact: bool = true,
    /// Calls of 2 up to this many tokens (at most MATRIX_VARIANTS) take
    /// narrow matrix passes: lfm3_kir.matrix for that many tokens in
    /// NARROW_LAYOUT (each weight block read once for all of them, a row's
    /// blocks two threads side by side), before the tiled kernels' 32-token
    /// tiles. 0: none (the tiled kernels from tiled_tokens). The same bits.
    narrow_tokens: u32 = 0,
};

/// The most rows of logits a call makes (forwardRows: a draft of up to 8
/// tokens checked, and the token before it).
pub const MAX_LOGIT_ROWS = 9;

/// The narrow passes' layout (Options.narrow_tokens): one lane a thread,
/// two slots (the layout decode's tuner took most on the RTX 2080 Ti).
pub const NARROW_LAYOUT = kernels.Layout{ .lanes = 1, .slots = 2 };

/// Block Influence (ShortGPT, arXiv 2403.03853): BI_l = 1 - the mean over
/// rows of cos(h_in, h_out), layer l's input and output rows of the
/// residual stream: how little the layer changes the stream's direction,
/// the layer least missed first. Sums over every row a backend with
/// Options.influence ran (prompt positions and decode steps alike); layers
/// the plan leaves out add nothing.
pub const Influence = struct {
    cos_sum: [lfm3.MAX_LAYERS]f64 = @splat(0),
    rows: [lfm3.MAX_LAYERS]u64 = @splat(0),

    /// BI of layer `li` (null: no rows yet).
    pub fn of(self: *const Influence, li: usize) ?f64 {
        if (self.rows[li] == 0) return null;
        return 1 - self.cos_sum[li] / @as(f64, @floatFromInt(self.rows[li]));
    }

    /// Rows `before` and `after` (n rows of `width`) of layer `li` added.
    pub fn add(self: *Influence, li: usize, before: []const f32, after: []const f32, width: usize) void {
        const n = @min(before.len, after.len) / width;
        for (0..n) |r| self.cos_sum[li] += cosine(before[r * width ..][0..width], after[r * width ..][0..width]);
        self.rows[li] += n;
    }
};

fn sameLayer(a: ?u8, b: ?u8) bool {
    if (a) |x| return if (b) |y| x == y else false;
    return b == null;
}

/// cos(a, b) in f64 (1 for two zero rows, 0 for one).
pub fn cosine(a: []const f32, b: []const f32) f64 {
    var ab: f64 = 0;
    var aa: f64 = 0;
    var bb: f64 = 0;
    for (a, b) |x, y| {
        const xf: f64 = x;
        const yf: f64 = y;
        ab += xf * yf;
        aa += xf * xf;
        bb += yf * yf;
    }
    if (aa == 0 and bb == 0) return 1;
    if (aa == 0 or bb == 0) return 0;
    return ab / @sqrt(aa * bb);
}

/// One kind of dispatch in a profiled call: a kernel, or for a matrix the
/// tensor's role across layers ("matrix q4k ffn_gate.weight").
pub const ProfileEntry = struct {
    name: [56]u8 = undefined,
    len: u8 = 0,
    count: u32 = 0,
    /// GPU time its dispatches took (each end less the latest end before it).
    ns: u64 = 0,
    /// The weights its dispatches read (matrices; 0 for the rest).
    bytes: u64 = 0,

    pub fn nameSlice(e: *const ProfileEntry) []const u8 {
        return e.name[0..e.len];
    }
};

pub const MAX_PROFILE = 48;

/// Where one call's time went (profileStep).
pub const Profile = struct {
    entries: [MAX_PROFILE]ProfileEntry = undefined,
    n: usize = 0,
    /// The runs' GPU time (each from its start to its end timestamp), the
    /// part of it after the last dispatch ended (the run's tail), and the
    /// dispatches and runs.
    gpu_ns: u64 = 0,
    tail_ns: u64 = 0,
    dispatches: u32 = 0,
    runs: u32 = 0,
    /// The call's CPU side by Options.clock (0: not timed): its dispatch
    /// list and uploads, the runs submitted and waited for, the results
    /// read back.
    begin_ns: u64 = 0,
    runs_ns: u64 = 0,
    complete_ns: u64 = 0,

    pub fn slice(p: *const Profile) []const ProfileEntry {
        return p.entries[0..p.n];
    }

    /// `ns` and `bytes` added to the entry `kernel` (and `role`) names.
    pub fn add(p: *Profile, kernel: []const u8, role: []const u8, ns: u64, bytes: u64) void {
        var name: [56]u8 = undefined;
        const text = if (role.len == 0) kernel else std.fmt.bufPrint(&name, "{s} {s}", .{ kernel, role }) catch kernel;
        const t = text[0..@min(text.len, name.len)];
        for (p.entries[0..p.n]) |*e| {
            if (std.mem.eql(u8, e.nameSlice(), t)) {
                e.count += 1;
                e.ns += ns;
                e.bytes += bytes;
                return;
            }
        }
        // (the last entry is the rest's)
        if (p.n >= MAX_PROFILE - 1 and !std.mem.eql(u8, t, "(more kinds)")) return p.add("(more kinds)", "", ns, bytes);
        const e = &p.entries[p.n];
        e.* = .{ .count = 1, .ns = ns, .bytes = bytes, .len = @intCast(t.len) };
        @memcpy(e.name[0..t.len], t);
        p.n += 1;
    }

    /// One run's dispatches: `ends` (ns after the run's start, each dispatch's
    /// completion) attributed to `descs` in order, each the time from the
    /// latest end before it to its own; the rest of `run_ns` is the tail.
    pub fn addRun(p: *Profile, descs: []const Desc, ends: []const u64, run_ns: u64, roleOf: anytype) void {
        var latest: u64 = 0;
        for (descs, ends) |d, end| {
            const took = end -| latest;
            latest = @max(latest, end);
            const r = roleOf.of(d);
            p.add(d.kernel, r.role, took, r.bytes);
        }
        p.tail_ns += run_ns -| latest;
        p.gpu_ns += run_ns;
        p.dispatches += @intCast(descs.len);
        p.runs += 1;
    }
};

/// A tensor's role across layers: its name less "blk.N.".
pub fn roleName(name: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, name, "blk.")) return name;
    const dot = std.mem.indexOfScalarPos(u8, name, 4, '.') orelse return name;
    return name[dot + 1 ..];
}

pub const MATRIX_VARIANTS = kernels.MAX_TOKENS;
/// The tiled kernels' token groups: 1, 2 and 4 (index log2).
pub const TILED_VARIANTS = 3;
/// The layouts a one-token matrix pass is tried in: lanes a thread (8 / lanes
/// threads a block), blocks a slot takes an iteration (kernels.Layout.unroll:
/// that many blocks' weights in flight at once) and blocks side by side
/// (kernels.Layout.slots: that many times the threads a row). Few long rows
/// (ffn_down: 2048 rows of 30 blocks) want many threads a row; many short
/// ones, fewer. Layout i is LAYOUTS[i]: lanes fastest, then slots, then
/// unroll.
pub const LAYOUT_LANES = [_]u32{ 1, 2, 4 };
pub const LAYOUT_SLOTS = [_]u32{ 1, 2, 4, 8 };
pub const LAYOUT_UNROLLS = [_]u32{ 1, 2, 4 };
/// The workgroups' threads of LAYOUTS' last part (one block an iteration):
/// four times the rows a workgroup, a quarter the workgroups (a 7680-row
/// pass is 1920 workgroups of 64 threads in the 1-lane 2-slot layout).
pub const WIDE_THREADS = 256;
pub const LAYOUTS = layouts: {
    const base = LAYOUT_LANES.len * LAYOUT_SLOTS.len * LAYOUT_UNROLLS.len;
    var out: [base + LAYOUT_LANES.len * LAYOUT_SLOTS.len]kernels.Layout = undefined;
    for (LAYOUT_UNROLLS, 0..) |un, ui| {
        for (LAYOUT_SLOTS, 0..) |sl, si| {
            for (LAYOUT_LANES, 0..) |la, li| out[(ui * LAYOUT_SLOTS.len + si) * LAYOUT_LANES.len + li] = .{ .lanes = la, .unroll = un, .slots = sl };
        }
    }
    for (LAYOUT_SLOTS, 0..) |sl, si| {
        for (LAYOUT_LANES, 0..) |la, li| out[base + si * LAYOUT_LANES.len + li] = .{ .lanes = la, .slots = sl, .threads = WIDE_THREADS };
    }
    break :layouts out;
};
/// A matrix shape of the model and the layout its one-token passes take,
/// with what each of LAYOUTS took a tensor when timed streaming over the
/// shape's `tensors` (ns; 0: not timed: it did not build for this GPU, or
/// the shape has fewer blocks than its step).
pub const Tuned = struct { q4: bool, rows: u32, blocks: u32, lanes: u32, unroll: u32 = 1, slots: u32 = 1, threads: u32 = 64, tensors: u32 = 0, ns: [LAYOUTS.len]u64 = @splat(0) };
pub const MAX_TUNED = 32;
/// Dispatches one call may send (Work's capacity).
pub const MAX_DISPATCHES = 4096;
/// Tokens a call sent as one dispatch list takes at most (forward). A longer
/// pass (forwardSees) builds and runs its dispatches a layer at a time: one
/// layer's fit Work where the whole pass's do not.
pub const WHOLE_TOKENS = 64;
/// Options.max_batch's ceiling: d1's passes are up to 2048 tokens.
pub const MAX_BATCH = 2048;
/// The runs of tokens a forwardSees pass may have after its state (d1 packs
/// up to 16 questions).
pub const MAX_SEEN_GROUPS = 32;
/// Rows residualRows reads at most a call.
pub const MAX_ROWS_OUT = 16;

/// A run of a seen pass's rows that all read the same keys: positions 0 up
/// to `seen` - 1, but for those from `hole_first` up to `hole_end` - 1
/// (kernels.AttnParams).
const Seen = struct { first: u32, count: u32, seen: u32, hole_first: u32, hole_end: u32 };

/// lfm3_executor.Sees as runs: the state's rows (they read every position
/// of the pass), then each group's (the state and the group itself). Null:
/// more runs than MAX_SEEN_GROUPS, or a group that is not one run of
/// positions (its rows would read keys a run cannot name).
fn seenRuns(sees: *const executor.Sees, n: u32, out: *[MAX_SEEN_GROUPS + 1]Seen) ?usize {
    if (sees.group.len < n) return null;
    var met = [_]bool{false} ** 256;
    var k: usize = 0;
    const state: u32 = @intCast(@min(sees.state, n));
    if (state > 0) {
        out[0] = .{ .first = 0, .count = state, .seen = n, .hole_first = 0, .hole_end = 0 };
        k = 1;
    }
    var t: u32 = state;
    while (t < n) {
        const g = sees.group[t];
        if (met[g]) return null;
        met[g] = true;
        var e = t + 1;
        while (e < n and sees.group[e] == g) e += 1;
        if (k == out.len) return null;
        out[k] = .{ .first = t, .count = e - t, .seen = e, .hole_first = state, .hole_end = t };
        k += 1;
        t = e;
    }
    return k;
}
const MAX_BINDINGS = 8;
const MAX_WORDS = 16;
const HALF_HEAD = kernels.HEAD_SIZE / 2;
/// A token row's bytes at most (8192 columns of Q6_K).
const MAX_ROW_BYTES = 8192 / quantized.QK_K * quantized.Q6_K_BLOCK_BYTES;
/// Staging chunk for uploads to `.device` memory without a CPU view.
const STAGING_BYTES = 4 << 20;

/// The caller's working storage: the kernels' KIR while they are built and
/// compiled, and each call's dispatch list. It must outlive the backend.
pub const Work = struct {
    insts: [16384]kir.Inst = undefined,
    tys: [16384]kir.Ty = undefined,
    // (the backends' working storage: kir_ir3 takes about 12 MB)
    compile_mem: [24 << 20]u8 align(16) = undefined,
    code: [512 << 10]u8 align(16) = undefined,
    dispatches: [MAX_DISPATCHES]gpu.Dispatch = undefined,
    /// What each dispatch is (diagnose mode's lines).
    descs: [MAX_DISPATCHES]Desc = undefined,
    buffers: [MAX_DISPATCHES * 4]Buffer = undefined,
    words: [MAX_DISPATCHES * 12]u32 = undefined,
};

/// The compiled kernels (programs in device memory).
const Programs = struct {
    q4k: [MATRIX_VARIANTS]?Program = @splat(null),
    q6k: [MATRIX_VARIANTS]?Program = @splat(null),
    /// One-token passes in each of LAYOUTS (null where it is the target's
    /// default, which q4k[0] and q6k[0] are, or does not build).
    q4k1: [LAYOUTS.len]?Program = @splat(null),
    q6k1: [LAYOUTS.len]?Program = @splat(null),
    /// Passes of 2..MATRIX_VARIANTS tokens in NARROW_LAYOUT (index tokens
    /// - 1; Options.narrow_tokens; null where not built).
    q4k_narrow: [MATRIX_VARIANTS]?Program = @splat(null),
    q6k_narrow: [MATRIX_VARIANTS]?Program = @splat(null),
    /// A prompt's parts: the tiled kernels, by token groups (1, 2, 4: 8 to
    /// 32 tokens a workgroup; null where it does not build for the GPU).
    q4k_tiled: [TILED_VARIANTS]?Program = @splat(null),
    q6k_tiled: [TILED_VARIANTS]?Program = @splat(null),
    /// A prompt's Q4_K parts on the tensor cores (Caps.mma, Options.mma),
    /// and Q6_K's (Options.mma_q6).
    q4k_mma: ?Program = null,
    q6k_mma: ?Program = null,
    norm_quant: ?Program = null,
    quant: ?Program = null,
    swiglu: ?Program = null,
    residual: ?Program = null,
    /// residual and the norm+quant after it in one dispatch (null: apart)
    residual_norm: ?Program = null,
    conv: ?Program = null,
    prepare: ?Program = null,
    scores_decode: ?Program = null,
    scores_prefill: ?Program = null,
    softmax: ?Program = null,
    values_decode: ?Program = null,
    values_prefill: ?Program = null,
    combine: ?Program = null,
    copy: ?Program = null,
    /// the memory's read speed (readSpeed; null: not built)
    read: ?Program = null,
    /// The compact row kernels (Options.compact; null where they do not
    /// build): norm+quant and residual+norm+quant for the model's hidden
    /// rows, swiglu+quant and quant one element a thread, conv and
    /// attention's combine with the quant after them.
    norm_quant2: ?Program = null,
    residual_norm2: ?Program = null,
    swiglu1: ?Program = null,
    quant1: ?Program = null,
    conv_quant: ?Program = null,
    combine_quant: ?Program = null,
    /// decode's attention values in one path (lfm3_kir.attnValuesWith)
    values_decode1: ?Program = null,
    /// prepare with its head norm's mean multiplied (lfm3_kir.prepareWith)
    prepare2: ?Program = null,
};

/// Activation buffers, sized for max_batch.
const Scratch = struct {
    hidden: Buffer = .{},
    normalized: Buffer = .{},
    mixed: Buffer = .{},
    query: Buffer = .{},
    key: Buffer = .{},
    value: Buffer = .{},
    gate: Buffer = .{},
    mixer: Buffer = .{},
    projected: Buffer = .{},
    ffn_gate: Buffer = .{},
    ffn_up: Buffer = .{},
    act_q: Buffer = .{},
    act_d: Buffer = .{},
    act_sums: Buffer = .{},
    scores: Buffer = .{},
    partial: Buffer = .{},
    /// (upload) the RoPE tables, written every call
    rope_full: Buffer = .{},
    rope_swa: Buffer = .{},
    /// (upload) token rows, when `hidden` has no CPU view
    input: Buffer = .{},
};

/// A sequence's state on the GPU: the KV cache and conv state in
/// lfm3_executor's layout. `cpu` is the executor's view of them: kv's and
/// conv's CPU views, or (kv without one) the host mirror's.
pub const Cache = struct {
    cpu: executor.Cache,
    kv: Buffer,
    /// (host) The executor's KV rows when `kv` has no CPU view.
    kv_host: ?Buffer = null,
    /// The executor's KV rows when `kv` has no CPU view and the caller gave
    /// memory of its own for them (newCacheWith): plain memory, no GPU's;
    /// the rows cross to and from it through the backend's stage, a piece
    /// at a time, only when the CPU takes the cache (toCpu) and gives it
    /// back. (A host mirror of every slot's KV cache held 512 MiB of the
    /// guest RAM a Hyper-V GPU partition lets the GPU map, about 1.25 GiB
    /// in all: galaxy-turing, 2026-11-22.)
    kv_cpu: []u8 = &.{},
    conv: Buffer,
    /// The CPU holds the KV rows (toCpu): they go to the GPU before its next
    /// call on this cache.
    kv_on_cpu: bool = false,
};

const MatrixInfo = struct { offset: u32, row_bytes: u32, rows: u32, blocks: u32, q4: bool, tensor: u16 };

/// The KV rows' trip between a cache with no CPU view and the caller's
/// memory (Cache.kv_cpu): pieces of this many bytes through the backend's
/// stage.
const KV_STAGE_BYTES: u64 = 4 << 20;

/// What a dispatch is, for diagnose mode's lines.
pub const Desc = struct {
    kernel: []const u8 = "",
    /// The layer (none: the inputs' copies, the output norm, the logits).
    layer: ?u8 = null,
    /// The tensor it reads (an index in the gguf Index).
    tensor: ?u16 = null,
    /// The call's tokens it takes.
    first: u32 = 0,
    count: u32 = 0,
};

/// A call's dispatches as they are written (in the Work).
/// The model file into `weights` (`.device`, the file's size rounded up
/// to 16 bytes): through its CPU view, or (VRAM without one: a GPU the CPU
/// cannot reach, the forwarded RTX's) through an `.upload` staging buffer,
/// `copy` (kernels.copy) moving each piece on the GPU. For this layer and
/// the audio ones (lfm3_any_audio, _codec, _hear).
pub fn fillWeights(dev: Device, file: gguf.Source, weights: Buffer, copy: ?*const Program, work: *Work) Error!void {
    const size = file.size;
    if (weights.cpu.len >= size) {
        var at: u64 = 0;
        while (at < size) {
            const n: usize = @intCast(@min(size - at, 4 << 20));
            if (!file.read(at, weights.cpu[@intCast(at)..][0..n])) return error.StorageNotMapped;
            at += n;
        }
        dev.toDevice(weights, 0, size);
        return;
    }
    const prog = copy orelse return error.Unsupported;
    if (weights.bytes < std.mem.alignForward(u64, size, 16) or size > std.math.maxInt(u32)) return error.Unsupported;
    const staging = try dev.alloc(STAGING_BYTES, .upload);
    defer dev.free(staging);
    var at: u64 = 0;
    while (at < size) {
        const n: usize = @intCast(@min(size - at, STAGING_BYTES));
        const padded = std.mem.alignForward(usize, n, 16);
        if (!file.read(at, staging.cpu[0..n])) return error.StorageNotMapped;
        @memset(staging.cpu[n..padded], 0);
        dev.toDevice(staging, 0, padded);
        const words: u32 = @intCast(padded / 16);
        var l = List{ .work = work };
        l.what = .{ .kernel = "copy" };
        try l.add(prog, kernels.copyGroups(words), &.{ staging, weights }, &.{ words, 0, @as(u32, @intCast(at)) });
        const fence = try dev.run(l.slice());
        try dev.wait(fence, std.math.maxInt(u64));
        at += n;
    }
}

pub const List = struct {
    work: *Work,
    n: usize = 0,
    nb: usize = 0,
    nw: usize = 0,
    /// What the next dispatches are (set before they are added).
    what: Desc = .{},

    pub fn add(l: *List, prog: *const Program, groups: [3]u32, buffers: []const Buffer, words: []const u32) Error!void {
        if (l.n >= l.work.dispatches.len or l.nb + buffers.len > l.work.buffers.len or l.nw + words.len > l.work.words.len) return error.StreamFull;
        const bs = l.work.buffers[l.nb..][0..buffers.len];
        @memcpy(bs, buffers);
        const ws = l.work.words[l.nw..][0..words.len];
        @memcpy(ws, words);
        l.nb += buffers.len;
        l.nw += words.len;
        l.work.dispatches[l.n] = .{ .prog = prog, .groups = groups, .buffers = bs, .params = ws };
        l.work.descs[l.n] = l.what;
        l.n += 1;
    }

    /// The next dispatches' kernel, tensor and tokens (in the same layer).
    pub fn named(l: *List, kernel: []const u8, tensor: ?u16, first: u32, count: u32) void {
        l.what.kernel = kernel;
        l.what.tensor = tensor;
        l.what.first = first;
        l.what.count = count;
    }

    pub fn slice(l: *const List) []const gpu.Dispatch {
        return l.work.dispatches[0..l.n];
    }
};

pub fn Backend(comptime tensor_capacity: usize) type {
    return struct {
        const Self = @This();

        dev: Device,
        caps: Caps,
        options: Options,
        plan: *const lfm3.Plan,
        index: *const gguf.Index(tensor_capacity),
        /// The model file the host gave init (token rows, the RoPE factors;
        /// the weights themselves when imported).
        file: gguf.Source,
        work: *Work,
        weights: Buffer = .{},
        /// The weights are the file's own memory (imported).
        imported: bool = false,
        model_size: u64,
        factors: [HALF_HEAD]f32 = @splat(1),
        has_factors: bool = false,
        s: Scratch = .{},
        /// (host) The last call's output-normed hidden row and logits.
        out_hidden: Buffer = .{},
        out_logits: Buffer = .{},
        /// (host) The conv state as a call found it: put back when the
        /// call fails, the GPU having written part of it.
        conv_snapshot: Buffer = .{},
        /// (host) residualRows' rows, where `hidden` has no CPU view (a
        /// backend for long passes only: max_batch over WHOLE_TOKENS).
        out_rows: Buffer = .{},
        /// (host) The KV rows' stage for caches whose rows the caller holds
        /// (Cache.kv_cpu): made the first time one crosses.
        kv_stage: Buffer = .{},
        /// (host) Options.influence's rows: a layer's input rows and its
        /// output rows, side by side; made the first time they are read.
        bi_rows: Buffer = .{},
        /// The pass under way is forwardSees': who reads whom on the
        /// full-attention layers.
        sees: ?*const executor.Sees = null,
        k: Programs = .{},
        /// Attention workgroups: query heads (of one KV head) and tokens.
        heads_per_group: u32 = 1,
        tokens_per_group: u32 = 1,
        /// GPU calls that did not finish (each one fell back to the CPU), and
        /// why the last one did not.
        lost: u32 = 0,
        last_failure: ?gpu.Error = null,
        /// Calls that took longer than options.timeout_us (and finished).
        slow: u32 = 0,
        /// Dispatches the last call sent, and every call's.
        dispatches: u32 = 0,
        total_dispatches: u64 = 0,
        /// The device's time for the last call (ns; 0 when it does not say).
        last_ns: u64 = 0,
        /// profileStep's call: each run's dispatch ends taken and added up.
        profiling: bool = false,
        prof: Profile = .{},
        prof_ends: [MAX_DISPATCHES]u64 = undefined,
        /// Why the last kernel did not compile.
        compile_error: ?anyerror = null,
        /// Each residual and the norm after it in one dispatch where the
        /// fused kernel built (locate turns it off: it checks them apart).
        fuse: bool = true,
        /// The rows of logits the next call makes (forwardRows), and the
        /// last call's (logitsAt).
        rows_ask: u32 = 1,
        rows_out: u32 = 1,
        /// Each matrix shape's layout for one-token passes (tuneMatrices).
        tuned: [MAX_TUNED]Tuned = undefined,
        n_tuned: usize = 0,

        /// Check the model, place the weights by the memory model, allocate
        /// everything, compile the kernels. `file` must outlive the backend,
        /// as must `work`.
        pub fn init(dev: Device, plan: *const lfm3.Plan, index: *const gguf.Index(tensor_capacity), file: gguf.Source, options: Options, work: *Work) Error!Self {
            try supported(plan, index, options, dev.caps);
            var self = Self{
                .dev = dev,
                .caps = dev.caps,
                .options = options,
                .plan = plan,
                .index = index,
                .file = file,
                .work = work,
                .model_size = file.size,
            };
            errdefer self.deinit();
            try self.compileAll();
            try self.placeWeights();
            try self.readFactors();
            try self.allocBuffers();
            self.tuneMatrices();
            return self;
        }

        /// Every buffer and program back to the device.
        pub fn deinit(self: *Self) void {
            const s = &self.s;
            const bufs = [_]*Buffer{ &s.hidden, &s.normalized, &s.mixed, &s.query, &s.key, &s.value, &s.gate, &s.mixer, &s.projected, &s.ffn_gate, &s.ffn_up, &s.act_q, &s.act_d, &s.act_sums, &s.scores, &s.partial, &s.rope_full, &s.rope_swa, &s.input, &self.out_hidden, &self.out_logits, &self.conv_snapshot };
            for (bufs) |b| self.release(b);
            self.release(&self.out_rows);
            self.release(&self.kv_stage);
            self.release(&self.bi_rows);
            if (!self.imported) self.release(&self.weights) else self.weights = .{};
            const k = &self.k;
            for (&k.q4k) |*p| self.unload(p);
            for (&k.q6k) |*p| self.unload(p);
            for (&k.q4k1) |*p| self.unload(p);
            for (&k.q6k1) |*p| self.unload(p);
            for (&k.q4k_narrow) |*p| self.unload(p);
            for (&k.q6k_narrow) |*p| self.unload(p);
            for (&k.q4k_tiled) |*p| self.unload(p);
            for (&k.q6k_tiled) |*p| self.unload(p);
            self.unload(&k.q4k_mma);
            self.unload(&k.q6k_mma);
            const progs = [_]*?Program{ &k.norm_quant, &k.quant, &k.swiglu, &k.residual, &k.residual_norm, &k.conv, &k.prepare, &k.scores_decode, &k.scores_prefill, &k.softmax, &k.values_decode, &k.values_prefill, &k.combine, &k.copy, &k.read, &k.norm_quant2, &k.residual_norm2, &k.swiglu1, &k.quant1, &k.conv_quant, &k.combine_quant, &k.values_decode1, &k.prepare2 };
            for (progs) |p| self.unload(p);
        }

        fn release(self: *Self, b: *Buffer) void {
            if (b.bytes != 0) self.dev.free(b.*);
            b.* = .{};
        }

        fn unload(self: *Self, p: *?Program) void {
            if (p.*) |*prog| self.dev.unload(prog);
            p.* = null;
        }

        // ── Kernels ──

        fn build(self: *Self, slot: *?Program, kernel: kernels.Error!kir.Kernel) Error!void {
            var k = kernel catch |e| {
                self.compile_error = e;
                return if (e == error.Unsupported) error.Unsupported else error.CompileFailed;
            };
            var cw = gpu.Work.init(&self.work.compile_mem);
            if (self.options.exact_sqrt) {
                // (the expansions' KIR in the compile memory's first part)
                const n = 2 * k.insts.len;
                const store = kir.Storage{ .insts = cw.take(kir.Inst, n) orelse return error.CompileFailed, .tys = cw.take(kir.Ty, n) orelse return error.CompileFailed };
                k = kir.expand(&k, self.caps, store) catch |e| {
                    self.compile_error = e;
                    return error.CompileFailed;
                };
            }
            const bin = gpu.compile(&k, self.caps, &cw, &self.work.code) catch |e| {
                self.compile_error = e;
                return error.CompileFailed;
            };
            slot.* = try self.dev.load(&bin);
        }

        fn compileAll(self: *Self) Error!void {
            const plan = self.plan;
            const caps = self.caps;
            const s = kir.Storage{ .insts = &self.work.insts, .tys = &self.work.tys };
            const used = formatsUsed(plan, self.index);
            for (0..@min(self.options.max_batch, MATRIX_VARIANTS)) |t| {
                const tokens: u32 = @intCast(t + 1);
                if (used.q4) try self.build(&self.k.q4k[t], kernels.matrix(s, caps, .q4_k, tokens));
                if (used.q6) try self.build(&self.k.q6k[t], kernels.matrix(s, caps, .q6_k, tokens));
            }
            // (the other layouts of one-token passes: one that does not
            // build for this GPU is left out)
            const default_lanes = kernels.Layout.of(caps).lanes;
            for (LAYOUTS, 0..) |lay, li| {
                if (lay.lanes == default_lanes and lay.unroll == 1 and lay.slots == 1 and lay.threads == 64) continue;
                if (used.q4) self.build(&self.k.q4k1[li], kernels.matrixWith(s, caps, lay, .q4_k, 1)) catch {
                    self.k.q4k1[li] = null;
                };
                if (used.q6) self.build(&self.k.q6k1[li], kernels.matrixWith(s, caps, lay, .q6_k, 1)) catch {
                    self.k.q6k1[li] = null;
                };
            }
            self.compile_error = null;
            // (the narrow passes of 2.. tokens: each that builds)
            for (1..@min(self.options.max_batch, MATRIX_VARIANTS)) |t| {
                const tokens: u32 = @intCast(t + 1);
                if (used.q4) self.build(&self.k.q4k_narrow[t], kernels.matrixWith(s, caps, NARROW_LAYOUT, .q4_k, tokens)) catch {
                    self.k.q4k_narrow[t] = null;
                };
                if (used.q6) self.build(&self.k.q6k_narrow[t], kernels.matrixWith(s, caps, NARROW_LAYOUT, .q6_k, tokens)) catch {
                    self.k.q6k_narrow[t] = null;
                };
            }
            self.compile_error = null;
            // (a prompt's parts: each tiled variant that builds for this GPU)
            const tiled_from = self.tiledFrom();
            if (tiled_from != 0 and self.options.max_batch >= tiled_from) {
                for (0..TILED_VARIANTS) |gi| {
                    const groups: u32 = @as(u32, 1) << @intCast(gi);
                    if (used.q4) self.build(&self.k.q4k_tiled[gi], kernels.matrixTiled(s, caps, .q4_k, groups)) catch {
                        self.k.q4k_tiled[gi] = null;
                    };
                    if (used.q6) self.build(&self.k.q6k_tiled[gi], kernels.matrixTiled(s, caps, .q6_k, groups)) catch {
                        self.k.q6k_tiled[gi] = null;
                    };
                }
                if (used.q4 and self.options.mma and caps.mma) self.build(&self.k.q4k_mma, kernels.matrixMma(s, caps, .q4_k)) catch {
                    self.k.q4k_mma = null;
                };
                // (built with mma, so a host can time it against the tiled
                // kernel: Options.mma_q6 says which runs)
                if (used.q6 and self.options.mma and caps.mma) self.build(&self.k.q6k_mma, kernels.matrixMma(s, caps, .q6_k)) catch {
                    self.k.q6k_mma = null;
                };
                self.compile_error = null;
            }
            try self.build(&self.k.norm_quant, kernels.quant(s, caps, .norm));
            try self.build(&self.k.quant, kernels.quant(s, caps, .plain));
            try self.build(&self.k.swiglu, kernels.quant(s, caps, .swiglu));
            try self.build(&self.k.residual, kernels.residual(s, caps, plan.sandwich_norms));
            // (fused where it builds; apart otherwise, the same bits)
            self.build(&self.k.residual_norm, kernels.residualNormQuant(s, caps, plan.sandwich_norms)) catch {
                self.k.residual_norm = null;
            };
            self.compile_error = null;
            try self.build(&self.k.copy, kernels.copy(s, caps));
            self.build(&self.k.read, kernels.readProbe(s, caps)) catch {
                self.k.read = null;
            };
            self.compile_error = null;
            if (plan.conv_layer_count > 0) try self.build(&self.k.conv, kernels.conv(s, caps, plan.conv_kernel));
            if (plan.attention_layer_count > 0) {
                const group = plan.head_count / attentionGroupSize(plan);
                const hg = @min(group, kernels.MAX_ROWS);
                self.heads_per_group = hg;
                self.tokens_per_group = 1;
                try self.build(&self.k.prepare, kernels.prepare(s, caps));
                try self.build(&self.k.scores_decode, kernels.attnScores(s, caps, hg, 1));
                try self.build(&self.k.values_decode, kernels.attnValues(s, caps, hg, 1));
                // The prefill tiles: as many tokens a workgroup as the
                // target's registers take (8 rows, else fewer; one token
                // is the decode kernels').
                var tt = kernels.MAX_ROWS / hg;
                while (self.options.tiled_attention and tt > 1 and self.options.max_batch > 1) : (tt /= 2) {
                    self.build(&self.k.scores_prefill, kernels.attnScores(s, caps, hg, tt)) catch |e| {
                        if (e != error.CompileFailed) return e;
                        continue;
                    };
                    self.build(&self.k.values_prefill, kernels.attnValues(s, caps, hg, tt)) catch |e| {
                        self.unload(&self.k.scores_prefill);
                        if (e != error.CompileFailed) return e;
                        continue;
                    };
                    self.tokens_per_group = tt;
                    self.compile_error = null;
                    break;
                }
                try self.build(&self.k.softmax, kernels.attnSoftmax(s, caps));
                try self.build(&self.k.combine, kernels.attnCombine(s, caps));
            }
            // (the compact row kernels: each one that builds for this GPU)
            const compact = [_]struct { slot: *?Program, k: kernels.Error!kir.Kernel }{
                .{ .slot = &self.k.norm_quant2, .k = kernels.normQuant2(s, caps, plan.hidden_size) },
                .{ .slot = &self.k.residual_norm2, .k = kernels.residualNormQuant2(s, caps, plan.hidden_size, plan.sandwich_norms) },
                .{ .slot = &self.k.swiglu1, .k = kernels.quant1(s, caps, .swiglu) },
                .{ .slot = &self.k.quant1, .k = kernels.quant1(s, caps, .plain) },
            };
            for (compact) |c| self.build(c.slot, c.k) catch {
                c.slot.* = null;
            };
            if (plan.conv_layer_count > 0 and plan.hidden_size % kernels.QK_K == 0) self.build(&self.k.conv_quant, kernels.convQuant(s, caps, plan.conv_kernel)) catch {
                self.k.conv_quant = null;
            };
            if (plan.attention_layer_count > 0 and plan.head_count % 2 == 0) self.build(&self.k.combine_quant, kernels.attnCombineQuant(s, caps)) catch {
                self.k.combine_quant = null;
            };
            if (plan.attention_layer_count > 0) self.build(&self.k.values_decode1, kernels.attnValuesWith(s, caps, self.heads_per_group, 1, true)) catch {
                self.k.values_decode1 = null;
            };
            if (plan.attention_layer_count > 0) self.build(&self.k.prepare2, kernels.prepareWith(s, caps, true)) catch {
                self.k.prepare2 = null;
            };
            self.compile_error = null;
        }

        /// A compact kernel, when Options.compact and it built.
        fn compactOf(self: *const Self, p: *const ?Program) ?*const Program {
            if (!self.options.compact) return null;
            return if (p.*) |*pp| pp else null;
        }

        // ── Memory ──

        /// The weights by the memory model: the file itself (imported), or
        /// a copy in `.device` memory.
        fn placeWeights(self: *Self) Error!void {
            const size = self.file.size;
            if (size > std.math.maxInt(u32)) return error.Unsupported;
            if (self.options.import and self.caps.memory == .unified and self.caps.import) {
                if (self.file.view(0, @intCast(size), 16)) |bytes| {
                    if (self.dev.import(@constCast(bytes))) |b| {
                        self.weights = b;
                        self.imported = true;
                        return;
                    }
                }
            }
            // (whole 16-byte words: the staging path copies them)
            self.weights = try self.dev.alloc(std.mem.alignForward(u64, size, 16), .device);
            try fillWeights(self.dev, self.file, self.weights, if (self.k.copy) |*c| c else null, self.work);
        }

        fn copyInto(self: *Self, l: *List, from: Buffer, from_off: u32, to: Buffer, to_off: u32, words: u32) Error!void {
            l.what = .{ .kernel = "copy" };
            try l.add(&self.k.copy.?, kernels.copyGroups(words), &.{ from, to }, &.{ words, from_off, to_off });
        }

        /// The GPU's memory speed now, in GB/s by its own timestamps: the
        /// weights' first `bytes` (up to 64 MiB) copied to memory of the
        /// device's own, read and written (2 x bytes moved). null: it keeps
        /// no timestamps, or there is no memory for the copy. A clock or
        /// power state shows here first (legion22: matrices 3 times faster
        /// once the GPU had been busy a while). A copy that fits the GPU's
        /// last-level cache (GB206's L2: 32 MiB) measures the cache, not
        /// the memory: readSpeed is the memory's figure.
        pub fn copySpeed(self: *Self, bytes: u64) ?f64 {
            const n = @min(bytes, 64 << 20, self.weights.bytes) / 16 * 16;
            if (n < 16 or n > std.math.maxInt(u32)) return null;
            const tmp = self.dev.alloc(n, .device) catch return null;
            defer self.dev.free(tmp);
            var l = List{ .work = self.work };
            var at: u64 = 0;
            while (at < n) {
                const words: u32 = @intCast(@min((n - at) / 16, 1 << 20));
                self.copyInto(&l, self.weights, @intCast(at), tmp, @intCast(at), words) catch return null;
                at += @as(u64, words) * 16;
            }
            self.runNow(&l) catch return null;
            const ns = self.dev.lastRunNs();
            if (ns == 0) return null;
            return @as(f64, @floatFromInt(2 * n)) / @as(f64, @floatFromInt(ns));
        }

        /// The memory's read speed now, in GB/s by the GPU's timestamps: the
        /// weights' first `bytes` (all of them at most) read once, nothing
        /// written. Larger than the GPU's caches (a few hundred MiB), it is
        /// the memory's own (VRAM on a discrete GPU, the shared DRAM on a
        /// unified one). null: no read kernel, no timestamps, or no room for
        /// its 16-byte targets.
        pub fn readSpeed(self: *Self, bytes: u64) ?f64 {
            const prog = if (self.k.read) |*p| p else return null;
            const n = @min(bytes, self.weights.bytes) / 16 * 16;
            if (n < 16 or n > std.math.maxInt(u32)) return null;
            const PIECE: u64 = 16 << 20;
            const pieces = (n + PIECE - 1) / PIECE;
            if (pieces > 64) return null;
            // a 16-byte target each, so no piece waits for another
            const tmp = self.dev.alloc(pieces * 256, .device) catch return null;
            defer self.dev.free(tmp);
            var l = List{ .work = self.work };
            l.what = .{ .kernel = "read probe" };
            var at: u64 = 0;
            var i: u64 = 0;
            while (at < n) : (i += 1) {
                const words: u32 = @intCast(@min(n - at, PIECE) / 16);
                var to = tmp;
                to.gpu += i * 256;
                to.bytes = 16;
                to.cpu = &.{};
                l.add(prog, kernels.copyGroups(words), &.{ self.weights, to }, &.{ words, @intCast(at), 0x5a5a_a5a5 }) catch return null;
                at += @as(u64, words) * 16;
            }
            self.runNow(&l) catch return null;
            const ns = self.dev.lastRunNs();
            if (ns == 0) return null;
            return @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(ns));
        }

        /// fetchProbe's launches of its smallest probe in one run: each
        /// after the one before, and apart (ns, the run's GPU time).
        pub const CHAIN = 32;
        pub const LaunchChain = struct { dependent_ns: u64 = 0, apart_ns: u64 = 0 };

        /// The probes fetchProbe times: (instructions of work, straight).
        pub const FETCH_PROBES = [_]struct { n: u32, loop: bool }{
            .{ .n = 64, .loop = false },
            .{ .n = 1024, .loop = false },
            .{ .n = 4096, .loop = false },
            .{ .n = 4096, .loop = true },
            .{ .n = 65536, .loop = true },
        };

        /// What a launch's code costs on this GPU: each of FETCH_PROBES
        /// (lfm3_kir.fetchProbe: one warp, the same multiply-adds straight
        /// or as a loop of PROBE_BODY) alone in a run, the best of three
        /// runs, its time (ns, the run's GPU time) and its instructions as
        /// compiled; also the same probe twice in one run, the second's
        /// code fetched again or not. False: no timestamps, or a probe did
        /// not build or run.
        pub fn fetchProbe(self: *Self, ns: *[FETCH_PROBES.len]u64, sizes: *[FETCH_PROBES.len]u32, twice_ns: *[FETCH_PROBES.len]u64, chain: *LaunchChain) bool {
            twice_ns.* = @splat(0);
            const s = kir.Storage{ .insts = &self.work.insts, .tys = &self.work.tys };
            const out = self.dev.alloc(256, .device) catch return false;
            defer self.dev.free(out);
            for (FETCH_PROBES, 0..) |pr, i| {
                var prog: ?Program = null;
                self.build(&prog, kernels.fetchProbe(s, self.caps, pr.n, pr.loop)) catch return false;
                defer self.unload(&prog);
                sizes[i] = prog.?.bin.extra[gpu.nvidia_device.kir_sm120.EXTRA_INSTRUCTIONS];
                var best: u64 = std.math.maxInt(u64);
                for (0..3) |_| {
                    var l = List{ .work = self.work };
                    l.what = .{ .kernel = "fetch probe" };
                    l.add(&prog.?, .{ 1, 1, 1 }, &.{out}, &.{}) catch return false;
                    self.runNow(&l) catch return false;
                    const t = self.dev.lastRunNs();
                    if (t == 0) return false;
                    best = @min(best, t);
                }
                ns[i] = best;
                // (the smallest: CHAIN launches of it in a run, each after
                // the one before (one output: a barrier between each), and
                // apart (an output each: none): a launch's floor)
                if (i == 0) {
                    const many = self.dev.alloc(CHAIN * 256, .device) catch return false;
                    defer self.dev.free(many);
                    for ([_]bool{ true, false }) |dependent| {
                        var l = List{ .work = self.work };
                        l.what = .{ .kernel = "fetch probe" };
                        for (0..CHAIN) |c| {
                            var o = many;
                            if (!dependent) o.gpu += c * 256;
                            o.bytes = 16;
                            o.cpu = &.{};
                            l.add(&prog.?, .{ 1, 1, 1 }, &.{o}, &.{}) catch return false;
                        }
                        self.runNow(&l) catch return false;
                        if (dependent) chain.dependent_ns = self.dev.lastRunNs() else chain.apart_ns = self.dev.lastRunNs();
                    }
                }
                // (each straight one twice in a run: a barrier between, as
                // two dependent launches; the second's code fetched again,
                // or kept where it fits)
                if (!pr.loop) {
                    var l = List{ .work = self.work };
                    l.what = .{ .kernel = "fetch probe" };
                    l.add(&prog.?, .{ 1, 1, 1 }, &.{out}, &.{}) catch return false;
                    l.add(&prog.?, .{ 1, 1, 1 }, &.{out}, &.{}) catch return false;
                    self.runNow(&l) catch return false;
                    twice_ns[i] = self.dev.lastRunNs();
                }
            }
            return true;
        }

        /// The KV stage (made the first time).
        fn stage(self: *Self) Error!Buffer {
            if (self.kv_stage.bytes == 0) self.kv_stage = try self.dev.alloc(KV_STAGE_BYTES, .host);
            return self.kv_stage;
        }

        /// The KV rows from the GPU into the caller's memory, a piece at a
        /// time through the stage.
        fn kvDown(self: *Self, c: *Cache) Error!void {
            const st = try self.stage();
            var at: u64 = 0;
            while (at < c.kv_cpu.len) {
                const n = @min(c.kv_cpu.len - at, KV_STAGE_BYTES);
                var l = List{ .work = self.work };
                try self.copyInto(&l, c.kv, @intCast(at), st, 0, @intCast(n / 16));
                try self.runNow(&l);
                self.dev.fromDevice(st, 0, n);
                @memcpy(c.kv_cpu[@intCast(at)..][0..@intCast(n)], st.cpu[0..@intCast(n)]);
                at += n;
            }
        }

        /// The caller's KV rows back to the GPU, a piece at a time.
        fn kvUp(self: *Self, c: *Cache) Error!void {
            const st = try self.stage();
            var at: u64 = 0;
            while (at < c.kv_cpu.len) {
                const n = @min(c.kv_cpu.len - at, KV_STAGE_BYTES);
                @memcpy(st.cpu[0..@intCast(n)], c.kv_cpu[@intCast(at)..][0..@intCast(n)]);
                self.dev.toDevice(st, 0, n);
                var l = List{ .work = self.work };
                try self.copyInto(&l, st, 0, c.kv, @intCast(at), @intCast(n / 16));
                try self.runNow(&l);
                at += n;
            }
        }

        /// The bytes a cache of `context` positions keeps its KV rows in
        /// (what newCacheWith's kv_cpu holds at least).
        pub fn kvBytes(self: *const Self, context: u32) Error!u64 {
            const kv_n = if (self.plan.attention_layer_count > 0) try executor.requiredKvElements(self.plan, context) else 0;
            return @max(kv_n * 2, 16);
        }

        fn runNow(self: *Self, l: *const List) Error!void {
            if (l.n == 0) return;
            const fence = try self.dev.run(l.slice());
            try self.dev.wait(fence, std.math.maxInt(u64));
        }

        /// The full layers' RoPE frequency factors (from the file, once).
        fn readFactors(self: *Self) Error!void {
            const plan = self.plan;
            if (plan.attention_layer_count == 0 or !plan.rope_factors.present()) return;
            const t = try self.tensorOf(plan.rope_factors);
            if (t.ggml_type != 0 or t.byte_size != HALF_HEAD * 4) return error.InvalidPlan;
            if (!self.file.read(t.file_offset, std.mem.sliceAsBytes(&self.factors))) return error.StorageNotMapped;
            self.has_factors = true;
        }

        fn allocBuffers(self: *Self) Error!void {
            const plan = self.plan;
            const b: u64 = self.options.max_batch;
            const h: u64 = plan.hidden_size;
            const ff: u64 = plan.feed_forward_size;
            const q: u64 = plan.queryWidth();
            const kvw: u64 = @as(u64, plan.max_kv_head_count) * plan.head_size;
            const widest = @max(@max(h, q), ff);
            const d = self.dev;
            const s = &self.s;
            s.hidden = try d.alloc(b * h * 4, .device);
            s.normalized = try d.alloc(b * h * 4, .device);
            s.mixed = try d.alloc(b * 3 * h * 4, .device);
            s.query = try d.alloc(b * @max(q, 1) * 4, .device);
            s.key = try d.alloc(b * @max(kvw, 1) * 4, .device);
            s.value = try d.alloc(b * @max(kvw, 1) * 4, .device);
            s.gate = try d.alloc(b * @max(plan.head_count, 1) * 4, .device);
            s.mixer = try d.alloc(b * @max(q, h) * 4, .device);
            s.projected = try d.alloc(b * h * 4, .device);
            s.ffn_gate = try d.alloc(b * ff * 4, .device);
            s.ffn_up = try d.alloc(b * ff * 4, .device);
            s.act_q = try d.alloc(b * widest, .device);
            s.act_d = try d.alloc(b * widest / quantized.QK_K * 4, .device);
            s.act_sums = try d.alloc(b * widest / 16 * 2, .device);
            if (plan.attention_layer_count > 0) {
                const at: u64 = @min(self.attentionTokens(), self.options.max_batch);
                s.scores = try d.alloc(at * plan.head_count * @as(u64, self.options.max_span) * 4, .device);
                s.partial = try d.alloc(at * plan.head_count * @as(u64, self.chunks()) * kernels.HEAD_SIZE * 4, .device);
                const rope_bytes = b * HALF_HEAD * 2 * 4;
                s.rope_full = try d.alloc(rope_bytes, .upload);
                s.rope_swa = try d.alloc(rope_bytes, .upload);
            }
            if (s.hidden.cpu.len == 0) s.input = try d.alloc(b * h * 4, .upload);
            // (rows of the last positions' logits a call may ask for: forwardRows)
            const rows: u64 = if (self.options.max_batch > 1) MAX_LOGIT_ROWS else 1;
            self.out_hidden = try d.alloc(rows * h * 4, .host);
            self.out_logits = try d.alloc(rows * @as(u64, plan.vocabulary_size) * 4, .host);
            self.conv_snapshot = try d.alloc(@max(try executor.requiredConvElements(plan), 1) * 4, .host);
            if (self.options.max_batch > WHOLE_TOKENS and s.hidden.cpu.len == 0) self.out_rows = try d.alloc(MAX_ROWS_OUT * h * 4, .host);
        }

        /// Partial outputs a row: the value chunks a span of max_span meets.
        fn chunks(self: *const Self) u32 {
            return self.options.max_span / kernels.VALUE_CHUNK + 2;
        }

        /// The model file in GPU memory (or the file itself where the
        /// weights are it, or the GPU's copy has no CPU view), for the CPU
        /// executor (fallback, and the parts that stay on the CPU).
        pub fn source(self: *const Self) gguf.Source {
            if (self.imported or self.weights.cpu.len < self.model_size) return self.file;
            return .{ .context = self, .size = self.model_size, .read_at = readAt, .map_at = mapAt };
        }

        fn readAt(context: *const anyopaque, offset: u64, destination: []u8) bool {
            const self: *const Self = @ptrCast(@alignCast(context));
            if (offset > self.model_size or destination.len > self.model_size - offset) return false;
            @memcpy(destination, self.weights.cpu[@intCast(offset)..][0..destination.len]);
            return true;
        }

        fn mapAt(context: *const anyopaque, offset: u64, length: usize, alignment: usize) ?[*]const u8 {
            const self: *const Self = @ptrCast(@alignCast(context));
            if (offset > self.model_size or length > self.model_size - offset) return null;
            const p = self.weights.cpu[@intCast(offset)..].ptr;
            if (@intFromPtr(p) % alignment != 0) return null;
            return p;
        }

        /// A sequence's state for `context` positions, zeroed (position 0).
        pub fn newCache(self: *Self, context: u32) Error!Cache {
            return self.newCacheWith(context, null);
        }

        /// The same, the executor's KV rows in `kv_cpu` (the caller's
        /// memory, at least kvBytes(context)) when the device's KV cache has
        /// no CPU view, instead of a host mirror the GPU maps.
        pub fn newCacheWith(self: *Self, context: u32, kv_cpu: ?[]u8) Error!Cache {
            const kv_n = if (self.plan.attention_layer_count > 0) try executor.requiredKvElements(self.plan, context) else 0;
            const conv_n = try executor.requiredConvElements(self.plan);
            const kv_bytes: u64 = @max(kv_n * 2, 16);
            if (kv_bytes > std.math.maxInt(u32)) return error.ContextCapacity;
            const kv = try self.dev.alloc(kv_bytes, .device);
            errdefer self.dev.free(kv);
            const conv = try self.dev.alloc(@max(conv_n, 1) * 4, .host);
            errdefer self.dev.free(conv);
            var c = Cache{ .cpu = undefined, .kv = kv, .conv = conv };
            var view: []u8 = kv.cpu;
            if (kv.cpu.len == 0 and kv_cpu != null and kv_cpu.?.len >= kv_bytes and kv_bytes % 16 == 0) {
                // (the caller's memory: fresh device memory reads as zeros,
                // and so does this)
                c.kv_cpu = kv_cpu.?[0..@intCast(kv_bytes)];
                view = c.kv_cpu;
                @memset(view, 0);
            } else if (kv.cpu.len == 0) {
                const mirror = try self.dev.alloc(kv_bytes, .host);
                c.kv_host = mirror;
                view = mirror.cpu;
                @memset(view, 0);
                // (fresh device memory reads as zeros; the mirror matches it)
            } else {
                @memset(kv.cpu, 0);
                self.dev.toDevice(kv, 0, kv.bytes);
            }
            @memset(conv.cpu, 0);
            self.dev.toDevice(conv, 0, conv.bytes);
            const kv_view: []u16 = @alignCast(std.mem.bytesAsSlice(u16, view[0 .. kv_n * 2]));
            const conv_view: []f32 = @alignCast(std.mem.bytesAsSlice(f32, conv.cpu[0 .. conv_n * 4]));
            c.cpu = .{ .kv = kv_view, .conv = conv_view, .context = context };
            return c;
        }

        pub fn freeCache(self: *Self, c: *Cache) void {
            self.dev.free(c.kv);
            if (c.kv_host) |m| self.dev.free(m);
            self.dev.free(c.conv);
            c.* = undefined;
        }

        /// Hand the cache to the CPU: call before running the CPU executor on
        /// c.cpu. The next GPU call on it takes the KV rows back.
        pub fn toCpu(self: *Self, c: *Cache) void {
            if (c.kv_on_cpu) return;
            if (c.kv_host) |m| {
                var l = List{ .work = self.work };
                self.copyInto(&l, c.kv, 0, m, 0, @intCast(c.kv.bytes / 16)) catch return;
                self.runNow(&l) catch return;
                self.dev.fromDevice(m, 0, m.bytes);
            } else if (c.kv_cpu.len != 0) {
                self.kvDown(c) catch return;
            } else {
                self.dev.fromDevice(c.kv, 0, c.kv.bytes);
            }
            c.kv_on_cpu = true;
        }

        /// After the last call with Output.hidden or .logits: the output-normed
        /// hidden state of its last position.
        pub fn hidden(self: *const Self) []const f32 {
            const v: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, self.out_hidden.cpu));
            const h = self.plan.hidden_size;
            return v[(self.rows_out - 1) * h ..][0..h];
        }

        /// After a call with Output.logits: the scores of its last position.
        pub fn logits(self: *const Self) []const f32 {
            return self.logitsAt(self.rows_out - 1);
        }

        /// After forwardRows: the scores of row `i` of the call's last
        /// rows_out positions (0: the first of them).
        pub fn logitsAt(self: *const Self, i: usize) []const f32 {
            const v: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, self.out_logits.cpu));
            const vocab = self.plan.vocabulary_size;
            return v[i * vocab ..][0..vocab];
        }

        /// `input` as forward with Output.logits, and the logits of each of
        /// its last `rows` positions (1 to MAX_LOGIT_ROWS, at most its
        /// tokens): logitsAt(0 .. rows - 1), the last logits(). Each row's
        /// the output norm and matrix's as the last position's (the CPU's
        /// bits each). The greedy token of the last.
        pub fn forwardRows(self: *Self, c: *Cache, input: executor.Input, rows: u32) Error!?u32 {
            const count: usize = switch (input) {
                .tokens => |t| t.len,
                .embeddings => |e| e.len / self.plan.hidden_size,
            };
            if (rows < 1 or rows > count or rows > MAX_LOGIT_ROWS or (rows > 1 and self.options.max_batch < 2)) return error.BatchCapacity;
            self.rows_ask = rows;
            defer self.rows_ask = 1;
            return self.forward(c, input, .logits);
        }

        /// Run `input` at the cache's next positions (as the CPU's
        /// forwardInput) and advance it. With Output.logits, the greedy
        /// token. error.DeviceLost or error.LongContext: the cache is as it
        /// was, and toCpu() + the CPU executor can do the call.
        pub fn forward(self: *Self, c: *Cache, input: executor.Input, output: executor.Output) Error!?u32 {
            const clock = self.options.clock;
            const t0: u64 = if (self.profiling) (if (clock) |f| f() else 0) else 0;
            var call = try self.begin(c, input, output);
            const t1: u64 = if (self.profiling) (if (clock) |f| f() else 0) else 0;
            const l = &call.list;
            const count = call.count;
            const cache = &c.cpu;
            var ns: u64 = 0;
            if (self.options.diagnose) |log| {
                for (l.slice(), 0..) |*d, i| {
                    var buf: [256]u8 = undefined;
                    const what = self.describe(l, i, count, &buf);
                    log(what);
                    const fence = self.dev.run(d[0..1]) catch |e| return self.diagnoseFailed(log, c, e, what);
                    self.dev.wait(fence, self.options.diagnose_timeout_us) catch |e| {
                        if (e != error.Timeout) return self.diagnoseFailed(log, c, e, what);
                        var b2: [320]u8 = undefined;
                        log(std.fmt.bufPrint(&b2, "lfm3-any: still running after {d} ms (a hang?): {s}", .{ self.options.diagnose_timeout_us / 1000, what["lfm3-any: ".len..] }) catch what);
                        self.slow += 1;
                        self.dev.wait(fence, std.math.maxInt(u64)) catch |e2| return self.diagnoseFailed(log, c, e2, what);
                    };
                    ns += self.dev.lastRunNs();
                }
                var b3: [128]u8 = undefined;
                log(std.fmt.bufPrint(&b3, "lfm3-any: forward of {d} tokens at position {d}: all {d} dispatches done", .{ count, cache.position, l.n }) catch "lfm3-any: forward done");
            } else if (self.options.influence) |inf| {
                ns = try self.runMeasured(c, l, @intCast(count), inf);
            } else {
                var at: usize = 0;
                const most = @max(1, @min(self.options.max_run, self.dev.caps.max_run));
                while (at < l.n) {
                    const part = l.slice()[at..@min(l.n, at + most)];
                    const fence = self.dev.run(part) catch |e| return self.failed(c, e);
                    self.finish(fence) catch |e| return self.failed(c, e);
                    const run_ns = self.dev.lastRunNs();
                    if (self.profiling) {
                        const got = self.dev.dispatchNs(self.prof_ends[0..part.len]);
                        if (got == part.len) self.prof.addRun(l.work.descs[at..][0..part.len], self.prof_ends[0..part.len], run_ns, Roles{ .b = self });
                    }
                    ns += run_ns;
                    at += part.len;
                }
            }
            self.last_ns = ns;
            const t2: u64 = if (self.profiling) (if (clock) |f| f() else 0) else 0;
            const token_out = self.complete(c, &call, output);
            if (self.profiling and t0 != 0) {
                const t3 = clock.?();
                self.prof.begin_ns += t1 -| t0;
                self.prof.runs_ns += t2 -| t1;
                self.prof.complete_ns += t3 -| t2;
            }
            return token_out;
        }

        /// One whole pass from position 0 with a visibility rule on the
        /// full-attention layers, as the CPU's executor.forwardSees with
        /// Output.none (d1's sets: the state's rows read every position, a
        /// question's the state and itself): up to Options.max_batch tokens,
        /// a layer's dispatches built and run at a time. Afterwards
        /// residualRows gives its final rows. error.DeviceLost,
        /// error.LongContext, error.BatchCapacity or error.Unsupported (a
        /// rule that is not a state and then one run a group): the cache is
        /// as it was, and the CPU executor can do the pass.
        pub fn forwardSees(self: *Self, c: *Cache, tokens: []const u32, sees: *const executor.Sees) Error!void {
            const cache = &c.cpu;
            const plan = self.plan;
            const h: usize = plan.hidden_size;
            const count = tokens.len;
            if (cache.position != 0) return error.ContextCapacity;
            if (count == 0 or count > self.options.max_batch) return error.BatchCapacity;
            for (tokens) |token| {
                if (token >= plan.vocabulary_size) return error.InvalidToken;
            }
            if (count > cache.context) return error.ContextCapacity;
            // (a full layer's rows read up to the whole pass)
            if (count > self.options.max_span) return error.LongContext;
            const n: u32 = @intCast(count);
            var runs: [MAX_SEEN_GROUPS + 1]Seen = undefined;
            _ = seenRuns(sees, n, &runs) orelse return error.Unsupported;
            var l = List{ .work = self.work };
            // (as begin: the CPU's KV rows and conv state to the GPU, the
            // conv state kept for a pass that fails; the tokens' rows; RoPE)
            const kv_back = c.kv_on_cpu;
            if (kv_back) {
                if (c.kv_host) |m| {
                    self.dev.toDevice(m, 0, m.bytes);
                    try self.copyInto(&l, m, 0, c.kv, 0, @intCast(c.kv.bytes / 16));
                } else if (c.kv_cpu.len != 0) {
                    // (before the call's own dispatches: its list is empty)
                    try self.kvUp(c);
                } else self.dev.toDevice(c.kv, 0, c.kv.bytes);
            }
            const conv_bytes = cache.conv.len * 4;
            self.dev.toDevice(c.conv, 0, conv_bytes);
            @memcpy(self.conv_snapshot.cpu[0..conv_bytes], c.conv.cpu[0..conv_bytes]);
            const direct = self.s.hidden.cpu.len != 0;
            const rows_buf = if (direct) self.s.hidden else self.s.input;
            const hid: []f32 = @alignCast(std.mem.bytesAsSlice(f32, rows_buf.cpu[0 .. count * h * 4]));
            for (tokens, 0..) |token, slot| try self.embed(token, hid[slot * h ..][0..h]);
            self.dev.toDevice(rows_buf, 0, count * h * 4);
            if (!direct) try self.copyInto(&l, self.s.input, 0, self.s.hidden, 0, @intCast(count * h * 4 / 16));
            if (plan.attention_layer_count > 0) {
                const factors: ?[]const f32 = if (self.has_factors) &self.factors else null;
                kernels.ropeTable(@alignCast(std.mem.bytesAsSlice(f32, self.s.rope_full.cpu)), 0, count, plan.head_size, plan.rope_frequency_base, factors);
                kernels.ropeTable(@alignCast(std.mem.bytesAsSlice(f32, self.s.rope_swa.cpu)), 0, count, plan.head_size, plan.rope_frequency_base_swa, null);
                self.dev.toDevice(self.s.rope_full, 0, count * HALF_HEAD * 8);
                self.dev.toDevice(self.s.rope_swa, 0, count * HALF_HEAD * 8);
            }
            self.sees = sees;
            defer self.sees = null;
            var sent: usize = 0;
            var ns: u64 = 0;
            // (Options.influence: the rows before the first layer, then
            // after each)
            const inf = if (self.options.diagnose == null) self.options.influence else null;
            var half: u1 = 0;
            var before: []const f32 = &.{};
            if (inf != null) {
                ns += try self.runList(c, &l);
                sent += l.n;
                l = List{ .work = self.work };
                before = try self.rowsBack(c, &l, n, half);
            }
            // (the layers the plan runs: one it leaves out is the identity)
            var ran = false;
            var li = plan.nextRun(null);
            while (li < plan.layer_count) : (li = plan.nextRun(li)) {
                l.what = .{ .layer = @intCast(li) };
                // (the last layer's residual stays as it is: the rows the
                // caller reads are before the output norm)
                const after = plan.nextRun(li);
                const next: ?NextNorm = if (after < plan.layer_count)
                    .{ .norm = plan.layers[after].attn_norm, .rows = n, .out = self.s.normalized }
                else
                    null;
                try self.layer(&l, &plan.layers[li], c, n, !ran or !self.fused(), next);
                ran = true;
                ns += try self.runList(c, &l);
                sent += l.n;
                l = List{ .work = self.work };
                if (inf) |m| {
                    half ^= 1;
                    const rows = try self.rowsBack(c, &l, n, half);
                    m.add(li, before, rows, h);
                    before = rows;
                }
                // (nothing of the pass is in the Work now)
                if (after < plan.layer_count) {
                    if (self.options.yield) |yield| yield();
                }
            }
            // (no layer ran: the inputs' copies still)
            if (!ran) {
                ns += try self.runList(c, &l);
                sent += l.n;
            }
            self.dispatches = @intCast(sent);
            self.total_dispatches += sent;
            self.last_ns = ns;
            if (kv_back) c.kv_on_cpu = false;
            self.dev.fromDevice(c.conv, 0, conv_bytes);
            cache.position += count;
        }

        /// A list's dispatches run in parts of max_run; a failure is the
        /// call's (failed).
        fn runList(self: *Self, c: *Cache, l: *const List) Error!u64 {
            return self.runSlice(c, l.slice());
        }

        fn runSlice(self: *Self, c: *Cache, ds: []const gpu.Dispatch) Error!u64 {
            var at: usize = 0;
            var ns: u64 = 0;
            const most = @max(1, @min(self.options.max_run, self.dev.caps.max_run));
            while (at < ds.len) {
                const part = ds[at..@min(ds.len, at + most)];
                const fence = self.dev.run(part) catch |e| return self.failed(c, e);
                self.finish(fence) catch |e| return self.failed(c, e);
                ns += self.dev.lastRunNs();
                at += part.len;
            }
            return ns;
        }

        /// A call's list run a layer at a time (Options.influence): the
        /// residual rows read back before the first layer and after each,
        /// each layer's input and output rows added to `inf`.
        fn runMeasured(self: *Self, c: *Cache, l: *const List, n: u32, inf: *Influence) Error!u64 {
            const descs = self.work.descs[0..l.n];
            const h: usize = self.plan.hidden_size;
            var ns: u64 = 0;
            var at: usize = 0;
            // (the inputs' copies first, then the rows the first layer reads)
            while (at < l.n and descs[at].layer == null) at += 1;
            ns += try self.runSlice(c, l.slice()[0..at]);
            var half: u1 = 0;
            var before = try self.rowsBack(c, l, n, half);
            while (at < l.n) {
                const of = descs[at].layer;
                var end = at + 1;
                while (end < l.n and sameLayer(descs[end].layer, of)) end += 1;
                ns += try self.runSlice(c, l.slice()[at..end]);
                if (of) |li| {
                    half ^= 1;
                    const after = try self.rowsBack(c, l, n, half);
                    inf.add(li, before, after, h);
                    before = after;
                }
                at = end;
            }
            return ns;
        }

        /// The residual rows (`n` of them) as they are now, into half
        /// `half` of bi_rows: read back (through the copy kernel where
        /// `hidden` has no CPU view, its dispatch after `after`'s in the
        /// Work).
        fn rowsBack(self: *Self, c: *Cache, after: *const List, n: u32, half: u1) Error![]const f32 {
            const h: usize = self.plan.hidden_size;
            const bytes = @as(usize, n) * h * 4;
            if (self.bi_rows.bytes < 2 * bytes) {
                self.release(&self.bi_rows);
                const rows: usize = @max(n, @min(self.options.max_batch, WHOLE_TOKENS));
                self.bi_rows = try self.dev.alloc(@intCast(2 * rows * h * 4), .host);
            }
            const off: usize = @as(usize, half) * @as(usize, @intCast(self.bi_rows.bytes / 2));
            if (self.s.hidden.cpu.len != 0) {
                self.dev.fromDevice(self.s.hidden, 0, bytes);
                @memcpy(self.bi_rows.cpu[off..][0..bytes], self.s.hidden.cpu[0..bytes]);
            } else {
                var l = List{ .work = self.work, .n = after.n, .nb = after.nb, .nw = after.nw };
                try self.copyInto(&l, self.s.hidden, 0, self.bi_rows, @intCast(off), @intCast(bytes / 16));
                _ = try self.runSlice(c, l.slice()[after.n..]);
                self.dev.fromDevice(self.bi_rows, off, bytes);
            }
            return @alignCast(std.mem.bytesAsSlice(f32, self.bi_rows.cpu[off..][0..bytes]));
        }

        /// After forwardSees: the final residual rows (before the output
        /// norm) of the pass's positions `positions`, `out` holding a row of
        /// the hidden width for each, in their order.
        pub fn residualRows(self: *Self, c: *Cache, positions: []const u32, out: []f32) Error!void {
            const h: usize = self.plan.hidden_size;
            if (positions.len > MAX_ROWS_OUT or out.len < positions.len * h) return error.BatchCapacity;
            for (positions) |p| {
                if (p >= c.cpu.position or p >= self.options.max_batch) return error.ContextCapacity;
            }
            if (self.s.hidden.cpu.len != 0) {
                for (positions, 0..) |p, i| {
                    self.dev.fromDevice(self.s.hidden, p * h * 4, h * 4);
                    const row: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, self.s.hidden.cpu[p * h * 4 ..][0 .. h * 4]));
                    @memcpy(out[i * h ..][0..h], row);
                }
                return;
            }
            if (self.out_rows.bytes == 0) return error.Unsupported;
            var l = List{ .work = self.work };
            for (positions, 0..) |p, i| try self.copyInto(&l, self.s.hidden, @intCast(p * h * 4), self.out_rows, @intCast(i * h * 4), @intCast(h * 4 / 16));
            var at: usize = 0;
            const most = @max(1, @min(self.options.max_run, self.dev.caps.max_run));
            while (at < l.n) {
                const part = l.slice()[at..@min(l.n, at + most)];
                const fence = self.dev.run(part) catch return error.DeviceLost;
                self.finish(fence) catch return error.DeviceLost;
                at += part.len;
            }
            self.dev.fromDevice(self.out_rows, 0, positions.len * h * 4);
            const rows: []const f32 = @alignCast(std.mem.bytesAsSlice(f32, self.out_rows.cpu[0 .. positions.len * h * 4]));
            @memcpy(out[0 .. positions.len * h], rows);
        }

        /// A dispatch's role for its profile entry: a matrix's tensor (less
        /// "blk.N.") and the bytes it reads.
        const Roles = struct {
            b: *const Self,
            pub fn of(r: Roles, d: Desc) struct { role: []const u8, bytes: u64 } {
                if (!std.mem.startsWith(u8, d.kernel, "matrix")) return .{ .role = "", .bytes = 0 };
                const ti = d.tensor orelse return .{ .role = "", .bytes = 0 };
                if (ti >= r.b.index.tensor_count) return .{ .role = "", .bytes = 0 };
                const t = &r.b.index.tensors[ti];
                return .{ .role = roleName(t.nameSlice()), .bytes = t.byte_size };
            }
        };

        /// One decode step (a token after `c`'s position, its logits) with
        /// each dispatch's end timed: where its GPU time goes, by kernel and
        /// by the tensor a matrix reads, and its CPU side (Options.clock).
        /// The cache moves on a position. null: the device keeps no
        /// dispatch times, or the call failed.
        pub fn profileStep(self: *Self, c: *Cache, token: u32) ?*const Profile {
            return self.profileCall(c, .{ .tokens = &.{token} }, .logits);
        }

        /// Any call (forward's: up to WHOLE_TOKENS tokens, e.g. a part of a
        /// prompt read with Output.none) timed as profileStep times a step.
        /// The cache moves on. null: no dispatch times, or the call failed.
        pub fn profileCall(self: *Self, c: *Cache, input: executor.Input, output: executor.Output) ?*const Profile {
            if (!self.dev.profile(true)) return null;
            defer _ = self.dev.profile(false);
            self.prof = .{};
            self.profiling = true;
            defer self.profiling = false;
            _ = self.forward(c, input, output) catch return null;
            if (self.prof.runs == 0) return null;
            return &self.prof;
        }

        /// What kinds of dispatch cost in a call, in context: the call's
        /// whole list run, and again without the dispatches whose kind
        /// starts with any of `drop` ("matrix:layers" and "matrix:out": the
        /// layers' matrices, the logits'; the others then read what the left out
        /// ones last wrote: the times are the point, not the numbers); the
        /// best of three runs (ns, the device's). The call is not completed:
        /// the cache does not move on, its conv state is put back. A
        /// profile's per-dispatch times give one dispatch's time to its
        /// neighbour (a launch's cost shows in the next); the difference of
        /// two such totals is the left-out kinds' own. null: no timestamps,
        /// or it failed.
        pub fn timeWithout(self: *Self, c: *Cache, input: executor.Input, output: executor.Output, drop: []const []const u8) ?u64 {
            var call = self.begin(c, input, output) catch return null;
            defer {
                @memcpy(c.conv.cpu[0..call.conv_bytes], self.conv_snapshot.cpu[0..call.conv_bytes]);
                self.dev.toDevice(c.conv, 0, call.conv_bytes);
            }
            const l = &call.list;
            var j: usize = 0;
            for (0..l.n) |i| {
                const k = l.work.descs[i].kernel;
                const in_layer = l.work.descs[i].layer != null;
                var dropped = false;
                // ("matrix:layers" the layers' matrices, "matrix:out" the
                // logits' one; any other a kind's first letters)
                for (drop) |d| dropped = dropped or if (std.mem.eql(u8, d, "matrix:layers"))
                    std.mem.startsWith(u8, k, "matrix") and in_layer
                else if (std.mem.eql(u8, d, "matrix:out"))
                    std.mem.startsWith(u8, k, "matrix") and !in_layer
                else
                    std.mem.startsWith(u8, k, d);
                if (dropped) continue;
                l.work.dispatches[j] = l.work.dispatches[i];
                l.work.descs[j] = l.work.descs[i];
                j += 1;
            }
            if (j == 0) return 0;
            var best: u64 = std.math.maxInt(u64);
            for (0..3) |_| {
                self.runNowSlice(l.work.dispatches[0..j]) catch return null;
                const ns = self.dev.lastRunNs();
                if (ns == 0) return null;
                best = @min(best, ns);
            }
            return best;
        }

        /// A call made and not yet run: its dispatches, its tokens.
        const Call = struct { list: List, count: usize, kv_back: bool, conv_bytes: usize };

        /// A call's checks, uploads and dispatch list (forward's first half).
        fn begin(self: *Self, c: *Cache, input: executor.Input, output: executor.Output) Error!Call {
            const cache = &c.cpu;
            const plan = self.plan;
            const h: usize = plan.hidden_size;
            const count: usize = switch (input) {
                .tokens => |t| t.len,
                .embeddings => |e| e.len / h,
            };
            // (a longer call's dispatches do not fit one list: forwardSees
            // runs such a pass a layer at a time)
            if (count == 0 or count > @min(self.options.max_batch, WHOLE_TOKENS)) return error.BatchCapacity;
            switch (input) {
                .tokens => |tokens| for (tokens) |token| {
                    if (token >= plan.vocabulary_size) return error.InvalidToken;
                },
                .embeddings => |rows| if (rows.len % h != 0) return error.InvalidToken,
            }
            if (cache.position + count > cache.context) return error.ContextCapacity;
            if (self.span(cache.position + count) > self.options.max_span) return error.LongContext;
            var l = List{ .work = self.work };
            // KV rows from a CPU fallback, and the CPU's conv state, to the GPU;
            // the conv state kept so a failed call can be undone.
            // (the GPU's again once this call is done: a call that fails
            // takes them over again next time)
            const kv_back = c.kv_on_cpu;
            if (kv_back) {
                if (c.kv_host) |m| {
                    self.dev.toDevice(m, 0, m.bytes);
                    try self.copyInto(&l, m, 0, c.kv, 0, @intCast(c.kv.bytes / 16));
                } else if (c.kv_cpu.len != 0) {
                    // (before the call's own dispatches: its list is empty)
                    try self.kvUp(c);
                } else self.dev.toDevice(c.kv, 0, c.kv.bytes);
            }
            const conv_bytes = cache.conv.len * 4;
            self.dev.toDevice(c.conv, 0, conv_bytes);
            @memcpy(self.conv_snapshot.cpu[0..conv_bytes], c.conv.cpu[0..conv_bytes]);
            // Inputs: token rows dequantized here from the file, or given rows.
            const direct = self.s.hidden.cpu.len != 0;
            const rows_buf = if (direct) self.s.hidden else self.s.input;
            const hid: []f32 = @alignCast(std.mem.bytesAsSlice(f32, rows_buf.cpu[0 .. count * h * 4]));
            switch (input) {
                .tokens => |tokens| for (tokens, 0..) |token, slot| try self.embed(token, hid[slot * h ..][0..h]),
                .embeddings => |rows| @memcpy(hid[0..rows.len], rows),
            }
            self.dev.toDevice(rows_buf, 0, count * h * 4);
            if (!direct) try self.copyInto(&l, self.s.input, 0, self.s.hidden, 0, @intCast(count * h * 4 / 16));
            // RoPE: full layers by rope_frequency_base and the factors, sliding
            // ones by their own base.
            if (plan.attention_layer_count > 0) {
                const factors: ?[]const f32 = if (self.has_factors) &self.factors else null;
                kernels.ropeTable(@alignCast(std.mem.bytesAsSlice(f32, self.s.rope_full.cpu)), cache.position, count, plan.head_size, plan.rope_frequency_base, factors);
                kernels.ropeTable(@alignCast(std.mem.bytesAsSlice(f32, self.s.rope_swa.cpu)), cache.position, count, plan.head_size, plan.rope_frequency_base_swa, null);
                self.dev.toDevice(self.s.rope_full, 0, count * HALF_HEAD * 8);
                self.dev.toDevice(self.s.rope_swa, 0, count * HALF_HEAD * 8);
            }

            const n: u32 = @intCast(count);
            // (the layers the plan runs: one it leaves out is the identity)
            var ran = false;
            var li = plan.nextRun(null);
            while (li < plan.layer_count) : (li = plan.nextRun(li)) {
                l.what = .{ .layer = @intCast(li) };
                // (the norm after the layer's last residual: the next
                // layer's that runs, or for one row the output's, fused
                // with it)
                const after = plan.nextRun(li);
                const next: ?NextNorm = if (after < plan.layer_count)
                    .{ .norm = plan.layers[after].attn_norm, .rows = n, .out = self.s.normalized }
                else if (output != .none and count == 1 and self.rows_ask == 1)
                    .{ .norm = plan.output_norm, .rows = 1, .out = self.out_hidden }
                else
                    null;
                try self.layer(&l, &plan.layers[li], c, n, !ran or !self.fused(), next);
                ran = true;
            }
            l.what = .{};
            // (the rows of logits: the last position's, or forwardRows' last ones)
            const rows: u32 = if (output == .logits) @intCast(@min(self.rows_ask, count)) else 1;
            if (output != .none) {
                // the last positions' output norm (and its quantization)
                if (!(ran and count == 1 and rows == 1 and self.fused())) try self.normQuant(&l, @intCast((count - rows) * h * 4), plan.output_norm, rows, self.out_hidden);
                if (output == .logits) try self.linear(&l, try self.matrixOf(plan.output), rows, self.out_logits, plan.vocabulary_size * 4);
            }
            self.rows_out = rows;
            self.dispatches = @intCast(l.n);
            self.total_dispatches += l.n;
            return .{ .list = l, .count = count, .kv_back = kv_back, .conv_bytes = conv_bytes };
        }

        /// A call run: its state back, the cache advanced (forward's last part).
        fn complete(self: *Self, c: *Cache, call: *const Call, output: executor.Output) ?u32 {
            const h: usize = self.plan.hidden_size;
            if (call.kv_back) c.kv_on_cpu = false;
            self.dev.fromDevice(c.conv, 0, call.conv_bytes);
            c.cpu.position += call.count;
            if (output == .none) return null;
            self.dev.fromDevice(self.out_hidden, 0, self.rows_out * h * 4);
            if (output == .hidden) return null;
            self.dev.fromDevice(self.out_logits, 0, self.rows_out * @as(u64, self.plan.vocabulary_size) * 4);
            return @intCast(argmax(self.logits()));
        }

        /// Token `token`'s embedding row, dequantized from the file.
        fn embed(self: *const Self, token: u32, dst: []f32) Error!void {
            const t = try self.tensorOf(self.plan.token_embedding);
            const row_bytes = @as(usize, self.plan.hidden_size) / quantized.QK_K * blockBytes(t.ggml_type);
            const offset = t.file_offset + @as(u64, token) * row_bytes;
            var buf: [MAX_ROW_BYTES]u8 = undefined;
            const row = self.file.view(offset, row_bytes, 1) orelse blk: {
                if (row_bytes > buf.len or !self.file.read(offset, buf[0..row_bytes])) return error.StorageNotMapped;
                break :blk buf[0..row_bytes];
            };
            if (t.ggml_type == 12) try quantized.dequantizeQ4K(dst, row) else try quantized.dequantizeQ6K(dst, row);
        }

        /// Wait for a call. One slower than options.timeout_us is counted and
        /// waited for still: until it is done the GPU may write the state a
        /// CPU fallback would take over, so only the driver ends the wait,
        /// with the work done or the GPU lost.
        fn finish(self: *Self, fence: gpu.Fence) gpu.Error!void {
            self.dev.wait(fence, self.options.timeout_us) catch |e| {
                if (e != error.Timeout) return e;
                self.slow += 1;
                return self.dev.wait(fence, std.math.maxInt(u64));
            };
        }

        fn diagnoseFailed(self: *Self, log: *const fn (what: []const u8) void, c: *Cache, e: gpu.Error, what: []const u8) Error {
            var buf: [320]u8 = undefined;
            log(std.fmt.bufPrint(&buf, "lfm3-any: FAILED ({s}): {s}", .{ @errorName(e), what["lfm3-any: ".len..] }) catch what);
            return self.failed(c, e);
        }

        /// Dispatch `i` of the call in `l` as diagnose mode's line.
        fn describe(self: *const Self, l: *const List, i: usize, count: usize, buf: []u8) []const u8 {
            const d = l.work.dispatches[i];
            const w = l.work.descs[i];
            var at: usize = 0;
            const put = struct {
                fn f(b: []u8, n: *usize, comptime fmt: []const u8, args: anytype) void {
                    const s2 = std.fmt.bufPrint(b[n.*..], fmt, args) catch return;
                    n.* += s2.len;
                }
            }.f;
            put(buf, &at, "lfm3-any: dispatch {d}", .{i});
            if (w.layer) |li| {
                const kind: []const u8 = if (self.plan.layers[li].kind == .attention) "attention" else "short conv";
                put(buf, &at, ", layer {d} of {d} ({s})", .{ li, self.plan.layer_count, kind });
            } else put(buf, &at, " (no layer)", .{});
            put(buf, &at, ": {s}", .{w.kernel});
            if (w.tensor) |t| {
                const info = &self.index.tensors[t];
                put(buf, &at, ", {s}", .{info.name[0..info.name_len]});
            }
            if (w.count != 0) put(buf, &at, ", tokens {d}-{d} of {d}", .{ w.first, w.first + w.count - 1, count });
            put(buf, &at, ", groups {d}x{d}x{d}", .{ d.groups[0], d.groups[1], d.groups[2] });
            return buf[0..at];
        }

        /// The kernel whose program's code is at `code_va` (a device's
        /// fault address names it).
        pub fn kernelAt(self: *const Self, code_va: u64) []const u8 {
            const k = &self.k;
            for (k.q4k) |p| if (p) |pp| if (pp.code.gpu == code_va) return "matrix q4k";
            for (k.q6k) |p| if (p) |pp| if (pp.code.gpu == code_va) return "matrix q6k";
            for (k.q4k_tiled) |p| if (p) |pp| if (pp.code.gpu == code_va) return "matrix q4k tiled";
            for (k.q6k_tiled) |p| if (p) |pp| if (pp.code.gpu == code_va) return "matrix q6k tiled";
            if (k.q4k_mma) |pp| if (pp.code.gpu == code_va) return "matrix q4k mma";
            if (k.q6k_mma) |pp| if (pp.code.gpu == code_va) return "matrix q6k mma";
            const named = [_]struct { []const u8, ?Program }{
                .{ "norm+quant", k.norm_quant },      .{ "quant", k.quant },                       .{ "swiglu+quant", k.swiglu },
                .{ "residual", k.residual },          .{ "residual+norm+quant", k.residual_norm }, .{ "conv", k.conv },                         .{ "prepare", k.prepare },
                .{ "attention scores", k.scores_decode }, .{ "attention scores (tiles)", k.scores_prefill }, .{ "attention softmax", k.softmax },
                .{ "attention values", k.values_decode }, .{ "attention values (tiles)", k.values_prefill }, .{ "attention combine", k.combine },
                .{ "copy", k.copy },                  .{ "read probe", k.read },
                .{ "norm+quant (compact)", k.norm_quant2 }, .{ "residual+norm+quant (compact)", k.residual_norm2 }, .{ "swiglu+quant (compact)", k.swiglu1 },
                .{ "quant (compact)", k.quant1 }, .{ "conv+quant", k.conv_quant }, .{ "attention combine+quant", k.combine_quant },
                .{ "attention values (one path)", k.values_decode1 }, .{ "prepare (compact)", k.prepare2 },
            };
            for (named) |n| if (n[1]) |pp| if (pp.code.gpu == code_va) return n[0];
            return "?";
        }

        /// A call that did not finish: its conv state put back (the GPU may
        /// have written part of it; KV rows past the position are written
        /// again by the next call).
        fn failed(self: *Self, c: *Cache, e: gpu.Error) Error {
            self.lost += 1;
            self.last_failure = e;
            const n = c.cpu.conv.len * 4;
            @memcpy(c.conv.cpu[0..n], self.conv_snapshot.cpu[0..n]);
            self.dev.toDevice(c.conv, 0, n);
            return error.DeviceLost;
        }

        /// The most positions one attention layer reads for a call that
        /// ends at `end`.
        fn span(self: *const Self, end: usize) usize {
            var most: usize = 0;
            for (self.plan.layers[0..self.plan.layer_count]) |*l| {
                if (l.kind != .attention) continue;
                most = @max(most, if (l.sliding_window) @min(end, self.plan.sliding_window) else end);
            }
            return most;
        }

        // ── Locating a difference from the CPU (diagnose boots) ────────────

        /// What locate found.
        pub const Where = struct {
            /// The first layer whose output differs from the CPU's (null:
            /// every layer's agrees; the output norm or the logits differ).
            layer: ?u8 = null,
            /// The dispatch (in that layer's run) whose output is not what
            /// the CPU computes from that dispatch's own inputs, and its
            /// kernel ("?" when every dispatch of the layer reproduces: then
            /// the difference came in through an input).
            dispatch: u32 = 0,
            kernel: []const u8 = "?",
            tensor: ?u16 = null,
            /// The buffer compared, the first element that differs, the
            /// largest difference, and it relative to the largest value.
            buffer: []const u8 = "",
            index: usize = 0,
            max_abs: f32 = 0,
            relative: f32 = 0,
        };

        /// The CPU executor locate compares with: the model as the CPU
        /// reads it, its packed weights (empty: the row kernels), a
        /// Workspace, and KV and conv storage for the call's context.
        pub fn CpuReference(comptime limits: executor.Limits) type {
            return struct {
                source: gguf.Source,
                weights: *const executor.PackedWeights(tensor_capacity),
                work: *executor.Workspace(limits),
                kv: []u16,
                conv: []f32,
                parallel: executor.Parallel = .{},
            };
        }

        /// Find where the GPU and the CPU executor part, for `input` run from
        /// position 0 of a fresh cache of `context` positions on both:
        ///
        /// 1. the whole model; equal hidden rows and logits: null;
        /// 2. the first layer whose hidden rows differ, by bisecting the
        ///    number of layers (each run from a fresh cache on both sides);
        /// 3. that layer's buffers against the CPU Workspace's (logged);
        /// 4. that layer run again one dispatch at a time, each dispatch's
        ///    output checked against what the CPU computes from its own
        ///    inputs (read back before it ran): the first that differs is
        ///    the kernel.
        ///
        /// "Differs": a difference larger than `tolerance` times the
        /// largest value compared (0: any bit). Every comparison is logged.
        /// For diagnose boots: slow (several forward passes on both sides);
        /// buffers without a CPU view (VRAM) are read back through the copy
        /// kernel into `.host` memory. The backend's caches are untouched.
        pub fn locate(self: *Self, comptime limits: executor.Limits, cpu: CpuReference(limits), input: executor.Input, context: u32, tolerance: f32, log: *const fn (what: []const u8) void) Error!?Where {
            const full = self.plan;
            defer self.plan = full;
            // (its runs are not diagnose mode's: their lines would drown its own)
            const diagnose = self.options.diagnose;
            self.options.diagnose = null;
            defer self.options.diagnose = diagnose;
            // (each dispatch checked against its CPU step: residual and norm
            // apart, and the row kernels as they were, conv's and attention's
            // quant apart from them)
            const fuse = self.fuse;
            self.fuse = false;
            defer self.fuse = fuse;
            const compact = self.options.compact;
            self.options.compact = false;
            defer self.options.compact = compact;
            var plan: lfm3.Plan = undefined;
            const n = full.layer_count;
            var line: [320]u8 = undefined;
            // 1. the whole model
            truncate(&plan, full, n);
            self.plan = &plan;
            const whole = try self.compareRun(limits, cpu, input, context, .logits, tolerance, log, n);
            if (!whole.hidden and !whole.output) {
                log("lfm3-any locate: the GPU's hidden rows and logits are the CPU's");
                return null;
            }
            if (!whole.hidden) {
                log(std.fmt.bufPrint(&line, "lfm3-any locate: every layer agrees; the {s} differs", .{whole.where.buffer}) catch "lfm3-any locate: the output differs");
                return whole.where;
            }
            // 2. bisect: differs(hi) and not differs(lo) (no layers: the CPU's rows)
            var lo: u8 = 0;
            var hi: u8 = n;
            while (hi - lo > 1) {
                const mid = lo + (hi - lo) / 2;
                truncate(&plan, full, mid);
                const r = try self.compareRun(limits, cpu, input, context, .none, tolerance, log, mid);
                if (r.hidden) hi = mid else lo = mid;
            }
            const li = hi - 1;
            log(std.fmt.bufPrint(&line, "lfm3-any locate: the first layer that differs is layer {d} of {d} ({s})", .{ li, n, if (full.layers[li].kind == .attention) "attention" else "short conv" }) catch "lfm3-any locate: a layer differs");
            // 3. its buffers against the Workspace's (both runs of hi layers)
            truncate(&plan, full, hi);
            _ = try self.compareRun(limits, cpu, input, context, .none, tolerance, log, hi);
            try self.compareWorkspace(limits, cpu, &full.layers[li], li, input, log);
            // 4. one dispatch at a time
            var where = try self.verifyLayer(input, context, li, tolerance, log);
            where.layer = li;
            return where;
        }

        fn truncate(plan: *lfm3.Plan, full: *const lfm3.Plan, layers: u8) void {
            plan.* = full.*;
            plan.layer_count = layers;
            plan.conv_layer_count = 0;
            plan.attention_layer_count = 0;
            for (plan.layers[0..layers]) |l| {
                if (l.kind == .attention) plan.attention_layer_count += 1 else plan.conv_layer_count += 1;
            }
        }

        const RunDiff = struct { hidden: bool, output: bool, where: Where = .{} };

        /// The CPU and the GPU on self.plan (truncated) from fresh caches;
        /// their hidden rows (and with `output`, the output norm's row and
        /// the logits) compared.
        fn compareRun(self: *Self, comptime limits: executor.Limits, cpu: CpuReference(limits), input: executor.Input, context: u32, output: executor.Output, tolerance: f32, log: *const fn (what: []const u8) void, layers: u8) Error!RunDiff {
            const plan = self.plan;
            const h: usize = plan.hidden_size;
            const count: usize = switch (input) {
                .tokens => |t| t.len,
                .embeddings => |e| e.len / h,
            };
            // the CPU
            const kv_n = if (plan.attention_layer_count > 0) try executor.requiredKvElements(plan, context) else 0;
            const conv_n = try executor.requiredConvElements(plan);
            if (cpu.kv.len < kv_n or cpu.conv.len < conv_n) return error.ContextCapacity;
            @memset(cpu.kv[0..kv_n], 0);
            @memset(cpu.conv[0..conv_n], 0);
            var cc = executor.Cache{ .kv = cpu.kv[0..kv_n], .conv = cpu.conv[0..conv_n], .context = context };
            _ = try executor.forwardInput(tensor_capacity, limits, cpu.source, self.index, plan, cpu.weights, cpu.work, &cc, input, output, cpu.parallel);
            // the GPU
            var gc = try self.newCache(context);
            defer self.freeCache(&gc);
            _ = try self.forward(&gc, input, output);
            const area = try self.dev.alloc(std.mem.alignForward(u64, self.s.hidden.bytes, 16), .host);
            defer self.dev.free(area);
            var at: u64 = 0;
            const rows = try self.readBack(self.s.hidden, area, &at);
            var r = RunDiff{ .hidden = false, .output = false };
            var line: [320]u8 = undefined;
            const hd = Check.of(f32s(rows)[0 .. count * h], cpu.work.hidden[0 .. count * h]);
            r.hidden = hd.differs(tolerance);
            log(hd.say(&line, "hidden rows", layers));
            if (output == .logits) {
                const nd = Check.of(self.hidden(), cpu.work.normalized[0..h]);
                log(nd.say(&line, "output norm's row", layers));
                const ld = Check.of(self.logits(), cpu.work.logits[0..plan.vocabulary_size]);
                log(ld.say(&line, "logits", layers));
                if (nd.differs(tolerance)) {
                    r.output = true;
                    r.where = nd.where("output norm's row", "norm+quant (output)", plan.output_norm.index);
                } else if (ld.differs(tolerance)) {
                    r.output = true;
                    r.where = ld.where("logits", if (self.index.tensors[plan.output.index].ggml_type == 12) "matrix q4k" else "matrix q6k", plan.output.index);
                }
            }
            return r;
        }

        /// The layer's buffers the CPU's Workspace also holds, after a run of
        /// layers 0..li on both: logged.
        fn compareWorkspace(self: *Self, comptime limits: executor.Limits, cpu: CpuReference(limits), ly: *const lfm3.Layer, li: u8, input: executor.Input, log: *const fn (what: []const u8) void) Error!void {
            const plan = self.plan;
            const h: usize = plan.hidden_size;
            const count: usize = switch (input) {
                .tokens => |t| t.len,
                .embeddings => |e| e.len / h,
            };
            const w = cpu.work;
            const s = &self.s;
            var line: [320]u8 = undefined;
            const Pair = struct { name: []const u8, gpu: Buffer, cpu: []const f32 };
            const q = plan.queryWidth();
            const kvw = @as(usize, ly.kv_head_count) * plan.head_size;
            const ff: usize = plan.feed_forward_size;
            const conv_pairs = [_]Pair{
                .{ .name = "mixed (in_proj)", .gpu = s.mixed, .cpu = w.mixed[0 .. count * 3 * h] },
                .{ .name = "mixer (conv)", .gpu = s.mixer, .cpu = w.mixer[0 .. count * h] },
            };
            const attn_pairs = [_]Pair{
                .{ .name = "value (attn_v)", .gpu = s.value, .cpu = w.value[0 .. count * kvw] },
                .{ .name = "gate (attn_gate)", .gpu = s.gate, .cpu = w.gate[0 .. count * plan.head_count] },
                .{ .name = "query (attn_q, prepared)", .gpu = s.query, .cpu = w.query[0 .. count * q] },
                .{ .name = "mixer (attention)", .gpu = s.mixer, .cpu = w.mixer[0 .. count * q] },
            };
            const ffn_pairs = [_]Pair{
                .{ .name = "normalized (ffn_norm)", .gpu = s.normalized, .cpu = w.normalized[0 .. count * h] },
                .{ .name = "ffn_up", .gpu = s.ffn_up, .cpu = w.ffn_up[0 .. count * ff] },
            };
            const first: []const Pair = if (ly.kind == .attention) &attn_pairs else &conv_pairs;
            var most: u64 = 16;
            for ([_][]const Pair{ first, &ffn_pairs }) |pairs| for (pairs) |p| {
                most = @max(most, std.mem.alignForward(u64, p.gpu.bytes, 16));
            };
            const area = try self.dev.alloc(most, .host);
            defer self.dev.free(area);
            for ([_][]const Pair{ first, &ffn_pairs }) |pairs| for (pairs) |p| {
                var at: u64 = 0;
                const got = try self.readBack(p.gpu, area, &at);
                log(Check.of(f32s(got)[0..p.cpu.len], p.cpu).say(&line, p.name, li + 1));
            };
        }

        fn f32s(bytes: []u8) []f32 {
            return @alignCast(std.mem.bytesAsSlice(f32, bytes[0 .. bytes.len & ~@as(usize, 3)]));
        }

        /// A comparison of what the GPU wrote with what the CPU computes.
        const Check = struct {
            max_abs: f32 = 0,
            max_ref: f32 = 0,
            first: ?usize = null,
            differing: usize = 0,
            count: usize = 0,

            fn add(c: *Check, i: usize, got: f32, want: f32) void {
                c.count += 1;
                c.max_ref = @max(c.max_ref, @abs(want));
                if (@as(u32, @bitCast(got)) == @as(u32, @bitCast(want))) return;
                c.differing += 1;
                if (c.first == null) c.first = i;
                const d = @abs(got - want);
                c.max_abs = if (d != d) std.math.inf(f32) else @max(c.max_abs, d);
            }

            fn of(got: []const f32, want: []const f32) Check {
                var c = Check{};
                for (got, want, 0..) |g, w, i| c.add(i, g, w);
                return c;
            }

            fn differs(c: *const Check, tolerance: f32) bool {
                if (c.differing == 0) return false;
                return !(c.max_abs <= tolerance * @max(c.max_ref, 1e-30));
            }

            fn relative(c: *const Check) f32 {
                return c.max_abs / @max(c.max_ref, 1e-30);
            }

            fn say(c: *const Check, buf: []u8, what: []const u8, layers: u8) []const u8 {
                if (c.differing == 0) return std.fmt.bufPrint(buf, "lfm3-any locate: {d} layers: {s}: the CPU's bits ({d} values)", .{ layers, what, c.count }) catch "lfm3-any locate";
                return std.fmt.bufPrint(buf, "lfm3-any locate: {d} layers: {s}: {d} of {d} differ, the first at {d}; max |diff| {e} = {e} of the largest", .{ layers, what, c.differing, c.count, c.first.?, c.max_abs, c.relative() }) catch "lfm3-any locate";
            }

            fn where(c: *const Check, buffer: []const u8, kernel: []const u8, tensor: ?u16) Where {
                return .{ .kernel = kernel, .tensor = tensor, .buffer = buffer, .index = c.first orelse 0, .max_abs = c.max_abs, .relative = c.relative() };
            }
        };

        /// Run layers 0..li from a fresh cache, layer li a dispatch at a
        /// time: each one's output against the CPU's from its own inputs.
        fn verifyLayer(self: *Self, input: executor.Input, context: u32, li: u8, tolerance: f32, log: *const fn (what: []const u8) void) Error!Where {
            var gc = try self.newCache(context);
            defer self.freeCache(&gc);
            var call = try self.begin(&gc, input, .none);
            const l = &call.list;
            const ds = l.slice();
            const descs = self.work.descs[0..l.n];
            // the snapshot area: the most bytes any of the layer's dispatches binds
            var most: u64 = 0;
            for (ds, descs) |d, w| {
                if (w.layer != li) continue;
                most = @max(most, self.boundBytes(d));
            }
            // (in four parts: the inputs before it ran (two), the outputs read
            // back (VRAM without a CPU view), the CPU's scratch)
            const third = std.mem.alignForward(u64, @max(most, 16), 16);
            const snap = try self.dev.alloc(third * 4, .host);
            defer self.dev.free(snap);
            var line: [320]u8 = undefined;
            var i: usize = 0;
            while (i < ds.len) {
                if (descs[i].layer != li) {
                    // (the dispatches before the layer, as one run)
                    var j = i;
                    while (j < ds.len and descs[j].layer != li) j += 1;
                    if (i > 0 and descs[i - 1].layer == li) break;
                    try self.runNowSlice(ds[i..j]);
                    i = j;
                    continue;
                }
                const group: usize = if (std.mem.eql(u8, descs[i].kernel, "attention scores")) 4 else 1;
                var buf: [256]u8 = undefined;
                const what = self.describe(l, i, call.count, &buf);
                const scratch = f32s(snap.cpu[@intCast(3 * third)..][0..@intCast(third)]);
                const r = try self.checkDispatch(ds[i..][0..group], descs[i], li, snap, 2 * third, scratch);
                if (r.c.count == 0) {
                    log(std.fmt.bufPrint(&line, "lfm3-any locate: {s}: not checked", .{what["lfm3-any: ".len..]}) catch "?");
                } else {
                    var b2: [320]u8 = undefined;
                    log(std.fmt.bufPrint(&line, "{s} <- {s}", .{ r.c.say(&b2, r.buffer, li + 1), what["lfm3-any: ".len..] }) catch "?");
                }
                if (r.c.differs(tolerance)) {
                    // (attention's four kernels are checked as one: by their output)
                    const name = if (group == 4) "attention (scores, softmax, values, combine)" else descs[i].kernel;
                    var w = r.c.where(r.buffer, name, descs[i].tensor);
                    w.dispatch = @intCast(i);
                    log(std.fmt.bufPrint(&line, "lfm3-any locate: FOUND: {s} (dispatch {d}) is not what the CPU computes from its own inputs", .{ name, i }) catch "?");
                    return w;
                }
                i += group;
            }
            log("lfm3-any locate: every dispatch of the layer is the CPU's from its own inputs: the difference came in through an input");
            return .{};
        }

        /// Run `ds` now (one run) and wait.
        fn runNowSlice(self: *Self, ds: []const gpu.Dispatch) Error!void {
            if (ds.len == 0) return;
            const fence = try self.dev.run(ds);
            try self.dev.wait(fence, std.math.maxInt(u64));
        }

        /// The bytes a dispatch binds, but the model's (each from a 16-byte
        /// boundary).
        fn boundBytes(self: *const Self, d: gpu.Dispatch) u64 {
            var n: u64 = 0;
            for (d.buffers) |b| {
                if (b.gpu != self.weights.gpu) n += std.mem.alignForward(u64, b.bytes, 16);
            }
            return n;
        }

        /// A buffer's bytes as the CPU sees them now: its own view (after
        /// fromDevice), or (VRAM without one) a copy the copy kernel makes
        /// into `area`, a `.host` buffer, at `at.*` (16-byte aligned), which
        /// it advances.
        fn readBack(self: *Self, b: Buffer, area: Buffer, at: *u64) Error![]u8 {
            const n: usize = @intCast(b.bytes);
            if (b.cpu.len >= n) {
                self.dev.fromDevice(b, 0, b.bytes);
                return b.cpu[0..n];
            }
            const start = at.*;
            if (b.bytes % 16 != 0 or start % 16 != 0 or start + b.bytes > area.cpu.len or start + b.bytes > std.math.maxInt(u32)) return error.Unsupported;
            const prog = if (self.k.copy) |*p| p else return error.Unsupported;
            const total = b.bytes / 16;
            var done_words: u64 = 0;
            while (done_words < total) {
                const words: u32 = @intCast(@min(total - done_words, 1 << 20));
                const bufs = [2]Buffer{ b, area };
                const ps = [3]u32{ words, @intCast(done_words * 16), @intCast(start + done_words * 16) };
                const d = gpu.Dispatch{ .prog = prog, .groups = kernels.copyGroups(words), .buffers = &bufs, .params = &ps };
                try self.runNowSlice((&d)[0..1]);
                done_words += words;
            }
            self.dev.fromDevice(area, start, b.bytes);
            at.* = start + b.bytes;
            return area.cpu[@intCast(start)..][0..n];
        }

        const DispatchCheck = struct { c: Check = .{}, buffer: []const u8 = "" };

        /// Snapshot a binding at `at` of the snapshot buffer (then the next
        /// 16-byte boundary).
        fn keep(self: *Self, snap: Buffer, at: *u64, b: Buffer) Error![]u8 {
            const n: usize = @intCast(b.bytes);
            const start = at.*;
            if (start + b.bytes > snap.cpu.len) return error.Unsupported;
            const dst = if (b.cpu.len >= n) blk: {
                self.dev.fromDevice(b, 0, b.bytes);
                const to = snap.cpu[@intCast(start)..][0..n];
                @memcpy(to, b.cpu[0..n]);
                break :blk to;
            } else try self.readBack(b, snap, at);
            at.* = std.mem.alignForward(u64, start + b.bytes, 16);
            return dst;
        }

        fn model(self: *const Self, off: u32, len: usize) ?[]const u8 {
            if (self.file.view(off, len, 1)) |v| return v;
            if (self.weights.cpu.len >= @as(usize, off) + len) return self.weights.cpu[off..][0..len];
            return null;
        }

        fn modelF32(self: *const Self, off: u32, n: usize) ?[]const f32 {
            const b = self.model(off, n * 4) orelse return null;
            if (@intFromPtr(b.ptr) % 4 != 0) return null;
            return @alignCast(std.mem.bytesAsSlice(f32, b));
        }

        /// Run a dispatch (or attention's four) alone, its output checked
        /// against the CPU's from its inputs as they were before it ran.
        fn checkDispatch(self: *Self, ds: []const gpu.Dispatch, w: Desc, li: u8, snap: Buffer, outs: u64, scratch: []f32) Error!DispatchCheck {
            const d = ds[0];
            const k = w.kernel;
            const plan = self.plan;
            var at: u64 = 0;
            var before: [8][]u8 = undefined;
            for (d.buffers, 0..) |b, bi| before[bi] = if (b.gpu == self.weights.gpu) &.{} else try self.keep(snap, &at, b);
            // attention's group: the gate (combine's binding 1) before too
            var gate_before: []u8 = &.{};
            if (ds.len == 4) gate_before = try self.keep(snap, &at, ds[3].buffers[1]);
            try self.runNowSlice(ds);
            const last = ds[ds.len - 1];
            // (what it wrote, read back: from `outs` of the snapshot buffer)
            var oat: u64 = outs;
            var r = DispatchCheck{};
            const p = d.params;
            var y: [8192]f32 = undefined;
            if (std.mem.eql(u8, k, "norm+quant") or std.mem.eql(u8, k, "quant") or std.mem.eql(u8, k, "swiglu+quant")) {
                // rows of K: (norm) the CPU's rmsNormRow, then quantizeQ8K, against
                // the normalized rows and the activation arrays
                const width: usize = p[0];
                const tokens: usize = d.groups[1];
                const xb = f32s(before[0]);
                const ub = f32s(before[1]);
                const normalized: []u8 = if (std.mem.eql(u8, k, "norm+quant")) try self.readBack(d.buffers[2], snap, &oat) else &.{};
                const aq_out = try self.readBack(d.buffers[3], snap, &oat);
                const ad_out = try self.readBack(d.buffers[4], snap, &oat);
                const as_out = try self.readBack(d.buffers[5], snap, &oat);
                for (0..tokens) |t| {
                    const x = xb[(p[3] / 4) + t * width ..][0..width];
                    if (std.mem.eql(u8, k, "norm+quant")) {
                        const wv = self.modelF32(p[4], width) orelse return r;
                        rmsNormRow(x, wv, y[0..width], @bitCast(p[2]));
                        const got = f32s(normalized)[(p[5] / 4) + t * width ..][0..width];
                        for (got, y[0..width], 0..) |g, v, e| r.c.add(t * width + e, g, v);
                        if (r.c.differing != 0) {
                            r.buffer = "normalized rows";
                            return r;
                        }
                    } else if (std.mem.eql(u8, k, "swiglu+quant")) {
                        const u = ub[t * width ..][0..width];
                        for (y[0..width], x, u) |*o, g, uv| o.* = (g / (1.0 + @exp(-g))) * uv;
                    } else @memcpy(y[0..width], x);
                    const blocks = width / quantized.QK_K;
                    var q8: [32]quantized.Q8KBlock = undefined;
                    quantized.quantizeQ8K(y[0..width], q8[0..blocks]) catch return r;
                    for (q8[0..blocks], 0..) |blk, bi| {
                        const index = t * blocks + bi;
                        const aq = aq_out[index * 256 ..][0..256];
                        const ad: f32 = @bitCast(std.mem.readInt(u32, ad_out[index * 4 ..][0..4], .little));
                        r.c.add(index * 256, ad, blk.d);
                        for (blk.qs, 0..) |qv, e| r.c.add(index * 256 + e, @floatFromInt(@as(i8, @bitCast(aq[e]))), @floatFromInt(qv));
                        for (blk.bsums, 0..) |bs, e| r.c.add(index * 256 + e, @floatFromInt(std.mem.readInt(i16, as_out[index * 32 + 2 * e ..][0..2], .little)), @floatFromInt(bs));
                    }
                }
                r.buffer = "activations (Q8_K)";
                return r;
            }
            if (std.mem.startsWith(u8, k, "matrix")) {
                // MatrixParams: row_bytes, blocks, rows, out_stride, strides,
                // offsets (the tiled and tensor-core kernels' first words too)
                const q4 = std.mem.startsWith(u8, k, "matrix q4k");
                const blocks: usize = p[1];
                const rows: usize = p[2];
                const tokens: usize = w.count;
                const wm = self.model(p[7], rows * p[0]) orelse return r;
                const out = try self.readBack(d.buffers[4], snap, &oat);
                for (0..tokens) |t| {
                    var acts: [32]quantized.Q8KBlock = undefined;
                    for (0..blocks) |bi| {
                        const aq = before[1][p[8] + t * p[4] + bi * 256 ..][0..256];
                        @memcpy(std.mem.asBytes(&acts[bi].qs), aq);
                        acts[bi].d = @bitCast(std.mem.readInt(u32, before[2][p[9] + t * p[5] + bi * 4 ..][0..4], .little));
                        @memcpy(std.mem.asBytes(&acts[bi].bsums), before[3][p[10] + t * p[6] + bi * 32 ..][0..32]);
                    }
                    for (0..rows) |row| {
                        const wrow = wm[row * p[0] ..][0..p[0]];
                        const want = if (q4) quantized.dotQ4KQ8KTile(1, wrow, .{&acts}, blocks)[0] else quantized.dotQ6KQ8KTile(1, wrow, .{&acts}, blocks)[0];
                        const got: f32 = @bitCast(std.mem.readInt(u32, out[p[11] + t * p[3] + row * 4 ..][0..4], .little));
                        r.c.add(t * rows + row, got, want);
                    }
                }
                r.buffer = "matrix outputs";
                return r;
            }
            if (std.mem.eql(u8, k, "residual")) {
                const width: usize = p[0];
                const tokens: usize = d.groups[1];
                const rows = f32s(try self.readBack(d.buffers[0], snap, &oat));
                for (0..tokens) |t| {
                    const blk = f32s(before[1])[t * width ..][0..width];
                    @memcpy(y[0..width], blk);
                    if (plan.sandwich_norms) {
                        const wv = self.modelF32(p[2], width) orelse return r;
                        rmsNormRow(blk, wv, y[0..width], @bitCast(p[1]));
                    }
                    const hb = f32s(before[0])[t * width ..][0..width];
                    const got = rows[t * width ..][0..width];
                    for (got, hb, y[0..width], 0..) |g, hv, v, e| r.c.add(t * width + e, g, hv + v);
                }
                r.buffer = "hidden rows";
                return r;
            }
            if (std.mem.eql(u8, k, "conv")) {
                const hw: usize = p[0];
                const tokens: usize = p[1];
                const taps: usize = plan.conv_kernel;
                const tw = self.modelF32(p[2], hw * taps) orelse return r;
                const state_n = (taps - 1) * hw;
                if (state_n + tokens * hw > scratch.len) return r;
                const state = scratch[0..state_n];
                const out = scratch[state_n..][0 .. tokens * hw];
                @memcpy(state, f32s(before[2])[p[3] / 4 ..][0..state_n]);
                executor.shortConvChannels(taps, hw, tw, state, f32s(before[0])[0 .. tokens * 3 * hw], tokens, out, 0, hw);
                const got = f32s(try self.readBack(d.buffers[3], snap, &oat))[0 .. tokens * hw];
                for (got, out, 0..) |g, v, e| r.c.add(e, g, v);
                const sgot = f32s(try self.readBack(d.buffers[2], snap, &oat))[p[3] / 4 ..][0..state_n];
                for (sgot, state, 0..) |g, v, e| r.c.add(tokens * hw + e, g, v);
                r.buffer = "conv outputs and state";
                return r;
            }
            if (std.mem.eql(u8, k, "prepare")) {
                // PrepareParams: heads, kv_heads, eps, first, context, slot, max_kv, qn, kn
                const heads: usize = p[0];
                const kvh: usize = p[1];
                const hd: usize = HEAD_SIZE;
                const tokens: usize = d.groups[1];
                const ly = &plan.layers[li];
                const qn = self.modelF32(p[7], hd) orelse return r;
                const kn = self.modelF32(p[8], hd) orelse return r;
                const factors: ?[]const f32 = if (!ly.sliding_window and self.has_factors) &self.factors else null;
                const base = if (ly.sliding_window) plan.rope_frequency_base_swa else plan.rope_frequency_base;
                const kv_out = try self.readBack(d.buffers[6], snap, &oat);
                const kvc: []const u16 = @alignCast(std.mem.bytesAsSlice(u16, kv_out[0 .. kv_out.len & ~@as(usize, 1)]));
                const q_out = f32s(try self.readBack(d.buffers[0], snap, &oat));
                for (0..tokens) |t| {
                    const pos = p[3] + t;
                    var qrow: [64 * HEAD_SIZE]f32 = undefined;
                    var krow: [16 * HEAD_SIZE]f32 = undefined;
                    if (heads * hd > qrow.len or kvh * hd > krow.len) return r;
                    @memcpy(qrow[0 .. heads * hd], f32s(before[0])[t * heads * hd ..][0 .. heads * hd]);
                    @memcpy(krow[0 .. kvh * hd], f32s(before[1])[t * kvh * hd ..][0 .. kvh * hd]);
                    for (0..heads) |hh| rmsNormRow(qrow[hh * hd ..][0..hd], qn, qrow[hh * hd ..][0..hd], @bitCast(p[2]));
                    for (0..kvh) |hh| rmsNormRow(krow[hh * hd ..][0..hd], kn, krow[hh * hd ..][0..hd], @bitCast(p[2]));
                    executor.ropeNeox(qrow[0 .. heads * hd], heads, hd, pos, base, factors);
                    executor.ropeNeox(krow[0 .. kvh * hd], kvh, hd, pos, base, factors);
                    const qgot = q_out[t * heads * hd ..][0 .. heads * hd];
                    for (qgot, qrow[0 .. heads * hd], 0..) |g, v, e| r.c.add(t * heads * hd + e, g, @floatCast(@as(f16, @floatCast(v))));
                    const vrow = f32s(before[2])[t * kvh * hd ..][0 .. kvh * hd];
                    for (0..kvh) |hh| for (0..2) |isv| {
                        const row = ((((p[5] * 2 + isv) * p[6] + hh) * p[4]) + pos) * hd;
                        for (0..hd) |e| {
                            const want: f16 = @floatCast(if (isv == 0) krow[hh * hd + e] else vrow[hh * hd + e]);
                            r.c.add(t * heads * hd + e, @floatCast(@as(f16, @bitCast(kvc[row + e]))), @floatCast(want));
                        }
                    };
                }
                r.buffer = "prepared queries and KV rows";
                return r;
            }
            if (ds.len == 4) {
                // attention: AttnParams words; the CPU's AttentionTask on the
                // prepared queries and the KV cache as they were
                const heads: usize = p[0];
                const first: usize = p[2];
                const tokens: usize = p[3];
                const window: u32 = p[4];
                const context: usize = p[5];
                const slot: usize = p[6];
                const max_kv: usize = p[7];
                const group: usize = @as(usize, 1) << @intCast(p[10]);
                const hd: usize = HEAD_SIZE;
                const scale: f32 = @bitCast(p[11]);
                const qb = f32s(before[0]);
                const kvc: []const u16 = @alignCast(std.mem.bytesAsSlice(u16, before[1][0 .. before[1].len & ~@as(usize, 1)]));
                const gb = f32s(gate_before);
                const outv = f32s(try self.readBack(last.buffers[2], snap, &oat));
                var scores: [8192]f32 = undefined;
                for (0..tokens) |t| for (0..heads) |hh| {
                    const pos = first + t;
                    const visible = lfm3.firstVisiblePosition(window != 0, window, pos);
                    const kh = hh / group;
                    const query = qb[(p[12] / 4) + (t * heads + hh) * hd ..][0..hd];
                    const kblock = ((slot * 2) * max_kv + kh) * context * hd;
                    const vblock = ((slot * 2 + 1) * max_kv + kh) * context * hd;
                    var maximum: f32 = -std.math.inf(f32);
                    if (pos + 1 - visible > scores.len) return r;
                    for (visible..pos + 1) |kp| {
                        var lanes: [8]f32 = @splat(0);
                        for (0..hd / 8) |ii| for (0..8) |ln| {
                            lanes[ln] += query[8 * ii + ln] * @as(f32, @floatCast(@as(f16, @bitCast(kvc[kblock + kp * hd + 8 * ii + ln]))));
                        };
                        var sum = lanes[0];
                        for (1..8) |ln| sum += lanes[ln];
                        scores[kp - visible] = sum * scale;
                        maximum = @max(maximum, scores[kp - visible]);
                    }
                    const length = pos + 1 - visible;
                    var total: f64 = 0;
                    for (scores[0..length]) |*sc| {
                        sc.* = @exp(sc.* - maximum);
                        total += sc.*;
                    }
                    const inverse: f32 = @floatCast(1.0 / total);
                    var acc: [HEAD_SIZE]f32 = @splat(0);
                    for (scores[0..length], visible..) |sc, kp| {
                        const wgt: f32 = @floatCast(@as(f16, @floatCast(sc * inverse)));
                        for (&acc, 0..) |*a, e| a.* += wgt * @as(f32, @floatCast(@as(f16, @bitCast(kvc[vblock + kp * hd + e]))));
                    }
                    const g = 1.0 / (1.0 + @exp(-gb[(p[13] / 4) + t * heads + hh]));
                    const got = outv[(p[14] / 4) + (t * heads + hh) * hd ..][0..hd];
                    for (got, acc, 0..) |gv, a, e| r.c.add((t * heads + hh) * hd + e, gv, a * g);
                };
                r.buffer = "attention outputs";
                return r;
            }
            return r;
        }

        /// The norm a layer's last residual is fused with.
        const NextNorm = struct { norm: lfm3.TensorRef, rows: u32, out: Buffer };

        fn fused(self: *const Self) bool {
            return self.fuse and self.k.residual_norm != null;
        }

        /// One layer: its attention norm first when `first` (else the
        /// layer before fused it with its last residual); its last residual
        /// fused with `next` when there is one and the fused kernel is.
        fn layer(self: *Self, l: *List, ly: *const lfm3.Layer, c: *const Cache, n: u32, first: bool, next: ?NextNorm) Error!void {
            const plan = self.plan;
            const h: u32 = plan.hidden_size;
            const s = &self.s;
            if (first) try self.normQuant(l, 0, ly.attn_norm, n, s.normalized);
            switch (ly.kind) {
                .short_conv => {
                    try self.linear(l, try self.matrixOf(ly.in_proj), n, s.mixed, 3 * h * 4);
                    const taps: u32 = plan.conv_kernel;
                    const cw = [_]u32{ h, n, try self.tensorOffset(ly.conv), @as(u32, ly.slot) * (taps - 1) * h * 4 };
                    if (self.compactOf(&self.k.conv_quant)) |cq| {
                        // (conv and the quant after it in one launch)
                        l.named("conv+quant", ly.conv.index, 0, n);
                        try l.add(cq, kernels.convQuantGroups(h), &.{ s.mixed, self.weights, c.conv, s.mixer, s.act_q, s.act_d, s.act_sums }, &cw);
                    } else {
                        l.named("conv", ly.conv.index, 0, n);
                        try l.add(&self.k.conv.?, kernels.convGroups(h), &.{ s.mixed, self.weights, c.conv, s.mixer }, &cw);
                        try self.quant(l, s.mixer, h, n);
                    }
                    try self.linear(l, try self.matrixOf(ly.out_proj), n, s.projected, h * 4);
                },
                .attention => try self.attention(l, ly, c, n),
            }
            try self.residualNorm(l, ly.post_attention_norm, ly.ffn_norm, n, s.normalized);
            const ff: u32 = plan.feed_forward_size;
            try self.linear(l, try self.matrixOf(ly.ffn_gate), n, s.ffn_gate, ff * 4);
            try self.linear(l, try self.matrixOf(ly.ffn_up), n, s.ffn_up, ff * 4);
            l.named("swiglu+quant", null, 0, n);
            if (self.compactOf(&self.k.swiglu1)) |sq| {
                try l.add(sq, kernels.quant1Groups(ff, n), &.{ s.ffn_gate, s.ffn_up, s.ffn_gate, s.act_q, s.act_d, s.act_sums }, &kernels.quantParams(ff, 0, 0, 0, 0));
            } else try l.add(&self.k.swiglu.?, kernels.quantGroups(self.caps, .swiglu, ff, n), &.{ s.ffn_gate, s.ffn_up, s.ffn_gate, s.act_q, s.act_d, s.act_sums }, &kernels.quantParams(ff, 0, 0, 0, 0));
            try self.linear(l, try self.matrixOf(ly.ffn_down), n, s.projected, h * 4);
            if (next) |nx| {
                if (self.fused() and nx.rows == n) {
                    try self.residualNorm(l, ly.post_ffw_norm, nx.norm, n, nx.out);
                    return;
                }
            }
            try self.residual(l, ly.post_ffw_norm, n);
        }

        /// residual(`post`), then normQuant(`norm`) of the same rows into
        /// `normalized`: one dispatch where the fused kernel is.
        fn residualNorm(self: *Self, l: *List, post: lfm3.TensorRef, norm: lfm3.TensorRef, n: u32, normalized: Buffer) Error!void {
            if (!self.fused()) {
                try self.residual(l, post, n);
                return self.normQuant(l, 0, norm, n, normalized);
            }
            const h = self.plan.hidden_size;
            const s = &self.s;
            const w = if (self.plan.sandwich_norms) try self.tensorOffset(post) else 0;
            l.named("residual+norm+quant", norm.index, 0, n);
            const prog = self.compactOf(&self.k.residual_norm2) orelse &self.k.residual_norm.?;
            try l.add(prog, .{ 1, n, 1 }, &.{ s.hidden, s.projected, self.weights, normalized, s.act_q, s.act_d, s.act_sums }, &kernels.ResidualNormParams.words(h, self.plan.rms_norm_epsilon, 0, try self.tensorOffset(norm), 0, w));
        }

        fn attention(self: *Self, l: *List, ly: *const lfm3.Layer, c: *const Cache, n: u32) Error!void {
            const plan = self.plan;
            const s = &self.s;
            const heads: u32 = plan.head_count;
            const kv_heads: u32 = ly.kv_head_count;
            const position: u32 = @intCast(c.cpu.position);
            try self.linear(l, try self.matrixOf(ly.attn_q), n, s.query, heads * kernels.HEAD_SIZE * 4);
            try self.linear(l, try self.matrixOf(ly.attn_k), n, s.key, kv_heads * kernels.HEAD_SIZE * 4);
            try self.linear(l, try self.matrixOf(ly.attn_v), n, s.value, kv_heads * kernels.HEAD_SIZE * 4);
            try self.linear(l, try self.matrixOf(ly.attn_gate), n, s.gate, heads * 4);
            const pp = kernels.PrepareParams{
                .heads = heads,
                .kv_heads = kv_heads,
                .epsilon = plan.rms_norm_epsilon,
                .first_position = position,
                .context = @intCast(c.cpu.context),
                .slot = ly.slot,
                .max_kv_heads = plan.max_kv_head_count,
                .query_norm = try self.tensorOffset(ly.attn_q_norm),
                .key_norm = try self.tensorOffset(ly.attn_k_norm),
            };
            const rope = if (ly.sliding_window) s.rope_swa else s.rope_full;
            l.named("prepare", null, 0, n);
            try l.add(self.compactOf(&self.k.prepare2) orelse &self.k.prepare.?, kernels.prepareGroups(heads, kv_heads, n), &.{ s.query, s.key, s.value, self.weights, self.weights, rope, c.kv }, &pp.words());
            // A seen pass's full-attention layer: the state's rows, then each
            // group's, each run reading the same keys. Else causal: every row
            // up to its own position (a sliding layer always).
            if (self.sees != null and !ly.sliding_window) {
                var runs: [MAX_SEEN_GROUPS + 1]Seen = undefined;
                const k = seenRuns(self.sees.?, n, &runs) orelse return error.Unsupported;
                for (runs[0..k]) |r| try self.attend(l, ly, c, r);
            } else try self.attend(l, ly, c, .{ .first = 0, .count = n, .seen = 0, .hole_first = 0, .hole_end = 0 });
            // (the compact combine quantized each launch's rows itself)
            if (self.compactOf(&self.k.combine_quant) == null) try self.quant(l, s.mixer, @intCast(plan.queryWidth()), n);
            try self.linear(l, try self.matrixOf(ly.attn_output), n, s.projected, plan.hidden_size * 4);
        }

        /// The attention launches of rows `r.first` .. + `r.count` of the
        /// call (scores, softmax, values, combine), attention_tokens tokens a
        /// launch: causal, or (r.seen set) all reading the same keys.
        fn attend(self: *Self, l: *List, ly: *const lfm3.Layer, c: *const Cache, r: Seen) Error!void {
            const plan = self.plan;
            const s = &self.s;
            const heads: u32 = plan.head_count;
            const kv_heads: u32 = ly.kv_head_count;
            const position: u32 = @intCast(c.cpu.position);
            const at = @min(self.attentionTokens(), self.options.max_batch);
            var t0: u32 = r.first;
            while (t0 < r.first + r.count) : (t0 += at) {
                const tokens = @min(at, r.first + r.count - t0);
                const ap = kernels.AttnParams{
                    .heads = heads,
                    .kv_heads = kv_heads,
                    .first_position = position + t0,
                    .tokens = tokens,
                    .window = if (ly.sliding_window) plan.sliding_window else 0,
                    .context = @intCast(c.cpu.context),
                    .slot = ly.slot,
                    .max_kv_heads = plan.max_kv_head_count,
                    .span = self.options.max_span,
                    .chunks = self.chunks(),
                    .query = t0 * heads * kernels.HEAD_SIZE * 4,
                    .gate = t0 * heads * 4,
                    .out = t0 * heads * kernels.HEAD_SIZE * 4,
                    .seen = r.seen,
                    .hole_first = r.hole_first,
                    .hole_end = r.hole_end,
                };
                const words = ap.words();
                const prefill = tokens > 1 and self.k.scores_prefill != null;
                const hg = self.heads_per_group;
                const tt: u32 = if (prefill) self.tokens_per_group else 1;
                const scores = if (prefill) &self.k.scores_prefill.? else &self.k.scores_decode.?;
                const values = if (prefill) &self.k.values_prefill.? else self.compactOf(&self.k.values_decode1) orelse &self.k.values_decode.?;
                l.named("attention scores", null, t0, tokens);
                try l.add(scores, kernels.scoreGroups(ap, hg, tt), &.{ s.query, c.kv, s.scores }, &words);
                l.named("attention softmax", null, t0, tokens);
                try l.add(&self.k.softmax.?, kernels.softmaxGroups(ap), &.{s.scores}, &words);
                l.named("attention values", null, t0, tokens);
                try l.add(values, kernels.valueGroups(ap, hg, tt), &.{ c.kv, s.scores, s.partial }, &words);
                if (self.compactOf(&self.k.combine_quant)) |cq| {
                    // (combine and the quant of its rows in one launch)
                    l.named("attention combine+quant", null, t0, tokens);
                    try l.add(cq, kernels.combineQuantGroups(ap), &.{ s.partial, s.gate, s.mixer, s.act_q, s.act_d, s.act_sums }, &words);
                } else {
                    l.named("attention combine", null, t0, tokens);
                    try l.add(&self.k.combine.?, kernels.combineGroups(ap), &.{ s.partial, s.gate, s.mixer }, &words);
                }
            }
        }

        /// RMSNorm `n` rows of hidden width (from byte `x_off` of hidden)
        /// into `normalized`, and quantize them into the activation arrays.
        fn normQuant(self: *Self, l: *List, x_off: u32, norm: lfm3.TensorRef, n: u32, normalized: Buffer) Error!void {
            const h = self.plan.hidden_size;
            const s = &self.s;
            l.named("norm+quant", norm.index, x_off / (h * 4), n);
            const qp = kernels.quantParams(h, self.plan.rms_norm_epsilon, x_off, try self.tensorOffset(norm), 0);
            if (self.compactOf(&self.k.norm_quant2)) |nq| {
                try l.add(nq, .{ 1, n, 1 }, &.{ s.hidden, self.weights, normalized, s.act_q, s.act_d, s.act_sums }, &qp);
            } else try l.add(&self.k.norm_quant.?, kernels.quantGroups(self.caps, .norm, h, n), &.{ s.hidden, self.weights, normalized, s.act_q, s.act_d, s.act_sums }, &qp);
        }

        /// `n` rows of `width` in `x` into the activation arrays.
        fn quant(self: *Self, l: *List, x: Buffer, width: u32, n: u32) Error!void {
            const s = &self.s;
            l.named("quant", null, 0, n);
            if (self.compactOf(&self.k.quant1)) |q1| {
                if (width % kernels.QK_K == 0) return l.add(q1, kernels.quant1Groups(width, n), &.{ x, x, x, s.act_q, s.act_d, s.act_sums }, &kernels.quantParams(width, 0, 0, 0, 0));
            }
            try l.add(&self.k.quant.?, kernels.quantGroups(self.caps, .plain, width, n), &.{ x, x, x, s.act_q, s.act_d, s.act_sums }, &kernels.quantParams(width, 0, 0, 0, 0));
        }

        /// hidden += post_norm(projected) (sandwich norms) or + projected.
        fn residual(self: *Self, l: *List, norm: lfm3.TensorRef, n: u32) Error!void {
            const h = self.plan.hidden_size;
            const w = if (self.plan.sandwich_norms) try self.tensorOffset(norm) else 0;
            const s = &self.s;
            l.named("residual", if (self.plan.sandwich_norms) norm.index else null, 0, n);
            try l.add(&self.k.residual.?, .{ 1, n, 1 }, &.{ s.hidden, s.projected, self.weights }, &.{ h, @as(u32, @bitCast(self.plan.rms_norm_epsilon)), w });
        }

        /// out[t][row] = W[row] . activations[t]: passes of up to 8 tokens,
        /// each by the variant for its tokens.
        fn linear(self: *Self, l: *List, m: MatrixInfo, n: u32, out: Buffer, out_stride: u32) Error!void {
            const s = &self.s;
            const k: u32 = m.blocks * @as(u32, quantized.QK_K);
            // a few tokens: one narrow pass (each block read once for them)
            if (n >= 2 and n <= self.options.narrow_tokens and n <= MATRIX_VARIANTS and m.blocks >= NARROW_LAYOUT.step()) {
                const progs = if (m.q4) &self.k.q4k_narrow else &self.k.q6k_narrow;
                if (progs[n - 1]) |*prog| {
                    const p = kernels.MatrixParams{ .row_bytes = m.row_bytes, .blocks = m.blocks, .rows = m.rows, .out_stride = out_stride, .weights = m.offset };
                    l.named(if (m.q4) "matrix q4k narrow" else "matrix q6k narrow", m.tensor, 0, n);
                    return l.add(prog, kernels.matrixGroupsWith(NARROW_LAYOUT, m.rows), &.{ self.weights, s.act_q, s.act_d, s.act_sums, out }, &p.words(.q4_k));
                }
            }
            // a prompt's part: one tiled launch for all its tokens
            if (self.tiledProgram(m.q4, n)) |tp| {
                const p = kernels.TiledParams{ .m = .{
                    .row_bytes = m.row_bytes,
                    .blocks = m.blocks,
                    .rows = m.rows,
                    .out_stride = out_stride,
                    .weights = m.offset,
                }, .tokens = n };
                l.named(if (tp.mma) (if (m.q4) "matrix q4k mma" else "matrix q6k mma") else if (m.q4) "matrix q4k tiled" else "matrix q6k tiled", m.tensor, 0, n);
                return l.add(tp.prog, kernels.tiledGroups(tp.groups, m.rows, n), &.{ self.weights, s.act_q, s.act_d, s.act_sums, out }, &p.words());
            }
            var first: u32 = 0;
            while (first < n) {
                const tokens = @min(n - first, MATRIX_VARIANTS);
                const prog = if (m.q4) &self.k.q4k[tokens - 1] else &self.k.q6k[tokens - 1];
                const p = kernels.MatrixParams{
                    .row_bytes = m.row_bytes,
                    .blocks = m.blocks,
                    .rows = m.rows,
                    .out_stride = out_stride,
                    .weights = m.offset,
                    .act_q = first * k,
                    .act_d = first * m.blocks * 4,
                    .act_sums = first * m.blocks * 32,
                    .out = first * out_stride,
                };
                var program: *const Program = if (prog.*) |*pp| pp else return error.Unsupported;
                var groups = kernels.matrixGroups(self.caps, m.rows);
                if (tokens == 1) {
                    const lay = self.layoutOf(m);
                    if (m.blocks >= lay.step()) if (self.matrixProgram(m.q4, lay)) |alt| {
                        program = alt;
                        groups = kernels.matrixGroupsWith(lay, m.rows);
                    };
                }
                l.named(if (m.q4) "matrix q4k" else "matrix q6k", m.tensor, first, tokens);
                try l.add(program, groups, &.{ self.weights, s.act_q, s.act_d, s.act_sums, out }, &p.words(.q4_k));
                first += tokens;
            }
        }

        /// The tiled program a pass of `n` tokens takes, and its token
        /// groups: the fewest groups whose tile holds the pass (or the
        /// largest built), when n is at least options.tiled_tokens; null:
        /// passes of up to 8 tokens.
        fn tiledProgram(self: *const Self, q4: bool, n: u32) ?struct { prog: *const Program, groups: u32, mma: bool = false } {
            const from = self.tiledFrom();
            if (from == 0 or n < from) return null;
            // (Q4_K on the tensor cores where they are: its tile is the
            // largest tiled one's)
            if (q4 and self.options.mma) if (self.k.q4k_mma) |*p| return .{ .prog = p, .groups = kernels.MAX_TILE_GROUPS, .mma = true };
            if (!q4 and self.options.mma and self.options.mma_q6) if (self.k.q6k_mma) |*p| return .{ .prog = p, .groups = kernels.MAX_TILE_GROUPS, .mma = true };
            const progs = if (q4) &self.k.q4k_tiled else &self.k.q6k_tiled;
            var best: ?usize = null;
            for (0..TILED_VARIANTS) |gi| {
                if (progs[gi] == null) continue;
                best = gi;
                const tt = (@as(u32, 1) << @intCast(gi)) * kernels.TILE_GROUP_TOKENS;
                if (tt >= n) break;
            }
            const gi = best orelse return null;
            return .{ .prog = &progs[gi].?, .groups = @as(u32, 1) << @intCast(gi) };
        }

        /// Tokens one attention launch takes: Options.attention_tokens.
        fn attentionTokens(self: *const Self) u32 {
            if (self.options.attention_tokens) |n| return n;
            return switch (self.caps.target) {
                .sm_75, .interp => 64,
                else => 16,
            };
        }

        /// The fewest tokens a tiled pass takes (0: never): Options.tiled_tokens.
        fn tiledFrom(self: *const Self) u32 {
            if (self.options.tiled_tokens) |n| return n;
            return switch (self.caps.target) {
                .sm_75, .interp => 2,
                else => 0,
            };
        }

        // ── The matrices' layouts (adaptive) ──

        /// Each matrix shape's layouts and their times (for the log).
        pub fn tunings(self: *const Self) []const Tuned {
            return self.tuned[0..self.n_tuned];
        }

        /// The one-token program of `lay` (the default's own, or an
        /// alternate's); null when it was not built.
        fn matrixProgram(self: *Self, q4: bool, lay: kernels.Layout) ?*const Program {
            if (lay.lanes == kernels.Layout.of(self.caps).lanes and lay.unroll == 1 and lay.slots == 1 and lay.threads == 64) {
                const p = if (q4) &self.k.q4k[0] else &self.k.q6k[0];
                return if (p.*) |*pp| pp else null;
            }
            for (LAYOUTS, 0..) |x, li| if (x.lanes == lay.lanes and x.unroll == lay.unroll and x.slots == lay.slots and x.threads == lay.threads) {
                const p = if (q4) &self.k.q4k1[li] else &self.k.q6k1[li];
                return if (p.*) |*pp| pp else null;
            };
            return null;
        }

        /// The layout a one-token pass over `m` takes.
        fn layoutOf(self: *const Self, m: MatrixInfo) kernels.Layout {
            for (self.tuned[0..self.n_tuned]) |t| {
                if (t.q4 == m.q4 and t.rows == m.rows and t.blocks == m.blocks) return .{ .lanes = t.lanes, .unroll = t.unroll, .slots = t.slots, .threads = t.threads };
            }
            return .{ .lanes = kernels.Layout.of(self.caps).lanes };
        }

        /// Every matrix shape of the model file, its one-token pass timed
        /// in each layout on the model's own weights, streaming as a decode
        /// step reads them: one dispatch for each of the shape's tensors
        /// (every layer's; legion29's tuning ran one tensor again and again,
        /// in the GPU's L2, and picked layouts for a cache the step never
        /// has). The best of two runs each, the device's timestamps, the
        /// fastest kept. With options.matrix_lanes, that layout everywhere;
        /// where the device keeps no timestamps, the default. Only time
        /// differs: a failure here leaves the default.
        fn tuneMatrices(self: *Self) void {
            const default_lanes = kernels.Layout.of(self.caps).lanes;
            for (self.index.tensors[0..self.index.tensor_count], 0..) |*t, ti| {
                if (t.dimension_count != 2 or (t.ggml_type != 12 and t.ggml_type != 14)) continue;
                const blocks: u32 = @intCast(t.dimensions[0] / quantized.QK_K);
                const m = MatrixInfo{
                    .offset = @intCast(t.file_offset),
                    .row_bytes = @intCast(blocks * blockBytes(t.ggml_type)),
                    .rows = @intCast(t.dimensions[1]),
                    .blocks = blocks,
                    .q4 = t.ggml_type == 12,
                    .tensor = @intCast(ti),
                };
                var seen = false;
                for (self.tuned[0..self.n_tuned]) |x| {
                    if (x.q4 == m.q4 and x.rows == m.rows and x.blocks == m.blocks) seen = true;
                }
                if (seen) continue;
                if (self.n_tuned == MAX_TUNED) return;
                var tu = Tuned{ .q4 = m.q4, .rows = m.rows, .blocks = m.blocks, .lanes = default_lanes };
                if (self.options.matrix_lanes != 0) {
                    const want = kernels.Layout{ .lanes = self.options.matrix_lanes, .unroll = @max(1, self.options.matrix_unroll), .slots = @max(1, self.options.matrix_slots) };
                    const plain = kernels.Layout{ .lanes = want.lanes };
                    const lay = if (m.blocks >= want.step() and self.matrixProgram(m.q4, want) != null) want else plain;
                    if (self.matrixProgram(m.q4, lay) != null) {
                        tu.lanes = lay.lanes;
                        tu.unroll = lay.unroll;
                        tu.slots = lay.slots;
                    }
                } else {
                    var best: u64 = 0;
                    for (LAYOUTS, 0..) |lay, li| {
                        if (m.blocks < lay.step()) continue;
                        const r = self.timeMatrix(m, lay) orelse continue;
                        tu.ns[li] = r.ns;
                        tu.tensors = r.tensors;
                        if (best == 0 or r.ns < best) {
                            best = r.ns;
                            tu.lanes = lay.lanes;
                            tu.unroll = lay.unroll;
                            tu.slots = lay.slots;
                            tu.threads = lay.threads;
                        }
                    }
                }
                self.tuned[self.n_tuned] = tu;
                self.n_tuned += 1;
            }
        }

        /// A one-token pass over each of `m`'s shape's tensors (up to 32)
        /// in `lay`, one dispatch each as a decode step sends them: the
        /// device's time a tensor (ns, the best of two runs), and how many;
        /// null when it cannot say.
        fn timeMatrix(self: *Self, m: MatrixInfo, lay: kernels.Layout) ?struct { ns: u64, tensors: u32 } {
            const prog = self.matrixProgram(m.q4, lay) orelse return null;
            const s = &self.s;
            // (the scratch it writes: the FFN's, or the logits' for the vocabulary)
            const out = if (@as(u64, m.rows) * 4 <= s.ffn_gate.bytes) s.ffn_gate else if (@as(u64, m.rows) * 4 <= self.out_logits.bytes) self.out_logits else return null;
            const p = kernels.MatrixParams{
                .row_bytes = m.row_bytes,
                .blocks = m.blocks,
                .rows = m.rows,
                .out_stride = m.rows * 4,
                .weights = m.offset,
                .act_q = 0,
                .act_d = 0,
                .act_sums = 0,
                .out = 0,
            };
            const want_type: u32 = if (m.q4) 12 else 14;
            var best: u64 = std.math.maxInt(u64);
            var n: u32 = 0;
            for (0..2) |_| {
                var l = List{ .work = self.work };
                l.named("matrix (timed)", m.tensor, 0, 1);
                n = 0;
                for (self.index.tensors[0..self.index.tensor_count]) |*t| {
                    if (t.dimension_count != 2 or t.ggml_type != want_type) continue;
                    if (t.dimensions[1] != m.rows or t.dimensions[0] / quantized.QK_K != m.blocks) continue;
                    var q = p;
                    q.weights = @intCast(t.file_offset);
                    l.add(prog, kernels.matrixGroupsWith(lay, m.rows), &.{ self.weights, s.act_q, s.act_d, s.act_sums, out }, &q.words(.q4_k)) catch return null;
                    n += 1;
                    if (n == 32) break;
                }
                if (n == 0) return null;
                self.runNow(&l) catch return null;
                const ns = self.dev.lastRunNs();
                if (ns == 0) return null;
                best = @min(best, ns / n);
            }
            return .{ .ns = best, .tensors = n };
        }

        fn tensorOf(self: *const Self, ref: lfm3.TensorRef) Error!*const gguf.TensorInfo {
            if (!ref.present() or ref.index >= self.index.tensor_count) return error.InvalidPlan;
            return &self.index.tensors[ref.index];
        }

        fn tensorOffset(self: *const Self, ref: lfm3.TensorRef) Error!u32 {
            return @intCast((try self.tensorOf(ref)).file_offset);
        }

        /// A matrix of the model file, as its kernel reads it.
        fn matrixOf(self: *const Self, ref: lfm3.TensorRef) Error!MatrixInfo {
            const t = try self.tensorOf(ref);
            if (t.dimension_count != 2 or (t.ggml_type != 12 and t.ggml_type != 14)) return error.Unsupported;
            const blocks: u32 = @intCast(t.dimensions[0] / quantized.QK_K);
            return .{
                .offset = @intCast(t.file_offset),
                .row_bytes = @intCast(blocks * blockBytes(t.ggml_type)),
                .rows = @intCast(t.dimensions[1]),
                .blocks = blocks,
                .q4 = t.ggml_type == 12,
                .tensor = ref.index,
            };
        }

        /// What the kernels and the device can run.
        fn supported(plan: *const lfm3.Plan, index: *const gguf.Index(tensor_capacity), options: Options, caps: Caps) Error!void {
            const h = plan.hidden_size;
            if (caps.subgroup < 8 or !std.math.isPowerOfTwo(caps.subgroup) or caps.max_group < 64) return error.Unsupported;
            const row_threads = kernels.rowThreads(caps);
            if (!std.math.isPowerOfTwo(row_threads)) return error.Unsupported;
            if (h == 0 or h % quantized.QK_K != 0 or h % row_threads != 0) return error.Unsupported;
            if (plan.feed_forward_size == 0 or plan.feed_forward_size % quantized.QK_K != 0) return error.Unsupported;
            if (plan.queryWidth() % quantized.QK_K != 0) return error.Unsupported;
            if (plan.vocabulary_size == 0 or !plan.output.present()) return error.Unsupported;
            // (the most launches: the smaller default)
            const attention_tokens = options.attention_tokens orelse 16;
            if (options.max_batch == 0 or options.max_batch > MAX_BATCH or attention_tokens == 0 or options.max_run == 0) return error.Unsupported;
            if (options.max_span < kernels.VALUE_CHUNK or options.max_span % kernels.VALUE_CHUNK != 0) return error.Unsupported;
            if (plan.layer_count == 0) return error.Unsupported;
            if (plan.conv_layer_count > 0 and (plan.conv_kernel < kernels.MIN_TAPS or plan.conv_kernel > kernels.MAX_TAPS)) return error.Unsupported;
            if (plan.attention_layer_count > 0) {
                if (plan.head_size != kernels.HEAD_SIZE or plan.head_count == 0 or plan.max_kv_head_count == 0) return error.Unsupported;
                const kv = attentionGroupSize(plan);
                if (kv == 0) return error.Unsupported;
                const group = plan.head_count / kv;
                if (!std.math.isPowerOfTwo(group)) return error.Unsupported;
                for (plan.layers[0..plan.layer_count]) |*l| {
                    if (l.kind == .attention and l.kv_head_count != kv) return error.Unsupported;
                }
            }
            for (index.tensors[0..index.tensor_count]) |*t| {
                // (GPU loads of 16-byte rows and f32 vectors)
                if (t.file_offset % 16 != 0) return error.Unsupported;
            }
            if (!plan.token_embedding.present()) return error.InvalidPlan;
            const emb = &index.tensors[plan.token_embedding.index];
            if (emb.ggml_type != 12 and emb.ggml_type != 14) return error.Unsupported;
            var it = Matrices{ .plan = plan };
            while (it.next()) |ref| {
                const t = &index.tensors[ref.index];
                if (t.dimension_count != 2 or (t.ggml_type != 12 and t.ggml_type != 14)) return error.Unsupported;
                if (t.dimensions[0] == 0 or t.dimensions[0] % quantized.QK_K != 0 or t.dimensions[1] == 0) return error.Unsupported;
            }
            // (a call of up to WHOLE_TOKENS tokens is one list; a longer
            // pass a list a layer)
            const whole = @min(options.max_batch, WHOLE_TOKENS);
            if (launchesFor(plan, whole, @min(attention_tokens, whole)) > MAX_DISPATCHES) return error.Unsupported;
            if (options.max_batch > WHOLE_TOKENS and layerLaunchesFor(options.max_batch, attention_tokens) > MAX_DISPATCHES) return error.Unsupported;
        }
    };
}

/// The KV head count of the attention layers (they all have the same).
fn attentionGroupSize(plan: *const lfm3.Plan) u32 {
    for (plan.layers[0..plan.layer_count]) |*l| {
        if (l.kind == .attention) return l.kv_head_count;
    }
    return 0;
}

const Formats = struct { q4: bool = false, q6: bool = false };

fn formatsUsed(plan: *const lfm3.Plan, index: anytype) Formats {
    var f = Formats{};
    var it = Matrices{ .plan = plan };
    while (it.next()) |ref| {
        switch (index.tensors[ref.index].ggml_type) {
            12 => f.q4 = true,
            14 => f.q6 = true,
            else => {},
        }
    }
    return f;
}

/// Every matrix the forward pass multiplies.
const Matrices = struct {
    plan: *const lfm3.Plan,
    layer: usize = 0,
    slot: usize = 0,

    fn next(self: *Matrices) ?lfm3.TensorRef {
        while (self.layer < self.plan.layer_count) {
            const l = &self.plan.layers[self.layer];
            const refs = [_]lfm3.TensorRef{ l.in_proj, l.out_proj, l.attn_q, l.attn_k, l.attn_v, l.attn_gate, l.attn_output, l.ffn_gate, l.ffn_up, l.ffn_down };
            while (self.slot < refs.len) {
                const ref = refs[self.slot];
                self.slot += 1;
                if (ref.present()) return ref;
            }
            self.layer += 1;
            self.slot = 0;
        }
        if (self.layer == self.plan.layer_count) {
            self.layer += 1;
            if (self.plan.output.present()) return self.plan.output;
        }
        return null;
    }
};

/// Dispatches one call of `tokens` tokens sends at most.
pub fn launchesFor(plan: *const lfm3.Plan, tokens: u32, attention_tokens: u32) u32 {
    const passes = (tokens + MATRIX_VARIANTS - 1) / MATRIX_VARIANTS;
    const attn = (tokens + attention_tokens - 1) / attention_tokens;
    var n: u32 = 4; // the inputs' and the KV rows' copies, the output norm, the logits
    for (plan.layers[0..plan.layer_count]) |*l| {
        // two norms, two residuals, SwiGLU; the FFN's three matrices
        n += 5 + 3 * passes;
        n += switch (l.kind) {
            .short_conv => 2 + 2 * passes,
            .attention => 2 + 4 * attn + 5 * passes,
        };
    }
    return n;
}

/// Dispatches one layer of a seen pass of `tokens` tokens sends at most (an
/// attention layer's: more than a conv layer's), the inputs' and the KV
/// rows' copies with the first.
pub fn layerLaunchesFor(tokens: u32, attention_tokens: u32) u32 {
    const passes = (tokens + MATRIX_VARIANTS - 1) / MATRIX_VARIANTS;
    // (each run's last launch may be a short one)
    const attn = (tokens + attention_tokens - 1) / attention_tokens + MAX_SEEN_GROUPS + 1;
    return 2 + 5 + 3 * passes + 2 + 4 * attn + 5 * passes;
}

const HEAD_SIZE = kernels.HEAD_SIZE;

/// lfm3_executor's rmsNormRow (locate's CPU side).
fn rmsNormRow(input: []const f32, weight: []const f32, output: []f32, epsilon: f32) void {
    var squares: f64 = 0;
    for (input) |value| squares += @as(f64, value) * value;
    const mean: f32 = @floatCast(squares / @as(f64, @floatFromInt(input.len)));
    const inverse = 1.0 / @sqrt(mean + epsilon);
    for (input, weight, output[0..input.len]) |value, scale, *destination| destination.* = value * inverse * scale;
}

fn blockBytes(ggml_type: u32) usize {
    return if (ggml_type == 12) quantized.Q4_K_BLOCK_BYTES else quantized.Q6_K_BLOCK_BYTES;
}

fn argmax(v: []const f32) usize {
    var best: usize = 0;
    for (v, 0..) |x, i| {
        if (x > v[best]) best = i;
    }
    return best;
}
