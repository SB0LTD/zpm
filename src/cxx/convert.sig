//! @zpm/cxx: conversions and the choice between overloaded functions ([over]).
//!
//! `sequence` says how an expression would become a type and how good that is, without changing
//! anything; `apply` does it. `resolve` picks the function of a call and converts the arguments.
//!
//! Access is asked about when the choice is made (access.sig): it has no part in it. Conversion function templates are not candidates.

const std = @import("std");
const access = @import("access.sig");
const base = @import("base.sig");
const lex = @import("lex.sig");
const site_ = @import("site.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lambdas = @import("lambda.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const classes = @import("class.sig");
const template = @import("template.sig");
const traits = @import("traits.sig");
const constraints = @import("constraints.sig");
const vectors = @import("vectors.sig");
const deduce = @import("deduce.sig");
const constant = @import("constant.sig");
const layout = @import("layout.sig");
const check = @import("check.sig");
const rules = @import("rules.sig");
const number_table = @import("number_table.sig");
const gnu = @import("gnu.sig");
const objc = @import("objc.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Parser = parser.Parser;
const Type = types.Type;

pub const Rank = enum(u8) { exact, promotion, conversion, user, ellipsis, bad };

pub const Conv = struct {
    rank: Rank = .bad,
    /// A pointer or member pointer to bool loses against the others of its rank.
    to_bool: bool = false,
    /// How many steps up to a base; conversions to void* are the farthest.
    up: u8 = 0,
    binds: enum(u8) { no, lref, rref } = .no,
    /// A reference that a temporary of another type is made for.
    temporary: bool = false,
    /// The object of a call of a member function without `&` or `&&`.
    plain_object: bool = false,
    /// `{...}` that becomes a std::initializer_list.
    init_list: bool = false,
    /// What it ends in: compared for the qualifiers a reference or pointer adds.
    to: Type = types.no_type,
    /// The constructor or conversion function of a user-defined conversion; the rank of what follows it.
    by: u32 = none,
    then: Rank = .exact,
    /// One that only C has: rules.sig.
    loose: ?rules.Loose = null,
    /// `&error` where a function wants to leave an object: objc.writesBack.
    write_back: bool = false,

    pub fn good(c: Conv) bool {
        return c.rank != .bad;
    }
};

pub const How = struct {
    /// Constructors and conversion functions may take part.
    user: bool = true,
    /// Explicit ones too.
    explicit: bool = false,
};

pub fn isNullConstant(p: *const Parser, e: u32) bool {
    var t = p.u.tree(e);
    while (t.op == .paren) t = p.u.tree(t.a);
    return t.op == .int and exprs.integerOf(t) == 0 and p.u.types.isInteger(t.ty) and p.u.types.kind(t.ty) != .bool;
}

fn isScoped(p: *const Parser, t: Type) bool {
    return p.u.types.kind(t) == .enum_ and p.u.decl(p.u.types.node(t).b).flags.constexpr;
}

/// Steps from class `from` up to `to`; null when it is no base.
fn depthOf(p: *const Parser, from: u32, to: u32) ?u8 {
    if (from == to) return 0;
    var best: ?u8 = null;
    for (p.u.basesOf(from)) |b| if (depthOf(p, b.class, to)) |n| {
        const m = n +| 1;
        if (best == null or m < best.?) best = m;
    };
    return best;
}

/// The class behind `t` completed if that is possible, for its bases and members.
pub fn needClass(p: *Parser, t: Type, where: u32) Error!?u32 {
    const c = p.u.classType(t) orelse return null;
    const x = p.u.classOf(c);
    if (!x.complete and !x.being_defined) try template.tryComplete(p, c, where);
    return c;
}

fn baseSteps(p: *Parser, from: Type, to: Type, where: u32) Error!?u8 {
    const b = p.u.classType(to) orelse return null;
    const d = try needClass(p, from, where) orelse return null;
    if (d == b) return 0;
    return depthOf(p, d, b);
}

/// Whether two types differ only in qualifiers below the top, and `to` may have what it adds.
fn qualifies(p: *Parser, from: Type, to: Type) bool {
    const t = &p.u.types;
    var a = from;
    var b = to;
    // Above the first level that differs everything must be const.
    var all_const = true;
    while (true) {
        const k = t.kind(a);
        if (a.sameBare(b)) return true;
        if (k != t.kind(b)) return false;
        switch (k) {
            .pointer, .member_ptr => if (k == .member_ptr and t.node(a).b != t.node(b).b) return false,
            .array => if (t.node(a).b != t.node(b).b and !t.node(b).flags.unknown) return false,
            // A function that does not throw is also one that may.
            .func => return t.same(a.bare(), b.bare()) or isNoexceptOf(p, a, b),
            else => return false,
        }
        a = t.node(a).a;
        b = t.node(b).a;
        const x = t.cvOf(a);
        const y = t.cvOf(b);
        if (!y.covers(x) or objc.ownersDiffer(p.u, a, b)) return false;
        if (x.is_const != y.is_const or x.is_volatile != y.is_volatile) {
            if (!all_const) return false;
        }
        all_const = all_const and y.is_const;
    }
}

fn isNoexceptOf(p: *const Parser, from: Type, to: Type) bool {
    const t = &p.u.types;
    const a = t.node(from);
    const b = t.node(to);
    return a.flags.noexcept and !b.flags.noexcept and t.same(a.a, b.a) and a.b == b.b and a.cv == b.cv and a.flags.variadic == b.flags.variadic and a.flags.ref == b.flags.ref and a.convention == b.convention;
}

/// Conversions between types that are no classes: `from` has decayed already.
fn standard(p: *Parser, e: u32, from: Type, to: Type, where: u32) Error!Conv {
    var c = try strict(p, e, from, to, where);
    if (c.good() or !p.u.options.c) return c;
    const t = &p.u.types;
    c.loose = rules.loosely(p, t.valueOf(from).bare(), t.valueOf(to).bare()) orelse return c;
    c.rank = .conversion;
    return c;
}
fn strict(p: *Parser, e: u32, from_: Type, to_: Type, where: u32) Error!Conv {
    const t = &p.u.types;
    // An _Atomic object is read, and what is written to one becomes its value first.
    const from = t.valueOf(from_).bare();
    const to = t.valueOf(to_).bare();
    const f = t.kind(from);
    const k = t.kind(to);
    var c: Conv = .{ .to = to_ };
    if (from.sameBare(to)) {
        c.rank = .exact;
        return c;
    }
    const enum_from = f == .enum_;
    if (enum_from and isScoped(p, from)) return c;
    if (vectors.isWide(t, from) or vectors.isWide(t, to)) {
        c.rank = try vectors.conversion(p, from, to);
        return c;
    }
    if (t.isArithmetic(to)) {
        if (t.isArithmetic(from) or enum_from) {
            const promoted = try check.promoted(p, from);
            const is_promotion = (t.isInteger(from) or enum_from) and promoted.sameBare(to) and !promoted.sameBare(from);
            const float_up = (f == .float and k == .double) or (f == .fp16 and k == .float);
            c.rank = if (is_promotion or float_up) .promotion else .conversion;
            return c;
        }
        if (k == .bool and (f == .pointer or f == .member_ptr)) {
            c.rank = .conversion;
            c.to_bool = true;
        }
        return c;
    }
    switch (k) {
        .pointer => {
            if (f == .nullptr or isNullConstant(p, e)) {
                c.rank = .conversion;
                return c;
            }
            if (f != .pointer) return c;
            if (p.u.options.objc) if (objc.fit(p.u, from, to)) |how| {
                if (how == .unrelated and !p.u.options.c) return c;
                c.rank = if (how == .exact) .exact else .conversion;
                // `id` is as far as void*.
                if (how == .up and objc.isId(p.u, to)) c.up = 255;
                c.loose = .{ .warning = if (how == .unrelated) "this object becomes one of another class" else "" };
                return c;
            };
            const a = t.pointee(from);
            const b = t.pointee(to);
            if (qualifies(p, from, to)) {
                c.rank = .exact;
                return c;
            }
            if (objc.writesBack(p.u, a, b)) {
                c.rank = .conversion;
                c.write_back = true;
                return c;
            }
            if (!t.cvOf(b).covers(t.cvOf(a))) return c;
            if (t.kind(b) == .void and t.kind(a) != .func) {
                c.rank = .conversion;
                c.up = 255;
                return c;
            }
            if (try baseSteps(p, a, b, where)) |n| {
                c.rank = .conversion;
                c.up = n;
            }
        },
        .nullptr => if (isNullConstant(p, e)) {
            c.rank = .conversion;
        },
        .member_ptr => {
            if (f == .nullptr or isNullConstant(p, e)) {
                c.rank = .conversion;
                return c;
            }
            if (f != .member_ptr) return c;
            if (qualifies(p, from, to)) {
                c.rank = .exact;
                return c;
            }
            // From a member of a base to one of the derived class.
            if (!t.node(from).a.sameBare(t.node(to).a)) return c;
            if (try baseSteps(p, t.memberClass(to), t.memberClass(from), where)) |n| {
                c.rank = .conversion;
                c.up = n;
            }
        },
        else => {},
    }
    return c;
}

/// How expression `e` would become a `to` when it initializes a parameter or variable.
pub fn sequence(p: *Parser, e: u32, to: Type, how: How) Error!Conv {
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e).*;
    if (x.op == .braced) return fromBraces(p, e, to, how);
    if (t.kind(x.ty) == .overloaded) {
        if (try pickByType(p, e, to)) |_| return .{ .rank = .exact, .to = to, .binds = if (t.kind(to) == .lref) .lref else if (t.kind(to) == .rref) .rref else .no };
        // `if (weak_function)`
        if (t.kind(to) == .bool and isOneFunction(p, e)) return .{ .rank = .conversion, .to = to };
        // In C it may also become a `void *` or a pointer to another function.
        if (u.options.c and isOneFunction(p, e)) return sequence(p, try check.single(p, e), to, how);
        return .{};
    }
    if (readsAtomic(p, &x, to)) return sequence(p, try rvalue(p, e), to, how);
    if (t.isRef(to)) return reference(p, e, to, how);
    if (isAtomicClass(p, to)) {
        var c = try sequence(p, e, t.node(to).a.bare(), how);
        c.to = to;
        return c;
    }
    if (t.kind(to) == .record) {
        if (u.options.c and try gnu.memberFor(p, e, to) != none) return .{ .rank = .conversion, .to = to };
        if (try baseSteps(p, x.ty, to, x.loc)) |n| return .{ .rank = if (n == 0) .exact else .conversion, .up = n, .to = to };
        return if (how.user) userDefined(p, e, to, how) else .{};
    }
    if (t.kind(x.ty) == .record) return if (how.user) userDefined(p, e, to, how) else .{};
    if (t.kind(x.ty) == .void or t.kind(to) == .void) return .{};
    var c = try standard(p, e, try t.decay(x.ty), to.bare(), x.loc);
    // Only direct initialization makes a bool of nullptr.
    if (!c.good() and how.explicit and t.kind(x.ty) == .nullptr and t.kind(to) == .bool) c.rank = .conversion;
    return c;
}

fn isAtomicClass(p: *const Parser, ty: Type) bool {
    const t = &p.u.types;
    return t.kind(ty) == .atomic and t.kind(t.node(ty).a) == .record;
}

/// Whether `x` is an _Atomic class of which the value is wanted, not the object.
fn readsAtomic(p: *const Parser, x: *const unit.Tree, to: Type) bool {
    return x.category != .prvalue and isAtomicClass(p, x.ty) and !p.u.types.deref(to).sameBare(x.ty);
}

/// [dcl.init.ref]
fn reference(p: *Parser, e: u32, to: Type, how: How) Error!Conv {
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e).*;
    const r = t.node(to).a;
    const is_l = t.kind(to) == .lref;
    var c: Conv = .{ .to = to, .binds = if (is_l) .lref else .rref };
    const cv_from = t.cvOf(x.ty);
    const cv_to = t.cvOf(r);
    // Related: the same class or a base, or types that differ in qualifiers.
    const same = t.same(try t.withoutCv(x.ty), try t.withoutCv(r));
    const steps: ?u8 = if (same) 0 else try baseSteps(p, x.ty, r, x.loc);
    const similar = steps == null and (qualifies(p, x.ty.bare(), r.bare()) and t.kind(r) != .record);
    if (steps != null or similar) {
        const fits = cv_to.covers(cv_from) and !objc.ownersDiffer(u, cv_from, cv_to);
        const is_func = t.kind(x.ty) == .func;
        const direct = if (is_l) x.category == .lvalue else (x.category != .lvalue or is_func);
        if (direct and fits) {
            c.rank = if (steps != null and steps.? > 0) .conversion else .exact;
            c.up = steps orelse 0;
            return c;
        }
        // const T& takes everything that is a T.
        if (is_l and cv_to.is_const and !cv_to.is_volatile and x.category != .lvalue and fits) {
            c.rank = if (steps != null and steps.? > 0) .conversion else .exact;
            c.up = steps orelse 0;
            return c;
        }
        if (steps != null) return .{};
    }
    if (how.user and t.kind(x.ty) == .record) {
        // A conversion function that gives a reference that fits.
        const v = try userDefined(p, e, to, how);
        if (v.good()) return v;
    }
    if (is_l and !(cv_to.is_const and !cv_to.is_volatile)) return .{};
    // A temporary.
    var v = try sequence(p, e, r.bare(), how);
    if (!v.good()) return .{};
    v.binds = c.binds;
    v.temporary = true;
    v.to = to;
    return v;
}

fn fromBraces(p: *Parser, e: u32, to: Type, how: How) Error!Conv {
    const u = p.u;
    const t = &u.types;
    const xs = u.list(u.tree(e).b);
    const r = t.deref(to);
    if (t.kind(to) == .lref and !t.cvOf(r).is_const) return .{};
    var c: Conv = .{ .to = to };
    if (t.isRef(to)) {
        c.binds = if (t.kind(to) == .lref) .lref else .rref;
        c.temporary = true;
    }
    if (try needClass(p, r, u.tree(e).loc)) |class| {
        if (traits.initializerListOf(p, class)) |item| {
            // As bad as its worst element.
            c.rank = .exact;
            c.init_list = true;
            for (xs) |x| {
                const one = try sequence(p, x, item, .{ .user = how.user });
                if (@backingInt(one.rank) > @backingInt(c.rank)) c.rank = one.rank;
            }
            return c;
        }
        if (!u.classOf(class).complete) return .{};
        if (u.classOf(class).aggregate) {
            // Whether all of it fits is only seen when it is done.
            c.rank = .user;
            if (xs.len == 1 and u.tree(xs[0]).op != .braced and u.tree(xs[0]).op != .designated) {
                const one = try sequence(p, xs[0], r.bare(), .{ .user = false });
                if (one.good()) return one;
            }
            if (!try fitsAggregate(p, class, xs)) return .{};
            return c;
        }
        if (!how.user) return .{};
        const f = try constructorFor(p, class, xs, .{ .braces = true, .explicit = true, .nested = true }, u.tree(e).loc);
        if (f == none) return .{};
        c.rank = .user;
        c.by = f;
        return c;
    }
    if (t.kind(r) == .array and !t.node(r).flags.by_expr) {
        const inner = t.kind(t.node(r).a) == .array or t.kind(t.node(r).a) == .record;
        if (!t.node(r).flags.unknown and xs.len > t.arrayLen(r) and !inner) return .{};
        c.rank = .exact;
        if (xs.len == 1 and u.tree(xs[0]).op == .string and isCharacter(p, t.node(r).a)) return c;
        // As bad as its worst element.
        for (xs) |x| {
            if (inner and u.tree(x).op != .braced) {
                // It may be the first of several that make one element.
                c.rank = .conversion;
                continue;
            }
            const one = try sequence(p, x, t.node(r).a, .{ .user = how.user });
            if (@backingInt(one.rank) > @backingInt(c.rank)) c.rank = one.rank;
            if (!one.good()) return .{};
        }
        return c;
    }
    if (vectors.isWide(t, r) and xs.len != 0) {
        c.rank = .conversion;
        return c;
    }
    if (xs.len == 0) {
        c.rank = .exact;
        return c;
    }
    if (xs.len != 1 or u.tree(xs[0]).op == .braced) return .{};
    var one = try sequence(p, xs[0], r.bare(), how);
    one.to = to;
    one.binds = c.binds;
    return one;
}

/// A rough look: enough members, and scalars that can be converted.
fn fitsAggregate(p: *Parser, class: u32, xs: []const u32) Error!bool {
    const u = p.u;
    const n = u.classOf(class).nfields + u.classOf(class).nbases;
    // With braces left out there can be more elements than members.
    for (u.fieldsOf(class)) |f| if (u.types.kind(u.decl(f).ty) == .array or u.classType(u.decl(f).ty) != null) return true;
    if (xs.len > n) return false;
    if (u.classOf(class).nbases != 0) return true;
    for (xs, 0..) |x, i| {
        if (u.tree(x).op == .designated) return true;
        const c = try sequence(p, x, u.decl(u.fieldsOf(class)[i]).ty, .{});
        if (!c.good()) return false;
    }
    return true;
}

// ---- user-defined conversions ----

/// Pushes the conversion functions of a class and its bases on the stack.
fn conversionFunctions(p: *Parser, class: u32, name: Sym, to: Type, where: u32) Error!void {
    const u = p.u;
    var d = u.named(u.decl(class).inner, name);
    while (d != none) : (d = u.decl(d).next) {
        const t = u.target_of(d);
        if (u.decl(t).kind == .function) _ = try u.stack.add(t);
        if (u.decl(t).kind == .template) if (try deduce.deduceConversion(p, t, to, where)) |f| {
            _ = try u.stack.add(f);
        };
    }
    for (0..u.classOf(class).nbases) |i| try conversionFunctions(p, u.basesOf(class)[i].class, name, to, where);
}

fn userDefined(p: *Parser, e: u32, to: Type, how: How) Error!Conv {
    const u = p.u;
    const t = &u.types;
    const where = u.tree(e).loc;
    var best: Conv = .{};
    var ambiguous = false;
    var best_object: Conv = .{};
    if (!t.isRef(to)) if (try needClass(p, to, where)) |class| {
        if (!u.classOf(class).complete) return .{};
        const f = try constructorFor(p, class, &.{e}, .{ .explicit = how.explicit, .nested = true, .converting = true }, where);
        if (f != none) best = .{ .rank = .user, .to = to, .by = f };
    };
    if (try needClass(p, u.tree(e).ty, where)) |class| {
        const mark = u.stack.len;
        defer u.stack.len = mark;
        try conversionFunctions(p, class, try u.symbols.intern("operator "), to, where);
        for (0..u.stack.len - mark) |i| {
            const f = u.stack.items[mark + i];
            if (u.funcOf(f).explicit and !how.explicit) continue;
            const object = if (u.funcOf(f).explicit_this) try sequence(p, e, u.types.params_of(u.decl(f).ty)[0], .{ .user = false }) else try objectConv(p, f, u.tree(e), false);
            if (!object.good()) continue;
            const r = t.node(u.decl(f).ty).a;
            const after = try resultTo(p, r, to, where);
            if (!after.good()) continue;
            const c: Conv = .{ .rank = .user, .to = to, .by = f, .then = after.rank, .binds = after.binds, .up = after.up };
            if (!best.good()) {
                best = c;
                best_object = object;
                continue;
            }
            if (u.funcOf(best.by).role == .constructor) {
                ambiguous = true;
                continue;
            }
            const order = compare(p, &object, &best_object);
            const second = @as(i8, @intFromBool(@backingInt(after.rank) < @backingInt(best.then))) - @as(i8, @intFromBool(@backingInt(after.rank) > @backingInt(best.then)));
            // A function is preferred to one made from a template.
            var third = @as(i8, @intFromBool(u.decl(best.by).args != none)) - @as(i8, @intFromBool(u.decl(f).args != none));
            if (third == 0 and order == 0 and second == 0 and u.decl(f).args != none and f != best.by) {
                const own = u.decl(f).from;
                const other = u.decl(best.by).from;
                if (own != none and other != none and u.decl(own).kind == .template and u.decl(other).kind == .template) third = try deduce.moreSpecialized(p, own, other);
            }
            // That of a lambda which goes without saying.
            if (third == 0) if (lambdas.wayOf(u, f)) |mine| if (lambdas.wayOf(u, best.by)) |its| {
                third = @as(i8, @intFromBool(mine == .usual)) - @as(i8, @intFromBool(its == .usual));
            };
            const total = if (order != 0) order else if (second != 0) second else third;
            if (total > 0) {
                best = c;
                best_object = object;
                ambiguous = false;
            } else if (total == 0) ambiguous = true;
        }
    }
    if (ambiguous) return .{};
    return best;
}

/// How a value of type `r` (a function's result) becomes `to`, without more user conversions.
fn resultTo(p: *Parser, r: Type, to: Type, where: u32) Error!Conv {
    const t = &p.u.types;
    const probe = try p.make(.{
        .op = .nothing,
        .ty = t.deref(r),
        .category = switch (t.kind(r)) {
            .lref => .lvalue,
            .rref => .xvalue,
            else => .prvalue,
        },
        .loc = where,
        .flags = .{ .checked = true },
    });
    const c = try sequence(p, probe, to, .{ .user = false });
    // A temporary for a reference would be a second conversion only for lvalues that must be the thing itself.
    if (c.temporary and t.kind(to) == .lref and !t.cvOf(t.deref(to)).is_const) return .{};
    return c;
}

// ---- comparing ----

/// Above 0: `a` is better; below: `b`; 0: neither.
pub fn compare(p: *Parser, a: *const Conv, b: *const Conv) i8 {
    const t = &p.u.types;
    if (a.init_list != b.init_list and a.rank != .bad and b.rank != .bad) return if (a.init_list) 1 else -1;
    if (a.rank != b.rank) return if (@backingInt(a.rank) < @backingInt(b.rank)) 1 else -1;
    if (a.rank == .user) {
        if (a.by != b.by) return 0;
        // `x = {1, 2}` of an aggregate: a copy and a move are made from the same object.
        if (a.by == none and (a.to == types.no_type or b.to == types.no_type or !t.deref(a.to).sameBare(t.deref(b.to)))) return 0;
        if (a.then != b.then) return if (@backingInt(a.then) < @backingInt(b.then)) 1 else -1;
    }
    // What only C converts is the last choice.
    if ((a.loose == null) != (b.loose == null)) return if (a.loose == null) 1 else -1;
    if (a.to_bool != b.to_bool) return if (b.to_bool) 1 else -1;
    if (a.up != b.up and a.rank == .conversion) return if (a.up < b.up) 1 else -1;
    // An rvalue prefers &&; a function name &.
    if (a.binds != .no and b.binds != .no and !a.plain_object and !b.plain_object and a.binds != b.binds) {
        const functions = t.kind(t.deref(a.to)) == .func and t.kind(t.deref(b.to)) == .func;
        return if ((a.binds == .rref) != functions) 1 else -1;
    }
    // Fewer qualifiers added.
    if (a.to != types.no_type and b.to != types.no_type and a.to != b.to) {
        const x = t.deref(a.to);
        const y = t.deref(b.to);
        if (t.isRef(a.to) and t.isRef(b.to)) {
            const same = t.same(t.withoutCv(x) catch x, t.withoutCv(y) catch y);
            const cx = t.cvOf(x);
            const cy = t.cvOf(y);
            if (same) {
                if (cy.covers(cx) and !cx.covers(cy)) return 1;
                if (cx.covers(cy) and !cy.covers(cx)) return -1;
            }
        } else if (!t.isRef(a.to) and !t.isRef(b.to) and t.kind(x) == .pointer and t.kind(y) == .pointer) {
            const xy = qualifies(p, x, y);
            const yx = qualifies(p, y, x);
            if (xy and !yx) return 1;
            if (yx and !xy) return -1;
        }
    }
    return 0;
}

// ---- resolution ----

/// The conversion of the object of a call to what member function `f` takes.
fn objectConv(p: *Parser, f: u32, object: *const unit.Tree, arrow: bool) Error!Conv {
    const u = p.u;
    const t = &u.types;
    if (u.decl(f).flags.static) return .{ .rank = .exact };
    const n = t.node(u.decl(f).ty).*;
    const ty = if (arrow) t.pointee(object.ty) else object.ty;
    const category: unit.Category = if (arrow) .lvalue else object.category;
    const class = u.memberOf(f).?;
    const wants = try t.withCv(u.decl(class).ty, n.cv & 1 != 0, n.cv & 2 != 0);
    if (!wants.covers(ty)) return .{};
    if (n.flags.ref == .r and category == .lvalue) return .{};
    if (n.flags.ref == .l and category != .lvalue and !(wants.is_const and !wants.is_volatile)) return .{};
    const own = u.classType(ty) orelse return .{};
    const up = depthOf(p, own, class) orelse return .{};
    return .{
        // using-declarations bring base functions down: they count as the class's own.
        .rank = .exact,
        .up = up,
        .binds = if (n.flags.ref == .r) .rref else .lref,
        .plain_object = n.flags.ref == .none,
        .to = if (n.flags.ref == .r) try t.rref(wants) else try t.lref(wants),
    };
}

/// Whether a using-declaration in `class` names `d`, a member of a base: it counts as the class's own.
fn broughtDown(u: *const unit.Unit, class: u32, d: u32) bool {
    var x = u.named(u.decl(class).inner, u.decl(d).name);
    while (x != none) : (x = u.decl(x).next) if (u.decl(x).kind == .using_shadow and u.decl(x).a == d) return true;
    return false;
}

const Candidate = struct {
    decl: u32,
    /// The template it was made from, or none.
    from: u32,
    /// Its conversions in `Parser.convs`: the object's first when there is one.
    convs: u32,
    viable: bool,
};

pub const Call = struct {
    /// Functions and function templates.
    candidates: []const u32,
    /// So many of them, the first, are member functions for an operator: the first argument is their object.
    members: usize = 0,
    /// Written template arguments, or none.
    explicit_args: types.Args = none,
    args: []const u32,
    /// The object of a member call, or none.
    object: u32 = none,
    arrow: bool = false,
    where: u32,
    /// How the arguments may be converted.
    how: How = .{},
    /// Constructors: explicit ones are left out.
    no_explicit: bool = false,
    /// `T(x)`, `T{x}`: explicit conversion functions of x that give a T count too, [over.match.copy].
    direct: bool = false,
    /// More candidates that are no declarations: check.sig's built-in operators. One conversion per
    /// argument in `Parser.convs` from here, `args.len` each.
    builtin: u32 = none,
    builtins: u32 = 0,
    /// Guides for a class by the name of this alias.
    alias: ?deduce.Alias = null,
};

pub const Result = union(enum) {
    none,
    ambiguous,
    decl: u32,
    /// Number of the built-in candidate.
    builtin: u32,
};

/// Whether function or function template `d` takes its object as the first parameter.
fn takesObject(u: *const unit.Unit, d: u32) bool {
    const f = if (u.decl(d).kind == .template) u.templateOf(d).pattern else d;
    return f != none and u.decl(f).kind == .function and u.funcOf(f).explicit_this;
}

/// The object of a member call as an argument: `*object` after `->`.
pub fn objectOf(p: *Parser, object: u32, arrow: bool) Error!u32 {
    if (!arrow) return object;
    const v = try rvalue(p, object);
    const x = p.u.tree(v).*;
    return p.make(.{ .op = .unary, .sub = @backingInt(lex.Kind.star), .a = v, .ty = p.u.types.pointee(x.ty), .category = .lvalue, .loc = x.loc, .flags = .{ .checked = true } });
}

/// Parameters of a function that a call with `n` arguments, the object not counted, can leave out have defaults.
fn takes(p: *const Parser, f: u32, n: usize) bool {
    const u = p.u;
    const params = u.paramsOf(f);
    const first: usize = @intFromBool(u.funcOf(f).explicit_this);
    const flags = u.types.node(u.decl(f).ty).flags;
    if (n + first > params.len and !flags.variadic and !flags.unknown) return false;
    if (n + first < params.len) for (params[n + first ..]) |x| {
        if (u.decl(x).init_tokens.empty() and u.decl(x).init == none) return false;
    };
    return true;
}

/// Whether constructor `f` copies or moves an object, to be made from `e` of another class first.
fn fromOther(p: *const Parser, f: u32, to: Type, e: u32) bool {
    const u = p.u;
    const own = u.memberOf(f) orelse return false;
    if (u.funcOf(f).role != .constructor or !u.types.isRef(to)) return false;
    const c = u.classType(u.tree(e).ty) orelse return false;
    return c != own and u.classType(u.types.deref(to)) == own;
}

pub fn choose(p: *Parser, c: Call) Error!Result {
    const u = p.u;
    var list: [160]Candidate = undefined;
    var n: usize = 0;
    const convs = p.convs.len;
    defer p.convs.len = convs;
    // Conversions tried here say nothing.
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    const width: u32 = @intCast(c.args.len + 1);
    // The arguments for functions that take the object as one; made when there is such a function.
    var with_object: []const u32 = &.{};
    const stack = u.stack.len;
    defer u.stack.len = stack;
    for (0..c.candidates.len) |ci| {
        const d = c.candidates[ci];
        // The object of a member that is an operator is no argument for it.
        const skip: usize = @intFromBool(ci < c.members);
        const behind = c.args[skip..];
        const explicit = takesObject(u, d);
        if (explicit and with_object.len == 0) {
            if (skip != 0) {
                with_object = c.args;
            } else {
                if (c.object == none) continue;
                _ = try u.stack.add(try objectOf(p, c.object, c.arrow));
                _ = try u.stack.addAll(c.args);
                with_object = u.stack.from(stack);
            }
        }
        var f = d;
        var from: u32 = none;
        if (u.decl(d).kind == .template) {
            from = d;
            f = try deduce.deduceCall(p, d, c.explicit_args, if (explicit) with_object else behind, c.where, c.alias) orelse continue;
        } else if (c.explicit_args != none) continue;
        if (u.decl(f).kind != .function) continue;
        if (!takes(p, f, behind.len)) continue;
        if (u.decl(f).flags.hidden and u.funcOf(f).implicit) continue;
        if (c.no_explicit and u.funcOf(f).explicit) continue;
        if (!try traits.constraintsHold(p, f)) continue;
        if (c.alias) |a| if (!try deduce.fitsAlias(p, a, u.types.node(u.decl(f).ty).a, c.where)) continue;
        const at = p.convs.len;
        var good = true;
        const has_object = c.object != none and u.memberOf(f) != null and u.funcOf(f).role != .constructor;
        const by_param: Conv = if (explicit) try sequence(p, with_object[0], u.types.params_of(u.decl(f).ty)[0], .{}) else .{};
        const object: Conv = if (explicit and skip == 0) by_param else if (has_object) try objectConv(p, f, u.tree(c.object), c.arrow) else .{ .rank = .exact };
        // A member function named without an object: static, or an error the caller tells of.
        good = object.good();
        _ = try p.convs.add(object);
        if (skip != 0) {
            var own: Conv = if (explicit) by_param else if (u.memberOf(f) != null) try objectConv(p, f, u.tree(c.args[0]), false) else .{};
            // Beside functions that are no members: the object of a base is a conversion as for them.
            if (!explicit and own.good() and own.up != 0 and !broughtDown(u, u.classType(u.tree(c.args[0]).ty).?, d)) own.rank = .conversion;
            good = own.good();
            _ = try p.convs.add(own);
        }
        for (behind, 0..) |a, i| {
            const params = u.types.params_of(u.decl(f).ty)[@intFromBool(explicit)..];
            const how: How = if (c.direct and c.args.len == 1 and i < params.len and fromOther(p, f, params[i], a)) .{ .user = c.how.user, .explicit = true } else c.how;
            const one: Conv = if (!good) .{} else if (i < params.len) try sequence(p, a, params[i], how) else .{ .rank = .ellipsis };
            good = good and one.good();
            _ = try p.convs.add(one);
        }
        if (good) good = try constant.enabled(p, f, behind);
        if (!good) {
            p.convs.len = at;
            continue;
        }
        // The same function twice: through a using-declaration, or by its arguments.
        var twice = false;
        for (list[0..n]) |o| twice = twice or o.decl == f;
        if (twice) continue;
        if (n == list.len) return error.NoSpace;
        list[n] = .{ .decl = f, .from = from, .convs = at, .viable = true };
        n += 1;
    }
    for (0..c.builtins) |i| {
        if (n == list.len) return error.NoSpace;
        const at = try p.convs.add(.{ .rank = .exact });
        for (0..c.args.len) |k| _ = try p.convs.add(p.convs.at(c.builtin + @as(u32, @intCast(i * c.args.len + k))).*);
        list[n] = .{ .decl = none, .from = @intCast(i), .convs = at, .viable = true };
        n += 1;
    }
    if (n == 0) return .none;
    var best: usize = 0;
    for (1..n) |i| if (try better(p, &list[i], &list[best], width)) {
        best = i;
    };
    for (0..n) |i| if (i != best and !try better(p, &list[best], &list[i], width)) return .ambiguous;
    if (list[best].decl == none) return .{ .builtin = list[best].from };
    return .{ .decl = list[best].decl };
}

fn better(p: *Parser, a: *const Candidate, b: *const Candidate, width: u32) Error!bool {
    const u = p.u;
    var wins = false;
    for (0..width) |i| {
        const k: u32 = @intCast(i);
        const order = compare(p, p.convs.at(a.convs + k), p.convs.at(b.convs + k));
        if (order < 0) return false;
        wins = wins or order > 0;
    }
    if (wins) return true;
    // A program's function is better than a built-in operator, a function than a template's.
    if (a.decl == none or b.decl == none) return b.decl == none and a.decl != none;
    // The one with more conditions.
    const own = u.list(u.funcOf(a.decl).conditions).len;
    const others = u.list(u.funcOf(b.decl).conditions).len;
    if (own != others) return own > others;
    if ((a.from == none) != (b.from == none)) return a.from == none;
    // A member and another function have different parameters.
    if ((u.memberOf(a.decl) == null) != (u.memberOf(b.decl) == null)) return false;
    if (a.from != none) {
        const order = try deduce.moreSpecialized(p, a.from, b.from);
        if (order != 0) return order > 0;
    }
    // A constructor of the class hides the inherited one.
    const x = u.funcOf(a.decl);
    const y = u.funcOf(b.decl);
    if (x.role == .constructor and y.role == .constructor and (u.decl(a.decl).a == none) != (u.decl(b.decl).a == none)) return u.decl(a.decl).a == none;
    if (x.role == .guide and y.role == .guide) {
        const m = guideKind(u, a.from);
        const n = guideKind(u, b.from);
        if (m != n) return m < n;
    }
    return a.from == none and try constraints.compareFunctions(p, a.decl, b.decl) > 0;
}

/// [over.match.best]: which of two guides that fit alike is taken. First those of the program, then
/// the copy of the class, then those of constructors, templates last.
fn guideKind(u: *const unit.Unit, t: u32) u8 {
    if (t == none) return 0;
    const x = u.templateOf(t);
    if (x.guides == none) return 0;
    if (x.tokens.empty() and !x.aggregate and u.funcOf(x.pattern).nparams == 1) return 1;
    return if (x.nparams == u.templateOf(x.guides).nparams) 2 else 3;
}

/// The function of a call, or an error that names it.
pub fn resolve(p: *Parser, c: Call, name: Sym) Error!u32 {
    const r = try choose(p, c);
    switch (r) {
        .none => return p.failAt(c.where, if (c.candidates.len == 1) "'{s}' cannot be called with these arguments" else "no function '{s}' can be called with these arguments", name),
        .ambiguous => return p.failAt(c.where, "the call of '{s}' is ambiguous", name),
        .builtin => unreachable,
        .decl => |f| {
            if (p.u.funcOf(f).deleted) return p.failAt(c.where, "'{s}' is deleted", name);
            return f;
        },
    }
}

/// The arguments converted to the parameters of `f`, default arguments added: a list.
pub fn arguments(p: *Parser, f: u32, ty: Type, args: []const u32, where: u32) Error!u32 {
    const u = p.u;
    const mark = u.stack.len;
    const n = u.types.params_of(ty).len;
    for (args, 0..) |a, i| {
        const e = if (i < n) try into(p, a, u.types.params_of(ty)[i], .{}) else try promotedArgument(p, a);
        _ = try u.stack.add(e);
    }
    if (args.len < n) {
        if (f == none) return p.failAt(where, "this call has too few arguments", none);
        for (args.len..n) |i| {
            const x = u.paramsOf(f)[i];
            if (try defaultArgument(p, f, x, where)) |e| {
                _ = try u.stack.add(e);
                continue;
            }
            _ = try u.stack.add(try p.make(.{ .op = .default_arg, .a = x, .ty = u.types.deref(u.decl(x).ty), .category = if (u.types.kind(u.decl(x).ty) == .lref) .lvalue else if (u.types.kind(u.decl(x).ty) == .rref) .xvalue else .prvalue, .loc = where, .flags = .{ .checked = true } }));
        }
    } else if (args.len > n and !u.types.node(ty).flags.variadic) return p.failAt(where, "this call has too many arguments", none);
    return u.popList(mark);
}

/// [expr.call]: what passes through `...`.
pub fn promotedArgument(p: *Parser, given: u32) Error!u32 {
    const t = &p.u.types;
    const e = if (isOneFunction(p, given)) try check.single(p, given) else given;
    const x = p.u.tree(e);
    if (x.op == .braced or t.kind(x.ty) == .overloaded) return p.failAt(x.loc, "this cannot be passed through '...'", none);
    if (t.kind(x.ty) == .record) {
        const c = try needClass(p, x.ty, x.loc);
        if (!p.u.classOf(c.?).trivial_copy) return p.failAt(x.loc, "only trivial objects can be passed through '...'", none);
        // The function gets a copy, as for a parameter.
        if (x.category == .prvalue) return e;
        return construct(p, x.ty.bare(), &.{e}, .{ .converting = true }, x.loc);
    }
    const d = t.unatomic(try t.decay(x.ty)).bare();
    const target = switch (t.kind(d)) {
        .float, .fp16, .float16 => Type.basic(.double),
        .nullptr => try t.pointer(.basic(.void)),
        else => if (t.isInteger(d) or (t.kind(d) == .enum_ and !isScoped(p, d))) try check.promoted(p, d) else d,
    };
    return into(p, e, target, .{});
}

/// Reads the default argument of parameter `x`, once: null. What it is for this call only when it
/// says where the call is: site.sig.
fn defaultArgument(p: *Parser, f: u32, x: u32, where: u32) Error!?u32 {
    const u = p.u;
    const d = u.decl(x);
    if (d.init != none) return null;
    if (d.init_tokens.empty()) return p.failAt(where, "this call has too few arguments", none);
    const range = d.init_tokens;
    const scope = if (d.b != none) d.b else d.scope;
    const saved = .{ p.class, p.this_type, p.function, p.pack, p.site };
    const uses = u.site_uses;
    if (p.site.loc == none) p.site = .{ .loc = where, .function = p.function };
    defer {
        p.site = saved[4];
        p.class = saved[0];
        p.this_type = saved[1];
        p.function = saved[2];
        p.pack = saved[3];
    }
    p.class = u.memberOf(f) orelse none;
    p.this_type = types.no_type;
    p.pack = .{ .bound = saved[3].bound };
    // It is read once for everybody, whoever asks first.
    const quiet = u.log.quiet;
    u.log.quiet = 0;
    defer u.log.quiet = quiet;
    const e = try decls.elsewhere(p, range, scope, u32, readDefault);
    const made = try into(p, e, u.decl(x).ty, .{});
    if (u.site_uses != uses) return made;
    u.decl(x).init = made;
    return null;
}
fn readDefault(p: *Parser) Error!u32 {
    return if (p.at(.l_brace)) exprs.bracedList(p) else exprs.assignment(p);
}

// ---- constructors ----

pub const Constructing = struct {
    braces: bool = false,
    explicit: bool = false,
    /// Inside another conversion: no user-defined conversions of the arguments.
    nested: bool = false,
    /// `T x = y`: conversion functions of y have been looked at.
    converting: bool = false,
    /// `T()`: without a constructor of the program's the object is zero.
    value: bool = false,
    /// It is a base: its class may be abstract.
    base: bool = false,
};

/// The constructor of `class` for these arguments, or none (also when it is ambiguous).
pub fn constructorFor(p: *Parser, class: u32, args: []const u32, how: Constructing, where: u32) Error!u32 {
    const r = try chooseConstructor(p, class, args, how, where);
    return if (r == .decl) r.decl else none;
}

fn chooseConstructor(p: *Parser, class: u32, args: []const u32, how: Constructing, where: u32) Error!Result {
    const u = p.u;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    var d = u.named(u.decl(class).inner, try decls.constructorName(p));
    while (d != none) : (d = u.decl(d).next) _ = try u.stack.add(d);
    var c: Call = .{ .candidates = u.stack.from(mark), .args = args, .where = where, .how = .{ .user = !how.nested or args.len > 1 }, .no_explicit = !how.explicit, .direct = how.explicit };
    if (how.braces and args.len != 0) {
        // Those that take a std::initializer_list come first, with the whole list.
        const lists = u.stack.len;
        for (mark..lists) |i| {
            const f = u.stack.items[i];
            if (u.decl(f).kind != .function) continue;
            const ps = u.types.params_of(u.decl(f).ty);
            if (ps.len == 0 or !takes(p, f, 1)) continue;
            const k = u.classType(u.types.deref(ps[0])) orelse continue;
            if (traits.initializerListOf(p, k) != null) _ = try u.stack.add(f);
        }
        if (u.stack.len > lists) {
            const whole = try p.make(.{ .op = .braced, .b = try u.makeList(args), .loc = where, .ty = .basic(.braced) });
            var first = c;
            first.candidates = u.stack.items[lists..u.stack.len];
            first.args = &.{whole};
            first.how = .{};
            const r = try choose(p, first);
            if (r != .none) return r;
        }
        c.candidates = u.stack.items[mark..lists];
    }
    return choose(p, c);
}

/// An object of class type made from arguments: a settled tree `construct`.
pub fn construct(p: *Parser, ty: Type, written: []const u32, how: Constructing, where: u32) Error!u32 {
    const u = p.u;
    const args = if (how.braces) try number_table.expanded(p, written) else written;
    const class = u.classType(ty).?;
    const c = u.classOf(class);
    if (!c.complete) try template.complete(p, class, where);
    if (c.abstract and !how.base) return p.failAt(where, "'{s}' has pure virtual functions: there are no objects of it", u.decl(class).name);
    if (how.braces and traits.initializerListOf(p, class) != null and !(args.len == 1 and u.tree(args[0]).ty.sameBare(ty))) {
        return listTo(p, try p.make(.{ .op = .braced, .b = try u.makeList(args), .loc = where, .ty = .basic(.braced) }), ty.bare());
    }
    if (how.braces and c.aggregate) {
        const same = args.len == 1 and u.tree(args[0]).op != .braced and u.tree(args[0]).op != .designated and (try sequence(p, args[0], ty.bare(), .{ .user = false })).good();
        if (!same) return aggregate(p, ty, args, where);
    }
    if (how.braces and args.len == 0) {
        // `T{}` calls the default constructor even when a list constructor exists.
        const f = try classes.special(p, class, .default_constructor);
        if (f != none and !u.funcOf(f).deleted) return constructed(p, f, ty, &.{}, where, how);
    }
    const r = try chooseConstructor(p, class, args, how, where);
    switch (r) {
        .decl => |f| {
            if (u.funcOf(f).deleted) return p.failAt(where, "this constructor of '{s}' is deleted", u.decl(class).name);
            return constructed(p, f, ty, args, where, how);
        },
        .ambiguous => return p.failAt(where, "more than one constructor of '{s}' fits", u.decl(class).name),
        else => {},
    }
    // Since C++20 an aggregate can be made with parentheses.
    if (c.aggregate and args.len != 0 and !how.converting and u.options.standard >= 20) return aggregate(p, ty, args, where);
    return p.failAt(where, "no constructor of '{s}' takes these arguments", u.decl(class).name);
}

fn constructed(p: *Parser, f: u32, ty: Type, args: []const u32, where: u32, how: Constructing) Error!u32 {
    const u = p.u;
    const braces = how.braces;
    // The list constructor gets the whole list.
    const ps = u.types.params_of(u.decl(f).ty);
    if (braces and ps.len != 0 and args.len != 0) if (u.classType(u.types.deref(ps[0]))) |k| if (traits.initializerListOf(p, k) != null) {
        const direct = args.len == 1 and u.tree(args[0]).ty.sameBare(u.decl(k).ty);
        if (!direct) {
            const whole = try p.make(.{ .op = .braced, .b = try u.makeList(args), .loc = where, .ty = .basic(.braced) });
            const l = try arguments(p, f, u.decl(f).ty, &.{whole}, where);
            return finish(p, f, ty, l, where, false, how.base);
        }
    };
    if (braces) for (args, 0..) |a, i| if (i < ps.len) try refuseNarrowing(p, a, u.types.params_of(u.decl(f).ty)[i]);
    if (how.explicit and args.len == 1 and ps.len != 0 and fromOther(p, f, ps[0], args[0])) {
        const other = try into(p, args[0], ps[0], .{ .explicit = true });
        return finish(p, f, ty, try arguments(p, f, u.decl(f).ty, &.{other}, where), where, false, how.base);
    }
    // [dcl.init.general]: zero first, unless the program wrote the constructor.
    const zeroed = args.len == 0 and (braces or how.value) and u.funcOf(f).synthesized and u.funcOf(f).defaulted;
    return finish(p, f, ty, try arguments(p, f, u.decl(f).ty, args, where), where, zeroed, how.base);
}
fn finish(p: *Parser, f: u32, ty: Type, args: u32, where: u32, zeroed: bool, is_base: bool) Error!u32 {
    // Who makes a whole object of another class has to be let in by that class, not only by a base.
    try access.ask(p, .{ .what = if (is_base) .base_constructor else .constructor, .d = f, .object = if (is_base) none else p.u.memberOf(f) orelse none, .where = where });
    check.want(p, f);
    return p.make(.{ .op = .construct, .a = f, .b = args, .ty = ty.bare(), .loc = where, .flags = .{ .checked = true, .alt = zeroed } });
}

// ---- aggregates ----

const Cursor = struct { items: []const u32, i: usize = 0 };

/// [dcl.init.aggr]: a tree `construct` with braces: one tree for every base and member, none
/// where nothing was given (zero, or the member's own initializer).
pub fn aggregate(p: *Parser, ty: Type, written: []const u32, where: u32) Error!u32 {
    if (p.u.types.kind(ty) == .array) if (try number_table.array(p, ty, written, where)) |e| return e;
    const args = try number_table.expanded(p, written);
    if (p.u.options.c or (p.u.types.kind(ty) == .array and rules.needsRules(p, args))) return rules.aggregate(p, ty, args, where);
    if (rules.needsRules(p, args)) return p.failAt(where, "designators inside of designators are not supported in C++", none);
    var c: Cursor = .{ .items = args };
    const e = try fill(p, ty, &c, where);
    if (c.i < args.len and p.u.tree(args[c.i]).op == .designated) return p.failAt(p.u.tree(args[c.i]).loc, "the members must be named in their order", none);
    if (c.i != args.len) return p.failAt(where, "there are more initializers than members", none);
    return e;
}

/// Whether the anonymous class or union `ty` has the member, or one inside it.
fn hasMember(u: *const unit.Unit, ty: Type, name: u32) bool {
    for (u.fieldsOf(u.classType(ty) orelse return false)) |f| {
        const x = u.decl(f);
        if (x.name == name or (x.flags.anonymous and hasMember(u, x.ty, name))) return true;
    }
    return false;
}

fn fill(p: *Parser, ty: Type, c: *Cursor, where: u32) Error!u32 {
    const u = p.u;
    const mark = u.stack.len;
    if (u.types.kind(ty) == .array) {
        const of = u.types.node(ty).a;
        const len = if (u.types.node(ty).flags.unknown) std.math.maxInt(u64) else u.types.arrayLen(ty);
        var n: u64 = 0;
        while (n < len and c.i < c.items.len) : (n += 1) _ = try u.stack.add(try next(p, of, c, where));
        const whole = if (u.types.node(ty).flags.unknown) try u.types.array(of, n) else ty;
        const l = try u.popList(mark);
        // The elements that are not given are made from `{}`.
        var rest: u32 = none;
        if (n < len and !u.types.node(ty).flags.unknown and u.classType(u.types.cvOf(of)) != null) {
            var nothing: Cursor = .{ .items = &.{} };
            rest = if (u.classType(of) != null) try construct(p, of, &.{}, .{ .braces = true }, where) else try fill(p, of, &nothing, where);
        }
        return p.make(.{ .op = .braced, .b = l, .c = rest, .ty = whole, .loc = where, .flags = .{ .checked = true } });
    }
    const class = u.classType(ty).?;
    const k = u.classOf(class).*;
    const designated = c.i < c.items.len and u.tree(c.items[c.i]).op == .designated;
    for (0..k.nbases) |i| {
        const b = u.bases.items[k.bases + i];
        const e = if (c.i < c.items.len and !designated) try next(p, b.ty, c, where) else try construct(p, b.ty, &.{}, .{ .braces = true }, where);
        _ = try u.stack.add(e);
    }
    var used: u32 = 0;
    for (0..k.nfields) |i| {
        const f = u.fieldsOf(class)[i];
        const x = u.decl(f).*;
        var e: u32 = none;
        // Bit-fields without a name are no members.
        const skipped = x.name == none and !x.flags.anonymous;
        const full = k.key == .@"union" and used != 0;
        if (!skipped and !full and c.i < c.items.len) {
            const item = u.tree(c.items[c.i]).*;
            if (designated) {
                if (item.op != .designated) return p.failAt(item.loc, "designated and other initializers do not mix", none);
                if (item.a == x.name) {
                    c.i += 1;
                    e = try into(p, item.b, x.ty, .{});
                    used += 1;
                } else if (x.flags.anonymous and hasMember(u, x.ty, item.a)) {
                    e = try fill(p, x.ty, c, where);
                    used += 1;
                }
            } else {
                e = try next(p, x.ty, c, where);
                used += 1;
            }
        }
        if (e == none and !skipped and k.key != .@"union" and x.init_tokens.empty() and u.types.isRef(x.ty)) return p.failAt(where, "the reference '{s}' is not initialized", x.name);
        if (e == none and !skipped and k.key != .@"union" and x.init_tokens.empty() and u.classType(x.ty) != null) e = try construct(p, x.ty, &.{}, .{ .braces = true }, where);
        // In a default argument it says for this call where that is, if the member asks.
        if (e == none and !skipped and p.site.loc != none and !x.init_tokens.empty()) _ = try check.fieldDefault(p, f, p.site);
        _ = try u.stack.add(e);
    }
    return p.make(.{ .op = .construct, .b = try u.popList(mark), .ty = ty.bare(), .loc = where, .value = if (k.has_default_init) site_.written(p, where) else 0, .flags = .{ .braces = true, .checked = true } });
}

/// The initializer of one member: an item, or as many items as it has members when its braces were left out.
fn next(p: *Parser, ty: Type, c: *Cursor, where: u32) Error!u32 {
    const u = p.u;
    const e = c.items[c.i];
    const x = u.tree(e);
    const k = u.types.kind(ty);
    const is_aggregate = k == .array or (try needClass(p, ty, where) != null and u.classOf(u.classType(ty).?).aggregate);
    if (is_aggregate and x.op != .braced) {
        const whole = if (k == .array) x.op == .string and isCharacter(p, u.types.node(ty).a) else (try sequence(p, e, ty.bare(), .{})).good();
        if (!whole) return fill(p, ty, c, where);
    }
    c.i += 1;
    if (k == .array and x.op == .string) return string(p, e, ty, where);
    if (x.op != .braced and k != .array) try refuseNarrowing(p, e, ty);
    return into(p, e, ty, .{});
}

/// A string as the initializer of an array of characters: the tree of the string itself.
pub fn string(p: *Parser, e: u32, ty: Type, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e);
    const a = t.node(ty).a.bare();
    const b = t.node(x.ty).a.bare();
    const bytes = t.kind(a) == .schar or t.kind(a) == .uchar or t.kind(a) == .char;
    if (a != b and !(bytes and (t.kind(b) == .char or t.kind(b) == .char8))) return p.failAt(where, "the string has characters of another kind", none);
    // In C the zero at the end may be left out.
    const nul = @intFromBool(!u.options.c);
    if (t.node(ty).flags.unknown) return e;
    const size = (try layout.sizeOf(u, a, where)).size;
    const len = t.arrayLen(ty);
    if (len >= x.b / size + nul) return e;
    if (!u.options.c) return p.failAt(where, "the string does not fit the array", none);
    u.log.note(.warning, where, "the string does not fit the array: its end is left out", none);
    var y = x.*;
    y.b = @intCast(len * size);
    y.ty = try t.array(t.node(x.ty).a, len);
    return p.make(y);
}

pub fn isCharacter(p: *const Parser, t: Type) bool {
    return switch (p.u.types.kind(t)) {
        .char, .schar, .uchar, .char8, .char16, .char32, .wchar => true,
        // What C calls wchar_t, char16_t and char32_t.
        .int, .uint, .ushort => p.u.options.c,
        else => false,
    };
}

/// [dcl.init.list]: in braces no value may be lost.
pub fn refuseNarrowing(p: *Parser, e: u32, target: Type) Error!void {
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e);
    if (u.options.c) return;
    const v = t.unatomic(t.deref(target));
    const from = t.unatomic(x.ty);
    if (x.op == .braced or !t.isArithmetic(v) or !(t.isArithmetic(from) or t.kind(from) == .enum_)) return;
    if (from.sameBare(v)) return;
    const fi = !t.isFloat(from);
    const ti = !t.isFloat(v);
    if (!fi and !ti and @backingInt(t.kind(v)) >= @backingInt(t.kind(from))) return;
    if (fi and ti and t.kind(v) != .bool) {
        const a = check.valueType(p, from);
        const n = t.intBits(a);
        const m = t.intBits(v);
        if (t.isSigned(a) == t.isSigned(v) and m >= n) return;
        if (!t.isSigned(a) and t.isSigned(v) and m > n) return;
    }
    // A constant may, when it fits.
    if (fi or !ti) {
        u.log.quiet += 1;
        const r = constant.value(p, try rvalue(p, e));
        u.log.quiet -= 1;
        if (r) |c| {
            if (c == .int and ti and constant.wrap(p, v, c.int) == c.int) return;
            if (c == .int and !ti and @abs(c.int) <= (@as(u128, 1) << 24)) return;
            if (c == .real and !ti) return;
        } else |err| if (err == error.NoSpace) return err;
    }
    return p.failAt(x.loc, "this value could be changed by the conversion inside braces", none);
}

// ---- doing it ----

/// The value of a glvalue that is no class; arrays and functions become pointers.
pub fn rvalue(p: *Parser, e: u32) Error!u32 {
    const u = p.u;
    const x = u.tree(e).*;
    if (x.flags.dependent) return e;
    const k = u.types.kind(x.ty);
    if (k == .overloaded) {
        if (isOneFunction(p, e)) return rvalue(p, try check.single(p, e));
        return p.failAt(x.loc, "it is not clear which function is meant", none);
    }
    if (k == .bound_member) return p.failAt(x.loc, "a member function can only be called", none);
    if (k == .array or k == .func) return implicit(p, e, try u.types.decay(x.ty));
    if (k == .atomic or k == .other_pointer) return implicit(p, e, u.types.valueOf(x.ty).bare());
    if (x.category == .prvalue or k == .record or k == .void) return e;
    return implicit(p, e, x.ty.bare());
}

pub fn implicit(p: *Parser, e: u32, ty: Type) Error!u32 {
    return p.make(.{ .op = .cast, .sub = @backingInt(unit.CastKind.implicit), .a = e, .ty = ty, .loc = p.u.tree(e).loc, .flags = .{ .checked = true } });
}

/// Whether the name `e` of functions means one, that is no member with an object.
fn isOneFunction(p: *const Parser, e: u32) bool {
    var x = p.u.tree(e);
    while (x.op == .paren) x = p.u.tree(x.a);
    if (x.op != .overloads or x.value & 1 == 0) return false;
    const d = p.u.list(x.a)[0];
    return p.u.memberOf(d) == null or p.u.decl(d).flags.static;
}

/// Of the function names in `e` the one with the type wanted; null if none or several.
fn pickByType(p: *Parser, e: u32, target: Type) Error!?u32 {
    const u = p.u;
    const t = &u.types;
    var x = u.tree(e).*;
    if (x.op == .paren) x = u.tree(x.a).*;
    if (x.op == .unary) x = u.tree(x.a).*;
    if (x.op != .overloads or x.a == none) return null;
    var f = t.deref(target);
    if (t.kind(f) == .pointer or t.kind(f) == .member_ptr) f = t.node(f).a;
    if (t.kind(f) != .func) return null;
    var found: ?u32 = null;
    for (0..u.list(x.a).len) |i| {
        var d = u.list(x.a)[i];
        const is_template = u.decl(d).kind == .template;
        if (is_template) d = try deduce.deduceType(p, d, x.b, f, x.loc) orelse continue;
        if (u.decl(d).kind != .function) continue;
        const own = u.decl(d).ty;
        if (own != f and !isNoexceptOf(p, own, f)) continue;
        // A function is preferred to one made from a template.
        if (found == null or !is_template) found = d;
    }
    return found;
}

/// `e` as a `target`, or an error.
pub fn into(p: *Parser, e: u32, target: Type, how: How) Error!u32 {
    const u = p.u;
    if (p.isDependentTree(e) or u.types.isDependent(target)) return e;
    const x = u.tree(e).*;
    // A class made from a list or by its constructors says better what is wrong.
    if (x.op == .braced) return listTo(p, e, target);
    if (u.options.c) {
        const f = try gnu.memberFor(p, e, target);
        if (f != none) return gnu.asUnion(p, e, target, f);
    }
    const c = try sequence(p, e, target, how);
    if (!c.good()) {
        const name = if (u.types.declOf(u.types.deref(target))) |d| u.decl(d).name else none;
        return if (name != none) p.failAt(x.loc, "this cannot be converted to '{s}'", name) else p.failAt(x.loc, "this cannot be converted to the type that is needed here", none);
    }
    return apply(p, e, &c, target);
}

fn listTo(p: *Parser, e: u32, target: Type) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e).*;
    const r = t.deref(target);
    const xs = if (t.kind(r) == .array) u.list(x.b) else try number_table.expanded(p, u.list(x.b));
    if (t.isRef(target)) {
        if (t.kind(target) == .lref and !t.cvOf(r).is_const) return p.failAt(x.loc, "a list cannot be bound to this reference", none);
        return temporary(p, try listTo(p, e, r.bare()), target);
    }
    if (try needClass(p, r, x.loc)) |class| {
        if (traits.initializerListOf(p, class)) |item| {
            const mark = u.stack.len;
            for (0..xs.len) |i| {
                try refuseNarrowing(p, xs[i], item);
                _ = try u.stack.add(try into(p, xs[i], item, .{}));
            }
            return p.make(.{ .op = .braced, .b = try u.popList(mark), .ty = r.bare(), .loc = x.loc, .flags = .{ .checked = true } });
        }
        return construct(p, r, xs, .{ .braces = true, .explicit = true }, x.loc);
    }
    if (t.kind(r) == .array) {
        // `{"text"}`
        if (xs.len == 1 and u.tree(xs[0]).op == .string and isCharacter(p, t.node(r).a)) return string(p, xs[0], r, x.loc);
        return aggregate(p, r, xs, x.loc);
    }
    if (vectors.isWide(t, r)) return vectors.fromList(p, r, xs, x.loc);
    if (xs.len == 0) return zero(p, r, x.loc);
    if (xs.len > 1 and u.options.c) {
        u.log.note(.warning, x.loc, "there are more initializers than members: the others are left out", none);
    } else if (xs.len != 1) return p.failAt(x.loc, "one value is expected in these braces", none);
    try refuseNarrowing(p, xs[0], r);
    return into(p, xs[0], r, .{});
}

/// The zero of a type that is no class.
pub fn zero(p: *Parser, ty: Type, where: u32) Error!u32 {
    const t = &p.u.types;
    const v = ty.bare();
    if (t.kind(v) == .atomic) {
        const of = t.node(v).a.bare();
        return implicit(p, if (t.kind(of) == .record) try construct(p, of, &.{}, .{ .braces = true, .explicit = true }, where) else try zero(p, of, where), v);
    }
    if (t.isInteger(v) or t.kind(v) == .enum_) return exprs.integer(p, where, 0, v);
    if (t.isFloat(v)) return p.make(.{ .op = .real, .a = try p.u.reals.add(0), .ty = v, .loc = where, .flags = .{ .checked = true } });
    if (vectors.isWide(t, v)) return vectors.fromList(p, v, &.{}, where);
    if (t.kind(v) == .array) return aggregate(p, v, &.{}, where);
    if (t.kind(v) == .void) return p.failAt(where, "a value of type void is needed", none);
    const e = try p.make(.{ .op = .null_ptr, .ty = .basic(.nullptr), .loc = where, .flags = .{ .checked = true } });
    return if (t.kind(v) == .nullptr) e else implicit(p, e, v);
}

fn temporary(p: *Parser, e: u32, target: Type) Error!u32 {
    const t = &p.u.types;
    const x = p.u.tree(e).*;
    return p.make(.{ .op = .materialize, .a = e, .ty = t.node(target).a, .category = if (t.kind(target) == .lref) .lvalue else .xvalue, .loc = x.loc, .flags = .{ .checked = true } });
}

pub fn apply(p: *Parser, e: u32, c: *const Conv, target: Type) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e).*;
    if (t.kind(x.ty) == .overloaded) {
        if (t.kind(target) == .bool and isOneFunction(p, e)) return implicit(p, try rvalue(p, try check.single(p, e)), target.bare());
        const d = try pickByType(p, e, target) orelse {
            if (u.options.c and isOneFunction(p, e)) return apply(p, try check.single(p, e), c, target);
            return p.failAt(x.loc, "it is not clear which function is meant", none);
        };
        if (u.memberOf(d) != null) {
            var o = &x;
            while (o.op == .paren or o.op == .unary) o = u.tree(o.a);
            try access.member(p, d, o.value, access.kept(o.value), x.loc);
        }
        check.want(p, d);
        const n = try p.make(.{ .op = .name, .a = d, .ty = u.decl(d).ty, .category = .lvalue, .loc = x.loc, .flags = .{ .checked = true } });
        const k = t.kind(target);
        if (k == .member_ptr) return p.make(.{ .op = .unary, .sub = @backingInt(lex.Kind.amp), .a = n, .ty = target, .loc = x.loc, .flags = .{ .checked = true } });
        return if (t.isRef(target)) n else implicit(p, n, target.bare());
    }
    if (readsAtomic(p, &x, target)) return apply(p, try rvalue(p, e), c, target);
    if (isAtomicClass(p, target)) return implicit(p, try into(p, e, t.node(target).a.bare(), .{}), target.bare());
    if (c.rank == .user) return userApply(p, e, c, target);
    if (c.up != 0 and c.up != 255 and !c.temporary and t.kind(target) != .record) try access.conversion(p, x.ty, target, false, x.loc);
    if (t.isRef(target)) {
        const r = t.node(target).a;
        if (c.temporary) return temporary(p, try into(p, e, r.bare(), .{ .user = false }), target);
        var v = e;
        // What a reference is bound to must be somewhere.
        if (x.category == .prvalue) v = try p.make(.{ .op = .materialize, .a = e, .ty = x.ty, .category = .xvalue, .loc = x.loc, .flags = .{ .checked = true } });
        if (x.ty == r and u.tree(v).category == (if (t.kind(target) == .lref) unit.Category.lvalue else .xvalue)) return v;
        const y = try implicit(p, v, r);
        u.tree(y).category = if (t.kind(target) == .lref) .lvalue else .xvalue;
        return y;
    }
    if (t.kind(target) == .record) {
        // The same class: a prvalue is the object itself, everything else is copied or moved.
        if (x.category == .prvalue and x.ty.sameBare(target)) return e;
        return construct(p, target, &.{e}, .{ .converting = true }, x.loc);
    }
    const v = try rvalue(p, e);
    if (c.write_back) {
        const y = try implicit(p, v, target.bare());
        u.tree(y).value = objc.Mark.write_back;
        return y;
    }
    if (c.loose) |how| {
        if (how.warning.len != 0) u.log.note(.warning, x.loc, how.warning, none);
        const y = try implicit(p, v, target.bare());
        if (how.same_value) u.tree(y).sub = @backingInt(unit.CastKind.reinterpret);
        return y;
    }
    return if (u.tree(v).ty.sameBare(target)) v else implicit(p, v, target.bare());
}

fn userApply(p: *Parser, e: u32, c: *const Conv, target: Type) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const where = u.tree(e).loc;
    if (u.funcOf(c.by).role == .constructor) {
        const made = try construct(p, t.deref(target).bare(), &.{e}, .{ .explicit = true }, where);
        return if (t.isRef(target)) temporary(p, made, target) else made;
    }
    // A conversion function; then what is left.
    const v = try check.callMember(p, e, false, c.by, &.{}, where);
    if (!t.isRef(target) and t.kind(target) == .record and u.tree(v).category == .prvalue and u.tree(v).ty.sameBare(target)) return v;
    return into(p, v, target, .{ .user = false });
}
