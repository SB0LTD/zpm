//! @zpm/nvidia draw — rectangles drawn by the RTX's 3D engine (BLACKWELL_B,
//! class 0xce97), over any Device (Galaxy's kernel driver, or EmuDevice in
//! the tests).
//!
//! What a compositor draws with, the same calls as the Adreno's renderer
//! (adreno/draw.sig; gpu/draw.sig is the interface above both): a solid
//! color, an image (a texture times a color), a mask (an 8-bit coverage
//! texture times a color), each a rectangle in window pixels, replacing the
//! target's pixels or blended over them (premultiplied alpha), inside a
//! scissor; and the same with a rounded rectangle's coverage worked out per
//! pixel, a mask times a gradient, a soft dithered disc (a glow), a
//! rounded rectangle's soft shadow, a box blur along a row or a column, and
//! frosted glass (gfx's glassRoundRect: a blurred backdrop, a tint, a rim
//! and an edge inside a rounded rectangle). A pass may draw into several
//! targets in turn (retarget: the engine idle and its texture cache emptied
//! between them), so a backdrop is downsampled, blurred and composited in
//! one submission. The
//! rasterizer walks the rectangle, the texture unit filters, the
//! render backend blends: no compute kernel.
//!
//! How a rectangle reaches the engine. It is a triangle strip of four
//! vertices with no vertex buffer: the vertex program reads the vertex's
//! index and picks a corner from the rectangle's record, 192 bytes the CPU
//! wrote (the corners in clip space, the varyings at the corners, the
//! color, the shape's numbers, the texture's handle). The record is bound
//! as constant buffer 0 of the vertex and the pixel stage, so a rectangle
//! costs nine dwords of pushbuffer: the buffer's address, its two bindings,
//! and the draw. A texture is a 32-byte header in a pool and one of two
//! samplers (nearest, linear: both unnormalized, clamped to the edge); the
//! pixel program is handed their indices in the record and samples through
//! them (Blackwell has no bound textures).
//!
//! The methods and their values are NVK's for this class (Mesa's Vulkan
//! driver, conformant on it; read as documentation), sent raw: NVK sends a
//! draw from a macro, and its two privileged-register writes (one masks the
//! "Out Of Range Address" shader exception) have no raw form. So each
//! vertex program stores exactly what its pixel program reads, which is
//! the case NVK says never raises that exception.
//!
//! One pass is one pushbuffer: begin(target), the rectangles in order, then
//! submit. The whole state is sent in every pass (a few hundred dwords):
//! the channel may have drawn something else in between.
//!
//! Colors are premultiplied, four floats (r, g, b, a) in [0, 1].
//!
//! On the emulated RTX (emu3d.sig) the interface's fourteen cases are the
//! CPU reference's within 2 of 255. Nothing here has run on the Legion's
//! RTX yet.
//!
//! **Turing** (the RTX 2080 Ti: Options.sm = .sm_75). The same passes on
//! TURING_A (0xc597, clc597.h): 625 of its 655 methods are BLACKWELL_B's
//! at the same address with the same fields (compared method by method
//! with Mesa's headers), and the stream differs where NVK's does for the
//! class: no SET_TEXTURE_HEADER_VERSION (Hopper's), no
//! SET_VARIABLE_PIXEL_RATE_SHADING_TABLE_SELECT (Ampere B's), the shader
//! cache control off (NVK: Ada's on), a program's address in two words (the
//! prefetch word after it is Ampere B's; 0x201c is reserved on Turing).
//! A texture's header is Maxwell's TEXHEAD_PITCH (clb097tex.h, as NIL
//! fills it below Hopper), the samplers' words the same. The programs are
//! the same texts with the three forms sm_75 has not: I2F for I2FP, SEL
//! for FSEL (each here picks between registers: bits for bits), and TEX
//! without .DXY (sm_100's derivative mode; one level, so the same texel).
//! Proven on the emulated engine only (emu3d as TURING_A).
//!
//! Allocation-free: four device buffers (the programs, the pools, the
//! records, the pushbuffer), sized at init.

const std = @import("std");
const push = @import("push.sig");
const sph = @import("sph.sig");
const sm120_asm = @import("sm120_asm.sig");
const device = @import("device.sig");

pub const Device = device.Device;
pub const Buffer = device.Buffer;
pub const Fence = device.Fence;

pub const Error = device.Error || sm120_asm.Error || error{
    /// The pass's rectangles did not fit the stream or the records.
    StreamFull,
    /// Its textures' headers did not fit the pool.
    StateFull,
    BadKernel,
    /// A rectangle before begin(), or begin() twice.
    NoPass,
};

// ── The types (gpu/draw.sig's, under this module's names) ───────────────────

pub const Format = enum(u8) {
    /// R, G, B, A.
    rgba8,
    /// B, G, R, A (a little-endian 0xAARRGGBB word).
    bgra8,
    /// One byte, read as (v, 0, 0, 1).
    r8,
};

/// What a pass draws to: `height` rows of `pitch` bytes at `va`. The
/// engine takes rows a multiple of 128 bytes apart, from an address that
/// is one too.
pub const Target = struct {
    va: u64,
    width: u32,
    height: u32,
    pitch: u32,
    format: Format = .bgra8,
};

pub const Filter = enum(u8) { nearest = 0, linear = 1 };

/// A texture a rectangle samples, with unnormalized coordinates (texels),
/// clamped to its edge; one level, rows of `pitch` bytes (a multiple of 32,
/// from an address that is one too).
pub const Texture = struct {
    va: u64,
    width: u32,
    height: u32,
    pitch: u32,
    format: Format = .bgra8,
    filter: Filter = .linear,
    /// Its alpha reads as one whatever its bytes hold.
    no_alpha: bool = false,
};

pub const Blend = enum(u8) {
    /// The color replaces the pixel.
    replace,
    /// Premultiplied source over: color + pixel * (1 - color's alpha).
    over,
};

/// What a rectangle's pixels are.
pub const Kind = enum(u8) { solid, image, mask, rrect, ring, image_rr, mask_grad, glow, shadow, box, glass, glass_plain };
pub const KINDS = 12;

/// A rectangle's corners: x0, y0, x1, y1 (pixels; x1 and y1 past the end).
pub const Rect = [4]f32;
/// Premultiplied r, g, b, a.
pub const Color = [4]f32;

/// A rounded rectangle as the coverage programs take it: its centre, its
/// half size less the radius, the radius.
pub const Shape = struct {
    cx: f32,
    cy: f32,
    kx: f32,
    ky: f32,
    rad: f32,

    /// The rounded rectangle at (x, y), `w` by `h`, its corners' radius
    /// at most half its shorter side (gpu/draw.sig's Shape.of).
    pub fn of(x: f32, y: f32, w: f32, h: f32, radius: f32) Shape {
        const hw = w / 2;
        const hh = h / 2;
        const rad = @min(radius, @min(hw, hh));
        return .{ .cx = x + hw, .cy = y + hh, .kx = hw - rad, .ky = hh - rad, .rad = rad };
    }
};

/// Just under half a step of 255 (gpu/draw.sig's DROP): a glow's color is
/// this much lower once multiplied, so it blends to what a compositor that
/// drops the fraction has.
pub const DROP: f32 = 0.49 / 255.0;

/// A paint that changes across a shape (maskGradient; gpu/draw.sig's).
/// With q1 and q2 two lines in window pixels (x's and y's factors, then a
/// constant), t is |(q1, q2)| * around + q1 * along, held to [0, 1]. The
/// color is `a` at 0, `b` at `mid` and `c` at 1 (straight: r, g, b, a).
pub const Gradient = struct {
    q1: [3]f32,
    q2: [3]f32 = .{ 0, 0, 0 },
    along: f32 = 1,
    around: f32 = 0,
    a: Color,
    b: Color,
    c: Color,
    mid: f32 = 0.5,
};

/// What a shadow leaves alone, and gfx's ways (gpu/draw.sig's Deep, whose
/// comment says what each is). The defaults have none of them.
pub const Deep = struct {
    from_x: f32 = 1e30,
    above: f32 = -1e30,
    below: f32 = 1e30,
    left: f32 = -1e30,
    right: f32 = 1e30,
    step: f32 = 0,
    run_from: f32 = 0,
    run_end: f32 = -1e30,
};

// ── The 3D engine's methods (clce97.h, by address) ──────────────────────────

/// The subchannel the 3D engine is bound to (NVK's; compute is on 1).
pub const SUBCH: u32 = 0;
pub const BLACKWELL_B: u32 = 0xce97;
/// Turing's 3D class (clc597.h: the RTX 2080 Ti's).
pub const TURING_A: u32 = 0xc597;

/// A shader model (sm_120: Blackwell; sm_75: Turing).
pub const Sm = push.Sm;

/// The 3D class of shader model `sm`'s chips.
pub fn classFor(sm: Sm) u32 {
    return if (sm == .sm_75) TURING_A else BLACKWELL_B;
}

pub const SET_API_MANDATED_EARLY_Z: u32 = 0x0210;
pub const SET_DRAW_CONTROL_A: u32 = 0x0260;
pub const DRAW_VERTEX_ARRAY_BEGIN_END_A: u32 = 0x0270;
pub const DRAW_VERTEX_ARRAY_BEGIN_END_B: u32 = 0x0274;
pub const SET_VARIABLE_PIXEL_RATE_SHADING_TABLE_SELECT: u32 = 0x02cc;
pub const SET_SUBTILING_PERF_KNOB_A: u32 = 0x0360;
pub const SET_RASTER_ENABLE: u32 = 0x037c;
pub const SET_RASTER_INPUT: u32 = 0x0740;
pub const SET_HYBRID_ANTI_ALIAS_CONTROL: u32 = 0x0754;
pub const SET_SHADER_LOCAL_MEMORY_WINDOW: u32 = 0x077c;
pub const SET_TEXTURE_HEADER_VERSION: u32 = 0x07ac;
pub const SET_COLOR_TARGET_A: u32 = 0x0800;
pub const SET_VIEWPORT_SCALE_X: u32 = 0x0a00;
pub const SET_VIEWPORT_COORDINATE_SWIZZLE: u32 = 0x0a18;
pub const SET_VIEWPORT_CLIP_HORIZONTAL: u32 = 0x0c00;
pub const SET_VIEWPORT_Z_CLIP: u32 = 0x0d7c;
pub const SET_SHADER_CACHE_CONTROL: u32 = 0x0d94;
pub const INVALIDATE_SHADER_CACHES_NO_WFI: u32 = 0x0da4;
pub const SET_FRONT_POLYGON_MODE: u32 = 0x0dac;
pub const SET_POLY_SMOOTH: u32 = 0x0db4;
pub const SET_POLY_OFFSET_POINT: u32 = 0x0dc0;
pub const SET_PATCH: u32 = 0x0dcc;
pub const SET_WINDOW_OFFSET_X: u32 = 0x0df8;
pub const SET_SCISSOR_ENABLE: u32 = 0x0e00;
pub const SET_POST_Z_PS_IMASK: u32 = 0x0f1c;
pub const SET_VERTEX_STREAM_SUBSTITUTE_A: u32 = 0x0f84;
pub const SET_SINGLE_CT_WRITE_CONTROL: u32 = 0x0f90;
pub const SET_CT_MRT_ENABLE: u32 = 0x0fac;
pub const SET_SAMPLE_MASK_X0_Y0: u32 = 0x0fbc;
pub const SET_SURFACE_CLIP_HORIZONTAL: u32 = 0x0ff4;
pub const SET_VERTEX_ID_BASE: u32 = 0x1118;
pub const SET_FILL_VIA_TRIANGLE: u32 = 0x113c;
pub const SET_CONSERVATIVE_RASTER: u32 = 0x1148;
pub const SET_MESH_CONTROL: u32 = 0x114c;
pub const SET_VERTEX_ATTRIBUTE_A: u32 = 0x1160;
pub const SET_ANTI_ALIAS_SAMPLE_POSITIONS: u32 = 0x11e0;
pub const SET_CT_SELECT: u32 = 0x121c;
pub const SET_SAMPLER_BINDING: u32 = 0x1234;
pub const INVALIDATE_TEXTURE_DATA_CACHE_NO_WFI: u32 = 0x1288;
/// The engine's work so far finished before the next method (NVC797's).
pub const WAIT_FOR_IDLE: u32 = 0x0110;
pub const SET_SHADING_RATE_INDEX_SURFACE: u32 = 0x12a8;
pub const SET_DEPTH_TEST: u32 = 0x12cc;
pub const SET_SHADE_MODE: u32 = 0x12d4;
pub const SET_BLEND_STATE_PER_TARGET: u32 = 0x12e4;
pub const SET_DEPTH_WRITE: u32 = 0x12e8;
pub const SET_ALPHA_TEST: u32 = 0x12ec;
pub const SET_DEPTH_FUNC: u32 = 0x130c;
pub const SET_BLEND_CONST_RED: u32 = 0x131c;
pub const SET_BLEND_SEPARATE_FOR_ALPHA: u32 = 0x133c;
pub const SET_SINGLE_ROP_CONTROL: u32 = 0x135c;
pub const SET_BLEND: u32 = 0x1360;
pub const SET_STENCIL_TEST: u32 = 0x1380;
pub const SET_WINDOW_ORIGIN: u32 = 0x13ac;
pub const INVALIDATE_SAMPLER_CACHE_NO_WFI: u32 = 0x1424;
pub const SET_GLOBAL_BASE_VERTEX_INDEX: u32 = 0x1434;
pub const SET_USER_CLIP_ENABLE: u32 = 0x1510;
pub const SET_ANTI_ALIAS_ENABLE: u32 = 0x1534;
pub const SET_ZT_SELECT: u32 = 0x1538;
pub const SET_ANTI_ALIAS_ALPHA_CONTROL: u32 = 0x153c;
pub const SET_RENDER_ENABLE_C: u32 = 0x1558;
pub const SET_TEX_SAMPLER_POOL_A: u32 = 0x155c;
pub const SET_TEX_HEADER_POOL_A: u32 = 0x1574;
pub const SET_ACTIVE_ZCULL_REGION: u32 = 0x1590;
pub const SET_RT_LAYER: u32 = 0x15cc;
pub const SET_ANTI_ALIAS: u32 = 0x15d0;
pub const SET_EDGE_FLAG: u32 = 0x15e4;
pub const SET_ATTRIBUTE_DEFAULT: u32 = 0x1610;
pub const SET_DA_PRIMITIVE_RESTART: u32 = 0x1644;
pub const SET_DA_OUTPUT: u32 = 0x164c;
pub const SET_PROVOKING_VERTEX: u32 = 0x1684;
pub const CHECK_SPH_VERSION: u32 = 0x16a8;
pub const CHECK_AAM_VERSION: u32 = 0x1794;
pub const OGL_SET_CULL: u32 = 0x1918;
pub const OGL_SET_FRONT_FACE: u32 = 0x191c;
pub const SET_VIEWPORT_PIXEL: u32 = 0x1924;
pub const SET_VIEWPORT_SCALE_OFFSET: u32 = 0x192c;
pub const SET_VIEWPORT_CLIP_CONTROL: u32 = 0x193c;
pub const SET_USER_CLIP_OP: u32 = 0x1940;
pub const SET_PRIMITIVE_TOPOLOGY_CONTROL: u32 = 0x1948;
pub const SET_WINDOW_CLIP_ENABLE: u32 = 0x194c;
pub const SET_ZCULL_BOUNDS: u32 = 0x196c;
pub const SET_PRIMITIVE_TOPOLOGY: u32 = 0x1970;
pub const SET_CLIP_ID_TEST: u32 = 0x197c;
pub const SET_DEPTH_BOUNDS_TEST: u32 = 0x19bc;
pub const SET_LOGIC_OP: u32 = 0x19c4;
pub const SET_COLOR_COMPRESSION: u32 = 0x19e0;
pub const SET_CT_WRITE: u32 = 0x1a00;
pub const SET_VERTEX_STREAM_A_FORMAT: u32 = 0x1c00;
pub const SET_VERTEX_STREAM_B_FORMAT: u32 = 0x1d00;
pub const SET_BLEND_PER_TARGET_SEPARATE_FOR_ALPHA: u32 = 0x1e00;
pub const SET_PIPELINE_SHADER: u32 = 0x2000;
pub const SET_PIPELINE_REGISTER_COUNT: u32 = 0x200c;
pub const SET_PIPELINE_PROGRAM_ADDRESS_A: u32 = 0x2014;
pub const SET_CONSTANT_BUFFER_SELECTOR_A: u32 = 0x2380;
pub const BIND_GROUP_CONSTANT_BUFFER: u32 = 0x2410;
pub const SET_COLOR_CLAMP: u32 = 0x2600;

/// A pipeline stage's index (NVK's: the stage's type), and its binding
/// group for constant buffers.
pub const STAGE_VERTEX: u32 = 1;
pub const STAGE_PIXEL: u32 = 5;
pub const GROUP_VERTEX: u32 = 0;
pub const GROUP_PIXEL: u32 = 4;

/// SET_COLOR_TARGET_FORMAT's values.
pub fn targetFormat(f: Format) u32 {
    return switch (f) {
        .bgra8 => 0xcf, // A8R8G8B8
        .rgba8 => 0xd5, // A8B8G8R8
        .r8 => 0xf3,
    };
}

/// SET_COLOR_TARGET_MEMORY: rows of bytes (LAYOUT_PITCH), not blocks.
pub const TARGET_MEMORY_PITCH: u32 = 0x1000;
/// SET_PRIMITIVE_TOPOLOGY: a triangle strip.
pub const TOPOLOGY_TRIANGLE_STRIP: u32 = 5;
/// SET_DRAW_CONTROL_A: the first primitive and instance, the instances
/// iterated by the engine (NVK's word).
pub const DRAW_CONTROL: u32 = 0x200;
/// A vertex attribute with no stream behind it (NVK's: it reads zeros).
pub const ATTRIBUTE_INACTIVE: u32 = 0x3820_0040;
/// The blend's values (the OpenGL names' numbers, as NVK sends).
pub const BLEND_FUNC_ADD: u32 = 0x8006;
pub const BLEND_ONE: u32 = 0x4001;
pub const BLEND_ONE_MINUS_SRC_ALPHA: u32 = 0x4303;

// ── A rectangle's record ────────────────────────────────────────────────────

/// Bytes a record (a constant buffer's size and address are multiples of 64).
pub const RECORD = 192;
/// Where a record's parts are (bytes): the corners in clip space (x0, y0,
/// x1, y1), the varyings at them (s0, t0, s1, t1), the color, five
/// vectors a kind's program reads its own way (P1 on), the texture's
/// handle.
pub const AT_CORNERS = 0x00;
pub const AT_VARYINGS = 0x10;
pub const AT_COLOR = 0x20;
pub const AT_P1 = 0x30;
pub const AT_P2 = 0x40;
pub const AT_HANDLE = 0x80;
/// The floats a kind's program may have after the color.
const PARAMS = (AT_HANDLE - AT_P1) / 4;

// ── The programs ────────────────────────────────────────────────────────────
// Constant buffer 0 is the rectangle's record. A pixel program's color
// leaves in R0..R3.

/// A solid rectangle's vertex program: the vertex's index picks the corner
/// (bit 0: the right-hand ones, bit 1: the lower ones); z is 0 and w is 1.
/// It stores the position and nothing else.
const VS_FLAT =
    \\ALD R0, a[0x2fc]
    \\LDC R4, c[0x0][0x0]
    \\LDC R5, c[0x0][0x4]
    \\LDC R8, c[0x0][0x8]
    \\LDC R9, c[0x0][0xc]
    \\LOP3.LUT R1, R0, 0x1, RZ, 0xc0, !PT
    \\LOP3.LUT R2, R0, 0x2, RZ, 0xc0, !PT
    \\ISETP.NE.AND P0, PT, R1, RZ, PT
    \\ISETP.NE.AND P1, PT, R2, RZ, PT
    \\SEL R4, R8, R4, P0
    \\SEL R5, R9, R5, P1
    \\MOV R6, 0x0
    \\MOV R7, 0x3f800000
    \\AST.128 a[0x70], R4
    \\EXIT
;

/// The same with the corner's varyings (two words: a texture coordinate,
/// or the pixel's position) stored as generic vector 0's x and y.
const VS_VARY =
    \\ALD R0, a[0x2fc]
    \\LDC R4, c[0x0][0x0]
    \\LDC R5, c[0x0][0x4]
    \\LDC R8, c[0x0][0x8]
    \\LDC R9, c[0x0][0xc]
    \\LDC R10, c[0x0][0x10]
    \\LDC R11, c[0x0][0x14]
    \\LDC R12, c[0x0][0x18]
    \\LDC R13, c[0x0][0x1c]
    \\LOP3.LUT R1, R0, 0x1, RZ, 0xc0, !PT
    \\LOP3.LUT R2, R0, 0x2, RZ, 0xc0, !PT
    \\ISETP.NE.AND P0, PT, R1, RZ, PT
    \\ISETP.NE.AND P1, PT, R2, RZ, PT
    \\SEL R4, R8, R4, P0
    \\SEL R5, R9, R5, P1
    \\SEL R10, R12, R10, P0
    \\SEL R11, R13, R11, P1
    \\MOV R6, 0x0
    \\MOV R7, 0x3f800000
    \\AST.128 a[0x70], R4
    \\AST.64 a[0x80], R10
    \\EXIT
;

/// A pixel program's start: the two varyings into R4 and R5, carried in
/// perspective as NAK has it (each over w, times the reciprocal of 1/w).
const VARYINGS =
    \\IPA.PASS R0, a[0x7c]
    \\IPA.PASS R4, a[0x80]
    \\IPA.PASS R5, a[0x84]
    \\MUFU.RCP R0, R0
    \\FMUL.RZ R4, R4, R0
    \\FMUL.RZ R5, R5, R0
    \\
;

/// The texel at (R4, R5) through the record's handle: red, green, blue,
/// alpha into R0..R3.
const SAMPLE =
    \\LDC R6, c[0x0][0x80]
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\
;

/// The record's color into R8..R11.
const COLOR =
    \\LDC R8, c[0x0][0x20]
    \\LDC R9, c[0x0][0x24]
    \\LDC R10, c[0x0][0x28]
    \\LDC R11, c[0x0][0x2c]
    \\
;

/// A rounded rectangle's coverage at a pixel, as gfx.sdRoundRect: with q =
/// |p - centre| - k (k: the half size less the radius), the distance is
/// length(max(q, 0)) + min(max(q.x, q.y), 0) - radius, and the coverage a
/// half less that, between 0 and 1. The pixel's offset from the centre is
/// in registers `dx` and `dy` (kept), -k in `kx` and `ky`, -radius in
/// `rad`; the coverage lands in `out`, and `t1` and `t2` are used.
fn coverage(comptime dx: u8, comptime dy: u8, comptime kx: u8, comptime ky: u8, comptime rad: u8, comptime out: u8, comptime t1: u8, comptime t2: u8) []const u8 {
    return distance(dx, dy, kx, ky, rad, out, t1, t2) ++ std.fmt.comptimePrint(
        \\FADD.SAT R{[out]d}, -R{[out]d}, 0.5
        \\
    , .{ .out = out });
}

/// The signed distance itself (coverage's, before the coverage is taken
/// from it), into `out`.
fn distance(comptime dx: u8, comptime dy: u8, comptime kx: u8, comptime ky: u8, comptime rad: u8, comptime out: u8, comptime t1: u8, comptime t2: u8) []const u8 {
    return std.fmt.comptimePrint(
        \\FADD R{[t1]d}, |R{[dx]d}|, R{[kx]d}
        \\FADD R{[t2]d}, |R{[dy]d}|, R{[ky]d}
        \\FMNMX R{[out]d}, R{[t1]d}, R{[t2]d}, !PT
        \\FMNMX R{[out]d}, R{[out]d}, RZ, PT
        \\FMNMX R{[t1]d}, R{[t1]d}, RZ, !PT
        \\FMNMX R{[t2]d}, R{[t2]d}, RZ, !PT
        \\FMUL R{[t1]d}, R{[t1]d}, R{[t1]d}
        \\FFMA R{[t1]d}, R{[t2]d}, R{[t2]d}, R{[t1]d}
        \\MUFU.SQRT R{[t1]d}, R{[t1]d}
        \\FADD R{[out]d}, R{[out]d}, R{[t1]d}
        \\FADD R{[out]d}, R{[out]d}, R{[rad]d}
        \\
    , .{ .dx = dx, .dy = dy, .kx = kx, .ky = ky, .rad = rad, .out = out, .t1 = t1, .t2 = t2 });
}

/// The record's color.
const FS_SOLID =
    \\LDC R0, c[0x0][0x20]
    \\LDC R1, c[0x0][0x24]
    \\LDC R2, c[0x0][0x28]
    \\LDC R3, c[0x0][0x2c]
    \\EXIT
;

/// The texel times the color.
const FS_IMAGE = VARYINGS ++ SAMPLE ++ COLOR ++
    \\FMUL R0, R0, R8
    \\FMUL R1, R1, R9
    \\FMUL R2, R2, R10
    \\FMUL R3, R3, R11
    \\EXIT
;

/// The texel's first channel (coverage) times the color.
const FS_MASK = VARYINGS ++ SAMPLE ++ COLOR ++
    \\FMUL R1, R0, R9
    \\FMUL R2, R0, R10
    \\FMUL R3, R0, R11
    \\FMUL R0, R0, R8
    \\EXIT
;

/// A filled rounded rectangle. The varyings are the pixel's position.
/// P1: -centre x, y, then -k x, y; P2.x: -radius.
const FS_RRECT = VARYINGS ++
    \\LDC R12, c[0x0][0x30]
    \\LDC R13, c[0x0][0x34]
    \\LDC R14, c[0x0][0x38]
    \\LDC R15, c[0x0][0x3c]
    \\LDC R16, c[0x0][0x40]
    \\FADD R4, R4, R12
    \\FADD R5, R5, R13
    \\
++ coverage(4, 5, 14, 15, 16, 20, 21, 22) ++ COLOR ++
    \\FMUL R0, R8, R20
    \\FMUL R1, R9, R20
    \\FMUL R2, R10, R20
    \\FMUL R3, R11, R20
    \\EXIT
;

/// A stroked rounded rectangle: the outer shape's coverage less the
/// inner's (the same centre), not below 0.
/// P1: -centre x, y, then -k x, y (outer); P2: -radius outer, -radius
/// inner, then -k x, y (inner).
const FS_RING = VARYINGS ++
    \\LDC R12, c[0x0][0x30]
    \\LDC R13, c[0x0][0x34]
    \\LDC R14, c[0x0][0x38]
    \\LDC R15, c[0x0][0x3c]
    \\LDC R16, c[0x0][0x40]
    \\LDC R17, c[0x0][0x44]
    \\LDC R18, c[0x0][0x48]
    \\LDC R19, c[0x0][0x4c]
    \\FADD R4, R4, R12
    \\FADD R5, R5, R13
    \\
++ coverage(4, 5, 14, 15, 16, 20, 21, 22) ++ coverage(4, 5, 18, 19, 17, 23, 21, 22) ++
    \\FADD R20, R20, -R23
    \\FMNMX R20, R20, RZ, !PT
    \\
++ COLOR ++
    \\FMUL R0, R8, R20
    \\FMUL R1, R9, R20
    \\FMUL R2, R10, R20
    \\FMUL R3, R11, R20
    \\EXIT
;

/// The texel times the color times a rounded rectangle's coverage. The
/// varyings are the texture coordinates; the pixel's position less the
/// centre is theirs scaled and moved.
/// P1: the scale x, y, then the offset x, y; P2: -k x, y, then -radius.
const FS_IMAGE_RR = VARYINGS ++ SAMPLE ++
    \\LDC R12, c[0x0][0x30]
    \\LDC R13, c[0x0][0x34]
    \\LDC R14, c[0x0][0x38]
    \\LDC R15, c[0x0][0x3c]
    \\LDC R16, c[0x0][0x40]
    \\LDC R17, c[0x0][0x44]
    \\LDC R18, c[0x0][0x48]
    \\FFMA R4, R4, R12, R14
    \\FFMA R5, R5, R13, R15
    \\
++ coverage(4, 5, 16, 17, 18, 20, 21, 22) ++ COLOR ++
    \\FMUL R0, R0, R8
    \\FMUL R1, R1, R9
    \\FMUL R2, R2, R10
    \\FMUL R3, R3, R11
    \\FMUL R0, R0, R20
    \\FMUL R1, R1, R20
    \\FMUL R2, R2, R20
    \\FMUL R3, R3, R20
    \\EXIT
;

/// One channel of a gradient's color into register `out`: a's, plus b - a
/// by R19 (the way to the middle stop), plus c - b by R20 (the way on from
/// it); the three at `at`, 0x10 and 0x20 further in the record.
fn stop(comptime out: u8, comptime at: u32) []const u8 {
    return std.fmt.comptimePrint(
        \\LDC R12, c[0x0][0x{[a]x}]
        \\LDC R13, c[0x0][0x{[b]x}]
        \\LDC R14, c[0x0][0x{[c]x}]
        \\FFMA R12, R13, R19, R12
        \\FFMA R{[out]d}, R14, R20, R12
        \\
    , .{ .out = out, .a = at, .b = at + 0x10, .c = at + 0x20 });
}

/// The texel's first channel (coverage) times a gradient: a path filled
/// with a paint. The varyings are the mask's texture coordinates, one a
/// pixel. With q1 and q2 two lines in them, t is |(q1, q2)| times R plus
/// q1 times L, held to [0, 1]; the color is a, then b - a by t up to the
/// middle stop, then c - b by the rest. Colors are straight here, and
/// leave premultiplied.
/// The color's place: q1's x, y, constant, then L; P1: q2's, then R; P2:
/// 1 / mid, -mid / (1 - mid), 1 / (1 - mid), the opacity; then a, b - a,
/// c - b.
const FS_MASK_GRAD = VARYINGS ++ SAMPLE ++ COLOR ++
    \\LDC R12, c[0x0][0x30]
    \\LDC R13, c[0x0][0x34]
    \\LDC R14, c[0x0][0x38]
    \\LDC R15, c[0x0][0x3c]
    \\FFMA R16, R4, R8, R10
    \\FFMA R16, R5, R9, R16
    \\FFMA R17, R4, R12, R14
    \\FFMA R17, R5, R13, R17
    \\FMUL R18, R16, R16
    \\FFMA R18, R17, R17, R18
    \\MUFU.SQRT R18, R18
    \\FMUL R18, R18, R15
    \\FFMA R18, R16, R11, R18
    \\FADD.SAT R18, R18, RZ
    \\LDC R8, c[0x0][0x40]
    \\LDC R9, c[0x0][0x44]
    \\LDC R10, c[0x0][0x48]
    \\LDC R11, c[0x0][0x4c]
    \\FMUL R19, R18, R8
    \\FADD.SAT R19, R19, RZ
    \\FFMA R20, R18, R10, R9
    \\FADD.SAT R20, R20, RZ
    \\
++ stop(21, 0x50) ++ stop(22, 0x54) ++ stop(23, 0x58) ++ stop(24, 0x5c) ++
    \\FMUL R24, R24, R0
    \\FMUL R3, R24, R11
    \\FMUL R0, R21, R3
    \\FMUL R1, R22, R3
    \\FMUL R2, R23, R3
    \\EXIT
;

/// A soft disc: the color (straight, its alpha last) whole inside the
/// inner radius, falling by a smooth step to nothing at the outer one,
/// spread by a 4 x 4 ordered dither (gpu/draw.sig's glowAlpha); the color
/// leaves times that alpha, less DROP, not below 0. The varyings are the
/// pixel's position. The dither's step for column x and row y is
/// 8 (e & 1) + (e & 2) + 4 (y & 1) + (y & 2) / 2, e being x xor y.
/// P1: -centre x, y, the inner radius, 1 / (outer - inner); P2: the
/// dither's scale (9 / (16 * 255)), its offset, 3, the outer radius
/// squared; then -DROP and 1.
const FS_GLOW = VARYINGS ++
    \\LDC R8, c[0x0][0x30]
    \\LDC R9, c[0x0][0x34]
    \\LDC R10, c[0x0][0x38]
    \\LDC R11, c[0x0][0x3c]
    \\LDC R12, c[0x0][0x40]
    \\LDC R13, c[0x0][0x44]
    \\LDC R14, c[0x0][0x48]
    \\LDC R15, c[0x0][0x4c]
    \\LDC R16, c[0x0][0x50]
    \\LDC R17, c[0x0][0x54]
    \\F2I.TRUNC.NTZ R6, R4
    \\F2I.TRUNC.NTZ R7, R5
    \\FADD R4, R4, R8
    \\FADD R5, R5, R9
    \\FMUL R18, R4, R4
    \\FFMA R18, R5, R5, R18
    \\FSETP.LT.AND P0, PT, R18, R15, PT
    \\MUFU.SQRT R19, R18
    \\FADD R19, R10, -R19
    \\FFMA R19, R19, R11, R17
    \\FADD.SAT R19, R19, RZ
    \\FADD R20, R19, R19
    \\FADD R20, R14, -R20
    \\FMUL R19, R19, R19
    \\FMUL R19, R19, R20
    \\LOP3.LUT R20, R6, R7, RZ, 0x3c, !PT
    \\LOP3.LUT R21, R20, 0x1, RZ, 0xc0, !PT
    \\LOP3.LUT R22, R20, 0x2, RZ, 0xc0, !PT
    \\LOP3.LUT R23, R7, 0x1, RZ, 0xc0, !PT
    \\LOP3.LUT R24, R7, 0x2, RZ, 0xc0, !PT
    \\I2FP.F32.S32 R21, R21
    \\I2FP.F32.S32 R22, R22
    \\I2FP.F32.S32 R23, R23
    \\I2FP.F32.S32 R24, R24
    \\FMUL R21, R21, 8
    \\FADD R21, R21, R22
    \\FMUL R23, R23, 4
    \\FADD R21, R21, R23
    \\FMUL R24, R24, 0.5
    \\FADD R21, R21, R24
    \\FFMA R21, R21, R12, R13
    \\
++ COLOR ++
    \\FFMA R3, R19, R11, R21
    \\FADD.SAT R3, R3, RZ
    \\SEL R3, R3, RZ, P0
    \\FFMA R0, R8, R3, R16
    \\FFMA R1, R9, R3, R16
    \\FFMA R2, R10, R3, R16
    \\FMNMX R0, R0, RZ, !PT
    \\FMNMX R1, R1, RZ, !PT
    \\FMNMX R2, R2, RZ, !PT
    \\EXIT
;

/// A rounded rectangle's soft shadow, as gfx.shadowRoundRect (gpu/draw.sig's
/// shadowAlpha): the color (straight, its alpha last) times gaussEdge of the
/// signed distance (FS_RRECT's), nothing deeper than three sigmas inside
/// but where Deep says. Abramowitz and Stegun's erf with its constants as
/// immediates; the color leaves times that alpha, less DROP, not below 0.
/// The varyings are the pixel's position. Predicates: P0 a corner row, P1
/// deeper than three sigmas, P2 the corner's run skipped, P3 and P4 the
/// distance stepped, P5 x >= 0, P6 drawn whole.
/// P1: -centre x, y, -k x, y; P2: -radius, -3 sigma, 1 / (sigma sqrt 2),
/// Deep's from_x; then its above, below, the alpha drawn whole, 3 sigma;
/// then 1 / its step (0: none), the step, its left, its right; then the
/// run's column as the distance takes it (its x less the centre's, less k,
/// and that held to 0 and squared), its run_from and run_end.
const FS_SHADOW = VARYINGS ++
    \\LDC R8, c[0x0][0x30]
    \\LDC R9, c[0x0][0x34]
    \\LDC R10, c[0x0][0x38]
    \\LDC R11, c[0x0][0x3c]
    \\LDC R12, c[0x0][0x40]
    \\LDC R13, c[0x0][0x44]
    \\LDC R14, c[0x0][0x48]
    \\LDC R15, c[0x0][0x50]
    \\LDC R16, c[0x0][0x54]
    \\FSETP.LT.AND P0, PT, R5, R15, PT
    \\FSETP.GT.OR P0, PT, R5, R16, P0
    \\FADD R17, R4, R8
    \\FADD R18, R5, R9
    \\FADD R17, |R17|, R10
    \\FADD R18, |R18|, R11
    \\FMNMX R19, R17, R18, !PT
    \\FMNMX R19, R19, RZ, PT
    \\FMNMX R20, R17, RZ, !PT
    \\FMNMX R21, R18, RZ, !PT
    \\FMUL R20, R20, R20
    \\FFMA R20, R21, R21, R20
    \\MUFU.SQRT R20, R20
    \\FADD R19, R19, R20
    \\FADD R19, R19, R12
    \\FSETP.LT.AND P1, PT, R19, R13, PT
    \\LDC R22, c[0x0][0x70]
    \\LDC R23, c[0x0][0x74]
    \\LDC R24, c[0x0][0x78]
    \\LDC R25, c[0x0][0x7c]
    \\FFMA R23, R21, R21, R23
    \\MUFU.SQRT R23, R23
    \\FMNMX R22, R18, R22, !PT
    \\FMNMX R22, R22, RZ, PT
    \\FADD R23, R23, R22
    \\FADD R23, R23, R12
    \\FSETP.LT.AND P2, PT, R23, R13, P0
    \\FSETP.GT.AND P2, PT, R4, R24, P2
    \\FSETP.LT.AND P2, PT, R4, R25, P2
    \\LDC R26, c[0x0][0x68]
    \\LDC R27, c[0x0][0x6c]
    \\LDC R28, c[0x0][0x5c]
    \\LDC R29, c[0x0][0x60]
    \\LDC R30, c[0x0][0x64]
    \\FSETP.LT.AND P3, PT, R4, R26, P0
    \\FSETP.GT.AND P4, PT, R4, R27, P0
    \\FADD R31, R19, R28
    \\FMUL R31, R31, R29
    \\FADD R31, R31, 0.5
    \\FRND.FLOOR R31, R31
    \\FFMA R31, R31, R30, R13
    \\FSEL R20, R31, R19, P3
    \\FSEL R20, R31, R20, P4
    \\FMUL R20, R20, R14
    \\FADD R21, |R20|, RZ
    \\FMUL R21, R21, 0.3275911
    \\FADD R21, R21, 1
    \\MUFU.RCP R21, R21
    \\FMUL R22, R21, 1.061405429
    \\FADD R22, R22, -1.453152027
    \\FMUL R22, R22, R21
    \\FADD R22, R22, 1.421413741
    \\FMUL R22, R22, R21
    \\FADD R22, R22, -0.284496736
    \\FMUL R22, R22, R21
    \\FADD R22, R22, 0.254829592
    \\FMUL R22, R22, R21
    \\FMUL R23, R20, R20
    \\FMUL R23, R23, -1.44269504
    \\MUFU.EX2 R23, R23
    \\FMUL R22, R22, R23
    \\FMUL R22, R22, 0.5
    \\FSETP.GE.AND P5, PT, R20, RZ, PT
    \\FADD R23, -R22, 1
    \\FSEL R22, R22, R23, P5
    \\FADD.SAT R22, R22, -0.0019607844
    \\LDC R24, c[0x0][0x4c]
    \\LDC R25, c[0x0][0x58]
    \\FSETP.GT.AND P6, PT, R4, R24, P0
    \\FSEL R25, R25, RZ, P6
    \\
++ COLOR ++
    \\FMUL R22, R22, R11
    \\FSEL R22, R25, R22, P1
    \\FSEL R3, RZ, R22, P2
    \\FFMA R0, R8, R3, -0.0019215686
    \\FFMA R1, R9, R3, -0.0019215686
    \\FFMA R2, R10, R3, -0.0019215686
    \\FMNMX R0, R0, RZ, !PT
    \\FMNMX R1, R1, RZ, !PT
    \\FMNMX R2, R2, RZ, !PT
    \\EXIT
;

/// A box blur along a row or a column, as gfx.boxBlur's one pass: the
/// mean of the 2n + 1 texels around the pixel (the edge's texel for those
/// past it), each channel rounded down as gfx's. Taps in pairs: a sample
/// halfway between two texels (the linear sampler) is their mean, worth
/// two; up to six pairs a side (n up to 12). The varyings are the texture
/// coordinates (the target's pixel is its texel). Alpha leaves 1.
/// P1: the direction x, y (one of them 1), 1 / (2n + 1), the rounding's
/// bias; then six (offset, weight) pairs (weight 0: no tap).
const FS_BOX = VARYINGS ++
    \\LDC R12, c[0x0][0x30]
    \\LDC R13, c[0x0][0x34]
    \\LDC R14, c[0x0][0x38]
    \\LDC R15, c[0x0][0x3c]
    \\MOV R16, R4
    \\MOV R17, R5
    \\LDC R6, c[0x0][0x80]
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\MOV R8, R0
    \\MOV R9, R1
    \\MOV R10, R2
    \\
++
    \\LDC R18, c[0x0][0x40]
    \\LDC R19, c[0x0][0x44]
    \\FFMA R4, R12, R18, R16
    \\FFMA R5, R13, R18, R17
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\FFMA R8, R0, R19, R8
    \\FFMA R9, R1, R19, R9
    \\FFMA R10, R2, R19, R10
    \\FADD R18, RZ, -R18
    \\FFMA R4, R12, R18, R16
    \\FFMA R5, R13, R18, R17
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\FFMA R8, R0, R19, R8
    \\FFMA R9, R1, R19, R9
    \\FFMA R10, R2, R19, R10
    \\LDC R18, c[0x0][0x48]
    \\LDC R19, c[0x0][0x4c]
    \\FFMA R4, R12, R18, R16
    \\FFMA R5, R13, R18, R17
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\FFMA R8, R0, R19, R8
    \\FFMA R9, R1, R19, R9
    \\FFMA R10, R2, R19, R10
    \\FADD R18, RZ, -R18
    \\FFMA R4, R12, R18, R16
    \\FFMA R5, R13, R18, R17
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\FFMA R8, R0, R19, R8
    \\FFMA R9, R1, R19, R9
    \\FFMA R10, R2, R19, R10
    \\LDC R18, c[0x0][0x50]
    \\LDC R19, c[0x0][0x54]
    \\FFMA R4, R12, R18, R16
    \\FFMA R5, R13, R18, R17
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\FFMA R8, R0, R19, R8
    \\FFMA R9, R1, R19, R9
    \\FFMA R10, R2, R19, R10
    \\FADD R18, RZ, -R18
    \\FFMA R4, R12, R18, R16
    \\FFMA R5, R13, R18, R17
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\FFMA R8, R0, R19, R8
    \\FFMA R9, R1, R19, R9
    \\FFMA R10, R2, R19, R10
    \\LDC R18, c[0x0][0x58]
    \\LDC R19, c[0x0][0x5c]
    \\FFMA R4, R12, R18, R16
    \\FFMA R5, R13, R18, R17
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\FFMA R8, R0, R19, R8
    \\FFMA R9, R1, R19, R9
    \\FFMA R10, R2, R19, R10
    \\FADD R18, RZ, -R18
    \\FFMA R4, R12, R18, R16
    \\FFMA R5, R13, R18, R17
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\FFMA R8, R0, R19, R8
    \\FFMA R9, R1, R19, R9
    \\FFMA R10, R2, R19, R10
    \\LDC R18, c[0x0][0x60]
    \\LDC R19, c[0x0][0x64]
    \\FFMA R4, R12, R18, R16
    \\FFMA R5, R13, R18, R17
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\FFMA R8, R0, R19, R8
    \\FFMA R9, R1, R19, R9
    \\FFMA R10, R2, R19, R10
    \\FADD R18, RZ, -R18
    \\FFMA R4, R12, R18, R16
    \\FFMA R5, R13, R18, R17
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\FFMA R8, R0, R19, R8
    \\FFMA R9, R1, R19, R9
    \\FFMA R10, R2, R19, R10
    \\LDC R18, c[0x0][0x68]
    \\LDC R19, c[0x0][0x6c]
    \\FFMA R4, R12, R18, R16
    \\FFMA R5, R13, R18, R17
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\FFMA R8, R0, R19, R8
    \\FFMA R9, R1, R19, R9
    \\FFMA R10, R2, R19, R10
    \\FADD R18, RZ, -R18
    \\FFMA R4, R12, R18, R16
    \\FFMA R5, R13, R18, R17
    \\TEX.B.DXY R2, R0, R4, R6, 2D
    \\FFMA R8, R0, R19, R8
    \\FFMA R9, R1, R19, R9
    \\FFMA R10, R2, R19, R10
    \\FFMA R0, R8, R14, R15
    \\FFMA R1, R9, R14, R15
    \\FFMA R2, R10, R14, R15
    \\MOV R3, 0x3f800000
    \\EXIT
;

/// Frosted glass over the target, as gfx's glassShapePx with no arrow: the
/// blurred backdrop (a half-size texture, its texel at half the pixel's
/// distance from (bx0, by0)), the tint (straight, top to bottom by the
/// row's place in the shape) over it, a white rim just inside the edge,
/// all that by the shape's coverage times the opacity, then the edge's
/// hairline over. With cov the coverage and ea the hairline's alpha it
/// leaves premultiplied for `over`: color cov (1 - ea) col + ea edge,
/// alpha 1 - (1 - cov)(1 - ea). Nothing (0) outside. The varyings are the
/// pixel's position.
/// The color: the tint at the top. P1: -centre x, y, -k x, y; -radius, the
/// shape's top, 1 / its height, the rim at the top; the rim's change to
/// the bottom, the tint's change (r, g, b); its alpha's, the edge (r, g,
/// b); the edge's alpha, the opacity, bx0, by0.
/// (the part before the backdrop's texel)
const GLASS_HEAD = VARYINGS ++
    \\MOV R24, R4
    \\MOV R25, R5
    \\LDC R12, c[0x0][0x30]
    \\LDC R13, c[0x0][0x34]
    \\LDC R14, c[0x0][0x38]
    \\LDC R15, c[0x0][0x3c]
    \\LDC R16, c[0x0][0x40]
    \\FADD R26, R24, R12
    \\FADD R27, R25, R13
    \\
++ distance(26, 27, 14, 15, 16, 20, 21, 22) ++
    \\LDC R12, c[0x0][0x44]
    \\LDC R13, c[0x0][0x48]
    \\FADD R21, R25, -R12
    \\FMUL R21, R21, R13
    \\FADD.SAT R21, R21, RZ
    \\
++ COLOR ++
    \\LDC R12, c[0x0][0x54]
    \\LDC R13, c[0x0][0x58]
    \\LDC R14, c[0x0][0x5c]
    \\LDC R15, c[0x0][0x60]
    \\FFMA R8, R12, R21, R8
    \\FFMA R9, R13, R21, R9
    \\FFMA R10, R14, R21, R10
    \\FFMA R11, R15, R21, R11
    \\LDC R12, c[0x0][0x4c]
    \\LDC R13, c[0x0][0x50]
    \\FFMA R22, R13, R21, R12
    \\LDC R12, c[0x0][0x78]
    \\LDC R13, c[0x0][0x7c]
    \\
;

/// (the part after the backdrop's sample)
const GLASS_TAIL =
    \\FADD R23, RZ, -R11
    \\FADD R23, R23, 1
    \\FMUL R0, R0, R23
    \\FFMA R0, R8, R11, R0
    \\FMUL R1, R1, R23
    \\FFMA R1, R9, R11, R1
    \\FMUL R2, R2, R23
    \\FFMA R2, R10, R11, R2
    \\FADD R12, R20, 0.8
    \\FADD R12, |R12|, RZ
    \\FMUL R12, R12, 1.25
    \\FADD.SAT R12, -R12, 1
    \\FMUL R12, R12, R22
    \\FADD R13, RZ, -R12
    \\FADD R13, R13, 1
    \\FFMA R0, R0, R13, R12
    \\FFMA R1, R1, R13, R12
    \\FFMA R2, R2, R13, R12
    \\LDC R14, c[0x0][0x74]
    \\FADD.SAT R15, -R20, 0.5
    \\FMUL R15, R15, R14
    \\FADD R16, |R20|, RZ
    \\FADD.SAT R16, -R16, 1
    \\FMUL R16, R16, R14
    \\LDC R17, c[0x0][0x70]
    \\FMUL R16, R16, R17
    \\FADD R17, RZ, -R16
    \\FADD R17, R17, 1
    \\FMUL R18, R15, R17
    \\LDC R8, c[0x0][0x64]
    \\LDC R9, c[0x0][0x68]
    \\LDC R10, c[0x0][0x6c]
    \\FMUL R8, R8, R16
    \\FMUL R9, R9, R16
    \\FMUL R10, R10, R16
    \\FFMA R0, R0, R18, R8
    \\FFMA R1, R1, R18, R9
    \\FFMA R2, R2, R18, R10
    \\FADD R19, RZ, -R15
    \\FADD R19, R19, 1
    \\FMUL R19, R19, R17
    \\FADD R3, RZ, -R19
    \\FADD R3, R3, 1
    \\EXIT
;
const FS_GLASS = GLASS_HEAD ++
    \\FADD R4, R24, -R12
    \\FMUL R4, R4, 0.5
    \\FADD R5, R25, -R13
    \\FMUL R5, R5, 0.5
    \\
++ SAMPLE ++ GLASS_TAIL;

/// Glass with no blur (gfx's glassShapePx when the blur is under 2): as
/// FS_GLASS, the backdrop read at full size, texel for pixel (the target
/// itself, its texel (0, 0) at (bx0, by0)), so the tint lies over what
/// is there, as gfx's.
const FS_GLASS_PLAIN = GLASS_HEAD ++
    \\FADD R4, R24, -R12
    \\FADD R5, R25, -R13
    \\
++ SAMPLE ++ GLASS_TAIL;

/// The programs: the two vertex programs, then a pixel program a kind.
const PROGRAMS = 2 + KINDS;
const SOURCES = [PROGRAMS][]const u8{ VS_FLAT, VS_VARY, FS_SOLID, FS_IMAGE, FS_MASK, FS_RRECT, FS_RING, FS_IMAGE_RR, FS_MASK_GRAD, FS_GLOW, FS_SHADOW, FS_BOX, FS_GLASS, FS_GLASS_PLAIN };

/// What sm_75 has in place of the sm_120 forms the texts use (NAK's forms
/// for Turing): I2F (I2FP is sm_89's), SEL (every FSEL here picks between
/// registers, so the bits are the same), TEX with the automatic derivative
/// mode (.DXY is sm_100's; the textures have one level).
const TURING_SWAPS = [_][2][]const u8{
    .{ "I2FP.F32.S32 ", "I2F " },
    .{ "FSEL ", "SEL " },
    .{ "TEX.B.DXY ", "TEX.B " },
};

/// A program's text for sm_75.
fn turingText(comptime src: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(200_000);
        var out: []const u8 = "";
        var i: usize = 0;
        while (i < src.len) {
            // the nearest swap ahead, and what comes before it as it is
            var at: usize = src.len;
            var which: usize = 0;
            for (TURING_SWAPS, 0..) |s, k| {
                if (std.mem.indexOfPos(u8, src, i, s[0])) |j| {
                    if (j < at) {
                        at = j;
                        which = k;
                    }
                }
            }
            out = out ++ src[i..at];
            if (at == src.len) break;
            out = out ++ TURING_SWAPS[which][1];
            i = at + TURING_SWAPS[which][0].len;
        }
        return out;
    }
}

const SOURCES75 = blk: {
    var s: [PROGRAMS][]const u8 = undefined;
    for (SOURCES, 0..) |src, i| s[i] = turingText(src);
    break :blk s;
};

/// Shader model `sm`'s texts of the programs.
fn sourcesFor(sm: Sm) *const [PROGRAMS][]const u8 {
    return if (sm == .sm_75) &SOURCES75 else &SOURCES;
}

/// Whether a kind's programs carry varyings (all but a solid rectangle's).
fn varies(k: Kind) bool {
    return k != .solid;
}

/// A program's bytes in the code buffer: its header, then its code (a
/// multiple of the 128 bytes a header's address is aligned to).
const SLOT = 2048;
const CODE_BYTES = PROGRAMS * SLOT;
/// The registers a stage is given at least (NAK's floor).
const MIN_REGISTERS = 18;

/// The header in front of program `i`.
fn headerOf(i: usize) [sph.WORDS]u32 {
    if (i == 0) return sph.vertex(.{ .vertex_id = true });
    if (i == 1) {
        var v = sph.Vertex{ .vertex_id = true };
        v.out_generic[0] = 0x3;
        return sph.vertex(v);
    }
    var p = sph.Pixel{};
    if (varies(@enumFromInt(i - 2))) p.in_generic[0] = .{ .perspective, .perspective, .unused, .unused };
    return sph.pixel(p);
}

/// A program as the engine is told of it.
const Prog = struct {
    /// Its header's address.
    va: u64 = 0,
    registers: u32 = 0,
    /// Its header and code, in 256-byte blocks (the prefetch).
    blocks: u32 = 0,
};

// ── The pools ───────────────────────────────────────────────────────────────

/// The state buffer: a page of zeros (what a vertex stream that is off
/// reads), the two samplers, then the texture headers (the first one the
/// null texture, zeros).
const ZERO_AT = 0;
const SAMPLERS_AT = 4096;
const HEADERS_AT = 8192;
const ENTRY = 32;

/// A sampler's words: unnormalized coordinates, clamped to the edge, one
/// level (NVK's words for the same, with its two legacy bits).
pub fn samplerWords(f: Filter) [8]u32 {
    return .{ 0x0002_6092, if (f == .linear) 0x0200_02a2 else 0x0200_0291, 0, 0, 0, 0, 0, 0 };
}

/// Whether the texture unit reads `t` as it is meant: its address and its
/// rows multiples of 32 bytes, the rows under 4 MiB.
pub fn textureFits(t: Texture) bool {
    return t.va % 32 == 0 and t.pitch % 32 == 0 and t.pitch < (1 << 22) and t.width != 0 and t.height != 0 and t.width <= 0x20000 and t.height <= 0x20000;
}

/// Whether the engine draws to `t`: its address and its rows multiples of
/// 128 bytes (NVK: the hardware "gets grumpy" otherwise).
pub fn targetFits(t: Target) bool {
    return t.va % 128 == 0 and t.pitch % 128 == 0 and t.width != 0 and t.height != 0 and t.width <= 0xffff and t.height <= 0xffff and t.pitch >= t.width * @as(u32, if (t.format == .r8) 1 else 4);
}

/// A texture's header (TEXHEAD_V2_PITCH: rows of bytes, one level, two
/// dimensions, no mipmap), as NIL fills it.
pub fn headerWords(t: Texture) [8]u32 {
    // (the channels' sources, the data type, the components, the layout)
    var kind: u32 = switch (t.format) {
        .bgra8 => 0x2008_0a9c,
        .rgba8 => 0x2008_0b1a,
        .r8 => 0x201d_0e02,
    };
    // (alpha reads as one: its source ONE_FLOAT)
    if (t.no_alpha and t.format != .r8) kind |= 7 << 9;
    return .{
        @truncate(t.va & 0xffff_ffe0),
        @truncate((t.va >> 32) & 0x1ff_ffff),
        (t.pitch >> 5) | 0x000e_0000,
        kind,
        (t.width - 1) | 0x11c2_0000,
        t.height - 1,
        0x0300_0000,
        0,
    };
}

/// Whether Turing's texture unit reads `t` as it is meant (TEXHEAD_PITCH's
/// fields: the rows' bytes in 16 bits from bit 5, under 2 MiB; the width
/// and height in 16 bits each).
pub fn textureFitsFor(sm: Sm, t: Texture) bool {
    if (sm != .sm_75) return textureFits(t);
    return textureFits(t) and t.pitch < (1 << 21) and t.width <= 0x1_0000 and t.height <= 0x1_0000;
}

/// A texture's header for shader model `sm`'s chips: Blackwell's
/// (headerWords: TEXHEAD_V2_PITCH), or Turing's: Maxwell's TEXHEAD_PITCH
/// (clb097tex.h), as NIL fills it below Hopper (nvb097_fill_image_view_desc
/// for rows of bytes): the components and each channel's type (UNORM) and
/// source in word 0, the address's bits 31..5 in place in word 1, its bits
/// 47..32 and HEADER_VERSION PITCH (2 in bits 21..23) in word 2, the rows'
/// bytes over 32 and the LOD qualities high in word 3, the width less one,
/// TWO_D_NO_MIPMAP (7 in 23..26) and the sampler's border colour (7 in
/// 29..31) in word 4, the height less one and normalized coordinates (the
/// sampler forces them off) in word 5, the anisotropic spreads in word 6.
pub fn headerWordsFor(sm: Sm, t: Texture) [8]u32 {
    if (sm != .sm_75) return headerWords(t);
    // (the channels' sources: R 2, G 3, B 4, A 5, ONE_FLOAT 7; x from bit
    // 19, y 22, z 25, w 28)
    const src: [4]u32 = switch (t.format) {
        .bgra8 => .{ 4, 3, 2, 5 },
        .rgba8 => .{ 2, 3, 4, 5 },
        .r8 => .{ 2, 0, 0, 7 },
    };
    const components: u32 = if (t.format == .r8) 0x1d else 0x08;
    // (R, G, B and A UNORM: 2 in each type's three bits from bit 7)
    const unorm: u32 = (2 << 7) | (2 << 10) | (2 << 13) | (2 << 16);
    const w_src: u32 = if (t.no_alpha and t.format != .r8) 7 else src[3];
    return .{
        components | unorm | (src[0] << 19) | (src[1] << 22) | (src[2] << 25) | (w_src << 28),
        @truncate(t.va & 0xffff_ffe0),
        @as(u32, @truncate((t.va >> 32) & 0xffff)) | (2 << 21),
        (t.pitch >> 5) | 0x0007_0000,
        (t.width - 1) | 0xe380_0000,
        (t.height - 1) | 0x8000_0000,
        0x0300_0000,
        0,
    };
}

/// The word a texture instruction is handed: the header's index, and the
/// sampler's above it.
pub fn handleOf(header: u32, sampler: u32) u32 {
    return (header & 0xf_ffff) | (sampler << 20);
}

// ── The stream ──────────────────────────────────────────────────────────────

const Push = push.Push;

fn one(p: *Push, m: u32, v: u32) void {
    p.immediate(SUBCH, m, v);
}

fn many(p: *Push, m: u32, data: []const u32) void {
    p.method(SUBCH, m, data);
}

fn bits(x: f32) u32 {
    return @bitCast(x);
}

/// The engine's state for these passes: what NVK sends when it starts a
/// queue and before its first draw, for one color target, no depth, one
/// sample, no vertex buffers. `zero_va` is a page of zeros, `samplers_va`
/// and `headers_va` the pools (`headers` entries). Blackwell's (setupFor).
pub fn setup(p: *Push, zero_va: u64, samplers_va: u64, headers_va: u64, headers: u32) void {
    setupFor(p, .sm_120, zero_va, samplers_va, headers_va, headers);
}

/// The same for shader model `sm`'s chips: on Turing, TURING_A and what NVK
/// sends for it (no texture header version, no pixel rate shading table,
/// the shader cache control off).
pub fn setupFor(p: *Push, sm: Sm, zero_va: u64, samplers_va: u64, headers_va: u64, headers: u32) void {
    const turing = sm == .sm_75;
    p.setObject(SUBCH, classFor(sm));
    one(p, SET_RENDER_ENABLE_C, 1);
    many(p, SET_CT_SELECT, &.{0x0fac_6881}); // one target, each slot its own
    one(p, SET_BLEND_SEPARATE_FOR_ALPHA, 1);
    one(p, SET_SINGLE_CT_WRITE_CONTROL, 1);
    one(p, SET_SINGLE_ROP_CONTROL, 0);
    one(p, SET_SHADE_MODE, 0x1d01);
    // (NVK: on from Ada)
    one(p, SET_SHADER_CACHE_CONTROL, @intFromBool(!turing));
    many(p, CHECK_SPH_VERSION, &.{0x0003_0003});
    many(p, CHECK_AAM_VERSION, &.{0x0002_0002});
    one(p, SET_ATTRIBUTE_DEFAULT, 0xe);
    one(p, SET_DA_OUTPUT, 0x1000); // the vertex's index counts from the draw's first
    one(p, SET_BLEND_STATE_PER_TARGET, 1);
    one(p, SET_ALPHA_TEST, 0);
    one(p, SET_COLOR_CLAMP, 1);
    one(p, SET_FILL_VIA_TRIANGLE, 0);
    one(p, SET_POLY_SMOOTH, 0);
    one(p, SET_VIEWPORT_PIXEL, 0); // centres at halves
    one(p, SET_ANTI_ALIAS_ENABLE, 1);
    one(p, SET_WINDOW_ORIGIN, 0); // the top left
    many(p, SET_WINDOW_OFFSET_X, &.{ 0, 0 });
    one(p, SET_WINDOW_CLIP_ENABLE, 0);
    one(p, SET_CLIP_ID_TEST, 0);
    one(p, SET_VIEWPORT_SCALE_OFFSET, 1);
    one(p, SET_VIEWPORT_CLIP_CONTROL, 0x181d);
    for (1..16) |i| one(p, SET_SCISSOR_ENABLE + 16 * @as(u32, @intCast(i)), 0);
    one(p, SET_CT_MRT_ENABLE, 1);
    many(p, SET_SHADER_LOCAL_MEMORY_WINDOW, &.{0xff00_0000});
    // No constant buffer bound to any stage.
    for (0..5) |g| for (0..16) |slot| one(p, BIND_GROUP_CONSTANT_BUFFER + 32 * @as(u32, @intCast(g)), @as(u32, @intCast(slot)) << 4);
    one(p, SET_RT_LAYER, 0);
    one(p, SET_EDGE_FLAG, 1);
    one(p, SET_SAMPLER_BINDING, 0); // a sampler's index its own
    one(p, SET_PRIMITIVE_TOPOLOGY_CONTROL, 1); // the topology its own state
    many(p, SET_VERTEX_STREAM_SUBSTITUTE_A, &.{ @truncate(zero_va >> 32), @truncate(zero_va) });
    // No vertex stream, every attribute off.
    for (0..16) |j| one(p, SET_VERTEX_STREAM_A_FORMAT + 16 * @as(u32, @intCast(j)), 0);
    for (0..16) |j| one(p, SET_VERTEX_STREAM_B_FORMAT + 16 * @as(u32, @intCast(j)), 0);
    many(p, SET_VERTEX_ATTRIBUTE_A, &(.{ATTRIBUTE_INACTIVE} ** 32));
    // (TEXHEAD_V2: Hopper's on; Turing's headers are Maxwell's)
    if (!turing) one(p, SET_TEXTURE_HEADER_VERSION, 1);
    many(p, SET_GLOBAL_BASE_VERTEX_INDEX, &.{ 0, 0 }); // and the base instance
    one(p, SET_VERTEX_ID_BASE, 0);
    // The pools, and what the engine caches of them and of the records.
    many(p, SET_TEX_HEADER_POOL_A, &.{ @truncate(headers_va >> 32), @truncate(headers_va), headers - 1 });
    many(p, SET_TEX_SAMPLER_POOL_A, &.{ @truncate(samplers_va >> 32), @truncate(samplers_va), 1 });
    many(p, INVALIDATE_SAMPLER_CACHE_NO_WFI, &.{ 0, 0 }); // and the headers'
    one(p, INVALIDATE_TEXTURE_DATA_CACHE_NO_WFI, 0);
    one(p, INVALIDATE_SHADER_CACHES_NO_WFI, 0x1000); // the constants
    // What NVK sends before a draw: the input assembly, the rasterizer,
    // one sample, no depth, no stencil.
    one(p, SET_PRIMITIVE_TOPOLOGY, TOPOLOGY_TRIANGLE_STRIP);
    one(p, SET_DA_PRIMITIVE_RESTART, 0);
    one(p, SET_PATCH, 1);
    one(p, SET_VIEWPORT_Z_CLIP, 1);
    one(p, SET_RASTER_ENABLE, 1);
    many(p, SET_FRONT_POLYGON_MODE, &.{ 0x1b02, 0x1b02 });
    one(p, OGL_SET_CULL, 0);
    one(p, OGL_SET_FRONT_FACE, 0x900);
    one(p, SET_PROVOKING_VERTEX, 0);
    many(p, SET_POLY_OFFSET_POINT, &.{ 0, 0, 0 });
    one(p, SET_RASTER_INPUT, 0);
    one(p, SET_CONSERVATIVE_RASTER, 0);
    one(p, SET_ANTI_ALIAS_ALPHA_CONTROL, 0);
    many(p, SET_ANTI_ALIAS_SAMPLE_POSITIONS, &(.{0x8888_8888} ** 4));
    many(p, SET_SAMPLE_MASK_X0_Y0, &(.{0xffff} ** 4));
    one(p, SET_DEPTH_TEST, 0);
    one(p, SET_DEPTH_WRITE, 0);
    one(p, SET_DEPTH_BOUNDS_TEST, 0);
    one(p, SET_STENCIL_TEST, 0);
    one(p, SET_DEPTH_FUNC, 0x207);
    one(p, SET_LOGIC_OP, 0);
    many(p, SET_BLEND_CONST_RED, &.{ 0, 0, 0, 0 });
    many(p, SET_CT_WRITE, &.{0x1111});
    // Premultiplied source over, for when the blend is on.
    many(p, SET_BLEND_PER_TARGET_SEPARATE_FOR_ALPHA, &.{ 1, BLEND_FUNC_ADD, BLEND_ONE, BLEND_ONE_MINUS_SRC_ALPHA, BLEND_FUNC_ADD, BLEND_ONE, BLEND_ONE_MINUS_SRC_ALPHA });
    // The stages: no tessellation, no geometry; what NVK sends with a
    // vertex and a pixel program.
    for ([_]u32{ 2, 3, 4 }) |j| one(p, SET_PIPELINE_SHADER + 64 * j, j << 4);
    one(p, SET_MESH_CONTROL, 0);
    // (Ampere B's on)
    if (!turing) one(p, SET_VARIABLE_PIXEL_RATE_SHADING_TABLE_SELECT, 2);
    one(p, SET_USER_CLIP_ENABLE, 0);
    one(p, SET_USER_CLIP_OP, 0);
    many(p, SET_SUBTILING_PERF_KNOB_A, &.{ 0x2016_4010, 0x20 });
    one(p, SET_API_MANDATED_EARLY_Z, 0);
    one(p, SET_POST_Z_PS_IMASK, 0);
    one(p, SET_ZCULL_BOUNDS, 0);
    many(p, SET_DRAW_CONTROL_A, &.{ DRAW_CONTROL, 1 }); // and one instance
}

/// The pass's target, its viewport and its scissor (the whole of it).
pub fn target(p: *Push, t: Target) void {
    many(p, SET_SURFACE_CLIP_HORIZONTAL, &.{ t.width << 16, t.height << 16 });
    // (rows of bytes: the width is the pitch, one layer)
    many(p, SET_COLOR_TARGET_A, &.{ @truncate(t.va >> 32), @truncate(t.va), t.pitch, t.height, targetFormat(t.format), TARGET_MEMORY_PITCH, 1, 0, 0 });
    one(p, SET_COLOR_COMPRESSION, 0);
    for (1..8) |i| {
        const n: u32 = @intCast(i);
        many(p, SET_COLOR_TARGET_A + 64 * n, &.{ 0, 0, 64, 0, 0, 0, 1, 0, 0 });
        one(p, SET_COLOR_COMPRESSION + 4 * n, 1);
    }
    one(p, SET_ZT_SELECT, 0);
    one(p, SET_ACTIVE_ZCULL_REGION, 0x3f);
    many(p, SET_SHADING_RATE_INDEX_SURFACE, &(.{0} ** 8));
    one(p, SET_ANTI_ALIAS, 0);
    one(p, SET_HYBRID_ANTI_ALIAS_CONTROL, 1);
    const hw: f32 = @as(f32, @floatFromInt(t.width)) / 2;
    const hh: f32 = @as(f32, @floatFromInt(t.height)) / 2;
    // Clip x and y in [-1, 1] to the target's pixels, y downwards.
    many(p, SET_VIEWPORT_SCALE_X, &.{ bits(hw), bits(hh), bits(1), bits(hw), bits(hh), bits(0) });
    many(p, SET_VIEWPORT_COORDINATE_SWIZZLE, &.{0x6420});
    many(p, SET_VIEWPORT_CLIP_HORIZONTAL, &.{ t.width << 16, t.height << 16, bits(0), bits(1) });
    setScissor(p, 0, 0, t.width, t.height);
}

/// Draw only inside [x0, x1) x [y0, y1) from here on.
pub fn setScissor(p: *Push, x0: u32, y0: u32, x1: u32, y1: u32) void {
    many(p, SET_SCISSOR_ENABLE, &.{ 1, (x0 & 0xffff) | ((x1 & 0xffff) << 16), (y0 & 0xffff) | ((y1 & 0xffff) << 16) });
}

pub fn setBlend(p: *Push, b: Blend) void {
    one(p, SET_BLEND, @intFromBool(b == .over));
}

/// A stage's program: its type, its header's address and how much to
/// prefetch, its registers and the group its constant buffers bind to.
fn stage(p: *Push, sm: Sm, j: u32, group: u32, g: Prog) void {
    one(p, SET_PIPELINE_SHADER + 64 * j, 1 | (j << 4));
    programAddress(p, sm, j, g.va, g.blocks);
    many(p, SET_PIPELINE_REGISTER_COUNT + 64 * j, &.{ g.registers, group });
}

/// Stage j's program's header address, and on Blackwell the 256-byte
/// blocks to prefetch (SET_PIPELINE_PROGRAM_PREFETCH, Ampere B's on: NVK;
/// on Turing the word after the address is reserved).
pub fn programAddress(p: *Push, sm: Sm, j: u32, va: u64, blocks: u32) void {
    if (sm == .sm_75)
        many(p, SET_PIPELINE_PROGRAM_ADDRESS_A + 64 * j, &.{ @truncate(va >> 32), @truncate(va) })
    else
        many(p, SET_PIPELINE_PROGRAM_ADDRESS_A + 64 * j, &.{ @truncate(va >> 32), @truncate(va), blocks });
}

/// The record at `va` as both stages' constant buffer 0, and its
/// rectangle drawn: a strip of four vertices from vertex 0.
pub fn rect(p: *Push, va: u64) void {
    many(p, SET_CONSTANT_BUFFER_SELECTOR_A, &.{ RECORD, @truncate(va >> 32), @truncate(va) });
    one(p, BIND_GROUP_CONSTANT_BUFFER + 32 * GROUP_VERTEX, 1);
    one(p, BIND_GROUP_CONSTANT_BUFFER + 32 * GROUP_PIXEL, 1);
    many(p, DRAW_VERTEX_ARRAY_BEGIN_END_A, &.{ 0, 4 });
}

// ── The renderer ────────────────────────────────────────────────────────────

pub const Options = struct {
    /// The pushbuffer's bytes: a few hundred dwords a pass, nine a
    /// rectangle and a few more where the kind, the blend or the scissor
    /// changes.
    stream_bytes: usize = 256 * 1024,
    /// The rectangles a pass may hold (192 bytes each).
    rects: u32 = 4096,
    /// The textures a pass may sample.
    textures: u32 = 255,
    /// The chip's shader model: sm_75 draws with TURING_A, Turing's
    /// headers and programs assembled for sm_75.
    sm: Sm = .sm_120,
};

pub const Stats = struct {
    rects: u32 = 0,
    /// Changes of program, and of texture.
    programs: u32 = 0,
    bindings: u32 = 0,
    stream_dwords: u32 = 0,
    /// Targets the pass went on into (retarget).
    targets: u32 = 0,
};

pub const Renderer = struct {
    dev: Device,
    code: Buffer,
    state: Buffer,
    records: Buffer,
    pb: Buffer,
    p: Push,
    progs: [PROGRAMS]Prog,
    in_pass: bool,
    t: Target,
    kind: ?Kind,
    blend: ?Blend,
    tex: ?Texture,
    handle: u32,
    /// Texture headers written this pass (the null one counted), and the
    /// pool's size.
    headers: u32,
    max_headers: u32,
    max_rects: u32,
    state_full: bool,
    records_full: bool,
    /// A target or a texture the engine would misread: the pass is refused.
    bad: bool,
    stats: Stats,
    sm: Sm,

    /// Assemble the programs and take the buffers. `work` is the
    /// assembler's scratch.
    pub fn init(r: *Renderer, dev: Device, work: *sm120_asm.Work, opts: Options) Error!void {
        r.dev = dev;
        r.sm = opts.sm;
        r.in_pass = false;
        r.stats = .{};
        r.max_headers = 1 + opts.textures;
        r.max_rects = opts.rects;
        r.code = try dev.alloc(CODE_BYTES);
        errdefer dev.free(r.code);
        r.state = try dev.alloc(HEADERS_AT + @as(usize, r.max_headers) * ENTRY);
        errdefer dev.free(r.state);
        r.records = try dev.alloc(@as(usize, opts.rects) * RECORD);
        errdefer dev.free(r.records);
        r.pb = try dev.alloc(opts.stream_bytes);
        errdefer dev.free(r.pb);
        @memset(r.code.cpu, 0);
        for (sourcesFor(r.sm), 0..) |src, i| {
            var words: [(SLOT - sph.BYTES) / 8]u64 = undefined;
            const k = try sm120_asm.assembleFor(r.sm, src, &words, work);
            if (k.code.len > words.len) return error.BadKernel;
            const slot = r.code.cpu[i * SLOT ..][0..SLOT];
            const head = headerOf(i);
            for (head, 0..) |w, n| std.mem.writeInt(u32, slot[n * 4 ..][0..4], w, .little);
            for (k.code, 0..) |w, n| std.mem.writeInt(u64, slot[sph.CODE_AT + n * 8 ..][0..8], w, .little);
            const bytes = sph.BYTES + k.code.len * 8;
            r.progs[i] = .{
                .va = r.code.va + i * SLOT,
                .registers = @max(k.registers, MIN_REGISTERS),
                .blocks = @intCast(@min((bytes + 255) / 256, 127)),
            };
        }
        dev.toDevice(r.code, 0, CODE_BYTES);
        @memset(r.state.cpu[0..HEADERS_AT], 0);
        for ([_]Filter{ .nearest, .linear }, 0..) |f, i| {
            for (samplerWords(f), 0..) |w, n| std.mem.writeInt(u32, r.state.cpu[SAMPLERS_AT + i * ENTRY + n * 4 ..][0..4], w, .little);
        }
        dev.toDevice(r.state, 0, HEADERS_AT);
    }

    pub fn deinit(r: *Renderer) void {
        r.dev.free(r.pb);
        r.dev.free(r.records);
        r.dev.free(r.state);
        r.dev.free(r.code);
    }

    /// Start a pass on `t`: its pixels as they are, the scissor the whole
    /// target.
    pub fn begin(r: *Renderer, t: Target) void {
        r.p = .{ .buf = r.pb.words() };
        r.in_pass = true;
        r.t = t;
        r.kind = null;
        r.blend = null;
        r.tex = null;
        r.handle = 0;
        r.headers = 1;
        @memset(r.state.cpu[HEADERS_AT..][0..ENTRY], 0);
        r.state_full = false;
        r.records_full = false;
        r.bad = !targetFits(t);
        r.stats = .{};
        setupFor(&r.p, r.sm, r.state.va + ZERO_AT, r.state.va + SAMPLERS_AT, r.state.va + HEADERS_AT, r.max_headers);
        target(&r.p, t);
    }

    /// Draw only inside [x0, x1) x [y0, y1) from here on.
    pub fn scissor(r: *Renderer, x0: u32, y0: u32, x1: u32, y1: u32) void {
        if (!r.in_pass) return;
        setScissor(&r.p, @min(x0, r.t.width), @min(y0, r.t.height), @min(x1, r.t.width), @min(y1, r.t.height));
    }

    fn use(r: *Renderer, kind: Kind, b: Blend) void {
        if (r.kind == null or r.kind.? != kind) {
            // (a vertex program that stores what this pixel program reads)
            stage(&r.p, r.sm, STAGE_VERTEX, GROUP_VERTEX, r.progs[@intFromBool(varies(kind))]);
            stage(&r.p, r.sm, STAGE_PIXEL, GROUP_PIXEL, r.progs[2 + @as(usize, @intFromEnum(kind))]);
            r.kind = kind;
            r.stats.programs += 1;
        }
        if (r.blend == null or r.blend.? != b) {
            setBlend(&r.p, b);
            r.blend = b;
        }
    }

    /// The handle `t` is sampled through: its header in the pool (written
    /// once a run of rectangles), and its filter's sampler.
    fn bind(r: *Renderer, t: Texture) u32 {
        if (r.tex) |cur| if (std.meta.eql(cur, t)) return r.handle;
        if (!textureFitsFor(r.sm, t)) {
            r.bad = true;
            return 0;
        }
        if (r.headers >= r.max_headers) {
            r.state_full = true;
            return 0;
        }
        const at = HEADERS_AT + @as(usize, r.headers) * ENTRY;
        for (headerWordsFor(r.sm, t), 0..) |w, n| std.mem.writeInt(u32, r.state.cpu[at + n * 4 ..][0..4], w, .little);
        r.handle = handleOf(r.headers, @intFromEnum(t.filter));
        r.headers += 1;
        r.tex = t;
        r.stats.bindings += 1;
        return r.handle;
    }

    /// A rectangle's record written and its draw sent: the corners, the
    /// varyings at them, the color, the kind's own numbers, the handle.
    fn emit(r: *Renderer, rc: Rect, vary: [4]f32, color: Color, params: []const f32, handle: u32) void {
        if (r.stats.rects >= r.max_rects) {
            r.records_full = true;
            return;
        }
        const at = @as(usize, r.stats.rects) * RECORD;
        const rec = r.records.cpu[at..][0..RECORD];
        @memset(rec, 0);
        const sx = 2 / @as(f32, @floatFromInt(r.t.width));
        const sy = 2 / @as(f32, @floatFromInt(r.t.height));
        const corners = [4]f32{ rc[0] * sx - 1, rc[1] * sy - 1, rc[2] * sx - 1, rc[3] * sy - 1 };
        for (corners, 0..) |v, n| std.mem.writeInt(u32, rec[AT_CORNERS + n * 4 ..][0..4], bits(v), .little);
        for (vary, 0..) |v, n| std.mem.writeInt(u32, rec[AT_VARYINGS + n * 4 ..][0..4], bits(v), .little);
        for (color, 0..) |v, n| std.mem.writeInt(u32, rec[AT_COLOR + n * 4 ..][0..4], bits(v), .little);
        for (params[0..@min(params.len, PARAMS)], 0..) |v, n| std.mem.writeInt(u32, rec[AT_P1 + n * 4 ..][0..4], bits(v), .little);
        std.mem.writeInt(u32, rec[AT_HANDLE..][0..4], handle, .little);
        rect(&r.p, r.records.va + at);
        r.stats.rects += 1;
    }

    fn drawn(r: *const Renderer, rc: Rect) bool {
        return r.in_pass and rc[2] > rc[0] and rc[3] > rc[1];
    }

    /// A rectangle of one color.
    pub fn fill(r: *Renderer, rc: Rect, color: Color, b: Blend) void {
        if (!r.drawn(rc)) return;
        r.use(.solid, b);
        r.emit(rc, .{ 0, 0, 0, 0 }, color, &.{}, 0);
    }

    /// `t`'s texels from (uv[0], uv[1]) to (uv[2], uv[3]) across the
    /// rectangle, each times `tint`.
    pub fn image(r: *Renderer, rc: Rect, t: Texture, uv: [4]f32, tint: Color, b: Blend) void {
        if (!r.drawn(rc)) return;
        r.use(.image, b);
        r.emit(rc, uv, tint, &.{}, r.bind(t));
    }

    /// `color` times the coverage in `t` (an r8 texture), as text is drawn.
    pub fn mask(r: *Renderer, rc: Rect, t: Texture, uv: [4]f32, color: Color, b: Blend) void {
        if (!r.drawn(rc)) return;
        r.use(.mask, b);
        r.emit(rc, uv, color, &.{}, r.bind(t));
    }

    /// `color` times the coverage of the rounded rectangle `s`, over the
    /// pixels of `rc` (s's bounds, or less).
    pub fn rrect(r: *Renderer, rc: Rect, s: Shape, color: Color, b: Blend) void {
        if (!r.drawn(rc)) return;
        r.use(.rrect, b);
        r.emit(rc, rc, color, &.{ -s.cx, -s.cy, -s.kx, -s.ky, -s.rad }, 0);
    }

    /// `color` times the coverage of `outer` less that of `inner` (the
    /// same centre; null: nothing taken out): a stroke.
    pub fn ring(r: *Renderer, rc: Rect, outer: Shape, inner: ?Shape, color: Color, b: Blend) void {
        if (!r.drawn(rc)) return;
        r.use(.ring, b);
        // (no inner shape: one no pixel is inside)
        const in = inner orelse Shape{ .cx = outer.cx, .cy = outer.cy, .kx = -1e9, .ky = -1e9, .rad = 0 };
        r.emit(rc, rc, color, &.{ -outer.cx, -outer.cy, -outer.kx, -outer.ky, -outer.rad, -in.rad, -in.kx, -in.ky }, 0);
    }

    /// image, times the coverage of the rounded rectangle `s` (in window
    /// pixels, as `rc`).
    pub fn imageRR(r: *Renderer, rc: Rect, t: Texture, uv: [4]f32, tint: Color, s: Shape, b: Blend) void {
        if (!r.drawn(rc)) return;
        if (!(uv[2] != uv[0] and uv[3] != uv[1])) return;
        r.use(.image_rr, b);
        // the pixel's position from the texture coordinates, less the centre
        const sx = (rc[2] - rc[0]) / (uv[2] - uv[0]);
        const sy = (rc[3] - rc[1]) / (uv[3] - uv[1]);
        r.emit(rc, uv, tint, &.{ sx, sy, rc[0] - uv[0] * sx - s.cx, rc[1] - uv[1] * sy - s.cy, -s.kx, -s.ky, -s.rad }, r.bind(t));
    }

    /// `g`'s color at each pixel times the coverage in `t` (an r8
    /// texture, a texel a pixel) times `opacity`: a path filled with a
    /// gradient.
    pub fn maskGradient(r: *Renderer, rc: Rect, t: Texture, uv: [4]f32, g: Gradient, opacity: f32, b: Blend) void {
        if (!r.drawn(rc)) return;
        r.use(.mask_grad, b);
        // the lines in texture coordinates: a pixel's position is its
        // coordinate plus where the mask lies
        const ox = rc[0] - uv[0];
        const oy = rc[1] - uv[1];
        const params = [20]f32{
            g.q2[0],         g.q2[1],              g.q2[2] + g.q2[0] * ox + g.q2[1] * oy, g.around,
            1 / g.mid,       -g.mid / (1 - g.mid), 1 / (1 - g.mid),                       opacity,
            g.a[0],          g.a[1],               g.a[2],                                g.a[3],
            g.b[0] - g.a[0], g.b[1] - g.a[1],      g.b[2] - g.a[2],                       g.b[3] - g.a[3],
            g.c[0] - g.b[0], g.c[1] - g.b[1],      g.c[2] - g.b[2],                       g.c[3] - g.b[3],
        };
        r.emit(rc, uv, .{ g.q1[0], g.q1[1], g.q1[2] + g.q1[0] * ox + g.q1[1] * oy, g.along }, &params, r.bind(t));
    }

    /// A soft disc at (cx, cy): `color` (straight, its alpha last) whole
    /// inside `inner`, falling smoothly to nothing at `outer`, dithered.
    pub fn glow(r: *Renderer, rc: Rect, cx: f32, cy: f32, inner: f32, outer: f32, color: Color, b: Blend) void {
        if (!r.drawn(rc) or !(outer > 0)) return;
        r.use(.glow, b);
        const span = @max(outer - inner, 1e-6);
        const params = [10]f32{
            -cx,                  -cy,                                            inner, 1 / span,
            9.0 / (16.0 * 255.0), (0.5 / 16.0 - 0.5) * 9.0 / 255.0 - 0.5 / 255.0, 3,     outer * outer,
            -DROP,                1,
        };
        r.emit(rc, rc, color, &params, 0);
    }

    /// The pass goes on into another target: the engine idle first and its
    /// texture cache emptied, so what was drawn before is read right as a
    /// texture after (a backdrop downsampled, then blurred, then
    /// composited, in one submission).
    pub fn retarget(r: *Renderer, t: Target) void {
        if (!r.in_pass) return;
        one(&r.p, WAIT_FOR_IDLE, 0);
        one(&r.p, INVALIDATE_TEXTURE_DATA_CACHE_NO_WFI, 0);
        if (!targetFits(t)) r.bad = true;
        r.t = t;
        target(&r.p, t);
        r.stats.targets += 1;
    }

    /// The most a box blur's radius may be (six pairs of taps a side).
    pub const BOX_MAX_RADIUS = 12;

    /// One box blur pass of radius `n` along a row (`horizontal`) or a
    /// column over `rc`, reading `src` texel for pixel (gfx.boxBlur's, its
    /// rounding down too). False: a radius past BOX_MAX_RADIUS.
    pub fn box(r: *Renderer, rc: Rect, src: Texture, horizontal: bool, n: u32, b: Blend) bool {
        if (n == 0 or n > BOX_MAX_RADIUS) return false;
        if (!r.drawn(rc)) return true;
        r.use(.box, b);
        var t = src;
        t.filter = .linear;
        var params = [_]f32{0} ** 16;
        params[0] = if (horizontal) 1 else 0;
        params[1] = if (horizontal) 0 else 1;
        params[2] = 1 / @as(f32, @floatFromInt(2 * n + 1));
        params[3] = -0.499 / 255.0;
        var j: u32 = 0;
        var a: u32 = 1;
        while (a <= n) : (j += 1) {
            if (a + 1 <= n) {
                params[4 + 2 * j] = @as(f32, @floatFromInt(a)) + 0.5;
                params[5 + 2 * j] = 2;
                a += 2;
            } else {
                params[4 + 2 * j] = @floatFromInt(a);
                params[5 + 2 * j] = 1;
                a += 1;
            }
        }
        r.emit(rc, rc, .{ 0, 0, 0, 0 }, &params, r.bind(t));
        return true;
    }

    /// How frosted glass looks (gfx.Glass's, straight colors in [0, 1]).
    pub const GlassLook = struct {
        tint_top: Color,
        tint_bottom: Color,
        rim_top: f32,
        rim_bottom: f32,
        edge: Color,
        opacity: f32,
    };

    /// Frosted glass in the rounded rectangle `s` (top `top`, height `h`)
    /// over `rc` (its bounds and a pixel around): `blurred` the backdrop,
    /// half size, its texel (0, 0) at the target's (bx0, by0) (FS_GLASS).
    pub fn glass(r: *Renderer, rc: Rect, blurred: Texture, bx0: f32, by0: f32, s: Shape, top: f32, h: f32, look: GlassLook) void {
        if (!r.drawn(rc) or !(h > 0)) return;
        r.use(.glass, .over);
        var t = blurred;
        t.filter = .linear;
        const params = [20]f32{
            -s.cx,                                    -s.cy,                                    -s.kx,                                    -s.ky,
            -s.rad,                                   top,                                      1 / h,                                    look.rim_top,
            look.rim_bottom - look.rim_top,           look.tint_bottom[0] - look.tint_top[0],   look.tint_bottom[1] - look.tint_top[1],   look.tint_bottom[2] - look.tint_top[2],
            look.tint_bottom[3] - look.tint_top[3],   look.edge[0],                             look.edge[1],                             look.edge[2],
            look.edge[3],                             look.opacity,                             bx0,                                      by0,
        };
        r.emit(rc, rc, look.tint_top, &params, r.bind(t));
    }

    /// Glass with no blur (gfx's, its blur under 2) in the rounded rectangle
    /// `s` (top `top`, height `h`) over `rc`: `backdrop` the target's own
    /// pixels, full size, its texel (0, 0) at the target's (0, 0) (a texture
    /// on the target's memory; a retarget before cleans the texture caches).
    /// The tint over what is there, its rim and edge (FS_GLASS_PLAIN).
    pub fn glassPlain(r: *Renderer, rc: Rect, backdrop: Texture, s: Shape, top: f32, h: f32, look: GlassLook) void {
        if (!r.drawn(rc) or !(h > 0)) return;
        r.use(.glass_plain, .over);
        var t = backdrop;
        t.filter = .nearest;
        const params = [20]f32{
            -s.cx,                                    -s.cy,                                    -s.kx,                                    -s.ky,
            -s.rad,                                   top,                                      1 / h,                                    look.rim_top,
            look.rim_bottom - look.rim_top,           look.tint_bottom[0] - look.tint_top[0],   look.tint_bottom[1] - look.tint_top[1],   look.tint_bottom[2] - look.tint_top[2],
            look.tint_bottom[3] - look.tint_top[3],   look.edge[0],                             look.edge[1],                             look.edge[2],
            look.edge[3],                             look.opacity,                             0,                                        0,
        };
        r.emit(rc, rc, look.tint_top, &params, r.bind(t));
    }

    /// The soft shadow of the rounded rectangle `s`: `color` (straight,
    /// its alpha last) at gpu/draw.sig's shadowAlpha, the blended color
    /// DROP lower, as a glow's. `rc` is the shape's bounds and three sigmas
    /// around, or less.
    pub fn shadow(r: *Renderer, rc: Rect, s: Shape, sigma: f32, color: Color, deep: Deep, b: Blend) void {
        if (!r.drawn(rc) or !(sigma > 0)) return;
        r.use(.shadow, b);
        // (no step: no corner is gfx's)
        const stepped = deep.step > 0;
        const qxm = @abs(deep.run_from + 0.5 - s.cx) - s.kx;
        const oxm = @max(qxm, 0);
        const params = [20]f32{
            -s.cx,                               -s.cy,                                 -s.kx,                           -s.ky,
            -s.rad,                              -3 * sigma,                            1 / (sigma * 1.41421356),        deep.from_x,
            deep.above,                          deep.below,                            color[3] * (254.0 / 255.0),      3 * sigma,
            if (stepped) 1 / deep.step else 0,   if (stepped) deep.step else 0,         if (stepped) deep.left else -1e30, if (stepped) deep.right else 1e30,
            qxm,                                 oxm * oxm,                             deep.run_from,                   deep.run_end,
        };
        r.emit(rc, rc, color, &params, 0);
    }

    /// End the pass and hand it to the GPU. The target's pixels are in
    /// memory once the fence is done (fromDevice them before the CPU reads).
    pub fn submit(r: *Renderer) Error!Fence {
        if (!r.in_pass) return error.NoPass;
        r.in_pass = false;
        if (r.state_full) return error.StateFull;
        if (r.bad) return error.BadStream;
        if (r.records_full) return error.StreamFull;
        r.p.check() catch return error.StreamFull;
        r.stats.stream_dwords = @intCast(r.p.len);
        r.dev.toDevice(r.state, HEADERS_AT, @as(usize, r.headers) * ENTRY);
        if (r.stats.rects != 0) r.dev.toDevice(r.records, 0, @as(usize, r.stats.rects) * RECORD);
        r.dev.toDevice(r.pb, 0, r.p.len * 4);
        return r.dev.submit(r.pb, @intCast(r.p.len));
    }

    /// The pass submit() ended, handed over again (the device refused it:
    /// its ring was busy with another context's work).
    pub fn resubmit(r: *Renderer) Error!Fence {
        if (r.in_pass or r.stats.stream_dwords == 0) return error.NoPass;
        return r.dev.submit(r.pb, r.stats.stream_dwords);
    }

    /// submit, and wait for it.
    pub fn run(r: *Renderer, timeout_us: u64) Error!void {
        const f = try r.submit();
        try r.dev.wait(f, timeout_us);
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const sched = @import("sm120_sched.sig");

var test_work: sm120_asm.Work = .{};

test "every program assembles, is scheduled without a hazard left open, and fits its slot" {
    for ([_]Sm{ .sm_120, .sm_75 }) |sm| for (sourcesFor(sm), 0..) |src, i| {
        var words: [(SLOT - sph.BYTES) / 8]u64 = undefined;
        errdefer std.debug.print("program {d} for {s}\n", .{ i, @tagName(sm) });
        const k = try sm120_asm.assembleFor(sm, src, &words, &test_work);
        try testing.expect(k.scheduled);
        try testing.expect(k.code.len <= words.len);
        try testing.expectEqual(@as(u32, 0), (try sched.check(test_work.instrs[0..k.count], test_work.slots[0..k.count], &test_work.sched)).open);
        // a vertex header in front of the vertex programs, a pixel one after
        const head = headerOf(i);
        try testing.expectEqual(if (i < 2) sph.Stage.vertex else sph.Stage.pixel, sph.stageOf(&head).?);
    };
    // Turing's texts: sm_120's with I2F, SEL and TEX.B in place of the
    // forms sm_75 has not, nothing else changed
    try testing.expect(std.mem.indexOf(u8, SOURCES75[9], "I2F R21, R21\n") != null and std.mem.indexOf(u8, SOURCES75[9], "I2FP") == null);
    try testing.expect(std.mem.indexOf(u8, SOURCES75[10], "\nSEL R20, R31, R19, P3\n") != null and std.mem.indexOf(u8, SOURCES75[10], "FSEL") == null);
    try testing.expect(std.mem.indexOf(u8, SOURCES75[3], "TEX.B R2, R0, R4, R6, 2D") != null and std.mem.indexOf(u8, SOURCES75[3], "DXY") == null);
    try testing.expectEqualStrings(SOURCES[0], SOURCES75[0]);
    try testing.expectEqual(SOURCES[10].len - 6, SOURCES75[10].len);
    // The vertex programs store what their pixel programs read: the
    // position alone, or with generic vector 0's x and y.
    try testing.expect(!sph.bit(&headerOf(0), 432));
    try testing.expect(sph.bit(&headerOf(1), 432) and sph.bit(&headerOf(1), 433) and !sph.bit(&headerOf(1), 434));
    try testing.expectEqual(sph.Interp.unused, sph.interpOf(&headerOf(2), 0, 0));
    for (3..PROGRAMS) |i| {
        try testing.expectEqual(sph.Interp.perspective, sph.interpOf(&headerOf(i), 0, 1));
        try testing.expectEqual(sph.Interp.unused, sph.interpOf(&headerOf(i), 0, 2));
    }
}

test "a texture's header and the samplers: NVK's words" {
    const t = Texture{ .va = 0x12_3456_7000, .width = 640, .height = 480, .pitch = 2560, .format = .bgra8 };
    try testing.expectEqual([8]u32{ 0x3456_7000, 0x12, 0x000e_0050, 0x2008_0a9c, 0x11c2_027f, 479, 0x0300_0000, 0 }, headerWords(t));
    var o = t;
    o.no_alpha = true;
    try testing.expectEqual(@as(u32, 0x2008_0e9c), headerWords(o)[3]);
    o.format = .rgba8;
    try testing.expectEqual(@as(u32, 0x2008_0f1a), headerWords(o)[3]);
    o.format = .r8;
    try testing.expectEqual(@as(u32, 0x201d_0e02), headerWords(o)[3]);
    try testing.expectEqual(@as(u32, 0x0200_0291), samplerWords(.nearest)[1]);
    try testing.expectEqual(@as(u32, 0x0200_02a2), samplerWords(.linear)[1]);
    try testing.expectEqual(@as(u32, 0x0010_0003), handleOf(3, 1));
    // rows the texture unit or the engine would misread
    o.pitch = 2576;
    try testing.expect(!textureFits(o));
    try testing.expect(textureFits(t));
    try testing.expect(targetFits(.{ .va = 0x1000, .width = 64, .height = 32, .pitch = 256 }));
    try testing.expect(!targetFits(.{ .va = 0x1000, .width = 60, .height = 32, .pitch = 240 }));
    try testing.expect(!targetFits(.{ .va = 0x1040, .width = 64, .height = 32, .pitch = 256 }));
}

test "a texture's header on Turing: Maxwell's TEXHEAD_PITCH as NIL fills it, field by field" {
    const t = Texture{ .va = 0x12_3456_7000, .width = 640, .height = 480, .pitch = 2560, .format = .bgra8 };
    const h = headerWordsFor(.sm_75, t);
    // word 0: A8B8G8R8 (8), four UNORM types (2 at 7, 10, 13, 16), x from
    // B (4 at 19), y from G (3 at 22), z from R (2 at 25), w from A (5 at 28)
    try testing.expectEqual(@as(u32, 8 | (2 << 7) | (2 << 10) | (2 << 13) | (2 << 16) | (4 << 19) | (3 << 22) | (2 << 25) | (5 << 28)), h[0]);
    try testing.expectEqual([8]u32{ 0x54e2_4908, 0x3456_7000, 0x0040_0012, 0x0007_0050, 0xe380_027f, 0x8000_01df, 0x0300_0000, 0 }, h);
    var o = t;
    o.no_alpha = true;
    try testing.expectEqual(@as(u32, 0x74e2_4908), headerWordsFor(.sm_75, o)[0]);
    o.format = .rgba8;
    try testing.expectEqual(@as(u32, 0x78d2_4908), headerWordsFor(.sm_75, o)[0]);
    o.no_alpha = false;
    try testing.expectEqual(@as(u32, 0x58d2_4908), headerWordsFor(.sm_75, o)[0]);
    o.format = .r8;
    try testing.expectEqual(@as(u32, 0x7012_491d), headerWordsFor(.sm_75, o)[0]);
    // (Blackwell's is its own: headerWordsFor(.sm_120) is headerWords)
    try testing.expectEqual(headerWords(t), headerWordsFor(.sm_120, t));
    // Turing's fields are narrower: rows under 2 MiB, 16-bit sizes
    o = t;
    o.pitch = 1 << 21;
    o.height = 4;
    try testing.expect(textureFits(o) and !textureFitsFor(.sm_75, o));
    o = t;
    o.width = 0x1_0001;
    o.pitch = 0x4_0020;
    try testing.expect(textureFits(o) and !textureFitsFor(.sm_75, o));
}

test "the stream on Turing: TURING_A, and NVK's differences for the class" {
    var buf: [4096]u32 = undefined;
    var p = Push{ .buf = &buf };
    setupFor(&p, .sm_75, 0x1000, 0x2000, 0x3000, 16);
    try p.check();
    const w = p.words();
    // the class bound to the 3D engine's subchannel
    try testing.expectEqualSlices(u32, &.{ push.header(SUBCH, push.SET_OBJECT, 1), TURING_A }, w[0..2]);
    // none of the methods Turing has not, the shader cache control off
    const has = struct {
        fn f(ws: []const u32, m: u32) ?u32 {
            var i: usize = 0;
            while (i < ws.len) {
                const hd = ws[i];
                const n = (hd >> 16) & 0x1fff;
                const addr = (hd & 0x1fff) * 4;
                switch (hd >> 29) {
                    4 => {
                        if (addr == m) return n;
                        i += 1;
                    },
                    1, 3, 5 => {
                        for (0..n) |k| if (addr + 4 * @as(u32, @intCast(k)) == m or (hd >> 29 == 3 and addr == m)) return ws[i + 1 + k];
                        i += 1 + n;
                    },
                    else => i += 1,
                }
            }
            return null;
        }
    }.f;
    try testing.expect(has(w, SET_TEXTURE_HEADER_VERSION) == null);
    try testing.expect(has(w, SET_VARIABLE_PIXEL_RATE_SHADING_TABLE_SELECT) == null);
    try testing.expectEqual(@as(?u32, 0), has(w, SET_SHADER_CACHE_CONTROL));
    // and Blackwell's has them, BLACKWELL_B bound, the cache control on
    var q = Push{ .buf = buf[2048..] };
    setup(&q, 0x1000, 0x2000, 0x3000, 16);
    try testing.expectEqual(BLACKWELL_B, q.words()[1]);
    try testing.expectEqual(@as(?u32, 1), has(q.words(), SET_TEXTURE_HEADER_VERSION));
    try testing.expectEqual(@as(?u32, 2), has(q.words(), SET_VARIABLE_PIXEL_RATE_SHADING_TABLE_SELECT));
    try testing.expectEqual(@as(?u32, 1), has(q.words(), SET_SHADER_CACHE_CONTROL));
    // a program's address: two words on Turing, three (the prefetch) on
    // Blackwell
    p = .{ .buf = &buf };
    programAddress(&p, .sm_75, STAGE_PIXEL, 0x12_3456_7880, 3);
    try testing.expectEqualSlices(u32, &.{ push.header(SUBCH, SET_PIPELINE_PROGRAM_ADDRESS_A + 64 * STAGE_PIXEL, 2), 0x12, 0x3456_7880 }, p.words());
    p = .{ .buf = &buf };
    programAddress(&p, .sm_120, STAGE_PIXEL, 0x12_3456_7880, 3);
    try testing.expectEqualSlices(u32, &.{ push.header(SUBCH, SET_PIPELINE_PROGRAM_ADDRESS_A + 64 * STAGE_PIXEL, 3), 0x12, 0x3456_7880, 3 }, p.words());
}

test "the stream: a target, a rectangle's nine dwords" {
    var buf: [512]u32 = undefined;
    var p = Push{ .buf = &buf };
    rect(&p, 0x10_0004_00c0);
    try p.check();
    try testing.expectEqualSlices(u32, &.{
        0x2003_08e0, RECORD, 0x10, 0x0004_00c0, // the selector: size, address
        0x8001_0904, // bound to the vertex stage's slot 0
        0x8001_0924, // and the pixel stage's
        0x2002_009c, 0, 4, // four vertices from vertex 0
    }, p.words());
    p = .{ .buf = &buf };
    target(&p, .{ .va = 0x10_0010_0000, .width = 64, .height = 32, .pitch = 256 });
    try p.check();
    const w = p.words();
    try testing.expectEqualSlices(u32, &.{ 0x2002_03fd, 64 << 16, 32 << 16 }, w[0..3]);
    try testing.expectEqualSlices(u32, &.{ 0x2009_0200, 0x10, 0x0010_0000, 256, 32, 0xcf, 0x1000, 1, 0, 0 }, w[3..13]);
    // the viewport: half the size as the scale and as the offset
    var i: usize = 0;
    while (w[i] != push.header(SUBCH, SET_VIEWPORT_SCALE_X, 6)) i += 1;
    try testing.expectEqualSlices(u32, &.{ bits(32), bits(16), bits(1), bits(32), bits(16), bits(0) }, w[i + 1 ..][0..6]);
    // and the scissor, the whole target, last
    try testing.expectEqualSlices(u32, &.{ 0x2003_0380, 1, 64 << 16, 32 << 16 }, w[w.len - 4 ..]);
}

// ── Tests: the passes on the emulated RTX ───────────────────────────────────

const emu = @import("sm120_emu.sig");
const emu3d = @import("emu3d.sig");

const T = struct {
    var arena: [8 << 20]u8 align(4096) = undefined;
    var gpu_view: [8 << 20]u8 align(4096) = undefined;
    var work: emu.Work = .{};
    var engine: emu3d.Engine = .{};
    var dev: device.EmuDevice = undefined;
    var r: Renderer = undefined;
    var pixels: Buffer = undefined;
    /// The generation the emulated card is (both: `both`).
    var sm: Sm = .sm_120;

    const W = 64;
    const H = 32;

    /// A case run on the emulated RTX 5070 (BLACKWELL_B, sm_120) and on the
    /// emulated RTX 2080 Ti (TURING_A, sm_75).
    fn both(comptime case: fn () anyerror!void) !void {
        defer sm = .sm_120;
        for ([_]Sm{ .sm_120, .sm_75 }) |m| {
            sm = m;
            case() catch |e| {
                std.debug.print("(on the emulated {s})\n", .{if (m == .sm_75) "RTX 2080 Ti: TURING_A, sm_75" else "RTX 5070: BLACKWELL_B, sm_120"});
                return e;
            };
        }
    }

    /// A fresh device with its 3D engine, the renderer on it, a target.
    fn start() !Target {
        engine = .{};
        dev = .{ .arena = &arena, .gpu_view = &gpu_view, .work = &work, .gr3d = &engine, .sm = sm };
        try r.init(dev.device(), &test_work, .{ .stream_bytes = 64 * 1024, .rects = 64, .textures = 15, .sm = sm });
        pixels = try dev.device().alloc(W * H * 4);
        return .{ .va = pixels.va, .width = W, .height = H, .pitch = W * 4 };
    }

    /// The pass run and its pixels fetched; what the engine or a program
    /// tripped over said when it did not finish.
    fn finish() !void {
        r.run(1_000_000) catch |e| {
            var buf: [400]u8 = undefined;
            std.debug.print("the pass did not finish ({s}): {s} {s}\n", .{ @errorName(e), engine.why, emu.explain(&work, &buf) });
            return e;
        };
        dev.device().fromDevice(pixels, 0, W * H * 4);
    }

    fn at(x: u32, y: u32) u32 {
        return std.mem.readInt(u32, pixels.cpu[(y * W + x) * 4 ..][0..4], .little);
    }
};

fn expectPixel(want: u32, x: u32, y: u32) !void {
    const got = T.at(x, y);
    if (got == want) return;
    std.debug.print("pixel ({d}, {d}) is {x:0>8}, not {x:0>8}\n", .{ x, y, got, want });
    return error.TestUnexpectedResult;
}

test "solid rectangles on the emulated RTX: where the rasterizer puts them, the scissor, the blend" {
    try T.both(caseSolid);
}

fn caseSolid() !void {
    const t = try T.start();
    defer T.r.deinit();
    T.r.begin(t);
    T.r.fill(.{ 0, 0, 64, 32 }, .{ 0, 0, 1, 1 }, .replace);
    T.r.fill(.{ 4, 2, 20, 10 }, .{ 1, 0, 0, 1 }, .replace);
    T.r.scissor(40, 20, 50, 30);
    T.r.fill(.{ 0, 0, 64, 32 }, .{ 1, 1, 1, 1 }, .replace);
    T.r.scissor(0, 0, 64, 32);
    T.r.fill(.{ 0, 24, 8, 32 }, .{ 0, 0.5, 0, 0.5 }, .over);
    // (edges through pixel centres: the left and the top take them)
    T.r.fill(.{ 30.5, 4.5, 32.5, 6.5 }, .{ 0, 1, 0, 1 }, .replace);
    try T.finish();
    const blue: u32 = 0xff00_00ff;
    const red: u32 = 0xffff_0000;
    try expectPixel(blue, 0, 0);
    try expectPixel(blue, 63, 31);
    try expectPixel(red, 4, 2);
    try expectPixel(red, 19, 9);
    try expectPixel(blue, 3, 2);
    try expectPixel(blue, 4, 1);
    try expectPixel(blue, 20, 9);
    try expectPixel(blue, 19, 10);
    try expectPixel(0xffff_ffff, 40, 20);
    try expectPixel(0xffff_ffff, 49, 29);
    try expectPixel(blue, 39, 20);
    try expectPixel(blue, 50, 29);
    try expectPixel(blue, 49, 30);
    try expectPixel(0xff00_8080, 0, 24);
    try expectPixel(0xff00_8080, 7, 31);
    try expectPixel(blue, 8, 31);
    try expectPixel(0xff00_ff00, 30, 4);
    try expectPixel(0xff00_ff00, 31, 5);
    try expectPixel(blue, 32, 5);
    try expectPixel(blue, 31, 6);
    try testing.expectEqual(@as(u32, 5), T.r.stats.rects);
    try testing.expectEqual(@as(u32, 1), T.r.stats.programs);
    try testing.expectEqual(@as(u64, 5), T.engine.draws);
}

test "an image and a mask on the emulated RTX: texel for texel, tinted, coverage times a color" {
    try T.both(caseImageMask);
}

fn caseImageMask() !void {
    const t = try T.start();
    defer T.r.deinit();
    const d = T.dev.device();
    const tb = try d.alloc(4096);
    // a 4 x 2 picture in rows of 32 bytes, and a 4 x 1 mask after it
    for (0..2) |y| for (0..4) |x| {
        std.mem.writeInt(u32, tb.cpu[y * 32 + x * 4 ..][0..4], 0xff00_0000 | @as(u32, @intCast(((x * 64) << 16) | ((y * 128) << 8) | 0x33)), .little);
    };
    tb.cpu[64..68].* = .{ 0, 85, 170, 255 };
    d.toDevice(tb, 0, 4096);
    const picture = Texture{ .va = tb.va, .width = 4, .height = 2, .pitch = 32, .format = .bgra8, .filter = .nearest };
    const coverage_of = Texture{ .va = tb.va + 64, .width = 4, .height = 1, .pitch = 32, .format = .r8, .filter = .nearest };
    T.r.begin(t);
    T.r.fill(.{ 0, 0, 64, 32 }, .{ 0, 0, 0, 1 }, .replace);
    T.r.image(.{ 2, 1, 6, 3 }, picture, .{ 0, 0, 4, 2 }, .{ 1, 1, 1, 1 }, .replace);
    T.r.image(.{ 10, 1, 14, 3 }, picture, .{ 0, 0, 4, 2 }, .{ 0.5, 0.5, 0.5, 0.5 }, .replace);
    T.r.mask(.{ 20, 1, 24, 2 }, coverage_of, .{ 0, 0, 4, 1 }, .{ 1, 1, 1, 1 }, .over);
    try T.finish();
    try expectPixel(0xff00_0033, 2, 1);
    try expectPixel(0xffc0_0033, 5, 1);
    try expectPixel(0xff40_8033, 3, 2);
    try expectPixel(0xff00_0000, 6, 1);
    // half of each channel (0x33 -> 0x1a: 25.5 rounds up)
    try expectPixel(0x8060_001a, 13, 1);
    // white through the coverage, over opaque black
    try expectPixel(0xff00_0000, 20, 1);
    try expectPixel(0xff55_5555, 21, 1);
    try expectPixel(0xffaa_aaaa, 22, 1);
    try expectPixel(0xffff_ffff, 23, 1);
    try testing.expectEqual(@as(u32, 2), T.r.stats.bindings);
}

test "a target the engine would misread is refused: by the renderer, and by the emulated engine" {
    try T.both(caseMisread);
}

fn caseMisread() !void {
    _ = try T.start();
    defer T.r.deinit();
    // rows of 240 bytes: not a multiple of 128
    T.r.begin(.{ .va = T.pixels.va, .width = 60, .height = 32, .pitch = 240 });
    T.r.fill(.{ 0, 0, 8, 8 }, .{ 1, 1, 1, 1 }, .replace);
    try testing.expectError(error.BadStream, T.r.submit());
    // the same stream handed over all the same: the engine says why
    try testing.expectError(error.DeviceLost, T.r.dev.run(T.r.pb, @intCast(T.r.p.len), 1_000_000));
    try testing.expect(std.mem.indexOf(u8, T.engine.why, "128 bytes") != null);
    // and with no 3D engine on the device, the class itself is refused
    T.dev.gr3d = null;
    T.r.begin(.{ .va = T.pixels.va, .width = 64, .height = 32, .pitch = 256 });
    T.r.fill(.{ 0, 0, 8, 8 }, .{ 1, 1, 1, 1 }, .replace);
    try testing.expectError(error.DeviceLost, T.r.run(1_000_000));
}

// ── Blur and glass on the emulated RTX ──────────────────────────────────────

/// gfx.boxBlur's one pass along a line of `n` (its mean: the sum times
/// ceil(65536 / win), shifted down 16; the edge's texel past the ends).
fn refBoxLine(line: []const u32, out: []u32, radius: u32) void {
    const n: i32 = @intCast(line.len);
    const rad: i32 = @intCast(radius);
    const win = radius * 2 + 1;
    const inv: u32 = (65536 + win - 1) / win;
    for (out, 0..) |*o, i| {
        var s = [3]u32{ 0, 0, 0 };
        var k: i32 = -rad;
        while (k <= rad) : (k += 1) {
            const px = line[@intCast(std.math.clamp(@as(i32, @intCast(i)) + k, 0, n - 1))];
            s[0] += px & 0xff;
            s[1] += (px >> 8) & 0xff;
            s[2] += (px >> 16) & 0xff;
        }
        var v: u32 = 0xff00_0000;
        for (0..3) |c| v |= @as(u32, @min((s[c] * inv) >> 16, 255)) << @intCast(8 * c);
        o.* = v;
    }
}

fn channelsWithin(a: u32, b: u32, tol: i32) bool {
    for (0..4) |c| {
        const x: i32 = @intCast((a >> @intCast(8 * c)) & 0xff);
        const y: i32 = @intCast((b >> @intCast(8 * c)) & 0xff);
        if (@abs(x - y) > tol) return false;
    }
    return true;
}

/// A busy picture: stripes over a ramp, every channel different.
fn testPicture(x: u32, y: u32) u32 {
    const r: u32 = (x * 37 + y * 11) % 256;
    const g: u32 = if ((x / 3) % 2 == 0) 230 else 20;
    const b: u32 = (y * 29 + x * 3) % 256;
    return 0xff00_0000 | (r << 16) | (g << 8) | b;
}

test "a box blur on the emulated RTX: gfx's mean, the edge's texels past the ends" {
    try T.both(caseBox);
}

fn caseBox() !void {
    const t = try T.start();
    defer T.r.deinit();
    const d = T.dev.device();
    const src = try d.alloc(32 * 4 * 8);
    for (0..8) |y| for (0..32) |x| std.mem.writeInt(u32, src.cpu[(y * 32 + x) * 4 ..][0..4], testPicture(@intCast(x), @intCast(y)), .little);
    d.toDevice(src, 0, 32 * 4 * 8);
    const tex = Texture{ .va = src.va, .width = 32, .height = 8, .pitch = 128, .format = .bgra8, .filter = .nearest };
    for ([_]u32{ 1, 3, 6, 12 }) |radius| {
        T.r.begin(t);
        try testing.expect(T.r.box(.{ 0, 0, 32, 8 }, tex, true, radius, .replace));
        try T.finish();
        for (0..8) |y| {
            var line: [32]u32 = undefined;
            var want: [32]u32 = undefined;
            for (&line, 0..) |*p, x| p.* = testPicture(@intCast(x), @intCast(y));
            refBoxLine(&line, &want, radius);
            for (want, 0..) |w, x| {
                const got = T.at(@intCast(x), @intCast(y));
                if (!channelsWithin(w, got, 1)) {
                    std.debug.print("radius {d}, pixel ({d}, {d}): gfx {x:0>8}, the RTX {x:0>8}\n", .{ radius, x, y, w, got });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
    try testing.expect(!T.r.box(.{ 0, 0, 32, 8 }, tex, true, Renderer.BOX_MAX_RADIUS + 1, .replace));
}

test "two targets in one pass: a row blur into a scratch, a column blur of it back, one submission" {
    try T.both(caseTwoTargets);
}

fn caseTwoTargets() !void {
    const t = try T.start();
    defer T.r.deinit();
    const d = T.dev.device();
    const src = try d.alloc(32 * 4 * 16);
    const mid = try d.alloc(32 * 4 * 16);
    for (0..16) |y| for (0..32) |x| std.mem.writeInt(u32, src.cpu[(y * 32 + x) * 4 ..][0..4], testPicture(@intCast(x), @intCast(y)), .little);
    d.toDevice(src, 0, 32 * 4 * 16);
    const tex = Texture{ .va = src.va, .width = 32, .height = 16, .pitch = 128, .format = .bgra8, .filter = .nearest };
    const mid_t = Target{ .va = mid.va, .width = 32, .height = 16, .pitch = 128 };
    const mid_tex = Texture{ .va = mid.va, .width = 32, .height = 16, .pitch = 128, .format = .bgra8, .filter = .nearest };
    T.r.begin(t);
    T.r.fill(.{ 0, 0, 64, 32 }, .{ 0, 0, 0, 1 }, .replace);
    T.r.retarget(mid_t);
    _ = T.r.box(.{ 0, 0, 32, 16 }, tex, true, 3, .replace);
    T.r.retarget(t);
    _ = T.r.box(.{ 0, 0, 32, 16 }, mid_tex, false, 3, .replace);
    try testing.expectEqual(@as(u32, 2), T.r.stats.targets);
    try T.finish();
    // the reference: rows, then columns
    var rows: [16][32]u32 = undefined;
    for (0..16) |y| {
        var line: [32]u32 = undefined;
        for (&line, 0..) |*p, x| p.* = testPicture(@intCast(x), @intCast(y));
        refBoxLine(&line, &rows[y], 3);
    }
    for (0..32) |x| {
        var col: [16]u32 = undefined;
        var want: [16]u32 = undefined;
        for (&col, 0..) |*p, y| p.* = rows[y][x];
        refBoxLine(&col, &want, 3);
        for (want, 0..) |w, y| {
            const got = T.at(@intCast(x), @intCast(y));
            if (!channelsWithin(w, got, 1)) {
                std.debug.print("pixel ({d}, {d}): gfx {x:0>8}, the RTX {x:0>8}\n", .{ x, y, w, got });
                return error.TestUnexpectedResult;
            }
        }
    }
    // (the rest of the target as the fill left it)
    try expectPixel(0xff00_0000, 40, 20);
}

/// FS_GLASS's arithmetic on the CPU (gfx's glassShapePx with no arrow, in
/// floats): what the pixel at (x, y) over `under` becomes.
fn refGlass(under: u32, blur: u32, x: u32, y: u32, s: Shape, top: f32, h: f32, look: Renderer.GlassLook) u32 {
    const px = @as(f32, @floatFromInt(x)) + 0.5;
    const py = @as(f32, @floatFromInt(y)) + 0.5;
    const qx = @abs(px - s.cx) - s.kx;
    const qy = @abs(py - s.cy) - s.ky;
    const d = @sqrt(@max(qx, 0) * @max(qx, 0) + @max(qy, 0) * @max(qy, 0)) + @min(@max(qx, qy), 0) - s.rad;
    const v = std.math.clamp((py - top) / h, 0, 1);
    var tint: [4]f32 = undefined;
    for (0..4) |c| tint[c] = look.tint_top[c] + (look.tint_bottom[c] - look.tint_top[c]) * v;
    const rim_a = look.rim_top + (look.rim_bottom - look.rim_top) * v;
    const k = std.math.clamp(1 - @abs(d + 0.8) * 1.25, 0, 1) * rim_a;
    const cov = std.math.clamp(0.5 - d, 0, 1) * look.opacity;
    const ea = std.math.clamp(1 - @abs(d), 0, 1) * look.opacity * look.edge[3];
    var out: u32 = 0xff00_0000;
    for (0..3) |c| {
        const sh: u5 = @intCast(16 - 8 * c);
        const b = @as(f32, @floatFromInt((blur >> sh) & 0xff)) / 255;
        const u = @as(f32, @floatFromInt((under >> sh) & 0xff)) / 255;
        var col = b * (1 - tint[3]) + tint[c] * tint[3];
        col = col * (1 - k) + k;
        const src = col * cov * (1 - ea) + look.edge[c] * ea;
        const a = 1 - (1 - cov) * (1 - ea);
        const res = src + u * (1 - a);
        out |= @as(u32, @intFromFloat(@round(std.math.clamp(res, 0, 1) * 255))) << sh;
    }
    return out;
}

test "glass with no blur on the emulated RTX: the tint over the target's own pixels, its rim and edge, as gfx's arithmetic" {
    try T.both(caseGlassPlain);
}

fn caseGlassPlain() !void {
    const t = try T.start();
    defer T.r.deinit();
    const look = Renderer.GlassLook{
        .tint_top = .{ 1, 1, 1, 240.0 / 255.0 },
        .tint_bottom = .{ 252.0 / 255.0, 251.0 / 255.0, 1, 232.0 / 255.0 },
        .rim_top = 1,
        .rim_bottom = 60.0 / 255.0,
        .edge = .{ 58.0 / 255.0, 51.0 / 255.0, 85.0 / 255.0, 22.0 / 255.0 },
        .opacity = 0.9,
    };
    const s = Shape.of(6.25, 4.5, 40, 20, 7);
    T.r.begin(t);
    // a busy picture under it: two colors, split down the middle (each
    // pixel's own backdrop matters, not a neighbour's)
    T.r.fill(.{ 0, 0, 64, 32 }, .{ 0.1, 0.5, 0.3, 1 }, .replace);
    T.r.fill(.{ 26, 0, 64, 32 }, .{ 0.8, 0.2, 0.6, 1 }, .replace);
    T.r.retarget(t);
    const self_tex = Texture{ .va = t.va, .width = t.width, .height = t.height, .pitch = t.pitch, .format = .bgra8, .filter = .nearest };
    T.r.glassPlain(.{ 5, 3, 48, 26 }, self_tex, s, 4.5, 20, look);
    try T.finish();
    var worst: i32 = 0;
    for (3..26) |y| for (5..48) |x| {
        const under: u32 = if (x < 26) 0xff1a_804d else 0xffcc_3399;
        const want = refGlass(under, under, @intCast(x), @intCast(y), s, 4.5, 20, look);
        const got = T.at(@intCast(x), @intCast(y));
        for (0..4) |c| {
            const a: i32 = @intCast((want >> @intCast(8 * c)) & 0xff);
            const b: i32 = @intCast((got >> @intCast(8 * c)) & 0xff);
            worst = @max(worst, @as(i32, @intCast(@abs(a - b))));
        }
    };
    try testing.expect(worst <= 1);
}

test "frosted glass on the emulated RTX: the backdrop blurred, tinted, its rim and edge, as gfx's arithmetic" {
    try T.both(caseGlass);
}

fn caseGlass() !void {
    const t = try T.start();
    defer T.r.deinit();
    const d = T.dev.device();
    // the blurred backdrop: one color (so the half-size sampling does not
    // matter), a busy target under it
    const blurred = try d.alloc(32 * 4 * 16);
    for (0..32 * 16) |i| std.mem.writeInt(u32, blurred.cpu[i * 4 ..][0..4], 0xff40_80c0, .little);
    d.toDevice(blurred, 0, 32 * 4 * 16);
    const btex = Texture{ .va = blurred.va, .width = 32, .height = 16, .pitch = 128, .format = .bgra8, .filter = .linear };
    const look = Renderer.GlassLook{
        .tint_top = .{ 1, 1, 1, 150.0 / 255.0 },
        .tint_bottom = .{ 1, 1, 1, 110.0 / 255.0 },
        .rim_top = 200.0 / 255.0,
        .rim_bottom = 40.0 / 255.0,
        .edge = .{ 58.0 / 255.0, 51.0 / 255.0, 85.0 / 255.0, 22.0 / 255.0 },
        .opacity = 0.9,
    };
    const s = Shape.of(6.25, 4.5, 40, 20, 7);
    T.r.begin(t);
    // the picture under it
    T.r.fill(.{ 0, 0, 64, 32 }, .{ 0.1, 0.5, 0.3, 1 }, .replace);
    T.r.glass(.{ 5, 3, 48, 26 }, btex, 0, 0, s, 4.5, 20, look);
    try T.finish();
    const under: u32 = 0xff1a_804d;
    var worst: i32 = 0;
    for (3..26) |y| for (5..48) |x| {
        const want = refGlass(under, 0xff40_80c0, @intCast(x), @intCast(y), s, 4.5, 20, look);
        const got = T.at(@intCast(x), @intCast(y));
        for (0..4) |c| {
            const a: i32 = @intCast((want >> @intCast(8 * c)) & 0xff);
            const b: i32 = @intCast((got >> @intCast(8 * c)) & 0xff);
            worst = @max(worst, @as(i32, @intCast(@abs(a - b))));
        }
        if (!channelsWithin(want, got, 1)) {
            std.debug.print("pixel ({d}, {d}): the arithmetic {x:0>8}, the RTX {x:0>8}\n", .{ x, y, want, got });
            return error.TestUnexpectedResult;
        }
    };
    // (inside, away from the edge: the backdrop under the tint; outside:
    // the picture untouched)
    try testing.expect(T.at(25, 14) != under);
    try expectPixel(under, 2, 2);
}
