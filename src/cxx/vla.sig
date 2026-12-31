//! @zpm/cxx: arrays of C whose length is known when the program runs.
//!
//! The length is a hidden variable, which is made where the type is written: in front of the variable
//! that is declared with it, in front of the body of a function for a parameter, or inside of the
//! expression with a cast or `sizeof`. The type names that variable (`Types.arrayVariable`); whoever
//! asks for its size without knowing about this gets the error of an array of unknown length.
//!
//! Arithmetic with pointers to such arrays becomes arithmetic with pointers to what is in them, as
//! `*(T (*)[n])((T *)p + i * n)`. So only the variables themselves are new to lower.sig: their memory
//! is taken from the stack, and given back at the end of the block.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const layout = @import("layout.sig");
const convert_ = @import("convert.sig");
const constant = @import("constant.sig");
const exprs = @import("expr.sig");
const checks = @import("check.sig");
const comparisons = @import("compare.sig");
const gnu = @import("gnu.sig");
const lower = @import("lower.sig");
const Kind = @import("lex.sig").Kind;

const none = base.none;
const Error = base.Error;
const Type = types.Type;
const Tree = unit.Tree;
const Parser = parser.Parser;
const Lower = lower.Lower;

/// What becomes of a length that is no constant: an error, a variable of the scope at hand, or one
/// that `finish` puts into the expression.
pub const Mode = enum { refuse, declare, aside };

/// `Decl.a` of the variables with lengths.
pub const mark = 0x6c656e;

pub fn isLength(u: *const unit.Unit, d: u32) bool {
    const x = u.decl(d);
    return x.kind == .variable and x.a == mark and x.name == none;
}

/// The variable with the length `e` of an array; null when it is a constant, or must be one.
pub fn length(p: *Parser, e: u32, where: u32) Error!?u32 {
    const u = p.u;
    if (p.lengths == .refuse) return null;
    const ty = u.tree(e).ty;
    if (!u.types.isInteger(ty) and u.types.kind(ty) != .enum_) return p.failAt(where, "the length of an array is an integer", none);
    if (try gnu.number(p, e) != null) return null;
    const own = u.types.sizeType();
    const x: unit.Decl = .{
        .kind = .variable,
        .loc = where,
        .scope = p.scope,
        .ty = own,
        // A negative one is negative first.
        .init = try cast(p, try cast(p, e, u.types.differenceType(), where), own, where),
        .a = mark,
        .flags = .{ .defined = true, .used = true },
    };
    if (p.lengths == .declare) return try u.declare(x);
    if (p.nlengths == p.length_list.len) return p.failAt(where, "a type with this many lengths that are not constant is not supported", none);
    const d = try u.declareUnnamed(x);
    p.length_list[p.nlengths] = d;
    p.nlengths += 1;
    return d;
}

// ---- types inside of expressions ----

pub const Saved = struct { mode: Mode, n: u32 };

/// Before the name of a type in an expression.
pub fn begin(p: *Parser) Saved {
    const s: Saved = .{ .mode = p.lengths, .n = p.nlengths };
    if (p.u.options.c) p.lengths = .aside;
    return s;
}
/// Behind it. When it was no type after all, what it left is forgotten.
pub fn end(p: *Parser, s: *const Saved, was_type: bool) void {
    p.lengths = s.mode;
    if (!was_type) p.nlengths = s.n;
}
/// The expression `e` with that type; its lengths are computed first.
pub fn finish(p: *Parser, s: *const Saved, e: u32, where: u32) Error!u32 {
    if (p.nlengths == s.n) return e;
    var ds: [16]u32 = undefined;
    const list = p.length_list[s.n..p.nlengths];
    @memcpy(ds[0..list.len], list);
    p.nlengths = s.n;
    try checks.settle(p, e);
    return p.make(try comparisons.withVariables(p, ds[0..list.len], e, where));
}

// ---- small trees ----

fn cast(p: *Parser, e: u32, ty: Type, where: u32) Error!u32 {
    const c = try p.make(.{ .op = .cast, .sub = @backingInt(unit.CastKind.c_style), .a = e, .ty = ty, .loc = where });
    try checks.settle(p, c);
    return c;
}

/// How many `T` are in a `T [n][3]`, as an `as`.
fn count(p: *Parser, ty: Type, as: Type, where: u32) Error!u32 {
    const u = p.u;
    var fixed: u64 = 1;
    var n: u32 = none;
    var x = ty;
    while (u.types.kind(x) == .array) : (x = u.types.node(x).a) {
        const y = u.types.node(x).*;
        if (!y.flags.unknown) {
            fixed = std.math.mul(u64, fixed, u.types.arrayLen(x)) catch return p.failAt(where, "the array is too large", none);
            continue;
        }
        if (!y.flags.by_expr) return p.failAt(where, "an array of unknown length has no size", none);
        const k = try cast(p, try checks.nameOf(p, y.b, where), as, where);
        n = if (n == none) k else try comparisons.infix(p, .star, n, k, where);
    }
    const rest = try exprs.integer(p, where, fixed, as);
    if (n == none) return rest;
    return if (fixed == 1) n else comparisons.infix(p, .star, n, rest, where);
}

/// The pointer type `ty` with what is in the arrays in place of them.
fn flat(p: *Parser, ty: Type) Error!Type {
    const t = &p.u.types;
    return t.pointer(t.cvOf(t.pointee(ty)));
}

// ---- expressions ----

/// The size of the array type `ty`.
pub fn size(p: *Parser, ty: Type, where: u32) Error!u32 {
    const u = p.u;
    const as = u.types.sizeType();
    const one = (try layout.sizeOf(u, u.types.cvOf(ty), where)).size;
    const n = try count(p, ty, as, where);
    return if (one == 1) n else comparisons.infix(p, .star, n, try exprs.integer(p, where, one, as), where);
}

/// `sizeof`, of a type or an expression whose type is such an array.
pub fn sizeOf(p: *Parser, x: *const Tree, ty: Type) Error!Tree {
    // C computes the operand here, which must not be forgotten when it does something.
    if (x.op == .sizeof_value and !isPure(p.u, x.a)) return p.failAt(x.loc, "sizeof an array of variable length that an expression with effects gives is not supported", none);
    return p.u.tree(try size(p, ty, x.loc)).*;
}
fn isPure(u: *const unit.Unit, e: u32) bool {
    const x = u.tree(e);
    return switch (x.op) {
        .name, .int, .string => true,
        .paren, .cast => isPure(u, x.a),
        .member => isPure(u, x.a),
        .unary => switch (@as(Kind, @fromBackingInt(x.sub))) {
            .plus_plus, .minus_minus => false,
            else => isPure(u, x.a),
        },
        .binary => isPure(u, x.a) and isPure(u, x.b),
        else => false,
    };
}

/// Whether the pointer type `ty` leads to such an array.
pub fn isPointer(t: *const types.Types, ty: Type) bool {
    return t.kind(ty) == .pointer and t.isVariable(t.pointee(ty));
}

/// `a + b` and `a - b`: the settled pointer `a` leads to such an array, and `b` is an integer.
pub fn moved(p: *Parser, k: Kind, a: u32, b: u32, where: u32) Error!Tree {
    const u = p.u;
    const ty = u.tree(a).ty.bare();
    const as = u.types.differenceType();
    const n = try comparisons.infix(p, .star, try cast(p, b, as, where), try count(p, u.types.pointee(ty), as, where), where);
    const sum = try comparisons.infix(p, k, try cast(p, a, try flat(p, ty), where), n, where);
    return u.tree(try cast(p, sum, ty, where)).*;
}

/// `a - b` of two such pointers.
pub fn difference(p: *Parser, a: u32, b: u32, where: u32) Error!Tree {
    const u = p.u;
    const ty = u.tree(a).ty.bare();
    const plain = try flat(p, ty);
    const d = try comparisons.infix(p, .minus, try cast(p, a, plain, where), try cast(p, b, plain, where), where);
    // Of two arrays of the same type: one of them says how long they are.
    const of = if (u.types.isVariable(u.types.pointee(ty))) ty else u.tree(b).ty.bare();
    return u.tree(try comparisons.infix(p, .slash, d, try count(p, u.types.pointee(of), u.types.differenceType(), where), where)).*;
}

/// `a += b`, `a -= b`, `++a`, `a--`: `b` is none for 1, and `k` is `+` or `-`. `after`: the value
/// is the one from before.
pub fn stepped(p: *Parser, k: Kind, a: u32, b: u32, after: bool, where: u32) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const own = u.tree(a).ty;
    if (t.kind(own) == .atomic) return p.failAt(where, "this operator of an _Atomic pointer to an array of variable length is not supported", none);
    const as = t.differenceType();
    // The variable as one of the other type: it is computed once.
    const at = try p.make(.{ .op = .unary, .sub = @backingInt(Kind.amp), .a = a, .loc = where, .flags = .{ .alt = true } });
    try checks.settle(p, at);
    const there = try cast(p, at, try t.pointer(try t.withCv(try flat(p, own), false, own.is_volatile)), where);
    const place = try p.make(.{ .op = .unary, .sub = @backingInt(Kind.star), .a = there, .loc = where });
    try checks.settle(p, place);
    var n = try count(p, t.pointee(own), as, where);
    if (b != none) n = try comparisons.infix(p, .star, try cast(p, b, as, where), n, where);
    const e = try p.make(.{ .op = .assign, .sub = @backingInt(if (k == .plus) Kind.plus_equal else Kind.minus_equal), .a = place, .b = n, .loc = where });
    try checks.settle(p, e);
    const v = if (after) try comparisons.infix(p, if (k == .plus) .minus else .plus, e, try count(p, t.pointee(own), as, where), where) else e;
    return u.tree(try cast(p, v, own.bare(), where)).*;
}

// ---- variables ----

/// Whether a variable of this type can be declared here.
pub fn checkDeclared(p: *Parser, ty: Type, flags: unit.DeclFlags, local: bool, where: u32) Error!void {
    const t = &p.u.types;
    if (!t.isModified(ty)) return;
    if (!local or flags.@"extern") return p.failAt(where, "a type with a length that is not constant needs a block around it", none);
    if (t.isVariable(ty) and (flags.static or flags.thread_local)) return p.failAt(where, "an array whose length is not constant lives in its block", none);
}

/// The variable `v` of such a type, without a value or with `form`: its `init` is its size.
pub fn declare(p: *Parser, v: u32, has_value: bool, where: u32) Error!void {
    const u = p.u;
    if (has_value) return p.failAt(where, "a value for an array whose length is not constant is not supported", none);
    const n = try size(p, u.decl(v).ty, where);
    u.decl(v).init = n;
}

/// The length `d` has been computed: -fsanitize=vla-bound.
pub fn checkLength(l: *Lower, d: u32) lower.Error!void {
    const at = try l.localRef(d) orelse return;
    const v = try l.load(l.ptr, at, false);
    try opt.ubsan.length(l, v, l.u.types.differenceType(), .{ .x = .{ .v = v }, .rep = .{ .int = l.ptrDiff() } });
}

/// Its memory.
pub fn code(l: *Lower, d: u32) lower.Error!void {
    const u = l.u;
    const x = u.decl(d).*;
    const old = l.beginFull();
    const n = (try l.expr(x.init)).v;
    try l.endFull(old);
    const saved = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(saved), try l.stackPointer(), false);
    _ = try l.m.cleanups.add(.{ .kind = .stack, .slot = saved, .decl = d, .scope = l.scope, .child = l.child });
    const z = try l.measure(u.types.cvOf(x.ty));
    const p = try l.allocate(n, @max(x.alignment, z.alignment));
    const slot = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(slot), p, false);
    return l.setLocal(d, .{ .pointer = slot });
}
