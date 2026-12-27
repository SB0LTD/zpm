//! Matrices and rows of numbers as they lie in a model's file, and on the
//! device.
const std = @import("std");
const gguf = @import("gguf");
const safetensors = @import("safetensors");
const device = @import("device.sig");
const kernels = @import("kernels.sig");
const Device = device.Device;
const Type = device.Type;

pub const Error = error{
    /// The file is not the model it should be, or is damaged.
    WrongModel,
};

/// The file that is being read, for a word to the user.
pub var file_name: []const u8 = "";

/// What did not fit when `error.WrongModel` came from here, for the log.
var misfit_buf: [256]u8 = undefined;
pub var misfit: []const u8 = "";
pub fn wrong(comptime fmt: []const u8, args: anytype) Error {
    misfit = std.fmt.bufPrint(&misfit_buf, fmt, args) catch "a tensor with a long name";
    return error.WrongModel;
}

pub const Tensor = struct {
    bytes: []const u8 = "",
    kind: Type = .f32,
    values: u64 = 0,

    /// Numbers `from..from + out.len`, on this processor.
    pub fn read(self: *const Tensor, from: u64, out: []f32) void {
        for (out, 0..) |*x, i| x.* = kernels.value(@intFromEnum(self.kind), @intFromPtr(self.bytes.ptr), @intCast(from + i));
    }

    /// Looks for the marks of a broken download or disk: numbers that are
    /// none, factors out of all proportion, long stretches of nothing. A
    /// single changed bit goes unseen.
    pub fn check(self: *const Tensor, pool: anytype, name: []const u8) Error!void {
        const Job = struct {
            t: *const Tensor,
            line: usize,
            factor: ?usize,
            broken: *std.atomic.Value(bool),
            const each = 4096;
            pub fn run(j: *const @This(), part: usize) void {
                const all = j.t.bytes.len / j.line;
                var empty: usize = 0;
                for (part * each..@min(all, (part + 1) * each)) |i| {
                    const at = j.t.bytes[i * j.line ..][0..j.line];
                    var nothing = true;
                    if (j.factor) |f| {
                        const x: f16 = @bitCast(std.mem.readInt(u16, at[f..][0..2], .little));
                        if (!(@abs(x) < 1)) return j.broken.store(true, .monotonic);
                        nothing = x == 0;
                    } else for (0..j.line / device.width(j.t.kind)) |k| {
                        const x = kernels.value(@intFromEnum(j.t.kind), @intFromPtr(at.ptr), @intCast(k));
                        if (!std.math.isFinite(x)) return j.broken.store(true, .monotonic);
                        nothing = nothing and x == 0;
                    }
                    empty = if (nothing) empty + 1 else 0;
                    if (empty == 64) return j.broken.store(true, .monotonic);
                }
            }
        };
        var broken: std.atomic.Value(bool) = .init(false);
        const job: Job = .{
            .t = self,
            .broken = &broken,
            .line = switch (self.kind) {
                .q8_0 => 34,
                .q6_k => 210,
                else => @min(self.bytes.len, 256),
            },
            .factor = switch (self.kind) {
                .q8_0 => 0,
                .q6_k => 208,
                else => null,
            },
        };
        if (self.bytes.len == 0) return;
        pool.each((self.bytes.len / job.line + Job.each - 1) / Job.each, &job);
        if (broken.load(.monotonic)) return wrong("{s} holds broken numbers", .{name});
    }

    /// The sum of the numbers from `from` on, each times one of `x`.
    pub fn dot(self: *const Tensor, from: u64, x: []const f32) f32 {
        var sum: f32 = 0;
        if (self.kind == .q8_0 and from % 32 == 0 and x.len % 32 == 0) {
            const Line = @Vector(32, f32);
            var at: usize = 0;
            while (at < x.len) : (at += 32) {
                const block = self.bytes[@intCast((from + at) / 32 * 34)..][0..34];
                const scale: f32 = @as(f16, @bitCast(std.mem.readInt(u16, block[0..2], .little)));
                const whole: @Vector(32, i8) = @bitCast(block[2..34].*);
                sum += scale * @reduce(.Add, @as(Line, @floatFromInt(whole)) * @as(Line, x[at..][0..32].*));
            }
            return sum;
        }
        for (x, 0..) |v, i| sum += v * kernels.value(@intFromEnum(self.kind), @intFromPtr(self.bytes.ptr), @intCast(from + i));
        return sum;
    }
};

/// The name of a tensor, put together from parts.
pub const Name = struct {
    buf: [96]u8 = undefined,
    pub fn of(self: *Name, comptime fmt: []const u8, args: anytype) Error![]const u8 {
        return std.fmt.bufPrint(&self.buf, fmt, args) catch error.WrongModel;
    }
};

/// A GGUF file in memory.
pub const Gguf = struct {
    pub const capacity = 512;
    index: gguf.Index(capacity) = .{},
    bytes: []const u8 = "",

    fn readAt(context: *const anyopaque, offset: u64, to: []u8) bool {
        const self: *const Gguf = @ptrCast(@alignCast(context));
        if (offset > self.bytes.len or to.len > self.bytes.len - offset) return false;
        @memcpy(to, self.bytes[@intCast(offset)..][0..to.len]);
        return true;
    }
    pub fn source(self: *const Gguf) gguf.Source {
        return .{ .context = self, .size = self.bytes.len, .read_at = &readAt };
    }
    /// The file stays where it is as long as this is used.
    pub fn open(self: *Gguf, bytes: []const u8) Error!void {
        self.bytes = bytes;
        gguf.parse(capacity, self.source(), &self.index) catch |err| return wrong("the header: {t}", .{err});
    }
    /// Looks through all matrices for damage; see Tensor.check.
    pub fn check(self: *const Gguf, pool: anytype) Error!void {
        for (self.index.tensors[0..self.index.tensor_count]) |*t| {
            var shape: [4]u64 = undefined;
            const n: usize = t.dimension_count;
            for (0..n) |i| shape[i] = t.dimensions[n - 1 - i];
            const one = try self.tensor(t.nameSlice(), shape[0..n]);
            try one.check(pool, t.nameSlice());
            device.Pages.done(one.bytes);
        }
    }
    /// `shape` with the longest run of numbers last, as in the model's code.
    pub fn tensor(self: *const Gguf, name: []const u8, shape: []const u64) Error!Tensor {
        const t = self.index.find(name) orelse return wrong("{s} is not in the file", .{name});
        var values: u64 = 1;
        for (shape, 0..) |s, i| {
            const back = shape.len - 1 - i;
            if ((if (back < t.dimension_count) t.dimensions[back] else 1) != s) return wrong("{s} has the shape {any} (longest run first), wanted {any}", .{ name, t.dimensions[0..t.dimension_count], shape });
            values *= s;
        }
        for (shape.len..4) |i| if (i < t.dimension_count and t.dimensions[i] != 1) return wrong("{s} has more dimensions than {any}", .{ name, shape });
        const kind: Type = switch (t.ggml_type) {
            0 => .f32,
            1 => .f16,
            8 => .q8_0,
            14 => .q6_k,
            30 => .bf16,
            else => return wrong("{s} is of kind {d}, which is not known here", .{ name, t.ggml_type }),
        };
        const bytes = device.storedBytes(kind, values);
        if (t.byte_size != bytes or t.file_offset > self.bytes.len or bytes > self.bytes.len - t.file_offset) return wrong("{s} lies outside the file", .{name});
        return .{ .bytes = self.bytes[@intCast(t.file_offset)..][0..@intCast(bytes)], .kind = kind, .values = values };
    }
};

/// A safetensors file in memory.
pub const Safetensors = SafetensorsOf(320);
/// With room for so many tensors.
pub fn SafetensorsOf(comptime capacity: usize) type {
    return struct {
        const Self = @This();
        storage: [capacity]safetensors.TensorInfo = undefined,
        index: safetensors.Index = undefined,

        pub fn open(self: *Self, bytes: []const u8) Error!void {
            self.index = safetensors.Index.parse(bytes, &self.storage) catch |err| return wrong("the header: {t}", .{err});
        }
        /// Looks through all numbers for damage; see Tensor.check.
        pub fn check(self: *const Self, pool: anytype) Error!void {
            for (self.index.tensors) |*t| {
                const one = try self.tensor(t.name, @as([]const usize, t.shape[0..t.n_dims]));
                try one.check(pool, t.name);
            }
        }
        pub fn tensor(self: *const Self, name: []const u8, shape: []const u64) Error!Tensor {
            const t = self.index.view(name) orelse return wrong("{s} is not in the file", .{name});
            if (t.info.n_dims != shape.len or @intFromPtr(t.data.ptr) % t.info.dtype.bytes() != 0) return wrong("{s} has {d} dimensions, wanted {any}", .{ name, t.info.n_dims, shape });
            var values: u64 = 1;
            for (shape, t.info.shape[0..shape.len]) |a, b| {
                if (a != b) return wrong("{s} has the shape {any}, wanted {any}", .{ name, t.info.shape[0..shape.len], shape });
                values *= a;
            }
            return .{ .bytes = t.data, .values = values, .kind = switch (t.info.dtype) {
                .f32 => .f32,
                .f16 => .f16,
                .bf16 => .bf16,
                else => return wrong("{s} is of kind {t}, which is not known here", .{ name, t.info.dtype }),
            } };
        }
    };
}

test "damage is seen" {
    const One = struct {
        pub fn each(_: @This(), parts: usize, job: anytype) void {
            for (0..parts) |i| job.run(i);
        }
    };
    var bytes: [100 * 210]u8 align(16) = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i * 7);
    for (0..100) |i| std.mem.writeInt(u16, bytes[i * 210 + 208 ..][0..2], @bitCast(@as(f16, 1e-4)), .little);
    const t: Tensor = .{ .bytes = &bytes, .kind = .q6_k, .values = 100 * 256 };
    try t.check(One{}, "x");
    const good = bytes;
    @memset(bytes[20 * 210 ..][0 .. 70 * 210], 0);
    try std.testing.expectError(error.WrongModel, t.check(One{}, "x"));
    bytes = good;
    bytes[50 * 210 + 209] = 0x7c;
    try std.testing.expectError(error.WrongModel, t.check(One{}, "x"));
    var floats: [300]f32 = @splat(0);
    const f: Tensor = .{ .bytes = std.mem.sliceAsBytes(&floats), .values = 300 };
    try f.check(One{}, "x");
    floats[40] = std.math.nan(f32);
    try std.testing.expectError(error.WrongModel, f.check(One{}, "x"));
}
