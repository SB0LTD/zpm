//! The part of Qwen3.5 that sees, there and back: squares of 16 dots with
//! places of their own, blocks in which every square looks at all others, and
//! at the end four neighbours joined to one vector as wide as a word's. Only
//! adapters learn here; the blocks can have them, the last step cannot.
//!
//! After the published model (transformers, models/qwen3_5) and its config.
const std = @import("std");
const matrix = @import("matrix.sig");
const model = @import("model.sig");
const Memory = @import("memory.sig").Memory;

pub const Part = enum(u8) { qkv, proj, linear_fc1, linear_fc2 };
pub const part_count = std.enums.values(Part).len;
pub const most_width = 4096;

pub const Shape = struct {
    /// Dots along one side of a square.
    patch: usize = 16,
    width: usize,
    layers: usize,
    heads: usize,
    inner: usize,
    /// Learned places along one side.
    side: usize,
    /// The width of a word.
    out: usize,
    theta: f64 = 10000,

    pub fn dots(s: *const Shape) usize {
        return 3 * s.patch * s.patch;
    }
    pub fn head(s: *const Shape) usize {
        return s.width / s.heads;
    }
    /// Rows and columns.
    pub fn sizeOf(s: *const Shape, part: Part) [2]usize {
        return switch (part) {
            .qkv => .{ 3 * s.width, s.width },
            .proj => .{ s.width, s.width },
            .linear_fc1 => .{ s.inner, s.width },
            .linear_fc2 => .{ s.width, s.inner },
        };
    }
};
pub fn Centre(comptime F: type) type {
    return struct { gain: []const F = &.{}, bias: []const F = &.{} };
}
pub fn Block(comptime F: type) type {
    return struct {
        linear: [part_count]model.Linear(F) = @splat(.{}),
        first: Centre(F) = .{},
        second: Centre(F) = .{},
    };
}

/// Where a square stands: they come in fours, two by two, as they are joined.
pub fn spot(p: *const model.Picture, i: usize) [2]usize {
    const across = p.wide / 2;
    const four = i / 4;
    return .{ four / across * 2 + (i % 4) / 2, (four % across) * 2 + i % 2 };
}
/// The places of all tokens on the three axes. A picture stands at one time;
/// after it the count goes on from its longer side.
pub fn axes(segments: []const model.Segment, pictures: []const model.Picture, out: [][3]u32) void {
    var next: usize = 0;
    for (segments) |seg| {
        var place: u32 = 0;
        var t: usize = seg.start;
        while (t < seg.end) {
            if (next < pictures.len and pictures[next].at == t) {
                const p = &pictures[next];
                const across = p.wide / 2;
                for (out[t..][0..p.tokens()], 0..) |*o, i| {
                    const at: u32 = @intCast(i);
                    o.* = .{ place, place + at / across, place + at % across };
                }
                place += @max(p.high, p.wide) / 2;
                t += p.tokens();
                next += 1;
                continue;
            }
            out[t] = @splat(place);
            place += 1;
            t += 1;
        }
    }
}

pub fn Eyes(comptime F: type) type {
    const M = matrix.Matrix(F);
    return struct {
        const Self = @This();
        const Model = model.Model(F);
        const eps = 1e-6;

        shape: Shape,
        /// Squares of the largest picture.
        most: usize,
        patch: model.Linear(F) = .{},
        places: matrix.Rows(F) = undefined,
        blocks: []Block(F) = &.{},
        last: Centre(F) = .{},
        join: model.Linear(F) = .{},
        give: model.Linear(F) = .{},

        learns: bool = false,
        /// The picture of the line whose work is still there.
        held: usize = none,
        dots: []F = &.{},
        between: [][]F = &.{},
        h: []F = &.{},
        qkv: []F = &.{},
        heads: [3][]F = @splat(&.{}),
        seen: []F = &.{},
        mid: []F = &.{},
        h2: []F = &.{},
        g: []F = &.{},
        z: []F = &.{},
        ranks: [part_count][]F = @splat(&.{}),
        cos: []F = &.{},
        sin: []F = &.{},
        lined: []F = &.{},
        joined: []F = &.{},
        bent: []F = &.{},
        // For the way back.
        d_x: []F = &.{},
        d_y: []F = &.{},
        d_heads: [3][]F = @splat(&.{}),
        d_seen: []F = &.{},
        d_inner: []F = &.{},
        d_bent: []F = &.{},

        const none = std.math.maxInt(usize);

        pub fn prepare(e: *Self, m: *const Model, memory: *Memory, learns: bool) error{NotEnoughMemory}!void {
            const s = &e.shape;
            const n = e.most * s.width;
            const inner = e.most * s.inner;
            e.learns = false;
            for (e.blocks) |*b| for (&b.linear, 0..) |*x, k| {
                if (x.a == model.no_param) continue;
                e.learns = learns;
                if (e.ranks[k].len == 0) e.ranks[k] = try memory.take(F, e.most * m.rank);
            };
            e.held = none;
            e.dots = try memory.take(F, e.most * s.dots());
            e.between = try memory.take([]F, s.layers + 1);
            for (e.between, 0..) |*b, i| b.* = if (e.learns or i < 2) try memory.take(F, n) else e.between[i % 2];
            for ([_]*[]F{ &e.h, &e.heads[0], &e.heads[1], &e.heads[2], &e.seen, &e.mid, &e.h2, &e.lined, &e.joined, &e.bent }) |x| x.* = try memory.take(F, n);
            e.qkv = try memory.take(F, 3 * n);
            for ([_]*[]F{ &e.g, &e.z }) |x| x.* = try memory.take(F, inner);
            for ([_]*[]F{ &e.cos, &e.sin }) |x| x.* = try memory.take(F, e.most * s.head() / 2);
            if (!e.learns) return;
            for ([_]*[]F{ &e.d_x, &e.d_y, &e.d_heads[0], &e.d_heads[1], &e.d_heads[2], &e.d_seen, &e.d_bent }) |x| x.* = try memory.take(F, n);
            e.d_inner = try memory.take(F, inner);
        }

        // ── Parts ───────────────────────────────────────────────────────────

        /// (x - mean) / spread * gain + bias, or with dy its way back, added
        /// to `y`.
        const Centring = struct {
            at: *const Centre(F),
            x: []const F,
            y: []F,
            dy: ?[]const F = null,
            pub fn run(c: *const Centring, i: usize) void {
                const w = c.at.gain.len;
                const x = c.x[i * w ..][0..w];
                const y = c.y[i * w ..][0..w];
                const size: f64 = @floatFromInt(w);
                var sum: f64 = 0;
                for (x) |v| sum += v;
                const mean: F = @floatCast(sum / size);
                sum = 0;
                for (x) |v| sum += @as(f64, v - mean) * (v - mean);
                const by: F = @floatCast(1 / @sqrt(sum / size + eps));
                const dy = (c.dy orelse {
                    for (y, x, c.at.gain, c.at.bias) |*o, v, g, b| o.* = (v - mean) * by * g + b;
                    return;
                })[i * w ..][0..w];
                var all: f64 = 0;
                var along: f64 = 0;
                for (dy, x, c.at.gain) |d, v, g| {
                    all += @as(f64, d) * g;
                    along += @as(f64, d) * g * (v - mean);
                }
                const flat: F = @floatCast(all / size);
                const lean: F = @floatCast(along / size * by * by);
                for (y, dy, x, c.at.gain) |*o, d, v, g| o.* += by * (d * g - flat - (v - mean) * lean);
            }
        };
        const Bend = struct {
            exact: bool,
            wide: usize,
            x: []const F,
            y: []F,
            /// `y` holds the pull.
            back: bool = false,
            pub fn run(c: *const Bend, i: usize) void {
                for (c.x[i * c.wide ..][0..c.wide], c.y[i * c.wide ..][0..c.wide]) |v, *o| {
                    const both = if (c.exact) exactly(v) else roughly(v);
                    o.* = if (c.back) o.* * @as(F, @floatCast(both[1])) else @floatCast(both[0]);
                }
            }
        };
        const Dots = struct {
            e: *Self,
            p: *const model.Picture,
            pub fn run(c: *const Dots, i: usize) void {
                const side = c.e.shape.patch;
                const place = spot(c.p, i);
                const line = c.p.wide * side;
                const to = c.e.dots[i * c.e.shape.dots() ..];
                for (0..3) |colour| for (0..side) |row| for (0..side) |col| {
                    const at = (place[0] * side + row) * line + place[1] * side + col;
                    to[(colour * side + row) * side + col] = @as(F, @floatFromInt(c.p.dots[at * 3 + colour])) / 127.5 - 1;
                };
            }
        };
        /// Adds the learned places, drawn over the picture from corner to
        /// corner, and works out the turns.
        const Placing = struct {
            e: *Self,
            p: *const model.Picture,
            x: []F,
            pub fn run(c: *const Placing, i: usize) void {
                const s = &c.e.shape;
                const own = spot(c.p, i);
                var low: [2]usize = undefined;
                var past: [2]F = undefined;
                for (&low, &past, own, [_]usize{ c.p.high, c.p.wide }) |*l, *f, at, size| {
                    const y = if (size < 2) 0 else @as(f64, @floatFromInt(at * (s.side - 1))) / @as(f64, @floatFromInt(size - 1));
                    l.* = @intFromFloat(@floor(y));
                    f.* = @floatCast(y - @floor(y));
                }
                const to = c.x[i * s.width ..][0..s.width];
                for (0..4) |corner| {
                    const down = corner / 2;
                    const right = corner % 2;
                    const by = (if (down == 1) past[0] else 1 - past[0]) * (if (right == 1) past[1] else 1 - past[1]);
                    if (by == 0) continue;
                    var room: [most_width]F = undefined;
                    const row = @min(low[0] + down, s.side - 1) * s.side + @min(low[1] + right, s.side - 1);
                    for (to, c.e.places.part(row, 0, room[0..s.width])) |*o, v| o.* += v * by;
                }
                const pairs = s.head() / 2;
                const half = pairs / 2;
                for (0..pairs) |k| {
                    const turn = std.math.pow(f64, s.theta, -@as(f64, @floatFromInt(k % half)) / @as(f64, @floatFromInt(half)));
                    const angle = @as(f64, @floatFromInt(own[k / half])) * turn;
                    c.e.cos[i * pairs + k] = @floatCast(@cos(angle));
                    c.e.sin[i * pairs + k] = @floatCast(@sin(angle));
                }
            }
        };
        /// Queries, keys and values apart, the first two turned; or together
        /// again.
        const Split = struct {
            e: *Self,
            all: []F,
            to: *const [3][]F,
            back: bool = false,
            pub fn run(c: *const Split, t: usize) void {
                const s = &c.e.shape;
                const w = s.width;
                for (c.to, 0..) |x, k| {
                    const all = c.all[(3 * t + k) * w ..][0..w];
                    const one = x[t * w ..][0..w];
                    if (!c.back) @memcpy(one, all);
                    if (k < 2) for (0..s.heads) |head| c.turn(one[head * s.head() ..][0..s.head()], t);
                    if (c.back) @memcpy(all, one);
                }
            }
            fn turn(c: *const Split, x: []F, t: usize) void {
                const half = x.len / 2;
                for (x[0..half], x[half..], c.e.cos[t * half ..][0..half], c.e.sin[t * half ..][0..half]) |*a, *b, cv, sv| {
                    const n = if (c.back) -sv else sv;
                    const u = a.* * cv - b.* * n;
                    b.* = b.* * cv + a.* * n;
                    a.* = u;
                }
            }
        };
        /// A head: every square looks at all. With `back` from d_seen to
        /// d_heads.
        const Look = struct {
            e: *Self,
            m: *const Model,
            n: usize,
            back: bool = false,

            const room = (1 << 20) / @sizeOf(F);
            pub fn run(c: *const Look, head: usize) void {
                const e = c.e;
                const isa = c.m.isa;
                const h = e.shape.head();
                const line = e.shape.width;
                const n = c.n;
                const own = head * h;
                const root: F = @floatCast(1 / @sqrt(@as(f64, @floatFromInt(h))));
                const q = e.heads[0][own..].ptr;
                const k = e.heads[1][own..].ptr;
                const v = e.heads[2][own..].ptr;
                var scores: [room]F align(64) = undefined;
                const high = std.math.clamp(room / n, 1, 64);
                var first: usize = 0;
                while (first < n) : (first += high) {
                    const count: usize = @min(high, n - first);
                    @memset(scores[0 .. count * n], 0);
                    (M.Product{ .rows = count, .cols = n, .depth = h, .scale = root, .a = q + first * line, .a_stride = line, .b = .of(k, line), .b_turned = true, .c = &scores, .c_stride = n }).range(isa, 0, count, 0, n);
                    for (0..count) |i| _ = M.softmax(scores[i * n ..][0..n]);
                    if (!c.back) {
                        const y = e.seen[first * line + own ..].ptr;
                        for (0..count) |i| @memset((y + i * line)[0..h], 0);
                        (M.Product{ .rows = count, .cols = h, .depth = n, .a = &scores, .a_stride = n, .b = .of(v, line), .c = y, .c_stride = line }).range(isa, 0, count, 0, h);
                        continue;
                    }
                    const d = e.d_seen[first * line + own ..].ptr;
                    (M.Product{ .rows = n, .cols = h, .depth = count, .a = &scores, .a_stride = n, .a_turned = true, .b = .of(d, line), .c = e.d_heads[2][own..].ptr, .c_stride = line }).range(isa, 0, n, 0, h);
                    var pull: [room]F align(64) = undefined;
                    @memset(pull[0 .. count * n], 0);
                    (M.Product{ .rows = count, .cols = n, .depth = h, .a = d, .a_stride = line, .b = .of(v, line), .b_turned = true, .c = &pull, .c_stride = n }).range(isa, 0, count, 0, n);
                    for (0..count) |i| {
                        const p = scores[i * n ..][0..n];
                        const g = pull[i * n ..][0..n];
                        const mean: F = @floatCast(M.sumProduct(p, g));
                        for (g, p) |*o, x| o.* = (o.* - mean) * x;
                    }
                    (M.Product{ .rows = count, .cols = h, .depth = n, .scale = root, .a = &pull, .a_stride = n, .b = .of(k, line), .c = e.d_heads[0][first * line + own ..].ptr, .c_stride = line }).range(isa, 0, count, 0, h);
                    (M.Product{ .rows = n, .cols = h, .depth = count, .scale = root, .a = &pull, .a_stride = n, .a_turned = true, .b = .of(q + first * line, line), .c = e.d_heads[1][own..].ptr, .c_stride = line }).range(isa, 0, n, 0, h);
                }
            }
        };
        fn addUp(to: []F, a: []const F, b: []const F) void {
            for (to, a, b) |*o, x, y| o.* = x + y;
        }

        // ── A picture ───────────────────────────────────────────────────────

        fn placeOf(picture: usize, block: usize, part: Part) usize {
            return (1 << 24) + ((picture << 12) + block) * part_count + @backingInt(part);
        }
        /// What the words' model sees: `out` numbers for every four squares.
        fn forward(e: *Self, m: *Model, p: *const model.Picture, index: usize, out: []F, how: ?*const model.Learn) void {
            const s = &e.shape;
            const n = p.high * p.wide;
            const w = s.width;
            const plainly = m.plainly;
            m.plainly = true;
            defer m.plainly = plainly;
            m.each(n, &Dots{ .e = e, .p = p });
            m.passLinear(&e.patch, 0, e.dots, e.between[0], &.{}, n, null);
            m.each(n, &Placing{ .e = e, .p = p, .x = e.between[0] });
            for (e.blocks, 0..) |*b, l| {
                const x = e.between[l][0 .. n * w];
                const y = e.between[l + 1][0 .. n * w];
                const at = &b.linear;
                m.each(n, &Centring{ .at = &b.first, .x = x, .y = e.h });
                m.passLinear(&at[0], placeOf(index, l, .qkv), e.h, e.qkv, e.ranks[0], n, how);
                m.each(n, &Split{ .e = e, .all = e.qkv, .to = &e.heads });
                m.pool.each(s.heads, &Look{ .e = e, .m = m, .n = n });
                m.passLinear(&at[1], placeOf(index, l, .proj), e.seen, e.mid, e.ranks[1], n, how);
                addUp(e.mid[0 .. n * w], e.mid[0 .. n * w], x);
                m.each(n, &Centring{ .at = &b.second, .x = e.mid, .y = e.h2 });
                m.passLinear(&at[2], placeOf(index, l, .linear_fc1), e.h2, e.g, e.ranks[2], n, how);
                m.each(n, &Bend{ .exact = false, .wide = s.inner, .x = e.g, .y = e.z });
                m.passLinear(&at[3], placeOf(index, l, .linear_fc2), e.z, y, e.ranks[3], n, how);
                addUp(y, y, e.mid[0 .. n * w]);
            }
            m.each(n, &Centring{ .at = &e.last, .x = e.between[s.layers], .y = e.lined });
            m.passLinear(&e.join, 0, e.lined, e.joined, &.{}, n / 4, null);
            m.each(n / 4, &Bend{ .exact = true, .wide = 4 * w, .x = e.joined, .y = e.bent });
            m.passLinear(&e.give, 0, e.bent, out, &.{}, n / 4, null);
            e.held = index;
        }
        /// The gradients that come of `pull` on what `forward` gave. The work
        /// of the last block is still there, that of the others is done again.
        fn backward(e: *Self, m: *Model, p: *const model.Picture, index: usize, pull: []const F, how: *const model.Learn) void {
            const s = &e.shape;
            const n = p.high * p.wide;
            const w = s.width;
            const plainly = m.plainly;
            m.plainly = true;
            defer m.plainly = plainly;
            const size = n * w;
            @memset(e.d_bent[0..size], 0);
            m.pullLinear(&e.give, 0, e.bent, pull, e.d_bent, &.{}, n / 4, how);
            m.each(n / 4, &Bend{ .exact = true, .wide = 4 * w, .x = e.joined, .y = e.d_bent, .back = true });
            @memset(e.d_y[0..size], 0);
            m.pullLinear(&e.join, 0, e.lined, e.d_bent, e.d_y, &.{}, n / 4, how);
            @memset(e.d_x[0..size], 0);
            m.each(n, &Centring{ .at = &e.last, .x = e.between[s.layers], .y = e.d_x, .dy = e.d_y });
            var l = s.layers;
            while (l > 0) {
                l -= 1;
                const b = &e.blocks[l];
                const at = &b.linear;
                if (l + 1 < s.layers) e.again(m, index, l, n, how);
                @memset(e.d_inner[0 .. n * s.inner], 0);
                m.pullLinear(&at[3], placeOf(index, l, .linear_fc2), e.z, e.d_x, e.d_inner, e.ranks[3], n, how);
                m.each(n, &Bend{ .exact = false, .wide = s.inner, .x = e.g, .y = e.d_inner, .back = true });
                @memset(e.d_y[0..size], 0);
                m.pullLinear(&at[2], placeOf(index, l, .linear_fc1), e.h2, e.d_inner, e.d_y, e.ranks[2], n, how);
                m.each(n, &Centring{ .at = &b.second, .x = e.mid, .y = e.d_x, .dy = e.d_y });
                @memset(e.d_seen[0..size], 0);
                m.pullLinear(&at[1], placeOf(index, l, .proj), e.seen, e.d_x, e.d_seen, e.ranks[1], n, how);
                for (e.d_heads) |d| @memset(d[0..size], 0);
                m.pool.each(s.heads, &Look{ .e = e, .m = m, .n = n, .back = true });
                m.each(n, &Split{ .e = e, .all = e.qkv, .to = &e.d_heads, .back = true });
                @memset(e.d_y[0..size], 0);
                m.pullLinear(&at[0], placeOf(index, l, .qkv), e.h, e.qkv, e.d_y, e.ranks[0], n, how);
                m.each(n, &Centring{ .at = &b.first, .x = e.between[l], .y = e.d_x, .dy = e.d_y });
            }
            e.held = none;
        }
        /// The work of a block up to its last matrix.
        fn again(e: *Self, m: *Model, index: usize, l: usize, n: usize, how: *const model.Learn) void {
            const s = &e.shape;
            const b = &e.blocks[l];
            const at = &b.linear;
            const size = n * s.width;
            m.each(n, &Centring{ .at = &b.first, .x = e.between[l], .y = e.h });
            m.passLinear(&at[0], placeOf(index, l, .qkv), e.h, e.qkv, e.ranks[0], n, how);
            m.each(n, &Split{ .e = e, .all = e.qkv, .to = &e.heads });
            m.pool.each(s.heads, &Look{ .e = e, .m = m, .n = n });
            m.passLinear(&at[1], placeOf(index, l, .proj), e.seen, e.mid, e.ranks[1], n, how);
            addUp(e.mid[0..size], e.mid[0..size], e.between[l][0..size]);
            m.each(n, &Centring{ .at = &b.second, .x = e.mid, .y = e.h2 });
            m.passLinear(&at[2], placeOf(index, l, .linear_fc1), e.h2, e.g, e.ranks[2], n, how);
            m.each(n, &Bend{ .exact = false, .wide = s.inner, .x = e.g, .y = e.z });
            // For the adapter: what it makes of z.
            m.passLinear(&at[3], placeOf(index, l, .linear_fc2), e.z, e.d_y, e.ranks[3], n, how);
        }

        // ── A line ──────────────────────────────────────────────────────────

        /// Puts what is seen at the pictures' places in x.
        pub fn see(e: *Self, m: *Model, line: *const model.Line, x: []F, how: ?*const model.Learn) void {
            const w = e.shape.out;
            for (line.pictures, 0..) |*p, i| {
                const to = x[p.at * w ..][0 .. p.tokens() * w];
                if (p.vectors.len == to.len and !e.learns) {
                    for (to, p.vectors) |*o, v| o.* = v;
                } else e.forward(m, p, i, to, how);
            }
        }
        /// After the way back through the layers: `dx` is the pull on their
        /// input. No word is there to pull on, so it is taken out.
        pub fn back(e: *Self, m: *Model, line: *const model.Line, dx: []F, how: *const model.Learn) void {
            const w = e.shape.out;
            var i = line.pictures.len;
            while (i > 0) {
                i -= 1;
                const p = &line.pictures[i];
                const pull = dx[p.at * w ..][0 .. p.tokens() * w];
                if (e.learns) {
                    // What it gives is not needed again: any room will do.
                    if (e.held != i) e.forward(m, p, i, e.d_seen[0..pull.len], how);
                    e.backward(m, p, i, pull, how);
                }
                @memset(pull, 0);
            }
        }
        /// What the eyes make of one picture, without a line around it.
        pub fn look(e: *Self, m: *Model, p: *const model.Picture, out: []F) void {
            e.forward(m, p, 0, out, null);
            e.held = none;
        }
    };
}

/// Two bends and their slopes. x/2 (1 + tanh(sqrt(2/pi) (x + 0.044715 x^3))).
fn roughly(v: anytype) [2]f64 {
    const x: f64 = v;
    const c = 0.7978845608028654;
    const a = 0.044715;
    const t = std.math.tanh(c * (x + a * x * x * x));
    return .{ 0.5 * x * (1 + t), 0.5 * (1 + t) + 0.5 * x * (1 - t * t) * c * (1 + 3 * a * x * x) };
}
/// x times the chance that a normal number is below x.
fn exactly(v: anytype) [2]f64 {
    const x: f64 = v;
    const share = 0.5 * (1 + erf(x * std.math.sqrt1_2));
    return .{ x * share, share + x * @exp(-0.5 * x * x) * 0.3989422804014327 };
}
/// 2/sqrt(pi) exp(-x^2) times the sum of 2^n x^(2n+1) / (2n+1)!!, which has
/// only terms of one sign.
fn erf(x: f64) f64 {
    if (@abs(x) > 6) return if (x > 0) 1 else -1;
    var term = x;
    var total = x;
    var n: f64 = 1;
    while (@abs(term) > 1e-17 * @abs(total)) : (n += 1) {
        term *= 2 * x * x / (2 * n + 1);
        total += term;
    }
    return 1.1283791670955126 * @exp(-x * x) * total;
}

test "eyes: bends, spots and places" {
    const t = std.testing;
    try t.expectApproxEqAbs(0.8427007929497149, erf(1), 1e-15);
    try t.expectApproxEqAbs(-0.9953222650189527, erf(-2), 1e-15);
    try t.expectEqual(0, erf(0));
    for ([_]f64{ -2.5, -0.3, 0, 0.7, 4 }) |x| {
        const h = 1e-6;
        try t.expectApproxEqAbs((roughly(x + h)[0] - roughly(x - h)[0]) / (2 * h), roughly(x)[1], 1e-8);
        try t.expectApproxEqAbs((exactly(x + h)[0] - exactly(x - h)[0]) / (2 * h), exactly(x)[1], 1e-8);
    }
    const tests = @import("model_test.sig");
    const p = &tests.seen_line.pictures[0];
    try t.expectEqual([2]usize{ 1, 0 }, spot(p, 2));
    try t.expectEqual([2]usize{ 0, 3 }, spot(p, 5));
    try t.expectEqual([2]usize{ 2, 0 }, spot(p, 12));
    var out: [tests.tokens.len][3]u32 = undefined;
    axes(tests.seen_line.segments, tests.seen_line.pictures, &out);
    try t.expectEqualSlices([3]u32, tests.seen_line.axes, &out);
}
