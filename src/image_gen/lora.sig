//! Small changes to the transformer's matrices from LoRA files, and from
//! LoHa, LoKr and DoRA files: lora_part.sig. The parts stay beside the
//! matrices and are added each time a matrix is unpacked, so that files and
//! strengths change without reading the model again.
//!
//! Names as the usual trainers write them, with points or underscores between
//! the parts. Without an alpha the file's own settings may name one:
//! lora_facts.sig.
const std = @import("std");
const safetensors = @import("safetensors");
const device = @import("device.sig");
const weights = @import("weights.sig");
const Facts = @import("lora_facts.sig").Facts;
const lora_part = @import("lora_part.sig");
const nn = @import("nn.sig");
const Device = device.Device;

pub const max_files = 8;
const refiners = 2;
const main_layers = 30;
pub const blocks = 2 * refiners + main_layers;
const width = 3840;
const hidden = 10240;

pub const Error = lora_part.Error;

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

const Part = lora_part.Part;

pub const File = struct {
    parts: [blocks][places]Part = @splat(@splat(.{})),
    /// Tensors for something this engine does not change.
    others: u32 = 0,
    all: u32 = 0,
    used: u32 = 0,
    facts: Facts = .{},

    var storage: [4096]safetensors.TensorInfo = undefined;

    /// The bytes stay as long as this is used. `beside`: see `Facts.read`.
    pub fn open(self: *File, bytes: []const u8, beside: []const u8) Error!void {
        self.* = .{};
        const index = safetensors.Index.parse(bytes, &storage) catch |err| return if (err == error.CapacityExceeded) error.OtherKind else error.Damaged;
        self.facts = try .read(index.file.headerJson(), beside);
        self.all = @intCast(index.tensors.len);
        for (index.tensors) |info| {
            const t = index.view(info.name) orelse return error.Damaged;
            const at = lora_part.split(info.name) orelse {
                if (lora_part.strange(info.name)) return error.OtherKind;
                self.others += 1;
                continue;
            };
            const to = target(at.stem) orelse {
                self.others += 1;
                continue;
            };
            try self.parts[to.block][@intFromEnum(to.place)].take(at, &info, t.data, to.place.outputs(), to.place.inputs());
        }
        for (&self.parts) |*block| {
            for (block, 0..) |*p, i| {
                const place: Place = @enumFromInt(i);
                _ = try p.finish(&self.facts, place.outputs(), place.inputs());
            }
            // Some files hold the same change twice, for two programs.
            if (block[@intFromEnum(Place.qkv)].used) for ([_]Place{ .q, .k, .v }) |x| {
                block[@intFromEnum(x)] = .{};
            };
            for (block) |*p| self.used += @intFromBool(p.used);
        }
        if (self.used == 0) return error.NotForThis;
    }

    fn bytesOn(self: *const File, d: *const Device) u64 {
        var sum: u64 = 0;
        for (&self.parts) |*block| for (block, 0..) |*p, i| {
            const place: Place = @enumFromInt(i);
            if (p.used and place != .turn) sum += p.bytesOn(d.operand, place.outputs(), place.inputs());
        };
        return sum;
    }
};

/// `stem` with points or underscores.
fn target(stem: []const u8) ?struct { block: usize, place: Place } {
    var buf: [128]u8 = undefined;
    if (stem.len > buf.len) return null;
    var s = buf[0..stem.len];
    for (s, stem) |*c, x| c.* = if (x == '.') '_' else x;
    for ([_][]const u8{ "base_model_model_", "model_", "lycoris_", "lora_unet_", "lora_transformer_", "diffusion_model_", "transformer_" }) |p| {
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

/// DoRA's factors for what the processor works out.
var gain_room: [max_files * (refiners + main_layers) * (4 * width)]f32 = undefined;

/// The files in use, on the device.
pub const Set = struct {
    files: [max_files]File = undefined,
    strengths: [max_files]f32 = undefined,
    count: usize = 0,
    parts: [max_files * blocks * (places - 1)]nn.Added = undefined,
    part_count: usize = 0,
    /// Memory that making a matrix takes beside nn.added_room.
    more: u64 = 0,
    /// Where a file's factors for the time's part are in `gain_room`.
    gain_at: [blocks][max_files]u32 = undefined,

    pub fn bytesOn(self: *const Set, d: *const Device) u64 {
        var sum: u64 = 0;
        for (self.files[0..self.count]) |*f| sum += f.bytesOn(d);
        return sum;
    }

    /// Puts all parts on the device from `start` on. `model`: the blocks.
    pub fn place(self: *Set, d: *Device, start: u64, model: anytype, bad: *usize) Error!void {
        var at = start;
        self.part_count = 0;
        self.more = 0;
        var gained: usize = 0;
        for (0..blocks) |b| for (0..places) |i| {
            const where: Place = @enumFromInt(i);
            for (self.files[0..self.count], self.strengths[0..self.count], 0..) |*f, strength, n| {
                bad.* = n;
                const p = &f.parts[b][i];
                if (!p.used or where == .turn) continue;
                self.parts[self.part_count] = (try p.lay(d.pool, d.operand, where.outputs(), where.inputs(), strength, lora_part.On{ .d = d, .at = at })).moved(at);
                const a = &self.parts[self.part_count];
                a.block = b;
                a.matrix = where.matrix();
                a.first = where.first();
                self.part_count += 1;
                at += p.bytesOn(d.operand, where.outputs(), where.inputs());
            }
            try d.breathe();
        };
        for (0..blocks) |b| {
            for (0..5) |m| self.more = @max(self.more, nn.addedMore(self.of(b, m), if (m == 3) hidden else width));
            var room: [max_files]lora_part.Use = undefined;
            const uses = self.turns(b, &room, false);
            if (uses.len == 0) continue;
            const w = model[b].turn orelse continue;
            const some = lora_part.gainRoom(uses, 4 * width, 256);
            const own = gain_room[gained..][0..some];
            gained += some;
            lora_part.gains(d.pool, lora_part.Plain{ .w = &w }, uses, 4 * width, 256, own);
            for (uses, 0..) |u, k| self.gain_at[b][k] = if (u.gain.len == 0) 0 else @intCast((@intFromPtr(u.gain.ptr) - @intFromPtr(&gain_room)) / 4);
        }
    }
    /// The files' parts for a block's reaction to the time.
    fn turns(self: *const Set, block: usize, out: *[max_files]lora_part.Use, comptime known: bool) []lora_part.Use {
        var n: usize = 0;
        for (self.files[0..self.count], self.strengths[0..self.count]) |*f, strength| {
            const p = &f.parts[block][@intFromEnum(Place.turn)];
            if (!p.used) continue;
            out[n] = .{ .part = p, .strength = strength };
            if (known and p.by != .none) out[n].gain = gain_room[self.gain_at[block][n]..][0..if (p.by == .rows) 4 * width else 256];
            n += 1;
        }
        return out[0..n];
    }
    /// They were put down in the order of blocks and matrices.
    pub fn of(self: *const Set, block: usize, matrix: usize) []const nn.Added {
        var from: usize = 0;
        while (from < self.part_count and !(self.parts[from].block == block and self.parts[from].matrix == matrix)) from += 1;
        var end = from;
        while (end < self.part_count and self.parts[end].block == block and self.parts[end].matrix == matrix) end += 1;
        return self.parts[from..end];
    }

    /// A block's reaction to the time with what the files make of it: the
    /// changed `w` . in, without the row that is added after.
    pub fn turn(self: *const Set, block: usize, w: *const weights.Tensor, in: *const [256]f32, out: *[4 * width]f32) void {
        var room: [max_files]lora_part.Use = undefined;
        lora_part.apply(lora_part.Plain{ .w = w }, self.turns(block, &room, true), in, out);
    }
};

test "names of all usual forms" {
    const Case = struct { []const u8, ?usize, ?Place };
    for ([_]Case{
        .{ "diffusion_model.layers.7.attention.to_q", 11, .q },
        .{ "transformer.layers.0.attention.to_out.0", 4, .out },
        .{ "base_model.model.layers.29.feed_forward.w2", 33, .w2 },
        .{ "lora_unet_context_refiner_1_attention_qkv", 3, .qkv },
        .{ "noise_refiner.0.adaLN_modulation.0", 0, .turn },
        .{ "lycoris_layers_0_attention_to_q", 4, .q },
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
}
