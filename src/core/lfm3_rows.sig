//! A GPU's row dot products against the CPU's, before the GPU is trusted
//! with a model: a few rows of made-up Q4_K, Q6_K and Q8_0 weights times
//! made-up activations by lfm3_kir's matrix kernels, compiled for the
//! device and run on it, and the same rows by quantized_linear. The kernels
//! promise the CPU's bits, so one bit off is a GPU (or a compiler) that
//! computes wrong. Takes milliseconds, and says which row, with both
//! numbers.
//!
//! Allocation-free: the caller's Scratch (lfm3_any.Work has all of it) and
//! under 1 MB of the device's memory, given back.

const std = @import("std");
const gpu = @import("gpu");
const kernels = @import("lfm3_kir");
const quantized = @import("quantized_linear");
const kir = gpu.kir;

pub const Scratch = struct {
    insts: []kir.Inst,
    tys: []kir.Ty,
    compile: []u8,
    code: []u8,
};

pub const Log = *const fn (line: []const u8) void;

pub const Result = struct {
    /// rows compared, and those whose bits differ
    rows: u32 = 0,
    wrong: u32 = 0,
    /// what stopped it (a kernel that did not build, a lost GPU)
    failed: ?anyerror = null,

    pub fn ok(r: *const Result) bool {
        return r.failed == null and r.wrong == 0 and r.rows != 0;
    }
};

const ROWS = 24;
/// Weights in 256 columns a block (Q8_0's 32: as many columns).
const SUPER = 5;
const TOKENS = 4;
const COLS: u32 = SUPER * 256;
const TIMEOUT_US = 5_000_000;
/// Rows whose numbers are logged a format, right or wrong.
const SHOWN = 2;

const Case = struct { format: kernels.Format, tokens: u32 };
const cases = [_]Case{
    .{ .format = .q4_k, .tokens = 1 }, .{ .format = .q4_k, .tokens = TOKENS },
    .{ .format = .q6_k, .tokens = 1 }, .{ .format = .q6_k, .tokens = TOKENS },
    .{ .format = .q8_0, .tokens = 1 }, .{ .format = .q8_0, .tokens = TOKENS },
};

fn next(s: *u32) u32 {
    s.* = s.* *% 1664525 +% 1013904223;
    return s.* >> 8;
}

/// Weights with sane scales: every other bit pattern is allowed.
fn weights(format: kernels.Format, out: []u8, block: usize) void {
    var seed: u32 = 0x1a7e + @as(u32, @backingInt(format));
    for (out) |*b| b.* = @truncate(next(&seed));
    var at: usize = 0;
    while (at < out.len) : (at += block) {
        const b = out[at..][0..block];
        const half: u16 = @intCast(0x1400 + (next(&seed) & 0x3ff));
        switch (format) {
            .q4_k => {
                std.mem.writeInt(u16, b[0..2], half, .little);
                std.mem.writeInt(u16, b[2..4], half ^ 0x155, .little);
            },
            .q6_k => std.mem.writeInt(u16, b[208..210], half, .little),
            .q8_0 => {
                std.mem.writeInt(u16, b[0..2], half | @as(u16, @intCast((next(&seed) & 1) << 15)), .little);
                // (ggml's never holds -128)
                for (b[2..]) |*q| {
                    if (q.* == 0x80) q.* = 0x81;
                }
            },
        }
    }
}

/// Runs every case. `log` gets a line a shown row and one a wrong row
/// ("q4_k row 0 GPU=0x3f1c2a40 CPU=0x3f1c2a40").
pub fn check(dev: gpu.Device, s: Scratch, log: Log) Result {
    var r = Result{};
    for (cases) |c| one(dev, s, c, &r, log) catch |e| {
        r.failed = e;
        break;
    };
    return r;
}

fn one(dev: gpu.Device, s: Scratch, c: Case, r: *Result, log: Log) !void {
    const caps = dev.caps;
    const blocks: u32 = if (c.format == .q8_0) COLS / 32 else SUPER;
    const block: u32 = switch (c.format) {
        .q4_k => @intCast(quantized.Q4_K_BLOCK_BYTES),
        .q6_k => @intCast(quantized.Q6_K_BLOCK_BYTES),
        .q8_0 => @intCast(quantized.Q8_0_BLOCK_BYTES),
    };
    const row_bytes = blocks * block;
    const lay = if (c.format == .q8_0) kernels.Layout.wide(caps) else kernels.Layout.of(caps);
    var k = try kernels.matrixWith(.{ .insts = s.insts, .tys = s.tys }, caps, lay, c.format, c.tokens);
    var cw = gpu.Work.init(s.compile);
    const bin = try gpu.compile(&k, caps, &cw, s.code);
    const prog = try dev.load(&bin);
    defer dev.unload(&prog);

    // (the weights and the results away from their buffers' starts)
    const w_off = 48;
    const out_off = 32;
    const sizes = [5]u32{ w_off + ROWS * row_bytes, c.tokens * COLS, c.tokens * blocks * 4, c.tokens * SUPER * 32 + 4, out_off + c.tokens * ROWS * 4 };
    var bufs: [5]gpu.Buffer = undefined;
    var n: usize = 0;
    defer for (bufs[0..n]) |b| dev.free(b);
    for (sizes) |size| {
        bufs[n] = try dev.alloc(std.mem.alignForward(u32, size, 16), .host);
        n += 1;
    }
    for (bufs) |b| @memset(b.cpu, 0);
    const w = bufs[0].cpu[w_off..][0 .. ROWS * row_bytes];
    weights(c.format, w, block);
    var x: [TOKENS * COLS]f32 = undefined;
    var seed: u32 = 77;
    for (&x) |*v| v.* = @as(f32, @floatFromInt(next(&seed))) / 8388608.0 - 1.0;
    const values = x[0 .. c.tokens * COLS];
    var q8k: [TOKENS * SUPER]quantized.Q8KBlock = undefined;
    var q80: [TOKENS * COLS / 32]quantized.Q80Block = undefined;
    if (c.format == .q8_0) {
        try quantized.quantizeQ80(values, q80[0 .. c.tokens * blocks]);
        for (q80[0 .. c.tokens * blocks], 0..) |*b, i| {
            @memcpy(bufs[1].cpu[i * 32 ..][0..32], std.mem.asBytes(&b.qs));
            @memcpy(bufs[2].cpu[i * 4 ..][0..4], std.mem.asBytes(&b.d));
        }
    } else {
        try quantized.quantizeQ8K(values, q8k[0 .. c.tokens * blocks]);
        for (q8k[0 .. c.tokens * blocks], 0..) |*b, i| {
            @memcpy(bufs[1].cpu[i * quantized.QK_K ..][0..quantized.QK_K], std.mem.asBytes(&b.qs));
            @memcpy(bufs[2].cpu[i * 4 ..][0..4], std.mem.asBytes(&b.d));
            @memcpy(bufs[3].cpu[i * 32 ..][0..32], std.mem.asBytes(&b.bsums));
        }
    }
    for (bufs) |b| dev.toDevice(b, 0, b.bytes);
    const p = kernels.MatrixParams{ .row_bytes = row_bytes, .blocks = blocks, .rows = ROWS, .out_stride = ROWS * 4, .weights = w_off, .out = out_off };
    try dev.runWait(&.{.{ .prog = &prog, .groups = kernels.matrixGroupsWith(lay, ROWS), .buffers = &bufs, .params = &p.words(c.format) }}, TIMEOUT_US);
    dev.fromDevice(bufs[4], 0, bufs[4].bytes);

    var shown: u32 = 0;
    for (0..c.tokens) |t| for (0..ROWS) |row| {
        const wrow = w[row * row_bytes ..][0..row_bytes];
        const cpu: u32 = @bitCast(switch (c.format) {
            .q4_k => quantized.dotQ4KQ8KTile(1, wrow, .{q8k[t * blocks ..].ptr}, blocks)[0],
            .q6_k => quantized.dotQ6KQ8KTile(1, wrow, .{q8k[t * blocks ..].ptr}, blocks)[0],
            .q8_0 => quantized.dotQ80Q80Tile(1, wrow, .{q80[t * blocks ..].ptr}, blocks)[0],
        });
        const got = std.mem.readInt(u32, bufs[4].cpu[out_off + (t * ROWS + row) * 4 ..][0..4], .little);
        r.rows += 1;
        const wrong = got != cpu;
        r.wrong += @intFromBool(wrong);
        if (shown < SHOWN and (wrong or c.tokens == 1)) {
            shown += 1;
            var buf: [96]u8 = undefined;
            log(std.fmt.bufPrint(&buf, "{s} row {d} GPU=0x{x:0>8} CPU=0x{x:0>8}{s}", .{ @tagName(c.format), t * ROWS + row, got, cpu, if (wrong) " WRONG" else "" }) catch "?");
        }
    };
}

// ── Tests ───────────────────────────────────────────────────────────────────

const Rig = struct {
    var insts: [16384]kir.Inst = undefined;
    var tys: [16384]kir.Ty = undefined;
    var compile: [24 << 20]u8 align(16) = undefined;
    var code: [512 << 10]u8 align(16) = undefined;
    var arena: [16 << 20]u8 align(4096) = undefined;
    var work: gpu.intel_device.EmuWork = undefined;
    var emu: gpu.intel_device.Emu = .{};
    var lines: u32 = 0;
    var wrong_lines: u32 = 0;
    fn line(t: []const u8) void {
        lines += 1;
        wrong_lines += @intFromBool(std.mem.indexOf(u8, t, "WRONG") != null);
    }
    fn scratch() Scratch {
        return .{ .insts = &insts, .tys = &tys, .compile = &compile, .code = &code };
    }
};

test "row dots: every row the CPU's bits on the emulated Intel GPUs, Gen8 to Gen12" {
    for ([_]gpu.intel_device.Gen{ .gen8, .gen9, .gen11, .gen12 }) |g| {
        try Rig.emu.init(g, &Rig.arena, &Rig.work);
        Rig.lines = 0;
        const before = Rig.emu.hw.used;
        const r = check(Rig.emu.device(), Rig.scratch(), &Rig.line);
        if (!r.ok()) {
            var buf: [2048]u8 = undefined;
            std.debug.print("{s}: {d} of {d} wrong, {any}: {s} {s}\n", .{ @tagName(g), r.wrong, r.rows, r.failed, Rig.emu.explain(&buf), gpu.kir_eu.lastDiagnostic() });
        }
        try std.testing.expect(r.ok());
        try std.testing.expectEqual(@as(u32, 3 * ROWS * (1 + TOKENS)), r.rows);
        try std.testing.expectEqual(@as(u32, 3 * SHOWN), Rig.lines);
        // (what it took is given back)
        try std.testing.expectEqual(before, Rig.emu.hw.used);
    }
}

test "row dots: a GPU that computes wrong, and one that is lost, are not trusted" {
    try Rig.emu.init(.gen12, &Rig.arena, &Rig.work);
    Rig.emu.hw.options.wrong_floats = true;
    Rig.wrong_lines = 0;
    const r = check(Rig.emu.device(), Rig.scratch(), &Rig.line);
    try std.testing.expect(!r.ok());
    try std.testing.expect(r.wrong > 0 and Rig.wrong_lines > 0);
    try Rig.emu.init(.gen12, &Rig.arena, &Rig.work);
    Rig.emu.hw.lost = true;
    const l = check(Rig.emu.device(), Rig.scratch(), &Rig.line);
    try std.testing.expect(!l.ok() and l.failed != null);
}
