//! Counters of 32 bits that serve as an index of 64: C's `for (int i = 0; i < n; i += 1) x[i]`.
//! The counter gets 64 bits, so that no round has to extend it, and the loop has the form that
//! `vector.run` and the addressing modes want. Whoever wants 32 bits takes the lower half.
//!
//! That is right only when the counter never leaves the range of 32 bits. A signed one says so
//! itself (`nsw`); one without a sign does when it goes up by 1 from a constant, and the way back
//! is taken only below some limit.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// Per loop.
const max_counters = 4;

const Counter = struct {
    phi: V,
    /// The next value: the phi and a constant.
    next: V,
    signed: bool,
    /// Those of 64 bits.
    wide: V = none,
    wide_next: V = none,
    /// Whether anybody extends it.
    wanted: bool = false,

    fn extension(c: *const Counter) ir.Op {
        return if (c.signed) .sext else .zext;
    }
};

/// Needs cfg.analyze and leaves it right. Leaves work for `simplify.run`.
pub fn run(f: *Func, s: *Scratch) Error!bool {
    _ = s;
    if (f.ptr != .i64) return false;
    var any = false;
    for (0..f.nr) |hk| {
        const h = f.rpo[hk];
        if (f.blocks[h].header != h or h == 0 or f.blocks[h].npreds != 2) continue;
        const in: usize = if (f.dominates(h, f.preds(h)[0])) 1 else 0;
        const pre = f.preds(h)[in];
        const last = f.preds(h)[1 - in];
        if (f.dominates(h, pre) or !f.dominates(h, last)) continue;
        if (f.insts[f.term(pre)].op == .invoke or f.insts[f.term(last)].op == .invoke) continue;
        var list: [max_counters]Counter = undefined;
        var n: usize = 0;
        var v = f.blocks[h].first;
        while (v != none and f.insts[v].op == .phi and n < max_counters) : (v = f.insts[v].next) {
            if (f.insts[v].ty != .i32) continue;
            const y = f.inputs(v)[1 - in];
            const d = &f.insts[y];
            if (d.op != .add or d.a != v or d.b != none or !cfg.inLoop(f, h, d.block)) continue;
            const signed = d.flags.nsw;
            if (!signed and !below(f, h, last, y, f.inputs(v)[in], d.imm)) continue;
            list[n] = .{ .phi = v, .next = y, .signed = signed };
            n += 1;
        }
        if (n == 0) continue;
        var wanted = false;
        for (f.rpo[hk..f.nr]) |b| {
            if (!cfg.inLoop(f, h, b)) continue;
            v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                if ((i.op != .sext and i.op != .zext) or i.from != .i32 or i.ty != .i64) continue;
                const c = of(f, list[0..n], i.a, i.op) orelse continue;
                c.c.wanted = true;
                wanted = true;
            }
        }
        if (!wanted) continue;
        for (list[0..n]) |*c| if (c.wanted) try lengthen(f, h, in, c);
        for (f.rpo[hk..f.nr]) |b| {
            if (!cfg.inLoop(f, h, b)) continue;
            v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) try use(f, h, pre, list[0..n], v);
        }
        any = true;
    }
    return any;
}

/// The next value `y` of a counter that starts at `x` stays in range: up by 1, and back only
/// while `y` is below something.
fn below(f: *const Func, h: B, last: B, y: V, x: V, by: i64) bool {
    if (by != 1) return false;
    const from = f.constOf(x) orelse return false;
    if (ir.signExtend(from, 32) == -1) return false;
    const t = &f.insts[f.term(last)];
    if (t.op != .cbr or f.blocks[last].succ[0] == f.blocks[last].succ[1]) return false;
    const c = &f.insts[t.a];
    if (c.op != .icmp or c.ty != .i32) return false;
    var cc = c.cc;
    if (f.blocks[last].succ[0] != h) cc = cc.invert();
    if (c.a == y) return cc == .ult;
    return c.b == y and cc == .ugt;
}

const Found = struct { c: *Counter, plus: i64, next: bool };
/// `x` extended by `op` is a counter of 64 bits, and perhaps a constant.
fn of(f: *const Func, list: []Counter, x: V, op: ir.Op) ?Found {
    for (list) |*c| {
        if (c.extension() != op) continue;
        if (x == c.phi) return .{ .c = c, .plus = 0, .next = false };
        if (x == c.next) return .{ .c = c, .plus = 0, .next = true };
        const d = &f.insts[x];
        // The sum of a signed counter and a constant does not leave the range either.
        if (c.signed and d.op == .add and d.a == c.phi and d.b == none and d.flags.nsw) return .{ .c = c, .plus = d.imm, .next = false };
    }
    return null;
}

/// Makes the counter of 64 bits; the old values become its lower half.
fn lengthen(f: *Func, h: B, in: usize, c: *Counter) Error!void {
    const pre = f.preds(h)[in];
    const x = f.inputs(c.phi)[in];
    const at = try f.newExtra(2);
    const first = if (f.constOf(x)) |k|
        try f.iconst(f.term(pre), .i64, if (c.signed) ir.signExtend(k, 32) else ir.zeroExtend(k, 32))
    else
        try f.before(f.term(pre), .{ .op = c.extension(), .ty = .i64, .from = .i32, .a = x });
    const old = f.insts[c.phi];
    c.wide = try f.make(.{ .op = .phi, .ty = .i64, .aux = at, .loc = old.loc });
    f.linkFirst(h, c.wide);
    c.wide_next = try f.before(c.next, .{ .op = .add, .ty = .i64, .a = c.wide, .imm = f.insts[c.next].imm, .flags = .{ .nsw = true } });
    f.extra[at + in] = first;
    f.extra[at + 1 - in] = c.wide_next;
    // The first one that is no phi comes behind it.
    f.unlink(c.phi);
    var v = f.blocks[h].first;
    while (f.insts[v].op == .phi) v = f.insts[v].next;
    f.insts[c.phi] = .{ .op = .trunc, .ty = .i32, .from = .i64, .a = c.wide, .loc = old.loc };
    f.linkBefore(v, c.phi);
    const d = &f.insts[c.next];
    d.op = .trunc;
    d.from = .i64;
    d.a = c.wide_next;
    d.b = none;
    d.imm = 0;
    d.flags = .{};
}

/// An extension of a counter is the one of 64 bits, and a comparison with something fixed is
/// done there.
fn use(f: *Func, h: B, pre: B, list: []Counter, v: V) Error!void {
    const i = &f.insts[v];
    switch (i.op) {
        .sext, .zext => {
            if (i.from != .i32 or i.ty != .i64) return;
            const c = of(f, list, i.a, i.op) orelse return;
            if (c.c.wide == none) return;
            // An addition of 0 is taken away later.
            i.op = .add;
            i.from = .void;
            i.a = if (c.next) c.c.wide_next else c.c.wide;
            i.b = none;
            i.imm = c.plus;
            i.flags = .{ .nsw = true };
        },
        .icmp => {
            if (i.ty != .i32) return;
            for (list) |*c| {
                if (c.wide == none) continue;
                if (i.b != none and (i.b == c.phi or i.b == c.next) and i.a != c.phi and i.a != c.next) {
                    std.mem.swap(V, &i.a, &i.b);
                    i.cc = i.cc.swap();
                }
                if (i.a != c.phi and i.a != c.next) continue;
                if (i.cc != .eq and i.cc != .ne and i.cc.isSigned() != c.signed) return;
                if (i.b == none or f.constOf(i.b) != null) {
                    const x = if (i.b == none) i.imm else f.constOf(i.b).?;
                    const y = if (c.signed) ir.signExtend(x, 32) else ir.zeroExtend(x, 32);
                    i.b = try f.iconst(v, .i64, y);
                    i.imm = 0;
                } else {
                    if (cfg.inLoop(f, h, f.insts[i.b].block)) return;
                    i.b = try f.before(f.term(pre), .{ .op = c.extension(), .ty = .i64, .from = .i32, .a = i.b });
                }
                i.a = if (i.a == c.next) c.wide_next else c.wide;
                i.ty = .i64;
                return;
            }
        },
        else => {},
    }
}
