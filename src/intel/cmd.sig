//! Command words for the render and copy engines, Gen8 to Gen12.
//!
//! Sources: Intel's PRMs, "Command Reference: Instructions" (Tiger Lake
//! Vol 2a: MI_*, PIPE_CONTROL, XY_FAST_COPY_BLT, XY_SRC_COPY_BLT) and
//! i915's intel_gpu_commands.h and gen8_engine_cs.c (Linux v6.12, MIT) for
//! the order the flushes must come in.

const std = @import("std");
const regs = @import("regs.sig");

pub const MI_NOOP: u32 = 0;
pub const MI_ARB_CHECK: u32 = 0x05 << 23;
pub const MI_ARB_ON_OFF: u32 = 0x08 << 23;
pub const MI_BATCH_BUFFER_END: u32 = 0x0a << 23;
pub const MI_SEMAPHORE_WAIT: u32 = 0x1c << 23;
pub const MI_LOAD_REGISTER_IMM: u32 = 0x22 << 23;
pub const MI_FLUSH_DW: u32 = 0x26 << 23;
pub const MI_BATCH_BUFFER_START: u32 = 0x31 << 23;
pub const PIPE_CONTROL: u32 = 0x7a00_0004;

/// PIPE_CONTROL's second word.
pub const pc = struct {
    pub const DEPTH_CACHE_FLUSH: u32 = 1 << 0;
    pub const STATE_CACHE_INVALIDATE: u32 = 1 << 2;
    pub const CONST_CACHE_INVALIDATE: u32 = 1 << 3;
    pub const VF_CACHE_INVALIDATE: u32 = 1 << 4;
    pub const DC_FLUSH: u32 = 1 << 5;
    pub const FLUSH_ENABLE: u32 = 1 << 7;
    pub const TEXTURE_CACHE_INVALIDATE: u32 = 1 << 10;
    pub const INSTRUCTION_CACHE_INVALIDATE: u32 = 1 << 11;
    pub const RENDER_TARGET_FLUSH: u32 = 1 << 12;
    pub const DEPTH_STALL: u32 = 1 << 13;
    pub const QW_WRITE: u32 = 1 << 14;
    pub const TLB_INVALIDATE: u32 = 1 << 18;
    pub const CS_STALL: u32 = 1 << 20;
    pub const STORE_DATA_INDEX: u32 = 1 << 21;
    pub const GLOBAL_GTT: u32 = 1 << 24;
    pub const FLUSH_L3: u32 = 1 << 27;
    pub const TILE_CACHE_FLUSH: u32 = 1 << 28; // Gen11+
    pub const COMMAND_CACHE_INVALIDATE: u32 = 1 << 29; // Gen11+
};
/// PIPE_CONTROL's first word, Gen12.
pub const HDC_PIPELINE_FLUSH: u32 = 1 << 9;

const FLUSH_TLB_INVALIDATE: u32 = 1 << 18;
const FLUSH_CCS: u32 = 1 << 16;
const FLUSH_STORE_DW: u32 = 1 << 14;
const FLUSH_STORE_INDEX: u32 = 1 << 21;
const FLUSH_USE_GGTT: u32 = 1 << 2; // (in the address)

/// Where a flush that must write something writes: a word of the context's
/// own status page the hardware does not use.
pub const SCRATCH_OFFSET = 0x34 * 4;

/// Words into a fixed place; `over` once they did not fit.
pub const Writer = struct {
    buf: []u32,
    n: usize = 0,
    over: bool = false,

    pub fn put(w: *Writer, words: []const u32) void {
        if (words.len > w.buf.len - w.n) {
            w.over = true;
            return;
        }
        @memcpy(w.buf[w.n..][0..words.len], words);
        w.n += words.len;
    }
    pub fn pipeControl(w: *Writer, first: u32, flags: u32, address: u32) void {
        w.put(&.{ PIPE_CONTROL | first, flags, address, 0, 0, 0 });
    }
    pub fn registers(w: *Writer, pairs: []const [2]u32) void {
        if (pairs.len == 0) return;
        w.put(&.{MI_LOAD_REGISTER_IMM | @as(u32, @intCast(2 * pairs.len - 1))});
        for (pairs) |p| w.put(&p);
        w.put(&.{MI_NOOP}); // (an even number of words)
    }
    pub fn used(w: *const Writer) []const u32 {
        return w.buf[0..w.n];
    }
};

/// Everything a request needs fresh: caches and the page table's cache.
pub fn invalidate(w: *Writer, ver: u8, render: bool) void {
    if (!render) {
        if (ver >= 12) w.put(&.{preparser(false)});
        const ccs = if (ver >= 12) FLUSH_CCS else 0;
        w.put(&.{ MI_FLUSH_DW | 2 | FLUSH_STORE_INDEX | FLUSH_STORE_DW | FLUSH_TLB_INVALIDATE | ccs, SCRATCH_OFFSET, 0, 0 });
        if (ver >= 12) {
            auxInvalidate(w, 0x4248);
            w.put(&.{preparser(true)});
        }
        return;
    }
    if (ver >= 12) {
        // The aux table's invalidate needs memory traffic to stop first.
        w.pipeControl(HDC_PIPELINE_FLUSH, pc.TILE_CACHE_FLUSH | pc.RENDER_TARGET_FLUSH | pc.DEPTH_CACHE_FLUSH |
            pc.DEPTH_STALL | pc.DC_FLUSH | pc.FLUSH_ENABLE | pc.STORE_DATA_INDEX | pc.QW_WRITE | pc.CS_STALL, SCRATCH_OFFSET);
        w.put(&.{preparser(false)});
    }
    // (Gen9: an empty one before the vertex cache is invalidated)
    if (ver == 9) w.pipeControl(0, 0, 0);
    w.pipeControl(0, pc.CS_STALL | pc.TLB_INVALIDATE | pc.INSTRUCTION_CACHE_INVALIDATE | pc.TEXTURE_CACHE_INVALIDATE |
        pc.VF_CACHE_INVALIDATE | pc.CONST_CACHE_INVALIDATE | pc.STATE_CACHE_INVALIDATE | pc.QW_WRITE | pc.STORE_DATA_INDEX |
        (if (ver >= 11) pc.COMMAND_CACHE_INVALIDATE else 0), SCRATCH_OFFSET);
    if (ver >= 12) {
        auxInvalidate(w, 0x4208);
        w.put(&.{preparser(true)});
    }
}

/// Gen12's command streamer reads ahead; off while what it reads changes.
fn preparser(on: bool) u32 {
    return MI_ARB_CHECK | (1 << 8) | @as(u32, @intFromBool(!on));
}

/// The compression table's cache: ask, and wait until the bit falls.
fn auxInvalidate(w: *Writer, reg: u32) void {
    w.put(&.{ MI_LOAD_REGISTER_IMM | (1 << 17) | 1, reg, 1 });
    w.put(&.{ MI_SEMAPHORE_WAIT | 3 | (1 << 16) | (1 << 15) | (4 << 12), 0, reg, 0, 0 });
}

/// A batch of the caller's, in the context's own page tables, unprivileged,
/// not to be switched out inside (WaDisableCtxRestoreArbitration:bdw; one
/// context runs at a time here, so on the later ones too).
pub fn batchStart(w: *Writer, va: u64) void {
    w.put(&.{ MI_ARB_ON_OFF, MI_BATCH_BUFFER_START | 1 | (1 << 8), @truncate(va), @truncate(va >> 32) });
}

/// Flushes everything written and then stores `value` at GGTT `address`.
pub fn fence(w: *Writer, ver: u8, render: bool, address: u32, value: u32) void {
    if (render) {
        var flags = pc.CS_STALL | pc.TLB_INVALIDATE | pc.RENDER_TARGET_FLUSH | pc.DEPTH_CACHE_FLUSH | pc.DC_FLUSH;
        if (ver >= 11) flags |= pc.TILE_CACHE_FLUSH;
        // (Wa_1409600907: a depth stall with the depth flush)
        if (ver >= 12) flags |= pc.FLUSH_ENABLE | pc.FLUSH_L3 | pc.DEPTH_STALL;
        w.pipeControl(if (ver >= 12) HDC_PIPELINE_FLUSH else 0, flags, 0);
        w.put(&.{ PIPE_CONTROL, pc.FLUSH_ENABLE | pc.CS_STALL | pc.QW_WRITE | pc.GLOBAL_GTT, address, 0, value, 0 });
    } else {
        // (Gen12: a flush that waits, before the one that writes)
        if (ver >= 12) w.put(&.{ MI_FLUSH_DW | 2, 0, 0, 0 });
        w.put(&.{ MI_FLUSH_DW | 2 | FLUSH_STORE_DW, address | FLUSH_USE_GGTT, 0, value });
    }
    w.put(&.{ MI_ARB_ON_OFF | 1, MI_NOOP });
}

pub const Rect = struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// A 32-bit surface in rows (not tiled). `pitch` in bytes, `va` on 64.
pub const Surface = struct { va: u64, pitch: u32 };

pub const COPY_WORDS = 10;

/// Coordinates and pitches are 16-bit and signed; the fast copy wants rows
/// on 16 bytes.
pub fn copyFits(src: Surface, dst: Surface, r: Rect) bool {
    return src.pitch <= 0x7fff and dst.pitch <= 0x7fff and r.x1 <= 0x7fff and r.y1 <= 0x7fff and
        r.x0 < r.x1 and r.y0 < r.y1 and (src.va | dst.va) % 64 == 0 and (src.pitch | dst.pitch) % 16 == 0;
}

/// Copies the same rectangle from one surface to the other.
/// Gen9 and later have a fast copy; it starts on 16 bytes, so the first
/// column goes down to four pixels (the caller's two surfaces are the same
/// there). Wa_1209644611: Ice Lake's is wrong for some small heights.
pub fn copy(w: *Writer, ver: u8, src: Surface, dst: Surface, r: Rect) void {
    const rows = r.y1 - r.y0;
    const fast = ver >= 9 and !(ver == 11 and rows % 4 == 3 and rows <= 8);
    const x0 = if (fast) r.x0 & ~@as(u32, 3) else r.x0;
    const head: u32 = if (fast)
        (2 << 29) | (0x42 << 22)
    else
        (2 << 29) | (0x53 << 22) | (3 << 20); // (write alpha and colour)
    const op: u32 = (3 << 24) | @as(u32, if (fast) 0 else 0xcc << 16); // (32 bits a pixel; copy the source)
    w.put(&.{
        head | (COPY_WORDS - 2),
        op | dst.pitch,
        (r.y0 << 16) | x0,
        (r.y1 << 16) | r.x1,
        @truncate(dst.va),
        @truncate(dst.va >> 32),
        (r.y0 << 16) | x0,
        src.pitch,
        @truncate(src.va),
        @truncate(src.va >> 32),
    });
}

comptime {
    std.debug.assert(PIPE_CONTROL == (3 << 29) | (3 << 27) | (2 << 24) | 4);
    _ = regs;
}
