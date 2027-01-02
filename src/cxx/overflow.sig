//! @zpm/cxx: `__builtin_add_overflow`, `__builtin_sub_overflow` and `__builtin_mul_overflow`: the true
//! result of two integers of any types, stored in an integer of a third one, and whether it fits there.

const opt = @import("opt");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const features = @import("features.sig");
const parser = @import("parser.sig");
const constant = @import("constant.sig");
const convert_ = @import("convert.sig");
const checks = @import("check.sig");
const lower = @import("lower.sig");

const none = base.none;
const V = opt.ir.V;
const Type = types.Type;
const Tree = unit.Tree;
const Parser = parser.Parser;
const Runner = constant.Runner;
const Lower = lower.Lower;
const Builtin = features.Builtin;

fn operator(b: Builtin) lex.Kind {
    return switch (b) {
        .__builtin_add_overflow => .plus,
        .__builtin_sub_overflow => .minus,
        else => .star,
    };
}

fn isNumber(p: *const Parser, t: Type) bool {
    return p.u.types.isInteger(t) and p.u.types.kind(t) != .bool;
}

pub fn check(p: *Parser, x: *const Tree, b: Builtin, args: []const u32) base.Error!Tree {
    const t = &p.u.types;
    if (args.len != 3) return p.failAt(x.loc, "this built-in function has three arguments", none);
    var out: [3]u32 = undefined;
    for (args, &out) |a, *o| o.* = try convert_.rvalue(p, a);
    for (out[0..2]) |a| if (!isNumber(p, p.u.tree(a).ty)) return p.failAt(x.loc, "an integer is expected here", none);
    const to = p.u.tree(out[2]).ty;
    if (t.kind(to) != .pointer or !isNumber(p, t.pointee(to)) or t.cvOf(t.pointee(to)).is_const) return p.failAt(x.loc, "the address of an integer that can be changed is expected here", none);
    return checks.builtinCall(p, x, b, &out, .basic(.bool));
}

// ---- constants ----

/// The number that a constant of type `t` is.
fn whole(p: *const Parser, t: Type, n: i128) i512 {
    if (p.u.types.intBits(t) == 128 and !p.u.types.isSigned(t)) return @as(u128, @bitCast(n));
    return n;
}

pub fn value(r: *Runner, i: u32, t: *const Tree, b: Builtin) base.Error!constant.Value {
    const u = r.p.u;
    const args = u.list(t.b);
    const a = try r.eval(args[0]);
    const c = try r.eval(args[1]);
    const to = try r.eval(args[2]);
    if (a != .int or c != .int or to != .address) return r.fail(i, "this is no constant");
    const x = whole(r.p, u.tree(args[0]).ty, a.int);
    const y = whole(r.p, u.tree(args[1]).ty, c.int);
    const z = switch (operator(b)) {
        .plus => x + y,
        .minus => x - y,
        else => x * y,
    };
    const ty = u.types.pointee(u.tree(args[2]).ty).bare();
    const kept = constant.wrap(r.p, ty, @truncate(z));
    try r.store(i, to, ty, .{ .int = kept });
    return .{ .int = @intFromBool(whole(r.p, ty, kept) != z) };
}

// ---- code ----

const wide: lower.Int = .{ .ty = .i64, .bits = 128, .signed = true };

pub fn code(l: *Lower, x: *const Tree, b: Builtin) lower.Error!lower.Value {
    const u = l.u;
    const args = u.list(x.b);
    const op = operator(b);
    const ta = u.tree(args[0]).ty;
    const tb = u.tree(args[1]).ty;
    const ty = u.types.pointee(u.tree(args[2]).ty);
    const ra = l.repOf(ta);
    const rb = l.repOf(tb);
    const rr = l.repOf(ty);
    const va = try l.expr(args[0]);
    const vb = try l.expr(args[1]);
    const to: lower.Ref = .{ .p = (try l.expr(args[2])).v };
    if (ra == .wide or rb == .wide or rr == .wide) {
        if (ra == .wide and rb == .wide and rr == .wide and rr.wide.bits == 128 and ta.sameBare(tb) and ta.sameBare(ty)) return manyBits(l, op, ty, rr, va, vb, to);
        for ([_]lower.Rep{ ra, rb, rr }) |r| if (r != .int and r != .wide) return error.Unsupported;
        return mixed(l, op, ty, .{ ra, rb, rr }, va, vb, to);
    }
    if (ra != .int or rb != .int or rr != .int) return error.Unsupported;
    const k = rr.int;
    if (ta.sameBare(tb) and ta.sameBare(ty) and k.bits == k.ty.bits()) {
        const r = try l.bin(switch (op) {
            .plus => .add,
            .minus => .sub,
            else => .mul,
        }, k.ty, va.v, vb.v);
        const over = try l.overflows(op, k, va.v, vb.v, r);
        try l.write(ty, to, .{ .v = r });
        return .{ .v = over };
    }
    // Everything fits 128 bits: what is kept must be the same number again.
    const all = try l.wideArith(op, wide, try l.toWide(va, ra, wide), try l.toWide(vb, rb, wide));
    const r = try l.toInt(.{ .pair = all }, .{ .wide = wide }, k);
    const again = try l.toWide(.{ .v = r }, rr, wide);
    try l.write(ty, to, .{ .v = r });
    return .{ .v = try l.compare(.bang_equal, .{ .wide = wide }, .{ .pair = all }, .{ .pair = again }) };
}

fn manyBits(l: *Lower, op: lex.Kind, ty: Type, rep: lower.Rep, va: lower.Value, vb: lower.Value, to: lower.Ref) lower.Error!lower.Value {
    const k = rep.wide;
    const a = va.pair;
    const b = vb.pair;
    if (op == .star and k.signed) {
        const flag = try l.temp(4, 4);
        const r = try l.callNamed("__muloti4", rep, &.{ va, vb, .{ .v = try l.addr(flag) } }, &.{ rep, rep, l.ptrRep() });
        const over = try l.cmpc(.ne, .i32, try l.load(.i32, flag, false), 0);
        try l.write(ty, to, r);
        return .{ .v = over };
    }
    const r = try l.wideArith(op, k, a, b);
    var over: V = undefined;
    if (op == .star) {
        over = try productGoesBeyond(l, a, b, r);
    } else if (!k.signed) {
        const up = op == .plus;
        over = try l.compare(.less, rep, if (up) .{ .pair = r } else va, if (up) va else vb);
    } else over = try l.overflows(op, .{ .ty = .i64, .bits = 64, .signed = true }, a[1], b[1], r[1]);
    try l.write(ty, to, .{ .pair = r });
    return .{ .v = over };
}

/// Whether the product of two numbers without a sign has more than 128 bits; `r` is what it has in them.
fn productGoesBeyond(l: *Lower, a: [2]V, b: [2]V, r: [2]V) lower.Error!V {
    const t: opt.ir.Ty = .i64;
    // Two upper halves, or an upper and a lower one that go beyond, or the sum of the middle.
    const both = try l.bin(.@"and", .i8, try l.cmpc(.ne, t, a[1], 0), try l.cmpc(.ne, t, b[1], 0));
    const x = try l.cmpc(.ne, t, try l.bin(.@"or", t, try l.bin(.mulhu, t, a[0], b[1]), try l.bin(.mulhu, t, a[1], b[0])), 0);
    // One of the two is 0 when the first question says no: their sum does not wrap then.
    const middle = try l.bin(.add, t, try l.bin(.mul, t, a[0], b[1]), try l.bin(.mul, t, a[1], b[0]));
    const carry = try l.cmp(.ult, t, r[1], middle);
    return l.bin(.@"or", .i8, both, try l.bin(.@"or", .i8, x, carry));
}

/// A number as what it is without its sign, and whether it is less than 0.
const Signed = struct {
    size: [2]V,
    minus: V,

    fn of(l: *Lower, v: lower.Value, rep: lower.Rep) lower.Error!Signed {
        const signed = switch (rep) {
            .int, .wide => |i| i.signed,
            else => unreachable,
        };
        const x = try l.toWide(v, rep, .{ .ty = .i64, .bits = 128, .signed = signed });
        if (!signed) return .{ .size = x, .minus = try l.con(.i8, 0) };
        const minus = try l.cmpc(.slt, .i64, x[1], 0);
        return .{ .size = try negatedIf(l, minus, x), .minus = minus };
    }
};
fn negatedIf(l: *Lower, c: V, x: [2]V) lower.Error![2]V {
    const t: opt.ir.Ty = .i64;
    const all = try l.bin(.sub, t, try l.con(t, 0), try l.conv(.zext, t, .i8, c));
    return l.wideArith(.minus, unsigned, .{ try l.bin(.xor, t, x[0], all), try l.bin(.xor, t, x[1], all) }, .{ all, all });
}

const unsigned: lower.Int = .{ .ty = .i64, .bits = 128, .signed = false };

/// Any three types, `reps` for the two numbers and for what is kept, of which one has more than 64 bits.
fn mixed(l: *Lower, op: lex.Kind, ty: Type, reps: [3]lower.Rep, va: lower.Value, vb: lower.Value, to: lower.Ref) lower.Error!lower.Value {
    const a: Signed = try .of(l, va, reps[0]);
    var b: Signed = try .of(l, vb, reps[1]);
    var size: [2]V = undefined;
    var minus: V = undefined;
    var over: V = undefined;
    if (op == .star) {
        size = try l.wideArith(.star, unsigned, a.size, b.size);
        minus = try l.bin(.xor, .i8, a.minus, b.minus);
        over = try productGoesBeyond(l, a.size, b.size, size);
    } else {
        if (op == .minus) b.minus = try l.binc(.xor, .i8, b.minus, 1);
        // With the same sign they are added, else the second is taken from the first.
        const apart = try l.bin(.xor, .i8, a.minus, b.minus);
        const sum = try l.wideArith(.plus, unsigned, a.size, try negatedIf(l, apart, b.size));
        const rep: lower.Rep = .{ .wide = unsigned };
        const larger = try l.bin(.@"and", .i8, apart, try l.compare(.less, rep, .{ .pair = a.size }, .{ .pair = b.size }));
        over = try l.bin(.@"and", .i8, try l.binc(.xor, .i8, apart, 1), try l.compare(.less, rep, .{ .pair = sum }, .{ .pair = a.size }));
        size = try negatedIf(l, larger, sum);
        minus = try l.bin(.xor, .i8, a.minus, larger);
    }
    // What is kept has to be the same number: as large, and with the same sign unless it is 0.
    const kept = try l.convert(.{ .pair = try negatedIf(l, minus, size) }, .{ .wide = unsigned }, reps[2]);
    const again: Signed = try .of(l, kept, reps[2]);
    const t: opt.ir.Ty = .i64;
    const other = try l.bin(.@"or", t, try l.bin(.xor, t, size[0], again.size[0]), try l.bin(.xor, t, size[1], again.size[1]));
    const some = try l.cmpc(.ne, t, try l.bin(.@"or", t, size[0], size[1]), 0);
    const turned = try l.bin(.@"and", .i8, some, try l.bin(.xor, .i8, minus, again.minus));
    over = try l.bin(.@"or", .i8, over, try l.bin(.@"or", .i8, try l.cmpc(.ne, t, other, 0), turned));
    try l.write(ty, to, kept);
    return .{ .v = over };
}
