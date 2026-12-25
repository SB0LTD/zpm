//! The layers Kokoro is made of, over caller-owned memory: convolution, linear,
//! LSTM, layer norm and style-driven instance norm. Weights stay in the mapped
//! file (f32 or bf16); a layer unpacks one 16-column panel at a time into work
//! memory, right where the kernel reads it.
//!
//! Signals are [time][channel] with channels padded to 16 by zeros. A signal
//! that feeds a convolution has MARGIN zero rows on both sides, so edges need
//! no special case.
const std = @import("std");
const kernels = @import("kernels.sig");
const safetensors = @import("safetensors");

pub const F8 = kernels.F8;
pub const PANEL = kernels.PANEL;
/// Half of the widest reach: kernel 11, dilation 5.
pub const MARGIN = 25;

pub const Error = error{ OutOfMemory, BadModel, Cancelled };

/// One range of independent work, the same shape as zpm's lfm3_executor.
/// `execute` may run at the same time on ranges that do not overlap.
pub const Task = struct {
    context: *const anyopaque,
    count: usize,
    execute: *const fn (context: *const anyopaque, first: usize, end: usize) void,
};

/// The host's threads. `dispatch` runs every index once and returns when all are done.
pub const Parallel = struct {
    context: ?*anyopaque = null,
    dispatch: ?*const fn (context: *anyopaque, task: *const Task) void = null,

    pub fn each(self: Parallel, count: usize, context: anytype) void {
        const Context = @typeInfo(@TypeOf(context)).pointer.child;
        const Adapter = struct {
            fn execute(raw: *const anyopaque, first: usize, end: usize) void {
                const work: *const Context = @ptrCast(@alignCast(raw));
                for (first..end) |i| work.run(i);
            }
        };
        if (count == 0) return;
        if (count > 1) if (self.dispatch) |dispatch| if (self.context) |host|
            return dispatch(host, &.{ .context = context, .count = count, .execute = &Adapter.execute });
        Adapter.execute(context, 0, count);
    }
};

/// Asked between layers; true stops the call with error.Cancelled.
pub const Cancel = struct {
    context: ?*anyopaque = null,
    requested: ?*const fn (context: ?*anyopaque) bool = null,

    pub fn check(self: Cancel) Error!void {
        if (self.requested) |requested| if (requested(self.context)) return error.Cancelled;
    }
};

/// Bump allocator over the caller's work memory; `keep` and `free` nest.
pub const Arena = struct {
    bytes: []align(64) u8,
    used: usize = 0,
    peak: usize = 0,

    pub fn keep(self: *const Arena) usize {
        return self.used;
    }
    pub fn free(self: *Arena, mark: usize) void {
        self.used = mark;
    }
    pub fn floats(self: *Arena, count: usize) Error![]align(64) f32 {
        const size = std.mem.alignForward(usize, std.math.mul(usize, count, 4) catch return error.OutOfMemory, 64);
        if (size > self.bytes.len - self.used) return error.OutOfMemory;
        const memory: [*]align(64) f32 = @ptrCast(@alignCast(self.bytes.ptr + self.used));
        self.used += size;
        self.peak = @max(self.peak, self.used);
        return memory[0..count];
    }
    /// Contents undefined, except the margins, which are zero.
    pub fn signal(self: *Arena, rows: usize, cols: usize) Error!Signal {
        const stride = std.mem.alignForward(usize, cols, PANEL);
        const all = try self.floats((rows + 2 * MARGIN) * stride);
        @memset(all[0 .. MARGIN * stride], 0);
        @memset(all[(MARGIN + rows) * stride ..], 0);
        return .{ .data = @alignCast(all.ptr + MARGIN * stride), .rows = rows, .cols = cols, .stride = stride };
    }
};

pub const Signal = struct {
    data: [*]align(64) f32,
    rows: usize,
    cols: usize,
    stride: usize,

    pub inline fn row(self: Signal, index: usize) []align(64) f32 {
        return @alignCast((self.data + index * self.stride)[0..self.stride]);
    }
    pub fn values(self: Signal) []align(64) f32 {
        return self.data[0 .. self.rows * self.stride];
    }
};

/// A tensor of the mapped model file.
pub const Weights = struct {
    bytes: []const u8,
    half: bool,

    pub inline fn at(self: Weights, index: usize) f32 {
        if (self.half) return @bitCast(@as(u32, std.mem.readInt(u16, self.bytes[index * 2 ..][0..2], .little)) << 16);
        return @bitCast(std.mem.readInt(u32, self.bytes[index * 4 ..][0..4], .little));
    }
    inline fn eight(self: Weights, index: usize) F8 {
        return if (self.half) kernels.load8(true, self.bytes.ptr + index * 2) else kernels.load8(false, self.bytes.ptr + index * 4);
    }
    pub fn copy(self: Weights, first: usize, out: []f32) void {
        var i: usize = 0;
        while (i + 8 <= out.len) : (i += 8) out[i..][0..8].* = self.eight(first + i);
        while (i < out.len) : (i += 1) out[i] = self.at(first + i);
    }
    fn sumOfSquares(self: Weights, first: usize, count: usize) f32 {
        var sum: F8 = @splat(0);
        var i: usize = 0;
        while (i + 8 <= count) : (i += 8) {
            const v = self.eight(first + i);
            sum += v * v;
        }
        var total = @reduce(.Add, sum);
        while (i < count) : (i += 1) total += self.at(first + i) * self.at(first + i);
        return total;
    }
};

pub const Linear = struct { weights: [*]align(64) f32, biases: [*]const f32 };

/// Everything a layer needs besides its input.
pub const Net = struct {
    index: *const safetensors.Index,
    isa: kernels.Isa,
    arena: *Arena,
    parallel: Parallel = .{},
    cancel: Cancel = .{},

    pub fn find(self: *const Net, prefix: []const u8, suffix: []const u8, elements: usize) Error!Weights {
        var buffer: [128]u8 = undefined;
        const name = std.fmt.bufPrint(&buffer, "{s}{s}", .{ prefix, suffix }) catch return error.BadModel;
        const view = self.index.view(name) orelse return error.BadModel;
        if (view.info.size != elements) return error.BadModel;
        return switch (view.info.dtype) {
            .f32 => .{ .bytes = view.data, .half = false },
            .bf16 => .{ .bytes = view.data, .half = true },
            else => error.BadModel,
        };
    }

    pub const Shape = struct {
        kernel: usize = 1,
        dilation: usize = 1,
        stride: usize = 1,
        padding: usize = 0,
        /// Weight norm: the file holds a direction and a length per output.
        normed: bool = false,
        bias: bool = true,
        /// Add to `out` rather than replace it.
        add: bool = false,

        pub fn same(kernel: usize, dilation: usize) Shape {
            return .{ .kernel = kernel, .dilation = dilation, .padding = (kernel - 1) * dilation / 2, .normed = true };
        }
    };

    /// out = in * weights + bias. A linear layer is a convolution of width one.
    pub fn convolve(self: *const Net, out: Signal, in: Signal, name: []const u8, shape: Shape) Error!void {
        try self.cancel.check();
        const mark = self.arena.keep();
        defer self.arena.free(mark);
        const panels = out.stride / PANEL;
        const depth = shape.kernel * in.cols;
        const biases = try self.arena.floats(out.stride);
        @memset(biases, 0);
        if (shape.bias) (try self.find(name, ".bias", out.cols)).copy(0, biases[0..out.cols]);
        const work: Convolution = .{
            .isa = self.isa,
            .out = out,
            .in = in,
            .shape = shape,
            .weights = try self.find(name, if (shape.normed) ".weight_v" else ".weight", out.cols * depth),
            .lengths = if (shape.normed) try self.find(name, ".weight_g", out.cols) else null,
            .biases = biases.ptr,
            .packed_weights = (try self.arena.floats(panels * depth * PANEL)).ptr,
        };
        self.parallel.each(panels, &work);
    }

    pub fn linear(self: *const Net, out: Signal, in: Signal, name: []const u8) Error!void {
        return self.convolve(out, in, name, .{});
    }

    /// A linear layer's weights unpacked once, for layers that run many times.
    pub fn prepare(self: *const Net, name: []const u8, outputs: usize, inputs: usize) Error!Linear {
        const biases = try self.arena.floats(outputs);
        (try self.find(name, ".bias", outputs)).copy(0, biases);
        const weights = try self.arena.floats(outputs * inputs);
        const view = try self.find(name, ".weight", outputs * inputs);
        for (0..outputs / PANEL) |p| pack(weights.ptr + p * inputs * PANEL, view, null, p, outputs, inputs, 1);
        return .{ .weights = weights.ptr, .biases = biases.ptr };
    }

    pub fn multiply(self: *const Net, out: Signal, in: Signal, ready: Linear) Error!void {
        try self.cancel.check();
        const work: Convolution = .{ .isa = self.isa, .out = out, .in = in, .shape = .{}, .weights = null, .lengths = null, .biases = ready.biases, .packed_weights = ready.weights };
        self.parallel.each(out.stride / PANEL, &work);
    }

    /// Transposed convolution, kernel twice the stride, padding half the
    /// stride: each output takes two inputs. Weights are [in][out][kernel].
    pub fn upsample(self: *const Net, out: Signal, in: Signal, name: []const u8, stride: usize) Error!void {
        try self.cancel.check();
        const mark = self.arena.keep();
        defer self.arena.free(mark);
        const kernel = 2 * stride;
        const biases = try self.arena.floats(out.stride);
        @memset(biases, 0);
        (try self.find(name, ".bias", out.cols)).copy(0, biases[0..out.cols]);
        const weights = try self.find(name, ".weight_v", in.cols * out.cols * kernel);
        const lengths = try self.find(name, ".weight_g", in.cols);
        const scales = try self.arena.floats(in.cols);
        for (scales, 0..) |*scale, i| scale.* = lengths.at(i) / @sqrt(weights.sumOfSquares(i * out.cols * kernel, out.cols * kernel));
        const panels = out.stride / PANEL;
        const work: Upsample = .{
            .isa = self.isa,
            .out = out,
            .in = in,
            .stride = stride,
            .weights = weights,
            .scales = scales.ptr,
            .biases = biases.ptr,
            .packed_weights = (try self.arena.floats(panels * kernel * in.cols * PANEL)).ptr,
        };
        self.parallel.each(panels, &work);
    }

    /// Bidirectional LSTM: out[t] = forward half, backward half.
    pub fn lstm(self: *const Net, out: Signal, in: Signal, prefix: []const u8) Error!void {
        const mark = self.arena.keep();
        defer self.arena.free(mark);
        const hidden = out.cols / 2;
        var work: Recurrence = .{ .isa = self.isa, .out = out, .hidden = hidden, .gates = undefined, .packed_weights = undefined, .state = undefined };
        inline for (0..2, .{ "", "_reverse" }) |d, suffix| {
            const gates = try self.arena.signal(in.rows, 4 * hidden);
            var name_buffer: [128]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buffer, "{s}", .{prefix}) catch return error.BadModel;
            const from_input = try self.find(name, ".weight_ih_l0" ++ suffix, 4 * hidden * in.cols);
            const from_state = try self.find(name, ".weight_hh_l0" ++ suffix, 4 * hidden * hidden);
            const biases = try self.arena.floats(8 * hidden);
            (try self.find(name, ".bias_ih_l0" ++ suffix, 4 * hidden)).copy(0, biases[0 .. 4 * hidden]);
            (try self.find(name, ".bias_hh_l0" ++ suffix, 4 * hidden)).copy(0, biases[4 * hidden ..]);
            for (biases[0 .. 4 * hidden], biases[4 * hidden ..]) |*b, more| b.* += more;
            {
                try self.cancel.check();
                const inner = self.arena.keep();
                defer self.arena.free(inner);
                const panels = gates.stride / PANEL;
                const product: Convolution = .{ .isa = self.isa, .out = gates, .in = in, .shape = .{}, .weights = from_input, .lengths = null, .biases = biases.ptr, .packed_weights = (try self.arena.floats(panels * in.cols * PANEL)).ptr };
                self.parallel.each(panels, &product);
            }
            const recurrent = try self.arena.floats(4 * hidden * hidden);
            for (0..4 * hidden / PANEL) |p| pack(recurrent.ptr + p * hidden * PANEL, from_state, null, p, 4 * hidden, hidden, 1);
            work.gates[d] = gates;
            work.packed_weights[d] = recurrent.ptr;
            work.state[d] = (try self.arena.floats(2 * hidden)).ptr;
        }
        try self.cancel.check();
        self.parallel.each(2, &work);
    }

    /// Normalize each row; `gain` and `shift` hold a value per channel.
    pub fn layerNorm(self: *const Net, x: Signal, gain: []const f32, shift: []const f32, epsilon: f32) void {
        const work: LayerNorm = .{ .x = x, .gain = gain.ptr, .shift = shift.ptr, .epsilon = epsilon };
        self.parallel.each((x.rows + 31) / 32, &work);
    }

    /// The model's layer norm with stored gain and shift.
    pub fn storedLayerNorm(self: *const Net, x: Signal, name: []const u8, gain_name: []const u8, shift_name: []const u8, epsilon: f32) Error!void {
        const mark = self.arena.keep();
        defer self.arena.free(mark);
        const both = try self.arena.floats(2 * x.stride);
        @memset(both, 0);
        (try self.find(name, gain_name, x.cols)).copy(0, both[0..x.cols]);
        (try self.find(name, shift_name, x.cols)).copy(0, both[x.stride..][0..x.cols]);
        self.layerNorm(x, both[0..x.stride], both[x.stride..], epsilon);
    }

    /// Gain - 1 and shift per channel from the voice: a linear layer whose
    /// first half is the gain. Both are padded to the signal's stride.
    pub fn styleGains(self: *const Net, name: []const u8, voice: *const [128]f32, cols: usize, stride: usize) Error!struct { []f32, []f32 } {
        const both = try self.arena.floats(2 * stride);
        @memset(both, 0);
        const weights = try self.find(name, ".weight", 2 * cols * 128);
        const biases = try self.find(name, ".bias", 2 * cols);
        for (0..2 * cols) |i| {
            var sum: F8 = @splat(0);
            var k: usize = 0;
            while (k < 128) : (k += 8) sum += weights.eight(i * 128 + k) * @as(F8, voice[k..][0..8].*);
            both[if (i < cols) i else stride + i - cols] = @reduce(.Add, sum) + biases.at(i);
        }
        for (both[0..cols]) |*gain| gain.* += 1;
        return .{ both[0..stride], both[stride..] };
    }

    pub const Activation = union(enum) {
        none,
        leaky: f32,
        /// x + sin(ax)^2 / a, with the name of the tensor of a.
        snake: []const u8,
    };

    /// Instance norm over time with gain and shift from the voice, then the
    /// activation. `out` may be `in`.
    pub fn styled(self: *const Net, out: Signal, in: Signal, name: []const u8, voice: *const [128]f32, activation: Activation) Error!void {
        try self.cancel.check();
        const mark = self.arena.keep();
        defer self.arena.free(mark);
        const gain, const shift = try self.styleGains(name, voice, in.cols, in.stride);
        const blocks = (in.rows + Statistics.rows - 1) / Statistics.rows;
        const sums = try self.arena.floats(blocks * 2 * in.stride);
        const statistics: Statistics = .{ .in = in, .sums = sums.ptr };
        self.parallel.each(blocks, &statistics);
        const count: f64 = @floatFromInt(in.rows);
        for (0..in.cols) |c| {
            var sum: f64 = 0;
            var squares: f64 = 0;
            for (0..blocks) |b| {
                sum += sums[(2 * b) * in.stride + c];
                squares += sums[(2 * b + 1) * in.stride + c];
            }
            // Sums are taken from the first row's value, which keeps the
            // variance exact when a channel is far from zero.
            const mean = sum / count;
            const variance = @max(squares / count - mean * mean, 0);
            const scale: f64 = gain[c] / @sqrt(variance + 1e-5);
            const center = mean + in.data[c];
            gain[c] = @floatCast(scale);
            shift[c] = @floatCast(shift[c] - center * scale);
        }
        const alphas = try self.arena.floats(2 * in.stride);
        @memset(alphas, 1);
        if (activation == .snake) {
            (try self.find(activation.snake, "", in.cols)).copy(0, alphas[0..in.cols]);
            for (alphas[0..in.cols], alphas[in.stride..][0..in.cols]) |a, *inverse| inverse.* = 1 / a;
        }
        const work: Styled = .{
            .out = out,
            .in = in,
            .gain = gain.ptr,
            .shift = shift.ptr,
            .alpha = alphas.ptr,
            .inverse = alphas.ptr + in.stride,
            .form = switch (activation) {
                .none => .none,
                .leaky => .leaky,
                .snake => .snake,
            },
            .slope = if (activation == .leaky) activation.leaky else 0,
        };
        self.parallel.each((in.rows + Styled.rows - 1) / Styled.rows, &work);
    }

    /// values = function(values), spread over the threads.
    pub fn apply(self: *const Net, x: Signal, comptime function: fn (F8) callconv(.@"inline") F8) void {
        const Work = struct {
            values: []f32,
            const size = 16384;
            fn run(work: *const @This(), i: usize) void {
                kernels.map(work.values[i * size .. @min(work.values.len, (i + 1) * size)], function);
            }
        };
        const all = x.values();
        const work: Work = .{ .values = all };
        self.parallel.each((all.len + Work.size - 1) / Work.size, &work);
    }

    /// to = a * to + b * from.
    pub fn blend(self: *const Net, to: Signal, from: Signal, a: f32, b: f32) void {
        const Work = struct {
            to: []f32,
            from: []const f32,
            a: f32,
            b: f32,
            const size = 16384;
            fn run(work: *const @This(), index: usize) void {
                var i = index * size;
                const end = @min(work.to.len, i + size);
                while (i < end) : (i += 8) {
                    const old: F8 = work.to[i..][0..8].*;
                    const new: F8 = work.from[i..][0..8].*;
                    work.to[i..][0..8].* = old * @as(F8, @splat(work.a)) + new * @as(F8, @splat(work.b));
                }
            }
        };
        const work: Work = .{ .to = to.values(), .from = from.values(), .a = a, .b = b };
        self.parallel.each((work.to.len + Work.size - 1) / Work.size, &work);
    }
};

/// Unpack outputs [16 p, 16 p + 16) of an [out][in][kernel] tensor to
/// [kernel][in][16], scaled to their weight-norm length.
fn pack(to: [*]f32, weights: Weights, lengths: ?Weights, p: usize, outputs: usize, inputs: usize, kernel: usize) void {
    const depth = inputs * kernel;
    const first = p * PANEL;
    const real = @min(PANEL, outputs - first);
    if (real < PANEL) @memset(to[0 .. depth * PANEL], 0);
    for (0..real) |o| {
        const at = (first + o) * depth;
        const scale: f32 = if (lengths) |l| l.at(first + o) / @sqrt(weights.sumOfSquares(at, depth)) else 1;
        switch (kernel) {
            inline 1, 3, 7, 11, 12 => |k| packOne(k, to + o, weights, at, inputs, scale),
            else => for (0..inputs) |i| for (0..kernel) |k| {
                to[(k * inputs + i) * PANEL + o] = weights.at(at + i * kernel + k) * scale;
            },
        }
    }
}

inline fn packOne(comptime kernel: usize, to: [*]f32, weights: Weights, at: usize, inputs: usize, scale: f32) void {
    var chunk: [kernel * 64]f32 = undefined;
    var i: usize = 0;
    while (i < inputs) {
        const some = @min(64, inputs - i);
        weights.copy(at + i * kernel, chunk[0 .. some * kernel]);
        inline for (0..kernel) |k| {
            const lane = to + (k * inputs + i) * PANEL;
            for (0..some) |j| lane[j * PANEL] = chunk[j * kernel + k] * scale;
        }
        i += some;
    }
}

const Convolution = struct {
    isa: kernels.Isa,
    out: Signal,
    in: Signal,
    shape: Net.Shape,
    /// Null when `packed_weights` is filled already.
    weights: ?Weights,
    lengths: ?Weights,
    biases: [*]const f32,
    packed_weights: [*]align(64) f32,

    /// Rows per tile: a multiple of both kernels' heights that keeps the
    /// input rows of one tap in the first cache.
    const tile = 24;

    fn run(self: *const Convolution, p: usize) void {
        const in = self.in;
        const shape = self.shape;
        const panel_size = in.cols * PANEL;
        const panel: [*]align(64) f32 = @alignCast(self.packed_weights + p * shape.kernel * panel_size);
        if (self.weights) |weights| pack(panel, weights, self.lengths, p, self.out.cols, in.cols, shape.kernel);
        const out: [*]f32 = self.out.data + p * PANEL;
        const biases: @Vector(PANEL, f32) = self.biases[p * PANEL ..][0..PANEL].*;
        var t: usize = 0;
        while (t < self.out.rows) : (t += tile) {
            const rows = @min(tile, self.out.rows - t);
            for (t..t + rows) |r| {
                const to = (out + r * self.out.stride)[0..PANEL];
                to.* = if (shape.add) @as(@Vector(PANEL, f32), to.*) + biases else biases;
            }
            // Pointer arithmetic wraps into the zero margin before row 0.
            const start: isize = @as(isize, @intCast(t * shape.stride)) - @as(isize, @intCast(shape.padding));
            for (0..shape.kernel) |k| {
                const from = (start + @as(isize, @intCast(k * shape.dilation))) * @as(isize, @intCast(in.stride));
                kernels.addProduct(self.isa, rows, in.cols, offset(in.data, from), shape.stride * in.stride, panel + k * panel_size, out + t * self.out.stride, self.out.stride);
            }
        }
    }
};

inline fn offset(data: [*]const f32, by: isize) [*]const f32 {
    return if (by < 0) data - @abs(by) else data + @abs(by);
}

const Upsample = struct {
    isa: kernels.Isa,
    out: Signal,
    in: Signal,
    stride: usize,
    weights: Weights,
    scales: [*]const f32,
    biases: [*]const f32,
    packed_weights: [*]align(64) f32,

    fn run(self: *const Upsample, p: usize) void {
        const inputs = self.in.cols;
        const kernel = 2 * self.stride;
        const panel_size = inputs * PANEL;
        const panel = self.packed_weights + p * kernel * panel_size;
        const first = p * PANEL;
        const real = @min(PANEL, self.out.cols - first);
        if (real < PANEL) @memset(panel[0 .. kernel * panel_size], 0);
        for (0..inputs) |i| for (0..real) |o| {
            const at = (i * self.out.cols + first + o) * kernel;
            for (0..kernel) |k| panel[k * panel_size + i * PANEL + o] = self.weights.at(at + k) * self.scales[i];
        };
        const out: [*]f32 = self.out.data + first;
        for (0..self.out.rows) |r| (out + r * self.out.stride)[0..PANEL].* = self.biases[first..][0..PANEL].*;
        // Output n * stride + phase - padding takes tap `phase` of input n
        // and tap `phase + stride` of input n - 1.
        const padding = self.stride / 2;
        for (0..self.stride) |phase| {
            const n0: usize = if (phase < padding) 1 else 0;
            const t0 = n0 * self.stride + phase - padding;
            if (t0 >= self.out.rows) continue;
            const count = (self.out.rows - t0 + self.stride - 1) / self.stride;
            const step = self.stride * self.out.stride;
            var done: usize = 0;
            while (done < count) : (done += Convolution.tile) {
                const rows = @min(Convolution.tile, count - done);
                const to = out + t0 * self.out.stride + done * step;
                const from: isize = @intCast((n0 + done) * self.in.stride);
                kernels.addProduct(self.isa, rows, inputs, offset(self.in.data, from), self.in.stride, panel + phase * panel_size, to, step);
                kernels.addProduct(self.isa, rows, inputs, offset(self.in.data, from - @as(isize, @intCast(self.in.stride))), self.in.stride, panel + (phase + self.stride) * panel_size, to, step);
            }
        }
    }
};

const Recurrence = struct {
    isa: kernels.Isa,
    out: Signal,
    hidden: usize,
    gates: [2]Signal,
    packed_weights: [2][*]align(64) f32,
    state: [2][*]align(64) f32,

    fn run(self: *const Recurrence, direction: usize) void {
        const n = self.hidden;
        const gates = self.gates[direction];
        const cell = self.state[direction][0..n];
        const zeros = self.state[direction][n..][0..n];
        @memset(cell, 0);
        @memset(zeros, 0);
        var previous: [*]const f32 = zeros.ptr;
        for (0..gates.rows) |step| {
            const t = if (direction == 0) step else gates.rows - 1 - step;
            const g = gates.row(t);
            var p: usize = 0;
            while (p * PANEL < 4 * n) : (p += 4) kernels.addProductRow(self.isa, n, previous, self.packed_weights[direction] + p * n * PANEL, g.ptr + p * PANEL);
            const h = self.out.row(t)[direction * n ..][0..n];
            var i: usize = 0;
            while (i < n) : (i += 8) {
                const input = kernels.sigmoid(g[i..][0..8].*);
                const forget = kernels.sigmoid(g[n + i ..][0..8].*);
                const new = kernels.tanh(g[2 * n + i ..][0..8].*);
                const output = kernels.sigmoid(g[3 * n + i ..][0..8].*);
                const c = forget * @as(F8, cell[i..][0..8].*) + input * new;
                cell[i..][0..8].* = c;
                h[i..][0..8].* = output * kernels.tanh(c);
            }
            previous = h.ptr;
        }
    }
};

const LayerNorm = struct {
    x: Signal,
    gain: [*]const f32,
    shift: [*]const f32,
    epsilon: f32,

    fn run(self: *const LayerNorm, block: usize) void {
        const count: f32 = @floatFromInt(self.x.cols);
        for (block * 32..@min(self.x.rows, block * 32 + 32)) |r| {
            const row = self.x.row(r);
            var sum: F8 = @splat(0);
            var i: usize = 0;
            while (i < row.len) : (i += 8) sum += row[i..][0..8].*;
            const mean = @reduce(.Add, sum) / count;
            var squares: F8 = @splat(0);
            i = 0;
            while (i < row.len) : (i += 8) {
                const d = @as(F8, row[i..][0..8].*) - @as(F8, @splat(mean));
                squares += d * d;
            }
            // Channels beyond `cols` are zero and would count as -mean.
            const padding: f32 = @floatFromInt(row.len - self.x.cols);
            const variance = (@reduce(.Add, squares) - padding * mean * mean) / count;
            const scale: F8 = @splat(1 / @sqrt(variance + self.epsilon));
            i = 0;
            while (i < row.len) : (i += 8) {
                const d = (@as(F8, row[i..][0..8].*) - @as(F8, @splat(mean))) * scale;
                row[i..][0..8].* = d * @as(F8, self.gain[i..][0..8].*) + @as(F8, self.shift[i..][0..8].*);
            }
        }
    }
};

const Statistics = struct {
    in: Signal,
    sums: [*]f32,

    /// Short enough for f32 sums; a fixed size keeps results the same on any
    /// number of threads.
    const rows = 256;

    fn run(self: *const Statistics, block: usize) void {
        const stride = self.in.stride;
        const sum = self.sums[2 * block * stride ..][0..stride];
        const squares = self.sums[(2 * block + 1) * stride ..][0..stride];
        @memset(sum, 0);
        @memset(squares, 0);
        const origin = self.in.row(0);
        for (block * rows..@min(self.in.rows, (block + 1) * rows)) |r| {
            const row = self.in.row(r);
            var i: usize = 0;
            while (i < stride) : (i += 8) {
                const v = @as(F8, row[i..][0..8].*) - @as(F8, origin[i..][0..8].*);
                sum[i..][0..8].* = @as(F8, sum[i..][0..8].*) + v;
                squares[i..][0..8].* = @as(F8, squares[i..][0..8].*) + v * v;
            }
        }
    }
};

const Styled = struct {
    out: Signal,
    in: Signal,
    gain: [*]const f32,
    shift: [*]const f32,
    alpha: [*]const f32,
    inverse: [*]const f32,
    form: enum { none, leaky, snake },
    slope: f32,

    const rows = 64;

    fn run(self: *const Styled, block: usize) void {
        for (block * rows..@min(self.in.rows, (block + 1) * rows)) |r| {
            const from = self.in.row(r);
            const to = self.out.row(r);
            var i: usize = 0;
            while (i < from.len) : (i += 8) {
                const y = @as(F8, from[i..][0..8].*) * @as(F8, self.gain[i..][0..8].*) + @as(F8, self.shift[i..][0..8].*);
                to[i..][0..8].* = switch (self.form) {
                    .none => y,
                    .leaky => kernels.leaky(y, self.slope),
                    .snake => y + kernels.sinSquared(y * @as(F8, self.alpha[i..][0..8].*)) * @as(F8, self.inverse[i..][0..8].*),
                };
            }
        }
    }
};
