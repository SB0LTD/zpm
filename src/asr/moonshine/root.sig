//! @zpm/moonshine: English speech recognition with Moonshine Tiny Streaming,
//! on the CPU, in Sig alone. No heap, no files, no threads of its own.
//!
//!   try moonshine.Weights.pack(model_file, packed_memory, parallel);
//!   const weights = try moonshine.Weights.fromPacked(packed_memory);
//!   const words = try moonshine.Tokenizer.init(tokenizer_file, &token_index);
//!   var ear = try moonshine.Recognizer.init(&weights, &words, memory, .{});
//!   const text = try ear.transcribe(pcm, &out);          // a whole recording
//!   ear.start(); try ear.feed(chunk);                    // or a live one
//!   const so_far = try ear.partial(&out);
//!   const text = try ear.finish(&out);
//!
//! Audio is 16 kHz mono f32 in [-1, 1]. The model is MIT licensed, from
//! huggingface.co/moonshine-ai/moonshine-streaming-tiny (model.safetensors,
//! tokenizer.json). Results match the transformers implementation; see
//! tests/test_moonshine.sig.
const config = @import("config.sig");
pub const kernels = @import("kernels.sig");
const tokenizer = @import("tokenizer.sig");
const weights_file = @import("weights.sig");
const encoder = @import("encoder.sig");
const decoder = @import("decoder.sig");

pub const Config = config.Config;
pub const Window = config.Window;
pub const tiny = config.tiny;
pub const Parallel = kernels.Parallel;
pub const Task = kernels.Task;
pub const Tokenizer = tokenizer.Tokenizer;
pub const TokenIndex = tokenizer.Index;
pub const Error = weights_file.Error || tokenizer.Error || error{ MemoryTooSmall, BadLength, AudioTooLong, InvalidSample, NotStarted };

/// Weights and recognizer of another shape: the tests use a small one.
pub const WeightsOf = weights_file.Weights;
pub const Weights = WeightsOf(tiny);
pub const Recognizer = Engine(tiny);
/// Memory `Weights.pack` fills.
pub const packed_bytes = Weights.packed_bytes;
/// Memory one Recognizer needs for utterances of up to `max_seconds`.
pub const stateBytes = Recognizer.stateBytes;

pub const Options = struct {
    /// Longest utterance held at once, up to 81 s. Memory grows with it, and
    /// the model itself loses words in utterances much beyond 30 s.
    max_seconds: usize = 30,
    parallel: Parallel = .{},
    /// Stop a transcript that only repeats itself. The reference has no such
    /// guard, just the length limit; noise can make the model loop.
    stop_loops: bool = true,
};

pub fn Engine(comptime cfg: Config) type {
    const EngineWeights = weights_file.Weights(cfg);
    const Encoder = encoder.Encoder(cfg);
    const Decoder = decoder.Decoder(cfg);
    const steps_per_second = cfg.sample_rate / cfg.step();
    const longest_seconds = cfg.positions / steps_per_second;

    return struct {
        const Self = @This();
        const token_cap = tokenLimit(longest_seconds * cfg.sample_rate);

        const State = struct {
            encoder: Encoder,
            decoder: Decoder,
            /// The begin token, then the transcript so far. It is the draft
            /// the next decode checks before it goes on.
            tokens: [token_cap + 1]u32,
            token_count: usize,
            samples: usize,
            phase: enum { idle, listening, done },
        };
        const state_size = (@sizeOf(State) + 63) / 64 * 64;

        state: *State,
        weights: *const EngineWeights,
        words: ?*const Tokenizer,
        options: Options,

        pub fn stateBytes(max_seconds: usize) usize {
            const seconds = @min(max_seconds, longest_seconds);
            return state_size + 4 * Decoder.cacheLength(tokenLimit(seconds * cfg.sample_rate) + 1, seconds * steps_per_second);
        }

        /// `memory` holds `stateBytes(max_seconds)` bytes and belongs to the
        /// recognizer until it is dropped. Weights and words may be shared.
        pub fn init(weights: *const EngineWeights, words: ?*const Tokenizer, memory: []align(64) u8, options: Options) Error!Self {
            if (options.max_seconds == 0 or options.max_seconds > longest_seconds) return error.BadLength;
            if (memory.len < Self.stateBytes(options.max_seconds)) return error.MemoryTooSmall;
            const state: *State = @ptrCast(@alignCast(memory.ptr));
            const room = tokenLimit(options.max_seconds * cfg.sample_rate) + 1;
            const steps = options.max_seconds * steps_per_second;
            const cache: [*]f32 = @ptrCast(@alignCast(memory[state_size..].ptr));
            state.decoder.init(cache[0..Decoder.cacheLength(room, steps)], room, steps);
            state.token_count = 0;
            state.samples = 0;
            state.phase = .idle;
            state.encoder.reset();
            return .{ .state = state, .weights = weights, .words = words, .options = options };
        }

        /// The reference's limit: 6.5 tokens a second, rounded up.
        fn tokenLimit(samples: usize) usize {
            const most = @as(f64, @floatFromInt(samples)) / cfg.sample_rate * cfg.tokens_per_second;
            return @intFromFloat(@ceil(most));
        }

        pub fn maxSamples(self: *const Self) usize {
            return self.options.max_seconds * cfg.sample_rate;
        }

        // ---- streaming ----

        /// Begins an utterance and forgets the one before.
        pub fn start(self: *Self) void {
            const s = self.state;
            s.encoder.reset();
            s.decoder.steps = 0;
            s.token_count = 0;
            s.samples = 0;
            s.phase = .listening;
        }

        /// Adds audio of any length. Too much audio changes nothing: finish,
        /// start again and feed the rest.
        pub fn feed(self: *Self, samples: []const f32) Error!void {
            const s = self.state;
            if (s.phase != .listening) return error.NotStarted;
            if (samples.len > self.maxSamples() - s.samples) return error.AudioTooLong;
            // Far beyond full scale is as wrong as NaN and would overflow.
            for (samples) |x| if (!(@abs(x) <= 1e6)) return error.InvalidSample;
            s.samples += samples.len;
            s.encoder.feed(self.weights, self.options.parallel, samples, self.sink());
        }
        pub fn feedI16(self: *Self, samples: []const i16) Error!void {
            if (self.state.phase != .listening) return error.NotStarted;
            if (samples.len > self.maxSamples() - self.state.samples) return error.AudioTooLong;
            var block: [1024]f32 = undefined;
            var at: usize = 0;
            while (at < samples.len) {
                const n = @min(block.len, samples.len - at);
                for (block[0..n], samples[at..][0..n]) |*to, x| to.* = @as(f32, @floatFromInt(x)) / 32768;
                try self.feed(block[0..n]);
                at += n;
            }
        }

        /// Text of the audio so far, except the last 0.24 s the encoder still
        /// waits on. Costs a decode of the whole utterance, eight tokens at a
        /// time as long as the text did not change.
        pub fn partial(self: *Self, output: []u8) Error![]const u8 {
            if (self.state.phase != .listening) return error.NotStarted;
            self.decode();
            return self.text(output);
        }

        /// Ends the utterance and returns its text.
        pub fn finish(self: *Self, output: []u8) Error![]const u8 {
            const s = self.state;
            if (s.phase == .listening) {
                s.phase = .done;
                // The reference masks a recording without one whole frame.
                if (s.samples >= cfg.frame) {
                    s.encoder.finish(self.weights, self.options.parallel, self.sink());
                    self.decode();
                }
            } else if (s.phase == .idle) return error.NotStarted;
            return self.text(output);
        }

        /// Tokens of the last partial or final text, without begin and end.
        pub fn tokens(self: *const Self) []const u32 {
            return self.state.tokens[1..][0..self.state.token_count];
        }

        fn text(self: *const Self, output: []u8) Error![]const u8 {
            return (self.words orelse return output[0..0]).decode(self.tokens(), output);
        }

        // ---- whole recordings ----

        /// Text of a recording. One longer than `max_seconds` is cut at the
        /// quietest spots and the parts are joined with spaces.
        pub fn transcribe(self: *Self, samples: []const f32, output: []u8) Error![]const u8 {
            var rest = samples;
            var used: usize = 0;
            while (true) {
                const n = if (rest.len <= self.maxSamples()) rest.len else quietest(rest[0..self.maxSamples()]);
                self.start();
                try self.feed(rest[0..n]);
                const gap: usize = @intFromBool(used > 0);
                if (output.len < used + gap) return error.OutputTooSmall;
                const part = try self.finish(output[used + gap ..]);
                if (part.len > 0) {
                    @memmove(output[used + gap ..][0..part.len], part);
                    if (gap == 1) output[used] = ' ';
                    used += gap + part.len;
                }
                rest = rest[n..];
                if (rest.len == 0) return output[0..used];
            }
        }

        /// Middle of the quietest 0.1 s in the last 40 % of the samples.
        fn quietest(samples: []const f32) usize {
            const width = cfg.sample_rate / 10;
            var at = samples.len / 5 * 3;
            var cut = samples.len;
            var least: f32 = @bitCast(@as(u32, 0x7f800000));
            while (at + width <= samples.len) : (at += width / 4) {
                var power: f32 = 0;
                for (samples[at..][0..width]) |x| power += x * x;
                if (power < least) {
                    least = power;
                    cut = at + width / 2;
                }
            }
            return cut;
        }

        // ---- decoding ----

        const Sink = struct {
            engine: *Self,
            pub fn steps(self: Sink, rows: []const f32) void {
                const e = self.engine;
                e.state.decoder.append(e.weights, e.options.parallel, rows);
            }
        };
        fn sink(self: *Self) Sink {
            return .{ .engine = self };
        }

        /// Greedy decoding. The tokens of the previous decode are a draft:
        /// they are checked in batches and kept up to the first difference,
        /// which gives the same text as starting over.
        fn decode(self: *Self) void {
            const s = self.state;
            const limit = tokenLimit(s.samples);
            const draft = @min(s.token_count, limit);
            s.token_count = 0;
            if (s.decoder.steps == 0) return;
            s.tokens[0] = cfg.bos;
            var count: usize = 0;
            var next: u32 = undefined;
            check: while (true) {
                const n = @min(decoder.batch, draft + 1 - count);
                const logits = s.decoder.forward(self.weights, self.options.parallel, s.tokens[count..][0..n], count);
                for (0..n) |i| {
                    next = best(logits[i * cfg.vocabulary ..][0..cfg.vocabulary]);
                    if (count == draft or next != s.tokens[count + 1]) break :check;
                    count += 1;
                }
            }
            while (next != cfg.eos and count < limit) {
                count += 1;
                s.tokens[count] = next;
                if (self.options.stop_loops) if (loop(s.tokens[1..][0..count])) |shorter| {
                    count = shorter;
                    break;
                };
                if (count == limit) break;
                const logits = s.decoder.forward(self.weights, self.options.parallel, s.tokens[count..][0..1], count);
                next = best(logits);
            }
            s.token_count = count;
        }

        fn best(scores: []const f32) u32 {
            var index: usize = 0;
            var most = scores[0];
            for (scores, 0..) |score, i| if (score > most) {
                most = score;
                index = i;
            };
            return @intCast(index);
        }
    };
}

/// Length to keep when the end of a transcript is the same 1 to 16 tokens at
/// least four times over and 24 tokens long: one copy stays.
fn loop(tokens: []const u32) ?usize {
    for (1..17) |period| {
        const span = @max(24, 4 * period);
        if (tokens.len < span) continue;
        const tail = tokens[tokens.len - span ..];
        for (tail[period..], tail[0 .. span - period]) |a, b| {
            if (a != b) break;
        } else return tokens.len - span + period;
    }
    return null;
}

test "a repeated tail is cut to one copy" {
    const expect = @import("std").testing.expectEqual;
    var tokens: [40]u32 = undefined;
    for (&tokens, 0..) |*t, i| t.* = @intCast(100 + i);
    try expect(null, loop(&tokens));
    for (tokens[10..], 0..) |*t, i| t.* = @intCast(7 + i % 3);
    // Seven copies and more of three tokens after ten others.
    try expect(null, loop(tokens[0..33]));
    try expect(13, loop(tokens[0..34]).?);
    // Said five times is speech, not a loop.
    try expect(null, loop(&(@as([5]u32, @splat(9)))));
}
