//! @zpm/cxx: lambdas ([expr.prim.lambda]): a class without a name whose fields are the captures.
//!
//! The body is read where the lambda stands. While it is read, `Parser.lambda` is its class and a
//! local variable of the function around becomes a field, found by the declaration in `Decl.a`.
//! What `this` means stays that of the class around, through a field too. The body of a generic
//! lambda is read for every set of argument types; what it captures by default is told from the
//! names in its text, so it can be more than what the instances use.
//!
//! A constant that needs no object (`constexpr`, or `const` integers with a known value) is not
//! captured: its name stays in the body, and is replaced by its value when code is made.
//! Not done: packs of captures with initializers, arrays captured by copy.

const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lookup = @import("lookup.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const stmts = @import("stmt.sig");
const classes = @import("class.sig");
const template = @import("template.sig");
const constant = @import("constant.sig");
const conversions = @import("convert.sig");
const check = @import("check.sig");
const blocks = @import("blocks.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Parser = parser.Parser;
const Unit = unit.Unit;
const Type = types.Type;

/// In `Decl.a` of a field: the object of the function around, or the pointer to it.
pub const this_mark: u32 = none - 1;

// ---- the expression ----

/// At `[`: a tree `lambda`: `a` the class, `b` the values of its fields.
pub fn expression(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    u.unsure += 1;
    if (p.unbound != 0) return p.unsupported("a lambda in the signature of a template is not supported yet");
    if (p.pack.counting) {
        if (p.at(.caret)) return p.unsupported("a block inside the expansion of a pack is not supported yet");
        try count(p);
        return p.placeholder(where);
    }
    if (known(p)) |c| {
        p.pos = u.classOf(c).end;
        return value(p, c, where);
    }
    const saved = p.*;
    const quiet = u.log.quiet;
    const mark = u.stack.len;
    // What is wrong inside is an error whoever asks.
    u.log.quiet = 0;
    const r = if (p.at(.caret)) blocks.read(p) else read(p);
    const end = p.pos;
    u.log.quiet = quiet;
    p.* = saved;
    u.stack.len = mark;
    const c = try r;
    p.pos = end;
    u.classOf(c).end = end;
    return value(p, c, where);
}

/// The class, if this text was read here before: a tentative look must not make a second one.
fn known(p: *const Parser) ?u32 {
    const all = p.u.classes.slice();
    var i = all.len;
    while (i > 0 and all.len - i < 256) {
        i -= 1;
        const c = &all[i];
        if (c.lambda and c.complete and c.at == p.pos and c.at_scope == p.scope and c.at_index == p.pack.index) return c.decl;
    }
    return null;
}

fn value(p: *Parser, c: u32, where: u32) Error!u32 {
    const u = p.u;
    const mark = u.stack.len;
    for (0..u.classOf(c).nfields) |i| _ = try u.stack.add(u.decl(u.fieldsOf(c)[i]).init);
    const l = try u.popList(mark);
    if (u.classOf(c).block) return p.make(.{ .op = .block_literal, .a = c, .b = l, .ty = try blocks.pointerTo(p, u.classOf(c).block_of), .loc = where, .flags = .{ .checked = true } });
    return p.make(.{ .op = .lambda, .a = c, .b = l, .ty = u.decl(c).ty, .loc = where, .flags = .{ .checked = true } });
}

fn read(p: *Parser) Error!u32 {
    const u = p.u;
    const o = try open(p);
    const c = o.class;
    p.next();
    try captures(p, c, o.block);
    p.scope = u.decl(c).inner;
    try callOperator(p, c);
    try close(p, c);
    u.classOf(c).number = number(u, c);
    return c;
}

/// A new class for what begins here, and a block of names around it.
pub fn open(p: *Parser) Error!struct { class: u32, block: u32 } {
    const u = p.u;
    const where = p.loc();
    const start = p.pos;
    p.greater_closes = false;
    p.open_classes = 0;
    p.making = none;
    p.detached = none;
    p.c_linkage = false;
    // Captures with initializers are variables of a block around the class.
    const block = try u.newScope(.block, p.scope, none);
    const c = try u.newClass(block, none, .class, where);
    const x = u.classOf(c);
    x.lambda = true;
    x.local = p.function != none;
    x.being_defined = true;
    x.at = start;
    x.at_scope = p.scope;
    x.at_index = p.pack.index;
    x.outer_lambda = p.lambda;
    x.outer_function = p.function;
    x.outer_class = p.class;
    x.outer_this = p.this_type;
    u.decl(c).flags.internal = p.function == none or u.decl(u.scope(u.namespaceAround(p.scope)).decl).flags.internal;
    return .{ .class = c, .block = block };
}

/// The class is complete: its body has been read.
pub fn close(p: *Parser, c: u32) Error!void {
    const u = p.u;
    // The fields in their order.
    const mark = u.stack.len;
    var d = u.scope(u.decl(c).inner).first;
    while (d != none) : (d = u.decl(d).sibling) if (u.decl(d).kind == .field) {
        u.fieldOf(d).index = u.stack.len - mark;
        _ = try u.stack.add(d);
    };
    const plain = u.stack.len == mark and u.classOf(c).default_capture == .none;
    const call = u.classOf(c).call;
    if (plain and u.decl(call).kind == .function and !u.funcOf(call).explicit_this) try pointerConversion(p, c);
    try classes.finishClosure(p, c, mark, plain);
}

/// Among the lambdas of the same function with the same parameters: part of its name.
fn number(u: *const Unit, c: u32) u32 {
    const own = signature(u, c);
    const x = u.classOf(c);
    var n: u32 = 0;
    for (u.classes.slice()) |*y| {
        if (y.lambda and y.complete and y.decl != c and y.outer_function == x.outer_function and signature(u, y.decl) == own) n += 1;
    }
    return n;
}
/// Equal parameter lists have one place.
fn signature(u: *const Unit, c: u32) u32 {
    const f = u.classOf(c).call;
    return u.types.node(u.decl(if (u.decl(f).kind == .template) u.templateOf(f).pattern else f).ty).b;
}

// ---- packs around ----

/// While the elements of a pack are counted: steps over the lambda, and tells of the packs it
/// names without expanding them itself.
fn count(p: *Parser) Error!void {
    const u = p.u;
    const start = p.pos;
    try p.skipBalanced();
    if (p.at(.less)) {
        if (!try p.skipAngles()) return p.fail("'>' is missing");
    }
    while (!p.at(.l_brace)) switch (p.kind()) {
        .l_paren, .l_square => try p.skipBalanced(),
        .r_paren, .r_square, .r_brace, .semi, .eof => return p.fail("the body of the lambda is expected here"),
        else => p.next(),
    };
    try p.skipBalanced();
    var i = start;
    while (i < p.pos) : (i += 1) {
        if (u.tokens[i].kind != .ident or isMemberName(u, i)) continue;
        const d = try nameAt(p, i, p.scope) orelse continue;
        const n = packLength(u, d) orelse continue;
        if (!expanded(u, start, p.pos, i)) _ = p.packElement(n);
    }
}

fn isMemberName(u: *const Unit, i: u32) bool {
    return switch (u.tokens[i - 1].kind) {
        .dot, .arrow, .colon_colon => true,
        else => false,
    };
}

/// What the identifier at token `i` means in `scope`, or null.
fn nameAt(p: *Parser, i: u32, scope: u32) Error!?u32 {
    const u = p.u;
    const f = try lookup.unqualified(u, scope, u.tokens[i].sym, p.limit, .any);
    defer u.stack.len = f.mark;
    return if (f.any(u)) f.items(u)[0] else null;
}

/// How many elements a bound pack has; null for what is none.
fn packLength(u: *const Unit, d: u32) ?u32 {
    const x = u.decl(d);
    if (!x.flags.pack) return null;
    return switch (x.kind) {
        .alias, .variable, .using_shadow => @intCast(u.types.argsOf(x.args).len),
        .parameter => if (x.b == none) null else @intCast(u.list(x.b).len),
        else => null,
    };
}

/// Whether the name at token `i` belongs to an expansion inside of the lambda (`start`..`end`):
/// `...` stands behind it, or behind brackets around it, in the same list element, or in front of
/// it in a fold or `sizeof...`.
fn expanded(u: *const Unit, start: u32, end: u32, i: u32) bool {
    // Behind.
    var depth: u32 = 0;
    var over = false;
    var k = i + 1;
    while (k < end) : (k += 1) switch (u.tokens[k].kind) {
        .l_paren, .l_brace, .l_square => depth += 1,
        .r_paren, .r_brace, .r_square => if (depth == 0) {
            over = false;
        } else {
            depth -= 1;
        },
        .comma, .semi => if (depth == 0) {
            over = true;
        },
        .ellipsis => if (depth == 0 and !over) return true,
        else => {},
    };
    // In front: `(... + x)`, `sizeof...(x)`.
    depth = 0;
    k = i;
    while (k > start) {
        k -= 1;
        switch (u.tokens[k].kind) {
            .r_paren, .r_brace, .r_square => depth += 1,
            .l_paren, .l_brace, .l_square => {
                if (depth != 0) {
                    depth -= 1;
                    continue;
                }
                if (u.tokens[k].kind != .l_paren) return false;
                if (k > start and u.tokens[k - 1].kind == .ellipsis) return true;
            },
            .comma, .semi => if (depth == 0) return false,
            .ellipsis => if (depth == 0) return true,
            else => {},
        }
    }
    return false;
}

// ---- captures ----

const Captures = struct {
    class: u32,
    /// The variables of captures with initializers: visible only behind the last capture.
    made: [64]u32 = undefined,
    n: usize = 0,
    /// The names of packs of them.
    packs: [16]u32 = undefined,
    npacks: usize = 0,
};

/// After `[`, up to and with `]`.
fn captures(p: *Parser, c: u32, block: u32) Error!void {
    const u = p.u;
    var x: Captures = .{ .class = c };
    while (!p.at(.r_square)) {
        const ends = p.peek(1) == .comma or p.peek(1) == .r_square;
        if (ends and (p.at(.equal) or p.at(.amp))) {
            if (u.tokens[p.pos - 1].kind != .l_square) return p.fail("the default of the captures stands first");
            u.classOf(c).default_capture = if (p.at(.equal)) .copy else .ref;
            p.next();
        } else try p.element(&x, captureItem, captureOpen);
        if (!p.eat(.comma)) break;
    }
    try p.expect(.r_square);
    for (x.made[0..x.n]) |v| u.decl(v).scope = block;
    for ([_][]const u32{ x.made[0..x.n], x.packs[0..x.npacks] }) |all| for (all) |v| {
        const name = u.decl(v).name;
        // An element of a pack.
        if (name == none) continue;
        if (u.named(block, name) != none) return p.failAt(u.decl(v).loc, "'{s}' is captured twice", name);
        u.decl(v).scope = block;
        try u.makeVisible(block, name, v);
    };
}

/// At what follows the name of a capture with an initializer: `auto name = ...`, moved into the field.
fn initialized(x: *Captures, p: *Parser, name: base.Sym, by_ref: bool, where: u32) Error!u32 {
    const u = p.u;
    const auto: Type = .basic(.auto);
    const v = try u.declareUnnamed(.{ .kind = .variable, .name = name, .loc = where, .scope = p.scope, .ty = if (by_ref) try u.types.lref(auto) else auto });
    try decls.initializer(p, v);
    if (u.decl(v).init == none) return p.failAt(where, "the initializer of a captured variable is expected here", none);
    if (x.n == x.made.len) return error.NoSpace;
    x.made[x.n] = v;
    x.n += 1;
    _ = try addField(p, x.class, v, u.decl(v).ty, u.decl(v).init, where);
    return v;
}

/// At `...name = init`: one variable for each element of the packs that `init` names.
fn initializedPack(x: *Captures, p: *Parser, by_ref: bool, where: u32) Error!void {
    const u = p.u;
    p.next();
    if (!p.at(.ident)) return p.fail("the name of a variable is expected here");
    const name = p.token().sym;
    p.next();
    const start = p.pos;
    switch (p.kind()) {
        .equal => {
            p.next();
            _ = try p.skipInitializer();
        },
        .l_paren, .l_brace => try p.skipBalanced(),
        else => return p.fail("the initializer of a pack of captures is expected here"),
    }
    const end = p.pos;
    const outer = p.pack;
    if (outer.counting) return;
    defer p.pack = outer;
    p.pack = .{ .bound = outer.bound, .counting = true };
    for (start..end) |i| {
        const at: u32 = @intCast(i);
        if (u.tokens[at].kind != .ident or isMemberName(u, at)) continue;
        const d = try nameAt(p, at, p.scope) orelse continue;
        const n = packLength(u, d) orelse continue;
        if (!expanded(u, start, end, at)) _ = p.packElement(n);
    }
    const n = p.pack.seen;
    if (n == none) return p.failAt(where, "'...' has no parameter pack behind it", none);
    if (p.pack.differ) return p.failAt(where, "packs of different lengths are expanded together", none);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    for (0..n) |i| {
        p.pos = start;
        p.pack = .{ .bound = outer.bound, .index = @intCast(i) };
        _ = try u.stack.add(try initialized(x, p, none, by_ref, where));
    }
    p.pos = end;
    if (x.npacks == x.packs.len) return error.NoSpace;
    x.packs[x.npacks] = try u.declareUnnamed(.{ .kind = .parameter, .name = name, .loc = where, .scope = p.scope, .flags = .{ .pack = true }, .b = try u.makeList(u.stack.from(mark)) });
    x.npacks += 1;
}

fn captureOpen(_: *Captures, p: *Parser, _: u32) Error!void {
    return p.fail("'...' has no parameter pack before it");
}

fn captureItem(x: *Captures, p: *Parser) Error!void {
    const u = p.u;
    const where = p.loc();
    const c = x.class;
    const copies = p.at(.star) and p.peek(1) == .kw_this;
    if (copies or p.at(.kw_this)) {
        if (copies) p.next();
        p.next();
        if (p.pack.counting) return;
        if (field(u, c, this_mark) != none) return p.failAt(where, "'this' is captured twice", none);
        _ = try addThis(p, c, copies, where);
        return;
    }
    const by_ref = p.eat(.amp);
    if (p.at(.ellipsis)) return initializedPack(x, p, by_ref, where);
    if (!p.at(.ident)) return p.fail("the name of a variable is expected here");
    const after = p.peek(1);
    if (after == .equal or after == .l_paren or after == .l_brace) {
        const name = p.token().sym;
        p.next();
        if (p.pack.counting) {
            if (!p.at(.equal)) return p.skipBalanced();
            p.next();
            _ = try p.skipInitializer();
            return;
        }
        _ = try initialized(x, p, name, by_ref, where);
        return;
    }
    const n = try p.name(.{});
    if (n.decl == none) return p.failAt(where, "'{s}' is no variable that can be captured", n.sym);
    var d = n.decl;
    if (u.decl(d).kind == .parameter and u.decl(d).flags.pack) {
        const xs = u.list(u.decl(d).b);
        const i = p.packElement(@intCast(xs.len)) orelse return;
        d = xs[i];
    }
    if (p.pack.counting) return;
    if (!isLocal(u, d)) return p.failAt(where, "only local variables can be captured, and '{s}' is none", n.sym);
    if (field(u, c, d) != none) return p.failAt(where, "'{s}' is captured twice", n.sym);
    _ = try add(p, c, d, by_ref, where);
}

/// A variable with a place in the frame of a function.
pub fn isLocal(u: *const Unit, d: u32) bool {
    const x = u.decl(d);
    switch (x.kind) {
        .variable => if (x.a == template.bound_value) return false,
        .parameter, .binding => {},
        else => return false,
    }
    if (x.flags.static or x.flags.@"extern" or x.flags.thread_local or x.scope == none) return false;
    var s = x.scope;
    while (u.scope(s).kind == .block) s = u.scope(s).parent;
    // Parameters that belong to no body are only named, not used.
    if (u.scope(s).kind == .params) return false;
    return u.scope(x.scope).kind == .block or u.scope(x.scope).kind == .function;
}

/// The function whose body holds local variable `d`, or none.
pub fn ownerOf(u: *const Unit, d: u32) u32 {
    var s = u.decl(d).scope;
    while (u.scope(s).kind == .block) s = u.scope(s).parent;
    return if (u.scope(s).kind == .function) u.scope(s).decl else none;
}

/// The field of lambda `c` for `d`, or none.
pub fn field(u: *const Unit, c: u32, d: u32) u32 {
    var f = u.scope(u.decl(c).inner).first;
    while (f != none) : (f = u.decl(f).sibling) if (u.decl(f).kind == .field and u.decl(f).a == d) return f;
    return none;
}

/// `init` is a tree of the function around.
pub fn addField(p: *Parser, c: u32, d: u32, ty: Type, init: u32, where: u32) Error!u32 {
    const u = p.u;
    const x = try u.fields.add(.{});
    return u.declare(.{ .kind = .field, .loc = where, .scope = u.decl(c).inner, .ty = ty, .x = x, .a = d, .init = init });
}

fn add(p: *Parser, c: u32, d: u32, by_ref: bool, where: u32) Error!u32 {
    const u = p.u;
    const e = try outerValue(p, c, d, where);
    const ty = u.tree(e).ty;
    if (by_ref or u.types.kind(ty) == .func) {
        const r = try u.types.lref(ty);
        return addField(p, c, d, r, try conversions.into(p, e, r, .{}), where);
    }
    if (u.types.kind(ty) == .array) return addField(p, c, d, ty, e, where);
    return addField(p, c, d, ty, try conversions.into(p, e, ty, .{}), where);
}

fn addThis(p: *Parser, c: u32, copy: bool, where: u32) Error!u32 {
    const u = p.u;
    const ty = u.classOf(c).outer_this;
    if (ty == types.no_type) return p.failAt(where, "'this' has no meaning here", none);
    const e = try outerValue(p, c, this_mark, where);
    if (!copy) return addField(p, c, this_mark, ty.bare(), try conversions.rvalue(p, e), where);
    const o = try p.over(.unary, where, &.{e}, .{ .op = .unary, .sub = @backingInt(lex.Kind.star), .a = e });
    try check.settle(p, o);
    const own = u.types.pointee(ty);
    return addField(p, c, this_mark, own, try conversions.into(p, o, own, .{}), where);
}

/// Variable `d`, or `this`, as the text in front of lambda `c` would name it.
pub fn outerValue(p: *Parser, c: u32, d: u32, where: u32) Error!u32 {
    const u = p.u;
    const saved = .{ p.lambda, p.function, p.class, p.this_type };
    defer {
        p.lambda = saved[0];
        p.function = saved[1];
        p.class = saved[2];
        p.this_type = saved[3];
    }
    const x = u.classOf(c);
    p.lambda = x.outer_lambda;
    p.function = x.outer_function;
    p.class = x.outer_class;
    p.this_type = x.outer_this;
    const e = if (d == this_mark)
        try exprs.thisTree(p, where)
    else
        try variable(p, d, where) orelse try p.over(.name, where, &.{}, .{ .op = .name, .a = d, .ty = u.types.deref(u.decl(d).ty), .category = .lvalue });
    try check.settle(p, e);
    return e;
}

// ---- names in the body ----

/// The type of `(d)` in decltype, where nothing is captured: of a variable that the lambda copies, or
/// would copy, that of the field, which is const unless the lambda is mutable. Null: its own.
pub fn typeInside(p: *Parser, d: u32) Error!?Type {
    const u = p.u;
    const c = p.lambda;
    if (c == none or p.function == none or !isLocal(u, d) or ownerOf(u, d) == p.function) return null;
    const f = field(u, c, d);
    if (f == none and u.classOf(c).default_capture != .copy) return null;
    if (u.types.isRef(if (f == none) u.decl(d).ty else u.decl(f).ty)) return null;
    if (u.funcOf(p.function).explicit_this or u.types.node(u.decl(p.function).ty).cv & 1 == 0) return null;
    return try u.types.withCv(u.types.deref(u.decl(d).ty), true, false);
}

/// The name of variable `d` in the function being read: null when it stands for itself, else the
/// field of the lambda, which is made if it captures by default.
pub fn variable(p: *Parser, d: u32, where: u32) Error!?u32 {
    const u = p.u;
    if (blocks.isByref(u, d)) return try blocks.name(p, d, where);
    const c = p.lambda;
    // In sizeof or decltype nothing is captured.
    if (c == none or p.unevaluated != 0 or !isLocal(u, d) or ownerOf(u, d) == p.function) return null;
    var f = field(u, c, d);
    // A number stands for itself even when it was captured: a constant may need it.
    const number_like = u.types.isArithmetic(u.decl(d).ty) or u.types.kind(u.decl(d).ty) == .enum_;
    if ((f == none or number_like) and try isConstant(p, d)) return null;
    if (f == none) {
        const x = u.classOf(c);
        if (x.complete or x.default_capture == .none) return p.failAt(where, "'{s}' is not captured by the lambda", u.decl(d).name);
        if (x.block and u.types.kind(u.decl(d).ty) == .array) return p.failAt(where, "a block cannot capture the array '{s}'", u.decl(d).name);
        // A block has the reference, not a copy of what it refers to.
        f = try add(p, c, d, x.default_capture == .ref or (x.block and u.types.isRef(u.decl(d).ty)), where);
    }
    return try fieldTree(p, c, f, where);
}

/// `this` in the function being read; null when it is that function's own.
pub fn this(p: *Parser, where: u32) Error!?u32 {
    const u = p.u;
    const c = p.lambda;
    if (c == none or p.unevaluated != 0) return null;
    var f = field(u, c, this_mark);
    if (f == none) {
        if (u.classOf(c).complete or u.classOf(c).default_capture == .none) return p.failAt(where, "'this' is not captured by the lambda", none);
        f = try addThis(p, c, false, where);
    }
    const m = try fieldTree(p, c, f, where);
    if (u.types.kind(u.decl(f).ty) != .record) return m;
    return try p.over(.unary, where, &.{m}, .{ .op = .unary, .sub = @backingInt(lex.Kind.amp), .a = m });
}

pub fn fieldTree(p: *Parser, c: u32, f: u32, where: u32) Error!u32 {
    const u = p.u;
    if (u.funcOf(p.function).explicit_this) {
        // `this auto &&self`: it may be an object of a class made from the lambda's.
        const self = try check.nameOf(p, u.paramsOf(p.function)[0], where);
        const own = u.tree(self).ty;
        const whole = if (u.classType(own) == c) self else try check.convert(p, self, try u.types.lref(try u.types.withCv(u.decl(c).ty, own.is_const, own.is_volatile)));
        return p.over(.member, where, &.{whole}, .{ .op = .member, .a = whole, .b = f });
    }
    if (u.decl(p.function).flags.static) return p.failAt(where, "a static lambda captures nothing", none);
    const cv = u.types.node(u.decl(p.function).ty).cv;
    const ty = try u.types.pointer(try u.types.withCv(u.decl(c).ty, cv & 1 != 0, cv & 2 != 0));
    const o = try p.make(.{ .op = .this, .ty = ty, .loc = where, .flags = .{ .checked = true } });
    return p.over(.member, where, &.{o}, .{ .op = .member, .a = o, .b = f, .flags = .{ .arrow = true } });
}

/// Whether the variable has a value everywhere, without its object.
fn isConstant(p: *Parser, d: u32) Error!bool {
    const u = p.u;
    const x = u.decl(d);
    if (x.kind != .variable) return false;
    if (x.flags.constexpr) return true;
    if (u.types.isRef(x.ty) or x.init == none or !x.ty.is_const or x.ty.is_volatile) return false;
    if (!u.types.isInteger(x.ty) and u.types.kind(x.ty) != .enum_) return false;
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    _ = constant.value(p, x.init) catch |e| return if (e == error.NoSpace) e else false;
    return true;
}

// ---- the call operator ----

/// `(parameters) mutable noexcept -> T` of lambda `c`, for the first time or with the arguments of
/// a generic one known.
pub fn head(p: *Parser, s: *decls.Spec, d: *decls.Declarator) Error!void {
    const where = p.loc();
    s.* = .{ .loc = where, .ty = .basic(.auto), .attributes = .{} };
    d.* = .{ .ty = .basic(.auto), .loc = where, .closure = .{} };
    d.name = .{ .loc = where, .sym = try p.u.symbols.intern("operator()"), .special = .operator, .op = .l_paren };
    try decls.attributes(p, &s.attributes);
    try decls.functionSuffix(p, d);
    s.flags.@"inline" = true;
    // It is constexpr if it can be: what cannot is found when a constant needs it.
    s.flags.constexpr = true;
    s.flags.consteval = d.closure.?.is_consteval;
    s.flags.static = d.closure.?.is_static;
}

fn callOperator(p: *Parser, c: u32) Error!void {
    const u = p.u;
    const inner = u.decl(c).inner;
    const unbound = p.unbound;
    var h: ?template.Header = null;
    if (p.at(.less)) {
        p.unbound += 1;
        h = try template.header(p);
    }
    // Those of `auto` come behind the written ones; their scope becomes the parser's.
    const more = try template.invent(p, h);
    if (more != null and h == null) p.unbound += 1;
    const start = p.pos;
    var s: decls.Spec = .{};
    var d: decls.Declarator = .{ .ty = .basic(.auto) };
    if (more) |g| {
        try head(p, &s, &d);
        if (!p.at(.l_brace)) return p.fail("the body of the lambda is expected here");
        const t = try template.newTemplate(p, g, inner, inner, none, d.loc, .public, .{ .decl = 0, .kind = .function });
        p.detached = t;
        const f = try decls.declareFunction(p, &s, d, .public);
        p.detached = none;
        u.decl(f).from = none;
        const body = p.pos;
        // Nothing is read: the parameters are not bound.
        _ = try decls.functionEnd(p, f);
        const y = u.templateOf(t);
        y.pattern = f;
        y.tokens = .{ .start = start, .end = p.pos };
        y.defined = true;
        y.seen_until = u.decls.len;
        u.decl(t).name = u.decl(f).name;
        try u.makeVisible(inner, u.decl(t).name, t);
        u.classOf(c).call = t;
        p.unbound = unbound;
        p.scope = inner;
        return scan(p, c, f, body, p.pos);
    }
    try head(p, &s, &d);
    if (!p.at(.l_brace)) return p.fail("the body of the lambda is expected here");
    return callBody(p, c, &s, d);
}

/// The call operator of `c`, whose body stands here.
pub fn callBody(p: *Parser, c: u32, s: *const decls.Spec, d: decls.Declarator) Error!void {
    const u = p.u;
    const outer = p.class;
    p.class = c;
    const f = try decls.declareFunction(p, s, d, .public);
    p.class = outer;
    u.classOf(c).call = f;
    const body = p.pos;
    try p.skipBalanced();
    u.funcOf(f).body_tokens = .{ .start = body, .end = p.pos };
    u.decl(f).flags.defined = true;
    try stmts.functionBody(p, f);
}

/// What a generic lambda captures by default: every variable of the functions around that its body names.
fn scan(p: *Parser, c: u32, f: u32, start: u32, end: u32) Error!void {
    const u = p.u;
    const by_default = u.classOf(c).default_capture != .none;
    const has_this = u.classOf(c).outer_this != types.no_type;
    const scope = u.decl(f).inner;
    var i = start;
    while (i < end) : (i += 1) {
        const where = u.tokens[i].loc;
        var needs_this = u.tokens[i].kind == .kw_this;
        if (u.tokens[i].kind == .ident and !isMemberName(u, i)) if (try nameAt(p, i, scope)) |d| {
            if (packLength(u, d) != null) {
                // The body is read later, when it is not known any more which element was meant.
                if (p.pack.index != none) return p.failAt(where, "a generic lambda inside the expansion of a pack that it names is not supported yet", none);
                if (by_default and u.decl(d).kind == .parameter and ownerOfPack(u, d) != f) {
                    const l = u.decl(d).b;
                    for (0..u.list(l).len) |k| try capture(p, c, f, u.list(l)[k], where);
                }
                continue;
            }
            if (by_default) try capture(p, c, f, d, where);
            const x = u.decl(d);
            const member = u.memberOf(d) != null and !x.flags.static and (x.kind == .field or x.kind == .function or x.kind == .template);
            needs_this = member and u.memberOf(d).? != c;
        };
        if (needs_this and by_default and has_this and field(u, c, this_mark) == none) _ = try addThis(p, c, false, where);
    }
}

fn ownerOfPack(u: *const Unit, d: u32) u32 {
    const xs = u.list(u.decl(d).b);
    return ownerOf(u, if (xs.len == 0) d else xs[0]);
}

fn capture(p: *Parser, c: u32, f: u32, d: u32, where: u32) Error!void {
    const u = p.u;
    if (!isLocal(u, d) or ownerOf(u, d) == f or field(u, c, d) != none or try isConstant(p, d)) return;
    _ = try add(p, c, d, u.classOf(c).default_capture == .ref, where);
}

/// Without captures it becomes a pointer to a function. `a` of the conversion is the call operator:
/// the function pointed to calls it with no object. On 32-bit Windows there is one for each way to
/// call a function, as Clang and Visual C++ have it.
fn pointerConversion(p: *Parser, c: u32) Error!void {
    const u = p.u;
    const ty = u.decl(u.classOf(c).call).ty;
    var info = u.types.funcInfo(ty);
    // What goes without saying for a function is not the same as for a member.
    if (info.convention == .cdecl) info.convention = .usual;
    if (info.convention == .usual and !info.variadic and u.target.hasConventions() and u.target.os == .windows) {
        try pointerWith(p, c, .thiscall);
        if (u.target.msvc()) for ([_]types.Convention{ .stdcall, .fastcall }) |way| try pointerWith(p, c, way);
    }
    return pointerWith(p, c, info.convention);
}
fn pointerWith(p: *Parser, c: u32, convention: types.Convention) Error!void {
    const u = p.u;
    const call = u.classOf(c).call;
    const ty = u.decl(call).ty;
    var info = u.types.funcInfo(ty);
    info.cv = 0;
    info.convention = convention;
    const plain = try u.types.func(u.types.node(ty).a, u.types.params_of(ty), info);
    const pointer = try u.types.pointer(plain);
    const scope = try u.newScope(.function, u.decl(c).inner, none);
    const f = try u.newFunction(.{
        .kind = .function,
        .name = try u.symbols.intern("operator "),
        .loc = u.decl(c).loc,
        .scope = u.decl(c).inner,
        .inner = scope,
        .ty = try u.types.func(pointer, &.{}, .{ .cv = 1, .noexcept = true }),
        .flags = .{ .@"inline" = true, .defined = true, .constexpr = true },
        .a = call,
    }, .{ .role = .conversion, .synthesized = true, .params = u.extra.len });
    u.scope(scope).decl = f;
}
/// How the function that conversion `f` of a lambda gives wants to be called; null: `f` is none.
pub fn wayOf(u: *const unit.Unit, f: u32) ?types.Convention {
    if (u.funcOf(f).role != .conversion or !u.funcOf(f).synthesized) return null;
    return u.types.node(u.types.pointee(u.types.node(u.decl(f).ty).a)).convention;
}
