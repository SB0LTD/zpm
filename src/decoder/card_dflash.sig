//! What the graphics card runs for a DFlash-2 drafter (dflash.sig) beside
//! card_kernels.sig: a program of its own, loaded only when there is one.
//!
//! card_dflash.ptx is this file as PTX. After a change here, or in the parts
//! that it takes from card_kernels.sig, make it again:
//!
//!   sig build-obj card_dflash.sig -target nvptx64-cuda-none -mcpu sm_80
//!     -O ReleaseFast -fno-emit-bin -femit-asm=card_dflash.ptx
const std = @import("std");
const builtin = @import("builtin");
const k = @import("card_kernels.sig");
const card = builtin.cpu.arch == .nvptx64;
const at = k.at;
const wait = k.wait;
const UpTo = k.UpTo;
const Args = k.Args;
const Eight = k.Eight;
const Hold = k.Hold;
const Shared = k.Shared;
const threads = k.threads;

/// Words that `teams.best` finds of each row.
pub const tops = 16;
/// In the place of a word that is not there.
pub const no_word = 0xffffffff;
/// Tokens of a block, and numbers of a head, that `teams.heed` can do.
pub const most_block = 16;
pub const most_head = 128;

const lowest = -3.0e38;

pub const list = struct {
    /// Puts a part of a row where the parts of others stand beside it.
    /// p: from (f32), to (bf16). n: length of a part, of a line of `to`,
    /// where the part begins in a line. An item is a number.
    pub fn beside(i: u32, a: Args) void {
        const row = i / a.n[0];
        k.store(@backingInt(k.Store.bf16), a.p[1], @as(u64, row) * a.n[1] + a.n[2] + i % a.n[0], at(f32, a.p[0])[i]);
    }
    /// out = add + the sum over the taps of z[row - tap] * (base[tap] +
    /// change[row][tap][group]), number by number; before a block there is
    /// nothing. p: z, the changes (f32), base (f32: side, tap, number), 0 or
    /// what is added (f32), out. n: length of a row, tokens of a block, side,
    /// taps, numbers of a group, length of a line of the changes, how z is
    /// stored and how `out` is. An item is a number.
    pub fn convolve(i: u32, a: Args) void {
        const row = i / a.n[0];
        const column = i % a.n[0];
        const groups = a.n[0] / a.n[4];
        const changes = at(f32, a.p[1] + 4 * (@as(u64, row) * a.n[5] + a.n[2] * a.n[3] * groups + column / a.n[4]));
        const base = at(f32, a.p[2] + 4 * (@as(u64, a.n[2]) * a.n[3] * a.n[0] + column));
        var sum: f32 = if (a.p[3] != 0) at(f32, a.p[3])[i] else 0;
        var tap: u32 = 0;
        while (tap < a.n[3] and tap <= row % a.n[1]) : (tap += 1) {
            const from = i - tap * a.n[0];
            const z = if (a.n[6] == @backingInt(k.Store.f32)) at(f32, a.p[0])[from] else k.brain(at(u16, a.p[0])[from]);
            sum = @mulAdd(f32, base[tap * a.n[0]] + changes[tap * groups], z, sum);
        }
        k.store(a.n[7], a.p[4], i, sum);
    }
};
pub const Kernel = std.meta.DeclEnum(list);

pub const teams = struct {
    /// Attention of whole blocks of tokens, on the tensor cores. All tokens of
    /// a block see each other, and of what is before them as far as a window
    /// goes back. As `Attend` of card_kernels.sig, but each block may be of
    /// another conversation and begin at any place, and the four warps take
    /// the questions of four heads that share their keys.
    /// p: questions (f16: head, row, number), keys, values (f16: slot, group,
    /// place, number), out (row, head, number), slot and place of each row,
    /// the first place that each block may see.
    /// n: blocks, tokens of one, length of a row of the first three (a
    /// multiple of 32), heads, heads that share a group, length of a line of
    /// out, numbers of a head, places of a group (a ring), how `out` is
    /// stored, the window, groups that a slot has. f0: factor of the scores.
    pub const heed = struct {
        const packed_heads = 4;
        const keys = 32;
        const part = most_head;
        const pitch = (part + 8) / 2;
        const v_pitch = (keys + 8) / 2;
        const k_start = packed_heads * most_block * pitch;
        const v_start = k_start + keys * pitch;
        pub const words = v_start + part * v_pitch;
        const F16 = k.teams.Cell(.f16);

        pub fn blocks(a: Args) u32 {
            return a.n[0] * (a.n[3] / a.n[4]) * packs(a);
        }
        inline fn packs(a: Args) u32 {
            return (a.n[4] + packed_heads - 1) / packed_heads;
        }
        inline fn run(t: u32, index: u32, a: Args, s: Shared) void {
            const group = (index / packs(a)) % (a.n[3] / a.n[4]);
            const block = index / packs(a) / (a.n[3] / a.n[4]);
            const inside = (index % packs(a)) * packed_heads;
            const head = group * a.n[4] + inside;
            const heads = @min(packed_heads, a.n[4] - inside);
            const size = a.n[2];
            const long = a.n[1];
            const first_row = block * long;
            const place = at(u32, a.p[4] + 8 * @as(u64, first_row))[1];
            const ring = k.placeGroup(a.p[4], first_row, a.n[10], group) * F16.whole(size, a.n[7]);
            const end = place + long;

            var out: [16][4]f32 = @splat(@splat(0));
            // For the two questions a thread knows of.
            var most: [2]f32 = .{ lowest, lowest };
            var sum: [2]f32 = .{ 0, 0 };
            // The questions, 16 rows for each warp.
            inline for (UpTo(packed_heads * most_block * 16 / threads).all) |i| {
                const piece = t + i * threads;
                const row = piece / 16;
                const lane = (piece % 16) * 8;
                const there = row / most_block < heads and row % most_block < long and lane < size;
                const from = a.p[0] + 2 * (@as(u64, head + @min(row / most_block, heads - 1)) * a.n[0] * long + first_row + @min(row % most_block, long - 1)) * size;
                const got = F16.halves(from, size, 0, 0, @min(lane, size - 8));
                k.putEight(s, row * pitch + (piece % 16) * 4, if (there) got else @as(Eight, @splat(0)));
            }
            var key = @max(at(u32, a.p[5])[block], place + 1 - @min(place + 1, a.n[9]));
            while (key < end) : (key += keys) {
                const now = @min(keys, end - key);
                const spot = key % a.n[7];
                inline for (UpTo(keys * 16 / threads).all) |i| {
                    const piece = t + i * threads;
                    const lane = (piece % 16) * 8;
                    const there = piece / 16 < now and lane < size;
                    const its = k.wrapped(spot + @min(piece / 16, now - 1), a.n[7]);
                    const got = F16.halves(a.p[1] + ring, size, a.n[7], its, @min(lane, size - 8));
                    k.putEight(s, k_start + piece / 16 * pitch + (piece % 16) * 4, if (there) got else @as(Eight, @splat(0)));
                    // The values stand turned: [number][place].
                    const value = F16.halves(a.p[2] + ring, size, a.n[7], its, @min(lane, size - 8));
                    const kept: Eight = if (there) value else @splat(0);
                    const Halves = if (card) [*]addrspace(.shared) u16 else [*]u16;
                    const to: Halves = @ptrCast(s + v_start);
                    inline for (UpTo(8).all) |j| to[((piece % 16) * 8 + j) * v_pitch * 2 + piece / 16] = @truncate(kept[j / 2] >> ((j % 2) * 16));
                }
                wait();
                var c: [4][4]f32 = @splat(@splat(0));
                inline for (UpTo(part / 16).all) |step| if (step * 16 < size) {
                    var q: [4]u32 = undefined;
                    inline for (UpTo(4).all) |i| {
                        const h = Hold.a(t % 32, i);
                        q[i] = @bitCast(s[(t / 32 * most_block + h[0]) * pitch + step * 8 + h[1] / 2]);
                    }
                    inline for (UpTo(4).all) |n| {
                        var b: [2]u32 = undefined;
                        inline for (UpTo(2).all) |i| {
                            const h = Hold.b(t % 32, i);
                            b[i] = @bitCast(s[k_start + (n * 8 + h[1]) * pitch + step * 8 + h[0] / 2]);
                        }
                        k.tensor("f16", q, b, &c[n]);
                    }
                };
                var m = most;
                inline for (UpTo(4).all) |n| inline for (UpTo(4).all) |i| {
                    const h = Hold.c(t % 32, i);
                    const column = key + n * 8 + h[1];
                    c[n][i] = if (column < end and place + h[0] < column + a.n[9]) c[n][i] * a.f[0] else lowest;
                    m[i >> 1] = @max(m[i >> 1], c[n][i]);
                };
                var by: [2]f32 = undefined;
                inline for (UpTo(2).all) |q| {
                    m[q] = @max(m[q], k.other(m[q], 1));
                    m[q] = @max(m[q], k.other(m[q], 2));
                    by[q] = k.exp(most[q] - m[q]);
                    most[q] = m[q];
                    sum[q] *= by[q];
                }
                inline for (UpTo(16).all) |n| inline for (UpTo(4).all) |i| {
                    out[n][i] *= by[i >> 1];
                };
                // Scores to shares, as the first matrix of the second product:
                // the numbers a thread holds of two results are those it needs
                // of one input.
                inline for (UpTo(2).all) |h2| {
                    var p: [4]u32 = undefined;
                    inline for (UpTo(4).all) |i| {
                        const q = i & 1;
                        const from = c[h2 * 2 + (i >> 1)];
                        const x = k.exp(from[q * 2] - most[q]);
                        const y = k.exp(from[q * 2 + 1] - most[q]);
                        sum[q] += x + y;
                        p[i] = k.toHalf(x) | (k.toHalf(y) << 16);
                    }
                    inline for (UpTo(16).all) |n| if (n * 8 < size) {
                        var v: [2]u32 = undefined;
                        inline for (UpTo(2).all) |i| {
                            const h = Hold.b(t % 32, i);
                            v[i] = @bitCast(s[v_start + (n * 8 + h[1]) * v_pitch + h2 * 8 + h[0] / 2]);
                        }
                        k.tensor("f16", p, v, &out[n]);
                    };
                }
                wait();
            }
            inline for (UpTo(2).all) |q| {
                const all = sum[q] + k.other(sum[q], 1);
                const by = 1 / (all + k.other(all, 2));
                const row = (t % 32) / 4 + q * 8;
                if (row < long and t / 32 < heads) inline for (UpTo(16).all) |n| inline for (UpTo(2).all) |i| {
                    const lane = n * 8 + (t % 4) * 2 + i;
                    if (lane < a.n[6]) k.store(a.n[8], a.p[3], @as(u64, first_row + row) * a.n[5] + (head + t / 32) * a.n[6] + lane, out[n][q * 2 + i] * by);
                };
            }
        }
    };

    /// The `tops` largest numbers of each row and where they stand, the
    /// largest first and of equal ones the first. A block makes a row.
    /// p: rows (f32), where they go (u32: row, rank), and what they are (f32).
    /// n: numbers of a row, a multiple of 4; rows.
    pub const best = struct {
        pub const crew = 512;
        /// First the largest number each thread has seen. The 16th of those
        /// is a bound that at least 16 numbers reach. Then each thread's own
        /// list of those that do, and how many they are.
        const mosts = 0;
        const bound = mosts + crew;
        const counts = bound + 4;
        const values = counts + crew;
        const places = values + crew * tops;
        pub const words = places + crew * tops;
        const Four = @Vector(4, f32);
        const ahead = 4;

        pub fn blocks(a: Args) u32 {
            return a.n[1];
        }
        inline fn some(from: u64, pieces: u32, i: u32) [ahead]Four {
            var x: [ahead]Four = undefined;
            inline for (UpTo(ahead).all) |j| x[j] = at(Four, from)[@min(i + j * crew, pieces - 1)];
            return x;
        }
        inline fn before(x: f32, place: u32, y: f32, other_place: u32) bool {
            return x > y or (x == y and place < other_place);
        }
        inline fn run(t: u32, row: u32, a: Args, s: Shared) void {
            const from = a.p[0] + 4 * @as(u64, row) * a.n[0];
            const pieces = a.n[0] / 4;
            var most: f32 = lowest;
            var i = t;
            while (i < pieces) : (i += ahead * crew) {
                const x = some(from, pieces, i);
                inline for (UpTo(ahead).all) |j| if (i + j * crew < pieces) {
                    inline for (UpTo(4).all) |l| {
                        if (x[j][l] > most) most = x[j][l];
                    }
                };
            }
            s[mosts + t] = most;
            if (t < tops) {
                at(u32, a.p[1])[row * tops + t] = no_word;
                at(f32, a.p[2])[row * tops + t] = lowest;
            }
            wait();
            var ahead_of_it: u32 = 0;
            i = 0;
            while (i < crew) : (i += 1) ahead_of_it += @intFromBool(before(s[mosts + i], i, most, t));
            if (ahead_of_it == tops - 1) s[bound] = most;
            wait();
            const least = s[bound];
            var count: u32 = 0;
            i = t;
            while (i < pieces) : (i += ahead * crew) {
                const x = some(from, pieces, i);
                inline for (UpTo(ahead).all) |j| if (i + j * crew < pieces) {
                    inline for (UpTo(4).all) |l| if (x[j][l] >= least and x[j][l] > lowest) {
                        // Into the thread's list, whose last falls out.
                        const place = (i + j * crew) * 4 + l;
                        var to = count;
                        while (to > 0 and x[j][l] > s[values + (to - 1) * crew + t]) : (to -= 1) {
                            if (to == tops) continue;
                            s[values + to * crew + t] = s[values + (to - 1) * crew + t];
                            s[places + to * crew + t] = s[places + (to - 1) * crew + t];
                        }
                        if (to < tops) {
                            s[values + to * crew + t] = x[j][l];
                            s[places + to * crew + t] = @bitCast(place);
                        }
                        if (count < tops) count += 1;
                    };
                };
            }
            s[counts + t] = @bitCast(count);
            wait();
            var mine: u32 = 0;
            while (mine < count) : (mine += 1) {
                const x = s[values + mine * crew + t];
                const place: u32 = @bitCast(s[places + mine * crew + t]);
                var rank: u32 = 0;
                i = 0;
                while (i < crew and rank < tops) : (i += 1) {
                    const its: u32 = @bitCast(s[counts + i]);
                    var one: u32 = 0;
                    while (one < its and before(s[values + one * crew + i], @bitCast(s[places + one * crew + i]), x, place)) one += 1;
                    rank += one;
                }
                // Those after it in the list come later still.
                if (rank >= tops) break;
                at(u32, a.p[1])[row * tops + rank] = place;
                at(f32, a.p[2])[row * tops + rank] = x;
            }
        }
    };
};
pub const Team = enum { heed, best };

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
            const i = group * k.block + thread;
            if (i < items) @call(.always_inline, @field(list, name), .{ i, a });
        }
    };
}
comptime {
    if (card) {
        for (std.enums.values(Kernel)) |x| @export(&Entry(@tagName(x), false).start, .{ .name = "decoder_" ++ @tagName(x) });
        for (std.enums.values(Team)) |x| @export(&Entry(@tagName(x), true).start, .{ .name = "decoder_" ++ @tagName(x) });
    }
}

test "the rooms of the drafter's kernels fit a block" {
    // Every card has 48 KB for the threads of a block.
    inline for (comptime std.enums.values(Team)) |x| try std.testing.expect(4 * @field(teams, @tagName(x)).words <= if (@hasDecl(@field(teams, @tagName(x)), "crew")) 72 << 10 else 48 << 10);
}
test "each token takes from those before it in its block, and nothing from another" {
    const t = std.testing;
    // Two blocks of two tokens, four numbers in groups of two, two taps.
    const z = [_]f32{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    var changes: [4 * 8]f32 = undefined;
    for (&changes, 0..) |*x, i| x.* = @floatFromInt(i % 8);
    // Side, tap, number.
    var base: [16]f32 = undefined;
    for (&base, 0..) |*x, i| x.* = @as(f32, @floatFromInt(i)) * 0.5;
    const add: [16]f32 = @splat(100);
    var out: [16]f32 = undefined;
    var a: Args = .{};
    a.p[0..5].* = .{ @intFromPtr(&z), @intFromPtr(&changes), @intFromPtr(&base), @intFromPtr(&add), @intFromPtr(&out) };
    a.n[0..8].* = .{ 4, 2, 1, 2, 2, 8, 0, 0 };
    for (0..16) |i| list.convolve(@intCast(i), a);
    for (out, 0..) |got, i| {
        const row = i / 4;
        const column = i % 4;
        var want: f32 = 100;
        for (0..2) |tap| if (row % 2 >= tap) {
            want += (base[(2 + tap) * 4 + column] + changes[row * 8 + (2 + tap) * 2 + column / 2]) * z[(row - tap) * 4 + column];
        };
        try t.expectApproxEqAbs(want, got, 1e-4);
    }
    // The same from bf16, which holds these numbers whole.
    var small: [16]u16 = undefined;
    a.p[1] = @intFromPtr(&small);
    a.p[0] = @intFromPtr(&z);
    a.n[0..3].* = .{ 16, 16, 0 };
    for (0..16) |i| list.beside(@intCast(i), a);
    var again: [16]f32 = undefined;
    a.p[0..5].* = .{ @intFromPtr(&small), @intFromPtr(&changes), @intFromPtr(&base), @intFromPtr(&add), @intFromPtr(&again) };
    a.n[0..8].* = .{ 4, 2, 1, 2, 2, 8, @backingInt(k.Store.bf16), 0 };
    for (0..16) |i| list.convolve(@intCast(i), a);
    try t.expectEqualSlices(f32, &out, &again);
}
