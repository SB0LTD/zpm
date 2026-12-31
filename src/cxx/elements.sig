//! @zpm/cxx: elements of vectors by name (`v.x`, `v.xyz`, `v.s01`, `v.lo`), the
//! `__builtin_elementwise_` functions, what `__builtin_reduce_` does with floating point numbers,
//! and arrays made in the middle of an expression, `(int[]){1, 2}`.
//!
//! All of it becomes ordinary trees over hidden variables, as in compare.sig: the code and the
//! values of constants need nothing new.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const features = @import("features.sig");
const parser = @import("parser.sig");
const exprs = @import("expr.sig");
const check = @import("check.sig");
const vectors = @import("vectors.sig");
const builtins = @import("builtins.sig");
const comparisons = @import("compare.sig");

const none = base.none;
const Error = base.Error;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Type = types.Type;
const Tree = unit.Tree;

// ---- names of elements ----

/// Which elements of a vector of `n` the name means, in `out`; null when there are none like that.
fn places(name: []const u8, n: u32, out: *[16]u32) ?usize {
    const parts = [_]struct { []const u8, u32, u32 }{
        .{ "lo", 0, 1 }, .{ "hi", n / 2, 1 }, .{ "even", 0, 2 }, .{ "odd", 1, 2 },
    };
    for (parts) |q| if (std.mem.eql(u8, name, q[0])) {
        const half = n / 2;
        if (n % 2 != 0 or half > out.len) return null;
        for (out[0..half], 0..) |*o, i| o.* = q[1] + q[2] * @as(u32, @intCast(i));
        return half;
    };
    const numbered = name.len > 1 and (name[0] == 's' or name[0] == 'S');
    const letters = if (numbered) name[1..] else name;
    if (letters.len == 0 or letters.len > out.len) return null;
    // `x` to `w` and `r` to `a` do not mix.
    const set: []const u8 = if (std.mem.indexOfScalar(u8, "xyzw", letters[0]) != null) "xyzw" else "rgba";
    for (letters, out[0..letters.len]) |c, *o| {
        const k: usize = if (numbered) (std.fmt.charToDigit(c, 16) catch return null) else (std.mem.indexOfScalar(u8, set, c) orelse return null);
        if (k >= n) return null;
        o.* = @intCast(k);
    }
    return letters.len;
}

/// Element `k` of the settled vector `v`: a variable if that is one.
fn element(p: *Parser, v: u32, k: u32, where: u32) Error!u32 {
    const e = try p.make(.{ .op = .index, .a = v, .b = try exprs.integer(p, where, k, .basic(.int)), .loc = where });
    try check.settle(p, e);
    return e;
}

/// Whether `ty` is a vector whose elements have names: those of Clang, not those of GCC.
pub fn hasNames(t: *const types.Types, ty: Type) bool {
    return t.kind(ty) == .vector and t.isExt(ty);
}

/// `v.xy` at the name. With `arrow`, `e` is the value of a pointer to the vector.
pub fn named(p: *Parser, e: u32, arrow: bool, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    var v = e;
    if (arrow) {
        v = try p.make(.{ .op = .unary, .sub = @backingInt(Kind.star), .a = e, .loc = where });
        try check.settle(p, v);
    }
    const n = t.node(u.tree(v).ty).*;
    var at: [16]u32 = undefined;
    const name = p.token().sym;
    const count = places(u.text(name), n.b, &at) orelse return p.failAt(p.loc(), "the vector has no element '{s}'", name);
    p.next();
    if (count == 1) return element(p, v, at[0], where);
    const saved = p.scope;
    defer p.scope = saved;
    p.scope = try u.newScope(.block, saved, none);
    const d = try keep(p, v, where);
    const e2 = try p.make(try comparisons.withVariables(p, &.{d}, try pick(p, d, at[0..count], where), where));
    // For `v.xy = w`: four bits for each.
    var all: u64 = 0;
    for (at[0..count], 0..) |k, i| {
        if (k > 15) return e2;
        all |= @as(u64, k) << @intCast(4 * i);
    }
    u.tree(e2).value = all;
    u.tree(e2).sub = 1;
    return e2;
}

/// The vector of the elements `at` of the variable `d`.
fn pick(p: *Parser, d: u32, at: []const u32, where: u32) Error!u32 {
    const t = &p.u.types;
    const own = try check.nameOf(p, d, where);
    const of = t.node(t.deref(p.u.decl(d).ty)).a;
    var items: [16]u32 = undefined;
    for (at, items[0..at.len]) |k, *o| o.* = try element(p, own, k, where);
    const ty = try t.vector(of, @intCast(at.len), true);
    return p.make(vectors.whole(try vectors.fromList(p, ty, items[0..at.len], where), ty, where));
}

/// `v.xy = w` and `v.xy += w`: null when the left side is something else. The value is that of the
/// elements afterwards; it is no variable, as they need not be neighbours.
pub fn assign(p: *Parser, x: *const Tree, k: Kind) Error!?Tree {
    const u = p.u;
    const t = &u.types;
    const where = x.loc;
    var i = x.a;
    while (u.tree(i).op == .paren) i = u.tree(i).a;
    const left = u.tree(i).*;
    if (left.op == .index and t.kind(left.ty) == .bool and t.kind(u.tree(left.a).ty) == .vector) return try assignBit(p, x, k, i);
    if (left.op != .statement_expr or left.sub != 1) return null;
    // The hidden variable of `named`, which holds the value of the vector.
    const own = u.list(u.tree(u.list(left.b)[0]).b)[0];
    const read = u.tree(u.decl(own).init).*;
    if (read.op != .cast) return p.failAt(where, "this is no variable that can be changed", none);
    const v = read.a;
    try check.mustChange(p, v);
    const count = t.node(left.ty).b;
    var at: [16]u32 = undefined;
    var seen: u32 = 0;
    for (at[0..count], 0..) |*o, n| {
        o.* = @intCast((left.value >> @intCast(4 * n)) & 15);
        const bit = @as(u32, 1) << @intCast(o.*);
        if (seen & bit != 0) return p.failAt(where, "an element is named twice: it cannot be assigned to", none);
        seen |= bit;
    }
    const saved = p.scope;
    defer p.scope = saved;
    p.scope = try u.newScope(.block, saved, none);
    var ds: [2]u32 = undefined;
    // What stands on the right is computed first, but where the vector is does not depend on it.
    const whole_ty = try t.lref(u.tree(v).ty);
    var value: u32 = none;
    var place: u32 = none;
    if (vectors.plainOf(k)) |plain| {
        place = try comparisons.hidden(p, whole_ty, v, where);
        const both = try comparisons.infix(p, plain, try pick(p, place, at[0..count], where), x.b, where);
        value = try comparisons.hidden(p, left.ty.bare(), try check.convert(p, both, left.ty.bare()), where);
        ds = .{ place, value };
    } else {
        value = try comparisons.hidden(p, left.ty.bare(), try check.convert(p, x.b, left.ty.bare()), where);
        place = try comparisons.hidden(p, whole_ty, v, where);
        ds = .{ value, place };
    }
    const from = try check.nameOf(p, value, where);
    const to = try check.nameOf(p, place, where);
    var e: u32 = none;
    for (at[0..count], 0..) |q, n| {
        const one_ = try p.make(.{ .op = .assign, .sub = @backingInt(Kind.equal), .a = try element(p, to, q, where), .b = try element(p, from, @intCast(n), where), .loc = where });
        try check.settle(p, one_);
        e = if (e == none) one_ else try comparisons.infix(p, .comma, e, one_, where);
    }
    e = try comparisons.infix(p, .comma, e, try pick(p, place, at[0..count], where), where);
    return try comparisons.withVariables(p, &ds, e, where);
}

/// `m[i] = w` and `m[i] |= w` for a vector of bool, whose elements are bits: `e` is `m[i]`. The value is
/// that of the element.
fn assignBit(p: *Parser, x: *const Tree, k: Kind, e: u32) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const where = x.loc;
    const left = u.tree(e).*;
    // The value of the vector, read from the variable.
    const read = u.tree(left.a).*;
    if (read.op != .cast) return p.failAt(where, "this is no variable that can be changed", none);
    const v = read.a;
    try check.mustChange(p, v);
    const saved = p.scope;
    defer p.scope = saved;
    p.scope = try u.newScope(.block, saved, none);
    const number = u.tree(left.b).ty.bare();
    const byte_ty = try t.withCv(.basic(.uchar), false, u.tree(v).ty.is_volatile);
    const place = try comparisons.hidden(p, try t.lref(u.tree(v).ty), v, where);
    const n = try comparisons.hidden(p, number, left.b, where);
    // The byte with it.
    const address = try prefix(p, .amp, try check.nameOf(p, place, where), where);
    const bytes = try p.make(.{ .op = .cast, .sub = @backingInt(unit.CastKind.c_style), .a = address, .ty = try t.pointer(byte_ty), .loc = where });
    try check.settle(p, bytes);
    const which = try comparisons.infix(p, .greater_greater, try check.nameOf(p, n, where), try exprs.integer(p, where, 3, .basic(.int)), where);
    const byte = try comparisons.hidden(p, try t.lref(byte_ty), try prefix(p, .star, try comparisons.infix(p, .plus, bytes, which, where), where), where);
    var given = x.b;
    if (vectors.plainOf(k)) |plain| {
        const now = try p.make(.{ .op = .index, .a = try check.nameOf(p, place, where), .b = try check.nameOf(p, n, where), .loc = where });
        try check.settle(p, now);
        given = try comparisons.infix(p, plain, now, x.b, where);
    }
    const value = try comparisons.hidden(p, .basic(.bool), try check.convert(p, given, .basic(.bool)), where);
    var low = try comparisons.infix(p, .amp, try check.nameOf(p, n, where), try exprs.integer(p, where, 7, .basic(.int)), where);
    if (u.target.isBig()) low = try comparisons.infix(p, .caret, low, try exprs.integer(p, where, 7, .basic(.int)), where);
    const bit = try comparisons.infix(p, .less_less, try exprs.integer(p, where, 1, .basic(.int)), low, where);
    const own = try check.nameOf(p, byte, where);
    const with = try comparisons.infix(p, .pipe, own, bit, where);
    const without = try comparisons.infix(p, .amp, own, try prefix(p, .tilde, bit, where), where);
    const all = try comparisons.either(p, try check.nameOf(p, value, where), with, without, where);
    const store = try p.make(.{ .op = .assign, .sub = @backingInt(Kind.equal), .a = own, .b = all, .loc = where });
    try check.settle(p, store);
    return comparisons.withVariables(p, &.{ place, n, byte, value }, try comparisons.infix(p, .comma, store, try comparisons.value(p, try check.nameOf(p, value, where)), where), where);
}
fn prefix(p: *Parser, k: Kind, e: u32, where: u32) Error!u32 {
    const y = try p.make(.{ .op = .unary, .sub = @backingInt(k), .a = e, .loc = where });
    try check.settle(p, y);
    return y;
}

/// A hidden variable with the value of `e`.
fn keep(p: *Parser, e: u32, where: u32) Error!u32 {
    const v = try comparisons.value(p, e);
    return comparisons.hidden(p, p.u.tree(v).ty.bare(), v, where);
}

/// The vector of these elements, over the variables `ds`.
fn together(p: *Parser, ds: []const u32, items: []const u32, ty: Type, where: u32) Error!Tree {
    const l = try vectors.fromList(p, ty, items, where);
    return comparisons.withVariables(p, ds, try p.make(vectors.whole(l, ty, where)), where);
}

// ---- built-in functions ----

/// The `__builtin_elementwise_` functions and the sums of floating point numbers; null for others.
pub fn call(p: *Parser, x: *const Tree, name: base.Sym, args: []const u32) Error!?Tree {
    const u = p.u;
    const t = &u.types;
    const f = features.elementwise(u.text(name)) orelse return null;
    // How many zeros a number without a bit has can be left out.
    const zeros = std.mem.eql(u8, f.name, "clzg") or std.mem.eql(u8, f.name, "ctzg");
    if (args.len != f.args and !(zeros and args.len == 1)) return p.failAt(x.loc, "'{s}' has another number of arguments", name);
    const saved = p.scope;
    defer p.scope = saved;
    p.scope = try u.newScope(.block, saved, none);
    var ds: [3]u32 = undefined;
    for (args, ds[0..args.len]) |a, *d| d.* = try keep(p, a, x.loc);
    const ty = u.decl(ds[0]).ty;
    const is_vector = t.kind(ty) == .vector;
    const of = if (is_vector) t.node(ty).a else ty;
    if (!t.isArithmetic(of) or t.kind(of) == .bool) return p.failAt(x.loc, "'{s}' takes numbers and vectors of numbers", name);
    if (f.sums) {
        if (!is_vector or !t.isFloat(of)) return p.failAt(x.loc, "'{s}' takes a vector of floating point numbers", name);
        return try sum(p, ds[0], ds[1], of, x.loc);
    }
    for (ds[1..args.len]) |d| if (!u.decl(d).ty.sameBare(ty)) return p.failAt(x.loc, "the arguments of '{s}' have several types", name);
    var own: [3]u32 = undefined;
    for (ds[0..args.len], own[0..args.len]) |d, *o| o.* = try check.nameOf(p, d, x.loc);
    if (!is_vector) return try comparisons.withVariables(p, ds[0..args.len], try check.convert(p, try one(p, f.name, own[0..args.len], of, name, x.loc), of), x.loc);
    const n = t.node(ty).b;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    for (0..n) |k| {
        var es: [3]u32 = undefined;
        for (own[0..args.len], es[0..args.len]) |v, *e| e.* = try element(p, v, @intCast(k), x.loc);
        _ = try u.stack.add(try check.convert(p, try one(p, f.name, es[0..args.len], of, name, x.loc), of));
    }
    return try together(p, ds[0..args.len], u.stack.from(mark), ty, x.loc);
}

/// The function for one element of type `of` each.
fn one(p: *Parser, what: []const u8, es: []const u32, of: Type, name: base.Sym, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const x: Tree = .{ .op = .call, .loc = where };
    const float = t.isFloat(of);
    if (std.mem.eql(u8, what, "max") or std.mem.eql(u8, what, "min")) return larger(p, es[0], es[1], what[1] == 'a', where);
    if (std.mem.eql(u8, what, "abs") and !float) {
        if (!t.isSigned(of)) return es[0];
        const minus = try p.make(.{ .op = .unary, .sub = @backingInt(Kind.minus), .a = es[0], .loc = where });
        try check.settle(p, minus);
        return comparisons.either(p, try comparisons.infix(p, .less, es[0], try exprs.integer(p, where, 0, .basic(.int)), where), minus, es[0], where);
    }
    if (std.mem.eql(u8, what, "popcount")) {
        if (float) return p.failAt(where, "'{s}' takes integers", name);
        const plain = try check.convert(p, es[0], try t.makeUnsigned(of));
        return settled(p, try builtins.check(p, &x, .__builtin_popcountg, &.{plain}));
    }
    const leading = std.mem.eql(u8, what, "clzg");
    if (leading or std.mem.eql(u8, what, "ctzg")) {
        if (float) return p.failAt(where, "'{s}' takes integers", name);
        const plain = try check.convert(p, es[0], try t.makeUnsigned(of));
        return settled(p, try builtins.check(p, &x, if (leading) .__builtin_clzg else .__builtin_ctzg, if (es.len == 1) &.{plain} else &.{ plain, es[1] }));
    }
    const adds = std.mem.eql(u8, what, "add_sat");
    if (adds or std.mem.eql(u8, what, "sub_sat")) {
        if (float) return p.failAt(where, "'{s}' takes integers", name);
        return saturated(p, es[0], es[1], adds, of, where);
    }
    const left = std.mem.eql(u8, what, "fshl");
    if (left or std.mem.eql(u8, what, "fshr")) {
        if (float) return p.failAt(where, "'{s}' takes integers", name);
        return funnel(p, es, left, of, where);
    }
    if (!float) return p.failAt(where, "'{s}' takes floating point numbers", name);
    if (std.mem.eql(u8, what, "maxnum") or std.mem.eql(u8, what, "minnum")) return larger(p, es[0], es[1], what[1] == 'a', where);
    // Of the C library.
    var buf: [48]u8 = undefined;
    const stem = if (std.mem.eql(u8, what, "abs")) "fabs" else what;
    const suffix = switch (t.kind(of)) {
        .double => "",
        .float, .float16 => "f",
        else => if (of.sameBare(.basic(.ldouble))) "l" else return p.failAt(where, "'{s}' is not supported yet for numbers of this type", name),
    };
    const full = std.fmt.bufPrint(&buf, "__builtin_{s}{s}", .{ stem, suffix }) catch return error.NoSpace;
    return settled(p, try builtins.libraryCall(p, &x, try u.symbols.intern(full), es) orelse return p.failAt(where, "'{s}' is not supported yet", name));
}

/// The sum or the difference of two integers, or the nearest number that the type has. Nothing in it
/// overflows.
fn saturated(p: *Parser, a: u32, b: u32, adds: bool, of: Type, where: u32) Error!u32 {
    const t = &p.u.types;
    const signed = t.isSigned(of);
    const high = try exprs.integer(p, where, exprs.maskOf(t.intBits(of) - @intFromBool(signed)), of);
    const result = try comparisons.infix(p, if (adds) .plus else .minus, a, b, where);
    const zero = try exprs.integer(p, where, 0, of);
    if (!signed) {
        if (!adds) return comparisons.either(p, try comparisons.infix(p, .less, a, b, where), zero, result, where);
        return comparisons.either(p, try comparisons.infix(p, .greater, a, try comparisons.infix(p, .minus, high, b, where), where), high, result, where);
    }
    const one_ = try exprs.integer(p, where, 1, of);
    const low = try comparisons.infix(p, .minus, try comparisons.infix(p, .minus, zero, high, where), one_, where);
    // Towards the end of the numbers: `a > high - b`, or `a > high + b` for a negative `b`.
    const back: Kind = if (adds) .minus else .plus;
    const over = try comparisons.either(p, try comparisons.infix(p, .greater, a, try comparisons.infix(p, back, high, b, where), where), high, result, where);
    const under = try comparisons.either(p, try comparisons.infix(p, .less, a, try comparisons.infix(p, back, low, b, where), where), low, result, where);
    const up = try comparisons.infix(p, if (adds) .greater else .less, b, zero, where);
    return comparisons.either(p, up, over, under, where);
}

/// The upper or, for a shift to the right, the lower half of two numbers side by side that are shifted
/// together.
fn funnel(p: *Parser, es: []const u32, left: bool, of: Type, where: u32) Error!u32 {
    const t = &p.u.types;
    const bits = t.intBits(of);
    const own = try t.makeUnsigned(of);
    // An `unsigned short` would become an `int`, which has a sign.
    const wide: Type = if (bits < 32) .basic(.uint) else own;
    var xs: [2]u32 = undefined;
    for (es[0..2], &xs) |e, *o| o.* = try check.convert(p, try check.convert(p, e, own), wide);
    const width = try exprs.integer(p, where, bits, own);
    const last = try exprs.integer(p, where, bits - 1, own);
    const one_ = try exprs.integer(p, where, 1, own);
    const n = try comparisons.infix(p, .percent, try check.convert(p, es[2], own), width, where);
    // By all bits in two steps, since `n` can be 0.
    const rest = try comparisons.infix(p, .minus, last, n, where);
    const a = if (left) try comparisons.infix(p, .less_less, xs[0], n, where) else try comparisons.infix(p, .less_less, try comparisons.infix(p, .less_less, xs[0], one_, where), rest, where);
    const b = if (left) try comparisons.infix(p, .greater_greater, try comparisons.infix(p, .greater_greater, xs[1], one_, where), rest, where) else try comparisons.infix(p, .greater_greater, xs[1], n, where);
    return check.convert(p, try check.convert(p, try comparisons.infix(p, .pipe, a, b, where), own), of);
}

fn settled(p: *Parser, x: Tree) Error!u32 {
    const e = try p.make(x);
    p.u.tree(e).flags.checked = true;
    return e;
}

/// The larger or the smaller of two numbers. As fmax has it, one that is no number loses.
fn larger(p: *Parser, a: u32, b: u32, max: bool, where: u32) Error!u32 {
    var c = try comparisons.infix(p, if (max) .greater else .less, a, b, where);
    if (p.u.types.isFloat(p.u.tree(b).ty)) c = try comparisons.infix(p, .pipe_pipe, c, try comparisons.infix(p, .bang_equal, b, b, where), where);
    return comparisons.either(p, c, a, b, where);
}

const most = 512;

/// `__builtin_reduce_max` and `_min` of a vector of floating point numbers; `v` is its value.
pub fn extreme(p: *Parser, v: u32, max: bool, where: u32) Error!Tree {
    const u = p.u;
    const ty = u.tree(v).ty.bare();
    const n = u.types.node(ty).*;
    if (n.b > most) return p.failAt(where, "a vector of so many elements is not supported here yet", none);
    const saved = p.scope;
    defer p.scope = saved;
    p.scope = try u.newScope(.block, saved, none);
    var ds: [most + 1]u32 = undefined;
    ds[0] = try comparisons.hidden(p, ty, v, where);
    const whole = try check.nameOf(p, ds[0], where);
    ds[1] = try keep(p, try element(p, whole, 0, where), where);
    for (1..n.b) |k| ds[k + 1] = try keep(p, try larger(p, try check.nameOf(p, ds[k], where), try element(p, whole, @intCast(k), where), max, where), where);
    return comparisons.withVariables(p, ds[0 .. n.b + 1], try comparisons.value(p, try check.nameOf(p, ds[n.b], where)), where);
}

/// `start` and the elements of `v`, two variables, added from the first to the last.
fn sum(p: *Parser, v: u32, start: u32, of: Type, where: u32) Error!Tree {
    const u = p.u;
    const n = u.types.node(u.decl(v).ty).b;
    if (n > most) return p.failAt(where, "a vector of so many elements is not supported here yet", none);
    var ds: [most + 2]u32 = undefined;
    ds[0] = v;
    ds[1] = start;
    const whole = try check.nameOf(p, v, where);
    for (0..n) |k| {
        const s = try comparisons.infix(p, .plus, try check.nameOf(p, ds[k + 1], where), try element(p, whole, @intCast(k), where), where);
        ds[k + 2] = try comparisons.hidden(p, of.bare(), try check.convert(p, s, of.bare()), where);
    }
    return comparisons.withVariables(p, ds[0 .. n + 2], try comparisons.value(p, try check.nameOf(p, ds[n + 1], where)), where);
}

// ---- arrays ----

/// `(T[]){...}` at the brace, outside of functions: a variable that is there as long as the program.
pub fn fileArray(p: *Parser, ty: Type, where: u32) Error!u32 {
    const u = p.u;
    const l = try exprs.bracedList(p);
    var buf: [40]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "__compound_literal_{d}", .{u.decls.len}) catch unreachable;
    const v = try u.declare(.{
        .kind = .variable,
        .name = try u.symbols.intern(name),
        .loc = where,
        .scope = u.namespaceAround(p.scope),
        .ty = ty,
        .flags = .{ .static = true },
    });
    try check.initialize(p, v, .copy, l, where);
    u.decl(v).flags.defined = true;
    return check.nameOf(p, v, where);
}

/// `A{1, 2}` for an array type A, from the settled list `args`: an array until the end of the whole
/// expression.
pub fn array(p: *Parser, ty: Type, args: u32, where: u32) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const l = try p.make(.{ .op = .braced, .b = args, .ty = .basic(.braced), .loc = where, .flags = .{ .checked = true } });
    const e = try check.convert(p, l, ty);
    const made = u.tree(e).ty;
    var of = made;
    while (t.kind(of) == .array) of = t.node(of).a;
    if (u.classType(of)) |c| try check.needDestructor(p, c, where);
    if (u.tree(e).op != .string) return vectors.whole(e, made, where);
    // A string is copied: the literal itself cannot be changed.
    if (!t.node(ty).flags.unknown and t.arrayLen(ty) != t.arrayLen(made)) return p.failAt(where, "a string in an array of another length is not supported here yet", none);
    return .{ .op = .materialize, .a = e, .ty = if (t.node(ty).flags.unknown) try t.array(t.node(ty).a, t.arrayLen(made)) else ty, .category = .xvalue, .loc = where };
}

// ---- tests ----

test "names of elements" {
    var at: [16]u32 = undefined;
    try std.testing.expectEqual(@as(?usize, 1), places("x", 4, &at));
    try std.testing.expectEqual(@as(?usize, 3), places("wyx", 4, &at));
    try std.testing.expectEqualSlices(u32, &.{ 3, 1, 0 }, at[0..3]);
    try std.testing.expectEqual(@as(?usize, 2), places("sAf", 16, &at));
    try std.testing.expectEqualSlices(u32, &.{ 10, 15 }, at[0..2]);
    try std.testing.expectEqual(@as(?usize, 2), places("odd", 4, &at));
    try std.testing.expectEqualSlices(u32, &.{ 1, 3 }, at[0..2]);
    for ([_][]const u8{ "xr", "z", "s2", "s", "lo2", "" }) |name| try std.testing.expectEqual(@as(?usize, null), places(name, 2, &at));
}
