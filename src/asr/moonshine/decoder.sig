//! Text decoder: self attention over the tokens so far, cross attention over
//! the audio. The adapter (learned positions) and the cross attention keys and
//! values are made once per audio step, so more audio never repeats old work.
const kernels = @import("kernels.sig");
const weights_file = @import("weights.sig");
const Config = @import("config.sig").Config;
const Matrix = kernels.Matrix;
const Parallel = kernels.Parallel;

/// Tokens of one pass (a draft being checked), and audio steps of one append.
pub const batch = 8;

pub fn Decoder(comptime cfg: Config) type {
    const hidden = cfg.hidden;
    const heads = cfg.heads;
    const head = cfg.headSize();
    const turns = cfg.rotary / 2;
    const Weights = weights_file.Weights(cfg);

    return struct {
        const Self = @This();

        /// Tokens and audio steps the caches below hold.
        token_capacity: usize,
        step_capacity: usize,
        steps: usize,
        /// Per layer and head: rows of `head` values, one per token or step.
        self_keys: []f32,
        self_values: []f32,
        cross_keys: []f32,
        cross_values: []f32,
        /// Per head: one row over the tokens or steps, whichever is longer.
        attention: []f32,
        rotation: [turns]f64,

        cos: [batch * turns]f32,
        sin: [batch * turns]f32,
        x: [batch * hidden]f32 align(64),
        a: [batch * hidden]f32 align(64),
        q: [batch * hidden]f32 align(64),
        k: [batch * hidden]f32 align(64),
        v: [batch * hidden]f32 align(64),
        wide: [batch * cfg.feed_forward * 2]f32 align(64),
        gated: [batch * cfg.feed_forward]f32 align(64),
        logits: [batch * cfg.vocabulary]f32 align(64),
        bytes: [batch * cfg.feed_forward]i8 align(64),
        scales: [batch]f32,

        /// f32 values `init` needs for its caches.
        pub fn cacheLength(tokens: usize, steps: usize) usize {
            return 2 * cfg.decoder_layers * hidden * (tokens + steps) + heads * rowLength(tokens, steps);
        }
        fn rowLength(tokens: usize, steps: usize) usize {
            return @max(tokens, steps);
        }

        pub fn init(self: *Self, cache: []f32, tokens: usize, steps: usize) void {
            self.token_capacity = tokens;
            self.step_capacity = steps;
            self.steps = 0;
            var rest = cache;
            inline for (.{ &self.self_keys, &self.self_values }) |part| part.* = cut(&rest, cfg.decoder_layers * hidden * tokens);
            inline for (.{ &self.cross_keys, &self.cross_values }) |part| part.* = cut(&rest, cfg.decoder_layers * hidden * steps);
            self.attention = cut(&rest, heads * rowLength(tokens, steps));
            for (&self.rotation, 0..) |*speed, i|
                speed.* = @exp(-@log(cfg.rope_theta) * @as(f64, @floatFromInt(2 * i)) / cfg.rotary);
        }
        fn cut(rest: *[]f32, n: usize) []f32 {
            const part = rest.*[0..n];
            rest.* = rest.*[n..];
            return part;
        }

        /// Encoder steps that follow the ones already here.
        pub fn append(self: *Self, weights: *const Weights, parallel: Parallel, rows: []const f32) void {
            var at: usize = 0;
            const total = rows.len / hidden;
            while (at < total) {
                const count = @min(batch, total - at);
                for (0..count) |i| {
                    const row = self.x[i * hidden ..][0..hidden];
                    weights.positions.row(self.steps + i, row);
                    kernels.add(row, rows[(at + i) * hidden ..][0..hidden]);
                }
                for (&weights.decoder, 0..) |*layer, l| {
                    const inputs = kernels.Inputs.init(&self.x, count, hidden, &self.bytes, &self.scales, &layer.cross_k);
                    kernels.product(parallel, &layer.cross_k, null, inputs, &self.k);
                    kernels.product(parallel, &layer.cross_v, null, inputs, &self.v);
                    store(self.cross_keys, l, self.step_capacity, self.steps, &self.k, count);
                    store(self.cross_values, l, self.step_capacity, self.steps, &self.v, count);
                }
                self.steps += count;
                at += count;
            }
        }

        /// Splits rows by head into a cache.
        fn store(cache: []f32, layer: usize, capacity: usize, at: usize, rows: []const f32, count: usize) void {
            for (0..count) |i| for (0..heads) |h|
                @memcpy(cache[slot(layer, h, capacity) + (at + i) * head ..][0..head], rows[i * hidden + h * head ..][0..head]);
        }
        fn slot(layer: usize, h: usize, capacity: usize) usize {
            return (layer * heads + h) * capacity * head;
        }

        /// Runs tokens that follow `position` earlier ones; row i of the result
        /// scores the token after tokens[i].
        pub fn forward(self: *Self, weights: *const Weights, parallel: Parallel, tokens: []const u32, position: usize) []const f32 {
            const count = tokens.len;
            for (tokens, 0..) |token, i| {
                weights.embed.row(token, self.x[i * hidden ..][0..hidden]);
                for (self.rotation, 0..) |speed, t| {
                    const angle = speed * @as(f64, @floatFromInt(position + i));
                    self.cos[i * turns + t] = @floatCast(@cos(angle));
                    self.sin[i * turns + t] = @floatCast(@sin(angle));
                }
            }
            for (&weights.decoder, 0..) |*w, l| {
                // Self attention.
                self.norm(w.self_norm, count);
                {
                    const inputs = kernels.Inputs.init(&self.a, count, hidden, &self.bytes, &self.scales, &w.self_q);
                    kernels.product(parallel, &w.self_q, null, inputs, &self.q);
                    kernels.product(parallel, &w.self_k, null, inputs, &self.k);
                    kernels.product(parallel, &w.self_v, null, inputs, &self.v);
                }
                for (0..count) |i| for (0..heads) |h| {
                    self.turn(self.q[i * hidden + h * head ..].ptr, i);
                    self.turn(self.k[i * hidden + h * head ..].ptr, i);
                };
                store(self.self_keys, l, self.token_capacity, position, &self.k, count);
                store(self.self_values, l, self.token_capacity, position, &self.v, count);
                self.attend(parallel, .{ .keys = self.self_keys, .values = self.self_values, .capacity = self.token_capacity, .layer = l, .queries = count, .seen = position + 1, .grows = true });
                self.apply(parallel, &w.self_o, null, &self.a, count, &self.v);
                kernels.add(self.x[0 .. count * hidden], self.v[0 .. count * hidden]);

                // Cross attention.
                self.norm(w.cross_norm, count);
                self.apply(parallel, &w.cross_q, null, &self.a, count, &self.q);
                self.attend(parallel, .{ .keys = self.cross_keys, .values = self.cross_values, .capacity = self.step_capacity, .layer = l, .queries = count, .seen = self.steps, .grows = false });
                self.apply(parallel, &w.cross_o, null, &self.a, count, &self.v);
                kernels.add(self.x[0 .. count * hidden], self.v[0 .. count * hidden]);

                // Gated feed forward: the second half of fc1 is the gate.
                self.norm(w.mlp_norm, count);
                self.apply(parallel, &w.fc1, w.fc1_bias, &self.a, count, &self.wide);
                const half = cfg.feed_forward;
                for (0..count) |i| {
                    const gate = self.wide[(2 * i + 1) * half ..][0..half];
                    kernels.silu(gate);
                    for (self.gated[i * half ..][0..half], self.wide[2 * i * half ..][0..half], gate) |*to, value, g| to.* = value * g;
                }
                self.apply(parallel, &w.fc2, w.fc2_bias, &self.gated, count, &self.v);
                kernels.add(self.x[0 .. count * hidden], self.v[0 .. count * hidden]);
            }
            self.norm(weights.decoder_norm, count);
            self.apply(parallel, &weights.output, null, &self.a, count, &self.logits);
            return self.logits[0 .. count * cfg.vocabulary];
        }

        fn norm(self: *Self, gain: [*]const f32, count: usize) void {
            for (0..count) |i| kernels.layerNorm(self.x[i * hidden ..][0..hidden], gain, 0, self.a[i * hidden ..][0..hidden]);
        }
        fn apply(self: *Self, parallel: Parallel, matrix: *const Matrix, bias: ?[*]const f32, input: []const f32, count: usize, output: []f32) void {
            const inputs = kernels.Inputs.init(input, count, matrix.cols, &self.bytes, &self.scales, matrix);
            kernels.product(parallel, matrix, bias, inputs, output);
        }
        /// Rotary position of neighbouring value pairs.
        fn turn(self: *const Self, values: [*]f32, row: usize) void {
            for (self.cos[row * turns ..][0..turns], self.sin[row * turns ..][0..turns], 0..) |c, s, i| {
                const x = values[2 * i];
                const y = values[2 * i + 1];
                values[2 * i] = x * c - y * s;
                values[2 * i + 1] = y * c + x * s;
            }
        }

        const Look = struct {
            keys: []const f32,
            values: []const f32,
            capacity: usize,
            layer: usize,
            queries: usize,
            /// Rows the first query sees; with `grows` each later one sees one more.
            seen: usize,
            grows: bool,
        };
        /// Attention of the queries in `q`, result in `a`; one task per head.
        fn attend(self: *Self, parallel: Parallel, look: Look) void {
            const Work = struct {
                self: *Self,
                look: Look,
                pub fn run(work: *const @This(), first: usize, end: usize) void {
                    const s = work.self;
                    const l = work.look;
                    const scaling: f32 = 1.0 / @sqrt(@as(f32, head));
                    const width = rowLength(s.token_capacity, s.step_capacity);
                    for (first..end) |h| {
                        const keys = l.keys[slot(l.layer, h, l.capacity)..].ptr;
                        const values = l.values[slot(l.layer, h, l.capacity)..].ptr;
                        for (0..l.queries) |i| {
                            const seen = l.seen + if (l.grows) i else 0;
                            const scores = s.attention[h * width ..][0..seen];
                            const q = s.q[i * hidden + h * head ..].ptr;
                            for (scores, 0..) |*score, j| score.* = kernels.dot(q, keys + j * head, head) * scaling;
                            kernels.softmax(scores);
                            const output = s.a[i * hidden + h * head ..][0..head];
                            @memset(output, 0);
                            for (scores, 0..) |score, j| kernels.axpy(output, score, values + j * head, head);
                        }
                    }
                }
            };
            const work = Work{ .self = self, .look = look };
            parallel.each(heads, look.queries * look.seen * hidden * 2, &work);
        }
    };
}
