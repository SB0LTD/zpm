//! Two small numbers that were put into one register, as functions return an error and a value, and
//! that are taken out again after ways met: each gets a phi of its own. What was put in is then seen
//! where it is asked for, and the packing goes away.

const std = @import("std");
const ir = @import("ir.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;

const Slice = struct {
    /// Only its bits below `cut` are used, and those from there up; 0: nobody said.
    cut: u8 = 0,
    bad: bool = false,
    lo: V = none,
    hi: V = none,
};

/// Needs cfg.analyze, and leaves it right. Returns whether there were any.
pub fn run(f: *Func, s: *Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    const n = f.n;
    var any = false;
    for (f.rpo[0..f.nr]) |b| {
        const v = f.blocks[b].first;
        if (v != none and f.insts[v].op == .phi) any = true;
    }
    if (!any) return false;
    const x = try s.fill(Slice, n, .{});
    // By those who use it.
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* == none or f.insts[p.*].op != .phi) continue;
                const y = &x[p.*];
                switch (i.op) {
                    .phi => {},
                    .trunc => if (i.ty.size() > 4) {
                        y.bad = true;
                    },
                    .shr => if (k != 0 or i.b != none or (y.cut != 0 and y.cut != i.imm) or (i.imm != 8 and i.imm != 16 and i.imm != 32)) {
                        y.bad = true;
                    } else {
                        y.cut = @intCast(i.imm);
                    },
                    else => y.bad = true,
                }
            }
        }
    }
    for (f.rpo[0..f.nr]) |b| {
        var hard: u32 = 0;
        for (f.preds(b)) |p| if (f.insts[f.term(p)].op == .invoke) {
            hard = 2;
        };
        var v = f.blocks[b].first;
        while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
            if (!f.insts[v].ty.isInt()) x[v].bad = true;
            var n_hard = hard;
            for (f.inputs(v)) |y| switch (f.insts[y].op) {
                .iconst, .@"or", .shl, .zext, .phi, .select => {},
                else => n_hard += 1,
            };
            if (n_hard > 1) x[v].bad = true;
        }
    }
    // A phi that another one names has the same halves.
    var changed = true;
    while (changed) {
        changed = false;
        for (f.rpo[0..f.nr]) |b| {
            var v = f.blocks[b].first;
            while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
                for (f.inputs(v)) |y| {
                    if (f.insts[y].op != .phi) continue;
                    const p = &x[v];
                    const q = &x[y];
                    if (p.bad and q.bad) continue;
                    if (p.bad or q.bad or (p.cut != 0 and q.cut != 0 and p.cut != q.cut) or f.insts[v].ty != f.insts[y].ty) {
                        // What is taken apart may not go into one that is not; the other way is
                        // worth nothing.
                        p.bad = true;
                        q.bad = true;
                        changed = true;
                    } else if (p.cut != q.cut) {
                        p.cut = @max(p.cut, q.cut);
                        q.cut = p.cut;
                        changed = true;
                    }
                }
            }
        }
    }
    // Nothing that is asked for may lie on both sides.
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .trunc and f.insts[i.a].op == .phi and i.ty.bits() > x[i.a].cut) x[i.a].bad = true;
        }
    }
    changed = true;
    while (changed) {
        changed = false;
        for (f.rpo[0..f.nr]) |b| {
            var v = f.blocks[b].first;
            while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) for (f.inputs(v)) |y| {
                if (f.insts[y].op == .phi and x[v].bad != x[y].bad) {
                    x[v].bad = true;
                    x[y].bad = true;
                    changed = true;
                }
            };
        }
    }
    any = false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
            if (v >= n or x[v].bad or x[v].cut == 0 or x[v].cut >= f.insts[v].ty.bits()) continue;
            const k = f.blocks[b].npreds;
            const i = f.insts[v];
            x[v].lo = try f.make(.{ .op = .phi, .ty = ir.Ty.int(x[v].cut / 8), .aux = try f.newExtra(k), .loc = i.loc });
            x[v].hi = try f.make(.{ .op = .phi, .ty = i.ty, .aux = try f.newExtra(k), .loc = i.loc });
            any = true;
        }
    }
    if (!any) return false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
            if (v >= n or x[v].lo == none) continue;
            const y = x[v];
            const ty = f.insts[v].ty;
            f.linkFirst(b, y.lo);
            f.linkFirst(b, y.hi);
            for (f.preds(b), 0..) |p, k| {
                const in = f.inputs(v)[k];
                if (f.insts[in].op == .phi) {
                    f.inputs(y.lo)[k] = x[in].lo;
                    f.inputs(y.hi)[k] = x[in].hi;
                    continue;
                }
                const t = f.term(p);
                f.inputs(y.lo)[k] = try f.before(t, .{ .op = .trunc, .ty = f.insts[y.lo].ty, .from = ty, .a = in });
                f.inputs(y.hi)[k] = try f.before(t, .{ .op = .shr, .ty = ty, .a = in, .imm = y.cut });
            }
        }
    }
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .phi or i.a == none or i.a >= n or x[i.a].lo == none) continue;
            const y = x[i.a];
            if (i.op == .shr) {
                i.* = .{ .op = .copy, .ty = i.ty, .a = y.hi, .loc = i.loc, .block = b, .prev = i.prev, .next = i.next };
            } else {
                i.a = y.lo;
                i.from = f.insts[y.lo].ty;
                if (i.ty == i.from) {
                    i.op = .copy;
                    i.from = .void;
                }
            }
        }
    }
    return true;
}
