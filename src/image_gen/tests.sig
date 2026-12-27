const std = @import("std");
const text = @import("text_encoder.sig");

fn pieces(comptime line: []const u8, comptime want: []const []const u8) !void {
    var at: usize = 0;
    for (want) |w| {
        const n = text.pieceLength(line[at..]);
        try std.testing.expectEqualStrings(w, line[at..][0..n]);
        at += n;
    }
    try std.testing.expectEqual(line.len, at);
}

test "a prompt is split as the model's tokenizer does it" {
    try pieces("A red  fox, isn't it?", &.{ "A", " red", " ", " fox", ",", " isn", "'t", " it", "?" });
    try pieces("in 1234\n\n  x ", &.{ "in", " ", "1", "2", "3", "4", "\n\n", " ", " x", " " });
    try pieces("a\t\"GOOD\"!\r\n", &.{ "a", "\t", "\"GOOD", "\"!\r\n" });
    // A mark is not a letter to it.
    try pieces("\u{928}\u{92e}\u{938}\u{94d}\u{924}\u{947}", &.{ "\u{928}\u{92e}\u{938}", "\u{94d}\u{924}", "\u{947}" });
}

const tiles = @import("tiles.sig");
const kernels = @import("kernels.sig");

/// The tensor cores' instruction, played for the 32 threads of a warp.
fn tensor(a: *const [32][4]u32, b: *const [32][2]u32, c: *[32][4]f32) void {
    const H = tiles.Hold;
    var x: [16][16]f32 = undefined;
    var y: [16][8]f32 = undefined;
    for (0..32) |t| {
        const lane: u32 = @intCast(t);
        for (a[t], 0..) |r, i| for (0..2) |j| {
            const h = H.a(lane, @intCast(i));
            x[h[0]][h[1] + j] = @as(f16, @bitCast(@as(u16, @truncate(r >> @intCast(j * 16)))));
        };
        for (b[t], 0..) |r, i| for (0..2) |j| {
            const h = H.b(lane, @intCast(i));
            y[h[0] + j][h[1]] = @as(f16, @bitCast(@as(u16, @truncate(r >> @intCast(j * 16)))));
        };
    }
    for (c, 0..) |*rs, t| for (rs, 0..) |*r, i| {
        const h = H.c(@intCast(t), @intCast(i));
        for (0..16) |k| r.* += x[h[0]][k] * y[k][h[1]];
    };
}

fn fill(out: []f16, seed: u64) void {
    var r: std.Random.DefaultPrng = .init(seed);
    for (out) |*x| x.* = @floatCast(r.random().floatNorm(f32) * 0.5);
}

/// All blocks of a product, one thread after the other.
fn play(comptime From: type, a: kernels.Args, shared: *align(16) [From.words]u16, sums: *[tiles.threads]tiles.Product.Sums) void {
    @setEvalBranchQuota(100_000);
    const P = tiles.Product;
    const v = From.view(a);
    for (0..P.blocks(v)) |g| {
        const group: u32 = @intCast(g);
        sums.* = @splat(@splat(@splat(@splat(0))));
        var k: u32 = 0;
        while (k < v.n[0]) : (k += P.depth) {
            for (0..tiles.threads) |t| From.bring(@intCast(t), group, a, k, shared);
            for (0..P.depth / 16) |step| for (0..4) |warp| {
                inline for (0..4) |m| inline for (0..8) |n| {
                    var l: [32][4]u32 = undefined;
                    var r: [32][2]u32 = undefined;
                    var c: [32][4]f32 = undefined;
                    for (0..32) |i| {
                        const t: u32 = @intCast(warp * 32 + i);
                        l[i] = P.left(t, m, @intCast(step * 16), shared);
                        r[i] = P.right(t, n, @intCast(step * 16), shared);
                        c[i] = sums[t][m][n];
                    }
                    tensor(&l, &r, &c);
                    for (0..32) |i| sums[warp * 32 + i][m][n] = c[i];
                };
            };
        }
        for (0..tiles.threads) |t| P.leave(@intCast(t), group, v, &sums[t]);
    }
}

test "tiles: a convolution reads what `around` lays out" {
    const wide = 19;
    const high = 9;
    const deep = 16;
    const columns = 130;
    const S = struct {
        var pictures: [3][high * wide * deep]f16 align(16) = undefined;
        var w: [columns * 27 * deep]f16 align(16) = undefined;
        var rows: [4 * high * wide * 27 * deep]f16 = undefined;
        var out: [4 * high * wide * columns]f32 = undefined;
        var shared: [tiles.Convolution.words]u16 align(16) = undefined;
        var c: [tiles.threads]tiles.Product.Sums = undefined;
    };
    for (&S.pictures, 11..) |*p, seed| fill(p, seed);
    fill(&S.w, 14);
    const half = @intFromEnum(kernels.Type.f16);
    const p = [3]u64{ @intFromPtr(&S.pictures[0]), @intFromPtr(&S.pictures[1]), @intFromPtr(&S.pictures[2]) };
    const Case = struct { seen: [3]u64, side: u32 = 3, pictures: u32 = 3, step: u32 = 1, zoom: u32 = 1, even: bool = false, first: u32 = 0, wide: u32 = wide, high: u32 = high };
    for ([_]Case{
        .{ .seen = p },
        .{ .seen = .{ 0, 0, p[2] }, .first = 2, .high = 7 },
        .{ .seen = .{ 0, p[1], p[2] }, .side = 1 },
        .{ .seen = .{ p[1], p[1], p[1] }, .pictures = 1, .step = 2, .wide = wide / 2, .high = high / 2 },
        .{ .seen = .{ p[1], p[1], p[1] }, .pictures = 1, .step = 2, .even = true, .wide = (wide + 1) / 2, .high = (high + 1) / 2 },
        .{ .seen = .{ p[1], p[1], p[1] }, .pictures = 1, .zoom = 2, .wide = wide * 2, .high = high * 2 },
    }) |case| {
        const inner = case.pictures * case.side * case.side * deep;
        const pixels = case.wide * case.high;
        const rows = S.rows[0 .. pixels * inner];
        for (0..rows.len) |i| if (case.pictures == 3) {
            kernels.list.around_time(@intCast(i), .{ .p = .{ case.seen[0], case.seen[1], case.seen[2], @intFromPtr(rows.ptr), 0, 0 }, .n = .{ wide, high, deep, half, case.first, case.side, half, 0, 0, 0 } });
        } else {
            kernels.list.around(@intCast(i), .{ .p = .{ case.seen[0], 0, @intFromPtr(rows.ptr), 0, 0, 0 }, .n = .{ wide, high, deep, half, case.first, case.step, case.zoom, case.wide, half, @intFromBool(case.even) } });
        };
        @memset(&S.out, -7);
        play(tiles.Convolution, .{
            .p = .{ case.seen[0], case.seen[1], case.seen[2], @intFromPtr(&S.w), @intFromPtr(&S.out), 0 },
            .n = .{ wide, high, deep, case.first, tiles.Convolution.shape(case.side, case.pictures, case.step, case.zoom) | (if (case.even) tiles.Convolution.even else 0), columns, 2, pixels, case.wide, 0 },
        }, &S.shared, &S.c);
        for (0..pixels) |r| for (0..columns) |c| {
            var want: f32 = 0;
            for (rows[r * inner ..][0..inner], S.w[c * inner ..][0..inner]) |x, y| want += @as(f32, x) * y;
            try std.testing.expectApproxEqAbs(want, S.out[r * columns + c], 1e-3);
        };
        for (S.out[pixels * columns ..]) |x| try std.testing.expectEqual(-7, x);
    }
}

test "tiles: a product as the threads of the card make it" {
    for ([_]u32{ 1, 2, 8 }) |together| try productTest(together);
}
fn productTest(together: u32) !void {
    @setEvalBranchQuota(100_000);
    const P = tiles.Product;
    const rows = 3 * 128 + 13;
    const columns = 266;
    const inner = 80;
    const S = struct {
        var x: [rows * (inner + 8)]f16 align(16) = undefined;
        var w: [columns * inner]f16 align(16) = undefined;
        var out: [rows * (columns + 3)]f32 = @splat(-7);
        var shared: [P.words]u16 align(16) = undefined;
        var c: [tiles.threads]P.Sums = undefined;
    };
    fill(&S.x, 1);
    fill(&S.w, 2);
    const a: kernels.Args = .{ .p = .{ @intFromPtr(&S.x), @intFromPtr(&S.w), @intFromPtr(&S.out), 0, 0, 0 }, .n = .{ inner, columns, rows, inner + 8, inner, columns + 3, together, 0, 0, 0 } };
    @memset(&S.out, -7);
    play(P, a, &S.shared, &S.c);
    for (0..rows) |r| for (0..columns + 3) |c| {
        const got = S.out[r * (columns + 3) + c];
        if (c >= columns) {
            try std.testing.expectEqual(-7, got);
            continue;
        }
        var want: f32 = 0;
        for (0..inner) |k| want += @as(f32, S.x[r * (inner + 8) + k]) * S.w[c * inner + k];
        try std.testing.expectApproxEqAbs(want, got, 1e-4);
    };
}

fn attentionTest(comptime A: type, comptime lanes: u32, comptime heads: u32, comptime share: u32, comptime causal: bool) !void {
    @setEvalBranchQuota(100_000);
    const queries = 70;
    const keys = if (causal) queries else 45;
    const S = struct {
        var q: [heads * queries * lanes]f16 align(16) = undefined;
        var k: [heads / share * keys * lanes]f16 align(16) = undefined;
        var v: [heads / share * keys * lanes]f16 align(16) = undefined;
        var out: [queries * heads * lanes]f32 = undefined;
        var shared: [A.words]u16 align(16) = undefined;
        var state: [tiles.threads]A.State = undefined;
        var c: [tiles.threads]A.Scores = undefined;
        var most: [tiles.threads][2]f32 = undefined;
        var p: [tiles.threads][2][4]u32 = undefined;
    };
    fill(&S.q, 3);
    fill(&S.k, 4);
    fill(&S.v, 5);
    // Large enough that shares differ much.
    for (&S.q) |*x| x.* *= 6;
    const factor = 1 / @sqrt(@as(f32, lanes));
    const a: kernels.Args = .{
        .p = .{ @intFromPtr(&S.q), @intFromPtr(&S.k), @intFromPtr(&S.v), @intFromPtr(&S.out), 0, 0 },
        .n = .{ queries, keys, lanes, heads, share, heads * lanes, @intFromBool(causal), 0, 0, 0 },
        .f = .{ factor, 0 },
    };
    for (0..A.blocks(a)) |g| {
        const group: u32 = @intCast(g);
        S.state = @splat(.{});
        var key: u32 = 0;
        while (key < keys) : (key += A.keys) {
            S.c = @splat(@splat(@splat(0)));
            var lane: u32 = 0;
            while (lane < lanes) : (lane += A.part) {
                for (0..tiles.threads) |i| {
                    const t: u32 = @intCast(i);
                    A.bringQueries(t, group, a, lane, &S.shared);
                    A.bringKeys(t, group, a, key, lane, lane == 0, &S.shared);
                }
                for (0..A.part / 16) |step| for (0..4) |warp| inline for (0..4) |n| {
                    var l: [32][4]u32 = undefined;
                    var r: [32][2]u32 = undefined;
                    var c: [32][4]f32 = undefined;
                    for (0..32) |i| {
                        const t: u32 = @intCast(warp * 32 + i);
                        l[i] = A.query(t, @intCast(step * 16), &S.shared);
                        r[i] = A.keyOf(t, n, @intCast(step * 16), &S.shared);
                        c[i] = S.c[t][n];
                    }
                    tensor(&l, &r, &c);
                    for (0..32) |i| S.c[warp * 32 + i][n] = c[i];
                };
            }
            for (0..tiles.threads) |t| S.most[t] = A.peak(@intCast(t), group, a, key, &S.c[t]);
            for (0..tiles.threads) |t| {
                var m = S.most[t / 4 * 4];
                for (1..4) |i| for (&m, S.most[t / 4 * 4 + i]) |*x, y| {
                    x.* = @max(x.*, y);
                };
                S.p[t] = A.shares(&S.state[t], m, &S.c[t], false);
            }
            for (0..4) |warp| inline for (0..2) |half| inline for (0..A.part / 8) |n| {
                var l: [32][4]u32 = undefined;
                var r: [32][2]u32 = undefined;
                var c: [32][4]f32 = undefined;
                for (0..32) |i| {
                    const t: u32 = @intCast(warp * 32 + i);
                    l[i] = S.p[t][half];
                    r[i] = A.valueOf(t, n, half, &S.shared);
                    c[i] = S.state[t].out[n];
                }
                tensor(&l, &r, &c);
                for (0..32) |i| S.state[warp * 32 + i].out[n] = c[i];
            };
        }
        for (0..tiles.threads) |t| {
            var whole: [2]f32 = .{ 0, 0 };
            for (0..4) |i| for (&whole, S.state[t / 4 * 4 + i].sum) |*x, y| {
                x.* += y;
            };
            A.leave(@intCast(t), group, a, &S.state[t], whole);
        }
    }
    for (0..heads) |h| for (0..queries) |q| {
        var scores: [keys]f64 = undefined;
        var most: f64 = -1e30;
        const seen = if (causal) q + 1 else keys;
        for (scores[0..seen], 0..) |*s, k| {
            s.* = 0;
            for (0..lanes) |l| s.* += @as(f64, S.q[(h * queries + q) * lanes + l]) * S.k[(h / share * keys + k) * lanes + l];
            s.* *= factor;
            most = @max(most, s.*);
        }
        var sum: f64 = 0;
        for (scores[0..seen]) |*s| {
            s.* = @exp(s.* - most);
            sum += s.*;
        }
        for (0..lanes) |l| {
            var want: f64 = 0;
            for (scores[0..seen], 0..) |s, k| want += s / sum * S.v[(h / share * keys + k) * lanes + l];
            try std.testing.expectApproxEqAbs(want, S.out[(q * heads + h) * lanes + l], 2e-3);
        }
    };
}

test "tiles: attention as the threads of the card make it" {
    try attentionTest(tiles.Attention, 128, 2, 1, false);
    try attentionTest(tiles.Attention, 128, 4, 2, true);
    try attentionTest(tiles.Attention, 512, 1, 1, false);
    try attentionTest(tiles.AttentionOf(64), 64, 3, 1, false);
    try attentionTest(tiles.AttentionOf(64), 192, 2, 1, true);
}

test "weights with scales become numbers" {
    const whole = [_]i8{ 3, -4, 127, -127, 0, 1 };
    const small = [_]u8{ 0x38, 0xb8, 0x40, 0x07, 0x08, 0x7f };
    const scales = [_]f32{ 2, 0.5 };
    var out: [6]f32 = undefined;
    const f32s = @intFromEnum(kernels.Type.f32);
    // A scale for three each.
    for (0..6) |i| kernels.list.unpack(@intCast(i), .{ .p = .{ @intFromPtr(&whole), @intFromPtr(&out), @intFromPtr(&scales), 0, 0, 0 }, .n = .{ @intFromEnum(kernels.Type.i8), f32s, 3, 0, 0, 0, 0, 0, 0, 0 } });
    try std.testing.expectEqualSlices(f32, &.{ 6, -8, 254, -63.5, 0, 0.5 }, &out);
    // 1, -1, 2, the largest below the usual ones, the first of those, none.
    for (0..6) |i| kernels.list.unpack(@intCast(i), .{ .p = .{ @intFromPtr(&small), @intFromPtr(&out), 0, 0, 0, 0 }, .n = .{ @intFromEnum(kernels.Type.f8), f32s, 0, 0, 0, 0, 0, 0, 0, 0 } });
    try std.testing.expectEqualSlices(f32, &.{ 1, -1, 2, 0.013671875, 0.015625 }, out[0..5]);
    try std.testing.expect(std.math.isNan(out[5]));
}

test "gelu, exactly" {
    // Four values of x / 2 (1 + erf(x / sqrt 2)).
    var x = [_]f32{ -3, -1, 0, 1 };
    var y: [4]f32 = undefined;
    for (0..4) |i| kernels.list.gelu_exact(@intCast(i), .{ .p = .{ @intFromPtr(&x), 0, 0, @intFromPtr(&y), 0, 0 }, .n = .{ 4, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    for ([_]f32{ -0.0040496940, -0.1586552539, 0, 0.8413447461 }, y) |want, got| try std.testing.expectApproxEqAbs(want, got, 1e-6);
}

test "two pictures as one" {
    var a = [_]f32{ 1, 2, 3, 4 };
    var b = [_]f32{ 5, 6 };
    var out: [6]f32 = undefined;
    for (0..6) |i| kernels.list.join(@intCast(i), .{ .p = .{ @intFromPtr(&a), @intFromPtr(&b), @intFromPtr(&out), 0, 0, 0 }, .n = .{ 2, 1, 0, 0, 0, 0, 0, 0, 0, 0 } });
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 5, 3, 4, 6 }, &out);
}
