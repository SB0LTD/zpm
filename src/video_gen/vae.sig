//! From latents to a clip and back: the autoencoder of Wan 2.2 (16 by 16
//! places and 4 pictures in one) and the older one of Wan 2.1 (8 by 8 places,
//! 4 pictures), written after diffusers' AutoencoderKLWan (Apache-2.0); the
//! names in the file are those of Wan's own code. The older one has no way
//! around its levels, and works on pixels, not on squares of four.
//!
//! A clip goes through in turns: the first picture alone, then four at a
//! time. A convolution looks back two pictures and never ahead, so each
//! keeps the last two it saw. Within a turn every picture passes a whole
//! block before the next one: then a block works in place, and beside the
//! kept pictures there are only a few at a time.
//!
//! Pictures lie as [y][x][channel]. How it works on them, and why it keeps
//! f16 between two convolutions, is told in image_gen/vae.sig.
const std = @import("std");
const gen = @import("image_gen");
const device = gen.device;
const nn = gen.nn;
const weights = gen.weights;
const Device = device.Device;
const Type = device.Type;
const Convolution = gen.tiles.Convolution;
pub const Error = nn.Error;

/// Pictures in one of the latents, but for the first.
pub const pictures = 4;
pub const max_deep = 64;
const max_levels = 6;

/// Pictures on the device, one after the other.
const Map = struct {
    at: u64,
    frames: u64,
    high: u64,
    wide: u64,
    deep: u64,
    kind: Type,

    fn one(m: Map) u64 {
        return m.high * m.wide * m.deep * device.width(m.kind);
    }
    fn frame(m: Map, i: u64) u64 {
        return m.at + i * m.one();
    }
};

/// The device's memory while a clip goes through: pictures under way from
/// the low end, what is kept between turns from the high end.
const Heap = struct {
    low: u64,
    top: u64,
    live: [16][2]u64 = undefined,
    count: usize = 0,
    /// The most in use at the low end, and all at the high end.
    most: u64 = 0,
    kept: u64 = 0,

    fn take(h: *Heap, bytes: u64) Error!u64 {
        const whole = std.mem.alignForward(u64, bytes, 256);
        // They lie in order: the first gap that is wide enough.
        var at = h.low;
        const place = for (h.live[0..h.count], 0..) |l, i| {
            if (l[0] - at >= whole) break i;
            at = l[0] + l[1];
        } else h.count;
        if (at + whole > h.top) return error.OutOfMemory;
        std.debug.assert(h.count < h.live.len);
        std.mem.copyBackwards([2]u64, h.live[place + 1 .. h.count + 1], h.live[place..h.count]);
        h.live[place] = .{ at, whole };
        h.count += 1;
        h.most = @max(h.most, at + whole - h.low);
        return at;
    }
    fn give(h: *Heap, at: u64) void {
        const i = for (h.live[0..h.count], 0..) |l, i| {
            if (l[0] == at) break i;
        } else unreachable;
        std.mem.copyForwards([2]u64, h.live[i .. h.count - 1], h.live[i + 1 .. h.count]);
        h.count -= 1;
    }
    fn keep(h: *Heap, bytes: u64) Error!u64 {
        const whole = std.mem.alignForward(u64, bytes, 256);
        const end = if (h.count == 0) h.low else h.live[h.count - 1][0] + h.live[h.count - 1][1];
        if (h.top - end < whole) return error.OutOfMemory;
        h.top -= whole;
        h.kept += whole;
        return h.top;
    }
};

/// The last two pictures a convolution saw, the older first; 0: none yet.
const Slot = struct { older: u64 = 0, newer: u64 = 0, room: [2]u64 = .{ 0, 0 } };

pub const Vae = struct {
    file: weights.Safetensors = .{},
    /// That of Wan 2.1.
    old: bool = false,
    /// Pixels a side for one place of the latents, and for one of the
    /// pictures the first convolution sees.
    factor: usize = 16,
    patch: usize = 2,
    /// Channels of the latents, of the pictures next to pixels, and at the
    /// narrow end.
    deep: usize = 0,
    levels: usize = 0,
    mean: [max_deep]f32 = undefined,
    spread: [max_deep]f32 = undefined,
    /// Host copies of the two small convolutions at the latents.
    out_mix: [max_deep * max_deep]f32 = undefined,
    out_add: [max_deep]f32 = undefined,
    in_mix: [max_deep * 2 * max_deep]f32 = undefined,
    in_add: [max_deep]f32 = undefined,
    largest: u64 = 0,
    /// Of the file.
    bytes: u64 = 0,

    // While a clip goes through.
    heap: Heap = undefined,
    slots: [96]Slot = undefined,
    slot: usize = 0,
    /// Weights that stay on the device, by the convolution they belong to.
    filters: [128]u64 = undefined,
    filter: usize = 0,
    /// Memory left for them.
    spare: u64 = 0,
    first: bool = true,
    /// Nothing is worked out: only the memory is counted.
    dry: bool = false,

    /// `config`: the model's config.json, which has the mean and the spread
    /// of the latents.
    pub fn open(self: *Vae, bytes: []const u8, config: []const u8) Error!void {
        try self.openFile(bytes);
        weights.file_name = "vae.json";
        try @import("files.sig").numbers(config, "latents_mean", self.mean[0..self.deep]);
        try @import("files.sig").numbers(config, "latents_std", self.spread[0..self.deep]);
        for (self.spread[0..self.deep]) |x| if (!(x > 0)) return weights.wrong("latents_std holds a number that is not above 0", .{});
    }
    fn openFile(self: *Vae, bytes: []const u8) Error!void {
        try self.file.open(bytes);
        self.bytes = bytes.len;
        const t = self.file.index.view("conv2.bias") orelse return weights.wrong("conv2.bias is not in the file", .{});
        self.deep = t.info.size;
        const z = self.deep;
        if (z == 0 or z > max_deep) return weights.wrong("latents of {d} channels are not known here", .{z});
        (try self.file.tensor("conv2.weight", &.{ z, z, 1, 1, 1 })).read(0, self.out_mix[0 .. z * z]);
        (try self.file.tensor("conv2.bias", &.{z})).read(0, self.out_add[0..z]);
        // Its first half is the middle of what the encoder thinks possible.
        (try self.file.tensor("conv1.weight", &.{ 2 * z, 2 * z, 1, 1, 1 })).read(0, self.in_mix[0 .. z * 2 * z]);
        (try self.file.tensor("conv1.bias", &.{2 * z})).read(0, self.in_add[0..z]);
        self.levels = 0;
        var name: weights.Name = .{};
        self.old = self.file.index.view("decoder.upsamples.0.residual.2.weight") != null;
        self.patch = if (self.old) 1 else 2;
        self.factor = 8 * self.patch;
        while (self.levels < max_levels and self.file.index.view(if (self.old) try name.of("decoder.upsamples.{d}.residual.2.weight", .{4 * self.levels}) else try name.of("decoder.upsamples.{d}.upsamples.0.residual.2.weight", .{self.levels})) != null) self.levels += 1;
        if (self.levels != 4) return weights.wrong("a decoder with {d} levels is not known here", .{self.levels});
        self.largest = 0;
        for (self.file.index.tensors) |*i| self.largest = @max(self.largest, i.size);
    }

    fn outputs(self: *const Vae, name: []const u8) Error!u64 {
        var full: weights.Name = .{};
        const own = try full.of("{s}.bias", .{name});
        const t = self.file.index.view(own) orelse return weights.wrong("{s} is not in the file", .{own});
        return t.info.size;
    }
    /// Channels of the pictures next to the pixels.
    fn pixelDeep(self: *const Vae) usize {
        return 3 * self.patch * self.patch;
    }
    /// Part `i` of a level. The older one counts through all levels.
    fn upName(self: *const Vae, n: *weights.Name, level: usize, i: usize, comptime end: []const u8) Error![]const u8 {
        return if (self.old) n.of("decoder.upsamples.{d}" ++ end, .{4 * level + i}) else n.of("decoder.upsamples.{d}.upsamples.{d}" ++ end, .{ level, i });
    }
    fn downName(self: *const Vae, n: *weights.Name, level: usize, i: usize, comptime end: []const u8) Error![]const u8 {
        return if (self.old) n.of("encoder.downsamples.{d}" ++ end, .{3 * level + i}) else n.of("encoder.downsamples.{d}.downsamples.{d}" ++ end, .{ level, i });
    }
    fn has(self: *const Vae, name: []const u8) Error!bool {
        var full: weights.Name = .{};
        return self.file.index.view(try full.of("{s}.weight", .{name})) != null;
    }

    // ── One convolution ─────────────────────────────────────────────────────

    /// The weights as kernels.around lays out what they meet, and the bias.
    fn weightsOf(self: *Vae, d: *Device, name: []const u8, out_deep: u64, in_deep: u64, comptime shape: []const u64, kind: Type) Error![2]u64 {
        var full: weights.Name = .{};
        const t = try self.file.tensor(try full.of("{s}.weight", .{name}), &([2]u64{ out_deep, in_deep } ++ shape[0..shape.len].*));
        const row = try self.file.tensor(try full.of("{s}.bias", .{name}), &.{out_deep});
        const bytes = std.mem.alignForward(u64, t.values * device.width(kind), 256);
        const all = bytes + out_deep * 4;
        const index = self.filter;
        self.filter += 1;
        if (self.dry) return .{ 0, 0 };
        if (index < self.filters.len and self.filters[index] != 0) return .{ self.filters[index], self.filters[index] + bytes };
        const stays = index < self.filters.len and self.spare >= all + 512;
        const to = if (stays) try self.heap.keep(all) else try d.take(all);
        if (stays) {
            self.spare -= all + 512;
            self.filters[index] = to;
        }
        const mark = d.used;
        defer d.used = mark;
        const raw = try d.take(t.bytes.len);
        try d.put(raw, t.bytes);
        var places: u32 = 1;
        inline for (shape) |s| places *= s;
        try d.run(.filter, t.values, .{ .p = .{ raw, to, 0, 0, 0, 0 }, .n = .{ @intCast(in_deep), places, nn.number(t.kind), nn.number(kind), 0, 0, 0, 0, 0, 0 } });
        var numbers: [4096]f32 = undefined;
        if (out_deep > numbers.len) return weights.wrong("{s} is wider than any known model's", .{name});
        row.read(0, numbers[0..@intCast(out_deep)]);
        try d.put(to + bytes, std.mem.sliceAsBytes(numbers[0..@intCast(out_deep)]));
        return .{ to, to + bytes };
    }

    const How = union(enum) {
        /// Three pictures, the last the newest; 3 by 3 places or 1.
        time: struct { seen: [3]u64, side: u32 },
        /// One picture: made half as large, or twice.
        half: u64,
        twice: u64,
    };
    const Add = struct { at: u64, deep: u64 = 0, through: ?[]const u8 = null };

    /// Makes one picture `to` of `high` by `wide` places. `x` tells the size
    /// and kind of what is read. Only the outputs from `skip` on.
    fn conv(self: *Vae, d: *Device, name: []const u8, how: How, x: Map, out_deep: u64, skip: u64, to: Map, add: ?Add) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const narrow: Type = if (x.kind == .f32) .f32 else d.fine();
        const all = try self.outputs(name);
        const w, const bias = switch (how) {
            .time => |t| if (t.side == 3) try self.weightsOf(d, name, all, x.deep, &.{ 3, 3, 3 }, narrow) else try self.weightsOf(d, name, all, x.deep, &.{ 3, 1, 1 }, narrow),
            else => try self.weightsOf(d, name, all, x.deep, &.{ 3, 3 }, narrow),
        };
        const through: ?[2]u64 = if (add) |a| if (a.through) |n| try self.weightsOf(d, n, out_deep, a.deep, &.{ 1, 1, 1 }, narrow) else null else null;
        if (self.dry) return;
        const places: u64 = switch (how) {
            .time => |t| 3 * t.side * t.side,
            else => 9,
        };
        const seen = places * x.deep;
        const wide = to.wide;
        // The card reads the pictures themselves; otherwise what a pixel
        // meets is written down as a row first.
        const straight = d.card != null and narrow == .f16 and x.deep % 8 == 0 and seen % 16 == 0;
        const lines = if (straight)
            std.math.clamp((200 << 20) / (wide * (out_deep * 4 + (if (through != null) out_deep * 4 + add.?.deep * device.width(narrow) else 0))), 1, to.high)
        else
            std.math.clamp((96 << 20) / (wide * (seen * device.width(narrow) + out_deep * 4)), 1, to.high);
        const gathered = if (straight) 0 else try d.take(lines * wide * seen * device.width(narrow));
        const y = try d.take(lines * wide * out_deep * 4);
        const y1 = if (through != null) try d.take(lines * wide * out_deep * 4) else 0;
        const raw1 = if (through != null) try d.take(lines * wide * add.?.deep * device.width(narrow)) else 0;
        const from_w = w + skip * seen * device.width(narrow);
        const from_bias = bias + skip * 4;
        var line: u64 = 0;
        while (line < to.high) : (line += lines) {
            const pixels = @min(lines, to.high - line) * wide;
            if (straight) {
                const from: [3]u64 = switch (how) {
                    .time => |t| t.seen,
                    .half, .twice => |one| .{ one, one, one },
                };
                const shape: u32 = switch (how) {
                    .time => |t| Convolution.shape(t.side, 3, 1, 1),
                    .half => Convolution.shape(3, 1, 2, 1),
                    .twice => Convolution.shape(3, 1, 1, 2),
                };
                try d.convolve(.{
                    .p = .{ from[0], from[1], from[2], from_w, y, 0 },
                    .n = .{ @intCast(x.wide), @intCast(x.high), @intCast(x.deep), @intCast(line), shape, @intCast(out_deep), d.together, @intCast(pixels), @intCast(wide), 0 },
                });
            } else switch (how) {
                .time => |t| try d.run(.around_time, pixels * seen, .{
                    .p = .{ t.seen[0], t.seen[1], t.seen[2], gathered, 0, 0 },
                    .n = .{ @intCast(x.wide), @intCast(x.high), @intCast(x.deep), nn.number(x.kind), @intCast(line), t.side, nn.number(narrow), 0, 0, 0 },
                }),
                .half, .twice => |from| try d.run(.around, pixels * seen, .{
                    .p = .{ from, 0, gathered, 0, 0, 0 },
                    .n = .{ @intCast(x.wide), @intCast(x.high), @intCast(x.deep), nn.number(x.kind), @intCast(line), if (how == .half) 2 else 1, if (how == .half) 1 else 2, @intCast(wide), nn.number(narrow), 0 },
                }),
            }
            if (!straight) try d.multiply(.{ .rows = pixels, .inner = seen, .columns = out_deep, .x = gathered, .w = from_w, .out = y, .kind = narrow });
            var other: u64 = 0;
            var other_kind = to.kind;
            if (add) |a| {
                other = a.at + line * wide * (if (through != null) a.deep else out_deep) * device.width(x.kind);
                other_kind = x.kind;
                if (through) |own| {
                    try d.run(.convert, pixels * a.deep, .{ .p = .{ other, raw1, 0, 0, 0, 0 }, .n = .{ nn.number(x.kind), nn.number(narrow), 0, 0, 0, 0, 0, 0, 0, 0 } });
                    try d.multiply(.{ .rows = pixels, .inner = a.deep, .columns = out_deep, .x = raw1, .w = own[0], .out = y1, .kind = narrow });
                    try d.run(.bias, pixels * out_deep, .{ .p = .{ y1, own[1], 0, 0, 0, 0 }, .n = .{ @intCast(out_deep), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
                    other = y1;
                    other_kind = .f32;
                }
            }
            try d.run(.finish, pixels * out_deep, .{
                .p = .{ y, from_bias, other, to.at + line * wide * out_deep * device.width(to.kind), 0, 0 },
                .n = .{ @intCast(out_deep), nn.number(other_kind), nn.number(to.kind), 0, 0, 0, 0, 0, 0, 0 },
            });
        }
    }

    // ── Blocks ──────────────────────────────────────────────────────────────

    fn map(self: *Vae, frames: u64, high: u64, wide: u64, deep: u64, kind: Type) Error!Map {
        var m: Map = .{ .at = 0, .frames = frames, .high = high, .wide = wide, .deep = deep, .kind = kind };
        m.at = try self.heap.take(m.one() * frames);
        return m;
    }
    fn frameOf(m: Map, i: u64) Map {
        var one = m;
        one.at = m.frame(i);
        one.frames = 1;
        return one;
    }
    fn next(self: *Vae) *Slot {
        defer self.slot += 1;
        return &self.slots[self.slot];
    }
    /// `x` was seen last.
    fn remember(self: *Vae, d: *Device, s: *Slot, x: Map) Error!void {
        if (s.room[0] == 0) for (&s.room) |*r| {
            r.* = try self.heap.keep(x.one());
        };
        const to = if (s.newer == s.room[0]) s.room[1] else s.room[0];
        if (!self.dry) try d.run(.convert, x.high * x.wide * x.deep, .{ .p = .{ x.at, to, 0, 0, 0, 0 }, .n = .{ nn.number(x.kind), nn.number(x.kind), 0, 0, 0, 0, 0, 0, 0, 0 } });
        s.older = s.newer;
        s.newer = to;
    }

    fn normed(self: *Vae, d: *Device, name: []const u8, x: Map, to: Map, comptime bend: bool, comptime ones: usize) Error!void {
        var full: weights.Name = .{};
        const gain = try self.file.tensor(try full.of("{s}.gamma", .{name}), &([1]u64{x.deep} ++ @as([ones]u64, @splat(1))));
        if (self.dry) return;
        const mark = d.used;
        defer d.used = mark;
        try d.run(.pixel_norm, x.high * x.wide, .{ .p = .{ x.at, try nn.vector(d, gain), to.at, 0, 0, 0 }, .n = .{ @intCast(x.deep), nn.number(x.kind), nn.number(to.kind), @intFromBool(bend), 0, 0, 0, 0, 0, 0 } });
    }

    /// A norm, silu and a convolution over time, for one picture.
    fn bentConv(self: *Vae, d: *Device, norm: []const u8, name: []const u8, x: Map, s: *Slot, to: Map, add: ?Add) Error!void {
        const bent = try self.map(1, x.high, x.wide, x.deep, x.kind);
        defer self.heap.give(bent.at);
        try self.normed(d, norm, x, bent, true, 3);
        try self.conv(d, name, .{ .time = .{ .seen = .{ s.older, s.newer, bent.at }, .side = 3 } }, bent, to.deep, 0, to, add);
        try self.remember(d, s, bent);
    }

    /// Two convolutions, and what came in added. With `spare_x` the result
    /// takes the place of what came in, if it is as large.
    fn block(self: *Vae, d: *Device, name: []const u8, x: Map, spare_x: bool) Error!Map {
        var names: [5]weights.Name = @splat(.{});
        const norm1 = try names[0].of("{s}.residual.0", .{name});
        const conv1 = try names[1].of("{s}.residual.2", .{name});
        const norm2 = try names[2].of("{s}.residual.3", .{name});
        const conv2 = try names[3].of("{s}.residual.6", .{name});
        const shortcut = try names[4].of("{s}.shortcut", .{name});
        const deep = try self.outputs(conv2);
        const s1 = self.next();
        const s2 = self.next();
        const same = deep == x.deep;
        const to = if (same and spare_x) x else try self.map(x.frames, x.high, x.wide, deep, x.kind);
        const between = try self.map(1, x.high, x.wide, deep, x.kind);
        const first_filter = self.filter;
        for (0..x.frames) |i| {
            self.filter = first_filter;
            const here = frameOf(x, i);
            try self.bentConv(d, norm1, conv1, here, s1, between, null);
            try self.bentConv(d, norm2, conv2, between, s2, frameOf(to, i), .{ .at = here.at, .deep = x.deep, .through = if (same) null else shortcut });
            if (!self.dry) try d.breathe();
        }
        self.heap.give(between.at);
        if (spare_x and !same) self.heap.give(x.at);
        return to;
    }

    /// Every place of a picture looks at every other once; in place.
    fn attention(self: *Vae, d: *Device, name: []const u8, x: Map) Error!void {
        var a: weights.Name = .{};
        const n = x.high * x.wide;
        const deep = x.deep;
        const kind = d.fine();
        const wide = device.width(kind);
        const room = try self.heap.take(n * deep * (4 * wide + 12) + 4096);
        defer self.heap.give(room);
        const in: Map = .{ .at = room, .frames = 1, .high = x.high, .wide = x.wide, .deep = deep, .kind = kind };
        const q = room + std.mem.alignForward(u64, n * deep * wide, 256);
        const y = q + std.mem.alignForward(u64, 3 * n * deep * wide, 256);
        const first_filter = self.filter;
        for (0..x.frames) |i| {
            self.filter = first_filter;
            const here = frameOf(x, i);
            const mark = d.used;
            defer d.used = mark;
            try self.normed(d, try a.of("{s}.norm", .{name}), here, in, false, 2);
            const w = try self.weightsOf(d, try a.of("{s}.to_qkv", .{name}), 3 * deep, deep, &.{ 1, 1 }, kind);
            const p = try self.weightsOf(d, try a.of("{s}.proj", .{name}), deep, deep, &.{ 1, 1 }, kind);
            if (self.dry) continue;
            const plain = d.operand;
            defer d.operand = plain;
            d.operand = kind;
            try d.multiply(.{ .rows = n, .inner = deep, .columns = 3 * deep, .x = in.at, .w = w[0], .out = y });
            try d.run(.bias, 3 * n * deep, .{ .p = .{ y, w[1], 0, 0, 0, 0 }, .n = .{ @intCast(3 * deep), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
            for (0..3) |k| try d.run(.sort_heads, n * deep, .{ .p = .{ y, 0, 0, 0, q + k * n * deep * wide, 0 }, .n = .{ @intCast(deep), 1, @intCast(k * deep), @intCast(3 * deep), @intCast(n), nn.number(kind), 0, 0, 0, 0 } });
            try (nn.Attention{ .q = q, .k = q + n * deep * wide, .v = q + 2 * n * deep * wide, .heads = 1, .lanes = deep, .queries = n, .keys = n, .room = 32 << 20 }).run(d, y);
            try d.run(.convert, n * deep, .{ .p = .{ y, in.at, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(kind), 0, 0, 0, 0, 0, 0, 0, 0 } });
            try d.multiply(.{ .rows = n, .inner = deep, .columns = deep, .x = in.at, .w = p[0], .out = y });
            try d.run(.finish, n * deep, .{ .p = .{ y, p[1], here.at, here.at, 0, 0 }, .n = .{ @intCast(deep), nn.number(x.kind), nn.number(x.kind), 0, 0, 0, 0, 0, 0, 0 } });
            try d.breathe();
        }
    }

    fn middle(self: *Vae, d: *Device, comptime end: []const u8, x: Map) Error!Map {
        const a = try self.block(d, end ++ ".middle.0", x, true);
        try self.attention(d, end ++ ".middle.1", a);
        return self.block(d, end ++ ".middle.2", a, true);
    }

    /// The first convolution of an end, or its last.
    fn alone(self: *Vae, d: *Device, name: []const u8, norm: ?[]const u8, x: Map, kind: Type) Error!Map {
        const s = self.next();
        const to = try self.map(x.frames, x.high, x.wide, try self.outputs(name), kind);
        const first_filter = self.filter;
        for (0..x.frames) |i| {
            self.filter = first_filter;
            const here = frameOf(x, i);
            if (norm) |n| {
                try self.bentConv(d, n, name, here, s, frameOf(to, i), null);
            } else {
                try self.conv(d, name, .{ .time = .{ .seen = .{ s.older, s.newer, here.at }, .side = 3 } }, here, to.deep, 0, frameOf(to, i), null);
                try self.remember(d, s, here);
            }
            if (!self.dry) try d.breathe();
        }
        self.heap.give(x.at);
        return to;
    }

    // ── Out ─────────────────────────────────────────────────────────────────

    /// One level of the decoder: blocks, then twice the size, and pictures
    /// put in between where the level has that.
    fn upLevel(self: *Vae, d: *Device, level: usize, start: Map) Error!Map {
        var n: weights.Name = .{};
        var n2: weights.Name = .{};
        const grows = try self.has(try self.upName(&n, level, 3, ".resample.1"));
        var x = start;
        // The newer one still needs what came in.
        for (0..3) |i| x = try self.block(d, try self.upName(&n, level, i, ""), x, i > 0 or !grows or self.old);
        if (!grows) return x;
        const time_name = try self.upName(&n, level, 3, ".time_conv");
        const over_time = try self.has(time_name);
        if (over_time) {
            const s = self.next();
            const own_filter = self.filter;
            self.filter += 1;
            if (!self.first) {
                const more = try self.map(2 * x.frames, x.high, x.wide, x.deep, x.kind);
                for (0..x.frames) |i| {
                    const here = frameOf(x, i);
                    // The first half of what it makes is one picture, the second the next.
                    for (0..2) |k| {
                        self.filter = own_filter;
                        try self.conv(d, time_name, .{ .time = .{ .seen = .{ s.older, s.newer, here.at }, .side = 1 } }, here, x.deep, k * x.deep, frameOf(more, 2 * i + k), null);
                    }
                    try self.remember(d, s, here);
                }
                self.heap.give(x.at);
                x = more;
            }
        }
        const name = try self.upName(&n2, level, 3, ".resample.1");
        const to = try self.map(x.frames, x.high * 2, x.wide * 2, try self.outputs(name), x.kind);
        const first_filter = self.filter;
        const times: u64 = if (over_time) 2 else 1;
        for (0..x.frames) |i| {
            self.filter = first_filter;
            const here = frameOf(x, i);
            const out = frameOf(to, i);
            try self.conv(d, name, .{ .twice = here.at }, here, to.deep, 0, out, null);
            if (self.old) {
                if (!self.dry) try d.breathe();
                continue;
            }
            // The very first picture stands for the second of its pair.
            const which = if (self.first) times - 1 else i % times;
            const from = start.frame(if (self.first) i else i / times);
            if (!self.dry) {
                try d.run(.add_spread, to.high * to.wide * to.deep, .{ .p = .{ out.at, from, 0, 0, 0, 0 }, .n = .{ @intCast(to.wide), @intCast(to.deep), @intCast(start.deep), 2, @intCast(times), @intCast(which), nn.number(to.kind), 0, 0, 0 } });
                try d.breathe();
            }
        }
        self.heap.give(x.at);
        if (!self.old) self.heap.give(start.at);
        return to;
    }

    /// One turn of the decoder: `latents`, mixed already, to pictures of 12
    /// channels in f32, or 3.
    fn outOf(self: *Vae, d: *Device, latents: []const f32, high: u64, wide: u64) Error!Map {
        self.slot = 0;
        self.filter = 0;
        var x = try self.map(1, high, wide, self.deep, .f32);
        if (!self.dry) try d.put(x.at, std.mem.sliceAsBytes(latents));
        x = try self.alone(d, "decoder.conv1", null, x, d.fine());
        x = try self.middle(d, "decoder", x);
        for (0..self.levels) |i| x = try self.upLevel(d, i, x);
        return self.alone(d, "decoder.head.2", "decoder.head.0", x, .f32);
    }

    fn begin(self: *Vae, d: *Device, dry: bool) Error!u64 {
        self.slots = @splat(.{});
        self.filters = @splat(0);
        self.first = true;
        self.dry = dry;
        self.spare = 0;
        // Weights that are sent each time, and a stripe of what they meet.
        const work = self.workBytes(d);
        if (dry) {
            self.heap = .{ .low = 256, .top = 1 << 50 };
            return 0;
        }
        const old = d.size;
        const low = std.mem.alignForward(u64, d.used, 256);
        if (low + work > d.size) return error.OutOfMemory;
        self.heap = .{ .low = d.base + low + work, .top = d.base + std.mem.alignBackward(u64, d.size, 256) };
        // `take` works below the pictures.
        d.size = low + work;
        return old;
    }
    fn workBytes(self: *const Vae, d: *const Device) u64 {
        return self.largest * (4 + device.width(d.fine())) + (224 << 20) + (4 << 20);
    }
    /// Memory for `frames` of the latents, without weights that stay.
    pub fn decodeBytes(self: *Vae, d: *Device, frames: usize, high: usize, wide: usize) Error!u64 {
        _ = try self.begin(d, true);
        defer self.dry = false;
        // From the third turn on nothing changes any more.
        for (0..@min(frames, 3)) |_| {
            const x = try self.outOf(d, &.{}, high, wide);
            self.heap.give(x.at);
            self.first = false;
        }
        return self.heap.most + self.heap.kept + self.workBytes(d) + 4096;
    }

    /// Told each finished picture: [y][x][red, green, blue], -1 to 1.
    pub const Sink = struct {
        context: *anyopaque,
        take: *const fn (*anyopaque, index: usize, pixels: []const f32) anyerror!void,
    };
    pub const max_pixels = 1280 * 704;
    var packed_room: [max_pixels * 3]f32 = undefined;
    var whole_room: [max_pixels * 3]f32 = undefined;
    /// Both kinds have half as many numbers in a latent as a picture has pixels.
    var mixed_room: [max_pixels / (16 * 16) * 2 * max_deep]f32 = undefined;

    /// latents[frame][high][wide][channel], as the transformer knows them,
    /// to 1 + 4 (frames - 1) pictures of `factor` high by `factor` wide pixels.
    /// `need` is what decodeBytes said; free memory above it speeds this up.
    pub fn decode(self: *Vae, d: *Device, latents: []const f32, frames: usize, high: usize, wide: usize, need: u64, sink: Sink) anyerror!void {
        const mark = d.used;
        const free = d.size - d.used;
        const old = try self.begin(d, false);
        defer {
            d.size = old;
            d.used = mark;
        }
        self.spare = free -| need;
        const z = self.deep;
        const n = high * wide;
        const patch = self.patch;
        const pixel_deep = self.pixelDeep();
        std.debug.assert(n * z <= mixed_room.len and n * self.factor * self.factor * 3 <= whole_room.len);
        var told: usize = 0;
        for (0..frames) |f| {
            for (0..n) |i| {
                const from = latents[(f * n + i) * z ..][0..z];
                for (mixed_room[i * z ..][0..z], 0..) |*o, c| {
                    var v = self.out_add[c];
                    for (from, 0..) |l, k| v += self.out_mix[c * z + k] * (l * self.spread[k] + self.mean[k]);
                    o.* = v;
                }
            }
            const x = try self.outOf(d, mixed_room[0 .. n * z], high, wide);
            for (0..x.frames) |i| {
                const small = packed_room[0..@intCast(x.high * x.wide * pixel_deep)];
                try d.get(std.mem.sliceAsBytes(small), x.frame(i));
                for (small) |v| if (!std.math.isFinite(v)) return error.Card;
                const line = x.wide * patch;
                for (0..x.high * patch) |v| for (0..@intCast(line)) |u| {
                    const own = small[(v / patch * x.wide + u / patch) * pixel_deep ..][0..pixel_deep];
                    for (whole_room[(v * line + u) * 3 ..][0..3], 0..) |*p, c| p.* = std.math.clamp(own[(c * patch + u % patch) * patch + v % patch], -1, 1);
                };
                try sink.take(sink.context, told, whole_room[0..@intCast(x.high * patch * line * 3)]);
                told += 1;
            }
            self.heap.give(x.at);
            self.first = false;
        }
    }

    // ── In ──────────────────────────────────────────────────────────────────

    fn downLevel(self: *Vae, d: *Device, level: usize, start: Map) Error!Map {
        var n: weights.Name = .{};
        var n2: weights.Name = .{};
        var x = start;
        for (0..2) |i| x = try self.block(d, try self.downName(&n, level, i, ""), x, i > 0 or self.old);
        const shrink_name = try self.downName(&n, level, 2, ".resample.1");
        const shrinks = try self.has(shrink_name);
        const time_name = try self.downName(&n2, level, 2, ".time_conv");
        const over_time = shrinks and try self.has(time_name);
        if (shrinks) {
            const small = try self.map(x.frames, x.high / 2, x.wide / 2, x.deep, x.kind);
            const first_filter = self.filter;
            for (0..x.frames) |i| {
                self.filter = first_filter;
                try self.conv(d, shrink_name, .{ .half = x.frame(i) }, x, x.deep, 0, frameOf(small, i), null);
                if (!self.dry) try d.breathe();
            }
            self.heap.give(x.at);
            x = small;
        }
        if (over_time) {
            const s = self.next();
            const own_filter = self.filter;
            self.filter += 1;
            if (self.first) {
                try self.remember(d, s, x);
            } else {
                const half = try self.map(x.frames / 2, x.high, x.wide, x.deep, x.kind);
                var before = s.newer;
                for (0..half.frames) |i| {
                    self.filter = own_filter;
                    try self.conv(d, time_name, .{ .time = .{ .seen = .{ before, x.frame(2 * i), x.frame(2 * i + 1) }, .side = 1 } }, x, x.deep, 0, frameOf(half, i), null);
                    before = x.frame(2 * i + 1);
                }
                try self.remember(d, s, frameOf(x, x.frames - 1));
                self.heap.give(x.at);
                x = half;
            }
        }
        if (self.old) return x;
        const times: u64 = if (over_time) 2 else 1;
        for (0..x.frames) |i| {
            // Before the very first picture there is nothing.
            const from: [2]u64 = if (times == 1) .{ start.frame(i), 0 } else if (self.first) .{ 0, start.frame(0) } else .{ start.frame(2 * i), start.frame(2 * i + 1) };
            if (self.dry) continue;
            try d.run(.add_mean, x.high * x.wide * x.deep, .{ .p = .{ x.frame(i), from[0], from[1], 0, 0, 0 }, .n = .{ @intCast(x.wide), @intCast(x.deep), @intCast(start.deep), if (shrinks) 2 else 1, @intCast(times), nn.number(x.kind), 0, 0, 0, 0 } });
            try d.breathe();
        }
        self.heap.give(start.at);
        return x;
    }

    /// What is to be encoded: [picture][y][x][3], as numbers from -1 to 1 or
    /// as bytes; `nothing`: pictures of an even grey, 0 everywhere.
    pub const From = union(enum) {
        numbers: []const f32,
        bytes: []const u8,
        nothing,

        /// Picture `i`, in `room` if it does not lie ready.
        fn one(f: From, i: usize, room: []f32) []const f32 {
            const n = room.len;
            switch (f) {
                .numbers => |all| return all[i * n ..][0..n],
                .bytes => |all| for (room, all[i * n ..][0..n]) |*x, b| {
                    x.* = @as(f32, @floatFromInt(b)) / 127.5 - 1;
                },
                .nothing => @memset(room, 0),
            }
            return room;
        }
    };

    fn into(self: *Vae, d: *Device, from: From, first: usize, frames: u64, high: u64, wide: u64) Error!Map {
        self.slot = 0;
        self.filter = 0;
        const patch = self.patch;
        const pixel_deep = self.pixelDeep();
        // The pixels keep all their bits, as in image_gen/vae.sig.
        var x = try self.map(frames, high, wide, pixel_deep, .f32);
        if (!self.dry) for (0..@intCast(frames)) |f| {
            const line: usize = @intCast(wide * patch);
            const own = from.one(first + f, whole_room[0 .. @as(usize, @intCast(high * patch)) * line * 3]);
            for (0..@intCast(high * patch)) |v| for (0..line) |u| {
                const to = packed_room[(v / patch * @as(usize, @intCast(wide)) + u / patch) * pixel_deep ..][0..pixel_deep];
                for (own[(v * line + u) * 3 ..][0..3], 0..) |p, c| to[(c * patch + u % patch) * patch + v % patch] = p;
            };
            try d.put(x.frame(f), std.mem.sliceAsBytes(packed_room[0..@intCast(high * wide * pixel_deep)]));
        };
        x = try self.alone(d, "encoder.conv1", null, x, d.fine());
        for (0..self.levels) |i| x = try self.downLevel(d, i, x);
        x = try self.middle(d, "encoder", x);
        return self.alone(d, "encoder.head.2", "encoder.head.0", x, .f32);
    }

    /// Memory for clips of `frames` pictures of `factor` high by `factor` wide
    /// pixels.
    pub fn encodeBytes(self: *Vae, d: *Device, frames: usize, high: usize, wide: usize) Error!u64 {
        _ = try self.begin(d, true);
        defer self.dry = false;
        for (0..@min(1 + (frames - 1) / pictures, 3)) |i| {
            const x = try self.into(d, .nothing, 0, if (i == 0) 1 else pictures, high * self.factor / self.patch, wide * self.factor / self.patch);
            self.heap.give(x.at);
            self.first = false;
        }
        return self.heap.most + self.heap.kept + self.workBytes(d) + 4096;
    }
    /// Told the pictures that are done.
    pub const Told = struct {
        context: ?*anyopaque = null,
        done: ?*const fn (?*anyopaque, pictures: usize) void = null,
    };
    /// `frames` pictures to out[1 + (frames - 1) / 4][high][wide][channel] as
    /// the transformer knows them. `need` is what encodeBytes said; free
    /// memory above it speeds this up.
    pub fn encode(self: *Vae, d: *Device, from: From, frames: usize, high: usize, wide: usize, need: u64, told: Told, out: []f32) Error!void {
        const mark = d.used;
        const free = d.size - d.used;
        const old = try self.begin(d, false);
        defer {
            d.size = old;
            d.used = mark;
        }
        self.spare = free -| need;
        const z = self.deep;
        const n = high * wide;
        std.debug.assert(n * 2 * z <= mixed_room.len and n * self.factor * self.factor * 3 <= whole_room.len);
        for (0..1 + (frames - 1) / pictures) |f| {
            const first = if (f == 0) 0 else 1 + (f - 1) * pictures;
            const x = try self.into(d, from, first, if (f == 0) 1 else pictures, high * self.factor / self.patch, wide * self.factor / self.patch);
            try d.get(std.mem.sliceAsBytes(mixed_room[0 .. n * 2 * z]), x.at);
            for (0..n) |i| for (out[(f * n + i) * z ..][0..z], 0..) |*o, c| {
                var v = self.in_add[c];
                for (mixed_room[i * 2 * z ..][0 .. 2 * z], self.in_mix[c * 2 * z ..][0 .. 2 * z]) |l, w| v += l * w;
                o.* = (v - self.mean[c]) / self.spread[c];
            };
            self.heap.give(x.at);
            self.first = false;
            if (told.done) |say| say(told.context, 1 + f * pictures);
        }
    }
};

test "gaps are used again" {
    var h: Heap = .{ .low = 256, .top = 256 * 11 };
    const a = try h.take(100);
    const b = try h.take(512);
    const c = try h.take(256);
    h.give(b);
    try std.testing.expectEqual(b, try h.take(256));
    try std.testing.expectEqual(c + 256, try h.take(512));
    try std.testing.expectEqual(256 * 10, try h.keep(1));
    try std.testing.expectError(error.OutOfMemory, h.take(256 * 5));
    h.give(a);
    try std.testing.expectEqual(a, try h.take(1));
    try std.testing.expectEqual(256 * 6, h.most);
}
