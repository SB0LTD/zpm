//! @zpm/cxx: finding what a name means: in the scopes around it, in a namespace, in a class and
//! its bases, and by the types of a call's arguments.
//!
//! Results are pushed on `Unit.stack`; the caller remembers its length before and restores it.
//! More than one result is a set of functions and function templates (or an ambiguity, which the
//! caller sees by `Found.ambiguous`).
//!
//! `limit` keeps declarations out that came later than a point in the program: a template sees
//! only what was declared before it, wherever it is instantiated.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const modules = @import("modules.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Unit = unit.Unit;

pub const Filter = enum {
    any,
    /// After `class`, `enum`: functions and variables of the same name do not hide.
    types,
    /// Before `::` also namespaces.
    before_colons,
    namespaces,
};

pub const Found = struct {
    /// The results are `stack[mark..]`.
    mark: u32,
    ambiguous: bool = false,
    /// The class or namespace scope they are from.
    scope: u32 = none,
    /// The class they were looked for in, bases included: access is judged from there (access.sig).
    naming: u32 = none,

    pub fn items(f: Found, u: *const Unit) []u32 {
        return u.stack.from(f.mark);
    }
    /// The only result, or none.
    pub fn one(f: Found, u: *const Unit) u32 {
        const xs = f.items(u);
        return if (xs.len == 1) xs[0] else none;
    }
    pub fn any(f: Found, u: *const Unit) bool {
        return f.items(u).len != 0;
    }
};

pub const no_limit: u32 = none;
/// Without one either, and whatever module is being read: for what the compiler itself needs of std.
pub const anything: u32 = none - 1;

fn passes(u: *const Unit, d: u32, filter: Filter) bool {
    const k = u.decl(d).kind;
    // In C the names behind `struct` and `enum` are apart from all others.
    if (u.options.c and filter == .types) return k == .class or k == .enumeration;
    return switch (filter) {
        .any => true,
        .types => u.isType(d) or k == .template,
        .before_colons => u.isType(d) or k == .namespace or k == .template,
        .namespaces => k == .namespace,
    };
}

fn push(u: *Unit, mark: u32, d: u32) Error!void {
    if (std.mem.indexOfScalar(u32, u.stack.from(mark), d) == null) _ = try u.stack.add(d);
}

/// Whether the class or enumeration with the same name as `d` cannot be seen beside it.
fn hides(u: *const Unit, d: u32) bool {
    return !u.isType(d) or (u.options.c and u.decl(d).kind == .alias);
}

/// The members of one scope named `name`, without bases and other namespaces. Says whether there are any.
pub fn direct(u: *Unit, s: u32, name: Sym, limit: u32, filter: Filter, mark: u32) Error!bool {
    const before = u.stack.len;
    // Only namespaces grow after a template was written: the scopes inside it, and those that hold
    // its arguments, are made anew by every instantiation.
    const k = u.scope(s).kind;
    const late = limit != no_limit and (k == .global or k == .namespace);
    const some = u.mods != null and limit != anything and (k == .global or k == .namespace);
    var d = u.named(s, name);
    while (d != none) : (d = u.decl(d).next) {
        const x = u.decl(d);
        if (x.flags.hidden or (late and d > limit)) continue;
        if (some and !modules.visible(u, d)) continue;
        const t = u.target_of(d);
        if (passes(u, t, filter)) try push(u, mark, t);
    }
    // The name of a class is a member of it, but not in C.
    if (u.scope(s).kind == .class and !u.options.c) {
        const c = u.scope(s).decl;
        if (u.decl(c).name == name and filter != .namespaces and before == u.stack.len) try push(u, mark, c);
    }
    if (u.stack.len == before) return false;
    // A function or variable hides a class or enumeration of the same name.
    if (filter == .any) {
        const xs = u.stack.from(before);
        var others = false;
        for (xs) |x| if (hides(u, x)) {
            others = true;
        };
        if (others) {
            var n: u32 = before;
            for (xs) |x| if (hides(u, x)) {
                u.stack.items[n] = x;
                n += 1;
            };
            u.stack.len = n;
        }
    }
    return true;
}

const Visited = struct {
    list: [128]u32 = undefined,
    n: u32 = 0,

    /// False when it was there already.
    fn enter(v: *Visited, s: u32) Error!bool {
        if (std.mem.indexOfScalar(u32, v.list[0..v.n], s) != null) return false;
        if (v.n == v.list.len) return error.NoSpace;
        v.list[v.n] = s;
        v.n += 1;
        return true;
    }
};

/// A namespace with its inline namespaces.
fn withInline(u: *Unit, s: u32, name: Sym, limit: u32, filter: Filter, mark: u32) Error!bool {
    var found = try direct(u, s, name, limit, filter, mark);
    var l = u.scope(s).links;
    while (l != none) : (l = u.links.at(l).next) {
        const k = u.links.at(l).*;
        if (k.inline_child and try withInline(u, k.scope, name, limit, filter, mark)) found = true;
    }
    return found;
}

fn inSpace(u: *Unit, s: u32, name: Sym, limit: u32, filter: Filter, mark: u32, seen: *Visited) Error!bool {
    if (!try seen.enter(s)) return false;
    if (try withInline(u, s, name, limit, filter, mark)) return true;
    // Only then the namespaces named by using-directives, all of them.
    var found = false;
    var l = u.scope(s).links;
    while (l != none) : (l = u.links.at(l).next) {
        const k = u.links.at(l).*;
        if (!modules.follows(u, k.by)) continue;
        if (try inSpace(u, k.scope, name, limit, filter, mark, seen)) found = true;
    }
    return found;
}

/// Whether the results are one entity, or functions that can be overloaded.
fn isMixed(u: *const Unit, xs: []const u32) bool {
    if (xs.len < 2) return false;
    for (xs) |x| {
        const d = u.decl(x);
        const callable = d.kind == .function or d.kind == .using_dependent or
            (d.kind == .template and (u.templateOf(x).pattern == none or u.decl(u.templateOf(x).pattern).kind == .function));
        if (!callable) return true;
    }
    return false;
}

/// Declarations of one type in several namespaces are one entity ([namespace.udir]): one of them stays.
fn sameType(u: *Unit, mark: u32) bool {
    const xs = u.stack.from(mark);
    const ty = u.decl(u.target_of(xs[0])).ty;
    if (ty == types.no_type) return false;
    for (xs) |x| if (!u.isType(x) or u.decl(u.target_of(x)).ty != ty) return false;
    u.stack.len = mark + 1;
    return true;
}

/// `space::name`
pub fn inNamespace(u: *Unit, s: u32, name: Sym, limit: u32, filter: Filter) Error!Found {
    var f: Found = .{ .mark = u.stack.len, .scope = s };
    var seen: Visited = .{};
    _ = try inSpace(u, s, name, limit, filter, f.mark, &seen);
    f.ambiguous = isMixed(u, f.items(u)) and !sameType(u, f.mark);
    return f;
}

/// The classes that declare `name` first on each way up from `class`, onto the stack.
fn declaring(u: *Unit, class: u32, name: Sym, filter: Filter, mark: u32, depth: u32) Error!void {
    if (depth > 200) return error.NoSpace;
    const top = u.stack.len;
    const here = try direct(u, u.decl(class).inner, name, no_limit, filter, top);
    u.stack.len = top;
    if (here) return push(u, mark, class);
    const c = u.classOf(class).*;
    for (0..c.nbases) |i| {
        const b = u.bases.items[c.bases + i];
        if (b.class != none) try declaring(u, b.class, name, filter, mark, depth + 1);
    }
}

/// `object.name`, `Class::name`
pub fn inClass(u: *Unit, class: u32, name: Sym, filter: Filter) Error!Found {
    var f: Found = .{ .mark = u.stack.len, .naming = class };
    // The common case first.
    if (try direct(u, u.decl(class).inner, name, no_limit, filter, f.mark)) {
        f.scope = u.decl(class).inner;
        return f;
    }
    try declaring(u, class, name, filter, f.mark, 0);
    const n = u.stack.len - f.mark;
    if (n == 0) return f;
    var where = u.stack.items[f.mark];
    if (n > 1) {
        // One that derives from all the others hides them when they are virtual bases; when it
        // reaches them by other ways the use is ambiguous, which the conversion to the base finds.
        const xs = u.stack.from(f.mark);
        var best: u32 = none;
        for (xs) |x| {
            var all = true;
            for (xs) |y| if (y != x and !derives(u, x, y)) {
                all = false;
            };
            if (all) best = x;
        }
        if (best == none) {
            // The same declaration brought in on several ways is no ambiguity.
            const top = u.stack.len;
            for (0..n) |i| _ = try direct(u, u.decl(u.stack.items[f.mark + i]).inner, name, no_limit, filter, top);
            f.ambiguous = u.stack.len - top != 1;
            best = where;
            if (!f.ambiguous) {
                const d = u.stack.items[top];
                u.stack.len = f.mark;
                f.scope = u.decl(d).scope;
                _ = try u.stack.add(d);
                return f;
            }
        }
        where = best;
    }
    u.stack.len = f.mark;
    f.scope = u.decl(where).inner;
    _ = try direct(u, f.scope, name, no_limit, filter, f.mark);
    return f;
}

/// Whether `to` is a base of `from`, near or far.
pub fn derives(u: *const Unit, from: u32, to: u32) bool {
    for (u.basesOf(from)) |b| if (b.class == to or (b.class != none and derives(u, b.class, to))) return true;
    return false;
}

const Directive = struct { space: u32, at: u32 };

/// The nearest namespace that holds both.
fn commonSpace(u: *const Unit, a: u32, b: u32) u32 {
    var x = u.namespaceAround(a);
    while (true) {
        var y = b;
        while (y != none) : (y = u.scope(y).parent) if (y == x) return x;
        if (u.scope(x).parent == none) return x;
        x = u.namespaceAround(u.scope(x).parent);
    }
}

/// A name without `::` before it, seen from scope `from`.
pub fn unqualified(u: *Unit, from: u32, name: Sym, limit: u32, filter: Filter) Error!Found {
    var f: Found = .{ .mark = u.stack.len };
    var directives: [64]Directive = undefined;
    var nd: u32 = 0;
    var s = from;
    while (s != none) : (s = u.scope(s).parent) {
        const x = u.scope(s).*;
        f.scope = s;
        if (x.kind == .class) {
            // The members of a struct of C are only seen behind `.` and `->`: `struct { T T; T b; }`.
            if (u.options.c and u.classOf(x.decl).objc == none) continue;
            const c = try inClass(u, x.decl, name, filter);
            if (c.any(u)) return c;
            continue;
        }
        const is_space = x.kind == .global or x.kind == .namespace;
        // Using-directives met on the way count where both namespaces are.
        var l = x.links;
        while (l != none) : (l = u.links.at(l).next) {
            const k = u.links.at(l).*;
            if (!modules.follows(u, k.by)) continue;
            if (k.inline_child) try addInner(u, &directives, &nd, k.scope) else try addDirective(u, &directives, &nd, k.scope, s);
        }
        var found = if (is_space) try withInline(u, s, name, limit, filter, f.mark) else try direct(u, s, name, limit, filter, f.mark);
        if (is_space) for (directives[0..nd]) |d| {
            if ((d.at == s or isInlineIn(u, d.at, s)) and try withInline(u, d.space, name, limit, filter, f.mark)) found = true;
        };
        if (found) {
            f.ambiguous = isMixed(u, f.items(u)) and !sameType(u, f.mark);
            return f;
        }
    }
    f.scope = none;
    return f;
}

/// Directives and unnamed namespaces inside inline namespace `space`: their names are seen from around it too.
fn addInner(u: *const Unit, list: *[64]Directive, n: *u32, space: u32) Error!void {
    var l = u.scope(space).links;
    while (l != none) : (l = u.links.at(l).next) {
        const k = u.links.at(l).*;
        if (!modules.follows(u, k.by)) continue;
        if (k.inline_child) try addInner(u, list, n, k.scope) else try addDirective(u, list, n, k.scope, space);
    }
}

/// Whether namespace `s` can be reached from `inner` through the ends of inline namespaces only.
fn isInlineIn(u: *const Unit, inner: u32, s: u32) bool {
    var x = inner;
    while (u.scope(x).is_inline) {
        x = u.namespaceAround(u.scope(x).parent);
        if (x == s) return true;
    }
    return false;
}

fn addDirective(u: *const Unit, list: *[64]Directive, n: *u32, space: u32, from: u32) Error!void {
    for (list[0..n.*]) |d| if (d.space == space) return;
    if (n.* == list.len) return error.NoSpace;
    list[n.*] = .{ .space = space, .at = commonSpace(u, from, space) };
    n.* += 1;
    // Directives inside that namespace, and inside its inline ones, count as well.
    var l = u.scope(space).links;
    while (l != none) : (l = u.links.at(l).next) {
        const k = u.links.at(l).*;
        if (!modules.follows(u, k.by)) continue;
        try addDirective(u, list, n, k.scope, if (k.inline_child) space else from);
    }
}

// ---- by the arguments ----

const Associated = struct {
    spaces: Visited = .{},
    classes: Visited = .{},
    /// The modules that classes and enumerations among them are attached to.
    modules: [16]Sym = undefined,
    nmodules: u32 = 0,

    fn module(a: *Associated, u: *const Unit, d: u32) void {
        const y = modules.attachedTo(u, d);
        if (y == none or a.nmodules == a.modules.len or std.mem.indexOfScalar(Sym, a.modules[0..a.nmodules], y) != null) return;
        a.modules[a.nmodules] = y;
        a.nmodules += 1;
    }
    fn space(a: *Associated, u: *const Unit, from: u32) Error!void {
        var s = u.namespaceAround(from);
        // The whole set of inline namespaces belongs together.
        while (u.scope(s).is_inline) s = u.namespaceAround(u.scope(s).parent);
        try a.addSpace(u, s);
    }
    fn addSpace(a: *Associated, u: *const Unit, s: u32) Error!void {
        if (!try a.spaces.enter(s)) return;
        var l = u.scope(s).links;
        while (l != none) : (l = u.links.at(l).next) if (u.links.at(l).inline_child) try a.addSpace(u, u.links.at(l).scope);
    }

    fn class(a: *Associated, u: *const Unit, d: u32) Error!void {
        if (!try a.classes.enter(d)) return;
        a.module(u, d);
        try a.space(u, u.decl(d).scope);
        if (u.memberOf(d)) |outer| {
            _ = try a.classes.enter(outer);
        }
        for (u.basesOf(d)) |b| if (b.class != none) try a.baseClass(u, b.class);
        if (u.decl(d).args != none) try a.args(u, u.decl(d).args);
    }
    /// Of a base its namespace counts, but not its template arguments.
    fn baseClass(a: *Associated, u: *const Unit, d: u32) Error!void {
        if (!try a.classes.enter(d)) return;
        a.module(u, d);
        try a.space(u, u.decl(d).scope);
        for (u.basesOf(d)) |b| if (b.class != none) try a.baseClass(u, b.class);
    }
    fn args(a: *Associated, u: *const Unit, l: types.Args) Error!void {
        for (u.types.argsOf(l)) |x| switch (x.kind) {
            .type => try a.ofType(u, x.ty),
            .pack => try a.args(u, x.x),
            .template => try a.space(u, u.decl(x.x).scope),
            else => {},
        };
    }
    fn ofType(a: *Associated, u: *const Unit, t: types.Type) Error!void {
        const n = u.types.node(t);
        switch (n.kind) {
            .pointer, .lref, .rref, .array, .atomic, .other_pointer, .complex, .vector => try a.ofType(u, n.a),
            .member_ptr => {
                try a.ofType(u, u.types.memberClass(t));
                try a.ofType(u, n.a);
            },
            .func => {
                try a.ofType(u, n.a);
                for (u.types.params_of(t)) |p| try a.ofType(u, p);
            },
            .record => try a.class(u, n.b),
            .enum_ => {
                a.module(u, n.b);
                try a.space(u, u.decl(n.b).scope);
                if (u.memberOf(n.b)) |outer| {
                    _ = try a.classes.enter(outer);
                }
            },
            else => {},
        }
    }
};

/// Adds the functions named `name` that the types of a call's arguments bring in to the results
/// from `mark` on.
pub fn byArguments(u: *Unit, name: Sym, args: []const types.Type, mark: u32) Error!void {
    var a: Associated = .{};
    for (args) |t| if (t != types.no_type) try a.ofType(u, t);
    for (a.spaces.list[0..a.spaces.n]) |s| {
        var d = u.named(s, name);
        while (d != none) : (d = u.decl(d).next) {
            const x = u.decl(d);
            const t = u.target_of(d);
            const y = u.decl(t);
            const is_function = y.kind == .function or (y.kind == .template and u.templateOf(t).pattern != none and u.decl(u.templateOf(t).pattern).kind == .function);
            if (!is_function) continue;
            // A friend that is declared nowhere else belongs to its class; `b` is the class.
            if (x.flags.hidden and std.mem.indexOfScalar(u32, a.classes.list[0..a.classes.n], x.b) == null) continue;
            if (!x.flags.hidden and !modules.visibleToCall(u, d, a.modules[0..a.nmodules])) continue;
            try push(u, mark, t);
        }
    }
}

// ---- tests ----

const testkit = @import("testkit.sig");

const Bench = struct {
    a: base.Arena,
    symbols: base.Symbols,
    log: base.Log,
    u: Unit,

    fn setup(b: *Bench) !void {
        b.a = .{ .mem = &testkit.memory };
        b.u = try unit.forTest(&b.a, &b.symbols, &b.log, .{});
    }
    fn space(b: *Bench, parent: u32, name: []const u8, is_inline: bool) !u32 {
        return b.u.decl(try b.u.newNamespace(parent, try b.symbols.intern(name), is_inline, 0)).inner;
    }
    fn func(b: *Bench, s: u32, name: []const u8) !u32 {
        return b.u.newFunction(.{ .kind = .function, .name = try b.symbols.intern(name), .scope = s }, .{});
    }
    fn count(b: *Bench, f: Found) usize {
        const n = f.items(&b.u).len;
        b.u.stack.len = f.mark;
        return n;
    }
};

test "namespaces" {
    var b: Bench = undefined;
    try b.setup();
    const u = &b.u;
    const f = try b.symbols.intern("f");
    const g = Unit.global;
    const outer = try b.space(g, "a", false);
    const inner = try b.space(outer, "v1", true);
    const other = try b.space(g, "b", false);
    _ = try b.func(outer, "f");
    _ = try b.func(inner, "f");
    const of = try b.func(other, "f");
    // The inline namespace's members are those of the outer one.
    try std.testing.expectEqual(@as(usize, 2), b.count(try inNamespace(u, outer, f, no_limit, .any)));
    try std.testing.expectEqual(@as(usize, 0), b.count(try unqualified(u, g, f, no_limit, .any)));
    // using namespace b; inside a block of a function in a.
    const block = try u.newScope(.block, outer, none);
    try u.addLink(block, other, false);
    // a::f hides what the directive brings to the global scope.
    try std.testing.expectEqual(@as(usize, 2), b.count(try unqualified(u, block, f, no_limit, .any)));
    const top = try u.newScope(.block, g, none);
    try u.addLink(top, other, false);
    const r = try unqualified(u, top, f, no_limit, .any);
    try std.testing.expectEqual(of, r.one(u));
    u.stack.len = r.mark;
    // Declared too late for a template.
    try std.testing.expectEqual(@as(usize, 0), b.count(try unqualified(u, top, f, of - 1, .any)));
}

test "classes" {
    var b: Bench = undefined;
    try b.setup();
    const u = &b.u;
    const f = try b.symbols.intern("f");
    const x = try u.newClass(Unit.global, try b.symbols.intern("X"), .class, 0);
    const y = try u.newClass(Unit.global, try b.symbols.intern("Y"), .class, 0);
    const z = try u.newClass(Unit.global, try b.symbols.intern("Z"), .class, 0);
    for ([_]u32{ x, y }) |c| _ = try u.bases.add(.{ .class = c, .ty = u.decl(c).ty });
    u.classOf(z).bases = 0;
    u.classOf(z).nbases = 2;
    const fx = try b.func(u.decl(x).inner, "f");
    var r = try inClass(u, z, f, .any);
    try std.testing.expectEqual(fx, r.one(u));
    u.stack.len = r.mark;
    _ = try b.func(u.decl(y).inner, "f");
    r = try inClass(u, z, f, .any);
    try std.testing.expect(r.ambiguous);
    u.stack.len = r.mark;
    _ = try b.func(u.decl(z).inner, "f");
    r = try inClass(u, z, f, .any);
    try std.testing.expect(!r.ambiguous and r.items(u).len == 1);
    u.stack.len = r.mark;
    // The class's own name.
    r = try unqualified(u, u.decl(z).inner, u.decl(z).name, no_limit, .any);
    try std.testing.expectEqual(z, r.one(u));
}

test "by the arguments" {
    var b: Bench = undefined;
    try b.setup();
    const u = &b.u;
    const s = try b.space(Unit.global, "n", false);
    const f = try b.func(s, "f");
    const c = try u.newClass(s, try b.symbols.intern("C"), .class, 0);
    const friend = try b.func(s, "f");
    u.decl(friend).flags.hidden = true;
    u.decl(friend).b = c;
    const e = try u.declare(.{ .kind = .enumeration, .scope = s });
    const te = try u.types.enumeration(e);
    const mark = u.stack.len;
    try byArguments(u, u.decl(f).name, &.{try u.types.pointer(te)}, mark);
    try std.testing.expectEqualSlices(u32, &.{f}, u.stack.from(mark));
    u.stack.len = mark;
    try byArguments(u, u.decl(f).name, &.{ .basic(.int), try u.types.lref(u.decl(c).ty) }, mark);
    try std.testing.expectEqual(@as(usize, 2), u.stack.from(mark).len);
}
