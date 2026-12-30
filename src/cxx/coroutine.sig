//! @zpm/cxx: coroutines, [dcl.fct.def.coroutine]: which calls of the promise and of the awaiters a
//! `co_await`, `co_yield` or `co_return` stands for. gen_coroutine.sig makes the code.
//!
//! The first of these words in a body makes the function a coroutine: `Unit.Coroutine` then has the
//! promise, a hidden variable, and all that is done around the body. A `co_await` is settled to a
//! tree with a hidden variable for the awaiter and the calls of its three functions.

const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lookup = @import("lookup.sig");
const parser = @import("parser.sig");
const template = @import("template.sig");
const check = @import("check.sig");
const convert = @import("convert.sig");
const dealloc = @import("dealloc.sig");
const layout = @import("layout.sig");
const target_more = @import("target_more.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Parser = parser.Parser;
const Type = types.Type;
const Tree = unit.Tree;

/// Which part of the coroutine waits: `Tree.c` of a `co_await`.
pub const Stage = enum(u32) { body, initial, final };
/// What `await_suspend` gives: `Tree.sub` of a `co_await`. Of a handle the tree is its address.
pub const Suspends = enum(u8) { always, by_bool, by_handle };

/// The coroutine record of the function being read, which becomes a coroutine here.
fn begin(p: *Parser, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const f = p.function;
    if (f == none) return p.failAt(where, "this stands only in the body of a function", none);
    if (p.unevaluated != 0) return p.failAt(where, "nothing is waited for where nothing is evaluated", none);
    if (u.funcOf(f).co != none) return u.funcOf(f).co;
    const x = u.funcOf(f).*;
    const d = u.decl(f).*;
    const class = u.memberOf(f);
    if (x.role == .constructor or x.role == .destructor) return p.failAt(where, "a constructor or destructor cannot be a coroutine", none);
    if (d.name == u.known.main and d.scope == unit.Unit.global) return p.failAt(where, "'main' cannot be a coroutine", none);
    if (t.node(d.ty).flags.variadic) return p.failAt(where, "a function with '...' cannot be a coroutine", none);
    const closure = if (class) |c| u.classOf(c).lambda else false;
    if (d.flags.consteval or (d.flags.constexpr and !closure)) return p.failAt(where, "a constexpr function cannot be a coroutine", none);
    if (x.deduce_result or p.deduced == f) return p.failAt(where, "the result type of a coroutine must be written", none);
    if (p.returns != none) return p.failAt(p.returns, "a coroutine has 'co_return', not 'return'", none);
    if (x.explicit_this) return p.failAt(where, "a coroutine with an explicit object parameter is not supported yet", none);
    if (u.std_scope == none) return p.failAt(where, "a coroutine needs <coroutine>", none);
    const result = t.node(d.ty).a;

    // std::coroutine_traits<R, [object,] parameters...>::promise_type
    const params = u.paramsOf(f);
    var args: [66]types.Arg = undefined;
    var names: [65]u32 = undefined;
    if (params.len + 2 > args.len) return error.NoSpace;
    args[0] = .{ .kind = .type, .ty = result };
    var n: usize = 0;
    if (class != null and !d.flags.static) {
        const node = t.node(d.ty);
        const object = try t.withCv(u.decl(class.?).ty, node.cv & 1 != 0, node.cv & 2 != 0);
        args[1] = .{ .kind = .type, .ty = if (node.flags.ref == .r) try t.rref(object) else try t.lref(object) };
        const self = try p.make(.{ .op = .this, .ty = try t.pointer(object), .loc = where, .flags = .{ .checked = true } });
        names[0] = try p.make(.{ .op = .unary, .sub = @backingInt(lex.Kind.star), .a = self, .ty = object, .category = .lvalue, .loc = where, .flags = .{ .checked = true } });
        n = 1;
    }
    for (params) |k| {
        args[n + 1] = .{ .kind = .type, .ty = u.decl(k).ty };
        names[n] = try check.nameOf(p, k, where);
        n += 1;
    }
    const traits = try inStd(p, "coroutine_traits", args[0 .. n + 1], where);
    const found = try memberNamed(p, traits, u.known.promise_type);
    if (found == none) return p.failAt(where, "'{s}' cannot be a coroutine: its result type has no 'promise_type'", d.name);
    const promise = (try p.typeOfDecl(found) orelse return p.failAt(where, "'promise_type' is no type", none)).bare();
    const c = u.classType(promise) orelse return p.failAt(where, "'promise_type' is no class", none);
    if (!u.classOf(c).complete) try template.complete(p, c, where);
    if (!u.classOf(c).complete) return p.failAt(where, "the class '{s}' is not complete here", u.decl(c).name);
    const z = try layout.sizeOf(u, promise, where);
    if (z.alignment > target_more.newAlign(u.target)) return p.failAt(where, "a promise with this alignment is not supported yet", none);

    var y: unit.Coroutine = .{ .function = f, .loc = where };
    // Of the parameters it is given copies, which the coroutine keeps.
    const mark = u.stack.len;
    for (0..params.len) |i| {
        const k = u.paramsOf(f)[i];
        const ty = u.decl(k).ty;
        if (t.isRef(ty)) {
            _ = try u.stack.add(none);
            continue;
        }
        const w = try layout.sizeOf(u, ty, where);
        if (w.alignment > target_more.newAlign(u.target)) return p.failAt(where, "a parameter of a coroutine with this alignment is not supported yet", none);
        const e = try convert.into(p, try moving(p, try check.nameOf(p, k, where)), ty.bare(), .{});
        if (u.classType(ty)) |b| try check.needDestructor(p, b, where);
        _ = try u.stack.add(e);
    }
    y.params = try u.popList(mark);
    // The promise: from the parameters, if a constructor takes them.
    y.promise = try u.declareUnnamed(.{ .kind = .variable, .loc = where, .scope = d.inner, .ty = promise, .flags = .{ .defined = true } });
    const how: convert.Constructing = .{ .explicit = true };
    const takes = n != 0 and try convert.constructorFor(p, c, names[0..n], how, where) != none;
    const start = if (takes) try convert.construct(p, promise, names[0..n], how, where) else try check.defaultObject(p, promise, where);
    if (takes) try check.needDestructor(p, c, where);
    u.decl(y.promise).init = start;

    const failure = try memberNamed(p, c, try u.symbols.intern("get_return_object_on_allocation_failure"));
    try allocation(p, &y, c, names[0..n], failure != none, where);
    if (failure != none) {
        if (u.decl(failure).kind != .function or !u.decl(failure).flags.static) return p.failAt(where, "'get_return_object_on_allocation_failure' must be one static function", none);
        const e = try p.make(try check.callFunction(p, failure, &.{}, where));
        u.tree(e).flags.checked = true;
        y.failure = try asReturned(p, e, result);
    }

    // What the caller gets.
    const object = try promised(p, &y, "get_return_object", &.{}, where);
    const given = u.tree(object).ty;
    if (t.kind(result) == .void) {
        y.result = object;
    } else if (u.classType(result) == null or given.sameBare(result)) {
        y.result = try asReturned(p, object, result);
    } else {
        // It becomes the result when the coroutine has stopped for the first time.
        if (t.kind(given) == .void) return p.failAt(where, "'get_return_object' gives nothing", none);
        y.object = try u.declareUnnamed(.{ .kind = .variable, .loc = where, .scope = d.inner, .ty = given.bare() });
        try check.initialize(p, y.object, .copy, object, where);
        u.decl(y.object).flags.defined = true;
        const name = try check.nameOf(p, y.object, where);
        const moved = try moving(p, name);
        const s = try convert.sequence(p, moved, result, .{});
        y.returned = if (s.good()) try convert.apply(p, moved, &s, result) else try convert.into(p, name, result, .{});
    }
    const r = try u.coroutines.add(y);
    u.funcOf(f).co = r;
    return r;
}

/// `e` as the result of type `ty`.
fn asReturned(p: *Parser, e: u32, ty: Type) Error!u32 {
    return if (p.u.types.kind(ty) == .void) e else convert.into(p, e, ty, .{});
}

/// The lvalue `e` as something that can be moved from.
fn moving(p: *Parser, e: u32) Error!u32 {
    const x = p.u.tree(e).*;
    return p.make(.{ .op = .cast, .sub = @backingInt(unit.CastKind.implicit), .a = e, .ty = x.ty, .category = .xvalue, .loc = x.loc, .flags = .{ .checked = true } });
}

/// The class `std::name<args>`.
fn inStd(p: *Parser, name: []const u8, args: []const types.Arg, where: u32) Error!u32 {
    const u = p.u;
    const f = try lookup.inNamespace(u, u.std_scope, try u.symbols.intern(name), lookup.no_limit, .any);
    const d = f.one(u);
    u.stack.len = f.mark;
    if (d == none or u.decl(d).kind != .template) return p.failAt(where, "a coroutine needs <coroutine>", none);
    const ty = try template.typeFor(p, d, try u.types.list(args), where) orelse return p.failAt(where, "a coroutine needs <coroutine>", none);
    const c = u.classType(ty) orelse return p.failAt(where, "a coroutine needs <coroutine>", none);
    if (!u.classOf(c).complete) try template.complete(p, c, where);
    return c;
}

/// The only member of the class with this name, or none.
fn memberNamed(p: *Parser, class: u32, name: Sym) Error!u32 {
    const f = try lookup.inClass(p.u, class, name, .any);
    defer p.u.stack.len = f.mark;
    return f.one(p.u);
}

/// `object.name(args)`; null when the class has nothing with this name.
fn method(p: *Parser, object: u32, name: []const u8, args: []const u32, where: u32) Error!?u32 {
    const u = p.u;
    const class = try convert.needClass(p, u.tree(object).ty, where) orelse return null;
    const s = try u.symbols.intern(name);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    _ = try lookup.inClass(u, class, s, .any);
    if (u.stack.len == mark) return null;
    const f = try convert.resolve(p, .{ .candidates = u.stack.from(mark), .args = args, .object = object, .where = where }, s);
    return try check.callMember(p, object, false, f, args, where);
}

/// A call of a function that every promise must have.
fn promised(p: *Parser, y: *const unit.Coroutine, name: []const u8, args: []const u32, where: u32) Error!u32 {
    return try method(p, try check.nameOf(p, y.promise, where), name, args, where) orelse p.failAt(where, "the promise of the coroutine has no '{s}'", try p.u.symbols.intern(name));
}

/// Where the memory of the coroutine comes from and how it goes back, [dcl.fct.def.coroutine]/9-12.
fn allocation(p: *Parser, y: *unit.Coroutine, class: u32, names: []const u32, can_fail: bool, where: u32) Error!void {
    const u = p.u;
    const at: Tree = .{ .op = .call, .loc = where };
    // Known once the body is made.
    const size = try p.make(try check.builtinCall(p, &at, .__builtin_coro_size, &.{}, try check.sizeType(p)));
    u.tree(size).flags.checked = true;
    const made = try p.make(.{ .op = .nothing, .loc = where });
    const mark = u.stack.len;
    defer u.stack.len = mark;
    const new = try u.symbols.intern("operator new");
    _ = try lookup.inClass(u, class, new, .any);
    if (u.stack.len != mark) {
        // With the parameters behind the size, or else without them.
        var args: [66]u32 = undefined;
        args[0] = size;
        @memcpy(args[1..][0..names.len], names);
        var n = names.len + 1;
        if (n != 1 and try convert.choose(p, .{ .candidates = u.stack.from(mark), .args = args[0..n], .where = where }) == .none) n = 1;
        const f = try convert.resolve(p, .{ .candidates = u.stack.from(mark), .args = args[0..n], .where = where }, new);
        u.tree(made).* = try check.callFunction(p, f, args[0..n], where);
    } else if (can_fail) {
        const nothrow = try lookup.inNamespace(u, u.std_scope, try u.symbols.intern("nothrow"), lookup.no_limit, .any);
        const v = nothrow.one(u);
        u.stack.len = nothrow.mark;
        if (v == none) return p.failAt(where, "this coroutine needs <new>", none);
        const args = [_]u32{ size, try check.nameOf(p, v, where) };
        try check.allocationFunctions(p, "operator new", null, true);
        try check.withImplicit(p, new, mark);
        const f = try convert.resolve(p, .{ .candidates = u.stack.from(mark), .args = &args, .where = where }, new);
        u.tree(made).* = try check.callFunction(p, f, &args, where);
    } else {
        u.tree(made).* = try check.builtinCall(p, &at, .__builtin_operator_new, &.{size}, try u.types.pointer(.basic(.void)));
    }
    u.tree(made).flags.checked = true;
    y.allocate = made;

    // The one that is told the size comes first here, unlike for `delete`.
    u.stack.len = mark;
    const frame = try frameAddress(p, where);
    const old = try u.symbols.intern("operator delete");
    const found = try lookup.inClass(u, class, old, .any);
    const freed = try p.make(.{ .op = .nothing, .loc = where });
    if (u.stack.len != mark) {
        var best: ?dealloc.Form = null;
        for (u.stack.from(mark)) |f| {
            const form = dealloc.formOf(u, f) orelse continue;
            if (form.destroying or form.aligned) continue;
            if (best == null or (form.sized and !best.?.sized)) best = form;
        }
        const form = best orelse return p.failAt(where, "no operator delete of class '{s}' fits", u.decl(class).name);
        if (found.ambiguous) return p.failAt(where, "no operator delete of class '{s}' fits", u.decl(class).name);
        if (u.funcOf(form.f).deleted) return p.failAt(where, "the operator delete of class '{s}' is deleted", u.decl(class).name);
        const args = [_]u32{ frame, size };
        u.tree(freed).* = try check.callFunction(p, form.f, args[0..if (form.sized) 2 else 1], where);
    } else {
        u.tree(freed).* = try check.builtinCall(p, &at, .__builtin_operator_delete, &.{frame}, .basic(.void));
    }
    u.tree(freed).flags.checked = true;
    y.free = freed;
}

/// The address the coroutine is known by.
fn frameAddress(p: *Parser, where: u32) Error!u32 {
    const e = try p.make(try check.builtinCall(p, &.{ .op = .call, .loc = where }, .__builtin_coro_frame, &.{}, try p.u.types.pointer(.basic(.void))));
    p.u.tree(e).flags.checked = true;
    return e;
}

// ---- co_await and co_yield ----

/// Settles `co_await a` or, when `sub` says so, `co_yield a`, whose operand is settled.
pub fn waiting(p: *Parser, x: *const Tree) Error!Tree {
    const u = p.u;
    if (p.catching) return p.failAt(x.loc, "a handler cannot wait", none);
    const r = try begin(p, x.loc);
    const y = u.coroutines.at(r).*;
    if (x.sub == @backingInt(lex.Kind.kw_co_yield)) return wait(p, r, try promised(p, &y, "yield_value", &.{x.a}, x.loc), .body, x.loc);
    const promise = try check.nameOf(p, y.promise, x.loc);
    return wait(p, r, try method(p, promise, "await_transform", &.{x.a}, x.loc) orelse x.a, .body, x.loc);
}

fn wait(p: *Parser, r: u32, operand: u32, stage: Stage, where: u32) Error!Tree {
    const u = p.u;
    const t = &u.types;
    var e = operand;
    if (try check.operator(p, &.{ .op = .co_await, .loc = where }, .kw_co_await, &.{e})) |c| {
        e = try p.make(c);
        u.tree(e).flags.checked = true;
    }
    if (try convert.needClass(p, u.tree(e).ty, where) == null) return p.failAt(where, "this cannot be waited for", none);
    // It lives to the end of the whole expression: the lowering makes it, not a declaration.
    const awaiter = try check.hiddenVariable(p, try t.rref(.basic(.auto)), e, where);
    const o = try check.nameOf(p, awaiter, where);
    const ready = try check.toBool(p, try part(p, o, "await_ready", &.{}, where));
    // The handle: std::coroutine_handle<promise>::from_address(frame)
    const promise = u.decl(u.coroutines.at(r).promise).ty;
    const handle = try inStd(p, "coroutine_handle", &.{.{ .kind = .type, .ty = promise }}, where);
    const from = try memberNamed(p, handle, try u.symbols.intern("from_address"));
    if (from == none or u.decl(from).kind != .function or !u.decl(from).flags.static) return p.failAt(where, "std::coroutine_handle has no 'from_address'", none);
    const h = try p.make(try check.callFunction(p, from, &.{try frameAddress(p, where)}, where));
    u.tree(h).flags.checked = true;
    var suspend_ = try part(p, o, "await_suspend", &.{h}, where);
    var how: Suspends = .always;
    const ty = u.tree(suspend_).ty;
    switch (t.kind(ty)) {
        .void => {},
        .bool => {
            how = .by_bool;
            suspend_ = try check.toBool(p, suspend_);
        },
        else => {
            const c = u.classType(ty) orelse none;
            if (c == none or u.decl(c).from == none or u.decl(c).from != u.decl(handle).from) return p.failAt(where, "'await_suspend' must give void, bool or a std::coroutine_handle", none);
            how = .by_handle;
            suspend_ = try part(p, suspend_, "address", &.{}, where);
        },
    }
    const resume_ = try part(p, o, "await_resume", &.{}, where);
    if (stage == .final and u.options.exceptions) {
        for ([_]u32{ e, ready, suspend_, resume_ }) |k| if (try check.mayThrow(p, k)) return p.failAt(where, "waiting for 'final_suspend' must be noexcept", none);
    }
    const v = u.tree(resume_).*;
    return .{
        .op = .co_await,
        .sub = @backingInt(how),
        .c = @backingInt(stage),
        .b = try u.makeList(&.{ awaiter, ready, suspend_, resume_ }),
        .ty = v.ty,
        .category = v.category,
        .loc = where,
        .flags = .{ .checked = true },
    };
}

/// A call of a function that every awaiter must have.
fn part(p: *Parser, o: u32, name: []const u8, args: []const u32, where: u32) Error!u32 {
    return try method(p, o, name, args, where) orelse p.failAt(where, "this cannot be waited for: it has no '{s}'", try p.u.symbols.intern(name));
}

// ---- the body ----

/// `co_return e;`, where `e` is none, a list or an expression that is not settled yet.
pub fn returning(p: *Parser, e: u32, where: u32) Error!u32 {
    const u = p.u;
    const t = &u.types;
    const r = try begin(p, where);
    const y = u.coroutines.at(r).*;
    if (e != none) try check.settle(p, e);
    const x: Tree = if (e == none) .{ .op = .nothing, .ty = .basic(.void) } else u.tree(e).*;
    if (x.op != .braced and t.kind(x.ty) == .void) {
        return p.make(.{ .op = .co_return, .a = try promised(p, &y, "return_void", &.{}, where), .b = e, .loc = where });
    }
    var v = e;
    if (x.op == .name and t.kind(x.ty) == .record) {
        const d = u.decl(x.a);
        const local = (d.kind == .variable or d.kind == .parameter) and !d.flags.static and t.kind(d.ty) != .lref and !d.ty.is_volatile and u.namespaceAround(d.scope) != d.scope and u.memberOf(x.a) == null;
        if (local) {
            // Moved out, if some `return_value` takes it so.
            const moved = try moving(p, e);
            const c = u.classType(u.decl(y.promise).ty).?;
            const f = try lookup.inClass(u, c, try u.symbols.intern("return_value"), .any);
            defer u.stack.len = f.mark;
            const chosen = try convert.choose(p, .{ .candidates = u.stack.from(f.mark), .args = &.{moved}, .object = try check.nameOf(p, y.promise, where), .where = where });
            if (chosen == .decl) v = moved;
        }
    }
    return p.make(.{ .op = .co_return, .a = try promised(p, &y, "return_value", &.{v}, where), .loc = where });
}

/// The whole of what the coroutine does, from the first time it can stop to the last. `body`: what
/// the program wrote.
pub fn finish(p: *Parser, body: u32) Error!u32 {
    const u = p.u;
    const r = u.funcOf(p.function).co;
    const y = u.coroutines.at(r).*;
    const where = y.loc;
    const c = u.classType(u.decl(y.promise).ty).?;
    const nothing = try lookup.inClass(u, c, try u.symbols.intern("return_void"), .any);
    const has_void = nothing.any(u);
    u.stack.len = nothing.mark;
    const value = try lookup.inClass(u, c, try u.symbols.intern("return_value"), .any);
    const has_value = value.any(u);
    u.stack.len = value.mark;
    if (has_void and has_value) return p.failAt(where, "the promise of the coroutine has both 'return_void' and 'return_value'", none);

    const first = try p.make(try wait(p, r, try promised(p, &y, "initial_suspend", &.{}, where), .initial, where));
    const last = try p.make(try wait(p, r, try promised(p, &y, "final_suspend", &.{}, where), .final, where));
    var list: [3]u32 = .{ try p.make(.{ .op = .expr_stmt, .a = first, .loc = where }), body, none };
    // The end of the body is as `co_return;`.
    if (has_void) list[2] = try p.make(.{ .op = .expr_stmt, .a = try promised(p, &y, "return_void", &.{}, where), .loc = where });
    var inside = try p.make(.{ .op = .compound, .b = try u.makeList(list[0..if (has_void) 3 else 2]), .loc = where });
    if (u.options.exceptions) {
        const unhandled = try p.make(.{ .op = .co_unhandled, .a = try promised(p, &y, "unhandled_exception", &.{}, where), .loc = where });
        const block = try p.make(.{ .op = .compound, .b = try u.makeList(&.{unhandled}), .loc = where });
        const handler = try p.make(.{ .op = .handler, .b = block, .loc = where });
        inside = try p.make(.{ .op = .try_block, .a = inside, .b = try u.makeList(&.{handler}), .loc = where });
    }
    const end = try p.make(.{ .op = .expr_stmt, .a = last, .loc = where });
    return p.make(.{ .op = .compound, .b = try u.makeList(&.{ inside, end }), .loc = where });
}

/// Whether tokens `from` to `to`, which are not read, would make their function a coroutine.
pub fn isNamed(p: *const Parser, from: u32, to: u32) bool {
    for (p.u.tokens[from..to]) |k| switch (k.kind) {
        .kw_co_await, .kw_co_return, .kw_co_yield => return true,
        else => {},
    };
    return false;
}
