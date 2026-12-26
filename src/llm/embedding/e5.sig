//! multilingual-e5-small (MIT, intfloat on Hugging Face): a 12 layer BERT that
//! turns up to 512 tokens of about a hundred languages into 384 numbers whose
//! product says how close two texts are in meaning.
//!
//! As its card asks: a question starts with "query: ", a passage with
//! "passage: ", the vector is the mean over all tokens, at length one.
//!
//! The files stay mapped: word vectors are read in place, the layers are
//! packed into the caller's memory. Any number of threads share a `Model`, each
//! with its own `Work`; or one text is spread over a pool of threads.
const std = @import("std");
const safetensors = @import("safetensors");
const dense = @import("dense");
const Pool = @import("task_pool").Pool;
pub const unigram = @import("unigram.sig");

pub const dimension = 384;
pub const max_tokens = 512;
const heads = 12;
const head = dimension / heads;
const wide = 4 * dimension;
const layers = 12;
const words = 250037;
const epsilon = 1e-12;

pub const Error = unigram.Error || error{ MissingTensor, UnexpectedShape };

pub const Purpose = enum {
    passage,
    query,

    fn prefix(self: Purpose) []const u8 {
        return switch (self) {
            .passage => "passage: ",
            .query => "query: ",
        };
    }
};

const Layer = struct {
    query: dense.Matrix,
    key: dense.Matrix,
    value: dense.Matrix,
    output: dense.Matrix,
    attention_gain: [*]const f32,
    attention_shift: [*]const f32,
    up: dense.Matrix,
    down: dense.Matrix,
    gain: [*]const f32,
    shift: [*]const f32,
};

/// Memory for the packed layers.
pub const layer_bytes = layers * (4 * (dense.Matrix.bytes(dimension, dimension, .f32) + 4 * dimension) +
    dense.Matrix.bytes(wide, dimension, .f32) + dense.Matrix.bytes(dimension, wide, .f32) + 4 * (wide + dimension) + 4 * 4 * dimension) + 8 * dimension;

/// What one text needs, about 10 MB.
pub const Work = struct {
    text: unigram.Workspace,
    tokens: [max_tokens]u32,
    hidden: [max_tokens][dimension]f32 align(64),
    query: [max_tokens][dimension]f32 align(64),
    key: [max_tokens][dimension]f32 align(64),
    value: [max_tokens][dimension]f32 align(64),
    mixed: [max_tokens][dimension]f32 align(64),
    fed: [max_tokens][wide]f32 align(64),
    each_head: [heads]struct {
        keys: [max_tokens * head]f32 align(64),
        values: [max_tokens * head]f32 align(64),
        scores: [dense.scoreFloats(max_tokens)]f32,
    },
    prefixed: [unigram.max_text]u8,
};

pub const Cancel = struct {
    context: ?*anyopaque = null,
    /// Asked between layers.
    requested: ?*const fn (?*anyopaque) bool = null,

    fn stop(self: Cancel) bool {
        return if (self.requested) |ask| ask(self.context) else false;
    }
};

pub const Result = struct {
    tokens: usize,
    /// The end of the text was past the model's 512 tokens and has no part
    /// in the vector.
    truncated: bool,
};

/// About 11 MB with the tokenizer: keep it static.
pub const Model = struct {
    tokenizer: unigram.Tokenizer,
    isa: dense.Isa,
    words: dense.Source,
    positions: dense.Source,
    kind_zero: [dimension]f32,
    first_gain: [*]const f32,
    first_shift: [*]const f32,
    layer: [layers]Layer,

    pub fn init(self: *Model, weights: []const u8, pieces: []const u8, memory: []align(64) u8) (Error || safetensors.Error)!void {
        try self.tokenizer.init(pieces);
        if (self.tokenizer.count + 1 > words) return error.TooManyPieces;
        self.isa = .detect();
        var infos: [256]safetensors.TensorInfo = undefined;
        const index = try safetensors.Index.parse(weights, &infos);
        std.debug.assert(memory.len >= layer_bytes);
        var binder: Binder = .{ .index = &index, .memory = memory };
        self.words = try binder.source("embeddings.word_embeddings.weight", &.{ words, dimension });
        self.positions = try binder.source("embeddings.position_embeddings.weight", &.{ max_tokens, dimension });
        const kinds = try binder.source("embeddings.token_type_embeddings.weight", &.{ 2, dimension });
        kinds.copy(0, &self.kind_zero);
        self.first_gain = try binder.vector("embeddings.LayerNorm.weight", dimension);
        self.first_shift = try binder.vector("embeddings.LayerNorm.bias", dimension);
        for (&self.layer, 0..) |*l, i| {
            binder.layer = i;
            l.* = .{
                .query = try binder.matrix("attention.self.query", dimension, dimension),
                .key = try binder.matrix("attention.self.key", dimension, dimension),
                .value = try binder.matrix("attention.self.value", dimension, dimension),
                .output = try binder.matrix("attention.output.dense", dimension, dimension),
                .attention_gain = try binder.layerVector("attention.output.LayerNorm.weight"),
                .attention_shift = try binder.layerVector("attention.output.LayerNorm.bias"),
                .up = try binder.matrix("intermediate.dense", wide, dimension),
                .down = try binder.matrix("output.dense", dimension, wide),
                .gain = try binder.layerVector("output.LayerNorm.weight"),
                .shift = try binder.layerVector("output.LayerNorm.bias"),
            };
        }
    }

    /// Token numbers of a text as the model wants them, start and end marks
    /// included.
    pub fn tokenize(self: *const Model, w: *Work, text: []const u8) struct { []u32, bool } {
        w.tokens[0] = 0;
        const got = self.tokenizer.encode(&w.text, text, w.tokens[1 .. max_tokens - 1]);
        // The model counts a padding mark the piece file does not have.
        for (w.tokens[1..][0..got.count]) |*t| t.* = if (t.* == self.tokenizer.unknown) 3 else t.* + 1;
        w.tokens[got.count + 1] = 2;
        return .{ w.tokens[0 .. got.count + 2], got.truncated };
    }

    pub fn embed(self: *const Model, w: *Work, purpose: Purpose, text: []const u8, out: *[dimension]f32, pool: ?*Pool, cancel: Cancel) error{ Cancelled, NotFinite }!Result {
        const prefix = purpose.prefix();
        // Text past this is past 512 tokens too, but for freak words, and
        // then the result says that it was cut.
        const kept = @min(text.len, w.prefixed.len - prefix.len);
        @memcpy(w.prefixed[0..prefix.len], prefix);
        @memcpy(w.prefixed[prefix.len..][0..kept], text[0..kept]);
        const tokens, const cut = self.tokenize(w, w.prefixed[0 .. prefix.len + kept]);
        try self.run(w, tokens, out, pool, cancel);
        return .{ .tokens = tokens.len, .truncated = cut or kept < text.len };
    }

    pub fn run(self: *const Model, w: *Work, tokens: []const u32, out: *[dimension]f32, pool: ?*Pool, cancel: Cancel) error{ Cancelled, NotFinite }!void {
        const n = tokens.len;
        for (tokens, w.hidden[0..n], 0..) |token, *row, i| {
            self.words.copy(@as(usize, token) * dimension, row);
            var place: [dimension]f32 = undefined;
            self.positions.copy(i * dimension, &place);
            for (row, place, self.kind_zero) |*x, p, k| x.* += p + k;
            dense.layerNorm(row, self.first_gain, self.first_shift, epsilon);
        }
        for (&self.layer) |*l| {
            if (cancel.stop()) return error.Cancelled;
            var step: Step = .{ .isa = self.isa, .w = w, .n = n, .l = l, .pool = if (n >= least_shared) pool else null };
            step.multiply(&l.query, &w.hidden, &w.query);
            step.multiply(&l.key, &w.hidden, &w.key);
            step.multiply(&l.value, &w.hidden, &w.value);
            step.each(heads, .attend);
            step.multiply(&l.output, &w.mixed, &w.query);
            step.rows(.attended);
            step.multiply(&l.up, &w.hidden, &w.fed);
            step.rows(.bend);
            step.multiply(&l.down, &w.fed, &w.query);
            step.rows(.fed);
        }
        var sums: [dimension]f64 = @splat(0);
        for (w.hidden[0..n]) |*row| for (row, &sums) |x, *s| {
            s.* += x;
        };
        var square: f64 = 0;
        for (sums) |s| square += s * s;
        if (!(square > 0) or !std.math.isFinite(square)) return error.NotFinite;
        for (out, sums) |*x, s| x.* = @floatCast(s / @sqrt(square));
    }
};

/// Texts shorter than this are done before other threads wake.
const least_shared = 48;
const row_group = 32;

/// One layer over one text, here or cut into parts for a pool.
const Step = struct {
    isa: dense.Isa,
    w: *Work,
    n: usize,
    l: *const Layer,
    pool: ?*Pool,
    kind: enum { multiply, attend, attended, bend, fed } = .multiply,
    matrix: *const dense.Matrix = undefined,
    in: [*]const f32 = undefined,
    out: [*]f32 = undefined,

    fn multiply(self: *Step, m: *const dense.Matrix, in: anytype, out: anytype) void {
        self.matrix = m;
        self.in = @ptrCast(in);
        self.out = @ptrCast(out);
        self.each(m.panels(), .multiply);
    }
    fn rows(self: *Step, kind: @FieldType(Step, "kind")) void {
        self.each((self.n + row_group - 1) / row_group, kind);
    }
    fn each(self: *Step, parts: usize, kind: @FieldType(Step, "kind")) void {
        self.kind = kind;
        if (self.pool) |pool| return pool.each(parts, self);
        if (kind == .multiply) return self.matrix.multiply(self.isa, self.in, self.matrix.inputs, self.n, self.out, self.matrix.outputs, 0, parts);
        for (0..parts) |i| self.run(i);
    }
    pub fn run(self: *const Step, part: usize) void {
        const w = self.w;
        const first = part * row_group;
        const end = @min(first + row_group, self.n);
        switch (self.kind) {
            .multiply => self.matrix.multiply(self.isa, self.in, self.matrix.inputs, self.n, self.out, self.matrix.outputs, part, part + 1),
            .attend => {
                const own = &w.each_head[part];
                const at = part * head;
                dense.packKeys(@as([*]f32, @ptrCast(&w.key)) + at, dimension, 0, self.n, head, &own.keys);
                dense.packValues(@as([*]f32, @ptrCast(&w.value)) + at, dimension, 0, self.n, self.n, head, &own.values);
                dense.attend(self.isa, @as([*]f32, @ptrCast(&w.query)) + at, dimension, self.n, &own.keys, &own.values, self.n, self.n, head, 1 / @sqrt(@as(f32, head)), null, &own.scores, @as([*]f32, @ptrCast(&w.mixed)) + at, dimension);
            },
            .attended, .fed => {
                const gain = if (self.kind == .fed) self.l.gain else self.l.attention_gain;
                const shift = if (self.kind == .fed) self.l.shift else self.l.attention_shift;
                for (w.hidden[first..end], w.query[first..end]) |*row, *more| {
                    dense.add(row, more);
                    dense.layerNorm(row, gain, shift, epsilon);
                }
            },
            .bend => for (w.fed[first..end]) |*row| dense.gelu(row),
        }
    }
};

const Binder = struct {
    index: *const safetensors.Index,
    memory: []align(64) u8,
    used: usize = 0,
    layer: usize = 0,

    fn source(self: *Binder, name: []const u8, shape: []const usize) Error!dense.Source {
        const view = self.index.view(name) orelse return error.MissingTensor;
        if (view.info.dtype != .f32) return error.UnexpectedShape;
        var size: usize = 1;
        for (shape, 0..) |d, i| {
            if (view.info.shape[i] != d) return error.UnexpectedShape;
            size *= d;
        }
        if (view.info.size != size) return error.UnexpectedShape;
        return .{ .bytes = view.data[0 .. size * 4], .kind = .f32 };
    }
    fn take(self: *Binder, bytes: usize) []align(64) u8 {
        const at = self.used;
        self.used = std.mem.alignForward(usize, at + bytes, 64);
        return @alignCast(self.memory[at..][0..bytes]);
    }
    fn vector(self: *Binder, name: []const u8, size: usize) Error![*]const f32 {
        const from = try self.source(name, &.{size});
        const to: [*]align(64) f32 = @ptrCast(self.take(size * 4).ptr);
        from.copy(0, to[0..size]);
        return to;
    }
    fn full(self: *Binder, buffer: *[96]u8, name: []const u8, suffix: []const u8) []const u8 {
        return std.fmt.bufPrint(buffer, "encoder.layer.{d}.{s}{s}", .{ self.layer, name, suffix }) catch unreachable;
    }
    fn layerVector(self: *Binder, name: []const u8) Error![*]const f32 {
        var buffer: [96]u8 = undefined;
        return self.vector(self.full(&buffer, name, ""), dimension);
    }
    fn matrix(self: *Binder, name: []const u8, outputs: usize, inputs: usize) Error!dense.Matrix {
        var buffer: [96]u8 = undefined;
        const from = try self.source(self.full(&buffer, name, ".weight"), &.{ outputs, inputs });
        var m = dense.Matrix.pack(self.take(dense.Matrix.bytes(outputs, inputs, .f32)), from, outputs, inputs, .f32);
        m.bias = try self.vector(self.full(&buffer, name, ".bias"), outputs);
        return m;
    }
};
