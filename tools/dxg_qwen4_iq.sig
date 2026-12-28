//! Verify and time resident Qwen4 low-bit matrices on the native SM120 queue.
const std = @import("std");
const linux = std.os.linux;
const dxg = @import("dxg");
const gpu = @import("gpu");
const nvidia = @import("nvidia");
const gguf = @import("gguf");
const Mapping = @import("gguf_linux_source").Mapping;
const k = @import("lfm3_kir");
const kernels = @import("qwen4_iq_kir");
const quant = @import("quantized_linear");

const max_width = 8192;
const max_rows = 8192;
var index: gguf.Index(2048) = undefined;
var adapter: gpu.nvidia_device.Adapter = .{};
var insts: [16384]gpu.kir.Inst = undefined;
var types: [16384]gpu.kir.Ty = undefined;
var compile_mem: [24 << 20]u8 align(16) = undefined;
var code: [512 << 10]u8 align(16) = undefined;
var table: [65536]u64 = undefined;
var input: [max_width]f32 = undefined;
var quantized_input: [max_width]f32 = undefined;
var q8: [max_width / 256]quant.Q8KBlock = undefined;
var qbytes: [max_width]u8 = undefined;
var ad: [max_width / 256]f32 = undefined;
var sums: [max_width / 16]i16 = undefined;
var expected: [max_rows]f32 = undefined;
const storage = gpu.kir.Storage{ .insts = &insts, .tys = &types };
const timeout = 30_000_000;

fn out(comptime fmt: []const u8, args: anytype) void {
    var buffer: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    _ = linux.write(1, message.ptr, message.len);
}

fn writable(bytes: usize) ![]align(4096) u8 {
    const address: isize = @bitCast(linux.mmap(null, bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0));
    if (address < 0) return error.MapFailed;
    const base: [*]align(4096) u8 = @ptrFromInt(@as(usize, @intCast(address)));
    return base[0..bytes];
}

fn load(dev: gpu.Device, kernel: gpu.kir.Kernel) !gpu.Program {
    var work = gpu.Work.init(&compile_mem);
    const binary = try gpu.compileFor(&.{.sm_120}, &kernel, dev.caps, &work, &code);
    return dev.load(&binary);
}

fn upload(dev: gpu.Device, copy: *const gpu.Program, bytes: []const u8) !gpu.Buffer {
    const size = std.mem.alignForward(usize, @max(bytes.len, 16), 16);
    const result = try dev.alloc(size, .device);
    errdefer dev.free(result);
    const stage = try dev.alloc(size, .host);
    defer dev.free(stage);
    @memcpy(stage.cpu[0..bytes.len], bytes);
    @memset(stage.cpu[bytes.len..size], 0);
    dev.toDevice(stage, 0, size);
    const n: u32 = @intCast(size / 16);
    try dev.runWait(&.{.{ .prog = copy, .groups = k.copyGroups(n), .buffers = &.{ stage, result }, .params = &.{ n, 0, 0 } }}, timeout);
    return result;
}

fn check(dev: gpu.Device, copy: *const gpu.Program, source: gguf.Source, tensor: gguf.TensorInfo, format: kernels.Format) !void {
    const width: usize = @intCast(tensor.dimensions[0]);
    const rows: usize = @intCast(tensor.dimensions[1]);
    if (width > max_width or rows > max_rows or width % 256 != 0) return error.InvalidShape;
    const blocks = width / 256;
    const raw_bytes = blocks * format.rawBytes();
    const payload = raw_bytes * rows;
    // Test a middle expert if this is a stacked expert matrix.
    const offset = tensor.file_offset + if (tensor.dimension_count == 3) tensor.dimensions[2] / 2 * payload else 0;
    const raw = source.view(offset, payload, 1) orelse return error.ReadFailed;
    const w = try upload(dev, copy, raw);
    defer dev.free(w);
    const codebook: ?quant.IqCodebook = switch (format) {
        .q4_k, .q5_k => null,
        .iq1_s, .iq1_m => .iq1,
        .iq2_xxs => .iq2_xxs,
        .iq2_xs => .iq2_xs,
    };
    const entries = if (codebook) |book| book.entries() else 2;
    if (codebook) |book| try quant.packIqCodebook(book, table[0..entries]) else @memset(table[0..entries], 0);
    const grid = try upload(dev, copy, std.mem.sliceAsBytes(table[0..entries]));
    defer dev.free(grid);
    var program = try load(dev, try kernels.matrix(storage, dev.caps, format));
    defer dev.unload(&program);
    const result = try dev.alloc(rows * 4, .host);
    defer dev.free(result);
    for ([_]u32{ 7, 31, 123 }) |seed| {
        for (input[0..width], 0..) |*value, i| value.* = @as(f32, @floatFromInt(@as(i32, @intCast((i * 13 + seed) % 97)) - 48)) / 48;
        try quant.quantizeQ8K(input[0..width], q8[0..blocks]);
        for (q8[0..blocks], 0..) |block, i| {
            @memcpy(qbytes[i * 256 ..][0..256], std.mem.sliceAsBytes(block.qs[0..]));
            @memcpy(sums[i * 16 ..][0..16], &block.bsums);
            ad[i] = block.d;
            for (block.qs, 0..) |value, j| quantized_input[i * 256 + j] = block.d * @as(f32, @floatFromInt(value));
        }
        const x = try upload(dev, copy, qbytes[0..width]);
        defer dev.free(x);
        const d = try upload(dev, copy, std.mem.sliceAsBytes(ad[0..blocks]));
        defer dev.free(d);
        const s = try upload(dev, copy, std.mem.sliceAsBytes(sums[0..blocks * 16]));
        defer dev.free(s);
        for (expected[0..rows], 0..) |*value, row| value.* = try quant.dotGgml(raw[row * raw_bytes ..][0..raw_bytes], quantized_input[0..width], tensor.ggml_type);
        const dispatch = gpu.Dispatch{ .prog = &program, .groups = kernels.groups(@intCast(rows)), .buffers = &.{ w, x, d, s, grid, result }, .params = &.{ @intCast(rows), @intCast(blocks) } };
        try dev.runWait(&.{dispatch}, timeout);
        dev.fromDevice(result, 0, rows * 4);
        const got = std.mem.bytesAsSlice(f32, result.cpu[0..rows * 4]);
        var difference: f64 = 0;
        var denominator: f64 = 0;
        for (got, expected[0..rows]) |actual, want| {
            if (!std.math.isFinite(actual)) return error.NonFinite;
            const error_value = @as(f64, actual) - want;
            difference += error_value * error_value;
            denominator += @as(f64, want) * want;
        }
        const relative = @sqrt(difference / @max(denominator, 1e-30));
        if (relative > 3e-5) {
            out("{s} seed {d} failed relative L2 {e}; first result {e} expected {e}\n", .{ @tagName(format), seed, relative, got[0], expected[0] });
            return error.ProjectionMismatch;
        }
        var timing: [15]u64 = undefined;
        for (&timing) |*elapsed| {
            try dev.runWait(&.{dispatch}, timeout);
            elapsed.* = dev.lastRunNs();
        }
        std.mem.sort(u64, &timing, {}, comptime std.sort.asc(u64));
        out("{s} {s} {d} x {d}, seed={d}, relative L2={e}, median GPU ns={d}\n", .{ @tagName(format), tensor.nameSlice(), rows, width, seed, relative, timing[timing.len / 2] });
    }
}

fn run(path: [*:0]const u8) !void {
    const model = try Mapping.open(path);
    defer model.close();
    try gguf.parse(2048, model.source(), &index);
    const ring = try writable(dxg.gpu.RING_BYTES);
    defer _ = linux.munmap(ring.ptr, ring.len);
    const arena = try writable(128 << 20);
    defer _ = linux.munmap(arena.ptr, arena.len);
    var g: dxg.Gpu = .{};
    try g.open(.{ .name = "zpm-qwen4-iq" });
    defer g.close();
    if (nvidia.chips.smOfPci(g.ids.device) != .sm_120) return error.RequiresSM120;
    var channel: dxg.Channel = .{};
    try channel.open(&g, ring, .{ .name = "zpm-qwen4-iq" });
    defer channel.close();
    var sys: dxg.DxgDevice = undefined;
    sys.init(&g, &channel, arena);
    var vram: dxg.VramDevice = undefined;
    vram.init(&g, &channel);
    const dev = gpu.nvidia_device.over(&adapter, sys.device(), sys.device(), gpu.nvidia_device.rtx5070(8 << 30));
    defer adapter.release();
    adapter.gpu_only = vram.device();
    const copy = try load(dev, try k.copy(storage, dev.caps));
    defer dev.unload(&copy);
    for ([_]u32{ 13, 19, 29, 16, 17 }, [_]kernels.Format{ .q5_k, .iq1_s, .iq1_m, .iq2_xxs, .iq2_xs }) |kind, format| {
        for (index.tensors[0..index.tensor_count]) |tensor| {
            if (tensor.ggml_type != kind or tensor.dimension_count < 2 or tensor.dimensions[0] > max_width or tensor.dimensions[1] > max_rows) continue;
            try check(dev, &copy, model.source(), tensor, format);
            break;
        } else return error.MissingFormat;
    }
}

pub fn main(init: std.process.Init) void {
    const argv = init.minimal.args.vector;
    if (argv.len != 2) linux.exit(2);
    run(argv[1]) catch |err| {
        out("dxg-qwen4-iq: {s}\n", .{@errorName(err)});
        linux.exit(1);
    };
}
