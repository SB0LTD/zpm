//! Makes every kernel of PTX files ready on this Mac's chip and says how long
//! each took: metal_kernels THREADS FILE.ptx. Ends with 1 if one does not
//! become a kernel, or not with so many threads.
const std = @import("std");
const metal = @import("metal_card");
const ptx_msl = @import("ptx_msl");

var room: [8 << 20]u8 = undefined;
pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    var args = try init.minimal.args.iterateAllocator(fixed.allocator());
    _ = args.next();
    const threads = try std.fmt.parseInt(usize, args.next() orelse return error.NoThreads, 10);
    const text = try std.Io.Dir.cwd().readFile(init.io, args.next() orelse return error.NoFile, room[0 .. room.len - 1]);
    room[text.len] = 0;
    const library = metal.loadLibrary("nvcuda.dll", null, 0) orelse return error.NoChip;
    const load: *const fn (*?*anyopaque, *const anyopaque, u32, [*]const c_int, [*]const ?*anyopaque) callconv(.c) c_int = @ptrCast(@alignCast(metal.find(library, "cuModuleLoadDataEx").?));
    const function: *const fn (*?*anyopaque, ?*anyopaque, [*:0]const u8) callconv(.c) c_int = @ptrCast(@alignCast(metal.find(library, "cuModuleGetFunction").?));
    var module: ?*anyopaque = null;
    if (load(&module, text.ptr, 0, &.{}, &.{}) != 0) return error.NoModule;
    var it: ptx_msl.Entries = .{ .rest = text };
    var bad: usize = 0;
    while (it.next()) |e| {
        var name: [128]u8 = undefined;
        var f: ?*anyopaque = null;
        if (function(&f, module, try std.fmt.bufPrintSentinel(&name, "{s}", .{e.name}, 0)) != 0) return error.NoKernel;
        const from = now();
        const most = metal.mostThreads(f.?);
        if ((most < threads and std.mem.find(u8, e.text, ".shared") == null) or most < 128) bad += 1;
        std.debug.print("{s}: {d} ms, {d} threads{s}{s}\n", .{ e.name, (now() - from) / 1_000_000, most, if (most == 0) " FAILED " else "", if (most == 0) metal.trouble() else "" });
    }
    if (bad > 0) return error.SomeFailed;
}
fn now() u64 {
    var s: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.UPTIME_RAW, &s);
    return @as(u64, @intCast(s.sec)) * std.time.ns_per_s + @as(u64, @intCast(s.nsec));
}
