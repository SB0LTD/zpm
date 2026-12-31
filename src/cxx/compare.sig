//! @zpm/cxx: `a <=> b` of numbers and pointers, the comparisons a class gets with `= default`, and
//! `a ?: b`.
//!
//! What needs a value twice becomes a `statement_expr`: hidden variables for the operands, and an
//! expression of ordinary operators over them. The body of a defaulted comparison is made from the
//! same trees a program would give: `return a.x == b.x && a.y == b.y;`, or for `<=>`
//!
//!   auto v = a.x <=> b.x; if (v != 0) return v; ... return strong_ordering::equal;
//!
//! It is made when overload resolution takes the function (`ready`): when a part cannot be compared
//! the function is deleted, as [class.compare.default] has it.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lookup = @import("lookup.sig");
const parser = @import("parser.sig");
const exprs = @import("expr.sig");
const stmts = @import("stmt.sig");
const check = @import("check.sig");

const none = base.none;
const Error = base.Error;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Type = types.Type;
const Tree = unit.Tree;

// ---- small trees ----

/// A variable nobody can name, with the settled value `e`.
pub fn hidden(p: *Parser, ty: Type, e: u32, where: u32) Error!u32 {
    return p.u.declare(.{ .kind = .variable, .loc = where, .scope = p.scope, .ty = ty, .init = e, .flags = .{ .defined = true } });
}

pub fn infix(p: *Parser, k: Kind, a: u32, b: u32, where: u32) Error!u32 {
    const e = try p.make(.{ .op = .binary, .sub = @backingInt(k), .a = a, .b = b, .loc = where });
    try check.settle(p, e);
    return e;
}

pub fn either(p: *Parser, c: u32, yes: u32, no: u32, where: u32) Error!u32 {
    const e = try p.make(.{ .op = .conditional, .a = c, .b = yes, .c = no, .loc = where });
    try check.settle(p, e);
    return e;
}

/// The variables `ds`, then the value of `e`. `alt`: only these variables and `e` can throw.
pub fn withVariables(p: *Parser, ds: []const u32, e: u32, where: u32) Error!Tree {
    const s = try p.make(.{ .op = .decl_stmt, .b = try p.u.makeList(ds), .loc = where, .flags = .{ .checked = true } });
    return .{ .op = .statement_expr, .a = e, .b = try p.u.makeList(&.{s}), .ty = p.u.tree(e).ty.bare(), .loc = where, .flags = .{ .checked = true, .alt = true } };
}

// ---- std::strong_ordering and the others ----

/// From the weakest.
const Order = enum {
    partial_ordering,
    weak_ordering,
    strong_ordering,

    fn equal(o: Order) []const u8 {
        return if (o == .strong_ordering) "equal" else "equivalent";
    }
};

fn classOf(p: *Parser, o: Order, where: u32) Error!u32 {
    const u = p.u;
    const missing = "'<=>' needs <compare>";
    if (u.std_scope == none) return p.failAt(where, missing, none);
    const f = try lookup.inNamespace(u, u.std_scope, try u.symbols.intern(@tagName(o)), lookup.no_limit, .any);
    const d = f.one(u);
    u.stack.len = f.mark;
    if (d == none or u.decl(d).kind != .class or !u.classOf(d).complete) return p.failAt(where, missing, none);
    return d;
}

/// Which of the three `ty` is.
fn orderOf(p: *Parser, ty: Type) Error!?Order {
    const u = p.u;
    const c = u.classType(ty) orelse return null;
    const o = std.meta.stringToEnum(Order, u.text(u.decl(c).name)) orelse return null;
    return if (try classOf(p, o, u.decl(c).loc) == c) o else null;
}

/// `strong_ordering::less`
fn constantOf(p: *Parser, class: u32, name: []const u8, where: u32) Error!u32 {
    const u = p.u;
    const d = u.named(u.decl(class).inner, try u.symbols.intern(name));
    if (d == none or u.decl(d).kind != .variable) return p.failAt(where, "the class '{s}' of <compare> has other members than known here", u.decl(class).name);
    return check.nameOf(p, d, where);
}

/// The built-in `a <=> b`, [expr.spaceship]. Both are values.
pub fn values(p: *Parser, a: u32, b: u32, where: u32) Error!Tree {
    const u = p.u;
    const t = &u.types;
    const ta = u.tree(a).ty.bare();
    const tb = u.tree(b).ty.bare();
    const of_enum = t.kind(ta) == .enum_ and ta.sameBare(tb);
    const numbers = t.isArithmetic(ta) and t.isArithmetic(tb) and (t.kind(ta) == .bool) == (t.kind(tb) == .bool);
    const pointers = t.kind(ta) == .pointer and t.kind(tb) == .pointer;
    if (!of_enum and !numbers and !pointers) return p.failAt(where, "'<=>' cannot compare these", none);
    const floats = numbers and (t.isFloat(ta) or t.isFloat(tb));
    const order: Order = if (floats) .partial_ordering else .strong_ordering;
    const class = try classOf(p, order, where);
    const saved = p.scope;
    defer p.scope = saved;
    p.scope = try u.newScope(.block, saved, none);
    var ds: [2]u32 = undefined;
    for ([_]u32{ a, b }, &ds) |e, *d| {
        var v = e;
        var ty = u.tree(e).ty.bare();
        // As a number, so that no operator of the program is taken.
        if (of_enum) {
            ty = check.valueType(p, ty);
            v = try p.make(.{ .op = .cast, .sub = @backingInt(unit.CastKind.static), .a = e, .ty = ty, .loc = where, .flags = .{ .checked = true } });
        }
        d.* = try hidden(p, ty, v, where);
    }
    var last = try constantOf(p, class, "greater", where);
    if (floats) last = try either(p, try both(p, .greater, &ds, where), last, try constantOf(p, class, "unordered", where), where);
    last = try either(p, try both(p, .less, &ds, where), try constantOf(p, class, "less", where), last, where);
    last = try either(p, try both(p, .equal_equal, &ds, where), try constantOf(p, class, order.equal(), where), last, where);
    return withVariables(p, &ds, try check.convert(p, last, u.decl(class).ty), where);
}

fn both(p: *Parser, k: Kind, ds: *const [2]u32, where: u32) Error!u32 {
    return infix(p, k, try check.nameOf(p, ds[0], where), try check.nameOf(p, ds[1], where), where);
}

/// `a ?: b`: a, evaluated once, if it is not zero.
pub fn orElse(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const a = try check.single(p, x.a);
    const ty = (try u.types.decay(u.tree(a).ty)).bare();
    if (u.types.kind(ty) == .void or u.types.kind(ty) == .overloaded) return p.failAt(x.loc, "this has no value", none);
    const saved = p.scope;
    defer p.scope = saved;
    p.scope = try u.newScope(.block, saved, none);
    const v = try hidden(p, ty, try check.convert(p, a, ty), x.loc);
    const e = try either(p, try check.nameOf(p, v, x.loc), try check.nameOf(p, v, x.loc), x.c, x.loc);
    var y = try withVariables(p, &.{v}, try value(p, e), x.loc);
    y.flags.alt = false;
    return y;
}

/// `e` as a value, never a place.
pub fn value(p: *Parser, i: u32) Error!u32 {
    const u = p.u;
    const e = try check.single(p, i);
    const x = u.tree(e).*;
    if (x.category == .prvalue) return e;
    return check.convert(p, e, (try u.types.decay(x.ty)).bare());
}

// ---- = default ----

/// Whether `f` is a comparison whose body the compiler makes.
pub fn isDefaulted(u: *const unit.Unit, f: u32) bool {
    const x = u.funcOf(f);
    if (!x.defaulted or x.role != .operator or x.deleted or x.reading) return false;
    return switch (x.op) {
        .equal_equal, .bang_equal, .less, .greater, .less_equal, .greater_equal, .spaceship => true,
        else => false,
    };
}

/// Makes the body of such a function; one that cannot be made is deleted.
pub fn ready(p: *Parser, f: u32) Error!void {
    const u = p.u;
    if (u.funcOf(f).body != none or !isDefaulted(u, f)) return;
    const refused = u.log.refused;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    stmts.functionBody(p, f) catch |e| {
        if (e == error.NoSpace) return e;
        u.log.blame(refused);
        u.funcOf(f).deleted = true;
    };
}

/// A class with a defaulted `<=>` and no `==` gets that too, with the same parameters.
pub fn implicitEquality(p: *Parser, class: u32) Error!void {
    const u = p.u;
    const name = try u.symbols.intern("operator==");
    const end = u.decls.len;
    var i = class + 1;
    while (i < end) : (i += 1) {
        if (u.decl(i).kind == .function and u.decl(i).name == name and belongs(u, i, class)) return;
        if (u.decl(i).kind == .template and u.decl(i).name == name and u.decl(i).b == class) return;
    }
    if (u.named(u.decl(class).inner, name) != none) return;
    i = class + 1;
    while (i < end) : (i += 1) {
        if (u.decl(i).kind != .function) continue;
        const x = u.funcOf(i).*;
        if (!x.defaulted or x.role != .operator or x.op != .spaceship or !belongs(u, i, class)) continue;
        var d = u.decl(i).*;
        const scope = try u.newScope(.function, u.scope(d.inner).parent, none);
        var ps: [2]u32 = undefined;
        if (x.nparams > ps.len) return p.failAt(d.loc, "a comparison has two operands", none);
        for (0..x.nparams) |k| ps[k] = try u.declare(.{ .kind = .parameter, .loc = d.loc, .scope = scope, .ty = u.decl(u.paramsOf(i)[k]).ty, .a = @intCast(k) });
        var info = u.types.funcInfo(d.ty);
        info.noexcept = false;
        d.ty = try u.types.func(.basic(.bool), u.types.params_of(d.ty), info);
        d.name = name;
        d.inner = scope;
        d.next = none;
        d.sibling = none;
        d.flags.wanted = false;
        d.flags.linkage = false;
        const first = u.extra.len;
        _ = try u.extra.addAll(ps[0..x.nparams]);
        const f = try u.newFunction(d, .{ .role = .operator, .op = .equal_equal, .defaulted = true, .explicit_this = x.explicit_this, .params = first, .nparams = x.nparams, .requires_tokens = x.requires_tokens });
        u.scope(scope).decl = f;
    }
}

/// Whether function `f` is a member of the class or its friend.
fn belongs(u: *const unit.Unit, f: u32, class: u32) bool {
    return (u.memberOf(f) orelse none) == class or (u.memberOf(f) == null and u.decl(f).b == class);
}

const Part = struct { a: u32, b: u32 };
const Parts = struct { items: [512]Part = undefined, len: usize = 0 };

/// The body of the defaulted comparison `f`, whose scope is the parser's.
pub fn body(p: *Parser, f: u32) Error!u32 {
    const u = p.u;
    const x = u.funcOf(f).*;
    const where = u.decl(f).loc;
    const ps = u.paramsOf(f);
    var a: u32 = undefined;
    var b: u32 = undefined;
    if (hasObject(u, f)) {
        if (ps.len != 1) return p.failAt(where, "a comparison has two operands", none);
        a = try p.make(.{ .op = .unary, .sub = @backingInt(Kind.star), .a = try exprs.thisTree(p, where), .loc = where });
        try check.settle(p, a);
        b = try check.nameOf(p, ps[0], where);
    } else {
        if (ps.len != 2) return p.failAt(where, "a comparison has two operands", none);
        a = try check.nameOf(p, ps[0], where);
        b = try check.nameOf(p, ps[1], where);
    }
    const class = u.classType(u.tree(b).ty) orelse return p.failAt(where, "only comparisons of classes can be defaulted", none);
    if (!u.tree(a).ty.sameBare(u.tree(b).ty)) return p.failAt(where, "a defaulted comparison has operands of one class", none);
    const statements = u.stack.len;
    defer u.stack.len = statements;
    switch (x.op) {
        .equal_equal => {
            var parts: Parts = .{};
            try collect(p, &parts, class, a, b, where);
            var all: u32 = none;
            for (parts.items[0..parts.len]) |k| {
                const e = try check.toBool(p, try infix(p, .equal_equal, k.a, k.b, where));
                all = if (all == none) e else try infix(p, .amp_amp, all, e, where);
            }
            if (all == none) all = try exprs.integer(p, where, 1, .basic(.bool));
            try giveBack(p, f, all, .basic(.bool), where);
        },
        .spaceship => try threeWay(p, f, class, a, b, where),
        else => {
            // From `==` or `<=>`, not from itself.
            const r = try check.rewritten(p, &.{ .op = .binary, .sub = @backingInt(x.op), .a = a, .b = b, .loc = where }, x.op, &.{ a, b }) orelse return p.failAt(where, "this comparison needs '==' or '<=>'", none);
            const e = try p.make(r);
            u.tree(e).flags.checked = true;
            try giveBack(p, f, try check.toBool(p, e), .basic(.bool), where);
        },
    }
    const made = try p.make(.{ .op = .compound, .b = try u.makeList(u.stack.from(statements)), .loc = where });
    // It throws when a part of it does.
    if (x.noexcept_tokens.empty() and !try throws(p, u.stack.from(statements))) {
        var info = u.types.funcInfo(u.decl(f).ty);
        info.noexcept = true;
        const ty = u.decl(f).ty;
        u.decl(f).ty = try u.types.func(u.types.node(ty).a, u.types.params_of(ty), info);
    }
    return made;
}

fn hasObject(u: *const unit.Unit, f: u32) bool {
    return u.memberOf(f) != null and !u.decl(f).flags.static;
}

fn throws(p: *Parser, xs: []const u32) Error!bool {
    for (0..xs.len) |i| if (try statementThrows(p, xs[i])) return true;
    return false;
}
fn statementThrows(p: *Parser, s: u32) Error!bool {
    const u = p.u;
    const x = u.tree(s).*;
    switch (x.op) {
        .@"return" => return check.mayThrow(p, x.a),
        .@"if" => return try check.mayThrow(p, x.a) or try statementThrows(p, x.b),
        .decl_stmt => {
            for (0..u.list(x.b).len) |i| if (try check.mayThrow(p, u.decl(u.list(x.b)[i]).init)) return true;
            return false;
        },
        else => return true,
    }
}

/// `return e;`, pushed; the function's result is known now if it was `auto`.
fn giveBack(p: *Parser, f: u32, e: u32, ty: Type, where: u32) Error!void {
    const u = p.u;
    const own = u.types.node(u.decl(f).ty).a;
    if (u.funcOf(f).deduce_result) try check.setResult(p, f, ty) else if (own != ty) return p.failAt(where, "this comparison cannot be defaulted with this result", none);
    _ = try u.stack.add(try p.make(.{ .op = .@"return", .a = e, .loc = where }));
}

/// Pairs of the bases and members of the objects `a` and `b`, elements of arrays each.
fn collect(p: *Parser, parts: *Parts, class: u32, a: u32, b: u32, where: u32) Error!void {
    const u = p.u;
    const c = u.classOf(class).*;
    if (c.key == .@"union" and c.nfields != 0) return p.failAt(where, "a union has no comparison by itself", none);
    for (0..c.nbases) |i| {
        const ty = u.basesOf(class)[i].ty;
        try one(p, parts, try asBase(p, a, ty, where), try asBase(p, b, ty, where), where);
    }
    for (0..c.nfields) |i| {
        const d = u.fieldsOf(class)[i];
        if (u.decl(d).name == none) {
            if (u.fieldOf(d).is_bits) continue;
            return p.failAt(where, "a class with an unnamed union has no comparison by itself", none);
        }
        if (u.types.isRef(u.decl(d).ty)) return p.failAt(where, "a class with a reference has no comparison by itself", none);
        try one(p, parts, try memberOf(p, a, d, where), try memberOf(p, b, d, where), where);
    }
}

fn asBase(p: *Parser, e: u32, ty: Type, where: u32) Error!u32 {
    const from = p.u.tree(e).ty;
    return p.make(.{ .op = .cast, .sub = @backingInt(unit.CastKind.implicit), .a = e, .ty = try p.u.types.withCv(ty.bare(), from.is_const, from.is_volatile), .category = .lvalue, .loc = where, .flags = .{ .checked = true } });
}
fn memberOf(p: *Parser, e: u32, d: u32, where: u32) Error!u32 {
    const m = try p.make(.{ .op = .member, .a = e, .b = d, .loc = where });
    try check.settle(p, m);
    return m;
}

fn one(p: *Parser, parts: *Parts, a: u32, b: u32, where: u32) Error!void {
    const u = p.u;
    const ty = u.tree(a).ty;
    if (u.types.kind(ty) == .array) {
        const n = u.types.arrayLen(ty);
        if (n > parts.items.len) return p.failAt(where, "a defaulted comparison of so long an array is not supported yet", none);
        for (0..@intCast(n)) |k| {
            const i = try exprs.integer(p, where, k, try check.sizeType(p));
            const x = try p.make(.{ .op = .index, .a = a, .b = i, .loc = where });
            const y = try p.make(.{ .op = .index, .a = b, .b = i, .loc = where });
            try check.settle(p, x);
            try check.settle(p, y);
            try one(p, parts, x, y, where);
        }
        return;
    }
    if (parts.len == parts.items.len) return p.failAt(where, "a defaulted comparison of so many members is not supported yet", none);
    parts.items[parts.len] = .{ .a = a, .b = b };
    parts.len += 1;
}

fn threeWay(p: *Parser, f: u32, class: u32, a: u32, b: u32, where: u32) Error!void {
    const u = p.u;
    var parts: Parts = .{};
    try collect(p, &parts, class, a, b, where);
    const given = !u.funcOf(f).deduce_result;
    var order: Order = .strong_ordering;
    if (given) order = try orderOf(p, u.types.node(u.decl(f).ty).a) orelse return p.failAt(where, "a defaulted '<=>' gives one of the classes of <compare>", none);
    var list: [512]u32 = undefined;
    for (parts.items[0..parts.len], 0..) |k, i| {
        list[i] = try compared(p, k, given, where);
        if (given or list[i] == none) continue;
        const o = try orderOf(p, u.tree(list[i]).ty) orelse return p.failAt(where, "the '<=>' of a member gives no class of <compare>", none);
        if (@backingInt(o) < @backingInt(order)) order = o;
    }
    const result = try classOf(p, order, where);
    const ty = u.decl(result).ty;
    if (!given) try check.setResult(p, f, ty);
    for (parts.items[0..parts.len], 0..) |k, i| {
        const e = if (list[i] != none) list[i] else try fromLess(p, k, result, order, where);
        const v = try hidden(p, ty, try check.convert(p, e, ty), where);
        _ = try u.stack.add(try p.make(.{ .op = .decl_stmt, .b = try u.makeList(&.{v}), .loc = where }));
        const differs = try check.toBool(p, try infix(p, .bang_equal, try check.nameOf(p, v, where), try exprs.integer(p, where, 0, .basic(.int)), where));
        const back = try p.make(.{ .op = .@"return", .a = try check.convert(p, try check.nameOf(p, v, where), ty), .loc = where });
        _ = try u.stack.add(try p.make(.{ .op = .@"if", .a = differs, .b = back, .loc = where }));
    }
    try giveBack(p, f, try check.convert(p, try constantOf(p, result, order.equal(), where), ty), ty, where);
}

/// `a <=> b`; none if there is no such operator and `less` allows to do without.
fn compared(p: *Parser, k: Part, less: bool, where: u32) Error!u32 {
    const u = p.u;
    if (!less) return infix(p, .spaceship, k.a, k.b, where);
    const refused = u.log.refused;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    return infix(p, .spaceship, k.a, k.b, where) catch |e| {
        if (e == error.NoSpace) return e;
        u.log.refused = refused;
        return none;
    };
}

/// [class.spaceship]: from `==` and `<` when the result is given.
fn fromLess(p: *Parser, k: Part, class: u32, order: Order, where: u32) Error!u32 {
    var last = try constantOf(p, class, "greater", where);
    if (order == .partial_ordering) last = try either(p, try infix(p, .less, k.b, k.a, where), last, try constantOf(p, class, "unordered", where), where);
    last = try either(p, try infix(p, .less, k.a, k.b, where), try constantOf(p, class, "less", where), last, where);
    return either(p, try infix(p, .equal_equal, k.a, k.b, where), try constantOf(p, class, order.equal(), where), last, where);
}
