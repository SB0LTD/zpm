//! Pictures drawn with the model as it is in the middle of its training: the
//! straight way from noise in even steps, as the image engine goes it with
//! the sampler euler. The same seed begins with the same noise there.
const std = @import("std");
const schedule = @import("image_gen").schedule;
const flow = @import("picture_flow.sig");
const Memory = @import("memory.sig").Memory;

pub const most_steps = schedule.max_steps;

pub const Way = struct {
    /// Pixels of the square's side.
    side: usize = 512,
    steps: usize = 8,
    shift: f64 = 3,
    /// How much farther than the prompt alone leads away from an empty one;
    /// 1: the empty one is not asked. A shortened model needs none.
    guidance: f64 = 1,
    seed: u64 = 0,

    pub fn tokens(w: *const Way) usize {
        return w.side * w.side / 256;
    }
};

pub const Sampler = struct {
    way: Way,
    x: []f32,
    led: []f32,

    pub fn init(memory: *Memory, way: Way) error{NotEnoughMemory}!Sampler {
        const n = way.tokens() * flow.patch;
        return .{ .way = way, .x = try memory.take(f32, n), .led = try memory.take(f32, if (way.guidance == 1) 0 else n) };
    }
    /// Picture `which` of a round, as tokens. `m` is a pointer to what has
    /// `see`; `empty`: the numbers of the empty prompt.
    pub fn draw(s: *Sampler, m: anytype, which: usize, words: []const f32, empty: []const f32) ![]const f32 {
        const w = &s.way;
        const side = w.side / 16;
        var room: [schedule.max_steps + 1]f32 = undefined;
        const levels = (schedule.Plan{ .steps = @intCast(w.steps), .shift = @floatCast(w.shift) }).levels(&room);
        schedule.noise(w.seed +% which, s.x);
        for (levels[0 .. levels.len - 1], levels[1..]) |level, next| {
            const time = 1 - @as(f64, level);
            var by: f64 = @as(f64, level) - next;
            if (w.guidance != 1) {
                @memcpy(s.led, try m.see(&.{ .high = side, .wide = side, .x = s.x, .words = empty, .time = time }, &.{}));
                for (s.led) |*v| v.* = @floatCast(v.* * by * (1 - w.guidance));
                by *= w.guidance;
            }
            const got = try m.see(&.{ .high = side, .wide = side, .x = s.x, .words = words, .time = time }, &.{});
            for (s.x, got) |*x, v| x.* += @floatCast(v * by);
            if (w.guidance != 1) for (s.x, s.led) |*x, v| {
                x.* += v;
            };
        }
        return s.x;
    }
};

test "samples: a model that knows the way arrives, with and without guidance" {
    const t = std.testing;
    const S = struct {
        var memory: Memory = .{};
    };
    defer S.memory.close();
    const picture_model = @import("picture_model.sig");
    const Item = picture_model.Model(f32).Item;
    const n = 16 * flow.patch;
    const Fake = struct {
        out: [n]f32 = undefined,
        asked: usize = 0,
        /// Straight to a picture made of the first word's number.
        fn see(f: *@This(), item: *const Item, _: *const picture_model.How) error{Stopped}![]const f32 {
            f.asked += 1;
            const level: f32 = @floatCast(1 - item.time);
            for (&f.out, item.x) |*o, x| o.* = (item.words[0] - x) / level;
            return &f.out;
        }
    };
    var fake: Fake = .{};
    var plain: Sampler = try .init(&S.memory, .{ .side = 64, .steps = 5 });
    for (try plain.draw(&fake, 0, &.{0.7}, &.{})) |x| try t.expectApproxEqAbs(0.7, x, 1e-5);
    try t.expectEqual(5, fake.asked);
    // The last step alone decides here: 3 times 0.7, away from 0.2 twice.
    var led: Sampler = try .init(&S.memory, .{ .side = 64, .steps = 5, .guidance = 3 });
    for (try led.draw(&fake, 0, &.{0.7}, &.{0.2})) |x| try t.expectApproxEqAbs(3 * 0.7 - 2 * 0.2, x, 1e-4);
    try t.expectEqual(15, fake.asked);
}
