//! Small changes to the matrices of Stable Diffusion XL from LoRA files, and
//! from LoHa, LoKr and DoRA files: ../lora_part.sig.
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
const lora_part = @import("../lora_part.sig");
const Facts = @import("../lora_facts.sig").Facts;
const files = @import("files.sig");
const Device = device.Device;

pub const Error = common.Error;
pub const max_files = common.max_files;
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
    change: lora_part.Part = .{},
};
/// Numbers for DoRA's factors in one file: the parts the processor works out.
const gain_numbers = 64 << 10;
var gain_room: [max_files * gain_numbers]f32 = undefined;

pub const File = struct {
    parts: [max_parts]Part = undefined,
    count: usize = 0,
    /// Tensors for something this engine does not change.
    others: u32 = 0,
    all: u32 = 0,
    /// Matrices it changes.
    used: u32 = 0,
    facts: Facts = .{},

    var storage: [8192]safetensors.TensorInfo = undefined;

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
                if (lora_part.strange(info.name)) return error.OtherKind;
                self.others += 1;
                continue;
            };
            const to = target(model, at.stem) orelse {
                self.others += 1;
                continue;
            };
            const t = index.view(info.name) orelse return error.Damaged;
            const part = for (self.parts[0..self.count]) |*p| {
                if (p.to.is(to)) break p;
            } else blk: {
                if (self.count == max_parts) return error.OtherKind;
                self.parts[self.count] = .{ .to = to };
                self.count += 1;
                break :blk &self.parts[self.count - 1];
            };
            try part.change.take(at, &info, t.data, to.outputs, to.inputs);
        }
        for (self.parts[0..self.count]) |*p| self.used += @intFromBool(try p.change.finish(&self.facts, p.to.outputs, p.to.inputs));
        if (self.used == 0) return error.NotForThis;
    }
};

fn split(name: []const u8) ?lora_part.Split {
    // diffusers' first way: "attn1.processor.to_q_lora.down.weight".
    for ([_]struct { []const u8, lora_part.What }{ .{ "_lora.down.weight", .down }, .{ "_lora.up.weight", .up } }) |e| {
        if (std.mem.endsWith(u8, name, e[0])) return .{ .stem = name[0 .. name.len - e[0].len], .what = e[1] };
    }
    return lora_part.split(name);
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
    _ = past(&s, "lycoris_");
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
    /// Factors in `gain_room`; see `prepare`.
    gained: usize = 0,
    gain_count: usize = 0,
    gain_list: [max_files * 32]struct { place: u16, part: *const lora_part.Part, gain: []const f32 } = undefined,

    /// Memory on the device that making any one matrix takes beside
    /// nn.added_room.
    pub fn most(self: *const Set, d: *const Device) u64 {
        var sum: u64 = 0;
        for (self.files[0..self.count]) |*f| {
            var top: u64 = 0;
            for (f.parts[0..f.count]) |*p| if (p.change.used and p.to.where == .unet) {
                const own = p.change.bytesOn(d.operand, p.to.outputs, p.to.inputs);
                // The second matrix of a Kronecker product, whole.
                const whole = if (p.change.form == .kron and !p.change.second.whole) p.change.second.high * p.change.second.wide * 4 else 0;
                top = @max(top, own + whole + p.to.inputs * 4);
            };
            sum += top;
        }
        for (self.files[0..self.count]) |*f| for (f.parts[0..f.count]) |*p| {
            if (p.change.used and p.change.form == .each) return sum + nn.added_room / 2;
        };
        return sum;
    }

    /// Whether they change this tensor.
    pub fn touch(self: *const Set, where: Where, place: u16) bool {
        for (self.files[0..self.count]) |*f| for (f.parts[0..f.count]) |*p| {
            if (p.change.used and p.to.where == where and p.to.place == place) return true;
        };
        return false;
    }

    /// What they add to a matrix of the UNet, sent to the device; memory is
    /// taken for it.
    pub fn send(self: *const Set, d: *Device, place: u16, out: *[max_files]nn.Added) nn.Error![]const nn.Added {
        var n: usize = 0;
        for (self.files[0..self.count], self.strengths[0..self.count]) |*f, strength| for (f.parts[0..f.count]) |*p| {
            if (!p.change.used or p.to.where != .unet or p.to.place != place) continue;
            const at = try d.take(p.change.bytesOn(d.operand, p.to.outputs, p.to.inputs));
            out[n] = (p.change.lay(d.pool, d.operand, p.to.outputs, p.to.inputs, strength, lora_part.On{ .d = d, .at = at }) catch |err| return known(err)).moved(at);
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

    /// The parts for a matrix of the UNet that is used on the processor.
    fn uses(self: *const Set, place: u16, out: *[max_files]lora_part.Use) []lora_part.Use {
        var n: usize = 0;
        for (self.files[0..self.count], self.strengths[0..self.count]) |*f, strength| for (f.parts[0..f.count]) |*p| {
            if (!p.change.used or p.to.where != .unet or p.to.place != place) continue;
            out[n] = .{ .part = &p.change, .strength = strength };
            n += 1;
        };
        return out[0..n];
    }
    /// Before `row`: DoRA's factors for matrices of the UNet, each its tensor
    /// and place.
    pub fn prepare(self: *Set, pool: anytype, hosts: anytype) void {
        self.gained = 0;
        self.gain_count = 0;
        for (hosts) |h| {
            var room: [max_files]lora_part.Use = undefined;
            const some = self.uses(h.place, &room);
            const outputs: usize = @intCast(h.bias.values);
            const inputs: usize = @intCast(h.w.values / h.bias.values);
            const n = lora_part.gainRoom(some, outputs, inputs);
            if (n == 0) continue;
            std.debug.assert(self.gained + n <= gain_room.len);
            lora_part.gains(pool, lora_part.Plain{ .w = &h.w }, some, outputs, inputs, gain_room[self.gained..][0..n]);
            self.gained += n;
            for (some) |u| if (u.gain.len != 0) {
                self.gain_list[self.gain_count] = .{ .place = h.place, .part = u.part, .gain = u.gain };
                self.gain_count += 1;
            };
        }
    }
    /// out = the changed matrix . in, for a matrix of the UNet that is used on
    /// the processor.
    pub fn row(self: *const Set, place: u16, w: *const weights.Tensor, in: []const f32, out: []f32) void {
        var room: [max_files]lora_part.Use = undefined;
        const some = self.uses(place, &room);
        for (some) |*u| if (u.part.by != .none) for (self.gain_list[0..self.gain_count]) |*g| {
            if (g.part == u.part and g.place == place) u.gain = g.gain;
        };
        lora_part.apply(lora_part.Plain{ .w = w }, some, in, out);
    }

    /// Adds to a text encoder's matrix [outputs][inputs] on the processor.
    pub fn into(self: *const Set, w: *plain.Worker, where: Where, place: u16, third: u8, matrix: []f32) plain.Error!void {
        for (self.files[0..self.count], self.strengths[0..self.count]) |*f, strength| for (f.parts[0..f.count]) |*p| {
            const c = &p.change;
            if (!c.used or p.to.where != where or p.to.place != place or p.to.third != third) continue;
            if (c.form != .product or c.by != .none) {
                c.into(w.pool, strength, matrix, @intCast(p.to.inputs));
                continue;
            }
            const mark = w.used;
            defer w.used = mark;
            const rank: usize = c.first.rank;
            const outputs: usize = @intCast(p.to.outputs);
            const inputs: usize = @intCast(p.to.inputs);
            const up = try w.map(1, outputs, rank);
            c.first.up.?.read(0, up.x);
            const by = strength * c.scale;
            for (up.x) |*x| x.* *= by;
            const across = try w.take(inputs * rank);
            const down = try w.take(inputs * rank);
            c.first.down.?.read(0, across);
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
