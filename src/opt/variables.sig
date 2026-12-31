//! Where the variables of the source are in optimized code: which of them, or which bytes of one, a
//! register holds between which places of the code, a place on the stack, or a constant.
//!
//! The front end names slots (`Slot.name`) and sets `Vars.wanted`. When mem2reg takes a named slot
//! apart, every instruction has the number of its place in the source's order; what the slot holds
//! there is written down as a `Track`: from one place to another it is this value. Passes carry the
//! numbers along with `Inst.loc` and say which value took the place of another one, and know nothing
//! else of this, so the code is the same with it and without. When the registers are known, `locate`
//! asks for each instruction in the code whether the values of its place are somewhere.
//!
//! A variable that never had memory has a number from `no_memory` on instead of a slot, and the front
//! end says in `Vars.said` which values it has from where on.
//!
//! What is not certain is left out: a debugger then says that the variable is optimized out.

const std = @import("std");
const ir = @import("ir.sig");
const ra = @import("regalloc.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// `size` bytes of the slot from `off` on have the value `value` for all code whose number is
/// `start` or greater and less than `end`.
pub const Track = struct { slot: u32, off: u32, size: u32, start: u32, end: u32, value: V };

/// Where the numbers of variables without a slot begin.
pub const no_memory: u32 = 1 << 31;

/// `size` bytes of a variable without a slot have the value `value` from the instruction `at` on, or
/// with `behind` from the next one on, in all code that is reached only through it. The value has to
/// be made before. `size` 0: that is not so any more.
pub const Said = struct { slot: u32, off: u32, size: u32, at: V, behind: bool, value: V };

/// `size` bytes of the slot from `off` on are at `place` from the point `start` to the point `end`:
/// indices into `Vars.points`, which are told to the sink with `point`.
pub const Location = struct { slot: u32, off: u32, size: u32, start: u32, end: u32, place: Where };

pub const Where = union(enum) {
    /// DWARF's number.
    reg: u16,
    /// In this slot: `Func.slots_at` + `Slot.off` + `off`.
    slot: At,
    /// The value is the address of that.
    address: At,
    /// The bytes of a number.
    constant: i64,
    /// The address of the front end's symbol, plus `off`.
    symbol: struct { sym: u32, off: i64 },

    pub const At = struct { slot: u32, off: i64 };
};

/// In front of the code of the instruction whose `Vars.rank` is `pos`, or `inside`: behind the first machine
/// instruction made of it, which may write over what it read.
pub const Point = struct { pos: u32, inside: bool };

pub const Vars = struct {
    /// The front end wants to know.
    wanted: bool = false,
    /// Instructions have numbers instead of places: `Inst.loc` is one more than an index into
    /// `places`.
    on: bool = false,
    /// mem2reg has been there; what it does later is not followed.
    done: bool = false,
    said: []Said = &.{},
    places: []u32 = &.{},
    /// By block: the numbers of the first and of the last instruction.
    ends: [][2]u32 = &.{},
    /// How many numbers the source's order has. `shared` makes others, which no track has.
    counted: u32 = 0,
    /// How many of those there may still be, behind `places`.
    room: u32 = 0,
    tracks: []Track = &.{},
    nt: u32 = 0,
    /// By value: the one that took its place, or itself: it is something else now (`lost`).
    became: []V = &.{},
    locations: []Location = &.{},
    points: []Point = &.{},
    /// By instruction: where it stands in the code that is written, as in `Point.pos`.
    rank: []u32 = &.{},
};

/// What the allocator knew in its last round.
pub const Live = struct {
    pos: []const u32 = &.{},
    /// The first and the last position of each block.
    start: []const u32 = &.{},
    end: []const u32 = &.{},
    seg: []const u32 = &.{},
    segs: []const ra.Seg = &.{},
    busy: [64][]const u64 = @splat(&.{}),
};

/// Gives every instruction its number. Needs cfg.analyze. Without enough memory nothing happens:
/// nobody shall get other code because of this.
pub fn begin(f: *Func, s: *Scratch) void {
    const x = &f.vars;
    if (!x.wanted or x.on or x.done) return;
    x.done = true;
    const named = for (f.slots[0..f.ns]) |*slot| {
        if (slot.name != 0) break true;
    } else false;
    if (!named and x.said.len == 0) return;
    var n: usize = 0;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) n += 1;
    }
    const need = (f.insts.len + 2 * n + 16 + 3 * @as(usize, f.nb)) * 4 + (2 * n + 4 * x.said.len + 64) * @sizeOf(Track) + 64;
    if (need > (s.mem.len - s.pos) / 8) return;
    const mark = s.pos;
    const under = take(f, s, n) catch {
        s.pos = mark;
        return;
    };
    var k: u32 = 0;
    for (f.rpo[0..f.nr]) |b| {
        x.ends[b][0] = k + 1;
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            x.places[k] = f.insts[v].loc;
            k += 1;
            f.insts[v].loc = k;
        }
        x.ends[b][1] = k;
    }
    x.on = true;
    x.done = false;
    say(f, under);
}
/// Tracks for what the front end has said.
fn say(f: *Func, under: []u32) void {
    const x = &f.vars;
    var fuel: usize = (1 << 18) + 64 * @as(usize, f.nr);
    for (x.said, 1..) |*y, n| {
        if (y.size == 0) continue;
        const i = &f.insts[y.at];
        const v = &f.insts[y.value];
        if (i.op == .nop or v.op == .nop) continue;
        const b = i.block;
        // Code that nobody reaches.
        if (x.ends[b][1] == 0 or x.ends[v.block][1] == 0) continue;
        const after = f.rpo[f.blocks[b].order + 1 .. f.nr];
        if (after.len >= fuel) return;
        fuel -= after.len + 1;
        under[b] = @intCast(n);
        var start = i.loc + @intFromBool(y.behind);
        var end = x.ends[b][1] + 1;
        for (after) |c| {
            if (under[f.blocks[c].idom] != n) continue;
            under[c] = @intCast(n);
            if (x.ends[c][0] != end) {
                track(f, y.slot, y.off, y.size, start, end, y.value);
                start = x.ends[c][0];
            }
            end = x.ends[c][1] + 1;
        }
        track(f, y.slot, y.off, y.size, start, end, y.value);
    }
}

/// Of loops.rotate, which makes a second copy of a loop's header `h`: `load` is what other code gets
/// for the header's value `x` now.
pub fn moved(f: *Func, x: V, load: V) void {
    const b = f.insts[load].block;
    for (f.vars.said) |*y| {
        if (y.value != x or y.size == 0) continue;
        const a = f.insts[y.at].block;
        // The instruction it was said at is gone: `rotated` decides.
        if (a == none or b == none) continue;
        if (a != b) {
            if (!f.dominates(a, b)) continue;
        } else if (y.behind or f.insts[load].next != y.at) {
            var v = f.insts[load].prev;
            var steps: u32 = 0;
            while (v != none and v != y.at and steps < 200) : (steps += 1) v = f.insts[v].prev;
            if (v != y.at) continue;
        }
        y.at = load;
        y.behind = true;
        y.value = load;
    }
}
/// Afterwards: either copy of the header may have made the value last.
pub fn rotated(f: *Func, h: B) void {
    for (f.vars.said) |*y| {
        if (y.size != 0 and f.insts[y.value].block == h and f.insts[y.at].block != h) y.size = 0;
    }
}

fn take(f: *Func, s: *Scratch, n: usize) Error![]u32 {
    const x = &f.vars;
    const room = n / 4 + 16;
    x.places = (try s.take(u32, n + room))[0..n];
    x.counted = @intCast(n);
    x.room = @intCast(room);
    x.ends = try s.fill([2]u32, f.nb, .{ 0, 0 });
    x.tracks = try s.take(Track, 2 * n + 4 * x.said.len + 64);
    x.became = try s.fill(V, f.insts.len, none);
    return s.fill(u32, f.nb, 0);
}

/// Whether mem2reg writes down what it does with this slot.
pub fn follows(f: *const Func, slot: u32) bool {
    return f.vars.on and !f.vars.done and f.slots[slot].name != 0;
}

/// The value of a range from the instruction `start` to `end`, not including it.
pub fn track(f: *Func, slot: u32, off: u32, size: u32, start: u32, end: u32, value: V) void {
    const x = &f.vars;
    if (value == none or start >= end or x.nt == x.tracks.len) return;
    // Nobody has stored there: mem2reg made up a value, and that has no number.
    if (f.insts[value].op == .iconst and f.insts[value].loc == 0) return;
    x.tracks[x.nt] = .{ .slot = slot, .off = off, .size = size, .start = start, .end = end, .value = value };
    x.nt += 1;
}

/// The value `v` is another one from now on, which no variable has.
pub fn lost(f: *Func, v: V) void {
    if (v < f.vars.became.len) f.vars.became[v] = v;
}
/// It is what it was again.
pub fn found(f: *Func, v: V) void {
    if (v < f.vars.became.len and f.vars.became[v] == v) f.vars.became[v] = none;
}
/// The instruction `v` also runs for another place of the source, where the variables may have other
/// values: it keeps its line, and nothing is said about them.
pub fn shared(f: *Func, v: V) void {
    const x = &f.vars;
    const i = &f.insts[v];
    if (!x.on or i.loc == 0 or i.loc > x.counted) return;
    const place = x.places[i.loc - 1];
    const n = x.places.len;
    if (n == x.counted or x.places[n - 1] != place) {
        if (x.room == 0) {
            i.loc = 0;
            return;
        }
        x.room -= 1;
        x.places = x.places.ptr[0 .. n + 1];
        x.places[n] = place;
    }
    i.loc = @intCast(x.places.len);
}

/// What was in the field `scale` of a value that is removed: constants outlive that.
fn opOf(f: *const Func, v: V) ir.Op {
    const i = &f.insts[v];
    return if (i.op == .nop) @fromBackingInt(@intCast(i.scale)) else i.op;
}

const Code = struct { v: V, b: B, order: u32 };

/// Fills `Vars.locations` and `Vars.points`. Needs what cfg.analyze knows of the code as it is.
/// `placed`: the blocks in the order in which they are written.
pub fn locate(comptime T: type, f: *Func, s: *Scratch, r: *const ra.Result, placed: []const B) void {
    const x = &f.vars;
    if (!x.on or x.nt == 0 or r.live.pos.len == 0) return;
    const mark = s.pos;
    const most = 2 * @as(usize, x.nt) + 64;
    if (most * (@sizeOf(Location) + 2 * @sizeOf(Point)) + 28 * @as(usize, f.n) + 4096 > (s.mem.len - mark) / 4) return;
    const locations = s.take(Location, most) catch return;
    const points = s.take(Point, 2 * most) catch return;
    x.rank = s.fill(u32, f.n, 0) catch return;
    const kept = s.pos;
    var l: Locator(T) = .{ .f = f, .r = r, .placed = placed, .out = locations };
    l.run(s, points) catch {
        s.pos = mark;
        x.locations = &.{};
        x.points = &.{};
        return;
    };
    s.pos = kept;
}

fn Locator(comptime T: type) type {
    return struct {
        const Self = @This();
        f: *Func,
        r: *const ra.Result,
        placed: []const B,
        out: []Location,
        n: usize = 0,
        code: []Code = &.{},
        /// By value: the instruction that writes it to the stack.
        spilled: []V = &.{},
        /// Steps that are left. A function where this would take long shows less.
        fuel: usize = 0,

        /// How to find one value, for the block looked at last.
        const Value = struct {
            v: V,
            place: Where,
            how: enum { always, reg, incoming, stack },
            /// Allocator's number.
            reg: u8 = ra.no_reg,
            block: B = none,
            from: u32 = 0,
            /// Position where the register gets another value; the block's end is before that.
            until: u32 = 0,
        };
        const State = enum { gone, there, last };

        fn run(l: *Self, s: *Scratch, points: []Point) Error!void {
            const f = l.f;
            const x = &f.vars;
            var count: usize = 0;
            for (l.placed) |b| {
                var v = f.blocks[b].first;
                while (v != none) : (v = f.insts[v].next) count += 1;
            }
            const code = try s.take(Code, count);
            l.spilled = try s.fill(V, f.n, none);
            var n: usize = 0;
            for (l.placed) |b| {
                const first = n;
                var last: u32 = 0;
                var v = f.blocks[b].first;
                while (v != none) : (v = f.insts[v].next) {
                    const i = &f.insts[v];
                    // Between those around it, unless it is code itself.
                    x.rank[v] = @intCast(2 * n);
                    switch (i.op) {
                        .phi, .param, .callres, .nop => continue,
                        .spill => l.spilled[i.aux] = v,
                        else => {},
                    }
                    if (i.loc != 0) {
                        // In front of the first one that says where it is from there may be others.
                        if (last == 0) for (code[first..n]) |*c| {
                            c.order = i.loc;
                        };
                        last = i.loc;
                    }
                    x.rank[v] = @intCast(2 * n + 1);
                    code[n] = .{ .v = v, .b = b, .order = last };
                    n += 1;
                }
            }
            l.code = code[0..n];
            l.fuel = 64 * n + 20_000;

            // The code by the order of the source.
            const by = try s.take(u32, n);
            for (by, 0..) |*to, i| to.* = @intCast(i);
            std.mem.sortUnstable(u32, by, l.code, struct {
                fn less(c: []const Code, a: u32, b: u32) bool {
                    return if (c[a].order != c[b].order) c[a].order < c[b].order else a < b;
                }
            }.less);
            const some = try s.take(u32, n);
            for (x.tracks[0..x.nt]) |*t| {
                const w = l.resolve(t.value) orelse continue;
                if (f.typeOf(w).size() < t.size) continue;
                var value = l.valueOf(w) orelse continue;
                const from = lower(l.code, by, t.start);
                const to = lower(l.code, by, t.end);
                if (to == from) continue;
                if (to - from > l.fuel) break;
                l.fuel -= to - from;
                // As they stand in the code.
                var list: []const u32 = by[from..to];
                if (!std.sort.isSorted(u32, list, {}, std.sort.asc(u32))) {
                    @memcpy(some[0..list.len], list);
                    std.mem.sortUnstable(u32, some[0..list.len], {}, std.sort.asc(u32));
                    list = some[0..list.len];
                }
                var open: ?u32 = null;
                var last: u32 = 0;
                for (list) |k| {
                    if (open) |start| if (k != last + 1) {
                        l.add(t, value.place, 2 * start, 2 * (last + 1));
                        open = null;
                    };
                    last = k;
                    const state = l.at(&value, l.code[k]);
                    if (state == .gone) {
                        if (open) |start| l.add(t, value.place, 2 * start, 2 * k);
                        open = null;
                        continue;
                    }
                    if (open == null) open = k;
                    if (state == .last) {
                        l.add(t, value.place, 2 * open.?, 2 * k + 1);
                        open = null;
                    }
                }
                if (open) |start| l.add(t, value.place, 2 * start, 2 * (last + 1));
            }

            // Numbers for the points, in the order of the code.
            const keys = try s.take(u32, 2 * l.n);
            for (l.out[0..l.n], 0..) |*y, i| keys[2 * i ..][0..2].* = .{ y.start, y.end };
            std.mem.sortUnstable(u32, keys, {}, std.sort.asc(u32));
            var m: usize = 0;
            for (keys) |k| {
                if (m > 0 and keys[m - 1] == k) continue;
                keys[m] = k;
                points[m] = .{ .pos = if (k / 2 == n) std.math.maxInt(u32) else k | 1, .inside = k & 1 != 0 };
                m += 1;
            }
            for (l.out[0..l.n]) |*y| for ([_]*u32{ &y.start, &y.end }) |p| {
                p.* = @intCast(std.sort.lowerBound(u32, keys[0..m], p.*, order));
            };
            x.locations = l.out[0..l.n];
            x.points = points[0..m];
        }
        fn order(want: u32, k: u32) std.math.Order {
            return std.math.order(want, k);
        }
        fn lower(code: []const Code, by: []const u32, want: u32) usize {
            var a: usize = 0;
            var b = by.len;
            while (a < b) {
                const m = a + (b - a) / 2;
                if (code[by[m]].order < want) a = m + 1 else b = m;
            }
            return a;
        }

        /// `start` and `end`: two times an index into `code`; one more: inside of it.
        fn add(l: *Self, t: *const Track, place: Where, start: u32, end: u32) void {
            if (l.n > 0) {
                const p = &l.out[l.n - 1];
                if (p.slot == t.slot and p.off == t.off and p.size == t.size and p.end == start and std.meta.eql(p.place, place)) {
                    p.end = end;
                    return;
                }
            }
            if (l.n == l.out.len) return;
            l.out[l.n] = .{ .slot = t.slot, .off = t.off, .size = t.size, .start = start, .end = end, .place = place };
            l.n += 1;
        }

        fn resolve(l: *Self, v0: V) ?V {
            const became = l.f.vars.became;
            var v = v0;
            while (became[v] != none) {
                if (l.fuel == 0) return null;
                l.fuel -= 1;
                if (became[v] == v) return null;
                v = became[v];
            }
            return v;
        }

        fn valueOf(l: *Self, v: V) ?Value {
            const f = l.f;
            const i = &f.insts[v];
            // Always right, wherever else it is.
            const known: ?Where = switch (opOf(f, v)) {
                .iconst => if (i.ty.size() <= 8) .{ .constant = i.imm } else return null,
                .slot => .{ .address = .{ .slot = i.aux, .off = i.imm } },
                .sym => .{ .symbol = .{ .sym = i.aux, .off = i.imm } },
                else => null,
            };
            if (known) |place| return .{ .v = v, .how = .always, .place = place };
            if (l.r.reg[v] != ra.no_reg) return .{ .v = v, .how = .reg, .reg = l.r.reg[v], .place = .{ .reg = T.dwarf(l.r.reg[v]) } };
            if (l.r.slot[v] != none) {
                const by = if (i.op == .phi or i.op == .param) v else l.spilled[v];
                if (by == none) return null;
                return .{ .v = v, .how = .stack, .block = f.insts[by].block, .from = l.r.live.pos[by], .place = .{ .slot = .{ .slot = l.r.slot[v], .off = 0 } } };
            }
            if (opOf(f, v) != .param) return null;
            // Nobody reads it: it stays where the caller put it, for a while.
            const loc: ir.Loc = @bitCast(i.aux);
            if (loc.kind == .stack) return null;
            const g = ra.regOf(T, i.aux);
            if (g >= T.regs or std.mem.indexOfScalar(u8, &T.fixed, g) != null) return null;
            return .{ .v = v, .how = .incoming, .reg = g, .place = .{ .reg = T.dwarf(g) } };
        }

        /// Whether the value is in its place where the code of `c` begins, and whether it is there no
        /// longer afterwards.
        fn at(l: *Self, x: *Value, c: Code) State {
            const f = l.f;
            const live = &l.r.live;
            const p = live.pos[c.v];
            switch (x.how) {
                .always => return .there,
                .stack => {
                    if (c.b == x.block) {
                        if (p <= x.from) return .gone;
                    } else if (!f.dominates(x.block, c.b)) return .gone;
                },
                .reg, .incoming => {
                    if (x.block != c.b) {
                        x.block = c.b;
                        l.lookAt(x, c.b);
                    }
                    if (p < x.from or p >= x.until) return .gone;
                    if (x.until <= p + 3) return .last;
                },
            }
            const i = &f.insts[c.v];
            // Registers get their old values back, and the frame goes.
            if (i.op == .ret) return .last;
            // Copies for the block that follows.
            if (i.op == .br or i.op == .invoke) {
                const t = f.blocks[c.b].succ[0];
                var k: usize = 0;
                for (f.preds(t), 0..) |q, j| if (q == c.b) {
                    k = j;
                };
                var d = f.blocks[t].first;
                while (d != none and f.insts[d].op == .phi) : (d = f.insts[d].next) {
                    if (f.inputs(d)[k] == x.v) continue;
                    if (if (x.how == .stack) l.r.slot[d] == x.place.slot.slot else l.r.reg[d] == x.reg) return .last;
                }
            }
            return .there;
        }
        fn lookAt(l: *Self, x: *Value, b: B) void {
            const live = &l.r.live;
            const first = live.start[b];
            const last = live.end[b];
            x.from = 1;
            x.until = 0;
            var end: u32 = undefined;
            if (x.how == .incoming) {
                if (b != 0) return;
                // The other arguments may move there at once.
                x.from = first;
                end = first;
                if (get(live.busy[x.reg], first)) return;
            } else {
                var k = live.seg[x.v];
                while (k != none) : (k = live.segs[k].next) {
                    if (l.fuel == 0) return;
                    l.fuel -= 1;
                    const g = live.segs[k];
                    if (g.start >= first and g.start <= last) break;
                } else return;
                x.from = live.segs[k].start;
                end = live.segs[k].end;
            }
            // Nobody reads it any more, but it is still there until somebody else gets the register.
            x.until = next(live.busy[x.reg], end + 1, last);
        }
        fn get(map: []const u64, p: u32) bool {
            return (map[p >> 6] >> @intCast(p & 63)) & 1 != 0;
        }
        /// The first bit from `p` to `last`; without one what follows `last` and one more instruction.
        fn next(map: []const u64, p0: u32, last: u32) u32 {
            var p = p0;
            while (p <= last) {
                const w = map[p >> 6] >> @intCast(p & 63);
                if (w != 0) {
                    p += @ctz(w);
                    return if (p <= last) p else last + 5;
                }
                p = (p | 63) + 1;
            }
            return last + 5;
        }
    };
}

/// Tells a sink about the points while the code is written. `E`, which writes it, calls `begin` for
/// each instruction, `out` for each machine instruction and `finish` at the end; its own `point` gets
/// the number, and whether the place meant is one byte in front: inside of the last instruction, a
/// call, so that a debugger that looks for the caller of a function finds nothing there.
pub const Cursor = struct {
    next: u32 = 0,
    armed: bool = false,
    call: bool = false,
    n: u32 = 0,

    pub fn begin(c: *Cursor, e: anytype, v: V) !void {
        const list = e.f.vars.points;
        if (c.next == list.len) return;
        try c.settle(e);
        const p = e.f.vars.rank[v];
        while (c.next < list.len and (list[c.next].pos < p or (list[c.next].pos == p and !list[c.next].inside))) try c.tell(e, false);
        if (c.next < list.len and list[c.next].pos == p) {
            c.armed = true;
            c.call = e.f.insts[v].op == .call;
            c.n = 0;
        }
    }
    pub fn out(c: *Cursor, e: anytype) !void {
        if (!c.armed) return;
        if (c.n > 0) return c.settle(e);
        c.n = 1;
    }
    pub fn finish(c: *Cursor, e: anytype) !void {
        try c.settle(e);
        while (c.next < e.f.vars.points.len) try c.tell(e, false);
    }
    fn settle(c: *Cursor, e: anytype) !void {
        if (!c.armed) return;
        c.armed = false;
        try c.tell(e, c.call and c.n > 0);
    }
    fn tell(c: *Cursor, e: anytype, less: bool) !void {
        const n = c.next;
        c.next += 1;
        try e.point(n, less);
    }
};
/// Whether a sink has `point(number, less)`.
pub fn knowsPoints(comptime S: type) bool {
    return knows(S, "point");
}
pub fn knows(comptime S: type, comptime name: []const u8) bool {
    return @hasDecl(switch (@typeInfo(S)) {
        .pointer => |p| p.child,
        else => S,
    }, name);
}
