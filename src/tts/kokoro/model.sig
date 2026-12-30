//! The Kokoro-82M network (StyleTTS 2 with an iSTFTNet decoder): phoneme
//! tokens and a voice to 24 kHz samples. Follows the reference `kokoro`
//! package's model.py, modules.py and istftnet.py (Apache-2.0) stage by stage.
//!
//!   tokens -> PL-BERT -> duration encoder -> frames per token
//!                     -> pitch and loudness curves
//!   tokens -> text encoder -> frames -> decoder -> spectrum -> samples
const std = @import("std");
const kernels = @import("kernels.sig");
const nn = @import("nn.sig");
const safetensors = @import("safetensors");

const F8 = kernels.F8;
const Net = nn.Net;
const Signal = nn.Signal;
pub const Error = nn.Error || error{ TooLong, NoSpeech };

pub const SAMPLE_RATE = 24000;
/// Samples per duration frame (40 a second).
pub const FRAME = 600;
/// Longest token row, the silences at both ends included.
pub const MAX_TOKENS = 512;
pub const VOCABULARY = 178;
const HOP = 5;
const FFT = 20;
const BINS = FFT / 2 + 1;
const HARMONICS = 9;

/// A voice for one text length: how the decoder sounds, how the predictor speaks.
pub const Style = struct { timbre: [128]f32, prosody: [128]f32 };

pub const Settings = struct {
    speed: f32 = 1,
    /// Longest output in frames; a longer prediction fails with TooLong.
    max_frames: usize,
    /// Noise in the source, as the reference has it. Off only for tests.
    noise: bool = true,
    seed: u64 = 1,
};

/// Test hook: sees each named stage.
pub const Trace = struct {
    context: ?*anyopaque = null,
    see: ?*const fn (?*anyopaque, name: []const u8, signal: Signal) void = null,

    fn put(self: Trace, name: []const u8, signal: Signal) void {
        if (self.see) |see| see(self.context, name, signal);
    }
};

/// Speaks `tokens` (with the zero token at both ends). The samples live in
/// the arena, at its bottom: read them before the next call.
pub fn synthesize(net: *const Net, tokens: []const u16, style: *const Style, settings: Settings, trace: Trace) Error![]const f32 {
    if (tokens.len < 3) return error.NoSpeech;
    if (tokens.len > MAX_TOKENS) return error.TooLong;
    const arena = net.arena;
    const start = arena.keep();
    errdefer arena.free(start);

    // Kept to the end, so they come first.
    const samples_max = settings.max_frames * FRAME;
    const samples = try arena.floats(samples_max);
    const durations = try arena.floats(tokens.len);

    const kept = arena.keep();
    const encoded = try arena.signal(tokens.len, 640);
    {
        const mark = arena.keep();
        defer arena.free(mark);
        const context = try arena.signal(tokens.len, 512);
        try readText(net, context, tokens, trace);
        trace.put("d_en", context);
        try encodeDurations(net, encoded, context, &style.prosody);
        trace.put("d", encoded);
        const hidden = try arena.signal(tokens.len, 512);
        try net.lstm(hidden, encoded, "predictor.lstm");
        const logits = try arena.signal(tokens.len, 50);
        try net.linear(logits, hidden, "predictor.duration_proj.linear_layer");
        trace.put("dur_logits", logits);
        for (durations, 0..) |*duration, t| {
            var sum: f32 = 0;
            for (logits.row(t)[0..50]) |x| sum += kernels.sigmoid(@splat(x))[0];
            duration.* = sum / settings.speed;
        }
    }
    var frames: usize = 0;
    for (durations) |*duration| {
        duration.* = @max(1, roundHalfEven(duration.*));
        frames += @intFromFloat(duration.*);
    }
    if (frames > settings.max_frames) return error.TooLong;

    // Both curves run at two values a frame.
    const curves = try arena.signal(frames * 2, 2);
    {
        const mark = arena.keep();
        defer arena.free(mark);
        const stretched = try arena.signal(frames, 640);
        repeat(stretched, encoded, durations);
        const shared = try arena.signal(frames, 512);
        try net.lstm(shared, stretched, "predictor.shared");
        trace.put("shared", shared);
        for ([_][]const u8{ "predictor.F0", "predictor.N" }, 0..) |name, column| try curve(net, curves, column, shared, name, &style.prosody);
    }
    trace.put("curves", curves);

    const sound = try arena.signal(frames, 512);
    {
        const mark = arena.keep();
        defer arena.free(mark);
        const letters = try arena.signal(tokens.len, 512);
        try encodeLetters(net, letters, tokens);
        trace.put("t_en", letters);
        repeat(sound, letters, durations);
    }
    const out = samples[0 .. frames * FRAME];
    try decode(net, out, sound, curves, &style.timbre, settings, trace);
    arena.free(kept);
    return out;
}

fn roundHalfEven(x: f32) f32 {
    const low = @floor(x);
    const rest = x - low;
    if (rest < 0.5) return low;
    if (rest > 0.5) return low + 1;
    return if (@mod(low, 2) == 0) low else low + 1;
}

/// Each token's row, as many times as it has frames.
fn repeat(out: Signal, in: Signal, durations: []const f32) void {
    var t: usize = 0;
    for (durations, 0..) |duration, i| {
        for (0..@intFromFloat(duration)) |_| {
            @memcpy(out.row(t), in.row(i));
            t += 1;
        }
    }
}

const ALBERT = "bert.encoder.albert_layer_groups.0.albert_layers.0.";

/// PL-BERT: an ALBERT of twelve passes through one layer, over phonemes.
fn readText(net: *const Net, out: Signal, tokens: []const u16, trace: Trace) Error!void {
    const arena = net.arena;
    const width = 768;
    const hidden = try arena.signal(tokens.len, width);
    {
        const mark = arena.keep();
        defer arena.free(mark);
        const letters = try arena.signal(tokens.len, 128);
        const words = try net.find("bert.embeddings.word_embeddings", ".weight", VOCABULARY * 128);
        const places = try net.find("bert.embeddings.position_embeddings", ".weight", MAX_TOKENS * 128);
        const types = try net.find("bert.embeddings.token_type_embeddings", ".weight", 2 * 128);
        for (tokens, 0..) |token, t| {
            for (letters.row(t), 0..) |*x, i| x.* = words.at(@as(usize, token) * 128 + i) + places.at(t * 128 + i) + types.at(i);
        }
        try net.storedLayerNorm(letters, "bert.embeddings.LayerNorm", ".weight", ".bias", 1e-12);
        trace.put("bert_emb", letters);
        try net.linear(hidden, letters, "bert.encoder.embedding_hidden_mapping_in");
    }
    const query = try net.prepare(ALBERT ++ "attention.query", width, width);
    const key = try net.prepare(ALBERT ++ "attention.key", width, width);
    const value = try net.prepare(ALBERT ++ "attention.value", width, width);
    const dense = try net.prepare(ALBERT ++ "attention.dense", width, width);
    const widen = try net.prepare(ALBERT ++ "ffn", 2048, width);
    const narrow = try net.prepare(ALBERT ++ "ffn_output", width, 2048);
    const q = try arena.signal(tokens.len, width);
    const k = try arena.signal(tokens.len, width);
    const v = try arena.signal(tokens.len, width);
    const wide = try arena.signal(tokens.len, 2048);
    const heads = 12;
    const keys = std.mem.alignForward(usize, tokens.len, nn.PANEL);
    const scratch = Attention.head * keys + Attention.head * tokens.len + keys * tokens.len;
    const attention: Attention = .{
        .isa = net.isa,
        .q = q,
        .k = k,
        .v = v,
        .out = hidden,
        .scratch = (try arena.floats(heads * std.mem.alignForward(usize, scratch, 16))).ptr,
        .scratch_size = std.mem.alignForward(usize, scratch, 16),
    };
    for (0..12) |_| {
        try net.multiply(q, hidden, query);
        try net.multiply(k, hidden, key);
        try net.multiply(v, hidden, value);
        // The heads write into q's place once they are done reading it.
        net.parallel.each(heads, &attention);
        try net.multiply(k, q, dense);
        net.blend(hidden, k, 1, 1);
        try net.storedLayerNorm(hidden, ALBERT ++ "attention.LayerNorm", ".weight", ".bias", 1e-12);
        try net.multiply(wide, hidden, widen);
        net.apply(wide, kernels.geluTanh);
        try net.multiply(k, wide, narrow);
        net.blend(hidden, k, 1, 1);
        try net.storedLayerNorm(hidden, ALBERT ++ "full_layer_layer_norm", ".weight", ".bias", 1e-12);
    }
    trace.put("bert", hidden);
    try net.linear(out, hidden, "bert_encoder");
}

const Attention = struct {
    isa: kernels.Isa,
    q: Signal,
    k: Signal,
    v: Signal,
    out: Signal,
    scratch: [*]align(64) f32,
    scratch_size: usize,

    const head = 64;

    pub fn run(self: *const Attention, h: usize) void {
        const n = self.q.rows;
        const keys = std.mem.alignForward(usize, n, nn.PANEL);
        const at = h * head;
        const k_panels: [*]align(64) f32 = @alignCast(self.scratch + h * self.scratch_size);
        const v_panels: [*]align(64) f32 = @alignCast(k_panels + head * keys);
        const scores = v_panels + head * n;
        @memset(k_panels[0 .. head * keys], 0);
        for (0..n) |t| {
            const row = self.k.row(t)[at..][0..head];
            const panel = k_panels + t / nn.PANEL * head * nn.PANEL + t % nn.PANEL;
            for (row, 0..) |x, i| panel[i * nn.PANEL] = x * 0.125; // 1 / sqrt(64)
            const values = self.v.row(t)[at..][0..head];
            for (0..head / nn.PANEL) |p| v_panels[(p * n + t) * nn.PANEL ..][0..nn.PANEL].* = values[p * nn.PANEL ..][0..nn.PANEL].*;
        }
        @memset(scores[0 .. n * keys], 0);
        for (0..keys / nn.PANEL) |p| kernels.addProduct(self.isa, n, head, self.q.data + at, self.q.stride, k_panels + p * head * nn.PANEL, scores + p * nn.PANEL, keys);
        for (0..n) |t| {
            kernels.softmax(scores[t * keys ..][0..keys], n);
            // Softmax leaves the padding undefined.
            @memset(scores[t * keys + n .. (t + 1) * keys], 0);
            @memset(self.q.row(t)[at..][0..head], 0);
        }
        for (0..head / nn.PANEL) |p| kernels.addProduct(self.isa, n, n, scores, keys, v_panels + p * n * nn.PANEL, self.q.data + at + p * nn.PANEL, self.q.stride);
    }
};

/// Three bidirectional LSTMs, each followed by a norm the voice steers; the
/// voice also joins every row.
fn encodeDurations(net: *const Net, out: Signal, in: Signal, voice: *const [128]f32) Error!void {
    const mark = net.arena.keep();
    defer net.arena.free(mark);
    const hidden = try net.arena.signal(in.rows, 512);
    joinVoice(out, in, voice);
    inline for (.{ "0", "2", "4" }, .{ "1", "3", "5" }) |recurrent, norm| {
        try net.lstm(hidden, out, "predictor.text_encoder.lstms." ++ recurrent);
        const gain, const shift = try net.styleGains("predictor.text_encoder.lstms." ++ norm ++ ".fc", voice, 512, 512);
        net.layerNorm(hidden, gain, shift, 1e-5);
        joinVoice(out, hidden, voice);
    }
}

fn joinVoice(out: Signal, in: Signal, voice: *const [128]f32) void {
    for (0..in.rows) |t| {
        @memcpy(out.row(t)[0..512], in.row(t));
        @memcpy(out.row(t)[512..][0..128], voice);
    }
}

/// Pitch or loudness: three residual blocks and a projection to one value.
fn curve(net: *const Net, out: Signal, column: usize, in: Signal, name: []const u8, voice: *const [128]f32) Error!void {
    const arena = net.arena;
    const mark = arena.keep();
    defer arena.free(mark);
    var names: Names = .{ .prefix = name };
    const first = try arena.signal(in.rows, 512);
    try residual(net, first, in, names.of(".0"), voice, false);
    const second = try arena.signal(in.rows * 2, 256);
    try residual(net, second, first, names.of(".1"), voice, true);
    const third = try arena.signal(in.rows * 2, 256);
    try residual(net, third, second, names.of(".2"), voice, false);
    const value = try arena.signal(in.rows * 2, 1);
    try net.linear(value, third, names.of("_proj"));
    for (0..out.rows) |t| out.row(t)[column] = value.row(t)[0];
}

/// Builds tensor names a level below a prefix.
const Names = struct {
    prefix: []const u8,
    buffer: [96]u8 = undefined,

    fn of(self: *Names, suffix: []const u8) []const u8 {
        // Every prefix and suffix here is a short literal.
        return std.fmt.bufPrint(&self.buffer, "{s}{s}", .{ self.prefix, suffix }) catch unreachable;
    }
};

/// AdaIN residual block: (convolved + straight path) / sqrt 2, optionally at
/// twice the rate.
fn residual(net: *const Net, out: Signal, in: Signal, name: []const u8, voice: *const [128]f32, double: bool) Error!void {
    const arena = net.arena;
    const mark = arena.keep();
    defer arena.free(mark);
    var names: Names = .{ .prefix = name };
    var a = try arena.signal(in.rows, in.cols);
    try net.styled(a, in, names.of(".norm1.fc"), voice, .{ .leaky = 0.2 });
    if (double) {
        const twice = try arena.signal(out.rows, in.cols);
        try doubleRate(net, twice, a, names.of(".pool"));
        a = twice;
    }
    const b = try arena.signal(out.rows, out.cols);
    try net.convolve(b, a, names.of(".conv1"), .same(3, 1));
    try net.styled(b, b, names.of(".norm2.fc"), voice, .{ .leaky = 0.2 });
    // The straight path goes first so the convolution can add to it.
    var straight = in;
    if (double) {
        for (0..out.rows) |t| @memcpy(a.row(t), in.row(t / 2));
        straight = a;
    }
    if (in.cols != out.cols) {
        try net.convolve(out, straight, names.of(".conv1x1"), .{ .normed = true, .bias = false });
    } else {
        @memcpy(out.values(), straight.values());
    }
    var shape: Net.Shape = .same(3, 1);
    shape.add = true;
    try net.convolve(out, b, names.of(".conv2"), shape);
    net.blend(out, out, std.math.sqrt1_2, 0);
}

/// Per-channel transposed convolution, kernel 3, stride 2.
fn doubleRate(net: *const Net, out: Signal, in: Signal, name: []const u8) Error!void {
    const mark = net.arena.keep();
    defer net.arena.free(mark);
    const taps = try net.arena.floats(4 * in.stride);
    @memset(taps, 0);
    const weights = try net.find(name, ".weight_v", in.cols * 3);
    const lengths = try net.find(name, ".weight_g", in.cols);
    const biases = try net.find(name, ".bias", in.cols);
    for (0..in.cols) |c| {
        const w = [3]f32{ weights.at(c * 3), weights.at(c * 3 + 1), weights.at(c * 3 + 2) };
        const scale = lengths.at(c) / @sqrt(w[0] * w[0] + w[1] * w[1] + w[2] * w[2]);
        for (0..3) |k| taps[k * in.stride + c] = w[k] * scale;
        taps[3 * in.stride + c] = biases.at(c);
    }
    for (0..in.rows) |n| {
        const now = in.row(n);
        // The row past the end is margin: zero.
        const next = (in.data + (n + 1) * in.stride)[0..in.stride];
        const even = out.row(2 * n);
        const odd = out.row(2 * n + 1);
        for (0..in.stride) |c| {
            const bias = taps[3 * in.stride + c];
            even[c] = now[c] * taps[in.stride + c] + bias;
            odd[c] = now[c] * taps[2 * in.stride + c] + next[c] * taps[c] + bias;
        }
    }
}

/// Phonemes as sound: embedding, three convolutions, an LSTM.
fn encodeLetters(net: *const Net, out: Signal, tokens: []const u16) Error!void {
    const mark = net.arena.keep();
    defer net.arena.free(mark);
    var a = try net.arena.signal(tokens.len, 512);
    var b = try net.arena.signal(tokens.len, 512);
    const letters = try net.find("text_encoder.embedding", ".weight", VOCABULARY * 512);
    for (tokens, 0..) |token, t| letters.copy(@as(usize, token) * 512, a.row(t));
    inline for (.{ "0", "1", "2" }) |n| {
        try net.convolve(b, a, "text_encoder.cnn." ++ n ++ ".0", .same(5, 1));
        try net.storedLayerNorm(b, "text_encoder.cnn." ++ n ++ ".1", ".gamma", ".beta", 1e-5);
        const Slope = struct {
            inline fn leaky(x: F8) F8 {
                return kernels.leaky(x, 0.2);
            }
        };
        net.apply(b, Slope.leaky);
        std.mem.swap(Signal, &a, &b);
    }
    try net.lstm(out, a, "text_encoder.lstm");
}

fn decode(net: *const Net, out: []f32, sound: Signal, curves: Signal, voice: *const [128]f32, settings: Settings, trace: Trace) Error!void {
    const arena = net.arena;
    const frames = sound.rows;
    // The generator's input stays; everything the decoder needs besides goes.
    var x = try arena.signal(frames * 2, 512);
    {
        const mark = arena.keep();
        defer arena.free(mark);
        const pitch = try arena.signal(frames, 1);
        const loudness = try arena.signal(frames, 1);
        try halveCurve(net, pitch, curves, 0, "decoder.F0_conv");
        try halveCurve(net, loudness, curves, 1, "decoder.N_conv");
        const small = try arena.signal(frames, 64);
        try net.convolve(small, sound, "decoder.asr_res.0", .{ .normed = true });

        const joined = try arena.signal(frames, 1090);
        const wide = try arena.signal(frames, 1024);
        {
            const inner = arena.keep();
            defer arena.free(inner);
            const first = try arena.signal(frames, 514);
            for (0..frames) |t| {
                const row = first.row(t);
                @memset(row, 0);
                @memcpy(row[0..512], sound.row(t));
                row[512] = pitch.row(t)[0];
                row[513] = loudness.row(t)[0];
            }
            try residual(net, wide, first, "decoder.encode", voice, false);
        }
        trace.put("dec_encode", wide);
        inline for (0..4) |i| {
            for (0..frames) |t| {
                const row = joined.row(t);
                @memset(row[1088..], 0);
                @memcpy(row[0..1024], wide.row(t));
                @memcpy(row[1024..][0..64], small.row(t));
                row[1088] = pitch.row(t)[0];
                row[1089] = loudness.row(t)[0];
            }
            const name = std.fmt.comptimePrint("decoder.decode.{d}", .{i});
            try residual(net, if (i < 3) wide else x, joined, name, voice, i == 3);
            trace.put(std.fmt.comptimePrint("dec_decode{d}", .{i}), if (i < 3) wide else x);
        }
    }
    x = try generate(net, x, curves, voice, settings, trace);
    inverseTransform(net, out, x);
}

/// Kernel 3, stride 2, one channel.
fn halveCurve(net: *const Net, out: Signal, curves: Signal, column: usize, name: []const u8) Error!void {
    const weights = try net.find(name, ".weight_v", 3);
    const length = (try net.find(name, ".weight_g", 1)).at(0);
    const bias = (try net.find(name, ".bias", 1)).at(0);
    const w = [3]f32{ weights.at(0), weights.at(1), weights.at(2) };
    const scale = length / @sqrt(w[0] * w[0] + w[1] * w[1] + w[2] * w[2]);
    for (0..out.rows) |t| {
        const at = curves.data + 2 * t * curves.stride + column;
        const before = if (t == 0) 0 else (at - curves.stride)[0];
        @memset(out.row(t), 0);
        out.row(t)[0] = bias + scale * (before * w[0] + at[0] * w[1] + at[curves.stride] * w[2]);
    }
}

const GENERATOR = "decoder.generator.";

/// Two upsampling stages, each fed by the pitched source and three residual
/// stacks; returns log magnitude and phase, 22 channels at 4800 rows a second.
fn generate(net: *const Net, in: Signal, curves: Signal, voice: *const [128]f32, settings: Settings, trace: Trace) Error!Signal {
    const arena = net.arena;
    // 80 rows a second in; 800 after the first stage, 4800 after the second.
    const spectrum = try arena.signal(in.rows * 60 + 1, 2 * BINS);
    try source(net, spectrum, curves, settings);
    trace.put("source", spectrum);
    var x = in;
    inline for (.{ 10, 6 }, .{ 256, 128 }, 0..) |rate, channels, stage| {
        const rows = x.rows * rate + stage; // the last stage repeats a row at the front
        const Slope = struct {
            inline fn leaky(v: F8) F8 {
                return kernels.leaky(v, 0.1);
            }
        };
        net.apply(x, Slope.leaky);
        const next = try arena.signal(rows, channels);
        const up: Signal = .{ .data = @alignCast(next.data + stage * next.stride), .rows = rows - stage, .cols = channels, .stride = next.stride };
        try net.upsample(up, x, std.fmt.comptimePrint(GENERATOR ++ "ups.{d}", .{stage}), rate);
        trace.put(std.fmt.comptimePrint("ups{d}", .{stage}), up);
        if (stage == 1) @memcpy(next.row(0), next.row(2)); // reflection: the row after the first
        {
            const mark = arena.keep();
            defer arena.free(mark);
            const sung = try arena.signal(rows, channels);
            const conv = std.fmt.comptimePrint(GENERATOR ++ "noise_convs.{d}", .{stage});
            try net.convolve(sung, spectrum, conv, if (stage == 0) .{ .kernel = 12, .stride = 6, .padding = 3 } else .{});
            const a = try arena.signal(rows, channels);
            const b = try arena.signal(rows, channels);
            try stack(net, sung, a, b, std.fmt.comptimePrint(GENERATOR ++ "noise_res.{d}", .{stage}), if (stage == 0) 7 else 11, voice);
            net.blend(next, sung, 1, 1);
        }
        {
            const mark = arena.keep();
            defer arena.free(mark);
            const sum = try arena.signal(rows, channels);
            const one = try arena.signal(rows, channels);
            const a = try arena.signal(rows, channels);
            const b = try arena.signal(rows, channels);
            inline for (.{ 3, 7, 11 }, 0..) |kernel, n| {
                // The last stack may eat its input.
                const target = switch (n) {
                    0 => sum,
                    1 => one,
                    else => next,
                };
                if (n < 2) net.blend(target, next, 0, 1);
                try stack(net, target, a, b, std.fmt.comptimePrint(GENERATOR ++ "resblocks.{d}", .{stage * 3 + n}), kernel, voice);
                if (n == 1) net.blend(sum, target, 1, 1);
            }
            net.blend(next, sum, 1.0 / 3.0, 1.0 / 3.0);
        }
        trace.put(std.fmt.comptimePrint("stage{d}", .{stage}), next);
        x = next;
    }
    const Slope = struct {
        inline fn leaky(v: F8) F8 {
            return kernels.leaky(v, 0.01);
        }
    };
    net.apply(x, Slope.leaky);
    try net.convolve(spectrum, x, GENERATOR ++ "conv_post", .same(7, 1));
    trace.put("conv_post", spectrum);
    return spectrum;
}

/// Three rounds of norm, snake, dilated convolution, norm, snake,
/// convolution, each added to `x`. `a` and `b` are scratch.
fn stack(net: *const Net, x: Signal, a: Signal, b: Signal, comptime name: []const u8, comptime kernel: usize, voice: *const [128]f32) Error!void {
    inline for (.{ 1, 3, 5 }, 0..) |dilation, i| {
        const at = std.fmt.comptimePrint(".{d}", .{i});
        try net.styled(a, x, name ++ ".adain1" ++ at ++ ".fc", voice, .{ .snake = name ++ ".alpha1" ++ at });
        try net.convolve(b, a, name ++ ".convs1" ++ at, .same(kernel, dilation));
        try net.styled(b, b, name ++ ".adain2" ++ at ++ ".fc", voice, .{ .snake = name ++ ".alpha2" ++ at });
        var shape: Net.Shape = .same(kernel, 1);
        shape.add = true;
        try net.convolve(x, b, name ++ ".convs2" ++ at, shape);
    }
}

/// The excitation: nine harmonics of the pitch where there is voice, noise
/// elsewhere, as magnitude and phase of a short transform.
fn source(net: *const Net, out: Signal, curves: Signal, settings: Settings) Error!void {
    const arena = net.arena;
    const mark = arena.keep();
    defer arena.free(mark);
    const up = 300; // samples per pitch value
    const total = curves.rows * up;
    // Ten extra samples each side for the reflected edges.
    const wave = try arena.floats(total + FFT);
    const mix = try net.find(GENERATOR ++ "m_source.l_linear", ".weight", HARMONICS);
    const offset = (try net.find(GENERATOR ++ "m_source.l_linear", ".bias", 1)).at(0);
    var weights: [16]f32 = @splat(0);
    mix.copy(0, weights[0..HARMONICS]);

    var random = std.Random.DefaultPrng.init(settings.seed);
    var gauss: Gauss = .{ .random = random.random() };
    // Phase in turns. The reference sums it at the pitch's own rate and
    // stretches it 300 times, straight lines between the middles. Its random
    // first phases fall between the values it reads, so all start at zero.
    var phase: [16]f64 = @splat(0);
    var before: [16]f64 = undefined;
    const samples = wave[FFT / 2 ..][0..total];
    var steps: [16]f64 = @splat(0);
    for (0..curves.rows) |i| {
        if (i % 64 == 0) try net.cancel.check();
        const f0: f64 = curves.row(i)[0];
        before = phase;
        for (0..HARMONICS) |h| {
            const turns = f0 * @as(f64, @floatFromInt(h + 1)) / SAMPLE_RATE;
            steps[h] = (turns - @floor(turns)) * up;
            phase[h] += steps[h];
        }
        // phase[] now belongs to the middle of value i, sample 300 i + 149.5.
        const voiced = f0 > 10;
        const following: f64 = if (i + 1 < curves.rows) curves.row(i + 1)[0] else 0;
        for (0..up) |j| {
            const position = (@as(f64, @floatFromInt(j)) - 149.5) / up;
            var angles: [16]f32 = @splat(0);
            for (0..HARMONICS) |h| {
                var turns = phase[h];
                if (position < 0) {
                    if (i > 0) turns += position * (phase[h] - before[h]);
                } else if (i + 1 < curves.rows) {
                    const t = following * @as(f64, @floatFromInt(h + 1)) / SAMPLE_RATE;
                    turns += position * (t - @floor(t)) * up;
                }
                angles[h] = @floatCast((turns - @floor(turns)) * std.math.tau);
            }
            const amplitude: f32 = if (voiced) 0.1 else 0;
            const noise: f32 = if (!settings.noise) 0 else if (voiced) 0.003 else 0.1 / 3.0;
            var sum = offset;
            inline for (.{ 0, 8 }) |half| {
                var waves = kernels.sin(angles[half..][0..8].*) * @as(F8, @splat(amplitude));
                if (noise != 0) waves += gauss.eight() * @as(F8, @splat(noise));
                sum += @reduce(.Add, waves * @as(F8, weights[half..][0..8].*));
            }
            samples[i * up + j] = sum;
        }
    }
    kernels.map(wave, kernels.tanh);
    // wave.len is a multiple of 4 only: the last group by hand.
    for (wave[wave.len / 8 * 8 ..]) |*x| x.* = kernels.tanh(@splat(x.*))[0];
    for (0..FFT / 2) |i| {
        wave[FFT / 2 - 1 - i] = samples[1 + i];
        wave[FFT / 2 + total + i] = samples[total - 2 - i];
    }

    var table: [FFT * 2 * nn.PANEL]f32 align(64) = @splat(0);
    for (0..FFT) |n| {
        const window = 0.5 - 0.5 * @cos(std.math.tau * @as(f64, @floatFromInt(n)) / FFT);
        for (0..BINS) |k| {
            const angle = std.math.tau * @as(f64, @floatFromInt((n * k) % FFT)) / FFT;
            table[n * nn.PANEL + k] = @floatCast(window * @cos(angle));
            table[(FFT + n) * nn.PANEL + k] = @floatCast(-window * @sin(angle));
        }
    }
    @memset(out.values(), 0);
    var parts: [2][nn.PANEL]f32 = undefined;
    for (0..out.rows) |t| {
        parts = @splat(@splat(0));
        for (0..2) |p| kernels.addProduct(net.isa, 1, FFT, wave.ptr + t * HOP, 0, table[p * FFT * nn.PANEL ..].ptr, &parts[p], 0);
        const row = out.row(t);
        for (0..BINS) |k| {
            const re = parts[0][k];
            // The ends have no imaginary part; keep the reference's +0.
            const im = if (k == 0 or k == BINS - 1) 0 else parts[1][k];
            row[k] = @sqrt(re * re + im * im);
            row[BINS + k] = std.math.atan2(im, re);
        }
    }
}

const Gauss = struct {
    random: std.Random,

    /// Eight normal values: Box-Muller, four pairs.
    fn eight(self: *Gauss) F8 {
        const bits: @Vector(8, u32) = @bitCast([4]u64{ self.random.int(u64), self.random.int(u64), self.random.int(u64), self.random.int(u64) });
        // Floats in [1, 2), then away from zero for the logarithm.
        const unit: [8]f32 = @as(F8, @bitCast((bits >> @splat(9)) | @as(@Vector(8, u32), @splat(0x3f800000)))) - @as(F8, @splat(1));
        var out: [8]f32 = undefined;
        for (0..4) |i| {
            const radius = @sqrt(-2 * @log(1 - unit[i]));
            out[i] = radius;
            out[i + 4] = radius;
        }
        const angle: F8 = .{ unit[4], unit[5], unit[6], unit[7], unit[4], unit[5], unit[6], unit[7] };
        const quarter: F8 = .{ 0, 0, 0, 0, 0.25, 0.25, 0.25, 0.25 };
        return @as(F8, out) * kernels.sin((angle + quarter) * @as(F8, @splat(std.math.tau)));
    }
};

/// Magnitude e^x and phase sin(x) to samples: inverse transform, window,
/// overlap, divided by the overlapped window.
fn inverseTransform(net: *const Net, out: []f32, spectrum: Signal) void {
    _ = net;
    // [re, im] rows to twenty windowed samples; see `source` for the window.
    var from_re: [BINS][FFT]f32 = undefined;
    var from_im: [BINS][FFT]f32 = undefined;
    var window: [FFT]f32 = undefined;
    for (0..FFT) |n| {
        const w = 0.5 - 0.5 * @cos(std.math.tau * @as(f64, @floatFromInt(n)) / FFT);
        window[n] = @floatCast(w * w);
        for (0..BINS) |k| {
            const angle = std.math.tau * @as(f64, @floatFromInt((n * k) % FFT)) / FFT;
            const both: f64 = if (k == 0 or k == BINS - 1) 1 else 2;
            from_re[k][n] = @floatCast(w * both * @cos(angle) / FFT);
            from_im[k][n] = if (both == 1) 0 else @floatCast(-w * both * @sin(angle) / FFT);
        }
    }
    @memset(out, 0);
    for (0..spectrum.rows) |t| {
        const row = spectrum.row(t);
        var magnitude: [16]f32 = undefined;
        var phase: [24]f32 = @splat(0);
        @memcpy(phase[0..BINS], row[BINS..][0..BINS]);
        inline for (.{ 0, 8 }) |i| magnitude[i..][0..8].* = kernels.exp(row[i..][0..8].*);
        var re: [16]f32 = undefined;
        var im: [16]f32 = undefined;
        inline for (.{ 0, 8 }) |i| {
            const angle = kernels.sin(phase[i..][0..8].*);
            re[i..][0..8].* = kernels.cos(angle) * @as(F8, magnitude[i..][0..8].*);
            im[i..][0..8].* = kernels.sin(angle) * @as(F8, magnitude[i..][0..8].*);
        }
        var piece: @Vector(FFT, f32) = @splat(0);
        for (0..BINS) |k| {
            piece += @as(@Vector(FFT, f32), @splat(re[k])) * @as(@Vector(FFT, f32), from_re[k]);
            piece += @as(@Vector(FFT, f32), @splat(im[k])) * @as(@Vector(FFT, f32), from_im[k]);
        }
        const samples: [FFT]f32 = piece;
        const at = t * HOP;
        for (samples, 0..) |x, n| {
            if (at + n < FFT / 2) continue;
            const to = at + n - FFT / 2;
            if (to < out.len) out[to] += x;
        }
    }
    for (out, 0..) |*x, i| {
        const at = i + FFT / 2;
        var sum: f32 = 0;
        for (0..FFT / HOP) |back| {
            const t = @as(isize, @intCast(at / HOP)) - @as(isize, @intCast(back));
            if (t < 0 or t >= spectrum.rows) continue;
            sum += window[at - @as(usize, @intCast(t)) * HOP];
        }
        x.* /= sum;
    }
}
