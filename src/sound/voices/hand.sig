//! The device with the kernels of kernels.sig beside those of src/sound and
//! src/image_gen, and the layers that the networks here have in common.
//!
//! Numbers that a product reads are f16 on the card and f32 on the
//! processor; what comes out of one is f32. The networks were made in f32
//! and their makers run them in f16 as well.
const std = @import("std");
const gen = @import("image_gen");
const kernels = @import("kernels.sig");
const cards = @import("../cards.sig");
const nn = gen.nn;
const Tensor = gen.weights.Tensor;
const Name = gen.weights.Name;
const Type = gen.device.Type;
const Args = kernels.Args;
const Kernel = kernels.Kernel;

pub const Curve = kernels.Curve;
pub const Device = gen.device.Device;
pub const Error = nn.Error;
pub const width = gen.device.width;
/// Lanes of every head here.
pub const lanes = 64;
/// Memory that a convolution may take for what it reads.
const reading = 32 << 20;

const count_all = std.enums.values(Kernel).len;
// cuda.h: CU_JIT_ERROR_LOG_BUFFER and its size.
const jit_error_log = 5;
const jit_error_log_bytes = 6;

pub const Hand = struct {
    d: *Device,
    s: cards.Sound,
    module: ?*anyopaque = null,
    functions: [count_all]?*anyopaque = @splat(null),

    pub fn open(self: *Hand, d: *Device) Error!void {
        self.* = .{ .d = d, .s = undefined };
        // Everything here is f16 on the card, attention too.
        if (d.card != null) d.operand = .f16;
        try self.s.open(d);
        errdefer self.s.close();
        const c = d.card orelse return;
        c.log[0] = 0;
        const options = [_]c_int{ jit_error_log, jit_error_log_bytes };
        const values = [_]?*anyopaque{ &c.log, @ptrFromInt(c.log.len) };
        try check(c, "cuModuleLoadDataEx", c.driver.cuModuleLoadDataEx(&self.module, @embedFile("kernels.ptx"), options.len, &options, &values));
        errdefer self.close();
        inline for (comptime std.enums.values(Kernel), 0..) |k, i| {
            try check(c, "cuModuleGetFunction", c.driver.cuModuleGetFunction(&self.functions[i], self.module, "sbai_voices_" ++ @tagName(k)));
        }
    }
    /// Before the card is closed.
    pub fn close(self: *Hand) void {
        if (self.module) |m| _ = self.d.card.?.driver.cuModuleUnload(m);
        self.module = null;
        self.s.close();
    }
    fn check(c: *gen.device.Card, call: []const u8, code: c_int) Error!void {
        if (code == 0) return;
        c.call = call;
        c.code = code;
        return if (code == 2) error.OutOfMemory else error.Card;
    }
    pub fn kind(self: *const Hand) Type {
        return self.d.fine();
    }

    pub fn run(self: *const Hand, comptime kernel: Kernel, items: u64, args: Args) Error!void {
        if (items == 0) return;
        std.debug.assert(items <= std.math.maxInt(u32) - kernels.block);
        if (self.d.card) |c| {
            var a = args;
            var n: u32 = @intCast(items);
            var all: [19]?*const anyopaque = undefined;
            for (&a.p, all[0..6]) |*x, *l| l.* = x;
            for (&a.n, all[6..16]) |*x, *l| l.* = x;
            for (&a.f, all[16..18]) |*x, *l| l.* = x;
            all[18] = &n;
            return check(c, @tagName(kernel), c.driver.cuLaunchKernel(self.functions[@intFromEnum(kernel)], (n + kernels.block - 1) / kernels.block, 1, 1, kernels.block, 1, 1, 0, null, &all, null));
        }
        const Job = struct {
            args: Args,
            items: usize,
            const share: usize = 4096;
            pub fn run(job: *const @This(), number: usize) void {
                const from = number * share;
                for (from..@min(job.items, from + share)) |i| @call(.always_inline, @field(kernels.list, @tagName(kernel)), .{ @as(u32, @intCast(i)), job.args });
            }
        };
        self.d.pool.each((items + Job.share - 1) / Job.share, &Job{ .args = args, .items = @intCast(items) });
    }

    /// x bent, as f32 (which may be x itself) or for a product.
    pub fn bend(self: *const Hand, x: u64, curve: Curve, slope: f32, by: f32, values: u64, to_kind: Type, out: u64) Error!void {
        return self.run(.bend, values, .{ .p = .{ x, out, 0, 0, 0, 0 }, .n = .{ @intFromEnum(curve), nn.number(to_kind), 0, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ slope, by } });
    }
    pub fn bendHere(self: *const Hand, x: u64, curve: Curve, slope: f32, values: u64) Error!void {
        return self.bend(x, curve, slope, 1, values, .f32, x);
    }
    /// f32 to what products read.
    pub fn narrow(self: *const Hand, x: u64, values: u64, out: u64) Error!void {
        return self.s.narrow(x, out, values);
    }

    /// Each row to a mean of 0 and a deviation of 1, then times a scale and
    /// plus a shift for each channel.
    pub fn norm(self: *const Hand, x: u64, rows: u64, wide: u64, epsilon: f32, shift_scale: u64, to_kind: Type, out: u64) Error!void {
        const d = self.d;
        const mark = d.used;
        defer d.used = mark;
        const moments = try d.take(rows * 8);
        try d.run(.row_moments, rows, .{ .p = .{ x, moments, 0, 0, 0, 0 }, .n = .{ @intCast(wide), 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
        try d.run(.shifted, rows * wide, .{ .p = .{ x, moments, shift_scale, out, 0, 0 }, .n = .{ @intCast(wide), nn.number(to_kind), 0, 0, 0, 0, 0, 0, 0, 0 } });
    }
    /// Each channel times its factor and plus its shift, f32.
    pub fn batch(self: *const Hand, x: u64, rows: u64, wide: u64, factor_shift: u64, out: u64) Error!void {
        return self.d.run(.normed, rows * wide, .{ .p = .{ x, factor_shift, out, 0, 0, 0 }, .n = .{ @intCast(wide), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    }

    /// out[row][output] = bias[output] + sum of x[row][k] * w[output][k]; x
    /// in the filter's kind. `out_line` 0: no gaps.
    pub fn apply(self: *const Hand, f: *const Filter, x: u64, rows: u64, x_line: u64, out: u64, out_line: u64) Error!void {
        const inner = f.places * f.in;
        std.debug.assert(f.bias == 0 or out_line == 0);
        if (f.kind == .f32 and self.d.card != null) {
            // (few channels: the tensor cores would not help)
            return self.s.run(.dot, rows * f.out, .{
                .p = .{ x, f.w, out, 0, f.bias, 0 },
                .n = .{ @intCast(rows), @intCast(f.out), @intCast(inner), 0, @intCast(if (x_line == 0) inner else x_line), @intCast(inner), @intCast(if (out_line == 0) f.out else out_line), 0, 0, 0 },
            });
        }
        try self.d.multiply(.{ .rows = rows, .inner = inner, .columns = f.out, .x = x, .w = f.w, .out = out, .x_line = x_line, .out_line = out_line, .kind = f.kind });
        if (f.bias != 0) try self.s.bias(out, f.bias, rows, f.out);
    }

    pub const Slide = struct {
        /// Rows of silence before the first one that are read.
        before: u64 = 0,
        stride: u64 = 1,
        apart: u64 = 1,
        /// Lengths of a row of x and of out; 0: no gaps.
        line: u64 = 0,
        out_line: u64 = 0,
        /// Each row of x counts so many times.
        zoom: u64 = 1,
    };
    /// A convolution along time of x[rows][in], f32, to out[made][out].
    pub fn slide(self: *const Hand, f: *const Filter, x: u64, rows: u64, made: u64, o: Slide, out: u64) Error!void {
        const d = self.d;
        const mark = d.used;
        defer d.used = mark;
        const inner = f.places * f.in;
        const some = @min(made, @max(1, reading / (inner * width(f.kind))));
        const read = try d.take(some * inner * width(f.kind));
        var first: u64 = 0;
        while (first < made) : (first += some) {
            const n = @min(some, made - first);
            try self.run(.unfold, n * inner, .{
                .p = .{ x, read, 0, 0, 0, 0 },
                .n = .{ @intCast(f.in), @intCast(f.places), @intCast(o.apart), @intCast(o.before), @intCast(rows), @intCast(o.stride), nn.number(f.kind), @intCast(if (o.line == 0) f.in else o.line), @intCast(first), @intCast(o.zoom) },
            });
            try self.apply(f, read, n, 0, out + first * (if (o.out_line == 0) f.out else o.out_line) * 4, o.out_line);
        }
    }
};

/// w[out][place][in].
pub const Filter = struct {
    w: u64 = 0,
    bias: u64 = 0,
    in: u64 = 0,
    out: u64 = 0,
    places: u64 = 1,
    kind: Type = .f32,
};

/// Attention with heads of 64 lanes over all tokens.
pub const Attention = struct {
    /// Queries, keys and values side by side.
    qkv: Filter,
    out: Filter,
    heads: u64,
    /// If not 0: values also go around the attention, each channel with what
    /// lies `memory_places / 2` tokens around (paper "SAN-M", 2006.01713).
    memory: u64 = 0,
    memory_places: u64 = 0,

    /// x[rows][width] normed, in the products' kind; out f32.
    pub fn run(a: *const Attention, h: *const Hand, x: u64, rows: u64, turns: u64, out: u64) Error!void {
        const d = h.d;
        const mark = d.used;
        defer d.used = mark;
        const line = a.heads * lanes;
        const each = a.heads * rows * kernels.wide;
        const y = try d.take(rows * 3 * line * 4);
        try h.apply(&a.qkv, x, rows, 0, y, 0);
        const q = try d.take(each * width(h.kind()));
        const k = try d.take(each * width(h.kind()));
        const v = try d.take(each * width(h.kind()));
        // The attention divides by the root of its lanes, which are twice as
        // many here, half of them empty.
        try split(h, y, turns, q, rows, a.heads, 0, @sqrt(2.0));
        try split(h, y, turns, k, rows, a.heads, line, 1);
        try split(h, y, 0, v, rows, a.heads, 2 * line, 1);
        const mixed = try d.take(rows * a.heads * kernels.wide * 4);
        try (nn.Attention{ .q = q, .k = k, .v = v, .heads = a.heads, .lanes = kernels.wide, .queries = rows, .keys = rows }).run(d, mixed);
        // (the queries are done with)
        try h.run(.gather, rows * line, .{ .p = .{ mixed, q, 0, 0, 0, 0 }, .n = .{ lanes, @intCast(a.heads), nn.number(h.kind()), 0, 0, 0, 0, 0, 0, 0 } });
        try h.apply(&a.out, q, rows, 0, out, 0);
        if (a.memory != 0) try h.run(.memory, rows * line, .{ .p = .{ y, a.memory, out, 0, 0, 0 }, .n = .{ @intCast(line), @intCast(rows), @intCast(3 * line), @intCast(2 * line), @intCast(a.memory_places), 0, 0, 0, 0, 0 } });
    }
    fn split(h: *const Hand, y: u64, turns: u64, out: u64, rows: u64, heads: u64, first: u64, by: f32) Error!void {
        return h.run(.part, heads * rows * kernels.wide, .{
            .p = .{ y, turns, out, 0, 0, 0 },
            .n = .{ lanes, @intCast(heads), @intCast(rows), nn.number(h.kind()), @intCast(first), @intCast(3 * heads * lanes), 0, 0, 0, 0 },
            .f = .{ by, 0 },
        });
    }
};

/// Room for the 2,489 names of s3gen.safetensors.
pub const File = gen.weights.SafetensorsOf(2560);

/// Brings weights to the device, or only counts the memory they take there.
pub const Loader = struct {
    h: *const Hand,
    file: *const File,
    /// Nothing is read or sent.
    count: bool = false,
    /// Told after each matrix: how many of the file's values are there.
    context: ?*anyopaque = null,
    say: ?*const fn (*anyopaque, u64) error{Cancelled}!void = null,
    values: u64 = 0,

    /// Memory needed beside the weights while they are brought in.
    pub const room = 1280 * 5120 * 4 + 4096;

    const longest = 8192;
    var line_room: [longest]f32 = undefined;
    var half_room: [longest]f16 = undefined;
    var lengths: [512]f32 = undefined;
    var places_of: [512 * 16]f32 = undefined;

    pub fn tell(l: *Loader, values: u64) Error!void {
        l.values += values;
        if (l.say) |f| try f(l.context.?, l.values);
    }
    fn put(l: *const Loader, to: u64, x: []const f32, kind: Type) Error!void {
        if (kind == .f32) return l.h.s.send(to, x);
        for (x, half_room[0..x.len]) |v, *y| y.* = @floatCast(v);
        return l.h.d.put(to, std.mem.sliceAsBytes(half_room[0..x.len]));
    }

    /// Matrices [each][in] with the same inputs, one below the other.
    /// `prefix` and a name of `names` make the tensor's name before ".weight".
    pub fn stack(l: *Loader, prefix: []const u8, comptime names: []const []const u8, comptime biased: []const bool, each: u64, in: u64) Error!Filter {
        return l.filterOf(prefix, names, biased, each, in, 1);
    }
    pub fn matrix(l: *Loader, prefix: []const u8, comptime name: []const u8, comptime biased: bool, out: u64, in: u64) Error!Filter {
        return l.filterOf(prefix, &.{name}, &.{biased}, out, in, 1);
    }
    /// A convolution; the file has [out][in][place].
    pub fn filter(l: *Loader, prefix: []const u8, comptime name: []const u8, comptime biased: bool, out: u64, in: u64, places: u64) Error!Filter {
        return l.filterOf(prefix, &.{name}, &.{biased}, out, in, places);
    }
    fn filterOf(l: *Loader, prefix: []const u8, comptime names: []const []const u8, comptime biased: []const bool, each: u64, in: u64, places: u64) Error!Filter {
        const d = l.h.d;
        const kind = l.h.kind();
        const n = each * in * places;
        var f: Filter = .{ .w = try d.take(names.len * n * width(kind)), .in = in, .out = names.len * each, .places = places, .kind = kind };
        const any = comptime for (biased) |b| {
            if (b) break true;
        } else false;
        if (any) f.bias = try d.take(f.out * 4);
        if (l.count) return f;
        inline for (names, biased, 0..) |name, b, i| {
            var buf: Name = .{};
            const whole = try buf.of("{s}{s}.weight", .{ prefix, name });
            // (a tensor of one place may be a matrix or a convolution)
            const t = l.file.tensor(whole, &.{ each, in, places }) catch |err| if (places != 1) return err else try l.file.tensor(whole, &.{ each, in });
            const mark = d.used;
            defer d.used = mark;
            const raw = try d.take(t.bytes.len);
            try d.put(raw, t.bytes);
            const to = f.w + i * n * width(kind);
            if (places == 1) {
                try d.run(.convert, n, .{ .p = .{ raw, to, 0, 0, 0, 0 }, .n = .{ nn.number(t.kind), nn.number(kind), 0, 0, 0, 0, 0, 0, 0, 0 } });
            } else try d.run(.filter, n, .{ .p = .{ raw, to, 0, 0, 0, 0 }, .n = .{ @intCast(in), @intCast(places), nn.number(t.kind), nn.number(kind), 0, 0, 0, 0, 0, 0 } });
            const x = line_room[0..@intCast(each)];
            if (b) {
                (try l.file.tensor(try buf.of("{s}{s}.bias", .{ prefix, name }), &.{each})).read(0, x);
            } else @memset(x, 0);
            if (any) try l.h.s.send(f.bias + i * each * 4, x);
            // The memory above the mark is used again at once.
            try d.breathe();
            try l.tell(n);
            gen.device.Pages.done(t.bytes);
        }
        return f;
    }

    /// Numbers as f32.
    pub fn vector(l: *Loader, prefix: []const u8, comptime name: []const u8, shape: []const u64) Error!u64 {
        var n: u64 = 1;
        for (shape) |x| n *= x;
        const to = try l.h.d.take(n * 4);
        if (l.count) return to;
        var buf: Name = .{};
        const t = try l.file.tensor(try buf.of("{s}{s}", .{ prefix, name }), shape);
        var from: u64 = 0;
        while (from < n) : (from += longest) {
            const x = line_room[0..@intCast(@min(longest, n - from))];
            t.read(from, x);
            try l.h.s.send(to + from * 4, x);
        }
        return to;
    }
    /// Shift and scale of a layer norm, one after the other, all times `by`.
    pub fn affine(l: *Loader, prefix: []const u8, comptime name: []const u8, wide: u64, by: f32) Error!u64 {
        const to = try l.h.d.take(wide * 8);
        if (l.count) return to;
        const n: usize = @intCast(wide);
        const x = line_room[0 .. 2 * n];
        var buf: Name = .{};
        (try l.file.tensor(try buf.of("{s}{s}.bias", .{ prefix, name }), &.{wide})).read(0, x[0..n]);
        (try l.file.tensor(try buf.of("{s}{s}.weight", .{ prefix, name }), &.{wide})).read(0, x[n..]);
        for (x) |*v| v.* *= by;
        try l.h.s.send(to, x);
        return to;
    }
    /// A batch norm as a factor and a shift for each channel, in turn; behind
    /// `wide` channels come zeros up to `line`.
    pub fn batch(l: *Loader, prefix: []const u8, comptime name: []const u8, wide: u64, line: u64) Error!u64 {
        const to = try l.h.d.take(line * 8);
        if (l.count) return to;
        const S = struct {
            var four: [4][1024]f32 = undefined;
        };
        const n: usize = @intCast(wide);
        var buf: Name = .{};
        inline for (.{ "weight", "bias", "running_mean", "running_var" }, 0..) |end, i| {
            (try l.file.tensor(try buf.of("{s}{s}." ++ end, .{ prefix, name }), &.{wide})).read(0, S.four[i][0..n]);
        }
        const x = line_room[0..@intCast(2 * line)];
        @memset(x, 0);
        for (0..n) |c| {
            const factor = S.four[0][c] / @sqrt(S.four[3][c] + 1e-5);
            x[2 * c] = factor;
            x[2 * c + 1] = S.four[1][c] - S.four[2][c] * factor;
        }
        try l.h.s.send(to, x);
        return to;
    }

    // Filters kept as a direction and a length for each first index (paper
    // "Weight Normalization", 1602.07868), multiplied once here.

    fn direction(l: *Loader, prefix: []const u8, shape: [3]u64) Error!Tensor {
        var buf: Name = .{};
        const v = try l.file.tensor(try buf.of("{s}.parametrizations.weight.original1", .{prefix}), &shape);
        const g = try l.file.tensor(try buf.of("{s}.parametrizations.weight.original0", .{prefix}), &.{ shape[0], 1, 1 });
        const n: usize = @intCast(shape[0]);
        g.read(0, lengths[0..n]);
        const each = shape[1] * shape[2];
        for (lengths[0..n], 0..) |*x, i| {
            var sum: f64 = 0;
            var some: [512]f32 = undefined;
            var from: u64 = 0;
            while (from < each) : (from += some.len) {
                const now = some[0..@intCast(@min(some.len, each - from))];
                v.read(i * each + from, now);
                for (now) |y| sum += @as(f64, y) * y;
            }
            x.* = if (sum > 0) @floatCast(@as(f64, x.*) / @sqrt(sum)) else 0;
        }
        return v;
    }
    /// The file's [out][in][place] as [out][place][in].
    pub fn wound(l: *Loader, prefix: []const u8, out: u64, in: u64, places: u64, kind: Type) Error!Filter {
        const each = in * places;
        var f: Filter = .{ .w = try l.h.d.take(out * each * width(kind)), .in = in, .out = out, .places = places, .kind = kind };
        f.bias = try l.vector(prefix, ".bias", &.{out});
        if (l.count) return f;
        const v = try l.direction(prefix, .{ out, in, places });
        for (0..@intCast(out)) |o| {
            for (0..@intCast(in)) |c| {
                var some: [16]f32 = undefined;
                v.read(o * each + c * places, some[0..@intCast(places)]);
                for (some[0..@intCast(places)], 0..) |x, j| line_room[@intCast(j * in + c)] = x * lengths[o];
            }
            try l.put(f.w + o * each * width(kind), line_room[0..@intCast(each)], kind);
        }
        try l.tell(v.values);
        gen.device.Pages.done(v.bytes);
        return f;
    }
    /// A transposed convolution of `places` places, `stride` apart, as a
    /// product: output u * out + o of row r is place r * stride + u, and what
    /// it reads are the rows up to r. The file has [in][out][place].
    pub fn spread(l: *Loader, prefix: []const u8, in: u64, out: u64, places: u64, stride: u64) Error!Filter {
        const kind = l.h.kind();
        const back = (places + stride - 1) / stride;
        var f: Filter = .{ .w = try l.h.d.take(stride * out * back * in * width(kind)), .in = in, .out = stride * out, .places = back, .kind = kind };
        // A bias for each output of the product: the same for each of a row.
        f.bias = try l.h.d.take(stride * out * 4);
        if (l.count) return f;
        const v = try l.direction(prefix, .{ in, out, places });
        const wide: usize = @intCast(in);
        const span: usize = @intCast(places);
        for (0..@intCast(out)) |o| {
            for (0..wide) |c| v.read((c * out + o) * places, places_of[c * span ..][0..span]);
            for (0..@intCast(stride)) |u| {
                const x = line_room[0..@intCast(back * in)];
                for (0..@intCast(back)) |row| {
                    const j = u + (back - 1 - row) * stride;
                    for (0..wide) |c| x[row * wide + c] = if (j < span) places_of[c * span + @as(usize, @intCast(j))] * lengths[c] else 0;
                }
                try l.put(f.w + (u * out + o) * back * in * width(kind), x, kind);
            }
        }
        var buf: Name = .{};
        const x = line_room[0..@intCast(out)];
        (try l.file.tensor(try buf.of("{s}.bias", .{prefix}), &.{out})).read(0, x);
        for (0..@intCast(stride)) |u| try l.h.s.send(f.bias + u * out * 4, x);
        try l.tell(v.values);
        gen.device.Pages.done(v.bytes);
        return f;
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

/// A hand on the processor for tests.
pub const Bench = struct {
    var pool: @import("task_pool").Pool = .{};
    var room: [4 << 20]u8 align(4096) = undefined;
    var device: Device = undefined;
    var it: Hand = undefined;

    pub fn hand() Error!*const Hand {
        device = .onProcessor(&pool, &room);
        try it.open(&device);
        return &it;
    }
    pub fn send(x: []const f32) Error!u64 {
        const to = try device.take(x.len * 4);
        try it.s.send(to, x);
        return to;
    }
    pub fn get(out: []f32, from: u64) Error!void {
        return device.get(std.mem.sliceAsBytes(out), from);
    }
};

test "voices: curves at known places" {
    const t = testing;
    const S = struct {
        fn at(c: Curve, x: f32) f32 {
            return kernels.bent(@intFromEnum(c), x, 0.1);
        }
    };
    // x * the normal distribution's share below x, from its tables.
    try t.expectApproxEqAbs(@as(f32, 0.8413447), S.at(.gelu, 1), 1e-6);
    try t.expectApproxEqAbs(@as(f32, -0.1586553), S.at(.gelu, -1), 1e-6);
    try t.expectApproxEqAbs(@as(f32, 1.9544997), S.at(.gelu, 2), 1e-6);
    try t.expectEqual(@as(f32, 0), S.at(.gelu, 0));
    for ([_]f32{ -8, -1, -0.2, 0, 0.5, 3, 30 }) |x| {
        const y: f64 = x;
        try t.expectApproxEqAbs(@as(f32, @floatCast(y * std.math.tanh(std.math.log1p(@exp(y))))), S.at(.mish, x), 3e-6);
        try t.expectApproxEqAbs(@as(f32, @floatCast(if (y < 0) @exp(y) - 1 else y)), S.at(.elu, x), 1e-6);
    }
    try t.expectApproxEqAbs(@as(f32, -0.2), S.at(.leaky, -2), 1e-7);
    try t.expectEqual(@as(f32, 2), S.at(.leaky, 2));
}

test "voices: a convolution with stride, distance and zoom, by hand" {
    const h = try Bench.hand();
    const in = 2;
    const out = 3;
    const places = 3;
    const rows = 9;
    var x: [rows * in]f32 = undefined;
    var w: [out * places * in]f32 = undefined;
    gen.schedule.noise(1, &x);
    gen.schedule.noise(2, &w);
    const bias = [out]f32{ 0.5, -1, 2 };
    const f: Filter = .{ .w = try Bench.send(&w), .bias = try Bench.send(&bias), .in = in, .out = out, .places = places };
    const from = try Bench.send(&x);
    const to = try h.d.take(64 * out * 4);
    for ([_]Hand.Slide{ .{ .before = 2 }, .{ .before = 1, .stride = 2 }, .{ .before = 3, .apart = 3 }, .{ .before = 4, .zoom = 2 } }) |o| {
        const made: usize = 5;
        try h.slide(&f, from, rows, made, o, to);
        var got: [made * out]f32 = undefined;
        try Bench.get(&got, to);
        for (0..made) |r| for (0..out) |c| {
            var y = bias[c];
            for (0..places) |j| {
                const place = @as(i64, @intCast(r * o.stride + j * o.apart)) - @as(i64, @intCast(o.before));
                if (place < 0) continue;
                const row = @as(usize, @intCast(place)) / @as(usize, @intCast(o.zoom));
                if (row >= rows) continue;
                for (0..in) |k| y += w[(c * places + j) * in + k] * x[row * in + k];
            }
            try testing.expectApproxEqAbs(y, got[r * out + c], 1e-5);
        };
    }
}
