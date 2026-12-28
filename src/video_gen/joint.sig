//! The part of the clip model that hears: a second row of layers beside
//! Wan's, which makes the sound while the film is made, and what goes from
//! one to the other in every layer. The model is UniVerse-1 (Wang et al.,
//! "UniVerse-1: Unified Audio-Video Generation via Stitching of Experts",
//! 2025; dorni/UniVerse-1-Base, Apache-2.0), which is Wan 2.1 1.3B beside
//! ACE-Step v1. Written after its modeling_universe.py
//! (Dorniwang/UniVerse-1-code, Apache-2.0).
//!
//! The sound of a clip is a row of 32 tokens, one for each frame of the
//! film's latents, where the film has 46,000. So this row of layers works on
//! the processor, out of main memory, while the card works on the film: the
//! card keeps its memory for the film's layers, and the processor needs less
//! time than the card.
const std = @import("std");
const gen = @import("image_gen");
const files = @import("files.sig");
const here = @import("here.sig");
const lyrics = @import("lyrics.sig");
const sound = @import("sound.sig");
const weights = gen.weights;
const plain = gen.plain;
const Worker = here.Worker;
const Map = here.Map;
const Dense = here.Dense;
const Turn = here.Turn;
pub const Error = here.Error;

pub const max_width = 2560;
pub const max_film_width = 1536;
pub const max_layers = 30;
/// Tokens of what is heard around, as UMT5 read them, and of what is said.
pub const max_about = 256;
const max_context = max_about + lyrics.max_pieces;
const max_frames = sound.max_frames;
const lanes = 128;
const epsilon = 1e-6;
/// Two times the width goes through here on the way from one row to the other.
const between = 4096;
const time_width = 256;
const slow = 1e6;
const film_slow = 1e4;

const Film = [max_film_width]f32;

const Block = struct {
    // The sound's look at itself.
    q: Dense,
    k: Dense,
    v: Dense,
    out: Dense,
    // Its look at the words and the film.
    asked: Dense,
    offered: Dense,
    given: Dense,
    said: Dense,
    film_offered: Dense,
    film_given: Dense,
    // Wider and back.
    up: Dense,
    near: weights.Tensor,
    near_bias: weights.Tensor,
    down: Dense,
    to_film: [2]Dense,
    from_film: [2]Dense,
    table: weights.Tensor,
    // What the film's layer takes from the sound.
    own_given: Dense,
    prompt_offered: Dense,
    prompt_given: Dense,
    prompt_gain: Film,
    /// Of the film's layer: before its look at the prompt.
    norm_scale: Film,
    norm_shift: Film,
};

/// What a time does to the sound's layers.
pub const Time = struct {
    t: f32 = std.math.nan(f32),
    embedded: [max_width]f32 = undefined,
    six: [6 * max_width]f32 = undefined,
};

/// What the sound listens to in one of the two passes, made ready once for a
/// clip: the keys and values of every layer.
pub const Pass = struct {
    /// The one without words, without a first picture, and without what the
    /// two rows say to each other.
    alone: bool = false,
    count: usize = 0,
    /// [layer][token][width]
    offered: []f32 = &.{},
    given: []f32 = &.{},
};

/// About 2 MB: keep it static.
pub const Tower = struct {
    width: usize = 0,
    hidden: usize = 0,
    film: usize = 0,
    layers: usize = 0,
    about_width: usize = 0,
    blocks: [max_layers]Block = undefined,
    in: [2]Dense = undefined,
    in_scale: [2048]f32 = undefined,
    in_shift: [2048]f32 = undefined,
    time_in: [2]Dense = undefined,
    time_six: Dense = .{},
    about: Dense = .{},
    reader: lyrics.Reader = .{},
    last: Dense = .{},
    last_table: [2 * max_width]f32 = undefined,
    turns: [max_context]Turn = undefined,
    film_turns: [max_frames]Turn = undefined,

    /// Whether the clip model has this row of layers.
    pub fn there(file: *const files.Gguf) bool {
        return file.has("sound.head.weight");
    }

    pub fn open(self: *Tower, f: *const files.Gguf) weights.Error!void {
        self.width = @intCast((try f.shape("sound.0.own.q.weight"))[0]);
        self.film = @intCast((try f.shape("blocks.0.self_attn.q.weight"))[0]);
        const w = self.width;
        const film = self.film;
        if (w == 0 or w > max_width or w % lanes != 0 or film == 0 or film > max_film_width or film % 32 != 0) return weights.wrong("a row of layers for sound with {d} numbers beside one with {d} is not known here", .{ w, film });
        const wide = (try f.shape("sound.0.up.weight"))[0];
        if (wide % 64 != 0 or wide > 1 << 16) return weights.wrong("{d} numbers between two matrices are not known here", .{wide});
        self.hidden = @intCast(wide);
        const hidden = self.hidden;
        self.layers = 0;
        while (self.layers < max_layers) : (self.layers += 1) {
            const i = self.layers;
            var n: weights.Name = .{};
            if (!f.has(try n.of("sound.{d}.own.q.weight", .{i}))) break;
            const b = &self.blocks[i];
            b.q = try .open(f, try n.of("sound.{d}.own.q", .{i}), w, w, true);
            b.k = try .open(f, try n.of("sound.{d}.own.k", .{i}), w, w, true);
            b.v = try .open(f, try n.of("sound.{d}.own.v", .{i}), w, w, true);
            b.out = try .open(f, try n.of("sound.{d}.own.o", .{i}), w, w, true);
            b.asked = try .open(f, try n.of("sound.{d}.cross.q", .{i}), w, w, true);
            b.offered = try .open(f, try n.of("sound.{d}.cross.k", .{i}), w, w, true);
            b.given = try .open(f, try n.of("sound.{d}.cross.v", .{i}), w, w, true);
            b.said = try .open(f, try n.of("sound.{d}.cross.o", .{i}), w, w, true);
            b.film_offered = try .open(f, try n.of("sound.{d}.cross.k_film", .{i}), w, w, true);
            b.film_given = try .open(f, try n.of("sound.{d}.cross.v_film", .{i}), w, w, true);
            b.up = try .open(f, try n.of("sound.{d}.up", .{i}), hidden, w, true);
            b.near = try f.tensor(try n.of("sound.{d}.near.weight", .{i}), &.{ hidden, 3 });
            b.near_bias = try f.tensor(try n.of("sound.{d}.near.bias", .{i}), &.{hidden});
            b.down = try .open(f, try n.of("sound.{d}.down", .{i}), w, hidden / 2, false);
            b.to_film = .{ try .open(f, try n.of("sound.{d}.to_film.0", .{i}), between, w, true), try .open(f, try n.of("sound.{d}.to_film.2", .{i}), film, between, true) };
            b.from_film = .{ try .open(f, try n.of("sound.{d}.from_film.0", .{i}), between, film, true), try .open(f, try n.of("sound.{d}.from_film.2", .{i}), w, between, true) };
            b.table = try f.tensor(try n.of("sound.{d}.modulation", .{i}), &.{ 6, w });
            b.own_given = try .open(f, try n.of("blocks.{d}.self_attn.v_sound", .{i}), film, film, true);
            b.prompt_offered = try .open(f, try n.of("blocks.{d}.cross_attn.k_sound", .{i}), film, film, true);
            b.prompt_given = try .open(f, try n.of("blocks.{d}.cross_attn.v_sound", .{i}), film, film, true);
            (try f.tensor(try n.of("blocks.{d}.cross_attn.norm_k_sound.weight", .{i}), &.{film})).read(0, b.prompt_gain[0..film]);
            (try f.tensor(try n.of("blocks.{d}.norm3.weight", .{i}), &.{film})).read(0, b.norm_scale[0..film]);
            (try f.tensor(try n.of("blocks.{d}.norm3.bias", .{i}), &.{film})).read(0, b.norm_shift[0..film]);
        }
        const inner = (try f.shape("sound.in.0.weight"))[0];
        if (inner != self.in_scale.len) return weights.wrong("sound.in.0.weight has {d} rows", .{inner});
        self.in = .{ try .open(f, "sound.in.0", self.in_scale.len, sound.values, true), try .open(f, "sound.in.2", w, self.in_scale.len, true) };
        (try f.tensor("sound.in.1.weight", &.{self.in_scale.len})).read(0, &self.in_scale);
        (try f.tensor("sound.in.1.bias", &.{self.in_scale.len})).read(0, &self.in_shift);
        self.time_in = .{ try .open(f, "sound.time.0", w, time_width, true), try .open(f, "sound.time.2", w, w, true) };
        self.time_six = try .open(f, "sound.time_projection", 6 * w, w, true);
        const about = try f.shape("sound.about.weight");
        self.about_width = @intCast(about[about.len - 1]);
        self.about = try .open(f, "sound.about", w, self.about_width, true);
        try self.reader.open(f, w);
        self.last = try .open(f, "sound.head", sound.values, w, true);
        (try f.tensor("sound.head.modulation", &.{ 2, w })).read(0, self.last_table[0 .. 2 * w]);
        for (&self.turns, 0..) |*t, i| t.* = .twice(i, slow);
        for (&self.film_turns, 0..) |*t, i| t.* = .paired(i, film_slow);
    }

    /// The matrices of the sound are read from the file at every step:
    /// Windows is asked to have them in memory.
    pub fn soon(self: *const Tower) void {
        for (self.blocks[0..self.layers]) |*b| {
            for ([_]*const Dense{ &b.q, &b.k, &b.v, &b.out, &b.asked, &b.offered, &b.given, &b.said, &b.film_offered, &b.film_given, &b.up, &b.down, &b.to_film[0], &b.to_film[1], &b.from_film[0], &b.from_film[1], &b.own_given, &b.prompt_offered, &b.prompt_given }) |m| gen.device.Pages.soon(m.matrix.bytes);
        }
    }

    pub fn time(self: *const Tower, w: *Worker, t: f32, out: *Time) Error!void {
        if (out.t == t) return;
        const mark = w.used;
        defer w.used = mark;
        const n = self.width;
        const waves = try w.map(1, 1, time_width);
        for (0..time_width / 2) |i| {
            const angle = t * @exp(-@as(f32, @floatCast(@log(@as(f64, 10000)))) * @as(f32, @floatFromInt(i)) / (time_width / 2));
            waves.x[i] = @cos(angle);
            waves.x[time_width / 2 + i] = @sin(angle);
        }
        const a = try w.map(1, 1, n);
        try self.time_in[0].apply(w, waves, a);
        try w.bend(a.x, .silu);
        const b = try w.map(1, 1, n);
        try self.time_in[1].apply(w, a, b);
        @memcpy(out.embedded[0..n], b.x);
        try w.bend(b.x, .silu);
        try self.time_six.apply(w, b, .{ .h = 1, .w = 1, .c = 6 * n, .x = out.six[0 .. 6 * n] });
        out.t = t;
    }

    /// Numbers for `ready` in each of a pass's two lists.
    pub fn passFloats(self: *const Tower, count: usize) usize {
        return self.layers * count * self.width;
    }
    /// Memory a worker needs beside that.
    pub const work_bytes = 256 << 20;

    /// What the sound listens to: `about` as UMT5 read it, [tokens][its
    /// width], and the pieces of what is said. For the pass that is `alone`
    /// only how many there are counts.
    pub fn ready(self: *const Tower, w: *Worker, about: []const f32, said: []const u32, pass: *Pass) Error!void {
        const mark = w.used;
        defer w.used = mark;
        const n = self.width;
        const first = about.len / self.about_width;
        std.debug.assert(first <= max_about and said.len <= lyrics.max_pieces);
        pass.count = first + said.len;
        const x = try w.map(1, pass.count, n);
        const in = try w.map(1, first, self.about_width);
        if (pass.alone) @memset(in.x, 0) else @memcpy(in.x, about);
        try self.about.apply(w, in, .{ .h = 1, .w = first, .c = n, .x = x.x[0 .. first * n] });
        const none: [lyrics.max_pieces]u32 = @splat(0);
        try self.reader.read(w, if (pass.alone) none[0..said.len] else said, .{ .h = 1, .w = said.len, .c = n, .x = x.x[first * n ..] });
        w.show("sound.context", x);
        for (self.blocks[0..self.layers], 0..) |*b, i| {
            const k = self.listed(pass.offered, pass, i);
            try b.offered.apply(w, x, k);
            for (0..k.w) |j| self.turns[j].apply(k.at(0, j));
            try b.given.apply(w, x, self.listed(pass.given, pass, i));
            try w.told();
        }
    }
    fn listed(self: *const Tower, all: []f32, pass: *const Pass, i: usize) Map {
        const n = pass.count * self.width;
        return .{ .h = 1, .w = pass.count, .c = self.width, .x = all[i * n ..][0..n] };
    }
};

/// The sound in one look of the model at the clip. The film's layers call
/// `before` and `after` around their work; see transformer.sig.
pub const Turned = struct {
    tower: *const Tower,
    pass: *const Pass,
    w: *Worker,
    now: *const Time,
    /// [frame][high][channel]
    latents: []const f32,
    out: []f32,

    frames: usize = 0,
    x: Map = undefined,
    /// What the film takes from the sound in a layer, [frame][film's width].
    own: Map = undefined,
    offered: Map = undefined,
    given: Map = undefined,

    /// Before the first layer. Everything is given back with `done`, or by
    /// setting `w.used` back.
    pub fn begin(self: *Turned) Error!void {
        const t = self.tower;
        const w = self.w;
        self.frames = self.latents.len / sound.values;
        const n = self.frames;
        std.debug.assert(n <= max_frames and self.out.len == self.latents.len);
        self.x = try w.map(1, n, t.width);
        self.own = try w.map(1, n, t.film);
        self.offered = try w.map(1, n, t.film);
        self.given = try w.map(1, n, t.film);
        const mark = w.used;
        defer w.used = mark;
        // The matrix goes over the channels first, then over the height.
        const in = try w.map(1, n, sound.values);
        for (0..n) |f| for (0..sound.high) |p| for (0..sound.channels) |c| {
            in.at(0, f)[c * sound.high + p] = self.latents[(f * sound.high + p) * sound.channels + c];
        };
        const a = try w.map(1, n, t.in_scale.len);
        try t.in[0].apply(w, in, a);
        grouped(a, &t.in_scale, &t.in_shift);
        try t.in[1].apply(w, a, self.x);
        w.show("sound.in", self.x);
    }

    /// The sound looks at itself, and what the film is to hear in layer `i`
    /// is made of it. `six`: the film's shifts, scales (one is added to them
    /// already) and gates in this layer.
    pub fn before(self: *Turned, i: usize, six: []const f32) Error!void {
        const t = self.tower;
        const w = self.w;
        const b = &t.blocks[i];
        const mark = w.used;
        defer w.used = mark;
        const n = self.frames;
        const c = t.width;
        const film = t.film;
        const table = try self.rows(b);
        {
            const inside = w.used;
            defer w.used = inside;
            const in = try w.map(1, n, c);
            @memcpy(in.x, self.x.x);
            here.rms(in, epsilon, null);
            here.moved(in, table[0..c], table[c..][0..c]);
            const y = try w.map(1, n, c);
            try self.itself(b, in, y);
            here.joined(self.x, y, table[2 * c ..][0..c]);
        }
        const heard = try w.map(1, n, film);
        try through(w, &b.to_film, self.x, heard);
        const same = try w.map(1, n, film);
        @memcpy(same.x, heard.x);
        here.evened(same, epsilon);
        for (0..n) |f| for (same.at(0, f), six[0..film], six[film..][0..film]) |*v, shift, scale| {
            v.* = v.* * scale + shift;
        };
        try b.own_given.apply(w, same, self.own);
        if (self.pass.alone) {
            @memset(heard.x, 0);
        } else {
            here.evened(heard, epsilon);
            for (0..n) |f| for (heard.at(0, f), b.norm_scale[0..film], b.norm_shift[0..film]) |*v, scale, shift| {
                v.* = v.* * scale + shift;
            };
        }
        try b.prompt_offered.apply(w, heard, self.offered);
        here.rms(self.offered, epsilon, b.prompt_gain[0..film]);
        for (0..n) |f| t.film_turns[f].apply(self.offered.at(0, f));
        try b.prompt_given.apply(w, heard, self.given);
    }

    /// `seen`[frame][film's width]: the mean of the film's tokens in each
    /// frame, as layer `i` has them before its look at the prompt.
    pub fn after(self: *Turned, i: usize, seen: Map) Error!void {
        const t = self.tower;
        const w = self.w;
        const b = &t.blocks[i];
        const mark = w.used;
        defer w.used = mark;
        const n = self.frames;
        const c = t.width;
        {
            const inside = w.used;
            defer w.used = inside;
            const film = try w.map(1, n, c);
            if (self.pass.alone) @memset(film.x, 0) else try through(w, &b.from_film, seen, film);
            const context = self.pass.count;
            const k = try w.map(1, context + n, c);
            const v = try w.map(1, context + n, c);
            @memcpy(k.x[0 .. context * c], t.listed(self.pass.offered, self.pass, i).x);
            @memcpy(v.x[0 .. context * c], t.listed(self.pass.given, self.pass, i).x);
            const k_film: Map = .{ .h = 1, .w = n, .c = c, .x = k.x[context * c ..] };
            try b.film_offered.apply(w, film, k_film);
            for (0..n) |f| t.turns[f].apply(k_film.at(0, f));
            try b.film_given.apply(w, film, .{ .h = 1, .w = n, .c = c, .x = v.x[context * c ..] });
            const q = try w.map(1, n, c);
            try b.asked.apply(w, self.x, q);
            for (0..n) |f| t.turns[f].apply(q.at(0, f));
            const y = try w.map(1, n, c);
            try here.attend(w, q, k, v, lanes, y);
            try b.said.apply(w, y, q);
            here.joined(self.x, q, null);
        }
        const table = try self.rows(b);
        const in = try w.map(1, n, c);
        @memcpy(in.x, self.x.x);
        here.rms(in, epsilon, null);
        here.moved(in, table[3 * c ..][0..c], table[4 * c ..][0..c]);
        const wide = try w.map(1, n, t.hidden);
        try b.up.apply(w, in, wide);
        try w.bend(wide.x, .silu);
        const half = try w.map(1, n, t.hidden / 2);
        try beside(w, b, wide, half);
        try b.down.apply(w, half, in);
        here.joined(self.x, in, table[5 * c ..][0..c]);
    }

    /// The way from the sound to the noise, into `out`.
    pub fn done(self: *Turned) Error!void {
        const t = self.tower;
        const w = self.w;
        const mark = w.used;
        defer w.used = mark;
        const c = t.width;
        const table = try w.take(2 * c);
        for (0..2) |k| for (table[k * c ..][0..c], t.last_table[k * c ..][0..c], self.now.embedded[0..c]) |*to, a, e| {
            to.* = a + e;
        };
        here.rms(self.x, epsilon, null);
        here.moved(self.x, table[0..c], table[c..]);
        try t.last.apply(w, self.x, .{ .h = 1, .w = self.frames, .c = sound.values, .x = self.out });
        w.show("sound.out", .{ .h = 1, .w = self.frames, .c = sound.values, .x = self.out });
    }

    /// Shift, scale and gate for both parts of a layer.
    fn rows(self: *const Turned, b: *const Block) Error![]f32 {
        const all = try self.w.take(6 * self.tower.width);
        b.table.read(0, all);
        for (all, self.now.six[0..all.len]) |*v, s| v.* += s;
        return all;
    }

    /// Attention without shares: what is asked and offered is cut off below
    /// zero, and their products are the weights.
    fn itself(self: *const Turned, b: *const Block, in: Map, out: Map) Error!void {
        const w = self.w;
        const mark = w.used;
        defer w.used = mark;
        const n = in.w;
        const q = try w.map(1, n, in.c);
        const k = try w.map(1, n, in.c);
        const v = try w.map(1, n, in.c);
        const y = try w.map(1, n, in.c);
        try b.q.apply(w, in, q);
        try b.k.apply(w, in, k);
        try b.v.apply(w, in, v);
        for (0..n) |f| {
            self.tower.turns[f].apply(q.at(0, f));
            self.tower.turns[f].apply(k.at(0, f));
        }
        weighed(q, k, v, y);
        try b.out.apply(w, y, out);
    }
};

/// See `itself`; every head by itself.
fn weighed(q: Map, k: Map, v: Map, out: Map) void {
    for (q.x) |*x| x.* = @max(0, x.*);
    for (k.x) |*x| x.* = @max(0, x.*);
    for (0..q.w) |i| {
        var at: usize = 0;
        while (at < q.c) : (at += lanes) {
            const asked = q.at(0, i)[at..][0..lanes];
            const to = out.at(0, i)[at..][0..lanes];
            @memset(to, 0);
            var whole: f32 = 0;
            for (0..k.w) |j| {
                var weight: f32 = 0;
                for (asked, k.at(0, j)[at..][0..lanes]) |a, b| weight += a * b;
                whole += weight;
                plain.add(to, v.at(0, j)[at..][0..lanes], weight);
            }
            for (to) |*x| x.* /= whole + 1e-15;
        }
    }
}

/// Two matrices with a bend between them.
fn through(w: *Worker, both: *const [2]Dense, in: Map, out: Map) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const middle = try w.map(1, in.w, both[0].outputs);
    try both[0].apply(w, in, middle);
    try w.bend(middle.x, .silu);
    try both[1].apply(w, middle, out);
}

/// Each number with those of the frames beside; then the first half of a row
/// opens as far as the second says.
fn beside(w: *Worker, b: *const Block, in: Map, out: Map) Error!void {
    const mark = w.used;
    defer w.used = mark;
    const c = in.c;
    const three = try w.take(3 * c);
    const shift = try w.take(c);
    here.unfold(&b.near, 0, three);
    here.unfold(&b.near_bias, 0, shift);
    const row = try w.take(c);
    for (0..in.w) |f| {
        const x = in.at(0, f);
        for (row, shift, 0..) |*to, s, o| {
            const by = three[3 * o ..][0..3];
            to.* = s + by[1] * x[o] + (if (f == 0) 0 else by[0] * in.at(0, f - 1)[o]) + (if (f + 1 == in.w) 0 else by[2] * in.at(0, f + 1)[o]);
        }
        for (out.at(0, f), row[0 .. c / 2], row[c / 2 ..]) |*to, a, g| to.* = a * g / (1 + @exp(-g));
    }
}

/// Groups of 64 numbers, over all frames together: less their mean, by their
/// spread (PyTorch's GroupNorm with 32 groups).
fn grouped(m: Map, scale: []const f32, shift: []const f32) void {
    const groups = 32;
    const each = m.c / groups;
    for (0..groups) |g| {
        var sum: f64 = 0;
        for (0..m.w) |f| for (m.at(0, f)[g * each ..][0..each]) |v| {
            sum += v;
        };
        const n: f64 = @floatFromInt(m.w * each);
        const middle: f32 = @floatCast(sum / n);
        var off: f64 = 0;
        for (0..m.w) |f| for (m.at(0, f)[g * each ..][0..each]) |v| {
            off += @as(f64, v - middle) * (v - middle);
        };
        const by: f32 = @floatCast(1 / @sqrt(off / n + epsilon));
        for (0..m.w) |f| for (m.at(0, f)[g * each ..][0..each], scale[g * each ..][0..each], shift[g * each ..][0..each]) |*v, s, b| {
            v.* = (v.* - middle) * by * s + b;
        };
    }
}

test "groups are evened out over all frames" {
    var x: [2 * 64]f32 = undefined;
    // Two numbers a group; the first group is 1 3 | 5 7: mean 4, spread 5.
    for (&x, 0..) |*v, i| v.* = @floatFromInt(i % 3);
    x[0] = 1;
    x[1] = 3;
    x[64] = 5;
    x[65] = 7;
    const scale: [64]f32 = @splat(2);
    const shift: [64]f32 = @splat(1);
    grouped(.{ .h = 1, .w = 2, .c = 64, .x = &x }, &scale, &shift);
    for ([_]f32{ -3, -1, 1, 3 }, [_]usize{ 0, 1, 64, 65 }) |d, i| try std.testing.expectApproxEqAbs(d / @sqrt(5.0) * 2 + 1, x[i], 1e-5);
}

test "weights without shares" {
    var q: [lanes]f32 = @splat(0);
    var k: [2 * lanes]f32 = @splat(0);
    var v: [2 * lanes]f32 = @splat(1);
    q[0] = 2;
    q[1] = -5;
    k[0] = 1;
    k[1] = 9;
    k[lanes] = 3;
    @memset(v[lanes..], 5);
    var out: [lanes]f32 = undefined;
    weighed(.{ .h = 1, .w = 1, .c = lanes, .x = &q }, .{ .h = 1, .w = 2, .c = lanes, .x = &k }, .{ .h = 1, .w = 2, .c = lanes, .x = &v }, .{ .h = 1, .w = 1, .c = lanes, .x = &out });
    // Weights 2 and 6 of 8.
    try std.testing.expectApproxEqAbs(@as(f32, 4), out[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 4), out[lanes - 1], 1e-6);
}
