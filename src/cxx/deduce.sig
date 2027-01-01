//! @zpm/cxx: template arguments from the types of a call ([temp.deduct]), and which of two
//! templates is more specialized ([temp.func.order]).
//!
//! The pattern is a dependent type (types.sig) made when the template was declared. `unify` goes
//! over it and the other type together. What a pattern says in a place nothing can be deduced
//! from (`typename A<T>::type`) is not compared here: the declaration made with the arguments is
//! looked at like any other afterwards.

const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const template = @import("template.sig");
const check = @import("check.sig");
const traits = @import("traits.sig");
const access = @import("access.sig");

const none = base.none;
const Error = base.Error;
const Parser = parser.Parser;
const Type = types.Type;
const Arg = types.Arg;

const Item = struct { param: u32, arg: Arg };

const Deduced = struct {
    p: *Parser,
    depth: u32,
    known: [template.max_params]?Arg = @splat(null),
    /// Elements of packs in their order, each with its parameter.
    items: [256]Item = undefined,
    nitems: usize = 0,
    /// Packs whose length is known: every parameter in an expansion that has been compared.
    packs: u64 = 0,
    /// Parameters, not packs, whose arguments the program wrote.
    written: u64 = 0,
    /// Of a guide made from a constructor: so many of the parameters are those of the class. `T &&` of
    /// one of them takes no lvalues.
    of_class: u32 = 0,
    /// Inside an expansion: elements are added, not compared.
    expanding: bool = false,
    /// Packs may differ from what they were given explicitly only by getting longer.
    explicit_items: usize = 0,

    fn put(d: *Deduced, index: u32, pack: bool, given: Arg) Error!bool {
        if (index >= template.max_params) return error.NoSpace;
        var a = given;
        a.ty = try d.p.u.types.plain(a.ty);
        if (pack) {
            if (!d.expanding) return false;
            if (d.nitems == d.items.len) return error.NoSpace;
            d.items[d.nitems] = .{ .param = index, .arg = a };
            d.nitems += 1;
            return true;
        }
        if (d.known[index]) |old| return sameArg(old, a);
        d.known[index] = a;
        return true;
    }

    /// The same parameter's pack compared twice must have given the same: only the last is kept.
    fn endPack(d: *Deduced, from: usize, mask: u64) Error!bool {
        for (0..template.max_params) |i| {
            const bit = @as(u64, 1) << @intCast(i);
            if (mask & bit == 0) continue;
            if (d.packs & bit == 0) continue;
            // Compare the new elements with the old ones.
            var a: usize = 0;
            var b: usize = from;
            while (true) {
                while (a < from and d.items[a].param != i) a += 1;
                while (b < d.nitems and d.items[b].param != i) b += 1;
                const x = a < from;
                const y = b < d.nitems;
                if (!x and !y) break;
                if (x != y or !sameArg(d.items[a].arg, d.items[b].arg)) return false;
                a += 1;
                b += 1;
            }
            // The second copy goes.
            var n = from;
            for (from..d.nitems) |k| if (d.items[k].param != i) {
                d.items[n] = d.items[k];
                n += 1;
            };
            d.nitems = n;
        }
        d.packs |= mask;
        return true;
    }
};

fn sameArg(a: Arg, b: Arg) bool {
    if (a.kind != b.kind) return false;
    return switch (a.kind) {
        .type => a.ty == b.ty,
        // A constant may have been deduced with another integer type.
        .value => a.lo == b.lo and a.hi == b.hi,
        .address, .template, .pack, .expr => a.x == b.x and a.lo == b.lo,
    };
}

/// Which parameters of this depth a type names as packs.
fn packsIn(d: *const Deduced, ty: Type) u64 {
    const u = d.p.u;
    const t = &u.types;
    const n = t.node(ty).*;
    if (!n.open_pack) return 0;
    return switch (n.kind) {
        .param => if (n.b >> 16 == d.depth and n.flags.pack and (n.b & 0xffff) < 64) @as(u64, 1) << @intCast(n.b & 0xffff) else 0,
        .func => blk: {
            var m = packsIn(d, n.a);
            for (t.params_of(ty)) |x| m |= packsIn(d, x);
            break :blk m;
        },
        .template_id => packsInArgs(d, n.hi),
        .member_ptr => packsIn(d, n.a) | packsIn(d, .of(n.b)),
        .member_of => packsIn(d, n.a) | (if (n.hi != none) packsInArgs(d, n.hi) else 0),
        .array, .vector => packsIn(d, n.a) | (if (n.flags.by_expr) packsInTree(d, n.b) else 0),
        .bitint => packsInTree(d, n.b),
        .decltype_ => 0,
        .trait => packsInArgs(d, n.b),
        else => packsIn(d, n.a),
    };
}
fn packsInArgs(d: *const Deduced, l: types.Args) u64 {
    var m: u64 = 0;
    for (d.p.u.types.argsOf(l)) |a| m |= switch (a.kind) {
        .type => packsIn(d, a.ty),
        .pack => packsInArgs(d, a.x),
        .expr => packsInTree(d, a.x),
        else => 0,
    };
    return m;
}
fn packsInTree(d: *const Deduced, i: u32) u64 {
    const q = valueParam(d, i) orelse return 0;
    return if (q.pack and q.index < 64) @as(u64, 1) << @intCast(q.index) else 0;
}

/// The parameter an expression is the plain name of, if it is of this depth.
fn valueParam(d: *const Deduced, i: u32) ?unit.TemplateParam {
    if (i == none) return null;
    const u = d.p.u;
    const x = u.tree(i);
    if (x.op != .name or u.decl(x.a).kind != .template_param) return null;
    const q = u.paramOf(x.a).*;
    return if (q.depth == d.depth) q else null;
}

/// `more`: the type given may have fewer qualifiers than the pattern, as a pointer's pointee may.
fn unify(d: *Deduced, pattern: Type, given: Type, more: bool) Error!bool {
    const u = d.p.u;
    const t = &u.types;
    if (!t.node(pattern).dependent) {
        if (t.same(pattern, given)) return true;
        return more and t.same(pattern.bare(), given.bare()) and pattern.covers(given);
    }
    const n = t.node(pattern).*;
    const gcv = t.cvOf(given);
    if (n.kind == .param) {
        if (n.b >> 16 != d.depth) return pattern == given;
        // `const T`: const goes away, and must be there.
        var g = given;
        if (pattern.is_const and !gcv.is_const and !more) return false;
        if (pattern.is_volatile and !gcv.is_volatile and !more) return false;
        if (pattern.hasCv()) {
            const bare = try t.withoutCv(g);
            g = try t.withCv(bare, gcv.is_const and !pattern.is_const, gcv.is_volatile and !pattern.is_volatile);
        }
        return d.put(n.b & 0xffff, n.flags.pack, .{ .kind = .type, .ty = g });
    }
    switch (n.kind) {
        // Nothing can be deduced from these.
        .member_of, .decltype_, .trait, .dependent => return true,
        .expansion => return unify(d, n.a, given, more),
        else => {},
    }
    if (n.kind != .array) {
        if (more) {
            if (!pattern.covers(given)) return false;
        } else if (pattern.is_const != given.is_const or pattern.is_volatile != given.is_volatile) return false;
    }
    const g = t.node(given).*;
    if (n.kind == .template_id) return unifyTemplate(d, &n, given);
    if (n.kind != g.kind) return false;
    switch (n.kind) {
        .pointer, .lref, .rref, .complex, .atomic, .other_pointer => return unify(d, n.a, g.a, more and n.kind == .pointer),
        .member_ptr => return try unify(d, .of(n.b), .of(g.b), false) and try unify(d, n.a, g.a, false),
        .array => {
            if (!try unify(d, n.a, g.a, more)) return false;
            if (!n.flags.by_expr) return n.flags.unknown == g.flags.unknown and n.b == g.b and n.hi == g.hi;
            if (g.flags.unknown) return false;
            const q = valueParam(d, n.b) orelse return true;
            if (g.flags.by_expr) return d.put(q.index, q.pack, .{ .kind = .expr, .x = g.b, .ty = .basic(.dependent) });
            // Of the type of the parameter when it is an argument: template.fit does that.
            return d.put(q.index, q.pack, .{ .kind = .value, .ty = u.types.sizeType(), .lo = t.arrayLen(given) });
        },
        .vector => {
            if (n.flags.unsigned != g.flags.unsigned or n.hi != g.hi or !try unify(d, n.a, g.a, false)) return false;
            if (!n.flags.by_expr) return !g.flags.by_expr and n.b == g.b;
            const q = valueParam(d, n.b) orelse return true;
            if (g.flags.by_expr) return d.put(q.index, q.pack, .{ .kind = .expr, .x = g.b, .ty = .basic(.dependent) });
            return d.put(q.index, q.pack, .{ .kind = .value, .ty = u.types.sizeType(), .lo = g.b });
        },
        .bitint => {
            if (n.flags.unsigned != g.flags.unsigned or !n.flags.by_expr) return false;
            const q = valueParam(d, n.b) orelse return true;
            if (g.flags.by_expr) return d.put(q.index, q.pack, .{ .kind = .expr, .x = g.b, .ty = .basic(.dependent) });
            return d.put(q.index, q.pack, .{ .kind = .value, .ty = u.types.sizeType(), .lo = g.b });
        },
        .func => {
            if (n.cv != g.cv or n.flags.ref != g.flags.ref or n.flags.variadic != g.flags.variadic) return false;
            if (n.flags.noexcept and !g.flags.noexcept) return false;
            if (n.convention != g.convention) return false;
            if (!try unify(d, n.a, g.a, false)) return false;
            return unifyTypes(d, t.params_of(pattern), t.params_of(given));
        },
        else => return false,
    }
}

fn unifyTypes(d: *Deduced, ps: []const Type, gs: []const Type) Error!bool {
    const t = &d.p.u.types;
    for (ps, 0..) |x, i| {
        if (t.kind(x) == .expansion) {
            // Only at the end something can be deduced.
            if (i + 1 != ps.len) return true;
            return expand(d, t.node(x).a, gs[@min(i, gs.len)..]);
        }
        if (i >= gs.len) return false;
        if (t.kind(gs[i]) == .expansion) return false;
        if (!try unify(d, x, gs[i], false)) return false;
    }
    return ps.len == gs.len;
}

fn expand(d: *Deduced, pattern: Type, gs: []const Type) Error!bool {
    const t = &d.p.u.types;
    const from = d.nitems;
    const was = d.expanding;
    d.expanding = true;
    defer d.expanding = was;
    for (gs) |g| {
        const one = if (t.kind(g) == .expansion) t.node(g).a else g;
        if (!try unify(d, pattern, one, false)) return false;
    }
    return d.endPack(from, packsIn(d, pattern));
}

/// `A<T, 3>` against a class made from A.
fn unifyTemplate(d: *Deduced, n: *const types.Node, given: Type) Error!bool {
    const u = d.p.u;
    const t = &u.types;
    // An alias that waits for the elements of a pack: nothing is deduced from it.
    if (u.decl(n.b).kind == .template and u.templateOf(n.b).kind == .alias) return true;
    var from: u32 = none;
    var args: types.Args = 0;
    switch (t.kind(given)) {
        .record => {
            const x = u.decl(t.node(given).b);
            if (x.from == none or u.decl(x.from).kind != .template) return false;
            from = x.from;
            args = x.args;
        },
        .template_id => {
            from = t.node(given).b;
            args = t.node(given).hi;
        },
        else => return false,
    }
    if (u.decl(n.b).kind == .template_param) {
        const q = u.paramOf(n.b).*;
        if (q.depth == d.depth) {
            if (!try d.put(q.index, q.pack, .{ .kind = .template, .x = from })) return false;
        } else if (n.b != from) return false;
    } else if (n.b != from) return false;
    return unifyArgs(d, n.hi, args);
}

const Flat = struct {
    list: [256]Arg = undefined,
    n: usize = 0,

    fn add(f: *Flat, p: *const Parser, l: types.Args) Error!void {
        for (p.u.types.argsOf(l)) |a| {
            if (a.kind == .pack) {
                try f.add(p, a.x);
                continue;
            }
            if (f.n == f.list.len) return error.NoSpace;
            f.list[f.n] = a;
            f.n += 1;
        }
    }
};

fn expansionOf(d: *const Deduced, a: Arg) ?Arg {
    const u = d.p.u;
    switch (a.kind) {
        .type => if (u.types.kind(a.ty) == .expansion) return .{ .kind = .type, .ty = u.types.node(a.ty).a },
        .expr => if (a.x != none and u.tree(a.x).op == .expansion) return .{ .kind = .expr, .x = u.tree(a.x).a, .ty = a.ty },
        .template => if (a.lo == 2) return .{ .kind = .template, .x = a.x, .lo = 1 },
        else => {},
    }
    return null;
}

fn unifyArgs(d: *Deduced, ps: types.Args, gs: types.Args) Error!bool {
    var a: Flat = .{};
    var b: Flat = .{};
    try a.add(d.p, ps);
    try b.add(d.p, gs);
    for (a.list[0..a.n], 0..) |x, i| {
        if (expansionOf(d, x)) |one| {
            if (i + 1 != a.n) return true;
            const from = d.nitems;
            const was = d.expanding;
            d.expanding = true;
            defer d.expanding = was;
            for (b.list[@min(i, b.n)..b.n]) |g| if (!try unifyArg(d, one, expansionOf(d, g) orelse g)) return false;
            const mask = switch (one.kind) {
                .type => packsIn(d, one.ty),
                .expr => packsInTree(d, one.x),
                .template => if (d.p.u.decl(one.x).kind == .template_param) @as(u64, 1) << @intCast(d.p.u.paramOf(one.x).index) else 0,
                else => 0,
            };
            return d.endPack(from, mask);
        }
        if (i >= b.n) return false;
        // An expansion that stands for any number fits no single one.
        if (expansionOf(d, b.list[i]) != null) return false;
        if (!try unifyArg(d, x, b.list[i])) return false;
    }
    return a.n == b.n;
}

fn unifyArg(d: *Deduced, x: Arg, g: Arg) Error!bool {
    const u = d.p.u;
    switch (x.kind) {
        .type => return g.kind == .type and try unify(d, x.ty, g.ty, false),
        .value, .address => {
            // Something dependent may be this value or not.
            if (g.kind == .expr) return false;
            return x.kind == g.kind and sameArg(x, g);
        },
        .template => {
            if (g.kind != .template) return false;
            if (u.decl(x.x).kind == .template_param) {
                const q = u.paramOf(x.x).*;
                if (q.depth == d.depth) return d.put(q.index, q.pack, .{ .kind = .template, .x = g.x });
            }
            return x.x == g.x;
        },
        .expr => {
            const q = valueParam(d, x.x) orelse return true;
            if (g.kind != .value and g.kind != .address and g.kind != .expr) return false;
            return d.put(q.index, q.pack, g);
        },
        .pack => return g.kind == .pack and try unifyArgs(d, x.x, g.x),
    }
}

// ---- partial specializations ----

/// What the parameters of partial specialization `t` are when the template has `args`; null when
/// it does not fit.
pub fn partialArgs(p: *Parser, t: u32, args: types.Args) Error!?types.Args {
    const u = p.u;
    const x = u.templateOf(t).*;
    var d: Deduced = .{ .p = p, .depth = x.depth };
    if (!try unifyArgs(&d, x.args, args)) return null;
    const own = try gather(&d, t, 0, false) orelse return null;
    // The pattern with these arguments must be the arguments: the places nothing is deduced from.
    if (try substituted(p, t, own)) |again| {
        if (again != args) return null;
    } else return null;
    return own;
}

/// What the parameters of alias template `t`, which stands for a class with the arguments `pattern`, are
/// when the class has `args`; null when they cannot be found.
pub fn aliasArgs(p: *Parser, t: u32, pattern: types.Args, args: types.Args) Error!?types.Args {
    var d: Deduced = .{ .p = p, .depth = p.u.templateOf(t).depth };
    if (!try unifyArgs(&d, pattern, args)) return null;
    const own = try gather(&d, t, 0, true) orelse return null;
    return if (p.u.types.argsDependent(own)) null else own;
}

/// An alias template that stands for a class with the arguments `args`, which its parameters are in.
pub const Alias = struct { t: u32, class: u32, args: types.Args };

/// Whether alias `a` has arguments that make it `found`, the result of a guide.
pub fn fitsAlias(p: *Parser, a: Alias, found: Type, where: u32) Error!bool {
    const u = p.u;
    const c = u.classType(found) orelse return false;
    if (u.decl(c).from != a.class) return false;
    const own = try aliasArgs(p, a.t, a.args, u.decl(c).args) orelse return false;
    const ty = try aliasClass(p, a, own, where) orelse return false;
    return ty.sameBare(found);
}

fn aliasClass(p: *Parser, a: Alias, own: types.Args, where: u32) Error!?Type {
    const u = p.u;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    const refused = u.log.refused;
    const ty = template.aliasFor(p, a.t, own, where) catch |e| {
        if (e == error.NoSpace) return e;
        u.log.blame(refused);
        return null;
    };
    const c = u.classType(ty) orelse return null;
    return if (u.decl(c).from == a.class) ty else null;
}

/// The arguments of the class in the result of guide `t`, or none.
fn resultArgs(d: *const Deduced, t: u32, class: u32) types.Args {
    const u = d.p.u;
    const ty = u.types.node(u.decl(u.templateOf(t).pattern).ty).a;
    const n = u.types.node(ty);
    return if (n.kind == .template_id and n.b == class) n.hi else none;
}

/// What the alias says whatever its own arguments are, before anything is found from the values of a
/// call: as if the program had written it. False: this guide makes no such class.
fn beforeAlias(d: *Deduced, t: u32, a: Alias) Error!bool {
    const u = d.p.u;
    const own = resultArgs(d, t, a.class);
    if (own == none) return true;
    const n = u.types.argsOf(own).len;
    if (n != u.types.argsOf(a.args).len) return true;
    for (0..n) |i| {
        const given = u.types.argsOf(a.args)[i];
        const open = switch (given.kind) {
            .type => u.types.isDependent(given.ty),
            .pack => u.types.argsDependent(given.x),
            .expr => true,
            .template => u.decl(given.x).kind == .template_param,
            else => false,
        };
        if (!open and !try unifyArg(d, u.types.argsOf(own)[i], given)) return false;
    }
    for (d.known, 0..) |k, i| if (k != null and i < 64) {
        d.written |= @as(u64, 1) << @intCast(i);
    };
    return true;
}

/// What is known of a parameter that is the whole of `x`.
fn knownOf(d: *const Deduced, x: Arg) Error!?Arg {
    const u = d.p.u;
    const q: unit.TemplateParam = switch (x.kind) {
        .type => {
            const n = u.types.node(x.ty);
            if (n.kind != .param or x.ty.hasCv() or n.b >> 16 != d.depth) return null;
            return if (n.flags.pack) null else d.known[n.b & 0xffff];
        },
        .template => if (u.decl(x.x).kind == .template_param) u.paramOf(x.x).* else return null,
        .expr => valueParam(d, x.x) orelse return null,
        .pack => {
            const as = u.types.argsOf(x.x);
            if (as.len != 1) return null;
            const one = expansionOf(d, as[0]) orelse return null;
            const index: u32 = switch (one.kind) {
                .type => if (u.types.kind(one.ty) == .param and !one.ty.hasCv() and u.types.node(one.ty).b >> 16 == d.depth) u.types.node(one.ty).b & 0xffff else return null,
                .template => if (u.decl(one.x).kind == .template_param and u.paramOf(one.x).depth == d.depth) u.paramOf(one.x).index else return null,
                .expr => (valueParam(d, one.x) orelse return null).index,
                else => return null,
            };
            if (index >= 64 or (d.packs >> @intCast(index)) & 1 == 0) return null;
            var items: [256]Arg = undefined;
            var n: usize = 0;
            for (d.items[0..d.nitems]) |e| if (e.param == index) {
                items[n] = e.arg;
                n += 1;
            };
            return .{ .kind = .pack, .x = try u.types.list(items[0..n]) };
        },
        else => return null,
    };
    return if (q.depth == d.depth and !q.pack) d.known[q.index] else null;
}

/// What the alias says of those arguments that the values of the call do not name, as an allocator that
/// is not the usual one. False: it cannot give the class for what was found.
fn behindAlias(d: *Deduced, t: u32, a: Alias, where: u32) Error!bool {
    const p = d.p;
    const u = p.u;
    const list = resultArgs(d, t, a.class);
    if (list == none or u.types.argsOf(list).len != u.types.argsOf(a.args).len) return true;
    var of: Deduced = .{ .p = p, .depth = u.templateOf(a.t).depth };
    for (0..u.types.argsOf(list).len) |i| {
        const known = try knownOf(d, u.types.argsOf(list)[i]) orelse continue;
        const x = u.types.argsOf(a.args)[i];
        if (try unifyArg(&of, x, known)) continue;
        // A parameter `B<T>` of the alias takes objects of classes made from B<T>; here it was found from the
        // values that it is their own class.
        if (x.kind == .type and known.kind == .type and u.types.kind(x.ty) == .template_id and u.classType(known.ty) != null) {
            const refused = u.log.refused;
            p.failAt(where, "finding the arguments of the alias template '{s}' from an object of this class is not supported yet", u.decl(a.t).name) catch {};
            u.log.blame(refused);
        }
        return false;
    }
    // Not all of them: then the guide alone must say the rest, and `fitsAlias` looks at that.
    const own = try gather(&of, a.t, where, false) orelse return true;
    if (u.types.argsDependent(own)) return true;
    const ty = try aliasClass(p, a, own, where) orelse return false;
    return unifyArgs(d, list, u.decl(u.classType(ty).?).args);
}

/// The argument list of a partial specialization, read again with its parameters known.
fn substituted(p: *Parser, t: u32, own: types.Args) Error!?types.Args {
    const u = p.u;
    const x = u.templateOf(t).*;
    if (u.types.argsDependent(own)) return x.args;
    const scope = try template.bind(p, t, x.params, own);
    // Its place: behind the name, before the bases, body or initializer.
    var i = x.tokens.start;
    const name = u.decl(t).name;
    while (i < x.tokens.end and !(u.tokens[i].kind == .ident and u.tokens[i].sym == name and u.tokens[i + 1].kind == .less)) i += 1;
    if (i >= x.tokens.end) return null;
    const saved = p.*;
    const mark = u.stack.len;
    u.log.quiet += 1;
    defer {
        p.* = saved;
        u.stack.len = mark;
        u.log.quiet -= 1;
    }
    p.enterScope(scope);
    p.unbound = 0;
    p.depth += 1;
    p.pos = i + 1;
    const refused = u.log.refused;
    const written = p.argumentList() catch |e| {
        if (e == error.NoSpace) return e;
        u.log.blame(refused);
        return null;
    };
    return template.normalize(p, x.primary, written, u.decl(t).loc) catch |e| if (e == error.NoSpace) e else null;
}

/// The template or partial specialization that makes the instance with these arguments, which
/// become those of its own parameters.
pub fn choosePartial(p: *Parser, t: u32, args: *types.Args, where: u32) Error!u32 {
    const u = p.u;
    var best: u32 = none;
    var best_args: types.Args = 0;
    var unclear = false;
    var x = u.templateOf(t).first_partial;
    while (x != none) : (x = u.templateOf(x).next_partial) {
        const own = try partialArgs(p, x, args.*) orelse continue;
        if (!try traits.templateHolds(p, x, own)) continue;
        if (best == none) {
            best = x;
            best_args = own;
            continue;
        }
        const order = try morePartial(p, x, best);
        if (order > 0) {
            best = x;
            best_args = own;
            unclear = false;
        } else if (order == 0) unclear = true;
    }
    if (best == none) return t;
    if (unclear) {
        // The best must be better than all others, not only than those before it.
        x = u.templateOf(t).first_partial;
        while (x != none) : (x = u.templateOf(x).next_partial) {
            if (x == best) continue;
            const own = try partialArgs(p, x, args.*) orelse continue;
            if (!try traits.templateHolds(p, x, own)) continue;
            if (try morePartial(p, best, x) <= 0) return p.failAt(where, "more than one partial specialization of '{s}' fits", u.decl(t).name);
        }
    }
    args.* = best_args;
    return best;
}

fn morePartial(p: *Parser, a: u32, b: u32) Error!i8 {
    const u = p.u;
    const x = u.templateOf(a).*;
    const y = u.templateOf(b).*;
    var to_b: Deduced = .{ .p = p, .depth = y.depth };
    const a_fits_b = try unifyArgs(&to_b, y.args, x.args);
    var to_a: Deduced = .{ .p = p, .depth = x.depth };
    const b_fits_a = try unifyArgs(&to_a, x.args, y.args);
    if (a_fits_b != b_fits_a) return if (a_fits_b) 1 else -1;
    if (!a_fits_b) return 0;
    return traits.moreConstrained(p, a, b);
}

// ---- function templates ----

/// All arguments of `t` from what was deduced: defaults for the others. Null: something is missing.
/// `where`: only for messages. `functions`: a pack nobody named is empty.
fn gather(d: *Deduced, t: u32, where: u32, functions: bool) Error!?types.Args {
    const p = d.p;
    const u = p.u;
    const x = u.templateOf(t).*;
    var list: [template.max_params]Arg = undefined;
    for (0..x.nparams) |k| {
        const i: u32 = @intCast(k);
        const q = u.template_params.at(x.params + i).*;
        if (q.pack) {
            const bit = if (i < 64) @as(u64, 1) << @intCast(i) else 0;
            if (d.packs & bit == 0 and !functions) return null;
            var items: [256]Arg = undefined;
            var n: usize = 0;
            for (d.items[0..d.nitems]) |e| if (e.param == i) {
                items[n] = e.arg;
                n += 1;
            };
            list[k] = .{ .kind = .pack, .x = try u.types.list(items[0..n]) };
        } else if (d.known[i]) |a| {
            list[k] = a;
        } else {
            u.log.quiet += 1;
            defer u.log.quiet -= 1;
            const refused = u.log.refused;
            const a = template.defaultArg(p, t, x.params, i, list[0..k], where) catch |e| {
                if (e == error.NoSpace) return e;
                u.log.blame(refused);
                return null;
            };
            list[k] = a orelse return null;
        }
    }
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    return template.fitted(p, t, list[0..x.nparams]) catch |e| if (e == error.NoSpace) e else null;
}

/// Puts the written arguments `f<int, 3>` in their places.
fn explicit(d: *Deduced, t: u32, written: types.Args) Error!bool {
    if (written == none) return true;
    const u = d.p.u;
    const x = u.templateOf(t).*;
    const as = u.types.argsOf(written);
    var k: u32 = 0;
    for (as) |a| {
        if (k >= x.nparams) return false;
        const q = u.template_params.at(x.params + k).*;
        const fits = switch (q.kind) {
            .type => a.kind == .type,
            .template => a.kind == .template,
            .value => a.kind == .value or a.kind == .address or a.kind == .expr,
        };
        if (!fits) return false;
        if (q.pack) {
            // A pack takes the rest, wherever it stands: those behind it have defaults or are deduced.
            if (d.nitems == d.items.len) return error.NoSpace;
            d.items[d.nitems] = .{ .param = k, .arg = a };
            d.nitems += 1;
            d.explicit_items = d.nitems;
        } else {
            d.known[k] = a;
            d.written |= @as(u64, 1) << @intCast(k);
            k += 1;
        }
    }
    return true;
}

/// Whether nothing is left to deduce from a parameter of this type, as all it names was written:
/// then the argument is converted to it, [temp.arg.explicit].
fn isSettled(d: *const Deduced, ty: Type) bool {
    const u = d.p.u;
    const t = &u.types;
    const n = t.node(ty).*;
    if (!n.dependent) return true;
    return switch (n.kind) {
        .param => n.b >> 16 == d.depth and !n.flags.pack and isWritten(d, n.b & 0xffff),
        .func => {
            if (!isSettled(d, n.a)) return false;
            for (t.params_of(ty)) |x| if (!isSettled(d, x)) return false;
            return true;
        },
        .template_id => {
            if (u.decl(n.b).kind == .template_param) {
                const q = u.paramOf(n.b).*;
                if (q.depth != d.depth or q.pack or !isWritten(d, q.index)) return false;
            }
            return areSettled(d, n.hi);
        },
        .member_ptr => isSettled(d, n.a) and isSettled(d, .of(n.b)),
        .array, .vector => isSettled(d, n.a) and (!n.flags.by_expr or isTreeSettled(d, n.b)),
        .bitint => isTreeSettled(d, n.b),
        .expansion => isSettled(d, n.a),
        // Nothing is deduced from these in any case.
        .member_of, .decltype_, .trait, .dependent => true,
        else => isSettled(d, n.a),
    };
}
fn areSettled(d: *const Deduced, l: types.Args) bool {
    const u = d.p.u;
    for (u.types.argsOf(l)) |whole| {
        // `type_identity_t<Ts>...`: nothing is deduced from it, though it is a pack.
        const a = expansionOf(d, whole) orelse whole;
        const good = switch (a.kind) {
            .type => isSettled(d, a.ty),
            .pack => areSettled(d, a.x),
            .expr => isTreeSettled(d, a.x),
            .template => blk: {
                if (u.decl(a.x).kind != .template_param) break :blk true;
                const q = u.paramOf(a.x).*;
                break :blk q.depth == d.depth and !q.pack and isWritten(d, q.index);
            },
            else => true,
        };
        if (!good) return false;
    }
    return true;
}
fn isTreeSettled(d: *const Deduced, i: u32) bool {
    const q = valueParam(d, i) orelse return true;
    return !q.pack and isWritten(d, q.index);
}
fn isWritten(d: *const Deduced, i: u32) bool {
    return i < template.max_params and (d.written >> @intCast(i)) & 1 != 0;
}

/// The function `t` makes for a call, or null when it cannot be called like this.
/// `alias`: what is looked for are the arguments of a class by the name of that alias.
pub fn deduceCall(p: *Parser, t: u32, written: types.Args, args: []const u32, where: u32, alias: ?Alias) Error!?u32 {
    const u = p.u;
    const x = u.templateOf(t).*;
    if (x.kind != .function or x.pattern == none) return null;
    const before = access.atOnce(p);
    defer p.access = before;
    const ty = u.decl(x.pattern).ty;
    var d: Deduced = .{ .p = p, .depth = x.depth, .of_class = if (x.guides != none) u.templateOf(x.guides).nparams else 0 };
    if (!try explicit(&d, t, written)) return null;
    if (alias) |a| if (!try beforeAlias(&d, t, a)) return null;
    const n = u.types.params_of(ty).len;
    var i: usize = 0;
    for (0..n) |k| {
        const q = u.types.params_of(ty)[k];
        if (u.types.kind(q) == .expansion) {
            // In the middle nothing is deduced from it: its arguments cannot be counted.
            if (k + 1 != n) return null;
            const from = d.nitems;
            const pattern = u.types.node(q).a;
            d.expanding = true;
            // The first ones may have been written.
            var given: usize = d.explicit_items;
            while (i < args.len) : (i += 1) {
                if (given > 0) {
                    given -= 1;
                    continue;
                }
                if (!try fromArgument(&d, pattern, args[i])) return null;
            }
            d.expanding = false;
            const mask = packsIn(&d, pattern);
            if (d.explicit_items == 0) {
                if (!try d.endPack(from, mask)) return null;
            } else d.packs |= mask;
            break;
        }
        if (i >= args.len) {
            // A default argument.
            const own = u.decl(u.paramsOf(x.pattern)[k]);
            if (own.init_tokens.empty() and own.init == none) return null;
            continue;
        }
        if (!isSettled(&d, q) and !try fromArgument(&d, q, args[i])) return null;
        i += 1;
    }
    if (i < args.len and !u.types.node(ty).flags.variadic) return null;
    if (alias) |a| if (!try behindAlias(&d, t, a, where)) return null;
    const all = try gather(&d, t, where, true) orelse return null;
    if (u.types.argsDependent(all)) return null;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    if (!try traits.templateHolds(p, t, all)) return null;
    const refused = u.log.refused;
    return template.functionFor(p, t, all, where) catch |e| {
        if (e == error.NoSpace) return e;
        u.log.blame(refused);
        return null;
    };
}

/// [temp.deduct.call]: the adjustments before pattern and argument are compared.
fn fromArgument(d: *Deduced, parameter: Type, e: u32) Error!bool {
    const p = d.p;
    const u = p.u;
    const t = &u.types;
    if (!t.isDependent(parameter)) return true;
    const x = u.tree(e).*;
    var pattern = parameter;
    if (x.op == .braced) {
        // std::initializer_list<T> or T[N] from the elements; otherwise nothing.
        const r = t.deref(pattern);
        if (t.kind(r) == .array) {
            const n = t.node(r).*;
            const count = u.list(x.b).len;
            for (0..count) |i| if (!try fromArgument(d, n.a, u.list(x.b)[i])) return false;
            if (n.flags.unknown or !n.flags.by_expr) return true;
            const q = valueParam(d, n.b) orelse return true;
            return d.put(q.index, q.pack, .{ .kind = .value, .ty = u.types.sizeType(), .lo = count });
        }
        if (t.kind(r) != .template_id or !traits.isInitializerListTemplate(p, t.node(r).b)) return true;
        const as = t.argsOf(t.node(r).hi);
        if (as.len != 1 or as[0].kind != .type) return true;
        for (0..u.list(x.b).len) |i| if (!try fromArgument(d, as[0].ty, u.list(x.b)[i])) return false;
        return true;
    }
    var given = x.ty;
    if (t.kind(given) == .overloaded) {
        // One function has a type; of several nothing is deduced.
        var o = x;
        const by_address = o.op == .unary;
        if (by_address) o = u.tree(o.a).*;
        while (o.op == .paren) o = u.tree(o.a).*;
        if (o.op != .overloads or o.a == none) return true;
        // `f<int>` of several templates: often the arguments fit only one of them.
        var one: ?u32 = null;
        for (0..u.list(o.a).len) |i| {
            const f = u.list(o.a)[i];
            const g = if (u.decl(f).kind == .function) (if (o.b == none) f else continue) else g: {
                if (o.b == none) return true;
                break :g try template.explicitFunction(p, f, o.b, o.loc) orelse continue;
            };
            if (one != null and one.? != g) return true;
            one = g;
        }
        given = u.decl(one orelse return true).ty;
        if (by_address or !t.isRef(pattern)) given = try t.pointer(given);
    }
    if (t.kind(given) == .bound_member or t.kind(given) == .void) return false;
    if (t.isRef(pattern)) {
        const r = t.node(pattern).a;
        // T&& of a template parameter: lvalues give a reference.
        const forwarding = t.kind(pattern) == .rref and t.kind(r) == .param and !r.hasCv() and t.node(r).b >> 16 == d.depth and (t.node(r).b & 0xffff) >= d.of_class;
        if (forwarding and x.category == .lvalue) {
            given = try t.lref(given);
        }
        pattern = r;
        if (forwarding) return unify(d, pattern, given, false);
        if (try unifyClass(d, pattern, given, true)) return true;
        return false;
    }
    given = try t.decay(given);
    return unifyClass(d, pattern.bare(), given.bare(), true);
}

/// Like unify, but `A<T>` also fits a class derived from an A.
fn unifyClass(d: *Deduced, pattern: Type, given: Type, more: bool) Error!bool {
    const p = d.p;
    const u = p.u;
    const t = &u.types;
    const through = t.kind(pattern) == .pointer and t.kind(given) == .pointer;
    const a = if (through) t.node(pattern).a else pattern;
    const b = if (through) t.node(given).a else given;
    const class = u.classType(b);
    if (t.kind(a) != .template_id or class == null) return unify(d, pattern, given, more);
    if (!a.covers(b)) return false;
    const before = d.*;
    if (try unify(d, a.bare(), b.bare(), false)) return true;
    d.* = before;
    if (!u.classOf(class.?).complete and !u.classOf(class.?).being_defined) template.tryComplete(p, class.?, u.decl(class.?).loc) catch |e| return if (e == error.NoSpace) e else false;
    // All bases: exactly one may fit.
    var found: ?Deduced = null;
    if (!try basesUnify(d, a.bare(), class.?, &before, &found)) return false;
    d.* = found orelse return false;
    return true;
}

fn basesUnify(d: *Deduced, pattern: Type, class: u32, before: *const Deduced, found: *?Deduced) Error!bool {
    const u = d.p.u;
    for (0..u.classOf(class).nbases) |i| {
        const b = u.basesOf(class)[i];
        d.* = before.*;
        if (try unify(d, pattern, b.ty.bare(), false)) {
            if (found.*) |*f| {
                for (f.known, d.known) |x, y| {
                    if ((x == null) != (y == null)) return false;
                    if (x != null and !sameArg(x.?, y.?)) return false;
                }
            } else found.* = d.*;
        } else if (!try basesUnify(d, pattern, b.class, before, found)) return false;
    }
    return true;
}

/// [temp.deduct.conv]: the function of a template like `template <class T> operator A<T>()` that gives
/// a `to`, or null.
pub fn deduceConversion(p: *Parser, t: u32, to: Type, where: u32) Error!?u32 {
    const u = p.u;
    const x = u.templateOf(t).*;
    if (x.kind != .function or x.pattern == none) return null;
    var d: Deduced = .{ .p = p, .depth = x.depth };
    const gives = u.types.node(u.decl(x.pattern).ty).a;
    const wanted = u.types.deref(to);
    if (u.types.isRef(gives)) {
        if (!try unify(&d, u.types.deref(gives), wanted, true)) return null;
    } else if (!try unify(&d, gives.bare(), wanted.bare(), true)) return null;
    const all = try gather(&d, t, where, true) orelse return null;
    if (u.types.argsDependent(all)) return null;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    if (!try traits.templateHolds(p, t, all)) return null;
    const refused = u.log.refused;
    return template.functionFor(p, t, all, where) catch |e| {
        if (e == error.NoSpace) return e;
        u.log.blame(refused);
        return null;
    };
}

/// The function of template `t` that has the type `ty` (the address of a template, explicit
/// specializations), or null.
pub fn deduceType(p: *Parser, t: u32, written: types.Args, ty: Type, where: u32) Error!?u32 {
    const u = p.u;
    const x = u.templateOf(t).*;
    if (x.kind != .function or x.pattern == none) return null;
    var d: Deduced = .{ .p = p, .depth = x.depth };
    if (!try explicit(&d, t, written)) return null;
    const own = u.decl(x.pattern).ty;
    // A constructor's or auto result says nothing.
    const a = u.types.node(own).*;
    const b = u.types.node(ty).*;
    if (a.cv != b.cv or a.flags.ref != b.flags.ref or a.flags.variadic != b.flags.variadic) return null;
    const open = check.hasAuto(p, a.a);
    if (!open and !try unify(&d, a.a, b.a, false)) return null;
    // Written packs would be compared with themselves: the parameters decide.
    if (d.explicit_items == 0 and !try unifyTypes(&d, u.types.params_of(own), u.types.params_of(ty))) return null;
    const all = try gather(&d, t, where, true) orelse return null;
    if (u.types.argsDependent(all)) return null;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    if (!try traits.templateHolds(p, t, all)) return null;
    const refused = u.log.refused;
    const f = template.functionFor(p, t, all, where) catch |e| {
        if (e == error.NoSpace) return e;
        u.log.blame(refused);
        return null;
    };
    // Same parameters, and unless it is deduced the same result.
    const g = u.decl(f).ty;
    if (u.types.node(g).b != b.b) return null;
    if (!open and !u.types.same(u.types.node(g).a, b.a)) return null;
    return f;
}

/// Above 0: template `a` is more specialized than `b`; below: less; 0: neither.
pub fn moreSpecialized(p: *Parser, a: u32, b: u32) Error!i8 {
    const u = p.u;
    const t = &u.types;
    const x = u.templateOf(a).*;
    const y = u.templateOf(b).*;
    if (x.pattern == none or y.pattern == none) return 0;
    const fa = u.decl(x.pattern).ty;
    const fb = u.decl(y.pattern).ty;
    // Conversion functions are told apart by what they give, [temp.func.order].
    const convert = u.decl(x.pattern).kind == .function and u.decl(y.pattern).kind == .function and u.funcOf(x.pattern).role == .conversion and u.funcOf(y.pattern).role == .conversion;
    const ra = [1]Type{t.node(fa).a};
    const rb = [1]Type{t.node(fb).a};
    const pa: []const Type = if (convert) &ra else t.params_of(fa);
    const pb: []const Type = if (convert) &rb else t.params_of(fb);
    const a_fits_b = try atLeast(p, y.depth, pb, pa);
    const b_fits_a = try atLeast(p, x.depth, pa, pb);
    if (a_fits_b != b_fits_a) return if (a_fits_b) 1 else -1;
    if (!a_fits_b) return 0;
    // T& before T&&, and const by reference decides last.
    for (0..@min(pa.len, pb.len)) |i| {
        const q = pa[i];
        const r = pb[i];
        if (!t.isRef(q) or !t.isRef(r)) continue;
        if (t.kind(q) != t.kind(r)) return if (t.kind(q) == .lref) 1 else -1;
        const cq = t.cvOf(t.deref(q));
        const cr = t.cvOf(t.deref(r));
        if (cq.covers(cr) and !cr.covers(cq)) return 1;
        if (cr.covers(cq) and !cq.covers(cr)) return -1;
    }
    // One without a pack at the end.
    const ea = pa.len != 0 and t.kind(pa[pa.len - 1]) == .expansion;
    const eb = pb.len != 0 and t.kind(pb[pb.len - 1]) == .expansion;
    if (ea != eb) return if (eb) 1 else -1;
    return traits.moreConstrained(p, a, b);
}

/// Whether everything the parameters `given` take fits the pattern: the other template's own
/// parameters stand for types nobody knows.
fn atLeast(p: *Parser, depth: u32, pattern: []const Type, given: []const Type) Error!bool {
    const t = &p.u.types;
    var d: Deduced = .{ .p = p, .depth = depth };
    for (pattern, 0..) |q, i| {
        if (t.kind(q) == .expansion) {
            const from = d.nitems;
            d.expanding = true;
            for (given[@min(i, given.len)..]) |g| {
                const one = if (t.kind(g) == .expansion) t.node(g).a else g;
                if (!try unify(&d, plain(p, t.node(q).a), plain(p, one), false)) return false;
            }
            d.expanding = false;
            return d.endPack(from, packsIn(&d, t.node(q).a));
        }
        // Parameters with defaults may be left over on either side.
        if (i >= given.len) return true;
        if (t.kind(given[i]) == .expansion) return false;
        if (!try unify(&d, plain(p, q), plain(p, given[i]), false)) return false;
    }
    return true;
}

/// Without a reference and without its const.
fn plain(p: *const Parser, x: Type) Type {
    return p.u.types.deref(x).bare();
}
