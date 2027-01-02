//! @zpm/cxx: vectors and complex numbers in constants. In a computation they are objects: their
//! elements are cells, and a value of such a type is a temporary that has it. What the operators
//! mean is said in vectors.sig.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const features = @import("features.sig");
const vectors = @import("vectors.sig");
const memory = @import("memory.sig");
const constant = @import("constant.sig");

const none = base.none;
const Error = base.Error;
const Kind = lex.Kind;
const Type = types.Type;
const Tree = unit.Tree;
const Address = constant.Address;
const Value = constant.Value;
const Runner = constant.Runner;

const not_constant = "this is no constant";

/// Whether an object of this type has more than one cell.
pub fn isObject(t: *const types.Types, ty: Type) bool {
    return switch (t.kind(ty)) {
        .record, .array, .vector, .complex => true,
        .atomic => isObject(t, t.node(ty).a),
        else => false,
    };
}
/// An _Atomic object with more than one cell is here what its value is: nobody else can see it change.
pub fn valueType(t: *const types.Types, ty: Type) Type {
    return if (t.kind(ty) == .atomic and isObject(t, ty)) t.node(ty).a.bare() else ty;
}

/// How the elements lie. Those of a complex number are its two halves.
pub const Lanes = struct {
    of: Type,
    n: u32,
    size: u64 = 0,
    /// One bit each.
    bits: bool = false,
    big: bool = false,

    pub fn get(u: *unit.Unit, ty_: Type, where: u32) Error!Lanes {
        const t = &u.types;
        const x = t.node(t.unatomic(ty_)).*;
        const of = x.a.bare();
        if (x.kind == .complex) return .{ .of = of, .n = 2, .size = (try layout.sizeOf(u, of, where)).size };
        if (t.kind(of) == .bool) return .{ .of = of, .n = x.b, .bits = true, .big = u.target.isBig() };
        return .{ .of = of, .n = x.b, .size = (try layout.sizeOf(u, of, where)).size };
    }
    /// Bits from the start to element `k`. Bits of memory are counted from the highest of a byte where bytes are.
    pub fn place(v: *const Lanes, k: u32) u64 {
        if (!v.bits) return k * v.size * 8;
        return if (v.big) k ^ 7 else k;
    }
    pub fn at(v: *const Lanes, a: Address, k: u32) Address {
        const p = v.place(k);
        var b = a.plus(p / 8);
        b.bit = @intCast(p % 8);
        return b;
    }
};

fn lanesOf(r: *Runner, i: u32, ty: Type) Error!Lanes {
    return .get(r.p.u, ty, r.p.u.tree(i).loc);
}
fn lane(r: *Runner, i: u32, v: *const Lanes, a: Address, k: u32) Error!Value {
    return r.load(i, .{ .address = v.at(a, k) }, v.of);
}
fn setLane(r: *Runner, i: u32, v: *const Lanes, a: Address, k: u32, x: Value) Error!void {
    return r.store(i, .{ .address = v.at(a, k) }, v.of, x);
}
fn addressOf(r: *Runner, i: u32, v: Value) Error!Address {
    return if (v == .address) v.address else r.fail(i, not_constant);
}
fn typeOf(r: *const Runner, i: u32) Type {
    return r.p.u.types.unatomic(r.p.u.tree(i).ty);
}

/// The elements at `from`, one by one.
pub fn copy(r: *Runner, i: u32, to: Address, from: Address, ty: Type) Error!void {
    const v = try lanesOf(r, i, ty);
    for (0..v.n) |k| try setLane(r, i, &v, to, @intCast(k), try lane(r, i, &v, from, @intCast(k)));
}
pub fn clear(r: *Runner, i: u32, to: Address, ty: Type) Error!void {
    const v = try lanesOf(r, i, ty);
    const zero = try r.zero(i, v.of);
    for (0..v.n) |k| try setLane(r, i, &v, to, @intCast(k), zero);
}

/// Computes the prvalue `t`, tree `i`, into the new object at `to`.
pub fn make(r: *Runner, i: u32, t: *const Tree, to: Address) Error!void {
    const u = r.p.u;
    const ty = t.ty;
    switch (t.op) {
        .braced => {
            const v = try lanesOf(r, i, ty);
            const zero = try r.zero(i, v.of);
            const n = u.list(t.b).len;
            for (0..v.n) |k| try setLane(r, i, &v, to, @intCast(k), if (k < n) try r.eval(u.list(t.b)[k]) else zero);
            return;
        },
        .call => {
            const f = u.tree(t.a).*;
            if (f.op != .nothing) {
                _ = try r.call(i, t, to);
                return;
            }
            const b: features.Builtin = @fromBackingInt(@as(u8, @intCast(f.a)));
            if (b == .__builtin_shufflevector) return shuffle(r, i, t, to);
            if (b == .general_function) {
                _ = try elementwise(r, i, t, to);
                return;
            }
            return r.fail(i, "this function is no constant");
        },
        .statement_expr => {
            const mark = r.p.locals.len;
            try r.statements(i, t);
            try copy(r, i, to, try addressOf(r, i, try r.eval(t.a)), ty);
            return r.end(i, mark);
        },
        .conditional => {
            if (vectors.isWide(&u.types, typeOf(r, t.a))) return choose(r, i, t, to);
            const v = try r.eval(if (try r.truthOf(t.a)) t.b else t.c);
            return copy(r, i, to, try addressOf(r, i, v), ty);
        },
        .default_arg => return copy(r, i, to, try addressOf(r, i, try r.eval(u.decl(t.a).init)), ty),
        .unary => return unary(r, i, t, to),
        .postfix => {
            const a = try addressOf(r, i, try r.eval(t.a));
            try copy(r, i, to, a, ty);
            return step(r, i, a, ty, t.sub == @backingInt(Kind.plus_plus));
        },
        .binary => {
            const a = try r.eval(t.a);
            const b = try r.eval(t.b);
            const k: Kind = @fromBackingInt(t.sub);
            if (k == .comma) return copy(r, i, to, try addressOf(r, i, b), ty);
            return binary(r, i, k, a, typeOf(r, t.a), b, typeOf(r, t.b), ty, to);
        },
        .cast => {
            const kind: unit.CastKind = @fromBackingInt(t.sub);
            if (kind == .bit) {
                _ = try memory.bitCast(r, i, t, to);
                return;
            }
            const from = u.tree(t.a).*;
            var v = try r.eval(t.a);
            if (from.category != .prvalue) v = try r.load(t.a, v, from.ty);
            return convert(r, i, v, u.types.unatomic(from.ty), ty, kind, to);
        },
        else => return r.fail(i, not_constant),
    }
}

/// `v[k]`: where it is, or its value when `v` is one or a mask.
pub fn index(r: *Runner, i: u32, t: *const Tree) Error!Value {
    const a = try addressOf(r, i, try r.eval(t.a));
    const k = try r.eval(t.b);
    const v = try lanesOf(r, i, typeOf(r, t.a));
    if (k != .int or k.int < 0 or k.int >= v.n) return r.fail(i, "the vector has no element with this number");
    if (t.category == .prvalue) return lane(r, i, &v, a, @intCast(k.int));
    return .{ .address = v.at(a, @intCast(k.int)) };
}
/// `__real__ x` and `__imag__ x` for the complex `x` at `v`.
pub fn half(r: *Runner, i: u32, t: *const Tree, x: Value) Error!Value {
    const v = try lanesOf(r, i, typeOf(r, t.a));
    const at: Value = .{ .address = v.at(try addressOf(r, i, x), if (t.sub == @backingInt(Kind.kw___imag__)) 1 else 0) };
    return if (t.category == .prvalue) r.load(i, at, v.of) else at;
}

/// `++` and `--`: every element, but only the real half of a complex number.
pub fn step(r: *Runner, i: u32, a: Address, ty: Type, up: bool) Error!void {
    const v = try lanesOf(r, i, ty);
    const n = if (r.p.u.types.kind(ty) == .complex) 1 else v.n;
    const one: Value = if (r.p.u.types.isFloat(v.of)) .{ .real = 1 } else .{ .int = 1 };
    for (0..n) |k| try setLane(r, i, &v, a, @intCast(k), try r.arithmetic(i, if (up) .plus else .minus, try lane(r, i, &v, a, @intCast(k)), one, v.of, v.of));
}

/// 0 or 1 as an element of a mask.
fn truth(v: *const Lanes, x: bool) Value {
    return .{ .int = if (!x) 0 else if (v.bits) 1 else -1 };
}

fn unary(r: *Runner, i: u32, t: *const Tree, to: Address) Error!void {
    const p = r.p;
    const k: Kind = @fromBackingInt(t.sub);
    const ty = typeOf(r, t.a);
    const a = try addressOf(r, i, try r.eval(t.a));
    if (k == .plus) return copy(r, i, to, a, ty);
    const v = try lanesOf(r, i, ty);
    const m = try lanesOf(r, i, t.ty);
    const complex = p.u.types.kind(ty) == .complex;
    for (0..v.n) |n| {
        const j: u32 = @intCast(n);
        const x = try lane(r, i, &v, a, j);
        // `~`: the conjugate.
        const op: Kind = if (!complex or k == .minus) k else if (j == 0) .plus else .minus;
        const y: Value = switch (op) {
            .plus => x,
            .minus => switch (x) {
                .int => |e| try r.whole(i, v.of, -%e),
                .real => |e| .{ .real = -e },
                else => return r.fail(i, not_constant),
            },
            .tilde => if (x != .int) return r.fail(i, not_constant) else if (v.bits) .{ .int = 1 - x.int } else .{ .int = constant.wrap(p, v.of, ~x.int) },
            .bang => switch (x) {
                .int => |e| truth(&m, e == 0),
                .real => |e| truth(&m, e == 0),
                else => return r.fail(i, not_constant),
            },
            else => return r.fail(i, not_constant),
        };
        try setLane(r, i, &m, to, j, y);
    }
}

/// `a op b` into `to`.
pub fn binary(r: *Runner, i: u32, k: Kind, a: Value, ta: Type, b: Value, tb: Type, result: Type, to: Address) Error!void {
    const t = &r.p.u.types;
    if (t.kind(result) == .complex) return complexArith(r, i, k, try numberOf(r, i, a, ta), try numberOf(r, i, b, tb), result, to);
    const v = try lanesOf(r, i, ta);
    const m = try lanesOf(r, i, result);
    const x = try addressOf(r, i, a);
    const y = try addressOf(r, i, b);
    for (0..v.n) |n| {
        const j: u32 = @intCast(n);
        const e = try r.arithmetic(i, k, try lane(r, i, &v, x, j), try lane(r, i, &v, y, j), v.of, v.of);
        try setLane(r, i, &m, to, j, if (!vectors.isComparison(k)) e else if (e == .int) truth(&m, e.int != 0) else return r.fail(i, not_constant));
    }
}

/// `a op= b` for the `a` at `to`; check.sig left the type the operation is done in in `t.c`.
pub fn assign(r: *Runner, i: u32, t: *const Tree, op: Kind, to: Value, right: Value) Error!void {
    const own = typeOf(r, t.a).bare();
    const common: Type = .of(t.c);
    const at = try addressOf(r, i, to);
    var old = try r.load(t.a, to, own);
    if (!own.sameBare(common)) {
        const c = try r.newLocal(t.loc, none, common.bare());
        try convert(r, i, old, own, common, .implicit, c);
        old = .{ .address = c };
    }
    const y = try r.newLocal(t.loc, none, common.bare());
    try binary(r, i, op, old, common, right, typeOf(r, t.b), common, y);
    return convert(r, i, .{ .address = y }, common, own, .implicit, at);
}

fn choose(r: *Runner, i: u32, t: *const Tree, to: Address) Error!void {
    const tc = typeOf(r, t.a);
    const m = try lanesOf(r, i, tc);
    const v = try lanesOf(r, i, t.ty);
    const c = try addressOf(r, i, try r.eval(t.a));
    const a = try addressOf(r, i, try r.eval(t.b));
    const b = try addressOf(r, i, try r.eval(t.c));
    for (0..v.n) |n| {
        const j: u32 = @intCast(n);
        const x = try lane(r, i, &m, c, j);
        if (x != .int) return r.fail(i, not_constant);
        // The highest bit in an ext vector, any bit in one of GCC.
        const first = if (m.bits or !r.p.u.types.isExt(tc)) x.int != 0 else (x.int >> @intCast(m.size * 8 - 1)) & 1 != 0;
        try setLane(r, i, &v, to, j, try lane(r, i, &v, if (first) a else b, j));
    }
}

// ---- complex numbers ----

/// `im`: none of a real number.
const Num = struct { re: Value, im: ?Value = null };

fn numberOf(r: *Runner, i: u32, x: Value, ty: Type) Error!Num {
    if (r.p.u.types.kind(ty) != .complex) return .{ .re = x };
    const v = try lanesOf(r, i, ty);
    const a = try addressOf(r, i, x);
    return .{ .re = try lane(r, i, &v, a, 0), .im = try lane(r, i, &v, a, 1) };
}

/// Whether two numbers, of which one is complex, are equal. `of`: the type of a half.
pub fn same(r: *Runner, i: u32, a: Value, ta: Type, b: Value, tb: Type) Error!bool {
    const t = &r.p.u.types;
    const of = t.node(if (t.kind(ta) == .complex) ta else tb).a;
    const x = try numberOf(r, i, a, ta);
    const y = try numberOf(r, i, b, tb);
    const zero = try r.zero(i, of);
    const re = try r.arithmetic(i, .equal_equal, x.re, y.re, of, .basic(.bool));
    const im = try r.arithmetic(i, .equal_equal, x.im orelse zero, y.im orelse zero, of, .basic(.bool));
    if (re != .int or im != .int) return r.fail(i, not_constant);
    return re.int != 0 and im.int != 0;
}

fn complexArith(r: *Runner, i: u32, op: Kind, a: Num, b: Num, ty: Type, to: Address) Error!void {
    const v = try lanesOf(r, i, ty);
    const of = v.of;
    const c: Calc = .{ .r = r, .i = i, .of = of };
    var re: Value = undefined;
    var im: Value = undefined;
    switch (op) {
        .plus, .minus => {
            re = try c.do(op, a.re, b.re);
            im = if (a.im) |x| (if (b.im) |y| try c.do(op, x, y) else x) else if (op == .minus) try c.negated(b.im orelse return r.fail(i, not_constant)) else b.im orelse return r.fail(i, not_constant);
        },
        .star => if (a.im) |x| {
            if (b.im) |y| {
                re = try c.do(.minus, try c.do(.star, a.re, b.re), try c.do(.star, x, y));
                im = try c.do(.plus, try c.do(.star, a.re, y), try c.do(.star, x, b.re));
                try c.found(re, im);
            } else {
                re = try c.do(.star, a.re, b.re);
                im = try c.do(.star, x, b.re);
            }
        } else {
            re = try c.do(.star, a.re, b.re);
            im = try c.do(.star, a.re, b.im orelse return r.fail(i, not_constant));
        },
        .slash => {
            const x = a.im orelse return r.fail(i, not_constant);
            if (b.im) |y| {
                // As compiler-rt does it: the divisor is brought near 1 first.
                var d: [2]Value = .{ b.re, y };
                var scale: i32 = 0;
                if (b.re == .real and y == .real) {
                    const most = @max(@abs(b.re.real), @abs(y.real));
                    if (!std.math.isFinite(most) or std.math.isNan(b.re.real) or std.math.isNan(y.real)) return r.fail(i, "this quotient is not computed in a constant");
                    if (most == 0) return r.fail(i, "a division by zero");
                    scale = std.math.ilogb(most);
                    d = .{ c.scaled(b.re.real, -scale), c.scaled(y.real, -scale) };
                }
                const n = try c.do(.plus, try c.do(.star, d[0], d[0]), try c.do(.star, d[1], d[1]));
                re = try c.do(.slash, try c.do(.plus, try c.do(.star, a.re, d[0]), try c.do(.star, x, d[1])), n);
                im = try c.do(.slash, try c.do(.minus, try c.do(.star, x, d[0]), try c.do(.star, a.re, d[1])), n);
                if (re == .real and im == .real) {
                    const parts = [2]f128{ re.real, im.real };
                    re = c.scaled(parts[0], -scale);
                    im = c.scaled(parts[1], -scale);
                }
                try c.found(re, im);
            } else {
                re = try c.do(.slash, a.re, b.re);
                im = try c.do(.slash, x, b.re);
            }
        },
        else => return r.fail(i, not_constant),
    }
    try setLane(r, i, &v, to, 0, re);
    return setLane(r, i, &v, to, 1, im);
}

const Calc = struct {
    r: *Runner,
    i: u32,
    of: Type,

    fn do(c: *const Calc, op: Kind, a: Value, b: Value) Error!Value {
        return c.r.arithmetic(c.i, op, a, b, c.of, c.of);
    }
    fn negated(c: *const Calc, x: Value) Error!Value {
        return switch (x) {
            .int => |n| c.r.whole(c.i, c.of, -%n),
            .real => |n| .{ .real = -n },
            else => c.r.fail(c.i, not_constant),
        };
    }
    /// `x` times 2 to the `n`.
    fn scaled(c: *const Calc, x: f128, n: i32) Value {
        return .{ .real = c.r.round(c.of, std.math.scalbn(x, n)) };
    }
    /// Where both are no numbers there may have been an infinity, which the library looks for.
    fn found(c: *const Calc, re: Value, im: Value) Error!void {
        if (re == .real and im == .real and std.math.isNan(re.real) and std.math.isNan(im.real)) return c.r.fail(c.i, "this product or quotient of complex numbers is not computed in a constant");
    }
};

// ---- conversions ----

/// The value `x` of type `from` as a `to`, a vector or complex, at `at`.
fn convert(r: *Runner, i: u32, x: Value, from: Type, to_: Type, kind: unit.CastKind, at: Address) Error!void {
    const t = &r.p.u.types;
    const to = t.unatomic(to_);
    if (from.sameBare(to)) return copy(r, i, at, try addressOf(r, i, x), to);
    const w = try lanesOf(r, i, to);
    if (t.kind(to) == .complex) {
        const own = if (t.kind(from) == .complex) t.node(from).a else from;
        const n = try numberOf(r, i, x, from);
        try setLane(r, i, &w, at, 0, try r.convert(i, n.re, own, w.of));
        return setLane(r, i, &w, at, 1, if (n.im) |im| try r.convert(i, im, own, w.of) else try r.zero(i, w.of));
    }
    if (kind == .lanes) {
        const v = try lanesOf(r, i, from);
        const a = try addressOf(r, i, x);
        for (0..w.n) |k| try setLane(r, i, &w, at, @intCast(k), try r.convert(i, try lane(r, i, &v, a, @intCast(k)), v.of, w.of));
        return;
    }
    if (t.kind(from) != .vector and (kind == .implicit or t.isExt(to))) {
        const e = try r.convert(i, x, from, w.of);
        for (0..w.n) |k| try setLane(r, i, &w, at, @intCast(k), e);
        return;
    }
    _ = try memory.sameBits(r, i, x, from, to, at);
}

/// The vector or complex value `x` as a number.
pub fn number(r: *Runner, i: u32, x: Value, from: Type, to: Type) Error!Value {
    const t = &r.p.u.types;
    if (t.kind(from) == .vector) return memory.sameBits(r, i, x, from, to, null);
    if (t.kind(from) != .complex) return r.fail(i, not_constant);
    const of = t.node(from).a;
    const n = try numberOf(r, i, x, from);
    if (t.kind(to) != .bool) return r.convert(i, n.re, of, to);
    const re = try r.convert(i, n.re, of, to);
    const im = try r.convert(i, n.im orelse return r.fail(i, not_constant), of, to);
    if (re != .int or im != .int) return r.fail(i, not_constant);
    return .{ .int = re.int | im.int };
}

// ---- built-in functions ----

fn shuffle(r: *Runner, i: u32, t: *const Tree, to: Address) Error!void {
    const u = r.p.u;
    const l = t.b;
    const ty = typeOf(r, u.list(l)[0]);
    const v = try lanesOf(r, i, ty);
    const w = try lanesOf(r, i, t.ty);
    const a = try addressOf(r, i, try r.eval(u.list(l)[0]));
    const b = try addressOf(r, i, try r.eval(u.list(l)[1]));
    for (2..u.list(l).len) |k| {
        const n = try r.eval(u.list(l)[k]);
        if (n != .int) return r.fail(i, not_constant);
        // -1: the program does not care.
        const j: u32 = if (n.int < 0) 0 else if (n.int < 2 * @as(i128, v.n)) @intCast(n.int) else return r.fail(i, not_constant);
        try setLane(r, i, &w, to, @intCast(k - 2), if (j < v.n) try lane(r, i, &v, a, j) else try lane(r, i, &v, b, j - v.n));
    }
}

/// The simple ones of the `__builtin_elementwise_` functions of x86_vectors.sig: of numbers their
/// value, of vectors in the new object at `to`.
pub fn elementwise(r: *Runner, i: u32, t: *const Tree, to: ?Address) Error!Value {
    const u = r.p.u;
    const no = "this function is no constant";
    const what = std.mem.cutPrefix(u8, u.text(u.tree(t.a).b), "__builtin_elementwise_") orelse return r.fail(i, no);
    const n = u.list(t.b).len;
    if (n == 0 or n > 2) return r.fail(i, no);
    var x: [2]Value = undefined;
    for (0..n) |k| x[k] = try r.eval(u.list(t.b)[k]);
    const ty = u.types.unatomic(t.ty);
    if (u.types.kind(ty) != .vector) return each(r, i, what, x[0..n], ty.bare());
    const v = try lanesOf(r, i, ty);
    const place = to orelse return r.fail(i, no);
    for (0..v.n) |j| {
        var e: [2]Value = undefined;
        for (0..n) |k| e[k] = try lane(r, i, &v, try addressOf(r, i, x[k]), @intCast(j));
        try setLane(r, i, &v, place, @intCast(j), try each(r, i, what, e[0..n], v.of));
    }
    return .nothing;
}
fn each(r: *Runner, i: u32, what: []const u8, x: []const Value, ty: Type) Error!Value {
    const u = r.p.u;
    const Which = enum { max, min, abs, add_sat, sub_sat, popcount };
    const no = "this function is no constant";
    const w = std.meta.stringToEnum(Which, what) orelse return r.fail(i, no);
    if (x.len != @as(usize, if (w == .abs or w == .popcount) 1 else 2)) return r.fail(i, no);
    for (x) |e| if (std.meta.activeTag(e) != std.meta.activeTag(x[0])) return r.fail(i, not_constant);
    switch (x[0]) {
        .real => |a| switch (w) {
            .abs => return .{ .real = @abs(a) },
            .max, .min => {
                const b = x[1].real;
                // One that is no number loses.
                const first = std.math.isNan(b) or (if (w == .max) a > b else a < b);
                return .{ .real = if (first) a else b };
            },
            else => return r.fail(i, no),
        },
        .int => |a| {
            const bits = u.types.intBits(ty);
            if (bits == 0 or bits > 64) return r.fail(i, no);
            const signed = u.types.isSigned(ty);
            const high = (@as(i128, 1) << @intCast(if (signed) bits - 1 else bits)) - 1;
            const low: i128 = if (signed) -high - 1 else 0;
            const y: i128 = switch (w) {
                .abs => if (a < 0) -a else a,
                .popcount => @popCount(@as(u128, @bitCast(a)) & ((@as(u128, 1) << @intCast(bits)) - 1)),
                .max => @max(a, x[1].int),
                .min => @min(a, x[1].int),
                .add_sat => std.math.clamp(a + x[1].int, low, high),
                .sub_sat => std.math.clamp(a - x[1].int, low, high),
            };
            return .{ .int = constant.wrap(r.p, ty, y) };
        },
        else => return r.fail(i, not_constant),
    }
}

/// The `__builtin_reduce_` functions; null for others.
pub fn reduce(r: *Runner, i: u32, t: *const Tree, b: features.Builtin) Error!?Value {
    const u = r.p.u;
    const op: Kind = switch (b) {
        .__builtin_reduce_add => .plus,
        .__builtin_reduce_mul => .star,
        .__builtin_reduce_and => .amp,
        .__builtin_reduce_or => .pipe,
        .__builtin_reduce_xor => .caret,
        .__builtin_reduce_max => .greater,
        .__builtin_reduce_min => .less,
        else => return null,
    };
    const e = u.list(t.b)[0];
    const v = try lanesOf(r, i, typeOf(r, e));
    const a = try addressOf(r, i, try r.eval(e));
    var x = try lane(r, i, &v, a, 0);
    for (1..v.n) |k| {
        const y = try lane(r, i, &v, a, @intCast(k));
        switch (op) {
            .greater, .less => {
                const better = try r.arithmetic(i, op, x, y, v.of, .basic(.bool));
                if (better != .int) return r.fail(i, not_constant);
                if (better.int == 0) x = y;
            },
            // These wrap around.
            .plus, .star => if (x == .int and y == .int) {
                const n = if (op == .plus) x.int +% y.int else x.int *% y.int;
                x = .{ .int = constant.wrap(r.p, v.of, n) };
            } else return r.fail(i, not_constant),
            else => x = try r.arithmetic(i, op, x, y, v.of, v.of),
        }
    }
    return x;
}
