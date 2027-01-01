//! @zpm/cxx: classes: their definitions, members, the members the compiler declares itself, and
//! what follows from them (aggregate, trivial, abstract, ...).

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const objc = @import("objc.sig");
const unit = @import("unit.sig");
const kept = @import("kept.sig");
const lookup = @import("lookup.sig");
const modules = @import("modules.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const old_c = @import("old_c.sig");
const exprs = @import("expr.sig");
const stmts = @import("stmt.sig");
const template = @import("template.sig");
const check = @import("check.sig");
const constant = @import("constant.sig");
const traits = @import("traits.sig");
const constraints = @import("constraints.sig");
const deduce = @import("deduce.sig");
const comparisons = @import("compare.sig");
const access_ = @import("access.sig");
const ms_syntax = @import("ms_syntax.sig");
const gnu = @import("gnu.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Parser = parser.Parser;
const Unit = unit.Unit;
const Type = types.Type;

/// `class X`, `struct X { ... }`: the class meant. In `s.ty` instead, with none as the result,
/// when the name is a dependent type.
pub fn classSpecifier(p: *Parser, s: *decls.Spec) Error!u32 {
    const u = p.u;
    const where = p.loc();
    const start = p.pos;
    // Its members have sizes that are known.
    const lengths = p.lengths;
    p.lengths = .refuse;
    defer p.lengths = lengths;
    const key: unit.ClassKey = switch (p.kind()) {
        .kw_class => .class,
        .kw_struct => .@"struct",
        else => .@"union",
    };
    p.next();
    // An instantiation says which class this text defines.
    const making = p.making;
    p.making = none;
    var a: decls.Attributes = .{};
    try decls.attributes(p, &a);
    var n: parser.Name = .{ .loc = where };
    if (p.at(.ident) or p.at(.colon_colon)) n = try p.name(.{ .filter = .types, .declaring = true });
    var late: decls.Attributes = .{};
    try decls.attributes(p, &late);
    const is_final = p.at(.ident) and p.token().sym == u.known.final and (p.peek(1) == .l_brace or p.peek(1) == .colon);
    const defines = p.at(.l_brace) or p.at(.colon) or is_final;
    // `struct S __attribute__((ms_abi)) f(void);` says it of `f`.
    if (defines or p.at(.semi)) a.join(&late) else s.attributes.join(&late);
    if (making != none) {
        if (!defines) return making;
        try define(p, making, a);
        return making;
    }
    if (n.as_type != types.no_type and (u.types.isDependent(n.as_type) or !defines)) {
        if (defines) return p.failAt(where, "a specialization starts with 'template <>'", none);
        s.ty = n.as_type;
        return u.classType(n.as_type) orelse none;
    }
    var d = n.decl;
    // `struct less { ... };` and `class iterator;` are new classes, whatever has this name around them.
    // `using T = struct stat;` only names one.
    const named = start != 0 and switch (u.tokens[start - 1].kind) {
        .equal, .arrow, .kw_new, .kw_operator, .kw_const, .kw_volatile => true,
        else => false,
    };
    const declares = defines or (p.at(.semi) and !n.qualified and !s.flags.friend and !named);
    if (!declares) try access_.named(p, &n);
    // A struct of C belongs to no other one: it is seen outside too.
    const own = if (u.options.c and n.sym != none) placeFor(p) else p.scope;
    if (d != none and declares and !n.qualified and u.decl(d).scope != own) d = none;
    if (d != none and u.decl(d).kind == .alias) {
        // The name of an unnamed class made by typedef.
        d = u.types.declOf(u.decl(d).ty) orelse return p.failAt(n.loc, "'{s}' is no class", n.sym);
    }
    if (d != none and u.decl(d).kind == .template) return p.failAt(n.loc, "the template '{s}' needs arguments", n.sym);
    if (d != none and u.decl(d).kind == .template_param) {
        s.ty = u.decl(d).ty;
        return none;
    }
    if (d != none and u.decl(d).kind != .class) return p.failAt(n.loc, "'{s}' is no class", n.sym);
    if (s.flags.friend and d != none and !n.qualified) {
        // [namespace.memdef]: a friend is not looked for behind the innermost namespace.
        const place = placeFor(p);
        if (isSpace(u, place) and isSpace(u, u.decl(d).scope) and u.decl(d).scope != place) {
            var x = u.nextSame(u.named(u.home(place, n.sym), n.sym));
            while (x != none and u.decl(x).flags.hidden) x = u.nextSame(u.decl(x).next);
            if (x == none) d = none;
        }
    }
    const here = if (n.scope != none) u.home(n.scope, n.sym) else own;
    if (d != none and declares and u.decl(d).scope != here) {
        // A new class with the name of an outer one.
        if (n.qualified) return p.failAt(n.loc, "'{s}' is not declared there", n.sym);
        d = none;
    }
    // The class's own name inside it.
    if (d != none and defines and u.classOf(d).being_defined) return p.failAt(n.loc, "'{s}' is defined inside itself", n.sym);
    if (d == none) {
        if (n.qualified) return p.failAt(n.loc, "'{s}' is not declared there", n.sym);
        // `struct X* p;` declares X in the nearest namespace or block.
        const scope = if (declares or n.sym == none) own else placeFor(p);
        // A friend declaration can have been the first, or one of a module that is not seen here.
        d = if (n.sym == none) none else u.nextSame(u.named(scope, n.sym));
        while (d != none and !(u.decl(d).kind == .class and (u.decl(d).flags.hidden or !modules.visible(u, d)))) d = u.nextSame(u.decl(d).next);
        if (d == none) {
            d = try newClass(p, scope, n.sym, key, n.loc);
            if (s.flags.friend) u.decl(d).flags.hidden = true;
            u.decl(d).abi_tag = a.abi_tag;
            if (!defines) try kept.item(p, .{ .kind = .class, .a = d, .loc = n.loc, .scope = scope });
        } else if (!s.flags.friend) {
            u.decl(d).flags.hidden = false;
            u.decl(d).loc = n.loc;
            if (a.abi_tag != none) u.decl(d).abi_tag = a.abi_tag;
        }
        try decls.setLinkage(p, d, &a);
    } else if (!s.flags.friend) u.decl(d).flags.hidden = false;
    if (declares) try modules.again(u, d);
    if (defines) {
        const c = u.classOf(d);
        if (u.options.c and u.options.standard >= 23 and c.complete and n.sym != none) {
            // C23: the same once more is nothing new.
            const again = try newClass(p, u.decl(d).scope, none, key, n.loc);
            try define(p, again, a);
            if (!try old_c.sameMembers(p, d, again, 0)) return p.failAt(n.loc, "the class '{s}' is defined twice, with other members", n.sym);
            return d;
        }
        if (c.complete or !c.later.empty()) return p.failAt(n.loc, "the class '{s}' is defined twice", n.sym);
        c.key = key;
        if (!n.qualified and n.sym != none and ofInstance(p) and try overBody(p)) {
            c.later = .{ .start = start, .end = p.pos };
            c.pack = p.packing;
            c.vtordisp = p.vtordisp;
            return d;
        }
        // Defined outside of the class template it is in: its header's names count inside.
        if (n.qualified) u.scope(u.decl(d).inner).parent = try decls.inside(p, p.scope, here);
        // So do they in the list of its bases.
        const around = p.scope;
        defer p.scope = around;
        if (n.qualified) p.scope = u.scope(u.decl(d).inner).parent;
        try define(p, d, a);
        try kept.item(p, .{ .kind = .class, .a = d, .loc = n.loc, .scope = u.decl(d).scope, .defines = true });
    }
    return d;
}

/// Whether what is read are the members of an instance of a class template. [temp.inst]: the classes
/// declared in it are defined when they are needed; their members can name the class around them, which
/// is not complete yet.
fn ofInstance(p: *const Parser) bool {
    if (p.unbound != 0 or p.class == none or p.scope != p.u.decl(p.class).inner) return false;
    var c: ?u32 = p.class;
    while (c) |x| : (c = p.u.memberOf(x)) if (p.u.classOf(x).pattern != none) return true;
    return false;
}

fn isSpace(u: *const Unit, s: u32) bool {
    return s != none and (u.scope(s).kind == .global or u.scope(s).kind == .namespace);
}

/// Steps over bases and body if `;` follows; otherwise nothing is read.
fn overBody(p: *Parser) Error!bool {
    const m = p.mark();
    while (!p.at(.l_brace)) switch (p.kind()) {
        .l_paren, .l_square => try p.skipBalanced(),
        .semi, .eof => {
            p.back(m);
            return false;
        },
        .less => {
            const inner = p.mark();
            if (!try p.skipAngles()) {
                p.back(inner);
                p.next();
            }
        },
        else => p.next(),
    };
    try p.skipBalanced();
    if (p.at(.semi)) return true;
    p.back(m);
    return false;
}

pub fn placeFor(p: *Parser) u32 {
    var s = p.scope;
    while (true) switch (p.u.scope(s).kind) {
        .class, .params, .template, .enumeration => s = p.u.scope(s).parent,
        else => return s,
    };
}

pub fn newClass(p: *Parser, scope: u32, name: Sym, key: unit.ClassKey, where: u32) Error!u32 {
    const u = p.u;
    const d = try u.newClass(scope, name, key, where);
    const c = u.classOf(d);
    c.local = p.function != none;
    if (name == none) {
        c.number = u.scope(scope).count;
        u.scope(scope).count += 1;
    }
    u.decl(d).flags.internal = u.decl(u.scope(u.namespaceAround(scope)).decl).flags.internal;
    return d;
}

/// Bases and body of class `d`.
pub fn define(p: *Parser, d: u32, a: decls.Attributes) Error!void {
    const u = p.u;
    const c = u.classOf(d);
    const where = p.loc();
    if (p.at(.ident) and p.token().sym == u.known.final) {
        c.final = true;
        p.next();
    }
    c.being_defined = true;
    c.is_packed = a.is_packed;
    c.transparent = a.transparent;
    c.alignment = a.alignment;
    c.novtable = a.novtable;
    c.empty_bases = a.empty_bases;
    c.pack = p.packing;
    c.vtordisp = p.vtordisp;
    try decls.setLinkage(p, d, &a);
    const saved = .{ p.scope, p.class, p.this_type, p.greater_closes, p.function, p.lambda, p.access, p.who };
    defer {
        p.access = saved[6];
        p.who = saved[7];
        p.scope = saved[0];
        p.class = saved[1];
        p.this_type = saved[2];
        p.greater_closes = saved[3];
        p.function = saved[4];
        p.lambda = saved[5];
    }
    p.greater_closes = false;
    errdefer c.being_defined = false;
    p.access = .now;
    p.who = none;

    if (p.eat(.colon)) {
        // They are named as by a member of the class, that has these bases.
        const held = access_.hold(p, true);
        defer access_.release(p, &held);
        var x: BaseContext = .{ .class = d, .key = c.key };
        const mark = u.stack.len;
        while (true) {
            try p.element(&x, baseItem, baseOpen);
            if (!p.eat(.comma)) break;
        }
        c.bases = u.bases.len;
        const xs = u.stack.from(mark);
        var i: usize = 0;
        while (i + 2 < xs.len) : (i += 3) {
            const flags = xs[i + 1];
            _ = try u.bases.add(.{ .class = xs[i], .ty = u.decl(xs[i]).ty, .access = @fromBackingInt(@as(u2, @intCast(flags & 3))), .virtual = flags & 4 != 0, .implicit = flags & 8 != 0, .loc = xs[i + 2] });
            for (u.bases.items[c.bases .. u.bases.len - 1]) |b| if (b.class == xs[i]) return p.failAt(where, "'{s}' is twice a base of one class", u.decl(xs[i]).name);
        }
        c.nbases = u.bases.len - c.bases;
        u.stack.len = mark;
        try access_.settle(p, &held, d);
    }
    try p.expect(.l_brace);
    p.scope = u.decl(d).inner;
    p.class = d;
    p.lambda = none;
    p.this_type = try u.types.pointer(u.decl(d).ty);
    p.open_classes += 1;
    errdefer p.open_classes -|= 1;
    const late = p.late.len;

    var m: Members = .{ .access = if (c.key == .class) .private else .public, .fields = u.stack.len };
    defer u.stack.len = m.fields;
    while (!p.at(.r_brace)) {
        if (p.at(.eof)) return p.failAt(where, "the class has no '}'", none);
        try member(p, &m);
    }
    p.next();
    var after: decls.Attributes = .{};
    try decls.attributes(p, &after);
    c.is_packed = c.is_packed or after.is_packed;
    c.transparent = c.transparent or after.transparent;
    if (c.transparent) try gnu.checkTransparent(p, d, where);
    c.alignment = @max(c.alignment, after.alignment);

    const fields = u.stack.from(m.fields);
    c.fields = u.extra.len;
    c.nfields = @intCast(fields.len);
    _ = try u.extra.addAll(fields);
    try complete(p, d);
    c.being_defined = false;
    c.complete = true;
    try implicitMembers(p, d);
    if (c.ordered) try comparisons.implicitEquality(p, d);
    // The destructor may override a pure one.
    if (c.abstract) c.abstract = hasPure(p, d, d);

    p.open_classes -= 1;
    if (p.open_classes == 0) try readLate(p, late);
}

/// The class of a lambda has all it gets: its fields are on the stack from `mark`. `plain`: nothing
/// was captured, so it can be made without a value and assigned.
pub fn finishClosure(p: *Parser, d: u32, mark: u32, plain: bool) Error!void {
    const u = p.u;
    try finishKnown(p, d, mark, false);
    if (plain and u.options.standard >= 20) return;
    for ([_]Which{ .default_constructor, .copy_assignment, .move_assignment }) |w| {
        const f = try special(p, d, w);
        if (f != none) u.funcOf(f).deleted = true;
    }
}
/// The same for a class that the compiler makes without any text.
pub fn finishKnown(p: *Parser, d: u32, mark: u32, aggregate: bool) Error!void {
    const u = p.u;
    const c = u.classOf(d);
    const fields = u.stack.from(mark);
    c.fields = u.extra.len;
    c.nfields = @intCast(fields.len);
    _ = try u.extra.addAll(fields);
    u.stack.len = mark;
    try complete(p, d);
    c.aggregate = aggregate;
    c.being_defined = false;
    c.complete = true;
    try implicitMembers(p, d);
}

/// At the `{` with the instance variables of class `d`: they are pushed on the stack.
pub fn instanceVariables(p: *Parser, d: u32) Error!void {
    const u = p.u;
    const where = p.loc();
    const saved = .{ p.scope, p.class };
    defer {
        p.scope = saved[0];
        p.class = saved[1];
    }
    p.next();
    p.scope = u.decl(d).inner;
    p.class = d;
    var m: Members = .{ .access = .public, .fields = u.stack.len };
    while (!p.eat(.r_brace)) {
        if (p.at(.eof)) return p.failAt(where, "the class has no '}'", none);
        if (p.eat(.at)) {
            // `@private` and so on only advise.
            p.next();
            continue;
        }
        try member(p, &m);
    }
}

const BaseContext = struct { class: u32, key: unit.ClassKey };

/// Pushes the class and its flags: access, and 4 for virtual.
fn baseItem(x: *BaseContext, p: *Parser) Error!void {
    const u = p.u;
    var a: decls.Attributes = .{};
    const where = p.loc();
    try decls.attributes(p, &a);
    var given: ?unit.Access = null;
    var virtual = false;
    while (true) : (p.next()) switch (p.kind()) {
        .kw_virtual => virtual = true,
        .kw_public => given = .public,
        .kw_protected => given = .protected,
        .kw_private => given = .private,
        else => break,
    };
    const says = given orelse if (x.key == .class) unit.Access.private else .public;
    const n = try p.name(.{ .want_type = true, .filter = .types });
    const t = try decls.typeOfName(p, &n) orelse return p.failAt(n.loc, "'{s}' is no class", n.sym);
    if (u.types.kind(t) == .dependent) return;
    const c = u.classType(t) orelse return p.failAt(n.loc, "'{s}' is no class", n.sym);
    if (!u.classOf(c).complete) try template.complete(p, c, n.loc);
    if (u.classOf(c).final) return p.failAt(n.loc, "the class '{s}' is final", u.decl(c).name);
    if (u.classOf(c).key == .@"union") return p.failAt(n.loc, "a union cannot be a base", none);
    _ = try u.stack.add(c);
    _ = try u.stack.add(@as(u32, @backingInt(says)) | (if (virtual) @as(u32, 4) else 0) | (if (given == null) @as(u32, 8) else 0));
    _ = try u.stack.add(where);
}
fn baseOpen(_: *BaseContext, p: *Parser, _: u32) Error!void {
    return p.fail("'...' has no parameter pack before it");
}

// ---- members ----

const Members = struct {
    access: unit.Access,
    /// The fields so far are on the stack from here.
    fields: u32,
};

fn member(p: *Parser, m: *Members) Error!void {
    const u = p.u;
    switch (p.kind()) {
        .semi => return p.next(),
        .kw_public, .kw_protected, .kw_private => {
            m.access = switch (p.kind()) {
                .kw_public => .public,
                .kw_protected => .protected,
                else => .private,
            };
            if (u.classOf(p.class).says == none) u.classOf(p.class).says = u.decls.len;
            p.next();
            return p.expect(.colon);
        },
        .kw_using => return decls.using(p, m.access),
        .kw_static_assert => return decls.staticAssert(p),
        .kw_template => return template.declaration(p, m.access),
        .pragma => return decls.pragma(p),
        .kw___extension__ => p.next(),
        else => {},
    }
    if (try ms_syntax.condition(p)) |reads| {
        if (!reads) return;
        while (!p.at(.r_brace)) {
            if (p.at(.eof)) return p.fail("'}' is missing");
            try member(p, m);
        }
        return p.next();
    }
    if (try template.abbreviated(p, m.access)) return;
    const before = u.decls.len;
    var s = try decls.specifiers(p, true);
    if (p.at(.semi)) {
        p.next();
        // `friend X;`, `friend class X;`, `friend A<T>;`: a type that is no class has no functions.
        if (s.flags.friend) return access_.befriend(u, p.class, u.classType(s.ty) orelse if (s.tag != none and u.decl(s.tag).kind == .class) s.tag else none);
        if (u.options.c and s.ty != types.no_type and (s.tag == none or u.decl(s.tag).name != none)) {
            const inner = u.classType(s.ty) orelse none;
            // `struct { T; }`: with -fms-extensions the members of T are found here too.
            if (u.options.ms_extensions and inner != none and inner != p.class and u.classOf(inner).complete) {
                const at = u.stack.len - m.fields;
                const f = try namedMember(p, inner, s.ty, s.loc);
                u.fieldOf(f).index = at;
                _ = try u.stack.add(f);
            } else if (s.tag == none or u.decl(s.tag).kind != .enumeration) u.log.note(.warning, s.loc, "this declares nothing", none);
            return;
        }
        if (s.tag == none) return p.failAt(s.loc, "this declares nothing", none);
        const t = u.decl(s.tag);
        if (s.tag >= before) t.flags.access = m.access;
        if (t.kind == .class) {
            // The members of an unnamed struct or union are found in the class around it.
            if (t.name == none and u.classOf(s.tag).complete) {
                var flags = decls.flagsOf(p, &s);
                flags.access = m.access;
                const at = u.stack.len - m.fields;
                const f = try anonymousUnion(p, s.tag, flags, s.loc);
                u.fieldOf(f).index = at;
                _ = try u.stack.add(f);
            }
        }
        return;
    }
    // Not that of a class that was there: `struct X *next;`
    if (s.tag != none and s.tag >= before) u.decl(s.tag).flags.access = m.access;
    if (s.ty == types.no_type and !s.no_type and !p.at(.tilde) and !p.at(.kw_operator)) {
        // `friend A::A();`, `~A()` have a name first.
        if (!p.at(.ident) and !p.at(.colon_colon)) return p.fail("a member is expected here");
    }
    const ty = if (s.ty == types.no_type) Type.basic(.void) else s.ty;
    while (true) {
        // A bit-field may have no name.
        if (p.at(.colon)) {
            try field(p, m, &s, .{ .ty = ty, .loc = p.loc(), .written = s.written });
        } else {
            p.written = s.written;
            var d = try decls.declarator(p, ty, .named);
            var spec = s;
            try decls.attributes(p, &spec.attributes);
            try decls.conventions(p, &spec.attributes, &d, s.typedef);
            d.ty = try decls.vectorType(p, &spec.attributes, d.ty, d.loc);
            if (s.typedef) {
                _ = try u.declare(.{ .kind = .alias, .name = d.name.sym, .loc = d.loc, .scope = p.scope, .ty = d.ty, .flags = .{ .access = m.access } });
            } else if (u.types.kind(d.ty) == .func) {
                var override = false;
                var final = false;
                while (p.at(.ident)) {
                    if (p.token().sym == u.known.override) override = true else if (p.token().sym == u.known.final) final = true else break;
                    p.next();
                }
                const f = try decls.declareFunction(p, &spec, d, m.access);
                const x = u.funcOf(f);
                if (s.flags.friend) try access_.befriend(u, p.class, f) else {
                    x.override = override;
                    x.final = final;
                }
                if (!s.flags.friend and u.memberOf(f) == p.class) try overriding(p, f);
                if (try decls.functionEnd(p, f)) {
                    _ = p.eat(.semi);
                    return;
                }
            } else if (s.flags.static) {
                const v = try decls.declareVariable(p, &spec, d);
                u.decl(v).flags.access = m.access;
                if (s.flags.constexpr or s.flags.@"inline" or p.at(.equal) or p.at(.l_brace)) {
                    if (s.flags.constexpr) u.decl(v).flags.@"inline" = true;
                    if (p.isInstance() and !p.at(.semi) and !p.at(.comma) and !decidesType(p, d.ty)) {
                        // Read when somebody uses it: `decls.needInitializer`.
                        const start = p.pos;
                        if (p.at(.equal)) {
                            p.next();
                            _ = try p.skipInitializer();
                        } else try p.skipBalanced();
                        u.decl(v).init_tokens = .{ .start = start, .end = p.pos };
                        u.decl(v).flags.defined = true;
                    } else try decls.initializer(p, v);
                }
            } else {
                if (s.ty == types.no_type) return p.failAt(d.loc, "'{s}' is declared without a type", d.name.sym);
                try field(p, m, &spec, d);
            }
        }
        if (!p.eat(.comma)) break;
    }
    return p.expect(.semi);
}

/// Whether a variable of type `ty` gets its final type from its initializer.
fn decidesType(p: *const Parser, ty: Type) bool {
    const t = &p.u.types;
    return check.hasAuto(p, ty) or t.classToFind(ty) != null or (t.kind(ty) == .array and t.node(ty).flags.unknown);
}

fn field(p: *Parser, m: *Members, s: *const decls.Spec, d: decls.Declarator) Error!void {
    const u = p.u;
    const c = u.classOf(p.class);
    if (s.flags.@"extern" or s.flags.thread_local or s.flags.constexpr) return p.failAt(d.loc, "a data member cannot be declared like this", none);
    if (d.name.sym != none and (d.name.special != .plain or d.name.qualified)) return p.failAt(d.loc, "the name of a data member is expected here", none);
    var x: unit.Field = .{ .index = u.stack.len - m.fields, .no_unique_address = s.attributes.no_unique_address, .type_align = s.alignmentOf(p, d.ty) };
    if (p.eat(.colon)) {
        const e = try exprs.constantBeforeInitializer(p);
        x.is_bits = true;
        if (!u.types.isInteger(d.ty) and u.types.kind(d.ty) != .enum_) return p.failAt(d.loc, "a bit-field is an integer", none);
        const n = try constant.unsigned(p, e);
        if (n > 128) return p.failAt(d.loc, "the bit-field is too wide", none);
        if (n == 0 and d.name.sym != none) return p.failAt(d.loc, "a bit-field of no bits has no name", none);
        x.bits = @intCast(n);
    } else if (d.name.sym == none) return p.fail("the name of a member is expected here");
    const k = u.types.kind(d.ty);
    if (k == .void or k == .auto) return p.failAt(d.loc, "'{s}' cannot have this type", d.name.sym);
    if (u.classType(u.types.cvOf(d.ty))) |inner| if (!u.classOf(inner).complete) try template.complete(p, inner, d.loc);
    var f: unit.Decl = .{ .kind = .field, .name = d.name.sym, .loc = d.loc, .scope = p.scope, .ty = d.ty, .alignment = s.attributes.alignment };
    f.flags.access = m.access;
    f.flags.mutable = s.flags.mutable;
    if (p.at(.equal) or p.at(.l_brace)) {
        // Read when a constructor needs it. The `=` is kept.
        const start = p.pos;
        if (p.at(.equal)) {
            p.next();
            _ = try p.skipInitializer();
        } else try p.skipBalanced();
        f.init_tokens = .{ .start = start, .end = p.pos };
        c.has_default_init = true;
    }
    f.x = try u.fields.add(x);
    const i = try u.declare(f);
    kept.declared(p, i, d.written);
    _ = try u.stack.add(i);
}

/// An unnamed union (or struct) member or variable: its members are made visible around it.
pub fn anonymousUnion(p: *Parser, tag: u32, flags: unit.DeclFlags, where: u32) Error!u32 {
    const u = p.u;
    const in_class = u.scope(p.scope).kind == .class;
    var d: unit.Decl = .{ .kind = if (in_class) .field else .variable, .loc = where, .scope = p.scope, .ty = u.decl(tag).ty, .flags = flags };
    d.flags.anonymous = true;
    if (in_class) d.x = try u.fields.add(.{});
    const v = try u.declare(d);
    u.decl(tag).flags.anonymous = true;
    if (!in_class) {
        const outside = switch (u.scope(p.scope).kind) {
            .global, .namespace => true,
            else => false,
        };
        if (outside and !flags.static) return p.failAt(where, "an unnamed union of a namespace must be static", none);
        try check.initialize(p, v, .none, none, where);
        u.decl(v).flags.defined = true;
    }
    try expose(p, tag, p.scope, where);
    return v;
}

/// The same for a class that has a name of its own, and can be used elsewhere: only the field says that
/// it has none (rules.throughUnnamed).
fn namedMember(p: *Parser, class: u32, ty: Type, where: u32) Error!u32 {
    const u = p.u;
    var d: unit.Decl = .{ .kind = .field, .loc = where, .scope = p.scope, .ty = ty };
    d.flags.anonymous = true;
    d.x = try u.fields.add(.{});
    const f = try u.declare(d);
    try expose(p, class, p.scope, where);
    return f;
}

/// The fields keep their own declarations; expr.sig finds the way through the unnamed ones.
fn expose(p: *Parser, tag: u32, scope: u32, where: u32) Error!void {
    const u = p.u;
    for (0..u.classOf(tag).nfields) |i| {
        const f = u.fieldsOf(tag)[i];
        const x = u.decl(f);
        if (x.name == none) {
            if (x.flags.anonymous) try expose(p, u.classType(x.ty).?, scope, where);
            continue;
        }
        var old = u.named(scope, x.name);
        while (old != none) : (old = u.decl(old).next) if (!u.isType(old)) return p.failAt(where, "'{s}' is declared twice", x.name);
        _ = try u.declare(.{ .kind = .using_shadow, .name = x.name, .loc = where, .scope = scope, .a = f });
    }
}

/// `using Base::Base;`
pub fn inheritConstructors(p: *Parser, b: u32, where: u32) Error!void {
    const u = p.u;
    const own = try decls.constructorName(p);
    var d = u.named(u.decl(b).inner, own);
    while (d != none) : (d = u.decl(d).next) {
        const x = u.decl(d).*;
        if (x.kind == .template) {
            const t = u.templateOf(d).*;
            const i = try template.newTemplate(p, .{ .params = t.params, .count = t.nparams, .scope = none, .requires = t.requires }, p.scope, t.lexical, own, where, x.flags.access, .{ .decl = 0, .kind = .function, .defined = true, .tokens = t.tokens, .pattern = t.pattern, .inherits = d });
            u.templateOf(i).seen_until = t.seen_until;
            continue;
        }
        if (x.kind != .function) continue;
        const ps = u.types.params_of(x.ty);
        if (ps.len == 0) continue;
        if (ps.len == 1 and u.types.deref(ps[0]).sameBare(u.decl(b).ty)) continue;
        // One of the class's own with the same parameters hides it.
        var mine = u.named(p.scope, own);
        while (mine != none and !(u.decl(mine).kind == .function and decls.sameSignature(p, u.decl(mine).ty, x.ty) and template.sameTokens(p, u.funcOf(mine).requires_tokens, u.funcOf(d).requires_tokens))) mine = u.decl(mine).next;
        if (mine != none) continue;
        const f = inheritedFunction(u, d, own, p.scope, where);
        _ = try u.newFunction(f.decl, f.func);
    }
}
/// A constructor in the class `scope` that calls `d`, the one of the base, with its parameters.
fn inheritedFunction(u: *const Unit, d: u32, name: base.Sym, scope: u32, where: u32) struct { decl: unit.Decl, func: unit.Func } {
    const x = u.decl(d).*;
    var f = u.funcOf(d).*;
    f.synthesized = true;
    f.trivial = false;
    f.body = none;
    f.body_tokens = .{};
    f.init_tokens = .{};
    // `a`: the constructor of the base that it calls.
    return .{ .decl = .{ .kind = .function, .name = name, .loc = where, .scope = scope, .ty = x.ty, .flags = .{ .@"inline" = true, .defined = true, .constexpr = x.flags.constexpr, .access = x.flags.access }, .a = d, .inner = x.inner }, .func = f };
}
/// What the inherited template `t` makes when that of the base has made `d`. Only the template finds it.
pub fn inheritedInstance(p: *Parser, t: u32, d: u32) Error!u32 {
    const u = p.u;
    const o = u.decl(t).*;
    var f = inheritedFunction(u, d, o.name, o.scope, o.loc);
    f.decl.x = try u.funcs.add(f.func);
    f.decl.from = t;
    return u.declareUnnamed(f.decl);
}

// ---- virtual functions ----

/// The function in `class` itself that has the name and parameters of `f`, or none.
pub fn sameIn(p: *const Parser, class: u32, f: u32) u32 {
    const u = p.u;
    const x = u.decl(f);
    var d = u.named(u.decl(class).inner, x.name);
    while (d != none) : (d = u.decl(d).next) {
        const y = u.decl(d);
        if (y.kind == .function and y.scope == u.decl(class).inner and (u.funcOf(d).role == .destructor or decls.sameSignature(p, x.ty, y.ty))) return d;
    }
    return none;
}

fn overriddenIn(p: *const Parser, class: u32, f: u32) u32 {
    const u = p.u;
    for (u.basesOf(class)) |b| {
        const d = sameIn(p, b.class, f);
        if (d != none and u.funcOf(d).virtual) return d;
        const deeper = overriddenIn(p, b.class, f);
        if (deeper != none) return deeper;
    }
    return none;
}

/// Finds out whether a new member function is virtual because of a base.
fn overriding(p: *Parser, f: u32) Error!void {
    const u = p.u;
    const x = u.funcOf(f);
    const d = u.decl(f);
    if (x.role == .constructor or d.flags.static) {
        if (x.virtual) return p.failAt(d.loc, "'{s}' cannot be virtual", d.name);
        return;
    }
    const old = overriddenIn(p, p.class, f);
    if (old != none) {
        x.virtual = true;
        if (u.funcOf(old).final) return p.failAt(d.loc, "'{s}' overrides a final function", d.name);
        if (u.types.node(u.decl(old).ty).flags.noexcept and !u.types.node(d.ty).flags.noexcept and d.flags.defined) return p.failAt(d.loc, "'{s}' may throw, unlike the function it overrides", d.name);
    } else if (x.override) return p.failAt(d.loc, "'{s}' overrides nothing", d.name);
    if (x.virtual) u.classOf(p.class).polymorphic = true;
}

/// The last function on the way down to `class` that overrides `f`, or `f` itself.
pub fn finalOverrider(p: *const Parser, class: u32, f: u32) u32 {
    const u = p.u;
    const own = sameIn(p, class, f);
    if (own != none) return own;
    for (u.basesOf(class)) |b| {
        const d = finalOverrider(p, b.class, f);
        // Only through bases that have the function.
        if (d != f and lookup.derives(u, b.class, u.memberOf(f).?)) return d;
    }
    return f;
}

fn hasPure(p: *const Parser, whole: u32, class: u32) bool {
    const u = p.u;
    var d = u.scope(u.decl(class).inner).first;
    while (d != none) : (d = u.decl(d).sibling) {
        if (u.decl(d).kind == .function and u.funcOf(d).pure and u.funcOf(finalOverrider(p, whole, d)).pure) return true;
    }
    for (u.basesOf(class)) |b| if (hasPure(p, whole, b.class)) return true;
    return false;
}

// ---- what follows from the members ----

fn classOfField(u: *const Unit, f: u32) ?u32 {
    var t = u.decl(f).ty;
    while (u.types.kind(t) == .array) t = u.types.node(t).a;
    return u.classType(t);
}

/// All that is known when the last member has been read.
fn complete(p: *Parser, d: u32) Error!void {
    const u = p.u;
    const c = u.classOf(d);
    var has_own_copy = false;
    var has_destructor = false;
    var f = u.scope(u.decl(d).inner).first;
    while (f != none) : (f = u.decl(f).sibling) {
        if (u.decl(f).kind == .template and u.templateOf(f).pattern != none) {
            const t = u.decl(u.templateOf(f).pattern);
            if (t.kind == .function and u.funcOf(u.templateOf(f).pattern).role == .constructor) c.has_user_constructor = true;
        }
        if (u.decl(f).kind != .function) continue;
        const x = u.funcOf(f);
        switch (x.role) {
            .constructor => {
                c.has_user_constructor = true;
                if (isCopyLike(u, f)) has_own_copy = has_own_copy or !x.defaulted;
            },
            .destructor => has_destructor = has_destructor or !x.defaulted,
            .operator => if (x.op == .equal and isCopyLike(u, f)) {
                has_own_copy = has_own_copy or !x.defaulted;
            },
            else => {},
        }
    }
    for (u.basesOf(d)) |b| c.polymorphic = c.polymorphic or u.classOf(b.class).polymorphic;
    c.abstract = hasPure(p, d, d);

    var has_virtual_base = false;
    var all_public_bases = true;
    for (u.basesOf(d)) |b| {
        has_virtual_base = has_virtual_base or b.virtual;
        all_public_bases = all_public_bases and b.access == .public;
    }
    var access: ?unit.Access = null;
    var one_access = true;
    var all_public = true;
    var plain = true;
    var standard = !c.polymorphic and !has_virtual_base;
    for (u.fieldsOf(d)) |i| {
        const x = u.decl(i);
        const a = x.flags.access;
        if (access != null and access.? != a) one_access = false;
        access = a;
        if (a != .public and x.name != none) all_public = false;
        if (u.types.isRef(x.ty)) {
            standard = false;
            plain = false;
        }
        if (objc.isManaged(u, x.ty)) {
            plain = false;
            if (u.options.c and c.objc == none and !c.block and !u.tokens[p.pos].flags.system) return p.failAt(x.loc, "structures with objects that ARC counts are not supported yet in C: __unsafe_unretained", none);
        }
        if (classOfField(u, i)) |k| {
            plain = plain and u.classOf(k).pod;
            standard = standard and u.classOf(k).standard_layout;
        }
    }
    // Only one class of the hierarchy has data, and no base has the type of the first member.
    var with_data: u32 = @intFromBool(c.nfields != 0);
    for (u.basesOf(d)) |b| {
        const k = u.classOf(b.class);
        standard = standard and k.standard_layout;
        if (hasData(u, b.class)) with_data += 1;
        if (c.nfields != 0) if (classOfField(u, u.fieldsOf(d)[0])) |first| {
            if (first == b.class) standard = false;
        };
    }
    c.standard_layout = standard and one_access and with_data <= 1;
    const younger = u.options.standard >= 20;
    // A base of a base that is virtual has nobody in a list who makes it: as with GCC, such a class has none.
    c.aggregate = !(c.has_user_constructor and (younger or hasProvided(u, d))) and all_public and !c.polymorphic and !hasVirtualBase(u, d) and all_public_bases;
    c.pod = plain and all_public and c.nbases == 0 and !c.polymorphic and !c.has_user_constructor and !has_own_copy and !has_destructor and !c.has_default_init;
}

fn hasVirtualBase(u: *const Unit, d: u32) bool {
    for (u.basesOf(d)) |b| if (b.virtual or hasVirtualBase(u, b.class)) return true;
    return false;
}

fn hasData(u: *const Unit, d: u32) bool {
    if (u.classOf(d).nfields != 0) return true;
    for (u.basesOf(d)) |b| if (hasData(u, b.class)) return true;
    return false;
}

/// A constructor that is neither defaulted nor deleted in the class.
fn hasProvided(u: *const Unit, d: u32) bool {
    var f = u.scope(u.decl(d).inner).first;
    while (f != none) : (f = u.decl(f).sibling) {
        if (u.decl(f).kind == .function and u.funcOf(f).role == .constructor and !u.funcOf(f).defaulted and !u.funcOf(f).deleted) return true;
    }
    return false;
}

/// The type of what `f`, which is copy-like, copies or moves.
fn source(u: *const Unit, f: u32) types.Type {
    return u.types.params_of(u.decl(f).ty)[@intFromBool(u.funcOf(f).explicit_this)];
}

/// Takes one object of the class itself: `X const&`, `X&&` ...
pub fn isCopyLike(u: *const Unit, f: u32) bool {
    const c = u.memberOf(f) orelse return false;
    const ps = u.types.params_of(u.decl(f).ty);
    const first: usize = @intFromBool(u.funcOf(f).explicit_this);
    if (ps.len <= first or !u.types.deref(ps[first]).sameBare(u.decl(c).ty)) return false;
    for (u.paramsOf(f)[first + 1 ..]) |x| if (u.decl(x).init_tokens.empty() and u.decl(x).init == none) return false;
    return true;
}

/// [special]: of several with the same parameters, the one whose constraints hold and say most.
fn isEligible(p: *Parser, f: u32) Error!bool {
    const u = p.u;
    const x = u.funcOf(f);
    if (!x.requires_tokens.empty() and !try traits.constraintsHold(p, f)) return false;
    var i = u.named(u.decl(f).scope, u.decl(f).name);
    while (i != none) : (i = u.decl(i).next) {
        if (i == f or u.decl(i).kind != .function or u.funcOf(i).requires_tokens.empty()) continue;
        if (x.role != .destructor and !decls.sameSignature(p, u.decl(i).ty, u.decl(f).ty)) continue;
        if (try traits.constraintsHold(p, i) and try constraints.compareFunctions(p, i, f) > 0) return false;
    }
    return true;
}

pub const Which = enum { default_constructor, copy_constructor, move_constructor, copy_assignment, move_assignment, destructor };

/// The class's special member function, or none. For moving, the copying one if there is no other.
pub fn special(p: *Parser, d: u32, which: Which) Error!u32 {
    const u = p.u;
    const name = switch (which) {
        .default_constructor, .copy_constructor, .move_constructor => try decls.constructorName(p),
        .copy_assignment, .move_assignment => try u.symbols.intern("operator="),
        .destructor => try u.symbols.intern("~"),
    };
    var copy: u32 = none;
    var f = u.named(u.decl(d).inner, name);
    while (f != none) : (f = u.decl(f).next) {
        if (u.decl(f).kind != .function) continue;
        if (!try isEligible(p, f)) continue;
        switch (which) {
            .destructor => return f,
            .default_constructor => {
                // One that is inherited never is it.
                var needs = u.decl(f).a != none;
                for (u.paramsOf(f)) |x| needs = needs or (u.decl(x).init_tokens.empty() and u.decl(x).init == none);
                if (!needs) return f;
            },
            else => if (isCopyLike(u, f)) {
                const moves = u.types.kind(source(u, f)) == .rref;
                const wants = which == .move_constructor or which == .move_assignment;
                if (moves == wants) return f;
                if (!moves) copy = f;
            },
        }
    }
    return copy;
}

const Quality = struct { trivial: bool = true, deleted: bool = false, noexcept: bool = true, constexpr: bool = true };

/// What a member function made by the compiler is like: as good as those of the bases and members it calls.
fn quality(p: *Parser, d: u32, which: Which) Error!Quality {
    const u = p.u;
    const c = u.classOf(d).*;
    var q: Quality = .{};
    if (which != .destructor and c.polymorphic) q.trivial = false;
    for (0..c.nbases) |i| {
        const b = u.bases.items[c.bases + i];
        if (b.virtual) {
            q.trivial = q.trivial and which == .destructor;
            q.constexpr = q.constexpr and u.options.standard >= 26;
        }
        try join(p, &q, d, b.class, which, true);
    }
    const assigns = which == .copy_assignment or which == .move_assignment;
    for (0..c.nfields) |i| {
        const f = u.fieldsOf(d)[i];
        const x = u.decl(f).*;
        if (which == .default_constructor) {
            if (!x.init_tokens.empty()) {
                q.trivial = false;
                // Whether it throws is only known when it is read.
                continue;
            }
            if (u.types.isRef(x.ty)) q.deleted = true;
            if (c.key != .@"union" and u.types.cvOf(x.ty).is_const and classOfField(u, f) == null) q.deleted = true;
        }
        if (assigns and (u.types.isRef(x.ty) or (u.types.cvOf(x.ty).is_const and classOfField(u, f) == null))) q.deleted = true;
        if (which == .copy_constructor and u.types.kind(x.ty) == .rref) q.deleted = true;
        if (objc.isManaged(u, x.ty)) {
            // ARC counts the object.
            q.trivial = false;
            q.constexpr = false;
            if (c.key == .@"union") q.deleted = true;
        }
        if (classOfField(u, f)) |k| {
            const before = q;
            try join(p, &q, d, k, which, false);
            // A union does nothing for its members: what is not trivial is deleted.
            if (c.key == .@"union" and before.trivial and !q.trivial) q.deleted = true;
        }
    }
    return q;
}

/// The constructor that one of the class's templates makes for no arguments, or none.
fn fromTemplate(p: *Parser, d: u32) Error!u32 {
    const u = p.u;
    var f = u.named(u.decl(d).inner, try decls.constructorName(p));
    while (f != none) : (f = u.decl(f).next) {
        if (u.decl(f).kind != .template) continue;
        if (try deduce.deduceCall(p, f, none, &.{}, u.decl(d).loc, null)) |made| return made;
    }
    return none;
}

/// `k`: the class of a base (`is_base`) or a member of class `d`.
fn join(p: *Parser, q: *Quality, d: u32, k: u32, which: Which, is_base: bool) Error!void {
    const u = p.u;
    var f = try special(p, k, which);
    // `template <bool B = true, class = enable_if_t<B>> C();`
    if (f == none and which == .default_constructor) f = try fromTemplate(p, k);
    if (f == none) {
        // Only templates or constructors with arguments.
        q.deleted = true;
        q.trivial = false;
        return;
    }
    const x = u.funcOf(f);
    if (!x.noexcept_tokens.empty() and p.open_classes == 0) try decls.readNoexcept(p, f);
    q.trivial = q.trivial and x.trivial;
    q.deleted = q.deleted or x.deleted or !access_.canUse(u, d, k, f, is_base);
    q.noexcept = q.noexcept and u.types.node(u.decl(f).ty).flags.noexcept;
    q.constexpr = q.constexpr and u.decl(f).flags.constexpr;
    // What is made is destroyed again when a later part throws.
    if (which == .default_constructor or which == .copy_constructor or which == .move_constructor) {
        const t = try special(p, k, .destructor);
        if (t != none and (u.funcOf(t).deleted or !access_.canUse(u, d, k, t, is_base))) q.deleted = true;
    }
}

/// Declares the special members the program left out, and settles those it defaulted.
fn implicitMembers(p: *Parser, d: u32) Error!void {
    const u = p.u;
    const c = u.classOf(d);
    const own = u.decl(d).ty;
    var declared: std.enums.EnumArray(Which, u32) = .initFill(none);
    var any_constructor = false;
    var f = u.scope(u.decl(d).inner).first;
    while (f != none) : (f = u.decl(f).sibling) {
        const k = u.decl(f).kind;
        if (k == .template and u.templateOf(f).inherits == none and u.templateOf(f).pattern != none and u.decl(u.templateOf(f).pattern).kind == .function and u.funcOf(u.templateOf(f).pattern).role == .constructor) any_constructor = true;
        if (k != .function) continue;
        const x = u.funcOf(f);
        // Those that are inherited do not take the place of the class's own.
        if (x.role == .constructor and u.decl(f).a != none) continue;
        if (!try isEligible(p, f)) continue;
        const copies = isCopyLike(u, f);
        const moves = copies and u.types.kind(source(u, f)) == .rref;
        switch (x.role) {
            .constructor => {
                any_constructor = true;
                if (copies) declared.set(if (moves) .move_constructor else .copy_constructor, f);
                if (x.nparams == 0) declared.set(.default_constructor, f);
            },
            .destructor => declared.set(.destructor, f),
            .operator => if (x.op == .equal and copies) declared.set(if (moves) .move_assignment else .copy_assignment, f),
            else => {},
        }
    }
    const moved = declared.get(.move_constructor) != none or declared.get(.move_assignment) != none;
    const no_moves = moved or declared.get(.copy_constructor) != none or declared.get(.copy_assignment) != none or declared.get(.destructor) != none;
    const by_const = try u.types.lref(try u.types.withCv(own, true, false));
    const by_move = try u.types.rref(own);
    const order = [_]Which{ .destructor, .default_constructor, .copy_constructor, .move_constructor, .copy_assignment, .move_assignment };
    for (order) |w| {
        var i = declared.get(w);
        if (i == none) {
            const wanted = switch (w) {
                .default_constructor => !any_constructor,
                .move_constructor, .move_assignment => !no_moves,
                else => true,
            };
            if (!wanted) continue;
            const name = switch (w) {
                .destructor => try u.symbols.intern("~"),
                .copy_assignment, .move_assignment => try u.symbols.intern("operator="),
                else => try decls.constructorName(p),
            };
            const params: []const Type = switch (w) {
                .copy_constructor, .copy_assignment => &.{by_const},
                .move_constructor, .move_assignment => &.{by_move},
                else => &.{},
            };
            const result = if (w == .copy_assignment or w == .move_assignment) try u.types.lref(own) else Type.basic(.void);
            const scope = try u.newScope(.function, u.decl(d).inner, none);
            const list = u.extra.len;
            for (params) |t| _ = try u.extra.add(try u.declare(.{ .kind = .parameter, .loc = u.decl(d).loc, .scope = scope, .ty = t, .a = 0 }));
            i = try u.newFunction(.{
                .kind = .function,
                .name = name,
                .loc = u.decl(d).loc,
                .scope = u.decl(d).inner,
                .inner = scope,
                .ty = try u.types.func(result, params, .{}),
                .flags = .{ .@"inline" = true, .defined = true },
            }, .{
                .role = switch (w) {
                    .destructor => .destructor,
                    .copy_assignment, .move_assignment => .operator,
                    else => .constructor,
                },
                .op = if (w == .copy_assignment or w == .move_assignment) .equal else .eof,
                .implicit = true,
                .defaulted = true,
                .params = list,
                .nparams = @intCast(params.len),
            });
            u.scope(scope).decl = i;
            if (w == .destructor) {
                const x = u.funcOf(i);
                x.virtual = overriddenIn(p, d, i) != none;
                c.polymorphic = c.polymorphic or x.virtual;
            }
            // Moving was declared: copying is gone.
            if (moved and (w == .copy_constructor or w == .copy_assignment)) u.funcOf(i).deleted = true;
        }
        const x = u.funcOf(i);
        if (!x.defaulted) {
            x.trivial = false;
            continue;
        }
        const q = try quality(p, d, w);
        x.synthesized = true;
        x.trivial = q.trivial and !(w == .destructor and x.virtual);
        // One the program defaulted and that cannot be is deleted as well; a move that cannot be is as if it were not there.
        if (q.deleted) {
            if (x.implicit and (w == .move_constructor or w == .move_assignment)) u.decl(i).flags.hidden = true else x.deleted = true;
        }
        if (q.constexpr and (w != .destructor or u.options.standard >= 20)) u.decl(i).flags.constexpr = true;
        if (x.noexcept_tokens.empty()) {
            var info = u.types.funcInfo(u.decl(i).ty);
            info.noexcept = info.noexcept or q.noexcept;
            const t = u.decl(i).ty;
            u.decl(i).ty = try u.types.func(u.types.node(t).a, u.types.params_of(t), info);
        }
    }
    const t = try special(p, d, .destructor);
    c.trivial_destructor = t != none and u.funcOf(t).trivial and !u.funcOf(t).deleted;
    // Trivially copyable: every copy or move that exists is trivial, and one exists.
    var all = true;
    var some = false;
    for ([_]Which{ .copy_constructor, .move_constructor, .copy_assignment, .move_assignment }) |w| {
        const i = try special(p, d, w);
        if (i == none or u.funcOf(i).deleted) continue;
        some = true;
        all = all and u.funcOf(i).trivial;
    }
    c.trivial_copy = all and some and c.trivial_destructor;
    c.pod = c.pod and c.trivial_copy;
}

/// `A::~A() = default;` after the class: its body is made as for one defaulted in the class, but this
/// file has it like any other function, and it is not trivial.
pub fn defaultedOutside(p: *Parser, f: u32, where: u32) Error!void {
    const u = p.u;
    const x = u.funcOf(f);
    if (!x.defaulted or x.synthesized or x.deleted) return;
    const d = u.memberOf(f) orelse return;
    if (!u.classOf(d).complete or u.types.isDependent(u.decl(d).ty)) return;
    const copies = isCopyLike(u, f);
    const moves = copies and u.types.kind(source(u, f)) == .rref;
    const w: Which = switch (x.role) {
        .destructor => .destructor,
        .constructor => if (moves) .move_constructor else if (copies) .copy_constructor else if (x.nparams == 0) .default_constructor else return p.failAt(where, "this constructor cannot be defaulted", none),
        .operator => if (x.op != .equal) return else if (moves) .move_assignment else if (copies) .copy_assignment else return p.failAt(where, "this operator cannot be defaulted", none),
        else => return p.failAt(where, "'{s}' cannot be defaulted", u.decl(f).name),
    };
    if ((try quality(p, d, w)).deleted) return p.failAt(where, "'{s}' cannot be defaulted: a base or member does not allow it", u.decl(f).name);
    x.synthesized = true;
    x.trivial = false;
}

/// Whether a class or one around it was made from a template: its bodies are read when they are used.
pub fn isInstance(u: *const Unit, d: u32) bool {
    var x = d;
    while (true) {
        if (u.decl(x).from != none) return true;
        x = u.memberOf(x) orelse return false;
    }
}

/// The body of `f` is read when somebody needs it, but means what is declared now. Those of
/// templates know that from their template.
pub fn keepView(p: *const Parser, f: u32) void {
    const u = p.u;
    const x = u.funcOf(f);
    // In C a name of a file is one thing only.
    if (u.options.c or x.sees != none or u.decl(f).from != none) return;
    if (u.memberOf(f)) |c| if (isInstance(u, c)) return;
    x.sees = @min(p.limit, u.decls.len - 1);
}

/// What waited for the end of the outermost class.
fn readLate(p: *Parser, from: u32) Error!void {
    const u = p.u;
    var i = from;
    while (i < p.late.len) : (i += 1) {
        const l = p.late.at(i).*;
        if (l.kind == .noexcept_spec) try decls.readNoexcept(p, l.decl);
    }
    i = from;
    while (i < p.late.len) : (i += 1) {
        const l = p.late.at(i).*;
        if (l.kind != .body) continue;
        const f = u.funcOf(l.decl);
        const c = u.memberOf(l.decl);
        const system = u.tokens[f.body_tokens.start].flags.system;
        if (system) keepView(p, l.decl);
        if (system or p.depth != 0 or (c != null and isInstance(u, c.?)) or p.u.log.quiet != 0) continue;
        try stmts.functionBody(p, l.decl);
    }
    p.late.len = from;
}
