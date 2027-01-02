//! Fast matrix times vector for src/tts on the CPU: SB0-Q4 rows on AVX2 when
//! the processor has it, shared out among threads.
//!
//! This file takes the place of `tts_gpu` in the module wiring: the talker and
//! the codec ask that module first for every product and go row by row when it
//! declines. So nothing in src/tts changes, and no graphics card is touched.
//!
//! One model a process: the state here is the module's.
const std = @import("std");
const builtin = @import("builtin");
const sb0m = @import("tts_model_container");
const quantized = @import("quantized_linear");
const dense = @import("dense");
const Pool = @import("task_pool").Pool;

pub const Tensor = sb0m.Tensor;
pub const Source = sb0m.Source;
pub const MAX_BATCH: usize = 4;

const BLOCK = 32;
const BLOCK_BYTES = 18;
const max_columns = 12_288;
const max_files = 2;

const File = struct { tensors: []const Tensor, bytes: []const u8 };
var files: [max_files]File = undefined;
var file_count: usize = 0;
var pool: *Pool = undefined;
var isa: dense.Isa = .portable;
var activations: [max_columns]i8 align(32) = undefined;
var scales: [max_columns / BLOCK]f32 = undefined;

/// Forget earlier files; products are shared among `threads`.
pub fn start(threads: *Pool) void {
    pool = threads;
    isa = .detect();
    file_count = 0;
}
/// `tensors` are the ones the products will name; `bytes` is their file.
pub fn add(tensors: []const Tensor, bytes: []const u8) void {
    files[file_count] = .{ .tensors = tensors, .bytes = bytes };
    file_count += 1;
}

fn weights(tensor: *const Tensor) ?[]const u8 {
    for (files[0..file_count]) |f| {
        const first = @intFromPtr(f.tensors.ptr);
        const at = @intFromPtr(tensor);
        if (at < first or at >= first + f.tensors.len * @sizeOf(Tensor)) continue;
        // The parser has checked that it lies within the file.
        return f.bytes[@intCast(tensor.data_offset)..][0..@intCast(tensor.data_bytes)];
    }
    return null;
}

pub fn matvec(tensor: *const Tensor, input: []const f32, output: []f32, bias: ?[]const f32) bool {
    if (!matvecBatch(&.{tensor}, input, &.{output})) return false;
    if (bias) |b| for (output, b) |*o, x| {
        o.* += x;
    };
    return true;
}

const Job = struct {
    const Part = struct { bytes: []const u8, output: []f32 };
    parts: [256]Part = undefined,
    count: usize = 0,
    columns: usize,

    pub fn run(job: *const Job, i: usize) void {
        const p = &job.parts[i];
        const size = p.bytes.len / p.output.len;
        for (p.output, 0..) |*o, r| o.* = dot(p.bytes[r * size ..][0..size], job.columns / BLOCK);
    }
};

pub fn matvecBatch(tensors: []const *const Tensor, input: []const f32, outputs: []const []f32) bool {
    if (file_count == 0 or input.len == 0 or input.len > max_columns or input.len % BLOCK != 0) return false;
    var job: Job = .{ .columns = input.len };
    for (tensors, outputs) |t, out| {
        const bytes = weights(t) orelse return false;
        const size = input.len / BLOCK * BLOCK_BYTES;
        if (t.encoding != .sb0_q4 or bytes.len != out.len * size) return false;
        // About 100 000 products a part: ten microseconds or so.
        const some = @max(16, @max((out.len + 31) / 32, 100_000 / input.len));
        var r: usize = 0;
        while (r < out.len) : (r += some) {
            const n = @min(some, out.len - r);
            if (job.count == job.parts.len) return false;
            job.parts[job.count] = .{ .bytes = bytes[r * size ..][0 .. n * size], .output = out[r..][0..n] };
            job.count += 1;
        }
    }
    quantize(input);
    pool.each(job.count, &job);
    return true;
}

/// As `quantized.quantizeSb0Q8Activations`, eight at a time.
fn quantize(input: []const f32) void {
    const F8 = @Vector(8, f32);
    const I8 = @Vector(8, i32);
    for (0..input.len / BLOCK) |b| {
        const in = input[b * BLOCK ..][0..BLOCK];
        var most: F8 = @splat(0);
        for (0..4) |i| most = @max(most, @abs(@as(F8, in[i * 8 ..][0..8].*)));
        const scale = @reduce(.Max, most) / 127;
        scales[b] = scale;
        const inverse: F8 = @splat(if (scale == 0) 0 else 1 / scale);
        for (0..4) |i| {
            // Added and taken away, 1.5 * 2^23 leaves the nearest whole.
            const magic: F8 = @splat(12_582_912);
            const x = (@as(F8, in[i * 8 ..][0..8].*) * inverse + magic) - magic;
            const n: I8 = @intFromFloat(@max(@as(F8, @splat(-127)), @min(@as(F8, @splat(127)), x)));
            activations[b * BLOCK + i * 8 ..][0..8].* = @as(@Vector(8, i8), @truncate(n));
        }
    }
}

const x86 = builtin.cpu.arch == .x86_64 and builtin.zig_backend == .stage2_llvm;

/// The same with one instruction for four products (sdot).
fn neonDot(row: []const u8, blocks: usize) f32 {
    const B16 = @Vector(16, u8);
    const fifteen: B16 = @splat(15);
    const eight: B16 = @splat(8);
    // The low half of a byte is the number before that in its high half.
    const first = [16]i32{ 0, -1, 1, -2, 2, -3, 3, -4, 4, -5, 5, -6, 6, -7, 7, -8 };
    const later = [16]i32{ 8, -9, 9, -10, 10, -11, 11, -12, 12, -13, 13, -14, 14, -15, 15, -16 };
    var sums: @Vector(4, f32) = @splat(0);
    for (0..blocks) |b| {
        const block = row[b * BLOCK_BYTES ..][0..BLOCK_BYTES];
        const halves: B16 = block[2..18].*;
        // Four bits with a sign as eight.
        const low = ((halves & fifteen) ^ eight) -% eight;
        const high = ((halves >> @splat(4)) ^ eight) -% eight;
        const a = activations[b * BLOCK ..][0..BLOCK];
        var whole: @Vector(4, i32) = @splat(0);
        whole = quantized.dotQuadsNeon(whole, @bitCast(@shuffle(u8, low, high, first)), a[0..16].*);
        whole = quantized.dotQuadsNeon(whole, @bitCast(@shuffle(u8, low, high, later)), a[16..32].*);
        const scale: f32 = @as(f16, @bitCast(std.mem.readInt(u16, block[0..2], .little)));
        sums = @mulAdd(@Vector(4, f32), @splat(scale * scales[b]), @floatFromInt(whole), sums);
    }
    return @reduce(.Add, sums);
}

fn dot(row: []const u8, blocks: usize) f32 {
    if (comptime quantized.neon_dotprod) return neonDot(row, blocks);
    if (!x86 or isa != .avx2) return quantized.dotSb0Q4Q8(row, activations[0 .. blocks * BLOCK], scales[0..blocks]) catch unreachable;
    const fifteen: [32]u8 align(32) = @splat(15);
    const eight: [32]u8 align(32) = @splat(8);
    const ones: [16]i16 align(32) = @splat(1);
    var w = row.ptr;
    var a: [*]const i8 = &activations;
    var s: [*]const f32 = &scales;
    var n = blocks;
    var word: u32 = 0;
    var sums: [8]f32 align(32) = undefined;
    asm volatile (
        \\vpxor %%xmm0, %%xmm0, %%xmm0
        \\vmovdqa (%[fifteen]), %%ymm7
        \\vmovdqa (%[eight]), %%ymm6
        \\vmovdqa (%[ones]), %%ymm5
        \\1:
        \\vmovdqu 2(%[w]), %%xmm1
        \\vpsrlw $4, %%xmm1, %%xmm2
        \\vpunpcklbw %%xmm2, %%xmm1, %%xmm3
        \\vpunpckhbw %%xmm2, %%xmm1, %%xmm4
        \\vinserti128 $1, %%xmm4, %%ymm3, %%ymm3
        \\vpand %%ymm7, %%ymm3, %%ymm3
        \\vpxor %%ymm6, %%ymm3, %%ymm3
        \\vpsubb %%ymm6, %%ymm3, %%ymm3
        \\vmovdqa (%[a]), %%ymm1
        \\vpsignb %%ymm3, %%ymm1, %%ymm1
        \\vpabsb %%ymm3, %%ymm4
        \\vpmaddubsw %%ymm1, %%ymm4, %%ymm1
        \\vpmaddwd %%ymm5, %%ymm1, %%ymm1
        \\vcvtdq2ps %%ymm1, %%ymm1
        \\movzwl (%[w]), %[word]
        \\vmovd %[word], %%xmm2
        \\vcvtph2ps %%xmm2, %%xmm2
        \\vmulss (%[s]), %%xmm2, %%xmm2
        \\vbroadcastss %%xmm2, %%ymm2
        \\vfmadd231ps %%ymm2, %%ymm1, %%ymm0
        \\add $18, %[w]
        \\add $32, %[a]
        \\add $4, %[s]
        \\dec %[n]
        \\jnz 1b
        \\vmovaps %%ymm0, (%[sums])
        \\vzeroupper
        : [w] "+&r" (w),
          [a] "+&r" (a),
          [s] "+&r" (s),
          [n] "+&r" (n),
          [word] "+&r" (word),
        : [fifteen] "r" (&fifteen),
          [eight] "r" (&eight),
          [ones] "r" (&ones),
          [sums] "r" (&sums),
        : clobbers);
    return @reduce(.Add, @as(@Vector(8, f32), sums));
}

/// Named as xmm: a build for baseline x86-64 knows no ymm registers.
const clobbers: std.builtin.assembly.Clobbers = all: {
    var c: std.builtin.assembly.Clobbers = .{ .memory = true, .cc = true };
    for (0..16) |i| @field(c, std.fmt.comptimePrint("xmm{d}", .{i})) = true;
    break :all c;
};

test "products agree with the row by row path" {
    const rows = 70;
    const columns = 256;
    const Room = struct {
        var bytes: [rows * columns / BLOCK * BLOCK_BYTES]u8 = undefined;
        var threads: Pool = .{};
    };
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    var plain: [BLOCK]f32 = undefined;
    for (0..rows * columns / BLOCK) |b| {
        for (&plain) |*x| x.* = r.floatNorm(f32);
        try quantized.quantizeSb0Q4Block(&plain, Room.bytes[b * BLOCK_BYTES ..][0..BLOCK_BYTES]);
    }
    var in: [columns]f32 = undefined;
    for (&in) |*x| x.* = r.floatNorm(f32);
    @memset(in[64..96], 0);
    var tensors = [1]Tensor{.{ .encoding = .sb0_q4, .rank = 2, .dimensions = .{ rows, columns, 0, 0 }, .data_bytes = Room.bytes.len, .element_count = rows * columns }};
    try Room.threads.start(3);
    defer Room.threads.stop();
    start(&Room.threads);
    defer file_count = 0;
    var out: [rows]f32 = undefined;
    try std.testing.expect(!matvec(&tensors[0], &in, &out, null));
    add(&tensors, &Room.bytes);
    var values: [columns]i8 = undefined;
    var scale: [columns / BLOCK]f32 = undefined;
    try quantized.quantizeSb0Q8Activations(&in, &values, &scale);
    for ([_]dense.Isa{ .portable, dense.Isa.detect() }) |kind| {
        isa = kind;
        try std.testing.expect(matvec(&tensors[0], &in, &out, null));
        for (out, 0..) |o, i| {
            const want = try quantized.dotSb0Q4Q8(Room.bytes[i * columns / BLOCK * BLOCK_BYTES ..], &values, &scale);
            try std.testing.expectApproxEqAbs(want, o, 0.02);
        }
    }
}
