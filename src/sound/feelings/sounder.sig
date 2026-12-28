//! Codes of ZONOS3-Mini to sound of 44,100 samples a second, on the processor:
//! ZAC-1's decoder. Each row of ten codes becomes 1024 numbers; layers that
//! look back at the last seconds alone, each behind a step to twice as many
//! rows, bring them to 240 rows a second; two inverse Fourier transforms of
//! different lengths make 44,160 samples a second of those, and a filter
//! brings them to 44,100.
//!
//! Nothing looks ahead further than a few milliseconds.
//!
//! Written anew after src/zonos3/codec/{hybrid10_dual_encoding,
//! istft_head_a_20261002} of https://github.com/Zyphra/ZONOS3-Mini (MIT
//! License, Copyright (c) 2026 Zyphra, Inc.), which follow
//! MOSS-Audio-Tokenizer-v2 (Apache-2.0, OpenMOSS) and Vocos (MIT License,
//! Copyright (c) 2023 Charactr Inc.); names as in Zyphra/ZAC-1's
//! zac-1-decoder-keep2_plain.safetensors (Apache-2.0).
const std = @import("std");
const gen = @import("image_gen");
const numbers = @import("numbers.sig");
const thinker = @import("thinker.sig");
const Pool = @import("task_pool").Pool;
const Device = gen.device.Device;
const Dense = numbers.Dense;
const weights = gen.weights;
const plain = numbers.plain;

pub const rate = 44_100;
/// Samples of a row of codes.
pub const frame = 2940;
/// Rows of codes that are made to sound at once.
pub const max_frames = 900;

const books = thinker.books;
/// The first book tells what is said, the others how it sounds.
const said_wide = 768;
const said_hidden = 2048;
const latent = 1024;
const small = 8;
const times = 16;
const hop = 184;
const head_wide = 768;
const head_blocks = 8;
const short = 4 * hop;
const long = 12 * hop;
const fir = 127;
const from_step = 736;
const to_step = 735;
const kernel = 770;
const kernel_side = 17;
const lanes = 64;

pub const File = weights.SafetensorsOf(320);

const Next = struct {
    /// [width][7]
    near: []const f32,
    near_shift: []const f32,
    gain: []const f32,
    shift: []const f32,
    up: Dense,
    down: Dense,
};
const Layer = struct {
    gain: [2][]const f32,
    shift: [2][]const f32,
    scale: [2][]const f32,
    qkv: Dense,
    out: Dense,
    up: Dense,
    down: Dense,
};
const Stage = struct { into: Dense, layer: [2]Layer, out: ?Dense, wide: usize, reach: usize };
const shapes = [_]struct { name: usize, in: usize, wide: usize, hidden: usize, reach: usize, out: usize }{
    .{ .name = 0, .in = 1024, .wide = 1280, .hidden = 5120, .reach = 150, .out = 1280 },
    .{ .name = 2, .in = 640, .wide = 768, .hidden = 3072, .reach = 300, .out = 768 },
    .{ .name = 4, .in = 384, .wide = 768, .hidden = 3072, .reach = 480, .out = 768 },
    .{ .name = 6, .in = 384, .wide = 768, .hidden = 3072, .reach = 480, .out = 768 },
    .{ .name = 8, .in = 384, .wide = 768, .hidden = 3072, .reach = 480, .out = 0 },
};
const most_wide = 1280;
const most_reach = 480;
const rows = max_frames * times;

const Binder = struct {
    file: *const File,
    room: weights.Name = .{},

    fn line(b: *Binder, comptime name: []const u8, x: anytype, shape: []const u64) weights.Error![]const f32 {
        return plain(try b.file.tensor(try b.room.of("codec." ++ name, x), shape));
    }
    fn dense(b: *Binder, comptime name: []const u8, x: anytype, outputs: usize, inputs: usize, shifted: bool) weights.Error!Dense {
        return .{
            .w = try b.line(name ++ ".weight", x, &.{ outputs, inputs }),
            .shift = if (shifted) try b.line(name ++ ".bias", x, &.{outputs}) else &.{},
            .outputs = outputs,
            .inputs = inputs,
        };
    }
    fn next(b: *Binder, comptime name: []const u8, x: anytype, wide: usize) weights.Error!Next {
        return .{
            .near = try b.line(name ++ ".dwconv.weight", x, &.{ wide, 1, 7 }),
            .near_shift = try b.line(name ++ ".dwconv.bias", x, &.{wide}),
            .gain = try b.line(name ++ ".norm.weight", x, &.{wide}),
            .shift = try b.line(name ++ ".norm.bias", x, &.{wide}),
            .up = try b.dense(name ++ ".pwconv1", x, said_hidden, wide, true),
            .down = try b.dense(name ++ ".pwconv2", x, wide, said_hidden, true),
        };
    }
    /// A matrix kept as directions and lengths, put together in `to`.
    fn lengthened(b: *Binder, comptime name: []const u8, x: anytype, outputs: usize, inputs: usize, to: []f32) weights.Error!Dense {
        const g = try b.line(name ++ ".weight_g", x, &.{ outputs, 1, 1 });
        const v = try b.line(name ++ ".weight_v", x, &.{ outputs, inputs, 1 });
        const shift = try b.line(name ++ ".bias", x, &.{outputs});
        for (0..outputs) |o| {
            const from = v[o * inputs ..][0..inputs];
            const by = g[o] / @max(1e-12, @sqrt(numbers.dot(from, from)));
            for (to[o * inputs ..][0..inputs], from) |*y, w| y.* = w * by;
        }
        return .{ .w = to[0 .. outputs * inputs], .shift = shift, .outputs = outputs, .inputs = inputs };
    }
};

/// Real numbers from half a spectrum, windowed: `n` samples from n / 2 + 1
/// sizes and angles, by factors of n one after the other.
pub fn Back(comptime n: usize) type {
    return struct {
        const Complex = [2]f32;
        var turns: [n]Complex = undefined;
        pub var hann: [n]f32 = undefined;
        var made = false;

        pub fn init() void {
            if (made) return;
            for (&turns, &hann, 0..) |*t, *w, k| {
                const angle = std.math.tau * @as(f64, @floatFromInt(k)) / n;
                w.* = @floatCast(0.5 - 0.5 * @cos(angle));
                t.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
            }
            made = true;
        }
        /// The sum over k of c[k] e^(2 pi i j k / n) over n, for a spectrum
        /// whose other half mirrors this one.
        pub fn real(half: *const [n / 2 + 1]Complex, out: *[n]f32) void {
            var whole: [n]Complex = undefined;
            for (half, 0..) |c, k| {
                // The first and the middle one have no angle of their own.
                whole[k] = if (k == 0 or k == n / 2) .{ c[0], 0 } else c;
                if (k != 0 and k != n / 2) whole[n - k] = .{ c[0], -c[1] };
            }
            var y: [n]Complex = undefined;
            go(n, &whole, 1, &y);
            for (out, y) |*x, c| x.* = c[0] / n;
        }
        fn go(comptime m: usize, x: [*]const Complex, step: usize, out: *[m]Complex) void {
            if (m == 1) {
                out[0] = x[0];
                return;
            }
            const r = comptime blk: {
                var f: usize = 2;
                while (m % f != 0) f += 1;
                break :blk f;
            };
            const part = m / r;
            for (0..r) |i| go(part, x + i * step, step * r, out[i * part ..][0..part]);
            for (0..part) |k| {
                var t: [r]Complex = undefined;
                for (&t, 0..) |*v, i| v.* = mul(out[i * part + k], turns[i * k * step]);
                for (0..r) |j| {
                    var sum = t[0];
                    for (1..r) |i| {
                        const v = mul(t[i], turns[((i * j) % r) * (n / r)]);
                        sum[0] += v[0];
                        sum[1] += v[1];
                    }
                    out[j * part + k] = sum;
                }
            }
        }
        inline fn mul(a: Complex, b: Complex) Complex {
            return .{ a[0] * b[0] - a[1] * b[1], a[0] * b[1] + a[1] * b[0] };
        }
    };
}

/// Its room to work, for `max_frames` rows of codes.
const Room = struct {
    // (the first stage is wider, but has a sixteenth of the rows)
    x: [rows * head_wide]f32,
    y: [rows * head_wide]f32,
    hidden: [rows * 3072]f32,
    keys: [rows * head_wide]f32,
    spectrum: [rows * (long + 2)]f32,
    turns: [rows][lanes / 2][2]f32,
    waves: [2][rows * hop]f32,
    mixed: [rows * hop + kernel]f32,
};
/// Bytes that `open` wants, about 460 MB; only what a sentence needs is
/// touched.
pub const room_bytes = std.mem.alignForward(usize, @sizeOf(Room), 4096);

/// What it was taught, with its room: 4 MB, keep it static.
pub const Sounder = struct {
    device: Device,
    said_book: []const f32,
    said_out: Dense,
    said_next: [4]Next,
    said_last: Dense,
    other_book: [books - 1][]const f32,
    other_out: [books - 1]Dense,
    stage: [shapes.len]Stage,
    head: [head_blocks]Next,
    head_gain: []const f32,
    head_shift: []const f32,
    head_out: [2]Dense,
    mixer: []const f32,
    external: []const f32,

    // Matrices that lie in the file as directions and lengths.
    made: [said_wide * small + latent * said_wide + (books - 1) * latent * small]f32,
    room: *Room,
    /// Places whose angles are known.
    turned: usize,

    pub fn open(self: *Sounder, file: *const File, pool: *Pool, memory: []align(4096) u8) weights.Error!void {
        std.debug.assert(memory.len >= room_bytes);
        self.room = @ptrCast(memory.ptr);
        self.device = Device.onProcessor(pool, &.{});
        self.turned = 0;
        var b: Binder = .{ .file = file };
        var left: []f32 = &self.made;
        const first = "quantizer.semantic_quantizer.quantizers.0.";
        self.said_book = try b.line(first ++ "codebook.weight", .{}, &.{ thinker.codes, small });
        self.said_out = try b.lengthened(first ++ "out_proj", .{}, said_wide, small, left);
        left = left[said_wide * small ..];
        for (&self.said_next, 0..) |*n, i| n.* = try b.next("semantic_head.{d}", .{i}, said_wide);
        self.said_last = try b.lengthened("semantic_head.4", .{}, latent, said_wide, left);
        left = left[latent * said_wide ..];
        for (&self.other_book, &self.other_out, 0..) |*table, *out, i| {
            table.* = try b.line("quantizer.quantizer.quantizers.{d}.codebook.weight", .{i}, &.{ thinker.codes, small });
            out.* = try b.lengthened("quantizer.quantizer.quantizers.{d}.out_proj", .{i}, latent, small, left);
            left = left[latent * small ..];
        }
        for (&self.stage, shapes) |*s, shape| {
            s.* = .{
                .into = try b.dense("stages.{d}.input_proj", .{shape.name}, shape.wide, shape.in, false),
                .layer = undefined,
                .out = if (shape.out == 0) null else try b.dense("stages.{d}.output_proj", .{shape.name}, shape.out, shape.wide, false),
                .wide = shape.wide,
                .reach = shape.reach,
            };
            for (&s.layer, 0..) |*l, i| {
                const x = .{ shape.name, i };
                const wide = [_]u64{shape.wide};
                l.* = .{
                    .gain = .{ try b.line("stages.{d}.layers.{d}.norm1.weight", x, &wide), try b.line("stages.{d}.layers.{d}.norm2.weight", x, &wide) },
                    .shift = .{ try b.line("stages.{d}.layers.{d}.norm1.bias", x, &wide), try b.line("stages.{d}.layers.{d}.norm2.bias", x, &wide) },
                    .scale = .{ try b.line("stages.{d}.layers.{d}.attention_scale", x, &wide), try b.line("stages.{d}.layers.{d}.ffn_scale", x, &wide) },
                    .qkv = try b.dense("stages.{d}.layers.{d}.qkv", x, 3 * shape.wide, shape.wide, false),
                    .out = try b.dense("stages.{d}.layers.{d}.attention_out", x, shape.wide, shape.wide, false),
                    .up = try b.dense("stages.{d}.layers.{d}.ffn.0", x, shape.hidden, shape.wide, false),
                    .down = try b.dense("stages.{d}.layers.{d}.ffn.3", x, shape.wide, shape.hidden, false),
                };
            }
        }
        for (&self.head, 0..) |*n, i| n.* = try b.next("head.blocks.{d}", .{i}, head_wide);
        self.head_gain = try b.line("head.norm.weight", .{}, &.{head_wide});
        self.head_shift = try b.line("head.norm.bias", .{}, &.{head_wide});
        self.head_out = .{ try b.dense("head.outs.0", .{}, short + 2, head_wide, true), try b.dense("head.outs.1", .{}, long + 2, head_wide, true) };
        self.mixer = try b.line("head.mixer.weight", .{}, &.{ 1, 2, fir });
        self.external = try b.line("to_external.kernel", .{}, &.{ to_step, 1, kernel });
        Back(short).init();
        Back(long).init();
    }

    /// Rows of codes, all below 4096, to `frame` samples each. Asked between
    /// the stages whether to stop.
    pub fn play(self: *Sounder, codes: []const [books]u16, stop: ?gen.device.Stop, out: []f32) gen.device.Error![]f32 {
        const n = codes.len;
        std.debug.assert(n != 0 and n <= max_frames and out.len >= n * frame);
        const d = &self.device;
        const pool = d.pool;
        try self.numbersOf(codes);
        // Rows, and how many numbers each has.
        var count = n;
        var width: usize = latent;
        for (&self.stage, 0..) |*s, i| {
            if (stop) |x| if (x.now()) return error.Cancelled;
            if (i != 0) {
                self.twice(count, width);
                count *= 2;
                width /= 2;
            }
            try s.into.apply(d, self.room.x[0 .. count * width], self.room.y[0 .. count * s.wide]);
            width = s.wide;
            @memcpy(self.room.x[0 .. count * width], self.room.y[0 .. count * width]);
            for (&s.layer) |*l| try self.look(l, s, count);
            if (s.out) |*o| {
                try o.apply(d, self.room.x[0 .. count * width], self.room.y[0 .. count * o.outputs]);
                width = o.outputs;
                @memcpy(self.room.x[0 .. count * width], self.room.y[0 .. count * width]);
            }
        }
        if (stop) |x| if (x.now()) return error.Cancelled;
        for (&self.head) |*h| try self.near(h, count, head_wide);
        numbers.layerNorm(pool, self.room.x[0 .. count * head_wide], head_wide, self.head_gain, self.head_shift, 1e-6);
        try self.laid(short, 0, count);
        try self.laid(long, 1, count);
        return self.finish(count * hop, out[0 .. n * frame]);
    }

    /// Codes to rows of 1024 numbers in `x`.
    fn numbersOf(self: *Sounder, codes: []const [books]u16) gen.device.Error!void {
        const n = codes.len;
        const d = &self.device;
        const picked = self.room.hidden[0 .. n * small];
        for (codes, 0..) |*c, i| @memcpy(picked[i * small ..][0..small], self.said_book[@as(usize, c[0]) * small ..][0..small]);
        try self.said_out.apply(d, picked, self.room.x[0 .. n * said_wide]);
        for (&self.said_next) |*b| try self.near(b, n, said_wide);
        try self.said_last.apply(d, self.room.x[0 .. n * said_wide], self.room.y[0 .. n * latent]);
        @memcpy(self.room.x[0 .. n * latent], self.room.y[0 .. n * latent]);
        for (self.other_book, &self.other_out, 1..) |table, *o, b| {
            for (codes, 0..) |*c, i| @memcpy(picked[i * small ..][0..small], table[@as(usize, c[b]) * small ..][0..small]);
            try o.apply(d, picked, self.room.y[0 .. n * latent]);
            for (self.room.x[0 .. n * latent], self.room.y[0 .. n * latent]) |*x, y| x.* += y;
        }
    }

    /// Each row becomes two: the numbers lie in turn for the first and the
    /// second.
    fn twice(self: *Sounder, count: usize, width: usize) void {
        const half = width / 2;
        for (0..count) |t| {
            const from = self.room.x[t * width ..][0..width];
            const to = self.room.y[t * width ..][0..width];
            for (0..half) |c| {
                to[c] = from[2 * c];
                to[half + c] = from[2 * c + 1];
            }
        }
        @memcpy(self.room.x[0 .. count * width], self.room.y[0 .. count * width]);
    }

    /// Seven rows up to this one, each number for itself, then a bend.
    fn near(self: *Sounder, b: *const Next, count: usize, width: usize) gen.device.Error!void {
        const d = &self.device;
        const Job = struct {
            s: *Sounder,
            b: *const Next,
            width: usize,
            pub fn run(j: *const @This(), t: usize) void {
                const to = j.s.room.y[t * j.width ..][0..j.width];
                @memcpy(to, j.b.near_shift);
                for (0..7) |k| {
                    if (t + k < 6) continue;
                    const from = j.s.room.x[(t + k - 6) * j.width ..][0..j.width];
                    for (to, from, 0..) |*y, x, c| y.* += x * j.b.near[c * 7 + k];
                }
            }
        };
        d.pool.each(count, &Job{ .s = self, .b = b, .width = width });
        const y = self.room.y[0 .. count * width];
        const more = self.room.hidden[0 .. count * said_hidden];
        numbers.layerNorm(d.pool, y, width, b.gain, b.shift, 1e-6);
        try b.up.apply(d, y, more);
        numbers.bend(d.pool, more, numbers.gelu);
        try b.down.apply(d, more, y);
        for (self.room.x[0 .. count * width], y) |*x, v| x.* += v;
    }

    /// Attention to the last `reach` rows, then the feed-forward part.
    fn look(self: *Sounder, l: *const Layer, s: *const Stage, count: usize) gen.device.Error!void {
        const d = &self.device;
        const wide = s.wide;
        const size = count * wide;
        self.turnTo(count);
        const y = self.room.y[0..size];
        @memcpy(y, self.room.x[0..size]);
        numbers.layerNorm(d.pool, y, wide, l.gain[0], l.shift[0], 1e-5);
        // Queries, keys and values side by side.
        const all = self.room.hidden[0 .. 3 * size];
        comptime std.debug.assert(3 * most_wide * max_frames <= rows * 3072 and 3 * head_wide <= 3072 and most_wide <= times * head_wide);
        try l.qkv.apply(d, y, all);
        const Turn = struct {
            s: *Sounder,
            wide: usize,
            pub fn run(j: *const @This(), t: usize) void {
                const line = j.s.room.hidden[t * 3 * j.wide ..][0 .. 2 * j.wide];
                var at: usize = 0;
                while (at < line.len) : (at += lanes) for (&j.s.room.turns[t], 0..) |c, i| {
                    const a = line[at + 2 * i];
                    const b = line[at + 2 * i + 1];
                    line[at + 2 * i] = a * c[0] - b * c[1];
                    line[at + 2 * i + 1] = a * c[1] + b * c[0];
                };
            }
        };
        d.pool.each(count, &Turn{ .s = self, .wide = wide });
        const Look = struct {
            s: *Sounder,
            wide: usize,
            reach: usize,
            pub fn run(j: *const @This(), t: usize) void {
                const line = 3 * j.wide;
                const from = (t + 1) -| j.reach;
                var share: [most_reach]f32 = undefined;
                const some = share[0 .. t + 1 - from];
                const to = j.s.room.keys[t * j.wide ..][0..j.wide];
                @memset(to, 0);
                var at: usize = 0;
                while (at < j.wide) : (at += lanes) {
                    const q = j.s.room.hidden[t * line + at ..][0..lanes];
                    for (some, from..) |*v, k| v.* = numbers.dot(q, j.s.room.hidden[k * line + j.wide + at ..][0..lanes]) * (1 / @sqrt(@as(f32, lanes)));
                    numbers.softmax(some);
                    for (some, from..) |v, k| numbers.addTimes(to[at..][0..lanes], v, j.s.room.hidden[k * line + 2 * j.wide + at ..][0..lanes]);
                }
            }
        };
        d.pool.each(count, &Look{ .s = self, .wide = wide, .reach = s.reach });
        try l.out.apply(d, self.room.keys[0..size], y);
        self.addScaled(y, l.scale[0], count);

        @memcpy(y, self.room.x[0..size]);
        numbers.layerNorm(d.pool, y, wide, l.gain[1], l.shift[1], 1e-5);
        const more = self.room.hidden[0 .. count * l.up.outputs];
        try l.up.apply(d, y, more);
        numbers.bend(d.pool, more, numbers.gelu);
        try l.down.apply(d, more, y);
        self.addScaled(y, l.scale[1], count);
    }
    fn addScaled(self: *Sounder, y: []const f32, scale: []const f32, count: usize) void {
        for (0..count) |t| for (self.room.x[t * scale.len ..][0..scale.len], y[t * scale.len ..][0..scale.len], scale) |*x, v, s| {
            x.* += v * s;
        };
    }
    /// How far each place turns two lanes.
    fn turnTo(self: *Sounder, count: usize) void {
        for (self.turned..@max(count, self.turned)) |t| for (&self.room.turns[t], 0..) |*c, i| {
            const angle = @as(f64, @floatFromInt(t)) * std.math.pow(f64, 10_000, -@as(f64, @floatFromInt(2 * i)) / lanes);
            c.* = .{ @floatCast(@cos(angle)), @floatCast(@sin(angle)) };
        };
        self.turned = @max(count, self.turned);
    }

    /// Rows of sizes and angles to sound: pieces of `n` samples, laid over
    /// each other `hop` apart, the middle of the first on sample 0.
    fn laid(self: *Sounder, comptime n: usize, which: usize, count: usize) gen.device.Error!void {
        const F = Back(n);
        const half = n / 2 + 1;
        const all = self.room.spectrum[0 .. count * (n + 2)];
        try self.head_out[which].apply(&self.device, self.room.x[0 .. count * head_wide], all);
        // (n + 2 numbers go in, n come out in their place)
        const Job = struct {
            all: []f32,
            pub fn run(j: *const @This(), t: usize) void {
                const line = j.all[t * (n + 2) ..][0 .. n + 2];
                var c: [half][2]f32 = undefined;
                for (&c, line[0..half], line[half..]) |*v, size, angle| {
                    // At most 100 loud.
                    const much = @exp(@min(size, 4.605170185988092));
                    v.* = .{ much * @cos(angle), much * @sin(angle) };
                }
                var sound: [n]f32 = undefined;
                F.real(&c, &sound);
                for (line[0..n], sound, F.hann) |*y, v, w| y.* = v * w;
            }
        };
        self.device.pool.each(count, &Job{ .all = all });
        const samples = count * hop;
        const Lay = struct {
            all: []const f32,
            out: []f32,
            count: usize,
            pub fn run(j: *const @This(), part: usize) void {
                // `hop` samples, which the same pieces cover.
                const to = j.out[part * hop ..][0..hop];
                @memset(to, 0);
                var square: [hop]f32 = @splat(0);
                const place = part * hop + n / 2;
                // Piece t begins at t * hop of the sound that n / 2 is cut from.
                const last = @min(j.count - 1, place / hop);
                const first = (place + hop - 1 -| (n - 1)) / hop;
                for (first..last + 1) |t| for (to, &square, 0..) |*y, *q, i| {
                    const at = place + i -% t * hop;
                    if (at >= n) continue;
                    y.* += j.all[t * (n + 2) + at];
                    q.* += F.hann[at] * F.hann[at];
                };
                for (to, square) |*y, q| y.* = if (q > 1e-11) y.* / q else 0;
            }
        };
        self.device.pool.each(count, &Lay{ .all = all, .out = self.room.waves[which][0..samples], .count = count });
    }

    /// Both sounds through their filters, then 735 samples for each 736.
    fn finish(self: *Sounder, samples: usize, out: []f32) []f32 {
        const Mix = struct {
            s: *Sounder,
            samples: usize,
            pub fn run(j: *const @This(), part: usize) void {
                const from = part * 4096;
                for (from..@min(j.samples, from + 4096)) |i| {
                    var sum: f32 = 0;
                    // Sample i of the result: k of the filter lies on i + k - 63.
                    const first = (fir / 2) -| i;
                    const last = @min(fir, j.samples + fir / 2 - i);
                    for (0..2) |w| sum += numbers.dot(j.s.mixer[w * fir ..][first..last], j.s.room.waves[w][i + first - fir / 2 ..][0 .. last - first]);
                    j.s.room.mixed[kernel_side + i] = sum;
                }
            }
        };
        const pool = self.device.pool;
        @memset(self.room.mixed[0..kernel_side], 0);
        pool.each((samples + 4095) / 4096, &Mix{ .s = self, .samples = samples });
        @memset(self.room.mixed[kernel_side + samples ..], 0);
        const Change = struct {
            s: *Sounder,
            out: []f32,
            pub fn run(j: *const @This(), part: usize) void {
                const from = j.s.room.mixed[part * from_step ..][0..kernel];
                const at = part * to_step;
                for (j.out[at..@min(j.out.len, at + to_step)], 0..) |*y, o| y.* = numbers.dot(j.s.external[o * kernel ..][0..kernel], from);
            }
        };
        pool.each((out.len + to_step - 1) / to_step, &Change{ .s = self, .out = out });
        return out;
    }
};

/// Louder than -1 dB bends softly into full scale, after 3 dB less; the
/// makers' server does the same (registries/generation.json).
pub fn soften(x: []f32) void {
    const less: f32 = comptime @floatCast(std.math.pow(f64, 10, -3.0 / 20.0));
    const knee: f32 = comptime @floatCast(std.math.pow(f64, 10, -1.0 / 20.0));
    for (x) |*v| {
        const y = v.* * less;
        v.* = if (@abs(y) <= knee) y else std.math.sign(y) * (knee + (1 - knee) * std.math.tanh((@abs(y) - knee) / (1 - knee)));
    }
}

test "feelings sounder: a spectrum back to its sound" {
    const t = std.testing;
    const n = 46;
    const F = Back(n);
    F.init();
    var c: [n / 2 + 1][2]f32 = @splat(.{ 0, 0 });
    // A cosine of 3 turns with size 2, a sine of 5 with size 1, and 0.5.
    c[0] = .{ 0.5 * n, 7 };
    c[3] = .{ n, 0 };
    c[5] = .{ 0, -0.5 * @as(f32, n) };
    var x: [n]f32 = undefined;
    F.real(&c, &x);
    for (x, 0..) |v, i| {
        const angle = std.math.tau * @as(f32, @floatFromInt(i)) / n;
        try t.expectApproxEqAbs(0.5 + 2 * @cos(3 * angle) + @sin(5 * angle), v, 1e-4);
    }
}
test "feelings sounder: what is too loud bends" {
    var x = [_]f32{ 0.5, 2, -2, 1.2 };
    soften(&x);
    try std.testing.expectApproxEqAbs(@as(f32, 0.35397), x[0], 1e-4);
    try std.testing.expect(x[1] < 1 and x[1] > 0.97 and x[2] == -x[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.84955), x[3], 1e-4);
}
