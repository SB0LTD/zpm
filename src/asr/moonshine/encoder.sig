//! Streaming front end and encoder. Audio goes in at any length; finished
//! steps (one per 20 ms) come out as soon as the look-ahead layers allow, and
//! equal the ones of the whole recording: nothing is computed twice.
const kernels = @import("kernels.sig");
const weights_file = @import("weights.sig");
const Config = @import("config.sig").Config;
const Matrix = kernels.Matrix;
const Parallel = kernels.Parallel;

/// Steps handled at once: wide enough for the matrix tiles, small enough for L2.
const block = 32;
const block_frames = block * 4;

pub fn Encoder(comptime cfg: Config) type {
    const hidden = cfg.hidden;
    const heads = cfg.heads;
    const head = cfg.headSize();
    const kernel = cfg.kernel;
    const history = kernel - 1;
    const Weights = weights_file.Weights(cfg);
    // The last block also flushes what the look-ahead layers held back.
    const widest = block + cfg.lookahead();

    return struct {
        const Self = @This();

        const Layer = struct {
            const most_past = blk: {
                var most: usize = 0;
                for (cfg.windows) |w| most = @max(most, w.left - 1);
                break :blk most;
            };
            const most_ahead = blk: {
                var most: usize = 0;
                for (cfg.windows) |w| most = @max(most, w.right -| 1);
                break :blk most;
            };
            const capacity = most_past + most_ahead + widest;
            /// Rows held, and how many of them have been attended from.
            have: usize,
            done: usize,
            x: [capacity * hidden]f32,
            q: [capacity * hidden]f32,
            k: [capacity * hidden]f32,
            v: [capacity * hidden]f32,
        };

        /// Samples short of a frame.
        rest: [cfg.frame]f32,
        rest_len: usize,
        /// Frames, and first convolution outputs, waiting for the next stage;
        /// the first `history` rows of each are the past.
        frames: [(history + block_frames) * hidden]f32,
        frame_count: usize,
        /// Whether the next waiting frame starts a stride of two.
        frame_odd: bool,
        halves: [(history + block_frames / 2 + 1) * 2 * hidden]f32,
        half_odd: bool,
        layers: [cfg.encoder_layers]Layer,

        // Scratch.
        raw: [block_frames * cfg.frame]f32 align(64),
        a: [widest * hidden]f32 align(64),
        b: [widest * hidden]f32 align(64),
        wide: [widest * cfg.feed_forward]f32 align(64),
        windows: [block_frames / 2 * kernel * hidden]f32 align(64),
        bytes: [@max(block_frames / 2 * kernel * hidden, widest * cfg.feed_forward)]i8 align(64),
        scales: [@max(block_frames, widest)]f32,

        pub fn reset(self: *Self) void {
            self.rest_len = 0;
            self.frame_count = 0;
            self.frame_odd = false;
            self.half_odd = false;
            @memset(self.frames[0 .. history * hidden], 0);
            @memset(self.halves[0 .. history * 2 * hidden], 0);
            for (&self.layers) |*layer| {
                layer.have = 0;
                layer.done = 0;
            }
        }

        /// Takes samples; `sink.steps(rows)` gets each run of finished steps.
        pub fn feed(self: *Self, weights: *const Weights, parallel: Parallel, samples: []const f32, sink: anytype) void {
            var at: usize = 0;
            while (at < samples.len) {
                // Whole frames of this round, straight into `raw`.
                var count: usize = 0;
                while (self.frame_count + count < block_frames) {
                    const n = @min(cfg.frame - self.rest_len, samples.len - at);
                    @memcpy(self.rest[self.rest_len..][0..n], samples[at..][0..n]);
                    at += n;
                    self.rest_len += n;
                    if (self.rest_len < cfg.frame) break;
                    frameInput(&self.rest, weights.log_k[0], self.raw[count * cfg.frame ..][0..cfg.frame]);
                    self.rest_len = 0;
                    count += 1;
                }
                if (count > 0) {
                    const rows = self.frames[(history + self.frame_count) * hidden ..][0 .. count * hidden];
                    const inputs = kernels.Inputs.init(&self.raw, count, cfg.frame, &self.bytes, &self.scales, &weights.frame);
                    kernels.product(parallel, &weights.frame, null, inputs, rows);
                    kernels.silu(rows);
                    self.frame_count += count;
                }
                if (self.frame_count == block_frames) self.advance(weights, parallel, false, sink);
            }
            self.advance(weights, parallel, false, sink);
        }

        /// Ends the audio: every step still waiting comes out.
        pub fn finish(self: *Self, weights: *const Weights, parallel: Parallel, sink: anytype) void {
            // The reference pads the last frame and masks it to zero.
            if (self.rest_len > 0) {
                self.rest_len = 0;
                @memset(self.frames[(history + self.frame_count) * hidden ..][0..hidden], 0);
                self.frame_count += 1;
            }
            self.advance(weights, parallel, true, sink);
        }

        /// Zero mean, unit power, then a soft log compression.
        fn frameInput(samples: *const [cfg.frame]f32, log_k: f32, output: *[cfg.frame]f32) void {
            var sum: f32 = 0;
            for (samples) |x| sum += x;
            const mean = sum / cfg.frame;
            var power: f32 = 0;
            for (samples) |x| power += (x - mean) * (x - mean);
            const inverse = 1 / @sqrt(power / cfg.frame + 1e-6);
            const gain = @exp(log_k);
            for (samples, output) |x, *to| {
                const z: f64 = @abs((x - mean) * inverse * gain);
                const y: f32 = @floatCast(@log(z + @sqrt(z * z + 1)));
                to.* = if (x < mean) -y else y;
            }
        }

        fn advance(self: *Self, weights: *const Weights, parallel: Parallel, last: bool, sink: anytype) void {
            // First convolution, stride 2: one output per even frame.
            const halves = self.halves[history * 2 * hidden ..];
            const half_count = self.convolve(hidden, &self.frames, self.frame_count, &self.frame_odd, &weights.conv1, weights.conv1_bias, parallel, halves);
            self.frame_count = 0;
            kernels.silu(halves[0 .. half_count * 2 * hidden]);
            var count = self.convolve(2 * hidden, &self.halves, half_count, &self.half_odd, &weights.conv2, weights.conv2_bias, parallel, &self.a);
            for (&self.layers, &weights.encoder, cfg.windows) |*layer, *w, window|
                count = self.attend(layer, w, window, parallel, count, last);
            if (count == 0) return;
            for (0..count) |i|
                kernels.layerNorm(self.a[i * hidden ..][0..hidden], weights.encoder_norm, 1, self.b[i * hidden ..][0..hidden]);
            sink.steps(self.b[0 .. count * hidden]);
        }

        /// Causal convolution over `count` new rows that follow the history.
        fn convolve(self: *Self, comptime width: usize, rows: []f32, count: usize, odd: *bool, matrix: *const Matrix, bias: [*]const f32, parallel: Parallel, output: []f32) usize {
            var at: usize = @intFromBool(odd.*);
            var made: usize = 0;
            while (at < count) : (at += 2) {
                const window = self.windows[made * kernel * width ..][0 .. kernel * width];
                // The file orders a filter by channel, then time.
                for (0..kernel) |t| for (rows[(at + t) * width ..][0..width], 0..) |x, channel| {
                    window[channel * kernel + t] = x;
                };
                made += 1;
            }
            if (count % 2 == 1) odd.* = !odd.*;
            if (made > 0) {
                const inputs = kernels.Inputs.init(&self.windows, made, kernel * width, &self.bytes, &self.scales, matrix);
                kernels.product(parallel, matrix, bias, inputs, output);
            }
            slide(rows, width, count, history);
            return made;
        }

        /// One layer: `count` new rows in `a`, finished rows back in `a`.
        fn attend(self: *Self, layer: *Layer, w: *const Weights.EncoderLayer, window: @import("config.sig").Window, parallel: Parallel, count: usize, last: bool) usize {
            const past = window.left - 1;
            const ahead = window.right -| 1;
            if (count > 0) {
                const at = layer.have * hidden;
                @memcpy(layer.x[at..][0 .. count * hidden], self.a[0 .. count * hidden]);
                for (0..count) |i|
                    kernels.layerNorm(self.a[i * hidden ..][0..hidden], w.attention_norm, 1, self.b[i * hidden ..][0..hidden]);
                const inputs = kernels.Inputs.init(&self.b, count, hidden, &self.bytes, &self.scales, &w.q);
                kernels.product(parallel, &w.q, null, inputs, layer.q[at..]);
                kernels.product(parallel, &w.k, null, inputs, layer.k[at..]);
                kernels.product(parallel, &w.v, null, inputs, layer.v[at..]);
                layer.have += count;
            }
            const end = if (last) layer.have else @max(layer.done, layer.have -| ahead);
            const ready = end - layer.done;
            if (ready == 0) return 0;

            const work = Attention{ .layer = layer, .first = layer.done, .past = past, .ahead = ahead, .output = &self.b };
            parallel.each(ready, ready * (past + ahead + 1) * hidden * 2, &work);
            self.apply(parallel, &w.o, null, &self.b, ready, &self.a);
            kernels.add(self.a[0 .. ready * hidden], layer.x[layer.done * hidden ..][0 .. ready * hidden]);

            for (0..ready) |i|
                kernels.layerNorm(self.a[i * hidden ..][0..hidden], w.mlp_norm, 1, self.b[i * hidden ..][0..hidden]);
            self.apply(parallel, &w.fc1, w.fc1_bias, &self.b, ready, &self.wide);
            kernels.gelu(self.wide[0 .. ready * cfg.feed_forward]);
            self.apply(parallel, &w.fc2, w.fc2_bias, &self.wide, ready, &self.b);
            kernels.add(self.a[0 .. ready * hidden], self.b[0 .. ready * hidden]);

            // Keep the past the next row will look back at.
            const drop = end -| past;
            const keep = layer.have - drop;
            inline for (.{ &layer.x, &layer.q, &layer.k, &layer.v }) |rows| slide(rows, hidden, drop, keep);
            layer.have = keep;
            layer.done = end - drop;
            return ready;
        }

        fn apply(self: *Self, parallel: Parallel, matrix: *const Matrix, bias: ?[*]const f32, input: []const f32, count: usize, output: []f32) void {
            const inputs = kernels.Inputs.init(input, count, matrix.cols, &self.bytes, &self.scales, matrix);
            kernels.product(parallel, matrix, bias, inputs, output);
        }

        const Attention = struct {
            layer: *const Layer,
            first: usize,
            past: usize,
            ahead: usize,
            output: [*]f32,
            pub fn run(self: *const @This(), from: usize, to: usize) void {
                const layer = self.layer;
                for (from..to) |i| {
                    const at = self.first + i;
                    const low = at -| self.past;
                    const high = @min(layer.have, at + self.ahead + 1);
                    const output = self.output[i * hidden ..][0..hidden];
                    @memset(output, 0);
                    for (0..heads) |h| {
                        var scores: [Layer.most_past + Layer.most_ahead + 1]f32 = undefined;
                        const q = layer.q[at * hidden + h * head ..].ptr;
                        for (scores[0 .. high - low], low..) |*score, j|
                            score.* = kernels.dot(q, layer.k[j * hidden + h * head ..].ptr, head) * scaling;
                        kernels.softmax(scores[0 .. high - low]);
                        for (scores[0 .. high - low], low..) |score, j|
                            kernels.axpy(output[h * head ..].ptr, score, layer.v[j * hidden + h * head ..].ptr, head);
                    }
                }
            }
        };
        const scaling: f32 = 1.0 / @sqrt(@as(f32, head));
    };
}

/// Moves `keep` rows down by `drop` rows.
fn slide(rows: []f32, width: usize, drop: usize, keep: usize) void {
    if (drop == 0) return;
    @memmove(rows[0 .. keep * width], rows[drop * width ..][0 .. keep * width]);
}
