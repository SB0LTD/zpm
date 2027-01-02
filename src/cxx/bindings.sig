//! @zpm/cxx: what the names of `auto [a, b] = x;` stand for, [dcl.struct.bind]: elements of an array,
//! members of a class, or what `get` finds in a class that has a std::tuple_size.
//!
//! A name is a `binding` declaration of the hidden variable that has the whole and of its number
//! in it. For a tuple there is one more hidden variable for every name, a reference to what `get`
//! gave; the binding then has that variable and the number `by_reference`. The list of these
//! variables is `Decl.b` of the variable that has the whole: they are made right behind it.

const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lookup = @import("lookup.sig");
const parser = @import("parser.sig");
const access = @import("access.sig");
const constant = @import("constant.sig");
const traits = @import("traits.sig");
const template = @import("template.sig");
const check = @import("check.sig");
const convert = @import("convert.sig");

const none = base.none;
const Error = base.Error;
const Parser = parser.Parser;
const Type = types.Type;

/// In `Decl.b` of a binding: `a` is a reference to what the name stands for.
pub const by_reference: u32 = none - 1;

/// The variables that belong to the hidden variable `d`, made behind it.
pub fn others(u: *const unit.Unit, d: u32) []const u32 {
    const x = u.decl(d);
    if (x.kind != .variable or x.name != none or x.b == none or x.flags.anonymous) return &.{};
    return u.list(x.b);
}

/// Declares the `n` names on the stack from `mark`, each with its place, for the variable `hidden`.
pub fn declare(p: *Parser, hidden: u32, mark: u32, n: u32) Error!void {
    const u = p.u;
    const t = &u.types;
    const ty = t.deref(u.decl(hidden).ty);
    if (u.classType(ty)) |c| {
        if (!u.classOf(c).complete) try template.complete(p, c, u.decl(hidden).loc);
        if (u.std_scope != none and try traits.hasTupleSize(p, ty)) return ofTuple(p, hidden, mark, n);
    }
    for (0..n) |i| {
        const w = u.stack.items[mark + 2 * i ..][0..2].*;
        _ = try u.declare(.{ .kind = .binding, .name = w[0], .loc = w[1], .scope = p.scope, .a = hidden, .b = @intCast(i), .flags = .{ .static = u.decl(hidden).flags.static }, .ty = try typeOf(p, hidden, @intCast(i), n) });
    }
}

/// The type of name `i` of `n`, of an array or a class.
fn typeOf(p: *Parser, hidden: u32, i: u32, n: u32) Error!Type {
    const u = p.u;
    const t = &u.types;
    const ty = t.deref(u.decl(hidden).ty);
    const where = u.decl(hidden).loc;
    if (t.kind(ty) == .array) {
        if (t.arrayLen(ty) != n) return p.failAt(where, "the array has another number of elements", none);
        return t.node(ty).a;
    }
    const c = holder(u, u.classType(ty) orelse return p.failAt(where, "this cannot be taken apart", none));
    var count: u32 = 0;
    var found: Type = types.no_type;
    for (u.fieldsOf(c)) |f| {
        if (u.decl(f).name == none) {
            if (u.fieldOf(f).is_bits) continue;
            return p.failAt(where, "a class with an unnamed union cannot be taken apart", none);
        }
        if (count == i) found = u.decl(f).ty;
        count += 1;
    }
    if (count != n) return p.failAt(where, "the class has another number of members", none);
    if (memberOf(u, c, i)) |f| try access.ask(p, .{ .d = f, .naming = u.classType(ty).?, .object = u.classType(ty).?, .where = where });
    if (t.isRef(found)) return found;
    return t.withCv(found, ty.is_const and !u.decl(memberOf(u, c, i).?).flags.mutable, ty.is_volatile);
}

/// The class that has the members: `c` itself, or the base they are all in.
pub fn holder(u: *const unit.Unit, class: u32) u32 {
    var c = class;
    while (memberOf(u, c, 0) == null) {
        const next = for (u.basesOf(c)) |b| {
            if (holds(u, b.class)) break b.class;
        } else return c;
        c = next;
    }
    return c;
}
fn holds(u: *const unit.Unit, c: u32) bool {
    if (memberOf(u, c, 0) != null) return true;
    for (u.basesOf(c)) |b| if (holds(u, b.class)) return true;
    return false;
}

/// The `i`th member with a name of the class itself.
pub fn memberOf(u: *const unit.Unit, class: u32, i: u32) ?u32 {
    var k: u32 = 0;
    for (u.fieldsOf(class)) |f| {
        if (u.decl(f).name == none) continue;
        if (k == i) return f;
        k += 1;
    }
    return null;
}

fn ofTuple(p: *Parser, hidden: u32, mark: u32, n: u32) Error!void {
    const u = p.u;
    const t = &u.types;
    const whole = u.decl(hidden).*;
    const ty = t.deref(whole.ty);
    const where = whole.loc;
    const size = try insideOf(p, "tuple_size", &.{.{ .kind = .type, .ty = ty.bare() }}, "value", where);
    if (u.decl(size).kind != .variable or try constant.integer(p, try check.nameOf(p, size, where)) != n) return p.failAt(where, "the tuple has another number of elements", none);
    const made = u.stack.len;
    defer u.stack.len = made;
    for (0..n) |i| {
        const w = u.stack.items[mark + 2 * i ..][0..2].*;
        const number: types.Arg = .{ .kind = .value, .ty = try check.sizeType(p), .lo = i };
        const e = try insideOf(p, "tuple_element", &.{ number, .{ .kind = .type, .ty = ty } }, "type", where);
        const element = try p.typeOfDecl(e) orelse return p.failAt(where, "std::tuple_element has no type for this", none);
        const got = try get(p, hidden, number, w[1]);
        const ref = if (u.tree(got).category == .lvalue) try t.lref(element) else try t.rref(element);
        const v = try u.declare(.{ .kind = .variable, .loc = w[1], .scope = p.scope, .ty = ref, .flags = whole.flags });
        try check.initialize(p, v, .copy, got, w[1]);
        u.decl(v).flags.defined = true;
        _ = try u.stack.add(v);
        _ = try u.declare(.{ .kind = .binding, .name = w[0], .loc = w[1], .scope = p.scope, .a = v, .b = by_reference, .flags = .{ .static = whole.flags.static }, .ty = element });
    }
    const l = try u.makeList(u.stack.from(made));
    u.decl(hidden).b = l;
}

/// Member `name` of `std::outer<args>`.
fn insideOf(p: *Parser, outer: []const u8, args: []const types.Arg, name: []const u8, where: u32) Error!u32 {
    const u = p.u;
    const f = try lookup.inNamespace(u, u.std_scope, try u.symbols.intern(outer), lookup.anything, .any);
    const d = f.one(u);
    u.stack.len = f.mark;
    if (d == none or u.decl(d).kind != .template) return p.failAt(where, "taking a tuple apart needs <tuple>", none);
    const ty = try template.typeFor(p, d, try u.types.list(args), where) orelse return p.failAt(where, "taking a tuple apart needs <tuple>", none);
    const c = u.classType(ty) orelse return p.failAt(where, "taking a tuple apart needs <tuple>", none);
    try template.complete(p, c, where);
    const m = try lookup.inClass(u, c, try u.symbols.intern(name), .any);
    const r = m.one(u);
    u.stack.len = m.mark;
    if (r == none) return p.failAt(where, "'{s}' does not say how a tuple is taken apart", u.decl(c).name);
    return r;
}

/// `x.get<i>()` or `get<i>(x)` of the variable, which is moved from unless it is an lvalue reference.
fn get(p: *Parser, hidden: u32, number: types.Arg, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const args = try t.list(&.{number});
    const name = try u.symbols.intern("get");
    var e = try check.nameOf(p, hidden, where);
    if (t.kind(u.decl(hidden).ty) != .lref) e = try p.make(.{ .op = .cast, .sub = @backingInt(unit.CastKind.implicit), .a = e, .ty = u.tree(e).ty, .category = .xvalue, .loc = where, .flags = .{ .checked = true } });
    const class = u.classType(u.tree(e).ty).?;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    _ = try lookup.inClass(u, class, name, .any);
    // Only a template that begins with a number counts.
    var own = false;
    for (u.stack.from(mark)) |d| {
        if (u.decl(d).kind != .template) continue;
        const x = u.templateOf(d);
        own = own or (x.nparams != 0 and u.template_params.at(x.params).kind == .value);
    }
    if (own) {
        const f = try convert.resolve(p, .{ .candidates = u.stack.from(mark), .explicit_args = args, .args = &.{}, .object = e, .where = where }, name);
        return check.callMember(p, e, false, f, &.{}, where);
    }
    const callee = try p.make(.{ .op = .overloads, .a = none, .b = args, .c = name, .ty = .basic(.overloaded), .loc = where });
    const c = try p.make(.{ .op = .call, .a = callee, .b = try u.makeList(&.{e}), .loc = where });
    try check.settle(p, c);
    return c;
}
