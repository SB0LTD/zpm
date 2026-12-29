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
/// Why a file that is whole can not be used, for the user; "" if it is damaged
/// or another model.
pub var reason: []const u8 = "";
pub fn refuse(comptime why: []const u8, name: []const u8) Error {
    const err = wrong("{s}: " ++ why, .{name});
    reason = why;
    return err;
}
pub fn wrong(comptime fmt: []const u8, args: anytype) Error {
    reason = "";
    misfit = std.fmt.bufPrint(&misfit_buf, fmt, args) catch "a tensor with a long name";
    return error.WrongModel;
}

pub const Tensor = struct {
    bytes: []const u8 = "",
    kind: Type = .f32,
    values: u64 = 0,
    /// With which the values are multiplied, one for each `line` of them, as
    /// `beside` says; "": none.
    scales: []const u8 = "",
    line: u64 = 0,
    beside: kernels.Beside = .plain,
    /// Two more rows that belong to the scales; see kernels.Beside.
    second: []const u8 = "",
    third: []const u8 = "",
    /// Values in a row, where the scales' order asks for it.
    row: u64 = 0,
    /// For all values; and what is added to a nested scale.
    factor: f32 = 1,
    offset: f32 = 0,

    /// Where its bytes are.
    pub const Where = struct { bytes: u64, scales: u64 = 0, second: u64 = 0, third: u64 = 0 };
    pub fn here(self: *const Tensor) Where {
        const S = struct {
            fn of(x: []const u8) u64 {
                return if (x.len == 0) 0 else @intFromPtr(x.ptr);
            }
        };
        return .{ .bytes = @intFromPtr(self.bytes.ptr), .scales = S.of(self.scales), .second = S.of(self.second), .third = S.of(self.third) };
    }
    /// After `send` put it at `to`: one behind the other.
    pub fn there(self: *const Tensor, to: u64) Where {
        var out: Where = .{ .bytes = to };
        var next = to + std.mem.alignForward(u64, self.bytes.len, 256);
        for ([_][]const u8{ self.scales, self.second, self.third }, [_]*u64{ &out.scales, &out.second, &out.third }) |x, address| if (x.len != 0) {
            address.* = next;
            next += std.mem.alignForward(u64, x.len, 256);
        };
        return out;
    }
    pub fn send(self: *const Tensor, d: *Device, to: u64) device.Error!void {
        const at = self.there(to);
        try d.put(to, self.bytes);
        for ([_][]const u8{ self.scales, self.second, self.third }, [_]u64{ at.scales, at.second, at.third }) |x, address| if (x.len != 0) try d.put(address, x);
    }
    /// What kernels.unpack is told to write the values from `first` on.
    pub fn unpacking(self: *const Tensor, at: Where, to: u64, kind: Type, first: u64) kernels.Args {
        return .{
            .p = .{ at.bytes, to, at.scales, at.second, at.third, 0 },
            .n = .{ @intFromEnum(self.kind), @intFromEnum(kind), @intCast(self.line), @intFromEnum(self.beside), @intCast(self.row), @intCast(first), @intCast(self.values / 2), 0, 0, 0 },
            .f = .{ self.factor, self.offset },
        };
    }

    /// Numbers `from..from + out.len`, on this processor.
    pub fn read(self: *const Tensor, from: u64, out: []f32) void {
        const args = self.unpacking(self.here(), 0, .f32, from);
        for (out, 0..) |*x, i| x.* = kernels.scaledValue(args, @intCast(i));
    }
    /// Bytes as it is stored, with its scales behind.
    pub fn stored(self: *const Tensor) u64 {
        var sum: u64 = 0;
        for ([_][]const u8{ self.bytes, self.scales, self.second, self.third }) |x| sum += std.mem.alignForward(u64, x.len, 256);
        return sum;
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
            /// Words that were never learned are rows of nothing, and so is
            /// what lies outside the bands of a filter for sound.
            sparse: bool,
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
                    } else if (device.halves(j.t.kind)) {
                        // All of their patterns are numbers.
                        nothing = std.mem.allEqual(u8, at, 0);
                    } else for (0..j.line / device.width(j.t.kind)) |k| {
                        const x = kernels.value(@intFromEnum(j.t.kind), @intFromPtr(at.ptr), @intCast(k));
                        if (!std.math.isFinite(x)) return j.broken.store(true, .monotonic);
                        nothing = nothing and x == 0;
                    }
                    empty = if (nothing) empty + 1 else 0;
                    if (empty == 64 and !j.sparse) return j.broken.store(true, .monotonic);
                }
            }
        };
        var broken: std.atomic.Value(bool) = .init(false);
        const job: Job = .{
            .t = self,
            .broken = &broken,
            .sparse = std.mem.endsWith(u8, name, "token_embedding.weight") or std.mem.endsWith(u8, name, ".mel_scale.fb"),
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
        if (!std.math.isFinite(self.factor) or !std.math.isFinite(self.offset)) return wrong("{s} has a broken scale", .{name});
        for ([_][]const u8{ if (self.beside == .plain) self.scales else "", self.second, self.third }) |some| for (0..some.len / 4) |i| {
            const x: f32 = @bitCast(std.mem.readInt(u32, some[i * 4 ..][0..4], .little));
            if (!std.math.isFinite(x)) return wrong("{s} has broken scales", .{name});
        };
        if (self.beside == .small or self.beside == .powers) for (self.scales) |x| {
            if (x == 0xff or (self.beside == .small and x & 0x7f == 0x7f)) return wrong("{s} has broken scales", .{name});
        };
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
        if (self.kind == .i8 and self.beside == .plain and x.len % 32 == 0 and x.len != 0 and (self.scales.len == 0 or from / self.line == (from + x.len - 1) / self.line)) {
            const Line = @Vector(32, f32);
            var at: usize = 0;
            while (at < x.len) : (at += 32) {
                const whole: @Vector(32, i8) = @bitCast(self.bytes[@intCast(from + at)..][0..32].*);
                sum += @reduce(.Add, @as(Line, @floatFromInt(whole)) * @as(Line, x[at..][0..32].*));
            }
            var scale: f32 = self.factor;
            if (self.scales.len != 0) scale *= @bitCast(std.mem.readInt(u32, self.scales[@intCast(from / self.line * 4)..][0..4], .little));
            return sum * scale;
        }
        const args = self.unpacking(self.here(), 0, .f32, from);
        for (x, 0..) |v, i| sum += v * kernels.scaledValue(args, @intCast(i));
        return sum;
    }
};

/// The name of a tensor, put together from parts.
pub const Name = struct {
    buf: [160]u8 = undefined,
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
        /// The tensors of another open file whose names begin so, without that
        /// beginning. That file's bytes stay as long as this is used.
        pub fn openPart(self: *Self, whole: *const safetensors.Index, beginning: []const u8) Error!void {
            var n: usize = 0;
            for (whole.tensors) |t| if (std.mem.startsWith(u8, t.name, beginning)) {
                if (n == capacity) return wrong("{s} has more than {d} tensors", .{ beginning, capacity });
                self.storage[n] = t;
                self.storage[n].name = t.name[beginning.len..];
                n += 1;
            };
            self.index = .{ .file = whole.file, .tensors = self.storage[0..n] };
        }
        /// Looks through all numbers for damage; see Tensor.check.
        pub fn check(self: *const Self, pool: anytype) Error!void {
            for (self.index.tensors) |*t| {
                const one = try self.tensor(t.name, @as([]const usize, t.shape[0..t.n_dims]));
                try one.check(pool, t.name);
            }
        }
        /// Takes a beginning off all names that have it.
        pub fn strip(self: *Self, beginning: []const u8) void {
            for (self.storage[0..self.index.tensors.len]) |*t| {
                if (std.mem.startsWith(u8, t.name, beginning)) t.name = t.name[beginning.len..];
            }
        }
        pub fn has(self: *const Self, beginning: []const u8) bool {
            return for (self.index.tensors) |*t| {
                if (std.mem.startsWith(u8, t.name, beginning)) break true;
            } else false;
        }

        /// As `tensor`, and also of 8 and 4 bits a value, as these programs
        /// write them:
        ///   ComfyUI     INT8 with a scale for each output; FP8 (E4M3 or E5M2)
        ///               with scales or none; NVFP4 and MXFP8 with those of
        ///               cuBLAS. "x.weight_scale" or "x.scale_weight"
        ///   bitsandbytes    NF4, with scales in f32 or in 8 bits
        ///   quanto      INT4 in groups, "x.weight._data._data"
        ///   torchao     FP8, "x._weight_qdata"
        pub fn any(self: *const Self, name: []const u8, shape: []const u64) Error!Tensor {
            const end = "weight";
            const t = self.index.view(name) orelse return self.others(name, shape);
            const kind: Type = switch (t.info.dtype) {
                .i8 => .i8,
                .f8_e4m3 => .f8,
                .f8_e5m2 => .f8_wide,
                .u8 => return self.packed_(name, t.data, shape),
                else => return self.tensor(name, shape),
            };
            if (t.info.n_dims != shape.len) return wrong("{s} has {d} dimensions, wanted {any}", .{ name, t.info.n_dims, shape });
            var values: u64 = 1;
            for (shape, t.info.shape[0..shape.len]) |a, b| {
                if (a != b) return wrong("{s} has the shape {any}, wanted {any}", .{ name, t.info.shape[0..shape.len], shape });
                values *= a;
            }
            var out: Tensor = .{ .bytes = t.data, .kind = kind, .values = values };
            if (!std.mem.endsWith(u8, name, end)) return if (kind == .i8) wrong("{s} has no scales", .{name}) else out;
            const stem = name[0 .. name.len - end.len];
            var full: Name = .{};
            // ComfyUI's note on how it was packed.
            if (self.index.view(try full.of("{s}comfy_quant", .{stem}))) |note| {
                if (isTrue(note.data, "\"convrot\"")) return refuse("its matrices are turned (\"convrot\"), and this engine does not turn what goes into them. Take a file with plain INT8", name);
                if (std.mem.indexOf(u8, note.data, "\"int8_tensorwise\"") == null and std.mem.indexOf(u8, note.data, "\"float8_e") == null and std.mem.indexOf(u8, note.data, "\"mxfp8\"") == null) return refuse("its numbers are packed in a way this engine does not know. Take a file with INT8, FP8 or NVFP4", name);
            }
            const s = self.index.view(try full.of("{s}weight_scale", .{stem})) orelse self.index.view(try full.of("{s}scale_weight", .{stem})) orelse
                return if (kind == .i8) wrong("{s} has no scales", .{name}) else out;
            if (kind == .f8 and s.info.dtype == .u8) {
                if (shape.len != 2) return wrong("{s} has {d} dimensions and tiles", .{ name, shape.len });
                return tiles(name, out, s.data, .powers, 32, shape);
            }
            if (s.info.dtype != .f32 or @intFromPtr(s.data.ptr) % 4 != 0 or values == 0) return wrong("the scales of {s} are of kind {t}", .{ name, s.info.dtype });
            if (s.info.size != 1 and (s.info.size != shape[0] or s.info.shape[0] != shape[0])) return wrong("{s} has {d} scales for {any}", .{ name, s.info.size, shape });
            out.scales = s.data;
            out.line = values / s.info.size;
            return out;
        }
        /// A row of f32 that belongs to `name`.
        fn floats(self: *const Self, comptime fmt: []const u8, stem: []const u8, count: u64) Error![]const u8 {
            var room: Name = .{};
            const name = try room.of(fmt, .{stem});
            const t = self.index.view(name) orelse return wrong("{s} is not in the file", .{name});
            if (t.info.dtype != .f32 or t.info.size != count or @intFromPtr(t.data.ptr) % 4 != 0) return wrong("{s} has {d} values of kind {t}, wanted {d}", .{ name, t.info.size, t.info.dtype, count });
            return t.data;
        }
        /// Scales in cuBLAS' order; see kernels.tiled.
        fn tiles(name: []const u8, plain: Tensor, scales: []const u8, beside: kernels.Beside, group: u64, shape: []const u64) Error!Tensor {
            const groups = std.mem.alignForward(u64, shape[1] / group, 4);
            if (shape[1] % group != 0 or scales.len != std.mem.alignForward(u64, shape[0], 128) * groups) return wrong("{s} has {d} scales for {any}", .{ name, scales.len, shape });
            var out = plain;
            out.scales = scales;
            out.beside = beside;
            out.line = group;
            out.row = shape[1];
            return out;
        }
        /// Numbers of 4 bits, two to a byte, under their own name.
        fn packed_(self: *const Self, name: []const u8, bytes: []const u8, shape: []const u64) Error!Tensor {
            const no = "its numbers are packed in a way this engine does not know. Take a file with INT8, FP8 or NVFP4";
            const end = ".weight";
            if (shape.len != 2 or !std.mem.endsWith(u8, name, end)) return refuse(no, name);
            const stem = name[0 .. name.len - end.len];
            const values = shape[0] * shape[1];
            if (values % 2 != 0 or bytes.len != values / 2) return refuse(no, name);
            var full: Name = .{};
            if (self.index.view(try full.of("{s}.weight_scale_2", .{stem}))) |all| {
                const s = self.index.view(try full.of("{s}.weight_scale", .{stem})) orelse return wrong("{s} has no scales", .{name});
                if (all.info.dtype != .f32 or all.info.size != 1 or s.info.dtype.bytes() != 1) return wrong("the scales of {s} are of kind {t}", .{ name, s.info.dtype });
                return tiles(name, .{ .bytes = bytes, .kind = .f4, .values = values, .factor = @bitCast(std.mem.readInt(u32, all.data[0..4], .little)) }, s.data, .small, 16, shape);
            }
            const note = self.index.view(try full.of("{s}.weight.quant_state.bitsandbytes__nf4", .{stem})) orelse return refuse(no, name);
            const steps = try self.floats("{s}.weight.quant_map", stem, 16);
            for (kernels.normal_steps, 0..) |x, i| {
                if (!(@abs(x - @as(f32, @bitCast(std.mem.readInt(u32, steps[i * 4 ..][0..4], .little)))) < 1e-6)) return refuse(no, name);
            }
            const group = numberIn(note.data, "\"blocksize\"") orelse return refuse(no, name);
            if (group < 1 or group > 1 << 20 or group != @trunc(group)) return refuse(no, name);
            const line: u64 = @intFromFloat(group);
            const groups = std.math.divCeil(u64, values, line) catch unreachable;
            var out: Tensor = .{ .bytes = bytes, .kind = .nf4, .values = values, .line = line };
            const s = self.index.view(try full.of("{s}.weight.absmax", .{stem})) orelse return wrong("{s} has no scales", .{name});
            if (s.info.size != groups) return wrong("{s} has {d} scales for {any}", .{ name, s.info.size, shape });
            if (s.info.dtype == .u8) {
                if ((numberIn(note.data, "\"nested_blocksize\"") orelse 0) != 256) return refuse(no, name);
                out.beside = .nested;
                out.scales = s.data;
                out.second = try self.floats("{s}.weight.nested_quant_map", stem, 256);
                out.third = try self.floats("{s}.weight.nested_absmax", stem, std.math.divCeil(u64, groups, 256) catch unreachable);
                out.offset = @floatCast(numberIn(note.data, "\"nested_offset\"") orelse return refuse(no, name));
            } else out.scales = try self.floats("{s}.weight.absmax", stem, groups);
            return out;
        }
        /// Those whose makers put more behind the name.
        fn others(self: *const Self, name: []const u8, shape: []const u64) Error!Tensor {
            const end = ".weight";
            if (shape.len != 2 or !std.mem.endsWith(u8, name, end)) return wrong("{s} is not in the file", .{name});
            const stem = name[0 .. name.len - end.len];
            const values = shape[0] * shape[1];
            var full: Name = .{};
            if (self.index.view(try full.of("{s}._weight_qdata", .{stem}))) |t| {
                if (t.info.dtype != .f8_e4m3) return refuse("its numbers are packed in a way this engine does not know. Take a file with INT8, FP8 or NVFP4", name);
                if (t.data.len != values or t.info.n_dims != 2 or t.info.shape[0] != shape[0]) return wrong("{s} has the shape {any}, wanted {any}", .{ name, t.info.shape[0..t.info.n_dims], shape });
                return .{ .bytes = t.data, .kind = .f8, .values = values, .scales = try self.floats("{s}._weight_scale", stem, shape[0]), .line = shape[1] };
            }
            const t = self.index.view(try full.of("{s}.weight._data._data", .{stem})) orelse return wrong("{s} is not in the file", .{name});
            const s = self.index.view(try full.of("{s}.weight._scale", .{stem})) orelse return wrong("{s} has no scales", .{name});
            if (t.info.dtype != .u8 or values % 2 != 0 or t.data.len != values / 2 or s.info.size == 0 or values % s.info.size != 0) return refuse("its numbers are packed in a way this engine does not know. Take a file with INT8, FP8 or NVFP4", name);
            return .{
                .bytes = t.data,
                .kind = .u4_halves,
                .values = values,
                .line = values / s.info.size,
                .scales = try self.floats("{s}.weight._scale", stem, s.info.size),
                .second = try self.floats("{s}.weight._shift", stem, s.info.size),
            };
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

/// Whether a small piece of JSON says true to `key`.
fn isTrue(json: []const u8, key: []const u8) bool {
    const at = std.mem.indexOf(u8, json, key) orelse return false;
    return std.mem.startsWith(u8, std.mem.trimStart(u8, json[at + key.len ..], " :\t\r\n"), "true");
}

/// The number that a small piece of JSON gives `key`.
fn numberIn(json: []const u8, key: []const u8) ?f64 {
    const at = std.mem.indexOf(u8, json, key) orelse return null;
    const rest = std.mem.trimStart(u8, json[at + key.len ..], " :\t\r\n");
    const end = std.mem.indexOfAny(u8, rest, ",} \t\r\n") orelse rest.len;
    const x = std.fmt.parseFloat(f64, rest[0..end]) catch return null;
    return if (std.math.isFinite(x)) x else null;
}

/// The picture model of Z-Image in any of its files: a GGUF, or safetensors
/// with the names of its makers, those with a word before, or those of
/// diffusers.
pub const Model = struct {
    gguf: Gguf = .{},
    other: SafetensorsOf(2400) = .{},
    names: enum { gguf, own, diffusers } = .gguf,

    /// The file stays where it is as long as this is used.
    pub fn open(self: *Model, bytes: []const u8) Error!void {
        if (bytes.len < 4 or std.mem.eql(u8, bytes[0..4], "GGUF")) {
            self.names = .gguf;
            return self.gguf.open(bytes);
        }
        try self.other.open(bytes);
        self.other.strip("model.diffusion_model.");
        self.names = if (self.other.has("layers.0.attention.to_q.")) .diffusers else .own;
    }
    /// By the makers' name.
    pub fn tensor(self: *const Model, name: []const u8, shape: []const u64) Error!Tensor {
        var room: Name = .{};
        return switch (self.names) {
            .gguf => self.gguf.tensor(name, shape),
            .own => self.other.any(name, shape),
            .diffusers => self.other.any(try theirs(name, &room), shape),
        };
    }
    fn theirs(name: []const u8, room: *Name) Error![]const u8 {
        for ([_][2][]const u8{ .{ "x_embedder.", "all_x_embedder.2-1." }, .{ "final_layer.", "all_final_layer.2-1." } }) |x| {
            if (std.mem.startsWith(u8, name, x[0])) return room.of("{s}{s}", .{ x[1], name[x[0].len..] });
        }
        for ([_][2][]const u8{ .{ ".attention.out.", ".attention.to_out.0." }, .{ ".attention.q_norm.", ".attention.norm_q." }, .{ ".attention.k_norm.", ".attention.norm_k." } }) |x| {
            if (std.mem.indexOf(u8, name, x[0])) |at| return room.of("{s}{s}{s}", .{ name[0..at], x[1], name[at + x[0].len ..] });
        }
        return name;
    }
};

test "8 bits a value, with scales" {
    const t = std.testing;
    const S = struct {
        var bytes: [2048]u8 align(8) = undefined;
        var file: Safetensors = .{};
        fn open(comptime header: []const u8, parts: []const []const u8) !void {
            // Blanks, so that the numbers lie well.
            const long = comptime std.mem.alignForward(usize, header.len, 8);
            @memset(&bytes, ' ');
            std.mem.writeInt(u64, bytes[0..8], long, .little);
            @memcpy(bytes[8..][0..header.len], header);
            var at: usize = 8 + long;
            for (parts) |p| {
                @memcpy(bytes[at..][0..p.len], p);
                at += p.len;
            }
            try file.open(bytes[0..at]);
        }
    };
    const scales = [2]f32{ 0.5, 0.25 };
    const rows = [6]i8{ 1, -2, 127, 4, -128, 0 };
    const first: []const u8 = std.mem.sliceAsBytes(&scales);
    const second: []const u8 = std.mem.sliceAsBytes(&rows);
    const head = "\"a.weight_scale\":{\"dtype\":\"F32\",\"shape\":[2,1],\"data_offsets\":[0,8]},\"a.weight\":{\"dtype\":\"I8\",\"shape\":[2,3],\"data_offsets\":[8,14]}";
    try S.open("{" ++ head ++ "}", &.{ first, second });
    const a = try S.file.any("a.weight", &.{ 2, 3 });
    var out: [6]f32 = undefined;
    a.read(0, &out);
    try t.expectEqualSlices(f32, &.{ 0.5, -1, 63.5, 1, -32, 0 }, &out);
    // Over the end of a row.
    try t.expectEqual(@as(f32, 98), a.dot(2, &.{ 2, 3, 1 }));
    try t.expectError(error.WrongModel, S.file.any("a.weight", &.{ 3, 2 }));
    // Those that know nothing of scales do not get them.
    try t.expectError(error.WrongModel, S.file.tensor("a.weight", &.{ 2, 3 }));

    const turned = "{\"format\": \"int8_tensorwise\", \"convrot\": true}";
    try S.open("{" ++ head ++ ",\"a.comfy_quant\":{\"dtype\":\"U8\",\"shape\":[46],\"data_offsets\":[14,60]}}", &.{ first, second, turned });
    try t.expectError(error.WrongModel, S.file.any("a.weight", &.{ 2, 3 }));
    try t.expect(std.mem.indexOf(u8, reason, "convrot") != null);
    const straight = "{\"format\": \"int8_tensorwise\"}" ++ " " ** 17;
    try S.open("{" ++ head ++ ",\"a.comfy_quant\":{\"dtype\":\"U8\",\"shape\":[46],\"data_offsets\":[14,60]}}", &.{ first, second, straight });
    _ = try S.file.any("a.weight", &.{ 2, 3 });
    // Without its scales INT8 says nothing.
    try S.open("{\"a.weight\":{\"dtype\":\"I8\",\"shape\":[2,3],\"data_offsets\":[0,6]}}", &.{second});
    try t.expectError(error.WrongModel, S.file.any("a.weight", &.{ 2, 3 }));
    // FP8: 1, -1.875, the largest, the smallest, and one scale for all.
    const small = [_]u8{ 0x38, 0xbf, 0x7e, 0x01 };
    try S.open("{\"a.scale_weight\":{\"dtype\":\"F32\",\"shape\":[1],\"data_offsets\":[0,4]},\"a.weight\":{\"dtype\":\"F8_E4M3\",\"shape\":[2,2],\"data_offsets\":[4,8]}}", &.{ first[0..4], &small });
    (try S.file.any("a.weight", &.{ 2, 2 })).read(0, out[0..4]);
    try t.expectEqualSlices(f32, &.{ 0.5, -0.9375, 224, 0.0009765625 }, out[0..4]);
    try S.open("{\"a.weight\":{\"dtype\":\"F8_E4M3\",\"shape\":[2,2],\"data_offsets\":[0,4]}}", &.{&small});
    (try S.file.any("a.weight", &.{ 2, 2 })).read(0, out[0..4]);
    try t.expectEqualSlices(f32, &.{ 1, -1.875, 448, 0.001953125 }, out[0..4]);
}

test "4 bits a value, and FP8 with its other scales" {
    const t = std.testing;
    const S = struct {
        var bytes: [64 << 10]u8 align(8) = undefined;
        var head: [2048]u8 = undefined;
        var file: Safetensors = .{};
        const One = struct { name: []const u8, kind: []const u8, shape: []const u8, data: []const u8 };
        fn open(all: []const One) !void {
            var n: usize = 0;
            var end: usize = 0;
            for (all, 0..) |one, i| {
                n += (try std.fmt.bufPrint(head[n..], "{s}\"{s}\":{{\"dtype\":\"{s}\",\"shape\":[{s}],\"data_offsets\":[{d},{d}]}}", .{ if (i == 0) "{" else ",", one.name, one.kind, one.shape, end, end + one.data.len })).len;
                end += one.data.len;
            }
            head[n] = '}';
            n += 1;
            const long = std.mem.alignForward(usize, n, 8);
            @memset(&bytes, ' ');
            std.mem.writeInt(u64, bytes[0..8], long, .little);
            @memcpy(bytes[8..][0..n], head[0..n]);
            var at: usize = 8 + long;
            for (all) |one| {
                @memcpy(bytes[at..][0..one.data.len], one.data);
                at += one.data.len;
            }
            try file.open(bytes[0..at]);
        }
    };
    // NVFP4: two rows of 80, 5 scales each; the fifth is in the second tile.
    var fours: [80]u8 = @splat(0x24);
    fours[0] = 0x9f;
    var scales: [128 * 8]u8 = @splat(0x38);
    scales[0] = 0x40;
    scales[16 + 1] = 0x30;
    scales[512 + 16] = 0x48;
    const half = [1]f32{0.5};
    try S.open(&.{
        .{ .name = "a.weight_scale_2", .kind = "F32", .shape = "", .data = std.mem.sliceAsBytes(&half) },
        .{ .name = "a.weight_scale", .kind = "U8", .shape = "128,8", .data = &scales },
        .{ .name = "a.weight", .kind = "U8", .shape = "2,40", .data = &fours },
    });
    const a = try S.file.any("a.weight", &.{ 2, 80 });
    var out: [160]f32 = undefined;
    a.read(0, &out);
    // The first number of a byte is the high one.
    try t.expectEqualSlices(f32, &.{ -0.5, -6, 1, 2 }, out[0..4]);
    try t.expectEqualSlices(f32, &.{ 0.5, 1 }, out[16..18]);
    try t.expectEqualSlices(f32, &.{ 0.25, 0.5 }, out[80 + 16 ..][0..2]);
    try t.expectEqualSlices(f32, &.{ 2, 4 }, out[80 + 64 ..][0..2]);
    try t.expectEqual(@as(f32, 5), a.dot(80 + 63, &.{ 1, 0, 1 }));
    try t.expectEqual(@as(u64, 256 + 1024), a.stored());

    // MXFP8: powers of two.
    var eights: [2 * 32]u8 = @splat(0x38);
    var powers: [128 * 4]u8 = @splat(127);
    powers[16] = 129;
    try S.open(&.{
        .{ .name = "a.weight_scale", .kind = "U8", .shape = "128,4", .data = &powers },
        .{ .name = "a.weight", .kind = "F8_E4M3", .shape = "2,32", .data = &eights },
    });
    (try S.file.any("a.weight", &.{ 2, 32 })).read(31, out[0..2]);
    try t.expectEqualSlices(f32, &.{ 1, 4 }, out[0..2]);

    // E5M2: 1, -1.5, the smallest.
    try S.open(&.{.{ .name = "a.weight", .kind = "F8_E5M2", .shape = "1,3", .data = &.{ 0x3c, 0xbe, 0x01 } }});
    (try S.file.any("a.weight", &.{ 1, 3 })).read(0, out[0..3]);
    try t.expectEqualSlices(f32, &.{ 1, -1.5, 0.0000152587890625 }, out[0..3]);

    // NF4 with scales of 8 bits, over the end of a row.
    var map: [256]f32 = undefined;
    for (&map, 0..) |*x, i| x.* = @floatFromInt(i);
    const nested = [1]f32{0.5};
    var steps = kernels.normal_steps;
    const note = "{\"quant_type\": \"nf4\", \"blocksize\": 64, \"nested_blocksize\": 256, \"nested_offset\": 0.25}";
    var normal: [64]u8 = @splat(0x0f);
    normal[32] = 0xf7;
    for (0..2) |round| {
        try S.open(&.{
            .{ .name = "a.weight.quant_map", .kind = "F32", .shape = "16", .data = std.mem.sliceAsBytes(&steps) },
            .{ .name = "a.weight.nested_quant_map", .kind = "F32", .shape = "256", .data = std.mem.sliceAsBytes(&map) },
            .{ .name = "a.weight.nested_absmax", .kind = "F32", .shape = "1", .data = std.mem.sliceAsBytes(&nested) },
            .{ .name = "a.weight.absmax", .kind = "U8", .shape = "2", .data = &.{ 4, 10 } },
            .{ .name = "a.weight.quant_state.bitsandbytes__nf4", .kind = "U8", .shape = std.fmt.comptimePrint("{d}", .{note.len}), .data = note },
            .{ .name = "a.weight", .kind = "U8", .shape = "64,1", .data = &normal },
        });
        if (round == 1) break;
        (try S.file.any("a.weight", &.{ 4, 32 })).read(62, out[0..4]);
        try t.expectEqualSlices(f32, &.{ -2.25, 2.25, 5.25, 0 }, out[0..4]);
        steps[3] = 0;
    }
    // Other steps are another format.
    try t.expectError(error.WrongModel, S.file.any("a.weight", &.{ 4, 32 }));

    // quanto: the second half of the numbers is in the high parts.
    const by = [2]f32{ 0.5, 2 };
    const shift = [2]f32{ 1, 0 };
    const whole = [_]u8{ 0x21, 0x43, 0x65, 0x87 };
    try S.open(&.{
        .{ .name = "a.weight._scale", .kind = "F32", .shape = "2,1", .data = std.mem.sliceAsBytes(&by) },
        .{ .name = "a.weight._shift", .kind = "F32", .shape = "2,1", .data = std.mem.sliceAsBytes(&shift) },
        .{ .name = "a.weight._data._data", .kind = "U8", .shape = "1,4", .data = &whole },
    });
    (try S.file.any("a.weight", &.{ 2, 4 })).read(0, out[0..8]);
    try t.expectEqualSlices(f32, &.{ -0.5, 0.5, 1.5, 2.5, 4, 8, 12, 16 }, out[0..8]);

    // torchao's names.
    try S.open(&.{
        .{ .name = "a._weight_scale", .kind = "F32", .shape = "2,1", .data = std.mem.sliceAsBytes(&by) },
        .{ .name = "a._weight_qdata", .kind = "F8_E4M3", .shape = "2,2", .data = &.{ 0x38, 0x40, 0x38, 0xb8 } },
    });
    (try S.file.any("a.weight", &.{ 2, 2 })).read(0, out[0..4]);
    try t.expectEqualSlices(f32, &.{ 0.5, 1, 2, -2 }, out[0..4]);
    // Packed in a way nobody described.
    try S.open(&.{.{ .name = "a.weight", .kind = "U8", .shape = "1,4", .data = &whole }});
    try t.expectError(error.WrongModel, S.file.any("a.weight", &.{ 2, 4 }));
    try t.expect(reason.len != 0);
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
