//! Where the numbers are worked out: an NVIDIA card through its driver and
//! its tensor cores, or the processor. Both have the same few calls: memory from
//! one block, kernels.sig's kernels, a matrix product, attention, copies.
//!
//! The processor does it in two ways: over the caller's memory and in f32, for
//! tests and for comparing with reference numbers; and for people who have no
//! such card (`reserving`), with matrices multiplied as the file stores them.
//! That takes minutes for a picture.
//!
//! No heap: the block is taken once, from the driver or the system; of the
//! processor's own block only what is in use is backed by memory.
const std = @import("std");
const kernels = @import("kernels.sig");
const tiles = @import("tiles.sig");
const cpu = @import("tts_kokoro").kernels;
const whole = @import("whole.sig");
const Pool = @import("task_pool").Pool;

pub const Type = kernels.Type;
pub const Args = kernels.Args;
pub const Kernel = kernels.Kernel;

pub const Error = error{
    /// The driver, the card or cuBLAS said no; `trouble` says where.
    Card,
    OutOfMemory,
    Cancelled,
};

/// Asked between the parts of a step.
pub const Stop = struct {
    context: ?*anyopaque = null,
    requested: ?*const fn (?*anyopaque) bool = null,
    pub fn now(self: Stop) bool {
        return if (self.requested) |ask| ask(self.context) else false;
    }
};

/// Whether two numbers share a byte.
pub fn halves(t: Type) bool {
    return switch (t) {
        .f4, .nf4, .u4_halves => true,
        else => false,
    };
}
/// Bytes of a value.
pub fn width(t: Type) u64 {
    return switch (t) {
        .f32 => 4,
        .f16, .bf16 => 2,
        .i8, .f8, .f8_wide => 1,
        else => unreachable,
    };
}
pub fn storedBytes(t: Type, values: u64) u64 {
    return switch (t) {
        .f32 => values * 4,
        .f16, .bf16 => values * 2,
        .q8_0 => values / 32 * 34,
        .q6_k => values / 256 * 210,
        .i8, .f8, .f8_wide => values,
        .f4, .nf4, .u4_halves => (values + 1) / 2,
    };
}

pub const Device = struct {
    card: ?*Card = null,
    pool: *Pool,
    isa: cpu.Isa = .portable,
    /// What the products read: bf16 on the card, as the model was made for;
    /// f32 to compare with exact numbers.
    operand: Type = .bf16,
    base: u64 = 0,
    size: u64 = 0,
    used: u64 = 0,
    /// The most that was ever in use.
    peak: u64 = 0,
    /// Nanoseconds this processor waited for the card.
    waited: u64 = 0,
    /// Nanoseconds spent on copies.
    copied: u64 = 0,
    /// See tiles.Product.
    together: u32 = 8,
    /// If set, waits after each kernel and adds up its time here. Slower.
    spent: ?*Spent = null,
    stop: Stop = .{},
    /// On the processor: matrices are not unfolded, but multiplied as they lie
    /// in the file; see whole.sig.
    stored: bool = false,
    /// The block is only spoken for, and gets memory as it is taken.
    grows: bool = false,
    /// Bytes from the start that have memory.
    backed: u64 = 0,

    /// The processor, over the caller's memory.
    pub fn onProcessor(pool: *Pool, memory: []align(4096) u8) Device {
        return .{ .pool = pool, .isa = cpu.Isa.detect(), .operand = .f32, .base = @intFromPtr(memory.ptr), .size = memory.len };
    }
    /// The processor, with memory as it is needed, up to three quarters of
    /// the computer's: more would only be paged to the disk and back.
    pub fn reserving(pool: *Pool) Error!Device {
        const bytes = std.mem.alignBackward(u64, Main.total() / 4 * 3, 4096);
        const p = Main.VirtualAlloc(null, @intCast(bytes), Main.reserve, Main.writable) orelse return error.OutOfMemory;
        return .{ .pool = pool, .isa = cpu.Isa.detect(), .operand = .f32, .base = @intFromPtr(p), .size = bytes, .stored = true, .grows = true };
    }
    /// Sees to it that a part of the block has memory.
    pub fn back(self: *Device, from: u64, bytes: u64) Error!void {
        if (!self.grows or bytes == 0) return;
        _ = Main.VirtualAlloc(@ptrFromInt(self.base + from), @intCast(bytes), Main.commit, Main.writable) orelse return error.OutOfMemory;
    }
    /// Gives the memory back that is not in use now.
    pub fn rest(self: *Device) void {
        if (!self.grows) return;
        const from = std.mem.alignForward(u64, self.used, 4096);
        if (from >= self.backed) return;
        Main.giveBack(self.base + from, self.backed - from);
        self.backed = from;
    }
    /// The card, over `bytes` of its memory.
    pub fn onCard(pool: *Pool, card: *Card, bytes: u64) Error!Device {
        const base = try card.take(bytes);
        return .{ .card = card, .pool = pool, .base = base, .size = bytes };
    }
    pub fn close(self: *Device) void {
        if (self.card) |c| if (self.base != 0) c.give(self.base);
        if (self.grows and self.base != 0) Main.close(self.base, self.size);
        self.grows = false;
        self.backed = 0;
        self.base = 0;
        self.size = 0;
        self.used = 0;
    }

    /// Memory until `used` is set back.
    pub fn take(self: *Device, bytes: u64) Error!u64 {
        const all = std.mem.alignForward(u64, bytes, 256);
        if (all > self.size - self.used) return error.OutOfMemory;
        if (self.grows and self.used + all > self.backed) {
            // Some more, so that small things do not ask the system each time.
            const until = @min(std.mem.alignForward(u64, self.used + all, 16 << 20), self.size);
            try self.back(self.backed, until - self.backed);
            self.backed = until;
        }
        defer {
            self.used += all;
            self.peak = @max(self.peak, self.used);
        }
        return self.base + self.used;
    }

    pub const Free = struct { low: u64, high: u64 };
    /// Where the free memory begins and ends, for who writes at both ends of
    /// it. A block that grows gives `bytes`, with memory behind all of them;
    /// others give what they have.
    pub fn free(self: *Device, bytes: u64) Error!Free {
        const from = std.mem.alignForward(u64, self.used, 256);
        var until = std.mem.alignBackward(u64, self.size, 256);
        if (from > until) return error.OutOfMemory;
        if (self.grows) {
            if (bytes > until - from) return error.OutOfMemory;
            until = @min(until, std.mem.alignForward(u64, from + bytes, 4096));
            if (until > self.backed) {
                try self.back(self.backed, until - self.backed);
                self.backed = until;
            }
        }
        return .{ .low = self.base + from, .high = self.base + until };
    }

    pub const Spent = struct {
        kernels: [kernel_count]u64 = @splat(0),
        tiles: [tile_count]u64 = @splat(0),
        calls: [kernel_count + tile_count]u32 = @splat(0),
        blas: u64 = 0,
        blas_calls: u32 = 0,
        /// Products of two numbers that the tiles added up.
        sums: [tile_count]u64 = @splat(0),
    };

    fn after(_: *Device, c: *Card, from: u64, slot: *u64, calls: *u32) Error!void {
        try c.wait();
        slot.* += now() - from;
        calls.* += 1;
    }
    fn tile(self: *Device, c: *Card, which: kernels.Tile, blocks: u32, sums: u64, args: Args) Error!void {
        const from = if (self.spent != null) now() else 0;
        try c.launchTile(which, blocks, args);
        if (self.spent) |s| s.sums[@intFromEnum(which)] += sums;
        if (self.spent) |s| try self.after(c, from, &s.tiles[@intFromEnum(which)], &s.calls[kernel_count + @as(usize, @intFromEnum(which))]);
    }

    /// The kind whose products are exact enough for pixels.
    pub fn fine(self: *const Device) Type {
        return if (self.operand == .f32) .f32 else .f16;
    }

    pub fn run(self: *Device, comptime kernel: Kernel, items: u64, args: Args) Error!void {
        if (items == 0) return;
        std.debug.assert(items <= std.math.maxInt(u32) - kernels.block);
        if (self.card) |c| {
            const from = if (self.spent != null) now() else 0;
            try c.launch(kernel, @intCast(items), args);
            if (self.spent) |s| try self.after(c, from, &s.kernels[@intFromEnum(kernel)], &s.calls[@intFromEnum(kernel)]);
            return;
        }
        const Job = struct {
            args: Args,
            items: usize,
            const share: usize = switch (kernel) {
                .softmax, .row_rms, .row_moments, .group_sums, .soften, .pixel_norm => 8,
                .product => 64,
                else => 16384,
            };
            pub fn run(job: *const @This(), part: usize) void {
                const from = part * share;
                for (from..@min(job.items, from + share)) |i| @call(.always_inline, @field(kernels.list, @tagName(kernel)), .{ @as(u32, @intCast(i)), job.args });
            }
        };
        self.pool.each((items + Job.share - 1) / Job.share, &Job{ .args = args, .items = @intCast(items) });
    }

    pub const Product = struct {
        /// rows of x, each `inner` long
        rows: u64,
        inner: u64,
        columns: u64,
        x: u64,
        w: u64,
        out: u64,
        /// Lengths of a line; 0: no gaps.
        x_line: u64 = 0,
        w_line: u64 = 0,
        out_line: u64 = 0,
        kind: ?Type = null,
        /// w is as a file stores it, of this kind and without gaps, on the
        /// processor.
        stored: ?Type = null,
        /// f32 for so many numbers of w each; 0: none.
        scales: u64 = 0,
        scale_line: u64 = 0,

        fn weight(p: *const Product, kind_: Type, i: usize) f32 {
            const t = p.stored orelse return read(kind_, p.w, i);
            const x = kernels.value(@intFromEnum(t), p.w, @intCast(i));
            return if (p.scales == 0) x else x * floats(p.scales)[i / @as(usize, @intCast(p.scale_line))];
        }
    };

    /// out[row][column] = sum over k of x[row][k] * w[column][k], f32.
    pub fn multiply(self: *Device, p: Product) Error!void {
        const kind = p.kind orelse self.operand;
        const x_line = if (p.x_line == 0) p.inner else p.x_line;
        const w_line = if (p.w_line == 0) p.inner else p.w_line;
        const out_line = if (p.out_line == 0) p.columns else p.out_line;
        std.debug.assert(p.stored == null or (self.card == null and w_line == p.inner));
        if (p.stored) |t| if (kind == .f32 and x_line == p.inner) if (whole.wayOf(t, p.inner)) |way| {
            const mark = self.used;
            defer self.used = mark;
            const scratch = try self.take(whole.room(way, p.rows, p.inner));
            const job: whole.Product = .{ .way = way, .rows = @intCast(p.rows), .inputs = @intCast(p.inner), .outputs = @intCast(p.columns), .x = floats(p.x), .w = @ptrFromInt(p.w), .out = floats(p.out), .line = @intCast(out_line), .scratch = scratch };
            return job.run(self.pool);
        };
        if (self.card) |c| {
            if (c.blas) |*b| if (kind != .f32) {
                const from = now();
                try b.gemm(.t, .n, p.columns, p.rows, p.inner, p.w, w_line, p.x, x_line, p.out, out_line, kind);
                if (self.spent) |s| try self.after(c, from, &s.blas, &s.blas_calls);
                return;
            };
            if (kind != .f32 and p.inner % 16 == 0 and (x_line | w_line) % 8 == 0) {
                const a: Args = .{
                    .p = .{ p.x, p.w, p.out, 0, 0, 0 },
                    .n = .{ @intCast(p.inner), @intCast(p.columns), @intCast(p.rows), @intCast(x_line), @intCast(w_line), @intCast(out_line), self.together, 0, 0, 0 },
                };
                return self.tile(c, if (kind == .bf16) .multiply_brain else .multiply_half, tiles.Product.blocks(a), tiles.Product.sums(a), a);
            }
            // In parts, so that none keeps the card for seconds.
            const slow_rows = std.math.clamp((2 << 30) / (p.columns * p.inner), 1, 1 << 16);
            var row: u64 = 0;
            while (row < p.rows) : (row += slow_rows) {
                try self.run(.product, @min(slow_rows, p.rows - row) * p.columns, .{
                    .p = .{ p.x + row * x_line * width(kind), p.w, p.out + row * out_line * 4, 0, 0, 0 },
                    .n = .{ @intCast(p.inner), @intCast(p.columns), @intFromEnum(kind), @intCast(x_line), @intCast(w_line), @intCast(out_line), 0, 0, 0, 0 },
                });
                try c.wait();
            }
            return;
        }
        const Job = struct {
            isa: cpu.Isa,
            p: Product,
            kind: Type,
            x_line: u64,
            w_line: u64,
            out_line: u64,
            const rows_each = 480;
            pub fn run(j: *const @This(), part: usize) void {
                const panels = (j.p.columns + 15) / 16;
                const panel = part % panels;
                const first = part / panels * rows_each;
                const rows = @min(rows_each, j.p.rows - first);
                const column = panel * 16;
                const wide = @min(16, j.p.columns - column);
                var w: [512 * 16]f32 align(64) = undefined;
                var a: [24 * 512]f32 align(64) = undefined;
                var c: [24 * 16]f32 align(64) = undefined;
                for (0..rows) |r| @memset(floats(j.p.out)[(first + r) * j.out_line + column ..][0..wide], 0);
                var k: usize = 0;
                while (k < j.p.inner) : (k += 512) {
                    const depth = @min(512, j.p.inner - k);
                    if (wide < 16) @memset(&w, 0);
                    for (0..wide) |o| for (0..depth) |d| {
                        w[d * 16 + o] = j.p.weight(j.kind, (column + o) * j.w_line + k + d);
                    };
                    var r: usize = 0;
                    while (r < rows) : (r += 24) {
                        const some = @min(24, rows - r);
                        for (0..some) |t| for (0..depth) |d| {
                            a[t * 512 + d] = read(j.kind, j.p.x, (first + r + t) * j.x_line + k + d);
                        };
                        const out = floats(j.p.out) + (first + r) * j.out_line + column;
                        if (wide == 16) {
                            cpu.addProduct(j.isa, some, depth, &a, 512, &w, out, j.out_line);
                        } else {
                            @memset(&c, 0);
                            cpu.addProduct(j.isa, some, depth, &a, 512, &w, &c, 16);
                            for (0..some) |t| for (0..wide) |o| {
                                out[t * j.out_line + o] += c[t * 16 + o];
                            };
                        }
                    }
                }
            }
        };
        const job: Job = .{ .isa = self.isa, .p = p, .kind = kind, .x_line = x_line, .w_line = w_line, .out_line = out_line };
        self.pool.each((p.columns + 15) / 16 * ((p.rows + Job.rows_each - 1) / Job.rows_each), &job);
    }

    /// Attention on the card; see tiles.Attention. Heads whose lanes are no
    /// multiple of 128 can be had in f16 only.
    pub fn attend(self: *Device, args: Args, kind: Type) Error!void {
        if (args.n[2] % 128 != 0) {
            std.debug.assert(args.n[2] % 64 == 0 and kind == .f16);
            const Narrow = tiles.AttentionOf(64);
            return self.tile(self.card.?, .attend_half_64, Narrow.blocks(args), Narrow.sums(args), args);
        }
        return self.tile(self.card.?, if (kind == .bf16) .attend_brain else .attend_half, tiles.Attention.blocks(args), tiles.Attention.sums(args), args);
    }

    /// A convolution over f16 on the card; see tiles.Convolution.
    pub fn convolve(self: *Device, args: Args) Error!void {
        const v = tiles.Convolution.view(args);
        return self.tile(self.card.?, .convolve_half, tiles.Product.blocks(v), tiles.Product.sums(v), args);
    }

    /// out[row][column] = sum over k of x[k][row] * w[k][column], f32, on the
    /// processor; `columns` is a multiple of 16.
    pub fn multiplyDown(self: *Device, p: Product) Error!void {
        const kind = p.kind orelse self.operand;
        const x_line = if (p.x_line == 0) p.rows else p.x_line;
        const w_line = if (p.w_line == 0) p.columns else p.w_line;
        const out_line = if (p.out_line == 0) p.columns else p.out_line;
        const Job = struct {
            isa: cpu.Isa,
            p: Product,
            kind: Type,
            x_line: u64,
            w_line: u64,
            out_line: u64,
            pub fn run(j: *const @This(), part: usize) void {
                const first = part * 24;
                const rows = @min(24, j.p.rows - first);
                var a: [24 * 512]f32 align(64) = undefined;
                var v: [512 * 16]f32 align(64) = undefined;
                for (0..rows) |r| @memset(floats(j.p.out)[(first + r) * j.out_line ..][0..j.p.columns], 0);
                var k: usize = 0;
                while (k < j.p.inner) : (k += 512) {
                    const depth = @min(512, j.p.inner - k);
                    for (0..depth) |d| for (0..rows) |r| {
                        a[r * 512 + d] = read(j.kind, j.p.x, (k + d) * j.x_line + first + r);
                    };
                    var column: usize = 0;
                    while (column < j.p.columns) : (column += 16) {
                        for (0..depth) |d| for (0..16) |o| {
                            v[d * 16 + o] = read(j.kind, j.p.w, (k + d) * j.w_line + column + o);
                        };
                        cpu.addProduct(j.isa, rows, depth, &a, 512, &v, floats(j.p.out) + first * j.out_line + column, j.out_line);
                    }
                }
            }
        };
        const job: Job = .{ .isa = self.isa, .p = p, .kind = kind, .x_line = x_line, .w_line = w_line, .out_line = out_line };
        self.pool.each((p.rows + 23) / 24, &job);
    }

    /// Copies to the device. The bytes may change afterwards.
    pub fn put(self: *Device, to: u64, bytes: []const u8) Error!void {
        if (self.card) |c| {
            const from = now();
            defer self.copied += now() - from;
            return c.put(to, bytes);
        }
        @memcpy(@as([*]u8, @ptrFromInt(to))[0..bytes.len], bytes);
    }
    /// Copies back, after everything started before is done.
    pub fn get(self: *Device, bytes: []u8, from: u64) Error!void {
        if (self.card) |c| {
            const start = now();
            defer self.waited += now() - start;
            return c.get(bytes, from);
        }
        @memcpy(bytes, @as([*]const u8, @ptrFromInt(from))[0..bytes.len]);
    }
    /// Waits for the card, and stops when asked to.
    pub fn breathe(self: *Device) Error!void {
        if (self.card) |c| {
            const from = now();
            try c.wait();
            self.waited += now() - from;
        }
        if (self.stop.now()) return error.Cancelled;
    }
};

const kernel_count = std.enums.values(Kernel).len;
const tile_count = std.enums.values(kernels.Tile).len;

const builtin = @import("builtin");
const linux = std.os.linux;
const on_linux = builtin.os.tag == .linux;
extern "kernel32" fn QueryPerformanceCounter(*i64) callconv(.winapi) i32;
extern "kernel32" fn QueryPerformanceFrequency(*i64) callconv(.winapi) i32;
pub fn now() u64 {
    if (on_linux) {
        var ts: linux.timespec = undefined;
        _ = linux.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }
    var count: i64 = 0;
    var frequency: i64 = 1;
    _ = QueryPerformanceCounter(&count);
    _ = QueryPerformanceFrequency(&frequency);
    return @intCast(@divTrunc(@as(i128, count) * std.time.ns_per_s, frequency));
}

/// The parts of a mapped file that are about to be read, or are done with.
pub const Pages = struct {
    const Range = extern struct { start: *const anyopaque, bytes: usize };
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
    extern "kernel32" fn PrefetchVirtualMemory(*anyopaque, usize, [*]const Range, u32) callconv(.winapi) i32;
    extern "kernel32" fn VirtualUnlock(*const anyopaque, usize) callconv(.winapi) i32;

    /// Reads them from the disk in large pieces, many at a time.
    pub fn soon(bytes: []const u8) void {
        if (on_linux) {
            // It reads no more ahead for one call than the disk takes at once.
            const step = 512 << 10;
            const end = @intFromPtr(bytes.ptr) + bytes.len;
            var at = std.mem.alignBackward(usize, @intFromPtr(bytes.ptr), std.heap.pageSize());
            while (bytes.len != 0 and at < end) : (at += step) _ = linux.madvise(@ptrFromInt(at), @min(step, end - at), linux.MADV.WILLNEED);
            return;
        }
        if (bytes.len != 0) _ = PrefetchVirtualMemory(GetCurrentProcess(), 1, &.{.{ .start = bytes.ptr, .bytes = bytes.len }}, 0);
    }
    /// They no longer count as this program's memory; Windows keeps them as
    /// long as nobody needs the room.
    pub fn done(bytes: []const u8) void {
        // Linux: aged first. To drop them would empty those that are of no
        // file, and who calls this does not say.
        if (on_linux) {
            const page = std.heap.pageSize();
            const at = std.mem.alignForward(usize, @intFromPtr(bytes.ptr), page);
            const end = std.mem.alignBackward(usize, @intFromPtr(bytes.ptr) + bytes.len, page);
            if (at < end) _ = linux.madvise(@ptrFromInt(at), end - at, linux.MADV.COLD);
            return;
        }
        if (bytes.len != 0) _ = VirtualUnlock(bytes.ptr, bytes.len);
    }
};

/// The computer's main memory.
const Main = struct {
    const commit = 0x1000;
    const reserve = 0x2000;
    const decommit = 0x4000;
    const release = 0x8000;
    const writable = 4;
    const Win = struct {
        extern "kernel32" fn VirtualAlloc(?*anyopaque, usize, u32, u32) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn VirtualFree(*anyopaque, usize, u32) callconv(.winapi) i32;
    };
    /// Linux gives pages when they are first written: to reserve is all, and
    /// what is given back stays reserved and reads as zeros.
    fn VirtualAlloc(at: ?*anyopaque, bytes: usize, how: u32, rights: u32) ?*anyopaque {
        if (!on_linux) return Win.VirtualAlloc(at, bytes, how, rights);
        if (how == commit) return at;
        const rc = linux.mmap(null, bytes, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
        return if (linux.errno(rc) == .SUCCESS) @ptrFromInt(rc) else null;
    }
    fn giveBack(at: u64, bytes: u64) void {
        if (on_linux) {
            _ = linux.madvise(@ptrFromInt(at), @intCast(bytes), linux.MADV.DONTNEED);
        } else _ = Win.VirtualFree(@ptrFromInt(at), @intCast(bytes), decommit);
    }
    fn close(at: u64, bytes: u64) void {
        if (on_linux) {
            _ = linux.munmap(@ptrFromInt(at), @intCast(bytes));
        } else _ = Win.VirtualFree(@ptrFromInt(at), 0, release);
    }
    /// sysinfoapi.h, MEMORYSTATUSEX.
    const Status = extern struct { length: u32 = @sizeOf(Status), load: u32 = 0, total: u64 = 0, free: u64 = 0, rest: [5]u64 = @splat(0) };
    extern "kernel32" fn GlobalMemoryStatusEx(*Status) callconv(.winapi) i32;
    fn total() u64 {
        if (on_linux) {
            var info: linux.Sysinfo = undefined;
            return if (linux.errno(linux.sysinfo(&info)) == .SUCCESS) @as(u64, info.totalram) * info.mem_unit else 8 << 30;
        }
        var s: Status = .{};
        return if (GlobalMemoryStatusEx(&s) != 0) s.total else 8 << 30;
    }
};

test "a block that grows gives its memory back" {
    var pool: Pool = .{};
    var d: Device = try .reserving(&pool);
    defer d.close();
    const a = try d.take(100);
    floats(a)[0] = 3;
    const b = try d.take(40 << 20);
    floats(b)[(40 << 20) / 4 - 1] = 4;
    d.used = 256;
    d.rest();
    try std.testing.expect(d.backed == 4096 and floats(a)[0] == 3);
    // New memory is empty.
    const c = try d.take(40 << 20);
    try std.testing.expect(c == b and floats(c)[(40 << 20) / 4 - 1] == 0);
    try std.testing.expectError(error.OutOfMemory, d.take(d.size));
}

test "a stored matrix of any kind is multiplied without being unfolded" {
    const rows = 5;
    const inputs = 48;
    const outputs = 20;
    const S = struct {
        var pool: Pool = .{};
        var x: [rows * inputs]f32 = undefined;
        var w: [outputs * inputs]f32 = undefined;
        var half: [outputs * inputs]f16 = undefined;
        var small: [outputs * inputs]i8 = undefined;
        var scales: [outputs]f32 = undefined;
        var want: [rows * outputs]f32 = undefined;
        var got: [rows * outputs]f32 = undefined;
    };
    var random: std.Random.DefaultPrng = .init(8);
    for (&S.x) |*v| v.* = random.random().floatNorm(f32);
    for (&S.scales, 0..) |*s, i| s.* = 0.5 + @as(f32, @floatFromInt(i));
    for (&S.half, &S.small) |*h, *s| {
        h.* = @floatCast(random.random().floatNorm(f32));
        s.* = random.random().int(i8);
    }
    var d: Device = .{ .pool = &S.pool, .operand = .f32 };
    for ([_]Type{ .f16, .i8 }) |t| {
        for (&S.w, 0..) |*v, i| v.* = if (t == .f16) S.half[i] else @as(f32, @floatFromInt(S.small[i])) * S.scales[i / inputs];
        const p: Device.Product = .{ .rows = rows, .inner = inputs, .columns = outputs, .x = @intFromPtr(&S.x), .w = @intFromPtr(&S.w), .out = @intFromPtr(&S.want) };
        try d.multiply(p);
        var q = p;
        q.stored = t;
        q.w = if (t == .f16) @intFromPtr(&S.half) else @intFromPtr(&S.small);
        if (t == .i8) {
            q.scales = @intFromPtr(&S.scales);
            q.scale_line = inputs;
        }
        q.out = @intFromPtr(&S.got);
        try d.multiply(q);
        try std.testing.expectEqualSlices(f32, &S.want, &S.got);
    }
}

fn floats(address: u64) [*]f32 {
    return @ptrFromInt(address);
}
inline fn read(kind: Type, address: u64, i: usize) f32 {
    if (kind == .f32) return floats(address)[i];
    const x = @as([*]const u16, @ptrFromInt(address))[i];
    return if (kind == .bf16) @bitCast(@as(u32, x) << 16) else @as(f16, @bitCast(x));
}

// ── NVIDIA's driver ─────────────────────────────────────────────────────────

const Library = opaque {};
extern "kernel32" fn LoadLibraryExA([*:0]const u8, ?*anyopaque, u32) callconv(.winapi) ?*Library;
extern "kernel32" fn GetProcAddress(*Library, [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn GetEnvironmentVariableA([*:0]const u8, [*]u8, u32) callconv(.winapi) u32;

/// The driver's libraries, by their names on both systems. Linux has a loader
/// only in libc; where it looks, and where WSL has them.
fn openLibrary(comptime name: [:0]const u8, comptime linux_name: [:0]const u8) ?*Library {
    if (on_linux) {
        if (!builtin.link_libc) return null;
        for ([_][*:0]const u8{ linux_name, "/usr/lib/wsl/lib/" ++ linux_name }) |path| {
            if (std.c.dlopen(path, .{ .NOW = true })) |library| return @ptrCast(library);
        }
        return null;
    }
    const system_folder_only = 0x800;
    return LoadLibraryExA(name, null, system_folder_only);
}
fn functionOf(library: *Library, name: [*:0]const u8) ?*const anyopaque {
    if (!on_linux) return GetProcAddress(library, name);
    return if (builtin.link_libc) std.c.dlsym(library, name) else null;
}

/// NVIDIA's management library, which comes with the driver: how fast and how
/// hot the card is, for measurements.
pub const Gauge = struct {
    const Table = struct {
        nvmlInit_v2: *const fn () callconv(.c) c_int,
        nvmlDeviceGetHandleByIndex_v2: *const fn (u32, *?*anyopaque) callconv(.c) c_int,
        nvmlDeviceGetClockInfo: *const fn (?*anyopaque, c_int, *u32) callconv(.c) c_int,
        nvmlDeviceGetTemperature: *const fn (?*anyopaque, c_int, *u32) callconv(.c) c_int,
    };
    table: Table,
    device: ?*anyopaque = null,

    pub fn open() ?Gauge {
        var g: Gauge = .{ .table = undefined };
        if (!resolve(openLibrary("nvml.dll", "libnvidia-ml.so.1") orelse return null, &g.table)) return null;
        if (g.table.nvmlInit_v2() != 0 or g.table.nvmlDeviceGetHandleByIndex_v2(0, &g.device) != 0) return null;
        return g;
    }
    /// The shader clock in MHz.
    pub fn clock(g: *const Gauge) u32 {
        var x: u32 = 0;
        return if (g.table.nvmlDeviceGetClockInfo(g.device, 1, &x) == 0) x else 0;
    }
    pub fn heat(g: *const Gauge) u32 {
        var x: u32 = 0;
        return if (g.table.nvmlDeviceGetTemperature(g.device, 0, &x) == 0) x else 0;
    }
};

fn resolve(library: *Library, table: anytype) bool {
    const Table = @TypeOf(table.*);
    inline for (@typeInfo(Table).@"struct".field_names) |name| {
        @field(table, name) = @ptrCast(functionOf(library, name) orelse return false);
    }
    return true;
}

/// Names and types from cuda.h; the versions are what its macros choose.
const Driver = struct {
    cuInit: *const fn (u32) callconv(.c) c_int,
    cuDeviceGetCount: *const fn (*c_int) callconv(.c) c_int,
    cuDeviceGet: *const fn (*c_int, c_int) callconv(.c) c_int,
    cuDeviceGetName: *const fn ([*]u8, c_int, c_int) callconv(.c) c_int,
    cuDeviceGetAttribute: *const fn (*c_int, c_int, c_int) callconv(.c) c_int,
    cuDevicePrimaryCtxRetain: *const fn (*?*anyopaque, c_int) callconv(.c) c_int,
    cuDevicePrimaryCtxRelease_v2: *const fn (c_int) callconv(.c) c_int,
    cuDevicePrimaryCtxSetFlags_v2: *const fn (c_int, u32) callconv(.c) c_int,
    cuCtxSetCurrent: *const fn (?*anyopaque) callconv(.c) c_int,
    cuCtxSynchronize: *const fn () callconv(.c) c_int,
    cuMemGetInfo_v2: *const fn (*usize, *usize) callconv(.c) c_int,
    cuMemAlloc_v2: *const fn (*u64, usize) callconv(.c) c_int,
    cuMemFree_v2: *const fn (u64) callconv(.c) c_int,
    cuMemcpyHtoD_v2: *const fn (u64, *const anyopaque, usize) callconv(.c) c_int,
    cuMemcpyDtoH_v2: *const fn (*anyopaque, u64, usize) callconv(.c) c_int,
    cuModuleLoadDataEx: *const fn (*?*anyopaque, *const anyopaque, u32, [*]const c_int, [*]const ?*anyopaque) callconv(.c) c_int,
    cuModuleUnload: *const fn (?*anyopaque) callconv(.c) c_int,
    cuModuleGetFunction: *const fn (*?*anyopaque, ?*anyopaque, [*:0]const u8) callconv(.c) c_int,
    cuLaunchKernel: *const fn (?*anyopaque, u32, u32, u32, u32, u32, u32, u32, ?*anyopaque, [*]const ?*const anyopaque, ?*anyopaque) callconv(.c) c_int,
};
const out_of_memory = 2;
const attribute_major = 75;
const jit_error_log = 5;
const jit_error_log_bytes = 6;
const blocking_sync = 4;

pub const Card = struct {
    driver: Driver = undefined,
    device: c_int = 0,
    context: ?*anyopaque = null,
    module: ?*anyopaque = null,
    functions: [kernel_count]?*anyopaque = undefined,
    tile_functions: [tile_count]?*anyopaque = undefined,
    blas: ?Blas = null,
    /// The last call that failed, and what it said.
    call: []const u8 = "",
    code: c_int = 0,
    name_buf: [128]u8 = undefined,
    name: []const u8 = "",
    log: [4096]u8 = undefined,

    pub const OpenError = error{ NoDriver, NoCard, TooOld, Card, OutOfMemory };

    /// The first card, with the kernels ready. Needs nothing but the driver.
    pub fn open(self: *Card) OpenError!void {
        return self.openOne(0);
    }
    /// One of several, counted from 0 as the driver does. NoCard: there are
    /// not so many.
    pub fn openOne(self: *Card, which: u8) OpenError!void {
        self.* = .{};
        const library = openLibrary("nvcuda.dll", "libcuda.so.1") orelse return error.NoDriver;
        if (!resolve(library, &self.driver)) return error.NoDriver;
        const d = &self.driver;
        if (d.cuInit(0) != 0) return error.NoCard;
        var count: c_int = 0;
        if (d.cuDeviceGetCount(&count) != 0 or count <= which) return error.NoCard;
        try self.check("cuDeviceGet", d.cuDeviceGet(&self.device, which));
        try self.check("cuDeviceGetName", d.cuDeviceGetName(&self.name_buf, self.name_buf.len, self.device));
        self.name = std.mem.sliceTo(&self.name_buf, 0);
        var major: c_int = 0;
        try self.check("cuDeviceGetAttribute", d.cuDeviceGetAttribute(&major, attribute_major, self.device));
        if (major < 8) return error.TooOld;
        _ = d.cuDevicePrimaryCtxSetFlags_v2(self.device, blocking_sync);
        try self.check("cuDevicePrimaryCtxRetain", d.cuDevicePrimaryCtxRetain(&self.context, self.device));
        errdefer self.close();
        try self.check("cuCtxSetCurrent", d.cuCtxSetCurrent(self.context));
        self.log[0] = 0;
        const options = [_]c_int{ jit_error_log, jit_error_log_bytes };
        const values = [_]?*anyopaque{ &self.log, @ptrFromInt(self.log.len) };
        try self.check("cuModuleLoadDataEx", d.cuModuleLoadDataEx(&self.module, @embedFile("kernels.ptx"), options.len, &options, &values));
        inline for (comptime std.enums.values(Kernel), 0..) |k, i| {
            try self.check("cuModuleGetFunction", d.cuModuleGetFunction(&self.functions[i], self.module, "sbai_" ++ @tagName(k)));
        }
        inline for (comptime std.enums.values(kernels.Tile), 0..) |k, i| {
            try self.check("cuModuleGetFunction", d.cuModuleGetFunction(&self.tile_functions[i], self.module, "sbai_" ++ @tagName(k)));
        }
    }
    pub fn close(self: *Card) void {
        if (self.context == null) return;
        self.closeBlas();
        if (self.module) |m| _ = self.driver.cuModuleUnload(m);
        _ = self.driver.cuDevicePrimaryCtxRelease_v2(self.device);
        self.module = null;
        self.context = null;
    }
    pub fn closeBlas(self: *Card) void {
        if (self.blas) |*b| _ = b.table.cublasDestroy_v2(b.handle);
        self.blas = null;
    }
    pub fn trouble(self: *const Card, out: []u8) []const u8 {
        const log = std.mem.sliceTo(&self.log, 0);
        return std.fmt.bufPrint(out, "{s} gave {d} {s}", .{ self.call, self.code, if (std.mem.eql(u8, self.call, "cuModuleLoadDataEx")) log[0..@min(log.len, 1024)] else "" }) catch self.call;
    }

    fn check(self: *Card, call: []const u8, code: c_int) error{ Card, OutOfMemory }!void {
        if (code == 0) return;
        self.call = call;
        self.code = code;
        return if (code == out_of_memory) error.OutOfMemory else error.Card;
    }

    pub const Memory = struct { free: u64, total: u64 };
    pub fn memory(self: *Card) Error!Memory {
        var free: usize = 0;
        var total: usize = 0;
        try self.check("cuMemGetInfo", self.driver.cuMemGetInfo_v2(&free, &total));
        return .{ .free = free, .total = total };
    }
    fn take(self: *Card, bytes: u64) Error!u64 {
        var p: u64 = 0;
        try self.check("cuMemAlloc", self.driver.cuMemAlloc_v2(&p, bytes));
        return p;
    }
    fn give(self: *Card, p: u64) void {
        _ = self.driver.cuMemFree_v2(p);
    }
    fn put(self: *Card, to: u64, bytes: []const u8) Error!void {
        if (bytes.len != 0) try self.check("cuMemcpyHtoD", self.driver.cuMemcpyHtoD_v2(to, bytes.ptr, bytes.len));
    }
    fn get(self: *Card, bytes: []u8, from: u64) Error!void {
        if (bytes.len != 0) try self.check("cuMemcpyDtoH", self.driver.cuMemcpyDtoH_v2(bytes.ptr, from, bytes.len));
    }
    fn wait(self: *Card) Error!void {
        try self.check("cuCtxSynchronize", self.driver.cuCtxSynchronize());
    }
    fn launch(self: *Card, kernel: Kernel, items: u32, args: Args) Error!void {
        return self.start(@tagName(kernel), self.functions[@intFromEnum(kernel)], (items + kernels.block - 1) / kernels.block, kernels.block, items, args);
    }
    fn launchTile(self: *Card, which: kernels.Tile, blocks: u32, args: Args) Error!void {
        return self.start(@tagName(which), self.tile_functions[@intFromEnum(which)], blocks, tiles.threads, 0, args);
    }
    fn start(self: *Card, name: []const u8, function: ?*anyopaque, groups: u32, threads: u32, items: u32, args: Args) Error!void {
        var a = args;
        var n = items;
        var list: [19]?*const anyopaque = undefined;
        for (&a.p, list[0..6]) |*x, *l| l.* = x;
        for (&a.n, list[6..16]) |*x, *l| l.* = x;
        for (&a.f, list[16..18]) |*x, *l| l.* = x;
        list[18] = &n;
        try self.check(name, self.driver.cuLaunchKernel(function, groups, 1, 1, threads, 1, 1, 0, null, &list, null));
    }
};

/// NVIDIA's matrix products, to compare ours with. The engine never opens it.
pub const Blas = struct {
    card: *Card,
    table: Table,
    handle: ?*anyopaque,

    const Table = struct {
        cublasCreate_v2: *const fn (*?*anyopaque) callconv(.c) c_int,
        cublasDestroy_v2: *const fn (?*anyopaque) callconv(.c) c_int,
        cublasGemmEx: *const fn (?*anyopaque, Turn, Turn, c_int, c_int, c_int, *const f32, u64, c_int, c_int, u64, c_int, c_int, *const f32, u64, c_int, c_int, c_int, c_int) callconv(.c) c_int,
    };
    const Turn = enum(c_int) { n = 0, t = 1 };
    // library_types.h, cublas_api.h
    const real32 = 0;
    const real16 = 2;
    const brain16 = 14;
    const compute32 = 68;
    const any_algorithm = -1;

    pub fn open(card: *Card) ?Blas {
        if (on_linux) return fromLibrary(card, openLibrary("", "libcublas.so.13") orelse openLibrary("", "libcublas.so.12") orelse return null);
        // Its own folder is searched for the library's other half.
        const with_its_folder = 0x100 | 0x1000;
        const names = [_][]const u8{ "cublas64_13.dll", "cublas64_12.dll" };
        var path: [1024]u8 = undefined;
        var folder: [512]u8 = undefined;
        const n = GetEnvironmentVariableA("CUDA_PATH", &folder, folder.len);
        const known = [_][]const u8{
            if (n > 0 and n < folder.len) folder[0..n] else "",
            "C:\\Program Files\\NVIDIA GPU Computing Toolkit\\CUDA\\v13.4",
            "C:\\Program Files\\NVIDIA GPU Computing Toolkit\\CUDA\\v13.3",
            "C:\\Program Files\\NVIDIA GPU Computing Toolkit\\CUDA\\v13.2",
            "C:\\Program Files\\NVIDIA GPU Computing Toolkit\\CUDA\\v13.1",
            "C:\\Program Files\\NVIDIA GPU Computing Toolkit\\CUDA\\v13.0",
            "C:\\Program Files\\NVIDIA GPU Computing Toolkit\\CUDA\\v12.9",
            "C:\\Program Files\\NVIDIA GPU Computing Toolkit\\CUDA\\v12.8",
        };
        for (known) |root| if (root.len != 0) for ([_][]const u8{ "bin\\x64", "bin" }) |sub| for (names) |name| {
            const full = std.fmt.bufPrintSentinel(&path, "{s}\\{s}\\{s}", .{ root, sub, name }, 0) catch continue;
            if (fromLibrary(card, LoadLibraryExA(full, null, with_its_folder) orelse continue)) |b| return b;
        };
        // Beside this program.
        for (names) |name| {
            const own = std.fmt.bufPrintSentinel(&path, "{s}", .{name}, 0) catch continue;
            if (fromLibrary(card, LoadLibraryExA(own, null, 0x200) orelse continue)) |b| return b;
        }
        return null;
    }
    fn fromLibrary(card: *Card, library: *Library) ?Blas {
        var b: Blas = .{ .card = card, .table = undefined, .handle = null };
        if (!resolve(library, &b.table)) return null;
        if (b.table.cublasCreate_v2(&b.handle) != 0) return null;
        return b;
    }

    /// By columns, as cuBLAS counts: c[m, n] = a . b, over `k`.
    fn gemm(self: *Blas, turn_a: Turn, turn_b: Turn, m: u64, n: u64, k: u64, a: u64, a_line: u64, b: u64, b_line: u64, c: u64, c_line: u64, kind: Type) Error!void {
        const one: f32 = 1;
        const zero: f32 = 0;
        const t: c_int = switch (kind) {
            .f32 => real32,
            .f16 => real16,
            .bf16 => brain16,
            else => unreachable,
        };
        const code = self.table.cublasGemmEx(self.handle, turn_a, turn_b, @intCast(m), @intCast(n), @intCast(k), &one, a, t, @intCast(a_line), b, t, @intCast(b_line), &zero, c, real32, @intCast(c_line), compute32, any_algorithm);
        if (code == 0) return;
        self.card.call = "cublasGemmEx";
        self.card.code = code;
        // CUBLAS_STATUS_ALLOC_FAILED
        return if (code == 3) error.OutOfMemory else error.Card;
    }
};

test "both ends of a block that grows can be written" {
    if (builtin.os.tag != .windows and !on_linux) return error.SkipZigTest;
    var pool: Pool = .{};
    var d = try Device.reserving(&pool);
    defer d.close();
    _ = try d.take(1000);
    const used = d.used;
    const bytes = 40 << 20;
    const f = try d.free(bytes);
    try std.testing.expect(f.high - f.low >= bytes and f.high <= d.base + d.size);
    for ([_]u64{ f.low, f.high - 4 }) |at| floats(at)[0] = 1;
    try std.testing.expectEqual(used, d.used);
    // What was not taken goes back, and can be had again.
    d.rest();
    try std.testing.expect(d.backed < f.high - d.base);
    const again = try d.free(bytes);
    floats(again.high - 4)[0] = 2;
    try std.testing.expectError(error.OutOfMemory, d.free(d.size));
}
