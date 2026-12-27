//! From latents to a picture and back: the autoencoders of Z-Image (that of
//! Flux.1) and of Stable Diffusion XL, written after diffusers'
//! AutoencoderKL (Apache-2.0). They differ in the latents' channels, in two
//! small matrices and in the names in their files.
//!
//! Pictures lie as [y][x][channel]. A convolution is a product of matrices:
//! kernels.around writes what each pixel sees as a row, a stripe of lines at
//! a time. Its weights go to the device when they are needed. Between two
//! convolutions numbers are kept as f16 on the card; the reference keeps
//! fewer bits (bf16). Those of SDXL grow larger than f16 can hold: they are
//! kept as a part of their size, which the next norm takes out again.
const std = @import("std");
const safetensors = @import("safetensors");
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
const epsilon = 1e-6;

/// A picture on the device. What stands there is `by` times the value.
const Map = struct { at: u64, high: u64, wide: u64, deep: u64, kind: Type, by: f32 = 1 };

pub const Make = enum {
    flux,
    sdxl,

    /// Channels of the latents.
    pub fn channelsOf(m: Make) usize {
        return if (m == .flux) channels else 4;
    }
    pub fn scalingOf(m: Make) f32 {
        return if (m == .flux) scaling else 0.13025;
    }
    fn shiftOf(m: Make) f32 {
        return if (m == .flux) shift else 0;
    }
    /// What pictures between convolutions are kept times.
    /// At 1024 x 1024 single values of SDXL pass a million, where usual ones
    /// are of a few thousand; small pictures stay far below.
    /// On the way in they are smaller, and so small a part would cost bits.
    fn keptBy(m: Make, way: enum { in, out }) f32 {
        return if (m == .flux) 1 else if (way == .in) 1.0 / 16.0 else 1.0 / 256.0;
    }
};

/// A name of diffusers as the first Stable Diffusion's code has it.
const Older = struct {
    rooms: [2][128]u8 = undefined,

    fn of(o: *Older, name: []const u8) []const u8 {
        var now = o.rooms[0][0..name.len];
        @memcpy(now, name);
        var next: usize = 1;
        const pairs = [_][2][]const u8{
            .{ "mid_block.resnets.", "mid.block_" }, .{ "mid_block.attentions.0", "mid.attn_1" },
            .{ "up_blocks.", "up." },                .{ "down_blocks.", "down." },
            .{ "upsamplers.0", "upsample" },         .{ "downsamplers.0", "downsample" },
            .{ ".resnets.", ".block." },             .{ "conv_shortcut", "nin_shortcut" },
            .{ "group_norm", "norm" },               .{ "conv_norm_out", "norm_out" },
            .{ "to_out.0", "proj_out" },             .{ ".to_", "." },
        };
        for (pairs, 0..) |p, i| {
            const at = std.mem.indexOf(u8, now, p[0]) orelse continue;
            const to = o.rooms[next][0 .. now.len - p[0].len + p[1].len];
            @memcpy(to[0..at], now[0..at]);
            @memcpy(to[at..][0..p[1].len], p[1]);
            @memcpy(to[at + p[1].len ..], now[at + p[0].len ..]);
            const digit = at + p[1].len;
            // Its blocks upwards are counted from the last, those in the
            // middle from 1.
            if (i == 0) to[digit] += 1;
            if (i == 2) to[digit] = '3' - (to[digit] - '0');
            now = to;
            next = 1 - next;
        }
        return now;
    }
};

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
    make: Make = .flux,
    /// What is kept of a value between two convolutions, as Make.keptBy.
    kept: f32 = 1,

    pub fn open(self: *Vae, bytes: []const u8) Error!void {
        self.make = .flux;
        try self.file.open(bytes);
        try self.fits();
    }
    /// That of SDXL, in the one file with all of its parts.
    pub fn openWithin(self: *Vae, whole: *const safetensors.Index, beginning: []const u8) weights.Error!void {
        self.make = .sdxl;
        try self.file.openPart(whole, beginning);
        try self.fits();
    }
    /// One of each end shows whether it is the right file.
    fn fits(self: *const Vae) weights.Error!void {
        const own = self.make.channelsOf();
        _ = try self.file.tensor("decoder.conv_in.weight", &.{ 512, own, 3, 3 });
        _ = try self.file.tensor("decoder.conv_out.weight", &.{ 3, 128, 3, 3 });
        _ = try self.file.tensor("encoder.conv_out.weight", &.{ 2 * own, 512, 3, 3 });
        if (self.make == .flux) return;
        _ = try self.file.tensor("post_quant_conv.weight", &.{ own, own, 1, 1 });
        _ = try self.file.tensor("quant_conv.weight", &.{ 2 * own, 2 * own, 1, 1 });
    }
    fn tensor(self: *const Vae, name: []const u8, comptime end: []const u8, shape: []const u64) Error!weights.Tensor {
        var older: Older = .{};
        var full: weights.Name = .{};
        return self.file.tensor(try full.of("{s}" ++ end, .{if (self.make == .flux) name else older.of(name)}), shape);
    }
    /// The first `out` results of one of the two small matrices, `in` by `in`.
    fn small(self: *const Vae, comptime name: []const u8, in: usize, from: []const f32, out: []f32) Error!void {
        const w = try self.file.tensor(name ++ ".weight", &.{ in, in, 1, 1 });
        const b = try self.file.tensor(name ++ ".bias", &.{in});
        for (out, 0..) |*o, i| {
            b.read(i, o[0..1]);
            o.* += w.dot(i * in, from);
        }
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
        // What comes out of the matrix is so many times its value.
        const by: f32 = if (how.norm != null) 1 else x.by;
        const out_by: f32 = if (out_kind == kind and how.kind == null) self.kept else 1;
        const other_by: f32 = if (how.add) |a| a.by else 1;
        const bias = try self.vector(d, name, "bias", out_deep, by);
        const w1 = if (how.shortcut) |n| try self.filters(d, n, out_deep, how.add.?.deep, 1, narrow) else 0;
        const bias1 = if (how.shortcut) |n| try self.vector(d, n, "bias", out_deep, other_by) else 0;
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
                .f = .{ out_by / by, by / other_by },
            });
        }
        try d.breathe();
        return .{ .at = to, .high = high, .wide = wide, .deep = out_deep, .kind = out_kind, .by = out_by };
    }

    fn filters(self: *Vae, d: *Device, name: []const u8, outputs: u64, inputs: u64, side: u64, kind: Type) Error!u64 {
        const t = if (side == 0 and self.make == .flux)
            try self.tensor(name, ".weight", &.{ outputs, inputs })
        else
            try self.tensor(name, ".weight", &.{ outputs, inputs, @max(1, side), @max(1, side) });
        const places = @max(1, side * side);
        const to = try d.take(t.values * device.width(kind));
        const mark = d.used;
        defer d.used = mark;
        const raw = try d.take(t.bytes.len);
        try d.put(raw, t.bytes);
        try d.run(.filter, t.values, .{ .p = .{ raw, to, 0, 0, 0, 0 }, .n = .{ @intCast(inputs), @intCast(places), nn.number(t.kind), nn.number(kind), 0, 0, 0, 0, 0, 0 } });
        return to;
    }
    /// Times `by`.
    fn vector(self: *Vae, d: *Device, name: []const u8, comptime what: []const u8, len: u64, by: f32) Error!u64 {
        const t = try self.tensor(name, "." ++ what, &.{len});
        if (by == 1) return nn.vector(d, t);
        var room: [512]f32 = undefined;
        const some = room[0..@intCast(len)];
        t.read(0, some);
        for (some) |*x| x.* *= by;
        const to = try d.take(len * 4);
        try d.put(to, std.mem.sliceAsBytes(some));
        return to;
    }

    fn groupNorm(self: *Vae, d: *Device, name: []const u8, x: Map) Error!u64 {
        return nn.groupNorm(d, x.at, .{ x.high, x.wide, x.deep }, x.kind, x.by, epsilon, try self.tensor(name, ".weight", &.{x.deep}), try self.tensor(name, ".bias", &.{x.deep}));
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
        try d.run(.finish, n * deep, .{ .p = .{ y, zero, x.at, to, 0, 0 }, .n = .{ @intCast(deep), nn.number(kind), nn.number(kind), 0, 0, 0, 0, 0, 0, 0 }, .f = .{ self.kept, 1 / x.by } });
        try d.breathe();
        return .{ .at = to, .high = x.high, .wide = x.wide, .deep = deep, .kind = kind, .by = self.kept };
    }
    fn linear(self: *Vae, d: *Device, name: []const u8, x: u64, rows: u64, deep: u64, out: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const w = try self.filters(d, name, deep, deep, 0, d.fine());
        const bias = try self.vector(d, name, "bias", deep, 1);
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

    /// latents[high][wide][channels], as the picture model knows them, to
    /// out[8 high][8 wide][3], about -1 to 1. Uses all of the device's free
    /// memory. `latents` is changed.
    pub fn decode(self: *Vae, d: *Device, latents: []f32, high: u64, wide: u64, out: []f32) Error!void {
        const deep_in = self.make.channelsOf();
        self.kept = self.make.keptBy(.out);
        for (latents) |*x| x.* = x.* / self.make.scalingOf() + self.make.shiftOf();
        if (self.make == .sdxl) {
            var i: usize = 0;
            while (i < latents.len) : (i += 4) {
                const was: [4]f32 = latents[i..][0..4].*;
                try self.small("post_quant_conv", 4, &was, latents[i..][0..4]);
            }
        }
        var room: Room = .{ .low = d.base + std.mem.alignForward(u64, d.used, 256), .high = d.base + std.mem.alignBackward(u64, d.size, 256) };
        var name: weights.Name = .{};
        var x = try start(d, &room, latents, high, wide, deep_in);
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

    /// pixels[8 high][8 wide][3], -1 to 1, to latents[high][wide][channels]: the
    /// middle of what the encoder thinks possible.
    pub fn encode(self: *Vae, d: *Device, pixels: []const f32, high: u64, wide: u64, out: []f32) Error!void {
        self.kept = self.make.keptBy(.in);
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
        x = try self.alone(d, &room, "encoder.conv_out", x, 2 * self.make.channelsOf(), .{ .norm = "encoder.conv_norm_out", .kind = .f32 });
        switch (self.make) {
            inline else => |m| try self.middles(m, d, x.at, high, wide, out),
        }
    }
    fn middles(self: *Vae, comptime make: Make, d: *Device, at: u64, high: u64, wide: u64, out: []f32) Error!void {
        const own = comptime make.channelsOf();
        const Both = [2 * own]f32;
        var row: [512]Both = undefined;
        for (0..@intCast(high)) |line| {
            var from: usize = 0;
            while (from < wide) : (from += row.len) {
                const some: usize = @intCast(@min(row.len, wide - from));
                try d.get(std.mem.sliceAsBytes(row[0..some]), at + (line * wide + from) * @sizeOf(Both));
                for (row[0..some], from..) |*p, place| {
                    const to = out[(line * @as(usize, @intCast(wide)) + place) * own ..][0..own];
                    if (make == .sdxl) try self.small("quant_conv", 2 * own, p, to) else to.* = p[0..own].*;
                    for (to) |*o| o.* = (o.* - make.shiftOf()) * make.scalingOf();
                }
            }
        }
    }
};

test "the names of both codes" {
    for ([_][2][]const u8{
        .{ "decoder.mid_block.resnets.0.conv1", "decoder.mid.block_1.conv1" },
        .{ "encoder.mid_block.resnets.1.norm2", "encoder.mid.block_2.norm2" },
        .{ "decoder.mid_block.attentions.0.group_norm", "decoder.mid.attn_1.norm" },
        .{ "decoder.mid_block.attentions.0.to_q", "decoder.mid.attn_1.q" },
        .{ "decoder.mid_block.attentions.0.to_out.0", "decoder.mid.attn_1.proj_out" },
        .{ "decoder.up_blocks.0.resnets.2.conv2", "decoder.up.3.block.2.conv2" },
        .{ "decoder.up_blocks.2.upsamplers.0.conv", "decoder.up.1.upsample.conv" },
        .{ "decoder.up_blocks.3.resnets.0.conv_shortcut", "decoder.up.0.block.0.nin_shortcut" },
        .{ "encoder.down_blocks.1.downsamplers.0.conv", "encoder.down.1.downsample.conv" },
        .{ "encoder.conv_norm_out", "encoder.norm_out" },
        .{ "decoder.conv_in", "decoder.conv_in" },
    }) |pair| {
        var o: Older = .{};
        try std.testing.expectEqualStrings(pair[1], o.of(pair[0]));
    }
}
