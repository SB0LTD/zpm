//! Compute on the render engine, Gen8 to Gen12 Xe-LP: the batch that runs
//! kernels (PIPELINE_SELECT, STATE_BASE_ADDRESS, MEDIA_VFE_STATE,
//! MEDIA_CURBE_LOAD, MEDIA_INTERFACE_DESCRIPTOR_LOAD, GPGPU_WALKER) and the
//! state it points at (interface descriptors, constants, binding tables,
//! surfaces). What a kernel's bytes are is not this file's business.
//!
//! Sources: Intel's PRMs (DG1 Vol 2a and 2d, Broadwell Vol 7) and Mesa's
//! genxml, isl_surface_state.c, genX_cmd_compute.c, genX_pipeline.c,
//! intel_compute_slm.c (24.3.4, MIT) for the fields and the order.
//!
//! One command writer and one state buffer a batch, both the caller's.

const std = @import("std");
const cmd = @import("cmd.sig");
const Gen = @import("eu.sig").Gen;
const pc = cmd.pc;

pub const Error = error{NoSpaceLeft};

/// A device.Info.gen as an instruction set.
pub fn genOf(gen: u8) ?Gen {
    return switch (gen) {
        80 => .gen8,
        90, 95 => .gen9,
        110 => .gen11,
        120 => .gen12,
        else => null,
    };
}

/// The most bytes one binding reaches: the surface's size field, and on
/// Gen8 what raw buffers are held to.
pub fn maxSurface(gen: Gen) u64 {
    return if (gen == .gen8) 1 << 30 else 1 << 32;
}

pub const Surface = struct { va: u64, bytes: u64 };

/// What one dispatch runs.
pub const Launch = struct {
    /// from the instruction base, on 64 bytes
    start: u64,
    simd: u8,
    /// threads of a group, and the channels of its last one
    threads: u32,
    last_mask: u32,
    barrier: bool = false,
    shared_bytes: u32 = 0,
    /// registers of constants: every thread's, then each thread's own
    cross_regs: u32 = 0,
    own_regs: u32 = 0,
    groups: [3]u32,
};

/// Memory the GPU reads its state from, handed out in order.
pub const State = struct {
    cpu: []u8,
    va: u64,
    /// The first bytes are the binding tables', which a descriptor names in
    /// 16 bits; the rest follows.
    tables: u32 = 0,
    used: u32 = TABLES,

    pub const TABLES = 64 * 1024;

    pub fn reset(s: *State) void {
        s.tables = 0;
        s.used = TABLES;
    }
    /// `bytes` on a 64-byte boundary: the offset.
    pub fn take(s: *State, bytes: u32) Error!u32 {
        const at = std.mem.alignForward(u32, s.used, 64);
        if (at > s.cpu.len or bytes > s.cpu.len - at) return error.NoSpaceLeft;
        s.used = at + bytes;
        return at;
    }
    fn table(s: *State, entries: u32) Error!u32 {
        const at = std.mem.alignForward(u32, s.tables, 32);
        if (at + entries * 4 > TABLES) return error.NoSpaceLeft;
        s.tables = at + entries * 4;
        return at;
    }
    pub fn words(s: *State, at: u32, n: u32) []u32 {
        const p: [*]u32 = @ptrCast(@alignCast(s.cpu.ptr + at));
        return p[0..n];
    }
};

const GFX: u32 = 3 << 29;
const MEDIA_VFE_STATE: u32 = GFX | (2 << 27) | (0 << 24) | (0 << 16) | 7;
const MEDIA_CURBE_LOAD: u32 = GFX | (2 << 27) | (0 << 24) | (1 << 16) | 2;
const MEDIA_INTERFACE_DESCRIPTOR_LOAD: u32 = GFX | (2 << 27) | (0 << 24) | (2 << 16) | 2;
const MEDIA_STATE_FLUSH: u32 = GFX | (2 << 27) | (0 << 24) | (4 << 16) | 0;
const GPGPU_WALKER: u32 = GFX | (2 << 27) | (1 << 24) | (5 << 16) | 13;
const STATE_BASE_ADDRESS: u32 = GFX | (0 << 27) | (1 << 24) | (1 << 16);
const PIPELINE_SELECT: u32 = GFX | (1 << 27) | (1 << 24) | (4 << 16);

const Pipeline = enum(u32) { render = 0, gpgpu = 2 };

fn select(w: *cmd.Writer, gen: Gen, p: Pipeline) void {
    // (from Gen9 on the bits written are named in a mask)
    const mask: u32 = switch (gen) {
        .gen8 => 0,
        .gen9, .gen11 => 3 << 8,
        .gen12 => (0x13 << 8) | (1 << 4),
    };
    w.put(&.{PIPELINE_SELECT | mask | @backingInt(p)});
}

/// Waits for what runs and writes its results out of the data port.
fn stall(w: *cmd.Writer, gen: Gen, more: u32) void {
    w.pipeControl(if (gen == .gen12) cmd.HDC_PIPELINE_FLUSH else 0, pc.CS_STALL | pc.DC_FLUSH | more, 0);
}

pub const Setup = struct {
    gen: Gen,
    /// the MOCS field's value for ordinary cached memory
    mocs: u8,
    max_threads: u32,
    /// code: the instruction base (4 GB from there)
    code: u64,
    /// the state buffer's address: the dynamic and surface bases
    state: u64,
    /// registers of constants the largest dispatch of the batch loads
    curbe_regs: u32,
};

/// The batch's beginning: the compute pipeline and where its state lies.
pub fn begin(w: *cmd.Writer, s: Setup) void {
    const gen = s.gen;
    // the pipeline switches only when nothing is in it and nothing cached
    stall(w, gen, pc.RENDER_TARGET_FLUSH | pc.DEPTH_CACHE_FLUSH);
    w.pipeControl(0, pc.CS_STALL | pc.DC_FLUSH | pc.TEXTURE_CACHE_INVALIDATE | pc.CONST_CACHE_INVALIDATE |
        pc.STATE_CACHE_INVALIDATE | pc.INSTRUCTION_CACHE_INVALIDATE, 0);
    // Wa_1607854226: base addresses do not take in compute mode on Gen12
    if (gen == .gen12) select(w, gen, .render) else select(w, gen, .gpgpu);
    const base = struct {
        fn of(va: u64, mocs: u8) [2]u32 {
            const x = va & 0xffff_ffff_ffff;
            return .{ @as(u32, @truncate(x)) | (@as(u32, mocs) << 4) | 1, @truncate(x >> 32) };
        }
    }.of;
    const zero = base(0, s.mocs);
    const state = base(s.state, s.mocs);
    const code = base(s.code, s.mocs);
    const whole: u32 = 0xffff_f001; // (4 GB, in pages, and "write this")
    const words: u32 = switch (gen) {
        .gen8 => 16,
        .gen9 => 19,
        .gen11, .gen12 => 22,
    };
    w.put(&.{ STATE_BASE_ADDRESS | (words - 2), zero[0], zero[1], @as(u32, s.mocs) << 16, state[0], state[1], state[0], state[1], zero[0], zero[1], code[0], code[1], whole, whole, whole, whole });
    // (the bindless heaps: none)
    if (words >= 19) w.put(&.{ zero[0], zero[1], 0 });
    if (words >= 22) w.put(&.{ zero[0], zero[1], 0 });
    w.pipeControl(0, pc.CS_STALL | pc.DC_FLUSH | pc.TEXTURE_CACHE_INVALIDATE | pc.CONST_CACHE_INVALIDATE | pc.STATE_CACHE_INVALIDATE, 0);
    if (gen == .gen12) {
        stall(w, gen, pc.RENDER_TARGET_FLUSH | pc.DEPTH_CACHE_FLUSH);
        select(w, gen, .gpgpu);
    }
    // (a stall before MEDIA_VFE_STATE: PRM)
    stall(w, gen, 0);
    const reset_timer: u32 = if (gen == .gen8 or gen == .gen9) 1 << 7 else 0;
    w.put(&.{
        MEDIA_VFE_STATE, 0, 0,
        ((s.max_threads - 1) << 16) | (2 << 8) | reset_timer, // (two URB entries ...
        0,
        (2 << 16) | std.mem.alignForward(u32, s.curbe_regs, 2), // ... of two registers)
        0,
        0,
        0,
    });
}

/// SharedLocalMemorySize's number.
pub fn slmField(gen: Gen, bytes: u32) u32 {
    if (bytes == 0) return 0;
    const size = std.math.ceilPowerOfTwoAssert(u32, @max(bytes, 4096));
    // Gen8: 4 KB units; after: 1 KB is 1, each next twice the last
    return if (gen == .gen8) size / 4096 else std.math.log2_int(u32, size) - 9;
}

/// One dispatch: its state, then the commands that load and walk it. The
/// constants' memory is the caller's to fill: `curbe` gets the offset.
/// Returns false when it does not fit the batch or the state buffer.
pub fn launch(w: *cmd.Writer, st: *State, gen: Gen, mocs: u8, l: *const Launch, surfaces: []const Surface, constants: *[]u8) Error!void {
    const n: u32 = @intCast(surfaces.len);
    const table = try st.table(@max(n, 1));
    const states = try st.take(@max(n, 1) * 64);
    for (surfaces, 0..) |s, i| {
        const at = states + 64 * @as(u32, @intCast(i));
        surfaceState(st.words(at, 16)[0..16], mocs, s);
        st.words(table, n)[i] = at;
    }
    const regs = l.cross_regs + l.own_regs * l.threads;
    const bytes = std.mem.alignForward(u32, regs * 32, 64);
    const curbe = try st.take(@max(bytes, 64));
    constants.* = st.cpu[curbe..][0 .. regs * 32];
    const desc = try st.take(64);
    const d = st.words(desc, 8);
    d[0] = @truncate(l.start);
    d[1] = @truncate(l.start >> 32);
    d[2] = if (gen == .gen12) 1 << 20 else 0; // (no preemption inside a thread)
    d[3] = 0;
    // (binding table entries are read ahead, up to 30)
    d[4] = table | @min(n, 30);
    d[5] = l.own_regs << 16;
    d[6] = l.threads | (slmField(gen, l.shared_bytes) << 16) | (@as(u32, @intFromBool(l.barrier)) << 21);
    d[7] = l.cross_regs;
    if (regs != 0) w.put(&.{ MEDIA_CURBE_LOAD, 0, bytes, curbe });
    w.put(&.{ MEDIA_INTERFACE_DESCRIPTOR_LOAD, 0, 32, desc });
    w.put(&.{
        GPGPU_WALKER,                                                 0,           0,           0,
        (@as(u32, if (l.simd == 16) 1 else 0) << 30) | (l.threads - 1), 0,           0,           l.groups[0],
        0,                                                            0,           l.groups[1], 0,
        l.groups[2],                                                  l.last_mask, 0xffff_ffff,
    });
    // (nothing of this dispatch is still read when the next is loaded)
    w.put(&.{ MEDIA_STATE_FLUSH, 0 });
    if (w.over) return error.NoSpaceLeft;
}

/// RENDER_SURFACE_STATE of a raw buffer.
fn surfaceState(d: *[16]u32, mocs: u8, s: Surface) void {
    @memset(d, 0);
    const n: u32 = @intCast(std.mem.alignForward(u64, @max(s.bytes, 4), 4) - 1);
    const BUFFER = 4;
    const RAW = 0x1ff;
    d[0] = (BUFFER << 29) | (RAW << 18) | (1 << 16) | (1 << 14);
    d[1] = @as(u32, mocs) << 24;
    d[2] = (((n >> 7) & 0x3fff) << 16) | (n & 0x7f);
    d[3] = (n >> 21) << 21; // (a pitch of one byte)
    d[7] = (4 << 25) | (5 << 22) | (6 << 19) | (7 << 16); // red, green, blue, alpha as they are
    d[8] = @truncate(s.va);
    d[9] = @truncate(s.va >> 32);
}

/// What was dispatched is done, and what comes after sees its writes.
pub fn barrier(w: *cmd.Writer, gen: Gen) void {
    stall(w, gen, 0);
}

/// Once everything before it is done, the GPU's clock into the 8 bytes at
/// `va`.
pub fn timestamp(w: *cmd.Writer, gen: Gen, va: u64) void {
    stall(w, gen, 0);
    w.put(&.{ cmd.PIPE_CONTROL, pc.CS_STALL | pc.DC_FLUSH | (3 << 14), @truncate(va), @truncate(va >> 32), 0, 0 });
}
/// The same for the number `x`.
pub fn store(w: *cmd.Writer, gen: Gen, va: u64, x: u64) void {
    stall(w, gen, 0);
    w.put(&.{ cmd.PIPE_CONTROL, pc.CS_STALL | pc.DC_FLUSH | pc.QW_WRITE, @truncate(va), @truncate(va >> 32), @truncate(x), @truncate(x >> 32) });
}

pub fn end(w: *cmd.Writer) void {
    w.put(&.{cmd.MI_BATCH_BUFFER_END});
    if (w.n & 1 != 0) w.put(&.{cmd.MI_NOOP});
}

/// The most words a batch takes: its frame, and a dispatch (with a barrier
/// and a clock before it).
pub const FRAME_WORDS = 128;
pub const LAUNCH_WORDS = 64;

/// The bytes of state a dispatch takes at most.
pub fn stateBytes(surfaces: u32, regs: u32) u32 {
    return (@max(surfaces, 1) * 64) + regs * 32 + 4 * 64;
}

test "gpgpu: shared memory's sizes" {
    // (genX_pipeline.c's table)
    const kb = 1024;
    for ([_][3]u32{ .{ 0, 0, 0 }, .{ 4 * kb, 1, 3 }, .{ 8 * kb, 2, 4 }, .{ 16 * kb, 4, 5 }, .{ 32 * kb, 8, 6 }, .{ 64 * kb, 16, 7 } }) |row| {
        try std.testing.expectEqual(row[1], slmField(.gen8, row[0]));
        for ([_]Gen{ .gen9, .gen11, .gen12 }) |g| try std.testing.expectEqual(row[2], slmField(g, row[0]));
    }
    try std.testing.expectEqual(@as(u32, 5), slmField(.gen12, 9000));
}
