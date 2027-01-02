//! What the graphics card runs for the decoder, in Sig.
//!
//! The kernels of `list` make one thing for each item. In those of `Team` 128
//! threads work together. Packed weights are opened where they are used, 64 at a time
//! (`fetch` and `open`), so that nothing but the packed file has to pass the
//! card's memory.
//!
//! Matrices lie row by row; a line is a multiple of 64 numbers with zeros
//! past the end. How the types lie is said at `fetch`.
//!
//! card_kernels.ptx is this file as PTX. After a change, make it again:
//!
//!   sig build-obj card_kernels.sig -target nvptx64-cuda-none -mcpu sm_80
//!     -O ReleaseFast -fno-emit-bin -femit-asm=card_kernels.ptx
const std = @import("std");
const builtin = @import("builtin");
const card = builtin.cpu.arch == .nvptx64;
/// On the processor, for the tests, the threads of a team are played.
const play = if (card) struct {} else @import("card_play.sig");

/// Threads of a block, for the kernels of `list` and for the teams.
pub const block = 256;
pub const threads = 128;

pub const Args = extern struct {
    p: [10]u64 = @splat(0),
    n: [12]u32 = @splat(0),
    f: [2]f32 = @splat(0),
};
pub const Kind = enum(u32) { f16, bf16, q4_0, q8_0, q4_k, q5_k, q6_k };
/// How the keys and values of what was read are kept; see kept.sig.
pub const Kept = enum(u32) { f16, q8, q4 };
/// Rows of f32 that one launch of a `Vector` kernel takes at most.
pub const together = 4;
/// How results are stored.
pub const Store = enum(u32) { f32, bf16, f16 };

pub inline fn at(comptime T: type, address: u64) if (card) [*]addrspace(.global) T else [*]T {
    return @ptrFromInt(address);
}
/// 16 bytes at once.
const Eight = @Vector(4, u32);
inline fn eight(address: u64) Eight {
    return at(Eight, address)[0];
}
/// 0, 1 .. as short numbers, to count known things with.
pub fn UpTo(comptime n: u32) type {
    return struct {
        pub const all: [n]u32 = blk: {
            var x: [n]u32 = undefined;
            for (&x, 0..) |*to, i| to.* = i;
            break :blk x;
        };
    };
}
inline fn real(x: u32) f32 {
    return @floatFromInt(x);
}
pub inline fn half(x: u32) f32 {
    return @as(f16, @bitCast(@as(u16, @truncate(x))));
}
inline fn brain(x: u32) f32 {
    return @bitCast(x << 16);
}
/// To the nearest, ties to even.
inline fn toBrain(x: f32) u32 {
    const b: u32 = @bitCast(x);
    return (b +% 0x7fff +% ((b >> 16) & 1)) >> 16;
}
/// Two at once; a tie goes away from zero, which costs less to do.
inline fn twoBrains(x: f32, y: f32) u32 {
    return ((@as(u32, @bitCast(x)) +% 0x8000) >> 16) | ((@as(u32, @bitCast(y)) +% 0x8000) & 0xffff0000);
}
inline fn toHalf(x: f32) u32 {
    return @as(u16, @bitCast(@as(f16, @floatCast(x))));
}
inline fn store(kind: u32, address: u64, i: u64, x: f32) void {
    if (kind == @backingInt(Store.f32)) at(f32, address)[i] = x else at(u16, address)[i] = @truncate(if (kind == @backingInt(Store.bf16)) toBrain(x) else toHalf(x));
}
pub inline fn exp(x: f32) f32 {
    if (!card) return @exp(x);
    // 2^x is the card's own instruction, right to about 2 in the last place.
    const y = x * 1.4426950408889634;
    return asm ("ex2.approx.f32 %[r], %[x];"
        : [r] "=r" (-> f32),
        : [x] "r" (y),
    );
}

/// Goes towards `most` and never past it; 0: as it is.
pub inline fn capped(x: f32, most: f32) f32 {
    return if (most == 0) x else most * (2 / (1 + exp(-2 * x / most)) - 1);
}

// ── Packed weights ──────────────────────────────────────────────────────────

/// 64 weights as they lie in memory, and what they are scaled with.
pub const Raw = struct { data: [8]Eight, side: Eight };

/// Numbers in a line that holds `in`.
pub inline fn lineOf(in: anytype) @TypeOf(in) {
    return (in + 63) / 64 * 64;
}
/// Bytes of a line. Q4_K and Q5_K lie as in the file; of the others the parts
/// of all blocks follow each other: the numbers, then the scales.
pub fn lineBytes(kind: Kind, in: usize) usize {
    const n = lineOf(in);
    return std.mem.alignForward(usize, switch (kind) {
        .f16, .bf16 => 2 * n,
        .q4_0 => n / 2 + n / 16,
        .q8_0 => n + n / 16,
        .q4_k => n / 256 * 144,
        .q5_k => n / 256 * 176,
        .q6_k => n / 256 * 210,
    }, 16);
}
/// `line` holds `n` numbers, a multiple of 64; `k` as well.
pub inline fn fetch(comptime kind: Kind, line: u64, n: u32, k: u32) Raw {
    var r: Raw = .{ .data = @splat(@splat(0)), .side = @splat(0) };
    const b = k / 256;
    const pieces, const from = switch (kind) {
        .f16, .bf16 => .{ 8, line + 2 * k },
        .q8_0 => .{ 4, line + k },
        .q4_0 => .{ 2, line + k / 2 },
        .q4_k => .{ 2, line + 144 * b + 16 + (k % 256) / 2 },
        .q5_k => .{ 2, line + 176 * b + 48 + (k % 256) / 2 },
        .q6_k => .{ 4, line + k / 128 * 64 },
    };
    inline for (UpTo(pieces).all) |i| r.data[i] = eight(from + 16 * i);
    switch (kind) {
        .f16, .bf16 => {},
        .q8_0 => r.side[0] = at(u32, line + n + k / 16)[0],
        .q4_0 => r.side[0] = at(u32, line + n / 2 + k / 16)[0],
        .q4_k => r.side = eight(line + 144 * b),
        .q5_k => {
            r.side = eight(line + 176 * b);
            inline for (UpTo(2).all) |i| r.data[2 + i] = eight(line + 176 * b + 16 + 16 * i);
        },
        .q6_k => {
            inline for (UpTo(2).all) |i| r.data[4 + i] = eight(line + n / 2 + k / 128 * 32 + 16 * i);
            r.side[0] = at(u32, line + n / 4 * 3 + k / 16)[0];
            r.side[1] = at(u16, line + n / 4 * 3 + n / 16 + b * 2)[0];
        },
    }
    return r;
}
/// The scale and the least value of 32 numbers of Q4_K and Q5_K. `s`: the
/// block's head; `j`: which of its eight parts.
inline fn scales(s: Eight, j: u32) [2]f32 {
    // Six bits each; of the last four parts the upper two bits stand above
    // the first four parts.
    const by: u5 = @intCast((j % 4) * 8);
    const first = [2]u32{ (s[1] >> by) & 63, (s[2] >> by) & 63 };
    const mixed = s[3] >> by;
    const last = [2]u32{ (mixed & 15) | (((s[1] >> by) & 0xc0) >> 2), ((mixed >> 4) & 15) | (((s[2] >> by) & 0xc0) >> 2) };
    const got = if (j < 4) first else last;
    return .{ half(s[0]) * real(got[0]), half(s[0] >> 16) * real(got[1]) };
}
/// 64 weights as bytes, four to a word. Each 16 of them are
/// byte * scale + offset.
const Bytes = struct { words: [16]u32, scale: [4]f32, offset: [4]f32 };
inline fn bytesOf(comptime kind: Kind, r: *const Raw, k: u32) Bytes {
    var b: Bytes = undefined;
    const low = 0x0f0f0f0f;
    inline for (UpTo(16).all) |i| b.words[i] = switch (kind) {
        .f16, .bf16 => comptime unreachable,
        // Signed ones are moved up, so that all count from nothing.
        .q8_0 => r.data[i / 4][i % 4] ^ 0x80808080,
        .q4_0 => (r.data[i / 8][i % 4] >> ((i % 8) / 4 * 4)) & low,
        .q4_k => (r.data[(i % 8) / 4][i % 4] >> (i / 8 * 4)) & low,
        .q5_k => ((r.data[(i % 8) / 4][i % 4] >> (i / 8 * 4)) & low) |
            (((r.data[2 + (i % 8) / 4][i % 4] >> @as(u5, @intCast((k % 256) / 32 + i / 8))) & 0x01010101) << 4),
        // Four parts of 32: two in the lower halves, two in the upper.
        .q6_k => ((r.data[i / 4][i % 4] >> @as(u5, @intCast((k % 128) / 64 * 4))) & low) |
            (((r.data[4 + (i % 8) / 4][i % 4] >> @as(u5, @intCast((k % 128) / 64 * 4 + i / 8 * 2))) & 0x03030303) << 4),
    };
    inline for (UpTo(2).all) |p| {
        const s: [2]f32 = switch (kind) {
            .q4_k, .q5_k => scales(r.side, (k % 256) / 32 + p),
            .q8_0, .q4_0 => .{ half(r.side[0] >> (p * 16)), 0 },
            else => undefined,
        };
        inline for (UpTo(2).all) |q| {
            const g = p * 2 + q;
            b.scale[g] = if (kind == .q6_k) half(r.side[1]) * @as(f32, @floatFromInt(@as(i8, @bitCast(@as(u8, @truncate(r.side[0] >> (g * 8))))))) else s[0];
            b.offset[g] = switch (kind) {
                .q8_0 => -128 * s[0],
                .q4_0 => -8 * s[0],
                .q6_k => -32 * b.scale[g],
                else => -s[1],
            };
        }
    }
    return b;
}
/// The 64 weights from `k` on.
pub inline fn open(comptime kind: Kind, r: *const Raw, k: u32) [64]f32 {
    @setEvalBranchQuota(100_000);
    var out: [64]f32 = undefined;
    if (kind == .f16 or kind == .bf16) {
        inline for (UpTo(64).all) |i| {
            const x = (r.data[i / 8][(i % 8) / 2] >> ((i % 2) * 16)) & 0xffff;
            out[i] = if (kind == .f16) half(x) else brain(x);
        }
        return out;
    }
    const b = bytesOf(kind, r, k);
    inline for (UpTo(4).all) |g| {
        // A byte becomes a number between 1 and 2 with a few bits' work, which
        // the card does faster than its own conversion.
        const scale = 256 * b.scale[g];
        const offset = b.offset[g] - scale;
        inline for (UpTo(16).all) |i| {
            const word = b.words[g * 4 + i / 4];
            const moved = if (i % 4 < 2) word << (15 - (i % 4) * 8) else word >> ((i % 4) * 8 - 15);
            out[g * 16 + i] = @mulAdd(f32, @bitCast((moved & 0x7f8000) | 0x3f800000), scale, offset);
        }
    }
    return out;
}

/// 64 numbers of a row that many rows of weights are multiplied with. In 16
/// bits, as bytes: the lower halves count from 0, the upper have a sign.
const Column = struct {
    low: [16]u32,
    high: [16]u32,
    scale: f32,
    sums: [4]f32,

    inline fn from(x: *const [64]f32) Column {
        var c: Column = undefined;
        var most: f32 = 1e-30;
        inline for (UpTo(64).all) |i| most = @max(most, @abs(x[i]));
        c.scale = most / 32767;
        const by = 32767 / most;
        c.sums = @splat(0);
        c.low = @splat(0);
        c.high = @splat(0);
        inline for (UpTo(64).all) |i| {
            c.sums[i / 16] += x[i];
            const whole: u32 = @bitCast(@as(i32, @intFromFloat(@round(x[i] * by))));
            c.low[i / 4] |= (whole & 255) << ((i % 4) * 8);
            c.high[i / 4] |= ((whole >> 8) & 255) << ((i % 4) * 8);
        }
        return c;
    }
    inline fn dot(c: *const Column, b: *const Bytes) f32 {
        var sum: f32 = 0;
        inline for (UpTo(4).all) |g| {
            var low: u32 = 0;
            var high: u32 = 0;
            inline for (UpTo(4).all) |i| {
                low = fourBytes("u32", b.words[g * 4 + i], c.low[g * 4 + i], low);
                high = fourBytes("s32", b.words[g * 4 + i], c.high[g * 4 + i], high);
            }
            const whole: f32 = @floatFromInt(@as(i32, @bitCast(low +% (high << 8))));
            sum += whole * c.scale * b.scale[g] + c.sums[g] * b.offset[g];
        }
        return sum;
    }
};
/// c + the sum of four products of bytes; those of `a` have no sign.
inline fn fourBytes(comptime kind: []const u8, a: u32, b: u32, c: u32) u32 {
    return asm ("dp4a.u32." ++ kind ++ " %[r], %[a], %[b], %[c];"
        : [r] "=r" (-> u32),
        : [a] "r" (a),
          [b] "r" (b),
          [c] "r" (c),
    );
}

// ── One thing for each item ─────────────────────────────────────────────────

/// Which group in all, counted over the slots, a head of a row belongs to.
/// `table`: slot and place of each row.
pub inline fn placeGroup(table: u64, row: u32, groups: u32, head: u32) u32 {
    return at(u32, table + 8 * @as(u64, row))[0] * groups + head;
}
/// The same for the row's place, counted in rows.
inline fn placeOf(table: u64, row: u32, groups: u32, head: u32, places: u32) u64 {
    return @as(u64, placeGroup(table, row, groups, head)) * places + at(u32, table + 8 * @as(u64, row))[1];
}

pub const list = struct {
    /// Turns pairs with their place and lays heads out for attention; of
    /// others (values) only the latter.
    /// p: from (f32: row, head, number), to (f16: head, row, number), cosine
    /// and sine for each turned pair of each row, others like `from`, or 0,
    /// where they go, and for each row its slot and its place there, or 0
    /// when row after row is written.
    /// n: numbers of a head, heads, length of a line of `from`, 1 if
    /// neighbours turn together, rows of a head in `to`, groups that a slot
    /// has in `to`, length of a row in `to`, pairs that turn. An item is a
    /// pair.
    pub fn turn(i: u32, a: Args) void {
        const pairs = a.n[0] / 2;
        const pair = i % pairs;
        const head = (i / pairs) % a.n[1];
        const row = i / pairs / a.n[1];
        const turned = pair < a.n[7];
        const side = turned and a.n[3] == 0;
        const one = if (side) pair else 2 * pair;
        const two = if (side) pair + a.n[7] else 2 * pair + 1;
        const from = 4 * (@as(u64, row) * a.n[2] + head * a.n[0]);
        const to = 2 * (if (a.p[5] == 0) @as(u64, head) * a.n[4] + row else placeOf(a.p[5], row, a.n[5], head, a.n[4])) * a.n[6];
        const x = at(f32, a.p[0] + from)[one];
        const y = at(f32, a.p[0] + from)[two];
        var c: f32 = 1;
        var s: f32 = 0;
        if (turned) {
            const t = at(f32, a.p[2] + 8 * (@as(u64, row) * a.n[7] + pair));
            c = t[0];
            s = t[1];
        }
        at(u16, a.p[1] + to)[one] = @truncate(toHalf(x * c - y * s));
        at(u16, a.p[1] + to)[two] = @truncate(toHalf(x * s + y * c));
        if (a.p[3] != 0) {
            at(u16, a.p[4] + to)[one] = @truncate(toHalf(at(f32, a.p[3] + from)[one]));
            at(u16, a.p[4] + to)[two] = @truncate(toHalf(at(f32, a.p[3] + from)[two]));
        }
    }
    /// Rounds rows of f16 to 8 or 4 bits and keeps them. An item is 32
    /// numbers. p: from (head, row, number), to, slot and place of each row.
    /// n: length of a row, heads, rows, places of a group, groups that a slot
    /// has, `Kept`.
    pub fn keep(i: u32, a: Args) void {
        const blocks = a.n[0] / 32;
        const b = i % blocks;
        const head = (i / blocks) % a.n[1];
        const row = i / blocks / a.n[1];
        var x: [32]f32 = undefined;
        var most: f32 = 0;
        const from = a.p[0] + 2 * ((@as(u64, head) * a.n[2] + row) * a.n[0] + b * 32);
        inline for (UpTo(4).all) |j| {
            const got = eight(from + 16 * j);
            inline for (UpTo(8).all) |k| {
                const v = half(got[k / 2] >> ((k % 2) * 16));
                x[j * 8 + k] = v;
                if (@abs(v) > @abs(most)) most = v;
            }
        }
        const four = a.n[5] == @backingInt(Kept.q4);
        const bits = a.p[1] + @as(u64, placeGroup(a.p[2], row, a.n[4], head)) * a.n[3] * (if (four) a.n[0] / 2 + a.n[0] / 16 else a.n[0] + a.n[0] / 16);
        const place = at(u32, a.p[2] + 8 * @as(u64, row))[1];
        const scale = toHalf(if (four) most / -8 else @abs(most) / 127);
        const opened = half(scale);
        const by = if (opened != 0) 1 / opened else 0;
        const line: u64 = if (four) a.n[0] / 2 else a.n[0];
        at(u16, bits + a.n[3] * line + @as(u64, place) * (a.n[0] / 16))[b] = @truncate(scale);
        const to = at(u32, bits + place * line + b * @as(u64, if (four) 16 else 32));
        if (four) {
            inline for (UpTo(4).all) |j| {
                var word: u32 = 0;
                inline for (UpTo(8).all) |k| word |= @as(u32, @intFromFloat(@min(@max(@floor(x[j * 8 + k] * by + 8.5), 0), 15))) << (k * 4);
                to[j] = word;
            }
        } else inline for (UpTo(8).all) |j| {
            var word: u32 = 0;
            inline for (UpTo(4).all) |k| word |= (@as(u32, @bitCast(@as(i32, @intFromFloat(@min(@max(@round(x[j * 4 + k] * by), -127), 127))))) & 255) << (k * 8);
            to[j] = word;
        }
    }
    /// out = (y or 0) + x * f0 * share of the row. p: x, y or 0, out, a share
    /// (f32) for each row. n: length of a line, how `out` is stored, 1 when
    /// what stands for the share is 1 / (1 + exp(-share)).
    pub fn mix(i: u32, a: Args) void {
        const given = at(f32, a.p[3])[i / a.n[0]];
        const share = if (a.n[2] != 0) 1 / (1 + exp(-given)) else given;
        const y = if (a.p[1] != 0) at(f32, a.p[1])[i] else 0;
        store(a.n[1], a.p[2], i, y + at(f32, a.p[0])[i] * (a.f[0] * share));
    }
    /// out = bent(gate) * up. p: gate, up, out. n: how `out` is stored, 1 to
    /// bend as Gemma does.
    pub fn gated(i: u32, a: Args) void {
        const g = at(f32, a.p[0])[i];
        const bent = if (a.n[1] == 0) g / (1 + exp(-g)) else blk: {
            // g / 2 * (1 + tanh y)
            const y = 0.7978845608028654 * (g + 0.044715 * g * g * g);
            break :blk g / (1 + exp(-2 * y));
        };
        store(a.n[0], a.p[2], i, bent * at(f32, a.p[1])[i]);
    }
    /// The experts that a row's router scores highest, the highest first, and
    /// the share of each: exp(score), so that those of a row make 1.
    /// An item is a row. p: scores (f32), where the experts' numbers go (u32),
    /// and their shares (f32). n: experts, how many are chosen, 1 when the
    /// shares of all experts make 1 and not those of the chosen, 1 when the
    /// numbers are there already.
    pub fn choose(i: u32, a: Args) void {
        const scores = at(f32, a.p[0] + 4 * @as(u64, i) * a.n[0]);
        const to = at(u32, a.p[1] + 4 * @as(u64, i) * a.n[1]);
        const shares = at(f32, a.p[2] + 4 * @as(u64, i) * a.n[1]);
        var top: f32 = 0;
        var last: f32 = 0;
        var before: u32 = 0;
        var sum: f32 = 0;
        var k: u32 = 0;
        while (k < a.n[1]) : (k += 1) {
            var best: u32 = if (a.n[3] != 0) to[k] else 0;
            var most: f32 = if (a.n[3] != 0) scores[best] else -3.0e38;
            var e: u32 = if (a.n[3] != 0) a.n[0] else 0;
            while (e < a.n[0]) : (e += 1) {
                const x = scores[e];
                const left = k == 0 or x < last or (x == last and e > before);
                if (left and x > most) {
                    most = x;
                    best = e;
                }
            }
            if (k == 0) top = most;
            last = most;
            before = best;
            to[k] = best;
            shares[k] = exp(most - top);
            sum += shares[k];
        }
        if (a.n[2] != 0) {
            sum = 0;
            k = 0;
            while (k < a.n[0]) : (k += 1) sum += exp(scores[k] - top);
        }
        k = 0;
        while (k < a.n[1]) : (k += 1) shares[k] /= sum;
    }
    /// out = the sum of what a row's experts gave, each times its share.
    /// p: what they gave (f32, a line for each expert of each row), the line
    /// of each or 0 when they lie in order, shares, out. n: length of a line,
    /// experts of a row.
    pub fn blend(i: u32, a: Args) void {
        var sum: f32 = 0;
        var j = i / a.n[0] * a.n[1];
        const end = j + a.n[1];
        while (j < end) : (j += 1) {
            const line = if (a.p[1] != 0) at(u32, a.p[1])[j] else j;
            sum += at(f32, a.p[0] + 4 * @as(u64, line) * a.n[0])[i % a.n[0]] * at(f32, a.p[2])[j];
        }
        at(f32, a.p[3])[i] = sum;
    }

    // Of layers that carry a state; see states.sig. Lengths of lines are in
    // numbers. "Runs" are rows that follow each other in one conversation:
    // u32 each, the first row, how many, the slot and nothing.

    /// Questions that came with their gates: for each head its numbers and as
    /// many of the gate. p: from (f32), questions, gates (f32). n: numbers of a
    /// head, length of a line of `from`, of the two others, numbers of a row
    /// there. An item is a number of a line.
    pub fn split(i: u32, a: Args) void {
        const row = i / a.n[2];
        const c = i % a.n[2];
        const from = at(f32, a.p[0] + 4 * @as(u64, row) * a.n[1]);
        const inside = c < a.n[3];
        const where = (c / a.n[0]) * 2 * a.n[0] + c % a.n[0];
        at(f32, a.p[1])[i] = if (inside) from[where] else 0;
        at(f32, a.p[2])[i] = if (inside) from[where + a.n[0]] else 0;
    }
    /// x = x / (1 + exp(-gate)). p: x, gate (f32). n: how x is stored.
    pub fn shut(i: u32, a: Args) void {
        const x = if (a.n[0] == @backingInt(Store.f32)) at(f32, a.p[0])[i] else if (a.n[0] == @backingInt(Store.bf16)) brain(at(u16, a.p[0])[i]) else half(at(u16, a.p[0])[i]);
        store(a.n[0], a.p[0], i, x / (1 + exp(-at(f32, a.p[1])[i])));
    }
    /// The short sum over the last tokens of each channel, bent.
    /// p: x (f32), the filter ([tap][channel], the last tap for the token
    /// itself), states, slot and place of each row, the first row of each
    /// row's run (u32), out (f32). n: length of a line of x and of out,
    /// channels, taps, numbers of the state of a slot, which begins with the
    /// channels of the earlier tokens, the oldest first. An item is a number
    /// of a line.
    pub fn short(i: u32, a: Args) void {
        const row = i / a.n[0];
        const c = i % a.n[0];
        if (c >= a.n[1]) {
            at(f32, a.p[5])[i] = 0;
            return;
        }
        const before = a.n[2] - 1;
        const inside = row - at(u32, a.p[4])[row];
        const held = at(f32, a.p[2] + 4 * @as(u64, at(u32, a.p[3] + 8 * @as(u64, row))[0]) * a.n[3]);
        const weights = at(f32, a.p[1]);
        var sum: f32 = 0;
        var tap: u32 = 0;
        while (tap < a.n[2]) : (tap += 1) {
            const x = if (inside + tap < before) held[@as(u64, inside + tap) * a.n[1] + c] else at(f32, a.p[0])[@as(u64, row + tap - before) * a.n[0] + c];
            sum += x * weights[@as(u64, tap) * a.n[1] + c];
        }
        at(f32, a.p[5])[i] = sum / (1 + exp(-sum));
    }
    /// Afterwards: the last tokens of each run become the earlier ones.
    /// p: x (f32), states, runs. n: as above. An item is a channel of a run.
    pub fn recall(i: u32, a: Args) void {
        const c = i % a.n[1];
        const of = at(u32, a.p[2] + 16 * @as(u64, i / a.n[1]));
        const before = a.n[2] - 1;
        const held = at(f32, a.p[1] + 4 * @as(u64, of[2]) * a.n[3]);
        var to: u32 = 0;
        while (to < before) : (to += 1) {
            const from = of[1] + to;
            held[@as(u64, to) * a.n[1] + c] = if (from < before) held[@as(u64, from) * a.n[1] + c] else at(f32, a.p[0])[@as(u64, of[0] + from - before) * a.n[0] + c];
        }
    }
    /// 1 / sqrt(sum of squares + f0) of each head of queries and keys.
    /// p: rows (f32), out (f32). n: length of a line, heads in it, numbers of
    /// a head. An item is a head.
    pub fn lengths(i: u32, a: Args) void {
        const x = at(f32, a.p[0] + 4 * (@as(u64, i / a.n[1]) * a.n[0] + (i % a.n[1]) * a.n[2]));
        var sum: f32 = a.f[0];
        var k: u32 = 0;
        while (k < a.n[2]) : (k += 1) sum = @mulAdd(f32, x[k], x[k], sum);
        at(f32, a.p[1])[i] = 1 / @sqrt(sum);
    }
    /// What a value head keeps of its state and how much it learns:
    /// exp(rate * log(1 + exp(alpha + step))) and 1 / (1 + exp(-beta)).
    /// p: alpha, beta (f32, by row and head), rate, step (f32, by head), out
    /// (two f32 for each row and head). n: heads. An item is a head of a row.
    pub fn rates(i: u32, a: Args) void {
        const head = i % a.n[0];
        const x = at(f32, a.p[0])[i] + at(f32, a.p[3])[head];
        // log(1 + y) for y up to 1, as a series in y / (2 + y).
        const y = exp(-@abs(x));
        const s = y / (2 + y);
        const two = s * s;
        var sum: f32 = 0;
        inline for (UpTo(8).all) |j| sum = @mulAdd(f32, sum, two, 1 / real(15 - 2 * j));
        const soft = @max(x, 0) + 2 * s * sum;
        at(f32, a.p[4])[2 * i] = exp(at(f32, a.p[2])[head] * soft);
        at(f32, a.p[4])[2 * i + 1] = 1 / (1 + exp(-at(f32, a.p[1])[i]));
    }

    // Of several streams, the table of word pairs and the index of places:
    // streams.sig has the sums. All numbers are f32 unless it is said.

    /// Numbers as they are, stored in another way. p: from, to. n: how `to`
    /// is stored.
    pub fn recast(i: u32, a: Args) void {
        store(a.n[0], a.p[1], i, at(f32, a.p[0])[i]);
    }
    /// What goes into the second matrix of a mix: x / (1 + exp(-x)) for
    /// x = low / streams. p: low, out. n: length of a line of low, of a line
    /// of out, numbers of a row of out, streams, how `out` is stored. An item
    /// is a number of a line of out.
    pub fn narrow(i: u32, a: Args) void {
        const c = i % a.n[1];
        const x = if (c < a.n[2]) at(f32, a.p[0] + 4 * @as(u64, i / a.n[1]) * a.n[0])[c] / real(a.n[3]) else 0;
        store(a.n[4], a.p[1], i, x / (1 + exp(-x)));
    }
    /// The streams become one: the mean of x / (1 + exp(-gate)). p: x, gates
    /// (row, stream, number), out. n: numbers of a stream, streams, how `out`
    /// is stored. An item is a number of out.
    pub fn merge(i: u32, a: Args) void {
        const c = i % a.n[0];
        const first = @as(u64, i / a.n[0]) * a.n[1];
        var sum: f32 = 0;
        var s: u32 = 0;
        while (s < a.n[1]) : (s += 1) {
            const k = (first + s) * a.n[0] + c;
            sum += at(f32, a.p[0])[k] / (1 + exp(-at(f32, a.p[1])[k]));
        }
        store(a.n[2], a.p[2], i, sum / real(a.n[1]));
    }
    /// x += given * 2 / (1 + exp(-share / streams)). p: x (row, stream,
    /// number), given (row, number), low. n: numbers of a stream, streams,
    /// length of a line of low, where the shares of the streams begin there.
    /// An item is a number of x.
    pub fn spread(i: u32, a: Args) void {
        const c = i % a.n[0];
        const stream = (i / a.n[0]) % a.n[1];
        const row: u64 = i / a.n[0] / a.n[1];
        const share = at(f32, a.p[2] + 4 * row * a.n[2])[a.n[3] + stream] / real(a.n[1]);
        at(f32, a.p[0])[i] += at(f32, a.p[1] + 4 * row * a.n[0])[c] * (2 / (1 + exp(-share)));
    }
    /// How much of its value each stream takes out of the table. p: keys, what
    /// asks for them (row, stream, number), out. n: numbers of a stream. An
    /// item is a stream of a row.
    pub fn weigh(i: u32, a: Args) void {
        const keys = at(f32, a.p[0] + 4 * @as(u64, i) * a.n[0]);
        const asks = at(f32, a.p[1] + 4 * @as(u64, i) * a.n[0]);
        var dot: f32 = 0;
        var k: u32 = 0;
        while (k < a.n[0]) : (k += 1) dot = @mulAdd(f32, keys[k], asks[k], dot);
        dot /= @sqrt(real(a.n[0]));
        const much = @sqrt(@max(@abs(dot), 1e-6));
        const x = if (dot < 0) -much else if (dot > 0) much else 0;
        at(f32, a.p[2])[i] = 1 / (1 + exp(-x));
    }
    /// What each stream takes: its share of the row's value. p: values (row,
    /// number), what `weigh` gave, out (row, stream, number). n: numbers of a
    /// stream, streams. An item is a number of out.
    pub fn grant(i: u32, a: Args) void {
        const row: u64 = i / a.n[0] / a.n[1];
        at(f32, a.p[2])[i] = at(f32, a.p[0] + 4 * row * a.n[0])[i % a.n[0]] * at(f32, a.p[1])[i / a.n[0]];
    }
    /// x += taken + the bent short sum over tokens that lie apart.
    /// p: the rows that are summed, taken, the filter ([tap][channel]), the
    /// earlier rows in the states, slot and place of each row (u32), the
    /// first row of each row's run (u32), x. n: channels, which make a line,
    /// taps, how far these lie apart, numbers of the state of a slot. `recall`
    /// keeps the rows afterwards. An item is a number of x.
    pub fn distant(i: u32, a: Args) void {
        const row = i / a.n[0];
        const c = i % a.n[0];
        const before = (a.n[1] - 1) * a.n[2];
        const inside = row - at(u32, a.p[5])[row];
        const held = at(f32, a.p[3] + 4 * @as(u64, at(u32, a.p[4] + 8 * @as(u64, row))[0]) * a.n[3]);
        var sum: f32 = 0;
        var tap: u32 = 0;
        while (tap < a.n[1]) : (tap += 1) {
            const where = tap * a.n[2];
            const x = if (inside + where < before) held[@as(u64, inside + where) * a.n[0] + c] else at(f32, a.p[0])[@as(u64, row + where - before) * a.n[0] + c];
            sum += x * at(f32, a.p[2])[@as(u64, tap) * a.n[0] + c];
        }
        at(f32, a.p[6])[i] += at(f32, a.p[1])[i] + sum / (1 + exp(-sum));
    }
    /// The mean of the keys of each pool, at the row that completes it; other
    /// rows give zeros. p: keys, the last keys in the states (place in the
    /// pool, number), slot and place of each row (u32), the first row of each
    /// row's run (u32), out. n: length of a line of keys and of out, numbers
    /// of a key, places of a pool, numbers of the state of a slot. An item is
    /// a number of a line.
    pub fn average(i: u32, a: Args) void {
        const row = i / a.n[0];
        const c = i % a.n[0];
        const of = at(u32, a.p[2] + 8 * @as(u64, row));
        at(f32, a.p[4])[i] = 0;
        if (c >= a.n[1] or (of[1] + 1) % a.n[2] != 0) return;
        const inside = row - at(u32, a.p[3])[row];
        const held = at(f32, a.p[1] + 4 * @as(u64, of[0]) * a.n[3]);
        var sum: f32 = 0;
        var k: u32 = 0;
        while (k < a.n[2]) : (k += 1) {
            const back = a.n[2] - 1 - k;
            sum += if (back <= inside) at(f32, a.p[0])[@as(u64, row - back) * a.n[0] + c] else held[@as(u64, k) * a.n[1] + c];
        }
        at(f32, a.p[4])[i] = sum / real(a.n[2]);
    }
    /// Turns the first numbers of each head, halves together. p: from, cosine
    /// and sine of each pair of each row, to, and 0 or slot and place of each
    /// row (u32): then a row that completes a pool goes to this pool's place
    /// in `to` (slot, pool, number) and others nowhere. n: length of a line,
    /// numbers of a head, pairs that turn, places of a pool, pools of a slot.
    /// An item is a number of a line.
    pub fn swing(i: u32, a: Args) void {
        const row = i / a.n[0];
        const c = i % a.n[0];
        const k = c % a.n[1];
        const from = at(f32, a.p[0]);
        var x = from[i];
        if (k < 2 * a.n[2]) {
            const pair = if (k < a.n[2]) k else k - a.n[2];
            const t = at(f32, a.p[1] + 8 * (@as(u64, row) * a.n[2] + pair));
            const one = from[i - k + pair];
            const two = from[i - k + a.n[2] + pair];
            x = if (k < a.n[2]) one * t[0] - two * t[1] else one * t[1] + two * t[0];
        }
        if (a.p[3] == 0) {
            at(f32, a.p[2])[i] = x;
            return;
        }
        const of = at(u32, a.p[3] + 8 * @as(u64, row));
        if (c < a.n[1] and (of[1] + 1) % a.n[3] == 0) at(f32, a.p[2])[(@as(u64, of[0]) * a.n[4] + of[1] / a.n[3]) * a.n[1] + c] = x;
    }
    /// Afterwards: the last keys of each run go into the states. p: keys,
    /// states, slot and place of each row (u32), runs. n: as for `average`.
    /// An item is a number of a key of a run.
    pub fn ring(i: u32, a: Args) void {
        const c = i % a.n[1];
        const of = at(u32, a.p[3] + 16 * @as(u64, i / a.n[1]));
        const held = at(f32, a.p[1] + 4 * @as(u64, of[2]) * a.n[3]);
        var back: u32 = 0;
        while (back < @min(a.n[2], of[1])) : (back += 1) {
            const row = of[0] + of[1] - 1 - back;
            const place = at(u32, a.p[2] + 8 * @as(u64, row))[1];
            held[@as(u64, place % a.n[2]) * a.n[1] + c] = at(f32, a.p[0])[@as(u64, row) * a.n[0] + c];
        }
    }
    /// How well a pool suits a row: the sum over the heads that ask of
    /// max(0, ask . key) / sqrt(numbers of a key). p: asks (row, head,
    /// number), pools (slot, pool, number), slot and place of each row (u32),
    /// out (row, pool). n: length of a line of asks, heads, numbers of a key,
    /// places of a pool, pools of a slot, the first row, pools of a row of
    /// out. An item is a pool of a row; of those not complete nothing is said.
    pub fn suit(i: u32, a: Args) void {
        const pool = i % a.n[6];
        const row = a.n[5] + i / a.n[6];
        const of = at(u32, a.p[2] + 8 * @as(u64, row));
        if (pool >= (of[1] + 1) / a.n[3]) return;
        const key = at(f32, a.p[1] + 4 * (@as(u64, of[0]) * a.n[4] + pool) * a.n[2]);
        const root = 1 / @sqrt(real(a.n[2]));
        var score: f32 = 0;
        var head: u32 = 0;
        while (head < a.n[1]) : (head += 1) {
            const ask = at(f32, a.p[0] + 4 * (@as(u64, row) * a.n[0] + head * a.n[2]));
            var dot: f32 = 0;
            var k: u32 = 0;
            while (k < a.n[2]) : (k += 1) dot = @mulAdd(f32, ask[k], key[k], dot);
            score += @max(0, dot) * root;
        }
        at(f32, a.p[3])[i] = score;
    }
};
/// Numbers of a key that `rule` takes at most.
pub const most_key = 128;
pub const Kernel = std.meta.DeclEnum(list);

// ── Teams ───────────────────────────────────────────────────────────────────

pub const Shared = if (card) [*]addrspace(.shared) f32 else [*]f32;

pub inline fn putEight(s: Shared, i: u32, x: anytype) void {
    const P = if (card) *addrspace(.shared) @TypeOf(x) else *@TypeOf(x);
    @as(P, @ptrCast(@alignCast(s + i))).* = x;
}
pub inline fn getEight(comptime T: type, s: Shared, i: u32) T {
    const P = if (card) *addrspace(.shared) T else *T;
    return @as(P, @ptrCast(@alignCast(s + i))).*;
}
/// Waits for all threads of the block.
pub inline fn wait() void {
    if (!card) return play.wait();
    asm volatile ("bar.sync 0;" ::: .{ .memory = true });
}
/// The value of the thread of 32 whose number differs in the bits of `by`.
inline fn other(x: f32, comptime by: u32) f32 {
    if (!card) return play.other(x, by);
    return @bitCast(asm volatile ("shfl.sync.bfly.b32 %[r], %[x], %[by], 31, -1;"
        : [r] "=r" (-> u32),
        : [x] "r" (@as(u32, @bitCast(x))),
          [by] "n" (by),
    ));
}
pub inline fn sumOf32(x: f32) f32 {
    var y = x;
    inline for (UpTo(5).all) |i| y += other(y, 1 << i);
    return y;
}
pub inline fn mostOf32(x: f32) f32 {
    var y = x;
    inline for (UpTo(5).all) |i| y = @max(y, other(y, 1 << i));
    return y;
}

/// c += a . b on 32 threads. Which thread holds which numbers of the three
/// matrices is laid down in the PTX manual and written out in `Hold`.
inline fn tensor(comptime kind: []const u8, a: [4]u32, b: [2]u32, c: *[4]f32) void {
    var r0: f32 = undefined;
    var r1: f32 = undefined;
    var r2: f32 = undefined;
    var r3: f32 = undefined;
    asm volatile ("mma.sync.aligned.m16n8k16.row.col.f32." ++ kind ++ "." ++ kind ++ ".f32 {%[r0],%[r1],%[r2],%[r3]}, {%[a0],%[a1],%[a2],%[a3]}, {%[b0],%[b1]}, {%[c0],%[c1],%[c2],%[c3]};"
        : [r0] "=f" (r0),
          [r1] "=f" (r1),
          [r2] "=f" (r2),
          [r3] "=f" (r3),
        : [a0] "r" (a[0]),
          [a1] "r" (a[1]),
          [a2] "r" (a[2]),
          [a3] "r" (a[3]),
          [b0] "r" (b[0]),
          [b1] "r" (b[1]),
          [c0] "f" (c[0]),
          [c1] "f" (c[1]),
          [c2] "f" (c[2]),
          [c3] "f" (c[3]),
    );
    c.* = .{ r0, r1, r2, r3 };
}
const Hold = struct {
    /// a[row][k], for the i-th register: two values, at k and k + 1.
    inline fn a(lane: u32, i: u32) [2]u32 {
        return .{ lane / 4 + (i & 1) * 8, (lane % 4) * 2 + (i >> 1) * 8 };
    }
    /// b[k][column]: two values, at k and k + 1.
    inline fn b(lane: u32, i: u32) [2]u32 {
        return .{ (lane % 4) * 2 + i * 8, lane / 4 };
    }
    /// c[row][column], one value for each register.
    inline fn c(lane: u32, i: u32) [2]u32 {
        return .{ lane / 4 + (i >> 1) * 8, (lane % 4) * 2 + (i & 1) };
    }
};

pub const teams = struct {
    /// x / sqrt(mean of squares + f0) * gain; `pass` leaves x as it is. A
    /// block makes one row. Width: a multiple of 4. p: x, gain, out, and 0 or
    /// what is added to x first, times f1. n: width, rows, rows side by side
    /// in a line, length of a line of x, a line of out, how `out` is stored.
    fn Norm(comptime gained: bool) type {
        return struct {
            pub const words = 4;
            pub fn blocks(a: Args) u32 {
                return a.n[1];
            }
            inline fn run(t: u32, group: u32, a: Args, s: Shared) void {
                const inside = @as(u64, group % a.n[2]) * a.n[0];
                const row = group / a.n[2];
                const Four = @Vector(4, f32);
                const start = 4 * (@as(u64, row) * a.n[3] + inside);
                const x = at(Four, a.p[0] + start);
                const pieces = a.n[0] / 4;
                // Several are asked for before the first is needed.
                const ahead = 4;
                var sum: f32 = 0;
                var i = t;
                while (i < pieces) : (i += ahead * threads) {
                    var y: [ahead]Four = undefined;
                    var z: [ahead]Four = undefined;
                    inline for (UpTo(ahead).all) |j| {
                        const piece = @min(i + j * threads, pieces - 1);
                        y[j] = x[piece];
                        z[j] = if (a.p[3] != 0) at(Four, a.p[3] + start)[piece] else @splat(0);
                    }
                    inline for (UpTo(ahead).all) |j| if (i + j * threads < pieces) {
                        const all = y[j] + z[j] * @as(Four, @splat(a.f[1]));
                        if (a.p[3] != 0) x[i + j * threads] = all;
                        sum += @reduce(.Add, all * all);
                    };
                }
                sum = sumOf32(sum);
                if (t % 32 == 0) s[t / 32] = sum;
                wait();
                const by = if (!gained) 1 else 1 / @sqrt((s[0] + s[1] + s[2] + s[3]) / real(a.n[0]) + a.f[0]);
                i = t;
                while (i < pieces) : (i += ahead * threads) {
                    var y: [ahead]Four = undefined;
                    var gain: [ahead]Four = undefined;
                    inline for (UpTo(ahead).all) |j| {
                        const piece = @min(i + j * threads, pieces - 1);
                        y[j] = x[piece];
                        if (gained) gain[j] = at(Four, a.p[1])[piece];
                    }
                    inline for (UpTo(ahead).all) |j| if (i + j * threads < pieces) {
                        const to = @as(u64, row) * a.n[4] + inside + (i + j * threads) * 4;
                        inline for (UpTo(4).all) |l| store(a.n[5], a.p[2], to + l, if (gained) y[j][l] * by * gain[j][l] else y[j][l]);
                    };
                }
            }
        };
    }
    pub const norm = Norm(true);
    pub const pass = Norm(false);

    /// The rule of the layers that carry a state, for all rows of a run one
    /// after the other (states.sig has the lines). A block has 32 numbers of
    /// the values of one head; four threads share one, each with 32 numbers of
    /// its column of S, which stay with the thread from the first row to the
    /// last. Keys and values: multiples of 4 numbers, a key `most_key` at most.
    /// p: queries, keys and values of each row (f32), states, out (f32), what
    /// `lengths` and `rates` gave, runs. n: runs, value heads, numbers of a
    /// value, of a key, key heads, length of a line of the rows, of a line of
    /// out, numbers of the state of a slot, of those before S. f0: what
    /// queries are multiplied with beside their length.
    pub const rule = struct {
        /// Query and key of two rows: one is read while the other is brought.
        pub const words = 2 * 2 * most_key;
        inline fn pieces(a: Args) u32 {
            return (a.n[2] + 31) / 32;
        }
        pub fn blocks(a: Args) u32 {
            return a.n[0] * a.n[1] * pieces(a);
        }
        inline fn run(t: u32, group: u32, a: Args, s: Shared) void {
            const Four = @Vector(4, f32);
            const piece = group % pieces(a);
            const head = (group / pieces(a)) % a.n[1];
            const of = at(u32, a.p[5] + 16 * @as(u64, group / pieces(a) / a.n[1]));
            const first = of[0];
            const count = of[1];
            const size = a.n[3];
            const column = piece * 32 + t / 4;
            const here = column < a.n[2];
            const from = (t % 4) * 32;
            const asks = (head % a.n[4]) * size;
            const held = at(Four, a.p[1] + 4 * (@as(u64, of[2]) * a.n[7] + a.n[8] + @as(u64, head * a.n[2] + column) * size + from));
            var own: [8]Four = @splat(@splat(0));
            inline for (UpTo(8).all) |i| if (here and from + i * 4 < size) {
                own[i] = held[i];
            };
            var row: u32 = 0;
            while (row < count) : (row += 1) {
                const line = at(f32, a.p[0] + 4 * @as(u64, first + row) * a.n[5]);
                const by = at(f32, a.p[3] + 8 * @as(u64, first + row) * a.n[4]);
                const now = (row % 2) * 2 * most_key;
                s[now + t] = if (t < size) line[asks + t] * by[head % a.n[4]] * a.f[0] else 0;
                s[now + most_key + t] = if (t < size) line[a.n[4] * size + asks + t] * by[a.n[4] + head % a.n[4]] else 0;
                wait();
                const rates = at(f32, a.p[4] + 8 * (@as(u64, first + row) * a.n[1] + head));
                const keeps: Four = @splat(rates[0]);
                var q: [8]Four = undefined;
                var k: [8]Four = undefined;
                inline for (UpTo(8).all) |i| {
                    q[i] = getEight(Four, s, now + from + i * 4);
                    k[i] = getEight(Four, s, now + most_key + from + i * 4);
                }
                var all: Four = @splat(0);
                inline for (UpTo(8).all) |i| all = @mulAdd(Four, own[i], k[i], all);
                var sum = @reduce(.Add, all);
                sum += other(sum, 1);
                sum += other(sum, 2);
                const v = if (here) line[2 * a.n[4] * size + head * a.n[2] + column] else 0;
                const learns: Four = @splat(rates[1] * (v - rates[0] * sum));
                all = @splat(0);
                inline for (UpTo(8).all) |i| {
                    own[i] = @mulAdd(Four, k[i], learns, own[i] * keeps);
                    all = @mulAdd(Four, own[i], q[i], all);
                }
                sum = @reduce(.Add, all);
                sum += other(sum, 1);
                sum += other(sum, 2);
                if (here and t % 4 == 0) at(f32, a.p[2] + 4 * @as(u64, first + row) * a.n[6])[head * a.n[2] + column] = sum;
            }
            inline for (UpTo(8).all) |i| if (here and from + i * 4 < size) {
                held[i] = own[i];
            };
        }
    };

    /// out[row] = sum of w[row][k] * x[k] + bias, for up to `most` rows x and
    /// up to three matrices of the same kind and inner size. What a row gives
    /// does not depend on the others.
    /// p: x (f32), then for each matrix w, bias or 0, out (f32).
    /// n: inner size, bytes of a line, rows of each matrix, length of a line
    /// of x, of a line of each out, how many x.
    /// Each thread takes 64 numbers of x along `rows` rows.
    fn Vector(comptime kind: Kind, comptime most: u32) type {
        return struct {
            const rows = 16;
            const ahead = 4;
            pub const words = threads * rows * most;
            inline fn sets(a: Args) u32 {
                return @max(1, threads / ((a.n[0] + 63) / 64));
            }
            pub fn blocks(a: Args) u32 {
                return blocksOf(a, 0) + blocksOf(a, 1) + blocksOf(a, 2);
            }
            inline fn blocksOf(a: Args, m: u32) u32 {
                const some = sets(a) * rows;
                return (a.n[2 + m] + some - 1) / some;
            }
            inline fn run(t: u32, all: u32, a: Args, s: Shared) void {
                const one = blocksOf(a, 0);
                const two = one + blocksOf(a, 1);
                const group = if (all < one) all else if (all < two) all - one else all - two;
                const count = if (all < one) a.n[2] else if (all < two) a.n[3] else a.n[4];
                const matrix = if (all < one) a.p[1] else if (all < two) a.p[4] else a.p[7];
                const bias = if (all < one) a.p[2] else if (all < two) a.p[5] else a.p[8];
                const out = if (all < one) a.p[3] else if (all < two) a.p[6] else a.p[9];
                const out_line = if (all < one) a.n[6] else if (all < two) a.n[7] else a.n[8];
                const line = lineOf(a.n[0]);
                const units = line / 64;
                const some = sets(a);
                const set = if (some == 1) 0 else t / units;
                const first = (group * some + set) * rows;
                var unit = if (some == 1) t else t % units;
                inline for (UpTo(rows * most).all) |r| s[r * threads + t] = 0;
                while (unit < units and set < some) : (unit += threads) {
                    const k = unit * 64;
                    var x: [most][64]f32 = undefined;
                    inline for (UpTo(most).all) |q| inline for (UpTo(16).all) |i| {
                        const four = at(@Vector(4, f32), a.p[0] + 4 * (@as(u64, @min(q, a.n[9] - 1)) * a.n[5] + k + i * 4))[0];
                        inline for (UpTo(4).all) |j| x[q][i * 4 + j] = four[j];
                    };
                    const plain = kind == .f16 or kind == .bf16;
                    var column: [most]if (plain) void else Column = undefined;
                    if (!plain) inline for (UpTo(most).all) |q| {
                        column[q] = Column.from(&x[q]);
                    };
                    var r: u32 = 0;
                    while (r < rows and first + r < count) : (r += ahead) {
                        // Some rows are asked for before the first is needed.
                        var raw: [ahead]Raw = undefined;
                        inline for (UpTo(ahead).all) |i| raw[i] = fetch(kind, matrix + @as(u64, @min(first + r + i, count - 1)) * a.n[1], line, k);
                        inline for (UpTo(ahead).all) |j| {
                            const w = if (plain) open(kind, &raw[j], k) else bytesOf(kind, &raw[j], k);
                            inline for (UpTo(most).all) |q| if (q == 0 or q < a.n[9]) {
                                var sum: f32 = 0;
                                if (plain) {
                                    inline for (UpTo(64).all) |i| sum = @mulAdd(f32, w[i], x[q][i], sum);
                                } else sum = column[q].dot(&w);
                                s[(q * rows + r + j) * threads + t] += sum;
                            };
                        }
                    }
                }
                wait();
                var o = t;
                while (o < some * rows) : (o += threads) {
                    const row = group * some * rows + o;
                    if (row >= count) return;
                    inline for (UpTo(most).all) |q| if (q == 0 or q < a.n[9]) {
                        var sum: f32 = if (bias != 0) at(f32, bias)[row] else 0;
                        const from = o / rows * units;
                        var i: u32 = 0;
                        while (i < @min(units, threads)) : (i += 1) sum += s[(q * rows + o % rows) * threads + from + i];
                        at(f32, out + 4 * @as(u64, q) * out_line)[row] = sum;
                    };
                }
            }
        };
    }
    pub const vector_f16 = Vector(.f16, 1);
    pub const vectors_f16 = Vector(.f16, together);
    pub const vector_bf16 = Vector(.bf16, 1);
    pub const vectors_bf16 = Vector(.bf16, together);
    pub const vector_q4_0 = Vector(.q4_0, 1);
    pub const vectors_q4_0 = Vector(.q4_0, together);
    pub const vector_q8_0 = Vector(.q8_0, 1);
    pub const vectors_q8_0 = Vector(.q8_0, together);
    pub const vector_q4_k = Vector(.q4_k, 1);
    pub const vectors_q4_k = Vector(.q4_k, together);
    pub const vector_q5_k = Vector(.q5_k, 1);
    pub const vectors_q5_k = Vector(.q5_k, together);
    pub const vector_q6_k = Vector(.q6_k, 1);
    pub const vectors_q6_k = Vector(.q6_k, together);

    /// The same for the experts that rows have chosen, whose matrices lie one
    /// below the other in one. A pair is one of the experts of one row.
    /// p: x, w, 0, out (a line for each pair); p7: the expert of each pair
    /// (u32). n as above for a single matrix, whose rows are those of one
    /// expert; n10: pairs, n11: how many follow each other for the same x.
    fn Expert(comptime kind: Kind) type {
        const One = Vector(kind, 1);
        return struct {
            pub const words = One.words;
            pub fn blocks(a: Args) u32 {
                return One.blocks(a) * a.n[10];
            }
            inline fn run(t: u32, group: u32, a: Args, s: Shared) void {
                const each = One.blocks(a);
                const pair = group / each;
                var b = a;
                b.p[0] += 4 * @as(u64, pair / a.n[11]) * a.n[5];
                b.p[1] += @as(u64, at(u32, a.p[7])[pair]) * a.n[2] * a.n[1];
                b.p[3] += 4 * @as(u64, pair) * a.n[6];
                One.run(t, group % each, b, s);
            }
        };
    }
    pub const expert_f16 = Expert(.f16);
    pub const expert_bf16 = Expert(.bf16);
    pub const expert_q4_0 = Expert(.q4_0);
    pub const expert_q8_0 = Expert(.q8_0);
    pub const expert_q4_k = Expert(.q4_k);
    pub const expert_q5_k = Expert(.q5_k);
    pub const expert_q6_k = Expert(.q6_k);

    /// Vector's work for many x at once, on the tensor cores. A block makes 128
    /// rows (of x) and 128 columns (rows of w) and goes along the inner side.
    /// p: w, x (bf16), bias or 0, out (f32), 0 or a list (u32) that says which
    /// line of x each row takes, once divided by n6. n: inner size, columns,
    /// rows, bytes of a line of w, length of a line of x, of out.
    fn Product(comptime kind: Kind) type {
        return struct {
            const side = 128;
            const depth = 64;
            /// Rows lie a little apart, so that the threads of a warp read from
            /// different banks. In pairs of bf16.
            const pitch = (depth + 8) / 2;
            pub const words = 2 * side * pitch;
            pub fn blocks(a: Args) u32 {
                return ((a.n[1] + side - 1) / side) * ((a.n[2] + side - 1) / side);
            }
            const Load = struct { x: [8]Eight, w: Raw };

            inline fn bring(t: u32, x_line: u32, column: u32, a: Args, k: u32) Load {
                var l: Load = undefined;
                const line = lineOf(a.n[0]);
                const from = a.p[1] + 2 * (@as(u64, x_line) * a.n[4] + k);
                inline for (UpTo(8).all) |i| l.x[i] = eight(from + 16 * i);
                const w = a.p[0] + @as(u64, @min(column + t, a.n[1] - 1)) * a.n[3];
                l.w = fetch(kind, w, line, k);
                return l;
            }
            inline fn run(t: u32, group: u32, a: Args, s: Shared) void {
                const down = (a.n[2] + side - 1) / side;
                const row = (group % down) * side;
                const column = group / down * side;
                const line = lineOf(a.n[0]);
                var c: [4][8][4]f32 = @splat(@splat(@splat(0)));
                const mine = @min(row + t, a.n[2] - 1);
                const x_line = if (a.p[4] != 0) at(u32, a.p[4])[mine] / a.n[6] else mine;
                var next = bring(t, x_line, column, a, 0);
                var k: u32 = 0;
                while (k < line) : (k += depth) {
                    inline for (UpTo(8).all) |i| putEight(s, t * pitch + i * 4, next.x[i]);
                    const w = open(kind, &next.w, k);
                    inline for (UpTo(8).all) |i| {
                        var x: Eight = undefined;
                        inline for (UpTo(4).all) |j| x[j] = twoBrains(w[i * 8 + j * 2], w[i * 8 + j * 2 + 1]);
                        putEight(s, (side + t) * pitch + i * 4, x);
                    }
                    // While the tensor cores work on this piece the next is on
                    // its way.
                    if (k + depth < line) next = bring(t, x_line, column, a, k + depth);
                    wait();
                    inline for (UpTo(depth / 16).all) |step| {
                        var r: [8][2]u32 = undefined;
                        inline for (UpTo(8).all) |n| inline for (UpTo(2).all) |i| {
                            const h = Hold.b(t % 32, i);
                            r[n][i] = @bitCast(s[(side + ((t / 32) % 2) * 64 + n * 8 + h[1]) * pitch + step * 8 + h[0] / 2]);
                        };
                        inline for (UpTo(4).all) |m| {
                            var l: [4]u32 = undefined;
                            inline for (UpTo(4).all) |i| {
                                const h = Hold.a(t % 32, i);
                                l[i] = @bitCast(s[(t / 64 * 64 + m * 16 + h[0]) * pitch + step * 8 + h[1] / 2]);
                            }
                            inline for (UpTo(8).all) |n| tensor("bf16", l, r[n], &c[m][n]);
                        }
                    }
                    wait();
                }
                inline for (UpTo(4).all) |m| inline for (UpTo(8).all) |n| inline for (UpTo(4).all) |i| {
                    const h = Hold.c(t % 32, i);
                    const y = row + t / 64 * 64 + m * 16 + h[0];
                    const x = column + ((t / 32) % 2) * 64 + n * 8 + h[1];
                    if (y < a.n[2] and x < a.n[1]) {
                        const add = if (a.p[2] != 0) at(f32, a.p[2])[x] else 0;
                        at(f32, a.p[3] + 4 * (@as(u64, y) * a.n[5] + x))[0] = c[m][n][i] + add;
                    }
                };
            }
        };
    }
    pub const product_f16 = Product(.f16);
    pub const product_bf16 = Product(.bf16);
    pub const product_q4_0 = Product(.q4_0);
    pub const product_q8_0 = Product(.q8_0);
    pub const product_q4_k = Product(.q4_k);
    pub const product_q5_k = Product(.q5_k);
    pub const product_q6_k = Product(.q6_k);

    /// 32 numbers of a kept row, as they lie.
    pub fn Cell(comptime kind: Kept) type {
        return struct {
            const pieces = switch (kind) {
                .f16 => 4,
                .q8 => 2,
                .q4 => 1,
            };
            data: [pieces]Eight,
            scale: f32,

            /// Bytes of a group: of a row, and of all.
            inline fn line(size: u32) u32 {
                return switch (kind) {
                    .f16 => 2 * size,
                    .q8 => size,
                    .q4 => size / 2,
                };
            }
            pub inline fn whole(size: u32, places: u32) u64 {
                return @as(u64, places) * (line(size) + if (kind == .f16) 0 else size / 16);
            }
            /// `lane`: a multiple of 32.
            pub inline fn fetch(group: u64, size: u32, places: u32, place: u32, lane: u32) @This() {
                var c: @This() = undefined;
                const from = group + @as(u64, place) * line(size) + line(lane);
                inline for (UpTo(pieces).all) |i| c.data[i] = eight(from + 16 * i);
                c.scale = if (kind == .f16) 1 else scaleAt(group, size, places, place, lane);
                return c;
            }
            inline fn scaleAt(group: u64, size: u32, places: u32, place: u32, lane: u32) f32 {
                return half(at(u16, group + @as(u64, places) * line(size) + @as(u64, place) * (size / 16))[lane / 32]);
            }
            /// Still without the scale.
            pub inline fn number(c: *const @This(), comptime i: u32) f32 {
                return switch (kind) {
                    .f16 => half(c.data[i / 8][(i % 8) / 2] >> ((i % 2) * 16)),
                    .q8 => byte(c.data[i / 16][(i % 16) / 4] >> ((i % 4) * 8)),
                    .q4 => real((c.data[0][i / 8] >> ((i % 8) * 4)) & 15) - 8,
                };
            }
            inline fn byte(x: u32) f32 {
                return @floatFromInt(@as(i8, @bitCast(@as(u8, @truncate(x)))));
            }
            /// 8 numbers from `lane` on, a multiple of 8, as halves.
            inline fn halves(group: u64, size: u32, places: u32, place: u32, lane: u32) Eight {
                const from = group + @as(u64, place) * line(size) + line(lane);
                if (kind == .f16) return eight(from);
                const scale = scaleAt(group, size, places, place, lane);
                var x: [8]f32 = undefined;
                if (kind == .q8) {
                    const got = at(@Vector(2, u32), from)[0];
                    inline for (UpTo(8).all) |i| x[i] = byte(got[i / 4] >> ((i % 4) * 8)) * scale;
                } else {
                    const got = at(u32, from)[0];
                    inline for (UpTo(8).all) |i| x[i] = (real((got >> (i * 4)) & 15) - 8) * scale;
                }
                var out: Eight = undefined;
                inline for (UpTo(4).all) |i| out[i] = toHalf(x[2 * i]) | (toHalf(x[2 * i + 1]) << 16);
                return out;
            }
        };
    }

    // Attention. p: queries (f16: head, row, number), keys and values as
    // kept.sig says, out (row, head, number). f0: factor of the scores, f1:
    // their limit or 0. A
    // query at place p sees the keys up to p.
    // n: queries, 1: said below, length of a row of q, k and v (a multiple of
    // 32), heads, heads that share a group, length of a line of out, numbers
    // of a head, places of a group, how `out` is stored, how many places back
    // a query sees, itself included, groups that a slot has.

    /// For one or a few queries, each of any slot: a block makes 128 numbers
    /// of one query of one head, and each thread goes along its own keys.
    /// p4: slot and place of each query. p5: places of a block, less one; a
    /// query sees to the end of its block.
    fn Look(comptime kind: Kept) type {
        return struct {
            const part = 128;
            pub const words = 4 * (part + 8) + 512;
            pub fn blocks(a: Args) u32 {
                return a.n[0] * a.n[3] * ((a.n[6] + part - 1) / part);
            }
            inline fn run(t: u32, index: u32, a: Args, s: Shared) void {
                const parts = (a.n[6] + part - 1) / part;
                const first = (index % parts) * part;
                const head = (index / parts) % a.n[3];
                const query = index / parts / a.n[3];
                const size = a.n[2];
                const C = Cell(kind);
                const group = placeGroup(a.p[4], query, a.n[10], head / a.n[4]) * C.whole(size, a.n[7]);
                const q_room = 4 * (part + 8);
                var i = t;
                while (i < size) : (i += threads) s[q_room + i] = half(at(u16, a.p[0] + 2 * (@as(u64, head) * a.n[0] + query) * size)[i]);
                wait();
                var out: [part]f32 = @splat(0);
                var most: f32 = -3.0e38;
                var sum: f32 = 0;
                const place = at(u32, a.p[4] + 8 * @as(u64, query))[1];
                const end = (place | @as(u32, @truncate(a.p[5]))) + 1;
                var key = place + 1 - @min(place + 1, a.n[9]) + t;
                while (key < end) : (key += threads) {
                    var score: f32 = 0;
                    // Whole rows are asked for before they are needed.
                    const pieces = part / 32;
                    var lane: u32 = 0;
                    while (lane < size) : (lane += part) {
                        var k: [pieces]C = undefined;
                        inline for (UpTo(pieces).all) |j| if (lane + j * 32 < size) {
                            k[j] = C.fetch(a.p[1] + group, size, a.n[7], key, lane + j * 32);
                        };
                        inline for (UpTo(pieces).all) |j| if (lane + j * 32 < size) {
                            var some: f32 = 0;
                            inline for (UpTo(8).all) |l| {
                                const q = getEight(@Vector(4, f32), s, q_room + lane + j * 32 + l * 4);
                                inline for (UpTo(4).all) |o| some = @mulAdd(f32, q[o], k[j].number(l * 4 + o), some);
                            }
                            score += some * k[j].scale;
                        };
                    }
                    score = capped(score * a.f[0], a.f[1]);
                    if (score > most) {
                        const by = exp(most - score);
                        inline for (UpTo(part).all) |j| out[j] *= by;
                        sum *= by;
                        most = score;
                    }
                    const share = exp(score - most);
                    sum += share;
                    var v: [pieces]C = undefined;
                    inline for (UpTo(pieces).all) |j| if (first + j * 32 < size) {
                        v[j] = C.fetch(a.p[2] + group, size, a.n[7], key, first + j * 32);
                    };
                    inline for (UpTo(pieces).all) |j| if (first + j * 32 < size) {
                        const by = share * v[j].scale;
                        inline for (UpTo(32).all) |l| out[j * 32 + l] = @mulAdd(f32, by, v[j].number(l), out[j * 32 + l]);
                    };
                }
                const peak = mostOf32(most);
                if (t % 32 == 0) s[t / 32] = peak;
                wait();
                const by = exp(most - @max(@max(s[0], s[1]), @max(s[2], s[3])));
                wait();
                const row = t / 32 * (part + 8);
                inline for (UpTo(part).all) |j| {
                    const x = sumOf32(out[j] * by);
                    if (t % 32 == j % 32) s[row + j] = x;
                }
                sum = sumOf32(sum * by);
                if (t % 32 == 0) s[row + part] = sum;
                wait();
                if (first + t < a.n[6]) {
                    var x: [2]f32 = .{ 0, 0 };
                    inline for (UpTo(4).all) |w| {
                        x[0] += s[w * (part + 8) + t];
                        x[1] += s[w * (part + 8) + part];
                    }
                    store(a.n[8], a.p[3], @as(u64, query) * a.n[5] + head * a.n[6] + first + t, x[0] / x[1]);
                }
            }
        };
    }
    pub const look_f16 = Look(.f16);
    pub const look_q8 = Look(.q8);
    pub const look_q4 = Look(.q4);

    /// For many queries, on the tensor cores: a block makes 128 numbers of 64
    /// queries of one head and goes along the keys, 32 at a time. The
    /// shares are never written down. All are of one slot: n1 is the place of
    /// the first and n11 the slot; p5 as in `Look`.
    fn Attend(comptime kind: Kept) type {
        return struct {
            const queries = 64;
            const keys = 32;
            const part = 128;
            const pitch = (part + 8) / 2;
            const v_pitch = (keys + 8) / 2;
            const k_start = queries * pitch;
            const v_start = k_start + keys * pitch;
            pub const words = v_start + part * v_pitch;
            const Scores = [4][4]f32;

            pub fn blocks(a: Args) u32 {
                return a.n[3] * ((a.n[6] + part - 1) / part) * ((a.n[0] + queries - 1) / queries);
            }
            /// Rows of numbers from `lane` on, `count` of them, for the tensor
            /// cores: from `place` on in a group.
            inline fn lay(comptime as: Kept, comptime count: u32, t: u32, from: u64, places: u32, place: u32, rows: u32, size: u32, lane: u32, s: Shared, start: u32) void {
                var x: [count / 8]Eight = undefined;
                inline for (UpTo(count / 8).all) |i| {
                    const piece = t + i * threads;
                    const inside = piece / 16 < rows and lane + (piece % 16) * 8 < size;
                    const row = @min(piece / 16, rows - 1);
                    const got = Cell(as).halves(from, size, places, place + row, @min(lane + (piece % 16) * 8, size - 8));
                    x[i] = if (inside) got else @splat(0);
                }
                inline for (UpTo(count / 8).all) |i| {
                    const piece = t + i * threads;
                    putEight(s, start + piece / 16 * pitch + (piece % 16) * 4, x[i]);
                }
            }
            inline fn run(t: u32, group: u32, a: Args, s: Shared) void {
                const tiles = (a.n[0] + queries - 1) / queries;
                const parts = (a.n[6] + part - 1) / part;
                const query = (group % tiles) * queries;
                const first = ((group / tiles) % parts) * part;
                const head = group / tiles / parts;
                const size = a.n[2];
                const rows = @min(queries, a.n[0] - query);
                const kept = @as(u64, a.n[11] * a.n[10] + head / a.n[4]) * Cell(kind).whole(size, a.n[7]);
                const q_from = a.p[0] + 2 * (@as(u64, head) * a.n[0] + query) * size;
                const within: u32 = @truncate(a.p[5]);
                const seen = ((a.n[1] + query + rows - 1) | within) + 1;

                var out: [16][4]f32 = @splat(@splat(0));
                // For the two queries a thread knows of.
                var most: [2]f32 = .{ -3.0e38, -3.0e38 };
                var sum: [2]f32 = .{ 0, 0 };
                if (size <= part) lay(.f16, queries, t, q_from, 0, 0, rows, size, 0, s, 0);
                // The first that its first query sees.
                var key: u32 = a.n[1] + query + 1 - @min(a.n[1] + query + 1, a.n[9]);
                while (key < seen) : (key += keys) {
                    const now = @min(keys, seen - key);
                    var c: Scores = @splat(@splat(0));
                    var lane: u32 = 0;
                    while (lane < size) : (lane += part) {
                        if (size > part) lay(.f16, queries, t, q_from, 0, 0, rows, size, lane, s, 0);
                        lay(kind, keys, t, a.p[1] + kept, a.n[7], key, now, size, lane, s, k_start);
                        if (lane == 0) values(t, a.p[2] + kept, a.n[7], key, now, size, first, s);
                        wait();
                        inline for (UpTo(part / 16).all) |step| if (lane + step * 16 < size) {
                            var q: [4]u32 = undefined;
                            inline for (UpTo(4).all) |i| {
                                const h = Hold.a(t % 32, i);
                                q[i] = @bitCast(s[(t / 32 * 16 + h[0]) * pitch + step * 8 + h[1] / 2]);
                            }
                            inline for (UpTo(4).all) |n| {
                                var k: [2]u32 = undefined;
                                inline for (UpTo(2).all) |i| {
                                    const h = Hold.b(t % 32, i);
                                    k[i] = @bitCast(s[k_start + (n * 8 + h[1]) * pitch + step * 8 + h[0] / 2]);
                                }
                                tensor("f16", q, k, &c[n]);
                            }
                        };
                        if (lane + part < size) wait();
                    }
                    var m = most;
                    inline for (UpTo(4).all) |n| inline for (UpTo(4).all) |i| {
                        const h = Hold.c(t % 32, i);
                        const column = key + n * 8 + h[1];
                        const place = a.n[1] + query + t / 32 * 16 + h[0];
                        c[n][i] = if (column <= place | within and column < seen and place < column + a.n[9]) capped(c[n][i] * a.f[0], a.f[1]) else -3.0e38;
                        m[i >> 1] = @max(m[i >> 1], c[n][i]);
                    };
                    var by: [2]f32 = undefined;
                    inline for (UpTo(2).all) |q| {
                        m[q] = @max(m[q], other(m[q], 1));
                        m[q] = @max(m[q], other(m[q], 2));
                        by[q] = exp(most[q] - m[q]);
                        most[q] = m[q];
                        sum[q] *= by[q];
                    }
                    inline for (UpTo(16).all) |n| inline for (UpTo(4).all) |i| {
                        out[n][i] *= by[i >> 1];
                    };
                    // Scores to shares, as the first matrix of the second
                    // product: the numbers a thread holds of two results are those
                    // it needs of one input.
                    inline for (UpTo(2).all) |h2| {
                        var p: [4]u32 = undefined;
                        inline for (UpTo(4).all) |i| {
                            const q = i & 1;
                            const from = c[h2 * 2 + (i >> 1)];
                            const x = exp(from[q * 2] - most[q]);
                            const y = exp(from[q * 2 + 1] - most[q]);
                            sum[q] += x + y;
                            p[i] = toHalf(x) | (toHalf(y) << 16);
                        }
                        inline for (UpTo(16).all) |n| if (first + n * 8 < size) {
                            var v: [2]u32 = undefined;
                            inline for (UpTo(2).all) |i| {
                                const h = Hold.b(t % 32, i);
                                v[i] = @bitCast(s[v_start + (n * 8 + h[1]) * v_pitch + h2 * 8 + h[0] / 2]);
                            }
                            tensor("f16", p, v, &out[n]);
                        };
                    }
                    wait();
                }
                inline for (UpTo(2).all) |q| {
                    const all = sum[q] + other(sum[q], 1);
                    const by = 1 / (all + other(all, 2));
                    const row = query + t / 32 * 16 + (t % 32) / 4 + q * 8;
                    if (row < a.n[0]) inline for (UpTo(16).all) |n| inline for (UpTo(2).all) |i| {
                        const lane = first + n * 8 + (t % 4) * 2 + i;
                        if (lane < a.n[6]) store(a.n[8], a.p[3], @as(u64, row) * a.n[5] + head * a.n[6] + lane, out[n][q * 2 + i] * by);
                    };
                }
            }
            /// 32 places of 128 numbers, turned: [number][place].
            inline fn values(t: u32, from: u64, places: u32, place: u32, rows: u32, size: u32, first: u32, s: Shared) void {
                const Halves = if (card) [*]addrspace(.shared) u16 else [*]u16;
                const to: Halves = @ptrCast(s + v_start);
                inline for (UpTo(4).all) |i| {
                    const piece = t + i * threads;
                    const lane = first + (piece % 16) * 8;
                    const got = Cell(kind).halves(from, size, places, place + @min(piece / 16, rows - 1), @min(lane, size - 8));
                    const x: Eight = if (piece / 16 < rows and lane < size) got else @splat(0);
                    inline for (UpTo(8).all) |j| to[((piece % 16) * 8 + j) * v_pitch * 2 + piece / 16] = @truncate(x[j / 2] >> ((j % 2) * 16));
                }
            }
        };
    }
    pub const attend_f16 = Attend(.f16);
    pub const attend_q8 = Attend(.q8);
    pub const attend_q4 = Attend(.q4);

    /// The pools that suit a row best, in the order of their places; of equal
    /// ones the first. A block is a row; one that sees all its pools gets
    /// none. p: what `suit` gave, slot and place of each row (u32), out (u32:
    /// row, pool). n: rows, how many pools are wanted, places of a pool, pools
    /// of a row of scores, the first row (of the places and of out).
    pub const pick = struct {
        pub const words = 4 + 2 * threads;
        pub fn blocks(a: Args) u32 {
            return a.n[0];
        }
        /// Over all threads of the block; counts are exact in f32.
        inline fn sumOfAll(t: u32, x: f32, s: Shared) f32 {
            const y = sumOf32(x);
            if (t % 32 == 0) s[t / 32] = y;
            wait();
            const sum = s[0] + s[1] + s[2] + s[3];
            wait();
            return sum;
        }
        inline fn run(t: u32, group: u32, a: Args, s: Shared) void {
            const row = a.n[4] + group;
            const pools = (at(u32, a.p[1] + 8 * @as(u64, row))[1] + 1) / a.n[2];
            const wanted = a.n[1];
            if (pools <= wanted) return;
            // None is below zero: then the bits are in the order of the
            // numbers.
            const scores = at(u32, a.p[0] + 4 * @as(u64, group) * a.n[3]);
            const each = (pools + threads - 1) / threads;
            const from = @min(t * each, pools);
            const end = @min(from + each, pools);
            var least: u32 = 0;
            var bit: u32 = 1 << 30;
            while (bit > 0) : (bit >>= 1) {
                var n: u32 = 0;
                var i = from;
                while (i < end) : (i += 1) {
                    if (scores[i] >= (least | bit)) n += 1;
                }
                if (sumOfAll(t, real(n), s) >= real(wanted)) least |= bit;
            }
            var above: u32 = 0;
            var equal: u32 = 0;
            var i = from;
            while (i < end) : (i += 1) {
                if (scores[i] > least) above += 1;
                if (scores[i] == least) equal += 1;
            }
            s[4 + t] = real(above);
            s[4 + threads + t] = real(equal);
            wait();
            // Those of the threads before, and of all.
            var above_before: f32 = 0;
            var equal_before: f32 = 0;
            var above_all: f32 = 0;
            var k: u32 = 0;
            while (k < threads) : (k += 1) {
                if (k < t) {
                    above_before += s[4 + k];
                    equal_before += s[4 + threads + k];
                }
                above_all += s[4 + k];
            }
            var left = wanted - @as(u32, @intFromFloat(above_all));
            const taken = @min(left, @as(u32, @intFromFloat(equal_before)));
            left -= taken;
            var to = @as(u64, row) * wanted + @as(u32, @intFromFloat(above_before)) + taken;
            i = from;
            while (i < end) : (i += 1) {
                const same = scores[i] == least;
                if (scores[i] > least or (same and left > 0)) {
                    at(u32, a.p[2])[to] = i;
                    to += 1;
                    if (same) left -= 1;
                }
            }
        }
    };
    /// `Look` for queries that see only some pools of places: those that
    /// `pick` gave, and every place behind the last complete pool. A query
    /// with no more pools than are wanted sees all before it. p as for `Look`,
    /// but p5: what `pick` gave. n as well, but n1: places of a pool, n9: how
    /// many pools were wanted.
    fn Few(comptime kind: Kept) type {
        return struct {
            const part = 128;
            pub const words = 4 * (part + 8) + 512;
            pub fn blocks(a: Args) u32 {
                return a.n[0] * a.n[3] * ((a.n[6] + part - 1) / part);
            }
            inline fn run(t: u32, index: u32, a: Args, s: Shared) void {
                @setEvalBranchQuota(100_000);
                const parts = (a.n[6] + part - 1) / part;
                const first = (index % parts) * part;
                const head = (index / parts) % a.n[3];
                const query = index / parts / a.n[3];
                const size = a.n[2];
                const C = Cell(kind);
                const group = placeGroup(a.p[4], query, a.n[10], head / a.n[4]) * C.whole(size, a.n[7]);
                const q_room = 4 * (part + 8);
                var i = t;
                while (i < size) : (i += threads) s[q_room + i] = half(at(u16, a.p[0] + 2 * (@as(u64, head) * a.n[0] + query) * size)[i]);
                wait();
                var out: [part]f32 = @splat(0);
                var most: f32 = -3.0e38;
                var sum: f32 = 0;
                const end = at(u32, a.p[4] + 8 * @as(u64, query))[1] + 1;
                const chosen = end / a.n[1] > a.n[9];
                const inside = a.n[9] * a.n[1];
                const places = at(u32, a.p[5] + 4 * @as(u64, query) * a.n[9]);
                const count = if (chosen) inside + end % a.n[1] else end;
                var step = t;
                while (step < count) : (step += threads) {
                    const key = if (!chosen) step else if (step < inside) places[step / a.n[1]] * a.n[1] + (step % a.n[1]) else end - count + step;
                    var score: f32 = 0;
                    // Whole rows are asked for before they are needed.
                    const pieces = part / 32;
                    var lane: u32 = 0;
                    while (lane < size) : (lane += part) {
                        var k: [pieces]C = undefined;
                        inline for (UpTo(pieces).all) |j| if (lane + j * 32 < size) {
                            k[j] = C.fetch(a.p[1] + group, size, a.n[7], key, lane + j * 32);
                        };
                        inline for (UpTo(pieces).all) |j| if (lane + j * 32 < size) {
                            var some: f32 = 0;
                            inline for (UpTo(8).all) |l| {
                                const q = getEight(@Vector(4, f32), s, q_room + lane + j * 32 + l * 4);
                                inline for (UpTo(4).all) |o| some = @mulAdd(f32, q[o], k[j].number(l * 4 + o), some);
                            }
                            score += some * k[j].scale;
                        };
                    }
                    score = capped(score * a.f[0], a.f[1]);
                    if (score > most) {
                        const by = exp(most - score);
                        inline for (UpTo(part).all) |j| out[j] *= by;
                        sum *= by;
                        most = score;
                    }
                    const share = exp(score - most);
                    sum += share;
                    var v: [pieces]C = undefined;
                    inline for (UpTo(pieces).all) |j| if (first + j * 32 < size) {
                        v[j] = C.fetch(a.p[2] + group, size, a.n[7], key, first + j * 32);
                    };
                    inline for (UpTo(pieces).all) |j| if (first + j * 32 < size) {
                        const by = share * v[j].scale;
                        inline for (UpTo(32).all) |l| out[j * 32 + l] = @mulAdd(f32, by, v[j].number(l), out[j * 32 + l]);
                    };
                }
                const peak = mostOf32(most);
                if (t % 32 == 0) s[t / 32] = peak;
                wait();
                const by = exp(most - @max(@max(s[0], s[1]), @max(s[2], s[3])));
                wait();
                const row = t / 32 * (part + 8);
                inline for (UpTo(part).all) |j| {
                    const x = sumOf32(out[j] * by);
                    if (t % 32 == j % 32) s[row + j] = x;
                }
                sum = sumOf32(sum * by);
                if (t % 32 == 0) s[row + part] = sum;
                wait();
                if (first + t < a.n[6]) {
                    var x: [2]f32 = .{ 0, 0 };
                    inline for (UpTo(4).all) |w| {
                        x[0] += s[w * (part + 8) + t];
                        x[1] += s[w * (part + 8) + part];
                    }
                    store(a.n[8], a.p[3], @as(u64, query) * a.n[5] + head * a.n[6] + first + t, x[0] / x[1]);
                }
            }
        };
    }
    pub const few_f16 = Few(.f16);
    pub const few_q8 = Few(.q8);
    pub const few_q4 = Few(.q4);
};
pub const Team = enum { norm, pass, expert_f16, expert_bf16, expert_q4_0, expert_q8_0, expert_q4_k, expert_q5_k, expert_q6_k, vector_f16, vectors_f16, product_f16, vector_bf16, vectors_bf16, product_bf16, vector_q4_0, vectors_q4_0, product_q4_0, vector_q8_0, vectors_q8_0, product_q8_0, vector_q4_k, vectors_q4_k, product_q4_k, vector_q5_k, vectors_q5_k, product_q5_k, vector_q6_k, vectors_q6_k, product_q6_k, look_f16, look_q8, look_q4, attend_f16, attend_q8, attend_q4, rule, pick, few_f16, few_q8, few_q4 };

/// Of a team, for who plays it on the processor.
pub fn wordsOf(comptime which: Team) u32 {
    return @field(teams, @tagName(which)).words;
}
pub fn launchOf(comptime which: Team, a: Args) u32 {
    return @field(teams, @tagName(which)).blocks(a);
}
pub fn body(comptime which: Team, t: u32, group: u32, a: Args, s: Shared) void {
    @field(teams, @tagName(which)).run(t, group, a, s);
}

fn Entry(comptime name: []const u8, comptime team: bool) type {
    return struct {
        const words = if (team) @field(teams, name).words else 1;
        var shared: [words]f32 align(16) addrspace(.shared) = undefined;
        fn start(p0: u64, p1: u64, p2: u64, p3: u64, p4: u64, p5: u64, p6: u64, p7: u64, p8: u64, p9: u64, n0: u32, n1: u32, n2: u32, n3: u32, n4: u32, n5: u32, n6: u32, n7: u32, n8: u32, n9: u32, n10: u32, n11: u32, f0: f32, f1: f32, items: u32) callconv(.kernel) void {
            @setEvalBranchQuota(200_000);
            const a: Args = .{ .p = .{ p0, p1, p2, p3, p4, p5, p6, p7, p8, p9 }, .n = .{ n0, n1, n2, n3, n4, n5, n6, n7, n8, n9, n10, n11 }, .f = .{ f0, f1 } };
            const thread = asm ("mov.u32 %[r], %%tid.x;"
                : [r] "=r" (-> u32),
            );
            const group = asm ("mov.u32 %[r], %%ctaid.x;"
                : [r] "=r" (-> u32),
            );
            if (team) return @field(teams, name).run(thread, group, a, &shared);
            const i = group * block + thread;
            if (i < items) @call(.always_inline, @field(list, name), .{ i, a });
        }
    };
}
comptime {
    // card_look.sig, which takes parts from here, is a program of its own.
    if (card and @import("root") == @This()) {
        for (std.enums.values(Kernel)) |k| @export(&Entry(@tagName(k), false).start, .{ .name = "decoder_" ++ @tagName(k) });
        for (std.enums.values(Team)) |k| @export(&Entry(@tagName(k), true).start, .{ .name = "decoder_" ++ @tagName(k) });
    }
}
