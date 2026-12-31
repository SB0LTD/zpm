//! What the graphics card runs beside card_kernels.sig when an engine serves
//! many conversations at once (`Plan.serve`). They are a program of their own,
//! loaded only then, so that the engine of the desktop stays as it is.
//!
//! card_serve.ptx is this file as PTX. After a change here, or in the parts
//! that it takes from card_kernels.sig, make it again:
//!
//!   sig build-obj card_serve.sig -target nvptx64-cuda-none -mcpu sm_80
//!     -O ReleaseFast -fno-emit-bin -femit-asm=card_serve.ptx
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

/// Words that `teams.top` brings over of each row, at most.
pub const tops = 128;
/// Tokens that end an answer, at most.
pub const most_ends = 8;
/// What is left of a row of scores.
pub const Few = extern struct {
    /// The likeliest words, in no order. None: more than fit are alike.
    count: u32 = 0,
    /// 1: a score is no number.
    broken: u32 = 0,
    /// The highest score. That and all below are without the words that end
    /// an answer.
    most: f32 = 0,
    /// Of the words that are not here: the highest score, and the sum of
    /// exp((score - most) / temperature), these with their factor and limit.
    left: f32 = 0,
    mass: f32 = 0,
    ends: [most_ends]f32 = @splat(0),
    ids: [tops]u32 = @splat(0),
    values: [tops]f32 = @splat(0),
};
/// Rows that a block of a `Tile` makes: the smallest that holds what is left
/// is taken, and `Product` of card_kernels.sig for more.
pub const tiles = [_]u32{ 8, 16, 32, 64 };
/// The smallest of `tiles` for so many rows; null: they are too many.
pub fn tileOf(rows: usize) ?usize {
    return for (tiles, 0..) |most, i| {
        if (rows <= most) break i;
    } else null;
}
/// Heads that go along the keys together in `Gaze`, and the numbers (f32) that
/// one of its blocks leaves for `unite`: of each head the sum of 128 values,
/// its highest score and the sum of the shares.
pub const gaze_heads = 16;
const gaze_line = 128 + 2;
pub const gaze_room = gaze_heads * gaze_line;

pub const list = struct {
    /// Puts the spans of `Gaze` together. An item is a number of a head of a
    /// query. p0: what the blocks left, p3: out. n as there.
    pub fn unite(i: u32, a: Args) void {
        const number = i % a.n[6];
        const head = (i / a.n[6]) % a.n[3];
        const query = i / a.n[6] / a.n[3];
        const each = (a.n[4] + gaze_heads - 1) / gaze_heads;
        const packs = a.n[3] / a.n[4] * each;
        const inside = head % a.n[4];
        const pack = head / a.n[4] * each + inside / gaze_heads;
        const from = a.p[0] + 4 * (@as(u64, (query * packs + pack) * a.n[1]) * gaze_room + (inside % gaze_heads) * gaze_line);
        var most: f32 = -3.0e38;
        var span: u32 = 0;
        while (span < a.n[1]) : (span += 1) most = @max(most, at(f32, from + 4 * @as(u64, span) * gaze_room)[128]);
        var x: f32 = 0;
        var sum: f32 = 0;
        span = 0;
        while (span < a.n[1]) : (span += 1) {
            const one = at(f32, from + 4 * @as(u64, span) * gaze_room);
            const by = k.exp(one[128] - most);
            x += by * one[number];
            sum += by * one[129];
        }
        k.store(a.n[8], a.p[3], @as(u64, query) * a.n[5] + head * a.n[6] + number, x / sum);
    }
};
pub const Kernel = std.meta.DeclEnum(list);

pub const teams = struct {
    /// `Product` of card_kernels.sig for a few rows: a block makes `side` rows
    /// of 128 columns, and each warp all rows of 32 of these, so that the
    /// work follows the number of rows while the weights are still read once.
    /// Two such blocks fit beside each other up to 32 rows: while one waits
    /// for memory the other works. For 8 rows the weights are the matrix with
    /// 16 rows of the tensor cores, else x is.
    /// p and n as there, without a list of lines.
    fn Tile(comptime kind: k.Kind, comptime side: u32) type {
        return struct {
            const columns = 128;
            const depth = 64;
            const pitch = (depth + 8) / 2;
            pub const words = (side + columns) * pitch;
            pub fn blocks(a: Args) u32 {
                return ((a.n[1] + columns - 1) / columns) * ((a.n[2] + side - 1) / side);
            }
            /// Of x each thread brings as many pieces of 8 numbers as make the
            /// rows; for 8 rows only half of the threads have one.
            const pieces = @max(1, side * 8 / threads);
            const Load = struct { x: [pieces]Eight, w: k.Raw };

            inline fn bring(t: u32, row: u32, column: u32, a: Args, from: u32) Load {
                var l: Load = undefined;
                inline for (UpTo(pieces).all) |i| {
                    const piece = (t + i * threads) % (side * 8);
                    const mine = @min(row + piece / 8, a.n[2] - 1);
                    l.x[i] = k.eight(a.p[1] + 2 * (@as(u64, mine) * a.n[4] + from + (piece % 8) * 8));
                }
                l.w = k.fetch(kind, a.p[0] + @as(u64, @min(column + t, a.n[1] - 1)) * a.n[3], k.lineOf(a.n[0]), from);
                return l;
            }
            /// 16 numbers of x (`row`) or of the weights as a thread holds them.
            inline fn wide(t: u32, s: Shared, line: u32, step: u32) [4]u32 {
                var l: [4]u32 = undefined;
                inline for (UpTo(4).all) |i| {
                    const h = Hold.a(t % 32, i);
                    l[i] = @bitCast(s[(line + h[0]) * pitch + step * 8 + h[1] / 2]);
                }
                return l;
            }
            inline fn slim(t: u32, s: Shared, line: u32, step: u32) [2]u32 {
                var r: [2]u32 = undefined;
                inline for (UpTo(2).all) |i| {
                    const h = Hold.b(t % 32, i);
                    r[i] = @bitCast(s[(line + h[1]) * pitch + step * 8 + h[0] / 2]);
                }
                return r;
            }
            const downs = if (side == 8) 2 else side / 16;
            const acrosses = if (side == 8) 1 else 4;

            inline fn run(t: u32, group: u32, a: Args, s: Shared) void {
                const down = (a.n[2] + side - 1) / side;
                const row = (group % down) * side;
                const column = group / down * columns;
                const line = k.lineOf(a.n[0]);
                const mine = t / 32 * 32;
                var c: [downs][acrosses][4]f32 = @splat(@splat(@splat(0)));
                var next = bring(t, row, column, a, 0);
                var from: u32 = 0;
                while (from < line) : (from += depth) {
                    inline for (UpTo(pieces).all) |i| {
                        const piece = t + i * threads;
                        if (piece < side * 8) k.putEight(s, piece / 8 * pitch + (piece % 8) * 4, next.x[i]);
                    }
                    const w = k.open(kind, &next.w, from);
                    inline for (UpTo(8).all) |j| {
                        var x: Eight = undefined;
                        inline for (UpTo(4).all) |l| x[l] = k.twoBrains(w[j * 8 + l * 2], w[j * 8 + l * 2 + 1]);
                        k.putEight(s, (side + t) * pitch + j * 4, x);
                    }
                    // The next piece is on its way while this one is worked on.
                    if (from + depth < line) next = bring(t, row, column, a, from + depth);
                    wait();
                    inline for (UpTo(depth / 16).all) |step| if (side == 8) {
                        const x = slim(t, s, 0, step);
                        inline for (UpTo(downs).all) |m| k.tensor("bf16", wide(t, s, side + mine + m * 16, step), x, &c[m][0]);
                    } else {
                        var r: [acrosses][2]u32 = undefined;
                        inline for (UpTo(acrosses).all) |n| r[n] = slim(t, s, side + mine + n * 8, step);
                        inline for (UpTo(downs).all) |m| {
                            const x = wide(t, s, m * 16, step);
                            inline for (UpTo(acrosses).all) |n| k.tensor("bf16", x, r[n], &c[m][n]);
                        }
                    };
                    wait();
                }
                inline for (UpTo(downs).all) |m| inline for (UpTo(acrosses).all) |n| inline for (UpTo(4).all) |i| {
                    const h = Hold.c(t % 32, i);
                    const y = row + if (side == 8) h[1] else m * 16 + h[0];
                    const x = column + mine + if (side == 8) m * 16 + h[0] else n * 8 + h[1];
                    if (y < a.n[2] and x < a.n[1]) {
                        const add = if (a.p[2] != 0) at(f32, a.p[2])[x] else 0;
                        at(f32, a.p[3] + 4 * (@as(u64, y) * a.n[5] + x))[0] = c[m][n][i] + add;
                    }
                };
            }
        };
    }
    pub const tile8_f16 = Tile(.f16, 8);
    pub const tile8_bf16 = Tile(.bf16, 8);
    pub const tile8_q4_0 = Tile(.q4_0, 8);
    pub const tile8_q8_0 = Tile(.q8_0, 8);
    pub const tile8_q4_k = Tile(.q4_k, 8);
    pub const tile8_q5_k = Tile(.q5_k, 8);
    pub const tile8_q6_k = Tile(.q6_k, 8);
    pub const tile16_f16 = Tile(.f16, 16);
    pub const tile16_bf16 = Tile(.bf16, 16);
    pub const tile16_q4_0 = Tile(.q4_0, 16);
    pub const tile16_q8_0 = Tile(.q8_0, 16);
    pub const tile16_q4_k = Tile(.q4_k, 16);
    pub const tile16_q5_k = Tile(.q5_k, 16);
    pub const tile16_q6_k = Tile(.q6_k, 16);
    pub const tile32_f16 = Tile(.f16, 32);
    pub const tile32_bf16 = Tile(.bf16, 32);
    pub const tile32_q4_0 = Tile(.q4_0, 32);
    pub const tile32_q8_0 = Tile(.q8_0, 32);
    pub const tile32_q4_k = Tile(.q4_k, 32);
    pub const tile32_q5_k = Tile(.q5_k, 32);
    pub const tile32_q6_k = Tile(.q6_k, 32);
    pub const tile64_f16 = Tile(.f16, 64);
    pub const tile64_bf16 = Tile(.bf16, 64);
    pub const tile64_q4_0 = Tile(.q4_0, 64);
    pub const tile64_q8_0 = Tile(.q8_0, 64);
    pub const tile64_q4_k = Tile(.q4_k, 64);
    pub const tile64_q5_k = Tile(.q5_k, 64);
    pub const tile64_q6_k = Tile(.q6_k, 64);

    /// Attention of single queries, each of any slot, in models whose heads
    /// share their keys and values: up to 16 heads of a group go along the
    /// keys together, on the tensor cores, so that these are read once and
    /// not once for each head. The keys of a query are cut into spans, a block
    /// for each, so that a long conversation keeps the whole card busy;
    /// `unite` puts them together.
    /// p as for `Look` in card_kernels.sig, but p3: a room of `gaze_room`
    /// numbers for each block. n as there, but n1: the spans of each query.
    /// Heads have up to 128 numbers.
    fn Gaze(comptime kind: k.Kept) type {
        return struct {
            /// 16 for each of the four warps.
            const keys = 64;
            const numbers = 128;
            const line = numbers / 2;
            const k_start = gaze_heads * line;
            const v_start = k_start + keys * line;
            const v_line = 16 / 2;
            pub const words = v_start + 4 * numbers * v_line;

            inline fn packsOf(a: Args) u32 {
                return a.n[3] / a.n[4] * ((a.n[4] + gaze_heads - 1) / gaze_heads);
            }
            pub fn blocks(a: Args) u32 {
                return a.n[0] * packsOf(a) * a.n[1];
            }
            inline fn run(t: u32, index: u32, a: Args, s: Shared) void {
                const C = k.teams.Cell(kind);
                const size = a.n[2];
                const places = a.n[7];
                const packs = packsOf(a);
                const span = index % a.n[1];
                const pack = (index / a.n[1]) % packs;
                const query = index / a.n[1] / packs;
                const each = (a.n[4] + gaze_heads - 1) / gaze_heads;
                const first = pack / each * a.n[4] + (pack % each) * gaze_heads;
                const heads = @min(gaze_heads, a.n[4] - (pack % each) * gaze_heads);
                const group = k.placeGroup(a.p[4], query, a.n[10], pack / each) * C.whole(size, places);
                const place = at(u32, a.p[4] + 8 * @as(u64, query))[1];
                const sees = @min(place + 1, a.n[9]);
                const some = (sees + a.n[1] * keys - 1) / (a.n[1] * keys) * keys;
                const begin = place + 1 - sees;
                var key = begin + @min(span * some, sees);
                const end = begin + @min((span + 1) * some, sees);

                inline for (UpTo(2).all) |i| {
                    const piece = t + i * threads;
                    const lane = (piece % 16) * 8;
                    const got = k.eight(a.p[0] + 2 * ((@as(u64, first + @min(piece / 16, heads - 1)) * a.n[0] + query) * size + @min(lane, size - 8)));
                    const q: Eight = if (piece / 16 < heads and lane < size) got else @splat(0);
                    k.putEight(s, piece / 16 * line + (piece % 16) * 4, q);
                }
                var out: [16][4]f32 = @splat(@splat(0));
                // For the two heads that a thread knows of.
                var most: [2]f32 = .{ -3.0e38, -3.0e38 };
                var sum: [2]f32 = .{ 0, 0 };
                const Halves = if (card) [*]addrspace(.shared) u16 else [*]u16;
                const turned: Halves = @ptrCast(s + v_start);
                const warp = t / 32;
                while (key < end) : (key += keys) {
                    var ks: [8]Eight = undefined;
                    var vs: [8]Eight = undefined;
                    inline for (UpTo(8).all) |i| {
                        const piece = t + i * threads;
                        const lane = @min((piece % 16) * 8, size - 8);
                        // (a group with fewer places than the text is a ring)
                        const spot = @min(key + piece / 16, end - 1) % places;
                        ks[i] = C.halves(a.p[1] + group, size, places, spot, lane);
                        vs[i] = C.halves(a.p[2] + group, size, places, spot, lane);
                    }
                    inline for (UpTo(8).all) |i| {
                        const piece = t + i * threads;
                        const row = piece / 16;
                        const inside = key + row < end and (piece % 16) * 8 < size;
                        const none: Eight = @splat(0);
                        k.putEight(s, k_start + row * line + (piece % 16) * 4, if (inside) ks[i] else none);
                        const v = if (inside) vs[i] else none;
                        const to = (row / 16 * numbers + (piece % 16) * 8) * v_line * 2 + row % 16;
                        inline for (UpTo(8).all) |j| turned[to + j * v_line * 2] = @truncate(v[j / 2] >> ((j % 2) * 16));
                    }
                    wait();
                    var c: [2][4]f32 = @splat(@splat(0));
                    inline for (UpTo(numbers / 16).all) |step| if (step * 16 < size) {
                        var q: [4]u32 = undefined;
                        inline for (UpTo(4).all) |i| {
                            const h = Hold.a(t % 32, i);
                            q[i] = @bitCast(s[h[0] * line + step * 8 + h[1] / 2]);
                        }
                        inline for (UpTo(2).all) |n| {
                            var y: [2]u32 = undefined;
                            inline for (UpTo(2).all) |i| {
                                const h = Hold.b(t % 32, i);
                                y[i] = @bitCast(s[k_start + (warp * 16 + n * 8 + h[1]) * line + step * 8 + h[0] / 2]);
                            }
                            k.tensor("f16", q, y, &c[n]);
                        }
                    };
                    var m = most;
                    inline for (UpTo(2).all) |n| inline for (UpTo(4).all) |i| {
                        const h = Hold.c(t % 32, i);
                        c[n][i] = if (key + warp * 16 + n * 8 + h[1] < end) k.capped(c[n][i] * a.f[0], a.f[1]) else -3.0e38;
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
                    // As in `Attend`: what a thread holds of the scores is
                    // what it needs of the shares.
                    var p: [4]u32 = undefined;
                    inline for (UpTo(4).all) |i| {
                        const q = i & 1;
                        const x = k.exp(c[i >> 1][q * 2] - most[q]);
                        const y = k.exp(c[i >> 1][q * 2 + 1] - most[q]);
                        sum[q] += x + y;
                        p[i] = k.toHalf(x) | (k.toHalf(y) << 16);
                    }
                    inline for (UpTo(16).all) |n| if (n * 8 < size) {
                        var v: [2]u32 = undefined;
                        inline for (UpTo(2).all) |i| {
                            const h = Hold.b(t % 32, i);
                            v[i] = @bitCast(s[v_start + (warp * numbers + n * 8 + h[1]) * v_line + h[0] / 2]);
                        }
                        k.tensor("f16", p, v, &out[n]);
                    };
                    wait();
                }
                // What the warps found, each of its own keys.
                inline for (UpTo(2).all) |q| {
                    const all = sum[q] + k.other(sum[q], 1);
                    const whole = all + k.other(all, 2);
                    const row = (warp * gaze_heads + (t % 32) / 4 + q * 8) * gaze_line;
                    inline for (UpTo(16).all) |n| inline for (UpTo(2).all) |i| {
                        s[row + n * 8 + (t % 4) * 2 + i] = out[n][q * 2 + i];
                    };
                    if (t % 4 == 0) {
                        s[row + 128] = most[q];
                        s[row + 129] = whole;
                    }
                }
                wait();
                const to = at(f32, a.p[3] + 4 * @as(u64, index) * gaze_room);
                inline for (UpTo(gaze_heads).all) |head| {
                    var peak: f32 = -3.0e38;
                    inline for (UpTo(4).all) |w| peak = @max(peak, s[(w * gaze_heads + head) * gaze_line + 128]);
                    var x: f32 = 0;
                    var shares: f32 = 0;
                    inline for (UpTo(4).all) |w| {
                        const from = (w * gaze_heads + head) * gaze_line;
                        const less = k.exp(s[from + 128] - peak);
                        x += less * s[from + t];
                        shares += less * s[from + 129];
                    }
                    to[head * gaze_line + t] = x;
                    if (t == 0) {
                        to[head * gaze_line + 128] = peak;
                        to[head * gaze_line + 129] = shares;
                    }
                }
            }
        };
    }
    pub const gaze_f16 = Gaze(.f16);
    pub const gaze_q8 = Gaze(.q8);
    pub const gaze_q4 = Gaze(.q4);

    /// The likeliest words of a row of scores, a block for each row. The
    /// words are counted by how far they are below the highest, in steps of
    /// 1/32, and those of as many steps as fit go out.
    /// p: scores (f32), 1 / temperature of each row (f32), out (`Few`).
    /// n: words, length of a line of the scores, rows, 0, and from n4 on the
    /// words that end an answer, which go out apart; those that are not used
    /// are 0xffffffff. f0, f1: factor and limit of the scores, for the sum
    /// alone; what goes out is without them.
    pub const top = struct {
        const bins = 512;
        const steps = 32;
        /// Scores that are asked for before the first is needed.
        const ahead = 8;
        const first_bin = 16;
        pub const words = first_bin + bins;
        pub fn blocks(a: Args) u32 {
            return a.n[2];
        }
        const Counts = if (card) [*]addrspace(.shared) u32 else [*]u32;
        inline fn ends(a: Args, i: u32) bool {
            var is = false;
            inline for (UpTo(most_ends).all) |j| is = is or a.n[4 + j] == i;
            return is;
        }
        /// How many steps below the highest, as a number.
        inline fn below(most: f32, x: f32) f32 {
            return (most - x) * steps;
        }
        inline fn run(t: u32, row: u32, a: Args, s: Shared) void {
            const from = at(f32, a.p[0] + 4 * @as(u64, row) * a.n[1]);
            const to = a.p[2] + @as(u64, row) * @sizeOf(Few);
            const by = at(f32, a.p[1])[row];
            const counts: Counts = @ptrCast(s);
            const last = a.n[0] - 1;
            var most: f32 = -3.0e38;
            var bad: f32 = 0;
            var i = t;
            while (i < a.n[0]) : (i += ahead * threads) {
                var x: [ahead]f32 = undefined;
                inline for (UpTo(ahead).all) |j| x[j] = from[@min(i + j * threads, last)];
                inline for (UpTo(ahead).all) |j| if (i + j * threads < a.n[0]) {
                    if (x[j] != x[j]) bad = 1;
                    if (!ends(a, i + j * threads)) most = @max(most, x[j]);
                };
            }
            most = k.mostOf32(most);
            bad = k.mostOf32(bad);
            if (t % 32 == 0) {
                s[t / 32] = most;
                s[4 + t / 32] = bad;
            }
            i = first_bin + t;
            while (i < words) : (i += threads) counts[i] = 0;
            wait();
            most = @max(@max(s[0], s[1]), @max(s[2], s[3]));
            bad = @max(@max(s[4], s[5]), @max(s[6], s[7]));
            i = t;
            while (i < a.n[0]) : (i += ahead * threads) {
                var x: [ahead]f32 = undefined;
                inline for (UpTo(ahead).all) |j| x[j] = from[@min(i + j * threads, last)];
                inline for (UpTo(ahead).all) |j| if (i + j * threads < a.n[0] and !ends(a, i + j * threads)) {
                    const far = below(most, x[j]);
                    if (far < bins) _ = @atomicRmw(u32, &counts[first_bin + @as(u32, @intFromFloat(far))], .Add, 1, .monotonic);
                };
            }
            wait();
            if (t == 0) {
                var sum: u32 = 0;
                var bin: u32 = 0;
                while (bin < bins and sum + counts[first_bin + bin] <= tops) : (bin += 1) sum += counts[first_bin + bin];
                s[8] = @floatFromInt(bin);
                counts[9] = 0;
            }
            wait();
            const within = s[8];
            const high = k.capped(most * a.f[0], a.f[1]);
            const ids = at(u32, to + @offsetOf(Few, "ids"));
            const values = at(f32, to + @offsetOf(Few, "values"));
            var left: f32 = -3.0e38;
            var mass: f32 = 0;
            i = t;
            while (i < a.n[0]) : (i += ahead * threads) {
                var x: [ahead]f32 = undefined;
                inline for (UpTo(ahead).all) |j| x[j] = from[@min(i + j * threads, last)];
                inline for (UpTo(ahead).all) |j| if (i + j * threads < a.n[0] and !ends(a, i + j * threads)) {
                    if (below(most, x[j]) < within) {
                        const spot = @atomicRmw(u32, &counts[9], .Add, 1, .monotonic);
                        ids[spot] = i + j * threads;
                        values[spot] = x[j];
                    } else {
                        left = @max(left, x[j]);
                        mass += k.exp((k.capped(x[j] * a.f[0], a.f[1]) - high) * by);
                    }
                };
            }
            left = k.mostOf32(left);
            mass = k.sumOf32(mass);
            wait();
            const count = counts[9];
            if (t % 32 == 0) {
                s[t / 32] = left;
                s[4 + t / 32] = mass;
            }
            wait();
            if (t < most_ends) {
                const id = @as([12]u32, a.n)[4 + t];
                at(f32, to + @offsetOf(Few, "ends"))[t] = if (id < a.n[0]) from[id] else -3.0e38;
            }
            if (t == 0) {
                at(u32, to + @offsetOf(Few, "count"))[0] = count;
                at(u32, to + @offsetOf(Few, "broken"))[0] = if (bad != 0) 1 else 0;
                at(f32, to + @offsetOf(Few, "most"))[0] = most;
                at(f32, to + @offsetOf(Few, "left"))[0] = @max(@max(s[0], s[1]), @max(s[2], s[3]));
                at(f32, to + @offsetOf(Few, "mass"))[0] = s[4] + s[5] + s[6] + s[7];
            }
        }
    };
};
pub const Team = enum { top, gaze_f16, gaze_q8, gaze_q4, tile8_f16, tile8_bf16, tile8_q4_0, tile8_q8_0, tile8_q4_k, tile8_q5_k, tile8_q6_k, tile16_f16, tile16_bf16, tile16_q4_0, tile16_q8_0, tile16_q4_k, tile16_q5_k, tile16_q6_k, tile32_f16, tile32_bf16, tile32_q4_0, tile32_q8_0, tile32_q4_k, tile32_q5_k, tile32_q6_k, tile64_f16, tile64_bf16, tile64_q4_0, tile64_q8_0, tile64_q4_k, tile64_q5_k, tile64_q6_k };

fn Entry(comptime name: []const u8, comptime team: bool) type {
    return struct {
        const words = if (team) @field(teams, name).words else 1;
        var shared: [words]f32 align(16) addrspace(.shared) = undefined;
        fn start(p0: u64, p1: u64, p2: u64, p3: u64, p4: u64, p5: u64, p6: u64, p7: u64, p8: u64, p9: u64, n0: u32, n1: u32, n2: u32, n3: u32, n4: u32, n5: u32, n6: u32, n7: u32, n8: u32, n9: u32, n10: u32, n11: u32, f0: f32, f1: f32, items: u32) callconv(.kernel) void {
            @setEvalBranchQuota(400_000);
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

test "the rooms of the serving kernels fit a block, and the tiles hold their rows" {
    // Every card has 48 KB for the threads of a block.
    inline for (comptime std.enums.values(Team)) |x| try std.testing.expect(4 * @field(teams, @tagName(x)).words <= 48 << 10);
    // What the four warps of `Gaze` found lies where the keys were.
    try std.testing.expect(4 * gaze_room <= teams.gaze_q8.words);
    // Every key of a query lies in one span, whatever their number.
    for ([_]u32{ 1, 63, 64, 65, 1000, 5000, 200_000 }) |sees| for ([_]u32{ 1, 3, 49 }) |spans| {
        const some = (sees + spans * 64 - 1) / (spans * 64) * 64;
        var all: u32 = 0;
        for (0..spans) |i| {
            const span: u32 = @intCast(i);
            all += @min((span + 1) * some, sees) - @min(span * some, sees);
        }
        try std.testing.expectEqual(sees, all);
    };
    try std.testing.expectEqual(0, tileOf(1).?);
    try std.testing.expectEqual(0, tileOf(8).?);
    try std.testing.expectEqual(1, tileOf(9).?);
    try std.testing.expectEqual(2, tileOf(24).?);
    try std.testing.expectEqual(3, tileOf(64).?);
    try std.testing.expect(tileOf(65) == null);
}
