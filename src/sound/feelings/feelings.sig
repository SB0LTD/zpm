//! Eight feelings as directions among voices, and how much of each a voice
//! gets, a recording shows or a text tells.
//!
//! The numbers that ZONOS3-Mini knows a voice by (impression.sig) also say in
//! which mood it speaks. A direction is how a speaker's numbers change
//! between calm reading and a feeling, over many speakers; added to a voice,
//! it speaks so. That way, and that the sum is brought back to the voice's
//! own length, are the makers' (docs/guide.md and tts/steering.py in
//! https://github.com/Zyphra/ZONOS3-Mini, MIT License, Copyright (c) 2026
//! Zyphra, Inc.). Their ready directions are not used: they were taken from
//! recordings that may not be used in business. Ours come from
//! tools/feelings_tool.sig, from recordings with a free licence.
const std = @import("std");
const gen = @import("image_gen");
const numbers = @import("numbers.sig");
const thinker = @import("thinker.sig");
const weights = gen.weights;

pub const Feeling = enum { happy, angry, sad, afraid, disgusted, melancholic, surprised, calm };
pub const count = @typeInfo(Feeling).@"enum".field_names.len;
pub const Mix = [count]f32;
const wide = thinker.likeness;
pub const Voice = [wide]f32;

/// A direction this many times is the strongest that can be asked for. By the
/// makers' own numbers a voice speaks clearly with a feeling at 2, and at 4
/// one text in eight fell apart.
pub const full = 3.0;

/// The file of feelings_tool.sig that comes with the program. Empty until
/// it was made: then the engine wants it beside itself.
pub const found align(8) = @embedFile("found.safetensors").*;

/// The model's ready voices, each a tensor of its name (feelings_voices.py).
pub const ready align(8) = @embedFile("voices.safetensors").*;

/// What feelings_tool.sig found.
pub const Directions = struct {
    way: [count]Voice = @splat(@splat(0)),
    /// The mean of all who read without a feeling.
    neutral: Voice = @splat(0),
    /// How well a voice, less `neutral`, fits each feeling and not none:
    /// its product with `ear`, less `less`.
    ear: [count]Voice = @splat(@splat(0)),
    less: [count]f32 = @splat(0),

    pub fn read(self: *Directions, bytes: []const u8) weights.Error!void {
        var file: weights.SafetensorsOf(8) = .{};
        try file.open(bytes);
        for ([_][]const u8{ "directions", "ears" }, [_]*[count]Voice{ &self.way, &self.ear }) |name, to| {
            const all = try numbers.plain(try file.tensor(name, &.{ count, wide }));
            for (to, 0..) |*w, i| @memcpy(w, all[i * wide ..][0..wide]);
        }
        @memcpy(&self.neutral, try numbers.plain(try file.tensor("neutral", &.{wide})));
        @memcpy(&self.less, try numbers.plain(try file.tensor("less", &.{count})));
        for (&self.way) |*w| try whole(w);
        for (&self.ear) |*w| try whole(w);
        try whole(&self.neutral);
        try whole(&self.less);
    }
    fn whole(some: []const f32) weights.Error!void {
        for (some) |x| if (!std.math.isFinite(x)) return weights.wrong("the directions hold broken numbers", .{});
    }
    pub const file_values = (2 * count + 1) * wide + count;
    /// As a safetensors file. `about` says where the recordings came from;
    /// letters that JSON would need marks for become blanks.
    pub fn write(self: *const Directions, about: []const u8, out: []u8) error{NoSpaceLeft}![]u8 {
        const four = 4 * wide;
        var text: [2000]u8 = undefined;
        const clean = text[0..@min(about.len, text.len)];
        for (clean, about[0..clean.len]) |*y, x| y.* = if (x < ' ' or x > '~' or x == '"' or x == '\\') ' ' else x;
        const head = try std.fmt.bufPrint(out[8..], "{{\"__metadata__\":{{\"made_by\":\"feelings_tool\",\"order\":\"happy, angry, sad, afraid, disgusted, melancholic, surprised, calm\",\"recordings\":\"{s}\"}}," ++
            "\"directions\":{{\"dtype\":\"F32\",\"shape\":[{d},{d}],\"data_offsets\":[0,{d}]}}," ++
            "\"ears\":{{\"dtype\":\"F32\",\"shape\":[{d},{d}],\"data_offsets\":[{d},{d}]}}," ++
            "\"neutral\":{{\"dtype\":\"F32\",\"shape\":[{d}],\"data_offsets\":[{d},{d}]}}," ++
            "\"less\":{{\"dtype\":\"F32\",\"shape\":[{d}],\"data_offsets\":[{d},{d}]}}}}", .{
            clean,       count,              wide,                   count * four,
            count,       wide,               count * four,           2 * count * four,
            wide,        2 * count * four,   (2 * count + 1) * four, count,
            (2 * count + 1) * four, (2 * count + 1) * four + 4 * count,
        });
        // The numbers begin on a multiple of 8.
        const long = std.mem.alignForward(usize, head.len, 8);
        const all = 8 + long + file_values * 4;
        if (all > out.len) return error.NoSpaceLeft;
        @memset(out[8 + head.len .. 8 + long], ' ');
        std.mem.writeInt(u64, out[0..8], long, .little);
        var at: usize = 8 + long;
        for (&self.way) |*w| at = put(out, at, w);
        for (&self.ear) |*w| at = put(out, at, w);
        at = put(out, at, &self.neutral);
        at = put(out, at, &self.less);
        return out[0..at];
    }
    fn put(out: []u8, from: usize, x: []const f32) usize {
        for (x, 0..) |v, i| std.mem.writeInt(u32, out[from + 4 * i ..][0..4], @bitCast(v), .little);
        return from + 4 * x.len;
    }

    /// The voice with these feelings, as strong as `strength` says (0 to 1).
    /// More than 1 of all together is shared out.
    pub fn move(self: *const Directions, voice: *const Voice, mix: *const Mix, strength: f32, out: *Voice) void {
        var sum: f32 = 0;
        for (mix) |x| sum += x;
        const each = strength * full / @max(1, sum);
        out.* = voice.*;
        if (sum == 0 or strength == 0) return;
        for (&self.way, mix) |*w, x| if (x != 0) numbers.addTimes(out, each * x, w);
        const before = @sqrt(numbers.dot(voice, voice));
        const after = @sqrt(numbers.dot(out, out));
        if (after > 0) for (out) |*x| {
            x.* *= before / after;
        };
    }

    pub fn fit(self: *const Directions, voice: *const Voice, out: *Mix) void {
        var from = voice.*;
        numbers.addTimes(&from, -1, &self.neutral);
        for (out, &self.ear, self.less) |*y, *e, l| y.* = numbers.dot(&from, e) - l;
    }
    /// How likely each feeling is for a recording's voice; what is left to 1
    /// is none.
    pub fn hear(self: *const Directions, voice: *const Voice, out: *Mix) void {
        var fits: [count + 1]f32 = undefined;
        self.fit(voice, fits[0..count]);
        fits[count] = 0;
        numbers.softmax(&fits);
        out.* = fits[0..count].*;
    }
};

/// The strongest three of a mixture, for a word to the user: "happy 0.62,
/// calm 0.21"; "" if there is none.
pub fn told(mix: *const Mix, out: []u8) []const u8 {
    var left = mix.*;
    var n: usize = 0;
    for (0..3) |_| {
        var best: usize = 0;
        for (left, 0..) |x, i| if (x > left[best]) {
            best = i;
        };
        if (left[best] < 0.05) break;
        const some = std.fmt.bufPrint(out[n..], "{s}{t} {d:.2}", .{ if (n == 0) "" else ", ", @as(Feeling, @enumFromInt(best)), left[best] }) catch break;
        n += some.len;
        left[best] = 0;
    }
    return out[0..n];
}

/// Tells which of `kinds` a row of `size` numbers belongs to, by a rule it
/// learns from examples, seen from the middle of all. How sure it may be, it
/// finds from its own examples, each held against the others.
pub fn Judge(comptime size: usize, comptime kinds: usize, comptime each: usize) type {
    return struct {
        const Self = @This();
        const n = kinds * each;
        examples: [kinds][each][size]f32,
        middle: [size]f32,
        /// How much a number of a text speaks for each feeling.
        way: [kinds][size]f32,
        /// Of 1: how much nearer counts how much more.
        warmth: f32,
        /// How many of its examples it finds by the others.
        right: usize,
        near: [n][n]f64,

        /// After `examples` were filled: ridge regression of "is it this
        /// feeling" on the examples, solved over their products with each
        /// other. Which examples the others would find follows from the same
        /// solution (left one out: a residual is weight over own inverse).
        /// The strength 1 found the most of them; means of the examples find
        /// 84 of 100, this 88, and of 52 other sentences 44 and 49.
        pub fn learn(self: *Self) void {
            @memset(&self.middle, 0);
            for (&self.examples) |*many| for (many) |*x| numbers.addTimes(&self.middle, 1.0 / @as(f32, n), x);
            for (&self.examples) |*many| for (many) |*x| self.centre(x);
            for (0..n) |i| for (0..i + 1) |k| {
                self.near[i][k] = numbers.dot(self.example(i), self.example(k));
                if (i == k) self.near[i][k] += 1;
            };
            // Its root, then the inverse of that, below the diagonal.
            for (0..n) |i| for (0..i + 1) |k| {
                var s = self.near[i][k];
                for (0..k) |h| s -= self.near[i][h] * self.near[k][h];
                self.near[i][k] = if (i == k) @sqrt(s) else s / self.near[k][k];
            };
            for (0..n) |k| {
                self.near[k][k] = 1 / self.near[k][k];
                for (k + 1..n) |i| {
                    var s: f64 = 0;
                    for (k..i) |h| s -= self.near[i][h] * self.near[h][k];
                    self.near[i][k] = s / self.near[i][i];
                }
            }
            @memset(&self.way, @splat(0));
            var fits: [n][kinds]f32 = undefined;
            for (0..n) |i| {
                var weight: [kinds]f64 = @splat(0);
                var own: f64 = 0;
                for (0..n) |k| {
                    var g: f64 = 0;
                    for (@max(i, k)..n) |h| g += self.near[h][i] * self.near[h][k];
                    if (k == i) own = g;
                    for (&weight, 0..) |*w, c| w.* += g * goal(k, c);
                }
                for (&weight, &self.way, &fits[i], 0..) |w, *row, *f, c| {
                    numbers.addTimes(row, @floatCast(w), self.example(i));
                    f.* = @floatCast(goal(i, c) - w / own);
                }
            }
            self.right = 0;
            for (&fits, 0..) |*f, i| {
                const own = f[i / each];
                self.right += for (f, 0..) |x, k| {
                    if (k != i / each and x >= own) break @as(usize, 0);
                } else 1;
            }
            var best = -std.math.inf(f32);
            for ([_]f32{ 0.02, 0.03, 0.05, 0.07, 0.1, 0.15, 0.2, 0.3, 0.5 }) |warmth| {
                var sum: f32 = 0;
                for (&fits, 0..) |*f, i| {
                    var share = f.*;
                    for (&share) |*x| x.* /= warmth;
                    numbers.softmax(&share);
                    sum += @log(@max(1e-9, share[i / each]));
                }
                if (sum > best) {
                    best = sum;
                    self.warmth = warmth;
                }
            }
        }
        fn goal(i: usize, kind: usize) f64 {
            return @as(f64, if (i / each == kind) 1 else 0) - 1.0 / @as(f64, kinds);
        }
        fn example(self: *const Self, i: usize) *const [size]f32 {
            return &self.examples[i / each][i % each];
        }
        fn centre(self: *const Self, x: *[size]f32) void {
            numbers.addTimes(x, -1, &self.middle);
            const long = @sqrt(@max(1e-12, numbers.dot(x, x)));
            for (x) |*v| v.* /= long;
        }
        pub fn judge(self: *const Self, x: *const [size]f32, out: *[kinds]f32) void {
            var from = x.*;
            self.centre(&from);
            for (out, &self.way) |*y, *w| y.* = numbers.dot(&from, w);
            for (out) |*y| y.* /= self.warmth;
            numbers.softmax(out);
        }
    };
}

/// For each feeling and last for none.
pub const examples = @import("examples.sig").examples;

fn made(d: *Directions) void {
    for (&d.way, 0..) |*w, i| for (w, 0..) |*x, k| {
        x.* = if (k % count == i) 0.1 else 0;
    };
    for (&d.neutral, 0..) |*x, k| x.* = if (k % 3 == 0) 0.2 else -0.05;
    // As if all recordings of one feeling lay 0.2 apart in each number.
    for (&d.ear, &d.way, &d.less) |*e, *w, *l| {
        for (e, w) |*x, y| x.* = y / 0.04;
        l.* = 0.5 * numbers.dot(e, w);
    }
}
test "feelings: written and read again" {
    const S = struct {
        var a: Directions = .{};
        var b: Directions = .{};
        var bytes: [Directions.file_values * 4 + 4096]u8 align(8) = undefined;
    };
    const t = std.testing;
    made(&S.a);
    const said = try S.a.write("a \"corpus\"\n(CC0)", &S.bytes);
    try S.b.read(said);
    try t.expectEqual(S.a, S.b);
    try t.expectError(error.NoSpaceLeft, S.a.write("", S.bytes[0..2000]));
}
test "feelings: a voice moves and keeps its length" {
    const t = std.testing;
    var d: Directions = .{};
    made(&d);
    const voice = d.neutral;
    var out: Voice = undefined;
    d.move(&voice, &@as(Mix, @splat(0)), 1, &out);
    try t.expectEqual(voice, out);
    var mix: Mix = @splat(0);
    mix[1] = 1;
    d.move(&voice, &mix, 0, &out);
    try t.expectEqual(voice, out);
    d.move(&voice, &mix, 0.7, &out);
    try t.expectApproxEqAbs(@sqrt(numbers.dot(&voice, &voice)), @sqrt(numbers.dot(&out, &out)), 1e-5);
    try t.expect(numbers.dot(&out, &d.way[1]) > numbers.dot(&voice, &d.way[1]));
    // All at once is no more than one alone.
    var all: Voice = undefined;
    d.move(&voice, &@as(Mix, @splat(1)), 1, &all);
    var one: Voice = undefined;
    d.move(&voice, &@as(Mix, @splat(0.125)), 1, &one);
    for (all, one) |a, b| try t.expectApproxEqAbs(a, b, 1e-5);
}
test "feelings: what is heard is what was put in" {
    const t = std.testing;
    var d: Directions = .{};
    made(&d);
    for (0..count) |i| {
        var voice = d.neutral;
        numbers.addTimes(&voice, 1, &d.way[i]);
        var mix: Mix = undefined;
        d.hear(&voice, &mix);
        for (mix, 0..) |x, k| try t.expect((x > 0.5) == (k == i));
    }
    var none: Mix = undefined;
    d.hear(&d.neutral, &none);
    for (none) |x| try t.expect(x < 0.1);
    var room: [80]u8 = undefined;
    try t.expectEqualStrings("sad 0.60, calm 0.25", told(&.{ 0.02, 0, 0.6, 0, 0, 0, 0, 0.25 }, &room));
}
test "feelings: a judge learns from examples" {
    const S = struct {
        var judge: Judge(4, 3, 3) = undefined;
    };
    const t = std.testing;
    for (0..3) |k| for (0..3) |i| {
        for (&S.judge.examples[k][i], 0..) |*x, j| x.* = 1 + 0.01 * @as(f32, @floatFromInt((i * 5 + j * 3) % 7));
        S.judge.examples[k][i][k] += 0.5;
    };
    S.judge.learn();
    try t.expectEqual(@as(usize, 9), S.judge.right);
    var share: [3]f32 = undefined;
    S.judge.judge(&.{ 1, 1.4, 1, 1 }, &share);
    try t.expect(share[1] > 0.8);
}
test "feelings: the ready voices are whole, and so are the directions once they are there" {
    const t = std.testing;
    var file: weights.SafetensorsOf(32) = .{};
    try file.open(&ready);
    try t.expectEqual(@as(usize, 27), file.index.tensors.len);
    for (file.index.tensors) |*one| {
        const x = try numbers.plain(try file.tensor(one.name, &.{wide}));
        // (from the model's own weights: all are about as long)
        const long = @sqrt(numbers.dot(x[0..wide], x[0..wide]));
        try t.expect(long > 3 and long < 6);
    }
    if (found.len == 0) return;
    var d: Directions = .{};
    try d.read(&found);
}
