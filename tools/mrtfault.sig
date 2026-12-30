//! mrtfault: a G-buffer pass's draw through gfxapi's engine on the real GPU
//! behind /dev/dxg (WSL), to find a fault the emulated RTX does not show:
//! five block-linear colour targets (RGBA8 0, 1, 2, 4 and RGBA32F 3, as
//! Final Fantasy XIV's), a float depth image, many triangles, the compute
//! raster (a target the fragment code never writes keeps a draw off the
//! 3D engine). After each draw: the GPU still there (else dxgkrnl's page
//! fault and the allocations below it), target 3's and target 4's pixels,
//! and target 0's hash at the end.
//!
//!   mrtfault [draws]
//!
//! The scene: MF_TRIS=3000 triangles a draw, MF_W/MF_H the targets (1920 x
//! 1080), MF_FLOAT=0 target 3 RGBA8 too, MF_TARGETS=5 targets (1..8),
//! MF_ROWS=1 targets of rows (not block linear), MF_3D=1 the 3D engine
//! allowed (every target written then), MF_DEPTH=0 no depth image,
//! MF_WRITES=n the outputs the fragment code writes (bit i, output i),
//! MF_VARY=n varyings.
//! The engine and the GPU: MF_NOBIN=1 no bins, MF_NORING=1 no scratch ring
//! (a draw's records a buffer of their own: a read past them faults at
//! once), MF_SERIAL=1 each draw waiting for the one before, MF_BARRIER=1
//! each dispatch for the ones before, MF_PADREGS=n registers added to each
//! QMD, MF_CPU=1 the CPU (KIR's interpreter, bounds-checked), MF_EMU=1 the
//! emulated RTX (MF_REVERSE=1: its warps last first), MF_ALU=1 the tile
//! kernel's bin address alone, MF_LISTS=1 the bin lists checked.
//!
//! What it found (11-29): MF_WRITES=1 at 1920 x 1080 lost the Legion's
//! GPU every time with MF_NORING (a page fault past the draw's triangle
//! buffer), now and then with the ring; not barriers, registers, the bins'
//! arithmetic or their lists, and never on the emulator or the CPU. The
//! tile kernel's triangle read from its shared list gave a stale word now
//! and then; clamped (raster.sig), no fault and the same picture.
//!
//!   sig build-exe -target x86_64-linux -OReleaseSafe
//!     --dep gpu --dep dxg --dep gfxapi --dep nvidia -Mroot=tools/mrtfault.sig
//!     --dep gpu --dep adreno --dep nvidia --dep gfxapi -Mgfxapi=src/gfxapi/gfxapi.sig
//!     --dep nvidia -Mdxg=src/dxg/dxg.sig
//!     --dep nvidia --dep adreno --dep amdgpu --dep intel --dep lfm3_nv_matrix -Mgpu=src/gpu/gpu.sig
//!     --dep nvidia --dep quantized_linear -Mlfm3_nv_matrix=src/core/lfm3_nv_matrix.sig
//!     -Mquantized_linear=src/core/quantized_linear.sig -Mnvidia=src/nvidia/nvidia.sig
//!     -Madreno=src/adreno/adreno.sig -Mamdgpu=src/amdgpu/amdgpu.sig -Mintel=src/intel/intel.sig --name mrtfault

const std = @import("std");
const linux = std.os.linux;
const dxg = @import("dxg");
const gpu = @import("gpu");
const gfxapi = @import("gfxapi");
const engine = gfxapi.engine;
const raster = gfxapi.raster;
const kir = gpu.kir;

fn out(comptime fmt: []const u8, args: anytype) void {
    var b: [1024]u8 = undefined;
    const s = std.fmt.bufPrint(&b, fmt, args) catch return;
    _ = linux.write(1, s.ptr, s.len);
}

fn mapMemory(bytes: usize) []align(4096) u8 {
    const m: isize = @bitCast(linux.mmap(null, bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0));
    if (m < 0) {
        out("mrtfault: no memory ({d} bytes)\n", .{bytes});
        linux.exit(2);
    }
    const p: [*]align(4096) u8 = @ptrFromInt(@as(usize, @intCast(m)));
    return p[0..bytes];
}

fn envNum(environ: []const ?[*:0]const u8, name: []const u8, default: u32) u32 {
    for (environ) |e| {
        const s = std.mem.span(e orelse continue);
        if (s.len > name.len and std.mem.startsWith(u8, s, name) and s[name.len] == '=') return std.fmt.parseInt(u32, s[name.len + 1 ..], 10) catch default;
    }
    return default;
}

var g: dxg.Gpu = .{};
var ch: dxg.Channel = .{};
var sys: dxg.DxgDevice = undefined;
var vram: dxg.VramDevice = undefined;
var adapter: gpu.nvidia_device.Adapter = .{};
var eng: engine.Engine = undefined;
var work: [gpu.nvidia_device.kir_sm120.WORK_BYTES]u8 align(64) = undefined;
var cpu_work: [16 << 20]u8 align(64) = undefined;
var cpu_kernels: [1 << 16]kir.Inst = undefined;
var slabs: [16]engine.Slab = undefined;
var emu_work: @import("nvidia").sm120_emu.Work = undefined;
var emu_dev: gpu.nvidia_device.Emu = undefined;

/// Which outputs the fragment code writes (bit i: output i; MF_WRITES);
/// MF_3D=1 writes them all.
var writes: u8 = 0b1_1011;
/// Varyings (MF_VARY words: each the position's x times its number, all
/// summed into output 0's blue), as a large program's are.
var nvary: u8 = 0;

const Prog = struct {
    fn vertex(_: ?*const anyopaque, k: *kir.Kernel, io: *raster.VertexIO) void {
        for (0..4) |c| io.position[c] = k.mov(.f32, kir.r(io.attr[0][c]));
        const x = k.mov(.f32, kir.r(io.attr[0][0]));
        for (0..nvary) |w| io.varying[w] = k.op2(.fmul, .f32, kir.r(x), kir.f(@floatFromInt(w + 1)));
    }
    /// output i: (0.1 i + x / 2048, y / 1024, 0.5, 1); target 3's past 0..1
    /// (x / 64), as a float target keeps it
    fn fragment(_: ?*const anyopaque, k: *kir.Kernel, io: *raster.FragmentIO) void {
        const x = k.op2(.fmul, .f32, kir.r(io.frag_coord[0]), kir.f(1.0 / 2048.0));
        const y = k.op2(.fmul, .f32, kir.r(io.frag_coord[1]), kir.f(1.0 / 1024.0));
        for (0..raster.MAX_TARGETS) |t| {
            if ((writes >> @intCast(t)) & 1 == 0) continue;
            const r0 = if (t == 3) k.op2(.fmul, .f32, kir.r(io.frag_coord[0]), kir.f(1.0 / 64.0)) else k.op2(.fadd, .f32, kir.r(x), kir.f(0.1 * @as(f32, @floatFromInt(t))));
            var blue = k.mov(.f32, kir.f(0.5));
            if (t == 0) for (0..nvary) |w| {
                blue = k.op2(.fadd, .f32, kir.r(blue), kir.r(k.op2(.fmul, .f32, kir.r(io.varying[w]), kir.f(1.0 / 4096.0))));
            };
            const c: [4]kir.V = .{ r0, y, blue, k.mov(.f32, kir.f(1)) };
            if (t == 0) io.color = c else io.colors[t] = c;
        }
    }
};

var pipe: raster.Pipeline = undefined;

/// MF_ALU=1: the tile kernel's bin address, alone: a group per tile of a
/// GX x GY grid, thread 0 writing ((gy >> s) * bx + (gx >> s)) * cap1 +
/// base, times 4 (its bin's first byte), read back against the CPU's.
const Alu = struct {
    fn build(_: ?*const anyopaque, k: *kir.Kernel) bool {
        _ = k.binding();
        _ = k.binding();
        const p = struct {
            fn w(kk: *kir.Kernel, i: u32) kir.V {
                var m = kir.global(0, 32);
                m.imm = @intCast(i * 4);
                return kk.load(.u32, m, kir.u(0));
            }
        }.w;
        const bx = p(k, 0);
        const cap1 = p(k, 1);
        const base = p(k, 2);
        const sh = p(k, 3);
        const gx = k.gid(0);
        const gy = k.gid(1);
        const bin = k.op3(.imad, .u32, kir.r(k.op2(.shr, .u32, kir.r(gy), kir.r(sh))), kir.r(bx), kir.r(k.op2(.shr, .u32, kir.r(gx), kir.r(sh))));
        const bbase = k.op2(.shl, .u32, kir.r(k.op3(.imad, .u32, kir.r(bin), kir.r(cap1), kir.r(base))), kir.u(2));
        const at = k.op2(.shl, .u32, kir.r(k.op3(.imad, .u32, kir.r(gy), kir.u(GX), kir.r(gx))), kir.u(2));
        k.ifp(kir.r(k.cmp(.u32, .eq, kir.r(k.tid(0)), kir.u(0))));
        k.store(.u32, kir.global(1, 32), kir.r(at), kir.r(bbase));
        k.endif();
        return true;
    }
    const GX = 240;
    const GY = 135;
};
var alu = engine.Compute{ .build = Alu.build, .group = .{ 64, 1, 1 }, .name = "mrt_alu" };

fn checkLists(d: *const raster.Draw) void {
    const bins = raster.binsOf(d, eng.bin_cap, eng.max_bins);
    if (!bins.on) return out("lists: not binned\n", .{});
    const ntri = d.records() * d.instances;
    const words = @as(usize, ntri) * d.pipe.sstride + bins.words();
    const bytes = words * 4;
    const end = eng.scratch_at;
    if (end < bytes) return out("lists: the ring wrapped\n", .{});
    const w: []align(1) const u32 = std.mem.bytesAsSlice(u32, eng.scratch_ring.cpu[end - bytes .. end]);
    var bad: u32 = 0;
    var listed: u32 = 0;
    for (0..bins.y) |by| for (0..bins.x) |bx| {
        const b = by * bins.x + bx;
        const at = bins.base + b * (bins.cap + 1);
        const cnt = w[at];
        if (cnt > bins.cap) continue;
        listed += 1;
        var prev: i64 = -1;
        for (0..cnt) |e| {
            const tj = w[at + 1 + e];
            if (tj >= ntri or @as(i64, tj) <= prev) {
                if (bad < 10) out("lists: bin {d},{d} (of {d}x{d}) count {d}: entry {d} is {d} (after {d})\n", .{ bx, by, bins.x, bins.y, cnt, e, tj, prev });
                bad += 1;
            }
            prev = tj;
        }
    };
    out("lists: {d} bins, {d} listed, {d} bad entries; cap {d}, base word {d}, shift {d}\n", .{ bins.x * bins.y, listed, bad, bins.cap, bins.base, bins.shift });
}

fn aluCheck() void {
    const GX = Alu.GX;
    const GY = Alu.GY;
    var outb = eng.newBuffer(GX * GY * 4) orelse return out("alu: no buffer\n", .{});
    const words = [4]u32{ 30, 201, 5800, 3 };
    if (!eng.dispatch(&alu, .{ GX, GY, 1 }, &.{&outb}, 0b1, &words)) return out("alu: dispatch refused ({s}), the engine on the GPU: {}\n", .{ if (eng.why_pipe) |e| @errorName(e) else "-", eng.onGpu() });
    eng.finish();
    if (eng.lost) return out("alu: THE GPU IS LOST\n", .{});
    var got: [GX * GY]u32 = undefined;
    eng.readBytes(&outb, 0, std.mem.sliceAsBytes(&got));
    var bad: u32 = 0;
    for (0..GY) |gy| for (0..GX) |gx| {
        const bin: u32 = @intCast((gy >> 3) * 30 + (gx >> 3));
        const want = (bin * 201 + 5800) * 4;
        const g_ = got[gy * GX + gx];
        if (g_ != want) {
            if (bad < 8) out("alu: group {d},{d}: got {d}, want {d}\n", .{ gx, gy, g_, want });
            bad += 1;
        }
    };
    out("alu: {d} of {d} groups wrong\n", .{ bad, GX * GY });
}

const MAX_TRIS = 20000;
var verts: [MAX_TRIS * 3][4]f32 = undefined;

pub fn main(init: std.process.Init) void {
    const argv = init.minimal.args.vector;
    const environ = init.minimal.environ.block.slice;
    const draws: u32 = if (argv.len > 1) std.fmt.parseInt(u32, std.mem.span(argv[1]), 10) catch 4 else 4;
    const ntris: u32 = @min(@max(envNum(environ, "MF_TRIS", 3000), 1), MAX_TRIS);
    const W = envNum(environ, "MF_W", 1920);
    const H = envNum(environ, "MF_H", 1080);
    const float3 = envNum(environ, "MF_FLOAT", 1) != 0;
    const ntargets: usize = @min(@max(envNum(environ, "MF_TARGETS", 5), 1), raster.MAX_TARGETS);
    const rows = envNum(environ, "MF_ROWS", 0) != 0;
    const allow3d = envNum(environ, "MF_3D", 0) != 0;
    const with_depth = envNum(environ, "MF_DEPTH", 1) != 0;
    if (allow3d) writes = 0xff;
    writes = @truncate(envNum(environ, "MF_WRITES", writes));
    nvary = @intCast(@min(envNum(environ, "MF_VARY", 0), raster.MAX_VARYINGS));
    pipe = raster.Pipeline.init(.{ .attrs = 1, .varyings = nvary, .vertex = Prog.vertex, .fragment = Prog.fragment });

    const ring = mapMemory(dxg.gpu.RING_BYTES);
    g.open(.{ .name = "zpm-mrtfault" }) catch |e| {
        out("open: {s}\n", .{@errorName(e)});
        linux.exit(1);
    };
    ch.open(&g, ring, .{ .name = "zpm-mrtfault" }) catch |e| {
        out("channel: {s}\n", .{@errorName(e)});
        linux.exit(1);
    };
    sys.init(&g, &ch, mapMemory(1536 << 20));
    vram.init(&g, &ch);
    const d = gpu.nvidia_device.over(&adapter, sys.device(), sys.device(), gpu.nvidia_device.withGraphics(gpu.nvidia_device.rtx5070(8 << 30)));
    adapter.gpu_only = vram.device();
    // (MF_SERIAL=1: each draw waits for the one before on the GPU)
    adapter.serial_draws = envNum(environ, "MF_SERIAL", 0) != 0;
    // (MF_BARRIER=1: every dispatch waits for the ones before it)
    adapter.barrier_all = envNum(environ, "MF_BARRIER", 0) != 0;
    // (MF_PADREGS=n: n registers more in each QMD than the kernel says)
    adapter.pad_regs = @intCast(@min(envNum(environ, "MF_PADREGS", 0), 64));
    // (MF_CPU=1: the engine on the CPU, KIR's interpreter, every access
    // bounds-checked: a trap names the binding and the offset)
    const on_cpu = envNum(environ, "MF_CPU", 0) != 0;
    // (MF_EMU=1: the emulated RTX, the same sm_120 code run with its
    // hazard and bounds checks)
    const on_emu = envNum(environ, "MF_EMU", 0) != 0;
    if (on_emu) {
        emu_dev.init(mapMemory(1024 << 20), mapMemory(1024 << 20), &emu_work);
        // (MF_REVERSE=1: a CTA's warps run last first between barriers)
        emu_work.reverse_warps = envNum(environ, "MF_REVERSE", 0) != 0;
        eng.init(.{ .dev = emu_dev.device(), .work = &work, .cpu_work = &cpu_work, .slabs = &slabs });
    } else if (on_cpu) {
        eng.init(.{ .pool = mapMemory(1024 << 20), .cpu_work = &cpu_work, .cpu_kernels = &cpu_kernels });
    } else eng.init(.{ .dev = d, .work = &work, .pool = mapMemory(64 << 20), .slabs = &slabs, .cpu_work = &cpu_work, .cpu_kernels = &cpu_kernels, .graphics = true, .vram_images = true });
    if (!on_cpu and !eng.onGpu()) {
        out("mrtfault: the engine is not on the GPU\n", .{});
        linux.exit(1);
    }
    eng.compute_only = !allow3d;
    // (MF_NOBIN=1: no bins, every tile walks every triangle; MF_NORING=1:
    // no scratch ring, each draw's records a buffer of their own)
    if (envNum(environ, "MF_NOBIN", 0) != 0) eng.binning = false;
    if (envNum(environ, "MF_NORING", 0) != 0) eng.scratch_len = 0;

    if (envNum(environ, "MF_ALU", 0) != 0) {
        aluCheck();
        out("MRTFAULT-OK\n", .{});
        return;
    }
    // the targets: RGBA8, RGBA32F at 3 (MF_FLOAT=1), block linear unless MF_ROWS
    var imgs: [raster.MAX_TARGETS]engine.Image = undefined;
    for (0..ntargets) |t| {
        const fmt: engine.Format = if (t == 3 and float3) .rgba32f else .rgba8;
        imgs[t] = (if (rows) eng.newImage(W, H, fmt) else eng.newBlockImage(W, H, fmt)) orelse {
            out("mrtfault: no target {d}\n", .{t});
            linux.exit(1);
        };
        eng.fill(&imgs[t], imgs[t].bounds(), 0, 0);
        out("target {d}: {s} {s} gpu 0x{x} bytes {d} stride {d} gobs {d}\n", .{ t, @tagName(fmt), if (imgs[t].layout.block) "block" else "rows", imgs[t].buf.gpu, imgs[t].buf.cpu.len, imgs[t].stride, imgs[t].layout.gobs_log2 });
    }
    var depth: ?engine.Image = if (with_depth) eng.newDepthImage(W, H) else null;
    if (depth) |*z| eng.fillDepth(z, z.bounds(), 1.0, 0, 0xff);

    // triangles across the target, each with its own depth
    var seed: u32 = 12345;
    for (0..ntris) |i| {
        for (0..3) |v| {
            seed = seed *% 1664525 +% 1013904223;
            const x = @as(f32, @floatFromInt((seed >> 8) & 0xffff)) / 32768.0 - 1;
            seed = seed *% 1664525 +% 1013904223;
            const y = @as(f32, @floatFromInt((seed >> 8) & 0xffff)) / 32768.0 - 1;
            const z = @as(f32, @floatFromInt(i % 97)) / 100.0;
            verts[i * 3 + v] = .{ x, y, z, 1 };
        }
    }
    var vb = eng.newBuffer(ntris * 3 * 16) orelse {
        out("mrtfault: no vertex buffer\n", .{});
        linux.exit(1);
    };
    eng.writeBytes(&vb, 0, std.mem.sliceAsBytes(verts[0 .. ntris * 3]));
    const col = [4]u32{ 0, 0, 0, 0 };
    // (the fills and the upload done first: a fault there is not the draw's)
    eng.finish();
    if (eng.lost) {
        out("before the draws (the fills, the upload): THE GPU IS LOST\n", .{});
        linux.exit(3);
    }

    var dr = raster.Draw{ .pipe = &pipe, .color = &imgs[0], .uniforms = &col };
    if (depth) |*z| {
        dr.depth = z;
        dr.depth_test = true;
        dr.depth_write = true;
        dr.depth_func = 0b011; // less or equal
    }
    for (1..ntargets) |t| dr.targets[t] = .{ .img = &imgs[t], .blend = false };
    // (MF_RW/MF_RH: the draw's rectangle and viewport, inside the targets:
    // Final Fantasy XIV's G-buffer pass drew 1904 x 1071 of 1920 x 1080)
    const RW = @min(envNum(environ, "MF_RW", W), W);
    const RH = @min(envNum(environ, "MF_RH", H), H);
    dr.rect = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(RW), .y1 = @intCast(RH) };
    dr.count = ntris * 3;
    dr.center = .{ @as(f32, @floatFromInt(RW)) / 2, @as(f32, @floatFromInt(RH)) / 2 };
    dr.half = .{ @as(f32, @floatFromInt(RW)) / 2, @as(f32, @floatFromInt(RH)) / 2 };
    dr.attrs[0] = .{ .buf = &vb, .stride = 16, .comps = 4 };

    out("mrtfault: {d} draws of {d} triangles, {d} targets{s}{s}{s}\n", .{ draws, ntris, ntargets, if (float3) ", target 3 RGBA32F" else "", if (rows) ", rows" else ", block linear", if (allow3d) ", the 3D engine allowed" else ", the compute raster" });
    for (0..draws) |n| {
        const gfx0 = eng.stats.graphics_draws;
        if (!eng.draw(&dr)) {
            const t = eng.trap;
            out("draw {d}: refused ({s}): trap {s} at {d}, binding {d} offset {d}, thread {d} of group {d},{d},{d}\n", .{ n, if (eng.why_pipe) |e| @errorName(e) else "-", @tagName(t.what), t.pc, t.binding, t.offset, t.thread, t.group[0], t.group[1], t.group[2] });
            linux.exit(1);
        }
        eng.finish();
        if (on_emu and emu_work.trap.what != .none) out("draw {d}: the emulator trapped: {any}\n", .{ n, emu_work.trap });
        if (eng.lost) {
            out("draw {d}: THE GPU IS LOST\n", .{n});
            if (g.fault()) |f| {
                out("  execution state {d}, page fault at 0x{x} (stage {d}, flags 0x{x}, code 0x{x})\n", .{ f.execution, f.va, f.stage, f.flags, f.code });
                // (the allocations nearest below the fault: the one it ran past)
                for (sys.blocks[0..sys.n]) |b| {
                    if (b.va > f.va or f.va - b.va > 64 << 20) continue;
                    out("  {s} 0x{x}..0x{x} ({d} bytes, at {d} in the memory): the fault {d} bytes past its start\n", .{ if (b.used) "allocation" else "FREE block", b.va, b.va + b.len, b.len, b.off, f.va - b.va });
                }
            }
            out("  scratch ring 0x{x}..0x{x}, vertex buffer 0x{x}..0x{x}, uniform ring 0x{x}..0x{x}\n", .{ eng.scratch_ring.gpu, eng.scratch_ring.gpu + eng.scratch_ring.cpu.len, vb.buf.gpu, vb.buf.gpu + vb.buf.cpu.len, eng.uni_ring.gpu, eng.uni_ring.gpu + eng.uni_ring.cpu.len });
            out("  scratch at {d}, records stride {d} words, vertex stride {d} words\n", .{ eng.scratch_at, pipe.sstride, pipe.vstride });
            linux.exit(3);
        }
        out("draw {d}: done ({s})\n", .{ n, if (eng.stats.graphics_draws != gfx0) "3D engine" else "compute raster" });
        // (MF_LISTS=1, the scratch ring on: this draw's bin lists, the last
        // the ring gave, checked: a count within the cap, every entry a
        // triangle, in order)
        if (envNum(environ, "MF_LISTS", 0) != 0 and eng.scratch_ring.cpu.len != 0) checkLists(&dr);
    }
    // a pixel of target 3 and of target 4 (written where a triangle covered
    // it: compared with what the fragment code makes there)
    if (ntargets > 4) {
        var p4: [4]u8 = undefined;
        var p3: [16]u8 = undefined;
        const px: u32 = W / 2;
        const py: u32 = H / 2;
        eng.read(&imgs[4], px, py, 1, 1, &p4, 4, .rgba8);
        eng.read(&imgs[3], px, py, 1, 1, &p3, 16, imgs[3].format);
        out("target 4 at ({d},{d}): {any}; target 3: {any}\n", .{ px, py, p4, p3 });
    }
    // (target 0's pixels hashed: the same hash on the GPU and the CPU, a
    // right picture)
    {
        var h = std.hash.Fnv1a_64.init();
        var row: [8192 * 4]u8 = undefined;
        const rb = @as(usize, W) * imgs[0].format.bytes();
        for (0..H) |y| {
            eng.read(&imgs[0], 0, @intCast(y), W, 1, row[0..rb], @intCast(rb), imgs[0].format);
            h.update(row[0..rb]);
        }
        out("target 0 hash {x}\n", .{h.final()});
    }
    out("MRTFAULT-OK\n", .{});
}
