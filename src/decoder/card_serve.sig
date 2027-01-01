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
    /// One of those words, drawn by these shares, when a seed was given. There
    /// is none when `mass` is 0.
    drawn: u32 = 0,
    ends: [most_ends]f32 = @splat(0),
    ids: [tops]u32 = @splat(0),
    values: [tops]f32 = @splat(0),
};
/// Rows that a block of a `Tile` makes: the smallest that holds what is left
/// is taken, and as many of the largest as more of them need.
pub const tiles = [_]u32{ 8, 16, 32, 64, 128 };
/// Columns of a block of a `Tile`.
pub const tile_columns = 128;
/// The same of a `Whole`, and how many of its places there may be.
pub const whole_columns = 64;
pub const most_places = 1 << 16;
/// Added to a small number it leaves this as a whole one in the lowest bits.
const lift: f32 = 12582912;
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

/// Four halves from number `one` on, and four from `two` on.
inline fn putHalves(to: u64, one: u32, two: u32, y: *const [8]f32) void {
    at(@Vector(2, u32), to + 2 * @as(u64, one))[0] = .{ k.toHalf(y[0]) | (k.toHalf(y[1]) << 16), k.toHalf(y[2]) | (k.toHalf(y[3]) << 16) };
    at(@Vector(2, u32), to + 2 * @as(u64, two))[0] = .{ k.toHalf(y[4]) | (k.toHalf(y[5]) << 16), k.toHalf(y[6]) | (k.toHalf(y[7]) << 16) };
}
pub const list = struct {
    /// `turn` of card_kernels.sig where all pairs turn, or none: an item is four
    /// pairs. p and n as there.
    pub fn turn_eight(i: u32, a: Args) void {
        const Four = @Vector(4, f32);
        const parts = a.n[0] / 8;
        const part = i % parts;
        const head = (i / parts) % a.n[1];
        const row = i / parts / a.n[1];
        // The ones and the others of the pairs beside each other, or in halves.
        const apart = a.n[3] == 0 and a.n[7] != 0;
        const one: u32 = if (apart) part * 4 else part * 8;
        const two: u32 = if (apart) one + a.n[0] / 2 else one + 4;
        const from = 4 * (@as(u64, row) * a.n[2] + head * a.n[0]);
        const to = 2 * (if (a.p[5] == 0) @as(u64, head) * a.n[4] + row else k.placeOf(a.p[5], row, a.n[5], head, a.n[4])) * a.n[6];
        const x = at(f32, a.p[0] + from);
        const first = at(Four, @intFromPtr(x + one))[0];
        const second = at(Four, @intFromPtr(x + two))[0];
        var t: [2]Four = @splat(.{ 1, 0, 1, 0 });
        if (a.n[7] != 0) inline for (UpTo(2).all) |j| {
            t[j] = at(Four, a.p[2] + 8 * (@as(u64, row) * a.n[7] + part * 4))[j];
        };
        var y: [8]f32 = undefined;
        inline for (UpTo(4).all) |j| {
            const c = t[j / 2][(j % 2) * 2];
            const s = t[j / 2][(j % 2) * 2 + 1];
            if (apart) {
                y[j] = first[j] * c - second[j] * s;
                y[4 + j] = first[j] * s + second[j] * c;
            } else {
                const pair = if (j < 2) first else second;
                y[j * 2] = pair[(j % 2) * 2] * c - pair[(j % 2) * 2 + 1] * s;
                y[j * 2 + 1] = pair[(j % 2) * 2] * s + pair[(j % 2) * 2 + 1] * c;
            }
        }
        putHalves(a.p[1] + to, one, two, &y);
        if (a.p[3] == 0) return;
        const v = at(f32, a.p[3] + from);
        const lower = at(Four, @intFromPtr(v + one))[0];
        const upper = at(Four, @intFromPtr(v + two))[0];
        inline for (UpTo(4).all) |j| {
            y[j] = lower[j];
            y[4 + j] = upper[j];
        }
        putHalves(a.p[4] + to, one, two, &y);
    }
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

    /// Makes 32 numbers of x (bf16) bytes for `Whole`; an item is so many of a
    /// row. p: x, out: 32 bytes, their scale, the sums of both halves and of
    /// all. n: inner size, length of a line of x.
    pub fn narrow(i: u32, a: Args) void {
        const units = a.n[0] / 32;
        const from = a.p[0] + 2 * (@as(u64, i / units) * a.n[1] + (i % units) * 32);
        var y: [32]f32 = undefined;
        var most: f32 = 1e-30;
        inline for (UpTo(4).all) |j| {
            const eight = k.eight(from + 16 * j);
            inline for (UpTo(4).all) |l| {
                y[j * 8 + l * 2] = k.brain(eight[l] & 0xffff);
                y[j * 8 + l * 2 + 1] = @bitCast(eight[l] & 0xffff0000);
            }
        }
        inline for (UpTo(32).all) |j| most = @max(most, @abs(y[j]));
        const by = 127 / most;
        const scale = most / 127;
        var sums: [2]f32 = @splat(0);
        var word: [8]u32 = @splat(0);
        inline for (UpTo(32).all) |j| {
            const up = @mulAdd(f32, y[j], by, lift);
            sums[j / 16] += up - lift;
            word[j / 4] |= (@as(u32, @bitCast(up)) & 255) << ((j % 4) * 8);
        }
        const to = a.p[1] + 48 * @as(u64, i);
        at(Eight, to)[0] = .{ word[0], word[1], word[2], word[3] };
        at(Eight, to + 16)[0] = .{ word[4], word[5], word[6], word[7] };
        at(@Vector(4, f32), to + 32)[0] = .{ scale, sums[0] * scale, sums[1] * scale, (sums[0] + sums[1]) * scale };
    }

    /// Adds the spans of a `Tile` together. An item is a number of a row; p
    /// and n as there.
    pub fn gather(i: u32, a: Args) void {
        const row = i / a.n[1];
        const x = i % a.n[1];
        var sum: f32 = if (a.p[2] != 0) at(f32, a.p[2])[x] else 0;
        const from = a.p[5] + 4 * @as(u64, i);
        const each = 4 * @as(u64, a.n[2]) * a.n[1];
        var span: u32 = 0;
        while (span < a.n[7]) : (span += 1) sum += at(f32, from + span * each)[0];
        at(f32, a.p[3] + 4 * (@as(u64, row) * a.n[5] + x))[0] = sum;
    }
};
pub const Kernel = std.meta.DeclEnum(list);

/// A result of a block of a `Tile`: to its place, or for `gather`.
inline fn leave(a: Args, span: u32, y: u32, x: u32, value: f32) void {
    if (y >= a.n[2] or x >= a.n[1]) return;
    if (a.n[7] == 1) {
        const add = if (a.p[2] != 0) at(f32, a.p[2])[x] else 0;
        at(f32, a.p[3] + 4 * (@as(u64, y) * a.n[5] + x))[0] = value + add;
    } else at(f32, a.p[5] + 4 * ((@as(u64, span) * a.n[2] + y) * a.n[1] + x))[0] = value;
}
/// All that this thread wrote is seen before what it writes next.
inline fn before() void {
    asm volatile ("fence.acq_rel.gpu;" ::: .{ .memory = true });
}
/// Counts one up; returns what was there.
inline fn countUp(address: u64) u32 {
    return asm volatile ("atom.global.add.u32 %[r], [%[a]], 1;"
        : [r] "=r" (-> u32),
        : [a] "l" (address),
        : .{ .memory = true });
}
/// The product of 16 lines of bytes with 8, `n` * 8 deep, on the tensor cores:
/// `lift` and its sums, as f32.
inline fn wholes(comptime kinds: []const u8, comptime n: u32, a: [n]u32, b: [n / 2]u32) [4]u32 {
    var r0: u32 = undefined;
    var r1: u32 = undefined;
    var r2: u32 = undefined;
    var r3: u32 = undefined;
    if (n == 4) {
        asm volatile ("mma.sync.aligned.m16n8k32.row.col.s32." ++ kinds ++ ".s32 {%[r0],%[r1],%[r2],%[r3]}, {%[a0],%[a1],%[a2],%[a3]}, {%[b0],%[b1]}, {%[z],%[z],%[z],%[z]};"
            : [r0] "=r" (r0),
              [r1] "=r" (r1),
              [r2] "=r" (r2),
              [r3] "=r" (r3),
            : [a0] "r" (a[0]),
              [a1] "r" (a[1]),
              [a2] "r" (a[2]),
              [a3] "r" (a[3]),
              [b0] "r" (b[0]),
              [b1] "r" (b[1]),
              [z] "r" (@as(u32, @bitCast(lift))),
        );
    } else {
        asm volatile ("mma.sync.aligned.m16n8k16.row.col.s32." ++ kinds ++ ".s32 {%[r0],%[r1],%[r2],%[r3]}, {%[a0],%[a1]}, {%[b0]}, {%[z],%[z],%[z],%[z]};"
            : [r0] "=r" (r0),
              [r1] "=r" (r1),
              [r2] "=r" (r2),
              [r3] "=r" (r3),
            : [a0] "r" (a[0]),
              [a1] "r" (a[1]),
              [b0] "r" (b[0]),
              [z] "r" (@as(u32, @bitCast(lift))),
        );
    }
    return .{ r0, r1, r2, r3 };
}

/// `wholes` 32 deep for bytes with and without a sign; adds to `c`.
inline fn wholesTo(a: [4]u32, b: [2]u32, c: *[4]u32) void {
    var r0: u32 = undefined;
    var r1: u32 = undefined;
    var r2: u32 = undefined;
    var r3: u32 = undefined;
    asm volatile ("mma.sync.aligned.m16n8k32.row.col.s32.s8.u8.s32 {%[r0],%[r1],%[r2],%[r3]}, {%[a0],%[a1],%[a2],%[a3]}, {%[b0],%[b1]}, {%[c0],%[c1],%[c2],%[c3]};"
        : [r0] "=r" (r0),
          [r1] "=r" (r1),
          [r2] "=r" (r2),
          [r3] "=r" (r3),
        : [a0] "r" (a[0]),
          [a1] "r" (a[1]),
          [a2] "r" (a[2]),
          [a3] "r" (a[3]),
          [b0] "r" (b[0]),
          [b1] "r" (b[1]),
          [c0] "r" (c[0]),
          [c1] "r" (c[1]),
          [c2] "r" (c[2]),
          [c3] "r" (c[3]),
    );
    c.* = .{ r0, r1, r2, r3 };
}
/// Has `n` bytes of the card's memory brought to the block's own, and does not
/// wait; no register holds them on the way.
pub inline fn copy(comptime n: u32, to: anytype, from: u64) void {
    asm volatile (std.fmt.comptimePrint("cp.async.{s}.shared.global [%[to]], [%[from]], {d};", .{ if (n == 16) "cg" else "ca", n })
        :
        : [to] "l" (@intFromPtr(to)),
          [from] "l" (from),
        : .{ .memory = true });
}
/// Four pieces of 8 lines with 8 halves each, as the tensor cores want them:
/// each of the first 8 threads names a line of the first, and so on. `turned`:
/// the lines are the inner side.
inline fn gather(comptime turned: bool, from: anytype) [4]u32 {
    var r0: u32 = undefined;
    var r1: u32 = undefined;
    var r2: u32 = undefined;
    var r3: u32 = undefined;
    asm volatile ("ldmatrix.sync.aligned.m8n8.x4" ++ (if (turned) ".trans" else "") ++ ".shared.b16 {%[r0],%[r1],%[r2],%[r3]}, [%[from]];"
        : [r0] "=r" (r0),
          [r1] "=r" (r1),
          [r2] "=r" (r2),
          [r3] "=r" (r3),
        : [from] "l" (@intFromPtr(from)),
        : .{ .memory = true });
    return .{ r0, r1, r2, r3 };
}
/// Waits for all that this thread has asked for but the last `n` times.
pub inline fn arrived(comptime n: u32) void {
    asm volatile (std.fmt.comptimePrint("cp.async.wait_group {d};", .{n}) ::: .{ .memory = true });
}
/// The same for a number that is known only now: at most `most` are missing.
pub inline fn arrivedBut(comptime most: u32, n: u32) void {
    if (n >= most) return arrived(most);
    inline for (UpTo(most).all) |i| if (n == i) arrived(i);
}
/// Bytes of a row of x as `level` leaves it: `in` is a multiple of 256.
pub inline fn evenLine(in: u32) u32 {
    return in + (in / 32 + 15) / 16 * 16;
}
/// Rows of x lie as the weights do, so that a block reads whole lines of the
/// memory: 128 rows to a group, and of every 256 numbers 128 bytes of each row,
/// the other 128 of each, and two f32 of each, the scale and the sum.
pub const even_group = 128;
/// Where the numbers of `row` from `from` on lie, up to the next 128.
pub inline fn bytesAt(x: u64, row: u32, in: u32, from: u32) u64 {
    return x + @as(u64, row / even_group) * (even_group * evenLine(in)) + @as(u64, from / 256) * (even_group * 264) + ((from % 256) / 128) * (even_group * 128) + (row % even_group) * 128 + from % 128;
}
/// The scale and the sum of the 256 numbers that `from` is one of.
pub inline fn levelsAt(x: u64, row: u32, in: u32, from: u32) u64 {
    return x + @as(u64, row / even_group) * (even_group * evenLine(in)) + @as(u64, from / 256) * (even_group * 264) + even_group * 256 + (row % even_group) * 8;
}
/// What `c` holds of each block of a place goes into the card's memory, and the
/// last of them to come has the sums of all in `c`; the others are done.
pub inline fn addSpans(comptime downs: u32, comptime acrosses: u32, comptime crew: u32, t: u32, block: u32, spans: u32, a: Args, s: Shared, c: *[downs][acrosses][4]f32) bool {
    if (spans == 1) return true;
    const place = block / spans;
    const span = block % spans;
    const results = downs * acrosses * 4;
    const size = results * crew;
    const room = a.p[0] - 256 * @as(u64, @as(u32, @bitCast(a.f[1])));
    const left = room + 4 * most_places + 4 * @as(u64, block - span) * size;
    const own = at(f32, left + 4 * @as(u64, span) * size);
    inline for (UpTo(results).all) |i| own[i * crew + t] = c[i / 4 / acrosses][(i / 4) % acrosses][i % 4];
    wait();
    if (t == 0) {
        // What was left is seen by all before the count is.
        before();
        const seen = countUp(room + 4 * @as(u64, place));
        before();
        if (seen == spans - 1) at(u32, room + 4 * @as(u64, place))[0] = 0;
        k.putEight(s, 0, seen);
    }
    wait();
    if (k.getEight(u32, s, 0) != spans - 1) return false;
    inline for (UpTo(results).all) |i| {
        var sum: f32 = 0;
        var n: u32 = 0;
        while (n < spans) : (n += 1) sum += at(f32, left + 4 * (@as(u64, n) * size + i * crew + t))[0];
        c[i / 4 / acrosses][(i / 4) % acrosses][i % 4] = sum;
    }
    return true;
}
/// Blocks that a kernel for few rows has beside its own: they read weights of
/// the next product, so that these lie in the card's cache when it begins. The
/// card's memory would be idle meanwhile. p5 to p8: where matrices begin; n8 to
/// n11: how many pieces of 256 bytes of each.
pub const foresight = struct {
    /// Threads of a block of the small kernels, and pieces that each reads.
    pub const crew = 256;
    const each = 2;
    pub fn blocks(pieces: u32) u32 {
        return (pieces + each * crew - 1) / (each * crew);
    }
    pub fn blocksOf(a: Args) u32 {
        return blocks(a.n[8] + a.n[9] + a.n[10] + a.n[11]);
    }
    pub inline fn run(t: u32, block: u32, a: Args) void {
        bring(t, block, a.p[5..9].*, a.n[8..12].*);
    }
    pub inline fn bring(t: u32, block: u32, p: [4]u64, n: [4]u32) void {
        var all: u32 = 0;
        inline for (UpTo(each).all) |k4| {
            var left = (block * each + k4) * crew + t;
            var from: u64 = 0;
            inline for (UpTo(4).all) |j| if (from == 0) {
                if (left < n[j]) from = p[j] + 256 * @as(u64, left) else left -= n[j];
            };
            if (from != 0) inline for (UpTo(8).all) |j| {
                all ^= at(u32, from + 32 * j)[0];
            };
        }
        // What nobody looks at would not be read. (No matrix begins at 1.)
        if (p[3] == 1) at(u32, p[0])[t] = all;
    }
};
/// Columns of a block of `Even`.
pub const even_columns = 128;
/// A matrix for `Even` lies as its blocks read it: of every 128 of its rows,
/// one such group after the other, 256 numbers at a time: 64 bytes of each row
/// with the first 128, 64 bytes of each with the others, and two f32 of each,
/// what a number is multiplied with and what is then added.
pub const woven_piece = even_columns * (128 + 8);
pub fn wovenBytes(in: usize, out: usize) usize {
    return (out + even_columns - 1) / even_columns * (in / 256) * woven_piece;
}
/// Puts one group of rows of Q4_K there; those that are missing are 0.
pub fn weave(from: []const []const u8, in: usize, to: []u8) void {
    @memset(to, 0);
    for (from, 0..) |its, row| for (0..in / 256) |i| {
        const b = its[i * 144 ..][0..144];
        const piece = to[i * woven_piece ..][0..woven_piece];
        piece[row * 64 ..][0..64].* = b[16..80].*;
        piece[even_columns * 64 + row * 64 ..][0..64].* = b[80..144].*;
        const scale = @as(f32, @as(f16, @bitCast(b[0..2].*))) * @as(f32, @floatFromInt(b[4] & 63));
        const less = -@as(f32, @as(f16, @bitCast(b[2..4].*))) * @as(f32, @floatFromInt(b[8] & 63));
        piece[even_columns * 128 + row * 8 ..][0..8].* = @bitCast([2]f32{ scale, less });
    };
}
/// Threads of a block of `which`.
pub fn crewOf(comptime which: Team) u32 {
    const T = @field(teams, @tagName(which));
    return if (@hasDecl(T, "crew")) T.crew else threads;
}

pub const teams = struct {
    /// `Product` of card_kernels.sig for a few rows: a block makes `side` rows
    /// of 128 columns, and each warp all rows of 32 of these, so that the
    /// work follows the number of rows while the weights are still read once.
    /// Two such blocks fit beside each other up to 32 rows: while one waits
    /// for memory the other works. For 8 rows the weights are the matrix with
    /// 16 rows of the tensor cores, else x is.
    /// p and n as there, without a list of lines. n7: into how many spans the
    /// numbers of a line are cut, a block for each, so that a narrow matrix
    /// keeps the whole card busy too; n8: the numbers of one. With more than
    /// one span the sums go to p5, for `gather`.
    fn Tile(comptime kind: k.Kind, comptime side: u32) type {
        return struct {
            pub const columns = tile_columns;
            const depth = 64;
            const pitch = (depth + 8) / 2;
            pub const words = (side + columns) * pitch;
            pub fn blocks(a: Args) u32 {
                return ((a.n[1] + columns - 1) / columns) * ((a.n[2] + side - 1) / side) * a.n[7];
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
                const span = (group / down) % a.n[7];
                const column = group / down / a.n[7] * columns;
                const first = span * a.n[8];
                const line = @min(k.lineOf(a.n[0]), first + a.n[8]);
                const mine = t / 32 * 32;
                var c: [downs][acrosses][4]f32 = @splat(@splat(@splat(0)));
                var next = bring(t, row, column, a, first);
                var from: u32 = first;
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
                    leave(a, span, row + if (side == 8) h[1] else m * 16 + h[0], column + mine + if (side == 8) m * 16 + h[0] else n * 8 + h[1], c[m][n][i]);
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
    pub const tile128_f16 = Tile(.f16, 128);
    pub const tile128_bf16 = Tile(.bf16, 128);
    pub const tile128_q4_0 = Tile(.q4_0, 128);
    pub const tile128_q8_0 = Tile(.q8_0, 128);
    pub const tile128_q4_k = Tile(.q4_k, 128);
    pub const tile128_q5_k = Tile(.q5_k, 128);
    pub const tile128_q6_k = Tile(.q6_k, 128);

    /// `Tile` for packed weights, whose numbers are bytes and are multiplied
    /// as such: the tensor cores of a GeForce do four times as many of these
    /// as of bf16 with sums in f32 (NVIDIA RTX Blackwell GPU Architecture,
    /// appendix A). x comes from `narrow`: every 32 of its numbers are bytes
    /// with a scale of their own. What two such pieces give is a whole number,
    /// exact; their scales are put to it at once.
    ///
    /// Up to three matrices with the same x, a block for `columns` of their
    /// rows and a span of the inner side: a narrow matrix keeps the whole card
    /// busy too. The block of a place that is done last adds what the others
    /// of its place have left.
    /// p0: x as `narrow` left it. p, for each matrix: w, bias or 0, out (f32).
    /// n0: inner size; n1: rows; n2..: rows of each matrix (0: none); n5..:
    /// bytes of their lines; n8..: lengths of the lines of each out; n11:
    /// numbers of a span. f1, as a whole number: how far below p0 the room
    /// begins, in 256 bytes; it has `most_places` counters, all 0, then what
    /// the blocks leave.
    fn Whole(comptime kind: k.Kind, comptime side: u32) type {
        return struct {
            /// Threads beside each other read what lies beside each other in
            /// memory, `depth` numbers of a line: a card's memory is slow when
            /// each wants a few bytes of another line.
            pub const columns = whole_columns;
            /// (more of Q6_K, with its many scales, would not fit a block)
            const depth: u32 = if (kind == .q6_k) 128 else 256;
            const each: u32 = if (kind == .q6_k) 16 else 32;
            const parts = depth / each;
            /// A line: its bytes, and for each part {scale, what is added}. Of
            /// x the latter is the sum of the part. Lines a multiple of 4
            /// apart, but not of 8, so that no two threads want one bank.
            const pitch = depth / 4 + 2 * parts + 4;
            const beside = depth / 4;
            pub const words = (side + columns) * pitch;
            inline fn spansOf(a: Args) u32 {
                return (a.n[0] + a.n[11] - 1) / a.n[11];
            }
            inline fn placesOf(a: Args, m: u32) u32 {
                return (a.n[2 + m] + columns - 1) / columns * ((a.n[1] + side - 1) / side);
            }
            pub fn blocks(a: Args) u32 {
                return (placesOf(a, 0) + placesOf(a, 1) + placesOf(a, 2)) * spansOf(a);
            }
            /// Pieces of x (32 numbers) and of the weights (64) that a thread
            /// brings.
            const across = depth / 32;
            const run_of = depth / 64;
            const pieces = @max(1, side * across / threads);
            const loads = columns * run_of / threads;
            const Load = struct { x: [pieces][3]Eight, w: [loads]k.Raw };
            const Two = @Vector(2, f32);
            const Mine = struct { w: u64, bias: u64, out: u64, count: u32, line: u32, out_line: u32, row: u32, column: u32 };

            inline fn bring(t: u32, m: *const Mine, a: Args, from: u32) Load {
                var l: Load = undefined;
                const in = a.n[0];
                inline for (UpTo(pieces).all) |i| {
                    const piece = (t + i * threads) % (side * across);
                    const row = @min(m.row + piece / across, a.n[1] - 1);
                    // (past the end the weights are nothing)
                    const start = a.p[0] + 48 * (@as(u64, row) * (in / 32) + @min(from / 32 + piece % across, in / 32 - 1));
                    inline for (UpTo(3).all) |j| l.x[i][j] = k.eight(start + 16 * j);
                }
                inline for (UpTo(loads).all) |i| {
                    const piece = t + i * threads;
                    l.w[i] = k.fetch(kind, m.w + @as(u64, @min(m.column + piece / run_of, m.count - 1)) * m.line, in, @min(from + (piece % run_of) * 64, in - 64));
                }
                return l;
            }
            /// The matrix of 16 lines, and that of 8, as a thread holds them.
            const longs = each / 8;
            const shorts = each / 16;
            inline fn long(t: u32, s: Shared, line: u32, part: u32) [longs]u32 {
                var l: [longs]u32 = undefined;
                const lane = t % 32;
                inline for (UpTo(longs).all) |i| l[i] = @bitCast(s[(line + lane / 4 + (i & 1) * 8) * pitch + part * each / 4 + lane % 4 + (i >> 1) * 4]);
                return l;
            }
            inline fn short(t: u32, s: Shared, line: u32, part: u32) [shorts]u32 {
                var r: [shorts]u32 = undefined;
                const lane = t % 32;
                inline for (UpTo(shorts).all) |i| r[i] = @bitCast(s[(line + lane / 4) * pitch + part * each / 4 + lane % 4 + i * 4]);
                return r;
            }
            /// {scale, what is added} of the two lines that a thread has
            /// results of, in the matrix of 16 lines and in that of 8.
            inline fn longScales(t: u32, s: Shared, line: u32, part: u32) [2]Two {
                const mine = line + (t % 32) / 4;
                return .{ k.getEight(Two, s, mine * pitch + beside + part * 2), k.getEight(Two, s, (mine + 8) * pitch + beside + part * 2) };
            }
            inline fn shortScales(t: u32, s: Shared, line: u32, part: u32) [2]Two {
                const mine = line + (t % 4) * 2;
                return .{ k.getEight(Two, s, mine * pitch + beside + part * 2), k.getEight(Two, s, (mine + 1) * pitch + beside + part * 2) };
            }
            inline fn add(v: [4]u32, long_scales: [2]Two, short_scales: [2]Two, c: *[4]f32) void {
                inline for (UpTo(4).all) |i| {
                    const p = long_scales[i >> 1];
                    const q = short_scales[i & 1];
                    // `wholes` began at `lift`; sums stay below 2^22.
                    const whole = @as(f32, @bitCast(v[i])) - lift;
                    c[i] = @mulAdd(f32, p[1], q[1], @mulAdd(f32, whole * p[0], q[0], c[i]));
                }
            }
            const downs = if (side == 8) columns / 64 else side / 16;
            const acrosses = if (side == 8) 1 else columns / 32;

            inline fn run(t: u32, block: u32, a: Args, s: Shared) void {
                const in = a.n[0];
                const spans = spansOf(a);
                const place = block / spans;
                const span = block % spans;
                const one = placesOf(a, 0);
                const two = one + placesOf(a, 1);
                const which: u32 = if (place < one) 0 else if (place < two) 1 else 2;
                const inside = if (which == 0) place else if (which == 1) place - one else place - two;
                const down = (a.n[1] + side - 1) / side;
                const m: Mine = .{
                    .w = if (which == 0) a.p[1] else if (which == 1) a.p[4] else a.p[7],
                    .bias = if (which == 0) a.p[2] else if (which == 1) a.p[5] else a.p[8],
                    .out = if (which == 0) a.p[3] else if (which == 1) a.p[6] else a.p[9],
                    .count = if (which == 0) a.n[2] else if (which == 1) a.n[3] else a.n[4],
                    .line = if (which == 0) a.n[5] else if (which == 1) a.n[6] else a.n[7],
                    .out_line = if (which == 0) a.n[8] else if (which == 1) a.n[9] else a.n[10],
                    .row = (inside % down) * side,
                    .column = inside / down * columns,
                };
                const first = span * a.n[11];
                const end = @min(in, first + a.n[11]);
                const mine = t / 32 * (columns / 4);
                var c: [downs][acrosses][4]f32 = @splat(@splat(@splat(0)));
                var next = bring(t, &m, a, first);
                var from: u32 = first;
                while (from < end) : (from += depth) {
                    inline for (UpTo(pieces).all) |i| {
                        const piece = t + i * threads;
                        if (piece < side * across) {
                            const to = piece / across * pitch;
                            const at_line = piece % across;
                            const x = &next.x[i];
                            k.putEight(s, to + at_line * 8, x[0]);
                            k.putEight(s, to + at_line * 8 + 4, x[1]);
                            const four: @Vector(4, f32) = @bitCast(x[2]);
                            if (each == 32) k.putEight(s, to + beside + at_line * 2, Two{ four[0], four[3] }) else k.putEight(s, to + beside + at_line * 4, @Vector(4, f32){ four[0], four[1], four[0], four[2] });
                        }
                    }
                    inline for (UpTo(loads).all) |l| {
                        const piece = t + l * threads;
                        const at_line = piece % run_of;
                        const start = from + at_line * 64;
                        const w = k.bytesOf(kind, &next.w[l], @min(start, in - 64));
                        const to = (side + piece / run_of) * pitch;
                        inline for (UpTo(4).all) |i| k.putEight(s, to + at_line * 16 + i * 4, Eight{ w.words[i * 4], w.words[i * 4 + 1], w.words[i * 4 + 2], w.words[i * 4 + 3] });
                        inline for (UpTo(64 / each).all) |g| k.putEight(s, to + beside + (at_line * 64 / each + g) * 2, if (start < end) Two{ w.scale[g * each / 16], w.offset[g * each / 16] } else Two{ 0, 0 });
                    }
                    // The next piece is on its way while this one is worked on.
                    if (from + depth < end) next = bring(t, &m, a, from + depth);
                    wait();
                    inline for (UpTo(parts).all) |g| if (side == 8) {
                        const x = short(t, s, 0, g);
                        const of_x = shortScales(t, s, 0, g);
                        inline for (UpTo(downs).all) |y| add(wholes("u8.s8", longs, long(t, s, side + mine + y * 16, g), x), longScales(t, s, side + mine + y * 16, g), of_x, &c[y][0]);
                    } else {
                        var r: [acrosses][shorts]u32 = undefined;
                        var of_w: [acrosses][2]Two = undefined;
                        inline for (UpTo(acrosses).all) |n| {
                            r[n] = short(t, s, side + mine + n * 8, g);
                            of_w[n] = shortScales(t, s, side + mine + n * 8, g);
                        }
                        inline for (UpTo(downs).all) |y| {
                            const x = long(t, s, y * 16, g);
                            const of_x = longScales(t, s, y * 16, g);
                            inline for (UpTo(acrosses).all) |n| add(wholes("s8.u8", longs, x, r[n]), of_x, of_w[n], &c[y][n]);
                        }
                    };
                    wait();
                }
                if (spans > 1) {
                    const results = downs * acrosses * 4;
                    const room = a.p[0] - 256 * @as(u64, @as(u32, @bitCast(a.f[1])));
                    const left = room + 4 * most_places + 4 * @as(u64, block - span) * columns * side;
                    const own = at(f32, left + 4 * @as(u64, span) * columns * side);
                    inline for (UpTo(results).all) |i| own[i * threads + t] = c[i / 4 / acrosses][(i / 4) % acrosses][i % 4];
                    wait();
                    if (t == 0) {
                        // What was left is seen by all before the count is.
                        before();
                        const seen = countUp(room + 4 * @as(u64, place));
                        before();
                        if (seen == spans - 1) at(u32, room + 4 * @as(u64, place))[0] = 0;
                        k.putEight(s, 0, seen);
                    }
                    wait();
                    if (k.getEight(u32, s, 0) != spans - 1) return;
                    inline for (UpTo(results).all) |i| {
                        var sum: f32 = 0;
                        var n: u32 = 0;
                        while (n < spans) : (n += 1) sum += at(f32, left + 4 * (@as(u64, n) * columns * side + i * threads + t))[0];
                        c[i / 4 / acrosses][(i / 4) % acrosses][i % 4] = sum;
                    }
                }
                inline for (UpTo(downs).all) |y| inline for (UpTo(acrosses).all) |n| inline for (UpTo(4).all) |i| {
                    const h = Hold.c(t % 32, i);
                    const to = m.row + if (side == 8) h[1] else y * 16 + h[0];
                    const x = m.column + mine + if (side == 8) y * 16 + h[0] else n * 8 + h[1];
                    if (to < a.n[1] and x < m.count) {
                        const more = if (m.bias != 0) at(f32, m.bias)[x] else 0;
                        at(f32, m.out + 4 * (@as(u64, to) * m.out_line + x))[0] = c[y][n][i] + more;
                    }
                };
            }
        };
    }
    pub const whole8_q4_0 = Whole(.q4_0, 8);
    pub const whole8_q8_0 = Whole(.q8_0, 8);
    pub const whole8_q4_k = Whole(.q4_k, 8);
    pub const whole8_q5_k = Whole(.q5_k, 8);
    pub const whole8_q6_k = Whole(.q6_k, 8);
    pub const whole16_q4_0 = Whole(.q4_0, 16);
    pub const whole16_q8_0 = Whole(.q8_0, 16);
    pub const whole16_q4_k = Whole(.q4_k, 16);
    pub const whole16_q5_k = Whole(.q5_k, 16);
    pub const whole16_q6_k = Whole(.q6_k, 16);
    pub const whole32_q4_0 = Whole(.q4_0, 32);
    pub const whole32_q8_0 = Whole(.q8_0, 32);
    pub const whole32_q4_k = Whole(.q4_k, 32);
    pub const whole32_q5_k = Whole(.q5_k, 32);
    pub const whole32_q6_k = Whole(.q6_k, 32);
    pub const whole64_q4_0 = Whole(.q4_0, 64);
    pub const whole64_q8_0 = Whole(.q8_0, 64);
    pub const whole64_q4_k = Whole(.q4_k, 64);
    pub const whole64_q5_k = Whole(.q5_k, 64);
    pub const whole64_q6_k = Whole(.q6_k, 64);

    /// Makes rows of x (bf16) bytes for `Even`, a block for each row: one scale
    /// for every 256. p: x, out: the bytes, then of every 256 the scale and the
    /// sum. n: inner size, length of a line of x, rows.
    pub const level = Level(false);
    /// The same of what `gated` of card_kernels.sig makes, without a way
    /// through the card's memory. p0: gate, p2: up (f32 both), n3: how the gate
    /// is bent. n4: 0, or up is what `unite` would make of so many spans at p3,
    /// of heads with 128 numbers; then n6: heads that share a group, n7: heads.
    pub const gate = Level(true);
    fn Level(comptime gated: bool) type {
        return struct {
            pub const crew = foresight.crew;
            pub const words = 1;
            pub fn blocks(a: Args) u32 {
                return a.n[2] + foresight.blocksOf(a);
            }
            pub inline fn open(from: u64, y: *[16]f32) void {
                inline for (UpTo(2).all) |j| {
                    const eight = k.eight(from + 16 * j);
                    inline for (UpTo(4).all) |l| {
                        y[j * 8 + l * 2] = k.brain(eight[l] & 0xffff);
                        y[j * 8 + l * 2 + 1] = @bitCast(eight[l] & 0xffff0000);
                    }
                }
            }
            pub inline fn bend(a: Args, row: u32, i: u32, y: *[16]f32) void {
                const start = 4 * (@as(u64, row) * a.n[1] + i);
                var g: [4]@Vector(4, f32) = undefined;
                var u: [4]@Vector(4, f32) = undefined;
                inline for (UpTo(4).all) |j| {
                    g[j] = at(@Vector(4, f32), a.p[0] + start)[j];
                    if (a.n[4] == 0) u[j] = at(@Vector(4, f32), a.p[2] + start)[j];
                }
                if (a.n[4] != 0) u = united(a, row, i);
                inline for (UpTo(16).all) |j| y[j] = k.bent(a.n[3], g[j / 4][j % 4]) * u[j / 4][j % 4];
            }
            /// Sixteen numbers as `unite` makes them.
            inline fn united(a: Args, row: u32, i: u32) [4]@Vector(4, f32) {
                const Four = @Vector(4, f32);
                const head = i / 128;
                const shared = a.n[6];
                const each = (shared + gaze_heads - 1) / gaze_heads;
                const inside = head % shared;
                const pack = row * (a.n[7] / shared * each) + head / shared * each + inside / gaze_heads;
                const from = a.p[3] + 4 * (@as(u64, pack * a.n[4]) * gaze_room + (inside % gaze_heads) * gaze_line);
                var most: f32 = -3.0e38;
                var span: u32 = 0;
                while (span < a.n[4]) : (span += 1) most = @max(most, at(f32, from + 4 * @as(u64, span) * gaze_room)[128]);
                var x: [4]Four = @splat(@splat(0));
                var sum: f32 = 0;
                span = 0;
                while (span < a.n[4]) : (span += 1) {
                    const one = from + 4 * @as(u64, span) * gaze_room;
                    const by = k.exp(at(f32, one)[128] - most);
                    // (the lines of heads are not whole fours apart)
                    inline for (UpTo(4).all) |j| inline for (UpTo(2).all) |h| {
                        const two = at(@Vector(2, f32), one + 4 * (i % 128) + 16 * j)[h];
                        x[j][h * 2] += by * two[0];
                        x[j][h * 2 + 1] += by * two[1];
                    };
                    sum += by * at(f32, one)[129];
                }
                // (divided as there: the last bit counts, since these become bytes)
                inline for (UpTo(4).all) |j| x[j] /= @splat(sum);
                return x;
            }
            inline fn run(t: u32, block: u32, a: Args, _: Shared) void {
                if (block >= a.n[2]) return foresight.run(t, block - a.n[2], a);
                const in = a.n[0];
                const from = a.p[0] + 2 * @as(u64, block) * a.n[1];
                var y: [16]f32 = undefined;
                var i = t * 16;
                // Sixteen threads share the 256 numbers of a sum. All of a warp go
                // round as often.
                while (i / 512 * 512 < in) : (i += crew * 16) {
                    if (i >= in) y = @splat(0) else if (gated) bend(a, block, i, &y) else open(from + 2 * @as(u64, i), &y);
                    var most: f32 = 1e-30;
                    inline for (UpTo(16).all) |j| most = @max(most, @abs(y[j]));
                    inline for (.{ 1, 2, 4, 8 }) |far| most = @max(most, k.other(most, far));
                    const by = 127 / most;
                    var sum: f32 = 0;
                    var word: [4]u32 = @splat(0);
                    inline for (UpTo(16).all) |j| {
                        const up = @mulAdd(f32, y[j], by, lift);
                        sum += up - lift;
                        word[j / 4] |= (@as(u32, @bitCast(up)) & 255) << ((j % 4) * 8);
                    }
                    if (i < in) at(Eight, bytesAt(a.p[1], block, in, i))[0] = word;
                    inline for (.{ 1, 2, 4, 8 }) |far| sum += k.other(sum, far);
                    if (t % 16 == 0 and i < in) {
                        const scale = at(f32, levelsAt(a.p[1], block, in, i));
                        scale[0] = most / 127;
                        scale[1] = sum * (most / 127);
                    }
                }
            }
        };
    }

    /// Questions and keys through their norms, turned and where attention wants
    /// them, and the values beside the keys: `norm` and `turn` of
    /// card_kernels.sig for both, for heads of 128 numbers of which all pairs
    /// turn or none. Each warp has one head of a row. p: questions, factors of
    /// their norm, where they go, keys, factors, where they go, values, where
    /// they go, cosines and sines, slot and place of each row. n: rows, heads,
    /// groups, lengths of the lines of questions and of keys, 1 if neighbours
    /// turn together, places of a group, groups of a slot, pairs that turn. f0:
    /// what the norms add.
    pub const readied = struct {
        pub const words = 1;
        const Two = @Vector(2, f32);
        pub fn blocks(a: Args) u32 {
            return (a.n[0] * (a.n[1] + a.n[2]) + threads / 32 - 1) / (threads / 32);
        }
        inline fn halves(to: u64, x: Two) void {
            at(u32, to)[0] = k.toHalf(x[0]) | (k.toHalf(x[1]) << 16);
        }
        inline fn run(t: u32, block: u32, a: Args, _: Shared) void {
            const lane = t % 32;
            const unit = block * (threads / 32) + t / 32;
            const asks = a.n[0] * a.n[1];
            if (unit >= asks + a.n[0] * a.n[2]) return;
            const key = unit >= asks;
            const row = if (key) (unit - asks) / a.n[2] else unit / a.n[1];
            const head = if (key) (unit - asks) % a.n[2] else unit % a.n[1];
            const apart = a.n[5] == 0 and a.n[8] != 0;
            const one: u32 = if (apart) lane * 2 else lane * 4;
            const two: u32 = if (apart) one + 64 else one + 2;
            const line: u64 = if (key) a.n[4] else a.n[3];
            const start = 4 * (row * line + head * 128);
            const from = start + if (key) a.p[3] else a.p[0];
            const gain = if (key) a.p[4] else a.p[1];
            var x = at(Two, from + 4 * one)[0];
            var y = at(Two, from + 4 * two)[0];
            const g = at(Two, gain + 4 * one)[0];
            const h = at(Two, gain + 4 * two)[0];
            // (where neighbours turn together, added in the order of `norm`, so
            // that the last bit is the same)
            const by = 1 / @sqrt(k.sumOf32(x[0] * x[0] + x[1] * x[1] + y[0] * y[0] + y[1] * y[1]) / 128 + a.f[0]);
            inline for (UpTo(2).all) |j| {
                x[j] = x[j] * by * g[j];
                y[j] = y[j] * by * h[j];
            }
            if (a.n[8] != 0) {
                const turns = at(@Vector(4, f32), a.p[8] + 8 * @as(u64, row) * a.n[8])[lane];
                // (from copies: a number is written before the next is made)
                const u = x;
                const v = y;
                if (apart) {
                    inline for (UpTo(2).all) |j| {
                        x[j] = u[j] * turns[j * 2] - v[j] * turns[j * 2 + 1];
                        y[j] = u[j] * turns[j * 2 + 1] + v[j] * turns[j * 2];
                    }
                } else {
                    x[0] = u[0] * turns[0] - u[1] * turns[1];
                    x[1] = u[0] * turns[1] + u[1] * turns[0];
                    y[0] = v[0] * turns[2] - v[1] * turns[3];
                    y[1] = v[0] * turns[3] + v[1] * turns[2];
                }
            }
            const spot = if (key) k.placeOf(a.p[9], row, a.n[7], head, a.n[6]) else @as(u64, head) * a.n[0] + row;
            const to = 2 * 128 * spot;
            halves((if (key) a.p[5] else a.p[2]) + to + 2 * one, x);
            halves((if (key) a.p[5] else a.p[2]) + to + 2 * two, y);
            if (!key) return;
            halves(a.p[7] + to + 2 * one, at(Two, a.p[6] + start + 4 * one)[0]);
            halves(a.p[7] + to + 2 * two, at(Two, a.p[6] + start + 4 * two)[0]);
        }
    };

    /// A row of the model between two parts of a layer, all at once: what the
    /// last part gave goes through its norm and is added, and the norm of the
    /// sum becomes bytes as of `level`. A block makes one row.
    /// p: x (f32), the norm's factors, out, what was given (f32) or 0, the
    /// factors of its own norm or 0. n: width, rows, the f32 that its norm adds.
    /// f: the same for the norm of the sum, the factor of what was given.
    pub const settle = Settle(false);
    /// `four`: the norm of the sum becomes 4 bits, as of card_four.sig.
    pub fn Settle(comptime four: bool) type {
        return struct {
            pub const crew = foresight.crew;
            pub const widest = 8192;
            const warps = widest / 128;
            const marks = widest;
            pub const words = widest + 2 * warps;
            const Four = @Vector(4, f32);
            const ahead = 8;
            pub fn blocks(a: Args) u32 {
                return a.n[1] + foresight.blocksOf(a);
            }
            /// The sum over all threads.
            inline fn whole(t: u32, s: Shared, x: f32) f32 {
                const mine = k.sumOf32(x);
                if (t % 32 == 0) s[marks + t / 32] = mine;
                wait();
                var sum: f32 = 0;
                inline for (UpTo(crew / 32).all) |i| sum += s[marks + i];
                wait();
                return sum;
            }
            pub inline fn run(t: u32, row: u32, a: Args, s: Shared) void {
                if (row >= a.n[1]) return foresight.run(t, row - a.n[1], a);
                const width = a.n[0];
                const pieces = width / 4;
                const start = 4 * @as(u64, row) * width;
                const x = at(Four, a.p[0] + start);
                const given = at(Four, a.p[3] + start);
                var by: f32 = a.f[1];
                var sum: f32 = 0;
                var i = t;
                if (a.p[3] != 0 and a.p[4] != 0) {
                    while (i < pieces) : (i += ahead * crew) {
                        var z: [ahead]Four = undefined;
                        inline for (UpTo(ahead).all) |j| z[j] = given[@min(i + j * crew, pieces - 1)];
                        inline for (UpTo(ahead).all) |j| if (i + j * crew < pieces) {
                            sum += @reduce(.Add, z[j] * z[j]);
                        };
                    }
                    by *= 1 / @sqrt(whole(t, s, sum) / @as(f32, @floatFromInt(width)) + @as(f32, @bitCast(a.n[2])));
                }
                sum = 0;
                i = t;
                while (i < pieces) : (i += ahead * crew) {
                    var y: [ahead]Four = undefined;
                    var z: [ahead]Four = undefined;
                    inline for (UpTo(ahead).all) |j| {
                        const piece = @min(i + j * crew, pieces - 1);
                        y[j] = x[piece];
                        if (a.p[3] != 0) {
                            z[j] = given[piece];
                            if (a.p[4] != 0) z[j] *= at(Four, a.p[4])[piece];
                        }
                    }
                    inline for (UpTo(ahead).all) |j| if (i + j * crew < pieces) {
                        const piece = i + j * crew;
                        var all = y[j];
                        if (a.p[3] != 0) {
                            all += z[j] * @as(Four, @splat(by));
                            x[piece] = all;
                        }
                        inline for (UpTo(4).all) |l| s[piece * 4 + l] = all[l];
                        sum += @reduce(.Add, all * all);
                    };
                }
                by = 1 / @sqrt(whole(t, s, sum) / @as(f32, @floatFromInt(width)) + a.f[0]);
                if (four) return @import("card_four.sig").settled(t, width, by, a.p[1], a.p[2], row, s);
                // The highest of every 256: two warps have 128 each.
                i = t;
                while (i / 32 * 32 < pieces) : (i += ahead * crew) {
                    var gain: [ahead]Four = undefined;
                    inline for (UpTo(ahead).all) |j| gain[j] = at(Four, a.p[1])[@min(i + j * crew, pieces - 1)];
                    inline for (UpTo(ahead).all) |j| if (i + j * crew < pieces) {
                        const piece = i + j * crew;
                        var most: f32 = 1e-30;
                        inline for (UpTo(4).all) |l| {
                            const y = s[piece * 4 + l] * by * gain[j][l];
                            s[piece * 4 + l] = y;
                            most = @max(most, @abs(y));
                        }
                        most = k.mostOf32(most);
                        if (t % 32 == 0) s[marks + piece / 32] = most;
                    };
                }
                wait();
                i = t;
                while (i < pieces) : (i += crew) {
                    const half = i / 64 * 2;
                    const up = 127 / @max(s[marks + half], s[marks + half + 1]);
                    var word: u32 = 0;
                    var all: f32 = 0;
                    inline for (UpTo(4).all) |l| {
                        const y = @mulAdd(f32, s[i * 4 + l], up, lift);
                        all += y - lift;
                        word |= (@as(u32, @bitCast(y)) & 255) << (l * 8);
                    }
                    at(u32, bytesAt(a.p[2], row, width, i * 4))[0] = word;
                    all = k.sumOf32(all);
                    if (t % 32 == 0) s[marks + warps + i / 32] = all;
                }
                wait();
                if (t < width / 256) {
                    const scale = @max(s[marks + 2 * t], s[marks + 2 * t + 1]) / 127;
                    const its = at(f32, levelsAt(a.p[2], row, width, t * 256));
                    its[0] = scale;
                    its[1] = (s[marks + warps + 2 * t] + s[marks + warps + 2 * t + 1]) * scale;
                }
            }
        };
    }

    /// `Whole` for Q4_K whose blocks of 256 have one scale and one offset, as
    /// in models that were trained so (`Held.even`), and with one scale for as
    /// many of x: 256 products are added as whole numbers before one is rounded.
    /// Up to four matrices. p: x as `level` left it, then of each the weights
    /// as `weave` leaves them, and out (f32). n: inner size, rows, outer sizes,
    /// lengths of the lines of out, and in n11 the numbers of a span. f1: as
    /// there.
    fn Even(comptime side: u32) type {
        return struct {
            pub const crew = 256;
            pub const columns = even_columns;
            const depth = 128;
            /// Lines of x: the bytes and their sum. Of the weights: 128 numbers of
            /// 4 bits, then what stands before their block of Q4_K. Lines beside
            /// each other want other banks.
            const pitch = depth / 4 + 8;
            const slim = depth / 8 + 8;
            const beside = depth / 4;
            /// One piece is worked on while the next ones come: blocks for few
            /// rows are done with one sooner than the memory answers.
            pub const stages = if (side <= 32) 4 else 2;
            const stage = side * pitch + columns * slim;
            pub const words = stages * stage;
            const Two = @Vector(2, f32);
            const Pair = @Vector(2, u32);
            const Mine = struct { w: u64, out: u64, count: u32, out_line: u32, row: u32, column: u32 };
            inline fn spansOf(a: Args) u32 {
                return (a.n[0] + a.n[11] - 1) / a.n[11];
            }
            inline fn placesOf(a: Args, m: u32) u32 {
                return (a.n[2 + m] + columns - 1) / columns * ((a.n[1] + side - 1) / side);
            }
            pub fn blocks(a: Args) u32 {
                return (placesOf(a, 0) + placesOf(a, 1) + placesOf(a, 2) + placesOf(a, 3)) * spansOf(a);
            }
            const pieces = @max(1, side * 8 / crew);
            const loads = columns * 4 / crew;
            inline fn bring(t: u32, m: *const Mine, a: Args, s: Shared, from: u32) void {
                inline for (UpTo(pieces).all) |i| {
                    const piece = t + i * crew;
                    // (nobody looks at what the lines that are missing give; to
                    // read another for each would keep one bank of the memory busy)
                    if (piece < side * 8 and m.row + piece / 8 < a.n[1]) copy(16, s + piece / 8 * pitch + (piece % 8) * 4, bytesAt(a.p[0], m.row + piece / 8, a.n[0], from) + (piece % 8) * 16);
                }
                const block = m.w + (@as(u64, m.column / columns) * (a.n[0] / 256) + from / 256) * woven_piece;
                inline for (UpTo(loads).all) |i| {
                    const piece = t + i * crew;
                    copy(16, s + side * pitch + piece / 4 * slim + (piece % 4) * 4, block + @as(u64, (from % 256) / 128) * columns * 64 + piece * 16);
                }
                if (from % 256 != 0) {
                    if (t < columns) copy(8, s + side * pitch + t * slim + depth / 8, block + columns * 128 + t * 8);
                    if (t < side and m.row + t < a.n[1]) copy(8, s + t * pitch + beside, levelsAt(a.p[0], m.row + t, a.n[0], from));
                }
                asm volatile ("cp.async.commit_group;" ::: .{ .memory = true });
            }
            const downs = @min(side, 64) / 16;
            const acrosses = if (side == 128) 4 else 2;

            inline fn run(t: u32, block: u32, a: Args, both: Shared) void {
                const in = a.n[0];
                const spans = spansOf(a);
                const place = block / spans;
                const span = block % spans;
                var which: u32 = 0;
                var inside = place;
                while (which < 3 and inside >= placesOf(a, which)) : (which += 1) inside -= placesOf(a, which);
                const down = (a.n[1] + side - 1) / side;
                const m: Mine = .{
                    .w = @as([10]u64, a.p)[1 + 2 * which],
                    .out = @as([10]u64, a.p)[2 + 2 * which],
                    .count = @as([12]u32, a.n)[2 + which],
                    .out_line = @as([12]u32, a.n)[6 + which],
                    .row = (inside % down) * side,
                    .column = inside / down * columns,
                };
                const first = span * a.n[11];
                const end = @min(in, first + a.n[11]);
                const lane = t % 32;
                // The part of this warp.
                const right = if (side == 128) ((t / 32) % 4) * 32 else t / 32 * 16;
                const below = if (side == 128) t / 128 * 64 else 0;
                var c: [downs][acrosses][4]f32 = @splat(@splat(@splat(0)));
                inline for (UpTo(stages - 1).all) |i| if (first + i * depth < end) bring(t, &m, a, both + i * stage, first + i * depth);
                var from: u32 = first;
                var turn: u32 = 0;
                var v: [downs][acrosses][4]u32 = undefined;
                while (from < end) : (from += depth) {
                    const s = both + turn * stage;
                    const last = (stages - 1) * depth;
                    if (from + last < end) bring(t, &m, a, both + ((turn + stages - 1) % stages) * stage, from + last);
                    turn = (turn + 1) % stages;
                    arrivedBut(stages - 1, (end - from - 1) / depth);
                    wait();
                    var r: [acrosses][2]Pair = undefined;
                    inline for (UpTo(acrosses).all) |n| {
                        const line = side * pitch + (right + n * 8 + lane / 4) * slim;
                        inline for (UpTo(2).all) |g| r[n][g] = k.getEight(Pair, s, line + g * 8 + (lane % 4) * 2);
                    }
                    if (from % 256 == 0) v = @splat(@splat(@splat(@bitCast(lift))));
                    inline for (UpTo(4).all) |g| inline for (UpTo(downs).all) |y| {
                        const line = (below + y * 16 + lane / 4) * pitch + g * 8 + (lane % 4) * 2;
                        const upper = k.getEight(Pair, s, line);
                        const lower = k.getEight(Pair, s, line + 8 * pitch);
                        inline for (UpTo(acrosses).all) |n| {
                            const w = r[n][g / 2];
                            const low = 0x0f0f0f0f;
                            wholesTo(.{ upper[0], lower[0], upper[1], lower[1] }, if (g % 2 == 0) .{ w[0] & low, w[1] & low } else .{ (w[0] >> 4) & low, (w[1] >> 4) & low }, &v[y][n]);
                        }
                    };
                    // A block of 256 is over: its scale, and what is added.
                    if (from % 256 != 0) {
                        var scales: [downs][2]f32 = undefined;
                        var sums: [downs][2]f32 = undefined;
                        inline for (UpTo(downs).all) |y| inline for (UpTo(2).all) |i| {
                            const at_x = (below + y * 16 + i * 8 + lane / 4) * pitch + beside;
                            scales[y][i] = s[at_x];
                            sums[y][i] = s[at_x + 1];
                        };
                        inline for (UpTo(acrosses).all) |n| inline for (UpTo(2).all) |i| {
                            const head = side * pitch + (right + n * 8 + (lane % 4) * 2 + i) * slim + depth / 8;
                            const scale = s[head];
                            const less = s[head + 1];
                            inline for (UpTo(downs).all) |y| inline for (UpTo(2).all) |j| {
                                const to = &c[y][n][j * 2 + i];
                                to.* = @mulAdd(f32, less, sums[y][j], @mulAdd(f32, (@as(f32, @bitCast(v[y][n][j * 2 + i])) - lift) * scales[y][j], scale, to.*));
                            };
                        };
                    }
                    wait();
                }
                const s = both;
                if (!addSpans(downs, acrosses, crew, t, block, spans, a, s, &c)) return;
                inline for (UpTo(downs).all) |y| inline for (UpTo(2).all) |half| {
                    const to = m.row + below + y * 16 + half * 8 + lane / 4;
                    if (to < a.n[1]) {
                        inline for (UpTo(acrosses).all) |n| inline for (UpTo(2).all) |i| {
                            const x = m.column + right + n * 8 + (lane % 4) * 2 + i;
                            if (x < m.count) {
                                at(f32, m.out + 4 * (@as(u64, to) * m.out_line + x))[0] = c[y][n][half * 2 + i];
                            }
                        };
                    }
                };
            }
        };
    }
    pub const even16 = Even(16);
    pub const even32 = Even(32);
    pub const even64 = Even(64);
    pub const even128 = Even(128);

    /// `Attend` of card_kernels.sig for heads of 128 numbers that share their
    /// keys: a block takes 128 queries, of several heads, along the keys, 64 at
    /// a time, so that these are brought once for all of them. The queries stay
    /// in registers. p and n as there, halves only; p6: heads of a block (1, 2, 4
    /// or 8, which must go into those of a group), each with 128 / p6 rows.
    pub const several = struct {
        pub const crew = 256;
        const lines = 128;
        const keys = 64;
        const size = 128;
        /// A line of 128 halves; lines beside each other want other banks.
        const pitch = size / 2 + 4;
        /// Keys, then values.
        const stage = 2 * keys * pitch;
        pub const words = 2 * stage;

        inline fn rowsOf(a: Args) u32 {
            return lines / @as(u32, @truncate(a.p[6]));
        }
        pub fn blocks(a: Args) u32 {
            const heads: u32 = @truncate(a.p[6]);
            return a.n[3] / heads * ((a.n[0] + rowsOf(a) - 1) / rowsOf(a));
        }
        inline fn bring(t: u32, s: Shared, a: Args, kept: u64, key: u32, seen: u32) void {
            inline for (UpTo(4).all) |i| {
                const piece = t + i * crew;
                const place = @min(key + piece / 16, seen - 1) % a.n[7];
                const from = kept + 256 * @as(u64, place) + (piece % 16) * 16;
                const to = piece / 16 * pitch + (piece % 16) * 4;
                copy(16, s + to, a.p[1] + from);
                copy(16, s + keys * pitch + to, a.p[2] + from);
            }
            asm volatile ("cp.async.commit_group;" ::: .{ .memory = true });
        }
        inline fn run(t: u32, block: u32, a: Args, both: Shared) void {
            const heads: u32 = @truncate(a.p[6]);
            const rows = rowsOf(a);
            const runs = (a.n[0] + rows - 1) / rows;
            const query = (block % runs) * rows;
            const first = block / runs * heads;
            const last = @min(query + rows, a.n[0]) - 1;
            const kept = @as(u64, a.n[11] * a.n[10] + first / a.n[4]) * k.teams.Cell(.f16).whole(size, a.n[7]);
            const lane = t % 32;
            // The 16 lines of this warp.
            const mine = t / 32 * 16;
            const head = first + mine / rows;
            const row = query + mine % rows;

            inline for (UpTo(8).all) |i| {
                const piece = t + i * crew;
                const at_row = query + (piece / 16) % rows;
                const from = a.p[0] + 2 * ((@as(u64, first + piece / 16 / rows) * a.n[0] + @min(at_row, last)) * size + (piece % 16) * 8);
                k.putEight(both, piece / 16 * pitch + (piece % 16) * 4, k.eight(from));
            }
            wait();
            var q: [8][4]u32 = undefined;
            inline for (UpTo(8).all) |step| inline for (UpTo(4).all) |i| {
                const h = Hold.a(lane, i);
                q[step][i] = @bitCast(both[(mine + h[0]) * pitch + step * 8 + h[1] / 2]);
            };
            wait();
            var out: [16][4]f32 = @splat(@splat(0));
            // For the two lines a thread knows of.
            var most: [2]f32 = .{ -3.0e38, -3.0e38 };
            var sum: [2]f32 = .{ 0, 0 };
            // The first that the block's first row sees.
            var key: u32 = a.n[1] + query + 1 - @min(a.n[1] + query + 1, a.n[9]);
            const seen = a.n[1] + last + 1;
            var turn: u32 = 0;
            bring(t, both, a, kept, key, seen);
            while (key < seen) : (key += keys) {
                const s = both + turn;
                turn = stage - turn;
                if (key + keys < seen) {
                    bring(t, both + turn, a, kept, key + keys, seen);
                    arrived(1);
                } else arrived(0);
                wait();
                var c: [8][4]f32 = @splat(@splat(0));
                inline for (UpTo(8).all) |n| inline for (UpTo(4).all) |two| {
                    // Four pieces of 8 keys with 8 numbers each.
                    const y = gather(false, s + (n * 8 + lane % 8) * pitch + two * 16 + lane / 8 * 4);
                    k.tensor("f16", q[two * 2], .{ y[0], y[1] }, &c[n]);
                    k.tensor("f16", q[two * 2 + 1], .{ y[2], y[3] }, &c[n]);
                };
                var m = most;
                inline for (UpTo(8).all) |n| inline for (UpTo(4).all) |i| {
                    const h = Hold.c(lane, i);
                    const column = key + n * 8 + h[1];
                    const place = a.n[1] + row + h[0];
                    c[n][i] = if (column <= place and column < seen and place < column + a.n[9]) k.capped(c[n][i] * a.f[0], a.f[1]) else -3.0e38;
                    m[i >> 1] = @max(m[i >> 1], c[n][i]);
                };
                var by: [2]f32 = undefined;
                inline for (UpTo(2).all) |l| {
                    m[l] = @max(m[l], k.other(m[l], 1));
                    m[l] = @max(m[l], k.other(m[l], 2));
                    by[l] = k.exp(most[l] - m[l]);
                    most[l] = m[l];
                    sum[l] *= by[l];
                }
                inline for (UpTo(16).all) |n| inline for (UpTo(4).all) |i| {
                    out[n][i] *= by[i >> 1];
                };
                // As in `Attend`: what a thread holds of the scores is what it
                // needs of the shares.
                inline for (UpTo(4).all) |h2| {
                    var p: [4]u32 = undefined;
                    inline for (UpTo(4).all) |i| {
                        const l = i & 1;
                        const from = c[h2 * 2 + (i >> 1)];
                        const x = k.exp(from[l * 2] - most[l]);
                        const y = k.exp(from[l * 2 + 1] - most[l]);
                        sum[l] += x + y;
                        p[i] = k.toHalf(x) | (k.toHalf(y) << 16);
                    }
                    inline for (UpTo(8).all) |n| {
                        // Turned: 8 numbers of 8 keys, twice, and the next 8 numbers.
                        const v = gather(true, s + (keys + h2 * 16 + ((lane / 8) % 2) * 8 + lane % 8) * pitch + n * 8 + lane / 16 * 4);
                        k.tensor("f16", p, .{ v[0], v[1] }, &out[n * 2]);
                        k.tensor("f16", p, .{ v[2], v[3] }, &out[n * 2 + 1]);
                    }
                }
                wait();
            }
            inline for (UpTo(2).all) |l| {
                const all = sum[l] + k.other(sum[l], 1);
                const by = 1 / (all + k.other(all, 2));
                const to = row + lane / 4 + l * 8;
                if (to < a.n[0]) inline for (UpTo(16).all) |n| inline for (UpTo(2).all) |i| {
                    k.store(a.n[8], a.p[3], @as(u64, to) * a.n[5] + head * a.n[6] + n * 8 + (lane % 4) * 2 + i, out[n][l * 2 + i] * by);
                };
            }
        }
    };

    /// `Gaze` for answers with guesses, whose heads have 128 numbers, halves
    /// only: a token and the guesses after it see the same keys, so that up to
    /// 8 of them, a run, go along these together, a warp for each, and the keys
    /// are brought once. What it leaves, and where, is as for `Gaze`.
    /// p and n as there; p6: the runs, first row and number of rows of each;
    /// n11: how many. The rows of a run follow each other in one conversation.
    pub const watch = struct {
        pub const crew = 256;
        const keys = 64;
        const size = 128;
        const pitch = size / 2 + 4;
        const stage = 2 * keys * pitch;
        pub const words = 2 * stage;

        inline fn packsOf(a: Args) u32 {
            return a.n[3] / a.n[4] * ((a.n[4] + gaze_heads - 1) / gaze_heads);
        }
        inline fn own(a: Args) u32 {
            return a.n[11] * packsOf(a) * a.n[1];
        }
        /// And blocks as of `foresight`: p7, and in p8 how many pieces.
        pub fn blocks(a: Args) u32 {
            return own(a) + foresight.blocks(@intCast(a.p[8]));
        }
        inline fn run(t: u32, index: u32, a: Args, both: Shared) void {
            if (index >= own(a)) return foresight.bring(t, index - own(a), .{ a.p[7], 0, 0, 0 }, .{ @truncate(a.p[8]), 0, 0, 0 });
            const packs = packsOf(a);
            const span = index % a.n[1];
            const pack = (index / a.n[1]) % packs;
            const its = at(u32, a.p[6] + 8 * @as(u64, index / a.n[1] / packs));
            const query = its[0];
            const count = its[1];
            const each = (a.n[4] + gaze_heads - 1) / gaze_heads;
            const first = pack / each * a.n[4] + (pack % each) * gaze_heads;
            const heads = @min(gaze_heads, a.n[4] - (pack % each) * gaze_heads);
            const kept = @as(u64, k.placeGroup(a.p[4], query, a.n[10], pack / each)) * k.teams.Cell(.f16).whole(size, a.n[7]);
            const place = at(u32, a.p[4] + 8 * @as(u64, query))[1];
            const lane = t % 32;
            const warp = t / 32;
            // All that any row of the run sees, and the part of this block.
            const begin = place + 1 - @min(place + 1, a.n[9]);
            const sees = place + count - begin;
            const some = (sees + a.n[1] * keys - 1) / (a.n[1] * keys) * keys;
            var key = begin + @min(span * some, sees);
            const end = begin + @min((span + 1) * some, sees);

            inline for (UpTo(8).all) |i| {
                const piece = t + i * crew;
                const line = piece / 16;
                const from = a.p[0] + 2 * ((@as(u64, first + @min(line % 16, heads - 1)) * a.n[0] + query + @min(line / 16, count - 1)) * size + (piece % 16) * 8);
                k.putEight(both, line * pitch + (piece % 16) * 4, k.eight(from));
            }
            wait();
            var q: [8][4]u32 = undefined;
            inline for (UpTo(8).all) |step| inline for (UpTo(4).all) |i| {
                const h = Hold.a(lane, i);
                q[step][i] = @bitCast(both[(warp * 16 + h[0]) * pitch + step * 8 + h[1] / 2]);
            };
            wait();
            var out: [16][4]f32 = @splat(@splat(0));
            // For the two heads that a thread knows of.
            var most: [2]f32 = .{ -3.0e38, -3.0e38 };
            var sum: [2]f32 = .{ 0, 0 };
            var turn: u32 = 0;
            if (key < end) several.bring(t, both, a, kept, key, end);
            while (key < end) : (key += keys) {
                const s = both + turn;
                turn = stage - turn;
                if (key + keys < end) {
                    several.bring(t, both + turn, a, kept, key + keys, end);
                    arrived(1);
                } else arrived(0);
                wait();
                if (warp < count) {
                    var c: [8][4]f32 = @splat(@splat(0));
                    inline for (UpTo(8).all) |n| inline for (UpTo(4).all) |two| {
                        const y = gather(false, s + (n * 8 + lane % 8) * pitch + two * 16 + lane / 8 * 4);
                        k.tensor("f16", q[two * 2], .{ y[0], y[1] }, &c[n]);
                        k.tensor("f16", q[two * 2 + 1], .{ y[2], y[3] }, &c[n]);
                    };
                    var m = most;
                    inline for (UpTo(8).all) |n| inline for (UpTo(4).all) |i| {
                        const column = key + n * 8 + Hold.c(lane, i)[1];
                        const mine = place + warp;
                        c[n][i] = if (column <= mine and column < end and mine < column + a.n[9]) k.capped(c[n][i] * a.f[0], a.f[1]) else -3.0e38;
                        m[i >> 1] = @max(m[i >> 1], c[n][i]);
                    };
                    var by: [2]f32 = undefined;
                    inline for (UpTo(2).all) |l| {
                        m[l] = @max(m[l], k.other(m[l], 1));
                        m[l] = @max(m[l], k.other(m[l], 2));
                        by[l] = k.exp(most[l] - m[l]);
                        most[l] = m[l];
                        sum[l] *= by[l];
                    }
                    inline for (UpTo(16).all) |n| inline for (UpTo(4).all) |i| {
                        out[n][i] *= by[i >> 1];
                    };
                    inline for (UpTo(4).all) |h2| {
                        var p: [4]u32 = undefined;
                        inline for (UpTo(4).all) |i| {
                            const l = i & 1;
                            const from = c[h2 * 2 + (i >> 1)];
                            const x = k.exp(from[l * 2] - most[l]);
                            const y = k.exp(from[l * 2 + 1] - most[l]);
                            sum[l] += x + y;
                            p[i] = k.toHalf(x) | (k.toHalf(y) << 16);
                        }
                        inline for (UpTo(8).all) |n| {
                            const v = gather(true, s + (keys + h2 * 16 + ((lane / 8) % 2) * 8 + lane % 8) * pitch + n * 8 + lane / 16 * 4);
                            k.tensor("f16", p, .{ v[0], v[1] }, &out[n * 2]);
                            k.tensor("f16", p, .{ v[2], v[3] }, &out[n * 2 + 1]);
                        }
                    }
                }
                wait();
            }
            if (warp >= count) return;
            const to = at(f32, a.p[3] + 4 * @as(u64, ((query + warp) * packs + pack) * a.n[1] + span) * gaze_room);
            inline for (UpTo(2).all) |l| {
                const all = sum[l] + k.other(sum[l], 1);
                const whole = all + k.other(all, 2);
                const row = (lane / 4 + l * 8) * gaze_line;
                inline for (UpTo(16).all) |n| inline for (UpTo(2).all) |i| {
                    to[row + n * 8 + (lane % 4) * 2 + i] = out[n][l * 2 + i];
                };
                if (lane % 4 == 0) {
                    to[row + 128] = most[l];
                    to[row + 129] = whole;
                }
            }
        }
    };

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
    /// p: scores (f32), of each row 1 / temperature (f32) and a
    /// seed (u32, see `chance`), out (`Few`).
    /// n: words, length of a line of the scores, rows, 0, and from n4 on the
    /// words that end an answer, which go out apart; those that are not used
    /// are 0xffffffff. f0, f1: factor and limit of the scores, for the sum
    /// alone; what goes out is without them.
    pub const top = struct {
        /// Few rows leave the card room for many threads each, and many rows do
        /// not mind them.
        pub const crew = 512;
        const warps = crew / 32;
        const bins = 512;
        const steps = 32;
        /// Scores that a thread asks for before it needs the first, in pieces
        /// of four that lie together. A line may begin between two of these:
        /// then `skip` scores before it are read too.
        const ahead = 32;
        const near = 16;
        const Four = @Vector(4, f32);
        /// Which word the `j`-th of them is, those of `i`.
        inline fn wordOf(i: u32, j: u32) u32 {
            return i + j / near * (near * crew) + j % near;
        }
        inline fn some(from: u64, i: u32, count: u32) [ahead]f32 {
            var x: [ahead]f32 = undefined;
            inline for (UpTo(ahead / 4).all) |q| {
                const four: [4]f32 = at(Four, from)[@min(wordOf(i, q * 4) / 4, (count - 1) / 4)];
                inline for (UpTo(4).all) |l| x[q * 4 + l] = four[l];
            }
            return x;
        }
        // What the warps found, three numbers of each; what all know.
        const limit = 3 * warps;
        const taken = limit + 1;
        const first_bin = limit + 4;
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
        /// A random number for a word, from the exponential distribution. Of
        /// all words the one with the highest `score - log(chance)` is a draw
        /// by the shares exp(score): each waits so long for its turn, and the
        /// first one wins.
        pub inline fn chance(seed: u32, word: u32) f32 {
            var h = seed ^ (word *% 0x9E3779B1);
            h = (h ^ (h >> 16)) *% 0x85EBCA6B;
            h = (h ^ (h >> 13)) *% 0xC2B2AE35;
            h ^= h >> 16;
            const u = (@as(f32, @floatFromInt(h)) + 0.5) * 2.3283064365386963e-10;
            // Small ones decide, and 1 - u has no room for them.
            return if (u < 1e-3) u + u * u / 2 else -k.log(@max(1 - u, 1e-9));
        }
        inline fn highest(s: Shared, from: u32) f32 {
            var x = s[from];
            inline for (UpTo(warps).all) |i| x = @max(x, s[from + i]);
            return x;
        }
        inline fn run(t: u32, row: u32, a: Args, s: Shared) void {
            const skip: u32 = @truncate((@as(u64, row) * a.n[1]) % 4);
            const scores = a.p[0] + 4 * (@as(u64, row) * a.n[1] - skip);
            const count_all = a.n[0] + skip;
            const to = a.p[2] + @as(u64, row) * @sizeOf(Few);
            const by = at(f32, a.p[1] + 8 * @as(u64, row))[0];
            const seed = at(u32, a.p[1] + 8 * @as(u64, row))[1];
            const counts: Counts = @ptrCast(s);
            var most: f32 = -3.0e38;
            var bad: f32 = 0;
            var i = t * near;
            while (i < count_all) : (i += ahead * crew) {
                const x = some(scores, i, count_all);
                inline for (UpTo(ahead).all) |j| if (wordOf(i, j) < count_all and wordOf(i, j) >= skip) {
                    if (x[j] != x[j]) bad = 1;
                    if (!ends(a, wordOf(i, j) - skip)) most = @max(most, x[j]);
                };
            }
            most = k.mostOf32(most);
            bad = k.mostOf32(bad);
            if (t % 32 == 0) {
                s[t / 32] = most;
                s[warps + t / 32] = bad;
            }
            if (t < bins) counts[first_bin + t] = 0;
            wait();
            most = highest(s, 0);
            bad = highest(s, warps);
            i = t * near;
            while (i < count_all) : (i += ahead * crew) {
                const x = some(scores, i, count_all);
                inline for (UpTo(ahead).all) |j| if (wordOf(i, j) < count_all and wordOf(i, j) >= skip and !ends(a, wordOf(i, j) - skip)) {
                    const far = below(most, x[j]);
                    if (far < bins) _ = @atomicRmw(u32, &counts[first_bin + @as(u32, @intFromFloat(far))], .Add, 1, .monotonic);
                };
            }
            wait();
            if (t == 0) {
                var sum: u32 = 0;
                var bin: u32 = 0;
                while (bin < bins and sum + counts[first_bin + bin] <= tops) : (bin += 1) sum += counts[first_bin + bin];
                s[limit] = @floatFromInt(bin);
                counts[taken] = 0;
            }
            wait();
            const within = s[limit];
            const high = k.capped(most * a.f[0], a.f[1]);
            const ids = at(u32, to + @offsetOf(Few, "ids"));
            const values = at(f32, to + @offsetOf(Few, "values"));
            var left: f32 = -3.0e38;
            var mass: f32 = 0;
            var first: f32 = -3.0e38;
            var drawn: u32 = 0;
            i = t * near;
            while (i < count_all) : (i += ahead * crew) {
                const x = some(scores, i, count_all);
                inline for (UpTo(ahead).all) |j| if (wordOf(i, j) < count_all and wordOf(i, j) >= skip and !ends(a, wordOf(i, j) - skip)) {
                    if (below(most, x[j]) < within) {
                        const spot = @atomicRmw(u32, &counts[taken], .Add, 1, .monotonic);
                        ids[spot] = wordOf(i, j) - skip;
                        values[spot] = x[j];
                    } else {
                        left = @max(left, x[j]);
                        const score = (k.capped(x[j] * a.f[0], a.f[1]) - high) * by;
                        mass += k.exp(score);
                        if (seed != 0) {
                            const turn = score - k.log(chance(seed, wordOf(i, j) - skip));
                            if (turn > first) {
                                first = turn;
                                drawn = wordOf(i, j) - skip;
                            }
                        }
                    }
                };
            }
            left = k.mostOf32(left);
            mass = k.sumOf32(mass);
            const its = first;
            first = k.mostOf32(first);
            wait();
            const count = counts[taken];
            if (t % 32 == 0) {
                s[t / 32] = left;
                s[warps + t / 32] = mass;
                s[2 * warps + t / 32] = first;
            }
            wait();
            // (two that wait equally long: either)
            if (seed != 0 and its == highest(s, 2 * warps)) at(u32, to + @offsetOf(Few, "drawn"))[0] = drawn;
            if (t < most_ends) {
                const id = @as([12]u32, a.n)[4 + t];
                at(f32, to + @offsetOf(Few, "ends"))[t] = if (id < a.n[0]) at(f32, scores)[skip + id] else -3.0e38;
            }
            if (t == 0) {
                at(u32, to + @offsetOf(Few, "count"))[0] = count;
                at(u32, to + @offsetOf(Few, "broken"))[0] = if (bad != 0) 1 else 0;
                at(f32, to + @offsetOf(Few, "most"))[0] = most;
                at(f32, to + @offsetOf(Few, "left"))[0] = highest(s, 0);
                mass = 0;
                inline for (UpTo(warps).all) |k_| mass += s[warps + k_];
                at(f32, to + @offsetOf(Few, "mass"))[0] = mass;
            }
        }
    };
};
pub const Team = enum { readied, several, watch, level, gate, settle, even16, even32, even64, even128, top, gaze_f16, gaze_q8, gaze_q4, tile8_f16, tile8_bf16, tile8_q4_0, tile8_q8_0, tile8_q4_k, tile8_q5_k, tile8_q6_k, tile16_f16, tile16_bf16, tile16_q4_0, tile16_q8_0, tile16_q4_k, tile16_q5_k, tile16_q6_k, tile32_f16, tile32_bf16, tile32_q4_0, tile32_q8_0, tile32_q4_k, tile32_q5_k, tile32_q6_k, tile64_f16, tile64_bf16, tile64_q4_0, tile64_q8_0, tile64_q4_k, tile64_q5_k, tile64_q6_k, tile128_f16, tile128_bf16, tile128_q4_0, tile128_q8_0, tile128_q4_k, tile128_q5_k, tile128_q6_k, whole8_q4_0, whole8_q8_0, whole8_q4_k, whole8_q5_k, whole8_q6_k, whole16_q4_0, whole16_q8_0, whole16_q4_k, whole16_q5_k, whole16_q6_k, whole32_q4_0, whole32_q8_0, whole32_q4_k, whole32_q5_k, whole32_q6_k, whole64_q4_0, whole64_q8_0, whole64_q4_k, whole64_q5_k, whole64_q6_k };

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
    if (card and @import("root") == @This()) {
        for (std.enums.values(Kernel)) |x| @export(&Entry(@tagName(x), false).start, .{ .name = "decoder_" ++ @tagName(x) });
        for (std.enums.values(Team)) |x| @export(&Entry(@tagName(x), true).start, .{ .name = "decoder_" ++ @tagName(x) });
    }
}

test "the rooms of the serving kernels fit a block, and the tiles hold their rows" {
    // Every card has 48 KB for the threads of a block.
    inline for (comptime std.enums.values(Team)) |x| try std.testing.expect(4 * @field(teams, @tagName(x)).words <= if (@hasDecl(@field(teams, @tagName(x)), "crew")) 72 << 10 else 48 << 10);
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
    try std.testing.expectEqual(4, tileOf(65).?);
    try std.testing.expect(tileOf(129) == null);
}
