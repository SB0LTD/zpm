//! Integers of 64 bits on a processor with registers of 32: every such value becomes two, the
//! lower and the upper half. Runs after `opt.optimize` and before selection. What two or three
//! instructions cannot do is a call of a library function that `Func.halves` names.
//!
//! The lower half of an addition, its carry and the upper half stand next to each other, for a
//! selection that keeps the carry in the flags. `simple` writes them with ordinary comparisons.

const std = @import("std");
const ir = @import("ir.sig");
const simplify = @import("simplify.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Inst = ir.Inst;
const Ty = ir.Ty;
const Loc = ir.Loc;
const V = ir.V;
const none = ir.none;

/// Two halves.
const Pair = struct { lo: V, hi: V };
/// The C number of the strongest memory order.
const seq_cst = 5;

/// Needs cfg.analyze, and changes no block.
pub fn run(f: *Func, s: *Scratch) Error!void {
    if (f.ptr != .i32) return error.Unsupported;
    const mark = s.pos;
    defer s.pos = mark;
    const n = f.n;
    var nphi: usize = 0;
    for (f.insts[0..n]) |*i| nphi += @intFromBool(i.op == .phi and i.ty == .i64);
    var p: Split = .{
        .f = f,
        .h = f.halves orelse &nothing,
        .n = n,
        .lo = try s.fill(V, n, none),
        .hi = try s.fill(V, n, none),
        .fwd = try s.fill(V, n, none),
    };
    const Phi = struct { v: V, in: u32, n: u32 };
    const phis = try s.take(Phi, nphi);
    nphi = 0;

    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            if (f.insts[v].op == .phi) {
                // Its inputs may come later.
                if (f.insts[v].ty == .i64) {
                    const k = f.blocks[b].npreds;
                    phis[nphi] = .{ .v = v, .in = f.insts[v].aux, .n = k };
                    nphi += 1;
                    p.at = v;
                    const lo = try p.put(.{ .op = .phi, .ty = .i32, .aux = try f.newExtra(k) });
                    const hi = try p.put(.{ .op = .phi, .ty = .i32, .aux = try f.newExtra(k) });
                    p.set(v, .{ .lo = lo, .hi = hi });
                }
            } else try p.one(v);
            v = nx;
        }
    }

    for (phis[0..nphi]) |x| for (0..x.n) |k| {
        const y = f.extra[x.in + k];
        if (y >= n or p.lo[y] == none) return error.Unsupported;
        f.extra[f.insts[p.lo[x.v]].aux + k] = p.lo[y];
        f.extra[f.insts[p.hi[x.v]].aux + k] = p.hi[y];
    };
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) if (v < n) {
            for (f.inputs(v)) |*x| x.* = p.get(x.*);
        };
    }
    _ = try simplify.dce(f, s);
}

const nothing: ir.Halves = .{};

const Split = struct {
    f: *Func,
    h: *const ir.Halves,
    /// Values from here on are new.
    n: u32,
    lo: []V,
    hi: []V,
    /// What took a value's place.
    fwd: []V,
    /// New instructions go in front of this one.
    at: V = none,

    fn put(p: *Split, i: Inst) Error!V {
        return p.f.before(p.at, i);
    }
    fn con(p: *Split, x: i64) Error!V {
        return p.f.iconst(p.at, .i32, x);
    }
    /// The value `v` is `x` from now on.
    fn set(p: *Split, v: V, x: Pair) void {
        p.lo[v] = x.lo;
        p.hi[v] = x.hi;
        p.f.remove(v);
    }
    /// An operand; of a 64-bit integer the lower half.
    fn get(p: *const Split, x: V) V {
        if (x == none or x >= p.n) return x;
        if (p.fwd[x] != none) return p.fwd[x];
        return if (p.lo[x] != none) p.lo[x] else x;
    }
    fn pair(p: *const Split, x: V) Error!Pair {
        if (x == none or x >= p.n or p.lo[x] == none) return error.Unsupported;
        return .{ .lo = p.lo[x], .hi = p.hi[x] };
    }
    /// Operand b, or the constant in its place.
    fn right(p: *Split, i: *const Inst) Error!Pair {
        return if (i.b != none) p.pair(i.b) else p.number(i.imm);
    }
    fn number(p: *Split, x: i64) Error!Pair {
        return .{ .lo = try p.con(x), .hi = try p.con(x >> 32) };
    }
    fn is(p: *const Split, x: V, k: i64) bool {
        return if (p.f.constOf(x)) |c| c == k else false;
    }
    /// The upper half is nothing but the lower one's sign.
    fn isSigned(p: *const Split, x: Pair) bool {
        if (p.f.constOf(x.lo)) |lo| if (p.f.constOf(x.hi)) |hi| return hi == lo >> 31;
        const i = &p.f.insts[x.hi];
        return i.op == .sar and i.a == x.lo and i.b == none and i.imm == 31;
    }

    /// a <op> b in 32 bits.
    fn two(p: *Split, op: ir.Op, a: V, b: V) Error!V {
        const x = p.f.constOf(a);
        const k = p.f.constOf(b) orelse {
            if (x != null and op.commutes()) return p.two(op, b, a);
            if (p.is(a, 0) and (op == .shl or op == .shr or op == .sar)) return a;
            return p.put(.{ .op = op, .ty = .i32, .a = a, .b = b });
        };
        if (x) |y| if (simplify.foldInt(op, y, k, 32)) |z| return p.con(z);
        if (k == 0) switch (op) {
            .add, .sub, .@"or", .xor, .shl, .shr, .sar => return a,
            .@"and", .mul, .mulhu, .mulhs => return b,
            else => {},
        };
        if (k == 1 and op == .mul) return a;
        if (k == 1 and op == .mulhu) return p.con(0);
        if (k == -1 and op == .@"and") return a;
        if (k == -1 and op == .@"or") return b;
        return p.put(.{ .op = op, .ty = .i32, .a = a, .imm = k });
    }
    fn by(p: *Split, op: ir.Op, a: V, k: i64) Error!V {
        return p.two(op, a, try p.con(k));
    }
    fn unary(p: *Split, op: ir.Op, a: V) Error!V {
        return p.put(.{ .op = op, .ty = .i32, .a = a });
    }
    fn comparison(p: *const Split, cc: ir.Cc, a: V, b: V) Inst {
        const k = p.f.constOf(b);
        return .{ .op = .icmp, .ty = .i32, .cc = cc, .a = a, .b = if (k == null) b else none, .imm = k orelse 0 };
    }
    fn compare(p: *Split, cc: ir.Cc, a: V, b: V) Error!V {
        return p.put(p.comparison(cc, a, b));
    }
    /// a < b without sign, as a carry; none: never.
    fn less(p: *Split, a: V, b: V) Error!V {
        if (a == b or p.is(b, 0) or p.is(a, -1)) return none;
        if (p.f.constOf(a)) |x| if (p.f.constOf(b)) |y| {
            return if (ir.Cc.ult.eval(x, y, 32)) p.f.iconst(p.at, .i8, 1) else none;
        };
        return p.compare(.ult, a, b);
    }
    /// a <op> b <op> carry, for add and sub.
    fn with(p: *Split, op: ir.Op, a0: V, b0: V, carry: V) Error!V {
        if (carry == none) return p.two(op, a0, b0);
        if (p.is(carry, 1)) return p.by(op, try p.two(op, a0, b0), 1);
        var a = a0;
        var b = b0;
        if (op == .add and p.f.constOf(a) != null) std.mem.swap(V, &a, &b);
        const k = p.f.constOf(b);
        return p.put(.{ .op = if (op == .add) .adc else .sbb, .ty = .i32, .a = a, .b = if (k == null) b else none, .c = carry, .imm = k orelse 0 });
    }
    fn choose(p: *Split, c: V, a: V, b: V) Error!V {
        if (a == b) return a;
        if (p.f.constOf(a)) |x| if (p.f.constOf(b)) |y| if (x == y) return a;
        return p.put(.{ .op = .select, .ty = .i32, .a = c, .b = a, .c = b });
    }

    fn add(p: *Split, a: Pair, b: Pair) Error!Pair {
        const lo = try p.two(.add, a.lo, b.lo);
        // An operand of 0 adds no carry.
        const c = if (lo == a.lo or lo == b.lo) none else try p.less(lo, if (p.f.constOf(a.lo) == null) a.lo else b.lo);
        return .{ .lo = lo, .hi = try p.with(.add, a.hi, b.hi, c) };
    }
    fn sub(p: *Split, a: Pair, b: Pair) Error!Pair {
        const lo = try p.two(.sub, a.lo, b.lo);
        const c = try p.less(a.lo, b.lo);
        return .{ .lo = lo, .hi = try p.with(.sub, a.hi, b.hi, c) };
    }
    fn each(p: *Split, op: ir.Op, a: Pair, b: Pair) Error!Pair {
        return .{ .lo = try p.two(op, a.lo, b.lo), .hi = try p.two(op, a.hi, b.hi) };
    }
    fn mul(p: *Split, a: Pair, b: Pair) Error!Pair {
        const lo = try p.two(.mul, a.lo, b.lo);
        if (p.isSigned(a) and p.isSigned(b)) return .{ .lo = lo, .hi = try p.two(.mulhs, a.lo, b.lo) };
        var hi = try p.two(.mulhu, a.lo, b.lo);
        hi = try p.two(.add, hi, try p.two(.mul, a.lo, b.hi));
        hi = try p.two(.add, hi, try p.two(.mul, a.hi, b.lo));
        return .{ .lo = lo, .hi = hi };
    }
    /// The upper 64 bits of the product of 128.
    fn mulHigh(p: *Split, a: Pair, b: Pair, signed: bool) Error!Pair {
        const zero = try p.con(0);
        const t = try p.two(.mulhu, a.lo, b.lo);
        const u: Pair = .{ .lo = try p.two(.mul, a.hi, b.lo), .hi = try p.two(.mulhu, a.hi, b.lo) };
        const w: Pair = .{ .lo = try p.two(.mul, a.lo, b.hi), .hi = try p.two(.mulhu, a.lo, b.hi) };
        // Neither sum reaches 2^64: (2^32 - 1)^2 + 2^32 - 1 is less.
        const m = try p.add(u, .{ .lo = t, .hi = zero });
        const n = try p.add(w, .{ .lo = m.lo, .hi = zero });
        const x: Pair = .{ .lo = try p.two(.mul, a.hi, b.hi), .hi = try p.two(.mulhu, a.hi, b.hi) };
        var r = try p.add(x, .{ .lo = m.hi, .hi = zero });
        r = try p.add(r, .{ .lo = n.hi, .hi = zero });
        if (!signed) return r;
        // A negative factor counted 2^64 too much.
        for ([_]Pair{ a, b }, [_]Pair{ b, a }) |neg, other| {
            const m1 = try p.by(.sar, neg.hi, 31);
            r = try p.sub(r, try p.each(.@"and", other, .{ .lo = m1, .hi = m1 }));
        }
        return r;
    }
    fn shift(p: *Split, op: ir.Op, a: Pair, i: *const Inst) Error!Pair {
        const by_const: ?i64 = if (i.b == none) i.imm else p.f.constOf((try p.pair(i.b)).lo);
        const other: ir.Op = if (op == .shl) .shr else .shl;
        // `near` is the half the bits leave last: for shl the upper one.
        const near = if (op == .shl) a.hi else a.lo;
        const far = if (op == .shl) a.lo else a.hi;
        // What fills the far half.
        if (by_const) |k0| {
            const k = k0 & 63;
            if (k == 0) return a;
            const fill = if (op == .sar) try p.by(.sar, a.hi, 31) else try p.con(0);
            if (k >= 32) {
                const x = try p.by(op, far, k - 32);
                return if (op == .shl) .{ .lo = fill, .hi = x } else .{ .lo = x, .hi = fill };
            }
            const x = try p.two(.@"or", try p.by(if (op == .shl) .shl else .shr, near, k), try p.by(other, far, 32 - k));
            const y = try p.by(op, far, k);
            return if (op == .shl) .{ .lo = y, .hi = x } else .{ .lo = x, .hi = y };
        }
        const count = (try p.pair(i.b)).lo;
        const m = try p.by(.@"and", count, 31);
        const rest = try p.by(.xor, m, 31);
        // By 32 - m, in two steps, because m may be 0.
        const across = try p.two(other, try p.by(other, far, 1), rest);
        const x = try p.two(.@"or", try p.two(if (op == .shl) .shl else .shr, near, m), across);
        const y = try p.two(op, far, m);
        const small = p.f.insts[count].op == .@"and" and p.f.insts[count].b == none and p.f.insts[count].imm & ~@as(i64, 31) == 0;
        if (small) return if (op == .shl) .{ .lo = y, .hi = x } else .{ .lo = x, .hi = y };
        const fill = if (op == .sar) try p.by(.sar, a.hi, 31) else try p.con(0);
        const big = try p.by(.@"and", count, 32);
        // One comparison for each choice: selection turns it into flags in front of it.
        const n1 = try p.choose(try p.compare(.ne, big, try p.con(0)), y, x);
        const n2 = try p.choose(try p.compare(.ne, big, try p.con(0)), fill, y);
        return if (op == .shl) .{ .lo = n2, .hi = n1 } else .{ .lo = n1, .hi = n2 };
    }

    /// A call of a library function.
    fn helper(p: *Split, h: *const ir.Halves.Helper, args: []const V) Error!Pair {
        const f = p.f;
        if (h.sym == none or (h.ret[0] == none) != (h.ret[1] == none)) return error.Unsupported;
        const at = try f.newExtra(ir.Call.words + 2 * @as(u32, @intCast(args.len)));
        const back = h.ret[0] != none;
        const v = try p.put(.{ .op = .call, .ty = if (back) .i32 else .void, .aux = h.sym, .info = at });
        f.call(v).* = .{
            .gp_clobber = p.h.gp_clobber,
            .sse_clobber = p.h.sse_clobber,
            .ret = h.ret,
            .stack_size = h.stack,
            .noreturn_ = 0,
            .nargs = @intCast(args.len),
        };
        for (args, 0..) |x, k| {
            if (h.args[k] == none) return error.Unsupported;
            f.args(v)[2 * k] = x;
            f.args(v)[2 * k + 1] = h.args[k];
        }
        f.has_call = true;
        if (!back) return .{ .lo = none, .hi = none };
        return .{ .lo = v, .hi = try p.put(.{ .op = .callres, .ty = .i32, .a = v }) };
    }
    /// base + (index << scale) + imm
    fn address(p: *Split, i: *const Inst) Error!V {
        const a = p.get(i.a);
        if (i.b == none) return if (i.imm == 0) a else p.put(.{ .op = .add, .ty = .i32, .a = a, .imm = i.imm });
        return p.put(.{ .op = .lea, .ty = .i32, .a = a, .b = p.get(i.b), .scale = i.scale, .imm = i.imm });
    }
    fn load(p: *Split, i: *const Inst, off: i64) Error!V {
        return p.put(.{ .op = .load, .ty = .i32, .a = p.get(i.a), .b = p.get(i.b), .scale = i.scale, .imm = i.imm + off, .flags = i.flags });
    }
    fn inSlot(p: *Split, size: u32) Error!V {
        return p.put(.{ .op = .slot, .ty = .i32, .aux = try p.f.newSlot(size, @intCast(@ctz(size))) });
    }
    fn pack(p: *Split, x: Pair) Error!Inst {
        if (p.h.pack) return .{ .op = .pack, .ty = .f64, .from = .i32, .a = x.lo, .b = x.hi };
        const a = try p.inSlot(8);
        try p.write(a, 0, x);
        return .{ .op = .load, .ty = .f64, .a = a };
    }
    /// Where half `k` is in memory, 0 the lower one.
    fn half(p: *const Split, k: i64) i64 {
        return 4 * (if (p.f.big) 1 - k else k);
    }
    fn write(p: *Split, a: V, off: i64, x: Pair) Error!void {
        _ = try p.put(.{ .op = .store, .ty = .i32, .a = a, .c = x.lo, .imm = off + p.half(0) });
        _ = try p.put(.{ .op = .store, .ty = .i32, .a = a, .c = x.hi, .imm = off + p.half(1) });
    }
    fn read(p: *Split, a: V, off: i64) Error!Pair {
        return .{
            .lo = try p.put(.{ .op = .load, .ty = .i32, .a = a, .imm = off + p.half(0) }),
            .hi = try p.put(.{ .op = .load, .ty = .i32, .a = a, .imm = off + p.half(1) }),
        };
    }
    /// `v` does what `i` says from now on.
    fn turn(p: *Split, v: V, i: Inst) void {
        const o = &p.f.insts[v];
        const block, const prev, const next, const loc = .{ o.block, o.prev, o.next, o.loc };
        o.* = i;
        o.block = block;
        o.prev = prev;
        o.next = next;
        o.loc = loc;
    }

    fn one(p: *Split, v: V) Error!void {
        const f = p.f;
        const i = f.insts[v];
        p.at = v;
        const ty = i.ty;
        const wide = ty == .i64;
        switch (i.op) {
            .iconst => if (wide) return p.set(v, try p.number(i.imm)),
            .param => if (wide) return p.set(v, .{
                .lo = try p.put(.{ .op = .param, .ty = .i32, .aux = if (f.big) try upper(i.aux) else i.aux }),
                .hi = try p.put(.{ .op = .param, .ty = .i32, .aux = if (f.big) i.aux else try upper(i.aux) }),
            }),
            // An address counted in 64 bits.
            .sym, .slot, .frame => if (wide) {
                var x = i;
                x.ty = .i32;
                return p.set(v, .{ .lo = try p.put(x), .hi = try p.con(0) });
            },
            .lea => if (wide) {
                var r = try p.pair(i.a);
                if (i.b != none) {
                    const by_scale: Inst = .{ .op = .shl, .ty = .i64, .imm = i.scale };
                    r = try p.add(r, try p.shift(.shl, try p.pair(i.b), &by_scale));
                }
                return p.set(v, try p.add(r, try p.number(i.imm)));
            },
            .add => if (wide) return p.set(v, try p.add(try p.pair(i.a), try p.right(&i))),
            .sub => if (wide) return p.set(v, try p.sub(try p.pair(i.a), try p.right(&i))),
            .neg => if (wide) return p.set(v, try p.sub(try p.number(0), try p.pair(i.a))),
            .@"and", .@"or", .xor => if (wide) return p.set(v, try p.each(i.op, try p.pair(i.a), try p.right(&i))),
            .not => if (wide) {
                const a = try p.pair(i.a);
                return p.set(v, .{ .lo = try p.unary(.not, a.lo), .hi = try p.unary(.not, a.hi) });
            },
            .mul => if (wide) return p.set(v, try p.mul(try p.pair(i.a), try p.right(&i))),
            .mulhu, .mulhs => if (wide) return p.set(v, try p.mulHigh(try p.pair(i.a), try p.right(&i), i.op == .mulhs)),
            .shl, .shr, .sar => if (wide) return p.set(v, try p.shift(i.op, try p.pair(i.a), &i)),
            .udiv, .urem, .sdiv, .srem => if (wide) {
                const a = try p.pair(i.a);
                const b = try p.right(&i);
                if (p.is(a.hi, 0) and p.is(b.hi, 0)) {
                    // Neither has a sign either.
                    const op: ir.Op = if (i.op == .udiv or i.op == .sdiv) .udiv else .urem;
                    return p.set(v, .{ .lo = try p.put(.{ .op = op, .ty = .i32, .a = a.lo, .b = b.lo }), .hi = try p.con(0) });
                }
                return p.set(v, try p.helper(switch (i.op) {
                    .udiv => &p.h.udiv,
                    .sdiv => &p.h.sdiv,
                    .urem => &p.h.urem,
                    else => &p.h.srem,
                }, &.{ a.lo, a.hi, b.lo, b.hi }));
            },
            .clz, .ctz => if (wide) {
                const a = try p.pair(i.a);
                const first = if (i.op == .clz) a.hi else a.lo;
                const second = if (i.op == .clz) a.lo else a.hi;
                const x = try p.unary(i.op, first);
                const y = try p.by(.add, try p.unary(i.op, second), 32);
                const lo = try p.choose(try p.compare(.ne, first, try p.con(0)), x, y);
                return p.set(v, .{ .lo = lo, .hi = try p.con(0) });
            },
            .popcnt => if (wide) {
                const a = try p.pair(i.a);
                const lo = try p.two(.add, try p.unary(.popcnt, a.lo), try p.unary(.popcnt, a.hi));
                return p.set(v, .{ .lo = lo, .hi = try p.con(0) });
            },
            .bswap => if (wide) {
                const a = try p.pair(i.a);
                return p.set(v, .{ .lo = try p.unary(.bswap, a.hi), .hi = try p.unary(.bswap, a.lo) });
            },
            .icmp => if (wide) return p.order(v, &i),
            .select => if (wide) {
                const b = try p.pair(i.b);
                const c = try p.pair(i.c);
                const cond = p.get(i.a);
                return p.set(v, .{ .lo = try p.choose(cond, b.lo, c.lo), .hi = try p.choose(cond, b.hi, c.hi) });
            },
            .zext, .sext => if (wide) {
                const a = p.get(i.a);
                const lo = if (i.from == .i32) a else try p.put(.{ .op = i.op, .ty = .i32, .from = i.from, .a = a });
                return p.set(v, .{ .lo = lo, .hi = if (i.op == .zext) try p.con(0) else try p.by(.sar, lo, 31) });
            },
            .copy => if (wide) return p.set(v, try p.pair(i.a)),
            .trunc => if (i.from == .i64) {
                if (ty == .i32) {
                    p.fwd[v] = p.get(i.a);
                    return f.remove(v);
                }
                f.insts[v].from = .i32;
            },
            .bitcast => {
                if (wide and i.from == .f64) {
                    const a = p.get(i.a);
                    if (p.h.pack) return p.set(v, .{
                        .lo = try p.put(.{ .op = .unpack, .ty = .i32, .from = .f64, .a = a, .imm = 0 }),
                        .hi = try p.put(.{ .op = .unpack, .ty = .i32, .from = .f64, .a = a, .imm = 1 }),
                    });
                    const at = try p.inSlot(8);
                    _ = try p.put(.{ .op = .store, .ty = .f64, .a = at, .c = a });
                    return p.set(v, try p.read(at, 0));
                }
                if (i.from == .i64) {
                    if (ty != .f64) return error.Unsupported;
                    return p.turn(v, try p.pack(try p.pair(i.a)));
                }
            },
            .sitofp => if (i.from == .i64) return p.float(v, try p.pair(i.a)),
            .fptosi => if (wide) return p.set(v, try p.helper(if (i.from == .f32) &p.h.from_f32 else &p.h.from_f64, &.{p.get(i.a)})),
            .splat => if (i.from == .i64) {
                const at = try p.inSlot(ty.size());
                const x = try p.pair(i.a);
                for (0..ty.lanes()) |k| try p.write(at, @intCast(8 * k), x);
                return p.turn(v, .{ .op = .load, .ty = ty, .a = at });
            },
            .extract => if (wide) {
                const at = try p.inSlot(i.from.size());
                _ = try p.put(.{ .op = .store, .ty = i.from, .a = at, .c = p.get(i.a) });
                return p.set(v, try p.read(at, 8 * i.imm));
            },
            .load => if (wide) {
                if (i.flags.ordered) return p.set(v, try p.helper(&p.h.load, &.{ try p.address(&i), try p.con(seq_cst) }));
                const lo = try p.load(&i, p.half(0));
                return p.set(v, .{ .lo = lo, .hi = try p.load(&i, p.half(1)) });
            },
            .store => if (wide) {
                const c = try p.pair(i.c);
                if (i.flags.ordered) {
                    _ = try p.helper(&p.h.store, &.{ try p.address(&i), c.lo, c.hi, try p.con(seq_cst) });
                } else for ([_]V{ c.lo, c.hi }, 0..) |x, k| {
                    _ = try p.put(.{ .op = .store, .ty = .i32, .a = p.get(i.a), .b = p.get(i.b), .c = x, .scale = i.scale, .imm = i.imm + p.half(@intCast(k)), .flags = i.flags });
                }
                return f.remove(v);
            },
            .swap, .fetchadd => if (wide) {
                const c = try p.pair(i.c);
                return p.set(v, try p.helper(if (i.op == .swap) &p.h.swap else &p.h.fetchadd, &.{ p.get(i.a), c.lo, c.hi, try p.con(seq_cst) }));
            },
            .cas => if (wide) {
                const at = try p.inSlot(8);
                try p.write(at, 0, try p.pair(i.c));
                const new = try p.pair(i.b);
                _ = try p.helper(&p.h.cas, &.{ p.get(i.a), at, new.lo, new.hi, try p.con(seq_cst), try p.con(seq_cst) });
                // Either it was as expected, or the function has written what it found.
                return p.set(v, try p.read(at, 0));
            },
            .call => return p.call(v),
            .callres => {
                if (wide) return error.Unsupported;
            },
            .ret => {
                const old = f.rets(v);
                var n: u32 = 0;
                for (0..old.len / 2) |k| n += @intFromBool(p.hi[old[2 * k]] != none);
                if (n != 0) {
                    const at = try f.newExtra(1 + @as(u32, @intCast(old.len)) + 2 * n);
                    f.extra[at] = @as(u32, @intCast(old.len / 2)) + n;
                    // A jump to another function has arguments there, not results.
                    try p.pairs(old, f.extra[at + 1 ..], if (i.imm == 0) p.h.ret_hi else none);
                    f.insts[v].aux = at;
                    return;
                }
            },
            else => {},
        }
        if (f.typeOf(v) == .i64) return error.Unsupported;
        var k: u32 = 0;
        while (f.operand(v, k)) |x| : (k += 1) x.* = p.get(x.*);
    }

    /// (value, location) pairs, those of 64-bit integers as two. `ret_hi`: the upper half of
    /// what is in the first general register.
    fn pairs(p: *const Split, old: []const u32, new: []u32, ret_hi: u32) Error!void {
        var n: usize = 0;
        for (0..old.len / 2) |k| {
            const x = old[2 * k];
            const loc = old[2 * k + 1];
            new[n] = p.get(x);
            new[n + 1] = loc;
            n += 2;
            if (p.hi[x] == none) continue;
            new[n] = p.hi[x];
            new[n + 1] = if (ret_hi != none and loc == Loc.gp(0)) ret_hi else try upper(loc);
            if (p.f.big) std.mem.swap(u32, &new[n - 1], &new[n + 1]);
            n += 2;
        }
    }
    fn call(p: *Split, v: V) Error!void {
        const f = p.f;
        const i = &f.insts[v];
        i.a = p.get(i.a);
        const old = f.args(v);
        var n: u32 = 0;
        for (0..old.len / 2) |k| n += @intFromBool(p.hi[old[2 * k]] != none);
        const at = try f.newExtra(ir.Call.words + @as(u32, @intCast(old.len)) + 2 * n);
        @memcpy(f.extra[at..][0..ir.Call.words], f.extra[i.info..][0..ir.Call.words]);
        try p.pairs(old, f.extra[at + ir.Call.words ..], none);
        i.info = at;
        const c = f.call(v);
        c.nargs += n;
        if (i.next != none and f.insts[i.next].op == .callres) return p.results(v);
        if (i.ty != .i64) return;
        if (c.ret[0] == none) return error.Unsupported;
        if (c.ret[1] == none) {
            c.ret[1] = try upper(c.ret[0]);
            if (f.big) std.mem.swap(u32, &c.ret[0], &c.ret[1]);
        }
        i.ty = .i32;
        const hi = try f.make(.{ .op = .callres, .ty = .i32, .a = v, .loc = i.loc });
        f.linkAfter(v, hi);
        p.lo[v] = v;
        p.hi[v] = hi;
    }

    /// A call with several results: those of 64 bits are two each, and the ones behind move on.
    fn results(p: *Split, v: V) Error!void {
        const f = p.f;
        const most = ir.Call.max_results;
        var old: [most]V = @splat(none);
        old[0] = v;
        var wide = f.insts[v].ty == .i64;
        var x = f.insts[v].next;
        while (x != none and f.insts[x].op == .callres) : (x = f.insts[x].next) {
            old[@intCast(f.insts[x].imm + 1)] = x;
            wide = wide or f.insts[x].ty == .i64;
        }
        if (!wide) return;
        const c = f.call(v);
        var places: [most]u32 = @splat(none);
        var n: usize = 0;
        for (old, 0..) |r, k| {
            const loc = c.place(k);
            if (loc == none) break;
            if (n == most) return error.Unsupported;
            places[n] = loc;
            if (r != none and k != 0) f.insts[r].imm = @intCast(n - 1);
            n += 1;
            if (r == none or f.insts[r].ty != .i64) continue;
            if (n == most) return error.Unsupported;
            places[n] = try upper(loc);
            if (f.big) std.mem.swap(u32, &places[n - 1], &places[n]);
            f.insts[r].ty = .i32;
            const hi = try f.make(.{ .op = .callres, .ty = .i32, .a = v, .imm = @intCast(n - 1), .loc = f.insts[v].loc });
            f.linkAfter(r, hi);
            p.lo[r] = r;
            p.hi[r] = hi;
            n += 1;
        }
        c.ret = places[0..2].*;
        c.more = places[2..].*;
    }

    fn order(p: *Split, v: V, i: *const Inst) Error!void {
        var a = try p.pair(i.a);
        var b = try p.right(i);
        var cc = i.cc;
        if (cc == .eq or cc == .ne) {
            const x = try p.two(.@"or", try p.two(.xor, a.lo, b.lo), try p.two(.xor, a.hi, b.hi));
            return p.turn(v, .{ .op = .icmp, .ty = .i32, .cc = cc, .a = x, .imm = 0 });
        }
        if (cc == .sgt or cc == .sle or cc == .ugt or cc == .ule) {
            std.mem.swap(Pair, &a, &b);
            cc = cc.swap();
        }
        if (!cc.isSigned() and p.is(a.hi, 0) and p.is(b.hi, 0)) {
            return p.turn(v, p.comparison(cc, a.lo, b.lo));
        }
        const c = try p.less(a.lo, b.lo);
        if (c == none) return p.turn(v, p.comparison(cc, a.hi, b.hi));
        if (p.is(c, 1)) {
            // One less to reach: a < b with a borrow is a <= b.
            const k: ir.Cc = switch (cc) {
                .slt => .sle,
                .sge => .sgt,
                .ult => .ule,
                else => .ugt,
            };
            return p.turn(v, p.comparison(k, a.hi, b.hi));
        }
        const k = p.f.constOf(b.hi);
        p.turn(v, .{ .op = .icmpc, .ty = .i8, .from = .i32, .cc = cc, .a = a.hi, .b = if (k == null) b.hi else none, .c = c, .imm = k orelse 0 });
    }

    /// From a 64-bit integer with sign, rounded once.
    fn float(p: *Split, v: V, a0: Pair) Error!void {
        const ty = p.f.insts[v].ty;
        if (ty != .f32 and ty != .f64) return error.Unsupported;
        var a = a0;
        if (p.isSigned(a)) return p.turn(v, .{ .op = .sitofp, .ty = ty, .from = .i32, .a = a.lo });
        if (ty == .f32) {
            // By way of an f64, which would round first. Past 2^53 the last 11 bits only say
            // whether there is something under the bits an f32 keeps: bit 11 can say that too.
            const some = try p.by(.@"and", try p.by(.add, try p.by(.@"and", a.lo, 0x7ff), 0x7ff), 0x800);
            const sticky = try p.two(.@"or", try p.by(.@"and", a.lo, ~@as(i64, 0x7ff)), some);
            const small = try p.compare(.ult, try p.by(.add, a.hi, 1 << 21), try p.con(1 << 22));
            a.lo = try p.choose(small, a.lo, sticky);
        }
        // hi * 2^32 + lo, both exact; lo without a sign.
        const hi = try p.put(.{ .op = .sitofp, .ty = .f64, .from = .i32, .a = a.hi });
        const two32 = try p.put(.{ .op = .iconst, .ty = .f64, .imm = 0x41f0000000000000 });
        const x = try p.put(.{ .op = .fmul, .ty = .f64, .a = hi, .b = two32 });
        const lo = try p.put(.{ .op = .sitofp, .ty = .f64, .from = .i32, .a = try p.by(.xor, a.lo, -0x8000_0000) });
        const two31 = try p.put(.{ .op = .iconst, .ty = .f64, .imm = 0x41e0000000000000 });
        const y = try p.put(.{ .op = .fadd, .ty = .f64, .a = lo, .b = two31 });
        if (ty == .f64) return p.turn(v, .{ .op = .fadd, .ty = .f64, .a = x, .b = y });
        const sum = try p.put(.{ .op = .fadd, .ty = .f64, .a = x, .b = y });
        p.turn(v, .{ .op = .fptrunc, .ty = .f32, .from = .f64, .a = sum });
    }
};

/// Where the upper half goes when the lower one is at `loc`.
pub fn upper(loc: u32) Error!u32 {
    const l: Loc = @bitCast(loc);
    return switch (l.kind) {
        .gp => Loc.gp(l.n + 1),
        .stack => Loc.stack(l.n + 4),
        .sse => error.Unsupported,
    };
}

/// adc, sbb and icmpc in ordinary operations, for a selection without them.
pub fn simple(f: *Func, s: *Scratch) Error!void {
    _ = s;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = f.insts[v];
            const j = switch (i.op) {
                .adc, .sbb => blk: {
                    const op: ir.Op = if (i.op == .adc) .add else .sub;
                    const x = try f.before(v, .{ .op = op, .ty = .i32, .a = i.a, .b = i.b, .imm = i.imm });
                    const c = try f.before(v, .{ .op = .zext, .ty = .i32, .from = .i8, .a = i.c });
                    break :blk Inst{ .op = op, .ty = .i32, .a = x, .b = c };
                },
                .icmpc => blk: {
                    // Equal upper halves leave it to the lower ones.
                    const e = try f.before(v, .{ .op = .icmp, .ty = .i32, .cc = .eq, .a = i.a, .b = i.b, .imm = i.imm });
                    const l = try f.before(v, .{ .op = .icmp, .ty = .i32, .cc = if (i.cc.isSigned()) .slt else .ult, .a = i.a, .b = i.b, .imm = i.imm });
                    var r: Inst = .{ .op = .select, .ty = .i8, .a = e, .b = i.c, .c = l };
                    if (i.cc == .sge or i.cc == .uge) {
                        const x = try f.before(v, r);
                        r = .{ .op = .xor, .ty = .i8, .a = x, .imm = 1 };
                    }
                    break :blk r;
                },
                else => continue,
            };
            const o = &f.insts[v];
            o.op = j.op;
            o.ty = j.ty;
            o.cc = .eq;
            o.from = .void;
            o.a = j.a;
            o.b = j.b;
            o.c = j.c;
            o.imm = j.imm;
        }
    }
}

test "halves of a sum stand together" {
    var mem: [1 << 16]u8 align(16) = undefined;
    var s: Scratch = .{ .mem = &mem };
    var f: Func = try .init(&s, .{ .insts = 100, .blocks = 4, .extra = 60, .slots = 4 });
    f.ptr = .i32;
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = Loc.gp(0) });
    const y = try f.append(b, .{ .op = .param, .ty = .i64, .aux = Loc.stack(8) });
    const z = try f.append(b, .{ .op = .add, .ty = .i64, .a = x, .b = y });
    const at = try f.newExtra(3);
    f.extra[at..][0..3].* = .{ 1, z, Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = at });
    try @import("cfg.sig").analyze(&f, &s);
    try run(&f, &s);
    const want = [_]ir.Op{ .param, .param, .param, .param, .add, .icmp, .adc, .ret };
    const where = [_]u32{ Loc.gp(0), Loc.gp(1), Loc.stack(8), Loc.stack(12) };
    var v = f.blocks[b].first;
    for (want, 0..) |op, k| {
        try std.testing.expectEqual(op, f.insts[v].op);
        if (k < where.len) try std.testing.expectEqual(where[k], f.insts[v].aux);
        if (op == .ret) {
            try std.testing.expectEqual(@as(usize, 4), f.rets(v).len);
            try std.testing.expectEqual(Loc.gp(1), f.rets(v)[3]);
        }
        v = f.insts[v].next;
    }
    try std.testing.expectEqual(none, v);
    try std.testing.expectError(error.Unsupported, upper(Loc.sse(0)));
}

test "a call gives back several numbers of 64 bits" {
    for ([_]bool{ false, true }) |big| {
        var mem: [1 << 16]u8 align(16) = undefined;
        var s: Scratch = .{ .mem = &mem };
        var f: Func = try .init(&s, .{ .insts = 100, .blocks = 4, .extra = 100, .slots = 4 });
        f.ptr = .i32;
        f.big = big;
        const b = try f.newBlock();
        const at = try f.newExtra(ir.Call.words);
        const v = try f.append(b, .{ .op = .call, .ty = .i64, .aux = 0, .info = at });
        f.call(v).* = .{ .gp_clobber = 0xff, .sse_clobber = 0, .ret = .{ Loc.gp(0), Loc.gp(2) }, .stack_size = 0, .noreturn_ = 0, .nargs = 0 };
        f.call(v).more[0] = Loc.gp(3);
        const x = try f.append(b, .{ .op = .callres, .ty = .i32, .a = v, .imm = 0 });
        const y = try f.append(b, .{ .op = .callres, .ty = .i64, .a = v, .imm = 1 });
        const out = try f.newExtra(7);
        f.extra[out..][0..7].* = .{ 3, v, Loc.gp(0), x, Loc.gp(2), y, Loc.gp(3) };
        _ = try f.append(b, .{ .op = .ret, .aux = out });
        try @import("cfg.sig").analyze(&f, &s);
        try run(&f, &s);
        // Each half is still where the callee has it: 0 to 4, in the order of memory.
        const c = f.call(v);
        var where: [5]V = undefined;
        for (0..5) |k| where[@as(Loc, @bitCast(c.place(k))).n] = if (k == 0) v else blk: {
            var i = f.insts[v].next;
            while (f.insts[i].op == .callres and f.insts[i].imm != k - 1) i = f.insts[i].next;
            try std.testing.expectEqual(ir.Op.callres, f.insts[i].op);
            try std.testing.expectEqual(ir.Ty.i32, f.insts[i].ty);
            break :blk i;
        };
        try std.testing.expectEqual(none, c.place(5));
        const r = f.rets(f.term(b));
        try std.testing.expectEqual(@as(usize, 10), r.len);
        for (0..5) |k| try std.testing.expectEqual(where[@as(Loc, @bitCast(r[2 * k + 1])).n], r[2 * k]);
    }
}
