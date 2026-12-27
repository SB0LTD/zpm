//! Products of matrices and attention on the card's tensor cores, in Sig.
//!
//! These two kernels are made of threads that work together: a block of 128
//! threads keeps a tile of the result in its registers and goes along the
//! inner side, bringing in the next piece of both matrices at a time. The
//! tensor cores' own instruction (PTX `mma.sync` m16n8k16) belongs to 32
//! threads at once; which thread holds which numbers is laid down in the PTX
//! manual and written out in `Hold`.
//!
//! What a thread does between two waits is a function that also runs on the
//! processor: the tests play 128 threads one after the other through them.
const builtin = @import("builtin");
const kernels = @import("kernels.sig");
const card = builtin.cpu.arch == .nvptx64;
const Args = kernels.Args;

pub const threads = 128;

/// Memory that the threads of a block share.
pub const Shared = if (card) [*]addrspace(.shared) u16 else [*]u16;
const SharedPair = if (card) *addrspace(.shared) const u32 else *const u32;

/// Which numbers of a 16x16, 16x8 and 16x8 matrix a thread of 32 holds.
pub const Hold = struct {
    /// a[row][k], for the i-th register: two values, at k and k + 1.
    pub inline fn a(lane: u32, i: u32) [2]u32 {
        return .{ lane / 4 + (i & 1) * 8, lane % 4 * 2 + (i >> 1) * 8 };
    }
    /// b[k][column]: two values, at k and k + 1.
    pub inline fn b(lane: u32, i: u32) [2]u32 {
        return .{ lane % 4 * 2 + i * 8, lane / 4 };
    }
    /// c[row][column], one value for each register.
    pub inline fn c(lane: u32, i: u32) [2]u32 {
        return .{ lane / 4 + (i >> 1) * 8, lane % 4 * 2 + (i & 1) };
    }
};

inline fn pair(s: Shared, i: u32) u32 {
    return @as(SharedPair, @ptrCast(@alignCast(s + i))).*;
}

/// Eight numbers from the card's memory at once.
const Eight = @Vector(4, u32);
inline fn eight(address: u64) Eight {
    const P = if (card) *addrspace(.global) const Eight else *const Eight;
    return @as(P, @ptrFromInt(address)).*;
}
/// What was read, or zeros. All pieces are read before the first is used and
/// without a branch, so that the card fetches them side by side.
inline fn only(inside: bool, x: Eight) Eight {
    return if (inside) x else @splat(0);
}
inline fn putEight(s: Shared, i: u32, x: Eight) void {
    const P = if (card) *addrspace(.shared) Eight else *Eight;
    @as(P, @ptrCast(@alignCast(s + i))).* = x;
}

/// out[row][column] = sum of x[row][k] * w[column][k], both of the same half
/// kind. p: x, w, out. n: inner size (a multiple of 16), columns, rows,
/// length of an x row, a w row, an out row, how many blocks one below the
/// other follow each other. Lengths are multiples of 8.
/// A block makes `side` rows and columns. Blocks that run at the same time
/// should need the same rows of w: these then come from the card's memory
/// once, and x of a few blocks stays in its cache.
pub const Product = struct {
    pub const side = 128;
    pub const depth = 64;
    /// Rows lie a little apart, so that the threads of a warp read from
    /// different banks.
    pub const pitch = depth + 8;
    pub const words = 2 * side * pitch;
    pub const Sums = [4][8][4]f32;

    pub fn blocks(a: Args) u32 {
        return ((a.n[1] + side - 1) / side) * ((a.n[2] + side - 1) / side);
    }
    inline fn first(group: u32, a: Args) [2]u32 {
        const across = (a.n[1] + side - 1) / side;
        const down = (a.n[2] + side - 1) / side;
        const band = group / (across * a.n[6]);
        const inside = group - band * across * a.n[6];
        const high = @min(a.n[6], down - band * a.n[6]);
        return .{ (band * a.n[6] + inside % high) * side, inside / high * side };
    }

    /// Brings in values from `k` on. A thread takes 16 pieces of eight.
    pub inline fn bring(t: u32, group: u32, a: Args, k: u32, s: Shared) void {
        const from = first(group, a);
        var x: [8]Eight = undefined;
        var w: [8]Eight = undefined;
        inline for (0..8) |i| {
            const piece = t + @as(u32, i) * threads;
            const at = @min(k + piece % 8 * 8, a.n[0] - 8);
            x[i] = eight(a.p[0] + 2 * (@as(u64, @min(from[0] + piece / 8, a.n[2] - 1)) * a.n[3] + at));
            w[i] = eight(a.p[1] + 2 * (@as(u64, @min(from[1] + piece / 8, a.n[1] - 1)) * a.n[4] + at));
        }
        inline for (0..8) |i| {
            const piece = t + @as(u32, i) * threads;
            const row = piece / 8;
            const inside = k + piece % 8 * 8 < a.n[0];
            const to = row * pitch + piece % 8 * 8;
            putEight(s, to, only(inside and from[0] + row < a.n[2], x[i]));
            putEight(s, side * pitch + to, only(inside and from[1] + row < a.n[1], w[i]));
        }
    }
    /// A warp makes 64 rows and 64 columns: 4 times 16, 8 times 8.
    pub inline fn left(t: u32, comptime m: u32, k: u32, s: Shared) [4]u32 {
        var r: [4]u32 = undefined;
        inline for (0..4) |i| {
            const h = Hold.a(t % 32, i);
            r[i] = pair(s, (t / 64 * 64 + @as(u32, m) * 16 + h[0]) * pitch + k + h[1]);
        }
        return r;
    }
    pub inline fn right(t: u32, comptime n: u32, k: u32, s: Shared) [2]u32 {
        var r: [2]u32 = undefined;
        inline for (0..2) |i| {
            const h = Hold.b(t % 32, i);
            r[i] = pair(s, side * pitch + (t / 32 % 2 * 64 + @as(u32, n) * 8 + h[1]) * pitch + k + h[0]);
        }
        return r;
    }
    pub inline fn leave(t: u32, group: u32, a: Args, c: *const Sums) void {
        const from = first(group, a);
        inline for (0..4) |m| inline for (0..8) |n| inline for (0..4) |i| {
            const h = Hold.c(t % 32, i);
            const row = from[0] + t / 64 * 64 + @as(u32, m) * 16 + h[0];
            const column = from[1] + t / 32 % 2 * 64 + @as(u32, n) * 8 + h[1];
            if (row < a.n[2] and column < a.n[1]) kernels.at(f32, a.p[2] + 4 * (@as(u64, row) * a.n[5] + column))[0] = c[m][n][i];
        };
    }
};

/// Attention from queries, keys and values to the mixed values, without
/// writing down who looks at whom.
/// p: q, k, v: [head][token][lanes] in a half kind; out: f32
/// [query][heads * lanes].
/// n: queries, keys, lanes (a multiple of 128), heads, query heads that share
///    a head of keys, length of an out row, 1 if a query sees only keys up to
///    its own place. f0: factor of the scores.
/// A block makes 128 lanes for 64 queries of one head.
pub const Attention = struct {
    pub const queries = 64;
    pub const keys = 32;
    pub const part = 128;
    pub const pitch = part + 8;
    pub const v_pitch = keys + 8;
    pub const words = (queries + keys) * pitch + part * v_pitch;
    const k_start = queries * pitch;
    const v_start = k_start + keys * pitch;

    pub const Scores = [4][4]f32;
    pub const State = struct {
        out: [16][4]f32 = @splat(@splat(0)),
        /// For the two queries a thread knows of.
        most: [2]f32 = .{ -3.0e38, -3.0e38 },
        sum: [2]f32 = .{ 0, 0 },
    };

    pub fn blocks(a: Args) u32 {
        return a.n[3] * (a.n[2] / part) * ((a.n[0] + queries - 1) / queries);
    }
    const Where = struct { head: u32, part: u32, query: u32 };
    inline fn where(group: u32, a: Args) Where {
        const tiles = (a.n[0] + queries - 1) / queries;
        const parts = a.n[2] / part;
        return .{ .query = group % tiles * queries, .part = group / tiles % parts, .head = group / tiles / parts };
    }

    /// Queries: lanes from `lane` on.
    pub inline fn bringQueries(t: u32, group: u32, a: Args, lane: u32, s: Shared) void {
        const w = where(group, a);
        const from = a.p[0] + 2 * (@as(u64, w.head) * a.n[0] * a.n[2] + lane);
        var q: [8]Eight = undefined;
        inline for (0..8) |i| {
            const piece = t + @as(u32, i) * threads;
            q[i] = eight(from + 2 * (@as(u64, @min(w.query + piece / 16, a.n[0] - 1)) * a.n[2] + piece % 16 * 8));
        }
        inline for (0..8) |i| {
            const piece = t + @as(u32, i) * threads;
            const row = piece / 16;
            putEight(s, row * pitch + piece % 16 * 8, only(w.query + row < a.n[0], q[i]));
        }
    }
    /// Keys, lanes from `lane` on; with `values` the values, turned:
    /// [lane][key].
    pub inline fn bringKeys(t: u32, group: u32, a: Args, key: u32, lane: u32, values: bool, s: Shared) void {
        const w = where(group, a);
        const start = @as(u64, w.head / a.n[4]) * a.n[1] * a.n[2];
        var k: [4]Eight = undefined;
        var v: [4]Eight = undefined;
        inline for (0..4) |i| {
            const piece = t + @as(u32, i) * threads;
            const from = start + @as(u64, @min(key + piece / 16, a.n[1] - 1)) * a.n[2] + piece % 16 * 8;
            k[i] = eight(a.p[1] + 2 * (from + lane));
            v[i] = eight(a.p[2] + 2 * (from + w.part * part));
        }
        inline for (0..4) |i| {
            const piece = t + @as(u32, i) * threads;
            const row = piece / 16;
            const inside = key + row < a.n[1];
            putEight(s, k_start + row * pitch + piece % 16 * 8, only(inside, k[i]));
            const x = only(inside, v[i]);
            if (values) inline for (0..8) |j| {
                s[v_start + (piece % 16 * 8 + @as(u32, j)) * v_pitch + row] = @truncate(x[j / 2] >> (j % 2 * 16));
            };
        }
    }
    pub inline fn query(t: u32, lane: u32, s: Shared) [4]u32 {
        var r: [4]u32 = undefined;
        inline for (0..4) |i| {
            const h = Hold.a(t % 32, i);
            r[i] = pair(s, (t / 32 * 16 + h[0]) * pitch + lane + h[1]);
        }
        return r;
    }
    pub inline fn keyOf(t: u32, comptime n: u32, lane: u32, s: Shared) [2]u32 {
        var r: [2]u32 = undefined;
        inline for (0..2) |i| {
            const h = Hold.b(t % 32, i);
            r[i] = pair(s, k_start + (@as(u32, n) * 8 + h[1]) * pitch + lane + h[0]);
        }
        return r;
    }
    pub inline fn valueOf(t: u32, comptime n: u32, comptime half: u32, s: Shared) [2]u32 {
        var r: [2]u32 = undefined;
        inline for (0..2) |i| {
            const h = Hold.b(t % 32, i);
            r[i] = pair(s, v_start + (@as(u32, n) * 8 + h[1]) * v_pitch + @as(u32, half) * 16 + h[0]);
        }
        return r;
    }
    /// The largest score this thread has for its two queries.
    pub inline fn peak(t: u32, group: u32, a: Args, key: u32, c: *Scores) [2]f32 {
        const w = where(group, a);
        var m: [2]f32 = .{ -3.0e38, -3.0e38 };
        inline for (0..4) |n| inline for (0..4) |i| {
            const h = Hold.c(t % 32, i);
            const column = key + @as(u32, n) * 8 + h[1];
            const seen = column < a.n[1] and (a.n[6] == 0 or column <= w.query + t / 32 * 16 + h[0]);
            c[n][i] = if (seen) c[n][i] * a.f[0] else -3.0e38;
            m[i >> 1] = @max(m[i >> 1], c[n][i]);
        };
        return m;
    }
    /// Scores to shares, as the first matrix of the second product: the
    /// numbers a thread holds of two results are those it needs of one input.
    /// `m`: the largest score of its queries in this piece.
    pub inline fn shares(st: *State, m: [2]f32, c: *const Scores, comptime brain: bool) [2][4]u32 {
        var scale: [2]f32 = undefined;
        inline for (0..2) |q| {
            const most = @max(st.most[q], m[q]);
            scale[q] = kernels.exp(st.most[q] - most);
            st.most[q] = most;
            st.sum[q] *= scale[q];
        }
        inline for (0..16) |n| inline for (0..4) |i| {
            st.out[n][i] *= scale[i >> 1];
        };
        var r: [2][4]u32 = undefined;
        inline for (0..2) |half| inline for (0..4) |i| {
            // Register i of a: queries i & 1, keys from (i >> 1) * 8 on.
            const q = i & 1;
            const from = c[half * 2 + (i >> 1)];
            const x = kernels.exp(from[q * 2] - st.most[q]);
            const y = kernels.exp(from[q * 2 + 1] - st.most[q]);
            st.sum[q] += x + y;
            r[half][i] = @as(u32, kernels.narrowed(brain, x)) | @as(u32, kernels.narrowed(brain, y)) << 16;
        };
        return r;
    }
    /// `whole`: the sums over all threads that know the same query.
    pub inline fn leave(t: u32, group: u32, a: Args, st: *const State, whole: [2]f32) void {
        const w = where(group, a);
        inline for (0..2) |q| {
            const row = w.query + t / 32 * 16 + t % 32 / 4 + @as(u32, q) * 8;
            if (row < a.n[0]) {
                const by = 1 / whole[q];
                const out = kernels.at(f32, a.p[3] + 4 * (@as(u64, row) * a.n[5] + (w.head * a.n[2] + w.part * part)));
                inline for (0..16) |n| inline for (0..2) |i| {
                    out[n * 8 + t % 4 * 2 + i] = st.out[n][q * 2 + i] * by;
                };
            }
        }
    }
};

// ── On the card ─────────────────────────────────────────────────────────────

inline fn wait() void {
    asm volatile ("bar.sync 0;"
        ::: .{ .memory = true });
}
/// The value of the thread whose number differs in the bits of `by`.
inline fn other(x: f32, comptime by: u32) f32 {
    return @bitCast(asm volatile ("shfl.sync.bfly.b32 %[r], %[x], %[by], 31, -1;"
        : [r] "=r" (-> u32),
        : [x] "r" (@as(u32, @bitCast(x))),
          [by] "n" (by),
    ));
}
/// c += a . b on 32 threads.
inline fn tensor(comptime brain: bool, a: [4]u32, b: [2]u32, c: *[4]f32) void {
    const kind = if (brain) "bf16" else "f16";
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

pub inline fn product(comptime brain: bool, t: u32, group: u32, a: Args, s: Shared) void {
    @setEvalBranchQuota(100_000);
    const P = Product;
    if (group >= P.blocks(a)) return;
    var c: P.Sums = @splat(@splat(@splat(0)));
    var k: u32 = 0;
    while (k < a.n[0]) : (k += P.depth) {
        P.bring(t, group, a, k, s);
        wait();
        inline for (0..P.depth / 16) |step| {
            var l: [4][4]u32 = undefined;
            var r: [8][2]u32 = undefined;
            inline for (0..4) |m| l[m] = P.left(t, m, step * 16, s);
            inline for (0..8) |n| r[n] = P.right(t, n, step * 16, s);
            inline for (0..4) |m| inline for (0..8) |n| tensor(brain, l[m], r[n], &c[m][n]);
        }
        wait();
    }
    P.leave(t, group, a, &c);
}

pub inline fn attention(comptime brain: bool, t: u32, group: u32, a: Args, s: Shared) void {
    @setEvalBranchQuota(100_000);
    const A = Attention;
    if (group >= A.blocks(a)) return;
    var st: A.State = .{};
    A.bringQueries(t, group, a, 0, s);
    var key: u32 = 0;
    while (key < a.n[1]) : (key += A.keys) {
        var c: A.Scores = @splat(@splat(0));
        var lane: u32 = 0;
        while (lane < a.n[2]) : (lane += A.part) {
            if (a.n[2] != A.part) A.bringQueries(t, group, a, lane, s);
            A.bringKeys(t, group, a, key, lane, lane == 0, s);
            wait();
            inline for (0..A.part / 16) |step| {
                const q = A.query(t, step * 16, s);
                inline for (0..4) |n| tensor(brain, q, A.keyOf(t, n, step * 16, s), &c[n]);
            }
            if (lane + A.part < a.n[2]) wait();
        }
        var m = A.peak(t, group, a, key, &c);
        inline for (0..2) |q| {
            m[q] = @max(m[q], other(m[q], 1));
            m[q] = @max(m[q], other(m[q], 2));
        }
        const p = A.shares(&st, m, &c, brain);
        inline for (0..2) |half| inline for (0..16) |n| tensor(brain, p[half], A.valueOf(t, n, half, s), &st.out[n]);
        wait();
    }
    var whole = st.sum;
    inline for (0..2) |q| {
        whole[q] += other(whole[q], 1);
        whole[q] += other(whole[q], 2);
    }
    A.leave(t, group, a, &st, whole);
}
