//! What the graphics card runs to see what happens inside a model while it
//! reads: see look.sig. These kernels only read what those of
//! card_kernels.sig work with and write to rooms of their own, and they are
//! loaded when somebody looks for the first time.
//!
//! card_look.ptx is this file as PTX. After a change, make it again:
//!
//!   sig build-obj card_look.sig -target nvptx64-cuda-none -mcpu sm_80
//!     -O ReleaseFast -fno-emit-bin -femit-asm=card_look.ptx
const std = @import("std");
const builtin = @import("builtin");
const k = @import("card_kernels.sig");
const look = @import("look_form.sig");
const card = builtin.cpu.arch == .nvptx64;
const at = k.at;
const Args = k.Args;
const threads = k.threads;

pub const list = struct {
    /// The sum of the squares of a few numbers side by side in what a layer
    /// hands on: x and what its last part gave, times f1. An item is a cell.
    /// p: x, given, out. n: length of a line, cells of a row, numbers of a
    /// cell, numbers of a row.
    pub fn squares(i: u32, a: Args) void {
        const cell = i % a.n[1];
        const row = i / a.n[1];
        const x = at(f32, a.p[0] + 4 * @as(u64, row) * a.n[0]);
        const given = at(f32, a.p[1] + 4 * @as(u64, row) * a.n[0]);
        var sum: f32 = 0;
        var j = cell * a.n[2];
        const end = @min(j + a.n[2], a.n[3]);
        while (j < end) : (j += 1) {
            const v = x[j] + given[j] * a.f[1];
            sum += v * v;
        }
        at(f32, a.p[2])[@as(u64, row) * look.cells + cell] = sum;
    }
    /// p: from, to. An item is four bytes.
    pub fn copy(i: u32, a: Args) void {
        at(u32, a.p[1])[i] = at(u32, a.p[0])[i];
    }
};
pub const Kernel = std.meta.DeclEnum(list);

pub const teams = struct {
    /// The share that a head gives to each place it looks at, as `Look` in
    /// card_kernels.sig works it out and forgets it. A block is a head.
    /// p and n as there, but p2: where the shares go (f32: head, place), and
    /// n1: which of the queries, n5: places of a head's line there.
    fn Share(comptime kind: k.Kept) type {
        return struct {
            const q_room = 8;
            pub const words = q_room + 512;
            pub fn blocks(a: Args) u32 {
                return a.n[3];
            }
            inline fn run(t: u32, head: u32, a: Args, s: k.Shared) void {
                const size = a.n[2];
                const C = k.teams.Cell(kind);
                const query = a.n[1];
                const group = k.placeGroup(a.p[4], query, a.n[10], head / a.n[4]) * C.whole(size, a.n[7]);
                var i = t;
                while (i < size) : (i += threads) s[q_room + i] = k.half(at(u16, a.p[0] + 2 * (@as(u64, head) * a.n[0] + query) * size)[i]);
                k.wait();
                const place = at(u32, a.p[4] + 8 * @as(u64, query))[1];
                const first = place + 1 - @min(place + 1, a.n[9]) + t;
                const to = at(f32, a.p[2] + 4 * @as(u64, head) * a.n[5]);
                var most: f32 = -3.0e38;
                var key = first;
                while (key <= place) : (key += threads) {
                    var score: f32 = 0;
                    var lane: u32 = 0;
                    while (lane < size) : (lane += 32) {
                        const c = C.fetch(a.p[1] + group, size, a.n[7], key % a.n[7], lane);
                        var some: f32 = 0;
                        inline for (k.UpTo(8).all) |l| {
                            const q = k.getEight(@Vector(4, f32), s, q_room + lane + l * 4);
                            inline for (k.UpTo(4).all) |o| some = @mulAdd(f32, q[o], c.number(l * 4 + o), some);
                        }
                        score += some * c.scale;
                    }
                    score = k.capped(score * a.f[0], a.f[1]);
                    to[key] = score;
                    most = @max(most, score);
                }
                most = k.mostOf32(most);
                if (t % 32 == 0) s[t / 32] = most;
                k.wait();
                most = @max(@max(s[0], s[1]), @max(s[2], s[3]));
                var sum: f32 = 0;
                key = first;
                while (key <= place) : (key += threads) sum += k.exp(to[key] - most);
                sum = k.sumOf32(sum);
                if (t % 32 == 0) s[4 + t / 32] = sum;
                k.wait();
                sum = s[4] + s[5] + s[6] + s[7];
                key = first;
                while (key <= place) : (key += threads) to[key] = k.exp(to[key] - most) / sum;
            }
        };
    }
    pub const share_f16 = Share(.f16);
    pub const share_q8 = Share(.q8);
    pub const share_q4 = Share(.q4);

    /// The mean of these shares over the heads, of a part of the text: their
    /// sum, and the places that have most. A block is a part.
    /// p: shares, slot and place of each query, out (look.back_words for each
    /// part), room for a number for each place. n: heads, which query, places
    /// of a head's line, parts, how many places back it sees.
    pub const gather = struct {
        pub const words = 16;
        pub fn blocks(a: Args) u32 {
            return a.n[3];
        }
        inline fn run(t: u32, part: u32, a: Args, s: k.Shared) void {
            const place = at(u32, a.p[1] + 8 * @as(u64, a.n[1]))[1];
            const lost = place + 1 - @min(place + 1, a.n[4]);
            const range = look.wordsOf(part, place + 1, a.n[3]);
            const means = at(f32, a.p[3]);
            const out = at(f32, a.p[2] + 4 * @as(u64, part) * look.back_words);
            var sum: f32 = 0;
            var key = range[0] + t;
            while (key < range[1]) : (key += threads) {
                var mean: f32 = 0;
                var head: u32 = 0;
                while (key >= lost and head < a.n[0]) : (head += 1) mean += at(f32, a.p[0] + 4 * @as(u64, head) * a.n[2])[key];
                mean /= @floatFromInt(a.n[0]);
                means[key] = mean;
                sum += mean;
            }
            sum = k.sumOf32(sum);
            if (t % 32 == 0) s[t / 32] = sum;
            k.wait();
            if (t == 0) out[0] = s[0] + s[1] + s[2] + s[3];
            // One after the other; of those that are alike the first comes
            // first. Places are whole numbers that a f32 holds.
            var last: f32 = 3.0e38;
            var before: f32 = -1;
            var n: u32 = 0;
            while (n < look.tops) : (n += 1) {
                var most: f32 = -1;
                var where: f32 = 3.0e38;
                key = range[0] + t;
                while (key < range[1]) : (key += threads) {
                    const x = means[key];
                    const spot: f32 = @floatFromInt(key);
                    if ((x < last or (x == last and spot > before)) and x > most) {
                        most = x;
                        where = spot;
                    }
                }
                k.wait();
                const best = k.mostOf32(most);
                if (t % 32 == 0) s[t / 32] = best;
                k.wait();
                const top = @max(@max(s[0], s[1]), @max(s[2], s[3]));
                const mine = -k.mostOf32(if (most == top) -where else -3.0e38);
                if (t % 32 == 0) s[4 + t / 32] = mine;
                k.wait();
                last = top;
                before = @min(@min(s[4], s[5]), @min(s[6], s[7]));
                if (t == 0) {
                    out[1 + 2 * n] = before;
                    out[2 + 2 * n] = top;
                }
            }
        }
    };
};
pub const Team = enum { share_f16, share_q8, share_q4, gather };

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
