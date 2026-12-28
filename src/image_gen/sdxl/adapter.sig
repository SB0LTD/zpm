//! A small net that looks once at a picture of edges and tells the picture
//! model on its way down where things are: a T2I-Adapter (Mou et al.,
//! "T2I-Adapter: Learning Adapters to Dig out More Controllable Ability for
//! Text-to-Image Diffusion Models", 2023). Written after diffusers'
//! FullAdapterXL (Apache-2.0); made for TencentARC/t2i-adapter-canny-sdxl-1.0
//! (Apache-2.0).
//!
//! The picture lies as [y][x][channel]; 16 x 16 pixels are one place of it.
const std = @import("std");
const device = @import("../device.sig");
const weights = @import("../weights.sig");
const nn = @import("../nn.sig");
const unet = @import("unet.sig");
const Device = device.Device;
const Error = nn.Error;
const Picture = unet.Picture;
const Extra = unet.Extra;

/// Pixels to a place, a side; in latents it is 2.
const side = 16;
const seen = 3 * side * side;
const channels = [_]u64{ 320, 640, 1280, 1280 };
/// Where each of the four results goes: behind the first halving, behind the
/// last parts of the second and third size, and behind the middle.
const places = [_]usize{ 3, 5, 8, Extra.middle };
/// The third part halves the picture.
const halving = 2;

fn sideOf(part: usize) u64 {
    return if (part < halving) 2 else 4;
}

pub const Adapter = struct {
    file: weights.SafetensorsOf(64) = .{},

    /// The bytes stay as long as this is used.
    pub fn open(self: *Adapter, bytes: []const u8) Error!void {
        if (std.mem.indexOf(u8, bytes[0..@min(bytes.len, 1 << 16)], "\"controlnet_") != null) return weights.refuse("it is a ControlNet, and this engine takes a T2I-Adapter for Stable Diffusion XL here", "the file");
        try self.file.open(bytes);
        self.file.strip("adapter.");
        _ = try self.file.tensor("conv_in.weight", &.{ channels[0], seen, 3, 3 });
    }

    /// What `run` leaves on the device, for `high` x `wide` latents.
    pub fn bytesFor(high: u64, wide: u64) u64 {
        var sum: u64 = std.mem.alignForward(u64, channels[3] * 4, 256);
        for (channels, 0..) |c, part| sum += std.mem.alignForward(u64, high / sideOf(part) * (wide / sideOf(part)) * c * 4, 256);
        return sum;
    }
    /// Beside that, while it works.
    pub fn workBytes(d: *const Device, high: u64, wide: u64) u64 {
        const n = high / 2 * (wide / 2);
        return n * (3 * 640 * device.width(d.operand) + (640 + seen) * 4 + seen * device.width(d.operand)) + 2 * 9 * 1280 * 1280 * device.width(d.operand) + (200 << 20);
    }

    /// Looks at `pixels` [8 high][8 wide][3], -1 to 1 for black and white.
    /// Memory for the result is taken and stays; it counts `strength` times.
    pub fn run(self: *const Adapter, d: *Device, pixels: []const f32, high: u64, wide: u64, strength: f32) Error!Extra {
        var out: Extra = .{};
        const h = high / 2;
        const w = wide / 2;
        const kind = device.width(d.operand);
        out.zeros = try d.take(channels[3] * 4);
        try nothing(d, out.zeros, channels[3] * 4);
        for (channels, places, 0..) |c, place, part| {
            const n = high / sideOf(part) * (wide / sideOf(part)) * c;
            out.sheets[place] = .{ .at = try d.take(n * 4), .numbers = n };
        }
        const mark = d.used;
        defer d.used = mark;
        // By turns, and what lies between the two layers of a block.
        const two = [2]u64{ try d.take(h * w * 640 * kind), try d.take(h * w * 640 * kind) };
        const between = try d.take(h * w * 640 * kind);
        const y = try d.take(h * w * 640 * 4);
        var turn: usize = 0;
        var x: Picture = undefined;
        {
            const inside = d.used;
            defer d.used = inside;
            const raw = try d.take(h * w * seen * 4);
            const in = try d.take(h * w * seen * kind);
            try spread(d, pixels, @intCast(h), @intCast(w), raw);
            try d.run(.convert, h * w * seen, .{ .p = .{ raw, in, 0, 0, 0, 0 }, .n = .{ nn.number(.f32), nn.number(d.operand), 0, 0, 0, 0, 0, 0, 0, 0 } });
            const first = try self.window(d, "conv_in", channels[0], seen, 3);
            x = try unet.Unet.convolved(d, first, .{ .at = in, .high = h, .wide = w, .c = seen, .kind = d.operand }, two[0], .{});
        }
        for (channels, places, 0..) |c, place, part| {
            var name: weights.Name = .{};
            if (part == halving) {
                const half: Picture = .{ .at = two[1 - turn], .high = x.high / 2, .wide = x.wide / 2, .c = x.c, .kind = x.kind };
                try nothing(d, half.at, half.high * half.wide * half.c * kind);
                try d.run(.add_mean, half.high * half.wide * half.c, .{ .p = .{ half.at, x.at, 0, 0, 0, 0 }, .n = .{ @intCast(half.wide), @intCast(half.c), @intCast(x.c), 2, 1, nn.number(x.kind), 0, 0, 0, 0 } });
                x = half;
                turn = 1 - turn;
            }
            const n = x.high * x.wide;
            if (c != x.c) {
                const inside = d.used;
                defer d.used = inside;
                const m = try self.window(d, try name.of("body.{d}.in_conv", .{part}), c, x.c, 1);
                try d.multiply(.{ .rows = n, .inner = x.c, .columns = c, .x = x.at, .w = m.w, .out = y });
                try finish(d, y, m.bias, 0, two[1 - turn], n, c, d.operand, 1);
                x.at = two[1 - turn];
                x.c = c;
                turn = 1 - turn;
            }
            for (0..2) |i| {
                const inside = d.used;
                defer d.used = inside;
                const wide3 = try self.window(d, try name.of("body.{d}.resnets.{d}.block1", .{ part, i }), c, c, 3);
                const found = try unet.Unet.convolved(d, wide3, x, between, .{ .cut = true });
                const m = try self.window(d, try name.of("body.{d}.resnets.{d}.block2", .{ part, i }), c, c, 1);
                try d.multiply(.{ .rows = n, .inner = c, .columns = c, .x = found.at, .w = m.w, .out = y });
                if (i == 1) try finish(d, y, m.bias, x.at, out.sheets[place].?.at, n, c, .f32, strength);
                try finish(d, y, m.bias, x.at, two[1 - turn], n, c, d.operand, 1);
                x.at = two[1 - turn];
                turn = 1 - turn;
            }
            try d.breathe();
        }
        return out;
    }

    /// to = (from + bias + other) * by; `other` as the products read it.
    fn finish(d: *Device, from: u64, bias: u64, other: u64, to: u64, rows: u64, c: u64, kind: device.Type, by: f32) Error!void {
        try d.run(.finish, rows * c, .{ .p = .{ from, bias, other, to, 0, 0 }, .n = .{ @intCast(c), nn.number(d.operand), nn.number(kind), 0, 0, 0, 0, 0, 0, 0 }, .f = .{ by, 0 } });
    }
    fn nothing(d: *Device, to: u64, bytes: u64) Error!void {
        const zeros: [16 << 10]u8 = @splat(0);
        var at: u64 = 0;
        while (at < bytes) : (at += zeros.len) try d.put(to + at, zeros[0..@intCast(@min(zeros.len, bytes - at))]);
    }
    fn window(self: *const Adapter, d: *Device, name: []const u8, outputs: u64, inputs: u64, wide: u8) Error!unet.Window {
        var full: weights.Name = .{};
        const t = try self.file.tensor(try full.of("{s}.weight", .{name}), &.{ outputs, inputs, wide, wide });
        const m: nn.Matrix = .{ .from = t, .outputs = outputs, .inputs = t.values / outputs };
        const bias = try nn.vector(d, try self.file.tensor(try full.of("{s}.bias", .{name}), &.{outputs}));
        const to = try d.take(t.values * device.width(d.operand));
        try unet.Unet.layOut(d, &m, wide, to);
        return .{ .w = to, .bias = bias, .out = outputs };
    }
};

/// The pixels of a place side by side, all of a colour together, 0 to 1:
/// [high][wide][colour][16][16] on the device.
fn spread(d: *Device, pixels: []const f32, high: usize, wide: usize, to: u64) Error!void {
    const some = 16;
    var room: [some * seen]f32 = undefined;
    const line = wide * side * 3;
    var cell: usize = 0;
    while (cell < high * wide) : (cell += some) {
        const n: usize = @min(some, high * wide - cell);
        for (0..n) |k| {
            const top = (cell + k) / wide * side;
            const left = ((cell + k) % wide) * side;
            for (0..3) |colour| for (0..side) |v| for (0..side) |u| {
                room[((k * 3 + colour) * side + v) * side + u] = (pixels[(top + v) * line + (left + u) * 3 + colour] + 1) / 2;
            };
        }
        try d.put(to + cell * seen * 4, std.mem.sliceAsBytes(room[0 .. n * seen]));
    }
}

test "pixels of a place side by side" {
    var pool: @import("task_pool").Pool = .{};
    const S = struct {
        var memory: [8192]u8 align(4096) = undefined;
    };
    var d: Device = .onProcessor(&pool, &S.memory);
    // Two places beside each other; each pixel says where it is.
    var pixels: [side * 2 * side * 3]f32 = undefined;
    for (&pixels, 0..) |*x, i| x.* = @as(f32, @floatFromInt(i)) / 1024 - 1;
    const to = try d.take(2 * seen * 4);
    try spread(&d, &pixels, 1, 2, to);
    const got: [*]const f32 = @ptrFromInt(to);
    for ([_][4]usize{ .{ 0, 0, 0, 0 }, .{ 0, 2, 3, 5 }, .{ 1, 1, 15, 15 }, .{ 1, 0, 7, 0 } }) |p| {
        const from = (p[2] * 2 * side + p[0] * side + p[3]) * 3 + p[1];
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(from)) / 2048, got[p[0] * seen + (p[1] * side + p[2]) * side + p[3]], 1e-6);
    }
}
