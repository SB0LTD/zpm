//! Z-Image's transformer: a noisy picture, a time and an encoded prompt to
//! the direction in which the picture lies. Written after the reference in
//! Hugging Face's diffusers (transformer_z_image.py, Apache-2.0).
//!
//! The matrices are on the card as the file stores them (Q6_K, Q8_0, INT8,
//! FP8) and are unpacked one after the other each time.
const std = @import("std");
const device = @import("device.sig");
const weights = @import("weights.sig");
const nn = @import("nn.sig");
const text = @import("text_encoder.sig");
const lora = @import("lora.sig");
const Cache = @import("step_cache.sig").Cache;
const control = @import("control.sig");
const Device = device.Device;
const Error = nn.Error;

pub const width = 3840;
pub const hidden = 10240;
pub const heads = 30;
pub const lanes = 128;
pub const main_layers = 30;
pub const refiners = 2;
pub const blocks = refiners * 2 + main_layers;
/// Numbers of a token of the picture: 2 by 2 places of 16 channels.
pub const patch = 64;
pub const time_width = 256;
const epsilon = 1e-5;
/// Tokens come in groups of this many.
const group = 32;
/// Rows of the feed-forward part at a time.
const forward_rows = 1024;
/// Places a side, from the reference's table of turns.
pub const max_places = 512;

pub fn padded(n: usize) usize {
    return std.mem.alignForward(usize, n, group);
}

pub const Block = struct {
    qkv: nn.Matrix,
    out: nn.Matrix,
    w1: nn.Matrix,
    w2: nn.Matrix,
    w3: nn.Matrix,
    q_norm: u64 = 0,
    k_norm: u64 = 0,
    norm1: u64 = 0,
    norm2: u64 = 0,
    forward1: u64 = 0,
    forward2: u64 = 0,
    turn: ?weights.Tensor = null,
    turn_bias: ?weights.Tensor = null,

    fn matrices(self: *Block) [5]*nn.Matrix {
        return .{ &self.qkv, &self.out, &self.w1, &self.w2, &self.w3 };
    }

    /// x[n][width] f32, changed in place.
    pub fn run(b: *const Block, d: *Device, x: u64, n: u64, turned: u64, now: ?*const Turned) Error!void {
        const kind = device.width(d.operand);
        const mark = d.used;
        defer d.used = mark;
        var scale1: u64 = 0;
        var gate1: u64 = 0;
        var scale2: u64 = 0;
        var gate2: u64 = 0;
        if (now) |t| {
            scale1 = try d.take(@sizeOf(Turned));
            gate1 = scale1 + width * 4;
            scale2 = gate1 + width * 4;
            gate2 = scale2 + width * 4;
            try d.put(scale1, std.mem.asBytes(t));
        }
        {
            const inside = d.used;
            defer d.used = inside;
            const q = try d.take(3 * n * width * kind);
            const k = q + n * width * kind;
            const v = k + n * width * kind;
            {
                const deeper = d.used;
                defer d.used = deeper;
                const y = try d.take(n * 3 * width * 4);
                const rms = try d.take(n * heads * 4);
                const in = try d.take(n * width * kind);
                try nn.normed(d, x, n, width, epsilon, b.norm1, scale1, in);
                try b.qkv.apply(d, in, n, y, 0);
                for ([_]u64{ q, k }, [_]u64{ b.q_norm, b.k_norm }, 0..) |to, gain, i| {
                    try d.run(.row_rms, n * heads, .{ .p = .{ y + i * width * 4, rms, 0, 0, 0, 0 }, .n = .{ lanes, heads, 3 * width, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ epsilon, 0 } });
                    try d.run(.sort_heads, n * width, .{ .p = .{ y, rms, gain, turned, to, 0 }, .n = .{ lanes, heads, @intCast(i * width), 3 * width, @intCast(n), nn.number(d.operand), 0, 0, 0, 0 } });
                }
                try d.run(.sort_heads, n * width, .{ .p = .{ y, 0, 0, 0, v, 0 }, .n = .{ lanes, heads, 2 * width, 3 * width, @intCast(n), nn.number(d.operand), 0, 0, 0, 0 } });
            }
            const y = try d.take(n * width * 4);
            try (nn.Attention{ .q = q, .k = k, .v = v, .heads = heads, .lanes = lanes, .queries = n, .keys = n }).run(d, y);
            try d.run(.convert, n * width, .{ .p = .{ y, q, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try b.out.apply(d, q, n, y, 0);
            try nn.addNormed(d, x, y, n, width, epsilon, b.norm2, gate1);
        }
        const w1 = try b.w1.ready(d);
        const w3 = try b.w3.ready(d);
        const w2 = try b.w2.ready(d);
        const some: u64 = @min(n, forward_rows);
        const in = try d.take(some * width * kind);
        const y = try d.take(some * width * 4);
        var row: u64 = 0;
        while (row < n) : (row += some) {
            const rows: u64 = @min(some, n - row);
            const here = x + row * width * 4;
            try nn.normed(d, here, rows, width, epsilon, b.forward1, scale2, in);
            try nn.feedForward(d, in, rows, hidden, w1, w3, w2, y);
            try nn.addNormed(d, here, y, rows, width, epsilon, b.forward2, gate2);
        }
    }
};

/// The four rows by which the time changes a block.
pub const Turned = extern struct {
    scale1: [width]f32,
    gate1: [width]f32,
    scale2: [width]f32,
    gate2: [width]f32,
};

pub const Transformer = struct {
    pub const Kind = enum { noise, context, main };
    const count = blocks;

    file: weights.Model = .{},
    blocks: [count]Block = undefined,
    changes: lora.Set = .{},
    /// If set, `step` asks it what it may leave out.
    cache: ?*Cache = null,
    /// Where the matrices of the blocks start on the device; they lie in
    /// order, so that the last ones can make room and come back.
    first: u64 = 0,
    /// Blocks that stay on the device. The others' matrices are sent there
    /// from the file each time.
    kept: usize = count,
    loaded: usize = 0,
    x_weight: u64 = 0,
    x_bias: u64 = 0,
    x_pad: u64 = 0,
    text_gain: u64 = 0,
    text_weight: u64 = 0,
    text_bias: u64 = 0,
    text_pad: u64 = 0,
    last_weight: u64 = 0,
    last_bias: u64 = 0,

    pub fn open(self: *Transformer, bytes: []const u8) Error!void {
        try self.file.open(bytes);
        for (&self.blocks, 0..) |*b, i| {
            const f = &self.file;
            var prefix_buf: weights.Name = .{};
            const kind, const n = if (i < refiners) .{ "noise_refiner", i } else if (i < 2 * refiners) .{ "context_refiner", i - refiners } else .{ "layers", i - 2 * refiners };
            const at = try prefix_buf.of("{s}.{d}", .{ kind, n });
            var name: weights.Name = .{};
            b.* = .{
                .qkv = try joined(f, at),
                .out = try .open(f, try name.of("{s}.attention.out.weight", .{at}), width, width),
                .w1 = try .open(f, try name.of("{s}.feed_forward.w1.weight", .{at}), hidden, width),
                .w2 = try .open(f, try name.of("{s}.feed_forward.w2.weight", .{at}), width, hidden),
                .w3 = try .open(f, try name.of("{s}.feed_forward.w3.weight", .{at}), hidden, width),
            };
            if (i < refiners or i >= 2 * refiners) {
                b.turn = try f.tensor(try name.of("{s}.adaLN_modulation.0.weight", .{at}), &.{ 4 * width, time_width });
                b.turn_bias = try f.tensor(try name.of("{s}.adaLN_modulation.0.bias", .{at}), &.{4 * width});
            }
        }
    }

    /// Queries, keys and values: one matrix, or in diffusers' files three.
    fn joined(f: *const weights.Model, at: []const u8) Error!nn.Matrix {
        var name: weights.Name = .{};
        if (f.names != .diffusers) return nn.Matrix.open(f, try name.of("{s}.attention.qkv.weight", .{at}), 3 * width, width);
        const square = [_]u64{ width, width };
        const q = try f.tensor(try name.of("{s}.attention.to_q.weight", .{at}), &square);
        const k = try f.tensor(try name.of("{s}.attention.to_k.weight", .{at}), &square);
        const v = try f.tensor(try name.of("{s}.attention.to_v.weight", .{at}), &square);
        return .{ .from = q, .rest = .{ k, v }, .outputs = 3 * width, .inputs = width };
    }

    /// Bytes on the device for the matrices.
    pub fn matrixBytes(self: *Transformer) u64 {
        var sum: u64 = 0;
        for (&self.blocks) |*b| for (b.matrices()) |m| {
            sum += m.bytes();
        };
        return sum;
    }

    /// Everything but the matrices; then `load` can be called.
    pub fn place(self: *Transformer, d: *Device) Error!void {
        const f = &self.file;
        for (&self.blocks, 0..) |*b, i| {
            var prefix_buf: weights.Name = .{};
            const kind, const n = if (i < refiners) .{ "noise_refiner", i } else if (i < 2 * refiners) .{ "context_refiner", i - refiners } else .{ "layers", i - 2 * refiners };
            const at = try prefix_buf.of("{s}.{d}", .{ kind, n });
            var name: weights.Name = .{};
            b.q_norm = try nn.vector(d, try f.tensor(try name.of("{s}.attention.q_norm.weight", .{at}), &.{lanes}));
            b.k_norm = try nn.vector(d, try f.tensor(try name.of("{s}.attention.k_norm.weight", .{at}), &.{lanes}));
            b.norm1 = try nn.vector(d, try f.tensor(try name.of("{s}.attention_norm1.weight", .{at}), &.{width}));
            b.norm2 = try nn.vector(d, try f.tensor(try name.of("{s}.attention_norm2.weight", .{at}), &.{width}));
            b.forward1 = try nn.vector(d, try f.tensor(try name.of("{s}.ffn_norm1.weight", .{at}), &.{width}));
            b.forward2 = try nn.vector(d, try f.tensor(try name.of("{s}.ffn_norm2.weight", .{at}), &.{width}));
        }
        self.x_weight = try self.small(d, "x_embedder.weight", width, patch);
        self.x_bias = try nn.vector(d, try f.tensor("x_embedder.bias", &.{width}));
        self.x_pad = try nn.vector(d, try f.tensor("x_pad_token", &.{ 1, width }));
        self.text_gain = try nn.vector(d, try f.tensor("cap_embedder.0.weight", &.{text.width}));
        self.text_weight = try self.small(d, "cap_embedder.1.weight", width, text.width);
        self.text_bias = try nn.vector(d, try f.tensor("cap_embedder.1.bias", &.{width}));
        self.text_pad = try nn.vector(d, try f.tensor("cap_pad_token", &.{ 1, width }));
        self.last_weight = try self.small(d, "final_layer.linear.weight", patch, width);
        self.last_bias = try nn.vector(d, try f.tensor("final_layer.linear.bias", &.{patch}));
        self.first = d.base + d.used;
        self.loaded = 0;
    }
    /// Keeps as many blocks as leave `room` free, at most `most`, and gives
    /// back where the free part starts.
    pub fn keep(self: *Transformer, d: *const Device, most: usize, room: u64) u64 {
        // The processor uses the file itself.
        if (d.card == null) return self.first - d.base;
        var at = self.first - d.base;
        self.kept = for (self.blocks[0..most], 0..) |*b, i| {
            var bytes: u64 = 0;
            for (b.matrices()) |m| bytes += m.bytes();
            if (at + bytes + room > d.size) break i;
            at += bytes;
        } else most;
        self.loaded = @min(self.loaded, self.kept);
        for (self.blocks[self.kept..]) |*b| for (b.matrices()) |m| {
            m.place = 0;
        };
        return at;
    }
    /// Looks through the matrices that are not kept.
    pub fn checkRest(self: *Transformer, pool: anytype) Error!void {
        for (self.blocks[self.kept..]) |*b| for (b.matrices()) |m| {
            try m.check(pool, "a matrix of the picture model");
            m.done();
        };
    }
    /// After the parts of `changes` were put on the device.
    pub fn changed(self: *Transformer) void {
        for (&self.blocks, 0..) |*b, i| for (b.matrices(), 0..) |m, k| {
            m.added = self.changes.of(i, k);
        };
    }
    fn small(self: *Transformer, d: *Device, name: []const u8, outputs: u64, inputs: u64) Error!u64 {
        var m: nn.Matrix = try .open(&self.file, name, outputs, inputs);
        return m.unpack(d);
    }

    /// Puts the matrices of the next block on the device. False: all are there.
    /// `checked`: look for damage first.
    pub fn load(self: *Transformer, d: *Device, checked: bool) Error!bool {
        if (self.loaded >= self.kept) return false;
        var at = self.first;
        for (self.blocks[0..self.loaded]) |*b| for (b.matrices()) |m| {
            at += m.bytes();
        };
        // The disk works ahead by two blocks.
        for (self.blocks[self.loaded..@min(self.kept, self.loaded + 3)], 0..) |*b, i| {
            if (i == 2 or self.loaded == 0) for (b.matrices()) |m| m.soon();
        }
        for (self.blocks[self.loaded].matrices()) |m| {
            if (checked) try m.check(d.pool, "a matrix of the picture model");
            try m.keep(d, at);
            m.done();
            at += m.bytes();
        }
        self.loaded += 1;
        return true;
    }
    pub fn part(self: *const Transformer) f32 {
        return if (self.kept == 0) 1 else @as(f32, @floatFromInt(self.loaded)) / @as(f32, @floatFromInt(self.kept));
    }
    /// The last blocks' memory is used for something else from `place` on:
    /// `load` brings them back.
    pub fn yield(self: *Transformer, d: *const Device, from: u64) void {
        if (d.card == null) return;
        var at = self.first;
        for (&self.blocks, 0..) |*b, i| {
            for (b.matrices()) |m| at += m.bytes();
            if (at > from) {
                self.loaded = @min(self.loaded, i);
                return;
            }
        }
    }

    /// What a time does to every block, worked out on the processor.
    pub const Time = struct {
        blocks: [count]Turned = undefined,
        last: [width]f32 = undefined,
        embedded: [time_width]f32 = undefined,
    };

    /// `t`: 0 for noise, 1 for the finished picture.
    pub fn time(self: *const Transformer, pool: anytype, t: f64, out: *Time) Error!void {
        const f = &self.file;
        const middle = 1024;
        var waves: [time_width]f32 = undefined;
        for (0..time_width / 2) |i| {
            // As the reference does it, in f32.
            const power: f32 = -@as(f32, @floatCast(@log(@as(f64, 10000)))) * @as(f32, @floatFromInt(i)) / (time_width / 2);
            const angle = @as(f32, @floatCast(t * 1000)) * @exp(power);
            waves[i] = @cos(angle);
            waves[time_width / 2 + i] = @sin(angle);
        }
        var between: [middle]f32 = undefined;
        const w0 = try f.tensor("t_embedder.mlp.0.weight", &.{ middle, time_width });
        const b0 = try f.tensor("t_embedder.mlp.0.bias", &.{middle});
        b0.read(0, &between);
        for (&between, 0..) |*y, o| {
            y.* += w0.dot(o * time_width, &waves);
            y.* = y.* / (1 + @exp(-y.*));
        }
        var embedded: [time_width]f32 = undefined;
        const w2 = try f.tensor("t_embedder.mlp.2.weight", &.{ time_width, middle });
        const b2 = try f.tensor("t_embedder.mlp.2.bias", &.{time_width});
        b2.read(0, &embedded);
        for (&embedded, 0..) |*y, o| {
            y.* += w2.dot(o * middle, &between);
        }
        out.embedded = embedded;
        var bent: [time_width]f32 = undefined;
        for (&bent, embedded) |*y, x| y.* = x / (1 + @exp(-x));
        const last = try f.tensor("final_layer.adaLN_modulation.1.weight", &.{ width, time_width });
        (try f.tensor("final_layer.adaLN_modulation.1.bias", &.{width})).read(0, &out.last);
        for (&out.last, 0..) |*y, o| {
            y.* += 1 + last.dot(o * time_width, &bent);
        }
        turnAll(pool, &self.blocks, &embedded, &self.changes, &out.blocks);
    }
    /// What the time does to each of `list`.
    pub fn turnAll(pool: anytype, list: []const Block, embedded: *const [time_width]f32, changes: ?*const lora.Set, out: []Turned) void {
        const Job = struct {
            blocks: []const Block,
            out: []Turned,
            in: *const [time_width]f32,
            changes: ?*const lora.Set,
            pub fn run(j: *const @This(), i: usize) void {
                const w = j.blocks[i].turn orelse return;
                const all: *[4 * width]f32 = @ptrCast(&j.out[i]);
                const bias = j.blocks[i].turn_bias.?;
                if (j.changes) |c| c.turn(i, &w, j.in, all) else {
                    for (all, 0..) |*y, o| y.* = w.dot(o * time_width, j.in);
                }
                var some: [width]f32 = undefined;
                for (0..4) |k| {
                    bias.read(k * width, &some);
                    for (all[k * width ..][0..width], some) |*y, x| y.* += x;
                }
                const turned = &j.out[i];
                for (&turned.scale1) |*x| x.* += 1;
                for (&turned.scale2) |*x| x.* += 1;
                for (&turned.gate1) |*x| x.* = std.math.tanh(x.*);
                for (&turned.gate2) |*x| x.* = std.math.tanh(x.*);
            }
        };
        pool.each(list.len, &Job{ .blocks = list, .out = out, .in = embedded, .changes = changes });
    }

    /// A picture's shape in tokens, and the prompt's.
    pub const Shape = struct {
        high: usize,
        wide: usize,
        words: usize,

        pub fn tokens(s: Shape) usize {
            return s.high * s.wide;
        }
        pub fn picture(s: Shape) usize {
            return padded(s.tokens());
        }
        pub fn all(s: Shape) usize {
            return s.picture() + padded(s.words);
        }
    };

    /// Memory that `step` needs at most on the card, beside what stays.
    pub fn stepBytes(self: *const Transformer, d: *const Device, s: Shape) u64 {
        const n: u64 = s.all();
        const kind = device.width(d.operand);
        // A matrix as it comes from the file.
        var sent: u64 = hidden * width;
        if (self.kept < count) for ([_]nn.Matrix{ self.blocks[count - 1].qkv, self.blocks[count - 1].w1 }) |m| switch (m.from.kind) {
            .i8, .f8, .f8_wide => sent = @max(sent, m.mostSent()),
            else => {},
        };
        // Matrices as f32 or in the products' kind; the processor takes them
        // as they are, and rounds what goes in.
        const folded = d.card == null and d.stored and self.changes.part_count == 0;
        const square: u64 = if (folded) n * width * 2 else 3 * width * width * kind;
        const long: u64 = if (folded) @as(u64, @min(n, forward_rows)) * hidden * 2 else 3 * hidden * width * kind;
        const scores: u64 = if (d.card == null) n * width * 4 + (512 << 20) else 0;
        const attention = @max(n * width * (3 * kind + 12 + kind) + square + n * heads * 4, n * width * 3 * kind + scores);
        const forward = long + @min(n, forward_rows) * nn.forwardBytes(d, width, hidden) + n * 4;
        return n * width * 4 + @sizeOf(Turned) + width * 4 + @max(attention, forward) + (4 << 20) +
            @as(u64, if (self.changes.part_count != 0) nn.added_room + self.changes.more else 0) + @as(u64, if (self.kept < count) sent else 0);
    }

    /// Turns for every token: the picture's first, then the prompt's.
    pub fn turns(d: *Device, s: Shape) Error!u64 {
        const to = try d.take(s.all() * lanes / 2 * 8);
        try turnsTo(d, s, to);
        return to;
    }
    pub fn turnsTo(d: *Device, s: Shape, to: u64) Error!void {
        const words: u32 = @intCast(padded(s.words));
        for (0..s.all()) |i| {
            const p: [3]u32 = if (i < s.tokens())
                .{ words + 1, @intCast(i / s.wide), @intCast(i % s.wide) }
            else if (i < s.picture()) .{ 0, 0, 0 } else .{ @intCast(i - s.picture() + 1), 0, 0 };
            var line: [lanes / 2][2]f32 = undefined;
            var at: usize = 0;
            for (p, [_]usize{ 32, 48, 48 }) |place_, axis| {
                for (0..axis / 2) |k| {
                    const angle: f32 = @floatCast(@as(f64, @floatFromInt(place_)) / std.math.pow(f64, 256, @as(f64, @floatFromInt(2 * k)) / @as(f64, @floatFromInt(axis))));
                    line[at] = .{ @cos(angle), @sin(angle) };
                    at += 1;
                }
            }
            try d.put(to + i * @sizeOf(@TypeOf(line)), std.mem.asBytes(&line));
        }
    }

    /// The encoded prompt, made ready once for all steps.
    /// from[words][text.width] to out[padded(words)][width], f32.
    pub fn prompt(self: *Transformer, d: *Device, from: u64, s: Shape, turned: u64, out: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const n = padded(s.words);
        const in = try d.take(n * text.width * device.width(d.operand));
        try nn.normed(d, from, s.words, text.width, epsilon, self.text_gain, 0, in);
        try d.multiply(.{ .rows = s.words, .inner = text.width, .columns = width, .x = in, .w = self.text_weight, .out = out });
        try d.run(.bias, s.words * width, .{ .p = .{ out, self.text_bias, 0, 0, 0, 0 }, .n = .{ width, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        try fill(d, out, s.words, n, self.text_pad);
        for (0..refiners) |i| {
            try self.blocks[refiners + i].run(d, out, n, turned + s.picture() * lanes / 2 * 8, null);
            try d.breathe();
        }
    }
    pub fn fill(d: *Device, x: u64, from: usize, to: usize, row: u64) Error!void {
        for (from..to) |i| try d.run(.convert, width, .{ .p = .{ row, x + i * width * 4, 0, 0, 0, 0 } });
    }

    /// One look at the picture: x[token][patch] on the processor to
    /// out[token][patch], the way from the noise to the picture.
    pub fn step(self: *Transformer, d: *Device, latents: []const f32, s: Shape, now: *const Time, turned: u64, words: u64, guide: ?*control.Control.Run, out: []f32) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const tokens = s.tokens();
        const picture = s.picture();
        const kind = device.width(d.operand);
        const x = try d.take(s.all() * width * 4);
        {
            const inside = d.used;
            defer d.used = inside;
            const raw = try d.take(tokens * patch * 4);
            const in = try d.take(tokens * patch * kind);
            try d.put(raw, std.mem.sliceAsBytes(latents[0 .. tokens * patch]));
            try d.run(.convert, tokens * patch, .{ .p = .{ raw, in, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try d.multiply(.{ .rows = tokens, .inner = patch, .columns = width, .x = in, .w = self.x_weight, .out = x });
            try d.run(.bias, tokens * width, .{ .p = .{ x, self.x_bias, 0, 0, 0, 0 }, .n = .{ width, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            try fill(d, x, tokens, picture, self.x_pad);
        }
        if (guide) |g| try g.begin(d, s, self.x_pad);
        for (0..refiners) |i| {
            if (guide) |g| try g.ahead(d, i, x, picture, picture, turned);
            try self.blocks[i].run(d, x, picture, turned, &now.blocks[i]);
            if (guide) |g| try g.behind(d, i, x, picture);
            try d.breathe();
        }
        try d.run(.convert, padded(s.words) * width, .{ .p = .{ words, x + picture * width * 4, 0, 0, 0, 0 } });
        const numbers = s.all() * width;
        for (2 * refiners..count) |i| {
            const first = i == 2 * refiners;
            if (first) if (self.cache) |c| try c.before(d, x, numbers);
            if (guide) |g| try g.ahead(d, i, x, s.all(), picture, turned);
            try self.blocks[i].run(d, x, s.all(), turned, &now.blocks[i]);
            if (guide) |g| try g.behind(d, i, x, s.all());
            try d.breathe();
            if (first) if (self.cache) |c| if (try c.enough(d, x, numbers)) break;
        } else if (self.cache) |c| try c.after(d, x, numbers);
        const moments = try d.take(tokens * 8);
        const scale = try d.take(width * 4);
        const in = try d.take(tokens * width * kind);
        const y = try d.take(tokens * patch * 4);
        try d.put(scale, std.mem.sliceAsBytes(&now.last));
        try d.run(.row_moments, tokens, .{ .p = .{ x, moments, 0, 0, 0, 0 }, .n = .{ width, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ 1e-6, 0 } });
        try d.run(.centred, tokens * width, .{ .p = .{ x, moments, scale, in, 0, 0 }, .n = .{ width, nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try d.multiply(.{ .rows = tokens, .inner = width, .columns = patch, .x = in, .w = self.last_weight, .out = y });
        try d.run(.bias, tokens * patch, .{ .p = .{ y, self.last_bias, 0, 0, 0, 0 }, .n = .{ patch, 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
        try d.get(std.mem.sliceAsBytes(out[0 .. tokens * patch]), y);
    }

};
