//! A second, smaller stack of layers that reads a control picture (edges,
//! depth, a pose) and nudges the picture model along: Z-Image-Turbo-Fun-
//! Controlnet-Union 2.1 (Apache-2.0), the small kind with two layers beside
//! the noise refiner and three beside the main layers 0, 10 and 20. Written
//! after VideoX-Fun's z_image_transformer2d_control.py (Apache-2.0).
//!
//! The matrices stay in the file and are sent to the card for each use.
const std = @import("std");
const device = @import("device.sig");
const weights = @import("weights.sig");
const nn = @import("nn.sig");
const transformer = @import("transformer.sig");
const Device = device.Device;
const Error = nn.Error;
const Transformer = transformer.Transformer;
const width = transformer.width;
const hidden = transformer.hidden;

const refiners = transformer.refiners;
const beside = [_]usize{ 0, 10, 20 };
pub const layers = refiners + beside.len;
/// A token: 2 by 2 places with the control picture's 16 channels, 1 of a
/// mask and 16 of a picture to fill in. The last two are 0 here.
const channels = 33;
const patch = 4 * channels;

pub const Control = struct {
    file: weights.Safetensors = .{},
    blocks: [layers]transformer.Block = undefined,
    /// For the first of the refiner's and of the main layers.
    before: [2]nn.Matrix = undefined,
    after: [layers]nn.Matrix = undefined,

    /// The file stays where it is as long as this is used.
    pub fn open(self: *Control, bytes: []const u8) Error!void {
        const f = &self.file;
        try f.open(bytes);
        for (&self.blocks, &self.after, 0..) |*b, *after, i| {
            var at_buf: weights.Name = .{};
            const at = try prefix(&at_buf, i);
            var name: weights.Name = .{};
            const square = [_]u64{ width, width };
            b.* = .{
                .qkv = .{
                    .from = try f.tensor(try name.of("{s}.attention.to_q.weight", .{at}), &square),
                    .rest = .{ try f.tensor(try name.of("{s}.attention.to_k.weight", .{at}), &square), try f.tensor(try name.of("{s}.attention.to_v.weight", .{at}), &square) },
                    .outputs = 3 * width,
                    .inputs = width,
                },
                .out = try self.matrix(try name.of("{s}.attention.to_out.0.weight", .{at}), width, width),
                .w1 = try self.matrix(try name.of("{s}.feed_forward.w1.weight", .{at}), hidden, width),
                .w2 = try self.matrix(try name.of("{s}.feed_forward.w2.weight", .{at}), width, hidden),
                .w3 = try self.matrix(try name.of("{s}.feed_forward.w3.weight", .{at}), hidden, width),
                .turn = try f.tensor(try name.of("{s}.adaLN_modulation.0.weight", .{at}), &.{ 4 * width, transformer.time_width }),
                .turn_bias = try f.tensor(try name.of("{s}.adaLN_modulation.0.bias", .{at}), &.{4 * width}),
            };
            after.* = try self.matrix(try name.of("{s}.after_proj.weight", .{at}), width, width);
            if (i % refiners == 0 and i <= refiners) self.before[i / refiners] = try self.matrix(try name.of("{s}.before_proj.weight", .{at}), width, width);
        }
        _ = try f.tensor("control_all_x_embedder.2-1.weight", &.{ width, patch });
    }
    fn prefix(buf: *weights.Name, i: usize) Error![]const u8 {
        return if (i < refiners) buf.of("control_noise_refiner.{d}", .{i}) else buf.of("control_layers.{d}", .{i - refiners});
    }
    fn matrix(self: *Control, name: []const u8, outputs: u64, inputs: u64) Error!nn.Matrix {
        return .{ .from = try self.file.tensor(name, &.{ outputs, inputs }), .outputs = outputs, .inputs = inputs };
    }

    /// Room it needs on the device beside a step of the model.
    pub fn stepBytes(s: Transformer.Shape) u64 {
        return s.all() * width * 4 + small;
    }
    /// Gains, biases, what the time does.
    const small = 1 << 20;

    /// One step's work, beside the model's own.
    pub const Run = struct {
        control: *Control,
        /// The control picture's latents, [token][2][2][16].
        latents: []const f32,
        strength: f32,
        now: *const [layers]transformer.Turned,
        /// [token][width] f32, on the device: what this stack thinks.
        c: u64 = 0,

        /// Before the model's first layer; x is what goes into it.
        pub fn begin(self: *Run, d: *Device, s: Transformer.Shape, pad: u64) Error!void {
            self.c = try d.take(s.all() * width * 4);
            const f = &self.control.file;
            const tokens = s.tokens();
            const mark = d.used;
            defer d.used = mark;
            const kind = device.width(d.operand);
            const raw = try d.take(tokens * patch * 4);
            const in = try d.take(tokens * patch * kind);
            var some: [32 * patch]f32 = undefined;
            var at: usize = 0;
            while (at < tokens) : (at += 32) {
                const n: usize = @min(32, tokens - at);
                @memset(&some, 0);
                for (0..n * 4) |place| some[place * channels ..][0..16].* = self.latents[(at * 4 + place) * 16 ..][0..16].*;
                try d.put(raw + at * patch * 4, std.mem.sliceAsBytes(some[0 .. n * patch]));
            }
            try d.run(.convert, tokens * patch, .{ .p = .{ raw, in, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
            const m = try self.control.matrix("control_all_x_embedder.2-1.weight", width, patch);
            try m.apply(d, in, tokens, self.c, 0);
            try d.run(.bias, tokens * width, .{ .p = .{ self.c, try nn.vector(d, try f.tensor("control_all_x_embedder.2-1.bias", &.{width})), 0, 0, 0, 0 }, .n = .{ width, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try Transformer.fill(d, self.c, tokens, s.picture(), pad);
        }
        /// The layer of this stack beside the model's block `index`.
        fn of(index: usize) ?usize {
            if (index < refiners) return index;
            if (index < 2 * refiners) return null;
            return if (std.mem.indexOfScalar(usize, &beside, index - 2 * refiners)) |i| refiners + i else null;
        }
        /// Before the model's block `index` changes its x[n].
        pub fn ahead(self: *Run, d: *Device, index: usize, x: u64, n: u64, picture: u64, turned: u64) Error!void {
            const i = of(index) orelse return;
            const mark = d.used;
            defer d.used = mark;
            if (i == refiners) try copy(d, x + picture * width * 4, self.c + picture * width * 4, (n - picture) * width);
            if (i == 0 or i == refiners) {
                try self.through(d, &self.control.before[i / refiners], i, "before", n, self.c);
                try d.run(.add, n * width, .{ .p = .{ self.c, x, 0, 0, 0, 0 } });
            }
            var b = self.control.blocks[i];
            const f = &self.control.file;
            var at_buf: weights.Name = .{};
            const at = try prefix(&at_buf, i);
            var name: weights.Name = .{};
            b.q_norm = try nn.vector(d, try f.tensor(try name.of("{s}.attention.norm_q.weight", .{at}), &.{transformer.lanes}));
            b.k_norm = try nn.vector(d, try f.tensor(try name.of("{s}.attention.norm_k.weight", .{at}), &.{transformer.lanes}));
            b.norm1 = try nn.vector(d, try f.tensor(try name.of("{s}.attention_norm1.weight", .{at}), &.{width}));
            b.norm2 = try nn.vector(d, try f.tensor(try name.of("{s}.attention_norm2.weight", .{at}), &.{width}));
            b.forward1 = try nn.vector(d, try f.tensor(try name.of("{s}.ffn_norm1.weight", .{at}), &.{width}));
            b.forward2 = try nn.vector(d, try f.tensor(try name.of("{s}.ffn_norm2.weight", .{at}), &.{width}));
            try b.run(d, self.c, n, turned, &self.now[i]);
            try d.breathe();
        }
        /// After it.
        pub fn behind(self: *Run, d: *Device, index: usize, x: u64, n: u64) Error!void {
            const i = of(index) orelse return;
            const mark = d.used;
            defer d.used = mark;
            const y = try d.take(n * width * 4);
            try self.through(d, &self.control.after[i], i, "after", n, y);
            // x += y times one number for all.
            var ones: [width]f32 = @splat(1);
            const gain = try d.take(width * 4);
            try d.put(gain, std.mem.asBytes(&ones));
            @memset(&ones, self.strength);
            const share = try d.take(n * 4);
            var row: u64 = 0;
            while (row < n) : (row += width) try d.put(share + row * 4, std.mem.sliceAsBytes(ones[0..@intCast(@min(width, n - row))]));
            try d.run(.add_scaled, n * width, .{ .p = .{ x, y, share, gain, 0, 0 }, .n = .{ width, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        }
        /// c through a matrix and its bias.
        fn through(self: *Run, d: *Device, m: *const nn.Matrix, i: usize, comptime what: []const u8, n: u64, out: u64) Error!void {
            const mark = d.used;
            defer d.used = mark;
            var at_buf: weights.Name = .{};
            var name: weights.Name = .{};
            const bias = try nn.vector(d, try self.control.file.tensor(try name.of("{s}." ++ what ++ "_proj.bias", .{try prefix(&at_buf, i)}), &.{width}));
            const in = try d.take(n * width * device.width(d.operand));
            try d.run(.convert, n * width, .{ .p = .{ self.c, in, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try m.apply(d, in, n, out, 0);
            try d.run(.bias, n * width, .{ .p = .{ out, bias, 0, 0, 0, 0 }, .n = .{ width, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        }
        fn copy(d: *Device, from: u64, to: u64, values: u64) Error!void {
            try d.run(.convert, values, .{ .p = .{ from, to, 0, 0, 0, 0 } });
        }
    };
};
