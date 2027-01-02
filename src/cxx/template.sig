//! @zpm/cxx: templates: their headers, the arguments they are given, and their instances.
//!
//! A template is a range of tokens. An instance reads them again in a scope of kind `template`
//! that has the arguments under the names of the parameters: a type as an alias, a constant as a
//! variable, a template as a using-declaration; packs as declarations with a list. So the parser
//! proper knows nothing of templates, and what it makes is checked like any other code.
//!
//! The names of a header belong to that header only: a template declared twice may call its
//! parameters differently, so every range of tokens is read with the header it was written with.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lookup = @import("lookup.sig");
const modules = @import("modules.sig");
const parser = @import("parser.sig");
const mangle = @import("mangle.sig");
const decls = @import("decl.sig");
const lambdas = @import("lambda.sig");
const exprs = @import("expr.sig");
const stmts = @import("stmt.sig");
const classes = @import("class.sig");
const constant = @import("constant.sig");
const convert = @import("convert.sig");
const check = @import("check.sig");
const deduce = @import("deduce.sig");
const traits = @import("traits.sig");
const guides = @import("guides.sig");
const dealloc = @import("dealloc.sig");
const trace = @import("trace.sig");
const access_ = @import("access.sig");
const written_ = @import("written.sig");
const site_ = @import("site.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Unit = unit.Unit;
const Type = types.Type;
const Arg = types.Arg;
const Range = unit.Range;

/// In `Decl.a` of a variable that stands for a constant template argument.
pub const bound_value: u32 = 1;

pub const max_params = 64;

// ---- headers ----

pub const Header = struct { params: u32, count: u32, scope: u32, requires: Range = .{} };

fn depthAround(p: *const Parser) u32 {
    // Bound headers count too: a member template's parameters are one level deeper.
    var n: u32 = 0;
    var s = p.scope;
    while (s != none) : (s = p.u.scope(s).parent) n += @intFromBool(p.u.scope(s).kind == .template);
    return n;
}

/// `<class T, int N = 3, class... Ts>` and a requires-clause; the names are declared in a new
/// scope, which becomes the parser's.
pub fn header(p: *Parser) Error!Header {
    return headerAfter(p, null);
}

/// The parameters of `old`, if it is given, and behind them those that are read.
pub fn headerAfter(p: *Parser, old: ?Header) Error!Header {
    const u = p.u;
    const depth = if (old != null and old.?.count != 0) u.template_params.at(old.?.params).depth else depthAround(p);
    try p.expect(.less);
    const scope = try u.newScope(.template, p.scope, none);
    p.scope = scope;
    const saved = p.greater_closes;
    p.greater_closes = true;
    defer p.greater_closes = saved;
    var buf: [max_params]unit.TemplateParam = undefined;
    var n: u32 = 0;
    if (old) |o| while (n < o.count) : (n += 1) {
        buf[n] = u.template_params.at(o.params + n).*;
    };
    const before = n;
    while (!p.at(.greater)) {
        if (n == buf.len) return error.NoSpace;
        buf[n] = try headerParam(p, scope, depth, n);
        // The parameters behind it can name it already; its place in the whole list follows below.
        u.decl(buf[n].decl).x = try u.template_params.add(buf[n]);
        n += 1;
        if (!p.eat(.comma)) break;
    }
    try p.expect(.greater);
    const first = try u.template_params.addAll(buf[0..n]);
    for (0..n) |i| {
        const x = u.template_params.at(first + @as(u32, @intCast(i)));
        u.decl(x.decl).x = first + @as(u32, @intCast(i));
        if (i >= before and !x.default.empty()) x.default_header = first;
    }
    var h: Header = .{ .params = first, .count = n, .scope = scope };
    p.greater_closes = false;
    if (p.at(.kw_requires)) {
        p.next();
        const start = p.pos;
        try decls.skipConstraint(p);
        h.requires = .{ .start = start, .end = p.pos };
    }
    return h;
}

fn headerParam(p: *Parser, scope: u32, depth: u32, i: u32) Error!unit.TemplateParam {
    const u = p.u;
    var x: unit.TemplateParam = .{ .kind = .type, .depth = depth, .index = i };
    var d: unit.Decl = .{ .kind = .template_param, .loc = p.loc(), .scope = scope };
    // `Concept T`, `Concept<A> T`.
    if (p.at(.ident) or p.at(.colon_colon)) {
        const m = p.mark();
        u.log.quiet += 1;
        const n = p.name(.{});
        u.log.quiet -= 1;
        if (n) |y| {
            if (decls.conceptOf(p, &y) != none and !p.at(.kw_auto) and !p.at(.kw_decltype)) {
                x.constraint = .{ .start = m.pos, .end = p.pos };
                return typeParam(p, x, d);
            }
        } else |e| if (e == error.NoSpace) return e;
        p.back(m);
    }
    switch (p.kind()) {
        .kw_template => {
            // template <class...> class C
            x.kind = .template;
            const inner = p.scope;
            p.next();
            const h = try header(p);
            x.inner = h.params;
            x.ninner = h.count;
            x.inner_requires = h.requires;
            p.scope = inner;
            p.greater_closes = true;
            if (!p.eat(.kw_class) and !p.eat(.kw_typename)) return p.fail("'class' is expected here");
            x.pack = p.eat(.ellipsis);
            if (p.at(.ident)) {
                d.name = p.token().sym;
                p.next();
            }
            // The identity that dependent types and the mangler use.
            if (p.eat(.equal)) x.default = try defaultRange(p);
            x.decl = try u.declare(d);
            return x;
        },
        .kw_class, .kw_typename => {
            const after = p.peek(1);
            // `typename T::type N` declares a constant.
            const is_type = after == .ident or after == .comma or after == .greater or after == .equal or after == .ellipsis;
            const longer = after == .ident and p.peek(2) != .comma and p.peek(2) != .greater and p.peek(2) != .equal;
            if (is_type and !longer) {
                p.next();
                return typeParam(p, x, d);
            }
        },
        else => {},
    }
    x.kind = .value;
    const start = p.pos;
    const s = try decls.specifiers(p, false);
    if (s.ty == types.no_type) return p.fail("a template parameter is expected here");
    x.constraint = s.concept;
    const v = try decls.declarator(p, s.ty, .either);
    x.pack = p.u.tokens[p.pos].kind == .ellipsis;
    if (x.pack) p.next();
    d.name = v.name.sym;
    d.loc = v.loc;
    if (x.pack and p.at(.ident)) {
        d.name = p.token().sym;
        p.next();
    }
    d.ty = try u.types.decay(v.ty);
    if (u.types.kind(v.ty) == .lref) d.ty = v.ty;
    x.declaration = .{ .start = start, .end = p.pos };
    if (p.eat(.equal)) x.default = try defaultRange(p);
    x.decl = try u.declare(d);
    return x;
}

fn typeParam(p: *Parser, from: unit.TemplateParam, decl: unit.Decl) Error!unit.TemplateParam {
    var x = from;
    var d = decl;
    x.pack = p.eat(.ellipsis);
    if (p.at(.ident)) {
        d.name = p.token().sym;
        d.loc = p.loc();
        p.next();
    }
    d.ty = try p.u.types.param(x.depth, x.index, x.pack);
    if (p.eat(.equal)) x.default = try defaultRange(p);
    x.decl = try p.u.declare(d);
    return x;
}

/// A default argument: up to a comma or `>` that is not inside of it. Commas inside angle brackets
/// of templates are told apart by the names before them.
fn defaultRange(p: *Parser) Error!Range {
    const start = p.pos;
    // skipInitializer knows about `<`; it stops at `>` because `greater_closes` is set.
    p.greater_closes = true;
    const r = try p.skipInitializer();
    if (r.empty()) return p.failAt(p.u.tokens[start].loc, "a default argument is expected here", none);
    return r;
}

// ---- declarations ----

/// `template ...` in a namespace or class.
pub fn declaration(p: *Parser, access: unit.Access) Error!void {
    const start = p.pos;
    p.next();
    if (!p.at(.less)) {
        p.pos = start;
        return explicitInstantiation(p, false);
    }
    if (p.peek(1) == .greater) {
        p.next();
        p.next();
        return explicitSpecialization(p);
    }
    const outer = p.scope;
    const late = p.late.len;
    const unbound = p.unbound;
    defer {
        p.scope = outer;
        p.unbound = unbound;
        // Nothing of a pattern is read when the class is complete.
        p.late.len = late;
    }
    p.unbound += 1;
    const h = try header(p);
    if (p.at(.kw_template)) {
        // A member template of a class template, defined outside: the first header is the class's.
        return outside(p, h, outer, start);
    }
    switch (p.kind()) {
        .kw_concept => return concept(p, h, outer),
        .kw_using => return alias(p, h, outer, access),
        else => {},
    }
    if (p.at(.kw_friend) and (p.peek(1) == .kw_class or p.peek(1) == .kw_struct or p.peek(1) == .kw_union)) {
        return friendClass(p, h, outer);
    }
    // `auto` parameters of a member are found when it is read for an instance of the class.
    if (outsideName(p)) return if (p.at(.kw_friend)) openFriend(p) else outside(p, h, outer, start);
    if (classAhead(p)) |at| return class(p, h, outer, access, at);
    return functionOrVariable(p, (try invent(p, h)).?, outer, access);
}

/// `template <class T> friend void A<T>::f();`, `template <class T> friend class A<T>::B;`: members of all
/// instances. Which ones they are is not kept: the class is open to everybody then (access.sig).
fn openFriend(p: *Parser) Error!void {
    if (p.class == none) return p.fail("only a class has friends");
    p.u.classOf(p.class).open_friends = true;
    while (!p.at(.semi)) switch (p.kind()) {
        .l_paren, .l_square => try p.skipBalanced(),
        .eof, .l_brace, .r_brace => return p.fail("';' is expected here"),
        else => p.next(),
    };
    p.next();
}

/// `template <class T> friend class X;`: every instance of X is a friend. One that is declared here for
/// the first time belongs to the namespace around, where only a later declaration finds it.
fn friendClass(p: *Parser, h: Header, outer: u32) Error!void {
    const u = p.u;
    if (outsideName(p)) return openFriend(p);
    if (p.class == none) return p.fail("only a class has friends");
    p.next();
    p.next();
    var a: decls.Attributes = .{};
    try decls.attributes(p, &a);
    const n = try p.name(.{ .filter = .types, .declaring = true });
    if (!p.at(.semi)) return p.fail("';' is expected here");
    var d = n.decl;
    // The name of the instance that is being read is that of its template too.
    if (d != none and u.decl(d).kind == .class and u.decl(d).from != none) d = u.decl(d).from;
    if (d == none and !n.qualified) {
        const space = u.namespaceAround(outer);
        d = existing(p, space, n.sym);
        if (d == none) {
            d = try newTemplate(p, h, space, space, n.sym, n.loc, .public, .{ .decl = 0, .kind = .class });
            u.decl(d).flags.hidden = true;
        }
    }
    if (d == none or u.decl(d).kind != .template or u.templateOf(d).kind != .class) return p.failAt(n.loc, "'{s}' is no class template", n.sym);
    if (u.templateOf(d).nparams != h.count) return p.failAt(n.loc, "'{s}' was declared with other template parameters", n.sym);
    try access_.befriend(u, p.class, d);
    p.next();
}

// ---- `auto` parameters ----

/// `void f(auto x)`: a function template whose header is not written. False, and nothing read, when no
/// parameter is `auto`.
pub fn abbreviated(p: *Parser, access: unit.Access) Error!bool {
    var autos: [max_params]u32 = undefined;
    if (try autosAhead(p, &autos) == 0) return false;
    const outer = p.scope;
    const late = p.late.len;
    const unbound = p.unbound;
    defer {
        p.scope = outer;
        p.unbound = unbound;
        p.late.len = late;
    }
    p.unbound += 1;
    const h = (try invent(p, null)).?;
    if (outsideName(p)) return p.unsupported("'auto' parameters of a member defined outside of its class template are not supported yet");
    try functionOrVariable(p, h, outer, access);
    return true;
}

/// Finds the `auto` of the parameters of the function declared here, inside the first brackets. Those of a parameter that is itself a function are not among them.
fn autosAhead(p: *const Parser, out: *[max_params]u32) Error!usize {
    const ts = p.u.tokens;
    var n: usize = 0;
    var depth: u32 = 0;
    // Parentheses that belong to a word: `decltype(...)`.
    var skipped: u32 = none;
    // In a default argument.
    var given = false;
    var i = p.pos;
    while (i < ts.len) : (i += 1) switch (ts[i].kind) {
        .l_paren => {
            const word = i > 0 and switch (ts[i - 1].kind) {
                .kw_decltype, .kw_noexcept, .kw_explicit, .kw_alignas, .kw___attribute__, .kw___declspec, .kw_requires, .kw___typeof__ => true,
                else => false,
            };
            if (word and skipped == none) skipped = depth;
            depth += 1;
        },
        .l_square => {
            // `T x([](auto y) {})`: an argument, no parameter.
            if (depth != 0 and !given and skipped == none and (ts[i - 1].kind == .l_paren or ts[i - 1].kind == .comma) and i + 1 < ts.len and ts[i + 1].kind != .l_square) return 0;
            depth += 1;
        },
        .l_brace => {
            if (depth == 0) return n;
            depth += 1;
        },
        .r_paren, .r_square, .r_brace => {
            if (depth == 0) return n;
            depth -= 1;
            if (skipped == depth) skipped = none;
            if (depth == 0) given = false;
        },
        .equal => if (depth == 0) return n else if (depth == 1) {
            given = true;
        },
        .comma => if (depth == 1) {
            given = false;
        },
        .semi, .eof => return n,
        .arrow, .colon => if (depth == 0) return n,
        .kw_auto => if (depth == 1 and !given and skipped == none) {
            if (n == out.len) return error.NoSpace;
            out[n] = i;
            n += 1;
        },
        else => {},
    };
    return n;
}

/// The name of the parameter made for the `auto` at token `i`: no name of a program.
fn autoName(p: *Parser, i: u32) Error!base.Sym {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "auto@{d}", .{i}) catch return error.NoSpace;
    return p.u.symbols.intern(s);
}

/// Header `old`, or a new one, with a type parameter more for every `auto` parameter of the
/// function that is declared next. Null when there is neither.
pub fn invent(p: *Parser, old: ?Header) Error!?Header {
    const u = p.u;
    var autos: [max_params]u32 = undefined;
    const n = try autosAhead(p, &autos);
    if (n == 0) return old;
    const depth = if (old != null and old.?.count != 0) u.template_params.at(old.?.params).depth else depthAround(p);
    var h: Header = old orelse .{ .params = 0, .count = 0, .scope = try u.newScope(.template, p.scope, none) };
    p.scope = h.scope;
    var buf: [max_params]unit.TemplateParam = undefined;
    var count: u32 = h.count;
    if (count + n > buf.len) return error.NoSpace;
    for (0..count) |i| buf[i] = u.template_params.at(h.params + @as(u32, @intCast(i))).*;
    for (autos[0..n]) |at| {
        var after = at + 1;
        while (true) : (after += 1) switch (u.tokens[after].kind) {
            .amp, .amp_amp, .star, .kw_const, .kw_volatile => {},
            else => break,
        };
        const pack = u.tokens[after].kind == .ellipsis;
        const d = try u.declare(.{
            .kind = .template_param,
            .name = try autoName(p, at),
            .loc = u.tokens[at].loc,
            .scope = h.scope,
            .ty = try u.types.param(depth, count, pack),
        });
        buf[count] = .{ .kind = .type, .depth = depth, .index = count, .pack = pack, .decl = d, .constraint = conceptBefore(p, p.pos, at) };
        count += 1;
    }
    const first = try u.template_params.addAll(buf[0..count]);
    for (0..count) |k| {
        const i = first + @as(u32, @intCast(k));
        const x = u.template_params.at(i);
        u.decl(x.decl).x = i;
        if (!x.default.empty()) x.default_header = first;
    }
    h.params = first;
    h.count = count;
    return h;
}

/// `C<int>` of `C<int> auto x`: its tokens, or none. `least`: where the declaration begins.
pub fn conceptBefore(p: *const Parser, least: u32, at: u32) Range {
    const ts = p.u.tokens;
    var i = at;
    if (i <= least) return .{};
    if (ts[i - 1].kind == .greater) {
        var depth: u32 = 0;
        while (i > least) {
            i -= 1;
            if (ts[i].kind == .greater) depth += 1;
            if (ts[i].kind == .less) {
                depth -= 1;
                if (depth == 0) break;
            }
        }
    }
    if (i <= least or ts[i - 1].kind != .ident) return .{};
    i -= 1;
    while (i > least and ts[i - 1].kind == .colon_colon) {
        i -= 1;
        if (i > least and ts[i - 1].kind == .ident) i -= 1;
    }
    return .{ .start = i, .end = at };
}

/// What the `auto` between token `from` and here stands for.
pub fn autoParameter(p: *Parser, from: u32) Error!Type {
    const u = p.u;
    var i = from;
    while (i < p.pos and u.tokens[i].kind != .kw_auto) i += 1;
    const f = try lookup.unqualified(u, p.scope, try autoName(p, i), lookup.no_limit, .any);
    const d = f.one(u);
    u.stack.len = f.mark;
    if (d == none) return p.failAt(u.tokens[i].loc, "an 'auto' parameter here is not supported yet", none);
    return (try p.typeOfDecl(d)).?;
}

/// At a class-key: whether a class template is declared here (and not a function that returns
/// `struct X`). The place of its name.
fn classAhead(p: *Parser) ?u32 {
    if (!p.at(.kw_class) and !p.at(.kw_struct) and !p.at(.kw_union)) return null;
    const m = p.mark();
    defer p.back(m);
    p.next();
    while (true) switch (p.kind()) {
        .kw___attribute__, .kw___declspec, .kw_alignas => {
            p.next();
            p.skipBalanced() catch return null;
        },
        .l_square => p.skipBalanced() catch return null,
        else => break,
    };
    var at: u32 = none;
    while (true) switch (p.kind()) {
        .ident => {
            at = p.pos;
            p.next();
            if (p.at(.less) and !(p.skipAngles() catch return null)) return null;
            if (p.at(.colon_colon)) {
                p.next();
                continue;
            }
            break;
        },
        else => return null,
    };
    if (p.at(.ident) and p.token().sym == p.u.known.final) p.next();
    if (p.at(.l_brace) or p.at(.colon) or p.at(.semi)) return at;
    return null;
}

/// Whether the declaration that starts here is of a member of a class template: its name begins
/// with one, `A<T>::f`.
fn outsideName(p: *Parser) bool {
    const m = p.mark();
    defer p.back(m);
    var chain: u32 = none;
    while (true) switch (p.kind()) {
        .ident, .colon_colon, .tilde => {
            if (chain == none) chain = p.pos;
            const was = p.kind();
            p.next();
            if (was == .ident and p.at(.less)) {
                if (!(p.skipAngles() catch return false)) return false;
            }
            // A new name begins behind one that is complete.
            if (was == .ident and !p.at(.colon_colon)) {
                if (p.at(.l_paren) or p.at(.equal) or p.at(.semi) or p.at(.l_brace) or p.at(.l_square) or p.at(.colon)) return isOutside(p, chain);
                chain = none;
            }
        },
        .kw_operator => return chain != none and isOutside(p, chain),
        .kw_decltype, .kw___attribute__, .kw___declspec, .kw_alignas, .kw_noexcept, .kw___typeof__, .kw_explicit => {
            chain = none;
            p.next();
            if (p.at(.l_paren)) p.skipBalanced() catch return false;
        },
        .kw_template => p.next(),
        .l_square => p.skipBalanced() catch return false,
        .semi, .l_paren, .l_brace, .equal, .eof, .r_brace => return false,
        else => {
            chain = none;
            p.next();
        },
    };
}

fn isOutside(p: *Parser, start: u32) bool {
    // The first name with `<` that has `::` behind it.
    const saved = p.pos;
    defer p.pos = saved;
    p.pos = start;
    while (p.pos < saved) {
        if (p.at(.ident) and p.peek(1) == .less) {
            p.next();
            if (!(p.skipAngles() catch return false)) return false;
            if (!p.at(.colon_colon) or p.pos >= saved) return false;
            // Read once more for an instance, the class is one: then this is an ordinary member.
            const stop = p.pos;
            p.pos = start;
            p.u.log.quiet += 1;
            defer p.u.log.quiet -= 1;
            const n = p.name(.{ .filter = .before_colons, .declaring = true, .stop = stop }) catch return false;
            if (n.as_type == types.no_type) return false;
            if (p.u.types.kind(n.as_type) == .template_id) return true;
            // A member of that class may be the template: `A<int>::B<T>::f`.
            if (p.u.classType(n.as_type) == null) return false;
            p.pos = stop;
            continue;
        }
        p.next();
    }
    return false;
}

pub fn newTemplate(p: *Parser, h: Header, scope: u32, lexical: u32, name: Sym, where: u32, access: unit.Access, t: unit.Template) Error!u32 {
    const u = p.u;
    var x = t;
    x.params = h.params;
    x.nparams = h.count;
    x.requires = h.requires;
    x.depth = if (h.count != 0) u.template_params.at(h.params).depth else 0;
    x.decl = u.decls.len;
    x.seen_until = u.decls.len;
    x.packing = p.packing;
    x.vtordisp = p.vtordisp;
    x.lexical = lexical;
    const i = try u.templates.add(x);
    const d: unit.Decl = .{ .kind = .template, .name = name, .loc = where, .scope = scope, .x = i, .flags = .{ .access = access } };
    // Partial specializations are found by their template only.
    return if (t.primary != none) u.declareUnnamed(d) else u.declare(d);
}

/// The template `name` of this kind that is a member of `scope`, or none.
fn existing(p: *const Parser, scope: u32, name: Sym) u32 {
    var d = p.u.nextSame(p.u.named(scope, name));
    while (d != none) : (d = p.u.nextSame(p.u.decl(d).next)) if (p.u.decl(d).kind == .template) return d;
    return none;
}

/// A template declared again: the newest header counts, defaults given before stay.
/// `outer` is where the declaration stands.
fn merge(p: *Parser, d: u32, h: Header, outer: u32, lexical: u32, tokens: Range, defined: bool, where: u32) Error!void {
    const u = p.u;
    try modules.again(u, d);
    const t = u.templateOf(d);
    const instead = isMemberSpecialization(p, outer);
    if (instead) for (u.instances.slice()) |x| {
        if (x.template == d) return p.failAt(where, "'{s}' was used before this specialization", u.decl(d).name);
    };
    if (t.nparams != h.count) return p.failAt(where, "'{s}' was declared with other template parameters", u.decl(d).name);
    for (0..h.count) |k| {
        const i: u32 = @intCast(k);
        const old = u.template_params.at(t.params + i);
        const new = u.template_params.at(h.params + i);
        if (old.kind != new.kind or old.pack != new.pack) return p.failAt(where, "'{s}' was declared with other template parameters", u.decl(d).name);
        if (new.default.empty()) {
            new.default = old.default;
            new.default_header = old.default_header;
        } else {
            old.default = new.default;
            old.default_header = new.default_header;
        }
    }
    if (defined and t.defined and !instead) return p.failAt(where, "the template '{s}' is defined twice", u.decl(d).name);
    // A declaration after the definition changes nothing but the defaults.
    if (t.defined and !instead) return;
    t.params = h.params;
    if (h.count != 0) t.depth = u.template_params.at(h.params).depth;
    t.lexical = lexical;
    t.requires = h.requires;
    t.tokens = tokens;
    t.defined = defined;
}

/// Whether the declaration in `outer` stands behind `template <>` and has a header of its own: it says
/// what a member template is in one instance of its class. explicitSpecialization makes that scope.
fn isMemberSpecialization(p: *const Parser, outer: u32) bool {
    const s = p.u.scope(outer);
    return s.kind == .template and s.first == none and s.decl == none;
}

fn concept(p: *Parser, h: Header, outer: u32) Error!void {
    const u = p.u;
    p.next();
    if (!p.at(.ident)) return p.fail("the name of the concept is expected here");
    const name = p.token().sym;
    const where = p.loc();
    p.next();
    try p.expect(.equal);
    const start = p.pos;
    while (!p.at(.semi)) switch (p.kind()) {
        .l_paren, .l_brace, .l_square => try p.skipBalanced(),
        .eof => return p.fail("';' is expected here"),
        else => p.next(),
    };
    const d = try newTemplate(p, h, outer, outer, name, where, .public, .{ .decl = 0, .kind = .concept, .concept = true, .defined = true, .tokens = .{ .start = start, .end = p.pos } });
    u.templateOf(d).seen_until = u.decls.len;
    p.next();
}

fn alias(p: *Parser, h: Header, outer: u32, access: unit.Access) Error!void {
    const u = p.u;
    p.next();
    if (!p.at(.ident)) return p.fail("the name of the alias is expected here");
    const name = p.token().sym;
    const where = p.loc();
    p.next();
    var given: unit.Range = .{ .start = p.pos, .end = p.pos };
    const a = try decls.aliasAttributes(p);
    if (a.vector != .none or a.mode != none) given.end = p.pos;
    try p.expect(.equal);
    const start = p.pos;
    while (!p.at(.semi)) switch (p.kind()) {
        .l_paren, .l_brace, .l_square => try p.skipBalanced(),
        .eof => return p.fail("';' is expected here"),
        else => p.next(),
    };
    const old = existing(p, outer, name);
    if (old != none) {
        // The same once more.
        const x = u.templateOf(old).*;
        const same = x.kind == .alias and sameTokens(p, x.tokens, .{ .start = start, .end = p.pos }) and sameTokens(p, x.attributes, given) and sameTokens(p, x.requires, h.requires) and x.nparams == h.count and try sameConstraints(p, x.params, h.params, h.count, .{ 0, 0 });
        if (!same) return p.failAt(where, "'{s}' is declared twice", name);
        try merge(p, old, h, outer, x.lexical, x.tokens, false, where);
        return p.next();
    }
    const d = try newTemplate(p, h, outer, outer, name, where, access, .{ .decl = 0, .kind = .alias, .defined = true, .attributes = given, .tokens = .{ .start = start, .end = p.pos } });
    u.templateOf(d).seen_until = u.decls.len;
    p.next();
}

fn class(p: *Parser, h: Header, outer: u32, access: unit.Access, name_at: u32) Error!void {
    const u = p.u;
    const start = p.pos;
    const name = u.tokens[name_at].sym;
    const where = u.tokens[name_at].loc;
    // The scope before `::`, for `template <class T> struct a::B`.
    p.pos = start + 1;
    var scope = outer;
    var a: decls.Attributes = .{};
    try decls.attributes(p, &a);
    if (p.pos != name_at) {
        const n = try p.name(.{ .filter = .any, .declaring = true });
        if (n.scope == none) return p.unsupported("defining a class template inside a class template from outside is not supported yet");
        scope = n.scope;
    }
    const lexical = if (scope == outer) outer else try decls.inside(p, outer, scope);
    p.pos = name_at + 1;
    var args: types.Args = none;
    if (p.at(.less)) args = try p.argumentList();
    while (!p.at(.l_brace) and !p.at(.semi)) switch (p.kind()) {
        .l_paren => try p.skipBalanced(),
        .eof => return p.fail("';' is expected here"),
        // Base lists have commas and `<`, and arguments can have braces: `A<requires { ... }>`.
        .less => {
            const m = p.mark();
            if (!try p.skipAngles()) {
                p.back(m);
                p.next();
            }
        },
        else => p.next(),
    };
    const defined = p.at(.l_brace);
    if (defined) {
        try p.skipBalanced();
        try decls.attributes(p, &a);
    }
    const tokens: Range = .{ .start = start, .end = p.pos };
    if (!p.at(.semi)) return p.unsupported("variables declared together with a class template are not possible");
    p.next();
    // What is said about a template can stand outside of the inline namespace it is in.
    if (args != none or scope != outer) scope = u.home(scope, name);
    if (scope == outer and isMemberSpecialization(p, outer)) return p.failAt(where, "'{s}' is no member of a class template", name);
    const old = existing(p, scope, name);
    var d: u32 = undefined;
    if (args != none) {
        if (old == none or u.templateOf(old).kind != .class) return p.failAt(where, "the template '{s}' is not declared", name);
        d = try addPartial(p, h, outer, lexical, old, args, tokens, defined, where);
    } else if (old != none) {
        if (u.templateOf(old).kind != .class) return p.failAt(where, "'{s}' was declared as something else", name);
        try merge(p, old, h, outer, lexical, tokens, defined, where);
        d = old;
        // A friend declaration can have been the first.
        u.decl(d).flags.hidden = false;
    } else {
        d = try newTemplate(p, h, scope, lexical, name, where, access, .{ .decl = 0, .kind = .class, .defined = defined, .tokens = tokens });
        u.decl(d).abi_tag = a.abi_tag;
    }
    u.templateOf(d).seen_until = u.decls.len;
}

/// `args` as written: the pattern of a partial specialization of template `of`.
fn addPartial(p: *Parser, h: Header, outer: u32, lexical: u32, of: u32, args: types.Args, tokens: Range, defined: bool, where: u32) Error!u32 {
    const u = p.u;
    const pattern = try normalize(p, of, args, where) orelse return p.failAt(where, "these arguments do not fit the template '{s}'", u.decl(of).name);
    var x = u.templateOf(of).first_partial;
    while (x != none) : (x = u.templateOf(x).next_partial) {
        const t = u.templateOf(x);
        // One declared before; those with other constraints are others.
        if (t.args == pattern and t.requires.empty() and h.requires.empty() and !t.defined) {
            try merge(p, x, h, outer, lexical, tokens, defined, where);
            return x;
        }
    }
    const d = try newTemplate(p, h, u.decl(of).scope, lexical, u.decl(of).name, where, .public, .{ .decl = 0, .kind = u.templateOf(of).kind, .defined = defined, .tokens = tokens, .args = pattern, .primary = of });
    u.templateOf(d).next_partial = u.templateOf(of).first_partial;
    u.templateOf(of).first_partial = d;
    return d;
}

fn functionOrVariable(p: *Parser, h: Header, outer: u32, access: unit.Access) Error!void {
    const u = p.u;
    const start = p.pos;
    const in_class = u.scope(outer).kind == .class;
    const s = try decls.specifiers(p, in_class);
    if (s.typedef) return p.fail("a typedef cannot be a template");
    const ty = if (s.ty == types.no_type) Type.basic(.void) else s.ty;
    const d = try decls.declarator(p, ty, .named);
    const scope = if (s.flags.friend and d.name.scope == none) u.namespaceAround(outer) else if (d.name.scope != none) d.name.scope else outer;
    // A friend sees what is around it, a name with `::` what is in its scope.
    const lexical = if (scope == outer or d.name.scope == none) outer else try decls.inside(p, outer, scope);
    if (scope == outer and isMemberSpecialization(p, outer)) return p.failAt(d.loc, "'{s}' is no member of a class template", d.name.sym);
    if (u.types.kind(d.ty) != .func) return variable(p, h, outer, scope, lexical, access, start, &d);
    // To the end of the declaration.
    var a: decls.Attributes = .{};
    try decls.attributes(p, &a);
    while (p.at(.ident)) p.next();
    // The pattern: a function nobody finds, with the dependent types.
    const own = d.func orelse return p.fail("a function template needs its parameters here");
    var spec = s;
    const saved = p.detached;
    // declareFunction wants a template to take the scope from: one that is thrown away otherwise.
    const t = try newTemplate(p, h, scope, lexical, none, d.loc, access, .{ .decl = 0, .kind = .function });
    p.detached = t;
    const f = try decls.declareFunction(p, &spec, d, access);
    p.detached = saved;
    u.decl(f).from = none;
    var defined = false;
    if (p.eat(.equal)) {
        if (p.at(.kw_delete) or p.at(.kw_default)) {
            defined = true;
            if (p.at(.kw_delete)) u.funcOf(f).deleted = true;
            p.next();
            if (p.at(.l_paren)) try p.skipBalanced();
        } else return p.fail("'default' or 'delete' is expected here");
        try p.expect(.semi);
    } else if (p.at(.semi)) {
        p.next();
    } else {
        defined = true;
        // Member initializers and the body: as functionEnd reads them.
        _ = try decls.functionEnd(p, f);
        _ = p.eat(.semi);
    }
    const tokens: Range = .{ .start = start, .end = p.pos };
    const name = u.decl(f).name;
    // Declared before with the same signature?
    var x = u.nextSame(u.named(if (d.name.scope != none) u.home(scope, name) else scope, name));
    while (x != none) : (x = u.nextSame(u.decl(x).next)) {
        if (u.decl(x).kind != .template) continue;
        const o = u.templateOf(x);
        if (o.pattern == none or o.nparams != h.count or u.decl(o.pattern).kind != .function) continue;
        // A friend in an instance of a class template has a header inside of one that is known.
        const depths: [2]u32 = if (h.count != 0 and u.template_params.at(h.params).depth != o.depth) .{ o.depth, u.template_params.at(h.params).depth } else .{ 0, 0 };
        if (!sameTemplateSignature(p, o.pattern, f, depths) or !try sameConstraints(p, o.params, h.params, h.count, depths)) continue;
        if (!try sameRequires(p, o.requires, o.params, h.requires, h.params, depths)) continue;
        if (!try written_.same(p, .{ .range = u.funcOf(o.pattern).requires_tokens, .scope = u.decl(o.pattern).inner, .outer = depths[0] }, .{ .range = own.requires_tokens, .scope = u.decl(f).inner, .outer = depths[1] })) continue;
        // One that says something about the class around is another function in every instance.
        if (s.flags.friend and u.decl(x).b != p.class and isAround(p, h, own.requires_tokens)) continue;
        // Default arguments given before.
        const before = o.defined and !isMemberSpecialization(p, outer);
        // The declaration that stays, and the other.
        const keep, const other = if (before) .{ o.pattern, f } else .{ f, o.pattern };
        var own_ones = false;
        var others = false;
        for (u.paramsOf(keep), u.paramsOf(other)) |a1, b1| {
            const y = u.decl(a1);
            const z = u.decl(b1);
            own_ones = own_ones or !y.init_tokens.empty();
            if (!y.init_tokens.empty() or z.init_tokens.empty()) continue;
            y.init_tokens = z.init_tokens;
            y.b = if (z.b != none) z.b else u.decl(other).inner;
            others = true;
        }
        // They were written with other names of the parameters.
        if (others) {
            if ((before or own_ones) and o.defaults.params != none) return p.failAt(d.loc, "default arguments in more than two declarations of a function template are not supported yet", none);
            if (before) o.defaults = .{ .params = h.params, .lexical = lexical } else if (o.defaults.params == none) o.defaults = .{ .params = o.params, .lexical = o.lexical };
        }
        // Said by the declaration in the class, and not again.
        if (u.decl(o.pattern).flags.static) u.decl(f).flags.static = true;
        if (u.funcOf(o.pattern).explicit) u.funcOf(f).explicit = true;
        // A friend that is declared in its namespace now is found like others.
        if (!s.flags.friend) u.decl(x).flags.hidden = false;
        try merge(p, x, h, outer, lexical, tokens, defined, d.loc);
        if (!before) {
            u.templateOf(x).pattern = f;
            u.templateOf(x).seen_until = u.decls.len;
        }
        if (s.flags.friend) try access_.befriend(u, p.class, x);
        return;
    }
    if (d.name.qualified and !d.name.global) return p.failAt(d.loc, "the template '{s}' is not declared there with these parameters", name);
    const y = u.templateOf(t);
    y.pattern = f;
    y.tokens = tokens;
    y.defined = defined;
    y.seen_until = u.decls.len;
    u.decl(t).name = name;
    if (s.flags.friend) {
        u.decl(t).flags.hidden = true;
        u.decl(t).b = p.class;
        try access_.befriend(u, p.class, t);
    }
    try u.makeVisible(scope, name, t);
}

fn sameTemplateSignature(p: *const Parser, a: u32, b: u32, depths: [2]u32) bool {
    const t = &p.u.types;
    const x = p.u.decl(a).ty;
    const y = p.u.decl(b).ty;
    if (!mangle.sameSpellingIn(p.u, t.node(x).a, depths[0], t.node(y).a, depths[1])) return false;
    if (depths[0] == depths[1]) return decls.sameSignature(p, x, y);
    const v = t.node(x);
    const w = t.node(y);
    if (v.cv != w.cv or v.flags.ref != w.flags.ref or v.flags.variadic != w.flags.variadic) return false;
    const xs = t.params_of(x);
    const ys = t.params_of(y);
    if (xs.len != ys.len) return false;
    for (xs, ys) |c, d| if (!mangle.sameSpellingIn(p.u, c, depths[0], d, depths[1])) return false;
    return true;
}

/// `integral T` and `class T` are different parameters, and so are constants of different types:
/// `enable_if<A, int>::type = 0` and `enable_if<!A, int>::type = 0`.
fn sameConstraints(p: *Parser, a: u32, b: u32, n: u32, depths: [2]u32) Error!bool {
    const u = p.u;
    for (0..n) |i| {
        const k: u32 = @intCast(i);
        const x = u.template_params.at(a + k);
        const y = u.template_params.at(b + k);
        if (x.kind != y.kind or x.pack != y.pack) return false;
        if (!try written_.sameConcept(p, .{ .range = x.constraint, .scope = u.decl(x.decl).scope, .outer = depths[0] }, .{ .range = y.constraint, .scope = u.decl(y.decl).scope, .outer = depths[1] })) return false;
        // Types with expressions in them are never equal: then the spelling decides.
        if (x.kind == .value and !mangle.sameSpellingIn(u, u.decl(x.decl).ty, depths[0], u.decl(y.decl).ty, depths[1]) and !sameTokens(p, x.declaration, y.declaration)) return false;
    }
    return true;
}

/// The same for `requires` behind the headers from `x` and `y` on.
fn sameRequires(p: *Parser, a: Range, x: u32, b: Range, y: u32, depths: [2]u32) Error!bool {
    if (a.empty() or b.empty()) return a.empty() and b.empty();
    const u = p.u;
    return written_.same(p, .{ .range = a, .scope = u.decl(u.template_params.at(x).decl).scope, .outer = depths[0] }, .{ .range = b, .scope = u.decl(u.template_params.at(y).decl).scope, .outer = depths[1] });
}

/// Whether a constraint of a template declared here names parameters of a class template around it.
fn isAround(p: *const Parser, h: Header, requires: Range) bool {
    const u = p.u;
    if (written_.isAround(u, h.requires, p.scope) or written_.isAround(u, requires, p.scope)) return true;
    for (0..h.count) |i| if (written_.isAround(u, u.template_params.at(h.params + @as(u32, @intCast(i))).constraint, p.scope)) return true;
    return false;
}

/// Constraints are the same when they are spelled the same.
pub fn sameTokens(p: *const Parser, a: Range, b: Range) bool {
    if (a.end - a.start != b.end - b.start) return false;
    for (p.u.tokens[a.start..a.end], p.u.tokens[b.start..b.end]) |x, y| if (x.kind != y.kind or x.sym != y.sym) return false;
    return true;
}

fn variable(p: *Parser, h: Header, outer: u32, scope: u32, lexical: u32, access: unit.Access, start: u32, d: *const decls.Declarator) Error!void {
    const u = p.u;
    var defined = false;
    switch (p.kind()) {
        .equal => {
            p.next();
            defined = true;
            // The initializer can have commas inside of angle brackets: only `;` ends it.
            while (!p.at(.semi)) switch (p.kind()) {
                .l_paren, .l_brace, .l_square => try p.skipBalanced(),
                .eof => return p.fail("';' is expected here"),
                else => p.next(),
            };
        },
        .l_brace, .l_paren => {
            defined = true;
            try p.skipBalanced();
        },
        else => {},
    }
    const tokens: Range = .{ .start = start, .end = p.pos };
    try p.expect(.semi);
    const name = d.name.sym;
    const old = existing(p, if (d.name.args != none or d.name.scope != none) u.home(scope, name) else scope, name);
    var t: u32 = undefined;
    if (d.name.args != none) {
        if (old == none or u.templateOf(old).kind != .variable) return p.failAt(d.loc, "the template '{s}' is not declared", name);
        t = try addPartial(p, h, outer, lexical, old, d.name.args, tokens, defined, d.loc);
    } else if (old != none) {
        try merge(p, old, h, outer, lexical, tokens, defined, d.loc);
        t = old;
    } else t = try newTemplate(p, h, scope, lexical, name, d.loc, access, .{ .decl = 0, .kind = .variable, .defined = defined, .tokens = tokens });
    u.templateOf(t).seen_until = u.decls.len;
}

/// A member of a class template defined outside of it: kept for its instances.
fn outside(p: *Parser, h: Header, outer: u32, start: u32) Error!void {
    const u = p.u;
    const begin = p.pos;
    // Further headers belong to the member.
    while (p.at(.kw_template)) {
        p.next();
        if (!try p.skipAngles()) return p.fail("'>' is missing");
        if (p.at(.kw_requires)) {
            p.next();
            try decls.skipConstraint(p);
        }
    }
    // The class: the first name with arguments in front of `::`, the last such chain before the parameters.
    const m = p.pos;
    var name_at: u32 = none;
    var candidate: u32 = none;
    while (true) switch (p.kind()) {
        .ident => {
            const at = p.pos;
            p.next();
            if (p.at(.less) and try p.skipAngles() and p.at(.colon_colon) and candidate == none) candidate = at;
            if (!p.at(.colon_colon)) {
                const is_final = p.at(.ident) and p.token().sym == u.known.final and (p.peek(1) == .colon or p.peek(1) == .l_brace);
                if (is_final or p.at(.l_paren) or p.at(.equal) or p.at(.semi) or p.at(.l_brace) or p.at(.l_square) or p.at(.colon)) {
                    name_at = candidate;
                    break;
                }
                candidate = none;
            }
        },
        .colon_colon, .tilde, .kw_template => p.next(),
        .kw_operator => {
            name_at = candidate;
            break;
        },
        .kw_decltype, .kw___attribute__, .kw___declspec, .kw_alignas, .kw___typeof__ => {
            candidate = none;
            p.next();
            if (p.at(.l_paren)) try p.skipBalanced();
        },
        .l_square => try p.skipBalanced(),
        .semi, .l_paren, .l_brace, .equal, .eof => break,
        else => {
            candidate = none;
            p.next();
        },
    };
    if (name_at == none) return p.failAt(u.tokens[start].loc, "this template is not understood: a member of a class template is expected", none);
    // Its qualifier, if it has one, is read with it.
    var from = name_at;
    while (from > m and (u.tokens[from - 1].kind == .colon_colon or (u.tokens[from - 1].kind == .ident and u.tokens[from].kind == .colon_colon))) from -= 1;
    p.pos = from;
    var n = try p.name(.{ .filter = .before_colons, .declaring = true, .stop = colonsAfter(p, name_at) });
    // Of a class that is an instance already, the member template that follows.
    while (n.as_type != types.no_type and u.classType(n.as_type) != null) {
        while (!p.at(.ident) or p.peek(1) != .less or colonsAfter(p, p.pos) == none) {
            if (p.at(.l_paren) or p.at(.l_brace) or p.at(.semi) or p.at(.equal) or p.at(.eof)) return p.failAt(n.loc, "'{s}' is no class template", n.sym);
            p.next();
        }
        name_at = p.pos;
        p.pos = from;
        n = try p.name(.{ .filter = .before_colons, .declaring = true, .stop = colonsAfter(p, name_at) });
    }
    const t = if (n.as_type != types.no_type and u.types.kind(n.as_type) == .template_id) u.types.node(n.as_type).b else return p.failAt(n.loc, "'{s}' is no class template", n.sym);
    const args = u.types.node(n.as_type).hi;
    // To the end of the definition.
    p.pos = m;
    while (true) switch (p.kind()) {
        // It can have braces of its own: `requires requires { ... } && C<T> { body }`.
        .kw_requires => {
            p.next();
            try decls.skipConstraint(p);
        },
        // The value of a variable can be such an expression: that has no body behind it.
        .equal => {
            p.next();
            if (u.tokens[p.pos - 2].kind == .kw_operator) continue;
            while (!p.at(.semi)) switch (p.kind()) {
                .l_paren, .l_square, .l_brace => try p.skipBalanced(),
                .eof => return p.fail("';' is expected here"),
                else => p.next(),
            };
        },
        .l_paren, .l_square => try p.skipBalanced(),
        .semi => {
            p.next();
            break;
        },
        .l_brace => {
            try p.skipBalanced();
            // `: a{1}, b{2} { body }`
            if (p.at(.comma) or p.at(.l_brace)) continue;
            _ = p.eat(.semi);
            break;
        },
        .eof => return p.fail("';' is expected here"),
        else => p.next(),
    };
    // Of the template or of one of its partial specializations?
    var owner = t;
    if (!sameArgs(p, args, try identity(p, t))) {
        var x = u.templateOf(t).first_partial;
        while (x != none and !sameArgs(p, u.templateOf(x).args, args)) x = u.templateOf(x).next_partial;
        if (x == none) return p.failAt(n.loc, "no specialization of '{s}' has these arguments", n.sym);
        owner = x;
    }
    // Of a class template in an instance of another one: the definition named the parameters of both.
    const lexical = if (u.scope(outer).kind == .template) try decls.inside(p, outer, u.templateOf(owner).lexical) else u.templateOf(owner).lexical;
    const i = try u.templates.add(.{ .decl = owner, .kind = .function, .lexical = lexical, .defined = true, .depth = 0, .params = h.params, .nparams = h.count, .requires = h.requires, .tokens = .{ .start = begin, .end = p.pos } });
    const o = u.templateOf(owner);
    if (o.first_member == none) o.first_member = i else u.templates.at(o.last_member).next_member = i;
    o.last_member = i;
    // What was declared up to here can be used in it.
    o.seen_until = u.decls.len;
}

/// The `::` behind the arguments of the name at token `i`.
fn colonsAfter(p: *Parser, i: u32) u32 {
    const saved = p.pos;
    defer p.pos = saved;
    p.pos = i + 1;
    const good = p.skipAngles() catch false;
    return if (good) p.pos else none;
}

/// Equal lists; template template parameters are the same when they stand at the same place.
fn sameArgs(p: *const Parser, a: types.Args, b: types.Args) bool {
    if (a == b) return true;
    const u = p.u;
    const xs = u.types.argsOf(a);
    const ys = u.types.argsOf(b);
    if (xs.len != ys.len) return false;
    for (xs, ys) |x, y| {
        if (x.kind != y.kind) return false;
        const same = switch (x.kind) {
            .pack => sameArgs(p, x.x, y.x),
            .template => x.x == y.x or (u.decl(x.x).kind == .template_param and u.decl(y.x).kind == .template_param and
                u.paramOf(x.x).depth == u.paramOf(y.x).depth and u.paramOf(x.x).index == u.paramOf(y.x).index),
            else => x.ty == y.ty and x.x == y.x and x.lo == y.lo and x.hi == y.hi,
        };
        if (!same) return false;
    }
    return true;
}

/// The arguments that are a template's own parameters: `A<T, Ts...>` inside A.
pub fn identity(p: *Parser, t: u32) Error!types.Args {
    const u = p.u;
    const x = u.templateOf(t).*;
    var list: [max_params]Arg = undefined;
    for (0..x.nparams) |i| {
        const q = u.template_params.at(x.params + @as(u32, @intCast(i))).*;
        const d = u.decl(q.decl).*;
        const depth = q.depth;
        var a: Arg = switch (q.kind) {
            .type => .{ .kind = .type, .ty = try u.types.param(depth, q.index, q.pack) },
            .template => .{ .kind = .template, .x = q.decl, .lo = if (q.pack) 2 else 0 },
            .value => try argFromExpr(p, try p.make(.{ .op = .name, .a = q.decl, .ty = d.ty, .flags = .{ .dependent = true, .open_pack = q.pack }, .loc = d.loc })),
        };
        if (q.kind == .value and q.pack) {
            a.x = try sharedExpansion(p, a.x);
            a.lo = 0;
        }
        if (q.kind == .type and q.pack) a.ty = try u.types.expansion(a.ty);
        list[i] = if (q.pack) .{ .kind = .pack, .x = try u.types.list(&.{a}) } else a;
    }
    return u.types.list(list[0..x.nparams]);
}

// ---- arguments ----

/// An expression as a template argument. Its type is brought to the parameter's later.
pub fn argFromExpr(p: *Parser, e: u32) Error!Arg {
    const u = p.u;
    const x = u.tree(e).*;
    if (x.flags.dependent) return .{ .kind = .expr, .x = try sharedTree(p, e), .ty = x.ty, .lo = @intFromBool(x.flags.open_pack) };
    const waits: Arg = .{ .kind = .expr, .x = e, .ty = x.ty, .lo = Arg.pending };
    if (u.types.kind(x.ty) == .overloaded or u.types.kind(x.ty) == .record or x.op == .string) return waits;
    if (x.category == .lvalue and u.types.kind(x.ty) != .array and u.types.kind(x.ty) != .func) {
        // A variable that is no constant can be what a reference is bound to.
        u.log.quiet += 1;
        defer u.log.quiet -= 1;
        const v = readable(p, e) catch |err| {
            if (err == error.NoSpace) return err;
            const a = constant.value(p, e) catch |other| if (other == error.NoSpace) return other else @as(constant.Value, .nothing);
            if (a == .address and a.address.base == .decl) return waits;
            // Said aloud below.
            return aloud(p, e);
        };
        var a = try argFromValue(p, v, try u.types.decay(x.ty), x.loc);
        // For a parameter that is a reference it is the variable that counts: `fit` decides.
        if (a.kind == .value) a.x = staticVariable(u, e);
        return a;
    }
    const v = try constant.value(p, try convert.rvalue(p, e));
    return argFromValue(p, v, try u.types.decay(x.ty), x.loc);
}

/// The variable that `e` names if it is there as long as the program, or none.
fn staticVariable(u: *const Unit, e: u32) u32 {
    var i = e;
    while (u.tree(i).op == .paren) i = u.tree(i).a;
    const x = u.tree(i);
    if (x.op != .name or u.decl(x.a).kind != .variable or u.decl(x.a).scope == none or !u.types.isArithmetic(u.decl(x.a).ty)) return none;
    if (u.decl(x.a).flags.static or u.scope(u.decl(x.a).scope).kind == .class) return x.a;
    return switch (u.scope(u.decl(x.a).scope).kind) {
        .global, .namespace => x.a,
        else => none,
    };
}

fn readable(p: *Parser, e: u32) Error!constant.Value {
    return constant.value(p, try convert.rvalue(p, e));
}
/// The error that reading `e` is.
fn aloud(p: *Parser, e: u32) Error!Arg {
    const quiet = p.u.log.quiet;
    p.u.log.quiet = quiet - 1;
    defer p.u.log.quiet = quiet;
    _ = try readable(p, e);
    return p.failAt(p.u.tree(e).loc, "this is no constant", none);
}

/// The settled tree `e` for a parameter of type `to`: a converted constant. Null when it is none.
fn argForType(p: *Parser, e: u32, to: Type) Error!?Arg {
    const u = p.u;
    const where = u.tree(e).loc;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    const refused = u.log.refused;
    return convertedArg(p, e, to, where) catch |err| {
        if (err == error.NoSpace) return err;
        u.log.blame(refused);
        return null;
    };
}
fn convertedArg(p: *Parser, e: u32, to: Type, where: u32) Error!?Arg {
    const u = p.u;
    const t = &u.types;
    var ty = to;
    if (t.classToFind(ty) != null) {
        ty = try guides.find(p, ty, &.{e}, .{}, where);
    } else if (check.hasAuto(p, ty)) {
        if (t.kind(u.tree(e).ty) == .overloaded) {
            var o = e;
            while (u.tree(o).op == .paren or u.tree(o).op == .unary) o = u.tree(o).a;
            const f = u.tree(try check.single(p, o)).ty;
            if (t.kind(f) != .func) return null;
            ty = if (t.isRef(to)) try t.lref(f) else try t.pointer(f);
        } else if (t.isRef(to)) {
            if (u.tree(e).category != .lvalue) return null;
            ty = try t.lref(u.tree(e).ty);
        } else ty = try t.decay(u.tree(e).ty);
    }
    if (t.isDependent(ty)) return .{ .kind = .expr, .x = e, .ty = u.tree(e).ty, .lo = Arg.pending };
    ty = try t.withoutCv(ty);
    const c = try convert.into(p, e, ty, .{});
    if (t.kind(ty) == .record) return try argFromObject(p, c, ty, where);
    const v = try constant.value(p, c);
    if (t.isRef(ty)) {
        if (v != .address or v.address.base != .decl or v.address.offset != 0 or site_.isNameless(u, v.address.x)) return null;
        return .{ .kind = .address, .ty = ty, .x = v.address.x };
    }
    return try argFromValue(p, v, ty, where);
}

/// The object that `e` makes, which every template with an equal argument shares: a variable with
/// the value in its name.
fn argFromObject(p: *Parser, e: u32, ty: Type, where: u32) Error!Arg {
    const u = p.u;
    const d = try u.declareUnnamed(.{
        .kind = .variable,
        .loc = where,
        .scope = Unit.global,
        .ty = try u.types.withCv(ty, true, false),
        .init = e,
        .flags = .{ .constexpr = true, .@"inline" = true, .defined = true },
    });
    _ = try constant.object(p, d);
    var buf: [4096]u8 = undefined;
    var m: mangle.Mangler = .init(u, &buf);
    const name = try u.symbols.intern(try m.ofObject(d));
    const old = u.named(Unit.global, name);
    if (old != none) return .{ .kind = .address, .ty = ty, .x = old };
    u.decl(d).name = name;
    // The names of Visual C++ would have more around it.
    if (u.target.msvc()) u.decl(d).asm_name = name;
    try u.makeVisible(Unit.global, name, d);
    return .{ .kind = .address, .ty = ty, .x = d };
}

fn argFromValue(p: *Parser, v: constant.Value, ty: Type, where: u32) Error!Arg {
    switch (v) {
        .int => |n| {
            const bits: u128 = @as(u128, @bitCast(n)) & exprs.maskOf(p.u.types.intBits(check.valueType(p, ty)));
            return .{ .kind = .value, .ty = ty.bare(), .lo = @truncate(bits), .hi = @truncate(bits >> 64) };
        },
        .real => |r| {
            const bits: u128 = switch (p.u.types.kind(ty)) {
                .fp16, .float16 => @as(u16, @bitCast(@as(f16, @floatCast(r)))),
                .float => @as(u32, @bitCast(@as(f32, @floatCast(r)))),
                .double => @as(u64, @bitCast(@as(f64, @floatCast(r)))),
                else => return p.failAt(where, "a long double as a template argument is not supported", none),
            };
            return .{ .kind = .value, .ty = ty.bare(), .lo = @truncate(bits), .hi = 0 };
        },
        .address => |a| {
            if (a.isNull() and a.offset == 0) return .{ .kind = .value, .ty = ty.bare() };
            if (a.base != .decl or site_.isNameless(p.u, a.x)) return p.failAt(where, "this address cannot be a template argument", none);
            if (a.offset != 0) return p.failAt(where, "a template argument that points into an object is not supported", none);
            return .{ .kind = .address, .ty = ty.bare(), .x = a.x };
        },
        .nothing => return p.failAt(where, "this is no constant", none),
    }
}

/// Equal dependent expressions are one tree, so that types with them can be equal. Only the
/// plain name of a parameter is looked for; [temp.over.link] allows more.
pub fn sharedTree(p: *Parser, e: u32) Error!u32 {
    const u = p.u;
    var i = e;
    while (u.tree(i).op == .paren) i = u.tree(i).a;
    const x = u.tree(i);
    if (x.op != .name or u.decl(x.a).kind != .template_param) return e;
    const q = u.paramOf(x.a).*;
    // The first tree made for this parameter's place is remembered under a name.
    var buf: [64]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "<{d}.{d}.{d}.{d}>", .{ q.depth, q.index, x.ty.raw(), @intFromBool(q.pack) }) catch unreachable;
    const name = try u.symbols.intern(s);
    const old = u.named(Unit.global, name);
    if (old != none) return u.decl(old).init;
    const d = try u.declareUnnamed(.{ .kind = .nothing, .scope = Unit.global, .init = i });
    try u.makeVisible(Unit.global, name, d);
    return i;
}

/// `e...`, one tree for equal ones.
pub fn sharedExpansion(p: *Parser, e: u32) Error!u32 {
    const u = p.u;
    var buf: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "<{d}...>", .{e}) catch unreachable;
    const name = try u.symbols.intern(s);
    const old = u.named(Unit.global, name);
    if (old != none) return u.decl(old).init;
    const x = try p.make(.{ .op = .expansion, .a = e, .flags = .{ .dependent = true }, .loc = u.tree(e).loc, .ty = .basic(.dependent) });
    const d = try u.declareUnnamed(.{ .kind = .nothing, .scope = Unit.global, .init = x });
    try u.makeVisible(Unit.global, name, d);
    return x;
}

/// A template argument as an expression.
pub fn valueOfArg(p: *Parser, a: Arg, where: u32) Error!u32 {
    const u = p.u;
    switch (a.kind) {
        .value => {
            if (u.types.isFloat(a.ty)) {
                const r: f128 = switch (u.types.kind(a.ty)) {
                    .fp16, .float16 => @as(f16, @bitCast(@as(u16, @truncate(a.lo)))),
                    .float => @as(f32, @bitCast(@as(u32, @truncate(a.lo)))),
                    else => @as(f64, @bitCast(a.lo)),
                };
                return p.make(.{ .op = .real, .a = try u.reals.add(r), .ty = a.ty, .loc = where, .flags = .{ .checked = true } });
            }
            const k = u.types.kind(a.ty);
            if (k == .pointer or k == .nullptr or k == .member_ptr) return convert.zero(p, a.ty, where);
            return exprs.integer(p, where, a.lo | (@as(u128, a.hi) << 64), a.ty);
        },
        .address => {
            const n = try check.nameOf(p, a.x, where);
            check.want(p, a.x);
            if (u.types.isRef(a.ty) or u.types.kind(a.ty) == .record) return n;
            if (u.types.kind(u.decl(a.x).ty) == .array or u.types.kind(u.decl(a.x).ty) == .func) return convert.implicit(p, n, a.ty);
            return p.make(.{ .op = .unary, .sub = @backingInt(Kind.amp), .a = n, .ty = a.ty, .loc = where, .flags = .{ .checked = true } });
        },
        .expr => return a.x,
        // Only when it is counted: an element that does not exist.
        else => return p.failAt(where, "a constant is expected here", none),
    }
}

/// Argument `a` for parameter `q` of a template whose earlier arguments are bound in `scope`.
/// Null when it does not fit.
fn fit(p: *Parser, q: unit.TemplateParam, given: Arg, scope: u32) Error!?Arg {
    const u = p.u;
    var a = given;
    const named = if (a.kind == .value) a.x else none;
    if (a.kind == .value) a.x = none;
    switch (q.kind) {
        .type => return if (a.kind == .type) a else null,
        .template => {
            if (a.kind == .template) return a;
            return null;
        },
        .value => {},
    }
    if (a.kind != .value and a.kind != .address and a.kind != .expr) return null;
    if (a.kind == .expr and a.lo & Arg.pending == 0) return a;
    var ty = try decls.elsewhere(p, q.declaration, scope, Type, valueType);
    if (a.kind == .expr) return argForType(p, a.x, ty);
    if (named != none and u.types.isRef(ty) and !u.types.isDependent(ty)) return argForType(p, try check.nameOf(p, named, u.tokens[q.declaration.start].loc), ty);
    if (u.types.classToFind(ty) != null and u.types.kind(a.ty) != .record) return argForType(p, try valueOfArg(p, a, u.tokens[q.declaration.start].loc), ty);
    if (check.hasAuto(p, ty)) ty = a.ty;
    if (u.types.isDependent(ty)) return a;
    ty = try u.types.withoutCv(ty);
    if (a.ty == ty) return a;
    const e = if (u.types.isRef(ty) and a.kind == .address) try check.nameOf(p, a.x, u.tokens[q.declaration.start].loc) else try valueOfArg(p, a, u.tokens[q.declaration.start].loc);
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    const c = convert.into(p, e, ty, .{ .user = false }) catch |err| return if (err == error.NoSpace) err else null;
    const v = constant.value(p, c) catch |err| return if (err == error.NoSpace) err else null;
    var r = argFromValue(p, v, ty, 0) catch |err| return if (err == error.NoSpace) err else null;
    // No value may be lost.
    if (a.kind == .value and r.kind == .value and u.types.isInteger(ty) and u.types.isInteger(a.ty) and u.types.kind(ty) != .bool) {
        const x = constant.wrap(p, a.ty, @bitCast(a.lo | (@as(u128, a.hi) << 64)));
        const y = constant.wrap(p, ty, @bitCast(r.lo | (@as(u128, r.hi) << 64)));
        if (x != y) return null;
    }
    r.ty = ty;
    return r;
}

fn valueType(p: *Parser) Error!Type {
    const s = try decls.specifiers(p, false);
    const d = try decls.declarator(p, s.ty, .either);
    if (p.eat(.ellipsis)) _ = p.eat(.ident);
    if (p.u.types.isRef(d.ty)) return d.ty;
    return p.u.types.decay(d.ty);
}

/// Equal constants are equal arguments, whatever they were called.
fn withoutNames(p: *Parser, written: types.Args) Error!types.Args {
    const u = p.u;
    const given = u.types.argsOf(written);
    var any = false;
    for (given) |a| any = any or (a.kind == .value and a.x != none);
    var list: [256]Arg = undefined;
    if (!any or given.len > list.len) return written;
    for (given, list[0..given.len]) |a, *o| {
        o.* = a;
        if (a.kind == .value) o.x = none;
    }
    return u.types.list(list[0..given.len]);
}

/// The arguments in the form of the parameters: defaults added, packs gathered, constants of the
/// right type. Null when they do not fit. `written` may be shorter for functions: see deduce.sig.
pub fn normalize(p: *Parser, t: u32, written: types.Args, where: u32) Error!?types.Args {
    const u = p.u;
    const x = u.templateOf(t).*;
    const given = u.types.argsOf(written);
    // A pack that is not expanded yet has an unknown number of arguments: they stay as written.
    for (given, 0..) |a, i| {
        if (!parser.isExpansion(u, a)) continue;
        const to_pack = i < x.nparams and u.template_params.at(x.params + @as(u32, @intCast(i))).pack;
        const beyond = x.nparams > 0 and i >= x.nparams and u.template_params.at(x.params + x.nparams - 1).pack;
        if (!to_pack and !beyond) return try withoutNames(p, written);
    }
    const scope = try u.newScope(.template, u.templateOf(t).lexical, t);
    var list: [max_params]Arg = undefined;
    var g: usize = 0;
    for (0..x.nparams) |k| {
        const i: u32 = @intCast(k);
        const q = u.template_params.at(x.params + i).*;
        if (q.pack) {
            var items: [256]Arg = undefined;
            var n: usize = 0;
            while (g < given.len) : (g += 1) {
                if (n == items.len) return error.NoSpace;
                items[n] = try fit(p, q, given[g], scope) orelse return null;
                n += 1;
            }
            list[k] = .{ .kind = .pack, .x = try u.types.list(items[0..n]) };
        } else if (g < given.len) {
            list[k] = try fit(p, q, given[g], scope) orelse return null;
            g += 1;
        } else {
            const d = try defaultArg(p, t, x.params, i, list[0..k], where) orelse return null;
            list[k] = try fit(p, q, d, scope) orelse return null;
        }
        try bindOne(p, scope, q, list[k]);
    }
    if (g < given.len) return null;
    return try u.types.list(list[0..x.nparams]);
}

/// Deduced arguments, one for each parameter: the constants get the types of the parameters.
pub fn fitted(p: *Parser, t: u32, list: []Arg) Error!?types.Args {
    const u = p.u;
    const x = u.templateOf(t).*;
    var scope = try u.newScope(.template, x.lexical, t);
    for (list, 0..) |*a, i| {
        if (x.guides != none and i == u.templateOf(x.guides).nparams) scope = try guides.scoped(p, t, list[0..i], scope);
        const q = u.template_params.at(x.params + @as(u32, @intCast(i))).*;
        if (q.pack) {
            var items: [256]Arg = undefined;
            const n = u.types.argsOf(a.x).len;
            if (n > items.len) return error.NoSpace;
            for (0..n) |k| items[k] = try fit(p, q, u.types.argsOf(a.x)[k], scope) orelse return null;
            a.x = try u.types.list(items[0..n]);
        } else a.* = try fit(p, q, a.*, scope) orelse return null;
        try bindOne(p, scope, q, a.*);
    }
    return try u.types.list(list);
}

/// The default of parameter `i`, read with the arguments before it. Null: there is none.
pub fn defaultArg(p: *Parser, t: u32, params: u32, i: u32, before: []const Arg, where: u32) Error!?Arg {
    const u = p.u;
    const q = u.template_params.at(params + i).*;
    if (q.default.empty()) return null;
    if (p.depth >= Parser.max_depth) return p.failAt(where, "templates need each other too deeply", none);
    var scope = try u.newScope(.template, u.templateOf(t).lexical, t);
    for (before, 0..) |a, k| try bindOne(p, scope, u.template_params.at(q.default_header + @as(u32, @intCast(k))).*, a);
    if (u.templateOf(t).guides != none) scope = try guides.scoped(p, t, before, scope);
    p.depth += 1;
    defer p.depth -= 1;
    return switch (q.kind) {
        .type => .{ .kind = .type, .ty = try decls.elsewhere(p, q.default, scope, Type, decls.typeAlone) },
        .value => try argFromExpr(p, try decls.elsewhere(p, q.default, scope, u32, defaultValue)),
        .template => .{ .kind = .template, .x = try decls.elsewhere(p, q.default, scope, u32, templateName) },
    };
}

fn defaultValue(p: *Parser) Error!u32 {
    // The `>` behind it ends the header.
    p.greater_closes = true;
    return exprs.constantExpression(p);
}

fn templateName(p: *Parser) Error!u32 {
    const n = try p.name(.{});
    if (n.decl == none or n.args != none) return p.failAt(n.loc, "the name of a template is expected here", none);
    const x = p.u.decl(n.decl);
    if (x.kind == .class and x.from != none) return x.from;
    if (x.kind != .template and x.kind != .template_param) return p.failAt(n.loc, "'{s}' is no template", n.sym);
    return n.decl;
}

/// Declares the argument under the parameter's name.
fn bindOne(p: *Parser, scope: u32, q: unit.TemplateParam, a: Arg) Error!void {
    const u = p.u;
    const o = u.decl(q.decl).*;
    var d: unit.Decl = .{ .kind = .alias, .name = o.name, .loc = o.loc, .scope = scope, .flags = .{ .pack = q.pack } };
    if (q.pack) d.args = a.x;
    switch (q.kind) {
        .type => if (!q.pack) {
            d.ty = a.ty;
        },
        .value => {
            d.kind = .variable;
            d.a = bound_value;
            d.flags.constexpr = true;
            if (!q.pack) {
                d.init = try valueOfArg(p, a, o.loc);
                d.ty = a.ty;
            }
        },
        .template => {
            d.kind = .using_shadow;
            d.a = if (q.pack) none else a.x;
        },
    }
    _ = try u.declare(d);
}

/// A scope with all arguments, for the header `params`.
pub fn bind(p: *Parser, t: u32, params: u32, args: types.Args) Error!u32 {
    return bindIn(p, t, params, args, p.u.templateOf(t).lexical);
}
fn bindIn(p: *Parser, t: u32, params: u32, args: types.Args, lexical: u32) Error!u32 {
    const u = p.u;
    const scope = try u.newScope(.template, lexical, t);
    for (0..u.types.argsOf(args).len) |i| try bindOne(p, scope, u.template_params.at(params + @as(u32, @intCast(i))).*, u.types.argsOf(args)[i]);
    if (u.templateOf(t).guides != none) return guides.scoped(p, t, u.types.argsOf(args), scope);
    return scope;
}

// ---- types from templates ----

/// `A<args>` of a class or alias template. Null for functions and variables.
pub fn typeFor(p: *Parser, t: u32, written: types.Args, where: u32) Error!?Type {
    const u = p.u;
    const kind = u.templateOf(t).kind;
    if (kind != .class and kind != .alias) return null;
    const args = try normalize(p, t, written, where) orelse return p.failAt(where, "these arguments do not fit the template '{s}'", u.decl(t).name);
    if (kind == .alias) {
        // Which parameter gets what is not known before the pack is.
        if (args == written) for (u.types.argsOf(args)) |a| if (parser.isExpansion(u, a)) return try u.types.templateId(t, args);
        return try aliasFor(p, t, args, where);
    }
    if (u.types.argsDependent(args)) return try u.types.templateId(t, args);
    return u.decl(try classFor(p, t, args, where)).ty;
}

/// What the alias template `t` stands for, with its own parameters in it.
pub fn aliasPattern(p: *Parser, t: u32, where: u32) Error!Type {
    return aliasFor(p, t, try identity(p, t), where);
}

pub fn aliasFor(p: *Parser, t: u32, args: types.Args, where: u32) Error!Type {
    const u = p.u;
    const x = u.templateOf(t).*;
    if (!try traits.templateHolds(p, t, args)) return p.failAt(where, "the constraints of '{s}' are not satisfied", u.decl(t).name);
    if (p.depth >= Parser.max_depth) return p.failAt(where, "templates need each other too deeply", none);
    const scope = try bind(p, t, x.params, args);
    p.depth += 1;
    defer p.depth -= 1;
    const ty = try decls.elsewhere(p, x.tokens, scope, Type, decls.typeAlone);
    if (x.attributes.empty()) return ty;
    var a = try decls.elsewhere(p, x.attributes, scope, decls.Attributes, decls.aliasAttributes);
    return decls.vectorType(p, &a, ty, where);
}

/// The class of these arguments: declared, and defined when somebody needs it.
pub fn classFor(p: *Parser, t: u32, args: types.Args, where: u32) Error!u32 {
    const u = p.u;
    if (u.instance(t, args)) |i| return u.instances.at(i).decl;
    if (!try traits.templateHolds(p, t, args)) return p.failAt(where, "the constraints of '{s}' are not satisfied", u.decl(t).name);
    const o = u.decl(t).*;
    const x = try u.classes.add(.{ .decl = u.decls.len, .key = u.templateKey(t) });
    const d = try u.declareUnnamed(.{ .kind = .class, .name = o.name, .loc = o.loc, .scope = o.scope, .x = x, .from = t, .args = args, .abi_tag = o.abi_tag });
    u.decl(d).ty = try u.types.record(d);
    u.decl(d).inner = try u.newScope(.class, o.scope, d);
    u.decl(d).flags.internal = u.decl(u.scope(u.namespaceAround(o.scope)).decl).flags.internal;
    const i = try u.addInstance(t, args, d, where, .wanted);
    u.instances.at(i).by = trace.reader(p);
    return d;
}

/// Defines a class if its template is; an error if it cannot be.
pub fn complete(p: *Parser, c: u32, where: u32) Error!void {
    const u = p.u;
    if (u.classOf(c).complete) return;
    try tryComplete(p, c, where);
    if (!u.classOf(c).complete) {
        if (u.classOf(c).being_defined) return p.failAt(where, "'{s}' is needed before it is complete", u.decl(c).name);
        return p.failAt(where, "the class '{s}' is not complete", u.decl(c).name);
    }
}

pub fn tryComplete(p: *Parser, c: u32, where: u32) Error!void {
    const u = p.u;
    const x = u.decl(c).*;
    if (!u.classOf(c).later.empty()) return defineLater(p, c, where);
    if (u.classOf(c).complete or u.classOf(c).being_defined or x.from == none or u.decl(x.from).kind != .template) return;
    const i = u.instance(x.from, x.args) orelse return;
    const state = u.instances.at(i).state;
    // One that failed is not tried again.
    if (state != .wanted) return;
    if (p.depth >= Parser.max_depth) return p.failAt(where, "templates need each other too deeply", none);
    const saved = p.*;
    defer p.* = saved;
    // What is wrong inside is an error wherever the class is needed.
    const quiet = u.log.quiet;
    u.log.quiet = 0;
    defer u.log.quiet = quiet;
    const errors = u.log.errors;
    defer trace.note(p, c, errors);
    p.depth += 1;
    var args = x.args;
    // Its definition may stand outside of the class template it is a member of.
    if (u.memberOf(x.from)) |o| try defineMembers(p, o);
    const t = try deduce.choosePartial(p, x.from, &args, where);
    const y = u.templateOf(t).*;
    if (!y.defined) return;
    u.instances.at(i).state = .being_made;
    errdefer u.instances.at(i).state = .made;
    const scope = try bind(p, t, y.params, args);
    u.scope(u.decl(c).inner).parent = scope;
    const k = u.classOf(c);
    k.pattern = t;
    clean(p, scope);
    p.pos = y.tokens.start;
    p.making = c;
    k.key = switch (p.kind()) {
        .kw_struct => .@"struct",
        .kw_union => .@"union",
        else => .class,
    };
    p.packing = y.packing;
    p.vtordisp = y.vtordisp;
    var s: decls.Spec = .{};
    _ = try classes.classSpecifier(p, &s);
    u.instances.at(i).state = .made;
    try membersOutside(p, c);
}

/// Defines class `c`, a member of an instance, whose text was only stepped over.
fn defineLater(p: *Parser, c: u32, where: u32) Error!void {
    const u = p.u;
    if (p.depth >= Parser.max_depth) return p.failAt(where, "templates need each other too deeply", none);
    const k = u.classOf(c);
    const start = k.later.start;
    k.later = .{};
    const saved = p.*;
    const quiet = u.log.quiet;
    u.log.quiet = 0;
    defer u.log.quiet = quiet;
    clean(p, u.decl(c).scope);
    p.depth += 1;
    // What waits for the class around it goes on waiting.
    const waits = saved.open_classes != 0 and u.classOf(u.memberOf(c).?).being_defined;
    p.open_classes = @intFromBool(waits);
    p.packing = k.pack;
    p.vtordisp = k.vtordisp;
    p.pos = start;
    p.making = c;
    var s: decls.Spec = .{};
    const r = classes.classSpecifier(p, &s);
    const late = p.late.len;
    p.* = saved;
    if (waits) p.late.len = late;
    _ = try r;
}

/// The parser as it is at the beginning of a declaration in `scope`.
pub fn clean(p: *Parser, scope: u32) void {
    p.enterScope(scope);
    p.unbound = 0;
    p.unevaluated = 0;
    p.lambda = none;
    p.class = none;
    p.function = none;
    p.this_type = types.no_type;
    p.open_classes = 0;
    p.c_linkage = false;
    p.detached = none;
    p.deduced = none;
    p.making = none;
    var s = scope;
    while (s != none) : (s = p.u.scope(s).parent) if (p.u.scope(s).kind == .class) {
        p.class = p.u.scope(s).decl;
        break;
    };
}

/// The definitions of members of class `c` outside of it, if it is an instance: `T A<T>::x = 1;`.
pub fn defineMembers(p: *Parser, c: u32) Error!void {
    if (p.u.classOf(c).pattern != none and !p.u.classOf(c).being_defined) try membersOutside(p, c);
}

/// Reads the definitions of members outside of the class that have not been read for `c` yet.
fn membersOutside(p: *Parser, c: u32) Error!void {
    const u = p.u;
    const t = u.classOf(c).pattern;
    if (t == none) return;
    const saved = p.*;
    defer p.* = saved;
    while (true) {
        const last = u.classOf(c).last_member;
        const i = if (last == none) u.templateOf(t).first_member else u.templates.at(last).next_member;
        if (i == none) return;
        // Before it is read: that may need this class again.
        u.classOf(c).last_member = i;
        const y = u.templates.at(i).*;
        var args = u.decl(c).args;
        if (u.templateOf(t).primary != none) args = try deduce.partialArgs(p, t, args) orelse return;
        const scope = try bindIn(p, t, y.params, args, y.lexical);
        clean(p, scope);
        p.class = none;
        p.depth += 1;
        p.pos = y.tokens.start;
        if (p.at(.kw_template)) try declaration(p, .public) else if ((p.at(.kw_class) or p.at(.kw_struct) or p.at(.kw_union) or p.at(.kw_enum)) and classAhead(p) != null) {
            var s: decls.Spec = .{};
            _ = try classes.classSpecifier(p, &s);
        } else if (!try abbreviated(p, .public)) try decls.simpleDeclaration(p, false);
        p.depth = saved.depth;
    }
}

// ---- functions and variables ----

/// The function template `t` makes for these arguments (all of them, in the form of the
/// parameters): declared; the body is read when it is wanted.
pub fn functionFor(p: *Parser, t: u32, args: types.Args, where: u32) Error!u32 {
    const u = p.u;
    if (u.instance(t, args)) |i| return u.instances.at(i).decl;
    if (p.depth >= Parser.max_depth) return p.failAt(where, "templates need each other too deeply", none);
    const x = u.templateOf(t).*;
    const saved = p.*;
    const mark = u.stack.len;
    defer {
        p.* = saved;
        u.stack.len = mark;
    }
    if (x.guides != none) {
        p.depth += 1;
        const g = try guides.instance(p, t, args, where);
        _ = try u.addInstance(t, args, g, where, .made);
        return g;
    }
    if (x.inherits != none) {
        p.depth += 1;
        const f = try classes.inheritedInstance(p, t, try functionFor(p, x.inherits, args, where));
        u.decl(f).args = args;
        _ = try u.addInstance(t, args, f, where, .made);
        return f;
    }
    const scope = try bind(p, t, x.params, args);
    clean(p, scope);
    p.depth += 1;
    p.pos = x.tokens.start;
    var spec: decls.Spec = .{};
    var d: decls.Declarator = .{ .ty = .basic(.void) };
    const k = u.memberOf(t);
    if (k != null and u.classOf(k.?).lambda) {
        try lambdas.head(p, &spec, &d);
    } else {
        spec = try decls.specifiers(p, p.class != none);
        d = try decls.declarator(p, if (spec.ty == types.no_type) .basic(.void) else spec.ty, .named);
    }
    try decls.attributes(p, &spec.attributes);
    try decls.conventions(p, &spec.attributes, &d, false);
    d.ty = try decls.vectorType(p, &spec.attributes, d.ty, d.loc);
    while (p.at(.ident)) p.next();
    if (u.types.kind(d.ty) != .func) return p.failAt(where, "with these arguments '{s}' is no function", u.decl(t).name);
    // It is found through the template, friend or not.
    spec.flags.friend = false;
    // The definition outside of the class does not repeat these.
    if (x.pattern != none) {
        if (u.decl(x.pattern).flags.static) spec.flags.static = true;
        if (u.funcOf(x.pattern).explicit) spec.explicit = true;
    }
    p.detached = t;
    const f = try decls.declareFunction(p, &spec, d, u.decl(t).flags.access);
    u.decl(f).args = args;
    try takeDefaults(p, t, f, args);
    _ = try decls.functionEnd(p, f);
    const i = try u.addInstance(t, args, f, where, .made);
    u.instances.at(i).by = trace.reader(&saved);
    return f;
}

/// The default arguments of the instance `f` that another declaration of the template has.
fn takeDefaults(p: *Parser, t: u32, f: u32, args: types.Args) Error!void {
    const u = p.u;
    const x = u.templateOf(t).*;
    if (x.defaults.params == none) return;
    const scope = try bindIn(p, t, x.defaults.params, args, x.defaults.lexical);
    const from = u.paramsOf(x.pattern);
    const to = u.paramsOf(f);
    var pack = false;
    for (from, 0..) |a, k| {
        const y = u.decl(a);
        pack = pack or y.flags.pack;
        if (y.init_tokens.empty()) continue;
        // Behind a pack the places are counted from the end.
        const i = if (pack) (to.len + k) -% from.len else k;
        if (i >= to.len) continue;
        const z = u.decl(to[i]);
        if (!z.init_tokens.empty()) continue;
        z.init_tokens = y.init_tokens;
        z.b = scope;
    }
}

/// `f<int>` where nothing is left to deduce; null otherwise.
pub fn explicitFunction(p: *Parser, t: u32, written: types.Args, where: u32) Error!?u32 {
    const u = p.u;
    if (u.templateOf(t).kind != .function) return null;
    // A pack takes more arguments from a call.
    const x = u.templateOf(t).*;
    if (x.nparams != 0 and u.template_params.at(x.params + x.nparams - 1).pack and u.types.argsOf(written).len < x.nparams) return null;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    const args = normalize(p, t, written, where) catch |e| return if (e == error.NoSpace) e else null;
    if (args == null or u.types.argsDependent(args.?)) return null;
    return functionFor(p, t, args.?, where) catch |e| return if (e == error.NoSpace) e else null;
}

/// The variable `v<args>`.
pub fn variableFor(p: *Parser, t: u32, written: types.Args, where: u32) Error!u32 {
    const u = p.u;
    if (u.templateOf(t).kind != .variable) return p.failAt(where, "'{s}' has no value", u.decl(t).name);
    const args = try normalize(p, t, written, where) orelse return p.failAt(where, "these arguments do not fit the template '{s}'", u.decl(t).name);
    if (u.instance(t, args)) |i| {
        if (u.instances.at(i).state == .being_made) return p.failAt(where, "'{s}' needs itself", u.decl(t).name);
        return u.instances.at(i).decl;
    }
    if (p.depth >= Parser.max_depth) return p.failAt(where, "templates need each other too deeply", none);
    if (!try traits.templateHolds(p, t, args)) return p.failAt(where, "the constraints of '{s}' are not satisfied", u.decl(t).name);
    var own = args;
    const chosen = try deduce.choosePartial(p, t, &own, where);
    const x = u.templateOf(chosen).*;
    const saved = p.*;
    const mark = u.stack.len;
    defer {
        p.* = saved;
        u.stack.len = mark;
    }
    const scope = try bind(p, chosen, x.params, own);
    clean(p, scope);
    p.depth += 1;
    p.pos = x.tokens.start;
    const s = try decls.specifiers(p, false);
    const d = try decls.declarator(p, s.ty, .named);
    p.detached = t;
    const v = try decls.declareVariable(p, &s, d);
    u.decl(v).args = args;
    const quiet = u.log.quiet;
    u.log.quiet = 0;
    defer u.log.quiet = quiet;
    // Its own scope, for what the initializer names.
    const i = try u.addInstance(t, args, v, where, .being_made);
    u.instances.at(i).by = trace.reader(&saved);
    const errors = u.log.errors;
    // Whoever needs it next is told as well.
    errdefer u.instances.at(i).args = none;
    errdefer trace.note(p, v, errors);
    try decls.initializer(p, v);
    u.instances.at(i).state = .made;
    return v;
}

/// Makes the body of a function available: a later definition of a template, or of a member
/// outside of its class, may have come since it was declared.
pub fn define(p: *Parser, f: u32, where: u32) Error!void {
    const u = p.u;
    const x = u.funcOf(f);
    if (x.body != none or !x.body_tokens.empty() or x.reading or x.synthesized or x.deleted or x.defaulted) return;
    if (u.memberOf(f)) |c| try defineMembers(p, c);
    if (!u.funcOf(f).body_tokens.empty()) return;
    const t = u.decl(f).from;
    if (t == none or u.decl(t).kind != .template or u.templateOf(t).kind != .function) return;
    const y = u.templateOf(t).*;
    if (!y.defined) return;
    // Read the definition as a declaration of the same function.
    const args = u.decl(f).args;
    const i = u.instance(t, args) orelse return;
    if (u.instances.at(i).state == .explicit) return;
    u.instances.at(i).args = none;
    const again = functionFor(p, t, args, where) catch |e| {
        u.instances.at(i).args = args;
        return e;
    };
    const z = u.funcOf(again).*;
    u.instances.at(u.instance(t, args).?).args = none;
    u.instances.at(i).args = args;
    x.body_tokens = z.body_tokens;
    x.init_tokens = z.init_tokens;
    x.params = z.params;
    x.nparams = z.nparams;
    x.defaulted = z.defaulted;
    x.deleted = z.deleted;
    u.decl(f).inner = u.decl(again).inner;
    u.scope(u.decl(f).inner).decl = f;
    u.decl(f).flags.defined = u.decl(again).flags.defined;
}

/// After the last declaration: bodies of functions that are used and have not been read, until
/// there are no more.
pub fn finish(p: *Parser) Error!void {
    const u = p.u;
    var again = true;
    while (again) {
        again = false;
        var i: u32 = 0;
        while (i < u.decls.len) : (i += 1) {
            const d = u.decl(i);
            if (d.kind != .function or !d.flags.wanted or d.flags.invalid) continue;
            if (u.funcOf(i).role == .destructor and u.funcOf(i).virtual) try dealloc.wantOf(p, u.memberOf(i).?);
            if (u.funcOf(i).body != none) continue;
            const where = d.loc;
            define(p, i, where) catch |e| {
                if (e == error.NoSpace) return e;
                u.decl(i).flags.invalid = true;
                continue;
            };
            if (u.funcOf(i).body_tokens.empty() and !stmts.isMade(u, i)) continue;
            again = true;
            stmts.functionBody(p, i) catch |e| {
                if (e == error.NoSpace) return e;
                u.decl(i).flags.invalid = true;
            };
        }
    }
    try written_.prepare(p);
}

// ---- explicit ones ----

/// `template class A<int>;`, `template void f(int);`, with `extern` in front: made elsewhere.
pub fn explicitInstantiation(p: *Parser, is_extern: bool) Error!void {
    const u = p.u;
    // It may name what is private, and so may an explicit specialization, [temp.spec].
    const access = p.access;
    p.access = .off;
    defer p.access = access;
    p.next();
    if (p.at(.kw_class) or p.at(.kw_struct) or p.at(.kw_union)) {
        p.next();
        var a: decls.Attributes = .{};
        try decls.attributes(p, &a);
        const n = try p.name(.{ .filter = .types });
        const t = try decls.typeOfName(p, &n) orelse return p.failAt(n.loc, "'{s}' is no class", n.sym);
        const c = u.classType(t) orelse return p.failAt(n.loc, "'{s}' is no class", n.sym);
        try p.expect(.semi);
        if (is_extern) return;
        try complete(p, c, n.loc);
        try wantMembers(p, c);
        return;
    }
    const s = try decls.specifiers(p, false);
    if (s.ty == types.no_type and !p.at(.ident)) return p.fail("a function is expected here");
    const d = try decls.declarator(p, if (s.ty == types.no_type) .basic(.void) else s.ty, .named);
    try p.expect(.semi);
    if (u.types.kind(d.ty) != .func) {
        if (is_extern) return;
        var v = d.name.decl;
        if (v != none and u.decl(v).kind == .template and d.name.args != none) v = try variableFor(p, v, d.name.args, d.loc);
        if (v == none or u.decl(v).kind != .variable) return p.failAt(d.loc, "no template '{s}' makes this variable", d.name.sym);
        if (u.memberOf(v)) |c| try defineMembers(p, c);
        try decls.needInitializer(p, v);
        u.decl(v).flags.made_here = true;
        return;
    }
    const f = try functionOfTemplate(p, &d, d.ty) orelse return p.failAt(d.loc, "no template '{s}' makes this function", d.name.sym);
    if (is_extern) return;
    check.want(p, f);
    u.decl(f).flags.made_here = true;
}

fn wantMembers(p: *Parser, c: u32) Error!void {
    const u = p.u;
    var d = u.scope(u.decl(c).inner).first;
    while (d != none) : (d = u.decl(d).sibling) switch (u.decl(d).kind) {
        .function => {
            const f = u.funcOf(d);
            if (f.deleted or f.excluded or !try traits.constraintsHold(p, d)) continue;
            check.want(p, d);
            if (!f.implicit) u.decl(d).flags.made_here = true;
        },
        .variable => {
            try decls.needInitializer(p, d);
            u.decl(d).flags.made_here = u.decl(d).flags.defined;
        },
        .class => {
            try tryComplete(p, d, u.decl(d).loc);
            if (u.classOf(d).complete) try wantMembers(p, d);
        },
        else => {},
    };
}

/// The function that one of the templates (or ordinary members) named by a declarator makes with type `ty`.
pub fn functionOfTemplate(p: *Parser, d: *const decls.Declarator, ty: Type) Error!?u32 {
    const u = p.u;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    if (d.name.decl != none and u.decl(d.name.decl).kind == .class and d.name.scope != none) {
        // `A<int>::A(int)`
        var c = u.named(d.name.scope, try decls.constructorName(p));
        while (c != none) : (c = u.decl(c).next) _ = try u.stack.add(c);
    }
    const constructors = u.stack.len - mark;
    var best: ?u32 = null;
    var from: u32 = none;
    const n = if (constructors != 0) constructors else if (d.name.decl != none) 1 else if (d.name.set != none) u.list(d.name.set).len else 0;
    for (0..n) |i| {
        const t = if (constructors != 0) u.stack.items[mark + i] else if (d.name.decl != none) d.name.decl else u.list(d.name.set)[i];
        if (u.decl(t).kind == .function and decls.sameSignature(p, u.decl(t).ty, ty)) return t;
        if (u.decl(t).kind != .template) continue;
        const f = try deduce.deduceType(p, t, d.name.args, ty, d.loc) orelse continue;
        if (best != null and try deduce.moreSpecialized(p, t, from) <= 0) continue;
        best = f;
        from = t;
    }
    return best;
}

/// After `template <>`.
fn explicitSpecialization(p: *Parser) Error!void {
    const u = p.u;
    // `template <> template <class U> void A<int>::f(U)`: every header counts for one class around.
    const outer = p.scope;
    defer p.scope = outer;
    const access = p.access;
    p.access = .off;
    defer p.access = access;
    while (p.at(.kw_template)) {
        if (p.peek(1) != .less) return p.fail("'<' is expected here");
        p.scope = try u.newScope(.template, p.scope, none);
        if (p.peek(2) != .greater) return declaration(p, .public);
        p.next();
        p.next();
        p.next();
    }
    // `template <> template <> void A<int>::f(char)`: a member like any other of that class.
    p.scope = outer;
    if (classAhead(p)) |at| {
        const start = p.pos;
        p.next();
        var a: decls.Attributes = .{};
        try decls.attributes(p, &a);
        const n = try p.name(.{ .filter = .types });
        const c = if (n.as_type != types.no_type) u.classType(n.as_type) else null;
        if (c == null or u.decl(c.?).from == none) return p.failAt(u.tokens[at].loc, "'{s}' is no class made from a template", u.tokens[at].sym);
        const k = u.classOf(c.?);
        if (k.complete) return p.failAt(n.loc, "'{s}' was used before this specialization", n.sym);
        const i = u.instance(u.decl(c.?).from, u.decl(c.?).args).?;
        u.instances.at(i).state = .explicit;
        // Not a member of a class template any more: the scope around is the template's.
        u.scope(u.decl(c.?).inner).parent = u.decl(u.decl(c.?).from).scope;
        if (p.at(.semi)) return p.next();
        k.key = switch (u.tokens[start].kind) {
            .kw_struct => .@"struct",
            .kw_union => .@"union",
            else => .class,
        };
        try classes.define(p, c.?, a);
        return p.expect(.semi);
    }
    const start = p.pos;
    const s = try decls.specifiers(p, false);
    const ty = if (s.ty == types.no_type) Type.basic(.void) else s.ty;
    const d = try decls.declarator(p, ty, .named);
    const is_function = u.types.kind(d.ty) == .func;
    const own = d.name.decl != none and u.decl(d.name.decl).kind == .template;
    // `template <> A<int>::A(int) : ...`
    const constructs = s.no_type and d.name.decl != none and u.decl(d.name.decl).kind == .class;
    if (is_function and (own or constructs or d.name.set != none)) {
        const f = try functionOfTemplate(p, &d, d.ty) orelse return p.failAt(d.loc, "no template '{s}' makes this function", d.name.sym);
        if (u.decl(f).from != none) if (u.instance(u.decl(f).from, u.decl(f).args)) |i| {
            u.instances.at(i).state = .explicit;
        };
        const x = u.funcOf(f);
        if (x.body != none) return p.failAt(d.loc, "'{s}' was used before this specialization", d.name.sym);
        x.sees = u.decls.len;
        x.body_tokens = .{};
        x.init_tokens = .{};
        x.deleted = false;
        x.defaulted = false;
        const flags = &u.decl(f).flags;
        flags.defined = false;
        // It is a function like any other: inline only if it says so, here or before.
        flags.@"inline" = (flags.specialized and flags.@"inline") or s.flags.@"inline" or s.flags.constexpr;
        flags.constexpr = s.flags.constexpr;
        flags.specialized = true;
        try decls.adoptParameters(p, f, d.func.?, false);
        var a: decls.Attributes = .{};
        try decls.attributes(p, &a);
        if (!try decls.functionEnd(p, f)) try p.expect(.semi);
        return;
    }
    if (!is_function and own and d.name.args != none) {
        const t = d.name.decl;
        const args = try normalize(p, t, d.name.args, d.loc) orelse return p.failAt(d.loc, "these arguments do not fit the template '{s}'", d.name.sym);
        if (u.instance(t, args) != null) return p.failAt(d.loc, "'{s}' was used before this specialization", d.name.sym);
        p.detached = t;
        const v = try decls.declareVariable(p, &s, d);
        u.decl(v).args = args;
        _ = try u.addInstance(t, args, v, d.loc, .explicit);
        p.access = .now;
        try decls.initializer(p, v);
        return p.expect(.semi);
    }
    // A member of an instance: `template <> int A<int>::n = 3;`
    if (is_function and d.name.decl != none and u.decl(d.name.decl).kind == .function) {
        const x = u.funcOf(d.name.decl);
        if (x.body != none) return p.failAt(d.loc, "'{s}' was used before this specialization", d.name.sym);
        // What the template says is not used.
        x.sees = u.decls.len;
        x.body_tokens = .{};
        x.init_tokens = .{};
        x.defaulted = false;
        x.deleted = false;
        const flags = &u.decl(d.name.decl).flags;
        flags.defined = false;
        if (!flags.specialized) flags.@"inline" = false;
        flags.specialized = true;
    } else if (!is_function and d.name.decl != none and u.decl(d.name.decl).kind == .variable) u.decl(d.name.decl).flags.specialized = true;
    p.pos = start;
    return decls.simpleDeclaration(p, false);
}

test "bound constants are told from variables" {
    // Declared variables leave `a` empty.
    const d: unit.Decl = .{ .kind = .variable };
    try std.testing.expect(d.a != bound_value);
}
