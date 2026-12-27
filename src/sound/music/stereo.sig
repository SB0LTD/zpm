//! Stereo sound at 48 kHz to latents and back: ACE-Step 1.5's autoencoder,
//! "Oobleck". 25 rows of 64 latents are a second.
//!
//! Its convolutions look ahead as far as back, so a long sound is worked on
//! in pieces with a little more on both sides, as much as a result can
//! depend on; what comes out is the same as in one go.
//!
//! Layers and names after Hugging Face's diffusers (Apache-2.0,
//! autoencoder_oobleck.py) and ACE-Step's own version of it (MIT License,
//! Copyright (c) 2026 ACEStep, models/mlx/vae_model.py). There each filter is
//! a direction and a length (paper "Weight Normalization", 1602.07868); here
//! they are multiplied once.
const std = @import("std");
const gen = @import("image_gen");
const cards = @import("../cards.sig");
const network = @import("../network.sig");
const Sound = cards.Sound;
const nn = gen.nn;
const width = gen.device.width;
const wrong = gen.weights.wrong;
pub const Error = nn.Error;

pub const latents = 64;
pub const rate = 48_000;
/// Samples of a row of latents.
pub const hop = 1920;
pub const rows_per_second = rate / hop;
/// Rows worked on at once, and how many more on each side. A result depends
/// on less than 9 rows around its own when sound is made, and on less than 8
/// when it is read (`Reach`, below).
pub const piece = 48;
pub const around = 10;

const strides = [_]u64{ 10, 6, 4, 4, 2 };
const widest = 2048;
const narrowest = 128;
const apart = [_]u64{ 1, 3, 9 };
const kernel = 7;

/// w[out][place][in]; f16 on the card, or f32.
const Filter = struct {
    w: u64 = 0,
    bias: u64 = 0,
    in: u64 = 0,
    out: u64 = 0,
    places: u64 = 0,
    kind: gen.device.Type = .f32,
};
/// alpha[channel], and one over beta[channel].
const Snake = struct { alpha: u64 = 0, beta: u64 = 0 };
const Unit = struct { first: Snake, wide: Filter, second: Snake, narrow: Filter, apart: u64 };

/// out: what the filter reads, in its kind; see kernels.sig, `wave`.
const Order = struct { apart: u64 = 1, rows: u64, before: u64 = 0, from: u64, x_apart: u64 = 0, x_rows: u64 = 0 };
fn wave(s: *const Sound, x: u64, snake: Snake, channels: u64, kind: gen.device.Type, o: Order, out: u64) Error!void {
    return s.run(.wave, o.apart * o.rows * channels, .{
        .p = .{ x, snake.alpha, snake.beta, out, 0, 0 },
        .n = .{ @intCast(channels), nn.number(kind), @intCast(o.apart), @intCast(o.rows), @intCast(o.before), @intCast(o.from), @intCast(o.x_apart), @intCast(o.x_rows), 0, 0 },
    });
}
/// out[t][o] = bias[o] + sum over j, c of x[t * stride + j][c] * w[o][j][c]
fn slide(s: *const Sound, f: *const Filter, x: u64, rows: u64, stride: u64, out: u64) Error!void {
    const inner = f.places * f.in;
    if (f.kind == .f32 and s.d.card != null) {
        // (few channels: the tensor cores would not help)
        return s.run(.dot, rows * f.out, .{ .p = .{ x, f.w, out, 0, f.bias, 0 }, .n = .{ @intCast(rows), @intCast(f.out), @intCast(inner), 0, @intCast(stride * f.in), @intCast(inner), @intCast(f.out), 0, 0, 0 } });
    }
    try s.d.multiply(.{ .rows = rows, .inner = inner, .columns = f.out, .x = x, .w = f.w, .out = out, .x_line = stride * f.in, .kind = f.kind });
    if (f.bias != 0) try s.bias(out, f.bias, rows, f.out);
}

/// x += narrow(snake(wide(snake(x))))
fn unit(s: *const Sound, u: *const Unit, x: u64, rows: u64) Error!void {
    const d = s.d;
    const mark = d.used;
    defer d.used = mark;
    const c = u.wide.in;
    const kind = width(u.wide.kind);
    // Places that lie `apart` follow each other, so each phase is a plain
    // convolution.
    const each = (rows + u.apart - 1) / u.apart;
    const more = each + kernel - 1;
    const read = try d.take(u.apart * more * c * kind);
    const y = try d.take(u.apart * each * c * 4);
    try wave(s, x, u.first, c, u.wide.kind, .{ .apart = u.apart, .rows = more, .before = kernel / 2 * u.apart, .from = rows }, read);
    for (0..@intCast(u.apart)) |p| try slide(s, &u.wide, read + p * more * c * kind, each, 1, y + p * each * c * 4);
    try wave(s, y, u.second, c, u.narrow.kind, .{ .rows = rows, .from = rows, .x_apart = u.apart, .x_rows = each }, read);
    try slide(s, &u.narrow, read, rows, 1, y);
    try s.add(x, y, rows * c);
}

/// Latents to sound.
pub const Mouth = struct {
    open: Filter = .{},
    up: [strides.len]Step = undefined,
    last: Snake = .{},
    close: Filter = .{},

    const Step = struct { snake: Snake, spread: Filter, stride: u64, out: u64, units: [3]Unit };

    pub fn load(self: *Mouth, s: *const Sound, file: *const network.File, count: bool) Error!void {
        const l: Loader = .{ .s = s, .file = file, .count = count };
        self.* = .{};
        self.open = try l.filter("decoder.conv1", latents, widest, kernel, s.d.fine(), true);
        var c: u64 = widest;
        for (&self.up, strides, 0..) |*x, stride, i| {
            const out = @max(narrowest, c / 2);
            var name: Name = .{};
            x.stride = stride;
            x.out = out;
            x.snake = try l.snake(try name.of("decoder.block.{d}.snake1", .{i}), c);
            x.spread = try l.spread(try name.of("decoder.block.{d}.conv_t1", .{i}), c, out, stride);
            for (&x.units, apart, 1..) |*u, a, k| u.* = try l.unit(try name.of("decoder.block.{d}.res_unit{d}", .{ i, k }), out, a);
            c = out;
        }
        self.last = try l.snake("decoder.snake1", c);
        self.close = try l.filter("decoder.conv2", c, 2, kernel, .f32, false);
        if (!count) try s.d.breathe();
    }

    /// `x` rows of latents to samples, left and right in turn. The first
    /// `skip` rows, and those behind out, only lead to it.
    pub fn say(self: *const Mouth, s: *const Sound, x: []const f32, skip: usize, out: []f32) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        var rows: u64 = x.len / latents;
        std.debug.assert(x.len % latents == 0 and rows <= piece + 2 * around and skip * hop * 2 + out.len <= rows * hop * 2);
        // Two places in turn; steps make a little more than they keep.
        const most = @max((rows + 1) * hop * narrowest, (rows + 1) * strides[0] * widest / 2, rows * widest) * 4;
        var a = try d.take(most);
        var b = try d.take(most);
        const raw = try d.take(x.len * 4);
        try s.send(raw, x);
        {
            const inside = d.used;
            defer d.used = inside;
            const more = rows + kernel - 1;
            const read = try d.take(more * latents * width(self.open.kind));
            try wave(s, raw, .{}, latents, self.open.kind, .{ .rows = more, .before = kernel / 2, .from = rows }, read);
            try slide(s, &self.open, read, rows, 1, a);
        }
        var at = a;
        for (&self.up) |*u| {
            {
                const inside = d.used;
                defer d.used = inside;
                const c = u.spread.in;
                const read = try d.take((rows + 2) * c * width(u.spread.kind));
                try wave(s, at, u.snake, c, u.spread.kind, .{ .rows = rows + 2, .before = 1, .from = rows }, read);
                // Each row and the one before it make `stride` rows.
                try slide(s, &u.spread, read, rows + 1, 1, b);
            }
            rows *= u.stride;
            at = b + u.stride / 2 * u.out * 4;
            for (&u.units) |*x_| try unit(s, x_, at, rows);
            std.mem.swap(u64, &a, &b);
        }
        const c = self.close.in;
        const more = rows + kernel - 1;
        const read = try d.take(more * c * 4);
        try wave(s, at, self.last, c, .f32, .{ .rows = more, .before = kernel / 2, .from = rows }, read);
        try slide(s, &self.close, read, rows, 1, b);
        try d.get(std.mem.sliceAsBytes(out), b + skip * hop * 2 * 4);
    }
};

/// Sound to latents.
pub const Ear = struct {
    open: Filter = .{},
    down: [strides.len]Step = undefined,
    last: Snake = .{},
    mean: Filter = .{},

    const Step = struct { units: [3]Unit, snake: Snake, gather: Filter, stride: u64 };

    pub fn load(self: *Ear, s: *const Sound, file: *const network.File, count: bool) Error!void {
        const l: Loader = .{ .s = s, .file = file, .count = count };
        self.* = .{};
        self.open = try l.filter("encoder.conv1", 2, narrowest, kernel, .f32, true);
        var c: u64 = narrowest;
        for (&self.down, 0..) |*x, i| {
            const stride = strides[strides.len - 1 - i];
            const out: u64 = @as(u64, narrowest) << @intCast(i);
            var name: Name = .{};
            for (&x.units, apart, 1..) |*u, a, k| u.* = try l.unit(try name.of("encoder.block.{d}.res_unit{d}", .{ i, k }), c, a);
            x.stride = stride;
            x.snake = try l.snake(try name.of("encoder.block.{d}.snake1", .{i}), c);
            x.gather = try l.filter(try name.of("encoder.block.{d}.conv1", .{i}), c, out, 2 * stride, s.d.fine(), true);
            c = out;
        }
        self.last = try l.snake("encoder.snake1", c);
        // Its second half says how sure it is; the mean is what is taken.
        self.mean = try l.firstOf("encoder.conv2", c, latents, 2 * latents, 3, s.d.fine());
        if (!count) try s.d.breathe();
    }

    /// Samples, left and right in turn, to rows of latents; the first `skip`
    /// rows, and those behind out, only lead to it.
    pub fn hear(self: *const Ear, s: *const Sound, x: []const f32, skip: usize, out: []f32) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        var rows: u64 = x.len / 2;
        std.debug.assert(x.len % (2 * hop) == 0 and rows <= (piece + 2 * around) * hop and skip * latents + out.len <= rows / hop * latents);
        var a = try d.take(rows * narrowest * 4);
        var b = try d.take(rows * narrowest * 4);
        try s.send(b, x);
        {
            const inside = d.used;
            defer d.used = inside;
            const more = rows + kernel - 1;
            const read = try d.take(more * 2 * 4);
            try wave(s, b, .{}, 2, .f32, .{ .rows = more, .before = kernel / 2, .from = rows }, read);
            try slide(s, &self.open, read, rows, 1, a);
        }
        for (&self.down) |*u| {
            for (&u.units) |*x_| try unit(s, x_, a, rows);
            const inside = d.used;
            defer d.used = inside;
            const c = u.gather.in;
            const read = try d.take((rows + u.stride) * c * width(u.gather.kind));
            try wave(s, a, u.snake, c, u.gather.kind, .{ .rows = rows + u.stride, .before = u.stride / 2, .from = rows }, read);
            rows /= u.stride;
            try slide(s, &u.gather, read, rows, u.stride, b);
            std.mem.swap(u64, &a, &b);
        }
        const c = self.mean.in;
        const read = try d.take((rows + 2) * c * width(self.mean.kind));
        try wave(s, a, self.last, c, self.mean.kind, .{ .rows = rows + 2, .before = 1, .from = rows }, read);
        try slide(s, &self.mean, read, rows, 1, b);
        try d.get(std.mem.sliceAsBytes(out), b + skip * latents * 4);
    }
};

/// Memory `say` or `hear` takes at most on the card, for a whole piece.
pub fn bytes() u64 {
    const rows = piece + 2 * around + 1;
    // Two places, and what a unit reads (f16, with its rows around) and makes.
    return rows * hop * narrowest * (4 + 4 + 2 + 4) + 2 * 60 * widest * 8 + 1024 * 1024;
}

const Name = gen.weights.Name;

const Loader = struct {
    s: *const Sound,
    file: *const network.File,
    count: bool,

    /// The longest line of a filter is two rows of 2048, or 20 places of 1024.
    var values: [2 * 10 * 1024]f32 = undefined;
    var half: [2 * 10 * 1024]f16 = undefined;
    var lengths: [widest]f32 = undefined;
    var places_of: [widest * 20]f32 = undefined;

    fn put(l: Loader, to: u64, x: []const f32, kind: gen.device.Type) Error!void {
        if (kind == .f32) return l.s.send(to, x);
        for (x, half[0..x.len]) |v, *h| h.* = @floatCast(v);
        return l.s.d.put(to, std.mem.sliceAsBytes(half[0..x.len]));
    }
    /// Direction and length of a filter, the length made ready to multiply
    /// the direction with.
    fn direction(l: Loader, name: []const u8, shape: [3]u64) Error!gen.weights.Tensor {
        var room: Name = .{};
        const v = try l.file.tensor(try room.of("{s}.weight_v", .{name}), &shape);
        const g = try l.file.tensor(try room.of("{s}.weight_g", .{name}), &.{ shape[0], 1, 1 });
        g.read(0, lengths[0..@intCast(shape[0])]);
        const each = shape[1] * shape[2];
        for (lengths[0..@intCast(shape[0])], 0..) |*x, i| {
            var sum: f64 = 0;
            var some: [512]f32 = undefined;
            var at: u64 = 0;
            while (at < each) : (at += some.len) {
                const part = some[0..@intCast(@min(some.len, each - at))];
                v.read(i * each + at, part);
                for (part) |y| sum += @as(f64, y) * y;
            }
            x.* = if (sum > 0) @floatCast(@as(f64, x.*) / @sqrt(sum)) else 0;
        }
        return v;
    }
    fn vector(l: Loader, name: []const u8, comptime end: []const u8, n: u64, shape: []const u64) Error!u64 {
        const to = try l.s.d.take(n * 4);
        if (l.count) return to;
        var room: Name = .{};
        const t = try l.file.tensor(try room.of("{s}" ++ end, .{name}), shape);
        const x = values[0..@intCast(n)];
        t.read(0, x);
        if (comptime std.mem.eql(u8, end, ".alpha")) for (x) |*v| {
            v.* = @exp(v.*);
        };
        if (comptime std.mem.eql(u8, end, ".beta")) for (x) |*v| {
            v.* = 1 / (@exp(v.*) + 1e-9);
        };
        try l.s.send(to, x);
        return to;
    }
    fn snake(l: Loader, name: []const u8, channels: u64) Error!Snake {
        return .{ .alpha = try l.vector(name, ".alpha", channels, &.{ 1, channels, 1 }), .beta = try l.vector(name, ".beta", channels, &.{ 1, channels, 1 }) };
    }
    fn filter(l: Loader, name: []const u8, in: u64, out: u64, places: u64, kind: gen.device.Type, biased: bool) Error!Filter {
        var f = try l.weights(name, in, out, out, places, kind);
        if (biased) f.bias = try l.vector(name, ".bias", out, &.{out});
        return f;
    }
    /// Only the first `out` of the outputs in the file.
    fn firstOf(l: Loader, name: []const u8, in: u64, out: u64, all: u64, places: u64, kind: gen.device.Type) Error!Filter {
        var f = try l.weights(name, in, out, all, places, kind);
        f.bias = try l.vector(name, ".bias", all, &.{all});
        return f;
    }
    /// The file's [out][in][place] as [out][place][in].
    fn weights(l: Loader, name: []const u8, in: u64, out: u64, all: u64, places: u64, kind: gen.device.Type) Error!Filter {
        const each = in * places;
        const f: Filter = .{ .w = try l.s.d.take(out * each * width(kind)), .in = in, .out = out, .places = places, .kind = kind };
        if (l.count) return f;
        const v = try l.direction(name, .{ all, in, places });
        for (0..@intCast(out)) |o| {
            for (0..@intCast(in)) |c| {
                var some: [20]f32 = undefined;
                v.read(o * each + c * places, some[0..@intCast(places)]);
                for (some[0..@intCast(places)], 0..) |x, j| values[@intCast(j * in + c)] = x * lengths[o];
            }
            try l.put(f.w + o * each * width(kind), values[0..@intCast(each)], kind);
        }
        gen.device.Pages.done(v.bytes);
        return f;
    }
    /// A transposed convolution of 2 * stride places as a product: outputs
    /// u * out + o, inputs [ of the row before ][ of this row ]. The file has
    /// [in][out][place].
    fn spread(l: Loader, name: []const u8, in: u64, out: u64, stride: u64) Error!Filter {
        const kind = l.s.d.fine();
        var f: Filter = .{ .w = try l.s.d.take(stride * out * 2 * in * width(kind)), .in = in, .out = stride * out, .places = 2, .kind = kind };
        // A bias for each output of the product: the same for each of a row.
        f.bias = try l.s.d.take(stride * out * 4);
        if (l.count) return f;
        const v = try l.direction(name, .{ in, out, 2 * stride });
        const wide: usize = @intCast(in);
        const both: usize = @intCast(2 * stride);
        for (0..@intCast(out)) |o| {
            // (all of an output at once: the file has its places far apart)
            for (0..wide) |c| v.read((c * out + o) * both, places_of[c * both ..][0..both]);
            for (0..@intCast(stride)) |u| {
                for (0..wide) |c| {
                    values[c] = places_of[c * both + both / 2 + u] * lengths[c];
                    values[wide + c] = places_of[c * both + u] * lengths[c];
                }
                try l.put(f.w + (u * out + o) * 2 * in * width(kind), values[0 .. 2 * wide], kind);
            }
        }
        gen.device.Pages.done(v.bytes);
        var room: Name = .{};
        const b = try l.file.tensor(try room.of("{s}.bias", .{name}), &.{out});
        const x = values[0..@intCast(out)];
        b.read(0, x);
        for (0..@intCast(stride)) |u| try l.s.send(f.bias + u * out * 4, x);
        return f;
    }
    fn unit(l: Loader, name: []const u8, c: u64, far: u64) Error!Unit {
        var room: Name = .{};
        const kind = l.s.d.fine();
        return .{
            .apart = far,
            .first = try l.snake(try room.of("{s}.snake1", .{name}), c),
            .wide = try l.filter(try room.of("{s}.conv1", .{name}), c, c, kernel, kind, true),
            .second = try l.snake(try room.of("{s}.snake2", .{name}), c),
            .narrow = try l.filter(try room.of("{s}.conv2", .{name}), c, c, 1, kind, true),
        };
    }
};

/// How far a result reaches, in rows of latents.
const Reach = struct {
    fn made() f64 {
        // open; then a step: one row of its input, units: 3 * (1 + 3 + 9)
        var sum: f64 = kernel / 2;
        var fast: f64 = 1;
        for (strides) |x| {
            sum += 1 / fast;
            fast *= @floatFromInt(x);
            sum += 39 / fast;
        }
        return sum + 3 / fast;
    }
    fn heard() f64 {
        var fast: f64 = hop;
        var sum: f64 = 3 / fast;
        for (0..strides.len) |i| {
            sum += 39 / fast;
            const x: f64 = @floatFromInt(strides[strides.len - 1 - i]);
            sum += 2 * x / fast;
            fast /= x;
        }
        return sum + 1;
    }
};
test "stereo: what lies around a piece is enough" {
    try std.testing.expect(Reach.made() < around);
    try std.testing.expect(Reach.heard() < around);
    var all: u64 = 1;
    for (strides) |x| all *= x;
    try std.testing.expectEqual(@as(u64, hop), all);
}

test "stereo: a filter with places apart, by hand" {
    const S = struct {
        var pool: @import("task_pool").Pool = .{};
        var memory: [1 << 20]u8 align(4096) = undefined;
        const c = 4;
        const n = 11;
        var x: [n * c]f32 = undefined;
        var w: [c * kernel * c]f32 = undefined;
        var v: [c * c]f32 = undefined;
        var got: [n * c]f32 = undefined;
        fn send(s: *const Sound, y: []const f32) !u64 {
            const to = try s.d.take(y.len * 4);
            try s.send(to, y);
            return to;
        }
        fn curve(y: f64, a: f64, b: f64) f64 {
            return y + @sin(a * y) * @sin(a * y) * b;
        }
    };
    const c = S.c;
    const t = std.testing;
    var d: gen.device.Device = .onProcessor(&S.pool, &S.memory);
    var s: Sound = undefined;
    try s.open(&d);
    gen.schedule.noise(1, &S.x);
    gen.schedule.noise(2, &S.w);
    gen.schedule.noise(3, &S.v);
    const alpha = [c]f32{ 1, 2.5, 0.3, 4 };
    const beta = [c]f32{ 0.5, 1, 2, 0.1 };
    const bias = [c]f32{ 0.1, -0.2, 0.3, 0 };
    const snake: Snake = .{ .alpha = try S.send(&s, &alpha), .beta = try S.send(&s, &beta) };
    const b = try S.send(&s, &bias);
    for ([_]u64{ 1, 3, 9 }) |far| {
        const u: Unit = .{ .apart = far, .first = snake, .second = snake, .wide = .{ .w = try S.send(&s, &S.w), .bias = b, .in = c, .out = c, .places = kernel }, .narrow = .{ .w = try S.send(&s, &S.v), .bias = b, .in = c, .out = c, .places = 1 } };
        const x = try S.send(&s, &S.x);
        try unit(&s, &u, x, S.n);
        try d.get(std.mem.sliceAsBytes(&S.got), x);
        for (0..S.n) |row| {
            var mid: [c]f64 = undefined;
            for (&mid, 0..) |*m, o| {
                m.* = bias[o];
                for (0..kernel) |j| {
                    const place = @as(i64, @intCast(row)) + (@as(i64, @intCast(j)) - 3) * @as(i64, @intCast(far));
                    if (place < 0 or place >= S.n) continue;
                    for (0..c) |k| m.* += S.w[(o * kernel + j) * c + k] * S.curve(S.x[@as(usize, @intCast(place)) * c + k], alpha[k], beta[k]);
                }
            }
            for (0..c) |o| {
                var y: f64 = S.x[row * c + o] + bias[o];
                for (0..c) |k| y += S.v[o * c + k] * S.curve(mid[k], alpha[k], beta[k]);
                try t.expectApproxEqRel(y, S.got[row * c + o], 1e-3);
            }
        }
    }
}
