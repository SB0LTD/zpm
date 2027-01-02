//! @zpm/cxx: questions about types: the built-in type traits, constraints, concepts and
//! requires-expressions.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const lookup = @import("lookup.sig");
const features = @import("features.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const classes = @import("class.sig");
const template = @import("template.sig");
const constant = @import("constant.sig");
const convert = @import("convert.sig");
const check = @import("check.sig");
const access = @import("access.sig");
const constraints = @import("constraints.sig");
const written_ = @import("written.sig");
const more_traits = @import("traits_more.sig");

const none = base.none;
const Error = base.Error;
const Parser = parser.Parser;
const Type = types.Type;
const Range = unit.Range;
const Trait = features.Trait;

// ---- names of the library ----

pub fn isInitializerListTemplate(p: *const Parser, t: u32) bool {
    const u = p.u;
    const d = u.decl(t);
    return u.std_scope != none and d.name == u.known.initializer_list and u.namespaceAround(d.scope) == d.scope and inStd(p, d.scope);
}

/// In std, or an inline namespace of it.
fn inStd(p: *const Parser, scope: u32) bool {
    var s = scope;
    while (p.u.scope(s).is_inline) s = p.u.scope(s).parent;
    return s == p.u.std_scope;
}

/// T of std::initializer_list<T>, or null for every other class.
pub fn initializerListOf(p: *const Parser, class: u32) ?Type {
    const u = p.u;
    const d = u.decl(class);
    if (d.from == none or d.name != u.known.initializer_list or u.decl(d.from).kind != .template or !isInitializerListTemplate(p, d.from)) return null;
    const as = u.types.argsOf(d.args);
    return if (as.len == 1 and as[0].kind == .type) as[0].ty else null;
}

/// Whether std::tuple_size<ty> is a complete class.
pub fn hasTupleSize(p: *Parser, ty: Type) Error!bool {
    const u = p.u;
    const f = try lookup.inNamespace(u, u.std_scope, u.known.tuple_size, lookup.anything, .any);
    const t = f.one(u);
    u.stack.len = f.mark;
    if (t == none or u.decl(t).kind != .template) return false;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    const x = template.typeFor(p, t, try u.types.list(&.{.{ .kind = .type, .ty = ty.bare() }}), 0) catch |e| return if (e == error.NoSpace) e else false;
    const c = u.classType(x orelse return false) orelse return false;
    template.tryComplete(p, c, 0) catch |e| return if (e == error.NoSpace) e else false;
    return u.classOf(c).complete;
}

// ---- traits ----

/// `(T, U, Vs...)` after a trait's name.
fn arguments(p: *Parser) Error!types.Args {
    const u = p.u;
    try p.expect(.l_paren);
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    while (!p.at(.r_paren)) {
        try p.element({}, argument, argumentOpen);
        if (!p.eat(.comma)) break;
    }
    try p.expect(.r_paren);
    return p.argsFromStack(mark);
}
fn argument(_: void, p: *Parser) Error!void {
    // `__array_extent(T, 0)` has a number.
    if (try decls.atType(p)) return p.pushArg(.{ .kind = .type, .ty = try decls.typeId(p) });
    return p.pushArg(try template.argFromExpr(p, try exprs.assignment(p)));
}
fn argumentOpen(_: void, p: *Parser, from: u32) Error!void {
    var a = p.argAt(from);
    if (a.kind != .type) return p.fail("'...' has no parameter pack before it");
    a.ty = try p.u.types.expansion(a.ty);
    p.u.stack.len = from;
    return p.pushArg(a);
}

/// A trait that is a value, at its name.
pub fn traitValue(p: *Parser, t: Trait) Error!u32 {
    const u = p.u;
    const where = p.loc();
    p.next();
    const args = try arguments(p);
    const number = t == .__array_rank or t == .__array_extent;
    const ty = if (number) try check.sizeType(p) else Type.basic(.bool);
    if (u.types.argsDependent(args)) {
        const e = try p.make(.{ .op = .trait, .sub = @backingInt(t), .b = args, .ty = ty, .flags = .{ .dependent = true }, .loc = where });
        u.tree(e).flags.open_pack = u.types.argsOpen(args);
        return e;
    }
    const as = u.types.argsOf(args);
    if (t.arity()) |n| if (as.len != n) return p.failAt(where, "this trait has another number of arguments", none);
    if (as.len == 0) return p.failAt(where, "this trait needs a type", none);
    if (t == .__array_extent) {
        if (as[1].kind != .value) return p.failAt(where, "a number is expected here", none);
        var x = as[0].ty;
        for (0..as[1].lo) |_| {
            if (u.types.kind(x) != .array) break;
            x = u.types.node(x).a;
        }
        const known = u.types.kind(x) == .array and !u.types.node(x).flags.unknown;
        return exprs.integer(p, where, if (known) u.types.arrayLen(x) else 0, ty);
    }
    for (as) |a| if (a.kind != .type) return p.failAt(where, "a type is expected here", none);
    if (t == .__array_rank) {
        var x = as[0].ty;
        var n: u32 = 0;
        while (u.types.kind(x) == .array) : (n += 1) x = u.types.node(x).a;
        return exprs.integer(p, where, n, ty);
    }
    return exprs.integer(p, where, @intFromBool(try holds(p, t, as, where)), ty);
}

fn elementOf(p: *const Parser, ty: Type) Type {
    var x = ty;
    while (p.u.types.kind(x) == .array) x = p.u.types.node(x).a;
    return x;
}

/// The class of a type, which must be complete for the answer to mean something.
pub fn completeClass(p: *Parser, ty: Type, where: u32) Error!?u32 {
    const c = p.u.classType(elementOf(p, ty)) orelse return null;
    try template.complete(p, c, where);
    return c;
}

fn holds(p: *Parser, trait: Trait, as: []const types.Arg, where: u32) Error!bool {
    const u = p.u;
    const t = &u.types;
    const a = as[0].ty;
    const k = t.kind(a);
    const b = if (as.len > 1) as[1].ty else a;
    switch (trait) {
        .__is_same => return t.same(a, b),
        .__is_void => return k == .void,
        .__is_array => return k == .array,
        .__is_bounded_array => return k == .array and !t.node(a).flags.unknown,
        .__is_unbounded_array => return k == .array and t.node(a).flags.unknown,
        .__is_class => return k == .record and u.classOf(u.classType(a).?).key != .@"union",
        .__is_union => return k == .record and u.classOf(u.classType(a).?).key == .@"union",
        .__is_enum => return k == .enum_,
        .__is_scoped_enum => return k == .enum_ and u.decl(t.node(a).b).flags.constexpr,
        .__is_const => return t.cvOf(a).is_const,
        .__is_volatile => return t.cvOf(a).is_volatile,
        .__is_function => return k == .func,
        .__is_fundamental => return k == .void or k == .nullptr or t.isArithmetic(a),
        .__is_compound => return !(k == .void or k == .nullptr or t.isArithmetic(a)),
        .__is_integral => return t.isInteger(a),
        .__is_lvalue_reference => return k == .lref,
        .__is_rvalue_reference => return k == .rref,
        .__is_reference => return t.isRef(a),
        .__is_member_pointer => return k == .member_ptr,
        .__is_member_function_pointer => return k == .member_ptr and t.kind(t.node(a).a) == .func,
        .__is_member_object_pointer => return k == .member_ptr and t.kind(t.node(a).a) != .func,
        .__is_object => return k != .void and k != .func and !t.isRef(a),
        .__is_pointer => return k == .pointer,
        .__is_scalar => return t.isScalar(a),
        .__is_signed => return t.isFloat(a) or t.isSigned(a),
        .__is_unsigned => return t.isInteger(a) and !t.isSigned(a),
        .__is_abstract => return if (k == .record) u.classOf((try completeClass(p, a, where)).?).abstract else false,
        .__is_final => return if (k == .record) u.classOf((try completeClass(p, a, where)).?).final else false,
        .__is_polymorphic => return if (k == .record) u.classOf((try completeClass(p, a, where)).?).polymorphic else false,
        .__is_empty => {
            if (k != .record) return false;
            const c = (try completeClass(p, a, where)).?;
            try layout.layOut(u, c);
            return u.classOf(c).empty and u.classOf(c).key != .@"union";
        },
        .__is_aggregate => return k == .array or (k == .record and u.classOf((try completeClass(p, a, where)).?).aggregate),
        .__is_standard_layout => return if (try completeClass(p, a, where)) |c| u.classOf(c).standard_layout else t.isPlain(elementOf(p, a)),
        .__is_trivially_copyable => return if (try completeClass(p, a, where)) |c| u.classOf(c).trivial_copy else t.isPlain(elementOf(p, a)),
        .__is_trivial, .__is_pod => {
            const c = try completeClass(p, a, where) orelse return t.isPlain(elementOf(p, a));
            if (trait == .__is_pod) return u.classOf(c).pod;
            const d = try classes.special(p, c, .default_constructor);
            return u.classOf(c).trivial_copy and d != none and u.funcOf(d).trivial and !u.funcOf(d).deleted;
        },
        .__has_unique_object_representations => {
            _ = try completeClass(p, a, where);
            return try uniqueBits(p, a, where, true) != null;
        },
        .__reference_constructs_from_temporary, .__reference_converts_from_temporary => {
            if (!t.isRef(a) or t.kind(b) == .void) return false;
            const made = if (trait == .__reference_converts_from_temporary)
                try quietly(p, try valueOf(p, b, where), a, .{}) orelse return false
            else
                try constructs(p, a, as[1..], where) orelse return false;
            return bindsTemporary(p, made, !t.isRef(b) and t.kind(b) != .func);
        },
        .__has_virtual_destructor => {
            if (k != .record) return false;
            const d = try classes.special(p, (try completeClass(p, a, where)).?, .destructor);
            return d != none and u.funcOf(d).virtual;
        },
        .__is_destructible, .__is_nothrow_destructible, .__is_trivially_destructible, .__has_trivial_destructor => {
            if (t.isRef(a)) return true;
            if (k == .void or k == .func or (k == .array and t.node(a).flags.unknown)) return false;
            const c = try completeClass(p, a, where) orelse return true;
            const d = try classes.special(p, c, .destructor);
            if (d == none or u.funcOf(d).deleted) return false;
            if (trait != .__has_trivial_destructor and u.decl(d).flags.access != .public) return false;
            return switch (trait) {
                .__is_destructible => true,
                .__is_nothrow_destructible => noThrow(p, d),
                else => u.funcOf(d).trivial,
            };
        },
        .__is_base_of => {
            const x = u.classType(a) orelse return false;
            const y = u.classType(b) orelse return false;
            if (x == y) return u.classOf(x).key != .@"union";
            _ = try completeClass(p, b, where);
            return lookup.derives(u, y, x);
        },
        .__is_literal_type => return isLiteral(p, a, where),
        .__is_convertible, .__is_convertible_to, .__is_nothrow_convertible => {
            if (t.kind(b) == .void) return k == .void;
            if (k == .void or t.kind(b) == .func or t.kind(b) == .array) return false;
            const e = try valueOf(p, a, where);
            const made = try quietly(p, e, b, .{}) orelse return false;
            if (!isOpen(p, made)) return false;
            return trait != .__is_nothrow_convertible or try noThrowTree(p, made);
        },
        .__is_assignable, .__is_nothrow_assignable, .__is_trivially_assignable => {
            if (k == .void or t.kind(b) == .void) return false;
            const e = try p.make(.{ .op = .assign, .sub = @backingInt(lex.Kind.equal), .a = try valueOf(p, a, where), .b = try valueOf(p, b, where), .loc = where });
            if (!try settles(p, e) or !isOpen(p, e)) return false;
            return switch (trait) {
                .__is_assignable => true,
                .__is_nothrow_assignable => noThrowTree(p, e),
                else => trivialTree(p, e),
            };
        },
        .__is_constructible, .__is_nothrow_constructible, .__is_trivially_constructible => {
            const made = try constructs(p, a, as[1..], where) orelse return false;
            if (trait == .__is_constructible) return true;
            if (made == none) return true;
            if (trait == .__is_nothrow_constructible) return noThrowTree(p, made);
            return trivialTree(p, made);
        },
        else => return more_traits.holds(p, trait, as, where),
    }
}

/// [basic.types.general]/10: constants of it are possible.
fn isLiteral(p: *Parser, ty: Type, where: u32) Error!bool {
    const u = p.u;
    const t = &u.types;
    if (t.isRef(ty) or t.kind(ty) == .void) return true;
    const c = try completeClass(p, ty, where) orelse return t.kind(ty) != .func;
    const k = u.classOf(c).*;
    const d = try classes.special(p, c, .destructor);
    if (d == none or !(u.funcOf(d).trivial or u.decl(d).flags.constexpr)) return false;
    var makes = k.aggregate or k.lambda or k.key == .@"union";
    var f = u.named(u.decl(c).inner, try decls.constructorName(p));
    while (f != none and !makes) : (f = u.decl(f).next) {
        const g = if (u.decl(f).kind == .template) u.templateOf(f).pattern else f;
        if (g == none or u.decl(g).kind != .function or !u.decl(g).flags.constexpr) continue;
        const ps = u.types.params_of(u.decl(g).ty);
        // Not one that copies or moves.
        makes = ps.len != 1 or u.classType(u.types.deref(ps[0])) != c;
    }
    if (!makes) return false;
    for (0..k.nbases) |i| if (!try isLiteral(p, u.decl(u.basesOf(c)[i].class).ty, where)) return false;
    var one = k.nfields == 0;
    for (0..k.nfields) |i| {
        const fine = try isLiteral(p, u.decl(u.fieldsOf(c)[i]).ty, where);
        one = one or fine;
        if (!fine and k.key != .@"union") return false;
    }
    return one;
}

/// How many bits of a `ty` say what its value is, when all its bits do; otherwise null.
/// `copied`: only of what can be copied as bytes.
pub fn uniqueBits(p: *Parser, ty: Type, where: u32, copied: bool) Error!?u64 {
    const u = p.u;
    const t = &u.types;
    const size = 8 * (layout.sizeOf(u, ty, where) catch |e| return if (e == error.NoSpace) e else null).size;
    switch (t.kind(ty)) {
        .array => return if (try uniqueBits(p, t.node(ty).a, where, copied) == null) null else size,
        .pointer, .member_ptr => return size,
        .enum_ => return size,
        .record => {
            const c = u.classType(ty).?;
            const x = u.classOf(c).*;
            if ((copied and !x.trivial_copy) or x.polymorphic or x.nvbases != 0) return null;
            var sum: u64 = 0;
            for (0..x.nbases) |i| {
                const of = u.basesOf(c)[i].class;
                if (!u.classOf(of).empty) sum += try uniqueBits(p, u.decl(of).ty, where, copied) orelse return null;
            }
            for (0..x.nfields) |i| {
                const f = u.fieldsOf(c)[i];
                const fty = u.decl(f).ty;
                if (t.isRef(fty)) return null;
                const field = u.fieldOf(f);
                if (field.is_bits and u.decl(f).name == none) return null;
                const n: u64 = if (field.is_bits) field.bits else try uniqueBits(p, fty, where, copied) orelse return null;
                if (x.key == .@"union") {
                    if (n != size) return null;
                } else sum += n;
            }
            return if (x.key == .@"union" or sum == size) size else null;
        },
        else => return if (t.isInteger(ty) and (t.kind(ty) == .bool or t.intBits(ty) == size)) size else null,
    }
}

/// Whether the reference that `e` makes is bound to a temporary object. `plain`: the operand is one.
fn bindsTemporary(p: *const Parser, e: u32, plain: bool) bool {
    var i = e;
    while (i != none) {
        const x = p.u.tree(i);
        switch (x.op) {
            .materialize => return true,
            .nothing => return plain,
            .cast, .paren => i = x.a,
            else => return false,
        }
    }
    return false;
}

/// Whether function `f` promises not to throw.
pub fn noThrow(p: *Parser, f: u32) Error!bool {
    if (!p.u.funcOf(f).noexcept_tokens.empty()) try decls.readNoexcept(p, f);
    return p.u.types.node(p.u.decl(f).ty).flags.noexcept;
}
fn noThrowTree(p: *Parser, e: u32) Error!bool {
    const x = try p.make(.{ .op = .noexcept_value, .a = e, .ty = .basic(.bool), .loc = p.u.tree(e).loc });
    try check.settle(p, x);
    return p.u.tree(x).value != 0;
}
/// Whether nothing but trivial functions is called.
fn trivialTree(p: *Parser, e: u32) bool {
    const u = p.u;
    const x = u.tree(e).*;
    switch (x.op) {
        .construct => return x.a != none and u.funcOf(x.a).trivial,
        .call => {
            const f = u.tree(x.a);
            return f.op == .member and u.decl(f.b).kind == .function and u.funcOf(f.b).trivial;
        },
        .cast, .materialize, .paren => return trivialTree(p, x.a),
        .assign, .nothing, .int, .real, .null_ptr, .braced, .bytes => return true,
        else => return false,
    }
}

/// An expression with the type and category of `declval<T>()`.
pub fn valueOf(p: *Parser, ty: Type, where: u32) Error!u32 {
    const t = &p.u.types;
    return p.make(.{
        .op = .nothing,
        .ty = t.deref(ty),
        .category = if (t.kind(ty) == .lref or t.kind(t.deref(ty)) == .func) .lvalue else .xvalue,
        .loc = where,
        .flags = .{ .checked = true },
    });
}

fn quietly(p: *Parser, e: u32, to: Type, how: convert.How) Error!?u32 {
    const u = p.u;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    const before = p.access;
    p.access = .nobody;
    defer p.access = before;
    const refused = u.log.refused;
    return convert.into(p, e, to, how) catch |err| {
        if (err == error.NoSpace) return err;
        u.log.blame(refused);
        return null;
    };
}

pub fn settles(p: *Parser, e: u32) Error!bool {
    const u = p.u;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    const before = p.access;
    p.access = .nobody;
    defer p.access = before;
    const refused = u.log.refused;
    check.settle(p, e) catch |err| {
        if (err == error.NoSpace) return err;
        u.log.blame(refused);
        return false;
    };
    return true;
}

/// `T x(declval<Args>()...)`: what it makes; none for scalars left alone. Null: it cannot be.
fn constructs(p: *Parser, ty: Type, args: []const types.Arg, where: u32) Error!?u32 {
    const u = p.u;
    const t = &u.types;
    const k = t.kind(ty);
    if (k == .void or k == .func) return null;
    if (k == .array and (t.node(ty).flags.unknown or args.len != 0)) return null;
    if (args.len == 0 and t.isRef(ty)) return null;
    const of = elementOf(p, ty);
    const class = try completeClass(p, of, where);
    if (class) |c| {
        const d = try classes.special(p, c, .destructor);
        if (d == none or u.funcOf(d).deleted or u.decl(d).flags.access != .public) return null;
    } else if (args.len == 0 and !t.isRef(ty)) return none;
    const mark = u.stack.len;
    for (args) |a| {
        if (t.kind(a.ty) == .void) {
            u.stack.len = mark;
            return null;
        }
        _ = try u.stack.add(try valueOf(p, a.ty, where));
    }
    const l = try u.popList(mark);
    const e = try p.make(.{ .op = .construct, .b = l, .ty = of, .loc = where });
    return if (try settles(p, e) and isOpen(p, e)) e else null;
}

/// Whether everybody may call what `e` calls to make, convert or assign an object. The traits ask as
/// somebody who has nothing to do with the classes, [meta.unary.prop]: friends do not matter.
pub fn isOpen(p: *const Parser, e: u32) bool {
    const u = p.u;
    if (e == none) return true;
    const x = u.tree(e).*;
    switch (x.op) {
        .construct => {
            if (x.a != none and u.decl(x.a).flags.access != .public) return false;
            for (u.list(x.b)) |a| if (!isOpen(p, a)) return false;
            return true;
        },
        .call => {
            for (u.list(x.b)) |a| if (!isOpen(p, a)) return false;
            const f = u.tree(x.a).*;
            if (f.op != .member or f.flags.set or u.decl(f.b).kind != .function) return true;
            var o = f.a;
            while (u.tree(o).op == .cast or u.tree(o).op == .paren or u.tree(o).op == .materialize) o = u.tree(o).a;
            // One of a base can have been made public by a using-declaration.
            const own = u.classType(u.tree(o).ty) orelse return true;
            return isOpen(p, o) and (u.memberOf(f.b) != own or u.decl(f.b).flags.access == .public);
        },
        .cast, .materialize, .paren => return isOpen(p, x.a),
        .assign => return isOpen(p, x.a) and isOpen(p, x.b),
        else => return true,
    }
}

/// A trait that gives a type, at its name.
pub fn traitType(p: *Parser) Error!Type {
    const u = p.u;
    const t = &u.types;
    const where = p.loc();
    const trait = decls.traitAt(p).?;
    p.next();
    const args = if (trait.takesAngles()) try p.argumentList() else try arguments(p);
    if (t.argsDependent(args)) return t.traitOf(@backingInt(trait), args);
    if (trait.takesAngles()) return byNumber(p, trait, args, where);
    const as = t.argsOf(args);
    if (as.len != 1 or as[0].kind != .type) return p.failAt(where, "this trait takes one type", none);
    const a = as[0].ty;
    const k = t.kind(a);
    // Functions with const or & at their end have no references and pointers.
    const plain_function = k != .func or (t.node(a).cv == 0 and t.node(a).flags.ref == .none);
    return switch (trait) {
        .__add_lvalue_reference => if (k == .void or !plain_function) a else t.lref(a),
        .__add_rvalue_reference => if (k == .void or !plain_function) a else t.rref(a),
        .__add_pointer => if (!plain_function) a else t.pointer(t.deref(a)),
        .__decay => t.decay(a),
        .__remove_all_extents => elementOf(p, a),
        .__remove_const => removeCv(p, a, true, false),
        .__remove_volatile => removeCv(p, a, false, true),
        .__remove_cv => t.withoutCv(a),
        .__remove_cvref => t.withoutCv(t.deref(a)),
        .__remove_extent => if (k == .array) t.node(a).a else a,
        .__remove_pointer => if (k == .pointer) t.pointee(a) else a,
        .__remove_reference_t => t.deref(a),
        .__make_signed, .__make_unsigned => {
            if ((!t.isInteger(a) and k != .enum_) or k == .bool) return p.failAt(where, "this trait needs an integer type", none);
            const v = check.valueType(p, a);
            var r = if (trait == .__make_signed) try t.makeSigned(v) else try t.makeUnsigned(v);
            r.is_const = a.is_const;
            r.is_volatile = a.is_volatile;
            return r;
        },
        .__underlying_type => {
            if (k != .enum_) return p.failAt(where, "only an enumeration has an underlying type", none);
            return check.valueType(p, a);
        },
        else => p.failAt(where, "this trait is not supported yet", none),
    };
}

/// `__make_integer_seq<S, T, 3>` is S<T, 0, 1, 2>; `__type_pack_element<1, A, B, C>` is B.
fn byNumber(p: *Parser, trait: Trait, args: types.Args, where: u32) Error!Type {
    const u = p.u;
    const as = u.types.argsOf(args);
    if (trait == .__type_pack_element) {
        if (as.len == 0 or as[0].kind != .value) return p.failAt(where, "a number is expected here", none);
        if (as[0].lo >= as.len - 1) return p.failAt(where, "there are not so many types", none);
        const x = as[1 + @as(usize, @intCast(as[0].lo))];
        if (x.kind != .type) return p.failAt(where, "a type is expected here", none);
        return x.ty;
    }
    if (as.len != 3 or as[0].kind != .template or as[1].kind != .type or as[2].kind != .value) return p.failAt(where, "a template, an integer type and a number are expected here", none);
    const of, const ty, const n = .{ as[0].x, as[1].ty.bare(), as[2].lo };
    if (!u.types.isInteger(ty)) return p.failAt(where, "an integer type is expected here", none);
    if (n > 1 << 20) return p.failAt(where, "this is too long for a sequence", none);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    try p.pushArg(.{ .kind = .type, .ty = ty });
    for (0..@intCast(n)) |i| try p.pushArg(.{ .kind = .value, .ty = ty, .lo = i });
    const list = try p.argsFromStack(mark);
    if (u.decl(of).kind != .template) return p.failAt(where, "a class template is expected here", none);
    return try template.typeFor(p, of, list, where) orelse p.failAt(where, "a class template is expected here", none);
}

fn removeCv(p: *Parser, ty: Type, c: bool, v: bool) Error!Type {
    const t = &p.u.types;
    const cv = t.cvOf(ty);
    return t.withCv(try t.withoutCv(ty), cv.is_const and !c, cv.is_volatile and !v);
}

// ---- constraints ----

/// Whether the constraint in `range`, read in `scope`, is satisfied.
fn satisfied(p: *Parser, range: Range, scope: u32) Error!bool {
    if (range.empty()) return true;
    if (p.depth >= Parser.max_depth) return p.failAt(p.u.tokens[range.start].loc, "constraints need each other too deeply", none);
    const saved = p.*;
    const mark = p.u.stack.len;
    defer {
        p.* = saved;
        p.u.stack.len = mark;
    }
    p.enterScope(scope);
    p.unbound = 0;
    // Asked in a lambda, that captures nothing of what stands here.
    p.lambda = none;
    p.unevaluated += 1;
    p.detached = none;
    p.making = none;
    p.depth += 1;
    p.pos = range.start;
    p.greater_closes = false;
    return disjunction(p, range.end);
}

fn disjunction(p: *Parser, end: u32) Error!bool {
    while (true) {
        const v = try conjunction(p, end);
        if (v) {
            // What follows is not looked at.
            p.pos = end;
            return true;
        }
        if (p.pos >= end) return false;
        try p.expect(.pipe_pipe);
    }
}

fn conjunction(p: *Parser, end: u32) Error!bool {
    var all = true;
    while (true) {
        const last = try atomEnd(p, end);
        // After the first that fails the others are not looked at.
        if (all) all = try atom(p, last);
        p.pos = last;
        if (p.pos >= end or !p.at(.amp_amp)) return all;
        p.next();
    }
}

/// Where the atomic constraint at the current token ends: before `&&` or `||` outside of brackets.
pub fn atomEnd(p: *Parser, end: u32) Error!u32 {
    const start = p.pos;
    defer p.pos = start;
    while (p.pos < end) switch (p.kind()) {
        .amp_amp, .pipe_pipe => break,
        .l_paren, .l_brace, .l_square => try p.skipBalanced(),
        .less => {
            const at = p.pos;
            if (at == start or p.u.tokens[at - 1].kind != .ident or !try p.skipAngles()) {
                p.pos = at;
                p.next();
            }
        },
        else => p.next(),
    };
    return p.pos;
}

/// Whether the tokens between two parentheses are a fold, `C<Ts> && ...`: one constraint, not several.
pub fn isFold(p: *const Parser, start: u32, end: u32) bool {
    const ts = p.u.tokens;
    var depth: u32 = 0;
    for (start..end) |i| switch (ts[i].kind) {
        .l_paren, .l_brace, .l_square => depth += 1,
        .r_paren, .r_brace, .r_square => depth -|= 1,
        .ellipsis => {
            if (depth != 0) continue;
            if (i > start and (ts[i - 1].kind == .amp_amp or ts[i - 1].kind == .pipe_pipe)) return true;
            if (i + 1 < end and (ts[i + 1].kind == .amp_amp or ts[i + 1].kind == .pipe_pipe)) return true;
        },
        else => {},
    };
    return false;
}

fn atom(p: *Parser, end: u32) Error!bool {
    const u = p.u;
    const where = p.loc();
    if (p.at(.l_paren)) {
        // All of it in parentheses: a constraint again.
        const start = p.pos;
        try p.skipBalanced();
        const whole = p.pos == end and !isFold(p, start + 1, end - 1);
        p.pos = start;
        if (whole) {
            p.next();
            return disjunction(p, end - 1);
        }
    }
    u.log.quiet += 1;
    const refused = u.log.refused;
    const r = value(p, end);
    u.log.quiet -= 1;
    const v = r catch |e| {
        if (e == error.NoSpace) return e;
        u.log.blame(refused);
        return false;
    };
    if (p.pos != end) return p.failAt(where, "this constraint is not understood", none);
    return v;
}

fn value(p: *Parser, end: u32) Error!bool {
    const e = try nameAlone(p, end) orelse try exprs.readBinary(p, exprs.above_and);
    try check.settle(p, e);
    if (p.isDependentTree(e)) return p.fail("this constraint has no value");
    if (p.u.types.kind(p.u.tree(e).ty) != .bool) return p.fail("a constraint is a bool");
    return constant.truth(p, e);
}

/// `<class U> requires C<U> (auto x)`: the parentheses behind the constraint belong to the function. The
/// tree of a name that goes to the end, if parentheses follow; otherwise nothing is read.
fn nameAlone(p: *Parser, end: u32) Error!?u32 {
    const u = p.u;
    if (u.tokens[end].kind != .l_paren or (!p.at(.ident) and !p.at(.colon_colon))) return null;
    const m = p.mark();
    const refused = u.log.refused;
    if (p.name(.{})) |n| {
        if (p.pos == end) return try exprs.nameTree(p, &n, false);
    } else |e| {
        if (e == error.NoSpace) return e;
        u.log.refused = refused;
    }
    p.back(m);
    return null;
}

/// Of `C auto N` the concept is about the type.
fn typeOfConstant(a: types.Arg) types.Arg {
    return switch (a.kind) {
        .value, .address => .{ .kind = .type, .ty = a.ty },
        else => a,
    };
}

/// Constraints of a template's header for all its arguments.
pub fn templateHolds(p: *Parser, t: u32, args: types.Args) Error!bool {
    const u = p.u;
    const x = u.templateOf(t).*;
    if (u.types.argsDependent(args)) return true;
    var any = !x.requires.empty();
    for (0..x.nparams) |i| any = any or !u.template_params.at(x.params + @as(u32, @intCast(i))).constraint.empty();
    if (!any) return true;
    const scope = try template.bind(p, t, x.params, args);
    for (0..x.nparams) |i| {
        const q = u.template_params.at(x.params + @as(u32, @intCast(i))).*;
        if (q.constraint.empty()) continue;
        // constraintsHold looks at it, when there is a function.
        if (namesParameters(u, x.pattern, &q)) continue;
        if (!try parameterHolds(p, &q, u.types.argsOf(args)[i], scope)) return false;
    }
    return satisfied(p, x.requires, scope);
}

/// What is said in front of a template's parameter, for its argument `a`.
fn parameterHolds(p: *Parser, q: *const unit.TemplateParam, a: types.Arg, scope: u32) Error!bool {
    const u = p.u;
    if (!q.pack) return typeConstraint(p, q.constraint, typeOfConstant(a), scope);
    for (0..u.types.argsOf(a.x).len) |k| if (!try typeConstraint(p, q.constraint, typeOfConstant(u.types.argsOf(a.x)[k]), scope)) return false;
    return true;
}

/// Whether the constraint of `q` names parameters of the function `pattern`, as only one in front of `auto`
/// can: `f(T t, C<decltype(t)> auto x)`.
fn namesParameters(u: *const unit.Unit, pattern: u32, q: *const unit.TemplateParam) bool {
    const r = q.constraint;
    if (r.empty() or pattern == none or u.decl(pattern).kind != .function) return false;
    if (!std.mem.startsWith(u8, u.text(u.decl(q.decl).name), "auto@")) return false;
    for (r.start..r.end) |i| {
        const t = &u.tokens[i];
        if (t.kind != .ident) continue;
        if (i > r.start) switch (u.tokens[i - 1].kind) {
            .dot, .arrow, .colon_colon => continue,
            else => {},
        };
        for (u.paramsOf(pattern)) |d| if (u.decl(d).name == t.sym) return true;
    }
    return false;
}

/// The constraints in front of `auto` parameters that name other parameters of the function `f`, an instance.
fn autosHold(p: *Parser, f: u32) Error!bool {
    const u = p.u;
    const d = u.decl(f).*;
    if (d.from == none or d.args == none or u.decl(d.from).kind != .template) return true;
    const x = u.templateOf(d.from).*;
    if (u.types.argsOf(d.args).len != x.nparams) return true;
    for (0..x.nparams) |i| {
        const q = u.template_params.at(x.params + @as(u32, @intCast(i))).*;
        if (!namesParameters(u, x.pattern, &q)) continue;
        if (!try parameterHolds(p, &q, u.types.argsOf(d.args)[i], d.inner)) return false;
    }
    return true;
}

/// The constraints behind the parameters of a function, and those that name them; the others of its
/// template were looked at before.
pub fn constraintsHold(p: *Parser, f: u32) Error!bool {
    if (!try autosHold(p, f)) return false;
    const r = p.u.funcOf(f).requires_tokens;
    if (r.empty()) return true;
    const saved = .{ p.class, p.this_type };
    defer {
        p.class = saved[0];
        p.this_type = saved[1];
    }
    p.class = p.u.memberOf(f) orelse none;
    p.this_type = types.no_type;
    return satisfied(p, r, p.u.decl(f).inner);
}

/// `Concept<A> T`: Concept<T, A>.
fn typeConstraint(p: *Parser, r: Range, first: types.Arg, scope: u32) Error!bool {
    const u = p.u;
    const saved = p.*;
    const mark = u.stack.len;
    defer {
        p.* = saved;
        u.stack.len = mark;
    }
    p.enterScope(scope);
    p.unbound = 0;
    p.lambda = none;
    p.unevaluated += 1;
    p.pos = r.start;
    // Arguments that cannot be made: it is not satisfied.
    u.log.quiet += 1;
    const refused = u.log.refused;
    const good = conceptOn(p, first);
    u.log.quiet -= 1;
    return good catch |e| {
        if (e == error.NoSpace) return e;
        u.log.blame(refused);
        return false;
    };
}

/// At a concept's name with or without arguments: whether it holds for `first` and those.
fn conceptOn(p: *Parser, first: types.Arg) Error!bool {
    const u = p.u;
    const n = try p.name(.{});
    const c = decls.conceptOf(p, &n);
    if (c == none) return p.failAt(n.loc, "'{s}' is no concept", n.sym);
    const more = if (n.args == none) &.{} else u.types.argsOf(n.args);
    var list: [64]types.Arg = undefined;
    if (more.len + 1 > list.len) return error.NoSpace;
    list[0] = first;
    @memcpy(list[1..][0..more.len], more);
    return conceptHolds(p, c, try u.types.list(list[0 .. more.len + 1]), n.loc);
}

fn conceptHolds(p: *Parser, c: u32, written: types.Args, where: u32) Error!bool {
    const u = p.u;
    const args = try template.normalize(p, c, written, where) orelse return p.failAt(where, "these arguments do not fit the concept '{s}'", u.decl(c).name);
    // The answer is kept as an instance whose declaration is 0 or 1.
    if (u.instance(c, args)) |i| return u.instances.at(i).decl != 0;
    const x = u.templateOf(c).*;
    const yes = try templateHolds(p, c, args) and try satisfied(p, x.tokens, try template.bind(p, c, x.params, args));
    _ = try u.addInstance(c, args, @intFromBool(yes), where, .made);
    return yes;
}

/// `Concept<args>` as an expression that begins at token `start`.
pub fn conceptValue(p: *Parser, c: u32, args: types.Args, start: u32, where: u32) Error!u32 {
    const u = p.u;
    if (p.spelled or u.types.argsDependent(args)) {
        const e = try p.make(.{ .op = .name, .a = c, .b = args, .value = @as(u64, start) + 1, .ty = .basic(.bool), .flags = .{ .dependent = true }, .loc = where });
        u.tree(e).flags.open_pack = u.types.argsOpen(args);
        return e;
    }
    return exprs.integer(p, where, @intFromBool(try conceptHolds(p, c, args, where)), .basic(.bool));
}

/// Of two templates that are otherwise equal the one with constraints is better, or the one whose
/// constraints contain the other's.
pub fn moreConstrained(p: *Parser, a: u32, b: u32) Error!i8 {
    const x = isConstrained(p, a);
    const y = isConstrained(p, b);
    if (x and y) return constraints.compareTemplates(p, a, b);
    if (x == y) return 0;
    return if (x) 1 else -1;
}
fn isConstrained(p: *const Parser, t: u32) bool {
    const u = p.u;
    const x = u.templateOf(t);
    if (!x.requires.empty()) return true;
    if (x.pattern != none and u.decl(x.pattern).kind == .function and !u.funcOf(x.pattern).requires_tokens.empty()) return true;
    for (0..x.nparams) |i| if (!u.template_params.at(x.params + @as(u32, @intCast(i))).constraint.empty()) return true;
    return false;
}

// ---- requires-expressions ----

/// `requires (T a) { a + 1; typename T::x; { a } noexcept -> C<int>; requires B<T>; }`
pub fn requiresExpression(p: *Parser) Error!u32 {
    if (p.spelled) return written_.requiresTree(p);
    const u = p.u;
    const where = p.loc();
    p.next();
    const saved = p.*;
    const mark = u.stack.len;
    // Its end is where the braces close, whatever is inside.
    if (p.at(.l_paren)) try p.skipBalanced();
    if (!p.at(.l_brace)) return p.fail("'{' is expected here");
    try p.skipBalanced();
    const end = p.pos;
    p.pos = saved.pos;
    defer {
        p.* = saved;
        u.stack.len = mark;
        p.pos = end;
    }
    if (p.unbound != 0 or dependentAround(p)) return p.make(.{ .op = .requires, .ty = .basic(.bool), .flags = .{ .dependent = true }, .loc = where });
    p.unevaluated += 1;
    // The caller's is back with the rest of the parser.
    _ = access.atOnce(p);
    var yes = true;
    const refused = u.log.refused;
    u.log.quiet += 1;
    const r = requirements(p, end - 1);
    u.log.quiet -= 1;
    if (r) |v| {
        yes = v;
    } else |e| {
        if (e == error.NoSpace) return e;
        // Outside of templates a wrong requirement is an error; here it is only not met.
        u.log.blame(refused);
        yes = false;
    }
    return exprs.integer(p, where, @intFromBool(yes), .basic(.bool));
}

/// Whether the arguments of a template around are themselves not known.
fn dependentAround(p: *const Parser) bool {
    const u = p.u;
    var s = p.scope;
    while (s != none) : (s = u.scope(s).parent) {
        if (u.scope(s).kind != .template) continue;
        var i = u.scope(s).first;
        while (i != none) : (i = u.decl(i).sibling) {
            const d = u.decl(i);
            if (d.flags.pack and d.args != none and u.types.argsDependent(d.args)) return true;
            switch (d.kind) {
                .template_param => return true,
                .alias => if (!d.flags.pack and u.types.isDependent(d.ty)) return true,
                .variable => if (p.isDependentTree(d.init)) return true,
                .using_shadow => if (d.a != none and u.decl(d.a).kind == .template_param) return true,
                else => {},
            }
        }
    }
    return false;
}

fn requirements(p: *Parser, end: u32) Error!bool {
    const u = p.u;
    p.greater_closes = false;
    // Nothing in it is carried out. The caller puts the parser back as it was.
    p.unevaluated += 1;
    p.scope = try u.newScope(.block, p.scope, none);
    if (p.at(.l_paren)) {
        const d = try decls.parameters(p);
        p.scope = d;
    }
    try p.expect(.l_brace);
    while (p.pos < end) {
        switch (p.kind()) {
            .kw_typename => {
                p.next();
                const n = try p.name(.{ .want_type = true });
                if (try decls.typeOfName(p, &n) == null) return false;
                try p.expect(.semi);
            },
            .kw_requires => {
                p.next();
                const start = p.pos;
                while (!p.at(.semi)) switch (p.kind()) {
                    .l_paren, .l_brace, .l_square => try p.skipBalanced(),
                    else => p.next(),
                };
                const stop = p.pos;
                p.pos = start;
                if (!try disjunction(p, stop)) return false;
                p.pos = stop;
                try p.expect(.semi);
            },
            .l_brace => {
                p.next();
                const e = try exprs.expression(p);
                try p.expect(.r_brace);
                if (p.eat(.kw_noexcept) and !try noThrowTree(p, e)) return false;
                if (p.eat(.arrow)) {
                    const ty = try check.decltypeOf(p, e, true);
                    if (!try conceptOn(p, .{ .kind = .type, .ty = ty })) return false;
                }
                try p.expect(.semi);
            },
            else => {
                _ = try exprs.expression(p);
                try p.expect(.semi);
            },
        }
    }
    return true;
}
