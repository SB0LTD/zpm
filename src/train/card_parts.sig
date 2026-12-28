//! What the engines of a language model (card_model.sig) and of the picture
//! model (picture_card.sig) have in common on the card: what learns and its
//! optimizer, layers that wait in RAM, products and norms.
//!
//! `Parts(E)` are functions of an engine E, which has the fields that they
//! name: the device `d`, the host's model `m`, a `plan`, places on the card.
const std = @import("std");
const card = @import("card.sig");
const kernels = @import("card_kernels.sig");
const teams = @import("card_teams.sig");
const matrix = @import("matrix.sig");
const optimizer = @import("optimizer.sig");
const Memory = @import("memory.sig").Memory;
const lineOf = kernels.lineOf;
const args = kernels.args;
const lower = kernels.lower;
const upper = kernels.upper;
pub const Error = card.Error || error{ Stopped, NotEnoughMemory, NotANumber };

/// `w16`: an adapter's matrix as the products read it.
/// `start`: that, or a length, as it began.
/// `state`: the optimizer's memories; `away`: where they are in RAM instead.
///
/// Where a model is on several cards, this one may have nothing of a
/// parameter (`elsewhere`), not the optimizer's memories of it (`guest`), or
/// only `count` of its numbers from `from` on, a multiple of 256; then
/// `whole_pull` says that the gradient still has all of them.
pub const State = struct {
    w: u64 = 0,
    w16: u64 = 0,
    start: u64 = 0,
    g: u64 = 0,
    state: u64 = 0,
    away: usize = 0,
    from: usize = 0,
    count: usize = 0,
    elsewhere: bool = false,
    guest: bool = false,
    whole_pull: bool = false,

    /// Its memories are here.
    pub fn owned(o: *const State) bool {
        return !o.elsewhere and !o.guest;
    }
    /// How many numbers the gradient has.
    pub fn pulls(o: *const State, all: usize) usize {
        return if (o.whole_pull) all else o.count;
    }
    /// Where the gradient of its own numbers begins.
    pub fn own(o: *const State) u64 {
        return if (o.whole_pull) o.g + o.from * 4 else o.g;
    }
};
/// In a list of who has a slot.
pub const nobody = std.math.maxInt(usize);
const stage_bytes = 16 << 20;
const square_part = 4096;

pub fn Parts(comptime E: type) type {
    return struct {
        /// After `fill`, with `states_away`: the RAM of a parameter's memories.
        pub fn stateRoom(e: *const E, param: usize) []u8 {
            return e.ram[e.statesAt() + e.params[param].away ..][0..optimizer.places(kindOf(e, param), e.params[param].count).bytes];
        }
        pub fn kindOf(e: *const E, param: usize) optimizer.Kind {
            return e.plan.states.of(e.m.params[param].inner());
        }
        pub fn matrixBytes(rows: usize, cols: usize) usize {
            return rows * lineOf(cols) * 2;
        }
        pub const To = union(enum) { card: u64, ram: []u8 };
        pub fn store(e: *E, to: To, at: usize, bytes: []const u8) Error!void {
            switch (to) {
                .card => |start_at| try e.d.put(start_at + at, bytes),
                .ram => |room| @memcpy(room[at..][0..bytes.len], bytes),
            }
        }
        const Brain = struct {
            from: matrix.Rows(f32),
            first: usize,
            cols: usize,
            line: usize,
            to: [*]u16,
            pub fn run(b: *const Brain, i: usize) void {
                const out = b.to[i * b.line ..][0..b.line];
                var at: usize = 0;
                while (at < b.cols) : (at += 256) {
                    var x: [256]f32 = undefined;
                    const n: usize = @min(256, b.cols - at);
                    for (out[at..][0..n], b.from.part(b.first + i, at, x[0..n])) |*o, v| o.* = kernels.toBrain(v);
                }
                @memset(out[b.cols..], 0);
            }
        };
        /// A frozen matrix as the products read it, some rows at a time.
        pub fn sendPlain(e: *E, from: matrix.Rows(f32), to: To, rows: usize, cols: usize) Error!void {
            const line = lineOf(cols);
            const some = e.stage.len / (line * 2);
            const room: [*]u16 = @ptrCast(@alignCast(e.stage.ptr));
            var row: usize = 0;
            while (row < rows) : (row += some) {
                const now: usize = @min(some, rows - row);
                e.m.pool.each(now, &Brain{ .from = from, .first = row, .cols = cols, .line = line, .to = room });
                try store(e, to, row * line * 2, e.stage[0 .. now * line * 2]);
            }
        }

        // ── What learns ─────────────────────────────────────────────────────

        /// Room on the host for `placeLearning` and for what is sent, at least
        /// `numbers` numbers.
        /// `e.params` may be there already, and say what is on this card.
        pub fn initLearning(e: *E, memory: *Memory, numbers: usize) error{NotEnoughMemory}!void {
            if (e.params.len == 0) e.params = try memory.take(State, e.m.params.len);
            countPulls(e);
            e.numbers = try memory.take(u32, @max(e.gradient_bytes / 4 / square_part * 2 + 2 + 2 * e.params.len, numbers));
            e.stage = try memory.take(u8, stage_bytes);
        }
        pub fn countPulls(e: *E) void {
            e.gradient_bytes = 0;
            for (e.m.params, e.params) |*p, *o| {
                if (o.elsewhere) continue;
                if (o.count == 0) o.count = p.w.len;
                e.gradient_bytes += std.mem.alignForward(usize, o.pulls(p.w.len) * 4, 256);
            }
        }
        /// Places for what learns, the optimizer's memories and the gradients.
        pub fn placeLearning(e: *E) Error!void {
            const d = &e.d;
            e.state_bytes = 0;
            e.state_holds = @splat(nobody);
            var largest: usize = 0;
            var turned: usize = 0;
            var shorter: usize = 0;
            for (e.m.params, e.params, 0..) |*p, *o, i| {
                if (o.elsewhere) continue;
                o.w = try d.take(o.count * 4);
                if (o.guest) continue;
                const kind = kindOf(e, i);
                if (kind.turns()) {
                    turned = @max(turned, matrixBytes(p.rows, p.cols));
                    shorter = @max(shorter, @min(p.rows, p.cols));
                }
                const bytes = optimizer.places(kind, o.count).bytes;
                if (e.plan.states_away) {
                    o.away = e.state_bytes;
                    e.state_bytes += bytes;
                    largest = @max(largest, bytes);
                } else o.state = try d.take(bytes);
            }
            if (e.plan.states_away) for (&e.state_slots) |*x| {
                x.* = try d.take(largest);
            };
            if (turned > 0) {
                for (&e.turning) |*x| x.* = try d.take(turned);
                for (&e.small) |*x| x.* = try d.take(shorter * lineOf(shorter) * 4);
                e.length_at = try d.take(4);
            }
            e.sums = try d.take(e.numbers.len * 4);
            e.gradients = d.base + d.used;
            // Those that every copy of the model has alike come first.
            for ([_]bool{ false, true }) |cut| {
                for (e.m.params, e.params) |*p, *o| {
                    const all = o.pulls(p.w.len);
                    if (!o.elsewhere and cut == (all < p.w.len)) o.g = try d.take(all * 4);
                }
                if (!cut) e.alike_bytes = d.base + d.used - e.gradients;
            }
        }

        /// What learns: the weights and the optimizer's memories, to the card.
        /// Memories that wait in RAM may be there already.
        pub fn push(e: *E, states: []const optimizer.State) Error!void {
            if (e.plan.states_away) try e.d.wait();
            for (e.params, states, 0..) |*o, *s, i| {
                if (o.elsewhere) continue;
                try pushWeight(e, i);
                if (o.guest) continue;
                for (piecesOf(e, i, s)) |x| if (x.bytes.len > 0) {
                    if (!e.plan.states_away) {
                        try e.d.put(o.state + x.at, x.bytes);
                        continue;
                    }
                    const to = stateRoom(e, i)[x.at..][0..x.bytes.len];
                    if (to.ptr != x.bytes.ptr) @memcpy(to, x.bytes);
                };
            }
        }
        /// The memories of a parameter that this card has: the bytes in
        /// `s`, which has all, and where they are in the card's own.
        fn piecesOf(e: *const E, param: usize, s: *const optimizer.State) [6]struct { at: usize = 0, bytes: []u8 = &.{} } {
            const o = &e.params[param];
            const kind = kindOf(e, param);
            // All in one piece.
            if (o.count == e.m.params[param].w.len) return .{ .{ .bytes = s.room }, .{}, .{}, .{}, .{}, .{} };
            const at = optimizer.places(kind, o.count);
            const first = o.from / optimizer.block;
            const blocks = (o.count + optimizer.block - 1) / optimizer.block;
            const some = struct {
                fn bytes(all: anytype, from: usize, n: usize) []u8 {
                    return if (all.len == 0) &.{} else std.mem.sliceAsBytes(all[from..][0..n]);
                }
            }.bytes;
            return .{
                .{ .at = at.m, .bytes = some(s.m, o.from, o.count) },
                .{ .at = at.v, .bytes = some(s.v, o.from, o.count) },
                .{ .at = at.m, .bytes = some(s.m8, o.from, o.count) },
                .{ .at = at.v, .bytes = some(s.v8, o.from, o.count) },
                .{ .at = at.m_scale, .bytes = some(s.m_scale, first, blocks) },
                .{ .at = at.v_scale, .bytes = some(s.v_scale, first, blocks) },
            };
        }
        pub fn pushWeight(e: *E, param: usize) Error!void {
            const o = &e.params[param];
            try e.d.put(o.w, std.mem.sliceAsBytes(e.m.params[param].w[o.from..][0..o.count]));
            try fresh(e, param);
        }
        pub fn pullWeight(e: *E, param: usize) Error!void {
            const o = &e.params[param];
            try e.d.get(std.mem.sliceAsBytes(e.m.params[param].w[o.from..][0..o.count]), o.w);
        }
        /// `states_away`: `e.d.wait` came before.
        pub fn pullState(e: *E, param: usize, s: *const optimizer.State) Error!void {
            for (piecesOf(e, param, s)) |x| if (x.bytes.len > 0) {
                if (!e.plan.states_away) {
                    try e.d.get(x.bytes, e.params[param].state + x.at);
                    continue;
                }
                const from = stateRoom(e, param)[x.at..][0..x.bytes.len];
                if (from.ptr != x.bytes.ptr) @memcpy(x.bytes, from);
            };
        }
        pub fn pullWeights(e: *E) Error!void {
            for (e.params, 0..) |*o, i| if (!o.elsewhere) try pullWeight(e, i);
        }
        pub fn pull(e: *E, states: []const optimizer.State) Error!void {
            try pullWeights(e);
            if (e.plan.states_away) try e.d.wait();
            for (e.params, states, 0..) |*o, *s, i| if (o.owned()) try pullState(e, i, s);
        }
        /// The gradient of a parameter, for the tests.
        pub fn gradient(e: *E, param: usize, out: []f32) Error!void {
            try e.d.get(std.mem.sliceAsBytes(out), e.params[param].g);
        }
        pub fn forget(e: *E) Error!void {
            try e.d.zero(e.gradients, e.gradient_bytes);
        }
        /// The sum of the squares of all gradients.
        pub fn square(e: *E) Error!f64 {
            return squareAt(e, e.gradients, e.gradient_bytes / 4);
        }
        /// The same for one parameter: the numbers that are this card's own.
        pub fn squareOne(e: *E, param: usize) Error!f64 {
            const o = &e.params[param];
            return squareAt(e, o.own(), o.count);
        }
        fn squareAt(e: *E, from: u64, count: usize) Error!f64 {
            const parts = (count + square_part - 1) / square_part;
            try e.d.run(.squares, parts, args(.{ from, e.sums }, .{count}, .{}));
            const sums = @as([*]f64, @ptrCast(@alignCast(e.numbers.ptr)))[0..parts];
            try e.d.get(std.mem.sliceAsBytes(sums), e.sums);
            var total: f64 = 0;
            for (sums) |x| total += x;
            return total;
        }
        /// The same of some parameters: those marked in `which` that are on
        /// this card, of each the numbers that are its own.
        pub fn squareOf(e: *E, which: []const bool) Error!f64 {
            const sums = @as([*]f64, @ptrCast(@alignCast(e.numbers.ptr)))[0 .. e.numbers.len / 2];
            var total: f64 = 0;
            var n: usize = 0;
            for (e.params, which, 0..) |*o, yes, i| {
                if (yes and !o.elsewhere) {
                    const parts = (o.count + square_part - 1) / square_part;
                    try e.d.run(.squares, parts, args(.{ o.own(), e.sums + n * 8 }, .{o.count}, .{}));
                    n += parts;
                }
                const next = if (i + 1 < e.params.len) (e.params[i + 1].count + square_part - 1) / square_part else sums.len;
                if (n == 0 or n + next <= sums.len) continue;
                try e.d.get(std.mem.sliceAsBytes(sums[0..n]), e.sums);
                for (sums[0..n]) |x| total += x;
                n = 0;
            }
            return total;
        }
        /// No number of a parameter's gradient stays further from 0 than this.
        /// The host does it: only runs that ask for it pay the way there.
        pub fn clampGradient(e: *E, param: usize, most: f32) Error!void {
            const size = e.params[param].pulls(e.m.params[param].w.len) * 4;
            var at: usize = 0;
            while (at < size) : (at += e.stage.len) {
                const bytes = e.stage[0..@min(e.stage.len, size - at)];
                try e.d.get(bytes, e.params[param].g + at);
                for (@as([*]f32, @ptrCast(@alignCast(bytes.ptr)))[0 .. bytes.len / 4]) |*x| x.* = @max(-most, @min(most, x.*));
                try e.d.put(e.params[param].g + at, bytes);
            }
        }
        /// Memories from RAM come sooner when the next one is the next parameter.
        pub fn update(e: *E, param: usize, how: *const optimizer.How) Error!void {
            const o = &e.params[param];
            const len = o.count;
            const slot = param % card.state_slots;
            var at = o.state;
            if (e.plan.states_away) {
                at = e.state_slots[slot];
                try bringState(e, param);
                if (param + 1 < e.params.len and e.params[param + 1].owned()) try bringState(e, param + 1);
                try e.d.begin(state_slot + slot);
            }
            const kind = kindOf(e, param);
            const p = optimizer.places(kind, len);
            const c = how.numbers(kind);
            const key = how.keyFor(param);
            const g = o.own();
            const f = .{ c.b1, c.b2, c.n1, c.n2, c.size, c.root, c.keep, c.eps, c.scale };
            const wide = args(.{ o.w, g, at + p.m, at + p.v }, .{len}, f);
            // Each number keeps its place in the whole, on which the chance
            // of its rounding hangs: so all begin where the whole would.
            const from = o.from;
            const first = from / optimizer.block;
            const blocks = (len + optimizer.block - 1) / optimizer.block;
            const a = args(.{ o.w -% from * 4, g -% from * 4, at + p.m -% from, at + p.v -% from, at + p.m_scale -% first * 4, at + p.v_scale -% first * 4 }, .{ from + len, lower(key), upper(key) }, f);
            switch (kind) {
                .full => try e.d.run(.adam, len, wide),
                .eight => try e.d.teamFrom(.adam8, first, blocks, 1 << 12, a),
                .lion => try e.d.teamFrom(.lion8, first, blocks, 1 << 12, a),
                .muon => try e.d.run(.moment, len, wide),
                .muon8 => try e.d.teamFrom(.moment8, first, blocks, 1 << 12, a),
            }
            if (e.plan.states_away) {
                try e.d.leave(state_slot + slot, at, stateRoom(e, param));
                e.state_holds[slot] = nobody;
            }
            if (kind.turns()) try turnMatrix(e, param, c.keep, how.reach(e.m.params[param].rows, e.m.params[param].cols));
            try fresh(e, param);
        }
        /// Muon: what the gradient's place holds now is made orthogonal, and the
        /// weights go against it.
        pub fn turnMatrix(e: *E, param: usize, keep: f32, reach: f32) Error!void {
            const p = &e.m.params[param];
            const o = &e.params[param];
            const rows = p.rows;
            const cols = p.cols;
            const parts = (p.w.len + square_part - 1) / square_part;
            try e.d.run(.squares, parts, args(.{ o.g, e.sums }, .{p.w.len}, .{}));
            try e.d.run(.inverse, 1, args(.{ e.sums, e.length_at }, .{parts}, .{}));
            const line = lineOf(cols);
            try e.d.run(.times, rows * line, args(.{ o.g, e.length_at, e.turning[0] }, .{ cols, line }, .{}));
            const k = @min(rows, cols);
            const thin = lineOf(k);
            const gram, const twice, const poly = e.small;
            for (0..optimizer.muon_steps) |i| {
                const x = e.turning[i % 2];
                const y = e.turning[1 - i % 2];
                try multiply(e, if (rows <= cols) .product else .product_grad, .{ .rows = k, .cols = k, .inner = @max(rows, cols), .x = x, .x_line = line, .w = x, .w_line = line, .out = gram, .out_line = thin, .to = .brain });
                try multiply(e, .product, .{ .rows = k, .cols = k, .inner = k, .x = gram, .x_line = thin, .w = gram, .w_line = thin, .out = twice, .out_line = k });
                try e.d.run(.polynomial, k * thin, args(.{ gram, twice, poly }, .{ k, thin }, optimizer.muon_turn));
                if (rows <= cols) {
                    try multiply(e, .product_back, .{ .rows = rows, .cols = cols, .inner = k, .x = poly, .x_line = thin, .w = x, .w_line = line, .out = y, .out_line = line, .to = .brain });
                } else try multiply(e, .product, .{ .rows = rows, .cols = cols, .inner = k, .x = x, .x_line = line, .w = poly, .w_line = thin, .out = y, .out_line = line, .to = .brain });
            }
            try e.d.run(.against, p.w.len, args(.{ o.w, e.turning[optimizer.muon_steps % 2] }, .{ cols, line }, .{ keep, reach }));
        }
        const state_slot = card.most_slots + card.input_slots;
        pub fn bringState(e: *E, param: usize) Error!void {
            const slot = param % card.state_slots;
            if (e.state_holds[slot] == param) return;
            try e.d.fetch(state_slot + slot, e.state_slots[slot], stateRoom(e, param));
            e.state_holds[slot] = param;
        }
        /// An adapter's matrix has changed.
        pub fn fresh(e: *E, param: usize) Error!void {
            const p = &e.m.params[param];
            const o = &e.params[param];
            if (o.w16 != 0) try convert(e, .f32, o.w, o.w16, p.rows, p.cols, false);
        }

        // ── Layers that wait in RAM ─────────────────────────────────────────

        pub fn slotOf(e: *const E, l: usize) usize {
            return l % e.slot_count;
        }
        pub fn fetch(e: *E, l: usize) Error!void {
            const slot = slotOf(e, l);
            if (e.holds[slot] == l) return;
            try e.d.fetch(slot, e.slots[slot], e.ram[l * e.layer_bytes ..][0..e.layer_bytes]);
            e.holds[slot] = l;
        }
        /// It is the turn of layer `l`; the next ones are on their way.
        pub fn begin(e: *E, l: usize, way: enum { down, up }) Error!void {
            if (l < e.plan.away) {
                try fetch(e, l);
                try e.d.begin(slotOf(e, l));
            }
            for (1..@min(e.ahead, e.slot_count -| 1) + 1) |i| {
                if (way == .down and i > l) break;
                const next = if (way == .up) l + i else l - i;
                if (next < e.plan.away) try fetch(e, next);
            }
        }
        pub fn end(e: *E, l: usize) Error!void {
            if (l < e.plan.away) try e.d.end(slotOf(e, l));
        }

        // ── Products and norms ──────────────────────────────────────────────

        pub const Multiply = struct { rows: usize, cols: usize, inner: usize, x: u64, x_line: usize, w: u64, w_line: usize, out: u64, out_line: usize, scale: f32 = 1, to: enum { put, add, brain } = .put, bias: u64 = 0, x2: u64 = 0, w2: u64 = 0, w2_line: usize = 0, inner2: usize = 0 };
        pub fn multiply(e: *E, which: card.Team, p: Multiply) Error!void {
            if (p.rows == 0 or p.inner == 0) return;
            try e.d.team(which, teams.productBlocks(p.cols, p.rows), 128 * 128 * (p.inner + p.inner2), args(.{ p.x, p.w, p.out, p.x2, p.w2, p.bias }, .{ p.inner, p.cols, p.rows, p.x_line, p.w_line, p.out_line, 8, @backingInt(p.to), p.inner2, p.w2_line }, .{p.scale}));
        }
        pub fn convert(e: *E, kind: kernels.Type, from: u64, to: u64, rows: usize, cols: usize, spread: bool) Error!void {
            const line = lineOf(cols);
            // Whole rows that a kernel's counter holds.
            const some = (1 << 31) / line;
            var row: usize = 0;
            while (row < rows) : (row += some) {
                const now: usize = @min(some, rows - row);
                const size = cols * 4;
                try e.d.run(.convert, now * line, args(.{ from + row * size, to + row * line * 2 }, .{ @backingInt(kind), cols, cols, line, @intFromBool(spread) }, .{}));
            }
        }
        /// Below this a random number means: left out.
        pub fn limitOf(share: f64) u64 {
            return @intFromFloat(share * 0x1p64);
        }
        /// Rows of `width`; y as f32 without gaps, or as the products read it.
        pub fn forwardNorm(e: *E, x: u64, gain: u64, width: usize, rows: usize, y: u64, kind: kernels.Type) Error!void {
            try e.d.run(.rms, rows, args(.{ x, e.rms }, .{width}, .{e.m.shape.eps}));
            const line = if (kind == .f32) width else lineOf(width);
            try e.d.run(.scaled, rows * line, args(.{ x, e.rms, gain, y }, .{ width, @backingInt(kind), line }, .{}));
        }
        /// dx = (dx +) the pull through the norm.
        pub fn normBack(e: *E, x: u64, gain: u64, width: usize, rows: usize, dy: u64, dx: u64, add: bool) Error!void {
            try e.d.run(.rms, rows, args(.{ x, e.rms }, .{width}, .{e.m.shape.eps}));
            try e.d.run(.along, rows, args(.{ x, e.rms, gain, dy, e.along }, .{width}, .{}));
            try e.d.run(.norm_back, rows * width, args(.{ x, e.rms, gain, dy, e.along, dx }, .{ width, @intFromBool(add) }, .{}));
        }
        pub fn plus(e: *E, x: u64, y: u64, out: u64, count: usize) Error!void {
            try e.d.run(.plus, count, args(.{ x, y, out }, .{}, .{}));
        }
    };
}
