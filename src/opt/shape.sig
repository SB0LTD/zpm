//! What stands between a loop and `vector.run`: the forms that C's rules give to simple things.
//! Only loops of one block are looked at, and what changes is as good for one element at a time.
//!
//!     s = c ? s + x : s          s + (c ? x : 0), a sum like others
//!     (u8)((int)a + (int)b)      a + b in 8 bits: nobody sees the upper ones
//!     (int)a > 5, a of 8 bits    a > 5 in 8 bits

const std = @import("std");
const ir = @import("ir.sig");
const simplify = @import("simplify.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// Operations behind one truncation.
const max_nodes = 16;
/// Truncations and comparisons changed per loop.
const max_changes = 32;

/// Needs cfg.analyze and leaves it right. `narrow`: vectors of elements under 32 bits are of use.
pub fn run(f: *Func, s: *Scratch, narrow: bool) Error!bool {
    var any = false;
    for (f.rpo[0..f.nr]) |b| {
        const blk = &f.blocks[b];
        if (b == 0 or blk.npreds != 2 or (blk.succ[0] != b and blk.succ[1] != b)) continue;
        const back: usize = if (f.preds(b)[0] == b) 0 else 1;
        if (f.preds(b)[back] != b or f.preds(b)[1 - back] == b) continue;
        // Like `vector.run`: a function near its capacity stays as it is.
        if (f.insts.len - f.n < 2000) return any;
        var v = blk.first;
        while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
            if (try sum(f, b, v, f.inputs(v)[back])) any = true;
        }
        var left: u32 = max_changes;
        while (v != none and left > 0) : (v = f.insts[v].next) {
            const did = switch (f.insts[v].op) {
                .icmp => compare(f, v),
                .trunc => narrow and try shorten(f, b, v),
                else => false,
            };
            if (did) {
                any = true;
                left -= 1;
            }
        }
    }
    if (any) _ = try simplify.dce(f, s);
    return any;
}

/// `r`, the next value of the sum `p`, is chosen: choose what is added instead.
fn sum(f: *Func, b: B, p: V, r: V) Error!bool {
    const i = &f.insts[r];
    if (i.op != .select or i.block != b or !i.ty.isInt() or i.ty.size() < 4) return false;
    const first = i.c == p; // the sum grows when the condition holds
    if (first == (i.b == p)) return false;
    const x = &f.insts[if (first) i.b else i.c];
    if (x.block != b or x.ty != i.ty or (x.op != .add and x.op != .@"or" and x.op != .xor)) return false;
    const op = x.op;
    const ty = i.ty;
    const cond = i.a;
    var y: V = undefined;
    if (x.b == none) {
        if (x.a != p) return false;
        y = try f.iconst(r, ty, x.imm);
    } else {
        if ((x.a == p) == (x.b == p)) return false;
        y = if (x.a == p) x.b else x.a;
    }
    const zero = try f.iconst(r, ty, 0);
    const s = try f.before(r, .{ .op = .select, .ty = ty, .a = cond, .b = if (first) y else zero, .c = if (first) zero else y });
    i.op = op;
    i.flags = .{};
    i.a = p;
    i.b = s;
    i.c = none;
    i.imm = 0;
    return true;
}

/// A comparison of extended values, or of one with a constant, is one of the values themselves.
fn compare(f: *Func, v: V) bool {
    const i = &f.insts[v];
    if (!i.ty.isInt()) return false;
    const x = f.insts[i.a];
    if (x.op != .zext and x.op != .sext) return false;
    const n = x.from.bits();
    if (n >= i.ty.bits() or x.ty != i.ty) return false;
    var imm: i64 = 0;
    var other: V = none;
    const c: ?i64 = if (i.b == none) i.imm else f.constOf(i.b);
    if (c) |c0| {
        const y = ir.signExtend(c0, i.ty.bits());
        const top = @as(i64, 1) << @intCast(n - 1);
        if (x.op == .zext) {
            if (y < 0 or y >= 2 * top) return false;
        } else {
            if (!i.cc.isSigned() and i.cc != .eq and i.cc != .ne) return false;
            if (y < -top or y >= top) return false;
        }
        imm = ir.signExtend(y, n);
    } else {
        const y = f.insts[i.b];
        if (y.op != x.op or y.from != x.from) return false;
        if (x.op == .sext and !i.cc.isSigned() and i.cc != .eq and i.cc != .ne) return false;
        other = y.a;
    }
    // Zeros above: neither side is below 0, and both orders are the same.
    if (x.op == .zext) i.cc = switch (i.cc) {
        .slt => .ult,
        .sle => .ule,
        .sgt => .ugt,
        .sge => .uge,
        else => |cc| cc,
    };
    i.ty = x.from;
    i.a = x.a;
    i.b = other;
    i.imm = imm;
    return true;
}

/// The operations behind the truncation `t` are done in its type.
fn shorten(f: *Func, b: B, t: V) Error!bool {
    const i = &f.insts[t];
    const ty = i.ty;
    if (ty != .i8 and ty != .i16) return false;
    if (f.insts[i.a].block != b or f.insts[i.a].op == .phi) return false;
    var left: u32 = max_nodes;
    if (!can(f, b, i.a, ty, &left)) return false;
    // Only what the check has seen is made, so that this ends.
    const x = try make(f, b, t, f.insts[t].a, ty);
    const j = &f.insts[t];
    // Itself again, without a copy: `or` with nothing.
    j.op = .@"or";
    j.flags = .{};
    j.from = .void;
    j.a = x;
    j.b = none;
    j.imm = 0;
    // Whoever used the truncation uses the value.
    var v = f.blocks[b].first;
    while (v != none) : (v = f.insts[v].next) {
        var k: u32 = 0;
        while (f.operand(v, k)) |p| : (k += 1) if (p.* == t and v != t) {
            p.* = x;
        };
    }
    return true;
}
fn can(f: *const Func, b: B, x: V, ty: Ty, left: *u32) bool {
    if (left.* == 0) return false;
    left.* -= 1;
    const i = &f.insts[x];
    if (i.block != b) return i.ty.isInt() and f.typeOf(x) == i.ty and f.insts[f.term(i.block)].op != .invoke;
    switch (i.op) {
        .iconst => return i.ty.isInt(),
        .zext, .sext => return i.from.size() <= ty.size(),
        .add, .sub, .@"and", .@"or", .xor => {},
        .mul => if (ty != .i16) return false,
        .shl => return i.b == none and ty == .i16 and i.imm >= 0 and i.imm < 16 and can(f, b, i.a, ty, left),
        .select => return can(f, b, i.b, ty, left) and can(f, b, i.c, ty, left),
        else => return false,
    }
    return i.ty.isInt() and can(f, b, i.a, ty, left) and (i.b == none or can(f, b, i.b, ty, left));
}
fn make(f: *Func, b: B, at: V, x: V, ty: Ty) Error!V {
    const i = f.insts[x];
    if (i.block != b) {
        if (i.op == .iconst) return f.iconst(at, ty, i.imm);
        // Behind it, in front of the loop.
        return f.before(f.term(i.block), .{ .op = .trunc, .ty = ty, .from = i.ty, .a = x });
    }
    switch (i.op) {
        .iconst => return f.iconst(at, ty, i.imm),
        .zext, .sext => {
            if (i.from == ty) return i.a;
            return f.before(at, .{ .op = i.op, .ty = ty, .from = i.from, .a = i.a });
        },
        .select => {
            const y = try make(f, b, at, i.b, ty);
            const z = try make(f, b, at, i.c, ty);
            return f.before(at, .{ .op = .select, .ty = ty, .a = i.a, .b = y, .c = z });
        },
        else => {
            const y = try make(f, b, at, i.a, ty);
            const z = if (i.b == none) none else try make(f, b, at, i.b, ty);
            const imm = if (i.b != none) 0 else if (i.op == .shl) i.imm else ir.signExtend(i.imm, ty.bits());
            return f.before(at, .{ .op = i.op, .ty = ty, .a = y, .b = z, .imm = imm });
        },
    }
}
