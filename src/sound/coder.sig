//! Sound to latents and back: VoxCPM2's AudioVAE, second version. 25 rows of
//! 64 latents are a second; it reads 16 kHz and writes 48 kHz.
//!
//! Nothing in it looks ahead, so sound of any length goes through in pieces:
//! each convolution keeps the last rows it read (`Line.before`) for the next
//! piece, and the result is the same as in one go.
//!
//! Layers and names as in the model's own code (VoxCPM, Apache-2.0,
//! modules/audiovae/audio_vae_v2.py); the file is PyTorch's, read by pth.sig.
//! There each filter is a direction and a length (paper "Weight
//! Normalization", 1602.07868); here they are multiplied once.
const std = @import("std");
const gen = @import("image_gen");
const pth = @import("pth.sig");
const cards = @import("cards.sig");
const Sound = cards.Sound;
const nn = gen.nn;
const wrong = gen.weights.wrong;
pub const Error = nn.Error;

pub const latents = 64;
pub const rate_in = 16_000;
pub const rate_out = 48_000;
/// Samples for a row of latents.
pub const hop_in = 640;
pub const hop_out = 1920;
/// Rows of latents that are worked on at once.
pub const piece = 32;

const encoder_strides = [_]u64{ 2, 5, 8, 8 };
const encoder_first = 128;
const decoder_strides = [_]u64{ 8, 6, 5, 2, 2, 2 };
const decoder_first = 2048;
const apart = [_]u64{ 1, 3, 9 };
/// The file knows several rates; its last row is for 48 kHz.
const rate_rows = 4;
const rate_row = 3;

/// A convolution's input: the last rows of the piece before, then the new
/// ones. Between the pieces the last rows are kept here.
const Line = struct {
    before: u64 = 0,
    channels: u64 = 0,
    kept: u64 = 0,

    fn take(s: *const Sound, before: u64, channels: u64) Error!Line {
        return .{ .before = before, .channels = channels, .kept = try s.d.take(@max(1, before * channels) * 4) };
    }
    fn clear(l: *const Line, s: *const Sound) Error!void {
        return s.run(.clear, l.before * l.channels, .{ .p = .{ l.kept, 0, 0, 0, 0, 0 } });
    }
    /// Room for a piece, with the kept rows in front. The new rows go to
    /// `fresh`.
    fn begin(l: *const Line, s: *const Sound, rows: u64) Error!u64 {
        const all = try s.d.take((l.before + rows) * l.channels * 4);
        try s.copy(l.kept, all, l.before * l.channels);
        return all;
    }
    fn fresh(l: *const Line, all: u64) u64 {
        return all + l.before * l.channels * 4;
    }
    fn end(l: *const Line, s: *const Sound, all: u64, rows: u64) Error!void {
        return s.copy(all + rows * l.channels * 4, l.kept, l.before * l.channels);
    }
};

/// out[t][o] = bias[o] + sum over j, c of x[t * stride + j][c] * w[o][j][c]
const Convolution = struct {
    line: Line = .{},
    w: u64 = 0,
    bias: u64 = 0,
    out: u64 = 0,
    places: u64 = 0,
    stride: u64 = 1,

    /// x: rows in front included. `rows` are the ones of the result.
    fn run(c: *const Convolution, s: *const Sound, x: u64, rows: u64, out: u64) Error!void {
        const in = c.line.channels;
        try s.run(.dot, rows * c.out, .{
            .p = .{ x, c.w, out, 0, c.bias, 0 },
            .n = .{ @intCast(rows), @intCast(c.out), @intCast(c.places * in), 0, @intCast(c.stride * in), @intCast(c.places * in), @intCast(c.out), 0, 0, 0 },
        });
    }
    /// From x without the rows in front.
    fn whole(c: *const Convolution, s: *const Sound, x: u64, rows: u64, out: u64) Error!void {
        const mark = s.d.used;
        defer s.d.used = mark;
        const all = try c.line.begin(s, rows * c.stride);
        try s.copy(x, c.line.fresh(all), rows * c.stride * c.line.channels);
        try c.run(s, all, rows, out);
        try c.line.end(s, all, rows * c.stride);
    }
};

/// One row becomes `stride` rows, each made of this and the one before:
/// w[u * out + o] = [ of the row before ][ of this row ].
const Widening = struct {
    line: Line = .{},
    w: u64 = 0,
    bias: u64 = 0,
    out: u64 = 0,
    stride: u64 = 1,

    fn run(c: *const Widening, s: *const Sound, x: u64, rows: u64, out: u64) Error!void {
        const in = c.line.channels;
        const columns = c.stride * c.out;
        try s.run(.dot, rows * columns, .{
            .p = .{ x, c.w, out, 0, 0, 0 },
            .n = .{ @intCast(rows), @intCast(columns), @intCast(2 * in), 0, @intCast(in), @intCast(2 * in), @intCast(columns), 0, 0, 0 },
        });
        try s.bias(out, c.bias, rows * c.stride, c.out);
    }
};

/// x + narrow(snake(along(snake(x)))), `along` for each channel on its own.
const Unit = struct {
    line: Line = .{},
    apart: u64 = 1,
    first: u64 = 0,
    w: u64 = 0,
    bias: u64 = 0,
    second: u64 = 0,
    mix: u64 = 0,
    mix_bias: u64 = 0,

    fn run(u: *const Unit, s: *const Sound, x: u64, rows: u64) Error!void {
        const mark = s.d.used;
        defer s.d.used = mark;
        const c = u.line.channels;
        const values = rows * c;
        const all = try u.line.begin(s, rows);
        const y = try s.d.take(values * 4);
        const fresh = u.line.fresh(all);
        try snake(s, x, u.first, fresh, values, c);
        try s.run(.along, values, .{ .p = .{ all, u.w, u.bias, y, 0, 0 }, .n = .{ @intCast(c), @intCast(u.apart), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try u.line.end(s, all, rows);
        try snake(s, y, u.second, y, values, c);
        // (what was read is kept already: its place is free)
        try s.run(.dot, values, .{
            .p = .{ y, u.mix, all, 0, u.mix_bias, 0 },
            .n = .{ @intCast(rows), @intCast(c), @intCast(c), 0, @intCast(c), @intCast(c), @intCast(c), 0, 0, 0 },
        });
        try s.add(x, all, values);
    }
};
fn snake(s: *const Sound, x: u64, alpha: u64, out: u64, values: u64, channels: u64) Error!void {
    return s.run(.snake, values, .{ .p = .{ x, alpha, out, 0, 0, 0 }, .n = .{ @intCast(channels), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
}

pub const Coder = struct {
    // Sound to latents.
    ears: Convolution = .{},
    down: [encoder_strides.len]Down = undefined,
    mean: Convolution = .{},
    // And back.
    spread: Unit = .{},
    open_up: Convolution = .{},
    up: [decoder_strides.len]Up = undefined,
    last: u64 = 0,
    mouth: Convolution = .{},

    const Down = struct { units: [3]Unit, alpha: u64, step: Convolution };
    const Up = struct { norm: u64, alpha: u64, step: Widening, units: [3]Unit };

    /// Reads the file's numbers, or with `count` only takes the memory.
    pub fn load(self: *Coder, s: *const Sound, file: ?*const pth.File, count: bool) Error!void {
        const l: Loader = .{ .s = s, .file = file, .count = count };
        self.* = .{};
        var c: u64 = encoder_first;
        self.ears = try l.convolution("encoder.block.0", 1, c, 7, 1);
        for (&self.down, encoder_strides, 1..) |*x, stride, i| {
            var name: Name = .{};
            for (&x.units, apart, 0..) |*u, a, k| u.* = try l.unit(try name.of("encoder.block.{d}.block.{d}", .{ i, k }), c, a);
            x.alpha = try l.alpha(try name.of("encoder.block.{d}.block.3", .{i}), c);
            x.step = try l.convolution(try name.of("encoder.block.{d}.block.4", .{i}), c, 2 * c, 2 * stride, stride);
            c *= 2;
        }
        self.mean = try l.convolution("encoder.fc_mu", c, latents, 3, 1);
        self.spread = .{ .line = try .take(s, 6, latents), .w = try l.weight("decoder.model.0", .{ latents, 1, 7 }, .plain), .bias = try l.bias("decoder.model.0", latents) };
        c = decoder_first;
        self.open_up = try l.convolution("decoder.model.1", latents, c, 1, 1);
        for (&self.up, decoder_strides, 2..) |*x, stride, i| {
            var name: Name = .{};
            x.norm = try l.rate(i, c);
            x.alpha = try l.alpha(try name.of("decoder.model.{d}.block.0", .{i}), c);
            const own = try name.of("decoder.model.{d}.block.1", .{i});
            x.step = .{ .line = try .take(s, 1, c), .out = c / 2, .stride = stride, .w = try l.weight(own, .{ c, c / 2, 2 * stride }, .widening), .bias = try l.bias(own, c / 2) };
            c /= 2;
            for (&x.units, apart, 2..) |*u, a, k| u.* = try l.unit(try name.of("decoder.model.{d}.block.{d}", .{ i, k }), c, a);
        }
        self.last = try l.alpha("decoder.model.8", c);
        self.mouth = try l.convolution("decoder.model.9", c, 1, 7, 1);
        if (!count) try s.d.breathe();
    }

    /// Before a new sound is read.
    pub fn listen(self: *const Coder, s: *const Sound) Error!void {
        try self.ears.line.clear(s);
        for (&self.down) |*x| {
            for (&x.units) |*u| try u.line.clear(s);
            try x.step.line.clear(s);
        }
        try self.mean.line.clear(s);
    }
    /// Before a new sound is made.
    pub fn speak(self: *const Coder, s: *const Sound) Error!void {
        try self.spread.line.clear(s);
        for (&self.up) |*x| {
            try x.step.line.clear(s);
            for (&x.units) |*u| try u.line.clear(s);
        }
        try self.mouth.line.clear(s);
    }

    /// The next samples at 16 kHz to rows of latents; at most `piece` rows.
    pub fn encode(self: *const Coder, s: *const Sound, samples: []const f32, out: []f32) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const n = samples.len / hop_in;
        std.debug.assert(samples.len % hop_in == 0 and n <= piece and out.len == n * latents);
        var rows: u64 = samples.len;
        // Two places in turn, large enough for the first layers.
        var x = try d.take(rows * encoder_first * 4);
        var y = try d.take(rows * encoder_first * 4);
        try s.send(y, samples);
        try self.ears.whole(s, y, rows, x);
        for (&self.down) |*b| {
            const c = b.step.line.channels;
            for (&b.units) |*u| try u.run(s, x, rows);
            const inside = d.used;
            defer d.used = inside;
            const all = try b.step.line.begin(s, rows);
            try snake(s, x, b.alpha, b.step.line.fresh(all), rows * c, c);
            try b.step.run(s, all, rows / b.step.stride, y);
            try b.step.line.end(s, all, rows);
            rows /= b.step.stride;
            std.mem.swap(u64, &x, &y);
        }
        try self.mean.whole(s, x, rows, y);
        try d.get(std.mem.sliceAsBytes(out), y);
    }

    /// The next rows of latents to samples at 48 kHz; at most `piece` rows.
    pub fn decode(self: *const Coder, s: *const Sound, rows_in: []const f32, out: []f32) Error!void {
        const d = s.d;
        const mark = d.used;
        defer d.used = mark;
        const n = rows_in.len / latents;
        std.debug.assert(rows_in.len % latents == 0 and n <= piece and out.len == n * hop_out);
        var rows: u64 = n;
        const largest = out.len * decoder_first / 64;
        const x = try d.take(@max(largest, rows * decoder_first) * 4);
        const y = try d.take(@max(largest, rows * decoder_first) * 4);
        {
            const inside = d.used;
            defer d.used = inside;
            const u = &self.spread;
            const all = try u.line.begin(s, rows);
            try s.send(u.line.fresh(all), rows_in);
            try s.run(.along, rows * latents, .{ .p = .{ all, u.w, u.bias, y, 0, 0 }, .n = .{ latents, 1, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try u.line.end(s, all, rows);
        }
        try self.open_up.run(s, y, rows, x);
        for (&self.up) |*b| {
            const c = b.step.line.channels;
            {
                const inside = d.used;
                defer d.used = inside;
                try d.run(.normed, rows * c, .{ .p = .{ x, b.norm, y, 0, 0, 0 }, .n = .{ @intCast(c), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
                const all = try b.step.line.begin(s, rows);
                try snake(s, y, b.alpha, b.step.line.fresh(all), rows * c, c);
                try b.step.run(s, all, rows, x);
                try b.step.line.end(s, all, rows);
            }
            rows *= b.step.stride;
            for (&b.units) |*u| try u.run(s, x, rows);
        }
        const c = self.mouth.line.channels;
        const all = try self.mouth.line.begin(s, rows);
        try snake(s, x, self.last, self.mouth.line.fresh(all), rows * c, c);
        try self.mouth.run(s, all, rows, y);
        try self.mouth.line.end(s, all, rows);
        try d.get(std.mem.sliceAsBytes(out), y);
        for (out) |*v| v.* = std.math.tanh(v.*);
    }

    /// Memory `encode` or `decode` takes at most, for `rows` of latents.
    pub fn bytes(rows: u64) u64 {
        // The first layers of the encoder: two places, a line with its rows
        // in front and a result, all of 128 channels at 16 kHz.
        const in = (4 * rows * hop_in + 2 * 54) * encoder_first * 4;
        const out = (4 * rows * hop_out + 2 * 54) * (decoder_first / 64) * 4;
        // The decoder's second half has 64 channels at half the rate, which
        // is as much; its first is far below.
        return @max(in, out) + 64 * 1024;
    }
};

const Name = gen.weights.Name;

const Loader = struct {
    s: *const Sound,
    file: ?*const pth.File,
    count: bool,

    const Way = enum { plain, places_first, widening };
    /// The longest line of a filter: 2 * 8 places of 1024, 2 rows of 2048.
    var line: [16 * 1024]f32 = undefined;
    var lengths: [2048]f32 = undefined;

    fn find(l: Loader, name: []const u8, shape: [3]u64) Error!*const pth.Tensor {
        const t = l.file.?.find(name) orelse return wrong("{s} is not in the file", .{name});
        var values: u64 = 1;
        for (shape) |x| values *= x;
        if (t.kind != .f32 or t.values != values or t.bytes.len != values * 4) return wrong("{s} has {d} numbers of kind {t}, wanted {any}", .{ name, t.values, t.kind, shape });
        for (t.shape[0..t.dims], 0..) |x, i| if (i >= shape.len or x != shape[i]) return wrong("{s} has the shape {any}, wanted {any}", .{ name, t.shape[0..t.dims], shape });
        return t;
    }
    fn at(t: *const pth.Tensor, i: u64) f32 {
        return @bitCast(std.mem.readInt(u32, t.bytes[@intCast(i * 4)..][0..4], .little));
    }
    /// A row as it is.
    fn row(l: Loader, name: []const u8, shape: [3]u64) Error!u64 {
        const n: usize = @intCast(shape[0] * shape[1] * shape[2]);
        const to = try l.s.d.take(n * 4);
        if (l.count) return to;
        const t = try l.find(name, shape);
        for (line[0..n], 0..) |*x, i| x.* = at(t, i);
        try l.s.send(to, line[0..n]);
        return to;
    }
    fn bias(l: Loader, own: []const u8, channels: u64) Error!u64 {
        var name: Name = .{};
        return l.row(try name.of("{s}.bias", .{own}), .{ channels, 1, 1 });
    }
    fn alpha(l: Loader, own: []const u8, channels: u64) Error!u64 {
        var name: Name = .{};
        return l.row(try name.of("{s}.alpha", .{own}), .{ 1, channels, 1 });
    }
    /// What the wanted rate multiplies and adds: norm[channel] = factor, shift.
    fn rate(l: Loader, i: usize, channels: u64) Error!u64 {
        const to = try l.s.d.take(channels * 8);
        if (l.count) return to;
        var name: Name = .{};
        for ([_][]const u8{ "scale", "bias" }, 0..) |what, side| {
            const t = try l.find(try name.of("decoder.sr_cond_model.{d}.{s}_embed.weight", .{ i, what }), .{ rate_rows, channels, 1 });
            for (0..@intCast(channels)) |c| line[2 * c + side] = at(t, rate_row * channels + c);
        }
        try l.s.send(to, line[0..@intCast(2 * channels)]);
        return to;
    }

    /// The filter [a][b][places] of the file, as its convolution reads it.
    fn weight(l: Loader, own: []const u8, shape: [3]u64, way: Way) Error!u64 {
        const values = shape[0] * shape[1] * shape[2];
        const to = try l.s.d.take(values * 4);
        if (l.count) return to;
        var name: Name = .{};
        const g = try l.find(try name.of("{s}.weight_g", .{own}), .{ shape[0], 1, 1 });
        const v = try l.find(try name.of("{s}.weight_v", .{own}), shape);
        const each = shape[1] * shape[2];
        // How long each direction is, and should be.
        for (lengths[0..@intCast(shape[0])], 0..) |*x, a| {
            var sum: f64 = 0;
            for (0..@intCast(each)) |i| {
                const y: f64 = at(v, a * each + i);
                sum += y * y;
            }
            if (!(sum > 0) or !std.math.isFinite(sum)) return wrong("{s} holds broken numbers", .{own});
            x.* = @floatCast(@as(f64, at(g, a)) / @sqrt(sum));
        }
        switch (way) {
            .plain, .places_first => for (0..@intCast(shape[0])) |o| {
                const out = line[0..@intCast(each)];
                for (0..@intCast(shape[1])) |c| for (0..@intCast(shape[2])) |j| {
                    const to_place = if (way == .plain) c * shape[2] + j else j * shape[1] + c;
                    out[@intCast(to_place)] = lengths[o] * at(v, o * each + c * shape[2] + j);
                };
                try l.s.send(to + o * each * 4, out);
            },
            .widening => {
                const in = shape[0];
                const stride = shape[2] / 2;
                for (0..@intCast(stride)) |u| for (0..@intCast(shape[1])) |o| {
                    const out = line[0..@intCast(2 * in)];
                    for (0..@intCast(in)) |c| {
                        const from = c * each + o * shape[2] + u;
                        out[c] = lengths[c] * at(v, from + stride);
                        out[@intCast(in + c)] = lengths[c] * at(v, from);
                    }
                    try l.s.send(to + (u * shape[1] + o) * 2 * in * 4, out);
                };
            },
        }
        gen.device.Pages.done(v.bytes);
        return to;
    }
    fn convolution(l: Loader, own: []const u8, in: u64, out: u64, places: u64, stride: u64) Error!Convolution {
        // Padded in front only, so that the last place is the newest row.
        return .{
            .line = try .take(l.s, places - stride, in),
            .w = try l.weight(own, .{ out, in, places }, .places_first),
            .bias = try l.bias(own, out),
            .out = out,
            .places = places,
            .stride = stride,
        };
    }
    fn unit(l: Loader, own: []const u8, channels: u64, gap: u64) Error!Unit {
        var name: Name = .{};
        var u: Unit = .{ .line = try .take(l.s, 6 * gap, channels), .apart = gap };
        u.first = try l.alpha(try name.of("{s}.block.0", .{own}), channels);
        u.w = try l.weight(try name.of("{s}.block.1", .{own}), .{ channels, 1, 7 }, .plain);
        u.bias = try l.bias(try name.of("{s}.block.1", .{own}), channels);
        u.second = try l.alpha(try name.of("{s}.block.2", .{own}), channels);
        u.mix = try l.weight(try name.of("{s}.block.3", .{own}), .{ channels, channels, 1 }, .places_first);
        u.mix_bias = try l.bias(try name.of("{s}.block.3", .{own}), channels);
        return u;
    }
};

const testing = std.testing;
const Bench = struct {
    var pool: @import("task_pool").Pool = .{};
    var memory: [4 << 20]u8 align(4096) = undefined;
    var device: gen.device.Device = undefined;
    var sound: Sound = undefined;

    fn open() !void {
        device = .onProcessor(&pool, &memory);
        try sound.open(&device);
    }
    fn some(n: usize, seed: u64) ![]f32 {
        const p = try device.take(n * 4);
        const x = @as([*]f32, @ptrFromInt(p))[0..n];
        gen.schedule.noise(seed, x);
        return x;
    }
};
fn same(want: []const f32, got: []const f32) !void {
    for (want, got) |a, b| try testing.expectApproxEqAbs(a, b, 1e-4);
}

test "coder: a convolution by its definition, whole and in pieces" {
    try Bench.open();
    const s = &Bench.sound;
    // As PyTorch's: 3 channels in, 5 out, 4 places, every second row.
    const in = 3;
    const out = 5;
    const c: Convolution = .{ .line = try .take(s, 2, in), .out = out, .places = 4, .stride = 2, .w = @intFromPtr((try Bench.some(out * 4 * in, 1)).ptr), .bias = @intFromPtr((try Bench.some(out, 2)).ptr) };
    const w = @as([*]f32, @ptrFromInt(c.w));
    const b = @as([*]f32, @ptrFromInt(c.bias));
    const x = try Bench.some(12 * in, 3);
    var want: [6 * out]f32 = undefined;
    for (0..6) |t| for (0..out) |o| {
        var y = b[o];
        for (0..4) |j| for (0..in) |k| {
            const row = 2 * t + j;
            if (row >= 2) y += x[(row - 2) * in + k] * w[(o * 4 + j) * in + k];
        };
        want[t * out + o] = y;
    };
    const got = try Bench.some(6 * out, 4);
    try c.line.clear(s);
    try c.whole(s, @intFromPtr(x.ptr), 6, @intFromPtr(got.ptr));
    try same(&want, got);
    try c.line.clear(s);
    try c.whole(s, @intFromPtr(x.ptr), 1, @intFromPtr(got.ptr));
    try c.whole(s, @intFromPtr(x[2 * in ..].ptr), 5, @intFromPtr(got[out..].ptr));
    try same(&want, got);
}

test "coder: one row becomes several" {
    try Bench.open();
    const s = &Bench.sound;
    const in = 2;
    const out = 3;
    const stride = 2;
    const c: Widening = .{ .line = try .take(s, 1, in), .out = out, .stride = stride, .w = @intFromPtr((try Bench.some(stride * out * 2 * in, 1)).ptr), .bias = @intFromPtr((try Bench.some(out, 2)).ptr) };
    const w = @as([*]f32, @ptrFromInt(c.w));
    const b = @as([*]f32, @ptrFromInt(c.bias));
    // The row of silence in front, then four rows.
    const x = try Bench.some(5 * in, 3);
    @memset(x[0..in], 0);
    // Each row is laid over 4 rows of the result, two of which it shares
    // with the next one; the filter of row u is [u + 2] and [u].
    var want: [4 * stride * out]f32 = undefined;
    for (0..4 * stride) |t| for (0..out) |o| {
        want[t * out + o] = b[o];
    };
    for (0..4) |r| for (0..2 * stride) |place| for (0..out) |o| for (0..in) |k| {
        const t = r * stride + place;
        if (t >= 4 * stride) continue;
        const part: usize = if (place >= stride) 0 else in;
        want[t * out + o] += x[(1 + r) * in + k] * w[((place % stride) * out + o) * 2 * in + part + k];
    };
    const got = try Bench.some(want.len, 4);
    try c.run(s, @intFromPtr(x.ptr), 4, @intFromPtr(got.ptr));
    try same(&want, got);
}

test "coder: a unit in pieces is the unit in one go" {
    try Bench.open();
    const s = &Bench.sound;
    const n = 4;
    const rows = 40;
    const of = struct {
        fn place(count: usize, seed: u64) !u64 {
            return @intFromPtr((try Bench.some(count, seed)).ptr);
        }
    }.place;
    const u: Unit = .{ .line = try .take(s, 18, n), .apart = 3, .first = try of(n, 1), .w = try of(7 * n, 2), .bias = try of(n, 3), .second = try of(n, 4), .mix = try of(n * n, 5), .mix_bias = try of(n, 6) };
    // Its curves are for numbers above zero.
    for ([_]u64{ u.first, u.second }) |a| for (@as([*]f32, @ptrFromInt(a))[0..n]) |*v| {
        v.* = @abs(v.*) + 0.5;
    };
    const x = try Bench.some(rows * n, 7);
    const y = try Bench.some(rows * n, 7);
    try u.line.clear(s);
    try u.run(s, @intFromPtr(x.ptr), rows);
    try u.line.clear(s);
    // Also pieces shorter than what is kept.
    var at: usize = 0;
    for ([_]usize{ 5, 1, 24, 10 }) |k| {
        try u.run(s, @intFromPtr(y[at * n ..].ptr), k);
        at += k;
    }
    try same(x, y);
}
