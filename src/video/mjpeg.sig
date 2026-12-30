//! Motion JPEG frames into YUYV 4:2:2, for cameras: baseline JPEG (ITU-T
//! T.81), Huffman coded, 8 bits a sample, grey or YCbCr at any of the usual
//! subsamplings, with or without restart intervals. A USB camera's frame
//! often has no Huffman tables: the ones T.81 gives as typical (K.3) are
//! then meant, and are in place before every frame.
//!
//! The picture goes from coefficients straight to YUYV, never through RGB.
//! JPEG's samples use 0..255; video's use 16..235 (chroma 16..240), which is
//! what programs take YUYV to be. The change is folded into the
//! quantisation tables, so it costs nothing.
//!
//! No heap, no globals: a `Decoder` (about 16 KiB) is the caller's. A frame
//! that ends early or whose codes make no sense is an error, not a crash:
//! the bytes come from a device and over a bus that drops packets. Rows
//! decoded before the damage are in `out` by then, so a caller that wants
//! whole pictures only decodes into a buffer it can throw away.
const std = @import("std");

pub const Error = error{
    /// No start of image, or a segment that contradicts itself.
    NotJpeg,
    /// Progressive, arithmetic, 12 bits, CMYK, odd subsampling.
    Unsupported,
    /// The coded data makes no sense.
    Corrupt,
    /// It ended before the picture did.
    Truncated,
    /// `out` cannot hold it.
    TooLarge,
};

pub const Size = struct { w: u32, h: u32 };

const ZIGZAG = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

// ── The typical Huffman tables (T.81 K.3) ───────────────────────────────────

const Typical = struct { counts: [16]u8, vals: []const u8 };

const DC_VALS = [12]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };
const DC_LUMA = Typical{ .counts = .{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 }, .vals = &DC_VALS };
const DC_CHROMA = Typical{ .counts = .{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 }, .vals = &DC_VALS };
const AC_LUMA = Typical{ .counts = .{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 125 }, .vals = &[162]u8{
    0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07, 0x22, 0x71,
    0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0, 0x24, 0x33, 0x62, 0x72,
    0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x34, 0x35, 0x36, 0x37,
    0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59,
    0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83,
    0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3,
    0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
    0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
    0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa,
} };
const AC_CHROMA = Typical{ .counts = .{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 119 }, .vals = &[162]u8{
    0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71, 0x13, 0x22,
    0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0, 0x15, 0x62, 0x72, 0xd1,
    0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x35, 0x36,
    0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58,
    0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a,
    0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a,
    0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba,
    0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
    0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa,
} };

/// Codes up to this long are found in one look; the rest by length.
const LOOK = 9;

const Huffman = struct {
    /// (code length << 8) | symbol, by the next LOOK bits; 0: a longer code.
    fast: [1 << LOOK]u16 = @splat(0),
    /// For each length: codes below `limit` (left aligned to 16 bits) are of
    /// that length or shorter; the symbol is vals[(code >> ..) + delta].
    limit: [17]u32 = @splat(0),
    delta: [17]i32 = @splat(0),
    vals: [256]u8 = @splat(0),
    count: u16 = 0,

    fn build(h: *Huffman, counts: *const [16]u8, vals: []const u8) bool {
        h.fast = @splat(0);
        h.count = @intCast(vals.len);
        @memcpy(h.vals[0..vals.len], vals);
        var code: u32 = 0;
        var k: u32 = 0;
        for (1..17) |len| {
            const n = counts[len - 1];
            h.delta[len] = @as(i32, @intCast(k)) - @as(i32, @intCast(code));
            // (more codes than this length has left: no such tree)
            if (code + n > @as(u32, 1) << @intCast(len)) return false;
            if (len <= LOOK) {
                for (0..n) |j| {
                    const at = (code + @as(u32, @intCast(j))) << @intCast(LOOK - len);
                    const span = @as(usize, 1) << @intCast(LOOK - len);
                    @memset(h.fast[at..][0..span], (@as(u16, @intCast(len)) << 8) | h.vals[k + j]);
                }
            }
            code += n;
            k += n;
            h.limit[len] = code << @intCast(16 - len);
            code <<= 1;
        }
        return true;
    }

    fn typical(h: *Huffman, t: Typical) void {
        _ = h.build(&t.counts, t.vals);
    }
};

// ── The bits ────────────────────────────────────────────────────────────────

const Bits = struct {
    data: []const u8,
    pos: usize,
    /// The next bits, from the top; `n` of them are good.
    acc: u64 = 0,
    n: u32 = 0,
    /// Zero bits made up since the data ended (or a marker came).
    made: u32 = 0,

    /// At least 48 bits ready.
    inline fn fill(b: *Bits) void {
        if (b.n >= 48) return;
        if (b.pos + 8 <= b.data.len) {
            const v = std.mem.readInt(u64, b.data[b.pos..][0..8], .big);
            // (no byte is 0xFF: nothing stuffed, no marker)
            const inv = ~v;
            if ((inv -% 0x0101010101010101) & v & 0x8080808080808080 == 0) {
                b.acc |= v >> @intCast(b.n);
                const k = (64 - b.n) >> 3;
                b.pos += k;
                b.n += k * 8;
                return;
            }
        }
        b.slow();
    }

    fn slow(b: *Bits) void {
        while (b.n <= 56) {
            var v: u64 = 0;
            if (b.pos < b.data.len) {
                v = b.data[b.pos];
                if (v == 0xff) {
                    if (b.pos + 1 < b.data.len and b.data[b.pos + 1] == 0) {
                        b.pos += 2;
                    } else {
                        // A marker: it stays, the bits run on as zeros.
                        v = 0;
                        b.made += 8;
                    }
                } else b.pos += 1;
            } else b.made += 8;
            // (what the fast path read past `n` is the same bits again)
            b.acc |= v << @intCast(56 - b.n);
            b.n += 8;
        }
    }

    inline fn drop(b: *Bits, k: u32) void {
        b.acc <<= @intCast(k);
        b.n -= k;
    }

    /// `k` bits (1 to 16) as a coefficient's value (T.81 F.2.2.1).
    inline fn value(b: *Bits, k: u32) i32 {
        const v: i32 = @intCast(b.acc >> @intCast(64 - k));
        b.drop(k);
        const half = @as(i32, 1) << @intCast(k - 1);
        return if (v < half) v - 2 * half + 1 else v;
    }

    /// The next symbol, or null when no code matches. 16 bits must be ready.
    inline fn symbol(b: *Bits, h: *const Huffman) ?u8 {
        const f = h.fast[@intCast(b.acc >> (64 - LOOK))];
        if (f != 0) {
            b.drop(f >> 8);
            return @truncate(f);
        }
        return b.long(h);
    }

    fn long(b: *Bits, h: *const Huffman) ?u8 {
        const top: u32 = @intCast(b.acc >> 48);
        var len: u32 = LOOK + 1;
        while (len <= 16) : (len += 1) {
            if (top >= h.limit[len]) continue;
            const at = @as(i32, @intCast(top >> @intCast(16 - len))) + h.delta[len];
            if (at < 0 or at >= h.count) return null;
            b.drop(len);
            return h.vals[@intCast(at)];
        }
        return null;
    }

    /// Bits were used that the data did not have.
    inline fn ranOut(b: *const Bits) bool {
        return b.made > b.n;
    }

    /// Past the next restart marker, whose number must be `want`.
    fn restart(b: *Bits, want: u8) bool {
        b.acc = 0;
        b.n = 0;
        b.made = 0;
        while (b.pos + 1 < b.data.len) : (b.pos += 1) {
            if (b.data[b.pos] != 0xff) continue;
            const m = b.data[b.pos + 1];
            if (m == 0 or m == 0xff) continue;
            if (m != 0xd0 + want) return false;
            b.pos += 2;
            return true;
        }
        return false;
    }
};

// ── The inverse DCT ─────────────────────────────────────────────────────────
// Arai, Agui and Nakajima's: five multiplications for eight samples, the
// rest folded into the quantisation table. In single floats: the x86-64
// baseline has no multiplication of four 32-bit integers.

const F8 = @Vector(8, f32);

/// AAN's factors: 1, then cos(k pi / 16) * sqrt(2).
const AAN = [8]f64{ 1.0, 1.387039845322148, 1.306562964876377, 1.175875602419359, 1.0, 0.785694958387102, 0.541196100146197, 0.275899379282943 };

fn f8(v: f32) F8 {
    return @splat(v);
}

inline fn butterfly(r: *[8]F8) void {
    const root2 = f8(1.414213562);
    const a0 = r[0] + r[4];
    const a1 = r[0] - r[4];
    const a3 = r[2] + r[6];
    const a2 = (r[2] - r[6]) * root2 - a3;
    const e0 = a0 + a3;
    const e3 = a0 - a3;
    const e1 = a1 + a2;
    const e2 = a1 - a2;
    const z13 = r[5] + r[3];
    const z10 = r[5] - r[3];
    const z11 = r[1] + r[7];
    const z12 = r[1] - r[7];
    const o7 = z11 + z13;
    const z5 = (z10 + z12) * f8(1.847759065);
    const o6 = z5 - z10 * f8(2.613125930) - o7;
    const o5 = (z11 - z13) * root2 - o6;
    const o4 = z5 - z12 * f8(1.082392200) - o5;
    r.* = .{ e0 + o7, e1 + o6, e2 + o5, e3 + o4, e3 - o4, e2 - o5, e1 - o6, e0 - o7 };
}

inline fn transpose(r: *[8]F8) void {
    const lo = @Vector(8, i32){ 0, -1, 1, -2, 4, -5, 5, -6 };
    const hi = @Vector(8, i32){ 2, -3, 3, -4, 6, -7, 7, -8 };
    var a: [8]F8 = undefined;
    inline for (0..4) |i| {
        a[2 * i] = @shuffle(f32, r[2 * i], r[2 * i + 1], lo);
        a[2 * i + 1] = @shuffle(f32, r[2 * i], r[2 * i + 1], hi);
    }
    const plo = @Vector(8, i32){ 0, 1, -1, -2, 4, 5, -5, -6 };
    const phi = @Vector(8, i32){ 2, 3, -3, -4, 6, 7, -7, -8 };
    var b: [8]F8 = undefined;
    inline for (.{ 0, 1, 4, 5 }) |i| {
        const at = if (i < 2) i * 2 else (i - 4) * 2 + 4;
        b[at] = @shuffle(f32, a[i], a[i + 2], plo);
        b[at + 1] = @shuffle(f32, a[i], a[i + 2], phi);
    }
    const left = @Vector(8, i32){ 0, 1, 2, 3, -1, -2, -3, -4 };
    const right = @Vector(8, i32){ 4, 5, 6, 7, -5, -6, -7, -8 };
    inline for (0..4) |i| {
        r[i] = @shuffle(f32, b[i], b[i + 4], left);
        r[i + 4] = @shuffle(f32, b[i], b[i + 4], right);
    }
}

/// The block's samples, eight rows `STRIDE` apart.
fn inverse(coef: *align(32) const [64]f32, middle: f32, out: [*]u8) void {
    var r: [8]F8 = undefined;
    inline for (0..8) |i| r[i] = coef[i * 8 ..][0..8].*;
    butterfly(&r);
    transpose(&r);
    butterfly(&r);
    transpose(&r);
    // (the 0.5: rounded, not cut off)
    const m = f8(middle + 0.5);
    inline for (0..8) |i| {
        const v = @min(@max(r[i] + m, f8(0)), f8(255));
        const whole: @Vector(8, i32) = @intFromFloat(v);
        // (@truncate, not @intCast: Sig 0.6.13 marks a vector's @intCast to
        // u8 as signed, and 128..255 can come out as 127)
        const bits: @Vector(8, u32) = @bitCast(whole);
        out[i * STRIDE ..][0..8].* = @as(@Vector(8, u8), @truncate(bits));
    }
}

// ── A frame ─────────────────────────────────────────────────────────────────

/// One MCU's samples of one component: at most 32 x 16.
const STRIDE = 32;

const Component = struct {
    id: u8 = 0,
    h: u8 = 1,
    v: u8 = 1,
    tq: u8 = 0,
    dc: u8 = 0,
    ac: u8 = 0,
    pred: i32 = 0,
};

pub const Options = struct {
    /// Samples as video has them (16..235); false: as JPEG has them.
    video_range: bool = true,
};

pub const Decoder = struct {
    dc: [4]Huffman = undefined,
    ac: [4]Huffman = undefined,
    q: [4][64]u16 = undefined,
    q_set: [4]bool = @splat(false),
    /// Each component's table, ready for the inverse DCT (natural order).
    scale: [3][64]f32 align(32) = undefined,
    comp: [3]Component = undefined,
    ncomp: u8 = 0,
    hmax: u8 = 1,
    vmax: u8 = 1,
    interval: u32 = 0,
    mcu: [3][STRIDE * 16]u8 align(32) = undefined,

    /// `data` (one JPEG) into `out` as YUYV, rows of width * 2 bytes (the
    /// width rounded up to even).
    pub fn decode(d: *Decoder, data: []const u8, out: []u8, opt: Options) Error!Size {
        d.dc[0].typical(DC_LUMA);
        d.dc[1].typical(DC_CHROMA);
        d.ac[0].typical(AC_LUMA);
        d.ac[1].typical(AC_CHROMA);
        inline for (2..4) |k| {
            d.dc[k] = .{};
            d.ac[k] = .{};
        }
        d.q_set = @splat(false);
        d.interval = 0;
        d.ncomp = 0;
        var size: ?Size = null;
        var i = try start(data);
        while (true) {
            const seg = try nextSegment(data, &i);
            switch (seg.marker) {
                0xdb => try d.quantTables(seg.body),
                0xc4 => try d.huffTables(seg.body),
                0xdd => {
                    if (seg.body.len < 2) return error.NotJpeg;
                    d.interval = be16(seg.body, 0);
                },
                0xc0, 0xc1 => size = try d.frame(seg.body),
                0xc2, 0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => return error.Unsupported,
                0xd9 => return error.Truncated,
                0xda => {
                    const s = size orelse return error.NotJpeg;
                    const stride = @as(usize, (s.w + 1) & ~@as(u32, 1)) * 2;
                    if (stride * s.h > out.len) return error.TooLarge;
                    try d.scanHeader(seg.body, opt);
                    try d.scan(data[i..], s, stride, out);
                    return s;
                },
                else => {},
            }
        }
    }

    fn quantTables(d: *Decoder, body: []const u8) Error!void {
        var p: usize = 0;
        while (p < body.len) {
            const wide = body[p] >> 4 != 0;
            const id = body[p] & 15;
            const bytes: usize = if (wide) 128 else 64;
            if (id > 3 or p + 1 + bytes > body.len) return error.NotJpeg;
            p += 1;
            for (0..64) |k| {
                d.q[id][ZIGZAG[k]] = if (wide) be16(body, p + k * 2) else body[p + k];
            }
            d.q_set[id] = true;
            p += bytes;
        }
    }

    fn huffTables(d: *Decoder, body: []const u8) Error!void {
        var p: usize = 0;
        while (p < body.len) {
            if (p + 17 > body.len) return error.NotJpeg;
            const id = body[p] & 15;
            const class = body[p] >> 4;
            const counts = body[p + 1 ..][0..16];
            var total: usize = 0;
            for (counts) |c| total += c;
            p += 17;
            if (id > 3 or class > 1 or total > 256 or p + total > body.len) return error.NotJpeg;
            const h = if (class == 0) &d.dc[id] else &d.ac[id];
            if (!h.build(counts, body[p..][0..total])) return error.Corrupt;
            p += total;
        }
    }

    fn frame(d: *Decoder, body: []const u8) Error!Size {
        const s = try frameSize(body);
        const n = body[5];
        if (body[0] != 8 or (n != 1 and n != 3)) return error.Unsupported;
        if (body.len < 6 + @as(usize, n) * 3) return error.NotJpeg;
        d.ncomp = n;
        d.hmax = 1;
        d.vmax = 1;
        for (d.comp[0..n], 0..) |*c, k| {
            const b = body[6 + k * 3 ..][0..3];
            c.* = .{ .id = b[0], .h = b[1] >> 4, .v = b[1] & 15, .tq = b[2] };
            // (a grey picture's blocks come one by one whatever it says)
            if (n == 1) {
                c.h = 1;
                c.v = 1;
            }
            if (c.tq > 3) return error.NotJpeg;
            if ((c.h != 1 and c.h != 2 and c.h != 4) or (c.v != 1 and c.v != 2)) return error.Unsupported;
            d.hmax = @max(d.hmax, c.h);
            d.vmax = @max(d.vmax, c.v);
        }
        if (d.comp[0].h != d.hmax or d.comp[0].v != d.vmax) return error.Unsupported;
        return s;
    }

    fn scanHeader(d: *Decoder, body: []const u8, opt: Options) Error!void {
        if (body.len < 1 or body.len < 4 + @as(usize, body[0]) * 2) return error.NotJpeg;
        // (a component a scan: legal and not what cameras send)
        if (body[0] != d.ncomp) return error.Unsupported;
        for (d.comp[0..d.ncomp], 0..) |*c, k| {
            const b = body[1 + k * 2 ..][0..2];
            if (b[0] != c.id) return error.Unsupported;
            c.dc = b[1] >> 4;
            c.ac = b[1] & 15;
            if (c.dc > 3 or c.ac > 3) return error.NotJpeg;
            if (!d.q_set[c.tq]) return error.NotJpeg;
            c.pred = 0;
            const range: f64 = if (!opt.video_range) 1 else if (k == 0) 219.0 / 255.0 else 224.0 / 255.0;
            for (0..64) |j| {
                d.scale[k][j] = @floatCast(@as(f64, @floatFromInt(d.q[c.tq][j])) * AAN[j / 8] * AAN[j % 8] / 8.0 * range);
            }
        }
    }

    fn scan(d: *Decoder, data: []const u8, s: Size, stride: usize, out: []u8) Error!void {
        const mw = @as(u32, d.hmax) * 8;
        const mh = @as(u32, d.vmax) * 8;
        const across = (s.w + mw - 1) / mw;
        const down = (s.h + mh - 1) / mh;
        const luma_middle: f32 = if (d.scaleIsVideo()) 16.0 + 128.0 * 219.0 / 255.0 else 128.0;
        // (a grey picture has no colour: the middle, everywhere)
        if (d.ncomp == 1) for (d.mcu[1..3]) |*m| @memset(m, 128);
        var b = Bits{ .data = data, .pos = 0 };
        var left = d.interval;
        var next: u8 = 0;
        var coef: [64]f32 align(32) = undefined;
        for (0..down) |my| {
            for (0..across) |mx| {
                if (d.interval != 0) {
                    if (left == 0) {
                        if (!b.restart(next)) return if (b.pos + 2 >= data.len) error.Truncated else error.Corrupt;
                        next = (next + 1) & 7;
                        left = d.interval;
                        for (&d.comp) |*c| c.pred = 0;
                    }
                    left -= 1;
                }
                for (d.comp[0..d.ncomp], 0..) |*c, k| {
                    const middle = if (k == 0) luma_middle else 128.0;
                    for (0..c.v) |by| for (0..c.h) |bx| {
                        const at = d.mcu[k][by * 8 * STRIDE + bx * 8 ..].ptr;
                        try d.block(&b, c, &d.scale[k], &coef, middle, at);
                    };
                }
                if (b.ranOut()) return error.Truncated;
                d.put(out, stride, s, @intCast(mx * mw), @intCast(my * mh));
            }
        }
    }

    fn scaleIsVideo(d: *const Decoder) bool {
        // (the DC factor says which range scanHeader made the tables for)
        return d.scale[0][0] * 8 < @as(f32, @floatFromInt(d.q[d.comp[0].tq][0])) * 0.95;
    }

    inline fn block(d: *Decoder, b: *Bits, c: *Component, scale: *const [64]f32, coef: *align(32) [64]f32, middle: f32, at: [*]u8) Error!void {
        const ac = &d.ac[c.ac];
        b.fill();
        const size = b.symbol(&d.dc[c.dc]) orelse return error.Corrupt;
        if (size > 11) return error.Corrupt;
        // (wraps rather than overflows: a broken frame may add up anything)
        if (size != 0) c.pred +%= b.value(size);
        const dc = @as(f32, @floatFromInt(c.pred)) * scale[0];
        var k: u32 = 1;
        var clean = true;
        while (k < 64) {
            b.fill();
            const rs = b.symbol(ac) orelse return error.Corrupt;
            const bits: u32 = rs & 15;
            if (bits == 0) {
                if (rs != 0xf0) break;
                k += 16;
                continue;
            }
            k += rs >> 4;
            if (k > 63 or bits > 10) return error.Corrupt;
            if (clean) {
                coef.* = @splat(0);
                clean = false;
            }
            const z = ZIGZAG[k];
            coef[z] = @as(f32, @floatFromInt(b.value(bits))) * scale[z];
            k += 1;
        }
        if (clean) {
            const v: u8 = @intFromFloat(@min(@max(dc + middle + 0.5, 0), 255));
            const row: @Vector(8, u8) = @splat(v);
            inline for (0..8) |i| at[i * STRIDE ..][0..8].* = row;
            return;
        }
        coef[0] = dc;
        inverse(coef, middle, at);
    }

    /// The MCU at (x, y) into the picture.
    inline fn put(d: *const Decoder, out: []u8, stride: usize, s: Size, x: u32, y: u32) void {
        const mw = @as(u32, d.hmax) * 8;
        const rows = @min(@as(u32, d.vmax) * 8, s.h - y);
        const even = (s.w + 1) & ~@as(u32, 1);
        const cols = @min(mw, even - x);
        const c = &d.comp[1];
        const c2 = &d.comp[2];
        // 4:2:2 and 4:2:0, the whole width of the MCU inside the picture
        if (d.ncomp == 3 and d.hmax == 2 and cols == 16 and c.h == 1 and c2.h == 1 and c.v == c2.v) {
            const down: u5 = if (c.v == d.vmax) 0 else 1;
            for (0..rows) |r| {
                const yy: @Vector(16, u8) = d.mcu[0][r * STRIDE ..][0..16].*;
                const u: @Vector(8, u8) = d.mcu[1][(r >> down) * STRIDE ..][0..8].*;
                const v: @Vector(8, u8) = d.mcu[2][(r >> down) * STRIDE ..][0..8].*;
                const uv: @Vector(16, u8) = @shuffle(u8, u, v, @Vector(16, i32){ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 });
                const at = out[(y + r) * stride + x * 2 ..];
                at[0..16].* = @shuffle(u8, yy, uv, @Vector(16, i32){ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 });
                at[16..32].* = @shuffle(u8, yy, uv, @Vector(16, i32){ 8, -9, 9, -10, 10, -11, 11, -12, 12, -13, 13, -14, 14, -15, 15, -16 });
            }
            return;
        }
        d.putAny(out, stride, rows, cols, x, y);
    }

    fn putAny(d: *const Decoder, out: []u8, stride: usize, rows: usize, cols: usize, x: usize, y: usize) void {
        for (0..rows) |r| {
            const at = out[(y + r) * stride + x * 2 ..];
            var i: usize = 0;
            while (i < cols) : (i += 2) {
                at[i * 2] = d.mcu[0][r * STRIDE + i];
                at[i * 2 + 2] = d.mcu[0][r * STRIDE + i + 1];
                at[i * 2 + 1] = d.chroma(1, r, i);
                at[i * 2 + 3] = d.chroma(2, r, i);
            }
        }
    }

    /// The colour of the pair of pixels at (i, r) in the MCU: the middle of
    /// the two where the picture has one for each.
    fn chroma(d: *const Decoder, k: usize, r: usize, i: usize) u8 {
        if (d.ncomp == 1) return 128;
        const c = &d.comp[k];
        const row = r * c.v / d.vmax * STRIDE;
        const a = d.mcu[k][row + i * c.h / d.hmax];
        const b = d.mcu[k][row + (i + 1) * c.h / d.hmax];
        return @intCast((@as(u16, a) + b + 1) / 2);
    }
};

fn be16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

/// The place after the start of image (a few cameras send bytes before it).
fn start(data: []const u8) Error!usize {
    var i: usize = 0;
    while (i + 2 <= data.len and i < 64) : (i += 1) {
        if (data[i] == 0xff and data[i + 1] == 0xd8) return i + 2;
    }
    return error.NotJpeg;
}

const Segment = struct { marker: u8, body: []const u8 };

fn nextSegment(data: []const u8, i: *usize) Error!Segment {
    while (true) {
        if (i.* + 1 >= data.len) return error.Truncated;
        if (data[i.*] != 0xff) return error.NotJpeg;
        const m = data[i.* + 1];
        if (m == 0xff) { // (fill)
            i.* += 1;
            continue;
        }
        i.* += 2;
        if (m == 0xd9) return .{ .marker = m, .body = &.{} };
        if (m == 0x01 or m == 0xd8 or (m >= 0xd0 and m <= 0xd7)) continue;
        if (m == 0) return error.NotJpeg;
        if (i.* + 2 > data.len) return error.Truncated;
        const len = be16(data, i.*);
        if (len < 2) return error.NotJpeg;
        if (i.* + len > data.len) return error.Truncated;
        const body = data[i.* + 2 .. i.* + len];
        i.* += len;
        return .{ .marker = m, .body = body };
    }
}

fn frameSize(body: []const u8) Error!Size {
    if (body.len < 6) return error.NotJpeg;
    const s = Size{ .h = be16(body, 1), .w = be16(body, 3) };
    if (s.w == 0 or s.h == 0) return error.Unsupported;
    return s;
}

/// The picture's size, from its headers alone.
pub fn sizeOf(data: []const u8) Error!Size {
    var i = try start(data);
    while (true) {
        const seg = try nextSegment(data, &i);
        switch (seg.marker) {
            0xc0...0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => return frameSize(seg.body),
            0xda, 0xd9 => return error.NotJpeg,
            else => {},
        }
    }
}

test {
    _ = @import("mjpeg_test.sig");
}
