//! @zpm/cxx: constraints as they are written: for the names of constrained functions, which spell
//! them (mangle.sig), and to tell whether two declarations of a template say the same,
//! [temp.over.link].
//!
//! A constraint is not a part of what an instance is made from: names have it with the parameters of
//! all templates around, also of classes whose arguments are known. So it is read once more in a
//! scope where they are parameters again. What is in a class of an instance keeps its known type.

const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const template = @import("template.sig");
const traits = @import("traits.sig");
const mangle = @import("mangle.sig");

const none = base.none;
const Error = base.Error;
const Parser = parser.Parser;
const Unit = unit.Unit;
const Type = types.Type;
const Range = unit.Range;

/// Headers around each other that are looked at.
const max_around = 32;

// ---- reading ----

/// Reads at `r` in `scope` as with nothing known. The parser is the caller's to put back.
fn begin(p: *Parser, scope: u32, start: u32) void {
    template.clean(p, scope);
    p.unbound = 1;
    p.unevaluated = 1;
    p.spelled = true;
    p.pos = start;
}

fn quietly(p: *Parser, r: Range, scope: u32, comptime T: type, comptime f: fn (*Parser, u32) Error!T) Error!?T {
    const u = p.u;
    const saved = p.*;
    const mark = u.stack.len;
    const refused = u.log.refused;
    u.log.quiet += 1;
    defer {
        u.log.quiet -= 1;
        u.log.refused = refused;
        p.* = saved;
        u.stack.len = mark;
    }
    if (r.empty() or scope == none or p.depth >= Parser.max_depth) return null;
    begin(p, scope, r.start);
    const x = f(p, r.end) catch |e| return if (e == error.NoSpace) e else null;
    return if (p.pos == r.end) x else null;
}

/// The tree of the constraint in `r`, or null when it is not understood.
fn constraint(p: *Parser, r: Range, scope: u32) Error!?u32 {
    return quietly(p, r, scope, u32, either);
}

const Concept = struct { decl: u32, args: types.Args };

/// `C` or `C<A>` in front of a parameter.
fn conceptIn(p: *Parser, r: Range, scope: u32) Error!?Concept {
    return quietly(p, r, scope, Concept, concept);
}
fn concept(p: *Parser, _: u32) Error!Concept {
    const n = try p.name(.{});
    const c = decls.conceptOf(p, &n);
    if (c == none) return p.failAt(n.loc, "'{s}' is no concept", n.sym);
    return .{ .decl = c, .args = n.args };
}

fn either(p: *Parser, end: u32) Error!u32 {
    var l = try both(p, end);
    while (p.pos < end) {
        const where = p.loc();
        try p.expect(.pipe_pipe);
        const r = try both(p, end);
        l = try p.over(.binary, where, &.{ l, r }, .{ .op = .binary, .sub = @backingInt(lex.Kind.pipe_pipe), .a = l, .b = r });
    }
    return l;
}

fn both(p: *Parser, end: u32) Error!u32 {
    var l: u32 = none;
    while (true) {
        const where = p.loc();
        const last = try traits.atomEnd(p, end);
        const r = try atom(p, last);
        if (p.pos != last) return p.fail("this constraint is not understood");
        l = if (l == none) r else try p.over(.binary, where, &.{ l, r }, .{ .op = .binary, .sub = @backingInt(lex.Kind.amp_amp), .a = l, .b = r });
        if (p.pos >= end or !p.eat(.amp_amp)) return l;
    }
}

fn atom(p: *Parser, end: u32) Error!u32 {
    const start = p.pos;
    const where = p.loc();
    if (p.at(.l_paren)) {
        try p.skipBalanced();
        const whole = p.pos == end and !traits.isFold(p, start + 1, end - 1);
        p.pos = start;
        if (whole) {
            p.next();
            const e = try either(p, end - 1);
            try p.expect(.r_paren);
            return p.over(.paren, where, &.{e}, .{ .op = .paren, .a = e });
        }
    }
    if (p.at(.ident) or p.at(.colon_colon)) {
        // `requires C<T> (auto x)`: what stands behind it is no call.
        const n = try p.name(.{});
        if (p.pos == end) return exprs.nameTree(p, &n, false);
        p.pos = start;
    }
    return exprs.readBinary(p, exprs.above_and);
}

/// At `requires` of an expression: a tree with all its requirements. `a`: the parameters, `flags.alt` when
/// there are brackets for them; `b`: four words for every requirement: Requirement, the tree or raw
/// type, and the concept behind `->` with its arguments.
pub fn requiresTree(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    p.next();
    const saved = .{ p.scope, p.greater_closes };
    const mark = u.stack.len;
    defer {
        p.scope = saved[0];
        p.greater_closes = saved[1];
        u.stack.len = mark;
    }
    p.greater_closes = false;
    p.scope = try u.newScope(.block, p.scope, none);
    var params: u32 = none;
    const brackets = p.at(.l_paren);
    if (brackets) {
        p.scope = try decls.parameters(p);
        const first = u.stack.len;
        var d = u.scope(p.scope).first;
        while (d != none) : (d = u.decl(d).sibling) {
            // The name of a pack stands for others of them.
            if (u.decl(d).kind == .parameter and u.decl(d).b == none) _ = try u.stack.add(d);
        }
        params = try u.popList(first);
    }
    try p.expect(.l_brace);
    while (!p.eat(.r_brace)) {
        var q: [4]u32 = .{ 0, none, none, none };
        switch (p.kind()) {
            .eof => return p.fail("'}' is expected here"),
            .kw_typename => {
                p.next();
                const n = try p.name(.{ .want_type = true });
                const t = try decls.typeOfName(p, &n) orelse return p.failAt(n.loc, "'{s}' is no type", n.sym);
                q[0] = @as(u8, @bitCast(unit.Requirement{ .type = true }));
                q[1] = t.raw();
            },
            .kw_requires => {
                p.next();
                const start = p.pos;
                while (!p.at(.semi)) switch (p.kind()) {
                    .l_paren, .l_brace, .l_square => try p.skipBalanced(),
                    .eof => return p.fail("';' is expected here"),
                    else => p.next(),
                };
                const end = p.pos;
                p.pos = start;
                q[0] = @as(u8, @bitCast(unit.Requirement{ .nested = true }));
                q[1] = try either(p, end);
            },
            .l_brace => {
                p.next();
                q[1] = try exprs.assignmentOrComma(p);
                try p.expect(.r_brace);
                var r: unit.Requirement = .{ .no_throw = p.eat(.kw_noexcept) };
                if (p.eat(.arrow)) {
                    const c = try concept(p, 0);
                    r.result = true;
                    q[2] = c.decl;
                    q[3] = c.args;
                }
                q[0] = @as(u8, @bitCast(r));
            },
            else => q[1] = try exprs.assignmentOrComma(p),
        }
        try p.expect(.semi);
        _ = try u.stack.addAll(&q);
    }
    const l = try u.popList(mark);
    return p.make(.{ .op = .requires, .a = params, .b = l, .ty = .basic(.bool), .flags = .{ .dependent = true, .alt = brackets }, .loc = where });
}

// ---- scopes in which nothing is known ----

const Around = struct {
    items: [max_around]u32 = undefined,
    len: usize = 0,
    /// Those without parameters: `template <>`.
    empty: u32 = 0,
};

/// The headers around `scope` whose arguments are known, from inside out.
fn around(u: *const Unit, scope: u32) Error!Around {
    var a: Around = .{};
    var s = scope;
    while (s != none) : (s = u.scope(s).parent) {
        const x = u.scope(s);
        if (x.kind != .template) continue;
        if (x.first == none) {
            a.empty += @intFromBool(x.decl == none);
            continue;
        }
        if (x.decl == none or u.decl(x.decl).kind != .template or u.decl(x.first).kind == .template_param) continue;
        if (a.len == a.items.len) return error.NoSpace;
        a.items[a.len] = s;
        a.len += 1;
    }
    return a;
}

/// Below `scope`: one where the names of all known arguments are parameters.
fn open(p: *Parser, scope: u32, a: *const Around) Error!u32 {
    const u = p.u;
    var s = scope;
    var i = a.len;
    while (i > 0) {
        i -= 1;
        const known = u.scope(a.items[i]).*;
        const t = u.templateOf(known.decl).*;
        s = try u.newScope(.template, s, none);
        var d = known.first;
        var k: u32 = 0;
        while (d != none and k < t.nparams) : (k += 1) {
            const x = u.decl(d).*;
            d = x.sibling;
            const q = u.decl(u.template_params.at(t.params + k).decl).*;
            _ = try u.declare(.{ .kind = .template_param, .name = x.name, .loc = x.loc, .scope = s, .ty = q.ty, .x = q.x });
        }
    }
    return s;
}

/// Whether one of the names in `r` is that of a known argument.
fn namesOne(u: *const Unit, r: Range, a: *const Around) bool {
    for (r.start..r.end) |i| {
        const t = &u.tokens[i];
        if (t.kind != .ident) continue;
        if (i > r.start) switch (u.tokens[i - 1].kind) {
            .dot, .arrow, .colon_colon => continue,
            else => {},
        };
        for (a.items[0..a.len]) |s| if (u.named(s, t.sym) != none) return true;
    }
    return false;
}

/// Whether a constraint in `r`, seen from `scope`, is about parameters of a template around: a friend with one is
/// another function for every instance, [temp.friend].
pub fn isAround(u: *const Unit, r: Range, scope: u32) bool {
    if (r.empty()) return false;
    const a = around(u, scope) catch return true;
    return namesOne(u, r, &a);
}

/// The token in `r` that names parameter `d`.
fn tokenOf(u: *const Unit, d: *const unit.Decl, r: Range) ?u32 {
    for (r.start..r.end) |i| {
        const t = &u.tokens[i];
        if (t.kind == .ident and t.loc == d.loc and t.sym == d.name) return @intCast(i);
    }
    return null;
}

/// The tokens of the parameter whose name is token `i`, without the name.
fn typeBefore(u: *const Unit, i: u32) Range {
    var k = i;
    var depth: u32 = 0;
    while (k > 0) : (k -= 1) switch (u.tokens[k - 1].kind) {
        .greater, .r_paren, .r_square => depth += 1,
        .greater_greater => depth += 2,
        .less, .l_paren, .l_square => {
            if (depth == 0) break;
            depth -= 1;
        },
        .comma => if (depth == 0) break,
        .semi, .l_brace, .r_brace, .eof => break,
        else => {},
    };
    return .{ .start = k, .end = i };
}

/// Below `scope` the parameters of `f`, for what stands behind them. Those whose type names something that
/// was known have a type nobody knows. They are declared in `r`.
fn withParameters(p: *Parser, f: u32, scope: u32, a: *const Around, r: Range) Error!u32 {
    const u = p.u;
    // Its own scope again: names count the lists of parameters from here.
    const s = try u.newScope(.params, scope, f);
    for (0..u.paramsOf(f).len) |i| {
        const x = u.decl(u.paramsOf(f)[i]).*;
        if (x.name == none) continue;
        var ty = x.ty;
        if (a.len != 0 and !u.types.isDependent(ty)) if (tokenOf(u, &x, r)) |t| if (namesOne(u, typeBefore(u, t), a)) {
            ty = try u.types.withCv(.basic(.dependent), ty.is_const, ty.is_volatile);
        };
        _ = try u.declare(.{ .kind = .parameter, .name = x.name, .loc = x.loc, .scope = s, .ty = ty, .a = x.a, .flags = .{ .pack = x.flags.pack } });
    }
    // `Ts... xs` of an instance: one name for several.
    var d = u.scope(u.decl(f).inner).first;
    while (d != none) {
        const x = u.decl(d).*;
        d = x.sibling;
        if (x.kind != .parameter or !x.flags.pack or x.b == none) continue;
        const xs = u.list(x.b);
        const first = if (xs.len == 0) 0 else u.decl(xs[0]).a;
        _ = try u.declare(.{ .kind = .parameter, .name = x.name, .loc = x.loc, .scope = s, .ty = .basic(.dependent), .a = first, .flags = .{ .pack = true } });
    }
    return s;
}

// ---- what names of functions need ----

/// Before names are written: the constraints of all functions that are in use are read.
pub fn prepare(p: *Parser) Error!void {
    const u = p.u;
    var d: u32 = 0;
    while (d < u.decls.len) : (d += 1) {
        const x = u.decl(d);
        if (x.kind != .function or x.flags.invalid or !(x.flags.wanted or u.funcOf(d).body != none)) continue;
        try ofFunction(p, d);
    }
    try closures(p);
}

fn ofFunction(p: *Parser, d: u32) Error!void {
    const u = p.u;
    const f = u.funcOf(d);
    const x = u.decl(d);
    if (f.says != none) return;
    if (x.from == none or x.args == none or u.decl(x.from).kind != .template) {
        if (!f.requires_tokens.empty()) f.says = try saysOf(p, null, d);
        return;
    }
    for (0..u.types.argsOf(x.args).len) |i| try ofArgument(p, u.types.argsOf(x.args)[i]);
    try ofTemplate(p, x.from);
    f.says = u.templateOf(x.from).says;
}

/// A template as an argument is compared with the parameter: its header has to be known.
fn ofArgument(p: *Parser, a: types.Arg) Error!void {
    const u = p.u;
    switch (a.kind) {
        .template => {
            if (u.decl(a.x).kind != .template) return;
            const t = u.templateOf(a.x);
            if (t.nparams == 0) return;
            const scope = u.decl(u.template_params.at(t.params).decl).scope;
            try ofHeader(p, t.params, t.nparams, scope);
            if (t.requires.empty() or t.says != none) return;
            const e = try constraint(p, t.requires, scope) orelse none;
            t.says = try u.says.add(.{ .header = e, .failed = e == none });
        },
        .pack => for (0..u.types.argsOf(a.x).len) |i| try ofArgument(p, u.types.argsOf(a.x)[i]),
        else => {},
    }
}

fn ofTemplate(p: *Parser, t: u32) Error!void {
    const u = p.u;
    const x = u.templateOf(t);
    if (x.says != none or x.pattern == none or x.guides != none or u.decl(x.pattern).kind != .function) return;
    x.says = try saysOf(p, t, x.pattern);
}

/// The concepts of the parameters from `params` on, and those of the headers inside of them.
fn ofHeader(p: *Parser, params: u32, n: u32, scope: u32) Error!void {
    const u = p.u;
    for (0..n) |i| {
        const q = u.template_params.at(params + @as(u32, @intCast(i)));
        if (!q.constraint.empty() and q.concept == none) if (try conceptIn(p, q.constraint, scope)) |c| {
            q.with = c.args;
            q.concept = c.decl;
        };
        if (q.kind != .template or q.ninner == 0) continue;
        const inside = u.decl(u.template_params.at(q.inner).decl).scope;
        try ofHeader(p, q.inner, q.ninner, inside);
        if (!q.inner_requires.empty() and q.inner_says == none) q.inner_says = try constraint(p, q.inner_requires, inside) orelse none;
    }
}

/// Reads what is said of function `f`, or of template `t` whose pattern it is.
fn saysOf(p: *Parser, t: ?u32, f: u32) Error!u32 {
    const u = p.u;
    const r = u.funcOf(f).requires_tokens;
    const inner = u.decl(f).inner;
    var s: unit.Says = .{};
    if (inner == none) return u.says.add(.{ .failed = true });
    const a = try around(u, inner);
    s.empty = a.empty;
    s.around = !r.empty() and namesOne(u, r, &a);
    const text: Range = if (t) |i| u.templateOf(i).tokens else .{ .start = r.start -| 5000, .end = r.start };
    const scope = try withParameters(p, f, try open(p, inner, &a), &a, text);
    if (!r.empty()) {
        s.function = try constraint(p, r, scope) orelse none;
        s.failed = s.function == none;
    }
    if (t) |i| {
        const x = u.templateOf(i).*;
        // A parameter for `auto` can have a concept that names parameters of the function.
        try ofHeader(p, x.params, x.nparams, scope);
        for (0..x.nparams) |k| {
            const q = u.template_params.at(x.params + @as(u32, @intCast(k)));
            s.around = s.around or namesOne(u, q.constraint, &a);
        }
        if (!x.requires.empty()) {
            s.header = try constraint(p, x.requires, scope) orelse none;
            s.failed = s.failed or s.header == none;
            s.around = s.around or namesOne(u, x.requires, &a);
        }
        if (autoOf(u, x.tokens, f)) |at| if (try conceptIn(p, template.conceptBefore(p, x.tokens.start, at), scope)) |c| {
            s.result = c.decl;
            s.result_args = c.args;
        };
        s.failed = s.failed or !mangle.hasNames(u, i, &s);
    } else s.failed = s.failed or !mangle.hasNames(u, none, &s);
    return u.says.add(s);
}

/// The `auto` or `decltype(auto)` that is the result of function `f`, declared in `r`.
fn autoOf(u: *const Unit, r: Range, f: u32) ?u32 {
    const name = u.decl(f).loc;
    var i = r.start;
    var found: ?u32 = null;
    while (i < r.end) : (i += 1) {
        const t = &u.tokens[i];
        if (t.loc == name) break;
        if (isAuto(u, i)) found = i;
    }
    // `auto f(...) -> C auto`
    var depth: u32 = 0;
    while (i < r.end) : (i += 1) switch (u.tokens[i].kind) {
        .l_paren, .l_square => depth += 1,
        .r_paren, .r_square => depth -|= 1,
        .l_brace, .semi, .kw_requires => if (depth == 0) break,
        .arrow => if (depth == 0) {
            found = null;
            while (i < r.end) : (i += 1) switch (u.tokens[i].kind) {
                .l_brace, .semi, .kw_requires => return found,
                else => if (isAuto(u, i)) {
                    found = i;
                },
            };
            return found;
        },
        else => {},
    };
    return found;
}
fn isAuto(u: *const Unit, i: u32) bool {
    return switch (u.tokens[i].kind) {
        .kw_auto => i == 0 or u.tokens[i - 1].kind != .l_paren,
        .kw_decltype => i + 2 < u.tokens.len and u.tokens[i + 2].kind == .kw_auto,
        else => false,
    };
}

// ---- lambdas ----

/// Generic lambdas are numbered among those that are written alike up to their number: now that is known.
fn closures(p: *Parser) Error!void {
    const u = p.u;
    const all = u.classes.slice();
    for (all) |*x| {
        if (!x.lambda or !x.complete or x.call == none or u.decl(x.call).kind != .template) continue;
        try ofTemplate(p, x.call);
    }
    for (all) |*x| {
        if (!isGeneric(u, x)) continue;
        var n: u32 = 0;
        for (all) |*y| {
            if (x == y or y.outer_function != x.outer_function or !isGeneric(u, y) or y.number >= x.number) continue;
            if (parametersOf(u, x) == parametersOf(u, y) and mangle.sameHead(u, x.call, y.call)) n += 1;
        }
        x.at_index = n;
    }
    // Only now, as the old numbers say which was first. `at_index` has no more use.
    for (all) |*x| if (isGeneric(u, x)) {
        x.number = x.at_index;
    };
}
fn isGeneric(u: *const Unit, x: *const unit.Class) bool {
    return x.lambda and x.complete and x.call != none and u.decl(x.call).kind == .template;
}
fn parametersOf(u: *const Unit, x: *const unit.Class) u32 {
    return u.types.node(u.decl(u.templateOf(x.call).pattern).ty).b;
}

// ---- whether two say the same ----

/// Where a constraint stands: what is known there, and how many headers around do not count.
pub const Place = struct { range: Range, scope: u32, outer: u32 = 0 };

/// Whether two constraints are the same expression, whatever their parameters are called.
pub fn same(p: *Parser, a: Place, b: Place) Error!bool {
    if (a.range.empty() or b.range.empty()) return a.range.empty() and b.range.empty();
    const x = try constraint(p, a.range, a.scope) orelse return template.sameTokens(p, a.range, b.range);
    const y = try constraint(p, b.range, b.scope) orelse return false;
    return mangle.sameTrees(p.u, x, a.outer, y, b.outer) orelse template.sameTokens(p, a.range, b.range);
}

/// The same for what stands in front of a parameter.
pub fn sameConcept(p: *Parser, a: Place, b: Place) Error!bool {
    if (a.range.empty() or b.range.empty()) return a.range.empty() and b.range.empty();
    const x = try conceptIn(p, a.range, a.scope) orelse return template.sameTokens(p, a.range, b.range);
    const y = try conceptIn(p, b.range, b.scope) orelse return false;
    if (x.decl != y.decl) return false;
    if (x.args == y.args) return true;
    if (x.args == none or y.args == none) return false;
    return mangle.sameArgumentsIn(p.u, x.args, a.outer, y.args, b.outer);
}
