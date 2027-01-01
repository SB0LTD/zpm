//! @zpm/cxx: expressions: tokens to trees. Types, conversions and the choice between overloads
//! are check.sig's, which runs when a whole expression has been read; the tentative readings of
//! the parser never get there.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const kept = @import("kept.sig");
const features = @import("features.sig");
const literal = @import("literal.sig");
const lookup = @import("lookup.sig");
const parser = @import("parser.sig");
const access = @import("access.sig");
const decls = @import("decl.sig");
const template = @import("template.sig");
const lambdas = @import("lambda.sig");
const traits = @import("traits.sig");
const check = @import("check.sig");
const constant = @import("constant.sig");
const arg_pack = @import("arg_pack.sig");
const vectors = @import("vectors.sig");
const builtins = @import("builtins.sig");
const gnu = @import("gnu.sig");
const vla = @import("vla.sig");
const guides = @import("guides.sig");
const stmts = @import("stmt.sig");
const elements = @import("elements.sig");
const spell = @import("spell.sig");
const ms_syntax = @import("ms_syntax.sig");
const site_ = @import("site.sig");
const rules = @import("rules.sig");
const number_table = @import("number_table.sig");
const pp_tables = @import("pp_tables.sig");
const objc = @import("objc.sig");
const objc_expr = @import("objc_expr.sig");
const objc_decl = @import("objc_decl.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Type = types.Type;

// ---- whole expressions: read and checked ----

/// With commas.
pub fn expression(p: *Parser) Error!u32 {
    const e = try readExpression(p);
    try check.settle(p, e);
    return e;
}
/// The operand of `return`: check.returned settles it, as what it is converted to matters.
pub fn assignmentOrComma(p: *Parser) Error!u32 {
    return readExpression(p);
}
/// An assignment-expression: no comma outside of brackets.
pub fn assignment(p: *Parser) Error!u32 {
    const e = try readAssignment(p);
    try check.settle(p, e);
    return e;
}
/// A conditional-expression: template arguments, array bounds, values of enumerators.
pub fn constantExpression(p: *Parser) Error!u32 {
    const e = try readConditional(p);
    try check.settle(p, e);
    return e;
}
/// The width of a bit-field; an initializer can follow.
pub fn constantBeforeInitializer(p: *Parser) Error!u32 {
    return constantExpression(p);
}
/// The operand of decltype, sizeof, noexcept.
pub fn unevaluated(p: *Parser) Error!u32 {
    p.unevaluated += 1;
    defer p.unevaluated -= 1;
    return expression(p);
}

/// `{a, .b = c, d...}`. Not checked: what it means depends on what it initializes.
pub fn bracedList(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    try p.expect(.l_brace);
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    const mark = u.stack.len;
    while (!p.at(.r_brace)) {
        if (p.at(.dot) or (p.at(.l_square) and try rules.atDesignator(p))) {
            _ = try u.stack.add(try rules.designator(p));
        } else if (p.at(.table)) {
            try number_table.item(p);
        } else {
            const before = number_table.before(p);
            try p.element({}, listItem, listOpen);
            if (u.stack.len - mark > pp_tables.least and number_table.isPlain(p, p.list_type)) try number_table.fold(p, before);
        }
        if (!p.eat(.comma)) break;
    }
    try p.expect(.r_brace);
    const l = try u.popList(mark);
    return p.over(.braced, where, u.list(l), .{ .op = .braced, .b = l });
}

/// The same for an object of type `ty`.
pub fn listFor(p: *Parser, ty: Type) Error!u32 {
    const saved = p.list_type;
    p.list_type = ty;
    defer p.list_type = saved;
    return bracedList(p);
}
/// An element of a list, or what a designator names: one that is no list says nothing about the lists in it.
pub fn elementValue(p: *Parser) Error!u32 {
    if (p.at(.l_brace)) return bracedList(p);
    const saved = p.list_type;
    p.list_type = types.no_type;
    defer p.list_type = saved;
    return readAssignment(p);
}

/// Expressions up to `closer`, which is left; their trees are pushed on the stack.
pub fn expressionList(p: *Parser, closer: Kind) Error!void {
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    while (!p.at(closer)) {
        if (p.u.options.c) if (try arg_pack.spread(p)) break;
        try p.element({}, listItem, listOpen);
        if (!p.eat(.comma)) break;
    }
}

fn listItem(_: void, p: *Parser) Error!void {
    const e = try elementValue(p);
    _ = try p.u.stack.add(e);
}
fn listOpen(_: void, p: *Parser, from: u32) Error!void {
    for (p.u.stack.from(from)) |*e| {
        if (!p.isOpen(e.*)) return p.fail("'...' has no parameter pack before it");
        e.* = try p.make(.{ .op = .expansion, .a = e.*, .ty = .basic(.dependent), .flags = .{ .dependent = true }, .loc = p.u.tree(e.*).loc });
    }
}

// ---- operators ----

fn readExpression(p: *Parser) Error!u32 {
    var e = try readAssignment(p);
    while (p.at(.comma) and p.peek(1) != .ellipsis) {
        const where = p.loc();
        p.next();
        const r = try readAssignment(p);
        e = try p.over(.binary, where, &.{ e, r }, .{ .op = .binary, .sub = @backingInt(Kind.comma), .a = e, .b = r });
    }
    return e;
}

fn isAssign(k: Kind) bool {
    return switch (k) {
        .equal, .plus_equal, .minus_equal, .star_equal, .slash_equal, .percent_equal, .caret_equal, .amp_equal, .pipe_equal, .less_less_equal, .greater_greater_equal => true,
        else => false,
    };
}

pub fn readAssignment(p: *Parser) Error!u32 {
    const where = p.loc();
    switch (p.kind()) {
        .kw_throw => {
            p.next();
            const e = switch (p.kind()) {
                .semi, .r_paren, .r_square, .r_brace, .comma, .colon => none,
                else => try readAssignment(p),
            };
            return p.over(.throw, where, &.{e}, .{ .op = .throw, .a = e, .ty = .basic(.void) });
        },
        .kw_co_yield => {
            p.next();
            const e = if (p.at(.l_brace)) try bracedList(p) else try readAssignment(p);
            return p.over(.co_await, where, &.{e}, .{ .op = .co_await, .sub = @backingInt(Kind.kw_co_yield), .a = e });
        },
        else => {},
    }
    const l = try readConditional(p);
    const k = p.kind();
    if (!isAssign(k) or p.peek(1) == .ellipsis) return l;
    const at = p.loc();
    p.next();
    const r = if (p.at(.l_brace)) try bracedList(p) else try readAssignment(p);
    return p.over(.assign, at, &.{ l, r }, .{ .op = .assign, .sub = @backingInt(k), .a = l, .b = r });
}

fn readConditional(p: *Parser) Error!u32 {
    const c = try readBinary(p, 1);
    if (!p.at(.question)) return c;
    const where = p.loc();
    p.next();
    const saved = p.greater_closes;
    p.greater_closes = false;
    // `a ?: b` gives a, evaluated once.
    const short = p.at(.colon);
    const a = if (short) none else try readExpression(p);
    p.greater_closes = saved;
    try p.expect(.colon);
    const b = try readAssignment(p);
    if (short) return p.over(.conditional, where, &.{ c, b }, .{ .op = .conditional, .a = c, .c = b });
    return p.over(.conditional, where, &.{ c, a, b }, .{ .op = .conditional, .a = c, .b = a, .c = b });
}

const Infix = struct { kind: Kind, level: u8, tokens: u8 = 1 };

/// Levels from `||` (1) to `.*` (12).
fn infixAt(p: *const Parser) ?Infix {
    const k = p.kind();
    const level: u8 = switch (k) {
        .pipe_pipe => 1,
        .amp_amp => 2,
        .pipe => 3,
        .caret => 4,
        .amp => 5,
        .equal_equal, .bang_equal => 6,
        .less, .less_equal => 7,
        .greater_equal => 7,
        .greater => {
            if (p.greater_closes) return null;
            if (p.atShift()) return .{ .kind = .greater_greater, .level = 9, .tokens = 2 };
            return .{ .kind = .greater, .level = 7 };
        },
        .spaceship => 8,
        .less_less => 9,
        .plus, .minus => 10,
        .star, .slash, .percent => 11,
        .dot_star, .arrow_star => 12,
        else => return null,
    };
    return .{ .kind = k, .level = level };
}

pub const above_and: u8 = 3;

pub fn readBinary(p: *Parser, least: u8) Error!u32 {
    var l = try readCast(p);
    while (infixAt(p)) |o| {
        // `(a + ...)`: readParen's.
        if (o.level < least or p.peek(o.tokens) == .ellipsis) break;
        const where = p.loc();
        for (0..o.tokens) |_| p.next();
        const r = try readBinary(p, o.level + 1);
        l = try p.over(.binary, where, &.{ l, r }, .{ .op = .binary, .sub = @backingInt(o.kind), .a = l, .b = r });
    }
    return l;
}

/// Whether a token can begin the operand of a cast `(T) x`.
fn beginsOperand(p: *const Parser) bool {
    return switch (p.kind()) {
        .eof, .semi, .comma, .colon, .question, .dot, .arrow, .dot_star, .arrow_star, .ellipsis, .r_paren, .r_square, .r_brace => false,
        // `(T)^{ }`
        .caret => p.u.options.blocks,
        .slash, .percent, .pipe, .less, .greater, .less_less, .greater_greater, .equal_equal, .bang_equal, .less_equal, .greater_equal, .spaceship, .amp_amp, .pipe_pipe => false,
        else => |k| !isAssign(k),
    };
}

/// A cast-expression.
fn readCast(p: *Parser) Error!u32 {
    if (!p.at(.l_paren)) return readUnary(p);
    const m = p.mark();
    const where = p.loc();
    p.next();
    p.greater_closes = false;
    if (objc_decl.bridge(p)) |mark| {
        // `(__bridge T)e`
        const t = try decls.typeId(p);
        try p.expect(.r_paren);
        p.greater_closes = m.half;
        const e = try readCast(p);
        return p.over(.cast, where, &.{e}, .{ .op = .cast, .sub = @backingInt(unit.CastKind.c_style), .a = e, .ty = t, .value = mark });
    }
    const lengths = vla.begin(p);
    const read = decls.tryTypeId(p, .paren) catch |e| {
        vla.end(p, &lengths, false);
        return e;
    };
    vla.end(p, &lengths, read != null and p.at(.r_paren));
    const shape = p.written;
    if (read) |t| if (p.eat(.r_paren)) {
        p.greater_closes = m.half;
        if (p.at(.l_brace)) {
            if (p.u.types.isModified(t)) return p.failAt(where, "a compound literal whose length is not constant is not supported", none);
            // A compound literal of C: there, and for the arrays of Objective-C++, an object of the block; here the
            // same as `T{...}`.
            if (p.u.options.c or (p.u.options.objc and p.u.types.kind(t) == .array and !p.u.types.isDependent(t))) return readPostfix(p, kept.said(p, try rules.compoundLiteral(p, t, where, storageIn(p, m.pos)), shape));
            if (p.u.types.kind(t) == .array and p.function == none and p.class == none and p.unevaluated == 0 and p.unbound == 0 and !p.u.types.isDependent(t)) return readPostfix(p, try elements.fileArray(p, t, where));
            return readPostfix(p, try construct(p, t, where));
        }
        if (beginsOperand(p)) {
            const e = try readCast(p);
            return vla.finish(p, &lengths, kept.said(p, try p.over(.cast, where, &.{e}, .{ .op = .cast, .sub = @backingInt(unit.CastKind.c_style), .a = e, .ty = t }), shape), where);
        }
        p.nlengths = lengths.n;
    };
    p.back(m);
    return readUnary(p);
}

/// `(static T){...}` of C23: the words from `from` up to the braces.
fn storageIn(p: *const Parser, from: u32) rules.Storage {
    var depth: u32 = 0;
    var s: rules.Storage = .automatic;
    for (p.u.tokens[from..p.pos]) |t| switch (t.kind) {
        .l_paren, .l_brace, .l_square => depth += 1,
        .r_paren, .r_brace, .r_square => depth -|= 1,
        .kw_static => if (depth == 1 and s == .automatic) {
            s = .static;
        },
        .kw_thread_local, .kw___thread => if (depth == 1) {
            s = .thread;
        },
        else => {},
    };
    return s;
}

fn readUnary(p: *Parser) Error!u32 {
    const where = p.loc();
    const k = p.kind();
    switch (k) {
        .plus, .minus, .bang, .tilde, .star, .plus_plus, .minus_minus => {
            p.next();
            const e = try readCast(p);
            return p.over(.unary, where, &.{e}, .{ .op = .unary, .sub = @backingInt(k), .a = e });
        },
        .amp => {
            p.next();
            if (p.at(.ident) or p.at(.colon_colon)) {
                // `&C::f` is a pointer to a member, unless something is done with the member first.
                const m = p.mark();
                const n = try readName(p, true);
                const alone = switch (p.kind()) {
                    .dot, .arrow, .l_paren, .l_square, .l_brace, .plus_plus, .minus_minus => false,
                    else => true,
                };
                if (alone) return p.over(.unary, where, &.{n}, .{ .op = .unary, .sub = @backingInt(k), .a = n });
                p.back(m);
            }
            const e = try readCast(p);
            return p.over(.unary, where, &.{e}, .{ .op = .unary, .sub = @backingInt(k), .a = e, .flags = .{ .alt = true } });
        },
        .amp_amp => {
            p.next();
            if (!p.at(.ident) or p.function == none) return p.fail("the name of a label of the function is expected here");
            const d = try stmts.label(p, p.token().sym);
            // A computed goto may come to it.
            p.u.decl(d).flags.used = true;
            p.next();
            return p.over(.label_address, where, &.{}, .{ .op = .label_address, .a = d, .ty = try p.u.types.pointer(.basic(.void)) });
        },
        .kw___extension__ => {
            p.next();
            return readCast(p);
        },
        .kw_sizeof => {
            p.next();
            if (p.at(.ellipsis)) return sizeofPack(p, where);
            const lengths = vla.begin(p);
            const read = typeInParens(p) catch |e| {
                vla.end(p, &lengths, false);
                return e;
            };
            vla.end(p, &lengths, read != null);
            if (read) |t| return vla.finish(p, &lengths, kept.said(p, try p.over(.sizeof_type, where, &.{}, .{ .op = .sizeof_type, .a = t.raw(), .flags = dependence(p, t) }), p.written), where);
            const e = try readUnary(p);
            return p.over(.sizeof_value, where, &.{e}, .{ .op = .sizeof_value, .a = e });
        },
        .kw_alignof => {
            p.next();
            const word = if (p.at(.l_paren) and p.peek(1) == .ident and p.peek(2) == .r_paren) p.u.tokens[p.pos + 1].sym else none;
            const t = try typeInParens(p) orelse {
                // GNU C: of a variable or member that may have its own.
                p.unevaluated += 1;
                const read = readUnary(p);
                p.unevaluated -= 1;
                const e = try read;
                if (p.isDependentTree(e)) return p.unsupported("alignof takes a type");
                return integer(p, where, try gnu.alignmentOf(p, e), p.u.types.sizeType());
            };
            if (word != none) if (try gnu.aliasAlignment(p, word)) |n| return integer(p, where, n, p.u.types.sizeType());
            return kept.said(p, try p.over(.alignof_type, where, &.{}, .{ .op = .alignof_type, .a = t.raw(), .flags = dependence(p, t) }), p.written);
        },
        .kw_noexcept => {
            p.next();
            try p.expect(.l_paren);
            const e = try inBrackets(p);
            try p.expect(.r_paren);
            return p.over(.noexcept_value, where, &.{e}, .{ .op = .noexcept_value, .a = e, .ty = .basic(.bool) });
        },
        .kw_co_await => {
            p.next();
            const e = try readCast(p);
            return p.over(.co_await, where, &.{e}, .{ .op = .co_await, .sub = @backingInt(Kind.kw_co_await), .a = e });
        },
        .kw_new => return readNew(p, false),
        .kw_delete => return readDelete(p, false),
        .colon_colon => {
            if (p.peek(1) == .kw_new) {
                p.next();
                return readNew(p, true);
            }
            if (p.peek(1) == .kw_delete) {
                p.next();
                return readDelete(p, true);
            }
        },
        .kw___real__, .kw___imag__ => {
            p.next();
            const e = try readCast(p);
            return p.over(.unary, where, &.{e}, .{ .op = .unary, .sub = @backingInt(k), .a = e });
        },
        else => {},
    }
    return readPostfix(p, try readPrimary(p));
}

pub fn dependence(p: *const Parser, t: Type) unit.TreeFlags {
    return .{ .dependent = p.u.types.isDependent(t), .open_pack = p.u.types.node(t).open_pack };
}

/// An expression inside brackets: `>` is an operator again.
fn inBrackets(p: *Parser) Error!u32 {
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    return readExpression(p);
}

/// C++23: what is between `[` and `]` when that is not one expression but none, several or a pack; a list
/// then, and the `]` is read. Null, with nothing read, for one.
fn manyInBrackets(p: *Parser) Error!?u32 {
    const ts = p.u.tokens;
    var depth: u32 = 0;
    var i = p.pos;
    const many = if (p.at(.r_square)) true else while (i < ts.len) : (i += 1) switch (ts[i].kind) {
        .l_paren, .l_brace, .l_square => depth += 1,
        .r_paren, .r_brace, .r_square => {
            if (depth == 0) break false;
            depth -= 1;
        },
        // A comma in `<...>` only looks like one: then the list has one element, and that is as good.
        .comma, .ellipsis => if (depth == 0) break true,
        .semi, .eof => break false,
        else => {},
    } else false;
    if (!many) return null;
    const mark = p.u.stack.len;
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    try expressionList(p, .r_square);
    try p.expect(.r_square);
    return try p.u.popList(mark);
}

/// `(T)` after sizeof and the like; null, with nothing read, for an expression.
pub fn typeInParens(p: *Parser) Error!?Type {
    if (!p.at(.l_paren)) return null;
    const m = p.mark();
    p.next();
    p.greater_closes = false;
    if (try decls.tryTypeId(p, .paren)) |t| if (p.eat(.r_paren)) {
        p.greater_closes = m.half;
        return t;
    };
    p.back(m);
    return null;
}

fn sizeofPack(p: *Parser, where: u32) Error!u32 {
    const u = p.u;
    p.next();
    try p.expect(.l_paren);
    if (!p.at(.ident)) return p.fail("the name of a parameter pack is expected here");
    const n = try lookup.unqualified(u, p.scope, p.token().sym, p.limit, .any);
    const d = n.one(u);
    u.stack.len = n.mark;
    if (d == none) return p.failAt(where, "a parameter pack is expected in sizeof...", none);
    const x = u.decl(d);
    p.next();
    try p.expect(.r_paren);
    if (x.kind == .template_param and u.paramOf(d).pack) {
        return p.make(.{ .op = .sizeof_pack, .a = d, .ty = try check.sizeType(p), .flags = .{ .dependent = true }, .loc = where });
    }
    if (!x.flags.pack) return p.failAt(where, "'{s}' is no parameter pack", x.name);
    // One of a template that is not instantiated.
    if (x.kind == .parameter and x.b == none) return p.make(.{ .op = .sizeof_pack, .a = d, .ty = try check.sizeType(p), .flags = .{ .dependent = true }, .loc = where });
    // One that holds the elements of a pack that is not known yet.
    if (x.kind != .parameter) for (u.types.argsOf(x.args)) |a| if (parser.isExpansion(u, a)) {
        return p.make(.{ .op = .sizeof_pack, .a = d, .ty = try check.sizeType(p), .flags = .{ .dependent = true }, .loc = where });
    };
    const count: usize = if (x.kind == .parameter) u.list(x.b).len else u.types.argsOf(x.args).len;
    return integer(p, where, count, try check.sizeType(p));
}

/// A constant that is known already.
pub fn integer(p: *Parser, where: u32, value: u128, ty: Type) Error!u32 {
    const high: u64 = @intCast(value >> 64);
    return p.make(.{ .op = .int, .value = @truncate(value), .a = @truncate(high), .b = @intCast(high >> 32), .ty = ty, .loc = where, .flags = .{ .checked = true } });
}
/// The bits of an `int` tree.
pub fn integerOf(t: *const unit.Tree) u128 {
    return t.value | (@as(u128, t.a) << 64) | (@as(u128, t.b) << 96);
}

/// At the name of a class template alone: a type whose arguments are still to be found.
fn withoutArguments(p: *Parser) Error!?Type {
    const u = p.u;
    if (!p.at(.ident) and !p.at(.colon_colon)) return null;
    const m = p.mark();
    u.log.quiet += 1;
    defer u.log.quiet -= 1;
    const n = p.name(.{}) catch |e| {
        if (e == error.NoSpace) return e;
        p.back(m);
        return null;
    };
    if (n.args == none and n.special == .plain and n.as_type == types.no_type and guides.canFind(p, n.decl)) return try u.types.classOf(n.decl);
    p.back(m);
    return null;
}

fn readNew(p: *Parser, is_global: bool) Error!u32 {
    const u = p.u;
    const where = p.loc();
    p.next();
    const mark = u.stack.len;
    var paren_type: ?Type = null;
    if (p.at(.l_paren)) {
        // Arguments of operator new, or the type in parentheses.
        const m = p.mark();
        p.next();
        if (try decls.tryTypeId(p, .paren)) |t| {
            try p.expect(.r_paren);
            paren_type = t;
        } else {
            p.back(m);
            p.next();
            try expressionList(p, .r_paren);
            try p.expect(.r_paren);
        }
    }
    const placed = try u.popList(mark);
    var size: u32 = none;
    var open = false;
    var t: Type = undefined;
    if (paren_type orelse try typeInParens(p)) |x| {
        t = x;
        if (u.types.kind(t) == .array and !u.types.node(t).flags.unknown) {
            const n = u.types.node(t).*;
            size = if (n.flags.by_expr) n.b else try integer(p, where, u.types.arrayLen(t), try check.sizeType(p));
            t = n.a;
        }
    } else {
        if (try withoutArguments(p)) |x| t = x else {
            p.only_type = true;
            const s = try decls.specifiers(p, false);
            if (s.ty == types.no_type) return p.fail("a type is expected after 'new'");
            t = s.ty;
        }
        while (true) switch (p.kind()) {
            .star => {
                p.next();
                t = try u.types.pointer(t);
            },
            .kw_const => {
                p.next();
                t = try u.types.withCv(t, true, false);
            },
            .kw_volatile => {
                p.next();
                t = try u.types.withCv(t, false, true);
            },
            else => break,
        };
        if (p.eat(.l_square)) {
            // `new T[]{...}` has as many as there are values.
            open = p.at(.r_square);
            if (!open) size = try inBrackets(p);
            try p.expect(.r_square);
            // More bounds are constants and a part of the type.
            var bounds: [8]u64 = undefined;
            var n: usize = 0;
            while (p.eat(.l_square)) {
                if (n == bounds.len) return error.NoSpace;
                const e = try constantExpression(p);
                try p.expect(.r_square);
                if (p.isDependentTree(e)) return p.unsupported("this dependent array is not supported yet");
                bounds[n] = try constant.unsigned(p, e);
                n += 1;
            }
            while (n > 0) {
                n -= 1;
                t = try u.types.array(t, bounds[n]);
            }
        }
    }
    var init: u32 = none;
    if (p.at(.l_brace)) {
        init = try bracedList(p);
    } else if (p.eat(.l_paren)) {
        const from = u.stack.len;
        try expressionList(p, .r_paren);
        try p.expect(.r_paren);
        const l = try u.popList(from);
        init = try p.over(.construct, where, u.list(l), .{ .op = .construct, .b = l });
        u.tree(init).ty = t;
    }
    if (open and init == none) return p.failAt(where, "the length of the new array is not known", none);
    const e = try p.over(.new, where, u.list(placed), .{ .op = .new, .a = init, .b = placed, .c = size, .ty = try u.types.pointer(t), .flags = .{ .alt = is_global, .braces = open } });
    const x = u.tree(e);
    x.flags.dependent = x.flags.dependent or p.isDependentTree(init) or p.isDependentTree(size);
    x.flags.open_pack = x.flags.open_pack or p.isOpen(init) or p.isOpen(size);
    return e;
}

fn readDelete(p: *Parser, is_global: bool) Error!u32 {
    const where = p.loc();
    p.next();
    const array = p.at(.l_square) and p.peek(1) == .r_square;
    if (array) {
        p.next();
        p.next();
    }
    const e = try readCast(p);
    return p.over(.delete, where, &.{e}, .{ .op = .delete, .a = e, .ty = .basic(.void), .flags = .{ .alt = is_global, .braces = array } });
}

fn readPostfix(p: *Parser, first: u32) Error!u32 {
    const u = p.u;
    var e = first;
    while (true) {
        const where = p.loc();
        switch (p.kind()) {
            .l_square => {
                // `requires C<T> [[nodiscard]] int f();`: two of them always begin attributes.
                if (decls.atBrackets(p)) return e;
                p.next();
                if (u.options.standard >= 23) if (try manyInBrackets(p)) |l| {
                    const flags = p.isDependentTree(e);
                    e = try p.over(.index, where, u.list(l), .{ .op = .index, .a = e, .c = l, .flags = .{ .dependent = flags, .open_pack = p.isOpen(e) } });
                    continue;
                };
                const i = if (p.at(.l_brace)) try bracedList(p) else try inBrackets(p);
                try p.expect(.r_square);
                e = try p.over(.index, where, &.{ e, i }, .{ .op = .index, .a = e, .b = i });
            },
            .l_paren => {
                p.next();
                const mark = u.stack.len;
                try expressionList(p, .r_paren);
                try p.expect(.r_paren);
                const l = try u.popList(mark);
                const flags = p.isDependentTree(e);
                e = try p.over(.call, where, u.list(l), .{ .op = .call, .a = e, .b = l, .flags = .{ .dependent = flags, .open_pack = p.isOpen(e) } });
            },
            .plus_plus, .minus_minus => {
                const k = p.kind();
                p.next();
                e = try p.over(.postfix, where, &.{e}, .{ .op = .postfix, .sub = @backingInt(k), .a = e });
            },
            .dot, .arrow => {
                const arrow = p.at(.arrow);
                p.next();
                e = try readMember(p, e, arrow, where);
            },
            else => return e,
        }
    }
}

fn readMember(p: *Parser, object: u32, arrow: bool, where: u32) Error!u32 {
    const u = p.u;
    var e = object;
    if (!p.isDependentTree(e)) {
        // The name is looked up in the class: its type must be known now.
        try check.settle(p, e);
        if (arrow) e = try check.arrowOperand(p, e);
    }
    if (p.isDependentTree(e)) {
        _ = p.eat(.kw_template);
        const n = try p.name(.{ .object = .basic(.dependent) });
        if (n.special == .conversion) return p.failAt(n.loc, "a conversion function of a dependent object is not supported yet", none);
        return p.over(.dependent_member, where, &.{e}, .{ .op = .dependent_member, .a = e, .b = n.sym, .c = n.args, .flags = .{ .arrow = arrow } });
    }
    if (!arrow and objc.pointee(u, u.tree(e).ty) != null) return objc_expr.member(p, e, where);
    const t = if (arrow) u.types.pointee(u.tree(e).ty) else u.tree(e).ty;
    const class = u.classType(t);
    if (class) |c| {
        if (!u.classOf(c).complete and !u.classOf(c).being_defined) try template.complete(p, c, where);
    } else if (p.at(.ident) and elements.hasNames(&u.types, t)) {
        return elements.named(p, e, arrow, where);
    } else if (!p.at(.tilde) and p.peek(1) != .colon_colon) return p.fail("this object has no members");
    const n = try p.name(.{ .object = t });
    if (class == null) {
        if (n.special != .destructor) return p.failAt(n.loc, "this object has no members", none);
        return p.over(.pseudo_destroy, where, &.{e}, .{ .op = .pseudo_destroy, .a = e, .flags = .{ .arrow = arrow } });
    }
    if (!n.found()) return p.failAt(n.loc, "the class has no member '{s}'", n.sym);
    if (n.ambiguous) return p.failAt(n.loc, "'{s}' is in more than one base", n.sym);
    return memberTree(p, e, &n, arrow, where);
}

/// Whether one of the functions in the list is a static member, or a template of one.
fn anyStatic(p: *const Parser, l: u32) bool {
    const u = p.u;
    for (u.list(l)) |d| {
        if (u.decl(d).kind == .function and u.decl(d).flags.static) return true;
        if (u.decl(d).kind == .template and u.templateOf(d).pattern != none and u.decl(u.templateOf(d).pattern).flags.static) return true;
    }
    return false;
}

fn isFunction(p: *const Parser, d: u32) bool {
    const u = p.u;
    const x = u.decl(d);
    if (x.kind == .function) return true;
    if (x.kind != .template) return false;
    const t = u.templateOf(d).pattern;
    return t != none and u.decl(t).kind == .function;
}

fn memberTree(p: *Parser, object: u32, n: *const parser.Name, arrow: bool, where: u32) Error!u32 {
    const u = p.u;
    var x: unit.Tree = .{ .op = .member, .a = object, .b = n.decl, .c = n.args, .value = access.keep(n.naming), .flags = .{ .arrow = arrow, .qualified = n.qualified } };
    if (n.decl == none or isFunction(p, n.decl)) {
        x.flags.set = true;
        x.b = if (n.decl == none) n.set else try u.makeList(&.{n.decl});
    } else switch (u.decl(n.decl).kind) {
        .field, .variable, .enumerator => {},
        else => return p.failAt(n.loc, "'{s}' is no member with a value", n.sym),
    }
    const e = try p.over(.member, where, &.{object}, x);
    givenArgs(p, e, n.args);
    return e;
}

/// Tree `e` is a name with template arguments `args`, or none: it depends on what they depend on.
fn givenArgs(p: *Parser, e: u32, args: types.Args) void {
    const u = p.u;
    if (args == none) return;
    const f = &u.tree(e).flags;
    f.dependent = f.dependent or u.types.argsDependent(args);
    f.open_pack = f.open_pack or u.types.argsOpen(args);
}

// ---- primary expressions ----

/// A number, a character, `true` or `false`.
pub fn literalAt(p: *Parser) Error!u32 {
    const e = try readPrimary(p);
    try check.settle(p, e);
    return e;
}

fn readPrimary(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    switch (p.kind()) {
        .number => return readNumber(p),
        .char_lit => return readCharacter(p),
        .string_lit => return readString(p),
        .kw_true, .kw_false => {
            const v = p.at(.kw_true);
            p.next();
            return integer(p, where, @intFromBool(v), .basic(.bool));
        },
        .kw_nullptr, .kw___null => {
            const is_ptr = p.at(.kw_nullptr);
            p.next();
            if (!is_ptr) return integer(p, where, 0, .basic(.long));
            return p.make(.{ .op = .null_ptr, .ty = .basic(.nullptr), .loc = where, .flags = .{ .checked = true } });
        },
        .kw_this => {
            if (p.this_type == types.no_type) return p.fail("'this' has no meaning here");
            p.next();
            return thisTree(p, where);
        },
        .l_paren => return readParen(p),
        .l_square => return if (objc_expr.atMessage(p)) objc_expr.message(p) else lambdas.expression(p),
        .at => return objc_expr.at(p),
        .caret => return if (u.options.blocks) lambdas.expression(p) else p.fail("blocks are switched off: -fblocks"),
        .kw__Generic => return rules.generic(p),
        .kw_requires => return traits.requiresExpression(p),
        .kw_typeid => {
            p.next();
            if (!u.options.rtti) return p.failAt(where, "typeid needs RTTI, which is switched off", none);
            if (try typeInParens(p)) |t| return p.over(.type_id, where, &.{}, .{ .op = .type_id, .a = t.raw(), .flags = dependence(p, t) });
            try p.expect(.l_paren);
            const e = try inBrackets(p);
            try p.expect(.r_paren);
            // `b` says that `a` is an expression.
            return p.over(.type_id, where, &.{e}, .{ .op = .type_id, .a = e, .b = 0 });
        },
        .kw_static_cast, .kw_dynamic_cast, .kw_const_cast, .kw_reinterpret_cast => {
            const how: unit.CastKind = switch (p.kind()) {
                .kw_static_cast => .static,
                .kw_dynamic_cast => .dynamic,
                .kw_const_cast => .constant,
                else => .reinterpret,
            };
            p.next();
            try p.expect(.less);
            const saved = p.greater_closes;
            p.greater_closes = true;
            const t = try decls.typeAlone(p);
            p.greater_closes = saved;
            try p.expect(.greater);
            try p.expect(.l_paren);
            const e = try inBrackets(p);
            try p.expect(.r_paren);
            return p.over(.cast, where, &.{e}, .{ .op = .cast, .sub = @backingInt(how), .a = e, .ty = t });
        },
        .kw___builtin_bit_cast => {
            p.next();
            try p.expect(.l_paren);
            const t = try decls.typeId(p);
            try p.expect(.comma);
            const e = try readAssignment(p);
            try p.expect(.r_paren);
            return p.over(.cast, where, &.{e}, .{ .op = .cast, .sub = @backingInt(unit.CastKind.bit), .a = e, .ty = t });
        },
        .kw___builtin_convertvector => {
            p.next();
            try p.expect(.l_paren);
            const e = try readAssignment(p);
            try p.expect(.comma);
            const t = try decls.typeId(p);
            try p.expect(.r_paren);
            return kept.said(p, try p.over(.cast, where, &.{e}, .{ .op = .cast, .sub = @backingInt(unit.CastKind.lanes), .a = e, .ty = t }), p.written);
        },
        .kw___builtin_va_arg => {
            p.next();
            try p.expect(.l_paren);
            const e = try readAssignment(p);
            try p.expect(.comma);
            const lengths = vla.begin(p);
            const read = decls.typeId(p);
            vla.end(p, &lengths, true);
            const t = try read;
            try p.expect(.r_paren);
            return vla.finish(p, &lengths, kept.said(p, try p.over(.va_arg, where, &.{e}, .{ .op = .va_arg, .a = e, .ty = t.tight() }), p.written), where);
        },
        .kw___builtin_offsetof => return builtins.offsetOf(p, false),
        .kw___func__, .kw___FUNCTION__, .kw___PRETTY_FUNCTION__ => {
            if (p.function == none) return p.fail("there is no function here");
            var buf: [4096]u8 = undefined;
            const s = if (p.at(.kw___PRETTY_FUNCTION__)) spell.pretty(u, p.function, &buf) else spell.short(u, p.function, &buf);
            p.next();
            const at = try u.strings.addAll(s);
            return stringTree(p, where, at, @intCast(s.len), .char);
        },
        .kw_typename => {
            p.next();
            const n = try p.name(.{ .want_type = true });
            const t = try decls.typeOfName(p, &n) orelse return p.failAt(n.loc, "'{s}' is no type", n.sym);
            return construct(p, t, where);
        },
        .ident => {
            if (try ms_syntax.primary(p)) |e| return e;
            if (u.options.c) if (try gnu.primary(p)) |e| return e;
            if (try site_.primary(p)) |e| return e;
            if (std.meta.stringToEnum(features.Trait, u.text(p.token().sym))) |t| {
                if (p.peek(1) == .l_paren and !t.givesType()) return traits.traitValue(p, t);
            }
            if (u.options.objc) if (try objc_expr.atName(p)) |e| return e;
        },
        else => {},
    }
    if (p.at(.ident) or p.at(.colon_colon) or p.at(.kw_operator)) {
        const e = try readName(p, false);
        const x = u.tree(e);
        // A type: `T(x)`, `T{x}`.
        if (x.op == .nothing and x.a != none) return construct(p, .of(x.a), where);
        return e;
    }
    if (p.at(.kw_decltype) or try decls.atType(p)) {
        if (p.at(.kw_decltype)) {
            // decltype(x)::name
            const m = p.mark();
            p.next();
            try p.skipBalanced();
            const more = p.at(.colon_colon);
            p.back(m);
            if (more) {
                const n = try p.name(.{});
                return nameTree(p, &n, false);
            }
            return construct(p, try decls.decltypeSpecifier(p), where);
        }
        // `int(x)`, `unsigned(x)`: one word.
        const k = p.kind();
        const m = p.mark();
        p.next();
        if (!p.at(.l_paren) and !p.at(.l_brace)) return p.failAt(where, "an expression is expected here", none);
        p.back(m);
        const t = try simpleType(p, k) orelse return p.fail("an expression is expected here");
        return construct(p, t, where);
    }
    return p.fail("an expression is expected here");
}

fn simpleType(p: *Parser, k: Kind) Error!?Type {
    const t: types.Kind = switch (k) {
        .kw_void => .void,
        .kw_bool => .bool,
        .kw_char => .char,
        .kw_char8_t => .char8,
        .kw_char16_t => .char16,
        .kw_char32_t => .char32,
        .kw_wchar_t => .wchar,
        .kw_short => .short,
        .kw_int, .kw_signed => .int,
        .kw_unsigned => .uint,
        .kw_long => .long,
        .kw_float => .float,
        .kw_double => .double,
        .kw___int128 => if (p.u.target.hasInt128()) .int128 else return p.fail("__int128 is not supported on this processor"),
        .kw___float128 => p.u.types.quad(),
        .kw__Float16 => .float16,
        .kw___fp16 => .fp16,
        .kw_auto => .auto,
        else => return null,
    };
    p.next();
    return Type.basic(t);
}

pub fn thisTree(p: *Parser, where: u32) Error!u32 {
    if (p.u.options.objc) if (try objc_expr.selfTree(p, where)) |e| return e;
    if (try lambdas.this(p, where)) |e| return e;
    return p.over(.this, where, &.{}, .{ .op = .this, .ty = p.this_type });
}

/// `(args)` or `{args}` after a type.
fn construct(p: *Parser, t: Type, where: u32) Error!u32 {
    const u = p.u;
    if (p.at(.l_brace)) {
        const l = try bracedList(p);
        return p.over(.construct, where, &.{l}, .{ .op = .construct, .b = u.tree(l).b, .ty = t, .flags = .{ .braces = true } });
    }
    if (!p.at(.l_paren)) return p.fail("'(' or '{' is expected after a type");
    p.next();
    const mark = u.stack.len;
    try expressionList(p, .r_paren);
    try p.expect(.r_paren);
    const l = try u.popList(mark);
    const xs = u.list(l);
    // With one argument it is a cast.
    if (xs.len == 1 and u.tree(xs[0]).op != .braced and u.tree(xs[0]).op != .expansion and u.types.kind(t) != .record and u.types.kind(t) != .auto and !u.types.isDependent(t)) {
        return p.over(.cast, where, xs, .{ .op = .cast, .sub = @backingInt(unit.CastKind.functional), .a = xs[0], .ty = t });
    }
    return p.over(.construct, where, xs, .{ .op = .construct, .b = l, .ty = t });
}

// ---- names ----

/// Whether a name means anything here.
pub fn isKnown(p: *Parser, s: base.Sym) Error!bool {
    const f = try lookup.unqualified(p.u, p.scope, s, p.limit, .any);
    defer p.u.stack.len = f.mark;
    return f.items(p.u).len != 0;
}
/// A name in `__asm { }`, with members behind it: `x`, `x.y`.
pub fn nameForAsm(p: *Parser) Error!u32 {
    const where = p.loc();
    var e = if (p.at(.kw_this)) try readPrimary(p) else try readName(p, false);
    if (p.u.tree(e).op == .nothing) return p.failAt(where, "a type is not supported in __asm", none);
    while (p.at(.dot)) {
        p.next();
        e = try readMember(p, e, false, where);
    }
    if (!p.isDependentTree(e)) try check.settle(p, e);
    return e;
}

/// A name as an expression. When it is a type: a tree `nothing` with the type in `a`.
fn readName(p: *Parser, address: bool) Error!u32 {
    const n = try p.name(.{});
    return nameTree(p, &n, address);
}

pub fn nameTree(p: *Parser, n: *const parser.Name, address: bool) Error!u32 {
    const u = p.u;
    const where = n.loc;
    if (n.dependent(u)) {
        const e = try p.make(.{ .op = .dependent_name, .a = n.qualifier.raw(), .b = n.sym, .c = n.args, .value = @as(u64, n.start) + 1, .ty = .basic(.dependent), .flags = .{ .dependent = true }, .loc = where });
        u.tree(e).flags.open_pack = u.types.node(n.qualifier).open_pack or (n.args != none and u.types.argsOpen(n.args));
        return e;
    }
    if (n.ambiguous) return p.failAt(where, "'{s}' could mean several things", n.sym);
    if (!n.found()) {
        // The arguments of a call can still bring a function in.
        // Built-in functions are in no namespace, but may be written as if they were in the global one.
        const own = n.qualified and std.mem.startsWith(u8, u.text(n.sym), "__builtin_") and features.hasBuiltin(u.text(n.sym));
        // operator new and delete are there without a declaration.
        const always = n.op == .kw_new or n.op == .kw_delete;
        if (p.at(.l_paren) and (!n.qualified or own or always)) return p.make(.{ .op = .overloads, .a = none, .b = n.args, .c = n.sym, .ty = .basic(.overloaded), .loc = where });
        return p.failAt(where, "'{s}' is not declared", n.sym);
    }
    const concept = decls.conceptOf(p, n);
    if (concept != none) {
        if (n.args == none) return p.failAt(where, "the concept '{s}' needs arguments", n.sym);
        return traits.conceptValue(p, concept, n.args, n.start, where);
    }
    if (try decls.typeOfName(p, n)) |t| return p.make(.{ .op = .nothing, .a = t.raw(), .loc = where });
    if (n.decl == none or isFunction(p, n.decl)) {
        const l = if (n.decl == none) n.set else try u.makeList(&.{n.decl});
        const member = u.memberOf(u.list(l)[0]) != null;
        // `callback = f;`: a static one as a value needs no object.
        const called = p.at(.l_paren) or (p.at(.r_paren) and p.peek(1) == .l_paren);
        if (member and p.this_type != types.no_type and !address and (called or !anyStatic(p, l)) and reaches(p, u.memberOf(u.list(l)[0]).?)) {
            return memberTree(p, try thisTree(p, where), n, true, where);
        }
        const e = try p.make(.{ .op = .overloads, .a = l, .b = n.args, .c = n.sym, .value = access.keep(n.naming), .ty = .basic(.overloaded), .loc = where, .flags = .{ .qualified = n.qualified } });
        givenArgs(p, e, n.args);
        return e;
    }
    var d = n.decl;
    // A field is asked about below, or by `check` with its object.
    if (n.naming != none and u.decl(d).kind != .field) try access.ask(p, .{ .d = d, .naming = n.naming, .where = where });
    switch (u.decl(d).kind) {
        // Only `&C::m` is a pointer to a member: `&m` is where the member of this object is.
        .field => {
            if (check.unnamedVariable(u, u.memberOf(d).?)) |v| {
                // Of an unnamed union that is a variable.
                const whole = if (try lambdas.variable(p, v, where)) |e| e else try p.over(.name, where, &.{}, .{ .op = .name, .a = v, .ty = u.decl(v).ty, .category = .lvalue });
                return p.over(.member, where, &.{whole}, .{ .op = .member, .a = whole, .b = d });
            }
            if (!(address and n.qualified) and p.this_type != types.no_type) return memberTree(p, try thisTree(p, where), n, true, where);
            // A pointer to a protected member has to be made through the class that asks.
            if (n.naming != none) try access.ask(p, .{ .d = d, .naming = n.naming, .object = if (address) n.naming else none, .where = where });
        },
        .template => {
            // `pair(1, 2)`
            if (n.args == none and guides.canFind(p, d) and (p.at(.l_paren) or p.at(.l_brace))) return p.make(.{ .op = .nothing, .a = (try u.types.classOf(d)).raw(), .loc = where });
            // A variable template; without arguments it means nothing.
            if (n.args == none) return p.failAt(where, "the template '{s}' needs arguments", n.sym);
            if (u.types.argsDependent(n.args)) {
                return p.make(.{ .op = .name, .a = d, .b = n.args, .value = @as(u64, n.start) + 1, .ty = .basic(.dependent), .flags = .{ .dependent = true, .open_pack = u.types.argsOpen(n.args) }, .loc = where });
            }
            d = try template.variableFor(p, d, n.args, where);
        },
        .template_param => {
            return p.make(.{ .op = .name, .a = d, .ty = u.decl(d).ty, .flags = .{ .dependent = true, .open_pack = u.paramOf(d).pack }, .loc = where });
        },
        .variable => if (u.decl(d).flags.pack) {
            // A bound pack of constants.
            const as = u.types.argsOf(u.decl(d).args);
            const i = p.packElement(@intCast(as.len)) orelse return p.placeholder(where);
            return template.valueOfArg(p, p.elementOf(as[i]), where);
        },
        .parameter => if (u.decl(d).flags.pack) {
            if (u.decl(d).b == none) return p.make(.{ .op = .name, .a = d, .ty = .basic(.dependent), .flags = .{ .dependent = true, .open_pack = true }, .loc = where });
            const xs = u.list(u.decl(d).b);
            const i = p.packElement(@intCast(xs.len)) orelse return p.placeholder(where);
            d = xs[i];
        },
        .enumerator, .binding => {},
        .namespace => return p.failAt(where, "'{s}' is a namespace", n.sym),
        else => return p.failAt(where, "'{s}' is no value", n.sym),
    }
    const x = u.decl(d);
    // A constant template argument stands for its value.
    if (x.kind == .variable and x.a == template.bound_value) return copyOf(p, x.init, where);
    if (try lambdas.variable(p, d, where)) |e| return e;
    return p.over(.name, where, &.{}, .{ .op = .name, .a = d, .ty = u.types.deref(x.ty), .category = .lvalue, .flags = .{ .qualified = n.qualified } });
}

fn copyOf(p: *Parser, e: u32, where: u32) Error!u32 {
    var x = p.u.tree(e).*;
    x.loc = where;
    return p.make(x);
}

/// Whether `this` has a part of class `c`.
fn reaches(p: *const Parser, c: u32) bool {
    const own = p.u.classType(p.u.types.pointee(p.this_type)) orelse return false;
    return lookup.derives(p.u, own, c) or own == c;
}

// ---- parentheses and folds ----

const Dots = struct { at: u32, end: u32 };

/// Inside parentheses that begin at the token before `p.pos`: where `...` stands outside of inner brackets.
fn findDots(p: *const Parser) ?Dots {
    var depth: u32 = 0;
    var at: u32 = none;
    var i = p.pos;
    while (i < p.u.tokens.len) : (i += 1) switch (p.u.tokens[i].kind) {
        .l_paren, .l_brace, .l_square => depth += 1,
        .r_paren, .r_brace, .r_square => {
            if (depth == 0) return if (at == none) null else .{ .at = at, .end = i };
            depth -= 1;
        },
        .ellipsis => if (depth == 0) {
            // `f<Ts...>` is no fold: an operator stands on one side.
            const before = p.u.tokens[i - 1].kind;
            const after = p.u.tokens[i + 1].kind;
            if ((i == p.pos and foldOperator(after)) or (foldOperator(before) and before != .greater) or (before == .greater and p.u.tokens[i - 1].flags.space and foldOperator(after))) at = i;
        },
        // The body of a lambda has some of its own.
        .semi => if (depth == 0) return null,
        .eof => return null,
        else => {},
    };
    return null;
}

fn foldOperator(k: Kind) bool {
    return isAssign(k) or switch (k) {
        .plus, .minus, .star, .slash, .percent, .caret, .amp, .pipe, .less_less, .greater, .equal_equal, .bang_equal, .less, .less_equal, .greater_equal, .amp_amp, .pipe_pipe, .comma, .dot_star, .arrow_star => true,
        else => false,
    };
}

fn readParen(p: *Parser) Error!u32 {
    const where = p.loc();
    p.next();
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    if (p.at(.l_brace)) {
        const s = try stmts.statementExpression(p);
        try p.expect(.r_paren);
        return s;
    }
    if (findDots(p)) |d| return readFold(p, d, where);
    const e = try readExpression(p);
    try p.expect(.r_paren);
    return p.over(.paren, where, &.{e}, .{ .op = .paren, .a = e });
}

fn foldKind(p: *Parser) Error!Kind {
    if (p.atShift()) {
        p.next();
        p.next();
        return .greater_greater;
    }
    const k = p.kind();
    if (!foldOperator(k)) return p.fail("an operator is expected here");
    p.next();
    return k;
}

/// The operand at the current token, once for every element of the packs in it: trees on the
/// stack. Null, and one tree, when no bound pack is named. Leaves the position behind it.
fn foldOperand(p: *Parser) Error!?u32 {
    const u = p.u;
    const m = p.mark();
    const outer = p.pack;
    p.pack = .{ .bound = outer.bound, .counting = true };
    u.log.quiet += 1;
    const counting = readCast(p);
    u.log.quiet -= 1;
    const n = p.pack.seen;
    const differ = p.pack.differ;
    const end = p.pos;
    p.pack = outer;
    if (counting) |_| {} else |e| if (e == error.NoSpace) return e;
    if (n == none) {
        p.back(m);
        _ = try u.stack.add(try readCast(p));
        return null;
    }
    if (differ) return p.failAt(u.tokens[m.pos].loc, "packs of different lengths are expanded together", none);
    for (0..n) |i| {
        p.back(m);
        u.stack.len = m.stack + @as(u32, @intCast(i));
        p.pack.index = @intCast(i);
        _ = try u.stack.add(try readCast(p));
    }
    p.pack = outer;
    p.pos = end;
    return n;
}

fn readFold(p: *Parser, d: Dots, where: u32) Error!u32 {
    const u = p.u;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    var k: Kind = undefined;
    // `left`: what stands before the dots; then `right`.
    var left: ?u32 = null;
    var has_left = false;
    if (p.pos != d.at) {
        has_left = true;
        left = try foldOperand(p);
        k = try foldKind(p);
        if (p.pos != d.at) return p.fail("the operand of a fold expression needs parentheses");
    }
    const middle = u.stack.len;
    p.next();
    var right: ?u32 = null;
    var has_right = false;
    if (!p.at(.r_paren)) {
        const again = try foldKind(p);
        if (has_left and again != k) return p.failAt(where, "both operators of a fold expression are the same", none);
        k = again;
        has_right = true;
        right = try foldOperand(p);
    }
    try p.expect(.r_paren);
    const all = u.stack.from(mark);
    if (left == null and right == null) {
        // Not instantiated.
        const a = if (has_left) all[0] else none;
        const b = if (has_right) all[middle - mark] else none;
        if (!p.isOpen(a) and !p.isOpen(b)) return p.failAt(where, "a fold expression needs a parameter pack", none);
        return p.make(.{ .op = .fold, .sub = @backingInt(k), .a = a, .b = b, .ty = .basic(.dependent), .flags = .{ .dependent = true, .alt = p.isOpen(b) }, .loc = where });
    }
    if (left != null and right != null) return p.failAt(where, "only one side of a fold expression can have packs", none);
    if (all.len == 0) return switch (k) {
        .amp_amp => integer(p, where, 1, .basic(.bool)),
        .pipe_pipe => integer(p, where, 0, .basic(.bool)),
        .comma => p.make(.{ .op = .construct, .b = try u.makeList(&.{}), .ty = .basic(.void), .loc = where }),
        else => p.failAt(where, "this fold expression has no value for an empty pack", none),
    };
    // (pack op ... [op x]) goes from the right, ([x op] ... op pack) from the left. The operands
    // stand on the stack in the order they are written.
    const from_left = right != null;
    if (from_left) {
        var e = all[0];
        for (all[1..]) |x| e = try infix(p, k, e, x, where);
        return parens(p, e, where);
    }
    var i = all.len - 1;
    var e = all[i];
    while (i > 0) {
        i -= 1;
        e = try infix(p, k, all[i], e, where);
    }
    return parens(p, e, where);
}

fn infix(p: *Parser, k: Kind, a: u32, b: u32, where: u32) Error!u32 {
    const op: unit.Op = if (isAssign(k)) .assign else .binary;
    return p.over(op, where, &.{ a, b }, .{ .op = op, .sub = @backingInt(k), .a = a, .b = b });
}
fn parens(p: *Parser, e: u32, where: u32) Error!u32 {
    return p.over(.paren, where, &.{e}, .{ .op = .paren, .a = e });
}

// ---- literals ----

const odd_text = "the '\\' does nothing to the character behind it";

fn literalError(p: *Parser, e: literal.Error, where: u32) Error {
    return switch (e) {
        error.NoSpace => error.NoSpace,
        error.TooLarge => p.failAt(where, "this literal is too large", none),
        error.BadLiteral => p.failAt(where, "this literal is not written correctly", none),
    };
}

fn readNumber(p: *Parser) Error!u32 {
    const where = p.loc();
    const text = p.u.text(p.token().sym);
    p.next();
    return numberFrom(p, text, where);
}
/// The number that is spelled `text`.
pub fn numberFrom(p: *Parser, text: []const u8, where: u32) Error!u32 {
    const u = p.u;
    var n = literal.number(text, u.target.longDoubleBits()) catch |e| return literalError(p, e, where);
    if (u.options.c and !n.float) if (literal.bitPrecise(n.suffix)) |unsigned| {
        const bits = @max(1, 128 - @as(u32, @clz(n.int))) + @intFromBool(!unsigned);
        if (bits > 128) return p.failAt(where, "_BitInt of more than 128 bits is not supported", none);
        return integer(p, where, n.int, try u.types.bitInt(bits, unsigned));
    };
    if (u.target.msvc() and !n.float) if (literal.withBits(n.suffix)) |x| {
        // A number that is too large is cut off.
        const k: types.Kind = switch (x.bits) {
            8 => if (x.unsigned) .uchar else .char,
            16 => if (x.unsigned) .ushort else .short,
            32 => if (x.unsigned) .uint else .int,
            64 => if (x.unsigned) .ullong else .llong,
            else => if (x.unsigned) .uint128 else .int128,
        };
        return integer(p, where, n.int & maskOf(x.bits), .basic(k));
    };
    // `1.0i`: imaginary unless the program has such an operator.
    var imaginary = false;
    if (literal.withoutI(n.suffix)) |rest| if (!try hasLiteralOperator(p, n.suffix)) {
        var buf: [600]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{s}{s}", .{ text[0..n.body], rest }) catch return p.failAt(where, "this literal is too large", none);
        n = literal.number(s, u.target.longDoubleBits()) catch |e| return literalError(p, e, where);
        imaginary = true;
    };
    var e: u32 = undefined;
    if (n.float) {
        const t: types.Kind = switch (n.rank) {
            .f => .float,
            .l => .ldouble,
            .f16 => .float16,
            .f128 => p.u.types.quad(),
            else => .double,
        };
        e = try p.make(.{ .op = .real, .a = try u.reals.add(n.real), .ty = .basic(t), .loc = where, .flags = .{ .checked = true } });
        if (n.suffix.len != 0) u.tree(e).ty = .basic(.ldouble);
    } else {
        const t = if (n.suffix.len != 0) Type.basic(.ullong) else integerType(p, &n) orelse return p.failAt(where, "this number is too large", none);
        e = try integer(p, where, n.int, t);
    }
    if (imaginary) return vectors.imaginary(p, e);
    if (n.suffix.len == 0) return e;
    return userLiteral(p, n.suffix, &.{e}, where);
}

fn hasLiteralOperator(p: *Parser, suffix: []const u8) Error!bool {
    const f = try lookup.unqualified(p.u, p.scope, try p.literalName(suffix), p.limit, .any);
    defer p.u.stack.len = f.mark;
    return f.any(p.u);
}

/// The first type of the list in [lex.icon] that holds the value.
fn integerType(p: *const Parser, n: *const literal.Number) ?Type {
    const pairs = [_][2]types.Kind{ .{ .int, .uint }, .{ .long, .ulong }, .{ .llong, .ullong } };
    const first: usize = switch (n.rank) {
        .plain => 0,
        .l => 1,
        .z => @backingInt(p.u.target.sizeWord()),
        else => 2,
    };
    for (pairs[first..]) |pair| {
        const bits = p.u.types.intBits(.basic(pair[0]));
        if (!n.unsigned and (n.int >> @intCast(bits - 1)) == 0) return .basic(pair[0]);
        if ((n.unsigned or !n.decimal) and (n.int >> @intCast(bits)) == 0) return .basic(pair[1]);
    }
    return null;
}

fn readCharacter(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    const t = literal.split(u.text(p.token().sym)) catch |e| return literalError(p, e, where);
    var multi = false;
    var odd = false;
    const v = literal.character(t, u.target.wcharSize(), &multi, &odd) catch |e| return literalError(p, e, where);
    if (odd) u.log.note(.warning, where, odd_text, none);
    p.next();
    const ty: Type = if (multi or (u.options.c and t.encoding == .char)) .basic(.int) else characterType(u, t.encoding);
    // A char is negative where char is signed.
    var x: u128 = v;
    if (!multi and t.encoding == .char and u.types.isSigned(.basic(.char)) and v & 0x80 != 0) x = @bitCast(@as(i128, @as(i8, @bitCast(@as(u8, @truncate(v))))));
    const e = try integer(p, where, x & maskOf(u.types.intBits(ty)), ty);
    return if (t.suffix.len == 0) e else userLiteral(p, t.suffix, &.{e}, where);
}
pub fn maskOf(bits: u32) u128 {
    return if (bits >= 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(bits)) - 1;
}

fn characterType(u: *const unit.Unit, e: literal.Encoding) Type {
    const standard = u.options.standard;
    if (u.options.c) return .basic(switch (e) {
        .char => .char,
        .utf8 => if (standard >= 23) .uchar else .char,
        .wide => if (u.target.wcharSize() < u.target.intSize()) .ushort else if (u.target.wcharSigned()) .int else .uint,
        .utf16 => .ushort,
        .utf32 => .uint,
    });
    return .basic(switch (e) {
        .char => .char,
        .utf8 => if (standard >= 20) .char8 else .char,
        .wide => .wchar,
        .utf16 => .char16,
        .utf32 => .char32,
    });
}

pub fn stringTree(p: *Parser, where: u32, at: u32, bytes: u32, encoding: literal.Encoding) Error!u32 {
    const u = p.u;
    const c = characterType(u, encoding);
    const size = literal.unitSize(encoding, u.target.wcharSize());
    const t = try u.types.array(try u.types.withCv(c, !u.options.c, false), bytes / size + 1);
    return p.make(.{ .op = .string, .a = at, .b = bytes, .sub = @backingInt(encoding), .ty = t, .category = .lvalue, .loc = where, .flags = .{ .checked = true } });
}

pub fn readString(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    // Neighbours are one string; one with a prefix gives it to all.
    var encoding: literal.Encoding = .char;
    var suffix: []const u8 = "";
    var most: usize = 0;
    var i = p.pos;
    while (u.tokens[i].kind == .string_lit) : (i += 1) {
        const t = literal.split(u.text(u.tokens[i].sym)) catch |e| return literalError(p, e, u.tokens[i].loc);
        if (t.encoding != .char) {
            if (encoding != .char and encoding != t.encoding) return p.failAt(u.tokens[i].loc, "strings of different kinds stand side by side", none);
            encoding = t.encoding;
        }
        if (t.suffix.len != 0) suffix = t.suffix;
        most += t.body.len;
    }
    const at = u.strings.len;
    const unit_size = literal.unitSize(encoding, u.target.wcharSize());
    // No character of the source becomes more than one unit.
    var out: literal.Units = .{ .out = try u.strings.ahead(most * unit_size), .size = unit_size };
    while (p.at(.string_lit)) {
        const t = literal.split(u.text(p.token().sym)) catch |e| return literalError(p, e, p.loc());
        literal.decode(t.body, t.raw, &out) catch |e| return literalError(p, e, p.loc());
        if (out.odd) u.log.note(.warning, p.loc(), odd_text, none);
        out.odd = false;
        p.next();
    }
    u.strings.len = at + @as(u32, @intCast(out.len));
    const e = try stringTree(p, where, at, @intCast(out.len), encoding);
    if (suffix.len == 0) return e;
    const count = try integer(p, where, out.len / out.size, try check.sizeType(p));
    return userLiteral(p, suffix, &.{ e, count }, where);
}

/// `12_x`: a call of `operator""_x`.
fn userLiteral(p: *Parser, suffix: []const u8, args: []const u32, where: u32) Error!u32 {
    const u = p.u;
    const name = try p.literalName(suffix);
    const f = try lookup.unqualified(u, p.scope, name, p.limit, .any);
    if (!f.any(u)) return p.failAt(where, "no literal operator {s} is declared", name);
    const l = try u.popList(f.mark);
    const callee = try p.make(.{ .op = .overloads, .a = l, .c = name, .ty = .basic(.overloaded), .loc = where });
    return p.over(.call, where, args, .{ .op = .call, .a = callee, .b = try u.makeList(args) });
}
