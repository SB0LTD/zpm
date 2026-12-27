//! The Whisper network (OpenAI, MIT) on the CPU: half a minute of sound in,
//! the odds of the next token out. Every size from tiny to large-v3-turbo
//! runs; the weights are kept as f16.
//!
//! The caller lends one block of memory (`bytesNeeded`) and the threads.
const std = @import("std");
const dense = @import("dense");
const Pool = @import("task_pool").Pool;
const mel = @import("mel.sig");
const files = @import("file.sig");

pub const File = files.File;
pub const Shape = files.Shape;
pub const Error = files.Error;
const Matrix = dense.Matrix;

pub const RATE = 16_000;
/// One window: 30 seconds.
pub const WINDOW_SAMPLES = 30 * RATE;
const FRAMES = WINDOW_SAMPLES / mel.HOP;
const POSITIONS = FRAMES / 2;
const HEAD = 64;
const epsilon = 1e-5;
/// Tokens one `next` takes at most.
pub const max_step = 256;
const max_layers = 32;

pub const Cancel = struct {
    context: ?*anyopaque = null,
    /// Asked between layers, on the thread that called.
    requested: ?*const fn (?*anyopaque) bool = null,

    pub fn check(self: Cancel) error{Cancelled}!void {
        if (self.requested) |ask| if (ask(self.context)) return error.Cancelled;
    }
};

const Norm = struct { gain: [*]const f32, shift: [*]const f32 };
const Attention = struct { norm: Norm, query: Matrix, key: Matrix, value: Matrix, output: Matrix };
const Layer = struct { self: Attention, cross: Attention, norm: Norm, up: Matrix, down: Matrix };

/// Counts in a first pass with no memory, gives out in the second.
const Arena = struct {
    memory: ?[]align(64) u8,
    used: usize = 0,

    fn take(self: *Arena, bytes: usize) []align(64) u8 {
        const at = self.used;
        self.used = std.mem.alignForward(usize, at + bytes, 64);
        const all = self.memory orelse return @as([*]align(64) u8, @ptrFromInt(64))[0..bytes];
        return @alignCast(all[at..][0..bytes]);
    }
    fn floats(self: *Arena, n: usize) []align(64) f32 {
        const raw = self.take(n * 4);
        return @as([*]align(64) f32, @ptrCast(raw.ptr))[0..n];
    }
};

/// Keep it static.
pub const Model = struct {
    shape: Shape,
    isa: dense.Isa,
    pool: *Pool,
    filters: []const f32,
    conv1: Matrix,
    conv2: Matrix,
    audio_places: []const f32,
    audio_layers: [max_layers]Layer,
    audio_norm: Norm,
    words: Matrix,
    word_source: dense.Source,
    text_places: []const f32,
    text_layers: [max_layers]Layer,
    text_norm: Norm,

    // Work. A sound's rows are [time][channel]; the first two have a row of
    // silence on both sides for the convolutions.
    bands: []align(64) f32,
    folded: []align(64) f32,
    hidden: []align(64) f32,
    query: []align(64) f32,
    key: []align(64) f32,
    value: []align(64) f32,
    mixed: []align(64) f32,
    fed: []align(64) f32,
    scores: []align(64) f32,
    head_keys: []align(64) f32,
    head_values: []align(64) f32,
    /// By layer, then head.
    cross_keys: []align(64) f32,
    cross_values: []align(64) f32,
    self_keys: []align(64) f32,
    self_values: []align(64) f32,
    logits: []align(64) f32,
    /// Tokens the decoder has read.
    position: usize,

    pub fn bytesNeeded(self: *Model, file: *const File) Error!usize {
        var arena: Arena = .{ .memory = null };
        try self.lay(file, &arena, null);
        return arena.used;
    }

    /// `file` stays mapped. Packs on the pool's threads, a second or so.
    pub fn init(self: *Model, file: *const File, memory: []align(64) u8, pool: *Pool, told: ?Told) Error!void {
        var arena: Arena = .{ .memory = memory };
        self.isa = .detect();
        self.pool = pool;
        try self.lay(file, &arena, told);
        std.debug.assert(arena.used <= memory.len);
        self.position = 0;
    }

    /// Told how much is loaded, 0 to 1.
    pub const Told = struct { context: *anyopaque, say: *const fn (*anyopaque, f32) void };

    fn lay(self: *Model, file: *const File, arena: *Arena, told: ?Told) Error!void {
        const s = file.shape;
        const d = s.state;
        self.shape = s;
        self.filters = file.filters[0 .. s.mels * mel.BINS];
        // Room to turn convolution weights, used again as work.
        self.fed = arena.floats(@max(POSITIONS * 4 * d, 3 * d * d));
        var b: Binder = .{ .file = file, .arena = arena, .turn = self.fed, .pool = if (arena.memory != null) self.pool else null };
        self.conv1 = try b.convolution("encoder.conv1", d, s.mels);
        self.conv2 = try b.convolution("encoder.conv2", d, d);
        self.audio_places = try b.floats("encoder.positional_embedding", POSITIONS * d);
        const all: f32 = @floatFromInt(s.audio_layers + 2 * s.text_layers);
        for (self.audio_layers[0..s.audio_layers], 0..) |*l, i| {
            try b.layer("encoder", i, d, false, l);
            if (told) |t| t.say(t.context, @as(f32, @floatFromInt(i + 1)) / all);
        }
        self.audio_norm = try b.norm("encoder.ln_post", d);
        self.word_source = try file.find("decoder.token_embedding.weight", s.vocabulary * d);
        self.words = b.pack(self.word_source, s.vocabulary, d);
        self.text_places = try b.floats("decoder.positional_embedding", s.text_context * d);
        for (self.text_layers[0..s.text_layers], 0..) |*l, i| {
            try b.layer("decoder", i, d, true, l);
            if (told) |t| t.say(t.context, @as(f32, @floatFromInt(s.audio_layers + 2 * (i + 1))) / all);
        }
        self.text_norm = try b.norm("decoder.ln", d);

        const keys = Matrix.stride(POSITIONS) * d;
        self.bands = arena.floats((FRAMES + 2) * s.mels);
        self.folded = arena.floats((FRAMES + 2) * d);
        self.hidden = arena.floats(POSITIONS * d);
        self.query = arena.floats(POSITIONS * d);
        self.key = arena.floats(POSITIONS * d);
        self.value = arena.floats(POSITIONS * d);
        self.mixed = arena.floats(POSITIONS * d);
        self.scores = arena.floats(s.heads * dense.scoreFloats(POSITIONS));
        self.head_keys = arena.floats(keys);
        self.head_values = arena.floats(POSITIONS * d);
        self.cross_keys = arena.floats(s.text_layers * keys);
        self.cross_values = arena.floats(s.text_layers * POSITIONS * d);
        self.self_keys = arena.floats(s.text_layers * Matrix.stride(s.text_context) * d);
        self.self_values = arena.floats(s.text_layers * s.text_context * d);
        self.logits = arena.floats(Matrix.stride(s.vocabulary));
    }

    // ── Hearing ──

    /// Reads one window. `samples` begin 200 before it and end 200 after
    /// it: WINDOW_SAMPLES + 400, silence where there is no sound.
    pub fn hear(self: *Model, samples: []const f32, cancel: Cancel) error{Cancelled}!void {
        mel.normalize(self.listen(samples), null);
        try self.understand(cancel);
        const d = self.shape.state;
        const x = self.hidden[0 .. POSITIONS * d];
        // What the decoder asks about stays the same for the whole window.
        for (self.text_layers[0..self.shape.text_layers], 0..) |*l, i| {
            try cancel.check();
            self.multiply(&l.cross.key, x.ptr, d, POSITIONS, self.key.ptr);
            self.multiply(&l.cross.value, x.ptr, d, POSITIONS, self.value.ptr);
            self.pool.each(self.shape.heads, &Store{ .model = self, .layer = i });
        }
        self.position = 0;
    }
    /// The energies of a window, a row for each place, not yet normalized.
    pub fn listen(self: *Model, samples: []const f32) []f32 {
        std.debug.assert(samples.len == WINDOW_SAMPLES + mel.WINDOW);
        const s = self.shape;
        @memset(self.bands[0..s.mels], 0);
        @memset(self.bands[(FRAMES + 1) * s.mels ..], 0);
        const bands = self.bands[s.mels..][0 .. FRAMES * s.mels];
        self.pool.each(FRAMES / 50, &Listen{ .samples = samples, .filters = self.filters, .mels = s.mels, .out = bands });
        return bands;
    }
    /// From the normalized energies to `hidden`.
    pub fn understand(self: *Model, cancel: Cancel) error{Cancelled}!void {
        const s = self.shape;
        const d = s.state;
        @memset(self.folded[0..d], 0);
        @memset(self.folded[(FRAMES + 1) * d ..], 0);
        const folded = self.folded[d..][0 .. FRAMES * d];
        self.multiply(&self.conv1, self.bands.ptr, s.mels, FRAMES, folded.ptr);
        self.rows(.gelu, folded, d, undefined);
        const x = self.hidden[0 .. POSITIONS * d];
        // Every second place: the row before it, itself, the row after.
        self.multiply(&self.conv2, self.folded.ptr, 2 * d, POSITIONS, x.ptr);
        self.rows(.gelu, x, d, undefined);
        dense.add(x, self.audio_places);

        for (self.audio_layers[0..s.audio_layers]) |*l| {
            try cancel.check();
            self.project(&l.self, x);
            self.multiply(&l.self.key, self.mixed.ptr, d, POSITIONS, self.key.ptr);
            self.multiply(&l.self.value, self.mixed.ptr, d, POSITIONS, self.value.ptr);
            self.pool.each(s.heads, &Heads{
                .model = self,
                .rows = POSITIONS,
                .keep = .{ .from = 0, .rows = POSITIONS },
                .keys = self.head_keys,
                .values = self.head_values,
                .count = POSITIONS,
                .capacity = POSITIONS,
                .causal_from = null,
            });
            self.finish(&l.self, x);
            self.feed(l, x);
        }
        self.rows(.norm, x, d, self.audio_norm);
    }

    // ── Writing ──

    /// Forget what was written from `position` on.
    pub fn rewind(self: *Model, position: usize) void {
        std.debug.assert(position <= self.position);
        self.position = position;
    }

    /// Reads tokens and gives the scores of what may come after the last.
    pub fn next(self: *Model, tokens: []const u32, cancel: Cancel) error{Cancelled}![]f32 {
        const s = self.shape;
        const d = s.state;
        const n = tokens.len;
        std.debug.assert(n > 0 and n <= max_step and self.position + n <= s.text_context);
        const x = self.hidden[0 .. n * d];
        for (tokens, 0..) |t, i| {
            self.word_source.copy(@as(usize, t) * d, x[i * d ..][0..d]);
            dense.add(x[i * d ..][0..d], self.text_places[(self.position + i) * d ..][0..d]);
        }
        const self_keys = Matrix.stride(s.text_context) * d;
        const cross_keys = Matrix.stride(POSITIONS) * d;
        for (self.text_layers[0..s.text_layers], 0..) |*l, i| {
            try cancel.check();
            self.project(&l.self, x);
            self.multiply(&l.self.key, self.mixed.ptr, d, n, self.key.ptr);
            self.multiply(&l.self.value, self.mixed.ptr, d, n, self.value.ptr);
            self.pool.each(s.heads, &Heads{
                .model = self,
                .rows = n,
                .keep = .{ .from = self.position, .rows = n },
                .keys = self.self_keys[i * self_keys ..][0..self_keys],
                .values = self.self_values[i * s.text_context * d ..][0 .. s.text_context * d],
                .count = self.position + n,
                .capacity = s.text_context,
                .causal_from = self.position,
            });
            self.finish(&l.self, x);
            self.project(&l.cross, x);
            self.pool.each(s.heads, &Heads{
                .model = self,
                .rows = n,
                .keep = null,
                .keys = self.cross_keys[i * cross_keys ..][0..cross_keys],
                .values = self.cross_values[i * POSITIONS * d ..][0 .. POSITIONS * d],
                .count = POSITIONS,
                .capacity = POSITIONS,
                .causal_from = null,
            });
            self.finish(&l.cross, x);
            self.feed(l, x);
        }
        self.position += n;
        const last = x[(n - 1) * d ..];
        dense.layerNorm(last, self.text_norm.gain, self.text_norm.shift, epsilon);
        self.multiply(&self.words, last.ptr, d, 1, self.logits.ptr);
        return self.logits[0..s.vocabulary];
    }

    // ── Parts of a layer ──

    /// The input, normed, in `mixed`; what it asks in `query`.
    fn project(self: *Model, a: *const Attention, x: []f32) void {
        const d = self.shape.state;
        const normed = self.mixed[0..x.len];
        @memcpy(normed, x);
        self.rows(.norm, normed, d, a.norm);
        self.multiply(&a.query, normed.ptr, d, x.len / d, self.query.ptr);
    }
    /// The heads' answers from `mixed` onto the input.
    fn finish(self: *Model, a: *const Attention, x: []f32) void {
        const d = self.shape.state;
        self.multiply(&a.output, self.mixed.ptr, d, x.len / d, self.query.ptr);
        dense.add(x, self.query[0..x.len]);
    }
    fn feed(self: *Model, l: *const Layer, x: []f32) void {
        const d = self.shape.state;
        const n = x.len / d;
        const normed = self.mixed[0..x.len];
        @memcpy(normed, x);
        self.rows(.norm, normed, d, l.norm);
        self.multiply(&l.up, normed.ptr, d, n, self.fed.ptr);
        self.rows(.gelu, self.fed[0 .. n * 4 * d], 4 * d, undefined);
        self.multiply(&l.down, self.fed.ptr, 4 * d, n, self.query.ptr);
        dense.add(x, self.query[0..x.len]);
    }

    fn multiply(self: *Model, m: *const Matrix, in: [*]const f32, in_stride: usize, n: usize, out: [*]f32) void {
        const panels = m.panels();
        const Work = struct {
            isa: dense.Isa,
            m: *const Matrix,
            in: [*]const f32,
            in_stride: usize,
            n: usize,
            out: [*]f32,
            size: usize,
            pub fn run(w: *const @This(), part: usize) void {
                const end = @min(w.m.panels(), (part + 1) * w.size);
                w.m.multiply(w.isa, w.in, w.in_stride, w.n, w.out, Matrix.stride(w.m.outputs), part * w.size, end);
            }
        };
        const threads = self.pool.helpers + 1;
        // Many rows: a panel is work enough. One row: a share each.
        const parts = if (n >= 64) panels else @min(panels, 2 * threads);
        const size = (panels + parts - 1) / parts;
        const work: Work = .{ .isa = self.isa, .m = m, .in = in, .in_stride = in_stride, .n = n, .out = out, .size = size };
        if (n * m.outputs * m.inputs < 300_000) return m.multiply(self.isa, in, in_stride, n, out, Matrix.stride(m.outputs), 0, panels);
        self.pool.each((panels + size - 1) / size, &work);
    }

    const RowWork = enum { norm, gelu };
    fn rows(self: *Model, what: RowWork, x: []f32, width: usize, norm_: Norm) void {
        const Work = struct {
            what: RowWork,
            x: []f32,
            width: usize,
            norm: Norm,
            const group = 25;
            pub fn run(w: *const @This(), part: usize) void {
                const from = part * group * w.width;
                const some = w.x[from..@min(w.x.len, from + group * w.width)];
                if (w.what == .gelu) return dense.gelu(some);
                var i: usize = 0;
                while (i < some.len) : (i += w.width) dense.layerNorm(some[i..][0..w.width], w.norm.gain, w.norm.shift, epsilon);
            }
        };
        const work: Work = .{ .what = what, .x = x, .width = width, .norm = norm_ };
        const n = x.len / width;
        self.pool.each((n + Work.group - 1) / Work.group, &work);
    }
};

const Listen = struct {
    samples: []const f32,
    filters: []const f32,
    mels: usize,
    out: []f32,

    pub fn run(self: *const Listen, part: usize) void {
        for (part * 50..(part + 1) * 50) |f| mel.frame(self.samples[f * mel.HOP ..][0..mel.WINDOW], self.filters, self.out[f * self.mels ..][0..self.mels]);
    }
};

/// Keys and values of the sound, packed for one layer of the decoder.
const Store = struct {
    model: *Model,
    layer: usize,

    pub fn run(self: *const Store, h: usize) void {
        const m = self.model;
        const d = m.shape.state;
        const keys = Matrix.stride(POSITIONS);
        dense.packKeys(m.key.ptr + h * HEAD, d, 0, POSITIONS, HEAD, @alignCast(m.cross_keys.ptr + self.layer * keys * d + h * keys * HEAD));
        dense.packValues(m.value.ptr + h * HEAD, d, 0, POSITIONS, POSITIONS, HEAD, @alignCast(m.cross_values.ptr + (self.layer * d + h * HEAD) * POSITIONS));
    }
};

/// One attention: `query` against stored keys and values into `mixed`.
const Heads = struct {
    model: *Model,
    rows: usize,
    /// New keys and values to store first, from `key` and `value`.
    keep: ?struct { from: usize, rows: usize },
    keys: []f32,
    values: []f32,
    count: usize,
    capacity: usize,
    causal_from: ?usize,

    pub fn run(self: *const Heads, h: usize) void {
        const m = self.model;
        const d = m.shape.state;
        const keys: [*]align(64) f32 = @alignCast(self.keys.ptr + h * Matrix.stride(self.capacity) * HEAD);
        const values: [*]align(64) f32 = @alignCast(self.values.ptr + h * self.capacity * HEAD);
        if (self.keep) |k| {
            dense.packKeys(m.key.ptr + h * HEAD, d, k.from, k.rows, HEAD, keys);
            dense.packValues(m.value.ptr + h * HEAD, d, k.from, k.rows, self.capacity, HEAD, values);
        }
        const size = dense.scoreFloats(POSITIONS);
        dense.attend(m.isa, m.query.ptr + h * HEAD, d, self.rows, keys, values, self.count, self.capacity, HEAD, 1.0 / 8.0, self.causal_from, m.scores[h * size ..][0..size], m.mixed.ptr + h * HEAD, d);
    }
};

const Binder = struct {
    file: *const File,
    arena: *Arena,
    turn: []f32,
    pool: ?*Pool,

    fn floats(self: *Binder, name: []const u8, n: usize) Error![]align(64) f32 {
        const from = try self.file.find(name, n);
        const to = self.arena.floats(n);
        if (self.pool != null) from.copy(0, to);
        return to;
    }
    fn part(buffer: *[128]u8, prefix: []const u8, name: []const u8, suffix: []const u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ prefix, name, suffix }) catch unreachable;
    }
    fn norm(self: *Binder, name: []const u8, d: usize) Error!Norm {
        var buffer: [128]u8 = undefined;
        return .{ .gain = (try self.floats(part(&buffer, name, "", ".weight"), d)).ptr, .shift = (try self.floats(part(&buffer, name, "", ".bias"), d)).ptr };
    }
    fn pack(self: *Binder, from: dense.Source, outputs: usize, inputs: usize) Matrix {
        const memory = self.arena.take(Matrix.bytes(outputs, inputs, .f16));
        const out: Matrix = .{ .data = memory.ptr, .kind = .f16, .outputs = outputs, .inputs = inputs };
        const pool = self.pool orelse return out;
        // Sixteen outputs a part: each has its own stretch of memory.
        const Work = struct {
            memory: []align(64) u8,
            from: dense.Source,
            outputs: usize,
            inputs: usize,
            pub fn run(w: *const @This(), p: usize) void {
                const width: usize = if (w.from.kind == .f32) 4 else 2;
                const first = p * dense.PANEL;
                const n = @min(dense.PANEL, w.outputs - first);
                const size = Matrix.bytes(dense.PANEL, w.inputs, .f16);
                std.debug.assert(size == dense.PANEL * w.inputs * 2);
                _ = Matrix.pack(@alignCast(w.memory[p * size ..][0..size]), .{ .bytes = w.from.bytes[first * w.inputs * width ..][0 .. n * w.inputs * width], .kind = w.from.kind }, n, w.inputs, .f16);
            }
        };
        const work: Work = .{ .memory = memory, .from = from, .outputs = outputs, .inputs = inputs };
        pool.each(out.panels(), &work);
        return out;
    }
    fn matrix(self: *Binder, prefix: []const u8, name: []const u8, outputs: usize, inputs: usize, bias: bool) Error!Matrix {
        var buffer: [128]u8 = undefined;
        var m = self.pack(try self.file.find(part(&buffer, prefix, name, ".weight"), outputs * inputs), outputs, inputs);
        if (bias) m.bias = (try self.floats(part(&buffer, prefix, name, ".bias"), outputs)).ptr;
        return m;
    }
    /// A convolution three wide as one matrix over three rows in a row: the
    /// file's [output][input][place] turned to [output][place][input].
    fn convolution(self: *Binder, name: []const u8, outputs: usize, inputs: usize) Error!Matrix {
        var buffer: [128]u8 = undefined;
        const from = try self.file.find(part(&buffer, name, "", ".weight"), outputs * inputs * 3);
        const turned = self.turn[0 .. outputs * inputs * 3];
        if (self.pool != null) for (0..outputs) |o| for (0..inputs) |i| {
            var three: [3]f32 = undefined;
            from.copy((o * inputs + i) * 3, &three);
            for (three, 0..) |x, k| turned[(o * 3 + k) * inputs + i] = x;
        };
        var m = self.pack(.{ .bytes = std.mem.sliceAsBytes(turned), .kind = .f32 }, outputs, inputs * 3);
        m.bias = (try self.floats(part(&buffer, name, "", ".bias"), outputs)).ptr;
        return m;
    }
    fn attention(self: *Binder, prefix: []const u8, comptime name: []const u8, d: usize) Error!Attention {
        var buffer: [128]u8 = undefined;
        return .{
            .norm = try self.norm(part(&buffer, prefix, name, "_ln"), d),
            .query = try self.matrix(prefix, name ++ ".query", d, d, true),
            .key = try self.matrix(prefix, name ++ ".key", d, d, false),
            .value = try self.matrix(prefix, name ++ ".value", d, d, true),
            .output = try self.matrix(prefix, name ++ ".out", d, d, true),
        };
    }
    fn layer(self: *Binder, side: []const u8, i: usize, d: usize, cross: bool, out: *Layer) Error!void {
        var buffer: [64]u8 = undefined;
        var names: [128]u8 = undefined;
        const prefix = std.fmt.bufPrint(&buffer, "{s}.blocks.{d}.", .{ side, i }) catch unreachable;
        out.self = try self.attention(prefix, "attn", d);
        if (cross) out.cross = try self.attention(prefix, "cross_attn", d);
        out.norm = try self.norm(part(&names, prefix, "mlp_ln", ""), d);
        out.up = try self.matrix(prefix, "mlp.0", 4 * d, d, true);
        out.down = try self.matrix(prefix, "mlp.2", d, 4 * d, true);
    }
};
