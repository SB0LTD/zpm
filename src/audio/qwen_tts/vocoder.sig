//! The last part of Qwen3-TTS's codec on the CPU: one latent of 80 ms to
//! 1920 samples. The same network as src/tts/vocoder.sig, which computes a
//! sample at a time with weights unpacked again and again; here a whole frame
//! goes through as matrices, on all threads. Weights are kept as f32.
//!
//! A causal convolution sees rows of the frames before; they are kept.
const std = @import("std");
const sb0m = @import("tts_model_container");
const quantized = @import("quantized_linear");
const plan_module = @import("tts_codec_plan");
const dense = @import("dense");
const Pool = @import("task_pool").Pool;
const Matrix = dense.Matrix;
const F8 = dense.F8;

const LATENT = plan_module.LATENT;
pub const SAMPLES = plan_module.SAMPLES_PER_FRAME;
const max_values = SAMPLES * 96;
const wide = [_]usize{ 1536, 768, 384, 192, 96 };
const strides = [_]usize{ 8, 5, 4, 3 };
const dilations = [_]usize{ 1, 3, 9 };

pub const Error = error{ BadModel, NotFinite };

/// Counts without memory, gives out with it.
const Arena = struct {
    memory: ?[]align(64) u8,
    used: usize = 0,

    fn floats(self: *Arena, n: usize) []align(64) f32 {
        const at = self.used;
        self.used = std.mem.alignForward(usize, at + n * 4, 64);
        const all = self.memory orelse return @as([*]align(64) f32, @ptrFromInt(64))[0..n];
        const some: []align(64) u8 = @alignCast(all[at..][0 .. n * 4]);
        return @as([*]align(64) f32, @ptrCast(some.ptr))[0..n];
    }
};

/// Rows [padding + frames][inputs], `width` apart in time.
const Conv = struct {
    weights: Matrix,
    kernel: usize,
    dilation: usize,
    history: []f32,
};
/// Reads each row with the one before it when the kernel is twice the stride.
const Up = struct { weights: Matrix, stride: usize, history: []f32 };
/// x + sin(rate x)^2 / depth
const Snake = struct { rate: []f32, gain: []f32 };
const Next = struct { up: Up, taps: []f32, bias: []f32, history: []f32, norm_gain: []f32, norm_shift: []f32, wide: Matrix, narrow: Matrix, gamma: []f32 };
const Unit = struct { snake_1: Snake, conv_1: Conv, snake_2: Snake, conv_2: Conv };
const Stage = struct { snake: Snake, up: Up, units: [3]Unit };

/// Keep it static; the caller lends `bytesNeeded` of memory.
pub const Vocoder = struct {
    pool: *Pool,
    isa: dense.Isa,
    next: [2]Next,
    input: Conv,
    stages: [4]Stage,
    snake: Snake,
    output: Conv,
    /// Everything kept from frame to frame lies here.
    kept: []f32,
    // Rows with their history in front, two at a time, and rows gathered for
    // a convolution.
    a: []align(64) f32,
    b: []align(64) f32,
    c: []align(64) f32,
    gathered: []align(64) f32,

    pub fn bytesNeeded(self: *Vocoder, tensors: []const sb0m.Tensor, plan: *const plan_module.Plan) Error!usize {
        var arena: Arena = .{ .memory = null };
        try self.lay(tensors, "", plan, &arena);
        return arena.used;
    }
    pub fn init(self: *Vocoder, tensors: []const sb0m.Tensor, file: []const u8, plan: *const plan_module.Plan, memory: []align(64) u8, pool: *Pool) Error!void {
        self.pool = pool;
        self.isa = .detect();
        var arena: Arena = .{ .memory = memory };
        try self.lay(tensors, file, plan, &arena);
        self.reset();
    }
    /// Before a new recording.
    pub fn reset(self: *Vocoder) void {
        @memset(self.kept, 0);
    }

    fn lay(self: *Vocoder, tensors: []const sb0m.Tensor, file: []const u8, plan: *const plan_module.Plan, arena: *Arena) Error!void {
        // The largest matrix unpacked for turning, later work.
        self.gathered = arena.floats(@max(7 * max_values, 2 * 8 * 1536 * 768));
        // Histories: 6 rows for each of 7 convolutions with one, 9 and 27 more
        // for the dilated ones, a row for each step up.
        var kept: usize = 2 * 6 * LATENT + 6 * LATENT + 6 * 96;
        for (0..4) |s| kept += wide[s] + wide[s + 1] * 6 * (1 + 3 + 9);
        self.kept = arena.floats(kept);
        var b: Binder = .{ .tensors = tensors, .file = file, .arena = arena, .turn = self.gathered, .kept = self.kept };
        for (&self.next, plan.pre_upsample) |*n, p| {
            n.up = try b.up(p.transposed, LATENT, LATENT, 2, 2);
            n.taps = try b.values(p.conv_next.depthwise.weight, LATENT * 7);
            n.bias = try b.values(p.conv_next.depthwise.bias, LATENT);
            n.history = b.keep(6 * LATENT);
            n.norm_gain = try b.values(p.conv_next.norm_weight, LATENT);
            n.norm_shift = try b.values(p.conv_next.norm_bias, LATENT);
            n.wide = try b.matrix(p.conv_next.pointwise_1, 4 * LATENT, LATENT);
            n.narrow = try b.matrix(p.conv_next.pointwise_2, LATENT, 4 * LATENT);
            n.gamma = try b.values(p.conv_next.gamma, LATENT);
        }
        self.input = try b.conv(plan.decoder_input, wide[0], LATENT, 7, 1);
        for (&self.stages, plan.decoder_stages, 0..) |*s, p, i| {
            s.snake = try b.snake(p.activation, wide[i]);
            s.up = try b.up(p.transposed, wide[i + 1], wide[i], 2 * strides[i], strides[i]);
            for (&s.units, p.residual, dilations) |*u, q, dilation| {
                u.snake_1 = try b.snake(q.act_1, wide[i + 1]);
                u.conv_1 = try b.conv(q.conv_1, wide[i + 1], wide[i + 1], 7, dilation);
                u.snake_2 = try b.snake(q.act_2, wide[i + 1]);
                u.conv_2 = try b.conv(q.conv_2, wide[i + 1], wide[i + 1], 1, 1);
            }
        }
        self.snake = try b.snake(plan.output_activation, 96);
        self.output = try b.conv(plan.output_conv, 1, 96, 7, 1);
        std.debug.assert(b.kept.len == 0);
        self.a = arena.floats(max_values);
        self.b = arena.floats(max_values);
        self.c = arena.floats(16 * SAMPLES);
    }

    /// One frame of 80 ms, -1 to 1.
    pub fn decode(self: *Vocoder, latent: *const [LATENT]f32, out: *[SAMPLES]f32) Error!void {
        const a = self.a;
        const b = self.b;
        @memcpy(a[0..LATENT], latent);
        var frames: usize = 1;
        for (&self.next) |*n| {
            self.raise(&n.up, a, frames, b);
            frames *= 2;
            self.convNext(n, b, frames, a);
        }
        self.convolve(&self.input, a, frames, b);
        // The rows being worked on are in b, a is free.
        for (&self.stages, strides, 0..) |*s, stride, i| {
            self.wave(&s.snake, b[0 .. frames * wide[i]], b);
            self.raise(&s.up, b, frames, a);
            frames *= stride;
            const n = frames * wide[i + 1];
            for (&s.units) |*u| {
                self.wave(&u.snake_1, a[0..n], b);
                self.convolve(&u.conv_1, b, frames, b);
                self.wave(&u.snake_2, b[0..n], b);
                self.convolve(&u.conv_2, b, frames, b);
                dense.add(a[0..n], b[0..n]);
            }
            @memcpy(b[0..n], a[0..n]);
        }
        self.wave(&self.snake, b[0..max_values], b);
        self.convolve(&self.output, b, frames, self.c);
        for (out, 0..) |*x, i| {
            const y = self.c[i * dense.PANEL];
            if (!std.math.isFinite(y)) return error.NotFinite;
            x.* = std.math.clamp(y, -1, 1);
        }
    }

    fn convNext(self: *Vocoder, n: *const Next, in: []const f32, frames: usize, out: []align(64) f32) void {
        for (0..frames) |t| {
            const row = out[t * LATENT ..][0..LATENT];
            @memcpy(row, n.bias);
            for (0..7) |tap| {
                const at = t + tap;
                const from = if (at < 6) n.history[at * LATENT ..][0..LATENT] else in[(at - 6) * LATENT ..][0..LATENT];
                for (row, from, 0..) |*x, y, c| x.* += y * n.taps[c * 7 + tap];
            }
            dense.layerNorm(row, n.norm_gain.ptr, n.norm_shift.ptr, 1e-6);
        }
        shift(n.history, in[0 .. frames * LATENT]);
        const grown = self.gathered[0 .. frames * 4 * LATENT];
        self.multiply(&n.wide, out.ptr, LATENT, frames, grown.ptr);
        dense.gelu(grown);
        self.multiply(&n.narrow, grown.ptr, 4 * LATENT, frames, out.ptr);
        for (0..frames) |t| for (out[t * LATENT ..][0..LATENT], in[t * LATENT ..][0..LATENT], n.gamma) |*x, y, g| {
            x.* = y + g * x.*;
        };
    }

    /// `out` may be `in`.
    fn convolve(self: *Vocoder, conv: *const Conv, in: []const f32, frames: usize, out: []align(64) f32) void {
        const inputs = conv.weights.inputs / conv.kernel;
        const padding = (conv.kernel - 1) * conv.dilation;
        const Gather = struct {
            conv: *const Conv,
            in: []const f32,
            to: []f32,
            inputs: usize,
            padding: usize,
            frames: usize,
            const group = 40;
            pub fn run(g: *const @This(), part: usize) void {
                const n = g.inputs;
                for (part * group..@min(g.frames, (part + 1) * group)) |t| for (0..g.conv.kernel) |tap| {
                    const at = t + tap * g.conv.dilation;
                    const from = if (at < g.padding) g.conv.history[at * n ..][0..n] else g.in[(at - g.padding) * n ..][0..n];
                    @memcpy(g.to[(t * g.conv.kernel + tap) * n ..][0..n], from);
                };
            }
        };
        self.pool.each((frames + Gather.group - 1) / Gather.group, &Gather{ .conv = conv, .in = in, .to = self.gathered, .inputs = inputs, .padding = padding, .frames = frames });
        shift(conv.history, in[0 .. frames * inputs]);
        self.multiply(&conv.weights, self.gathered.ptr, conv.weights.inputs, frames, out.ptr);
    }

    /// Each row becomes `stride` rows.
    fn raise(self: *Vocoder, up: *const Up, in: []const f32, frames: usize, out: []align(64) f32) void {
        const h = up.history.len;
        if (h == 0) return self.multiply(&up.weights, in.ptr, up.weights.inputs, frames, out.ptr);
        @memcpy(self.gathered[0..h], up.history);
        @memcpy(self.gathered[h..][0 .. frames * h], in[0 .. frames * h]);
        shift(up.history, in[0 .. frames * h]);
        self.multiply(&up.weights, self.gathered.ptr, h, frames, out.ptr);
    }

    fn multiply(self: *Vocoder, m: *const Matrix, in: [*]const f32, in_stride: usize, rows: usize, out: [*]f32) void {
        const Work = struct {
            isa: dense.Isa,
            m: *const Matrix,
            in: [*]const f32,
            in_stride: usize,
            rows: usize,
            out: [*]f32,
            panels: usize,
            // Rows are shared out too: some matrices are narrow.
            groups: usize,
            const group = 96;
            pub fn run(w: *const @This(), part: usize) void {
                const g = part % w.groups;
                const p = part / w.groups * w.panels;
                const stride = Matrix.stride(w.m.outputs);
                const n = @min(group, w.rows - g * group);
                w.m.multiply(w.isa, w.in + g * group * w.in_stride, w.in_stride, n, w.out + g * group * stride, stride, p, @min(w.m.panels(), p + w.panels));
            }
        };
        const groups = (rows + Work.group - 1) / Work.group;
        // A quarter of a million products or more a part.
        const panels = std.math.clamp(250_000 / (@min(rows, Work.group) * m.inputs * dense.PANEL) + 1, 1, m.panels());
        self.pool.each(groups * ((m.panels() + panels - 1) / panels), &Work{ .isa = self.isa, .m = m, .in = in, .in_stride = in_stride, .rows = rows, .out = out, .panels = panels, .groups = groups });
    }

    fn wave(self: *Vocoder, snake: *const Snake, in: []const f32, out: []f32) void {
        const Work = struct {
            snake: *const Snake,
            in: []const f32,
            out: []f32,
            const group = 40;
            pub fn run(w: *const @This(), part: usize) void {
                const n = w.snake.rate.len;
                var at = part * group * n;
                const end = @min(w.in.len, at + group * n);
                while (at < end) : (at += n) {
                    var i: usize = 0;
                    while (i < n) : (i += 8) {
                        const x: F8 = w.in[at + i ..][0..8].*;
                        const rate: F8 = w.snake.rate[i..][0..8].*;
                        const gain: F8 = w.snake.gain[i..][0..8].*;
                        w.out[at + i ..][0..8].* = x + dense.sinSquared(x * rate) * gain;
                    }
                }
            }
        };
        const rows = in.len / snake.rate.len;
        self.pool.each((rows + Work.group - 1) / Work.group, &Work{ .snake = snake, .in = in, .out = out });
    }
};

/// The newest rows to the end, the oldest go.
fn shift(history: []f32, rows: []const f32) void {
    if (rows.len >= history.len) {
        @memcpy(history, rows[rows.len - history.len ..]);
        return;
    }
    std.mem.copyForwards(f32, history[0 .. history.len - rows.len], history[rows.len..]);
    @memcpy(history[history.len - rows.len ..], rows);
}

const Binder = struct {
    tensors: []const sb0m.Tensor,
    file: []const u8,
    arena: *Arena,
    turn: []f32,
    kept: []f32,

    fn keep(self: *Binder, n: usize) []f32 {
        defer self.kept = self.kept[n..];
        return self.kept[0..n];
    }
    /// A tensor's numbers as they lie.
    fn read(self: *Binder, ref: plan_module.TensorRef, out: []f32) Error!void {
        if (!ref.present() or ref.index >= self.tensors.len) return error.BadModel;
        const t = &self.tensors[ref.index];
        if (t.element_count != out.len) return error.BadModel;
        if (self.arena.memory == null) return;
        const bytes = self.file[@intCast(t.data_offset)..][0..@intCast(t.data_bytes)];
        switch (t.encoding) {
            .f16 => {
                const from: dense.Source = .{ .bytes = bytes, .kind = .f16 };
                from.copy(0, out);
            },
            // Rows are whole blocks, or the file would be f16.
            .sb0_q4 => quantized.dequantizeSb0Q4(out, bytes) catch return error.BadModel,
            .raw_u8 => return error.BadModel,
        }
        for (out) |x| if (!std.math.isFinite(x)) return error.NotFinite;
    }
    fn values(self: *Binder, ref: plan_module.TensorRef, n: usize) Error![]f32 {
        const out = self.arena.floats(n);
        try self.read(ref, out);
        return out;
    }
    fn snake(self: *Binder, s: plan_module.Snake, n: usize) Error!Snake {
        const out: Snake = .{ .rate = try self.values(s.alpha, n), .gain = try self.values(s.beta, n) };
        if (self.arena.memory != null) {
            for (out.rate) |*x| x.* = @exp(x.*);
            for (out.gain) |*x| x.* = 1 / (@exp(x.*) + 1e-9);
        }
        return out;
    }
    /// Weights as `turn` has them, with a bias repeated for every step.
    fn pack(self: *Binder, bias: plan_module.TensorRef, outputs: usize, inputs: usize, steps: usize) Error!Matrix {
        const all = self.arena.floats(Matrix.bytes(outputs * steps, inputs, .f32) / 4);
        const shifts = self.arena.floats(Matrix.stride(outputs * steps));
        var m: Matrix = .{ .data = @ptrCast(all.ptr), .kind = .f32, .outputs = outputs * steps, .inputs = inputs };
        try self.read(bias, shifts[0..outputs]);
        if (self.arena.memory != null) {
            m = Matrix.pack(std.mem.sliceAsBytes(all), .{ .bytes = std.mem.sliceAsBytes(self.turn[0 .. outputs * steps * inputs]), .kind = .f32 }, outputs * steps, inputs, .f32);
            for (1..steps) |s| @memcpy(shifts[s * outputs ..][0..outputs], shifts[0..outputs]);
            @memset(shifts[outputs * steps ..], 0);
        }
        m.bias = shifts.ptr;
        return m;
    }
    fn matrix(self: *Binder, l: plan_module.Linear, outputs: usize, inputs: usize) Error!Matrix {
        try self.read(l.weight, self.turn[0 .. outputs * inputs]);
        return self.pack(l.bias, outputs, inputs, 1);
    }
    /// [output][input][tap] to [output][tap][input].
    fn conv(self: *Binder, l: plan_module.Conv, outputs: usize, inputs: usize, kernel: usize, dilation: usize) Error!Conv {
        try self.read(l.weight, self.turn[0 .. outputs * inputs * kernel]);
        if (self.arena.memory != null and kernel > 1) for (0..outputs) |o| {
            var row: [7 * 1536]f32 = undefined;
            const from = self.turn[o * inputs * kernel ..][0 .. inputs * kernel];
            for (0..inputs) |i| for (0..kernel) |k| {
                row[k * inputs + i] = from[i * kernel + k];
            };
            @memcpy(from, row[0..from.len]);
        };
        return .{ .weights = try self.pack(l.bias, outputs, inputs * kernel, 1), .kernel = kernel, .dilation = dilation, .history = self.keep((kernel - 1) * dilation * inputs) };
    }
    /// [input][output][tap] to [step][output][before or now][input].
    fn up(self: *Binder, l: plan_module.Conv, outputs: usize, inputs: usize, kernel: usize, stride: usize) Error!Up {
        const spans = kernel / stride;
        const n = outputs * inputs * kernel;
        // Read behind what is being written; `turn` has room for one only, so
        // the numbers are taken one by one.
        if (!l.weight.present() or l.weight.index >= self.tensors.len or self.tensors[l.weight.index].element_count != n) return error.BadModel;
        if (self.arena.memory != null) {
            const t = &self.tensors[l.weight.index];
            const bytes = self.file[@intCast(t.data_offset)..][0..@intCast(t.data_bytes)];
            const size = bytes.len / inputs;
            for (0..inputs) |i| {
                var row: [16 * 768]f32 = undefined;
                const from = row[0 .. outputs * kernel];
                switch (t.encoding) {
                    .f16 => (dense.Source{ .bytes = bytes[i * size ..][0..size], .kind = .f16 }).copy(0, from),
                    .sb0_q4 => quantized.dequantizeSb0Q4(from, bytes[i * size ..][0..size]) catch return error.BadModel,
                    .raw_u8 => return error.BadModel,
                }
                for (0..outputs) |o| for (0..kernel) |k| {
                    // The later half of the kernel is heard in the next row.
                    const span = spans - 1 - k / stride;
                    self.turn[((k % stride) * outputs + o) * spans * inputs + span * inputs + i] = from[o * kernel + k];
                };
            }
        }
        return .{ .weights = try self.pack(l.bias, outputs, inputs * spans, stride), .stride = stride, .history = self.keep(if (spans == 2) inputs else 0) };
    }
};

test "rows pushed through a history" {
    var h = [_]f32{ 1, 2, 3, 4 };
    shift(&h, &.{ 5, 6 });
    try std.testing.expectEqualSlices(f32, &.{ 3, 4, 5, 6 }, &h);
    shift(&h, &.{ 1, 2, 3, 4, 5, 6 });
    try std.testing.expectEqualSlices(f32, &.{ 3, 4, 5, 6 }, &h);
}
