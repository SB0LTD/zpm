// LZFSE — Apple's LZ77 + finite-state-entropy codec: decoder and encoder.
//
// Pure Sig, zero allocator, freestanding. Buffer in, buffer out; decoder and
// encoder state live in caller-provided scratch structs (no heap, nothing
// hidden on the stack beyond a few hundred bytes).
//
// Layer 0 (Core): pure computation, no platform deps.
//
// Ported from Apple's reference LZFSE implementation,
// https://github.com/lzfse/lzfse (lzfse_decode_base.c, lzfse_encode_base.c,
// lzfse_fse.[ch], lzfse_internal.h, lzfse_encode.c), which carries this
// licence:
//
//   Copyright (c) 2015-2016, Apple Inc. All rights reserved.
//
//   Redistribution and use in source and binary forms, with or without
//   modification, are permitted provided that the following conditions are
//   met:
//   1. Redistributions of source code must retain the above copyright notice,
//      this list of conditions and the following disclaimer.
//   2. Redistributions in binary form must reproduce the above copyright
//      notice, this list of conditions and the following disclaimer in the
//      documentation and/or other materials provided with the distribution.
//   3. Neither the name of the copyright holder(s) nor the names of any
//      contributors may be used to endorse or promote products derived from
//      this software without specific prior written permission.
//
//   THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS
//   IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
//   THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
//   PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR
//   CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
//   EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
//   PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
//   PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF
//   LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
//   NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
//   SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
//
// The Sig port itself is part of zpm and MIT licensed like the rest of zpm.
//
// Usage:
//   var dscratch: lzfse.DecodeScratch = undefined;       // ~48 KiB, reusable
//   const size = try lzfse.decodedSize(compressed);      // optional sizing
//   const n = try lzfse.decode(out, compressed, &dscratch);
//
//   var escratch: lzfse.EncodeScratch = undefined;       // ~680 KiB, reusable
//   const m = try lzfse.encode(out, plain, &escratch);   // out.len >= encodeBound
//
// Stream = sequence of blocks, each starting with a 4-byte magic:
//   "bvx$"  end of stream (required; trailing bytes after it are ignored)
//   "bvx-"  uncompressed: u32 n_raw_bytes, then the bytes
//   "bvxn"  LZVN: u32 n_raw_bytes, u32 n_payload_bytes, LZVN stream
//   "bvx1"  LZFSE with plain 772-byte header (frequency tables as u16)
//   "bvx2"  LZFSE with packed header (bit fields + variable-length freqs)
// LZFSE blocks: 4 interleaved FSE literal streams (1024 states) followed by
// one FSE stream of (L, M, D) triples (64/64/256 states, plus raw extra bits),
// both read backwards from the end of their payload. Matches may refer to the
// output of earlier blocks.

const lzvn = @import("lzvn.sig");
const load4 = lzvn.load4;
const load8 = lzvn.load8;
const store4 = lzvn.store4;
const store8 = lzvn.store8;
const copy16 = lzvn.copy16;

// ── Public Types ─────────────────────────────────────────────────────────────

pub const Error = error{
    /// The input ended before the end-of-stream block.
    Truncated,
    /// Unknown block magic, inconsistent header, bad entropy stream, or a
    /// match reaching before the output.
    Corrupt,
    /// The decoded data does not fit in the output buffer.
    OutputTooSmall,
};

pub const EncodeError = error{
    /// The output buffer is smaller than even the uncompressed container.
    /// `encodeBound(src.len)` bytes always suffice.
    OutputTooSmall,
};

pub const MAGIC_END: u32 = 0x24787662; // "bvx$"
pub const MAGIC_RAW: u32 = 0x2d787662; // "bvx-"
pub const MAGIC_V1: u32 = 0x31787662; // "bvx1"
pub const MAGIC_V2: u32 = 0x32787662; // "bvx2"
pub const MAGIC_LZVN: u32 = 0x6e787662; // "bvxn"

// ── Format constants ─────────────────────────────────────────────────────────

const L_SYMBOLS = 20;
const M_SYMBOLS = 20;
const D_SYMBOLS = 64;
const LITERAL_SYMBOLS = 256;
const L_STATES = 64;
const M_STATES = 64;
const D_STATES = 256;
const LITERAL_STATES = 1024;
const MATCHES_PER_BLOCK = 10000;
const LITERALS_PER_BLOCK = 4 * MATCHES_PER_BLOCK;
const N_FREQ = L_SYMBOLS + M_SYMBOLS + D_SYMBOLS + LITERAL_SYMBOLS; // 360

const MAX_L_VALUE = 315;
const MAX_M_VALUE = 2359;
const MAX_D_VALUE = 262139;

const V1_HEADER_SIZE = 772; // sizeof(lzfse_compressed_block_header_v1)
const V2_FIXED_SIZE = 32; // magic, n_raw_bytes, packed_fields[3]
const V2_MAX_SIZE = V2_FIXED_SIZE + 2 * N_FREQ; // 752: room for any table

const LZVN_THRESHOLD = 4096; // below this, the encoder uses LZVN

const l_extra_bits = [L_SYMBOLS]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 3, 5, 8 };
const l_base_value = [L_SYMBOLS]i32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 20, 28, 60 };
const m_extra_bits = [M_SYMBOLS]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 5, 8, 11 };
const m_base_value = [M_SYMBOLS]i32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 24, 56, 312 };
const d_extra_bits = [D_SYMBOLS]u8{
    0,  0,  0,  0,  1,  1,  1,  1,  2,  2,  2,  2,  3,  3,  3,  3,
    4,  4,  4,  4,  5,  5,  5,  5,  6,  6,  6,  6,  7,  7,  7,  7,
    8,  8,  8,  8,  9,  9,  9,  9,  10, 10, 10, 10, 11, 11, 11, 11,
    12, 12, 12, 12, 13, 13, 13, 13, 14, 14, 14, 14, 15, 15, 15, 15,
};
const d_base_value = [D_SYMBOLS]i32{
    0,      1,      2,      3,     4,     6,     8,     10,    12,    16,
    20,     24,     28,     36,    44,    52,    60,    76,    92,    108,
    124,    156,    188,    220,   252,   316,   380,   444,   508,   636,
    764,    892,    1020,   1276,  1532,  1788,  2044,  2556,  3068,  3580,
    4092,   5116,   6140,   7164,  8188,  10236, 12284, 14332, 16380, 20476,
    24572,  28668,  32764,  40956, 49148, 57340, 65532, 81916, 98300, 114684,
    131068, 163836, 196604, 229372,
};

// ── FSE tables ───────────────────────────────────────────────────────────────

/// Literal decoder entry, packed: bits 0..7 = k (bits to read),
/// 8..15 = symbol, 16..31 = delta (next-state base).
const LiteralEntry = u32;

/// L/M/D decoder entry: state bits + extra value bits read together.
const ValueEntry = extern struct {
    total_bits: u8, // state bits + extra value bits
    value_bits: u8, // extra value bits
    delta: u16, // next-state base
    vbase: i32, // value base
};

const EncoderEntry = struct {
    s0: i16, // first state needing a k-bit shift
    k: i16,
    delta0: i16, // next-state increment for s >= s0
    delta1: i16, // next-state increment for s < s0
};

inline fn clz32(x: u32) i32 {
    return @clz(x);
}

/// Unfilled states (when the frequencies sum to less than the state count)
/// stay zero, which keeps every reachable state in range.
fn initLiteralTable(freq: *const [LITERAL_SYMBOLS]u16, t: *[LITERAL_STATES]LiteralEntry) void {
    @memset(t, 0);
    const n: i32 = LITERAL_STATES;
    const n_clz = clz32(n);
    var idx: usize = 0;
    for (freq, 0..) |fu, sym| {
        const f: i32 = fu;
        if (f == 0) continue;
        const k = clz32(@intCast(f)) - n_clz;
        const j0 = ((2 * n) >> @intCast(k)) - f;
        var j: i32 = 0;
        while (j < f) : (j += 1) {
            var kk: i32 = undefined;
            var delta: i32 = undefined;
            if (j < j0) {
                kk = k;
                delta = ((f + j) << @intCast(k)) - n;
            } else {
                kk = k - 1;
                delta = (j - j0) << @intCast(k - 1);
            }
            t[idx] = @as(u32, @intCast(kk)) | (@as(u32, @intCast(sym)) << 8) | (@as(u32, @intCast(delta)) << 16);
            idx += 1;
        }
    }
}

fn initValueTable(
    comptime nstates: i32,
    comptime nsymbols: usize,
    freq: []const u16,
    vbits: *const [nsymbols]u8,
    vbase: *const [nsymbols]i32,
    t: *[nstates]ValueEntry,
) void {
    @memset(t, .{ .total_bits = 0, .value_bits = 0, .delta = 0, .vbase = 0 });
    const n_clz = clz32(nstates);
    var idx: usize = 0;
    for (0..nsymbols) |sym| {
        const f: i32 = freq[sym];
        if (f == 0) continue;
        const k = clz32(@intCast(f)) - n_clz;
        const j0 = ((2 * nstates) >> @intCast(k)) - f;
        var j: i32 = 0;
        while (j < f) : (j += 1) {
            var e: ValueEntry = .{ .total_bits = 0, .value_bits = vbits[sym], .delta = 0, .vbase = vbase[sym] };
            if (j < j0) {
                e.total_bits = @intCast(k + vbits[sym]);
                e.delta = @intCast(((f + j) << @intCast(k)) - nstates);
            } else {
                e.total_bits = @intCast(k - 1 + vbits[sym]);
                e.delta = @intCast((j - j0) << @intCast(k - 1));
            }
            t[idx] = e;
            idx += 1;
        }
    }
}

fn initEncoderTable(nstates: i32, freq: []const u16, t: []EncoderEntry) void {
    var offset: i32 = 0;
    const n_clz = clz32(@intCast(nstates));
    for (freq, 0..) |fu, i| {
        const f: i32 = fu;
        if (f == 0) {
            t[i] = .{ .s0 = 0, .k = 0, .delta0 = 0, .delta1 = 0 };
            continue;
        }
        const k = clz32(@intCast(f)) - n_clz;
        t[i] = .{
            .s0 = @intCast((f << @intCast(k)) - nstates),
            .k = @intCast(k),
            .delta0 = @intCast(offset - f + (nstates >> @intCast(k))),
            .delta1 = if (k > 0) @intCast(offset - f + (nstates >> @intCast(k - 1))) else 0,
        };
        offset += f;
    }
}

/// Scale occurrence counts to frequencies summing exactly to `nstates`.
fn normalizeFreq(nstates: i32, t: []const u32, freq: []u16) void {
    var s_count: u32 = 0;
    var remaining: i32 = nstates;
    var max_freq: i32 = 0;
    var max_freq_sym: usize = 0;
    const shift: u5 = @intCast(clz32(@intCast(nstates)) - 1);
    for (t) |c| s_count += c;
    const step: u32 = if (s_count == 0) 0 else (@as(u32, 1) << 31) / s_count;
    for (t, 0..) |c, i| {
        var f: i32 = @intCast((((c * step) >> shift) + 1) >> 1);
        if (f == 0 and c != 0) f = 1;
        freq[i] = @intCast(f);
        remaining -= f;
        if (f > max_freq) {
            max_freq = f;
            max_freq_sym = i;
        }
    }
    if (-remaining < (max_freq >> 2)) {
        freq[max_freq_sym] = @intCast(@as(i32, freq[max_freq_sym]) + remaining);
    } else {
        // Major overrun: take states from every symbol, coarse to fine.
        var overrun: i32 = -remaining;
        var sh: i32 = 3;
        while (overrun != 0 and sh >= 0) : (sh -= 1) {
            for (freq) |*f| {
                if (f.* > 1) {
                    var n: i32 = (@as(i32, f.*) - 1) >> @intCast(sh);
                    if (n > overrun) n = overrun;
                    f.* = @intCast(@as(i32, f.*) - n);
                    overrun -= n;
                    if (overrun == 0) break;
                }
            }
        }
    }
}

// ── Block header ─────────────────────────────────────────────────────────────

const Header = struct {
    n_raw_bytes: u32 = 0,
    n_literals: u32 = 0,
    n_matches: u32 = 0,
    n_literal_payload_bytes: u32 = 0,
    n_lmd_payload_bytes: u32 = 0,
    literal_bits: i32 = 0,
    literal_state: [4]u16 = .{ 0, 0, 0, 0 },
    lmd_bits: i32 = 0,
    l_state: u16 = 0,
    m_state: u16 = 0,
    d_state: u16 = 0,
    /// l_freq[20] ++ m_freq[20] ++ d_freq[64] ++ literal_freq[256]
    freq: [N_FREQ]u16 = [_]u16{0} ** N_FREQ,
};

inline fn field(v: u64, offset: u6, comptime nbits: u6) u32 {
    return @intCast((v >> offset) & ((@as(u64, 1) << nbits) - 1));
}

/// Fixed prefix code of the v2 frequency tables, read LSB first.
inline fn decodeFreqValue(bits: u32, nbits: *u32) u16 {
    const nbits_table = [32]u8{ 2, 3, 2, 5, 2, 3, 2, 8, 2, 3, 2, 5, 2, 3, 2, 14, 2, 3, 2, 5, 2, 3, 2, 8, 2, 3, 2, 5, 2, 3, 2, 14 };
    const value_table = [32]u8{ 0, 2, 1, 4, 0, 3, 1, 0, 0, 2, 1, 5, 0, 3, 1, 0, 0, 2, 1, 6, 0, 3, 1, 0, 0, 2, 1, 7, 0, 3, 1, 0 };
    const b = bits & 31;
    const n = nbits_table[b];
    nbits.* = n;
    if (n == 8) return @intCast(8 + ((bits >> 4) & 0xf));
    if (n == 14) return @intCast(24 + ((bits >> 4) & 0x3ff));
    return value_table[b];
}

/// Parse a v2 header at `p` (`avail` bytes readable). Returns header size.
fn parseV2(p: []const u8, h: *Header) Error!usize {
    if (p.len < V2_FIXED_SIZE) return error.Truncated;
    const v0 = load8(p.ptr + 8);
    const v1 = load8(p.ptr + 16);
    const v2 = load8(p.ptr + 24);
    const header_size: usize = field(v2, 0, 32);
    if (p.len < header_size) return error.Truncated;
    if (header_size < V2_FIXED_SIZE or header_size > V2_MAX_SIZE) return error.Corrupt;
    h.* = .{};
    h.n_raw_bytes = load4(p.ptr + 4);
    h.n_literals = field(v0, 0, 20);
    h.n_literal_payload_bytes = field(v0, 20, 20);
    h.n_matches = field(v0, 40, 20);
    h.literal_bits = @as(i32, @intCast(field(v0, 60, 3))) - 7;
    h.literal_state = .{
        @intCast(field(v1, 0, 10)),  @intCast(field(v1, 10, 10)),
        @intCast(field(v1, 20, 10)), @intCast(field(v1, 30, 10)),
    };
    h.n_lmd_payload_bytes = field(v1, 40, 20);
    h.lmd_bits = @as(i32, @intCast(field(v1, 60, 3))) - 7;
    h.l_state = @intCast(field(v2, 32, 10));
    h.m_state = @intCast(field(v2, 42, 10));
    h.d_state = @intCast(field(v2, 52, 10));

    var si: usize = V2_FIXED_SIZE;
    if (si == header_size) return header_size; // tables omitted: all zero
    var accum: u32 = 0;
    var accum_nbits: u32 = 0;
    for (&h.freq) |*f| {
        while (si < header_size and accum_nbits + 8 <= 32) {
            accum |= @as(u32, p[si]) << @intCast(accum_nbits);
            accum_nbits += 8;
            si += 1;
        }
        var nbits: u32 = 0;
        f.* = decodeFreqValue(accum, &nbits);
        if (nbits > accum_nbits) return error.Corrupt;
        accum = if (nbits >= 32) 0 else accum >> @intCast(nbits);
        accum_nbits -= nbits;
    }
    if (accum_nbits >= 8 or si != header_size) return error.Corrupt;
    return header_size;
}

fn parseV1(p: []const u8, h: *Header) Error!usize {
    if (p.len < V1_HEADER_SIZE) return error.Truncated;
    h.n_raw_bytes = load4(p.ptr + 4);
    // p[8..12] n_payload_bytes is redundant with the two sizes below.
    h.n_literals = load4(p.ptr + 12);
    h.n_matches = load4(p.ptr + 16);
    h.n_literal_payload_bytes = load4(p.ptr + 20);
    h.n_lmd_payload_bytes = load4(p.ptr + 24);
    h.literal_bits = @bitCast(load4(p.ptr + 28));
    for (0..4) |i| h.literal_state[i] = lzvn.load2(p.ptr + 32 + 2 * i);
    h.lmd_bits = @bitCast(load4(p.ptr + 40));
    h.l_state = lzvn.load2(p.ptr + 44);
    h.m_state = lzvn.load2(p.ptr + 46);
    h.d_state = lzvn.load2(p.ptr + 48);
    for (0..N_FREQ) |i| h.freq[i] = lzvn.load2(p.ptr + 50 + 2 * i);
    return V1_HEADER_SIZE;
}

fn freqSumOk(f: []const u16, nstates: u32) bool {
    var sum: u32 = 0;
    for (f) |x| sum += x;
    return sum <= nstates;
}

fn checkHeader(h: *const Header) Error!void {
    if (h.n_literals > LITERALS_PER_BLOCK or h.n_matches > MATCHES_PER_BLOCK) return error.Corrupt;
    for (h.literal_state) |s| if (s >= LITERAL_STATES) return error.Corrupt;
    if (h.l_state >= L_STATES or h.m_state >= M_STATES or h.d_state >= D_STATES) return error.Corrupt;
    if (h.literal_bits < -8 or h.literal_bits > 0 or h.lmd_bits < -8 or h.lmd_bits > 0) return error.Corrupt;
    if (!freqSumOk(h.freq[0..20], L_STATES)) return error.Corrupt;
    if (!freqSumOk(h.freq[20..40], M_STATES)) return error.Corrupt;
    if (!freqSumOk(h.freq[40..104], D_STATES)) return error.Corrupt;
    if (!freqSumOk(h.freq[104..360], LITERAL_STATES)) return error.Corrupt;
}

// ── Backward bit stream ──────────────────────────────────────────────────────
//
// Bits are written forward and read backward: the decoder starts at the end of
// the payload and moves towards `lo`, keeping 56..63 valid bits in `accum`
// (the most recently written bits are the most significant).

const InStream = struct {
    accum: u64,
    nbits: u32,
    p: usize, // next byte to the left of the consumed area (index into src)
};

fn inInit(src: []const u8, lo: usize, end: usize, n: i32) Error!InStream {
    var s: InStream = undefined;
    if (n != 0) {
        if (end - lo < 8) return error.Corrupt;
        s.p = end - 8;
        s.accum = load8(src.ptr + s.p);
        s.nbits = @intCast(n + 64);
    } else {
        if (end - lo < 7) return error.Corrupt;
        s.p = end - 7;
        var a: u64 = 0;
        for (0..7) |i| a |= @as(u64, src[s.p + i]) << @intCast(8 * i);
        s.accum = a;
        s.nbits = 56;
    }
    if (s.nbits < 56 or s.nbits >= 64 or (s.accum >> @intCast(s.nbits)) != 0) return error.Corrupt;
    return s;
}

inline fn maskLow(x: u64, n: u32) u64 {
    return x & ((@as(u64, 1) << @intCast(n)) - 1);
}

/// Refill to 56..63 bits.
inline fn inFlush(src: [*]const u8, lo: usize, acc: *u64, nb: *u32, p: *usize) Error!void {
    const nbits = (63 - nb.*) & ~@as(u32, 7);
    if (nbits == 0) return;
    const nbytes = nbits >> 3;
    if (p.* - lo < nbytes) return error.Corrupt;
    p.* -= nbytes;
    const incoming = load8(src + p.*);
    acc.* = (acc.* << @intCast(nbits)) | maskLow(incoming, nbits);
    nb.* += nbits;
}

inline fn decodeLiteral(state: *u16, table: *const [LITERAL_STATES]LiteralEntry, acc: *u64, nb: *u32) u8 {
    const e = table[state.*];
    nb.* -= e & 0xff;
    const bits = acc.* >> @intCast(nb.*);
    acc.* = maskLow(acc.*, nb.*);
    state.* = @intCast((e >> 16) + @as(u32, @intCast(bits)));
    return @truncate(e >> 8);
}

inline fn decodeValue(state: *u16, table: []const ValueEntry, acc: *u64, nb: *u32) u32 {
    const e = table[state.*];
    nb.* -= e.total_bits;
    const v: u32 = @intCast(acc.* >> @intCast(nb.*));
    acc.* = maskLow(acc.*, nb.*);
    state.* = @intCast(@as(u32, e.delta) + (v >> @intCast(e.value_bits)));
    return @as(u32, @intCast(e.vbase)) + @as(u32, @intCast(maskLow(v, e.value_bits)));
}

// ── Decoder ──────────────────────────────────────────────────────────────────

/// Per-call decoder state (~48 KiB). Caller owns it; reusable, no init needed.
pub const DecodeScratch = struct {
    literals: [LITERALS_PER_BLOCK + 64]u8,
    literal_table: [LITERAL_STATES]LiteralEntry,
    l_table: [L_STATES]ValueEntry,
    m_table: [M_STATES]ValueEntry,
    d_table: [D_STATES]ValueEntry,
};

/// Decode a complete LZFSE stream (any mix of bvx-/bvxn/bvx1/bvx2 blocks,
/// ended by bvx$) into `dst`. Returns the number of bytes written.
pub fn decode(dst: []u8, src: []const u8, scratch: *DecodeScratch) Error!usize {
    var si: usize = 0;
    var pos: usize = 0;
    while (true) {
        if (src.len - si < 4) return error.Truncated;
        const magic = load4(src.ptr + si);
        switch (magic) {
            MAGIC_END => return pos,
            MAGIC_RAW => {
                if (src.len - si < 8) return error.Truncated;
                const n: usize = load4(src.ptr + si + 4);
                si += 8;
                if (src.len - si < n) return error.Truncated;
                if (dst.len - pos < n) return error.OutputTooSmall;
                @memcpy(dst[pos..][0..n], src[si..][0..n]);
                pos += n;
                si += n;
            },
            MAGIC_LZVN => {
                if (src.len - si < 12) return error.Truncated;
                const n_raw: usize = load4(src.ptr + si + 4);
                const n_payload: usize = load4(src.ptr + si + 8);
                si += 12;
                if (src.len - si < n_payload) return error.Truncated;
                if (dst.len - pos < n_raw) return error.OutputTooSmall;
                // The block sizes are exact, so any LZVN-level failure inside
                // a complete block means the block itself is bad.
                const r = lzvn.decodeRange(dst, pos, pos + n_raw, src[si..][0..n_payload]) catch return error.Corrupt;
                if (r.src_used != n_payload or r.dst_pos != pos + n_raw) return error.Corrupt;
                pos += n_raw;
                si += n_payload;
            },
            MAGIC_V1, MAGIC_V2 => {
                var h: Header = .{};
                const header_size = if (magic == MAGIC_V2) try parseV2(src[si..], &h) else try parseV1(src[si..], &h);
                const total: u64 = @as(u64, header_size) + h.n_literal_payload_bytes + h.n_lmd_payload_bytes;
                if (src.len - si < total) return error.Truncated;
                try checkHeader(&h);
                pos = try decodeLzfseBlock(dst, pos, src, si, header_size, &h, scratch);
                si += @intCast(total);
            },
            else => return error.Corrupt,
        }
    }
}

/// Sum of the decoded sizes recorded in the block headers: the output size
/// `decode` needs, read without decoding anything. Validates the block chain
/// (magics, sizes, end marker) but not the payloads.
pub fn decodedSize(src: []const u8) Error!usize {
    var si: usize = 0;
    var total: usize = 0;
    while (true) {
        if (src.len - si < 4) return error.Truncated;
        const magic = load4(src.ptr + si);
        switch (magic) {
            MAGIC_END => return total,
            MAGIC_RAW => {
                if (src.len - si < 8) return error.Truncated;
                const n: usize = load4(src.ptr + si + 4);
                if (src.len - si - 8 < n) return error.Truncated;
                si += 8 + n;
                total += n;
            },
            MAGIC_LZVN => {
                if (src.len - si < 12) return error.Truncated;
                const n_payload: usize = load4(src.ptr + si + 8);
                if (src.len - si - 12 < n_payload) return error.Truncated;
                total += load4(src.ptr + si + 4);
                si += 12 + n_payload;
            },
            MAGIC_V1, MAGIC_V2 => {
                var h: Header = .{};
                const header_size = if (magic == MAGIC_V2) try parseV2(src[si..], &h) else try parseV1(src[si..], &h);
                const size: u64 = @as(u64, header_size) + h.n_literal_payload_bytes + h.n_lmd_payload_bytes;
                if (src.len - si < size) return error.Truncated;
                si += @intCast(size);
                total += h.n_raw_bytes;
            },
            else => return error.Corrupt,
        }
    }
}

/// Decode one LZFSE block whose header starts at `src[block]`. Returns the new
/// output position.
fn decodeLzfseBlock(
    dst: []u8,
    pos_in: usize,
    src: []const u8,
    block: usize,
    header_size: usize,
    h: *const Header,
    sc: *DecodeScratch,
) Error!usize {
    initLiteralTable(h.freq[104..360], &sc.literal_table);
    initValueTable(L_STATES, L_SYMBOLS, h.freq[0..20], &l_extra_bits, &l_base_value, &sc.l_table);
    initValueTable(M_STATES, M_SYMBOLS, h.freq[20..40], &m_extra_bits, &m_base_value, &sc.m_table);
    initValueTable(D_STATES, D_SYMBOLS, h.freq[40..104], &d_extra_bits, &d_base_value, &sc.d_table);

    const sp = src.ptr;
    const lit_end = block + header_size + h.n_literal_payload_bytes;

    // ── Literals: 4 interleaved FSE states, 4 symbols per refill.
    {
        // Like the reference, both bit readers are bounded by the start of
        // the stream, not of their payload: with a tiny or unpadded payload
        // the final refills read (and never consume) bytes before it.
        const in = try inInit(src, 0, lit_end, h.literal_bits);
        var acc = in.accum;
        var nb = in.nbits;
        var p = in.p;
        var s0 = h.literal_state[0];
        var s1 = h.literal_state[1];
        var s2 = h.literal_state[2];
        var s3 = h.literal_state[3];
        const t = &sc.literal_table;
        const out = &sc.literals;
        var i: usize = 0;
        const n: usize = h.n_literals;
        while (i < n) : (i += 4) {
            try inFlush(sp, 0, &acc, &nb, &p);
            out[i + 0] = decodeLiteral(&s0, t, &acc, &nb);
            out[i + 1] = decodeLiteral(&s1, t, &acc, &nb);
            out[i + 2] = decodeLiteral(&s2, t, &acc, &nb);
            out[i + 3] = decodeLiteral(&s3, t, &acc, &nb);
        }
    }

    // ── L, M, D triples, executing each match as it is decoded.
    const lmd_start = lit_end;
    const lmd_end = lmd_start + h.n_lmd_payload_bytes;
    const in = try inInit(src, lmd_start, lmd_end, h.lmd_bits);
    var acc = in.accum;
    var nb = in.nbits;
    var p = in.p;
    var ls = h.l_state;
    var ms = h.m_state;
    var ds = h.d_state;
    const n_lit: usize = h.n_literals;
    const lits: [*]const u8 = &sc.literals;
    var lit: usize = 0;
    var dist: usize = ~@as(usize, 0); // no previous distance yet
    var pos = pos_in;
    const d = dst.ptr;
    var left: u32 = h.n_matches;
    while (left > 0) : (left -= 1) {
        try inFlush(sp, 0, &acc, &nb, &p);
        const l: usize = decodeValue(&ls, &sc.l_table, &acc, &nb);
        const m: usize = decodeValue(&ms, &sc.m_table, &acc, &nb);
        const new_d: usize = decodeValue(&ds, &sc.d_table, &acc, &nb);
        if (new_d != 0) dist = new_d;
        if (n_lit - lit < l) return error.Corrupt;
        if (dist > pos + l) return error.Corrupt;
        const room = dst.len - pos;
        if (room >= l + m + 32) {
            // Fast path: 16-byte moves may run past the end of this step
            // (into the 32-byte margin and the literal buffer's 64-byte pad).
            var i: usize = 0;
            while (i < l) : (i += 16) copy16(d + pos + i, lits + lit + i);
            pos += l;
            lit += l;
            if (m != 0) {
                lzvn.copyMatchFast(d, pos, dist, m);
                pos += m;
            }
        } else {
            if (l > room) return error.OutputTooSmall;
            @memcpy(dst[pos..][0..l], sc.literals[lit..][0..l]);
            pos += l;
            lit += l;
            if (m > room - l) return error.OutputTooSmall;
            lzvn.copyMatchExact(d, pos, dist, m);
            pos += m;
        }
    }
    return pos;
}

// ── Encoder ──────────────────────────────────────────────────────────────────

const HASH_BITS = lzvn.HASH_BITS;
const HASH_WIDTH = 4;
const GOOD_MATCH = 40;
const MAX_MATCH_LENGTH = 100 * MAX_M_VALUE;
const INVALID_POS: i32 = -4 * MAX_D_VALUE;
/// Inputs are encoded in independent segments of this size so positions fit
/// the 32-bit history table (the reference slides a window instead).
const SEGMENT = 1 << 30;

/// Per-call encoder state (~680 KiB). Caller owns it; reusable, no init
/// needed. The hash table doubles as LZVN's for small inputs.
pub const EncodeScratch = struct {
    /// History (four most recent positions + first 4 bytes per hash); also
    /// LZVN's table for small inputs.
    hist: lzvn.EncodeScratch,
    l_values: [MATCHES_PER_BLOCK]u32,
    m_values: [MATCHES_PER_BLOCK]u32,
    d_values: [MATCHES_PER_BLOCK]u32,
    literals: [LITERALS_PER_BLOCK]u8,
};

/// Output size that always suffices for `encode(src.len)`: the uncompressed
/// container, which `encode` falls back to when compression does not help.
pub fn encodeBound(n: usize) usize {
    const blocks = if (n == 0) 0 else (n + SEGMENT - 1) / SEGMENT;
    return n + 8 * blocks + 4;
}

const LzMatch = struct {
    pos: i64 = 0,
    ref: i64 = 0,
    length: u32 = 0,
};

const FseEncoder = struct {
    src: []const u8, // current segment
    src_end: i64,
    src_literal: i64,
    pending: LzMatch,
    n_matches: u32,
    n_literals: u32,
    dst: []u8,
    q: usize,
    sc: *EncodeScratch,
};

inline fn hashX(x: u32) usize {
    return @intCast((x *% 2654435761) >> (32 - HASH_BITS));
}

fn lBase(v: u32) u8 {
    if (v < 16) return @intCast(v);
    return 16 + @as(u8, @intFromBool(v >= 20)) + @intFromBool(v >= 28) + @intFromBool(v >= 60);
}
fn mBase(v: u32) u8 {
    if (v < 16) return @intCast(v);
    return 16 + @as(u8, @intFromBool(v >= 24)) + @intFromBool(v >= 56) + @intFromBool(v >= 312);
}
fn dBase(v: u32) u8 {
    // Symbols 4e..4e+3 (e >= 1) start at 2^(e+2) - 4 and step by 2^e.
    if (v < 4) return @intCast(v);
    const e: u5 = @intCast(31 - @clz(v + 4) - 2);
    return @intCast(4 * @as(u32, e) + ((v - ((@as(u32, 4) << e) - 4)) >> e));
}

const OutStream = struct {
    accum: u64 = 0,
    nbits: i32 = 0,

    inline fn push(o: *OutStream, n: i32, b: u64) void {
        o.accum |= b << @intCast(o.nbits);
        o.nbits += n;
    }
    /// Write whole bytes (always stores 8; caller guarantees room).
    inline fn flush(o: *OutStream, dst: []u8, q: *usize) void {
        const nbits = o.nbits & -8;
        store8(dst.ptr + q.*, o.accum);
        q.* += @intCast(nbits >> 3);
        o.accum = if (nbits >= 64) 0 else o.accum >> @intCast(nbits);
        o.nbits -= nbits;
    }
    /// Final partial byte; leaves nbits in [-7, 0].
    inline fn finish(o: *OutStream, dst: []u8, q: *usize) void {
        const nbits = (o.nbits + 7) & -8;
        store8(dst.ptr + q.*, o.accum);
        q.* += @intCast(nbits >> 3);
        o.accum = 0;
        o.nbits -= nbits;
    }
};

inline fn fseEncode(state: *u16, t: []const EncoderEntry, out: *OutStream, sym: usize) void {
    const s: i32 = state.*;
    const e = t[sym];
    const hi = s >= e.s0;
    const nbits: i32 = if (hi) e.k else e.k - 1;
    const delta: i32 = if (hi) e.delta0 else e.delta1;
    out.push(nbits, maskLow(@intCast(s), @intCast(nbits)));
    state.* = @intCast(delta + (s >> @intCast(nbits)));
}

inline fn setField(v: u32, comptime offset: u6) u64 {
    return @as(u64, v) << offset;
}

fn encodeFreqValue(value: u16, nbits: *u32) u32 {
    switch (value) {
        0 => { nbits.* = 2; return 0; },
        1 => { nbits.* = 2; return 2; },
        2 => { nbits.* = 3; return 1; },
        3 => { nbits.* = 3; return 5; },
        4 => { nbits.* = 5; return 3; },
        5 => { nbits.* = 5; return 11; },
        6 => { nbits.* = 5; return 19; },
        7 => { nbits.* = 5; return 27; },
        else => {},
    }
    if (value < 24) {
        nbits.* = 8;
        return 7 + (@as(u32, value - 8) << 4);
    }
    nbits.* = 14;
    return (@as(u32, value - 24) << 4) + 15;
}

/// Emit the buffered matches and literals as one bvx2 block. Returns false
/// (state unchanged) when the output is full.
fn encodeMatches(e: *FseEncoder) bool {
    if (e.n_literals == 0 and e.n_matches == 0) return true;
    const sc = e.sc;
    const dst = e.dst;
    const q0 = e.q;
    const n_literals0 = e.n_literals;
    const n_matches = e.n_matches;

    var ok = false;
    defer if (!ok) {
        // Undo the previous-distance substitution and the literal padding.
        var d_prev: u32 = 0;
        for (sc.d_values[0..n_matches]) |*dv| {
            if (dv.* == 0) dv.* = d_prev else d_prev = dv.*;
        }
        e.n_literals = n_literals0;
        e.q = q0;
    };

    while (e.n_literals & 3 != 0) : (e.n_literals += 1) sc.literals[e.n_literals] = 0;
    const n_literals = e.n_literals;
    {
        var d_prev: u32 = 0;
        for (sc.d_values[0..n_matches]) |*dv| {
            if (dv.* == d_prev) dv.* = 0 else d_prev = dv.*;
        }
    }

    var l_occ = [_]u32{0} ** L_SYMBOLS;
    var m_occ = [_]u32{0} ** M_SYMBOLS;
    var d_occ = [_]u32{0} ** D_SYMBOLS;
    var lit_occ = [_]u32{0} ** LITERAL_SYMBOLS;
    var l_sum: u32 = 0;
    var m_sum: u32 = 0;
    for (0..n_matches) |i| {
        l_sum += sc.l_values[i];
        m_sum += sc.m_values[i];
        l_occ[lBase(sc.l_values[i])] += 1;
        m_occ[mBase(sc.m_values[i])] += 1;
        d_occ[dBase(sc.d_values[i])] += 1;
    }
    for (sc.literals[0..n_literals]) |c| lit_occ[c] += 1;

    if (dst.len - e.q < V2_MAX_SIZE) return false;

    var freq: [N_FREQ]u16 = undefined;
    normalizeFreq(L_STATES, &l_occ, freq[0..20]);
    normalizeFreq(M_STATES, &m_occ, freq[20..40]);
    normalizeFreq(D_STATES, &d_occ, freq[40..104]);
    normalizeFreq(LITERAL_STATES, &lit_occ, freq[104..360]);

    // Variable-length frequency tables after the 32-byte fixed part.
    const hdr = e.q;
    var q = hdr + V2_FIXED_SIZE;
    {
        var accum: u32 = 0;
        var accum_nbits: u32 = 0;
        for (freq) |f| {
            var nbits: u32 = 0;
            const bits = encodeFreqValue(f, &nbits);
            accum |= bits << @intCast(accum_nbits);
            accum_nbits += nbits;
            while (accum_nbits >= 8) {
                dst[q] = @truncate(accum);
                q += 1;
                accum >>= 8;
                accum_nbits -= 8;
            }
        }
        if (accum_nbits > 0) {
            dst[q] = @truncate(accum);
            q += 1;
        }
    }
    const header_size: u32 = @intCast(q - hdr);

    var l_enc: [L_SYMBOLS]EncoderEntry = undefined;
    var m_enc: [M_SYMBOLS]EncoderEntry = undefined;
    var d_enc: [D_SYMBOLS]EncoderEntry = undefined;
    var lit_enc: [LITERAL_SYMBOLS]EncoderEntry = undefined;
    initEncoderTable(L_STATES, freq[0..20], &l_enc);
    initEncoderTable(M_STATES, freq[20..40], &m_enc);
    initEncoderTable(D_STATES, freq[40..104], &d_enc);
    initEncoderTable(LITERAL_STATES, freq[104..360], &lit_enc);

    // Literals, last to first so the decoder reads them first to last.
    const lit_start = q;
    var lit_state = [4]u16{ 0, 0, 0, 0 };
    var literal_bits: i32 = 0;
    {
        var out: OutStream = .{};
        var i: usize = n_literals;
        while (i > 0) {
            if (dst.len - q < 16) return false;
            i -= 4;
            fseEncode(&lit_state[3], &lit_enc, &out, sc.literals[i + 3]);
            fseEncode(&lit_state[2], &lit_enc, &out, sc.literals[i + 2]);
            fseEncode(&lit_state[1], &lit_enc, &out, sc.literals[i + 1]);
            fseEncode(&lit_state[0], &lit_enc, &out, sc.literals[i + 0]);
            out.flush(dst, &q);
        }
        if (dst.len - q < 8) return false;
        out.finish(dst, &q);
        literal_bits = out.nbits;
    }
    const n_literal_payload: u32 = @intCast(q - lit_start);

    // L, M, D triples, last to first, after 8 zero bytes of padding.
    const lmd_start = q;
    var l_state: u16 = 0;
    var m_state: u16 = 0;
    var d_state: u16 = 0;
    var lmd_bits: i32 = 0;
    {
        if (dst.len - q < 8) return false;
        store8(dst.ptr + q, 0);
        q += 8;
        var out: OutStream = .{};
        var i: usize = n_matches;
        while (i > 0) {
            if (dst.len - q < 16) return false;
            i -= 1;
            const dv = sc.d_values[i];
            const dsym = dBase(dv);
            out.push(d_extra_bits[dsym], dv - @as(u32, @intCast(d_base_value[dsym])));
            fseEncode(&d_state, &d_enc, &out, dsym);
            const mv = sc.m_values[i];
            const msym = mBase(mv);
            out.push(m_extra_bits[msym], mv - @as(u32, @intCast(m_base_value[msym])));
            fseEncode(&m_state, &m_enc, &out, msym);
            const lv = sc.l_values[i];
            const lsym = lBase(lv);
            out.push(l_extra_bits[lsym], lv - @as(u32, @intCast(l_base_value[lsym])));
            fseEncode(&l_state, &l_enc, &out, lsym);
            out.flush(dst, &q);
        }
        if (dst.len - q < 8) return false;
        out.finish(dst, &q);
        lmd_bits = out.nbits;
    }
    const n_lmd_payload: u32 = @intCast(q - lmd_start);

    // Fixed header fields.
    store4(dst.ptr + hdr, MAGIC_V2);
    store4(dst.ptr + hdr + 4, l_sum + m_sum);
    store8(dst.ptr + hdr + 8, setField(n_literals, 0) | setField(n_literal_payload, 20) |
        setField(n_matches, 40) | setField(@intCast(7 + literal_bits), 60));
    store8(dst.ptr + hdr + 16, setField(lit_state[0], 0) | setField(lit_state[1], 10) |
        setField(lit_state[2], 20) | setField(lit_state[3], 30) |
        setField(n_lmd_payload, 40) | setField(@intCast(7 + lmd_bits), 60));
    store8(dst.ptr + hdr + 24, setField(header_size, 0) | setField(l_state, 32) |
        setField(m_state, 42) | setField(d_state, 52));

    ok = true;
    e.q = q;
    e.n_literals = 0;
    e.n_matches = 0;
    return true;
}

/// Buffer one (L, M, D) triple and its literals. False when buffers are full.
fn pushLmd(e: *FseEncoder, l: u32, m: u32, dv: u32) bool {
    if (e.n_matches + 1 + 8 > MATCHES_PER_BLOCK) return false;
    if (e.n_literals + l + 16 > LITERALS_PER_BLOCK) return false;
    const n = e.n_matches;
    e.n_matches += 1;
    e.sc.l_values[n] = l;
    e.sc.m_values[n] = m;
    e.sc.d_values[n] = dv;
    const from: usize = @intCast(e.src_literal);
    if (from + l + 16 <= e.src.len) {
        // Wide copy; the 16-byte margin was reserved by the check above.
        var i: usize = 0;
        while (i < l) : (i += 16) copy16(@as([*]u8, &e.sc.literals) + e.n_literals + i, e.src.ptr + from + i);
    } else {
        @memcpy(e.sc.literals[e.n_literals..][0..l], e.src[from..][0..l]);
    }
    e.n_literals += l;
    e.src_literal += l + m;
    return true;
}

/// Split a match into triples within the L/M limits. Atomic: on failure the
/// state is restored.
fn pushMatch(e: *FseEncoder, mt: *const LzMatch) bool {
    const n_matches0 = e.n_matches;
    const n_literals0 = e.n_literals;
    const src_literal0 = e.src_literal;
    var l: u32 = @intCast(mt.pos - e.src_literal);
    var m: u32 = mt.length;
    const dv: u32 = @intCast(mt.pos - mt.ref);
    const ok = blk: {
        while (l > MAX_L_VALUE) {
            if (!pushLmd(e, MAX_L_VALUE, 0, 1)) break :blk false;
            l -= MAX_L_VALUE;
        }
        while (m > MAX_M_VALUE) {
            if (!pushLmd(e, l, MAX_M_VALUE, dv)) break :blk false;
            l = 0;
            m -= MAX_M_VALUE;
        }
        if (l > 0 or m > 0) {
            if (!pushLmd(e, l, m, dv)) break :blk false;
        }
        break :blk true;
    };
    if (!ok) {
        e.n_matches = n_matches0;
        e.n_literals = n_literals0;
        e.src_literal = src_literal0;
    }
    return ok;
}

fn backendMatch(e: *FseEncoder, mt: *const LzMatch) bool {
    if (pushMatch(e, mt)) return true;
    if (!encodeMatches(e)) return false;
    return pushMatch(e, mt);
}

fn backendLiterals(e: *FseEncoder, l: i64) bool {
    const pos = e.src_literal + l;
    const mt: LzMatch = .{ .pos = pos, .ref = pos - 1, .length = 0 };
    return backendMatch(e, &mt);
}

/// Match finder over the whole segment (lzfse_encode_base).
fn encodeBase(e: *FseEncoder) bool {
    const table = &e.sc.hist.table;
    const src = e.src;
    const sp = src.ptr;
    const encode_end = e.src_end - 8;
    var pos: i64 = 0;
    while (pos < encode_end) : (pos += 1) {
        const upos: usize = @intCast(pos);
        const x = load4(sp + upos);
        const hidx = hashX(x);
        const hl = table[hidx];
        defer table[hidx] = .{
            .indices = .{ @intCast(pos), hl.indices[0], hl.indices[1], hl.indices[2] },
            .values = .{ x, hl.values[0], hl.values[1], hl.values[2] },
        };

        if (pos < e.src_literal) continue; // inside a match already taken

        var incoming: LzMatch = .{ .pos = pos, .ref = 0, .length = 0 };
        inline for (0..HASH_WIDTH) |k| hash_way: {
            if (hl.values[k] != x) break :hash_way;
            const ref: i64 = hl.indices[k];
            if (ref + MAX_D_VALUE < pos) break :hash_way; // too far (or invalid)
            const uref: usize = @intCast(ref);
            var length: u32 = 4;
            const max_length: u32 = @intCast(e.src_end - pos - 8);
            while (length < max_length) {
                const dd = load8(sp + uref + length) ^ load8(sp + upos + length);
                if (dd == 0) {
                    length += 8;
                    continue;
                }
                length += @ctz(dd) >> 3;
                break;
            }
            if (length > incoming.length) {
                incoming.length = length;
                incoming.ref = ref;
            }
        }

        if (incoming.length == 0) {
            if (pos - e.src_literal > 8 * MAX_L_VALUE) {
                if (e.pending.length > 0) {
                    if (!backendMatch(e, &e.pending)) return false;
                    e.pending = .{};
                } else {
                    if (!backendLiterals(e, MAX_L_VALUE)) return false;
                }
            }
            continue;
        }

        if (incoming.length > MAX_MATCH_LENGTH) incoming.length = MAX_MATCH_LENGTH;
        while (incoming.pos > e.src_literal and incoming.ref > 0 and
            src[@intCast(incoming.ref - 1)] == src[@intCast(incoming.pos - 1)])
        {
            incoming.pos -= 1;
            incoming.ref -= 1;
        }
        incoming.length += @intCast(pos - incoming.pos);

        if (incoming.length >= GOOD_MATCH) {
            if (!backendMatch(e, &incoming)) return false;
            e.pending = .{};
            continue;
        }
        if (e.pending.length == 0) {
            e.pending = incoming;
            continue;
        }
        if (e.pending.pos + e.pending.length <= incoming.pos) {
            if (!backendMatch(e, &e.pending)) return false;
            e.pending = incoming;
            continue;
        }
        if (incoming.length > e.pending.length) {
            if (!backendMatch(e, &incoming)) return false;
        } else {
            if (!backendMatch(e, &e.pending)) return false;
        }
        e.pending = .{};
    }
    return true;
}

/// Compress one segment into LZFSE blocks at dst[q..] (no end marker).
fn encodeSegment(dst: []u8, q: usize, seg: []const u8, sc: *EncodeScratch) ?usize {
    const empty: lzvn.Entry = .{
        .indices = .{ INVALID_POS, INVALID_POS, INVALID_POS, INVALID_POS },
        .values = .{ 0, 0, 0, 0 },
    };
    for (&sc.hist.table) |*t| t.* = empty;
    var e: FseEncoder = .{
        .src = seg,
        .src_end = @intCast(seg.len),
        .src_literal = 0,
        .pending = .{},
        .n_matches = 0,
        .n_literals = 0,
        .dst = dst,
        .q = q,
        .sc = sc,
    };
    if (!encodeBase(&e)) return null;
    if (e.pending.length > 0) {
        if (!backendMatch(&e, &e.pending)) return null;
        e.pending = .{};
    }
    const rest = e.src_end - e.src_literal;
    if (rest > 0 and !backendLiterals(&e, rest)) return null;
    if (!encodeMatches(&e)) return null;
    return e.q;
}

fn encodeUncompressed(dst: []u8, src: []const u8) EncodeError!usize {
    if (dst.len < encodeBound(src.len)) return error.OutputTooSmall;
    var q: usize = 0;
    var p: usize = 0;
    while (p < src.len) {
        const n = @min(src.len - p, SEGMENT);
        store4(dst.ptr + q, MAGIC_RAW);
        store4(dst.ptr + q + 4, @intCast(n));
        q += 8;
        @memcpy(dst[q..][0..n], src[p..][0..n]);
        q += n;
        p += n;
    }
    store4(dst.ptr + q, MAGIC_END);
    return q + 4;
}

/// Compress `src` into an LZFSE stream in `dst` and return its size.
/// Inputs under 4 KiB become a single LZVN block; larger ones LZFSE (bvx2)
/// blocks; whatever does not shrink is stored uncompressed (bvx-). Output is
/// accepted by Apple's decoder. `encodeBound(src.len)` bytes always suffice.
pub fn encode(dst: []u8, src: []const u8, scratch: *EncodeScratch) EncodeError!usize {
    if (src.len >= lzvn.MIN_SRC_SIZE and src.len < LZVN_THRESHOLD) {
        if (dst.len > 16) {
            if (lzvn.encode(dst[12 .. dst.len - 4], src, &scratch.hist)) |sz| {
                if (sz < src.len) {
                    store4(dst.ptr, MAGIC_LZVN);
                    store4(dst.ptr + 4, @intCast(src.len));
                    store4(dst.ptr + 8, @intCast(sz));
                    store4(dst.ptr + 12 + sz, MAGIC_END);
                    return sz + 16;
                }
            } else |_| {}
        }
    } else if (src.len >= LZVN_THRESHOLD) {
        var q: usize = 0;
        var p: usize = 0;
        const fits = while (p < src.len) {
            const n = @min(src.len - p, SEGMENT);
            q = encodeSegment(dst, q, src[p..][0..n], scratch) orelse break false;
            p += n;
        } else true;
        if (fits and dst.len - q >= 4) {
            store4(dst.ptr + q, MAGIC_END);
            q += 4;
            if (q < encodeBound(src.len)) return q;
        }
    }
    return encodeUncompressed(dst, src);
}

// ── Tests ────────────────────────────────────────────────────────────────────

const T = lzvn.testing_util;

var t_dscratch: DecodeScratch = undefined;
var t_escratch: EncodeScratch = undefined;
const T_MAX = (1 << 20) + 300 * 1024;
var t_in: [T_MAX]u8 = undefined;
var t_enc: [T_MAX + 4096]u8 = undefined;
var t_out: [T_MAX + 64]u8 = undefined;

fn roundTrip(data: []const u8) !usize {
    const n = try encode(&t_enc, data, &t_escratch);
    try T.expect(n <= encodeBound(data.len));
    try T.expect((try decodedSize(t_enc[0..n])) == data.len);
    const m = try decode(t_out[0..data.len], t_enc[0..n], &t_dscratch);
    try T.expect(m == data.len);
    try T.expect(T.eqlBytes(t_out[0..m], data));
    if (data.len > 0) {
        if (decode(t_out[0 .. data.len - 1], t_enc[0..n], &t_dscratch)) |_| return error.TestUnexpectedResult else |err| try T.expect(err == error.OutputTooSmall);
    }
    return n;
}

test "lzfse: L/M/D symbol mapping inverts the base tables" {
    var v: u32 = 0;
    while (v <= MAX_D_VALUE) : (v += 1) {
        const sym = dBase(v);
        const base: u32 = @intCast(d_base_value[sym]);
        try T.expect((base <= v and v - base < (@as(u32, 1) << @intCast(d_extra_bits[sym]))) or (sym == 0 and v == 0));
    }
    v = 0;
    while (v <= MAX_L_VALUE) : (v += 1) {
        const sym = lBase(v);
        try T.expect(@as(u32, @intCast(l_base_value[sym])) <= v and v - @as(u32, @intCast(l_base_value[sym])) < (@as(u32, 1) << @intCast(l_extra_bits[sym])));
    }
    v = 0;
    while (v <= MAX_M_VALUE) : (v += 1) {
        const sym = mBase(v);
        try T.expect(@as(u32, @intCast(m_base_value[sym])) <= v and v - @as(u32, @intCast(m_base_value[sym])) < (@as(u32, 1) << @intCast(m_extra_bits[sym])));
    }
}

test "lzfse: fixed vectors" {
    var out: [64]u8 = undefined;
    // Empty stream.
    try T.expect((try decode(&out, "bvx$", &t_dscratch)) == 0);
    // Uncompressed block.
    const raw = "bvx-\x05\x00\x00\x00hellobvx$";
    try T.expect((try decode(&out, raw, &t_dscratch)) == 5);
    try T.expect(T.eqlBytes(out[0..5], "hello"));
    // LZVN block: sml_l "ab", sml_d L=0 M=4 D=2, eos.
    const vn = "bvxn\x06\x00\x00\x00\x0d\x00\x00\x00\xe2ab\x08\x02\x06\x00\x00\x00\x00\x00\x00\x00bvx$";
    try T.expect((try decode(&out, vn, &t_dscratch)) == 6);
    try T.expect(T.eqlBytes(out[0..6], "ababab"));
    // Two blocks; the LZVN block's match reaches into the raw block's bytes.
    const two = "bvx-\x02\x00\x00\x00xybvxn\x04\x00\x00\x00\x0a\x00\x00\x00\x08\x02\x06\x00\x00\x00\x00\x00\x00\x00bvx$";
    try T.expect((try decode(&out, two, &t_dscratch)) == 6);
    try T.expect(T.eqlBytes(out[0..6], "xyxyxy"));
    try T.expect((try decodedSize(two)) == 6);
}

test "lzfse: bvx1 (uncompressed-header) blocks decode" {
    // Re-serialise each bvx2 header of a reference stream as the 772-byte v1
    // header; payloads are unchanged.
    const v2 = @embedFile("testdata/lines.lzfse");
    var si: usize = 0;
    var q: usize = 0;
    var blocks: usize = 0;
    while (load4(v2.ptr + si) == MAGIC_V2) : (blocks += 1) {
        var h: Header = .{};
        const hs = try parseV2(v2[si..], &h);
        const payload = h.n_literal_payload_bytes + h.n_lmd_payload_bytes;
        const o = t_enc[q..].ptr;
        @memset(t_enc[q..][0..V1_HEADER_SIZE], 0);
        store4(o, MAGIC_V1);
        store4(o + 4, h.n_raw_bytes);
        store4(o + 8, payload);
        store4(o + 12, h.n_literals);
        store4(o + 16, h.n_matches);
        store4(o + 20, h.n_literal_payload_bytes);
        store4(o + 24, h.n_lmd_payload_bytes);
        store4(o + 28, @bitCast(h.literal_bits));
        for (0..4) |i| lzvn.store2(o + 32 + 2 * i, h.literal_state[i]);
        store4(o + 40, @bitCast(h.lmd_bits));
        lzvn.store2(o + 44, h.l_state);
        lzvn.store2(o + 46, h.m_state);
        lzvn.store2(o + 48, h.d_state);
        for (0..N_FREQ) |i| lzvn.store2(o + 50 + 2 * i, h.freq[i]);
        q += V1_HEADER_SIZE;
        @memcpy(t_enc[q..][0..payload], v2[si + hs ..][0..payload]);
        q += payload;
        si += hs + payload;
    }
    try T.expect(blocks > 1);
    @memcpy(t_enc[q..][0..4], "bvx$");
    q += 4;
    const n_v2 = try decode(&t_in, v2, &t_dscratch);
    const n_v1 = try decode(&t_out, t_enc[0..q], &t_dscratch);
    try T.expect(n_v1 == n_v2 and T.eqlBytes(t_out[0..n_v1], t_in[0..n_v2]));
    try T.expect((try decodedSize(t_enc[0..q])) == n_v2);
    // A v1 header with an out-of-range state is corrupt.
    lzvn.store2(t_enc[0..].ptr + 44, L_STATES);
    try T.expect(if (decode(&t_out, t_enc[0..q], &t_dscratch)) |_| false else |e| e == error.Corrupt);
}

test "lzfse: LMD payload without the encoder's 8-byte pad decodes" {
    // Apple's reference encoder pads the L/M/D payload with 8 leading zero
    // bytes; other producers need not. Strip the pad from every block of a
    // multi-block stream: the readers must then refill from the bytes before
    // the payload (the literal payload) without failing.
    const v2 = @embedFile("testdata/lines.lzfse");
    var si: usize = 0;
    var q: usize = 0;
    while (load4(v2.ptr + si) == MAGIC_V2) {
        var h: Header = .{};
        const hs = try parseV2(v2[si..], &h);
        const lit_n = h.n_literal_payload_bytes;
        const lmd_n = h.n_lmd_payload_bytes;
        for (v2[si + hs + lit_n ..][0..8]) |b| try T.expect(b == 0);
        @memcpy(t_enc[q..][0 .. hs + lit_n], v2[si..][0 .. hs + lit_n]);
        const v1_field = load8(v2.ptr + si + 16);
        const mask: u64 = ((@as(u64, 1) << 20) - 1) << 40;
        store8(t_enc[q..].ptr + 16, (v1_field & ~mask) | (@as(u64, lmd_n - 8) << 40));
        @memcpy(t_enc[q + hs + lit_n ..][0 .. lmd_n - 8], v2[si + hs + lit_n + 8 ..][0 .. lmd_n - 8]);
        q += hs + lit_n + lmd_n - 8;
        si += hs + lit_n + lmd_n;
    }
    @memcpy(t_enc[q..][0..4], "bvx$");
    q += 4;
    const n_ref = try decode(&t_in, v2, &t_dscratch);
    const n = try decode(&t_out, t_enc[0..q], &t_dscratch);
    try T.expect(n == n_ref and T.eqlBytes(t_out[0..n], t_in[0..n_ref]));
}

test "lzfse: errors are exact" {
    var out: [64]u8 = undefined;
    const E = Error;
    const cases = [_]struct { s: []const u8, e: E }{
        .{ .s = "", .e = error.Truncated },
        .{ .s = "bvx", .e = error.Truncated },
        .{ .s = "bvx-\x05\x00\x00\x00hel", .e = error.Truncated },
        .{ .s = "bvx-\x05\x00\x00\x00hello", .e = error.Truncated }, // no end marker
        .{ .s = "bvxQ", .e = error.Corrupt },
        .{ .s = "bvxn\x06\x00\x00\x00\x0d\x00\x00\x00\xe2ab\x08\x03\x06\x00\x00\x00\x00\x00\x00\x00bvx$", .e = error.Corrupt }, // D > output
        .{ .s = "bvxn\x07\x00\x00\x00\x0d\x00\x00\x00\xe2ab\x08\x02\x06\x00\x00\x00\x00\x00\x00\x00bvx$", .e = error.Corrupt }, // n_raw wrong
        .{ .s = "bvx2\x00\x00\x00\x00", .e = error.Truncated },
    };
    for (cases) |c| {
        if (decode(&out, c.s, &t_dscratch)) |_| return error.TestUnexpectedResult else |err| try T.expect(err == c.e);
    }
    var small: [3]u8 = undefined;
    try T.expect(if (decode(&small, "bvx-\x05\x00\x00\x00hellobvx$", &t_dscratch)) |_| false else |e| e == error.OutputTooSmall);
}

test "lzfse: round trips of varied data" {
    var r = T.Rng{ .s = 7 };
    // Tiny inputs (raw / LZVN paths).
    for ([_]usize{ 0, 1, 2, 7, 8, 9, 100, 4095, 4096, 4097 }) |n| {
        T.fillText(&r, t_in[0..n]);
        _ = try roundTrip(t_in[0..n]);
    }
    _ = try roundTrip("x");
    // Highly repetitive, 1 MiB+.
    @memset(t_in[0..T_MAX], 'A');
    const n_rep = try roundTrip(t_in[0..T_MAX]);
    try T.expect(n_rep < 2000);
    // Periodic data at many distances (exercises the small-distance copies).
    for ([_]usize{ 2, 3, 4, 5, 6, 7, 8, 12, 16, 31, 4000, 70000 }) |period| {
        r.fill(t_in[0..period]);
        var i: usize = period;
        while (i < 600 * 1024) : (i += 1) t_in[i] = t_in[i - period];
        _ = try roundTrip(t_in[0 .. 600 * 1024]);
    }
    // Random (falls back to uncompressed).
    r.fill(t_in[0 .. 1 << 20]);
    const n_rand = try roundTrip(t_in[0 .. 1 << 20]);
    try T.expect(n_rand == (1 << 20) + 12);
    // Text-like 1 MiB+ (several LZFSE blocks).
    T.fillText(&r, t_in[0..T_MAX]);
    const n_text = try roundTrip(t_in[0..T_MAX]);
    try T.expect(n_text < T_MAX / 3);
    // Mixed: random islands inside text.
    var off: usize = 0;
    while (off + 5000 < T_MAX) : (off += 37000) r.fill(t_in[off..][0..5000]);
    _ = try roundTrip(t_in[0..T_MAX]);
}

test "lzfse: corrupted streams are rejected without crashing" {
    var r = T.Rng{ .s = 99 };
    T.fillText(&r, t_in[0 .. 200 * 1024]);
    const n = try encode(&t_enc, t_in[0 .. 200 * 1024], &t_escratch);
    try T.expect(load4(&t_enc) == MAGIC_V2);
    var copy: [200 * 1024]u8 = undefined;
    // Every truncation point near the start/end and a sample in between.
    var cut: usize = 0;
    while (cut < n) : (cut += if (cut < 1024 or n - cut < 1024) 1 else 997) {
        if (decode(&t_out, t_enc[0..cut], &t_dscratch)) |_| return error.TestUnexpectedResult else |err| try T.expect(err == error.Truncated);
    }
    // Bit flips and byte smashes: must return (any result), never crash.
    for (0..3000) |_| {
        @memcpy(copy[0..n], t_enc[0..n]);
        const flips = 1 + r.next() % 4;
        for (0..flips) |_| {
            const at = if (r.next() % 2 == 0) r.next() % @min(n, 800) else r.next() % n;
            copy[at] ^= @as(u8, 1) << @intCast(r.next() % 8);
        }
        _ = decode(t_out[0 .. 200 * 1024], copy[0..n], &t_dscratch) catch {};
        _ = decodedSize(copy[0..n]) catch {};
    }
}
