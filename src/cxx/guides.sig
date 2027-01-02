//! @zpm/cxx: the arguments of a class template found from what an object is made of: `pair p(1, 2);`,
//! [over.match.class.deduct].
//!
//! A name without its arguments is a type `auto` that remembers the template (`Types.classToFind`).
//! What finds the arguments are functions whose results are the class: guides. They are declared
//! under a name that no program can write, next to the class template. Those the program wrote are
//! ordinary declarations; the others are made here, once, from the constructors in the tokens of
//! the class template. A constructor's parameters can name types that are members of the class:
//! those members that are aliases are declared again in a scope between the template's arguments
//! and the constructor, wherever arguments are bound (`scoped`). A constructor that needs other
//! members for its parameters gives no guide.
//!
//! A class without constructors has guides for aggregates: one for each number of values, made when
//! it is asked for, with the types of the first bases and members. Members whose types are classes
//! declared inside of the class give none, and neither do inner braces that are left out.
//!
//! The name of an alias template: the guides are those of the class it stands for. What the alias says of the
//! arguments of the class counts as written, or is added when its own arguments are known, and a guide
//! whose class the alias cannot give is left out (`deduce.Alias`).

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const traits = @import("traits.sig");
const template = @import("template.sig");
const deduce = @import("deduce.sig");
const convert = @import("convert.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Type = types.Type;
const Args = types.Args;

/// The name of the guides of a class template `name`.
pub fn symbol(p: *Parser, name: Sym) Error!Sym {
    var buf: [600]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "guide@{s}", .{p.u.text(name)}) catch return error.NoSpace;
    return p.u.symbols.intern(s);
}

/// Whether `d` is a class template, or an alias, whose arguments can be found this way.
pub fn canFind(p: *const Parser, d: u32) bool {
    if (d == none or p.u.decl(d).kind != .template) return false;
    const k = p.u.templateOf(d).kind;
    return k == .class or k == .alias;
}

pub const How = struct {
    braces: bool = false,
    /// Not after `=`.
    explicit: bool = false,
};

/// The class that `ty`, a class template without arguments, stands for when an object is made
/// from the settled trees `args`.
pub fn find(p: *Parser, ty: Type, args: []const u32, how: How, where: u32) Error!Type {
    const u = p.u;
    const t = u.types.classToFind(ty).?;
    if (u.templateOf(t).kind == .alias) return throughAlias(p, t, ty, args, how, where);
    return findFor(p, t, ty, args, how, null, where);
}

fn findFor(p: *Parser, t: u32, ty: Type, args: []const u32, how: How, alias: ?deduce.Alias, where: u32) Error!Type {
    const u = p.u;
    const called = u.decl(if (alias) |a| a.t else t).name;
    // Another object of the same template in braces is copied.
    if (how.braces and args.len == 1) if (u.classType(u.tree(args[0]).ty)) |c| if (u.decl(c).from == t and (alias == null or try deduce.fitsAlias(p, alias.?, u.decl(c).ty, where))) {
        return u.types.withCv(u.decl(c).ty, ty.is_const, ty.is_volatile);
    };
    try makeAll(p, t);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    var d = u.named(u.decl(t).scope, try symbol(p, u.decl(t).name));
    while (d != none) : (d = u.decl(d).next) _ = try u.stack.add(d);
    const more = try ofAggregate(p, t, args);
    if (more != none) _ = try u.stack.add(more);
    var c: convert.Call = .{ .candidates = u.stack.from(mark), .args = args, .where = where, .no_explicit = !how.explicit, .alias = alias };
    var r: convert.Result = .none;
    if (how.braces and args.len != 0) {
        // Those that take a std::initializer_list come first, with the whole list.
        const lists = u.stack.len;
        for (mark..lists) |i| if (takesList(p, u.stack.items[i])) {
            _ = try u.stack.add(u.stack.items[i]);
        };
        if (u.stack.len > lists) {
            const whole = try p.make(.{ .op = .braced, .b = try u.makeList(args), .loc = where, .ty = .basic(.braced) });
            var first = c;
            first.candidates = u.stack.items[lists..u.stack.len];
            first.args = &.{whole};
            r = try convert.choose(p, first);
        }
        c.candidates = u.stack.items[mark..lists];
    }
    if (r == .none) r = try convert.choose(p, c);
    switch (r) {
        .decl => |f| {
            if (u.funcOf(f).deleted) return p.failAt(where, "the deduction guide of '{s}' for these values is deleted", called);
            const found = u.types.node(u.decl(f).ty).a;
            if (u.classType(found) == null or u.types.isDependent(found)) return p.failAt(where, "the deduction guide of '{s}' does not lead to a class", called);
            return u.types.withCv(found, ty.is_const, ty.is_volatile);
        },
        .ambiguous => return p.failAt(where, "the arguments of the template '{s}' cannot be found: more than one constructor or guide fits", called),
        else => return p.failAt(where, "the arguments of the template '{s}' cannot be found from these values", called),
    }
}

fn throughAlias(p: *Parser, t: u32, ty: Type, args: []const u32, how: How, where: u32) Error!Type {
    const u = p.u;
    if (p.depth >= Parser.max_depth) return p.failAt(where, "templates need each other too deeply", none);
    p.depth += 1;
    defer p.depth -= 1;
    const pattern = try template.aliasPattern(p, t, where);
    const n = u.types.node(pattern).*;
    if (n.kind != .template_id or u.decl(n.b).kind != .template) return p.failAt(where, "the template '{s}' needs arguments", u.decl(t).name);
    const open = try u.types.withCv(try u.types.classOf(n.b), ty.is_const or pattern.is_const, ty.is_volatile or pattern.is_volatile);
    if (u.templateOf(n.b).kind != .class) return p.failAt(where, "the template '{s}' needs arguments", u.decl(t).name);
    return findFor(p, n.b, open, args, how, .{ .t = t, .class = n.b, .args = n.hi }, where);
}

/// Whether the first parameter of a guide is a std::initializer_list.
fn takesList(p: *const Parser, d: u32) bool {
    const u = p.u;
    if (u.decl(d).kind == .template and u.templateOf(d).aggregate) return false;
    const f = if (u.decl(d).kind == .template) u.templateOf(d).pattern else d;
    if (f == none or u.decl(f).kind != .function) return false;
    const ps = u.types.params_of(u.decl(f).ty);
    if (ps.len == 0) return false;
    const q = u.types.deref(ps[0]);
    if (u.classType(q)) |c| return traits.initializerListOf(p, c) != null;
    return u.types.kind(q) == .template_id and traits.isInitializerListTemplate(p, u.types.node(q).b);
}

// ---- guides of aggregates ----

const Elements = struct {
    class: bool,
    /// It is no aggregate, or not understood.
    bad: bool = false,

    fn superclass(e: *Elements, p: *Parser) Error!void {
        var a: decls.Attributes = .{};
        try decls.attributes(p, &a);
        var open = !e.class;
        while (true) : (p.next()) switch (p.kind()) {
            .kw_virtual => e.bad = true,
            .kw_public => open = true,
            .kw_private, .kw_protected => open = false,
            else => break,
        };
        e.bad = e.bad or !open;
        const n = try p.name(.{ .want_type = true, .filter = .types });
        const ty = try decls.typeOfName(p, &n) orelse return p.failAt(n.loc, "'{s}' is no class", n.sym);
        _ = try p.u.stack.add(ty.raw());
    }
    fn superclasses(_: *Elements, p: *Parser, from: u32) Error!void {
        const list = p.u.stack.items[from..p.u.stack.len];
        for (list) |*x| x.* = (try p.u.types.expansion(.of(x.*))).raw();
    }
};

/// Pushes the types of the bases and members that the values in braces are for, as they are with
/// what is bound in `scope`. False: this class is none that can be made from such values.
fn elements(p: *Parser, t: u32, scope: u32) Error!bool {
    const u = p.u;
    const x = u.templateOf(t).*;
    const body = try bodyOf(p, x.tokens) orelse return false;
    var e: Elements = .{ .class = u.tokens[x.tokens.start].kind == .kw_class };
    if (u.tokens[x.tokens.start].kind == .kw_union) return false;
    p.scope = scope;
    p.greater_closes = false;
    // The bases stand between a `:` and the body.
    p.pos = x.tokens.start;
    while (p.pos + 1 < body and !p.at(.colon)) {
        if (p.at(.l_paren) or p.at(.l_square)) try p.skipBalanced() else p.next();
    }
    if (p.at(.colon)) {
        p.next();
        while (true) {
            try p.element(&e, Elements.superclass, Elements.superclasses);
            if (!p.eat(.comma)) break;
        }
    }
    var open = !e.class;
    var i = body;
    while (!e.bad and !ends(p, i)) {
        const after = try behind(p, i);
        defer i = after;
        p.pos = i;
        p.scope = scope;
        p.greater_closes = false;
        switch (p.kind()) {
            .kw_public => open = true,
            .kw_private, .kw_protected => open = false,
            .semi, .kw_using, .kw_typedef, .kw_friend, .kw_static_assert, .kw_template, .kw_static, .tilde, .kw_operator, .pragma => {},
            .kw_virtual => return false,
            .kw_struct, .kw_class, .kw_union, .kw_enum => {
                const named = p.peek(1) == .ident or p.peek(1) == .kw_class or p.peek(1) == .kw_struct;
                while (!p.at(.l_brace) and !p.at(.semi)) p.next();
                // A type declared here; an unnamed one is a member, and one with a member behind it has a type nobody knows here.
                if (p.at(.l_brace)) {
                    try p.skipBalanced();
                    if (!p.at(.semi) or !named) return false;
                    continue;
                }
                p.pos = i;
                if (!try membersAt(p, open)) return false;
            },
            else => if (!try membersAt(p, open)) return false,
        }
    }
    return !e.bad;
}

/// At a declaration in the class: pushes the types of the data members it declares.
fn membersAt(p: *Parser, open: bool) Error!bool {
    const u = p.u;
    const s = try decls.specifiers(p, true);
    if (s.flags.static or s.typedef or s.flags.friend or p.at(.semi)) return true;
    if (s.virtual) return false;
    // `operator bool()`
    if (s.ty == types.no_type) return p.at(.kw_operator) or p.at(.tilde);
    while (true) {
        if (p.at(.colon)) {
            // A bit-field without a name is no element.
            return true;
        }
        const d = try decls.declarator(p, s.ty, .named);
        if (u.types.kind(d.ty) == .func) return true;
        if (!open) return false;
        _ = try u.stack.add(d.ty.raw());
        var a: decls.Attributes = .{};
        try decls.attributes(p, &a);
        if (p.eat(.colon) or p.eat(.equal)) _ = try p.skipInitializer();
        if (p.at(.l_brace)) try p.skipBalanced();
        if (!p.eat(.comma)) return p.at(.semi);
    }
}

/// [over.match.class.deduct]: the guide of the aggregate `t` for these values, or none.
fn ofAggregate(p: *Parser, t: u32, args: []const u32) Error!u32 {
    const u = p.u;
    const x = u.templateOf(t).*;
    if (!x.aggregate or args.len == 0 or args.len > 256) return none;
    for (args) |a| if (u.tree(a).op == .designated) return none;
    if (p.depth >= Parser.max_depth) return p.failAt(u.decl(t).loc, "templates need each other too deeply", none);
    const saved = p.*;
    const late = p.late.len;
    const mark = u.stack.len;
    const refused = u.log.refused;
    u.log.quiet += 1;
    defer {
        p.* = saved;
        p.late.len = late;
        u.stack.len = mark;
        u.log.quiet -= 1;
        u.log.refused = refused;
    }
    const outer = try u.newScope(.template, x.lexical, none);
    const h = try sameParameters(p, x.params, x.nparams, outer);
    var own = h;
    own.requires = x.requires;
    template.clean(p, outer);
    p.unbound = 1;
    p.depth += 1;
    const self = try u.types.templateId(t, try template.identity(p, t));
    const inner = try members(p, t, self, outer);
    const good = elements(p, t, inner) catch |e| if (e == error.NoSpace) return e else false;
    if (!good) return none;
    var n = u.stack.len - mark;
    const open = n != 0 and u.types.kind(.of(u.stack.items[u.stack.len - 1])) == .expansion;
    if (!open) {
        if (n < args.len) return none;
        n = @intCast(args.len);
    }
    for (0..n) |i| {
        const ty: Type = .of(u.stack.items[mark + i]);
        if (u.types.kind(ty) != .array or i >= args.len) continue;
        // An array by its reference, so that its length can be found.
        const a = u.tree(args[i]);
        if (a.op == .braced) {
            u.stack.items[mark + i] = (try u.types.rref(ty)).raw();
        } else if (a.op == .string) {
            u.stack.items[mark + i] = (try u.types.lref(try u.types.withCv(ty, true, false))).raw();
        } else return none;
    }
    const f = try newAggregate(p, t, inner, self, u.stack.items[mark..][0..n]);
    const o = u.decl(t).*;
    const g = try template.newTemplate(p, own, o.scope, x.lexical, none, o.loc, .public, .{ .decl = 0, .kind = .function, .defined = true, .pattern = f, .guides = t, .aggregate = true });
    u.templateOf(g).seen_until = u.decls.len;
    return g;
}

/// A guide with parameters of the types `list` (as numbers).
fn newAggregate(p: *Parser, t: u32, scope: u32, self: Type, list: []const u32) Error!u32 {
    const u = p.u;
    var buf: [256]Type = undefined;
    if (list.len > buf.len) return error.NoSpace;
    for (list, 0..) |x, i| buf[i] = .of(x);
    const inner = try u.newScope(.function, scope, none);
    var ids: [256]u32 = undefined;
    for (buf[0..list.len], 0..) |ty, i| ids[i] = try u.declare(.{ .kind = .parameter, .loc = u.decl(t).loc, .scope = inner, .ty = ty, .a = @intCast(i), .flags = .{ .pack = u.types.kind(ty) == .expansion } });
    const l = u.extra.len;
    _ = try u.extra.addAll(ids[0..list.len]);
    return newGuide(p, t, inner, try u.types.func(self, buf[0..list.len], .{}), .{ .role = .guide, .params = l, .nparams = @intCast(list.len) });
}

/// The same for all arguments: `scope` has the names of the class as they are with them.
fn aggregateFor(p: *Parser, g: u32, self: Type, scope: u32, where: u32) Error!u32 {
    const u = p.u;
    const x = u.templateOf(g).*;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    template.clean(p, scope);
    p.depth += 1;
    if (!try elements(p, x.guides, scope)) return p.failAt(where, "the members of this class are not understood", none);
    const list = u.types.params_of(u.decl(x.pattern).ty);
    var n = u.stack.len - mark;
    if (list.len == 0 or u.types.kind(list[list.len - 1]) != .expansion) n = @intCast(@min(n, list.len));
    for (0..@min(n, list.len)) |i| {
        const ty: Type = .of(u.stack.items[mark + i]);
        if (u.types.kind(ty) != .array) continue;
        const k = u.types.kind(u.types.params_of(u.decl(x.pattern).ty)[i]);
        if (k == .rref) u.stack.items[mark + i] = (try u.types.rref(ty)).raw();
        if (k == .lref) u.stack.items[mark + i] = (try u.types.lref(try u.types.withCv(ty, true, false))).raw();
    }
    return newAggregate(p, x.guides, scope, self, u.stack.items[mark..][0..n]);
}

// ---- guides from constructors ----

/// Makes the guides that the program did not write, when the class template is defined.
fn makeAll(p: *Parser, t: u32) Error!void {
    const u = p.u;
    const x = u.templateOf(t).*;
    if (x.guide or !x.defined) return;
    u.templateOf(t).guide = true;
    if (p.depth >= Parser.max_depth) return p.failAt(u.decl(t).loc, "templates need each other too deeply", none);
    const saved = p.*;
    const late = p.late.len;
    const mark = u.stack.len;
    defer {
        p.* = saved;
        p.late.len = late;
        u.stack.len = mark;
    }
    // The template's parameters again, for functions that have them all.
    const outer = try u.newScope(.template, x.lexical, none);
    const h = try sameParameters(p, x.params, x.nparams, outer);
    template.clean(p, outer);
    p.unbound = 1;
    p.depth += 1;
    const args = try template.identity(p, t);
    const self = try u.types.templateId(t, args);
    const inner = try members(p, t, self, outer);
    // The class as it is: `A(A<T>) -> A<T>`.
    {
        const scope = try u.newScope(.function, outer, none);
        const l = u.extra.len;
        _ = try u.extra.add(try u.declare(.{ .kind = .parameter, .loc = u.decl(t).loc, .scope = scope, .ty = self, .a = 0 }));
        const f = try newGuide(p, t, scope, try u.types.func(self, &.{self}, .{}), .{ .role = .guide, .params = l, .nparams = 1 });
        try declare(p, t, h, f, .{});
    }
    var some = false;
    var i = try bodyOf(p, x.tokens) orelse return;
    while (!ends(p, i)) {
        const next = try behind(p, i);
        defer i = next;
        p.pos = i;
        p.scope = inner;
        p.greater_closes = false;
        u.log.quiet += 1;
        defer u.log.quiet -= 1;
        const refused = u.log.refused;
        fromMember(p, t, h, self, &some) catch |e| if (e == error.NoSpace) return e;
        u.log.refused = refused;
    }
    // Without a constructor there is the one without arguments.
    if (!some) {
        u.templateOf(t).aggregate = true;
        const scope = try u.newScope(.function, outer, none);
        const f = try newGuide(p, t, scope, try u.types.func(self, &.{}, .{}), .{ .role = .guide, .params = u.extra.len, .nparams = 0 });
        try declare(p, t, h, f, .{});
    }
}

/// Copies of the template parameters, declared in `scope`.
fn sameParameters(p: *Parser, from: u32, n: u32, scope: u32) Error!template.Header {
    const u = p.u;
    var buf: [template.max_params]unit.TemplateParam = undefined;
    for (0..n) |i| {
        buf[i] = u.template_params.at(from + @as(u32, @intCast(i))).*;
        const o = u.decl(buf[i].decl).*;
        buf[i].decl = try u.declare(.{ .kind = .template_param, .name = o.name, .loc = o.loc, .scope = scope, .ty = o.ty });
    }
    const first = try u.template_params.addAll(buf[0..n]);
    for (0..n) |i| {
        const k = first + @as(u32, @intCast(i));
        u.decl(u.template_params.at(k).decl).x = k;
    }
    return .{ .params = first, .count = n, .scope = scope };
}

fn newGuide(p: *Parser, t: u32, scope: u32, ty: Type, how: unit.Func) Error!u32 {
    const u = p.u;
    const o = u.decl(t).*;
    const x = try u.funcs.add(how);
    const f = try u.declareUnnamed(.{ .kind = .function, .name = try symbol(p, o.name), .loc = o.loc, .scope = o.scope, .inner = scope, .ty = ty, .x = x });
    u.scope(scope).decl = f;
    return f;
}

/// The guide with the pattern `f`, for the class template `t`.
fn declare(p: *Parser, t: u32, h: template.Header, f: u32, tokens: unit.Range) Error!void {
    const u = p.u;
    const o = u.decl(t).*;
    const g = try template.newTemplate(p, h, o.scope, u.templateOf(t).lexical, u.decl(f).name, o.loc, .public, .{ .decl = 0, .kind = .function, .defined = true, .tokens = tokens, .pattern = f, .guides = t });
    u.templateOf(g).seen_until = u.decls.len;
}

/// At a member of the class: a guide if it is a constructor. `some`: there is a constructor.
fn fromMember(p: *Parser, t: u32, h: template.Header, self: Type, some: *bool) Error!void {
    const u = p.u;
    var own = h;
    own.requires = .{};
    if (p.at(.kw_template) and p.peek(1) == .less) {
        p.next();
        const m = p.pos;
        // Only for a constructor is it worth reading.
        if (!try p.skipAngles()) return;
        if (p.at(.kw_requires)) {
            p.next();
            try decls.skipConstraint(p);
        }
        if (constructorAt(p, u.decl(t).name) == null) return;
        some.* = true;
        p.pos = m;
        own = try template.headerAfter(p, h);
    }
    const start = p.pos;
    if (constructorAt(p, u.decl(t).name) == null) return;
    some.* = true;
    const f = try constructor(p, t, self, start);
    try declare(p, t, own, f, .{ .start = start, .end = p.pos });
}

/// The guide of the constructor at token `start`, whose result is `self`.
fn constructor(p: *Parser, t: u32, self: Type, start: u32) Error!u32 {
    const u = p.u;
    p.pos = start;
    const c = constructorAt(p, u.decl(t).name) orelse return p.fail("a constructor is expected here");
    const is_explicit = c.explicit and (c.condition.empty() or try decls.readCondition(p, c.condition));
    p.pos = c.at;
    const d = try decls.declarator(p, .basic(.void), .named);
    const part = d.func orelse return p.fail("a constructor is expected here");
    const old = u.types.node(d.ty).*;
    const f = try newGuide(p, t, part.scope, try u.types.func(self, u.types.params_of(d.ty), .{ .variadic = old.flags.variadic }), .{ .role = .guide, .explicit = is_explicit, .requires_tokens = part.requires_tokens });
    try decls.adoptParameters(p, f, part, false);
    return f;
}

const Found = struct { at: u32, explicit: bool = false, condition: unit.Range = .{} };

/// Whether a constructor of the class `name` is declared at the parser's place: where its name is.
fn constructorAt(p: *Parser, name: Sym) ?Found {
    const start = p.pos;
    defer p.pos = start;
    var r: Found = .{ .at = none };
    while (true) switch (p.kind()) {
        .kw_constexpr, .kw_consteval, .kw_inline, .kw___extension__ => p.next(),
        .kw_explicit => {
            r.explicit = true;
            p.next();
            if (!p.at(.l_paren)) continue;
            const from = p.pos + 1;
            p.skipBalanced() catch return null;
            r.condition = .{ .start = from, .end = p.pos - 1 };
        },
        .kw___attribute__, .kw___declspec => {
            p.next();
            if (!p.at(.l_paren)) return null;
            p.skipBalanced() catch return null;
        },
        .l_square => {
            if (p.peek(1) != .l_square) return null;
            p.skipBalanced() catch return null;
        },
        .ident => {
            if (p.token().sym != name or p.peek(1) != .l_paren) return null;
            r.at = p.pos;
            return r;
        },
        else => return null,
    };
}

/// The function of a guide made here, for all its arguments.
pub fn instance(p: *Parser, g: u32, args: Args, where: u32) Error!u32 {
    const u = p.u;
    const x = u.templateOf(g).*;
    const t = x.guides;
    const self = u.decl(try template.classFor(p, t, try classArgs(p, g, args), where)).ty;
    const scope = try template.bind(p, g, x.params, args);
    var f: u32 = undefined;
    if (x.aggregate) {
        f = try aggregateFor(p, g, self, scope, where);
    } else if (x.tokens.empty()) {
        const inner = try u.newScope(.function, scope, none);
        const l = u.extra.len;
        const copies = u.funcOf(x.pattern).nparams != 0;
        if (copies) _ = try u.extra.add(try u.declare(.{ .kind = .parameter, .loc = u.decl(g).loc, .scope = inner, .ty = self, .a = 0 }));
        f = try newGuide(p, t, inner, try u.types.func(self, if (copies) &.{self} else &.{}, .{}), .{ .role = .guide, .params = l, .nparams = @intFromBool(copies) });
    } else {
        template.clean(p, scope);
        p.depth += 1;
        f = try constructor(p, t, self, x.tokens.start);
        if (u.types.isDependent(u.decl(f).ty)) return p.failAt(where, "this constructor needs members of its class", none);
    }
    u.decl(f).from = g;
    u.decl(f).args = args;
    return f;
}

/// The first arguments of a guide: those of its class.
fn classArgs(p: *Parser, g: u32, args: Args) Error!Args {
    const u = p.u;
    const n = u.templateOf(u.templateOf(g).guides).nparams;
    var buf: [template.max_params]types.Arg = undefined;
    const as = u.types.argsOf(args);
    @memcpy(buf[0..n], as[0..n]);
    return u.types.list(buf[0..n]);
}

/// Below `scope`, where arguments of the guide `g` are bound: the aliases of its class. Only when
/// all arguments of the class are there.
pub fn scoped(p: *Parser, g: u32, args: []const types.Arg, scope: u32) Error!u32 {
    const u = p.u;
    const x = u.templateOf(g).*;
    const n = u.templateOf(x.guides).nparams;
    if ((x.tokens.empty() and !x.aggregate) or args.len < n) return scope;
    const own = try u.types.list(args[0..n]);
    var self: Type = .basic(.dependent);
    if (u.types.argsDependent(own)) {
        self = try u.types.templateId(x.guides, own);
    } else {
        // Arguments that the class cannot have: `instance` says so.
        u.log.quiet += 1;
        defer u.log.quiet -= 1;
        if (template.classFor(p, x.guides, own, 0)) |c| self = u.decl(c).ty else |e| if (e == error.NoSpace) return e;
    }
    const saved = p.*;
    defer p.* = saved;
    template.clean(p, scope);
    return members(p, x.guides, self, scope);
}

/// The members of class template `t` that are aliases, and the class itself under its name,
/// declared in a new scope in `scope`. What cannot be read depends on something nobody knows here.
fn members(p: *Parser, t: u32, self: Type, scope: u32) Error!u32 {
    const u = p.u;
    const inner = try u.newScope(.block, scope, none);
    _ = try u.declare(.{ .kind = .alias, .name = u.decl(t).name, .loc = u.decl(t).loc, .scope = inner, .ty = self });
    var i = try bodyOf(p, u.templateOf(t).tokens) orelse return inner;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    while (!ends(p, i)) {
        const next = try behind(p, i);
        defer i = next;
        p.pos = i;
        p.scope = inner;
        p.greater_closes = false;
        u.stack.len = mark;
        u.log.quiet += 1;
        defer u.log.quiet -= 1;
        const refused = u.log.refused;
        const k = p.kind();
        if (k == .kw_using and p.peek(1) == .ident) {
            p.next();
            const name = p.token().sym;
            const at = p.loc();
            p.next();
            var a: decls.Attributes = .{};
            const ty = aliased(p, &a) catch |e| if (e == error.NoSpace) return e else Type.basic(.dependent);
            if (ty != types.no_type) _ = try u.declare(.{ .kind = .alias, .name = name, .loc = at, .scope = inner, .ty = ty });
        } else if (k == .kw_typedef) {
            typedefs(p, inner) catch |e| if (e == error.NoSpace) return e;
        } else if (k == .kw_template and p.peek(1) == .less) {
            // Templates of aliases.
            p.next();
            const good = p.skipAngles() catch false;
            if (good and p.at(.kw_using)) {
                p.pos = i;
                template.declaration(p, .public) catch |e| if (e == error.NoSpace) return e;
            }
        }
        u.log.refused = refused;
    }
    return inner;
}

/// Behind `using name`: the type; no_type for a using-declaration.
fn aliased(p: *Parser, a: *decls.Attributes) Error!Type {
    try decls.attributes(p, a);
    if (!p.eat(.equal)) return types.no_type;
    return decls.typeAlone(p);
}

fn typedefs(p: *Parser, scope: u32) Error!void {
    p.next();
    const s = try decls.specifiers(p, false);
    if (s.ty == types.no_type) return p.fail("a type is expected here");
    while (true) {
        const d = try decls.declarator(p, s.ty, .named);
        _ = try p.u.declare(.{ .kind = .alias, .name = d.name.sym, .loc = d.loc, .scope = scope, .ty = d.ty });
        if (!p.eat(.comma)) return;
    }
}

// ---- the tokens of a class ----

/// The first token behind the `{` of the class; null for a declaration without one.
fn bodyOf(p: *Parser, r: unit.Range) Error!?u32 {
    const ts = p.u.tokens;
    var depth: u32 = 0;
    // Of `<`: braces can stand in template arguments of a base.
    var angles: u32 = 0;
    var i = r.start;
    while (i < r.end) : (i += 1) switch (ts[i].kind) {
        .l_paren, .l_square => depth += 1,
        .r_paren, .r_square, .r_brace => depth -|= 1,
        .less => angles += @intFromBool(depth == 0),
        .greater => angles -|= @intFromBool(depth == 0),
        .l_brace => if (depth == 0 and angles == 0) return i + 1 else {
            depth += 1;
        },
        .semi => if (depth == 0) return null,
        else => {},
    };
    return null;
}

fn ends(p: *const Parser, i: u32) bool {
    const k = p.u.tokens[i].kind;
    return k == .r_brace or k == .eof;
}

/// The token behind the member that begins at token `i`.
fn behind(p: *Parser, i: u32) Error!u32 {
    const saved = p.pos;
    defer p.pos = saved;
    p.pos = i;
    if ((p.at(.kw_public) or p.at(.kw_protected) or p.at(.kw_private)) and p.peek(1) == .colon) return i + 2;
    while (true) switch (p.kind()) {
        .l_paren, .l_square => try p.skipBalanced(),
        .l_brace => {
            try p.skipBalanced();
            // `: a{1}, b{2} { body }`
            if (p.at(.comma) or p.at(.l_brace) or p.at(.kw_catch)) continue;
            _ = p.eat(.semi);
            return p.pos;
        },
        .semi => return p.pos + 1,
        .r_brace, .eof => return p.pos,
        else => p.next(),
    };
}
