//! What a card has beside its layers when it serves many conversations at
//! once (`Plan.serve`): the kernels of card_serve.sig, their rooms, and the
//! choice among them.
const std = @import("std");
const card = @import("card.sig");
const kernels = @import("card_kernels.sig");
const more = @import("card_serve.sig");
const decoder = @import("decoder.sig");
const Card = card.Card;
const Args = kernels.Args;
pub const Few = more.Few;

/// Blocks of `Gaze` that have a room, for all queries of a pass.
const most_spans = 1024;
/// Keys below which a query is not cut any further.
const least_span = 1024;

pub const Rounds = struct {
    module: ?*anyopaque = null,
    each: [std.enums.values(more.Kernel).len]?*anyopaque = undefined,
    team: [std.enums.values(more.Team).len]?*anyopaque = undefined,
    /// The likeliest words of each row, 1 / temperature of each, and what the
    /// spans of attention leave.
    few: u64 = 0,
    heat: u64 = 0,
    spans: u64 = 0,

    pub const Sizes = struct { few: u64 = 0, heat: u64 = 0, spans: u64 = 0 };
    pub fn sizes(plan: decoder.Plan, lines: usize, last: bool) Sizes {
        if (!plan.serve) return .{};
        return .{ .few = if (last) lines * @sizeOf(Few) else 0, .heat = if (last) 4 * lines else 0, .spans = 4 * more.gaze_room * most_spans };
    }
    pub fn open(r: *Rounds, c: *Card) card.Error!void {
        const d = &c.driver;
        try c.check("cuModuleLoadDataEx", d.cuModuleLoadDataEx(&r.module, @embedFile("card_serve.ptx"), 0, &.{}, &.{}));
        inline for (comptime std.enums.values(more.Kernel), &r.each) |k, *to| try c.check("cuModuleGetFunction", d.cuModuleGetFunction(to, r.module, "decoder_" ++ @tagName(k)));
        inline for (comptime std.enums.values(more.Team), &r.team) |k, *to| try c.check("cuModuleGetFunction", d.cuModuleGetFunction(to, r.module, "decoder_" ++ @tagName(k)));
    }
    pub fn close(r: *Rounds, d: *const card.Driver) void {
        if (r.module) |m| _ = d.cuModuleUnload(m);
        r.* = .{};
    }
    pub fn on(r: *const Rounds) bool {
        return r.module != null;
    }
    fn start(r: *const Rounds, c: *Card, which: more.Team, a: Args) card.Error!void {
        const blocks = switch (which) {
            inline else => |w| @field(more.teams, @tagName(w)).blocks(a),
        };
        try c.start(@tagName(which), r.team[@backingInt(which)], blocks, kernels.threads, 0, a);
    }
    fn tileFor(size: usize, kind: kernels.Kind) more.Team {
        return switch (kind) {
            inline else => |x| switch (size) {
                0 => @field(more.Team, "tile8_" ++ @tagName(x)),
                1 => @field(more.Team, "tile16_" ++ @tagName(x)),
                2 => @field(more.Team, "tile32_" ++ @tagName(x)),
                3 => @field(more.Team, "tile64_" ++ @tagName(x)),
                else => unreachable,
            },
        };
    }

    /// A product as `Product` makes it (`a`: its p and n, without a list of
    /// lines), in blocks that suit the number of rows: whole ones of 128, and
    /// the smallest tile that holds the rest.
    pub fn product(r: *const Rounds, c: *Card, kind: kernels.Kind, a: Args) card.Error!void {
        var b = a;
        var left = a.n[2];
        while (left > 0) {
            const now = if (left >= 128) left / 128 * 128 else left;
            b.n[2] = now;
            if (more.tileOf(now)) |size| try r.start(c, tileFor(size, kind), b) else try c.team(switch (kind) {
                inline else => |x| @field(kernels.Team, "product_" ++ @tagName(x)),
            }, b);
            b.p[1] += 2 * @as(u64, now) * a.n[4];
            b.p[3] += 4 * @as(u64, now) * a.n[5];
            left -= now;
        }
    }

    /// The attention of single queries (`a`: as for `Look`), when it is one
    /// that `Gaze` is made for; false: nothing was done. `longest`: the keys
    /// that the query with most of them sees.
    pub fn look(r: *const Rounds, c: *Card, kind: kernels.Kept, a: Args, longest: usize) card.Error!bool {
        const spans = spansOf(a, longest) orelse return false;
        var b = a;
        b.n[1] = @intCast(spans);
        b.p[3] = r.spans;
        try r.start(c, switch (kind) {
            inline else => |x| @field(more.Team, "gaze_" ++ @tagName(x)),
        }, b);
        b.p[0] = r.spans;
        b.p[3] = a.p[3];
        const items = @as(usize, a.n[0]) * a.n[3] * a.n[6];
        try c.start("unite", r.each[@backingInt(more.Kernel.unite)], (items + kernels.block - 1) / kernels.block, kernels.block, items, b);
        return true;
    }
    /// Into how many spans the keys of each query are cut; null: `Look` is to
    /// do it.
    pub fn spansOf(a: Args, longest: usize) ?usize {
        const shared = a.n[4];
        // A block for a head or two would leave the tensor cores empty.
        if (a.n[2] > 128 or a.n[6] % 4 != 0 or shared < 4 or a.p[5] != 0) return null;
        const packs = a.n[3] / shared * ((shared + more.gaze_heads - 1) / more.gaze_heads);
        const queries = @as(usize, a.n[0]) * packs;
        if (queries > most_spans) return null;
        return std.math.clamp(longest / least_span, 1, most_spans / queries);
    }

    /// The likeliest words of `rows` rows of scores, whose lines hold `line`
    /// words, go to `few`. `gain` and `cap`: what the model does to its scores.
    pub fn likeliest(r: *const Rounds, c: *Card, scores: u64, line: usize, rows: usize, ask: *const decoder.Ask.Few, gain: f32, cap: f32) card.Error!void {
        var a: Args = .{ .f = .{ gain, cap } };
        a.p[0..3].* = .{ scores, r.heat, r.few };
        a.n[0..3].* = .{ @intCast(@min(line, ask.words)), @intCast(line), @intCast(rows) };
        a.n[4..12].* = @splat(std.math.maxInt(u32));
        for (ask.ends, a.n[4..][0..ask.ends.len]) |id, *to| to.* = id;
        try r.start(c, .top, a);
    }
};

test "attention of single tokens is cut to what there is room for" {
    var a: Args = .{};
    // Two groups of sixteen heads.
    a.n = .{ 1, 0, 128, 32, 16, 4096, 128, 131072, 0, 1 << 30, 4, 0 };
    try std.testing.expectEqual(1, Rounds.spansOf(a, 200).?);
    try std.testing.expectEqual(97, Rounds.spansOf(a, 100_000).?);
    a.n[0] = 64;
    try std.testing.expectEqual(8, Rounds.spansOf(a, 100_000).?);
    // Heads that share nothing, and blocks of a diffusion model.
    a.n[4] = 1;
    try std.testing.expect(Rounds.spansOf(a, 100_000) == null);
    a.n[4] = 16;
    a.p[5] = 7;
    try std.testing.expect(Rounds.spansOf(a, 100_000) == null);
}

/// A card with these kernels and some memory, for the tests below.
const Tried = struct {
    card: Card = .{},
    rounds: Rounds = .{},
    const bytes = 32 << 20;

    fn open(t: *Tried) !void {
        const driver = card.Driver.load() orelse return error.SkipZigTest;
        if (driver.devices() == 0) return error.SkipZigTest;
        t.card.open(driver, 0) catch |err| return if (err == error.TooOld) error.SkipZigTest else err;
        errdefer t.card.close();
        try t.card.prepare();
        try t.rounds.open(&t.card);
        try t.card.check("cuMemAlloc", driver.cuMemAlloc_v2(&t.card.memory, bytes));
    }
    fn close(t: *Tried) void {
        t.rounds.close(&t.card.driver);
        t.card.close();
    }
    var random: std.Random.DefaultPrng = .init(7);
    fn number() f32 {
        return random.random().float(f32) * 2 - 1;
    }
};
var tried: Tried = undefined;

test "the tiles give what whole blocks give" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const S = struct {
        var w: [300 * 256]u16 = undefined;
        var x: [140 * 256]u16 = undefined;
        var one: [140 * 320]f32 = undefined;
        var other: [140 * 320]f32 = undefined;
    };
    for ([_][]u16{ &S.w, &S.x }) |all| for (all) |*to| {
        to.* = @truncate(@as(u32, @bitCast(Tried.number())) >> 16);
    };
    const c = &tried.card;
    const x = c.memory + (1 << 20);
    const out = c.memory + (2 << 20);
    try c.put(c.memory, std.mem.sliceAsBytes(&S.w));
    try c.put(x, std.mem.sliceAsBytes(&S.x));
    for ([_]u32{ 1, 5, 8, 9, 16, 24, 32, 33, 64, 65, 128, 140 }) |rows| {
        var a: Args = .{};
        a.p[0..4].* = .{ c.memory, x, 0, out };
        a.n[0..6].* = .{ 256, 300, rows, 512, 256, 320 };
        try c.team(.product_bf16, a);
        try c.get(std.mem.sliceAsBytes(&S.one), out);
        a.p[3] = out + (1 << 20);
        try tried.rounds.product(c, .bf16, a);
        try c.get(std.mem.sliceAsBytes(&S.other), a.p[3]);
        for (0..rows) |row| for (S.one[row * 320 ..][0..300], S.other[row * 320 ..][0..300]) |p, q| try std.testing.expectApproxEqAbs(p, q, 1e-3);
    }
}
test "attention in spans gives what one query and head at a time give" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const places = 2048;
    const S = struct {
        // Two slots of two groups, keys and then values.
        var kept: [2 * 4 * places * 128]f16 = undefined;
        var q: [3 * 32 * 128]f16 = undefined;
        var one: [3 * 32 * 128]f32 = undefined;
        var other: [3 * 32 * 128]f32 = undefined;
    };
    for (&S.kept) |*to| to.* = @floatCast(Tried.number());
    for (&S.q) |*to| to.* = @floatCast(Tried.number());
    const c = &tried.card;
    const q = c.memory + (16 << 20);
    const rows = c.memory + (17 << 20);
    const out = c.memory + (18 << 20);
    tried.rounds.spans = c.memory + (20 << 20);
    try c.put(c.memory, std.mem.sliceAsBytes(&S.kept));
    try c.put(q, std.mem.sliceAsBytes(&S.q));
    const where = [_]decoder.Row{ .{ .slot = 0, .place = 0 }, .{ .slot = 1, .place = 1999 }, .{ .slot = 0, .place = 700 } };
    try c.put(rows, std.mem.sliceAsBytes(&where));
    // All that was read, and a window.
    for ([_]u32{ 1 << 30, 300 }) |sees| {
        var a: Args = .{ .f = .{ 0.5, 0 } };
        a.p[0..5].* = .{ q, c.memory, c.memory + 2 * places * 128 * 2, out, rows };
        a.n = .{ 3, 0, 128, 32, 16, 32 * 128, 128, places, 0, sees, 4, 0 };
        try c.team(.look_f16, a);
        try c.get(std.mem.sliceAsBytes(&S.one), out);
        a.p[3] = out + (1 << 20);
        try std.testing.expect(try tried.rounds.look(c, .f16, a, @min(2000, sees)));
        try c.get(std.mem.sliceAsBytes(&S.other), a.p[3]);
        for (S.one, S.other) |x, y| try std.testing.expectApproxEqAbs(x, y, 5e-3);
    }
}
test "the likeliest words are those of a plain search" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const words = 5000;
    const line = 5120;
    const S = struct {
        var scores: [3 * line]f32 = undefined;
        var few: [3]Few = undefined;
    };
    for (&S.scores) |*to| to.* = 12 * Tried.number() * Tried.number();
    // More words that are alike than fit, and one that is no number.
    @memset(S.scores[line..][0..words], 1);
    S.scores[2 * line + 77] = std.math.nan(f32);
    const c = &tried.card;
    const heat = [_]f32{ 1.25, 1, 1 };
    tried.rounds.heat = c.memory + (1 << 20);
    tried.rounds.few = c.memory + (2 << 20);
    try c.put(c.memory, std.mem.sliceAsBytes(&S.scores));
    try c.put(tried.rounds.heat, std.mem.sliceAsBytes(&heat));
    const ends = [_]u32{ 7, 4999 };
    S.scores[7] = 50;
    try c.put(c.memory, std.mem.sliceAsBytes(&S.scores));
    try tried.rounds.likeliest(c, c.memory, line, 3, &.{ .from = 0, .words = words, .ends = &ends, .heat = &heat }, 1, 0);
    try c.get(std.mem.sliceAsBytes(&S.few), tried.rounds.few);
    const few = &S.few[0];
    try std.testing.expect(few.count > 0 and few.count <= more.tops and few.broken == 0);
    try std.testing.expectEqual(50, few.ends[0]);
    try std.testing.expectEqual(S.scores[4999], few.ends[1]);
    var here: [words]bool = @splat(false);
    for (few.ids[0..few.count], few.values[0..few.count]) |id, value| {
        try std.testing.expect(!here[id] and value == S.scores[id] and value > few.left);
        here[id] = true;
    }
    var most: f32 = -1e30;
    var left: f32 = -1e30;
    for (S.scores[0..words], here, 0..) |x, is, id| if (id != 7 and id != 4999) {
        most = @max(most, x);
        if (!is) left = @max(left, x);
    };
    var mass: f32 = 0;
    for (S.scores[0..words], here, 0..) |x, is, id| if (id != 7 and id != 4999 and !is) {
        mass += @exp((x - most) * heat[0]);
    };
    try std.testing.expectEqual(most, few.most);
    try std.testing.expectEqual(left, few.left);
    try std.testing.expectApproxEqRel(mass, few.mass, 1e-3);
    try std.testing.expectEqual(0, S.few[1].count);
    try std.testing.expectEqual(1, S.few[2].broken);
}
