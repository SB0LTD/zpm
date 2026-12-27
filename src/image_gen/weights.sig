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
    /// f32 with which the values are multiplied, one for each `line` of them;
    /// "": none.
    scales: []const u8 = "",
    line: u64 = 0,

    /// Numbers `from..from + out.len`, on this processor.
    pub fn read(self: *const Tensor, from: u64, out: []f32) void {
        for (out, 0..) |*x, i| x.* = self.scaleOf(from + i) * kernels.value(@intFromEnum(self.kind), @intFromPtr(self.bytes.ptr), @intCast(from + i));
    }
    fn scaleOf(self: *const Tensor, i: u64) f32 {
        return if (self.scales.len == 0) 1 else @bitCast(std.mem.readInt(u32, self.scales[@intCast(i / self.line * 4)..][0..4], .little));
    }
    /// Bytes as it is stored, with its scales behind.
    pub fn stored(self: *const Tensor) u64 {
        return std.mem.alignForward(u64, self.bytes.len, 256) + std.mem.alignForward(u64, self.scales.len, 256);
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
            /// Words that were never learned are rows of nothing.
            words: bool,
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
                    if (empty == 64 and !j.words) return j.broken.store(true, .monotonic);
                }
            }
        };
        var broken: std.atomic.Value(bool) = .init(false);
        const job: Job = .{
            .t = self,
            .broken = &broken,
            .words = std.mem.endsWith(u8, name, "token_embedding.weight"),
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
        for (0..self.scales.len / 4) |i| {
            const x: f32 = @bitCast(std.mem.readInt(u32, self.scales[i * 4 ..][0..4], .little));
            if (!std.math.isFinite(x)) return wrong("{s} has broken scales", .{name});
        }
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
        if (self.kind == .i8 and x.len % 32 == 0 and x.len != 0 and (self.scales.len == 0 or from / self.line == (from + x.len - 1) / self.line)) {
            const Line = @Vector(32, f32);
            var at: usize = 0;
            while (at < x.len) : (at += 32) {
                const whole: @Vector(32, i8) = @bitCast(self.bytes[@intCast(from + at)..][0..32].*);
                sum += @reduce(.Add, @as(Line, @floatFromInt(whole)) * @as(Line, x[at..][0..32].*));
            }
            return sum * self.scaleOf(from);
        }
        for (x, 0..) |v, i| sum += v * self.scaleOf(from + i) * kernels.value(@intFromEnum(self.kind), @intFromPtr(self.bytes.ptr), @intCast(from + i));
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

        /// As `tensor`, and also of 8 bits a value: whole numbers with a scale
        /// for each output, or FP8 with one scale for all or none. The scales
        /// of "x.weight" are "x.weight_scale" or "x.scale_weight".
        pub fn any(self: *const Self, name: []const u8, shape: []const u64) Error!Tensor {
            const end = "weight";
            const t = self.index.view(name) orelse return wrong("{s} is not in the file", .{name});
            const kind: Type = switch (t.info.dtype) {
                .i8 => .i8,
                .f8_e4m3 => .f8,
                .f8_e5m2 => return refuse("its FP8 numbers are of the kind E5M2. Take a file with E4M3 or INT8", name),
                .u8 => return refuse("its numbers are packed in a way this engine does not read, such as INT4 or NVFP4. Take a file with INT8 or FP8 (E4M3)", name),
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
                if (std.mem.indexOf(u8, note.data, "\"int8_tensorwise\"") == null and std.mem.indexOf(u8, note.data, "\"float8_e4m3fn\"") == null) return refuse("its numbers are packed in a way this engine does not know. Take a file with plain INT8 or FP8 (E4M3)", name);
            }
            const s = self.index.view(try full.of("{s}weight_scale", .{stem})) orelse self.index.view(try full.of("{s}scale_weight", .{stem})) orelse
                return if (kind == .i8) wrong("{s} has no scales", .{name}) else out;
            if (s.info.dtype != .f32 or @intFromPtr(s.data.ptr) % 4 != 0 or values == 0) return wrong("the scales of {s} are of kind {t}", .{ name, s.info.dtype });
            if (s.info.size != 1 and (s.info.size != shape[0] or s.info.shape[0] != shape[0])) return wrong("{s} has {d} scales for {any}", .{ name, s.info.size, shape });
            out.scales = s.data;
            out.line = values / s.info.size;
            return out;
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

/// The picture model of Z-Image in any of its files: a GGUF, or safetensors
/// with the names of its makers, those with a word before, or those of
/// diffusers.
pub const Model = struct {
    gguf: Gguf = .{},
    other: SafetensorsOf(1200) = .{},
    names: enum { gguf, own, diffusers } = .gguf,

    /// The file stays where it is as long as this is used.
    pub fn open(self: *Model, bytes: []const u8) Error!void {
        if (bytes.len < 4 or std.mem.eql(u8, bytes[0..4], "GGUF")) {
            self.names = .gguf;
            return self.gguf.open(bytes);
        }
        try self.other.open(bytes);
        self.other.strip("model.diffusion_model.");
        self.names = if (self.other.index.find("layers.0.attention.to_q.weight") != null) .diffusers else .own;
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
