//! @zpm/cxx: the expressions of Objective-C. All of them become trees that C has as well: calls of
//! functions of the runtime, whose names are records of kind `library`, and what is read from its
//! data (`*(SEL *)record`). So the checks, the constants and the code know nothing of messages.
//!
//! `x.b` and `x[i]` of an object are trees `property` until it is known whether they are read or
//! assigned: `desugar`, which check.sig asks first, makes the messages.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lookup = @import("lookup.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");
const exprs = @import("expr.sig");
const lambdas = @import("lambda.sig");
const check = @import("check.sig");
const convert_ = @import("convert.sig");
const comparisons = @import("compare.sig");
const layout = @import("layout.sig");
const vectors = @import("vectors.sig");
const blocks = @import("blocks.sig");
const encode = @import("encode.sig");
const objc = @import("objc.sig");
const objc_decl = @import("objc_decl.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Kind = lex.Kind;
const Parser = parser.Parser;
const Unit = unit.Unit;
const Type = types.Type;
const Tree = unit.Tree;
const eql = std.mem.eql;

// ---- trees ----

/// `e` as a value of another type with the same bits, whatever the rules say.
pub fn as(p: *Parser, e: u32, ty: Type) Error!u32 {
    const v = try convert_.rvalue(p, e);
    if (p.u.tree(v).ty == ty) return v;
    return p.make(.{ .op = .cast, .sub = @backingInt(unit.CastKind.reinterpret), .a = v, .ty = ty.bare(), .loc = p.u.tree(e).loc, .flags = .{ .checked = true } });
}
/// `(__bridge_transfer T)e` and `(__bridge_retained T)e`: the count goes with the pointer.
pub fn bridge(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    const e = try convert_.rvalue(p, try check.single(p, x.a));
    const from = u.tree(e).ty;
    const comes = x.value == objc.Mark.given;
    if (u.types.kind(from) != .pointer or u.types.kind(x.ty) != .pointer or objc.isObject(u, from) == comes or objc.isObject(u, x.ty) != comes) {
        return p.failAt(x.loc, if (comes) "'__bridge_transfer' makes an object from a pointer that is none" else "'__bridge_retained' makes a pointer that is no object from an object", none);
    }
    return .{ .op = .cast, .sub = @backingInt(unit.CastKind.reinterpret), .a = e, .ty = x.ty.bare(), .value = x.value, .loc = x.loc };
}
/// The operator `k` over ready trees.
pub fn both(p: *Parser, k: Kind, a: u32, b: u32, where: u32) Error!u32 {
    const op: unit.Op = if (k == .equal) .assign else .binary;
    const e = try p.over(op, where, &.{ a, b }, .{ .op = op, .sub = @backingInt(k), .a = a, .b = b });
    try check.settle(p, e);
    return e;
}
pub fn one(p: *Parser, k: Kind, a: u32, where: u32) Error!u32 {
    const e = try p.over(.unary, where, &.{a}, .{ .op = .unary, .sub = @backingInt(k), .a = a });
    try check.settle(p, e);
    return e;
}
pub fn declared(p: *Parser, vs: []const u32, where: u32) Error!u32 {
    return p.make(.{ .op = .decl_stmt, .b = try p.u.makeList(vs), .loc = where });
}
pub fn evaluated(p: *Parser, e: u32, where: u32) Error!u32 {
    return p.make(.{ .op = .expr_stmt, .a = e, .loc = where });
}
/// `({ statements; value; })` of ready trees; `value` none: void.
pub fn sequence(p: *Parser, statements: []const u32, value: u32, where: u32) Error!u32 {
    const u = p.u;
    var x: Tree = .{ .op = .statement_expr, .b = try u.makeList(statements), .ty = .basic(.void), .loc = where, .flags = .{ .checked = true } };
    if (value != none and u.types.kind(u.tree(value).ty) != .void) {
        x.a = try comparisons.value(p, value);
        x.ty = u.tree(x.a).ty.bare();
    } else x.a = value;
    return p.make(x);
}
/// A variable without a name; it stands in a `declared`. `e` none: it has no value yet.
pub fn hidden(p: *Parser, ty: Type, e: u32, where: u32) Error!u32 {
    const u = p.u;
    if (p.function == none) return p.failAt(where, "this expression of Objective-C stands only in functions", none);
    if (e != none) return check.hiddenVariable(p, ty, e, where);
    const v = try u.declareUnnamed(.{ .kind = .variable, .loc = where, .scope = p.scope, .ty = ty });
    try check.initialize(p, v, .none, none, where);
    u.decl(v).flags.defined = true;
    return v;
}
fn number(p: *Parser, where: u32, n: u64, ty: Type) Error!u32 {
    return exprs.integer(p, where, n, ty);
}
fn wordType(p: *const Parser) Type {
    return p.u.types.sizeType();
}

/// The address of a record of the runtime, as a pointer to `of`; and what is there.
fn recordAddress(p: *Parser, kind: @import("records.sig").Kind, a: u32, b: u32, of: Type, where: u32) Error!u32 {
    return p.make(.{ .op = .record, .a = try p.u.record(kind, a, b), .ty = try p.u.types.pointer(of), .loc = where, .flags = .{ .checked = true } });
}
fn recordValue(p: *Parser, kind: @import("records.sig").Kind, a: u32, b: u32, ty: Type, where: u32) Error!u32 {
    return p.make(.{ .op = .unary, .sub = @backingInt(Kind.star), .a = try recordAddress(p, kind, a, b, ty, where), .ty = ty, .category = .lvalue, .loc = where, .flags = .{ .checked = true } });
}

/// How a function of the runtime is called.
const Call = struct {
    /// Of the record: 1 for a message, 2 for one to the class above.
    message: u32 = 0,
    quiet: bool = true,
    variadic: bool = false,
    /// How many of the arguments are parameters; none: all.
    fixed: u32 = none,
};

/// A call of the function `name` with values that are ready: their types are those of the parameters.
fn callWith(p: *Parser, name: []const u8, result: Type, args: []const u32, how: Call, where: u32) Error!u32 {
    const u = p.u;
    var ts: [132]Type = undefined;
    const n = if (how.fixed == none) args.len else how.fixed;
    if (n > ts.len) return error.NoSpace;
    for (args[0..n], ts[0..n]) |a, *t| {
        const x = u.tree(a);
        t.* = if (x.category == .prvalue or u.types.kind(x.ty) == .record) x.ty.bare() else try u.types.lref(x.ty);
    }
    return callAs(p, name, try u.types.func(result, ts[0..n], .{ .variadic = how.variadic, .noexcept = how.quiet }), args, how.message, where);
}
/// The same for a function of type `fty`; the arguments are converted.
fn callAs(p: *Parser, name: []const u8, fty: Type, args: []const u32, message_: u32, where: u32) Error!u32 {
    const u = p.u;
    const callee = try p.make(.{ .op = .record, .a = try u.record(.library, try u.symbols.intern(name), message_), .ty = try u.types.pointer(fty), .loc = where, .flags = .{ .checked = true } });
    var y: Tree = .{ .op = .call, .a = callee, .b = try u.makeList(args), .loc = where };
    check.asResult(p, &y, u.types.node(fty).a);
    y.flags.checked = true;
    return p.make(y);
}
/// A function of the runtime that throws nothing. The arguments are made values.
pub fn library(p: *Parser, name: []const u8, result: Type, args: []const u32, where: u32) Error!u32 {
    return libraryHow(p, name, result, args, .{}, where);
}
/// One that may throw.
pub fn throwing(p: *Parser, name: []const u8, result: Type, args: []const u32, where: u32) Error!u32 {
    return libraryHow(p, name, result, args, .{ .quiet = false }, where);
}
fn libraryHow(p: *Parser, name: []const u8, result: Type, args: []const u32, how: Call, where: u32) Error!u32 {
    var vs: [8]u32 = undefined;
    for (args, vs[0..args.len]) |a, *v| v.* = try convert_.rvalue(p, a);
    return callWith(p, name, result, vs[0..args.len], how, where);
}

// ---- self ----

/// The parameter `n` of the method around: 0 `self`, 1 `_cmd`; null outside of methods.
fn parameterOf(p: *Parser, n: u32, where: u32) Error!?u32 {
    const u = p.u;
    const m = objc_decl.methodAround(p);
    if (m == none) return null;
    const d = u.paramsOf(u.objc.methods.at(m).function)[n];
    const e = try lambdas.variable(p, d, where) orelse try check.nameOf(p, d, where);
    try check.settle(p, e);
    return e;
}
/// What the instance variables belong to; null when `this` is meant.
pub fn selfTree(p: *Parser, where: u32) Error!?u32 {
    if (objc.pointee(p.u, p.this_type) == null) return null;
    const e = try parameterOf(p, 0, where) orelse return null;
    return try convert_.rvalue(p, e);
}
/// Whether the value `e` is `self` in a method of the class itself: then the class is known.
fn isClassSelf(p: *const Parser, e: u32) bool {
    const u = p.u;
    const m = objc_decl.methodAround(p);
    if (m == none or !u.objc.methods.at(m).class_method) return false;
    const self = u.paramsOf(u.objc.methods.at(m).function)[0];
    var i = e;
    while (true) {
        const x = u.tree(i);
        switch (x.op) {
            .paren, .cast => i = x.a,
            .name => return x.a == self,
            // Captured by a block.
            .member => return u.decl(x.b).kind == .field and u.decl(x.b).a == self and u.classOf(u.memberOf(x.b).?).block,
            else => return false,
        }
    }
}

// ---- messages ----

/// Who gets a message.
pub const Receiver = struct {
    /// The object, a value; none: a class, or the class above.
    object: u32 = none,
    /// Of a message to a class: the class.
    class: u32 = none,
    super: bool = false,
};

/// The method with this name that some class has: for receivers that say nothing.
fn anywhere(u: *const Unit, selector: Sym, of_class: bool) u32 {
    var found: u32 = none;
    var other: u32 = none;
    var i = u.objc.newest(selector);
    // The first that was declared counts.
    while (i != none) : (i = u.objc.methods.at(i).same) {
        if (u.objc.methods.at(i).class_method == of_class) found = i else other = i;
    }
    return if (found != none) found else other;
}

const Known = struct { method: u32, info: ?*const objc.Interface, own: Type, class_message: bool };

/// The method that is meant, and what its types are seen from.
fn resolve(p: *Parser, r: Receiver, selector: Sym, where: u32) Error!Known {
    const u = p.u;
    if (r.super) {
        const m = u.objc.methods.at(objc_decl.methodAround(p));
        const above = objc.infoOf(u, m.owner).?.super;
        if (above == none) return p.failAt(where, "there is no class above this one", none);
        return .{ .method = objc.findMethod(u, above, selector, m.class_method), .info = objc.infoOf(u, m.owner).?, .own = try u.types.pointer(u.decl(m.owner).ty), .class_message = m.class_method };
    }
    if (r.class != none) return .{ .method = objc.findMethod(u, r.class, selector, true), .info = objc.infoOf(u, r.class).?, .own = try u.types.pointer(u.decl(r.class).ty), .class_message = true };
    var ty = u.tree(r.object).ty.bare();
    var x = objc.pointee(u, ty);
    while (x != null and x.?.what == .param) {
        ty = x.?.bound;
        x = objc.pointee(u, ty);
    }
    const id = try objc.idType(u);
    // A block.
    const y = x orelse return .{ .method = anywhere(u, selector, false), .info = null, .own = id, .class_message = false };
    switch (y.what) {
        .class => return .{ .method = objc.findMethod(u, y.decl, selector, false), .info = y, .own = ty, .class_message = false },
        .meta => {
            if (isClassSelf(p, r.object)) {
                const d = u.objc.methods.at(objc_decl.methodAround(p)).owner;
                const m = objc.findMethod(u, d, selector, true);
                if (m != none) return .{ .method = m, .info = objc.infoOf(u, d).?, .own = try u.types.pointer(u.decl(d).ty), .class_message = true };
            }
            const m = objc.methodInProtocols(u, u.list(y.protocols), selector, true);
            return .{ .method = if (m != none) m else anywhere(u, selector, true), .info = null, .own = id, .class_message = true };
        },
        else => {
            const m = objc.methodInProtocols(u, u.list(y.protocols), selector, false);
            return .{ .method = if (m != none) m else anywhere(u, selector, false), .info = null, .own = ty, .class_message = false };
        },
    }
}

/// `[r selector: args]`. The arguments are settled.
pub fn send(p: *Parser, r: Receiver, selector: Sym, args: []const u32, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const k = try resolve(p, r, selector, where);
    var result = try objc.idType(u);
    var variadic = false;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    var ts: [130]Type = undefined;
    var n: usize = 0;
    if (k.method == none) {
        if (u.options.arc) return p.failAt(where, "no method '{s}' is declared for this object: ARC has to know it", selector);
        u.log.note(.warning, where, "no method '{s}' is declared for this object", selector);
        for (args) |a| {
            // As behind `...`.
            const l = try convert_.arguments(p, none, try t.func(.basic(.void), &.{}, .{ .variadic = true }), &.{a}, where);
            if (n == 128) return error.NoSpace;
            _ = try u.stack.add(u.list(l)[0]);
            ts[n + 2] = u.tree(u.list(l)[0]).ty.bare();
            n += 1;
        }
    } else {
        const m = u.objc.methods.at(k.method).*;
        variadic = m.variadic;
        result = m.result;
        const family = m.family orelse objc.Family.of(u.text(selector));
        const related = switch (family) {
            .alloc, .new => k.class_message,
            .init, .self, .retain, .autorelease => !k.class_message,
            else => false,
        };
        const plain_id = if (objc.pointee(u, result)) |x| x.what == .id and u.list(x.protocols).len == 0 and x.of == none else false;
        result = if (related and plain_id) k.own else try objc.stand(p, result, k.info, k.own);
        n = u.list(m.params).len;
        if (n > 128) return error.NoSpace;
        for (0..n) |i| ts[i + 2] = try objc.stand(p, .of(u.list(m.params)[i]), k.info, k.own);
        const l = try convert_.arguments(p, none, try t.func(.basic(.void), ts[2 .. n + 2], .{ .variadic = variadic }), args, where);
        for (0..u.list(l).len) |i| _ = try u.stack.add(u.list(l)[i]);
    }
    if (u.classType(result)) |c| if (!u.classOf(c).complete) return p.failAt(where, "the class of the result is not complete here", none);
    var values: [260]u32 = undefined;
    const given = u.stack.from(mark);
    if (given.len + 2 > values.len) return error.NoSpace;
    @memcpy(values[2..][0..given.len], given);
    ts[1] = try objc.selectorType(u);
    values[1] = try convert_.rvalue(p, try selectorTree(p, selector, where));
    const all = values[0 .. given.len + 2];
    if (!r.super) {
        values[0] = if (r.class != none) try classTree(p, r.class, where) else r.object;
        values[0] = try convert_.rvalue(p, values[0]);
        ts[0] = u.tree(values[0]).ty.bare();
        if (r.class == none and takes(u, k.method)) values[0] = try taken(p, values[0], ts[0], where);
        return marked(p, k.method, try callAs(p, "objc_msgSend", try t.func(result, ts[0 .. n + 2], .{ .variadic = variadic }), all, 1, where));
    }
    // `struct { id receiver; Class of; }`: the runtime goes on above that class.
    const m = u.objc.methods.at(objc_decl.methodAround(p)).*;
    const pointer = try t.pointer(.basic(.void));
    const s = try hidden(p, try t.array(pointer, 2), none, where);
    const self = (try parameterOf(p, 0, where)).?;
    const first = try both(p, .equal, try element(p, s, 0, where), if (takes(u, k.method)) try taken(p, try convert_.rvalue(p, self), pointer, where) else try as(p, self, pointer), where);
    const of = try recordValue(p, .super_reference, m.owner, @intFromBool(m.class_method), try objc.classPointer(u), where);
    const second = try both(p, .equal, try element(p, s, 1, where), try as(p, of, pointer), where);
    values[0] = try convert_.rvalue(p, try check.nameOf(p, s, where));
    ts[0] = u.tree(values[0]).ty.bare();
    const c = try marked(p, k.method, try callAs(p, "objc_msgSendSuper2", try t.func(result, ts[0 .. n + 2], .{ .variadic = variadic }), all, 2, where));
    if (t.isRef(result)) return p.failAt(where, "a message to 'super' that gives a reference is not supported yet", none);
    return sequence(p, &.{ try declared(p, &.{s}, where), try evaluated(p, first, where), try evaluated(p, second, where) }, c, where);
}
/// Whether method `m` takes over its object where ARC counts.
fn takes(u: *const Unit, m: u32) bool {
    return u.options.arc and m != none and objc.takesSelf(u, u.objc.methods.at(m));
}
/// The value `e`, retained for whoever gets it.
fn taken(p: *Parser, e: u32, ty: Type, where: u32) Error!u32 {
    return p.make(.{ .op = .cast, .sub = @backingInt(unit.CastKind.reinterpret), .a = e, .ty = ty.bare(), .value = objc.Mark.take, .loc = where, .flags = .{ .checked = true } });
}
/// The call `e` of method `m`: whether its result has been retained.
fn marked(p: *Parser, m: u32, e: u32) Error!u32 {
    const u = p.u;
    if (u.options.arc and m != none and objc.gives(u, u.objc.methods.at(m))) u.tree(e).value = objc.Mark.given;
    return e;
}
/// `v[i]` of the hidden array `v`.
pub fn element(p: *Parser, v: u32, i: u32, where: u32) Error!u32 {
    const e = try p.over(.index, where, &.{}, .{ .op = .index, .a = try check.nameOf(p, v, where), .b = try number(p, where, i, .basic(.int)) });
    try check.settle(p, e);
    return e;
}

fn selectorTree(p: *Parser, selector: Sym, where: u32) Error!u32 {
    return recordValue(p, .selector_reference, selector, 0, try objc.selectorType(p.u), where);
}
/// The class as an object.
fn classTree(p: *Parser, d: u32, where: u32) Error!u32 {
    const u = p.u;
    return recordValue(p, .class_reference, objc.plain(u, objc.infoOf(u, d).?).decl, 0, try objc.classPointer(u), where);
}

/// A settled tree as an object that gets messages; `nil` too.
fn asObject(p: *Parser, e: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const x = u.tree(e).*;
    if (t.kind(x.ty) == .record) {
        // An object of C++ that becomes one.
        const c = try convert_.sequence(p, e, try objc.idType(u), .{});
        if (c.good()) return convert_.apply(p, e, &c, try objc.idType(u));
        return p.failAt(x.loc, "only objects of Objective-C get messages", none);
    }
    const v = try convert_.rvalue(p, e);
    const ty = u.tree(v).ty;
    if (objc.isObject(u, ty)) return v;
    const is_void = t.kind(ty) == .pointer and t.kind(t.pointee(ty)) == .void;
    if (is_void) return as(p, v, try objc.idType(u));
    if (t.kind(ty) == .nullptr or convert_.isNullConstant(p, v)) return convert_.implicit(p, v, try objc.idType(u));
    return p.failAt(x.loc, "only objects of Objective-C get messages", none);
}

/// At a type: the class it names, with its arguments; none, and nothing read, for all else.
fn className(p: *Parser) Error!u32 {
    const u = p.u;
    if (!p.at(.ident)) return none;
    const m = p.mark();
    u.log.quiet += 1;
    const got = p.name(.{});
    u.log.quiet -= 1;
    const n = got catch |e| {
        if (e == error.NoSpace) return e;
        p.back(m);
        return none;
    };
    if (try decls.typeOfName(p, &n)) |ty| if (u.classType(ty)) |c| if (objc.infoOf(u, c)) |x| if (x.what == .class) {
        if (p.at(.less)) return u.classType(try objc_decl.angled(p, ty)).?;
        return c;
    };
    p.back(m);
    return none;
}
fn atSuper(p: *const Parser) bool {
    if (!p.at(.ident) or !objc_decl.atWord(p, "super")) return false;
    return objc_decl.methodAround(p) != none;
}

/// At `[` in an expression: whether it begins a message, not a lambda.
pub fn atMessage(p: *const Parser) bool {
    if (!p.u.options.objc) return false;
    if (p.u.options.c) return true;
    const a = p.peek(1);
    const b = p.peek(2);
    return switch (a) {
        .r_square, .equal => false,
        .amp => !(b == .r_square or b == .comma or b == .ident or b == .ellipsis),
        .star => b != .kw_this,
        .kw_this => !(b == .r_square or b == .comma),
        .ident => switch (b) {
            .r_square, .comma, .equal, .ellipsis => false,
            else => true,
        },
        .ellipsis => false,
        else => true,
    };
}

/// `[receiver selector: argument ...]`
pub fn message(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    p.next();
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    var r: Receiver = .{};
    const m = p.mark();
    if (atSuper(p) and p.peek(1) != .dot) {
        r.super = true;
        p.next();
    } else {
        r.class = try className(p);
        if (r.class != none and (p.at(.dot) or p.at(.r_square))) {
            // `[Foo.shared go]`
            p.back(m);
            r.class = none;
        }
        if (r.class == none) {
            const e = try exprs.expression(p);
            if (p.isDependentTree(e)) return p.failAt(where, "a message to something that is not known is not supported", none);
            r.object = try asObject(p, e);
        }
    }
    var s: objc_decl.Text = .{};
    const mark = u.stack.len;
    defer u.stack.len = mark;
    if (!objc_decl.atPart(p) and !p.at(.colon)) return p.fail("the name of a method is expected here");
    if (objc_decl.atPart(p)) {
        try s.put(objc_decl.wordAt(p, 0));
        p.next();
    }
    while (p.at(.colon)) {
        try s.put(":");
        p.next();
        _ = try u.stack.add(try argument(p));
        if (objc_decl.atPart(p)) {
            try s.put(objc_decl.wordAt(p, 0));
            p.next();
            if (!p.at(.colon)) return p.fail("':' is expected here");
        }
    }
    while (p.eat(.comma)) _ = try u.stack.add(try argument(p));
    try p.expect(.r_square);
    var args: [256]u32 = undefined;
    const given = u.stack.from(mark);
    if (given.len > args.len) return error.NoSpace;
    @memcpy(args[0..given.len], given);
    if (u.options.arc) for ([_][]const u8{ "retain", "release", "autorelease", "retainCount", "dealloc" }) |w| if (eql(u8, s.slice(), w)) {
        return p.failAt(where, "with ARC the program does not send '{s}'", try u.symbols.intern(w));
    };
    return send(p, r, try u.symbols.intern(s.slice()), args[0..given.len], where);
}
fn argument(p: *Parser) Error!u32 {
    const e = if (p.at(.l_brace)) try exprs.bracedList(p) else try exprs.readAssignment(p);
    if (p.isDependentTree(e)) return p.fail("a message with an argument that is not known is not supported");
    try check.settle(p, e);
    return e;
}

// ---- properties and subscripts ----

/// In `sub` of a tree `property`.
const to_object: u8 = 0;
const to_class: u8 = 1;
const to_super: u8 = 2;

/// Behind `.`: `object.name`. The object is settled.
pub fn member(p: *Parser, object: u32, where: u32) Error!u32 {
    const u = p.u;
    const v = try convert_.rvalue(p, object);
    const name = try propertyName(p);
    var x = objc.pointee(u, u.tree(v).ty).?;
    while (x.what == .param) x = objc.pointee(u, x.bound) orelse return p.failAt(where, "this object has no properties", none);
    var found: u32 = none;
    var of_class = false;
    switch (x.what) {
        .class => found = objc.findProperty(u, x.decl, name, false),
        .meta => {
            of_class = true;
            if (isClassSelf(p, v)) found = objc.findProperty(u, u.objc.methods.at(objc_decl.methodAround(p)).owner, name, true);
        },
        else => found = objc.propertyInProtocols(u, u.list(x.protocols), name, false),
    }
    if (found == none) {
        const m = if (x.what == .class) objc.findMethod(u, x.decl, name, false) else if (of_class and isClassSelf(p, v)) objc.findMethod(u, u.objc.methods.at(objc_decl.methodAround(p)).owner, name, true) else if (x.what == .id) objc.methodInProtocols(u, u.list(x.protocols), name, false) else none;
        if (m == none) return p.failAt(where, "this object has no property '{s}'", name);
    }
    return p.make(.{ .op = .property, .sub = to_object, .a = v, .b = found, .c = name, .loc = where });
}
fn propertyName(p: *Parser) Error!Sym {
    if (!objc_decl.atPart(p)) return p.fail("the name of a property is expected here");
    const s = p.token().sym;
    p.next();
    return s;
}
/// At `.` behind the name of class `d`.
fn classMember(p: *Parser, d: u32, where: u32) Error!u32 {
    const u = p.u;
    p.next();
    const name = try propertyName(p);
    const found = objc.findProperty(u, d, name, true);
    if (found == none and objc.findMethod(u, d, name, true) == none) return p.failAt(where, "the class has no property '{s}'", name);
    return p.make(.{ .op = .property, .sub = to_class, .b = found, .c = name, .value = d, .loc = where });
}
/// `super.name`
fn superMember(p: *Parser, where: u32) Error!u32 {
    const u = p.u;
    p.next();
    p.next();
    const m = u.objc.methods.at(objc_decl.methodAround(p));
    const above = objc.infoOf(u, m.owner).?.super;
    if (above == none) return p.failAt(where, "there is no class above this one", none);
    const name = try propertyName(p);
    const found = objc.findProperty(u, above, name, m.class_method);
    if (found == none and objc.findMethod(u, above, name, m.class_method) == none) return p.failAt(where, "the class above has no property '{s}'", name);
    return p.make(.{ .op = .property, .sub = to_super, .b = found, .c = name, .loc = where });
}

/// At a name: what only this language makes of it; null, and nothing read, for all else.
pub fn atName(p: *Parser) Error!?u32 {
    const where = p.loc();
    const w = objc_decl.wordAt(p, 0);
    if (p.peek(1) == .dot) {
        if (atSuper(p)) return try superMember(p, where);
        const m = p.mark();
        const d = try className(p);
        if (d == none) return null;
        if (p.at(.dot)) return try classMember(p, d, where);
        p.back(m);
        return null;
    }
    if (eql(u8, w, "__objc_yes") or eql(u8, w, "__objc_no")) {
        p.next();
        return try number(p, where, @intFromBool(eql(u8, w, "__objc_yes")), boolType(p));
    }
    if (eql(u8, w, "__builtin_available") and p.peek(1) == .l_paren) {
        p.next();
        return try available(p, where);
    }
    return null;
}
/// `BOOL`: a character on Intel's Macs and with the GNU runtimes.
fn boolType(p: *const Parser) Type {
    return .basic(if (p.u.target.os == .macos and p.u.target.arch != .x86_64) .bool else .schar);
}

/// What is read or assigned by messages.
const Access = struct {
    r: Receiver,
    getter: Sym,
    setter: Sym,
    /// Of `x[i]`: the index, a value; `keyed`: it is an object.
    index: u32 = none,
    keyed: bool = false,
    name: Sym = none,
};

fn accessOf(p: *Parser, e: u32) Error!?Access {
    const u = p.u;
    var i = e;
    while (u.tree(i).op == .paren) i = u.tree(i).a;
    const x = u.tree(i).*;
    if (x.flags.checked) return null;
    if (x.op == .property) {
        var a: Access = .{ .r = .{ .object = x.a, .class = if (x.sub == to_class) @intCast(x.value) else none, .super = x.sub == to_super }, .getter = x.c, .setter = none, .name = x.c };
        if (x.b != none) {
            a.getter = u.objc.properties.at(x.b).getter;
            a.setter = u.objc.properties.at(x.b).setter;
        } else {
            var s: objc_decl.Text = .{};
            const name = u.text(x.c);
            try s.put("set");
            try s.put(&.{std.ascii.toUpper(name[0])});
            try s.put(name[1..]);
            try s.put(":");
            a.setter = try u.symbols.intern(s.slice());
        }
        return a;
    }
    if (x.op != .index) return null;
    try check.settle(p, x.a);
    if (p.isDependentTree(x.a)) return null;
    const ty = u.tree(x.a).ty;
    if (u.types.kind(ty) != .pointer or objc.pointee(u, ty) == null) return null;
    try check.settle(p, x.b);
    var k = try convert_.rvalue(p, x.b);
    const tk = u.tree(k).ty;
    const keyed = objc.isObject(u, tk);
    if (!keyed and !u.types.isInteger(tk) and u.types.kind(tk) != .enum_) return p.failAt(x.loc, "the index of an object is a number or an object", none);
    if (keyed) k = try as(p, k, tk);
    return .{
        .r = .{ .object = try convert_.rvalue(p, x.a) },
        .getter = try u.symbols.intern(if (keyed) "objectForKeyedSubscript:" else "objectAtIndexedSubscript:"),
        .setter = try u.symbols.intern(if (keyed) "setObject:forKeyedSubscript:" else "setObject:atIndexedSubscript:"),
        .index = k,
        .keyed = keyed,
    };
}
fn read(p: *Parser, a: *const Access, where: u32) Error!u32 {
    if (a.index == none) return send(p, a.r, a.getter, &.{}, where);
    if ((try resolve(p, a.r, a.getter, where)).method == none) return p.failAt(where, "this object has no '[]'", none);
    return send(p, a.r, a.getter, &.{a.index}, where);
}
/// Gives it the value of the hidden variable `v`.
fn write(p: *Parser, a: *const Access, v: u32, where: u32) Error!u32 {
    const k = try resolve(p, a.r, a.setter, where);
    if (k.method == none) return if (a.index == none) p.failAt(where, "the property '{s}' cannot be assigned", a.name) else p.failAt(where, "this object cannot be changed with '[]'", none);
    const e = try check.nameOf(p, v, where);
    return if (a.index == none) send(p, a.r, a.setter, &.{e}, where) else send(p, a.r, a.setter, &.{ e, a.index }, where);
}
/// The type of what the setter takes.
fn valueType(p: *Parser, a: *const Access, where: u32) Error!Type {
    const u = p.u;
    const k = try resolve(p, a.r, a.setter, where);
    if (k.method == none) return if (a.index == none) p.failAt(where, "the property '{s}' cannot be assigned", a.name) else p.failAt(where, "this object cannot be changed with '[]'", none);
    const m = u.objc.methods.at(k.method);
    if (u.list(m.params).len == 0) return p.failAt(where, "the property '{s}' cannot be assigned", a.name);
    return u.types.deref(try objc.stand(p, .of(u.list(m.params)[0]), k.info, k.own)).bare();
}
/// The object and the index are used twice: variables for them.
fn once(p: *Parser, a: *Access, vs: *[4]u32, n: *usize, where: u32) Error!void {
    if (a.r.object != none) {
        const self = isClassSelf(p, a.r.object);
        const v = try hidden(p, p.u.tree(a.r.object).ty.bare(), a.r.object, where);
        vs[n.*] = v;
        n.* += 1;
        if (!self) a.r.object = try convert_.rvalue(p, try check.nameOf(p, v, where));
    }
    if (a.index != none) {
        const v = try hidden(p, p.u.tree(a.index).ty.bare(), a.index, where);
        vs[n.*] = v;
        n.* += 1;
        a.index = try convert_.rvalue(p, try check.nameOf(p, v, where));
    }
}

/// Tree `i`, `x`, when it reads or assigns a property or an element of an object: it is replaced.
/// False: it is something else.
pub fn desugar(p: *Parser, i: u32, x: *const Tree) Error!bool {
    const u = p.u;
    const where = x.loc;
    const counts = (x.op == .unary or x.op == .postfix) and (x.sub == @backingInt(Kind.plus_plus) or x.sub == @backingInt(Kind.minus_minus));
    switch (x.op) {
        .property, .index => {
            const a = try accessOf(p, i) orelse return false;
            return replace(p, i, try read(p, &a, where));
        },
        .assign => {},
        .unary, .postfix => if (!counts) return false,
        else => return false,
    }
    if (p.isDependentTree(x.a)) return false;
    var a = try accessOf(p, x.a) orelse return false;
    const ty = try valueType(p, &a, where);
    var vs: [4]u32 = undefined;
    var n: usize = 0;
    var statements: [5]u32 = undefined;
    var k: usize = 0;
    var value: u32 = undefined;
    var old: u32 = none;
    if (x.op == .assign and x.sub == @backingInt(Kind.equal)) {
        if (u.tree(x.b).op != .braced) try check.settle(p, x.b);
        value = x.b;
    } else {
        try once(p, &a, &vs, &n, where);
        for (vs[0..n]) |v| {
            statements[k] = try declared(p, &.{v}, where);
            k += 1;
        }
        var was = try read(p, &a, where);
        var by: u32 = undefined;
        var op: Kind = undefined;
        if (x.op == .assign) {
            try check.settle(p, x.b);
            by = x.b;
            op = vectors.plainOf(@fromBackingInt(x.sub)) orelse return p.failAt(where, "this operator is not supported for a property", none);
        } else {
            by = try number(p, where, 1, .basic(.int));
            op = if (x.sub == @backingInt(Kind.plus_plus)) .plus else .minus;
            if (x.op == .postfix) {
                old = try hidden(p, u.tree(was).ty.bare(), was, where);
                statements[k] = try declared(p, &.{old}, where);
                k += 1;
                was = try check.nameOf(p, old, where);
            }
        }
        value = try as_(p, try both(p, op, was, by, where), ty);
    }
    const v = try hidden(p, ty, value, where);
    statements[k] = try declared(p, &.{v}, where);
    statements[k + 1] = try evaluated(p, try write(p, &a, v, where), where);
    return replace(p, i, try sequence(p, statements[0 .. k + 2], try check.nameOf(p, if (old != none) old else v, where), where));
}
/// The result of an operator as the type of the property, as for `x += y`.
fn as_(p: *Parser, e: u32, ty: Type) Error!u32 {
    const c = try p.over(.cast, p.u.tree(e).loc, &.{e}, .{ .op = .cast, .sub = @backingInt(unit.CastKind.c_style), .a = e, .ty = ty });
    try check.settle(p, c);
    return c;
}
fn replace(p: *Parser, i: u32, by: u32) bool {
    p.u.tree(i).* = p.u.tree(by).*;
    return true;
}

// ---- behind `@` ----

/// At `@` in an expression.
pub fn at(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    if (!u.options.objc) return p.fail("'@' has no meaning outside of Objective-C");
    p.next();
    switch (p.kind()) {
        .string_lit => return string(p, where),
        .l_paren => {
            p.next();
            const e = try exprs.expression(p);
            try p.expect(.r_paren);
            return boxed(p, e, false, where);
        },
        .number, .char_lit, .kw_true, .kw_false => {
            const truth = p.at(.kw_true) or p.at(.kw_false);
            const is_char = p.at(.char_lit);
            const e = try exprs.literalAt(p);
            // In C it would be an int.
            return boxed(p, if (is_char and u.types.kind(u.tree(e).ty) == .int) try as_(p, e, .basic(.char)) else e, truth, where);
        },
        .minus, .plus => {
            const k = p.kind();
            p.next();
            if (!p.at(.number)) return p.fail("a number is expected here");
            return boxed(p, try one(p, k, try exprs.literalAt(p), where), false, where);
        },
        .l_square => return array(p, where),
        .l_brace => return dictionary(p, where),
        else => {},
    }
    const Which = enum { selector, encode, protocol, available, __objc_yes, __objc_no };
    const which = std.meta.stringToEnum(Which, objc_decl.wordAt(p, 0)) orelse return p.fail("this word means nothing behind '@' here");
    p.next();
    switch (which) {
        .__objc_yes, .__objc_no => return boxed(p, try number(p, where, @intFromBool(which == .__objc_yes), boolType(p)), true, where),
        .selector => {
            try p.expect(.l_paren);
            // `@selector((name:))`
            const doubled = p.eat(.l_paren);
            var s: objc_decl.Text = .{};
            while (objc_decl.atPart(p) or p.at(.colon) or p.at(.colon_colon)) : (p.next()) {
                try s.put(if (p.at(.colon)) ":" else if (p.at(.colon_colon)) "::" else objc_decl.wordAt(p, 0));
            }
            if (s.len == 0) return p.fail("the name of a method is expected here");
            if (doubled) try p.expect(.r_paren);
            try p.expect(.r_paren);
            return selectorTree(p, try u.symbols.intern(s.slice()), where);
        },
        .encode => {
            try p.expect(.l_paren);
            const t = try decls.typeId(p);
            try p.expect(.r_paren);
            var buf: [8192]u8 = undefined;
            var e: encode.Encoder = .init(p, &buf);
            try e.ofType(t, where);
            const from = try u.strings.addAll(e.text());
            return exprs.stringTree(p, where, from, @intCast(e.len), .char);
        },
        .protocol => {
            try p.expect(.l_paren);
            if (!p.at(.ident)) return p.fail("the name of a protocol is expected here");
            const i = objc.protocolNamed(u, p.token().sym) orelse return p.failAt(where, "there is no protocol '{s}'", p.token().sym);
            if (!u.objc.protocols.at(i).defined) return p.failAt(where, "the protocol '{s}' is only announced here", p.token().sym);
            p.next();
            try p.expect(.r_paren);
            return recordValue(p, .protocol_reference, i, 0, try objectType(p, "Protocol"), where);
        },
        .available => return available(p, where),
    }
}

/// `Name *`, or `id` when the class is not declared.
fn objectType(p: *Parser, name: []const u8) Error!Type {
    const u = p.u;
    const d = objc.classNamed(u, try u.symbols.intern(name));
    return if (d == none) objc.idType(u) else u.types.pointer(u.decl(d).ty);
}
/// A class of Foundation that a literal needs.
fn needed(p: *Parser, name: []const u8, where: u32) Error!u32 {
    const s = try p.u.symbols.intern(name);
    const d = objc.classNamed(p.u, s);
    if (d == none or !objc.infoOf(p.u, d).?.defined) return p.failAt(where, "this literal needs the class '{s}'", s);
    return d;
}

/// `@"a" "b" @"c"`: an object that is there from the beginning.
fn string(p: *Parser, where: u32) Error!u32 {
    const u = p.u;
    const from = u.strings.len;
    while (true) {
        const e = u.tree(try exprs.readString(p)).*;
        if (e.op != .string or e.sub != @backingInt(@import("literal.sig").Encoding.char)) return p.failAt(where, "this kind of string is no object", none);
        // They stand behind each other.
        if (e.a + e.b != u.strings.len) return error.NoSpace;
        if (!(p.at(.at) and p.peek(1) == .string_lit)) break;
        p.next();
    }
    return p.make(.{ .op = .record, .a = try u.record(.string, try u.symbols.intern(u.strings.from(from)), 0), .ty = try objectType(p, "NSString"), .loc = where, .flags = .{ .checked = true } });
}

/// `@(e)`, `@12`. `truth`: it was written `@YES` or `@true`.
fn boxed(p: *Parser, e: u32, truth: bool, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    if (p.isDependentTree(e)) return p.failAt(where, "a literal whose type is not known is not supported", none);
    var v = try convert_.rvalue(p, e);
    var ty = t.unatomic(u.tree(v).ty).bare();
    if (t.kind(ty) == .pointer) {
        const of = t.pointee(ty);
        if (t.kind(of) != .char) return p.failAt(where, "only numbers and strings can stand in '@( )'", none);
        const d = try needed(p, "NSString", where);
        return send(p, .{ .class = d }, try u.symbols.intern("stringWithUTF8String:"), &.{v}, where);
    }
    if (t.kind(ty) == .record) return p.failAt(where, "structures in '@( )' are not supported yet", none);
    if (t.kind(ty) == .enum_) {
        ty = check.valueType(p, ty);
        v = try check.convert(p, try as_(p, v, ty), ty);
    }
    const name = if (truth) "numberWithBool:" else switch (t.kind(ty)) {
        .bool => "numberWithBool:",
        .char => if (u.options.char_unsigned) "numberWithUnsignedChar:" else "numberWithChar:",
        .schar => "numberWithChar:",
        .uchar => "numberWithUnsignedChar:",
        .short => "numberWithShort:",
        .ushort => "numberWithUnsignedShort:",
        .int => "numberWithInt:",
        .uint => "numberWithUnsignedInt:",
        .long => "numberWithLong:",
        .ulong => "numberWithUnsignedLong:",
        .llong => "numberWithLongLong:",
        .ullong => "numberWithUnsignedLongLong:",
        .float => "numberWithFloat:",
        .double => "numberWithDouble:",
        else => return p.failAt(where, "a value of this type cannot stand in '@( )'", none),
    };
    const d = try needed(p, "NSNumber", where);
    return send(p, .{ .class = d }, try u.symbols.intern(name), &.{v}, where);
}

/// An element of `@[ ]` or `@{ }` as an `id`.
fn item(p: *Parser) Error!u32 {
    const u = p.u;
    const where = p.loc();
    const e = try argument(p);
    if (!objc.isObject(u, (try u.types.decay(u.tree(e).ty)).bare())) return p.failAt(where, "only objects can stand in this literal", none);
    return as(p, e, try objc.idType(u));
}
/// An array of the values on the stack from `mark`, every second one from `first` on.
fn valuesFrom(p: *Parser, mark: u32, first: u32, step: u32, where: u32) Error!u32 {
    const u = p.u;
    const n = (u.stack.len - mark) / step;
    const own = u.stack.len;
    for (0..n) |i| _ = try u.stack.add(u.stack.items[mark + first + i * step]);
    // An empty one is never looked at.
    if (n == 0) _ = try u.stack.add(try convert_.implicit(p, try number(p, where, 0, .basic(.int)), try objc.idType(u)));
    const l = try u.popList(own);
    const list = try p.over(.braced, where, u.list(l), .{ .op = .braced, .b = l });
    return hidden(p, try u.types.array(try objc.idType(u), @max(n, 1)), list, where);
}
/// A message to a class with values that are not looked at: the arrays are what the runtime expects.
fn direct(p: *Parser, class: u32, selector: []const u8, args: []const u32, where: u32) Error!u32 {
    const u = p.u;
    var all: [8]u32 = undefined;
    all[0] = try convert_.rvalue(p, try classTree(p, class, where));
    all[1] = try convert_.rvalue(p, try selectorTree(p, try u.symbols.intern(selector), where));
    for (args, all[2..][0..args.len]) |a, *to| to.* = try convert_.rvalue(p, a);
    return callWith(p, "objc_msgSend", try u.types.pointer(u.decl(class).ty), all[0 .. args.len + 2], .{ .message = 1, .quiet = false }, where);
}

/// The same to an object, with the type of the result given.
pub fn sendRaw(p: *Parser, object: u32, selector: []const u8, result: Type, args: []const u32, where: u32) Error!u32 {
    const u = p.u;
    var all: [8]u32 = undefined;
    all[0] = try convert_.rvalue(p, object);
    all[1] = try convert_.rvalue(p, try selectorTree(p, try u.symbols.intern(selector), where));
    for (args, all[2..][0..args.len]) |a, *to| to.* = try convert_.rvalue(p, a);
    return callWith(p, "objc_msgSend", result, all[0 .. args.len + 2], .{ .message = 1, .quiet = false }, where);
}

fn array(p: *Parser, where: u32) Error!u32 {
    const u = p.u;
    p.next();
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    while (!p.at(.r_square)) {
        _ = try u.stack.add(try item(p));
        if (!p.eat(.comma)) break;
    }
    try p.expect(.r_square);
    const n = u.stack.len - mark;
    const d = try needed(p, "NSArray", where);
    const v = try valuesFrom(p, mark, 0, 1, where);
    const c = try direct(p, d, "arrayWithObjects:count:", &.{ try check.nameOf(p, v, where), try number(p, where, n, .basic(.ulong)) }, where);
    return sequence(p, &.{try declared(p, &.{v}, where)}, c, where);
}
fn dictionary(p: *Parser, where: u32) Error!u32 {
    const u = p.u;
    p.next();
    const saved = p.greater_closes;
    p.greater_closes = false;
    defer p.greater_closes = saved;
    const mark = u.stack.len;
    defer u.stack.len = mark;
    while (!p.at(.r_brace)) {
        const key = try item(p);
        try p.expect(.colon);
        _ = try u.stack.add(key);
        _ = try u.stack.add(try item(p));
        if (!p.eat(.comma)) break;
    }
    try p.expect(.r_brace);
    const n = (u.stack.len - mark) / 2;
    const d = try needed(p, "NSDictionary", where);
    const keys = try valuesFrom(p, mark, 0, 2, where);
    const values = try valuesFrom(p, mark, 1, 2, where);
    const c = try direct(p, d, "dictionaryWithObjects:forKeys:count:", &.{ try check.nameOf(p, values, where), try check.nameOf(p, keys, where), try number(p, where, n, .basic(.ulong)) }, where);
    return sequence(p, &.{ try declared(p, &.{keys}, where), try declared(p, &.{values}, where) }, c, where);
}

/// At `(` of `@available(macOS 11.0, *)`: asks the system for its version.
fn available(p: *Parser, where: u32) Error!u32 {
    const u = p.u;
    try p.expect(.l_paren);
    var version: ?u32 = null;
    while (!p.at(.r_paren)) {
        if (p.eat(.comma) or p.eat(.star)) continue;
        if (!p.at(.ident)) return p.fail("the name of a system is expected here");
        const name = objc_decl.wordAt(p, 0);
        p.next();
        if (!p.at(.number)) return p.fail("a version is expected here");
        // `10.15.4` is one number to the preprocessor, `10_15` too.
        var parts: [3]u32 = .{ 0, 0, 0 };
        var k: usize = 0;
        for (u.text(p.token().sym)) |c| switch (c) {
            '0'...'9' => parts[k] = parts[k] *| 10 +| (c - '0'),
            '.', '_' => {
                k += 1;
                if (k == 3) return p.fail("a version has three numbers at most");
            },
            else => return p.fail("a version is expected here"),
        };
        p.next();
        if (parts[0] > 0xffff or parts[1] > 0xff or parts[2] > 0xff) return p.fail("this is no version");
        if (std.ascii.eqlIgnoreCase(name, "macos") or eql(u8, name, "macosx")) version = (parts[0] << 16) | (parts[1] << 8) | parts[2];
    }
    p.next();
    // `*`: every version of the systems that are not named.
    const v = version orelse return number(p, where, 1, .basic(.int));
    if (u.target.os != .macos) return number(p, where, 1, .basic(.int));
    const uint: Type = .basic(.uint);
    const s = try hidden(p, try u.types.array(uint, 2), none, where);
    // 1: macOS.
    const first = try both(p, .equal, try element(p, s, 0, where), try number(p, where, 1, uint), where);
    const second = try both(p, .equal, try element(p, s, 1, where), try number(p, where, v, uint), where);
    const c = try library(p, "_availability_version_check", .basic(.bool), &.{ try number(p, where, 1, uint), try check.nameOf(p, s, where) }, where);
    return sequence(p, &.{ try declared(p, &.{s}, where), try evaluated(p, first, where), try evaluated(p, second, where) }, c, where);
}

// ---- synthesized methods ----

/// The body of the getter or setter of property `i`. The parser is inside of the method.
pub fn accessorBody(p: *Parser, i: u32, sets: bool) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const x = u.objc.properties.at(i).*;
    const where = x.loc;
    if (x.memory == .weak and !objc.isWeak(u, u.decl(x.ivar).ty)) return p.failAt(where, "the property '{s}' is weak, which needs ARC (-fobjc-arc) or -fobjc-weak", x.name);
    const ty = x.ty.bare();
    const self = (try selfTree(p, where)).?;
    const command = (try parameterOf(p, 1, where)).?;
    const place = try p.over(.member, where, &.{self}, .{ .op = .member, .a = self, .b = x.ivar, .flags = .{ .arrow = true } });
    try check.settle(p, place);
    const address = try one(p, .amp, place, where);
    const number_type = check.differenceType(p);
    const offset = try both(p, .minus, try as(p, address, number_type), try as(p, self, number_type), where);
    const kept = x.memory == .retain or x.memory == .copy;
    const z = try layout.sizeOf(u, ty, where);
    const by_copy = !x.nonatomic and !kept and (t.kind(ty) == .record or z.size > t.target.word());
    const atomic = try number(p, where, @intFromBool(!x.nonatomic), boolType(p));
    const pointer = try t.pointer(.basic(.void));
    const size = try number(p, where, z.size, number_type);
    const truth = boolType(p);
    if (!sets) {
        var value = place;
        if (kept and !x.nonatomic) {
            value = try as(p, try library(p, "objc_getProperty", try objc.idType(u), &.{ self, command, offset, atomic }, where), ty);
        } else if (by_copy) {
            const v = try hidden(p, ty, none, where);
            const to = try as(p, try one(p, .amp, try check.nameOf(p, v, where), where), pointer);
            const c = try library(p, "objc_copyStruct", .basic(.void), &.{ to, try as(p, address, pointer), size, atomic, try number(p, where, 0, truth) }, where);
            value = try sequence(p, &.{ try declared(p, &.{v}, where), try evaluated(p, c, where) }, try check.nameOf(p, v, where), where);
        }
        const r = try p.make(.{ .op = .@"return", .a = try check.returned(p, value, where), .loc = where });
        return p.make(.{ .op = .compound, .b = try u.makeList(&.{r}), .loc = where });
    }
    const v = try check.nameOf(p, u.paramsOf(p.function)[2], where);
    const e = if (kept) blk: {
        const name = if (x.memory == .copy)
            (if (x.nonatomic) "objc_setProperty_nonatomic_copy" else "objc_setProperty_atomic_copy")
        else if (x.nonatomic) "objc_setProperty_nonatomic" else "objc_setProperty_atomic";
        break :blk try throwing(p, name, .basic(.void), &.{ self, command, try as(p, v, try objc.idType(u)), offset }, where);
    } else if (by_copy)
        try library(p, "objc_copyStruct", .basic(.void), &.{ try as(p, address, pointer), try as(p, try one(p, .amp, v, where), pointer), size, atomic, try number(p, where, 0, truth) }, where)
    else
        try both(p, .equal, place, v, where);
    return p.make(.{ .op = .compound, .b = try u.makeList(&.{try evaluated(p, e, where)}), .loc = where });
}
