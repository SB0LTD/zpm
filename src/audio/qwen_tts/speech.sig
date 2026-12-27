//! Text to speech with Qwen3-TTS 0.6B (Apache-2.0) on the CPU: the model's
//! own voice, no recording of anybody. src/tts has the network; `rows.sig`
//! and `vocoder.sig` make it fast enough here.
const std = @import("std");
const gguf = @import("gguf");
const token_index = @import("tokenizer_index");
const bpe = @import("tokenizer");
const sb0m = @import("tts_model_container");
const talker_plan = @import("tts_talker_plan");
const talker_native_plan = @import("tts_talker_native_plan");
const codec_plan = @import("tts_codec_plan");
const transformer = @import("tts_codec_transformer");
/// The wiring puts `rows.sig` here.
const rows = @import("tts_gpu");
const vocoder = @import("vocoder.sig");
const talking = @import("talker.sig");
pub const voices = @import("voices.sig");
pub const pieces = @import("pieces.sig");
const Pool = @import("task_pool").Pool;

pub const RATE = codec_plan.SAMPLE_RATE;
/// 80 ms.
pub const FRAME = codec_plan.SAMPLES_PER_FRAME;
pub const max_frames = talking.context;
pub const max_tokens = talking.max_tokens;
pub const usual_temperature = talking.Talker.usual_temperature;
pub const Codes = talking.Codes;

/// With the model's codes for them.
pub const languages = [_]struct { code: []const u8, token: u16 }{
    .{ .code = "en", .token = 2050 }, .{ .code = "zh", .token = 2055 },
    .{ .code = "de", .token = 2053 }, .{ .code = "es", .token = 2054 },
    .{ .code = "it", .token = 2070 }, .{ .code = "pt", .token = 2071 },
    .{ .code = "ja", .token = 2058 }, .{ .code = "ko", .token = 2064 },
    .{ .code = "fr", .token = 2061 }, .{ .code = "ru", .token = 2069 },
};
pub fn languageOf(code: []const u8) ?usize {
    for (languages, 0..) |l, i| if (std.mem.eql(u8, l.code, code)) return i;
    return null;
}

/// The language a text's letters tell; null for Latin ones, which may be any
/// of seven. An error for letters none of the languages has.
pub fn languageIn(text: []const u8) error{Unreadable}!?usize {
    var han = false;
    var kana = false;
    var hangul = false;
    var cyrillic = false;
    var it = (std.unicode.Utf8View.init(text) catch return error.Unreadable).iterator();
    while (it.nextCodepoint()) |c| switch (c) {
        0x400...0x52f => cyrillic = true,
        0x3040...0x30ff => kana = true,
        0x1100...0x11ff, 0xac00...0xd7a3 => hangul = true,
        0x3400...0x4dbf, 0x4e00...0x9fff => han = true,
        // Greek, Armenian, Hebrew, Arabic, the scripts of India and further
        // east; the later forms of Hebrew and Arabic.
        0x370...0x3ff, 0x530...0x10ff, 0x1200...0x1cff, 0xfb13...0xfdff, 0xfe70...0xfefe => return error.Unreadable,
        else => {},
    };
    const code = if (kana) "ja" else if (hangul) "ko" else if (han) "zh" else if (cyrillic) "ru" else return null;
    return languageOf(code);
}

pub const Error = error{ BadModel, TooLong, Failed, Cancelled };

pub const Files = struct { talker: []const u8, codec: []const u8, tokenizer: []const u8 };

pub const Cancel = struct {
    context: ?*anyopaque = null,
    requested: ?*const fn (?*anyopaque) bool = null,
    fn check(self: Cancel) error{Cancelled}!void {
        if (self.requested) |ask| if (ask(self.context)) return error.Cancelled;
    }
};

/// Some 30 MB: keep it static.
pub const Speaker = struct {
    talker: Mapped,
    codec: Mapped,
    tokenizer: Mapped,
    talker_index: sb0m.Index(402),
    codec_index: sb0m.Index(codec_plan.NATIVE_TENSORS),
    talker_plan: talker_plan.Plan,
    codec_plan: codec_plan.Plan,
    words_file: gguf.Index(2048),
    words: token_index.VocabularyIndex(160_000, 262_144),
    merges: token_index.MergeIndex(262_144, 512),
    talking: talking.Talker,
    state: transformer.State,
    work: transformer.Workspace,
    vocoder: vocoder.Vocoder,
    role: [3]u32,
    tokens: [max_tokens]u32,
    example_tokens: [max_tokens]u32,
    /// What was said last, for whoever wants it as an example.
    codes: [max_frames]Codes,

    /// Reads the files' tables; gives the memory `init` needs.
    pub fn open(self: *Speaker, files: Files) Error!usize {
        self.talker = .{ .bytes = files.talker };
        self.codec = .{ .bytes = files.codec };
        self.tokenizer = .{ .bytes = files.tokenizer };
        self.talker_index = .{};
        self.codec_index = .{};
        self.talker_plan = .{};
        self.codec_plan = .{};
        self.words_file = .{};
        self.words = .{};
        self.merges = .{};
        sb0m.parse(402, self.talker.tensors(), &self.talker_index) catch return error.BadModel;
        talker_native_plan.build(402, &self.talker_index, &self.talker_plan) catch return error.BadModel;
        sb0m.parse(codec_plan.NATIVE_TENSORS, self.codec.tensors(), &self.codec_index) catch return error.BadModel;
        codec_plan.build(codec_plan.NATIVE_TENSORS, &self.codec_index, &self.codec_plan) catch return error.BadModel;
        const words = self.tokenizer.words();
        gguf.parse(2048, words, &self.words_file) catch return error.BadModel;
        self.words.build(words, self.words_file.summary.tokenizer_tokens) catch return error.BadModel;
        self.merges.build(words, self.words_file.summary.tokenizer_merges, &self.words) catch return error.BadModel;
        self.role[0] = self.words.lookup(words, "<|im_start|>") orelse return error.BadModel;
        const n = self.encode("assistant\n", &self.tokens) catch return error.BadModel;
        if (n != 2) return error.BadModel;
        self.role[1..].* = self.tokens[0..2].*;
        return talking_bytes + (self.vocoder.bytesNeeded(self.codecTensors(), &self.codec_plan) catch return error.BadModel);
    }
    pub fn init(self: *Speaker, memory: []align(64) u8, pool: *Pool) Error!void {
        rows.start(pool);
        rows.add(self.talker_index.tensors[0..self.talker_index.tensor_count], self.talker.bytes);
        rows.add(self.codecTensors(), self.codec.bytes);
        self.state = .{};
        self.work = .{};
        self.vocoder.init(self.codecTensors(), self.codec.bytes, &self.codec_plan, memory[talking_bytes..], pool) catch return error.BadModel;
        const floats: [*]f32 = @ptrCast(memory.ptr);
        self.talking.init(self.talker.tensors(), &self.talker_index, &self.talker_plan, floats[0..talking.Talker.floatsNeeded()], pool) catch return error.BadModel;
    }
    const talking_bytes = std.mem.alignForward(usize, talking.Talker.floatsNeeded() * 4, 64);

    fn codecTensors(self: *const Speaker) []const sb0m.Tensor {
        return self.codec_index.tensors[0..self.codec_index.tensor_count];
    }

    pub fn encode(self: *Speaker, text: []const u8, out: []u32) error{TooLong}!usize {
        return bpe.encodeText(self.tokenizer.words(), &self.words, &self.merges, text, out) catch error.TooLong;
    }

    pub const Example = struct { text: []const u8, codes: []const Codes };
    pub const Spoken = struct {
        frames: usize,
        /// It did not come to an end of its own in the room there is, or
        /// faded away.
        cut: bool,
    };

    /// One stretch of speech; FRAME samples a frame go to `out`. It goes on
    /// in the voice of `example`; without one the model takes any.
    pub fn speak(self: *Speaker, text: []const u8, language: usize, example: ?Example, seed: u64, out: []f32, cancel: Cancel) Error!Spoken {
        const n = try self.encode(text, &self.tokens);
        var before: ?talking.Example = null;
        if (example) |e| before = .{ .tokens = self.example_tokens[0..try self.encode(e.text, &self.example_tokens)], .codes = e.codes };
        try cancel.check();
        try self.talking.begin(&self.role, self.tokens[0..n], languages[language].token, before, seed);
        self.state.reset();
        self.vocoder.reset();
        // The codec hears the example too: what follows goes on from it.
        var latent: [codec_plan.LATENT]f32 = undefined;
        var lost: [FRAME]f32 = undefined;
        if (example) |e| for (e.codes, 0..) |*codes, i| {
            try cancel.check();
            try self.latentOf(codes, &latent);
            if (i + 6 >= e.codes.len) self.vocoder.decode(&latent, &lost) catch return error.Failed;
        };
        const most = @min(self.talking.left(), out.len / FRAME);
        var fade: Fade = .{};
        for (0..most) |i| {
            try cancel.check();
            if (!try self.talking.next(&self.codes[i])) return .{ .frames = i, .cut = false };
            try self.latentOf(&self.codes[i], &latent);
            const heard = out[i * FRAME ..][0..FRAME];
            self.vocoder.decode(&latent, heard) catch return error.Failed;
            if (fade.over(heard)) return .{ .frames = i + 1 - Fade.wait + Fade.keep, .cut = true };
        }
        return .{ .frames = most, .cut = true };
    }
    fn latentOf(self: *Speaker, codes: *const Codes, latent: *[codec_plan.LATENT]f32) Error!void {
        transformer.decodeCodes(codec_plan.NATIVE_TENSORS, self.codec.tensors(), &self.codec_index, &self.codec_plan, codes, &self.state, &self.work, latent, false) catch return error.Failed;
    }
};

/// When the model loses the words it mumbles on without an end, far quieter
/// than it spoke. No need to hear all of that.
const Fade = struct {
    /// More than a second: no pause within a sentence.
    const wait = 14;
    /// Frames of it that stay.
    const keep = 2;
    loudest: f32 = 0,
    quiet: usize = 0,

    fn over(self: *Fade, frame: []const f32) bool {
        var power: f32 = 0;
        for (frame) |x| power += x * x;
        self.loudest = @max(self.loudest, power);
        // 15 % of the amplitude.
        self.quiet = if (power < 0.0225 * self.loudest) self.quiet + 1 else 0;
        return self.quiet == wait;
    }
};

const tries = 3;

/// Says one piece in a voice. The model sometimes gets stuck or leaves early;
/// a length the words can not have is said again from another seed. False:
/// it stayed doubtful, and `out` has the last try.
pub fn say(speaker: *Speaker, text: []const u8, language: usize, voice: *const voices.Voice, seed: u64, out: []f32, cancel: Cancel) Error!struct { frames: usize, sure: bool } {
    const n = try speaker.encode(text, &speaker.tokens);
    const sample = voice.sample(languages[language].code);
    // Two to five frames a token are usual.
    const most = @min(out.len / FRAME, 20 + 6 * n);
    var last: usize = 0;
    for (0..tries) |i| {
        const s = try speaker.speak(text, language, .{ .text = sample.text, .codes = sample.codes }, seed +% @as(u64, i) *% 0x9e3779b97f4a7c15, out[0 .. most * FRAME], cancel);
        last = s.frames;
        if (!s.cut and s.frames >= n) return .{ .frames = s.frames, .sure = true };
        // The caller wants no more than this.
        if (s.cut and s.frames == most and most < 20 + 6 * n) return .{ .frames = s.frames, .sure = true };
    }
    return .{ .frames = last, .sure = false };
}

/// Every piece as loud as the others: the mean power of what is not silence
/// to a fixed level, without clipping.
pub fn level(x: []f32) void {
    var top: f32 = 0;
    for (x) |v| top = @max(top, @abs(v));
    if (top < 0.001) return;
    var sum: f64 = 0;
    var n: f64 = 0;
    for (x) |v| if (@abs(v) > top * 0.05) {
        sum += v * v;
        n += 1;
    };
    const gain = @min(0.1 / @as(f32, @floatCast(@sqrt(sum / n))), 0.89 / top);
    for (x) |*v| v.* *= gain;
}

const Mapped = struct {
    bytes: []const u8,

    fn tensors(self: *const Mapped) sb0m.Source {
        return .{ .context = self, .size = self.bytes.len, .read_at = &read, .map_at = &map };
    }
    fn words(self: *const Mapped) gguf.Source {
        return .{ .context = self, .size = self.bytes.len, .read_at = &read, .map_at = &map };
    }
    // Both kinds of source check the range before they ask.
    fn read(context: *const anyopaque, offset: u64, out: []u8) bool {
        const self: *const Mapped = @ptrCast(@alignCast(context));
        @memcpy(out, self.bytes[@intCast(offset)..][0..out.len]);
        return true;
    }
    fn map(context: *const anyopaque, offset: u64, _: usize, alignment: usize) ?[*]const u8 {
        const self: *const Mapped = @ptrCast(@alignCast(context));
        const at = self.bytes.ptr + @as(usize, @intCast(offset));
        return if (std.mem.isAligned(@intFromPtr(at), alignment)) at else null;
    }
};

test {
    _ = vocoder;
    _ = pieces;
}
test "a fading voice" {
    var fade: Fade = .{};
    const loud: [8]f32 = @splat(0.5);
    const low: [8]f32 = @splat(0.05);
    for (0..Fade.wait) |_| try std.testing.expect(!fade.over(&low));
    try std.testing.expect(!fade.over(&loud));
    for (1..Fade.wait) |_| try std.testing.expect(!fade.over(&low));
    try std.testing.expect(!fade.over(&loud));
    for (1..Fade.wait) |_| try std.testing.expect(!fade.over(&low));
    try std.testing.expect(fade.over(&low));
}
test "languages by their letters" {
    const t = std.testing;
    try t.expectEqual(null, try languageIn("Grüße, 7!"));
    try t.expectEqual(languageOf("ja"), try languageIn("私は行く"));
    try t.expectEqual(languageOf("zh"), try languageIn("你好"));
    try t.expectEqual(languageOf("ru"), try languageIn("Привет"));
    try t.expectError(error.Unreadable, languageIn("read שלום"));
}
