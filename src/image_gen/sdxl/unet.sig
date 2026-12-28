//! The picture model of Stable Diffusion XL: a net that makes the picture
//! smaller twice and larger again, and looks at the words on its way. Written
//! after diffusers' UNet2DConditionModel (Apache-2.0); the parts have the
//! names of the model's own file.
//!
//! A picture lies as [y][x][channel] in the kind the products read. The
//! matrices stay on the card as the products take them, in the order of their
//! use, as far as there is room; the others come from the file each time.
//! Those of 8 bits a weight stay as they are stored where the room is too
//! small for all, and are unpacked for each use.
const std = @import("std");
const device = @import("../device.sig");
const tiles = @import("../tiles.sig");
const weights = @import("../weights.sig");
const nn = @import("../nn.sig");
const files = @import("files.sig");
const lora = @import("lora.sig");
const text = @import("text.sig");
const Device = device.Device;
const Type = device.Type;
const Error = nn.Error;

/// Channels of the latents.
pub const deep = 4;
/// Sides of the latents are multiples of this.
pub const step_side = 4;
const time_wide = 1280;
const small_time = 320;
const label_wide = 1280 + 6 * 256;
const lanes = 64;
const wave = 10000;
/// Rows at a time in the widest part.
const forward_rows = 2048;
/// Results of a convolution at a time.
const stripe_bytes = 64 << 20;

const resnets = 17;
const spatials = 11;
const max_slots = 800;
const Id = u16;

/// A matrix, or the weights of a convolution.
const Slot = struct {
    m: nn.Matrix,
    /// In the file's list.
    place: u16,
    /// Of a convolution's window; 0 for a matrix.
    side: u8,
    /// On the device; 0: it does not stay there.
    at: u64 = 0,
    ready: bool = false,
    /// It lies there as in the file.
    as_file: bool = false,

    fn bytes(s: *const Slot, d: *const Device) u64 {
        return if (s.as_file) s.m.bytes() else s.unpacked(d);
    }
    pub fn unpacked(s: *const Slot, d: *const Device) u64 {
        return std.mem.alignForward(u64, s.m.outputs * s.m.inputs * device.width(d.operand), 256);
    }
    pub fn small(s: *const Slot) bool {
        return s.side == 0 and switch (s.m.from.kind) {
            .i8, .f8, .f8_wide, .f4, .nf4, .u4_halves => true,
            else => false,
        };
    }
};
const Conv = struct { w: Id, bias: u64, out: u64 };
/// The same with its weights on the device, and those for what is added.
pub const Window = struct { w: u64, w1: u64 = 0, bias: u64, out: u64 };
const Norm = struct { gain: weights.Tensor, offset: weights.Tensor };
/// A matrix that is used on the processor.
const Host = struct {
    w: weights.Tensor,
    bias: weights.Tensor,
    place: u16,

    /// out = matrix . in + bias, and what LoRA files add.
    fn run(h: *const Host, changes: *const lora.Set, in: []const f32, out: []f32) void {
        changes.row(h.place, &h.w, in, out);
        var some: [256]f32 = undefined;
        var at: usize = 0;
        while (at < out.len) : (at += some.len) {
            const part = some[0..@min(some.len, out.len - at)];
            h.bias.read(at, part);
            for (out[at..][0..part.len], part) |*y, x| y.* += x;
        }
    }
};
const Resnet = struct {
    out: u64,
    norm1: Norm,
    conv1: Conv,
    bias1: weights.Tensor,
    time: Host,
    norm2: Norm,
    conv2: Conv,
    skip: ?Conv,
};
const Layer = struct {
    /// Shift and scale, one after the other, before each of the three parts.
    norms: [3]u64,
    /// Queries, keys, values, and back; first over the picture, then the words.
    looks: [2][4]Id,
    back_bias: [2]u64,
    grow: Id,
    grow_bias: u64,
    shrink: Id,
    shrink_bias: u64,
};
const Spatial = struct {
    c: u64,
    norm: Norm,
    in: Conv,
    out: Conv,
    layers: [10]Layer,
    count: usize,
};
pub const Picture = struct {
    at: u64,
    high: u64,
    wide: u64,
    c: u64,
    kind: Type,

    fn numbers(p: Picture) u64 {
        return p.high * p.wide * p.c;
    }
};

/// What another net, which looked at a second picture, adds to the numbers on
/// their way, at some of ten places: behind each of the nine parts of the way
/// down, and behind the middle.
pub const Extra = struct {
    pub const middle = 9;
    /// f32 [y][x][channel] on the device.
    pub const Sheet = struct { at: u64, numbers: u64 };
    sheets: [middle + 1]?Sheet = @splat(null),
    /// A row of zeros.
    zeros: u64 = 0,

    pub fn add(e: *const Extra, d: *Device, place: usize, x: Picture) Error!void {
        const s = e.sheets[place] orelse return;
        std.debug.assert(s.numbers == x.numbers());
        try d.run(.finish, s.numbers, .{ .p = .{ s.at, e.zeros, x.at, x.at, 0, 0 }, .n = .{ @intCast(x.c), nn.number(x.kind), nn.number(x.kind), 0, 0, 0, 0, 0, 0, 0 } });
    }
};

/// What a time and the prompt's one line add in each resnet.
pub const Time = [resnets][time_wide]f32;

pub const Unet = struct {
    file: *const files.UnetFile = undefined,
    changes: lora.Set = .{},
    slots: [max_slots]Slot = undefined,
    slot_count: usize = 0,
    /// Where they start on the device.
    first: u64 = 0,
    in: Conv = undefined,
    down: [2]Conv = undefined,
    up: [2]Conv = undefined,
    out_norm: Norm = undefined,
    out: Conv = undefined,
    resnet: [resnets]Resnet = undefined,
    spatial: [spatials]Spatial = undefined,
    times: [2]Host = undefined,
    labels: [2]Host = undefined,

    /// The parts, and on the device all that is no large matrix.
    pub fn place(self: *Unet, d: *Device, file: *const files.UnetFile) Error!void {
        self.file = file;
        self.slot_count = 0;
        self.times = .{ try self.host("time_embed.0", time_wide, small_time), try self.host("time_embed.2", time_wide, time_wide) };
        self.labels = .{ try self.host("label_emb.0.0", time_wide, label_wide), try self.host("label_emb.0.2", time_wide, time_wide) };
        self.in = try self.conv(d, "input_blocks.0.0", 320, deep, 3);
        var r: usize = 0;
        var s: usize = 0;
        var c: u64 = 320;
        var name: weights.Name = .{};
        var left: [9]u64 = undefined;
        left[0] = c;
        for (1..9) |i| {
            if (i % 3 == 0) {
                self.down[i / 3 - 1] = try self.conv(d, try name.of("input_blocks.{d}.0.op", .{i}), c, c, 3);
            } else {
                const wide: u64 = if (i < 3) 320 else if (i < 6) 640 else 1280;
                self.resnet[r] = try self.openResnet(d, try name.of("input_blocks.{d}.0", .{i}), c, wide);
                r += 1;
                c = wide;
                if (i > 3) {
                    try self.openSpatial(d, &self.spatial[s], try name.of("input_blocks.{d}.1", .{i}), c, if (i < 6) 2 else 10);
                    s += 1;
                }
            }
            left[i] = c;
        }
        self.resnet[r] = try self.openResnet(d, "middle_block.0", c, c);
        try self.openSpatial(d, &self.spatial[s], "middle_block.1", c, 10);
        self.resnet[r + 1] = try self.openResnet(d, "middle_block.2", c, c);
        r += 2;
        s += 1;
        for (0..9) |i| {
            const wide: u64 = if (i < 3) 1280 else if (i < 6) 640 else 320;
            self.resnet[r] = try self.openResnet(d, try name.of("output_blocks.{d}.0", .{i}), c + left[8 - i], wide);
            r += 1;
            c = wide;
            if (i < 6) {
                try self.openSpatial(d, &self.spatial[s], try name.of("output_blocks.{d}.1", .{i}), c, if (i < 3) 10 else 2);
                s += 1;
            }
            if (i == 2 or i == 5) self.up[i / 3] = try self.conv(d, try name.of("output_blocks.{d}.2.conv", .{i}), c, c, 3);
        }
        std.debug.assert(r == resnets and s == spatials);
        self.out_norm = try self.norm("out.0", c);
        self.out = try self.conv(d, "out.2", deep, c, 3);
        self.first = d.base + d.used;
    }

    fn tensor(self: *Unet, name: []const u8, comptime end: []const u8, shape: []const u64) Error!weights.Tensor {
        var full: weights.Name = .{};
        return self.file.any(try full.of("{s}" ++ end, .{name}), shape);
    }
    fn placeOf(self: *Unet, name: []const u8) Error!u16 {
        var full: weights.Name = .{};
        return files.placeOf(self.file, try full.of("{s}.weight", .{name}));
    }
    fn host(self: *Unet, name: []const u8, outputs: u64, inputs: u64) Error!Host {
        return .{ .w = try self.tensor(name, ".weight", &.{ outputs, inputs }), .bias = try self.tensor(name, ".bias", &.{outputs}), .place = try self.placeOf(name) };
    }
    fn slot(self: *Unet, name: []const u8, outputs: u64, inputs: u64, side: u8) Error!Id {
        const t = if (side == 0) try self.tensor(name, ".weight", &.{ outputs, inputs }) else try self.tensor(name, ".weight", &.{ outputs, inputs, side, side });
        if (self.slot_count == max_slots) return error.WrongModel;
        self.slots[self.slot_count] = .{ .m = .{ .from = t, .outputs = outputs, .inputs = t.values / outputs }, .place = try self.placeOf(name), .side = side };
        self.slot_count += 1;
        return @intCast(self.slot_count - 1);
    }
    fn conv(self: *Unet, d: *Device, name: []const u8, outputs: u64, inputs: u64, side: u8) Error!Conv {
        return .{ .w = try self.slot(name, outputs, inputs, side), .bias = try nn.vector(d, try self.tensor(name, ".bias", &.{outputs})), .out = outputs };
    }
    fn norm(self: *Unet, name: []const u8, c: u64) Error!Norm {
        return .{ .gain = try self.tensor(name, ".weight", &.{c}), .offset = try self.tensor(name, ".bias", &.{c}) };
    }
    fn openResnet(self: *Unet, d: *Device, name: []const u8, in: u64, out: u64) Error!Resnet {
        var n: weights.Name = .{};
        return .{
            .out = out,
            .norm1 = try self.norm(try n.of("{s}.in_layers.0", .{name}), in),
            .conv1 = try self.conv(d, try n.of("{s}.in_layers.2", .{name}), out, in, 3),
            .bias1 = try self.tensor(try n.of("{s}.in_layers.2", .{name}), ".bias", &.{out}),
            .time = try self.host(try n.of("{s}.emb_layers.1", .{name}), out, time_wide),
            .norm2 = try self.norm(try n.of("{s}.out_layers.0", .{name}), out),
            .conv2 = try self.conv(d, try n.of("{s}.out_layers.3", .{name}), out, out, 3),
            .skip = if (in == out) null else try self.conv(d, try n.of("{s}.skip_connection", .{name}), out, in, 1),
        };
    }
    fn openSpatial(self: *Unet, d: *Device, s: *Spatial, name: []const u8, c: u64, count: usize) Error!void {
        var n: weights.Name = .{};
        s.c = c;
        s.count = count;
        s.norm = try self.norm(try n.of("{s}.norm", .{name}), c);
        s.in = try self.conv(d, try n.of("{s}.proj_in", .{name}), c, c, 0);
        for (s.layers[0..count], 0..) |*l, i| {
            for (&l.norms, 1..) |*to, k| {
                const both = try self.norm(try n.of("{s}.transformer_blocks.{d}.norm{d}", .{ name, i, k }), c);
                to.* = try d.take(2 * c * 4);
                var room: [2 * 1280]f32 = undefined;
                const line = room[0..@intCast(2 * c)];
                both.offset.read(0, line[0..@intCast(c)]);
                both.gain.read(0, line[@intCast(c)..]);
                try d.put(to.*, std.mem.sliceAsBytes(line));
            }
            for (&l.looks, &l.back_bias, 1..) |*four, *bias, k| {
                for (four, [_][]const u8{ "to_q", "to_k", "to_v", "to_out.0" }, 0..) |*id, part_name, p| {
                    const full = try n.of("{s}.transformer_blocks.{d}.attn{d}.{s}", .{ name, i, k, part_name });
                    id.* = try self.slot(full, c, if (k == 2 and (p == 1 or p == 2)) text.wide else c, 0);
                    if (p == 3) bias.* = try nn.vector(d, try self.tensor(full, ".bias", &.{c}));
                }
            }
            const grow = try n.of("{s}.transformer_blocks.{d}.ff.net.0.proj", .{ name, i });
            l.grow = try self.slot(grow, 8 * c, c, 0);
            l.grow_bias = try nn.vector(d, try self.tensor(grow, ".bias", &.{8 * c}));
            const shrink = try n.of("{s}.transformer_blocks.{d}.ff.net.2", .{ name, i });
            l.shrink = try self.slot(shrink, c, 4 * c, 0);
            l.shrink_bias = try nn.vector(d, try self.tensor(shrink, ".bias", &.{c}));
        }
        s.out = try self.conv(d, try n.of("{s}.proj_out", .{name}), c, c, 0);
    }

    // ── Where the matrices are ──────────────────────────────────────────────

    /// Gives as many matrices a place as leave `room` free, and says where the
    /// free part starts.
    pub fn keep(self: *Unet, d: *const Device, all: bool, room: u64) u64 {
        var at = self.first - d.base;
        // The processor uses the file itself.
        var more = all and d.card != null;
        var whole = at + room;
        for (self.slots[0..self.slot_count]) |*s| whole += s.unpacked(d);
        for (self.slots[0..self.slot_count]) |*s| {
            const as_stored = more and whole > d.size and s.small();
            if (s.as_file != as_stored) s.ready = false;
            s.as_file = as_stored;
            const bytes = s.bytes(d);
            more = more and at + bytes + room <= d.size;
            const to = if (more) d.base + at else 0;
            if (s.at != to) s.ready = false;
            s.at = to;
            if (more) at += bytes;
        }
        return at;
    }
    /// Makes the next matrices ready that have a place. False: all are.
    /// `check`: look for damage first.
    pub fn load(self: *Unet, d: *Device, check: bool) Error!bool {
        const some = 128 << 20;
        var done: u64 = 0;
        for (self.slots[0..self.slot_count], 0..) |*s, i| {
            if (s.at == 0 or s.ready) continue;
            if (done >= some) return true;
            // The disk works ahead.
            if (done == 0) for (self.slots[i..@min(self.slot_count, i + 24)]) |*next| device.Pages.soon(next.m.from.bytes);
            if (check) try s.m.from.check(d.pool, "a matrix of the picture model");
            if (s.as_file) try s.m.keep(d, s.at) else try self.make(d, s, s.at);
            try d.breathe();
            device.Pages.done(s.m.from.bytes);
            s.ready = true;
            done += s.bytes(d);
        }
        return done != 0;
    }
    pub fn checkRest(self: *Unet, pool: anytype) Error!void {
        for (self.slots[0..self.slot_count]) |*s| if (s.at == 0) {
            try s.m.from.check(pool, "a matrix of the picture model");
            device.Pages.done(s.m.from.bytes);
        };
    }
    /// What lies from `from` on is used for something else until `load`.
    pub fn yield(self: *Unet, d: *const Device, from: u64) void {
        for (self.slots[0..self.slot_count]) |*s| {
            if (s.at != 0 and s.at + s.bytes(d) > from) s.ready = false;
        }
    }
    /// After other LoRA files were opened.
    pub fn changed(self: *Unet, pool: anytype) void {
        var hosts: [resnets + 4]*const Host = undefined;
        for (hosts[0..resnets], &self.resnet) |*h, *r| h.* = &r.time;
        hosts[resnets..].* = .{ &self.times[0], &self.times[1], &self.labels[0], &self.labels[1] };
        self.changes.prepare(pool, &hosts);
        self.touched();
    }
    /// Those that the LoRA files in use change have to be made again.
    pub fn touched(self: *Unet) void {
        if (self.changes.count == 0) return;
        for (self.slots[0..self.slot_count]) |*s| {
            if (s.ready and self.changes.touch(.unet, s.place)) s.ready = false;
        }
    }
    pub fn part(self: *const Unet) f32 {
        var all: u32 = 0;
        var ready: u32 = 0;
        for (self.slots[0..self.slot_count]) |*s| if (s.at != 0) {
            all += 1;
            ready += @intFromBool(s.ready);
        };
        return if (all == 0) 1 else @as(f32, @floatFromInt(ready)) / @as(f32, @floatFromInt(all));
    }
    /// All of them on the device.
    pub fn matrixBytes(file: *const files.UnetFile) u64 {
        var sum: u64 = 0;
        for (file.index.tensors) |*t| sum += std.mem.alignForward(u64, t.size * 2, 256);
        return sum;
    }

    /// A matrix as the products read it, with what LoRA files add.
    fn make(self: *Unet, d: *Device, s: *const Slot, to: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        var room: [lora.max_files]nn.Added = undefined;
        var m = s.m;
        m.place = if (s.as_file and s.ready) s.at else 0;
        m.added = try self.changes.send(d, s.place, &room);
        return layOut(d, &m, s.side, to);
    }
    /// A matrix, or a convolution's weights as its products read them; `side`
    /// of its window, 0 for a matrix.
    pub fn layOut(d: *Device, m: *const nn.Matrix, side: u8, to: u64) Error!void {
        if (side <= 1) return m.unpackTo(d, to);
        const mark = d.used;
        defer d.used = mark;
        const flat = try d.take(m.outputs * m.inputs * device.width(d.operand));
        try m.unpackTo(d, flat);
        const places = @as(u64, side) * side;
        try d.run(.filter, m.outputs * m.inputs, .{ .p = .{ flat, to, 0, 0, 0, 0 }, .n = .{ @intCast(m.inputs / places), @intCast(places), nn.number(d.operand), nn.number(d.operand), 0, 0, 0, 0, 0, 0 } });
    }
    fn weight(self: *Unet, d: *Device, id: Id) Error!u64 {
        const s = &self.slots[id];
        if (s.at != 0 and s.ready and !s.as_file) return s.at;
        const to = try d.take(s.unpacked(d));
        try self.make(d, s, to);
        return to;
    }

    // ── What the time says ──────────────────────────────────────────────────

    /// Cosines, then sines.
    fn waves(x: f64, out: []f32) void {
        const half = out.len / 2;
        for (0..half) |i| {
            const angle = x * @exp(-@log(@as(f64, wave)) * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(half)));
            out[i] = @floatCast(@cos(angle));
            out[half + i] = @floatCast(@sin(angle));
        }
    }
    fn bend(x: []f32) void {
        for (x) |*v| v.* = v.* / (1 + @exp(-v.*));
    }
    /// The prompt's one line and the picture's size, the same for all steps.
    pub fn label(self: *const Unet, pooled: *const [text.pooled_wide]f32, high: u32, wide: u32, out: *[time_wide]f32) void {
        var in: [label_wide]f32 = undefined;
        in[0..text.pooled_wide].* = pooled.*;
        // The size it was cut from, where the cut begins, the size it has.
        const sizes = [_]u32{ high, wide, 0, 0, high, wide };
        for (sizes, 0..) |x, i| waves(@floatFromInt(x), in[text.pooled_wide + i * 256 ..][0..256]);
        var between: [time_wide]f32 = undefined;
        self.labels[0].run(&self.changes, &in, &between);
        bend(&between);
        self.labels[1].run(&self.changes, &between, out);
    }
    pub fn time(self: *const Unet, pool: anytype, t: f64, prompt: *const [time_wide]f32, out: *Time) void {
        var in: [small_time]f32 = undefined;
        waves(t, &in);
        var between: [time_wide]f32 = undefined;
        self.times[0].run(&self.changes, &in, &between);
        bend(&between);
        var all: [time_wide]f32 = undefined;
        self.times[1].run(&self.changes, &between, &all);
        for (&all, prompt) |*x, y| x.* += y;
        bend(&all);
        const Job = struct {
            net: *const Unet,
            in: *const [time_wide]f32,
            out: *Time,
            pub fn run(j: *const @This(), i: usize) void {
                const r = &j.net.resnet[i];
                r.time.run(&j.net.changes, j.in, j.out[i][0..@intCast(r.out)]);
            }
        };
        pool.each(resnets, &Job{ .net = self, .in = &all, .out = out });
    }

    // ── A step ──────────────────────────────────────────────────────────────

    /// Memory that `step` takes at most beside the matrices that stay.
    pub fn stepBytes(self: *const Unet, d: *const Device, high: u64, wide: u64) u64 {
        const bytes = high * wide * 18_000 + (256 << 20);
        return (if (d.operand == .f32) 2 * bytes else bytes) + @as(u64, if (self.changes.count != 0) nn.added_room + @max(64 << 20, self.changes.most(d)) else 0);
    }

    /// The noise the model sees in x[high][wide][4], to `out`. `said` are the
    /// prompt's `count` tokens [count][2048] in the kind the products read.
    pub fn step(self: *Unet, d: *Device, latents: []const f32, high: u64, wide: u64, now: *const Time, said: u64, count: u64, extra: ?*const Extra, out: []f32) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const pixels = high * wide;
        const kind = device.width(d.operand);
        // By turns: what is made from one goes to the other.
        const two = [2]u64{ try d.take(pixels * 640 * kind), try d.take(pixels * 640 * kind) };
        const raw = try d.take(pixels * deep * 4);
        try d.put(raw, std.mem.sliceAsBytes(latents[0..@intCast(pixels * deep)]));
        var x: Picture = .{ .at = raw, .high = high, .wide = wide, .c = deep, .kind = .f32 };
        var skips: [9]Picture = undefined;
        x = try self.convolve(d, &self.in, x, try d.take(pixels * 320 * kind), .{});
        skips[0] = x;
        var r: usize = 0;
        var s: usize = 0;
        for (skips[1..], 1..) |*skip, i| {
            if (i % 3 == 0) {
                x = try self.convolve(d, &self.down[i / 3 - 1], x, try d.take(x.numbers() / 4 * kind), .{ .step = 2 });
            } else {
                const res = &self.resnet[r];
                x = try self.runResnet(d, res, x, &now[r], try d.take(x.high * x.wide * res.out * kind));
                r += 1;
                if (i > 3) {
                    try self.runSpatial(d, &self.spatial[s], x, said, count);
                    s += 1;
                }
            }
            if (extra) |e| try e.add(d, i, x);
            skip.* = x;
            try d.breathe();
        }
        x = try self.runResnet(d, &self.resnet[r], x, &now[r], two[0]);
        try self.runSpatial(d, &self.spatial[s], x, said, count);
        x = try self.runResnet(d, &self.resnet[r + 1], x, &now[r + 1], two[1]);
        if (extra) |e| try e.add(d, Extra.middle, x);
        r += 2;
        s += 1;
        try d.breathe();
        var other: usize = 0;
        for (0..9) |i| {
            const skip = skips[8 - i];
            {
                const inside = d.used;
                defer d.used = inside;
                var both = x;
                both.c += skip.c;
                both.at = try d.take(both.numbers() * kind);
                try d.run(.join, both.numbers(), .{ .p = .{ x.at, skip.at, both.at, 0, 0, 0 }, .n = .{ @intCast(x.c), @intCast(skip.c), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0 } });
                x = try self.runResnet(d, &self.resnet[r], both, &now[r], two[other]);
            }
            other = 1 - other;
            r += 1;
            if (i < 6) {
                try self.runSpatial(d, &self.spatial[s], x, said, count);
                s += 1;
            }
            if (i == 2 or i == 5) {
                x = try self.convolve(d, &self.up[i / 3], x, two[other], .{ .zoom = 2 });
                other = 1 - other;
            }
            try d.breathe();
        }
        const evened = try groupNorm(d, x, &self.out_norm, 1e-5);
        x = try self.convolve(d, &self.out, x, try d.take(pixels * deep * 4), .{ .norm = evened, .kind = .f32 });
        try d.get(std.mem.sliceAsBytes(out[0..@intCast(pixels * deep)]), x.at);
    }

    fn groupNorm(d: *Device, x: Picture, n: *const Norm, epsilon: f64) Error!u64 {
        return nn.groupNorm(d, x.at, .{ x.high, x.wide, x.c }, x.kind, 1, epsilon, n.gain, n.offset);
    }

    pub const How = struct {
        /// From `groupNorm`: evened out, then silu.
        norm: u64 = 0,
        /// Instead of the convolution's own.
        bias: u64 = 0,
        step: u32 = 1,
        zoom: u32 = 1,
        /// Added to the result, itself or through a matrix.
        add: ?Picture = null,
        through: ?*const Conv = null,
        kind: ?Type = null,
        /// Nothing below 0 in the result.
        cut: bool = false,
    };
    /// A 3x3 convolution into `to`.
    fn convolve(self: *Unet, d: *Device, c: *const Conv, x: Picture, to: u64, how: How) Error!Picture {
        const mark = d.used;
        defer d.used = mark;
        const w = try self.weight(d, c.w);
        const w1 = if (how.through) |t| try self.weight(d, t.w) else 0;
        return convolved(d, .{ .w = w, .w1 = w1, .bias = c.bias, .out = c.out }, x, to, how);
    }
    pub fn convolved(d: *Device, c: Window, x: Picture, to: u64, how: How) Error!Picture {
        const mark = d.used;
        defer d.used = mark;
        const kind = d.operand;
        const out_kind = how.kind orelse kind;
        const high = x.high * how.zoom / how.step;
        const wide = x.wide * how.zoom / how.step;
        const seen = 9 * x.c;
        const tiled = d.card != null and x.kind == .f16 and x.c % 16 == 0;
        var from = x.at;
        if (tiled and how.norm != 0) {
            from = try d.take(x.numbers() * device.width(kind));
            try d.run(.normed, x.numbers(), .{ .p = .{ x.at, how.norm, from, 0, 0, 0 }, .n = .{ @intCast(x.c), nn.number(kind), nn.number(kind), 1, 0, 0, 0, 0, 0, 0 } });
        }
        const line_bytes = wide * (c.out + if (tiled) 0 else seen) * 4;
        const lines: u64 = std.math.clamp(@as(u64, stripe_bytes) / line_bytes, 1, high);
        const gathered = if (tiled) 0 else try d.take(lines * wide * seen * device.width(kind));
        const y = try d.take(lines * wide * c.out * 4);
        const y1 = if (c.w1 != 0) try d.take(lines * wide * c.out * 4) else 0;
        var line: u64 = 0;
        while (line < high) : (line += lines) {
            const rows = @min(lines, high - line) * wide;
            if (tiled) {
                try d.convolve(.{
                    .p = .{ from, from, from, c.w, y, 0 },
                    .n = .{ @intCast(x.wide), @intCast(x.high), @intCast(x.c), @intCast(line), tiles.Convolution.shape(3, 1, how.step, how.zoom) | tiles.Convolution.even, @intCast(c.out), d.together, @intCast(rows), @intCast(wide), 0 },
                });
            } else {
                try d.run(.around, rows * seen, .{
                    .p = .{ x.at, how.norm, gathered, 0, 0, 0 },
                    .n = .{ @intCast(x.wide), @intCast(x.high), @intCast(x.c), nn.number(x.kind), @intCast(line), how.step, how.zoom, @intCast(wide), nn.number(kind), 1 },
                });
                try d.multiply(.{ .rows = rows, .inner = seen, .columns = c.out, .x = gathered, .w = c.w, .out = y });
            }
            var other: u64 = 0;
            var other_kind = kind;
            if (how.add) |a| {
                other = a.at + line * wide * a.c * device.width(kind);
                if (how.through) |t| {
                    try d.multiply(.{ .rows = rows, .inner = a.c, .columns = c.out, .x = other, .w = c.w1, .out = y1 });
                    try d.run(.bias, rows * c.out, .{ .p = .{ y1, t.bias, 0, 0, 0, 0 }, .n = .{ @intCast(c.out), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
                    other = y1;
                    other_kind = .f32;
                }
            }
            try d.run(.finish, rows * c.out, .{
                .p = .{ y, if (how.bias != 0) how.bias else c.bias, other, to + line * wide * c.out * device.width(out_kind), 0, 0 },
                .n = .{ @intCast(c.out), nn.number(other_kind), nn.number(out_kind), @intFromBool(how.cut), 0, 0, 0, 0, 0, 0 },
            });
        }
        return .{ .at = to, .high = high, .wide = wide, .c = c.out, .kind = out_kind };
    }

    fn runResnet(self: *Unet, d: *Device, r: *const Resnet, x: Picture, now: *const [time_wide]f32, to: u64) Error!Picture {
        const mark = d.used;
        defer d.used = mark;
        const between = try d.take(x.high * x.wide * r.out * device.width(d.operand));
        const bias = try d.take(r.out * 4);
        var room: [time_wide]f32 = undefined;
        const sum = room[0..@intCast(r.out)];
        r.bias1.read(0, sum);
        for (sum, now[0..sum.len]) |*a, b| a.* += b;
        try d.put(bias, std.mem.sliceAsBytes(sum));
        const h = try self.convolve(d, &r.conv1, x, between, .{ .norm = try groupNorm(d, x, &r.norm1, 1e-5), .bias = bias });
        return self.convolve(d, &r.conv2, h, to, .{
            .norm = try groupNorm(d, h, &r.norm2, 1e-5),
            .add = x,
            .through = if (r.skip) |*s| s else null,
        });
    }

    /// The picture as tokens that look at each other and at the words; the
    /// result takes the picture's place.
    fn runSpatial(self: *Unet, d: *Device, s: *const Spatial, p: Picture, said: u64, count: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const kind = d.operand;
        const n = p.high * p.wide;
        const c = s.c;
        const x = try d.take(n * c * 4);
        const in = try d.take(n * c * device.width(kind));
        const evened = try groupNorm(d, p, &s.norm, 1e-6);
        try d.run(.normed, n * c, .{ .p = .{ p.at, evened, in, 0, 0, 0 }, .n = .{ @intCast(c), nn.number(kind), nn.number(kind), 0, 0, 0, 0, 0, 0, 0 } });
        try self.product(d, s.in.w, in, n, x);
        try addBias(d, x, s.in.bias, n, c);
        for (s.layers[0..s.count]) |*l| {
            try self.look(d, l, 0, x, n, c, 0, n);
            try self.look(d, l, 1, x, n, c, said, count);
            try self.forward(d, l, x, n, c);
            if (d.stop.now()) return error.Cancelled;
        }
        try narrowed(d, x, in, n * c);
        const y = try d.take(n * c * 4);
        try self.product(d, s.out.w, in, n, y);
        try d.run(.finish, n * c, .{ .p = .{ y, s.out.bias, p.at, p.at, 0, 0 }, .n = .{ @intCast(c), nn.number(kind), nn.number(kind), 0, 0, 0, 0, 0, 0, 0 } });
    }

    /// out = x . matrix
    fn product(self: *Unet, d: *Device, id: Id, x: u64, rows: u64, out: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const m = &self.slots[id].m;
        try d.multiply(.{ .rows = rows, .inner = m.inputs, .columns = m.outputs, .x = x, .w = try self.weight(d, id), .out = out });
    }
    fn addBias(d: *Device, x: u64, bias: u64, rows: u64, c: u64) Error!void {
        try d.run(.bias, rows * c, .{ .p = .{ x, bias, 0, 0, 0, 0 }, .n = .{ @intCast(c), 0, 0, 0, 0, 0, 0, 0, 0, 0 } });
    }
    fn narrowed(d: *Device, from: u64, to: u64, numbers: u64) Error!void {
        try d.run(.convert, numbers, .{ .p = .{ from, to, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
    }
    /// Each row evened out, then scaled and shifted, in the products' kind.
    fn layerNorm(d: *Device, x: u64, both: u64, rows: u64, c: u64, out: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const moments = try d.take(rows * 8);
        try d.run(.row_moments, rows, .{ .p = .{ x, moments, 0, 0, 0, 0 }, .n = .{ @intCast(c), 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .f = .{ 1e-5, 0 } });
        try d.run(.shifted, rows * c, .{ .p = .{ x, moments, both, out, 0, 0 }, .n = .{ @intCast(c), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
    }
    /// x += (y + bias)
    fn onto(d: *Device, x: u64, y: u64, bias: u64, rows: u64, c: u64) Error!void {
        try d.run(.finish, rows * c, .{ .p = .{ y, bias, x, x, 0, 0 }, .n = .{ @intCast(c), nn.number(.f32), nn.number(.f32), 0, 0, 0, 0, 0, 0, 0 } });
    }

    /// Attention over the picture itself (`at` is 0) or over `keys` rows at `at`.
    fn look(self: *Unet, d: *Device, l: *const Layer, which: usize, x: u64, n: u64, c: u64, at: u64, keys: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const kind = device.width(d.operand);
        const in = try d.take(n * c * kind);
        try layerNorm(d, x, l.norms[which], n, c, in);
        const y = try d.take(@max(n, keys) * c * 4);
        var qkv: [3]u64 = undefined;
        for (&qkv, l.looks[which][0..3], 0..) |*to, id, i| {
            const rows = if (i == 0) n else keys;
            to.* = try d.take(rows * c * kind);
            try self.product(d, id, if (i == 0 or at == 0) in else at, rows, y);
            try d.run(.sort_heads, rows * c, .{ .p = .{ y, 0, 0, 0, to.*, 0 }, .n = .{ lanes, @intCast(c / lanes), 0, @intCast(c), @intCast(rows), nn.number(d.operand), 0, 0, 0, 0 } });
        }
        try (nn.Attention{ .q = qkv[0], .k = qkv[1], .v = qkv[2], .heads = c / lanes, .lanes = lanes, .queries = n, .keys = keys, .room = 64 << 20 }).run(d, y);
        try narrowed(d, y, in, n * c);
        try self.product(d, l.looks[which][3], in, n, y);
        try onto(d, x, y, l.back_bias[which], n, c);
    }

    /// Four times as wide, each number times how open its gate is, and back.
    fn forward(self: *Unet, d: *Device, l: *const Layer, x: u64, n: u64, c: u64) Error!void {
        const mark = d.used;
        defer d.used = mark;
        const kind = device.width(d.operand);
        const wide = 4 * c;
        const some: u64 = @min(n, forward_rows);
        const in = try d.take(some * c * kind);
        const a = try d.take(some * wide * 4);
        const gate = try d.take(some * wide * 4);
        const both = try d.take(some * wide * kind);
        const grow = try self.weight(d, l.grow);
        const shrink = try self.weight(d, l.shrink);
        var row: u64 = 0;
        while (row < n) : (row += some) {
            const rows = @min(some, n - row);
            const here = x + row * c * 4;
            try layerNorm(d, here, l.norms[2], rows, c, in);
            try d.multiply(.{ .rows = rows, .inner = c, .columns = wide, .x = in, .w = grow, .out = a });
            try addBias(d, a, l.grow_bias, rows, wide);
            try d.multiply(.{ .rows = rows, .inner = c, .columns = wide, .x = in, .w = grow + wide * c * kind, .out = gate });
            try d.run(.gelu_exact, rows * wide, .{ .p = .{ gate, l.grow_bias + wide * 4, a, both, 0, 0 }, .n = .{ @intCast(wide), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
            // The result fits where the gate was.
            try d.multiply(.{ .rows = rows, .inner = wide, .columns = c, .x = both, .w = shrink, .out = gate });
            try onto(d, here, gate, l.shrink_bias, rows, c);
        }
    }
};
