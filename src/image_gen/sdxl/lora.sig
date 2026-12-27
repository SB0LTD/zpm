//! Small changes to the matrices of Stable Diffusion XL from LoRA files: to
//! each, up . down is added, times a strength.
//!
//! Three ways to name the UNet's matrices are in use: that of the model's own
//! file, that of diffusers, and either with underscores for points after
//! "lora_unet_" (kohya's trainer). The text encoders' go by transformers'
//! names, after "lora_te1_" and "lora_te2_" or "text_encoder." and
//! "text_encoder_2.".
const std = @import("std");
const safetensors = @import("safetensors");
const device = @import("../device.sig");
const weights = @import("../weights.sig");
const nn = @import("../nn.sig");
const plain = @import("../plain.sig");
const common = @import("../lora.sig");
const Facts = @import("../lora_facts.sig").Facts;
const files = @import("files.sig");
const Device = device.Device;

pub const Error = common.Error;
pub const max_files = common.max_files;
const max_rank = common.max_rank;
const max_parts = 1200;

pub const Where = enum { unet, small, large };

/// A matrix of the model: a tensor of one of its parts, or a third of it.
const Target = struct {
    where: Where,
    place: u16,
    /// Of the large encoder's joined queries, keys and values: 1, 2, 3.
    third: u8 = 0,
    outputs: u64,
    /// With the places of a convolution.
    inputs: u64,

    fn is(a: Target, b: Target) bool {
        return a.where == b.where and a.place == b.place and a.third == b.third;
    }
};

const Part = struct {
    to: Target,
    down: ?weights.Tensor = null,
    up: ?weights.Tensor = null,
    rank: u32 = 0,
    up_rank: u32 = 0,
    alpha: ?f32 = null,
    root: bool = false,
    stem: []const u8 = "",

    fn scale(p: *const Part) f32 {
        const rank: f32 = @floatFromInt(p.rank);
        return if (p.alpha) |a| a / if (p.root) @sqrt(rank) else rank else 1;
    }
};

pub const File = struct {
    parts: [max_parts]Part = undefined,
    count: usize = 0,
    /// Tensors for something this engine does not change.
    others: u32 = 0,
    all: u32 = 0,
    /// Matrices it changes.
    used: u32 = 0,
    facts: Facts = .{},

    var storage: [3200]safetensors.TensorInfo = undefined;

    /// The bytes stay as long as this is used. `beside`: see `Facts.read`.
    pub fn open(self: *File, model: *const files.Parts, bytes: []const u8, beside: []const u8) Error!void {
        self.count = 0;
        self.others = 0;
        self.used = 0;
        const index = safetensors.Index.parse(bytes, &storage) catch |err| return if (err == error.CapacityExceeded) error.OtherKind else error.Damaged;
        self.facts = try .read(index.file.headerJson(), beside);
        self.all = @intCast(index.tensors.len);
        for (index.tensors) |info| {
            const at = split(info.name) orelse {
                for ([_][]const u8{ "lokr", "hada", "dora", "magnitude_vector", "oft_", ".diff", "lora_mid" }) |kind_name| if (std.mem.indexOf(u8, info.name, kind_name) != null) return error.OtherKind;
                self.others += 1;
                continue;
            };
            const to = target(model, at.stem) orelse {
                self.others += 1;
                continue;
            };
            const t = index.view(info.name) orelse return error.Damaged;
            const kind: device.Type = switch (info.dtype) {
                .f32 => .f32,
                .f16 => .f16,
                .bf16 => .bf16,
                else => return error.OtherKind,
            };
            if (@intFromPtr(t.data.ptr) % info.dtype.bytes() != 0) return error.Damaged;
            const tensor: weights.Tensor = .{ .bytes = t.data, .kind = kind, .values = info.size };
            const part = for (self.parts[0..self.count]) |*p| {
                if (p.to.is(to)) break p;
            } else blk: {
                if (self.count == max_parts) return error.OtherKind;
                self.parts[self.count] = .{ .to = to };
                self.count += 1;
                break :blk &self.parts[self.count - 1];
            };
            if (at.what == .alpha) {
                if (info.size != 1) return error.Damaged;
                var x: [1]f32 = undefined;
                tensor.read(0, &x);
                if (!std.math.isFinite(x[0])) return error.Damaged;
                part.alpha = x[0];
                continue;
            }
            if (info.n_dims != 2 and info.n_dims != 4) return error.OtherKind;
            const rank = info.shape[if (at.what == .down) 0 else 1];
            if (rank == 0 or rank > max_rank) return error.OtherKind;
            if (info.size != rank * if (at.what == .down) to.inputs else to.outputs) return error.NotForThis;
            part.stem = at.stem;
            if (at.what == .down) {
                part.down = tensor;
                part.rank = @intCast(rank);
            } else {
                part.up = tensor;
                part.up_rank = @intCast(rank);
            }
        }
        for (self.parts[0..self.count]) |*p| {
            if ((p.down == null) != (p.up == null) or p.rank != p.up_rank) return error.Damaged;
            if (p.down == null) continue;
            if (!common.sound(&p.down.?) or !common.sound(&p.up.?)) return error.Damaged;
            if (p.alpha == null) {
                p.alpha = try self.facts.of(p.stem);
                p.root = self.facts.root;
            }
            self.used += 1;
        }
        if (self.used == 0) return error.NotForThis;
    }
};

const Split = struct { stem: []const u8, what: common.What };
fn split(name: []const u8) ?Split {
    // diffusers' first way: "attn1.processor.to_q_lora.down.weight".
    for ([_]struct { []const u8, common.What }{ .{ "_lora.down.weight", .down }, .{ "_lora.up.weight", .up } }) |e| {
        if (std.mem.endsWith(u8, name, e[0])) return .{ .stem = name[0 .. name.len - e[0].len], .what = e[1] };
    }
    const got = common.split(name) orelse return null;
    return .{ .stem = got.stem, .what = got.what };
}

/// Text put together from parts.
const Text = struct {
    buf: [128]u8 = undefined,
    len: usize = 0,

    fn of(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }
    fn add(t: *Text, s: []const u8) ?void {
        if (s.len > t.buf.len - t.len) return null;
        @memcpy(t.buf[t.len..][0..s.len], s);
        t.len += s.len;
    }
    fn addNumber(t: *Text, n: usize) ?void {
        const s = std.fmt.bufPrint(t.buf[t.len..], "{d}", .{n}) catch return null;
        t.len += s.len;
    }
};

/// Takes `beginning` off the front.
fn past(s: *[]const u8, beginning: []const u8) bool {
    if (!std.mem.startsWith(u8, s.*, beginning)) return false;
    s.* = s.*[beginning.len..];
    return true;
}
/// Takes a number and the underscore behind it off the front.
fn number(s: *[]const u8) ?usize {
    const end = std.mem.indexOfScalar(u8, s.*, '_') orelse s.len;
    const n = std.fmt.parseInt(usize, s.*[0..end], 10) catch return null;
    s.* = s.*[@min(end + 1, s.len)..];
    return n;
}

fn target(model: *const files.Parts, stem: []const u8) ?Target {
    var buf: [160]u8 = undefined;
    if (stem.len > buf.len) return null;
    for (buf[0..stem.len], stem) |*c, x| c.* = if (x == '.') '_' else x;
    var s: []const u8 = buf[0..stem.len];
    _ = past(&s, "base_model_model_");
    if (past(&s, "lora_te1_") or past(&s, "text_encoder_text_model_") or past(&s, "lora_te_")) {
        _ = past(&s, "text_model_");
        return match(&model.small, .small, s);
    }
    if (past(&s, "lora_te2_") or past(&s, "text_encoder_2_")) {
        _ = past(&s, "text_model_");
        return inLarge(&model.large, s);
    }
    _ = past(&s, "lora_unet_") or past(&s, "unet_") or past(&s, "model_diffusion_model_") or past(&s, "diffusion_model_");
    var own: Text = .{};
    unetName(s, &own) orelse return null;
    return match(&model.unet, .unet, own.of());
}

/// diffusers' name of a matrix of the UNet as the model's file has it, both
/// with underscores; other names as they are.
fn unetName(name: []const u8, out: *Text) ?void {
    var s = name;
    const same = [_][2][]const u8{
        .{ "conv_in", "input_blocks_0_0" },                 .{ "conv_out", "out_2" },
        .{ "time_embedding_linear_1", "time_embed_0" },     .{ "time_embedding_linear_2", "time_embed_2" },
        .{ "add_embedding_linear_1", "label_emb_0_0" },     .{ "add_embedding_linear_2", "label_emb_0_2" },
    };
    for (same) |x| if (std.mem.eql(u8, s, x[0])) return out.add(x[1]);
    var resnet = false;
    if (past(&s, "down_blocks_")) {
        const block = number(&s) orelse return null;
        resnet = past(&s, "resnets_");
        if (resnet or past(&s, "attentions_")) {
            const n = number(&s) orelse return null;
            out.add("input_blocks_") orelse return null;
            out.addNumber(3 * block + n + 1) orelse return null;
            out.add(if (resnet) "_0_" else "_1_") orelse return null;
        } else {
            if (!std.mem.eql(u8, s, "downsamplers_0_conv")) return null;
            out.add("input_blocks_") orelse return null;
            out.addNumber(3 * block + 3) orelse return null;
            return out.add("_0_op");
        }
    } else if (past(&s, "up_blocks_")) {
        const block = number(&s) orelse return null;
        resnet = past(&s, "resnets_");
        if (resnet or past(&s, "attentions_")) {
            const n = number(&s) orelse return null;
            out.add("output_blocks_") orelse return null;
            out.addNumber(3 * block + n) orelse return null;
            out.add(if (resnet) "_0_" else "_1_") orelse return null;
        } else {
            if (!std.mem.eql(u8, s, "upsamplers_0_conv")) return null;
            out.add("output_blocks_") orelse return null;
            out.addNumber(3 * block + 2) orelse return null;
            return out.add("_2_conv");
        }
    } else if (past(&s, "mid_block_")) {
        resnet = past(&s, "resnets_");
        if (!resnet and !past(&s, "attentions_")) return null;
        const n = number(&s) orelse return null;
        out.add("middle_block_") orelse return null;
        out.addNumber(if (resnet) 2 * n else 1) orelse return null;
        out.add("_") orelse return null;
    } else return out.add(s);
    if (resnet) {
        const parts = [_][2][]const u8{ .{ "conv1", "in_layers_2" }, .{ "time_emb_proj", "emb_layers_1" }, .{ "conv2", "out_layers_3" }, .{ "conv_shortcut", "skip_connection" } };
        for (parts) |x| if (std.mem.eql(u8, s, x[0])) return out.add(x[1]);
        return null;
    }
    // The oldest names have one part more, and one less at the end.
    if (std.mem.indexOf(u8, s, "processor_")) |at| {
        out.add(s[0..at]) orelse return null;
        s = s[at + "processor_".len ..];
    }
    out.add(s) orelse return null;
    if (std.mem.endsWith(u8, s, "to_out")) return out.add("_0");
}

/// transformers' names of the large encoder's matrices, in OpenCLIP's.
fn inLarge(file: *const plain.File, name: []const u8) ?Target {
    var s = name;
    if (std.mem.eql(u8, s, "text_projection")) return null;
    if (!past(&s, "encoder_layers_")) return null;
    const layer = number(&s) orelse return null;
    const parts = [_]struct { []const u8, []const u8, u8 }{
        .{ "self_attn_q_proj", "attn_in_proj_weight", 1 }, .{ "self_attn_k_proj", "attn_in_proj_weight", 2 },
        .{ "self_attn_v_proj", "attn_in_proj_weight", 3 }, .{ "self_attn_out_proj", "attn_out_proj", 0 },
        .{ "mlp_fc1", "mlp_c_fc", 0 },                     .{ "mlp_fc2", "mlp_c_proj", 0 },
    };
    for (parts) |x| if (std.mem.eql(u8, s, x[0])) {
        var own: Text = .{};
        own.add("transformer_resblocks_") orelse return null;
        own.addNumber(layer) orelse return null;
        own.add("_") orelse return null;
        own.add(x[1]) orelse return null;
        var to = match(file, .large, own.of()) orelse return null;
        to.third = x[2];
        if (x[2] != 0) to.outputs /= 3;
        return to;
    };
    return null;
}

/// The matrix whose name, with underscores for points and with or without
/// ".weight", is `name`.
fn match(file: anytype, where: Where, name: []const u8) ?Target {
    const end = ".weight";
    for (file.index.tensors, 0..) |*t, i| {
        if (t.n_dims < 2) continue;
        const own = if (std.mem.endsWith(u8, t.name, end)) t.name[0 .. t.name.len - end.len] else t.name;
        if (own.len != name.len) continue;
        const same = for (own, name) |a, b| {
            if (a != b and !(a == '.' and b == '_')) break false;
        } else true;
        if (same) return .{ .where = where, .place = @intCast(i), .outputs = t.shape[0], .inputs = t.size / t.shape[0] };
    }
    return null;
}

/// The files in use.
pub const Set = struct {
    files: [max_files]File = undefined,
    strengths: [max_files]f32 = undefined,
    count: usize = 0,

    /// Whether they change this tensor.
    pub fn touch(self: *const Set, where: Where, place: u16) bool {
        for (self.files[0..self.count]) |*f| for (f.parts[0..f.count]) |*p| {
            if (p.down != null and p.to.where == where and p.to.place == place) return true;
        };
        return false;
    }

    /// What they add to a matrix of the UNet, sent to the device; memory is
    /// taken for it.
    pub fn send(self: *const Set, d: *Device, place: u16, out: *[max_files]nn.Added) nn.Error![]const nn.Added {
        var n: usize = 0;
        for (self.files[0..self.count], self.strengths[0..self.count]) |*f, strength| for (f.parts[0..f.count]) |*p| {
            if (p.down == null or p.to.where != .unet or p.to.place != place) continue;
            // The products read lines of a multiple of 16.
            const line = std.mem.alignForward(u64, p.rank, 16);
            const down = try d.take(p.to.inputs * line * device.width(d.operand));
            _ = common.send(d, down, &p.down.?, p.to.inputs, p.rank, line, true, 1) catch |err| return known(err);
            const up = try d.take(p.to.outputs * line * device.width(d.operand));
            _ = common.send(d, up, &p.up.?, p.to.outputs, p.rank, line, false, strength * p.scale()) catch |err| return known(err);
            out[n] = .{ .block = 0, .matrix = 0, .first = 0, .outputs = p.to.outputs, .line = line, .up = up, .down = down };
            n += 1;
        };
        return out[0..n];
    }
    /// `open` has looked at all numbers.
    fn known(err: Error) nn.Error {
        return switch (err) {
            error.NotForThis, error.OtherKind, error.Damaged => error.WrongModel,
            else => |e| e,
        };
    }

    /// Adds what they make of one row, for a matrix of the UNet that is
    /// used on the processor.
    pub fn row(self: *const Set, place: u16, in: []const f32, out: []f32) void {
        for (self.files[0..self.count], self.strengths[0..self.count]) |*f, strength| for (f.parts[0..f.count]) |*p| {
            if (p.down == null or p.to.where != .unet or p.to.place != place) continue;
            var middle: [max_rank]f32 = undefined;
            const m = middle[0..p.rank];
            const by = strength * p.scale();
            for (m, 0..) |*x, i| x.* = p.down.?.dot(i * in.len, in) * by;
            for (out, 0..) |*y, o| y.* += p.up.?.dot(o * p.rank, m);
        };
    }

    /// Adds to a text encoder's matrix [outputs][inputs] on the processor.
    pub fn into(self: *const Set, w: *plain.Worker, where: Where, place: u16, third: u8, matrix: []f32) plain.Error!void {
        for (self.files[0..self.count], self.strengths[0..self.count]) |*f, strength| for (f.parts[0..f.count]) |*p| {
            if (p.down == null or p.to.where != where or p.to.place != place or p.to.third != third) continue;
            const mark = w.used;
            defer w.used = mark;
            const rank: usize = p.rank;
            const outputs: usize = @intCast(p.to.outputs);
            const inputs: usize = @intCast(p.to.inputs);
            const up = try w.map(1, outputs, rank);
            p.up.?.read(0, up.x);
            const by = strength * p.scale();
            for (up.x) |*x| x.* *= by;
            const across = try w.take(inputs * rank);
            const down = try w.take(inputs * rank);
            p.down.?.read(0, across);
            for (0..rank) |r| for (0..inputs) |i| {
                down[i * rank + r] = across[r * inputs + i];
            };
            try w.denseOnto(up, .{ .h = 1, .w = outputs, .c = inputs, .x = matrix }, down, 0, rank);
        };
    }
};

test "diffusers' names in the model's file" {
    const t = std.testing;
    for ([_][2][]const u8{
        .{ "down_blocks_1_attentions_0_transformer_blocks_0_attn1_to_k", "input_blocks_4_1_transformer_blocks_0_attn1_to_k" },
        .{ "down_blocks_0_resnets_1_conv1", "input_blocks_2_0_in_layers_2" },
        .{ "down_blocks_1_downsamplers_0_conv", "input_blocks_6_0_op" },
        .{ "mid_block_resnets_1_time_emb_proj", "middle_block_2_emb_layers_1" },
        .{ "mid_block_attentions_0_proj_in", "middle_block_1_proj_in" },
        .{ "up_blocks_0_upsamplers_0_conv", "output_blocks_2_2_conv" },
        .{ "up_blocks_2_resnets_0_conv_shortcut", "output_blocks_6_0_skip_connection" },
        .{ "up_blocks_1_attentions_2_transformer_blocks_1_attn2_processor_to_out", "output_blocks_5_1_transformer_blocks_1_attn2_to_out_0" },
        .{ "add_embedding_linear_2", "label_emb_0_2" },
        .{ "output_blocks_3_1_proj_out", "output_blocks_3_1_proj_out" },
    }) |pair| {
        var out: Text = .{};
        unetName(pair[0], &out).?;
        try t.expectEqualStrings(pair[1], out.of());
    }
    var none: Text = .{};
    try t.expect(unetName("down_blocks_0_resnets_1_norm9", &none) == null);
    try t.expectEqualStrings("a.to_q", split("a.to_q_lora.down.weight").?.stem);
}
