//! The device of src/image_gen with the kernels of kernels.sig beside its
//! own. The card must be open; the processor needs nothing.
const std = @import("std");
const gen = @import("image_gen");
const kernels = @import("kernels.sig");

pub const Device = gen.device.Device;
pub const Card = gen.device.Card;
pub const Error = gen.device.Error;
pub const Args = kernels.Args;
pub const Kernel = kernels.Kernel;
pub const Kind = kernels.Kind;
pub const group = kernels.group;

const count = std.enums.values(Kernel).len;
// cuda.h: CU_JIT_ERROR_LOG_BUFFER and its size.
const jit_error_log = 5;
const jit_error_log_bytes = 6;

pub const Sound = struct {
    d: *Device,
    module: ?*anyopaque = null,
    functions: [count]?*anyopaque = @splat(null),

    pub fn open(self: *Sound, d: *Device) Error!void {
        self.* = .{ .d = d };
        const c = d.card orelse return;
        c.log[0] = 0;
        const options = [_]c_int{ jit_error_log, jit_error_log_bytes };
        const values = [_]?*anyopaque{ &c.log, @ptrFromInt(c.log.len) };
        try check(c, "cuModuleLoadDataEx", c.driver.cuModuleLoadDataEx(&self.module, @embedFile("kernels.ptx"), options.len, &options, &values));
        errdefer self.close();
        inline for (comptime std.enums.values(Kernel), 0..) |k, i| {
            try check(c, "cuModuleGetFunction", c.driver.cuModuleGetFunction(&self.functions[i], self.module, "sbai_sound_" ++ @tagName(k)));
        }
    }
    /// Before the card is closed.
    pub fn close(self: *Sound) void {
        if (self.module) |m| _ = self.d.card.?.driver.cuModuleUnload(m);
        self.module = null;
    }

    fn check(c: *Card, call: []const u8, code: c_int) Error!void {
        if (code == 0) return;
        c.call = call;
        c.code = code;
        return if (code == 2) error.OutOfMemory else error.Card;
    }

    pub fn run(self: *const Sound, comptime kernel: Kernel, items: u64, args: Args) Error!void {
        if (items == 0) return;
        std.debug.assert(items <= std.math.maxInt(u32) - kernels.block);
        if (self.d.card) |c| {
            var a = args;
            var n: u32 = @intCast(items);
            var all: [19]?*const anyopaque = undefined;
            for (&a.p, all[0..6]) |*x, *l| l.* = x;
            for (&a.n, all[6..16]) |*x, *l| l.* = x;
            for (&a.f, all[16..18]) |*x, *l| l.* = x;
            all[18] = &n;
            return check(c, @tagName(kernel), c.driver.cuLaunchKernel(self.functions[@intFromEnum(kernel)], (n + kernels.block - 1) / kernels.block, 1, 1, kernels.block, 1, 1, 0, null, &all, null));
        }
        const Job = struct {
            args: Args,
            items: usize,
            const share: usize = switch (kernel) {
                .shares => 1,
                .dot => 64,
                else => 4096,
            };
            pub fn run(job: *const @This(), part: usize) void {
                const from = part * share;
                for (from..@min(job.items, from + share)) |i| @call(.always_inline, @field(kernels.list, @tagName(kernel)), .{ @as(u32, @intCast(i)), job.args });
            }
        };
        self.d.pool.each((items + Job.share - 1) / Job.share, &Job{ .args = args, .items = @intCast(items) });
    }

    /// f32 from one place to another.
    pub fn copy(self: *const Sound, from: u64, to: u64, values: u64) Error!void {
        return self.d.run(.convert, values, .{ .p = .{ from, to, 0, 0, 0, 0 } });
    }
    /// f32 to what the products read.
    pub fn narrow(self: *const Sound, from: u64, to: u64, values: u64) Error!void {
        return self.d.run(.convert, values, .{ .p = .{ from, to, 0, 0, 0, 0 }, .n = .{ 0, @intFromEnum(self.d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
    }
    /// x += y, or with a bias for each channel.
    pub fn add(self: *const Sound, x: u64, y: u64, values: u64) Error!void {
        return self.d.run(.add, values, .{ .p = .{ x, y, 0, 0, 0, 0 } });
    }
    pub fn bias(self: *const Sound, x: u64, b: u64, rows: u64, width: u64) Error!void {
        return self.d.run(.bias, rows * width, .{ .p = .{ x, b, 0, 0, 0, 0 }, .n = .{ @intCast(width), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    }
    /// Numbers of this processor, as f32.
    pub fn send(self: *const Sound, to: u64, x: []const f32) Error!void {
        return self.d.put(to, std.mem.sliceAsBytes(x));
    }
};
