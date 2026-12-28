//! Products of matrices, attention and its way back, the loss, and the 8-bit
//! optimizer: kernels in which 128 threads of the card work together over
//! memory that they share. The tensor cores' instruction (PTX `mma.sync`
//! m16n8k16) belongs to 32 threads at once; the PTX manual lays down which
//! thread holds which numbers, `Hold` writes it out.
//!
//! On the processor card_play.sig plays the threads and the instruction.
const kernels = @import("card_kernels.sig");
const codes = @import("codes.sig");
const random = @import("random.sig");
const card = kernels.card;
const play = if (card) struct {} else @import("card_play.sig");
const Args = kernels.Args;
const at = kernels.at;

pub const threads = 128;
pub const Team = enum {
    /// y = x W': both as they lie.
    product,
    /// x W: the second one is read down its columns.
    product_back,
    /// x' y: both are read down.
    product_grad,
    attend_64,
    attend_128,
    queries_back_64,
    queries_back_128,
    keys_back_64,
    keys_back_128,
    recall,
    words,
    choose,
    still,
    still_back,
    adam8,
    lion8,
    moment8,
};
pub fn words(comptime k: Team) usize {
    return switch (k) {
        .product, .product_back, .product_grad => 2 * side * pitch,
        .attend_64 => 160 * (64 + 8),
        .attend_128 => 160 * (128 + 8),
        // A block of the card has 24576 of these.
        .queries_back_64, .keys_back_64 => 176 * (64 + 8) + 64,
        .queries_back_128, .keys_back_128 => 176 * (128 + 8) + 64,
        .still, .still_back => still_words,
        .recall, .words, .choose, .adam8, .lion8, .moment8 => 16,
    };
}
pub inline fn body(comptime k: Team, t: u32, group: u32, a: Args, s: Shared) void {
    @setEvalBranchQuota(1_000_000);
    switch (k) {
        .product => product(false, false, t, group, &a, s),
        .product_back => product(false, true, t, group, &a, s),
        .product_grad => product(true, true, t, group, &a, s),
        .attend_64 => attend(64, t, group, &a, s),
        .attend_128 => attend(128, t, group, &a, s),
        .queries_back_64 => attendBack(.queries, 64, t, group, &a, s),
        .queries_back_128 => attendBack(.queries, 128, t, group, &a, s),
        .keys_back_64 => attendBack(.keys, 64, t, group, &a, s),
        .keys_back_128 => attendBack(.keys, 128, t, group, &a, s),
        .recall => recall(t, group, &a, s),
        .words => wordLoss(t, group, &a, s),
        .choose => choose(t, group, &a, s),
        .still => still(t, group, &a, s),
        .still_back => stillBack(t, group, &a, s),
        .adam8 => inEight(.adam, t, group, &a, s),
        .lion8 => inEight(.lion, t, group, &a, s),
        .moment8 => inEight(.muon, t, group, &a, s),
    }
}

/// Memory that the threads of a block share.
pub const Shared = if (card) [*]addrspace(.shared) u16 else [*]u16;
inline fn cell(comptime T: type, s: Shared, i: u32) if (card) *addrspace(.shared) T else *T {
    return @ptrCast(@alignCast(s + i));
}
/// 0 to `n`, not with it, as numbers of 32 bits.
inline fn range(comptime n: u32) [n]u32 {
    return comptime blk: {
        var out: [n]u32 = undefined;
        for (&out, 0..) |*x, i| x.* = @intCast(i);
        break :blk out;
    };
}
/// Eight numbers of 16 bits.
const Eight = @Vector(4, u32);
/// Which numbers of a 16x16, 16x8 and 16x8 matrix a thread of 32 holds.
const Hold = struct {
    /// a[row][k], for the i-th register: two numbers, at k and k + 1.
    inline fn a(lane: u32, i: u32) [2]u32 {
        return .{ lane / 4 + (i & 1) * 8, (lane % 4) * 2 + (i >> 1) * 8 };
    }
    /// b[k][column]: two numbers, at k and k + 1.
    inline fn b(lane: u32, i: u32) [2]u32 {
        return .{ (lane % 4) * 2 + i * 8, lane / 4 };
    }
    /// c[row][column], one number for each register.
    inline fn c(lane: u32, i: u32) [2]u32 {
        return .{ lane / 4 + (i >> 1) * 8, (lane % 4) * 2 + (i & 1) };
    }
};

inline fn wait() void {
    if (!card) return play.wait();
    asm volatile ("bar.sync 0;" ::: .{ .memory = true });
}
/// The value of the thread of the same 32 whose number differs in the bits
/// of `by`.
inline fn other(x: f32, comptime by: u32) f32 {
    if (!card) return play.other(x, by);
    return @bitCast(asm volatile ("shfl.sync.bfly.b32 %[r], %[x], %[by], 31, -1;"
        : [r] "=r" (-> u32),
        : [x] "r" (@as(u32, @bitCast(x))),
          [by] "n" (by),
    ));
}
/// c += a b on 32 threads.
inline fn tensor(a: [4]u32, b: [2]u32, c: *[4]f32) void {
    if (!card) return play.tensor(a, b, c);
    var r0: f32 = undefined;
    var r1: f32 = undefined;
    var r2: f32 = undefined;
    var r3: f32 = undefined;
    asm volatile ("mma.sync.aligned.m16n8k16.row.col.f32.bf16.bf16.f32 {%[r0],%[r1],%[r2],%[r3]}, {%[a0],%[a1],%[a2],%[a3]}, {%[b0],%[b1]}, {%[c0],%[c1],%[c2],%[c3]};"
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
/// Over all threads of the block; `room` is 8 numbers of 16 bits of theirs.
inline fn together(comptime how: enum { sum, most }, x: f32, t: u32, s: Shared, room: u32) f32 {
    var y = x;
    inline for (.{ 1, 2, 4, 8, 16 }) |by| y = if (how == .sum) y + other(y, by) else @max(y, other(y, by));
    if (t % 32 == 0) cell(f32, s, room + t / 32 * 2).* = y;
    wait();
    y = cell(f32, s, room).*;
    inline for (.{ 1, 2, 3 }) |i| {
        const z = cell(f32, s, room + i * 2).*;
        y = if (how == .sum) y + z else @max(y, z);
    }
    wait();
    return y;
}

// ── Products ────────────────────────────────────────────────────────────────

const side = 128;
const depth = 64;
/// Rows lie a little apart, so that 32 threads read from different banks.
const pitch = depth + 8;

/// out[row][column] = (out +) bias[column] + f0 (sum of x[row][k] w[k][column]
/// + the same of a second x and w, for an adapter), bf16.
/// p: x, w, out, second x, second w, bias (0: none). n: inner size, columns,
/// rows, line of x, of w, of out, blocks one below the other that follow each
/// other, 1 to add or 2 for an out in bf16, second inner size (0: none), line
/// of the second w; that of the second x is no longer than it must be. Lines
/// of what is bf16 are multiples of 16, with zeros at their ends.
/// A block makes `side` rows and columns. Blocks that run at the same time
/// need the same part of w, which then comes from the card's memory once.
pub fn productBlocks(columns: usize, rows: usize) usize {
    return (columns + side - 1) / side * ((rows + side - 1) / side);
}
inline fn product(comptime x_down: bool, comptime w_down: bool, t: u32, group: u32, a: *const Args, s: Shared) void {
    const across = (a.n[1] + side - 1) / side;
    const down = (a.n[2] + side - 1) / side;
    if (group >= across * down) return;
    const band = group / (across * a.n[6]);
    const inside = group - band * across * a.n[6];
    const tall = @min(a.n[6], down - band * a.n[6]);
    const row0 = (band * a.n[6] + inside % tall) * side;
    const col0 = inside / tall * side;
    // The adapters' products are narrow: most of the block has nothing to do.
    if (a.n[2] - row0 <= 16) {
        multiply(x_down, w_down, 1, 8, t, row0, col0, a, s);
    } else if (a.n[1] - col0 <= 16) {
        multiply(x_down, w_down, 4, 2, t, row0, col0, a, s);
    } else multiply(x_down, w_down, 4, 8, t, row0, col0, a, s);
}
inline fn multiply(comptime x_down: bool, comptime w_down: bool, comptime ms: u32, comptime ns: u32, t: u32, row0: u32, col0: u32, a: *const Args, s: Shared) void {
    const X = Bring(x_down, 0);
    const W = Bring(w_down, side * pitch);
    const lane = t % 32;
    const my_row = t / 64 * 64;
    const my_col = ((t / 32) % 2) * 64;
    const busy = row0 + my_row < a.n[2] and col0 + my_col < a.n[1];
    var c: [ms][ns][4]f32 = @splat(@splat(@splat(0)));
    var inner = a.n[0];
    var from_x: Lies = .{ .at = a.p[0], .line = a.n[3], .first = row0, .rows = if (x_down) inner else a.n[2] };
    var from_w: Lies = .{ .at = a.p[1], .line = a.n[4], .first = col0, .rows = if (w_down) inner else a.n[1] };
    var k: u32 = 0;
    var second = a.n[8];
    while (true) : (k += depth) {
        if (k >= inner) {
            if (second == 0) break;
            inner = second;
            second = 0;
            k = 0;
            from_x.at = a.p[3];
            from_x.line = (inner + 15) / 16 * 16;
            from_w.at = a.p[4];
            from_w.line = a.n[9];
            if (w_down) from_w.rows = inner;
        }
        const x = X.get(t, from_x, k);
        const w = W.get(t, from_w, k);
        X.lay(&x, t, from_x, k, s);
        W.lay(&w, t, from_w, k, s);
        wait();
        if (busy) inline for (range(depth / 16)) |step| {
            if (k + step * 16 < inner) {
                var l: [ms][4]u32 = undefined;
                var r: [ns][2]u32 = undefined;
                inline for (range(ms)) |m| inline for (range(4)) |i| {
                    const h = Hold.a(lane, i);
                    l[m][i] = cell(u32, s, (my_row + m * 16 + h[0]) * pitch + step * 16 + h[1]).*;
                };
                inline for (range(ns)) |n| inline for (range(2)) |i| {
                    const h = Hold.b(lane, i);
                    r[n][i] = cell(u32, s, side * pitch + (my_col + n * 8 + h[1]) * pitch + step * 16 + h[0]).*;
                };
                inline for (range(ms)) |m| inline for (range(ns)) |n| tensor(l[m], r[n], &c[m][n]);
            }
        };
        wait();
    }
    inline for (range(ms)) |m| inline for (range(ns)) |n| inline for (range(4)) |i| {
        const h = Hold.c(lane, i);
        const row = row0 + my_row + m * 16 + h[0];
        const column = col0 + my_col + n * 8 + h[1];
        const place = @as(u64, row) * a.n[5] + column;
        const sum = c[m][n][i] * a.f[0] + if (a.p[5] != 0 and column < a.n[1]) at(f32, a.p[5])[column] else 0;
        if (row < a.n[2]) {
            if (a.n[7] == 2) {
                if (column < a.n[5]) at(u16, a.p[2])[place] = if (column < a.n[1]) kernels.toBrain(sum) else 0;
            } else if (column < a.n[1]) {
                const to = &at(f32, a.p[2])[place];
                to.* = if (a.n[7] == 1) to.* + sum else sum;
            }
        }
    };
}
inline fn eight(address: u64) Eight {
    return at(Eight, address)[0];
}
const Lies = struct { at: u64, line: u32, first: u32, rows: u32 };
/// Brings 128 rows from `first` on, `depth` of their numbers from `k` on, to
/// shared memory at `to`; `down`: the same shape from a matrix that lies the
/// other way, 128 columns with k down its `rows`. All pieces are asked for
/// before the first is used and without a branch, so that the card fetches
/// them side by side.
fn Bring(comptime down: bool, comptime to: u32) type {
    const wide = depth / 8;
    const pieces = side * wide / threads;
    return struct {
        const Room = [pieces]Eight;
        inline fn get(t: u32, m: Lies, k: u32) Room {
            var x: Room = undefined;
            if (down) {
                // A thread turns pairs of rows.
                inline for (range(pieces / 2)) |i| {
                    const piece = t + i * threads;
                    inline for (range(2)) |j| x[i * 2 + j] = eight(m.at + 2 * (@as(u64, @min(k + piece / 16 * 2 + j, m.rows - 1)) * m.line + @min(m.first + (piece % 16) * 8, m.line - 8)));
                }
            } else inline for (range(pieces)) |i| {
                const piece = t + i * threads;
                x[i] = eight(m.at + 2 * (@as(u64, @min(m.first + piece / wide, m.rows - 1)) * m.line + @min(k + (piece % wide) * 8, m.line - 8)));
            }
            return x;
        }
        inline fn lay(x: *const Room, t: u32, m: Lies, k: u32, s: Shared) void {
            if (down) {
                inline for (range(pieces / 2)) |i| {
                    const piece = t + i * threads;
                    const row = k + piece / 16 * 2;
                    const good = m.first + (piece % 16) * 8 < m.line;
                    const u: Eight = if (good and row < m.rows) x[i * 2] else @splat(0);
                    const v: Eight = if (good and row + 1 < m.rows) x[i * 2 + 1] else @splat(0);
                    inline for (range(4)) |j| {
                        const place = to + ((piece % 16) * 8 + j * 2) * pitch + piece / 16 * 2;
                        cell(u32, s, place).* = (u[j] & 0xffff) | (v[j] << 16);
                        cell(u32, s, place + pitch).* = (u[j] >> 16) | (v[j] & 0xffff0000);
                    }
                }
            } else inline for (range(pieces)) |i| {
                const piece = t + i * threads;
                const good = m.first + piece / wide < m.rows and k + (piece % wide) * 8 < m.line;
                cell(Eight, s, to + piece / wide * pitch + (piece % wide) * 8).* = if (good) x[i] else @splat(0);
            }
        }
    };
}

// ── Attention ───────────────────────────────────────────────────────────────

/// Queries, or keys on the way back, that a block makes.
const high = 64;
pub fn attentionBlocks(heads: usize, tokens: usize) usize {
    return heads * ((tokens + high - 1) / high);
}
/// `count` rows of `lanes` numbers from row `first` on; zeros past `tokens`.
inline fn bringRows(comptime count: u32, comptime lanes: u32, t: u32, from: u64, first: u32, tokens: u32, comptime to: u32, s: Shared) void {
    const wide = lanes / 8;
    const pieces = count * wide / threads;
    var x: [pieces]Eight = undefined;
    inline for (range(pieces)) |i| {
        const piece = t + i * threads;
        x[i] = eight(from + 2 * (@as(u64, @min(first + piece / wide, tokens - 1)) * lanes + (piece % wide) * 8));
    }
    inline for (range(pieces)) |i| {
        const piece = t + i * threads;
        cell(Eight, s, to + piece / wide * (lanes + 8) + (piece % wide) * 8).* = if (first + piece / wide < tokens) x[i] else @splat(0);
    }
}
/// The first matrix of a product: 16 of the rows, lanes from step * 16 on.
inline fn rowsOf(comptime lanes: u32, comptime from: u32, t: u32, comptime step: u32, s: Shared) [4]u32 {
    var r: [4]u32 = undefined;
    inline for (range(4)) |i| {
        const h = Hold.a(t % 32, i);
        r[i] = cell(u32, s, from + (t / 32 * 16 + h[0]) * (lanes + 8) + step * 16 + h[1]).*;
    }
    return r;
}
/// The second one: 8 of the rows as its columns.
inline fn columnsOf(comptime lanes: u32, comptime from: u32, lane: u32, comptime n: u32, comptime step: u32, s: Shared) [2]u32 {
    var r: [2]u32 = undefined;
    inline for (range(2)) |i| {
        const h = Hold.b(lane, i);
        r[i] = cell(u32, s, from + (n * 8 + h[1]) * (lanes + 8) + step * 16 + h[0]).*;
    }
    return r;
}
/// The second one: 16 of the rows as they lie, 8 of their lanes.
inline fn lanesOf(comptime lanes: u32, comptime from: u32, lane: u32, comptime n: u32, s: Shared) [2]u32 {
    var r: [2]u32 = undefined;
    inline for (range(2)) |i| {
        const h = Hold.b(lane, i);
        const place = from + h[0] * (lanes + 8) + n * 8 + h[1];
        r[i] = @as(u32, s[place]) | (@as(u32, s[place + lanes + 8]) << 16);
    }
    return r;
}
/// What `rowsOf` gives of all steps, of rows that then make room again.
inline fn holdRows(comptime lanes: u32, t: u32, from: u64, first: u32, tokens: u32, comptime to: u32, s: Shared) [lanes / 16][4]u32 {
    bringRows(high, lanes, t, from, first, tokens, to, s);
    wait();
    var r: [lanes / 16][4]u32 = undefined;
    inline for (range(lanes / 16)) |step| r[step] = rowsOf(lanes, to, t, step, s);
    wait();
    return r;
}
inline fn rounded(x: f32) f32 {
    return kernels.fromBrain(kernels.toBrain(x));
}
inline fn pack(x: f32, y: f32) u32 {
    return @as(u32, kernels.toBrain(x)) | (@as(u32, kernels.toBrain(y)) << 16);
}
const low = -3.0e38;

/// Where the segment of a token starts and ends.
inline fn segmentOf(a: *const Args, token: u32) [2]u32 {
    return if (a.n[4] != 0) .{ 0, a.n[0] } else at([2]u32, a.p[5])[token];
}
/// Mixed values, without writing down who looks at whom. A token sees itself
/// and those before it in its segment, or all others.
/// p: q, k, v [head][token][lanes] in bf16, out f32 [token][head][size], log
/// f32 [head][token]: the log of the sum of each query, for the way back;
/// segments [token]{start, end}.
/// n: tokens, heads, heads that share a head of keys, size of a head, 1 when
/// all see all: then segments are not read; 1 when q and k have a second part
/// behind the first, what bf16 left of them. Large scores need it: they are
/// sums that rounding moves by whole units, and the shares are their powers.
/// f0: factor of the scores.
inline fn attend(comptime lanes: u32, t: u32, group: u32, a: *const Args, s: Shared) void {
    const keys = 32;
    const k_at = high * (lanes + 8);
    const v_at = k_at + keys * (lanes + 8);
    const low_at = v_at + keys * (lanes + 8);
    const fine = a.n[5] != 0;
    const lane = t % 32;
    const n = a.n[0];
    const tiles = (n + high - 1) / high;
    if (group >= tiles * a.n[1]) return;
    const row0 = (group % tiles) * high;
    const head = group / tiles;
    const line = 2 * @as(u64, n) * lanes;
    const from_keys = head / a.n[2] * line;
    const all = a.n[4] != 0;
    const mine = row0 + t / 32 * 16 + lane / 4;
    const start = [2]u32{ segmentOf(a, @min(mine, n - 1))[0], segmentOf(a, @min(mine + 8, n - 1))[0] };
    const end = if (all) n else @min(n, row0 + high);
    var out: [lanes / 8][4]f32 = @splat(@splat(0));
    var most: [2]f32 = .{ low, low };
    var sum: [2]f32 = .{ 0, 0 };

    var rest: [lanes / 16][4]u32 = @splat(@splat(0));
    if (fine) rest = holdRows(lanes, t, a.p[0] + (a.n[1] + head) * line, row0, n, k_at, s);
    bringRows(high, lanes, t, a.p[0] + head * line, row0, n, 0, s);
    var key = segmentOf(a, row0)[0] / 16 * 16;
    while (key < end) : (key += keys) {
        bringRows(keys, lanes, t, a.p[1] + from_keys, key, n, k_at, s);
        bringRows(keys, lanes, t, a.p[2] + from_keys, key, n, v_at, s);
        if (fine) bringRows(keys, lanes, t, a.p[1] + a.n[1] / a.n[2] * line + from_keys, key, n, low_at, s);
        wait();
        var c: [4][4]f32 = @splat(@splat(0));
        inline for (range(lanes / 16)) |step| {
            const q = rowsOf(lanes, 0, t, step, s);
            inline for (range(4)) |m| tensor(q, columnsOf(lanes, k_at, lane, m, step, s), &c[m]);
        }
        if (fine) inline for (range(lanes / 16)) |step| {
            const q = rowsOf(lanes, 0, t, step, s);
            inline for (range(4)) |m| {
                tensor(q, columnsOf(lanes, low_at, lane, m, step, s), &c[m]);
                tensor(rest[step], columnsOf(lanes, k_at, lane, m, step, s), &c[m]);
            }
        };
        var top = most;
        inline for (range(4)) |m| inline for (range(4)) |i| {
            const column = key + m * 8 + Hold.c(lane, i)[1];
            const seen = column >= start[i >> 1] and (all or column <= mine + (i >> 1) * 8) and column < n;
            c[m][i] = if (seen) c[m][i] * a.f[0] else low;
            top[i >> 1] = @max(top[i >> 1], c[m][i]);
        };
        // The threads that know the same queries agree on the largest.
        inline for (range(2)) |q| {
            top[q] = @max(top[q], other(top[q], 1));
            top[q] = @max(top[q], other(top[q], 2));
            const by = kernels.exp(most[q] - top[q]);
            most[q] = top[q];
            sum[q] *= by;
            inline for (range(lanes / 8)) |m| inline for (range(2)) |i| {
                out[m][q * 2 + i] *= by;
            };
        }
        inline for (range(2)) |half| {
            // What a thread has of two results is what it needs of one input.
            var p: [4]u32 = undefined;
            inline for (range(4)) |i| {
                const q = i & 1;
                const from = c[half * 2 + (i >> 1)];
                const x = kernels.exp(from[q * 2] - most[q]);
                const y = kernels.exp(from[q * 2 + 1] - most[q]);
                sum[q] += x + y;
                p[i] = pack(x, y);
            }
            inline for (range(lanes / 8)) |m| tensor(p, lanesOf(lanes, v_at + half * 16 * (lanes + 8), lane, m, s), &out[m]);
        }
        wait();
    }
    inline for (range(2)) |q| {
        sum[q] += other(sum[q], 1);
        sum[q] += other(sum[q], 2);
        const row = mine + q * 8;
        if (row < n) {
            if (lane % 4 == 0) at(f32, a.p[4])[@as(u64, head) * n + row] = most[q] + kernels.log(sum[q]);
            const to = at(f32, a.p[3] + 4 * (@as(u64, row) * a.n[1] + head) * a.n[3]);
            const by = 1 / sum[q];
            inline for (range(lanes / 8)) |m| inline for (range(2)) |i| {
                const l = m * 8 + (lane % 4) * 2 + i;
                if (l < a.n[3]) to[l] = out[m][q * 2 + i] * by;
            };
        }
    }
}

/// The way back of attention. The scores are worked out again piece by piece;
/// with the log of each query's sum known, a piece needs no other.
///   share = exp(score - log), pull on a score = share (dy v - mean)
/// `queries`: a block makes the pulls on 64 queries of a head, going along
/// their keys. `keys`: those on 64 keys and values, going along the queries
/// of all heads that share them.
/// The pulls of a query must add up to nothing. Its mean, made of numbers of
/// 16 bits elsewhere, is a little off, and all keys have that in common: so
/// `queries` takes out what is left over, and puts the mean right for `keys`.
/// p: q, k, v, dy [head][token][lanes] in bf16; about [head][token]{log,
/// mean}; segments; out, second out (keys: dk, dv), f32 [token][head][size].
/// n, f0: as `attend`.
inline fn attendBack(comptime way: enum { queries, keys }, comptime lanes: u32, t: u32, group: u32, a: *const Args, s: Shared) void {
    const part = lanes + 8;
    const x2 = high * part;
    const y1 = 2 * x2;
    const y2 = y1 + 16 * part;
    const y3 = y2 + 16 * part;
    const about_at = y3 + 16 * part;
    const fine = a.n[5] != 0;
    const lane = t % 32;
    const n = a.n[0];
    const heads = if (way == .queries) a.n[1] else a.n[1] / a.n[2];
    const tiles = (n + high - 1) / high;
    if (group >= tiles * heads) return;
    const row0 = (group % tiles) * high;
    const own = group / tiles;
    const line = 2 * @as(u64, n) * lanes;
    const all = a.n[4] != 0;
    const mine = row0 + t / 32 * 16 + lane / 4;
    const segment = [2][2]u32{ segmentOf(a, @min(mine, n - 1)), segmentOf(a, @min(mine + 8, n - 1)) };
    var known: [2][2]f32 = undefined;
    if (way == .queries) inline for (range(2)) |q| {
        known[q] = at([2]f32, a.p[4])[@as(u64, own) * n + @min(mine + q * 8, n - 1)];
    };
    var first: [lanes / 8][4]f32 = @splat(@splat(0));
    // Of `queries`: the mean of the keys that each sees.
    var second: [lanes / 8][4]f32 = @splat(@splat(0));
    // Sums over a query's keys: of the pulls and shares, and of both as they
    // are after rounding.
    var over: [2]f32 = @splat(0);
    var shares: [2]f32 = @splat(0);
    var over16: [2]f32 = @splat(0);
    var shares16: [2]f32 = @splat(0);

    const groups = a.n[1] / a.n[2];
    var rest: [lanes / 16][4]u32 = @splat(@splat(0));
    if (fine) rest = holdRows(lanes, t, a.p[if (way == .queries) 0 else 1] + ((if (way == .queries) a.n[1] else groups) + own) * line, row0, n, x2, s);
    bringRows(high, lanes, t, a.p[if (way == .queries) 0 else 1] + own * line, row0, n, 0, s);
    bringRows(high, lanes, t, a.p[if (way == .queries) 3 else 2] + own * line, row0, n, x2, s);
    var head = if (way == .queries) own else own * a.n[2];
    const last_head = if (way == .queries) own + 1 else head + a.n[2];
    const from = if (all) 0 else if (way == .queries) segmentOf(a, row0)[0] / 16 * 16 else row0;
    const end = if (all) n else if (way == .queries) @min(n, row0 + high) else segmentOf(a, @min(row0 + high, n) - 1)[1];
    while (head < last_head) : (head += 1) {
        const across = if (way == .queries) head / a.n[2] else head;
        var col = from;
        while (col < end) : (col += 16) {
            bringRows(16, lanes, t, a.p[if (way == .queries) 1 else 0] + across * line, col, n, y1, s);
            bringRows(16, lanes, t, a.p[if (way == .queries) 2 else 3] + across * line, col, n, y2, s);
            if (fine) bringRows(16, lanes, t, a.p[if (way == .queries) 1 else 0] + ((if (way == .queries) groups else a.n[1]) + across) * line, col, n, y3, s);
            if (way == .keys and t < 32) cell(f32, s, about_at + t * 2).* = at(f32, a.p[4] + 8 * (@as(u64, head) * n + @min(col + t / 2, n - 1)))[t % 2];
            wait();
            var score: [2][4]f32 = @splat(@splat(0));
            var pull: [2][4]f32 = @splat(@splat(0));
            inline for (range(lanes / 16)) |step| {
                const l1 = rowsOf(lanes, 0, t, step, s);
                const l2 = rowsOf(lanes, x2, t, step, s);
                inline for (range(2)) |m| tensor(l1, columnsOf(lanes, y1, lane, m, step, s), &score[m]);
                inline for (range(2)) |m| tensor(l2, columnsOf(lanes, y2, lane, m, step, s), &pull[m]);
            }
            if (fine) inline for (range(lanes / 16)) |step| {
                const l1 = rowsOf(lanes, 0, t, step, s);
                inline for (range(2)) |m| {
                    tensor(l1, columnsOf(lanes, y3, lane, m, step, s), &score[m]);
                    tensor(rest[step], columnsOf(lanes, y1, lane, m, step, s), &score[m]);
                }
            };
            var d: [4]u32 = undefined;
            var p: [4]u32 = undefined;
            inline for (range(4)) |i| {
                const q = i & 1;
                const m = i >> 1;
                var ds: [2]f32 = undefined;
                var ps: [2]f32 = undefined;
                inline for (range(2)) |j| {
                    const c = m * 8 + (lane % 4) * 2 + j;
                    const row = mine + q * 8;
                    const column = col + c;
                    const seen = row < n and if (way == .queries) column >= segment[q][0] and column < n and (all or column <= row) else column < segment[q][1] and (all or column >= row);
                    const k = if (way == .queries) known[q] else [2]f32{ cell(f32, s, about_at + c * 4).*, cell(f32, s, about_at + c * 4 + 2).* };
                    ps[j] = if (seen) kernels.exp(score[m][q * 2 + j] * a.f[0] - k[0]) else 0;
                    ds[j] = ps[j] * (pull[m][q * 2 + j] - k[1]) * a.f[0];
                    over[q] += ds[j];
                    shares[q] += ps[j];
                    over16[q] += rounded(ds[j]);
                    shares16[q] += rounded(ps[j]);
                }
                d[i] = pack(ds[0], ds[1]);
                p[i] = pack(ps[0], ps[1]);
            }
            inline for (range(lanes / 8)) |m| tensor(d, lanesOf(lanes, y1, lane, m, s), &first[m]);
            if (fine) inline for (range(lanes / 8)) |m| {
                tensor(d, lanesOf(lanes, y3, lane, m, s), &first[m]);
                if (way == .queries) tensor(p, lanesOf(lanes, y3, lane, m, s), &second[m]);
            };
            inline for (range(lanes / 8)) |m| tensor(p, lanesOf(lanes, if (way == .keys) y2 else y1, lane, m, s), &second[m]);
            wait();
        }
    }
    if (way == .queries) inline for (range(2)) |q| {
        inline for (.{ 1, 2 }) |by| {
            over[q] += other(over[q], by);
            shares[q] += other(shares[q], by);
            over16[q] += other(over16[q], by);
            shares16[q] += other(shares16[q], by);
        }
        over[q] /= shares[q];
        over16[q] /= shares16[q];
        const row = mine + q * 8;
        if (row < n and lane % 4 == 0) at([2]f32, a.p[4])[@as(u64, own) * n + row][1] = known[q][1] + over[q] / a.f[0];
    };
    inline for (range(2)) |q| {
        const row = mine + q * 8;
        if (row < n) inline for (range(lanes / 8)) |m| inline for (range(2)) |i| {
            const l = m * 8 + (lane % 4) * 2 + i;
            if (l < a.n[3]) {
                const to = (@as(u64, row) * heads + own) * a.n[3] + l;
                at(f32, a.p[6])[to] = first[m][q * 2 + i] - if (way == .queries) over16[q] * second[m][q * 2 + i] else 0;
                if (way == .keys) at(f32, a.p[7])[to] = second[m][q * 2 + i];
            }
        };
    }
}

// ── Layers with a state ─────────────────────────────────────────────────────

/// The rule of delta.sig. The columns of a head's state do not know of each
/// other, so a block has `still_columns` of them, and all numbers of a key.
pub const still_columns = 32;
pub const still_keys = 128;
/// Tokens between two states that are kept for the way back.
pub const still_chunk = 32;
const still_state = still_keys * still_columns;
// Shared, in 16 bits: the state, the pull on it, key, query, and what the
// columns have.
const pull_at = still_state * 2;
const key_at = pull_at * 2;
const query_at = key_at + still_keys * 2;
const add_at = query_at + still_keys * 2;
const read_at = add_at + still_columns * 2;
const dy_at = read_at + still_columns * 2;
const still_words = dy_at + still_columns * 2;

pub inline fn stillBlocks(heads: usize, value: usize) usize {
    return heads * stillSlices(value);
}
pub inline fn stillSlices(value: usize) usize {
    return (value + still_columns - 1) / still_columns;
}
/// Bytes of the states that `still` marks and `still_back` needs: those at the
/// start of each chunk, and behind them all of one chunk.
pub fn stillBytes(blocks: usize, tokens: usize) usize {
    return blocks * ((tokens + still_chunk - 1) / still_chunk + still_chunk) * still_state * 4;
}
/// Bytes of what `still_back` leaves for the kernels after it: for each block
/// and token the pulls on query and key, and behind them all four times the
/// pulls on g and beta, to be added up.
pub fn stillPulls(blocks: usize, tokens: usize) usize {
    return blocks * tokens * (2 * still_keys + 8) * 4;
}
/// Where a number of the state is, so that 32 threads read 32 banks, both when
/// they have a key's number each and when they go along their columns.
inline fn spot(comptime from: u32, i: u32, j: u32) u32 {
    return from + 2 * (i * still_columns + (i + i / 32 * 8 + j) % still_columns);
}
/// What a block of `still` and `still_back` works on.
const Still = struct {
    n: u32,
    head: u32,
    /// Its first column in the head.
    first: u32,
    value: u32,
    line: u32,
    /// Of the thread: a quarter of a column, and a number of the key.
    column: u32,
    quarter: u32,
    lane: u32,
    mine: bool,
    queries: u64,
    keys: u64,
    values: u64,
    rates: u64,
    segments: u64,

    inline fn init(t: u32, group: u32, a: *const Args) Still {
        const slices = (a.n[3] + still_columns - 1) / still_columns;
        const head = group / slices;
        const key = head * a.n[1] / a.n[2];
        const row = 4 * still_keys * @as(u64, a.n[0]);
        const first = (group % slices) * still_columns;
        const column = t / 32 * 8 + (t % 32) / 4;
        return .{
            .n = a.n[0],
            .head = head,
            .first = first,
            .value = a.n[3],
            .line = a.n[4],
            .column = column,
            .quarter = (t % 4) * 32,
            .lane = t,
            .mine = first + column < a.n[3],
            .queries = a.p[0] + key * row,
            .keys = a.p[0] + (a.n[1] + key) * row,
            .values = a.p[1] + 4 * @as(u64, a.n[5] + head * a.n[3] + first),
            .rates = a.p[2] + 8 * @as(u64, head) * a.n[0],
            .segments = a.p[4],
        };
    }
    inline fn segment(b: *const Still, token: u32) [2]u32 {
        return at([2]u32, b.segments)[token];
    }
    /// The token's query and key for all threads; the thread's own.
    inline fn bring(b: *const Still, token: u32, s: Shared) [2]f32 {
        const from = @as(u64, token) * still_keys + b.lane;
        const own: [2]f32 = .{ at(f32, b.queries)[from], at(f32, b.keys)[from] };
        cell(f32, s, query_at + b.lane * 2).* = own[0];
        cell(f32, s, key_at + b.lane * 2).* = own[1];
        return own;
    }
    inline fn clear(b: *const Still, comptime from: u32, s: Shared) void {
        var j: u32 = 0;
        while (j < still_columns) : (j += 1) cell(f32, s, spot(from, b.lane, j)).* = 0;
    }
    /// The state to the card's memory, or back.
    inline fn keep(b: *const Still, to: u64, s: Shared) void {
        const row = at(f32, to + 4 * still_columns * @as(u64, b.lane));
        var j: u32 = 0;
        while (j < still_columns) : (j += 1) row[j] = cell(f32, s, spot(0, b.lane, j)).*;
    }
    inline fn fetch(b: *const Still, from: u64, s: Shared) void {
        const row = at(f32, from + 4 * still_columns * @as(u64, b.lane));
        var j: u32 = 0;
        while (j < still_columns) : (j += 1) cell(f32, s, spot(0, b.lane, j)).* = row[j];
    }
    inline fn valueAt(b: *const Still, token: u32) f32 {
        return if (b.mine) at(f32, b.values)[@as(u64, token) * b.line + b.column] else 0;
    }
    /// The four threads of a column add up.
    inline fn four(x: f32) f32 {
        const y = x + other(x, 1);
        return y + other(y, 2);
    }
    /// A token goes into the state; what the query then reads of the column.
    inline fn step(b: *const Still, token: u32, s: Shared) f32 {
        const now = at(f32, b.rates + 8 * @as(u64, token));
        const g = now[0];
        var r: f32 = 0;
        var m: u32 = 0;
        while (m < 32) : (m += 1) r += cell(f32, s, key_at + (b.quarter + m) * 2).* * cell(f32, s, spot(0, b.quarter + m, b.column)).*;
        const add = now[1] * (b.valueAt(token) - g * four(r));
        var y: f32 = 0;
        m = 0;
        while (m < 32) : (m += 1) {
            const to = cell(f32, s, spot(0, b.quarter + m, b.column));
            const x = to.* * g + cell(f32, s, key_at + (b.quarter + m) * 2).* * add;
            to.* = x;
            y += x * cell(f32, s, query_at + (b.quarter + m) * 2).*;
        }
        return four(y);
    }
};

/// p: queries and keys of length one [row][token][still_keys], values, {g,
/// beta} [head][token], out [token][head][value], segments, where the states
/// before every `still_chunk`th token go (0: nowhere); all f32.
/// n: tokens, heads of keys, of values, size of a value, line of `values`, its
/// first column.
inline fn still(t: u32, group: u32, a: *const Args, s: Shared) void {
    if (group >= stillBlocks(a.n[2], a.n[3])) return;
    const b: Still = .init(t, group, a);
    const chunks = (b.n + still_chunk - 1) / still_chunk;
    var token: u32 = 0;
    while (token < b.n) : (token += 1) {
        _ = b.bring(token, s);
        if (b.segment(token)[0] == token) b.clear(0, s);
        if (a.p[5] != 0 and token % still_chunk == 0) b.keep(a.p[5] + 4 * still_state * (@as(u64, group) * chunks + token / still_chunk), s);
        wait();
        const y = b.step(token, s);
        if (b.mine and b.quarter == 0) at(f32, a.p[3])[(@as(u64, token) * a.n[2] + b.head) * b.value + b.first + b.column] = y;
        wait();
    }
}
/// Its way back, from the last token to the first; the states of a chunk are
/// worked out again from the one before it.
/// p: queries and keys, values, {g, beta}, dy [token][head][value], segments,
/// states as `still` marked them with room behind, out (`stillPulls`), the
/// pull on `values` in the same places. n: as `still`.
inline fn stillBack(t: u32, group: u32, a: *const Args, s: Shared) void {
    const blocks: u32 = @intCast(stillBlocks(a.n[2], a.n[3]));
    if (group >= blocks) return;
    const b: Still = .init(t, group, a);
    const chunks = (b.n + still_chunk - 1) / still_chunk;
    const marks = a.p[5] + 4 * still_state * @as(u64, group) * chunks;
    const inside = a.p[5] + 4 * still_state * (@as(u64, blocks) * chunks + @as(u64, group) * still_chunk);
    const sums = a.p[6] + 8 * still_keys * @as(u64, blocks) * b.n;
    const dv = a.p[7] + 4 * @as(u64, a.n[5] + b.head * b.value + b.first);
    var chunk = chunks;
    while (chunk > 0) {
        chunk -= 1;
        const first = chunk * still_chunk;
        const count: u32 = @min(still_chunk, b.n - first);
        b.fetch(marks + 4 * still_state * @as(u64, chunk), s);
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            _ = b.bring(first + i, s);
            if (b.segment(first + i)[0] == first + i) b.clear(0, s);
            b.keep(inside + 4 * still_state * @as(u64, i), s);
            wait();
            _ = b.step(first + i, s);
            wait();
        }
        while (i > 0) {
            i -= 1;
            const token = first + i;
            const own = b.bring(token, s);
            b.fetch(inside + 4 * still_state * @as(u64, i), s);
            if (b.segment(token)[1] == token + 1) b.clear(pull_at, s);
            if (t < still_columns) cell(f32, s, dy_at + t * 2).* = if (b.first + t < b.value) at(f32, a.p[3])[(@as(u64, token) * a.n[2] + b.head) * b.value + b.first + t] else 0;
            wait();
            // Along the columns.
            const now = at(f32, b.rates + 8 * @as(u64, token));
            const g = now[0];
            const dy = cell(f32, s, dy_at + b.column * 2).*;
            var r: f32 = 0;
            var de: f32 = 0;
            var m: u32 = 0;
            while (m < 32) : (m += 1) {
                const k = cell(f32, s, key_at + (b.quarter + m) * 2).*;
                const pull = cell(f32, s, spot(pull_at, b.quarter + m, b.column));
                const x = pull.* + cell(f32, s, query_at + (b.quarter + m) * 2).* * dy;
                pull.* = x;
                de += x * k;
                r += k * cell(f32, s, spot(0, b.quarter + m, b.column)).*;
            }
            de = Still.four(de);
            const past = b.valueAt(token) - g * Still.four(r);
            var dbeta: f32 = 0;
            if (b.quarter == 0) {
                dbeta = de * past;
                cell(f32, s, add_at + b.column * 2).* = now[1] * past;
                cell(f32, s, read_at + b.column * 2).* = -now[1] * de;
                if (b.mine) at(f32, dv)[@as(u64, token) * b.line + b.column] = now[1] * de;
            }
            wait();
            // Along the numbers of the key.
            var dq: f32 = 0;
            var dk: f32 = 0;
            var dg: f32 = 0;
            var j: u32 = 0;
            while (j < still_columns) : (j += 1) {
                const was = cell(f32, s, spot(0, t, j)).*;
                const pull = cell(f32, s, spot(pull_at, t, j));
                const add = cell(f32, s, add_at + j * 2).*;
                const dr = cell(f32, s, read_at + j * 2).*;
                dq += (was * g + own[1] * add) * cell(f32, s, dy_at + j * 2).*;
                dk += pull.* * add + was * g * dr;
                const x = pull.* + own[1] * dr;
                dg += x * was;
                pull.* = x * g;
            }
            const to = @as(u64, group) * b.n + token;
            at(f32, a.p[6])[to * 2 * still_keys + t] = dq;
            at(f32, a.p[6])[(to * 2 + 1) * still_keys + t] = dk;
            inline for (.{ 1, 2, 4, 8, 16 }) |by| {
                dg += other(dg, by);
                dbeta += other(dbeta, by);
            }
            if (t % 32 == 0) {
                const sum = at(f32, sums + 32 * to) + t / 32 * 2;
                sum[0] = dg;
                sum[1] = dbeta;
            }
            wait();
        }
    }
}

/// A block for one new token and head: it looks at the tokens before it that
/// are remembered, in two runs of places, and at itself, the last of them.
/// p: q [head][token][lanes], k, v [head][place][lanes] in bf16, out f32
/// [token][head][size], runs [token]{first, count, first, count}, room for
/// the scores of each block.
/// n: tokens, heads, heads that share a head of keys, size of a head, lanes,
/// places, scores of a block. f0: factor of the scores.
inline fn recall(t: u32, group: u32, a: *const Args, s: Shared) void {
    const Four = @Vector(4, u16);
    const lanes = a.n[4];
    const token = group % a.n[0];
    const head = group / a.n[0];
    const runs = at([4]u32, a.p[4])[token];
    const count = runs[1] + runs[3];
    const from = 2 * @as(u64, head / a.n[2]) * a.n[5] * lanes;
    const score = at(f32, a.p[5] + 4 * @as(u64, group) * a.n[6]);
    const q = at(Four, a.p[0] + 2 * (@as(u64, head) * a.n[0] + token) * lanes);
    var most: f32 = low;
    var i = t;
    while (i < count) : (i += threads) {
        const k = at(Four, a.p[1] + from + 2 * @as(u64, placeOf(runs, i)) * lanes);
        var x: f32 = 0;
        for (0..a.n[3] / 4) |l| {
            const one = q[l];
            const two = k[l];
            inline for (range(4)) |j| x += kernels.fromBrain(one[j]) * kernels.fromBrain(two[j]);
        }
        x *= a.f[0];
        score[i] = x;
        most = @max(most, x);
    }
    most = together(.most, most, t, s, 0);
    var sum: f32 = 0;
    i = t;
    while (i < count) : (i += threads) {
        const x = kernels.exp(score[i] - most);
        score[i] = x;
        sum += x;
    }
    sum = together(.sum, sum, t, s, 0);
    if (t >= a.n[3]) return;
    const v = at(u16, a.p[2] + from) + t;
    var out: f32 = 0;
    i = 0;
    // Several at a time are on their way from the memory.
    while (i + 8 <= count) : (i += 8) {
        var x: [8]f32 = undefined;
        inline for (range(8)) |j| x[j] = score[i + j] * kernels.fromBrain(v[@as(u64, placeOf(runs, i + j)) * lanes]);
        inline for (range(8)) |j| out += x[j];
    }
    while (i < count) : (i += 1) out += score[i] * kernels.fromBrain(v[@as(u64, placeOf(runs, i)) * lanes]);
    at(f32, a.p[3])[(@as(u64, token) * a.n[1] + head) * a.n[3] + t] = out / sum;
}
inline fn placeOf(runs: [4]u32, i: u32) u32 {
    return if (i < runs[1]) runs[0] + i else runs[2] + (i - runs[1]);
}

// ── The loss ────────────────────────────────────────────────────────────────

/// A block for each row of scores: its loss, and the pull on the scores.
/// p: scores (f32), the right word of each row, loss, pull (bf16; 0: none),
/// what each row's pull is multiplied by (0: nothing), scores of another
/// model (0: none).
/// n: words, line of all scores. f0: scale, f1: smoothing, f2: how much of the
/// loss is the distance (KL) from the other model.
inline fn wordLoss(t: u32, group: u32, a: *const Args, s: Shared) void {
    const n = a.n[0];
    const Four = @Vector(4, f32);
    const x = at(Four, a.p[0] + 4 * @as(u64, group) * a.n[1]);
    const right = at(u32, a.p[1])[group];
    var top: f32 = low;
    var total: f32 = 0;
    var k = t * 4;
    while (k < n) : (k += threads * 4) {
        const four = x[k / 4];
        inline for (range(4)) |i| if (k + i < n) {
            top = @max(top, four[i]);
            total += four[i];
        };
    }
    top = together(.most, top, t, s, 0);
    if (a.f[1] > 0) total = together(.sum, total, t, s, 0);
    var sum: f32 = 0;
    k = t * 4;
    while (k < n) : (k += threads * 4) {
        const four = x[k / 4];
        inline for (range(4)) |i| if (k + i < n) {
            sum += kernels.exp(four[i] - top);
        };
    }
    sum = together(.sum, sum, t, s, 0);
    const even = 1 / @as(f32, @floatFromInt(n));
    const all = kernels.log(sum) + top;
    const y = at(Four, (if (a.p[5] != 0) a.p[5] else a.p[0]) + 4 * @as(u64, group) * a.n[1]);
    const share = if (a.p[5] != 0) a.f[2] else 0;
    var peak: f32 = low;
    var others: f32 = 0;
    var far: f32 = 0;
    if (a.p[5] != 0) {
        k = t * 4;
        while (k < n) : (k += threads * 4) {
            const four = y[k / 4];
            inline for (range(4)) |i| if (k + i < n) {
                peak = @max(peak, four[i]);
            };
        }
        peak = together(.most, peak, t, s, 0);
        k = t * 4;
        while (k < n) : (k += threads * 4) {
            const four = y[k / 4];
            inline for (range(4)) |i| if (k + i < n) {
                others += kernels.exp(four[i] - peak);
            };
        }
        others = together(.sum, others, t, s, 0);
        const theirs = kernels.log(others) + peak;
        k = t * 4;
        while (k < n) : (k += threads * 4) {
            const four = y[k / 4];
            const own = x[k / 4];
            inline for (range(4)) |i| if (k + i < n) {
                far += kernels.exp(four[i] - peak) / others * ((four[i] - theirs) - (own[i] - all));
            };
        }
        far = together(.sum, far, t, s, 0);
    }
    if (t == 0) {
        const miss = all - at(f32, a.p[0] + 4 * @as(u64, group) * a.n[1])[right];
        at(f32, a.p[2])[group] = (1 - share) * (if (a.f[1] > 0) (1 - a.f[1]) * miss + a.f[1] * (all - total * even) else miss) + share * far;
    }
    if (a.p[3] == 0) return;
    const by = 1 / sum;
    const scale = a.f[0] * if (a.p[4] != 0) at(f32, a.p[4])[group] else 1;
    const to = at(@Vector(4, u16), a.p[3] + 2 * @as(u64, group) * a.n[1]);
    k = t * 4;
    while (k < a.n[1]) : (k += threads * 4) {
        const four = x[k / 4];
        const theirs = if (a.p[5] != 0) y[k / 4] else @as(Four, @splat(0));
        var d: @Vector(4, u16) = @splat(0);
        inline for (range(4)) |i| if (k + i < n) {
            var goal = a.f[1] * even + if (k + i == right) 1 - a.f[1] else 0;
            if (a.p[5] != 0) goal = (1 - share) * goal + share * kernels.exp(theirs[i] - peak) / others;
            d[i] = kernels.toBrain((kernels.exp(four[i] - top) * by - goal) * scale);
        };
        to[k / 4] = d;
    }
}

/// A block for each row of scores: a word drawn by its chance.
/// p: scores (f32), key of each row (two halves), the words. n: words, line.
/// f0: one over the temperature.
inline fn choose(t: u32, group: u32, a: *const Args, s: Shared) void {
    const x = at(f32, a.p[0] + 4 * @as(u64, group) * a.n[1]);
    const halves = at([2]u32, a.p[1])[group];
    const key = kernels.whole(halves[0], halves[1]);
    var best: f32 = low;
    var word: u32 = 0;
    var k = t;
    while (k < a.n[0]) : (k += threads) {
        const y = x[k] * a.f[0] + kernels.luck(key, k);
        if (y > best) {
            best = y;
            word = k;
        }
    }
    const top = together(.most, best, t, s, 0);
    // Of equal ones the first.
    const first = together(.most, if (best == top) -@as(f32, @floatFromInt(word)) else low, t, s, 0);
    if (t == 0) at(u32, a.p[2])[group] = @intFromFloat(-first);
}

// ── The optimizer in 8 bits ─────────────────────────────────────────────────

inline fn direction(c: u32) f32 {
    return codes.direction(@intCast(c));
}
inline fn size(c: u32) f32 {
    return codes.size(@intCast(c));
}
/// A step of AdamW or Lion for 256 numbers, as optimizer.sig makes it, or
/// kernels.moment for Muon. Only AdamW has v.
/// p: w, g, m, v, scales of m, of v. n: numbers, key (low, high).
/// f: as kernels.adam.
inline fn inEight(comptime way: enum { adam, lion, muon }, t: u32, group: u32, a: *const Args, s: Shared) void {
    var m: [2]f32 = .{ 0, 0 };
    var v: [2]f32 = .{ 0, 0 };
    const first = group * codes.block + t;
    const ms = &at(f32, a.p[4])[group];
    const vs = &at(f32, a.p[5])[group];
    inline for (range(2)) |i| {
        const k = first + i * threads;
        if (k < a.n[0]) {
            m[i] = codes.direction(at(i8, a.p[2])[k]) * ms.*;
            if (way == .adam) v[i] = codes.size(at(u8, a.p[3])[k]) * vs.*;
            const w = &at(f32, a.p[0])[k];
            const g = &at(f32, a.p[1])[k];
            switch (way) {
                .adam => kernels.adamOne(w, g.*, a, &m[i], &v[i]),
                .lion => kernels.lionOne(w, g.*, a, &m[i]),
                .muon => kernels.momentOne(g, a, &m[i]),
            }
        }
    }
    const m_top = codes.above(together(.most, @max(@abs(m[0]), @abs(m[1])), t, s, 0));
    const v_top = if (way != .adam) 1 else codes.above(together(.most, @max(v[0], v[1]), t, s, 0));
    if (t == 0) {
        ms.* = m_top;
        if (way == .adam) vs.* = v_top;
    }
    inline for (range(2)) |i| {
        const k = first + i * threads;
        if (k < a.n[0]) {
            const chance = random.mix(a.n[1] | (@as(u64, a.n[2]) << 32), k);
            const c: i8 = @intCast(codes.pick(@abs(m[i]) / m_top, 127, direction, @truncate(chance)));
            at(i8, a.p[2])[k] = if (m[i] < 0) -c else c;
            if (way == .adam) at(u8, a.p[3])[k] = @intCast(codes.pick(v[i] / v_top, 255, size, @truncate(chance >> 32)));
        }
    }
}
