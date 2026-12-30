//! @zpm/gpu intel_device — an Intel integrated GPU (Gen8 to Gen12 Xe-LP) as
//! a gpu.Device: programs from kir_eu, buffers and batches through the
//! intel module's Device (Galaxy's /dev/galaxy-intel, or its emulator).
//!
//! Memory is unified and the GPU snoops the CPU's caches: toDevice and
//! fromDevice do nothing, `import` is zero copy. A run is one batch (more
//! when it does not fit one): its state (descriptors, constants, binding
//! tables) sits behind the commands in a buffer of the run's own, FRAMES of
//! them in turn. Dispatches that do not touch each other's memory run
//! together (device.Hazards decides). The GPU's clock is taken before and
//! after each batch.
//!
//! Programs live in one heap, whose address is the instruction base.
//!
//! `Emu` is the same over intel/gpgpu_emu.sig: the batch is read back and
//! the kernels run on the CPU. `selfTest` compares rows (or anything) before
//! the GPU is trusted: that is selftest.sig's and the caller's.
//!
//! Allocation-free: a Gpu is about 10 KB, the caller's.

const std = @import("std");
const dv = @import("device.sig");
const kir_eu = @import("kir_eu.sig");
const intel = @import("intel");
const gpgpu = intel.gpgpu;
const cmd = intel.cmd;
pub const Gen = intel.eu.Gen;

const Caps = dv.Caps;
const Buffer = dv.Buffer;
const Kind = dv.Kind;
const Binary = dv.Binary;
const Program = dv.Program;
const Dispatch = dv.Dispatch;
const Error = dv.Error;
const Fence = dv.Fence;

/// Batches in flight.
pub const FRAMES = 4;
/// Bytes of one: the commands, then the state.
pub const FRAME_BYTES = BATCH_BYTES + STATE_BYTES;
const BATCH_BYTES = 80 * 1024;
const STATE_BYTES = 512 * 1024;
/// Room for the programs' code.
pub const HEAP_BYTES = 4 << 20;
pub const MAX_PROGRAMS = 256;
/// Dispatches whose ends a profiled run keeps.
pub const MAX_PROFILE = 512;
/// The GPU memory a Gpu takes for itself.
pub const OWN_BYTES = FRAMES * FRAME_BYTES + HEAP_BYTES;
/// Past the end of a kernel the instruction fetch still reads ahead.
const CODE_PAD = 256;
/// The clock is 36 bits wide.
const CLOCK_MASK: u64 = (1 << 36) - 1;
/// In a frame, before the commands: the clock at the start and the end,
/// then every dispatch's when profiling.
const CLOCKS = 2;

const Frame = struct {
    buf: intel.device.Buffer = .{},
    fence: u64 = 0,
    run: u64 = 0,
    /// its clock was read
    counted: bool = true,
};
const Prog = struct { at: u32 = 0, len: u32 = 0 };

/// What the GPU is, from what the driver says of it; null: a generation
/// there is no backend for.
pub fn capsFor(info: *const intel.device.Info, device_bytes: u64) ?Caps {
    const gen = gpgpu.genOf(info.gen) orelse return null;
    var c = kir_eu.capsOf(gen, device_bytes);
    const threads: u32 = @min(info.max_group_threads, kir_eu.MAX_THREADS);
    if (threads == 0) return null;
    c.max_group = threads * 16;
    if (info.slm_bytes != 0) c.shared_bytes = @min(info.slm_bytes, 64 * 1024);
    if (info.timestamp_hz != 0) c.timestamp_hz = info.timestamp_hz;
    c.stamps = true;
    return c;
}

pub const Gpu = struct {
    dev: intel.device.Device,
    gen: Gen,
    caps: Caps,
    frames: [FRAMES]Frame = [_]Frame{.{}} ** FRAMES,
    next: usize = 0,
    heap: intel.device.Buffer = .{},
    progs: [MAX_PROGRAMS]Prog = [_]Prog{.{}} ** MAX_PROGRAMS,
    runs: u64 = 0,
    run_ticks: u64 = 0,
    total_ticks: u64 = 0,
    blocked: u64 = 0,
    profiling: bool = false,
    ends: [MAX_PROFILE]u64 = undefined,
    nends: usize = 0,
    submissions: u64 = 0,

    pub fn init(g: *Gpu, dev: intel.device.Device, device_bytes: u64) Error!void {
        const caps = capsFor(dev.info, device_bytes) orelse return error.Unsupported;
        g.* = .{ .dev = dev, .gen = gpgpu.genOf(dev.info.gen).?, .caps = caps };
        errdefer g.deinit();
        g.heap = dev.alloc(HEAP_BYTES) catch return error.OutOfMemory;
        for (&g.frames) |*f| f.buf = dev.alloc(FRAME_BYTES) catch return error.OutOfMemory;
    }

    /// Its own memory back (the caller's buffers and programs are gone).
    pub fn deinit(g: *Gpu) void {
        for (&g.frames) |*f| {
            if (f.buf.cpu.len == 0) continue;
            if (f.fence != 0) g.dev.wait(f.fence, 10_000_000) catch {};
            g.dev.free(f.buf);
            f.* = .{};
        }
        if (g.heap.cpu.len != 0) g.dev.free(g.heap);
        g.heap = .{};
    }

    pub fn device(g: *Gpu) dv.Device {
        return .{ .ctx = g, .vtable = &vtable, .caps = g.caps };
    }

    const vtable = dv.Device.VTable{
        .alloc = alloc,
        .free = free,
        .import = import,
        .toDevice = sync,
        .fromDevice = sync,
        .load = load,
        .unload = unload,
        .run = run,
        .wait = wait,
        .done = done,
        .lastRunNs = lastRunNs,
        .profile = profile,
        .dispatchNs = dispatchNs,
        .busy = busy,
    };

    fn self(ctx: *anyopaque) *Gpu {
        return @ptrCast(@alignCast(ctx));
    }

    fn alloc(ctx: *anyopaque, bytes: u64, kind: Kind) ?Buffer {
        const g = self(ctx);
        const n = std.math.cast(usize, @max(bytes, 4)) orelse return null;
        const b = g.dev.alloc(n) catch return null;
        return .{ .gpu = b.va, .cpu = b.cpu[0..@min(n, b.cpu.len)], .bytes = bytes, .handle = b.handle, .kind = kind };
    }

    fn free(ctx: *anyopaque, b: Buffer) void {
        self(ctx).dev.free(.{ .va = b.gpu, .cpu = b.cpu, .handle = b.handle });
    }

    /// The caller's memory where it lies: its pages are mapped whole.
    /// Memory only read by the CPU's mapping (a model file) is mapped so.
    fn import(ctx: *anyopaque, cpu: []u8) ?Buffer {
        const g = self(ctx);
        if (cpu.len == 0) return null;
        const PAGE = 4096;
        const off = @intFromPtr(cpu.ptr) % PAGE;
        const n = std.mem.alignForward(usize, off + cpu.len, PAGE);
        const p: [*]u8 = cpu.ptr - off;
        const b = g.dev.import(p[0..n], true) catch g.dev.import(p[0..n], false) catch return null;
        return .{ .gpu = b.va + off, .cpu = cpu, .bytes = cpu.len, .handle = b.handle, .kind = .host };
    }

    fn sync(ctx: *anyopaque, b: Buffer, off: u64, len: u64) void {
        _ = ctx;
        _ = b;
        _ = off;
        _ = len;
    }

    // ── Programs ──

    fn load(ctx: *anyopaque, bin: *const Binary) Error!Program {
        const g = self(ctx);
        const info = kir_eu.Info.fromExtra(bin.extra) orelse return error.BadProgram;
        if (info.gen != g.gen or bin.target != g.caps.target or bin.code.len == 0 or bin.code.len % 16 != 0) return error.BadProgram;
        const n = bin.group[0] *| bin.group[1] *| bin.group[2];
        if (n == 0 or info.threads(n) > @min(g.dev.info.max_group_threads, kir_eu.MAX_THREADS)) return error.Unsupported;
        const need: u32 = @intCast(std.mem.alignForward(usize, bin.code.len + CODE_PAD, 64));
        const slot = for (&g.progs) |*p| {
            if (p.len == 0) break p;
        } else return error.OutOfMemory;
        // the first gap that holds it
        var at: u32 = 0;
        again: while (true) {
            for (g.progs) |p| if (p.len != 0 and at < p.at + p.len and p.at < at + need) {
                at = p.at + p.len;
                continue :again;
            };
            break;
        }
        if (at + need > g.heap.cpu.len) return error.OutOfMemory;
        slot.* = .{ .at = at, .len = need };
        const to = g.heap.cpu[at..][0..need];
        @memcpy(to[0..bin.code.len], bin.code);
        @memset(to[bin.code.len..], 0);
        var p = Program{ .bin = bin.*, .code = .{ .gpu = g.heap.va + at, .cpu = to, .bytes = bin.code.len, .handle = at } };
        p.bin.code = to[0..bin.code.len];
        return p;
    }

    fn unload(ctx: *anyopaque, p: *const Program) void {
        const g = self(ctx);
        for (&g.progs) |*x| if (x.len != 0 and x.at == p.code.handle) {
            // (not while it may still run)
            for (&g.frames) |*f| if (f.fence != 0) g.dev.wait(f.fence, 10_000_000) catch {};
            x.* = .{};
        };
    }

    // ── Runs ──

    /// Frame f's time, once it is done.
    fn collect(g: *Gpu, f: *Frame) void {
        if (f.counted) return;
        f.counted = true;
        const c = f.buf.words();
        const ticks = (clockAt(c, 1) -% clockAt(c, 0)) & CLOCK_MASK;
        g.total_ticks += ticks;
        if (f.run != g.runs) return;
        g.run_ticks += ticks;
    }

    fn clockAt(c: []const u32, i: usize) u64 {
        return (@as(u64, c[2 * i + 1]) << 32) | c[2 * i];
    }

    fn ns(g: *const Gpu, ticks: u64) u64 {
        return @intCast(@as(u128, ticks) * 1_000_000_000 / @max(g.caps.timestamp_hz, 1));
    }

    fn take(g: *Gpu) Error!*Frame {
        const f = &g.frames[g.next];
        g.next = (g.next + 1) % FRAMES;
        if (f.fence != 0) {
            g.dev.wait(f.fence, 0) catch |e| switch (e) {
                error.Timeout => {
                    g.blocked += 1;
                    g.dev.wait(f.fence, 10_000_000) catch return error.DeviceLost;
                },
                else => return error.DeviceLost,
            };
        }
        g.collect(f);
        f.fence = 0;
        return f;
    }

    fn run(ctx: *anyopaque, ds: []const Dispatch) Error!Fence {
        const g = self(ctx);
        g.runs += 1;
        g.run_ticks = 0;
        g.nends = 0;
        var fence: Fence = 0;
        var i: usize = 0;
        while (i < ds.len) {
            const f = try g.take();
            const n = try g.batch(f, ds[i..], i);
            // (a frame takes any one dispatch, or this is one no frame takes)
            if (n == 0) return error.Unsupported;
            i += n;
            fence = f.fence;
        }
        return fence;
    }

    /// As many of `ds` as one frame holds, submitted.
    fn batch(g: *Gpu, f: *Frame, ds: []const Dispatch, before: usize) Error!usize {
        const clocks: u32 = CLOCKS + @as(u32, if (g.profiling) MAX_PROFILE else 0);
        const from = std.mem.alignForward(u32, clocks * 8, 64);
        const all = f.buf.words();
        @memset(all[0 .. clocks * 2], 0);
        var w = cmd.Writer{ .buf = all[from / 4 .. BATCH_BYTES / 4] };
        var st = gpgpu.State{ .cpu = f.buf.cpu[BATCH_BYTES..], .va = f.buf.va + BATCH_BYTES };
        st.reset();
        // the largest constants come first: how many dispatches fit
        var curbe: u32 = 2;
        var bytes: u64 = 0;
        var tables: u64 = 0;
        var n: usize = 0;
        for (ds) |*d| {
            const info = kir_eu.Info.fromExtra(d.prog.bin.extra) orelse return error.BadProgram;
            const items = d.prog.bin.group[0] * d.prog.bin.group[1] * d.prog.bin.group[2];
            const regs = info.cross_regs + @as(u32, info.axes) * info.threads(items);
            const nb: u32 = @intCast(d.buffers.len);
            bytes += gpgpu.stateBytes(nb, regs);
            tables += @as(u64, nb) * 4 + 32;
            if (bytes > STATE_BYTES - gpgpu.State.TABLES or tables > gpgpu.State.TABLES or
                gpgpu.FRAME_WORDS + (n + 1) * gpgpu.LAUNCH_WORDS > w.buf.len) break;
            curbe = @max(curbe, regs);
            n += 1;
        }
        if (n == 0) return 0;
        gpgpu.begin(&w, .{
            .gen = g.gen,
            .mocs = g.dev.info.mocs_wb,
            .max_threads = @max(g.dev.info.max_threads, 1),
            .code = g.heap.va,
            .state = st.va,
            .curbe_regs = curbe,
        });
        gpgpu.timestamp(&w, g.gen, f.buf.va);
        var hz = dv.Hazards{};
        for (ds[0..n], 0..) |*d, i| {
            if (d.graphics != null or d.indirect != null) return error.Unsupported;
            if (hz.barrierBefore(d) and i != 0) gpgpu.barrier(&w, g.gen);
            try g.one(&w, &st, d);
            if (d.stamp) |s| {
                gpgpu.timestamp(&w, g.gen, s.buf.gpu + s.off + 8);
                gpgpu.store(&w, g.gen, s.buf.gpu + s.off, 1);
            }
            if (g.profiling and i < MAX_PROFILE) gpgpu.timestamp(&w, g.gen, f.buf.va + 8 * (CLOCKS + i));
        }
        gpgpu.timestamp(&w, g.gen, f.buf.va + 8);
        gpgpu.end(&w);
        if (w.over) return error.SubmitFailed;
        const fence = g.dev.submit(f.buf, from, @intCast(w.n)) catch |e| return switch (e) {
            error.DeviceLost => error.DeviceLost,
            error.OutOfMemory => error.OutOfMemory,
            else => error.SubmitFailed,
        };
        g.submissions += 1;
        f.fence = fence;
        f.run = g.runs;
        f.counted = false;
        if (g.profiling) {
            // (a profiled run is waited for: its clocks are read here)
            g.dev.wait(fence, 10_000_000) catch return error.DeviceLost;
            const c = f.buf.words();
            for (0..@min(n, MAX_PROFILE)) |i| if (before + i < MAX_PROFILE) {
                g.ends[before + i] = g.ns(g.run_ticks + ((clockAt(c, CLOCKS + i) -% clockAt(c, 0)) & CLOCK_MASK));
                g.nends = before + i + 1;
            };
            g.collect(f);
        }
        return n;
    }

    fn one(g: *Gpu, w: *cmd.Writer, st: *gpgpu.State, d: *const Dispatch) Error!void {
        for (d.groups) |x| if (x == 0) return;
        const bin = &d.prog.bin;
        const info = kir_eu.Info.fromExtra(bin.extra) orelse return error.BadProgram;
        if (d.buffers.len < bin.bindings or d.buffers.len > kir_eu.MAX_BINDINGS) return error.BadProgram;
        var surfaces: [kir_eu.MAX_BINDINGS]gpgpu.Surface = undefined;
        for (d.buffers, 0..) |b, i| {
            // (a surface smaller than its buffer would read zeros)
            if (b.bytes > gpgpu.maxSurface(g.gen) or b.gpu % 4 != 0) return error.Unsupported;
            surfaces[i] = .{ .va = b.gpu, .bytes = b.bytes };
        }
        const items = bin.group[0] * bin.group[1] * bin.group[2];
        const threads = info.threads(items);
        const l = gpgpu.Launch{
            .start = d.prog.code.gpu - g.heap.va,
            .simd = info.simd,
            .threads = threads,
            .last_mask = info.lastMask(items),
            .barrier = info.barrier,
            .shared_bytes = if (info.shared) @max(info.shared_bytes, 1) else 0,
            .cross_regs = info.cross_regs,
            .own_regs = info.axes,
            .groups = d.groups,
        };
        var constants: []u8 = undefined;
        gpgpu.launch(w, st, g.gen, g.dev.info.mocs_wb, &l, surfaces[0..d.buffers.len], &constants) catch return error.SubmitFailed;
        const words: []u32 = @alignCast(std.mem.bytesAsSlice(u32, constants));
        const cross = info.cross(d.params, d.groups, words) catch return error.BadProgram;
        const ids: []u16 = @alignCast(std.mem.bytesAsSlice(u16, constants[cross.len * 4 ..]));
        for (0..threads) |t| _ = info.own(@intCast(t), bin.group, ids[t * info.axes * 16 ..]) catch return error.BadProgram;
    }

    fn wait(ctx: *anyopaque, fence: Fence, timeout_us: u64) Error!void {
        const g = self(ctx);
        if (fence == 0) return;
        g.dev.wait(fence, timeout_us) catch |e| return switch (e) {
            error.Timeout => error.Timeout,
            else => error.DeviceLost,
        };
        for (&g.frames) |*f| if (f.fence != 0 and f.fence <= fence) g.collect(f);
    }

    fn done(ctx: *anyopaque, fence: Fence) bool {
        wait(ctx, fence, 0) catch return false;
        return true;
    }

    fn lastRunNs(ctx: *anyopaque) u64 {
        const g = self(ctx);
        for (&g.frames) |*f| if (!f.counted and f.fence != 0) {
            g.dev.wait(f.fence, 0) catch return 0;
            g.collect(f);
        };
        return g.ns(g.run_ticks);
    }

    fn profile(ctx: *anyopaque, on: bool) bool {
        self(ctx).profiling = on;
        return true;
    }

    fn dispatchNs(ctx: *anyopaque, out: []u64) usize {
        const g = self(ctx);
        const n = @min(out.len, g.nends);
        @memcpy(out[0..n], g.ends[0..n]);
        return n;
    }

    fn busy(ctx: *anyopaque) dv.Busy {
        const g = self(ctx);
        return .{ .gpu_ns = g.ns(g.total_ticks), .blocked = g.blocked };
    }
};

// ── The emulated one ────────────────────────────────────────────────────────

pub const EmuWork = intel.gpgpu_emu.Work;

pub const Emu = struct {
    hw: intel.gpgpu_emu.Emu = .{},
    gpu: Gpu = undefined,

    /// `arena`: all the memory it has (OWN_BYTES of it its own).
    pub fn init(e: *Emu, gen: Gen, arena: []u8, work: *EmuWork) Error!void {
        e.hw.init(gen, arena, work);
        try e.gpu.init(e.hw.device(), arena.len);
        e.gpu.caps.name = switch (gen) {
            .gen8 => "emulated Broadwell",
            .gen9 => "emulated Kaby Lake",
            .gen11 => "emulated Ice Lake",
            .gen12 => "emulated Tiger Lake",
        };
    }

    pub fn device(e: *Emu) dv.Device {
        return e.gpu.device();
    }

    /// What the last lost run stopped at.
    pub fn explain(e: *const Emu, buf: []u8) []const u8 {
        return e.hw.fault.text(e.hw.gen, buf);
    }
};
