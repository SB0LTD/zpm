//! From latents to a picture and back: the autoencoder of Z-Image (that of
//! Flux.1), written after diffusers' AutoencoderKL (Apache-2.0).
//!
//! Pictures lie as [y][x][channel]. A convolution is a product of matrices:
//! kernels.around writes what each pixel sees as a row, a stripe of lines at
//! a time. Its weights go to the device when they are needed. Between two
//! convolutions numbers are kept as f16 on the card; the reference keeps
//! fewer bits (bf16).
const std = @import("std");
const device = @import("device.sig");
const weights = @import("weights.sig");
const nn = @import("nn.sig");
const Device = device.Device;
const Type = device.Type;
const Error = nn.Error;

pub const channels = 16;
/// Pixels a side for one place of the latents.
pub const factor = 8;
pub const scaling = 0.3611;
pub const shift = 0.1159;
const groups = 32;
const epsilon = 1e-6;

/// A picture on the device.
const Map = struct { at: u64, high: u64, wide: u64, deep: u64, kind: Type };

/// Two ends of a free piece of memory: what is made from one end's picture is
/// put at the other end, so that nothing has to be moved.
const Room = struct {
    low: u64,
    high: u64,
    at_low: bool = false,

    fn next(r: *Room, bytes: u64) Error!u64 {
        const whole = std.mem.alignForward(u64, bytes, 256);
        if (whole > r.high - r.low) return error.OutOfMemory;
        r.at_low = !r.at_low;
        return if (r.at_low) r.low else r.high - whole;
    }
};

pub const Vae = struct {
    file: weights.Safetensors = .{},

    pub fn open(self: *Vae, bytes: []const u8) Error!void {
        try self.file.open(bytes);
        // One of each end shows whether it is the right file.
        _ = try self.file.tensor("decoder.conv_in.weight", &.{ 512, channels, 3, 3 });
        _ = try self.file.tensor("decoder.conv_out.weight", &.{ 3, 128, 3, 3 });
        _ = try self.file.tensor("encoder.conv_out.weight", &.{ 2 * channels, 512, 3, 3 });
    }

    /// Memory `decode` takes: the widest part, where 256 channels of the
    /// whole picture meet 128 and 128 more.
    pub fn decodeBytes(d: *const Device, high: u64, wide: u64) u64 {
        const pixels = high * wide * factor * factor;
        return @max(pixels * (256 + 128 + 128) * device.width(d.fine()), high * wide * 512 * 4 * 6 + (160 << 20)) + (192 << 20);
    }
    pub fn encodeBytes(d: *const Device, high: u64, wide: u64) u64 {
        const pixels = high * wide * factor * factor;
        return @max(pixels * (128 * 3) * device.width(d.fine()), high * wide * 512 * 4 * 6 + (160 << 20)) + (192 << 20);
    }

    const Around = struct {
        /// Normed by its groups, then silu.
        norm: ?[]const u8 = null,
        /// Added to the result, itself or through a 1x1 convolution.
        add: ?Map = null,
        shortcut: ?[]const u8 = null,
        step: u32 = 1,
        zoom: u32 = 1,
        /// f32 instead of what is kept.
        kind: ?Type = null,
    };

    /// A 3x3 convolution into `to`.
    fn conv(self: *Vae, d: *Device, name: []const u8, x: Map, out_deep: u64, to: u64, how: Around) Error!Map {
        const mark = d.used;
        defer d.used = mark;
        const kind = d.fine();
        const out_kind = how.kind orelse kind;
        const high = x.high * how.zoom / how.step;
        const wide = x.wide * how.zoom / how.step;
        // What came in with all its bits is met with all of them.
        const narrow = if (x.kind == .f32) .f32 else d.fine();
        const norm = if (how.norm) |n| try self.groupNorm(d, n, x) else 0;
        const w = try self.filters(d, name, out_deep, x.deep, 3, narrow);
        const bias = try self.vector(d, name, "bias", out_deep);
        const w1 = if (how.shortcut) |n| try self.filters(d, n, out_deep, how.add.?.deep, 1, narrow) else 0;
        const bias1 = if (how.shortcut) |n| try self.vector(d, n, "bias", out_deep) else 0;
        const seen = 9 * x.deep;
        const lines = std.math.clamp((96 << 20) / (wide * (seen + out_deep) * 4), 1, high);
        const gathered = try d.take(lines * wide * seen * device.width(narrow));
        const y = try d.take(lines * wide * out_deep * 4);
        const y1 = if (w1 != 0) try d.take(lines * wide * out_deep * 4) else 0;
        const raw1 = if (w1 != 0) try d.take(lines * wide * how.add.?.deep * device.width(narrow)) else 0;
        var line: u64 = 0;
        while (line < high) : (line += lines) {
            const some = @min(lines, high - line);
            const pixels = some * wide;
            try d.run(.around, pixels * seen, .{
                .p = .{ x.at, norm, gathered, 0, 0, 0 },
                .n = .{ @intCast(x.wide), @intCast(x.high), @intCast(x.deep), nn.number(x.kind), @intCast(line), how.step, how.zoom, @intCast(wide), nn.number(narrow), 0 },
            });
            try d.multiply(.{ .rows = pixels, .inner = seen, .columns = out_deep, .x = gathered, .w = w, .out = y, .kind = narrow });
            var other: u64 = 0;
            var other_kind = kind;
            if (how.add) |a| {
                const skipped = line * wide * a.deep;
                other = a.at + skipped * device.width(kind);
                if (w1 != 0) {
                    try d.run(.convert, pixels * a.deep, .{ .p = .{ other, raw1, 0, 0, 0, 0 }, .n = .{ nn.number(kind), nn.number(narrow), 0, 0, 0, 0, 0, 0, 0, 0 } });
                    try d.multiply(.{ .rows = pixels, .inner = a.deep, .columns = out_deep, .x = raw1, .w = w1, .out = y1, .kind = narrow });
                    try d.run(.bias, pixels * out_deep, .{ .p = .{ y1, bias1, 0, 0, 0, 0 }, .n = .{ @intCast(out_deep), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
                    other = y1;
                    other_kind = .f32;
                }
            }
            try d.run(.finish, pixels * out_deep, .{
                .p = .{ y, bias, other, to + line * wide * out_deep * device.width(out_kind), 0, 0 },
                .n = .{ @intCast(out_deep), nn.number(other_kind), nn.number(out_kind), 0, 0, 0, 0, 0, 0, 0 },
            });
        }
        try d.breathe();
        return .{ .at = to, .high = high, .wide = wide, .deep = out_deep, .kind = out_kind };
    }

    fn filters(self: *Vae, d: *Device, name: []const u8, outputs: u64, inputs: u64, side: u64, kind: Type) Error!u64 {
        var full: weights.Name = .{};
        const t = if (side == 0)
            try self.file.tensor(try full.of("{s}.weight", .{name}), &.{ outputs, inputs })
        else
            try self.file.tensor(try full.of("{s}.weight", .{name}), &.{ outputs, inputs, side, side });
        const places = @max(1, side * side);
        const to = try d.take(t.values * device.width(kind));
        const mark = d.used;
        defer d.used = mark;
        const raw = try d.take(t.bytes.len);
        try d.put(raw, t.bytes);
        try d.run(.filter, t.values, .{ .p = .{ raw, to, 0, 0, 0, 0 }, .n = .{ @intCast(inputs), @intCast(places), nn.number(t.kind), nn.number(kind), 0, 0, 0, 0, 0, 0 } });
        return to;
    }
    fn vector(self: *Vae, d: *Device, name: []const u8, comptime what: []const u8, len: u64) Error!u64 {
        var full: weights.Name = .{};
        return nn.vector(d, try self.file.tensor(try full.of("{s}." ++ what, .{name}), &.{len}));
    }

    /// Factor and shift for each channel, from the numbers of its group.
    fn groupNorm(self: *Vae, d: *Device, name: []const u8, x: Map) Error!u64 {
        const to = try d.take(x.deep * 8);
        const mark = d.used;
        defer d.used = mark;
        const part_lines = 256;
        var sums: [groups][2]f64 = @splat(.{ 0, 0 });
        var lines: [part_lines][groups][2]f32 = undefined;
        const out = try d.take(@sizeOf(@TypeOf(lines)));
        var line: u64 = 0;
        while (line < x.high) : (line += part_lines) {
            const some: usize = @intCast(@min(part_lines, x.high - line));
            try d.run(.group_sums, some * groups, .{ .p = .{ x.at, out, 0, 0, 0, 0 }, .n = .{ @intCast(x.wide), @intCast(x.deep), groups, nn.number(x.kind), @intCast(line), 0, 0, 0, 0, 0 } });
            try d.get(std.mem.sliceAsBytes(lines[0..some]), out);
            for (lines[0..some]) |*l| for (&sums, l) |*s, v| {
                s[0] += v[0];
                s[1] += v[1];
            };
        }
        var full: weights.Name = .{};
        const gain = try self.file.tensor(try full.of("{s}.weight", .{name}), &.{x.deep});
        const offset = try self.file.tensor(try full.of("{s}.bias", .{name}), &.{x.deep});
        var g: [512]f32 = undefined;
        var o: [512]f32 = undefined;
        var both: [512][2]f32 = undefined;
        const deep: usize = @intCast(x.deep);
        gain.read(0, g[0..deep]);
        offset.read(0, o[0..deep]);
        const size = deep / groups;
        const n: f64 = @floatFromInt(x.high * x.wide * size);
        for (0..deep) |c| {
            const s = sums[c / size];
            const mean = s[0] / n;
            const by = @as(f64, g[c]) / @sqrt(@max(0, s[1] / n - mean * mean) + epsilon);
            both[c] = .{ @floatCast(by), @floatCast(@as(f64, o[c]) - mean * by) };
        }
        try d.put(to, std.mem.sliceAsBytes(both[0..deep]));
        return to;
    }

    fn resnet(self: *Vae, d: *Device, room: *Room, name: []const u8, x: Map, out_deep: u64) Error!Map {
        const kind = device.width(d.fine());
        var a: weights.Name = .{};
        var b: weights.Name = .{};
        var c: weights.Name = .{};
        const size = x.high * x.wide * out_deep * kind;
        const to = try room.next(size);
        // Between the two ends: the first convolution's result, then work.
        const mark = d.used;
        const middle = try self.between(d, room, x, to, size);
        defer {
            d.used = mark;
            middle.restore(d);
        }
        const first = try d.take(size);
        const h = try self.conv(d, try a.of("{s}.conv1", .{name}), x, out_deep, first, .{ .norm = try b.of("{s}.norm1", .{name}) });
        return self.conv(d, try a.of("{s}.conv2", .{name}), h, out_deep, to, .{
            .norm = try b.of("{s}.norm2", .{name}),
            .add = x,
            .shortcut = if (x.deep != out_deep) try c.of("{s}.conv_shortcut", .{name}) else null,
        });
    }

    /// Lets `take` work in what lies between a picture and the place of the next.
    const Between = struct {
        size: u64,
        fn restore(b: Between, d: *Device) void {
            d.size = b.size;
        }
    };
    fn between(_: *Vae, d: *Device, room: *const Room, x: Map, to: u64, bytes: u64) Error!Between {
        const x_bytes = std.mem.alignForward(u64, x.high * x.wide * x.deep * device.width(x.kind), 256);
        const low, const high = if (room.at_low) .{ to + std.mem.alignForward(u64, bytes, 256), x.at } else .{ x.at + x_bytes, to };
        if (low > high) return error.OutOfMemory;
        const old: Between = .{ .size = d.size };
        d.used = low - d.base;
        d.size = high - d.base;
        return old;
    }

    /// `conv` into the other end of the room.
    fn alone(self: *Vae, d: *Device, room: *Room, name: []const u8, x: Map, out_deep: u64, how: Around) Error!Map {
        const pixels = x.high * how.zoom / how.step * (x.wide * how.zoom / how.step);
        const size = pixels * out_deep * device.width(how.kind orelse d.fine());
        const to = try room.next(size);
        const mark = d.used;
        const middle = try self.between(d, room, x, to, size);
        defer {
            d.used = mark;
            middle.restore(d);
        }
        return self.conv(d, name, x, out_deep, to, how);
    }

    /// Every place looks at every other once.
    fn attention(self: *Vae, d: *Device, room: *Room, name: []const u8, x: Map) Error!Map {
        const kind = d.fine();
        const n = x.high * x.wide;
        const deep = x.deep;
        const size = n * deep * device.width(kind);
        const to = try room.next(size);
        const mark = d.used;
        const middle = try self.between(d, room, x, to, size);
        defer {
            d.used = mark;
            middle.restore(d);
        }
        const plain = d.operand;
        defer d.operand = plain;
        const narrow = d.fine();
        d.operand = narrow;
        const wide = device.width(narrow);
        var a: weights.Name = .{};
        const in = try d.take(n * deep * wide);
        {
            const inside = d.used;
            defer d.used = inside;
            const norm = try self.groupNorm(d, try a.of("{s}.group_norm", .{name}), x);
            try d.run(.normed, n * deep, .{ .p = .{ x.at, norm, in, 0, 0, 0 }, .n = .{ @intCast(deep), nn.number(kind), nn.number(narrow), 0, 0, 0, 0, 0, 0, 0 } });
        }
        const y = try d.take(n * deep * 4);
        var made: [3]u64 = undefined;
        for (&made, [_][]const u8{ "to_q", "to_k", "to_v" }) |*m, part| {
            m.* = try d.take(n * deep * wide);
            try self.linear(d, try a.of("{s}.{s}", .{ name, part }), in, n, deep, y);
            try d.run(.convert, n * deep, .{ .p = .{ y, m.*, 0, 0, 0, 0 }, .n = .{ 0, nn.number(narrow), 0, 0, 0, 0, 0, 0, 0, 0 } });
        }
        try (nn.Attention{ .q = made[0], .k = made[1], .v = made[2], .heads = 1, .lanes = deep, .queries = n, .keys = n, .room = 64 << 20 }).run(d, y);
        try d.run(.convert, n * deep, .{ .p = .{ y, in, 0, 0, 0, 0 }, .n = .{ 0, nn.number(narrow), 0, 0, 0, 0, 0, 0, 0, 0 } });
        try self.linear(d, try a.of("{s}.to_out.0", .{name}), in, n, deep, y);
        const zero = try d.take(deep * 4);
        const nothing: [512]f32 = @splat(0);
        try d.put(zero, std.mem.sliceAsBytes(nothing[0..@intCast(deep)]));
        try d.run(.finish, n * deep, .{ .p = .{ y, zero, x.at, to, 0, 0 }, .n = .{ @intCast(deep), nn.number(kind), nn.number(kind), 0, 0, 0, 0, 0, 0, 0 } });
        try d.breathe();
        return .{ .at = to, .high = x.high, .wide = x.wide, .deep = deep, .kind = kind };
    }
    fn linear(self: *Vae, d: *Device, name: []const u8, x: u64, rows: u64, deep: u64, out: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const w = try self.filters(d, name, deep, deep, 0, d.fine());
        const bias = try self.vector(d, name, "bias", deep);
        try d.multiply(.{ .rows = rows, .inner = deep, .columns = deep, .x = x, .w = w, .out = out, .kind = d.fine() });
        try d.run(.bias, rows * deep, .{ .p = .{ out, bias, 0, 0, 0, 0 }, .n = .{ @intCast(deep), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    }

    /// The first picture keeps all its bits: with pixels rounded to f16 the
    /// encoder's own reference comes out 3 percent different.
    fn start(d: *Device, room: *Room, from: []const f32, high: u64, wide: u64, deep: u64) Error!Map {
        const to = try room.next(high * wide * deep * 4);
        try d.put(to, std.mem.sliceAsBytes(from));
        try d.breathe();
        return .{ .at = to, .high = high, .wide = wide, .deep = deep, .kind = .f32 };
    }

    /// latents[high][wide][16], as the transformer knows them, to
    /// out[8 high][8 wide][3], about -1 to 1. Uses all of the device's free
    /// memory. `latents` is changed.
    pub fn decode(self: *Vae, d: *Device, latents: []f32, high: u64, wide: u64, out: []f32) Error!void {
        for (latents) |*x| x.* = x.* / scaling + shift;
        var room: Room = .{ .low = d.base + std.mem.alignForward(u64, d.used, 256), .high = d.base + std.mem.alignBackward(u64, d.size, 256) };
        var name: weights.Name = .{};
        var x = try start(d, &room, latents, high, wide, channels);
        x = try self.alone(d, &room, "decoder.conv_in", x, 512, .{});
        x = try self.resnet(d, &room, "decoder.mid_block.resnets.0", x, 512);
        x = try self.attention(d, &room, "decoder.mid_block.attentions.0", x);
        x = try self.resnet(d, &room, "decoder.mid_block.resnets.1", x, 512);
        for ([_]u64{ 512, 512, 256, 128 }, 0..) |deep, i| {
            for (0..3) |k| x = try self.resnet(d, &room, try name.of("decoder.up_blocks.{d}.resnets.{d}", .{ i, k }), x, deep);
            if (i < 3) x = try self.alone(d, &room, try name.of("decoder.up_blocks.{d}.upsamplers.0.conv", .{i}), x, deep, .{ .zoom = 2 });
        }
        x = try self.alone(d, &room, "decoder.conv_out", x, 3, .{ .norm = "decoder.conv_norm_out", .kind = .f32 });
        try d.get(std.mem.sliceAsBytes(out[0..@intCast(x.high * x.wide * 3)]), x.at);
    }

    /// pixels[8 high][8 wide][3], -1 to 1, to latents[high][wide][16]: the
    /// middle of what the encoder thinks possible.
    pub fn encode(self: *Vae, d: *Device, pixels: []const f32, high: u64, wide: u64, out: []f32) Error!void {
        var room: Room = .{ .low = d.base + std.mem.alignForward(u64, d.used, 256), .high = d.base + std.mem.alignBackward(u64, d.size, 256) };
        var name: weights.Name = .{};
        var x = try start(d, &room, pixels, high * factor, wide * factor, 3);
        x = try self.alone(d, &room, "encoder.conv_in", x, 128, .{});
        for ([_]u64{ 128, 256, 512, 512 }, 0..) |deep, i| {
            for (0..2) |k| x = try self.resnet(d, &room, try name.of("encoder.down_blocks.{d}.resnets.{d}", .{ i, k }), x, deep);
            if (i < 3) x = try self.alone(d, &room, try name.of("encoder.down_blocks.{d}.downsamplers.0.conv", .{i}), x, deep, .{ .step = 2 });
        }
        x = try self.resnet(d, &room, "encoder.mid_block.resnets.0", x, 512);
        x = try self.attention(d, &room, "encoder.mid_block.attentions.0", x);
        x = try self.resnet(d, &room, "encoder.mid_block.resnets.1", x, 512);
        x = try self.alone(d, &room, "encoder.conv_out", x, 2 * channels, .{ .norm = "encoder.conv_norm_out", .kind = .f32 });
        const Both = [2 * channels]f32;
        var row: [512]Both = undefined;
        for (0..@intCast(high)) |line| {
            var from: usize = 0;
            while (from < wide) : (from += row.len) {
                const some: usize = @intCast(@min(row.len, wide - from));
                try d.get(std.mem.sliceAsBytes(row[0..some]), x.at + (line * wide + from) * @sizeOf(Both));
                for (row[0..some], from..) |*p, place| for (p[0..channels], out[(line * @as(usize, @intCast(wide)) + place) * channels ..][0..channels]) |v, *o| {
                    o.* = (v - shift) * scaling;
                };
            }
        }
    }
};
