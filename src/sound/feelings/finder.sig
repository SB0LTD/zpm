//! Finds how each feeling moves a voice, from the voices of many recordings
//! that say who speaks and how. For feelings_tool.sig.
//!
//! A direction is the mean, over speakers, of how far one speaker's
//! recordings with a feeling lie from the same speaker's without: who speaks
//! falls out. To hear a feeling in the voice of somebody unknown, it is
//! weighed against how recordings differ otherwise (Fisher's linear
//! discriminant). How sure it may be, speakers tell that it did not learn
//! from.
const std = @import("std");
const numbers = @import("numbers.sig");
const thinker = @import("thinker.sig");
const feelings = @import("feelings.sig");
const wide = thinker.likeness;
const count = feelings.count;
const Voice = feelings.Voice;

pub const max_recordings = 1 << 15;
pub const max_speakers = 2048;
/// Kinds of recordings: the feelings in their order, and none.
pub const kinds = count + 1;
pub const none = count;
const parts = 5;

pub const Error = error{ TooMany, NoSpeakers, Singular };
pub const Found = struct {
    /// Speakers heard with each feeling and without one.
    speakers: [count]u32,
    /// Recordings of speakers it did not learn from: how many were heard,
    /// and how many of them rightly, for each kind.
    heard: [kinds]u32,
    right: [kinds]u32,
    sure: f32,
};

/// About 45 MB, keep it static. Begins with `n` = 0 and `speakers` = 0.
pub const Finder = struct {
    n: usize,
    speakers: usize,
    voice: [max_recordings]Voice,
    kind: [max_recordings]u8,
    speaker: [max_recordings]u16,
    /// Sums for each speaker and kind.
    sum: [max_speakers][kinds]Voice,
    many: [max_speakers][kinds]u32,
    fits: [max_recordings][kinds]f32,
    spread: [wide][wide]f64,

    pub fn add(self: *Finder, voice: *const Voice, kind: usize, speaker: usize) Error!void {
        if (self.n == max_recordings or speaker >= max_speakers) return error.TooMany;
        self.voice[self.n] = voice.*;
        self.kind[self.n] = @intCast(kind);
        self.speaker[self.n] = @intCast(speaker);
        self.n += 1;
        self.speakers = @max(self.speakers, speaker + 1);
    }

    /// `missing` names the feeling that nobody has, after `NoSpeakers`.
    pub fn find(self: *Finder, out: *feelings.Directions, missing: *usize) Error!Found {
        for (0..self.speakers) |s| {
            self.sum[s] = @splat(@splat(0));
            self.many[s] = @splat(0);
        }
        for (0..self.n) |i| {
            numbers.addTimes(&self.sum[self.speaker[i]][self.kind[i]], 1, &self.voice[i]);
            self.many[self.speaker[i]][self.kind[i]] += 1;
        }
        var found: Found = .{ .speakers = @splat(0), .heard = @splat(0), .right = @splat(0), .sure = 1 };
        for (self.many[0..self.speakers]) |*m| if (m[none] != 0) for (&found.speakers, m[0..count]) |*x, y| {
            x.* += @intFromBool(y != 0);
        };
        // A fifth of the speakers at a time is heard by what the others taught.
        var heard: usize = 0;
        for (0..parts) |part| {
            var skipped: usize = 0;
            self.learn(part, out, &skipped) catch continue;
            for (0..self.n) |i| if (self.speaker[i] % parts == part) {
                const f = &self.fits[heard];
                // (kinds lie beside the fits, in the place of the last)
                out.fit(&self.voice[i], f[0..count]);
                f[none] = @floatFromInt(self.kind[i]);
                heard += 1;
            };
        }
        var best = -std.math.inf(f64);
        for ([_]f32{ 0.02, 0.05, 0.1, 0.15, 0.2, 0.3, 0.4, 0.5, 0.7, 1 }) |sure| {
            var all: f64 = 0;
            for (self.fits[0..heard]) |*f| {
                var share: [kinds]f32 = undefined;
                for (share[0..count], f[0..count]) |*y, x| y.* = sure * x;
                share[none] = 0;
                numbers.softmax(&share);
                all += @log(@max(1e-9, share[@intFromFloat(f[none])]));
            }
            if (heard != 0 and all > best) {
                best = all;
                found.sure = sure;
            }
        }
        for (self.fits[0..heard]) |*f| {
            const kind: usize = @intFromFloat(f[none]);
            f[none] = 0;
            found.heard[kind] += 1;
            found.right[kind] += @intFromBool(std.mem.indexOfMax(f32, f) == kind);
        }
        try self.learn(null, out, missing);
        for (&out.ear, &out.less) |*e, *l| {
            for (e) |*x| x.* *= found.sure;
            l.* *= found.sure;
        }
        return found;
    }

    /// From all speakers but those of `without`.
    fn learn(self: *Finder, without: ?usize, out: *feelings.Directions, missing: *usize) Error!void {
        out.* = .{};
        var plain: f32 = 0;
        var with: [count]f32 = @splat(0);
        for (0..self.speakers) |s| {
            if (s % parts == without) continue;
            const m = &self.many[s];
            if (m[none] == 0) continue;
            const each = 1 / @as(f32, @floatFromInt(m[none]));
            numbers.addTimes(&out.neutral, each, &self.sum[s][none]);
            plain += 1;
            for (0..count) |k| if (m[k] != 0) {
                numbers.addTimes(&out.way[k], 1 / @as(f32, @floatFromInt(m[k])), &self.sum[s][k]);
                numbers.addTimes(&out.way[k], -each, &self.sum[s][none]);
                with[k] += 1;
            };
        }
        for (with, &out.way, 0..) |n, *w, k| {
            if (n == 0) {
                missing.* = k;
                return error.NoSpeakers;
            }
            for (w) |*x| x.* /= n;
        }
        for (&out.neutral) |*x| x.* /= plain;

        // How recordings of one kind lie around where they should.
        self.spread = @splat(@splat(0));
        var all: f64 = 0;
        for (0..self.n) |i| {
            if (self.speaker[i] % parts == without) continue;
            var off = self.voice[i];
            numbers.addTimes(&off, -1, &out.neutral);
            if (self.kind[i] != none) numbers.addTimes(&off, -1, &out.way[self.kind[i]]);
            for (&self.spread, off, 0..) |*row, a, r| for (row[0 .. r + 1], off[0 .. r + 1]) |*y, b| {
                y.* += @as(f64, a) * b;
            };
            all += 1;
        }
        var mean: f64 = 0;
        for (&self.spread, 0..) |*row, r| mean += row[r] / all / wide;
        if (!(mean > 0)) return error.Singular;
        // Few recordings tell little of how two numbers go together.
        const doubt = @min(0.5, 0.05 + 100 / (100 + all));
        for (&self.spread, 0..) |*row, r| for (row[0 .. r + 1], 0..) |*y, c| {
            y.* = if (c == r) y.* / all + 0.01 * mean else (1 - doubt) * y.* / all;
        };
        try root(&self.spread);
        for (&out.ear, &out.less, &out.way) |*e, *l, *w| {
            solve(&self.spread, w, e);
            l.* = 0.5 * numbers.dot(e, w);
        }
    }
};

/// The lower half of a symmetric matrix to its Cholesky root, in place.
fn root(m: *[wide][wide]f64) error{Singular}!void {
    for (0..wide) |r| for (0..r + 1) |c| {
        var x = m[r][c];
        for (m[r][0..c], m[c][0..c]) |a, b| x -= a * b;
        if (r != c) {
            m[r][c] = x / m[c][c];
        } else {
            if (!(x > 0)) return error.Singular;
            m[r][r] = @sqrt(x);
        }
    };
}
/// y with (root root') y = x.
fn solve(m: *const [wide][wide]f64, x: *const Voice, y: *Voice) void {
    var z: [wide]f64 = undefined;
    for (0..wide) |r| {
        var v: f64 = x[r];
        for (m[r][0..r], z[0..r]) |a, b| v -= a * b;
        z[r] = v / m[r][r];
    }
    var r: usize = wide;
    while (r > 0) {
        r -= 1;
        for (r + 1..wide) |k| z[r] -= m[k][r] * z[k];
        z[r] /= m[r][r];
    }
    for (y, z) |*a, b| a.* = @floatCast(b);
}

test "feelings finder: who speaks falls out" {
    const S = struct {
        var finder: Finder = undefined;
        var out: feelings.Directions = .{};
    };
    const t = std.testing;
    const f = &S.finder;
    f.n = 0;
    f.speakers = 0;
    var seed = std.Random.DefaultPrng.init(3);
    const random = seed.random();
    var way: [count]Voice = undefined;
    for (&way) |*w| for (w) |*x| {
        x.* = 0.05 * (random.float(f32) - 0.5);
    };
    for (0..30) |speaker| {
        var who: Voice = undefined;
        for (&who) |*x| x.* = 0.3 * (random.float(f32) - 0.5);
        for (0..kinds) |kind| for (0..4) |_| {
            var voice = who;
            if (kind != none) numbers.addTimes(&voice, 1, &way[kind]);
            for (&voice) |*x| x.* += 0.01 * (random.float(f32) - 0.5);
            try f.add(&voice, kind, speaker);
        };
    }
    var missing: usize = 99;
    const found = try f.find(&S.out, &missing);
    for (&way, &S.out.way) |*a, *b| for (a, b) |x, y| try t.expectApproxEqAbs(x, y, 0.003);
    for (found.speakers, found.heard[0..count]) |n, heard| try t.expect(n == 30 and heard == 120);
    // Feelings are small beside what speakers differ by, and still heard.
    var right: u32 = 0;
    for (found.right) |x| right += x;
    try t.expect(right > 4 * 120);

    // Nobody is melancholic.
    var n: usize = 0;
    for (0..f.n) |i| if (f.kind[i] != 5) {
        f.kind[n] = f.kind[i];
        f.speaker[n] = f.speaker[i];
        f.voice[n] = f.voice[i];
        n += 1;
    };
    f.n = n;
    try t.expectError(error.NoSpeakers, f.find(&S.out, &missing));
    try t.expectEqual(@as(usize, 5), missing);
}
test "feelings finder: a matrix undone" {
    const S = struct {
        var m: [wide][wide]f64 = undefined;
        var kept: [wide][wide]f64 = undefined;
    };
    for (&S.m, 0..) |*row, r| for (row, 0..) |*x, c| {
        const apart: f64 = @floatFromInt(@max(r, c) - @min(r, c));
        x.* = @exp(-apart / 3) + @as(f64, if (r == c) 0.5 else 0);
    };
    S.kept = S.m;
    try root(&S.m);
    var x: Voice = undefined;
    for (&x, 0..) |*v, i| v.* = @floatFromInt(i % 5);
    var y: Voice = undefined;
    solve(&S.m, &x, &y);
    for (0..wide) |r| {
        var sum: f64 = 0;
        for (S.kept[r], y) |a, b| sum += a * b;
        try std.testing.expectApproxEqAbs(@as(f64, x[r]), sum, 1e-4);
    }
}
