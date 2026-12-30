//! @zpm/nvidia gl3d — a GL-shaped draw's state for the RTX's 3D engine
//! (BLACKWELL_B), as methods: what gpu/nvidia_device sends for a run's
//! graphics dispatch (programs compiled by gpu/nvidia_gl from KIR).
//!
//! The engine's whole state is draw.sig's (NVK's values for this class,
//! sent raw: every draw sends all of it, the channel may have drawn
//! something else in between), and then the draw's own:
//!
//! - its two programs (each a header and its code, gpu/nvidia_gl);
//! - constant buffer 0 of both stages: the binding addresses and the
//!   parameter words, laid out as a compute launch's (qmd.cbuf0Into), so a
//!   program reads them as a kernel does;
//! - up to eight colour targets (rows of bytes, or block linear: RGBA8,
//!   BGRA8, RG8, R8; the pixel program's output t into target t), each's
//!   channels written and blend on or off; the blend (GL's factors and equations,
//!   the constant colour), the viewport (x, y and depth: GL's -w..w clip
//!   volume), the scissor;
//! - the depth target (block linear, 32-bit words, depth in bits 0..23)
//!   and, for a stencil test, its stencil in a plane of its own (8-bit,
//!   block linear: Blackwell keeps them apart), the depth test and write,
//!   the stencil of both faces; culling and the front face;
//! - the primitives: triangles, a strip or a fan of `count` vertices, the
//!   vertex's index 0 .. count - 1 (the programs fetch their attributes
//!   and the element array themselves), `instances` times.
//!
//! - the texture unit's pools, when the programs sample through it (KIR's
//!   tex: TEX.B.LZ): texture headers (TEXHEAD_V2: a level's rows of
//!   bytes, or its block-linear GOBs; normalized coordinates) and samplers
//!   (TEXSAMP: the wrap modes, one filter, a depth comparison, the border
//!   colour), 32 bytes each, the handle a header's index and a sampler's
//!   (`headerWords`, `samplerWords`: NIL's fields for clcb97, Hopper's
//!   class headers, which Blackwell's texture unit reads).
//!
//! Not yet (the GL layer keeps such draws on its compute kernels): points
//! and lines, multisampling, depth textures, depth bias, clip distances.
//!
//! **A depth target needs block-linear colour targets.** The engine
//! refuses a draw whose colour target is rows of bytes (LAYOUT_PITCH)
//! while a depth target is selected: a class error, data error
//! RT_LINEAR_WITH_ZETA (0x12 on G80, 0x98 from GF100: envytools'
//! g80_defs; nvc0's validate_fb asserts no depth beside a linear colour
//! buffer; NVK draws a linear image with depth through a tiled shadow).
//! GSP-RM then recovers the channel with Xid 69
//! (ROBUST_CHANNEL_GR_CLASS_ERROR). pc-all's first triangle had both that
//! and a combined depth-stencil format (below), and its error code was
//! not logged. whyNot says so before a draw is sent; emu3d refuses such a
//! stream the same way.
//!
//! **Blackwell keeps stencil apart from depth.** pc-full2 (block-linear
//! colour) still lost the channel at the first draw with a depth target:
//! GSP-RM's log named class 0xce97, method 0x274 (DRAW_VERTEX_ARRAY_
//! BEGIN_END_B, the draw), data 6, error code 0x13. The depth target was
//! SET_ZT_FORMAT 0x14, a combined depth-stencil format with the stencil
//! in the same words. NVK on Blackwell never sends one: it splits every
//! depth-stencil image into a depth plane and an S8 plane
//! (nvk_use_separate_zs) and sends SET_ZT_FORMAT with STENCIL_IS_SEPARATE
//! and the stencil plane by SET_ST_*; a depth-only image is X8Z24. So a
//! depth target here is X8Z24 (depth in bits 0..23, as the model keeps
//! it), or S8Z24 with its stencil a plane of its own; emu3d refuses the
//! combined forms.
//!
//! **The front face** is named on the screen: with the window's origin at
//! the top left, OGL_SET_FRONT_FACE CCW makes front the triangles
//! counter-clockwise as seen (y down), which have a negative area in the
//! target's coordinates (x right, y as the rows grow). The model's
//! `front_ccw` is the positive area's, so it is sent as CW (frontFaceWord;
//! NVK sends Vulkan's CCW as CCW, Vulkan's being the screen's). pc-full2
//! culled, and painted gl_FrontFacing, the other way round before.
//!
//! The rectangles (draw.sig) have run on the Legion's RTX bit for bit, and
//! so have triangles with no depth (pc-full2: step 4a EXACT, several
//! colour targets EXACT).
//!
//! **Turing** (Draw.sm = .sm_75: TURING_A on the RTX 2080 Ti) takes the
//! same draws with draw.sig's Turing stream (setupFor, a program's address
//! in two words). Its depth target is one surface: X8Z24, ZF32, or S8Z24
//! with the stencil in the depth's words (clc597.h has no SET_ST_* and no
//! STENCIL_IS_SEPARATE; NVK splits depth and stencil on Blackwell only).
//! A separate stencil plane, or a float depth with a stencil test
//! (ZF32_X24S8: eight bytes a pixel), is refused (whyNot). Where Turing
//! keeps a depth word is not public (NIL: FermiZS GOBs for every depth
//! format), so a Turing depth target is the engine's alone: the GL layer
//! keeps depth draws on its compute kernels there. Nothing on Turing has
//! run on a card.
//!
//! Allocation-free.

const std = @import("std");
const push = @import("push.sig");
const gr = @import("draw.sig");

const Push = push.Push;
const SUBCH = gr.SUBCH;

/// (the float ones 32 bits a channel: written unclamped, blended in floats)
pub const Format = enum(u8) { rgba8, bgra8, r8, rg8, r32f, rg32f, rgba32f };

/// SET_COLOR_TARGET_FORMAT's values.
pub fn targetFormat(f: Format) u32 {
    return switch (f) {
        .bgra8 => 0xcf, // A8R8G8B8
        .rgba8 => 0xd5, // A8B8G8R8
        .rg8 => 0xea, // R8G8
        .r8 => 0xf3,
        .r32f => 0xe5, // RF32
        .rg32f => 0xcb, // RF32_GF32
        .rgba32f => 0xc0, // RF32_GF32_BF32_AF32
    };
}

pub fn formatBytes(f: Format) u32 {
    return switch (f) {
        .r8 => 1,
        .rg8 => 2,
        .rg32f => 8,
        .rgba32f => 16,
        else => 4,
    };
}

/// GL's blend factors as the engine takes them (OGL_*: the GL enum's
/// number, with 0x4000; the constant ones 0xc001..0xc004).
pub const Factor = enum(u32) {
    zero = 0x4000,
    one = 0x4001,
    src_color = 0x4300,
    one_minus_src_color = 0x4301,
    src_alpha = 0x4302,
    one_minus_src_alpha = 0x4303,
    dst_alpha = 0x4304,
    one_minus_dst_alpha = 0x4305,
    dst_color = 0x4306,
    one_minus_dst_color = 0x4307,
    src_alpha_saturate = 0x4308,
    constant_color = 0xc001,
    one_minus_constant_color = 0xc002,
    constant_alpha = 0xc003,
    one_minus_constant_alpha = 0xc004,
};

pub const Equation = enum(u32) {
    add = 0x8006,
    min = 0x8007,
    max = 0x8008,
    subtract = 0x800a,
    reverse_subtract = 0x800b,
};

pub const Blend = struct {
    src_rgb: Factor = .one,
    dst_rgb: Factor = .zero,
    src_a: Factor = .one,
    dst_a: Factor = .zero,
    eq_rgb: Equation = .add,
    eq_a: Equation = .add,
    constant: [4]f32 = .{ 0, 0, 0, 0 },
};

pub const Topology = enum(u32) { triangles = 4, strip = 5, fan = 6 };

// An indexed draw (cl9097.h, clc597.h; NVK's on Turing and later): the
// index buffer's address, its size, the indices' size, primitive restart,
// then SET_DRAW_CONTROL_A .. DRAW_INDEX_BUFFER_BEGIN_END_B in one method
// (the control word, the instances, the first index, the count: the last
// draws).
pub const SET_INDEX_BUFFER_A: u32 = 0x17c8; // address (high), low
pub const SET_INDEX_BUFFER_SIZE_A: u32 = 0x0238; // bytes (high), low
pub const SET_INDEX_BUFFER_E: u32 = 0x17d8; // 0 one byte, 1 two, 2 four
pub const SET_DA_PRIMITIVE_RESTART_INDEX: u32 = 0x1648;
pub const DRAW_INDEX_BUFFER_BEGIN_END_A: u32 = 0x0268;
pub const DRAW_INDEX_BUFFER_BEGIN_END_B: u32 = 0x026c;

/// The draw's indices: rows of `size`-byte indices from `va` (`bytes` of
/// them), from index `first`; with `restart`, the type's largest value
/// begins a strip or a fan anew (GL's PRIMITIVE_RESTART_FIXED_INDEX).
/// The vertex's index the vertex program reads is the index.
pub const Index = struct { va: u64, bytes: u32, size: u8, first: u32, restart: bool = false };

// The depth-stencil target and its tests (cl9097.h's methods; the
// stencil plane's, clcd97.h's).
pub const SET_ZT_A: u32 = 0x0fe0; // address (high), then low, format, block size, array pitch
pub const SET_ZT_SIZE_A: u32 = 0x1228; // width, height, third dimension
/// SET_ZT_FORMAT's: X8Z24 (depth in bits 0..23, no stencil: Mesa's
/// Z24X8_UNORM), S8Z24 (Mesa's Z24_UNORM_S8_UINT: NVK's for
/// D24_UNORM_S8_UINT, with STENCIL_IS_SEPARATE on Blackwell), and the
/// combined Z24S8 (0x14, stencil in bits 0..7) pc-all and pc-full2 sent.
pub const ZT_X8Z24: u32 = 0x15;
pub const ZT_S8Z24: u32 = 0x16;
pub const ZT_Z24S8: u32 = 0x14;
/// SET_ZT_FORMAT's 32-bit float depths: ZF32 alone, ZF32_X24S8 (with
/// STENCIL_IS_SEPARATE: NVK's D32_SFLOAT_S8_UINT on Blackwell). Their GOBs
/// are Turing2D's, as a 32-bit colour target's (Mesa nil's GOBType::choose:
/// only the 24-bit depth formats get BlackwellZ24 GOBs, whose layout is not
/// public: pc-full3 read X8Z24 depths back scrambled through Turing2D's).
pub const ZT_ZF32: u32 = 0x0a;
pub const ZT_ZF32_X24S8: u32 = 0x19;
/// SET_ZT_FORMAT_STENCIL_IS_SEPARATE (clcd97.h on): the stencil is the
/// SET_ST_* plane.
pub const ZT_STENCIL_IS_SEPARATE: u32 = 1 << 8;
pub const SET_ST_A: u32 = 0x0f00; // address (high), low, block size, array pitch
pub const SET_ST_SIZE_A: u32 = 0x120c; // width (bytes: S8), height
pub const SET_ZT_SPARSE: u32 = 0x1208;
pub const SET_STENCIL_COMPRESSION: u32 = 0x111c;
pub const SET_ZT_LAYER: u32 = 0x179c;
pub const SET_Z_COMPRESSION: u32 = 0x19cc;
pub const SET_STENCIL_OP_FAIL: u32 = 0x1384; // fail, zfail, zpass, func, ref, func mask, write mask
/// The back faces' stencil (cl9097.h): on with SET_TWO_SIDED_STENCIL_TEST
/// (NVK keeps it on always), else the front's state is both faces'.
pub const SET_TWO_SIDED_STENCIL_TEST: u32 = 0x1594;
pub const SET_BACK_STENCIL_OP_FAIL: u32 = 0x1598; // fail, zfail, zpass, func
pub const SET_BACK_STENCIL_FUNC_REF: u32 = 0x0f54;
pub const SET_BACK_STENCIL_MASK: u32 = 0x0f58; // the write mask
pub const SET_BACK_STENCIL_FUNC_MASK: u32 = 0x0f5c;

/// GL's stencil operations, as the engine takes them (the GL enums).
pub const StencilOp = enum(u32) { keep = 0x1e00, zero = 0, replace = 0x1e01, incr = 0x1e02, decr = 0x1e03, invert = 0x150a, incr_wrap = 0x8507, decr_wrap = 0x8508 };

pub const Stencil = struct {
    /// NEVER 0 .. ALWAYS 7 (bit 0 less, 1 equal, 2 greater: GL's order)
    func: u3 = 7,
    reference: u8 = 0,
    value_mask: u8 = 0xff,
    write_mask: u8 = 0xff,
    fail: StencilOp = .keep,
    zfail: StencilOp = .keep,
    zpass: StencilOp = .keep,
};

/// A depth target: block linear (whole 64-byte GOBs across, blocks of
/// 2^gobs_log2 GOBs, Turing2D's GOBs), 32-bit words, depth in bits 0..23
/// (8..31 the engine's); a stencil test needs `stencil_va`.
pub const Depth = struct {
    va: u64,
    /// The stencil plane (S8: a byte a pixel, block linear in Blackwell's
    /// 8-bit GOBs, stencilPitch(width) bytes across, as many GOBs a block
    /// as the depth's), or null: no stencil.
    stencil_va: ?u64 = null,
    /// 32-bit float depths (ZF32: Turing2D's GOBs, the CPU can read and
    /// write them), else 24-bit (X8Z24 / S8Z24: Blackwell's own Z24 GOBs,
    /// for the engine alone: the CPU must not read or write them).
    float: bool = false,
    width: u32,
    height: u32,
    gobs_log2: u3,
    tested: bool,
    write: bool,
    /// NEVER 0 .. ALWAYS 7 (the OGL value is 0x200 + it)
    func: u3 = 1,
    /// the front faces' stencil (with `stencil` set, both faces' unless
    /// `back` is)
    stencil: ?Stencil = null,
    /// the back faces' (two-sided stencil), null: the front's
    back: ?Stencil = null,
};

/// A program as the engine is told of it: its header's address, its
/// registers, the 256-byte blocks to prefetch (header and code).
pub const Prog = struct { va: u64, registers: u32, bytes: u64 };

pub const Draw = struct {
    vertex: Prog,
    pixel: Prog,
    /// Constant buffer 0 of both stages (64-byte aligned, 64 KiB at most).
    cb_va: u64,
    cb_bytes: u32,
    /// Constant buffer 1 of both stages (the programs' uniforms, read with
    /// LDC c[0x1][..]: 256-byte aligned, 64 KiB at most); 0 bytes: none.
    cb1_va: u64 = 0,
    cb1_bytes: u32 = 0,
    /// A page of zeros (what an attribute with no stream reads, and the
    /// pools' place: the programs sample nothing).
    zero_va: u64,
    target: gr.Target,
    format: Format,
    /// The colour targets' layout: null rows of `target.pitch` bytes
    /// (LAYOUT_PITCH); else block linear (one GOB wide and deep, blocks of
    /// 2^n GOBs high: 8 << n rows), `target.pitch` bytes across (whole
    /// GOBs, 64 bytes), the target at a GOB (512 bytes). A depth target
    /// needs it (RT_LINEAR_WITH_ZETA).
    color_gobs: ?u3 = null,
    /// The channels written: bit 0 red .. bit 3 alpha.
    mask: u4 = 0xf,
    /// No colour target: a depth-only pass (a shadow map's). Target 0 goes
    /// off (format 0, block linear: RT_LINEAR_WITH_ZETA holds for an off
    /// target too, as NVK sends them), `target` only the surface's size
    /// (the depth target's), and no `more`.
    color_off: bool = false,
    blend: ?Blend = null,
    /// window = clip / w * scale + offset (x, y in pixels from the
    /// target's top row, depth).
    scale: [3]f32,
    offset: [3]f32,
    /// x0, y0, x1, y1: [x0, x1) x [y0, y1), in the target's rows.
    scissor: [4]u32,
    topology: Topology = .triangles,
    count: u32,
    instances: u32 = 1,
    depth: ?Depth = null,
    /// Faces culled: bit 0 front, bit 1 back.
    cull: u2 = 0,
    /// Front faces counter-clockwise in the window's coordinates (x
    /// right, y as the rows grow).
    front_ccw: bool = true,
    /// Depth bias (polygon offset) of filled triangles: factor, units,
    /// clamp. A triangle's depth moves by factor * max(|dz/dx|, |dz/dy|) +
    /// units * 2^-24, at most |clamp| toward its sign (0: no clamp), as
    /// gfxapi's compute raster moves it: the unit a 24-bit depth's step
    /// whatever the depth's format (SET_DEPTH_BIAS_CONTROL's
    /// DEPTH_FORMAT_DEPENDENT off, NVK's FORCE_UNORM representation).
    bias: [3]f32 = .{ 0, 0, 0 },
    /// Depth clamped, not clipped (Direct3D's DepthClipEnable off, GL's
    /// DEPTH_CLAMP): SET_VIEWPORT_CLIP_CONTROL clips x and y alone, and the
    /// pixels' depth is clamped into 0 .. 1 (PIXEL_MIN_Z, PIXEL_MAX_Z
    /// CLAMP; the range MIN_Z_ZERO_MAX_Z_ONE's), as NVK sets it for a depth
    /// clamp without the clip.
    depth_clamp: bool = false,
    /// The depth's clip volume 0 <= z <= w (Direct3D's: SET_VIEWPORT_Z_CLIP
    /// ZERO_TO_POSITIVE_W), else GL's -w <= z <= w.
    clip_zero: bool = false,
    /// Colour targets 1 .. 7 (null: none; one inside the highest is sent
    /// off: format 0): as wide and high as target 0.
    more: [7]?More = @splat(null),
    /// Indexed (the hardware's index buffer and primitive restart), else
    /// the vertices' indices 0 .. count - 1.
    index: ?Index = null,
    /// The texture unit's pools the programs' TEX handles name (null: the
    /// programs sample nothing through it).
    tex: ?TexPools = null,
    /// The chip's shader model: sm_75 is TURING_A's stream.
    sm: gr.Sm = .sm_120,
};

/// The texture header and sampler pools: `headers` headers from
/// `headers_va` (the first, index 0, the null texture), `samplers` samplers
/// from `samplers_va` (both 32 bytes an entry, on 32 bytes). `fresh`:
/// entries were written since the engine last read either pool, so its
/// caches of both are invalidated before the draw.
pub const TexPools = struct { headers_va: u64, headers: u32, samplers_va: u64, samplers: u32, fresh: bool = false };

// ── Textures ────────────────────────────────────────────────────────────────

/// A texture header's components (TEXHEAD_V2_BL_COMPONENTS, NIL's table).
pub const Components = enum(u7) {
    r32_g32_b32_a32 = 0x01,
    r16_g16_b16_a16 = 0x03,
    r32_g32 = 0x04,
    a8b8g8r8 = 0x08,
    a2b10g10r10 = 0x09,
    r16_g16 = 0x0c,
    r32 = 0x0f,
    b5g6r5 = 0x15,
    g8r8 = 0x18,
    r16 = 0x1b,
    r8 = 0x1d,
    bf10gf11rf11 = 0x21,
    dxt1 = 0x24,
    dxt23 = 0x25,
    dxt45 = 0x26,
    dxn1 = 0x27,
    dxn2 = 0x28,
    bc6h_sf16 = 0x10,
    bc6h_uf16 = 0x11,
    bc7u = 0x17,
    zf32 = 0x2f,
    _,
};

/// A header's data type (TEXHEAD_V2_BL_DATA_TYPE: one for every channel).
pub const DataType = enum(u4) { unorm = 0, snorm = 1, float = 2, uint = 6, sint = 7 };

/// A header's channel source (X_SOURCE ..): zero, a component, one.
pub const Source = enum(u3) { zero = 0, r = 2, g = 3, b = 4, a = 5, one_int = 6, one_float = 7 };

/// One level of an image as the texture unit reads it.
pub const Header = struct {
    va: u64,
    width: u32,
    height: u32,
    components: Components,
    data: DataType,
    /// Rows of `pitch` bytes (whole 32 bytes), or (block) block linear:
    /// one GOB wide and deep, blocks of 2^block GOBs high, as wide as the
    /// width's texels in whole GOBs (64 bytes).
    pitch: u32 = 0,
    block: ?u3 = null,
    /// The four channels' sources: the components in order.
    sources: [4]Source = .{ .r, .g, .b, .a },
    srgb: bool = false,
};

/// Whether `h` is a header the texture unit takes: its address on 32
/// bytes (block linear: a GOB, 512), rows on 32 bytes under 4 MiB, its
/// size within 1 .. 2^17.
pub fn headerFits(h: Header) bool {
    if (h.width == 0 or h.height == 0 or h.width > 0x2_0000 or h.height > 0x2_0000) return false;
    if (h.va >> 57 != 0) return false;
    if (h.block) |n| return h.va % 512 == 0 and n <= 5;
    return h.va % 32 == 0 and h.pitch % 32 == 0 and h.pitch != 0 and h.pitch < (1 << 22);
}

fn putBits(w: *[8]u32, lo: u32, width: u5, v: u32) void {
    const word = lo / 32;
    const at: u5 = @intCast(lo % 32);
    const mask: u32 = (@as(u32, 1) << width) - 1;
    w[word] = (w[word] & ~(mask << at)) | ((v & mask) << at);
}

/// The 8 words of header `h`: TEXHEAD_V2_PITCH or _BL, two dimensions, one
/// level (TWO_D_NO_MIPMAP for rows), normalized coordinates (the
/// sampler's USE_HEADER_SETTING), the border from the sampler, NIL's
/// qualities and spreads.
pub fn headerWords(h: Header) [8]u32 {
    var w: [8]u32 = @splat(0);
    // the format: its sources, data type and components (word 3)
    for (h.sources, 0..) |src, c| putBits(&w, 96 + 3 * @as(u32, @intCast(c)), 3, @intFromEnum(src));
    putBits(&w, 108, 4, @intFromEnum(h.data));
    putBits(&w, 112, 7, @intFromEnum(h.components));
    if (h.block) |n| {
        putBits(&w, 124, 4, 3); // SELECT_BLOCKLINEAR_V2
        putBits(&w, 9, 23, @truncate(h.va >> 9));
        putBits(&w, 32, 25, @truncate(h.va >> 32));
        // (one GOB wide and deep: 0; the block's height)
        putBits(&w, 67, 3, n);
        putBits(&w, 150, 4, 1); // TWO_D
        putBits(&w, 80, 1, 1); // LOD_ANISO_QUALITY2
        putBits(&w, 81, 1, 1); // LOD_ANISO_QUALITY: high
        putBits(&w, 82, 1, 1); // LOD_ISO_QUALITY: high
    } else {
        putBits(&w, 124, 4, 2); // SELECT_PITCH_V2
        putBits(&w, 5, 27, @truncate(h.va >> 5));
        putBits(&w, 32, 25, @truncate(h.va >> 32));
        putBits(&w, 64, 17, h.pitch >> 5);
        putBits(&w, 150, 4, 7); // TWO_D_NO_MIPMAP
        putBits(&w, 81, 1, 1); // LOD_ANISO_QUALITY2
        putBits(&w, 82, 1, 1); // LOD_ANISO_QUALITY: high
        putBits(&w, 83, 1, 1); // LOD_ISO_QUALITY: high
    }
    putBits(&w, 128, 17, h.width - 1);
    putBits(&w, 160, 17, h.height - 1);
    putBits(&w, 145, 1, 1); // NORMALIZED_COORDS
    putBits(&w, 149, 1, @intFromBool(h.srgb));
    putBits(&w, 156, 1, 1); // BORDER_SOURCE: the sampler's colour
    putBits(&w, 215, 2, 2); // ANISO_FINE_SPREAD_FUNC: TWO
    putBits(&w, 217, 2, 1); // ANISO_COARSE_SPREAD_FUNC: ONE
    return w;
}

/// A sampler's wrap mode on an axis (TEXSAMP0_ADDRESS_U ..).
pub const Wrap = enum(u3) { wrap = 0, mirror = 1, clamp_to_edge = 2, border = 3 };

/// A sampler: each axis's wrap mode (u, v, p), nearest or linear (both
/// filters; the first level), a depth comparison (GL's NEVER .. ALWAYS as
/// less 1, equal 2, greater 4: TEXSAMP's ZC_ codes are the same numbers),
/// the border colour's four words (the components' order, a float's bits).
pub const Sampler = struct {
    wrap: [3]Wrap = .{ .clamp_to_edge, .clamp_to_edge, .clamp_to_edge },
    linear: bool = false,
    compare: ?u3 = null,
    border: [4]u32 = @splat(0),
};

/// The 8 words of sampler `s` (NVK's fields and its legacy font-filter
/// bits; normalized coordinates as the header says; the first level).
pub fn samplerWords(s: Sampler) [8]u32 {
    var w0: u32 = @as(u32, @intFromEnum(s.wrap[0])) | (@as(u32, @intFromEnum(s.wrap[1])) << 3) | (@as(u32, @intFromEnum(s.wrap[2])) << 6);
    if (s.compare) |c| w0 |= (1 << 9) | (@as(u32, c) << 10);
    w0 |= (1 << 13) | (1 << 14) | (1 << 17);
    const f: u32 = if (s.linear) 2 else 1;
    // (MAG, MIN, MIP_POINT; the cube seams AUTO_SPAN_SEAM, as NVK's)
    const w1: u32 = f | (f << 4) | (2 << 6) | (2 << 8);
    return .{ w0, w1, 0, 0, s.border[0], s.border[1], s.border[2], s.border[3] };
}

/// The word a TEX instruction is handed: header `h`, sampler `s`.
pub fn handleOf(h: u32, s: u32) u32 {
    return (h & 0xf_ffff) | (s << 20);
}

/// A colour target past the first: rows of `pitch` bytes from `va` (128
/// bytes apart, as the first's; block linear as the first is, with
/// Draw.color_gobs), its format, channels and blend.
pub const More = struct {
    va: u64,
    pitch: u32,
    format: Format,
    mask: u4 = 0xf,
    /// The draw's blend applies to it (else its colour replaces).
    blend: bool = true,
};

/// SET_CT_SELECT: `count` targets, slot t its own target t (draw.sig's
/// setup sends it for one).
pub fn ctSelect(count: u32) u32 {
    return 0x0fac_6880 | count;
}

/// The stencil plane's bytes across: whole GOBs.
pub fn stencilPitch(width: u32) u32 {
    return (width + 63) / 64 * 64;
}

/// OGL_SET_FRONT_FACE for the model's `front_ccw` (front: a positive area
/// in the target's coordinates, x right and y as the rows grow): the
/// engine names the winding as seen (y down), the other way round.
pub fn frontFaceWord(front_ccw: bool) u32 {
    return if (front_ccw) FRONT_CW else FRONT_CCW;
}

/// The model's `front_ccw` for an OGL_SET_FRONT_FACE word (emu3d's side).
pub fn frontCcwOf(word: u32) bool {
    return word == FRONT_CW;
}

fn ctWrite(mask: u4) u32 {
    return @as(u32, mask & 1) | (@as(u32, (mask >> 1) & 1) << 4) | (@as(u32, (mask >> 2) & 1) << 8) | (@as(u32, (mask >> 3) & 1) << 12);
}

/// OGL_SET_CULL_FACE (cl9097.h): the faces culled when OGL_SET_CULL is on.
pub const OGL_SET_CULL_FACE: u32 = 0x1920;
/// Depth bias (clcb97.h): filled triangles' offset on, its constant (with
/// DEPTH_FORMAT_DEPENDENT off, in 24-bit steps as the API gives it: the
/// real RTX's depths moved by twice as much when it was sent doubled, as
/// nouveau's nvc0 sends it for the format-dependent unit), its slope
/// factor, its clamp, and whether the unit follows the depth's format.
pub const SET_POLY_OFFSET_FILL: u32 = 0x0dc8;
pub const SET_DEPTH_BIAS_CONTROL: u32 = 0x1110;
pub const SET_SLOPE_SCALE_DEPTH_BIAS: u32 = 0x156c;
pub const SET_DEPTH_BIAS: u32 = 0x15bc;
pub const SET_DEPTH_BIAS_CLAMP: u32 = 0x187c;
/// SET_VIEWPORT_CLIP_CONTROL (clc797.h) as draw.sig's setup leaves it:
/// MIN_Z_ZERO_MAX_Z_ONE, GEOMETRY_GUARDBAND_Z SCALE_1, PIXEL_MIN_Z and
/// PIXEL_MAX_Z CLAMP, GEOMETRY_CLIP FRUSTUM_XYZ_CLIP (depth clipped); and
/// for a depth clamp: GEOMETRY_CLIP FRUSTUM_XY_CLIP and
/// GEOMETRY_GUARDBAND_Z SCALE_256 (NVK's for a clamp without the clip),
/// the pixels' depth clamped into 0 .. 1.
pub const CLIP_CONTROL_CLIP: u32 = 0x181d;
pub const CLIP_CONTROL_CLAMP: u32 = 0x101b;
/// GEOMETRY_CLIP (bits 13:11): FRUSTUM_XY_CLIP, depth not clipped.
pub fn clipsDepth(clip_control: u32) bool {
    return (clip_control >> 11) & 7 != 2;
}
pub const CULL_FRONT: u32 = 0x404;
pub const CULL_BACK: u32 = 0x405;
pub const CULL_FRONT_AND_BACK: u32 = 0x408;
/// OGL_SET_FRONT_FACE's values.
pub const FRONT_CW: u32 = 0x900;
pub const FRONT_CCW: u32 = 0x901;

/// SET_COLOR_TARGET_MEMORY: block linear (LAYOUT_BLOCKLINEAR, 0 in bit
/// 12), one GOB wide and deep, 2^gobs GOBs high.
pub fn blockMemory(gobs: u3) u32 {
    return @as(u32, gobs) << 4;
}

/// Colour target t's nine words (SET_COLOR_TARGET_A .. _LAYER): rows of
/// `pitch` bytes (the width is the pitch, LAYOUT_PITCH), or block linear
/// (the width in pixels: the pitch over the pixel's bytes, as NVK sends).
pub fn targetWords(va: u64, pitch: u32, height: u32, f: Format, gobs: ?u3) [9]u32 {
    return if (gobs) |n|
        .{ @truncate(va >> 32), @truncate(va), pitch / formatBytes(f), height, targetFormat(f), blockMemory(n), 1, 0, 0 }
    else
        .{ @truncate(va >> 32), @truncate(va), pitch, height, targetFormat(f), gr.TARGET_MEMORY_PITCH, 1, 0, 0 };
}

/// Why the engine would refuse `d` (a class error: GSP-RM recovers the
/// channel, Xid 69), or null. Checked before a draw is sent.
pub fn whyNot(d: *const Draw) ?[]const u8 {
    if (d.tex) |t| {
        if (t.headers == 0 or t.samplers == 0 or t.headers > 1 << 20 or t.samplers > 1 << 12 or t.headers_va % 32 != 0 or t.samplers_va % 32 != 0)
            return "texture pools not on 32 bytes, empty, or past the handle's indices";
    }
    if (d.color_off) {
        if (d.depth == null) return "no colour target and no depth target: nothing to draw into";
        for (d.more) |m| if (m != null) return "colour targets past the first with target 0 off";
        const z = d.depth.?;
        if (z.gobs_log2 > 5 or z.va % 512 != 0 or z.width == 0 or z.height == 0) return "a depth target not on a GOB, with no size, or its blocks over 32 GOBs high";
        if (z.stencil != null and z.stencil_va == null) return "a stencil test with no stencil plane (Blackwell keeps stencil apart from depth: STENCIL_IS_SEPARATE)";
        if (z.stencil_va) |sva| if (sva % 512 != 0) return "a stencil plane not on a GOB";
        return null;
    }
    if (d.depth != null and d.color_gobs == null)
        return "a depth target beside colour targets of rows of bytes (LAYOUT_PITCH): the engine's data error RT_LINEAR_WITH_ZETA (Xid 69)";
    if (d.target.va % 128 != 0 or d.target.pitch % 128 != 0 or d.target.pitch == 0 or d.target.height == 0)
        return "a colour target whose address or rows are not on 128 bytes (RT_INVALID_ALIGNMENT)";
    if (d.color_gobs) |n| {
        if (n > 5 or d.target.va % 512 != 0 or d.target.pitch % 64 != 0 or d.target.pitch % formatBytes(d.format) != 0)
            return "a block-linear colour target not on a GOB, or its blocks over 32 GOBs high";
        // (8- and 16-bit texels are drawn in GOBs of their own on
        // Blackwell, Blackwell8's and Blackwell16's: the memory's, the
        // engine's state the same)
    }
    for (d.more) |mm| {
        const m = mm orelse continue;
        if (m.va % 128 != 0 or m.pitch % 128 != 0) return "a colour target whose address or rows are not on 128 bytes (RT_INVALID_ALIGNMENT)";
        if (d.color_gobs != null and (m.va % 512 != 0 or m.pitch % formatBytes(m.format) != 0)) return "a block-linear colour target not on a GOB";
    }
    if (d.depth) |z| {
        if (z.gobs_log2 > 5 or z.va % 512 != 0 or z.width == 0 or z.height == 0) return "a depth target not on a GOB, with no size, or its blocks over 32 GOBs high";
        if (d.sm == .sm_75) {
            // (one surface: the stencil in the depth's words, S8Z24)
            if (z.stencil_va != null) return "a stencil plane of its own on Turing (clc597.h has no SET_ST_*: its stencil is in the depth's words, S8Z24)";
            if (z.float and z.stencil != null) return "a float depth with a stencil test on Turing (ZF32_X24S8, eight bytes a pixel: not modelled)";
            return null;
        }
        if (z.stencil != null and z.stencil_va == null) return "a stencil test with no stencil plane (Blackwell keeps stencil apart from depth: STENCIL_IS_SEPARATE)";
        if (z.stencil_va) |sva| if (sva % 512 != 0) return "a stencil plane not on a GOB";
    }
    return null;
}

/// SET_ZT_FORMAT for a depth target on shader model `sm`'s chips:
/// Blackwell's (X8Z24 or ZF32 alone; S8Z24 or ZF32_X24S8 with
/// STENCIL_IS_SEPARATE and the SET_ST_* plane), Turing's (X8Z24 or ZF32;
/// S8Z24 with the stencil in the word's top byte).
pub fn ztFormat(sm: gr.Sm, z: Depth) u32 {
    if (sm == .sm_75) return if (z.float) ZT_ZF32 else if (z.stencil != null) ZT_S8Z24 else ZT_X8Z24;
    return if (z.float)
        (if (z.stencil_va != null) ZT_ZF32_X24S8 | ZT_STENCIL_IS_SEPARATE else ZT_ZF32)
    else
        (if (z.stencil_va != null) ZT_S8Z24 | ZT_STENCIL_IS_SEPARATE else ZT_X8Z24);
}

/// BLACKWELL_B's report in the pipeline (clce97.h, Hopper's methods on):
/// the payload (lower, upper), the address (lower, upper), then
/// REPORT_SEMAPHORE_EXECUTE: OPERATION (1:0) RELEASE, PIPELINE_LOCATION
/// (5:2) ALL, STRUCTURE_SIZE (14:13) four words: the payload and the GPU's
/// timestamp at +8, written once every draw before it is done, the draws
/// after it going on meanwhile (no wait for idle: a timestamp query's).
/// TURING_A has its SET_REPORT_SEMAPHORE_A..D instead.
pub const REPORT_SEMAPHORE_PAYLOAD_LOWER: u32 = 0x0158;
pub const REPORT_SEMAPHORE_EXECUTE: u32 = 0x0168;
pub const REPORT_PIPELINE_ALL: u32 = 0xf << 2;
pub const REPORT_STRUCTURE_SHIFT = 13;

/// Each draw before it done, `payload` and the time at `va` (16 bytes).
pub fn stamp(p: *Push, va: u64, payload: u32) void {
    many(p, REPORT_SEMAPHORE_PAYLOAD_LOWER, &.{ payload, 0, @truncate(va), @truncate(va >> 32), REPORT_PIPELINE_ALL });
}

fn one(p: *Push, m: u32, v: u32) void {
    p.immediate(SUBCH, m, v);
}

fn many(p: *Push, m: u32, data: []const u32) void {
    p.method(SUBCH, m, data);
}

fn bits(x: f32) u32 {
    return @bitCast(x);
}

/// SET_VIEWPORT_Z_CLIP for GL's clip volume (NEGATIVE_W_TO_POSITIVE_W) and
/// Direct3D's (ZERO_TO_POSITIVE_W).
pub const SET_VIEWPORT_SCALE_Z_CLIP_GL: u32 = 0;
pub const SET_VIEWPORT_Z_CLIP_ZERO: u32 = 1;
pub const SET_BLEND_CONST: u32 = gr.SET_BLEND_CONST_RED;
pub const SET_CONSTANT_BUFFER_SELECTOR_A = gr.SET_CONSTANT_BUFFER_SELECTOR_A;
pub const INVALIDATE_TEXTURE_DATA_CACHE_NO_WFI = gr.INVALIDATE_TEXTURE_DATA_CACHE_NO_WFI;
/// SET_PROVOKING_VERTEX: GL's flat varyings are the last vertex's.
pub const PROVOKING_LAST: u32 = 1;

/// The whole of a draw: state, programs, buffers, the draw.
pub fn emit(p: *Push, d: *const Draw) void {
    emitDraw(p, d, true);
}

/// A draw after another (emit's or emitNext's) in the same pushbuffer, the
/// engine's state theirs: draw.sig's whole state is not sent again (some
/// of its methods stop the engine's pipeline until the draws before are
/// done), and what emit sets for some draws only (the depth and stencil
/// tests) is set for this one either way; the code and the constants are
/// not invalidated again (each draw's constants are a place of their own,
/// the code was there before the pushbuffer ran). tools/drawbench, 200
/// small draws overlapping: a 6.4 ms frame with the whole state each, 6.0
/// without.
pub fn emitNext(p: *Push, d: *const Draw) void {
    emitDraw(p, d, false);
}

fn emitDraw(p: *Push, d: *const Draw, whole: bool) void {
    if (whole) gr.setupFor(p, d.sm, d.zero_va, d.zero_va, d.zero_va, 1) else {
        one(p, gr.SET_DEPTH_TEST, 0);
        one(p, gr.SET_DEPTH_WRITE, 0);
        one(p, gr.SET_STENCIL_TEST, 0);
    }
    gr.target(p, .{ .va = d.target.va, .width = d.target.width, .height = d.target.height, .pitch = d.target.pitch, .format = .bgra8 });
    // the target's own format (and layout, when block linear), its channels
    if (d.color_off) {
        // (off: format 0, block linear, nothing written; the depth alone)
        many(p, gr.SET_COLOR_TARGET_A, &.{ 0, 0, 64, 0, 0, 0, 1, 0, 0 });
        many(p, gr.SET_CT_WRITE, &.{0});
    } else if (d.color_gobs) |n| {
        many(p, gr.SET_COLOR_TARGET_A, &targetWords(d.target.va, d.target.pitch, d.target.height, d.format, n));
    } else many(p, gr.SET_COLOR_TARGET_A + 16, &.{targetFormat(d.format)});
    if (!d.color_off) many(p, gr.SET_CT_WRITE, &.{ctWrite(d.mask)});
    // the other colour targets (the pixel program's outputs 1 .. 7): each
    // its memory, format, channels and blend; CT_SELECT counts to the last
    var count: u32 = 1;
    for (d.more, 1..) |m, ti| {
        const x = m orelse continue;
        const t: u32 = @intCast(ti);
        many(p, gr.SET_COLOR_TARGET_A + 64 * t, &targetWords(x.va, x.pitch, d.target.height, x.format, d.color_gobs));
        one(p, gr.SET_COLOR_COMPRESSION + 4 * t, 0);
        one(p, gr.SET_CT_WRITE + 4 * t, ctWrite(x.mask));
        if (d.blend) |b| {
            one(p, gr.SET_BLEND + 4 * t, @intFromBool(x.blend));
            if (x.blend) many(p, gr.SET_BLEND_PER_TARGET_SEPARATE_FOR_ALPHA + 32 * t, &.{ 1, @intFromEnum(b.eq_rgb), @intFromEnum(b.src_rgb), @intFromEnum(b.dst_rgb), @intFromEnum(b.eq_a), @intFromEnum(b.src_a), @intFromEnum(b.dst_a) });
        } else one(p, gr.SET_BLEND + 4 * t, 0);
        count = t + 1;
    }
    many(p, gr.SET_CT_SELECT, &.{ctSelect(count)});
    // the viewport: x, y and depth; the clip volume (GL's -w <= z <= w, or
    // Direct3D's 0 <= z <= w)
    many(p, gr.SET_VIEWPORT_SCALE_X, &.{ bits(d.scale[0]), bits(d.scale[1]), bits(d.scale[2]), bits(d.offset[0]), bits(d.offset[1]), bits(d.offset[2]) });
    one(p, gr.SET_VIEWPORT_Z_CLIP, if (d.clip_zero) SET_VIEWPORT_Z_CLIP_ZERO else SET_VIEWPORT_SCALE_Z_CLIP_GL);
    gr.setScissor(p, d.scissor[0], d.scissor[1], d.scissor[2], d.scissor[3]);
    one(p, gr.SET_PROVOKING_VERTEX, PROVOKING_LAST);
    one(p, gr.OGL_SET_FRONT_FACE, frontFaceWord(d.front_ccw));
    if (d.cull != 0) {
        one(p, OGL_SET_CULL_FACE, switch (d.cull) {
            1 => CULL_FRONT,
            2 => CULL_BACK,
            else => CULL_FRONT_AND_BACK,
        });
        one(p, gr.OGL_SET_CULL, 1);
    } else one(p, gr.OGL_SET_CULL, 0);
    // (the depth clipped or clamped: every draw's own, as the cull's)
    one(p, gr.SET_VIEWPORT_CLIP_CONTROL, if (d.depth_clamp) CLIP_CONTROL_CLAMP else CLIP_CONTROL_CLIP);
    // (the depth bias: every draw's own, as the cull's)
    const biased = d.bias[0] != 0 or d.bias[1] != 0;
    one(p, SET_POLY_OFFSET_FILL, @intFromBool(biased));
    if (biased) {
        one(p, SET_DEPTH_BIAS_CONTROL, 0);
        one(p, SET_DEPTH_BIAS, bits(d.bias[1]));
        one(p, SET_SLOPE_SCALE_DEPTH_BIAS, bits(d.bias[0]));
        one(p, SET_DEPTH_BIAS_CLAMP, bits(d.bias[2]));
    }
    if (d.depth) |z| {
        // (as NVK sends a Blackwell depth image: X8Z24 alone, or S8Z24
        // with its stencil the SET_ST_* plane; a Turing one: the stencil in
        // the depth's words; the width in words of a whole-GOB row; one
        // layer; no compression, no sparse)
        const fmt = ztFormat(d.sm, z);
        many(p, SET_ZT_A, &.{ @truncate(z.va >> 32), @truncate(z.va), fmt, @as(u32, z.gobs_log2) << 4, 0 });
        many(p, SET_ZT_SIZE_A, &.{ (z.width * 4 + 63) / 64 * 16, z.height, 1 });
        one(p, SET_ZT_LAYER, 0);
        one(p, SET_Z_COMPRESSION, 0);
        one(p, SET_STENCIL_COMPRESSION, 0);
        one(p, SET_ZT_SPARSE, 0);
        if (d.sm != .sm_75) {
            if (z.stencil_va) |sva| {
                many(p, SET_ST_A, &.{ @truncate(sva >> 32), @truncate(sva), @as(u32, z.gobs_log2) << 4, 0 });
                many(p, SET_ST_SIZE_A, &.{ stencilPitch(z.width), z.height });
            }
        }
        one(p, gr.SET_ZT_SELECT, 1);
        one(p, gr.SET_DEPTH_TEST, @intFromBool(z.tested));
        one(p, gr.SET_DEPTH_WRITE, @intFromBool(z.write));
        many(p, gr.SET_DEPTH_FUNC, &.{0x200 + @as(u32, z.func)});
        if (z.stencil) |s| {
            one(p, gr.SET_STENCIL_TEST, 1);
            many(p, SET_STENCIL_OP_FAIL, &.{ @intFromEnum(s.fail), @intFromEnum(s.zfail), @intFromEnum(s.zpass), 0x200 + @as(u32, s.func), s.reference, s.value_mask, s.write_mask });
            // the back faces' (the front's again when one-sided), as NVK
            // sends them with two-sided stencil on
            const b = z.back orelse s;
            one(p, SET_TWO_SIDED_STENCIL_TEST, 1);
            many(p, SET_BACK_STENCIL_OP_FAIL, &.{ @intFromEnum(b.fail), @intFromEnum(b.zfail), @intFromEnum(b.zpass), 0x200 + @as(u32, b.func) });
            many(p, SET_BACK_STENCIL_FUNC_REF, &.{ b.reference, b.write_mask, b.value_mask });
        }
    }
    one(p, gr.SET_PRIMITIVE_TOPOLOGY, @intFromEnum(d.topology));
    // the blend
    if (d.blend) |b| {
        one(p, gr.SET_BLEND, 1);
        many(p, gr.SET_BLEND_PER_TARGET_SEPARATE_FOR_ALPHA, &.{ 1, @intFromEnum(b.eq_rgb), @intFromEnum(b.src_rgb), @intFromEnum(b.dst_rgb), @intFromEnum(b.eq_a), @intFromEnum(b.src_a), @intFromEnum(b.dst_a) });
        many(p, gr.SET_BLEND_CONST_RED, &.{ bits(b.constant[0]), bits(b.constant[1]), bits(b.constant[2]), bits(b.constant[3]) });
    } else one(p, gr.SET_BLEND, 0);
    // the programs, constant buffer 0 of both stages
    for ([_]struct { u32, u32, Prog }{ .{ gr.STAGE_VERTEX, gr.GROUP_VERTEX, d.vertex }, .{ gr.STAGE_PIXEL, gr.GROUP_PIXEL, d.pixel } }) |s| {
        one(p, gr.SET_PIPELINE_SHADER + 64 * s[0], 1 | (s[0] << 4));
        gr.programAddress(p, d.sm, s[0], s[2].va, @intCast(@min((s[2].bytes + 255) / 256, 127)));
        many(p, gr.SET_PIPELINE_REGISTER_COUNT + 64 * s[0], &.{ s[2].registers, s[1] });
    }
    many(p, gr.SET_CONSTANT_BUFFER_SELECTOR_A, &.{ d.cb_bytes, @truncate(d.cb_va >> 32), @truncate(d.cb_va) });
    one(p, gr.BIND_GROUP_CONSTANT_BUFFER + 32 * gr.GROUP_VERTEX, 1);
    one(p, gr.BIND_GROUP_CONSTANT_BUFFER + 32 * gr.GROUP_PIXEL, 1);
    if (d.cb1_bytes != 0) {
        many(p, gr.SET_CONSTANT_BUFFER_SELECTOR_A, &.{ d.cb1_bytes, @truncate(d.cb1_va >> 32), @truncate(d.cb1_va) });
        one(p, gr.BIND_GROUP_CONSTANT_BUFFER + 32 * gr.GROUP_VERTEX, 1 | (1 << 4));
        one(p, gr.BIND_GROUP_CONSTANT_BUFFER + 32 * gr.GROUP_PIXEL, 1 | (1 << 4));
    }
    if (whole) one(p, gr.INVALIDATE_SHADER_CACHES_NO_WFI, 0x1001); // the code and the constants
    // the texture unit's pools (each draw's: a run's draws may name others)
    if (d.tex) |t| {
        many(p, gr.SET_TEX_HEADER_POOL_A, &.{ @truncate(t.headers_va >> 32), @truncate(t.headers_va), t.headers - 1 });
        many(p, gr.SET_TEX_SAMPLER_POOL_A, &.{ @truncate(t.samplers_va >> 32), @truncate(t.samplers_va), t.samplers - 1 });
        if (t.fresh or whole) {
            many(p, gr.INVALIDATE_SAMPLER_CACHE_NO_WFI, &.{ 0, 0 }); // and the headers'
            one(p, gr.INVALIDATE_TEXTURE_DATA_CACHE_NO_WFI, 0);
        }
    }
    if (d.index) |ix| {
        many(p, SET_INDEX_BUFFER_A, &.{ @truncate(ix.va >> 32), @truncate(ix.va) });
        many(p, SET_INDEX_BUFFER_SIZE_A, &.{ 0, ix.bytes });
        one(p, SET_INDEX_BUFFER_E, switch (ix.size) {
            1 => 0,
            2 => 1,
            else => 2,
        });
        one(p, gr.SET_DA_PRIMITIVE_RESTART, @intFromBool(ix.restart));
        many(p, SET_DA_PRIMITIVE_RESTART_INDEX, &.{restartIndex(ix.size)});
        many(p, gr.SET_DRAW_CONTROL_A, &.{ gr.DRAW_CONTROL, d.instances, ix.first, d.count });
        return;
    }
    many(p, gr.SET_DRAW_CONTROL_A, &.{ gr.DRAW_CONTROL, d.instances });
    many(p, gr.DRAW_VERTEX_ARRAY_BEGIN_END_A, &.{ 0, d.count });
}

/// The fixed restart index of `size`-byte indices: the type's largest.
pub fn restartIndex(size: u8) u32 {
    return switch (size) {
        1 => 0xff,
        2 => 0xffff,
        else => 0xffff_ffff,
    };
}

/// Dwords emit takes at most (draw.sig's state, and the draw's own: 26
/// a colour target past the first).
pub const MAX_DWORDS = 1120;

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

test "gl3d: a draw's stream fits, ends in its draw, names its programs and buffer" {
    var buf: [MAX_DWORDS]u32 = undefined;
    var p = Push{ .buf = &buf };
    const d = Draw{
        .vertex = .{ .va = 0x10_0000_0000, .registers = 24, .bytes = 0x300 },
        .pixel = .{ .va = 0x10_0000_1000, .registers = 32, .bytes = 0x200 },
        .cb_va = 0x10_0000_2000,
        .cb_bytes = 0x400,
        .zero_va = 0x10_0000_3000,
        .target = .{ .va = 0x10_0001_0000, .width = 64, .height = 32, .pitch = 256 },
        .format = .rgba8,
        .blend = .{ .src_rgb = .src_alpha, .dst_rgb = .one_minus_src_alpha },
        .scale = .{ 32, 16, 0.5 },
        .offset = .{ 32, 16, 0.5 },
        .scissor = .{ 0, 0, 64, 32 },
        .count = 6,
        .instances = 3,
    };
    emit(&p, &d);
    try p.check();
    const w = p.words();
    try testing.expectEqualSlices(u32, &.{ push.header(SUBCH, gr.DRAW_VERTEX_ARRAY_BEGIN_END_A, 2), 0, 6 }, w[w.len - 3 ..]);
    try testing.expect(w.len < MAX_DWORDS);
    // every colour target, a depth target with two-sided stencil: fits
    var all = d;
    for (&all.more) |*m| m.* = .{ .va = 0x10_0002_0000, .pitch = 256, .format = .bgra8 };
    all.depth = .{ .va = 0x10_0003_0000, .stencil_va = 0x10_0004_0000, .width = 64, .height = 32, .gobs_log2 = 2, .tested = true, .write = true, .stencil = .{}, .back = .{} };
    p = Push{ .buf = &buf };
    emit(&p, &all);
    try p.check();
    try testing.expect(p.words().len < MAX_DWORDS);
    try testing.expectEqual(@as(u32, 0x0fac_6888), ctSelect(8));
}

test "gl3d: what the Legion refused (depth beside pitch colour, a combined depth-stencil format) is refused before it is sent; block-linear colour, X8Z24 and S8Z24 with its stencil plane are sent as NVK sends them" {
    var d = Draw{
        .vertex = .{ .va = 0x10_0000_0000, .registers = 24, .bytes = 0x300 },
        .pixel = .{ .va = 0x10_0000_1000, .registers = 32, .bytes = 0x200 },
        .cb_va = 0x10_0000_2000,
        .cb_bytes = 0x400,
        .zero_va = 0x10_0000_3000,
        .target = .{ .va = 0x10_0001_0000, .width = 64, .height = 32, .pitch = 256 },
        .format = .rgba8,
        .scale = .{ 32, 16, 0.5 },
        .offset = .{ 32, 16, 0.5 },
        .scissor = .{ 0, 0, 64, 32 },
        .count = 6,
    };
    try testing.expectEqual(@as(?[]const u8, null), whyNot(&d));
    d.depth = .{ .va = 0x10_0003_0000, .width = 64, .height = 32, .gobs_log2 = 2, .tested = true, .write = true };
    try testing.expect(std.mem.indexOf(u8, whyNot(&d).?, "RT_LINEAR_WITH_ZETA") != null);
    d.color_gobs = 2;
    try testing.expectEqual(@as(?[]const u8, null), whyNot(&d));
    // (the stream: target 0 block linear, its width in pixels)
    var buf: [MAX_DWORDS]u32 = undefined;
    var p = Push{ .buf = &buf };
    emit(&p, &d);
    try p.check();
    const want = [_]u32{ push.header(SUBCH, gr.SET_COLOR_TARGET_A, 9), 0x10, 0x0001_0000, 64, 32, 0xd5, 0x20, 1, 0, 0 };
    try testing.expect(std.mem.indexOf(u32, p.words(), &want) != null);
    // (the depth target X8Z24: depth in bits 0..23, no stencil)
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{ push.header(SUBCH, SET_ZT_A, 5), 0x10, 0x0003_0000, ZT_X8Z24, 0x20, 0 }) != null);
    // (a stencil test needs its plane; with it, S8Z24, STENCIL_IS_SEPARATE
    // and SET_ST_*, as NVK sends a Blackwell D24S8 image)
    d.depth.?.stencil = .{};
    try testing.expect(std.mem.indexOf(u8, whyNot(&d).?, "stencil plane") != null);
    d.depth.?.stencil_va = 0x10_0004_0000;
    try testing.expectEqual(@as(?[]const u8, null), whyNot(&d));
    p = Push{ .buf = &buf };
    emit(&p, &d);
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{ push.header(SUBCH, SET_ZT_A, 5), 0x10, 0x0003_0000, ZT_S8Z24 | ZT_STENCIL_IS_SEPARATE, 0x20, 0 }) != null);
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{ push.header(SUBCH, SET_ST_A, 4), 0x10, 0x0004_0000, 0x20, 0 }) != null);
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{ push.header(SUBCH, SET_ST_SIZE_A, 2), 64, 32 }) != null);
    // (float depths: ZF32)
    d.depth.?.float = true;
    p = Push{ .buf = &buf };
    emit(&p, &d);
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{ push.header(SUBCH, SET_ZT_A, 5), 0x10, 0x0003_0000, ZT_ZF32_X24S8 | ZT_STENCIL_IS_SEPARATE, 0x20, 0 }) != null);
    d.depth.?.float = false;
    // (front counter-clockwise in the target's rows: the engine's CW)
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{push.headerImmd(SUBCH, gr.OGL_SET_FRONT_FACE, FRONT_CW)}) != null);
    try testing.expect(frontCcwOf(frontFaceWord(true)) and !frontCcwOf(frontFaceWord(false)));
    // (a target off a GOB is refused as block linear)
    d.target.va += 128;
    try testing.expect(whyNot(&d) != null);
}

test "gl3d: texture headers and samplers: a level of RGBA8 rows is the renderer's own header (draw.sig's) word for word; a block-linear ZF32 level; a sampler's wraps, comparison and border; the pools sent with their caches invalidated" {
    // rows: the compositor's header, the same words (normalized in the
    // header both: the compositor's sampler forces texels)
    const t = gr.Texture{ .va = 0x12_3456_7800, .width = 50, .height = 20, .pitch = 256, .format = .rgba8 };
    try testing.expectEqualSlices(u32, &gr.headerWords(t), &headerWords(.{ .va = t.va, .width = 50, .height = 20, .components = .a8b8g8r8, .data = .unorm, .pitch = 256 }));
    try testing.expect(headerFits(.{ .va = t.va, .width = 50, .height = 20, .components = .a8b8g8r8, .data = .unorm, .pitch = 256 }));
    try testing.expect(!headerFits(.{ .va = t.va + 4, .width = 50, .height = 20, .components = .a8b8g8r8, .data = .unorm, .pitch = 256 }));
    try testing.expect(!headerFits(.{ .va = t.va, .width = 50, .height = 20, .components = .a8b8g8r8, .data = .unorm, .pitch = 200 }));
    // block linear: BLOCKLINEAR_V2 (3), the address's bits 9.. in word 0,
    // blocks 2^4 GOBs high, TWO_D, ZF32 floats, its sources
    const z = headerWords(.{ .va = 0x2_0000_4200, .width = 640, .height = 360, .components = .zf32, .data = .float, .block = 4, .sources = .{ .r, .zero, .zero, .one_float } });
    try testing.expectEqual(@as(u32, 3), z[3] >> 28);
    try testing.expectEqual(@as(u32, 0x4200), z[0]);
    try testing.expectEqual(@as(u32, 2), z[1]);
    try testing.expectEqual(@as(u32, 4), (z[2] >> 3) & 7);
    try testing.expectEqual(@as(u32, 1), (z[4] >> 22) & 0xf);
    try testing.expectEqual(@as(u32, 0x2f), (z[3] >> 16) & 0x7f);
    try testing.expectEqual(@as(u32, 2), (z[3] >> 12) & 0xf);
    try testing.expectEqual(@as(u32, 0b111_000_000_010), z[3] & 0xfff);
    try testing.expectEqual(@as(u32, 639), z[4] & 0x1_ffff);
    try testing.expectEqual(@as(u32, 359), z[5] & 0x1_ffff);
    try testing.expect(z[4] & (1 << 17) != 0); // normalized
    try testing.expect(!headerFits(.{ .va = 0x2_0000_4100, .width = 640, .height = 360, .components = .zf32, .data = .float, .block = 4 }));
    // samplers: the compositor's linear one but for normalized coordinates
    const lin = samplerWords(.{ .linear = true });
    const want = gr.samplerWords(.linear);
    try testing.expectEqual(want[0], lin[0]);
    try testing.expectEqual(want[1] & ~@as(u32, 1 << 25), lin[1]);
    const near = samplerWords(.{ .wrap = .{ .wrap, .mirror, .border }, .compare = 3, .border = .{ 1, 2, 3, 4 } });
    try testing.expectEqual(@as(u32, 0 | (1 << 3) | (3 << 6)), near[0] & 0x1ff);
    try testing.expect(near[0] & (1 << 9) != 0);
    try testing.expectEqual(@as(u32, 3), (near[0] >> 10) & 7);
    try testing.expectEqual(@as(u32, 1), near[1] & 7);
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, near[4..8]);
    try testing.expectEqual(@as(u32, 0x0030_0007), handleOf(7, 3));
    // a draw naming pools: sent, its caches invalidated when fresh
    var buf: [MAX_DWORDS]u32 = undefined;
    var p = Push{ .buf = &buf };
    var d = Draw{
        .vertex = .{ .va = 0x10_0000_0000, .registers = 24, .bytes = 0x300 },
        .pixel = .{ .va = 0x10_0000_1000, .registers = 32, .bytes = 0x200 },
        .cb_va = 0x10_0000_2000,
        .cb_bytes = 0x400,
        .zero_va = 0x10_0000_3000,
        .target = .{ .va = 0x10_0001_0000, .width = 64, .height = 32, .pitch = 256 },
        .format = .rgba8,
        .scale = .{ 32, 16, 0.5 },
        .offset = .{ 32, 16, 0.5 },
        .scissor = .{ 0, 0, 64, 32 },
        .count = 6,
    };
    d.tex = .{ .headers_va = 0x30_0000_0000, .headers = 1 << 17, .samplers_va = 0x30_0040_0000, .samplers = 1 << 12, .fresh = true };
    try testing.expectEqual(@as(?[]const u8, null), whyNot(&d));
    emitNext(&p, &d);
    try p.check();
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{ push.header(SUBCH, gr.SET_TEX_HEADER_POOL_A, 3), 0x30, 0, (1 << 17) - 1 }) != null);
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{ push.header(SUBCH, gr.SET_TEX_SAMPLER_POOL_A, 3), 0x30, 0x0040_0000, (1 << 12) - 1 }) != null);
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{ push.header(SUBCH, gr.INVALIDATE_SAMPLER_CACHE_NO_WFI, 2), 0, 0 }) != null);
    // (the whole state, every target, depth and stencil, and the pools: fits)
    var all = d;
    for (&all.more) |*m| m.* = .{ .va = 0x10_0002_0000, .pitch = 256, .format = .bgra8 };
    all.color_gobs = 2;
    all.target.va = 0x10_0001_0000;
    all.depth = .{ .va = 0x10_0003_0000, .stencil_va = 0x10_0004_0000, .width = 64, .height = 32, .gobs_log2 = 2, .tested = true, .write = true, .stencil = .{}, .back = .{} };
    p = Push{ .buf = &buf };
    emit(&p, &all);
    try p.check();
    try testing.expect(p.words().len < MAX_DWORDS);
    d.tex.?.headers_va += 16;
    try testing.expect(whyNot(&d) != null);
}

test "gl3d on Turing: TURING_A's stream, one depth-stencil surface (S8Z24), no SET_ST_*, a program's address in two words" {
    var d = Draw{
        .vertex = .{ .va = 0x10_0000_0000, .registers = 24, .bytes = 0x300 },
        .pixel = .{ .va = 0x10_0000_1000, .registers = 32, .bytes = 0x200 },
        .cb_va = 0x10_0000_2000,
        .cb_bytes = 0x400,
        .zero_va = 0x10_0000_3000,
        .target = .{ .va = 0x10_0001_0000, .width = 64, .height = 32, .pitch = 256 },
        .format = .rgba8,
        .scale = .{ 32, 16, 0.5 },
        .offset = .{ 32, 16, 0.5 },
        .scissor = .{ 0, 0, 64, 32 },
        .count = 6,
        .color_gobs = 2,
        .sm = .sm_75,
        .depth = .{ .va = 0x10_0003_0000, .width = 64, .height = 32, .gobs_log2 = 2, .tested = true, .write = true },
    };
    try testing.expectEqual(@as(?[]const u8, null), whyNot(&d));
    var buf: [MAX_DWORDS]u32 = undefined;
    var p = Push{ .buf = &buf };
    emit(&p, &d);
    try p.check();
    try testing.expectEqualSlices(u32, &.{ push.header(SUBCH, push.SET_OBJECT, 1), gr.TURING_A }, p.words()[0..2]);
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{ push.header(SUBCH, SET_ZT_A, 5), 0x10, 0x0003_0000, ZT_X8Z24, 0x20, 0 }) != null);
    // a stencil test: the stencil in the depth's words, no plane of its own
    d.depth.?.stencil = .{};
    try testing.expectEqual(@as(?[]const u8, null), whyNot(&d));
    p = Push{ .buf = &buf };
    emit(&p, &d);
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{ push.header(SUBCH, SET_ZT_A, 5), 0x10, 0x0003_0000, ZT_S8Z24, 0x20, 0 }) != null);
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{push.header(SUBCH, SET_ST_A, 4)}) == null);
    // the programs' addresses: two words each, the vertex's and the pixel's
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{ push.header(SUBCH, gr.SET_PIPELINE_PROGRAM_ADDRESS_A + 64 * gr.STAGE_VERTEX, 2), 0x10, 0 }) != null);
    try testing.expect(std.mem.indexOf(u32, p.words(), &[_]u32{ push.header(SUBCH, gr.SET_PIPELINE_PROGRAM_ADDRESS_A + 64 * gr.STAGE_PIXEL, 2), 0x10, 0x1000 }) != null);
    // what Turing has not is refused before it is sent
    d.depth.?.stencil_va = 0x10_0004_0000;
    try testing.expect(std.mem.indexOf(u8, whyNot(&d).?, "Turing") != null);
    d.depth.?.stencil_va = null;
    d.depth.?.float = true;
    try testing.expect(std.mem.indexOf(u8, whyNot(&d).?, "ZF32_X24S8") != null);
    d.depth.?.stencil = null;
    try testing.expectEqual(@as(?[]const u8, null), whyNot(&d));
    try testing.expectEqual(ZT_ZF32, ztFormat(.sm_75, d.depth.?));
}
