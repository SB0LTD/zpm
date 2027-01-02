//! Turns a kernel of NVIDIA's assembly (PTX) into Apple's Metal language, so
//! that the kernels an engine has for NVIDIA cards also run on Apple's chips.
//! It knows the instructions that Sig's compiler and the engines' own lines
//! make; any other is an error, never a guess.
//!
//! - Metal has no `goto`. The branches become loops and blocks that are left
//!   by `break`, after N. Ramsey, "Beyond Relooper" (ICFP 2022): what follows
//!   from the dominator tree of a reducible graph. Leaving several at once
//!   goes by the number in `go`.
//! - A register is its bits: `uint`, `ulong`, `ushort` or `bool`.
//! - Card addresses are numbers of 64 bits there and here (`gpuAddress`).
//! - 32 threads that work together are a SIMD group; the caller makes sure
//!   that it has 32 lanes.
//! - `mma.sync` (a 16 x 16 by 16 x 8 product, its numbers spread over 32
//!   threads) is put together from what the lanes hand each other.
//! - Metal has no `double`; those are counted with whole numbers.
//! - Memory that a block shares may be at most `shared_most` bytes on the
//!   chip. Kernels with more get theirs in the card's memory: `spills`.
//!
//! The kernel is called `run`. Buffer 0: its parameters, as PTX lays them
//! out. Buffer 1: `Launch`. Threadgroup memory 0: the shared memory.
//!
//! No heap: `Work` holds all there is.
const std = @import("std");

pub const shared_most = 32768;

pub const Launch = extern struct {
    /// Where the constants of the module lie (`Made.constants`).
    constants: u64 = 0,
    /// Where the blocks' shared memory lies, if it spills.
    spill: u64 = 0,
    /// The number of the first block of this launch.
    first: u32 = 0,
    unused: u32 = 0,
};

pub const Error = error{
    /// No kernel of that name.
    NotThere,
    /// Something this does not know; `Work.trouble` has it.
    Unknown,
    /// More of something than there is room for.
    Full,
};

pub const Made = struct {
    text: []const u8,
    /// Bytes that a block shares.
    shared: u32,
    spills: bool,
    /// Where each parameter lies in buffer 0, and how long all are.
    offsets: [64]u16,
    sizes: [64]u8,
    params: u8,
    param_bytes: u16,
    /// Uses `Launch.constants`.
    constants: bool,
};

/// One kernel in the text of a module.
pub const Entry = struct { name: []const u8, text: []const u8 };

/// The kernels of a module, one after the other.
pub const Entries = struct {
    rest: []const u8,
    const word = ".visible .entry ";
    pub fn next(e: *Entries) ?Entry {
        const at = std.mem.find(u8, e.rest, word) orelse return null;
        const from = e.rest[at + word.len ..];
        const end = std.mem.find(u8, from, word) orelse from.len;
        e.rest = from[end..];
        const open = std.mem.findScalar(u8, from, '(') orelse return null;
        return .{ .name = from[0..open], .text = from[open..end] };
    }
};

/// Reads the constants of a module (`.global ... name[n] = {...}`) into `out`,
/// each at a multiple of 16. Returns how many bytes.
pub fn constants(module: []const u8, out: []u8) Error!usize {
    var it: Constants = .{ .rest = head(module) };
    var used: usize = 0;
    while (try it.next()) |c| {
        if (c.at + c.bytes > out.len) return error.Full;
        var numbers = std.mem.splitScalar(u8, c.values, ',');
        @memset(out[used .. c.at + c.bytes], 0);
        var i: usize = 0;
        while (numbers.next()) |n| : (i += 1) {
            if (i >= c.bytes) return error.Unknown;
            out[c.at + i] = std.fmt.parseInt(u8, std.mem.trim(u8, n, " \t\r\n"), 10) catch return error.Unknown;
        }
        used = c.at + c.bytes;
    }
    return used;
}
fn head(module: []const u8) []const u8 {
    return module[0 .. std.mem.find(u8, module, Entries.word) orelse module.len];
}
const Constants = struct {
    rest: []const u8,
    at: usize = 0,
    const One = struct { name: []const u8, at: usize, bytes: usize, values: []const u8 };
    fn next(c: *Constants) Error!?One {
        const word = "\n.global ";
        const from = std.mem.find(u8, c.rest, word) orelse return null;
        const text = c.rest[from + word.len ..];
        const end = std.mem.findScalar(u8, text, ';') orelse return error.Unknown;
        c.rest = text[end..];
        const line = text[0..end];
        const bytes = std.mem.find(u8, line, ".b8 ") orelse return error.Unknown;
        const open = std.mem.findScalar(u8, line, '[') orelse return error.Unknown;
        const close = std.mem.findScalar(u8, line, ']') orelse return error.Unknown;
        const left = std.mem.findScalar(u8, line, '{') orelse return error.Unknown;
        const right = std.mem.findScalar(u8, line, '}') orelse return error.Unknown;
        if (close < open or right < left or open < bytes) return error.Unknown;
        const n = std.fmt.parseInt(u32, line[open + 1 .. close], 10) catch return error.Unknown;
        defer c.at = std.mem.alignForward(usize, c.at + n, 16);
        return .{ .name = std.mem.trim(u8, line[bytes + 4 .. open], " \t"), .at = c.at, .bytes = n, .values = line[left + 1 .. right] };
    }
};

// ── What each instruction is ────────────────────────────────────────────────

/// `#` and a letter and a number: an operand, 0 is the result. f: as a float,
/// u: 32 bits, s: these with a sign, l: 64 bits, w: 16 bits, h: as a half,
/// p: a predicate, d: as it is called.
const Rule = struct { []const u8, []const u8 };
const rules = [_]Rule{
    .{ "abs.f32", "#d0=U(fabs(#f1));" },
    .{ "add.rn.f32", "#d0=U(#f1+#f2);" },
    .{ "sub.rn.f32", "#d0=U(#f1-#f2);" },
    .{ "mul.rn.f32", "#d0=U(#f1*#f2);" },
    .{ "div.rn.f32", "#d0=U(#f1/#f2);" },
    .{ "fma.rn.f32", "#d0=U(fma(#f1,#f2,#f3));" },
    .{ "rcp.rn.f32", "#d0=U(1.0f/#f1);" },
    .{ "neg.f32", "#d0=#u1^0x80000000u;" },
    .{ "max.f32", "#d0=U(fmax(#f1,#f2));" },
    .{ "min.f32", "#d0=U(fmin(#f1,#f2));" },
    .{ "sqrt.rn.f32", "#d0=U(sqrt(#f1));" },
    .{ "ex2.approx.f32", "#d0=U(exp2(#f1));" },
    .{ "lg2.approx.f32", "#d0=U(log2(#f1));" },
    .{ "sin.approx.f32", "#d0=U(sin(#f1));" },
    .{ "add.rn.f64", "#d0=dadd(#l1,#l2);" },
    .{ "mul.rn.f64", "#d0=dmul(#l1,#l2);" },
    .{ "div.rn.f64", "#d0=ddiv(#l1,#l2);" },
    .{ "rcp.rn.f64", "#d0=ddiv(0x3ff0000000000000ul,#l1);" },
    .{ "sqrt.rn.f64", "#d0=dsqrt(#l1);" },
    .{ "neg.f64", "#d0=#l1^0x8000000000000000ul;" },
    .{ "add.s16", "#d0=ushort(#w1+#w2);" },
    .{ "sub.s16", "#d0=ushort(#w1-#w2);" },
    .{ "neg.s16", "#d0=ushort(0u-#w1);" },
    .{ "mul.lo.s16", "#d0=ushort(uint(#w1)*uint(#w2));" },
    .{ "add.s32", "#d0=#u1+#u2;" },
    .{ "sub.s32", "#d0=#u1-#u2;" },
    .{ "neg.s32", "#d0=0u-#u1;" },
    .{ "mul.lo.s32", "#d0=#u1*#u2;" },
    .{ "mad.lo.s32", "#d0=#u1*#u2+#u3;" },
    .{ "mul.hi.u32", "#d0=uint((ulong(#u1)*ulong(#u2))>>32);" },
    .{ "mul.wide.u32", "#d0=ulong(#u1)*ulong(#u2);" },
    .{ "mul.wide.u16", "#d0=uint(#w1)*uint(#w2);" },
    .{ "div.u32", "#d0=#u1/#u2;" },
    .{ "rem.u32", "#d0=#u1%#u2;" },
    .{ "max.u32", "#d0=max(#u1,#u2);" },
    .{ "min.u32", "#d0=min(#u1,#u2);" },
    .{ "add.s64", "#d0=#l1+#l2;" },
    .{ "add.u64", "#d0=#l1+#l2;" },
    .{ "sub.s64", "#d0=#l1-#l2;" },
    .{ "neg.s64", "#d0=0ul-#l1;" },
    .{ "mul.lo.s64", "#d0=#l1*#l2;" },
    .{ "mad.lo.s64", "#d0=#l1*#l2+#l3;" },
    .{ "div.u64", "#d0=#l1/#l2;" },
    .{ "and.b16", "#d0=ushort(#w1&#w2);" },
    .{ "or.b16", "#d0=ushort(#w1|#w2);" },
    .{ "and.b32", "#d0=#u1&#u2;" },
    .{ "or.b32", "#d0=#u1|#u2;" },
    .{ "xor.b32", "#d0=#u1^#u2;" },
    .{ "not.b32", "#d0=~#u1;" },
    .{ "and.b64", "#d0=#l1&#l2;" },
    .{ "or.b64", "#d0=#l1|#l2;" },
    .{ "xor.b64", "#d0=#l1^#l2;" },
    .{ "not.b64", "#d0=~#l1;" },
    .{ "and.pred", "#d0=#p1&&#p2;" },
    .{ "or.pred", "#d0=#p1||#p2;" },
    .{ "not.pred", "#d0=!#p1;" },
    .{ "shl.b16", "#d0=ushort(shl(uint(#w1),#u2));" },
    .{ "shl.b32", "#d0=shl(#u1,#u2);" },
    .{ "shl.b64", "#d0=shl(#l1,#u2);" },
    .{ "shr.u16", "#d0=ushort(shr(uint(#w1),#u2));" },
    .{ "shr.u32", "#d0=shr(#u1,#u2);" },
    .{ "shr.u64", "#d0=shr(#l1,#u2);" },
    .{ "shr.s32", "#d0=uint(#s1>>min(#u2,31u));" },
    .{ "bfe.u32", "#d0=bfe(#u1,#u2,#u3);" },
    .{ "bfe.s32", "#d0=uint(extract_bits(#s1,#u2,#u3));" },
    .{ "prmt.b32", "#d0=prmt(#u1,#u2,#u3);" },
    .{ "dp4a.u32.u32", "#d0=dp4uu(#u1,#u2)+#u3;" },
    .{ "dp4a.u32.s32", "#d0=dp4us(#u1,#u2)+#u3;" },
    .{ "mov.b16", "#d0=#w1;" },
    .{ "mov.b32", "#d0=#u1;" },
    .{ "mov.u32", "#d0=#u1;" },
    .{ "mov.b64", "#d0=#l1;" },
    .{ "selp.b16", "#d0=#p3?#w1:#w2;" },
    .{ "selp.b32", "#d0=#p3?#u1:#u2;" },
    .{ "selp.f32", "#d0=#p3?#u1:#u2;" },
    .{ "selp.b64", "#d0=#p3?#l1:#l2;" },
    .{ "selp.f64", "#d0=#p3?#l1:#l2;" },
    .{ "cvt.f32.f16", "#d0=U(float(#h1));" },
    .{ "cvt.rn.f16.f32", "#d0=W(half(#f1));" },
    .{ "cvt.rn.f32.s16", "#d0=U(float(short(#w1)));" },
    .{ "cvt.rn.f32.u16", "#d0=U(float(#w1));" },
    .{ "cvt.rn.f32.s32", "#d0=U(float(#s1));" },
    .{ "cvt.rn.f32.u32", "#d0=U(float(#u1));" },
    .{ "cvt.rn.f32.u64", "#d0=U(float(#l1));" },
    .{ "cvt.rzi.f32.f32", "#d0=U(trunc(#f1));" },
    .{ "cvt.rmi.f32.f32", "#d0=U(floor(#f1));" },
    .{ "cvt.rzi.s32.f32", "#d0=uint(int(#f1));" },
    .{ "cvt.rzi.u32.f32", "#d0=uint(#f1);" },
    .{ "cvt.rzi.s16.f32", "#d0=ushort(short(#f1));" },
    .{ "cvt.s16.s8", "#d0=ushort(short(char(#w1&0xff)));" },
    .{ "cvt.s32.s8", "#d0=uint(int(char(#d1&0xff)));" },
    .{ "cvt.s8.s32", "#d0=ushort(short(char(#u1&0xffu)));" },
    .{ "cvt.u16.u32", "#d0=ushort(#u1);" },
    .{ "cvt.u32.u16", "#d0=uint(#w1);" },
    .{ "cvt.u32.u64", "#d0=uint(#l1);" },
    .{ "cvt.u64.u32", "#d0=ulong(#u1);" },
    .{ "cvt.f64.f32", "#d0=dfromf(#u1);" },
    .{ "cvt.rn.f32.f64", "#d0=dtof(#l1);" },
    .{ "cvt.rn.f64.s16", "#d0=dfroms(int(short(#w1)));" },
    .{ "cvt.rn.f64.u16", "#d0=dfromu(ulong(#w1));" },
    .{ "cvt.rn.f64.u32", "#d0=dfromu(ulong(#u1));" },
    .{ "cvt.rn.f64.u64", "#d0=dfromu(#l1);" },
    .{ "setp.eq.b16", "#d0=#w1==#w2;" },
    .{ "setp.eq.b32", "#d0=#u1==#u2;" },
    .{ "setp.ne.b32", "#d0=#u1!=#u2;" },
    .{ "setp.eq.b64", "#d0=#l1==#l2;" },
    .{ "setp.ne.b64", "#d0=#l1!=#l2;" },
    .{ "setp.gt.u16", "#d0=#w1>#w2;" },
    .{ "setp.lt.s16", "#d0=short(#w1)<short(#w2);" },
    .{ "setp.lt.u32", "#d0=#u1<#u2;" },
    .{ "setp.le.u32", "#d0=#u1<=#u2;" },
    .{ "setp.gt.u32", "#d0=#u1>#u2;" },
    .{ "setp.ge.u32", "#d0=#u1>=#u2;" },
    .{ "setp.lt.u64", "#d0=#l1<#l2;" },
    .{ "setp.gt.u64", "#d0=#l1>#l2;" },
    .{ "setp.ge.u64", "#d0=#l1>=#l2;" },
    // (the forms with u are also true when one is no number)
    .{ "setp.eq.f32", "#d0=#f1==#f2;" },
    .{ "setp.ne.f32", "#d0=#f1<#f2||#f1>#f2;" },
    .{ "setp.lt.f32", "#d0=#f1<#f2;" },
    .{ "setp.le.f32", "#d0=#f1<=#f2;" },
    .{ "setp.gt.f32", "#d0=#f1>#f2;" },
    .{ "setp.ge.f32", "#d0=#f1>=#f2;" },
    .{ "setp.neu.f32", "#d0=!(#f1==#f2);" },
    .{ "setp.equ.f32", "#d0=!(#f1<#f2||#f1>#f2);" },
    .{ "setp.ltu.f32", "#d0=!(#f1>=#f2);" },
    .{ "setp.leu.f32", "#d0=!(#f1>#f2);" },
    .{ "setp.gtu.f32", "#d0=!(#f1<=#f2);" },
    .{ "setp.geu.f32", "#d0=!(#f1<#f2);" },
    .{ "setp.num.f32", "#d0=!(isnan(#f1)||isnan(#f2));" },
    .{ "setp.equ.f16", "#d0=!(#h1<#h2||#h1>#h2);" },
    .{ "setp.neu.f16", "#d0=!(#h1==#h2);" },
    .{ "setp.lt.f64", "#d0=dlt(#l1,#l2);" },
    .{ "setp.gt.f64", "#d0=dlt(#l2,#l1);" },
    .{ "bar.sync", "threadgroup_barrier(mem_flags::mem_device|mem_flags::mem_threadgroup);" },
    .{ "shfl.sync.bfly.b32", "#d0=simd_shuffle(#u1,ushort(lane^#u2));" },
};

/// What the rules use.
const prelude =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\#define F as_type<float>
    \\#define U as_type<uint>
    \\#define H as_type<half>
    \\#define W as_type<ushort>
    \\#define S as_type<int>
    \\struct Launch { ulong constants; ulong spill; uint first; uint unused; };
    \\static inline uint shl(uint a, uint n) { return n > 31 ? 0 : a << n; }
    \\static inline uint shr(uint a, uint n) { return n > 31 ? 0 : a >> n; }
    \\static inline ulong shl(ulong a, uint n) { return n > 63 ? 0 : a << n; }
    \\static inline ulong shr(ulong a, uint n) { return n > 63 ? 0 : a >> n; }
    \\static inline uint bfe(uint a, uint at, uint n) { return n == 0 ? 0 : n > 31 ? shr(a, at) : shr(a, at) & ((1u << n) - 1); }
    \\static inline uint prmt1(ulong x, uint m) { uint b = uint(x >> ((m & 7) * 8)) & 255; return (m & 8) ? ((b & 128) ? 255u : 0u) : b; }
    \\static inline uint prmt(uint a, uint b, uint m) { ulong x = (ulong(b) << 32) | a; return prmt1(x, m) | prmt1(x, m >> 4) << 8 | prmt1(x, m >> 8) << 16 | prmt1(x, m >> 12) << 24; }
    \\static inline uint dp4uu(uint a, uint b) { uint4 x = uint4(as_type<uchar4>(a)) * uint4(as_type<uchar4>(b)); return x.x + x.y + x.z + x.w; }
    \\static inline uint dp4us(uint a, uint b) { int4 x = int4(as_type<uchar4>(a)) * int4(as_type<char4>(b)); return uint(x.x + x.y + x.z + x.w); }
    \\
;

/// The tensor cores' product. Lane 4i+j holds of a (16 rows of 16) rows i and
/// i+8 at columns 2j, 2j+1, 2j+8, 2j+9; of b (16 rows of 8) column i at rows
/// 2j, 2j+1, 2j+8, 2j+9; of c rows i and i+8 at columns 2j, 2j+1.
const tensor_prelude =
    \\template <bool brain> static inline float2 wide(uint x) { return brain ? as_type<float2>(uint2(x << 16, x & 0xffff0000u)) : float2(as_type<half2>(x)); }
    \\template <bool brain> static inline float4 mma(uint4 a, uint2 b, float4 c, uint lane) {
    \\  uint i = lane & ~3u, j = lane & 3u;
    \\  for (uint k = 0; k < 4; k++) {
    \\    uint4 x = simd_shuffle(a, ushort(i + k));
    \\    uint2 l = simd_shuffle(b, ushort(j * 8 + k)), r = simd_shuffle(b, ushort(j * 8 + 4 + k));
    \\    float2 l0 = wide<brain>(l.x), l1 = wide<brain>(l.y), r0 = wide<brain>(r.x), r1 = wide<brain>(r.y);
    \\    float2 x0 = wide<brain>(x.x), x1 = wide<brain>(x.y), x2 = wide<brain>(x.z), x3 = wide<brain>(x.w);
    \\    c += float4(dot(x0, l0) + dot(x2, l1), dot(x0, r0) + dot(x2, r1), dot(x1, l0) + dot(x3, l1), dot(x1, r0) + dot(x3, r1));
    \\  }
    \\  return c;
    \\}
    \\
;

/// Numbers of 64 bits with a point, in whole numbers, to the nearest, ties to
/// even. Those below the smallest normal one are 0.
const double_prelude =
    \\constant ulong d_low = 0xffffffffffffful;
    \\static inline ulong dpack(ulong s, int e, ulong m) {
    \\  uint r = uint(m & 1023); m >>= 10;
    \\  if (r > 512 || (r == 512 && (m & 1))) m++;
    \\  if (m >> 53) { m >>= 1; e++; }
    \\  if (e <= 0) return s;
    \\  if (e >= 2047) return s | 0x7ff0000000000000ul;
    \\  return s | (ulong(e) << 52) | (m & d_low);
    \\}
    \\static inline int dexp(ulong a) { return int((a >> 52) & 2047); }
    \\static inline ulong dman(ulong a) { return (a & d_low) | (1ul << 52); }
    \\static inline bool dbad(ulong a) { return dexp(a) == 2047; }
    \\static inline ulong dmul(ulong a, ulong b) {
    \\  ulong s = (a ^ b) & 0x8000000000000000ul;
    \\  if (dbad(a) || dbad(b)) return (dexp(a) == 0 || dexp(b) == 0 || (dbad(a) && (a & d_low)) || (dbad(b) && (b & d_low))) ? 0x7ff8000000000000ul : s | 0x7ff0000000000000ul;
    \\  if (dexp(a) == 0 || dexp(b) == 0) return s;
    \\  ulong x = dman(a) << 10, y = dman(b) << 11;
    \\  ulong xl = x & 0xfffffffful, xh = x >> 32, yl = y & 0xfffffffful, yh = y >> 32;
    \\  ulong ll = xl * yl, lh = xl * yh, hl = xh * yl;
    \\  ulong mid = (ll >> 32) + (lh & 0xfffffffful) + (hl & 0xfffffffful);
    \\  ulong hi = xh * yh + (lh >> 32) + (hl >> 32) + (mid >> 32), lo = (mid << 32) | (ll & 0xfffffffful);
    \\  int e = dexp(a) + dexp(b) - 1022;
    \\  if (!(hi >> 62)) { hi = (hi << 1) | (lo >> 63); lo <<= 1; e--; }
    \\  return dpack(s, e, hi | ulong(lo != 0));
    \\}
    \\static inline ulong dadd(ulong a, ulong b) {
    \\  if ((a << 1) < (b << 1)) { ulong t = a; a = b; b = t; }
    \\  if (dbad(a)) return (dbad(b) && (a ^ b) >> 63) ? 0x7ff8000000000000ul : a;
    \\  if (dexp(b) == 0) return dexp(a) == 0 ? (a & b & 0x8000000000000000ul) : a;
    \\  ulong s = a & 0x8000000000000000ul, x = dman(a) << 10, y = dman(b) << 10;
    \\  int e = dexp(a), d = e - dexp(b);
    \\  if (d > 62) y = 1; else if (d > 0) y = (y >> d) | ulong((y & ((1ul << d) - 1)) != 0);
    \\  if (!((a ^ b) >> 63)) { x += y; if (x >> 63) { x = (x >> 1) | (x & 1); e++; } return dpack(s, e, x); }
    \\  x -= y;
    \\  if (x == 0) return 0;
    \\  int n = int(clz(x)) - 1;
    \\  return dpack(s, e - n, x << n);
    \\}
    \\static inline ulong ddiv(ulong a, ulong b) {
    \\  ulong s = (a ^ b) & 0x8000000000000000ul;
    \\  if (dbad(a) || dbad(b)) return dbad(a) && !dbad(b) && !(a & d_low) ? s | 0x7ff0000000000000ul : dbad(b) && !dbad(a) && !(b & d_low) ? s : 0x7ff8000000000000ul;
    \\  if (dexp(b) == 0) return dexp(a) == 0 ? 0x7ff8000000000000ul : s | 0x7ff0000000000000ul;
    \\  if (dexp(a) == 0) return s;
    \\  ulong x = dman(a), y = dman(b), q = 0;
    \\  int e = dexp(a) - dexp(b) + 1023;
    \\  if (x < y) { x <<= 1; e--; }
    \\  for (int i = 0; i < 63; i++) { q <<= 1; if (x >= y) { x -= y; q |= 1; } x <<= 1; }
    \\  return dpack(s, e, q | ulong(x != 0));
    \\}
    \\static inline ulong dfromu(ulong a) { if (a == 0) return 0; int n = int(clz(a)); return dpack(0, 1086 - n, ((a << n) >> 1) | ((a << n) & 1)); }
    \\static inline ulong dfroms(int a) { return a < 0 ? dfromu(ulong(-long(a))) | 0x8000000000000000ul : dfromu(ulong(a)); }
    \\static inline ulong dfromf(uint a) {
    \\  ulong s = ulong(a >> 31) << 63; uint e = (a >> 23) & 255; ulong m = ulong(a & 0x7fffff) << 29;
    \\  return e == 0 ? s : e == 255 ? s | 0x7ff0000000000000ul | m : s | (ulong(e + 896) << 52) | m;
    \\}
    \\static inline uint dtof(ulong a) {
    \\  uint s = uint(a >> 63) << 31; int e = dexp(a) - 896;
    \\  if (dbad(a)) return s | 0x7f800000u | ((a & d_low) ? 0x400000u : 0u);
    \\  if (e <= 0) return s;
    \\  ulong m = dman(a); uint r = uint(m & 0x1fffffff), v = uint(m >> 29);
    \\  if (r > 0x10000000u || (r == 0x10000000u && (v & 1))) v++;
    \\  if (v >> 24) { v >>= 1; e++; }
    \\  return e >= 255 ? s | 0x7f800000u : s | (uint(e) << 23) | (v & 0x7fffffu);
    \\}
    \\static inline bool dlt(ulong a, ulong b) {
    \\  if ((a << 1) > 0xffe0000000000000ul || (b << 1) > 0xffe0000000000000ul) return false;
    \\  if (((a | b) << 1) == 0) return false;
    \\  if ((a ^ b) >> 63) return a >> 63;
    \\  return (a >> 63) ? a > b : a < b;
    \\}
    \\static inline ulong dsqrt(ulong a) {
    \\  if (dexp(a) == 0) return a & 0x8000000000000000ul;
    \\  if (a >> 63) return 0x7ff8000000000000ul;
    \\  if (dbad(a)) return a;
    \\  int k = (dexp(a) - 1023) & ~1;
    \\  ulong m = a - (ulong(long(k)) << 52);
    \\  ulong x = dfromf(as_type<uint>(sqrt(as_type<float>(dtof(m)))));
    \\  for (int i = 0; i < 3; i++) x = dmul(0x3fe0000000000000ul, dadd(x, ddiv(m, x)));
    \\  return x + (ulong(long(k / 2)) << 52);
    \\}
    \\
;

// ── Reading and writing ─────────────────────────────────────────────────────

const Instruction = struct { op: []const u8, args: []const u8 };
const End = union(enum) {
    leave,
    jump: u16,
    /// To `yes` if the predicate holds (or not, with `not`), else to `no`.
    fork: struct { by: []const u8, not: bool, yes: u16, no: u16 },
    /// To one of `tables[from..][0..count]`.
    many: struct { by: []const u8, from: u16, count: u16 },
};
const Block = struct {
    first: u32 = 0,
    count: u32 = 0,
    end: End = .leave,
    /// Its place when every block comes after those that lead to it (but for
    /// loops); `none` if nothing leads to it.
    order: u16 = none,
    above: u16 = none,
    /// Ways here that are no loop's.
    ways: u16 = 0,
    loop: bool = false,
    /// The blocks right below it in the dominator tree, as a list.
    child: u16 = none,
    next: u16 = none,
};
const none = std.math.maxInt(u16);
const Label = struct { name: []const u8, block: u16 };
const Table = struct { name: []const u8, from: u16, count: u16 };
const Place = struct { name: []const u8, at: u32 };
/// A loop or a block of the result that is being written.
const Around = struct { block: u16, loop: bool, aimed: bool = false, crossed: bool = false };

pub const Work = struct {
    instructions: [24576]Instruction = undefined,
    blocks: [4096]Block = undefined,
    labels: [4096]Label = undefined,
    sorted: [4096]u16 = undefined,
    tables: [1024][]const u8 = undefined,
    targets: [1024]u16 = undefined,
    lists: [32]Table = undefined,
    places: [32]Place = undefined,
    around: [512]Around = undefined,
    n: Counts = .{},
    out: []u8 = &.{},
    len: usize = 0,
    /// What was not known.
    trouble: []const u8 = "",
    spills: bool = false,
    constants_used: bool = false,
    entry: []const u8 = "",
    offsets: [64]u16 = undefined,
    /// The deepest nesting so far, for who looks at the result.
    deepest: usize = 0,

    const Counts = struct { instructions: usize = 0, blocks: usize = 0, labels: usize = 0, sorted: usize = 0, tables: usize = 0, lists: usize = 0, places: usize = 0, around: usize = 0, constants: usize = 0 };

    fn add(w: *Work, comptime format: []const u8, args: anytype) Error!void {
        const made = std.fmt.bufPrint(w.out[w.len..], format, args) catch return error.Full;
        w.len += made.len;
    }
    fn unknown(w: *Work, what: []const u8) Error {
        w.trouble = what[0..@min(what.len, 200)];
        return error.Unknown;
    }

    /// Writes the kernel `entry` of `module` as Metal into `out`.
    pub fn translate(w: *Work, module: []const u8, entry: Entry, out: []u8) Error!Made {
        w.n = .{};
        w.out = out;
        w.len = 0;
        w.trouble = "";
        w.constants_used = false;
        w.entry = entry.name;
        w.deepest = 0;
        var made: Made = undefined;
        var registers: [4]u32 = @splat(0);
        var local: u32 = 0;
        made.shared = 0;
        var it: Constants = .{ .rest = head(module) };
        while (try it.next()) |c| try w.place(c.name, @intCast(c.at));
        w.n.constants = w.n.places;

        const body = try w.parameters(entry.text, &made);
        try w.read(body, &registers, &local, &made.shared);
        w.spills = made.shared > shared_most;
        try w.shape();

        try w.add("{s}", .{prelude});
        const text = entry.text;
        const tensor = std.mem.find(u8, text, "mma.sync") != null;
        if (tensor) try w.add("{s}", .{tensor_prelude});
        if (std.mem.find(u8, text, ".f64") != null) try w.add("{s}", .{double_prelude});
        try w.add("kernel void run(constant uchar* params [[buffer(0)]], constant Launch& launch [[buffer(1)]], {s}uint tid [[thread_position_in_threadgroup]], uint inner [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]]) {{\n", .{if (made.shared > 0 and !w.spills) "threadgroup uchar* shared [[threadgroup(0)]], " else ""});
        try w.add("uint group = inner + launch.first; uint go = 0;\n", .{});
        if (w.spills) try w.add("device uchar* shared = (device uchar*)(launch.spill + ulong(inner) * {d}ul);\n", .{made.shared});
        if (local > 0) try w.add("uint4 local_room[{d}]; thread uchar* local = (thread uchar*)local_room;\n", .{(local + 15) / 16});
        for (registers, [_][]const u8{ "bool p", "uint r", "ulong rd", "ushort rs" }) |count, kind| {
            const space = std.mem.findScalar(u8, kind, ' ').?;
            for (1..@max(1, count)) |i| {
                if (i % 32 == 1) try w.add("{s}{s} ", .{ if (i > 1) ";\n" else "", kind[0..space] }) else try w.add(",", .{});
                try w.add("{s}{d}", .{ kind[space + 1 ..], i });
            }
            if (count > 1) try w.add(";\n", .{});
        }
        try w.tree(0);
        try w.add("}}\n", .{});
        made.text = out[0..w.len];
        made.spills = w.spills;
        made.constants = w.constants_used;
        return made;
    }

    fn place(w: *Work, name: []const u8, at: u32) Error!void {
        if (w.n.places == w.places.len) return error.Full;
        w.places[w.n.places] = .{ .name = name, .at = at };
        w.n.places += 1;
    }

    /// Reads "(.param .u64 a, ...)" and returns what stands between the braces.
    fn parameters(w: *Work, text: []const u8, made: *Made) Error![]const u8 {
        const close = std.mem.findScalar(u8, text, ')') orelse return w.unknown(text);
        var list = std.mem.splitScalar(u8, text[1..close], ',');
        var at: usize = 0;
        made.params = 0;
        while (list.next()) |one| {
            const p = std.mem.trim(u8, one, " \t\r\n");
            if (p.len == 0) continue;
            const size: usize = if (std.mem.startsWith(u8, p, ".param .u64") or std.mem.startsWith(u8, p, ".param .b64")) 8 else if (std.mem.startsWith(u8, p, ".param .u32") or std.mem.startsWith(u8, p, ".param .f32") or std.mem.startsWith(u8, p, ".param .b32")) 4 else return w.unknown(p);
            if (made.params == made.offsets.len) return error.Full;
            at = std.mem.alignForward(usize, at, size);
            made.offsets[made.params] = @intCast(at);
            made.sizes[made.params] = @intCast(size);
            made.params += 1;
            at += size;
        }
        made.param_bytes = @intCast(at);
        w.offsets = made.offsets;
        const open = std.mem.findScalarPos(u8, text, close, '{') orelse return w.unknown(text);
        const end = std.mem.findScalarLast(u8, text, '}') orelse return w.unknown(text);
        if (end < open) return w.unknown(text);
        return text[open + 1 .. end];
    }

    fn fresh(w: *Work) Error!u16 {
        if (w.n.blocks == w.blocks.len) return error.Full;
        w.blocks[w.n.blocks] = .{ .first = @intCast(w.n.instructions) };
        w.n.blocks += 1;
        return @intCast(w.n.blocks - 1);
    }

    fn read(w: *Work, body: []const u8, registers: *[4]u32, local: *u32, shared: *u32) Error!void {
        // First the lines, with the names of labels where they lead to.
        var at: usize = 0;
        var now = try w.fresh();
        var open = true; // the block `now` has no end yet
        while (true) {
            while (at < body.len and std.mem.findScalar(u8, " \t\r\n", body[at]) != null) at += 1;
            if (at == body.len) break;
            if (std.mem.startsWith(u8, body[at..], "//")) {
                at = std.mem.findScalarPos(u8, body, at, '\n') orelse body.len;
                continue;
            }
            // "{ .reg .b16 tmp; ... }": a name of its own for one line.
            if (body[at] == '{' or body[at] == '}') {
                at += 1;
                continue;
            }
            if (body[at] == '$') {
                const colon = std.mem.findScalarPos(u8, body, at, ':') orelse return w.unknown(body[at..]);
                const name = body[at..colon];
                at = colon + 1;
                const rest = std.mem.trimStart(u8, body[at..], " \t\r\n");
                if (std.mem.startsWith(u8, rest, ".branchtargets")) {
                    const end = std.mem.findScalarPos(u8, body, at, ';') orelse return w.unknown(name);
                    const word = std.mem.findPos(u8, body, at, ".branchtargets").? + ".branchtargets".len;
                    var targets = std.mem.splitScalar(u8, body[word..end], ',');
                    if (w.n.lists == w.lists.len) return error.Full;
                    const from = w.n.tables;
                    while (targets.next()) |t| {
                        if (w.n.tables == w.tables.len) return error.Full;
                        w.tables[w.n.tables] = std.mem.trim(u8, t, " \t\r\n");
                        w.n.tables += 1;
                    }
                    w.lists[w.n.lists] = .{ .name = name, .from = @intCast(from), .count = @intCast(w.n.tables - from) };
                    w.n.lists += 1;
                    at = end + 1;
                    continue;
                }
                const block = try w.fresh();
                if (open) w.blocks[now].end = .{ .jump = block };
                now = block;
                open = true;
                if (w.n.labels == w.labels.len) return error.Full;
                w.labels[w.n.labels] = .{ .name = name, .block = now };
                w.n.labels += 1;
                continue;
            }
            const end = std.mem.findScalarPos(u8, body, at, ';') orelse return w.unknown(body[at..]);
            const line = std.mem.trim(u8, body[at..end], " \t\r\n");
            at = end + 1;
            if (line.len == 0) continue;
            if (line[0] == '.') {
                try w.directive(line, registers, local, shared);
                continue;
            }
            if (!open) {
                // What follows a jump without a label is never reached.
                now = try w.fresh();
                open = true;
            }
            var rest = line;
            var by: []const u8 = "";
            var not = false;
            if (rest[0] == '@') {
                const space = std.mem.findAny(u8, rest, " \t") orelse return w.unknown(line);
                not = rest[1] == '!';
                by = rest[if (not) 2 else 1..space];
                rest = std.mem.trimStart(u8, rest[space..], " \t");
            }
            const space = std.mem.findAny(u8, rest, " \t") orelse rest.len;
            const op = rest[0..space];
            const args = std.mem.trim(u8, rest[space..], " \t");
            if (std.mem.eql(u8, op, "bra") or std.mem.eql(u8, op, "bra.uni") or std.mem.eql(u8, op, "brx.idx")) {
                // (the names become blocks below, when all are known)
                if (w.n.tables + 1 > w.tables.len) return error.Full;
                if (op[2] == 'x') {
                    const comma = std.mem.findScalar(u8, args, ',') orelse return w.unknown(line);
                    w.blocks[now].end = .{ .many = .{ .by = args[0..comma], .from = none, .count = 0 } };
                    w.instructions[w.n.instructions] = .{ .op = "", .args = std.mem.trim(u8, args[comma + 1 ..], " \t") };
                    w.n.instructions += 1;
                    open = false;
                    continue;
                }
                if (w.n.instructions == w.instructions.len) return error.Full;
                w.instructions[w.n.instructions] = .{ .op = "", .args = args };
                w.n.instructions += 1;
                if (by.len == 0) {
                    w.blocks[now].end = .{ .jump = none };
                    open = false;
                } else {
                    const next = try w.fresh();
                    w.blocks[now].end = .{ .fork = .{ .by = by, .not = not, .yes = none, .no = next } };
                    now = next;
                }
                continue;
            }
            if (by.len > 0) return w.unknown(line);
            if (std.mem.eql(u8, op, "ret")) {
                w.blocks[now].end = .leave;
                open = false;
                continue;
            }
            if (w.n.instructions == w.instructions.len) return error.Full;
            w.instructions[w.n.instructions] = .{ .op = op, .args = args };
            w.n.instructions += 1;
            w.blocks[now].count += 1;
        }
        // Now that every label has its block: the line behind a block's own
        // (with no name) says where it goes.
        for (w.blocks[0..w.n.blocks]) |*b| {
            const to = b.first + b.count;
            switch (b.end) {
                .leave => {},
                .jump => |*j| if (j.* == none) {
                    j.* = try w.find(w.instructions[to].args);
                },
                .fork => |*f| f.yes = try w.find(w.instructions[to].args),
                .many => |*m| {
                    const name = w.instructions[to].args;
                    const list = for (w.lists[0..w.n.lists]) |l| {
                        if (std.mem.eql(u8, l.name, name)) break l;
                    } else return w.unknown(name);
                    m.from = list.from;
                    m.count = list.count;
                    for (w.tables[list.from..][0..list.count], w.targets[list.from..][0..list.count]) |t, *x| x.* = try w.find(t);
                },
            }
        }
    }
    fn find(w: *Work, name: []const u8) Error!u16 {
        for (w.labels[0..w.n.labels]) |l| if (std.mem.eql(u8, l.name, name)) return l.block;
        return w.unknown(name);
    }

    fn directive(w: *Work, line: []const u8, registers: *[4]u32, local: *u32, shared: *u32) Error!void {
        if (std.mem.startsWith(u8, line, ".pragma")) return;
        if (std.mem.startsWith(u8, line, ".reg")) {
            if (std.mem.endsWith(u8, line, " tmp")) return;
            const percent = std.mem.findScalar(u8, line, '%') orelse return w.unknown(line);
            const name = line[percent + 1 ..];
            if (std.mem.eql(u8, name, "SP") or std.mem.eql(u8, name, "SPL")) return;
            const left = std.mem.findScalar(u8, name, '<') orelse return w.unknown(line);
            const right = std.mem.findScalar(u8, name, '>') orelse return w.unknown(line);
            const count = std.fmt.parseInt(u32, name[left + 1 .. right], 10) catch return w.unknown(line);
            const kinds = [_][]const u8{ "p", "r", "rd", "rs" };
            for (kinds, registers) |k, *n| if (std.mem.eql(u8, k, name[0..left])) {
                n.* = count;
                return;
            };
            return w.unknown(line);
        }
        const is_local = std.mem.startsWith(u8, line, ".local");
        if (!is_local and !std.mem.startsWith(u8, line, ".shared")) return w.unknown(line);
        const kind = std.mem.find(u8, line, ".b8") orelse return w.unknown(line);
        const open = std.mem.findScalarLast(u8, line, '[') orelse return w.unknown(line);
        const bytes = std.fmt.parseInt(u32, line[open + 1 .. line.len - 1], 10) catch return w.unknown(line);
        const room = if (is_local) local else shared;
        room.* = std.mem.alignForward(u32, room.*, 16);
        try w.place(std.mem.trim(u8, line[kind + 3 .. open], " \t"), room.*);
        room.* = std.mem.alignForward(u32, room.* + bytes, 16);
    }

    // ── The shape of the branches ───────────────────────────────────────────

    fn way(w: *const Work, b: *const Block, i: usize) ?u16 {
        return switch (b.end) {
            .leave => null,
            .jump => |j| if (i == 0) j else null,
            .fork => |f| if (i == 0) f.yes else if (i == 1) f.no else null,
            .many => |m| if (i < m.count) w.targets[m.from + i] else null,
        };
    }

    fn shape(w: *Work) Error!void {
        // An order in which each comes after what leads to it.
        const s = struct {
            var stack: [4096]struct { block: u16, next: u16 } = undefined;
            var seen: [4096]bool = undefined;
        };
        @memset(s.seen[0..w.n.blocks], false);
        var depth: usize = 1;
        var left = w.n.blocks;
        s.stack[0] = .{ .block = 0, .next = 0 };
        s.seen[0] = true;
        while (depth > 0) {
            const top = &s.stack[depth - 1];
            if (w.way(&w.blocks[top.block], top.next)) |to| {
                top.next += 1;
                if (!s.seen[to]) {
                    s.seen[to] = true;
                    s.stack[depth] = .{ .block = to, .next = 0 };
                    depth += 1;
                }
            } else {
                left -= 1;
                w.sorted[left] = top.block;
                depth -= 1;
            }
        }
        w.n.sorted = w.n.blocks - left;
        std.mem.copyForwards(u16, w.sorted[0..w.n.sorted], w.sorted[left..w.n.blocks]);
        const sorted = w.sorted[0..w.n.sorted];
        for (sorted, 0..) |b, i| w.blocks[b].order = @intCast(i);

        // Dominators, as Cooper, Harvey and Kennedy find them: until nothing
        // changes, the meeting point of all that lead here.
        w.blocks[0].above = 0;
        var changed = true;
        while (changed) {
            changed = false;
            // (from a block to those it leads to, in order: the same meeting)
            const meet = struct {
                var of: [4096]u16 = undefined;
            };
            @memset(meet.of[0..w.n.blocks], none);
            for (sorted) |b| {
                if (b != 0) {
                    if (w.blocks[b].above != meet.of[b] and meet.of[b] != none) {
                        w.blocks[b].above = meet.of[b];
                        changed = true;
                    }
                }
                var i: usize = 0;
                while (w.way(&w.blocks[b], i)) |to| : (i += 1) {
                    if (to == 0 or w.blocks[to].order <= w.blocks[b].order) continue;
                    meet.of[to] = if (meet.of[to] == none) b else w.meeting(meet.of[to], b);
                }
            }
        }
        for (sorted) |b| {
            var i: usize = 0;
            while (w.way(&w.blocks[b], i)) |to| : (i += 1) {
                const t = &w.blocks[to];
                if (t.order > w.blocks[b].order) {
                    t.ways += 1;
                    continue;
                }
                // A loop must have one way in.
                t.loop = true;
                var x = b;
                while (x != to) {
                    if (x == 0) return w.unknown("a loop with two ways in");
                    x = w.blocks[x].above;
                }
            }
        }
        // Children with the last of them first.
        for (sorted) |b| if (b != 0) {
            const above = &w.blocks[w.blocks[b].above];
            w.blocks[b].next = above.child;
            above.child = b;
        };
    }
    fn meeting(w: *const Work, one: u16, other: u16) u16 {
        var a = one;
        var b = other;
        while (a != b) {
            while (w.blocks[a].order > w.blocks[b].order) a = w.blocks[a].above;
            while (w.blocks[b].order > w.blocks[a].order) b = w.blocks[b].above;
        }
        return a;
    }

    /// Everything that only `b` leads to. No way falls out at its end.
    fn tree(w: *Work, b: u16) Error!void {
        const block = &w.blocks[b];
        if (!block.loop) return w.within(b, block.child);
        try w.enter(.{ .block = b, .loop = true });
        try w.add("while (true) {{\n", .{});
        try w.within(b, block.child);
        try w.add("}}\n", .{});
        try w.behind();
    }
    fn enter(w: *Work, a: Around) Error!void {
        if (w.n.around == w.around.len) return error.Full;
        w.around[w.n.around] = a;
        w.n.around += 1;
        w.deepest = @max(w.deepest, w.n.around);
    }
    /// What stands behind a loop or block: whether to go on leaving.
    fn behind(w: *Work) Error!void {
        w.n.around -= 1;
        const f = w.around[w.n.around];
        if (f.aimed and !f.crossed) return w.add("go = 0;\n", .{});
        if (!f.crossed) return;
        const g = &w.around[w.n.around - 1];
        if (f.aimed) try w.add("if (go == {d}) go = 0; else ", .{w.n.around + 1});
        try w.add("if (go != 0) {{ ", .{});
        if (g.loop) try w.add("if (go == {d}) {{ go = 0; continue; }} ", .{w.n.around});
        try w.add("break; }}\n", .{});
    }
    /// The block and what its ways lead to; `child` and those after it that
    /// several ways lead to come behind, each where a `break` ends.
    fn within(w: *Work, b: u16, child: u16) Error!void {
        var c = child;
        while (c != none and w.blocks[c].ways < 2) c = w.blocks[c].next;
        if (c != none) {
            try w.enter(.{ .block = c, .loop = false });
            try w.add("do {{\n", .{});
            try w.within(b, w.blocks[c].next);
            try w.add("}} while (false);\n", .{});
            try w.behind();
            return w.tree(c);
        }
        const block = w.blocks[b];
        for (w.instructions[block.first..][0..block.count]) |i| try w.instruction(i);
        switch (block.end) {
            .leave => try w.add("return;\n", .{}),
            .jump => |to| try w.go(b, to),
            .fork => |f| {
                if (f.yes == f.no) return w.go(b, f.yes);
                // The one that only leaves stands in the braces.
                const swap = !w.leaves(b, f.yes) and w.leaves(b, f.no);
                try w.add("if ({s}{s}) {{\n", .{ if (f.not != swap) "!" else "", f.by[1..] });
                try w.go(b, if (swap) f.no else f.yes);
                try w.add("}}\n", .{});
                try w.go(b, if (swap) f.yes else f.no);
            },
            .many => |m| {
                for (w.targets[m.from..][0..m.count], 0..) |to, i| {
                    if (i + 1 < m.count) {
                        // (two numbers may lead to one place)
                        if (!w.leaves(b, to) and std.mem.countScalar(u16, w.targets[m.from..][0..m.count], to) > 1) return w.unknown("a table that names a place twice");
                        try w.add("if ({s} == {d}u) {{\n", .{ m.by[1..], i });
                        try w.go(b, to);
                        try w.add("}}\n", .{});
                    } else try w.go(b, to);
                }
            },
        }
    }
    fn leaves(w: *const Work, from: u16, to: u16) bool {
        const t = &w.blocks[to];
        return t.order <= w.blocks[from].order or t.ways >= 2;
    }
    fn go(w: *Work, from: u16, to: u16) Error!void {
        if (!w.leaves(from, to)) return w.tree(to);
        const back = w.blocks[to].order <= w.blocks[from].order;
        var i = w.n.around;
        while (i > 0) {
            i -= 1;
            const a = &w.around[i];
            if (a.block != to or a.loop != back) continue;
            if (i + 1 == w.n.around) return w.add("{s};\n", .{if (back) "continue" else "break"});
            a.aimed = true;
            for (w.around[i + 1 .. w.n.around]) |*x| x.crossed = true;
            return w.add("go = {d}; break;\n", .{i + 1});
        }
        return w.unknown("a way that leads nowhere");
    }

    // ── One instruction ─────────────────────────────────────────────────────

    fn instruction(w: *Work, i: Instruction) Error!void {
        var args: [16][]const u8 = undefined;
        var n: usize = 0;
        var parts = std.mem.splitScalar(u8, i.args, ',');
        while (parts.next()) |p| {
            const x = std.mem.trim(u8, p, " \t{}[]");
            if (x.len == 0) continue;
            if (n == args.len) return error.Full;
            args[n] = x;
            n += 1;
        }
        const a = args[0..n];
        // Where a thread's own memory begins is 0 by definition (`operand`).
        if (n == 2 and (std.mem.eql(u8, a[0], "%SPL") or std.mem.eql(u8, a[0], "%SP"))) return;
        // The halves of 32 bits apart, or put together.
        if (std.mem.eql(u8, i.op, "mov.b64") and n == 3 and i.args[0] == '{') {
            for (a[0..2], [_]u8{ 0, 32 }) |x, by| if (!std.mem.eql(u8, x, "tmp")) {
                try w.operand('d', x, i);
                try w.add("=uint(", .{});
                try w.operand('l', a[2], i);
                try w.add(">>{d}); ", .{by});
            };
            return w.add("\n", .{});
        }
        if (std.mem.eql(u8, i.op, "mov.b32") and n == 3) {
            if (i.args[0] == '{') {
                for (a[0..2], [_]u8{ 0, 16 }) |x, by| if (!std.mem.eql(u8, x, "tmp")) {
                    try w.operand('d', x, i);
                    try w.add("=ushort(", .{});
                    try w.operand('u', a[2], i);
                    try w.add(">>{d}); ", .{by});
                };
                return w.add("\n", .{});
            }
            return w.rule("#d0=uint(#w1)|uint(#w2)<<16;", a, i);
        }
        for (rules) |r| if (std.mem.eql(u8, r[0], i.op)) return w.rule(r[1], a, i);
        if (std.mem.startsWith(u8, i.op, "ld.") or std.mem.startsWith(u8, i.op, "st.")) return w.memory(i, a);
        if (std.mem.startsWith(u8, i.op, "mma.sync.aligned.m16n8k16.row.col.f32.")) {
            if (a.len != 14) return w.unknown(i.op);
            const kind = if (std.mem.endsWith(u8, i.op, ".bf16.bf16.f32")) "true" else if (std.mem.endsWith(u8, i.op, ".f16.f16.f32")) "false" else return w.unknown(i.op);
            try w.add("{{ uint4 a = uint4(", .{});
            for (a[4..8], 0..) |x, k| {
                if (k > 0) try w.add(",", .{});
                try w.operand('u', x, i);
            }
            try w.add("); uint2 b = uint2(", .{});
            try w.operand('u', a[8], i);
            try w.add(",", .{});
            try w.operand('u', a[9], i);
            try w.add("); float4 c = float4(", .{});
            for (a[10..14], 0..) |x, k| {
                if (k > 0) try w.add(",", .{});
                try w.operand('f', x, i);
            }
            try w.add("); c = mma<{s}>(a, b, c, lane); ", .{kind});
            for (a[0..4], "xyzw") |x, k| {
                try w.operand('d', x, i);
                try w.add(" = U(c.{c}); ", .{k});
            }
            return w.add("}}\n", .{});
        }
        return w.unknown(i.op);
    }

    fn rule(w: *Work, text: []const u8, a: []const []const u8, i: Instruction) Error!void {
        var k: usize = 0;
        while (k < text.len) : (k += 1) {
            if (text[k] != '#') {
                if (w.len == w.out.len) return error.Full;
                w.out[w.len] = text[k];
                w.len += 1;
                continue;
            }
            const which = text[k + 2] - '0';
            if (which >= a.len) return w.unknown(i.op);
            try w.operand(text[k + 1], a[which], i);
            k += 2;
        }
        try w.add("\n", .{});
    }

    fn operand(w: *Work, kind: u8, x: []const u8, i: Instruction) Error!void {
        switch (kind) {
            'f' => try w.add("F(", .{}),
            'h' => try w.add("H(", .{}),
            's' => try w.add("S(", .{}),
            else => {},
        }
        if (x[0] == '%') {
            if (std.mem.eql(u8, x, "%tid.x")) {
                try w.add("tid", .{});
            } else if (std.mem.eql(u8, x, "%ctaid.x")) {
                try w.add("group", .{});
            } else if (std.mem.eql(u8, x, "%SP") or std.mem.eql(u8, x, "%SPL")) {
                try w.add("0ul", .{});
            } else {
                // A register of this width, or the text would mean another thing.
                const name = x[1..];
                const class: u8 = if (name[0] == 'p') 'p' else if (std.mem.startsWith(u8, name, "rd")) 'l' else if (std.mem.startsWith(u8, name, "rs")) 'w' else if (name[0] == 'r') 'u' else return w.unknown(x);
                const wanted: u8 = switch (kind) {
                    'f', 's', 'u' => 'u',
                    'h', 'w' => 'w',
                    'd' => class,
                    else => kind,
                };
                for (name[@min(name.len, @as(usize, if (class == 'l' or class == 'w') 2 else 1))..]) |c| if (!std.ascii.isDigit(c)) return w.unknown(x);
                if (class != wanted) return w.unknown(i.op);
                try w.add("{s}", .{name});
            }
        } else if (x[0] == '-' or std.ascii.isDigit(x[0])) {
            const v = number(x) orelse return w.unknown(x);
            switch (kind) {
                'f', 's', 'u' => try w.add("0x{x}u", .{@as(u32, @truncate(v))}),
                'h', 'w' => try w.add("ushort(0x{x})", .{@as(u16, @truncate(v))}),
                'l' => try w.add("0x{x}ul", .{v}),
                else => return w.unknown(x),
            }
        } else {
            if (kind != 'l') return w.unknown(x);
            try w.symbol(x);
        }
        switch (kind) {
            'f', 'h', 's' => try w.add(")", .{}),
            else => {},
        }
    }
    /// Where a name lies: in the shared or local memory a number from 0, a
    /// constant's an address.
    fn symbol(w: *Work, name: []const u8) Error!void {
        for (w.places[0..w.n.places], 0..) |p, i| if (std.mem.eql(u8, p.name, name)) {
            if (i >= w.n.constants) return w.add("{d}ul", .{p.at});
            w.constants_used = true;
            return w.add("(launch.constants + {d}ul)", .{p.at});
        };
        const mark = std.mem.findLast(u8, name, "_param_") orelse return w.unknown(name);
        const n = std.fmt.parseInt(u8, name[mark + 7 ..], 10) catch return w.unknown(name);
        if (n >= w.offsets.len) return w.unknown(name);
        return w.add("{d}ul", .{w.offsets[n]});
    }

    /// ld.space[.nc][.v2|.v4].type and st.
    fn memory(w: *Work, i: Instruction, a: []const []const u8) Error!void {
        var words = std.mem.splitScalar(u8, i.op, '.');
        const load = words.next().?[0] == 'l';
        const space = words.next() orelse return w.unknown(i.op);
        var wide: usize = 1;
        var kind: []const u8 = "";
        while (words.next()) |x| {
            if (std.mem.eql(u8, x, "nc")) continue;
            if (std.mem.eql(u8, x, "v2")) wide = 2 else if (std.mem.eql(u8, x, "v4")) wide = 4 else kind = x;
        }
        if (kind.len < 2 or a.len != wide + 1) return w.unknown(i.op);
        const bits = std.fmt.parseInt(u8, kind[1..], 10) catch return w.unknown(i.op);
        const signed = kind[0] == 's';
        const c: []const u8 = switch (bits) {
            8 => if (signed) "char" else "uchar",
            16 => if (signed) "short" else "ushort",
            32 => "uint",
            64 => "ulong",
            else => return w.unknown(i.op),
        };
        const where = if (load) a[wide] else a[0];
        const registers = if (load) a[0..wide] else a[1..];
        const named: []const u8 = if (std.mem.eql(u8, space, "global")) "device" else if (std.mem.eql(u8, space, "shared")) (if (w.spills) "device" else "threadgroup") else if (std.mem.eql(u8, space, "local")) "thread" else if (load and std.mem.eql(u8, space, "param")) "constant" else return w.unknown(i.op);
        const room: []const u8 = if (std.mem.eql(u8, space, "global")) "" else if (std.mem.eql(u8, space, "shared")) "shared + uint" else if (std.mem.eql(u8, space, "local")) "local + uint" else "params + uint";
        const plus = std.mem.findScalar(u8, where, '+');
        const base = where[0 .. plus orelse where.len];
        const by = if (plus) |p| number(where[p + 1 ..]) orelse return w.unknown(where) else 0;

        if (load and wide > 1) try w.add("{{ {s}{d} v = ", .{ c, wide });
        if (load and wide == 1) {
            try w.operand('d', registers[0], i);
            // (a sign goes to the full width of the register)
            try w.add(" = {s}", .{if (signed) "(int)" else ""});
        }
        try w.add("*({s} {s}", .{ named, c });
        if (wide > 1) try w.add("{d}", .{wide});
        try w.add("*)({s}(", .{room});
        try w.operand('l', base, i);
        if (by != 0) try w.add(" + 0x{x}ul", .{by});
        try w.add("))", .{});
        if (load) {
            if (wide == 1) return w.add(";\n", .{});
            try w.add("; ", .{});
            for (registers, "xyzw"[0..wide]) |r, k| {
                try w.operand('d', r, i);
                try w.add(" = v.{c}; ", .{k});
            }
            return w.add("}}\n", .{});
        }
        if (wide == 1) try w.add(" = {s}(", .{c}) else try w.add(" = {s}{d}(", .{ c, wide });
        for (registers, 0..) |r, k| {
            if (k > 0) try w.add(",", .{});
            if (r[0] == '%') try w.operand('d', r, i) else try w.operand(if (bits == 64) 'l' else if (bits == 32) 'u' else 'w', r, i);
        }
        return w.add(");\n", .{});
    }
};

/// A whole number, or the bits of one with a point (0f and 0d).
fn number(x: []const u8) ?u64 {
    if (std.mem.startsWith(u8, x, "0f")) return std.fmt.parseInt(u32, x[2..], 16) catch null;
    if (std.mem.startsWith(u8, x, "0d")) return std.fmt.parseInt(u64, x[2..], 16) catch null;
    const plain = std.mem.trimEnd(u8, x, "U");
    if (std.mem.startsWith(u8, plain, "0x")) return std.fmt.parseInt(u64, plain[2..], 16) catch null;
    if (plain.len > 0 and plain[0] == '-') return @bitCast(std.fmt.parseInt(i64, plain, 10) catch return null);
    return std.fmt.parseInt(u64, plain, 10) catch null;
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;
const Space = struct {
    var work: Work = .{};
    var out: [1 << 21]u8 = undefined;
};

test "a small kernel, line for line" {
    const module =
        \\.version 7.0
        \\.global .align 4 .b8 steps[4] = {1, 2, 3, 255};
        \\.visible .entry twice(
        \\ .param .u64 twice_param_0,
        \\ .param .u32 twice_param_1
        \\)
        \\{
        \\ .reg .pred  %p<3>;
        \\ .reg .b32  %r<5>;
        \\ .reg .b64  %rd<4>;
        \\// %bb.0:
        \\ mov.u32 %r1, %tid.x;
        \\ ld.param.b32  %r2, [twice_param_1];
        \\ setp.ge.u32  %p1, %r1, %r2;
        \\ @%p1 bra  $L__BB0_2;
        \\ ld.param.b64  %rd1, [twice_param_0];
        \\ mul.wide.u32  %rd2, %r1, 4;
        \\ add.s64  %rd3, %rd1, %rd2;
        \\ ld.global.b32  %r3, [%rd3+-4];
        \\ add.rn.f32  %r4, %r3, 0f3F800000;
        \\ st.global.b32  [%rd3], %r4;
        \\$L__BB0_2:
        \\ ret;
        \\}
    ;
    var it: Entries = .{ .rest = module };
    const entry = it.next().?;
    try testing.expectEqualStrings("twice", entry.name);
    try testing.expect(it.next() == null);
    const made = try Space.work.translate(module, entry, &Space.out);
    const from = std.mem.find(u8, made.text, "do {").?;
    try testing.expectEqualStrings(
        \\do {
        \\r1=tid;
        \\r2 = *(constant uint*)(params + uint(8ul));
        \\p1=r1>=r2;
        \\if (p1) {
        \\break;
        \\}
        \\rd1 = *(constant ulong*)(params + uint(0ul));
        \\rd2=ulong(r1)*ulong(0x4u);
        \\rd3=rd1+rd2;
        \\r3 = *(device uint*)((rd3 + 0xfffffffffffffffcul));
        \\r4=U(F(r3)+F(0x3f800000u));
        \\*(device uint*)((rd3)) = uint(r4);
        \\break;
        \\} while (false);
        \\return;
        \\}
        \\
    , made.text[from..]);
    try testing.expectEqual(12, made.param_bytes);
    try testing.expectEqual(0, made.shared);
    var bytes: [16]u8 = undefined;
    try testing.expectEqual(4, try constants(module, &bytes));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 255 }, bytes[0..4]);
}

test "what is not known is an error that names it" {
    const module = ".visible .entry x(\n)\n{\n\tfrobnicate.u32 %r1;\n\tret;\n}\n";
    var it: Entries = .{ .rest = module };
    try testing.expectError(error.Unknown, Space.work.translate(module, it.next().?, &Space.out));
    try testing.expectEqualStrings("frobnicate.u32", Space.work.trouble);
}
