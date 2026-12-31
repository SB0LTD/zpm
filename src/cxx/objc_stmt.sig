//! @zpm/cxx: the statements of Objective-C: `@try`, `@throw`, `@synchronized`, `@autoreleasepool` and
//! `for (x in y)`. They become statements of C++, and `at_exit` for what has to be done on every way
//! out of a block.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const stmts = @import("stmt.sig");
const check = @import("check.sig");
const convert_ = @import("convert.sig");
const objc = @import("objc.sig");
const objc_decl = @import("objc_decl.sig");
const objc_expr = @import("objc_expr.sig");

const none = base.none;
const Error = base.Error;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Type = types.Type;

/// At `@` in a function: a statement; null, and nothing read, when an expression begins here.
pub fn statement(p: *Parser) Error!?u32 {
    if (!p.u.options.objc) return p.fail("'@' has no meaning outside of Objective-C");
    const Which = enum { @"try", throw, synchronized, autoreleasepool, @"catch", finally };
    const which = std.meta.stringToEnum(Which, objc_decl.wordAt(p, 1)) orelse return null;
    const where = p.loc();
    p.next();
    p.next();
    return switch (which) {
        .@"try" => try tryStatement(p, where),
        .throw => try throwStatement(p, where),
        .synchronized => try synchronized(p, where),
        .autoreleasepool => try pool(p, where),
        .@"catch", .finally => p.failAt(where, "there is no '@try' in front of this", none),
    };
}

fn block(p: *Parser, list: []const u32, where: u32) Error!u32 {
    return p.make(.{ .op = .compound, .b = try p.u.makeList(list), .loc = where });
}
/// `s` is carried out at the end of the block around. `always`: after an exception too.
fn atExit(p: *Parser, s: u32, always: bool, where: u32) Error!u32 {
    return p.make(.{ .op = .at_exit, .a = s, .sub = @intFromBool(always), .loc = where });
}

/// With ARC `dealloc` ends with that of the class above.
pub fn wholeBody(p: *Parser, f: u32, body: u32) Error!u32 {
    const u = p.u;
    if (!u.options.arc) return body;
    const m = u.objc.methods.at(u.funcOf(f).method).*;
    if (m.class_method or !std.mem.eql(u8, u.text(m.selector), "dealloc") or objc.infoOf(u, m.owner).?.super == none) return body;
    const last = try objc_expr.evaluated(p, try objc_expr.send(p, .{ .super = true }, m.selector, &.{}, m.loc), m.loc);
    return block(p, &.{ try atExit(p, last, false, m.loc), body }, m.loc);
}

// ---- exceptions ----

fn throwStatement(p: *Parser, where: u32) Error!u32 {
    const u = p.u;
    if (!u.options.exceptions) return p.failAt(where, "exceptions are switched off", none);
    if (p.eat(.semi)) {
        if (!p.catching) return p.failAt(where, "'@throw' without an object stands only in a '@catch'", none);
        return objc_expr.evaluated(p, try objc_expr.throwing(p, "objc_exception_rethrow", .basic(.void), &.{}, where), where);
    }
    const e = try convert_.rvalue(p, try exprs.expression(p));
    try p.expect(.semi);
    if (!objc.isObject(u, u.tree(e).ty)) return p.failAt(where, "only objects can be thrown with '@throw'", none);
    return objc_expr.evaluated(p, try objc_expr.throwing(p, "objc_exception_throw", .basic(.void), &.{try objc_expr.as(p, e, try objc.idType(u))}, where), where);
}

/// `@try { } @catch (T x) { } @finally { }`. With `@finally` it is
/// `{ at_exit F; try { try { } catch ... } catch (...) { F; throw; } }`: F is read twice.
fn tryStatement(p: *Parser, where: u32) Error!u32 {
    const u = p.u;
    if (!u.options.exceptions) return p.failAt(where, "exceptions are switched off", none);
    const outer = p.try_scope;
    p.try_scope = p.scope;
    const body = try stmts.compound(p, true);
    p.try_scope = outer;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    var last = false;
    while (p.at(.at) and std.mem.eql(u8, objc_decl.wordAt(p, 1), "catch")) {
        if (last) return p.fail("nothing can follow '@catch (...)'");
        const at = p.loc();
        p.next();
        p.next();
        const saved = p.scope;
        defer p.scope = saved;
        p.scope = try u.newScope(.block, p.scope, none);
        try p.expect(.l_paren);
        var v: u32 = none;
        if (p.eat(.ellipsis)) last = true else {
            const s = try decls.specifiers(p, false);
            if (s.ty == types.no_type) return p.fail("a type or '...' is expected here");
            const d = try decls.declarator(p, s.ty, .either);
            const x = objc.pointee(u, d.ty) orelse return p.failAt(d.loc, "only objects are caught with '@catch'", none);
            if (x.what != .id and x.what != .class) return p.failAt(d.loc, "only objects are caught with '@catch'", none);
            if (u.list(x.protocols).len != 0) return p.failAt(d.loc, "the runtime cannot ask an exception for its protocols", none);
            v = try u.declare(.{ .kind = .variable, .name = d.name.sym, .loc = d.loc, .scope = p.scope, .ty = d.ty, .flags = .{ .defined = true } });
        }
        try p.expect(.r_paren);
        const around = p.catching;
        p.catching = true;
        const b = try stmts.compound(p, true);
        p.catching = around;
        _ = try u.stack.add(try p.make(.{ .op = .handler, .sub = 1, .a = v, .b = b, .loc = at }));
    }
    const handlers = u.stack.from(mark).len;
    const inner = if (handlers == 0) body else try p.make(.{ .op = .try_block, .a = body, .b = try u.makeList(u.stack.from(mark)), .loc = where });
    if (!(p.at(.at) and std.mem.eql(u8, objc_decl.wordAt(p, 1), "finally"))) {
        if (handlers == 0) return p.fail("'@catch' or '@finally' is expected here");
        return inner;
    }
    const at = p.loc();
    p.next();
    p.next();
    const start = p.pos;
    const first = try finalBlock(p);
    p.pos = start;
    const second = try finalBlock(p);
    const again = try objc_expr.evaluated(p, try objc_expr.throwing(p, "objc_exception_rethrow", .basic(.void), &.{}, at), at);
    const all = try p.make(.{ .op = .handler, .sub = 1, .b = try block(p, &.{ second, again }, at), .loc = at });
    const guarded = try p.make(.{ .op = .try_block, .a = try block(p, &.{inner}, where), .b = try u.makeList(&.{all}), .loc = where });
    return block(p, &.{ try atExit(p, first, false, at), guarded }, where);
}
/// The block of `@finally`: it is entered on many ways and left on one.
fn finalBlock(p: *Parser) Error!u32 {
    const saved = .{ p.finally, p.loops, p.switches };
    defer {
        p.finally = saved[0];
        p.loops = saved[1];
        p.switches = saved[2];
    }
    p.finally = true;
    p.loops = 0;
    p.switches = 0;
    return stmts.compound(p, true);
}

// ---- blocks with something at their end ----

fn synchronized(p: *Parser, where: u32) Error!u32 {
    const u = p.u;
    try p.expect(.l_paren);
    const e = try convert_.rvalue(p, try exprs.expression(p));
    try p.expect(.r_paren);
    if (!objc.isObject(u, u.tree(e).ty)) return p.failAt(where, "only an object can be locked", none);
    const id = try objc.idType(u);
    const v = try objc_expr.hidden(p, id, try objc_expr.as(p, e, id), where);
    const int: Type = .basic(.int);
    const enter = try objc_expr.library(p, "objc_sync_enter", int, &.{try check.nameOf(p, v, where)}, where);
    const leave = try objc_expr.library(p, "objc_sync_exit", int, &.{try check.nameOf(p, v, where)}, where);
    const body = try stmts.compound(p, true);
    return block(p, &.{
        try objc_expr.declared(p, &.{v}, where),
        try objc_expr.evaluated(p, enter, where),
        try atExit(p, try objc_expr.evaluated(p, leave, where), true, where),
        body,
    }, where);
}

/// The pools above an exception's handler are emptied by the pool around it.
fn pool(p: *Parser, where: u32) Error!u32 {
    const pointer = try p.u.types.pointer(.basic(.void));
    const v = try objc_expr.hidden(p, pointer, try objc_expr.library(p, "objc_autoreleasePoolPush", pointer, &.{}, where), where);
    const pop = try objc_expr.library(p, "objc_autoreleasePoolPop", .basic(.void), &.{try check.nameOf(p, v, where)}, where);
    const body = try stmts.compound(p, true);
    return block(p, &.{
        try objc_expr.declared(p, &.{v}, where),
        try atExit(p, try objc_expr.evaluated(p, pop, where), false, where),
        body,
    }, where);
}

// ---- for (x in y) ----

/// Behind `for (`: the token `in` of this kind of loop, or null.
fn findIn(p: *const Parser) ?u32 {
    var depth: u32 = 0;
    var i = p.pos;
    while (i < p.u.tokens.len) : (i += 1) switch (p.u.tokens[i].kind) {
        .l_paren, .l_brace, .l_square => depth += 1,
        .r_paren, .r_brace, .r_square => {
            if (depth == 0) return null;
            depth -= 1;
        },
        .semi, .colon, .eof => if (depth == 0 or p.u.tokens[i].kind == .eof) return null,
        // `for (in = 0; ...`: it is a name there.
        .ident => if (depth == 0 and i != p.pos and std.mem.eql(u8, p.u.text(p.u.tokens[i].sym), "in")) return i,
        else => {},
    };
    return null;
}

/// How many objects are asked for at once.
const batch = 16;

/// `for (T x in e)`: the objects come in parts, through a structure of eight words. It is
/// `for (; i < n || (n && more()); ++i) { check; T x = items[i]; ... }`. Null: another loop.
pub fn enumeration(p: *Parser, where: u32) Error!?u32 {
    const u = p.u;
    const t = &u.types;
    const in = findIn(p) orelse return null;
    const start = p.pos;
    const id = try objc.idType(u);
    const word: Type = .basic(.ulong);
    // The collection does not see the variable.
    p.pos = in + 1;
    const from = try convert_.rvalue(p, try exprs.expression(p));
    if (!objc.isObject(u, u.tree(from).ty)) return p.failAt(where, "a loop goes only over an object here", none);
    if (!p.at(.r_paren)) return p.fail("')' is expected here");
    const close = p.pos;
    const c = try objc_expr.hidden(p, u.tree(from).ty.bare(), from, where);
    const state = try objc_expr.hidden(p, try t.array(word, 8), try p.over(.braced, where, &.{}, .{ .op = .braced, .b = try u.makeList(&.{}) }), where);
    // Nobody retains what is only in the buffer.
    var lent = id;
    lent.own = .unsafe;
    const buffer = try objc_expr.hidden(p, try t.array(lent, batch), none, where);
    const i = try objc_expr.hidden(p, word, try exprs.integer(p, where, 0, word), where);
    const n = try objc_expr.hidden(p, word, try fetch(p, c, state, buffer, where), where);
    const changes = try t.pointer(word);
    // `n ? *mutations : 0`
    const now = try objc_expr.one(p, .star, try objc_expr.as(p, try objc_expr.element(p, state, 2, where), changes), where);
    const mutation = try p.over(.conditional, where, &.{}, .{ .op = .conditional, .a = try check.nameOf(p, n, where), .b = now, .c = try exprs.integer(p, where, 0, word) });
    try check.settle(p, mutation);
    const was = try objc_expr.hidden(p, word, mutation, where);
    // The variable, declared here or outside.
    p.pos = start;
    const items = try objc_expr.as(p, try objc_expr.element(p, state, 1, where), try t.pointer(lent));
    const value = try p.over(.index, where, &.{}, .{ .op = .index, .a = items, .b = try check.nameOf(p, i, where) });
    // `value` is no property: it is an element of an array.
    try check.settle(p, value);
    var take: u32 = undefined;
    var place: u32 = none;
    if (try stmts.atDeclaration(p)) {
        const s = try decls.specifiers(p, false);
        const d = try decls.declarator(p, s.ty, .named);
        const v = try decls.declareVariable(p, &s, d);
        if (!objc.isObject(u, u.decl(v).ty)) return p.failAt(d.loc, "the variable of this loop is an object", none);
        try check.initialize(p, v, .copy, try objc_expr.as(p, value, u.decl(v).ty.bare()), where);
        u.decl(v).flags.defined = true;
        take = try objc_expr.declared(p, &.{v}, where);
    } else {
        place = try exprs.assignment(p);
        if (!objc.isObject(u, u.tree(place).ty)) return p.failAt(where, "the variable of this loop is an object", none);
        take = try objc_expr.evaluated(p, try objc_expr.both(p, .equal, place, try objc_expr.as(p, value, u.tree(place).ty.bare()), where), where);
    }
    if (p.pos != in) return p.fail("'in' is expected here");
    p.pos = close;
    // `i < n || (n && (i = 0, n = more, n))`
    const zero = try objc_expr.both(p, .equal, try check.nameOf(p, i, where), try exprs.integer(p, where, 0, word), where);
    const more = try objc_expr.both(p, .equal, try check.nameOf(p, n, where), try fetch(p, c, state, buffer, where), where);
    const next = try objc_expr.both(p, .comma, try objc_expr.both(p, .comma, zero, more, where), try check.nameOf(p, n, where), where);
    var other = try objc_expr.both(p, .amp_amp, try check.nameOf(p, n, where), next, where);
    if (place != none) {
        // Behind the last one it is nil.
        const nil = try convert_.implicit(p, try exprs.integer(p, where, 0, .basic(.int)), u.tree(place).ty.bare());
        const ends = try objc_expr.both(p, .comma, try objc_expr.both(p, .equal, place, nil, where), try exprs.integer(p, where, 0, .basic(.int)), where);
        other = try objc_expr.both(p, .pipe_pipe, other, ends, where);
    }
    const inside = try objc_expr.both(p, .less, try check.nameOf(p, i, where), try check.nameOf(p, n, where), where);
    const condition = try check.toBool(p, try objc_expr.both(p, .pipe_pipe, inside, other, where));
    const step = try objc_expr.one(p, .plus_plus, try check.nameOf(p, i, where), where);
    // `if (*mutations != was) objc_enumerationMutation(c);`
    const differs = try check.toBool(p, try objc_expr.both(p, .bang_equal, try objc_expr.one(p, .star, try objc_expr.as(p, try objc_expr.element(p, state, 2, where), changes), where), try check.nameOf(p, was, where), where));
    const stop = try objc_expr.throwing(p, "objc_enumerationMutation", .basic(.void), &.{try objc_expr.as(p, try check.nameOf(p, c, where), id)}, where);
    const watch = try p.make(.{ .op = .@"if", .a = differs, .b = try objc_expr.evaluated(p, stop, where), .loc = where });
    p.next();
    const body = try stmts.loopBody(p);
    const loop = try p.make(.{ .op = .@"for", .b = try u.makeList(&.{ none, condition, step, try block(p, &.{ watch, take, body }, where) }), .loc = where });
    return try block(p, &.{ try objc_expr.declared(p, &.{ c, state, buffer, i, n, was }, where), loop }, where);
}
/// `[c countByEnumeratingWithState:&state objects:buffer count:16]`
fn fetch(p: *Parser, c: u32, state: u32, buffer: u32, where: u32) Error!u32 {
    const u = p.u;
    const id = try objc.idType(u);
    return objc_expr.sendRaw(p, try check.nameOf(p, c, where), "countByEnumeratingWithState:objects:count:", .basic(.ulong), &.{
        try check.nameOf(p, state, where),
        try objc_expr.as(p, try check.nameOf(p, buffer, where), try u.types.pointer(id)),
        try exprs.integer(p, where, batch, .basic(.ulong)),
    }, where);
}
