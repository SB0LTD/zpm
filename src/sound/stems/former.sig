//! The network that says which part of each wave of a picture belongs to
//! which instrument. Each band of waves becomes a row of numbers for every
//! moment; layers look along time and across the bands in turn; at the end
//! each band gets a factor, a complex number, for each of its waves.
//!
//! Two models have this form:
//!   .voice  Mel-Band RoFormer by Kimberley Jensen: 60 bands that overlap,
//!           one part, the voice. "Mel-Band RoFormer" (2310.01809). Details
//!           after github.com/lucidrains/BS-RoFormer (MIT License, Copyright
//!           (c) 2023 Phil Wang), which its trainer used.
//!   .four   Mini-BS-RoFormer 18M by HiDolen (MIT License): 62 bands side by
//!           side, four parts. "Band-Split RoPE Transformer" (2309.02612).
//! Written anew here from the papers, those descriptions and the files.
const std = @import("std");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const pth = @import("../pth.sig");
const waves = @import("waves.sig");
const nn = gen.nn;
const wrong = gen.weights.wrong;
const Name = gen.weights.Name;
const Hand = hand.Hand;
const Filter = hand.Filter;
const width = hand.width;
const kernels = @import("../voices/kernels.sig");
pub const Error = hand.Error;

pub const Model = enum { voice, four };
pub const Part = enum { vocals, drums, bass, other };

pub const Config = struct {
    file: []const u8,
    wide: u64,
    depth: usize,
    heads: u64,
    /// Queries that share a head of keys and values.
    share: u64,
    lanes: u64,
    hidden: u64,
    /// Samples from one moment to the next.
    hop: usize,
    /// In the order of the file.
    parts: []const Part,
    /// Rows behind the last moment and the last band that belong to no sound.
    extra: u64,
    /// Added to the mean of squares in a norm.
    epsilon: f32,
    /// The first matrix in the feed forward has a second half that gates.
    gated: bool,
    /// Heads have a gate, layers a norm at their end, matrices a bias.
    older: bool,

    pub fn of(m: Model) *const Config {
        return switch (m) {
            .voice => &.{ .file = "MelBandRoformer.ckpt", .wide = 384, .depth = 6, .heads = 8, .share = 1, .lanes = 64, .hidden = 1536, .hop = 441, .parts = &.{.vocals}, .extra = 0, .epsilon = 1e-24, .gated = false, .older = true },
            .four => &.{ .file = "model.safetensors", .wide = 256, .depth = 8, .heads = 8, .share = 2, .lanes = 32, .hidden = 768, .hop = 512, .parts = &.{ .bass, .drums, .other, .vocals }, .extra = 4, .epsilon = 1e-6, .gated = true, .older = false },
        };
    }
    fn queries(c: *const Config) u64 {
        return c.heads * c.lanes;
    }
    /// Queries, keys, values and gates of a row.
    fn line(c: *const Config) u64 {
        return c.queries() + 2 * c.queries() / c.share + (if (c.older) c.heads else 0);
    }
};

/// One of the two kinds of file.
pub const Source = union(enum) {
    safe: *const hand.File,
    torch: *const pth.File,

    /// The numbers of a tensor, 32 bits each.
    fn find(s: Source, name: []const u8, shape: []const u64) Error![]align(1) const f32 {
        const bytes = switch (s) {
            .safe => |f| blk: {
                const t = try f.tensor(name, shape);
                if (t.kind != .f32) return wrong("{s} is of kind {t}, wanted f32", .{ name, t.kind });
                break :blk t.bytes;
            },
            .torch => |f| blk: {
                const t = f.find(name) orelse return wrong("{s} is not in the file", .{name});
                if (t.kind != .f32 or !std.mem.eql(u64, t.shape[0..t.dims], shape)) return wrong("{s} is {t} with the shape {any}, wanted {any}", .{ name, t.kind, t.shape[0..t.dims], shape });
                break :blk t.bytes;
            },
        };
        return std.mem.bytesAsSlice(f32, bytes);
    }
};

/// Brings weights to the device, or only counts the memory they take there.
pub const Loader = struct {
    h: *const Hand,
    from: Source,
    /// Nothing is read or sent.
    count: bool = false,
    /// Told how many values are there.
    context: ?*anyopaque = null,
    say: ?*const fn (*anyopaque, u64) error{Cancelled}!void = null,
    values: u64 = 0,

    var some: [1 << 18]f32 = undefined;
    var halves: [1 << 18]f16 = undefined;

    fn make(l: *const Loader, in: u64, out: u64, biased: bool) Error!Filter {
        const kind = l.h.kind();
        const padded = std.mem.alignForward(u64, in, waves.Band.even_to);
        var f: Filter = .{ .w = try l.h.d.take(out * padded * width(kind)), .in = padded, .out = out, .kind = kind };
        if (biased) f.bias = try l.h.d.take(out * 4);
        return f;
    }
    /// The outputs of `f` from `first` on, out of a matrix [out][in]; behind
    /// its inputs come zeros. With `own` false a bias of 0.
    fn fill(l: *Loader, f: *const Filter, first: u64, out: u64, in: u64, comptime fmt: []const u8, args: anytype, own: bool) Error!void {
        if (l.count) return;
        var buf: Name = .{};
        const x = try l.from.find(try buf.of(fmt ++ ".weight", args), &.{ out, in });
        const wide: usize = @intCast(f.in);
        const inputs: usize = @intCast(in);
        const most = some.len / wide;
        var row: usize = 0;
        while (row < out) : (row += most) {
            const n: usize = @min(most, @as(usize, @intCast(out)) - row);
            for (0..n) |r| {
                @memcpy(some[r * wide ..][0..inputs], x[(row + r) * inputs ..][0..inputs]);
                @memset(some[r * wide + inputs ..][0 .. wide - inputs], 0);
            }
            const to = f.w + (first + row) * wide * width(f.kind);
            if (f.kind == .f32) {
                try l.h.s.send(to, some[0 .. n * wide]);
            } else {
                for (some[0 .. n * wide], halves[0 .. n * wide]) |v, *y| y.* = @floatCast(v);
                try l.h.d.put(to, std.mem.sliceAsBytes(halves[0 .. n * wide]));
            }
        }
        if (f.bias != 0) {
            const b = some[0..@intCast(out)];
            if (own) @memcpy(b, try l.from.find(try buf.of(fmt ++ ".bias", args), &.{out})) else @memset(b, 0);
            try l.h.s.send(f.bias + first * 4, b);
        }
        gen.device.Pages.done(std.mem.sliceAsBytes(x));
        l.values += out * in;
        // (asks whether to stop)
        try l.h.d.breathe();
        if (l.say) |f_| try f_(l.context.?, l.values);
    }
    fn matrix(l: *Loader, in: u64, out: u64, comptime fmt: []const u8, args: anytype, biased: bool) Error!Filter {
        const f = try l.make(in, out, biased);
        try l.fill(&f, 0, out, in, fmt, args, biased);
        return f;
    }
    fn vector(l: *Loader, shape: []const u64, comptime fmt: []const u8, args: anytype) Error!u64 {
        var n: usize = 1;
        for (shape) |x| n *= @intCast(x);
        const to = try l.h.d.take(n * 4);
        if (l.count) return to;
        var buf: Name = .{};
        @memcpy(some[0..n], try l.from.find(try buf.of(fmt, args), shape));
        try l.h.s.send(to, some[0..n]);
        return to;
    }
    /// The same, to stay on this side.
    fn keep(l: *Loader, out: []f32, comptime fmt: []const u8, args: anytype) Error!void {
        if (l.count) return;
        var buf: Name = .{};
        @memcpy(out, try l.from.find(try buf.of(fmt, args), &.{out.len}));
    }
};

/// Attention and feed forward along one direction.
const Layer = struct {
    before: u64 = 0,
    ask: Filter = .{},
    mix: Filter = .{},
    between: u64 = 0,
    up: Filter = .{},
    down: Filter = .{},
    /// 0: none.
    after: u64 = 0,
};

pub const max_depth = 8;
/// Tokens of the longest line: the moments of 16 seconds (1601 in the first
/// model, 1379 in the second) and what is behind them.
pub const max_tokens = 1604;
/// Rows that go through a layer together. More are not faster, and take
/// more memory.
const rows_at_once = 8192;

/// Memory for the numbers on the way, beside the weights and the two pictures
/// of all rows: what a layer takes for `rows_at_once` of them, 150 MB on the
/// card and 300 on the processor however long the piece is, and some to
/// spare. stems_check prints how much was in use.
const work_card = 280 << 20;
const work_processor = 500 << 20;

pub const Former = struct {
    c: *const Config = undefined,
    bands: waves.Bands = .{},
    /// Of each value of a row before the first matrix.
    gains: [8192]f32 = undefined,
    first: [waves.max_bands]Filter = undefined,
    layers: [max_depth][2]Layer = undefined,
    /// How fast the lanes turn along time and across the bands.
    speeds: [2][32]f32 = undefined,
    corner: u64 = 0,
    last: u64 = 0,
    /// .voice: three matrices for each band. .four: one for all parts.
    masks: [waves.max_bands][3]Filter = undefined,

    pub fn load(self: *Former, l: *Loader, model: Model) Error!void {
        const c = Config.of(model);
        self.c = c;
        self.bands = if (model == .voice) waves.overlapping() else waves.sideBySide();
        const w = c.wide;
        for (self.bands.slice(), 0..) |b, i| {
            const in = b.values();
            const gain = self.gains[b.at..][0..in];
            if (c.older) {
                try l.keep(gain, "band_split.to_features.{d}.0.gamma", .{i});
                self.first[i] = try l.matrix(in, w, "band_split.to_features.{d}.1", .{i}, true);
            } else {
                try l.keep(gain, "model.band_split.to_features.{d}.0.weight", .{i});
                self.first[i] = try l.matrix(in, w, "model.band_split.to_features.{d}.1", .{i}, true);
            }
        }
        for (self.layers[0..c.depth], 0..) |*both, i| for (both, 0..) |*y, way| {
            const q = c.queries();
            const k = q / c.share;
            y.* = .{};
            if (c.older) {
                const at = "layers.{d}.{d}.layers.0.";
                y.before = try l.vector(&.{w}, at ++ "0.norm.gamma", .{ i, way });
                y.ask = try l.make(w, c.line(), true);
                try l.fill(&y.ask, 0, 3 * q, w, at ++ "0.to_qkv", .{ i, way }, false);
                try l.fill(&y.ask, 3 * q, c.heads, w, at ++ "0.to_gates", .{ i, way }, true);
                y.mix = try l.matrix(q, w, at ++ "0.to_out.0", .{ i, way }, false);
                y.between = try l.vector(&.{w}, at ++ "1.net.0.gamma", .{ i, way });
                y.up = try l.matrix(w, c.hidden, at ++ "1.net.1", .{ i, way }, true);
                y.down = try l.matrix(c.hidden, w, at ++ "1.net.4", .{ i, way }, true);
                y.after = try l.vector(&.{w}, "layers.{d}.{d}.norm.gamma", .{ i, way });
            } else {
                const at = "model.layers.{d}.{d}.layers.0.";
                y.before = try l.vector(&.{w}, at ++ "input_layernorm.weight", .{ i, way });
                y.ask = try l.make(w, c.line(), false);
                try l.fill(&y.ask, 0, q, w, at ++ "self_attn.q_proj", .{ i, way }, false);
                try l.fill(&y.ask, q, k, w, at ++ "self_attn.k_proj", .{ i, way }, false);
                try l.fill(&y.ask, q + k, k, w, at ++ "self_attn.v_proj", .{ i, way }, false);
                y.mix = try l.matrix(q, w, at ++ "self_attn.o_proj", .{ i, way }, false);
                y.between = try l.vector(&.{w}, at ++ "post_attention_layernorm.weight", .{ i, way });
                y.up = try l.make(w, 2 * c.hidden, false);
                try l.fill(&y.up, 0, c.hidden, w, at ++ "mlp.gate_proj", .{ i, way }, false);
                try l.fill(&y.up, c.hidden, c.hidden, w, at ++ "mlp.up_proj", .{ i, way }, false);
                y.down = try l.matrix(c.hidden, w, at ++ "mlp.down_proj", .{ i, way }, false);
            }
        };
        for (&self.speeds, 0..) |*s, way| {
            const own = s[0..@intCast(c.lanes / 2)];
            // (the same in every layer of the file)
            if (c.older) try l.keep(own, "layers.0.{d}.layers.0.0.rotary_embed.freqs", .{way}) else try l.keep(own, "model.rotary_emb.inv_freq", .{});
        }
        if (c.extra != 0) {
            self.corner = try l.vector(&.{ c.extra, c.extra, w }, "model.register_tokens", .{});
            self.last = try l.vector(&.{w}, "model.final_norm.weight", .{});
        }
        for (self.bands.slice(), 0..) |b, i| {
            const out = b.values();
            const m = &self.masks[i];
            if (c.older) {
                m[0] = try l.matrix(w, 4 * w, "mask_estimators.0.to_freqs.{d}.0.0", .{i}, true);
                m[1] = try l.matrix(4 * w, 4 * w, "mask_estimators.0.to_freqs.{d}.0.2", .{i}, true);
                m[2] = try l.matrix(4 * w, 2 * out, "mask_estimators.0.to_freqs.{d}.0.4", .{i}, true);
            } else {
                m[0] = try l.make(w, c.parts.len * out, true);
                for (0..c.parts.len) |part| try l.fill(&m[0], part * out, out, w, "mask_estimators.{d}.to_freq_mlps.{d}", .{ part, i }, true);
            }
        }
    }

    /// Memory `think` takes for so many moments: the two pictures grow with
    /// them (in the first model 18 MB a second), the rest stays the same.
    pub fn work(self: *const Former, moments: usize, on_card: bool) u64 {
        const lines = self.bands.n + self.c.extra;
        const pictures = 2 * lines * (moments + self.c.extra) * self.c.wide * 4;
        return pictures + @as(u64, if (on_card) work_card else work_processor);
    }
    /// Values `think` reads and gives for so many moments.
    pub fn reads(self: *const Former, moments: usize) usize {
        return self.bands.wide() * moments;
    }
    pub fn gives(self: *const Former, moments: usize) usize {
        return self.c.parts.len * self.bands.values() * moments;
    }
    /// The picture as `think` reads it: [band][moment][values, then zeros],
    /// each band of a moment to the same loudness.
    pub fn prepare(self: *const Former, pool: anytype, rows: []const waves.Row, out: []f32) void {
        const Job = struct {
            f: *const Former,
            rows: []const waves.Row,
            out: []f32,
            pub fn run(j: *const @This(), t: usize) void {
                for (j.f.bands.slice()) |b| {
                    const to = j.out[b.wide_at * j.rows.len + t * b.wide() ..][0..b.wide()];
                    const from: []const f32 = @as([*]const f32, @ptrCast(&j.rows[t][b.first]))[0..b.values()];
                    var sum: f32 = 0;
                    for (from) |x| sum += x * x;
                    const by = 1 / @sqrt(@max(1e-30, sum / @as(f32, @floatFromInt(from.len)) + j.f.c.epsilon));
                    for (to[0..from.len], from, j.f.gains[b.at..][0..from.len]) |*y, x, g| y.* = x * by * g;
                    @memset(to[from.len..], 0);
                }
            }
        };
        std.debug.assert(out.len == self.reads(rows.len));
        pool.each(rows.len, &Job{ .f = self, .rows = rows, .out = out });
    }
    /// Where the factors of a band's waves lie in what `think` gives:
    /// [moment][part][wave][left, right][real, imaginary].
    pub fn place(self: *const Former, b: waves.Band, moments: usize, t: usize, part: usize) usize {
        return self.c.parts.len * (b.at * moments + t * b.values()) + part * b.values();
    }

    /// `x` from `prepare`. With `halt` it stops after so many layers, and
    /// `out` gets the rows as they are there, [band][moment][channel] with
    /// what is behind both; that is for the check.
    pub fn think(self: *const Former, h: *const Hand, moments: usize, x: []const f32, halt: ?usize, out: []f32) Error!void {
        const d = h.d;
        const c = self.c;
        const kind = h.kind();
        const mark = d.used;
        defer d.used = mark;
        const w = c.wide;
        const lines = self.bands.n + c.extra;
        const tokens = moments + c.extra;
        std.debug.assert(tokens <= max_tokens and x.len == self.reads(moments));
        const all = lines * tokens * w;
        const rows = try d.take(all * 4);
        const other = try d.take(all * 4);
        const time_turns = try self.turning(h, 0, moments);
        const band_turns = try self.turning(h, 1, self.bands.n);
        {
            const inside = d.used;
            defer d.used = inside;
            const raw = try d.take(x.len * 4);
            try h.s.send(raw, x);
            var read = raw;
            if (kind != .f32) {
                read = try d.take(x.len * width(kind));
                try h.narrow(raw, x.len, read);
            }
            const to = if (c.extra == 0) rows else other;
            for (self.bands.slice(), 0..) |b, i| {
                try h.apply(&self.first[i], read + b.wide_at * moments * width(kind), moments, 0, to + i * moments * w * 4, 0);
            }
            if (c.extra != 0) try h.run(.placed, all, .{ .p = .{ other, self.corner, rows, 0, 0, 0 }, .n = .{ @intCast(w), @intCast(self.bands.n), @intCast(moments), @intCast(c.extra), 0, 0, 0, 0, 0, 0 } });
        }
        for (self.layers[0..halt orelse c.depth]) |*both| {
            try self.pass(h, &both[0], rows, lines, tokens, time_turns);
            try h.run(.swapped, all, .{ .p = .{ rows, other, 0, 0, 0, 0 }, .n = .{ @intCast(w), @intCast(lines), @intCast(tokens), 0, 0, 0, 0, 0, 0, 0 } });
            try self.pass(h, &both[1], other, tokens, lines, band_turns);
            try h.run(.swapped, all, .{ .p = .{ other, rows, 0, 0, 0, 0 }, .n = .{ @intCast(w), @intCast(tokens), @intCast(lines), 0, 0, 0, 0, 0, 0, 0 } });
            // (asks whether to stop)
            try d.breathe();
        }
        if (halt != null) return d.get(std.mem.sliceAsBytes(out[0..@intCast(all)]), rows);
        // (`other` is done with)
        const made = try d.take(self.gives(moments) * 4);
        for (self.bands.slice(), 0..) |b, i| {
            const inside = d.used;
            defer d.used = inside;
            const from = rows + i * tokens * w * 4;
            const to = made + self.place(b, moments, 0, 0) * 4;
            const m = &self.masks[i];
            const near = try d.take(moments * w * width(kind));
            if (c.older) {
                const hidden = 4 * w * moments;
                const a = try d.take(hidden * 4);
                const bent = try d.take(hidden * width(kind));
                const both = try d.take(moments * m[2].out * 4);
                try h.narrow(from, moments * w, near);
                try h.apply(&m[0], near, moments, 0, a, 0);
                try h.bend(a, .tanh, 0, 1, hidden, kind, bent);
                try h.apply(&m[1], bent, moments, 0, a, 0);
                try h.bend(a, .tanh, 0, 1, hidden, kind, bent);
                try h.apply(&m[2], bent, moments, 0, both, 0);
                try h.run(.joined, moments * b.values(), .{ .p = .{ both, to, 0, 0, 0, 0 }, .n = .{ @intCast(b.values()), nn.number(.f32), 0, 0, 0, 0, 0, 0, 0, 0 } });
            } else {
                try self.norm(h, from, moments, self.last, kind, near);
                try h.apply(&m[0], near, moments, 0, to, 0);
            }
        }
        return d.get(std.mem.sliceAsBytes(out[0..self.gives(moments)]), made);
    }

    /// Cosine and sine for each token and half of the lanes; the tokens
    /// behind the others do not turn.
    fn turning(self: *const Former, h: *const Hand, way: usize, n: usize) Error!u64 {
        const S = struct {
            var table: [max_tokens * 32][2]f32 = undefined;
        };
        const half: usize = @intCast(self.c.lanes / 2);
        const tokens: usize = n + @as(usize, @intCast(self.c.extra));
        const table = S.table[0 .. tokens * half];
        for (0..tokens) |t| for (self.speeds[way][0..half], table[t * half ..][0..half]) |speed, *y| {
            const angle = if (t < n) @as(f64, speed) * @as(f64, @floatFromInt(t)) else 0;
            y.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
        };
        const to = try h.d.take(table.len * 8);
        try h.d.put(to, std.mem.sliceAsBytes(table));
        return to;
    }

    /// Each row to a mean square of 1, times a gain for each channel.
    fn norm(self: *const Former, h: *const Hand, x: u64, rows: u64, gain: u64, to_kind: gen.device.Type, out: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const w = self.c.wide;
        const by = try d.take(rows * 4);
        try d.run(.row_rms, rows, .{ .p = .{ x, by, 0, 0, 0, 0 }, .n = .{ @intCast(w), 1, @intCast(w), 0, 0, 0, 0, 0, 0, 0 }, .f = .{ self.c.epsilon, 0 } });
        try d.run(.scaled, rows * w, .{ .p = .{ x, by, gain, 0, out, 0 }, .n = .{ @intCast(w), nn.number(to_kind), 0, 0, 0, 0, 0, 0, 0, 0 } });
    }

    /// x[lines][tokens][channel] through a layer, in place.
    fn pass(self: *const Former, h: *const Hand, y: *const Layer, x: u64, lines: u64, tokens: u64, turns: u64) Error!void {
        const some = @max(1, rows_at_once / tokens);
        var first: u64 = 0;
        while (first < lines) : (first += some) {
            const n = @min(some, lines - first);
            const here = x + first * tokens * self.c.wide * 4;
            try self.look(h, y, here, n, tokens, turns);
            try self.feed(h, y, here, n * tokens);
            if (y.after != 0) try self.norm(h, here, n * tokens, y.after, .f32, here);
        }
    }
    fn look(self: *const Former, h: *const Hand, y: *const Layer, x: u64, lines: u64, tokens: u64, turns: u64) Error!void {
        const d = h.d;
        const c = self.c;
        const kind = h.kind();
        const mark = d.used;
        defer d.used = mark;
        const rows = lines * tokens;
        const wide = kernels.wide;
        const q_all = c.queries();
        const k_all = q_all / c.share;
        const k_heads = c.heads / c.share;
        const read = try d.take(rows * c.wide * width(kind));
        try self.norm(h, x, rows, y.before, kind, read);
        const z = try d.take(rows * c.line() * 4);
        try h.apply(&y.ask, read, rows, 0, z, 0);
        const q = try d.take(lines * c.heads * tokens * wide * width(kind));
        const k = try d.take(lines * k_heads * tokens * wide * width(kind));
        const v = try d.take(lines * k_heads * tokens * wide * width(kind));
        // The attention divides by the root of its lanes, of which there are
        // more here, empty ones.
        const by = @sqrt(@as(f32, @floatFromInt(wide)) / @as(f32, @floatFromInt(c.lanes)));
        try self.sort(h, z, turns, q, c.heads, lines, tokens, 0, by);
        try self.sort(h, z, turns, k, k_heads, lines, tokens, q_all, 1);
        try self.sort(h, z, 0, v, k_heads, lines, tokens, q_all + k_all, 1);
        const mixed = try d.take(rows * c.heads * wide * 4);
        try (nn.Attention{ .q = q, .k = k, .v = v, .heads = lines * c.heads, .share = c.share, .lanes = wide, .queries = tokens, .keys = tokens, .room = 32 << 20 }).run(d, mixed);
        const near = try d.take(rows * q_all * width(kind));
        try h.run(.merged, rows * q_all, .{
            .p = .{ mixed, if (c.older) z else 0, near, 0, 0, 0 },
            .n = .{ @intCast(c.lanes), @intCast(c.heads), @intCast(tokens), @intCast(lines), nn.number(kind), @intCast(q_all + 2 * k_all), @intCast(c.line()), 0, 0, 0 },
        });
        const more = try d.take(rows * c.wide * 4);
        try h.apply(&y.mix, near, rows, 0, more, 0);
        try h.s.add(x, more, rows * c.wide);
    }
    fn sort(self: *const Former, h: *const Hand, z: u64, turns: u64, out: u64, heads: u64, lines: u64, tokens: u64, first: u64, by: f32) Error!void {
        const c = self.c;
        return h.run(.heads, lines * heads * tokens * kernels.wide, .{
            .p = .{ z, turns, out, 0, 0, 0 },
            .n = .{ @intCast(c.lanes), @intCast(heads), @intCast(tokens), nn.number(h.kind()), @intCast(first), @intCast(c.line()), @intFromBool(c.older), 0, 0, 0 },
            .f = .{ by, 0 },
        });
    }
    fn feed(self: *const Former, h: *const Hand, y: *const Layer, x: u64, rows: u64) Error!void {
        const d = h.d;
        const c = self.c;
        const kind = h.kind();
        const mark = d.used;
        defer d.used = mark;
        const read = try d.take(rows * c.wide * width(kind));
        try self.norm(h, x, rows, y.between, kind, read);
        const z = try d.take(rows * y.up.out * 4);
        try h.apply(&y.up, read, rows, 0, z, 0);
        const near = try d.take(rows * c.hidden * width(kind));
        if (c.gated) {
            try h.run(.joined, rows * c.hidden, .{ .p = .{ z, near, 0, 0, 0, 0 }, .n = .{ @intCast(c.hidden), nn.number(kind), 1, 0, 0, 0, 0, 0, 0, 0 } });
        } else try h.bend(z, .gelu, 0, 1, rows * c.hidden, kind, near);
        const more = try d.take(rows * c.wide * 4);
        try h.apply(&y.down, near, rows, 0, more, 0);
        try h.s.add(x, more, rows * c.wide);
    }
};

test "stems: memory for eight seconds, and for sixteen" {
    const t = std.testing;
    const S = struct {
        var f: Former = .{};
    };
    S.f.c = Config.of(.voice);
    S.f.bands = waves.overlapping();
    const eight = S.f.work(801, true);
    const sixteen = S.f.work(1601, true);
    // 60 bands x 800 moments x 384 numbers of 4 bytes, twice.
    try t.expectEqual(@as(u64, 147_456_000), sixteen - eight);
    try t.expectEqual(@as(u64, 420), eight >> 20);
    for (std.enums.values(Model)) |m| {
        const c = Config.of(m);
        try t.expect(waves.rowsOf(16 * 44_100, c.hop) + c.extra <= max_tokens);
    }
}
