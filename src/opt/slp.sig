//! Neighbours in memory that are written one after the other with the same computation: one vector.
//!
//!     p[0] = a[0] + b[0]; p[1] = a[1] + b[1]; p[2] = a[2] + b[2]; p[3] = a[3] + b[3];
//!
//! It starts at stores of one block that fill 16 bytes and follows what they write: lane by lane the
//! same operation, down to loads of neighbours, constants, or one value for all. Everything then
//! happens where the last store stands, so nothing in between may write memory, nor read what moves.
//! Whatever is not all of this stays as it is.

const std = @import("std");
const ir = @import("ir.sig");
const simplify = @import("simplify.sig");
const select = @import("select.sig");
const vector = @import("vector.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const none = ir.none;

const max_lanes = 16;
const max_nodes = 20;
const max_depth = 8;
/// Instructions between the first and the last of a group.
const max_way = 240;
/// Loads in that way.
const max_loads = 48;

/// The same instruction in every lane.
const Node = struct {
    kind: enum { op, load, same },
    v: [max_lanes]V,
    /// Nodes that are its operands; `same`: none.
    in: [3]u8 = @splat(no),
    /// `op` with a constant as its second operand.
    imm: ?i64 = null,
    /// How many operands of others it is.
    users: u8 = 1,
    /// Its vector.
    made: V = none,
};
const no = 255;

const Tree = struct {
    f: *Func,
    o: vector.Options,
    ty: Ty,
    lanes: usize,
    block: ir.B,
    nodes: [max_nodes]Node = undefined,
    n: u8 = 0,
    /// Instructions of the old code less those of the new.
    gain: i32 = 0,

    fn node(t: *Tree, x: Node) ?u8 {
        if (t.n == max_nodes) return null;
        t.nodes[t.n] = x;
        t.n += 1;
        return t.n - 1;
    }

    /// The node for these values, or null.
    fn plan(t: *Tree, v: *const [max_lanes]V, depth: u32) ?u8 {
        const f = t.f;
        const vs = v[0..t.lanes];
        for (t.nodes[0..t.n], 0..) |*x, k| if (std.mem.eql(V, x.v[0..t.lanes], vs)) {
            x.users += 1;
            return @intCast(k);
        };
        const i = &f.insts[vs[0]];
        if (f.typeOf(vs[0]) != t.ty) return null;
        // One value, or one constant, everywhere.
        const same = for (vs[1..]) |x| {
            const j = &f.insts[x];
            if (x != vs[0] and !(i.op == .iconst and j.op == .iconst and i.ty == j.ty and i.imm == j.imm)) break false;
        } else true;
        if (same) {
            const zero = i.op == .iconst and i.imm == 0;
            if (!zero and t.ty.size() < 4 and !t.o.small) return null;
            t.gain -= if (zero) 1 else if (t.ty.isFloat()) 1 else 3;
            return t.node(.{ .kind = .same, .v = v.* });
        }
        for (vs, 0..) |x, k| {
            const j = &f.insts[x];
            if (j.op != i.op or j.ty != t.ty or j.block != t.block) return null;
            for (vs[0..k]) |y| if (x == y) return null;
        }
        const lanes: i32 = @intCast(t.lanes);
        if (i.op == .load) {
            const first = simplify.range(f, vs[0]);
            for (vs, 0..) |x, k| {
                if (!plain(f, x)) return null;
                const at = simplify.behind(f, first, simplify.range(f, x)) orelse return null;
                if (at != @as(i64, @intCast(k * t.ty.size()))) return null;
            }
            t.gain += lanes - 1;
            return t.node(.{ .kind = .load, .v = v.* });
        }
        if (depth == max_depth or !t.can(i)) return null;
        const count: usize = if (i.op == .fma) 3 else 2;
        var x: Node = .{ .kind = .op, .v = v.* };
        var fast = true;
        for (vs) |y| {
            const j = &f.insts[y];
            if ((j.b == none) != (i.b == none) or (j.c == none) != (i.c == none)) return null;
            if ((i.b == none or i.op == .fma) and j.imm != i.imm) return null;
            fast = fast and j.flags.fast;
        }
        if (t.o.flush and !fast) return null;
        const me = t.node(x) orelse return null;
        for (0..count) |k| {
            if (k == 1 and i.b == none) {
                x.imm = i.imm;
                const shift = i.op == .shl or i.op == .shr or i.op == .sar;
                if (!shift) {
                    if (t.ty.size() < 4 and !t.o.small) return null;
                    t.gain -= 3;
                }
                continue;
            }
            var ps: [max_lanes]V = undefined;
            for (vs, ps[0..t.lanes]) |y, *p| {
                const j = &f.insts[y];
                p.* = if (k == 0) j.a else if (k == 1) j.b else j.c;
            }
            x.in[k] = t.plan(&ps, depth + 1) orelse return null;
        }
        // Others may have found it in the meantime.
        x.users = t.nodes[me].users;
        t.nodes[me] = x;
        t.gain += lanes - 1;
        return me;
    }

    /// Whether every processor `run` is for has it for 16 bytes.
    fn can(t: *const Tree, i: *const ir.Inst) bool {
        return switch (i.op) {
            .add, .sub, .@"and", .@"or", .xor => t.ty.isInt(),
            .mul => t.ty == .i16 or (t.ty == .i32 and t.o.mul32),
            .shl, .shr, .sar => i.b == none and i.imm >= 0 and i.imm < t.ty.bits() and t.ty != .i8 and !(i.op == .sar and t.ty == .i64),
            .fadd, .fsub, .fmul, .fma => i.b != none and (t.ty != .f64 or t.o.double),
            .fdiv => i.b != none and t.o.divide and (t.ty != .f64 or t.o.double),
            else => false,
        };
    }
};

fn plain(f: *const Func, v: V) bool {
    const i = &f.insts[v];
    return !i.flags.@"volatile" and !i.flags.ordered and i.from == .void;
}

/// Needs cfg.analyze and leaves it right. Leaves work for `simplify.dce`.
pub fn run(f: *Func, s: *Scratch, o: vector.Options) Error!bool {
    if (o.bytes < 16 or !o.unaligned or f.strict or f.big or f.ptr != .i64 or f.threads != null) return false;
    const mark = s.pos;
    defer s.pos = mark;
    const uses = try s.fill(u32, f.insts.len, 0);
    select.count(f, uses);
    const escaped = try s.fill(bool, f.ns + 1, false);
    simplify.escapes(f, escaped);
    // Who belongs to the group looked at: its number.
    const mine = try s.fill(u32, f.insts.len, 0);
    var round: u32 = 0;
    var any = false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.term(b);
        while (v != none) {
            // The stores of a group are in front of it, and are gone afterwards.
            if (f.insts[v].op == .store and f.insts.len - f.n > 200) {
                round += 1;
                if (try group(f, o, v, uses, escaped, mine, round)) any = true;
            }
            v = f.insts[v].prev;
        }
    }
    return any;
}

/// `end` is the last store of what may become one.
fn group(f: *Func, o: vector.Options, end: V, uses: []const u32, escaped: []const bool, mine: []u32, round: u32) Error!bool {
    const e = &f.insts[end];
    const ty = e.ty;
    if (ty.isVec() or ty == .void or !plain(f, end)) return false;
    const size: i64 = ty.size();
    const lanes: usize = @intCast(@divExact(16, size));
    // The stores around it, by their distance from `end`.
    var near: [2 * max_lanes]V = @splat(none);
    near[lanes - 1] = end;
    const first = simplify.range(f, end);
    var found: usize = 1;
    var u = e.prev;
    for (0..max_way) |_| {
        if (u == none or found == 2 * lanes - 1) break;
        const i = &f.insts[u];
        if (i.op == .store) {
            if (i.ty != ty or !plain(f, u)) break;
            const off = simplify.behind(f, first, simplify.range(f, u)) orelse break;
            // Another array's neighbours, or a second group.
            if (@mod(off, size) != 0 or @abs(off) >= 16) break;
            const k: usize = @intCast(@as(i64, @intCast(lanes)) - 1 + @divExact(off, size));
            if (near[k] != none) break;
            near[k] = u;
            found += 1;
        } else if (i.op.hasEffect() or i.flags.ordered or i.flags.@"volatile") break;
        u = i.prev;
    }
    if (found < lanes) return false;
    for (0..lanes) |from| {
        const st = near[from..][0..lanes];
        if (std.mem.findScalar(V, st, none) != null) continue;
        if (try build(f, o, end, st, uses, escaped, mine, round)) return true;
        // One try: neighbours of neighbours would look the same.
        return false;
    }
    return false;
}

fn build(f: *Func, o: vector.Options, end: V, st: []const V, uses: []const u32, escaped: []const bool, mine: []u32, round: u32) Error!bool {
    const ty = f.insts[end].ty;
    if (f.typeOf(f.insts[end].c) != ty) return false;
    var t: Tree = .{ .f = f, .o = o, .ty = ty, .lanes = st.len, .block = f.insts[end].block, .gain = @intCast(st.len - 1) };
    var vs: [max_lanes]V = @splat(none);
    for (st, vs[0..st.len]) |x, *y| y.* = f.insts[x].c;
    const root = t.plan(&vs, 0) orelse return false;
    if (t.gain < 2) return false;
    // Only the group sees its values, and every value is in it once.
    var members: usize = st.len;
    for (st) |x| mine[x] = round;
    for (t.nodes[0..t.n]) |*x| {
        if (x.kind == .same) continue;
        for (x.v[0..t.lanes]) |y| {
            if (uses[y] != x.users or mine[y] == round) return false;
            mine[y] = round;
            if (x.kind == .load) members += 1;
        }
    }
    // Everything moves down to `end`. From there up: nothing else writes, and no store of the group
    // passes a load that may read what it wrote.
    var loads: [max_loads]simplify.Range = undefined;
    var n: usize = 0;
    var left = members;
    var u = end;
    for (0..max_way) |_| {
        if (u == none) return false;
        const i = &f.insts[u];
        const own = mine[u] == round;
        if (i.op == .load) {
            if (i.flags.@"volatile" or i.flags.ordered or n == max_loads) return false;
            loads[n] = simplify.range(f, u);
            n += 1;
            left -= @intFromBool(own);
        } else if (i.op == .store and own) {
            const r = simplify.range(f, u);
            for (loads[0..n]) |x| if (simplify.alias(f, escaped, r, x) != .no) return false;
            left -= 1;
        } else if (i.op.hasEffect() or i.flags.ordered) return false;
        if (left == 0) break;
        u = i.prev;
    }
    if (left != 0) return false;

    const vt = Ty.vec(ty, 16);
    const made = try make(&t, root, end, vt);
    const d = f.insts[st[0]];
    const i = &f.insts[end];
    i.ty = vt;
    i.a = d.a;
    i.b = d.b;
    i.scale = d.scale;
    i.imm = d.imm;
    i.c = made;
    for (st) |x| if (x != end) f.remove(x);
    for (t.nodes[0..t.n]) |*x| if (x.kind != .same) for (x.v[0..t.lanes]) |y| f.remove(y);
    return true;
}

/// The vector of node `k`, in front of `end`. As deep as `plan` went.
fn make(t: *Tree, k: u8, end: V, vt: Ty) Error!V {
    const f = t.f;
    const x = &t.nodes[k];
    if (x.made != none) return x.made;
    const i = f.insts[x.v[0]];
    switch (x.kind) {
        .same => x.made = try all(f, end, vt, x.v[0]),
        .load => x.made = try f.before(end, .{ .op = .load, .ty = vt, .a = i.a, .b = i.b, .scale = i.scale, .imm = i.imm }),
        .op => {
            var fast = vt.isFloat();
            for (x.v[0..t.lanes]) |y| fast = fast and f.insts[y].flags.fast;
            var w: ir.Inst = .{ .op = i.op, .ty = vt, .a = try make(t, x.in[0], end, vt), .flags = .{ .fast = fast } };
            if (i.op == .fma) {
                w.imm = i.imm;
                w.c = try make(t, x.in[2], end, vt);
            }
            if (x.imm) |y| {
                if (i.op == .shl or i.op == .shr or i.op == .sar) w.imm = y else w.b = try constant(f, end, vt, y);
            } else w.b = try make(t, x.in[1], end, vt);
            x.made = try f.before(end, w);
        },
    }
    return x.made;
}

fn all(f: *Func, at: V, vt: Ty, x: V) Error!V {
    if (f.insts[x].op == .iconst) return constant(f, at, vt, f.insts[x].imm);
    return f.before(at, .{ .op = .splat, .ty = vt, .from = vt.elem(), .a = x });
}
fn constant(f: *Func, at: V, vt: Ty, x: i64) Error!V {
    if (x == 0) return f.before(at, .{ .op = .iconst, .ty = vt, .imm = 0 });
    const c = try f.before(at, .{ .op = .iconst, .ty = vt.elem(), .imm = x });
    return f.before(at, .{ .op = .splat, .ty = vt, .from = vt.elem(), .a = c });
}

test "neighbours, against the interpreter" {
    const t = @import("testing.sig");
    const cfg = @import("cfg.sig");
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 8 << 20);
    defer std.testing.allocator.free(mem);
    const o: vector.Options = .{ .bytes = 16, .unaligned = true, .mul32 = true, .small = true, .masks = true };
    var changed: u32 = 0;
    for (0..3000) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        var s: Scratch = .{ .mem = mem };
        var f: Func = try .init(&s, .{ .insts = 4000, .blocks = 8, .extra = 400, .slots = 8 });
        const b = try f.newBlock();
        const glob = try f.append(b, .{ .op = .param, .ty = .i64, .aux = t.params[0].loc });
        const other = try f.append(b, .{ .op = .param, .ty = .i64, .aux = t.params[2].loc });
        for (0..1 + r.uintLessThan(usize, 3)) |_| {
            const ty = ([_]Ty{ .i8, .i16, .i32, .i64, .f32, .f64 })[r.uintLessThan(usize, 6)];
            const size: i64 = ty.size();
            const lanes: usize = @intCast(@divExact(16, size));
            // Close enough to meet sometimes.
            const to: i64 = r.uintLessThan(u32, 8) * 8;
            const from = [2]i64{ r.uintLessThan(u32, 12) * 4, r.uintLessThan(u32, 12) * 4 };
            const ops: []const ir.Op = if (ty.isInt()) &.{ .add, .sub, .xor, .@"and", .@"or", .mul } else &.{ .fadd, .fsub, .fmul, .fma };
            const op = [2]ir.Op{ ops[r.uintLessThan(usize, ops.len)], ops[r.uintLessThan(usize, ops.len)] };
            const imm = r.intRangeAtMost(i64, 0, 7);
            const how = r.uintLessThan(u32, 8);
            // All loads first, or each lane by itself.
            const early = r.boolean();
            var xs: [max_lanes][2]V = undefined;
            for (0..2) |phase| for (0..lanes) |k| {
                const at: i64 = @as(i64, @intCast(k)) * size;
                if ((phase == 0) == early) for (&xs[k], from) |*x, y| {
                    x.* = try f.append(b, .{ .op = .load, .ty = ty, .a = glob, .imm = y + at });
                };
                if (phase == 0) continue;
                const wrong = r.uintLessThan(u32, 60) == 0;
                var x = try f.append(b, .{ .op = if (wrong) ops[0] else op[0], .ty = ty, .a = xs[k][0], .b = xs[k][if (how == 0) 0 else 1] });
                if (f.insts[x].op == .fma) f.insts[x].c = xs[k][0];
                if (how == 1 and ty.isInt()) x = try f.append(b, .{ .op = .add, .ty = ty, .a = x, .imm = imm });
                if (how == 2 and ty.isInt() and ty != .i8) x = try f.append(b, .{ .op = .shr, .ty = ty, .a = x, .imm = imm });
                if (how == 3 and ty == .i64) x = try f.append(b, .{ .op = op[1], .ty = ty, .a = x, .b = other });
                if (how == 4) x = try f.append(b, .{ .op = .iconst, .ty = ty, .imm = 0 });
                _ = try f.append(b, .{ .op = .store, .ty = ty, .a = glob, .imm = to + at, .c = x });
            };
        }
        const e = try f.newExtra(3);
        const zero = try f.append(b, .{ .op = .load, .ty = .i64, .a = glob });
        f.extra[e..][0..3].* = .{ 1, zero, ir.Loc.gp(0) };
        _ = try f.append(b, .{ .op = .ret, .aux = e });
        try cfg.analyze(&f, &s);
        const in: t.Inputs = .{ @bitCast(@as(i64, t.base)), 1, r.int(u64), 3, 0, 0, 0, 0 };
        const want = try t.interpret(&f, &s, in, 100_000, false);
        if (try run(&f, &s, o)) changed += 1;
        const got = try t.interpret(&f, &s, in, 100_000, false);
        try std.testing.expect(std.meta.eql(want, got));
        _ = try simplify.dce(&f, &s);
        try std.testing.expect(std.meta.eql(want, try t.interpret(&f, &s, in, 100_000, false)));
    }
    try std.testing.expect(changed > 300);
}
