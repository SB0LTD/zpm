const std = @import("std");
const linux = std.os.linux;
const dxg = @import("dxg");
const gpu = @import("gpu");
const nvidia = @import("nvidia");
const mma = @import("qwen35_sm120_mma");
var adapter: gpu.nvidia_device.Adapter = .{};
var asm_work: nvidia.sm120_asm.Work = .{};
var code: [4096]u64 = undefined;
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
fn run() !void {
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

    const binary = try mma.fragmentBinary(&code, &asm_work);
    const program = try dev.load(&binary);
    defer dev.unload(&program);
    const af = try dev.alloc(@sizeOf(mma.AFragments), .host);
    defer dev.free(af);
    const bf = try dev.alloc(@sizeOf(mma.BFragments), .host);
    defer dev.free(bf);
    const result = try dev.alloc(@sizeOf(mma.Results), .host);
    defer dev.free(result);
    var a: mma.A = undefined;
    var b: mma.B = undefined;
    var expected: mma.Results = undefined;
    for (0..256) |seed| {
        for (&a, 0..) |*row, r| for (row, 0..) |*value, c| {
            value.* = @intCast(@as(i32, @intCast((r * 13 + c * 19 + seed * 3) % 253)) - 126);
        };
        for (&b, 0..) |*row, r| for (row, 0..) |*value, c| {
            value.* = @intCast(@as(i32, @intCast((r * 71 + c * 23 + seed * 7) % 255)) - 127);
        };
        mma.fragments(&a, &b, @ptrCast(af.cpu.ptr), @ptrCast(bf.cpu.ptr));
        mma.reference(&a, &b, &expected);
        dev.toDevice(af, 0, af.bytes);
        dev.toDevice(bf, 0, bf.bytes);
        try dev.runWait(&.{.{ .prog = &program, .groups = .{ 1, 1, 1 }, .buffers = &.{ af, bf, result }, .params = &.{} }}, 2_000_000);
        dev.fromDevice(result, 0, result.bytes);
        const got: *const mma.Results = @ptrCast(@alignCast(result.cpu.ptr));
        for (got, expected, 0..) |actual, e, lane| {
            for (actual, e, 0..) |gv, ev, i| if (gv != ev) {
                out("seed {d}, lane {d}, fragment {d}: {d}, expected {d}\n", .{ seed, lane, i, gv, ev });
                return error.FragmentMismatch;
            };
        }
    }
    out("SM120 IMMA.16832.S8.S8: 256 signed 16x8x32 matrix products, 32768 outputs bit-exact\n", .{});
}
pub fn main() void {
    run() catch |err| {
        out("SM120 IMMA probe: {s}\n", .{@errorName(err)});
        linux.exit(1);
    };
}
