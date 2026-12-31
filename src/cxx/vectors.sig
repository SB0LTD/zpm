//! @zpm/cxx: vectors, the extension of GCC (`vector_size`) and Clang (`ext_vector_type`), and
//! `_Complex` numbers: what their operators and conversions mean, and the code for them.
//!
//! Both are values that stay in memory (`Rep.mem`). Vectors are worked on element by element, and the
//! optimizer joins what it can; on an x86 x86_vectors.sig comes first, with whole registers. An ext
//! vector of bool is a mask: one bit for each element.
//!
//! Not done, with an error at its place: `a ?: b` with a vector. In constants wide.sig computes them.
//! Elements with names (`.xyzw`) are in elements.sig.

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
const elements = @import("elements.sig");
const gen_expr = @import("gen_expr.sig");
const recipes = @import("recipes.sig");
const x86_vectors = @import("x86_vectors.sig");
const twin = @import("twin.sig");
const sve = @import("sve.sig");

const V = opt.ir.V;
const none = base.none;
const Error = base.Error;
const Type = types.Type;
const Tree = unit.Tree;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Lower = lower.Lower;
const Rep = lower.Rep;
const Int = lower.Int;
const Ref = lower.Ref;
const Value = lower.Value;
const LVal = lower.LVal;
const at = lower.at;
const i32_rep = lower.i32_rep;

pub fn isWide(t: *const types.Types, ty: Type) bool {
    const k = t.kind(ty);
    return k == .vector or k == .complex;
}

/// `+` of `+=`; null for `=` and what is no assignment.
pub fn plainOf(k: Kind) ?Kind {
    return switch (k) {
        .plus_equal => .plus,
        .minus_equal => .minus,
        .star_equal => .star,
        .slash_equal => .slash,
        .percent_equal => .percent,
        .caret_equal => .caret,
        .amp_equal => .amp,
        .pipe_equal => .pipe,
        .less_less_equal => .less_less,
        .greater_greater_equal => .greater_greater,
        else => null,
    };
}

pub fn isComparison(k: Kind) bool {
    return switch (k) {
        .equal_equal, .bang_equal, .less, .greater, .less_equal, .greater_equal => true,
        else => false,
    };
}

// ---- checks: conversions ----

/// A number, or an enumeration that is one without a cast.
fn isNumber(p: *const Parser, ty: Type) bool {
    const t = &p.u.types;
    if (t.kind(ty) == .enum_) return !p.u.decl(t.node(ty).b).flags.constexpr;
    return t.isArithmetic(ty);
}

/// The implicit conversion between two types of which one is a vector or complex.
pub fn conversion(p: *Parser, from: Type, to: Type) Error!convert_.Rank {
    const t = &p.u.types;
    const a = t.kind(from);
    const b = t.kind(to);
    if (b == .complex) return if (a == .complex or isNumber(p, from)) .conversion else .bad;
    // In C the imaginary part is left out.
    if (a == .complex) return if (b == .bool or (p.u.options.c and isNumber(p, to))) .conversion else .bad;
    // One of SVE and the same with a size.
    if (a == .special or b == .special) return if (sve.same(p, from, to)) .conversion else .bad;
    // Every element gets the number.
    if (a != .vector) return if (t.isExt(to) and isNumber(p, from)) .conversion else .bad;
    if (b != .vector) return .bad;
    const x = t.node(from).*;
    const y = t.node(to).*;
    if (x.b == y.b and x.a.sameBare(y.a)) return .conversion;
    // Integers of other sizes are the same bits.
    const integers = t.isInteger(x.a) and t.isInteger(y.a) and t.kind(x.a) != .bool and t.kind(y.a) != .bool;
    return if (integers and sizeOf(t, from) == sizeOf(t, to)) .conversion else .bad;
}
fn sizeOf(t: *const types.Types, ty: Type) u64 {
    return if (t.scalarSize(ty)) |z| z.size else 0;
}

/// What only a cast does.
pub fn casts(p: *Parser, from: Type, to: Type) Error!bool {
    const t = &p.u.types;
    if (t.kind(from) == .complex) return t.isArithmetic(to);
    if (t.kind(to) == .complex) return false;
    for ([_]Type{ from, to }) |x| if (t.kind(x) != .vector and !t.isInteger(x)) return false;
    return sizeOf(t, from) == sizeOf(t, to);
}

/// A list in braces as a value: elements that are not given are 0.
pub fn fromList(p: *Parser, ty: Type, xs: []const u32, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const n = t.node(ty).*;
    const count: usize = if (n.kind == .complex) 2 else n.b;
    if (xs.len > count) return p.failAt(where, "there are more initializers than elements", none);
    if (xs.len == 1 and isWide(t, t.unatomic(u.tree(xs[0]).ty))) return checks.convert(p, xs[0], ty.bare());
    const mark = u.stack.len;
    for (xs) |x| {
        if (u.tree(x).op == .designated) return p.failAt(u.tree(x).loc, "elements have no names", none);
        _ = try u.stack.add(try checks.convert(p, x, n.a));
    }
    return p.make(.{ .op = .braced, .b = try u.popList(mark), .ty = ty.bare(), .loc = where, .flags = .{ .checked = true } });
}

/// `V{1, 2}`: a value of its own. The list alone would look like one that has no type yet.
pub fn whole(e: u32, ty: Type, where: u32) Tree {
    return .{ .op = .paren, .a = e, .ty = ty.bare(), .loc = where, .flags = .{ .checked = true } };
}

/// The literal `e` followed by `i`.
pub fn imaginary(p: *Parser, e: u32) Error!u32 {
    const x = p.u.tree(e).*;
    const ty = try p.u.types.complex(x.ty);
    const l = try p.make(.{ .op = .braced, .b = try p.u.makeList(&.{ try convert_.zero(p, x.ty, x.loc), e }), .ty = ty, .loc = x.loc, .flags = .{ .checked = true } });
    return p.make(whole(l, ty, x.loc));
}

/// The type of `?:` and of arithmetic when one side is complex.
pub fn commonComplex(p: *Parser, a: Type, b: Type) Error!Type {
    return p.u.types.complex(try checks.commonType(p, partOf(p, a), partOf(p, b)));
}
fn partOf(p: *const Parser, ty: Type) Type {
    const t = &p.u.types;
    if (t.kind(ty) == .complex) return t.node(ty).a;
    return checks.valueType(p, ty);
}

/// `e` in every element of a `to`.
fn splat(p: *Parser, e: u32, to: Type) Error!u32 {
    const t = &p.u.types;
    const x = p.u.tree(e).*;
    const of = t.node(to).a;
    if (!isNumber(p, x.ty)) return p.failAt(x.loc, "a vector and this have no common operator", none);
    if (t.isFloat(x.ty) and !t.isFloat(of)) return p.failAt(x.loc, "this number does not fit the elements of the vector", none);
    return convert_.implicit(p, try checks.convert(p, e, of), to.bare());
}

/// What a comparison gives: integers of the same size, -1 for true.
fn maskOf(p: *Parser, ty: Type) Error!Type {
    const t = &p.u.types;
    const n = t.node(ty).*;
    if (t.kind(n.a) == .bool) return ty.bare();
    const of: types.Kind = switch (sizeOf(t, n.a)) {
        1 => .schar,
        2 => .short,
        4 => .int,
        8 => if (p.u.target.longSize() == 8) .long else .llong,
        else => .int128,
    };
    return t.vector(.basic(of), n.b, t.isExt(ty));
}

// ---- checks: operators ----

/// `__real__ x` and `__imag__ x`: of a variable a variable.
pub fn half(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const e = if (t.kind(u.tree(x.a).ty) == .atomic) try convert_.rvalue(p, x.a) else x.a;
    const v = u.tree(e).*;
    if (t.kind(v.ty) == .complex) {
        var y = x.*;
        y.a = e;
        y.category = v.category;
        y.ty = t.node(v.ty).a;
        if (v.category != .prvalue) y.ty = try t.withCv(y.ty, v.ty.is_const, v.ty.is_volatile);
        return y;
    }
    const n = try convert_.rvalue(p, e);
    const ty = u.tree(n).ty.bare();
    if (!t.isArithmetic(ty)) return p.failAt(x.loc, "this operator needs a number", none);
    if (x.sub == @backingInt(Kind.kw___real__)) return u.tree(n).*;
    return .{ .op = .binary, .sub = @backingInt(Kind.comma), .a = n, .b = try convert_.zero(p, ty, x.loc), .ty = ty, .loc = x.loc };
}

/// `v` is the value of the operand.
pub fn unary(p: *Parser, x: *const Tree, k: Kind, v: u32) Error!Tree {
    const t = &p.u.types;
    const ty = p.u.tree(v).ty;
    const of = t.node(ty).a;
    var y = x.*;
    y.a = v;
    y.ty = ty.bare();
    if (t.kind(ty) == .complex) return y;
    if (t.kind(of) == .bf16) return p.failAt(x.loc, "vectors of __bf16 have no operators", none);
    if (k == .bang) {
        y.ty = try maskOf(p, ty);
    } else if (k == .tilde) {
        if (t.isFloat(of)) return p.failAt(x.loc, "this operator needs integers", none);
    } else if (t.kind(of) == .bool) return p.failAt(x.loc, "this operator is not for vectors of bool", none);
    return y;
}

/// `a` and `b` are the values of the operands.
pub fn binary(p: *Parser, x: *const Tree, k: Kind, a: u32, b: u32) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const ta = u.tree(a).ty;
    const tb = u.tree(b).ty;
    var y = x.*;
    y.value = 0;
    y.a = a;
    y.b = b;
    if (t.kind(ta) == .vector or t.kind(tb) == .vector) {
        const ty = if (t.kind(ta) == .vector) ta.bare() else tb.bare();
        y.a = try operand(p, a, ty, x.loc);
        y.b = try operand(p, b, ty, x.loc);
        try suits(p, ty, k, x.loc);
        y.ty = if (isComparison(k)) try maskOf(p, ty) else ty;
        return y;
    }
    switch (k) {
        .plus, .minus, .star, .slash, .equal_equal, .bang_equal => {},
        else => return p.failAt(x.loc, "complex numbers do not have this operator", none),
    }
    for ([_]Type{ ta, tb }) |z| if (t.kind(z) != .complex and !isNumber(p, z)) return p.failAt(x.loc, "this operator does not fit these operands", none);
    const c = try commonComplex(p, ta, tb);
    // A real number stays one: its imaginary half is not 0, there is none.
    y.a = try checks.convert(p, a, if (t.kind(ta) == .complex or k == .slash) c else t.node(c).a);
    y.b = try checks.convert(p, b, if (t.kind(tb) == .complex) c else t.node(c).a);
    y.ty = if (isComparison(k)) .basic(.bool) else c;
    return y;
}

/// One side of an operator as a vector of type `ty`.
fn operand(p: *Parser, e: u32, ty: Type, where: u32) Error!u32 {
    const t = &p.u.types;
    const own = p.u.tree(e).ty;
    if (own.sameBare(ty)) return e;
    if (t.kind(own) != .vector) return splat(p, e, ty);
    if (t.node(own).b != t.node(ty).b or try conversion(p, own, ty) == .bad) return p.failAt(where, "these vectors do not fit together", none);
    return convert_.implicit(p, e, ty);
}
fn suits(p: *Parser, ty: Type, k: Kind, where: u32) Error!void {
    const t = &p.u.types;
    const of = t.node(ty).a;
    if (t.kind(of) == .bf16) return p.failAt(where, "vectors of __bf16 have no operators", none);
    switch (k) {
        .percent, .amp, .pipe, .caret, .less_less, .greater_greater => if (t.isFloat(of)) return p.failAt(where, "this operator needs integers", none),
        .plus, .minus, .star, .slash, .equal_equal, .bang_equal, .less, .less_equal, .greater, .greater_equal => {},
        else => return p.failAt(where, "vectors do not have this operator", none),
    }
    if (t.kind(of) == .bool) switch (k) {
        .amp, .pipe, .caret, .equal_equal, .bang_equal => {},
        else => return p.failAt(where, "this operator is not for vectors of bool", none),
    };
}

/// `a op= b` for `a` of type `ty`; `b` is a value.
pub fn assign(p: *Parser, y: *Tree, k: Kind, ty: Type, b: u32) Error!Tree {
    const t = &p.u.types;
    const tb = p.u.tree(b).ty;
    const op = plainOf(k) orelse return p.failAt(y.loc, "this operator is not supported yet", none);
    if (t.kind(ty) == .vector) {
        try suits(p, ty, op, y.loc);
        y.b = try operand(p, b, ty, y.loc);
        y.c = ty.raw();
        return y.*;
    }
    switch (op) {
        .plus, .minus, .star, .slash => {},
        else => return p.failAt(y.loc, "complex numbers do not have this operator", none),
    }
    if (t.kind(tb) != .complex and !isNumber(p, tb)) return p.failAt(y.loc, "this operator does not fit these operands", none);
    const c = try commonComplex(p, ty, tb);
    y.b = try checks.convert(p, b, if (t.kind(tb) == .complex) c else t.node(c).a);
    y.c = c.raw();
    return y.*;
}

/// `m ? a : b` with a vector `m`: each element of the result is one of `a` or of `b`; both are computed.
pub fn choose(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    var y = x.*;
    y.a = try convert_.rvalue(p, x.a);
    const m = u.tree(y.a).ty;
    const of = t.node(m).a;
    if (!t.isInteger(of)) return p.failAt(x.loc, "the elements of the condition are no integers", none);
    const b = try convert_.rvalue(p, x.b);
    const c = try convert_.rvalue(p, x.c);
    const tb = u.tree(b).ty;
    const tc = u.tree(c).ty;
    var ty: Type = undefined;
    if (t.kind(tb) == .vector) {
        ty = tb.bare();
    } else if (t.kind(tc) == .vector) {
        ty = tc.bare();
    } else {
        for ([_]Type{ tb, tc }) |z| if (!t.isArithmetic(z)) return p.failAt(x.loc, "the sides of '?:' are no vectors and no numbers", none);
        ty = try t.vector(if (tb.sameBare(tc)) tb.bare() else try checks.commonType(p, tb, tc), t.node(m).b, t.isExt(m));
    }
    if (t.kind(tb) == .vector and t.kind(tc) == .vector and !tb.sameBare(tc)) return p.failAt(x.loc, "the sides of '?:' are vectors of two types", none);
    if (t.node(ty).b != t.node(m).b) return p.failAt(x.loc, "the condition of '?:' has another number of elements", none);
    if (t.kind(of) != .bool and sizeOf(t, of) != sizeOf(t, t.node(ty).a)) return p.failAt(x.loc, "the elements of the condition of '?:' have another size", none);
    y.b = try operand(p, b, ty, x.loc);
    y.c = try operand(p, c, ty, x.loc);
    y.ty = ty;
    y.category = .prvalue;
    return y;
}

/// `v[i]`: a variable if `v` is one. The bits of a mask are only read: elements.sig assigns to them.
pub fn index(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const v = u.tree(x.a).*;
    const of = t.node(v.ty).a;
    var y = x.*;
    const n = try convert_.rvalue(p, x.b);
    const tn = u.tree(n).ty;
    if (!isNumber(p, tn) or t.isFloat(tn)) return p.failAt(x.loc, "the number of an element is an integer", none);
    y.b = try checks.convert(p, n, try checks.promoted(p, tn));
    if (v.category == .prvalue or t.kind(of) == .bool) {
        y.a = try convert_.rvalue(p, x.a);
        y.ty = of;
        y.category = .prvalue;
        return y;
    }
    y.ty = try t.withCv(of, v.ty.is_const, v.ty.is_volatile);
    y.category = v.category;
    return y;
}

/// `__builtin_convertvector(e, T)`.
pub fn convertLanes(p: *Parser, x: *const Tree, e: u32) Error!Tree {
    const t = &p.u.types;
    var y = x.*;
    y.a = try convert_.rvalue(p, e);
    y.ty = x.ty.bare();
    const from = p.u.tree(y.a).ty;
    if (t.kind(from) != .vector or t.kind(y.ty) != .vector or t.node(from).b != t.node(y.ty).b) return p.failAt(x.loc, "__builtin_convertvector is for two vectors of the same length", none);
    return y;
}

pub fn builtin(p: *Parser, x: *const Tree, b: features.Builtin, args: []const u32) Error!Tree {
    const u = p.u;
    const t = &u.types;
    if (b == .__builtin_complex) {
        if (args.len != 2) return p.failAt(x.loc, "__builtin_complex has two arguments", none);
        const re = try convert_.rvalue(p, args[0]);
        const im = try convert_.rvalue(p, args[1]);
        const ty = u.tree(re).ty.bare();
        if (!t.isFloat(ty) or !u.tree(im).ty.sameBare(ty)) return p.failAt(x.loc, "__builtin_complex takes two floating point numbers of one type", none);
        return .{ .op = .braced, .b = try u.makeList(&.{ re, im }), .ty = try t.complex(ty), .loc = x.loc };
    }
    if (b == .__builtin_shufflevector) {
        if (args.len < 3) return p.failAt(x.loc, "__builtin_shufflevector takes two vectors and the numbers of elements", none);
        const mark = u.stack.len;
        const first = try convert_.rvalue(p, args[0]);
        const second = try convert_.rvalue(p, args[1]);
        const ty = u.tree(first).ty;
        if (t.kind(ty) != .vector or !u.tree(second).ty.sameBare(ty)) return p.failAt(x.loc, "__builtin_shufflevector takes two vectors of one type", none);
        _ = try u.stack.addAll(&.{ first, second });
        for (args[2..]) |a| {
            const n = try constant.integer(p, a);
            if (n < -1 or n >= 2 * @as(i128, t.node(ty).b)) return p.failAt(u.tree(a).loc, "the vectors have no element with this number", none);
            _ = try u.stack.add(a);
        }
        const l = try u.popList(mark);
        return checks.builtinCall(p, x, b, u.list(l), try t.vector(t.node(ty).a, @intCast(args.len - 2), t.isExt(ty)));
    }
    if (args.len != 1) return p.failAt(x.loc, "this built-in function has one argument", none);
    const v = try convert_.rvalue(p, args[0]);
    const ty = u.tree(v).ty;
    if (t.kind(ty) != .vector) return p.failAt(x.loc, "this built-in function takes a vector", none);
    const of = t.node(ty).a;
    if (t.isFloat(of)) switch (b) {
        .__builtin_reduce_max, .__builtin_reduce_min => return elements.extreme(p, v, b == .__builtin_reduce_max, x.loc),
        else => return p.failAt(x.loc, "this built-in function takes a vector of integers", none),
    };
    if (t.kind(of) == .bool) switch (b) {
        .__builtin_reduce_and, .__builtin_reduce_or, .__builtin_reduce_xor => {},
        else => return p.failAt(x.loc, "this built-in function is not for vectors of bool", none),
    };
    return checks.builtinCall(p, x, b, &.{v}, of);
}

// ---- code: elements ----

pub const Vector = struct {
    ty: Type,
    of: Type,
    n: u32,
    size: i64,
    bits: bool,
};
pub fn vectorOf(l: *Lower, ty: Type) lower.Error!Vector {
    const t = &l.u.types;
    const x = t.node(ty).*;
    return .{ .ty = ty.bare(), .of = x.a, .n = x.b, .size = @intCast(try l.sizeOf(x.a)), .bits = t.kind(x.a) == .bool };
}

/// Room for a vector. What belongs to no element is 0.
fn fresh(l: *Lower, v: *const Vector) lower.Error!Ref {
    const r = try l.tempFor(v.ty);
    const size = try l.sizeOf(v.ty);
    if (v.bits or size != @as(u64, @intCast(v.size)) * v.n) try l.clear(r, size);
    return r;
}
/// The bit of element `k` of a mask in its byte. As one number the first element is the lowest bit, or
/// the highest where the high bytes come first.
pub fn bitOf(l: *const Lower, k: u32) u32 {
    return if (l.isBig()) 7 - k % 8 else k % 8;
}
fn lane(l: *Lower, v: *const Vector, r: Ref, k: u32) lower.Error!Value {
    if (!v.bits) return l.read(v.of, at(r, k * v.size));
    const byte = try l.load(.i8, at(r, k / 8), false);
    const n = bitOf(l, k);
    return .{ .v = try l.binc(.@"and", .i8, if (n == 0) byte else try l.binc(.shr, .i8, byte, n), 1) };
}
/// Each element once: the bits of a mask are only added.
fn setLane(l: *Lower, v: *const Vector, r: Ref, k: u32, x: Value) lower.Error!void {
    if (!v.bits) return l.write(v.of, at(r, k * v.size), x);
    const to = at(r, k / 8);
    const n = bitOf(l, k);
    const bit = if (n == 0) x.v else try l.binc(.shl, .i8, x.v, n);
    try l.store(.i8, to, try l.bin(.@"or", .i8, try l.load(.i8, to, false), bit), false);
}

/// A number as another type.
fn scalar(l: *Lower, x: Value, from: Type, to: Type) lower.Error!Value {
    const t = &l.u.types;
    if (t.kind(to) == .bool and t.kind(from) != .bool) return .{ .v = try l.truth(x, l.repOf(from)) };
    return l.convert(x, l.repOf(from), l.repOf(to));
}

/// Elements do not become ints first, and integers wrap around.
fn laneArith(l: *Lower, op: Kind, rep: Rep, a: Value, b: Value) lower.Error!Value {
    if (rep == .wide) {
        var i = rep.wide;
        // The sign only matters for these.
        if (op != .slash and op != .percent and op != .greater_greater) i.signed = false;
        return l.arith(op, .{ .wide = i }, a, b);
    }
    if (rep != .int) return l.arith(op, rep, a, b);
    const own = rep.int;
    const signed = own.signed and (op == .slash or op == .percent or op == .greater_greater);
    const small = own.ty.size() < 4;
    const i: Int = .{ .ty = if (small) .i32 else own.ty, .bits = if (small) 32 else @intCast(own.ty.bits()), .signed = signed };
    const r = try l.intArith(op, i, try l.resize(a.v, own, i.ty), try l.resize(b.v, own, i.ty));
    return .{ .v = try l.resize(r, i, own.ty) };
}

// ---- code: complex numbers ----

/// `im`: none of a real number.
const Num = struct { re: Value, im: ?Value = null };

fn halves(l: *Lower, ty: Type, x: Value) lower.Error!Num {
    if (l.u.types.kind(ty) != .complex) return .{ .re = x };
    const of = l.u.types.node(ty).a;
    return .{ .re = try l.read(of, x.at), .im = try l.read(of, at(x.at, @intCast(try l.sizeOf(of)))) };
}
fn store(l: *Lower, of: Type, to: Ref, re: Value, im: Value) lower.Error!void {
    try l.write(of, to, re);
    try l.write(of, at(to, @intCast(try l.sizeOf(of))), im);
}
fn join(l: *Lower, of: Type, re: Value, im: Value) lower.Error!Value {
    const r = try l.tempFor(try l.u.types.complex(of));
    try store(l, of, r, re, im);
    return .{ .at = r };
}
fn zeroOf(l: *Lower, of: Type) lower.Error!Value {
    return l.convert(.{ .v = try l.con(.i32, 0) }, i32_rep, l.repOf(of));
}

/// A function of compiler-rt for two complex numbers.
fn byLibrary(l: *Lower, comptime what: []const u8, of: Type, xs: [4]Value) lower.Error!Value {
    const rep = l.repOf(of);
    const name: []const u8 = switch (rep) {
        .flt => |t| if (t == .f32) "__" ++ what ++ "sc3" else "__" ++ what ++ "dc3",
        .x87 => "__" ++ what ++ "xc3",
        .quad, .twin => "__" ++ what ++ "tc3",
        else => return l.fail("this operator is not supported yet for these complex numbers"),
    };
    var args: [4]lower.Arg = undefined;
    // Functions in Sig: see twin.sig.
    const own = l.m.arch.isPpc() and rep == .quad;
    for (xs, &args) |x, *a| a.* = .{ .x = x, .t = if (own) try twin.abiOf(l) else try l.abiRep(rep, 0) };
    // On SPARC of 32 bits the library gives back a structure, which is another thing there.
    const result = if (l.m.arch != .sparc and !own) try l.abiType(try l.u.types.complex(of), true) else blk: {
        var t = try l.abiRep(.mem, 2 * try l.sizeOf(of));
        t.aggregate = true;
        break :blk t;
    };
    l.nothrow = true;
    return l.call(.{ .sym = try l.m.library(if (own) try twin.nameOf(l, name) else name) }, false, .mem, result, &args, false, null);
}

fn complexArith(l: *Lower, op: Kind, of: Type, a: Num, b: Num) lower.Error!Value {
    const rep = l.repOf(of);
    switch (op) {
        .plus, .minus => {
            const re = try l.arith(op, rep, a.re, b.re);
            const im = if (a.im) |x| (if (b.im) |y| try l.arith(op, rep, x, y) else x) else if (op == .minus) try l.negate(rep, b.im.?) else b.im.?;
            return join(l, of, re, im);
        },
        .star => {
            const x = a.im orelse return join(l, of, try l.arith(.star, rep, a.re, b.re), try l.arith(.star, rep, a.re, b.im.?));
            const y = b.im orelse return join(l, of, try l.arith(.star, rep, a.re, b.re), try l.arith(.star, rep, x, b.re));
            const re = try l.arith(.minus, rep, try l.arith(.star, rep, a.re, b.re), try l.arith(.star, rep, x, y));
            const im = try l.arith(.plus, rep, try l.arith(.star, rep, a.re, y), try l.arith(.star, rep, x, b.re));
            const r = try join(l, of, re, im);
            if (rep == .int or rep == .wide) return r;
            // Both are no numbers: perhaps there was an infinity, which the library looks for.
            const slow = try l.newBlock();
            const end = try l.newBlock();
            const lost = try l.bin(.@"and", .i8, try l.compare(.bang_equal, rep, re, re), try l.compare(.bang_equal, rep, im, im));
            try l.branch(lost, slow, end, 1);
            l.cur = slow;
            const s = try byLibrary(l, "mul", of, .{ a.re, x, b.re, y });
            try l.copy(r.at, s.at, 2 * try l.sizeOf(of));
            try l.enter(end);
            return r;
        },
        .slash => {
            const x = a.im.?;
            const y = b.im orelse return join(l, of, try laneArith(l, .slash, rep, a.re, b.re), try laneArith(l, .slash, rep, x, b.re));
            if (rep == .int or rep == .wide) {
                const n = try laneArith(l, .plus, rep, try laneArith(l, .star, rep, b.re, b.re), try laneArith(l, .star, rep, y, y));
                const re = try laneArith(l, .plus, rep, try laneArith(l, .star, rep, a.re, b.re), try laneArith(l, .star, rep, x, y));
                const im = try laneArith(l, .minus, rep, try laneArith(l, .star, rep, x, b.re), try laneArith(l, .star, rep, a.re, y));
                return join(l, of, try laneArith(l, .slash, rep, re, n), try laneArith(l, .slash, rep, im, n));
            }
            return byLibrary(l, "div", of, .{ a.re, x, b.re, y });
        },
        else => return error.Unsupported,
    }
}
fn sameNumber(l: *Lower, of: Type, a: Num, b: Num, equal: bool) lower.Error!V {
    const rep = l.repOf(of);
    const re = try l.compare(.equal_equal, rep, a.re, b.re);
    const im = try l.compare(.equal_equal, rep, a.im orelse try zeroOf(l, of), b.im orelse try zeroOf(l, of));
    const same = try l.bin(.@"and", .i8, re, im);
    return if (equal) same else l.cmpc(.eq, .i8, same, 0);
}

// ---- code: operators ----

pub fn unaryCode(l: *Lower, k: Kind, ty: Type, x: Value, result: Type) lower.Error!Value {
    if (k == .plus) return x;
    if (l.u.types.kind(ty) == .complex) {
        const of = l.u.types.node(ty).a;
        const rep = l.repOf(of);
        const n = try halves(l, ty, x);
        // `~`: the conjugate.
        return join(l, of, if (k == .tilde) n.re else try l.negate(rep, n.re), try l.negate(rep, n.im.?));
    }
    const v = try vectorOf(l, ty);
    const m = try vectorOf(l, result);
    if (try x86_vectors.unary(l, k, x.at, &v)) |y| return y;
    const rep = l.repOf(v.of);
    const r = try fresh(l, &m);
    const zero = try zeroOf(l, v.of);
    for (0..v.n) |j| {
        const i: u32 = @intCast(j);
        const e = try lane(l, &v, x.at, i);
        const y: Value = switch (k) {
            .bang => try truthLane(l, &m, try l.compare(.equal_equal, rep, e, zero)),
            .minus => if (rep == .flt) try l.negate(rep, e) else try laneArith(l, .minus, rep, zero, e),
            .tilde => switch (rep) {
                .int => |n| .{ .v = if (v.bits) try l.binc(.xor, .i8, e.v, 1) else try l.un(.not, n.ty, e.v) },
                .wide => .{ .pair = .{ try l.un(.not, .i64, e.pair[0]), try l.un(.not, .i64, e.pair[1]) } },
                else => return error.Unsupported,
            },
            else => return error.Unsupported,
        };
        try setLane(l, &m, r, i, y);
    }
    return .{ .at = r };
}
/// 0 or 1 as an element of a mask.
fn truthLane(l: *Lower, m: *const Vector, c: V) lower.Error!Value {
    if (m.bits) return .{ .v = c };
    switch (l.repOf(m.of)) {
        .int => |i| {
            const x = if (i.ty == .i8) c else try l.conv(.zext, i.ty, .i8, c);
            return .{ .v = try l.bin(.sub, i.ty, try l.con(i.ty, 0), x) };
        },
        .wide => {
            const x = try l.bin(.sub, .i64, try l.con(.i64, 0), try l.conv(.zext, .i64, .i8, c));
            return .{ .pair = .{ x, x } };
        },
        else => return error.Unsupported,
    }
}

pub fn binaryCode(l: *Lower, k: Kind, ta: Type, a: Value, tb: Type, b: Value, result: Type) lower.Error!Value {
    const t = &l.u.types;
    if (t.kind(ta) != .vector) {
        const of = t.node(if (t.kind(ta) == .complex) ta else tb).a;
        const x = try halves(l, ta, a);
        const y = try halves(l, tb, b);
        if (isComparison(k)) return .{ .v = try sameNumber(l, of, x, y, k == .equal_equal) };
        return complexArith(l, k, of, x, y);
    }
    const v = try vectorOf(l, ta);
    const m = try vectorOf(l, result);
    if (try x86_vectors.binary(l, k, a.at, b.at, &v)) |y| return y;
    const rep = l.repOf(v.of);
    if (!v.bits) if (try recipes.binary(l, k, rep, v.n, try l.sizeOf(v.ty), a.at, b.at)) |y| return y;
    const r = try fresh(l, &m);
    for (0..v.n) |j| {
        const i: u32 = @intCast(j);
        const x = try lane(l, &v, a.at, i);
        const y = try lane(l, &v, b.at, i);
        try setLane(l, &m, r, i, if (isComparison(k)) try truthLane(l, &m, try l.compare(k, rep, x, y)) else try laneArith(l, k, rep, x, y));
    }
    return .{ .at = r };
}

/// Whether element `k` of the condition at `r` chooses the first: the highest bit says so in an ext
/// vector, any bit in one of GCC.
fn chooses(l: *Lower, m: *const Vector, r: Ref, k: u32) lower.Error!V {
    if (m.bits) return (try lane(l, m, r, k)).v;
    if (!l.u.types.isExt(m.ty)) return l.truth(try lane(l, m, r, k), l.repOf(m.of));
    const n = @min(m.size, l.word());
    const top = try l.load(.int(@intCast(n)), at(r, k * m.size + (if (l.isBig()) 0 else m.size - n)), false);
    if (n >= 4) return l.cmpc(.slt, .int(@intCast(n)), top, 0);
    return l.cmpc(.slt, .i32, try l.conv(.sext, .i32, .int(@intCast(n)), top), 0);
}
pub fn chooseCode(l: *Lower, x: *const Tree) lower.Error!Value {
    const c = (try l.expr(x.a)).at;
    const a = (try l.expr(x.b)).at;
    const b = (try l.expr(x.c)).at;
    const m = try vectorOf(l, l.u.tree(x.a).ty);
    const v = try vectorOf(l, x.ty);
    const r = try fresh(l, &v);
    for (0..v.n) |j| {
        const k: u32 = @intCast(j);
        const which = try chooses(l, &m, c, k);
        if (v.bits) {
            try setLane(l, &v, r, k, .{ .v = try l.sel(.i8, which, (try lane(l, &v, a, k)).v, (try lane(l, &v, b, k)).v) });
            continue;
        }
        // As whole numbers, whatever the elements are.
        var off: i64 = 0;
        while (off < v.size) {
            var n: i64 = l.word();
            while (n > v.size - off) n = @divExact(n, 2);
            const part: opt.ir.Ty = .int(@intCast(n));
            const place = k * v.size + off;
            try l.store(part, at(r, place), try l.sel(part, which, try l.load(part, at(a, place), false), try l.load(part, at(b, place), false)), false);
            off += n;
        }
    }
    return .{ .at = r };
}

/// `to op= right`; check.sig left the type the operation is done in in `x.c`.
pub fn assignCode(l: *Lower, x: *const Tree, op: Kind, to: LVal, right: Value) lower.Error!void {
    const common: Type = .of(x.c);
    const own = to.ty.bare();
    const old = try convert(l, try l.get(to), own, common, .implicit);
    const y = try binaryCode(l, op, common, old, l.u.tree(x.b).ty, right, common);
    _ = try l.set(to, try convert(l, y, common, own, .implicit));
}

/// `++` and `--` of the variable `p`: every element, but only the real half of a complex number.
/// Gives what it was.
pub fn stepCode(l: *Lower, p: LVal, up: bool) lower.Error!Value {
    const t = &l.u.types;
    const ty = t.unatomic(p.ty).bare();
    const of = t.node(ty).a;
    const old = try l.tempFor(ty);
    const now = (try l.get(p)).at;
    const size = try l.sizeOf(ty);
    if (!try recipes.copy(l, ty, old, now, size)) try l.copy(old, now, size);
    const one = try l.convert(.{ .v = try l.con(.i32, 1) }, i32_rep, l.repOf(of));
    const k: Kind = if (up) .plus else .minus;
    if (t.kind(ty) == .complex) {
        _ = try l.set(p, try binaryCode(l, k, ty, .{ .at = old }, of, one, ty));
    } else _ = try l.set(p, try binaryCode(l, k, ty, .{ .at = old }, ty, try convert(l, one, of, ty, .implicit), ty));
    return .{ .at = old };
}

/// The value of `{a, b}`.
pub fn listCode(l: *Lower, x: *const Tree) lower.Error!Value {
    const t = &l.u.types;
    const xs = l.u.list(x.b);
    if (t.kind(x.ty) == .vector) {
        const w = try vectorOf(l, x.ty);
        if (try x86_vectors.construct(l, &w, xs)) |y| return y;
    }
    const r = try l.tempFor(x.ty);
    try l.clear(r, try l.sizeOf(x.ty));
    if (t.kind(x.ty) == .complex) {
        const of = t.node(x.ty).a;
        const size: i64 = @intCast(try l.sizeOf(of));
        for (xs, 0..) |e, k| try l.write(of, at(r, size * @as(i64, @intCast(k))), try l.expr(e));
        return .{ .at = r };
    }
    const v = try vectorOf(l, x.ty);
    for (xs, 0..) |e, k| try setLane(l, &v, r, @intCast(k), try l.expr(e));
    return .{ .at = r };
}

/// Where `__real__ x` or `__imag__ x` is, for `x` at `r` of type `ty`.
pub fn halfAt(l: *Lower, x: *const Tree, r: Ref) lower.Error!LVal {
    const size: i64 = @intCast(try l.sizeOf(x.ty));
    return .{ .ref = at(r, if (x.sub == @backingInt(Kind.kw___imag__)) size else 0), .ty = x.ty };
}

/// Where `v[i]` is, for `v` at `r`.
pub fn elementAt(l: *Lower, x: *const Tree, r: Ref) lower.Error!LVal {
    const size = try l.sizeOf(x.ty);
    if (try number(l, x.b)) |n| return .{ .ref = at(r, @as(i64, @truncate(n)) *% @as(i64, @intCast(size))), .ty = x.ty };
    const n = try l.toInt(try l.expr(x.b), l.repOf(l.u.tree(x.b).ty), l.ptrDiff());
    return .{ .ref = .{ .p = try l.bin(.add, l.ptr, try l.addr(r), try gen_expr.times(l, n, size)), .loose = r.loose }, .ty = x.ty };
}
fn number(l: *Lower, e: u32) lower.Error!?i128 {
    const v = try l.m.tryValue(e) orelse return null;
    return if (v == .int) v.int else null;
}
/// The value of `v[i]` for a `v` that is no variable, or a mask.
pub fn elementOf(l: *Lower, x: *const Tree) lower.Error!Value {
    const r = (try l.expr(x.a)).at;
    if (l.u.types.kind(x.ty) != .bool) return l.read(x.ty, (try elementAt(l, x, r)).ref);
    const n = try l.toInt(try l.expr(x.b), l.repOf(l.u.tree(x.b).ty), l.ptrDiff());
    const byte = try l.load(.i8, .{ .p = try l.bin(.add, l.ptr, try l.addr(r), try l.binc(.shr, l.ptr, n, 3)) }, false);
    const low = try l.binc(.@"and", l.ptr, n, 7);
    const nth = if (l.isBig()) try l.binc(.xor, l.ptr, low, 7) else low;
    const bit = try l.bin(.shr, .i32, try l.conv(.zext, .i32, .i8, byte), try l.resize(nth, l.ptrInt(), .i32));
    return .{ .v = try l.conv(.trunc, .i8, .i32, try l.binc(.@"and", .i32, bit, 1)) };
}

/// Between types of which one is a vector or complex.
pub fn convert(l: *Lower, x: Value, from: Type, to: Type, kind: unit.CastKind) lower.Error!Value {
    const t = &l.u.types;
    if (from.sameBare(to)) return x;
    const a = t.kind(from);
    const b = t.kind(to);
    if (a == .special or b == .special) return l.read(to.bare(), try l.inMemory(from, x));
    if (b == .complex) {
        const of = t.node(to).a;
        const own = if (a == .complex) t.node(from).a else from;
        const n = try halves(l, from, x);
        return join(l, of, try scalar(l, n.re, own, of), if (n.im) |im| try scalar(l, im, own, of) else try zeroOf(l, of));
    }
    if (a == .complex) {
        const of = t.node(from).a;
        const n = try halves(l, from, x);
        if (b != .bool) return scalar(l, n.re, of, to);
        return .{ .v = try l.bin(.@"or", .i8, try l.truth(n.re, l.repOf(of)), try l.truth(n.im.?, l.repOf(of))) };
    }
    if (kind == .lanes) {
        const v = try vectorOf(l, from);
        const w = try vectorOf(l, to);
        if (try x86_vectors.convert(l, x.at, &v, &w)) |y| return y;
        const r = try fresh(l, &w);
        for (0..v.n) |j| {
            const i: u32 = @intCast(j);
            try setLane(l, &w, r, i, try scalar(l, try lane(l, &v, x.at, i), v.of, w.of));
        }
        return .{ .at = r };
    }
    if (b == .vector and a != .vector and (kind == .implicit or t.isExt(to))) {
        const w = try vectorOf(l, to);
        const e = try scalar(l, x, from, w.of);
        if (try x86_vectors.splat(l, e, &w)) |y| return y;
        const r = try fresh(l, &w);
        for (0..w.n) |i| try setLane(l, &w, r, @intCast(i), e);
        return .{ .at = r };
    }
    // The same bits.
    return l.read(to.bare(), try l.inMemory(from, x));
}

pub fn builtinCode(l: *Lower, x: *const Tree, b: features.Builtin) lower.Error!Value {
    const u = l.u;
    const args = u.list(x.b);
    const v = try vectorOf(l, u.tree(args[0]).ty);
    const first = (try l.expr(args[0])).at;
    if (b == .__builtin_shufflevector) {
        const second = (try l.expr(args[1])).at;
        const w = try vectorOf(l, x.ty);
        if (w.n <= 64) {
            var idx: [64]i32 = undefined;
            for (args[2..], idx[0..w.n]) |e, *o| o.* = @intCast(@max(-1, try number(l, e) orelse return error.Unsupported));
            if (try x86_vectors.shuffle(l, first, second, &v, &w, idx[0..w.n])) |y| return y;
        }
        const r = try fresh(l, &w);
        for (args[2..], 0..) |e, k| {
            const n = try number(l, e) orelse return error.Unsupported;
            // -1: the program does not care.
            const i: u32 = if (n < 0) 0 else @intCast(n);
            try setLane(l, &w, r, @intCast(k), if (i < v.n) try lane(l, &v, first, i) else try lane(l, &v, second, i - v.n));
        }
        return .{ .at = r };
    }
    if (try x86_vectors.reduce(l, @tagName(b)["__builtin_reduce_".len..], first, &v)) |y| return y;
    const rep = l.repOf(v.of);
    var r = try lane(l, &v, first, 0);
    for (1..v.n) |i| {
        const e = try lane(l, &v, first, @intCast(i));
        const op: Kind = switch (b) {
            .__builtin_reduce_add => .plus,
            .__builtin_reduce_mul => .star,
            .__builtin_reduce_and => .amp,
            .__builtin_reduce_or => .pipe,
            .__builtin_reduce_xor => .caret,
            .__builtin_reduce_max, .__builtin_reduce_min => {
                const better = try l.compare(if (b == .__builtin_reduce_max) .greater else .less, rep, r, e);
                r = switch (rep) {
                    .int => |n| .{ .v = try l.sel(n.ty, better, r.v, e.v) },
                    .wide => .{ .pair = .{ try l.sel(.i64, better, r.pair[0], e.pair[0]), try l.sel(.i64, better, r.pair[1], e.pair[1]) } },
                    else => return error.Unsupported,
                };
                continue;
            },
            else => return error.Unsupported,
        };
        r = try laneArith(l, op, rep, r, e);
    }
    return r;
}
