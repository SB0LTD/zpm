//! @zpm/cxx: the parser's state, its way through the tokens, and names: `a::b<c>::d`, operators,
//! template arguments. decl.sig, class.sig, expr.sig and stmt.sig have the rest of the grammar.
//!
//! C++ cannot be read without knowing what names mean, so names are looked up while reading.
//! Where two readings are possible the parser tries one with messages off (`Log.quiet`) from a
//! remembered token, and goes back if it does not fit.
//!
//! Templates are kept as ranges of tokens. An instantiation reads the tokens again in a scope
//! where the parameters are bound to the arguments; `limit` keeps names out that were declared
//! after the template. So a template's body is only checked when it is used. What is read with
//! unbound parameters is only a function template's signature and the argument lists of partial
//! specializations: their types are dependent types.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const pp = @import("pp.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lookup = @import("lookup.sig");
const access = @import("access.sig");
const site_ = @import("site.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const template = @import("template.sig");
const constant = @import("constant.sig");
const memory = @import("memory.sig");
const convert = @import("convert.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Kind = lex.Kind;
const Unit = unit.Unit;
const Type = types.Type;
const Tree = unit.Tree;

pub const Name = struct {
    pub const Special = enum { plain, destructor, operator, conversion, literal };

    loc: u32 = 0,
    /// The identifier, or a spelling like `operator+`, `~A`, `operator bool`. none: there is no name.
    sym: Sym = none,
    special: Special = .plain,
    op: Kind = .eof,
    array: bool = false,
    /// Of `operator T`, `~T`.
    ty: Type = types.no_type,
    /// Something with `::` stood before it; only `::`.
    qualified: bool = false,
    global: bool = false,
    /// The scope before `::`, or none; its type if it is a class or dependent.
    scope: u32 = none,
    qualifier: Type = types.no_type,
    /// What was found: one declaration, or a list of functions in `extra`. Both none: nothing.
    decl: u32 = none,
    set: u32 = none,
    ambiguous: bool = false,
    /// The class it was looked up in, or none (access.sig).
    naming: u32 = none,
    /// Its first token.
    start: u32 = 0,
    /// Written template arguments.
    args: types.Args = none,
    /// The type it names with its arguments, for class and alias templates and for dependent names after `typename`.
    as_type: Type = types.no_type,

    pub fn found(n: Name) bool {
        return n.decl != none or n.set != none;
    }
    pub fn dependent(n: Name, u: *const Unit) bool {
        return n.qualifier != types.no_type and n.scope == none and u.types.isDependent(n.qualifier);
    }
};

pub const no_limit = lookup.no_limit;

/// Where to come back to.
pub const Mark = struct { pos: u32, stack: u32, scope: u32, half: bool, pending: u32, written: u32 };

/// The tokens between `#pragma clang attribute push` and `pop`, and the text of `target("...")` for
/// the functions declared there. Templates are read again at the same place.
pub const Region = struct {
    start: u32,
    end: u32 = none,
    target: Sym,
    /// `NAME` of `#pragma clang attribute NAME.push`.
    name: Sym = none,
    kind: Kind_ = .attribute,

    /// `push`, `option`: of `#pragma GCC push_options` and `target`.
    pub const Kind_ = enum { attribute, push, option };
};

/// Whether an argument stands for any number of them: `T...` of a pack that is not known.
pub fn isExpansion(u: *const Unit, a: types.Arg) bool {
    return switch (a.kind) {
        .type => u.types.kind(a.ty) == .expansion,
        .expr => a.x != none and u.tree(a.x).op == .expansion,
        .template => a.lo == 2,
        else => false,
    };
}

pub const Parser = struct {
    u: *Unit,
    pos: u32 = 0,
    /// Where declarations go and names are looked up from.
    scope: u32 = Unit.global,
    limit: u32 = lookup.no_limit,
    /// What the declarator being read says about its variable behind a `*` or `^`.
    marks: decls.Marks = .{},
    /// kept.sig: the shape of the type that was read last, or none.
    written: u32 = none,
    /// `__strong` stands in the type that is being read.
    strong_said: bool = false,
    /// Bodies of functions are put aside in `late`: in an @implementation.
    aside: bool = false,
    /// In the block of a `@finally`, which cannot be left in the middle.
    finally: bool = false,
    /// What the list in braces that is read next makes, when that is known: number_table.sig.
    list_type: Type = types.no_type,
    /// `>` ends what is being read: directly inside template arguments.
    greater_closes: bool = false,
    /// What `decl.specifiers` reads next can only be a type: a dependent name needs no `typename` (C++20).
    only_type: bool = false,
    /// Reading a template's parameters, signature or argument pattern with nothing bound; how deep.
    unbound: u32 = 0,
    c_linkage: bool = false,
    /// The class whose members are read, the function whose body is.
    class: u32 = none,
    function: u32 = none,
    /// Type of `*this`, or no_type.
    this_type: Type = types.no_type,
    pack: Pack = .{},
    /// Inside sizeof, decltype, noexcept: the functions named there are not called.
    unevaluated: u32 = 0,
    /// The lambda whose body is being read, or none.
    lambda: u32 = none,
    /// Default arguments are being read for this call: site.sig.
    site: site_.Site = .{},
    /// #pragma vtordisp: ms_layout.sig.
    vtordisp: unit.Vtordisp = .{},
    /// #pragma pack: the alignment now, and those pushed.
    packing: u32 = 0,
    packing_stack: [32]u32 = undefined,
    packing_names: [32]Sym = undefined,
    packing_depth: u32 = 0,
    /// Lengths of arrays that are not constant: vla.sig. The variables that wait for `finish` there.
    lengths: @import("vla.sig").Mode = .refuse,
    length_list: [16]u32 = undefined,
    nlengths: u32 = 0,
    /// #pragma STDC FENV_ACCESS: pragmas.sig.
    exact_math: bool = false,
    /// #pragma clang attribute, on an x86: x86_vectors.sig.
    regions: [1000]Region = undefined,
    nregions: u32 = 0,
    /// Inside a template instantiation inside a template instantiation ...
    depth: u32 = 0,
    /// Classes being read whose members' bodies wait until the outermost is complete.
    open_classes: u32 = 0,
    /// The class the next class-specifier defines, whatever its name: set by template.sig.
    making: u32 = none,
    /// Loops and switches around the statement being read; what the innermost switch compares.
    loops: u32 = 0,
    switches: u32 = 0,
    /// Expressions with statements around the one being read.
    inside: u32 = 0,
    switch_type: Type = types.no_type,
    /// In the block of a handler; the first `return` of the function; a word of coroutines in what
    /// `if constexpr` leaves out.
    catching: bool = false,
    /// The scope around the innermost `try` whose block is being read.
    try_scope: u32 = none,
    returns: u32 = none,
    left_out: u32 = none,
    /// The function whose result was found by its first `return`, and what was declared.
    deduced: u32 = none,
    deduced_pattern: Type = types.no_type,
    /// The next function or variable declared is the instance of this template: nobody finds it by its name.
    detached: u32 = none,
    late: base.List(Late),
    /// constant.sig: the variables of the constexpr functions being run, what is in them, and how
    /// many there have been.
    locals: base.List(constant.Local),
    cells: base.List(constant.Cell),
    /// What `new` gave them.
    heap: base.List(memory.Memory),
    serial: u32 = 0,
    /// Static data gets what can be known now: numbers become pointers and back, which a constant
    /// expression does not allow.
    folding: bool = false,
    /// rules.sig: whether the object that is initialized may have values for the array without a length at
    /// its end, and the variable with those and the class of the object.
    tail: struct { wanted: bool = false, class: u32 = none, decl: u32 = none } = .{},
    /// convert.sig: the conversions of the candidates of the calls being resolved.
    convs: base.List(convert.Conv),
    /// The names read last, each at the place its first token says: what could be a type or an
    /// expression is read more than once, and what stands in its `<...>` would be read again for each.
    /// All of them are there from the beginning.
    names: base.List(Read),
    /// Trees are only written into names: concepts and requirements are not answered (written.sig).
    spelled: bool = false,
    /// access.sig: how `private` and `protected` are judged now; the declaration that asks besides those
    /// around `scope`; questions that wait for the declarator behind them; whether a conversion to a
    /// base that nobody may name is no error here.
    access: access.Mode = .now,
    who: u32 = none,
    pending: base.List(access.Question),
    open_bases: bool = false,

    const Read = struct {
        start: u32 = none,
        end: u32 = 0,
        how: How = .{},
        name: Name = .{ .loc = 0 },
        scope: u32 = none,
        limit: u32 = 0,
        unbound: u32 = 0,
        this_type: Type = types.no_type,
        /// Declarations when it had been read: nothing may have come since.
        decls: u32 = 0,
        before: Pack = .{},
        after: Pack = .{},
        /// It names no pack that is expanded outside of it.
        plain: bool = false,
        /// It names no function whose code is needed, or that was said.
        asks: bool = true,
    };

    pub const Pack = struct {
        /// Reading a pattern again: which element, or none.
        index: u32 = none,
        /// The length of a bound pack that was named without an index; none: there was none.
        seen: u32 = none,
        /// Two packs of different lengths in one pattern.
        differ: bool = false,
        /// Bound packs exist in the scopes around.
        bound: u32 = 0,
        /// Only the packs are looked for; what is read is thrown away.
        counting: bool = false,
        /// The element meant is itself an expansion, of a pack that is not known yet: what is made
        /// of it is one too.
        again: bool = false,
    };

    /// Something of a class that is read when the class is complete.
    pub const Late = struct {
        kind: enum { body, noexcept_spec },
        decl: u32,
    };

    pub const max_depth = 400;

    pub fn init(a: *base.Arena, u: *Unit) Error!Parser {
        // More with a larger unit.
        const n: usize = @max(1_000_000, u.decls.items.len);
        const p: Parser = .{ .u = u, .late = try .init(a, n / 20), .locals = try .init(a, n / 10), .cells = try .full(a, n / 10 * 3), .heap = try .init(a, n / 50), .convs = try .init(a, n / 10), .pending = try .init(a, n / 500), .names = try .init(a, 64) };
        for (p.names.items) |*x| x.* = .{};
        return p;
    }

    // ---- tokens ----

    pub fn token(p: *const Parser) pp.Token {
        return p.u.tokens[p.pos];
    }
    pub fn kind(p: *const Parser) Kind {
        return p.u.tokens[p.pos].kind;
    }
    pub fn peek(p: *const Parser, n: u32) Kind {
        const i = p.pos + n;
        return if (i < p.u.tokens.len) p.u.tokens[i].kind else .eof;
    }
    pub fn loc(p: *const Parser) u32 {
        return p.u.tokens[p.pos].loc;
    }
    pub fn next(p: *Parser) void {
        if (p.pos + 1 < p.u.tokens.len) p.pos += 1;
    }
    pub fn at(p: *const Parser, k: Kind) bool {
        return p.kind() == k;
    }
    pub fn eat(p: *Parser, k: Kind) bool {
        if (p.kind() != k) return false;
        p.next();
        return true;
    }
    pub fn fail(p: *const Parser, message: []const u8) error{Invalid} {
        const t = p.token();
        return p.u.fail(t.loc, message, if (t.sym != none) t.sym else none);
    }
    pub fn failAt(p: *const Parser, where: u32, message: []const u8, arg: Sym) error{Invalid} {
        return p.u.fail(where, message, arg);
    }
    pub fn unsupported(p: *const Parser, what: []const u8) error{Invalid} {
        return p.u.fail(p.loc(), what, none);
    }
    pub fn expect(p: *Parser, k: Kind) Error!void {
        if (p.eat(k)) return;
        return p.fail(switch (k) {
            .l_paren => "'(' is expected here",
            .r_paren => "')' is expected here",
            .l_brace => "'{' is expected here",
            .r_brace => "'}' is expected here",
            .l_square => "'[' is expected here",
            .r_square => "']' is expected here",
            .semi => "';' is expected here",
            .colon => "':' is expected here",
            .comma => "',' is expected here",
            .less => "'<' is expected here",
            .greater => "'>' is expected here",
            .equal => "'=' is expected here",
            .kw_while => "'while' is expected here",
            else => "something else is expected here",
        });
    }
    /// `>>` that is a shift: two tokens side by side.
    pub fn atShift(p: *const Parser) bool {
        return p.kind() == .greater and p.token().flags.glued and p.peek(1) == .greater;
    }

    pub fn mark(p: *const Parser) Mark {
        return .{ .pos = p.pos, .stack = p.u.stack.len, .scope = p.scope, .half = p.greater_closes, .pending = p.pending.len, .written = p.written };
    }
    pub fn back(p: *Parser, m: Mark) void {
        p.pos = m.pos;
        p.u.stack.len = m.stack;
        p.scope = m.scope;
        p.greater_closes = m.half;
        p.written = m.written;
        p.pending.len = @min(p.pending.len, m.pending);
    }

    /// Steps over a bracket and everything up to the one that closes it.
    pub fn skipBalanced(p: *Parser) Error!void {
        const start = p.loc();
        var depth: u32 = 0;
        while (true) {
            switch (p.kind()) {
                .l_paren, .l_brace, .l_square => depth += 1,
                .r_paren, .r_brace, .r_square => {
                    if (depth == 0) return p.fail("this bracket closes nothing");
                    depth -= 1;
                },
                .eof => return p.failAt(start, "this bracket is not closed", none),
                else => {},
            }
            p.next();
            if (depth == 0) return;
        }
    }

    /// Steps over `< ... >` without knowing what is inside; brackets are skipped whole. False when
    /// it does not end before the statement does.
    pub fn skipAngles(p: *Parser) Error!bool {
        var depth: u32 = 0;
        while (true) switch (p.kind()) {
            .less => {
                depth += 1;
                p.next();
            },
            .greater => {
                depth -= 1;
                p.next();
                if (depth == 0) return true;
            },
            .l_paren, .l_brace, .l_square => try p.skipBalanced(),
            .semi, .r_paren, .r_brace, .r_square, .eof => return false,
            else => p.next(),
        };
    }

    /// Steps over an expression up to a `,`, `;` or closing bracket outside of brackets.
    pub fn skipInitializer(p: *Parser) Error!unit.Range {
        const start = p.pos;
        while (true) switch (p.kind()) {
            .l_paren, .l_brace, .l_square => try p.skipBalanced(),
            .comma => {
                // A comma inside template arguments, `= is_same<A, B>::value`: only what reads as
                // a declarator or parameter ends the initializer.
                break;
            },
            .less => {
                const m = p.mark();
                const before = p.pos > start and p.u.tokens[p.pos - 1].kind == .ident;
                if (before and p.isTemplateName(p.pos - 1)) {
                    if (try p.skipAngles()) continue;
                    p.back(m);
                }
                p.next();
            },
            .semi, .r_paren, .r_brace, .r_square, .eof => break,
            .greater => if (p.greater_closes) break else p.next(),
            else => p.next(),
        };
        return .{ .start = start, .end = p.pos };
    }

    /// Whether the identifier at token `i` names a template, as far as a look around tells: found
    /// from here, or a member after `::` or `template`.
    fn isTemplateName(p: *Parser, i: u32) bool {
        const t = p.u.tokens[i];
        if (i > 0) {
            const k = p.u.tokens[i - 1].kind;
            if (k == .kw_template or k == .colon_colon) return true;
        }
        const f = lookup.unqualified(p.u, p.scope, t.sym, p.limit, .any) catch return false;
        defer p.u.stack.len = f.mark;
        for (f.items(p.u)) |d| {
            const x = p.u.decl(d);
            if (x.kind == .template or (x.kind == .class and x.from != none)) return true;
            if (x.kind == .template_param and p.u.template_params.at(x.x).kind == .template) return true;
        }
        return false;
    }

    // ---- trees ----

    pub fn make(p: *Parser, t: Tree) Error!u32 {
        return p.u.trees.add(t);
    }
    pub fn isDependentTree(p: *const Parser, t: u32) bool {
        return t != none and p.u.tree(t).flags.dependent;
    }
    pub fn isOpen(p: *const Parser, t: u32) bool {
        return t != none and p.u.tree(t).flags.open_pack;
    }
    /// An expression of `op` over other expressions: it depends on what they depend on.
    pub fn over(p: *Parser, op: unit.Op, where: u32, kids: []const u32, t: Tree) Error!u32 {
        var x = t;
        x.op = op;
        x.loc = where;
        for (kids) |k| {
            x.flags.dependent = x.flags.dependent or p.isDependentTree(k);
            x.flags.open_pack = x.flags.open_pack or p.isOpen(k);
        }
        if (x.ty != types.no_type) {
            x.flags.dependent = x.flags.dependent or p.u.types.isDependent(x.ty);
            x.flags.open_pack = x.flags.open_pack or p.u.types.node(x.ty).open_pack;
        }
        return p.make(x);
    }
    /// The placeholder for an element of a pack that is only counted now.
    pub fn placeholder(p: *Parser, where: u32) Error!u32 {
        return p.make(.{ .op = .nothing, .ty = .basic(.dependent), .flags = .{ .dependent = true }, .loc = where });
    }

    /// Whether what is read belongs to the instance of a template: scopes of that kind stand only
    /// around instances once their parameters are bound.
    pub fn isInstance(p: *const Parser) bool {
        var s = p.scope;
        while (s != none) : (s = p.u.scope(s).parent) if (p.u.scope(s).kind == .template) return true;
        return false;
    }

    /// Goes to a scope that has nothing to do with where the parser is: what is seen from there
    /// depends on the templates around it. The caller has kept a copy of the parser.
    pub fn enterScope(p: *Parser, scope: u32) void {
        p.scope = scope;
        p.limit = lookup.no_limit;
        p.pack = .{};
        p.greater_closes = false;
        p.access = .now;
        p.who = none;
        p.open_bases = false;
        p.spelled = false;
        var s = scope;
        while (s != none) : (s = p.u.scope(s).parent) {
            const x = p.u.scope(s);
            if (x.kind != .template) continue;
            p.pack.bound = 1;
            // The innermost is the newest: it has seen the most.
            if (p.limit == lookup.no_limit and x.decl != none) p.limit = p.u.templateOf(x.decl).seen_until;
        }
    }

    // ---- packs ----

    /// A bound pack of `len` elements was named: which element is meant now, or null when it is
    /// only being counted.
    pub fn packElement(p: *Parser, len: u32) ?u32 {
        p.u.pack_uses += 1;
        if (p.pack.index != none) return if (p.pack.index < len) p.pack.index else null;
        if (p.pack.seen != none and p.pack.seen != len) p.pack.differ = true;
        p.pack.seen = len;
        return null;
    }

    /// Element `a` of a bound pack; the pattern when it is an expansion.
    pub fn elementOf(p: *Parser, a: types.Arg) types.Arg {
        const u = p.u;
        if (!isExpansion(u, a)) return a;
        p.pack.again = true;
        u.pack_uses += 1;
        return switch (a.kind) {
            .type => .{ .kind = .type, .ty = u.types.node(a.ty).a },
            .expr => .{ .kind = .expr, .x = u.tree(a.x).a, .ty = a.ty, .lo = 1 },
            else => .{ .kind = .template, .x = a.x, .lo = 1 },
        };
    }

    /// Reads one element of a list with `item(context, p)`, which pushes its results on `Unit.stack`
    /// itself. When `...` follows and the element names bound packs, it is read again for each
    /// of their elements. `open(context, p, from)` is called instead when the packs are unbound.
    pub fn element(p: *Parser, context: anytype, comptime item: anytype, comptime open: anytype) Error!void {
        const m = p.mark();
        if (p.pack.bound == 0) {
            try item(context, p);
            if (p.eat(.ellipsis)) try open(context, p, m.stack);
            return;
        }
        // Nothing is expanded in the rest of the list: the usual case.
        if (!p.dotsAhead()) return item(context, p);
        const outer = p.pack;
        const uses = p.u.pack_uses;
        // Quiet: an element of a pack that does not exist can make nonsense of the text.
        p.pack.counting = true;
        p.u.log.quiet += 1;
        const first = item(context, p);
        p.u.log.quiet -= 1;
        var good = true;
        if (first) |_| {
            if (!p.at(.ellipsis)) {
                // Again, as what was read quietly has not asked for the functions it needs.
                p.back(m);
                p.pack = outer;
                return item(context, p);
            }
        } else |e| {
            if (e == error.NoSpace) return e;
            good = false;
        }
        // Count, then read once for each.
        p.back(m);
        p.pack = .{ .bound = outer.bound, .counting = true };
        p.u.log.quiet += 1;
        const counting = item(context, p);
        p.u.log.quiet -= 1;
        if (counting) |_| {} else |e| if (e == error.NoSpace) return e;
        const n = p.pack.seen;
        const differ = p.pack.differ;
        const dots = p.at(.ellipsis);
        const end = p.pos;
        p.pack = outer;
        if (n == none or !dots) {
            if (good and dots) {
                // Packs of a template that is not instantiated.
                p.next();
                return open(context, p, m.stack);
            }
            // Nothing to expand: now with messages.
            p.back(m);
            return item(context, p);
        }
        if (differ) return p.failAt(p.u.tokens[m.pos].loc, "packs of different lengths are expanded together", none);
        var kept: u32 = 0;
        for (0..n) |i| {
            p.back(m);
            // `back` also drops what earlier elements pushed: keep it.
            p.u.stack.len = m.stack + kept;
            p.pack.index = @intCast(i);
            p.pack.again = false;
            try item(context, p);
            if (p.pack.again) try open(context, p, m.stack + kept);
            kept = p.u.stack.len - m.stack;
        }
        p.back(m);
        p.u.stack.len = m.stack + kept;
        p.pack = outer;
        // Nothing of the packs around was used.
        p.u.pack_uses = uses;
        p.pos = end;
        try p.expect(.ellipsis);
    }

    /// Whether `...` stands between here and the end of the list, outside of inner brackets.
    fn dotsAhead(p: *const Parser) bool {
        var depth: u32 = 0;
        for (p.u.tokens[p.pos..]) |t| switch (t.kind) {
            .l_paren, .l_brace, .l_square => depth += 1,
            .r_paren, .r_brace, .r_square => {
                if (depth == 0) return false;
                depth -= 1;
            },
            .ellipsis => if (depth == 0) return true,
            .semi => if (depth == 0) return false,
            .eof => return false,
            else => {},
        };
        return false;
    }

    // ---- names ----

    /// What a look at the tokens says about a name: `::`, an identifier, `decltype(`, `operator`, `~`.
    pub fn atName(p: *const Parser) bool {
        return switch (p.kind()) {
            .ident, .colon_colon, .kw_operator => true,
            else => false,
        };
    }

    pub const How = struct {
        /// Lookup of a member: `x.name`.
        object: Type = types.no_type,
        /// Only a type can stand here (`typename`, a base class): dependent names are types.
        want_type: bool = false,
        /// `class X`, `enum X`.
        elaborated: bool = false,
        /// The name being declared: not found is no error, template arguments may be patterns.
        declaring: bool = false,
        filter: lookup.Filter = .any,
        /// The `::` at this token does not belong to the name: `A::B::*`.
        stop: u32 = none,
    };

    /// Reads a name with everything before it. What it finds is in the result; whether that fits is
    /// the caller's business. A name that is not found is no error yet.
    pub fn name(p: *Parser, how: How) Error!Name {
        const u = p.u;
        const start = p.pos;
        const i = start % p.names.items.len;
        if (p.names.items[i].start == start) {
            const x = &p.names.items[i];
            const same = x.scope == p.scope and x.limit == p.limit and x.unbound == p.unbound and x.this_type == p.this_type and x.decls == u.decls.len and
                x.before.bound == p.pack.bound and (x.plain or std.meta.eql(x.before, p.pack)) and
                (!x.asks or u.log.quiet != 0 or p.unevaluated != 0);
            // `want_type` only means something for a name that depends on a parameter.
            const fits = x.how.object == how.object and x.how.filter == how.filter and x.how.stop == how.stop and x.how.elaborated == how.elaborated and x.how.declaring == how.declaring and
                (x.how.want_type == how.want_type or !x.name.dependent(u));
            if (same and fits) {
                p.pos = x.end;
                if (!x.plain) {
                    p.pack = x.after;
                    u.pack_uses += 1;
                }
                if (x.asks) u.unasked += 1;
                return x.name;
            }
        }
        const before = p.pack;
        const uses = u.pack_uses;
        const unasked = u.unasked;
        const unsure = u.unsure;
        const refused = u.log.refused;
        const waiting = p.pending.len;
        var n = try p.readName(how);
        n.start = start;
        // One token is read faster than it is found here.
        if (p.pos - start < 3 or u.unsure != unsure or u.log.refused != refused or p.pending.len != waiting) return n;
        p.names.items[i] = .{
            .start = start,
            .end = p.pos,
            .how = how,
            .name = n,
            .scope = p.scope,
            .limit = p.limit,
            .unbound = p.unbound,
            .this_type = p.this_type,
            .decls = u.decls.len,
            .before = before,
            .after = p.pack,
            .plain = u.pack_uses == uses,
            .asks = u.unasked != unasked,
        };
        return n;
    }

    fn readName(p: *Parser, how: How) Error!Name {
        var n: Name = .{ .loc = p.loc() };
        // Arguments mean what they mean everywhere.
        const spelled = p.spelled;
        p.spelled = false;
        defer p.spelled = spelled;
        if (p.at(.colon_colon)) {
            p.next();
            n.qualified = true;
            n.global = true;
            n.scope = Unit.global;
        }
        while (true) {
            var is_template = false;
            if (p.at(.kw_template)) {
                p.next();
                is_template = true;
            }
            switch (p.kind()) {
                .ident => {
                    n.sym = p.token().sym;
                    n.loc = p.loc();
                    const after = p.peek(1);
                    if (after == .colon_colon and p.pos + 1 != how.stop) {
                        try p.find(&n, how, .before_colons);
                        try access.named(p, &n);
                        p.next();
                        try p.enter(&n);
                        continue;
                    }
                    try p.find(&n, how, how.filter);
                    // A class declared here names nobody's member yet.
                    if (!how.declaring) try access.named(p, &n);
                    p.next();
                    if (after == .less and (is_template or p.namesTemplate(&n))) {
                        try p.templateArguments(&n, how);
                        if (p.at(.colon_colon) and p.pos != how.stop and n.as_type != types.no_type) {
                            try p.enter(&n);
                            continue;
                        }
                        return n;
                    }
                    if (n.dependent(p.u)) {
                        n.as_type = if (how.want_type) try p.u.types.memberOf(n.qualifier, n.sym, none) else types.no_type;
                    }
                    return n;
                },
                .kw_decltype => {
                    if (n.qualified) return p.fail("a name is expected after '::'");
                    n.as_type = try decls.decltypeSpecifier(p);
                    if (!p.at(.colon_colon)) {
                        // A base class can be written like this.
                        if (how.want_type) return n;
                        return p.fail("'::' is expected after decltype");
                    }
                    try p.enter(&n);
                    continue;
                },
                .tilde => {
                    p.next();
                    n.special = .destructor;
                    n.sym = try p.destructorName(&n, how);
                    return n;
                },
                .kw_operator => {
                    try p.operatorName(&n);
                    try p.find(&n, how, .any);
                    if (p.at(.less) and (is_template or p.namesTemplate(&n))) try p.templateArguments(&n, how);
                    return n;
                },
                else => return p.fail(if (n.qualified) "a name is expected after '::'" else "a name is expected here"),
            }
        }
    }

    /// `n` has been read up to `::`: its type or namespace becomes the qualifier.
    fn enter(p: *Parser, n: *Name) Error!void {
        const u = p.u;
        const where = p.loc();
        try p.expect(.colon_colon);
        var t = n.as_type;
        if (t == types.no_type) {
            if (n.dependent(u)) {
                t = try u.types.memberOf(n.qualifier, n.sym, none);
            } else if (n.decl == none) {
                return p.failAt(n.loc, "'{s}' is no class or namespace", n.sym);
            } else {
                const d = u.decl(n.decl);
                switch (d.kind) {
                    .namespace => {
                        n.* = .{ .loc = where, .qualified = true, .scope = d.inner };
                        return;
                    },
                    else => t = try p.typeOfDecl(n.decl) orelse return p.failAt(n.loc, "'{s}' is no class or namespace", n.sym),
                }
            }
        }
        t = t.bare();
        n.* = .{ .loc = where, .qualified = true, .qualifier = t };
        switch (u.types.kind(t)) {
            .record => {
                const c = u.types.node(t).b;
                if (!u.classOf(c).being_defined) try template.complete(p, c, where);
                n.scope = u.decl(c).inner;
            },
            .enum_ => n.scope = u.decl(u.types.node(t).b).inner,
            else => if (!u.types.isDependent(t)) return p.failAt(where, "only a class, enumeration or namespace can stand before '::'", none),
        }
    }

    /// The type a declaration names, or null. A pack gives its element.
    pub fn typeOfDecl(p: *Parser, d: u32) Error!?Type {
        const u = p.u;
        const x = u.decl(d);
        switch (x.kind) {
            .alias => {
                if (!x.flags.pack) return x.ty;
                const as = u.types.argsOf(x.args);
                const i = p.packElement(@intCast(as.len)) orelse return Type.basic(.dependent);
                return p.elementOf(as[i]).ty;
            },
            .class, .enumeration => return x.ty,
            .template_param => return if (u.template_params.at(x.x).kind == .type) x.ty else null,
            .using_dependent => return x.ty,
            else => return null,
        }
    }

    /// Looks `n.sym` up from where its qualifier says.
    fn find(p: *Parser, n: *Name, how: How, filter: lookup.Filter) Error!void {
        const u = p.u;
        n.decl = none;
        n.set = none;
        n.ambiguous = false;
        n.naming = none;
        n.args = none;
        n.as_type = types.no_type;
        if (n.dependent(u)) return;
        var f: lookup.Found = undefined;
        if (n.scope != none) {
            const s = u.scope(n.scope);
            f = switch (s.kind) {
                .class => try lookup.inClass(u, s.decl, n.sym, filter),
                .enumeration => .{ .mark = u.stack.len, .scope = n.scope },
                else => try lookup.inNamespace(u, n.scope, n.sym, p.limit, filter),
            };
            if (s.kind == .enumeration) _ = try lookup.direct(u, n.scope, n.sym, lookup.no_limit, filter, f.mark);
        } else if (how.object != types.no_type and !n.qualified) {
            const c = u.classType(how.object) orelse {
                f = try lookup.unqualified(u, p.scope, n.sym, p.limit, filter);
                return p.take(n, f);
            };
            f = try lookup.inClass(u, c, n.sym, filter);
            if (!f.any(u) and p.peek(1) == .colon_colon) f = try lookup.unqualified(u, p.scope, n.sym, p.limit, filter);
        } else f = try lookup.unqualified(u, p.scope, n.sym, p.limit, filter);
        return p.take(n, f);
    }

    fn take(p: *Parser, n: *Name, f: lookup.Found) Error!void {
        const xs = f.items(p.u);
        n.ambiguous = f.ambiguous;
        n.naming = f.naming;
        if (xs.len == 1) n.decl = xs[0] else if (xs.len > 1) n.set = try p.u.makeList(xs);
        p.u.stack.len = f.mark;
    }

    fn templateOfName(p: *Parser, n: *const Name) u32 {
        const u = p.u;
        if (n.decl == none) return none;
        const x = u.decl(n.decl);
        if (x.kind == .template) return n.decl;
        if (x.kind == .template_param and u.template_params.at(x.x).kind == .template) return n.decl;
        // The name of a class template's instance inside it is also the template's.
        if (x.kind == .class and x.from != none and u.decl(x.from).kind == .template) return x.from;
        return none;
    }

    fn namesTemplate(p: *Parser, n: *const Name) bool {
        if (p.templateOfName(n) != none) return true;
        if (n.set == none) return false;
        for (p.u.list(n.set)) |d| if (p.u.decl(d).kind == .template) return true;
        return false;
    }

    /// `<...>` after a template's name.
    fn templateArguments(p: *Parser, n: *Name, how: How) Error!void {
        const u = p.u;
        const where = n.loc;
        n.args = try p.argumentList();
        if (n.dependent(u)) {
            if (how.want_type or p.at(.colon_colon)) n.as_type = try u.types.memberOf(n.qualifier, n.sym, n.args);
            return;
        }
        const t = p.templateOfName(n);
        if (t == none) return;
        const x = u.decl(t);
        if (x.kind == .template_param) {
            n.as_type = try u.types.templateId(t, n.args);
            return;
        }
        const tm = u.templateOf(t);
        if (tm.concept) return;
        n.as_type = try template.typeFor(p, t, n.args, where) orelse types.no_type;
    }

    /// `< arguments >`; the list as written, packs expanded.
    pub fn argumentList(p: *Parser) Error!types.Args {
        const u = p.u;
        try p.expect(.less);
        const saved = p.greater_closes;
        p.greater_closes = true;
        defer p.greater_closes = saved;
        const stack = u.stack.len;
        if (!p.at(.greater)) while (true) {
            try p.element({}, argumentItem, argumentOpen);
            if (!p.eat(.comma)) break;
        };
        try p.expect(.greater);
        defer u.stack.len = stack;
        return p.argsFromStack(stack);
    }

    // An argument on the stack: seven words.
    pub const arg_words = 7;

    pub fn pushArg(p: *Parser, a: types.Arg) Error!void {
        _ = try p.u.stack.addAll(&.{
            @as(u32, @backingInt(a.kind)),
            a.ty.raw(),
            a.x,
            @truncate(a.lo),
            @truncate(a.lo >> 32),
            @truncate(a.hi),
            @truncate(a.hi >> 32),
        });
    }
    pub fn argAt(p: *const Parser, i: u32) types.Arg {
        const w = p.u.stack.items[i..][0..arg_words];
        return .{
            .kind = @fromBackingInt(@as(u8, @intCast(w[0]))),
            .ty = .of(w[1]),
            .x = w[2],
            .lo = w[3] | (@as(u64, w[4]) << 32),
            .hi = w[5] | (@as(u64, w[6]) << 32),
        };
    }
    pub fn argsFromStack(p: *Parser, from: u32) Error!types.Args {
        const n = (p.u.stack.len - from) / arg_words;
        var buf: [256]types.Arg = undefined;
        if (n > buf.len) return error.NoSpace;
        for (0..n) |i| buf[i] = p.argAt(from + @as(u32, @intCast(i)) * arg_words);
        return p.u.types.list(buf[0..n]);
    }

    fn argumentItem(_: void, p: *Parser) Error!void {
        const u = p.u;
        // A type where both are possible.
        if (try decls.tryTypeId(p, .argument)) |t| return p.pushArg(.{ .kind = .type, .ty = t });
        // The name of a template alone.
        if (p.at(.ident) or p.at(.colon_colon)) {
            const m = p.mark();
            u.log.quiet += 1;
            const n = p.name(.{});
            u.log.quiet -= 1;
            if (n) |x| {
                const ends = p.at(.comma) or p.at(.greater) or p.at(.ellipsis);
                if (ends and x.args == none) {
                    const t = p.templateOfName(&x);
                    // `call<same>`: a function template's name is a value.
                    const is_function = t != none and u.decl(t).kind == .template and u.templateOf(t).kind == .function;
                    if (t != none and !is_function) {
                        const y = u.decl(t);
                        const open = y.kind == .template_param and u.template_params.at(y.x).pack;
                        return p.pushArg(.{ .kind = .template, .x = t, .lo = @intFromBool(open) });
                    }
                    if (x.decl != none) {
                        const y = u.decl(x.decl);
                        // A bound template parameter pack.
                        if (y.kind == .using_shadow and y.flags.pack) {
                            const as = u.types.argsOf(y.args);
                            const i = p.packElement(@intCast(as.len)) orelse return p.pushArg(.{ .kind = .type, .ty = .basic(.dependent) });
                            return p.pushArg(p.elementOf(as[i]));
                        }
                    }
                }
            } else |e| if (e == error.NoSpace) return e;
            p.back(m);
        }
        const e = try exprs.constantExpression(p);
        return p.pushArg(try template.argFromExpr(p, e));
    }

    /// `...` after an argument with unbound packs.
    fn argumentOpen(_: void, p: *Parser, from: u32) Error!void {
        const u = p.u;
        var a = p.argAt(from);
        switch (a.kind) {
            .type => a.ty = try u.types.expansion(a.ty),
            .expr => {
                a.x = try template.sharedExpansion(p, a.x);
                a.lo = 0;
            },
            .template => a.lo = 2,
            else => return p.fail("'...' has no parameter pack before it"),
        }
        u.stack.len = from;
        return p.pushArg(a);
    }

    fn destructorName(p: *Parser, n: *Name, how: How) Error!Sym {
        const u = p.u;
        if (p.at(.kw_decltype)) {
            n.ty = try decls.decltypeSpecifier(p);
        } else {
            if (!p.at(.ident)) return p.fail("the class's name is expected after '~'");
            var inner: Name = .{ .loc = p.loc(), .sym = p.token().sym };
            // Looked for in the class first, then around.
            inner.scope = n.scope;
            inner.qualified = n.scope != none;
            if (!n.dependent(u)) {
                try p.find(&inner, how, .types);
                if (!inner.found()) {
                    inner.scope = none;
                    inner.qualified = false;
                    try p.find(&inner, .{}, .types);
                }
            }
            p.next();
            if (p.at(.less) and p.namesTemplate(&inner)) try p.templateArguments(&inner, .{});
            n.ty = if (inner.as_type != types.no_type) inner.as_type else if (inner.decl != none) (try p.typeOfDecl(inner.decl)) orelse types.no_type else types.no_type;
            if (n.ty == types.no_type and !n.dependent(u)) return p.failAt(inner.loc, "'{s}' is no type", inner.sym);
        }
        // Every destructor has one name.
        n.sym = try u.symbols.intern("~");
        if (n.scope != none and u.scope(n.scope).kind == .class) try p.find(n, .{}, .any) else if (u.classType(how.object)) |c| {
            const f = try lookup.inClass(u, c, n.sym, .any);
            try p.take(n, f);
        }
        return n.sym;
    }

    /// The name of `operator""_x`, from `_x`.
    pub fn literalName(p: *Parser, suffix: []const u8) Error!Sym {
        var buf: [256]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "\"\"{s}", .{suffix}) catch return error.NoSpace;
        return p.u.symbols.intern(s);
    }

    /// `operator` and what follows.
    fn operatorName(p: *Parser, n: *Name) Error!void {
        const u = p.u;
        n.loc = p.loc();
        p.next();
        n.special = .operator;
        const k = p.kind();
        var spelled = k.punct();
        switch (k) {
            .kw_new, .kw_delete => {
                p.next();
                n.op = k;
                spelled = if (k == .kw_new) " new" else " delete";
                if (p.at(.l_square) and p.peek(1) == .r_square) {
                    p.next();
                    p.next();
                    n.array = true;
                    spelled = if (k == .kw_new) " new[]" else " delete[]";
                }
            },
            .l_paren => {
                p.next();
                try p.expect(.r_paren);
                n.op = .l_paren;
                spelled = "()";
            },
            .l_square => {
                p.next();
                try p.expect(.r_square);
                n.op = .l_square;
                spelled = "[]";
            },
            .kw_co_await => {
                p.next();
                n.op = k;
                spelled = " co_await";
            },
            .greater => {
                const shift = p.atShift();
                p.next();
                if (shift) p.next();
                n.op = if (shift) .greater_greater else .greater;
                spelled = n.op.punct();
            },
            .string_lit => {
                // operator""_x: the suffix is a part of the string, or the next word.
                n.special = .literal;
                const s = u.text(p.token().sym);
                p.next();
                if (s.len > 2 and s[0] == '"' and s[1] == '"') {
                    n.sym = try p.literalName(s[2..]);
                } else if (s.len == 2 and p.at(.ident)) {
                    n.sym = try p.literalName(u.text(p.token().sym));
                    p.next();
                } else return p.failAt(n.loc, "a literal operator needs \"\" and a name", none);
                return;
            },
            .plus, .minus, .star, .slash, .percent, .caret, .amp, .pipe, .tilde, .bang, .equal, .less, .plus_equal, .minus_equal, .star_equal, .slash_equal, .percent_equal, .caret_equal, .amp_equal, .pipe_equal, .less_less, .less_less_equal, .greater_greater_equal, .equal_equal, .bang_equal, .less_equal, .greater_equal, .spaceship, .amp_amp, .pipe_pipe, .plus_plus, .minus_minus, .comma, .arrow_star, .arrow => {
                p.next();
                n.op = k;
            },
            else => {
                // A conversion: a type without `(` and `[` after it.
                n.special = .conversion;
                n.ty = try decls.conversionType(p);
                n.sym = try u.symbols.intern("operator ");
                return;
            },
        }
        var buf: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "operator{s}", .{spelled}) catch unreachable;
        n.sym = try u.symbols.intern(s);
    }
};
