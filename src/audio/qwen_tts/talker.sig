//! Qwen3-TTS's talker and code predictor on the CPU: text in, 16 codes for
//! every 80 ms out. The network and its sampling are those of src/tts; what
//! differs from src/tts/synth.sig is that keys and values stay f32 with the
//! heads shared among threads, that the recording may be longer, and that it
//! can begin with an example: a text and its codes, which set the voice.
const std = @import("std");
const plan_module = @import("tts_talker_plan");
const backend = @import("tts_talker_backend");
const sampler = @import("tts_sampler");
/// `rows.sig` by the wiring: products on all threads.
const rows = @import("tts_gpu");
const kernels = @import("dense");
const Pool = @import("task_pool").Pool;
const F8 = kernels.F8;

const HIDDEN = plan_module.HIDDEN;
const HEADS = plan_module.HEADS;
const KV_HEADS = plan_module.KV_HEADS;
const HEAD = plan_module.HEAD_DIM;
pub const GROUPS = plan_module.CODE_GROUPS;
/// Positions of one recording: what goes before, the example and the speech.
pub const context = 384;
pub const max_tokens = 256;
const prefix = 8;
const tensors = 402;
const Index = backend.Index(tensors);

pub const Codes = [GROUPS]u16;
/// `text` as tokens, spoken by `codes`.
pub const Example = struct { tokens: []const u32, codes: []const Codes };
pub const Error = error{ TooLong, Failed };

/// One of the two networks with its memory.
const Net = struct {
    decoder: *const plan_module.Decoder,
    capacity: usize,
    /// [layer][key, value][head][position][HEAD]
    kept: []f32,

    fn floats(layers: usize, capacity: usize) usize {
        return layers * 2 * KV_HEADS * capacity * HEAD;
    }
    fn row(self: *const Net, layer: usize, value: usize, head: usize) []f32 {
        return self.kept[((layer * 2 + value) * KV_HEADS + head) * self.capacity * HEAD ..][0 .. self.capacity * HEAD];
    }
};

/// Keep it static.
pub const Talker = struct {
    source: backend.Source,
    index: *const Index,
    plan: *const plan_module.Plan,
    pool: *Pool,
    scratch: backend.Scratch,
    talker: Net,
    predictor: Net,
    turns: []f32,

    hidden: [HIDDEN]f32,
    normed: [HIDDEN]f32,
    query: [plan_module.QUERY]f32,
    key: [plan_module.KEY_VALUE]f32,
    value: [plan_module.KEY_VALUE]f32,
    gate: [plan_module.FEED_FORWARD]f32,
    up: [plan_module.FEED_FORWARD]f32,
    logits: [plan_module.CODEC_VOCABULARY]f32,
    norms: [plan_module.HIDDEN]f32,

    pad: [HIDDEN]f32,
    text: [max_tokens + 1][HIDDEN]f32,
    texts: usize,
    /// Text already read.
    read: usize,
    position: usize,
    input: [HIDDEN]f32,
    history: [context]u16,
    frames: usize,
    random: sampler.Sampler,
    /// How freely it chooses; `init` sets the model's own.
    temperature: f32,
    /// Of how many of the likeliest it chooses, and what part of the
    /// likeliness these have together at most.
    top_k: u8,
    top_p: f32,
    /// What was said before is less likely by this factor.
    repetition: f32,

    pub const usual_temperature = 0.9;

    pub fn floatsNeeded() usize {
        return Net.floats(plan_module.TALKER_LAYERS, context) + Net.floats(plan_module.PREDICTOR_LAYERS, GROUPS) + context * HEAD;
    }

    pub fn init(self: *Talker, source: backend.Source, index: *const Index, plan: *const plan_module.Plan, memory: []f32, pool: *Pool) Error!void {
        self.source = source;
        self.index = index;
        self.plan = plan;
        self.pool = pool;
        self.scratch = .{};
        self.temperature = usual_temperature;
        self.top_k = 50;
        self.top_p = 1;
        self.repetition = 1.05;
        const first = Net.floats(plan_module.TALKER_LAYERS, context);
        const second = Net.floats(plan_module.PREDICTOR_LAYERS, GROUPS);
        self.talker = .{ .decoder = &plan.talker, .capacity = context, .kept = memory[0..first] };
        self.predictor = .{ .decoder = &plan.predictor, .capacity = GROUPS, .kept = memory[first..][0..second] };
        self.turns = memory[first + second ..][0 .. context * HEAD];
        for (0..context) |p| for (0..HEAD / 2) |i| {
            const angle = @as(f64, @floatFromInt(p)) / std.math.pow(f64, plan_module.ROPE_THETA, @as(f64, @floatFromInt(2 * i)) / HEAD);
            self.turns[p * HEAD + i] = @floatCast(@cos(angle));
            self.turns[p * HEAD + HEAD / 2 + i] = @floatCast(@sin(angle));
        };
        try self.project(plan_module.TEXT_TTS_PAD, &self.pad);
    }

    /// `role` opens the prompt ("<|im_start|>assistant\n"), `text` is what
    /// to say.
    pub fn begin(self: *Talker, role: *const [3]u32, text: []const u32, language: u16, example: ?Example, seed: u64) Error!void {
        const before: []const u32 = if (example) |e| e.tokens else &.{};
        const given: []const Codes = if (example) |e| e.codes else &.{};
        if (text.len == 0 or before.len + text.len > max_tokens or prefix + 1 + given.len >= context) return error.TooLong;
        for (before, 0..) |t, i| try self.project(t, &self.text[i]);
        for (text, before.len..) |t, i| try self.project(t, &self.text[i]);
        self.texts = before.len + text.len + 1;
        try self.project(plan_module.TEXT_TTS_EOS, &self.text[self.texts - 1]);
        self.random = .init(seed);
        self.frames = 0;
        self.position = 0;
        self.read = 0;

        for (role) |t| {
            try self.project(t, &self.input);
            try self.pass(null);
        }
        for ([_]u16{ plan_module.CODEC_THINK, plan_module.CODEC_THINK_BOS, language, plan_module.CODEC_THINK_EOS }) |c| {
            self.input = self.pad;
            try self.code(self.plan.codec_embedding, c);
            try self.pass(null);
        }
        try self.project(plan_module.TEXT_TTS_BOS, &self.input);
        try self.code(self.plan.codec_embedding, plan_module.CODEC_PAD);
        try self.pass(null);
        // From here each position reads a token of text and hears a frame.
        self.input = @splat(0);
        try self.code(self.plan.codec_embedding, plan_module.CODEC_BOS);
        self.hear();
        for (given) |*codes| {
            try self.pass(null);
            try self.frame(codes);
        }
    }

    /// Room for more frames.
    pub fn left(self: *const Talker) usize {
        return context - self.position;
    }

    /// The next 80 ms; null at the end. Not to be called without room left.
    pub fn next(self: *Talker, out: *Codes) Error!bool {
        try self.pass(self.plan.codec_head);
        if (self.frames < 2) self.logits[plan_module.CODEC_EOS] = -1e30;
        out[0] = self.random.sample(&self.logits, self.history[0..self.frames], .{ .suppress_reserved = true, .temperature = self.temperature, .top_k = self.top_k, .top_p = self.top_p, .repetition_penalty = self.repetition }) catch return error.Failed;
        if (out[0] == plan_module.CODEC_EOS) return false;
        self.history[self.frames] = out[0];
        self.frames += 1;
        // The predictor writes the other codes, each from those before it.
        self.input = self.normed;
        try self.forward(&self.predictor, 0, null);
        for (1..GROUPS) |g| {
            self.input = @splat(0);
            try self.code(if (g == 1) self.plan.codec_embedding else self.plan.predictor_embeddings[g - 2], out[g - 1]);
            try self.forward(&self.predictor, g, self.plan.predictor_heads[g - 1]);
            out[g] = self.random.sample(self.logits[0..plan_module.ACOUSTIC_VOCABULARY], &.{}, .{ .repetition_penalty = 1, .temperature = self.temperature, .top_k = self.top_k, .top_p = self.top_p }) catch return error.Failed;
        }
        try self.frame(out);
        return true;
    }

    fn pass(self: *Talker, head: ?plan_module.TensorRef) Error!void {
        try self.forward(&self.talker, self.position, head);
        self.position += 1;
    }
    /// The input after a frame: its codes and the next token of text.
    fn frame(self: *Talker, codes: *const Codes) Error!void {
        self.input = @splat(0);
        for (codes, 0..) |c, g| try self.code(if (g == 0) self.plan.codec_embedding else self.plan.predictor_embeddings[g - 1], c);
        self.hear();
    }
    fn hear(self: *Talker) void {
        kernels.add(&self.input, if (self.read < self.texts) &self.text[self.read] else &self.pad);
        self.read += 1;
    }
    fn code(self: *Talker, table: plan_module.TensorRef, c: u16) Error!void {
        backend.readEmbedding(self.source, self.tensor(table), c, &self.normed, &self.scratch) catch return error.Failed;
        kernels.add(&self.input, &self.normed);
    }
    fn project(self: *Talker, token: u32, out: *[HIDDEN]f32) Error!void {
        const wide = plan_module.TEXT_HIDDEN;
        if (token >= plan_module.TEXT_VOCABULARY) return error.Failed;
        var a: [wide]f32 = undefined;
        var b: [wide]f32 = undefined;
        var bias: [wide]f32 = undefined;
        backend.readEmbedding(self.source, self.tensor(self.plan.text_embedding), token, &a, &self.scratch) catch return error.Failed;
        backend.readVector(self.source, self.tensor(self.plan.text_projection_1_bias), &bias, &self.scratch) catch return error.Failed;
        try self.product(&.{self.plan.text_projection_1}, &a, &.{&b});
        for (&b, bias) |*x, y| {
            const z = x.* + y;
            x.* = z / (1 + @exp(-z));
        }
        backend.readVector(self.source, self.tensor(self.plan.text_projection_2_bias), bias[0..HIDDEN], &self.scratch) catch return error.Failed;
        try self.product(&.{self.plan.text_projection_2}, &b, &.{out});
        kernels.add(out, bias[0..HIDDEN]);
    }

    /// `input` through the layers; the result, normed, in `normed`, and the
    /// scores of `head` in `logits`.
    fn forward(self: *Talker, net: *const Net, position: usize, head: ?plan_module.TensorRef) Error!void {
        self.hidden = self.input;
        for (net.decoder.layers[0..net.decoder.layer_count], 0..) |*l, i| {
            self.normed = self.hidden;
            try self.norm(l.attention_norm, &self.normed);
            try self.product(&.{ l.query, l.key, l.value }, &self.normed, &.{ &self.query, &self.key, &self.value });
            try self.norm(l.query_norm, &self.query);
            try self.norm(l.key_norm, &self.key);
            for (0..HEADS) |h| self.turn(self.query[h * HEAD ..][0..HEAD], position);
            for (0..KV_HEADS) |h| {
                self.turn(self.key[h * HEAD ..][0..HEAD], position);
                @memcpy(net.row(i, 0, h)[position * HEAD ..][0..HEAD], self.key[h * HEAD ..][0..HEAD]);
                @memcpy(net.row(i, 1, h)[position * HEAD ..][0..HEAD], self.value[h * HEAD ..][0..HEAD]);
            }
            const look: Look = .{ .net = net, .layer = i, .count = position + 1, .query = &self.query };
            // A few positions are not worth waking anybody.
            if (position < 24) {
                for (0..Look.parts) |p| look.run(p);
            } else self.pool.each(Look.parts, &look);
            try self.product(&.{l.attention_output}, &self.query, &.{&self.normed});
            kernels.add(&self.hidden, &self.normed);

            self.normed = self.hidden;
            try self.norm(l.ffn_norm, &self.normed);
            try self.product(&.{ l.ffn_gate, l.ffn_up }, &self.normed, &.{ &self.gate, &self.up });
            var n: usize = 0;
            while (n < self.gate.len) : (n += 8) {
                const g: F8 = self.gate[n..][0..8].*;
                const u: F8 = self.up[n..][0..8].*;
                const one: F8 = @splat(1);
                self.gate[n..][0..8].* = g * u / (one + kernels.exp(-g));
            }
            try self.product(&.{l.ffn_down}, &self.gate, &.{&self.normed});
            kernels.add(&self.hidden, &self.normed);
        }
        self.normed = self.hidden;
        try self.norm(net.decoder.output_norm, &self.normed);
        if (head) |h| {
            const t = self.tensor(h);
            const n = backend.matrixRows(t) orelse return error.Failed;
            if (n > self.logits.len) return error.Failed;
            try self.product(&.{h}, &self.normed, &.{self.logits[0..n]});
        }
    }

    fn tensor(self: *const Talker, ref: plan_module.TensorRef) *const backend.TensorInfo {
        return &self.index.tensors[ref.index];
    }
    fn product(self: *Talker, refs: []const plan_module.TensorRef, in: []const f32, outs: []const []f32) Error!void {
        var infos: [4]*const backend.TensorInfo = undefined;
        for (refs, infos[0..refs.len]) |r, *t| t.* = self.tensor(r);
        if (!rows.matvecBatch(infos[0..refs.len], in, outs)) return error.Failed;
    }
    /// Root mean square norm of each stretch as long as the weights.
    fn norm(self: *Talker, ref: plan_module.TensorRef, x: []f32) Error!void {
        const t = self.tensor(ref);
        const n: usize = @intCast(t.element_count);
        if (n > self.norms.len or x.len % n != 0) return error.Failed;
        backend.readVector(self.source, t, self.norms[0..n], &self.scratch) catch return error.Failed;
        var at: usize = 0;
        while (at < x.len) : (at += n) {
            const some = x[at..][0..n];
            const inverse = 1 / @sqrt(dot(some, some) / @as(f32, @floatFromInt(n)) + plan_module.RMS_EPSILON);
            for (some, self.norms[0..n]) |*y, w| y.* *= inverse * w;
        }
    }
    fn turn(self: *const Talker, x: *[HEAD]f32, position: usize) void {
        const half = HEAD / 2;
        const c = self.turns[position * HEAD ..][0..half];
        const s = self.turns[position * HEAD + half ..][0..half];
        for (x[0..half], x[half..], c, s) |*a, *b, cosine, sine| {
            const a0 = a.*;
            a.* = a0 * cosine - b.* * sine;
            b.* = b.* * cosine + a0 * sine;
        }
    }
};

/// Attention in place: each query becomes its answer.
const Look = struct {
    net: *const Net,
    layer: usize,
    count: usize,
    query: *[plan_module.QUERY]f32,

    const parts = KV_HEADS;
    const each = HEADS / KV_HEADS;

    pub fn run(self: *const Look, h: usize) void {
        const keys = self.net.row(self.layer, 0, h);
        const values = self.net.row(self.layer, 1, h);
        for (0..each) |k| {
            const q = self.query[(h * each + k) * HEAD ..][0..HEAD];
            var scores: [context]f32 align(64) = undefined;
            for (scores[0..self.count], 0..) |*s, p| s.* = dot(q, keys[p * HEAD ..][0..HEAD]) * (1.0 / @sqrt(@as(f32, HEAD)));
            kernels.softmax(&scores, self.count);
            @memset(q, 0);
            for (scores[0..self.count], 0..) |s, p| {
                const v = values[p * HEAD ..][0..HEAD];
                var i: usize = 0;
                while (i < HEAD) : (i += 8) q[i..][0..8].* = @as(F8, q[i..][0..8].*) + @as(F8, v[i..][0..8].*) * @as(F8, @splat(s));
            }
        }
    }
};

fn dot(a: []const f32, b: []const f32) f32 {
    var x: F8 = @splat(0);
    var y: F8 = @splat(0);
    var i: usize = 0;
    while (i < a.len) : (i += 16) {
        x += @as(F8, a[i..][0..8].*) * @as(F8, b[i..][0..8].*);
        y += @as(F8, a[i + 8 ..][0..8].*) * @as(F8, b[i + 8 ..][0..8].*);
    }
    return @reduce(.Add, x + y);
}
