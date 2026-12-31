//! @zpm/cxx: what C had before C23 and some of it before C99: functions whose parameters nobody
//! said (`int f();`), definitions with the types of the parameters behind the parentheses, functions
//! that are called without a declaration, and which function types fit together all the same.
//!
//! `types.Types.Func.unsaid` marks such a function type. A call of one makes a type from the
//! arguments and calls the function as that: everything behind sees an ordinary call.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const check = @import("check.sig");
const convert = @import("convert.sig");
const layout = @import("layout.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Parser = parser.Parser;
const Type = types.Type;

/// Whether `()` says nothing about the parameters.
pub fn isVague(o: *const @import("features.sig").Options) bool {
    return o.c and o.standard < 23;
}

pub fn isUnsaid(u: *const unit.Unit, ty: Type) bool {
    return u.types.kind(ty) == .func and u.types.node(ty).flags.unknown;
}

/// The function type `ty` with `()` as `(void)`: what a block takes is always known.
pub fn said(u: *unit.Unit, ty: Type) Error!Type {
    if (!isUnsaid(u, ty)) return ty;
    var f = u.types.funcInfo(ty);
    f.unsaid = false;
    return u.types.func(u.types.node(ty).a, u.types.params_of(ty), f);
}

// ---- which types fit ----

/// Whether C takes the types for the same: one says more than the other, or an enumeration stands for
/// its integer.
pub fn compatible(p: *const Parser, a: Type, b: Type) bool {
    const t = &p.u.types;
    if (a.is_const != b.is_const or a.is_volatile != b.is_volatile) return false;
    return fit(p, a, b) or (t.kind(a) == .enum_ and check.valueType(p, a).sameBare(b)) or (t.kind(b) == .enum_ and check.valueType(p, b).sameBare(a));
}
fn fit(p: *const Parser, a: Type, b: Type) bool {
    const t = &p.u.types;
    if (a.sameBare(b)) return true;
    if (t.kind(a) != t.kind(b)) return false;
    const x = t.node(a);
    const y = t.node(b);
    switch (t.kind(a)) {
        .pointer => return compatible(p, t.pointee(a), t.pointee(b)),
        .array => return (x.flags.unknown or y.flags.unknown or (x.b == y.b and x.hi == y.hi)) and compatible(p, x.a, y.a),
        .func => {
            if (!compatible(p, x.a.bare(), y.a.bare()) or x.convention != y.convention) return false;
            if (x.flags.unknown and y.flags.unknown) return true;
            if (x.flags.unknown) return passesPlainly(p, b);
            if (y.flags.unknown) return passesPlainly(p, a);
            const xs = t.params_of(a);
            const ys = t.params_of(b);
            if (xs.len != ys.len or x.flags.variadic != y.flags.variadic) return false;
            for (xs, ys) |c, d| if (!compatible(p, c.bare(), d.bare())) return false;
            return true;
        },
        else => return false,
    }
}
/// Whether a call that knows no parameters passes what `ty` takes.
fn passesPlainly(p: *const Parser, ty: Type) bool {
    const t = &p.u.types;
    if (t.node(ty).flags.variadic) return false;
    for (t.params_of(ty)) |x| switch (t.kind(x)) {
        .float, .fp16, .float16 => return false,
        else => {},
    };
    return true;
}

/// Whether two classes of C have the same members at the same places.
pub fn sameMembers(p: *Parser, a: u32, b: u32, depth: u32) Error!bool {
    const u = p.u;
    const x = u.classOf(a);
    const y = u.classOf(b);
    if (x.key != y.key or x.nfields != y.nfields or depth > 32) return false;
    const where = u.decl(b).loc;
    const one = try layout.sizeOf(u, u.decl(a).ty, where);
    const two = try layout.sizeOf(u, u.decl(b).ty, where);
    if (one.size != two.size or one.alignment != two.alignment) return false;
    for (u.fieldsOf(a), u.fieldsOf(b)) |f, g| {
        const v = u.fieldOf(f).*;
        const w = u.fieldOf(g).*;
        if (u.decl(f).name != u.decl(g).name or v.offset != w.offset or v.is_bits != w.is_bits or v.bits != w.bits or v.bit != w.bit) return false;
        const s = u.decl(f).ty;
        const t = u.decl(g).ty;
        if (compatible(p, s, t)) continue;
        // `struct { int x; } in;`
        const c = u.classType(s) orelse return false;
        const d = u.classType(t) orelse return false;
        if (u.decl(c).name != none or u.decl(d).name != none or !try sameMembers(p, c, d, depth + 1)) return false;
    }
    return true;
}

/// Of two types that fit, the one that says more.
pub fn fuller(p: *const Parser, old: Type, new: Type) Type {
    const t = &p.u.types;
    var a = old;
    while (true) {
        const x = t.node(a);
        switch (t.kind(a)) {
            .pointer => a = t.pointee(a),
            .array => {
                if (x.flags.unknown) return new;
                a = x.a;
            },
            .func => {
                if (x.flags.unknown) return new;
                a = x.a;
            },
            else => return old,
        }
    }
}

// ---- calls ----

/// The settled call of `callee`, a function or a pointer to one, whose type `ty` says nothing about
/// the parameters.
pub fn call(p: *Parser, callee: u32, ty: Type, args: []const u32, where: u32) Error!unit.Tree {
    const u = p.u;
    const t = &u.types;
    const mark = u.stack.len;
    var kinds: [128]Type = undefined;
    if (args.len > kinds.len) return error.NoSpace;
    for (args, kinds[0..args.len]) |a, *k| {
        const e = try convert.promotedArgument(p, a);
        k.* = u.tree(e).ty.bare();
        _ = try u.stack.add(e);
    }
    const l = try u.popList(mark);
    // The function may be one with `...`: printf, in a program without its header. On x86-64 it is told
    // how many vector registers are used, and Windows wants numbers in both kinds of registers; the
    // others pass such arguments in another way, and C says that this does not work.
    const x64 = u.target.arch == .x86_64;
    const many = x64 and args.len != 0;
    var f = t.funcInfo(ty);
    f.unsaid = false;
    f.variadic = many;
    const made = try t.func(t.node(ty).a, kinds[0..if (many and u.target.os == .windows) 0 else args.len], f);
    var c = u.tree(callee).*;
    while (c.op == .paren) c = u.tree(c.a).*;
    if (c.op == .name and u.decl(c.a).kind == .function) {
        c.ty = made;
        // It is called as this type says, not as its declaration.
        c.flags.alt = true;
    } else c = .{ .op = .cast, .sub = @backingInt(unit.CastKind.reinterpret), .a = callee, .ty = try t.pointer(made), .loc = where };
    c.flags.checked = true;
    var y: unit.Tree = .{ .op = .call, .a = try p.make(c), .b = l, .loc = where };
    check.asResult(p, &y, t.node(ty).a);
    return y;
}

/// A function that is called and was never declared: `int name();`. Only C90 has that.
pub fn undeclared(p: *Parser, name: Sym, where: u32) Error!u32 {
    const u = p.u;
    const global = unit.Unit.global;
    const f = try u.newFunction(.{
        .kind = .function,
        .name = name,
        .loc = where,
        .scope = global,
        .ty = try u.types.func(.basic(.int), &.{}, .{ .unsaid = true }),
        .flags = .{ .c_linkage = true },
    }, .{});
    try decls.adoptParameters(p, f, .{ .params = try u.makeList(&.{}), .scope = try u.newScope(.params, global, none) }, false);
    return f;
}

// ---- definitions with the types behind ----

/// At a name behind `(`: whether it is one of `f(a, b) int a; char *b; { }`.
pub fn atNames(p: *Parser) Error!bool {
    if (!isVague(&p.u.options) or !p.at(.ident)) return false;
    if (p.peek(1) != .comma and p.peek(1) != .r_paren) return false;
    return !try decls.atType(p);
}

/// The names up to `)`: parameters on the stack, which are int until something else is said.
pub fn names(p: *Parser) Error!void {
    const u = p.u;
    var n: u32 = 0;
    while (true) : (n += 1) {
        if (!p.at(.ident)) return p.fail("the name of a parameter is expected here");
        const name = p.token().sym;
        if (u.named(p.scope, name) != none) return p.fail("this parameter is named twice");
        _ = try u.stack.add(try u.declare(.{ .kind = .parameter, .name = name, .loc = p.loc(), .scope = p.scope, .ty = .basic(.int), .a = n }));
        p.next();
        if (!p.eat(.comma)) return;
    }
}

/// Behind the declarator `d`: the declarations of its parameters, up to the body.
pub fn declarations(p: *Parser, d: *decls.Declarator) Error!void {
    const u = p.u;
    const t = &u.types;
    const part = d.func.?;
    while (!p.at(.l_brace)) {
        if (p.at(.eof) or p.at(.semi)) return p.fail("only a definition names parameters without their types");
        const s = try decls.specifiers(p, false);
        if (s.ty == types.no_type) return p.fail("the type of a parameter is expected here");
        // The lengths of arrays name the parameters.
        const around = .{ p.scope, p.lengths };
        p.scope = part.scope;
        p.lengths = .declare;
        defer {
            p.scope = around[0];
            p.lengths = around[1];
        }
        while (true) {
            p.written = s.written;
            const x = try decls.declarator(p, s.ty, .named);
            var a = s.attributes;
            try decls.attributes(p, &a);
            const own = try decls.vectorType(p, &a, x.ty, x.loc);
            const i = parameterNamed(u, part.params, x.name.sym);
            if (i == none) return p.failAt(x.loc, "'{s}' is no parameter of this function", x.name.sym);
            if (t.kind(own) == .void) return p.failAt(x.loc, "a parameter cannot be void", none);
            @import("kept.sig").declared(p, i, x.written);
            u.decl(i).ty = switch (t.kind(own)) {
                .array => try t.pointer(t.node(own).a),
                .func => try t.pointer(own),
                else => own,
            };
            if (!p.eat(.comma)) break;
        }
        try p.expect(.semi);
    }
    const xs = u.list(part.params);
    var kinds: [512]Type = undefined;
    if (xs.len > kinds.len) return error.NoSpace;
    // A declaration that says the types tells callers how they pass them.
    const before = earlier(p, d.name.sym);
    const known: ?[]const Type = if (before != types.no_type and t.params_of(before).len == xs.len) t.params_of(before) else null;
    var floats = false;
    for (xs, kinds[0..xs.len], 0..) |x, *k, i| {
        const own = u.decl(x).ty.bare();
        k.* = own;
        if (known) |ks| {
            const as = ks[i].bare();
            if (!compatible(p, own, as) and !as.sameBare(try passed(p, own))) return p.failAt(u.decl(x).loc, "the parameter '{s}' was declared with another type", u.decl(x).name);
            k.* = as;
        } else if (t.kind(own) == .float) k.* = .basic(.double);
        floats = floats or (t.kind(own) == .float and t.kind(k.*) != .float);
    }
    d.ty = try t.func(t.node(d.ty).a, kinds[0..xs.len], t.funcInfo(d.ty));
    if (!floats) return;
    // Callers pass a double; the function has a variable of its own with the name.
    for (0..xs.len) |i| {
        const x = u.list(part.params)[i];
        const own = u.decl(x).*;
        if (t.kind(own.ty) != .float or t.kind(kinds[i]) == .float) continue;
        const hidden = try u.declareUnnamed(.{ .kind = .parameter, .loc = own.loc, .scope = own.scope, .ty = .basic(.double), .a = own.a });
        u.list(part.params)[i] = hidden;
        const from = try p.make(.{ .op = .name, .a = hidden, .ty = .basic(.double), .category = .lvalue, .loc = own.loc, .flags = .{ .checked = true } });
        const v = u.decl(x);
        v.kind = .variable;
        v.a = none;
        v.init = try check.convert(p, from, own.ty.bare());
        v.flags.defined = true;
    }
}

fn parameterNamed(u: *const unit.Unit, list: u32, name: Sym) u32 {
    for (u.list(list)) |x| if (u.decl(x).name == name) return x;
    return none;
}
/// The type of a function `name` that was declared before with its parameters.
fn earlier(p: *const Parser, name: Sym) Type {
    const u = p.u;
    var d = u.named(unit.Unit.global, name);
    while (d != none) : (d = u.decl(d).next) if (u.decl(d).kind == .function and !isUnsaid(u, u.decl(d).ty)) return u.decl(d).ty;
    return types.no_type;
}
/// How a call that knows no parameters passes a `ty`.
fn passed(p: *const Parser, ty: Type) Error!Type {
    const t = &p.u.types;
    if (t.kind(ty) == .float) return .basic(.double);
    return if (t.isInteger(ty) or t.kind(ty) == .enum_) check.promoted(p, ty) else ty;
}

/// `body` of function `f` with the variables that `declarations` made in front.
pub fn withVariables(p: *Parser, f: u32, before: u32, body: u32) Error!u32 {
    const u = p.u;
    const mark = u.stack.len;
    var d = u.scope(u.decl(f).inner).first;
    while (d != none and d < before) : (d = u.decl(d).sibling) if (u.decl(d).kind == .variable) {
        _ = try u.stack.add(d);
    };
    if (u.stack.len == mark) return body;
    const where = u.decl(f).loc;
    const made = try p.make(.{ .op = .decl_stmt, .b = try u.popList(mark), .loc = where });
    return p.make(.{ .op = .compound, .b = try u.makeList(&.{ made, body }), .loc = where });
}
