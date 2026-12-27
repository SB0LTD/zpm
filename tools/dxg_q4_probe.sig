//! Run GGUF projections, feed-forward blocks, gated attention and Gated DeltaNet
//! on ZPM's SM120 queue.
//! sig build-exe -target x86_64-linux -OReleaseFast --dep dxg --dep gpu --dep nvidia
//!   --dep gguf --dep lfm3_kir --dep quantized_linear --dep qwen35_kir
//!   --dep qwen35_attn --dep qwen35_gdn --dep sig_math -Mroot=tools/dxg_q4_probe.sig
//!   --dep nvidia -Mdxg=src/dxg/dxg.sig
//!   --dep nvidia --dep adreno --dep amdgpu -Mgpu=src/gpu/gpu.sig
//!   --dep sig_math --dep sig_mem -Mgguf=src/core/gguf.sig
//!   --dep gpu -Mlfm3_kir=src/core/lfm3_kir.sig
//!   -Mquantized_linear=src/core/quantized_linear.sig -Mnvidia=src/nvidia/nvidia.sig
//!   -Madreno=src/adreno/adreno.sig -Mamdgpu=src/amdgpu/amdgpu.sig
//!   -Msig_math=src/core/sig_math.sig -Msig_mem=src/core/sig_mem.sig
//!   --dep gpu --dep lfm3_kir -Mqwen35_kir=src/core/qwen35_kir.sig
//!   --dep sig_math -Mqwen35_attn=src/core/qwen35_attn.sig
//!   --dep sig_math -Mqwen35_gdn=src/core/qwen35_gdn.sig
//! ./dxg_q4_probe <model.gguf> [tensor name | --mma tensor name | --ffn layer | --attention layer | --gdn layer]

const std = @import("std");
const linux = std.os.linux;
const dxg = @import("dxg");
const gpu = @import("gpu");
const nvidia = @import("nvidia");
const gguf = @import("gguf");
const kernels = @import("lfm3_kir");
const quant = @import("quantized_linear");
const qwen = @import("qwen35_kir");
const attention_ref = @import("qwen35_attn");
const gdn_ref = @import("qwen35_gdn");
const math = @import("sig_math");
const mma = @import("qwen35_sm120_mma");

const tensor_capacity = 2048;
const max_columns = 32768;
const max_blocks = max_columns / quant.QK_K;
var index: gguf.Index(tensor_capacity) = undefined;
var adapter: gpu.nvidia_device.Adapter = .{};
var insts: [16384]gpu.kir.Inst = undefined;
var types: [16384]gpu.kir.Ty = undefined;
var compile_mem: [24 << 20]u8 align(16) = undefined;
var code: [512 << 10]u8 align(16) = undefined;
var input: [max_columns]f32 = undefined;
var blocks: [max_blocks]quant.Q8KBlock = undefined;
var cpu_result: [max_columns]f32 = undefined;
const store = gpu.kir.Storage{ .insts = &insts, .tys = &types };
const timeout_us = 2_000_000;

fn out(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = linux.write(1, message.ptr, message.len);
}

fn map(fd: i32, len: usize, writable: bool) ![]align(4096) u8 {
    const ptr: isize = @bitCast(linux.mmap(null, len, .{ .READ = true, .WRITE = writable }, .{ .TYPE = if (writable) .SHARED else .PRIVATE, .ANONYMOUS = writable }, fd, 0));
    if (ptr < 0) return error.MapFailed;
    const base: [*]align(4096) u8 = @ptrFromInt(@as(usize, @intCast(ptr)));
    return base[0..len];
}

const Memory = struct {
    bytes: []const u8,

    fn readAt(ctx: *const anyopaque, off: u64, dest: []u8) bool {
        const self: *const Memory = @ptrCast(@alignCast(ctx));
        if (off > self.bytes.len or dest.len > self.bytes.len - off) return false;
        @memcpy(dest, self.bytes[@intCast(off)..][0..dest.len]);
        return true;
    }
};

fn load(dev: gpu.Device, kernel: gpu.kir.Kernel) !gpu.Program {
    var work = gpu.Work.init(&compile_mem);
    const bin = try gpu.compileFor(&.{.sm_120}, &kernel, dev.caps, &work, &code);
    return dev.load(&bin);
}

fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

const Timing = struct { wall_ns: u64, gpu_ns: u64 };

fn medianNs(dev: gpu.Device, dispatches: []const gpu.Dispatch) !Timing {
    try dev.runWait(dispatches, 2_000_000);
    var wall: [31]u64 = undefined;
    var elapsed_gpu: [wall.len]u64 = undefined;
    for (&wall, &elapsed_gpu) |*elapsed, *gpu_elapsed| {
        const start = nowNs();
        try dev.runWait(dispatches, 2_000_000);
        elapsed.* = nowNs() - start;
        gpu_elapsed.* = dev.lastRunNs();
    }
    std.mem.sort(u64, &wall, {}, comptime std.sort.asc(u64));
    std.mem.sort(u64, &elapsed_gpu, {}, comptime std.sort.asc(u64));
    return .{ .wall_ns = wall[wall.len / 2], .gpu_ns = elapsed_gpu[wall.len / 2] };
}

fn prepareInput(dev: gpu.Device, buf: gpu.Buffer, cols: u32, seed: u32) !void {
    for (input[0..cols], 0..) |*x, i| x.* = @as(f32, @floatFromInt(@as(i32, @intCast((i * 13 + seed) % 97)) - 48)) / 48;
    try quant.quantizeQ8K(input[0..cols], blocks[0 .. cols / quant.QK_K]);
    @memcpy(buf.cpu[0 .. cols * 4], std.mem.sliceAsBytes(input[0..cols]));
    dev.toDevice(buf, 0, cols * 4);
}

const Tensor = struct {
    format: kernels.Format,
    weights: []const u8,
    cols: u32,
    rows: u32,
    row_bytes: u32,

    fn find(mapping: []const u8, name: []const u8) !Tensor {
        const tensor = index.find(name) orelse return error.TensorMissing;
        const block_bytes: u32 = switch (tensor.ggml_type) {
            12 => quant.Q4_K_BLOCK_BYTES,
            14 => quant.Q6_K_BLOCK_BYTES,
            else => return error.UnsupportedTensor,
        };
        if (tensor.dimension_count != 2 or tensor.dimensions[0] == 0 or tensor.dimensions[0] > max_columns or
            tensor.dimensions[0] % quant.QK_K != 0 or tensor.dimensions[1] == 0 or tensor.dimensions[1] > max_columns or
            tensor.byte_size > 64 << 20) return error.UnsupportedTensor;
        if (tensor.file_offset > mapping.len or tensor.byte_size > mapping.len - tensor.file_offset) return error.TruncatedTensor;
        const cols: u32 = @intCast(tensor.dimensions[0]);
        const row_bytes = cols / @as(u32, quant.QK_K) * block_bytes;
        if (tensor.byte_size != row_bytes * tensor.dimensions[1]) return error.InvalidTensorSize;
        return .{
            .format = if (tensor.ggml_type == 12) .q4_k else .q6_k,
            .weights = mapping[@intCast(tensor.file_offset)..][0..@intCast(tensor.byte_size)],
            .cols = cols,
            .rows = @intCast(tensor.dimensions[1]),
            .row_bytes = row_bytes,
        };
    }

    fn dot(tensor: Tensor, row: usize) !f32 {
        const w = tensor.weights[row * tensor.row_bytes ..][0..tensor.row_bytes];
        const x = blocks[0 .. tensor.cols / quant.QK_K];
        return switch (tensor.format) {
            .q4_k => quant.dotQ4KQ8K(w, x),
            .q6_k => quant.dotQ6KQ8K(w, x),
            .q8_0 => unreachable,
        };
    }
};

fn compare(dev: gpu.Device, result: gpu.Buffer, want_values: []const f32, seed: u32, tolerance: f64) !void {
    const rows = want_values.len;
    dev.fromDevice(result, 0, rows * 4);
    const got = std.mem.bytesAsSlice(f32, result.cpu[0 .. rows * 4]);
    var err_sq: f64 = 0;
    var ref_sq: f64 = 0;
    var max_abs: f32 = 0;
    for (got, want_values) |actual, want| {
        if (!std.math.isFinite(actual)) return error.NonFiniteOutput;
        const delta: f64 = @as(f64, actual) - want;
        err_sq += delta * delta;
        ref_sq += @as(f64, want) * want;
        max_abs = @max(max_abs, @abs(actual - want));
    }
    const rel = @sqrt(err_sq / @max(ref_sq, 1e-30));
    out("CPU parity, seed {d}: {d} rows, max absolute error {e}, relative L2 {e}\n", .{ seed, rows, max_abs, rel });
    if (rel > tolerance) return error.ProjectionMismatch;
}

const Mode = union(enum) { projection: []const u8, mma: []const u8, ffn: u32, attention: u32, gdn: u32 };

fn run(path: [*:0]const u8, mode: Mode) !void {
    const fd: isize = @bitCast(linux.open(path, .{ .ACCMODE = .RDONLY }, 0));
    if (fd < 0) return error.OpenFailed;
    defer _ = linux.close(@intCast(fd));
    const end: isize = @bitCast(linux.lseek(@intCast(fd), 0, linux.SEEK.END));
    if (end <= 0) return error.EmptyModel;
    const mapping = try map(@intCast(fd), @intCast(end), false);
    defer _ = linux.munmap(mapping.ptr, mapping.len);
    const memory = Memory{ .bytes = mapping };
    try gguf.parse(tensor_capacity, .{ .context = &memory, .size = mapping.len, .read_at = Memory.readAt }, &index);
    const ring = try map(-1, dxg.gpu.RING_BYTES, true);
    defer _ = linux.munmap(ring.ptr, ring.len);
    const arena = try map(-1, 128 << 20, true);
    defer _ = linux.munmap(arena.ptr, arena.len);
    var g: dxg.Gpu = .{};
    try g.open(.{ .name = "zpm-dxg-q4" });
    defer g.close();
    const sm = nvidia.chips.smOfPci(g.ids.device);
    if (sm != .sm_120) return error.RequiresSm120;
    var ch: dxg.Channel = .{};
    try ch.open(&g, ring, .{ .name = "zpm-dxg-q4" });
    defer ch.close();
    var sys: dxg.DxgDevice = undefined;
    sys.init(&g, &ch, arena);
    var vram: dxg.VramDevice = undefined;
    vram.init(&g, &ch);
    const dev = gpu.nvidia_device.over(&adapter, sys.device(), sys.device(), gpu.nvidia_device.rtx5070(8 << 30));
    defer adapter.release();
    adapter.gpu_only = vram.device();

    const copy = try load(dev, try kernels.copy(store, dev.caps));
    defer dev.unload(&copy);
    const quantize = try load(dev, try kernels.quant(store, dev.caps, .plain));
    defer dev.unload(&quantize);
    switch (mode) {
        .projection => |name| try projection(dev, &copy, &quantize, try Tensor.find(mapping, name), name),
        .mma => |name| try mmaProjection(dev, &copy, try Tensor.find(mapping, name), name),
        .ffn => |layer| try ffn(dev, &copy, &quantize, mapping, layer),
        .attention => |layer| try attention(dev, &copy, &quantize, mapping, layer),
        .gdn => |layer| try recurrence(dev, &copy, &quantize, mapping, layer),
    }
}

fn uploadWeights(dev: gpu.Device, copy: *const gpu.Program, weights: []const u8) !gpu.Buffer {
    const aligned = std.mem.alignForward(usize, weights.len, 16);
    const w = try dev.alloc(aligned, .device);
    errdefer dev.free(w);
    if (w.cpu.len != 0) return error.ExpectedDedicatedVram;
    const upload = try dev.alloc(aligned, .host);
    defer dev.free(upload);
    @memcpy(upload.cpu[0..weights.len], weights);
    @memset(upload.cpu[weights.len..aligned], 0);
    dev.toDevice(upload, 0, aligned);
    const words: u32 = @intCast(aligned / 16);
    try dev.runWait(&.{.{ .prog = copy, .groups = kernels.copyGroups(words), .buffers = &.{ upload, w }, .params = &.{ words, 0, 0 } }}, timeout_us);
    return w;
}

const Q8 = struct {
    values: gpu.Buffer,
    scales: gpu.Buffer,
    sums: gpu.Buffer,

    fn init(dev: gpu.Device, cols: u32) !Q8 {
        const count = cols / @as(u32, quant.QK_K);
        const values = try dev.alloc(cols, .device);
        errdefer dev.free(values);
        const scales = try dev.alloc(count * 4, .device);
        errdefer dev.free(scales);
        return .{ .values = values, .scales = scales, .sums = try dev.alloc(count * 32, .device) };
    }

    fn deinit(q: Q8, dev: gpu.Device) void {
        for ([_]gpu.Buffer{ q.values, q.scales, q.sums }) |buf| dev.free(buf);
    }
};

const QuantDispatch = struct {
    buffers: [6]gpu.Buffer,
    params: [6]u32,

    fn init(x: gpu.Buffer, up: gpu.Buffer, q: Q8, cols: u32) QuantDispatch {
        return .{ .buffers = .{ x, up, x, q.values, q.scales, q.sums }, .params = kernels.quantParams(cols, 0, 0, 0, 0) };
    }

    fn dispatch(args: *const QuantDispatch, dev: gpu.Device, prog: *const gpu.Program, mode: kernels.QuantMode) gpu.Dispatch {
        return .{ .prog = prog, .groups = kernels.quantGroups(dev.caps, mode, args.params[0], 1), .buffers = &args.buffers, .params = &args.params };
    }
};

const MatrixDispatch = struct {
    buffers: [5]gpu.Buffer,
    params: [kernels.MatrixParams.WORDS]u32,
    rows: u32,

    fn init(t: Tensor, w: gpu.Buffer, q: Q8, result: gpu.Buffer) MatrixDispatch {
        const params = kernels.MatrixParams{ .row_bytes = t.row_bytes, .blocks = t.cols / @as(u32, quant.QK_K), .rows = t.rows, .out_stride = t.rows * 4 };
        return .{ .buffers = .{ w, q.values, q.scales, q.sums, result }, .params = params.words(t.format), .rows = t.rows };
    }

    fn dispatch(args: *const MatrixDispatch, dev: gpu.Device, prog: *const gpu.Program) gpu.Dispatch {
        return .{ .prog = prog, .groups = kernels.matrixGroups(dev.caps, args.rows), .buffers = &args.buffers, .params = &args.params };
    }
};

fn projection(dev: gpu.Device, copy: *const gpu.Program, quantize: *const gpu.Program, tensor: Tensor, name: []const u8) !void {
    const matrix = try load(dev, try kernels.matrix(store, dev.caps, tensor.format, 1));
    defer dev.unload(&matrix);
    const w = try uploadWeights(dev, copy, tensor.weights);
    defer dev.free(w);
    const x_device = try dev.alloc(tensor.cols * 4, .host);
    defer dev.free(x_device);
    const q = try Q8.init(dev, tensor.cols);
    defer q.deinit(dev);
    const result = try dev.alloc(tensor.rows * 4, .host);
    defer dev.free(result);
    const quant_args = QuantDispatch.init(x_device, x_device, q, tensor.cols);
    const matrix_args = MatrixDispatch.init(tensor, w, q, result);
    const dispatch = matrix_args.dispatch(dev, &matrix);
    const pipeline = [_]gpu.Dispatch{ quant_args.dispatch(dev, quantize, .plain), dispatch };
    out("{s}: {d}x{d} {s} ({d} bytes in VRAM), DXG SM120\n", .{ name, tensor.rows, tensor.cols, @tagName(tensor.format), tensor.weights.len });
    for ([_]u32{ 19, 47 }, 0..) |seed, trial| {
        try prepareInput(dev, x_device, tensor.cols, seed);
        if (trial == 0) {
            const full_time = try medianNs(dev, &pipeline);
            const projection_time = try medianNs(dev, &.{dispatch});
            out("Median of 31 runs (wall/GPU): quantize + projection {d}/{d} us, projection {d}/{d} us\n", .{ full_time.wall_ns / 1000, full_time.gpu_ns / 1000, projection_time.wall_ns / 1000, projection_time.gpu_ns / 1000 });
        } else try dev.runWait(&pipeline, timeout_us);
        for (cpu_result[0..tensor.rows], 0..) |*x, row| x.* = try tensor.dot(row);
        try compare(dev, result, cpu_result[0..tensor.rows], seed, 0.00002);
    }
}

fn ffn(dev: gpu.Device, copy: *const gpu.Program, quantize: *const gpu.Program, mapping: []const u8, layer: u32) !void {
    var name: [64]u8 = undefined;
    const gate = try Tensor.find(mapping, try std.fmt.bufPrint(&name, "blk.{d}.ffn_gate.weight", .{layer}));
    const up = try Tensor.find(mapping, try std.fmt.bufPrint(&name, "blk.{d}.ffn_up.weight", .{layer}));
    const down = try Tensor.find(mapping, try std.fmt.bufPrint(&name, "blk.{d}.ffn_down.weight", .{layer}));
    if (gate.cols != up.cols or gate.rows != up.rows or gate.rows != down.cols or gate.cols != down.rows) return error.InvalidFeedForwardShape;
    const tensors = [_]Tensor{ gate, up, down };
    const q4 = try load(dev, try kernels.matrix(store, dev.caps, .q4_k, 1));
    defer dev.unload(&q4);
    const q6 = try load(dev, try kernels.matrix(store, dev.caps, .q6_k, 1));
    defer dev.unload(&q6);
    const swiglu = try load(dev, try kernels.quant(store, dev.caps, .swiglu));
    defer dev.unload(&swiglu);

    var weights: [tensors.len]gpu.Buffer = undefined;
    var loaded: usize = 0;
    defer for (weights[0..loaded]) |w| dev.free(w);
    for (tensors, &weights) |t, *w| {
        w.* = try uploadWeights(dev, copy, t.weights);
        loaded += 1;
    }

    const x = try dev.alloc(gate.cols * 4, .host);
    defer dev.free(x);
    const g = try dev.alloc(gate.rows * 4, .device);
    defer dev.free(g);
    const u = try dev.alloc(up.rows * 4, .device);
    defer dev.free(u);
    const result = try dev.alloc(down.rows * 4, .host);
    defer dev.free(result);
    const q = try Q8.init(dev, @max(gate.cols, down.cols));
    defer q.deinit(dev);
    const x_args = QuantDispatch.init(x, x, q, gate.cols);
    const glu_args = QuantDispatch.init(g, u, q, down.cols);
    const args = [_]MatrixDispatch{
        .init(gate, weights[0], q, g),
        .init(up, weights[1], q, u),
        .init(down, weights[2], q, result),
    };
    const pipeline = [_]gpu.Dispatch{
        x_args.dispatch(dev, quantize, .plain),
        args[0].dispatch(dev, if (gate.format == .q4_k) &q4 else &q6),
        args[1].dispatch(dev, if (up.format == .q4_k) &q4 else &q6),
        glu_args.dispatch(dev, &swiglu, .swiglu),
        args[2].dispatch(dev, if (down.format == .q4_k) &q4 else &q6),
    };
    out("Layer {d} FFN {d}->{d}->{d}, {s}/{s}/{s}, {d} bytes in VRAM\n", .{ layer, gate.cols, gate.rows, down.rows, @tagName(gate.format), @tagName(up.format), @tagName(down.format), gate.weights.len + up.weights.len + down.weights.len });
    for ([_]u32{ 19, 47 }, 0..) |seed, trial| {
        try prepareInput(dev, x, gate.cols, seed);
        if (trial == 0) {
            const timing = try medianNs(dev, &pipeline);
            out("FFN median of 31 runs (wall/GPU): {d}/{d} us\n", .{ timing.wall_ns / 1000, timing.gpu_ns / 1000 });
        } else try dev.runWait(&pipeline, timeout_us);
        for (input[0..gate.rows], 0..) |*activation, row| {
            const a = try gate.dot(row);
            activation.* = (a / (1 + @exp(-a))) * try up.dot(row);
        }
        try quant.quantizeQ8K(input[0..down.cols], blocks[0 .. down.cols / quant.QK_K]);
        for (cpu_result[0..down.rows], 0..) |*y, row| y.* = try down.dot(row);
        try compare(dev, result, cpu_result[0..down.rows], seed, 0.00005);
    }
    if (dev.profile(true)) {
        try dev.runWait(&pipeline, timeout_us);
        var ends: [pipeline.len]u64 = undefined;
        if (dev.dispatchNs(&ends) == ends.len)
            out("Profiled completion times from batch start (us): quant {d}, gate {d}, up {d}, SwiGLU {d}, down {d}\n", .{ ends[0] / 1000, ends[1] / 1000, ends[2] / 1000, ends[3] / 1000, ends[4] / 1000 });
        _ = dev.profile(false);
    }
}

const native_context = 128;
const native_dims = attention_ref.AttnDims{
    .head_count = qwen.heads,
    .kv_head_count = qwen.kv_heads,
    .head_dim = qwen.head_dim,
    .rope_dim = qwen.rotary_dim,
};
var reference_q: [qwen.heads * qwen.head_dim]f32 = undefined;
var reference_gate: [qwen.heads * qwen.head_dim]f32 = undefined;
var reference_k: [qwen.kv_heads * qwen.head_dim]f32 = undefined;
var reference_v: [qwen.kv_heads * qwen.head_dim]f32 = undefined;
var reference_mixed: [qwen.heads * qwen.head_dim]f32 = undefined;
var reference_kv: [native_context * qwen.kv_heads * qwen.head_dim * 2]f32 = undefined;

fn readVector(mapping: []const u8, name: []const u8, dest: []f32) !void {
    const tensor = index.find(name) orelse return error.TensorMissing;
    if (tensor.ggml_type != 0 or tensor.dimension_count != 1 or tensor.dimensions[0] != dest.len or
        tensor.byte_size != dest.len * 4 or tensor.file_offset > mapping.len or
        tensor.byte_size > mapping.len - tensor.file_offset) return error.UnsupportedTensor;
    @memcpy(std.mem.sliceAsBytes(dest), mapping[@intCast(tensor.file_offset)..][0 .. dest.len * 4]);
}

fn readConvFilter(mapping: []const u8, name: []const u8, dest: []f32) !void {
    const tensor = index.find(name) orelse return error.TensorMissing;
    if (tensor.ggml_type != 0 or tensor.dimension_count != 2 or tensor.dimensions[0] != qwen.conv_taps or
        tensor.dimensions[1] != qwen.gdn_qkv_width or tensor.byte_size != dest.len * 4 or
        tensor.file_offset > mapping.len or tensor.byte_size > mapping.len - tensor.file_offset) return error.UnsupportedTensor;
    @memcpy(std.mem.sliceAsBytes(dest), mapping[@intCast(tensor.file_offset)..][0 .. dest.len * 4]);
}

fn writeHost(dev: gpu.Device, target: gpu.Buffer, bytes: []const u8) void {
    @memcpy(target.cpu[0..bytes.len], bytes);
    dev.toDevice(target, 0, bytes.len);
}

fn attention(dev: gpu.Device, copy: *const gpu.Program, quantize: *const gpu.Program, mapping: []const u8, layer: u32) !void {
    var name: [64]u8 = undefined;
    const tensors = [_]Tensor{
        try Tensor.find(mapping, try std.fmt.bufPrint(&name, "blk.{d}.attn_q.weight", .{layer})),
        try Tensor.find(mapping, try std.fmt.bufPrint(&name, "blk.{d}.attn_k.weight", .{layer})),
        try Tensor.find(mapping, try std.fmt.bufPrint(&name, "blk.{d}.attn_v.weight", .{layer})),
        try Tensor.find(mapping, try std.fmt.bufPrint(&name, "blk.{d}.attn_output.weight", .{layer})),
    };
    const width = tensors[0].cols;
    if (tensors[0].rows != native_dims.qDim() * 2 or tensors[1].cols != width or tensors[2].cols != width or
        tensors[1].rows != native_dims.kvDim() or tensors[2].rows != native_dims.kvDim() or
        tensors[3].cols != native_dims.qDim() or tensors[3].rows != width) return error.InvalidAttentionShape;
    var q_norm_values: [qwen.head_dim]f32 = undefined;
    var k_norm_values: [qwen.head_dim]f32 = undefined;
    try readVector(mapping, try std.fmt.bufPrint(&name, "blk.{d}.attn_q_norm.weight", .{layer}), &q_norm_values);
    try readVector(mapping, try std.fmt.bufPrint(&name, "blk.{d}.attn_k_norm.weight", .{layer}), &k_norm_values);

    const q4 = try load(dev, try kernels.matrix(store, dev.caps, .q4_k, 1));
    defer dev.unload(&q4);
    const q6 = try load(dev, try kernels.matrix(store, dev.caps, .q6_k, 1));
    defer dev.unload(&q6);
    const prepare = try load(dev, try qwen.prepareAttention(store, dev.caps));
    defer dev.unload(&prepare);
    const scores = try load(dev, try qwen.attentionScores(store, dev.caps));
    defer dev.unload(&scores);
    const softmax = try load(dev, try qwen.attentionSoftmax(store, dev.caps));
    defer dev.unload(&softmax);
    const values = try load(dev, try qwen.attentionValues(store, dev.caps));
    defer dev.unload(&values);

    var weights: [tensors.len]gpu.Buffer = undefined;
    var loaded: usize = 0;
    defer for (weights[0..loaded]) |w| dev.free(w);
    for (tensors, &weights) |tensor, *w| {
        w.* = try uploadWeights(dev, copy, tensor.weights);
        loaded += 1;
    }

    const x = try dev.alloc(width * 4, .host);
    defer dev.free(x);
    const q = try Q8.init(dev, @max(width, @as(u32, @intCast(native_dims.qDim()))));
    defer q.deinit(dev);
    const qg = try dev.alloc(tensors[0].rows * 4, .device);
    defer dev.free(qg);
    const key = try dev.alloc(tensors[1].rows * 4, .device);
    defer dev.free(key);
    const value = try dev.alloc(tensors[2].rows * 4, .device);
    defer dev.free(value);
    const prepared = try dev.alloc(native_dims.qDim() * 4, .device);
    defer dev.free(prepared);
    const score = try dev.alloc(qwen.heads * native_context * 4, .device);
    defer dev.free(score);
    const mix = try dev.alloc(native_dims.qDim() * 4, .device);
    defer dev.free(mix);
    const result = try dev.alloc(width * 4, .host);
    defer dev.free(result);
    const q_norm = try dev.alloc(@sizeOf(@TypeOf(q_norm_values)), .host);
    defer dev.free(q_norm);
    const k_norm = try dev.alloc(@sizeOf(@TypeOf(k_norm_values)), .host);
    defer dev.free(k_norm);
    writeHost(dev, q_norm, std.mem.asBytes(&q_norm_values));
    writeHost(dev, k_norm, std.mem.asBytes(&k_norm_values));
    var rope_values: [qwen.rotary_dim / 2][2]f32 = undefined;
    const rope = try dev.alloc(@sizeOf(@TypeOf(rope_values)), .host);
    defer dev.free(rope);
    @memset(&reference_kv, 0);
    const kv = try uploadWeights(dev, copy, std.mem.asBytes(&reference_kv));
    defer dev.free(kv);
    const staging = try dev.alloc(@sizeOf(@TypeOf(reference_kv)), .host);
    defer dev.free(staging);

    const x_args = QuantDispatch.init(x, x, q, width);
    const mix_args = QuantDispatch.init(mix, mix, q, @intCast(native_dims.qDim()));
    const args = [_]MatrixDispatch{
        .init(tensors[0], weights[0], q, qg),    .init(tensors[1], weights[1], q, key),
        .init(tensors[2], weights[2], q, value), .init(tensors[3], weights[3], q, result),
    };
    const programs = [_]*const gpu.Program{
        if (tensors[0].format == .q4_k) &q4 else &q6,
        if (tensors[1].format == .q4_k) &q4 else &q6,
        if (tensors[2].format == .q4_k) &q4 else &q6,
        if (tensors[3].format == .q4_k) &q4 else &q6,
    };
    const epsilon = index.summary.rms_norm_epsilon;
    const rope_base = index.summary.rope_frequency_base;
    if (epsilon <= 0 or rope_base <= 0) return error.InvalidAttentionMetadata;
    for ([_]u32{ 0, 1, 65, 66 }, 0..) |position, trial| {
        if (trial == 2) {
            // A varied prior cache exercises a longer score row and both
            // softmax workgroup passes, with identical CPU/GPU initial data.
            for (&reference_kv, 0..) |*f, i|
                f.* = @as(f32, @floatFromInt(@as(i32, @intCast((i * 43 + 11) % 97)) - 48)) / 96;
            writeHost(dev, staging, std.mem.asBytes(&reference_kv));
            const words: u32 = @sizeOf(@TypeOf(reference_kv)) / 16;
            try dev.runWait(&.{.{ .prog = copy, .groups = kernels.copyGroups(words), .buffers = &.{ staging, kv }, .params = &.{ words, 0, 0 } }}, timeout_us);
        }
        try prepareInput(dev, x, width, position + 19);
        for (&rope_values, 0..) |*pair, i| {
            const exponent = @as(f32, @floatFromInt(i)) / @as(f32, qwen.rotary_dim / 2);
            const angle = @as(f32, @floatFromInt(position)) * (1.0 / math.pow(rope_base, exponent));
            pair.* = .{ @cos(angle), @sin(angle) };
        }
        writeHost(dev, rope, std.mem.asBytes(&rope_values));
        const params = (qwen.AttentionParams{ .context = native_context, .position = position, .epsilon = epsilon }).words();
        const pipeline = [_]gpu.Dispatch{
            x_args.dispatch(dev, quantize, .plain),
            args[0].dispatch(dev, programs[0]),
            args[1].dispatch(dev, programs[1]),
            args[2].dispatch(dev, programs[2]),
            .{ .prog = &prepare, .groups = .{ qwen.heads + qwen.kv_heads, 1, 1 }, .buffers = &.{ qg, key, value, q_norm, k_norm, rope, prepared, kv }, .params = &params },
            .{ .prog = &scores, .groups = .{ position + 1, qwen.heads, 1 }, .buffers = &.{ prepared, kv, score }, .params = &params },
            .{ .prog = &softmax, .groups = .{ qwen.heads, 1, 1 }, .buffers = &.{score}, .params = &params },
            .{ .prog = &values, .groups = .{ qwen.heads, 1, 1 }, .buffers = &.{ kv, score, qg, mix }, .params = &params },
            mix_args.dispatch(dev, quantize, .plain),
            args[3].dispatch(dev, programs[3]),
        };
        if (trial == 3) {
            const timing = try medianNs(dev, &pipeline);
            out("Layer {d}, position {d}, 10 dispatches in one queue submission, median wall/GPU {d}/{d} us\n", .{ layer, position, timing.wall_ns / 1000, timing.gpu_ns / 1000 });
        } else try dev.runWait(&pipeline, timeout_us);

        for (0..native_dims.head_count) |head| for (0..native_dims.head_dim) |d| {
            reference_q[head * native_dims.head_dim + d] = try tensors[0].dot(head * native_dims.head_dim * 2 + d);
            reference_gate[head * native_dims.head_dim + d] = try tensors[0].dot(head * native_dims.head_dim * 2 + native_dims.head_dim + d);
        };
        for (&reference_k, &reference_v, 0..) |*k, *v, row| {
            k.* = try tensors[1].dot(row);
            v.* = try tensors[2].dot(row);
        }
        try attention_ref.step(native_dims, &reference_q, &reference_k, &reference_v, &reference_gate, &q_norm_values, &k_norm_values, epsilon, rope_base, &reference_kv, native_context, position, &reference_mixed);
        try quant.quantizeQ8K(&reference_mixed, blocks[0 .. native_dims.qDim() / quant.QK_K]);
        for (cpu_result[0..width], 0..) |*y, row| y.* = try tensors[3].dot(row);
        out("Native full-attention layer {d}, position {d}\n", .{ layer, position });
        try compare(dev, result, cpu_result[0..width], position + 19, 0.001);
    }
}

const native_gdn_dims = gdn_ref.GdnDims{
    .kq_heads = qwen.gdn_qk_heads,
    .v_heads = qwen.gdn_value_heads,
    .head_dim = qwen.gdn_head_dim,
};
var reference_qkv: [qwen.gdn_qkv_width]f32 = undefined;
var reference_conv: [qwen.gdn_qkv_width]f32 = undefined;
var reference_conv_state: [qwen.gdn_qkv_width * qwen.conv_taps]f32 = undefined;
var reference_filter: [qwen.gdn_qkv_width * qwen.conv_taps]f32 = undefined;
var reference_z: [qwen.gdn_value_width]f32 = undefined;
var reference_alpha: [qwen.gdn_value_heads]f32 = undefined;
var reference_beta: [qwen.gdn_value_heads]f32 = undefined;
var reference_gdn_state: [native_gdn_dims.stateElements()]f32 = undefined;
var reference_gdn_out: [qwen.gdn_value_width]f32 = undefined;

fn referenceGdn(decay: []const f32, bias: []const f32, norm: []const f32, epsilon: f32) !void {
    try gdn_ref.conv1dSilu(&reference_qkv, &reference_filter, &reference_conv_state, &reference_conv);
    const qk = native_gdn_dims.qkDim();
    try gdn_ref.step(native_gdn_dims, reference_conv[0..qk], reference_conv[qk..][0..qk], reference_conv[2 * qk ..], &reference_z, &reference_alpha, &reference_beta, decay, bias, norm, epsilon, &reference_gdn_state, &reference_gdn_out);
}

fn copyForCheck(dev: gpu.Device, copy: *const gpu.Program, source: gpu.Buffer, staging: gpu.Buffer, bytes: usize) !void {
    const words: u32 = @intCast(bytes / 16);
    try dev.runWait(&.{.{ .prog = copy, .groups = kernels.copyGroups(words), .buffers = &.{ source, staging }, .params = &.{ words, 0, 0 } }}, timeout_us);
}

fn recurrence(dev: gpu.Device, copy: *const gpu.Program, quantize: *const gpu.Program, mapping: []const u8, layer: u32) !void {
    var name: [64]u8 = undefined;
    const tensors = [_]Tensor{
        try Tensor.find(mapping, try std.fmt.bufPrint(&name, "blk.{d}.attn_qkv.weight", .{layer})),
        try Tensor.find(mapping, try std.fmt.bufPrint(&name, "blk.{d}.attn_gate.weight", .{layer})),
        try Tensor.find(mapping, try std.fmt.bufPrint(&name, "blk.{d}.ssm_alpha.weight", .{layer})),
        try Tensor.find(mapping, try std.fmt.bufPrint(&name, "blk.{d}.ssm_beta.weight", .{layer})),
        try Tensor.find(mapping, try std.fmt.bufPrint(&name, "blk.{d}.ssm_out.weight", .{layer})),
    };
    const width = tensors[0].cols;
    if (tensors[0].rows != qwen.gdn_qkv_width or tensors[1].cols != width or tensors[1].rows != qwen.gdn_value_width or
        tensors[2].cols != width or tensors[2].rows != qwen.gdn_value_heads or
        tensors[3].cols != width or tensors[3].rows != qwen.gdn_value_heads or
        tensors[4].cols != qwen.gdn_value_width or tensors[4].rows != width) return error.InvalidRecurrenceShape;
    var decay_values: [qwen.gdn_value_heads]f32 = undefined;
    var bias_values: [qwen.gdn_value_heads]f32 = undefined;
    var norm_values: [qwen.gdn_head_dim]f32 = undefined;
    try readVector(mapping, try std.fmt.bufPrint(&name, "blk.{d}.ssm_a", .{layer}), &decay_values);
    try readVector(mapping, try std.fmt.bufPrint(&name, "blk.{d}.ssm_dt.bias", .{layer}), &bias_values);
    try readVector(mapping, try std.fmt.bufPrint(&name, "blk.{d}.ssm_norm.weight", .{layer}), &norm_values);
    try readConvFilter(mapping, try std.fmt.bufPrint(&name, "blk.{d}.ssm_conv1d.weight", .{layer}), &reference_filter);

    const q4 = try load(dev, try kernels.matrix(store, dev.caps, .q4_k, 1));
    defer dev.unload(&q4);
    const q6 = try load(dev, try kernels.matrix(store, dev.caps, .q6_k, 1));
    defer dev.unload(&q6);
    const convolution = try load(dev, try qwen.gdnConvolution(store, dev.caps));
    defer dev.unload(&convolution);
    const mixer = try load(dev, try qwen.gdnStep(store, dev.caps));
    defer dev.unload(&mixer);

    var weights: [tensors.len]gpu.Buffer = undefined;
    var loaded: usize = 0;
    defer for (weights[0..loaded]) |w| dev.free(w);
    for (tensors, &weights) |tensor, *w| {
        w.* = try uploadWeights(dev, copy, tensor.weights);
        loaded += 1;
    }

    const x = try dev.alloc(width * 4, .host);
    defer dev.free(x);
    const q = try Q8.init(dev, @max(width, qwen.gdn_value_width));
    defer q.deinit(dev);
    const qkv = try dev.alloc(qwen.gdn_qkv_width * 4, .device);
    defer dev.free(qkv);
    const z = try dev.alloc(qwen.gdn_value_width * 4, .device);
    defer dev.free(z);
    const alpha = try dev.alloc(qwen.gdn_value_heads * 4, .device);
    defer dev.free(alpha);
    const beta = try dev.alloc(qwen.gdn_value_heads * 4, .device);
    defer dev.free(beta);
    const mixed = try dev.alloc(qwen.gdn_value_width * 4, .device);
    defer dev.free(mixed);
    const result = try dev.alloc(width * 4, .host);
    defer dev.free(result);
    const decay = try dev.alloc(@sizeOf(@TypeOf(decay_values)), .host);
    defer dev.free(decay);
    const bias = try dev.alloc(@sizeOf(@TypeOf(bias_values)), .host);
    defer dev.free(bias);
    const norm = try dev.alloc(@sizeOf(@TypeOf(norm_values)), .host);
    defer dev.free(norm);
    writeHost(dev, decay, std.mem.asBytes(&decay_values));
    writeHost(dev, bias, std.mem.asBytes(&bias_values));
    writeHost(dev, norm, std.mem.asBytes(&norm_values));
    const filter = try uploadWeights(dev, copy, std.mem.asBytes(&reference_filter));
    defer dev.free(filter);
    @memset(&reference_conv_state, 0);
    @memset(&reference_gdn_state, 0);
    const conv_state = try uploadWeights(dev, copy, std.mem.asBytes(&reference_conv_state));
    defer dev.free(conv_state);
    const state = try uploadWeights(dev, copy, std.mem.asBytes(&reference_gdn_state));
    defer dev.free(state);
    const staging = try dev.alloc(@sizeOf(@TypeOf(reference_gdn_state)), .host);
    defer dev.free(staging);

    const input_args = QuantDispatch.init(x, x, q, width);
    const mix_args = QuantDispatch.init(mixed, mixed, q, qwen.gdn_value_width);
    const args = [_]MatrixDispatch{
        .init(tensors[0], weights[0], q, qkv),    .init(tensors[1], weights[1], q, z),
        .init(tensors[2], weights[2], q, alpha),  .init(tensors[3], weights[3], q, beta),
        .init(tensors[4], weights[4], q, result),
    };
    var programs: [tensors.len]*const gpu.Program = undefined;
    for (tensors, &programs) |tensor, *program| program.* = if (tensor.format == .q4_k) &q4 else &q6;
    const epsilon = index.summary.rms_norm_epsilon;
    if (epsilon <= 0) return error.InvalidRecurrenceMetadata;
    const params = [_]u32{@bitCast(epsilon)};
    const pipeline = [_]gpu.Dispatch{
        input_args.dispatch(dev, quantize, .plain),
        args[0].dispatch(dev, programs[0]),
        args[1].dispatch(dev, programs[1]),
        args[2].dispatch(dev, programs[2]),
        args[3].dispatch(dev, programs[3]),
        .{ .prog = &convolution, .groups = .{ qwen.gdn_qkv_width / 128, 1, 1 }, .buffers = &.{ qkv, filter, conv_state }, .params = &.{} },
        .{ .prog = &mixer, .groups = .{ qwen.gdn_value_heads, 1, 1 }, .buffers = &.{ qkv, z, alpha, beta, decay, bias, norm, state, mixed }, .params = &params },
        mix_args.dispatch(dev, quantize, .plain),
        args[4].dispatch(dev, programs[4]),
    };
    for ([_]u32{ 19, 20, 47, 85 }, 0..) |seed, trial| {
        try prepareInput(dev, x, width, seed);
        try dev.runWait(&pipeline, timeout_us);
        for (&reference_qkv, 0..) |*v, row| v.* = try tensors[0].dot(row);
        for (&reference_z, 0..) |*v, row| v.* = try tensors[1].dot(row);
        for (&reference_alpha, &reference_beta, 0..) |*a, *b, row| {
            a.* = try tensors[2].dot(row);
            b.* = try tensors[3].dot(row);
        }
        try referenceGdn(&decay_values, &bias_values, &norm_values, epsilon);
        if (trial == 3) {
            // Timing mutates the state. Mirror the warm-up and all 31
            // measured steps on the CPU with the same projected input.
            const timing = try medianNs(dev, &pipeline);
            for (0..32) |_| try referenceGdn(&decay_values, &bias_values, &norm_values, epsilon);
            out("Layer {d}, 9 dispatches in one queue submission, median wall/GPU {d}/{d} us\n", .{ layer, timing.wall_ns / 1000, timing.gpu_ns / 1000 });
        }
        try quant.quantizeQ8K(&reference_gdn_out, blocks[0 .. qwen.gdn_value_width / quant.QK_K]);
        for (cpu_result[0..width], 0..) |*y, row| y.* = try tensors[4].dot(row);
        out("Native Gated DeltaNet layer {d}, output after input seed {d}\n", .{ layer, seed });
        try compare(dev, result, cpu_result[0..width], seed, 0.002);
        try copyForCheck(dev, copy, state, staging, @sizeOf(@TypeOf(reference_gdn_state)));
        out("Recurrent state: ", .{});
        try compare(dev, staging, &reference_gdn_state, seed, 0.0002);
        try copyForCheck(dev, copy, conv_state, staging, @sizeOf(@TypeOf(reference_conv_state)));
        out("Convolution state: ", .{});
        try compare(dev, staging, &reference_conv_state, seed, 0.00002);
    }
}

pub fn main(init: std.process.Init) void {
    const argv = init.minimal.args.vector;
    const mode: Mode = if (argv.len == 2)
        .{ .projection = "blk.0.ffn_gate.weight" }
    else if (argv.len == 3)
        .{ .projection = std.mem.span(argv[2]) }
    else if (argv.len == 4 and std.mem.eql(u8, std.mem.span(argv[2]), "--mma"))
        .{ .mma = std.mem.span(argv[3]) }
    else if (argv.len == 4 and std.mem.eql(u8, std.mem.span(argv[2]), "--ffn"))
        .{ .ffn = std.fmt.parseInt(u32, std.mem.span(argv[3]), 10) catch usage() }
    else if (argv.len == 4 and std.mem.eql(u8, std.mem.span(argv[2]), "--attention"))
        .{ .attention = std.fmt.parseInt(u32, std.mem.span(argv[3]), 10) catch usage() }
    else if (argv.len == 4 and std.mem.eql(u8, std.mem.span(argv[2]), "--gdn"))
        .{ .gdn = std.fmt.parseInt(u32, std.mem.span(argv[3]), 10) catch usage() }
    else
        usage();
    run(argv[1], mode) catch |err| {
        out("dxg_q4_probe: {s} (DXG call {x}, status {d})\n", .{ @errorName(err), dxg.kmt.last_nr, dxg.kmt.last_status });
        linux.exit(1);
    };
}

fn usage() noreturn {
    out("usage: dxg_q4_probe <model.gguf> [tensor name | --mma tensor name | --ffn layer | --attention layer | --gdn layer]\n", .{});
    linux.exit(2);
}

var mma_assembler: nvidia.sm120_asm.Work = .{};
var mma_words: [4096]u64 = undefined;
var mma_expected: [mma.projection_tokens * max_columns]f32 = undefined;

fn mmaProjection(dev: gpu.Device, copy: *const gpu.Program, tensor: Tensor, name: []const u8) !void {
    if (tensor.rows % 16 != 0) return error.UnsupportedMatrix;
    const n = mma.projection_tokens;
    const nb = tensor.cols / @as(u32, quant.QK_K);
    const native_binary = mma.projectionBinary(if (tensor.format == .q4_k) .q4_k else .q6_k, &mma_words, &mma_assembler) catch |err| {
        out("SM120 assembler: {s}\n", .{@errorName(err)});
        return err;
    };
    const native = try dev.load(&native_binary);
    defer dev.unload(&native);
    const generic = try load(dev, try kernels.matrix(store, dev.caps, tensor.format, n));
    defer dev.unload(&generic);
    const weights = try uploadWeights(dev, copy, tensor.weights);
    defer dev.free(weights);
    const values = try dev.alloc(tensor.cols * n, .host);
    defer dev.free(values);
    const scales = try dev.alloc(nb * n * 4, .host);
    defer dev.free(scales);
    const sums = try dev.alloc(nb * n * 32, .host);
    defer dev.free(sums);
    const result = try dev.alloc(tensor.rows * n * 4, .host);
    defer dev.free(result);
    const host = [_]gpu.Buffer{ values, scales, sums, result };
    var buffers: [5]gpu.Buffer = .{ weights, .{}, .{}, .{}, .{} };
    defer for (buffers[1..]) |b| {
        if (b.gpu != 0) dev.free(b);
    };
    for (host, buffers[1..]) |b, *d| d.* = try dev.alloc(b.bytes, .device);
    const mparams = [_]u32{ tensor.rows, nb };
    const generic_params = (kernels.MatrixParams{ .row_bytes = tensor.row_bytes, .blocks = nb, .rows = tensor.rows, .out_stride = tensor.rows * 4 }).words(tensor.format);
    const native_dispatch = gpu.Dispatch{ .prog = &native, .groups = .{ (tensor.rows + mma.projection_rows - 1) / mma.projection_rows, 1, 1 }, .buffers = &buffers, .params = &mparams };
    const generic_dispatch = gpu.Dispatch{ .prog = &generic, .groups = kernels.matrixGroups(dev.caps, tensor.rows), .buffers = &buffers, .params = &generic_params };
    out("{s}: {d}x{d} {s}, {d} tokens, SM120 IMMA\n", .{ name, tensor.rows, tensor.cols, @tagName(tensor.format), n });
    for ([_]u32{ 19, 47 }) |seed| {
        for (0..n) |token| {
            for (input[0..tensor.cols], 0..) |*x, i| {
                const signed: i32 = @intCast((i * (13 + token * 2) + seed * (token + 1)) % 197);
                x.* = @as(f32, @floatFromInt(signed - 98)) / 98;
            }
            try quant.quantizeQ8K(input[0..tensor.cols], blocks[0..nb]);
            for (blocks[0..nb], 0..) |*b, i| {
                const block = token * nb + i;
                @memcpy(values.cpu[block * 256 ..][0..256], std.mem.asBytes(&b.qs));
                @memcpy(scales.cpu[block * 4 ..][0..4], std.mem.asBytes(&b.d));
                @memcpy(sums.cpu[block * 32 ..][0..32], std.mem.asBytes(&b.bsums));
            }
            for (mma_expected[token * tensor.rows ..][0..tensor.rows], 0..) |*value, row| value.* = try tensor.dot(row);
        }
        for (host[0..3], buffers[1..4]) |b, d| {
            dev.toDevice(b, 0, b.bytes);
            try copyForCheck(dev, copy, b, d, @intCast(b.bytes));
        }
        try dev.runWait(&.{generic_dispatch}, timeout_us);
        try copyForCheck(dev, copy, buffers[4], result, @intCast(result.bytes));
        try compare(dev, result, mma_expected[0 .. n * tensor.rows], seed, 0.00002);
        try dev.runWait(&.{native_dispatch}, timeout_us);
        try copyForCheck(dev, copy, buffers[4], result, @intCast(result.bytes));
        try compare(dev, result, mma_expected[0 .. n * tensor.rows], seed, 0.00002);
    }
    const reference = try medianNs(dev, &.{generic_dispatch});
    const measured = try medianNs(dev, &.{native_dispatch});
    out("Median of 31 runs (wall/GPU): KIR {d}/{d} us, IMMA {d}/{d} us\n", .{ reference.wall_ns / 1000, reference.gpu_ns / 1000, measured.wall_ns / 1000, measured.gpu_ns / 1000 });
}
