//! Qwen4 hyper-connection, sparse-expert merge and PLE device primitives.
const std = @import("std");
const gpu = @import("gpu");
const k = @import("lfm3_kir");
const q = @import("qwen4_plan");
const kir = gpu.kir;
const Builder = k.Builder;
const R = k.R;
const U = k.U;
const F = k.F;
const NO = k.NO;
const V = kir.V;
pub const threads = 128;
pub fn groups(n: u32) [3]u32 { return .{ (n + threads - 1) / threads, 1, 1 }; }

fn element(b: *Builder) V { return b.add(R(b.mul(R(b.gid(0)), U(threads))), R(b.tid(0))); }

/// SM120's base-two exponential, with a rounded reciprocal refinement.
fn fastExp(b: *Builder, value: V) V {
    return b.op1(.fexp2, .f32, R(b.fmul(R(value), F(1.4426950408889634))));
}

fn fastSigmoid(b: *Builder, value: V) V {
    const denominator = b.fadd(F(1), R(fastExp(b, b.fneg(R(value)))));
    return b.fdiv(F(1), R(denominator));
}

fn fastSilu(b: *Builder, value: V) V { return b.fmul(R(value), R(fastSigmoid(b, value))); }

/// Raw F32/BF16 weights, F32 input, F32 output. Parameters rows and columns.
pub fn matrixFloat(storage: kir.Storage, caps: gpu.Caps, comptime bf16: bool) !kir.Kernel {
    return matrixFloatTile(storage, caps, bf16, 1);
}

/// Share each weight vector across adjacent input rows. Every input retains
/// its own accumulator and the scalar kernel's lane-reduction order.
pub fn matrixFloatTile(storage: kir.Storage, caps: gpu.Caps, comptime bf16: bool, comptime count: u32) !kir.Kernel {
    return matrixFloatCore(storage, caps, bf16, count, false);
}

/// A group consumes consecutive rows from a strided prompt workspace.
pub fn matrixFloatPanel(storage: kir.Storage, caps: gpu.Caps, comptime bf16: bool, comptime count: u32) !kir.Kernel {
    return matrixFloatCore(storage, caps, bf16, count, true);
}

fn matrixFloatCore(storage: kir.Storage, caps: gpu.Caps, comptime bf16: bool, comptime count: u32, comptime strided: bool) !kir.Kernel {
    if (count == 0 or count > (if (strided) @as(u32, 8) else 3)) return error.Unsupported;
    var kernel = k.begin(storage, if (bf16) "qwen4_bf16_matrix" else "qwen4_f32_matrix", threads);
    var b = Builder.init(&kernel, caps);
    const W = kernel.binding();
    const X = kernel.binding();
    const Y = kernel.binding();
    kernel.param_words = if (strided) 4 else 2;
    const rows = b.param(0);
    const cols = b.param(1);
    const input_stride = if (strided) b.param(2) else cols;
    const output_stride = if (strided) b.param(3) else rows;
    const token = if (count == 1) b.gid(1) else b.mul(R(b.gid(1)), U(count));
    var inputs: [count]V = undefined;
    var sums: [count]V = undefined;
    for (&inputs, &sums, 0..) |*input, *sum, i| {
        const input_row = if (i == 0) token else b.add(R(token), U(@intCast(i)));
        input.* = b.shl(R(b.mul(R(input_row), R(input_stride))), 2);
        sum.* = b.mov(.f32, F(0));
    }
    const t = b.tid(0);
    const lane = b.band(R(t), U(7));
    const row = b.add(R(b.mul(R(b.gid(0)), U(threads / 8))), R(b.shr(R(t), 3)));
    const clamped = b.umin(R(row), R(b.sub(R(rows), U(1))));
    const row_base = b.mul(R(b.mul(R(clamped), R(cols))), U(if (bf16) 2 else 4));
    const column = b.mov(.u32, R(b.shl(R(lane), 2)));
    const Steps = struct {
        x: u8,
        w: u8,
        inputs: [count]V,
        sums: [count]V,
        row_base: V,

        /// `ahead` steps of 32 columns: every load is out before the first
        /// sum waits for one, and the sums keep the columns' order.
        fn run(s: @This(), d: *Builder, at: V, comptime ahead: u32) void {
            const input_offset = d.shl(R(at), 2);
            const offset = d.add(R(s.row_base), R(d.shl(R(at), if (bf16) 1 else 2)));
            var values: [ahead][count]V = undefined;
            var weights: [ahead]V = undefined;
            for (&values, &weights, 0..) |*step, *weight, i| {
                for (step, s.inputs) |*value, input| {
                    value.* = d.ldv(s.x, .f32, R(d.add(R(input), R(input_offset))), @intCast(i * 32 * 4), 4);
                }
                weight.* = d.ldv(s.w, if (bf16) .u32 else .f32, R(offset), @intCast(i * 32 * @as(u32, if (bf16) 2 else 4)), if (bf16) 2 else 4);
            }
            for (values, weights) |step, weight| for (0..4) |j| {
                const value = if (bf16) value: {
                    const word = k.at(weight, j / 2);
                    const expanded = if (j % 2 == 0) d.shl(R(word), 16) else d.band(R(word), U(0xffff0000));
                    break :value d.as(.f32, expanded);
                } else k.at(weight, j);
                for (s.sums, step) |sum, x| d.set(sum, .fadd, .f32, R(sum), R(d.fmul(R(value), R(k.at(x, j)))), NO);
            };
            d.set(at, .iadd, .u32, R(at), U(ahead * 32), NO);
        }
    };
    const steps: Steps = .{ .x = X, .w = W, .inputs = inputs, .sums = sums, .row_base = row_base };
    const whole = b.band(R(cols), U(~@as(u32, float_ahead * 32 - 1)));
    b.loop();
    b.brk(b.icmp(.u32, .ge, R(column), R(whole)));
    steps.run(&b, column, float_ahead);
    b.endloop();
    b.loop();
    b.brk(b.icmp(.u32, .ge, R(column), R(cols)));
    steps.run(&b, column, 1);
    b.endloop();
    for (sums, 0..) |sum, i| {
        const total = b.xorReduce(.fadd, .f32, sum, 8, t);
        b.if_(b.pand(b.icmp(.u32, .eq, R(lane), U(0)), b.icmp(.u32, .lt, R(row), R(rows))));
        const output_token = if (i == 0) token else b.add(R(token), U(@intCast(i)));
        const output_row = b.add(R(row), R(b.mul(R(output_token), R(output_stride))));
        b.st(Y, R(b.shl(R(output_row), 2)), 0, 5, total);
        b.endif();
    }
    try kernel.finish();
    return kernel;
}

test "tiled router projection preserves each scalar logit bit for bit" {
    const rows = 17;
    const cols = 64;
    const Memory = struct {
        var instructions: [1024]kir.Inst = undefined;
        var types: [1024]kir.Ty = undefined;
        var scratch: [8 << 20]u8 align(64) = undefined;
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    var f32_weights: [rows * cols]f32 align(16) = undefined;
    var bf16_weights: [rows * cols]u16 align(16) = undefined;
    var activations: [3 * cols]f32 align(16) = undefined;
    for (&f32_weights, &bf16_weights, 0..) |*full, *short, i| {
        full.* = @as(f32, @floatFromInt(@as(i32, @intCast((i * 19) % 59)) - 29)) / 31.0;
        short.* = @truncate(@as(u32, @bitCast(full.*)) >> 16);
    }
    for (&activations, 0..) |*value, i| {
        value.* = @as(f32, @floatFromInt(@as(i32, @intCast((i * 23) % 47)) - 23)) / 37.0;
    }
    var trap: gpu.interp.Trap = .{};
    inline for (.{ false, true }) |bf16| {
        const weights = if (bf16) std.mem.asBytes(&bf16_weights) else std.mem.asBytes(&f32_weights);
        inline for (2..4) |count| {
            var expected: [count * rows]u32 align(16) = undefined;
            var actual: [count * rows]u32 align(16) = undefined;
            var work = gpu.Work.init(&Memory.scratch);
            const scalar = try matrixFloat(storage, caps, bf16);
            const grid = floatMatrixGroups(rows);
            _ = try gpu.interp.runKernel(&scalar, caps, .{ grid[0], count, 1 }, &.{
                weights, std.mem.asBytes(&activations), std.mem.asBytes(&expected),
            }, &.{ rows, cols }, &work, &trap);
            work = gpu.Work.init(&Memory.scratch);
            const tiled = try matrixFloatTile(storage, caps, bf16, count);
            _ = try gpu.interp.runKernel(&tiled, caps, grid, &.{
                weights, std.mem.asBytes(&activations), std.mem.asBytes(&actual),
            }, &.{ rows, cols }, &work, &trap);
            try std.testing.expectEqualSlices(u32, &expected, &actual);
        }
    }
}

test "strided eight-row BF16 projection preserves scalar output bits" {
    const rows = 17;
    const cols = 64;
    const input_stride = cols + 4;
    const output_stride = rows + 3;
    const Memory = struct {
        var instructions: [2048]kir.Inst = undefined;
        var types: [2048]kir.Ty = undefined;
        var scratch: [8 << 20]u8 align(64) = undefined;
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    var weights: [rows * cols]u16 align(16) = undefined;
    var activations: [16 * input_stride]f32 align(16) = undefined;
    var expected: [rows]u32 align(16) = undefined;
    var actual: [16 * output_stride]u32 align(16) = @splat(0xdeadbeef);
    for (&weights, 0..) |*short, i| {
        const value = @as(f32, @floatFromInt(@as(i32, @intCast((i * 19) % 59)) - 29)) / 31.0;
        short.* = @truncate(@as(u32, @bitCast(value)) >> 16);
    }
    for (&activations, 0..) |*value, i| value.* = @as(f32, @floatFromInt(@as(i32, @intCast((i * 23) % 47)) - 23)) / 37.0;
    var trap: gpu.interp.Trap = .{};
    var work = gpu.Work.init(&Memory.scratch);
    const grid = floatMatrixGroups(rows);
    const panel = try matrixFloatPanel(storage, caps, true, 8);
    _ = try gpu.interp.runKernel(&panel, caps, .{grid[0], 2, 1}, &.{
        std.mem.asBytes(&weights), std.mem.asBytes(&activations), std.mem.asBytes(&actual),
    }, &.{rows, cols, input_stride, output_stride}, &work, &trap);
    const scalar = try matrixFloat(storage, caps, true);
    for (0..16) |row| {
        work = gpu.Work.init(&Memory.scratch);
        _ = try gpu.interp.runKernel(&scalar, caps, grid, &.{
            std.mem.asBytes(&weights), std.mem.sliceAsBytes(activations[row * input_stride ..][0..cols]), std.mem.asBytes(&expected),
        }, &.{rows, cols}, &work, &trap);
        try std.testing.expectEqualSlices(u32, &expected, actual[row * output_stride ..][0..rows]);
        for (actual[row * output_stride + rows ..][0..output_stride - rows]) |guard| try std.testing.expectEqual(@as(u32, 0xdeadbeef), guard);
    }
}

/// Steps of 32 columns a float matrix row loads at once.
const float_ahead = 4;

pub fn floatMatrixGroups(rows: u32) [3]u32 { return .{ (rows + threads / 8 - 1) / (threads / 8), 1, 1 }; }

/// Separate RMS normalization for the four residual streams. Bindings input,
/// gamma, output. One epsilon parameter. Four workgroups.
pub fn groupedNorm(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return groupedNormImpl(storage, caps, false, false, .single);
}

pub fn groupedNormQ80(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return groupedNormImpl(storage, caps, true, false, .single);
}

pub fn combinedNormQ80(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return groupedNormImpl(storage, caps, true, true, .single);
}

/// Row offsets identify the live and tentative residuals in the common arena.
fn tileOffset(b: *Builder, row: V, first: u32) V {
    const tail = b.sel(.u32, b.icmp(.u32, .eq, R(row), U(1)), R(b.param(first + 1)), R(b.param(first + 2)));
    return b.sel(.u32, b.icmp(.u32, .eq, R(row), U(0)), R(b.param(first)), R(tail));
}

pub fn groupedNormQ80Tile(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return groupedNormImpl(storage, caps, true, false, .tile);
}

pub fn groupedNormQ80Panels(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return groupedNormImpl(storage, caps, true, false, .contiguous);
}

pub fn groupedNormPanels(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return groupedNormImpl(storage, caps, false, false, .contiguous);
}

const NormRows = enum { single, tile, contiguous };

fn groupedNormImpl(storage: kir.Storage, caps: gpu.Caps, comptime quantize: bool, comptime combine: bool, comptime layout: NormRows) !kir.Kernel {
    const tiled = layout != .single;
    var kernel = k.begin(storage, if (quantize) "qwen4_grouped_norm_q80" else "qwen4_grouped_norm", threads);
    var b = Builder.init(&kernel, caps);
    const X = kernel.binding();
    const G = kernel.binding();
    const Y = kernel.binding();
    kernel.param_words = if (layout == .tile) 4 else 1;
    const AQ = if (quantize) kernel.binding() else 0;
    const AD = if (quantize) kernel.binding() else 0;
    const I = if (combine) kernel.binding() else 0;
    const B = if (combine) kernel.binding() else 0;
    b.needExchange(threads);
    const normalized = kernel.shared_bytes;
    if (quantize) kernel.shared_bytes += q.hidden * 4;
    const t = b.tid(0);
    const base = b.add(R(b.shl(R(b.gid(0)), 13)), R(b.shl(R(t), 2)));
    const row = if (tiled) b.gid(1) else V.none;
    const normalized_base = if (tiled) b.add(R(base), R(b.mul(R(row), U(q.wide * 4)))) else base;
    const input_base = if (layout == .tile) b.add(R(base), R(tileOffset(&b, row, 1))) else normalized_base;
    const weight = if (combine) weight: {
        const inject = b.ld(I, .f32, R(b.shl(R(b.gid(0)), 2)), q.rank * 4, 5);
        break :weight b.fmul(R(fastSigmoid(&b, b.fmul(R(inject), F(1.0 / @as(f32, q.streams))))), F(2));
    } else V.none;
    var values: [q.hidden / threads]V = undefined;
    var sum: k.DD = undefined;
    for (&values, 0..) |*value, i| {
        const offset: u32 = @intCast(i * threads * 4);
        value.* = b.ld(X, .f32, R(input_base), offset, 5);
        if (combine) {
            const block = b.ld(B, .f32, R(b.shl(R(t), 2)), offset, 5);
            value.* = b.fadd(R(value.*), R(b.fmul(R(block), R(weight))));
            b.st(X, R(base), offset, 5, value.*);
        }
        const square = b.square(value.*);
        sum = if (i == 0) square else b.ddAdd(sum, square);
    }
    const inv = b.normInverse(b.xorReduceDD(sum, threads, t), F(q.hidden), R(b.as(.f32, b.param(0))));
    for (values, 0..) |value, i| {
        const offset: u32 = @intCast(i * threads * 4);
        const gamma = b.ld(G, .f32, R(base), offset, 5);
        const result = b.fmul(R(b.fmul(R(value), R(inv))), R(gamma));
        b.st(Y, R(normalized_base), offset, 5, result);
        if (quantize) b.sts(R(b.shl(R(t), 2)), normalized + offset, result, 1);
    }
    if (quantize) {
        b.barrier();
        const stream = b.gid(0);
        const lane_address = b.shl(R(t), 5);
        const quant_base = b.add(R(b.shl(R(stream), 11)), R(b.shl(R(t), 3)));
        const quant_scale_base = b.add(R(b.shl(R(stream), 8)), R(b.shl(R(b.shr(R(t), 2)), 2)));
        const output_base = if (tiled) b.add(R(quant_base), R(b.mul(R(row), U(q.wide)))) else quant_base;
        const scale_base = if (tiled) b.add(R(quant_scale_base), R(b.mul(R(row), U(q.wide / 32 * 4)))) else quant_scale_base;
        for (0..q.hidden / (threads * 8)) |i| {
            const off: u32 = @intCast(i * threads * 32);
            const lo = b.lds(.f32, R(lane_address), normalized + off, 4);
            const hi = b.lds(.f32, R(lane_address), normalized + off + 16, 4);
            var x: [8]V = undefined;
            for (0..4) |j| {
                x[j] = k.at(lo, j);
                x[4 + j] = k.at(hi, j);
            }
            const encoded = k.q80QuantEight(&b, x, t);
            b.st(AQ, R(output_base), @intCast(i * threads * 8), 6, encoded.words);
            b.if_(b.icmp(.u32, .eq, R(b.band(R(t), U(3))), U(0)));
            b.st(AD, R(scale_base), @intCast(i * threads), 5, encoded.scale);
            b.endif();
        }
    }
    try kernel.finish();
    return kernel;
}

/// HC low-rank projection activation. In-place first 256 values only.
pub fn mixActivation(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_hc_low", threads);
    var b = Builder.init(&kernel, caps);
    const X = kernel.binding();
    const address = b.add(R(b.shl(R(element(&b)), 2)), R(b.mul(R(b.gid(1)), U(q.rank * 4))));
    const x = b.ld(X, .f32, R(address), 0, 5);
    b.st(X, R(address), 0, 5, fastSilu(&b, b.fmul(R(x), F(1.0 / @as(f32, q.streams)))));
    try kernel.finish();
    return kernel;
}

/// Quantize the 256 HC bottleneck values after activation, leaving the
/// four residual injection coefficients untouched in the input buffer.
pub fn mixActivationQuant(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_hc_low_quant", 32);
    var b = Builder.init(&kernel, caps);
    const X = kernel.binding();
    const AQ = kernel.binding();
    const AD = kernel.binding();
    const AS = kernel.binding();
    const t = b.tid(0);
    const row = b.gid(1);
    const address = b.add(R(b.mul(R(row), U((q.rank + q.streams) * 4))), R(b.shl(R(t), 5)));
    const lo = b.ldv(X, .f32, R(address), 0, 4);
    const hi = b.ldv(X, .f32, R(address), 16, 4);
    var values: [8]V = undefined;
    for (&values, 0..) |*value, i| {
        const x = k.at(if (i < 4) lo else hi, i % 4);
        value.* = fastSilu(&b, b.fmul(R(x), F(1.0 / @as(f32, q.streams))));
    }
    k.quantQ8K(&b, values, t, t, row, b.icmp(.u32, .lt, R(t), U(32)), AQ, AD, AS);
    try kernel.finish();
    return kernel;
}

/// Collapse four normalized streams with sigmoid gates. Bindings normalized,
/// gates, mixed output.
pub fn mixStreams(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return mixStreamsImpl(storage, caps, q.hidden);
}

fn mixStreamsImpl(storage: kir.Storage, caps: gpu.Caps, comptime hidden: u32) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_hc_mix", threads);
    var b = Builder.init(&kernel, caps);
    const X = kernel.binding();
    const G = kernel.binding();
    const Y = kernel.binding();
    const address = b.shl(R(element(&b)), 2);
    const row = b.gid(1);
    const input_base = b.add(R(address), R(b.mul(R(row), U(hidden * q.streams * 4))));
    var sum = b.mov(.f32, F(0));
    for (0..q.streams) |stream| {
        const offset: u32 = @intCast(stream * hidden * 4);
        const x = b.ld(X, .f32, R(input_base), offset, 5);
        const gate = b.ld(G, .f32, R(input_base), offset, 5);
        sum = b.fadd(R(sum), R(b.fmul(R(x), R(fastSigmoid(&b, gate)))));
    }
    const output_base = b.add(R(address), R(b.mul(R(row), U(hidden * 4))));
    b.st(Y, R(output_base), 0, 5, b.fmul(R(sum), F(1.0 / @as(f32, q.streams))));
    try kernel.finish();
    return kernel;
}

test "fused Q4 up projection matches the ordered stream mix" {
    const hidden = 128;
    const wide = hidden*q.streams;
    const tokens = 3;
    const row_bytes = 144;
    const layout: k.Layout = .{.lanes=4,.threads=64};
    const Memory = struct {
        var instructions: [8192]kir.Inst = undefined;
        var types: [8192]kir.Ty = undefined;
        var scratch: [8 << 20]u8 align(64) = undefined;
        var weights: [wide][row_bytes]u8 align(16) = undefined;
    };
    for (&Memory.weights,0..) |*weight,i| {
        for (weight,0..) |*byte,j| byte.* = @truncate(i*31+j*17);
        std.mem.writeInt(u16,weight[0..2],0x2c00,.little);
        std.mem.writeInt(u16,weight[2..4],0x2800,.little);
    }
    var acts: [tokens][256]i8 align(16) = undefined;
    var scales: [tokens]f32 align(16) = undefined;
    var sums: [tokens][16]i16 align(16) = @splat(@splat(0));
    for (&acts,&sums,&scales,0..) |*activation,*sum,*scale,token| {
        scale.* = @as(f32,@floatFromInt(token+1))/128;
        for (activation,0..) |*value,i| {
            value.* = @intCast(@as(i32,@intCast((i*3+token*5)%31))-15);
            sum[i/16] += value.*;
        }
    }
    var normalized: [tokens*wide]f32 align(16) = undefined;
    for (&normalized,0..) |*value,i| value.* = (@as(f32,@floatFromInt(i%53))-26)/27;
    var gates: [tokens*wide]f32 align(16) = undefined;
    var expected: [tokens*hidden]u32 align(16) = undefined;
    var actual: [tokens*hidden]u32 align(16) = undefined;
    const storage: kir.Storage = .{.insts=&Memory.instructions,.tys=&Memory.types};
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    const params: k.MatrixParams = .{.row_bytes=row_bytes,.blocks=1,.rows=wide,.out_stride=wide*4};
    const groups_matrix = k.matrixGroupsWith(layout,wide);
    var work = gpu.Work.init(&Memory.scratch);
    var trap: gpu.interp.Trap = .{};
    const matrix = try k.matrixWith(storage,caps,layout,.q4_k,tokens);
    const inputs = [_][]u8{std.mem.asBytes(&Memory.weights),std.mem.asBytes(&acts),std.mem.asBytes(&scales),std.mem.asBytes(&sums)};
    _ = try gpu.interp.runKernel(&matrix,caps,groups_matrix,&(inputs ++ [_][]u8{std.mem.asBytes(&gates)}),&params.words(.q4_k),&work,&trap);
    work = gpu.Work.init(&Memory.scratch);
    const mix = try mixStreamsImpl(storage,caps,hidden);
    _ = try gpu.interp.runKernel(&mix,caps,.{1,tokens,1},&.{std.mem.asBytes(&normalized),std.mem.asBytes(&gates),std.mem.asBytes(&expected)},&.{},&work,&trap);
    work = gpu.Work.init(&Memory.scratch);
    const fused = try k.matrixQ4Mix4(storage,caps,layout,tokens,hidden);
    var fused_params = params;
    fused_params.out_stride = hidden*4;
    _ = try gpu.interp.runKernel(&fused,caps,groups_matrix,&(inputs ++ [_][]u8{std.mem.asBytes(&actual),std.mem.asBytes(&normalized)}),&fused_params.words(.q4_k),&work,&trap);
    try std.testing.expectEqualSlices(u32,&expected,&actual);
}

/// Scatter a block result into all residual streams. Bindings residual,
/// low-rank projection (the final four entries are injection), block result.
pub fn combineStreams(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return combineStreamsImpl(storage, caps, false, false);
}

pub fn combineStreamsTile(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return combineStreamsImpl(storage, caps, true, false);
}

pub fn combineStreamsContiguous(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return combineStreamsImpl(storage, caps, true, true);
}

fn combineStreamsImpl(storage: kir.Storage, caps: gpu.Caps, comptime tiled: bool, comptime contiguous: bool) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_hc_combine", threads);
    var b = Builder.init(&kernel, caps);
    const X = kernel.binding();
    const I = kernel.binding();
    const B = kernel.binding();
    if (tiled and !contiguous) kernel.param_words = 3;
    const i = element(&b);
    const address = b.shl(R(i), 2);
    const row = if (tiled) b.gid(1) else V.none;
    const residual_address = if (contiguous) b.add(R(address), R(b.mul(R(row), U(q.wide * 4))))
        else if (tiled) b.add(R(address), R(tileOffset(&b, row, 0))) else address;
    const stream = b.shr(R(i), 11);
    const lane = b.band(R(i), U(q.hidden - 1));
    const inject_base = if (tiled) b.add(R(b.shl(R(stream), 2)), R(b.mul(R(row), U((q.rank + q.streams) * 4)))) else b.shl(R(stream), 2);
    const block_base = if (tiled) b.add(R(b.shl(R(lane), 2)), R(b.mul(R(row), U(q.hidden * 4)))) else b.shl(R(lane), 2);
    const x = b.ld(X, .f32, R(residual_address), 0, 5);
    const inject = b.ld(I, .f32, R(inject_base), q.rank * 4, 5);
    const weight = b.fmul(R(fastSigmoid(&b, b.fmul(R(inject), F(1.0 / @as(f32, q.streams))))), F(2));
    const value = b.ld(B, .f32, R(block_base), 0, 5);
    b.st(X, R(residual_address), 0, 5, b.fadd(R(x), R(b.fmul(R(value), R(weight)))));
    try kernel.finish();
    return kernel;
}

/// 8 routed outputs followed by one shared expert. Bindings expert outputs,
/// eight normalized weights plus shared gate, residual streams, HC injection.
pub fn mergeExpertsIntoResidual(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return mergeExpertsImpl(storage, caps, false, false, false, false);
}

pub fn mergeExpertsTile(storage: kir.Storage, caps: gpu.Caps, comptime shared_tail: bool) !kir.Kernel {
    return mergeExpertsImpl(storage, caps, true, shared_tail, false, false);
}

/// Merge a known prompt tile whose residual rows are contiguous.
pub fn mergeExpertsContiguous(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return mergeExpertsImpl(storage, caps, true, true, true, false);
}

/// `mergeExpertsContiguous` with the shared expert's rows in a binding of
/// their own, after the injection.
pub fn mergeExpertsSplit(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return mergeExpertsImpl(storage, caps, true, true, true, true);
}

fn mergeExpertsImpl(storage: kir.Storage, caps: gpu.Caps, comptime tiled: bool, comptime shared_tail: bool, comptime contiguous: bool, comptime split: bool) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_merge_experts_into_residual", threads);
    var b = Builder.init(&kernel, caps);
    const X = kernel.binding();
    const W = kernel.binding();
    const Y = kernel.binding();
    const I = kernel.binding();
    const S = if (split) kernel.binding() else X;
    if (tiled) kernel.param_words = if (contiguous) 1 else if (shared_tail) 4 else 3;
    const address = b.shl(R(element(&b)), 2);
    const row = if (tiled) b.gid(1) else V.none;
    const residual_address = if (contiguous)
        b.add(R(address), R(b.mul(R(row), U(q.wide * 4))))
    else if (tiled)
        b.add(R(address), R(tileOffset(&b, row, 0)))
    else address;
    const routed_stride = if (shared_tail) q.active_experts else q.active_experts + 1;
    const expert_address = if (tiled) b.add(R(address), R(b.mul(R(row), U(routed_stride * q.hidden * 4)))) else address;
    const shared_address = if (split) b.add(R(address), R(b.mul(R(row), U(q.hidden * 4)))) else if (shared_tail) blk: {
        const index = b.add(R(b.mul(R(b.param(if (contiguous) 0 else 3)), U(q.active_experts))), R(row));
        break :blk b.add(R(address), R(b.mul(R(index), U(q.hidden * 4))));
    } else V.none;
    const weights_address = if (tiled) b.mul(R(row), U((q.active_experts + 1) * 4)) else b.mov(.u32, U(0));
    const injection_address = if (tiled) b.mul(R(row), U((q.rank + q.streams) * 4)) else b.mov(.u32, U(0));
    var sum = b.mov(.f32, F(0));
    for (0..q.active_experts + 1) |expert| {
        const value = if (shared_tail and expert == q.active_experts)
            b.ld(S, .f32, R(shared_address), 0, 5)
        else b.ld(X, .f32, R(expert_address), @intCast(expert * q.hidden * 4), 5);
        const weight = b.ld(W, .f32, R(weights_address), @intCast(expert * 4), 5);
        sum = b.fadd(R(sum), R(b.fmul(R(value), R(weight))));
    }
    for (0..q.streams) |stream| {
        const offset: u32 = @intCast(stream * q.hidden * 4);
        const residual = b.ld(Y, .f32, R(residual_address), offset, 5);
        const inject = b.ld(I, .f32, R(injection_address), @intCast((q.rank + stream) * 4), 5);
        const weight = b.fmul(R(fastSigmoid(&b, b.fmul(R(inject), F(1.0 / @as(f32, q.streams))))), F(2));
        b.st(Y, R(residual_address), offset, 5, b.fadd(R(residual), R(b.fmul(R(sum), R(weight)))));
    }
    try kernel.finish();
    return kernel;
}

/// PLE per-stream score from normalized query/key, then broadcast gated value.
/// Bindings normalized query, normalized key, value, gated wide output.
pub fn pleGate(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_ple_gate", threads);
    var b = Builder.init(&kernel, caps);
    const Q = kernel.binding();
    const K = kernel.binding();
    const Vb = kernel.binding();
    const Y = kernel.binding();
    b.needExchange(threads);
    const t = b.tid(0);
    const lane = b.shl(R(t), 2);
    const base = b.add(R(b.shl(R(b.gid(0)), 13)), R(lane));
    var sum = b.mov(.f32, F(0));
    for (0..q.hidden / threads) |i| {
        const offset: u32 = @intCast(i * threads * 4);
        const query = b.ld(Q, .f32, R(base), offset, 5);
        const key = b.ld(K, .f32, R(base), offset, 5);
        sum = b.fadd(R(sum), R(b.fmul(R(query), R(key))));
    }
    const score = b.fmul(R(b.xorReduce(.fadd, .f32, sum, threads, t)), F(1.0 / @sqrt(@as(f32, q.hidden))));
    const magnitude = b.fsqrt(R(b.fmax(R(b.op1(.fabs, .f32, R(score))), F(1.0e-6))));
    const signed = b.sel(.f32, b.fcmp(.lt, R(score), F(0)), R(b.fsub(F(0), R(magnitude))), R(b.sel(.f32, b.fcmp(.gt, R(score), F(0)), R(magnitude), F(0))));
    const gate = fastSigmoid(&b, signed);
    for (0..q.hidden / threads) |i| {
        const offset: u32 = @intCast(i * threads * 4);
        const value = b.ld(Vb, .f32, R(lane), offset, 5);
        b.st(Y, R(base), offset, 5, b.fmul(R(value), R(gate)));
    }
    try kernel.finish();
    return kernel;
}

pub const ple_history = (q.ple_conv_kernel - 1) * q.ple_ngram + 1;

/// Dilated PLE convolution and residual update. Bindings residual, gated
/// values, normalized values, F32 convolution filters, history. Parameter
/// is the current circular-history slot; the host initializes history to zero.
pub fn pleConvolution(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return pleConvolutionImpl(storage, caps, false);
}

pub fn pleConvolutionTo(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return pleConvolutionImpl(storage, caps, true);
}

fn pleConvolutionImpl(storage: kir.Storage, caps: gpu.Caps, comptime tentative: bool) !kir.Kernel {
    var kernel = k.begin(storage, if (tentative) "qwen4_ple_conv_to" else "qwen4_ple_conv", threads);
    var b = Builder.init(&kernel, caps);
    const X = kernel.binding();
    const G = kernel.binding();
    const N = kernel.binding();
    const W = kernel.binding();
    const H = kernel.binding();
    const NEXT = if (tentative) kernel.binding() else H;
    kernel.param_words = 1;
    const i = element(&b);
    const address = b.shl(R(i), 2);
    const slot = b.param(0);
    const current = b.add(R(b.shl(R(slot), 15)), R(address));
    const normalized = b.ld(N, .f32, R(address), 0, 5);
    b.st(NEXT, R(if (tentative) address else current), 0, 5, normalized);
    var convolution = b.mov(.f32, F(0));
    for (0..q.ple_conv_kernel) |tap| {
        const delay: u32 = @intCast((q.ple_conv_kernel - 1 - tap) * q.ple_ngram);
        const history = if (delay == 0) normalized else history: {
            const old = b.sub(R(b.add(R(slot), U(ple_history))), U(delay));
            const wrap = b.sel(.u32, b.icmp(.u32, .ge, R(old), U(ple_history)), R(b.sub(R(old), U(ple_history))), R(old));
            break :history b.ld(H, .f32, R(b.add(R(b.shl(R(wrap), 15)), R(address))), 0, 5);
        };
        const weight = b.ld(W, .f32, R(b.shl(R(i), 4)), @intCast(tap * 4), 5);
        convolution = b.fadd(R(convolution), R(b.fmul(R(history), R(weight))));
    }
    const x = b.ld(X, .f32, R(address), 0, 5);
    const gated = b.ld(G, .f32, R(address), 0, 5);
    b.st(X, R(address), 0, 5, b.fadd(R(x), R(b.fadd(R(gated), R(fastSilu(&b, convolution))))));
    try kernel.finish();
    return kernel;
}

// All routing stays on the device. The eight winners are selected in order
// with identical lower-index tie breaking to the CPU router.
pub fn routeExperts(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return routeExpertsImpl(storage, caps, false);
}

pub fn routeExpertsMarked(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return routeExpertsImpl(storage, caps, true);
}

fn routeExpertsImpl(storage: kir.Storage, caps: gpu.Caps, comptime mark: bool) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_route", 32);
    var b = Builder.init(&kernel, caps);
    const logits = kernel.binding();
    const ids = kernel.binding();
    const weights = kernel.binding();
    const needed = if (mark) kernel.binding() else 0;
    const t = b.tid(0);
    const token = b.gid(1);
    const logit_base = b.mul(R(token), U((q.experts + 1) * 4));
    const id_base = b.mul(R(token), U(q.active_experts * 4));
    const weight_base = b.mul(R(token), U((q.active_experts + 1) * 4));
    var values: [q.experts / 32]V = undefined;
    const negative = F(-@import("std").math.inf(f32));
    for (&values, 0..) |*value, i| value.* = b.mov(.f32, R(b.ld(logits, .f32, R(b.add(R(logit_base), R(b.shl(R(t), 2)))), @intCast(i * 128), 5)));
    var scores: [q.active_experts]V = undefined;
    var largest = V.none;
    for (0..q.active_experts) |i| {
        var local = values[0];
        var local_id = t;
        for (values[1..], 1..) |value, j| {
            const higher = b.fcmp(.gt, R(value), R(local));
            local = b.sel(.f32, higher, R(value), R(local));
            local_id = b.sel(.u32, higher, R(b.add(R(t), U(@intCast(j * 32)))), R(local_id));
        }
        const maximum = b.xorReduce(.fmax, .f32, local, 32, t);
        if (i == 0) largest = maximum;
        const candidate = b.sel(.u32, b.fcmp(.eq, R(local), R(maximum)), R(local_id), U(0xffffffff));
        const winner = b.xorReduce(.imin, .u32, candidate, 32, t);
        scores[i] = maximum;
        for (values, 0..) |value, j| {
            const id = b.add(R(t), U(@intCast(j * 32)));
            b.set(value, .sel, .f32, negative, R(value), R(b.icmp(.u32, .eq, R(id), R(winner))));
        }
        b.if_(b.icmp(.u32, .eq, R(t), U(0)));
        b.st(ids, R(id_base), @intCast(i * 4), 5, winner);
        if (mark) _ = kernel.atomic(.u32, .@"or", kir.global(needed, 32), R(b.shl(R(winner), 2)), U(1));
        b.endif();
    }
    b.if_(b.icmp(.u32, .eq, R(t), U(0)));
    var total = b.mov(.f32, F(0));
    for (&scores) |*score| {
        score.* = fastExp(&b, b.fsub(R(score.*), R(largest)));
        total = b.fadd(R(total), R(score.*));
    }
    const inverse = b.fdiv(F(1), R(total));
    for (scores, 0..) |score, i| b.st(weights, R(weight_base), @intCast(i * 4), 5, b.fmul(R(score), R(inverse)));
    b.st(weights, R(weight_base), q.active_experts * 4, 5, fastSigmoid(&b, b.ld(logits, .f32, R(logit_base), q.experts * 4, 5)));
    b.endif();
    try kernel.finish();
    return kernel;
}

pub fn clearExpertMarks(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_clear_expert_marks", threads);
    var b = Builder.init(&kernel, caps);
    const needed = kernel.binding();
    b.st(needed, R(b.shl(R(element(&b)), 2)), 0, 5, b.mov(.u32, U(0)));
    try kernel.finish();
    return kernel;
}

/// The mean square of every 32 values of up to three residual rows, 256 a
/// row, for the reports of what happens in the model. The parameters are the
/// rows' places in bytes.
pub fn residualStrength(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_residual_strength", 32);
    var b = Builder.init(&kernel, caps);
    const input = kernel.binding();
    const output = kernel.binding();
    kernel.param_words = 3;
    const row = b.gid(1);
    const cell = b.add(R(b.shl(R(b.gid(0)), 5)), R(b.tid(0)));
    const later = b.sel(.u32, b.icmp(.u32, .eq, R(row), U(1)), R(b.param(1)), R(b.param(2)));
    const start = b.sel(.u32, b.icmp(.u32, .eq, R(row), U(0)), R(b.param(0)), R(later));
    const address = b.add(R(start), R(b.shl(R(cell), 7)));
    var sum = b.mov(.f32, F(0));
    for (0..32) |i| {
        const value = b.ld(input, .f32, R(address), @intCast(i * 4), 5);
        sum = b.fadd(R(sum), R(b.fmul(R(value), R(value))));
    }
    b.st(output, R(b.add(R(b.shl(R(row), 10)), R(b.shl(R(cell), 2)))), 0, 5, b.fmul(R(sum), F(1.0 / 32.0)));
    try kernel.finish();
    return kernel;
}

test "the strength of residual rows" {
    const Memory = struct {
        var instructions: [1024]kir.Inst = undefined;
        var types: [1024]kir.Ty = undefined;
        var scratch: [8 << 20]u8 align(64) = undefined;
        var rows: [3][q.wide]f32 align(16) = undefined;
        var out: [3][256]f32 align(16) = undefined;
    };
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    const kernel = try residualStrength(.{ .insts = &Memory.instructions, .tys = &Memory.types }, caps);
    for (&Memory.rows, 0..) |*row, r| for (row, 0..) |*x, i| {
        x.* = @as(f32, @floatFromInt(i / 32)) * (if (i % 2 == 0) @as(f32, 1) else -1) + @as(f32, @floatFromInt(r));
    };
    // In another order than they lie.
    var work = gpu.Work.init(&Memory.scratch);
    var trap: gpu.interp.Trap = .{};
    _ = try gpu.interp.runKernel(&kernel, caps, .{ 8, 3, 1 }, &.{ std.mem.asBytes(&Memory.rows), std.mem.asBytes(&Memory.out) }, &.{ q.wide * 8, 0, q.wide * 4 }, &work, &trap);
    for ([_]usize{ 2, 0, 1 }, &Memory.out) |from, *got| for (got, 0..) |x, i| {
        const base: f32 = @floatFromInt(i);
        const shift: f32 = @floatFromInt(from);
        try std.testing.expectApproxEqAbs(base * base + shift * shift, x, 0.05);
    };
}

/// Flatten the expert routes of a speculative tile. Each record contains
/// the physical slot, the number of matching rows, and their packed
/// (token row, output expert) indices. Duplicate records are marked absent.
pub fn routeUnion(storage: kir.Storage, caps: gpu.Caps, comptime tokens: u32, comptime record_bytes: u32, comptime shared_tail: bool) !kir.Kernel {
    const total = tokens * q.active_experts;
    var kernel = k.begin(storage, "qwen4_route_union", 32);
    var b = Builder.init(&kernel, caps);
    const slots = kernel.binding();
    const map = kernel.binding();
    const candidate = b.tid(0);
    b.if_(b.icmp(.u32, .lt, R(candidate), U(total)));
    const record = b.mul(R(candidate), U(record_bytes));
    const slot = b.ld(slots, .u32, R(b.shl(R(candidate), 2)), 0, 5);
    const count = b.mov(.u32, U(0));
    const first = b.mov(.u32, R(candidate));
    for (0..3) |i| b.st(map, R(record), @intCast(8 + i * 4), 5, b.mov(.u32, U(0)));
    for (0..total) |i| {
        const other = b.ld(slots, .u32, U(0), @intCast(i * 4), 5);
        b.if_(b.icmp(.u32, .eq, R(slot), R(other)));
        b.set(first, .imin, .u32, R(first), U(@intCast(i)), NO);
        const row = i / q.active_experts;
        const expert = i % q.active_experts;
        const stride = if (shared_tail) q.active_experts else q.active_experts + 1;
        const target: u32 = @intCast((row << 16) | (row * stride + expert));
        b.st(map, R(b.add(R(record), R(b.shl(R(count), 2)))), 8, 5, b.mov(.u32, U(target)));
        b.set(count, .iadd, .u32, R(count), U(1), NO);
        b.endif();
    }
    b.st(map, R(record), 0, 5, b.sel(.u32, b.icmp(.u32, .eq, R(first), R(candidate)), R(slot), U(0xffffffff)));
    b.st(map, R(record), 4, 5, count);
    b.endif();
    try kernel.finish();
    return kernel;
}

/// Collect one bit and one route index per (physical cache slot, row).
/// Split an expert's occurrences into records sized for the projection kernel.
pub fn routeUnionGroups(storage: kir.Storage, caps: gpu.Caps, comptime tokens: u32, comptime targets: u32, comptime record_bytes: u32) !kir.Kernel {
    if ((targets != 3 and targets != 4 and targets != 8) or record_bytes != (targets + 2) * 4) return error.Unsupported;
    if (tokens == 96 or tokens == 192) return routeUnionLong(storage, caps, tokens, targets, record_bytes, false);
    if (tokens != 4 and tokens != 8 and tokens != 16 and tokens != 24 and tokens != 32) return error.Unsupported;
    const wide = tokens > 8;
    const total = tokens * q.active_experts;
    const group = if (tokens == 24) q.experts else total;
    const indices = q.experts * 4;
    const shared_bytes = indices * (1 + tokens);
    if (caps.max_group < group or caps.shared_bytes < shared_bytes) return error.Unsupported;
    var kernel = k.begin(storage, "qwen4_route_union_panel", group);
    kernel.shared_bytes = shared_bytes;
    var b = Builder.init(&kernel, caps);
    const slots = kernel.binding();
    const map = kernel.binding();
    const thread = b.tid(0);
    const active = if (tokens == 24) b.icmp(.u32, .lt, R(thread), U(total)) else V.none;
    const candidate = if (tokens == 24) b.umin(R(thread), U(total - 1)) else thread;
    const candidate_offset = b.shl(R(candidate), 2);
    const record = b.mul(R(candidate), U(record_bytes));
    const slot = b.ld(slots, .u32, R(candidate_offset), 0, 5);
    const slot_offset = b.shl(R(slot), 2);
    const row = b.shr(R(candidate), 3);
    const row_bit = b.op2(.shl, .u32, U(1), R(row));
    const slot_indices = b.mul(R(slot_offset), U(tokens));
    for (0..q.experts / group) |i| b.sts(R(b.shl(R(thread), 2)), @intCast(i * group * 4), b.mov(.u32, U(0)), 1);
    b.barrier();
    if (tokens == 24) b.if_(active);
    _ = kernel.atomic(.u32, .@"or", kir.shared(32), R(slot_offset), R(row_bit));
    const target = b.op2(.@"or", .u32, R(b.shl(R(row), 16)), R(candidate));
    b.sts(R(b.add(R(slot_indices), R(b.shl(R(row), 2)))), indices, target, 1);
    if (tokens == 24) b.endif();
    b.barrier();
    if (tokens == 24) b.if_(active);
    const mask = b.lds(.u32, R(slot_offset), 0, 1);
    const lower = b.band(R(mask), R(b.sub(R(row_bit), U(1))));
    const two_bits = b.sub(R(lower), R(b.band(R(b.shr(R(lower), 1)), U(if (wide) 0x55555555 else 0x55))));
    const nibble_mask = U(if (wide) 0x33333333 else 0x33);
    const nibbles = b.add(R(b.band(R(two_bits), nibble_mask)), R(b.band(R(b.shr(R(two_bits), 2)), nibble_mask)));
    const prior = if (wide) rank: {
        const counts = b.band(R(b.add(R(nibbles), R(b.shr(R(nibbles), 4)))), U(0x0f0f0f0f));
        break :rank b.shr(R(b.mul(R(counts), U(0x01010101))), 24);
    } else b.band(R(b.add(R(nibbles), R(b.shr(R(nibbles), 4)))), U(0xf));
    const leader = if (targets == 4 or targets == 8)
        b.icmp(.u32, .eq, R(b.band(R(prior), U(targets - 1))), U(0))
    else if (wide) first: {
        const quotient = b.shr(R(b.op2(.imulhi, .u32, R(prior), U(0xaaaaaaab))), 1);
        break :first b.icmp(.u32, .eq, R(prior), R(b.mul(R(quotient), U(3))));
    } else first: {
        const first_two = b.op2(.por, .pred, R(b.icmp(.u32, .eq, R(prior), U(0))), R(b.icmp(.u32, .eq, R(prior), U(3))));
        break :first if (tokens == 8) b.op2(.por, .pred, R(first_two), R(b.icmp(.u32, .eq, R(prior), U(6)))) else first_two;
    };
    b.st(map, R(record), 0, 5, b.sel(.u32, leader, R(slot), U(0xffffffff)));
    b.if_(leader);
    for (0..targets) |i| b.st(map, R(record), @intCast(8 + i * 4), 5, b.mov(.u32, U(0)));
    const live = b.mov(.u32, U(0));
    for (0..tokens) |i| {
        const present = b.icmp(.u32, .ne, R(b.band(R(mask), U(@as(u32, 1) << @as(u5, @intCast(i))))), U(0));
        const included = b.pand(b.icmp(.u32, .le, R(row), U(@intCast(i))), b.icmp(.u32, .lt, R(live), U(targets)));
        b.if_(b.pand(present, included));
        const index = b.lds(.u32, R(slot_indices), indices + @as(u32, @intCast(i * 4)), 1);
        b.st(map, R(b.add(R(record), R(b.shl(R(live), 2)))), 8, 5, index);
        b.set(live, .iadd, .u32, R(live), U(1), NO);
        b.endif();
    }
    b.st(map, R(record), 4, 5, live);
    b.endif();
    if (tokens == 24) b.endif();
    try kernel.finish();
    return kernel;
}

/// Bin one expert's routes across the prompt panel while retaining the
/// original row and output index for the projection and residual merge.
pub fn routeUnionCompact(storage: kir.Storage, caps: gpu.Caps, comptime tokens: u32, comptime targets: u32, comptime record_bytes: u32) !kir.Kernel {
    if ((tokens != 96 and tokens != 192) or (targets != 3 and targets != 4 and targets != 8) or record_bytes != (targets + 2) * 4) return error.Unsupported;
    return routeUnionLong(storage, caps, tokens, targets, record_bytes, true);
}

/// The gate and down projections have different X dimensions. Each
/// eight-word pair of dispatch records accumulates the same Y count.
pub fn clearUnionGrid(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_clear_union_grid", 32);
    var b = Builder.init(&kernel, caps);
    const grid = kernel.binding();
    kernel.param_words = 2;
    b.if_(b.icmp(.u32, .eq, R(b.tid(0)), U(0)));
    b.st(grid, U(0), 0, 5, b.param(0));
    b.st(grid, U(0), 4, 5, b.mov(.u32, U(0)));
    b.st(grid, U(0), 8, 5, b.mov(.u32, U(1)));
    b.st(grid, U(0), 16, 5, b.param(1));
    b.st(grid, U(0), 20, 5, b.mov(.u32, U(0)));
    b.st(grid, U(0), 24, 5, b.mov(.u32, U(1)));
    b.endif();
    try kernel.finish();
    return kernel;
}

fn routeUnionLong(storage: kir.Storage, caps: gpu.Caps, comptime tokens: u32, comptime targets: u32, comptime record_bytes: u32, comptime compact: bool) !kir.Kernel {
    const group = q.experts;
    const candidates = tokens * q.active_experts;
    const links = q.experts * 4;
    const counts = links + candidates * 4;
    const warp_sums = counts + q.experts * 4;
    const shared_bytes = if (compact) warp_sums + q.experts / 32 * 4 else counts;
    if (caps.subgroup != 32 or caps.max_group < group or caps.shared_bytes < shared_bytes) return error.Unsupported;
    var kernel = k.begin(storage, "qwen4_route_expert_panel", group);
    kernel.shared_bytes = shared_bytes;
    var b = Builder.init(&kernel, caps);
    const slots = kernel.binding();
    const map = kernel.binding();
    const grid = if (compact) kernel.binding() else 0;
    const expert = b.tid(0);
    const expert_byte = b.shl(R(expert), 2);
    const absent = U(0xffffffff);
    const shared = kir.shared(32);
    b.sts(R(expert_byte), 0, b.mov(.u32, absent), 1);
    if (compact) b.sts(R(expert_byte), counts, b.mov(.u32, U(0)), 1);
    b.barrier();

    // Insert each router result into its expert's shared list in one pass.
    // Each candidate owns its next pointer and its projection output row.
    for (0..candidates / group) |strip| {
        const candidate = b.add(R(expert), U(@intCast(strip * group)));
        const candidate_byte = b.shl(R(candidate), 2);
        const slot = b.ld(slots, .u32, R(candidate_byte), 0, 5);
        const slot_byte = b.shl(R(slot), 2);
        const previous = kernel.atomic(.u32, .xchg, shared, R(slot_byte), R(candidate));
        b.sts(R(candidate_byte), links, previous, 1);
        if (compact) _ = kernel.atomic(.u32, .add, shared, R(b.add(R(slot_byte), U(counts))), U(1));
    }
    b.barrier();

    const cursor = b.mov(.u32, R(b.lds(.u32, R(expert_byte), 0, 1)));
    const next_record = if (compact) base: {
        const collected = b.lds(.u32, R(expert_byte), counts, 1);
        const tiles = unionTileIndex(&b, b.add(R(collected), U(targets - 1)), targets);
        const prefix = expertBlockPrefix(&b, tiles, expert, warp_sums);
        b.if_(b.icmp(.u32, .eq, R(expert), U(0)));
        b.st(grid, U(0), 4, 5, prefix.total);
        b.st(grid, U(0), 20, 5, prefix.total);
        b.endif();
        break :base b.mov(.u32, R(b.sub(R(prefix.rank), R(tiles))));
    } else V.none;
    b.loop();
    b.brk(b.icmp(.u32, .eq, R(cursor), absent));
    const record = b.mul(R(if (compact) next_record else cursor), U(record_bytes));
    b.st(map, R(record), 0, 5, expert);
    const live = b.mov(.u32, U(0));
    for (0..targets) |i| {
        const field: u32 = @intCast(8 + i * 4);
        b.if_(b.icmp(.u32, .ne, R(cursor), absent));
        if (!compact and i != 0) {
            const unneeded = b.mul(R(cursor), U(record_bytes));
            b.st(map, R(unneeded), 0, 5, b.mov(.u32, absent));
        }
        const row = b.shr(R(cursor), 3);
        const target = b.bor(R(b.shl(R(row), 16)), R(cursor));
        b.st(map, R(record), field, 5, target);
        const next = b.lds(.u32, R(b.shl(R(cursor), 2)), links, 1);
        b.set(cursor, .mov, .u32, R(next), NO, NO);
        b.set(live, .iadd, .u32, R(live), U(1), NO);
        b.else_();
        b.st(map, R(record), field, 5, b.mov(.u32, U(0)));
        b.endif();
    }
    b.st(map, R(record), 4, 5, live);
    if (compact) b.set(next_record, .iadd, .u32, R(next_record), U(1), NO);
    b.endloop();
    try kernel.finish();
    return kernel;
}

fn unionTileIndex(b: *Builder, offset: V, comptime targets: u32) V {
    return switch (targets) {
        4 => b.shr(R(offset), 2),
        8 => b.shr(R(offset), 3),
        else => b.shr(R(b.op2(.imulhi, .u32, R(offset), U(0xaaaaaaab))), 1),
    };
}

test "route panels keep every expert result in bounded projection records" {
    inline for (.{4,8,16,24,32,96,192}) |rows| {
        try checkRouteUnionPanel(rows, 3, false);
        try checkRouteUnionPanel(rows, 4, false);
        try checkRouteUnionPanel(rows, 8, false);
    }
    inline for (.{96,192}) |rows| {
        try checkRouteUnionPanel(rows, 3, true);
        try checkRouteUnionPanel(rows, 4, true);
        try checkRouteUnionPanel(rows, 8, true);
    }
}

fn checkRouteUnionPanel(comptime rows: u32, comptime targets: u32, comptime compact: bool) !void {
    const count = rows * q.active_experts;
    const record_words = 2 + targets;
    const Memory = struct {
        var instructions: [4096]kir.Inst = undefined;
        var types: [4096]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
    };
    var slots: [count]u32 = undefined;
    for (&slots, 0..) |*slot, i| {
        const row = i / q.active_experts;
        const expert = i % q.active_experts;
        slot.* = switch (expert) {
            0 => 5,
            1 => @intCast(32 + row % 2),
            else => @intCast(64 + i % (q.experts - 64)),
        };
    }
    var records: [count][record_words]u32 = @splat(@splat(0xffffffff));
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    const caps = gpu.interp_caps;
    var dispatch: [8]u32 = @splat(0xffffffff);
    var work = gpu.Work.init(&Memory.work);
    var trap: gpu.interp.Trap = .{};
    if (compact) {
        const clear = try clearUnionGrid(storage, caps);
        _ = try gpu.interp.runKernel(&clear, caps, .{1, 1, 1}, &.{std.mem.asBytes(&dispatch)}, &.{64, 128}, &work, &trap);
    }
    const kernel = if (compact) try routeUnionCompact(storage, caps, rows, targets, record_words * 4)
        else try routeUnionGroups(storage, caps, rows, targets, record_words * 4);
    work = gpu.Work.init(&Memory.work);
    const bindings = [_][]u8{std.mem.asBytes(&slots), std.mem.asBytes(&records), std.mem.asBytes(&dispatch)};
    _ = try gpu.interp.runKernel(&kernel, caps, .{1, 1, 1},
        bindings[0..if (compact) 3 else 2], &.{}, &work, &trap);
    if (compact) {
        try std.testing.expect(dispatch[1] > 0 and dispatch[1] <= count);
        try std.testing.expectEqualSlices(u32, &.{64, dispatch[1], 1}, dispatch[0..3]);
        try std.testing.expectEqualSlices(u32, &.{128, dispatch[1], 1}, dispatch[4..7]);
        for (records[0..dispatch[1]]) |record| try std.testing.expect(record[0] != 0xffffffff);
        for (records[dispatch[1]..]) |record| try std.testing.expectEqual(@as(u32, 0xffffffff), record[0]);
    }
    var seen: [count]bool = @splat(false);
    var common_records: usize = 0;
    for (records) |record| {
        if (record[0] == 0xffffffff) continue;
        if (record[0] == 5) common_records += 1;
        const live = record[1];
        try std.testing.expect(live > 0 and live <= targets);
        for (record[2..][0..live]) |target| {
            const index = target & 0xffff;
            try std.testing.expect(index < count and !seen[index]);
            seen[index] = true;
            try std.testing.expectEqual(index / q.active_experts, target >> 16);
            try std.testing.expectEqual(slots[index], record[0]);
        }
    }
    try std.testing.expectEqual((rows + targets - 1) / @as(usize, targets), common_records);
    try std.testing.expectEqualSlices(bool, &@as([count]bool, @splat(true)), &seen);
}

/// Coalesced sparse DMA from the host-visible expert planes into VRAM.
pub fn gatherExperts(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_gather_experts", 128);
    var b = Builder.init(&kernel, caps);
    const source = kernel.binding();
    const destination = kernel.binding();
    const route = kernel.binding();
    kernel.param_words = 1;
    const expert = b.gid(1);
    const stride = b.param(0);
    const offset = b.shl(R(element(&b)), 4);
    const selected = b.ld(route, .u32, R(b.shl(R(expert), 2)), 0, 5);
    b.if_(b.icmp(.u32, .lt, R(offset), R(stride)));
    const from = b.add(R(b.mul(R(selected), R(stride))), R(offset));
    const to = b.add(R(b.mul(R(expert), R(stride))), R(offset));
    b.st(destination, R(to), 0, 7, b.ldv(source, .u32, R(from), 0, 4));
    b.endif();
    try kernel.finish();
    return kernel;
}

/// A Q8_0 row is packed in tiles of 32 blocks. Each lane owns one block,
/// with all scales first and each packed integer word contiguous across a warp.
/// This keeps the original 34 bytes per block and exposes 32 independent dots.
pub fn q80Tiled(storage: kir.Storage, caps: gpu.Caps, comptime count: u32) !kir.Kernel {
    return q80TiledImpl(storage, caps, count, false);
}

pub fn q80Panels(storage: kir.Storage, caps: gpu.Caps, comptime count: u32) !kir.Kernel {
    return q80TiledImpl(storage, caps, count, true);
}

fn q80TiledImpl(storage: kir.Storage, caps: gpu.Caps, comptime count: u32, comptime panels: bool) !kir.Kernel {
    var kernel = k.begin(storage, if (panels) "qwen4_q80_panels" else if (count == 1) "qwen4_q80_tiled" else "qwen4_q80_pair", 32);
    var b = Builder.init(&kernel, caps);
    const W = kernel.binding();
    const AQ = kernel.binding();
    const AD = kernel.binding();
    const Y = kernel.binding();
    kernel.param_words = if (count == 1 and !panels) 1 else 2;
    const tiles = b.param(0);
    const panel_row = if (panels) b.mul(R(b.gid(1)), U(count)) else V.none;
    const panel_input = if (panels) b.mul(R(panel_row), R(b.shl(R(tiles), 5))) else V.none;
    const panel_output = if (panels) b.mul(R(panel_row), R(b.param(1))) else V.none;
    const lane = b.tid(0);
    const row = b.gid(0);
    const chunk = b.mov(.u32, U(0));
    const row_base = b.mul(R(b.mul(R(row), R(tiles))), U(1088));
    var result: [count]V = undefined;
    for (&result) |*value| value.* = b.mov(.f32, F(0));
    b.loop();
    const base = b.add(R(row_base), R(b.mul(R(chunk), U(1088))));
    const local_block = b.add(R(b.shl(R(chunk), 5)), R(lane));
    const block = if (panels) b.add(R(local_block), R(panel_input)) else local_block;
    const scale = b.half(b.ld(W, .u32, R(b.add(R(base), R(b.shl(R(lane), 1)))), 0, 4), false);
    const weight_address = b.add(R(base), R(b.shl(R(lane), 2)));
    var packed_weights: [8]V = undefined;
    for (&packed_weights, 0..) |*word, i| word.* = b.ld(W, .u32, R(weight_address), @intCast(64 + i * 128), 5);

    for (result, 0..) |value, token| {
        const input_block = if (token == 0) block else b.add(R(block), R(b.mul(R(tiles), U(@intCast(32 * token)))));
        const aq_address = b.shl(R(input_block), 5);
        const aq0 = b.ldv(AQ, .u32, R(aq_address), 0, 4);
        const aq1 = b.ldv(AQ, .u32, R(aq_address), 16, 4);
        var dot = b.mov(.i32, k.I(0));
        for (packed_weights, 0..) |word, i| {
            const activation = k.at(if (i < 4) aq0 else aq1, i % 4);
            dot = b.dot4(.s8s8, R(activation), R(word), R(dot));
        }
        const act_scale = b.ld(AD, .f32, R(b.shl(R(input_block), 2)), 0, 5);
        const f = b.fmul(R(b.fmul(R(scale), R(act_scale))), R(b.i2f(dot)));
        b.set(value, .fadd, .f32, R(value), R(f), NO);
    }
    b.set(chunk, .iadd, .u32, R(chunk), U(1), NO);
    b.brk(b.icmp(.u32, .ge, R(chunk), R(tiles)));
    b.endloop();
    for (result, 0..) |value, token| {
        const sum = b.xorReduce(.fadd, .f32, value, 32, lane);
        const local = if (token == 0) row else b.add(R(row), R(b.mul(R(b.param(1)), U(@intCast(token)))));
        const index = if (panels) b.add(R(local), R(panel_output)) else local;
        b.if_(b.icmp(.u32, .eq, R(lane), U(0)));
        b.st(Y, R(b.shl(R(index), 2)), 0, 5, sum);
        b.endif();
    }
    try kernel.finish();
    return kernel;
}

/// Map selected logical experts to fixed VRAM cache slots. FIFO eviction
/// skips every slot needed by this layer's current token.
pub fn cacheRoute(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return cacheRouteTile(storage, caps, 1);
}

/// Protect the experts required by every token before allocating cache misses.
pub fn cacheRouteTile(storage: kir.Storage, caps: gpu.Caps, comptime tokens: u32) !kir.Kernel {
    const count = tokens * q.active_experts;
    var kernel = k.begin(storage, "qwen4_cache_route", 32);
    var b = Builder.init(&kernel, caps);
    const selected = kernel.binding();
    const meta = kernel.binding();
    const slots = kernel.binding();
    const misses = kernel.binding();
    kernel.param_words = 1;
    const capacity = b.param(0);
    const absent = U(0xffffffff);
    b.if_(b.icmp(.u32, .eq, R(b.tid(0)), U(0)));
    var owners: [count]V = undefined;
    var assigned: [count]V = undefined;
    for (0..count) |i| {
        owners[i] = b.ld(selected, .u32, U(0), @intCast(i * 4), 5);
        assigned[i] = b.mov(.u32, R(b.ld(meta, .u32, R(b.shl(R(owners[i]), 2)), 0, 5)));
    }
    const cursor = b.mov(.u32, R(b.ld(meta, .u32, U(0), 2 * q.experts * 4, 5)));
    const miss_count = b.mov(.u32, U(0));
    for (0..count) |i| {
        // An earlier token can have installed an expert also needed here.
        if (tokens > 1) b.set(assigned[i], .mov, .u32, R(b.ld(meta, .u32, R(b.shl(R(owners[i]), 2)), 0, 5)), NO, NO);
        const miss = b.icmp(.u32, .eq, R(assigned[i]), absent);
        b.st(misses, U(0), @intCast(i * 4), 5, b.sel(.u32, miss, U(1), U(0)));
        b.if_(miss);
        b.set(miss_count, .iadd, .u32, R(miss_count), U(1), NO);
        const victim = b.mov(.u32, R(cursor));
        b.loop();
        var allowed = b.icmp(.u32, .ne, R(victim), R(assigned[0]));
        for (assigned[1..]) |other| allowed = b.pand(allowed, b.icmp(.u32, .ne, R(victim), R(other)));
        const next = b.add(R(victim), U(1));
        b.set(cursor, .sel, .u32, U(0), R(next), R(b.icmp(.u32, .ge, R(next), R(capacity))));
        b.brk(allowed);
        b.set(victim, .mov, .u32, R(cursor), NO, NO);
        b.endloop();
        const old = b.ld(meta, .u32, R(b.shl(R(victim), 2)), q.experts * 4, 5);
        b.if_(b.icmp(.u32, .ne, R(old), absent));
        b.st(meta, R(b.shl(R(old), 2)), 0, 5, b.mov(.u32, absent));
        b.endif();
        b.st(meta, R(b.shl(R(victim), 2)), q.experts * 4, 5, owners[i]);
        b.st(meta, R(b.shl(R(owners[i]), 2)), 0, 5, victim);
        b.set(assigned[i], .mov, .u32, R(victim), NO, NO);
        b.endif();
        b.st(slots, U(0), @intCast(i * 4), 5, assigned[i]);
    }
    const counters = 2 * q.experts * 4;
    b.st(meta, U(0), counters, 5, cursor);
    const previous_accesses = b.ld(meta, .u32, U(0), counters + 4, 5);
    const previous_misses = b.ld(meta, .u32, U(0), counters + 8, 5);
    b.st(meta, U(0), counters + 4, 5, b.add(R(previous_accesses), U(count)));
    b.st(meta, U(0), counters + 8, 5, b.add(R(previous_misses), R(miss_count)));
    b.endif();
    try kernel.finish();
    return kernel;
}

fn warpPrefix(b: *Builder, value: V, lane: V) V {
    var sum = value;
    comptime var distance = 1;
    inline while (distance < 32) : (distance *= 2) {
        const previous = b.shfl(.up, sum, U(distance));
        sum = b.sel(.u32, b.icmp(.u32, .ge, R(lane), U(distance)), R(b.add(R(sum), R(previous))), R(sum));
    }
    return sum;
}

/// Map a decode tile's experts in one warp. Protect all hits first, then
/// pair unique misses and free slots in FIFO order with two prefix sums.
pub fn cacheRouteWarp(storage: kir.Storage, caps: gpu.Caps, comptime tokens: u32, compact: bool) !kir.Kernel {
    const count = tokens * q.active_experts;
    if (caps.subgroup != 32 or count > 32 or caps.shared_bytes < (q.experts + count) * 4) return error.Unsupported;
    var kernel = k.begin(storage, "qwen4_cache_route_warp", 32);
    var b = Builder.init(&kernel, caps);
    const selected = kernel.binding();
    const meta = kernel.binding();
    const slots = kernel.binding();
    const misses = kernel.binding();
    kernel.param_words = 1;
    kernel.shared_bytes = (q.experts + count) * 4;
    const capacity = b.param(0);
    const lane = b.tid(0);
    const active = b.icmp(.u32, .lt, R(lane), U(count));
    const output_offset = b.shl(R(lane), 2);
    const expert = b.ld(selected, .u32, R(b.shl(R(b.umin(R(lane), U(count - 1))), 2)), 0, 5);
    const expert_offset = b.shl(R(expert), 2);
    const initial = b.ld(meta, .u32, R(expert_offset), 0, 5);
    const missing = b.icmp(.u32, .eq, R(initial), U(0xffffffff));
    var first = lane;
    if (tokens > 1) for (0..count) |i| {
        const peer = b.shfl(.idx, expert, U(@intCast(i)));
        const owner = b.sel(.u32, b.icmp(.u32, .eq, R(expert), R(peer)), U(@intCast(i)), R(lane));
        first = b.umin(R(first), R(owner));
    };
    const primary = b.pand(active, b.icmp(.u32, .eq, R(first), R(lane)));
    const miss = b.pand(primary, missing);
    const mark = b.sel(.u32, miss, U(1), U(0));
    const rank = warpPrefix(&b, mark, lane);
    const miss_count = b.shfl(.idx, rank, U(31));
    const counters = 2 * q.experts * 4;
    const assigned = b.mov(.u32, R(initial));
    b.if_(b.icmp(.u32, .ne, R(miss_count), U(0)));
    const zero = b.mov(.u32, U(0));
    for (0..q.experts / 32) |chunk| b.sts(R(output_offset), @intCast(chunk * 32 * 4), zero, 1);
    b.barrier();
    b.if_(b.pand(primary, b.icmp(.u32, .ne, R(initial), U(0xffffffff))));
    b.sts(R(b.shl(R(initial), 2)), 0, b.mov(.u32, U(1)), 1);
    b.endif();
    b.barrier();
    const cursor = b.ld(meta, .u32, U(0), counters, 5);
    const scanned = b.mov(.u32, U(0));
    const offset = b.mov(.u32, R(lane));
    b.loop();
    const raw_slot = b.add(R(cursor), R(offset));
    const slot = b.sel(.u32, b.icmp(.u32, .ge, R(raw_slot), R(capacity)), R(b.sub(R(raw_slot), R(capacity))), R(raw_slot));
    const safe_slot = b.umin(R(slot), R(b.sub(R(capacity), U(1))));
    const busy = b.lds(.u32, R(b.shl(R(safe_slot), 2)), 0, 1);
    const free = b.pand(b.icmp(.u32, .eq, R(busy), U(0)), b.icmp(.u32, .lt, R(offset), R(capacity)));
    const free_count = warpPrefix(&b, b.sel(.u32, free, U(1), U(0)), lane);
    const ordinal = b.add(R(scanned), R(free_count));
    b.if_(b.pand(free, b.icmp(.u32, .le, R(ordinal), R(miss_count))));
    b.sts(R(b.shl(R(b.sub(R(ordinal), U(1))), 2)), q.experts * 4, slot, 1);
    b.endif();
    b.set(scanned, .iadd, .u32, R(scanned), R(b.shfl(.idx, free_count, U(31))), NO);
    b.brk(b.icmp(.u32, .ge, R(scanned), R(miss_count)));
    b.set(offset, .iadd, .u32, R(offset), U(32), NO);
    b.endloop();
    b.barrier();
    b.if_(miss);
    b.set(assigned, .mov, .u32, R(b.lds(.u32, R(b.shl(R(b.sub(R(rank), U(1))), 2)), q.experts * 4, 1)), NO, NO);
    if (compact) b.st(misses, R(b.shl(R(rank), 2)), 0, 5, lane);
    const slot_offset = b.shl(R(assigned), 2);
    const victim = b.ld(meta, .u32, R(slot_offset), q.experts * 4, 5);
    b.if_(b.icmp(.u32, .ne, R(victim), U(0xffffffff)));
    b.st(meta, R(b.shl(R(victim), 2)), 0, 5, b.mov(.u32, U(0xffffffff)));
    b.endif();
    b.st(meta, R(slot_offset), q.experts * 4, 5, expert);
    b.st(meta, R(expert_offset), 0, 5, assigned);
    b.if_(b.icmp(.u32, .eq, R(rank), R(miss_count)));
    const next = b.add(R(assigned), U(1));
    b.st(meta, U(0), counters, 5, b.sel(.u32, b.icmp(.u32, .eq, R(next), R(capacity)), U(0), R(next)));
    b.endif();
    b.endif();
    b.endif();
    const routed = if (tokens > 1) b.shfl(.idx, assigned, R(first)) else assigned;
    b.if_(active);
    b.st(slots, R(output_offset), 0, 5, routed);
    if (!compact) b.st(misses, R(output_offset), 0, 5, mark);
    b.endif();
    b.if_(b.icmp(.u32, .eq, R(lane), U(0)));
    const accesses = b.ld(meta, .u32, U(0), counters + 4, 5);
    const prior_misses = b.ld(meta, .u32, U(0), counters + 8, 5);
    b.st(meta, U(0), counters + 4, 5, b.add(R(accesses), U(count)));
    b.st(meta, U(0), counters + 8, 5, b.add(R(prior_misses), R(miss_count)));
    if (compact) b.st(misses, U(0), 0, 5, miss_count);
    b.endif();
    try kernel.finish();
    return kernel;
}

test "warp cache routing preserves the serial FIFO slots and counters" {
    const Memory = struct {
        var instructions: [4096]kir.Inst = undefined;
        var types: [4096]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
    };
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    inline for (1..4) |tokens| {
        const count = q.active_experts * tokens;
        const capacity = count + 9;
        var serial = [_]u32{0xffffffff} ** (2 * q.experts + 4);
        @memset(serial[2 * q.experts ..], 0);
        serial[2 * q.experts] = capacity - 2;
        var parallel = serial;
        var packed_meta = serial;
        var selected: [count]u32 = undefined;
        var expected: [2][count]u32 = undefined;
        var actual: [2][count]u32 = undefined;
        var packed_rows: [count + 1]u32 = undefined;
        for (0..17) |round| {
            for (&selected, 0..) |*id, i| {
                const start = (round / 2) * 3;
                const row = i / q.active_experts;
                const expert = i % q.active_experts;
                const row_offset = if (round % 4 < 2 and expert % 2 == 0) 0 else row * 2;
                id.* = @intCast((start + row_offset + expert * 5) % q.experts);
            }
            var workspace = gpu.Work.init(&Memory.work);
            var trap: gpu.interp.Trap = .{};
            const scalar_kernel = try cacheRouteTile(storage, caps, tokens);
            _ = try gpu.interp.runKernel(&scalar_kernel, caps, .{1, 1, 1}, &.{
                std.mem.asBytes(&selected), std.mem.asBytes(&serial), std.mem.asBytes(&expected[0]), std.mem.asBytes(&expected[1]),
            }, &.{capacity}, &workspace, &trap);
            workspace = gpu.Work.init(&Memory.work);
            const warp_kernel = try cacheRouteWarp(storage, caps, tokens, false);
            _ = try gpu.interp.runKernel(&warp_kernel, caps, .{1, 1, 1}, &.{
                std.mem.asBytes(&selected), std.mem.asBytes(&parallel), std.mem.asBytes(&actual[0]), std.mem.asBytes(&actual[1]),
            }, &.{capacity}, &workspace, &trap);
            try std.testing.expectEqualSlices(u32, &serial, &parallel);
            try std.testing.expectEqualSlices(u32, &expected[0], &actual[0]);
            try std.testing.expectEqualSlices(u32, &expected[1], &actual[1]);
            workspace = gpu.Work.init(&Memory.work);
            const packed_kernel = try cacheRouteWarp(storage, caps, tokens, true);
            _ = try gpu.interp.runKernel(&packed_kernel, caps, .{1, 1, 1}, &.{
                std.mem.asBytes(&selected), std.mem.asBytes(&packed_meta), std.mem.asBytes(&actual[0]), std.mem.asBytes(&packed_rows),
            }, &.{capacity}, &workspace, &trap);
            try std.testing.expectEqualSlices(u32, &serial, &packed_meta);
            try std.testing.expectEqualSlices(u32, &expected[0], &actual[0]);
            var miss: usize = 0;
            for (expected[1], 0..) |needed, i| {
                if (needed == 0) continue;
                miss += 1;
                try std.testing.expectEqual(@as(u32, @intCast(i)), packed_rows[miss]);
            }
            try std.testing.expectEqual(@as(u32, @intCast(miss)), packed_rows[0]);
        }
    }
}

/// Transfer only missing experts, each to its newly assigned cache slot.
/// One warp per 512-byte stripe, all of an expert's stripes in flight: on the
/// RTX 5070 Laptop 22 GB/s over PCIe, where 8 stripes of 128 threads gave 9.
pub const cache_gather_groups = 512;
pub const staged_expert_stripes = 512;
const gather_threads = 32;

/// Copy each selected expert into its stable ID slot for this prompt chunk.
/// Every workgroup chooses its source tier once for a single expert.
pub fn stageExpertWeights(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_stage_expert", gather_threads);
    var b = Builder.init(&kernel, caps);
    const device = kernel.binding();
    const host = kernel.binding();
    const destination = kernel.binding();
    const needed = kernel.binding();
    const meta = kernel.binding();
    kernel.param_words = 1;
    const stride = b.param(0);
    const id = b.gid(1);
    const address = b.shl(R(id), 2);
    const mark = b.ld(needed, .u32, R(address), 0, 5);
    const slot = b.ld(meta, .u32, R(address), 0, 5);
    const hit = b.icmp(.u32, .ne, R(slot), U(0xffffffff));
    b.if_(b.icmp(.u32, .ne, R(mark), U(0)));
    const first = b.icmp(.u32, .eq, R(b.bor(R(b.gid(0)), R(b.tid(0)))), U(0));
    b.if_(b.pand(first, b.icmp(.u32, .eq, R(slot), U(0xffffffff))));
    _ = kernel.atomic(.u32, .add, kir.global(meta, 32), U(2 * q.experts * 4 + 12), U(1));
    b.endif();
    const to = b.mul(R(id), R(stride));
    const thread = b.add(R(b.mul(R(b.gid(0)), U(gather_threads))), R(b.tid(0)));
    b.if_(hit);
    inline for (.{ true, false }) |resident| {
        if (!resident) b.else_();
        const from = if (resident) b.mul(R(slot), R(stride)) else to;
        const offset = b.mov(.u32, R(b.shl(R(thread), 4)));
        b.loop();
        b.brk(b.icmp(.u32, .ge, R(offset), R(stride)));
        b.st(destination, R(b.add(R(to), R(offset))), 0, 7,
            b.ldv(if (resident) device else host, .u32, R(b.add(R(from), R(offset))), 0, 4));
        b.set(offset, .iadd, .u32, R(offset), U(staged_expert_stripes * gather_threads * 16), NO);
        b.endloop();
    }
    b.endif();
    b.endif();
    try kernel.finish();
    return kernel;
}
pub const packed_cache_groups = 4 * cache_gather_groups;

/// A fixed grid limits the work issued when every expert is resident.
/// Each miss copies disjoint 512-byte stripes across the launched groups.
pub fn gatherCache(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_gather_cache", gather_threads);
    var b = Builder.init(&kernel, caps);
    const source = kernel.binding();
    const destination = kernel.binding();
    const selected = kernel.binding();
    const slots = kernel.binding();
    const misses = kernel.binding();
    kernel.param_words = 1;
    const expert = b.gid(1);
    const stride = b.param(0);
    const miss = b.ld(misses, .u32, R(b.shl(R(expert), 2)), 0, 5);
    b.if_(b.icmp(.u32, .ne, R(miss), U(0)));
    const id = b.ld(selected, .u32, R(b.shl(R(expert), 2)), 0, 5);
    const slot = b.ld(slots, .u32, R(b.shl(R(expert), 2)), 0, 5);
    const source_base = b.mul(R(id), R(stride));
    const destination_base = b.mul(R(slot), R(stride));
    const offset = b.mov(.u32, R(b.shl(R(b.add(R(b.mul(R(b.gid(0)), U(gather_threads))), R(b.tid(0)))), 4)));
    b.loop();
    b.brk(b.icmp(.u32, .ge, R(offset), R(stride)));
    const from = b.add(R(source_base), R(offset));
    const to = b.add(R(destination_base), R(offset));
    b.st(destination, R(to), 0, 7, b.ldv(source, .u32, R(from), 0, 4));
    b.set(offset, .iadd, .u32, R(offset), U(cache_gather_groups * gather_threads * 16), NO);
    b.endloop();
    b.endif();
    try kernel.finish();
    return kernel;
}

const Prefix = struct { rank: V, total: V };

/// Eight warp scans and one shared total per warp give a deterministic
/// prefix in thread order, with separate scratch for each scan.
fn expertBlockPrefix(b: *Builder, value: V, tid: V, scratch: u32) Prefix {
    const lane = b.band(R(tid), U(31));
    const warp = b.shr(R(tid), 5);
    const within = warpPrefix(b, value, lane);
    b.if_(b.icmp(.u32, .eq, R(lane), U(31)));
    b.sts(R(b.shl(R(warp), 2)), scratch, within, 1);
    b.endif();
    b.barrier();
    var rank = within;
    var total = b.mov(.u32, U(0));
    for (0..q.experts / 32) |i| {
        const sum = b.lds(.u32, U(0), scratch + @as(u32, @intCast(i * 4)), 1);
        rank = b.add(R(rank), R(b.sel(.u32, b.icmp(.u32, .gt, R(warp), U(@intCast(i))), R(sum), U(0))));
        total = b.add(R(total), R(sum));
    }
    return .{ .rank = rank, .total = total };
}

/// Protect every resident hit in an eight-row prompt panel before selecting
/// FIFO victims. Each distinct miss reserves one slot and one gather entry.
pub fn cacheRouteEight(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return cacheRouteBlock(storage, caps, 8, false);
}

pub fn cacheRouteSixteen(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return cacheRouteBlock(storage, caps, 16, false);
}

/// Prioritize slots whose last use is older than two cache working sets.
/// A second FIFO pass supplies warm victims if there are too few cold slots.
pub fn cacheRouteAged(storage: kir.Storage, caps: gpu.Caps, comptime tokens: u32) !kir.Kernel {
    return cacheRouteBlock(storage, caps, tokens, true);
}

fn cacheRouteBlock(storage: kir.Storage, caps: gpu.Caps, comptime tokens: u32, comptime aged: bool) !kir.Kernel {
    const count = tokens * q.active_experts;
    if (count == 0 or count > 16 * q.active_experts) return error.Unsupported;
    const first_by_expert = 0;
    const busy_slots = first_by_expert + q.experts * 4;
    const victims = busy_slots + q.experts * 4;
    const assignments = victims + count * 4;
    const misses_prefix = assignments + count * 4;
    const free_prefix = misses_prefix + q.experts / 32 * 4;
    const warm_prefix = free_prefix + q.experts / 32 * 4;
    const shared_bytes = warm_prefix + (if (aged) q.experts / 32 * 4 else 0);
    if (caps.subgroup != 32 or caps.max_group < q.experts or caps.shared_bytes < shared_bytes) return error.Unsupported;
    var kernel = k.begin(storage, "qwen4_cache_route_eight", q.experts);
    var b = Builder.init(&kernel, caps);
    const selected = kernel.binding();
    const meta = kernel.binding();
    const slots = kernel.binding();
    const misses = kernel.binding();
    kernel.param_words = 1;
    kernel.shared_bytes = shared_bytes;
    const capacity = b.param(0);
    const tid = b.tid(0);
    const offset = b.shl(R(tid), 2);
    const active = b.icmp(.u32, .lt, R(tid), U(count));
    const absent = U(0xffffffff);
    const expert = b.ld(selected, .u32, R(b.shl(R(b.umin(R(tid), U(count - 1))), 2)), 0, 5);
    const expert_offset = b.shl(R(expert), 2);
    b.sts(R(offset), first_by_expert, b.mov(.u32, absent), 1);
    b.sts(R(offset), busy_slots, b.mov(.u32, U(0)), 1);
    b.barrier();
    b.if_(active);
    _ = kernel.atomic(.u32, .min, kir.shared(32), R(expert_offset), R(tid));
    b.endif();
    b.barrier();
    const first = b.lds(.u32, R(expert_offset), first_by_expert, 1);
    const primary = b.pand(active, b.icmp(.u32, .eq, R(first), R(tid)));
    const initial = b.ld(meta, .u32, R(expert_offset), 0, 5);
    const absent_initial = b.icmp(.u32, .eq, R(initial), absent);
    const missing = b.pand(primary, absent_initial);
    b.if_(b.pand(primary, b.icmp(.u32, .ne, R(initial), absent)));
    b.sts(R(b.shl(R(initial), 2)), busy_slots, b.mov(.u32, U(1)), 1);
    b.endif();

    const missing_order = expertBlockPrefix(&b, b.sel(.u32, missing, U(1), U(0)), tid, misses_prefix);
    const counters = 2 * q.experts * 4;
    const assigned = b.mov(.u32, R(initial));
    const time = if (aged) b.ld(meta, .u32, U(0), counters + 4, 5) else V.none;
    b.if_(b.icmp(.u32, .ne, R(missing_order.total), U(0)));
    const cursor = b.ld(meta, .u32, U(0), counters, 5);
    const in_range = b.icmp(.u32, .lt, R(tid), R(capacity));
    const advanced = b.add(R(cursor), R(tid));
    const wrapped = b.sel(.u32, b.icmp(.u32, .ge, R(advanced), R(capacity)), R(b.sub(R(advanced), R(capacity))), R(advanced));
    const slot = b.umin(R(wrapped), R(b.sub(R(capacity), U(1))));
    const busy = b.lds(.u32, R(b.shl(R(slot), 2)), busy_slots, 1);
    const free = b.pand(in_range, b.icmp(.u32, .eq, R(busy), U(0)));
    if (aged) {
        const slot_offset = b.shl(R(slot), 2);
        const owner = b.ld(meta, .u32, R(slot_offset), q.experts * 4, 5);
        const touched = b.ld(meta, .u32, R(slot_offset), counters + 16, 5);
        const age = b.sub(R(time), R(touched));
        const hot = b.pand(b.icmp(.u32, .ne, R(owner), absent), b.icmp(.u32, .lt, R(age), R(b.shl(R(capacity), 1))));
        const stale = b.icmp(.u32, .eq, R(b.sel(.u32, hot, U(1), U(0))), U(0));
        const cold = b.pand(free, stale);
        const warm = b.pand(free, hot);
        const cold_order = expertBlockPrefix(&b, b.sel(.u32, cold, U(1), U(0)), tid, free_prefix);
        const warm_order = expertBlockPrefix(&b, b.sel(.u32, warm, U(1), U(0)), tid, warm_prefix);
        const ordinal = b.sel(.u32, stale, R(cold_order.rank), R(b.add(R(cold_order.total), R(warm_order.rank))));
        b.if_(b.pand(free, b.icmp(.u32, .le, R(ordinal), R(missing_order.total))));
        b.sts(R(b.shl(R(b.sub(R(ordinal), U(1))), 2)), victims, slot, 1);
        b.endif();
    } else {
        const free_order = expertBlockPrefix(&b, b.sel(.u32, free, U(1), U(0)), tid, free_prefix);
        b.if_(b.pand(free, b.icmp(.u32, .le, R(free_order.rank), R(missing_order.total))));
        b.sts(R(b.shl(R(b.sub(R(free_order.rank), U(1))), 2)), victims, slot, 1);
        b.endif();
    }
    b.barrier();
    b.if_(missing);
    b.set(assigned, .mov, .u32, R(b.lds(.u32, R(b.shl(R(b.sub(R(missing_order.rank), U(1))), 2)), victims, 1)), NO, NO);
    const slot_offset = b.shl(R(assigned), 2);
    const victim = b.ld(meta, .u32, R(slot_offset), q.experts * 4, 5);
    b.if_(b.icmp(.u32, .ne, R(victim), absent));
    b.st(meta, R(b.shl(R(victim), 2)), 0, 5, b.mov(.u32, absent));
    b.endif();
    b.st(meta, R(slot_offset), q.experts * 4, 5, expert);
    b.st(meta, R(expert_offset), 0, 5, assigned);
    b.st(misses, R(b.shl(R(missing_order.rank), 2)), 0, 5, tid);
    b.if_(b.icmp(.u32, .eq, R(missing_order.rank), R(missing_order.total)));
    const next = b.add(R(assigned), U(1));
    b.st(meta, U(0), counters, 5, b.sel(.u32, b.icmp(.u32, .eq, R(next), R(capacity)), U(0), R(next)));
    b.endif();
    b.endif();
    b.endif();
    b.if_(primary);
    if (aged) b.st(meta, R(b.shl(R(assigned), 2)), counters + 16, 5, time);
    b.sts(R(offset), assignments, assigned, 1);
    b.endif();
    b.barrier();
    b.if_(active);
    b.st(slots, R(offset), 0, 5, b.lds(.u32, R(b.shl(R(first), 2)), assignments, 1));
    b.endif();
    b.if_(b.icmp(.u32, .eq, R(tid), U(0)));
    const accesses = b.ld(meta, .u32, U(0), counters + 4, 5);
    const prior_misses = b.ld(meta, .u32, U(0), counters + 8, 5);
    b.st(meta, U(0), counters + 4, 5, b.add(R(accesses), U(count)));
    b.st(meta, U(0), counters + 8, 5, b.add(R(prior_misses), R(missing_order.total)));
    b.st(misses, U(0), 0, 5, missing_order.total);
    b.endif();
    try kernel.finish();
    return kernel;
}

test "aged cache routing protects current experts and prioritizes stale victims" {
    const absent = std.math.maxInt(u32);
    const counters = 2 * q.experts;
    const timestamps = counters + 4;
    const Memory = struct {
        var instructions: [4096]kir.Inst = undefined;
        var types: [4096]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
    };
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    inline for (.{1,3,8,16}) |tokens| {
        const count = tokens * q.active_experts;
        const capacity = count + 17;
        const kernel = try cacheRouteAged(storage, caps, tokens);
        var expected_meta: [timestamps + q.experts]u32 = @splat(absent);
        @memset(expected_meta[counters..], 0);
        expected_meta[counters] = capacity - 2;
        var actual_meta = expected_meta;
        var trap: gpu.interp.Trap = .{};
        for (0..24) |round| {
            var selected: [count]u32 = undefined;
            var needed: [q.experts]bool = @splat(false);
            for (&selected, 0..) |*id,i| {
                id.* = @intCast(if (i % 3 == 0) i % 13 else (round * 17 + i * 11) % q.experts);
                needed[id.*] = true;
            }
            const time = expected_meta[counters+1];
            var victims: [capacity]u32 = undefined;
            var victim_count: usize = 0;
            for ([_]bool{true,false}) |prefer_cold| {
                for (0..capacity) |offset| {
                    const slot = (expected_meta[counters] + offset) % capacity;
                    const owner = expected_meta[q.experts + slot];
                    if (owner != absent and needed[owner]) continue;
                    const cold = owner == absent or time -% expected_meta[timestamps+slot] >= capacity*2;
                    if (cold != prefer_cold) continue;
                    victims[victim_count] = @intCast(slot);
                    victim_count += 1;
                }
            }
            var expected_slots: [count]u32 = undefined;
            var expected_misses: [count+1]u32 = @splat(absent);
            expected_misses[0] = 0;
            for (selected,0..) |id,i| {
                if (expected_meta[id] == absent) {
                    const slot = victims[expected_misses[0]];
                    const owner = expected_meta[q.experts+slot];
                    if (owner != absent) expected_meta[owner] = absent;
                    expected_meta[id] = slot;
                    expected_meta[q.experts+slot] = id;
                    expected_meta[counters] = (slot+1)%capacity;
                    expected_misses[0] += 1;
                    expected_misses[expected_misses[0]] = @intCast(i);
                }
                const slot = expected_meta[id];
                expected_slots[i] = slot;
                expected_meta[timestamps+slot] = time;
            }
            expected_meta[counters+1] += count;
            expected_meta[counters+2] += expected_misses[0];
            var actual_slots: [count]u32 = undefined;
            var actual_misses: [count+1]u32 = undefined;
            var work = gpu.Work.init(&Memory.work);
            _ = try gpu.interp.runKernel(&kernel, caps, .{1,1,1}, &.{
                std.mem.asBytes(&selected), std.mem.asBytes(&actual_meta), std.mem.asBytes(&actual_slots), std.mem.asBytes(&actual_misses),
            }, &.{capacity}, &work, &trap);
            try std.testing.expectEqualSlices(u32, &expected_meta, &actual_meta);
            try std.testing.expectEqualSlices(u32, &expected_slots, &actual_slots);
            try std.testing.expectEqualSlices(u32, expected_misses[0..expected_misses[0]+1], actual_misses[0..expected_misses[0]+1]);
        }
    }
}

test "eight and sixteen cache rows match FIFO eviction and packed misses" {
    try checkCacheRouteBlockFifo(8);
    try checkCacheRouteBlockFifo(16);
}

fn checkCacheRouteBlockFifo(comptime rows: u32) !void {
    const count = rows * q.active_experts;
    const capacity = count;
    const absent = std.math.maxInt(u32);
    const counters = 2 * q.experts;
    const Memory = struct {
        var instructions: [4096]kir.Inst = undefined;
        var types: [4096]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
    };
    var caps = gpu.interp_caps;
    caps.subgroup = 32;
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    const kernel = if (rows == 8) try cacheRouteEight(storage, caps) else try cacheRouteSixteen(storage, caps);
    var serial: [counters + 4]u32 = @splat(absent);
    @memset(serial[counters..], 0);
    serial[counters] = capacity - 2;
    var device = serial;
    var trap: gpu.interp.Trap = .{};
    for (0..12) |round| {
        var selected: [count]u32 = undefined;
        var protected: [q.experts]bool = @splat(false);
        for (&selected, 0..) |*id, i| {
            const row = i / q.active_experts;
            const expert = i % q.active_experts;
            const offset = if (expert % 3 == 0) 0 else row * 7;
            const batch = round / 2;
            id.* = @intCast(if (batch % 2 == 0)
                (batch * 13 + i) % q.experts
            else
                (batch * 13 + expert * 19 + offset) % q.experts);
            protected[id.*] = true;
        }
        var expected: [count]u32 = undefined;
        var expected_misses: [count + 1]u32 = @splat(absent);
        expected_misses[0] = 0;
        for (selected, 0..) |id, i| {
            if (serial[id] == absent) {
                while (true) {
                    const victim_slot = serial[counters];
                    const victim_id = serial[q.experts + victim_slot];
                    serial[counters] = (victim_slot + 1) % capacity;
                    if (victim_id != absent and protected[victim_id]) continue;
                    if (victim_id != absent) serial[victim_id] = absent;
                    serial[id] = victim_slot;
                    serial[q.experts + victim_slot] = id;
                    break;
                }
                expected_misses[0] += 1;
                expected_misses[expected_misses[0]] = @intCast(i);
            }
            expected[i] = serial[id];
        }
        serial[counters + 1] += count;
        serial[counters + 2] += expected_misses[0];
        var actual: [count]u32 = undefined;
        var actual_misses: [count + 1]u32 = @splat(absent);
        var work = gpu.Work.init(&Memory.work);
        _ = try gpu.interp.runKernel(&kernel, caps, .{1, 1, 1}, &.{
            std.mem.asBytes(&selected), std.mem.asBytes(&device),
            std.mem.asBytes(&actual), std.mem.asBytes(&actual_misses),
        }, &.{capacity}, &work, &trap);
        try std.testing.expectEqualSlices(u32, &serial, &device);
        try std.testing.expectEqualSlices(u32, &expected, &actual);
        try std.testing.expectEqualSlices(u32, &expected_misses, &actual_misses);
    }
}

/// Schedule stripes from a compact miss list, keeping the launch independent
/// of the number of active experts. Each stripe has one writer.
pub fn gatherCachePacked(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_gather_cache_packed", gather_threads);
    var b = Builder.init(&kernel, caps);
    const source = kernel.binding();
    const destination = kernel.binding();
    const selected = kernel.binding();
    const slots = kernel.binding();
    const misses = kernel.binding();
    kernel.param_words = 1;
    const stride = b.param(0);
    const count = b.ld(misses, .u32, U(0), 0, 5);
    const stripes = b.mul(R(count), U(cache_gather_groups));
    const group = b.mov(.u32, R(b.gid(0)));
    b.loop();
    b.brk(b.icmp(.u32, .ge, R(group), R(stripes)));
    const index = b.ld(misses, .u32, R(b.shl(R(b.shr(R(group), std.math.log2_int(u32, cache_gather_groups))), 2)), 4, 5);
    const index_offset = b.shl(R(index), 2);
    const id = b.ld(selected, .u32, R(index_offset), 0, 5);
    const slot = b.ld(slots, .u32, R(index_offset), 0, 5);
    const source_base = b.mul(R(id), R(stride));
    const destination_base = b.mul(R(slot), R(stride));
    const stripe = b.band(R(group), U(cache_gather_groups - 1));
    const thread = b.add(R(b.mul(R(stripe), U(gather_threads))), R(b.tid(0)));
    const offset = b.mov(.u32, R(b.shl(R(thread), 4)));
    b.loop();
    b.brk(b.icmp(.u32, .ge, R(offset), R(stride)));
    const from = b.add(R(source_base), R(offset));
    const to = b.add(R(destination_base), R(offset));
    b.st(destination, R(to), 0, 7, b.ldv(source, .u32, R(from), 0, 4));
    b.set(offset, .iadd, .u32, R(offset), U(cache_gather_groups * gather_threads * 16), NO);
    b.endloop();
    b.set(group, .iadd, .u32, R(group), U(packed_cache_groups), NO);
    b.endloop();
    try kernel.finish();
    return kernel;
}

test "packed cache gather copies all stripes exactly once" {
    const stride = (cache_gather_groups * gather_threads + 2) * 16;
    const count = packed_cache_groups / cache_gather_groups + 2;
    const Memory = struct {
        var instructions: [1024]kir.Inst = undefined;
        var types: [1024]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
        var source: [count * stride]u8 align(16) = undefined;
        var destination: [(count + 1) * stride]u8 align(16) = undefined;
    };
    var experts: [count]u32 = undefined;
    var slots: [count]u32 = undefined;
    var misses: [count + 1]u32 = undefined;
    for (&experts, &slots, misses[1..], 0..) |*expert, *slot, *miss, i| {
        expert.* = @intCast(i);
        slot.* = @intCast(count - i);
        miss.* = @intCast(count - i - 1);
    }
    for (&Memory.source, 0..) |*byte, i| byte.* = @truncate(i + i / stride);
    @memset(&Memory.destination, 0);
    const caps = gpu.interp_caps;
    const kernel = try gatherCachePacked(.{ .insts = &Memory.instructions, .tys = &Memory.types }, caps);
    for ([_]u32{ 0, count }) |miss_count| {
        misses[0] = miss_count;
        var workspace = gpu.Work.init(&Memory.work);
        var trap: gpu.interp.Trap = .{};
        _ = try gpu.interp.runKernel(&kernel, caps, .{packed_cache_groups, 1, 1}, &.{
            &Memory.source, &Memory.destination, std.mem.asBytes(&experts), std.mem.asBytes(&slots), std.mem.asBytes(&misses),
        }, &.{stride}, &workspace, &trap);
        try std.testing.expect(std.mem.allEqual(u8, Memory.destination[0..stride], 0));
        for (0..count) |i| {
            const target = Memory.destination[(count - i) * stride ..][0..stride];
            if (miss_count == 0) {
                try std.testing.expect(std.mem.allEqual(u8, target, 0));
            } else {
                try std.testing.expectEqualSlices(u8, Memory.source[i * stride ..][0..stride], target);
            }
        }
    }
}

test "prompt staging copies marked experts from their correct cache tiers" {
    const stride = 32;
    const host_id = 5;
    const resident_id = 17;
    const resident_slot = 3;
    const counters = 2 * q.experts;
    const Memory = struct {
        var instructions: [4096]kir.Inst = undefined;
        var types: [4096]kir.Ty = undefined;
        var work: [8 << 20]u8 align(64) = undefined;
    };
    const storage: kir.Storage = .{ .insts = &Memory.instructions, .tys = &Memory.types };
    const caps = gpu.interp_caps;
    var host: [q.experts * stride]u8 = @splat(11);
    var cache: [(resident_slot + 1) * stride]u8 = @splat(23);
    var stage: [q.experts * stride]u8 = @splat(0);
    var marks: [q.experts]u32 = @splat(0);
    var metadata: [counters + 4]u32 = @splat(0xffffffff);
    marks[host_id] = 1;
    marks[resident_id] = 1;
    metadata[resident_id] = resident_slot;
    metadata[counters + 3] = 0;
    const kernel = try stageExpertWeights(storage, caps);
    var workspace = gpu.Work.init(&Memory.work);
    var trap: gpu.interp.Trap = .{};
    _ = try gpu.interp.runKernel(&kernel, caps, .{staged_expert_stripes, q.experts, 1},
        &.{ &cache, &host, &stage, std.mem.asBytes(&marks), std.mem.asBytes(&metadata) }, &.{stride}, &workspace, &trap);
    try std.testing.expectEqualSlices(u8, host[host_id * stride ..][0..stride], stage[host_id * stride ..][0..stride]);
    try std.testing.expectEqualSlices(u8, cache[resident_slot * stride ..][0..stride], stage[resident_id * stride ..][0..stride]);
    try std.testing.expect(std.mem.allEqual(u8, stage[0..stride], 0));
    try std.testing.expectEqual(@as(u32, 1), metadata[counters + 3]);
}

/// MTP uses one RMS over the full HC-wide target residual and a separate
/// embedding RMS, then repeats the normalized embedding in each stream.
pub fn draftInput(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return draftInputImpl(storage, caps, false);
}

/// Each workgroup normalizes one known prompt token and its preceding
/// target residual. The first token uses the residual from the prior chunk.
pub fn draftInputPanels(storage: kir.Storage, caps: gpu.Caps) !kir.Kernel {
    return draftInputImpl(storage, caps, true);
}

fn draftInputImpl(storage: kir.Storage, caps: gpu.Caps, comptime panels: bool) !kir.Kernel {
    var kernel = k.begin(storage, "qwen4_draft_input", threads);
    var b = Builder.init(&kernel, caps);
    const H = kernel.binding();
    const E = kernel.binding();
    const HN = kernel.binding();
    const EN = kernel.binding();
    const Y = kernel.binding();
    const previous = if (panels) kernel.binding() else H;
    kernel.param_words = if (panels) 2 else 1;
    b.needExchange(threads);
    const t = b.tid(0);
    const base = b.shl(R(t), 2);
    const row = if (panels) b.gid(1) else V.none;
    const first = if (panels) b.icmp(.u32, .eq, R(row), U(0)) else V.none;
    const hidden = if (panels) b.add(R(base), R(b.mul(R(b.sub(R(b.umax(R(row), U(1))), U(1))), U(q.wide * 4)))) else base;
    const embedding = if (panels) b.add(R(base), R(b.mul(R(row), R(b.param(1))))) else base;
    const destination = if (panels) b.add(R(base), R(b.mul(R(row), U(q.wide * 8)))) else base;
    var hsum = b.mov(.f32, F(0));
    var esum = b.mov(.f32, F(0));
    for (0..q.wide / threads) |i| {
        const h = draftHidden(&b, H, previous, hidden, base, first, @intCast(i * threads * 4), panels);
        hsum = b.fadd(R(hsum), R(b.fmul(R(h), R(h))));
        if (i < q.hidden / threads) {
            const e = b.ld(E, .f32, R(embedding), @intCast(i * threads * 4), 5);
            esum = b.fadd(R(esum), R(b.fmul(R(e), R(e))));
        }
    }
    const epsilon = b.as(.f32, b.param(0));
    const hrms = b.op1(.frsq, .f32, R(b.fadd(R(b.fmul(R(b.xorReduce(.fadd, .f32, hsum, threads, t)), F(1.0 / @as(f32, q.wide)))), R(epsilon))));
    const erms = b.op1(.frsq, .f32, R(b.fadd(R(b.fmul(R(b.xorReduce(.fadd, .f32, esum, threads, t)), F(1.0 / @as(f32, q.hidden)))), R(epsilon))));
    for (0..q.hidden / threads) |i| {
        const off: u32 = @intCast(i * threads * 4);
        const e = b.ld(E, .f32, R(embedding), off, 5);
        const eg = b.ld(EN, .f32, R(base), off, 5);
        const normalized_e = b.fmul(R(b.fmul(R(e), R(erms))), R(eg));
        for (0..q.streams) |stream| {
            const h_off: u32 = @intCast(stream * q.hidden * 4 + off);
            const y_off: u32 = @intCast(stream * q.hidden * 8 + off);
            const h = draftHidden(&b, H, previous, hidden, base, first, h_off, panels);
            const hg = b.ld(HN, .f32, R(base), h_off, 5);
            b.st(Y, R(destination), y_off, 5, normalized_e);
            b.st(Y, R(destination), y_off + q.hidden * 4, 5, b.fmul(R(b.fmul(R(h), R(hrms))), R(hg)));
        }
    }
    try kernel.finish();
    return kernel;
}

fn draftHidden(b: *Builder, bulk: u8, previous: u8, hidden: V, base: V, first: V, offset: u32, comptime panels: bool) V {
    const value = b.ld(bulk, .f32, R(hidden), offset, 5);
    return if (panels) b.sel(.f32, first, R(b.ld(previous, .f32, R(base), offset, 5)), R(value)) else value;
}

test "draft input panels use the preceding residual and strided embedding" {
    const rows = 3;
    const stride = q.hidden + 8;
    const Memory = struct {
        var instructions: [16384]kir.Inst = undefined;
        var types: [16384]kir.Ty = undefined;
        var scratch: [8 << 20]u8 align(64) = undefined;
        var embeddings: [rows * stride]f32 align(16) = undefined;
        var residuals: [rows][q.wide]f32 align(16) = undefined;
        var expected: [q.wide * 2]u32 align(16) = undefined;
        var actual: [rows][q.wide * 2]u32 align(16) = undefined;
    };
    for (&Memory.embeddings, 0..) |*value, i| value.* = @as(f32, @floatFromInt(i % 151)) / 73;
    for (&Memory.residuals, 0..) |*row, j| {
        for (row, 0..) |*value, i| value.* = @as(f32, @floatFromInt((i + 5*j) % 113)) / 53;
    }
    var hidden_norm: [q.wide]f32 align(16) = undefined;
    var embedding_norm: [q.hidden]f32 align(16) = undefined;
    @memset(&hidden_norm, 0.75);
    @memset(&embedding_norm, 1.25);
    const caps = gpu.interp_caps;
    const storage: kir.Storage = .{.insts=&Memory.instructions,.tys=&Memory.types};
    const epsilon: u32 = @bitCast(@as(f32,1e-5));
    var trap: gpu.interp.Trap = .{};
    var work = gpu.Work.init(&Memory.scratch);
    const panel = try draftInputPanels(storage,caps);
    _ = try gpu.interp.runKernel(&panel,caps,.{1,rows,1},&.{
        std.mem.asBytes(&Memory.residuals),std.mem.asBytes(&Memory.embeddings),
        std.mem.asBytes(&hidden_norm),std.mem.asBytes(&embedding_norm),
        std.mem.asBytes(&Memory.actual),std.mem.asBytes(&Memory.residuals[rows-1]),
    },&.{epsilon,stride*4},&work,&trap);
    const single = try draftInput(storage,caps);
    for (0..rows) |row| {
        work = gpu.Work.init(&Memory.scratch);
        const preceding = if (row == 0) rows-1 else row-1;
        _ = try gpu.interp.runKernel(&single,caps,.{1,1,1},&.{
            std.mem.asBytes(&Memory.residuals[preceding]),std.mem.sliceAsBytes(Memory.embeddings[row*stride..][0..q.hidden]),
            std.mem.asBytes(&hidden_norm),std.mem.asBytes(&embedding_norm),std.mem.asBytes(&Memory.expected),
        },&.{epsilon},&work,&trap);
        try std.testing.expectEqualSlices(u32,&Memory.expected,&Memory.actual[row]);
    }
}
