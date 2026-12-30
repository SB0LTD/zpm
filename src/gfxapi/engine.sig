//! @zpm/gfxapi engine — the pixel work under the GL and EGL layers: images
//! in GPU memory, filled and copied by KIR kernels through any gpu.Device
//! (the Adreno through ir3, the RTX through sm_120, EmuDevice through the
//! interpreter), batched, with the same work done on the CPU when there is
//! no GPU, it is lost, or an image has no GPU address.
//!
//! - **Batched.** Fills and copies are recorded and run together, one
//!   Device.run (one submission, one fence) per batch: at a flush, a
//!   finish, a CPU access to an image the batch touches, or when the batch
//!   is full. The CPU goes on while the GPU works.
//! - **Waits only where needed.** Each image remembers the last batch that
//!   used it. A CPU read or write waits for that batch alone; an image no
//!   batch in flight uses is touched at once.
//! - **Cache upkeep.** Before the CPU reads what the GPU wrote: fromDevice
//!   of the rows read. Before the CPU writes: fromDevice of the rows it
//!   writes, when the GPU wrote the image (a partly written cache line
//!   would otherwise carry stale bytes back), then toDevice of them.
//! - **Frees after the GPU.** A buffer a batch in flight may still use is
//!   freed once that batch is done (`doomed`), never under the GPU.
//! - **The CPU fallback.** Each op has a CPU form with the same result, bit
//!   for bit. When a run fails, its batch is done again on the CPU and the
//!   engine stays on the CPU (`lost`, which GL reports as a reset).
//!
//! - **VRAM.** On a discrete GPU (an RTX) an image the GPU draws into or
//!   reads (a texture, a renderbuffer, a pbuffer; not a window's buffer,
//!   which the compositor reads) lives in VRAM: its `buf`'s GPU address is
//!   the VRAM copy's, its CPU view a shadow in system memory (`host`). The
//!   two hooks of the CPU's accesses move bytes between them on the GPU
//!   (gfx_words): fromDevice brings the whole image down once after the
//!   GPU wrote it (Track.shadow_old), toDevice only notes the bytes the CPU
//!   wrote (Track.dirty), which go up before the next GPU use of the image
//!   (vramIn). An image shared as an EGLImage goes back to system memory
//!   first. GALAXY_GL_CHECK keeps them all in system memory.
//! - **Shared memory.** An EGLImage and the GL textures made of it name one
//!   memory (`Shared`): what the GPU has pending on it is tracked once,
//!   for every name, and it is freed with the last of them.
//!
//! Images draws write are RGBA8, BGRA8, RG8 or R8 (4, 2, 1 bytes a
//! pixel); textures may be in other formats, which draws only read
//! (Format). Rectangles are in GL's
//! coordinates, y from the bottom; an image whose row 0 is its top (a
//! window's buffer) says so (`top_down`) and the engine flips rows.
//!
//! Allocation-free: the engine is the caller's, at a fixed address (its
//! dispatches point into it); images come from the device, or from `pool`,
//! caller memory handed out first fit.

const std = @import("std");
const builtin = @import("builtin");
const gpu = @import("gpu");
const raster = @import("raster.sig");
const texture = @import("texture.sig");
const blocklinear = @import("blocklinear.sig");
const report = @import("report.sig");
const kir = gpu.kir;
const r = kir.r;
const u = kir.u;

pub const Format = enum(u8) {
    /// bytes R, G, B, A: GL's RGBA8, DRM's ABGR8888
    rgba8,
    /// bytes B, G, R, A: GL's BGRA8_EXT, DRM's ARGB8888 and XRGB8888
    bgra8,
    /// depth in the low 24 bits, stencil in the top 8: GL's
    /// DEPTH24_STENCIL8 (and its depth-only and stencil-only formats)
    d24s8,
    // textures draws read (texture.sig), not draw into:
    /// one and two bytes (unorm): R8, RG8 (and LUMINANCE, ALPHA,
    /// LUMINANCE_ALPHA, swizzled)
    r8,
    rg8,
    /// f32 x 1, 2, 4 (the half floats too, widened)
    r32f,
    rg32f,
    rgba32f,
    /// i32 and u32 x 1, 2, 4 (the 8- and 16-bit integer formats too)
    r32i,
    rg32i,
    rgba32i,
    r32ui,
    rg32ui,
    rgba32ui,
    /// two bytes a channel (unorm16): an imported dma-buf's DRM R16 and
    /// GR1616 (video's 10- to 16-bit planes, P010's), sampled as GL's
    /// R16_EXT and RG16_EXT; never drawn into, copied or mipmapped (GL's
    /// own R16 and RG16 uploads are stored as floats: texfmt.sig)
    r16,
    rg16,

    /// A color format of four bytes a pixel (RGBA8, BGRA8).
    pub fn isColor(f: Format) bool {
        return f == .rgba8 or f == .bgra8;
    }

    /// A color format draws, clears and copies write: the four-byte ones,
    /// RG8 and R8 (their channels from byte 0, as RGBA8's).
    pub fn renderable(f: Format) bool {
        return f.isColor() or f == .r8 or f == .rg8;
    }

    /// A float format draws write through the GPU's 3D engine (Direct3D's
    /// float render targets: R32F, RG32F, RGBA32F, and the 16-bit and
    /// packed float ones stored so): the colour unclamped, blended in
    /// floats. The compute raster writes 8-bit pixels: its draws into
    /// them are not made (Engine.draw).
    pub fn floatTarget(f: Format) bool {
        return f == .r32f or f == .rg32f or f == .rgba32f;
    }

    /// A colour target of any draw: renderable, or a float target.
    pub fn targetable(f: Format) bool {
        return f.renderable() or f.floatTarget();
    }

    pub fn bytes(f: Format) u32 {
        return switch (f) {
            .r8 => 1,
            .rg8, .r16 => 2,
            .rg32f, .rg32i, .rg32ui => 8,
            .rgba32f, .rgba32i, .rgba32ui => 16,
            else => 4,
        };
    }

    pub fn channels(f: Format) u32 {
        return switch (f) {
            .r8, .r16, .r32f, .r32i, .r32ui, .d24s8 => 1,
            .rg8, .rg16, .rg32f, .rg32i, .rg32ui => 2,
            else => 4,
        };
    }

    /// (texture.sig's descriptor keeps it in three bits: unorm16's bit 2
    /// says two bytes a channel, its low two bits read as unorm8's)
    pub const Kind = enum(u3) { unorm8, float, int, uint, unorm16 };

    /// What a texel's channels are.
    pub fn kind(f: Format) Kind {
        return switch (f) {
            .r16, .rg16 => .unorm16,
            .r32f, .rg32f, .rgba32f => .float,
            .r32i, .rg32i, .rgba32i => .int,
            .r32ui, .rg32ui, .rgba32ui, .d24s8 => .uint,
            else => .unorm8,
        };
    }
};

/// A fill's texels of several words (a float target's clear:
/// Engine.fillWords): word i of each texel words[i], n words a texel; n 1:
/// the fill's value alone.
pub const Pattern = struct {
    words: [4]u32 = @splat(0),
    n: u32 = 1,

    /// Word `x` of a row's (x counted in words) as the pattern has it, or
    /// `value` for a fill of one word a texel.
    pub fn at(p: Pattern, x: u32, value: u32) u32 {
        return if (p.n > 1) p.words[x % p.n] else value;
    }
};

/// A rectangle in GL's coordinates (x, y from the bottom left), x0 <= x1.
pub const Rect = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,

    pub fn empty(a: Rect) bool {
        return a.x1 <= a.x0 or a.y1 <= a.y0;
    }
    pub fn meet(a: Rect, b: Rect) Rect {
        const x0 = @max(a.x0, b.x0);
        const y0 = @max(a.y0, b.y0);
        return .{ .x0 = x0, .y0 = y0, .x1 = @max(x0, @min(a.x1, b.x1)), .y1 = @max(y0, @min(a.y1, b.y1)) };
    }
    pub fn width(a: Rect) u32 {
        return a.x1 - a.x0;
    }
    pub fn height(a: Rect) u32 {
        return a.y1 - a.y0;
    }
};

/// Mipmap levels an image may hold (8192 pixels down to 1).
pub const MAX_LEVELS = 14;

pub const Image = struct {
    buf: gpu.Buffer = .{},
    width: u32 = 0,
    height: u32 = 0,
    /// bytes from one row to the next (a multiple of 4)
    stride: u32 = 0,
    format: Format = .rgba8,
    /// row 0 is the top (a window's buffer), not GL's bottom
    top_down: bool = false,
    /// the engine made it (freeImage gives it back); else the caller's
    /// (a window's dma-buf)
    own: bool = false,
    /// in the engine's pool (CPU memory: no GPU address)
    pooled: bool = false,
    /// what the GPU has pending on it (a shared image's is its Shared's)
    track: Track = .{},
    /// memory other images name too (an EGLImage's), if any
    share: ?*Shared = null,
    /// a color image without alpha (an XRGB surface's): read, and copied
    /// from, as opaque whatever its top byte holds
    no_alpha: bool = false,
    /// in VRAM (see the top): that buffer, and the shadow (`buf.cpu` is
    /// its CPU view; its GPU address what the copies use)
    vram: ?gpu.Buffer = null,
    host: gpu.Buffer = .{},
    /// mipmap levels held (newImageChain), each after the one before: level
    /// l is levelWidth(l) x levelHeight(l), rows levelStride(l) bytes
    /// apart, from byte level_at[l]; level 0 is the image itself
    levels: u8 = 1,
    level_at: [MAX_LEVELS]u32 = [_]u32{0} ** MAX_LEVELS,
    /// The bytes each level's rows (a block-compressed level's rows of
    /// blocks) are aligned to past level 0's own `stride`: 4, or 32 where
    /// the GPU's texture unit may read the levels (Engine.rowAlign: its
    /// headers take rows on 32 bytes; texture.sig's F_ROW32).
    row_align: u8 = 4,
    /// The texture unit's headers of this image (Engine.texHeads): each
    /// view's first header's index in the pool (0: none yet) and the layers
    /// it was made for (a header a level and layer), for the pool's
    /// generation `tex_gen` and the memory and shape `tex_key` names.
    tex_heads: [3]u32 = .{ 0, 0, 0 },
    tex_layers: [3]u32 = .{ 0, 0, 0 },
    tex_swz: [3]u32 = .{ 0, 0, 0 },
    tex_gen: u32 = 0,
    tex_key: u64 = 0,
    /// how its memory is laid out: pitch linear (the engine's own, and
    /// most imports), or block linear (a video decoder's picture imported
    /// with NVIDIA's modifier: `stride` its pitch in bytes, whole GOBs).
    /// A block-linear image is only sampled (texture.sig reads the GOBs
    /// in place): never drawn into, copied, read back or mipmapped.
    layout: blocklinear.Layout = .{},
    /// samples a pixel (multisampled: 2, 4, 8): a pixel's samples side by
    /// side in its row (sample s of pixel x at x * samples + s), so a row
    /// is width * samples pixels' bytes; `width` counts pixels
    samples: u8 = 1,
    /// A depth-stencil image (d24s8) in the RTX 3D engine's float form
    /// (Engine.newDepthImage with Config.depth_float): its depth 32-bit
    /// floats (ZF32: the window depth clamped to 0..1, its bits; +0 for
    /// -0), block linear in Turing2D's GOBs as `layout` says, and its
    /// stencil a byte plane of its own (S8) from byte `s8_at`: block
    /// linear in Blackwell's 8-bit GOBs, s8Pitch() bytes across, the
    /// depth's block height. The compute raster (raster.R_D_FLOAT,
    /// R_S_BYTE), fills, reads and the 3D engine (ZF32_X24S8 with
    /// STENCIL_IS_SEPARATE) all take it in place, so a depth buffer's
    /// draws need not move between layouts.
    depth_float: bool = false,
    s8_at: u32 = 0,
    /// A GL render target moved back to rows (Engine.toRows: an op that
    /// takes rows alone met it): never made block linear again, so no
    /// image goes back and forth between layouts.
    no_block: bool = false,
    /// The memory holds more than this image's one plane: a layered
    /// texture's other layers (an array's slices, a cube's faces, a
    /// volume's depth) after the first, drawn into as the first layer.
    /// Never moved between layouts: promote and toRows copy one plane,
    /// and the layers past it would be lost (their memory freed while
    /// views, samplers and copies still reach past the new one's end).
    layered: bool = false,
    /// Block-compressed (bc.Kind + 1: 1 BC1, 2 BC2, 3 BC3, 4 BC4, 5 BC4
    /// signed, 6 BC5, 7 BC5 signed; 0 none): the memory holds the 4x4
    /// blocks themselves, each level's rows of blocks one after another
    /// (levelStride: a row of blocks' bytes; levelRows), and the shaders
    /// that read it decode the texel they want (texture.sig). `format` is
    /// what a texel decodes to (RGBA8, R8, RG8, R32F, RG32F): its channels
    /// and kind. Never drawn into, copied, filled or mipmapped by the
    /// engine: its writer puts the blocks in place.
    bc: u3 = 0,

    /// A block-compressed image's bytes a block (8: BC1 and BC4; 16).
    pub fn bcBlockBytes(img: *const Image) u32 {
        return switch (img.bc) {
            1, 4, 5 => 8,
            else => 16,
        };
    }

    /// Rows of memory level `l` takes: its texel rows, or a block-compressed
    /// image's rows of blocks.
    pub fn levelRows(img: *const Image, l: u32) u32 {
        return if (img.bc != 0) (img.levelHeight(l) + 3) / 4 else img.levelHeight(l);
    }

    /// A float depth image's stencil plane: bytes across (whole 8-bit
    /// GOBs: nvidia gl3d.stencilPitch).
    pub fn s8Pitch(img: *const Image) u32 {
        return std.mem.alignForward(u32, img.width, 64);
    }

    /// A float depth image's stencil plane's layout.
    pub fn s8Layout(img: *const Image) blocklinear.Layout {
        return .{ .block = true, .swizzle = .blackwell8, .gobs_log2 = img.layout.gobs_log2 };
    }

    /// Whether the engine may draw into, copy, read back or mipmap it: a
    /// renderable format, laid out pitch linear.
    pub fn drawable(img: *const Image) bool {
        return img.format.renderable() and img.layout.linear() and img.bc == 0;
    }

    /// A colour target the GPU's draws write: rows, or block linear in
    /// its texels' GOBs (blockFits: Engine.newBlockImage's; the compute
    /// raster and the RTX's 3D engine both draw into it). GL's other paths
    /// (copies, blits, completeness) still take `drawable`, rows alone.
    pub fn gpuDrawable(img: *const Image) bool {
        if (!img.format.targetable()) return false;
        if (img.layout.linear()) return true;
        // (8- and 16-bit texels: the engine's own images alone, promoted;
        // an imported plane in those GOBs (a video picture's) is sampled)
        if (img.format.bytes() < 4 and (img.share != null or !img.own)) return false;
        return img.blockFits();
    }

    /// Block linear in the GOBs Blackwell's 3D engine draws its texels in
    /// (Engine.blockSwizzle): 32-bit in Turing2D's, 8-bit in Blackwell8's,
    /// 16-bit in Blackwell16's (the S8 stencil plane's, NVDEC's planes').
    pub fn blockFits(img: *const Image) bool {
        if (!img.layout.block) return false;
        return switch (img.format.bytes()) {
            4, 8, 16 => img.layout.swizzle == .turing2d,
            2 => img.layout.swizzle == .blackwell16,
            1 => img.layout.swizzle == .blackwell8,
            else => false,
        };
    }

    pub fn levelWidth(img: *const Image, l: u32) u32 {
        return @max(img.width >> @intCast(l), 1);
    }
    pub fn levelHeight(img: *const Image, l: u32) u32 {
        return @max(img.height >> @intCast(l), 1);
    }
    pub fn levelStride(img: *const Image, l: u32) u32 {
        const a: u32 = @max(img.row_align, 4);
        if (img.bc != 0) return std.mem.alignForward(u32, (img.levelWidth(l) + 3) / 4 * img.bcBlockBytes(), a);
        return if (l == 0) img.stride else std.mem.alignForward(u32, img.levelWidth(l) * img.format.bytes(), a);
    }

    pub fn bounds(img: *const Image) Rect {
        return .{ .x0 = 0, .y0 = 0, .x1 = img.width, .y1 = img.height };
    }
    /// The memory row of GL row y.
    pub fn rowOf(img: *const Image, y: u32) u32 {
        return if (img.top_down) img.height - 1 - y else y;
    }
    pub fn live(img: *const Image) bool {
        return img.width != 0 and img.buf.cpu.len != 0;
    }
    fn trk(img: *Image) *Track {
        return if (img.share) |s| &s.track else &img.track;
    }
    /// The GPU wrote it since the CPU last fetched it.
    pub fn gpuWrote(img: *const Image) bool {
        return if (img.share) |s| s.track.gpu_wrote else img.track.gpu_wrote;
    }
    /// The last batch that used it on the GPU (0: none).
    pub fn lastBatch(img: *const Image) u64 {
        return if (img.share) |s| s.track.last else img.track.last;
    }
    fn words(img: *const Image) []u32 {
        return img.buf.words();
    }
};

pub const Track = struct {
    /// the last batch that used it on the GPU (0: none)
    last: u64 = 0,
    /// the GPU wrote it since the CPU last fetched it
    gpu_wrote: bool = false,
    /// an image in VRAM: the GPU wrote VRAM since the shadow last had it
    shadow_old: bool = false,
    /// an image in VRAM: the shadow's bytes [dirty_lo, dirty_hi) the CPU
    /// wrote since VRAM last had them
    dirty_lo: usize = 0,
    dirty_hi: usize = 0,
};

/// The GPU writes `img` in the open batch.
fn gpuWrites(img: *Image) void {
    const t = img.trk();
    t.gpu_wrote = true;
    if (img.vram != null) t.shadow_old = true;
}

/// Memory several images name (an EGLImage, the GL textures and
/// renderbuffers made of it): one track, freed with the last name.
pub const Shared = struct {
    refs: u32 = 0,
    /// the whole buffer (an image may start inside it)
    buf: gpu.Buffer = .{},
    pooled: bool = false,
    track: Track = .{},
    external: ?struct {
        context: *anyopaque,
        release: *const fn (*anyopaque) void,
    } = null,
};

/// The first name of memory to be shared (`whole`, its pixels from byte
/// `off`: an imported dma-buf's plane), with `sh` holding it.
pub fn adopt(sh: *Shared, whole: gpu.Buffer, off: usize, width: u32, height: u32, stride: u32, format: Format) Image {
    sh.* = .{ .refs = 1, .buf = whole };
    var view = whole;
    if (view.gpu != 0) view.gpu += off;
    view.cpu = whole.cpu[off..];
    view.bytes = whole.bytes - off;
    return .{ .buf = view, .width = width, .height = height, .stride = stride, .format = format, .own = true, .share = sh };
}

/// Another name for a shared image's memory.
pub fn alias(img: *const Image) Image {
    std.debug.assert(img.share != null);
    img.share.?.refs += 1;
    return img.*;
}

/// A borrowed 2D slice of a texture. The owning texture retains the
/// allocation and the slice and owner track the same GPU access.
pub fn borrowSlice(img: *Image, share: *Shared, level: u32, layer: u32) Image {
    if (img.share == null) {
        share.* = .{ .refs = 1, .buf = img.buf, .pooled = img.pooled, .track = img.track };
        img.share = share;
    }
    const height = img.levelHeight(level);
    const stride = img.levelStride(level);
    const bytes = @as(usize, height) * stride;
    const off = img.level_at[level] + @as(usize, layer) * bytes;
    var buf = img.buf;
    if (buf.gpu != 0) buf.gpu += off;
    buf.cpu = buf.cpu[off..][0..bytes];
    buf.bytes = bytes;
    var view = wrap(buf, img.levelWidth(level), height, stride, img.format, img.top_down);
    view.share = img.share;
    view.pooled = img.pooled;
    view.no_alpha = img.no_alpha;
    return view;
}

/// An image over memory someone else has (a window's buffer): `buf` with
/// a CPU view, rows `stride` bytes apart.
pub fn wrap(buf: gpu.Buffer, width: u32, height: u32, stride: u32, format: Format, top_down: bool) Image {
    return .{ .buf = buf, .width = width, .height = height, .stride = stride, .format = format, .top_down = top_down };
}

// ── The pool: CPU memory for images when the GPU gives none ───────────────

pub const MAX_SPANS = 1024;
/// (128: a 3D engine's colour target starts on 128 bytes)
const POOL_ALIGN = 128;

/// The caller's bytes, handed out first fit (64-byte aligned) and taken
/// back in any order; the spans in use kept sorted.
pub const Pool = struct {
    mem: []u8 = &.{},
    spans: [MAX_SPANS][2]usize = undefined,
    n: usize = 0,

    pub fn init(mem: []u8) Pool {
        return .{ .mem = mem };
    }

    pub fn alloc(p: *Pool, bytes: usize) ?[]u8 {
        if (bytes == 0 or p.n == MAX_SPANS) return null;
        const base = @intFromPtr(p.mem.ptr);
        const size = std.mem.alignForward(usize, bytes, POOL_ALIGN);
        var at = std.mem.alignForward(usize, base, POOL_ALIGN) - base;
        var i: usize = 0;
        while (i <= p.n) : (i += 1) {
            const end = if (i < p.n) p.spans[i][0] else p.mem.len;
            if (at <= end and end - at >= size) {
                std.mem.copyBackwards([2]usize, p.spans[i + 1 .. p.n + 1], p.spans[i..p.n]);
                p.spans[i] = .{ at, size };
                p.n += 1;
                return p.mem[at..][0..bytes];
            }
            if (i < p.n) at = p.spans[i][0] + p.spans[i][1];
        }
        return null;
    }

    pub fn free(p: *Pool, s: []u8) void {
        if (s.len == 0) return;
        const at = @intFromPtr(s.ptr) -% @intFromPtr(p.mem.ptr);
        for (p.spans[0..p.n], 0..) |sp, i| {
            if (sp[0] != at) continue;
            std.mem.copyForwards([2]usize, p.spans[i .. p.n - 1], p.spans[i + 1 .. p.n]);
            p.n -= 1;
            return;
        }
    }

    pub fn owns(p: *const Pool, s: []const u8) bool {
        const a = @intFromPtr(s.ptr);
        const b = @intFromPtr(p.mem.ptr);
        return s.len != 0 and a >= b and a < b + p.mem.len;
    }
};

// ── The kernels ────────────────────────────────────────────────────────────

/// Threads per group (a row of pixels: one thread each).
pub const GROUP = 64;

const Prog = enum(u8) { fill, fill_masked, copy, bin, blit, mip, words };
const N_PROGS = @typeInfo(Prog).@"enum".field_names.len;
/// A program's code as the backend emits it (ir3, sm_120 or KIR's own).
pub const CODE_BYTES = 16 * 1024;
/// A dispatch's parameter words and bindings at most (a draw's vertex
/// kernel has the most).
const MAX_PARAMS = 176;
/// The texture unit's pools: headers (4 MiB: each texture's levels, a
/// view each), samplers (a pair each: nearest, linear; the handle's 12
/// bits), and the table finding a sampler pair by its words.
const TEX_HEADERS = 1 << 17;
const TEX_SAMPLERS = 1 << 12;
const TEX_FIND = 1 << 13;
/// The headers every pool starts with: 0 the null texture, 1 the zero
/// texture (an unbound or incomplete texture's: its descriptor says so,
/// and texture.sig reads (0, 0, 0, 1)), 2 its depth view (a comparison's).
const TEX_ZERO = 1;
const TEX_ZERO_Z = 2;
const TEX_FIRST = 3;
/// a kernel's bindings at most: the capture kernel's (its buffers,
/// uniforms, element array, attributes, textures)
const MAX_BIND = raster.MAX_CAPTURE_BUFFERS + 2 + raster.MAX_ATTRS + texture.MAX_TEX + raster.MAX_BUFFERS + raster.MAX_TARGETS;
/// KIR instructions a kernel built here may have (a pipeline's, a GLSL
/// shader inlined in it).
pub const MAX_KIR = 65536;
/// Bytes of a pipeline kernel's code as the backend emits it.
pub const PIPE_CODE = 1024 * 1024;

/// A pixel of 4, 2 or 1 bytes (`bpp`) at byte `off`: loaded (zero
/// extended), or stored (its low bytes).
fn pixelLoad(k: *kir.Kernel, b: u8, bpp: kir.V, off: kir.V) kir.V {
    const v = k.reg(.u32);
    k.ifp(r(k.cmp(.u32, .eq, r(bpp), u(4))));
    k.setAux(v, .ld, r(off), kir.no, kir.no, @bitCast(kir.global(b, 32)));
    k.els();
    k.ifp(r(k.cmp(.u32, .eq, r(bpp), u(2))));
    k.setAux(v, .ld, r(off), kir.no, kir.no, @bitCast(kir.global(b, 16)));
    k.els();
    k.setAux(v, .ld, r(off), kir.no, kir.no, @bitCast(kir.global(b, 8)));
    k.endif();
    k.endif();
    return v;
}

fn pixelStore(k: *kir.Kernel, b: u8, bpp: kir.V, off: kir.V, v: kir.V) void {
    k.ifp(r(k.cmp(.u32, .eq, r(bpp), u(4))));
    k.store(.u32, kir.global(b, 32), r(off), r(v));
    k.els();
    k.ifp(r(k.cmp(.u32, .eq, r(bpp), u(2))));
    k.store(.u32, kir.global(b, 16), r(off), r(v));
    k.els();
    k.store(.u32, kir.global(b, 8), r(off), r(v));
    k.endif();
    k.endif();
}

/// fill: rows y0.. (memory rows, one group row each), pixels x0..x0+w:
///   params 0 x0, 1 y0, 2 w, 3 stride (bytes), 4 value, 5 keep (for
///   fill_masked: the bits of each pixel kept, value has none of them:
///   pixel = (pixel & keep) | value), 6 bytes a pixel (4, 2, 1).
fn fillKernel(s: kir.Storage, masked: bool) kir.Kernel {
    var k = kir.Kernel.init(s, if (masked) "gfx_fill_masked" else "gfx_fill", .{ GROUP, 1, 1 });
    const img = k.binding();
    const x0 = k.param(.u32, 0);
    const y0 = k.param(.u32, 1);
    const w = k.param(.u32, 2);
    const stride = k.param(.u32, 3);
    const value = k.param(.u32, 4);
    const bpp = k.param(.u32, 6);
    const x = k.op3(.imad, .u32, r(k.gid(0)), u(GROUP), r(k.tid(0)));
    k.ifp(r(k.cmp(.u32, .lt, r(x), r(w))));
    const row = k.op2(.iadd, .u32, r(y0), r(k.gid(1)));
    const xb = k.op2(.imul, .u32, r(k.op2(.iadd, .u32, r(x0), r(x))), r(bpp));
    // (param 7: block linear, 1 + log2 of a block's GOBs, the swizzle from
    // bit 8 (raster.colourBlWord); 0 pitch linear. param 8: the plane's
    // first byte in the binding: a float depth image's S8 plane)
    const bl = k.param(.u32, 7);
    const gobs = k.op2(.isub, .u32, r(k.op2(.imax, .u32, r(k.op2(.@"and", .u32, r(bl), u(0xff))), u(1))), u(1));
    const swz = k.op2(.shr, .u32, r(bl), u(8));
    const at = k.sel(.u32, r(k.cmp(.u32, .ne, r(bl), u(0))), r(blocklinear.address(&k, r(stride), r(gobs), r(swz), r(xb), r(row))), r(k.op2(.iadd, .u32, r(k.op2(.imul, .u32, r(row), r(stride))), r(xb))));
    const off = k.op2(.iadd, .u32, r(at), r(k.param(.u32, 8)));
    // (params 9..13: a texel of several words (Pattern): its words less
    // one as a mask, then the words, word (x0 + x) & mask of them)
    const wi = k.op2(.@"and", .u32, r(k.op2(.iadd, .u32, r(x0), r(x))), r(k.param(.u32, 9)));
    var v = k.param(.u32, 10);
    for (1..4) |i| v = k.sel(.u32, r(k.cmp(.u32, .eq, r(wi), u(@intCast(i)))), r(k.param(.u32, @intCast(10 + i))), r(v));
    v = k.sel(.u32, r(k.cmp(.u32, .eq, r(k.param(.u32, 9)), u(0))), r(value), r(v));
    if (masked) {
        const keep = k.param(.u32, 5);
        const old = pixelLoad(&k, img, bpp, off);
        v = k.op2(.@"or", .u32, r(k.op2(.@"and", .u32, r(old), r(keep))), r(value));
    }
    pixelStore(&k, img, bpp, off, v);
    k.endif();
    return k;
}

/// copy: w pixels of each of h rows, row y of the rectangle from source
/// row sy0 + y * sstep (pixels sx0..) to destination row dy0 + y * dstep
/// (pixels dx0..); steps are +1 or -1 (a flip between the images' row
/// orders). Bytes 0 and 2 of each pixel swap where `keep` lacks them (R
/// and B between bgra8 and the others): pixel = (v & keep) |
/// (swapped(v) & ~keep); a destination of fewer bytes keeps the low ones
/// (R8 from RGBA8: red).
///   params 0 sx0, 1 sy0, 2 sstep (i32), 3 sstride (bytes), 4 dx0, 5 dy0,
///   6 dstep (i32), 7 dstride (bytes), 8 w, 9 keep, 10 ~keep, 11 bits set
///   in every pixel (an opaque alpha, from an image without one), 12 the
///   source's bytes a pixel, 13 the destination's.
/// Byte `xb` of memory row `row` of an image `stride` bytes a row, laid
/// out as layout word `blw` says (raster.colourBlWord: 0 rows, else block
/// linear with its block height): Turing2D's GOBs alone, the 32-bit
/// colour images' (GL's render targets made block linear: Engine.promote
/// and newBlockImage), in fewer instructions than blocklinear.address's
/// every swizzle (the blit kernel computes five). The ops that use it
/// take other block-linear images on the CPU (copyable).
fn layoutAt(k: *kir.Kernel, blw: kir.V, stride: kir.V, xb: kir.V, row: kir.V) kir.V {
    const linear = k.op3(.imad, .u32, r(row), r(stride), r(xb));
    const gobs = k.op2(.isub, .u32, r(k.op2(.imax, .u32, r(k.op2(.@"and", .u32, r(blw), u(0xff))), u(1))), u(1));
    // (the GOBs' swizzle from bit 8: Turing2D's, Blackwell8's, Blackwell16's)
    const swz = k.op2(.shr, .u32, r(blw), u(8));
    const at = blocklinear.address(k, r(stride), r(gobs), r(swz), r(xb), r(row));
    return k.sel(.u32, r(k.cmp(.u32, .ne, r(blw), u(0))), r(at), r(linear));
}

/// layoutAt for Turing2D's GOBs alone (the blit kernel's: its five
/// addresses in the three swizzles' code passed its code room on the
/// emulated devices; blit takes no other block-linear layout).
fn layoutAtTuring(k: *kir.Kernel, blw: kir.V, stride: kir.V, xb: kir.V, row: kir.V) kir.V {
    const linear = k.op3(.imad, .u32, r(row), r(stride), r(xb));
    const gobs = k.op2(.isub, .u32, r(k.op2(.imax, .u32, r(k.op2(.@"and", .u32, r(blw), u(0xff))), u(1))), u(1));
    const by = k.op2(.shr, .u32, r(row), r(k.op2(.iadd, .u32, r(gobs), u(3))));
    const block = k.op3(.imad, .u32, r(by), r(k.op2(.shr, .u32, r(stride), u(6))), r(k.op2(.shr, .u32, r(xb), u(6))));
    const gob = k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(row), u(3))), r(k.op2(.isub, .u32, r(k.op2(.shl, .u32, u(1), r(gobs))), u(1))));
    const base = k.op2(.@"or", .u32, r(k.op2(.shl, .u32, r(block), r(k.op2(.iadd, .u32, r(gobs), u(9))))), r(k.op2(.shl, .u32, r(gob), u(9))));
    // (x/32)*256 + (y/4)*128 + ((x%32)/16)*64 + (y%4)*16 + x%16
    var t = k.op2(.shl, .u32, r(k.op3(.bfe, .u32, r(xb), u(5), u(1))), u(8));
    t = k.op2(.@"or", .u32, r(t), r(k.op2(.shl, .u32, r(k.op3(.bfe, .u32, r(row), u(2), u(1))), u(7))));
    t = k.op2(.@"or", .u32, r(t), r(k.op2(.shl, .u32, r(k.op3(.bfe, .u32, r(xb), u(4), u(1))), u(6))));
    t = k.op2(.@"or", .u32, r(t), r(k.op2(.shl, .u32, r(k.op2(.@"and", .u32, r(row), u(3))), u(4))));
    t = k.op2(.@"or", .u32, r(t), r(k.op2(.@"and", .u32, r(xb), u(15))));
    return k.sel(.u32, r(k.cmp(.u32, .ne, r(blw), u(0))), r(k.op2(.iadd, .u32, r(base), r(t))), r(linear));
}

/// Whether the blit kernel takes img's layout (layoutAtTuring): rows, or
/// Turing2D's GOBs.
fn blitLayout(img: *const Image) bool {
    return !img.layout.block or img.layout.swizzle == .turing2d;
}

fn copyKernel(s: kir.Storage) kir.Kernel {
    var k = kir.Kernel.init(s, "gfx_copy", .{ GROUP, 1, 1 });
    const src = k.binding();
    const dst = k.binding();
    const x = k.op3(.imad, .u32, r(k.gid(0)), u(GROUP), r(k.tid(0)));
    k.ifp(r(k.cmp(.u32, .lt, r(x), r(k.param(.u32, 8)))));
    const y = k.gid(1);
    const sbpp = k.param(.u32, 12);
    const dbpp = k.param(.u32, 13);
    const srow = k.op3(.imad, .i32, r(y), r(k.param(.i32, 2)), r(k.param(.i32, 1)));
    const drow = k.op3(.imad, .i32, r(y), r(k.param(.i32, 6)), r(k.param(.i32, 5)));
    const sxb = k.op2(.imul, .u32, r(k.op2(.iadd, .u32, r(k.param(.u32, 0)), r(x))), r(sbpp));
    const dxb = k.op2(.imul, .u32, r(k.op2(.iadd, .u32, r(k.param(.u32, 4)), r(x))), r(dbpp));
    // (params 14, 15: each image's layout word, raster.colourBlWord: a
    // block-linear one's pixel where its GOB puts it)
    const sat = layoutAt(&k, k.param(.u32, 14), k.param(.u32, 3), sxb, srow);
    const dat = layoutAt(&k, k.param(.u32, 15), k.param(.u32, 7), dxb, drow);
    const v = pixelLoad(&k, src, sbpp, sat);
    const lo = k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(v), u(16))), u(0xff));
    const hi = k.op2(.@"and", .u32, r(k.op2(.shl, .u32, r(v), u(16))), u(0xff_0000));
    const swapped = k.op2(.@"and", .u32, r(k.op2(.@"or", .u32, r(lo), r(hi))), r(k.param(.u32, 10)));
    const kept = k.op2(.@"or", .u32, r(k.op2(.@"and", .u32, r(v), r(k.param(.u32, 9)))), r(swapped));
    const out = k.op2(.@"or", .u32, r(kept), r(k.param(.u32, 11)));
    pixelStore(&k, dst, dbpp, dat, out);
    k.endif();
    return k;
}

/// words: 32-bit words from binding 0 to binding 1 (an image's VRAM copy
/// and its shadow): params 0 the source's byte offset, 1 the
/// destination's, 2 the words, 3 the grid's width in groups.
fn wordsKernel(s: kir.Storage) kir.Kernel {
    var k = kir.Kernel.init(s, "gfx_words", .{ GROUP, 1, 1 });
    const src = k.binding();
    const dst = k.binding();
    const g = k.op3(.imad, .u32, r(k.gid(1)), r(k.param(.u32, 3)), r(k.gid(0)));
    const i = k.op3(.imad, .u32, r(g), u(GROUP), r(k.tid(0)));
    k.ifp(r(k.cmp(.u32, .lt, r(i), r(k.param(.u32, 2)))));
    const b = k.op2(.shl, .u32, r(i), u(2));
    const v = k.reg(.u32);
    k.setAux(v, .ld, r(k.op2(.iadd, .u32, r(k.param(.u32, 0)), r(b))), kir.no, kir.no, @bitCast(kir.global(src, 32)));
    k.store(.u32, kir.global(dst, 32), r(k.op2(.iadd, .u32, r(k.param(.u32, 1)), r(b))), r(v));
    k.endif();
    return k;
}

// blit's parameters
const B_DX0 = 0; // the destination's first pixel (GL's x), first row (GL's y), width
const B_DY0 = 1;
const B_W = 2;
const B_DSTRIDE = 3; // bytes
const B_DBPP = 4;
const B_DROW = 5; // the first row's memory row, and the step (i32: +1, or -1 top-down)
const B_DSTEP = 6;
const B_SSTRIDE = 7;
const B_SBPP = 8;
const B_STOPDOWN = 9;
const B_SHEIGHT = 10;
const B_SWIDTH = 11;
const B_MAPX = 12; // x: the destination rectangle's x0 (i32), the source's (f32), the scale (f32)
const B_MAPY = 15; // y: the same
const B_LINEAR = 18;
const B_SSWAP = 19; // the source is BGRA8: R and B to RGBA8's places
const B_DSWAP = 20;
const B_SET = 21; // bits every source pixel gets (an opaque alpha where it has none)
const B_WMASK = 22; // the destination's bits written (depth, stencil: the rest kept)
const B_SPIX = 23; // a source pixel's bytes (its samples': bpp * samples)
const B_SSAMPLES = 24; // the source's samples, and log2 of them, averaged (colour) or sample 0 taken
const B_SSHIFT = 25;
const B_SAVG = 26;
/// the source's and the destination's layout words (raster.colourBlWord:
/// a block-linear colour image's pixels where its GOBs put them)
const B_SBL = 27;
const B_DBL = 28;
const BLIT_PARAMS = 29;

fn swapRBk(k: *kir.Kernel, v: kir.V) kir.V {
    const lo = k.op2(.@"and", .u32, r(k.op2(.shr, .u32, r(v), u(16))), u(0xff));
    const hi = k.op2(.@"and", .u32, r(k.op2(.shl, .u32, r(v), u(16))), u(0xff_0000));
    return k.op2(.@"or", .u32, r(k.op2(.@"and", .u32, r(v), u(0xff00_ff00))), r(k.op2(.@"or", .u32, r(lo), r(hi))));
}

/// blit (glBlitFramebuffer): each destination pixel of a rectangle (a
/// thread each, a group row a row) takes the source at its center mapped
/// back, x = x0' + (x - x0 + 1/2) * scale: nearest (left alone where that
/// falls outside the source image), or bilinear (taps clamped to the
/// image's edge), in exact float operations. Pixels are converted as
/// copy's are (as RGBA8's bytes between; what a source lacks is 0, alpha
/// opaque). bindings: 0 source, 1 destination (written).
fn blitKernel(s: kir.Storage) kir.Kernel {
    var k = kir.Kernel.init(s, "gfx_blit", .{ GROUP, 1, 1 });
    const src = k.binding();
    const dst = k.binding();
    const xi = k.op3(.imad, .u32, r(k.gid(0)), u(GROUP), r(k.tid(0)));
    k.ifp(r(k.cmp(.u32, .lt, r(xi), r(k.param(.u32, B_W)))));
    {
        const x = k.op2(.iadd, .i32, r(k.param(.i32, B_DX0)), r(xi));
        const y = k.op2(.iadd, .i32, r(k.param(.i32, B_DY0)), r(k.gid(1)));
        const sbpp = k.param(.u32, B_SBPP);
        const sw = k.param(.i32, B_SWIDTH);
        const sh = k.param(.i32, B_SHEIGHT);
        const sstride = k.param(.u32, B_SSTRIDE);
        const s_td = k.cmp(.u32, .ne, r(k.param(.u32, B_STOPDOWN)), u(0));
        const map = struct {
            fn f_(kk: *kir.Kernel, at: kir.V, w0: u16) kir.V {
                const rel = kk.cvt(.i32, .f32, .rne, r(kk.op2(.isub, .i32, r(at), r(kk.param(.i32, w0)))));
                const c = kk.op2(.fadd, .f32, r(rel), kir.f(0.5));
                return kk.op2(.fadd, .f32, r(kk.param(.f32, w0 + 1)), r(kk.op2(.fmul, .f32, r(c), r(kk.param(.f32, w0 + 2)))));
            }
        }.f_;
        const fx = map(&k, x, B_MAPX);
        const fy = map(&k, y, B_MAPY);
        // a source pixel (in the image) as RGBA8's bytes
        const texel = struct {
            fn f_(kk: *kir.Kernel, b: u8, ix: kir.V, iy: kir.V, bpp: kir.V, stride: kir.V, td: kir.V, hh: kir.V, resolve: bool) kir.V {
                const row = kk.sel(.i32, r(td), r(kk.op2(.isub, .i32, r(kk.op2(.isub, .i32, r(hh), kir.i(1))), r(iy))), r(iy));
                const off = layoutAtTuring(kk, kk.param(.u32, B_SBL), stride, kk.op2(.imul, .u32, r(ix), r(kk.param(.u32, B_SPIX))), row);
                var v = if (resolve) resolved(kk, b, bpp, off) else pixelLoad(kk, b, bpp, off);
                v = kk.sel(.u32, r(kk.cmp(.u32, .ne, r(kk.param(.u32, B_SSWAP)), u(0))), r(swapRBk(kk, v)), r(v));
                return kk.op2(.@"or", .u32, r(v), r(kk.param(.u32, B_SET)));
            }
        }.f_;
        const out = k.reg(.u32);
        k.set(out, .mov, u(0), kir.no, kir.no);
        const have = k.reg(.pred);
        k.set(have, .mov, u(0), kir.no, kir.no);
        k.ifp(r(k.cmp(.u32, .ne, r(k.param(.u32, B_LINEAR)), u(0))));
        {
            // bilinear: the four texels round (x - 1/2, y - 1/2), clamped
            const gx = k.op2(.fsub, .f32, r(fx), kir.f(0.5));
            const gy = k.op2(.fsub, .f32, r(fy), kir.f(0.5));
            const flx = k.op1(.ffloor, .f32, r(gx));
            const fly = k.op1(.ffloor, .f32, r(gy));
            const ax = k.op2(.fsub, .f32, r(gx), r(flx));
            const ay = k.op2(.fsub, .f32, r(gy), r(fly));
            const clampI = struct {
                fn f_(kk: *kir.Kernel, v: kir.V, hi: kir.V) kir.V {
                    return kk.op2(.imin, .i32, r(kk.op2(.imax, .i32, r(v), kir.i(0))), r(kk.op2(.isub, .i32, r(hi), kir.i(1))));
                }
            }.f_;
            const x0 = k.cvt(.f32, .i32, .rz, r(flx));
            const y0 = k.cvt(.f32, .i32, .rz, r(fly));
            const xa = clampI(&k, x0, sw);
            const xb = clampI(&k, k.op2(.iadd, .i32, r(x0), kir.i(1)), sw);
            const ya = clampI(&k, y0, sh);
            const yb = clampI(&k, k.op2(.iadd, .i32, r(y0), kir.i(1)), sh);
            const t00 = texel(&k, src, xa, ya, sbpp, sstride, s_td, sh, false);
            const t10 = texel(&k, src, xb, ya, sbpp, sstride, s_td, sh, false);
            const t01 = texel(&k, src, xa, yb, sbpp, sstride, s_td, sh, false);
            const t11 = texel(&k, src, xb, yb, sbpp, sstride, s_td, sh, false);
            const bx = k.op2(.fsub, .f32, kir.f(1), r(ax));
            const by = k.op2(.fsub, .f32, kir.f(1), r(ay));
            const w00 = k.op2(.fmul, .f32, r(bx), r(by));
            const w10 = k.op2(.fmul, .f32, r(ax), r(by));
            const w01 = k.op2(.fmul, .f32, r(bx), r(ay));
            const w11 = k.op2(.fmul, .f32, r(ax), r(ay));
            var acc = k.mov(.u32, u(0));
            for (0..4) |ch| {
                const sh8: u32 = @intCast(8 * ch);
                const byteF = struct {
                    fn f_(kk: *kir.Kernel, t: kir.V, s8: u32) kir.V {
                        return kk.cvt(.u32, .f32, .rne, r(kk.op3(.bfe, .u32, r(t), u(s8), u(8))));
                    }
                }.f_;
                var v = k.op2(.fmul, .f32, r(byteF(&k, t00, sh8)), r(w00));
                v = k.op2(.fadd, .f32, r(v), r(k.op2(.fmul, .f32, r(byteF(&k, t10, sh8)), r(w10))));
                v = k.op2(.fadd, .f32, r(v), r(k.op2(.fmul, .f32, r(byteF(&k, t01, sh8)), r(w01))));
                v = k.op2(.fadd, .f32, r(v), r(k.op2(.fmul, .f32, r(byteF(&k, t11, sh8)), r(w11))));
                const b8 = k.cvt(.f32, .u32, .rne, r(k.op2(.fmin, .f32, r(k.op2(.fmax, .f32, r(v), kir.f(0))), kir.f(255))));
                acc = k.op2(.@"or", .u32, r(acc), r(k.op2(.shl, .u32, r(b8), u(sh8))));
            }
            k.set(out, .mov, r(acc), kir.no, kir.no);
            k.set(have, .mov, u(1), kir.no, kir.no);
        }
        k.els();
        {
            // nearest: the texel the center falls in, if in the image
            const ix = k.cvt(.f32, .i32, .rz, r(k.op1(.ffloor, .f32, r(fx))));
            const iy = k.cvt(.f32, .i32, .rz, r(k.op1(.ffloor, .f32, r(fy))));
            var in = k.op2(.pand, .pred, r(k.cmp(.f32, .ge, r(fx), kir.f(0))), r(k.cmp(.f32, .ge, r(fy), kir.f(0))));
            in = k.op2(.pand, .pred, r(in), r(k.cmp(.i32, .lt, r(ix), r(sw))));
            in = k.op2(.pand, .pred, r(in), r(k.cmp(.i32, .lt, r(iy), r(sh))));
            k.ifp(r(in));
            k.set(out, .mov, r(texel(&k, src, ix, iy, sbpp, sstride, s_td, sh, true)), kir.no, kir.no);
            k.set(have, .mov, u(1), kir.no, kir.no);
            k.endif();
        }
        k.endif();
        k.ifp(r(have));
        {
            const dbpp = k.param(.u32, B_DBPP);
            const drow = k.op3(.imad, .i32, r(k.gid(1)), r(k.param(.i32, B_DSTEP)), r(k.param(.i32, B_DROW)));
            const doff = layoutAtTuring(&k, k.param(.u32, B_DBL), k.param(.u32, B_DSTRIDE), k.op2(.imul, .u32, r(x), r(dbpp)), drow);
            var v = k.sel(.u32, r(k.cmp(.u32, .ne, r(k.param(.u32, B_DSWAP)), u(0))), r(swapRBk(&k, out)), r(out));
            const wmask = k.param(.u32, B_WMASK);
            const partial = k.cmp(.u32, .ne, r(wmask), u(0xffff_ffff));
            const merged = k.reg(.u32);
            k.set(merged, .mov, r(v), kir.no, kir.no);
            k.ifp(r(partial));
            {
                const old = pixelLoad(&k, dst, dbpp, doff);
                k.set(merged, .@"or", r(k.op2(.@"and", .u32, r(old), r(k.op1(.not, .u32, r(wmask))))), r(k.op2(.@"and", .u32, r(v), r(wmask))), kir.no);
            }
            k.endif();
            v = merged;
            pixelStore(&k, dst, dbpp, doff, v);
        }
        k.endif();
    }
    k.endif();
    return k;
}

/// A source pixel for a blit: its word, or (a multisampled colour source,
/// B_SAVG) its samples' bytes averaged, rounded half up.
fn resolved(k: *kir.Kernel, b: u8, bpp: kir.V, off: kir.V) kir.V {
    const v = k.reg(.u32);
    k.set(v, .mov, r(pixelLoad(k, b, bpp, off)), kir.no, kir.no);
    const ns = k.param(.u32, B_SSAMPLES);
    k.ifp(r(k.op2(.pand, .pred, r(k.cmp(.u32, .gt, r(ns), u(1))), r(k.cmp(.u32, .ne, r(k.param(.u32, B_SAVG)), u(0))))));
    {
        var sum: [4]kir.V = undefined;
        for (&sum, 0..) |*x, ch| {
            x.* = k.reg(.u32);
            k.set(x.*, .bfe, r(v), u(@intCast(8 * ch)), u(8));
        }
        const at = k.reg(.u32);
        k.set(at, .iadd, r(off), r(bpp), kir.no);
        const s = k.reg(.u32);
        k.set(s, .mov, u(1), kir.no, kir.no);
        k.loop();
        {
            k.brk(r(k.cmp(.u32, .ge, r(s), r(ns))));
            const w = pixelLoad(k, b, bpp, at);
            for (sum, 0..) |x, ch| k.set(x, .iadd, r(x), r(k.op3(.bfe, .u32, r(w), u(@intCast(8 * ch)), u(8))), kir.no);
            k.set(at, .iadd, r(at), r(bpp), kir.no);
            k.set(s, .iadd, r(s), u(1), kir.no);
        }
        k.endloop();
        const half = k.op2(.shr, .u32, r(ns), u(1));
        const sh = k.param(.u32, B_SSHIFT);
        var acc = k.mov(.u32, u(0));
        for (sum, 0..) |x, ch| {
            const avg = k.op2(.shr, .u32, r(k.op2(.iadd, .u32, r(x), r(half))), r(sh));
            acc = k.op2(.@"or", .u32, r(acc), r(k.op2(.shl, .u32, r(avg), u(@intCast(8 * ch)))));
        }
        k.set(v, .mov, r(acc), kir.no, kir.no);
    }
    k.endif();
    return v;
}

/// mip: a level from the one before, a thread a texel (a group row a
/// row): texels (2x, 2y), (2x + 1, 2y), (2x, 2y + 1), (2x + 1, 2y + 1)
/// (clamped to the level before: an odd edge's last one twice) averaged
/// byte by byte, rounded. params: 0 the level before's byte offset, 1 its
/// width, 2 height, 3 stride; 4..7 the same of the level made; 8 bytes a
/// texel (1, 2, 4), 9 source slices, 10 shrink depth.
fn mipKernel(s: kir.Storage) kir.Kernel {
    var k = kir.Kernel.init(s, "gfx_mip", .{ GROUP, 1, 1 });
    const img = k.binding();
    const x = k.op3(.imad, .u32, r(k.gid(0)), u(GROUP), r(k.tid(0)));
    k.ifp(r(k.cmp(.u32, .lt, r(x), r(k.param(.u32, 5)))));
    {
        const y = k.gid(1);
        const bpp = k.param(.u32, 8);
        const sw1 = k.op2(.isub, .u32, r(k.param(.u32, 1)), u(1));
        const sh1 = k.op2(.isub, .u32, r(k.param(.u32, 2)), u(1));
        const xa = k.op2(.imin, .u32, r(k.op2(.shl, .u32, r(x), u(1))), r(sw1));
        const xb = k.op2(.imin, .u32, r(k.op2(.iadd, .u32, r(k.op2(.shl, .u32, r(x), u(1))), u(1))), r(sw1));
        const ya = k.op2(.imin, .u32, r(k.op2(.shl, .u32, r(y), u(1))), r(sh1));
        const yb = k.op2(.imin, .u32, r(k.op2(.iadd, .u32, r(k.op2(.shl, .u32, r(y), u(1))), u(1))), r(sh1));
        const at = struct {
            fn f_(kk: *kir.Kernel, base: kir.V, stride: kir.V, xx: kir.V, yy: kir.V, b: kir.V) kir.V {
                return kk.op2(.iadd, .u32, r(base), r(kk.op3(.imad, .u32, r(yy), r(stride), r(kk.op2(.imul, .u32, r(xx), r(b))))));
            }
        }.f_;
        const z = k.gid(2);
        const shrink = k.cmp(.u32, .ne, r(k.param(.u32, 10)), u(0));
        const za = k.sel(.u32, r(shrink), r(k.op2(.shl, .u32, r(z), u(1))), r(z));
        const zb = k.sel(.u32, r(shrink), r(k.op2(.imin, .u32, r(k.op2(.iadd, .u32, r(za), u(1))), r(k.op2(.isub, .u32, r(k.param(.u32, 9)), u(1))))), r(za));
        const sb = k.param(.u32, 0);
        const ss = k.param(.u32, 3);
        const slice = k.op2(.imul, .u32, r(ss), r(k.param(.u32, 2)));
        var t: [8]kir.V = undefined;
        for ([_]kir.V{ za, zb }, 0..) |layer, i| {
            const base = k.op3(.imad, .u32, r(layer), r(slice), r(sb));
            t[i * 4 + 0] = pixelLoad(&k, img, bpp, at(&k, base, ss, xa, ya, bpp));
            t[i * 4 + 1] = pixelLoad(&k, img, bpp, at(&k, base, ss, xb, ya, bpp));
            t[i * 4 + 2] = pixelLoad(&k, img, bpp, at(&k, base, ss, xa, yb, bpp));
            t[i * 4 + 3] = pixelLoad(&k, img, bpp, at(&k, base, ss, xb, yb, bpp));
        }
        var v = k.mov(.u32, u(0));
        for (0..4) |ch| {
            const sh8: u32 = @intCast(8 * ch);
            var sum = k.mov(.u32, u(4));
            for (t) |tx| sum = k.op2(.iadd, .u32, r(sum), r(k.op3(.bfe, .u32, r(tx), u(sh8), u(8))));
            v = k.op2(.@"or", .u32, r(v), r(k.op2(.shl, .u32, r(k.op2(.shr, .u32, r(sum), u(3))), u(sh8))));
        }
        const ds = k.param(.u32, 7);
        const dst_slice = k.op2(.imul, .u32, r(ds), r(k.param(.u32, 6)));
        const db = k.op3(.imad, .u32, r(z), r(dst_slice), r(k.param(.u32, 4)));
        pixelStore(&k, img, bpp, at(&k, db, ds, x, y, bpp), v);
    }
    k.endif();
    return k;
}

/// What a blit maps: the destination rectangle (GL's coordinates, inside
/// the destination; x0 > x1 for a flip is in the scale), and each axis's
/// map from destination to source.
pub const Blit = struct {
    /// the destination pixels written (clipped, x0 <= x1)
    rect: Rect,
    /// x: the destination rectangle's first edge, the source's, and the
    /// source's extent over the destination's (negative: flipped)
    dx0: i32,
    sx0: f32,
    scale_x: f32,
    dy0: i32,
    sy0: f32,
    scale_y: f32,
    linear: bool = false,
    /// the destination's bits written (all; depth's 0x00ffffff, stencil's
    /// 0xff000000)
    wmask: u32 = 0xffff_ffff,
};

/// The bits a read or copy of img sets: an opaque alpha without one.
fn setOf(img: *const Image) u32 {
    return if (img.no_alpha and img.format.isColor()) 0xff00_0000 else 0;
}

fn divUp(a: u32, b: u32) u32 {
    return (a + b - 1) / b;
}

fn swapRB(v: u32) u32 {
    return (v & 0xff00_ff00) | ((v >> 16) & 0xff) | ((v & 0xff) << 16);
}

/// The bits `copy` keeps of each pixel from `from` to `to`: all but R and
/// B between BGRA8 and the others (RGBA8's order: R8 and RG8 too).
fn keepOf(from: Format, to: Format) u32 {
    return if (from.renderable() and to.renderable() and (from == .bgra8) != (to == .bgra8)) 0xff00_ff00 else 0xffff_ffff;
}

/// A pixel's bytes as a word (little-endian, zero extended), and back.
fn getPixel(b: []const u8, bpp: u32) u32 {
    var v: u32 = 0;
    for (0..bpp) |n| v |= @as(u32, b[n]) << @intCast(8 * n);
    return v;
}

fn putPixel(b: []u8, bpp: u32, v: u32) void {
    for (0..bpp) |n| b[n] = @truncate(v >> @intCast(8 * n));
}

/// A depth (0..1, clamped) as d24s8's 24 bits, rounded to nearest even
/// (gles.sig's unorm, Mesa's _mesa_float_to_unorm).
pub fn unorm24(x: f32) u32 {
    const c: f64 = if (x != x) 0 else std.math.clamp(@as(f64, x), 0, 1);
    const t = c * 16777215.0;
    var n = @floor(t);
    const d = t - n;
    if (d > 0.5 or (d == 0.5 and @mod(n, 2) == 1)) n += 1;
    return @intFromFloat(n);
}

/// A depth as a float depth image keeps it (ZF32): clamped to 0..1, its
/// bits, +0 for -0 (nvidia emu3d.depthBits; raster.depthWord's float
/// form). Non-negative floats order as their bits do.
pub fn depthBits(z: f32) u32 {
    const c = if (z != z) 0 else std.math.clamp(z, 0, 1);
    return if (c == 0) 0 else @bitCast(c);
}

/// Byte `xb` of memory row `row` of img: rows, or where its block-linear
/// layout puts it.
fn byteAt(img: *const Image, xb: u32, row: u32) usize {
    if (img.layout.block) return blocklinear.addressCpu(img.stride, img.layout.gobs_log2, img.layout.swizzle, xb, row);
    return @as(usize, row) * img.stride + xb;
}

/// A depth-stencil image's pixel (x, y: GL's) in its CPU memory: the
/// depth word (float bits, or 24 bits) and the stencil.
fn depthStencilAt(img: *const Image, x: u32, y: u32) struct { bits: u32, stencil: u8 } {
    const row = img.rowOf(y);
    const at = if (img.layout.block) blocklinear.addressCpu(img.stride, img.layout.gobs_log2, img.layout.swizzle, x * 4, row) else @as(usize, row) * img.stride + @as(usize, x) * 4;
    const word = std.mem.readInt(u32, img.buf.cpu[at..][0..4], .little);
    if (!img.depth_float) return .{ .bits = word & 0x00ff_ffff, .stencil = @truncate(word >> 24) };
    const s_at = img.s8_at + blocklinear.addressCpu(img.s8Pitch(), img.layout.gobs_log2, .blackwell8, x, row);
    return .{ .bits = word, .stencil = img.buf.cpu[s_at] };
}

/// A float depth image's word as d24s8's 24 bits (the raster's depthWord
/// of the same depth).
fn floatTo24(bits: u32) u32 {
    const z: f32 = @bitCast(bits);
    const t: f32 = (if (z != z) 0 else std.math.clamp(z, 0, 1)) * 16777215.0;
    var n = @floor(t);
    const d = t - n;
    if (d > 0.5 or (d == 0.5 and @mod(n, 2) == 1)) n += 1;
    return @intFromFloat(n);
}

// ── The engine ─────────────────────────────────────────────────────────────

pub const MAX_OPS = 256;
pub const MAX_DOOMED = 128;
/// The bytes freed buffers may hold while their batches run (doomed): past
/// it, the open batch is run and waited for and they go. Each draw on the
/// compute kernels freed its vertex and triangle records so (now in the
/// scratch ring): a game loading (Unigine Superposition) left gigabytes of
/// them, in a VM's guest RAM, and its own allocations ran out.
pub const DOOMED_BYTES: u64 = 256 << 20;
/// Draws' uniforms (Draw.uniforms) go one after another into a host
/// buffer of UNI_RING_BYTES (Engine.uniformsFor), in UNI_CHUNK pieces,
/// each written again once the batches that read it are done.
pub const UNI_RING_BYTES = 16 << 20;
/// (a piece holds the largest draw's words: raster.MAX_UNIFORM_WORDS)
const UNI_CHUNK = 256 << 10;
const UNI_CHUNKS = UNI_RING_BYTES / UNI_CHUNK;
comptime {
    std.debug.assert(raster.MAX_UNIFORM_WORDS * 4 <= UNI_CHUNK);
}
/// A draw's uniforms start on this many bytes.
const UNI_ALIGN = 256;
/// A draw's vertex and triangle records (on the compute kernels) go one
/// after another into a host buffer of SCRATCH_RING_BYTES
/// (Engine.scratchFor), in SCRATCH_CHUNK pieces, each used again once the
/// batches that used it are done. Each was a buffer made and freed per
/// draw, and freed buffers wait for their batch (doomed): a game's
/// thousands of draws a second held gigabytes so, or, bounded, waited for
/// the GPU every few draws (Unigine Superposition's loading screen, 1.5 s
/// of every 2). Records up to the slab object size stay slab memory (used
/// again once freed); those past half the ring are a buffer of their own.
pub const SCRATCH_RING_BYTES = 64 << 20;
const SCRATCH_CHUNK = 1 << 20;
const SCRATCH_CHUNKS = SCRATCH_RING_BYTES / SCRATCH_CHUNK;
const SCRATCH_ALIGN = 256;
/// Reads begun at once (Engine.readStart) at most.
pub const READ_SLOTS = 4;
const RING = 64;

/// A batch's programs as said when the GPU is lost: each one's dispatches
/// and its largest grid (groups), up to SUM_PROGS of them (`more`: the
/// others).
const SUM_PROGS = 24;
const ProgSum = struct { prog: *const gpu.Program, count: u16, groups: u32 };
const BatchSum = struct {
    n: u8 = 0,
    more: u16 = 0,
    progs: [SUM_PROGS]ProgSum = undefined,

    fn add(s: *BatchSum, prog: *const gpu.Program, groups: [3]u32, count: u16) void {
        const g: u32 = @intCast(@min(@as(u64, groups[0]) * groups[1] * groups[2], std.math.maxInt(u32)));
        for (s.progs[0..s.n]) |*p| {
            if (p.prog == prog) {
                p.count +|= count;
                p.groups = @max(p.groups, g);
                return;
            }
        }
        if (s.n == SUM_PROGS) {
            s.more +|= 1;
            return;
        }
        s.progs[s.n] = .{ .prog = prog, .count = count, .groups = g };
        s.n += 1;
    }
};
/// How long a CPU access waits for the GPU before calling it lost.
pub const TIMEOUT_US: u64 = 2_000_000;
/// How long a batch may run before the GPU is called lost (a wait past
/// TIMEOUT_US goes on to this; a GPU that hangs is lost sooner, by its
/// kernel's word).
pub const LOST_US: u64 = 20_000_000;

fn monoUs() u64 {
    if (builtin.os.tag != .linux) return 0;
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000 + @as(u64, @intCast(ts.nsec)) / 1000;
}

/// A backend (gpu.compile, or gpu.compileFor with the targets an image
/// links).
/// A compute kernel the engine's user builds (Engine.dispatch): `build`
/// emits it into the kernel given (false: it cannot), workgroup `group`;
/// its GPU program is the engine's to load and let go (unloadCompute).
pub const Compute = struct {
    build: *const fn (ctx: ?*const anyopaque, k: *kir.Kernel) bool,
    ctx: ?*const anyopaque = null,
    group: [3]u32 = .{ 1, 1, 1 },
    name: []const u8 = "compute",
    prog: ?gpu.Program = null,
    owner: ?*anyopaque = null,
    /// the engine it would not compile or load for (its dispatches then
    /// run on the CPU)
    refused_by: ?*anyopaque = null,
};

pub const Compiler = *const fn (k: *const kir.Kernel, caps: gpu.Caps, work: *gpu.Work, out: []u8) anyerror!gpu.Binary;

/// gpu.compile: every backend linked (tests, tools).
pub fn compileAny(k: *const kir.Kernel, caps: gpu.Caps, work: *gpu.Work, out: []u8) anyerror!gpu.Binary {
    return gpu.compile(k, caps, work, out);
}

/// What `init` needs.
/// The channels of format `f` a draw writes, from the bits it keeps
/// (Draw.keep, the pixel word's): bit 0 red .. bit 3 alpha.
/// A colour target's format as the 3D engine takes it (draw.sig's: RGBA8,
/// BGRA8, RG8, R8; renderable() has no other).
fn targetFormatOf(f: Format) gpu.Graphics.TargetFormat {
    return switch (f) {
        .rgba8 => .rgba8,
        .bgra8 => .bgra8,
        .rg8 => .rg8,
        .r32f => .r32f,
        .rg32f => .rg32f,
        .rgba32f => .rgba32f,
        else => .r8,
    };
}

fn maskOf(f: Format, keep: u32) u4 {
    // (each channel's byte in the pixel word; none: not there; a float
    // target's channels kept as RGBA8's bytes say)
    const at: [4]?u5 = switch (f) {
        .bgra8 => .{ 16, 8, 0, 24 },
        .rg8, .rg32f => .{ 0, 8, null, null },
        .r8, .r32f => .{ 0, null, null, null },
        else => .{ 0, 8, 16, 24 },
    };
    var m: u4 = 0;
    for (at, 0..) |sh, c| {
        const s = sh orelse continue;
        if ((keep >> s) & 0xff == 0) m |= @as(u4, 1) << @intCast(c);
    }
    return m;
}

/// A face's stencil state as the GPU is told it.
fn stencilOf(s: raster.Stencil) gpu.Graphics.Stencil {
    const op = struct {
        fn of(x: raster.StencilOp) gpu.Graphics.StencilOp {
            return switch (x) {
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
    };
    return .{ .func = s.func, .reference = s.reference, .value_mask = s.value_mask, .write_mask = s.write_mask, .fail = op.of(s.fail), .zfail = op.of(s.depth_fail), .zpass = op.of(s.pass) };
}

/// GL's blend as the GPU's blender is told it.
fn blendOf(b: raster.Blend) gpu.GraphicsBlend {
    const eq = struct {
        fn of(x: raster.Equation) gpu.BlendEquation {
            return switch (x) {
                .add => .add,
                .subtract => .subtract,
                .reverse_subtract => .reverse_subtract,
                .min => .min,
                .max => .max,
            };
        }
        fn factor(v: u32) gpu.BlendFactor {
            inline for (std.enums.values(gpu.BlendFactor)) |x| {
                if (@intFromEnum(x) == v) return x;
            }
            return .one;
        }
    };
    return .{
        .src_rgb = eq.factor(b.gl[0]),
        .dst_rgb = eq.factor(b.gl[1]),
        .src_a = eq.factor(b.gl[2]),
        .dst_a = eq.factor(b.gl[3]),
        .eq_rgb = eq.of(b.eq_rgb),
        .eq_a = eq.of(b.eq_a),
        .constant = b.constant,
    };
}

pub const Config = struct {
    /// The GPU; none: everything on the CPU.
    dev: ?gpu.Device = null,
    compiler: Compiler = compileAny,
    /// Scratch for compiling kernels: the engine's at init, pipelines'
    /// when they load (the backend's WORK_BYTES: kir_ir3's, kir_sm120's;
    /// little for the interpreter). Kept.
    work: []u8 = &.{},
    /// CPU memory for images when the GPU gives none (it is lost, or there
    /// is none).
    pool: []u8 = &.{},
    /// Backing storage for suballocating small GPU objects.
    slabs: []Slab = &.{},
    /// Each slab's bytes, and the largest object a slab takes: GL's 2 MiB
    /// and 256 KiB; a Direct3D program's thousands of textures want larger
    /// (each object past them is a GPU buffer of its own, and a process
    /// has a few hundred: node.MAX_BUFFERS).
    slab_bytes: usize = SLAB_BYTES,
    slab_object: usize = MAX_SLAB_OBJECT,
    /// The scratch ring's bytes (draws' records: Engine.scratchFor), a
    /// whole number of SCRATCH_CHUNK up to SCRATCH_RING_BYTES; 0: none.
    scratch_ring: usize = SCRATCH_RING_BYTES,
    /// Records of more bytes than this go to the scratch ring (null:
    /// slab_object's; smaller ones are slab memory, used again as soon as
    /// freed).
    scratch_min: ?usize = null,
    /// Scratch for KIR's interpreter, which draws on the CPU (no GPU, or
    /// it is lost); none: such draws are refused.
    cpu_work: []u8 = &.{},
    /// Room to keep the CPU's kernels once built (a pipeline's are the
    /// same instructions at every draw); none: built for each draw.
    cpu_kernels: []kir.Inst = &.{},
    /// The GPU's work checked against the CPU's (off: no memory).
    check: Check = .{},
    /// Draws through the GPU's graphics pipeline (Caps.graphics: the RTX's
    /// 3D engine) where a draw is one it takes; else every draw is the
    /// compute kernels'.
    graphics: bool = false,
    /// With `graphics`: depth-stencil renderbuffers in the 3D engine's
    /// float form (Image.depth_float: ZF32 + an S8 plane), which the
    /// compute raster draws in place too, so depth- and stencil-tested
    /// draws into block-linear colour go to the 3D engine. Off: packed
    /// 24-bit depth (the engine leaves every depth draw to the compute
    /// kernels). GALAXY_GL_ZF32=0 turns it off.
    depth_float: bool = true,
    /// With `graphics`: a GL colour image a depth- or stencil-tested draw
    /// writes (an FBO's texture or renderbuffer: RGBA8, BGRA8) made block
    /// linear once, in place (Engine.promote), so the 3D engine takes the
    /// draw (it draws depth only beside block-linear colour). Off: GL's
    /// colour images stay rows, such draws on the compute kernels.
    /// GALAXY_GL_BLOCK=0 turns it off.
    block_targets: bool = true,
    /// Allow depth and stencil draws on the graphics pipeline.
    graphics_depth: bool = true,
    /// Use GPU-local images on discrete GPUs.
    vram_images: bool = true,
    /// Small images and buffers (in slabs) to VRAM too: each slab a VRAM
    /// twin of its size, an object at the same place in it (galaxy-pe's
    /// textures and vertex and index buffers; GL's keep to system memory).
    vram_slabs: bool = false,
};

/// A kernel the CPU ran, kept in Config.cpu_kernels: what it was built
/// for, and where its instructions are.
const CpuKernel = struct {
    p: ?*const raster.Pipeline = null,
    sig: u64 = 0,
    st: u3 = 0,
    v: raster.Variant = .{},
    kind: raster.SetupKind = .triangles,
    off: u32 = 0,
    len: u32 = 0,
    nv: u16 = 0,
    group: [3]u32 = .{ 0, 0, 0 },
    shared: u32 = 0,
};
const CPU_KERNELS = 96;

const SLAB_BYTES = 2 << 20;
const MAX_SLAB_OBJECT = 256 << 10;

pub const Slab = struct {
    buf: gpu.Buffer = .{},
    pool: Pool = .{},
    /// its VRAM twin (Config.vram_slabs), made at its first object's move:
    /// an object in VRAM at its place in the slab
    vram: gpu.Buffer = .{},
};

/// GALAXY_GL_CHECK: the GPU's work checked against the CPU's, which is
/// KIR's interpreter running the same kernels. A kernel's first runs that
/// are small enough are checked: the regions the op writes are saved, the
/// op runs on the GPU and its result is set aside, the regions are put
/// back, the op runs on the CPU, and the two are compared byte by byte.
/// More than a few bytes apart past the tolerance: the GPU is called lost
/// (GL reports a reset), the CPU's result stands, and the CPU draws from
/// then on. Off without `mem`, or without the engine's cpu_work.
pub const Check = struct {
    /// the saved regions, the GPU's results, and a draw's records
    mem: []u8 = &.{},
    /// the largest op checked: the pixels it writes
    max_px: u32 = 128 * 128,
    /// how many runs of each kernel are checked
    times: u8 = 2,
    /// how far apart a byte may be (rounding: the GPU's reciprocals and
    /// roots are not the CPU's to the last bit)
    tolerance: u8 = 2,
};

pub const Stats = struct {
    /// Device.run calls, dispatches recorded, ops done on the CPU, CPU
    /// waits for the GPU.
    batches: u64 = 0,
    dispatches: u64 = 0,
    /// compute dispatches (Engine.dispatch) recorded for the GPU
    computes: u64 = 0,
    cpu_ops: u64 = 0,
    waits: u64 = 0,
    /// thread-instructions KIR's interpreter ran for draws on the CPU
    cpu_lane_ops: u64 = 0,
    /// ops checked against the CPU, and those that differed
    checks: u32 = 0,
    check_diffs: u32 = 0,
    /// microseconds inside Device.run (handing batches to the GPU) and
    /// inside Device.wait (the CPU waiting for them), by report.nowUs
    run_us: u64 = 0,
    wait_us: u64 = 0,
    /// of run_us, the runs that waited for room on the device (the GPU
    /// behind: Device.busy's blocked), and the GPU's own time on the runs
    /// done (Device.busy's gpu_ns; 0: the device cannot say)
    run_blocked_us: u64 = 0,
    gpu_us: u64 = 0,
    /// draws done on the CPU (cpu_ops counts them too)
    cpu_draws: u64 = 0,
    /// draws through the GPU's graphics pipeline (the 3D engine), and
    /// draws the graphics pipeline was on for that the compute kernels
    /// drew (raster.stageWhyNot)
    graphics_draws: u64 = 0,
    compute_draws: u64 = 0,
    /// graphics_draws whose pixel program samples through the GPU's
    /// texture unit (texture.HwTex)
    tex_unit_draws: u64 = 0,
    /// times the texture unit's pools started over (the GPU waited for)
    tex_resets: u64 = 0,
    /// graphics_draws whose textures the unit could not read: their
    /// pipeline's pixel program sampling in its own code
    tex_soft_draws: u64 = 0,
    /// draws into a float colour target the 3D engine did not take (not
    /// made: Engine.draw)
    float_not_drawn: u64 = 0,
    /// GL colour images made block linear (Engine.promote), and moved back
    /// to rows (Engine.toRows): each image at most once each way
    promoted: u32 = 0,
    demoted: u32 = 0,
    /// Copies between images' VRAM and their shadows (gfx_words), bytes.
    vram_copies: u64 = 0,
    vram_bytes: u64 = 0,
    /// Times the freed buffers waiting for the GPU passed DOOMED_BYTES
    /// and the open batch was run and waited for.
    doomed_waits: u64 = 0,
    /// The CPU's waits for the GPU by why (WaitWhy): how many, and their
    /// microseconds.
    wait_n: [WAIT_WHYS]u32 = @splat(0),
    wait_why_us: [WAIT_WHYS]u64 = @splat(0),
    /// A pipeline's kernel variants made (buildFor, compiled and loaded),
    /// and the microseconds that took.
    variants: u32 = 0,
    variant_us: u64 = 0,
    /// Bytes of draws' records placed in the scratch ring.
    scratch_bytes: u64 = 0,
};

/// Why the CPU waited for the GPU (Stats.wait_n): set by the caller of a
/// wait, `other` when none did.
pub const WaitWhy = enum(u8) {
    other,
    /// the uniform ring came round to a piece a batch in flight reads
    uniforms,
    /// the CPU touched an image a batch in flight uses (write, read, copy
    /// on the CPU, a fill, a host view)
    settle,
    /// a pipeline's table of kernel variants full: the oldest let go
    evict,
    /// freed buffers past DOOMED_BYTES
    doomed,
    /// work done on the CPU (a compute kernel, a draw)
    cpu,
    /// a program or pipeline let go
    unload,
    /// a read-back's mark
    read,
    /// the scratch ring came round to a piece a batch in flight uses
    scratch,
};
pub const WAIT_WHYS = @typeInfo(WaitWhy).@"enum".field_names.len;

pub const Engine = struct {
    dev: ?gpu.Device = null,
    /// A run or wait failed: the GPU is not asked again (GL reports a reset).
    lost: bool = false,
    /// Why the engine is on the CPU, when it is.
    why: ?anyerror = null,
    /// Why the last pipeline did not load, or the last CPU draw failed (and
    /// where the interpreter stopped).
    why_pipe: ?anyerror = null,
    trap: gpu.interp.Trap = .{},
    pool: Pool = .{},
    slabs: []Slab = &.{},
    slab_bytes: usize = SLAB_BYTES,
    slab_object: usize = MAX_SLAB_OBJECT,
    /// The scratch ring's size (Config.scratch_ring; 0: none), and the
    /// records it takes (more bytes than scratch_min).
    scratch_len: usize = SCRATCH_RING_BYTES,
    scratch_min: usize = MAX_SLAB_OBJECT,
    progs: [N_PROGS]gpu.Program = undefined,
    code: [N_PROGS][CODE_BYTES]u8 align(16) = undefined,
    ops: [MAX_OPS]gpu.Dispatch = undefined,
    op_bufs: [MAX_OPS][MAX_BIND]gpu.Buffer = undefined,
    op_params: [MAX_OPS][MAX_PARAMS]u32 = undefined,
    /// the CPU form of each op (for a batch the GPU could not run); a
    /// draw's has none: lost with the GPU (GL reports the reset)
    op_cpu: [MAX_OPS]?CpuOp = undefined,
    /// each op's draw through the graphics pipeline (Dispatch.graphics)
    op_gfx: [MAX_OPS]gpu.Graphics = undefined,
    /// GPU profiling (a diagnosis): set, each batch is waited for after it
    /// runs and each op's GPU time (its end less the one before's; a
    /// draw's, alone on the 3D engine) handed to it with the op's tag,
    /// `tag` when it was recorded (the caller's: a draw's programs, say).
    gpu_prof: ?*const fn (tag: u32, ns: u64) void = null,
    tag: u32 = 0,
    op_tag: [MAX_OPS]u32 = undefined,
    gpu_prof_on: bool = false,
    /// graphics dispatches in the open batch (Caps.max_graphics a run)
    n_gfx: u32 = 0,
    /// Draws go through the GPU's graphics pipeline where they may
    /// (Config.graphics and Caps.graphics), and what was said of it.
    graphics: bool = false,
    /// Config.depth_float, where `graphics` is on.
    depth_float: bool = false,
    graphics_depth: bool = true,
    /// Config.block_targets, where `graphics` is on.
    block_targets: bool = false,
    /// Draws kept on the compute kernels for now (tests: a frame split
    /// between the two rasterizers on purpose).
    compute_only: bool = false,
    /// Images go to VRAM (Config.vram_images, a discrete GPU, no check).
    vram_images: bool = false,
    /// and slabs' objects too (Config.vram_slabs)
    vram_slabs: bool = false,
    /// Images in VRAM now, and their bytes (stats).
    vram_count: u32 = 0,
    said_graphics: bool = false,
    /// The texture unit's pools (texHandles): TEX_HEADERS headers, then
    /// TEX_SAMPLERS samplers, 32 bytes each, in memory the GPU reads; how
    /// many of each are used; the generation (bumped when both start over,
    /// the GPU idle); the bytes written since they last went to the
    /// device; each sampler pair's words (its key) and the table finding
    /// them; why the last draw's textures could not go through it.
    tex_pool: gpu.Buffer = .{},
    tex_heads_n: u32 = 0,
    tex_samps_n: u32 = 0,
    tex_gen: u32 = 1,
    tex_dirty: [2]usize = .{ 0, 0 },
    tex_keys: [TEX_SAMPLERS / 2][6]u32 = undefined,
    tex_find: [TEX_FIND]u16 = @splat(0),
    tex_why: []const u8 = "",
    /// the texture unit's refusals said (once each)
    said_tex: [8][]const u8 = @splat(""),
    said_compute: [16][]const u8 = @splat(""),
    /// The draws each of said_compute's reasons sent to the compute kernels.
    compute_why_n: [16]u32 = @splat(0),
    /// Samples through the GPU's texture unit where the device has one
    /// (off: every pixel program samples in its own code; to compare).
    tex_unit: bool = true,
    /// The RTX's programs read their uniforms' fixed words as constant
    /// buffer 1 (LDC; kir_sm120.Options.uni_bank); off, every one an LDG
    /// (to compare).
    cbank: bool = true,
    /// The 3D engine's last refusal (graphicsDraw's), and the float
    /// targets' draws not drawn, said once each by refusal and target
    /// shape (the compute raster writes 8-bit pixels).
    last_why: []const u8 = "",
    said_float: [16]u64 = @splat(0),
    said_promote: bool = false,
    said_rows: [8][]const u8 = @splat(""),
    compiler: Compiler = compileAny,
    work: []u8 = &.{},
    cpu_work: []u8 = &.{},
    /// the CPU's kernels kept (Config.cpu_kernels): the instructions, how
    /// many are used, and what each kernel is
    cpu_insts: []kir.Inst = &.{},
    cpu_used: usize = 0,
    cpu_kept: [CPU_KERNELS]CpuKernel = [_]CpuKernel{.{}} ** CPU_KERNELS,
    cpu_nkept: usize = 0,
    /// a pipeline's kernel as it is built, and its code as compiled
    kir_insts: [MAX_KIR]kir.Inst = undefined,
    kir_tys: [MAX_KIR]kir.Ty = undefined,
    pcode: [PIPE_CODE]u8 align(16) = undefined,
    /// zeros, bound where a draw has no buffer (no element array, a
    /// constant attribute, no depth); made at the first draw
    zero: Image = .{},
    n_ops: usize = 0,
    /// The open batch: ops recorded and not run yet belong to it.
    batch: u64 = 1,
    /// The last batch run, and the last one known done.
    ran: u64 = 0,
    done_upto: u64 = 0,
    fences: [RING]gpu.Fence = [_]gpu.Fence{0} ** RING,
    /// Each batch in flight's programs (by batch % RING): what is said
    /// when the GPU is lost.
    sums: [RING]BatchSum = undefined,
    doomed: [MAX_DOOMED]Doomed = undefined,
    n_doomed: usize = 0,
    /// The doomed buffers' bytes (DOOMED_BYTES), and whether freeBytes is
    /// waiting for them already (a free inside that wait waits no more).
    doomed_bytes: u64 = 0,
    doom_waiting: bool = false,
    doomed_budget: u64 = DOOMED_BYTES,
    /// Why the next wait waits (Stats.wait_n), taken by it.
    wait_why: WaitWhy = .other,
    /// The draws' uniforms (uniformsFor): the ring, where the next goes,
    /// and the last batch that read each piece of it. A draw's uniforms
    /// were a buffer made and freed each draw: the GPU was asked whether
    /// batches were done before every one, and once MAX_DOOMED frees were
    /// pending (every 128 draws) the CPU waited for the GPU.
    uni_ring: gpu.Buffer = .{},
    uni_at: usize = 0,
    uni_chunk: [UNI_CHUNKS]u64 = @splat(0),
    /// The draws' records (scratchFor): the ring, where the next go, and
    /// the last batch that used each piece of it.
    scratch_ring: gpu.Buffer = .{},
    scratch_at: usize = 0,
    scratch_chunk: [SCRATCH_CHUNKS]u64 = @splat(0),
    /// Reads' rows (readStart), kept between reads.
    read_slots: [READ_SLOTS]ReadSlot = @splat(.{}),
    stats: Stats = .{},
    /// Triangles a bin's list holds at most (raster.BIN_CAP; tests lower
    /// it to make lists run over).
    bin_cap: u32 = raster.BIN_CAP,
    /// Bins a draw has at most (raster.MAX_BINS; a test lowers it).
    max_bins: u32 = raster.MAX_BINS,
    /// A diagnosis: a float target's draw on the compute kernels runs each
    /// kernel alone and waits for it (splitWait), naming the one that
    /// loses the GPU.
    split_float_draws: bool = false,
    /// Off: no draw is binned (every tile goes through every triangle).
    binning: bool = true,
    check: Check = .{},
    /// runs of each engine kernel checked against the CPU
    prog_checked: [N_PROGS]u8 = [_]u8{0} ** N_PROGS,

    const Doomed = struct { buf: gpu.Buffer, batch: u64 };
    /// (the images as they were when the op was recorded: a batch done
    /// again on the CPU writes where the GPU would have, whatever a table
    /// holds since)
    const CpuOp = union(enum) {
        fill: struct { img: Image, rect: Rect, value: u32, keep: u32, base: u32 = 0, pat: Pattern = .{} },
        copy: struct { src: Image, sx: u32, sy: u32, dst: Image, dx: u32, dy: u32, w: u32, h: u32 },
    };

    /// The engine in place (it must stay at `e`): the kernels compiled and
    /// loaded for cfg.dev; if any fails, everything runs on the CPU.
    pub fn init(e: *Engine, cfg: Config) void {
        e.* = .{ .pool = Pool.init(cfg.pool), .slabs = cfg.slabs, .slab_bytes = cfg.slab_bytes, .slab_object = cfg.slab_object, .scratch_len = @min(cfg.scratch_ring / SCRATCH_CHUNK * SCRATCH_CHUNK, SCRATCH_RING_BYTES), .scratch_min = cfg.scratch_min orelse cfg.slab_object, .compiler = cfg.compiler, .work = cfg.work, .cpu_work = cfg.cpu_work, .cpu_insts = cfg.cpu_kernels, .check = cfg.check };
        if (cfg.dev) |d| e.graphics = cfg.graphics and d.caps.graphics and (d.caps.target == .sm_120 or d.caps.target == .sm_75);
        // (a Turing card's depth draws too: Mesa's NIL gives its depth
        // targets FermiZS GOBs, not public, but the 2080 Ti puts float
        // depth (ZF32) where Turing2D's GOBs put 32-bit words, as the
        // compute raster keeps them: its draw test through Windows' driver,
        // step 4c within 3 ulps, 4d exact. Its 24-bit depth is another
        // layout (4f lost the channel), but the 3D engine draws only the
        // float form (Image.depth_float); Turing has no stencil plane of
        // its own, so graphicsDraw keeps its stencil draws on the compute
        // kernels. With every depth draw there, Might and Magic VII ran at
        // 7 frames a second in Hyper-V.)
        e.graphics_depth = cfg.graphics_depth;
        e.depth_float = e.graphics and cfg.depth_float and e.graphics_depth;
        e.block_targets = e.graphics and cfg.block_targets;
        if (cfg.dev) |d| e.vram_images = cfg.vram_images and d.caps.memory == .discrete and cfg.check.mem.len == 0;
        e.vram_slabs = e.vram_images and cfg.vram_slabs;
        for (e.slabs) |*slab| slab.* = .{};
        const d = cfg.dev orelse return;
        e.loadAll(d, cfg.compiler, cfg.work) catch |err| {
            e.why = err;
            return;
        };
        e.dev = d;
    }

    fn loadAll(e: *Engine, d: gpu.Device, compiler: Compiler, work_mem: []u8) !void {
        var loaded: usize = 0;
        errdefer for (e.progs[0..loaded]) |*p| d.unload(p);
        for (0..N_PROGS) |i| {
            var insts: [768]kir.Inst = undefined;
            var tys: [768]kir.Ty = undefined;
            const s = kir.Storage{ .insts = &insts, .tys = &tys };
            var k = switch (@as(Prog, @fromBackingInt(@intCast(i)))) {
                .fill => fillKernel(s, false),
                .fill_masked => fillKernel(s, true),
                .copy => copyKernel(s),
                .bin => raster.binKernel(s),
                .blit => blitKernel(s),
                .mip => mipKernel(s),
                .words => wordsKernel(s),
            };
            try k.finish();
            var w = gpu.Work.init(work_mem);
            const bin = try compiler(&k, d.caps, &w, &e.code[i]);
            e.progs[i] = try d.load(&bin);
            e.progs[i].label = k.name;
            loaded += 1;
        }
    }

    /// The kernels go and the device is let go (images are the caller's to
    /// free first).
    pub fn deinit(e: *Engine) void {
        e.finish();
        e.freeImage(&e.zero);
        e.reap(true);
        if (e.dev) |d| {
            if (e.uni_ring.cpu.len != 0) d.free(e.uni_ring);
            e.uni_ring = .{};
            if (e.tex_pool.cpu.len != 0) d.free(e.tex_pool);
            e.tex_pool = .{};
            if (e.scratch_ring.cpu.len != 0) d.free(e.scratch_ring);
            e.scratch_ring = .{};
            for (&e.read_slots) |*sl| {
                if (sl.buf.cpu.len != 0) d.free(sl.buf);
                sl.* = .{};
            }
            if (!e.lost) for (&e.progs) |*p| d.unload(p);
            for (e.slabs) |*slab| {
                if (slab.buf.cpu.len != 0) d.free(slab.buf);
                if (slab.vram.gpu != 0) d.free(slab.vram);
                slab.* = .{};
            }
        }
        e.dev = null;
    }

    /// The rows of the images the engine lays out (Image.row_align): on 32
    /// bytes where draws go to the 3D engine (its pixel programs sample
    /// through the texture unit, whose headers take such rows), else 4.
    pub fn rowAlign(e: *const Engine) u8 {
        return if (e.graphics) 32 else 4;
    }

    /// The GPU does the work (not lost, and there is one).
    pub fn onGpu(e: *const Engine) bool {
        return e.dev != null and !e.lost;
    }

    /// The counters a context's usage line reports (report.Usage).
    pub fn usage(e: *const Engine) report.Gpu {
        return .{
            .batches = e.stats.batches,
            .kernels = e.stats.dispatches,
            .submit_us = e.stats.run_us,
            .waits = e.stats.waits,
            .wait_us = e.stats.wait_us,
            .cpu_draws = e.stats.cpu_draws,
            .vram_images = e.vram_count,
            .vram_bytes = e.stats.vram_bytes,
        };
    }

    // ── Memory ─────────────────────────────────────────────────────────────

    /// Memory for an image or a GL buffer: the GPU's, else the pool's.
    /// Fresh memory reads as zeros.
    fn allocBytes(e: *Engine, bytes: usize, shareable: bool) ?struct { buf: gpu.Buffer, pooled: bool } {
        e.reap(false);
        for (0..2) |attempt| {
            if (!e.onGpu()) break;
            if (shareable and bytes <= e.slab_object) {
                if (e.allocSmall(bytes)) |b| return .{ .buf = b, .pooled = false };
            }
            if (e.dev.?.alloc(bytes, .host)) |b| {
                if (b.cpu.len >= bytes) return .{ .buf = b, .pooled = false };
                e.dev.?.free(b);
            } else |_| {}
            if (attempt != 0 or e.n_doomed == 0) break;
            e.wait_why = .doomed;
            e.finish();
        }
        const s = e.pool.alloc(bytes) orelse return null;
        @memset(s, 0);
        return .{ .buf = .{ .cpu = s, .bytes = bytes, .kind = .host }, .pooled = true };
    }

    fn allocSmall(e: *Engine, bytes: usize) ?gpu.Buffer {
        const d = e.dev.?;
        for (e.slabs) |*slab| {
            if (slab.buf.cpu.len == 0) {
                const b = d.alloc(e.slab_bytes, .host) catch return null;
                if (b.cpu.len < e.slab_bytes) {
                    d.free(b);
                    return null;
                }
                slab.buf = b;
                slab.pool = Pool.init(b.cpu[0..e.slab_bytes]);
            }
            const cpu = slab.pool.alloc(bytes) orelse continue;
            const off = @intFromPtr(cpu.ptr) - @intFromPtr(slab.buf.cpu.ptr);
            @memset(cpu, 0);
            d.toDevice(slab.buf, off, bytes);
            return .{ .cpu = cpu, .gpu = slab.buf.gpu + off, .bytes = bytes, .handle = slab.buf.handle };
        }
        return null;
    }

    fn slabOf(e: *Engine, b: gpu.Buffer) ?*Slab {
        for (e.slabs) |*slab| {
            if (slab.buf.handle == b.handle and slab.pool.owns(b.cpu)) return slab;
        }
        return null;
    }

    fn freeGpu(e: *Engine, d: gpu.Device, b: gpu.Buffer) void {
        if (e.slabOf(b)) |slab| return slab.pool.free(b.cpu);
        // (a place in a slab's VRAM twin: the slab's own span frees it)
        for (e.slabs) |*slab| if (slab.vram.gpu != 0 and slab.vram.handle == b.handle) return;
        d.free(b);
    }

    fn freeBytes(e: *Engine, b: gpu.Buffer, pooled: bool, last: u64) void {
        if (pooled) return e.pool.free(b.cpu);
        if (b.kind == .external) return;
        const d = e.dev orelse return;
        if (e.lost or last <= e.done_upto or last == 0) return e.freeGpu(d, b);
        if (e.n_doomed == MAX_DOOMED) {
            // The open batch can still reference these buffers. Waiting
            // only for e.ran leaves that batch queued with stale addresses.
            e.finish();
            return e.freeGpu(d, b);
        }
        e.doomed[e.n_doomed] = .{ .buf = b, .batch = last };
        e.n_doomed += 1;
        e.doomed_bytes += doomedSize(b);
        if (e.doomed_bytes > e.doomed_budget and !e.doom_waiting) {
            e.doom_waiting = true;
            defer e.doom_waiting = false;
            e.stats.doomed_waits += 1;
            e.wait_why = .doomed;
            e.finish();
        }
    }

    fn doomedSize(b: gpu.Buffer) u64 {
        return @max(b.bytes, b.cpu.len);
    }

    /// Buffers whose batches are done are freed (all of them with `all`).
    fn reap(e: *Engine, all: bool) void {
        if (e.n_doomed == 0) return;
        if (!all) e.poll();
        var i: usize = 0;
        while (i < e.n_doomed) {
            const x = e.doomed[i];
            if (all or e.lost or x.batch <= e.done_upto) {
                if (e.dev) |d| e.freeGpu(d, x.buf);
                e.doomed_bytes -|= doomedSize(x.buf);
                e.n_doomed -= 1;
                e.doomed[i] = e.doomed[e.n_doomed];
            } else i += 1;
        }
    }

    /// An image of width x height in `format` (rows of width texels,
    /// rounded up to 4 bytes), or null when there is no memory for it.
    pub fn newImage(e: *Engine, width: u32, height: u32, format: Format) ?Image {
        var img = e.allocImage(width, height, format, true) orelse return null;
        e.toVram(&img);
        return img;
    }

    /// A multisampled image (samples 2, 4 or 8; 1: newImage's): a pixel's
    /// samples side by side in its row.
    pub fn newImageSamples(e: *Engine, width: u32, height: u32, format: Format, samples: u8) ?Image {
        if (samples <= 1 and format == .d24s8 and e.graphics and e.graphics_depth) return e.newDepthImage(width, height);
        if (samples <= 1) return e.newImage(width, height, format);
        var img = e.allocImage(width * samples, height, format, true) orelse return null;
        img.width = width;
        img.samples = samples;
        e.toVram(&img);
        return img;
    }

    /// A depth-stencil renderbuffer where the GPU's 3D engine may draw: block
    /// linear (its depth targets have no pitch-linear form), 32-bit texels
    /// in Turing2D's swizzle, blocks of up to 16 GOBs; `stride` its pitch
    /// in bytes (whole GOBs). Both the 3D engine and the compute raster
    /// (raster.dsOffset) read and write it in place; fills of it go block
    /// linear too.
    ///
    /// With Config.depth_float (the default where the 3D engine draws):
    /// the float form (Image.depth_float): the ZF32 plane, then the S8
    /// plane on its own GOBs, the image on a page (the engine's depth and
    /// stencil targets on 512 bytes).
    pub fn newDepthImage(e: *Engine, width: u32, height: u32) ?Image {
        if (width == 0 or height == 0) return null;
        const pitch = std.mem.alignForward(u32, width * 4, 64);
        var gobs: u3 = 0;
        while (gobs < 4 and (@as(u32, 8) << gobs) < height) gobs += 1;
        const bytes = blocklinear.planeBytes(pitch, height, gobs);
        const layout = blocklinear.Layout{ .block = true, .swizzle = .turing2d, .gobs_log2 = gobs };
        if (e.depth_float) {
            const s8_bytes = blocklinear.planeBytes(std.mem.alignForward(u32, width, 64), height, gobs);
            const m = e.allocBytes(@intCast(bytes + s8_bytes), false) orelse return null;
            var img: Image = .{ .buf = m.buf, .width = width, .height = height, .stride = pitch, .format = .d24s8, .own = true, .pooled = m.pooled, .layout = layout, .depth_float = true, .s8_at = @intCast(bytes) };
            // (in VRAM, as the colour targets are: Superposition's 8192 x
            // 8192 sun shadow map, 320 MB with its stencil, was drawn,
            // cleared (54 ms a clear) and sampled across the bus in system
            // memory)
            e.toVram(&img);
            return img;
        }
        const m = e.allocBytes(@intCast(bytes), true) orelse return null;
        var img: Image = .{ .buf = m.buf, .width = width, .height = height, .stride = pitch, .format = .d24s8, .own = true, .pooled = m.pooled, .layout = layout };
        e.toVram(&img);
        return img;
    }

    /// A colour image block linear from the start (32-bit texels: RGBA8,
    /// BGRA8; Turing2D's GOBs, as the RTX's 3D engine and its texture
    /// units take them), for a render target the GPU draws: the compute
    /// raster writes it (raster.colourBlWord), fills, reads and texture
    /// sampling read it in place, and the 3D engine may draw into it with
    /// a depth target beside it (it refuses depth beside rows:
    /// RT_LINEAR_WITH_ZETA). Null for another format or with no memory.
    /// Not for an image an outside reader takes as rows (a window's, a
    /// dma-buf's without a block-linear modifier).
    pub fn newBlockImage(e: *Engine, width: u32, height: u32, format: Format) ?Image {
        if (width == 0 or height == 0 or !format.targetable()) return null;
        const swizzle = e.blockSwizzle(format) orelse return null;
        // (rows on 128 bytes and the image on a page, as the 3D engine's
        // targets must be: whole GOBs, a GOB's 512 bytes aligned)
        const pitch = std.mem.alignForward(u32, width * format.bytes(), 128);
        var gobs: u3 = 0;
        while (gobs < 4 and (@as(u32, 8) << gobs) < height) gobs += 1;
        const bytes = blocklinear.planeBytes(pitch, height, gobs);
        const m = e.allocBytes(@intCast(bytes), false) orelse return null;
        return .{ .buf = m.buf, .width = width, .height = height, .stride = pitch, .format = format, .own = true, .pooled = m.pooled, .layout = .{ .block = true, .swizzle = swizzle, .gobs_log2 = gobs } };
    }

    /// The GOBs a block-linear colour image of `format` is in, as the GPU's
    /// 3D engine draws it (Image.blockFits): 32-bit texels in Turing2D's;
    /// on Blackwell (sm_120) 8- and 16-bit texels in Blackwell8's and
    /// Blackwell16's, as its stencil plane (s8Layout) and NVDEC's planes;
    /// null: none here (another GPU's 8- and 16-bit texels).
    pub fn blockSwizzle(e: *const Engine, format: Format) ?blocklinear.Swizzle {
        const blackwell = e.dev != null and e.dev.?.caps.target == .sm_120;
        return switch (format.bytes()) {
            4, 8, 16 => .turing2d,
            2 => if (blackwell) .blackwell16 else null,
            1 => if (blackwell) .blackwell8 else null,
            else => null,
        };
    }

    /// Whether `img` is a GL colour image promote() would move: the 3D
    /// engine on with Config.block_targets, 32-bit colour in rows, made by
    /// the engine, not shared (no EGLImage, dma-buf or texture view names
    /// it: exported images stay rows), one level, one sample, and never
    /// moved back to rows before.
    pub fn promotable(e: *const Engine, img: *const Image) bool {
        return e.promoteWhyNot(img, "") == null;
    }

    /// Why a colour image is not one promote makes block linear, after
    /// `pre` (the draw's whole reason to stay on the compute kernels, for
    /// sayCompute: a constant string a reason), or null.
    pub fn promoteWhyNot(e: *const Engine, img: *const Image, comptime pre: []const u8) ?[]const u8 {
        if (!e.block_targets or !e.onGpu()) return pre ++ "block-linear targets off (GALAXY_GL_BLOCK=0, or no GPU)";
        if (!img.live() or !img.own or img.share != null) return pre ++ "an image the engine does not own alone (shared, imported, or a view)";
        if (!img.format.targetable() or e.blockSwizzle(img.format) == null) return pre ++ "a format with no block-linear GOBs here (only RGBA8, BGRA8, the float targets, and on Blackwell R8 and RG8)";
        if (img.no_block) return pre ++ "moved back to rows for good (an op that takes rows alone was done on it)";
        if (img.levels != 1) return pre ++ "an image with mipmap levels";
        if (img.layered) return pre ++ "a layered texture (its other layers share the memory)";
        if (img.samples != 1) return pre ++ "multisampled";
        if (img.pooled) return pre ++ "in the pool (not GPU memory of its own)";
        if (img.depth_float or !img.layout.linear()) return pre ++ "a depth image, or already another layout";
        return null;
    }

    /// A GL render target made block linear in place (Turing2D's GOBs, as
    /// newBlockImage's), so the 3D engine may draw depth- and
    /// stencil-tested draws into it: its pixels copied on the GPU (the copy
    /// kernel reads and writes either layout), the old memory freed once
    /// the batches using it are done. Once only: an image moved back to
    /// rows (toRows) stays rows. False: not one to move (promotable), or no
    /// GPU memory for it.
    pub fn promote(e: *Engine, img: *Image) bool {
        if (!e.promotable(img)) return false;
        var blk = e.newBlockImage(img.width, img.height, img.format) orelse return false;
        if (blk.pooled or !e.gpuUsable(img)) {
            e.freeImage(&blk);
            return false;
        }
        e.moveVram(img, &blk);
        blk.top_down = img.top_down;
        blk.no_alpha = img.no_alpha;
        e.copy(img, 0, 0, &blk, 0, 0, img.width, img.height);
        e.dropMemory(img);
        img.buf = blk.buf;
        img.host = blk.host;
        img.vram = blk.vram;
        img.stride = blk.stride;
        img.layout = blk.layout;
        img.track = blk.track;
        e.stats.promoted += 1;
        if (!e.said_promote) {
            e.said_promote = true;
            report.say(.pipeline, "GL render targets of depth- and stencil-tested draws made block linear (once each, in place): the 3D engine draws them with a float depth image (GALAXY_GL_BLOCK=0: rows)", .{});
        }
        return true;
    }

    /// A block-linear GL colour image back to rows, in place, for an op
    /// that takes rows alone (`why`: said once a reason): its pixels
    /// copied, and marked never to be made block linear again (no image
    /// moves between layouts frame after frame). True when it is rows
    /// (already, or now); false: no memory to move it.
    pub fn toRows(e: *Engine, img: *Image, why: []const u8) bool {
        if (!img.layout.block or !img.format.targetable() or img.depth_float) return true;
        // (memory others name too: an imported block-linear dma-buf; its
        // readers take its layout from the modifier)
        if (img.share != null or img.layered) return false;
        var rows = e.allocImage(img.width, img.height, img.format, true) orelse return false;
        e.moveVram(img, &rows);
        rows.top_down = img.top_down;
        rows.no_alpha = img.no_alpha;
        e.copy(img, 0, 0, &rows, 0, 0, img.width, img.height);
        e.dropMemory(img);
        img.buf = rows.buf;
        img.host = rows.host;
        img.vram = rows.vram;
        img.stride = rows.stride;
        img.pooled = rows.pooled;
        img.layout = .{};
        img.track = rows.track;
        img.no_block = true;
        e.stats.demoted += 1;
        e.sayRows(why);
        return true;
    }

    /// The image `img` moves into (promote, toRows: `fresh`, just made, its
    /// pixels about to be copied from img on the GPU) in VRAM too, where
    /// img is: render targets were made block linear in system memory at
    /// their first depth-tested draw, and every full-screen pass of
    /// Unigine Superposition's then read and wrote its G-buffer across the
    /// bus (a pass 24 ms on the RTX). Its shadow, never written, is not
    /// taken up to VRAM: the copy writes all of it.
    fn moveVram(e: *Engine, img: *const Image, fresh: *Image) void {
        if (img.vram == null) return;
        e.toVram(fresh);
        if (fresh.vram == null) return;
        fresh.track.dirty_lo = 0;
        fresh.track.dirty_hi = 0;
    }

    /// An image's memory (VRAM and its shadow, or its one buffer) freed
    /// once the batches using it are done: promote's and toRows' old
    /// memory, the image taking the new.
    fn dropMemory(e: *Engine, img: *Image) void {
        if (img.vram) |v| {
            e.freeBytes(v, false, img.lastBatch());
            e.freeBytes(img.host, false, img.lastBatch());
            e.vram_count -|= 1;
        } else e.freeBytes(img.buf, img.pooled, img.lastBatch());
        img.vram = null;
        img.host = .{};
    }

    fn sayRows(e: *Engine, why: []const u8) void {
        for (&e.said_rows) |*s| {
            if (s.len != 0 and s.ptr == why.ptr) return;
            if (s.len == 0) {
                s.* = why;
                report.say(.pipeline, "a block-linear render target moved back to rows, once and for good: {s}", .{why});
                return;
            }
        }
    }

    /// Exported images need a whole backing buffer for the dma-buf.
    pub fn newWindowImage(e: *Engine, width: u32, height: u32, format: Format) ?Image {
        return e.allocImage(width, height, format, false);
    }

    fn allocImage(e: *Engine, width: u32, height: u32, format: Format, shareable: bool) ?Image {
        if (width == 0 or height == 0) return null;
        // (rows 128 bytes apart where the 3D engine may draw into it)
        const stride = std.mem.alignForward(u32, width * format.bytes(), if (e.graphics and format.targetable()) 128 else e.rowAlign());
        const m = e.allocBytes(@as(usize, stride) * height, shareable) orelse return null;
        return .{ .buf = m.buf, .width = width, .height = height, .stride = stride, .format = format, .own = true, .pooled = m.pooled, .row_align = e.rowAlign() };
    }

    /// The image's memory goes back (after the GPU is done with it), if it
    /// is the engine's; the image is empty after.
    pub fn freeImage(e: *Engine, img: *Image) void {
        if (img.share) |sh| {
            sh.refs -= 1;
            if (sh.refs == 0) {
                if (sh.external != null) e.settle(img);
                e.freeBytes(sh.buf, sh.pooled, sh.track.last);
                if (sh.external) |external| {
                    sh.external = null;
                    external.release(external.context);
                }
            }
        } else if (img.own and img.vram != null) {
            e.freeBytes(img.vram.?, false, img.track.last);
            e.freeBytes(img.host, false, img.track.last);
            e.vram_count -|= 1;
        } else if (img.own and img.buf.cpu.len != 0) e.freeBytes(img.buf, img.pooled, img.track.last);
        img.* = .{};
    }

    /// The image's memory as a GPU buffer of its own, from its byte 0,
    /// `sh` holding it and the image its first name: an EGLImage made of
    /// a GL texture (EGL_KHR_gl_texture_2D_image), whose dma-buf is the
    /// whole buffer. Memory in a slab (others' images beside it) or in the
    /// CPU pool moves first, its bytes copied. False: no GPU buffer for it.
    pub fn shareOwn(e: *Engine, img: *Image, sh: *Shared) bool {
        std.debug.assert(img.share == null and img.own);
        // (a dma-buf's readers take rows: exported images stay rows)
        if (img.layout.block and img.format.renderable() and !e.toRows(img, "exported (an EGLImage of a GL texture)")) return false;
        e.fromVram(img);
        if (img.pooled or e.slabOf(img.buf) != null) {
            const n = img.buf.cpu.len;
            const m = e.allocBytes(n, false) orelse return false;
            if (m.pooled) {
                e.pool.free(m.buf.cpu);
                return false;
            }
            var moved = img.*;
            moved.buf = m.buf;
            moved.pooled = false;
            moved.track = .{};
            @memcpy(moved.buf.cpu[0..n], e.hostView(img, 0, n));
            e.toDevice(&moved, 0, n);
            e.freeBytes(img.buf, img.pooled, img.track.last);
            img.* = moved;
        }
        sh.* = .{ .refs = 1, .buf = img.buf, .track = img.track };
        img.share = sh;
        return true;
    }

    /// An image of `levels` mipmap levels (one buffer, level after level),
    /// or null when there is no memory for it.
    pub fn newImageChain(e: *Engine, width: u32, height: u32, format: Format, levels: u32) ?Image {
        if (width == 0 or height == 0 or levels == 0 or levels > MAX_LEVELS) return null;
        var img = Image{ .width = width, .height = height, .format = format, .levels = @intCast(levels), .row_align = e.rowAlign() };
        // (level 0 rows 128 bytes apart where the 3D engine may draw into it)
        img.stride = std.mem.alignForward(u32, width * format.bytes(), if (e.graphics and format.targetable()) 128 else img.row_align);
        var at: usize = 0;
        for (0..levels) |l| {
            img.level_at[l] = @intCast(at);
            at += @as(usize, img.levelStride(@intCast(l))) * img.levelHeight(@intCast(l));
        }
        const m = e.allocBytes(at, true) orelse return null;
        img.buf = m.buf;
        img.own = true;
        img.pooled = m.pooled;
        e.toVram(&img);
        return img;
    }

    /// Levels base + 1 .. last of img made from the one before each (2 x 2
    /// texels averaged, rounded; an odd edge's last texel taken twice):
    /// glGenerateMipmap, for 1-, 2- and 4-byte unorm images. On the GPU, or
    /// the same kernel on the CPU.
    pub fn mipmap(e: *Engine, img: *Image, base: u32, last: u32) bool {
        return e.mipmapLayers(img, base, last, 1, false);
    }

    pub fn mipmapLayers(e: *Engine, img: *Image, base: u32, last: u32, base_layers: u32, volume: bool) bool {
        if (img.layout.block and img.format.renderable() and !e.toRows(img, "glGenerateMipmap")) return false;
        var layers = base_layers;
        var l = base;
        while (l < last) : (l += 1) {
            const dst_layers = if (volume) @max(layers / 2, 1) else layers;
            const p = [_]u32{
                img.level_at[l],     img.levelWidth(l),     img.levelHeight(l),     img.levelStride(l),
                img.level_at[l + 1], img.levelWidth(l + 1), img.levelHeight(l + 1), img.levelStride(l + 1),
                img.format.bytes(),  layers,                @intFromBool(volume),
            };
            layers = dst_layers;
            const groups = [3]u32{ divUp(img.levelWidth(l + 1), GROUP), img.levelHeight(l + 1), dst_layers };
            const regs = [_]Region{.{ .img = img, .off = img.level_at[l + 1], .len = @as(usize, img.levelStride(l + 1)) * img.levelHeight(l + 1) * dst_layers, .stride = img.levelStride(l + 1) }};
            var checking = false;
            if (e.gpuUsable(img)) checking = e.checkFirst(.mip, @as(u64, img.levelWidth(l + 1)) * img.levelHeight(l + 1), &regs);
            if (e.gpuUsable(img)) {
                const bufs = [_]*Image{img};
                e.recordProg(&e.progs[@backingInt(Prog.mip)], groups, &bufs, 1, &p, null);
                if (!checking) continue;
                checking = e.checkSwap(&regs);
            }
            const done = cpu: {
                if (e.cpu_work.len == 0) break :cpu false;
                e.fetchAll(img);
                e.stats.cpu_ops += 1;
                const views = [_][]u8{img.buf.cpu};
                if (!e.runCpu(.mip, undefined, groups, &views, &p)) break :cpu false;
                e.wrote(img, 0, img.buf.cpu.len);
                break :cpu true;
            };
            if (!checking) {
                if (!done) return false;
                continue;
            }
            if (!done) {
                e.checkGiveBack(&regs);
                continue;
            }
            e.checkCompare(&regs, "a mipmap level", "");
        }
        return true;
    }

    /// Storage for a GL buffer object of `bytes` (zeros).
    pub fn newBuffer(e: *Engine, bytes: usize) ?Image {
        const m = e.allocBytes(bytes, true) orelse return null;
        return .{ .buf = m.buf, .width = 0, .height = 0, .own = true, .pooled = m.pooled };
    }

    /// A draw's uniforms as a buffer the GPU reads in the open batch: the
    /// words copied to the uniform ring's next place (not the engine's to
    /// free: freeImage only forgets it), or a buffer of its own where
    /// there is no ring (no GPU, no memory for it, words past a piece).
    fn uniformsFor(e: *Engine, words: []const u32) ?Image {
        const bytes = @max(words.len * 4, 16);
        if (e.onGpu() and bytes <= UNI_CHUNK) if (e.uniRing(bytes)) |at| {
            const ring = e.uni_ring;
            @memcpy(ring.cpu[at..][0 .. words.len * 4], std.mem.sliceAsBytes(words));
            e.dev.?.toDevice(ring, at, bytes);
            return .{ .buf = .{ .gpu = ring.gpu + at, .cpu = ring.cpu[at..][0..bytes], .bytes = bytes, .handle = ring.handle, .kind = ring.kind } };
        };
        var uni = e.newBuffer(bytes) orelse return null;
        e.writeBytes(&uni, 0, std.mem.sliceAsBytes(words));
        return uni;
    }

    /// `bytes` of a draw's records for the GPU to write and read in the
    /// open batch (their contents whatever was there): past scratch_min, a
    /// place in the scratch ring (not the engine's to free: freeImage only
    /// forgets it); else, or with no GPU, no memory for the ring or more
    /// than half the ring, a buffer of its own (slab memory when small).
    fn scratchFor(e: *Engine, bytes: usize) ?Image {
        const n = @max(std.mem.alignForward(usize, bytes, 4), 16);
        if (e.onGpu() and n > e.scratch_min and n <= e.scratch_len / 2) if (e.scratchRing(n)) |at| {
            const ring = e.scratch_ring;
            return .{ .buf = .{ .gpu = ring.gpu + at, .cpu = ring.cpu[at..][0..n], .bytes = n, .handle = ring.handle, .kind = ring.kind } };
        };
        return e.newBuffer(bytes);
    }

    /// Room for `bytes` in the scratch ring (made at its first use), as
    /// uniRing's in the uniform ring.
    fn scratchRing(e: *Engine, bytes: usize) ?usize {
        const len = e.scratch_len;
        if (e.scratch_ring.cpu.len == 0) {
            const b = e.dev.?.alloc(len, .host) catch {
                // (no memory for it: none from now on)
                e.scratch_len = 0;
                return null;
            };
            if (b.cpu.len < len or b.gpu == 0) {
                e.dev.?.free(b);
                e.scratch_len = 0;
                return null;
            }
            e.scratch_ring = b;
            e.scratch_at = 0;
            e.scratch_chunk = @splat(0);
        }
        var at = std.mem.alignForward(usize, e.scratch_at, SCRATCH_ALIGN);
        if (at + bytes > len) at = 0;
        const first = at / SCRATCH_CHUNK;
        const last = (at + bytes - 1) / SCRATCH_CHUNK;
        // (the piece the last records went into: the open batch's already)
        const now = if (e.scratch_at == 0 or at == 0) SCRATCH_CHUNKS else (e.scratch_at - 1) / SCRATCH_CHUNK;
        for (first..last + 1) |c| {
            if (c != now) {
                const b = e.scratch_chunk[c];
                if (b == e.batch) e.flush();
                if (b != 0 and b > e.done_upto) {
                    e.wait_why = .scratch;
                    e.waitBatch(b);
                }
                if (!e.onGpu()) return null;
            }
            e.scratch_chunk[c] = e.batch;
        }
        e.scratch_at = at + bytes;
        e.stats.scratch_bytes += bytes;
        return at;
    }

    /// Room for `bytes` in the uniform ring (made at its first use): their
    /// offset, the pieces they are in free of batches in flight (waited
    /// for: a lap of the ring is thousands of draws) and now the open
    /// batch's. Null: no ring.
    fn uniRing(e: *Engine, bytes: usize) ?usize {
        if (e.uni_ring.cpu.len == 0) {
            const b = e.dev.?.alloc(UNI_RING_BYTES, .host) catch return null;
            if (b.cpu.len < UNI_RING_BYTES or b.gpu == 0) {
                e.dev.?.free(b);
                return null;
            }
            e.uni_ring = b;
            e.uni_at = 0;
            e.uni_chunk = @splat(0);
        }
        var at = std.mem.alignForward(usize, e.uni_at, UNI_ALIGN);
        if (at + bytes > UNI_RING_BYTES) at = 0;
        const first = at / UNI_CHUNK;
        const last = (at + bytes - 1) / UNI_CHUNK;
        // (the piece the last uniforms went into: waited for when the ring
        // came into it, its bytes past them a lap old)
        const now = if (e.uni_at == 0 or at == 0) UNI_CHUNKS else (e.uni_at - 1) / UNI_CHUNK;
        for (first..last + 1) |c| {
            if (c != now) {
                const b = e.uni_chunk[c];
                // (the open batch itself a lap ago: one batch went round
                // the whole ring)
                if (b == e.batch) e.flush();
                if (b != 0 and b > e.done_upto) {
                    e.wait_why = .uniforms;
                    e.waitBatch(b);
                }
                if (!e.onGpu()) return null;
            }
            e.uni_chunk[c] = e.batch;
        }
        e.uni_at = at + bytes;
        return at;
    }

    // ── Batches ────────────────────────────────────────────────────────────

    /// Run what is recorded (it goes on while the CPU does).
    pub fn flush(e: *Engine) void {
        if (e.n_ops == 0) return;
        const d = e.dev.?;
        const n = e.n_ops;
        e.n_ops = 0;
        e.n_gfx = 0;
        const sum = &e.sums[e.batch % RING];
        sum.* = .{};
        for (e.ops[0..n]) |op| sum.add(op.prog, op.groups, 1);
        if (e.gpu_prof != null and !e.gpu_prof_on) e.gpu_prof_on = d.profile(true);
        if (e.gpu_prof == null and e.gpu_prof_on) {
            _ = d.profile(false);
            e.gpu_prof_on = false;
        }
        const blocked = d.busy().blocked;
        const t0 = report.nowUs();
        const f = d.run(e.ops[0..n]) catch |err| {
            e.loseGpu(err);
            // (the batch again, on the CPU: nothing it did is lost)
            for (e.op_cpu[0..n]) |op| {
                if (op) |o| e.cpuDo(o);
            }
            return;
        };
        const dt = report.nowUs() -| t0;
        e.stats.run_us += dt;
        const bz = d.busy();
        if (bz.blocked != blocked) e.stats.run_blocked_us += dt;
        e.stats.gpu_us = bz.gpu_ns / 1000;
        e.fences[e.batch % RING] = f;
        e.ran = e.batch;
        e.batch += 1;
        e.stats.batches += 1;
        e.reap(false);
        if (e.gpu_prof) |cb| if (e.gpu_prof_on) {
            e.waitBatch(e.ran);
            var ns: [MAX_OPS]u64 = undefined;
            const got = d.dispatchNs(ns[0..n]);
            var prev: u64 = 0;
            for (ns[0..got], e.op_tag[0..got]) |t, tag| {
                cb(tag, t -| prev);
                prev = @max(prev, t);
            }
        };
    }

    /// Run what is recorded and wait until the GPU is done.
    pub fn finish(e: *Engine) void {
        e.flush();
        e.waitBatch(e.ran);
        e.reap(false);
    }

    fn loseGpu(e: *Engine, err: anyerror) void {
        if (!e.lost) {
            report.say(.lost, "the GPU is lost ({s}): {s}, and GL reports a reset", .{ @errorName(err), if (e.cpu_work.len != 0) "drawing goes on on the CPU" else "nothing more is drawn" });
            e.sayInFlight();
        }
        e.lost = true;
        if (e.why == null) e.why = err;
        e.n_ops = 0;
        e.n_gfx = 0;
    }

    /// What was on the GPU when it was lost: the programs of the batches run
    /// and not known done (a fault or hang is in one of them), largest grid
    /// first, each with its dispatches, its code's GPU address and size,
    /// its registers and shared memory. The address is what a GPU fault's
    /// program counter falls in; the size and registers say which shader
    /// it is (gfxapi's WebRender test prints them for every variant).
    /// Legion 1110u: an Xid 13 on ~28 SMs in one of Firefox's launches,
    /// and nothing said which kernel it was.
    fn sayInFlight(e: *Engine) void {
        if (e.ran <= e.done_upto) return;
        const first = @max(e.done_upto + 1, e.ran -| (RING - 1));
        var all: BatchSum = .{};
        var b = first;
        while (b <= e.ran) : (b += 1) {
            const s = &e.sums[b % RING];
            for (s.progs[0..s.n]) |p| all.add(p.prog, .{ p.groups, 1, 1 }, p.count);
            all.more +|= s.more;
        }
        // largest grid first
        var order: [SUM_PROGS]u8 = undefined;
        for (0..all.n) |i| order[i] = @intCast(i);
        var i: usize = 1;
        while (i < all.n) : (i += 1) {
            var j = i;
            while (j > 0 and all.progs[order[j]].groups > all.progs[order[j - 1]].groups) : (j -= 1) {
                std.mem.swap(u8, &order[j], &order[j - 1]);
            }
        }
        var line: [520]u8 = undefined;
        var len: usize = 0;
        for (order[0..all.n], 0..) |k, n| {
            const p = all.progs[k];
            const name = if (p.prog.label.len != 0) p.prog.label else "a kernel";
            const part = std.fmt.bufPrint(line[len..], "{s}{s} x{d} at 0x{x} ({d} B, {d} regs, {d} B shared, up to {d} groups)", .{ if (n == 0) "" else "; ", name, p.count, p.prog.code.gpu, p.prog.bin.code.len, p.prog.bin.regs, p.prog.bin.shared_bytes, p.groups }) catch {
                all.more +|= @intCast(all.n - n);
                break;
            };
            len += part.len;
        }
        report.say(.in_flight, "on the GPU then ({d} batch{s} not known done): {s}{s}", .{ e.ran - first + 1, if (e.ran == first) "" else "es", line[0..len], if (all.more != 0) " (and more)" else "" });
    }

    /// done_upto moved to the last batch run, if its fence is done.
    fn poll(e: *Engine) void {
        if (!e.onGpu() or e.done_upto >= e.ran) return;
        if (e.dev.?.done(e.fences[e.ran % RING])) e.done_upto = e.ran;
    }

    /// The CPU waits until batch `b` is done (the GPU's batches finish in
    /// order: a later fence covers an earlier one).
    fn waitBatch(e: *Engine, b: u64) void {
        _ = e.waitBatchFor(b, TIMEOUT_US, true);
    }

    /// waitBatch with a timeout of the caller's: false when it ran out
    /// (the GPU called lost only with `lose_on_timeout`; a fence's client
    /// wait may simply give up).
    fn waitBatchFor(e: *Engine, b: u64, timeout_us: u64, lose_on_timeout: bool) bool {
        const why = @intFromEnum(e.wait_why);
        e.wait_why = .other;
        if (b == 0 or !e.onGpu()) return true;
        if (b >= e.batch) e.flush();
        if (!e.onGpu() or b <= e.done_upto) return true;
        const upto = if (e.ran - b >= RING) e.ran else b;
        e.stats.waits += 1;
        e.stats.wait_n[why] += 1;
        const began = report.nowUs();
        defer {
            const took = report.nowUs() -| began;
            e.stats.wait_us += took;
            e.stats.wait_why_us[why] += took;
        }
        const fence = e.fences[upto % RING];
        e.dev.?.wait(fence, timeout_us) catch |err| {
            if (err == error.Timeout and !lose_on_timeout) return false;
            if (err != error.Timeout or timeout_us >= LOST_US) {
                e.loseGpu(err);
                return true;
            }
            // A GPU still busy is not a lost one: the kernel says when the
            // GPU hangs (its fence not moving), and the wait ends in
            // DeviceLost then. The Surface's 11-09 boot: Firefox's first
            // WebRender frame ran past 2 s while the desktop's frames shared
            // the Adreno, and the app was sent to the CPU, where its new
            // windows could not be shown.
            report.say(.slow, "a batch of the GPU's has run {d} s: waiting for it, up to {d} s", .{ timeout_us / 1_000_000, LOST_US / 1_000_000 });
            const t0 = monoUs();
            e.dev.?.wait(fence, LOST_US - timeout_us) catch |err2| {
                e.loseGpu(err2);
                return true;
            };
            report.say(.slow, "that batch was done {d} ms later", .{(monoUs() - t0) / 1000});
        };
        e.done_upto = upto;
        return true;
    }

    // ── Fences (EGL's sync objects) ────────────────────────────────────────

    /// A point after all the work recorded so far, which is run now: what
    /// a fence waits for.
    pub fn mark(e: *Engine) u64 {
        e.flush();
        return e.ran;
    }

    /// Whether the work before mark `m` is done (without waiting).
    pub fn markDone(e: *Engine, m: u64) bool {
        if (!e.onGpu() or m <= e.done_upto) return true;
        if (m > e.ran) return false;
        // (a mark older than the ring: the newest fence stands for it)
        const upto = if (e.ran - m >= RING) e.ran else m;
        if (!e.dev.?.done(e.fences[upto % RING])) return false;
        e.done_upto = @max(e.done_upto, upto);
        return true;
    }

    /// The CPU waits for mark `m`, up to timeout_us: false when it ran out.
    pub fn waitMark(e: *Engine, m: u64, timeout_us: u64) bool {
        if (e.markDone(m)) return true;
        if (timeout_us == 0) return false;
        return e.waitBatchFor(m, timeout_us, false);
    }

    /// The CPU may touch img: no batch in flight uses it.
    fn settle(e: *Engine, img: *Image) void {
        const l = img.lastBatch();
        if (l > e.done_upto) {
            e.wait_why = .settle;
            e.waitBatch(l);
        }
    }

    fn gpuUsable(e: *const Engine, img: *const Image) bool {
        return e.onGpu() and !img.pooled and img.buf.gpu != 0;
    }

    /// Room for one more op in the open batch.
    fn room(e: *Engine) void {
        if (e.n_ops == MAX_OPS) e.flush();
    }

    fn record(e: *Engine, prog: Prog, groups: [3]u32, bufs: []const *Image, params: []const u32, cpu: CpuOp) void {
        e.recordProg(&e.progs[@backingInt(prog)], groups, bufs, @as(u32, 1) << @intCast(bufs.len - 1), params, cpu);
    }

    /// A dispatch of `prog` in the open batch; `writes`: the bindings it
    /// writes (bit i, binding i).
    fn recordProg(e: *Engine, prog: *const gpu.Program, groups: [3]u32, bufs: []const *Image, writes: u32, params: []const u32, cpu: ?CpuOp) void {
        for (bufs) |img| e.vramIn(img);
        e.room();
        const i = e.n_ops;
        for (bufs, 0..) |img, j| {
            e.op_bufs[i][j] = img.buf;
            img.trk().last = e.batch;
            if (writes & (@as(u32, 1) << @intCast(j)) != 0) gpuWrites(img);
        }
        @memcpy(e.op_params[i][0..params.len], params);
        e.ops[i] = .{ .prog = prog, .groups = groups, .buffers = e.op_bufs[i][0..bufs.len], .params = e.op_params[i][0..params.len] };
        e.op_tag[i] = e.tag;
        e.op_cpu[i] = cpu;
        e.n_ops += 1;
        e.stats.dispatches += 1;
    }

    // ── Compute (Direct3D's compute shaders) ───────────────────────────────

    /// A compute dispatch's kernel, built by the engine's user (a Direct3D
    /// compute shader, gfxapi.dxbc_gen.compute): `build` emits it into the
    /// kernel it is given (its bindings: 0 the uniform words, then a
    /// dispatch's `bufs` in order), workgroup `group`. Compiled and loaded
    /// on the GPU at its first dispatch (`unloadCompute` lets it go); on
    /// the CPU it is built for each dispatch.
    pub fn dispatch(e: *Engine, c: *Compute, groups: [3]u32, bufs: []const *Image, writes: u32, words: []const u32) bool {
        if (groups[0] == 0 or groups[1] == 0 or groups[2] == 0) return true;
        if (bufs.len + 1 > MAX_BIND) return false;
        var uni = e.uniformsFor(words) orelse return false;
        defer e.freeImage(&uni);
        var all: [MAX_BIND]*Image = undefined;
        all[0] = &uni;
        for (bufs, 1..) |img, j| all[j] = img;
        const bs = all[0 .. bufs.len + 1];
        const on_gpu = blk: {
            if (!e.onGpu() or c.refused_by == @as(?*anyopaque, e)) break :blk false;
            for (bs) |img| {
                if (!e.gpuUsable(img)) break :blk false;
            }
            break :blk e.loadCompute(c);
        };
        if (on_gpu) {
            e.recordProg(&c.prog.?, groups, bs, writes << 1, &.{}, null);
            e.stats.computes += 1;
            return true;
        }
        // (on the CPU: the work before it done, every binding's bytes here)
        e.wait_why = .cpu;
        e.finish();
        var views: [MAX_BIND][]u8 = undefined;
        for (bs, 0..) |img, j| {
            e.fetchAll(img);
            views[j] = img.buf.cpu;
        }
        var k = kir.Kernel.init(.{ .insts = &e.kir_insts, .tys = &e.kir_tys }, c.name, c.group);
        if (!c.build(c.ctx, &k)) return false;
        k.finish() catch |err| {
            e.why_pipe = err;
            report.say(.pipeline, "a compute kernel does not build ({s}): its dispatches are dropped", .{@errorName(err)});
            return false;
        };
        var w = gpu.Work.init(e.cpu_work);
        var trap: gpu.interp.Trap = .{};
        var stats: gpu.interp.Stats = .{};
        gpu.interp.run(.{
            .code = k.code(),
            .regs = k.nv,
            .group = k.group,
            .shared_bytes = k.shared_bytes,
            .groups = groups,
            .bindings = views[0..bs.len],
            .params = &.{},
        }, gpu.interp_caps, &w, &trap, &stats) catch |err| {
            e.why_pipe = err;
            e.trap = trap;
            report.say(.pipeline, "a compute kernel stopped on the CPU ({s} at {d}): the dispatch is dropped", .{ @errorName(err), trap.pc });
            return false;
        };
        for (bufs, 0..) |img, j| {
            if (writes & (@as(u32, 1) << @intCast(j)) != 0) e.wrote(img, 0, img.buf.cpu.len);
        }
        return true;
    }

    /// A compute kernel compiled and loaded on the GPU (once). False: it
    /// does not compile or load (said once; its dispatches run on the CPU).
    fn loadCompute(e: *Engine, c: *Compute) bool {
        if (c.owner == @as(?*anyopaque, e) and c.prog != null) return true;
        const d = e.dev.?;
        var k = kir.Kernel.init(.{ .insts = &e.kir_insts, .tys = &e.kir_tys }, c.name, c.group);
        const result: anyerror!gpu.Program = blk: {
            if (!c.build(c.ctx, &k)) break :blk error.BadProgram;
            k.finish() catch |err| break :blk err;
            var w = gpu.Work.init(e.work);
            const bin = e.compiler(&k, d.caps, &w, &e.pcode) catch |err| break :blk err;
            break :blk d.load(&bin);
        };
        c.prog = result catch |err| {
            e.why_pipe = err;
            c.refused_by = e;
            report.say(.pipeline, "a compute kernel does not compile or load for the GPU ({s}{s}{s}): its dispatches run on the CPU", .{ @errorName(err), if (badWhy(err).len != 0) ": " else "", badWhy(err) });
            return false;
        };
        c.prog.?.label = c.name;
        c.owner = e;
        return true;
    }

    /// A compute kernel's GPU program let go (after the work using it).
    pub fn unloadCompute(e: *Engine, c: *Compute) void {
        if (c.owner == @as(?*anyopaque, e)) if (c.prog) |*p| {
            if (!e.lost) {
                e.wait_why = .unload;
                e.finish();
                e.dev.?.unload(p);
            }
        };
        c.prog = null;
        c.owner = null;
        c.refused_by = null;
    }

    // ── Checks (GALAXY_GL_CHECK) ───────────────────────────────────────────

    /// What an op writes: bytes [off, off + len) of img, rows of `stride`.
    const Region = struct { img: *Image, off: usize, len: usize, stride: u32 };

    /// The memory rows of GL rows y0 .. y1 of img (flipped in a top-down
    /// image), whole.
    fn rowsOf(img: *Image, y0: u32, y1: u32) Region {
        // (block linear: rows are not runs of bytes; the whole image)
        if (img.layout.block) return .{ .img = img, .off = 0, .len = img.buf.cpu.len, .stride = img.stride };
        const a = img.rowOf(y0);
        const b = img.rowOf(y1 - 1);
        const lo = @min(a, b);
        const hi = @max(a, b) + 1;
        return .{ .img = img, .off = @as(usize, lo) * img.stride, .len = @as(usize, hi - lo) * img.stride, .stride = img.stride };
    }

    fn regionBytes(regs: []const Region) usize {
        var n: usize = 0;
        for (regs) |rg| n += rg.len;
        return n;
    }

    /// Whether an op writing `px` pixels, by a kernel checked `n` times so
    /// far, is checked.
    fn wantCheck(e: *const Engine, n: u8, px: u64) bool {
        return e.check.mem.len != 0 and e.cpu_work.len != 0 and e.onGpu() and n < e.check.times and px <= e.check.max_px;
    }

    /// Before a checked op: the work before it done, and its regions saved
    /// (check.mem's first part). False: it is not checked (no room, or the
    /// GPU went).
    fn checkSave(e: *Engine, regs: []const Region) bool {
        const half = regionBytes(regs);
        if (2 * half > e.check.mem.len) return false;
        e.finish();
        if (!e.onGpu()) return false;
        var at: usize = 0;
        for (regs) |rg| {
            @memcpy(e.check.mem[at..][0..rg.len], e.hostView(rg.img, rg.off, rg.len));
            at += rg.len;
        }
        return true;
    }

    /// After the op ran on the GPU: its result set aside (after the saved
    /// regions), and the regions put back as they were. False: the GPU
    /// went meanwhile (the regions are put back all the same).
    fn checkSwap(e: *Engine, regs: []const Region) bool {
        e.finish();
        const kept = e.onGpu();
        const half = regionBytes(regs);
        var at: usize = 0;
        for (regs) |rg| {
            const v = e.hostView(rg.img, rg.off, rg.len);
            if (kept) @memcpy(e.check.mem[half + at ..][0..rg.len], v);
            @memcpy(v, e.check.mem[at..][0..rg.len]);
            e.wrote(rg.img, rg.off, rg.len);
            at += rg.len;
        }
        return kept;
    }

    /// The GPU's result back in the regions (the CPU could not do the op:
    /// it stands unchecked).
    fn checkGiveBack(e: *Engine, regs: []const Region) void {
        const half = regionBytes(regs);
        var at: usize = 0;
        for (regs) |rg| {
            @memcpy(e.hostView(rg.img, rg.off, rg.len), e.check.mem[half + at ..][0..rg.len]);
            e.wrote(rg.img, rg.off, rg.len);
            at += rg.len;
        }
    }

    /// After the op ran on the CPU: the GPU's result against the CPU's.
    /// Bytes apart past the tolerance, more than a few: the GPU is lost
    /// (the CPU's result stands). `what` names the op; `more`, what a draw
    /// found of its kernels.
    fn checkCompare(e: *Engine, regs: []const Region, what: []const u8, more: []const u8) void {
        const half = regionBytes(regs);
        var bad: usize = 0;
        var first_reg: usize = 0;
        var first_base: usize = 0;
        var first_at: ?usize = null;
        var base: usize = 0;
        for (regs, 0..) |rg, i| {
            const cpu = rg.img.buf.cpu[rg.off..][0..rg.len];
            const got = e.check.mem[half + base ..][0..rg.len];
            for (cpu, got, 0..) |x, y, k| {
                if (@max(x, y) - @min(x, y) <= e.check.tolerance) continue;
                bad += 1;
                if (first_at == null) {
                    first_reg = i;
                    first_base = base;
                    first_at = k;
                }
            }
            base += rg.len;
        }
        e.stats.checks += 1;
        if (bad <= 16 + half / 1024) {
            report.say(.check, "{s} checked against the CPU: {d} bytes, {s}{s}", .{ what, half, if (bad == 0) "the same" else "the same within rounding", more });
            return;
        }
        const rg = regs[first_reg];
        const bpp = rg.img.format.bytes();
        const k = first_at.?;
        const row = k / rg.stride;
        const px = row * rg.stride + (k % rg.stride) / bpp * bpp;
        const n = @min(bpp, 4);
        report.say(.check, "{s}: the GPU's result differs from the CPU's in {d} of {d} bytes; first at pixel {d} of row {d} (a {d}x{d} image, {d} bytes a pixel): GPU 0x{x:0>8}, CPU 0x{x:0>8}{s}", .{
            what,
            bad,
            half,
            (k % rg.stride) / bpp,
            (rg.off + px) / rg.stride,
            rg.img.width,
            rg.img.height,
            bpp,
            getPixel(e.check.mem[half + first_base + px ..], n),
            getPixel(rg.img.buf.cpu[rg.off + px ..], n),
            more,
        });
        e.stats.check_diffs += 1;
        e.loseGpu(error.GpuDiffersFromCpu);
    }

    /// Words of a draw's records (vertex or triangle) the GPU and the CPU
    /// do not agree on: equal, or both finite floats within 1/1000.
    fn recordsApart(a: []const u8, b: []const u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i + 4 <= a.len) : (i += 4) {
            const x = std.mem.readInt(u32, a[i..][0..4], .little);
            const y = std.mem.readInt(u32, b[i..][0..4], .little);
            if (x == y) continue;
            const fx: f32 = @bitCast(x);
            const fy: f32 = @bitCast(y);
            if (std.math.isFinite(fx) and std.math.isFinite(fy) and @abs(fx - fy) <= 1e-3 * @max(@max(@abs(fx), @abs(fy)), 1e-3)) continue;
            n += 1;
        }
        return n;
    }

    // ── Draws ──────────────────────────────────────────────────────────────

    const Stage = enum(u3) { vertex, setup, raster, bin, blit, mip, stencil, capture };

    fn build(e: *Engine, st: Stage, p: *const raster.Pipeline) kir.Kernel {
        return e.buildFor(st, p, .{}, .triangles);
    }

    /// A kernel of p's for a variant (tiles) or primitives (setup).
    fn buildFor(e: *Engine, st: Stage, p: *const raster.Pipeline, v: raster.Variant, kind: raster.SetupKind) kir.Kernel {
        const s = kir.Storage{ .insts = &e.kir_insts, .tys = &e.kir_tys };
        return switch (st) {
            .vertex => raster.vertexKernel(s, p),
            .setup => raster.setupKernelFor(s, p, kind),
            .raster => raster.rasterKernelFor(s, p, v),
            .stencil => raster.rasterKernelFor(s, p, .{ .stencil = true, .samples = v.samples, .targets = v.targets, .lines = v.lines }),
            .capture => raster.captureKernel(s, p),
            .bin => raster.binKernel(s),
            .blit => blitKernel(s),
            .mip => mipKernel(s),
        };
    }

    /// A pipeline's kernels compiled and loaded on the GPU (nothing to do
    /// on the CPU, which builds them for each draw). False when one does
    /// not compile or load.
    pub fn loadPipeline(e: *Engine, p: *raster.Pipeline) bool {
        if (!e.onGpu() or p.owner == @as(?*anyopaque, e)) return true;
        if (p.refused_by == @as(?*anyopaque, e)) return false;
        const d = e.dev.?;
        for (0..3) |n| {
            var k = e.build(@fromBackingInt(@intCast(n)), p);
            k.finish() catch |err| return e.pipeFailed(p, n, err);
            var w = gpu.Work.init(e.work);
            const bin = e.compiler(&k, d.caps, &w, &e.pcode) catch |err| return e.pipeFailed(p, n, err);
            p.progs[n] = d.load(&bin) catch |err| return e.pipeFailed(p, n, err);
            p.progs[n].?.label = k.name;
        }
        p.owner = e;
        return true;
    }

    fn loadStencil(e: *Engine, p: *raster.Pipeline) bool {
        if (p.progs[3] != null) return true;
        if (p.stencil_refused_by == @as(?*anyopaque, e)) return false;
        var k = e.build(.stencil, p);
        const result: anyerror!gpu.Program = blk: {
            k.finish() catch |err| break :blk err;
            var w = gpu.Work.init(e.work);
            const bin = e.compiler(&k, e.dev.?.caps, &w, &e.pcode) catch |err| break :blk err;
            break :blk e.dev.?.load(&bin);
        };
        p.progs[3] = result catch |err| {
            e.why_pipe = err;
            p.stencil_refused_by = e;
            report.say(.pipeline, "a program's stencil kernel does not compile or load for the GPU ({s}): its stencil draws run on the CPU", .{@errorName(err)});
            return false;
        };
        p.progs[3].?.label = k.name;
        return true;
    }

    /// The program of p's for a setup kind or tile variant past the ones
    /// loadPipeline and loadStencil load (p.more), compiled and loaded at
    /// its first draw; null when the GPU refuses it (its draws run on the
    /// CPU).
    fn loadMore(e: *Engine, p: *raster.Pipeline, st: Stage, v: raster.Variant, kind: raster.SetupKind) ?*gpu.Program {
        if (st == .setup and kind == .triangles) return &p.progs[1].?;
        if (st == .raster and v.key() == (raster.Variant{}).key()) return &p.progs[2].?;
        if (st == .raster and v.key() == (raster.Variant{ .stencil = true }).key()) return if (e.loadStencil(p)) &p.progs[3].? else null;
        const key = if (st == .setup) raster.setupKey(kind) else raster.tileKey(v);
        for (p.more_key[0..p.n_more], 0..) |x, j| {
            if (x == key) return &p.more[j].?;
        }
        for (p.refused_key[0..p.n_refused]) |x| {
            if (x == key) return null;
        }
        const built_at = report.nowUs();
        var k = e.buildFor(st, p, v, kind);
        const result: anyerror!gpu.Program = blk: {
            k.finish() catch |err| break :blk err;
            var w = gpu.Work.init(e.work);
            const bin = e.compiler(&k, e.dev.?.caps, &w, &e.pcode) catch |err| break :blk err;
            break :blk e.dev.?.load(&bin);
        };
        e.stats.variants += 1;
        e.stats.variant_us += report.nowUs() -| built_at;
        const prog = result catch |err| {
            e.why_pipe = err;
            if (p.n_refused < raster.Pipeline.MAX_MORE) {
                p.refused_key[p.n_refused] = key;
                p.n_refused += 1;
            }
            report.say(.pipeline, "a program's {s} kernel does not compile or load for the GPU ({s}): its draws of it run on the CPU", .{ k.name, @errorName(err) });
            return null;
        };
        var slot: usize = p.n_more;
        if (slot == raster.Pipeline.MAX_MORE) {
            // (full: the oldest goes, once no batch runs it)
            e.wait_why = .evict;
            e.finish();
            slot = p.evict;
            p.evict = @intCast((slot + 1) % raster.Pipeline.MAX_MORE);
            if (!e.lost) e.dev.?.unload(&p.more[slot].?);
        } else p.n_more += 1;
        p.more[slot] = prog;
        p.more[slot].?.label = k.name;
        p.more_key[slot] = key;
        return &p.more[slot].?;
    }

    fn loadCapture(e: *Engine, p: *raster.Pipeline) bool {
        if (p.progs[4] != null) return true;
        if (p.capture_refused_by == @as(?*anyopaque, e)) return false;
        var k = e.build(.capture, p);
        const result: anyerror!gpu.Program = blk: {
            k.finish() catch |err| break :blk err;
            var w = gpu.Work.init(e.work);
            const bin = e.compiler(&k, e.dev.?.caps, &w, &e.pcode) catch |err| break :blk err;
            break :blk e.dev.?.load(&bin);
        };
        p.progs[4] = result catch |err| {
            e.why_pipe = err;
            p.capture_refused_by = e;
            report.say(.pipeline, "a program's transform feedback kernel does not compile or load for the GPU ({s}): its captures run on the CPU", .{@errorName(err)});
            return false;
        };
        p.progs[4].?.label = k.name;
        return true;
    }

    /// Transform feedback: the draw's vertices (count of each instance)
    /// through its pipeline's vertex code, the outputs it captures into
    /// `outs` (buffer i from word bases[i]); on the GPU, or the same kernel
    /// on the CPU. False when it could not run.
    pub fn capture(e: *Engine, d: *const raster.Draw, outs: [raster.MAX_CAPTURE_BUFFERS]?*Image, bases: [raster.MAX_CAPTURE_BUFFERS]u32) bool {
        if (d.count == 0 or d.instances == 0) return true;
        if (e.zero.buf.cpu.len == 0) e.zero = e.newBuffer(256) orelse return false;
        const p = d.pipe;
        var uni = e.newBuffer(@max(d.uniforms.len * 4, 16)) orelse return false;
        defer e.freeImage(&uni);
        e.writeBytes(&uni, 0, std.mem.sliceAsBytes(d.uniforms));
        var cp: [MAX_PARAMS]u32 = undefined;
        const params = raster.captureParams(d, bases, &cp);
        const ntex: usize = p.shaders.textures;
        var bs: [MAX_BIND]*Image = undefined;
        var writes: u32 = 0;
        for (outs, 0..) |o, i| {
            bs[i] = o orelse &e.zero;
            if (o != null) writes |= @as(u32, 1) << @intCast(i);
        }
        const B = raster.MAX_CAPTURE_BUFFERS;
        bs[B] = &uni;
        bs[B + 1] = d.index orelse &e.zero;
        for (d.attrs, 0..) |a, j| bs[B + 2 + j] = if (a.buf != null and a.comps != 0) a.buf.? else &e.zero;
        for (0..ntex) |j| bs[B + 2 + raster.MAX_ATTRS + j] = d.textures[j] orelse &e.zero;
        const nbuf: usize = p.shaders.buffers;
        for (0..nbuf) |j| bs[B + 2 + raster.MAX_ATTRS + ntex + j] = d.buffers[j] orelse &e.zero;
        const bl = bs[0 .. B + 2 + raster.MAX_ATTRS + ntex + nbuf];
        const groups = [3]u32{ divUp(d.count, raster.VERTEX_GROUP), d.instances, 1 };
        var on_gpu = e.onGpu() and e.loadPipeline(@constCast(p)) and p.owner == @as(?*anyopaque, e) and e.loadCapture(@constCast(p));
        for (bl) |img| on_gpu = on_gpu and e.gpuUsable(img);
        if (on_gpu) {
            e.recordProg(&p.progs[4].?, groups, bl, writes, params, null);
            return true;
        }
        if (e.cpu_work.len == 0) return false;
        for (bl) |img| e.fetchAll(img);
        e.stats.cpu_ops += 1;
        var views: [MAX_BIND][]u8 = undefined;
        for (bl, 0..) |img, j| views[j] = img.buf.cpu;
        if (!e.runCpu(.capture, p, groups, views[0..bl.len], params)) return false;
        for (outs) |o| {
            if (o) |img| e.wrote(img, 0, img.buf.cpu.len);
        }
        return true;
    }

    fn pipeFailed(e: *Engine, p: *raster.Pipeline, n: usize, err: anyerror) bool {
        e.why_pipe = err;
        p.refused_by = e;
        const stage = [_][]const u8{ "vertex", "setup", "tile" };
        report.say(.pipeline, "a program's {s} kernel does not compile or load for the GPU ({s}): its draws run on the CPU", .{ stage[n], @errorName(err) });
        for (p.progs[0..n]) |*q| {
            if (q.*) |*prog| e.dev.?.unload(prog);
            q.* = null;
        }
        return false;
    }

    pub fn unloadPipeline(e: *Engine, p: *raster.Pipeline) void {
        if (p.gfx_owner == @as(?*anyopaque, e)) {
            e.wait_why = .unload;
            e.finish();
            for (&p.gfx) |*q| {
                if (q.*) |*prog| {
                    if (!e.lost) e.dev.?.unload(prog);
                }
                q.* = null;
            }
            if (p.gfx_soft) |*prog| {
                if (!e.lost) e.dev.?.unload(prog);
            }
            p.gfx_soft = null;
            p.gfx_soft_refused = false;
            p.gfx_owner = null;
        }
        if (p.gfx_refused_by == @as(?*anyopaque, e)) p.gfx_refused_by = null;
        e.forgetCpu(p);
        if (p.owner != @as(?*anyopaque, e)) return;
        e.wait_why = .unload;
        e.finish();
        for (&p.progs) |*q| {
            if (q.*) |*prog| {
                if (!e.lost) e.dev.?.unload(prog);
            }
            q.* = null;
        }
        for (p.more[0..p.n_more]) |*q| {
            if (q.*) |*prog| {
                if (!e.lost) e.dev.?.unload(prog);
            }
            q.* = null;
        }
        p.n_more = 0;
        p.n_refused = 0;
        p.evict = 0;
        p.owner = null;
        p.stencil_refused_by = null;
    }

    // ── The GPU's graphics pipeline (the RTX's 3D engine) ─────────────────

    /// p's two programs for the 3D engine (raster.pixelStage, then
    /// raster.vertexStage storing what the pixel program reads), compiled
    /// and loaded at its first draw there. False when either does not
    /// compile or load (p's draws then stay on the compute kernels).
    fn loadGraphics(e: *Engine, p: *raster.Pipeline) bool {
        if (p.gfx[1] != null) return p.gfx_owner == @as(?*anyopaque, e);
        if (p.gfx_refused_by == @as(?*anyopaque, e)) return false;
        const result: anyerror!void = blk: {
            // (the compiler's large state when the work has room: a
            // Direct3D program's, past the State's limits)
            const K = gpu.nvidia_device.kir_sm120;
            var w = gpu.Work.init(e.work);
            if (w.take(K.LargeState, 1)) |large| break :blk e.loadStages(p, &large[0]);
            const st = &(w.take(K.State, 1) orelse break :blk error.OutOfMemory)[0];
            break :blk e.loadStages(p, st);
        };
        result catch |err| {
            e.why_pipe = err;
            p.gfx_refused_by = e;
            report.say(.pipeline, "a program does not compile or load for the GPU's 3D engine ({s}{s}{s}): its draws stay on the compute kernels", .{ @errorName(err), if (badWhy(err).len != 0) ": " else "", badWhy(err) });
            return false;
        };
        return true;
    }

    /// A BadProgram's reason (the NVIDIA loader's), or "".
    fn badWhy(err: anyerror) []const u8 {
        return if (err == error.BadProgram) gpu.nvidia_device.Adapter.bad_why else "";
    }

    fn uniBank(e: *const Engine) u8 {
        return if (e.cbank) raster.UNI_BINDING else 0xff;
    }

    /// loadGraphics's compiles and loads, with the compiler's state `st`.
    fn loadStages(e: *Engine, p: *raster.Pipeline, st: anytype) anyerror!void {
        const d = e.dev.?;
        const gl = gpu.nvidia_gl;
        const s = kir.Storage{ .insts = &e.kir_insts, .tys = &e.kir_tys };
        st.asm_work.sched = .{};
        var pk = raster.pixelStage(s, p, d.caps.tex and e.tex_unit);
        try pk.finish();
        const pbin = try gl.compileStageBank(&pk, d.caps, st, .pixel, 0, e.uniBank(), &e.pcode);
        const reads = st.io.loads;
        const pprog = try d.load(&pbin);
        st.asm_work.sched = .{};
        var vk = raster.vertexStage(s, p, &reads);
        vk.finish() catch |err| {
            d.unload(&pprog);
            return err;
        };
        const vbin = gl.compileStageBank(&vk, d.caps, st, .vertex, 0, e.uniBank(), &e.pcode) catch |err| {
            d.unload(&pprog);
            return err;
        };
        const vprog = d.load(&vbin) catch |err| {
            d.unload(&pprog);
            return err;
        };
        p.gfx = .{ vprog, pprog };
        p.gfx_owner = e;
        p.gfx[0].?.label = "gl_vertex_stage";
        p.gfx[1].?.label = "gl_pixel_stage";
    }

    /// p's pixel program with every sample in its own code (no texture
    /// unit), for draws whose textures the unit cannot read; made at the
    /// first. Null when it does not compile or load.
    fn softPixel(e: *Engine, p: *raster.Pipeline) ?*const gpu.Program {
        if (p.gfx_soft) |*q| return q;
        if (p.gfx_soft_refused) return null;
        const d = e.dev.?;
        const gl = gpu.nvidia_gl;
        const K = gpu.nvidia_device.kir_sm120;
        const s = kir.Storage{ .insts = &e.kir_insts, .tys = &e.kir_tys };
        var w = gpu.Work.init(e.work);
        const loaded: anyerror!gpu.Program = blk: {
            var pk = raster.pixelStage(s, p, false);
            pk.finish() catch |err| break :blk err;
            if (w.take(K.LargeState, 1)) |large| {
                large[0].asm_work.sched = .{};
                const bin = gl.compileStageBank(&pk, d.caps, &large[0], .pixel, 0, e.uniBank(), &e.pcode) catch |err| break :blk err;
                break :blk d.load(&bin);
            }
            const st = &(w.take(K.State, 1) orelse break :blk error.OutOfMemory)[0];
            st.asm_work.sched = .{};
            const bin = gl.compileStageBank(&pk, d.caps, st, .pixel, 0, e.uniBank(), &e.pcode) catch |err| break :blk err;
            break :blk d.load(&bin);
        };
        p.gfx_soft = loaded catch |err| {
            e.why_pipe = err;
            p.gfx_soft_refused = true;
            return null;
        };
        p.gfx_soft.?.label = "gl_pixel_stage_soft";
        return &p.gfx_soft.?;
    }

    /// The draw on the GPU's 3D engine, or null when it is not one it takes
    /// (the compute kernels draw it). Said once a reason, per engine.
    fn graphicsDraw(e: *Engine, d: *const raster.Draw) ?bool {
        if (!e.graphics or !e.onGpu()) return null;
        e.last_why = "not said (a buffer not usable by the GPU, or no memory)";
        if (e.compute_only) {
            e.stats.compute_draws += 1;
            e.sayCompute("kept there (Engine.compute_only)");
            return null;
        }
        if (raster.stageWhyNot(d)) |why| {
            e.stats.compute_draws += 1;
            e.sayCompute(why);
            return null;
        }
        // (colour targets of both layouts: the 3D engine takes one layout a
        // draw (gobs_log2 is the draw's), so the ones in rows are made block
        // linear, once each and in place, as a depth-tested draw's are
        // (galaxy-pe's and GL's promote): a pass with no depth test into a
        // target an earlier depth-tested pass made block linear, beside one
        // it did not (Unigine's, thousands a frame))
        if (!e.oneLayout(d)) {
            e.stats.compute_draws += 1;
            e.last_why = "colour targets of both layouts, one kept in rows (oneLayout)";
            return null;
        }
        // (the engine refuses a depth target beside a colour target of rows
        // of bytes: its data error RT_LINEAR_WITH_ZETA, the channel lost to
        // Xid 69: the Legion's drawtest, pc-all. A depth or stencil draw
        // goes to it only into block-linear colour (GL's render targets the
        // GPU draws: Engine.newBlockImage), with its depth in the float form
        // the compute raster shares (ZF32 + S8: Image.depth_float); Z24's
        // GOBs are the engine's alone, so a packed depth image's draws stay
        // on the compute kernels, each depth buffer on one path)
        const zimg = d.depth orelse d.stencil;
        if (zimg) |z| {
            if (!d.color_off and !d.color.layout.block) {
                e.stats.compute_draws += 1;
                e.sayCompute(e.promoteWhyNot(d.color, "a depth or stencil image beside a colour image of rows (RT_LINEAR_WITH_ZETA), kept rows: ") orelse "a depth or stencil image beside a colour image of rows (the 3D engine draws depth only into block-linear colour: RT_LINEAR_WITH_ZETA)");
                return null;
            }
            if (!z.depth_float) {
                e.stats.compute_draws += 1;
                e.sayCompute("a packed 24-bit depth image (Config.depth_float off, or not a renderbuffer the engine made): the engine's Z24 GOBs are not the compute raster's");
                return null;
            }
            if (z.buf.gpu % 512 != 0) {
                e.stats.compute_draws += 1;
                e.sayCompute("a depth image not on a GOB (512 bytes)");
                return null;
            }
            // (Turing keeps stencil in the depth's words, S8Z24, with no
            // plane of its own, and ZF32_X24S8 is not modelled: gl3d.whyNot
            // refuses it, which would fail the whole batch)
            if (d.stencil != null and e.dev.?.caps.target == .sm_75) {
                e.stats.compute_draws += 1;
                e.sayCompute("a stencil test on Turing (no stencil plane of its own, clc597.h has no SET_ST_*; ZF32_X24S8 not modelled)");
                return null;
            }
        }
        if (!d.color_off and d.color.layout.block and !d.color.blockFits()) {
            e.stats.compute_draws += 1;
            e.sayCompute("a block-linear colour image in GOBs other than those the 3D engine draws its texels in (Image.blockFits)");
            return null;
        }
        const p = @constCast(d.pipe);
        if (!e.loadGraphics(p)) {
            e.sayCompute("its program did not compile for the 3D engine");
            return null;
        }
        // the textures its pixel program samples through the texture unit:
        // each one's handle (made before anything of the draw's is placed
        // in the open batch: a pool starting over waits for the GPU)
        // (one the unit cannot read: the program sampling in its own code,
        // as before the unit, the draw on the 3D engine all the same)
        var tex_words: [texture.MAX_TEX]u32 = @splat(0);
        var tex_pools: ?gpu.Graphics.TexPools = null;
        var pixel: *const gpu.Program = &p.gfx[1].?;
        if (p.tex_hw.used != 0) {
            tex_pools = e.texHandles(d, &p.tex_hw, &tex_words);
            if (tex_pools == null) {
                e.stats.tex_soft_draws += 1;
                e.sayTexSoft(e.tex_why);
                pixel = e.softPixel(p) orelse {
                    e.stats.compute_draws += 1;
                    e.sayCompute("its program sampling in its own code did not compile for the 3D engine");
                    return null;
                };
            }
        }
        // the bindings: the vertex kernel's, its first the stage's words
        var bs: [MAX_BIND]*Image = undefined;
        bs[0] = &e.zero;
        var uni = e.uniformsFor(d.uniforms) orelse return false;
        defer e.freeImage(&uni);
        // (programs that read their uniforms as constant buffer 1 (LDC)
        // need them on 256 bytes, which the ring's places are; a buffer of
        // their own may not be)
        if (uni.buf.gpu % 256 != 0) for ([_]?gpu.Program{ p.gfx[0], p.gfx[1], p.gfx_soft }) |q| {
            if (q != null and q.?.bin.extra[gpu.nvidia_device.kir_sm120.EXTRA_BANK1] != 0) {
                e.sayCompute("its uniforms not on 256 bytes, which its programs read as a constant buffer");
                return null;
            }
        };
        bs[1] = &uni;
        bs[2] = d.index orelse &e.zero;
        for (d.attrs, 0..) |a, j| bs[3 + j] = if (a.buf != null and a.comps != 0) a.buf.? else &e.zero;
        const ntex: usize = p.shaders.textures;
        const nbuf: usize = p.shaders.buffers;
        for (0..ntex) |j| bs[3 + raster.MAX_ATTRS + j] = d.textures[j] orelse &e.zero;
        for (0..nbuf) |j| bs[3 + raster.MAX_ATTRS + ntex + j] = d.buffers[j] orelse &e.zero;
        const nb = 3 + raster.MAX_ATTRS + ntex + nbuf;
        for (bs[0..nb]) |img| {
            if (!e.gpuUsable(img)) return null;
        }
        // (a depth-only pass: `t` the image naming the draw's size, the depth
        // image itself where the caller gave it; no colour written)
        const t = d.color;
        if (!e.gpuUsable(t)) return null;
        if (!d.color_off and (t.buf.gpu % 128 != 0 or t.stride % 128 != 0)) {
            e.stats.compute_draws += 1;
            e.sayCompute("a target whose address or rows are not on 128 bytes");
            return null;
        }
        var pw: [MAX_PARAMS]u32 = undefined;
        const params = raster.stageParams(d, &pw);
        @memcpy(pw[raster.P_TEX..][0..texture.MAX_TEX], &tex_words);
        // GL's window (y up) as the target's rows: flipped for a top-down
        // image; the scissor the draw's rectangle
        const H: f32 = @floatFromInt(t.height);
        const flip = t.top_down;
        const rc = d.rect;
        if (zimg) |z| {
            if (!e.gpuUsable(z)) return null;
        }
        if (d.stencil) |st| {
            if (!e.gpuUsable(st) or !st.depth_float or st.buf.gpu % 512 != 0) return null;
        }
        // the colour targets past the first: each the output the code
        // writes into it (one it never writes: the compute kernels give it
        // 0, the engine would leave it), its channels and its blend
        var more: [7]?gpu.Graphics.ColorTarget = @splat(null);
        var more_imgs: [7]?*Image = @splat(null);
        const written = p.gfx[1].?.bin.extra[gpu.nvidia_gl.EXTRA_OUTPUTS];
        for (d.targets[1..], 0..) |tt, j| {
            const x = tt orelse continue;
            const unwritten = (written >> @intCast(4 * (j + 1))) & 0xf == 0;
            if (unwritten and !d.keep_unwritten) {
                e.stats.compute_draws += 1;
                e.sayCompute("a colour target the fragment code never writes");
                return null;
            }
            if (!e.gpuUsable(x.img)) return null;
            if (x.img.buf.gpu % 128 != 0 or x.img.stride % 128 != 0) {
                e.stats.compute_draws += 1;
                e.sayCompute("a target whose address or rows are not on 128 bytes");
                return null;
            }
            if (x.img.layout.block != t.layout.block or (x.img.layout.block and !x.img.blockFits())) {
                e.stats.compute_draws += 1;
                e.sayCompute("colour targets of both layouts (rows and block linear) in one draw");
                return null;
            }
            // (one block height for all the targets: the draw's gobs_log2)
            if (x.img.layout.block and x.img.layout.gobs_log2 != t.layout.gobs_log2) {
                e.stats.compute_draws += 1;
                e.sayCompute("block-linear colour targets of different block heights (images of different heights) in one draw");
                return null;
            }
            // (unwritten, Draw.keep_unwritten: bound with every channel off)
            more[j] = .{ .va = x.img.buf.gpu, .stride = x.img.stride, .format = targetFormatOf(x.img.format), .mask = if (unwritten) 0 else maskOf(x.img.format, x.keep), .blend = x.blend };
            more_imgs[j] = x.img;
        }
        // an indexed draw: the engine's index buffer (its vertex reuse, and
        // primitive restart), the element array's offset its first index
        const index: ?gpu.Graphics.Index = if (d.index) |ib| .{
            .va = ib.buf.gpu,
            .bytes = @intCast(@min(ib.buf.cpu.len, std.math.maxInt(u32))),
            .size = d.index_size,
            .first = d.index_offset / d.index_size,
            .restart = d.restart,
        } else null;
        const g = gpu.Graphics{
            .more = more,
            .index = index,
            .gobs_log2 = if (t.layout.block) t.layout.gobs_log2 else null,
            .depth = if (zimg) |z| .{
                .va = z.buf.gpu,
                // (ZF32, and for a stencil test ZF32_X24S8 with the S8
                // plane: STENCIL_IS_SEPARATE)
                .float = true,
                .stencil_va = if (d.stencil) |st| st.buf.gpu + st.s8_at else null,
                .width = z.width,
                .height = z.height,
                .gobs_log2 = z.layout.gobs_log2,
                .tested = d.depth_test or d.stencil != null,
                .write = d.depth_test and d.depth_write,
                // (no depth test: every pixel passes it)
                .func = if (d.depth_test) d.depth_func else 7,
                .stencil = if (d.stencil != null) stencilOf(d.stencil_front) else null,
                .back_stencil = if (d.stencil != null) stencilOf(d.stencil_back) else null,
            } else null,
            .vertex = &p.gfx[0].?,
            .va = if (d.color_off) 0 else t.buf.gpu,
            .width = if (d.color_off) zimg.?.width else t.width,
            .height = if (d.color_off) zimg.?.height else t.height,
            .stride = if (d.color_off) 0 else t.stride,
            .format = if (d.color_off) .rgba8 else targetFormatOf(t.format),
            .mask = if (d.color_off) 0 else maskOf(t.format, d.keep),
            .color_off = d.color_off,
            .blend = if (d.color_off) null else if (d.blend) |b| blendOf(b) else null,
            .scale = .{ d.half[0], if (flip) -d.half[1] else d.half[1], d.depth_scale },
            .offset = .{ d.center[0], if (flip) H - d.center[1] else d.center[1], d.depth_bias },
            .scissor = if (flip) .{ rc.x0, t.height - rc.y1, rc.x1, t.height - rc.y0 } else .{ rc.x0, rc.y0, rc.x1, rc.y1 },
            .topology = switch (d.topology) {
                .strip => .strip,
                .fan => .fan,
                else => .triangles,
            },
            .count = d.count,
            .instances = d.instances,
            // (GL's winding is in its window, y up; a flipped target's
            // rows run the other way, so its front face is the other)
            .cull = d.cull,
            .front_ccw = d.front_ccw != flip,
            // (the slopes' sizes, so the bias, the same flipped or not)
            .bias = .{ d.bias_factor, d.bias_units, d.bias_clamp },
            .depth_clamp = d.depth_clamp,
            // (the clip volume whose depths the viewport maps onto its
            // range [zmin, zmax], as the compute raster keeps a pixel: NDC 0
            // at one end, Direct3D's 0 <= z <= w; else GL's -w <= z <= w)
            .clip_zero = d.depth_scale != 0 and (d.depth_bias == d.zmin or d.depth_bias == d.zmax),
            .tex = tex_pools,
        };
        if (d.stencil) |st| if (st != zimg) e.vramIn(st);
        e.recordGraphics(pixel, g, bs[0..nb], params, t, zimg, &more_imgs);
        // (a stencil image apart from the depth image: its S8 plane written)
        if (d.stencil) |st| if (st != zimg) {
            st.trk().last = e.batch;
            st.trk().gpu_wrote = true;
            if (st.vram != null) st.trk().shadow_old = true;
        };
        e.stats.graphics_draws += 1;
        if (tex_pools != null) e.stats.tex_unit_draws += 1;
        if (!e.said_graphics) {
            e.said_graphics = true;
            report.say(.pipeline, "draws through the GPU's 3D engine (the RTX's {s}: its rasterizer and blender), the compute kernels for what it does not take yet", .{if (e.dev.?.caps.target == .sm_75) "TURING_A" else "BLACKWELL_B"});
        }
        return true;
    }

    // ── The texture unit (the 3D engine's pixel programs' samples) ────────

    /// Each texture `hw` names: its handle word (its view's first level's
    /// header, its nearest sampler) into `out`, headers and samplers made
    /// in the pools where they are not yet; the pools as the draw names
    /// them. Null (tex_why says why) when one cannot go through the unit:
    /// the draw takes its pipeline's pixel program that samples in its own
    /// code (softPixel).
    fn texHandles(e: *Engine, d: *const raster.Draw, hw: *const texture.HwTex, out: *[texture.MAX_TEX]u32) ?gpu.Graphics.TexPools {
        if (!e.texPool()) return null;
        // (a pool that starts over meanwhile: the handles made before it
        // are gone, so once more; a draw's own fit in an empty pool)
        attempt: for (0..2) |_| {
            const gen = e.tex_gen;
            var m = hw.used;
            while (m != 0) : (m &= m - 1) {
                const j: u4 = @intCast(@ctz(m));
                const bit = @as(u16, 1) << j;
                const cmp = hw.compared & bit != 0;
                if (cmp and hw.plain & bit != 0) {
                    e.tex_why = "a texture both compared and sampled (one view each through the texture unit)";
                    return null;
                }
                const at = hw.words[j];
                if (at + texture.DESC_WORDS > d.uniforms.len) {
                    e.tex_why = "a texture's descriptor past the uniforms";
                    return null;
                }
                const st = texture.samplerState(d.uniforms[at..][0..texture.DESC_WORDS]);
                const head = if (!st.valid or d.textures[j] == null)
                    (if (cmp) @as(u32, TEX_ZERO_Z) else TEX_ZERO)
                else
                    e.texHeads(d.textures[j].?, if (cmp) 2 else if (st.srgb) 1 else 0, st.layers, st.swz) orelse return null;
                const samp = e.texSampler(st, cmp) orelse return null;
                if (e.tex_gen != gen) continue :attempt;
                out[j] = gpu.nvidia_gl.tex.handleOf(head, samp);
            }
            const lo = e.tex_dirty[0];
            const hi = e.tex_dirty[1];
            const fresh = hi > lo;
            if (fresh) {
                e.dev.?.toDevice(e.tex_pool, lo, hi - lo);
                e.tex_dirty = .{ 0, 0 };
            }
            return .{ .headers_va = e.tex_pool.gpu, .headers = TEX_HEADERS, .samplers_va = e.tex_pool.gpu + TEX_HEADERS * 32, .samplers = TEX_SAMPLERS, .fresh = fresh };
        }
        e.tex_why = "the texture unit's pools filled twice in one draw";
        return null;
    }

    /// The pools, made at the first draw that samples through the unit:
    /// the null texture, the zero texture and its depth view.
    fn texPool(e: *Engine) bool {
        if (e.tex_pool.cpu.len != 0) return true;
        if (e.zero.buf.cpu.len == 0 or e.zero.buf.gpu % 32 != 0) {
            e.tex_why = "no zero image for the texture unit's unbound textures";
            return false;
        }
        const bytes = (TEX_HEADERS + TEX_SAMPLERS) * 32;
        const b = e.dev.?.alloc(bytes, .host) catch {
            e.tex_why = "no memory for the texture unit's pools";
            return false;
        };
        if (b.cpu.len < bytes) {
            e.dev.?.free(b);
            e.tex_why = "no memory for the texture unit's pools";
            return false;
        }
        e.tex_pool = b;
        @memset(b.cpu[0 .. TEX_FIRST * 32], 0);
        const T = gpu.nvidia_gl.tex;
        const zero = T.Header{ .va = e.zero.buf.gpu, .width = 1, .height = 1, .components = .r32, .data = .float, .pitch = 32, .sources = .{ .r, .zero, .zero, .one_float } };
        var z = zero;
        z.components = .zf32;
        e.texPut(TEX_ZERO, T.headerWords(zero));
        e.texPut(TEX_ZERO_Z, T.headerWords(z));
        e.tex_heads_n = TEX_FIRST;
        e.tex_samps_n = 0;
        e.tex_find = @splat(0);
        e.dev.?.toDevice(b, 0, TEX_FIRST * 32);
        e.tex_dirty = .{ 0, 0 };
        return true;
    }

    /// Both pools start over (the GPU idle first: the open batch's draws
    /// and every one before read them), a new generation: every image's
    /// headers made again as its draws come.
    fn texReset(e: *Engine) void {
        e.wait_why = .doomed;
        e.finish();
        e.tex_heads_n = TEX_FIRST;
        e.tex_samps_n = 0;
        e.tex_find = @splat(0);
        e.tex_gen +%= 1;
        if (e.tex_gen == 0) e.tex_gen = 1;
        e.stats.tex_resets += 1;
    }

    /// Entry `i` of the pools (headers first, then the samplers) written.
    fn texPut(e: *Engine, i: usize, words: [8]u32) void {
        const at = i * 32;
        for (words, 0..) |w, k| std.mem.writeInt(u32, e.tex_pool.cpu[at + 4 * k ..][0..4], w, .little);
        if (e.tex_dirty[1] <= e.tex_dirty[0]) e.tex_dirty = .{ at, at + 32 } else e.tex_dirty = .{ @min(e.tex_dirty[0], at), @max(e.tex_dirty[1], at + 32) };
    }

    /// What the texture unit reads an image's texels as: its components,
    /// data type and channels (a block-compressed one's blocks), or null.
    fn texFormat(img: *const Image) ?struct { comps: gpu.nvidia_gl.tex.Components, data: gpu.nvidia_gl.tex.DataType, channels: u3 } {
        if (img.bc != 0) return switch (img.bc) {
            1 => .{ .comps = .dxt1, .data = .unorm, .channels = 4 },
            2 => .{ .comps = .dxt23, .data = .unorm, .channels = 4 },
            3 => .{ .comps = .dxt45, .data = .unorm, .channels = 4 },
            4 => .{ .comps = .dxn1, .data = .unorm, .channels = 1 },
            5 => .{ .comps = .dxn1, .data = .snorm, .channels = 1 },
            6 => .{ .comps = .dxn2, .data = .unorm, .channels = 2 },
            else => .{ .comps = .dxn2, .data = .snorm, .channels = 2 },
        };
        const fmt: Format = if (img.depth_float) .r32f else img.format;
        return switch (fmt) {
            // (bgra8's bytes B, G, R, A read in order: the texel's
            // channels as texture.sig's, storedAt swizzling them)
            .rgba8, .bgra8 => .{ .comps = .a8b8g8r8, .data = .unorm, .channels = 4 },
            .r8 => .{ .comps = .r8, .data = .unorm, .channels = 1 },
            .rg8 => .{ .comps = .g8r8, .data = .unorm, .channels = 2 },
            .r16 => .{ .comps = .r16, .data = .unorm, .channels = 1 },
            .rg16 => .{ .comps = .r16_g16, .data = .unorm, .channels = 2 },
            .r32f => .{ .comps = .r32, .data = .float, .channels = 1 },
            .rg32f => .{ .comps = .r32_g32, .data = .float, .channels = 2 },
            .rgba32f => .{ .comps = .r32_g32_b32_a32, .data = .float, .channels = 4 },
            else => null,
        };
    }

    /// The first header index of `img`'s view `view` (0 as it is, 1 sRGB, 2
    /// a depth view of its float words: a comparison's) of `layers` layers:
    /// level l's layer z at that index + l * layers + z (each layer of a
    /// level after the one before in memory, texture.sig's sliceOf), each
    /// header made in the pool when it is not yet; null (tex_why) when the
    /// texture unit cannot read it so.
    fn texHeads(e: *Engine, img: *Image, view: u2, layers: u32, swz_in: u32) ?u32 {
        // (a comparison's view: its result in red, 0, 0, 1)
        const swz: u32 = if (view == 2) 0 else swz_in;
        // (the memory and shape the headers were made for: a view copied
        // from an image (galaxy-pe's layers past the first) has its own
        // level offsets, a moved image its own address)
        var key: u64 = img.buf.gpu ^ (@as(u64, img.width) << 40) ^ (@as(u64, img.height) << 20) ^ (@as(u64, @intFromEnum(img.format)) << 58) ^
            (@as(u64, img.bc) << 61) ^ (@as(u64, img.levels) << 52) ^ (@as(u64, img.stride) << 7) ^ (@as(u64, @intFromBool(img.layout.block)) << 63) ^ (@as(u64, img.row_align) << 1);
        for (img.level_at[0..@min(img.levels, MAX_LEVELS)]) |at| key = (key ^ at) *% 0x100_0000_01b3;
        if (img.tex_gen != e.tex_gen or img.tex_key != key) {
            img.tex_heads = .{ 0, 0, 0 };
            img.tex_gen = e.tex_gen;
            img.tex_key = key;
        }
        if (img.tex_heads[view] != 0 and img.tex_layers[view] == layers and img.tex_swz[view] == swz) return img.tex_heads[view];
        const T = gpu.nvidia_gl.tex;
        const tf = texFormat(img) orelse {
            e.tex_why = "a texture of a format the texture unit is not given (a packed depth, or integers)";
            return null;
        };
        if (img.samples != 1) {
            e.tex_why = "a multisampled texture";
            return null;
        }
        if (view == 2 and tf.comps != .r32) {
            e.tex_why = "a comparison of a texture that is not 32-bit floats";
            return null;
        }
        const levels: u32 = @max(img.levels, 1);
        if (layers == 0 or levels * layers > 4096) {
            e.tex_why = "a texture of more than 4096 levels and layers";
            return null;
        }
        const n = levels * layers;
        if (img.layout.block and (n != 1 or !img.blockFits() or img.stride != std.mem.alignForward(u32, img.width * img.format.bytes(), 64))) {
            e.tex_why = "a block-linear texture of levels, or in GOBs or rows the texture unit does not read";
            return null;
        }
        if (e.tex_heads_n + n > TEX_HEADERS) e.texReset();
        const base = e.tex_heads_n;
        // (each channel's source the view's swizzle: one of the texel's
        // components (a missing one 0, alpha 1), zero or one; a
        // comparison's red, 0, 0, 1)
        var sources: [4]T.Source = .{ .r, .zero, .zero, .one_float };
        if (view != 2) for (&sources, 0..) |*src, c| {
            const code = (swz >> @intCast(3 * c)) & 7;
            src.* = switch (code) {
                0...3 => if (code < tf.channels) @as(T.Source, @enumFromInt(2 + code)) else if (code == 3) .one_float else .zero,
                texture.SWZ_ONE => .one_float,
                else => .zero,
            };
        };
        // (every level and layer inside the image's memory: a header has no
        // bound, and the unit reading past it faults the GPU, where the
        // program's own reads stop at the descriptor's last word. A view
        // can name more layers than its image holds: a cube's six of one)
        const bytes: u64 = if (img.buf.cpu.len != 0) img.buf.cpu.len else img.buf.bytes;
        for (0..n) |i| {
            const lv: u32 = @intCast(i / layers);
            const z: u64 = i % layers;
            const ls: u64 = img.levelStride(lv);
            const rows: u64 = @max(img.levelRows(lv), 1);
            const row_bytes: u64 = if (img.bc != 0) ls else @min(ls, @as(u64, img.levelWidth(lv)) * img.format.bytes());
            if (img.level_at[lv] + z * ls * rows + (rows - 1) * ls + row_bytes > bytes) {
                e.tex_why = "a texture's level or layer past its image's memory (the view names more than the image holds)";
                return null;
            }
        }
        for (0..n) |i| {
            const lv: u32 = @intCast(i / layers);
            const z: u64 = i % layers;
            const h = T.Header{
                .va = img.buf.gpu + img.level_at[lv] + z * img.levelStride(lv) * img.levelRows(lv),
                .width = img.levelWidth(lv),
                .height = img.levelHeight(lv),
                .components = if (view == 2) .zf32 else tf.comps,
                .data = tf.data,
                .pitch = if (img.layout.block) 0 else img.levelStride(lv),
                .block = if (img.layout.block) img.layout.gobs_log2 else null,
                .sources = sources,
                .srgb = view == 1,
            };
            if (!T.headerFits(h)) {
                e.tex_why = "a texture level whose address or rows are not on 32 bytes (or a GOB), or too large";
                return null;
            }
            e.texPut(base + @as(u32, @intCast(i)), T.headerWords(h));
        }
        e.tex_heads_n += n;
        img.tex_heads[view] = base;
        img.tex_layers[view] = layers;
        img.tex_swz[view] = swz;
        return base;
    }

    /// The nearest sampler of a pair (the linear one the next) with `st`'s
    /// wrap modes and border colour, and with `compare` its comparison;
    /// made in the pool where it is not yet.
    fn texSampler(e: *Engine, st: texture.SamplerState, compare: bool) ?u32 {
        const T = gpu.nvidia_gl.tex;
        var wraps: [3]T.Wrap = undefined;
        for (&wraps, st.wrap) |*w, x| w.* = switch (x) {
            .repeat => .wrap,
            .clamp => .clamp_to_edge,
            .mirror => .mirror,
            .border => .border,
        };
        const near = T.samplerWords(.{ .wrap = wraps, .compare = if (compare) st.compare else null, .border = st.border });
        const key = [6]u32{ near[0], near[1], near[4], near[5], near[6], near[7] };
        var hsh: u32 = 2166136261;
        for (key) |w| hsh = (hsh ^ w) *% 16777619;
        for (0..2) |_| {
            var slot = hsh % TEX_FIND;
            while (e.tex_find[slot] != 0) : (slot = (slot + 1) % TEX_FIND) {
                const pi = e.tex_find[slot] - 1;
                if (std.mem.eql(u32, &e.tex_keys[pi], &key)) return pi * 2;
            }
            if (e.tex_samps_n + 2 > TEX_SAMPLERS) {
                e.texReset();
                continue;
            }
            const pi = e.tex_samps_n / 2;
            e.tex_keys[pi] = key;
            e.tex_find[slot] = @intCast(pi + 1);
            const lin = T.Sampler{ .wrap = wraps, .compare = if (compare) st.compare else null, .border = st.border, .linear = true };
            e.texPut(TEX_HEADERS + e.tex_samps_n, near);
            e.texPut(TEX_HEADERS + e.tex_samps_n + 1, T.samplerWords(lin));
            e.tex_samps_n += 2;
            return @intCast(pi * 2);
        }
        e.tex_why = "the texture unit's sampler pool filled";
        return null;
    }

    /// split_float_draws: the open batch run and waited for; false (said)
    /// when the GPU was lost in it, `what` the kernel last recorded.
    fn splitWait(e: *Engine, what: []const u8) bool {
        e.finish();
        if (!e.lost) return true;
        // (the kernel alone in its batch: op 0's bindings, the ranges a
        // fault's address is matched against)
        var line: [480]u8 = undefined;
        var len: usize = 0;
        if (e.ops[0].buffers.len != 0) for (e.ops[0].buffers, 0..) |b, j| {
            const part = std.fmt.bufPrint(line[len..], " {d}:{x}+{x}", .{ j, b.gpu, b.bytes }) catch break;
            len += part.len;
        };
        report.say(.lost, "a float target's draw lost the GPU in its {s} kernel (split_float_draws); its bindings{s}", .{ what, line[0..len] });
        return false;
    }

    fn floatTargetIn(d: *const raster.Draw) bool {
        if (!d.color_off and d.color.format.floatTarget()) return true;
        for (d.targets[1..]) |tt| if (tt) |x| if (x.img.format.floatTarget()) return true;
        return false;
    }

    /// Whether the draw's colour targets are of one layout, the ones in
    /// rows made block linear (promote) where another is block linear;
    /// false (said: the reason a rows image stays rows) when one cannot be.
    fn oneLayout(e: *Engine, d: *const raster.Draw) bool {
        if (d.color_off) return true;
        var block = d.color.layout.block;
        var rows = !d.color.layout.block;
        for (d.targets[1..]) |tt| if (tt) |x| {
            if (x.img.layout.block) block = true else rows = true;
        };
        if (!block or !rows) return true;
        const pre = "colour targets of both layouts (rows and block linear) in one draw, one kept rows: ";
        if (!d.color.layout.block and !e.promote(d.color)) {
            e.sayCompute(e.promoteWhyNot(d.color, pre) orelse (pre ++ "no GPU memory to move it"));
            return false;
        }
        for (d.targets[1..]) |tt| if (tt) |x| {
            if (x.img.layout.block or e.promote(x.img)) continue;
            e.sayCompute(e.promoteWhyNot(x.img, pre) orelse (pre ++ "no GPU memory to move it"));
            return false;
        };
        return true;
    }

    /// Why a draw went to the compute kernels while the 3D engine was on:
    /// said once a reason.
    /// Why a draw's textures do not go through the texture unit, said once
    /// a reason (its pixel program then samples in its own code).
    fn sayTexSoft(e: *Engine, why: []const u8) void {
        for (&e.said_tex) |*s| {
            if (s.len != 0 and s.ptr == why.ptr) return;
            if (s.len == 0) {
                s.* = why;
                report.say(.pipeline, "a draw's textures not through the GPU's texture unit ({s}): its program samples them in its own code", .{why});
                return;
            }
        }
    }

    /// A float target's draw not drawn: why the 3D engine refused it and
    /// the targets' shapes, said once a refusal and first target's shape.
    fn sayFloat(e: *Engine, d: *const raster.Draw) void {
        const c = d.color;
        const key: u64 = (@as(u64, @intFromPtr(e.last_why.ptr)) *% 0x9e37_79b9_7f4a_7c15) ^ (@as(u64, c.width) << 40) ^ (@as(u64, c.height) << 20) ^ (@as(u64, c.stride) << 2) ^ @intFromEnum(c.format) ^ (@as(u64, @intFromBool(d.color_off)) << 63);
        for (&e.said_float) |*s| {
            if (s.* == key) return;
            if (s.* == 0) {
                s.* = key;
                var more: u32 = 0;
                for (d.targets[1..]) |tt| more += @intFromBool(tt != null);
                report.say(.pipeline, "a float target's draw not drawn: {s}; target {d}x{d} {s} stride {d} at +{d} ({s}, {s}), {d} more targets, depth {s}, {d} vertices", .{ e.last_why, c.width, c.height, @tagName(c.format), c.stride, c.buf.gpu % 4096, if (c.layout.block) "block linear" else "rows", if (d.color_off) "colour off" else "colour on", more, if (d.depth != null) "yes" else "no", d.count });
                return;
            }
        }
    }

    fn sayCompute(e: *Engine, why: []const u8) void {
        e.last_why = why;
        for (&e.said_compute, 0..) |*s, i| {
            if (s.len != 0 and s.ptr == why.ptr) {
                e.compute_why_n[i] +%= 1;
                return;
            }
            if (s.len == 0) {
                s.* = why;
                e.compute_why_n[i] = 1;
                report.say(.pipeline, "a draw on the compute kernels, not the 3D engine: {s}", .{why});
                return;
            }
        }
    }

    /// A draw through the graphics pipeline in the open batch: the pixel
    /// program as its dispatch's, `g` kept beside it; its bindings read,
    /// the target written.
    fn recordGraphics(e: *Engine, pixel: *const gpu.Program, g: gpu.Graphics, bufs: []const *Image, params: []const u32, target: *Image, depth: ?*Image, more: []const ?*Image) void {
        for (bufs) |img| e.vramIn(img);
        e.vramIn(target);
        if (depth) |z| e.vramIn(z);
        for (more) |mi| if (mi) |m| e.vramIn(m);
        if (e.n_gfx >= e.dev.?.caps.max_graphics) e.flush();
        e.room();
        const i = e.n_ops;
        for (bufs, 0..) |img, j| {
            e.op_bufs[i][j] = img.buf;
            img.trk().last = e.batch;
        }
        target.trk().last = e.batch;
        gpuWrites(target);
        if (depth) |z| {
            z.trk().last = e.batch;
            gpuWrites(z);
        }
        for (more) |mi| {
            const m = mi orelse continue;
            m.trk().last = e.batch;
            gpuWrites(m);
        }
        @memcpy(e.op_params[i][0..params.len], params);
        e.op_gfx[i] = g;
        e.ops[i] = .{ .prog = pixel, .groups = .{ 1, 1, 1 }, .buffers = e.op_bufs[i][0..bufs.len], .params = e.op_params[i][0..params.len], .graphics = &e.op_gfx[i] };
        e.op_tag[i] = e.tag;
        e.op_cpu[i] = null;
        e.n_ops += 1;
        e.n_gfx += 1;
        e.stats.dispatches += 1;
    }

    /// A draw: its vertices, primitives and pixels, on the GPU (three
    /// dispatches in the open batch, four binned) or the CPU (KIR's
    /// interpreter, the same kernels). The setup kernel is the one of the
    /// draw's primitives, the tile kernel the one of its variant (stencil,
    /// samples, colour targets, lines), each built at its first draw.
    /// False when there is no memory for it, or no way to run it.
    pub fn draw(e: *Engine, d: *const raster.Draw) bool {
        const nprim = d.prims();
        const nrec = d.records();
        if (nrec == 0 or d.instances == 0 or d.rect.empty()) return true;
        // (made at the first draw: an engine that never draws has none)
        if (e.zero.buf.cpu.len == 0) e.zero = e.newBuffer(256) orelse return false;
        if (e.graphicsDraw(d)) |done| return done;
        // (a float colour target: the compute raster keeps its channels in
        // floats (Variant.floats), single-sampled; a multisampled one is
        // not made, said and counted. Final Fantasy XIV's lighting passes,
        // float targets of mipmapped or layered textures the 3D engine
        // cannot take beside depth, were dropped so)
        if (floatTargetIn(d) and d.samples() > 1) {
            e.stats.float_not_drawn += 1;
            e.sayFloat(d);
            e.sayCompute("a multisampled float colour target off the 3D engine: not drawn (the compute raster keeps a sample's pixel packed in 8 bits)");
            return true;
        }
        const p = d.pipe;
        const v = d.variant();
        const kind = d.setupKind();
        // (and primitive restart's word, zeroed)
        var verts = e.scratchFor(@as(usize, d.instances) * d.count * p.vstride * 4 + 4) orelse return false;
        defer e.freeImage(&verts);
        if (raster.restartFlag(d) != raster.RESTART_NONE) e.writeBytes(&verts, d.restartWord(), &.{ 0, 0, 0, 0 });
        // (the primitive records, then the bins' lists)
        const bins: raster.Bins = if (e.binning) raster.binsOf(d, e.bin_cap, e.max_bins) else .{};
        var tris = e.scratchFor((@as(usize, d.instances) * nrec * p.sstride + bins.words()) * 4) orelse return false;
        defer e.freeImage(&tris);
        var uni = e.uniformsFor(d.uniforms) orelse return false;
        defer e.freeImage(&uni);
        var vp: [MAX_PARAMS]u32 = undefined;
        var sp: [MAX_PARAMS]u32 = undefined;
        var rp: [MAX_PARAMS]u32 = undefined;
        var bp: [MAX_PARAMS]u32 = undefined;
        const vparams = raster.vertexParams(d, &vp);
        const sparams = raster.setupParams(d, &sp);
        const rparams = raster.rasterParams(d, bins, &rp);
        const bparams = raster.binParams(d, bins, &bp);
        const tb = [_]*Image{&tris};
        const groups_b = [3]u32{ bins.x, bins.y, 1 };
        // the bindings: vertex (records, uniforms, element array,
        // attributes, textures), setup (triangles, vertices), raster
        // (color, depth, triangles, uniforms, textures, the query's word,
        // stencil, the other targets)
        const ntex: usize = p.shaders.textures;
        var vbs: [MAX_BIND]*Image = undefined;
        vbs[0] = &verts;
        vbs[1] = &uni;
        vbs[2] = d.index orelse &e.zero;
        for (d.attrs, 0..) |a, j| vbs[3 + j] = if (a.buf != null and a.comps != 0) a.buf.? else &e.zero;
        const depth = d.depth orelse &e.zero;
        const sb = [_]*Image{ &tris, &verts };
        var rbs: [6 + texture.MAX_TEX + raster.MAX_BUFFERS + raster.MAX_TARGETS]*Image = undefined;
        rbs[0] = if (d.color_off) &e.zero else d.color;
        rbs[1] = depth;
        rbs[2] = &tris;
        rbs[3] = &uni;
        for (0..ntex) |j| {
            const img = d.textures[j] orelse &e.zero;
            vbs[3 + raster.MAX_ATTRS + j] = img;
            rbs[4 + j] = img;
        }
        // (Vulkan's uniform and storage buffers, after the textures)
        const nbuf: usize = p.shaders.buffers;
        for (0..nbuf) |j| {
            const img = d.buffers[j] orelse &e.zero;
            vbs[3 + raster.MAX_ATTRS + ntex + j] = img;
            rbs[4 + ntex + j] = img;
        }
        // (an occlusion query's word; none on: the zeros, never written)
        rbs[4 + ntex + nbuf] = d.query orelse &e.zero;
        var nrb: usize = 5 + ntex + nbuf;
        if (d.stencil) |s| {
            rbs[nrb] = s;
            nrb += 1;
        }
        // (bit j: binding j written)
        var rw: u32 = if (d.color_off) 0 else 0b01;
        if (d.depth != null and d.depth_test and d.depth_write) rw |= 0b10;
        if (d.query != null) rw |= @as(u32, 1) << @intCast(4 + ntex + nbuf);
        if (d.stencil != null) {
            rw |= @as(u32, 1) << @intCast(5 + ntex + nbuf);
            if (d.stencil == d.depth) rw |= 0b10;
        }
        for (d.targets[1..]) |tg| {
            const x = tg orelse continue;
            rbs[nrb] = x.img;
            rw |= @as(u32, 1) << @intCast(nrb);
            nrb += 1;
        }
        const vb = vbs[0 .. 3 + raster.MAX_ATTRS + ntex + nbuf];
        const rb = rbs[0..nrb];
        const groups_v = [3]u32{ divUp(d.count, raster.VERTEX_GROUP), d.instances, 1 };
        const groups_s = [3]u32{ divUp(nprim, raster.SETUP_GROUP), d.instances, 1 };
        const groups_r = [3]u32{ divUp(d.rect.width(), raster.TILE), divUp(d.rect.height(), raster.TILE), 1 };
        var all_gpu = e.onGpu() and e.loadPipeline(@constCast(p)) and p.owner == @as(?*anyopaque, e);
        var setup_prog: ?*gpu.Program = null;
        var tile_prog: ?*gpu.Program = null;
        if (all_gpu) {
            setup_prog = e.loadMore(@constCast(p), .setup, v, kind);
            tile_prog = e.loadMore(@constCast(p), .raster, v, kind);
            all_gpu = setup_prog != null and tile_prog != null;
        }
        for (vb) |img| all_gpu = all_gpu and e.gpuUsable(img);
        for (rb) |img| all_gpu = all_gpu and e.gpuUsable(img);
        // a check: the rows the draw covers of each image it writes
        var regs: [3 + raster.MAX_TARGETS]Region = undefined;
        var nreg: usize = 0;
        var checking = all_gpu and e.wantCheck(p.checked, @as(u64, d.rect.width()) * d.rect.height());
        if (checking) {
            @constCast(p).checked += 1;
            for (rb, 0..) |img, j| {
                const written = rw & (@as(u32, 1) << @intCast(j)) != 0 or (j == 1 and d.depth != null);
                if (!written or img == d.query) continue;
                var seen = false;
                for (regs[0..nreg]) |x| seen = seen or x.img == img;
                if (seen or img.height < d.rect.y1 or img.buf.cpu.len == 0) continue;
                regs[nreg] = rowsOf(img, d.rect.y0, d.rect.y1);
                nreg += 1;
            }
            checking = e.checkSave(regs[0..nreg]);
            all_gpu = all_gpu and e.onGpu();
        }
        // (the GPU's vertex and triangle records, kept to name the kernel
        // that differs)
        var recs: usize = 0;
        if (all_gpu) {
            // (Engine.split_float_draws, a diagnosis: a float target's draw
            // on the compute kernels, each kernel run and waited for alone,
            // the one that lost the GPU named)
            const split = e.split_float_draws and floatTargetIn(d);
            e.recordProg(&p.progs[0].?, groups_v, vb, 1, vparams, null);
            if (split and !e.splitWait("vertex")) return false;
            e.recordProg(setup_prog.?, groups_s, &sb, 1, sparams, null);
            if (split and !e.splitWait("setup")) return false;
            if (bins.on) e.recordProg(&e.progs[@backingInt(Prog.bin)], groups_b, &tb, 1, bparams, null);
            if (split and bins.on and !e.splitWait("bin")) return false;
            e.recordProg(tile_prog.?, groups_r, rb, rw, rparams, null);
            if (split and !e.splitWait("tile")) return false;
            if (!checking) return true;
            // the GPU's result aside, the rows back, the records cleared:
            // the CPU draws it next
            checking = e.checkSwap(regs[0..nreg]);
            const at = 2 * regionBytes(regs[0..nreg]);
            const vl = verts.buf.cpu.len;
            const tl = tris.buf.cpu.len;
            const vv = e.hostView(&verts, 0, vl);
            const tv = e.hostView(&tris, 0, tl);
            if (checking and at + vl + tl <= e.check.mem.len) {
                @memcpy(e.check.mem[at..][0..vl], vv);
                @memcpy(e.check.mem[at + vl ..][0..tl], tv);
                recs = vl + tl;
            }
            @memset(vv, 0);
            @memset(tv, 0);
            e.wrote(&verts, 0, vl);
            e.wrote(&tris, 0, tl);
        }
        // on the CPU: every image settled (and fetched, if the GPU wrote it)
        const done = cpu: {
            if (e.cpu_work.len == 0) break :cpu false;
            for (vb) |img| e.fetchAll(img);
            for (rb) |img| e.fetchAll(img);
            e.stats.cpu_ops += 1;
            e.stats.cpu_draws += 1;
            var views: [MAX_BIND][]u8 = undefined;
            for (vb, 0..) |img, j| views[j] = img.buf.cpu;
            if (!e.runCpu(.vertex, p, groups_v, views[0..vb.len], vparams)) break :cpu false;
            const sv = [_][]u8{ tris.buf.cpu, verts.buf.cpu };
            if (!e.runCpuFor(.setup, p, v, kind, groups_s, &sv, sparams)) break :cpu false;
            var rv: [rbs.len][]u8 = undefined;
            for (rb, 0..) |img, j| rv[j] = img.buf.cpu;
            // (the tile kernel over the primitives' boxes only, unbinned,
            // and not at all when none is drawn: raster.recordsBox. The
            // interpreter's cost is per tile; bins only save the GPU's.)
            const box = raster.recordsBox(d, tris.buf.cpu) orelse {
                for (rb, 0..) |img, j| {
                    if (j < 2 or rw & (@as(u32, 1) << @intCast(j)) != 0) e.wrote(img, 0, img.buf.cpu.len);
                }
                break :cpu true;
            };
            var dc = d.*;
            dc.rect = box;
            var cp: [MAX_PARAMS]u32 = undefined;
            const cparams = raster.rasterParams(&dc, .{}, &cp);
            const groups_c = [3]u32{ divUp(box.width(), raster.TILE), divUp(box.height(), raster.TILE), 1 };
            if (!e.runCpuFor(.raster, p, v, kind, groups_c, rv[0..rb.len], cparams)) break :cpu false;
            // (the color and depth bindings as before: always marked)
            for (rb, 0..) |img, j| {
                if (j < 2 or rw & (@as(u32, 1) << @intCast(j)) != 0) e.wrote(img, 0, img.buf.cpu.len);
            }
            break :cpu true;
        };
        if (!checking) return done;
        if (!done) {
            e.checkGiveBack(regs[0..nreg]);
            return true;
        }
        var more_buf: [160]u8 = undefined;
        var more: []const u8 = "";
        if (recs != 0) {
            const at = 2 * regionBytes(regs[0..nreg]);
            const vl = verts.buf.cpu.len;
            const tl = tris.buf.cpu.len;
            const va = recordsApart(e.check.mem[at..][0..vl], verts.buf.cpu);
            const ta = recordsApart(e.check.mem[at + vl ..][0..tl], tris.buf.cpu);
            more = (if (va > vl / 64) std.fmt.bufPrint(&more_buf, " (the vertex kernel's records already differ: {d} of {d} words)", .{ va, vl / 4 }) else if (ta > tl / 64) std.fmt.bufPrint(&more_buf, " (the vertex kernel agrees; the triangles' records differ, from the setup{s} kernel: {d} of {d} words)", .{ if (bins.on) " or bin" else "", ta, tl / 4 }) else std.fmt.bufPrint(&more_buf, " (the vertex{s} kernels agree)", .{if (bins.on) ", setup and bin" else " and setup"})) catch "";
        }
        e.checkCompare(regs[0..nreg], "a draw", more);
        return true;
    }

    /// img for the CPU: no batch in flight uses it, the GPU's writes fetched.
    /// Not hostView: the CPU runs the same kernels the GPU does, which
    /// read and write either layout, so a block-linear render target stays
    /// block linear. (Through hostView, a draw on the CPU, a program too big
    /// for the GPU's compiler, moved its target to rows for good, and every
    /// later depth-tested draw into it went to the compute kernels: Unigine
    /// Superposition's loading, 4,400 draws in a few minutes.)
    fn fetchAll(e: *Engine, img: *Image) void {
        e.settle(img);
        if (img.gpuWrote()) e.fromDevice(img, 0, img.buf.cpu.len);
    }

    fn runCpu(e: *Engine, st: Stage, p: *const raster.Pipeline, groups: [3]u32, views: []const []u8, params: []const u32) bool {
        return e.runCpuFor(st, p, .{}, .triangles, groups, views, params);
    }

    /// A pipeline's kernels kept for the CPU go with it (a new pipeline
    /// may come at the same address).
    fn forgetCpu(e: *Engine, p: *const raster.Pipeline) void {
        for (e.cpu_kept[0..e.cpu_nkept]) |*c| {
            if (c.p == p) c.p = null;
        }
    }

    /// What a pipeline's kernels are built from (its shaders): a kept
    /// kernel of another pipeline at the same address does not match.
    fn pipeSig(p: *const raster.Pipeline) u64 {
        return std.hash.Wyhash.hash(p.vstride, std.mem.asBytes(&p.shaders));
    }

    fn keptCpu(e: *Engine, st: Stage, p: *const raster.Pipeline, v: raster.Variant, kind: raster.SetupKind) ?*const CpuKernel {
        const sig = pipeSig(p);
        for (e.cpu_kept[0..e.cpu_nkept]) |*c| {
            if (c.p == p and c.sig == sig and c.st == @intFromEnum(st) and std.meta.eql(c.v, v) and c.kind == kind) return c;
        }
        return null;
    }

    /// A kernel just built kept for the next draws (the room full: all of
    /// them let go, then this one).
    fn keepCpu(e: *Engine, st: Stage, p: *const raster.Pipeline, v: raster.Variant, kind: raster.SetupKind, k: *const kir.Kernel) ?*const CpuKernel {
        const code = k.code();
        if (code.len > e.cpu_insts.len) return null;
        if (e.cpu_used + code.len > e.cpu_insts.len or e.cpu_nkept == CPU_KERNELS) {
            e.cpu_used = 0;
            e.cpu_nkept = 0;
        }
        @memcpy(e.cpu_insts[e.cpu_used..][0..code.len], code);
        const c = &e.cpu_kept[e.cpu_nkept];
        c.* = .{ .p = p, .sig = pipeSig(p), .st = @intFromEnum(st), .v = v, .kind = kind, .off = @intCast(e.cpu_used), .len = @intCast(code.len), .nv = k.nv, .group = k.group, .shared = k.shared_bytes };
        e.cpu_used += code.len;
        e.cpu_nkept += 1;
        return c;
    }

    fn runCpuFor(e: *Engine, st: Stage, p: *const raster.Pipeline, v: raster.Variant, kind: raster.SetupKind, groups: [3]u32, views: []const []u8, params: []const u32) bool {
        // (the pipeline's kernel as built before, else built now and kept)
        var run_code: []const kir.Inst = undefined;
        var run_nv: u16 = 0;
        var run_group: [3]u32 = undefined;
        var run_shared: u32 = 0;
        var k: kir.Kernel = undefined;
        // (a pipeline's stages only: the engine's own kernels have no pipeline)
        const per_pipe = switch (st) {
            .vertex, .setup, .raster, .stencil, .capture => true,
            .bin, .blit, .mip => false,
        };
        if (if (per_pipe) e.keptCpu(st, p, v, kind) else null) |c| {
            run_code = e.cpu_insts[c.off..][0..c.len];
            run_nv = c.nv;
            run_group = c.group;
            run_shared = c.shared;
        } else {
            k = e.buildFor(st, p, v, kind);
            k.finish() catch |err| {
                e.why_pipe = err;
                report.say(.pipeline, "a {s} kernel does not build ({s}): the draw is dropped", .{ @tagName(st), @errorName(err) });
                return false;
            };
            run_code = k.code();
            run_nv = k.nv;
            run_group = k.group;
            run_shared = k.shared_bytes;
            if (per_pipe) _ = e.keepCpu(st, p, v, kind, &k);
        }
        var w = gpu.Work.init(e.cpu_work);
        var trap: gpu.interp.Trap = .{};
        var stats: gpu.interp.Stats = .{};
        gpu.interp.run(.{
            .code = run_code,
            .regs = run_nv,
            .group = run_group,
            .shared_bytes = run_shared,
            .groups = groups,
            .bindings = views,
            .params = params,
        }, gpu.interp_caps, &w, &trap, &stats) catch |err| {
            e.why_pipe = err;
            e.trap = trap;
            report.say(.pipeline, "a {s} kernel stopped on the CPU ({s} at {d}): the draw is dropped", .{ @tagName(st), @errorName(err), trap.pc });
            return false;
        };
        e.stats.cpu_lane_ops += stats.lane_ops;
        return true;
    }

    // ── Ops ────────────────────────────────────────────────────────────────

    /// glBlitFramebuffer's pixels from src into dst (see blitKernel): on
    /// the GPU, or the same kernel on the CPU. False when it can run
    /// nowhere (the CPU has no scratch). src and dst must be apart.
    pub fn blit(e: *Engine, src: *Image, dst: *Image, b: Blit) bool {
        const a = b.rect.meet(dst.bounds());
        if (a.empty()) return true;
        // (a block-linear colour image: its pixels where its GOBs put them,
        // B_SBL / B_DBL; a block-linear depth image (the 3D engine's, a
        // float one's S8 plane): not blitted yet)
        if ((src.layout.block and !src.format.renderable()) or (dst.layout.block and !dst.format.renderable()) or src.depth_float or dst.depth_float) {
            report.say(.pipeline, "a blit of a block-linear depth image (the 3D engine's): not done", .{});
            return false;
        }
        if (!blitLayout(src) or !blitLayout(dst)) {
            report.say(.pipeline, "a blit of a block-linear image of 8- or 16-bit texels (Blackwell's GOBs): not done", .{});
            return false;
        }
        const color = src.format.renderable() and dst.format.renderable();
        const d0: i32 = @intCast(dst.rowOf(a.y0));
        var p: [BLIT_PARAMS]u32 = undefined;
        p[B_DX0] = a.x0;
        p[B_DY0] = a.y0;
        p[B_W] = a.width();
        p[B_DSTRIDE] = dst.stride;
        p[B_DBPP] = dst.format.bytes();
        p[B_DROW] = @bitCast(d0);
        p[B_DSTEP] = @bitCast(@as(i32, if (dst.top_down) -1 else 1));
        p[B_SSTRIDE] = src.stride;
        p[B_SBPP] = src.format.bytes();
        p[B_STOPDOWN] = @intFromBool(src.top_down);
        p[B_SHEIGHT] = src.height;
        p[B_SWIDTH] = src.width;
        p[B_MAPX] = @bitCast(b.dx0);
        p[B_MAPX + 1] = @bitCast(b.sx0);
        p[B_MAPX + 2] = @bitCast(b.scale_x);
        p[B_MAPY] = @bitCast(b.dy0);
        p[B_MAPY + 1] = @bitCast(b.sy0);
        p[B_MAPY + 2] = @bitCast(b.scale_y);
        p[B_LINEAR] = @intFromBool(b.linear and src.samples == 1);
        p[B_SSWAP] = @intFromBool(color and src.format == .bgra8);
        p[B_DSWAP] = @intFromBool(color and dst.format == .bgra8);
        p[B_SET] = if (color and (setOf(src) != 0 or src.format.channels() < 4)) 0xff00_0000 else 0;
        p[B_WMASK] = b.wmask;
        p[B_SPIX] = src.format.bytes() * src.samples;
        p[B_SSAMPLES] = src.samples;
        p[B_SSHIFT] = std.math.log2_int(u32, src.samples);
        p[B_SAVG] = @intFromBool(color);
        p[B_SBL] = raster.colourBlWord(src);
        p[B_DBL] = raster.colourBlWord(dst);
        const groups = [3]u32{ divUp(a.width(), GROUP), a.height(), 1 };
        const regs = [_]Region{rowsOf(dst, a.y0, a.y1)};
        var checking = false;
        if (e.gpuUsable(src) and e.gpuUsable(dst)) checking = e.checkFirst(.blit, @as(u64, a.width()) * a.height(), &regs);
        if (e.gpuUsable(src) and e.gpuUsable(dst)) {
            const bufs = [_]*Image{ src, dst };
            e.recordProg(&e.progs[@backingInt(Prog.blit)], groups, &bufs, 0b10, &p, null);
            if (!checking) return true;
            checking = e.checkSwap(&regs);
        }
        const done = cpu: {
            if (e.cpu_work.len == 0) break :cpu false;
            e.fetchAll(src);
            e.fetchAll(dst);
            e.stats.cpu_ops += 1;
            const views = [_][]u8{ src.buf.cpu, dst.buf.cpu };
            // (a pipeline the blit kernel ignores)
            if (!e.runCpu(.blit, undefined, groups, &views, &p)) break :cpu false;
            e.wrote(dst, 0, dst.buf.cpu.len);
            break :cpu true;
        };
        if (!checking) return done;
        if (!done) {
            e.checkGiveBack(&regs);
            return true;
        }
        e.checkCompare(&regs, "a blit", "");
        return true;
    }

    /// Pixels of `rect` (GL's coordinates, inside img) become
    /// (pixel & keep) | (value & ~keep).
    /// A multisampled image's pixels in `rect` resolved into the same
    /// pixels of a single-sampled one (Vulkan's resolve attachments and
    /// vkCmdResolveImage, GL's blit of a multisampled framebuffer): colour
    /// samples averaged (each byte, rounded half up), depth and stencil
    /// sample 0's. A blit at 1:1.
    pub fn resolve(e: *Engine, src: *Image, dst: *Image, rect: Rect) bool {
        const x0: i32 = @intCast(rect.x0);
        const y0: i32 = @intCast(rect.y0);
        return e.blit(src, dst, .{ .rect = rect, .dx0 = x0, .sx0 = @floatFromInt(x0), .scale_x = 1, .dy0 = y0, .sy0 = @floatFromInt(y0), .scale_y = 1 });
    }

    /// A depth-stencil image's pixels as d24s8's words say (depth in the
    /// low 24 bits, stencil in the top 8; a float depth image's planes
    /// given each its part: fillDepth).
    pub fn fill(e: *Engine, img: *Image, rect: Rect, value: u32, keep: u32) void {
        if (img.depth_float) {
            const depth: ?f32 = if (keep & 0x00ff_ffff != 0x00ff_ffff) @as(f32, @floatFromInt(value & 0x00ff_ffff)) / 16777215.0 else null;
            return e.fillDepth(img, rect, depth, @truncate(value >> 24), @truncate(~keep >> 24));
        }
        e.fillPlane(img, rect, value, keep, img.*, 0, .{});
    }

    /// A clear of a float colour target (Format.floatTarget) to `words`,
    /// its channels' bits (as many as its texel has 32-bit words): the
    /// image filled as words, each texel's word i words[i].
    pub fn fillWords(e: *Engine, img: *Image, rect: Rect, words: [4]u32) void {
        const n = img.format.bytes() / 4;
        if (n <= 1) return e.fill(img, rect, words[0], 0);
        var plane = img.*;
        plane.format = .r32f;
        e.fillPlane(img, rect, words[0], 0, plane, 0, .{ .words = words, .n = n });
    }

    /// A depth clear of a depth-stencil image: `depth` (0..1) where not
    /// null, the stencil's `smask` bits from `stencil`. A float depth
    /// image (Image.depth_float) gets the depth's float bits in its ZF32
    /// plane and the stencil in its S8 plane, each a fill of its own; a
    /// packed one its d24s8 words.
    pub fn fillDepth(e: *Engine, img: *Image, rect: Rect, depth: ?f32, stencil: u8, smask: u8) void {
        if (!img.depth_float) {
            var value: u32 = @as(u32, stencil & smask) << 24;
            var written: u32 = @as(u32, smask) << 24;
            if (depth) |z| {
                value |= unorm24(z);
                written |= 0x00ff_ffff;
            }
            return e.fillPlane(img, rect, value, ~written, img.*, 0, .{});
        }
        if (depth) |z| e.fillPlane(img, rect, depthBits(z), 0, img.*, 0, .{});
        if (smask != 0) {
            var s8 = img.*;
            s8.format = .r8;
            s8.stride = img.s8Pitch();
            s8.layout = img.s8Layout();
            e.fillPlane(img, rect, stencil & smask, ~@as(u32, smask) & 0xff, s8, img.s8_at, .{});
        }
    }

    /// Pixels of `rect` of `plane` (img's memory as one plane of it: img
    /// itself, or a float depth image's S8 plane from byte `base`).
    /// `pat`: a texel of pat.n words (a float target's: fillWords), the
    /// plane taken as words, word i of each texel pat.words[i].
    fn fillPlane(e: *Engine, img: *Image, rect: Rect, value: u32, keep: u32, plane: Image, base: u32, pat: Pattern) void {
        const a0 = rect.meet(img.bounds());
        if (a0.empty() or keep == 0xffff_ffff) return;
        // (multisampled: every sample of the pixels, the row's samples side
        // by side; a texel of pat.n words: its words side by side)
        const ns = img.samples * pat.n;
        const a = Rect{ .x0 = a0.x0 * ns, .y0 = a0.y0, .x1 = a0.x1 * ns, .y1 = a0.y1 };
        var flat = plane;
        flat.width *= ns;
        flat.samples = 1;
        const op = CpuOp{ .fill = .{ .img = flat, .rect = a, .value = value & ~keep, .keep = keep, .base = base, .pat = pat } };
        if (!e.gpuUsable(img)) {
            e.settle(img);
            return e.cpuDo(op);
        }
        // (memory rows: a top-down image's GL rows are flipped)
        const y0 = if (img.top_down) img.height - a.y1 else a.y0;
        const groups = [3]u32{ std.math.divCeil(u32, a.width(), GROUP) catch unreachable, a.height(), 1 };
        const pw = if (pat.n > 1) pat.words else [4]u32{ value & ~keep, 0, 0, 0 };
        const p = [_]u32{ a.x0, y0, a.width(), plane.stride, value & ~keep, keep, plane.format.bytes(), raster.colourBlWord(&plane), base, pat.n - 1, pw[0], pw[1], pw[2], pw[3] };
        const prog: Prog = if (keep == 0) .fill else .fill_masked;
        const regs = [_]Region{rowsOf(img, a.y0, a.y1)};
        const checking = e.checkFirst(prog, @as(u64, a.width()) * a.height(), &regs);
        if (!e.gpuUsable(img)) return e.cpuDo(op);
        e.record(prog, groups, &.{img}, &p, op);
        if (!checking) return;
        const kept = e.checkSwap(&regs);
        e.cpuDo(op);
        if (kept) e.checkCompare(&regs, if (keep == 0) "a fill" else "a masked fill", "");
    }

    /// Whether this run of engine kernel `prog` is checked (counted, the
    /// regions saved).
    fn checkFirst(e: *Engine, prog: Prog, px: u64, regs: []const Region) bool {
        const i = @backingInt(prog);
        if (!e.wantCheck(e.prog_checked[i], px)) return false;
        e.prog_checked[i] += 1;
        return e.checkSave(regs);
    }

    /// w x h pixels from (sx, sy) in src to (dx, dy) in dst (GL's
    /// coordinates; both inside their images), converted between rgba8
    /// and bgra8, or to fewer channels (R8 and RG8 from either). src and
    /// dst may be the same image only apart.
    pub fn copy(e: *Engine, src: *Image, sx_px: u32, sy: u32, dst: *Image, dx_px: u32, dy: u32, w_px: u32, h: u32) void {
        if (w_px == 0 or h == 0) return;
        std.debug.assert(sx_px + w_px <= src.width and sy + h <= src.height and dx_px + w_px <= dst.width and dy + h <= dst.height);
        // (multisampled, both alike: each pixel's samples copied)
        std.debug.assert(src.samples == dst.samples);
        const ns = src.samples;
        const sx = sx_px * ns;
        const dx = dx_px * ns;
        const w = w_px * ns;
        var fs = src.*;
        var fd = dst.*;
        fs.width *= ns;
        fd.width *= ns;
        fs.samples = 1;
        fd.samples = 1;
        const op = CpuOp{ .copy = .{ .src = fs, .sx = sx, .sy = sy, .dst = fd, .dx = dx, .dy = dy, .w = w, .h = h } };
        if (!e.gpuUsable(src) or !e.gpuUsable(dst)) {
            e.settle(src);
            e.settle(dst);
            return e.cpuDo(op);
        }
        const s0: i32 = @intCast(src.rowOf(sy));
        const d0: i32 = @intCast(dst.rowOf(dy));
        const ss: i32 = if (src.top_down) -1 else 1;
        const ds: i32 = if (dst.top_down) -1 else 1;
        // (texels wider than a word, 8 or 16 bytes, always rows: copied as
        // that many words each, as they are: the kernel moves a word a
        // pixel, and a float texture's copy kept its first channel alone)
        const n: u32 = if (src.format.bytes() > 4 and src.format == dst.format) src.format.bytes() / 4 else 1;
        const keep: u32 = if (n > 1) 0xffff_ffff else keepOf(src.format, dst.format);
        const set: u32 = if (n > 1) 0 else setOf(src);
        const sbpp: u32 = if (n > 1) 4 else src.format.bytes();
        const dbpp: u32 = if (n > 1) 4 else dst.format.bytes();
        const p = [_]u32{ sx * n, @bitCast(s0), @bitCast(ss), src.stride, dx * n, @bitCast(d0), @bitCast(ds), dst.stride, w * n, keep, ~keep, set, sbpp, dbpp, raster.colourBlWord(src), raster.colourBlWord(dst) };
        const regs = [_]Region{rowsOf(dst, dy, dy + h)};
        const checking = e.checkFirst(.copy, @as(u64, w) * h, &regs);
        if (!e.gpuUsable(src) or !e.gpuUsable(dst)) return e.cpuDo(op);
        e.record(.copy, .{ std.math.divCeil(u32, w * n, GROUP) catch unreachable, h, 1 }, &.{ src, dst }, &p, op);
        if (!checking) return;
        const kept = e.checkSwap(&regs);
        e.cpuDo(op);
        if (kept) e.checkCompare(&regs, "a copy", "");
    }

    /// Rows of pixels from the CPU into img's rectangle (x, y, w, h: GL's
    /// coordinates, inside img). Source row j (GL row y + j) starts at
    /// `src[j * src_stride ..]`, in `src_format` (converted to img's).
    pub fn write(e: *Engine, img: *Image, x: u32, y: u32, w: u32, h: u32, src: []const u8, src_stride: usize, src_format: Format) void {
        if (w == 0 or h == 0) return;
        if (img.layout.block and img.format.renderable()) _ = e.toRows(img, "an upload into it (texSubImage)");
        e.settle(img);
        // (the same format: rows copied; rgba8 and bgra8: red and blue swapped)
        const bpp: usize = img.format.bytes();
        const raw = src_format == img.format;
        const swap = !raw and keepOf(src_format, img.format) != 0xffff_ffff;
        const dw = img.words();
        for (0..h) |j| {
            const row = img.rowOf(y + @as(u32, @intCast(j)));
            const off = @as(usize, row) * img.stride + @as(usize, x) * bpp;
            const len = @as(usize, w) * bpp;
            if (img.gpuWrote()) e.fromDevice(img, off, len);
            const s = src[j * src_stride ..][0..len];
            if (raw) {
                @memcpy(img.buf.cpu[off..][0..len], s);
            } else {
                const base = off / 4;
                for (0..w) |i| {
                    const v = std.mem.readInt(u32, s[i * 4 ..][0..4], .little);
                    dw[base + i] = if (swap) swapRB(v) else v;
                }
            }
            e.toDevice(img, off, len);
        }
        e.stats.cpu_ops += 1;
    }

    /// Rows of img's rectangle (GL's coordinates, inside img) to the CPU:
    /// GL row y + j at `dst[j * dst_stride ..]`, in `want`: RGBA8 or
    /// BGRA8 (converted: what an R8 or RG8 image lacks is 0, alpha 1), or
    /// img's own format.
    pub fn read(e: *Engine, img: *Image, x: u32, y: u32, w: u32, h: u32, dst: []u8, dst_stride: usize, want: Format) void {
        if (w == 0 or h == 0) return;
        // (what the GPU drew into an image in VRAM or block linear: its
        // rectangle copied to rows by the GPU, one wait; else the image
        // copied down whole after its draws, a second wait, and each pixel
        // found in its GOB by the CPU)
        if (img.gpuWrote() and (img.vram != null or img.layout.block)) {
            var rb: Readback = .{};
            if (e.readStart(img, x, y, w, h, want, &rb)) {
                if (e.readFinish(&rb, dst, dst_stride)) return;
            }
        }
        e.settle(img);
        const swap = keepOf(img.format, want) != 0xffff_ffff;
        const sb = img.format.bytes();
        const db = want.bytes();
        // (opaque: an image without alpha, or one of fewer channels read
        // as RGBA; read as itself, its bytes alone are kept)
        const set: u32 = if (img.format.renderable() and (setOf(img) != 0 or img.format.channels() < 4)) 0xff00_0000 else 0;
        if (img.depth_float) {
            // (a float depth image read as d24s8's words: the depth as its
            // 24 bits, the stencil from its plane; readDepthBits: the
            // floats themselves)
            if (img.gpuWrote()) e.fromDevice(img, 0, img.buf.cpu.len);
            for (0..h) |j| {
                const d = dst[j * dst_stride ..][0 .. @as(usize, w) * db];
                for (0..w) |i| {
                    const zs = depthStencilAt(img, x + @as(u32, @intCast(i)), y + @as(u32, @intCast(j)));
                    putPixel(d[i * db ..], db, floatTo24(zs.bits) | (@as(u32, zs.stencil) << 24));
                }
            }
            e.stats.cpu_ops += 1;
            return;
        }
        if (img.layout.block) {
            // (block linear: each pixel where its GOB puts it)
            if (img.gpuWrote()) e.fromDevice(img, 0, img.buf.cpu.len);
            for (0..h) |j| {
                const row = img.rowOf(y + @as(u32, @intCast(j)));
                const d = dst[j * dst_stride ..][0 .. @as(usize, w) * db];
                for (0..w) |i| {
                    const at = blocklinear.addressCpu(img.stride, img.layout.gobs_log2, img.layout.swizzle, (x + @as(u32, @intCast(i))) * sb, row);
                    // (8- and 16-byte texels, a float target's: as they
                    // are, whole in their GOB's 16-byte run)
                    if (sb > 4 and sb == db) {
                        @memcpy(d[i * db ..][0..db], img.buf.cpu[at..][0..sb]);
                        continue;
                    }
                    const v = getPixel(img.buf.cpu[at..], sb) | set;
                    putPixel(d[i * db ..], db, if (swap) swapRB(v) else v);
                }
            }
            e.stats.cpu_ops += 1;
            return;
        }
        for (0..h) |j| {
            const row = img.rowOf(y + @as(u32, @intCast(j)));
            const off = @as(usize, row) * img.stride + @as(usize, x) * sb;
            if (img.gpuWrote()) e.fromDevice(img, off, @as(usize, w) * sb);
            const s = img.buf.cpu[off..][0 .. @as(usize, w) * sb];
            const d = dst[j * dst_stride ..][0 .. @as(usize, w) * db];
            if (sb > 4 and sb == db) {
                // (8- and 16-byte texels: as they are)
                @memcpy(d, s);
                continue;
            }
            if (sb == 4 and db == 4) {
                // (words, as most reads are)
                const sw = img.words()[off / 4 ..][0..w];
                for (sw, 0..) |word, i| {
                    const v = word | set;
                    std.mem.writeInt(u32, d[i * 4 ..][0..4], if (swap) swapRB(v) else v, .little);
                }
                continue;
            }
            for (0..w) |i| {
                const v = getPixel(s[i * sb ..], sb) | set;
                putPixel(d[i * db ..], db, if (swap) swapRB(v) else v);
            }
        }
        e.stats.cpu_ops += 1;
    }

    /// A read begun (readStart): the GPU copies the rectangle into rows of
    /// host memory in a batch now running; readFinish waits for it (or
    /// finds it done) and hands the rows over.
    pub const Readback = struct {
        rows: Image = .{},
        mark: u64 = 0,
        slot: u8 = 0,
        pub fn pending(rb: *const Readback) bool {
            return rb.rows.live();
        }
    };

    /// Host memory for reads' rows, kept (a frame's target read each
    /// frame: no buffer made and freed each time), READ_SLOTS reads begun
    /// at once at most.
    const ReadSlot = struct { buf: gpu.Buffer = .{}, used: bool = false, last: u64 = 0 };

    fn readSlot(e: *Engine, bytes: usize) ?u8 {
        var pick: ?usize = null;
        for (&e.read_slots, 0..) |*sl, i| {
            if (sl.used) continue;
            if (sl.buf.cpu.len >= bytes) {
                pick = i;
                break;
            }
            if (pick == null) pick = i;
        }
        const i = pick orelse return null;
        const sl = &e.read_slots[i];
        if (sl.buf.cpu.len < bytes) {
            if (sl.buf.cpu.len != 0) e.freeBytes(sl.buf, false, sl.last);
            sl.* = .{};
            const b = e.dev.?.alloc(std.mem.alignForward(usize, bytes, 1 << 20), .host) catch return null;
            if (b.cpu.len < bytes or b.gpu == 0) {
                e.dev.?.free(b);
                return null;
            }
            sl.buf = b;
        }
        sl.used = true;
        return @intCast(i);
    }

    /// Begins reading img's rectangle (GL's coordinates, inside it) in
    /// `want` (RGBA8 or BGRA8): the GPU's copy recorded after everything
    /// recorded before, and run now; the CPU goes on. A caller that reads
    /// a frame's target each frame (a game drawing on the CPU over it, a
    /// window shown) begins frame N's read after its draws and finishes it
    /// while or after frame N+1 is drawn: the GPU's time for frame N is
    /// not waited for. False (nothing begun): no GPU, or an image or
    /// format the GPU's copy does not take: read it with `read`.
    pub fn readStart(e: *Engine, img: *Image, x: u32, y: u32, w: u32, h: u32, want: Format, rb: *Readback) bool {
        rb.* = .{};
        if (w == 0 or h == 0 or !e.onGpu() or !e.gpuUsable(img)) return false;
        if (!img.format.isColor() or !want.isColor() or img.depth_float or img.samples != 1) return false;
        if (x + w > img.width or y + h > img.height) return false;
        // (rows of host memory the engine keeps: never VRAM)
        const stride = w * want.bytes();
        const slot = e.readSlot(@as(usize, stride) * h) orelse return false;
        const sl = &e.read_slots[slot];
        var b = sl.buf;
        b.cpu = b.cpu[0 .. @as(usize, stride) * h];
        b.bytes = b.cpu.len;
        rb.rows = wrap(b, w, h, stride, want, false);
        rb.slot = slot;
        e.copy(img, x, y, &rb.rows, 0, 0, w, h);
        sl.last = e.batch;
        rb.mark = e.mark();
        return true;
    }

    /// Whether readStart's copy is done (readFinish then does not wait).
    pub fn readDone(e: *Engine, rb: *const Readback) bool {
        return !rb.pending() or e.markDone(rb.mark);
    }

    /// The rows readStart began into `dst` (row j at dst[j * dst_stride
    /// ..], the rectangle's GL row y + j, as `read` puts them), once the
    /// GPU's copy is done (waited for); its memory given back. False: the
    /// GPU was lost first (nothing read: read again with `read`).
    pub fn readFinish(e: *Engine, rb: *Readback, dst: []u8, dst_stride: usize) bool {
        if (!rb.pending()) return false;
        defer e.readCancel(rb);
        e.wait_why = .read;
        e.waitBatch(rb.mark);
        if (e.lost) return false;
        const rows = &rb.rows;
        const n = @as(usize, rows.width) * rows.format.bytes();
        e.fromDevice(rows, 0, rows.buf.cpu.len);
        for (0..rows.height) |j| {
            @memcpy(dst[j * dst_stride ..][0..n], rows.buf.cpu[@as(usize, rows.rowOf(@intCast(j))) * rows.stride ..][0..n]);
        }
        e.stats.cpu_ops += 1;
        return true;
    }

    /// Lets a begun read go (its rows never read; its memory the next
    /// read's, after the GPU's copy into it).
    pub fn readCancel(e: *Engine, rb: *Readback) void {
        if (rb.pending()) e.read_slots[rb.slot].used = false;
        rb.* = .{};
    }

    /// A depth-stencil image's depth words of a rectangle (GL's
    /// coordinates), row by row into `out` (w a row): a float depth
    /// image's float bits, a packed one's 24 bits; and the stencil bytes
    /// into `stencil` when given.
    pub fn readDepthBits(e: *Engine, img: *Image, x: u32, y: u32, w: u32, h: u32, out: []u32, stencil: ?[]u8) void {
        e.settle(img);
        if (img.gpuWrote()) e.fromDevice(img, 0, img.buf.cpu.len);
        for (0..h) |j| {
            for (0..w) |i| {
                const zs = depthStencilAt(img, x + @as(u32, @intCast(i)), y + @as(u32, @intCast(j)));
                out[j * w + i] = zs.bits;
                if (stencil) |s| s[j * w + i] = zs.stencil;
            }
        }
    }

    /// img's bytes [off, off + len) for the CPU, once no batch in flight
    /// uses img (fetched, if the GPU wrote it). After the CPU writes into
    /// it: `wrote`.
    pub fn hostView(e: *Engine, img: *Image, off: usize, len: usize) []u8 {
        e.rowsForCpu(img);
        e.settle(img);
        if (img.gpuWrote()) e.fromDevice(img, off, len);
        return img.buf.cpu[off..][0..len];
    }

    /// The same at once, whatever batches in flight use img (GL's
    /// MAP_UNSYNCHRONIZED_BIT: the caller keeps off what they use).
    pub fn hostViewNow(e: *Engine, img: *Image, off: usize, len: usize) []u8 {
        e.rowsForCpu(img);
        if (img.gpuWrote()) e.fromDevice(img, off, len);
        return img.buf.cpu[off..][0..len];
    }

    /// A render target made block linear (promote) back to rows before
    /// the CPU takes its bytes as rows (hostView's callers: GL's texture
    /// re-specification, CopyImageSubData's CPU form, ...).
    fn rowsForCpu(e: *Engine, img: *Image) void {
        if (img.layout.block and img.format.targetable() and img.share == null and !img.depth_float)
            _ = e.toRows(img, "the CPU took its bytes as rows (a texture re-specified or copied by the CPU)");
    }

    /// Whether a batch not known done uses img. The device is asked only
    /// for an image a batch not yet known done used: its fence is a system
    /// call (17 us in Galaxy's VM), and most writes are to buffers no
    /// batch reads (Direct3D's constant buffers, copied into each draw's
    /// uniforms by the CPU): Unigine Superposition's 22,000 writes a
    /// second spent 0.4 s a second asking.
    pub fn busy(e: *Engine, img: *const Image) bool {
        if (img.lastBatch() <= e.done_upto) return false;
        e.poll();
        return img.lastBatch() > e.done_upto;
    }

    /// The CPU wrote img's bytes [off, off + len) (in a hostView): handed
    /// to the GPU.
    pub fn wrote(e: *Engine, img: *const Image, off: usize, len: usize) void {
        e.toDevice(img, off, len);
    }

    /// `n` bytes of buffer `src` at `soff` to buffer `dst` at `doff`
    /// (Direct3D's copies between buffers) on the GPU, in the open batch
    /// after what it holds: both the GPU's, not one buffer, whole words.
    /// False: not so, for the caller to copy through the CPU (readBytes,
    /// writeBytes), which waited for all the GPU's work whenever it had
    /// written the source.
    pub fn copyBytes(e: *Engine, src: *Image, soff: usize, dst: *Image, doff: usize, n: usize) bool {
        if (n == 0) return true;
        if (!e.gpuUsable(src) or !e.gpuUsable(dst) or src.buf.gpu == dst.buf.gpu or e.check.mem.len != 0) return false;
        if ((soff | doff | n) % 4 != 0 or soff + n > src.buf.cpu.len or doff + n > dst.buf.cpu.len or n / 4 > std.math.maxInt(u32)) return false;
        const words: u32 = @intCast(n / 4);
        const groups = (words + GROUP - 1) / GROUP;
        const gx = @min(groups, 32768);
        const gy = (groups + gx - 1) / gx;
        const p = [_]u32{ @intCast(soff), @intCast(doff), words, gx };
        e.recordProg(&e.progs[@backingInt(Prog.words)], .{ gx, gy, 1 }, &.{ src, dst }, 0b10, &p, null);
        return true;
    }

    /// Bytes from the CPU into a GL buffer's storage at `off`.
    pub fn writeBytes(e: *Engine, b: *Image, off: usize, src: []const u8) void {
        if (src.len == 0) return;
        e.settle(b);
        if (b.gpuWrote()) e.fromDevice(b, off, src.len);
        @memcpy(b.buf.cpu[off..][0..src.len], src);
        e.toDevice(b, off, src.len);
    }

    /// A GL buffer's bytes at `off` to the CPU.
    pub fn readBytes(e: *Engine, b: *Image, off: usize, dst: []u8) void {
        if (dst.len == 0) return;
        e.settle(b);
        if (b.gpuWrote()) e.fromDevice(b, off, dst.len);
        @memcpy(dst, b.buf.cpu[off..][0..dst.len]);
    }

    // ── Images in VRAM ─────────────────────────────────────────────────────

    /// An image its maker laid out in newBuffer's memory (a texture's
    /// levels and layers, block-compressed or not: galaxy-pe's) moved to
    /// VRAM as the engine's own images are, where images go there.
    /// Superposition's materials (BC-compressed, every one) were sampled
    /// across the bus in system memory.
    pub fn intoVram(e: *Engine, img: *Image) void {
        e.toVram(img);
    }

    /// An image the CPU reads back (Direct3D's staging textures) kept in
    /// system memory, where the GPU's copies into it land: a read then
    /// waits for those alone. In VRAM each read copied it down behind
    /// all the work queued since, and waited for that (Unigine
    /// Superposition's, a read a frame, the GPU drained each time).
    pub fn outOfVram(e: *Engine, img: *Image) void {
        e.fromVram(img);
    }

    /// `img` (just made, the engine's, a buffer of its own) moved to VRAM
    /// where images go there: its memory now the shadow, all of which VRAM
    /// takes at its first GPU use. Left where it is when VRAM has no room.
    fn toVram(e: *Engine, img: *Image) void {
        if (!e.vram_images or !e.onGpu() or img.pooled or img.share != null or !img.own or img.vram != null) return;
        const n = img.buf.cpu.len;
        if (n == 0 or n % 4 != 0) return;
        const v = if (e.slabOf(img.buf)) |slab| e.slabVram(slab, img.buf, n) orelse return else e.dev.?.alloc(n, .device) catch return;
        if (v.gpu == 0) {
            e.dev.?.free(v);
            return;
        }
        img.host = img.buf;
        img.vram = v;
        img.buf = .{ .gpu = v.gpu, .cpu = img.host.cpu, .bytes = img.host.bytes, .handle = v.handle, .kind = .device };
        img.track.dirty_lo = 0;
        img.track.dirty_hi = n;
        e.vram_count += 1;
    }

    /// A slab object's place in the slab's VRAM twin (made now if it is
    /// not yet), or null (Config.vram_slabs off, no VRAM for it).
    fn slabVram(e: *Engine, slab: *Slab, b: gpu.Buffer, n: usize) ?gpu.Buffer {
        if (!e.vram_slabs) return null;
        if (slab.vram.gpu == 0) {
            const v = e.dev.?.alloc(slab.buf.cpu.len, .device) catch return null;
            if (v.gpu == 0 or v.bytes < slab.buf.cpu.len) {
                e.dev.?.free(v);
                return null;
            }
            slab.vram = v;
        }
        const off = @intFromPtr(b.cpu.ptr) - @intFromPtr(slab.buf.cpu.ptr);
        return .{ .gpu = slab.vram.gpu + off, .bytes = n, .handle = slab.vram.handle, .kind = slab.vram.kind };
    }

    /// `img` back in system memory (its shadow made current): an image
    /// shared beyond the engine (an EGLImage's dma-buf) is one buffer.
    fn fromVram(e: *Engine, img: *Image) void {
        const v = img.vram orelse return;
        e.settle(img);
        e.vramOut(img);
        e.freeBytes(v, false, img.track.last);
        img.buf = img.host;
        img.vram = null;
        img.host = .{};
        img.track.shadow_old = false;
        img.track.dirty_lo = 0;
        img.track.dirty_hi = 0;
        e.vram_count -|= 1;
    }

    /// What the CPU wrote of `img`'s shadow, up to VRAM ahead of its next
    /// GPU use (in the open batch, before that use).
    fn vramIn(e: *Engine, img: *Image) void {
        const v = img.vram orelse return;
        const t = img.trk();
        if (t.dirty_hi <= t.dirty_lo) return;
        const lo = std.mem.alignBackward(usize, t.dirty_lo, 4);
        const hi = @min(std.mem.alignForward(usize, t.dirty_hi, 4), img.host.cpu.len);
        t.dirty_lo = 0;
        t.dirty_hi = 0;
        e.recordWords(img.host, lo, v, lo, hi - lo);
        t.last = e.batch;
    }

    /// `img`'s VRAM down into its shadow if the GPU wrote it since (the
    /// open batch run and waited for).
    fn vramOut(e: *Engine, img: *Image) void {
        const v = img.vram orelse return;
        const t = img.trk();
        if (!t.shadow_old) return;
        t.shadow_old = false;
        e.recordWords(v, 0, img.host, 0, img.host.cpu.len);
        t.last = e.batch;
        e.wait_why = .read;
        e.finish();
    }

    /// A gfx_words dispatch in the open batch: `bytes` (whole words) from
    /// src + soff to dst + doff.
    fn recordWords(e: *Engine, src: gpu.Buffer, soff: usize, dst: gpu.Buffer, doff: usize, bytes: usize) void {
        const n: u32 = @intCast(bytes / 4);
        if (n == 0) return;
        e.room();
        const groups = (n + GROUP - 1) / GROUP;
        const gx = @min(groups, 32768);
        const gy = (groups + gx - 1) / gx;
        const i = e.n_ops;
        e.op_bufs[i][0] = src;
        e.op_bufs[i][1] = dst;
        const p = [_]u32{ @intCast(soff), @intCast(doff), n, gx };
        @memcpy(e.op_params[i][0..p.len], &p);
        e.ops[i] = .{ .prog = &e.progs[@backingInt(Prog.words)], .groups = .{ gx, gy, 1 }, .buffers = e.op_bufs[i][0..2], .params = e.op_params[i][0..p.len] };
        e.op_tag[i] = e.tag;
        e.op_cpu[i] = null;
        e.n_ops += 1;
        e.stats.dispatches += 1;
        e.stats.vram_copies += 1;
        e.stats.vram_bytes += bytes;
    }

    fn toDevice(e: *Engine, img: *const Image, off: usize, len: usize) void {
        if (img.vram != null) {
            // (noted: VRAM takes it before the image's next GPU use)
            const t = @constCast(img).trk();
            if (t.dirty_hi <= t.dirty_lo) {
                t.dirty_lo = off;
                t.dirty_hi = off + len;
            } else {
                t.dirty_lo = @min(t.dirty_lo, off);
                t.dirty_hi = @max(t.dirty_hi, off + len);
            }
            e.hostToDevice(img.host, off, len);
            return;
        }
        if (!e.gpuUsable(img)) return;
        if (e.slabOf(img.buf)) |slab| {
            const base = @intFromPtr(img.buf.cpu.ptr) - @intFromPtr(slab.buf.cpu.ptr);
            e.dev.?.toDevice(slab.buf, base + off, len);
            return;
        }
        if (img.share) |sh| {
            const base = @intFromPtr(img.buf.cpu.ptr) - @intFromPtr(sh.buf.cpu.ptr);
            e.dev.?.toDevice(sh.buf, base + off, len);
        } else e.dev.?.toDevice(img.buf, off, len);
    }

    /// An image's shadow handed to (taken from) the device: a slab
    /// object's as its place in the slab (the device knows the slab).
    fn hostToDevice(e: *Engine, b: gpu.Buffer, off: usize, len: usize) void {
        if (e.slabOf(b)) |slab| return e.dev.?.toDevice(slab.buf, @intFromPtr(b.cpu.ptr) - @intFromPtr(slab.buf.cpu.ptr) + off, len);
        e.dev.?.toDevice(b, off, len);
    }
    fn hostFromDevice(e: *Engine, b: gpu.Buffer, off: usize, len: usize) void {
        if (e.slabOf(b)) |slab| return e.dev.?.fromDevice(slab.buf, @intFromPtr(b.cpu.ptr) - @intFromPtr(slab.buf.cpu.ptr) + off, len);
        e.dev.?.fromDevice(b, off, len);
    }

    fn fromDevice(e: *Engine, img: *const Image, off: usize, len: usize) void {
        if (!e.gpuUsable(img)) return;
        if (img.vram != null) {
            e.vramOut(@constCast(img));
            e.hostFromDevice(img.host, off, len);
            return;
        }
        if (e.slabOf(img.buf)) |slab| {
            const base = @intFromPtr(img.buf.cpu.ptr) - @intFromPtr(slab.buf.cpu.ptr);
            e.dev.?.fromDevice(slab.buf, base + off, len);
            return;
        }
        if (img.share) |sh| {
            const base = @intFromPtr(img.buf.cpu.ptr) - @intFromPtr(sh.buf.cpu.ptr);
            e.dev.?.fromDevice(sh.buf, base + off, len);
        } else e.dev.?.fromDevice(img.buf, off, len);
    }

    // ── The CPU forms ──────────────────────────────────────────────────────

    fn cpuDo(e: *Engine, op_in: CpuOp) void {
        e.stats.cpu_ops += 1;
        var op = op_in;
        switch (op) {
            .fill => |*f| {
                const img = &f.img;
                const bpp = img.format.bytes();
                if (img.layout.block) {
                    // (a block-linear image or plane: pixel by pixel; each
                    // where the layout puts it, from the plane's first byte)
                    if (img.gpuWrote()) e.fromDevice(img, 0, img.buf.cpu.len);
                    var yy = f.rect.y0;
                    while (yy < f.rect.y1) : (yy += 1) {
                        var xx = f.rect.x0;
                        while (xx < f.rect.x1) : (xx += 1) {
                            const at = f.base + blocklinear.addressCpu(img.stride, img.layout.gobs_log2, img.layout.swizzle, xx * bpp, img.rowOf(yy));
                            const px = img.buf.cpu[at..];
                            putPixel(px, bpp, (getPixel(px, bpp) & f.keep) | f.pat.at(xx, f.value));
                        }
                    }
                    e.toDevice(img, 0, img.buf.cpu.len);
                    return;
                }
                var y = f.rect.y0;
                while (y < f.rect.y1) : (y += 1) {
                    const off = f.base + @as(usize, img.rowOf(y)) * img.stride + @as(usize, f.rect.x0) * bpp;
                    const len = @as(usize, f.rect.width()) * bpp;
                    // (the GPU's writes first, the CPU's after: a lost GPU
                    // leaves its memory as it was)
                    if (img.gpuWrote()) e.fromDevice(img, off, len);
                    if (bpp == 4) {
                        const row = img.words()[off / 4 ..][0..f.rect.width()];
                        for (row, f.rect.x0..) |*p, xx| p.* = (p.* & f.keep) | f.pat.at(@intCast(xx), f.value);
                    } else {
                        const row = img.buf.cpu[off..][0..len];
                        for (0..f.rect.width()) |i| {
                            const px = row[i * bpp ..];
                            putPixel(px, bpp, (getPixel(px, bpp) & f.keep) | f.value);
                        }
                    }
                    e.toDevice(img, off, len);
                }
            },
            .copy => |*c| {
                const swap = keepOf(c.src.format, c.dst.format) != 0xffff_ffff;
                const set = setOf(&c.src);
                const sb = c.src.format.bytes();
                const db = c.dst.format.bytes();
                if (c.src.layout.block or c.dst.layout.block) {
                    // (block linear on either side: pixel by pixel, each
                    // where its layout puts it)
                    if (c.src.gpuWrote()) e.fromDevice(&c.src, 0, c.src.buf.cpu.len);
                    if (c.dst.gpuWrote()) e.fromDevice(&c.dst, 0, c.dst.buf.cpu.len);
                    for (0..c.h) |j| {
                        const jj: u32 = @intCast(j);
                        const sr = c.src.rowOf(c.sy + jj);
                        const dr = c.dst.rowOf(c.dy + jj);
                        for (0..c.w) |i| {
                            const ii: u32 = @intCast(i);
                            const so = byteAt(&c.src, (c.sx + ii) * sb, sr);
                            const do_ = byteAt(&c.dst, (c.dx + ii) * db, dr);
                            // (8- and 16-byte texels, a float target's: as
                            // they are, whole in their GOB's 16-byte run)
                            if (sb > 4 and sb == db) {
                                @memcpy(c.dst.buf.cpu[do_..][0..db], c.src.buf.cpu[so..][0..sb]);
                                continue;
                            }
                            const v = getPixel(c.src.buf.cpu[so..], sb) | set;
                            putPixel(c.dst.buf.cpu[do_..], db, if (swap) swapRB(v) else v);
                        }
                    }
                    e.toDevice(&c.dst, 0, c.dst.buf.cpu.len);
                    return;
                }
                for (0..c.h) |j| {
                    const jj: u32 = @intCast(j);
                    const so = @as(usize, c.src.rowOf(c.sy + jj)) * c.src.stride + @as(usize, c.sx) * sb;
                    const do_ = @as(usize, c.dst.rowOf(c.dy + jj)) * c.dst.stride + @as(usize, c.dx) * db;
                    if (c.src.gpuWrote()) e.fromDevice(&c.src, so, @as(usize, c.w) * sb);
                    if (c.dst.gpuWrote()) e.fromDevice(&c.dst, do_, @as(usize, c.w) * db);
                    if (sb > 4 and sb == db) {
                        // (8- and 16-byte texels: the row as it is)
                        const n = @as(usize, c.w) * sb;
                        @memcpy(c.dst.buf.cpu[do_..][0..n], c.src.buf.cpu[so..][0..n]);
                    } else if (sb == 4 and db == 4) {
                        const sw = c.src.words();
                        const dw = c.dst.words();
                        for (0..c.w) |i| {
                            const v = sw[so / 4 + i] | set;
                            dw[do_ / 4 + i] = if (swap) swapRB(v) else v;
                        }
                    } else for (0..c.w) |i| {
                        const v = getPixel(c.src.buf.cpu[so + i * sb ..], sb) | set;
                        putPixel(c.dst.buf.cpu[do_ + i * db ..], db, if (swap) swapRB(v) else v);
                    }
                    e.toDevice(&c.dst, do_, @as(usize, c.w) * db);
                }
            },
        }
    }
};

// ── Tests (the CPU forms; the GPU's are tests/test_gfxapi.sig's) ──────────

test "engine: the pool hands out, takes back and reuses" {
    var mem: [4096]u8 align(128) = undefined;
    var p = Pool.init(&mem);
    const a = p.alloc(100).?;
    const b = p.alloc(1000).?;
    try std.testing.expect(@intFromPtr(b.ptr) >= @intFromPtr(a.ptr) + 128);
    try std.testing.expect(p.alloc(4096) == null);
    p.free(a);
    const c = p.alloc(64).?;
    try std.testing.expectEqual(@intFromPtr(a.ptr), @intFromPtr(c.ptr));
    p.free(b);
    p.free(c);
    try std.testing.expectEqual(@as(usize, 0), p.n);
    try std.testing.expect(p.alloc(4096) != null);
}

test "engine: on the CPU: fill with a mask, copy with a flip and a swap, write and read" {
    var mem: [64 * 1024]u8 align(64) = undefined;
    var e: Engine = undefined;
    e.init(.{ .pool = &mem });
    try std.testing.expect(!e.onGpu());
    var a = e.newImage(8, 4, .rgba8).?;
    var b = e.newImage(8, 4, .bgra8).?;
    b.top_down = true;
    e.fill(&a, a.bounds(), 0x4433_2211, 0);
    e.fill(&a, .{ .x0 = 2, .y0 = 1, .x1 = 4, .y1 = 2 }, 0xaabb_ccdd, 0xff00_0000);
    var px: [4]u8 = undefined;
    e.read(&a, 2, 1, 1, 1, &px, 4, .rgba8);
    try std.testing.expectEqualSlices(u8, &.{ 0xdd, 0xcc, 0xbb, 0x44 }, &px);
    // into the top-down bgra8 image: GL row 1 is its memory row 2
    e.copy(&a, 0, 0, &b, 0, 0, 8, 4);
    try std.testing.expectEqual(swapRB(0x44bb_ccdd), b.words()[2 * 8 + 2]);
    e.read(&b, 2, 1, 1, 1, &px, 4, .rgba8);
    try std.testing.expectEqualSlices(u8, &.{ 0xdd, 0xcc, 0xbb, 0x44 }, &px);
    // a row written from the CPU in rgba8 lands swapped in bgra8
    e.write(&b, 0, 3, 1, 1, &.{ 1, 2, 3, 4 }, 4, .rgba8);
    try std.testing.expectEqual(@as(u32, 0x0401_0203), b.words()[0]);
    e.freeImage(&a);
    e.freeImage(&b);
    try std.testing.expectEqual(@as(usize, 0), e.pool.n);
}
