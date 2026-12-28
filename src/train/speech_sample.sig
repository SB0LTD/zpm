//! What a voice sounds like while it is being taught: a text of the person's
//! own, spoken with what is learned so far, by the network that learns and
//! where it stands. Here are the numbers that Chatterbox's network says for a
//! text (VoxCPM2's are made in speech_flow.sig), and the file with the sound.
//!
//! The way the numbers are drawn is that of src/sound/voices/teller.sig, after
//! Chatterbox's t3.py (MIT License, Copyright (c) 2025 Resemble AI): two lines
//! side by side, the second one without the letters, and the first is moved
//! away from it.
const std = @import("std");
const files = @import("files.sig");
const model = @import("model.sig");
const random = @import("random.sig");
const run_parts = @import("run_parts.sig");
const speech_model = @import("speech_model.sig");
const Memory = @import("memory.sig").Memory;

/// Of a text that is spoken on the way, and of what is said for it: 20 seconds.
pub const most_text = 400;
pub const most_numbers = 500;
/// Rows of a line before the first number: the voice, the intensity, the
/// letters, and the start, which the makers' program gives twice.
fn before(letters: usize) usize {
    return speech_model.voice_rows + 1 + letters + 2;
}
/// Tokens that are read at once, and places to remember of each line.
pub fn tokensFor(letters: usize) usize {
    return 2 * before(letters);
}
pub fn placesFor(letters: usize) usize {
    return before(letters) + most_numbers;
}

pub const Ask = struct {
    /// `speech_model.voice_rows` rows.
    voice: []const f32,
    letters: []const u16,
    seed: u64,
    guidance: f32 = 0.5,
    temperature: f32 = 0.8,
    /// What was said before is less likely by this factor.
    again: f32 = 1.2,
    /// Less likely ones than this part of the likeliest are never taken.
    least: f32 = 0.05,
};
/// Where the lines are put together.
pub const Desk = struct {
    tokens: []u32,
    targets: []i32,
    vectors: []f32,
    places: []u32,
    scores: [2][]f32,
    said: []bool,
    letters: usize,

    pub fn init(memory: *Memory, t: *const speech_model.Tables, letters: usize) error{NotEnoughMemory}!Desk {
        const most = tokensFor(letters);
        return .{
            .tokens = try memory.take(u32, most),
            .targets = try memory.take(i32, most),
            .vectors = try memory.take(f32, most * t.width),
            .places = try memory.take(u32, most),
            .scores = .{ try memory.take(f32, t.numbers), try memory.take(f32, t.numbers) },
            .said = try memory.take(bool, t.numbers),
            .letters = letters,
        };
    }

    /// The numbers for a text. `e`: the model or its engine; it remembers
    /// `2 * placesFor(letters)` places.
    pub fn speak(d: *Desk, e: anytype, t: *const speech_model.Tables, a: *const Ask, out: []u16) ![]u16 {
        const w = t.width;
        const n = before(a.letters.len);
        const each = placesFor(d.letters);
        std.debug.assert(a.letters.len <= d.letters and a.voice.len == speech_model.voice_rows * w);
        const x = d.vectors[0 .. 2 * n * w];
        @memcpy(x[0..a.voice.len], a.voice);
        for (x[a.voice.len..][0..w], t.intensity) |*o, v| o.* = v * speech_model.usual_intensity;
        const first = speech_model.voice_rows + 1;
        @memcpy(x[n * w ..][0 .. first * w], x[0 .. first * w]);
        for (a.letters, 0..) |id, i| {
            t.both(&t.text, &t.text_places, id, i, x[(first + i) * w ..][0..w]);
            // Beside it only the letter's place.
            const other = x[(n + first + i) * w ..][0..w];
            const from = t.text_places.part(i, 0, other);
            if (from.ptr != other.ptr) @memcpy(other, from);
        }
        for ([_]usize{ n - 2, n - 1, 2 * n - 2, 2 * n - 1 }) |at| t.both(&t.said, &t.said_places, speech_model.start, 0, x[at * w ..][0..w]);
        for (d.places[0 .. 2 * n], 0..) |*p, i| p.* = @intCast(if (i < n) i else each + i - n);
        const segments = [2]model.Segment{ .{ .start = 0, .end = @intCast(n) }, .{ .start = @intCast(n), .end = @intCast(2 * n) } };
        const whole: model.Line = .{ .tokens = d.tokens[0 .. 2 * n], .segments = &segments, .targets = d.targets[0 .. 2 * n], .vectors = x };
        try e.read(&whole, &.{ .places = d.places[0 .. 2 * n] });
        try d.ask(e, .{ @intCast(n - 1), @intCast(2 * n - 1) });
        @memset(d.said, false);
        d.said[speech_model.start] = true;
        const most: usize = @min(out.len, most_numbers - 1);
        var count: usize = 0;
        for (0..most) |i| {
            const number = d.pick(a, random.unit(random.keyOf(a.seed, &.{62}), i));
            if (number == speech_model.stop) break;
            // One that is no sound is heard as any other, but not painted.
            if (number < speech_model.sounds) {
                out[count] = number;
                count += 1;
            }
            d.said[number] = true;
            if (i + 1 == most) break;
            for (0..2) |k| t.both(&t.said, &t.said_places, number, i + 1, d.vectors[k * w ..][0..w]);
            const place: u32 = @intCast(n + i);
            const at: u32 = @intCast(each);
            const pair = [2]model.Segment{ .{ .start = 0, .end = 1 }, .{ .start = 1, .end = 2 } };
            const next: model.Line = .{ .tokens = d.tokens[0..2], .segments = &pair, .targets = d.targets[0..2], .vectors = d.vectors[0 .. 2 * w] };
            try e.read(&next, &.{ .places = &.{ place, at + place }, .runs = &.{ .{ 0, place + 1, 0, 0 }, .{ at, place + 1, 0, 0 } } });
            try d.ask(e, .{ 0, 1 });
        }
        return out[0..count];
    }
    fn ask(d: *Desk, e: anytype, tokens: [2]u32) !void {
        for (tokens, d.scores) |t, scores| try e.wordsAt(t, scores);
    }
    fn pick(d: *Desk, a: *const Ask, draw: f64) u16 {
        const x = d.scores[0];
        var most = -std.math.inf(f32);
        var best: usize = speech_model.stop;
        for (x, d.scores[1], d.said, 0..) |*s, other, was, i| {
            s.* += a.guidance * (s.* - other);
            if (was) s.* = if (s.* > 0) s.* / a.again else s.* * a.again;
            if (s.* > most) {
                most = s.*;
                best = i;
            }
        }
        var sum: f64 = 0;
        for (x) |*s| {
            const y = @exp((s.* - most) / a.temperature);
            s.* = if (y >= a.least) y else 0;
            sum += s.*;
        }
        var left = draw * sum;
        for (x, 0..) |s, i| {
            if (s == 0) continue;
            left -= s;
            if (left <= 0) return @intCast(i);
        }
        return @intCast(best);
    }
};

// ── The file ────────────────────────────────────────────────────────────────

/// Sound with one channel as WAV of 16 bits, in `out`.
pub fn wave(samples: []const f32, rate: u32, out: []u8) []const u8 {
    const bytes: u32 = @intCast(samples.len * 2);
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 36 + bytes, .little);
    @memcpy(out[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 1, .little);
    std.mem.writeInt(u16, out[22..24], 1, .little);
    std.mem.writeInt(u32, out[24..28], rate, .little);
    std.mem.writeInt(u32, out[28..32], rate * 2, .little);
    std.mem.writeInt(u16, out[32..34], 2, .little);
    std.mem.writeInt(u16, out[34..36], 16, .little);
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], bytes, .little);
    for (samples, 0..) |x, i| std.mem.writeInt(i16, out[44 + i * 2 ..][0..2], @intFromFloat(@round(std.math.clamp(x, -1, 1) * 32767)), .little);
    return out[0 .. 44 + bytes];
}
/// For the runs on speech. R has `memory`, `sample_file` and what run_parts
/// names.
pub fn Parts(comptime R: type) type {
    return struct {
        const Common = run_parts.Parts(R);
        /// The sound could not be made: the training goes on without it.
        pub fn silent(r: *R, e: anyerror) void {
            Common.log(r, "warning", "The sample could not be spoken: {s}", .{switch (e) {
                error.OutOfMemory, error.NotEnoughMemory => "there is too little free memory",
                error.Card => "the graphics card failed",
                else => @errorName(e),
            }});
        }
        /// samples/<step>/1.wav, and the line that tells of it.
        pub fn keepSample(r: *R, sound: []const f32, rate: u32, began: u64) run_parts.Error!void {
            for (sound) |x| if (!std.math.isFinite(x)) return error.NoNumber;
            const need = 44 + sound.len * 2;
            if (r.sample_file.len < need) r.sample_file = try r.memory.take(u8, need * 2);
            var b: [4096]u8 = undefined;
            const all = try Common.path(r, &b, "samples");
            if (!files.exists(all) and !files.makeFolder(all)) return error.FolderProblem;
            var c: [4096]u8 = undefined;
            var name: [40]u8 = undefined;
            var f: files.Folder = .{};
            try f.begin(try Common.path(r, &c, std.fmt.bufPrint(&name, "samples/{d}", .{r.head.step}) catch unreachable), need);
            errdefer f.drop();
            try f.file("1.wav", wave(sound, rate, r.sample_file));
            try f.finish();
            Common.say(r, "{{\"type\":\"samples\",\"step\":{d},\"path\":\"samples/{d}\",\"count\":1,\"ms\":{d}}}", .{ r.head.step, r.head.step, r.studio.now(r.studio.context) -| began });
        }
    };
}

test "speech sample: a sound file" {
    var room: [60]u8 = undefined;
    const got = wave(&.{ 0, 1, -1, 0.5 }, 24_000, &room);
    try std.testing.expectEqual(52, got.len);
    try std.testing.expectEqualStrings("data", got[36..40]);
    try std.testing.expectEqual(@as(u32, 44), std.mem.readInt(u32, got[4..8], .little));
    try std.testing.expectEqual(@as(i16, -32767), std.mem.readInt(i16, got[48..50], .little));
}
test "speech sample: numbers come one after another as a whole line would give them" {
    const t = std.testing;
    const Pool = @import("task_pool").Pool;
    const S = struct {
        var memory: Memory = .{};
        var pool: Pool = .{};
        var file: [speech_model.Little.bytes]u8 align(8) = undefined;
        var infos: [64]@import("safetensors").TensorInfo = undefined;
        var m: model.Model(f32) = undefined;
        var tables: speech_model.Tables = .{};
        var voice: [speech_model.voice_rows * speech_model.Little.width]f32 = undefined;
        var out: [12]u16 = undefined;
    };
    defer S.memory.close();
    try S.pool.start(3);
    defer S.pool.stop();
    const index = try @import("safetensors").Index.parse(speech_model.Little.write(&S.file), &S.infos);
    try speech_model.fill(&S.m, &S.tables, &S.memory, &S.pool, &index);
    speech_model.Little.voice(&S.voice);
    const letters = &speech_model.Little.some_letters;
    try S.m.prepare(&S.memory, 200, .on, false, false);
    try S.m.remember(&S.memory, 2 * placesFor(letters.len));
    var desk: Desk = try .init(&S.memory, &S.tables, letters.len);
    // Without guidance the likeliest number is that of the plain model.
    const a: Ask = .{ .voice = &S.voice, .letters = letters, .seed = 3, .guidance = 0, .temperature = 0.001, .again = 1 };
    const got = try desk.speak(&S.m, &S.tables, &a, &S.out);
    try t.expect(got.len > 0);
    // The last scores that were asked for are those after all numbers but the
    // last, in a line with the start twice.
    const w = S.tables.width;
    const n = before(letters.len) + got.len - 1;
    const x = try S.memory.take(f32, n * w);
    @memcpy(x[0..S.voice.len], &S.voice);
    for (x[S.voice.len..][0..w], S.tables.intensity) |*o, v| o.* = v * speech_model.usual_intensity;
    const first = speech_model.voice_rows + 1;
    for (letters, 0..) |id, i| S.tables.both(&S.tables.text, &S.tables.text_places, id, i, x[(first + i) * w ..][0..w]);
    const from = first + letters.len;
    S.tables.both(&S.tables.said, &S.tables.said_places, speech_model.start, 0, x[from * w ..][0..w]);
    for (0..got.len) |i| S.tables.both(&S.tables.said, &S.tables.said_places, if (i == 0) speech_model.start else got[i - 1], i, x[(from + 1 + i) * w ..][0..w]);
    const tokens = try S.memory.take(u32, n);
    const targets = try S.memory.take(i32, n);
    try S.m.pass(&.{ .tokens = tokens, .segments = &.{.{ .start = 0, .end = @intCast(n) }}, .targets = targets, .vectors = x });
    try S.m.wordsAt(@intCast(n - 1), desk.scores[0]);
    var best: usize = 0;
    for (desk.scores[0], 0..) |s, i| if (s > desk.scores[0][best]) {
        best = i;
    };
    // (a number that is no sound is not in the list)
    if (got.len == S.out.len) try t.expectEqual(got[got.len - 1], best);
}
