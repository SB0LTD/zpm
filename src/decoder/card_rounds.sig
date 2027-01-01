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
const most_spans = 2048;
/// Keys below which a query is not cut any further.
const least_span = 128;
/// Rows of answers in a pass.
const most_answer_rows = 256;
/// Blocks of a product for each processor of a card: some wait for memory
/// while others work.
const blocks_each = 6;
/// Bytes for what the spans of a product leave, and the fewest numbers of one.
const parts_room = 64 << 20;
/// It begins with the counters of `Whole` and `Even`, which find them all 0:
/// nothing else may write there.
const counters = 4 * more.most_places;
const least_part = 256;
/// Bytes for the rows of a product as `narrow` leaves them.
const packed_room = 40 << 20;

const four = @import("card_four.sig");
/// CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR and _MINOR
const attribute_generation = [2]c_int{ 75, 76 };
/// CU_DEVICE_ATTRIBUTE_MULTIPROCESSOR_COUNT
const attribute_processors = 16;

pub const Rounds = struct {
    module: ?*anyopaque = null,
    each: [std.enums.values(more.Kernel).len]?*anyopaque = undefined,
    team: [std.enums.values(more.Team).len]?*anyopaque = undefined,
    /// card_four.sig, on cards that can run it.
    fours: ?*anyopaque = null,
    four_team: [std.enums.values(four.Team).len]?*anyopaque = undefined,
    /// The likeliest words of each row, 1 / temperature of each, and what the
    /// spans of attention leave.
    few: u64 = 0,
    heat: u64 = 0,
    spans: u64 = 0,
    /// The rows of answers that follow each other in one conversation, as
    /// `watch` wants them, and how many such runs the pass has.
    runs: u64 = 0,
    run_count: u32 = 0,
    /// What the spans of products leave.
    parts: u64 = 0,
    /// Blocks of a product that keep the whole card busy.
    busy: usize = 0,
    /// Blocks for each processor, in twelfths: of `Even`, and of those with 4
    /// bits, for few rows and for many. Few only wait for the weights, and more
    /// spans are more to add up.
    even_share: usize = 6,
    four_share: [2]usize = .{ 6, 16 },

    ahead: Ahead = .{},
    /// What `look` left in spans for `gate` to put together.
    apart: struct { spans: u32 = 0, shared: u32 = 0, heads: u32 = 0 } = .{},

    /// Small kernels bring weights of the next product into the card's cache
    /// (see `foresight`): which these are, as they came the last time.
    const Ahead = struct {
        const most_groups = 512;
        const none = std.math.maxInt(u16);
        /// For each processor: what a small kernel takes no longer for, and a
        /// fraction of the cache.
        const for_each = 60 << 10;
        const Group = struct { next: u16 = none, at: [4]u64 = @splat(0), bytes: [4]u32 = @splat(0) };
        groups: [most_groups]Group = @splat(.{}),
        count: usize = 0,
        /// The product before, and how much of the next one was brought.
        last: usize = none,
        brought: u32 = 0,
        /// Bytes that one kernel brings, for so many rows at most.
        each: u32 = 0,
        rows: usize = 64,

        /// A product with these begins.
        fn went(f: *Ahead, jobs: []const Job) void {
            const now = for (f.groups[0..f.count], 0..) |*g, i| {
                if (g.at[0] == jobs[0].w) break i;
            } else f.add(jobs) orelse return;
            if (f.last != none) f.groups[f.last].next = @intCast(now);
            f.last = now;
            f.brought = 0;
        }
        fn add(f: *Ahead, jobs: []const Job) ?usize {
            if (f.count == most_groups) return null;
            const g = &f.groups[f.count];
            g.* = .{};
            for (jobs, 0..) |j, i| {
                g.at[i] = j.w;
                g.bytes[i] = @intCast(if (j.four) four.wovenBytes(j.in, j.out) else if (j.even) more.wovenBytes(j.in, j.out) else 0);
            }
            f.count += 1;
            return f.count - 1;
        }
        /// What a kernel for so many rows brings: begins and pieces.
        fn take(f: *Ahead, rows: usize, at: *[4]u64, pieces: *[4]u32, count: usize) void {
            at.* = @splat(0);
            pieces.* = @splat(0);
            if (f.each == 0 or rows > f.rows or f.last == none or f.groups[f.last].next == none) return;
            const g = &f.groups[f.groups[f.last].next];
            var skip = f.brought;
            var left = f.each;
            var n: usize = 0;
            for (g.at, g.bytes) |from, bytes| {
                const begin = @min(skip, bytes);
                skip -= begin;
                const some = @min(left, bytes - begin) / 256;
                if (some == 0) continue;
                at[n] = from + begin;
                pieces[n] = some;
                left -= some * 256;
                f.brought += some * 256;
                n += 1;
                if (n == count) break;
            }
        }
    };
    fn foresee(r: *Rounds, rows: usize, a: *Args) void {
        r.ahead.take(rows, a.p[5..9], a.n[8..12], 4);
    }

    pub const Sizes = struct { few: u64 = 0, heat: u64 = 0, spans: u64 = 0, runs: u64 = 0, parts: u64 = 0 };
    pub fn sizes(plan: decoder.Plan, lines: usize, last: bool) Sizes {
        if (!plan.serve) return .{};
        return .{ .few = if (last) lines * @sizeOf(Few) else 0, .heat = if (last) @sizeOf(decoder.Ask.Heat) * lines else 0, .spans = 4 * more.gaze_room * most_spans, .runs = 8 * lines, .parts = parts_room + packed_room };
    }
    pub fn open(r: *Rounds, c: *Card) card.Error!void {
        const d = &c.driver;
        var processors: c_int = 0;
        try c.check("cuDeviceGetAttribute", d.cuDeviceGetAttribute(&processors, attribute_processors, c.device));
        r.busy = blocks_each * @as(usize, @intCast(@max(processors, 1)));
        try c.check("cuModuleLoadDataEx", d.cuModuleLoadDataEx(&r.module, @embedFile("card_serve.ptx"), 0, &.{}, &.{}));
        inline for (comptime std.enums.values(more.Kernel), &r.each) |k, *to| try c.check("cuModuleGetFunction", d.cuModuleGetFunction(to, r.module, "decoder_" ++ @tagName(k)));
        inline for (comptime std.enums.values(more.Team), &r.team) |k, *to| try c.check("cuModuleGetFunction", d.cuModuleGetFunction(to, r.module, "decoder_" ++ @tagName(k)));
        r.ahead.each = Ahead.for_each * @as(u32, @intCast(@max(processors, 1)));
        var generation: [2]c_int = undefined;
        for (&generation, attribute_generation) |*to, which| try c.check("cuDeviceGetAttribute", d.cuDeviceGetAttribute(to, which, c.device));
        // (these instructions are of this generation alone)
        if (generation[0] != 12 or generation[1] != 0) return;
        try c.check("cuModuleLoadDataEx", d.cuModuleLoadDataEx(&r.fours, @embedFile("card_four.ptx"), 0, &.{}, &.{}));
        inline for (comptime std.enums.values(four.Team), &r.four_team) |k, *to| try c.check("cuModuleGetFunction", d.cuModuleGetFunction(to, r.fours, "decoder_" ++ @tagName(k)));
    }
    pub fn close(r: *Rounds, d: *const card.Driver) void {
        if (r.fours) |m| _ = d.cuModuleUnload(m);
        if (r.module) |m| _ = d.cuModuleUnload(m);
        r.* = .{};
    }
    pub fn on(r: *const Rounds) bool {
        return r.module != null;
    }
    fn start(r: *const Rounds, c: *Card, which: more.Team, a: Args) card.Error!void {
        const blocks, const crew = switch (which) {
            inline else => |w| .{ @field(more.teams, @tagName(w)).blocks(a), comptime more.crewOf(w) },
        };
        try c.start(@tagName(which), r.team[@backingInt(which)], blocks, crew, 0, a);
    }
    fn startFour(r: *const Rounds, c: *Card, which: four.Team, a: Args) card.Error!void {
        const blocks, const crew = switch (which) {
            inline else => |w| .{ @field(four.teams, @tagName(w)).blocks(a), comptime four.crewOf(w) },
        };
        try c.start(switch (which) {
            inline else => |w| "4 bits: " ++ @tagName(w),
        }, r.four_team[@backingInt(which)], blocks, crew, 0, a);
    }
    fn tileFor(size: usize, kind: kernels.Kind) more.Team {
        @setEvalBranchQuota(100_000);
        return switch (kind) {
            inline else => |x| switch (size) {
                inline 0...more.tiles.len - 1 => |i| @field(more.Team, std.fmt.comptimePrint("tile{d}_{s}", .{ more.tiles[i], @tagName(x) })),
                else => unreachable,
            },
        };
    }

    /// One of the matrices that the same rows are multiplied with.
    pub const Job = struct { w: u64, line: usize, in: usize, out: usize, bias: u64, to: u64, to_line: usize, even: bool = false, four: bool = false, scale: f32 = 1, halves: bool = false };
    /// The products of the `rows` rows at `x` (bf16, `x_line` numbers apart)
    /// with up to three matrices of one kind and inner size, in blocks that
    /// suit the number of rows.
    pub fn products(r: *Rounds, c: *Card, kind: kernels.Kind, x: u64, x_line: usize, rows: usize, jobs: []const Job) card.Error!void {
        r.ahead.went(jobs);
        const in = kernels.lineOf(jobs[0].in);
        // All of them are, or none.
        if (jobs[0].four) return r.fourProducts(c, x, x_line, rows, @intCast(in), jobs, r.leveled());
        if (jobs[0].even) return r.evenProducts(c, x, x_line, rows, @intCast(in), jobs, r.leveled());
        if (kind == .f16 or kind == .bf16 or r.parts == 0 or rows * in / 32 * 48 > packed_room) {
            for (jobs) |j| {
                var a: Args = .{};
                a.p[0..4].* = .{ j.w, x, j.bias, j.to };
                a.n[0..6].* = .{ @intCast(j.in), @intCast(j.out), @intCast(rows), @intCast(j.line), @intCast(x_line), @intCast(j.to_line) };
                try r.product(c, kind, a);
            }
            return;
        }
        const narrowed = r.parts + parts_room;
        const items = rows * in / 32;
        var n: Args = .{};
        n.p[0..2].* = .{ x, narrowed };
        n.n[0..2].* = .{ @intCast(in), @intCast(x_line) };
        try c.start("narrow", r.each[@backingInt(more.Kernel.narrow)], (items + kernels.block - 1) / kernels.block, kernels.block, items, n);
        var done: usize = 0;
        while (done < rows) {
            const left = rows - done;
            const now = if (left >= 64) left / 64 * 64 else left;
            const size = more.tileOf(@min(now, 64)).?;
            var a: Args = .{};
            a.p[0] = narrowed + done * in / 32 * 48;
            a.n[0..2].* = .{ @intCast(in), @intCast(now) };
            var places: usize = 0;
            for (jobs, 0..) |j, i| {
                a.p[1 + 3 * i ..][0..3].* = .{ j.w, j.bias, j.to + 4 * done * j.to_line };
                a.n[2 + i] = @intCast(j.out);
                a.n[5 + i] = @intCast(j.line);
                a.n[8 + i] = @intCast(j.to_line);
                places += (j.out + more.whole_columns - 1) / more.whole_columns * ((now + more.tiles[size] - 1) / more.tiles[size]);
            }
            const each = 4 * more.whole_columns * more.tiles[size];
            const cut = if (places > more.most_places) 1 else @max(1, @min((r.busy + places - 1) / places, (parts_room - counters) / (places * each), in / least_part));
            a.n[11] = @intCast(partOf(in, cut));
            a.f[1] = @bitCast(@as(u32, @intCast((a.p[0] - r.parts) / 256)));
            try r.start(c, switch (kind) {
                .f16, .bf16 => unreachable,
                inline else => |q| switch (size) {
                    inline 0...3 => |s| @field(more.Team, std.fmt.comptimePrint("whole{d}_{s}", .{ more.tiles[s], @tagName(q) })),
                    else => unreachable,
                },
            }, a);
            done += now;
        }
    }

    /// The kernel `turn` of card_kernels.sig, by eights when that can be;
    /// `items` are those of that.
    pub fn turn(r: *const Rounds, c: *Card, items: usize, a: Args) card.Error!void {
        if (!r.on() or a.n[0] % 8 != 0 or a.n[6] % 8 != 0 or a.n[2] % 8 != 0 or (a.n[7] != 0 and a.n[7] != a.n[0] / 2)) return c.each(.turn, items, a);
        try c.start("turn_eight", r.each[@backingInt(more.Kernel.turn_eight)], (items / 4 + kernels.block - 1) / kernels.block, kernels.block, items / 4, a);
    }
    /// Where rows lie as `level` leaves them.
    fn leveled(r: *const Rounds) u64 {
        return r.parts + parts_room;
    }
    /// Whether so many rows fit there at once.
    pub fn holds(in: usize, rows: usize) bool {
        return in % 256 == 0 and std.mem.alignForward(usize, rows, more.even_group) * more.evenLine(@intCast(in)) <= packed_room;
    }
    /// What a part of a layer gave (`given` or 0, by its norm `before` or 0) is
    /// added to the rows at `x`, and the norm of the sum is ready for
    /// `products`: these are then asked for x = 0.
    pub fn settle(r: *Rounds, c: *Card, x: u64, width: usize, rows: usize, norm: u64, eps: f32, given: u64, gain: f32, before: u64, before_eps: f32, four_bits: bool) card.Error!void {
        var a: Args = .{ .f = .{ eps, gain } };
        a.p[0..5].* = .{ x, norm, r.leveled(), given, before };
        a.n[0..3].* = .{ @intCast(width), @intCast(rows), @bitCast(before_eps) };
        r.foresee(rows, &a);
        try if (four_bits) r.startFour(c, .settle, a) else r.start(c, .settle, a);
    }
    pub const widest = more.teams.settle.widest;
    /// `norm` and `turn` of card_kernels.sig for questions and keys, in one
    /// kernel; see `readied` for `a`.
    pub fn readied(r: *const Rounds, c: *Card, a: Args) card.Error!void {
        try r.start(c, .readied, a);
    }
    /// bent(gate) * up of `rows` lines of `in` numbers is ready in the same way.
    pub fn gate(r: *Rounds, c: *Card, from: u64, up: u64, in: usize, rows: usize, how: u32, four_bits: bool, halves: bool) card.Error!void {
        std.debug.assert(four_bits or !halves);
        var a: Args = .{};
        a.p[0..3].* = .{ from, r.leveled(), up };
        a.n[0..5].* = .{ @intCast(in), @intCast(in), @intCast(rows), how, @intFromBool(halves) };
        if (r.apart.spans > 0) {
            std.debug.assert(!four_bits);
            a.p[3] = r.spans;
            a.n[4] = r.apart.spans;
            a.n[6..8].* = .{ r.apart.shared, r.apart.heads };
            r.apart = .{};
        }
        r.foresee(rows, &a);
        try if (four_bits) r.startFour(c, .gate, a) else r.start(c, .gate, a);
    }
    /// The same for up to four matrices that are all `even`. x = 0: the rows
    /// are at `level` already.
    fn evenProducts(r: *const Rounds, c: *Card, x: u64, x_line: usize, rows: usize, in: u32, jobs: []const Job, level: u64) card.Error!void {
        const fits = packed_room / (128 * more.evenLine(in)) * 128;
        if (rows > fits) {
            // (a drafter's first matrix has five times the numbers)
            var from: usize = 0;
            while (from < rows) : (from += fits) {
                std.debug.assert(x != 0);
                var part: [4]Job = undefined;
                for (jobs, part[0..jobs.len]) |j, *to| {
                    to.* = j;
                    to.to += 4 * from * j.to_line;
                }
                try r.evenProducts(c, x + 2 * from * x_line, x_line, @min(fits, rows - from), in, part[0..jobs.len], level);
            }
            return;
        }
        var n: Args = .{};
        n.p[0..2].* = .{ x, level };
        n.n[0..3].* = .{ in, @intCast(x_line), @intCast(rows) };
        if (x != 0) try r.start(c, .level, n);
        var done: usize = 0;
        while (done < rows) {
            const left = rows - done;
            const now = if (left >= 128) left / 128 * 128 else left;
            const side: usize = if (now > 64) 128 else if (now > 32) 64 else if (now > 16) 32 else 16;
            var a: Args = .{};
            a.p[0] = level + done * more.evenLine(in);
            a.n[0..2].* = .{ in, @intCast(now) };
            var places: usize = 0;
            for (jobs, 0..) |j, i| {
                std.debug.assert(j.bias == 0);
                a.p[1 + 2 * i ..][0..2].* = .{ j.w, j.to + 4 * done * j.to_line };
                a.n[2 + i] = @intCast(j.out);
                a.n[6 + i] = @intCast(j.to_line);
                places += (j.out + more.even_columns - 1) / more.even_columns * ((now + side - 1) / side);
            }
            const each = 4 * more.even_columns * side;
            // These read the weights as fast as they come: a block for
            // two processors is enough.
            const busy = r.busy / blocks_each * r.even_share / 12;
            const cut = if (places > more.most_places) 1 else @max(1, @min((busy + places - 1) / places, (parts_room - counters) / (places * each), in / least_part));
            a.n[11] = @intCast(partOf(in, cut));
            const below = a.p[0] - r.parts;
            // (lines are whole 16 bytes, and 128 of them went before)
            std.debug.assert(below % 256 == 0);
            a.f[1] = @bitCast(@as(u32, @intCast(below / 256)));
            try r.start(c, switch (side) {
                16 => .even16,
                32 => .even32,
                64 => .even64,
                else => .even128,
            }, a);
            done += now;
        }
    }

    /// Products with matrices of 4-bit floating point; see card_four.sig.
    fn fourProducts(r: *const Rounds, c: *Card, x: u64, x_line: usize, rows: usize, in: u32, jobs: []const Job, level: u64) card.Error!void {
        std.debug.assert(r.fours != null and std.mem.alignForward(usize, rows, four.group) * four.line(in) <= packed_room);
        if (x != 0) {
            var n: Args = .{};
            n.p[0..2].* = .{ x, level };
            n.n[0..3].* = .{ in, @intCast(x_line), @intCast(rows) };
            try r.startFour(c, .level, n);
        }
        var i: usize = 0;
        while (i < jobs.len) : (i += 2) try r.twoFours(c, rows, in, jobs[i..@min(i + 2, jobs.len)], level);
    }
    fn twoFours(r: *const Rounds, c: *Card, rows: usize, in: u32, jobs: []const Job, level: u64) card.Error!void {
        var done: usize = 0;
        while (done < rows) {
            const left = rows - done;
            // (one block of 256 is done before one of 128 and one for the rest)
            const now = if (left >= 256) left / 256 * 256 else left;
            const side: usize = if (now > 128) 256 else if (now > 64) 128 else if (now > 32) 64 else if (now > 16) 32 else 16;
            var a: Args = .{};
            a.p[0] = level;
            a.n[4] = @intCast(done);
            a.n[0..2].* = .{ in, @intCast(now) };
            var places: usize = 0;
            for (jobs, 0..) |j, i| {
                std.debug.assert(j.bias == 0 and j.four);
                const size: u64 = if (j.halves) 2 else 4;
                a.n[5] = @backingInt(@as(kernels.Store, if (j.halves) .bf16 else .f32));
                a.p[1 + 2 * i ..][0..2].* = .{ j.w, j.to + size * done * j.to_line };
                a.n[2 + i] = @intCast(j.out);
                a.n[6 + i] = @intCast(j.to_line);
                if (i == 0) a.n[10] = @bitCast(j.scale) else a.f[0] = j.scale;
                places += (j.out + four.columns - 1) / four.columns * ((now + side - 1) / side);
            }
            const each = 4 * four.columns * side;
            const busy = r.busy / blocks_each * r.four_share[@intFromBool(now >= 512)] / 12;
            const cut = if (places > more.most_places) 1 else @max(1, @min((busy + places - 1) / places, (parts_room - counters) / (places * each), in / least_part));
            a.n[11] = @intCast(partOf(in, cut));
            const below = a.p[0] - r.parts;
            std.debug.assert(below % 256 == 0);
            a.f[1] = @bitCast(@as(u32, @intCast(below / 256)));
            try r.startFour(c, switch (side) {
                16 => .four16,
                32 => .four32,
                64 => .four64,
                128 => .four128,
                else => .four256,
            }, a);
            done += now;
        }
    }

    /// A product as `Product` makes it (`a`: its p and n, without a list of
    /// lines), in blocks that suit the number of rows: whole ones of 128, and
    /// the smallest tile that holds the rest.
    pub fn product(r: *const Rounds, c: *Card, kind: kernels.Kind, a: Args) card.Error!void {
        @setEvalBranchQuota(100_000);
        var b = a;
        var left = a.n[2];
        while (left > 0) {
            const now = if (left >= 128) left / 128 * 128 else left;
            const size = more.tileOf(@min(now, 128)).?;
            b.n[2] = now;
            const in = kernels.lineOf(a.n[0]);
            const which = tileFor(size, kind);
            const columns: usize = more.tile_columns;
            const blocks = (a.n[1] + columns - 1) / columns * ((now + more.tiles[size] - 1) / more.tiles[size]);
            const cut = r.cutOf(in, blocks, 4 * @as(usize, a.n[1]) * now);
            b.n[7] = @intCast(cut);
            b.n[8] = @intCast(partOf(in, cut));
            b.p[5] = r.parts + counters;
            try r.start(c, which, b);
            if (cut > 1) {
                const items = @as(usize, a.n[1]) * now;
                try c.start("gather", r.each[@backingInt(more.Kernel.gather)], (items + kernels.block - 1) / kernels.block, kernels.block, items, b);
            }
            b.p[1] += 2 * @as(u64, now) * a.n[4];
            b.p[3] += 4 * @as(u64, now) * a.n[5];
            left -= now;
        }
    }
    /// Into how many spans lines of `in` numbers are cut, for a product of so
    /// many blocks whose results need `bytes`.
    fn cutOf(r: *const Rounds, in: usize, blocks: usize, bytes: usize) usize {
        if (r.parts == 0) return 1;
        const want = @min((r.busy + blocks - 1) / blocks, (parts_room - counters) / bytes, in / least_part);
        if (want < 2) return 1;
        const part = partOf(in, want);
        return (in + part - 1) / part;
    }
    fn partOf(in: usize, cut: usize) usize {
        return std.mem.alignForward(usize, (in + cut - 1) / cut, least_part);
    }

    /// The attention of a piece of a prompt (`a`: as for `Attend`), when it is
    /// one that `several` is made for; false: nothing was done.
    pub fn prompt(r: *const Rounds, c: *Card, a: Args) card.Error!bool {
        // With few rows a block has little to do for what it brings.
        if (a.n[0] < 16 or a.n[2] != 128 or a.n[6] != 128 or a.p[5] != 0) return false;
        // Few rows leave room for more heads.
        var heads: u32 = if (a.n[0] > 32) 2 else 4;
        while (a.n[4] % heads != 0) heads /= 2;
        var b = a;
        b.p[6] = heads;
        try r.start(c, .several, b);
        return true;
    }
    /// The rows of answers in the next pass, before its first kernel.
    pub fn lay(r: *Rounds, c: *Card, rows: []const decoder.Row) card.Error!void {
        var runs: [most_answer_rows][2]u32 = undefined;
        r.run_count = 0;
        if (rows.len > runs.len) return;
        var n: usize = 0;
        for (rows, 0..) |row, i| {
            if (i > 0 and runs[n - 1][1] < 8 and row.slot == rows[i - 1].slot and row.place == rows[i - 1].place + 1) {
                runs[n - 1][1] += 1;
                continue;
            }
            runs[n] = .{ @intCast(i), 1 };
            n += 1;
        }
        try c.put(r.runs, std.mem.sliceAsBytes(runs[0..n]));
        r.run_count = @intCast(n);
    }
    /// The attention of single queries (`a`: as for `Look`), when it is one
    /// that `Gaze` is made for; false: nothing was done. `longest`: the keys
    /// that the query with most of them sees. `gated`: these are all rows, and
    /// `gate` comes next, which puts the spans together itself.
    pub fn look(r: *Rounds, c: *Card, kind: kernels.Kept, a: Args, longest: usize, gated: bool) card.Error!bool {
        var b = a;
        b.p[3] = r.spans;
        const packs = if (a.n[4] < 4) 0 else a.n[3] / a.n[4] * ((a.n[4] + more.gaze_heads - 1) / more.gaze_heads);
        if (kind == .f16 and packs > 0 and r.run_count > 0 and a.n[2] == 128 and a.n[6] == 128 and a.p[5] == 0 and a.n[0] * packs <= most_spans) {
            // As many as keep the card busy, and none without keys.
            const want = (r.busy / 2 + r.run_count * packs - 1) / (r.run_count * packs);
            b.n[1] = @intCast(@max(1, @min(@min(want, (longest + 63) / 64), most_spans / (a.n[0] * packs))));
            b.p[6] = r.runs;
            b.n[11] = r.run_count;
            var at: [4]u64 = undefined;
            var pieces: [4]u32 = undefined;
            r.ahead.take(a.n[0], &at, &pieces, 1);
            b.p[7] = at[0];
            b.p[8] = pieces[0];
            try r.start(c, .watch, b);
        } else {
            b.n[1] = @intCast(spansOf(a, longest) orelse return false);
            try r.start(c, switch (kind) {
                inline else => |x| @field(more.Team, "gaze_" ++ @tagName(x)),
            }, b);
        }
        if (gated and a.n[6] == 128) {
            r.apart = .{ .spans = b.n[1], .shared = a.n[4], .heads = a.n[3] };
            return true;
        }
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
        // (nothing follows before the processor asks for it)
        if (c.times) |t| t.mark(c, @import("card_times.sig").Times.idle);
    }
};

test "attention of single tokens is cut to what there is room for" {
    var a: Args = .{};
    // Two groups of sixteen heads.
    a.n = .{ 1, 0, 128, 32, 16, 4096, 128, 131072, 0, 1 << 30, 4, 0 };
    try std.testing.expectEqual(1, Rounds.spansOf(a, 200).?);
    try std.testing.expectEqual(781, Rounds.spansOf(a, 100_000).?);
    a.n[0] = 64;
    try std.testing.expectEqual(16, Rounds.spansOf(a, 100_000).?);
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
    const bytes = 200 << 20;

    fn open(t: *Tried) !void {
        const driver = card.Driver.load() orelse return error.SkipZigTest;
        if (driver.devices() == 0) return error.SkipZigTest;
        t.card.open(driver, 0) catch |err| return if (err == error.TooOld) error.SkipZigTest else err;
        errdefer t.card.close();
        errdefer std.debug.print("{s}\n", .{t.card.trouble()});
        try t.card.prepare();
        try t.rounds.open(&t.card);
        try t.card.check("cuMemAlloc", driver.cuMemAlloc_v2(&t.card.memory, bytes));
        try t.card.check("cuMemsetD8", driver.cuMemsetD8_v2(t.card.memory, 0, bytes));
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
        var w: [300 * 1024]u16 = undefined;
        var x: [140 * 1024]u16 = undefined;
        var one: [140 * 320]f32 = undefined;
        var other: [140 * 320]f32 = undefined;
    };
    for ([_][]u16{ &S.w, &S.x }) |all| for (all) |*to| {
        to.* = @truncate(@as(u32, @bitCast(Tried.number())) >> 16);
    };
    const c = &tried.card;
    const x = c.memory + (1 << 20);
    const out = c.memory + (2 << 20);
    // The lines are cut into four, and their sums need little of the room.
    tried.rounds.parts = c.memory + (20 << 20);
    try c.put(c.memory, std.mem.sliceAsBytes(&S.w));
    try c.put(x, std.mem.sliceAsBytes(&S.x));
    for ([_]u32{ 1, 5, 8, 9, 16, 24, 32, 33, 64, 65, 128, 140 }) |rows| {
        var a: Args = .{};
        a.p[0..4].* = .{ c.memory, x, 0, out };
        a.n[0..6].* = .{ 1024, 300, rows, 2048, 1024, 320 };
        try c.team(.product_bf16, a);
        try c.get(std.mem.sliceAsBytes(&S.one), out);
        a.p[3] = out + (1 << 20);
        try tried.rounds.product(c, .bf16, a);
        try c.get(std.mem.sliceAsBytes(&S.other), a.p[3]);
        for (0..rows) |row| for (S.one[row * 320 ..][0..300], S.other[row * 320 ..][0..300]) |p, q| try std.testing.expectApproxEqAbs(p, q, 4e-3);
    }
}
test "products in whole numbers are close to those in bf16" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const in = 512;
    const out = 200;
    const S = struct {
        var w: [out * 2 * 1024]u8 align(4) = undefined;
        var x: [140 * in]u16 = undefined;
        var one: [140 * out]f32 = undefined;
        var other: [140 * out]f32 = undefined;
    };
    for (&S.x) |*to| to.* = @truncate(@as(u32, @bitCast(Tried.number() * Tried.number())) >> 16);
    const c = &tried.card;
    const x = c.memory + (1 << 20);
    const to = c.memory + (2 << 20);
    tried.rounds.parts = c.memory + (20 << 20);
    try c.put(x, std.mem.sliceAsBytes(&S.x));
    inline for (.{ .q4_0, .q8_0, .q4_k, .q5_k, .q6_k }) |kind| {
        const line = kernels.lineBytes(kind, in);
        for (S.w[0 .. out * line]) |*b| b.* = Tried.random.random().int(u8);
        // Scales that are numbers.
        const half: [2]u8 = @bitCast(@as(f16, 0.01));
        for (0..out) |i| for (0..in / 32) |p| {
            const l = S.w[i * line ..][0..line];
            switch (kind) {
                .q4_0 => l[in / 2 + p * 2 ..][0..2].* = half,
                .q8_0 => l[in + p * 2 ..][0..2].* = half,
                .q4_k => for (0..2) |h| {
                    l[p / 8 * 144 + h * 2 ..][0..2].* = half;
                },
                .q5_k => for (0..2) |h| {
                    l[p / 8 * 176 + h * 2 ..][0..2].* = half;
                },
                else => l[in / 4 * 3 + in / 16 + p / 8 * 2 ..][0..2].* = half,
            }
        };
        try c.put(c.memory, S.w[0 .. out * line]);
        for ([_]u32{ 1, 8, 13, 32, 50, 128, 140 }) |rows| {
            var a: Args = .{};
            a.p[0..4].* = .{ c.memory, x, 0, to };
            a.n[0..6].* = .{ in, out, rows, @intCast(line), in, out };
            try c.team(@field(kernels.Team, "product_" ++ @tagName(kind)), a);
            try c.get(std.mem.sliceAsBytes(&S.one), to);
            a.p[3] = to + (1 << 20);
            // The same twice, as two matrices.
            const job: Rounds.Job = .{ .w = a.p[0], .line = line, .in = in, .out = out, .bias = 0, .to = to + (1 << 20), .to_line = out };
            var second = job;
            second.to += 1 << 20;
            try tried.rounds.products(c, kind, x, in, rows, &.{ job, second });
            for (0..2) |_| try tried.rounds.products(c, kind, x, in, rows, &.{second});
            try c.get(std.mem.sliceAsBytes(&S.other), a.p[3]);
            var sum: f64 = 0;
            var apart: f64 = 0;
            for (S.one[0 .. rows * out], S.other[0 .. rows * out]) |p, q| {
                sum += p * p;
                apart += (p - q) * (p - q);
            }
            const share = @sqrt(apart / sum);
            if (!(share < 0.008)) {
                std.debug.print("{s}, {d} rows: {d:.4} apart\n", .{ @tagName(kind), rows, share });
                return error.TooFarApart;
            }
        }
    }
}
test "products in bf16 leave the counters of those in whole numbers alone" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const in = 1024;
    const out = 256;
    const S = struct {
        var w: [out * 2 * in]u8 align(4) = undefined;
        var x: [64 * in]u16 = undefined;
        var one: [64 * out]f32 = undefined;
        var other: [64 * out]f32 = undefined;
    };
    for (&S.x) |*to| to.* = @truncate(@as(u32, @bitCast(Tried.number())) >> 16);
    const line = kernels.lineBytes(.q8_0, in);
    const half: [2]u8 = @bitCast(@as(f16, 0.01));
    for (S.w[0 .. out * line]) |*b| b.* = Tried.random.random().int(u8);
    for (0..out) |i| for (0..in / 32) |p| {
        S.w[i * line + in + p * 2 ..][0..2].* = half;
    };
    const c = &tried.card;
    const x = c.memory + (1 << 20);
    const to = c.memory + (2 << 20);
    tried.rounds.parts = c.memory + (20 << 20);
    try c.put(c.memory, S.w[0 .. out * line]);
    try c.put(x, std.mem.sliceAsBytes(&S.x));
    const job: Rounds.Job = .{ .w = c.memory, .line = line, .in = in, .out = out, .bias = 0, .to = to, .to_line = out };
    try tried.rounds.products(c, .q8_0, x, in, 64, &.{job});
    try c.get(std.mem.sliceAsBytes(&S.one), to);
    // A drafter's products go this way. They are cut into spans, too.
    var a: Args = .{};
    a.p[0..4].* = .{ c.memory, x, 0, to + (1 << 20) };
    a.n[0..6].* = .{ in, out, 64, @intCast(line), in, out };
    try std.testing.expect(tried.rounds.cutOf(in, 2, 4 * out * 64) > 1);
    try tried.rounds.product(c, .q8_0, a);
    try c.check("cuMemsetD8", c.driver.cuMemsetD8_v2(to, 0, 4 * out * 64));
    try tried.rounds.products(c, .q8_0, x, in, 64, &.{job});
    try c.get(std.mem.sliceAsBytes(&S.other), to);
    try std.testing.expectEqualSlices(f32, &S.one, &S.other);
}
test "what lies between two products gives in one kernel what it gives in several" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const rows = 40;
    const width = 6656;
    const S = struct {
        var x: [rows * width]f32 = undefined;
        var given: [rows * width]f32 = undefined;
        var gains: [2][width]f32 = undefined;
        var sums: [2][rows * width]f32 = undefined;
        var bytes: [2][more.even_group * more.evenLine(width)]u8 align(4) = undefined;
    };
    for (&S.x, &S.given) |*a, *b| {
        a.* = Tried.number() * 3;
        b.* = Tried.number() * 0.2;
    }
    for (&S.gains) |*of| for (of) |*a| {
        a.* = 1 + 0.3 * Tried.number();
    };
    const c = &tried.card;
    const r = &tried.rounds;
    r.parts = c.memory + (44 << 20);
    const x = c.memory;
    const given = x + (8 << 20);
    const gain = given + (8 << 20);
    const before = gain + 4 * width;
    const normed = before + 4 * width;
    const S_bytes = r.leveled();
    try c.put(gain, std.mem.asBytes(&S.gains[0]));
    try c.put(before, std.mem.asBytes(&S.gains[1]));
    // With a norm of its own, without one, and with nothing given.
    for (0..3) |how| {
        for (0..2) |turn| {
            try c.put(x, std.mem.sliceAsBytes(&S.x));
            try c.put(given, std.mem.sliceAsBytes(&S.given));
            if (turn == 0) {
                if (how == 0) try c.team(.norm, card.argsOf(.{ given, before, given }, .{ width, rows, 1, width, width, 0 }, 1e-5));
                var a = card.argsOf(.{ x, gain, normed, if (how < 2) given else 0 }, .{ width, rows, 1, width, width, @backingInt(kernels.Store.bf16) }, 1e-6);
                a.f[1] = 0.7;
                try c.team(.norm, a);
                try r.start(c, .level, card.argsOf(.{ normed, S_bytes }, .{ width, width, rows }, 0));
            } else try r.settle(c, x, width, rows, gain, 1e-6, if (how < 2) given else 0, 0.7, if (how == 0) before else 0, 1e-5, false);
            try c.get(std.mem.sliceAsBytes(&S.sums[turn]), x);
            try c.get(&S.bytes[turn], S_bytes);
        }
        for (S.sums[0], S.sums[1]) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-5 * (1 + @abs(a)));
        try alike(&S.bytes[0], &S.bytes[1], width, rows);
    }
    for ([_]u32{ 0, 2 }) |how| {
        try c.put(x, std.mem.sliceAsBytes(&S.x));
        try c.put(given, std.mem.sliceAsBytes(&S.given));
        try c.each(.gated, rows * width, card.argsOf(.{ x, given, normed }, .{ @backingInt(kernels.Store.bf16), how }, 0));
        try r.start(c, .level, card.argsOf(.{ normed, S_bytes }, .{ width, width, rows }, 0));
        try c.get(&S.bytes[0], S_bytes);
        try r.gate(c, x, given, width, rows, how, false, false);
        try c.get(&S.bytes[1], S_bytes);
        try alike(&S.bytes[0], &S.bytes[1], width, rows);
    }
}
test "products in 4 bits" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const c = &tried.card;
    const r = &tried.rounds;
    if (r.fours == null) return error.SkipZigTest;
    const in = 6656;
    const out = 1024;
    const most = 256;
    const S = struct {
        var w: [out * (in / 256) * four.file_piece]u8 = undefined;
        var woven: [four.wovenBytes(in, out)]u8 align(4) = undefined;
        var x: [most * in]f32 = undefined;
        var halves: [most * in]u16 = undefined;
        var lines: [most * four.line(in)]u8 = undefined;
        var mine: [most * four.line(in)]u8 = undefined;
        var open: [in]f32 = undefined;
        var got: [most * out]f32 = undefined;
        var flat: [out][in]f32 = undefined;
        var rows: [most][in]f32 = undefined;
    };
    Tried.random.random().bytes(&S.w);
    const row_bytes = in / 256 * four.file_piece;
    // Scales from 1 to 32.
    for (0..out) |i| for (0..in / 256) |b| for (S.w[i * row_bytes + b * four.file_piece + 128 ..][0..16]) |*x| {
        x.* = 56 + x.* % 40;
    };
    for (0..out / four.columns) |g| {
        var some: [four.columns][]const u8 = undefined;
        for (&some, 0..) |*to, i| to.* = S.w[(g * four.columns + i) * row_bytes ..][0..row_bytes];
        const each = four.wovenBytes(in, four.columns);
        four.weave(&some, in, S.woven[g * each ..][0..each]);
    }
    for (0..out) |i| try quantize.decodeRow(.nvfp4, S.w[i * row_bytes ..][0..row_bytes], &S.flat[i]);
    for (&S.x, &S.halves) |*x, *h| {
        h.* = @truncate(@as(u32, @bitCast(Tried.number() * @exp(3 * Tried.number()))) >> 16);
        x.* = @bitCast(@as(u32, h.*) << 16);
    }
    const line = four.line(in);
    for (0..most) |i| {
        four.rowOf(S.x[i * in ..][0..in], S.mine[i * line ..][0..line]);
    }
    r.parts = c.memory + (90 << 20);
    const w = c.memory;
    const x = w + (8 << 20);
    const to = x + (8 << 20);
    try c.put(w, &S.woven);
    try c.put(x, std.mem.sliceAsBytes(&S.halves));
    try r.startFour(c, .level, card.argsOf(.{ x, r.leveled() }, .{ in, in, most }, 0));
    try c.get(&S.lines, r.leveled());
    var same: usize = 0;
    for (0..most) |i| for (0..in / 16) |b| {
        const from: u32 = @intCast(b * 16);
        const its = S.mine[i * line ..][0..line];
        same += @intFromBool(S.lines[@as(usize, @intCast(four.scalesAt(0, @intCast(i), in, from))) + b % 8] == its[in / 2 + b]);
        const at_numbers: usize = @intCast(four.numbersAt(0, @intCast(i), in, from));
        // (a half of 64 numbers is not apart)
        for (0..8) |n| same += @intFromBool(S.lines[at_numbers + (b % 8) * 8 + n] == its[b * 8 + n]);
    };
    // (a division on the card may end one place beside the processor's)
    try std.testing.expect(same * 1000 >= most * (in / 16) * 9 * 999);
    // What the card made of x, opened again in the order of the numbers: one
    // that lies between two numbers may have gone the other way there.
    for (0..most) |i| {
        const row: u32 = @intCast(i);
        const scale: f32 = @bitCast(S.lines[@intCast(four.scaleAt(0, row, in))..][0..4].*);
        for (&S.rows[i], 0..) |*o, n| {
            const from: u32 = @intCast(n / 16 * 16);
            const line_of_it: usize = @intCast(four.numbersAt(0, row, in, from));
            const byte = S.lines[line_of_it + (n % 128) / 64 * 32 + four.seat((n / 8) % 8) * 4 + (n % 8) / 2];
            const number = (byte >> @intCast((n % 2) * 4)) & 15;
            const its = S.lines[@as(usize, @intCast(four.scalesAt(0, row, in, from))) + (n / 16) % 8];
            const size = ([8]f32{ 0, 0.5, 1, 1.5, 2, 3, 4, 6 })[number & 7] * four.scaleOf(its);
            o.* = (if (number & 8 != 0) -size else size) * scale;
        }
    }
    for ([_]usize{ 1, 16, 17, 40, 64, 100, 128, 200, 256 }) |rows| {
        const job: Rounds.Job = .{ .w = w, .line = 0, .in = in, .out = out, .bias = 0, .to = to, .to_line = out, .four = true, .scale = 0.25 };
        var other = job;
        other.to = to + (4 << 20);
        other.scale = 0.5;
        try r.products(c, .q4_k, x, in, rows, &.{ job, other });
        for ([_]u64{ job.to, other.to }, [_]f32{ 0.25, 0.5 }) |from, scale| {
            try c.get(std.mem.sliceAsBytes(S.got[0 .. rows * out]), from);
            var far: f64 = 0;
            var all: f64 = 0;
            for ([_]usize{ 0, rows / 2, rows - 1 }) |i| for (0..out) |n| {
                var sum: f32 = 0;
                const V = @Vector(8, f32);
                var eight: V = @splat(0);
                for (0..in / 8) |p| eight += @as(V, S.rows[i][p * 8 ..][0..8].*) * @as(V, S.flat[n][p * 8 ..][0..8].*);
                sum = @reduce(.Add, eight) * scale;
                far += std.math.pow(f64, sum - S.got[i * out + n], 2);
                all += std.math.pow(f64, sum, 2);
            };
            try std.testing.expect(@sqrt(far / all) < 1e-4);
        }
    }
}
const quantize = @import("model_export").quantize;
test "the kernel that turns eight numbers gives what the one for two gives" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const rows = 21;
    const heads = 6;
    const S = struct {
        var x: [2 * rows * heads * 128]f32 = undefined;
        var table: [rows * 64][2]f32 = undefined;
        var got: [2][8 * 30 * heads * 128]u16 = undefined;
        var places: [rows][2]u32 = undefined;
    };
    for (&S.x) |*a| a.* = Tried.number() * 2;
    for (&S.table, 0..) |*t, i| t.* = .{ @cos(@as(f32, @floatFromInt(i))), @sin(@as(f32, @floatFromInt(i))) };
    for (&S.places, 0..) |*a, i| a.* = .{ @intCast(i % 2), @intCast(i) };
    const c = &tried.card;
    const r = &tried.rounds;
    const x = c.memory;
    const v = x + 4 * rows * heads * 128;
    const table = x + (1 << 20);
    const places = table + (1 << 20);
    const to = places + (1 << 20);
    try c.put(x, std.mem.sliceAsBytes(&S.x));
    try c.put(table, std.mem.sliceAsBytes(&S.table));
    try c.put(places, std.mem.sliceAsBytes(&S.places));
    const size = std.mem.sliceAsBytes(&S.got[0]).len;
    for ([_]usize{ 64, 0, 64 }, [_]u32{ 1, 1, 0 }) |pairs, beside| for ([_]bool{ false, true }) |kept| {
        for (0..2) |turn| {
            try c.check("cuMemsetD8", c.driver.cuMemsetD8_v2(to, 0, size));
            const a = card.argsOf(.{ x, to, table, if (kept) v else 0, to + size / 2, if (kept) places else 0 }, .{ 128, heads, heads * 128, beside, 30, @as(usize, if (kept) 2 * heads else 0), 128, pairs }, 0);
            if (turn == 0) try c.each(.turn, rows * heads * 64, a) else try r.turn(c, rows * heads * 64, a);
            try c.get(std.mem.sliceAsBytes(&S.got[turn]), to);
        }
        for (S.got[0], S.got[1]) |a, b| {
            const one: f32 = @as(f16, @bitCast(a));
            try std.testing.expectApproxEqAbs(one, @as(f32, @as(f16, @bitCast(b))), 2e-3 * (1 + @abs(one)));
        }
    };
}
test "questions and keys made ready at once are those of several kernels" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const most = 70;
    const heads = 12;
    const groups = 3;
    const ring = 1000;
    const S = struct {
        var x: [3][most * heads * 128]f32 = undefined;
        var gains: [2][128]f32 = undefined;
        var table: [most * 64][2]f32 = undefined;
        var got: [2][most * heads * 128 + 3 * 2 * groups * ring * 128]u16 = undefined;
    };
    for (&S.x) |*of| for (of) |*a| {
        a.* = Tried.number() * 2;
    };
    for (&S.gains) |*of| for (of) |*a| {
        a.* = 1 + 0.3 * Tried.number();
    };
    for (&S.table, 0..) |*t, i| t.* = .{ @cos(@as(f32, @floatFromInt(i))), @sin(@as(f32, @floatFromInt(i))) };
    const c = &tried.card;
    const r = &tried.rounds;
    var x: [3]u64 = undefined;
    for (&x, 0..) |*to, i| to.* = c.memory + i * (1 << 20);
    const gains = c.memory + (4 << 20);
    const table = gains + (1 << 20);
    const places = table + (1 << 20);
    const to = places + (1 << 20);
    const size = std.mem.sliceAsBytes(&S.got[0]).len;
    try c.put(gains, std.mem.sliceAsBytes(&S.gains));
    try c.put(table, std.mem.sliceAsBytes(&S.table));
    for ([_]usize{ 1, 9, most }, [_]usize{ 64, 0, 64 }, [_]u32{ 1, 1, 0 }) |rows, pairs, beside| {
        var where: [most]decoder.Row = undefined;
        for (where[0..rows], 0..) |*one, i| one.* = .{ .slot = @intCast(1 + i / 60), .place = @intCast(ring * 3 - 20 + i) };
        try c.put(places, std.mem.sliceAsBytes(where[0..rows]));
        const keys = to + 2 * most * heads * 128;
        const values = keys + 2 * groups * ring * 128;
        for (0..2) |turn| {
            for (x, &S.x) |at, *of| try c.put(at, std.mem.sliceAsBytes(of));
            try c.check("cuMemsetD8", c.driver.cuMemsetD8_v2(to, 0, size));
            if (turn == 0) {
                try c.team(.norm, card.argsOf(.{ x[0], gains, x[0] }, .{ 128, rows * heads, heads, heads * 128, heads * 128, 0 }, 1e-5));
                try c.team(.norm, card.argsOf(.{ x[1], gains + 512, x[1] }, .{ 128, rows * groups, groups, groups * 128, groups * 128, 0 }, 1e-5));
                try r.turn(c, rows * heads * 64, card.argsOf(.{ x[0], to, table }, .{ 128, heads, heads * 128, beside, rows, 0, 128, pairs }, 0));
                try r.turn(c, rows * groups * 64, card.argsOf(.{ x[1], keys, table, x[2], values, places }, .{ 128, groups, groups * 128, beside, ring, 2 * groups, 128, pairs }, 0));
            } else try r.readied(c, card.argsOf(.{ x[0], gains, to, x[1], gains + 512, keys, x[2], values, table, places }, .{ rows, heads, groups, heads * 128, groups * 128, beside, ring, 2 * groups, pairs }, 1e-5));
            try c.get(std.mem.sliceAsBytes(&S.got[turn]), to);
        }
        var some: usize = 0;
        for (S.got[0], S.got[1]) |a, b| {
            const one: f32 = @as(f16, @bitCast(a));
            some += @intFromBool(a != 0);
            if (beside == 1) try std.testing.expectEqual(a, b) else try std.testing.expectApproxEqAbs(one, @as(f32, @as(f16, @bitCast(b))), 2e-3 * (1 + @abs(one)));
        }
        try std.testing.expect(some > rows * (heads + 2 * groups) * 127);
    }
}
/// Lines of `level`: no number further apart than what bf16 cuts off.
fn alike(one: []align(4) const u8, other: []align(4) const u8, width: usize, rows: usize) !void {
    const wide: u32 = @intCast(width);
    for (0..rows) |y| for (0..width / 256) |x| {
        const row: u32 = @intCast(y);
        const i: u32 = @intCast(x * 256);
        const levels: usize = @intCast(more.levelsAt(0, row, wide, i));
        const a: [2]f32 = @bitCast(one[levels..][0..8].*);
        const b: [2]f32 = @bitCast(other[levels..][0..8].*);
        try std.testing.expectApproxEqRel(a[0], b[0], 0.005);
        try std.testing.expectApproxEqAbs(a[1], b[1], 256 * a[0]);
        for (0..2) |half| {
            const at: usize = @intCast(more.bytesAt(0, row, wide, i + @as(u32, @intCast(half)) * 128));
            for (one[at..][0..128], other[at..][0..128]) |p, q| {
                const far = @as(i32, @as(i8, @bitCast(p))) - @as(i8, @bitCast(q));
                try std.testing.expect(@abs(far) <= 1);
            }
        }
    };
}
test "products with one scale for 256 weights" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const in = 6656;
    const out = 4224;
    const line = in / 256 * 144;
    const most = 512;
    const S = struct {
        var w: [out * line]u8 align(4) = undefined;
        var woven: [more.wovenBytes(in, out - 60)]u8 align(4) = undefined;
        var x: [most * in]u16 = undefined;
        var one: [most * out]f32 = undefined;
        var other: [most * out]f32 = undefined;
    };
    Tried.random.random().bytes(&S.w);
    for (0..out * in / 256) |i| {
        const b = S.w[i * 144 ..][0..144];
        b[0..2].* = @bitCast(@as(f16, 0.001));
        b[2..4].* = @bitCast(@as(f16, 0.001));
        // The scales as Q4_K packs them: 6 bits each, all alike.
        const s: u8 = 20 + @as(u8, @intCast(i % 9));
        const o: u8 = s * 2 - @as(u8, @intCast(i % 5));
        @memset(b[4..8], s & 63);
        @memset(b[8..12], o & 63);
        @memset(b[12..16], (s & 15) | ((o & 15) << 4));
        for (b[4..8], b[8..12]) |*p, *q| {
            p.* |= (s >> 4) << 6;
            q.* |= (o >> 4) << 6;
        }
    }
    for (&S.x) |*to| to.* = @truncate(@as(u32, @bitCast(Tried.number())) >> 16);
    const c = &tried.card;
    const x = c.memory + (17 << 20);
    const to = c.memory + (25 << 20);
    tried.rounds.parts = c.memory + (44 << 20);
    try c.put(c.memory, &S.w);
    const woven = c.memory + (170 << 20);
    const group = more.even_columns;
    var rows_of: [out - 60][]const u8 = undefined;
    for (&rows_of, 0..) |*row, i| row.* = S.w[i * line ..][0..line];
    for (0..(out - 60 + group - 1) / group) |g| more.weave(rows_of[g * group .. @min((g + 1) * group, out - 60)], in, S.woven[g * (in / 256) * more.woven_piece ..][0 .. in / 256 * more.woven_piece]);
    try c.put(woven, &S.woven);
    try c.put(x, std.mem.sliceAsBytes(&S.x));
    for ([_]usize{ 1, 16, 17, 40, 64, 100, 128, 200, 512 }) |rows| {
        var a: Args = .{};
        a.p[0..4].* = .{ c.memory, x, 0, to };
        a.n[0..6].* = .{ in, out - 60, @intCast(rows), line, in, out };
        try c.team(.product_q4_k, a);
        try c.get(std.mem.sliceAsBytes(&S.one), to);
        const job: Rounds.Job = .{ .w = woven, .line = line, .in = in, .out = out - 60, .bias = 0, .to = to + (9 << 20), .to_line = out, .even = true };
        var plain = job;
        plain.even = false;
        plain.w = c.memory;
        var took: [2]u64 = undefined;
        for ([2]Rounds.Job{ plain, job }, &took) |j, *ns| {
            try tried.rounds.products(c, .q4_k, x, in, rows, &.{ j, j });
            try c.wait();
            const start = std.Io.Clock.awake.now(std.testing.io);
            for (0..10) |_| try tried.rounds.products(c, .q4_k, x, in, rows, &.{ j, j, j });
            try c.wait();
            ns.* = @intCast(@divFloor(start.untilNow(std.testing.io, .awake).nanoseconds, 30));
        }
        try c.get(std.mem.sliceAsBytes(&S.other), job.to);
        var sum: f64 = 0;
        var apart: f64 = 0;
        for (0..rows) |row| for (S.one[row * out ..][0 .. out - 60], S.other[row * out ..][0 .. out - 60]) |p, q| {
            sum += p * p;
            apart += (p - q) * (p - q);
        };
        const macs: f64 = @floatFromInt(rows * in * (out - 60));
        std.debug.print("{d} rows: {d:.4} apart, {d:.1} and now {d:.1} T/s\n", .{ rows, @sqrt(apart / sum), macs / @as(f64, @floatFromInt(took[0])) / 1e3, macs / @as(f64, @floatFromInt(took[1])) / 1e3 });
        try std.testing.expect(@sqrt(apart / sum) < 0.01);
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
        try std.testing.expect(try tried.rounds.look(c, .f16, a, @min(2000, sees), false));
        try c.get(std.mem.sliceAsBytes(&S.other), a.p[3]);
        for (S.one, S.other) |x, y| try std.testing.expectApproxEqAbs(x, y, 5e-3);
    }
}
test "attention of several heads gives what one at a time gives" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const places = 4096;
    const S = struct {
        // Two slots of two groups, keys and then values.
        var kept: [2 * 4 * places * 128]f16 = undefined;
        var q: [512 * 32 * 128]f16 = undefined;
        var one: [512 * 32 * 128]f32 = undefined;
        var other: [512 * 32 * 128]f32 = undefined;
    };
    for (&S.kept) |*to| to.* = @floatCast(Tried.number());
    for (&S.q) |*to| to.* = @floatCast(Tried.number());
    const c = &tried.card;
    const q = c.memory + (20 << 20);
    const out = c.memory + (30 << 20);
    try c.put(c.memory, std.mem.sliceAsBytes(&S.kept));
    try c.put(q, std.mem.sliceAsBytes(&S.q));
    const Try = struct { rows: u32, place: u32, sees: u32, shared: u32, cap: f32 = 0 };
    for ([_]Try{ .{ .rows = 512, .place = 3000, .sees = 1 << 30, .shared = 16 }, .{ .rows = 512, .place = 3584, .sees = 2048, .shared = 16 }, .{ .rows = 100, .place = 0, .sees = 1 << 30, .shared = 16 }, .{ .rows = 30, .place = 5000, .sees = 700, .shared = 16, .cap = 20 }, .{ .rows = 17, .place = 60, .sees = 9, .shared = 2 } }) |x| {
        var a: Args = .{ .f = .{ 0.7, x.cap } };
        a.p[0..4].* = .{ q, c.memory, c.memory + 2 * places * 128 * 2, out };
        a.n = .{ x.rows, x.place, 128, 32, x.shared, 32 * 128, 128, places, 0, x.sees, 4, 1 };
        var took: [2]f64 = undefined;
        for (0..2) |new| {
            a.p[3] = out + new * (12 << 20);
            const start = std.Io.Clock.awake.now(std.testing.io);
            for (0..20) |_| if (new == 0) try c.team(.attend_f16, a) else try std.testing.expect(try tried.rounds.prompt(c, a));
            try c.wait();
            took[new] = @as(f64, @floatFromInt(@as(i64, @intCast(start.untilNow(std.testing.io, .awake).nanoseconds)))) / 20;
        }
        const all = x.rows * 32 * 128;
        try c.get(std.mem.sliceAsBytes(S.one[0..all]), out);
        try c.get(std.mem.sliceAsBytes(S.other[0..all]), a.p[3]);
        const macs = @as(f64, @floatFromInt(all)) * 2 * @as(f64, @floatFromInt(@min(x.sees, x.place + x.rows)));
        std.debug.print("{d} rows from {d} on: {d:.1} and now {d:.1} T/s\n", .{ x.rows, x.place, macs / took[0] / 1e3, macs / took[1] / 1e3 });
        for (S.one[0..all], S.other[0..all]) |p, o| try std.testing.expectApproxEqAbs(p, o, 5e-3);
    }
}
test "attention of answers with guesses gives what one query at a time gives" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const places = 4096;
    const most = 90;
    const S = struct {
        var kept: [3 * 4 * places * 128]f16 = undefined;
        var q: [most * 32 * 128]f16 = undefined;
        var one: [most * 32 * 128]f32 = undefined;
        var other: [most * 32 * 128]f32 = undefined;
    };
    for (&S.kept) |*to| to.* = @floatCast(Tried.number());
    for (&S.q) |*to| to.* = @floatCast(Tried.number());
    const c = &tried.card;
    const q = c.memory + (20 << 20);
    const out = c.memory + (30 << 20);
    const table = c.memory + (60 << 20);
    tried.rounds.runs = table + 4096;
    tried.rounds.spans = c.memory + (64 << 20);
    try c.put(c.memory, std.mem.sliceAsBytes(&S.kept));
    try c.put(q, std.mem.sliceAsBytes(&S.q));
    // Runs of 1, 16, 7 and 2 rows, and then more like these.
    const starts = [_]struct { slot: u32, place: u32, count: usize }{ .{ .slot = 1, .place = 3000, .count = 1 }, .{ .slot = 0, .place = 4090, .count = 16 }, .{ .slot = 2, .place = 0, .count = 7 }, .{ .slot = 1, .place = 9000, .count = 2 }, .{ .slot = 2, .place = 2100, .count = 64 } };
    for ([_]struct { upto: usize, sees: u32, shared: u32, cap: f32 = 0 }{ .{ .upto = 1, .sees = 1 << 30, .shared = 16 }, .{ .upto = 2, .sees = 4096 - 64, .shared = 16 }, .{ .upto = 5, .sees = 2048, .shared = 16 }, .{ .upto = 4, .sees = 300, .shared = 8, .cap = 20 } }) |x| {
        var rows: [most]decoder.Row = undefined;
        var n: usize = 0;
        var longest: usize = 0;
        for (starts[0..x.upto]) |s| for (0..s.count) |i| {
            rows[n] = .{ .slot = @intCast(s.slot), .place = @intCast(s.place + i) };
            longest = @max(longest, @min(s.place + i + 1, x.sees));
            n += 1;
        };
        try c.put(table, std.mem.sliceAsBytes(rows[0..n]));
        try tried.rounds.lay(c, rows[0..n]);
        const groups = 32 / x.shared;
        var a: Args = .{ .f = .{ 0.7, x.cap } };
        a.p[0..5].* = .{ q, c.memory, c.memory + groups * places * 128 * 2, out, table };
        a.n = .{ @intCast(n), 0, 128, 32, x.shared, 32 * 128, 128, places, 0, x.sees, 2 * groups, 0 };
        // (more groups than the slots have room for reach into the next)
        if (x.shared < 16) for (rows[0..n]) |row| try std.testing.expect(row.slot < 3);
        try c.team(.look_f16, a);
        try c.get(std.mem.sliceAsBytes(S.one[0 .. n * 32 * 128]), out);
        a.p[3] = out + (12 << 20);
        try std.testing.expect(try tried.rounds.look(c, .f16, a, longest, false));
        try c.get(std.mem.sliceAsBytes(S.other[0 .. n * 32 * 128]), a.p[3]);
        for (S.one[0 .. n * 32 * 128], S.other[0 .. n * 32 * 128]) |p, o| try std.testing.expectApproxEqAbs(p, o, 5e-3);
        // Put together by the gate that comes next, or before it.
        const Lines = struct {
            var of: [2][more.even_group * more.evenLine(32 * 128)]u8 align(4) = undefined;
        };
        tried.rounds.parts = c.memory + (100 << 20);
        for (&Lines.of, 0..) |*to, turn| {
            if (turn == 1) try std.testing.expect(try tried.rounds.look(c, .f16, a, longest, true));
            try tried.rounds.gate(c, a.p[3] + (12 << 20), if (turn == 0) a.p[3] else 0, 32 * 128, n, 2, false, false);
            try c.get(to, tried.rounds.leveled());
        }
        // To the last bit: an answer must not depend on which of them it was.
        try std.testing.expectEqualSlices(u8, &Lines.of[0], &Lines.of[1]);
    }
}
test "the likeliest words are those of a plain search" {
    tried = .{};
    try tried.open();
    defer tried.close();
    const words = 5000;
    // (the second and the third begin between two fours)
    const line = 5101;
    const S = struct {
        var scores: [4 * line]f32 = undefined;
        var few: [4]Few = undefined;
    };
    for (&S.scores) |*to| to.* = 12 * Tried.number() * Tried.number();
    // More words that are alike than fit, and one that is no number.
    @memset(S.scores[line..][0..words], 1);
    S.scores[2 * line + 77] = std.math.nan(f32);
    const c = &tried.card;
    const heat = [_]decoder.Ask.Heat{ .{ .by = 1.25, .seed = 1 }, .{}, .{}, .{ .by = 1.25, .seed = 1 } };
    tried.rounds.heat = c.memory + (1 << 20);
    tried.rounds.few = c.memory + (2 << 20);
    try c.put(c.memory, std.mem.sliceAsBytes(&S.scores));
    try c.put(tried.rounds.heat, std.mem.sliceAsBytes(&heat));
    const ends = [_]u32{ 7, 4999 };
    S.scores[7] = 50;
    @memcpy(S.scores[3 * line ..], S.scores[0..line]);
    try c.put(c.memory, std.mem.sliceAsBytes(&S.scores));
    try tried.rounds.likeliest(c, c.memory, line, 4, &.{ .from = 0, .words = words, .ends = &ends, .heat = &heat }, 1, 0);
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
        mass += @exp((x - most) * heat[0].by);
    };
    try std.testing.expectEqual(most, few.most);
    try std.testing.expectEqual(left, few.left);
    try std.testing.expectApproxEqRel(mass, few.mass, 1e-3);
    // The same scores elsewhere give the same.
    const again = &S.few[3];
    try std.testing.expectEqual(few.count, again.count);
    for (again.ids[0..again.count]) |id| try std.testing.expect(here[id]);
    try std.testing.expect(again.most == few.most and again.left == few.left and again.drawn == few.drawn);
    try std.testing.expectEqualSlices(f32, few.ends[0..2], again.ends[0..2]);
    try std.testing.expectEqual(0, S.few[1].count);
    try std.testing.expectEqual(1, S.few[2].broken);
    // Words drawn from the others come as often as their shares say: of many
    // draws, by eighths of the sum of the shares.
    const draws = 400;
    var counts: [8]f64 = @splat(0);
    for (0..draws) |i| {
        try c.put(tried.rounds.heat, std.mem.asBytes(&decoder.Ask.Heat{ .by = 1.25, .seed = @intCast(i * 7919 + 1) }));
        try tried.rounds.likeliest(c, c.memory, line, 1, &.{ .from = 0, .words = words, .ends = &ends, .heat = &heat }, 1, 0);
        try c.get(std.mem.asBytes(few), tried.rounds.few);
        try std.testing.expect(!here[few.drawn] and few.drawn != 7 and few.drawn != 4999);
        var sum: f64 = 0;
        for (S.scores[0..few.drawn], here[0..few.drawn], 0..) |x, is, id| if (id != 7 and id != 4999 and !is) {
            sum += @exp((x - most) * heat[0].by);
        };
        counts[@min(7, @as(usize, @intFromFloat(sum / few.mass * 8)))] += 1;
    }
    var chi: f64 = 0;
    for (counts) |x| chi += (x - draws / 8) * (x - draws / 8) / (draws / 8);
    // 7 degrees of freedom: above 24 once in a thousand.
    try std.testing.expect(chi < 24);
}
