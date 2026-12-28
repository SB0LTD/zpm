//! Kokoro-82M speech: US English text to 24 kHz samples, on the CPU, without
//! a heap, files or threads of its own. The caller maps the files, lends the
//! memory and, if it has threads, a dispatcher.
//!
//!   text -> normalize (times, money, units as words; sentences)
//!        -> g2p (lexicon, word classes, a spelling network for the rest)
//!        -> model (phonemes and a voice to samples) -> the sink, by sentence
//!
//! Needs three files: the published weights as safetensors (bf16 or f32), a
//! voice (510 rows of 256 floats) and the language pack made by
//! tools/kokoro_lang.sig. tests/fixtures/kokoro/manifest.json has their
//! sources, hashes and licences.
const std = @import("std");
const safetensors = @import("safetensors");

pub const kernels = @import("kernels.sig");
pub const nn = @import("nn.sig");
pub const model = @import("model.sig");
pub const pack = @import("pack.sig");
pub const phonemes = @import("phonemes.sig");
pub const table = @import("table.sig");
pub const g2p = @import("g2p.sig");
pub const lexicon = @import("lexicon.sig");
pub const numbers = @import("numbers.sig");
pub const spell = @import("spell.sig");
pub const tagger = @import("tagger.sig");
pub const normalize = @import("normalize.sig");

pub const Parallel = nn.Parallel;
pub const Task = nn.Task;
pub const Cancel = nn.Cancel;

pub const SAMPLE_RATE = model.SAMPLE_RATE;
/// Longest text of one `speak`, in bytes; `splitText` cuts longer ones.
pub const MAX_TEXT = 4096;
/// Most samples a sink gets at once: a tenth of a second.
pub const MAX_CHUNK = 2400;
pub const MIN_SPEED = 0.5;
pub const MAX_SPEED = 2.0;

pub const Error = error{ BadModel, BadLanguage, BadVoice, OutOfMemory, Cancelled, InvalidText, InvalidSpeed };

/// Takes the samples in order; returns false to stop, which ends `speak`
/// with error.Cancelled.
pub const Sink = struct {
    context: ?*anyopaque = null,
    write: *const fn (context: ?*anyopaque, samples: []const i16) bool,
};

pub const Options = struct {
    /// 1 is natural, 2 twice as fast.
    speed: f32 = 1,
    seed: u64 = 1,
    /// Cut a long first sentence at a pause, so that sound starts sooner.
    first_piece_split: bool = true,
};

pub const Stats = struct { samples: usize = 0, pieces: usize = 0, phonemes: usize = 0 };

/// A voice file: a row of 256 floats for each length of text.
pub const Voice = struct {
    rows: nn.Weights,
    const count = 510;

    pub fn parse(bytes: []const u8) Error!Voice {
        if (bytes.len != count * 256 * 4) return error.BadVoice;
        const voice: Voice = .{ .rows = .{ .bytes = bytes, .half = false } };
        for (0..count * 256) |i| if (!(@abs(voice.rows.at(i)) < 100)) return error.BadVoice;
        return voice;
    }
    pub fn style(self: Voice, length: usize) model.Style {
        var out: model.Style = undefined;
        self.rows.copy((length - 1) * 256, &out.timbre);
        self.rows.copy((length - 1) * 256 + 128, &out.prosody);
        return out;
    }
};

/// The most work memory a frame (1/40 s) of one piece takes, and what comes
/// on top. A test holds the network to them.
const FRAME_BYTES = 352 << 10;
const FIXED_BYTES = 6 << 20;
const FRAMES_PER_SECOND = SAMPLE_RATE / model.FRAME;
/// Four seconds: at half speed the silence around a word takes over two.
const LEAST_BYTES = FIXED_BYTES + 4 * FRAMES_PER_SECOND * FRAME_BYTES;
/// Phonemes a second at speed 1; a slower voice only splits pieces again.
const PHONEMES_PER_SECOND = 15;

/// Work memory for pieces of up to `max_seconds` of sound, at least 4. Longer sentences
/// are cut at a pause; 6 to 10 seconds keeps nearly all of them whole.
pub fn workBytes(size: struct { max_seconds: usize }) usize {
    return @max(LEAST_BYTES, FIXED_BYTES + size.max_seconds * FRAMES_PER_SECOND * FRAME_BYTES);
}

/// Length of the first part of `text` that fits one `speak`: whole sentences
/// when there are any, else whole words.
pub fn splitText(text: []const u8) usize {
    if (text.len <= MAX_TEXT) return text.len;
    var sentence: usize = 0;
    var space: usize = 0;
    for (text[0..MAX_TEXT], 1..) |c, end| {
        if (c == '\n' or (c == ' ' and end > 1 and std.mem.findScalar(u8, ".!?", text[end - 2]) != null)) sentence = end;
        if (c == ' ') space = end;
    }
    if (sentence > 0) return sentence;
    if (space > 0) return space;
    var end: usize = MAX_TEXT;
    while (end > MAX_TEXT - 4 and text[end] & 0xc0 == 0x80) end -= 1;
    return end;
}

/// About 300 KB: keep it static. One `speak` at a time.
pub const Engine = struct {
    weights: safetensors.Index,
    network: safetensors.Index,
    language: table.Pack,
    isa: kernels.Isa,
    tensors: [600]safetensors.TensorInfo,
    network_tensors: [80]safetensors.TensorInfo,
    folded: [4 * MAX_TEXT]u8,
    written: [8 * MAX_TEXT]u8,
    words: g2p.Workspace,
    sounds: lexicon.Sounds,

    /// Both files stay mapped, unchanged, while the engine lives. Their
    /// headers and the language pack are checked here; a tensor of the wrong
    /// size shows as BadModel when `speak` reaches it.
    pub fn init(self: *Engine, weights: []const u8, language: []const u8) Error!void {
        self.weights = safetensors.Index.parse(weights, &self.tensors) catch return error.BadModel;
        if (self.weights.find("decoder.generator.conv_post.weight_v") == null) return error.BadModel;
        self.language = table.Pack.open(language) catch return error.BadLanguage;
        self.network = safetensors.Index.parse(self.language.network, &self.network_tensors) catch return error.BadLanguage;
        self.isa = kernels.Isa.detect();
    }

    /// Speaks `text` (UTF-8, plain or light Markdown), sentence by sentence.
    pub fn speak(self: *Engine, text: []const u8, voice: Voice, options: Options, work: []align(64) u8, parallel: Parallel, sink: Sink, cancel: Cancel) Error!Stats {
        if (text.len > MAX_TEXT or !std.unicode.utf8ValidateSlice(text)) return error.InvalidText;
        if (!(options.speed >= MIN_SPEED and options.speed <= MAX_SPEED)) return error.InvalidSpeed;
        if (work.len < LEAST_BYTES) return error.OutOfMemory;
        var folded: normalize.Out = .{ .bytes = &self.folded };
        normalize.fold(text, &folded);
        var written: normalize.Out = .{ .bytes = &self.written };
        normalize.rewrite(folded.items(), &written);
        if (folded.full or written.full) return error.InvalidText;

        var arena: nn.Arena = .{ .bytes = work };
        var run: Run = .{
            .net = .{ .index = &self.weights, .isa = self.isa, .arena = &arena, .parallel = parallel, .cancel = cancel },
            .voice = voice,
            .options = options,
            .sink = sink,
            .max_frames = @min((work.len - FIXED_BYTES) / FRAME_BYTES, 30 * FRAMES_PER_SECOND),
        };
        var spelling = run.net;
        spelling.index = &self.network;
        const speller: g2p.Speller = .{ .lexicon = .{ .words = self.language.words }, .classes = self.language.classes, .net = &spelling };

        var sentences: normalize.Sentences = .{ .text = written.items() };
        while (sentences.next()) |sentence| {
            var rest = sentence;
            while (rest.len > 0) {
                const end = if (rest.len <= g2p.MAX_SENTENCE) rest.len else (std.mem.findScalarLast(u8, rest[0..g2p.MAX_SENTENCE], ' ') orelse (g2p.MAX_SENTENCE - 1)) + 1;
                self.sounds.len = 0;
                try speller.sentence(&self.words, rest[0..end], &self.sounds);
                rest = rest[end..];
                try run.sentence(self.sounds.from(0));
            }
        }
        return run.stats;
    }

    /// The phonemes `speak` would say for one plain sentence, for tests and
    /// logs; `phonemes.print` shows them. They last until the next call.
    pub fn pronounce(self: *Engine, sentence: []const u8, work: []align(64) u8) Error![]const u8 {
        if (sentence.len > g2p.MAX_SENTENCE) return error.InvalidText;
        var arena: nn.Arena = .{ .bytes = work };
        const net: nn.Net = .{ .index = &self.network, .isa = self.isa, .arena = &arena };
        const speller: g2p.Speller = .{ .lexicon = .{ .words = self.language.words }, .classes = self.language.classes, .net = &net };
        self.sounds.len = 0;
        try speller.sentence(&self.words, sentence, &self.sounds);
        return self.sounds.from(0);
    }
};

/// One `speak` in progress.
const Run = struct {
    net: nn.Net,
    voice: Voice,
    options: Options,
    sink: Sink,
    max_frames: usize,
    stats: Stats = .{},

    fn sentence(self: *Run, sounds: []const u8) Error!void {
        var rest = trimmed(sounds);
        const seconds = @as(f32, @floatFromInt(self.max_frames)) / FRAMES_PER_SECOND;
        const most: usize = @min(model.MAX_TOKENS - 2, @as(usize, @intFromFloat(seconds * PHONEMES_PER_SECOND * self.options.speed)));
        while (rest.len > 0) {
            var end = rest.len;
            if (self.stats.pieces == 0 and self.options.first_piece_split and end > FIRST_LONG) end = firstPause(rest) orelse end;
            if (end > most) end = pause(rest, most);
            const samples = while (true) {
                const some = trimmed(rest[0..end]);
                if (some.len == 0) break &.{};
                break self.piece(some) catch |err| switch (err) {
                    error.TooLong => {
                        if (end < 4) return error.OutOfMemory;
                        end = pause(rest, end / 2);
                        continue;
                    },
                    error.NoSpeech => &.{},
                    error.OutOfMemory => return error.OutOfMemory,
                    error.BadModel => return error.BadModel,
                    error.Cancelled => return error.Cancelled,
                };
            };
            const quiet: usize = if (end == rest.len) SENTENCE_PAUSE else if (weight(rest[end - 1]) > 0) CLAUSE_PAUSE else 0;
            if (samples.len > 0) try self.deliver(samples, quiet);
            rest = trimmed(rest[end..]);
        }
    }

    fn piece(self: *Run, sounds: []const u8) model.Error![]const f32 {
        var tokens: [model.MAX_TOKENS]u16 = undefined;
        tokens[0] = 0;
        for (sounds, tokens[1..][0..sounds.len]) |sound, *token| token.* = sound;
        tokens[sounds.len + 1] = 0;
        const style = self.voice.style(sounds.len);
        const samples = try model.synthesize(&self.net, tokens[0 .. sounds.len + 2], &style, .{
            .speed = self.options.speed,
            .max_frames = self.max_frames,
            .seed = self.options.seed +% self.stats.pieces,
        }, .{});
        self.stats.pieces += 1;
        self.stats.phonemes += sounds.len;
        // The samples stay readable: nothing else uses the arena until the
        // next piece.
        self.net.arena.free(0);
        return samples;
    }

    /// The network leaves a third of a second and more of near silence at both
    /// ends; between pieces that sounds like hesitation.
    fn deliver(self: *Run, samples: []const f32, quiet: usize) Error!void {
        const window = SAMPLE_RATE / 200;
        var first: usize = 0;
        while (first + window < samples.len and isQuiet(samples[first..][0..window])) first += window;
        var end = samples.len;
        while (end > first + window and isQuiet(samples[end - window .. end])) end -= window;
        first -|= LEAD;
        end = @min(samples.len, end + TAIL);
        var chunk: [MAX_CHUNK]i16 = undefined;
        var at = first;
        while (at < end) {
            const n = @min(chunk.len, end - at);
            for (samples[at..][0..n], chunk[0..n]) |x, *to| to.* = @intFromFloat(@round(std.math.clamp(x, -1, 1) * 32767));
            try self.send(chunk[0..n]);
            at += n;
        }
        @memset(&chunk, 0);
        var left = quiet;
        while (left > 0) {
            const n = @min(chunk.len, left);
            try self.send(chunk[0..n]);
            left -= n;
        }
    }

    fn send(self: *Run, samples: []const i16) Error!void {
        if (!self.sink.write(self.sink.context, samples)) return error.Cancelled;
        self.stats.samples += samples.len;
    }

    fn isQuiet(samples: []const f32) bool {
        for (samples) |x| if (@abs(x) > 0.004) return false;
        return true;
    }
};

/// Kept of the quiet around a piece, so soft starts and ends survive.
const LEAD = SAMPLE_RATE / 25;
const TAIL = SAMPLE_RATE / 12;
/// Added after a piece.
const SENTENCE_PAUSE = SAMPLE_RATE / 6;
const CLAUSE_PAUSE = SAMPLE_RATE / 20;
/// First sentences longer than this are cut at a pause, past the first few
/// phonemes, which alone would sound clipped.
const FIRST_LONG = 60;
const FIRST_LEAST = 14;

fn trimmed(sounds: []const u8) []const u8 {
    return std.mem.trim(u8, sounds, &.{phonemes.of(' ')});
}

/// How good a pause a phoneme mark is.
fn weight(sound: u8) usize {
    return switch (sound) {
        phonemes.of('.'), phonemes.of('!'), phonemes.of('?'), phonemes.of(';'), phonemes.of(':'), phonemes.of('…'), phonemes.of('—') => 3,
        phonemes.of(',') => 2,
        else => 0,
    };
}

fn firstPause(sounds: []const u8) ?usize {
    for (sounds, 0..) |sound, i| {
        if (i + 1 >= FIRST_LEAST and i + 1 < sounds.len and weight(sound) > 0 and sounds[i + 1] == phonemes.of(' ')) return i + 1;
    }
    return null;
}

/// Where to cut so that at most `most` sounds come first: after the best
/// pause past a third of the way, else between words, else anywhere.
fn pause(sounds: []const u8, most: usize) usize {
    var best: usize = most;
    var best_weight: usize = 0;
    for (sounds[0..most], 1..) |sound, end| {
        const w = if (sound == phonemes.of(' ')) 1 else weight(sound);
        if (w == 0 or w < best_weight or (end < most / 3 and w > 1)) continue;
        best = end;
        best_weight = w;
    }
    return best;
}

test {
    std.testing.refAllDecls(@This());
}

test "long text is cut at sentences, then words, never inside a letter" {
    var text: [3 * MAX_TEXT]u8 = undefined;
    @memset(&text, 'a');
    try std.testing.expectEqual(MAX_TEXT, splitText(&text));
    text[MAX_TEXT - 1] = 0xc3;
    text[MAX_TEXT] = 0xa9;
    try std.testing.expectEqual(MAX_TEXT - 1, splitText(&text));
    text[3000] = ' ';
    try std.testing.expectEqual(3001, splitText(&text));
    text[2000..][0..2].* = ". ".*;
    try std.testing.expectEqual(2002, splitText(&text));
    try std.testing.expectEqual(20, splitText(text[0..20]));
}

test "sounds are cut at the best pause" {
    const sounds = phonemes.literal("wˈʌn tˈu, θɹˈi fˈɔɹ; fˈIv sˈɪks sˈɛvən");
    try std.testing.expectEqualSlices(u8, phonemes.literal("wˈʌn tˈu, θɹˈi fˈɔɹ;"), sounds[0..pause(sounds, 25)]);
    try std.testing.expectEqualSlices(u8, phonemes.literal("wˈʌn tˈu,"), sounds[0..pause(sounds, 15)]);
    try std.testing.expectEqualSlices(u8, phonemes.literal("wˈʌn "), sounds[0..pause(sounds, 6)]);
    try std.testing.expectEqual(3, pause(sounds, 3));
}
