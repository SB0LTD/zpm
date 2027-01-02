//! @zpm/cxx: the types of expressions, and the conversions the language adds. `settle` goes over
//! the tree of a whole expression once and changes it in place; afterwards
//!
//!   * every tree has its type (never a reference: that is the category) and category;
//!   * values are read from lvalues, and types changed, only by `cast` trees;
//!   * a call names its function: `call` with `a` a `name` or `member` of one declaration (or a
//!     pointer's value, or `nothing` with the number of a built-in function), and all arguments,
//!     default ones too, in the list `b`. Overloaded operators have become calls;
//!   * objects of classes are made by `construct` with its constructor.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const kept = @import("kept.sig");
const lookup = @import("lookup.sig");
const layout = @import("layout.sig");
const sve = @import("sve.sig");
const target_more = @import("target_more.sig");
const features = @import("features.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const stmts = @import("stmt.sig");
const classes = @import("class.sig");
const template = @import("template.sig");
const constant = @import("constant.sig");
const arg_pack = @import("arg_pack.sig");
const convert_ = @import("convert.sig");
const variadic = @import("variadic.sig");
const old_c = @import("old_c.sig");
const ms_known = @import("ms_known.sig");
const vla = @import("vla.sig");
const vectors = @import("vectors.sig");
const wide = @import("wide.sig");
const atomics = @import("atomics.sig");
const builtins = @import("builtins.sig");
const gnu = @import("gnu.sig");
const x86_vectors = @import("x86_vectors.sig");
const overflow = @import("overflow.sig");
const guides = @import("guides.sig");
const dealloc = @import("dealloc.sig");
const warnings = @import("warnings.sig");
const rules = @import("rules.sig");
const number_table = @import("number_table.sig");
const objc = @import("objc.sig");
const objc_expr = @import("objc_expr.sig");
const blocks = @import("blocks.sig");
const comparisons = @import("compare.sig");
const coroutines = @import("coroutine.sig");
const elements = @import("elements.sig");
const access = @import("access.sig");
const lambdas = @import("lambda.sig");
const site_ = @import("site.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Type = types.Type;
const Tree = unit.Tree;

/// How a variable is initialized: not at all, `= x`, `(x)` or `{x}`.
pub const Form = enum { none, copy, direct };

// ---- small questions ----

pub fn sizeType(p: *const Parser) Error!Type {
    return p.u.types.sizeType();
}
pub fn differenceType(p: *const Parser) Type {
    return p.u.types.differenceType();
}

/// The integer type of an enumeration; other types are themselves.
pub fn valueType(p: *const Parser, t: Type) Type {
    if (p.u.types.kind(t) != .enum_) return t.bare();
    return .of(p.u.decl(p.u.types.node(t).b).a);
}

fn isScoped(p: *const Parser, t: Type) bool {
    return p.u.types.kind(t) == .enum_ and p.u.decl(p.u.types.node(t).b).flags.constexpr;
}

/// The integral promotions, [conv.prom].
pub fn promoted(p: *const Parser, t: Type) Error!Type {
    const u = p.u;
    switch (u.types.kind(t)) {
        .enum_ => {
            if (isScoped(p, t)) return t.bare();
            return promoted(p, valueType(p, t));
        },
        .bool, .char, .schar, .uchar, .char8, .short, .int => return .basic(.int),
        .ushort, .char16, .char32, .wchar => {
            const bits = u.types.intBits(t);
            return .basic(if (bits < 32 or u.types.isSigned(t)) .int else .uint);
        },
        .fp16 => return .basic(.float),
        else => return t.bare(),
    }
}

/// The usual arithmetic conversions.
pub fn commonType(p: *Parser, a_: Type, b_: Type) Error!Type {
    const t = &p.u.types;
    const a = if (t.kind(a_) == .fp16) Type.basic(.float) else a_;
    const b = if (t.kind(b_) == .fp16) Type.basic(.float) else b_;
    if (t.isFloat(a) or t.isFloat(b)) {
        if (!t.isFloat(a)) return b.bare();
        if (!t.isFloat(b)) return a.bare();
        return if (@backingInt(t.kind(a)) >= @backingInt(t.kind(b))) a.bare() else b.bare();
    }
    const x = try promoted(p, a);
    const y = try promoted(p, b);
    if (x.sameBare(y)) return x;
    const rx = t.rank(x);
    const ry = t.rank(y);
    // _BitInt has no rank here: the wider type wins.
    if (rx == 0 or ry == 0) return if (t.intBits(x) > t.intBits(y) or (t.intBits(x) == t.intBits(y) and rx != 0)) x else y;
    if (t.isSigned(x) == t.isSigned(y)) return if (rx >= ry) x else y;
    const s = if (t.isSigned(x)) x else y;
    const n = if (t.isSigned(x)) y else x;
    if (t.rank(n) >= t.rank(s)) return n;
    if (t.intBits(s) > t.intBits(n)) return s;
    return t.makeUnsigned(s);
}

/// The function's code is needed.
pub fn want(p: *Parser, d: u32) void {
    const u = p.u;
    if (u.decl(d).flags.wanted) return;
    if (u.log.quiet != 0 or p.unevaluated != 0) {
        u.unasked += 1;
        return;
    }
    u.decl(d).flags.wanted = true;
    // A lambda as a pointer to a function: that calls the lambda.
    if (u.decl(d).kind == .function and u.funcOf(d).role == .conversion and u.decl(d).a != none) want(p, u.decl(d).a);
    if (u.decl(d).kind != .function or u.funcOf(d).role != .constructor) return;
    // An object needs the vtable, and that the virtual functions.
    const c = u.memberOf(d) orelse return;
    if (!u.classOf(c).polymorphic) return;
    var f = u.scope(u.decl(c).inner).first;
    while (f != none) : (f = u.decl(f).sibling) if (u.decl(f).kind == .function and u.funcOf(f).virtual and !u.funcOf(f).pure) want(p, f);
    for (u.basesOf(c)) |b| {
        var k = u.scope(u.decl(b.class).inner).first;
        while (k != none) : (k = u.decl(k).sibling) if (u.decl(k).kind == .function and u.funcOf(k).role == .constructor) want(p, k);
    }
}

pub fn convert(p: *Parser, e: u32, to: Type) Error!u32 {
    return convert_.into(p, e, to, .{});
}
const rvalue = convert_.rvalue;

pub fn nameOf(p: *Parser, d: u32, where: u32) Error!u32 {
    return p.make(.{ .op = .name, .a = d, .ty = p.u.types.deref(p.u.decl(d).ty), .category = .lvalue, .loc = where, .flags = .{ .checked = true } });
}

/// Contextually converted to bool.
pub fn toBool(p: *Parser, e: u32) Error!u32 {
    if (p.isDependentTree(e)) return e;
    return convert_.into(p, rules.truthOf(p, e), .basic(.bool), .{ .explicit = true });
}

/// The value of a switch: promoted, or of an enumeration.
pub fn toSwitch(p: *Parser, e: u32) Error!u32 {
    const u = p.u;
    if (p.isDependentTree(e)) return e;
    var x = e;
    if (u.classType(u.tree(e).ty) != null) x = try classTo(p, e, .integral) orelse return p.failAt(u.tree(e).loc, "a switch needs an integer", none);
    const v = try rvalue(p, x);
    const t = u.tree(v).ty;
    if (u.types.kind(t) == .enum_) return v;
    if (!u.types.isInteger(t)) return p.failAt(u.tree(e).loc, "a switch needs an integer", none);
    return convert(p, v, try promoted(p, t));
}

const Wanted = enum { integral, arithmetic, pointer };

/// The value a class converts to for a built-in operator; null when there is not exactly one.
/// Whether a lambda has no other conversion than `d`.
fn onlyWay(u: *const unit.Unit, d: u32) bool {
    var k = u.scope(u.decl(d).scope).first;
    while (k != none) : (k = u.decl(k).sibling) {
        if (k != d and u.decl(k).kind == .function and lambdas.wayOf(u, k) != null) return false;
    }
    return true;
}
fn classTo(p: *Parser, e: u32, wanted: Wanted) Error!?u32 {
    const u = p.u;
    const t = &u.types;
    const class = try convert_.needClass(p, u.tree(e).ty, u.tree(e).loc) orelse return null;
    var found: Type = types.no_type;
    const f = try lookup.inClass(u, class, try u.symbols.intern("operator "), .any);
    defer u.stack.len = f.mark;
    for (0..f.items(u).len) |i| {
        const d = u.stack.items[f.mark + i];
        if (u.decl(d).kind != .function or u.funcOf(d).explicit) continue;
        if (lambdas.wayOf(u, d)) |way| if (way == .thiscall or way == .stdcall or way == .fastcall) if (!onlyWay(u, d)) continue;
        const r = t.deref(t.node(u.decl(d).ty).a).bare();
        const fits = switch (wanted) {
            .integral => t.isInteger(r) or t.kind(r) == .enum_,
            .arithmetic => t.isArithmetic(r) or t.kind(r) == .enum_,
            .pointer => t.kind(r) == .pointer,
        };
        if (!fits) continue;
        if (found != types.no_type and found != r) return null;
        found = r;
    }
    if (found == types.no_type) return null;
    return try convert(p, e, found);
}

// ---- settle ----

pub fn settle(p: *Parser, i: u32) Error!void {
    const u = p.u;
    if (i == none) return;
    const x = u.tree(i).*;
    if (x.flags.checked or x.flags.dependent) return;
    // A property, or an element of an object: messages.
    if (u.options.objc) if (try objc_expr.desugar(p, i, &x)) return;
    try settleKids(p, &x);
    // The children are ready; a new tree with the same place replaces this one.
    var y = try typed(p, &x);
    if (u.options.keep) try kept.settled(p, i, &x, &y);
    // Comparisons, `!`, `&&` and `||` give an int in C.
    if (u.options.c and (y.op == .binary or y.op == .unary) and y.category == .prvalue and u.types.kind(y.ty) == .bool) y = try rules.truthAsInt(p, y);
    u.tree(i).* = y;
    u.tree(i).flags.checked = true;
}

fn settleKids(p: *Parser, x: *const Tree) Error!void {
    switch (x.op) {
        .paren, .unary, .postfix, .cast, .throw, .delete, .materialize, .va_arg, .member, .pseudo_destroy, .co_await => try settle(p, x.a),
        .sizeof_value, .noexcept_value => {
            p.unevaluated += 1;
            defer p.unevaluated -= 1;
            try settle(p, x.a);
        },
        .type_id => if (x.b != none) try settle(p, x.a),
        .binary, .assign => {
            try settle(p, x.a);
            try settle(p, x.b);
        },
        .index => {
            try settle(p, x.a);
            try settle(p, x.b);
            if (x.c != none) try settleList(p, x.c);
        },
        .conditional => {
            try settle(p, x.a);
            try settle(p, x.b);
            try settle(p, x.c);
        },
        .designated => try settle(p, x.b),
        .braced, .construct => try settleList(p, x.b),
        .call => {
            try settle(p, x.a);
            try settleList(p, x.b);
        },
        .new => {
            // Only the values: `new` itself makes the object from them.
            if (x.a != none) try settleList(p, p.u.tree(x.a).b);
            try settleList(p, x.b);
            try settle(p, x.c);
        },
        else => {},
    }
}
fn settleList(p: *Parser, l: u32) Error!void {
    for (0..p.u.list(l).len) |i| try settle(p, p.u.list(l)[i]);
}

fn typed(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    var y = x.*;
    switch (x.op) {
        .name => return name(p, x),
        .member => return member(p, x),
        .this, .throw => {
            if (x.op == .throw and x.a != none) {
                if (!u.options.exceptions) return p.failAt(x.loc, "exceptions are switched off", none);
                const ty = try t.decay(u.tree(x.a).ty);
                if (t.kind(ty) == .void) return p.failAt(x.loc, "void cannot be thrown", none);
                if (t.kind(ty) == .record) if (try movable(p, x.a)) |moved| {
                    const c = try convert_.sequence(p, moved, ty.bare(), .{});
                    if (c.good()) {
                        y.a = try convert_.apply(p, moved, &c, ty.bare());
                        return y;
                    }
                };
                y.a = try convert(p, x.a, ty.bare());
            }
            return y;
        },
        .overloads => return overloads(p, x),
        .paren => {
            const e = u.tree(x.a);
            y.ty = e.ty;
            y.category = e.category;
            return y;
        },
        .unary => return if (x.sub == @backingInt(Kind.kw___real__) or x.sub == @backingInt(Kind.kw___imag__)) vectors.half(p, x) else unary(p, x),
        .postfix => {
            if (try operator(p, x, @fromBackingInt(x.sub), &.{ x.a, try exprs.integer(p, x.loc, 0, .basic(.int)) })) |c| return c;
            try mustChange(p, x.a);
            const ty = t.unatomic(u.tree(x.a).ty);
            const of = if (vectors.isWide(t, ty) and t.kind(u.tree(x.a).ty) != .atomic) t.node(ty).a else ty;
            if (!t.isArithmetic(of) and t.kind(ty) != .pointer and !(u.options.c and t.kind(ty) == .enum_)) return p.failAt(x.loc, "this cannot be counted up or down", none);
            if (vla.isPointer(t, ty)) return vla.stepped(p, if (x.sub == @backingInt(Kind.plus_plus)) .plus else .minus, x.a, none, true, x.loc);
            if (t.kind(ty) == .pointer) try needSize(p, t.pointee(ty), x.loc);
            y.ty = ty.bare();
            return y;
        },
        .binary => return binary(p, x),
        .assign => return assign(p, x),
        .conditional => return conditional(p, x),
        .call => return call(p, x),
        .index => return index(p, x),
        .cast => return cast(p, x),
        .construct => return construct(p, x),
        .braced => {
            y.ty = .basic(.braced);
            return y;
        },
        .designated => return y,
        .new => return new(p, x),
        .delete => return delete(p, x),
        .type_id => {
            const s = u.std_scope;
            var d = if (s == none) none else u.named(s, u.known.type_info);
            // Visual C++ has the class itself outside, and `std` names it.
            if (d == none or u.decl(d).kind != .class) if (u.target.msvc()) {
                const outer = u.named(unit.Unit.global, u.known.type_info);
                if (outer != none) d = outer;
            };
            if (d == none or u.decl(d).kind != .class) return p.failAt(x.loc, "typeid needs <typeinfo>", none);
            y.ty = try t.withCv(u.decl(d).ty, true, false);
            y.category = .lvalue;
            if (x.b == none) {
                y.a = (try t.withoutCv(t.deref(.of(x.a)))).raw();
            } else if (t.kind(u.tree(x.a).ty) == .overloaded) return p.failAt(x.loc, "it is not clear which function is meant", none);
            return y;
        },
        .sizeof_value, .sizeof_type, .alignof_type => {
            var ty: Type = if (x.op == .sizeof_value) u.tree(x.a).ty else t.deref(.of(x.a));
            if (x.op == .sizeof_value and u.tree(x.a).op == .member and !u.tree(x.a).flags.set and u.decl(u.tree(x.a).b).kind == .field and u.fieldOf(u.tree(x.a).b).is_bits) return p.failAt(x.loc, "a bit-field has no size", none);
            if (x.op == .alignof_type) while (t.kind(ty) == .array) {
                ty = t.node(ty).a;
            };
            if (try convert_.needClass(p, t.cvOf(ty), x.loc)) |c| try template.complete(p, c, x.loc);
            if (t.isVariable(ty)) return vla.sizeOf(p, x, ty);
            const z = try layout.sizeOf(u, ty, x.loc);
            return known(try sizeType(p), if (x.op == .alignof_type) z.alignment else z.size, x.loc);
        },
        .noexcept_value => return known(.basic(.bool), @intFromBool(!try mayThrow(p, x.a)), x.loc),
        .va_arg => {
            y.a = try variadic.list(p, x.a, x.loc);
            if (t.isRef(x.ty) or t.kind(x.ty) == .array or t.kind(x.ty) == .func) return p.failAt(x.loc, "nothing of this type can be passed through '...'", none);
            _ = try layout.sizeOf(u, x.ty, x.loc);
            if (t.kind(x.ty) == .record and !u.classOf(u.classType(x.ty).?).trivial_copy) return p.failAt(x.loc, "only trivial objects are taken from '...'", none);
            return y;
        },
        .pseudo_destroy => {
            y.ty = .basic(.void);
            return y;
        },
        .nothing => return p.failAt(x.loc, "a value is expected here, not a type", none),
        .property => return p.failAt(x.loc, "this use of a property is not supported", none),
        .int, .real, .string, .null_ptr, .label_address, .materialize, .compound_literal, .block_literal, .byref, .byref_record, .record, .default_arg => return y,
        .co_await => return coroutines.waiting(p, x),
        .statement_expr => {
            y.ty = .basic(.void);
            if (x.a == none or t.kind(u.tree(x.a).ty) == .void) return y;
            y.a = try comparisons.value(p, x.a);
            y.ty = u.tree(y.a).ty.bare();
            return y;
        },
        else => return p.failAt(x.loc, "this expression is not supported yet", none),
    }
}

/// A constant as a tree.
fn known(ty: Type, v: u64, where: u32) Tree {
    return .{ .op = .int, .value = v, .a = 0, .b = 0, .ty = ty, .loc = where };
}

fn name(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    var y = x.*;
    if (p.unevaluated == 0) try decls.needInitializer(p, x.a);
    const d = u.decl(x.a);
    switch (d.kind) {
        .enumerator => {
            const v = d.a | (@as(u64, d.b) << 32);
            var e = known(d.ty, v, x.loc);
            // Negative values fill the upper half.
            if (constant.wrap(p, d.ty, v) < 0) {
                e.a = none;
                e.b = none;
            }
            return e;
        },
        .binding => y.category = .lvalue,
        .variable, .parameter => {
            if (u.types.kind(d.ty) == .auto) return p.failAt(x.loc, "'{s}' is used in its own initializer", d.name);
            y.category = .lvalue;
        },
        // `&C::f`, or sizeof(C::f).
        .field => y.category = .lvalue,
        else => return p.failAt(x.loc, "'{s}' is no value", d.name),
    }
    y.ty = u.types.deref(d.ty);
    return y;
}

fn overloads(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    var y = x.*;
    y.ty = .basic(.overloaded);
    if (x.a == none) return y;
    const xs = u.list(x.a);
    // One function is itself, unless its type is still open.
    if (xs.len != 1) return y;
    var d = xs[0];
    if (u.decl(d).kind == .template) {
        if (x.b == none) return y;
        d = try template.explicitFunction(p, d, x.b, x.loc) orelse return y;
    } else if (x.b != none) return p.failAt(x.loc, "'{s}' is no template", u.decl(d).name);
    // Who calls it may bring in more by the arguments: `call` looks at `a` of the original then.
    y.value = x.value | 1;
    return y;
}

/// A single function named by an `overloads` tree, as an lvalue.
pub fn single(p: *Parser, i: u32) Error!u32 {
    const u = p.u;
    var e = i;
    while (u.tree(e).op == .paren) e = u.tree(e).a;
    const x = u.tree(e).*;
    if (x.op != .overloads or x.value & 1 == 0) return i;
    var d = u.list(x.a)[0];
    if (u.decl(d).kind == .template) d = (try template.explicitFunction(p, d, x.b, x.loc)).?;
    if (u.funcOf(d).deleted) return p.failAt(x.loc, "'{s}' is deleted", u.decl(d).name);
    if (u.memberOf(d) != null) try access.member(p, d, x.value, access.kept(x.value), x.loc);
    try needResult(p, d, x.loc);
    want(p, d);
    return p.make(.{ .op = .name, .a = d, .ty = u.decl(d).ty, .category = .lvalue, .loc = x.loc, .flags = .{ .checked = true, .qualified = x.flags.qualified } });
}

/// What a pointer to `ty` steps over: an object that has a size.
fn needSize(p: *Parser, ty: Type, where: u32) Error!void {
    _ = try convert_.needClass(p, p.u.types.cvOf(ty), where);
    _ = try layout.sizeOf(p.u, ty, where);
}

/// Knows the result of a function declared with `auto`.
fn needResult(p: *Parser, d: u32, where: u32) Error!void {
    try comparisons.ready(p, d);
    if (p.u.funcOf(d).deleted and p.u.funcOf(d).defaulted) return p.failAt(where, "'{s}' is deleted", p.u.decl(d).name);
    if (!p.u.funcOf(d).deduce_result) return;
    try template.define(p, d, where);
    if (p.u.funcOf(d).body == none) try stmts.functionBody(p, d);
    if (p.u.funcOf(d).deduce_result) return p.failAt(where, "the result type of '{s}' is not known yet", p.u.decl(d).name);
}

fn member(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    var y = x.*;
    if (x.flags.set) {
        y.ty = .basic(.bound_member);
        return y;
    }
    try access.member(p, x.b, x.value, u.classType(if (x.flags.arrow) t.pointee(u.tree(x.a).ty) else u.tree(x.a).ty) orelse none, x.loc);
    if (p.unevaluated == 0) try decls.needInitializer(p, x.b);
    const d = u.decl(x.b);
    if (d.kind == .enumerator) return name(p, &.{ .op = .name, .a = x.b, .loc = x.loc });
    y.ty = t.deref(d.ty);
    y.category = .lvalue;
    if (d.kind != .field) return y;
    const object = u.tree(x.a);
    if (x.flags.arrow) {
        y.a = try rvalue(p, x.a);
    } else if (object.category != .lvalue and !t.isRef(d.ty)) y.category = .xvalue;
    if (!t.isRef(d.ty)) {
        const o = if (x.flags.arrow) t.pointee(object.ty) else object.ty;
        y.ty = try t.withCv(y.ty, o.is_const and !d.flags.mutable, o.is_volatile);
    }
    // The way to members of unnamed unions goes through their variable.
    const own = u.memberOf(x.b).?;
    const inside = if (u.options.c) try rules.throughUnnamed(p, y.a, &y, own) else null;
    y.a = if (inside) |o| o else if (u.decl(own).flags.anonymous) try throughUnnamed(p, y.a, &y, own) else try toOwner(p, y.a, x.flags.arrow, own, x.loc);
    return y;
}

/// The object `e`, or with `arrow` the pointer to one, as the base `own` that has the member.
fn toOwner(p: *Parser, e: u32, arrow: bool, own: u32, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e).*;
    const from = if (arrow) t.pointee(x.ty) else x.ty;
    const c = u.classType(from) orelse return e;
    if (c == own or !lookup.derives(u, c, own)) return e;
    var to = try t.withCv(u.decl(own).ty, from.is_const, from.is_volatile);
    to.loose = from.loose;
    return p.make(.{
        .op = .cast,
        .sub = @backingInt(unit.CastKind.implicit),
        .a = e,
        .ty = if (arrow) try t.pointer(to) else to,
        .category = if (arrow) .prvalue else if (x.category == .lvalue) .lvalue else .xvalue,
        .loc = where,
        // `alt`: the pointer is not null.
        .flags = .{ .checked = true, .alt = arrow },
    });
}

/// The field without a name that has the class `own`.
fn unnamedField(u: *const unit.Unit, own: u32) ?u32 {
    var i = own + 1;
    while (i < u.decls.len) : (i += 1) {
        const d = u.decl(i);
        if (d.flags.anonymous and d.kind == .field and u.classType(d.ty) == own) return i;
    }
    return null;
}

/// The variable without a name that is the unnamed union `class`, or has it in it; null: a class has it.
pub fn unnamedVariable(u: *const unit.Unit, class: u32) ?u32 {
    var own = class;
    while (u.decl(own).flags.anonymous) {
        var i = own + 1;
        while (i < u.decls.len) : (i += 1) {
            const d = u.decl(i);
            if (d.flags.anonymous and (d.kind == .field or d.kind == .variable) and u.classType(d.ty) == own) break;
        }
        if (i == u.decls.len) return null;
        if (u.decl(i).kind == .variable) return i;
        own = u.memberOf(i) orelse return null;
    }
    return null;
}

/// The object `e` of class `from`, or the unnamed union in it that has the class `own`.
fn throughUnnamed(p: *Parser, e: u32, y: *Tree, own: u32) Error!u32 {
    const u = p.u;
    const i = unnamedField(u, own) orelse return e;
    const outer = u.memberOf(i).?;
    const o = if (u.decl(outer).flags.anonymous) try throughUnnamed(p, e, y, outer) else try toOwner(p, e, y.flags.arrow, outer, y.loc);
    const x = u.tree(o);
    const c = if (y.flags.arrow) u.types.pointee(x.ty) else x.ty;
    const m = try p.make(.{ .op = .member, .a = o, .b = i, .ty = try u.types.withCv(u.decl(i).ty, c.is_const, c.is_volatile), .category = if (y.flags.arrow or x.category == .lvalue) .lvalue else .xvalue, .loc = y.loc, .flags = .{ .arrow = y.flags.arrow, .checked = true } });
    y.flags.arrow = false;
    return m;
}

/// `x` of `x->y`: a pointer, after as many `operator->` as there are.
pub fn arrowOperand(p: *Parser, i: u32) Error!u32 {
    const u = p.u;
    var e = i;
    for (0..32) |_| {
        const x = u.tree(e).*;
        if (u.types.kind(x.ty) == .record) {
            const y = try operator(p, &.{ .op = .unary, .loc = x.loc }, .arrow, &.{e}) orelse return p.failAt(x.loc, "this object has no operator->", none);
            e = try p.make(y);
            u.tree(e).flags.checked = true;
            continue;
        }
        const v = try rvalue(p, e);
        if (u.types.kind(u.tree(v).ty) != .pointer) return p.failAt(x.loc, "'->' needs a pointer", none);
        return v;
    }
    return p.failAt(u.tree(i).loc, "operator-> goes on for too long", none);
}

pub fn mustChange(p: *Parser, e: u32) Error!void {
    const x = p.u.tree(e);
    if (x.category != .lvalue) return p.failAt(x.loc, "this is no variable that can be changed", none);
    if (p.u.types.cvOf(x.ty).is_const) return p.failAt(x.loc, "this is const", none);
    const k = p.u.types.kind(x.ty);
    if (k == .array or k == .func or k == .overloaded) return p.failAt(x.loc, "this cannot be assigned to", none);
}

fn unary(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const k: Kind = @fromBackingInt(x.sub);
    var y = x.*;
    if (k == .amp) return addressOf(p, x);
    if (try operator(p, x, k, &.{x.a})) |c| return c;
    var a = try single(p, x.a);
    if (t.kind(u.tree(a).ty) == .record) {
        const w: Wanted = switch (k) {
            .star => .pointer,
            .tilde => .integral,
            else => .arithmetic,
        };
        // `+x` also gives a pointer: that is how a lambda becomes one.
        if (k == .plus) {
            a = try classTo(p, a, .arithmetic) orelse try classTo(p, a, .pointer) orelse return p.failAt(x.loc, "this operator is not defined for the class", none);
        } else if (k != .bang) a = try classTo(p, a, w) orelse return p.failAt(x.loc, "this operator is not defined for the class", none);
    }
    switch (k) {
        .bang => {
            if (t.kind(u.tree(a).ty) == .vector) return vectors.unary(p, x, k, try rvalue(p, a));
            y.a = try toBool(p, a);
            y.ty = .basic(.bool);
        },
        .star => {
            const v = try rvalue(p, a);
            if (t.kind(u.tree(v).ty) != .pointer) return p.failAt(x.loc, "only a pointer can be followed", none);
            const to = t.pointee(u.tree(v).ty);
            if (t.kind(to) == .void and u.options.c) {
                // Nothing is read.
                u.log.note(.warning, x.loc, "a void* points to nothing that can be used", none);
                return .{ .op = .cast, .sub = @backingInt(unit.CastKind.c_style), .a = v, .ty = .basic(.void), .loc = x.loc };
            }
            if (t.kind(to) == .void) return p.failAt(x.loc, "a void* points to nothing that can be used", none);
            y.a = v;
            y.ty = to;
            y.category = .lvalue;
        },
        .plus_plus, .minus_minus => {
            try mustChange(p, a);
            const is_atomic = t.kind(u.tree(a).ty) == .atomic;
            const ty = t.unatomic(u.tree(a).ty);
            const of = if (vectors.isWide(t, ty) and !is_atomic) t.node(ty).a else ty;
            const no_bool = t.kind(of) == .bool and !(u.options.c and k == .plus_plus);
            if ((!t.isArithmetic(of) and t.kind(ty) != .pointer and !(u.options.c and t.kind(ty) == .enum_)) or no_bool) return p.failAt(x.loc, "this cannot be counted up or down", none);
            if (vla.isPointer(t, ty)) return vla.stepped(p, if (k == .plus_plus) .plus else .minus, a, none, false, x.loc);
            if (t.kind(ty) == .pointer) try needSize(p, t.pointee(ty), x.loc);
            y.a = a;
            // Of an _Atomic object the value it got: to read it again could give another one.
            y.ty = if (is_atomic) ty.bare() else ty;
            y.category = if (is_atomic) .prvalue else .lvalue;
        },
        else => {
            const v = try rvalue(p, a);
            const ty = u.tree(v).ty;
            if (k == .plus and t.kind(ty) == .pointer) {
                y.a = v;
                y.ty = ty;
                return y;
            }
            if (vectors.isWide(t, ty)) return vectors.unary(p, x, k, v);
            if (!t.isArithmetic(ty) and (t.kind(ty) != .enum_ or isScoped(p, ty))) return p.failAt(x.loc, "this operator needs a number", none);
            if (k == .tilde and t.isFloat(ty)) return p.failAt(x.loc, "this operator needs an integer", none);
            y.ty = try promoted(p, ty);
            y.a = try convert(p, v, y.ty);
        },
    }
    return y;
}

fn addressOf(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    var y = x.*;
    if (try operator(p, x, .amp, &.{x.a})) |c| return c;
    const a = try single(p, x.a);
    const e = u.tree(a).*;
    y.a = a;
    if (t.kind(e.ty) == .overloaded) {
        // Which one is decided by what it becomes.
        y.ty = .basic(.overloaded);
        return y;
    }
    if (e.op == .name and !x.flags.alt) {
        const d = u.decl(e.a);
        const is_member = u.memberOf(e.a) != null and !d.flags.static and (d.kind == .field or d.kind == .function);
        if (is_member) {
            if (!e.flags.qualified) return p.failAt(x.loc, "a pointer to a member is written &Class::member", none);
            y.ty = try t.memberPointer(u.decl(u.memberOf(e.a).?).ty, t.deref(d.ty));
            return y;
        }
    }
    if (t.kind(e.ty) == .bound_member) return p.failAt(x.loc, "a pointer to a member is written &Class::member", none);
    if (e.category != .lvalue) return p.failAt(x.loc, "this has no address", none);
    if (e.op == .member and u.decl(e.b).kind == .field and u.fieldOf(e.b).is_bits) return p.failAt(x.loc, "a bit-field has no address", none);
    if (e.op == .name and @import("registers.sig").isRegister(u, e.a)) return p.failAt(x.loc, "a register has no address", none);
    y.ty = try t.pointer(e.ty);
    return y;
}

// ---- operators ----

/// `operator` functions for operands of which one is a class or enumeration. Null: the operator
/// is the built-in one (after conversions of the operands that are classes).
pub fn operator(p: *Parser, x: *const Tree, k: Kind, args: []const u32) Error!?Tree {
    const u = p.u;
    const t = &u.types;
    var overloadable = false;
    for (args) |a| {
        const ty = u.tree(a).ty;
        overloadable = overloadable or t.kind(ty) == .record or t.kind(ty) == .enum_;
    }
    if (!overloadable) return null;
    var buf: [24]u8 = undefined;
    const spelled = if (k == .l_paren) "()" else if (k == .l_square) "[]" else if (k == .kw_co_await) " co_await" else k.punct();
    const full = std.fmt.bufPrint(&buf, "operator{s}", .{spelled}) catch unreachable;
    // The name may be in no text but that of a class nobody has needed yet.
    for (args) |a| _ = try convert_.needClass(p, u.tree(a).ty, x.loc);
    const sym = u.symbols.find(full);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    var from_class: u32 = 0;
    if (sym) |s| {
        if (try convert_.needClass(p, u.tree(args[0]).ty, x.loc)) |c| if (u.classOf(c).complete or u.classOf(c).being_defined) {
            _ = try lookup.inClass(u, c, s, .any);
        };
        from_class = u.stack.len - mark;
        // `=`, `()`, `[]` and `->` are only members.
        if (k != .equal and k != .l_paren and k != .l_square and k != .arrow) {
            const at = u.stack.len;
            try freeOperators(p, s);
            var ts: [3]Type = undefined;
            for (args, 0..) |a, i| ts[i] = u.tree(a).ty;
            try lookup.byArguments(u, s, ts[0..args.len], at);
        }
    }
    const all = u.stack.from(mark);
    if (all.len != 0) {
        // Members and others together: the best of one kind may be better than two of the other that
        // are equally good.
        const convs = p.convs.len;
        defer p.convs.len = convs;
        const plain = try ownOperator(p, k, args);
        switch (try convert_.choose(p, .{ .candidates = all, .members = from_class, .args = args, .where = x.loc, .builtin = convs, .builtins = @intFromBool(plain) })) {
            .none => {},
            // A program's `==` may still be better for `!=`: `rewritten` asks with that name.
            .builtin => {},
            .ambiguous => return p.failAt(x.loc, "more than one operator{s} fits", try u.symbols.intern(spelled)),
            .decl => |f| {
                if (u.memberOf(f) != null) return try takeOperator(p, args[0], f, args[1..], x.loc);
                try comparisons.ready(p, f);
                if (u.funcOf(f).deleted) return p.failAt(x.loc, "operator{s} is deleted", try u.symbols.intern(spelled));
                return try callFunction(p, f, args, x.loc);
            },
        }
    }
    return rewritten(p, x, k, args);
}

/// [over.built]: whether the language has operator `k` for these numbers and enumerations. Then their
/// conversions are added to `Parser.convs`: a function that makes an object of one loses against it.
fn ownOperator(p: *Parser, k: Kind, args: []const u32) Error!bool {
    const u = p.u;
    const t = &u.types;
    const compares = switch (k) {
        .equal_equal, .bang_equal, .less, .greater, .less_equal, .greater_equal, .spaceship => true,
        .plus, .minus, .star, .slash, .percent, .caret, .amp, .pipe, .less_less, .greater_greater => false,
        else => return false,
    };
    if (args.len != 2) return false;
    const a = u.tree(args[0]).ty;
    const b = u.tree(args[1]).ty;
    const same = compares and t.kind(a) == .enum_ and a.sameBare(b);
    if (!same) for ([_]Type{ a, b }) |ty| {
        // One with a scope is no number.
        if (!t.isArithmetic(ty) and (t.kind(ty) != .enum_ or isScoped(p, ty))) return false;
    };
    for ([_]Type{ a, b }) |ty| {
        const rises = !same and !(try promoted(p, ty)).sameBare(ty);
        _ = try p.convs.add(.{ .rank = if (rises) .promotion else .exact, .to = ty.bare() });
    }
    return true;
}

fn takeOperator(p: *Parser, object: u32, f: u32, args: []const u32, where: u32) Error!Tree {
    try comparisons.ready(p, f);
    if (p.u.funcOf(f).deleted) return p.failAt(where, "'{s}' is deleted", p.u.decl(f).name);
    const e = try callMember(p, object, false, f, args, where);
    return p.u.tree(e).*;
}

fn freeOperators(p: *Parser, s: Sym) Error!void {
    // Members of classes around do not hide the operators of the namespaces.
    const u = p.u;
    var from = p.scope;
    while (u.scope(from).kind == .class) from = u.scope(from).parent;
    const f = try lookup.unqualified(u, from, s, p.limit, .any);
    // Members found through a class further out.
    var n = f.mark;
    for (f.mark..u.stack.len) |i| {
        const d = u.stack.items[i];
        if (u.memberOf(d) != null) continue;
        u.stack.items[n] = d;
        n += 1;
    }
    u.stack.len = n;
}

/// C++20: `a != b` from `==`, and the comparisons from `<=>`.
pub fn rewritten(p: *Parser, x: *const Tree, k: Kind, args: []const u32) Error!?Tree {
    const u = p.u;
    if (u.options.standard < 20 or args.len != 2 or x.value == 1) return null;
    const a = u.tree(args[0]).ty;
    const b = u.tree(args[1]).ty;
    var overloadable = false;
    for ([_]Type{ a, b }) |ty| overloadable = overloadable or u.types.kind(ty) == .record or u.types.kind(ty) == .enum_;
    if (!overloadable) return null;
    // `value` keeps the second try from trying again.
    var y = x.*;
    y.value = 1;
    switch (k) {
        .equal_equal => {
            if (a.sameBare(b)) return null;
            return operator(p, &y, .equal_equal, &.{ args[1], args[0] });
        },
        .bang_equal => {
            const e = try operator(p, &y, .equal_equal, args) orelse try operator(p, &y, .equal_equal, &.{ args[1], args[0] }) orelse return null;
            const v = try p.make(e);
            u.tree(v).flags.checked = true;
            return .{ .op = .unary, .sub = @backingInt(Kind.bang), .a = try toBool(p, v), .ty = .basic(.bool), .loc = x.loc };
        },
        .less, .greater, .less_equal, .greater_equal => {
            const first = try operator(p, &y, .spaceship, args);
            const e = first orelse try operator(p, &y, .spaceship, &.{ args[1], args[0] }) orelse return null;
            const v = try p.make(e);
            u.tree(v).flags.checked = true;
            const zero = try exprs.integer(p, x.loc, 0, .basic(.int));
            const sides = if (first != null) [2]u32{ v, zero } else [2]u32{ zero, v };
            return operator(p, &y, k, &sides);
        },
        .spaceship => {
            if (a.sameBare(b)) return null;
            const e = try operator(p, &y, .spaceship, &.{ args[1], args[0] }) orelse return null;
            const v = try p.make(e);
            u.tree(v).flags.checked = true;
            return operator(p, &y, .spaceship, &.{ try exprs.integer(p, x.loc, 0, .basic(.int)), v });
        },
        else => return null,
    }
}

fn isPointerLike(p: *const Parser, t: Type) bool {
    return switch (p.u.types.kind(t)) {
        .pointer, .nullptr, .member_ptr => true,
        else => false,
    };
}

/// Operands that are classes become what they convert to.
fn plainOperand(p: *Parser, e: u32, wanted: []const Wanted, where: u32) Error!u32 {
    const u = p.u;
    const a = try single(p, e);
    if (u.types.kind(u.tree(a).ty) != .record) return rvalue(p, a);
    for (wanted) |w| if (try classTo(p, a, w)) |v| return v;
    return p.failAt(where, "this operator is not defined for the class", none);
}

fn binary(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const k: Kind = @fromBackingInt(x.sub);
    var y = x.*;
    y.value = 0;
    if (k != .dot_star) if (try operator(p, x, k, &.{ x.a, x.b })) |c| return c;
    switch (k) {
        .comma => {
            y.b = try single(p, x.b);
            y.ty = u.tree(y.b).ty;
            y.category = u.tree(y.b).category;
            return y;
        },
        .amp_amp, .pipe_pipe => {
            y.a = try toBool(p, x.a);
            y.b = try toBool(p, x.b);
            y.ty = .basic(.bool);
            return y;
        },
        .dot_star, .arrow_star => return memberByPointer(p, x, k),
        else => {},
    }
    const compares = switch (k) {
        .equal_equal, .bang_equal, .less, .greater, .less_equal, .greater_equal => true,
        else => false,
    };
    const order: []const Wanted = if (k == .plus or k == .minus or compares or k == .spaceship) &.{ .arithmetic, .pointer } else if (k == .star or k == .slash) &.{.arithmetic} else &.{.integral};
    var a = try plainOperand(p, x.a, order, x.loc);
    var b = try plainOperand(p, x.b, order, x.loc);
    if (k == .spaceship) return comparisons.values(p, a, b, x.loc);
    var ta = u.tree(a).ty;
    var tb = u.tree(b).ty;
    if (vectors.isWide(t, ta) or vectors.isWide(t, tb)) return vectors.binary(p, x, k, a, b);
    if (isPointerLike(p, ta) or isPointerLike(p, tb)) {
        if (compares) {
            const c = try compositePointer(p, a, b, x.loc);
            y.a = try convert(p, a, c);
            y.b = try convert(p, b, c);
            y.ty = .basic(.bool);
            return y;
        }
        if (k == .plus and t.kind(ta) != .pointer) {
            // The pointer stands on the left.
            std.mem.swap(u32, &a, &b);
            std.mem.swap(Type, &ta, &tb);
        }
        if ((k != .plus and k != .minus) or t.kind(ta) != .pointer) return p.failAt(x.loc, "pointers do not have this operator", none);
        const variable = vla.isPointer(t, ta) or vla.isPointer(t, tb);
        if (variable and t.kind(tb) == .pointer) {
            if (k != .minus or !old_c.compatible(p, try t.withoutCv(t.pointee(ta)), try t.withoutCv(t.pointee(tb)))) return p.failAt(x.loc, "these pointers cannot be subtracted", none);
            return vla.difference(p, a, b, x.loc);
        }
        if (!variable) try needSize(p, t.pointee(ta), x.loc);
        if (t.kind(tb) == .pointer) {
            if (k != .minus or !t.same(try t.withoutCv(t.pointee(ta)), try t.withoutCv(t.pointee(tb)))) return p.failAt(x.loc, "these pointers cannot be subtracted", none);
            y.a = a;
            y.b = b;
            y.ty = differenceType(p);
            return y;
        }
        if (!t.isInteger(tb) and (t.kind(tb) != .enum_ or isScoped(p, tb))) return p.failAt(x.loc, "only an integer can be added to a pointer", none);
        if (variable) return vla.moved(p, k, a, b, x.loc);
        y.a = a;
        y.b = try convert(p, b, try promoted(p, tb));
        y.ty = ta.bare();
        return y;
    }
    const same_enum = t.kind(ta) == .enum_ and ta.sameBare(tb);
    if (compares and same_enum and isScoped(p, ta)) {
        y.a = a;
        y.b = b;
        y.ty = .basic(.bool);
        return y;
    }
    for ([_]Type{ ta, tb }) |z| if (!t.isArithmetic(z) and (t.kind(z) != .enum_ or isScoped(p, z))) return p.failAt(x.loc, "this operator does not fit these operands", none);
    const whole = switch (k) {
        .percent, .amp, .pipe, .caret, .less_less, .greater_greater => true,
        else => false,
    };
    if (whole and (t.isFloat(ta) or t.isFloat(tb))) return p.failAt(x.loc, "this operator needs integers", none);
    if (k == .less_less or k == .greater_greater) {
        y.ty = try promoted(p, ta);
        y.a = try convert(p, a, y.ty);
        y.b = try convert(p, b, try promoted(p, tb));
        return y;
    }
    const c = try commonType(p, ta, tb);
    y.a = try convert(p, a, c);
    y.b = try convert(p, b, c);
    y.ty = if (compares) .basic(.bool) else c;
    return y;
}

/// The type two pointers are compared in, or the two sides of `?:` have.
fn compositePointer(p: *Parser, a: u32, b: u32, where: u32) Error!Type {
    const u = p.u;
    const t = &u.types;
    const ta = u.tree(a).ty.bare();
    const tb = u.tree(b).ty.bare();
    if (t.same(ta, tb)) return t.looser(ta, tb);
    if (objc.isObject(u, ta) and objc.isObject(u, tb)) {
        const up = objc.fit(u, ta, tb) orelse .unrelated;
        const down = objc.fit(u, tb, ta) orelse .unrelated;
        if (up == .up or up == .exact) return tb;
        if (down == .up or down == .exact) return ta;
        if (up == .unrelated and down == .unrelated) return objc.idType(u);
        return if (up == .dynamic) tb else ta;
    }
    if (u.options.c) {
        if (try rules.withVoid(p, ta, tb)) |r| return r;
        // With a number, which becomes a pointer: `convert` warns, unless it is 0.
        if (t.kind(ta) == .pointer and t.kind(tb) != .pointer) return ta;
        if (t.kind(tb) == .pointer and t.kind(ta) != .pointer) return tb;
        if (t.kind(ta) == .pointer and t.kind(tb) == .pointer) {
            // Of `T const*` and `T*` the one with the qualifiers of both.
            const x = t.pointee(ta);
            const y = t.pointee(tb);
            const cx = t.cvOf(x);
            const cy = t.cvOf(y);
            const nx = try t.withoutCv(x);
            const ny = try t.withoutCv(y);
            if (t.kind(x) != .func and old_c.compatible(p, nx, ny)) {
                const to = try t.withCv(old_c.fuller(p, nx, ny), cx.is_const or cy.is_const, cx.is_volatile or cy.is_volatile);
                return t.pointer(try t.withLoose(to, cx.loose.least(cy.loose)));
            }
            if (t.kind(x) == .func and old_c.compatible(p, nx, ny)) return t.pointer(old_c.fuller(p, nx, ny));
            u.log.note(.warning, where, "these pointers have nothing in common", none);
            return t.pointer(try t.withCv(.basic(.void), cx.is_const or cy.is_const, cx.is_volatile or cy.is_volatile));
        }
    }
    if ((try convert_.sequence(p, a, tb, .{ .user = false })).good()) return tb;
    if ((try convert_.sequence(p, b, ta, .{ .user = false })).good()) return ta;
    if (t.kind(ta) == .pointer and t.kind(tb) == .pointer) {
        // `T const*` and `T volatile*`: both.
        const x = t.pointee(ta);
        const y = t.pointee(tb);
        const c = try t.pointer(try t.withCv(x, y.is_const or x.is_const, y.is_volatile or x.is_volatile));
        if ((try convert_.sequence(p, b, c, .{ .user = false })).good()) return c;
        const d = try t.pointer(try t.withCv(y, y.is_const or x.is_const, y.is_volatile or x.is_volatile));
        if ((try convert_.sequence(p, a, d, .{ .user = false })).good()) return d;
    }
    return p.failAt(where, "these pointers have nothing in common", none);
}

fn memberByPointer(p: *Parser, x: *const Tree, k: Kind) Error!Tree {
    const u = p.u;
    const t = &u.types;
    var y = x.*;
    const m = try rvalue(p, x.b);
    const tm = u.tree(m).ty;
    if (t.kind(tm) != .member_ptr) return p.failAt(x.loc, "a pointer to a member is expected on the right", none);
    const class = t.memberClass(tm);
    var object = x.a;
    var ty = u.tree(object).ty;
    if (k == .arrow_star) {
        object = try rvalue(p, object);
        ty = u.tree(object).ty;
        if (t.kind(ty) != .pointer) return p.failAt(x.loc, "'->*' needs a pointer", none);
        object = try convert(p, object, try t.pointer(try t.withCv(class, t.pointee(ty).is_const, t.pointee(ty).is_volatile)));
        ty = t.pointee(ty);
    } else {
        const target = try t.withCv(class, ty.is_const, ty.is_volatile);
        object = try convert(p, object, if (u.tree(object).category == .lvalue) try t.lref(target) else try t.rref(target));
    }
    y.a = object;
    y.b = m;
    const to = t.node(tm).a;
    if (t.kind(to) == .func) {
        y.ty = .basic(.bound_member);
        return y;
    }
    y.ty = try t.withCv(to, ty.is_const, ty.is_volatile);
    y.category = if (k == .arrow_star or u.tree(object).category == .lvalue) .lvalue else .xvalue;
    return y;
}

fn assign(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const k: Kind = @fromBackingInt(x.sub);
    var y = x.*;
    const left = u.tree(x.a).*;
    if (try operator(p, x, k, &.{ x.a, x.b })) |c| {
        // What stands on the right is computed first.
        y = c;
        if (y.op == .call) y.flags.alt = true;
        return y;
    }
    if (try elements.assign(p, x, k)) |e| return e;
    if (t.kind(left.ty) == .record) return p.failAt(x.loc, "the class has no assignment for this", none);
    try mustChange(p, x.a);
    y.ty = left.ty;
    y.category = .lvalue;
    if (k == .equal) {
        y.b = try convert(p, x.b, left.ty.bare());
        return y;
    }
    const lt = t.unatomic(left.ty).bare();
    if (t.kind(left.ty) == .atomic) {
        // As for `++`.
        y.ty = lt;
        y.category = .prvalue;
        if (vectors.isWide(t, lt)) return p.failAt(x.loc, "this operator of an _Atomic object is not supported yet", none);
    }
    const b = try plainOperand(p, x.b, &.{ .arithmetic, .integral }, x.loc);
    const tb = u.tree(b).ty;
    if (vectors.isWide(t, lt)) return vectors.assign(p, &y, k, lt, b);
    if (t.kind(lt) == .pointer) {
        if ((k != .plus_equal and k != .minus_equal) or !(t.isInteger(tb) or t.kind(tb) == .enum_)) return p.failAt(x.loc, "pointers do not have this operator", none);
        if (vla.isPointer(t, lt)) return vla.stepped(p, if (k == .plus_equal) .plus else .minus, x.a, b, false, x.loc);
        try needSize(p, t.pointee(lt), x.loc);
        y.b = try convert(p, b, try promoted(p, tb));
        y.c = lt.raw();
        return y;
    }
    // In C an enumeration is a number like any other.
    if (!t.isArithmetic(lt) and !(u.options.c and t.kind(lt) == .enum_)) return p.failAt(x.loc, "this operator needs a number", none);
    if (!t.isArithmetic(tb) and (t.kind(tb) != .enum_ or isScoped(p, tb))) return p.failAt(x.loc, "this operator needs a number", none);
    const shift = k == .less_less_equal or k == .greater_greater_equal;
    const whole = shift or switch (k) {
        .percent_equal, .amp_equal, .pipe_equal, .caret_equal => true,
        else => false,
    };
    if (whole and (t.isFloat(lt) or t.isFloat(tb))) return p.failAt(x.loc, "this operator needs integers", none);
    // The operation is done in the common type, kept in `c`.
    const c = if (shift) try promoted(p, lt) else try commonType(p, lt, tb);
    y.c = c.raw();
    y.b = try convert(p, b, if (shift) try promoted(p, tb) else c);
    return y;
}

fn conditional(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    var y = x.*;
    if (x.b == none) return comparisons.orElse(p, x);
    if (t.kind(t.unatomic(u.tree(x.a).ty)) == .vector) return vectors.choose(p, x);
    y.a = try toBool(p, x.a);
    const b = try single(p, x.b);
    const c = try single(p, x.c);
    const xb = u.tree(b).*;
    const xc = u.tree(c).*;
    y.b = b;
    y.c = c;
    if (xb.op == .throw or xc.op == .throw) {
        const e = if (xb.op == .throw) xc else xb;
        y.ty = e.ty;
        y.category = e.category;
        if (e.op == .throw) y.ty = .basic(.void);
        return y;
    }
    if (t.same(xb.ty, xc.ty) and xb.category == xc.category) {
        y.ty = t.looser(xb.ty, xc.ty);
        y.category = xb.category;
        return y;
    }
    if (u.options.c and (t.kind(xb.ty) == .void or t.kind(xc.ty) == .void)) {
        // Then it has none.
        for ([_]*u32{ &y.b, &y.c }) |side| if (t.kind(u.tree(side.*).ty) != .void) {
            side.* = try p.make(.{ .op = .cast, .sub = @backingInt(unit.CastKind.c_style), .a = side.*, .ty = .basic(.void), .loc = x.loc, .flags = .{ .checked = true } });
        };
        y.ty = .basic(.void);
        y.category = .prvalue;
        return y;
    }
    if (t.kind(xb.ty) == .void or t.kind(xc.ty) == .void) return p.failAt(x.loc, "only one side of '?:' has a value", none);
    const classes_in = t.kind(xb.ty) == .record or t.kind(xc.ty) == .record;
    if (classes_in or (xb.category != .prvalue and xc.category != .prvalue and xb.ty.sameBare(xc.ty))) {
        // One side becomes the other: as a reference first, then as a value.
        const forms = [_]unit.Category{ .lvalue, .xvalue, .prvalue };
        for (forms) |f| {
            const to_c = try matching(p, b, &xc, f);
            const to_b = try matching(p, c, &xb, f);
            if (to_c == null and to_b == null) continue;
            if (to_c != null and to_b != null and to_c.? != to_b.?) {
                if (f != .prvalue) continue;
                return p.failAt(x.loc, "both sides of '?:' can become the other", none);
            }
            const target = to_c orelse to_b.?;
            y.b = try convert(p, b, target);
            y.c = try convert(p, c, target);
            y.ty = t.deref(target);
            y.category = f;
            return y;
        }
        return p.failAt(x.loc, "the sides of '?:' do not fit together", none);
    }
    const vb = try rvalue(p, b);
    const vc = try rvalue(p, c);
    const tb = u.tree(vb).ty;
    const tc = u.tree(vc).ty;
    if (isPointerLike(p, tb) or isPointerLike(p, tc)) {
        y.ty = try compositePointer(p, vb, vc, x.loc);
    } else if (tb.sameBare(tc)) {
        y.ty = tb.bare();
    } else {
        for ([_]Type{ tb, tc }) |z| if (!t.isArithmetic(z) and t.kind(z) != .complex and (t.kind(z) != .enum_ or isScoped(p, z))) return p.failAt(x.loc, "the sides of '?:' do not fit together", none);
        y.ty = if (t.kind(tb) == .complex or t.kind(tc) == .complex) try vectors.commonComplex(p, tb, tc) else try commonType(p, tb, tc);
    }
    y.b = try convert(p, vb, y.ty);
    y.c = try convert(p, vc, y.ty);
    y.category = .prvalue;
    return y;
}

/// The type `e` can take to match `other` in the given form, or null.
fn matching(p: *Parser, e: u32, other: *const Tree, form: unit.Category) Error!?Type {
    const t = &p.u.types;
    if (form != .prvalue and other.category != form) return null;
    const target = switch (form) {
        .lvalue => try t.lref(other.ty),
        .xvalue => try t.rref(other.ty),
        .prvalue => other.ty.bare(),
    };
    const c = try convert_.sequence(p, e, target, .{});
    if (!c.good() or (form != .prvalue and c.temporary)) return null;
    // A class does not lose what makes it derived, nor const.
    const from = p.u.tree(e).ty;
    if (form == .prvalue and t.kind(from) == .record and t.kind(target) == .record and c.rank == .exact and from.is_const and !other.ty.is_const) return null;
    return target;
}

fn index(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    if (x.c != none) {
        // C++23: any number of them.
        var args: [33]u32 = undefined;
        const n = u.list(x.c).len;
        if (n >= args.len) return error.NoSpace;
        args[0] = x.a;
        @memcpy(args[1..][0..n], u.list(x.c));
        if (try operator(p, x, .l_square, args[0 .. n + 1])) |c| return c;
        if (n != 1) return p.failAt(x.loc, "'[]' needs one number here", none);
        var y = x.*;
        y.b = args[1];
        y.c = none;
        return index(p, &y);
    }
    if (try operator(p, x, .l_square, &.{ x.a, x.b })) |c| return c;
    if (t.kind(u.tree(x.a).ty) == .vector) return vectors.index(p, x);
    var a = try plainOperand(p, x.a, &.{ .pointer, .integral }, x.loc);
    var b = try plainOperand(p, x.b, &.{ .integral, .pointer }, x.loc);
    // `2[a]`
    if (t.kind(u.tree(a).ty) != .pointer) std.mem.swap(u32, &a, &b);
    const ty = u.tree(a).ty;
    const n = u.tree(b).ty;
    if (t.kind(ty) != .pointer or !(t.isInteger(n) or (t.kind(n) == .enum_ and !isScoped(p, n)))) return p.failAt(x.loc, "'[]' needs a pointer and an integer", none);
    if (vla.isPointer(t, ty)) {
        const there = try p.make(try vla.moved(p, .plus, a, b, x.loc));
        return .{ .op = .unary, .sub = @backingInt(Kind.star), .a = there, .ty = t.pointee(ty), .category = .lvalue, .loc = x.loc };
    }
    try needSize(p, t.pointee(ty), x.loc);
    // *(a + b)
    const sum = try p.make(.{ .op = .binary, .sub = @backingInt(Kind.plus), .a = a, .b = try convert(p, b, try promoted(p, n)), .ty = ty.bare(), .loc = x.loc, .flags = .{ .checked = true } });
    return .{ .op = .unary, .sub = @backingInt(Kind.star), .a = sum, .ty = t.pointee(ty), .category = .lvalue, .loc = x.loc };
}

// ---- calls ----

/// What a call of a function with result `r` is.
pub fn asResult(p: *const Parser, y: *Tree, r: Type) void {
    y.ty = p.u.types.deref(r);
    y.category = switch (p.u.types.kind(r)) {
        .lref => .lvalue,
        // An rvalue reference to a function is an lvalue.
        .rref => if (p.u.types.kind(y.ty) == .func) .lvalue else .xvalue,
        else => .prvalue,
    };
    if (y.category == .prvalue and p.u.types.kind(y.ty) != .record) y.ty = y.ty.bare();
}

pub fn callFunction(p: *Parser, f: u32, args: []const u32, where: u32) Error!Tree {
    const u = p.u;
    if (try arg_pack.called(p, f, args, where)) |g| return callFunction(p, g, args, where);
    try needResult(p, f, where);
    if (old_c.isUnsaid(u, u.decl(f).ty)) {
        want(p, f);
        return old_c.call(p, try nameOf(p, f, where), u.decl(f).ty, args, where);
    }
    const l = try convert_.arguments(p, f, u.decl(f).ty, args, where);
    want(p, f);
    var y: Tree = .{ .op = .call, .a = try p.make(.{ .op = .name, .a = f, .ty = u.decl(f).ty, .category = .lvalue, .loc = where, .flags = .{ .checked = true } }), .b = l, .loc = where };
    asResult(p, &y, u.types.node(u.decl(f).ty).a);
    return y;
}

/// A call of the member function `f` with a settled object.
pub fn callMember(p: *Parser, object: u32, arrow: bool, f: u32, args: []const u32, where: u32) Error!u32 {
    const e = try p.make(try memberCall(p, object, arrow, false, 0, f, args, where));
    p.u.tree(e).flags.checked = true;
    return e;
}

/// `named`: `value` of the tree that names the function, or 0 (access.sig).
fn memberCall(p: *Parser, object: u32, arrow: bool, qualified: bool, named: u64, f: u32, args: []const u32, where: u32) Error!Tree {
    const u = p.u;
    const t = &u.types;
    try access.member(p, f, named, u.classType(if (arrow) t.pointee(u.tree(object).ty) else u.tree(object).ty) orelse none, where);
    if (u.funcOf(f).explicit_this) {
        const mark = u.stack.len;
        defer u.stack.len = mark;
        _ = try u.stack.add(try convert_.objectOf(p, object, arrow));
        _ = try u.stack.addAll(args);
        return callFunction(p, f, u.stack.from(mark), where);
    }
    try needResult(p, f, where);
    const l = try convert_.arguments(p, f, u.decl(f).ty, args, where);
    want(p, f);
    var o = object;
    if (!u.decl(f).flags.static) {
        // Up to the base that has the function, which has been asked about.
        const open = p.open_bases;
        p.open_bases = true;
        defer p.open_bases = open;
        const own = u.decl(u.memberOf(f).?).ty;
        if (arrow) {
            o = try rvalue(p, o);
            const c = t.pointee(u.tree(o).ty);
            o = try convert(p, o, try t.pointer(try t.withCv(own, c.is_const, c.is_volatile)));
            // Not null.
            if (u.tree(o).op == .cast) u.tree(o).flags.alt = true;
        } else {
            const x = u.tree(o).*;
            const c = try t.withCv(own, x.ty.is_const, x.ty.is_volatile);
            o = try convert(p, o, if (x.category == .lvalue) try t.lref(c) else try t.rref(c));
        }
    }
    const callee = try p.make(.{ .op = .member, .a = o, .b = f, .ty = u.decl(f).ty, .category = .lvalue, .loc = where, .flags = .{ .arrow = arrow, .qualified = qualified, .checked = true } });
    var y: Tree = .{ .op = .call, .a = callee, .b = l, .loc = where };
    asResult(p, &y, t.node(u.decl(f).ty).a);
    return y;
}

fn call(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const args = u.list(x.b);
    var c = x.a;
    while (u.tree(c).op == .paren) c = u.tree(c).a;
    const f = u.tree(c).*;
    if (f.op == .overloads) return callByName(p, x, &f, args, c == x.a);
    if (f.op == .member and f.flags.set) {
        const set = u.list(f.b);
        const d = try convert_.resolve(p, .{ .candidates = set, .explicit_args = f.c, .args = args, .object = f.a, .arrow = f.flags.arrow, .where = x.loc }, u.decl(set[0]).name);
        return memberCall(p, f.a, f.flags.arrow, f.flags.qualified, f.value, d, args, x.loc);
    }
    if (f.op == .pseudo_destroy) {
        if (args.len != 0) return p.failAt(x.loc, "a destructor has no arguments", none);
        return f;
    }
    if (t.kind(f.ty) == .record) {
        if (try convert_.needClass(p, f.ty, x.loc)) |_| {}
        const mark = u.stack.len;
        defer u.stack.len = mark;
        const s = try u.symbols.intern("operator()");
        _ = try lookup.inClass(u, u.classType(f.ty).?, s, .any);
        if (u.stack.len != mark) {
            const d = try convert_.resolve(p, .{ .candidates = u.stack.from(mark), .args = args, .object = c, .where = x.loc }, s);
            return memberCall(p, c, false, false, 0, d, args, x.loc);
        }
        // A conversion to a pointer to a function.
        const v = try classTo(p, c, .pointer) orelse return p.failAt(x.loc, "this object cannot be called", none);
        return callPointer(p, x, v, args);
    }
    if (t.kind(f.ty) == .bound_member) {
        // (x.*f)(...)
        const m = u.tree(f.b).ty;
        const ty = t.node(m).a;
        const l = try convert_.arguments(p, none, ty, args, x.loc);
        var y: Tree = .{ .op = .call, .a = c, .b = l, .loc = x.loc };
        asResult(p, &y, t.node(ty).a);
        return y;
    }
    return callPointer(p, x, c, args);
}

fn callPointer(p: *Parser, x: *const Tree, c: u32, args: []const u32) Error!Tree {
    const u = p.u;
    const t = &u.types;
    var ty = u.tree(c).ty;
    var v = c;
    if (t.kind(ty) != .func) {
        v = try rvalue(p, c);
        ty = u.tree(v).ty;
        ty = blocks.functionOf(u, ty) orelse if (t.isFuncPointer(ty)) t.pointee(ty) else return p.failAt(x.loc, "only a function can be called", none);
    }
    if (old_c.isUnsaid(u, ty)) return old_c.call(p, v, ty, args, x.loc);
    const l = try convert_.arguments(p, none, ty, args, x.loc);
    var y: Tree = .{ .op = .call, .a = v, .b = l, .loc = x.loc };
    asResult(p, &y, t.node(ty).a);
    return y;
}

fn callByName(p: *Parser, x: *const Tree, f: *const Tree, args: []const u32, bare: bool) Error!Tree {
    const u = p.u;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    for (0..u.list(f.a).len) |i| _ = try u.stack.add(u.list(f.a)[i]);
    // By the arguments, unless a member was found or the name is qualified or in parentheses.
    const has_member = u.stack.len != mark and u.memberOf(u.stack.items[mark]) != null;
    if (bare and !f.flags.qualified and !has_member) {
        var ts: [64]Type = undefined;
        if (args.len > ts.len) return error.NoSpace;
        for (args, ts[0..args.len]) |a, *ty| ty.* = if (u.types.kind(u.tree(a).ty) == .overloaded or u.tree(a).op == .braced) types.no_type else u.tree(a).ty;
        for (ts[0..args.len]) |ty| if (ty != types.no_type) {
            _ = try convert_.needClass(p, ty, x.loc);
        };
        try lookup.byArguments(u, f.c, ts[0..args.len], mark);
    }
    if (isAllocation(u.text(f.c)) and (u.stack.len == mark or u.memberOf(u.stack.items[mark]) == null)) try withImplicit(p, f.c, mark);
    if (u.stack.len == mark) {
        if (std.meta.stringToEnum(features.Builtin, u.text(f.c))) |b| return builtin(p, x, b, args);
        if (try builtins.libraryCall(p, x, f.c, args)) |y| return y;
        if (try gnu.call(p, x, f.c, args)) |y| return y;
        // On an x86 with whole registers; what is not for it, elements.sig does.
        if (try x86_vectors.call(p, x, f.c, args)) |y| return y;
        if (try elements.call(p, x, f.c, args)) |y| return y;
        if (try ms_known.declared(p, f.c, args.len, x.loc)) |own_fn| return callFunction(p, own_fn, args, x.loc);
        if (u.options.old == .c90) return callFunction(p, try old_c.undeclared(p, f.c, f.loc), args, x.loc);
        return p.failAt(f.loc, "'{s}' is not declared", f.c);
    }
    const d = try convert_.resolve(p, .{ .candidates = u.stack.from(mark), .explicit_args = f.b, .args = args, .where = x.loc }, f.c);
    if (u.memberOf(d) != null and (!u.decl(d).flags.static or u.funcOf(d).explicit_this)) return p.failAt(x.loc, "'{s}' needs an object", f.c);
    if (u.memberOf(d) != null) try access.member(p, d, f.value, none, f.loc);
    return callFunction(p, d, args, x.loc);
}

// ---- built-in functions ----

pub fn builtin(p: *Parser, x: *const Tree, b: features.Builtin, args: []const u32) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const Of = struct {
        result: Type,
        params: [3]Type = undefined,
        n: usize,

        fn make(result: Type, params: []const Type) @This() {
            var o: @This() = .{ .result = result, .n = params.len };
            @memcpy(o.params[0..params.len], params);
            return o;
        }
    };
    const void_ptr = try t.pointer(.basic(.void));
    const const_void_ptr = try t.pointer(try t.withCv(.basic(.void), true, false));
    const text = try t.pointer(try t.withCv(.basic(.char), true, false));
    const size = try sizeType(p);
    const int = Type.basic(.int);
    if ((b == .__builtin_operator_new or b == .__builtin_operator_delete) and args.len > 1) {
        // With an alignment or a size: one of the global functions.
        const spelled = try u.symbols.intern(if (b == .__builtin_operator_new) "operator new" else "operator delete");
        const mark = u.stack.len;
        defer u.stack.len = mark;
        _ = try lookup.inNamespace(u, unit.Unit.global, spelled, p.limit, .any);
        try withImplicit(p, spelled, mark);
        const d = try convert_.resolve(p, .{ .candidates = u.stack.from(mark), .args = args, .where = x.loc }, spelled);
        return callFunction(p, d, args, x.loc);
    }
    const s: Of = switch (b) {
        .__builtin_abort, .__builtin_trap, .__builtin_unreachable => Of.make(.basic(.void), &.{}),
        .__builtin_alloca => Of.make(void_ptr, &.{size}),
        .__builtin_assume => Of.make(.basic(.void), &.{.basic(.bool)}),
        .__builtin_assume_dereferenceable => Of.make(.basic(.void), &.{ const_void_ptr, size }),
        .__builtin_bswap16 => Of.make(.basic(.ushort), &.{.basic(.ushort)}),
        .__builtin_bswap32 => Of.make(.basic(.uint), &.{.basic(.uint)}),
        .__builtin_bswap64 => blk: {
            const w64 = if (t.intBits(size) == 64) size else Type.basic(.ullong);
            break :blk Of.make(w64, &.{w64});
        },
        .__builtin_clz, .__builtin_ctz, .__builtin_popcount, .__builtin_parity => Of.make(int, &.{.basic(.uint)}),
        .__builtin_clzl, .__builtin_ctzl, .__builtin_popcountl, .__builtin_parityl => Of.make(int, &.{.basic(.ulong)}),
        .__builtin_clzll, .__builtin_ctzll, .__builtin_popcountll, .__builtin_parityll => Of.make(int, &.{.basic(.ullong)}),
        .__builtin_ffs => Of.make(int, &.{int}),
        .__builtin_ffsl => Of.make(int, &.{.basic(.long)}),
        .__builtin_ffsll => Of.make(int, &.{.basic(.llong)}),
        .__builtin_expect => Of.make(.basic(.long), &.{ .basic(.long), .basic(.long) }),
        .__builtin_extract_return_addr => Of.make(void_ptr, &.{void_ptr}),
        .__builtin_frame_address, .__builtin_return_address => Of.make(void_ptr, &.{.basic(.uint)}),
        .__builtin_thread_pointer => Of.make(void_ptr, &.{}),
        .__builtin_huge_val => Of.make(.basic(.double), &.{}),
        .__builtin_huge_valf => Of.make(.basic(.float), &.{}),
        .__builtin_huge_vall => Of.make(.basic(.ldouble), &.{}),
        .__builtin_nan => Of.make(.basic(.double), &.{text}),
        .__builtin_nanf => Of.make(.basic(.float), &.{text}),
        .__builtin_nanl => Of.make(.basic(.ldouble), &.{text}),
        .__builtin_is_constant_evaluated => Of.make(.basic(.bool), &.{}),
        .__builtin_memchr => Of.make(void_ptr, &.{ const_void_ptr, int, size }),
        .__builtin_memcmp => Of.make(int, &.{ const_void_ptr, const_void_ptr, size }),
        .__builtin_memcpy, .__builtin_memmove => Of.make(void_ptr, &.{ void_ptr, const_void_ptr, size }),
        .__builtin_memset => Of.make(void_ptr, &.{ void_ptr, int, size }),
        .__builtin_operator_delete => Of.make(.basic(.void), &.{void_ptr}),
        .__builtin_operator_new => Of.make(void_ptr, &.{size}),
        .__builtin_strlen => Of.make(size, &.{text}),
        .__builtin_coro_resume, .__builtin_coro_destroy => Of.make(.basic(.void), &.{void_ptr}),
        .__builtin_coro_done => Of.make(.basic(.bool), &.{void_ptr}),
        .__builtin_coro_noop, .__builtin_coro_frame => Of.make(void_ptr, &.{}),
        .__builtin_coro_size => Of.make(size, &.{}),
        .__builtin_coro_promise => {
            // (address, alignment of the promise, whether the address is that of the promise)
            if (args.len != 3) return p.failAt(x.loc, "this built-in function has another number of arguments", none);
            const where = [_]u32{ try convert(p, args[0], void_ptr), try convert(p, args[1], size), try convert(p, args[2], .basic(.bool)) };
            for (where[1..]) |a| if (!p.isDependentTree(a)) {
                _ = try constant.integer(p, a);
            };
            return builtinCall(p, x, b, &where, void_ptr);
        },
        .__builtin_addressof => {
            if (args.len != 1) return p.failAt(x.loc, "this built-in function has one argument", none);
            const a = u.tree(args[0]);
            if (a.category != .lvalue) return p.failAt(x.loc, "this has no address", none);
            return .{ .op = .unary, .sub = @backingInt(Kind.amp), .a = args[0], .ty = try t.pointer(a.ty), .loc = x.loc };
        },
        .__builtin_assume_aligned => {
            // (pointer, alignment[, how far behind an aligned place])
            if (args.len != 2 and args.len != 3) return p.failAt(x.loc, "this built-in function has two or three arguments", none);
            var out: [3]u32 = undefined;
            for (args, 0..) |a, i| out[i] = try convert(p, a, if (i == 0) const_void_ptr else size);
            return builtinCall(p, x, b, out[0..args.len], void_ptr);
        },
        .__builtin_prefetch => {
            // (address[, whether it is written[, how long it is of use, from 0 to 3]])
            if (args.len == 0 or args.len > 3) return p.failAt(x.loc, "this built-in function has one to three arguments", none);
            var out: [3]u32 = undefined;
            for (args, 0..) |a, i| {
                out[i] = try convert(p, a, if (i == 0) const_void_ptr else int);
                if (i != 0 and !p.isDependentTree(a) and try constant.unsigned(p, a) > 2 * i - 1) return p.failAt(u.tree(a).loc, "this number is too large here", none);
            }
            return builtinCall(p, x, b, out[0..args.len], .basic(.void));
        },
        .__builtin_launder, .__builtin_constant_p => {
            if (args.len != 1) return p.failAt(x.loc, "this built-in function has one argument", none);
            const a = try rvalue(p, args[0]);
            const ty = u.tree(a).ty;
            if (b == .__builtin_launder and t.kind(ty) != .pointer) return p.failAt(x.loc, "a pointer is expected here", none);
            return builtinCall(p, x, b, &.{a}, if (b == .__builtin_launder) ty else int);
        },
        .__builtin_va_start, .__builtin_va_end, .__builtin_va_copy => return variadic.check(p, x, b, args),
        .__builtin_add_overflow, .__builtin_sub_overflow, .__builtin_mul_overflow => return overflow.check(p, x, b, args),
        .__builtin_complex, .__builtin_shufflevector, .__builtin_reduce_add, .__builtin_reduce_mul, .__builtin_reduce_and, .__builtin_reduce_or, .__builtin_reduce_xor, .__builtin_reduce_max, .__builtin_reduce_min => return vectors.builtin(p, x, b, args),
        else => return if (builtins.has(b)) builtins.check(p, x, b, args) else try atomics.check(p, x, b, args) orelse p.failAt(x.loc, "this built-in function is not supported yet", none),
    };
    if (args.len != s.n) return p.failAt(x.loc, "this built-in function has another number of arguments", none);
    var out: [4]u32 = undefined;
    for (args, s.params[0..s.n], 0..) |a, ty, i| out[i] = try convert(p, a, ty);
    return builtinCall(p, x, b, out[0..args.len], s.result);
}

/// The callee is a tree `nothing` whose `a` is the number of the function.
pub fn builtinCall(p: *Parser, x: *const Tree, b: features.Builtin, args: []const u32, result: Type) Error!Tree {
    const callee = try p.make(.{ .op = .nothing, .a = @backingInt(b), .loc = x.loc, .flags = .{ .checked = true } });
    return .{ .op = .call, .a = callee, .b = try p.u.makeList(args), .ty = result, .loc = x.loc };
}

// ---- casts ----

/// The category and type of something cast to `target`.
fn castTo(p: *const Parser, y: *Tree, target: Type) void {
    asResult(p, y, target);
}

fn cast(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const kind: unit.CastKind = @fromBackingInt(x.sub);
    if (x.value != 0 and u.options.arc) return objc_expr.bridge(p, x);
    var y = x.*;
    if (t.kind(x.ty) == .other_pointer and kind != .implicit and kind != .bit) {
        y.ty = t.valueOf(x.ty);
        return u.tree(try convert_.implicit(p, try p.make(y), x.ty.bare())).*;
    }
    const target = x.ty;
    if (u.target.word() == 4 and t.isInteger(target) and (kind == .c_style or kind == .reinterpret)) {
        // As a number it has all its 64 bits.
        const from = t.unatomic(u.tree(x.a).ty).bare();
        if (t.kind(from) == .other_pointer) {
            y.a = try convert_.implicit(p, x.a, from);
            castTo(p, &y, target);
            return y;
        }
    }
    const e = if (t.isRef(target) or t.kind(target) == .pointer or t.kind(target) == .member_ptr) x.a else try single(p, x.a);
    y.a = e;
    castTo(p, &y, target);
    switch (kind) {
        .implicit => return y,
        .bit => {
            const a = try layout.sizeOf(u, u.tree(e).ty, x.loc);
            const b = try layout.sizeOf(u, target, x.loc);
            if (a.size != b.size) return p.failAt(x.loc, "the types of a bit cast have different sizes", none);
            return y;
        },
        .constant => {
            if (try constCast(p, e, target)) return finishCast(p, y, e, target);
            return p.failAt(x.loc, "const_cast cannot do this", none);
        },
        .reinterpret => {
            const s = try single(p, e);
            if (try reinterpret(p, s, target)) return finishCast(p, y, s, target);
            return p.failAt(x.loc, "reinterpret_cast cannot do this", none);
        },
        .dynamic => return dynamicCast(p, x, e),
        .lanes => return vectors.convertLanes(p, x, e),
        .static => return try staticCast(p, &y, e, target) orelse p.failAt(x.loc, "static_cast cannot do this", none),
        .c_style, .functional => {
            // [expr.cast]: the first of these that works. Private bases do not stop it.
            const open = p.open_bases;
            p.open_bases = true;
            defer p.open_bases = open;
            if (try constCast(p, e, target)) return finishCast(p, y, e, target);
            if (try staticCast(p, &y, e, target)) |r| return r;
            const plain = try withoutInnerCv(p, target);
            if (plain != target) {
                var z = y;
                castTo(p, &z, plain);
                if (try staticCast(p, &z, e, plain)) |r| {
                    const inner = try p.make(r);
                    u.tree(inner).flags.checked = true;
                    y.a = inner;
                    return y;
                }
            }
            // `(void *)f`: no conversion chooses between functions, so there has to be only one.
            const s = try single(p, e);
            if (try reinterpret(p, s, target)) return finishCast(p, y, s, target);
            return p.failAt(x.loc, "this cast is not possible", none);
        },
    }
}

/// The type with const added at the level where a C cast may take it away.
fn withoutInnerCv(p: *Parser, target: Type) Error!Type {
    const t = &p.u.types;
    return switch (t.kind(target)) {
        .pointer => t.pointer(try t.withCv(t.pointee(target), true, true)),
        .lref => t.lref(try t.withCv(t.deref(target), true, true)),
        .rref => t.rref(try t.withCv(t.deref(target), true, true)),
        else => target,
    };
}

/// Reads the operand's value where the result is one.
fn finishCast(p: *Parser, from: Tree, e: u32, target: Type) Error!Tree {
    var y = from;
    if (!p.u.types.isRef(target)) y.a = try rvalue(p, e) else if (p.u.tree(e).category == .prvalue) return p.failAt(from.loc, "a value cannot be cast to a reference", none);
    return y;
}

fn sameWithoutCv(p: *const Parser, a: Type, b: Type) bool {
    const t = &p.u.types;
    var x = a;
    var y = b;
    while (!x.sameBare(y)) {
        const k = t.kind(x);
        if (k != t.kind(y) or (k != .pointer and k != .member_ptr and k != .array)) return false;
        if (k != .pointer and (t.node(x).b != t.node(y).b or t.node(x).hi != t.node(y).hi)) return false;
        x = t.node(x).a;
        y = t.node(y).a;
    }
    return true;
}

fn constCast(p: *Parser, e: u32, target: Type) Error!bool {
    const t = &p.u.types;
    const x = p.u.tree(e).*;
    if (t.isRef(target)) {
        const to = t.deref(target);
        if (!sameWithoutCv(p, x.ty, to) or t.kind(to) == .func) return false;
        return if (t.kind(target) == .lref) x.category == .lvalue else x.category != .prvalue or t.kind(to) == .record;
    }
    if (t.kind(target) != .pointer and t.kind(target) != .member_ptr) return false;
    if (t.kind(t.node(target).a) == .func or t.kind(x.ty) == .overloaded) return false;
    return sameWithoutCv(p, try t.decay(x.ty), target);
}

fn staticCast(p: *Parser, y: *const Tree, e: u32, target: Type) Error!?Tree {
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e).*;
    if (t.kind(target) == .void) {
        var z = y.*;
        z.a = e;
        return z;
    }
    if (t.kind(target) == .record) {
        const made = try convert_.construct(p, target, &.{e}, .{ .explicit = true, .converting = true }, x.loc);
        return u.tree(made).*;
    }
    // Down to a derived class, by reference or pointer.
    const pointers = t.kind(target) == .pointer;
    if (pointers or t.isRef(target)) {
        const from = if (pointers) t.pointee(try t.decay(if (t.kind(x.ty) == .overloaded) Type.basic(.int) else x.ty)) else x.ty;
        const to = t.node(target).a;
        const f = if (pointers and t.kind(try t.decay(if (t.kind(x.ty) == .overloaded) Type.basic(.int) else x.ty)) != .pointer) null else u.classType(from);
        if (f != null and u.classType(to) != null and f.? != u.classType(to).?) {
            _ = try convert_.needClass(p, to, x.loc);
            if (lookup.derives(u, u.classType(to).?, f.?)) {
                if (!to.covers(from)) return null;
                const path = (try layout.findBase(u, u.classType(to).?, f.?)) orelse return null;
                if (path.ambiguous or path.through != none) return p.failAt(x.loc, "the way down goes through a virtual or doubled base", none);
                try access.conversion(p, if (pointers) try t.decay(x.ty) else x.ty, target, true, x.loc);
                return try finishCast(p, y.*, e, target);
            }
        }
        // An lvalue as an rvalue.
        if (t.kind(target) == .rref and x.category == .lvalue and to.covers(x.ty)) {
            if (x.ty.sameBare(to)) return try finishCast(p, y.*, e, target);
            // The base in it, not a copy of that.
            const b = u.classType(to);
            if (f != null and b != null and f.? != b.?) {
                _ = try convert_.needClass(p, x.ty, x.loc);
                if (lookup.derives(u, f.?, b.?)) {
                    const path = (try layout.findBase(u, f.?, b.?)) orelse return null;
                    if (path.ambiguous) return p.failAt(x.loc, "the class has this base more than once", none);
                    try access.conversion(p, x.ty, target, false, x.loc);
                    return try finishCast(p, y.*, e, target);
                }
            }
        }
    }
    var c = try convert_.sequence(p, e, target, .{ .explicit = true });
    if (c.good()) {
        // The program says that it wants this.
        if (c.loose) |*how| how.warning = "";
        const v = try convert_.apply(p, e, &c, target);
        var z = u.tree(v).*;
        if (v == e and !t.isRef(target) and z.op != .construct) {
            z = y.*;
            z.a = v;
        } else if (z.op == .cast and z.sub == @backingInt(unit.CastKind.implicit) and t.isInteger(target)) {
            // The program wrote it: warnings.sig looks for those it did not.
            z.sub = y.sub;
        }
        return z;
    }
    if (t.isRef(target)) return null;
    const v = try rvalue(p, try single(p, e));
    const from = u.tree(v).ty;
    var z = y.*;
    z.a = v;
    if (vectors.isWide(t, from) or vectors.isWide(t, target)) return if (try vectors.casts(p, from, target)) z else null;
    const number = t.isArithmetic(from) or t.kind(from) == .enum_;
    // Numbers and enumerations, scoped ones too.
    if (number and (t.isArithmetic(target) or t.kind(target) == .enum_)) return z;
    if (t.kind(from) == .pointer and t.kind(target) == .pointer and t.kind(t.pointee(from)) == .void and t.pointee(target).covers(t.pointee(from)) and t.kind(t.pointee(target)) != .func) return z;
    if (t.kind(from) == .member_ptr and t.kind(target) == .member_ptr and t.node(from).a == t.node(target).a) {
        const a = u.classType(t.memberClass(from));
        const b = u.classType(t.memberClass(target));
        if (a != null and b != null and lookup.derives(u, a.?, b.?)) return z;
    }
    return null;
}

fn reinterpret(p: *Parser, e: u32, target: Type) Error!bool {
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e).*;
    if (t.kind(x.ty) == .overloaded) return false;
    if (t.isRef(target)) return x.category != .prvalue and (t.kind(target) == .rref or x.category == .lvalue);
    const from = try t.decay(x.ty);
    const a = t.kind(from);
    const b = t.kind(target);
    if (from.sameBare(target)) return t.isScalar(from);
    if (a == .vector or b == .vector) return a != .complex and b != .complex and try vectors.casts(p, from, target);
    if (a == .pointer and b == .pointer) return true;
    if (a == .member_ptr and b == .member_ptr) return (t.kind(t.node(from).a) == .func) == (t.kind(t.node(target).a) == .func);
    if ((a == .pointer or a == .nullptr) and t.isInteger(target)) return t.intBits(target) >= t.intBits(t.sizeType());
    if ((t.isInteger(from) or a == .enum_) and b == .pointer) return true;
    return false;
}

fn dynamicCast(p: *Parser, x: *const Tree, e: u32) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const target = x.ty;
    var y = x.*;
    castTo(p, &y, target);
    const pointers = t.kind(target) == .pointer;
    if (!pointers and !t.isRef(target)) return p.failAt(x.loc, "dynamic_cast makes a pointer or reference to a class", none);
    const v = if (pointers) try rvalue(p, e) else e;
    const from = if (pointers) (if (t.kind(u.tree(v).ty) == .pointer) t.pointee(u.tree(v).ty) else return p.failAt(x.loc, "dynamic_cast needs a pointer here", none)) else u.tree(v).ty;
    const to = t.node(target).a;
    const f = try convert_.needClass(p, from, x.loc) orelse return p.failAt(x.loc, "dynamic_cast needs a class", none);
    if (!to.covers(from)) return p.failAt(x.loc, "dynamic_cast cannot take const away", none);
    const d = u.classType(to);
    if (d == null and !(pointers and t.kind(to) == .void)) return p.failAt(x.loc, "dynamic_cast makes a pointer or reference to a class", none);
    if (d) |c| {
        _ = try convert_.needClass(p, to, x.loc);
        // Upwards it is an ordinary conversion.
        if (c == f or lookup.derives(u, f, c)) return u.tree(try convert(p, e, target)).*;
    }
    if (!u.classOf(f).polymorphic) return p.failAt(x.loc, "'{s}' has no virtual functions", u.decl(f).name);
    if (!u.options.rtti) return p.failAt(x.loc, "dynamic_cast needs RTTI, which is switched off", none);
    y.a = v;
    return y;
}

// ---- making objects ----

fn construct(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const args = u.list(x.b);
    var ty = x.ty;
    if (t.classToFind(ty) != null) ty = try guides.find(p, ty, args, .{ .braces = x.flags.braces, .explicit = true }, x.loc);
    if (t.isRef(ty)) {
        if (args.len != 1) return p.failAt(x.loc, "a reference is made from one thing", none);
        return u.tree(try convert_.into(p, args[0], ty, .{ .explicit = true })).*;
    }
    if (t.kind(ty) == .record) {
        const made = try convert_.construct(p, ty, args, .{ .braces = x.flags.braces, .explicit = true, .value = args.len == 0 }, x.loc);
        return u.tree(made).*;
    }
    if (t.kind(ty) == .auto) {
        // A copy.
        if (args.len != 1) return p.failAt(x.loc, "'auto' needs one value", none);
        if (u.tree(args[0]).op == .braced) return p.failAt(x.loc, "the type of this is not clear", none);
        const e = try single(p, args[0]);
        const k = t.kind(u.tree(e).ty);
        if (k == .overloaded or k == .bound_member or k == .void) return p.failAt(x.loc, "the type of this is not clear", none);
        return u.tree(try convert(p, e, (try t.decay(u.tree(e).ty)).bare())).*;
    }
    if (t.kind(ty) == .void) {
        if (args.len != 0) return p.failAt(x.loc, "void has no value", none);
        var y = x.*;
        y.b = try u.makeList(&.{});
        return y;
    }
    if (x.flags.braces and t.kind(ty) == .array) return elements.array(p, ty, x.b, x.loc);
    if (args.len == 0) {
        const e = try convert_.zero(p, ty, x.loc);
        return if (vectors.isWide(t, ty)) vectors.whole(e, ty, x.loc) else u.tree(e).*;
    }
    if (args.len != 1 and !(x.flags.braces and vectors.isWide(t, ty))) return p.failAt(x.loc, "one value is expected here", none);
    const l = if (x.flags.braces) try p.make(.{ .op = .braced, .b = x.b, .ty = .basic(.braced), .loc = x.loc, .flags = .{ .checked = true } }) else args[0];
    if (x.flags.braces) {
        const e = try convert(p, l, ty);
        return if (vectors.isWide(t, ty)) vectors.whole(e, ty, x.loc) else u.tree(e).*;
    }
    const bases = p.open_bases;
    p.open_bases = true;
    defer p.open_bases = bases;
    return (try staticCast(p, &.{ .op = .cast, .sub = @backingInt(unit.CastKind.functional), .a = l, .ty = ty.bare(), .loc = x.loc }, l, ty)) orelse p.failAt(x.loc, "this conversion is not possible", none);
}

/// operator new or delete for class `c` (or none): candidates on the stack.
pub fn allocationFunctions(p: *Parser, spelled: []const u8, c: ?u32, is_global: bool) Error!void {
    const u = p.u;
    const s = try u.symbols.intern(spelled);
    const mark = u.stack.len;
    if (c) |k| if (!is_global) {
        _ = try lookup.inClass(u, k, s, .any);
        if (u.stack.len != mark) return;
    };
    // Also what is declared behind the template that has the `new`, as with GCC and Clang.
    _ = try lookup.inNamespace(u, unit.Unit.global, s, lookup.no_limit, .any);
}

fn isAllocation(s: []const u8) bool {
    for ([_][]const u8{ "operator new", "operator new[]", "operator delete", "operator delete[]" }) |x| {
        if (std.mem.eql(u8, s, x)) return true;
    }
    return false;
}

/// The global operator new or delete `sym` that every program has, [basic.stc.dynamic]: what nobody
/// has declared is declared now. All of them are candidates behind those from `mark` on.
pub fn withImplicit(p: *Parser, sym: Sym, mark: u32) Error!void {
    const u = p.u;
    const spelled = u.text(sym);
    const is_new = std.mem.startsWith(u8, spelled, "operator new");
    const size = try sizeType(p);
    const memory = try u.types.pointer(.basic(.void));
    const a = if (u.std_scope == none) none else u.named(u.std_scope, u.known.align_val_t);
    const alignment: Type = if (a == none) types.no_type else u.decl(a).ty;
    const Signature = struct { n: usize, params: [3]Type };
    const first = if (is_new) size else memory;
    const forms = [_]Signature{
        .{ .n = 1, .params = .{ first, size, size } },
        .{ .n = 2, .params = .{ first, alignment, size } },
        .{ .n = 2, .params = .{ first, size, size } },
        .{ .n = 3, .params = .{ first, size, alignment } },
    };
    // Only what gives memory back can be told the size.
    for (forms[0..if (is_new) 2 else forms.len]) |*k| {
        const params = k.params[0..k.n];
        if (std.mem.indexOfScalar(Type, params, types.no_type) != null) continue;
        var d = u.named(unit.Unit.global, sym);
        while (d != none) : (d = u.decl(d).next) {
            if (u.decl(d).kind == .function and std.mem.eql(Type, u.types.params_of(u.decl(d).ty), params)) break;
        }
        if (d == none) {
            const scope = try u.newScope(.function, unit.Unit.global, none);
            const l = u.extra.len;
            for (params, 0..) |ty, i| _ = try u.extra.add(try u.declare(.{ .kind = .parameter, .scope = scope, .ty = ty, .a = @intCast(i) }));
            d = try u.newFunction(.{
                .kind = .function,
                .name = sym,
                .scope = unit.Unit.global,
                .inner = scope,
                .ty = try u.types.func(if (is_new) memory else .basic(.void), params, .{ .noexcept = !is_new }),
            }, .{
                .role = .operator,
                .op = if (is_new) .kw_new else .kw_delete,
                .array = std.mem.endsWith(u8, spelled, "[]"),
                .params = l,
                .nparams = @intCast(params.len),
            });
            u.scope(scope).decl = d;
        }
        if (std.mem.indexOfScalar(u32, u.stack.from(mark), d) == null) _ = try u.stack.add(d);
    }
}

fn new(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    var y = x.*;
    var ty = t.pointee(x.ty);
    if (t.classToFind(ty) != null) {
        const l: []const u32 = if (x.a == none) &.{} else u.list(u.tree(x.a).b);
        ty = try guides.find(p, ty, l, .{ .braces = x.a != none and u.tree(x.a).op == .braced, .explicit = true }, x.loc);
        y.ty = try t.pointer(ty);
    } else if (t.kind(ty) == .auto) {
        const l = if (x.a == none) none else u.tree(x.a).b;
        if (u.list(l).len != 1) return p.failAt(x.loc, "'new auto' needs one value", none);
        ty = try t.decay(u.tree(u.list(l)[0]).ty);
        y.ty = try t.pointer(ty);
    }
    if (x.c == none and !x.flags.braces and t.kind(ty) == .array and !t.node(ty).flags.unknown) {
        // A name for an array type.
        y.c = try exprs.integer(p, x.loc, t.arrayLen(ty), try sizeType(p));
        ty = t.node(ty).a;
        y.ty = try t.pointer(ty);
    }
    // The elements behind all dimensions.
    var inner = ty;
    while (t.kind(inner) == .array) inner = t.node(inner).a;
    const class = try convert_.needClass(p, t.cvOf(inner), x.loc);
    if (class) |c| try template.complete(p, c, x.loc);
    const z = try layout.sizeOf(u, ty, x.loc);
    const array = y.c != none or x.flags.braces;
    if (y.c != none) y.c = try convert(p, y.c, try sizeType(p));
    // The function: (size[, alignment], placed arguments).
    const mark = u.stack.len;
    defer u.stack.len = mark;
    try allocationFunctions(p, if (array) "operator new[]" else "operator new", class, x.flags.alt);
    if (z.alignment > 16 and (u.stack.len == mark or u.memberOf(u.stack.items[mark]) == null)) try withImplicit(p, try u.symbols.intern(if (array) "operator new[]" else "operator new"), mark);
    const n = u.stack.len;
    // What takes the memory back when the object cannot be made.
    if (class) |c| if (!x.flags.alt) {
        const form = try dealloc.usual(u, c, array, z.alignment, true);
        if (form) |y_| if (y_.f != none and !u.funcOf(y_.f).deleted) want(p, y_.f);
    };
    // What the plain ones promise.
    const most = target_more.newAlign(u.target);
    if (n == mark or (u.list(x.b).len == 0 and z.alignment <= most and onlyPlacement(u, u.stack.from(mark)))) {
        // Declared by nobody: the plain one is known to the compiler; others need <new>.
        if (u.list(x.b).len != 0) return p.failAt(x.loc, "placement new needs <new>", none);
        if (z.alignment > most) return p.failAt(x.loc, "new for this alignment needs <new>", none);
        y.b = none;
    } else {
        var args: [18]u32 = undefined;
        const placed = u.list(x.b);
        if (placed.len + 2 > args.len) return error.NoSpace;
        args[0] = try exprs.integer(p, x.loc, z.size, try sizeType(p));
        var k: usize = 1;
        if (z.alignment > most) {
            const d = if (u.std_scope == none) none else u.named(u.std_scope, u.known.align_val_t);
            // Without <new> nobody can have declared one that takes an alignment.
            if (d == none and placed.len == 0) return p.failAt(x.loc, "new for this alignment needs <new>", none);
            if (d != none) {
                args[1] = try exprs.integer(p, x.loc, z.alignment, u.decl(d).ty);
                k = 2;
            }
        }
        for (placed, args[k..][0..placed.len]) |a, *b| b.* = a;
        // [expr.new]: one of a class may know nothing of alignments.
        if (k == 2 and try convert_.choose(p, .{ .candidates = u.stack.from(mark), .args = args[0 .. 2 + placed.len], .where = x.loc }) == .none) {
            for (placed, args[1..][0..placed.len]) |a, *b| b.* = a;
            k = 1;
        }
        const f = try convert_.resolve(p, .{ .candidates = u.stack.from(mark), .args = args[0 .. k + placed.len], .where = x.loc }, u.decl(u.stack.items[mark]).name);
        if (class) |c| if (u.memberOf(f) != null) try access.member(p, f, access.keep(c), none, x.loc);
        // `b` becomes the call; the size of an array is put in by the lowering.
        const c = try p.make(try callFunction(p, f, args[0 .. k + placed.len], x.loc));
        u.tree(c).flags.checked = true;
        y.b = c;
    }
    // What is made there.
    if (x.a == none) {
        if (class != null) y.a = try defaultObject(p, ty, x.loc);
    } else {
        const init = u.tree(x.a).*;
        const args = u.list(init.b);
        if (array) {
            const how: convert_.Constructing = .{ .explicit = true, .value = true, .braces = init.op == .braced };
            if (class) |c| try needDestructor(p, c, x.loc);
            if (args.len == 0 and !x.flags.braces) {
                y.a = if (class != null) try convert_.construct(p, inner, &.{}, how, x.loc) else try convert_.zero(p, inner, x.loc);
                return y;
            }
            y.a = try firstValues(p, ty, &init, x.loc);
            const count = t.arrayLen(u.tree(y.a).ty);
            if (x.flags.braces) {
                y.c = try exprs.integer(p, x.loc, count, try sizeType(p));
                y.flags.braces = false;
            }
            const n_ = try lengthOf(p, y.c);
            if (n_) |k| if (k < count) return p.failAt(x.loc, "there are more values than elements", none);
            // What the others are made from.
            if (class != null and (n_ == null or n_.? > count)) u.tree(y.a).c = try convert_.construct(p, inner, &.{}, how, x.loc);
        } else {
            const e = try p.make(.{ .op = .construct, .b = init.b, .ty = ty, .loc = x.loc, .flags = .{ .braces = init.op == .braced } });
            try settle(p, e);
            y.a = e;
        }
    }
    return y;
}

/// The values that `new` was given for an array of `ty`: a tree of an array type that is as long as
/// the list.
fn firstValues(p: *Parser, ty: Type, init: *const Tree, where: u32) Error!u32 {
    const u = p.u;
    const args = u.list(init.b);
    const any = try u.types.arrayUnknown(ty);
    if (args.len == 1 and u.tree(args[0]).op == .string and convert_.isCharacter(p, ty)) return convert_.string(p, args[0], any, where);
    if (init.op == .braced) return convert_.aggregate(p, any, args, where);
    // In parentheses each one is the value of one element.
    const mark = u.stack.len;
    for (0..args.len) |i| _ = try u.stack.add(try convert(p, u.list(init.b)[i], ty));
    return p.make(.{ .op = .braced, .b = try u.popList(mark), .ty = try u.types.array(ty, args.len), .loc = where, .flags = .{ .checked = true } });
}
/// The number of elements, if it is constant.
fn lengthOf(p: *Parser, e: u32) Error!?u64 {
    const log = p.u.log;
    const refused = log.refused;
    log.quiet += 1;
    defer {
        log.quiet -= 1;
        log.refused = refused;
    }
    const v = constant.value(p, e) catch |x| return if (x == error.NoSpace) x else null;
    return if (v == .int) std.math.cast(u64, v.int) else null;
}

/// Whether none of these functions of the global namespace takes a size alone: the one that does
/// is there without being declared.
fn onlyPlacement(u: *const unit.Unit, xs: []const u32) bool {
    for (xs) |f| {
        if (u.decl(f).kind != .function or u.memberOf(f) != null) return false;
        if (u.types.params_of(u.decl(f).ty).len < 2) return false;
        const second = u.decl(u.paramsOf(f)[1]);
        if (!second.init_tokens.empty() or second.init != none) return false;
    }
    return true;
}

fn delete(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const t = &u.types;
    var y = x.*;
    y.a = try plainOperand(p, x.a, &.{.pointer}, x.loc);
    const ty = u.tree(y.a).ty;
    if (t.kind(ty) != .pointer or t.kind(t.pointee(ty)) == .func) return p.failAt(x.loc, "only a pointer to an object can be deleted", none);
    if (t.kind(t.pointee(ty)) == .void) return p.failAt(x.loc, "a void* cannot be deleted", none);
    if (try convert_.needClass(p, t.pointee(ty), x.loc)) |c| {
        if (!u.classOf(c).complete) return p.failAt(x.loc, "the class '{s}' is not complete", u.decl(c).name);
        try layout.layOut(u, c);
        const form: dealloc.Form = if (x.flags.alt) .{} else try dealloc.usual(u, c, x.flags.braces, u.classOf(c).full_align, false) orelse return p.failAt(x.loc, "no operator delete of class '{s}' fits", u.decl(c).name);
        if (form.f != none) {
            if (u.funcOf(form.f).deleted) return p.failAt(x.loc, "the operator delete of class '{s}' is deleted", u.decl(c).name);
            if (u.memberOf(form.f) != null) try access.member(p, form.f, access.keep(c), none, x.loc);
            y.b = form.f;
            want(p, y.b);
        }
        // A destroying one does what the destructor would.
        if (!form.destroying) try needDestructor(p, c, x.loc) else {
            const d = try classes.special(p, c, .destructor);
            if (d != none and !u.funcOf(d).deleted) want(p, d);
        }
    }
    return y;
}

/// A class's destructor will be called.
pub fn needDestructor(p: *Parser, c: u32, where: u32) Error!void {
    return destroyed(p, c, .destructor, where);
}
fn destroyed(p: *Parser, c: u32, what: access.What, where: u32) Error!void {
    const d = try classes.special(p, c, .destructor);
    if (d == none) return;
    if (p.u.funcOf(d).deleted) return p.failAt(where, "the destructor of '{s}' is deleted", p.u.decl(c).name);
    try access.ask(p, .{ .what = what, .d = d, .where = where });
    want(p, d);
}

/// `T x;`: the constructor without arguments, for an array that of every element; none for what has no class.
pub fn defaultObject(p: *Parser, ty: Type, where: u32) Error!u32 {
    return defaultPart(p, ty, false, where);
}
fn defaultPart(p: *Parser, ty: Type, is_base: bool, where: u32) Error!u32 {
    const t = &p.u.types;
    var of = ty;
    while (t.kind(of) == .array) of = t.node(of).a;
    const class = p.u.classType(of) orelse return none;
    try destroyed(p, class, if (is_base) .base_destructor else .destructor, where);
    return convert_.construct(p, of, &.{}, .{ .explicit = true, .base = is_base }, where);
}

// ---- noexcept ----

/// Whether carrying out a settled expression can throw, [except.spec].
pub fn mayThrow(p: *Parser, i: u32) Error!bool {
    const u = p.u;
    if (i == none) return false;
    const x = u.tree(i).*;
    switch (x.op) {
        .throw, .co_await => return true,
        .paren, .unary, .postfix, .materialize => return mayThrow(p, x.a),
        .statement_expr => {
            // Only what compare.sig made is known to have nothing else.
            if (!x.flags.alt) return true;
            const s = u.tree(u.list(x.b)[0]).b;
            for (0..u.list(s).len) |k| if (try mayThrow(p, u.decl(u.list(s)[k]).init)) return true;
            return mayThrow(p, x.a);
        },
        .cast => return (x.sub == @backingInt(unit.CastKind.dynamic) and x.category != .prvalue) or try mayThrow(p, x.a),
        .default_arg => return mayThrow(p, u.decl(x.a).init),
        .binary, .assign, .index => return try mayThrow(p, x.a) or try mayThrow(p, x.b),
        .conditional => return try mayThrow(p, x.a) or try mayThrow(p, x.b) or try mayThrow(p, x.c),
        .member => return if (u.decl(x.b).kind == .function) functionThrows(p, x.b) else mayThrow(p, x.a),
        .name => return false,
        .braced => {
            for (0..u.list(x.b).len) |k| if (try mayThrow(p, u.list(x.b)[k])) return true;
            return mayThrow(p, x.c);
        },
        .construct => {
            if (x.a != none and try functionThrows(p, x.a)) return true;
            if (u.classType(x.ty)) |c| {
                const d = try classes.special(p, c, .destructor);
                if (d != none and try functionThrows(p, d)) return true;
            }
            for (0..u.list(x.b).len) |k| if (try mayThrow(p, u.list(x.b)[k])) return true;
            return false;
        },
        .call => {
            const f = u.tree(x.a).*;
            for (0..u.list(x.b).len) |k| if (try mayThrow(p, u.list(x.b)[k])) return true;
            if (f.op == .nothing) return switch (@as(features.Builtin, @fromBackingInt(@as(u8, @intCast(f.a))))) {
                .__builtin_operator_new, .__builtin_coro_resume, .__builtin_coro_destroy => true,
                else => false,
            };
            if (f.op == .name and u.decl(f.a).kind == .function) return functionThrows(p, f.a);
            if (f.op == .member and u.decl(f.b).kind == .function) return try mayThrow(p, f.a) or try functionThrows(p, f.b);
            if (f.ty != types.no_type and u.types.kind(f.ty) == .pointer and u.types.kind(u.types.pointee(f.ty)) == .func) return !u.types.node(u.types.pointee(f.ty)).flags.noexcept or try mayThrow(p, x.a);
            return true;
        },
        .new => {
            if (x.b == none) return true;
            return try mayThrow(p, x.b) or try mayThrow(p, x.a) or try mayThrow(p, x.c);
        },
        .delete => {
            const c = u.classType(u.types.pointee(u.tree(x.a).ty)) orelse return mayThrow(p, x.a);
            if (x.b != none) if (dealloc.formOf(u, x.b)) |y| if (y.destroying) return try functionThrows(p, x.b) or try mayThrow(p, x.a);
            const d = try classes.special(p, c, .destructor);
            return (d != none and try functionThrows(p, d)) or try mayThrow(p, x.a);
        },
        else => return false,
    }
}

fn functionThrows(p: *Parser, f: u32) Error!bool {
    if (!p.u.funcOf(f).noexcept_tokens.empty()) try decls.readNoexcept(p, f);
    return !p.u.types.node(p.u.decl(f).ty).flags.noexcept;
}

// ---- declarations ----

pub fn decltypeOf(p: *Parser, i: u32, paren: bool) Error!Type {
    const u = p.u;
    const t = &u.types;
    const x = u.tree(i).*;
    if (!paren and x.op != .paren) switch (x.op) {
        .name => return u.decl(x.a).ty,
        .member => if (!x.flags.set) return u.decl(x.b).ty,
        else => {},
    };
    const e = try single(p, i);
    const y = u.tree(e).*;
    if (t.kind(y.ty) == .overloaded or t.kind(y.ty) == .bound_member) return p.failAt(y.loc, "it is not clear which function is meant", none);
    if (!paren and y.op == .name and u.decl(y.a).kind == .function) return y.ty;
    var inner = e;
    while (u.tree(inner).op == .paren) inner = u.tree(inner).a;
    if (u.tree(inner).op == .name) if (try lambdas.typeInside(p, u.tree(inner).a)) |ty| return t.lref(ty);
    return switch (y.category) {
        .lvalue => t.lref(y.ty),
        .xvalue => t.rref(y.ty),
        .prvalue => y.ty,
    };
}

/// What `auto` stands for when a variable of type `pattern` is made from `e`, put into the type.
pub fn deduceAuto(p: *Parser, pattern: Type, e: u32, where: u32) Error!Type {
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e).*;
    if (t.classToFind(pattern) != null) {
        const one: []const u32 = &.{e};
        return guides.find(p, pattern, if (x.op == .braced) u.list(x.b) else one, .{ .braces = x.op == .braced }, where);
    }
    if (t.kind(pattern) == .decltype_auto) return decltypeOf(p, e, x.op == .paren);
    if (x.op == .braced) {
        // A std::initializer_list of what all elements are.
        const r = t.isRef(pattern);
        const plain = if (r) t.node(pattern).a else pattern;
        if (t.kind(plain) != .auto) return p.failAt(where, "a list in braces does not fit the declared type", none);
        const l = try t.withCv(try listType(p, u.list(x.b), where), plain.is_const, plain.is_volatile);
        if (!r) return l;
        return if (t.kind(pattern) == .lref) t.lref(l) else t.rref(l);
    }
    const f = try single(p, e);
    const y = u.tree(f).*;
    if (t.kind(y.ty) == .overloaded or t.kind(y.ty) == .void) return p.failAt(where, "the type of this variable is not clear", none);
    if (t.kind(pattern) == .auto) return (try t.decay(y.ty)).bare();
    // `auto&&` keeps lvalues lvalues.
    if (t.kind(pattern) == .rref and t.kind(t.node(pattern).a) == .auto and !t.node(pattern).a.hasCv() and y.category == .lvalue) return t.lref(y.ty);
    const r = t.isRef(pattern);
    const from = if (r) y.ty else try t.decay(y.ty);
    return try replaceAuto(p, pattern, if (r) t.node(pattern).a else pattern, from) orelse p.failAt(where, "the initializer does not fit the declared type", none);
}

/// std::initializer_list<T>, where T is the type of every element.
fn listType(p: *Parser, xs: []const u32, where: u32) Error!Type {
    const u = p.u;
    const t = &u.types;
    var of: Type = types.no_type;
    for (0..xs.len) |i| {
        const e = try single(p, xs[i]);
        const x = u.tree(e).*;
        if (x.op == .braced or t.kind(x.ty) == .overloaded or t.kind(x.ty) == .void) return p.failAt(where, "the type of this list is not clear", none);
        const one = (try t.decay(x.ty)).bare();
        if (of != types.no_type and !t.same(of, one)) return p.failAt(where, "the elements of this list have several types", none);
        of = one;
    }
    if (of == types.no_type) return p.failAt(where, "the type of an empty list is not known", none);
    if (u.std_scope == none) return p.failAt(where, "a list in braces needs <initializer_list>", none);
    const f = try lookup.inNamespace(u, u.std_scope, u.known.initializer_list, lookup.anything, .any);
    const d = f.one(u);
    u.stack.len = f.mark;
    if (d == none or u.decl(d).kind != .template) return p.failAt(where, "a list in braces needs <initializer_list>", none);
    return (try template.typeFor(p, d, try t.list(&.{.{ .kind = .type, .ty = of }}), where)) orelse p.failAt(where, "a list in braces needs <initializer_list>", none);
}

/// The whole `pattern` with its `auto` replaced so that `part` of it becomes `from`.
fn replaceAuto(p: *Parser, pattern: Type, part: Type, from: Type) Error!?Type {
    const t = &p.u.types;
    var a = part;
    var b = from;
    while (t.kind(a) != .auto) {
        if (t.kind(a) != t.kind(b)) return null;
        switch (t.kind(a)) {
            .pointer => {},
            .member_ptr => if (t.node(a).b != t.node(b).b) return null,
            else => return null,
        }
        a = t.node(a).a;
        b = t.node(b).a;
    }
    // const that the pattern has already is not a part of auto.
    var found = b;
    if (a.is_const) found.is_const = false;
    if (a.is_volatile) found.is_volatile = false;
    return try putAuto(p, pattern, found);
}
fn putAuto(p: *Parser, pattern: Type, found: Type) Error!Type {
    const t = &p.u.types;
    var r = switch (t.kind(pattern)) {
        .auto => {
            var x = try t.withCv(found, pattern.is_const, pattern.is_volatile);
            if (pattern.own != .strong) x.own = pattern.own;
            return x;
        },
        .pointer => try t.pointer(try putAuto(p, t.node(pattern).a, found)),
        .lref => return t.lref(try putAuto(p, t.node(pattern).a, found)),
        .rref => return t.rref(try putAuto(p, t.node(pattern).a, found)),
        .member_ptr => try t.memberPointer(t.memberClass(pattern), try putAuto(p, t.node(pattern).a, found)),
        else => return pattern,
    };
    r.is_const = pattern.is_const;
    r.is_volatile = pattern.is_volatile;
    r.is_restrict = pattern.is_restrict;
    r.own = pattern.own;
    r.loose = pattern.loose;
    return r;
}

pub fn hasAuto(p: *const Parser, ty: Type) bool {
    const t = &p.u.types;
    var x = ty;
    while (true) switch (t.kind(x)) {
        .auto, .decltype_auto => return true,
        .pointer, .lref, .rref, .member_ptr => x = t.node(x).a,
        else => return false,
    };
}

/// Gives variable `v` its initializer: `e` is a list `construct` for `(x, y)`, a `braced` tree, or an expression.
pub fn initialize(p: *Parser, v: u32, form: Form, e: u32, where: u32) Error!void {
    const u = p.u;
    const t = &u.types;
    var x = e;
    if (e != none) {
        const kids = u.tree(e).*;
        // `(x)`: the list itself is no expression.
        if (kids.op == .construct and !kids.flags.checked and form == .direct) try settleList(p, kids.b) else try settle(p, e);
    }
    const listed = e != none and form == .direct and u.tree(e).op == .construct and !u.tree(e).flags.checked;
    const args: []const u32 = if (listed) u.list(u.tree(e).b) else &.{};
    var ty = u.decl(v).ty;
    var whole: u32 = none;
    if (t.isVariable(ty)) return vla.declare(p, v, e != none, where);
    if (t.classToFind(ty) != null) {
        const in_braces = e != none and !listed and u.tree(e).op == .braced;
        const one: []const u32 = if (e == none) &.{} else &.{e};
        const values = if (listed) args else if (in_braces) u.list(u.tree(e).b) else one;
        ty = try guides.find(p, ty, values, .{ .braces = in_braces, .explicit = form == .direct or e == none }, where);
        u.decl(v).ty = ty;
    } else if (hasAuto(p, ty)) {
        if (e == none) return p.failAt(where, "'auto' needs an initializer", none);
        if (listed and args.len != 1) return p.failAt(where, "'auto' needs one value", none);
        var from = if (listed) args[0] else e;
        if (!listed and form == .direct and u.tree(e).op == .braced and u.list(u.tree(e).b).len == 1) {
            // `auto x{1}`
            from = u.list(u.tree(e).b)[0];
            x = from;
        }
        const o = u.tree(from);
        if (u.decl(v).name == none and t.kind(ty) == .auto and t.kind(o.ty) == .array and o.op != .string and o.category != .prvalue) {
            // `auto [a, b] = array;` keeps a copy of the array.
            whole = from;
            ty = try t.withCv(o.ty, t.cvOf(o.ty).is_const or ty.is_const, t.cvOf(o.ty).is_volatile or ty.is_volatile);
        } else ty = try deduceAuto(p, ty, from, where);
        u.decl(v).ty = ty;
    }
    const constexpr = u.decl(v).flags.constexpr;
    if (try convert_.needClass(p, t.cvOf(ty), where)) |c| {
        try template.complete(p, c, where);
        if (!t.isRef(ty)) try destroyed(p, c, .variable, where);
    }
    if (e == none) {
        if (t.isRef(ty)) return p.failAt(where, "the reference '{s}' needs an initializer", u.decl(v).name);
        if (t.kind(ty) == .array and t.node(ty).flags.unknown) return p.failAt(where, "the length of '{s}' is not known", u.decl(v).name);
        const made = try defaultObject(p, ty, where);
        if (made == none and (constexpr or (t.cvOf(ty).is_const and !u.options.c))) return p.failAt(where, "the constant '{s}' needs a value", u.decl(v).name);
        // Of a variable on the stack nobody has to know it.
        const local = !u.decl(v).flags.static and !u.decl(v).flags.thread_local and switch (u.scope(u.decl(v).scope).kind) {
            .block, .function, .params => true,
            else => false,
        };
        if (made == none and !(local and sve.of(t, ty) != null)) _ = try layout.sizeOf(u, ty, where);
        u.decl(v).init = made;
        if (constexpr and made != none) try keepConstant(p, v);
        return;
    }
    const tail = p.tail;
    defer p.tail = tail;
    p.tail = .{ .wanted = u.decl(v).flags.static or switch (u.scope(u.decl(v).scope).kind) {
        .block, .function, .params => false,
        else => true,
    } };
    var r: u32 = undefined;
    if (whole != none) {
        r = whole;
    } else if (rules.literalValue(p, x, ty)) |inner| {
        r = inner;
    } else if (t.kind(ty) == .record) {
        const from = u.tree(x).*;
        if (listed) {
            r = if (args.len == 1 and u.tree(args[0]).category == .prvalue and u.tree(args[0]).ty.sameBare(ty)) args[0] else try convert_.construct(p, ty, args, .{ .explicit = true, .value = args.len == 0 }, where);
        } else if (from.op == .braced) {
            r = try convert_.construct(p, ty, u.list(from.b), .{ .braces = true, .explicit = form == .direct }, where);
        } else r = try convert(p, x, ty);
    } else if (listed) {
        if (args.len > 1 and u.options.c) {
            u.log.note(.warning, where, "there are more initializers than members: the others are left out", none);
        } else if (args.len != 1) return p.failAt(where, "one value is expected for '{s}'", u.decl(v).name);
        r = try convert_.into(p, args[0], ty, .{ .explicit = true });
    } else r = try fromExpression(p, x, ty, where);
    // `T a[] = {...}` has as many elements as values.
    if (t.kind(ty) == .array) {
        const n = u.tree(r);
        if (n.op == .string) {
            const size = (try layout.sizeOf(u, t.node(ty).a, where)).size;
            const len = n.b / size + 1;
            if (t.node(ty).flags.unknown) u.decl(v).ty = try t.array(t.node(ty).a, len) else if (t.arrayLen(ty) < len - @intFromBool(u.options.c)) return p.failAt(where, "the string does not fit '{s}'", u.decl(v).name);
        } else if (t.node(ty).flags.unknown) u.decl(v).ty = try t.withCv(n.ty, t.cvOf(ty).is_const, t.cvOf(ty).is_volatile);
    }
    u.decl(v).init = r;
    if (p.tail.decl != none) {
        if (p.tail.class != u.classType(ty)) return p.failAt(where, "values for an array member without a length are only for a static variable of this type itself", none);
        if (u.linkageOf(v)) |k| k.tail = p.tail.decl else {
            _ = try u.linkages.add(.{ .decl = v, .tail = p.tail.decl });
            u.decl(v).flags.linkage = true;
        }
    }
    if (constexpr and wide.isObject(t, ty)) return keepConstant(p, v);
    if (constexpr and !t.isRef(ty)) {
        // It must have a value; numbers are kept as such.
        const n = try constant.value(p, r);
        if (n == .int) u.decl(v).init = try exprs.integer(p, where, @as(u128, @bitCast(n.int)) & exprs.maskOf(t.intBits(valueType(p, ty))), ty.bare());
    }
}

/// Computes the object a constexpr variable is. What this compiler cannot compute yet is an error
/// only where the value is needed.
fn keepConstant(p: *Parser, v: u32) Error!void {
    const log = p.u.log;
    const d = p.u.decl(v).*;
    // One of numbers needs no cells.
    if (d.init != none) switch (p.u.types.kind(d.ty)) {
        .array, .record => if (p.u.tree(d.init).op == .bytes or ((try layout.sizeOf(p.u, d.ty, d.loc)).size > number_table.large and try number_table.isData(p, d.init))) return,
        else => {},
    };
    const refused = log.refused;
    log.quiet += 1;
    const r = constant.object(p, v);
    log.quiet -= 1;
    if (r) |_| {
        return;
    } else |e| {
        if (e == error.NoSpace) return e;
    }
    if (log.refused != refused) {
        log.refused = refused;
        return;
    }
    // Again, to say what is wrong.
    _ = try constant.object(p, v);
}

fn fromExpression(p: *Parser, x: u32, ty: Type, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    if (t.kind(ty) == .array) {
        const e = u.tree(x).*;
        if (e.op == .string) return convert_.string(p, x, ty, where);
        if (e.op != .braced) return p.failAt(where, "an array is initialized with a list in braces", none);
    }
    return convert(p, x, ty);
}

// ---- functions ----

/// The result type of the function being read is now known.
pub fn setResult(p: *Parser, f: u32, r: Type) Error!void {
    const u = p.u;
    const x = u.funcOf(f);
    const ty = u.decl(f).ty;
    const now = u.types.node(ty).a;
    if (x.deduce_result) {
        if (u.types.kind(r) == .void and u.types.kind(now) != .auto and u.types.kind(now) != .decltype_auto) return p.failAt(u.decl(f).loc, "'{s}' returns nothing", u.decl(f).name);
        x.deduce_result = false;
        x.auto_result = if (u.types.kind(now) == .decltype_auto) .decltype_auto else .auto;
        // Remembered for the next `return`: it must give the same.
        u.decl(f).ty = try u.types.func(r, u.types.params_of(ty), u.types.funcInfo(ty));
    }
}

/// The operand of `return`, converted. `e` is none, a list or an expression that is not checked yet.
pub fn returned(p: *Parser, e: u32, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const f = p.function;
    const role = u.funcOf(f).role;
    if (u.funcOf(f).co != none) return p.failAt(where, "a coroutine has 'co_return', not 'return'", none);
    if (p.returns == none) p.returns = where;
    if (e != none) try settle(p, e);
    if (role == .constructor or role == .destructor) {
        if (e != none) return p.failAt(where, "a constructor or destructor returns nothing", none);
        return none;
    }
    var r = t.node(u.decl(f).ty).a;
    if (u.funcOf(f).deduce_result or p.deduced == f) {
        const pattern = if (p.deduced == f) p.deduced_pattern else r;
        const found = if (e == none) Type.basic(.void) else if (u.tree(e).op != .braced and t.kind(u.tree(e).ty) == .void) Type.basic(.void) else try deduceAuto(p, pattern, e, where);
        if (p.deduced == f) {
            if (found != r) return p.failAt(where, "this returns another type than before", none);
        } else {
            p.deduced = f;
            p.deduced_pattern = r;
            try setResult(p, f, found);
            r = found;
        }
    }
    if (t.kind(r) == .void) {
        if (e != none and t.kind(u.tree(e).ty) != .void) return p.failAt(where, "a function that returns void has no value", none);
        return e;
    }
    // Before C99 a caller that does not look at the result is served so.
    if (e == none and u.options.old == .c90) return none;
    if (e == none) return p.failAt(where, "a value must be returned here", none);
    // A local variable is moved out, if that works.
    if (t.kind(r) == .record) {
        const around = p.try_scope;
        // Returning ends the variables around a try block too.
        p.try_scope = none;
        defer p.try_scope = around;
        if (try movable(p, e)) |moved| {
            const c = try convert_.sequence(p, moved, r, .{});
            if (c.good()) return convert_.apply(p, moved, &c, r);
        }
    }
    return convert(p, e, r);
}

/// `e` as something to move from when it names an object of a class that ends with the function, or
/// inside the innermost try block; else null.
fn movable(p: *Parser, e: u32) Error!?u32 {
    const u = p.u;
    const x = u.tree(e).*;
    if (x.op != .name) return null;
    const d = u.decl(x.a);
    if ((d.kind != .variable and d.kind != .parameter) or u.types.kind(d.ty) != .record) return null;
    if (d.flags.static or d.flags.thread_local or d.flags.@"extern" or d.ty.is_volatile or u.namespaceAround(d.scope) == d.scope or u.memberOf(x.a) != null) return null;
    var s = p.try_scope;
    while (s != none) : (s = u.scope(s).parent) if (s == d.scope) return null;
    return try p.make(.{ .op = .cast, .sub = @backingInt(unit.CastKind.implicit), .a = e, .ty = x.ty, .category = .xvalue, .loc = x.loc, .flags = .{ .checked = true } });
}

pub const RangeVariables = struct { range: u32, begin: u32, end: u32, condition: u32, step: u32 };

pub fn hiddenVariable(p: *Parser, ty: Type, e: u32, where: u32) Error!u32 {
    const v = try p.u.declareUnnamed(.{ .kind = .variable, .loc = where, .scope = p.scope, .ty = ty });
    // Without a name `initialize` takes it for a structured binding, which keeps a whole array.
    const t = &p.u.types;
    const from = if (t.kind(ty) == .auto and t.kind(p.u.tree(e).ty) == .array and p.u.tree(e).op != .braced) try convert_.rvalue(p, e) else e;
    try initialize(p, v, .copy, from, where);
    p.u.decl(v).flags.defined = true;
    return v;
}

/// The variables of a loop over a range, [stmt.ranged].
pub fn rangeVariables(p: *Parser, range: u32, where: u32) Error!RangeVariables {
    const u = p.u;
    const t = &u.types;
    var r: RangeVariables = undefined;
    // A list lives in the variable itself.
    const pattern: Type = if (u.tree(range).op == .braced) .basic(.auto) else try t.rref(.basic(.auto));
    r.range = try hiddenVariable(p, pattern, range, where);
    const ty = t.deref(u.decl(r.range).ty);
    var first: u32 = undefined;
    var last: u32 = undefined;
    if (t.kind(ty) == .array) {
        if (t.node(ty).flags.unknown) return p.failAt(where, "the length of this array is not known", none);
        first = try nameOf(p, r.range, where);
        last = try p.make(.{ .op = .binary, .sub = @backingInt(Kind.plus), .a = try nameOf(p, r.range, where), .b = try exprs.integer(p, where, t.arrayLen(ty), differenceType(p)), .loc = where });
        try settle(p, last);
    } else {
        const c = u.classType(ty) orelse return p.failAt(where, "a loop cannot go over this", none);
        first = try edge(p, r.range, c, u.known.begin, where);
        last = try edge(p, r.range, c, u.known.end, where);
    }
    r.begin = try hiddenVariable(p, .basic(.auto), first, where);
    r.end = try hiddenVariable(p, .basic(.auto), last, where);
    const differ = try p.make(.{ .op = .binary, .sub = @backingInt(Kind.bang_equal), .a = try nameOf(p, r.begin, where), .b = try nameOf(p, r.end, where), .loc = where });
    try settle(p, differ);
    r.condition = try toBool(p, differ);
    r.step = try p.make(.{ .op = .unary, .sub = @backingInt(Kind.plus_plus), .a = try nameOf(p, r.begin, where), .loc = where });
    try settle(p, r.step);
    return r;
}

/// `r.begin()`, or `begin(r)` found by the argument.
fn edge(p: *Parser, range: u32, class: u32, s: Sym, where: u32) Error!u32 {
    const u = p.u;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    _ = try lookup.inClass(u, class, s, .any);
    const n = try nameOf(p, range, where);
    if (u.stack.len != mark) {
        const f = try convert_.resolve(p, .{ .candidates = u.stack.from(mark), .args = &.{}, .object = n, .where = where }, s);
        return callMember(p, n, false, f, &.{}, where);
    }
    try lookup.byArguments(u, s, &.{u.tree(n).ty}, mark);
    if (u.stack.len == mark) return p.failAt(where, "a loop cannot go over this: it has no '{s}'", s);
    const f = try convert_.resolve(p, .{ .candidates = u.stack.from(mark), .args = &.{n}, .where = where }, s);
    const e = try p.make(try callFunction(p, f, &.{n}, where));
    u.tree(e).flags.checked = true;
    return e;
}

/// `: a(1), b{2}` up to token `end`, completed with what is not written there. A list in `extra`:
/// pairs of a base's class or a field, and its tree (none: nothing is done).
pub fn memberInitializers(p: *Parser, f: u32, end: u32) Error!u32 {
    const u = p.u;
    const class = p.class;
    const where = u.decl(f).loc;
    const mark = u.stack.len;
    var c: Written = .{ .class = class, .mark = mark };
    if (u.funcOf(f).synthesized and u.decl(f).a != none) try pushInit(p, u.memberOf(u.decl(f).a).?, try inheritedCall(p, f, where));
    if (p.pos < end) while (true) {
        try p.element(&c, memberInit, memberInitOpen);
        if (!p.eat(.comma)) break;
    };
    // Members of the same unnamed union or class become one. Only now: an element may be read more than once.
    var written = mark;
    var at = mark;
    while (at < u.stack.len) : (at += 2) {
        const d = u.stack.items[at];
        const e = u.stack.items[at + 1];
        const before: ?u32 = if (u.decl(d).kind == .field and u.decl(d).flags.anonymous) blk: {
            var i = mark;
            while (i < written) : (i += 2) if (u.stack.items[i] == d) break :blk u.stack.items[i + 1];
            break :blk null;
        } else null;
        if (before) |all| {
            try join(p, all, e, d, u.tree(e).loc);
            continue;
        }
        u.stack.items[written] = d;
        u.stack.items[written + 1] = e;
        written += 2;
    }
    u.stack.len = written;
    if (c.delegates) {
        if (written - mark != 2) return p.failAt(where, "a constructor that calls another initializes nothing itself", none);
        return u.popList(mark);
    }
    // In the order of the class: virtual bases, bases, members.
    const k = u.classOf(class).*;
    try layout.makeOrder(u, class, written);
    const virtuals = u.stack.len;
    for (written..virtuals) |i| {
        const b = u.stack.items[i];
        try pushInit(p, b, try writtenFor(p, mark, written, b) orelse try defaultPart(p, u.decl(b).ty, true, where));
    }
    for (0..k.nbases) |i| {
        const b = u.bases.items[k.bases + i];
        if (b.virtual) continue;
        try pushInit(p, b.class, try writtenFor(p, mark, written, b.class) orelse try defaultPart(p, b.ty, true, where));
    }
    var given = false;
    for (0..k.nfields) |i| {
        const d = u.fieldsOf(class)[i];
        const e = try writtenFor(p, mark, written, d) orelse blk: {
            // One member of a union at most.
            if (k.key == .@"union" and (given or u.decl(d).init_tokens.empty())) break :blk none;
            break :blk try fieldDefault(p, d, .{ .loc = where, .function = p.function });
        };
        if (e != none) given = true;
        try pushInit(p, d, e);
    }
    warnings.order(p, u.stack.items[mark..written], u.stack.items[virtuals..u.stack.len]);
    const l = try u.makeList(u.stack.items[virtuals..u.stack.len]);
    u.stack.len = mark;
    return l;
}

/// Of an inherited constructor `f`: that of the base, called with the parameters.
fn inheritedCall(p: *Parser, f: u32, where: u32) Error!u32 {
    const u = p.u;
    const to = u.decl(f).a;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    for (0..u.paramsOf(f).len) |i| {
        const d = u.paramsOf(f)[i];
        var e = try nameOf(p, d, where);
        // By value or by rvalue reference: it is moved on.
        if (u.types.kind(u.decl(d).ty) != .lref) e = try p.make(.{ .op = .cast, .sub = @backingInt(unit.CastKind.implicit), .a = e, .ty = u.tree(e).ty, .category = .xvalue, .loc = where, .flags = .{ .checked = true } });
        _ = try u.stack.add(e);
    }
    const l = try convert_.arguments(p, to, u.decl(to).ty, u.stack.from(mark), where);
    want(p, to);
    return p.make(.{ .op = .construct, .a = to, .b = l, .ty = u.decl(u.memberOf(to).?).ty, .loc = where, .flags = .{ .checked = true } });
}

const Written = struct { class: u32, mark: u32, delegates: bool = false };

fn pushInit(p: *Parser, d: u32, e: u32) Error!void {
    _ = try p.u.stack.addAll(&.{ d, e });
}
fn writtenFor(p: *Parser, from: u32, to: u32, d: u32) Error!?u32 {
    var i = from;
    var found: ?u32 = null;
    while (i < to) : (i += 2) if (p.u.stack.items[i] == d) {
        if (found != null) return p.failAt(p.u.tree(p.u.stack.items[i + 1]).loc, "this is initialized twice", none);
        found = p.u.stack.items[i + 1];
    };
    return found;
}

/// Puts the values of `more` into the list `all`, both for the unnamed field `d`.
fn join(p: *Parser, all: u32, more: u32, d: u32, where: u32) Error!void {
    const u = p.u;
    const class = u.classType(u.decl(d).ty).?;
    const l = u.tree(all).b;
    const from = u.tree(more).b;
    const one = u.classOf(class).key == .@"union";
    for (0..u.classOf(class).nfields) |k| {
        const e = u.list(from)[k];
        const old = u.list(l)[k];
        if (e == none) {
            if (one and old != none) return p.failAt(where, "another member of the union is initialized already", none);
        } else if (old == none) {
            u.list(l)[k] = e;
        } else {
            const f = u.fieldsOf(class)[k];
            if (!u.decl(f).flags.anonymous) return p.failAt(where, "this is initialized twice", none);
            try join(p, old, e, f, where);
        }
    }
}

fn memberInitOpen(_: *Written, p: *Parser, _: u32) Error!void {
    return p.fail("'...' has no parameter pack before it");
}

fn memberInit(c: *Written, p: *Parser) Error!void {
    const u = p.u;
    const where = p.loc();
    // A member's name is looked up in the class, not among the parameters.
    var target: u32 = none;
    if (p.at(.ident) and (p.peek(1) == .l_paren or p.peek(1) == .l_brace)) {
        const r = try lookup.direct(u, u.decl(c.class).inner, p.token().sym, lookup.no_limit, .any, u.stack.len);
        if (r) {
            const d = u.stack.items[u.stack.len - 1];
            u.stack.len -= 1;
            if (u.decl(d).kind == .field) target = d;
        }
    }
    var ty: Type = undefined;
    if (target != none) {
        ty = u.decl(target).ty;
        p.next();
    } else {
        const n = try p.name(.{ .want_type = true, .filter = .types });
        ty = try decls.typeOfName(p, &n) orelse return p.failAt(where, "'{s}' is no member and no base", n.sym);
        if (p.pack.counting and u.types.isDependent(ty)) {
            // `: Base<Ts>(args)...`: which base it is shows when the elements are read one by one.
            const mark = u.stack.len;
            defer u.stack.len = mark;
            if (p.at(.l_brace)) {
                _ = try exprs.bracedList(p);
                return;
            }
            try p.expect(.l_paren);
            try exprs.expressionList(p, .r_paren);
            return p.expect(.r_paren);
        }
        target = u.classType(ty) orelse return p.failAt(where, "'{s}' is no member and no base", n.sym);
        if (target == c.class) {
            c.delegates = true;
        } else {
            var direct = false;
            for (u.basesOf(c.class)) |b| direct = direct or b.class == target;
            if (!direct) {
                const mark = u.stack.len;
                try layout.collectVirtual(u, c.class, mark);
                direct = std.mem.indexOfScalar(u32, u.stack.from(mark), target) != null;
                u.stack.len = mark;
            }
            if (!direct) return p.failAt(where, "'{s}' is no direct base", n.sym);
        }
    }
    var e: u32 = undefined;
    if (p.at(.l_brace)) {
        const l = try exprs.bracedList(p);
        e = try p.make(.{ .op = .construct, .b = u.tree(l).b, .ty = ty, .loc = where, .flags = .{ .braces = true } });
    } else {
        try p.expect(.l_paren);
        const mark = u.stack.len;
        try exprs.expressionList(p, .r_paren);
        try p.expect(.r_paren);
        e = try p.make(.{ .op = .construct, .b = try u.popList(mark), .ty = ty, .loc = where });
    }
    if (u.types.kind(ty) == .array) {
        if (u.list(u.tree(e).b).len != 0 and !u.tree(e).flags.braces) return p.failAt(where, "an array is initialized with a list in braces", none);
        u.tree(e).op = .braced;
        try settle(p, e);
        e = try convert(p, e, ty);
    } else if (u.decl(target).kind == .class) {
        const x = u.tree(e).*;
        try settleList(p, x.b);
        const args = u.list(x.b);
        e = try convert_.construct(p, ty.bare(), args, .{ .braces = x.flags.braces, .explicit = true, .value = args.len == 0, .base = true }, where);
    } else try settle(p, e);
    if (u.decl(target).kind == .field) while (u.memberOf(target).? != c.class) {
        // A member of an unnamed union or class: a list for that with only this value.
        const own = u.memberOf(target).?;
        const outer = unnamedField(u, own) orelse return p.failAt(where, "this member has no place in the class", none);
        const mark = u.stack.len;
        for (0..u.classOf(own).nfields) |i| _ = try u.stack.add(if (u.fieldsOf(own)[i] == target) e else none);
        e = try p.make(.{ .op = .construct, .b = try u.popList(mark), .ty = u.decl(outer).ty.bare(), .loc = where, .value = site_.written(p, where), .flags = .{ .braces = true, .checked = true } });
        target = outer;
    };
    // Pairs, also when an element is read once for every base of a pack.
    try pushInit(p, target, e);
}

/// What a member is without a word in the constructor: its own initializer, or the default of its class.
/// `site`: where the constructor or the list is that says nothing. An initializer that asks for that
/// is read every time.
pub fn fieldDefault(p: *Parser, d: u32, site: site_.Site) Error!u32 {
    const u = p.u;
    const where = site.loc;
    const x = u.decl(d).*;
    if (x.init_tokens.empty()) {
        if (u.types.isRef(x.ty)) return p.failAt(where, "the reference '{s}' is not initialized", x.name);
        if (x.flags.anonymous and u.classOf(u.classType(x.ty).?).key == .@"union" and !u.classOf(u.classType(x.ty).?).has_default_init) return none;
        return defaultObject(p, x.ty, where);
    }
    if (x.init != none) return x.init;
    const saved = .{ p.this_type, p.class, p.site };
    defer {
        p.this_type = saved[0];
        p.class = saved[1];
        p.site = saved[2];
    }
    p.site = site;
    const uses = u.site_uses;
    p.class = u.memberOf(d).?;
    p.this_type = try u.types.pointer(u.decl(p.class).ty);
    const e = try decls.elsewhere(p, x.init_tokens, x.scope, u32, readFieldDefault);
    const r = if (u.types.kind(x.ty) == .array) try fromExpression(p, e, x.ty, x.loc) else try convert(p, e, x.ty);
    if (u.site_uses == uses) u.decl(d).init = r;
    return r;
}
fn readFieldDefault(p: *Parser) Error!u32 {
    _ = p.eat(.equal);
    if (!p.at(.l_brace)) return exprs.assignment(p);
    const l = try exprs.bracedList(p);
    try settle(p, l);
    return l;
}
