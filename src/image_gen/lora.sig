//! Small changes to the transformer's matrices from LoRA files: to each
//! matrix up . down is added, times a strength. The parts stay beside the
//! matrices and are added each time a matrix is unpacked, so that files and
//! strengths change without reading the model again.
//!
//! Names as the usual trainers write them: lora_A and lora_B, or lora_down
//! and lora_up with an alpha, with points or underscores between the parts.
//! Without an alpha the file's own settings may name one: lora_facts.sig.
const std = @import("std");
const safetensors = @import("safetensors");
const device = @import("device.sig");
const weights = @import("weights.sig");
const Facts = @import("lora_facts.sig").Facts;
const kernels = @import("kernels.sig");
const nn = @import("nn.sig");
const Device = device.Device;

pub const max_files = 8;
pub const max_rank = 512;
const refiners = 2;
const main_layers = 30;
pub const blocks = 2 * refiners + main_layers;
const width = 3840;
const hidden = 10240;

pub const Error = nn.Error || error{
    /// No LoRA, or its parts fit no matrix of this model.
    NotForThis,
    /// A kind that is not worked out as up . down.
    OtherKind,
    /// A part is missing, or holds numbers that are none.
    Damaged,
};

/// What a part changes. `turn` is worked out on the processor.
const Place = enum {
    q,
    k,
    v,
    qkv,
    out,
    w1,
    w2,
    w3,
    turn,

    fn outputs(p: Place) u64 {
        return switch (p) {
            .q, .k, .v, .out, .w2 => width,
            .qkv => 3 * width,
            .w1, .w3 => hidden,
            .turn => 4 * width,
        };
    }
    fn inputs(p: Place) u64 {
        return switch (p) {
            .w2 => hidden,
            .turn => 256,
            else => width,
        };
    }
    /// Which of a block's matrices, in the transformer's order.
    fn matrix(p: Place) usize {
        return switch (p) {
            .q, .k, .v, .qkv => 0,
            .out => 1,
            .w1 => 2,
            .w2 => 3,
            .w3 => 4,
            .turn => unreachable,
        };
    }
    fn first(p: Place) u64 {
        return switch (p) {
            .k => width,
            .v => 2 * width,
            else => 0,
        };
    }
};
const places = std.enums.values(Place).len;

const Part = struct {
    down: ?weights.Tensor = null,
    up: ?weights.Tensor = null,
    rank: u32 = 0,
    up_rank: u32 = 0,
    alpha: ?f32 = null,
    /// Over the rank's root.
    root: bool = false,
    /// Its name in the file, without the end.
    stem: []const u8 = "",

    fn scale(p: *const Part) f32 {
        const rank: f32 = @floatFromInt(p.rank);
        return if (p.alpha) |a| a / if (p.root) @sqrt(rank) else rank else 1;
    }
    /// The products read lines of a multiple of 16.
    fn line(p: *const Part) u64 {
        return std.mem.alignForward(u64, p.rank, 16);
    }
};

pub const File = struct {
    parts: [blocks][places]Part = @splat(@splat(.{})),
    /// Tensors for something this engine does not change.
    others: u32 = 0,
    all: u32 = 0,
    used: u32 = 0,
    facts: Facts = .{},

    var storage: [2048]safetensors.TensorInfo = undefined;

    /// The bytes stay as long as this is used. `beside`: see `Facts.read`.
    pub fn open(self: *File, bytes: []const u8, beside: []const u8) Error!void {
        self.* = .{};
        const index = safetensors.Index.parse(bytes, &storage) catch |err| return if (err == error.CapacityExceeded) error.OtherKind else error.Damaged;
        self.facts = try .read(index.file.headerJson(), beside);
        self.all = @intCast(index.tensors.len);
        for (index.tensors) |info| {
            const t = index.view(info.name) orelse return error.Damaged;
            const at = split(info.name) orelse {
                for ([_][]const u8{ "lokr", "hada", "dora", "magnitude_vector", "oft_", ".diff" }) |kind_name| if (std.mem.indexOf(u8, info.name, kind_name) != null) return error.OtherKind;
                self.others += 1;
                continue;
            };
            const to = target(at.stem) orelse {
                self.others += 1;
                continue;
            };
            const kind: device.Type = switch (info.dtype) {
                .f32 => .f32,
                .f16 => .f16,
                .bf16 => .bf16,
                else => return error.OtherKind,
            };
            if (@intFromPtr(t.data.ptr) % info.dtype.bytes() != 0) return error.Damaged;
            const part = &self.parts[to.block][@intFromEnum(to.place)];
            const tensor: weights.Tensor = .{ .bytes = t.data, .kind = kind, .values = info.size };
            if (at.what == .alpha) {
                if (info.size != 1) return error.Damaged;
                var x: [1]f32 = undefined;
                tensor.read(0, &x);
                if (!std.math.isFinite(x[0])) return error.Damaged;
                part.alpha = x[0];
                continue;
            }
            if (info.n_dims != 2) return error.OtherKind;
            const long = if (at.what == .down) info.shape[1] else info.shape[0];
            const rank = if (at.what == .down) info.shape[0] else info.shape[1];
            if (long != if (at.what == .down) to.place.inputs() else to.place.outputs()) return error.NotForThis;
            if (rank == 0 or rank > max_rank) return error.OtherKind;
            part.stem = at.stem;
            if (at.what == .down) {
                part.down = tensor;
                part.rank = @intCast(rank);
            } else {
                part.up = tensor;
                part.up_rank = @intCast(rank);
            }
        }
        for (&self.parts) |*block| {
            for (block) |*p| {
                if ((p.down == null) != (p.up == null) or p.rank != p.up_rank) return error.Damaged;
                if (p.down == null or p.alpha != null) continue;
                p.alpha = try self.facts.of(p.stem);
                p.root = self.facts.root;
            }
            // Some files hold the same change twice, for two programs.
            if (block[@intFromEnum(Place.qkv)].down != null) for ([_]Place{ .q, .k, .v }) |x| {
                block[@intFromEnum(x)] = .{};
            };
            for (block) |*p| self.used += @intFromBool(p.down != null);
        }
        if (self.used == 0) return error.NotForThis;
    }

    fn bytesOn(self: *const File, d: *const Device) u64 {
        var sum: u64 = 0;
        for (&self.parts) |*block| for (block, 0..) |*p, i| {
            const place: Place = @enumFromInt(i);
            if (p.down == null or place == .turn) continue;
            for ([_]u64{ place.inputs(), place.outputs() }) |n| sum += std.mem.alignForward(u64, n * p.line() * device.width(d.operand), 256);
        };
        return sum;
    }
};

pub const What = enum { down, up, alpha };
pub fn split(name: []const u8) ?struct { stem: []const u8, what: What } {
    const ends = [_]struct { []const u8, What }{
        .{ ".lora_A.weight", .down },         .{ ".lora_B.weight", .up },
        .{ ".lora_A.default.weight", .down }, .{ ".lora_B.default.weight", .up },
        .{ ".lora_down.weight", .down },      .{ ".lora_up.weight", .up },
        .{ ".lora.down.weight", .down },      .{ ".lora.up.weight", .up },
        .{ ".alpha", .alpha },
    };
    for (ends) |e| if (std.mem.endsWith(u8, name, e[0])) return .{ .stem = name[0 .. name.len - e[0].len], .what = e[1] };
    return null;
}

/// `stem` with points or underscores.
fn target(stem: []const u8) ?struct { block: usize, place: Place } {
    var buf: [128]u8 = undefined;
    if (stem.len > buf.len) return null;
    var s = buf[0..stem.len];
    for (s, stem) |*c, x| c.* = if (x == '.') '_' else x;
    for ([_][]const u8{ "base_model_model_", "model_", "lora_unet_", "lora_transformer_", "diffusion_model_", "transformer_" }) |p| {
        if (std.mem.startsWith(u8, s, p)) s = s[p.len..];
    }
    const groups = [_]struct { []const u8, usize, usize }{ .{ "noise_refiner_", 0, refiners }, .{ "context_refiner_", refiners, refiners }, .{ "layers_", 2 * refiners, main_layers } };
    const block = for (groups) |g| {
        if (!std.mem.startsWith(u8, s, g[0])) continue;
        s = s[g[0].len..];
        const end = std.mem.indexOfScalar(u8, s, '_') orelse return null;
        const n = std.fmt.parseInt(usize, s[0..end], 10) catch return null;
        if (n >= g[2]) return null;
        s = s[end + 1 ..];
        break g[1] + n;
    } else return null;
    const names = [_]struct { []const u8, Place }{
        .{ "attention_to_q", .q },      .{ "attention_to_k", .k },     .{ "attention_to_v", .v },
        .{ "attention_qkv", .qkv },     .{ "attention_out", .out },    .{ "attention_to_out_0", .out },
        .{ "feed_forward_w1", .w1 },    .{ "feed_forward_w2", .w2 },   .{ "feed_forward_w3", .w3 },
        .{ "adaLN_modulation_0", .turn }, .{ "adaLN_modulation_1", .turn },
    };
    for (names) |n| if (std.mem.eql(u8, n[0], s)) {
        // The prompt's own layers know no time.
        if (n[1] == .turn and block >= refiners and block < 2 * refiners) return null;
        return .{ .block = block, .place = n[1] };
    };
    return null;
}

/// The files in use, on the device.
pub const Set = struct {
    files: [max_files]File = undefined,
    strengths: [max_files]f32 = undefined,
    count: usize = 0,
    parts: [max_files * blocks * (places - 1)]nn.Added = undefined,
    part_count: usize = 0,

    pub fn bytesOn(self: *const Set, d: *const Device) u64 {
        var sum: u64 = 0;
        for (self.files[0..self.count]) |*f| sum += f.bytesOn(d);
        return sum;
    }

    /// Puts all parts on the device from `at` on.
    pub fn place(self: *Set, d: *Device, start: u64, bad: *usize) Error!void {
        var at = start;
        self.part_count = 0;
        for (0..blocks) |b| for (0..places) |i| {
            const where: Place = @enumFromInt(i);
            for (self.files[0..self.count], self.strengths[0..self.count], 0..) |*f, strength, n| {
                bad.* = n;
                const p = &f.parts[b][i];
                if (p.down == null) continue;
                if (where == .turn) {
                    for ([_]*const weights.Tensor{ &p.down.?, &p.up.? }) |t| if (!sound(t)) return error.Damaged;
                    continue;
                }
                const line = p.line();
                const down = at;
                at += try send(d, at, &p.down.?, where.inputs(), p.rank, line, true, 1);
                const up = at;
                at += try send(d, at, &p.up.?, where.outputs(), p.rank, line, false, strength * p.scale());
                self.parts[self.part_count] = .{ .block = b, .matrix = where.matrix(), .first = where.first(), .outputs = where.outputs(), .line = line, .down = down, .up = up };
                self.part_count += 1;
            }
            try d.breathe();
        };
    }
    /// They were put down in the order of blocks and matrices.
    pub fn of(self: *const Set, block: usize, matrix: usize) []const nn.Added {
        var from: usize = 0;
        while (from < self.part_count and !(self.parts[from].block == block and self.parts[from].matrix == matrix)) from += 1;
        var end = from;
        while (end < self.part_count and self.parts[end].block == block and self.parts[end].matrix == matrix) end += 1;
        return self.parts[from..end];
    }

    /// What the files add to a block's reaction to the time: in[256].
    pub fn turn(self: *const Set, block: usize, in: *const [256]f32, out: *[4 * width]f32) void {
        for (self.files[0..self.count], self.strengths[0..self.count]) |*f, strength| {
            const p = &f.parts[block][@intFromEnum(Place.turn)];
            const down = &(p.down orelse continue);
            var middle: [max_rank]f32 = undefined;
            const m = middle[0..p.rank];
            for (m, 0..) |*x, i| x.* = down.dot(i * 256, in) * strength * p.scale();
            for (out, 0..) |*y, o| y.* += p.up.?.dot(o * p.rank, m);
        }
    }
};

pub fn sound(t: *const weights.Tensor) bool {
    var some: [256]f32 = undefined;
    var at: u64 = 0;
    while (at < t.values) : (at += some.len) {
        const part = some[0..@intCast(@min(some.len, t.values - at))];
        t.read(at, part);
        for (part) |x| if (!std.math.isFinite(x)) return false;
    }
    return true;
}

var staging: [3 * width * max_rank * 4]u8 align(64) = undefined;

/// A part as lines of `line` numbers, one for each output or input.
pub fn send(d: *Device, to: u64, t: *const weights.Tensor, count: u64, rank: u64, line: u64, comptime across: bool, scale: f32) Error!u64 {
    const bytes = count * line * device.width(d.operand);
    if (bytes > staging.len) return error.OutOfMemory;
    const Job = struct {
        t: *const weights.Tensor,
        kind: u32,
        count: u64,
        rank: u64,
        line: u64,
        scale: f32,
        bad: *std.atomic.Value(bool),
        const each = 128;
        pub fn run(j: *const @This(), n: usize) void {
            for (n * each..@min(j.count, (n + 1) * each)) |i| for (0..j.line) |r| {
                const x = if (r >= j.rank) 0 else kernels.value(@intFromEnum(j.t.kind), @intFromPtr(j.t.bytes.ptr), @intCast(if (across) r * j.count + i else i * j.rank + r));
                if (!std.math.isFinite(x)) j.bad.store(true, .monotonic);
                kernels.store(j.kind, @intFromPtr(&staging), @intCast(i * j.line + r), x * j.scale);
            };
        }
    };
    var bad: std.atomic.Value(bool) = .init(false);
    d.pool.each(@intCast((count + Job.each - 1) / Job.each), &Job{ .t = t, .kind = nn.number(d.operand), .count = count, .rank = rank, .line = line, .scale = scale, .bad = &bad });
    if (bad.load(.monotonic)) return error.Damaged;
    try d.put(to, staging[0..@intCast(bytes)]);
    return std.mem.alignForward(u64, bytes, 256);
}

test "names of all usual forms" {
    const Case = struct { []const u8, ?usize, ?Place };
    for ([_]Case{
        .{ "diffusion_model.layers.7.attention.to_q", 11, .q },
        .{ "transformer.layers.0.attention.to_out.0", 4, .out },
        .{ "base_model.model.layers.29.feed_forward.w2", 33, .w2 },
        .{ "lora_unet_context_refiner_1_attention_qkv", 3, .qkv },
        .{ "noise_refiner.0.adaLN_modulation.0", 0, .turn },
        .{ "layers.3.attention.out", 7, .out },
        .{ "model.diffusion_model.layers.3.attention.out", 7, .out },
        .{ "base_model.model.diffusion_model.layers.3.attention.to_k", 7, .k },
        .{ "layers.30.attention.out", null, null },
        .{ "context_refiner.0.adaLN_modulation.0", null, null },
        .{ "lora_te_layers_1_mlp", null, null },
        .{ "layers", null, null },
    }) |c| {
        const got = target(c[0]);
        try std.testing.expectEqual(c[1], if (got) |g| g.block else null);
        try std.testing.expectEqual(c[2], if (got) |g| g.place else null);
    }
    try std.testing.expectEqual(What.up, split("a.lora_B.weight").?.what);
    try std.testing.expect(split("a.lokr_w1") == null and split("a.dora_scale") == null);
}
