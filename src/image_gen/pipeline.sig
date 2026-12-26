//! A picture from beginning to end: words, noise, steps, pixels. The caller
//! asks for each step, so that it can tell how far it is, show how the
//! picture comes along and stop.
const std = @import("std");
const device = @import("device.sig");
const nn = @import("nn.sig");
const text = @import("text_encoder.sig");
const transformer = @import("transformer.sig");
const vae = @import("vae.sig");
const schedule = @import("schedule.sig");
const Device = device.Device;
const Transformer = transformer.Transformer;
pub const Error = nn.Error;

/// Width and height are multiples of this: a token is 2 by 2 places.
pub const grid = 16;
pub const min_side = 256;
pub const max_side = 2048;
pub const max_pixels = 1536 * 1024;
pub const max_steps = 20;
pub const usual_steps = 8;
const max_places = max_pixels / (vae.factor * vae.factor);
const max_tokens = max_places / 4;
const max_all = max_tokens + 32 + text.max_tokens;
const deep = vae.channels;

const text_room = 320 << 20;
/// Beside the matrices: gains, small matrices, what lasts from step to step.
const small_room = 48 << 20;
/// Work for the largest picture without giving up matrices for a while.
const most_work = 2300 << 20;
/// Left to cuBLAS and to the desktop.
const spare = 300 << 20;

pub const Files = struct { text: []const u8, transformer: []const u8, vae: []const u8 };

pub const Wish = struct {
    wide: u32,
    high: u32,
    steps: u32 = usual_steps,
    seed: u64 = 0,
    /// The picture to start from, -1 to 1, [high][wide][3].
    source: ?[]const f32 = null,
    /// 1: nothing of the source is left. See `schedule.first`.
    strength: f32 = 1,
    /// Where it may change, [high][wide], 255 for yes. Needs a source.
    mask: ?[]const u8 = null,
    join: Join = .{},
};

/// How a change and the picture around it come to fit. Chosen by looking at
/// pictures of 512 and 1024 pixels.
pub const Join = struct {
    /// Noise before the first step: a little of the source shows through, so
    /// that what is laid out first already goes on across the mask's edge.
    first: f32 = 0.985,
    /// Levels above `till` are gone through this often.
    rounds: u32 = 2,
    till: f32 = 0.85,
    /// The soft edge: so many places around the mask change, too.
    soft: u32 = 4,
    /// Noise under which the outermost of them do; the inner ones earlier.
    low: f32 = 0.7,
    /// Over so many of them, from outside, the pixels go over to the source's.
    fade: u32 = 1,
};

pub fn sizeFits(wide: u32, high: u32) bool {
    return wide % grid == 0 and high % grid == 0 and wide >= min_side and high >= min_side and wide <= max_side and high <= max_side and @as(u64, wide) * high <= max_pixels;
}

pub const Pipeline = struct {
    d: Device = undefined,
    encoder: text.Encoder = .{},
    model: Transformer = .{},
    vae: vae.Vae = .{},

    // On the device.
    encoded: u64 = 0,
    words: u64 = 0,
    turned: u64 = 0,
    /// Where work starts.
    work: u64 = 0,

    ids: [text.max_tokens]u32 = undefined,
    id_count: usize = 0,
    shape: Transformer.Shape = .{ .high = 0, .wide = 0, .words = 0 },

    wish: Wish = .{ .wide = 0, .high = 0 },
    level_room: [schedule.max_steps + 1]f32 = undefined,
    levels: []const f32 = &.{},
    times: [max_steps + 2]Transformer.Time = undefined,
    time_levels: [max_steps + 2]f32 = @splat(-1),
    time_next: usize = 0,
    redraws: u32 = 0,
    /// [token][2][2][channel], as the transformer takes them.
    x: [max_places * deep]f32 = undefined,
    way: [max_places * deep]f32 = undefined,
    noise: [max_places * deep]f32 = undefined,
    source: [max_places * deep]f32 = undefined,
    /// Noise under which a place may change.
    free: [max_places]f32 = undefined,
    far: [max_pixels]u16 = undefined,
    plain: [max_places * deep]f32 = undefined,
    pixels: [max_pixels * 3]f32 = undefined,

    /// Card memory without which the smallest picture can not be made.
    pub fn leastBytes(self: *Pipeline) u64 {
        return self.model.matrixBytes() + small_room + (700 << 20) + spare;
    }

    /// Looks at the files and takes the card's memory; `load` does the rest.
    pub fn open(self: *Pipeline, files: Files, pool: anytype, card: ?*device.Card, memory: []align(4096) u8) Error!void {
        self.id_count = 0;
        self.time_levels = @splat(-1);
        self.time_next = 0;
        self.encoder = .{};
        self.model = .{};
        self.vae = .{};
        try self.model.open(files.transformer);
        try self.encoder.open(files.text);
        try self.vae.open(files.vae);
        if (card) |c| {
            const free = (try c.memory()).free;
            if (free < self.leastBytes()) return error.OutOfMemory;
            self.d = try .onCard(pool, c, @min(free - spare, self.model.matrixBytes() + small_room + most_work));
        } else self.d = .onProcessor(pool, memory);
        errdefer self.d.close();
        self.encoded = try self.d.take(text.max_tokens * text.width * 4);
        self.words = try self.d.take(text.max_tokens * transformer.width * 4);
        self.turned = try self.d.take(max_all * transformer.lanes / 2 * 8);
        try self.model.place(&self.d);
        self.work = self.d.used;
    }
    pub fn close(self: *Pipeline) void {
        self.d.close();
    }
    /// Another part of the matrices. False: all are there.
    pub fn load(self: *Pipeline) Error!bool {
        const more = try self.model.load(&self.d);
        if (more) try self.d.breathe();
        return more;
    }
    pub fn loaded(self: *const Pipeline) f32 {
        return self.model.part();
    }

    /// Makes room for `bytes` of work, if need be where matrices were.
    fn clear(self: *Pipeline, bytes: u64) Error!void {
        self.d.used = self.work;
        if (self.d.size - self.work >= bytes) return;
        if (self.d.card == null or bytes > self.d.size / 2) return error.OutOfMemory;
        self.d.used = std.mem.alignBackward(u64, self.d.size - bytes, 256);
        self.model.yield(&self.d, self.d.base + self.d.used);
    }
    fn back(self: *Pipeline) Error!void {
        self.d.used = self.work;
        while (try self.load()) {}
    }

    /// Reads the prompt. True: it was too long, its end was left out.
    pub fn read(self: *Pipeline, prompt: []const u8) (Error || error{ TooLong, NotText })!bool {
        const t = try self.encoder.tokens(prompt, &self.ids);
        self.id_count = 0;
        try self.clear(text_room);
        try self.encoder.run(&self.d, self.ids[0..t.count], self.encoded);
        try self.back();
        self.id_count = t.count;
        // The words' own layers know nothing of the picture.
        self.shape = .{ .high = 0, .wide = 0, .words = t.count };
        try Transformer.turnsTo(&self.d, self.shape, self.turned);
        try self.model.prompt(&self.d, self.encoded, self.shape, self.turned, self.words);
        self.d.used = self.work;
        return t.cut;
    }

    /// Starts a picture; `read` was called before. The wish's slices stay
    /// until the picture is finished.
    pub fn begin(self: *Pipeline, wish: Wish) Error!void {
        std.debug.assert(sizeFits(wish.wide, wish.high) and wish.steps >= 1 and wish.steps <= max_steps and self.id_count != 0);
        self.wish = wish;
        const high = wish.high / vae.factor;
        const wide = wish.wide / vae.factor;
        self.shape = .{ .high = high / 2, .wide = wide / 2, .words = self.id_count };
        self.d.used = self.work;
        if (self.d.size - self.work < Transformer.stepBytes(&self.d, self.shape)) return error.OutOfMemory;
        self.redraws = 0;
        if (wish.mask != null) {
            var room: [schedule.max_steps + 1]f32 = undefined;
            const once = schedule.from(wish.steps, @min(wish.join.first, schedule.first(wish.strength, @as(u64, wish.wide) * wish.high)), &room);
            var n: usize = 0;
            for (once) |level| for (0..if (level > wish.join.till) wish.join.rounds else 1) |_| {
                if (n == self.level_room.len - 1) break;
                self.level_room[n] = level;
                n += 1;
            };
            self.level_room[n - 1] = 0;
            self.levels = self.level_room[0..n];
        } else self.levels = if (wish.source == null) schedule.levels(wish.steps, 1, &self.level_room) else schedule.from(wish.steps, schedule.first(wish.strength, @as(u64, wish.wide) * wish.high), &self.level_room);
        const n = high * wide * deep;
        schedule.noise(wish.seed, self.noise[0..n]);
        if (wish.source) |pixels| {
            const room = vae.Vae.encodeBytes(&self.d, high, wide);
            try self.clear(room);
            try self.vae.encode(&self.d, pixels, high, wide, self.plain[0..n]);
            try self.back();
            toTokens(self.plain[0..n], self.source[0..n], high, wide);
        }
        if (wish.mask) |m| {
            // A place changes if any of its pixels may, and those around it
            // the later the farther they are.
            const far = self.far[0 .. high * wide];
            @memset(far, 60000);
            for (0..wish.high) |y| for (0..wish.wide) |x| {
                if (m[y * wish.wide + x] != 0) far[y / vae.factor * wide + x / vae.factor] = 0;
            };
            distances(far, wide);
            const soft: f32 = @floatFromInt(wish.join.soft);
            for (0..high) |y| for (0..wide) |x| {
                const d = @as(f32, @floatFromInt(far[y * wide + x])) / 3;
                self.free[(y / 2 * (wide / 2) + x / 2) * 4 + y % 2 * 2 + x % 2] = if (d == 0) 2 else if (d > soft) -1 else 1 - (1 - wish.join.low) * d / soft;
            };
        }
        const first = self.levels[0];
        for (self.x[0..n], self.noise[0..n], 0..) |*x, z, i| x.* = if (wish.source != null) first * z + (1 - first) * self.source[i] else z;
        try Transformer.turnsTo(&self.d, self.shape, self.turned);
    }

    pub fn steps(self: *const Pipeline) usize {
        return self.levels.len - 1;
    }

    pub fn step(self: *Pipeline, i: usize) Error!void {
        const n = self.shape.tokens() * transformer.patch;
        const level = self.levels[i];
        const time = for (&self.times, self.time_levels) |*t, l| {
            if (l == level) break t;
        } else blk: {
            const at = self.time_next;
            self.time_next = (at + 1) % self.times.len;
            try self.model.time(self.d.pool, 1 - @as(f64, level), &self.times[at]);
            self.time_levels[at] = level;
            break :blk &self.times[at];
        };
        self.d.used = self.work;
        try self.model.step(&self.d, self.x[0..n], self.shape, time, self.turned, self.words, self.way[0..n]);
        const next = self.levels[i + 1];
        if (self.wish.mask == null) {
            for (self.x[0..n], self.way[0..n]) |*x, w| x.* -= (next - level) * w;
            return;
        }
        // The same level again: the finished picture as the model sees it,
        // with the source where nothing changes, under other noise. So the
        // two sides come to know each other.
        const again = next == level;
        if (again) {
            self.redraws += 1;
            schedule.noise(self.wish.seed +% @as(u64, self.redraws) *% 0x9e3779b97f4a7c15, self.noise[0..n]);
        }
        for (self.x[0..n], self.way[0..n], 0..) |*x, w, k| {
            const kept = level > self.free[k / deep];
            const clean = if (kept) self.source[k] else x.* + level * w;
            const z = if (kept or again) self.noise[k] else x.* - (1 - level) * w;
            x.* = (1 - next) * clean + next * z;
        }
    }

    /// The finished picture, RGBA.
    pub fn finish(self: *Pipeline, out: []u8) Error!void {
        const high = self.shape.high * 2;
        const wide = self.shape.wide * 2;
        const n = high * wide * deep;
        toPlaces(self.x[0..n], self.plain[0..n], high, wide);
        const room = vae.Vae.decodeBytes(&self.d, high, wide);
        try self.clear(room);
        const count = @as(usize, self.wish.wide) * self.wish.high;
        try self.vae.decode(&self.d, self.plain[0..n], high, wide, self.pixels[0 .. count * 3]);
        try self.back();
        // Damaged numbers must not pass for a picture.
        for (self.pixels[0 .. count * 3]) |v| if (std.math.isNan(v)) return error.Card;
        if (self.wish.mask) |m| self.keep(m);
        for (0..count) |i| {
            for (0..3) |c| {
                const v = self.pixels[i * 3 + c];
                out[i * 4 + c] = @intFromFloat(@round((std.math.clamp(v, -1, 1) + 1) * 127.5));
            }
            out[i * 4 + 3] = 255;
        }
    }

    /// Outside the soft edge stand the source's own pixels.
    fn keep(self: *Pipeline, m: []const u8) void {
        const wide: usize = self.wish.wide;
        const count = wide * self.wish.high;
        const far = self.far[0..count];
        for (far, m[0..count]) |*f, x| f.* = if (x != 0) 0 else 60000;
        distances(far, wide);
        const join = self.wish.join;
        const reach: f32 = @floatFromInt(@max(1, join.soft * vae.factor));
        const fade: f32 = @floatFromInt(std.math.clamp(join.fade, 1, @max(1, join.soft)) * vae.factor);
        for (far, 0..) |f, i| {
            const from_mask = @as(f32, @floatFromInt(f)) / 3;
            const wide_part = smooth(from_mask / reach);
            const part = smooth((from_mask - reach) / fade + 1);
            for (self.pixels[i * 3 ..][0..3], self.wish.source.?[i * 3 ..][0..3]) |*p, s| {
                if (from_mask >= reach) {
                    p.* = s;
                    continue;
                }
                var v = std.math.clamp(p.*, -1, 1);
                // Small differences, as in a sky, go over slowly; large ones
                // are things, and a slow change would make them glassy.
                v += wide_part * std.math.clamp(s - v, -small, small);
                p.* = v + part * (s - v);
            }
        }
    }
    const small = 10.0 / 127.5;
    fn smooth(x: f32) f32 {
        const t = std.math.clamp(x, 0, 1);
        return t * t * (3 - 2 * t);
    }

    /// A guess at the finished picture after step `i`, one pixel for each
    /// place, RGBA. Costs no work of the card.
    pub fn glance(self: *Pipeline, i: usize, out: []u8) struct { wide: usize, high: usize } {
        const high = self.shape.high * 2;
        const wide = self.shape.wide * 2;
        const next = self.levels[i + 1];
        for (0..high) |y| for (0..wide) |x| {
            const at = (y / 2 * (wide / 2) + x / 2) * 4 + y % 2 * 2 + x % 2;
            const o = out[(y * wide + x) * 4 ..][0..4];
            o[3] = 255;
            for (o[0..3], 0..) |*p, c| {
                var v: f32 = look[deep][c];
                for (0..deep) |k| {
                    // Along the way to where no noise is left.
                    const clean = self.x[at * deep + k] + next * self.way[at * deep + k];
                    v += clean * look[k][c];
                }
                p.* = @intFromFloat(@round((std.math.clamp(v, -1, 1) + 1) * 127.5));
            }
        };
        return .{ .wide = wide, .high = high };
    }
};

/// Red, green and blue from a place's 16 numbers, and what is added:
/// a least-squares fit to pictures this engine decoded.
const look = @import("look.sig").table;

/// From each place to the nearest that is 0, in thirds of a place: steps to
/// the side count 3, across 4.
fn distances(far: []u16, wide: usize) void {
    const high = far.len / wide;
    for (0..high) |y| for (0..wide) |x| {
        const f = &far[y * wide + x];
        if (x != 0) f.* = @min(f.*, far[y * wide + x - 1] + 3);
        if (y == 0) continue;
        const above = far[(y - 1) * wide ..][0..wide];
        f.* = @min(f.*, above[x] + 3);
        if (x != 0) f.* = @min(f.*, above[x - 1] + 4);
        if (x + 1 != wide) f.* = @min(f.*, above[x + 1] + 4);
    };
    for (0..high) |v| for (0..wide) |u| {
        const y = high - 1 - v;
        const x = wide - 1 - u;
        const f = &far[y * wide + x];
        if (x + 1 != wide) f.* = @min(f.*, far[y * wide + x + 1] + 3);
        if (v == 0) continue;
        const under = far[(y + 1) * wide ..][0..wide];
        f.* = @min(f.*, under[x] + 3);
        if (x + 1 != wide) f.* = @min(f.*, under[x + 1] + 4);
        if (x != 0) f.* = @min(f.*, under[x - 1] + 4);
    };
}

fn toTokens(places: []const f32, out: []f32, high: usize, wide: usize) void {
    for (0..high) |y| for (0..wide) |x| {
        const at = (y / 2 * (wide / 2) + x / 2) * 4 + y % 2 * 2 + x % 2;
        out[at * deep ..][0..deep].* = places[(y * wide + x) * deep ..][0..deep].*;
    };
}
fn toPlaces(tokens: []const f32, out: []f32, high: usize, wide: usize) void {
    for (0..high) |y| for (0..wide) |x| {
        const at = (y / 2 * (wide / 2) + x / 2) * 4 + y % 2 * 2 + x % 2;
        out[(y * wide + x) * deep ..][0..deep].* = tokens[at * deep ..][0..deep].*;
    };
}

test "places and tokens" {
    var a: [4 * 6 * deep]f32 = undefined;
    for (&a, 0..) |*x, i| x.* = @floatFromInt(i);
    var b: [a.len]f32 = undefined;
    var c: [a.len]f32 = undefined;
    toTokens(&a, &b, 4, 6);
    // Second token, its third place: line 1, column 2.
    try std.testing.expectEqual(a[(1 * 6 + 2) * deep], b[(1 * 4 + 2) * deep]);
    toPlaces(&b, &c, 4, 6);
    try std.testing.expectEqualSlices(f32, &a, &c);
}

test "sizes" {
    try std.testing.expect(sizeFits(1024, 1024) and sizeFits(2048, 768) and sizeFits(256, 256));
    try std.testing.expect(!sizeFits(1000, 1024) and !sizeFits(2048, 1024) and !sizeFits(240, 512) and !sizeFits(2064, 512));
}

test "how far it is to the mask" {
    var far: [7 * 9]u16 = @splat(60000);
    far[3 * 9 + 4] = 0;
    distances(&far, 9);
    for (0..7) |y| for (0..9) |x| {
        const down = if (y > 3) y - 3 else 3 - y;
        const side = if (x > 4) x - 4 else 4 - x;
        try std.testing.expectEqual(3 * @max(down, side) + @min(down, side), far[y * 9 + x]);
    };
}
