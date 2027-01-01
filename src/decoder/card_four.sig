//! Products in 4-bit floating point: numbers of `e2m1` with a scale of 8 bits
//! for every 16 and one for all, in the weights and in the rows (NVFP4). Some
//! models are trained for this, and cards of NVIDIA's twelfth generation do
//! twice as many of these products as of whole numbers. A program of its own
//! beside card_serve.sig, loaded only on such cards.
//!
//! card_four.ptx is this file as PTX. After a change here, or in the parts
//! that it takes from card_serve.sig and card_kernels.sig, make it again:
//!
//!   sig build-obj card_four.sig -target nvptx64-cuda-none -mcpu sm_120a
//!     -O ReleaseFast -fno-emit-bin -femit-asm=card_four.ptx
const std = @import("std");
const builtin = @import("builtin");
const k = @import("card_kernels.sig");
const serve = @import("card_serve.sig");
const card = builtin.cpu.arch == .nvptx64;
const at = k.at;
const wait = k.wait;
const UpTo = k.UpTo;
const Args = k.Args;
const Shared = k.Shared;

/// Every 256 numbers in a file: 128 bytes with two numbers each, the lower
/// bits first, and the scales of every 16.
pub const file_piece = 128 + 16;
/// Rows of x lie as the weights do, 256 to a group: of every 128 numbers 64
/// bytes of each, then 8 scales of each; at the end the scale of each row. So
/// the threads of a block read whole lines of the memory.
pub const group = 256;
const x_piece = group * (64 + 8);
inline fn groupOf(x: u64, row: u32, in: u32) u64 {
    return x + @as(u64, row / group) * (group * line(in));
}
/// Where the 128 numbers of `row` from `from` on lie, and their scales.
pub inline fn numbersAt(x: u64, row: u32, in: u32, from: u32) u64 {
    return groupOf(x, row, in) + @as(u64, from / 128) * x_piece + (row % group) * 64;
}
pub inline fn scalesAt(x: u64, row: u32, in: u32, from: u32) u64 {
    return groupOf(x, row, in) + @as(u64, from / 128) * x_piece + group * 64 + (row % group) * 8;
}
pub inline fn scaleAt(x: u64, row: u32, in: u32) u64 {
    return groupOf(x, row, in) + @as(u64, in / 128) * x_piece + (row % group) * 4;
}
/// Bytes of a row of x. `in` is a multiple of 256. Room is needed for whole
/// groups.
pub inline fn line(in: u32) u32 {
    return in / 2 + in / 16 + 16;
}
pub const columns = 128;
/// A matrix lies as the blocks of a product read it: of every 128 of its rows
/// one such group after the other, 128 numbers at a time: 64 bytes of each row,
/// then 8 scales of each.
pub const half_piece = columns * (64 + 8);
pub fn wovenBytes(in: usize, out: usize) usize {
    return (out + columns - 1) / columns * (in / 128) * half_piece;
}
/// Where the eight numbers of word `w` of every 8 lie: a thread reads the two
/// words that it has of a line at once.
pub inline fn seat(w: anytype) @TypeOf(w) {
    return (w % 4) * 2 + w / 4;
}
/// Puts one group of rows of a file there; those that are missing are 0.
pub fn weave(from: []const []const u8, in: usize, to: []u8) void {
    @memset(to, 0);
    for (from, 0..) |its, row| for (0..in / 128) |i| {
        const piece = to[i * half_piece ..][0..half_piece];
        const numbers = its[i / 2 * file_piece + (i % 2) * 64 ..][0..64];
        for (0..16) |w| piece[row * 64 + (w / 8 * 8 + seat(w % 8)) * 4 ..][0..4].* = numbers[w * 4 ..][0..4].*;
        piece[columns * 64 + row * 8 ..][0..8].* = its[i / 2 * file_piece + 128 + (i % 2) * 8 ..][0..8].*;
    };
}
/// What a scale means, for tests.
pub fn scaleOf(code: u8) f32 {
    const part: f32 = @floatFromInt(code & 7);
    return if (code >> 3 == 0) part / 512 else std.math.ldexp(1 + part / 8, @as(i32, code >> 3) - 7);
}

/// The highest scale, 448, and it times the highest number.
const top_scale = 448.0;
const top = top_scale * 6;
/// The nearest `e4m3`, from 1/512 to 448; of two as near the even one.
inline fn toScale(x: f32) u32 {
    const small = @as(u32, @bitCast(x * 512 + 12582912.0)) & 255;
    const b: u32 = @bitCast(x);
    const large = ((b +% 0x7ffff +% ((b >> 20) & 1)) >> 20) -% (120 << 3);
    return if (x < 1.0 / 64.0) @max(1, small) else @min(0x7e, large);
}
inline fn fromScale(code: u32) f32 {
    const low = @as(f32, @floatFromInt(code)) * (1.0 / 512.0);
    return if (code < 8) low else @bitCast((code +% (120 << 3)) << 20);
}
/// Two numbers, the first in the lower bits; of two as near the even one.
inline fn twoNumbers(x: f32, y: f32) u32 {
    if (!card) return numberTo(x) | (numberTo(y) << 4);
    return asm ("{ .reg .b8 q; cvt.rn.satfinite.e2m1x2.f32 q, %[y], %[x]; cvt.u32.u8 %[r], q; }"
        : [r] "=r" (-> u32),
        : [x] "r" (x),
          [y] "r" (y),
    );
}
fn numberTo(x: f32) u32 {
    const all = [8]f32{ 0, 0.5, 1, 1.5, 2, 3, 4, 6 };
    const far = @abs(x);
    var best: u32 = 0;
    for (all, 0..) |y, i| {
        const now = @abs(far - y);
        const then = @abs(far - all[best]);
        if (now < then or (now == then and i % 2 == 0)) best = @intCast(i);
    }
    return best | (if (std.math.signbit(x)) @as(u32, 8) else 0);
}
/// A row of x as the kernels below make it, but one number after the other, as
/// tests want it: numbers, scales, the scale of the row.
pub fn rowOf(x: []const f32, to: []u8) void {
    var most: f32 = 1e-12;
    for (x) |y| most = @max(most, @abs(y));
    @memset(to, 0);
    for (0..x.len / 16) |b| {
        var high: f32 = 0;
        for (x[b * 16 ..][0..16]) |y| high = @max(high, @abs(y * (top / most)));
        const code = toScale(high / 6);
        to[x.len / 2 + b] = @intCast(code);
        for (0..8) |i| {
            const n = b * 16 + i * 2;
            const byte = twoNumbers(x[n] * (top / most) / fromScale(code), x[n + 1] * (top / most) / fromScale(code));
            to[n / 64 * 32 + seat((n / 8) % 8) * 4 + (n % 8) / 2] = @intCast(byte);
        }
    }
    to[x.len / 2 + x.len / 16 ..][0..4].* = @bitCast(most / top);
}

/// Threads of a block of the kernels between two products.
const staff = serve.foresight.crew;

/// What `Settle` of card_serve.sig ends with: the sums lie in `s`, `by` and the
/// factors at `gains` make the norm of them, which goes to `row` of `to`.
pub inline fn settled(t: u32, width: u32, by: f32, gains: u64, to: u64, row: u32, s: Shared) void {
    const marks = serve.teams.settle.widest;
    const Four = @Vector(4, f32);
    const pieces = width / 4;
    var most: f32 = 1e-12;
    var i = t;
    while (i < pieces) : (i += 4 * staff) {
        var gain: [4]Four = undefined;
        inline for (UpTo(4).all) |j| gain[j] = at(Four, gains)[@min(i + j * staff, pieces - 1)];
        inline for (UpTo(4).all) |j| if (i + j * staff < pieces) inline for (UpTo(4).all) |l| {
            const y = s[(i + j * staff) * 4 + l] * by * gain[j][l];
            s[(i + j * staff) * 4 + l] = y;
            most = @max(most, @abs(y));
        };
    }
    most = mostOfAll(t, s, marks, most);
    const up = top / most;
    i = t;
    while (i / 32 * 32 < pieces) : (i += staff) {
        var y: [4]f32 = undefined;
        var high: f32 = 0;
        inline for (UpTo(4).all) |l| {
            y[l] = s[i * 4 + l] * up;
            high = @max(high, @abs(y[l]));
        }
        high = @max(high, k.other(high, 1));
        high = @max(high, k.other(high, 2));
        const code = toScale(high * (1.0 / 6.0));
        const down = 1 / fromScale(code);
        const bits = twoNumbers(y[0] * down, y[1] * down) | (twoNumbers(y[2] * down, y[3] * down) << 8);
        at(u16, numbersAt(to, row, width, i * 4))[(i % 32) / 16 * 16 + seat((i / 2) % 8) * 2 + i % 2] = @truncate(bits);
        if (i % 4 == 0) at(u8, scalesAt(to, row, width, i * 4))[(i % 32) / 4] = @truncate(code);
    }
    if (t == 0) at(f32, scaleAt(to, row, width))[0] = most / top;
}
/// The highest over all threads; `marks`: a word of `s` for each warp.
inline fn mostOfAll(t: u32, s: Shared, marks: u32, x: f32) f32 {
    const mine = k.mostOf32(x);
    if (t % 32 == 0) s[marks + t / 32] = mine;
    wait();
    var most = s[marks];
    inline for (UpTo(staff / 32).all) |i| most = @max(most, s[marks + i]);
    wait();
    return most;
}

/// d = c + a . b: 16 lines with 8, 64 deep, with their scales. Of these the
/// pair of threads `step` of every four has those of a, and the thread `step`
/// that of b.
inline fn fours(comptime step: u32, a: [4]u32, b: [2]u32, a_scales: u32, b_scales: u32, c: *[4]f32) void {
    var r0: f32 = undefined;
    var r1: f32 = undefined;
    var r2: f32 = undefined;
    var r3: f32 = undefined;
    asm volatile (std.fmt.comptimePrint("mma.sync.aligned.m16n8k64.row.col.kind::mxf4nvf4.block_scale.scale_vec::4X.f32.e2m1.e2m1.f32.ue4m3 {{%[r0],%[r1],%[r2],%[r3]}}, {{%[a0],%[a1],%[a2],%[a3]}}, {{%[b0],%[b1]}}, {{%[c0],%[c1],%[c2],%[c3]}}, %[sa], {{0, {d}}}, %[sb], {{0, {d}}};", .{ step, step })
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
          [sa] "r" (a_scales),
          [sb] "r" (b_scales),
    );
    c.* = .{ r0, r1, r2, r3 };
}

pub const teams = struct {
    /// `settle` of card_serve.sig, but that its rows are as of `line`.
    pub const settle = serve.teams.Settle(true);
    /// Makes rows of x (bf16) 4 bits, a block for each row. p and n as for
    /// `level` of card_serve.sig.
    pub const level = Level(false);
    /// And of what a gate lets through, as `gate` there; n4: 1 when both are
    /// bf16.
    pub const gate = Level(true);
    fn Level(comptime gated: bool) type {
        return struct {
            pub const widest = 20480;
            const From = if (gated) serve.teams.gate else serve.teams.level;
            pub const crew = staff;
            pub const words = widest / 2 + staff / 32;
            /// Sixteens that a thread asks for before it needs the first.
            const ahead = 4;
            pub fn blocks(a: Args) u32 {
                return a.n[2] + serve.foresight.blocksOf(a);
            }
            inline fn run(t: u32, row: u32, a: Args, s: Shared) void {
                if (row >= a.n[2]) return serve.foresight.run(t, row - a.n[2], a);
                const in = a.n[0];
                var y: [16]f32 = undefined;
                var most: f32 = 1e-12;
                var i = t * 16;
                if (gated and a.n[4] != 0) {
                    while (i < in) : (i += ahead * staff * 16) {
                        const Words = @Vector(4, u32);
                        var g: [ahead][2]Words = undefined;
                        var u: [ahead][2]Words = undefined;
                        inline for (UpTo(ahead).all) |j| inline for (UpTo(2).all) |h| {
                            const start = 2 * (@as(u64, row) * a.n[1] + @min(i + j * staff * 16, in - 16)) + h * 16;
                            g[j][h] = at(Words, a.p[0] + start)[0];
                            u[j][h] = at(Words, a.p[2] + start)[0];
                        };
                        inline for (UpTo(ahead).all) |j| if (i + j * staff * 16 < in) inline for (UpTo(2).all) |h| inline for (UpTo(2).all) |q| {
                            var two: [2]u32 = undefined;
                            inline for (UpTo(2).all) |l| {
                                const from = g[j][h][q * 2 + l];
                                const by = u[j][h][q * 2 + l];
                                const low = k.bent(a.n[3], k.brain(from & 0xffff)) * k.brain(by & 0xffff);
                                const high = k.bent(a.n[3], @bitCast(from & 0xffff0000)) * @as(f32, @bitCast(by & 0xffff0000));
                                most = @max(most, @max(@abs(low), @abs(high)));
                                two[l] = k.twoBrains(low, high);
                            }
                            k.putEight(s, (i + j * staff * 16) / 2 + h * 4 + q * 2, two);
                        };
                    }
                } else while (i < in) : (i += staff * 16) {
                    if (gated) {
                        From.bend(a, row, i, &y);
                    } else From.open(a.p[0] + 2 * (@as(u64, row) * a.n[1] + i), &y);
                    inline for (UpTo(16).all) |j| most = @max(most, @abs(y[j]));
                    inline for (UpTo(4).all) |j| k.putEight(s, i / 2 + j * 2, [2]u32{ k.twoBrains(y[j * 4], y[j * 4 + 1]), k.twoBrains(y[j * 4 + 2], y[j * 4 + 3]) });
                }
                most = mostOfAll(t, s, widest / 2, most);
                const up = top / most;
                i = t * 16;
                while (i < in) : (i += staff * 16) {
                    var high: f32 = 0;
                    inline for (UpTo(4).all) |j| {
                        const two = k.getEight([2]u32, s, i / 2 + j * 2);
                        inline for (UpTo(2).all) |l| {
                            y[j * 4 + l * 2] = k.brain(two[l] & 0xffff) * up;
                            y[j * 4 + l * 2 + 1] = @as(f32, @bitCast(two[l] & 0xffff0000)) * up;
                        }
                    }
                    inline for (UpTo(16).all) |j| high = @max(high, @abs(y[j]));
                    const code = toScale(high * (1.0 / 6.0));
                    const down = 1 / fromScale(code);
                    inline for (UpTo(2).all) |w| {
                        var word: u32 = 0;
                        inline for (UpTo(4).all) |j| word |= twoNumbers(y[w * 8 + j * 2] * down, y[w * 8 + j * 2 + 1] * down) << (j * 8);
                        at(u32, numbersAt(a.p[1], row, in, i))[(i % 128) / 64 * 8 + seat((i / 8 + w) % 8)] = word;
                    }
                    at(u8, scalesAt(a.p[1], row, in, i))[(i % 128) / 16] = @truncate(code);
                }
                if (t == 0) at(f32, scaleAt(a.p[1], row, in))[0] = most / top;
            }
        };
    }

    /// Up to two matrices. p: x as of `line`, then of each the weights as
    /// `weave` leaves them, and out (f32). n: inner size, rows, outer sizes,
    /// the first row of x, `k.Store` of out, lengths of the lines of out, n10: the scale of the first
    /// matrix, n11: the numbers of a span, a multiple of 256. f: the scale of the
    /// second; f1: as for `Even` of card_serve.sig.
    fn Four(comptime side: u32) type {
        return struct {
            pub const crew = 256;
            const depth = 128;
            /// 64 bytes and 8 scales; lines beside each other want other banks.
            const pitch = if (side == 256) 20 else 24;
            const scales = depth / 8;
            const stage = (side + columns) * pitch;
            /// As of `Even` of card_serve.sig.
            pub const stages = if (side <= 32) 4 else 2;
            pub const words = stages * stage;
            const Pair = @Vector(2, u32);
            const Mine = struct { w: u64, out: u64, count: u32, out_line: u32, row: u32, column: u32, scale: f32 };
            inline fn spansOf(a: Args) u32 {
                return (a.n[0] + a.n[11] - 1) / a.n[11];
            }
            inline fn placesOf(a: Args, m: u32) u32 {
                return (a.n[2 + m] + columns - 1) / columns * ((a.n[1] + side - 1) / side);
            }
            pub fn blocks(a: Args) u32 {
                return (placesOf(a, 0) + placesOf(a, 1)) * spansOf(a);
            }
            const pieces = @max(1, side * 4 / crew);
            const loads = columns * 4 / crew;
            inline fn bring(t: u32, m: *const Mine, a: Args, s: Shared, from: u32) void {
                inline for (UpTo(pieces).all) |i| {
                    const piece = t + i * crew;
                    if (piece < side * 4 and m.row + piece / 4 < a.n[1]) serve.copy(16, s + piece / 4 * pitch + (piece % 4) * 4, numbersAt(a.p[0], a.n[4] + m.row + piece / 4, a.n[0], from) + (piece % 4) * 16);
                }
                const block = m.w + (@as(u64, m.column / columns) * (a.n[0] / 128) + from / 128) * half_piece;
                inline for (UpTo(loads).all) |i| {
                    const piece = t + i * crew;
                    serve.copy(16, s + (side + piece / 4) * pitch + (piece % 4) * 4, block + piece * 16);
                }
                if (t < columns) serve.copy(8, s + (side + t) * pitch + scales, block + columns * 64 + t * 8);
                if (t < side and m.row + t < a.n[1]) serve.copy(8, s + t * pitch + scales, scalesAt(a.p[0], a.n[4] + m.row + t, a.n[0], from));
                asm volatile ("cp.async.commit_group;" ::: .{ .memory = true });
            }
            const downs = if (side < 128) side / 16 else side / 32;
            const acrosses = if (side >= 128) 4 else 2;

            inline fn run(t: u32, block: u32, a: Args, both: Shared) void {
                const spans = spansOf(a);
                const place = block / spans;
                const firsts = placesOf(a, 0);
                const which: u32 = if (place < firsts) 0 else 1;
                const inside = place - which * firsts;
                const down = (a.n[1] + side - 1) / side;
                const m: Mine = .{
                    .w = @as([10]u64, a.p)[1 + 2 * which],
                    .out = @as([10]u64, a.p)[2 + 2 * which],
                    .count = @as([12]u32, a.n)[2 + which],
                    .out_line = @as([12]u32, a.n)[6 + which],
                    .row = (inside % down) * side,
                    .column = inside / down * columns,
                    .scale = if (which == 0) @bitCast(a.n[10]) else a.f[0],
                };
                const first = (block % spans) * a.n[11];
                const end = @min(a.n[0], first + a.n[11]);
                const lane = t % 32;
                // The part of this warp.
                const right = if (side >= 128) ((t / 32) % 4) * 32 else t / 32 * 16;
                const below = if (side >= 128) t / 128 * (side / 2) else 0;
                var c: [downs][acrosses][4]f32 = @splat(@splat(@splat(0)));
                inline for (UpTo(stages - 1).all) |i| if (first + i * depth < end) bring(t, &m, a, both + i * stage, first + i * depth);
                var from: u32 = first;
                var turn: u32 = 0;
                while (from < end) : (from += depth) {
                    const s = both + turn * stage;
                    const last = (stages - 1) * depth;
                    if (from + last < end) bring(t, &m, a, both + ((turn + stages - 1) % stages) * stage, from + last);
                    turn = (turn + 1) % stages;
                    serve.arrivedBut(stages - 1, (end - from - 1) / depth);
                    wait();
                    var w: [acrosses][2]Pair = undefined;
                    var w_scales: [acrosses]u32 = undefined;
                    inline for (UpTo(acrosses).all) |n| {
                        const row = (side + right + n * 8 + lane / 4) * pitch;
                        inline for (UpTo(2).all) |g| w[n][g] = k.getEight(Pair, s, row + g * 8 + (lane % 4) * 2);
                        w_scales[n] = @bitCast(s[row + scales + lane % 2]);
                    }
                    inline for (UpTo(downs).all) |y| {
                        const row = (below + y * 16 + lane / 4) * pitch;
                        const x_scales: u32 = @bitCast(s[row + (lane % 2) * 8 * pitch + scales + (lane % 4) / 2]);
                        inline for (UpTo(2).all) |g| {
                            const upper = k.getEight(Pair, s, row + g * 8 + (lane % 4) * 2);
                            const lower = k.getEight(Pair, s, row + 8 * pitch + g * 8 + (lane % 4) * 2);
                            inline for (UpTo(acrosses).all) |n| fours(g, .{ upper[0], lower[0], upper[1], lower[1] }, .{ w[n][g][0], w[n][g][1] }, x_scales, w_scales[n], &c[y][n]);
                        }
                    }
                    wait();
                }
                if (!serve.addSpans(downs, acrosses, crew, t, block, spans, a, both, &c)) return;
                inline for (UpTo(downs).all) |y| inline for (UpTo(2).all) |half| {
                    const to = m.row + below + y * 16 + half * 8 + lane / 4;
                    if (to < a.n[1]) {
                        const scale = m.scale * at(f32, scaleAt(a.p[0], a.n[4] + to, a.n[0]))[0];
                        inline for (UpTo(acrosses).all) |n| inline for (UpTo(2).all) |i| {
                            const x = m.column + right + n * 8 + (lane % 4) * 2 + i;
                            if (x < m.count) k.store(a.n[5], m.out, @as(u64, to) * m.out_line + x, c[y][n][half * 2 + i] * scale);
                        };
                    }
                };
            }
        };
    }
    pub const four16 = Four(16);
    pub const four32 = Four(32);
    pub const four64 = Four(64);
    pub const four128 = Four(128);
    pub const four256 = Four(256);
};
pub const Team = enum { settle, level, gate, four16, four32, four64, four128, four256 };
/// Threads of a block of `which`.
pub fn crewOf(comptime which: Team) u32 {
    const T = @field(teams, @tagName(which));
    return if (@hasDecl(T, "crew")) T.crew else k.threads;
}

fn Entry(comptime name: []const u8) type {
    return struct {
        var shared: [@field(teams, name).words]f32 align(16) addrspace(.shared) = undefined;
        fn start(p0: u64, p1: u64, p2: u64, p3: u64, p4: u64, p5: u64, p6: u64, p7: u64, p8: u64, p9: u64, n0: u32, n1: u32, n2: u32, n3: u32, n4: u32, n5: u32, n6: u32, n7: u32, n8: u32, n9: u32, n10: u32, n11: u32, f0: f32, f1: f32, items: u32) callconv(.kernel) void {
            @setEvalBranchQuota(400_000);
            _ = items;
            const a: Args = .{ .p = .{ p0, p1, p2, p3, p4, p5, p6, p7, p8, p9 }, .n = .{ n0, n1, n2, n3, n4, n5, n6, n7, n8, n9, n10, n11 }, .f = .{ f0, f1 } };
            const thread = asm ("mov.u32 %[r], %%tid.x;"
                : [r] "=r" (-> u32),
            );
            const block = asm ("mov.u32 %[r], %%ctaid.x;"
                : [r] "=r" (-> u32),
            );
            @field(teams, name).run(thread, block, a, &shared);
        }
    };
}
comptime {
    if (card) for (std.enums.values(Team)) |x| @export(&Entry(@tagName(x)).start, .{ .name = "decoder_" ++ @tagName(x) });
}

test "numbers of 4 bits and their scales go to the nearest" {
    const t = std.testing;
    // Every scale is its own, and what lies between two goes to the nearer.
    for (1..0x7f) |code| {
        const x = scaleOf(@intCast(code));
        try t.expectEqual(x, fromScale(@intCast(code)));
        try t.expectEqual(code, toScale(x));
        if (code == 0x7e) break;
        const next = scaleOf(@intCast(code + 1));
        try t.expectEqual(code, toScale(x + 0.49 * (next - x)));
        try t.expectEqual(code + 1, toScale(x + 0.51 * (next - x)));
        try t.expectEqual(code + code % 2, toScale((x + next) / 2));
    }
    try t.expectEqual(1, toScale(0));
    try t.expectEqual(0x7e, toScale(1e9));
    try t.expectEqual(0, numberTo(0.25));
    try t.expectEqual(2, numberTo(0.75));
    try t.expectEqual(6, numberTo(5));
    try t.expectEqual(15, numberTo(-100));
    // What stands in a file comes out of its tile.
    var from: [2][2 * file_piece]u8 = undefined;
    for (&from, 0..) |*row, i| for (row, 0..) |*b, n| {
        b.* = @truncate(n *% 37 +% i *% 91);
    };
    var to: [4 * half_piece]u8 = undefined;
    weave(&.{ &from[0], &from[1] }, 512, &to);
    for (0..2) |row| for (0..512) |i| {
        const half = to[i / 128 * half_piece ..][0..half_piece];
        const word = (i % 128) / 8;
        const got = (half[row * 64 + (word / 8 * 8 + seat(word % 8)) * 4 + (i % 8) / 2] >> @intCast((i % 2) * 4)) & 15;
        const b = from[row][i / 256 * file_piece ..][0..file_piece];
        try t.expectEqual((b[(i % 256) / 2] >> @intCast((i % 2) * 4)) & 15, got);
        try t.expectEqual(b[128 + (i % 256) / 16], half[columns * 64 + row * 8 + (i % 128) / 16]);
    };
}
