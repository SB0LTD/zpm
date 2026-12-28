//! ECMAScript (2024, and JSX and TypeScript when asked) into a tree of small
//! nodes, with every name resolved to its variable afterwards. All of it lies
//! in the engine's scratch memory until the code is made. Types are read and
//! dropped; whether they fit is not looked at.
const std = @import("std");
const val = @import("value.sig");
const heap = @import("heap.sig");
const lex = @import("lexer.sig");
const strings = @import("strings.sig");
const Vm = @import("vm.sig").Vm;
const Value = val.Value;
const String = val.String;
const T = lex.T;
const Kw = lex.Kw;
pub const Error = lex.Error;

pub const NONE: u32 = 0xFFFF_FFFF;

pub const K = enum(u8) {
    // expressions
    value, // v
    template, // list: strings and expressions in turn
    tagged, // a: tag, b: list of cooked, raw, expression, cooked, raw ..
    regex, // v, v2 in b as a value node
    ident, // v: name, a: variable, b: scope, list c/d: objects asked first
    array, // list
    object, // list of prop
    prop, // a: key, b: value, op: Prop
    func, // a: function
    class, // a: name ident, b: super, c/d: list of member; x: scope
    member_def, // a: key, b: value (func) or NONE, op: Prop, flag: static
    unary, // op, a
    update, // op, flag: prefix, a
    binary, // op, a, b
    logical, // op, a, b
    assign, // op, a, b
    cond, // a, b, c
    call, // a, list b/c, flag: optional
    new, // a, list b/c
    member, // a, v; flag: optional
    index, // a, b; flag: optional
    private, // a, b: ident of the name; flag: optional
    private_in, // a: ident of the name, b
    chain, // a: ends the reach of ?.
    super_call, // list
    super_member, // v
    super_index, // a
    seq, // list
    spread, // a
    yield, // a, flag: delegate
    await, // a
    new_target,
    import_call, // a, b: options
    import_meta,
    hole,
    // patterns
    pat_array, // list
    pat_object, // list of prop
    pat_rest, // a
    pat_default, // a: target, b: value
    // statements
    empty,
    expr, // a
    vars, // op: Var.Kind, list of decl
    decl, // a: target, b: value
    block, // list, x: scope
    @"if", // a, b, c
    @"for", // a, b, c, d, x: scope
    for_in, // a: target or decl, b, c: body, x: scope
    for_of, // the same, flag: await
    @"while", // a, b
    do, // a: body, b
    @"switch", // a, list b/c of case, x: scope
    case, // a: test or NONE, list b/c
    @"try", // a, b: param, c: catch block, d: finally, x: scope of the param
    @"return", // a
    throw, // a
    @"break", // v: label
    @"continue",
    labeled, // v, a
    func_decl, // a: function, b: ident
    with, // a, b, x: scope
    debugger,
    export_default, // a, b: ident
};
pub const PropOp = enum(u8) { init, method, get, set, spread, field, static_block, shorthand };

pub const Node = struct {
    k: K,
    op: u8 = 0,
    flag: bool = false,
    /// Computed key.
    computed: bool = false,
    /// Ident: may be read before its declaration has run.
    check: bool = false,
    paren: bool = false,
    pos: u32 = 0,
    end: u32 = 0,
    a: u32 = NONE,
    b: u32 = NONE,
    c: u32 = NONE,
    d: u32 = NONE,
    x: u32 = NONE,
    v: Value = Value.undef,
};

pub const Var = struct {
    pub const Kind = enum(u8) { @"var", let, @"const", class, func, param, @"catch", fn_name, special, import };
    name: *String,
    kind: Var.Kind,
    scope: u32,
    func: u32,
    /// Where its name ends, or what lies before the name.
    pos: u32 = 0,
    /// From here on it is initialised.
    ready: u32 = 0,
    captured: bool = false,
    check: bool = false,
    slot: u32 = NONE,
    /// func: the function; param: which one.
    of: u32 = NONE,
    /// Of a module: its place among the boxes.
    box: u32 = NONE,
    /// Another of the same name in the same scope stands for it.
    dead: bool = false,
    next: u32 = NONE,
    /// The scope that its declaration stands in.
    at: u32 = 0,
    /// A `var` that a function in a block makes, unless it is in the way.
    annex: bool = false,
    /// A `var` of sloppy eval code: it goes to the function around, or to
    /// the global object.
    hoisted: bool = false,
    /// What stands for a hoisted one there; of a function in a block: the
    /// `var` that gets it too.
    outer: u32 = NONE,
    /// `this` around an eval, in a derived constructor.
    derived: bool = false,
    /// The compiler gave it a box already.
    made: bool = false,
    pub fn lexical(v: *const Var) bool {
        return v.kind == .let or v.kind == .@"const" or v.kind == .class;
    }
};
pub const Scope = struct {
    parent: u32,
    func: u32,
    /// `body`: of a function whose parameters hold functions of their own.
    kind: enum { function, name, block, loop, @"switch", with, @"catch", body, class },
    first: u32 = NONE,
    last: u32 = NONE,
    /// A direct eval may name anything it can see.
    eval: bool = false,
    /// An object whose properties are variables here: that of `with`, or
    /// the one with what a direct eval declared.
    with_var: u32 = NONE,
    /// A function with a sloppy direct eval in it.
    dynamic: bool = false,
    /// Of a class: from here on its private names are known.
    from: u32 = 0,
    /// Around an eval: of a function whose parameters the eval stands in.
    params: bool = false,
    fn holdsVars(s: *const Scope) bool {
        return s.kind == .function or s.kind == .body;
    }
};
pub const Func = struct {
    parent: u32,
    scope: u32 = NONE,
    name_scope: u32 = NONE,
    body_scope: u32 = NONE,
    name: Value = Value.undef,
    flags: val.CodeFlags = .{},
    params: u32 = 0,
    n_params: u32 = 0,
    length: u16 = 0,
    /// Statements, or one expression.
    body: u32 = 0,
    n_body: u32 = 0,
    expr: u32 = NONE,
    from: u32 = 0,
    to: u32 = 0,
    n_slots: u32 = 0,
    ups: heap.List(u32) = .{},
    has_eval: bool = false,
    is_eval: bool = false,
    default_ctor: bool = false,
    /// Of an arrow function: its parameters are read.
    begun: bool = false,
};
pub const Import = struct { from: *String, name: ?*String, local: ?*String, pos: u32 };
pub const Export = struct { name: ?*String, local: ?*String, from: ?*String, pos: u32 };

/// `function`: what may stand inside an async function; only to be read.
pub const Kind = enum { script, module, eval, function };
pub const Lang = enum { js, jsx, ts, tsx };

pub const Parser = struct {
    vm: *Vm,
    arena: *heap.Arena,
    l: lex.Lexer,
    t: lex.Token = .{},
    prev_end: u32 = 0,
    jsx: bool = false,
    ts: bool = false,
    /// Only the grammar counts: what cannot be run here passes too.
    reading: bool = false,
    nodes: heap.List(Node) = .{},
    lists: heap.List(u32) = .{},
    tmp: heap.List(u32) = .{},
    vars: heap.List(Var) = .{},
    scopes: heap.List(Scope) = .{},
    funcs: heap.List(Func) = .{},
    imports: heap.List(Import) = .{},
    exports: heap.List(Export) = .{},
    func: u32 = 0,
    scope: u32 = 0,
    no_in: bool = false,
    depth: u32 = 0,
    table: []u32 = &.{},
    /// What a direct eval can see: scopes with their variables, the innermost
    /// first; see `site` of the compiler.
    outer: ?*val.Object = null,
    /// The function that is the whole program.
    main: u32 = 0,
    saw_eval: bool = false,
    /// The object that gets what this eval code declares.
    eval_vars: u32 = NONE,
    in_params: bool = false,
    /// Labels around, of the function under way.
    labels: heap.List(Value) = .{},
    first_label: u32 = 0,
    /// The outermost variables are those of all scripts.
    shared: bool = false,
    top_await: bool = false,
    is_module: bool = false,
    name_buf: [64]u8 = undefined,
    /// Tokens read, and the most: reading some again must not go on forever.
    count: usize = 0,
    limit: usize,
    // TypeScript
    /// In `a ? here : b`: a colon after brackets may be that one.
    cond: bool = false,
    /// After `extends` in a type: a question mark is not this type's.
    no_cond: bool = false,
    /// In `declare`: things without values and bodies.
    ambient: bool = false,
    /// Asked for: a function may be without a body. Told: it was.
    may_sig: bool = false,
    no_body: bool = false,
    /// Parameters of a constructor that are fields too.
    props: heap.List(*String) = .{},
    /// Names of interfaces and types.
    types: heap.List(*String) = .{},

    const P = Parser;

    pub fn init(vm: *Vm, src: []const u8) Parser {
        return .{ .vm = vm, .arena = &vm.scratch, .l = .{ .vm = vm, .src = src }, .reading = vm.reads, .limit = 100_000 + 64 * src.len };
    }
    pub inline fn node(p: *const P, i: u32) *Node {
        return &p.nodes.items[i];
    }
    pub fn list(p: *const P, a: u32, n: u32) []const u32 {
        return p.lists.items[a..][0..n];
    }

    // ── Small tools ─────────────────────────────────────────────────────────

    fn add(p: *P, n: Node) Error!u32 {
        var m = n;
        if (m.end == 0) m.end = p.prev_end;
        return p.nodes.add(p.arena, m);
    }
    fn next(p: *P) Error!void {
        p.prev_end = p.t.end;
        p.count += 1;
        if (p.count > p.limit) return p.l.fail(p.t.start, "Too much nesting", .{});
        p.t = try p.l.next();
    }
    /// A word that is none of the language's own.
    fn word(p: *const P, w: []const u8) bool {
        return p.t.t == .ident and !p.t.escaped and std.mem.eql(u8, p.l.src[p.t.start..p.t.end], w);
    }
    fn is(p: *const P, t: T) bool {
        return p.t.t == t;
    }
    fn isKw(p: *const P, k: Kw) bool {
        return p.t.kw == k and !p.t.escaped;
    }
    fn eat(p: *P, t: T) Error!bool {
        if (p.t.t != t) return false;
        try p.next();
        return true;
    }
    fn eatKw(p: *P, k: Kw) Error!bool {
        if (!p.isKw(k)) return false;
        try p.next();
        return true;
    }
    fn unexpected(p: *P) Error {
        const text = p.l.src[p.t.start..@min(p.t.end, p.t.start + 60)];
        return switch (p.t.t) {
            .eof => p.l.fail(p.t.start, "Unexpected end of input", .{}),
            .ident => if (p.t.kw.reserved()) p.l.fail(p.t.start, "Unexpected token '{s}'", .{text}) else p.l.fail(p.t.start, "Unexpected identifier '{s}'", .{text}),
            .number, .bigint => p.l.fail(p.t.start, "Unexpected number", .{}),
            .string => p.l.fail(p.t.start, "Unexpected string", .{}),
            .template => p.l.fail(p.t.start, "Unexpected template string", .{}),
            else => p.l.fail(p.t.start, "Unexpected token '{s}'", .{text}),
        };
    }
    fn want(p: *P, t: T) Error!void {
        if (!try p.eat(t)) return p.unexpected();
    }
    fn wantKw(p: *P, k: Kw) Error!void {
        if (!try p.eatKw(k)) return p.unexpected();
    }
    fn semicolon(p: *P) Error!void {
        if (try p.eat(.semi)) return;
        if (p.is(.rbrace) or p.is(.eof) or p.t.nl) return;
        return p.unexpected();
    }
    fn push(p: *P, i: u32) Error!void {
        _ = try p.tmp.add(p.arena, i);
    }
    /// What was pushed since `from`, as a list: {start, count}.
    fn pop(p: *P, from: u32) Error![2]u32 {
        const start = p.lists.n;
        const n = p.tmp.n - from;
        for (from..p.tmp.n) |i| _ = try p.lists.add(p.arena, p.tmp.items[i]);
        p.tmp.n = from;
        return .{ start, n };
    }
    fn enter(p: *P) Error!void {
        p.depth += 1;
        if (p.depth > 1500 or @frameAddress() < p.vm.stack_low) return p.l.fail(p.t.start, "Too much nesting", .{});
    }
    fn atom(p: *P, s: []const u8) Error!*String {
        return strings.atom(p.vm, s);
    }

    // ── Scopes ──────────────────────────────────────────────────────────────

    fn open(p: *P, kind: @FieldType(Scope, "kind")) Error!u32 {
        p.scope = try p.scopes.add(p.arena, .{ .parent = p.scope, .func = p.func, .kind = kind });
        return p.scope;
    }
    fn close(p: *P, s: u32) void {
        p.scope = p.scopes.items[s].parent;
    }
    fn declare(p: *P, name: *String, kind: Var.Kind, scope: u32) Error!u32 {
        const s = &p.scopes.items[scope];
        const i = try p.vars.add(p.arena, .{ .name = name, .kind = kind, .scope = scope, .func = s.func, .pos = p.prev_end, .at = p.scope });
        if (s.last == NONE) s.first = i else p.vars.items[s.last].next = i;
        s.last = i;
        return i;
    }
    fn fnScope(p: *const P) u32 {
        var s = p.scope;
        while (!p.scopes.items[s].holdsVars()) s = p.scopes.items[s].parent;
        return s;
    }
    fn declareAs(p: *P, name: *String, kind: Var.Kind) Error!u32 {
        return p.declare(name, kind, if (kind == .@"var") p.fnScope() else p.scope);
    }
    fn ident(p: *P, name: *String, pos: u32) Error!u32 {
        return p.add(.{ .k = .ident, .v = Value.str(name), .b = p.scope, .pos = pos });
    }

    fn openFunc(p: *P, flags: val.CodeFlags, from: u32) Error!u32 {
        const parent = p.func;
        const f = try p.funcs.add(p.arena, .{ .parent = parent, .flags = flags, .from = from });
        p.func = f;
        p.funcs.items[f].scope = try p.open(.function);
        return f;
    }
    fn closeFunc(p: *P, f: u32) void {
        const x = &p.funcs.items[f];
        x.to = p.prev_end;
        p.scope = p.scopes.items[x.scope].parent;
        p.func = x.parent;
    }
    fn cur(p: *P) *Func {
        return &p.funcs.items[p.func];
    }

    // ── Programs ────────────────────────────────────────────────────────────

    pub fn program(p: *P, kind: Kind, strict: bool) Error!void {
        if (p.outer) |o| try p.outerScopes(o);
        const inside = p.outer != null;
        p.main = try p.funcs.add(p.arena, .{ .parent = if (inside) 0 else NONE, .flags = .{ .strict = strict or kind == .module or (inside and p.funcs.items[0].flags.strict), .async = kind == .module or kind == .function, .method = kind == .function, .arrow = inside } });
        p.func = p.main;
        p.scope = try p.scopes.add(p.arena, .{ .parent = if (inside) p.scope else NONE, .func = p.main, .kind = .function });
        p.funcs.items[p.main].scope = p.scope;
        p.funcs.items[p.main].is_eval = kind == .eval;
        p.is_module = kind == .module;
        p.l.module = p.is_module;
        p.shared = kind == .script;
        p.top_await = kind == .module or kind == .function;
        try p.next();
        const from = p.tmp.n;
        try p.directives(p.main);
        while (!p.is(.eof)) try p.push(try p.statement(true));
        const l = try p.pop(from);
        const f = &p.funcs.items[p.main];
        f.body = l[0];
        f.n_body = l[1];
        f.to = @intCast(p.l.src.len);
        try p.resolve();
        if (p.ts and p.is_module) try p.dropTypes();
        for (p.exports.slice(), 0..) |e, i| if (e.name) |name| {
            for (p.exports.items[0..i]) |o| if (o.name == name and !p.ts) return p.l.fail(e.pos, "Duplicate export of '{s}'", .{p.nameText(name)});
        };
    }

    /// The scopes around a direct eval, as those of a function around it.
    fn outerScopes(p: *P, o: *val.Object) Error!void {
        const items = @import("object.sig").itemsOf(o);
        _ = try p.funcs.add(p.arena, .{ .parent = NONE, .flags = .{ .strict = items[2].asInt() == 1 } });
        var i = items.len;
        while (i > 3) {
            i -= 3;
            if (!items[i].isUndef()) continue;
            const kind: @FieldType(Scope, "kind") = @enumFromInt(items[i + 1].asInt());
            p.scope = try p.scopes.add(p.arena, .{ .parent = if (p.scopes.n == 0) NONE else p.scope, .func = 0, .kind = kind, .eval = true, .params = items[i + 2].asInt() == 1 });
            var j = i + 3;
            while (j < items.len and !items[j].isUndef()) : (j += 3) {
                const name = items[j].asStr();
                const v = try p.declare(name, @enumFromInt(items[j + 1].asInt() & 0xFF), p.scope);
                const w = &p.vars.items[v];
                w.derived = items[j + 1].asInt() & 0x100 != 0;
                w.slot = @bitCast(items[j + 2].asInt());
                w.captured = true;
                if (name == p.vm.a.@"%with" or name == p.vm.a.@"%vars") p.scopes.items[p.scope].with_var = v;
            }
        }
    }

    fn directives(p: *P, f: u32) Error!void {
        var old = false;
        while (p.is(.string)) {
            const text = p.l.src[p.t.start..p.t.end];
            const save_ = p.save();
            try p.next();
            const ends = p.is(.semi) or p.is(.rbrace) or p.is(.eof) or p.t.nl;
            p.restore(save_);
            if (!ends) return;
            old = old or p.t.old;
            if (std.mem.eql(u8, text[1 .. text.len - 1], "use strict")) {
                p.funcs.items[f].flags.strict = true;
                if (!p.funcs.items[f].flags.simple_params) return p.l.fail(p.t.start, "Illegal 'use strict' directive in function with non-simple parameter list", .{});
            }
            if (old and p.funcs.items[f].flags.strict) return p.oldText();
            try p.push(try p.statement(false));
        }
    }

    fn oldText(p: *P) Error {
        return p.l.fail(p.t.start, "Octal escape sequences and literals are not allowed in strict mode", .{});
    }
    /// Before a number or text of the old kind is taken.
    fn checkOld(p: *P) Error!void {
        if (p.t.old and p.cur().flags.strict) return p.oldText();
    }

    const Save = struct { labels: u32, in_params: bool, i: usize, t: lex.Token, prev: u32, nodes: u32, lists: u32, tmp: u32, vars: u32, scopes: u32, funcs: u32, func: u32, scope: u32, depth: u32, last: u32, no_in: bool, cond: bool, no_cond: bool, props: u32 };
    fn save(p: *P) Save {
        return .{ .labels = p.labels.n, .in_params = p.in_params, .i = p.l.i, .t = p.t, .prev = p.prev_end, .nodes = p.nodes.n, .lists = p.lists.n, .tmp = p.tmp.n, .vars = p.vars.n, .scopes = p.scopes.n, .funcs = p.funcs.n, .func = p.func, .scope = p.scope, .depth = p.depth, .last = p.scopes.items[p.scope].last, .no_in = p.no_in, .cond = p.cond, .no_cond = p.no_cond, .props = p.props.n };
    }
    fn restore(p: *P, s: Save) void {
        p.l.i = s.i;
        p.t = s.t;
        p.prev_end = s.prev;
        p.labels.n = s.labels;
        p.in_params = s.in_params;
        p.nodes.n = s.nodes;
        p.lists.n = s.lists;
        p.tmp.n = s.tmp;
        // Take out what was declared since, scope by scope.
        for (0..@min(s.scopes, p.scopes.n)) |i| {
            const sc = &p.scopes.items[i];
            if (sc.last == NONE or sc.last < s.vars) continue;
            var v = sc.first;
            if (v >= s.vars) {
                sc.first = NONE;
                sc.last = NONE;
                continue;
            }
            while (p.vars.items[v].next < s.vars) v = p.vars.items[v].next;
            p.vars.items[v].next = NONE;
            sc.last = v;
        }
        p.vars.n = s.vars;
        p.scopes.n = s.scopes;
        p.funcs.n = s.funcs;
        p.func = s.func;
        p.scope = s.scope;
        p.depth = s.depth;
        p.no_in = s.no_in;
        p.cond = s.cond;
        p.no_cond = s.no_cond;
        p.props.n = s.props;
    }
    /// Goes on here as if what was read since `s` had not been there.
    fn forget(p: *P, s: Save) void {
        const i = p.l.i;
        const t = p.t;
        const end = p.prev_end;
        p.restore(s);
        p.l.i = i;
        p.t = t;
        p.prev_end = end;
    }
    /// A place to go back to over tokens and types, which leave nothing.
    const Mark = struct { i: usize, t: lex.Token, prev: u32, depth: u32 };
    fn mark(p: *const P) Mark {
        return .{ .i = p.l.i, .t = p.t, .prev = p.prev_end, .depth = p.depth };
    }
    fn back(p: *P, m: Mark) void {
        p.l.i = m.i;
        p.t = m.t;
        p.prev_end = m.prev;
        p.depth = m.depth;
    }

    // ── Statements ──────────────────────────────────────────────────────────

    fn statement(p: *P, decls: bool) Error!u32 {
        try p.enter();
        defer p.depth -= 1;
        const pos = p.t.start;
        if (p.ts and p.is(.ident) and !p.t.escaped) if (try p.typeStatement(pos)) |n| return n;
        switch (p.t.t) {
            .at => {
                try p.decorators();
                return p.statement(decls);
            },
            .lbrace => return p.block(.block),
            .semi => {
                try p.next();
                return p.add(.{ .k = .empty, .pos = pos });
            },
            .ident => if (!p.t.escaped) switch (p.t.kw) {
                .@"var" => return p.varStatement(.@"var"),
                .@"const" => return if (decls) p.varStatement(.@"const") else p.l.fail(pos, "Lexical declaration cannot appear in a single-statement context", .{}),
                .let => {
                    const s = p.save();
                    try p.next();
                    const yes = p.is(.lbracket) or p.is(.lbrace) or (p.is(.ident) and (!p.t.kw.reserved()));
                    const list_ = p.is(.lbracket);
                    p.restore(s);
                    if (yes and decls) return p.varStatement(.let);
                    if (list_) return p.l.fail(pos, "Lexical declaration cannot appear in a single-statement context", .{});
                },
                .function => return if (decls) p.funcStatement(false, pos) else p.l.fail(pos, "In strict mode code, functions can only be declared at top level or inside a block", .{}),
                .async => {
                    const s = p.save();
                    try p.next();
                    if (p.isKw(.function) and !p.t.nl) return if (decls) p.funcStatement(true, pos) else p.l.fail(pos, "Async functions can only be declared at the top level or inside a block", .{});
                    p.restore(s);
                },
                .class => {
                    if (!decls) return p.unexpected();
                    try p.next();
                    if (!p.is(.ident)) return p.unexpected();
                    try p.className();
                    const v = try p.declareAs(p.t.v.asStr(), .class);
                    const target = try p.ident(p.t.v.asStr(), p.t.start);
                    const c = try p.class(pos);
                    p.vars.items[v].ready = p.prev_end;
                    const d = try p.add(.{ .k = .decl, .a = target, .b = c, .pos = pos });
                    const from = p.tmp.n;
                    try p.push(d);
                    const l = try p.pop(from);
                    return p.add(.{ .k = .vars, .op = @intFromEnum(Var.Kind.class), .a = l[0], .b = l[1], .pos = pos });
                },
                .@"if" => {
                    try p.next();
                    const test_ = try p.parens();
                    const a = try p.branch();
                    const b = if (try p.eatKw(.@"else")) try p.branch() else NONE;
                    return p.add(.{ .k = .@"if", .a = test_, .b = a, .c = b, .pos = pos });
                },
                .@"for" => return p.forStatement(),
                .@"while" => {
                    try p.next();
                    const test_ = try p.parens();
                    return p.add(.{ .k = .@"while", .a = test_, .b = try p.statement(false), .pos = pos });
                },
                .do => {
                    try p.next();
                    const body_ = try p.statement(false);
                    try p.wantKw(.@"while");
                    const test_ = try p.parens();
                    _ = try p.eat(.semi);
                    return p.add(.{ .k = .do, .a = body_, .b = test_, .pos = pos });
                },
                .@"switch" => return p.switchStatement(),
                .@"try" => return p.tryStatement(),
                .@"return" => {
                    try p.next();
                    if ((p.func == p.main and !p.cur().flags.method) or p.cur().flags.field) return p.l.fail(pos, "Illegal return statement", .{});
                    const a = if (p.is(.semi) or p.is(.rbrace) or p.is(.eof) or p.t.nl) NONE else try p.expression();
                    try p.semicolon();
                    return p.add(.{ .k = .@"return", .a = a, .pos = pos });
                },
                .throw => {
                    try p.next();
                    if (p.t.nl) return p.l.fail(pos, "Illegal newline after throw", .{});
                    const a = try p.expression();
                    try p.semicolon();
                    return p.add(.{ .k = .throw, .a = a, .pos = pos });
                },
                .@"break", .@"continue" => {
                    const k: K = if (p.t.kw == .@"break") .@"break" else .@"continue";
                    try p.next();
                    var v = Value.undef;
                    if (p.is(.ident) and !p.t.nl and !p.t.kw.reserved()) {
                        v = p.t.v;
                        try p.next();
                    }
                    try p.semicolon();
                    return p.add(.{ .k = k, .v = v, .pos = pos });
                },
                .debugger => {
                    try p.next();
                    try p.semicolon();
                    return p.add(.{ .k = .empty, .pos = pos });
                },
                .with => {
                    if (p.cur().flags.strict) return p.l.fail(pos, "Strict mode code may not include a with statement", .{});
                    try p.next();
                    const a = try p.parens();
                    const s = try p.open(.with);
                    p.scopes.items[s].with_var = try p.declare(try p.atom("%with"), .special, s);
                    const b = try p.statement(false);
                    p.close(s);
                    return p.add(.{ .k = .with, .a = a, .b = b, .x = s, .pos = pos });
                },
                .import => if (p.is_module and decls) {
                    const s = p.save();
                    try p.next();
                    if (!p.is(.lparen) and !p.is(.dot)) return p.importStatement(pos);
                    p.restore(s);
                } else if (!p.is_module) {
                    const s = p.save();
                    try p.next();
                    if (!p.is(.lparen) and !p.is(.dot)) return p.l.fail(pos, "Cannot use import statement outside a module", .{});
                    p.restore(s);
                },
                .@"export" => {
                    if (!p.is_module or !decls) return p.unexpected();
                    return p.exportStatement();
                },
                else => {},
            },
            else => {},
        }
        // A label, or an expression.
        if (p.is(.ident) and !p.t.kw.reserved()) {
            const s = p.save();
            const name = p.t;
            try p.next();
            if (try p.eat(.colon)) {
                if (p.badName(name)) {
                    p.restore(s);
                    return p.unexpected();
                }
                for (p.labels.items[p.first_label..p.labels.n]) |l| if (l.eql(name.v)) return p.l.fail(pos, "Label '{s}' has already been declared", .{p.nameText(name.v.asStr())});
                _ = try p.labels.add(p.arena, name.v);
                defer p.labels.n = s.labels;
                // A plain function may have a label, outside strict code.
                const plain = decls and !p.cur().flags.strict and p.isKw(.function) and !try p.starAhead();
                return p.add(.{ .k = .labeled, .v = name.v, .a = if (plain) try p.funcStatement(false, p.t.start) else try p.statement(false), .pos = pos });
            }
            p.restore(s);
        }
        const e = try p.expression();
        try p.semicolon();
        return p.add(.{ .k = .expr, .a = e, .pos = pos });
    }

    fn starAhead(p: *P) Error!bool {
        const m = p.mark();
        try p.next();
        const yes = p.is(.mul);
        p.back(m);
        return yes;
    }
    /// Of `if`: a plain function may stand there without a block, in old code.
    fn branch(p: *P) Error!u32 {
        if (!p.isKw(.function) or p.cur().flags.strict or try p.starAhead()) return p.statement(false);
        const pos = p.t.start;
        const s = try p.open(.block);
        const from = p.tmp.n;
        try p.push(try p.funcStatement(false, pos));
        const l = try p.pop(from);
        p.close(s);
        return p.add(.{ .k = .block, .a = l[0], .b = l[1], .x = s, .pos = pos });
    }

    fn parens(p: *P) Error!u32 {
        try p.want(.lparen);
        const e = try p.expression();
        try p.want(.rparen);
        return e;
    }

    fn block(p: *P, kind: @FieldType(Scope, "kind")) Error!u32 {
        const pos = p.t.start;
        try p.want(.lbrace);
        const s = try p.open(kind);
        const from = p.tmp.n;
        while (!p.is(.rbrace)) {
            if (p.is(.eof)) return p.unexpected();
            try p.push(try p.statement(true));
        }
        const l = try p.pop(from);
        p.close(s);
        try p.next();
        return p.add(.{ .k = .block, .a = l[0], .b = l[1], .x = s, .pos = pos });
    }

    fn varStatement(p: *P, kind: Var.Kind) Error!u32 {
        const v = try p.varList(kind);
        try p.semicolon();
        return v;
    }
    fn varList(p: *P, kind: Var.Kind) Error!u32 {
        const pos = p.t.start;
        try p.next();
        const from = p.tmp.n;
        while (true) {
            const at = p.t.start;
            const first = p.vars.n;
            const target = try p.binding(kind);
            if (p.ts) {
                _ = try p.eat(.not);
                try p.annotation();
            }
            const last = p.vars.n;
            var value: u32 = NONE;
            if (try p.eat(.assign)) {
                value = try p.assignment();
                p.nameIt(value, target);
            } else if (!p.ambient and (!p.no_in or !(p.isKw(.of) or p.isKw(.in)))) {
                if (kind == .@"const") return p.l.fail(p.t.start, "Missing initializer in const declaration", .{});
                if (p.node(target).k != .ident) return p.l.fail(p.t.start, "Missing initializer in destructuring declaration", .{});
            }
            for (first..last) |i| {
                if (p.vars.items[i].kind == kind) p.vars.items[i].ready = p.prev_end;
            }
            try p.push(try p.add(.{ .k = .decl, .a = target, .b = value, .pos = at }));
            if (!try p.eat(.comma)) break;
        }
        const l = try p.pop(from);
        return p.add(.{ .k = .vars, .op = @intFromEnum(kind), .a = l[0], .b = l[1], .pos = pos });
    }

    /// A name or a pattern that declares.
    fn binding(p: *P, kind: Var.Kind) Error!u32 {
        try p.enter();
        defer p.depth -= 1;
        const pos = p.t.start;
        if (p.is(.ident)) {
            const name = p.t.v.asStr();
            try p.checkBinding(kind);
            try p.next();
            _ = try p.declareAs(name, kind);
            return p.ident(name, pos);
        }
        const from = p.tmp.n;
        if (try p.eat(.lbracket)) {
            while (!p.is(.rbracket)) {
                if (p.is(.comma)) {
                    try p.next();
                    try p.push(try p.add(.{ .k = .hole }));
                    continue;
                }
                if (try p.eat(.ellipsis)) {
                    try p.push(try p.add(.{ .k = .pat_rest, .a = try p.binding(kind), .pos = pos }));
                    break;
                }
                try p.push(try p.bindingDefault(kind));
                if (!p.is(.rbracket)) try p.want(.comma);
            }
            try p.want(.rbracket);
            const l = try p.pop(from);
            return p.add(.{ .k = .pat_array, .a = l[0], .b = l[1], .pos = pos });
        }
        if (try p.eat(.lbrace)) {
            while (!p.is(.rbrace)) {
                const at = p.t.start;
                if (try p.eat(.ellipsis)) {
                    if (!p.is(.ident)) return p.unexpected();
                    try p.push(try p.add(.{ .k = .pat_rest, .a = try p.binding(kind), .pos = at }));
                    break;
                }
                const name = p.t;
                var computed = false;
                const key = try p.propKey(&computed);
                var target: u32 = undefined;
                if (try p.eat(.colon)) {
                    target = try p.bindingDefault(kind);
                } else {
                    if (name.t != .ident or p.badBinding(name, kind)) return p.l.fail(name.start, "Unexpected token '{s}'", .{p.l.src[name.start..name.end]});
                    _ = try p.declareAs(name.v.asStr(), kind);
                    target = try p.ident(name.v.asStr(), at);
                    if (try p.eat(.assign)) target = try p.withDefault(target, at);
                }
                try p.push(try p.add(.{ .k = .prop, .a = key, .b = target, .computed = computed, .pos = at }));
                if (!p.is(.rbrace)) try p.want(.comma);
            }
            try p.want(.rbrace);
            const l = try p.pop(from);
            return p.add(.{ .k = .pat_object, .a = l[0], .b = l[1], .pos = pos });
        }
        return p.unexpected();
    }
    fn bindingDefault(p: *P, kind: Var.Kind) Error!u32 {
        const pos = p.t.start;
        const t = try p.binding(kind);
        return if (try p.eat(.assign)) p.withDefault(t, pos) else t;
    }
    fn withDefault(p: *P, target: u32, pos: u32) Error!u32 {
        const no_in = p.no_in;
        p.no_in = false;
        defer p.no_in = no_in;
        const v = try p.assignment();
        p.nameIt(v, target);
        return p.add(.{ .k = .pat_default, .a = target, .b = v, .pos = pos });
    }

    fn funcStatement(p: *P, async: bool, pos: u32) Error!u32 {
        const before = p.save();
        try p.next();
        const gen = try p.eat(.mul);
        if (!p.is(.ident)) return p.unexpected();
        const name = p.t.v.asStr();
        const at = p.t.start;
        try p.checkBinding(.@"var");
        try p.next();
        const top = p.scopes.items[p.scope].holdsVars();
        const v = try p.declare(name, if (top) .@"var" else .func, p.scope);
        // Outside strict code the name is seen in the whole function too.
        if (!top and !p.cur().flags.strict and !async and !gen) p.vars.items[try p.declareAs(name, .@"var")].annex = true;
        p.may_sig = p.ts;
        const f = try p.function(.{ .async = async, .generator = gen }, pos, Value.str(name), false);
        if (p.no_body) return p.gone(before, pos);
        p.vars.items[v].of = f;
        const id = try p.ident(name, at);
        return p.add(.{ .k = .func_decl, .a = f, .b = id, .flag = top, .pos = pos });
    }

    fn forStatement(p: *P) Error!u32 {
        const pos = p.t.start;
        try p.next();
        const is_await = p.isKw(.await);
        if (is_await) {
            if (!p.canWait()) return p.unexpected();
            try p.next();
        }
        try p.want(.lparen);
        const s = try p.open(.loop);
        defer p.close(s);
        var head: u32 = NONE;
        p.no_in = true;
        var kind: ?Var.Kind = if (p.isKw(.@"var")) .@"var" else if (p.isKw(.@"const")) .@"const" else null;
        if (p.isKw(.let)) {
            // (`let` may be a name)
            const sv = p.save();
            try p.next();
            if ((p.is(.ident) and !p.isKw(.of) and !p.isKw(.in)) or p.is(.lbracket) or p.is(.lbrace)) kind = .let;
            p.restore(sv);
        }
        if (kind) |k| {
            head = try p.varList(k);
        } else if (!p.is(.semi)) {
            const sv = p.save();
            const at = p.t.start;
            const left = switch (p.t.t) {
                .ident => p.t.escaped or switch (p.t.kw) {
                    .typeof, .void, .delete, .await, .yield, .function, .class => false,
                    else => true,
                },
                .lparen, .lbracket, .lbrace => true,
                else => false,
            };
            const async = p.isKw(.async);
            const let = p.isKw(.let);
            if (left) head = try p.leftSide();
            var target = left and (p.isKw(.of) or p.isKw(.in));
            if (target and p.isKw(.of) and !is_await and p.node(head).k == .ident) {
                if (let) return p.unexpected();
                if (async) {
                    // for (async of => ..;;)
                    const m = p.mark();
                    try p.next();
                    target = !p.is(.arrow);
                    p.back(m);
                    if (target) return p.unexpected();
                }
            }
            if (target) {
                head = try p.toPattern(head);
            } else {
                p.restore(sv);
                head = try p.expression();
                head = try p.add(.{ .k = .expr, .a = head, .pos = at });
            }
        }
        p.no_in = false;
        if (head != NONE and (p.isKw(.of) or p.isKw(.in))) {
            const of = p.isKw(.of);
            if (is_await and !of) return p.unexpected();
            const h = p.node(head).*;
            if (h.k == .vars) {
                if (h.b != 1) return p.l.fail(h.pos, "Invalid left-hand side in for-loop: Must have a single binding.", .{});
                const d = p.node(p.lists.items[h.a]).*;
                const old = !of and !p.cur().flags.strict and h.op == @intFromEnum(Var.Kind.@"var") and p.node(d.a).k == .ident;
                if (d.b != NONE and !old) return p.l.fail(h.pos, "for-in or for-of loop variable declaration may not have an initializer.", .{});
            }
            try p.next();
            const right = if (of) try p.assignment() else try p.expression();
            try p.want(.rparen);
            const body_ = try p.statement(false);
            return p.add(.{ .k = if (of) .for_of else .for_in, .flag = is_await, .a = head, .b = right, .c = body_, .x = s, .pos = pos });
        }
        if (is_await) return p.unexpected();
        try p.want(.semi);
        const test_ = if (p.is(.semi)) NONE else try p.expression();
        try p.want(.semi);
        const step = if (p.is(.rparen)) NONE else try p.expression();
        try p.want(.rparen);
        const body_ = try p.statement(false);
        return p.add(.{ .k = .@"for", .a = head, .b = test_, .c = step, .d = body_, .x = s, .pos = pos });
    }

    fn switchStatement(p: *P) Error!u32 {
        const pos = p.t.start;
        try p.next();
        const on = try p.parens();
        try p.want(.lbrace);
        const s = try p.open(.@"switch");
        const from = p.tmp.n;
        var defaults: u32 = 0;
        while (!try p.eat(.rbrace)) {
            const at = p.t.start;
            var test_: u32 = NONE;
            if (try p.eatKw(.case)) test_ = try p.expression() else {
                try p.wantKw(.default);
                defaults += 1;
                if (defaults > 1) return p.l.fail(at, "More than one default clause in switch statement", .{});
            }
            try p.want(.colon);
            const inner = p.tmp.n;
            while (!p.is(.rbrace) and !p.isKw(.case) and !p.isKw(.default)) {
                if (p.is(.eof)) return p.unexpected();
                try p.push(try p.statement(true));
            }
            const l = try p.pop(inner);
            try p.push(try p.add(.{ .k = .case, .a = test_, .b = l[0], .c = l[1], .pos = at }));
        }
        const l = try p.pop(from);
        p.close(s);
        return p.add(.{ .k = .@"switch", .a = on, .b = l[0], .c = l[1], .x = s, .pos = pos });
    }

    fn tryStatement(p: *P) Error!u32 {
        const pos = p.t.start;
        try p.next();
        var n = Node{ .k = .@"try", .pos = pos };
        n.a = try p.block(.block);
        if (try p.eatKw(.@"catch")) {
            const s = try p.open(.@"catch");
            n.x = s;
            if (try p.eat(.lparen)) {
                const first = p.vars.n;
                n.b = try p.binding(.@"catch");
                // (only a single name may be declared again with var)
                if (p.node(n.b).k != .ident) for (p.vars.items[first..p.vars.n]) |*v| {
                    if (v.kind != .@"catch") continue;
                    v.kind = .let;
                    v.ready = p.prev_end;
                };
                if (p.ts) try p.annotation();
                try p.want(.rparen);
            }
            n.c = try p.block(.block);
            p.close(s);
        }
        if (try p.eatKw(.finally)) n.d = try p.block(.block);
        if (n.c == NONE and n.d == NONE) return p.l.fail(p.t.start, "Missing catch or finally after try", .{});
        return p.add(n);
    }

    // ── Modules ─────────────────────────────────────────────────────────────

    fn moduleName(p: *P) Error!*String {
        if (!p.is(.string)) return p.unexpected();
        const s = try strings.intern(p.vm, p.t.v.asStr());
        try p.next();
        // Attributes: import x from "y" with { type: "json" }
        if (p.isKw(.with) and !p.t.nl) {
            try p.next();
            _ = try p.objectLiteral();
        }
        return s;
    }
    fn exportName(p: *P) Error!*String {
        if (!p.is(.ident) and !p.is(.string)) return p.unexpected();
        const s = try strings.intern(p.vm, p.t.v.asStr());
        try p.next();
        return s;
    }
    fn importStatement(p: *P, pos: u32) Error!u32 {
        const first = p.imports.n;
        const none = try p.add(.{ .k = .empty, .pos = pos });
        const nobody = p.vm.empty;
        if (p.ts and p.word("type")) {
            const s = p.save();
            try p.next();
            if (p.is(.lbrace) or p.is(.mul) or (p.is(.ident) and !p.isKw(.from))) {
                p.ts = false;
                defer p.ts = true;
                _ = try p.importStatement(pos);
                p.imports.n = first;
                return p.gone(s, pos);
            }
            p.restore(s);
        }
        if (p.is(.string)) {
            const from = try p.moduleName();
            _ = try p.imports.add(p.arena, .{ .from = from, .name = null, .local = null, .pos = pos });
            try p.semicolon();
            return none;
        }
        if (p.is(.ident)) {
            const name = p.t.v.asStr();
            try p.checkName();
            try p.next();
            _ = try p.declare(name, .import, 0);
            if (p.ts and p.is(.assign)) {
                if (!p.reading) return p.l.fail(pos, "import .. = is not supported: use import .. from", .{});
                try p.next();
                _ = try p.expression();
                try p.semicolon();
                return none;
            }
            _ = try p.imports.add(p.arena, .{ .from = nobody, .name = try p.atom("default"), .local = name, .pos = pos });
            if (try p.eat(.comma)) {} else {
                try p.importEnd(first);
                return none;
            }
        }
        if (try p.eat(.mul)) {
            try p.wantKw(.as);
            const name = p.t.v.asStr();
            if (!p.is(.ident)) return p.unexpected();
            try p.checkName();
            try p.next();
            _ = try p.declare(name, .import, 0);
            _ = try p.imports.add(p.arena, .{ .from = nobody, .name = try p.atom("*"), .local = name, .pos = pos });
        } else {
            try p.want(.lbrace);
            var only_types = false;
            while (!try p.eat(.rbrace)) {
                const drop = try p.typeWord();
                only_types = only_types or drop;
                const plain = p.t;
                const name = try p.exportName();
                var local = name;
                if (p.isKw(.as)) {
                    try p.next();
                    try p.checkName();
                    if (!p.is(.ident)) return p.unexpected();
                    local = try p.exportName();
                } else if (plain.t != .ident or p.badName(plain)) return p.l.fail(plain.start, "Unexpected token in import", .{});
                if (drop) {
                    if (!p.is(.rbrace)) try p.want(.comma);
                    continue;
                }
                _ = try p.declare(local, .import, 0);
                _ = try p.imports.add(p.arena, .{ .from = nobody, .name = name, .local = local, .pos = pos });
                if (!p.is(.rbrace)) try p.want(.comma);
            }
            if (only_types and p.imports.n == first) {
                try p.wantKw(.from);
                _ = try p.moduleName();
                try p.semicolon();
                return none;
            }
        }
        try p.importEnd(first);
        return none;
    }
    fn importEnd(p: *P, first: u32) Error!void {
        try p.wantKw(.from);
        const from = try p.moduleName();
        for (p.imports.items[first..p.imports.n]) |*i| i.from = from;
        for (p.imports.items[first..p.imports.n]) |i| if (i.local) |l| if (l == p.vm.a.eval or l == p.vm.a.arguments) return p.l.fail(i.pos, "Unexpected eval or arguments in strict mode", .{});
        if (first == p.imports.n) _ = try p.imports.add(p.arena, .{ .from = from, .name = null, .local = null, .pos = 0 });
        try p.semicolon();
    }
    fn exportStatement(p: *P) Error!u32 {
        const pos = p.t.start;
        try p.next();
        const none = try p.add(.{ .k = .empty, .pos = pos });
        var only_types = false;
        if (p.ts) {
            const m = p.mark();
            if (p.word("type")) {
                try p.next();
                only_types = p.is(.mul) or p.is(.lbrace);
                if (!only_types) p.back(m);
            } else if (p.isKw(.as)) {
                // export as namespace X
                try p.next();
                try p.next();
                if (!p.is(.ident)) return p.unexpected();
                try p.next();
                try p.semicolon();
                return none;
            } else if (p.is(.assign) or p.isKw(.import)) {
                if (!p.reading) return p.l.fail(pos, "This kind of export is not supported: use export default or export {{ .. }}", .{});
                if (try p.eatKw(.import)) return p.importStatement(pos);
                try p.next();
                _ = try p.expression();
                try p.semicolon();
                return none;
            }
        }
        if (try p.eat(.mul)) {
            const name = if (try p.eatKw(.as)) try p.exportName() else null;
            try p.wantKw(.from);
            const from = try p.moduleName();
            if (!only_types) _ = try p.exports.add(p.arena, .{ .name = name, .local = null, .from = from, .pos = pos });
            try p.semicolon();
            return none;
        }
        if (try p.eat(.lbrace)) {
            const first = p.exports.n;
            var bad: ?lex.Token = null;
            while (!try p.eat(.rbrace)) {
                const drop = only_types or try p.typeWord();
                if (!p.is(.ident) or p.badName(p.t)) bad = p.t;
                const local = try p.exportName();
                const name = if (try p.eatKw(.as)) try p.exportName() else local;
                if (drop) {
                    if (!p.is(.rbrace)) try p.want(.comma);
                    continue;
                }
                _ = try p.exports.add(p.arena, .{ .name = name, .local = local, .from = null, .pos = pos });
                if (!p.is(.rbrace)) try p.want(.comma);
            }
            if (try p.eatKw(.from)) {
                const from = try p.moduleName();
                for (p.exports.items[first..p.exports.n]) |*e| e.from = from;
            } else if (bad) |t| return p.l.fail(t.start, "Unexpected token '{s}' in export", .{p.l.src[t.start..t.end]});
            try p.semicolon();
            return none;
        }
        if (try p.eatKw(.default)) {
            if (p.ts and p.word("interface")) return p.statement(true);
            if (p.ts and p.word("abstract")) try p.next();
            const star = try p.atom("*default*");
            const at = p.t.start;
            var value: u32 = undefined;
            var local = star;
            var plain = true;
            if (p.isKw(.function) or p.isKw(.class) or p.isKw(.async)) {
                // A declaration when it has a name.
                const s = p.save();
                const st = p.t.kw;
                try p.next();
                if (st == .async and p.isKw(.function)) try p.next();
                _ = try p.eat(.mul);
                const named = p.is(.ident) and !p.t.kw.reserved() and !(st == .async and !std.mem.startsWith(u8, p.l.src[at..], "async function"));
                const name = p.t.v;
                p.restore(s);
                if (named) {
                    plain = false;
                    local = name.asStr();
                    value = try p.statement(true);
                    if (p.node(value).k == .empty) return value;
                }
            }
            if (plain) {
                const v = try p.declare(star, .let, 0);
                const id = try p.ident(star, at);
                value = try p.assignment();
                const e = p.node(value);
                if (e.k == .func or e.k == .class) p.nameAs(value, try p.atom("default"));
                _ = try p.eat(.semi);
                p.vars.items[v].ready = p.prev_end;
                const from = p.tmp.n;
                try p.push(try p.add(.{ .k = .decl, .a = id, .b = value, .pos = at }));
                const l = try p.pop(from);
                value = try p.add(.{ .k = .vars, .op = @intFromEnum(Var.Kind.let), .a = l[0], .b = l[1], .pos = pos });
            }
            _ = try p.exports.add(p.arena, .{ .name = try p.atom("default"), .local = local, .from = null, .pos = pos });
            return value;
        }
        const first = p.vars.n;
        if (!p.ts and !(p.isKw(.@"var") or p.isKw(.let) or p.isKw(.@"const") or p.isKw(.function) or p.isKw(.class) or p.isKw(.async))) return p.unexpected();
        const s = try p.statement(true);
        const n = p.node(s);
        if (!p.ts and n.k != .vars and n.k != .func_decl) return p.l.fail(pos, "Unexpected token 'export'", .{});
        const count = p.vars.n;
        for (first..count) |i| {
            const v = p.vars.items[i];
            if (v.scope != 0) continue;
            if (n.k == .func_decl and v.of != n.a) continue;
            if (n.k == .vars and @intFromEnum(v.kind) != n.op) continue;
            _ = try p.exports.add(p.arena, .{ .name = v.name, .local = v.name, .from = null, .pos = pos });
        }
        return s;
    }

    // ── Functions and classes ───────────────────────────────────────────────

    /// From the parameters on.
    fn function(p: *P, flags0: val.CodeFlags, from: u32, name: Value, own_name: bool) Error!u32 {
        var flags = flags0;
        flags.strict = p.cur().flags.strict or flags.strict;
        const may_sig = p.may_sig;
        p.may_sig = false;
        var outer: u32 = NONE;
        if (own_name) {
            outer = try p.open(.name);
        }
        const f = try p.openFunc(flags, from);
        if (own_name) {
            p.scopes.items[outer].func = f;
            p.funcs.items[f].name_scope = outer;
            _ = try p.declare(name.asStr(), .fn_name, outer);
        }
        p.funcs.items[f].name = name;
        const no_in = p.no_in;
        const cond = p.cond;
        const first = p.props.n;
        const in_params = p.in_params;
        p.in_params = false;
        defer p.in_params = in_params;
        p.no_in = false;
        p.cond = false;
        if (p.ts and p.isAngle()) try p.typeParams();
        try p.want(.lparen);
        try p.params(f, .rparen);
        if (p.ts and try p.eat(.colon)) try p.returnType();
        const props = p.props.items[first..p.props.n];
        if (props.len > 0 and !flags.class) return p.l.fail(from, "A parameter property is only allowed in a constructor", .{});
        if (may_sig and !p.is(.lbrace)) p.no_body = true else try p.body(f, props);
        p.props.n = first;
        p.no_in = no_in;
        p.cond = cond;
        p.closeFunc(f);
        if (own_name) p.close(outer);
        return f;
    }
    fn params(p: *P, f: u32, end: T) Error!void {
        const from = p.tmp.n;
        const in_params = p.in_params;
        p.in_params = true;
        defer p.in_params = in_params;
        const first_var = p.vars.n;
        const first_node = p.nodes.n;
        var length: u16 = 0;
        var simple = true;
        var counting = true;
        while (!p.is(end)) {
            try p.decorators();
            const field = p.ts and try p.paramWords();
            if (p.ts and p.tmp.n == from and p.isKw(.this)) {
                try p.next();
                try p.annotation();
                if (!p.is(end)) try p.want(.comma);
                continue;
            }
            const pos = p.t.start;
            const first = p.vars.n;
            const i = p.tmp.n - from;
            if (try p.eat(.ellipsis)) {
                const rest = try p.binding(.param);
                if (p.ts) try p.annotation();
                try p.push(try p.add(.{ .k = .pat_rest, .a = rest, .pos = pos }));
                p.set(first, f);
                simple = false;
                if (!p.is(end)) return p.l.fail(p.t.start, "Rest parameter must be last formal parameter", .{});
                break;
            }
            const target = try p.binding(.param);
            if (p.ts) {
                _ = try p.eat(.question);
                try p.annotation();
                if (field) {
                    if (p.node(target).k != .ident) return p.l.fail(pos, "A parameter property needs a name", .{});
                    _ = try p.props.add(p.arena, p.node(target).v.asStr());
                }
            }
            const b = if (try p.eat(.assign)) try p.withDefault(target, pos) else target;
            const n = p.node(b);
            const direct = n.k == .ident or (n.k == .pat_default and p.node(n.a).k == .ident);
            if (direct) p.vars.items[first].of = i;
            if (n.k != .ident) simple = false;
            if (n.k == .pat_default) counting = false;
            if (counting) length += 1;
            p.set(first, f);
            try p.push(b);
            if (!p.is(end)) try p.want(.comma);
        }
        try p.want(end);
        const l = try p.pop(from);
        const x = &p.funcs.items[f];
        x.params = l[0];
        x.n_params = l[1];
        x.length = length;
        x.flags.simple_params = simple;
        if (simple) {
            for (p.vars.items[first_var..p.vars.n]) |*v| v.ready = 0;
        } else if (p.funcs.n > f + 1 or p.scopes.items[p.scope].eval or p.namesArguments(first_node)) {
            // Functions among the parameters do not see the body's variables,
            // and `arguments` is not one that the body declares.
            const s = try p.open(.body);
            p.funcs.items[f].body_scope = s;
        }
    }
    fn namesArguments(p: *P, first: u32) bool {
        for (p.nodes.items[first..p.nodes.n]) |*n| if (n.k == .ident and n.v.asStr() == p.vm.a.arguments) return true;
        return false;
    }
    /// The parameters since `first` have their values from here on.
    fn set(p: *P, first: u32, f: u32) void {
        for (p.vars.items[first..p.vars.n]) |*v| if (v.kind == .param and v.func == f) {
            v.ready = p.prev_end;
        };
    }
    /// `props`: parameters that are fields too.
    fn body(p: *P, f: u32, props: []const *String) Error!void {
        const from = p.tmp.n;
        if (!p.is(.lbrace)) return p.unexpected();
        const labels = p.first_label;
        p.first_label = p.labels.n;
        defer p.first_label = labels;
        const in_params = p.in_params;
        p.in_params = false;
        defer p.in_params = in_params;
        const strict = p.funcs.items[f].flags.strict;
        try p.next();
        try p.directives(f);
        if (!strict and p.funcs.items[f].flags.strict) try p.strictNames(f);
        const derived = p.funcs.items[f].flags.derived;
        var left = props.len > 0 and derived;
        if (props.len > 0 and !derived) try p.setProps(props);
        while (!p.is(.rbrace)) {
            if (p.is(.eof)) return p.unexpected();
            const s = try p.statement(true);
            try p.push(s);
            if (left and p.node(s).k == .expr and p.node(p.node(s).a).k == .super_call) {
                try p.setProps(props);
                left = false;
            }
        }
        if (left) return p.l.fail(p.t.start, "A constructor with parameter properties needs a statement super(..)", .{});
        const l = try p.pop(from);
        const x = &p.funcs.items[f];
        x.body = l[0];
        x.n_body = l[1];
        x.to = p.t.end;
        // (its constructor gives `this` at the end)
        if (x.flags.derived) _ = try p.ident(p.vm.a.this, p.t.start);
        // (the token after the brace may be a slash that divides)
        try p.next();
    }

    /// "use strict" in a body counts for the names before it.
    fn strictNames(p: *P, f: u32) Error!void {
        const x = &p.funcs.items[f];
        if (!x.flags.method and x.name.isString() and strictWord(p.nameText(x.name.asStr()))) return p.l.fail(x.from, "Unexpected eval, arguments or reserved word in strict mode", .{});
        var v = p.scopes.items[x.scope].first;
        while (v != NONE) : (v = p.vars.items[v].next) {
            const w = &p.vars.items[v];
            if (w.kind == .param and strictWord(p.nameText(w.name))) return p.l.fail(w.pos, "Unexpected eval, arguments or reserved word in strict mode", .{});
        }
    }
    fn strictWord(s: []const u8) bool {
        inline for (.{ "implements", "interface", "let", "package", "private", "protected", "public", "static", "yield", "eval", "arguments" }) |w| if (std.mem.eql(u8, s, w)) return true;
        return false;
    }

    /// this.a = a
    fn setProps(p: *P, props: []const *String) Error!void {
        const pos = p.t.start;
        for (props) |name| {
            const this = try p.ident(p.vm.a.this, pos);
            const m = try p.add(.{ .k = .member, .a = this, .v = Value.str(name), .pos = pos });
            try p.pushSet(m, try p.ident(name, pos));
        }
    }

    fn funcExpr(p: *P, async: bool, pos: u32) Error!u32 {
        try p.next();
        const gen = try p.eat(.mul);
        var name = Value.undef;
        if (p.is(.ident)) {
            // (its own kind says what the name may be)
            const x = p.cur();
            const flags = x.flags;
            x.flags.async = async;
            x.flags.generator = gen;
            x.flags.arrow = false;
            x.flags.field = false;
            const bad = p.badBinding(p.t, .@"var");
            p.cur().flags = flags;
            if (bad) return p.unexpected();
            name = p.t.v;
            try p.next();
        }
        const f = try p.function(.{ .async = async, .generator = gen }, pos, name, !name.isUndef());
        return p.add(.{ .k = .func, .a = f, .pos = pos });
    }

    /// At a possible arrow function; null when it is something else.
    fn arrow(p: *P, async: bool, pos: u32) Error!?u32 {
        const s = p.save();
        const msg = p.l.message_len;
        const f = try p.openFunc(.{ .arrow = true, .async = async, .strict = p.cur().flags.strict }, pos);
        const no_in = p.no_in;
        const cond = p.cond;
        const props = p.props.n;
        const in_params = p.in_params;
        defer p.in_params = in_params;
        p.cond = false;
        ok: {
            var typed = false;
            if (p.is(.ident)) {
                p.in_params = true;
                const b = p.binding(.param) catch |e| if (e == error.Syntax) break :ok else return e;
                p.in_params = in_params;
                p.vars.items[p.vars.n - 1].of = 0;
                const from = p.tmp.n;
                try p.push(b);
                const l = try p.pop(from);
                const x = &p.funcs.items[f];
                x.params = l[0];
                x.n_params = 1;
                x.length = 1;
            } else {
                p.no_in = false;
                if (!try p.eat(.lparen)) break :ok;
                p.params(f, .rparen) catch |e| if (e == error.Syntax) break :ok else return e;
                p.no_in = no_in;
                if (p.ts and p.is(.colon)) {
                    typed = true;
                    try p.next();
                    p.returnType() catch |e| if (e == error.Syntax) break :ok else return e;
                }
                if (p.props.n != props) break :ok;
            }
            if (!p.is(.arrow) or p.t.nl) break :ok;
            // `=>` and then a slash is a regular expression: the parser reads it.
            try p.next();
            p.in_params = false;
            p.funcs.items[f].begun = true;
            if (p.is(.lbrace)) {
                p.no_in = false;
                try p.body(f, &.{});
                p.no_in = no_in;
            } else {
                const e = try p.assignment();
                p.funcs.items[f].expr = e;
            }
            // a ? (b) : c => d
            if (typed and cond and !p.is(.colon)) break :ok;
            p.cond = cond;
            const to = p.funcs.items[f].to;
            p.closeFunc(f);
            if (to != 0) p.funcs.items[f].to = to;
            return try p.add(.{ .k = .func, .a = f, .pos = pos });
        }
        p.l.message_len = msg;
        p.restore(s);
        return null;
    }

    /// At the name or what follows `class`.
    fn class(p: *P, pos: u32) Error!u32 {
        var name: u32 = NONE;
        const strict = p.cur().flags.strict;
        p.cur().flags.strict = true;
        const s = try p.open(.class);
        if (p.is(.ident) and !p.isKw(.extends) and !(p.ts and p.word("implements"))) {
            const at = p.t.start;
            try p.className();
            const v = try p.declare(p.t.v.asStr(), .@"const", s);
            p.vars.items[v].check = true;
            name = try p.ident(p.t.v.asStr(), at);
            try p.next();
        }
        if (p.ts and p.isAngle()) try p.typeParams();
        const base = if (try p.eatKw(.extends)) try p.leftSide() else NONE;
        if (p.ts and p.word("implements")) try p.typeNames();
        p.scopes.items[s].from = p.t.start;
        try p.want(.lbrace);
        const from = p.tmp.n;
        var ctors: u32 = 0;
        while (!try p.eat(.rbrace)) {
            if (try p.eat(.semi)) continue;
            if (p.is(.eof)) return p.unexpected();
            const m = try p.classMember(base != NONE) orelse continue;
            const n = p.node(m).*;
            if (n.b != NONE and p.node(n.b).k == .func and p.funcs.items[p.node(n.b).a].flags.class) {
                ctors += 1;
                if (ctors > 1) return p.l.fail(n.pos, "A class may only have one constructor", .{});
            }
            try p.onlyOnce(from, n);
            try p.push(m);
        }
        const l = try p.pop(from);
        p.close(s);
        p.cur().flags.strict = strict;
        return p.add(.{ .k = .class, .a = name, .b = base, .c = l[0], .d = l[1], .x = s, .pos = pos });
    }

    fn className(p: *P) Error!void {
        const x = p.cur();
        const strict = x.flags.strict;
        x.flags.strict = true;
        const bad = p.badBinding(p.t, .class);
        p.cur().flags.strict = strict;
        if (bad) return p.unexpected();
    }
    /// A private name is declared once, or as a pair of get and set.
    fn onlyOnce(p: *P, from: u32, n: Node) Error!void {
        const name = p.privateName(n) orelse return;
        const get = @intFromEnum(PropOp.get);
        const set_ = @intFromEnum(PropOp.set);
        if (std.mem.eql(u8, p.nameText(name), "#constructor")) return p.l.fail(n.pos, "Classes may not have a private field named '#constructor'", .{});
        for (p.tmp.items[from..p.tmp.n]) |i| {
            const o = p.node(i).*;
            const other = p.privateName(o) orelse continue;
            if (other != name) continue;
            if (o.flag == n.flag and ((o.op == get and n.op == set_) or (o.op == set_ and n.op == get))) continue;
            return p.l.fail(n.pos, "Identifier '{s}' has already been declared", .{p.nameText(name)});
        }
    }
    fn privateName(p: *P, n: Node) ?*String {
        if (n.a == NONE or n.computed or p.node(n.a).k != .ident) return null;
        return p.node(n.a).v.asStr();
    }

    fn keyFollows(p: *const P) bool {
        return switch (p.t.t) {
            .lparen, .assign, .semi, .rbrace, .comma, .colon, .eof => false,
            .lt, .question, .not => !p.ts,
            else => true,
        };
    }

    /// Null: one that is only there for the types.
    fn classMember(p: *P, derived: bool) Error!?u32 {
        const before = p.save();
        try p.decorators();
        const pos = p.t.start;
        var drop = p.ts and try p.memberWords();
        var n = Node{ .k = .member_def, .op = @intFromEnum(PropOp.method), .pos = pos };
        var flags = val.CodeFlags{ .method = true, .strict = true };
        const inner = val.CodeFlags{ .method = true, .strict = true, .field = true };
        const in_params = p.in_params;
        p.in_params = false;
        defer p.in_params = in_params;
        // Words that may be names or say something.
        if (p.isKw(.static)) {
            const s = p.save();
            try p.next();
            if (p.is(.lbrace)) {
                const f = try p.openFunc(inner, pos);
                try p.body(f, &.{});
                p.closeFunc(f);
                n.op = @intFromEnum(PropOp.static_block);
                n.flag = true;
                n.b = try p.add(.{ .k = .func, .a = f, .pos = pos });
                return try p.add(n);
            }
            if (p.keyFollows()) n.flag = true else p.restore(s);
        }
        if (p.ts) {
            if (n.flag and try p.memberWords()) drop = true;
            if (p.is(.lbracket)) {
                // [key: string]: T
                const m = p.mark();
                try p.next();
                if (p.is(.ident)) try p.next();
                if (p.is(.colon)) {
                    try p.annotation();
                    try p.want(.rbracket);
                    try p.annotation();
                    try p.semicolon();
                    p.forget(before);
                    return null;
                }
                p.back(m);
            }
        }
        if (p.isKw(.async)) {
            const s = p.save();
            try p.next();
            if (p.keyFollows() and !p.t.nl) flags.async = true else p.restore(s);
        }
        if (try p.eat(.mul)) flags.generator = true;
        if (p.isKw(.get) or p.isKw(.set)) {
            const op: PropOp = if (p.isKw(.get)) .get else .set;
            const s = p.save();
            try p.next();
            if (p.keyFollows() and !p.is(.mul)) n.op = @intFromEnum(op) else p.restore(s);
        }
        const key_token = p.t;
        if (p.is(.private)) {
            const name = p.t.v.asStr();
            // One declaration for a pair of get and set.
            var v = p.scopes.items[p.scope].first;
            while (v != NONE and p.vars.items[v].name != name) v = p.vars.items[v].next;
            if (v == NONE) _ = try p.declare(name, .@"const", p.scope);
            n.a = try p.ident(name, pos);
            try p.next();
        } else n.a = try p.propKey(&n.computed);
        if (p.ts and (p.is(.question) or p.is(.not))) try p.next();
        const named = !n.computed and key_token.t != .private and (key_token.t == .ident or key_token.t == .string);
        const like_ctor = named and key_token.v.asStr().chars().eql(p.vm.a.constructor.chars());
        const proto_ = n.flag and named and key_token.v.asStr().chars().eql(p.vm.a.prototype.chars());
        if (proto_) return p.l.fail(pos, "Classes may not have a static property named 'prototype'", .{});
        if (p.is(.lparen) or (p.ts and p.isAngle())) {
            const is_ctor = !n.flag and like_ctor;
            if (is_ctor) {
                if (n.op != @intFromEnum(PropOp.method) or flags.async or flags.generator) return p.l.fail(pos, "Class constructor may not be an accessor, a generator or async", .{});
                flags.class = true;
                flags.derived = derived;
            }
            p.may_sig = p.ts;
            const f = try p.function(flags, pos, if (n.computed or is_ctor) Value.undef else p.node(n.a).v, false);
            if (p.no_body or drop) {
                if (p.no_body) try p.semicolon();
                p.no_body = false;
                p.forget(before);
                return null;
            }
            try p.accessorParams(n.op, f, pos);
            n.b = try p.add(.{ .k = .func, .a = f, .pos = pos });
            return try p.add(n);
        }
        if (like_ctor) return p.l.fail(pos, "Classes may not have a field named 'constructor'", .{});
        if (n.op != @intFromEnum(PropOp.method) or flags.async or flags.generator) return p.unexpected();
        n.op = @intFromEnum(PropOp.field);
        if (p.ts) try p.annotation();
        if (try p.eat(.assign)) {
            const f = try p.openFunc(inner, p.t.start);
            const e = try p.assignment();
            if (!n.computed) p.nameAs(e, if (key_token.t == .number) p.vm.empty else p.node(n.a).v.asStr());
            p.funcs.items[f].expr = e;
            p.closeFunc(f);
            n.b = try p.add(.{ .k = .func, .a = f, .pos = pos });
        }
        try p.semicolon();
        if (drop) {
            p.forget(before);
            return null;
        }
        return try p.add(n);
    }

    fn accessorParams(p: *P, op: u8, f: u32, pos: u32) Error!void {
        const x = p.funcs.items[f];
        if (op == @intFromEnum(PropOp.get) and x.n_params != 0) return p.l.fail(pos, "Getter must not have any formal parameters.", .{});
        if (op == @intFromEnum(PropOp.set) and (x.n_params != 1 or p.node(p.list(x.params, 1)[0]).k == .pat_rest)) return p.l.fail(pos, "Setter must have exactly one formal parameter.", .{});
    }

    // ── Expressions ─────────────────────────────────────────────────────────

    /// Gives a function or class without a name that of its variable.
    fn nameIt(p: *P, value: u32, target: u32) void {
        const t = p.node(target);
        if (t.k == .ident) p.nameAs(value, t.v.asStr());
    }
    fn nameAs(p: *P, value: u32, name: *String) void {
        const v = p.node(value);
        if (v.k == .func) {
            const f = &p.funcs.items[v.a];
            if (f.name.isUndef()) f.name = Value.str(name);
        } else if (v.k == .class and v.a == NONE and v.v.isUndef()) v.v = Value.str(name);
    }

    pub fn expression(p: *P) Error!u32 {
        const pos = p.t.start;
        const first = try p.assignment();
        if (!p.is(.comma)) return first;
        const from = p.tmp.n;
        try p.push(first);
        while (try p.eat(.comma)) try p.push(try p.assignment());
        const l = try p.pop(from);
        return p.add(.{ .k = .seq, .a = l[0], .b = l[1], .pos = pos });
    }

    /// A word that cannot be the name of a variable here.
    fn badName(p: *P, t: lex.Token) bool {
        if (t.kw.reserved()) return true;
        const x = p.cur().flags;
        // An arrow function's parameters belong to what is around it.
        const around = if (x.arrow and p.in_params and p.cur().parent != NONE) p.funcs.items[p.cur().parent].flags else x;
        switch (t.kw) {
            .yield => return x.strict or x.generator or around.generator,
            .await => return x.async or around.async or p.is_module or p.inField(),
            .let, .static => return x.strict,
            .none => {
                if (!x.strict or t.t != .ident) return false;
                const w = t.v.asStr();
                return w.len >= 6 and w.len <= 10 and strictWord(p.nameText(w));
            },
            else => return false,
        }
    }
    /// In a static block, or the parameters of an arrow function in one.
    fn inField(p: *P) bool {
        var f = p.func;
        while (p.funcs.items[f].flags.arrow and !p.funcs.items[f].begun and p.funcs.items[f].parent != NONE) f = p.funcs.items[f].parent;
        return p.funcs.items[f].flags.field;
    }
    fn badBinding(p: *P, t: lex.Token, kind: Var.Kind) bool {
        if ((t.kw == .eval or t.kw == .arguments) and p.cur().flags.strict) return true;
        if (t.kw == .let and (kind == .let or kind == .@"const" or kind == .class)) return true;
        return p.badName(t);
    }
    fn checkName(p: *P) Error!void {
        if (p.badName(p.t)) return p.unexpected();
    }
    fn checkBinding(p: *P, kind: Var.Kind) Error!void {
        if (!p.badBinding(p.t, kind)) return;
        if (p.t.kw == .eval or p.t.kw == .arguments) return p.l.fail(p.t.start, "Unexpected eval or arguments in strict mode", .{});
        return p.unexpected();
    }
    /// What may stand left of `=`.
    fn isTarget(p: *P, i: u32) bool {
        const n = p.node(i);
        return switch (n.k) {
            .member, .index, .private, .super_member, .super_index => true,
            .ident => {
                const name = n.v.asStr();
                if (name == p.vm.a.this) return false;
                return !(p.cur().flags.strict and (name == p.vm.a.eval or name == p.vm.a.arguments));
            },
            else => false,
        };
    }
    fn canWait(p: *P) bool {
        return (p.cur().flags.async or (p.top_await and p.func == p.main)) and !p.in_params;
    }

    pub fn assignment(p: *P) Error!u32 {
        try p.enter();
        defer p.depth -= 1;
        const pos = p.t.start;
        if (p.is(.ident) and !p.t.escaped) {
            if (p.t.kw == .yield and p.cur().flags.generator) {
                if (p.in_params) return p.l.fail(pos, "Yield expression not allowed in formal parameter", .{});
                return p.yield();
            }
            if (p.t.kw == .async) {
                const s = p.save();
                try p.next();
                if (!p.t.nl and (p.is(.lparen) or (p.is(.ident) and !p.t.kw.reserved()))) {
                    if (try p.arrow(true, pos)) |a| return a;
                } else if (p.ts and !p.t.nl and p.isAngle()) {
                    if (try p.genericArrow(true, pos)) |a| return a;
                }
                p.restore(s);
            }
            if (!p.t.kw.reserved()) {
                // name => ..
                var i = p.l.i;
                while (i < p.l.src.len and (p.l.src[i] == ' ' or p.l.src[i] == '\t')) i += 1;
                if (std.mem.startsWith(u8, p.l.src[i..], "=>")) if (try p.arrow(false, pos)) |a| return a;
            }
        } else if (p.is(.lparen)) {
            if (try p.arrow(false, pos)) |a| return a;
        } else if (p.ts and p.is(.lt)) {
            if (try p.genericArrow(false, pos)) |a| return a;
        }
        const left = try p.conditional();
        const op = p.t.t;
        if (@intFromEnum(op) < @intFromEnum(T.assign)) return left;
        const n = p.node(left).*;
        var target = left;
        if (op == .assign and (n.k == .array or n.k == .object) and !n.paren) {
            target = try p.toPattern(left);
        } else if (!p.isTarget(left))
            return p.l.fail(pos, "Invalid left-hand side in assignment", .{});
        try p.next();
        const right = try p.assignment();
        if (!n.paren) p.nameIt(right, target);
        return p.add(.{ .k = .assign, .op = @intFromEnum(op), .a = target, .b = right, .pos = pos });
    }

    fn yield(p: *P) Error!u32 {
        const pos = p.t.start;
        try p.next();
        if (p.t.nl or switch (p.t.t) {
            .rparen, .rbracket, .rbrace, .comma, .semi, .colon, .eof => true,
            else => p.isKw(.in) or p.isKw(.of),
        }) return p.add(.{ .k = .yield, .pos = pos });
        const star = try p.eat(.mul);
        return p.add(.{ .k = .yield, .flag = star, .a = try p.assignment(), .pos = pos });
    }

    /// A literal that turns out to be the target of an assignment.
    fn toPattern(p: *P, i: u32) Error!u32 {
        const n = p.node(i).*;
        if (@frameAddress() < p.vm.stack_low) return p.l.fail(n.pos, "Too much nesting", .{});
        switch (n.k) {
            .ident, .member, .index, .private, .super_member, .super_index => if (!p.isTarget(i)) return p.badTarget(n.pos),
            .pat_array, .pat_object => if (n.paren) return p.badTarget(n.pos),
            .hole => {},
            .assign => {
                if (n.op != @intFromEnum(T.assign) or n.paren) return p.badTarget(n.pos);
                const t = try p.toPattern(n.a);
                p.node(i).* = .{ .k = .pat_default, .a = t, .b = n.b, .pos = n.pos, .end = n.end };
            },
            .pat_default => if (!p.isTarget(n.a)) return p.badTarget(n.pos),
            .spread => {
                // (a comma after it, or a value for when there is none)
                if (n.flag or p.node(n.a).k == .assign) return p.badTarget(n.pos);
                const t = try p.toPattern(n.a);
                p.node(i).* = .{ .k = .pat_rest, .a = t, .pos = n.pos, .end = n.end };
            },
            .array => {
                if (n.paren) return p.badTarget(n.pos);
                for (p.list(n.a, n.b), 1..) |e, k| {
                    if (p.node(e).k == .spread and k < n.b) return p.badTarget(n.pos);
                    _ = try p.toPattern(e);
                }
                p.node(i).k = .pat_array;
            },
            .object => {
                if (n.paren) return p.badTarget(n.pos);
                for (p.list(n.a, n.b), 1..) |e, k| {
                    const m = p.node(e).*;
                    if (m.op == @intFromEnum(PropOp.spread)) {
                        if (k < n.b or m.flag or !p.isTarget(m.b)) return p.badTarget(m.pos);
                        const t = try p.toPattern(m.b);
                        p.node(e).* = .{ .k = .pat_rest, .a = t, .pos = n.pos, .end = n.end };
                        continue;
                    }
                    if (m.op != @intFromEnum(PropOp.init) and m.op != @intFromEnum(PropOp.shorthand)) return p.badTarget(m.pos);
                    _ = try p.toPattern(m.b);
                }
                p.node(i).k = .pat_object;
            },
            else => return p.badTarget(n.pos),
        }
        return i;
    }
    fn badTarget(p: *P, pos: u32) Error {
        return p.l.fail(pos, "Invalid destructuring assignment target", .{});
    }

    fn conditional(p: *P) Error!u32 {
        const pos = p.t.start;
        const test_ = try p.binary(0);
        if (!p.is(.question)) return test_;
        try p.next();
        const no_in = p.no_in;
        const cond = p.cond;
        p.no_in = false;
        p.cond = p.ts;
        const a = try p.assignment();
        p.no_in = no_in;
        p.cond = cond;
        try p.want(.colon);
        const b = try p.assignment();
        return p.add(.{ .k = .cond, .a = test_, .b = a, .c = b, .pos = pos });
    }

    fn precedence(p: *const P) u8 {
        return switch (p.t.t) {
            .nullish => 1,
            .lor => 2,
            .land => 3,
            .bor => 4,
            .bxor => 5,
            .band => 6,
            .eq, .ne, .seq, .sne => 7,
            .lt, .gt, .le, .ge => 8,
            .ident => if (p.isKw(.instanceof) or (p.isKw(.in) and !p.no_in)) 8 else 0,
            .shl, .shr, .ushr => 9,
            .add, .sub => 10,
            .mul, .div, .mod => 11,
            .pow => 12,
            else => 0,
        };
    }
    /// Operators `in` and `instanceof` as tokens of a binary node.
    pub const op_in = 200;
    pub const op_instanceof = 201;

    fn binary(p: *P, min: u8) Error!u32 {
        const pos = p.t.start;
        var left: u32 = undefined;
        if (p.is(.private)) {
            if (min >= 8) return p.unexpected();
            const id = try p.ident(p.t.v.asStr(), pos);
            try p.next();
            if (!p.isKw(.in)) return p.unexpected();
            try p.next();
            left = try p.add(.{ .k = .private_in, .a = id, .b = try p.binary(9), .pos = pos });
        } else left = try p.unary();
        while (true) {
            if (p.ts and min < 8 and !p.t.nl and (p.isKw(.as) or p.word("satisfies"))) {
                try p.next();
                if (!try p.eatKw(.@"const")) try p.ty();
                continue;
            }
            const pr = p.precedence();
            if (pr == 0 or pr <= min) return left;
            const op: u8 = if (p.t.t == .ident) (if (p.isKw(.in)) op_in else op_instanceof) else @intFromEnum(p.t.t);
            const at = p.t.start;
            const kind: K = if (pr <= 3) .logical else .binary;
            if (pr == 12 and !p.node(left).paren and (p.node(left).k == .unary or (p.node(left).k == .value and p.node(left).flag)))
                return p.l.fail(at, "Unary operator used immediately before exponentiation expression. Parenthesis must be used to disambiguate operator precedence", .{});
            try p.next();
            // (** binds to the right)
            const right = try p.binary(if (pr == 12) 11 else pr);
            if (kind == .logical) for ([_]u32{ left, right }) |s| {
                const m = p.node(s);
                if (m.k == .logical and !m.paren and (m.op == @intFromEnum(T.nullish)) != (op == @intFromEnum(T.nullish))) return p.l.fail(at, "?? cannot be mixed with && and || without parentheses", .{});
            };
            left = try p.add(.{ .k = kind, .op = op, .a = left, .b = right, .pos = pos });
        }
    }

    pub const U = enum(u8) { neg, plus, not, tilde, typeof, void, delete };

    fn unary(p: *P) Error!u32 {
        try p.enter();
        defer p.depth -= 1;
        const pos = p.t.start;
        const op: U = switch (p.t.t) {
            .sub => .neg,
            .add => .plus,
            .not => .not,
            .tilde => .tilde,
            .lt => if (p.ts and !p.jsx) {
                // <T>value
                try p.openAngle();
                if (!try p.eatKw(.@"const")) try p.ty();
                try p.closeAngle();
                try p.after();
                return p.unary();
            } else return p.postfix(),
            .inc, .dec => {
                const op = p.t.t;
                try p.next();
                const a = try p.unary();
                try p.checkTarget(a, pos, "prefix");
                return p.add(.{ .k = .update, .op = @intFromEnum(op), .flag = true, .a = a, .pos = pos });
            },
            .ident => if (p.t.escaped) return p.postfix() else switch (p.t.kw) {
                .typeof => .typeof,
                .void => .void,
                .delete => .delete,
                .await => {
                    if (p.cur().flags.async or (p.top_await and p.func == p.main)) {
                        if (p.in_params) return p.l.fail(pos, "Illegal await-expression in formal parameters of async function", .{});
                        try p.next();
                        return p.add(.{ .k = .await, .a = try p.unary(), .pos = pos });
                    }
                    const s = p.save();
                    try p.next();
                    const named = p.is(.ident) and !p.t.nl and !p.t.kw.reserved();
                    p.restore(s);
                    if (named) return p.l.fail(pos, "await is only valid in async functions and the top level bodies of modules", .{});
                    return p.postfix();
                },
                else => return p.postfix(),
            },
            else => return p.postfix(),
        };
        try p.next();
        const a = try p.unary();
        if (op == .delete) try p.checkDelete(a, pos);
        // -5 is a number.
        const n = p.node(a);
        if (op == .neg and n.k == .value and n.v.isNumber() and !n.paren) {
            n.v = Value.num(-n.v.asNum());
            n.flag = true;
            n.pos = pos;
            return a;
        }
        return p.add(.{ .k = .unary, .op = @intFromEnum(op), .a = a, .pos = pos });
    }
    fn checkDelete(p: *P, a: u32, pos: u32) Error!void {
        const n = p.node(a).*;
        const m = if (n.k == .chain) p.node(n.a).* else n;
        if (m.k == .private) return p.l.fail(pos, "Private fields can not be deleted", .{});
        if (m.k == .ident and m.v.asStr() != p.vm.a.this and p.cur().flags.strict) return p.l.fail(pos, "Delete of an unqualified identifier in strict mode.", .{});
    }
    fn checkTarget(p: *P, a: u32, pos: u32, how: []const u8) Error!void {
        if (!p.isTarget(a)) return p.l.fail(pos, "Invalid left-hand side expression in {s} operation", .{how});
    }
    fn postfix(p: *P) Error!u32 {
        const pos = p.t.start;
        const a = try p.leftSide();
        if ((p.is(.inc) or p.is(.dec)) and !p.t.nl) {
            try p.checkTarget(a, pos, "postfix");
            const op = p.t.t;
            try p.next();
            return p.add(.{ .k = .update, .op = @intFromEnum(op), .a = a, .pos = pos });
        }
        return a;
    }

    fn args(p: *P) Error![2]u32 {
        const no_in = p.no_in;
        const cond = p.cond;
        p.no_in = false;
        p.cond = false;
        defer p.no_in = no_in;
        defer p.cond = cond;
        const from = p.tmp.n;
        while (!p.is(.rparen)) {
            const pos = p.t.start;
            if (try p.eat(.ellipsis)) {
                try p.push(try p.add(.{ .k = .spread, .a = try p.assignment(), .pos = pos }));
            } else try p.push(try p.assignment());
            if (!p.is(.rparen) and !try p.eat(.comma)) return p.l.fail(p.t.start, "missing ) after argument list", .{});
        }
        try p.next();
        return p.pop(from);
    }

    fn leftSide(p: *P) Error!u32 {
        const pos = p.t.start;
        var e: u32 = undefined;
        var chain = false;
        if (p.isKw(.new)) {
            e = try p.newExpr();
        } else if (p.isKw(.super)) {
            try p.next();
            if (try p.eat(.lparen)) {
                const l = try p.args();
                e = try p.add(.{ .k = .super_call, .a = l[0], .b = l[1], .c = p.scope, .pos = pos });
            } else if (try p.eat(.dot)) {
                if (!p.is(.ident)) return p.unexpected();
                const name = p.t.v;
                try p.next();
                e = try p.add(.{ .k = .super_member, .v = name, .c = p.scope, .pos = pos });
            } else {
                try p.want(.lbracket);
                const i = try p.expression();
                try p.want(.rbracket);
                e = try p.add(.{ .k = .super_index, .a = i, .c = p.scope, .pos = pos });
            }
            try p.special(e);
        } else if (p.isKw(.import)) {
            if (try p.importMeta(pos)) |m| {
                e = m;
            } else {
                try p.want(.lparen);
                const no_in = p.no_in;
                p.no_in = false;
                const a = try p.assignment();
                var b: u32 = NONE;
                if (try p.eat(.comma)) {
                    if (!p.is(.rparen)) b = try p.assignment();
                    _ = try p.eat(.comma);
                }
                p.no_in = no_in;
                try p.want(.rparen);
                e = try p.add(.{ .k = .import_call, .a = a, .b = b, .pos = pos });
            }
        } else e = try p.primary();
        while (true) switch (p.t.t) {
            .dot, .qdot => {
                const opt = p.is(.qdot);
                chain = chain or opt;
                try p.next();
                if (opt and p.ts and p.isAngle()) try p.typeArgs();
                if (opt and p.is(.lparen)) {
                    try p.next();
                    const l = try p.args();
                    e = try p.add(.{ .k = .call, .flag = true, .a = e, .b = l[0], .c = l[1], .pos = pos });
                    continue;
                }
                if (opt and p.is(.lbracket)) {
                    e = try p.indexed(e, true, pos);
                    continue;
                }
                e = try p.membered(e, opt, pos);
            },
            .lbracket => e = try p.indexed(e, false, pos),
            .lparen => {
                try p.next();
                const l = try p.args();
                const n = p.node(e);
                if (n.k == .ident and !n.paren and !chain and n.v.asStr() == p.vm.a.eval) p.sawEval();
                e = try p.add(.{ .k = .call, .a = e, .b = l[0], .c = l[1], .d = p.scope, .pos = pos });
            },
            .template => {
                if (chain) return p.l.fail(p.t.start, "Invalid tagged template on optional chain", .{});
                e = try p.tagged(e, pos);
            },
            // a! and a<T>
            .not => if (p.ts and !p.t.nl) try p.next() else break,
            .lt, .shl => if (!p.ts or !try p.callTypes()) break,
            else => break,
        };
        if (chain) e = try p.add(.{ .k = .chain, .a = e, .pos = pos });
        return e;
    }
    fn membered(p: *P, e: u32, opt: bool, pos: u32) Error!u32 {
        if (p.is(.private)) {
            const id = try p.ident(p.t.v.asStr(), p.t.start);
            try p.next();
            return p.add(.{ .k = .private, .flag = opt, .a = e, .b = id, .pos = pos });
        }
        if (!p.is(.ident)) return p.unexpected();
        const name = p.t.v;
        try p.next();
        return p.add(.{ .k = .member, .flag = opt, .a = e, .v = name, .pos = pos });
    }
    fn indexed(p: *P, e: u32, opt: bool, pos: u32) Error!u32 {
        try p.next();
        const no_in = p.no_in;
        const cond = p.cond;
        p.no_in = false;
        p.cond = false;
        const i = try p.expression();
        p.no_in = no_in;
        p.cond = cond;
        try p.want(.rbracket);
        const n = p.node(i);
        // a["name"] is a.name
        if (n.k == .value and n.v.isString() and !opt) {
            const k = try strings.key(p.vm, n.v.asStr());
            if (k.isString()) return p.add(.{ .k = .member, .a = e, .v = k, .pos = pos });
        }
        return p.add(.{ .k = .index, .flag = opt, .a = e, .b = i, .pos = pos });
    }

    fn sawEval(p: *P) void {
        p.saw_eval = true;
        // What it declares needs a place in the function around.
        const o = p.fnScope();
        if (!p.cur().flags.strict and p.scopes.items[o].func != p.main) p.scopes.items[o].dynamic = true;
        var s = p.scope;
        while (s != NONE) : (s = p.scopes.items[s].parent) {
            p.scopes.items[s].eval = true;
            p.funcs.items[p.scopes.items[s].func].has_eval = true;
        }
    }

    /// import.meta, or null (with `import` taken).
    fn importMeta(p: *P, pos: u32) Error!?u32 {
        try p.next();
        if (!try p.eat(.dot)) return null;
        if (!p.isKw(.meta)) return p.unexpected();
        if (!p.is_module and !p.reading) return p.l.fail(pos, "Cannot use 'import.meta' outside a module", .{});
        try p.next();
        return try p.add(.{ .k = .import_meta, .pos = pos });
    }
    fn newExpr(p: *P) Error!u32 {
        try p.enter();
        defer p.depth -= 1;
        const pos = p.t.start;
        try p.next();
        if (try p.eat(.dot)) {
            if (!p.isKw(.target)) return p.unexpected();
            try p.next();
            const id = try p.ident(p.vm.a.@"%new", pos);
            return p.add(.{ .k = .new_target, .a = id, .c = p.scope, .pos = pos });
        }
        var e: u32 = undefined;
        if (p.isKw(.new)) {
            e = try p.newExpr();
        } else if (p.isKw(.import)) {
            e = try p.importMeta(pos) orelse return p.unexpected();
        } else e = try p.primary();
        while (true) switch (p.t.t) {
            .dot => {
                try p.next();
                e = try p.membered(e, false, pos);
            },
            .lbracket => e = try p.indexed(e, false, pos),
            .template => e = try p.tagged(e, pos),
            .not => if (p.ts and !p.t.nl) try p.next() else break,
            .lt, .shl => if (!p.ts or !try p.callTypes()) break,
            else => break,
        };
        if (p.is(.qdot)) return p.l.fail(p.t.start, "Invalid optional chain from new expression", .{});
        var l = [2]u32{ 0, 0 };
        if (try p.eat(.lparen)) l = try p.args();
        return p.add(.{ .k = .new, .a = e, .b = l[0], .c = l[1], .pos = pos });
    }

    /// The hidden variables that super needs, as identifiers behind the node.
    fn special(p: *P, e: u32) Error!void {
        const n = p.node(e).*;
        const this = try p.ident(p.vm.a.this, n.pos);
        const other = try p.ident(if (n.k == .super_call) p.vm.a.@"%fn" else p.vm.a.@"%home", n.pos);
        if (n.k == .super_call) {
            const nt = try p.ident(p.vm.a.@"%new", n.pos);
            p.node(e).x = nt;
        }
        p.node(e).c = this;
        p.node(e).d = other;
    }

    fn tagged(p: *P, tag: u32, pos: u32) Error!u32 {
        const from = p.tmp.n;
        while (true) {
            const t = p.t;
            try p.push(try p.add(.{ .k = .value, .v = if (t.v.isHole()) Value.undef else t.v }));
            try p.push(try p.add(.{ .k = .value, .v = t.v2 }));
            if (t.tail) break;
            try p.next();
            try p.push(try p.expression());
            if (!p.is(.rbrace)) return p.unexpected();
            try p.l.template(&p.t);
        }
        try p.next();
        const l = try p.pop(from);
        return p.add(.{ .k = .tagged, .a = tag, .b = l[0], .c = l[1], .pos = pos });
    }

    fn primary(p: *P) Error!u32 {
        const t = p.t;
        const pos = t.start;
        switch (t.t) {
            .ident => {
                if (!t.escaped) switch (t.kw) {
                    .this => {
                        try p.next();
                        return p.ident(p.vm.a.this, pos);
                    },
                    .null, .true, .false => {
                        try p.next();
                        return p.add(.{ .k = .value, .v = if (t.kw == .null) Value.nil else Value.boolean(t.kw == .true), .pos = pos });
                    },
                    .function => return p.funcExpr(false, pos),
                    .async => {
                        const s = p.save();
                        try p.next();
                        if (p.isKw(.function) and !p.t.nl) return p.funcExpr(true, pos);
                        p.restore(s);
                    },
                    .class => {
                        try p.next();
                        return p.class(pos);
                    },
                    else => {},
                };
                try p.checkName();
                try p.next();
                return p.ident(t.v.asStr(), pos);
            },
            .number => {
                try p.checkOld();
                try p.next();
                return p.add(.{ .k = .value, .v = Value.num(t.num), .pos = pos });
            },
            .bigint => {
                try p.next();
                const v = try @import("bigint.sig").parse(p.vm, t.v.asStr().chars()) orelse return p.unexpected();
                return p.add(.{ .k = .value, .v = v, .pos = pos });
            },
            .string => {
                try p.checkOld();
                try p.next();
                return p.add(.{ .k = .value, .v = t.v, .pos = pos });
            },
            .template => {
                const from = p.tmp.n;
                while (true) {
                    if (p.t.v.isHole()) return p.l.fail(p.t.start, "Invalid escape sequence in template", .{});
                    try p.push(try p.add(.{ .k = .value, .v = p.t.v }));
                    if (p.t.tail) break;
                    try p.next();
                    try p.push(try p.expression());
                    if (!p.is(.rbrace)) return p.unexpected();
                    try p.l.template(&p.t);
                }
                try p.next();
                const l = try p.pop(from);
                return p.add(.{ .k = .template, .a = l[0], .b = l[1], .pos = pos });
            },
            .div, .div_as => {
                try p.l.regex(&p.t);
                const flags = try p.add(.{ .k = .value, .v = p.t.v2 });
                const v = p.t.v;
                try p.next();
                return p.add(.{ .k = .regex, .v = v, .a = flags, .pos = pos });
            },
            .lparen => {
                try p.next();
                const no_in = p.no_in;
                const cond = p.cond;
                p.no_in = false;
                p.cond = false;
                const e = try p.expression();
                p.no_in = no_in;
                p.cond = cond;
                try p.want(.rparen);
                p.node(e).paren = true;
                return e;
            },
            .lbracket => {
                try p.next();
                const no_in = p.no_in;
                const cond = p.cond;
                p.no_in = false;
                p.cond = false;
                defer p.no_in = no_in;
                defer p.cond = cond;
                const from = p.tmp.n;
                while (!p.is(.rbracket)) {
                    if (try p.eat(.comma)) {
                        try p.push(try p.add(.{ .k = .hole }));
                        continue;
                    }
                    const at = p.t.start;
                    if (try p.eat(.ellipsis)) {
                        try p.push(try p.add(.{ .k = .spread, .a = try p.assignment(), .pos = at }));
                        p.node(p.nodes.n - 1).flag = p.is(.comma);
                    } else try p.push(try p.assignment());
                    if (!p.is(.rbracket)) try p.want(.comma);
                }
                try p.next();
                const l = try p.pop(from);
                return p.add(.{ .k = .array, .a = l[0], .b = l[1], .pos = pos });
            },
            .lbrace => return p.objectLiteral(),
            .lt => if (p.jsx) {
                p.l.i = pos;
                const e = try p.element();
                try p.next();
                return e;
            },
            .at => {
                try p.decorators();
                if (!p.isKw(.class)) return p.unexpected();
                return p.primary();
            },
            else => {},
        }
        return p.unexpected();
    }

    fn propKey(p: *P, computed: *bool) Error!u32 {
        const t = p.t;
        const pos = t.start;
        try p.checkOld();
        switch (t.t) {
            .ident, .string => {
                try p.next();
                return p.add(.{ .k = .value, .v = Value.str(try strings.intern(p.vm, t.v.asStr())), .pos = pos });
            },
            .number => {
                try p.next();
                var buf: [32]u8 = undefined;
                return p.add(.{ .k = .value, .v = Value.str(try p.atom(strings.numberText(t.num, &buf))), .pos = pos });
            },
            .bigint => {
                try p.next();
                return p.add(.{ .k = .value, .v = Value.str(try strings.intern(p.vm, t.v.asStr())), .pos = pos });
            },
            .lbracket => {
                computed.* = true;
                try p.next();
                const no_in = p.no_in;
                p.no_in = false;
                const e = try p.assignment();
                p.no_in = no_in;
                try p.want(.rbracket);
                return e;
            },
            else => return p.unexpected(),
        }
    }

    fn objectLiteral(p: *P) Error!u32 {
        const pos = p.t.start;
        try p.want(.lbrace);
        const no_in = p.no_in;
        const cond = p.cond;
        p.no_in = false;
        p.cond = false;
        defer p.no_in = no_in;
        defer p.cond = cond;
        const from = p.tmp.n;
        while (!p.is(.rbrace)) {
            try p.push(try p.property());
            if (!p.is(.rbrace)) try p.want(.comma);
        }
        try p.next();
        const l = try p.pop(from);
        return p.add(.{ .k = .object, .a = l[0], .b = l[1], .pos = pos });
    }
    fn property(p: *P) Error!u32 {
        const pos = p.t.start;
        var n = Node{ .k = .prop, .op = @intFromEnum(PropOp.init), .pos = pos };
        if (try p.eat(.ellipsis)) {
            n.op = @intFromEnum(PropOp.spread);
            n.b = try p.assignment();
            n.flag = p.is(.comma);
            return p.add(n);
        }
        var flags = val.CodeFlags{ .method = true };
        if (p.isKw(.async)) {
            const s = p.save();
            try p.next();
            if (p.keyFollows() and !p.t.nl) flags.async = true else p.restore(s);
        }
        if (try p.eat(.mul)) flags.generator = true;
        var op: PropOp = .method;
        if (!flags.async and !flags.generator and (p.isKw(.get) or p.isKw(.set))) {
            const kind: PropOp = if (p.isKw(.get)) .get else .set;
            const s = p.save();
            try p.next();
            if (p.keyFollows()) op = kind else p.restore(s);
        }
        const name = p.t;
        n.a = try p.propKey(&n.computed);
        if (p.is(.lparen) or (p.ts and p.isAngle())) {
            n.op = @intFromEnum(op);
            const f = try p.function(flags, pos, if (n.computed) Value.undef else p.node(n.a).v, false);
            try p.accessorParams(n.op, f, pos);
            n.b = try p.add(.{ .k = .func, .a = f, .pos = pos });
            return p.add(n);
        }
        if (op != .method or flags.async or flags.generator) return p.unexpected();
        if (try p.eat(.colon)) {
            n.b = try p.assignment();
            if (!n.computed) p.nameAs(n.b, p.node(n.a).v.asStr());
            return p.add(n);
        }
        if (name.t != .ident or n.computed or p.badName(name)) return p.l.fail(name.start, "Unexpected token '{s}'", .{p.l.src[name.start..@min(name.end, name.start + 60)]});
        n.op = @intFromEnum(PropOp.shorthand);
        n.b = try p.ident(name.v.asStr(), pos);
        // { a = 1 } makes sense only as a pattern.
        if (p.is(.assign)) {
            try p.next();
            n.b = try p.withDefault(n.b, pos);
        }
        return p.add(n);
    }

    // ── JSX ─────────────────────────────────────────────────────────────────

    fn react(p: *P, name: []const u8, pos: u32) Error!u32 {
        const r = try p.ident(try p.atom("React"), pos);
        return p.add(.{ .k = .member, .a = r, .v = Value.str(try p.atom(name)), .pos = pos });
    }
    fn jsxBlank(p: *P) void {
        while (p.l.i < p.l.src.len and std.ascii.isWhitespace(p.l.src[p.l.i])) p.l.i += 1;
    }
    fn jsxName(p: *P) []const u8 {
        const from = p.l.i;
        while (p.l.i < p.l.src.len) : (p.l.i += 1) {
            const c = p.l.src[p.l.i];
            if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '$' or c == ':' or c >= 0x80)) break;
        }
        return p.l.src[from..p.l.i];
    }
    fn jsxChar(p: *P) u8 {
        return if (p.l.i < p.l.src.len) p.l.src[p.l.i] else 0;
    }
    /// An expression in braces; `l.i` is behind the opening one, afterwards
    /// behind the closing one.
    fn jsxHole(p: *P) Error!u32 {
        const cond = p.cond;
        p.cond = false;
        defer p.cond = cond;
        try p.next();
        if (p.is(.rbrace)) return NONE;
        const spread = try p.eat(.ellipsis);
        var e = try p.expression();
        if (spread) e = try p.add(.{ .k = .spread, .a = e });
        if (!p.is(.rbrace)) return p.unexpected();
        p.l.i = p.t.end;
        return e;
    }
    /// `l.i` is at `<`; afterwards behind the element.
    fn element(p: *P) Error!u32 {
        try p.enter();
        defer p.depth -= 1;
        const pos: u32 = @intCast(p.l.i);
        p.l.i += 1;
        p.jsxBlank();
        const from = p.tmp.n;
        const tag = p.jsxName();
        var type_: u32 = undefined;
        if (tag.len == 0) {
            type_ = try p.react("Fragment", pos);
        } else if (p.jsxChar() == '.') {
            type_ = try p.ident(try p.atom(tag), pos);
            while (p.jsxChar() == '.') {
                p.l.i += 1;
                type_ = try p.add(.{ .k = .member, .a = type_, .v = Value.str(try p.atom(p.jsxName())), .pos = pos });
            }
        } else if (std.ascii.isLower(tag[0]) or std.mem.indexOfScalar(u8, tag, '-') != null) {
            type_ = try p.add(.{ .k = .value, .v = Value.str(try p.atom(tag)), .pos = pos });
        } else type_ = try p.ident(try p.atom(tag), pos);
        try p.push(type_);
        if (p.ts and p.jsxChar() == '<') {
            try p.next();
            try p.typeList();
        }
        // Attributes
        const first = p.tmp.n;
        while (true) {
            p.jsxBlank();
            const at: u32 = @intCast(p.l.i);
            const c = p.jsxChar();
            if (c == '>' or c == '/') break;
            if (c == '{') {
                p.l.i += 1;
                const e = try p.jsxHole();
                if (e == NONE or p.node(e).k != .spread) return p.l.fail(at, "Unexpected token '{{'", .{});
                try p.push(try p.add(.{ .k = .prop, .op = @intFromEnum(PropOp.spread), .b = p.node(e).a, .pos = at }));
                continue;
            }
            const name = p.jsxName();
            if (name.len == 0) return p.l.fail(at, "Unexpected token in JSX", .{});
            const key = try p.add(.{ .k = .value, .v = Value.str(try p.atom(name)), .pos = at });
            p.jsxBlank();
            var value: u32 = undefined;
            if (p.jsxChar() == '=') {
                p.l.i += 1;
                p.jsxBlank();
                const q = p.jsxChar();
                if (q == '"' or q == '\'') {
                    const a = p.l.i + 1;
                    const b = std.mem.indexOfScalarPos(u8, p.l.src, a, q) orelse return p.l.fail(at, "Unterminated string in JSX", .{});
                    p.l.i = b + 1;
                    value = try p.add(.{ .k = .value, .v = Value.str(try p.jsxText(p.l.src[a..b])), .pos = at });
                } else if (q == '{') {
                    p.l.i += 1;
                    value = try p.jsxHole();
                    if (value == NONE) return p.l.fail(at, "JSX attributes must only be assigned a non-empty expression", .{});
                } else if (q == '<') {
                    value = try p.element();
                } else return p.l.fail(p.l.i, "Unexpected token in JSX", .{});
            } else value = try p.add(.{ .k = .value, .v = Value.yes, .pos = at });
            try p.push(try p.add(.{ .k = .prop, .op = @intFromEnum(PropOp.init), .a = key, .b = value, .pos = at }));
        }
        const l = try p.pop(first);
        try p.push(if (l[1] == 0) try p.add(.{ .k = .value, .v = Value.nil, .pos = pos }) else try p.add(.{ .k = .object, .a = l[0], .b = l[1], .pos = pos }));
        if (p.jsxChar() == '/') {
            p.l.i += 1;
            p.jsxBlank();
            if (p.jsxChar() != '>') return p.l.fail(p.l.i, "Unexpected token in JSX", .{});
            p.l.i += 1;
        } else {
            p.l.i += 1;
            while (true) {
                const a = p.l.i;
                while (p.l.i < p.l.src.len and p.l.src[p.l.i] != '<' and p.l.src[p.l.i] != '{') p.l.i += 1;
                if (p.l.i >= p.l.src.len) return p.l.fail(pos, "Unterminated JSX contents", .{});
                if (try p.jsxLines(p.l.src[a..p.l.i])) |s| try p.push(try p.add(.{ .k = .value, .v = Value.str(s), .pos = @intCast(a) }));
                if (p.l.src[p.l.i] == '{') {
                    p.l.i += 1;
                    const e = try p.jsxHole();
                    if (e != NONE) try p.push(e);
                    continue;
                }
                var i = p.l.i + 1;
                while (i < p.l.src.len and std.ascii.isWhitespace(p.l.src[i])) i += 1;
                if (i < p.l.src.len and p.l.src[i] == '/') {
                    p.l.i = i + 1;
                    p.jsxBlank();
                    const b = p.l.i;
                    while (p.l.i < p.l.src.len and p.l.src[p.l.i] != '>') p.l.i += 1;
                    const end = std.mem.trim(u8, p.l.src[b..p.l.i], " \t\r\n");
                    if (!std.mem.startsWith(u8, end, tag) or (tag.len == 0 and end.len > 0))
                        return p.l.fail(b, "Expected corresponding JSX closing tag for <{s}>", .{tag});
                    p.l.i += 1;
                    break;
                }
                try p.push(try p.element());
            }
        }
        p.prev_end = @intCast(p.l.i);
        const args_ = try p.pop(from);
        const f = try p.react("createElement", pos);
        return p.add(.{ .k = .call, .a = f, .b = args_[0], .c = args_[1], .d = p.scope, .pos = pos });
    }
    fn jsxText(p: *P, s: []const u8) Error!*String {
        if (std.mem.indexOfScalar(u8, s, '&') == null) return strings.utf8(p.vm, s);
        var b = strings.Builder{ .vm = p.vm };
        try p.jsxEntities(&b, s);
        return b.done();
    }
    fn jsxEntities(p: *P, b: *strings.Builder, s: []const u8) Error!void {
        const names = [_]struct { []const u8, u16 }{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' }, .{ "nbsp", 0xA0 }, .{ "copy", 0xA9 }, .{ "reg", 0xAE }, .{ "times", 0xD7 }, .{ "middot", 0xB7 }, .{ "bull", 0x2022 }, .{ "hellip", 0x2026 }, .{ "mdash", 0x2014 }, .{ "ndash", 0x2013 }, .{ "larr", 0x2190 }, .{ "uarr", 0x2191 }, .{ "rarr", 0x2192 }, .{ "darr", 0x2193 }, .{ "laquo", 0xAB }, .{ "raquo", 0xBB }, .{ "ldquo", 0x201C }, .{ "rdquo", 0x201D }, .{ "lsquo", 0x2018 }, .{ "rsquo", 0x2019 }, .{ "euro", 0x20AC }, .{ "pound", 0xA3 }, .{ "deg", 0xB0 }, .{ "check", 0x2713 }, .{ "divide", 0xF7 }, .{ "trade", 0x2122 } };
        var i: usize = 0;
        outer: while (i < s.len) {
            if (s[i] == '&') if (std.mem.indexOfScalarPos(u8, s, i, ';')) |e| if (e - i < 12) {
                const n = s[i + 1 .. e];
                if (n.len > 1 and n[0] == '#') {
                    const cp = if (n[1] | 32 == 'x') std.fmt.parseInt(u21, n[2..], 16) catch 0 else std.fmt.parseInt(u21, n[1..], 10) catch 0;
                    if (cp != 0) {
                        try b.point(cp);
                        i = e + 1;
                        continue;
                    }
                }
                for (names) |x| if (std.mem.eql(u8, x[0], n)) {
                    try b.unit(x[1]);
                    i = e + 1;
                    continue :outer;
                };
            };
            try b.point(strings.decode(s, &i));
        }
        _ = p;
    }
    /// Text between tags: lines without the blanks at their joints.
    fn jsxLines(p: *P, s: []const u8) Error!?*String {
        if (std.mem.indexOfScalar(u8, s, '\n') == null) return if (s.len == 0) null else try p.jsxText(s);
        var b = strings.Builder{ .vm = p.vm };
        var it = std.mem.splitScalar(u8, s, '\n');
        var i: usize = 0;
        var any = false;
        while (it.next()) |line0| : (i += 1) {
            var line = line0;
            if (i > 0) line = std.mem.trimStart(u8, line, " \t\r");
            if (it.peek() != null) line = std.mem.trimEnd(u8, line, " \t\r");
            if (line.len == 0) continue;
            if (any) try b.unit(' ');
            any = true;
            try p.jsxEntities(&b, line);
        }
        return if (any) try b.done() else null;
    }

    // ── TypeScript ──────────────────────────────────────────────────────────

    /// An empty statement in the place of what was read since `s`.
    fn gone(p: *P, s: Save, pos: u32) Error!u32 {
        if (p.no_body) try p.semicolon();
        p.no_body = false;
        p.forget(s);
        return p.add(.{ .k = .empty, .pos = pos });
    }
    /// : T
    fn annotation(p: *P) Error!void {
        if (try p.eat(.colon)) try p.ty();
    }
    fn decorators(p: *P) Error!void {
        while (p.is(.at)) {
            if (!p.reading) return p.l.fail(p.t.start, "Decorators are not supported", .{});
            try p.next();
            _ = try p.leftSide();
        }
    }
    /// At `type` before a name in braces: reads it, true.
    fn typeWord(p: *P) Error!bool {
        if (!p.ts or !p.word("type")) return false;
        const m = p.mark();
        try p.next();
        if ((p.is(.ident) and !p.isKw(.as)) or p.is(.string)) return true;
        p.back(m);
        return false;
    }
    fn oneOf(p: *const P, words: []const []const u8) bool {
        for (words) |w| if (p.word(w)) return true;
        return false;
    }
    /// public and the like before a member; true: it is only declared.
    fn memberWords(p: *P) Error!bool {
        var drop = false;
        while (true) {
            const quiet = p.oneOf(&.{ "abstract", "declare" });
            if (!quiet and !p.oneOf(&.{ "public", "private", "protected", "readonly", "override" })) return drop;
            const m = p.mark();
            try p.next();
            if (!p.keyFollows()) {
                p.back(m);
                return drop;
            }
            drop = drop or quiet;
        }
    }
    /// The same before a parameter; true: it is a field, too.
    fn paramWords(p: *P) Error!bool {
        var field = false;
        while (p.oneOf(&.{ "public", "private", "protected", "readonly", "override" })) {
            const m = p.mark();
            try p.next();
            if (!p.is(.ident) and !p.is(.lbrace) and !p.is(.lbracket)) {
                p.back(m);
                break;
            }
            field = true;
        }
        return field;
    }

    /// A statement that JavaScript does not have; null when it is none.
    fn typeStatement(p: *P, pos: u32) Error!?u32 {
        const first = p.t.kw;
        if (first == .none) {
            if (!p.oneOf(&.{ "type", "interface", "declare", "abstract", "namespace", "module" })) return null;
        } else if (first != .@"enum" and first != .@"const") return null;
        const before = p.save();
        const m = p.mark();
        const was = p.l.src[p.t.start..p.t.end];
        try p.next();
        if (first == .@"enum") return try p.enumeration(pos);
        if (first == .@"const") {
            if (try p.eatKw(.@"enum")) return try p.enumeration(pos);
            p.back(m);
            return null;
        }
        const named = p.is(.ident) and !p.t.nl and !p.t.kw.reserved();
        switch (was[0]) {
            't', 'i' => if (named) {
                const name = p.t.v.asStr();
                try p.next();
                if (was[0] == 'i' or p.is(.assign) or p.isAngle()) {
                    _ = try p.types.add(p.arena, name);
                    if (p.isAngle()) try p.typeParams();
                    if (was[0] == 'i') {
                        if (p.isKw(.extends)) try p.typeNames();
                        if (!p.is(.lbrace)) return p.unexpected();
                        try p.typeMembers();
                    } else {
                        try p.want(.assign);
                        try p.ty();
                        try p.semicolon();
                    }
                    return try p.gone(before, pos);
                }
            },
            'a' => if (p.isKw(.class) and !p.t.nl) return try p.statement(true),
            'd' => if (!p.t.nl) {
                if (p.oneOf(&.{ "global", "namespace", "module" })) {
                    while (!p.is(.lbrace) and !p.is(.semi) and !p.is(.eof)) try p.next();
                    if (p.is(.lbrace)) try p.skipBlock() else try p.semicolon();
                    return try p.gone(before, pos);
                }
                if (p.oneOf(&.{ "const", "let", "var", "function", "async", "class", "abstract", "enum", "type", "interface" })) {
                    const ambient = p.ambient;
                    p.ambient = true;
                    defer p.ambient = ambient;
                    _ = try p.statement(true);
                    return try p.gone(before, pos);
                }
            },
            else => if (named or (was[0] == 'm' and p.is(.string) and !p.t.nl)) {
                try p.next();
                while (try p.eat(.dot)) try p.next();
                if (p.is(.lbrace)) return try p.namespace(before, pos);
            },
        }
        p.back(m);
        return null;
    }
    /// One with nothing but types in it leaves nothing.
    fn namespace(p: *P, before: Save, pos: u32) Error!u32 {
        try p.next();
        _ = try p.open(.block);
        while (!p.is(.rbrace)) {
            if (p.is(.eof)) return p.unexpected();
            _ = try p.eatKw(.@"export");
            const s = try p.statement(true);
            if (p.node(s).k != .empty and !p.reading) return p.l.fail(pos, "A namespace with code in it is not supported: use a module", .{});
        }
        try p.next();
        return p.gone(before, pos);
    }
    fn skipBlock(p: *P) Error!void {
        try p.enter();
        defer p.depth -= 1;
        try p.next();
        while (!p.is(.rbrace)) switch (p.t.t) {
            .lbrace => try p.skipBlock(),
            .template => try p.typeOperand(),
            .eof => return p.unexpected(),
            else => try p.next(),
        };
        try p.next();
    }

    /// At the name of an enum. It becomes
    /// var E = ((E) => { E = { ...E }; const A = 0; E["A"] = A; E[A] = "A"; ..; return E; })(E);
    fn enumeration(p: *P, pos: u32) Error!u32 {
        if (!p.is(.ident) or p.t.kw.reserved()) return p.unexpected();
        const name = p.t.v.asStr();
        const at = p.t.start;
        try p.next();
        _ = try p.declareAs(name, .@"var");
        const target = try p.ident(name, at);
        const from = p.tmp.n;
        const f = try p.openFunc(.{ .arrow = true, .strict = p.cur().flags.strict, .simple_params = true }, pos);
        const own = try p.declare(name, .param, p.scope);
        p.vars.items[own].of = 0;
        try p.push(try p.ident(name, at));
        const params_ = try p.pop(from);
        const x = &p.funcs.items[f];
        x.params = params_[0];
        x.n_params = 1;
        x.length = 1;
        try p.push(try p.add(.{ .k = .prop, .op = @intFromEnum(PropOp.spread), .b = try p.ident(name, at), .pos = at }));
        const copy = try p.pop(from);
        try p.pushSet(try p.ident(name, at), try p.add(.{ .k = .object, .a = copy[0], .b = copy[1], .pos = at }));
        try p.want(.lbrace);
        var texts: heap.List(*String) = .{};
        // The number of the member before, when it is known now.
        var last: ?f64 = -1;
        var prev: ?*String = null;
        while (!p.is(.rbrace)) {
            const here = p.t.start;
            if (!p.is(.ident) and !p.is(.string)) return p.unexpected();
            const key = try strings.intern(p.vm, p.t.v.asStr());
            try p.next();
            var value: u32 = undefined;
            var text = false;
            if (try p.eat(.assign)) {
                value = try p.assignment();
                const n = p.node(value);
                last = if (n.k == .value and n.v.isNumber()) n.v.asNum() else null;
                text = p.isText(value, texts.slice());
                if (text) _ = try texts.add(p.arena, key);
            } else if (last) |n| {
                last = n + 1;
                value = try p.add(.{ .k = .value, .v = Value.num(n + 1), .pos = here });
            } else {
                for (texts.slice()) |t| if (t == prev.?) return p.l.fail(here, "Enum member must have initializer", .{});
                const a = try p.ident(prev.?, here);
                const one = try p.add(.{ .k = .value, .v = Value.int(1), .pos = here });
                value = try p.add(.{ .k = .binary, .op = @intFromEnum(T.add), .a = a, .b = one, .pos = here });
            }
            prev = key;
            const end = p.prev_end;
            if (key != name) {
                const id = try p.ident(key, here);
                const v = try p.declare(key, .@"const", p.scope);
                p.vars.items[v].pos = here;
                p.vars.items[v].ready = end;
                const m = p.tmp.n;
                try p.push(try p.add(.{ .k = .decl, .a = id, .b = value, .pos = here }));
                const l = try p.pop(m);
                try p.push(try p.add(.{ .k = .vars, .op = @intFromEnum(Var.Kind.@"const"), .a = l[0], .b = l[1], .pos = here }));
                value = try p.ident(key, end);
            }
            const word_ = try p.add(.{ .k = .value, .v = Value.str(key), .pos = here });
            const place = try p.add(.{ .k = .index, .a = try p.ident(name, end), .b = word_, .pos = here });
            try p.pushSet(place, value);
            if (!text and key != name) {
                const back_ = try p.add(.{ .k = .index, .a = try p.ident(name, end), .b = try p.ident(key, end), .pos = here });
                try p.pushSet(back_, word_);
            }
            if (!p.is(.rbrace)) try p.want(.comma);
        }
        try p.push(try p.add(.{ .k = .@"return", .a = try p.ident(name, p.t.start), .pos = pos }));
        const l = try p.pop(from);
        p.funcs.items[f].body = l[0];
        p.funcs.items[f].n_body = l[1];
        try p.next();
        p.closeFunc(f);
        const func = try p.add(.{ .k = .func, .a = f, .pos = pos });
        try p.push(try p.ident(name, pos));
        const given = try p.pop(from);
        const made = try p.add(.{ .k = .call, .a = func, .b = given[0], .c = given[1], .d = p.scope, .pos = pos });
        try p.push(try p.add(.{ .k = .decl, .a = target, .b = made, .pos = pos }));
        const d = try p.pop(from);
        return p.add(.{ .k = .vars, .op = @intFromEnum(Var.Kind.@"var"), .a = d[0], .b = d[1], .pos = pos });
    }
    /// The statement a = b.
    fn pushSet(p: *P, a: u32, b: u32) Error!void {
        const pos = p.node(a).pos;
        const e = try p.add(.{ .k = .assign, .op = @intFromEnum(T.assign), .a = a, .b = b, .pos = pos });
        try p.push(try p.add(.{ .k = .expr, .a = e, .pos = pos }));
    }
    fn isText(p: *P, i: u32, texts: []const *String) bool {
        if (@frameAddress() < p.vm.stack_low) return false;
        const n = p.node(i);
        return switch (n.k) {
            .value => n.v.isString(),
            .template => true,
            .binary => n.op == @intFromEnum(T.add) and (p.isText(n.a, texts) or p.isText(n.b, texts)),
            .ident => for (texts) |t| {
                if (t == n.v.asStr()) break true;
            } else false,
            else => false,
        };
    }

    /// <T>(a: T) => ..; null when it is something else.
    fn genericArrow(p: *P, async: bool, pos: u32) Error!?u32 {
        const s = p.save();
        ok: {
            if (p.jsx and !(p.arrowTypes() catch |e| if (e == error.Syntax) false else return e)) break :ok;
            p.back(.{ .i = s.i, .t = s.t, .prev = s.prev, .depth = s.depth });
            p.typeParams() catch |e| if (e == error.Syntax) break :ok else return e;
            if (!p.is(.lparen)) break :ok;
            if (try p.arrow(async, pos)) |a| return a;
        }
        p.restore(s);
        return null;
    }
    /// Beside JSX: <T, or <T extends X, but no element's attribute.
    fn arrowTypes(p: *P) Error!bool {
        try p.next();
        if (p.isKw(.@"const")) return true;
        if (!p.is(.ident)) return false;
        try p.next();
        if (!p.isKw(.extends)) return p.is(.comma) or p.is(.assign);
        try p.next();
        return !p.is(.assign) and !p.isClose() and !p.is(.div);
    }
    /// f<T>(..), new X<T> and the like; false when it is a comparison.
    fn callTypes(p: *P) Error!bool {
        const m = p.mark();
        p.typeArgs() catch |e| {
            if (e != error.Syntax) return e;
            p.back(m);
            return false;
        };
        if (p.t.nl) return true;
        switch (p.t.t) {
            .lparen, .template, .rparen, .rbracket, .rbrace, .lbrace, .colon, .semi, .comma, .dot, .qdot, .question, .eq, .ne, .seq, .sne, .land, .lor, .nullish, .band, .bor, .bxor, .eof => return true,
            else => if (p.oneOf(&.{ "implements", "as", "satisfies" })) return true,
        }
        p.back(m);
        return false;
    }

    // Types. They leave no nodes and no variables.

    fn isAngle(p: *const P) bool {
        return p.is(.lt) or p.is(.shl);
    }
    fn isClose(p: *const P) bool {
        return switch (p.t.t) {
            .gt, .ge, .shr, .ushr, .shr_as, .ushr_as => true,
            else => false,
        };
    }
    /// `<<` is two of them.
    fn openAngle(p: *P) Error!void {
        if (!p.isAngle()) return p.unexpected();
        p.l.i = p.t.start + 1;
        try p.next();
    }
    /// Behind a `>`, the first of `>>` too; what follows is not read yet,
    /// for in JSX it may be text.
    fn closeAngle(p: *P) Error!void {
        if (!p.isClose()) return p.unexpected();
        p.l.i = p.t.start + 1;
        p.prev_end = p.t.start + 1;
    }
    fn after(p: *P) Error!void {
        p.t = try p.l.next();
    }
    fn typeList(p: *P) Error!void {
        try p.openAngle();
        while (true) {
            try p.freeType();
            if (!try p.eat(.comma) or p.isClose()) break;
        }
        try p.closeAngle();
    }
    fn typeArgs(p: *P) Error!void {
        try p.typeList();
        try p.after();
    }
    /// <const T extends X = Y, ..>
    fn typeParams(p: *P) Error!void {
        try p.openAngle();
        while (true) {
            while (p.isKw(.@"const") or p.isKw(.in) or p.word("out")) {
                const m = p.mark();
                try p.next();
                if (p.is(.ident) and !p.isKw(.extends)) continue;
                p.back(m);
                break;
            }
            if (!p.is(.ident) or p.t.kw.reserved()) return p.unexpected();
            try p.next();
            if (try p.eatKw(.extends)) try p.freeType();
            if (try p.eat(.assign)) try p.freeType();
            if (!try p.eat(.comma) or p.isClose()) break;
        }
        try p.closeAngle();
        try p.after();
    }
    /// extends A, B<C>; implements ..
    fn typeNames(p: *P) Error!void {
        while (true) {
            try p.next();
            if (!p.is(.ident)) return p.unexpected();
            try p.typeName();
            if (!p.is(.comma)) return;
        }
    }

    fn ty(p: *P) Error!void {
        try p.enter();
        defer p.depth -= 1;
        if (try p.functionType()) return;
        if (p.is(.bor) or p.is(.band)) try p.next();
        while (true) {
            try p.typeOperand();
            if (!p.is(.bor) and !p.is(.band)) break;
            try p.next();
        }
        if (p.no_cond or p.t.nl or !p.isKw(.extends)) return;
        try p.next();
        try p.boundType();
        try p.want(.question);
        try p.ty();
        try p.want(.colon);
        try p.ty();
    }
    /// One in brackets, where `extends` starts anew.
    fn freeType(p: *P) Error!void {
        const was = p.no_cond;
        p.no_cond = false;
        defer p.no_cond = was;
        try p.ty();
    }
    fn boundType(p: *P) Error!void {
        const was = p.no_cond;
        p.no_cond = true;
        defer p.no_cond = was;
        try p.ty();
    }
    /// (a: T) => U and new () => T; false when it is something else.
    fn functionType(p: *P) Error!bool {
        const m = p.mark();
        const new = p.isKw(.new) or p.word("abstract");
        if (p.word("abstract")) {
            try p.next();
            if (!p.isKw(.new)) {
                p.back(m);
                return false;
            }
        }
        if (new) try p.next();
        const sure = new or p.isAngle();
        if (p.isAngle()) try p.typeParams();
        if (!p.is(.lparen)) {
            if (sure) return p.unexpected();
            return false;
        }
        p.typeSig() catch |e| {
            if (sure or e != error.Syntax) return e;
            p.back(m);
            return false;
        };
        if (!p.is(.arrow)) {
            if (sure) return p.unexpected();
            p.back(m);
            return false;
        }
        try p.next();
        try p.returnType();
        return true;
    }
    /// The parameters of a function's type.
    fn typeSig(p: *P) Error!void {
        const was = p.no_cond;
        p.no_cond = false;
        defer p.no_cond = was;
        try p.want(.lparen);
        while (!p.is(.rparen)) {
            _ = try p.eat(.ellipsis);
            if (p.is(.ident)) {
                if (p.t.kw.reserved() and !p.isKw(.this)) return p.unexpected();
                try p.next();
            } else {
                const s = p.save();
                errdefer p.restore(s);
                _ = try p.binding(.param);
                p.forget(s);
            }
            _ = try p.eat(.question);
            try p.annotation();
            if (!p.is(.rparen)) try p.want(.comma);
        }
        try p.next();
    }
    /// A type, `a is T` or `asserts a is T`.
    fn returnType(p: *P) Error!void {
        if (p.word("asserts")) {
            const m = p.mark();
            try p.next();
            if (p.is(.ident) and !p.t.nl and !p.word("is")) {
                try p.next();
                if (!p.word("is") or p.t.nl) return;
                try p.next();
                return p.ty();
            }
            p.back(m);
        }
        if (p.is(.ident)) {
            const m = p.mark();
            try p.next();
            if (p.word("is") and !p.t.nl) try p.next() else p.back(m);
        }
        return p.ty();
    }
    fn typeOperand(p: *P) Error!void {
        while (p.oneOf(&.{ "keyof", "unique", "readonly" })) try p.next();
        if (p.word("infer")) {
            try p.next();
            if (!p.is(.ident) or p.t.kw.reserved()) return p.unexpected();
            try p.next();
            if (!p.isKw(.extends)) return;
            const m = p.mark();
            try p.next();
            try p.boundType();
            if (!p.no_cond and p.is(.question)) p.back(m);
            return;
        }
        switch (p.t.t) {
            .ident => try p.typeName(),
            .string, .number, .bigint => try p.next(),
            .sub => {
                try p.next();
                if (!p.is(.number) and !p.is(.bigint)) return p.unexpected();
                try p.next();
            },
            .template => {
                while (!p.t.tail) {
                    try p.next();
                    try p.freeType();
                    if (!p.is(.rbrace)) return p.unexpected();
                    try p.l.template(&p.t);
                }
                try p.next();
            },
            .lparen => {
                try p.next();
                try p.freeType();
                try p.want(.rparen);
            },
            .lbracket => {
                try p.next();
                while (!p.is(.rbracket)) {
                    _ = try p.eat(.ellipsis);
                    if (p.is(.ident)) {
                        // [name: T, other?: U]
                        const m = p.mark();
                        try p.next();
                        _ = try p.eat(.question);
                        if (!try p.eat(.colon)) p.back(m);
                    }
                    try p.freeType();
                    _ = try p.eat(.question);
                    if (!p.is(.rbracket)) try p.want(.comma);
                }
                try p.next();
            },
            .lbrace => try p.typeMembers(),
            else => return p.unexpected(),
        }
        while (p.is(.lbracket) and !p.t.nl) {
            try p.next();
            if (!p.is(.rbracket)) try p.freeType();
            try p.want(.rbracket);
        }
    }
    /// A.B<C>, typeof a.b, import("x").A
    fn typeName(p: *P) Error!void {
        const query = try p.eatKw(.typeof);
        if (!p.is(.ident)) return p.unexpected();
        if (try p.eatKw(.import)) {
            try p.want(.lparen);
            try p.freeType();
            if (try p.eat(.comma)) try p.freeType();
            try p.want(.rparen);
        } else {
            if (p.t.kw.reserved()) switch (p.t.kw) {
                .this => {},
                .null, .true, .false, .void => if (query) return p.unexpected(),
                else => return p.unexpected(),
            };
            try p.next();
        }
        while (try p.eat(.dot)) {
            if (!p.is(.ident) and !p.is(.private)) return p.unexpected();
            try p.next();
        }
        if (p.isAngle() and !p.t.nl) try p.typeArgs();
    }
    /// { a?: T; b(c: U): V; [key: string]: W }
    fn typeMembers(p: *P) Error!void {
        try p.enter();
        defer p.depth -= 1;
        try p.next();
        while (!p.is(.rbrace)) {
            try p.typeMember();
            if (p.is(.semi) or p.is(.comma)) {
                try p.next();
            } else if (!p.is(.rbrace) and !p.t.nl) return p.unexpected();
        }
        try p.next();
    }
    fn typeMember(p: *P) Error!void {
        if (p.is(.add) or p.is(.sub)) try p.next();
        while (p.oneOf(&.{ "readonly", "get", "set" })) {
            const m = p.mark();
            try p.next();
            if (p.keyFollows()) continue;
            p.back(m);
            break;
        }
        var key = !p.is(.lparen) and !p.isAngle();
        if (p.isKw(.new)) {
            const m = p.mark();
            try p.next();
            key = !p.is(.lparen) and !p.isAngle();
            if (key) p.back(m);
        }
        if (key) {
            if (try p.eat(.lbracket)) {
                const m = p.mark();
                if (p.is(.ident)) try p.next();
                if (p.is(.colon) or p.isKw(.in)) {
                    try p.next();
                    try p.freeType();
                    if (try p.eatKw(.as)) try p.freeType();
                } else {
                    p.back(m);
                    const s = p.save();
                    errdefer p.restore(s);
                    _ = try p.expression();
                    p.forget(s);
                }
                try p.want(.rbracket);
                if (p.is(.add) or p.is(.sub)) try p.next();
            } else switch (p.t.t) {
                .ident, .string, .number, .bigint, .private => try p.next(),
                else => return p.unexpected(),
            }
            _ = try p.eat(.question);
        }
        if (p.isAngle()) try p.typeParams();
        if (p.is(.lparen)) {
            try p.typeSig();
            if (try p.eat(.colon)) try p.returnType();
        } else if (try p.eat(.colon)) try p.freeType();
    }

    /// Imports that no code uses named types, or nothing that is needed;
    /// exported names may be those of types.
    fn dropTypes(p: *P) Error!void {
        const used = try p.arena.alloc(bool, p.vars.n);
        @memset(used, false);
        for (p.nodes.slice()) |n| if (n.k == .ident and n.a != NONE) {
            used[n.a] = true;
        };
        var n: u32 = 0;
        for (p.exports.slice()) |e| {
            if (e.from == null) {
                const v = p.lookup(0, e.local.?);
                if (v != NONE) used[v] = true else if (p.isType(e.local.?)) continue;
            }
            p.exports.items[n] = e;
            n += 1;
        }
        p.exports.n = n;
        if (p.funcs.items[0].has_eval) return;
        n = 0;
        for (p.imports.slice()) |i| {
            if (i.local) |name| {
                const v = p.lookup(0, name);
                if (!used[v]) {
                    p.vars.items[v].dead = true;
                    continue;
                }
            }
            p.imports.items[n] = i;
            n += 1;
        }
        p.imports.n = n;
    }
    fn isType(p: *const P, name: *String) bool {
        for (p.types.slice()) |t| if (t == name) return true;
        return false;
    }

    // ── Names to variables ──────────────────────────────────────────────────

    fn slotOf(p: *P, scope: u32, name: *String) u32 {
        const h = (@intFromPtr(name) >> 4) *% 0x9E37_79B1 +% @as(usize, scope) *% 0x85EB_CA77;
        var i = (h ^ (h >> 15)) & (p.table.len - 1);
        while (p.table[i] != NONE) : (i = (i + 1) & (p.table.len - 1)) {
            const v = &p.vars.items[p.table[i]];
            if (v.scope == scope and v.name == name) break;
        }
        return @intCast(i);
    }
    pub fn lookup(p: *P, scope: u32, name: *String) u32 {
        return p.table[p.slotOf(scope, name)];
    }

    fn resolve(p: *P) Error!void {
        // Room for the hidden variables that turn up on the way.
        const size = std.math.ceilPowerOfTwoAssert(usize, (p.vars.n + p.funcs.n * 7 + 16) * 2);
        p.table = try p.arena.alloc(u32, size);
        @memset(p.table, NONE);
        const sloppy_eval = p.funcs.items[p.main].is_eval and !p.funcs.items[p.main].flags.strict;
        const main = p.funcs.items[p.main].scope;
        const n = p.vars.n;
        for (0..n) |i| if (!p.vars.items[i].annex) try p.enroll(@intCast(i));
        for (0..n) |i| if (p.vars.items[i].annex) p.enrollAnnex(@intCast(i));
        for (0..n) |i| try p.checkVar(@intCast(i));
        if (sloppy_eval) for (0..n) |i| {
            const v = &p.vars.items[i];
            if (v.scope == main and v.kind == .@"var" and !v.dead) try p.hoist(@intCast(i));
        };
        if (p.saw_eval) try p.evalSpecials();
        // `var arguments` of a body begins with the function's own.
        for (p.main..p.funcs.n) |k| {
            const x = p.funcs.items[k];
            if (x.body_scope == NONE or x.flags.arrow or x.flags.field) continue;
            if (p.lookup(x.body_scope, p.vm.a.arguments) != NONE) _ = try p.hidden(x.scope, p.vm.a.arguments);
        }
        var i: u32 = 0;
        while (i < p.nodes.n) : (i += 1) {
            if (p.nodes.items[i].k == .ident) try p.resolveOne(i);
        }
        if (p.saw_eval) try p.evalReach();
    }
    fn clash(p: *P, v: *const Var) Error {
        return p.l.fail(p.declPos(v), "Identifier '{s}' has already been declared", .{p.nameText(v.name)});
    }
    /// Puts a variable in the table, if its name is still free there.
    fn enroll(p: *P, i: u32) Error!void {
        const v = &p.vars.items[i];
        const at = p.slotOf(v.scope, v.name);
        const had = p.table[at];
        if (had == NONE) {
            p.table[at] = i;
            return;
        }
        const o = &p.vars.items[had];
        v.dead = true;
        if (v.kind == .special) return;
        const x = p.funcs.items[v.func].flags;
        if (v.lexical() or o.lexical() or v.kind == .import or o.kind == .import) {
            if (v.kind == .param or o.kind == .special) return;
            return p.clash(v);
        }
        if (v.kind == .param and o.kind == .param and (x.strict or x.arrow or x.method or !x.simple_params))
            return p.l.fail(p.declPos(v), "Duplicate parameter name not allowed in this context", .{});
        if (v.kind == .@"catch") return p.clash(v);
        // Two functions of one name in a block: only plain ones in old code.
        if (v.kind == .func or (p.is_module and v.scope == 0 and (v.of != NONE or o.of != NONE) and !p.ts)) {
            if (v.of == NONE or o.of == NONE or x.strict) return p.clash(v);
            for ([_]u32{ v.of, o.of }) |f| if (p.funcs.items[f].flags.async or p.funcs.items[f].flags.generator) return p.clash(v);
        }
        // The later function or parameter of the same name counts.
        if (v.of != NONE and (v.kind == .param or o.kind != .param)) {
            o.of = v.of;
            if (v.kind == .param) o.kind = .param;
        } else if (v.of != NONE) {
            // A function named like a parameter replaces it.
            p.table[at] = i;
            v.dead = false;
        }
    }
    /// A function in a block is a `var` of the function around too, when that
    /// would be no error.
    fn enrollAnnex(p: *P, i: u32) void {
        const v = &p.vars.items[i];
        v.dead = true;
        const own = p.lookup(v.at, v.name);
        var s = p.scopes.items[v.at].parent;
        while (s != v.scope) : (s = p.scopes.items[s].parent) {
            const w = p.lookup(s, v.name);
            if (w != NONE and p.vars.items[w].kind != .@"catch") return;
        }
        const sc = p.scopes.items[s];
        if (sc.kind == .body) {
            const w = p.lookup(sc.parent, v.name);
            if (w != NONE and p.vars.items[w].kind == .param) return;
        }
        var to = p.lookup(s, v.name);
        if (to == NONE) {
            to = i;
            v.dead = false;
            p.table[p.slotOf(s, v.name)] = i;
        } else if (p.vars.items[to].kind != .@"var") return;
        if (own != NONE) p.vars.items[own].outer = to;
    }
    /// A `var` may not go through a scope with a let of its name, and a let
    /// not stand in the body whose parameter or caught value has its name.
    fn checkVar(p: *P, i: u32) Error!void {
        const v = &p.vars.items[i];
        if (v.kind == .@"var" and !v.annex) {
            var s = v.at;
            while (s != v.scope) : (s = p.scopes.items[s].parent) {
                const w = p.lookup(s, v.name);
                if (w == NONE) continue;
                const o = &p.vars.items[w];
                if (o.lexical() or o.kind == .func) return p.clash(v);
            }
        } else if (v.lexical() or v.kind == .func) {
            const up = p.scopes.items[v.scope].parent;
            if (up == NONE) return;
            const around = p.scopes.items[up];
            if (around.kind != .@"catch" and p.scopes.items[v.scope].kind != .body) return;
            const w = p.lookup(up, v.name);
            if (w != NONE and p.vars.items[w].kind != .special) return p.clash(v);
        }
    }
    /// A `var` or function of sloppy eval code goes where a `var` of the
    /// calling function would.
    fn hoist(p: *P, i: u32) Error!void {
        const v = &p.vars.items[i];
        v.hoisted = true;
        var s = p.scopes.items[v.scope].parent;
        while (s != NONE) : (s = p.scopes.items[s].parent) {
            const w = p.lookup(s, v.name);
            const holds = p.scopes.items[s].holdsVars();
            if (w != NONE) {
                const o = &p.vars.items[w];
                // (what parameters declare is not for eval code among them)
                if (o.lexical() or o.kind == .func or o.kind == .import or p.scopes.items[s].params) {
                    if (!v.annex) return p.clash(v);
                    v.dead = true;
                    return;
                }
                if (holds) {
                    if (o.kind == .special and o.slot == NONE) return p.noArguments(0);
                    v.outer = w;
                    try p.reach(w, p.main);
                }
            }
            if (!holds) continue;
            if (p.scopes.items[s].with_var != NONE) {
                p.eval_vars = p.scopes.items[s].with_var;
                try p.reach(p.eval_vars, p.main);
            }
            return;
        }
    }
    /// What only comes into being when it is named: an eval may name it.
    fn evalSpecials(p: *P) Error!void {
        const a = &p.vm.a;
        var s: u32 = 0;
        while (s < p.scopes.n) : (s += 1) {
            const sc = p.scopes.items[s];
            if (sc.dynamic) {
                const v = try p.hidden(s, a.@"%vars");
                p.scopes.items[s].with_var = v;
            }
            const f = p.funcs.items[sc.func].flags;
            if (!sc.eval or sc.kind != .function or f.arrow or (sc.func == 0 and p.outer != null)) continue;
            _ = try p.hidden(s, a.this);
            if (sc.func == p.main) continue;
            _ = try p.hidden(s, a.@"%new");
            if (f.method) _ = try p.hidden(s, a.@"%home");
            if (f.derived) _ = try p.hidden(s, a.@"%fn");
            if (!f.field) _ = try p.hidden(s, a.arguments);
        }
    }
    fn hidden(p: *P, s: u32, name: *String) Error!u32 {
        const had = p.lookup(s, name);
        if (had != NONE) return had;
        const v = try p.declare(name, .special, s);
        p.table[p.slotOf(s, name)] = v;
        return v;
    }
    /// All that a direct eval can see lies in boxes, and every function on
    /// the way hands it on.
    fn evalReach(p: *P) Error!void {
        for (p.vars.slice()) |*v| {
            if (p.scopes.items[v.scope].eval) v.captured = true;
        }
        for (p.main..p.funcs.n) |i| {
            const f = p.funcs.items[i];
            if (!f.has_eval) continue;
            const own = f.ups.n;
            var s = p.scopes.items[f.scope].parent;
            while (s != NONE) : (s = p.scopes.items[s].parent) {
                if (p.scopes.items[s].func == i) continue;
                var v = p.scopes.items[s].first;
                next: while (v != NONE) : (v = p.vars.items[v].next) {
                    const w = p.vars.items[v];
                    if (w.dead or w.hoisted or p.isShared(&w) or (((w.kind == .special and w.func == 0) and p.outer != null) and w.slot == NONE)) continue;
                    const ups = &p.funcs.items[i].ups;
                    for (ups.items[0..own]) |x| if (x == v) continue :next;
                    _ = try ups.add(p.arena, v);
                }
            }
        }
    }
    /// A variable of the scripts' top level, which all scripts see.
    fn isShared(p: *const P, v: *const Var) bool {
        return p.shared and v.scope == 0 and v.kind != .special;
    }
    fn noArguments(p: *P, pos: u32) Error {
        return p.l.fail(pos, "'arguments' is not allowed in class field initializer or static initialization block", .{});
    }
    fn declPos(p: *P, v: *const Var) usize {
        const src = p.l.src;
        const name = p.nameText(v.name);
        if (std.mem.endsWith(u8, src[0..v.pos], name)) return v.pos - name.len;
        var i: usize = v.pos;
        while (i < src.len and std.ascii.isWhitespace(src[i])) i += 1;
        return i;
    }
    pub fn nameText(p: *P, s: *String) []const u8 {
        return strings.toUtf8(s.chars(), &p.name_buf);
    }

    fn isSpecial(p: *P, name: *String) bool {
        const a = &p.vm.a;
        return name == a.this or name == a.@"%new" or name == a.@"%fn" or name == a.@"%home" or name == a.arguments;
    }
    fn resolveOne(p: *P, at: u32) Error!void {
        const a = &p.vm.a;
        const n = p.node(at);
        const name = n.v.asStr();
        const special_name = p.isSpecial(name);
        const private = name.len > 0 and name.chars().at(0) == '#';
        const from = p.scopes.items[n.b].func;
        const asked = p.tmp.n;
        var s = n.b;
        var v: u32 = NONE;
        while (s != NONE) : (s = p.scopes.items[s].parent) {
            v = p.lookup(s, name);
            const sc = p.scopes.items[s];
            if (v != NONE and (p.vars.items[v].hoisted or (private and n.pos < sc.from))) v = NONE;
            if (v == NONE and special_name and sc.kind == .function and !p.funcs.items[sc.func].flags.arrow and !(sc.func == 0 and (p.outer != null or name == a.arguments)))
                v = try p.hidden(s, name);
            if (v != NONE) {
                if (special_name and p.vars.items[v].kind == .special) try p.mayBe(n, name, sc.func, v);
                break;
            }
            if (sc.with_var != NONE and !private and (!special_name or name == a.arguments)) try p.push(sc.with_var);
        }
        if (p.tmp.n > asked) {
            for (p.tmp.items[asked..p.tmp.n]) |w| try p.reach(w, from);
            const l = try p.pop(asked);
            n.c = l[0];
            n.d = l[1];
        }
        n.a = v;
        if (v != NONE) return p.use(at, v, from);
        if (private) return p.l.fail(n.pos, "Private field '{s}' must be declared in an enclosing class", .{p.nameText(name)});
        if (name == a.@"%home" or name == a.@"%fn") return p.l.fail(n.pos, "'super' keyword unexpected here", .{});
        if (name == a.@"%new") return p.l.fail(n.pos, "new.target expression is not allowed here", .{});
    }
    /// super, new.target and arguments only stand in functions that have them.
    fn mayBe(p: *P, n: *const Node, name: *String, func: u32, v: u32) Error!void {
        const a = &p.vm.a;
        const x = p.funcs.items[func].flags;
        if (func == 0 and p.outer != null) {
            // (those of an eval are there because they may be)
            if (p.vars.items[v].slot == NONE) return p.noArguments(n.pos);
            return;
        }
        if (name == a.@"%home" and (func == p.main or !x.method)) return p.l.fail(n.pos, "'super' keyword unexpected here", .{});
        if (name == a.@"%fn" and !x.derived) return p.l.fail(n.pos, "'super' keyword unexpected here", .{});
        if (name == a.@"%new" and func == p.main and !x.method) return p.l.fail(n.pos, "new.target expression is not allowed here", .{});
        if (name == a.arguments and x.field) return p.noArguments(n.pos);
    }
    /// Function `from` uses variable vi: every function on the way hands it on.
    fn reach(p: *P, vi: u32, from: u32) Error!void {
        const v = &p.vars.items[vi];
        if (v.func == from or p.isShared(v)) return;
        v.captured = true;
        var f = from;
        while (f != v.func) : (f = p.funcs.items[f].parent) _ = try p.upIndex(f, vi);
    }
    fn use(p: *P, at: u32, vi: u32, from: u32) Error!void {
        const n = p.node(at);
        const v = &p.vars.items[vi];
        try p.reach(vi, from);
        const derived_this = v.kind == .special and v.name == p.vm.a.this and (v.derived or p.funcs.items[v.func].flags.derived);
        // (parameters with defaults are set one after the other)
        if (v.kind == .param and n.pos < v.ready) {
            n.check = true;
            v.check = true;
        }
        if (v.lexical() or derived_this) {
            if (v.func != from or n.pos < v.ready or v.check or p.scopes.items[v.scope].kind == .@"switch" or derived_this) {
                n.check = true;
                v.check = true;
            }
        }
    }
    /// Its place among what function `f` gets from outside.
    pub fn upIndex(p: *P, f: u32, v: u32) Error!u32 {
        const ups = &p.funcs.items[f].ups;
        for (ups.slice(), 0..) |x, i| if (x == v) return @intCast(i);
        return ups.add(p.arena, v);
    }
};
