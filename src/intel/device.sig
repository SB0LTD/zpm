//! What a program needs from an Intel GPU: buffers both sides see, batches
//! on the render engine, fences. Behind it: the kernel's /dev/galaxy-intel
//! (which `gpu.Gpu` drives) or, in tests, an emulator.
//!
//! The GPUs here share the processor's memory and its last level cache, so
//! a buffer is ordinary cached memory for both and nothing is ever copied
//! or flushed by hand.

const std = @import("std");

pub const Error = error{ OutOfMemory, SubmitFailed, Timeout, DeviceLost, BadStream };

pub const Buffer = struct {
    /// 48-bit GPU address (always below 1 << 47).
    va: u64 = 0,
    /// The same memory for the processor.
    cpu: []u8 = &.{},
    handle: u32 = 0,

    pub fn words(b: Buffer) []u32 {
        const p: [*]u32 = @ptrCast(@alignCast(b.cpu.ptr));
        return p[0 .. b.cpu.len / 4];
    }
};

/// Fences count up; fence 0 is always done.
pub const Fence = u64;

/// The GPU as a program sees it: 64 bytes, also what /dev/galaxy-intel's
/// G_DEVICE answers.
pub const Info = extern struct {
    size: u32 = 64,
    pci_id: u16 = 0,
    stepping: u8 = 0,
    /// 80 Gen8, 90 Gen9, 95 Gen9.5, 110 Gen11, 120 Gen12 (Xe-LP).
    gen: u8 = 0,
    /// Enabled, by the fuses. Gen12: dual subslices, 16 EUs each.
    slices: u8 = 0,
    subslices: u8 = 0,
    eus: u16 = 0,
    threads_per_eu: u8 = 0,
    /// Shared local memory is a part of L3 (Gen8, Gen9).
    slm_in_l3: u8 = 0,
    pad: u16 = 0,
    timestamp_hz: u64 = 0,
    max_threads: u32 = 0,
    /// Threads of one GPGPU group: one (dual) subslice's, at most 64.
    max_group_threads: u32 = 0,
    l3_bytes: u32 = 0,
    slm_bytes: u32 = 0,
    /// Memory object control values for state and surfaces (index << 1).
    mocs_wb: u8 = 0,
    mocs_uc: u8 = 0,
    pad2: [2]u8 = .{ 0, 0 },
    platform: [16]u8 = @splat(0),

    pub fn name(i: *const Info) []const u8 {
        return std.mem.sliceTo(&i.platform, 0);
    }
};

comptime {
    std.debug.assert(@sizeOf(Info) == 64);
    std.debug.assert(@offsetOf(Info, "timestamp_hz") == 16);
}

pub const Device = struct {
    ctx: *anyopaque,
    vtable: *const VTable,
    info: *const Info,

    pub const VTable = struct {
        /// 4 KiB pages, zeroed.
        alloc: *const fn (ctx: *anyopaque, size: usize) ?Buffer,
        /// The caller's own pages, not a copy. `cpu.ptr` is page aligned.
        import: *const fn (ctx: *anyopaque, cpu: []u8, writable: bool) ?Buffer,
        free: *const fn (ctx: *anyopaque, b: Buffer) void,
        submit: *const fn (ctx: *anyopaque, batch: Buffer, offset: u32, dwords: u32) Error!Fence,
        wait: *const fn (ctx: *anyopaque, f: Fence, timeout_us: u64) Error!void,
    };

    pub fn alloc(d: Device, size: usize) Error!Buffer {
        return d.vtable.alloc(d.ctx, size) orelse error.OutOfMemory;
    }
    pub fn import(d: Device, cpu: []u8, writable: bool) Error!Buffer {
        return d.vtable.import(d.ctx, cpu, writable) orelse error.OutOfMemory;
    }
    pub fn free(d: Device, b: Buffer) void {
        d.vtable.free(d.ctx, b);
    }
    /// Runs `dwords` words of `batch` from byte `offset`; they end with
    /// MI_BATCH_BUFFER_END. Everything the GPU wrote is in memory once the
    /// fence is done.
    pub fn submit(d: Device, batch: Buffer, offset: u32, dwords: u32) Error!Fence {
        return d.vtable.submit(d.ctx, batch, offset, dwords);
    }
    pub fn wait(d: Device, f: Fence, timeout_us: u64) Error!void {
        return d.vtable.wait(d.ctx, f, timeout_us);
    }
    pub fn run(d: Device, batch: Buffer, dwords: u32, timeout_us: u64) Error!void {
        return d.wait(try d.submit(batch, 0, dwords), timeout_us);
    }
    // (other GPUs need these around shared memory; here the caches do it)
    pub fn toDevice(_: Device, _: Buffer) void {}
    pub fn fromDevice(_: Device, _: Buffer) void {}
};
