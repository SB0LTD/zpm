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

/// Tells which of `kinds` a row of `size` numbers belongs to, by the means of
/// examples: how near its angle is, seen from the middle of all. How sure it
/// may be, it finds from its own examples, each held against the others.
pub fn Judge(comptime size: usize, comptime kinds: usize, comptime each: usize) type {
    return struct {
        const Self = @This();
        examples: [kinds][each][size]f32,
        sum: [kinds][size]f32,
        /// Of 1: how much nearer counts how much more.
        warmth: f32,
        /// How many of its examples it finds by the others.
        right: usize,

        /// After `examples` were filled.
        pub fn learn(self: *Self) void {
            for (&self.sum, &self.examples) |*s, *many| {
                @memset(s, 0);
                for (many) |*x| numbers.addTimes(s, 1, x);
            }
            var fits: [kinds * each][kinds]f32 = undefined;
            for (0..kinds) |k| for (0..each) |i| self.compare(&self.examples[k][i], k, &fits[k * each + i]);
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
        /// `held`: x is one of the examples of that kind, and does not count.
        fn compare(self: *const Self, x: *const [size]f32, held: ?usize, out: *[kinds]f32) void {
            var middle: [size]f32 = @splat(0);
            for (&self.sum) |*s| numbers.addTimes(&middle, 1.0 / @as(f32, kinds * each), s);
            var from = x.*;
            numbers.addTimes(&from, -1, &middle);
            const long = @sqrt(@max(1e-12, numbers.dot(&from, &from)));
            for (out, &self.sum, 0..) |*y, *s, k| {
                var mean = s.*;
                const n: f32 = if (held == k) blk: {
                    numbers.addTimes(&mean, -1, x);
                    break :blk each - 1;
                } else each;
                for (&mean, middle) |*m, c| m.* = m.* / n - c;
                y.* = numbers.dot(&from, &mean) / (long * @sqrt(@max(1e-12, numbers.dot(&mean, &mean))));
            }
        }
        pub fn judge(self: *const Self, x: *const [size]f32, out: *[kinds]f32) void {
            self.compare(x, null, out);
            for (out) |*y| y.* /= self.warmth;
            numbers.softmax(out);
        }
    };
}

/// What people say, and how others would tell that they said it, for each
/// feeling and last for none. In several languages: the model of meanings
/// lays them close together.
pub const examples = [count + 1][14][]const u8{
    .{
        "I got the job, I can't believe it, this is wonderful!",
        "What a beautiful day, let's go and celebrate!",
        "I'm so glad you are here!",
        "We won! We actually won!",
        "That's the best present anyone ever gave me.",
        "Haha, that was so much fun, let's do it again!",
        "I love it, thank you, thank you!",
        "happy and cheerful",
        "in a joyful, delighted voice, laughing",
        "excited and full of joy",
        "she beams with happiness",
        "Ich freue mich riesig, das ist gro\u{df}artig!",
        "\u{a1}Qu\u{e9} alegr\u{ed}a verte, estoy muy feliz!",
        "\u{5d0}\u{5e0}\u{5d9} \u{5db}\u{5dc} \u{5db}\u{5da} \u{5e9}\u{5de}\u{5d7}!",
    },
    .{
        "Get out of my house, now!",
        "How dare you speak to me like that!",
        "I have had enough of your lies!",
        "Are you out of your mind? Look what you did!",
        "Shut up and leave me alone!",
        "This is outrageous, I want my money back!",
        "I told you a hundred times not to touch it!",
        "angry and furious",
        "shouting with rage",
        "in an irritated, aggressive voice",
        "he is boiling with anger",
        "Das ist eine Frechheit, ich bin stinksauer!",
        "\u{a1}Estoy harto, l\u{e1}rgate de aqu\u{ed}!",
        "\u{5d0}\u{5e0}\u{5d9} \u{5db}\u{5d5}\u{5e2}\u{5e1} \u{5e2}\u{5dc}\u{5d9}\u{5da}!",
    },
    .{
        "She died last night, and I never said goodbye.",
        "I lost everything I had.",
        "Please don't leave me, I can't stop crying.",
        "Our dog is gone, the children are heartbroken.",
        "I failed again, there is no hope.",
        "It hurts so much that he is not coming back.",
        "Nobody came to the funeral.",
        "sad and tearful",
        "crying, with a broken voice",
        "full of grief and sorrow",
        "he sobs, desperate and unhappy",
        "Ich bin so traurig, ich muss die ganze Zeit weinen.",
        "Estoy muy triste, lo he perdido todo.",
        "\u{5d0}\u{5e0}\u{5d9} \u{5db}\u{5dc} \u{5db}\u{5da} \u{5e2}\u{5e6}\u{5d5}\u{5d1}.",
    },
    .{
        "Someone is in the house, call the police!",
        "Please don't hurt me!",
        "Run, it's right behind us!",
        "What was that noise? I'm scared.",
        "I don't want to go down there in the dark.",
        "The brakes don't work, we are going to crash!",
        "He is following me and I don't know what to do.",
        "afraid and terrified",
        "in a trembling, frightened voice",
        "panicking, full of fear",
        "she whispers, scared to death",
        "Ich habe solche Angst, hilf mir!",
        "Tengo mucho miedo, hay alguien ah\u{ed}.",
        "\u{5d0}\u{5e0}\u{5d9} \u{5de}\u{5e4}\u{5d7}\u{5d3}, \u{5de}\u{5d9}\u{5e9}\u{5d4}\u{5d5} \u{5e9}\u{5dd}.",
    },
    .{
        "Yuck, there is a hair in my soup!",
        "This smells like rotten fish, take it away.",
        "Eww, that is revolting.",
        "I feel sick just looking at it.",
        "He never washes, it's disgusting.",
        "The meat was full of maggots.",
        "Don't put that filthy thing on the table!",
        "disgusted and repelled",
        "with revulsion, about to vomit",
        "in a contemptuous, sickened voice",
        "she turns away in disgust",
        "Igitt, das ist ja ekelhaft!",
        "Qu\u{e9} asco, huele fatal.",
        "\u{5d0}\u{5d9}\u{5db}\u{5e1}, \u{5d6}\u{5d4} \u{5de}\u{5d2}\u{5e2}\u{5d9}\u{5dc}.",
    },
    .{
        "Sometimes I think of the summers we had back then.",
        "The leaves are falling, and another year is gone.",
        "I wonder where she is now, after all these years.",
        "The old house stands empty, and the piano is out of tune.",
        "Everything passes, even the good times.",
        "I still keep his letters in a drawer.",
        "It rains, and I have nowhere to go today.",
        "melancholic and wistful",
        "in a longing, nostalgic voice",
        "pensive, quietly low-spirited",
        "he looks out of the window, lost in memories",
        "Manchmal vermisse ich die alten Zeiten.",
        "Echo de menos aquellos a\u{f1}os que no volver\u{e1}n.",
        "\u{5d0}\u{5e0}\u{5d9} \u{5de}\u{5ea}\u{5d2}\u{5e2}\u{5d2}\u{5e2} \u{5dc}\u{5d9}\u{5de}\u{5d9}\u{5dd} \u{5d4}\u{5d4}\u{5dd}.",
    },
    .{
        "What? You are getting married?",
        "Oh my God, I did not expect that at all!",
        "Wait, you are his brother?",
        "No way, is that really you?",
        "Wow, where did that come from?",
        "I had no idea you could sing!",
        "It just vanished in front of my eyes!",
        "surprised and astonished",
        "gasping, in an amazed voice",
        "stunned, taken by surprise",
        "her eyes widen in disbelief",
        "Was? Das h\u{e4}tte ich nie gedacht!",
        "\u{bf}En serio? \u{a1}No me lo esperaba!",
        "\u{5de}\u{5d4}? \u{5dc}\u{5d0} \u{5e6}\u{5d9}\u{5e4}\u{5d9}\u{5ea}\u{5d9} \u{5dc}\u{5d6}\u{5d4}!",
    },
    .{
        "Take a deep breath, and let your shoulders sink.",
        "Everything is all right, there is no hurry.",
        "Close your eyes and listen to the waves.",
        "We have all the time in the world.",
        "Let us sit here quietly for a while.",
        "It's all under control, you can relax.",
        "Sleep well, tomorrow is another day.",
        "calm and relaxed",
        "in a gentle, soothing voice",
        "peaceful, slow and soft",
        "she speaks serenely, at ease",
        "Ganz ruhig, alles ist gut, atme tief durch.",
        "Tranquilo, respira hondo, no pasa nada.",
        "\u{5ea}\u{5d9}\u{5e8}\u{5d2}\u{5e2}, \u{5d4}\u{5db}\u{5d5}\u{5dc} \u{5d1}\u{5e1}\u{5d3}\u{5e8}.",
    },
    .{
        "The meeting begins at ten in room four.",
        "The parcel weighs two kilograms.",
        "Press the green button to open the door.",
        "The report has twelve pages and two tables.",
        "The train to the airport leaves from platform three.",
        "Add the flour and stir until it is smooth.",
        "The library is open from Monday to Friday.",
        "neutral, without emotion",
        "in a matter-of-fact voice",
        "reading the news, objective",
        "he states the facts",
        "Der Zug f\u{e4}hrt um acht Uhr ab.",
        "La reuni\u{f3}n es el martes a las diez.",
        "\u{5d4}\u{5e4}\u{5d2}\u{5d9}\u{5e9}\u{5d4} \u{5de}\u{5ea}\u{5d7}\u{5d9}\u{5dc}\u{5d4} \u{5d1}\u{5e2}\u{5e9}\u{5e8}.",
    },
};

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
