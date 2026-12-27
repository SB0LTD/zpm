//! Whisper's network (OpenAI, MIT) on an NVIDIA card: half a minute of sound
//! in, the odds of the next token out, as src/audio/whisper/model.sig does
//! it on the processor. Both read the same file, and the transcriber takes
//! either. Written from the paper ("Robust Speech Recognition via Large-Scale
//! Weak Supervision", 2212.04356) and that file.
//!
//! The energies are still worked out on the processor, a few ms a window.
//! Products read f16 on the card, which is what the models come in; what
//! comes out of one is f32. The kernels are those of voices/, of this folder
//! and of src/image_gen. On the processor this runs too, for the tests.
//!
//! Needs the modules `image_gen`, `speech_to_text` and `task_pool`. It is a
//! module of its own: a program that has it does not need the rest here.
const std = @import("std");
pub const gen = @import("image_gen");
const stt = @import("speech_to_text");
const Pool = @import("task_pool").Pool;
const hands = @import("voices/hand.sig");
const nn = gen.nn;
const mel = stt.mel;
const Card = gen.device.Card;
const Device = hands.Device;
const Filter = hands.Filter;
const Hand = hands.Hand;
const width = hands.width;

pub const Error = nn.Error || stt.model.Error;
pub const Fault = stt.transcribe.Fault;
/// Told how much is loaded, 0 to 1.
pub const Told = stt.Model.Told;

const window = stt.model.WINDOW_SAMPLES;
const frames = window / mel.HOP;
const positions = frames / 2;
const lanes = hands.lanes;
/// Lanes of a head as the attention of image_gen takes them, half of them
/// empty here.
const wide = 128;
const epsilon = 1e-5;
const most_state = 1280;
const most_mels = 128;
const most_layers = 32;
const most_step = stt.model.max_step;
/// Up to so many rows are multiplied without the tensor cores, which make
/// 128 rows at a time or none.
const few = 2;
/// `Hand.slide` takes no more for what a convolution reads.
const reading = 32 << 20;

const Hearing = struct { first: u64, qkv: Filter, out: Filter, second: u64, up: Filter, down: Filter };
const Writing = struct {
    first: u64,
    qkv: Filter,
    out: Filter,
    middle: u64,
    ask: Filter,
    answer: Filter,
    tell: Filter,
    second: u64,
    up: Filter,
    down: Filter,
    /// Keys and values of the text so far, [head][place][lanes].
    keys: u64,
    values: u64,
    /// Of the sound, [head][place][wide].
    sound_keys: u64,
    sound_values: u64,
};

/// Keep it static; about 3 MB.
pub const Network = struct {
    shape: stt.model.Shape,
    device: Device,
    hand: Hand,
    pool: *Pool,
    file: *const stt.File,
    conv1: Filter,
    conv2: Filter,
    places: u64,
    hearing: [most_layers]Hearing,
    heard: u64,
    words: Filter,
    word_source: @FieldType(Tensor, "source"),
    place_source: @FieldType(Tensor, "source"),
    writing: [most_layers]Writing,
    written: u64,
    /// Tokens the decoder has read.
    position: usize,
    /// Why the last call failed, when it said `Failed`.
    why: ?anyerror,

    bands: [frames * most_mels]f32,
    rows: [most_step * most_state]f32,
    logits: [51_866]f32,

    /// Bytes of the device's memory that `file` needs.
    pub fn need(self: *Network, file: *const stt.File, pool: *Pool, on_card: bool) Error!u64 {
        self.device = .{ .pool = pool, .operand = if (on_card) .f16 else .f32, .size = std.math.maxInt(u64) / 2 };
        self.hand = .{ .d = &self.device, .s = .{ .d = &self.device } };
        self.pool = pool;
        self.file = file;
        self.shape = file.shape;
        try self.lay(.{ .n = self, .count = true });
        return self.device.used + self.work(on_card);
    }
    /// What `hear` and `next` take beside the weights.
    fn work(self: *const Network, on_card: bool) u64 {
        const kind: u64 = if (on_card) 2 else 4;
        const s = self.shape;
        const d: u64 = s.state;
        // The sound itself, normed, what is added to it, and in between the
        // attention: queries, keys and values as they come, sorted with twice
        // the lanes, mixed.
        var hearing = positions * d * (4 + kind + 4 + 12 + 3 * 2 * kind + 8);
        // (scores and shares of as many heads as nn.Attention takes together)
        const together: u64 = @min(256 << 20, @as(u64, s.heads) * positions * positions * 4);
        if (!on_card) hearing += 2 * together;
        const sliding = frames * @as(u64, s.mels) * 4 + frames * d * 4 + positions * d * 4 + reading;
        return @max(hearing, sliding) + (1 << 20);
    }

    /// `memory`: for the processor, when `card` is null. Both, the pool and
    /// the file stay where they are until `close`.
    pub fn open(self: *Network, file: *const stt.File, pool: *Pool, card: ?*Card, memory: []align(4096) u8, told: ?Told, cancel: stt.Cancel) Error!void {
        const bytes = try self.need(file, pool, card != null);
        self.device = if (card) |c| try .onCard(pool, c, bytes) else .onProcessor(pool, memory);
        errdefer self.device.close();
        try self.hand.open(&self.device);
        errdefer self.hand.close();
        self.device.stop = .{ .context = cancel.context, .requested = cancel.requested };
        // (what does the asking may be gone after this)
        defer self.device.stop = .{};
        try self.lay(.{ .n = self, .told = told });
        try self.device.breathe();
        self.position = 0;
        self.why = null;
    }
    /// Before the card is closed.
    pub fn close(self: *Network) void {
        self.hand.close();
        self.device.close();
    }

    fn lay(self: *Network, binder: Binder) Error!void {
        const b = &binder;
        const s = self.shape;
        const d: u64 = s.state;
        const dv = &self.device;
        const kind = width(self.hand.kind());
        if (d > most_state or s.mels > most_mels or s.audio_layers > most_layers or s.text_layers > most_layers or s.vocabulary > self.logits.len or s.heads * lanes != d) return error.UnsupportedModel;
        self.conv1 = try b.convolution("encoder.conv1", d, s.mels);
        self.conv2 = try b.convolution("encoder.conv2", d, d);
        self.places = try b.floats("encoder.positional_embedding", positions * d);
        const all = s.audio_layers + s.text_layers;
        for (self.hearing[0..s.audio_layers], 0..) |*l, i| {
            var room: [64]u8 = undefined;
            const own = std.fmt.bufPrint(&room, "encoder.blocks.{d}.", .{i}) catch unreachable;
            l.* = .{
                .first = try b.norm(own, "attn_ln", d),
                .qkv = try b.stack(own, &.{ "attn.query", "attn.key", "attn.value" }, &.{ true, false, true }, d, d),
                .out = try b.stack(own, &.{"attn.out"}, &.{true}, d, d),
                .second = try b.norm(own, "mlp_ln", d),
                .up = try b.stack(own, &.{"mlp.0"}, &.{true}, 4 * d, d),
                .down = try b.stack(own, &.{"mlp.2"}, &.{true}, d, 4 * d),
            };
            try b.done(i + 1, all);
        }
        self.heard = try b.norm("encoder.", "ln_post", d);
        self.word_source = try self.file.find("decoder.token_embedding.weight", s.vocabulary * s.state);
        self.words = try b.stack("decoder.", &.{"token_embedding"}, &.{false}, s.vocabulary, d);
        self.place_source = try self.file.find("decoder.positional_embedding", s.text_context * s.state);
        const text = s.text_context * d * kind;
        const sound = positions * 2 * d * kind;
        for (self.writing[0..s.text_layers], 0..) |*l, i| {
            var room: [64]u8 = undefined;
            const own = std.fmt.bufPrint(&room, "decoder.blocks.{d}.", .{i}) catch unreachable;
            l.* = .{
                .first = try b.norm(own, "attn_ln", d),
                .qkv = try b.stack(own, &.{ "attn.query", "attn.key", "attn.value" }, &.{ true, false, true }, d, d),
                .out = try b.stack(own, &.{"attn.out"}, &.{true}, d, d),
                .middle = try b.norm(own, "cross_attn_ln", d),
                .ask = try b.stack(own, &.{"cross_attn.query"}, &.{true}, d, d),
                .answer = try b.stack(own, &.{ "cross_attn.key", "cross_attn.value" }, &.{ false, true }, d, d),
                .tell = try b.stack(own, &.{"cross_attn.out"}, &.{true}, d, d),
                .second = try b.norm(own, "mlp_ln", d),
                .up = try b.stack(own, &.{"mlp.0"}, &.{true}, 4 * d, d),
                .down = try b.stack(own, &.{"mlp.2"}, &.{true}, d, 4 * d),
                .keys = try dv.take(text),
                .values = try dv.take(text),
                .sound_keys = try dv.take(sound),
                .sound_values = try dv.take(sound),
            };
            try b.done(s.audio_layers + i + 1, all);
        }
        self.written = try b.norm("decoder.", "ln", d);
    }

    // ── Hearing ──

    /// Reads one window. `samples` begin 200 before it and end 200 after
    /// it, silence where there is no sound.
    pub fn hear(self: *Network, samples: []const f32, cancel: stt.Cancel) Fault!void {
        self.listen(samples, cancel) catch |err| return self.fault(err);
        self.position = 0;
    }
    fn fault(self: *Network, err: Error) Fault {
        if (err == error.Cancelled) return error.Cancelled;
        self.why = err;
        return error.Failed;
    }

    fn listen(self: *Network, samples: []const f32, cancel: stt.Cancel) Error!void {
        std.debug.assert(samples.len == window + mel.WINDOW);
        const h = &self.hand;
        const d = &self.device;
        d.stop = .{ .context = cancel.context, .requested = cancel.requested };
        const mark = d.used;
        defer d.used = mark;
        const s = self.shape;
        const w: u64 = s.state;
        const kind = h.kind();
        const bands = self.bands[0 .. frames * s.mels];
        self.pool.each(frames / Listen.group, &Listen{ .samples = samples, .filters = self.file.filters[0 .. s.mels * mel.BINS], .mels = s.mels, .out = bands });
        mel.normalize(bands, null);

        const x = try d.take(positions * w * 4);
        {
            const inner = d.used;
            defer d.used = inner;
            const from = try d.take(bands.len * 4);
            try h.s.send(from, bands);
            const folded = try d.take(frames * w * 4);
            try h.slide(&self.conv1, from, frames, frames, .{ .before = 1 }, folded);
            try h.bendHere(folded, .gelu, 0, frames * w);
            try h.slide(&self.conv2, folded, frames, positions, .{ .before = 1, .stride = 2 }, x);
            try h.bendHere(x, .gelu, 0, positions * w);
            // (the memory is used again at once)
            try d.breathe();
        }
        try h.s.add(x, self.places, positions * w);
        const normed = try d.take(positions * w * width(kind));
        for (self.hearing[0..s.audio_layers]) |*l| {
            const inner = d.used;
            defer d.used = inner;
            try h.norm(x, positions, w, epsilon, l.first, kind, normed);
            const y = try d.take(positions * w * 4);
            try (hands.Attention{ .qkv = l.qkv, .out = l.out, .heads = s.heads }).run(h, normed, positions, 0, y);
            try h.s.add(x, y, positions * w);
            try self.feed(x, positions, l.second, &l.up, &l.down);
            try d.breathe();
        }
        try h.norm(x, positions, w, epsilon, self.heard, kind, normed);
        // What the decoder asks about stays the same for the whole window.
        const both = try d.take(positions * 2 * w * 4);
        for (self.writing[0..s.text_layers]) |*l| {
            try h.apply(&l.answer, normed, positions, 0, both, 0);
            try self.split(both, positions, 0, 2 * w, 1, l.sound_keys);
            try self.split(both, positions, w, 2 * w, 1, l.sound_values);
        }
        try d.breathe();
    }

    // ── Writing ──

    /// Forget what was written from `position` on.
    pub fn rewind(self: *Network, position: usize) void {
        std.debug.assert(position <= self.position);
        self.position = position;
    }

    /// Reads tokens and gives the scores of what may come after the last.
    pub fn next(self: *Network, tokens: []const u32, cancel: stt.Cancel) Fault![]f32 {
        try cancel.check();
        return self.write(tokens, cancel) catch |err| return self.fault(err);
    }
    fn write(self: *Network, tokens: []const u32, cancel: stt.Cancel) Error![]f32 {
        const s = self.shape;
        const n = tokens.len;
        std.debug.assert(n > 0 and n <= most_step and self.position + n <= s.text_context);
        const h = &self.hand;
        const d = &self.device;
        d.stop = .{ .context = cancel.context, .requested = cancel.requested };
        const mark = d.used;
        defer d.used = mark;
        const w = s.state;
        for (tokens, 0..) |t, i| {
            const row = self.rows[i * w ..][0..w];
            self.word_source.copy(t * w, row);
            var place: [most_state]f32 = undefined;
            self.place_source.copy((self.position + i) * w, place[0..w]);
            for (row, place[0..w]) |*to, p| to.* += p;
        }
        const x = try d.take(n * w * 4);
        try h.s.send(x, self.rows[0 .. n * w]);
        // The kernels take one token to a store of earlier ones, or all
        // tokens of a text that begins here.
        if (self.position == 0) {
            try self.through(x, n);
        } else for (0..n) |i| try self.through(x + i * w * 4, 1);
        const last = try d.take(w * width(h.kind()));
        try h.norm(x + (n - 1) * w * 4, 1, w, epsilon, self.written, h.kind(), last);
        const scores = try d.take(s.vocabulary * 4);
        try self.apply(&self.words, last, 1, scores);
        const out = self.logits[0..s.vocabulary];
        try d.get(std.mem.sliceAsBytes(out), scores);
        return out;
    }

    /// `n` tokens through all layers, behind those there: one, or any number
    /// at the beginning.
    fn through(self: *Network, x: u64, n: usize) Error!void {
        const h = &self.hand;
        const d = &self.device;
        const s = self.shape;
        const w: u64 = s.state;
        const kind = h.kind();
        const number = nn.number(kind);
        std.debug.assert(n == 1 or self.position == 0);
        const mark = d.used;
        defer d.used = mark;
        const normed = try d.take(n * w * width(kind));
        const y = try d.take(n * 3 * w * 4);
        const q = try d.take(n * 2 * w * width(kind));
        const k = try d.take(n * 2 * w * width(kind));
        const v = try d.take(n * 2 * w * width(kind));
        const mixed = try d.take(n * 2 * w * 4);
        const there: u32 = @intCast(self.position + n);
        const room: u32 = @intCast(s.text_context);
        const heads: u32 = @intCast(s.heads);
        const scores = try d.take(@as(u64, heads) * there * 4);
        for (self.writing[0..s.text_layers]) |*l| {
            // To itself.
            try h.norm(x, n, w, epsilon, l.first, kind, normed);
            try self.apply(&l.qkv, normed, n, y);
            try self.sort(y, n, w, l.keys, s.text_context, self.position);
            try self.sort(y, n, 2 * w, l.values, s.text_context, self.position);
            if (n == 1) {
                try self.sort(y, 1, 0, q, 1, 0);
                try h.s.run(.scores, @as(u64, heads) * there, .{ .p = .{ q, l.keys, scores, 0, 0, 0 }, .n = .{ there, lanes, 1, room, number, 0, 0, 0, 0, 0 }, .f = .{ 1.0 / 8.0, 0 } });
                try h.s.run(.shares, heads, .{ .p = .{ scores, 0, 0, 0, 0, 0 }, .n = .{ there, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
                try h.s.run(.mixed, w, .{ .p = .{ scores, l.values, mixed, 0, 0, 0 }, .n = .{ there, lanes, 1, room, number, 0, 0, 0, 0, 0 } });
                try h.narrow(mixed, w, q);
            } else {
                try self.split(y, n, 0, 3 * w, @sqrt(2.0), q);
                try self.split(y, n, w, 3 * w, 1, k);
                try self.split(y, n, 2 * w, 3 * w, 1, v);
                try (nn.Attention{ .q = q, .k = k, .v = v, .heads = heads, .lanes = wide, .queries = n, .keys = n, .causal = true }).run(d, mixed);
                try self.gather(mixed, n, q);
            }
            try self.apply(&l.out, q, n, y);
            try h.s.add(x, y, n * w);
            // To the sound.
            try h.norm(x, n, w, epsilon, l.middle, kind, normed);
            try self.apply(&l.ask, normed, n, y);
            try self.split(y, n, 0, w, @sqrt(2.0), q);
            try (nn.Attention{ .q = q, .k = l.sound_keys, .v = l.sound_values, .heads = heads, .lanes = wide, .queries = n, .keys = positions }).run(d, mixed);
            try self.gather(mixed, n, q);
            try self.apply(&l.tell, q, n, y);
            try h.s.add(x, y, n * w);
            try self.feed(x, n, l.second, &l.up, &l.down);
        }
        self.position += n;
    }

    // ── Parts of a layer ──

    fn feed(self: *const Network, x: u64, n: u64, norm: u64, up: *const Filter, down: *const Filter) Error!void {
        const h = &self.hand;
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const w = down.out;
        const kind = h.kind();
        const normed = try d.take(n * w * width(kind));
        try h.norm(x, n, w, epsilon, norm, kind, normed);
        const more = try d.take(n * up.out * 4);
        try self.apply(up, normed, n, more);
        const bent = try d.take(n * up.out * width(kind));
        try h.bend(more, .gelu, 0, 1, n * up.out, kind, bent);
        const y = try d.take(n * w * 4);
        try self.apply(down, bent, n, y);
        try h.s.add(x, y, n * w);
    }

    /// out[row][output] = bias[output] + sum of x[row][k] * w[output][k].
    fn apply(self: *const Network, f: *const Filter, x: u64, rows: u64, out: u64) Error!void {
        const h = &self.hand;
        if (h.d.card == null or rows > few) return h.apply(f, x, rows, 0, out, 0);
        const in: u32 = @intCast(f.in);
        try h.d.run(.product, rows * f.out, .{ .p = .{ x, f.w, out, 0, 0, 0 }, .n = .{ in, @intCast(f.out), nn.number(f.kind), in, in, @intCast(f.out), 0, 0, 0, 0 } });
        if (f.bias != 0) try h.s.bias(out, f.bias, rows, f.out);
    }

    /// Heads out of lines, made `wide` with zeros. The attention divides by
    /// the root of its lanes, of which there are twice as many: queries are
    /// taken times the root of 2.
    fn split(self: *const Network, y: u64, rows: u64, first: u64, line: u64, by: f32, out: u64) Error!void {
        const h = &self.hand;
        const heads = self.shape.heads;
        return h.run(.part, heads * rows * wide, .{
            .p = .{ y, 0, out, 0, 0, 0 },
            .n = .{ lanes, @intCast(heads), @intCast(rows), nn.number(h.kind()), @intCast(first), @intCast(line), 0, 0, 0, 0 },
            .f = .{ by, 0 },
        });
    }
    fn gather(self: *const Network, mixed: u64, rows: u64, out: u64) Error!void {
        const h = &self.hand;
        return h.run(.gather, rows * self.shape.state, .{ .p = .{ mixed, out, 0, 0, 0, 0 }, .n = .{ lanes, @intCast(self.shape.heads), nn.number(h.kind()), 0, 0, 0, 0, 0, 0, 0 } });
    }
    /// Heads out of lines of queries, keys and values, into a store with room
    /// for `room` tokens a head, from token `at` on.
    fn sort(self: *const Network, y: u64, rows: u64, first: u64, out: u64, room: u64, at: u64) Error!void {
        const h = &self.hand;
        const heads: u32 = @intCast(self.shape.heads);
        const line: u32 = @intCast(3 * self.shape.state);
        return h.s.run(.sorted, rows * self.shape.state, .{
            .p = .{ y, 0, out, 0, 0, 0 },
            .n = .{ lanes, heads, @intCast(first), line, @intCast(rows), nn.number(h.kind()), @intCast(room), @intCast(at), heads, 0 },
        });
    }
};

const Listen = struct {
    samples: []const f32,
    filters: []const f32,
    mels: usize,
    out: []f32,
    const group = 50;

    pub fn run(self: *const Listen, part: usize) void {
        for (part * group..(part + 1) * group) |f| mel.frame(self.samples[f * mel.HOP ..][0..mel.WINDOW], self.filters, self.out[f * self.mels ..][0..self.mels]);
    }
};

const Tensor = @typeInfo(@FieldType(stt.File, "tensors")).array.child;

/// Brings weights to the device, or only counts the memory they take there.
const Binder = struct {
    n: *Network,
    count: bool = false,
    told: ?Told = null,

    /// Values that are brought over in one go when they have to be changed.
    const longest = 1 << 16;
    var full: [longest]f32 = undefined;
    var half: [longest]f16 = undefined;

    fn done(b: *const Binder, layers: usize, all: usize) Error!void {
        if (b.count) return;
        try b.n.device.breathe();
        if (b.told) |t| t.say(t.context, @as(f32, @floatFromInt(layers)) / @as(f32, @floatFromInt(all)));
    }
    fn name(room: *[128]u8, prefix: []const u8, middle: []const u8, end: []const u8) []const u8 {
        return std.fmt.bufPrint(room, "{s}{s}{s}", .{ prefix, middle, end }) catch unreachable;
    }
    fn put(b: *const Binder, to: u64, x: []const f32, kind: gen.device.Type) Error!void {
        if (kind == .f32) return b.n.hand.s.send(to, x);
        for (x, half[0..x.len]) |v, *y| y.* = @floatCast(v);
        return b.n.device.put(to, std.mem.sliceAsBytes(half[0..x.len]));
    }
    fn copy(b: *const Binder, whole: []const u8, values: usize, to: u64, kind: gen.device.Type) Error!void {
        const from = try b.n.file.find(whole, values);
        if (kind == .f16 and from.kind == .f16) return b.n.device.put(to, from.bytes);
        var at: usize = 0;
        while (at < values) : (at += longest) {
            const x = full[0..@min(longest, values - at)];
            from.copy(at, x);
            try b.put(to + at * width(kind), x, kind);
        }
    }

    /// Numbers as f32.
    fn floats(b: *const Binder, whole: []const u8, values: usize) Error!u64 {
        const to = try b.n.device.take(values * 4);
        if (!b.count) try b.copy(whole, values, to, .f32);
        return to;
    }
    /// Shift and scale of a layer norm, one after the other.
    fn norm(b: *const Binder, prefix: []const u8, middle: []const u8, wide_: usize) Error!u64 {
        const to = try b.n.device.take(wide_ * 8);
        if (b.count) return to;
        var room: [128]u8 = undefined;
        try b.copy(name(&room, prefix, middle, ".bias"), wide_, to, .f32);
        try b.copy(name(&room, prefix, middle, ".weight"), wide_, to + wide_ * 4, .f32);
        return to;
    }
    /// Matrices [each][in] with the same inputs, one below the other.
    fn stack(b: *const Binder, prefix: []const u8, comptime names: []const []const u8, comptime biased: []const bool, each: usize, in: usize) Error!Filter {
        const kind = b.n.hand.kind();
        const any = comptime for (biased) |x| {
            if (x) break true;
        } else false;
        var f: Filter = .{ .w = try b.n.device.take(names.len * each * in * width(kind)), .in = in, .out = names.len * each, .kind = kind };
        if (any) f.bias = try b.n.device.take(f.out * 4);
        if (b.count) return f;
        var room: [128]u8 = undefined;
        inline for (names, biased, 0..) |own, with, i| {
            try b.copy(name(&room, prefix, own, ".weight"), each * in, f.w + i * each * in * width(kind), kind);
            if (with) {
                try b.copy(name(&room, prefix, own, ".bias"), each, f.bias + i * each * 4, .f32);
            } else if (any) {
                @memset(full[0..each], 0);
                try b.put(f.bias + i * each * 4, full[0..each], .f32);
            }
        }
        return f;
    }
    /// Three places wide; the file's [out][in][place] as [out][place][in].
    fn convolution(b: *const Binder, prefix: []const u8, out: usize, in: usize) Error!Filter {
        const kind = b.n.hand.kind();
        var f: Filter = .{ .w = try b.n.device.take(out * 3 * in * width(kind)), .in = in, .out = out, .places = 3, .kind = kind };
        f.bias = try b.n.device.take(out * 4);
        if (b.count) return f;
        var room: [128]u8 = undefined;
        const from = try b.n.file.find(name(&room, prefix, "", ".weight"), out * in * 3);
        for (0..out) |o| {
            var line: [3 * most_state]f32 = undefined;
            from.copy(o * in * 3, line[0 .. 3 * in]);
            for (0..in) |c| for (0..3) |j| {
                full[j * in + c] = line[c * 3 + j];
            };
            try b.put(f.w + o * 3 * in * width(kind), full[0 .. 3 * in], kind);
        }
        try b.copy(name(&room, prefix, "", ".bias"), out, f.bias, .f32);
        return f;
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

/// A small model of made-up numbers, as if read from a file.
const Made = struct {
    var file: stt.File = undefined;
    var numbers: [2 << 20]f32 = undefined;
    var used: usize = 0;
    var names: [96][48]u8 = undefined;
    const state = 128;
    const vocabulary = 300;

    fn add(comptime fmt: []const u8, args: anytype, values: usize, by: f32) !void {
        const x = numbers[used..][0..values];
        gen.schedule.noise(file.count + 1, x);
        for (x) |*v| v.* *= by;
        // Scales of norms lie around 1.
        const text = try std.fmt.bufPrint(&names[file.count], fmt, args);
        if (std.mem.endsWith(u8, text, "ln.weight") or std.mem.endsWith(u8, text, "ln_post.weight")) for (x) |*v| {
            v.* += 1;
        };
        file.tensors[file.count] = .{ .name = text, .elements = values, .source = .{ .bytes = std.mem.sliceAsBytes(x), .kind = .f32 } };
        file.count += 1;
        used += values;
    }
    fn affine(comptime fmt: []const u8, args: anytype, out: usize, in: usize, biased: bool) !void {
        try add(fmt ++ ".weight", args, out * in, if (in == 1) 0.1 else 1 / @sqrt(@as(f32, @floatFromInt(in))));
        if (biased) try add(fmt ++ ".bias", args, out, 0.1);
    }
    fn block(comptime side: []const u8, i: usize) !void {
        const kinds: []const []const u8 = comptime if (side[0] == 'd') &.{ "attn", "cross_attn" } else &.{"attn"};
        inline for (kinds) |a| {
            const own = side ++ ".blocks.{d}." ++ a;
            try affine(own ++ "_ln", .{i}, state, 1, true);
            inline for (.{ ".query", ".key", ".value", ".out" }, .{ true, false, true, true }) |one, biased| try affine(own ++ one, .{i}, state, state, biased);
        }
        try affine(side ++ ".blocks.{d}.mlp_ln", .{i}, state, 1, true);
        try affine(side ++ ".blocks.{d}.mlp.0", .{i}, 4 * state, state, true);
        try affine(side ++ ".blocks.{d}.mlp.2", .{i}, state, 4 * state, true);
    }
    fn make() !void {
        used = 0;
        file.count = 0;
        file.text_count = 0;
        file.shape = .{ .vocabulary = vocabulary, .audio_context = positions, .state = state, .heads = state / lanes, .audio_layers = 1, .text_context = 448, .text_layers = 2, .mels = 80 };
        mel.bands(file.filters[0 .. 80 * mel.BINS]);
        try affine("encoder.conv1", .{}, state, 80 * 3, true);
        try affine("encoder.conv2", .{}, state, state * 3, true);
        try add("encoder.positional_embedding", .{}, positions * state, 0.3);
        try block("encoder", 0);
        try affine("encoder.ln_post", .{}, state, 1, true);
        try add("decoder.token_embedding.weight", .{}, vocabulary * state, 1);
        try add("decoder.positional_embedding", .{}, 448 * state, 0.3);
        for (0..2) |i| try block("decoder", i);
        try affine("decoder.ln", .{}, state, 1, true);
    }
};

/// How far `got` is from `want`, as a part of the length of `want`.
pub fn apart(got: []const f32, want: []const f32) f64 {
    var off: f64 = 0;
    var whole: f64 = 0;
    for (got, want) |g, w| {
        off += (@as(f64, g) - w) * (@as(f64, g) - w);
        whole += @as(f64, w) * w;
    }
    return @sqrt(off / @max(whole, 1e-30));
}

test "whisper: the card's network says what the processor's does" {
    const t = std.testing;
    const S = struct {
        var net: Network = undefined;
        var model: stt.Model = undefined;
        var pool: Pool = .{};
        var samples: [window + mel.WINDOW]f32 = undefined;
        var want: [Made.vocabulary]f32 = undefined;
    };
    try Made.make();
    for (&S.samples, 0..) |*x, i| {
        const at: f32 = @floatFromInt(i % 16_000);
        x.* = 0.3 * @sin(at * 0.05) + 0.1 * @sin(at * at * 1e-5);
    }
    @memset(S.samples[400_000..], 0);
    try S.pool.start(4);
    defer S.pool.stop();
    const memory = try gen.System.take(try S.model.bytesNeeded(&Made.file));
    defer gen.System.give(memory);
    try S.model.init(&Made.file, memory, &S.pool, null);
    const own = try gen.System.take(@intCast(try S.net.need(&Made.file, &S.pool, false)));
    defer gen.System.give(own);
    try S.net.open(&Made.file, &S.pool, null, own, null, .{});
    defer S.net.close();
    const weights = S.net.device.used;

    try S.model.hear(&S.samples, .{});
    try S.net.hear(&S.samples, .{});
    // The model's matrices are of 16 bits, ours of 32 here.
    var asked: usize = 0;
    for ([_][]const u32{ &.{ 7, 299, 4, 4, 120, 33 }, &.{ 1, 2 }, &.{9}, &.{250}, &.{0} }) |tokens| {
        const want = S.want[0..];
        @memcpy(want, try S.model.next(tokens, .{}));
        const got = try S.net.next(tokens, .{});
        try t.expect(got.len == want.len and apart(got, want) < 3e-3);
        asked += 1;
    }
    // Back, and another way on.
    S.model.rewind(3);
    S.net.rewind(3);
    @memcpy(&S.want, try S.model.next(&.{ 11, 12, 13 }, .{}));
    try t.expect(apart(try S.net.next(&.{ 11, 12, 13 }, .{}), &S.want) < 3e-3);
    // Another text gives other numbers: the comparison would see a mistake.
    S.model.rewind(3);
    try t.expect(apart(try S.model.next(&.{ 11, 12, 14 }, .{}), &S.want) > 3e-2);
    // One token at the very beginning.
    S.model.rewind(0);
    S.net.rewind(0);
    @memcpy(&S.want, try S.model.next(&.{5}, .{}));
    try t.expect(apart(try S.net.next(&.{5}, .{}), &S.want) < 3e-3);
    try t.expect(asked == 5 and S.net.device.used == weights and S.net.device.peak <= S.net.device.size);
}
