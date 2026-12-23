// LZVN — Apple's byte-oriented LZ77 codec: decoder and encoder.
//
// Pure Sig, zero allocator, freestanding. Buffer in, buffer out; the encoder
// takes a caller-provided scratch table. LZVN is used on its own (raw LZVN
// streams, e.g. libcompression's COMPRESSION_LZVN payloads and some
// Assets.car renditions) and inside LZFSE containers as `bvxn` blocks (see
// lzfse.sig).
//
// Layer 0 (Core): pure computation, no platform deps.
//
// Ported from Apple's reference LZFSE/LZVN implementation,
// https://github.com/lzfse/lzfse (lzvn_decode_base.c, lzvn_encode_base.c),
// which carries this licence:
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
//   const n = try lzvn.decode(out, compressed);          // raw LZVN stream
//   var scratch: lzvn.EncodeScratch = undefined;         // 512 KiB, reusable
//   const m = try lzvn.encode(out, plain, &scratch);
//
// Stream format (one opcode byte, then operands, then 0..3 or more literal
// bytes). L = literal length, M = match length, D = match distance:
//   sml_d  LLMMMDDD DDDDDDDD lit[L]          L 0..3, M 3..10, D < 1536
//   med_d  101LLMMM DDDDDDMM DDDDDDDD lit[L] L 0..3, M 3..34,  D < 16384
//   lrg_d  LLMMM111 DDDDDDDD DDDDDDDD lit[L] L 0..3, M 3..10,  D < 65536
//   pre_d  LLMMM110 lit[L]                   previous D
//   sml_m  1111MMMM                          M 1..15, previous D
//   lrg_m  11110000 MMMMMMMM                 M 16..271, previous D
//   sml_l  1110LLLL lit[L]                   L 1..15
//   lrg_l  11100000 LLLLLLLL lit[L]          L 16..271
//   nop    00001110 / 00010110
//   eos    00000110 + 7 zero bytes           end of stream

const builtin = @import("builtin");

// ── Public Types ─────────────────────────────────────────────────────────────

pub const Error = error{
    /// The input ended before the end-of-stream opcode.
    Truncated,
    /// Undefined opcode, or a match distance reaching before the output.
    Corrupt,
    /// The decoded data does not fit in the output buffer.
    OutputTooSmall,
};

pub const EncodeError = error{
    /// The output buffer cannot hold the encoded stream.
    OutputTooSmall,
    /// LZVN keeps 32-bit positions; inputs must be below 2 GiB.
    InputTooLarge,
};

/// Result of decoding one LZVN stream into a window of a larger buffer.
pub const RangeResult = struct {
    /// Bytes of `src` consumed, including the 8-byte end-of-stream opcode.
    src_used: usize,
    /// Output position after the stream (`dst[dst_start..dst_pos]` is new).
    dst_pos: usize,
};

/// Hash table entry: the four most recent positions with a given hash and the
/// first four bytes found at each. Shared by the LZFSE encoder (lzfse.sig).
pub const Entry = struct {
    indices: [4]i32,
    values: [4]u32,
};

pub const HASH_BITS = 14;
pub const HASH_VALUES = 1 << HASH_BITS;

/// Encoder scratch, 512 KiB. Caller owns it (static, arena, stack of a big
/// thread); no initialisation needed, `encode` resets what it uses.
pub const EncodeScratch = struct {
    table: [HASH_VALUES]Entry,
};

/// Worst-case size of `encode` output for `n` input bytes: the literal-only
/// stream (271-byte runs with a 2-byte opcode each) plus the 8-byte end mark.
/// `encode` falls back to that stream whenever matching would not beat it.
pub fn encodeBound(n: usize) usize {
    const r = n % 271;
    const tail: usize = if (r > 15) 2 else if (r > 0) 1 else 0;
    return n + (n / 271) * 2 + tail + 8;
}

// ── Little-endian unaligned access ───────────────────────────────────────────

const native_le = builtin.cpu.arch.endian() == .little;

pub inline fn load2(p: [*]const u8) u16 {
    const v = @as(*align(1) const u16, @ptrCast(p)).*;
    return if (native_le) v else @byteSwap(v);
}
pub inline fn load4(p: [*]const u8) u32 {
    const v = @as(*align(1) const u32, @ptrCast(p)).*;
    return if (native_le) v else @byteSwap(v);
}
pub inline fn load8(p: [*]const u8) u64 {
    const v = @as(*align(1) const u64, @ptrCast(p)).*;
    return if (native_le) v else @byteSwap(v);
}
pub inline fn store2(p: [*]u8, v: u16) void {
    @as(*align(1) u16, @ptrCast(p)).* = if (native_le) v else @byteSwap(v);
}
pub inline fn store4(p: [*]u8, v: u32) void {
    @as(*align(1) u32, @ptrCast(p)).* = if (native_le) v else @byteSwap(v);
}
pub inline fn store8(p: [*]u8, v: u64) void {
    @as(*align(1) u64, @ptrCast(p)).* = if (native_le) v else @byteSwap(v);
}
/// Raw 8/16-byte moves (byte order irrelevant).
pub inline fn copy8(d: [*]u8, s: [*]const u8) void {
    @as(*align(1) u64, @ptrCast(d)).* = @as(*align(1) const u64, @ptrCast(s)).*;
}
pub inline fn copy16(d: [*]u8, s: [*]const u8) void {
    @as(*align(1) @Vector(16, u8), @ptrCast(d)).* = @as(*align(1) const @Vector(16, u8), @ptrCast(s)).*;
}

pub inline fn copy4(d: [*]u8, s: [*]const u8) void {
    @as(*align(1) u32, @ptrCast(d)).* = @as(*align(1) const u32, @ptrCast(s)).*;
}

// For a match distance below 8 (LZ4's trick): after copying 4 bytes one at a
// time and 4 more from an adjusted source, the source sits a multiple of the
// distance that is >= 8 behind, so plain 8-byte moves reproduce the period.
const small_inc = [8]usize{ 0, 1, 2, 1, 0, 4, 4, 4 };
const small_dec = [8]usize{ 0, 0, 0, 0, 0, 1, 2, 3 }; // subtract
const small_add = [8]usize{ 0, 0, 0, 1, 4, 0, 0, 0 }; // add back

/// LZ match copy `d[pos..pos+m] = d[pos-dist..]` with forward-overlap
/// semantics. Needs `pos >= dist`, `dist >= 1`, `m >= 1` and 16 writable
/// bytes of slack past `pos + m`: it may write up to 16 extra bytes there.
pub inline fn copyMatchFast(d: [*]u8, pos: usize, dist: usize, m: usize) void {
    var o = pos;
    const end = pos + m;
    if (dist >= 16) {
        while (o < end) : (o += 16) copy16(d + o, d + o - dist);
    } else if (dist >= 8 or dist >= m) {
        // dist >= m: a single load covers the whole (short) match.
        while (o < end) : (o += 8) copy8(d + o, d + o - dist);
    } else {
        var src = o - dist;
        d[o] = d[src];
        d[o + 1] = d[src + 1];
        d[o + 2] = d[src + 2];
        d[o + 3] = d[src + 3];
        src += small_inc[dist];
        copy4(d + o + 4, d + src);
        src = src + small_add[dist] - small_dec[dist];
        o += 8;
        while (o < end) : ({
            o += 8;
            src += 8;
        }) copy8(d + o, d + src);
    }
}

/// Exact byte-by-byte LZ match copy (no slack needed).
pub inline fn copyMatchExact(d: [*]u8, pos: usize, dist: usize, m: usize) void {
    var i: usize = 0;
    while (i < m) : (i += 1) d[pos + i] = d[pos + i - dist];
}

// ── Opcode classes ───────────────────────────────────────────────────────────

const Op = enum(u8) { sml_d, med_d, lrg_d, pre_d, sml_m, lrg_m, sml_l, lrg_l, nop, eos, udef };

fn classify(o: usize) Op {
    if (o >= 0xF0) return if (o == 0xF0) .lrg_m else .sml_m;
    if (o >= 0xE0) return if (o == 0xE0) .lrg_l else .sml_l;
    if (o >= 0xA0 and o < 0xC0) return .med_d;
    if ((o >= 0x70 and o < 0x80) or (o >= 0xD0 and o < 0xE0)) return .udef;
    return switch (o & 7) {
        7 => .lrg_d,
        6 => if (o == 6) .eos else if (o == 14 or o == 22) .nop else if (o < 64) .udef else .pre_d,
        else => .sml_d,
    };
}

const FAST_SRC: usize = 3 + 271 + 32;
const FAST_DST: usize = 271 + 271 + 64;

const op_table: [256]Op = blk: {
    var t: [256]Op = undefined;
    for (0..256) |i| t[i] = classify(i);
    break :blk t;
};

// ── Decoder ──────────────────────────────────────────────────────────────────

/// Decode a raw LZVN stream (ending in the end-of-stream opcode) into `dst`.
/// Returns the number of bytes written. Bytes of `src` after the
/// end-of-stream opcode are ignored.
pub fn decode(dst: []u8, src: []const u8) Error!usize {
    const r = try decodeRange(dst, 0, dst.len, src);
    return r.dst_pos;
}

/// Decode one LZVN stream from `src` into `dst[dst_start..dst_end]`. Matches
/// may reach back before `dst_start` (down to `dst[0]`), which is how LZFSE
/// `bvxn` blocks continue the output of earlier blocks. Nothing outside
/// `dst[dst_start..dst_end]` is written.
pub fn decodeRange(dst: []u8, dst_start: usize, dst_end: usize, src: []const u8) Error!RangeResult {
    if (dst_end > dst.len or dst_start > dst_end) return error.OutputTooSmall;
    const d = dst.ptr;
    const s = src.ptr;
    const slen = src.len;
    var si: usize = 0;
    var pos: usize = dst_start;
    var dprev: usize = 0;

    while (true) {
        // Fast loop: far from the end of both buffers no opcode can run past
        // either (an op moves at most 3 + 271 source and 271 + 271 output
        // bytes), so only the match distance needs checking. Wide moves may
        // scribble up to 16 bytes past the current op; later ops overwrite
        // them, and they never leave dst[dst_start..dst_end].
        while (dst_end - pos >= FAST_DST and slen - si >= FAST_SRC) {
            const opc = s[si];
            var lit: usize = undefined;
            var m: usize = undefined;
            switch (op_table[opc]) {
                .sml_d => {
                    lit = opc >> 6;
                    m = ((opc >> 3) & 7) + 3;
                    dprev = (@as(usize, opc & 7) << 8) | s[si + 1];
                    si += 2;
                },
                .med_d => {
                    lit = (opc >> 3) & 3;
                    const w = load2(s + si + 1);
                    m = ((@as(usize, opc & 7) << 2) | (w & 3)) + 3;
                    dprev = w >> 2;
                    si += 3;
                },
                .lrg_d => {
                    lit = opc >> 6;
                    m = ((opc >> 3) & 7) + 3;
                    dprev = load2(s + si + 1);
                    si += 3;
                },
                .pre_d => {
                    lit = opc >> 6;
                    m = ((opc >> 3) & 7) + 3;
                    si += 1;
                },
                .sml_m => {
                    lit = 0;
                    m = opc & 15;
                    si += 1;
                },
                .lrg_m => {
                    lit = 0;
                    m = @as(usize, s[si + 1]) + 16;
                    si += 2;
                },
                .sml_l => {
                    lit = opc & 15;
                    copy16(d + pos, s + si + 1);
                    pos += lit;
                    si += 1 + lit;
                    continue;
                },
                .lrg_l => {
                    lit = @as(usize, s[si + 1]) + 16;
                    si += 2;
                    var i: usize = 0;
                    while (i < lit) : (i += 16) copy16(d + pos + i, s + si + i);
                    pos += lit;
                    si += lit;
                    continue;
                },
                .nop => {
                    si += 1;
                    continue;
                },
                .eos, .udef => break, // handled by the careful step below
            }
            copy4(d + pos, s + si);
            pos += lit;
            si += lit;
            if (dprev == 0 or dprev > pos) return error.Corrupt;
            copyMatchFast(d, pos, dprev, m);
            pos += m;
        }

        // Careful step: one opcode with full bounds checks.
        // Every opcode needs its first byte; all but eos also need the first
        // byte of the next opcode, which the `<=` checks below enforce.
        if (si >= slen) return error.Truncated;
        const opc = s[si];
        var lit: usize = 0;
        var m: usize = 0;
        var oplen: usize = undefined;
        switch (op_table[opc]) {
            .sml_d => {
                oplen = 2;
                lit = opc >> 6;
                m = ((opc >> 3) & 7) + 3;
                if (slen - si <= oplen + lit) return error.Truncated;
                dprev = (@as(usize, opc & 7) << 8) | s[si + 1];
            },
            .med_d => {
                oplen = 3;
                lit = (opc >> 3) & 3;
                if (slen - si <= oplen + lit) return error.Truncated;
                const w = load2(s + si + 1);
                m = ((@as(usize, opc & 7) << 2) | (w & 3)) + 3;
                dprev = w >> 2;
            },
            .lrg_d => {
                oplen = 3;
                lit = opc >> 6;
                m = ((opc >> 3) & 7) + 3;
                if (slen - si <= oplen + lit) return error.Truncated;
                dprev = load2(s + si + 1);
            },
            .pre_d => {
                oplen = 1;
                lit = opc >> 6;
                m = ((opc >> 3) & 7) + 3;
                if (slen - si <= oplen + lit) return error.Truncated;
            },
            .sml_m => {
                oplen = 1;
                if (slen - si <= oplen) return error.Truncated;
                m = opc & 15;
            },
            .lrg_m => {
                oplen = 2;
                if (slen - si <= oplen) return error.Truncated;
                m = @as(usize, s[si + 1]) + 16;
            },
            .sml_l => {
                oplen = 1;
                lit = opc & 15;
                if (slen - si <= oplen + lit) return error.Truncated;
            },
            .lrg_l => {
                oplen = 2;
                if (slen - si <= oplen) return error.Truncated;
                lit = @as(usize, s[si + 1]) + 16;
                if (slen - si <= oplen + lit) return error.Truncated;
            },
            .nop => {
                if (slen - si <= 1) return error.Truncated;
                si += 1;
                continue;
            },
            .eos => {
                if (slen - si < 8) return error.Truncated;
                return .{ .src_used = si + 8, .dst_pos = pos };
            },
            .udef => return error.Corrupt,
        }
        si += oplen;

        // Literal: src[si..si+lit] (bounds checked above, with one spare byte).
        const room = dst_end - pos;
        if (lit != 0) {
            if (lit > room) return error.OutputTooSmall;
            if (room >= lit + 16 and slen - si >= lit + 16) {
                var i: usize = 0;
                while (i < lit) : (i += 16) copy16(d + pos + i, s + si + i);
            } else {
                @memcpy(dst[pos..][0..lit], src[si..][0..lit]);
            }
            pos += lit;
            si += lit;
        }

        // Match.
        if (m != 0) {
            const dist = dprev;
            if (dist == 0 or dist > pos) return error.Corrupt;
            const left = dst_end - pos;
            if (m > left) return error.OutputTooSmall;
            if (left >= m + 16) copyMatchFast(d, pos, dist, m) else copyMatchExact(d, pos, dist, m);
            pos += m;
        }
    }
}

// ── Encoder ──────────────────────────────────────────────────────────────────

const MAX_DISTANCE: i64 = 0xffff;
const MIN_MARGIN: i64 = 8;
const MAX_LITERAL_BACKLOG: i64 = 400;
pub const MIN_SRC_SIZE: usize = 8;

const Match = struct {
    m_begin: i64 = 0,
    m_end: i64 = 0,
    m: i64 = 0,
    d: i64 = 0,
    k: i64 = 0, // gain: M minus the distance storage cost
};

const Encoder = struct {
    src: []const u8,
    src_end: i64,
    src_current: i64,
    src_current_end: i64,
    src_literal: i64,
    dst: []u8,
    q: usize, // next output byte
    q_end: usize, // output limit (8 bytes reserved for end-of-stream)
    pending: Match,
    d_prev: i64,
    table: *[HASH_VALUES]Entry,
};

inline fn hash3(v: u32) usize {
    const i = v & 0xffffff;
    const h = (i *% (1 + (1 << 6) + (1 << 12))) >> 12;
    return h & (HASH_VALUES - 1);
}

inline fn trailingZeroBytes(x: u32) i64 {
    return if (x == 0) 4 else @as(i64, @ctz(x) >> 3);
}

inline fn nmatch4(src: []const u8, i: i64, j: i64) i64 {
    const vi = load4(src.ptr + @as(usize, @intCast(i)));
    const vj = load4(src.ptr + @as(usize, @intCast(j)));
    return trailingZeroBytes(vi ^ vj);
}

/// Extend a candidate (n bytes known to match at m0_begin vs m_begin) into a
/// full match, forward and backward over pending literals.
fn findMatchN(e: *const Encoder, m0_begin_in: i64, m_begin_in: i64, n_in: i64, out: *Match) bool {
    var n = n_in;
    if (n < 3) return false;
    var m0_begin = m0_begin_in;
    var m_begin = m_begin_in;
    const dist = m_begin - m0_begin;
    if (dist <= 0 or dist > MAX_DISTANCE) return false;
    var m_end = m_begin + n;
    while (n == 4 and m_end + 4 < e.src_end) {
        n = nmatch4(e.src, m_end, m_end - dist);
        m_end += n;
    }
    while (m0_begin > 0 and m_begin > e.src_literal and
        e.src[@intCast(m_begin - 1)] == e.src[@intCast(m0_begin - 1)])
    {
        m0_begin -= 1;
        m_begin -= 1;
    }
    const len = m_end - m_begin;
    out.* = .{
        .m_begin = m_begin,
        .m_end = m_end,
        .k = len - @as(i64, if (dist < 0x600) 2 else 3),
        .m = len,
        .d = dist,
    };
    return true;
}

/// Emit literals (1110LLLL / 11100000 LLLLLLLL). Returns false when full.
fn emitLiteral(e: *Encoder, p_in: usize, l_in: usize) bool {
    var p = p_in;
    var l = l_in;
    var q = e.q;
    while (l > 15) {
        const x = if (l < 271) l else 271;
        if (q + x + 10 >= e.q_end) return false;
        e.dst[q] = 0xE0;
        e.dst[q + 1] = @intCast(x - 16);
        q += 2;
        @memcpy(e.dst[q..][0..x], e.src[p..][0..x]);
        q += x;
        p += x;
        l -= x;
    }
    if (l > 0) {
        if (q + l + 10 >= e.q_end) return false;
        e.dst[q] = @intCast(0xE0 + l);
        q += 1;
        @memcpy(e.dst[q..][0..l], e.src[p..][0..l]);
        q += l;
    }
    e.q = q;
    return true;
}

/// Emit an (L, M, D) instruction sequence, M >= 3. Returns false when full.
fn emitMatchOps(e: *Encoder, p_in: usize, l_in: usize, m_in: usize, dist: usize) bool {
    var p = p_in;
    var l = l_in;
    var m = m_in;
    var q = e.q;
    const dst = e.dst;
    while (l > 15) {
        const x = if (l < 271) l else 271;
        if (q + x + 10 >= e.q_end) return false;
        dst[q] = 0xE0;
        dst[q + 1] = @intCast(x - 16);
        q += 2;
        @memcpy(dst[q..][0..x], e.src[p..][0..x]);
        q += x;
        p += x;
        l -= x;
    }
    if (l > 3) {
        if (q + l + 10 >= e.q_end) return false;
        dst[q] = @intCast(0xE0 + l);
        q += 1;
        @memcpy(dst[q..][0..l], e.src[p..][0..l]);
        q += l;
        p += l;
        l = 0;
    }
    var x: usize = if (m <= 10 - 2 * l) m else 10 - 2 * l; // min(10 - 2L, M)
    m -= x;
    x -= 3;
    if (q + 8 >= e.q_end) return false;
    const ll: u8 = @intCast(l);
    const xx: u8 = @intCast(x);
    const d_prev: usize = @intCast(e.d_prev);
    if (dist == d_prev) {
        dst[q] = if (l == 0) 0xF0 + (xx + 3) else (ll << 6) + (xx << 3) + 6;
        q += 1;
    } else if (dist < 2048 - 2 * 256) {
        dst[q] = @as(u8, @intCast(dist >> 8)) + (ll << 6) + (xx << 3);
        dst[q + 1] = @truncate(dist);
        q += 2;
    } else if (dist >= (1 << 14) or m == 0 or (x + 3) + m > 34) {
        dst[q] = (ll << 6) + (xx << 3) + 7;
        store2(dst.ptr + q + 1, @intCast(dist));
        q += 3;
    } else {
        x += m;
        m = 0;
        dst[q] = 0xA0 + @as(u8, @intCast(x >> 2)) + (ll << 3);
        store2(dst.ptr + q + 1, @intCast((dist << 2) | (x & 3)));
        q += 3;
    }
    // Up to 3 literal bytes follow the opcode.
    var i: usize = 0;
    while (i < l) : (i += 1) dst[q + i] = e.src[p + i];
    q += l;
    while (m > 15) {
        if (q + 2 >= e.q_end) return false;
        const y = if (m < 271) m else 271;
        dst[q] = 0xF0;
        dst[q + 1] = @intCast(y - 16);
        q += 2;
        m -= y;
    }
    if (m > 0) {
        if (q + 1 >= e.q_end) return false;
        dst[q] = @intCast(0xF0 + m);
        q += 1;
    }
    e.q = q;
    return true;
}

fn emitMatch(e: *Encoder, mt: Match) bool {
    const l: usize = @intCast(mt.m_begin - e.src_literal);
    if (!emitMatchOps(e, @intCast(e.src_literal), l, @intCast(mt.m), @intCast(mt.d))) return false;
    e.d_prev = mt.d;
    e.src_literal = mt.m_end;
    return true;
}

fn emitLiterals(e: *Encoder, n: i64) bool {
    if (!emitLiteral(e, @intCast(e.src_literal), @intCast(n))) return false;
    e.src_literal += n;
    return true;
}

inline fn better(best: *Match, cand: Match) void {
    if (cand.k > best.k or (cand.k == best.k and cand.m_end > best.m_end + 1)) best.* = cand;
}

/// Main match-finding loop (lzvn_encode). Stops early only when out of space.
fn encodeLoop(e: *Encoder) bool {
    const NO_MATCH: Match = .{};
    while (e.src_current < e.src_current_end) : (e.src_current += 1) {
        const cur = e.src_current;
        const vi = load4(e.src.ptr + @as(usize, @intCast(cur)));
        const h = hash3(vi);
        const ent = e.table[h];
        const updated: Entry = .{
            .indices = .{ @intCast(cur), ent.indices[0], ent.indices[1], ent.indices[2] },
            .values = .{ vi, ent.values[0], ent.values[1], ent.values[2] },
        };
        defer e.table[h] = updated;

        if (cur < e.src_literal) continue; // still inside an emitted match

        var incoming: Match = NO_MATCH;
        inline for (0..4) |k| {
            var m1: Match = undefined;
            if (findMatchN(e, ent.indices[k], cur, trailingZeroBytes(ent.values[k] ^ vi), &m1)) better(&incoming, m1);
        }
        if (e.d_prev != 0 and cur - e.d_prev >= 0) {
            var m1: Match = undefined;
            const ref = cur - e.d_prev;
            if (findMatchN(e, ref, cur, nmatch4(e.src, cur, ref), &m1)) {
                m1.k = m1.m - 1; // previous distance costs nothing
                better(&incoming, m1);
            }
        }

        if (incoming.m == 0) {
            if (cur - e.src_literal >= MAX_LITERAL_BACKLOG) {
                if (e.pending.m != 0) {
                    if (!emitMatch(e, e.pending)) return false;
                    e.pending = NO_MATCH;
                } else {
                    if (!emitLiterals(e, 271)) return false;
                }
            }
            continue;
        }
        if (e.pending.m == 0) {
            e.pending = incoming;
        } else if (e.pending.m_end <= incoming.m_begin) {
            if (!emitMatch(e, e.pending)) return false;
            e.pending = incoming;
        } else {
            if (incoming.k > e.pending.k) e.pending = incoming;
            if (!emitMatch(e, e.pending)) return false;
            e.pending = NO_MATCH;
        }
    }
    return true;
}

/// Encode `src` as a raw LZVN stream (terminated by end-of-stream) into
/// `dst`. Returns the encoded size, never more than `encodeBound(src.len)`;
/// that many bytes of `dst` always suffice.
pub fn encode(dst: []u8, src: []const u8, scratch: *EncodeScratch) EncodeError!usize {
    if (src.len >= 0x7fff_0000) return error.InputTooLarge;
    const bound = encodeBound(src.len);
    if (encodeMatches(dst, src, scratch)) |n| {
        if (n <= bound) return n;
    } else |_| {}
    if (dst.len < bound) return error.OutputTooSmall;
    return encodeLiteralOnly(dst, src);
}

/// The incompressible fallback: literal opcodes only, then end-of-stream.
fn encodeLiteralOnly(dst: []u8, src: []const u8) usize {
    var q: usize = 0;
    var p: usize = 0;
    while (p < src.len) {
        const left = src.len - p;
        const x = if (left < 271) left else 271;
        if (x > 15) {
            dst[q] = 0xE0;
            dst[q + 1] = @intCast(x - 16);
            q += 2;
        } else {
            dst[q] = @intCast(0xE0 + x);
            q += 1;
        }
        @memcpy(dst[q..][0..x], src[p..][0..x]);
        q += x;
        p += x;
    }
    @memset(dst[q..][0..8], 0);
    dst[q] = 0x06;
    return q + 8;
}

fn encodeMatches(dst: []u8, src: []const u8, scratch: *EncodeScratch) EncodeError!usize {
    if (dst.len < 8) return error.OutputTooSmall;
    var e: Encoder = .{
        .src = src,
        .src_end = @intCast(src.len),
        .src_current = 0,
        .src_current_end = 0,
        .src_literal = 0,
        .dst = dst,
        .q = 0,
        .q_end = dst.len - 8,
        .pending = .{},
        .d_prev = 0,
        .table = &scratch.table,
    };
    if (src.len >= MIN_SRC_SIZE) {
        e.src_current_end = @as(i64, @intCast(src.len)) - MIN_MARGIN;
        const v0 = load4(src.ptr);
        const init_entry: Entry = .{ .indices = .{ 0, 0, 0, 0 }, .values = .{ v0, v0, v0, v0 } };
        for (&scratch.table) |*t| t.* = init_entry;
        if (!encodeLoop(&e)) return error.OutputTooSmall;
        if (e.pending.m != 0) {
            if (!emitMatch(&e, e.pending)) return error.OutputTooSmall;
        }
    }
    if (!emitLiterals(&e, e.src_end - e.src_literal)) return error.OutputTooSmall;
    // End of stream: opcode 6 then seven zero bytes (8 bytes were reserved).
    @memset(dst[e.q..][0..8], 0);
    dst[e.q] = 0x06;
    return e.q + 8;
}

// ── Tests ────────────────────────────────────────────────────────────────────

pub const testing_util = struct {
    pub fn expect(ok: bool) !void {
        if (!ok) return error.TestUnexpectedResult;
    }
    pub fn eqlBytes(a: []const u8, b: []const u8) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (x != y) return false;
        return true;
    }
    /// xorshift64* — deterministic test data.
    pub const Rng = struct {
        s: u64,
        pub fn next(r: *Rng) u64 {
            r.s ^= r.s >> 12;
            r.s ^= r.s << 25;
            r.s ^= r.s >> 27;
            return r.s *% 0x2545F4914F6CDD1D;
        }
        pub fn fill(r: *Rng, buf: []u8) void {
            for (buf) |*b| b.* = @truncate(r.next() >> 32);
        }
    };
    /// Text-like data: words from a small vocabulary, compressible but varied.
    pub fn fillText(r: *Rng, buf: []u8) void {
        const words = [_][]const u8{ "the ", "asset ", "catalog ", "image ", "galaxy ", "of ", "and ", "render ", "icon ", "\n", "rgba(12,34,56) ", "0x7f ", "WhatsApp ", "bitmap " };
        var i: usize = 0;
        while (i < buf.len) {
            const w = words[@intCast(r.next() % words.len)];
            const n = @min(w.len, buf.len - i);
            @memcpy(buf[i..][0..n], w[0..n]);
            i += n;
        }
    }
};

const T = testing_util;

var test_scratch: EncodeScratch = undefined;
var test_in: [300 * 1024]u8 = undefined;
var test_enc: [300 * 1024 + 4096]u8 = undefined;
var test_out: [300 * 1024 + 64]u8 = undefined;

fn roundTrip(data: []const u8) !void {
    const n = try encode(&test_enc, data, &test_scratch);
    try T.expect(n <= encodeBound(data.len));
    const m = try decode(test_out[0..data.len], test_enc[0..n]);
    try T.expect(m == data.len);
    try T.expect(T.eqlBytes(test_out[0..m], data));
    // Every proper prefix of the stream must be rejected as Truncated.
    if (n < 64) {
        var cut: usize = 0;
        while (cut < n) : (cut += 1) {
            if (decode(&test_out, test_enc[0..cut])) |_| return error.TestUnexpectedResult else |err| try T.expect(err == error.Truncated);
        }
    }
    // One byte less of output space must be rejected as OutputTooSmall.
    if (data.len > 0) {
        if (decode(test_out[0 .. data.len - 1], test_enc[0..n])) |_| return error.TestUnexpectedResult else |err| try T.expect(err == error.OutputTooSmall);
    }
}

test "lzvn: opcode table matches the reference classification" {
    try T.expect(op_table[0] == .sml_d);
    try T.expect(op_table[6] == .eos);
    try T.expect(op_table[7] == .lrg_d);
    try T.expect(op_table[14] == .nop and op_table[22] == .nop);
    try T.expect(op_table[30] == .udef and op_table[62] == .udef);
    try T.expect(op_table[70] == .pre_d and op_table[206] == .pre_d);
    try T.expect(op_table[0x70] == .udef and op_table[0x7f] == .udef);
    try T.expect(op_table[0xA0] == .med_d and op_table[0xBF] == .med_d);
    try T.expect(op_table[0xD0] == .udef and op_table[0xDF] == .udef);
    try T.expect(op_table[0xE0] == .lrg_l and op_table[0xEF] == .sml_l);
    try T.expect(op_table[0xF0] == .lrg_m and op_table[0xFF] == .sml_m);
    var counts = [_]usize{0} ** 11;
    for (op_table) |op| counts[@intFromEnum(op)] += 1;
    // sml_d, med_d, lrg_d, pre_d, sml_m, lrg_m, sml_l, lrg_l, nop, eos, udef
    const want = [_]usize{ 120, 32, 20, 12, 15, 1, 15, 1, 2, 1, 37 };
    for (counts, want) |c, w| try T.expect(c == w);
}

test "lzvn: hand-made stream decodes" {
    // sml_l "abc", sml_d L=1 'd' M=5 D=4, sml_m M=3 (D=4), sml_m M=4, eos.
    // (pre_d needs L >= 1: with L=0 its encodings are eos/nop/undefined.)
    const s = [_]u8{
        0xE3, 'a', 'b', 'c',
        (1 << 6) | (2 << 3) | 0, 4, 'd',
        0xF3,
        0xF4,
        0x06, 0, 0, 0, 0, 0, 0, 0,
    };
    var out: [32]u8 = undefined;
    const n = try decode(&out, &s);
    try T.expect(T.eqlBytes(out[0..n], "abcdabcdabcdabcd"));
}

test "lzvn: invalid input is rejected without crashing" {
    var out: [64]u8 = undefined;
    // Undefined opcode.
    try T.expect(if (decode(&out, &[_]u8{ 0x70, 0, 0, 0, 0, 0, 0, 0, 0 })) |_| false else |e| e == error.Corrupt);
    // Match before any output.
    try T.expect(if (decode(&out, &[_]u8{ 0x00, 0x01, 0x06, 0, 0, 0, 0, 0, 0, 0 })) |_| false else |e| e == error.Corrupt);
    // Previous-distance match with no previous distance.
    try T.expect(if (decode(&out, &[_]u8{ 0xE1, 'x', 0xF3, 0x06, 0, 0, 0, 0, 0, 0, 0 })) |_| false else |e| e == error.Corrupt);
    // Empty input.
    try T.expect(if (decode(&out, &[_]u8{})) |_| false else |e| e == error.Truncated);
    // Random garbage never crashes (any error or a successful decode is fine).
    var r = T.Rng{ .s = 0x1234 };
    var junk: [256]u8 = undefined;
    for (0..2000) |_| {
        r.fill(&junk);
        const len: usize = @intCast(r.next() % junk.len);
        _ = decode(&out, junk[0..len]) catch {};
    }
}

test "lzvn: round trips" {
    try roundTrip("");
    try roundTrip("a");
    try roundTrip("abcdefg");
    try roundTrip("abcdefgh");
    try roundTrip("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
    var r = T.Rng{ .s = 42 };
    // Highly repetitive (long runs, every distance class).
    for ([_]usize{ 1, 2, 3, 4, 5, 7, 9, 16, 33, 1500, 2000, 20000, 60000 }) |period| {
        const n: usize = 200 * 1024;
        r.fill(test_in[0..period]);
        var i: usize = period;
        while (i < n) : (i += 1) test_in[i] = test_in[i - period];
        try roundTrip(test_in[0..n]);
    }
    // Random (incompressible).
    r.fill(test_in[0..100000]);
    try roundTrip(test_in[0..100000]);
    // Text-like.
    T.fillText(&r, test_in[0 .. 300 * 1024]);
    try roundTrip(test_in[0 .. 300 * 1024]);
    // Small sizes.
    var n: usize = 0;
    while (n < 300) : (n += 7) {
        T.fillText(&r, test_in[0..n]);
        try roundTrip(test_in[0..n]);
    }
}

test "lzvn: decodeRange continues earlier output" {
    // A match that reaches into bytes written before dst_start.
    var out = [_]u8{ 'x', 'y', 'z', 0, 0, 0, 0, 0, 0 };
    const s = [_]u8{ 0x00 | (3 << 3), 3, 0x06, 0, 0, 0, 0, 0, 0, 0 }; // M=6 D=3
    const r = try decodeRange(&out, 3, 9, &s);
    try T.expect(r.dst_pos == 9 and r.src_used == s.len);
    try T.expect(T.eqlBytes(&out, "xyzxyzxyz"));
}
