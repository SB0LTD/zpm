//! CPU expert dot products using the same Q8_K activation blocks, signed
//! IQ grids and eight ordered accumulators as the native GPU kernels.
const std = @import("std");
const quant = @import("quantized_linear");
const qwen = @import("qwen4_plan");

pub const Codebooks = struct {
    iq1: [4096]u64 = undefined,
    iq2_xxs: [32768]u64 = undefined,
    iq2_xs: [65536]u64 = undefined,

    pub fn init(self: *Codebooks) !void {
        try quant.packIqCodebook(.iq1, &self.iq1);
        try quant.packIqCodebook(.iq2_xxs, &self.iq2_xxs);
        try quant.packIqCodebook(.iq2_xs, &self.iq2_xs);
    }
};

pub const Format = enum(u32) {
    q4_k = 12,
    q5_k = 13,
    iq2_xxs = 16,
    iq2_xs = 17,
    iq1_s = 19,
    iq1_m = 29,

    pub fn blockBytes(self: Format) usize {
        return switch (self) { .q4_k => 144, .q5_k => 176, .iq2_xxs => 66, .iq2_xs => 74, .iq1_s => 50, .iq1_m => 56 };
    }
};

fn u16At(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn u32At(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn half(bits: u16) f32 { return @floatCast(@as(f16, @bitCast(bits))); }
fn f(value: i32) f32 { return @floatFromInt(value); }

fn signedDot(comptime n: usize, weights: [n]i8, input: [n]i8) i32 {
    const a: @Vector(n, i16) = @as(@Vector(n, i8), weights);
    const b: @Vector(n, i16) = @as(@Vector(n, i8), input);
    return @reduce(.Add, @as(@Vector(n, i32), a * b));
}

fn unsignedDot(weights: [32]u8, input: [32]i8) i32 {
    const a: @Vector(32, i16) = @as(@Vector(32, u8), weights);
    const b: @Vector(32, i16) = @as(@Vector(32, i8), input);
    return @reduce(.Add, @as(@Vector(32, i32), a * b));
}

fn iq1Contribution(comptime mixed: bool, books: *const Codebooks, bytes: []const u8, input: [32]i8, lane: usize) f32 {
    const high = u16At(bytes, (if (mixed) @as(usize, 32) else 34) + lane * 2);
    const scale_word = if (mixed) u16At(bytes, 48 + (lane & 6)) else high;
    const d = if (mixed) half((u16At(bytes, 48) >> 12) | ((u16At(bytes, 50) >> 8) & 0xf0) | ((u16At(bytes, 52) >> 4) & 0xf00) | (u16At(bytes, 54) & 0xf000)) else half(u16At(bytes, 0));
    var grids: [4]u64 = undefined;
    for (&grids, 0..) |*grid, chunk| {
        const shift: u4 = @intCast(chunk * @as(usize, if (mixed) 4 else 3));
        const upper = ((high >> shift) & 7) << 8;
        const negative = ((high >> (if (mixed) shift + 3 else 15)) & 1) << 11;
        const low = bytes[lane * 4 + chunk + (if (mixed) @as(usize, 0) else 2)];
        grid.* = books.iq1[upper | low | negative];
    }
    const values: [32]i8 = @bitCast(grids);
    const scale = d * 0.125;
    if (!mixed) {
        const factor: i32 = @intCast(2 * ((scale_word >> 12) & 7) + 1);
        return scale * (f(factor) * f(signedDot(32, values, input)));
    }
    const shift: u4 = @intCast((lane & 1) * 6);
    const factor0: i32 = @intCast(2 * ((scale_word >> shift) & 7) + 1);
    const factor1: i32 = @intCast(2 * ((scale_word >> (shift + 3)) & 7) + 1);
    return scale * f(signedDot(16, values[0..16].*, input[0..16].*) * factor0 + signedDot(16, values[16..32].*, input[16..32].*) * factor1);
}

fn iq2Contribution(comptime xs: bool, books: *const Codebooks, bytes: []const u8, input: [32]i8, lane: usize) f32 {
    const group = lane * 8;
    const aux = if (xs) 0 else u32At(bytes, group + 6);
    var grids: [4]u64 = undefined;
    for (&grids, 0..) |*grid, chunk| {
        if (xs) {
            grid.* = books.iq2_xs[u16At(bytes, group + 2 + chunk * 2)];
        } else {
            const sign = (aux >> @as(u5, @intCast(chunk * 7))) & 127;
            grid.* = books.iq2_xxs[@as(usize, bytes[group + 2 + chunk]) | (@as(usize, sign) << 8)];
        }
    }
    const values: [32]i8 = @bitCast(grids);
    const scale = half(u16At(bytes, 0)) * 0.125;
    if (!xs) {
        const factor: i32 = @intCast(2 * (aux >> 28) + 1);
        return scale * f(signedDot(32, values, input) * factor);
    }
    const scale_byte = bytes[66 + lane];
    const factor0: i32 = @intCast(2 * @as(u16, scale_byte & 15) + 1);
    const factor1: i32 = @intCast(2 * @as(u16, scale_byte >> 4) + 1);
    return scale * f(signedDot(16, values[0..16].*, input[0..16].*) * factor0 + signedDot(16, values[16..32].*, input[16..32].*) * factor1);
}

fn qkContribution(comptime q5: bool, bytes: []const u8, activation: *const quant.Q8KBlock, lane: usize) f32 {
    const header = lane & 3;
    const low_scale = bytes[4 + header];
    const low_min = bytes[8 + header];
    const high_header = bytes[12 + header];
    const scale: i32 = if (lane < 4) low_scale & 63 else (high_header & 15) | ((low_scale >> 6) << 4);
    const minimum: i32 = if (lane < 4) low_min & 63 else (high_header >> 4) | ((low_min >> 6) << 4);
    const offset = (if (q5) @as(usize, 48) else 16) + (lane / 2) * 32;
    const low: @Vector(32, u8) = bytes[offset..][0..32].*;
    const shift: @Vector(32, u3) = @splat(@intCast((lane & 1) * 4));
    var values = (low >> shift) & @as(@Vector(32, u8), @splat(15));
    if (q5) {
        const high: @Vector(32, u8) = bytes[16..48].*;
        const high_shift: @Vector(32, u3) = @splat(@intCast(lane));
        values |= ((high >> high_shift) & @as(@Vector(32, u8), @splat(1))) << @as(@Vector(32, u3), @splat(4));
    }
    const integer = unsignedDot(values, activation.qs[lane * 32 ..][0..32].*);
    const group_sum = @as(i32, activation.bsums[lane * 2]) + @as(i32, activation.bsums[lane * 2 + 1]);
    return half(u16At(bytes, 0)) * f(integer * scale) - half(u16At(bytes, 2)) * f(group_sum * minimum);
}

/// Weight-row dot in native GPU lane order. Callers validate row sizes once
/// for an entire matrix, then specialize the format across all its rows.
pub fn dot(comptime format: Format, books: *const Codebooks, row: []const u8, activations: []const quant.Q8KBlock) f32 {
    @setFloatMode(.strict);
    var accumulators: [8]f32 = @splat(0);
    for (activations, 0..) |*activation, block| {
        const bytes = row[block * format.blockBytes() ..][0..format.blockBytes()];
        for (&accumulators, 0..) |*sum, lane| {
            const input = activation.qs[lane * 32 ..][0..32].*;
            const contribution = switch (format) {
                .iq1_s => iq1Contribution(false, books, bytes, input, lane),
                .iq1_m => iq1Contribution(true, books, bytes, input, lane),
                .iq2_xxs => iq2Contribution(false, books, bytes, input, lane),
                .iq2_xs => iq2Contribution(true, books, bytes, input, lane),
                .q4_k => qkContribution(false, bytes, activation, lane),
                .q5_k => qkContribution(true, bytes, activation, lane),
            };
            sum.* += activation.d * contribution;
        }
    }
    return ((accumulators[0] + accumulators[1]) + (accumulators[2] + accumulators[3])) + ((accumulators[4] + accumulators[5]) + (accumulators[6] + accumulators[7]));
}

fn projectFor(comptime format: Format, books: *const Codebooks, weights: []const u8, activations: []const quant.Q8KBlock, output: []f32) void {
    const row_bytes = activations.len * format.blockBytes();
    for (output, 0..) |*value, row| value.* = dot(format, books, weights[row * row_bytes ..][0..row_bytes], activations);
}

pub fn project(format: Format, books: *const Codebooks, weights: []const u8, activations: []const quant.Q8KBlock, output: []f32) void {
    switch (format) {
        inline else => |kind| projectFor(kind, books, weights, activations, output),
    }
}

pub const expert_width = qwen.expert_width;
pub const hidden = qwen.hidden;
pub const cpu_experts = qwen.active_experts / 2;
pub const Job = struct {
    gate_up: []const u8,
    down: []const u8,
    gate_format: Format,
    down_format: Format,
    input: *const [hidden / 256]quant.Q8KBlock,
    gate_result: [2 * expert_width]f32 = undefined,
    down_input: [expert_width / 256]quant.Q8KBlock = undefined,
    output: [hidden]f32 = undefined,

    pub fn run(self: *Job, books: *const Codebooks) void {
        @setFloatMode(.strict);
        project(self.gate_format, books, self.gate_up, self.input, &self.gate_result);
        for (0..expert_width) |i| {
            const gate = self.gate_result[i];
            self.gate_result[i] = (gate / (1.0 + @exp(-gate))) * self.gate_result[i + expert_width];
        }
        quant.quantizeQ8K(self.gate_result[0..expert_width], &self.down_input) catch unreachable;
        project(self.down_format, books, self.down, &self.down_input, &self.output);
    }
};

pub const LaneTask = *const fn (*anyopaque, usize, usize) void;
pub const Scheduler = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, usize, LaneTask, *anyopaque) usize,
};

/// Each job owns its projection and output storage. The scheduler borrows
/// the jobs until all CPU lanes finish; their weights remain in the pinned
/// compressed expert backing used by the GPU cache.
pub const Runner = struct {
    books: Codebooks = undefined,
    inputs: [3][hidden / 256]quant.Q8KBlock = undefined,
    jobs: [3 * cpu_experts]Job = undefined,
    count: usize = 0,
    scheduler: Scheduler = undefined,

    pub fn init(self: *Runner, scheduler: Scheduler) !void {
        try self.books.init();
        self.scheduler = scheduler;
        self.count = 0;
    }

    pub fn prepare(self: *Runner, input: []const f32, selected: []const u32, backing: []const u8, stride: usize, gate_bytes: usize, down_offset: usize, down_bytes: usize, gate_format: Format, down_format: Format, rows: usize) !void {
        if (rows > self.inputs.len or input.len != rows * hidden or selected.len != rows * qwen.active_experts or gate_bytes > stride or down_offset + down_bytes > stride) return error.InvalidExpertJob;
        for (0..rows) |row| {
            try quant.quantizeQ8K(input[row * hidden ..][0..hidden], &self.inputs[row]);
            for (0..cpu_experts) |expert| {
                const selected_id = selected[row * qwen.active_experts + qwen.active_experts - cpu_experts + expert];
                if (selected_id >= qwen.experts) return error.InvalidExpertJob;
                const base = @as(usize, selected_id) * stride;
                if (base + stride > backing.len) return error.InvalidExpertJob;
                const job = &self.jobs[row * cpu_experts + expert];
                job.gate_up = backing[base..][0..gate_bytes];
                job.down = backing[base + down_offset ..][0..down_bytes];
                job.gate_format = gate_format;
                job.down_format = down_format;
                job.input = &self.inputs[row];
            }
        }
        self.count = rows * cpu_experts;
    }

    fn lane(raw: *anyopaque, index: usize, lanes: usize) void {
        const self: *Runner = @ptrCast(@alignCast(raw));
        var job = index;
        while (job < self.count) : (job += lanes) self.jobs[job].run(&self.books);
    }

    pub fn run(self: *Runner) void {
        if (self.count != 0) _ = self.scheduler.run(self.scheduler.context, self.count - 1, &lane, self);
    }
};

test "all native expert formats dot the same Q8_K values as dequantized weights" {
    const Fixed = struct { var books: Codebooks = undefined; };
    try Fixed.books.init();
    var values: [256]f32 = undefined;
    for (&values, 0..) |*value, i| value.* = @as(f32, @floatFromInt(@as(i32, @intCast(i % 37)) - 18)) * 0.03125;
    var activation: [1]quant.Q8KBlock = undefined;
    try quant.quantizeQ8K(&values, &activation);
    var storage: [176]u8 = undefined;
    var decoded: [256]f32 = undefined;
    inline for ([_]Format{ .q4_k, .q5_k, .iq2_xxs, .iq2_xs, .iq1_s, .iq1_m }) |format| {
        const bytes = storage[0..format.blockBytes()];
        for (bytes, 0..) |*byte, i| byte.* = @truncate(i * 71 + 31);
        if (format == .iq1_m) {
            for (0..4) |i| {
                const scale_word = u16At(bytes, 48 + 2 * i) & 0xfff;
                const scale_bits: u16 = (@as(u16, 0x3800) >> @as(u4, @intCast(i * 4))) & 15;
                std.mem.writeInt(u16, bytes[48 + 2 * i ..][0..2], scale_word | (scale_bits << 12), .little);
            }
        } else {
            std.mem.writeInt(u16, bytes[0..2], 0x3800, .little);
            if (format == .q4_k or format == .q5_k) std.mem.writeInt(u16, bytes[2..4], 0x3000, .little);
        }
        try quant.dequantizeGgml(&decoded, bytes, @intFromEnum(format));
        var expected: f64 = 0;
        for (decoded, activation[0].qs) |weight, value| expected += @as(f64, weight) * @as(f64, @floatFromInt(value)) * @as(f64, activation[0].d);
        const actual = dot(format, &Fixed.books, bytes, &activation);
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(expected)), actual, @max(@as(f32, 0.002), @abs(actual) * 0.00002));
    }
}
