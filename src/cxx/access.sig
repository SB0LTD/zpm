//! @zpm/cxx: `private` and `protected`, [class.access]: who may name a member, make or destroy an
//! object, and go to a base. The rules are those of [class.access.base]: a member is judged as a
//! member of the class it was named in, and the place that names it by the classes and functions
//! around it and by their friends.
//!
//! Four ways:
//!  - `now`: an error at once. Behind `requires`, `decltype` in a signature and partial
//!    specializations it is one nobody hears, [temp.deduct]: the member is no answer there.
//!  - `later`: in front of a declarator nobody knows yet whose declaration it is
//!    (`A::Hidden A::f()`): the questions wait in `Parser.pending` for `settle`.
//!  - `nobody`: at once, by somebody who has nothing to do with any class: the built-in traits,
//!    [meta.unary.prop].
//!  - `off`: explicit specializations and instantiations may name everything, [temp.spec].
//! What is read with unbound parameters is not judged at all: its instances are.
//!
//! A friend that depends on template parameters (`template <class T> friend class A<T>::B;`) opens the
//! class to everybody: nothing that is right is refused.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lookup = @import("lookup.sig");
const parser = @import("parser.sig");
const spell = @import("spell.sig");

const none = base.none;
const Error = base.Error;
const Type = types.Type;
const Unit = unit.Unit;
const Access = unit.Access;
const Parser = parser.Parser;

pub const Mode = enum { now, later, nobody, off };

pub const What = enum { member, constructor, base_constructor, destructor, variable, base_destructor, up, down };

pub const Question = struct {
    what: What = .member,
    /// The member; of a conversion the base.
    d: u32,
    /// The class it was named in, or none: its own. Of a conversion the derived class.
    naming: u32 = none,
    /// The class of the object, or none.
    object: u32 = none,
    where: u32,
    /// Filled in when it waits.
    scope: u32 = none,
};

/// Who asks: what is around scope `scope`, and declaration `who` with what is around that.
const Place = struct { scope: u32, who: u32 = none };

/// Nobody has so many classes above each other: then there is no answer, and no error.
const deepest = 60;

// ---- questions ----

pub fn ask(p: *Parser, question: Question) Error!void {
    const u = p.u;
    if (p.unbound != 0 or p.access == .off or !u.options.access_control) return;
    var q = question;
    if (q.what != .up and q.what != .down) {
        const own = ownerOf(u, q.d) orelse return;
        // A class it is no member of can only come from a mistake here.
        if (q.naming == none or (q.naming != own and !lookup.derives(u, q.naming, own))) q.naming = own;
        // Nearly all of them.
        if (q.naming == own and (accessIn(u, own, q.d) orelse .public) == .public) return;
    }
    if (p.access == .later) {
        q.scope = p.scope;
        _ = try p.pending.add(q);
        return;
    }
    if (p.access == .nobody) return judge(p, &q, .{ .scope = none });
    return judge(p, &q, .{ .scope = p.scope, .who = p.who });
}

/// For what gives another answer when a member cannot be named: that cannot wait for a declarator. Returns
/// what `Parser.access` has to be again behind it.
pub fn atOnce(p: *Parser) Mode {
    const before = p.access;
    if (before == .later) p.access = .now;
    return before;
}

/// What tree `value` of a name keeps of the class it was looked up in. The lowest bit is not used.
pub fn keep(class: u32) u64 {
    return if (class == none) 0 else (@as(u64, class) + 1) << 32;
}
pub fn kept(value: u64) u32 {
    const c: u32 = @truncate(value >> 32);
    return if (c == 0) none else c - 1;
}

/// The name of a type or class template; others are asked about when it is known what is done with them.
pub fn named(p: *Parser, n: *const parser.Name) Error!void {
    const u = p.u;
    if (n.decl == none or n.naming == none) return;
    switch (u.decl(n.decl).kind) {
        .alias, .class, .enumeration => {},
        .template => switch (u.templateOf(n.decl).kind) {
            .class, .alias => {},
            else => return,
        },
        else => return,
    }
    return ask(p, .{ .d = n.decl, .naming = n.naming, .where = n.loc });
}

/// Member `d` of an object of class `object` (none: without one), whose name's tree has `value`.
pub fn member(p: *Parser, d: u32, value: u64, object: u32, where: u32) Error!void {
    const u = p.u;
    var naming = kept(value);
    if (naming == none) naming = object;
    try ask(p, .{ .d = d, .naming = naming, .object = object, .where = where });
    // `x.B::f()`: the object has to become a B first.
    if (object == none or naming == object or !needsObject(u, d) or !lookup.derives(u, object, naming)) return;
    return ask(p, .{ .what = .up, .d = naming, .naming = object, .where = where });
}

/// An implicit conversion of a class, or of a pointer to it or to a member of it, to its base (for
/// members: from the base).
pub fn conversion(p: *Parser, from: Type, to: Type, down: bool, where: u32) Error!void {
    const u = p.u;
    const t = &u.types;
    if (p.open_bases) return;
    const members = t.kind(from) == .member_ptr and t.kind(to) == .member_ptr;
    const x = classBehind(u, if (members) to else from) orelse return;
    const y = classBehind(u, if (members) from else to) orelse return;
    const a = if (down) y else x;
    const b = if (down) x else y;
    if (a == b or !lookup.derives(u, a, b)) return;
    return ask(p, .{ .what = if (down) .down else .up, .d = b, .naming = a, .where = where });
}
fn classBehind(u: *const Unit, ty: Type) ?u32 {
    const t = &u.types;
    return switch (t.kind(ty)) {
        .record => u.classType(ty),
        .pointer, .lref, .rref => u.classType(t.node(ty).a),
        .member_ptr => u.classType(t.memberClass(ty)),
        else => null,
    };
}

// ---- in front of declarators ----

pub const Held = struct { active: bool, mode: Mode, from: u32 };

/// From here on questions wait, if `active`, until `settle` says who asks. `release` belongs to it.
pub fn hold(p: *Parser, active: bool) Held {
    const h: Held = .{ .active = active, .mode = p.access, .from = p.pending.len };
    if (active and p.access == .now) p.access = .later;
    return h;
}
pub fn release(p: *Parser, h: *const Held) void {
    p.access = h.mode;
    p.pending.len = @min(p.pending.len, h.from);
}
/// The next declarator of the same declaration.
pub fn again(p: *Parser, h: *const Held) void {
    if (h.active) p.access = if (h.mode == .now) .later else h.mode;
}
/// What waits is asked by declaration `who`; what follows, an initializer or a body, is judged at once.
pub fn settle(p: *Parser, h: *const Held, who: u32) Error!void {
    if (!h.active) return;
    p.access = .now;
    const n = p.pending.len;
    var i = h.from;
    while (i < n) : (i += 1) {
        const q = p.pending.items[i];
        try judge(p, &q, .{ .scope = q.scope, .who = who });
    }
    p.pending.len = h.from;
}

// ---- friends ----

pub fn befriend(u: *Unit, class: u32, d: u32) Error!void {
    if (class == none or d == none) return;
    const c = u.classOf(class);
    var i = c.friends;
    while (i != none) : (i = u.friends.at(i).next) if (u.friends.at(i).decl == d) return;
    c.friends = try u.friends.add(.{ .decl = d, .next = c.friends });
}

/// Whether `d` is the friend `f`, or made from it.
fn isSame(u: *const Unit, d: u32, f: u32) bool {
    if (d == f) return true;
    const x = u.decl(d);
    const y = u.decl(f);
    if (y.kind == .template) {
        if (x.from == f) return true;
        if (x.kind == .template) return u.templateOf(d).primary == f;
        return x.from != none and u.decl(x.from).kind == .template and u.templateOf(x.from).primary == f;
    }
    // The signature of a template whose instance is the friend.
    return x.kind == .template and y.from == d;
}

fn isInside(u: *const Unit, d: u32, class: u32) bool {
    if (d == class) return true;
    var i = u.classOf(class).friends;
    while (i != none) : (i = u.friends.at(i).next) if (isSame(u, d, u.friends.at(i).decl)) return true;
    return false;
}

/// The declarations around a place: classes, functions and templates, from inside out.
const Around = struct {
    u: *const Unit,
    scope: u32,
    who: u32,
    fn next(a: *Around) ?u32 {
        while (true) {
            while (a.scope != none) {
                const s = a.u.scope(a.scope);
                a.scope = s.parent;
                switch (s.kind) {
                    .class, .function, .params, .template => if (s.decl != none) return s.decl,
                    else => {},
                }
            }
            if (a.who == none) return null;
            const w = a.who;
            a.who = none;
            a.scope = a.u.decl(w).scope;
            return w;
        }
    }
};
fn around(u: *const Unit, at: Place) Around {
    return .{ .u = u, .scope = at.scope, .who = at.who };
}

/// Whether the place is in a member or friend of `class`.
fn knows(u: *const Unit, at: Place, class: u32) bool {
    if (u.classOf(class).open_friends) return true;
    var a = around(u, at);
    while (a.next()) |d| if (isInside(u, d, class)) return true;
    return false;
}

// ---- access of a member in a class ----

/// What a declaration says, or the template it was made from.
fn written(u: *const Unit, d: u32) Access {
    const x = u.decl(d);
    if (x.from != none and u.decl(x.from).kind == .template and u.decl(x.from).scope == x.scope) return u.decl(x.from).flags.access;
    return x.flags.access;
}

/// The class `d` is a member of: that around an unnamed union, or around an enumeration without scope.
fn ownerOf(u: *const Unit, d: u32) ?u32 {
    var x = d;
    const s = u.decl(d).scope;
    if (s != none and u.scope(s).kind == .enumeration) {
        x = u.scope(s).decl;
        if (u.decl(x).flags.constexpr) return null;
    }
    var c = u.memberOf(x) orelse return null;
    while (u.decl(c).flags.anonymous) c = u.memberOf(c) orelse return null;
    return c;
}

/// The access of `d` as a member that class `n` itself declares or names by a using-declaration.
fn accessIn(u: *const Unit, n: u32, d: u32) ?Access {
    if (n == d) return .public;
    const inner = u.decl(n).inner;
    const x = u.decl(d);
    if (x.scope == inner) return written(u, d);
    var top = d;
    if (x.scope != none and u.scope(x.scope).kind == .enumeration) top = u.scope(x.scope).decl;
    if (top != d and u.decl(top).scope == inner) return u.decl(top).flags.access;
    var c = u.memberOf(top);
    while (c) |k| : (c = u.memberOf(k)) {
        if (!u.decl(k).flags.anonymous) break;
        if (u.decl(k).scope == inner) return u.decl(k).flags.access;
    }
    var i = u.named(inner, x.name);
    while (i != none) : (i = u.decl(i).next) {
        if (u.decl(i).kind != .using_shadow) continue;
        const t = u.target_of(i);
        if (t == d or (x.from != none and t == x.from)) return u.decl(i).flags.access;
    }
    return null;
}

/// The same for what `n` has from its bases too; null: it is nowhere, or private further up.
fn asMember(u: *const Unit, n: u32, d: u32, depth: u32) ?Access {
    if (depth > deepest) return .public;
    if (accessIn(u, n, d)) |a| return a;
    var best: ?Access = null;
    for (u.basesOf(n)) |b| {
        if (b.class == none) continue;
        const a = asMember(u, b.class, d, depth + 1) orelse continue;
        if (a == .private) continue;
        const m = if (@backingInt(a) > @backingInt(b.access)) a else b.access;
        if (best == null or @backingInt(m) < @backingInt(best.?)) best = m;
    }
    return best;
}

/// Whether what stands for `d` belongs to an object: then [class.protected] asks which one.
fn needsObject(u: *const Unit, d: u32) bool {
    const x = u.decl(d);
    return switch (x.kind) {
        .field => true,
        .function => !x.flags.static and u.funcOf(d).role != .destructor,
        else => false,
    };
}

/// A class around the place that derives from `n` and has the protected `d` (none: any) for this object.
fn heir(u: *const Unit, at: Place, n: u32, d: u32, object: u32) ?u32 {
    var a = around(u, at);
    while (a.next()) |c| {
        if (u.decl(c).kind != .class or c == n or !lookup.derives(u, c, n)) continue;
        if (d != none) {
            if (asMember(u, c, d, 0) == null) continue;
            if (object != none and needsObject(u, d) and object != c and !lookup.derives(u, object, c)) continue;
        }
        return c;
    }
    return null;
}

fn baseOpen(u: *const Unit, at: Place, n: u32, b: *const unit.Base) bool {
    return switch (b.access) {
        .public => true,
        .private => knows(u, at, n),
        .protected => knows(u, at, n) or heir(u, at, n, none, none) != null,
    };
}

/// [class.access.base]: member `d`, named in class `n`.
fn allowed(u: *const Unit, at: Place, n: u32, d: u32, object: u32, depth: u32) bool {
    if (depth > deepest) return true;
    if (asMember(u, n, d, 0)) |a| switch (a) {
        .public => return true,
        .private => if (knows(u, at, n)) return true,
        .protected => if (knows(u, at, n) or heir(u, at, n, d, object) != null) return true,
    };
    if (accessIn(u, n, d) != null) return false;
    // As a member of a base that can be reached from here.
    const own = ownerOf(u, d) orelse return true;
    for (u.basesOf(n)) |*b| {
        if (b.class == none or (b.class != own and !lookup.derives(u, b.class, own))) continue;
        if (baseOpen(u, at, n, b) and allowed(u, at, b.class, d, object, depth + 1)) return true;
    }
    return false;
}

/// Whether there is a way from class `from` up to `to` that is open.
fn reaches(u: *const Unit, at: Place, from: u32, to: u32, depth: u32) bool {
    if (from == to or depth > deepest) return true;
    for (u.basesOf(from)) |*b| {
        if (b.class == none or (b.class != to and !lookup.derives(u, b.class, to))) continue;
        if (baseOpen(u, at, from, b) and reaches(u, at, b.class, to, depth + 1)) return true;
    }
    // `to` as a member of a class around this place: a protected base of a private one is known there.
    var a = around(u, at);
    while (a.next()) |c| {
        if (u.decl(c).kind != .class or !lookup.derives(u, c, from)) continue;
        if (asBase(u, from, to, 0)) |m| if (m != .private) return true;
    }
    return false;
}
/// The access that a public member of base `to` has in `from`.
fn asBase(u: *const Unit, from: u32, to: u32, depth: u32) ?Access {
    if (from == to or depth > deepest) return .public;
    var best: ?Access = null;
    for (u.basesOf(from)) |b| {
        if (b.class == none) continue;
        const a = asBase(u, b.class, to, depth + 1) orelse continue;
        if (a == .private) continue;
        const m = if (@backingInt(a) > @backingInt(b.access)) a else b.access;
        if (best == null or @backingInt(m) < @backingInt(best.?)) best = m;
    }
    return best;
}

/// Whether the members the compiler makes for `class` may use `f`, a special member of the class `of`
/// of a base (`is_base`) or of a data member: if not they are deleted, [class.copy.ctor], [class.dtor].
pub fn canUse(u: *const Unit, class: u32, of: u32, f: u32, is_base: bool) bool {
    if (!u.options.access_control or written(u, f) == .public) return true;
    return allowed(u, .{ .scope = u.decl(class).inner }, of, f, if (is_base) none else of, 0);
}

// ---- the answer ----

fn judge(p: *Parser, q: *const Question, at: Place) Error!void {
    const u = p.u;
    const good = switch (q.what) {
        .up, .down => reaches(u, at, q.naming, q.d, 0),
        else => allowed(u, at, q.naming, q.d, q.object, 0),
    };
    if (good) return;
    // Who asks quietly only wants to know that it is so.
    if (u.log.quiet != 0) return p.failAt(q.where, "this is private or protected", none);
    var buf: [1200]u8 = undefined;
    const text = message(u, q, &buf);
    const e = p.failAt(q.where, "{s}", try u.symbols.intern(text));
    try explain(p, q, at);
    return e;
}

/// As Clang words it.
fn message(u: *const Unit, q: *const Question, buf: []u8) []const u8 {
    var first: [500]u8 = undefined;
    var second: [500]u8 = undefined;
    var w: std.Io.Writer = .fixed(buf);
    switch (q.what) {
        .up, .down => {
            const a = @tagName(asWritten(u, q));
            const d = spell.instance(u, q.naming, &first);
            const b = spell.instance(u, q.d, &second);
            if (q.what == .up) {
                w.print("cannot cast '{s}' to its {s} base class '{s}'", .{ d, a, b }) catch {};
            } else w.print("cannot cast {s} base class '{s}' to '{s}'", .{ a, b, d }) catch {};
        },
        else => {
            const own = ownerOf(u, q.d) orelse q.naming;
            const a = @tagName(asWritten(u, q));
            const c = spell.instance(u, own, &first);
            const kind = switch (q.what) {
                .base_constructor => constructorKind(u, q.d, own),
                else => "",
            };
            (switch (q.what) {
                .constructor => w.print("calling a {s} constructor of class '{s}'", .{ a, c }),
                .base_constructor => w.print("base class '{s}' has {s} {s}constructor", .{ c, a, kind }),
                .destructor => w.print("calling a {s} destructor of class '{s}'", .{ a, c }),
                .variable => w.print("variable of type '{s}' has {s} destructor", .{ c, a }),
                .base_destructor => w.print("base class '{s}' has {s} destructor", .{ c, a }),
                else => w.print("'{s}' is a {s} member of '{s}'", .{ shortName(u, q.d, &second), a, c }),
            }) catch {};
        },
    }
    return w.buffered();
}

fn shortName(u: *const Unit, d: u32, buf: []u8) []const u8 {
    if (u.decl(d).kind == .function and u.funcOf(d).role == .conversion) {
        // `operator int` has only its first word as a name.
        return spell.short(u, d, buf);
    }
    return if (u.decl(d).name == none) "(unnamed)" else u.text(u.decl(d).name);
}

fn constructorKind(u: *const Unit, f: u32, class: u32) []const u8 {
    const ps = u.types.params_of(u.decl(f).ty);
    if (ps.len == 0) return "default ";
    if (ps.len != 1 or !u.types.isRef(ps[0]) or !u.types.deref(ps[0]).sameBare(u.decl(class).ty)) return "";
    return if (u.types.kind(ps[0]) == .lref) "copy " else "move ";
}

/// `private` or `protected`: what the member says itself, or what the way to it does.
fn asWritten(u: *const Unit, q: *const Question) Access {
    if (q.what == .up or q.what == .down) return asBase(u, q.naming, q.d, 0) orelse .private;
    const own = ownerOf(u, q.d) orelse return .private;
    const a = accessIn(u, own, q.d) orelse .private;
    if (a != .public) return a;
    return asMember(u, q.naming, q.d, 0) orelse .private;
}

/// The note: where it says so.
fn explain(p: *Parser, q: *const Question, at: Place) Error!void {
    const u = p.u;
    if (q.what != .up and q.what != .down) {
        const own = ownerOf(u, q.d) orelse return;
        const a = accessIn(u, own, q.d) orelse return;
        if (a != .public) {
            if (a == .protected and q.object != none) if (heir(u, at, own, q.d, none)) |c| {
                var buf: [600]u8 = undefined;
                u.log.note(.note, u.decl(q.d).loc, "can only access this member on an object of type '{s}'", try u.symbols.intern(spell.instance(u, c, &buf)));
                return;
            };
            const x = u.decl(q.d);
            const d = if (x.from != none and u.decl(x.from).kind == .template and u.decl(x.from).scope == x.scope) x.from else q.d;
            const implicit = a == .private and u.classOf(own).key == .class and d < u.classOf(own).says;
            u.log.note(.note, u.decl(q.d).loc, if (implicit) "implicitly declared private here" else if (a == .private) "declared private here" else "declared protected here", none);
            return;
        }
    }
    // The first base on the way that is not public.
    const goal = if (q.what == .up or q.what == .down) q.d else ownerOf(u, q.d) orelse return;
    var c = q.naming;
    for (0..deepest) |_| {
        if (c == goal) return;
        const b = for (u.basesOf(c)) |x| {
            if (x.class == goal or (x.class != none and lookup.derives(u, x.class, goal))) break x;
        } else return;
        if (b.access != .public) {
            const text = if (b.access == .protected) "constrained by protected inheritance here" else if (b.implicit) "constrained by implicitly private inheritance here" else "constrained by private inheritance here";
            u.log.note(.note, b.loc, text, none);
            if (q.what != .up and q.what != .down) u.log.note(.note, u.decl(q.d).loc, "member is declared here", none);
            return;
        }
        c = b.class;
    }
}
