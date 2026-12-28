//! Layers for nets that look at a picture once, on the processor: no device,
//! no kernels, whole features in main memory. Cut-outs and masks from words
//! are made with them; see cutout.sig and clipseg.sig.
//!
//! Features lie as [high][wide][channels] of f32. A layer reads its numbers
//! from the file, unfolds them to f32 in the worker's memory, and gives that
//! back when it is done, so no net is ever held as a whole.
const std = @import("std");
const Pool = @import("task_pool").Pool;
const weights = @import("weights.sig");

pub const File = weights.SafetensorsOf(1024);
pub const Error = error{ WrongModel, OutOfMemory, Cancelled };

const lanes = 8;
const F = @Vector(lanes, f32);

/// Features.
pub const Map = struct {
    h: usize,
    w: usize,
    c: usize,
    x: []f32,

    pub fn at(m: Map, y: usize, x: usize) []f32 {
        return m.x[(y * m.w + x) * m.c ..][0..m.c];
    }
    pub fn line(m: Map, y: usize) []f32 {
        return m.x[y * m.w * m.c ..][0 .. m.w * m.c];
    }
    /// The same numbers seen as a list of `h * w` tokens.
    pub fn tokens(m: Map) Map {
        return .{ .h = 1, .w = m.h * m.w, .c = m.c, .x = m.x };
    }
};

/// Asked after each layer: true stops the net.
pub const Watch = struct {
    context: ?*anyopaque = null,
    ask: ?*const fn (context: ?*anyopaque, layers_done: u32) bool = null,
};

pub const Worker = struct {
    pool: *Pool,
    memory: []align(4096) u8,
    used: usize = 0,
    peak: usize = 0,
    watch: Watch = .{},
    layers_done: u32 = 0,
    /// For comparing with another implementation: what stands between parts.
    look: ?*const fn (stage: []const u8, m: Map) void = null,

    pub fn takeOf(self: *Worker, comptime T: type, n: usize) Error![]T {
        const from = self.used;
        const bytes = std.mem.alignForward(usize, n * @sizeOf(T), 64);
        if (bytes > self.memory.len - from) return error.OutOfMemory;
        self.used = from + bytes;
        self.peak = @max(self.peak, self.used);
        const part: []align(@alignOf(T)) u8 = @alignCast(self.memory[from..][0 .. n * @sizeOf(T)]);
        return std.mem.bytesAsSlice(T, part);
    }
    pub fn take(self: *Worker, n: usize) Error![]f32 {
        return self.takeOf(f32, n);
    }
    pub fn map(self: *Worker, h: usize, w: usize, c: usize) Error!Map {
        return .{ .h = h, .w = w, .c = c, .x = try self.take(h * w * c) };
    }
    pub fn told(self: *Worker) Error!void {
        self.layers_done += 1;
        if (self.watch.ask) |ask| if (ask(self.watch.context, self.layers_done)) return error.Cancelled;
    }

    pub fn show(self: *const Worker, stage: []const u8, m: Map) void {
        if (self.look) |look| look(stage, m);
    }

    /// `job.run(part, scratch)` for every part, on all threads; each thread
    /// has `each` numbers of scratch.
    pub fn share(self: *Worker, parts: usize, each: usize, job: anytype) Error!void {
        const Job = @typeInfo(@TypeOf(job)).pointer.child;
        const Shared = struct {
            job: *const Job,
            next: *std.atomic.Value(usize),
            parts: usize,
            each: usize,
            scratch: []f32,
            pub fn run(s: *const @This(), thread: usize) void {
                const own = s.scratch[thread * s.each ..][0..s.each];
                while (true) {
                    const part = s.next.fetchAdd(1, .monotonic);
                    if (part >= s.parts) return;
                    s.job.run(part, own);
                }
            }
        };
        const mark = self.used;
        defer self.used = mark;
        const threads = @min(parts, self.pool.helpers + 1);
        // On lines of the cache of their own.
        const room = std.mem.alignForward(usize, each, 16);
        var next: std.atomic.Value(usize) = .init(0);
        const shared: Shared = .{ .job = job, .next = &next, .parts = parts, .each = room, .scratch = try self.take(threads * room) };
        self.pool.each(threads, &shared);
    }

    /// The numbers of one tensor as f32.
    pub fn numbers(self: *Worker, file: *const File, shape: []const u64, comptime name: []const u8, args: anytype) Error![]f32 {
        var room: weights.Name = .{};
        const t = try file.tensor(try room.of(name, args), shape);
        if (t.kind != .f16 and t.kind != .bf16 and t.kind != .f32) return weights.wrong(name ++ " is of another kind", args);
        const out = try self.take(@intCast(t.values));
        const Unfold = struct {
            t: *const weights.Tensor,
            out: []f32,
            const each = 64 << 10;
            pub fn run(u: *const @This(), part: usize, _: []f32) void {
                const from = part * each;
                const to = u.out[from..@min(u.out.len, from + each)];
                if (u.t.kind == .f32) return @memcpy(std.mem.sliceAsBytes(to), u.t.bytes[from * 4 ..][0 .. to.len * 4]);
                if (u.t.kind == .bf16) {
                    for (to, 0..) |*x, i| x.* = @bitCast(@as(u32, std.mem.readInt(u16, u.t.bytes[(from + i) * 2 ..][0..2], .little)) << 16);
                    return;
                }
                const in: []const f16 = @alignCast(std.mem.bytesAsSlice(f16, @as([]align(2) const u8, @alignCast(u.t.bytes[from * 2 ..][0 .. to.len * 2]))));
                var i: usize = 0;
                while (i + lanes <= to.len) : (i += lanes) to[i..][0..lanes].* = @as(F, @floatCast(@as(@Vector(lanes, f16), in[i..][0..lanes].*)));
                while (i < to.len) : (i += 1) to[i] = in[i];
            }
        };
        const job: Unfold = .{ .t = &t, .out = out };
        try self.share((out.len + Unfold.each - 1) / Unfold.each, 0, &job);
        for (out) |x| if (!std.math.isFinite(x)) return weights.wrong(name ++ " holds broken numbers", args);
        return out;
    }

    // ── Layers ──────────────────────────────────────────────────────────────

    /// Each token times a matrix [out][in], and a bias if there is one.
    pub fn dense(self: *Worker, in: Map, out: Map, matrix: []const f32, bias: ?[]const f32) Error!void {
        const Job = struct {
            in: Map,
            out: Map,
            matrix: []const f32,
            bias: ?[]const f32,
            const each = 24;
            pub fn run(j: *const @This(), part: usize, _: []f32) void {
                const from = part * each;
                const n = @min(each, j.in.h * j.in.w - from);
                const to = j.out.x[from * j.out.c ..][0 .. n * j.out.c];
                clear(to, j.out.c, j.bias);
                dots(to.ptr, j.out.c, j.in.x.ptr + from * j.in.c, j.in.c, n, j.matrix.ptr, j.in.c, j.out.c, j.in.c);
            }
        };
        std.debug.assert(in.h * in.w == out.h * out.w and matrix.len == in.c * out.c);
        const job: Job = .{ .in = in, .out = out, .matrix = matrix, .bias = bias };
        try self.share((in.h * in.w + Job.each - 1) / Job.each, 0, &job);
    }
    /// `name`.weight and, if `biased`, `name`.bias.
    pub fn linear(self: *Worker, file: *const File, in: Map, out: Map, biased: bool, comptime name: []const u8, args: anytype) Error!void {
        const mark = self.used;
        defer self.used = mark;
        const matrix = try self.numbers(file, &.{ out.c, in.c }, name ++ ".weight", args);
        const bias = if (biased) try self.numbers(file, &.{out.c}, name ++ ".bias", args) else null;
        try self.dense(in, out, matrix, bias);
    }

    /// Adds to `out` each token of `in` times a part of a matrix: the columns
    /// from `first` on of rows of `long` numbers.
    pub fn denseOnto(self: *Worker, in: Map, out: Map, matrix: []const f32, first: usize, long: usize) Error!void {
        const Job = struct {
            in: Map,
            out: Map,
            matrix: [*]const f32,
            long: usize,
            const each = 24;
            pub fn run(j: *const @This(), part: usize, _: []f32) void {
                const from = part * each;
                const n = @min(each, j.in.h * j.in.w - from);
                dots(j.out.x.ptr + from * j.out.c, j.out.c, j.in.x.ptr + from * j.in.c, j.in.c, n, j.matrix, j.long, j.out.c, j.in.c);
            }
        };
        std.debug.assert(in.h * in.w == out.h * out.w and matrix.len == long * out.c and first + in.c <= long);
        const job: Job = .{ .in = in, .out = out, .matrix = matrix.ptr + first, .long = long };
        try self.share((in.h * in.w + Job.each - 1) / Job.each, 0, &job);
    }

    /// The two matrices after attention: `onto` gains `name`.fc2 of the bent
    /// `name`.fc1 of `in`.
    pub fn feed(self: *Worker, file: *const File, in: Map, onto: Map, inner: usize, kind: Bend, comptime name: []const u8, args: anytype) Error!void {
        const mark = self.used;
        defer self.used = mark;
        const Job = struct {
            in: Map,
            onto: Map,
            inner: usize,
            kind: Bend,
            wide: []const f32,
            wide_bias: []const f32,
            back: []const f32,
            back_bias: []const f32,
            const each = 12;
            pub fn run(j: *const @This(), part: usize, scratch: []f32) void {
                const c = j.in.c;
                const from = part * each;
                const n = @min(each, j.in.h * j.in.w - from);
                const between = scratch[0 .. n * j.inner];
                clear(between, j.inner, j.wide_bias);
                dots(between.ptr, j.inner, j.in.x.ptr + from * c, c, n, j.wide.ptr, c, j.inner, c);
                switch (j.kind) {
                    inline else => |k| bent(k, between),
                }
                const to = j.onto.x[from * c ..][0 .. n * c];
                for (0..n) |i| add(to[i * c ..][0..c], j.back_bias, 1);
                dots(to.ptr, c, between.ptr, j.inner, n, j.back.ptr, j.inner, c, j.inner);
            }
        };
        const c = in.c;
        const job: Job = .{
            .in = in,
            .onto = onto,
            .inner = inner,
            .kind = kind,
            .wide = try self.numbers(file, &.{ inner, c }, name ++ ".fc1.weight", args),
            .wide_bias = try self.numbers(file, &.{inner}, name ++ ".fc1.bias", args),
            .back = try self.numbers(file, &.{ c, inner }, name ++ ".fc2.weight", args),
            .back_bias = try self.numbers(file, &.{c}, name ++ ".fc2.bias", args),
        };
        try self.share((in.h * in.w + Job.each - 1) / Job.each, Job.each * inner, &job);
    }

    pub const Shape = struct { k: usize, stride: usize = 1, pad: usize = 0, biased: bool = true };

    /// The matrix [out][in][k][k] of a convolution as [out][k][k][in].
    pub fn kernel(self: *Worker, file: *const File, in: usize, out: usize, k: usize, comptime name: []const u8, args: anytype) Error![]f32 {
        const to = try self.take(out * in * k * k);
        const mark = self.used;
        defer self.used = mark;
        const from = try self.numbers(file, &.{ out, in, k, k }, name ++ ".weight", args);
        for (0..out) |o| for (0..in) |c| for (0..k * k) |i| {
            to[(o * k * k + i) * in + c] = from[(o * in + c) * k * k + i];
        };
        return to;
    }
    pub fn conv(self: *Worker, file: *const File, in: Map, out: Map, shape: Shape, comptime name: []const u8, args: anytype) Error!void {
        const mark = self.used;
        defer self.used = mark;
        const matrix = try self.kernel(file, in.c, out.c, shape.k, name, args);
        const bias = if (shape.biased) try self.numbers(file, &.{out.c}, name ++ ".bias", args) else null;
        try self.convolve(in, out, shape, matrix, bias);
    }
    /// `matrix` as `kernel` gives it. Zeros lie around the features.
    pub fn convolve(self: *Worker, in: Map, out: Map, shape: Shape, matrix: []const f32, bias: ?[]const f32) Error!void {
        if (shape.k == 1 and shape.stride == 1) return self.dense(in, out, matrix, bias);
        const Job = struct {
            in: Map,
            out: Map,
            s: Shape,
            matrix: []const f32,
            bias: ?[]const f32,
            const each = 6;
            pub fn run(j: *const @This(), y: usize, patches: []f32) void {
                const c = j.in.c;
                const k = j.s.k;
                const long = k * k * c;
                var x: usize = 0;
                while (x < j.out.w) : (x += each) {
                    const n = @min(each, j.out.w - x);
                    for (0..n) |i| for (0..k) |v| {
                        const to = patches[i * long + v * k * c ..][0 .. k * c];
                        const row = y * j.s.stride + v;
                        const left = (x + i) * j.s.stride;
                        if (row < j.s.pad or row - j.s.pad >= j.in.h) {
                            @memset(to, 0);
                        } else if (left >= j.s.pad and left - j.s.pad + k <= j.in.w) {
                            @memcpy(to, j.in.x[((row - j.s.pad) * j.in.w + left - j.s.pad) * c ..][0 .. k * c]);
                        } else for (0..k) |u| {
                            const one = to[u * c ..][0..c];
                            if (left + u < j.s.pad or left + u - j.s.pad >= j.in.w) @memset(one, 0) else @memcpy(one, j.in.at(row - j.s.pad, left + u - j.s.pad));
                        }
                    };
                    const to = j.out.x[(y * j.out.w + x) * j.out.c ..][0 .. n * j.out.c];
                    clear(to, j.out.c, j.bias);
                    dots(to.ptr, j.out.c, patches.ptr, long, n, j.matrix.ptr, long, j.out.c, long);
                }
            }
        };
        std.debug.assert(out.h == (in.h + 2 * shape.pad - shape.k) / shape.stride + 1 and out.w == (in.w + 2 * shape.pad - shape.k) / shape.stride + 1);
        const job: Job = .{ .in = in, .out = out, .s = shape, .matrix = matrix, .bias = bias };
        try self.share(out.h, Job.each * shape.k * shape.k * in.c, &job);
    }

    /// A convolution whose places are moved by `offsets` (for each of the k x k
    /// places first down, then right) and weighed by `shares` (Zhu et al.,
    /// "Deformable ConvNets v2", equation 1). Between places it goes over
    /// evenly; zeros lie around the features.
    pub fn deformed(self: *Worker, in: Map, out: Map, k: usize, matrix: []const f32, offsets: Map, shares: Map) Error!void {
        const Job = struct {
            in: Map,
            out: Map,
            k: usize,
            matrix: []const f32,
            offsets: Map,
            shares: Map,
            const each = 6;
            pub fn run(j: *const @This(), y: usize, patches: []f32) void {
                const c = j.in.c;
                const side = j.k;
                const long = side * side * c;
                const pad: f32 = @floatFromInt(side / 2);
                var x: usize = 0;
                while (x < j.out.w) : (x += each) {
                    const n = @min(each, j.out.w - x);
                    for (0..n) |i| {
                        const moved = j.offsets.at(y, x + i);
                        const share_ = j.shares.at(y, x + i);
                        for (0..side * side) |p| {
                            const v = @as(f32, @floatFromInt(y + p / side)) - pad + moved[2 * p];
                            const u = @as(f32, @floatFromInt(x + i + p % side)) - pad + moved[2 * p + 1];
                            j.sample(v, u, share_[p], patches[i * long + p * c ..][0..c]);
                        }
                    }
                    const to = j.out.x[(y * j.out.w + x) * j.out.c ..][0 .. n * j.out.c];
                    @memset(to, 0);
                    dots(to.ptr, j.out.c, patches.ptr, long, n, j.matrix.ptr, long, j.out.c, long);
                }
            }
            fn sample(j: *const @This(), v: f32, u: f32, share_: f32, to: []f32) void {
                @memset(to, 0);
                const high: f32 = @floatFromInt(j.in.h);
                const wide: f32 = @floatFromInt(j.in.w);
                // Also false for what is no number.
                if (!(v > -1 and v < high and u > -1 and u < wide)) return;
                const top = @floor(v);
                const left = @floor(u);
                for ([_]f32{ top, top + 1 }, [_]f32{ 1 - (v - top), v - top }) |row, down| for ([_]f32{ left, left + 1 }, [_]f32{ 1 - (u - left), u - left }) |column, across| {
                    if (row < 0 or row >= high or column < 0 or column >= wide) continue;
                    add(to, j.in.at(@intFromFloat(row), @intFromFloat(column)), down * across * share_);
                };
            }
        };
        const job: Job = .{ .in = in, .out = out, .k = k, .matrix = matrix, .offsets = offsets, .shares = shares };
        try self.share(out.h, Job.each * k * k * in.c, &job);
    }

    /// PyTorch's ConvTranspose2d whose stride is its side, so that no places
    /// overlap: each token becomes k x k of them.
    pub fn unfold(self: *Worker, file: *const File, in: Map, out: Map, k: usize, comptime name: []const u8, args: anytype) Error!void {
        const mark = self.used;
        defer self.used = mark;
        std.debug.assert(out.h == in.h * k and out.w == in.w * k);
        const from = try self.numbers(file, &.{ in.c, out.c, k, k }, name ++ ".weight", args);
        const bias = try self.numbers(file, &.{out.c}, name ++ ".bias", args);
        const all = k * k * out.c;
        const matrix = try self.take(all * in.c);
        for (0..k * k) |p| for (0..out.c) |o| for (0..in.c) |c| {
            matrix[(p * out.c + o) * in.c + c] = from[(c * out.c + o) * k * k + p];
        };
        const some = try self.map(in.h, in.w, all);
        try self.dense(in, some, matrix, null);
        for (0..out.h) |y| for (0..out.w) |x| {
            const p = (y % k) * k + x % k;
            for (out.at(y, x), some.at(y / k, x / k)[p * out.c ..][0..out.c], bias) |*to, v, b| to.* = v + b;
        };
    }

    /// Each token evened out by itself.
    pub fn layerNorm(self: *Worker, file: *const File, m: Map, eps: f32, comptime name: []const u8, args: anytype) Error!void {
        const mark = self.used;
        defer self.used = mark;
        const Job = struct {
            m: Map,
            scale: []const f32,
            shift: []const f32,
            eps: f32,
            const each = 256;
            pub fn run(j: *const @This(), part: usize, _: []f32) void {
                @setFloatMode(.optimized);
                const c = j.m.c;
                const n: f32 = @floatFromInt(c);
                for (part * each..@min(j.m.h * j.m.w, (part + 1) * each)) |i| {
                    const x = j.m.x[i * c ..][0..c];
                    var sum: f32 = 0;
                    for (x) |v| sum += v;
                    const middle = sum / n;
                    var off: f32 = 0;
                    for (x) |v| off += (v - middle) * (v - middle);
                    const by = 1 / @sqrt(off / n + j.eps);
                    for (x, j.scale, j.shift) |*v, s, b| v.* = (v.* - middle) * by * s + b;
                }
            }
        };
        const job: Job = .{ .m = m, .eps = eps, .scale = try self.numbers(file, &.{m.c}, name ++ ".weight", args), .shift = try self.numbers(file, &.{m.c}, name ++ ".bias", args) };
        try self.share((m.h * m.w + Job.each - 1) / Job.each, 0, &job);
    }
    /// Each channel evened out by what was seen in training; then what is
    /// below zero is cut off if `cut`.
    pub fn batchNorm(self: *Worker, file: *const File, m: Map, cut: bool, comptime name: []const u8, args: anytype) Error!void {
        const mark = self.used;
        defer self.used = mark;
        const scale = try self.numbers(file, &.{m.c}, name ++ ".weight", args);
        const shift = try self.numbers(file, &.{m.c}, name ++ ".bias", args);
        const middle = try self.numbers(file, &.{m.c}, name ++ ".running_mean", args);
        const spread = try self.numbers(file, &.{m.c}, name ++ ".running_var", args);
        for (scale, shift, middle, spread) |*s, *b, u, v| {
            s.* /= @sqrt(v + 1e-5);
            b.* -= u * s.*;
        }
        const Job = struct {
            m: Map,
            scale: []const f32,
            shift: []const f32,
            cut: bool,
            pub fn run(j: *const @This(), y: usize, _: []f32) void {
                const row = j.m.line(y);
                const least: f32 = if (j.cut) 0 else -std.math.floatMax(f32);
                for (0..j.m.w) |x| for (row[x * j.m.c ..][0..j.m.c], j.scale, j.shift) |*v, s, b| {
                    v.* = @max(least, v.* * s + b);
                };
            }
        };
        const job: Job = .{ .m = m, .scale = scale, .shift = shift, .cut = cut };
        try self.share(m.h, 0, &job);
    }

    pub const Bend = enum { gelu, quick_gelu, relu, sigmoid, silu };
    pub fn bend(self: *Worker, x: []f32, kind: Bend) Error!void {
        const Job = struct {
            x: []f32,
            kind: Bend,
            const each = 32 << 10;
            pub fn run(j: *const @This(), part: usize, _: []f32) void {
                const from = part * each;
                switch (j.kind) {
                    inline else => |k| bent(k, j.x[from..@min(j.x.len, from + each)]),
                }
            }
        };
        const job: Job = .{ .x = x, .kind = kind };
        try self.share((x.len + Job.each - 1) / Job.each, 0, &job);
    }

    /// Between the outermost places evenly (PyTorch's bilinear with
    /// align_corners), larger or smaller.
    pub fn stretch(self: *Worker, in: Map, out: Map) Error!void {
        std.debug.assert(in.c == out.c);
        const Job = struct {
            in: Map,
            out: Map,
            pub fn run(j: *const @This(), y: usize, _: []f32) void {
                const down = place(y, j.in.h, j.out.h);
                for (0..j.out.w) |x| {
                    const across = place(x, j.in.w, j.out.w);
                    const to = j.out.at(y, x);
                    blend(to, j.in.at(down.low, across.low), j.in.at(down.low, across.high), j.in.at(down.high, across.low), j.in.at(down.high, across.high), down.share, across.share);
                }
            }
        };
        const job: Job = .{ .in = in, .out = out };
        try self.share(out.h, 0, &job);
    }
};

/// `from` as the channels of `to` from `first` on.
pub fn put(from: Map, to: Map, first: usize) void {
    std.debug.assert(from.h == to.h and from.w == to.w and first + from.c <= to.c);
    for (0..from.h * from.w) |i| @memcpy(to.x[i * to.c + first ..][0..from.c], from.x[i * from.c ..][0..from.c]);
}

const Place = struct { low: usize, high: usize, share: f32 };
fn place(i: usize, in: usize, out: usize) Place {
    if (out == 1 or in == 1) return .{ .low = 0, .high = 0, .share = 0 };
    const at = @as(f32, @floatFromInt(i)) * (@as(f32, @floatFromInt(in - 1)) / @as(f32, @floatFromInt(out - 1)));
    const low = @min(in - 1, @as(usize, @intFromFloat(at)));
    return .{ .low = low, .high = @min(in - 1, low + 1), .share = at - @as(f32, @floatFromInt(low)) };
}
fn blend(to: []f32, a: []const f32, b: []const f32, c: []const f32, d: []const f32, down: f32, across: f32) void {
    const wa = (1 - down) * (1 - across);
    const wb = (1 - down) * across;
    const wc = down * (1 - across);
    const wd = down * across;
    for (to, a, b, c, d) |*t, x, y, z, w| t.* = x * wa + y * wb + z * wc + w * wd;
}
pub fn add(to: []f32, from: []const f32, by: f32) void {
    for (to, from) |*t, x| t.* += x * by;
}
/// Zeros, or the biases for each token.
pub fn clear(to: []f32, c: usize, bias: ?[]const f32) void {
    const b = bias orelse return @memset(to, 0);
    var i: usize = 0;
    while (i < to.len) : (i += c) @memcpy(to[i..][0..c], b[0..c]);
}

/// Adds to out[i * out_step + j] the product of row i of `a` and row j of
/// `b`, for `na` and `nb` rows of `len` numbers.
pub fn dots(out: [*]f32, out_step: usize, a: [*]const f32, a_step: usize, na: usize, b: [*]const f32, b_step: usize, nb: usize, len: usize) void {
    // Short enough that the rows at work stay in the nearest cache.
    const chunk = 1024;
    var from: usize = 0;
    while (from < len) : (from += chunk) {
        const n = @min(chunk, len - from);
        var j: usize = 0;
        while (j < nb) {
            const four = nb - j >= 4;
            var i: usize = 0;
            while (i < na) {
                const three = na - i >= 3;
                const to = out + i * out_step + j;
                const x = a + i * a_step + from;
                const y = b + j * b_step + from;
                if (three) {
                    if (four) tile(3, 4, to, out_step, x, a_step, y, b_step, n) else tile(3, 1, to, out_step, x, a_step, y, b_step, n);
                } else {
                    if (four) tile(1, 4, to, out_step, x, a_step, y, b_step, n) else tile(1, 1, to, out_step, x, a_step, y, b_step, n);
                }
                i += if (three) 3 else 1;
            }
            j += if (four) 4 else 1;
        }
    }
}
fn tile(comptime na: usize, comptime nb: usize, out: [*]f32, out_step: usize, a: [*]const f32, a_step: usize, b: [*]const f32, b_step: usize, len: usize) void {
    @setFloatMode(.optimized);
    const none: F = @splat(0);
    var sums: [na * nb]F = @splat(none);
    var k: usize = 0;
    while (k + lanes <= len) : (k += lanes) {
        inline for (0..nb) |j| {
            const y: F = (b + j * b_step + k)[0..lanes].*;
            inline for (0..na) |i| sums[i * nb + j] += y * @as(F, (a + i * a_step + k)[0..lanes].*);
        }
    }
    inline for (0..na) |i| inline for (0..nb) |j| {
        var sum = @reduce(.Add, sums[i * nb + j]);
        for (k..len) |r| sum += (a + i * a_step)[r] * (b + j * b_step)[r];
        out[i * out_step + j] += sum;
    };
}

/// e to the power of each, for f32, by Moshier's Cephes (expf.c): the power
/// of two apart, a polynomial for the rest.
pub fn exp(x_: F) F {
    const x = @min(@max(x_, @as(F, @splat(-87.3))), @as(F, @splat(88)));
    const n = @floor(x * @as(F, @splat(1.44269504088896341)) + @as(F, @splat(0.5)));
    const r = x - n * @as(F, @splat(0.693359375)) - n * @as(F, @splat(-2.12194440e-4));
    var y: F = @splat(1.9875691500e-4);
    inline for (.{ 1.3981999507e-3, 8.3334519073e-3, 4.1665795894e-2, 1.6666665459e-1, 5.0000001201e-1 }) |c| y = y * r + @as(F, @splat(c));
    y = y * r * r + r + @as(F, @splat(1));
    const whole: @Vector(lanes, i32) = @intFromFloat(n);
    const two: F = @bitCast((whole + @as(@Vector(lanes, i32), @splat(127))) << @as(@Vector(lanes, u5), @splat(23)));
    return y * two;
}
/// The error function to 1.5e-7, by Abramowitz and Stegun, "Handbook of
/// Mathematical Functions", 7.1.26.
fn erf(x: F) F {
    const one: F = @splat(1);
    const a = @abs(x);
    const t = one / (one + @as(F, @splat(0.3275911)) * a);
    var y: F = @splat(1.061405429);
    inline for (.{ -1.453152027, 1.421413741, -0.284496736, 0.254829592 }) |c| y = y * t + @as(F, @splat(c));
    const r = one - y * t * exp(-a * a);
    return @select(f32, x < @as(F, @splat(0)), -r, r);
}
fn bent(comptime kind: Worker.Bend, x: []f32) void {
    const Do = struct {
        fn one(v: F) F {
            const none: F = @splat(0);
            const full: F = @splat(1);
            return switch (kind) {
                .relu => @max(none, v),
                .sigmoid => full / (full + exp(-v)),
                .silu => v / (full + exp(-v)),
                .quick_gelu => v / (full + exp(v * @as(F, @splat(-1.702)))),
                .gelu => v * @as(F, @splat(0.5)) * (full + erf(v * @as(F, @splat(std.math.sqrt1_2)))),
            };
        }
    };
    var i: usize = 0;
    while (i + lanes <= x.len) : (i += lanes) x[i..][0..lanes].* = Do.one(x[i..][0..lanes].*);
    if (i == x.len) return;
    var rest: [lanes]f32 = @splat(0);
    @memcpy(rest[0 .. x.len - i], x[i..]);
    rest = Do.one(rest);
    @memcpy(x[i..], rest[0 .. x.len - i]);
}
/// Makes shares of a whole out of `x`.
pub fn softmax(x: []f32) void {
    var most: f32 = -std.math.floatMax(f32);
    for (x) |v| most = @max(most, v);
    var sum: f32 = 0;
    var i: usize = 0;
    while (i + lanes <= x.len) : (i += lanes) {
        const y = exp(@as(F, x[i..][0..lanes].*) - @as(F, @splat(most)));
        x[i..][0..lanes].* = y;
        sum += @reduce(.Add, y);
    }
    while (i < x.len) : (i += 1) {
        x[i] = @exp(x[i] - most);
        sum += x[i];
    }
    for (x) |*v| v.* /= sum;
}

/// Attention of `n` tokens with `heads` heads, on one thread. `qkv` holds
/// the lists [n][c] of what is asked, what is offered and what is given; the
/// result comes as [n][c] in `out`, before its last matrix. `scratch` holds
/// `attendRoom` numbers. `context.bias(head, scores)` changes the scores
/// [n][n] before shares are made of them.
pub fn attend(n: usize, c: usize, heads: usize, qkv: [3][]const f32, out: []f32, scratch: []f32, context: anytype) void {
    for (0..heads) |h| attendOne(n, c, c / heads, h, qkv, out, scratch, context);
}
/// One head alone; the others can be on other threads.
pub fn attendOne(n: usize, c: usize, wide: usize, h: usize, qkv: [3][]const f32, out: []f32, scratch: []f32, context: anytype) void {
    const q = scratch[0 .. n * wide];
    const k = scratch[n * wide ..][0 .. n * wide];
    // Turned, so that a row holds one channel of all tokens.
    const v = scratch[2 * n * wide ..][0 .. n * wide];
    const mixed = scratch[3 * n * wide ..][0 .. n * wide];
    const scores = scratch[4 * n * wide ..][0 .. n * n];
    const by = 1 / @sqrt(@as(f32, @floatFromInt(wide)));
    for (0..n) |i| {
        for (q[i * wide ..][0..wide], qkv[0][i * c + h * wide ..][0..wide]) |*to, x| to.* = x * by;
        @memcpy(k[i * wide ..][0..wide], qkv[1][i * c + h * wide ..][0..wide]);
        for (qkv[2][i * c + h * wide ..][0..wide], 0..) |x, j| v[j * n + i] = x;
    }
    @memset(scores, 0);
    dots(scores.ptr, n, q.ptr, wide, n, k.ptr, wide, n, wide);
    context.bias(h, scores);
    for (0..n) |i| softmax(scores[i * n ..][0..n]);
    @memset(mixed, 0);
    dots(mixed.ptr, wide, scores.ptr, n, n, v.ptr, n, wide, n);
    for (0..n) |i| @memcpy(out[i * c + h * wide ..][0..wide], mixed[i * wide ..][0..wide]);
}
pub fn attendRoom(n: usize, wide: usize) usize {
    return 4 * n * wide + n * n;
}

// ── Pictures ────────────────────────────────────────────────────────────────

pub const Filter = enum { bilinear, bicubic };

/// Resizes 8-bit pixels by Pillow's rules (Resample.c): the filter widens
/// when it shrinks, its weights beyond the border are left out, rows come
/// first, and each pass is rounded. `work` holds `resizeRoom` bytes.
pub fn resize(filter: Filter, comptime channels: usize, in: []const u8, high: usize, wide: usize, out: []u8, to_high: usize, to_wide: usize, work: []u8) void {
    const between = work[0 .. high * to_wide * channels];
    const V = @Vector(channels, f32);
    for (0..to_wide) |x| {
        const taps: Taps = .of(filter, x, wide, to_wide);
        for (0..high) |y| {
            var sum: V = @splat(0);
            for (taps.first..taps.end) |u| sum += @as(V, @splat(taps.weight(u))) * @as(V, @floatFromInt(@as(@Vector(channels, u8), in[(y * wide + u) * channels ..][0..channels].*)));
            between[(y * to_wide + x) * channels ..][0..channels].* = round(channels, sum);
        }
    }
    for (0..to_high) |y| {
        const taps: Taps = .of(filter, y, high, to_high);
        for (0..to_wide) |x| {
            var sum: V = @splat(0);
            for (taps.first..taps.end) |u| sum += @as(V, @splat(taps.weight(u))) * @as(V, @floatFromInt(@as(@Vector(channels, u8), between[(u * to_wide + x) * channels ..][0..channels].*)));
            out[(y * to_wide + x) * channels ..][0..channels].* = round(channels, sum);
        }
    }
}
pub fn resizeRoom(channels: usize, high: usize, to_wide: usize) usize {
    return high * to_wide * channels;
}
fn round(comptime channels: usize, x: @Vector(channels, f32)) [channels]u8 {
    const V = @Vector(channels, f32);
    return @as(@Vector(channels, u8), @intFromFloat(@min(@max(@floor(x + @as(V, @splat(0.5))), @as(V, @splat(0))), @as(V, @splat(255)))));
}
const Taps = struct {
    filter: Filter,
    first: usize,
    end: usize,
    middle: f64,
    by: f64,
    sum: f64,

    fn of(filter: Filter, i: usize, in: usize, out: usize) Taps {
        const scale = @as(f64, @floatFromInt(in)) / @as(f64, @floatFromInt(out));
        const wider = @max(1, scale);
        const reach = wider * @as(f64, if (filter == .bilinear) 1 else 2);
        const middle = (@as(f64, @floatFromInt(i)) + 0.5) * scale;
        var t: Taps = .{ .filter = filter, .middle = middle, .by = 1 / wider, .sum = 1, .first = @intFromFloat(@max(0, @trunc(middle - reach + 0.5))), .end = @min(in, @as(usize, @intFromFloat(@trunc(middle + reach + 0.5)))) };
        var sum: f64 = 0;
        for (t.first..t.end) |u| sum += t.raw(u);
        t.sum = sum;
        return t;
    }
    fn raw(t: *const Taps, u: usize) f64 {
        const x = @abs((@as(f64, @floatFromInt(u)) + 0.5 - t.middle) * t.by);
        if (t.filter == .bilinear) return @max(0, 1 - x);
        if (x < 1) return (1.5 * x - 2.5) * x * x + 1;
        return if (x < 2) ((-0.5 * x + 2.5) * x - 4) * x + 2 else 0;
    }
    fn weight(t: *const Taps, u: usize) f32 {
        return @floatCast(t.raw(u) / t.sum);
    }
};

/// RGB bytes as both nets want them: 0 to 1, less the usual middle of
/// photographs, by their usual spread (ImageNet's).
pub fn normalised(in: []const u8, out: []f32) void {
    const middle = [3]f32{ 0.485, 0.456, 0.406 };
    const spread = [3]f32{ 0.229, 0.224, 0.225 };
    for (in, out, 0..) |b, *x, i| x.* = (@as(f32, @floatFromInt(b)) / 255 - middle[i % 3]) / spread[i % 3];
}

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

const Bench = struct {
    var pool: Pool = .{};
    var memory: [1 << 20]u8 align(4096) = undefined;
    fn worker() Worker {
        return .{ .pool = &pool, .memory = &memory };
    }
};

test "products of rows, in every remainder" {
    var a: [5 * 1100]f32 = undefined;
    var b: [7 * 1100]f32 = undefined;
    var rng: std.Random.DefaultPrng = .init(4);
    for (&a) |*x| x.* = rng.random().float(f32) - 0.5;
    for (&b) |*x| x.* = rng.random().float(f32) - 0.5;
    for ([_]usize{ 1, 7, 8, 31, 1024, 1097 }) |len| {
        var out: [5 * 7]f32 = @splat(1);
        dots(&out, 7, &a, 1100, 5, &b, 1100, 7, len);
        for (0..5) |i| for (0..7) |j| {
            var want: f64 = 1;
            for (0..len) |k| want += @as(f64, a[i * 1100 + k]) * b[j * 1100 + k];
            try testing.expectApproxEqAbs(want, @as(f64, out[i * 7 + j]), 1e-4);
        };
    }
}

test "bends and shares" {
    var x: [11]f32 = .{ -20, -3, -1, -0.5, -1e-3, 0, 1e-3, 0.5, 1, 3, 20 };
    const raw = x;
    for (0..raw.len) |i| {
        const got: [lanes]f32 = exp(@splat(raw[i]));
        try testing.expectApproxEqRel(@exp(raw[i]), got[3], 1e-6);
    }
    bent(.gelu, &x);
    // erf(1/sqrt 2) = 0.6826894921, erf(3/sqrt 2) = 0.9973002039.
    try testing.expectApproxEqAbs(@as(f32, 0.8413447), x[8], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -0.1586553), x[2], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 2.9959503), x[9], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 20), x[10], 1e-5);
    x = raw;
    bent(.quick_gelu, &x);
    try testing.expectApproxEqAbs(1 / (1 + @exp(@as(f32, -1.702))), x[8], 1e-6);
    x = raw;
    softmax(&x);
    var sum: f32 = 0;
    for (x) |v| sum += v;
    try testing.expectApproxEqAbs(@as(f32, 1), sum, 1e-6);
    try testing.expectApproxEqRel(@exp(@as(f32, 1)), x[9] / (x[8] * @exp(@as(f32, 1))), 1e-5);
}

test "a convolution is the sum over its places" {
    var worker = Bench.worker();
    var rng: std.Random.DefaultPrng = .init(5);
    const in = try worker.map(5, 6, 3);
    for (in.x) |*x| x.* = rng.random().float(f32) - 0.5;
    var matrix: [4 * 3 * 3 * 3]f32 = undefined;
    for (&matrix) |*x| x.* = rng.random().float(f32) - 0.5;
    const bias = [4]f32{ 1, 2, 3, 4 };
    const out = try worker.map(5, 6, 4);
    try worker.convolve(in, out, .{ .k = 3, .pad = 1 }, &matrix, &bias);
    for (0..5) |y| for (0..6) |x| for (0..4) |o| {
        var want = bias[o];
        for (0..3) |v| for (0..3) |u| {
            if (y + v < 1 or y + v > 5 or x + u < 1 or x + u > 6) continue;
            for (in.at(y + v - 1, x + u - 1), 0..) |f, c| want += f * matrix[((o * 3 + v) * 3 + u) * 3 + c];
        };
        try testing.expectApproxEqAbs(want, out.at(y, x)[o], 1e-5);
    };
    // Nothing moved, all weighed once: the same without its bias.
    const offsets = try worker.map(5, 6, 18);
    @memset(offsets.x, 0);
    const shares = try worker.map(5, 6, 9);
    @memset(shares.x, 1);
    const same = try worker.map(5, 6, 4);
    try worker.deformed(in, same, 3, &matrix, offsets, shares);
    for (out.x, same.x, 0..) |a, b, i| try testing.expectApproxEqAbs(a - bias[i % 4], b, 1e-5);
    // Moved by one to the right it sees what its neighbour saw.
    for (0..offsets.x.len / 2) |i| offsets.x[2 * i + 1] = 1;
    const moved = try worker.map(5, 6, 4);
    try worker.deformed(in, moved, 3, &matrix, offsets, shares);
    for (0..5) |y| for (0..5) |x| for (moved.at(y, x), same.at(y, x + 1)) |a, b| try testing.expectApproxEqAbs(b, a, 1e-5);
    // Half way between two rows.
    @memset(offsets.x, 0);
    for (0..offsets.x.len / 2) |i| offsets.x[2 * i] = 0.5;
    try worker.deformed(in, moved, 3, &matrix, offsets, shares);
    for (0..4) |y| for (0..6) |x| for (moved.at(y, x), same.at(y, x), same.at(y + 1, x)) |a, b, c| try testing.expectApproxEqAbs((b + c) / 2, a, 1e-5);
}

test "stretching keeps the corners" {
    var worker = Bench.worker();
    const in = try worker.map(2, 3, 1);
    @memcpy(in.x, &[_]f32{ 0, 1, 2, 10, 11, 12 });
    const out = try worker.map(3, 5, 1);
    try worker.stretch(in, out);
    try testing.expectEqualSlices(f32, &.{ 0, 0.5, 1, 1.5, 2, 5, 5.5, 6, 6.5, 7, 10, 10.5, 11, 11.5, 12 }, out.x);
}

test "pictures as Pillow resizes them" {
    // Image.fromarray(uint8([[0,50,100,150,200,250]])).resize((3,1), BILINEAR)
    // by its own rule: weights 1/8 3/8 3/8 1/8 inside, 3/7 3/7 1/7 at the edge.
    var work: [64]u8 = undefined;
    var out: [3]u8 = undefined;
    resize(.bilinear, 1, &.{ 0, 50, 100, 150, 200, 250 }, 1, 6, &out, 1, 3, &work);
    try testing.expectEqualSlices(u8, &.{ 36, 125, 214 }, &out);
    var same: [6]u8 = undefined;
    resize(.bicubic, 1, &.{ 0, 50, 100, 150, 200, 250 }, 2, 3, &same, 2, 3, &work);
    try testing.expectEqualSlices(u8, &.{ 0, 50, 100, 150, 200, 250 }, &same);
}
