//! @zpm/cxx: which of two constraints says more, [temp.constr.order].
//!
//! `requires A<T> && B<T>` is better than `requires A<T>` when both hold. Constraints are taken
//! apart into atoms: concepts are replaced by what they say, `&&` and `||` stay. Two atoms are the
//! same when they stand at the same tokens of the same concept with arguments that are spelled alike; so an
//! expression that is only spelled alike in two templates is not. Parameters of the two templates
//! are the same when they have the same place.
//!
//! P is at least as constrained as Q when Q follows from P with the atoms as truth values: without
//! negation that is the rule of the standard with its normal forms.

const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const template = @import("template.sig");
const traits = @import("traits.sig");
const mangle = @import("mangle.sig");

const none = base.none;
const Error = base.Error;
const Parser = parser.Parser;
const Range = unit.Range;

const Form = struct {
    kind: enum { atom, both, either },
    /// Of an atom: its first token and the arguments of the concept it is in, or none.
    a: u32,
    b: u32,
};

const Forms = struct {
    u: *unit.Unit,
    items: [2000]Form = undefined,
    len: u32 = 0,
    depth: u32 = 0,
    steps: u32 = 0,

    fn add(f: *Forms, x: Form) Error!u32 {
        if (f.len == f.items.len) return error.NoSpace;
        f.items[f.len] = x;
        f.len += 1;
        return f.len - 1;
    }
    fn and_(f: *Forms, a: u32, b: u32) Error!u32 {
        if (a == none) return b;
        return f.add(.{ .kind = .both, .a = a, .b = b });
    }
};

/// Of two templates whose constraints both hold: above 0 if `a` is better, below if `b` is.
pub fn compareTemplates(p: *Parser, a: u32, b: u32) Error!i8 {
    var f: Forms = .{ .u = p.u };
    const x = try ofTemplate(p, &f, a);
    const y = try ofTemplate(p, &f, b);
    return compare(&f, x, y);
}

/// The same for two functions that are no templates themselves.
pub fn compareFunctions(p: *Parser, a: u32, b: u32) Error!i8 {
    const u = p.u;
    const r = u.funcOf(a).requires_tokens;
    const s = u.funcOf(b).requires_tokens;
    if (r.empty() and s.empty()) return 0;
    var f: Forms = .{ .u = u };
    const x = if (r.empty()) none else try inScope(p, &f, r, u.decl(a).inner, none, 0);
    const y = if (s.empty()) none else try inScope(p, &f, s, u.decl(b).inner, none, 0);
    return compare(&f, x, y);
}

fn compare(f: *Forms, x: u32, y: u32) i8 {
    if (x == none or y == none) return if (x == y) 0 else if (y == none) 1 else -1;
    const forth = follows(f, x, y);
    f.steps = 0;
    const back = follows(f, y, x);
    return if (forth == back) 0 else if (forth) 1 else -1;
}

/// All constraints of a template; none if it has none.
fn ofTemplate(p: *Parser, f: *Forms, t: u32) Error!u32 {
    const u = p.u;
    const x = u.templateOf(t).*;
    if (x.nparams == 0) return none;
    const scope = u.decl(u.template_params.at(x.params).decl).scope;
    const own = try template.identity(p, t);
    var all: u32 = none;
    for (0..x.nparams) |i| {
        const q = u.template_params.at(x.params + @as(u32, @intCast(i))).*;
        if (q.constraint.empty()) continue;
        const a = u.types.argsOf(own)[i];
        // `C... Ts` and `C auto n` are taken as a whole.
        const one = if (q.pack or q.kind != .type) try f.add(.{ .kind = .atom, .a = q.constraint.start, .b = none }) else try ofParameter(p, f, q.constraint, a, scope);
        all = try f.and_(all, one);
    }
    if (!x.requires.empty()) all = try f.and_(all, try inScope(p, f, x.requires, scope, none, 1));
    if (x.pattern != none and u.decl(x.pattern).kind == .function) {
        const r = u.funcOf(x.pattern).requires_tokens;
        if (!r.empty()) all = try f.and_(all, try inScope(p, f, r, u.decl(x.pattern).inner, none, 1));
    }
    return all;
}

/// `C<A> T`: what C<T, A> says.
fn ofParameter(p: *Parser, f: *Forms, r: Range, first: types.Arg, scope: u32) Error!u32 {
    const u = p.u;
    const saved = p.*;
    const mark = u.stack.len;
    defer {
        p.* = saved;
        u.stack.len = mark;
    }
    template.clean(p, scope);
    p.unbound = 1;
    p.pos = r.start;
    const whole: Form = .{ .kind = .atom, .a = r.start, .b = none };
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    const refused = u.log.refused;
    const n = p.name(.{}) catch |e| {
        if (e == error.NoSpace) return e;
        u.log.refused = refused;
        return f.add(whole);
    };
    const c = decls.conceptOf(p, &n);
    if (c == none) return f.add(whole);
    const more: []const types.Arg = if (n.args == none) &.{} else u.types.argsOf(n.args);
    var list: [template.max_params]types.Arg = undefined;
    if (more.len + 1 > list.len) return error.NoSpace;
    list[0] = first;
    @memcpy(list[1..][0..more.len], more);
    return try ofConcept(p, f, c, try u.types.list(list[0 .. more.len + 1]), n.loc) orelse f.add(whole);
}

/// What concept `c` says of the arguments; null when that cannot be said.
fn ofConcept(p: *Parser, f: *Forms, c: u32, written: types.Args, where: u32) Error!?u32 {
    const u = p.u;
    const refused = u.log.refused;
    const fits = template.normalize(p, c, written, where) catch |e| {
        if (e == error.NoSpace) return e;
        u.log.refused = refused;
        return null;
    };
    const args = fits orelse return null;
    const x = u.templateOf(c).*;
    if (u.types.argsOf(args).len != x.nparams) return null;
    if (f.depth >= 60) return null;
    f.depth += 1;
    defer f.depth -= 1;
    return try inScope(p, f, x.tokens, try template.bind(p, c, x.params, args), args, 1);
}

fn inScope(p: *Parser, f: *Forms, r: Range, scope: u32, args: types.Args, unbound: u32) Error!u32 {
    const u = p.u;
    const saved = p.*;
    const mark = u.stack.len;
    defer {
        p.* = saved;
        u.stack.len = mark;
    }
    template.clean(p, scope);
    p.unbound = unbound;
    p.pos = r.start;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    return either(p, f, r.end, args);
}

fn either(p: *Parser, f: *Forms, end: u32, args: types.Args) Error!u32 {
    var all = try both(p, f, end, args);
    while (p.pos < end and p.eat(.pipe_pipe)) all = try f.add(.{ .kind = .either, .a = all, .b = try both(p, f, end, args) });
    return all;
}

fn both(p: *Parser, f: *Forms, end: u32, args: types.Args) Error!u32 {
    var all: u32 = none;
    while (true) {
        const last = try traits.atomEnd(p, end);
        all = try f.and_(all, try atom(p, f, last, args));
        p.pos = last;
        if (p.pos >= end or !p.eat(.amp_amp)) return all;
    }
}

fn atom(p: *Parser, f: *Forms, end: u32, args: types.Args) Error!u32 {
    const u = p.u;
    const start = p.pos;
    if (p.at(.l_paren)) {
        try p.skipBalanced();
        const whole = p.pos == end and !traits.isFold(p, start + 1, end - 1);
        p.pos = start;
        if (whole) {
            p.next();
            return either(p, f, end - 1, args);
        }
    }
    const itself: Form = .{ .kind = .atom, .a = start, .b = args };
    if (!p.at(.ident) and !p.at(.colon_colon)) return f.add(itself);
    const refused = u.log.refused;
    const n = p.name(.{}) catch |e| {
        if (e == error.NoSpace) return e;
        u.log.refused = refused;
        return f.add(itself);
    };
    const c = decls.conceptOf(p, &n);
    if (p.pos != end or c == none or n.args == none) return f.add(itself);
    return try ofConcept(p, f, c, n.args, n.loc) orelse f.add(itself);
}

const Known = struct { items: [500]u32 = undefined, len: usize = 0 };

/// Whether `q` is true whenever `x` is.
fn follows(f: *Forms, x: u32, q: u32) bool {
    var k: Known = .{};
    k.items[0] = x;
    k.len = 1;
    return fromKnown(f, k, q);
}

/// What takes too long is not said to follow: then neither is better.
fn fromKnown(f: *Forms, known: Known, q: u32) bool {
    f.steps += 1;
    if (f.steps > 20_000) return false;
    var k = known;
    var i: usize = 0;
    while (i < k.len) {
        const x = f.items[k.items[i]];
        switch (x.kind) {
            .atom => i += 1,
            .both => {
                if (k.len == k.items.len) return false;
                k.items[i] = x.a;
                k.items[k.len] = x.b;
                k.len += 1;
            },
            .either => {
                k.items[i] = x.a;
                if (!fromKnown(f, k, q)) return false;
                k.items[i] = x.b;
            },
        }
    }
    return holds(f, &k, q);
}

/// Whether `q` follows from the atoms `k`.
fn holds(f: *Forms, k: *const Known, q: u32) bool {
    f.steps += 1;
    if (f.steps > 20_000) return false;
    const y = f.items[q];
    switch (y.kind) {
        .both => return holds(f, k, y.a) and holds(f, k, y.b),
        .either => return holds(f, k, y.a) or holds(f, k, y.b),
        .atom => {
            for (k.items[0..k.len]) |i| {
                const x = f.items[i];
                if (x.a == y.a and x.b == y.b) return true;
            }
            // Arguments with expressions in them are never one list: then the spelling decides.
            for (k.items[0..k.len]) |i| {
                const x = &f.items[i];
                if (x.a != y.a or !mangle.sameArguments(f.u, x.b, y.b)) continue;
                // So that it is found at once the next time.
                x.b = y.b;
                return true;
            }
            return false;
        },
    }
}
