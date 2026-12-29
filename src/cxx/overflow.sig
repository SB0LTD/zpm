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

pub fn code(l: *Lower, i: u32, x: *const Tree, b: Builtin) lower.Error!lower.Value {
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
        if (ra != .wide or rb != .wide or rr != .wide or rr.wide.bits != 128 or !ta.sameBare(tb) or !ta.sameBare(ty)) return l.no(i, "this function for integers of 128 bits and others is not supported yet");
        return manyBits(l, op, ty, rr, va, vb, to);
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
        const r = try l.callNamed("__muloti4", rep, &.{ va, vb, .{ .v = try l.addr(flag) } }, &.{ rep, rep, lower.u64_rep });
        const over = try l.cmpc(.ne, .i32, try l.load(.i32, flag, false), 0);
        try l.write(ty, to, r);
        return .{ .v = over };
    }
    const r = try l.wideArith(op, k, a, b);
    var over: V = undefined;
    if (op == .star) {
        // Two upper halves, or an upper and a lower one that go beyond, or the sum of the middle.
        const t: opt.ir.Ty = .i64;
        const both = try l.bin(.@"and", .i8, try l.cmpc(.ne, t, a[1], 0), try l.cmpc(.ne, t, b[1], 0));
        const x = try l.cmpc(.ne, t, try l.bin(.@"or", t, try l.bin(.mulhu, t, a[0], b[1]), try l.bin(.mulhu, t, a[1], b[0])), 0);
        // One of the two is 0 when the first question says no: their sum does not wrap then.
        const middle = try l.bin(.add, t, try l.bin(.mul, t, a[0], b[1]), try l.bin(.mul, t, a[1], b[0]));
        const carry = try l.cmp(.ult, t, r[1], middle);
        over = try l.bin(.@"or", .i8, both, try l.bin(.@"or", .i8, x, carry));
    } else if (!k.signed) {
        const up = op == .plus;
        over = try l.compare(.less, rep, if (up) .{ .pair = r } else va, if (up) va else vb);
    } else over = try l.overflows(op, .{ .ty = .i64, .bits = 64, .signed = true }, a[1], b[1], r[1]);
    try l.write(ty, to, .{ .pair = r });
    return .{ .v = over };
}
