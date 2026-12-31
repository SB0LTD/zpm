//! @zpm/cxx: code that counts objects: ARC, and `__weak` without it. The type of a variable says who
//! keeps the object in it (`Type.own`, objc.ownership).
//!
//! A value of an expression is only lent: whatever holds it, a variable or a temporary, lives until
//! the expression ends. `owned` gives the same value retained for somebody who keeps it, and takes
//! it over where it was just made for the caller. Everything else follows from the two.

const base = @import("base.sig");
const opt = @import("opt");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const exprs = @import("expr.sig");
const objc = @import("objc.sig");
const blocks = @import("blocks.sig");
const lower = @import("lower.sig");
const gen_expr = @import("gen_expr.sig");
const gen_stmt = @import("gen_stmt.sig");
const gen_block = @import("gen_block.sig");
const gen_coroutine = @import("gen_coroutine.sig");

const none = base.none;
const Type = types.Type;
const V = opt.ir.V;
const Tree = unit.Tree;
const Kind = lex.Kind;
const Lower = lower.Lower;
const Error = lower.Error;
const Ref = lower.Ref;
const LVal = lower.LVal;
const Value = lower.Value;

/// Whether ARC counts values of this type.
pub fn isCounted(l: *const Lower, ty: Type) bool {
    return l.u.options.arc and objc.ownership(l.u, ty) != null;
}

// ---- the library ----

fn with(l: *Lower, name: []const u8, v: V) Error!V {
    return (try l.callNamed(name, l.ptrRep(), &.{.{ .v = v }}, &.{l.ptrRep()})).v;
}
fn withBoth(l: *Lower, name: []const u8, a: V, b: V) Error!V {
    return (try l.callNamed(name, l.ptrRep(), &.{ .{ .v = a }, .{ .v = b } }, &.{ l.ptrRep(), l.ptrRep() })).v;
}
fn release(l: *Lower, v: V) Error!void {
    _ = try l.callNamed("objc_release", .none, &.{.{ .v = v }}, &.{l.ptrRep()});
}
/// A block on the stack is copied when somebody keeps it.
fn retain(l: *Lower, v: V, ty: Type) Error!V {
    return with(l, if (blocks.functionOf(l.u, l.u.types.cvOf(ty)) != null) "objc_retainBlock" else "objc_retain", v);
}

// ---- values ----

fn isNull(l: *const Lower, i: u32) bool {
    var e = i;
    while (true) {
        const x = l.u.tree(e);
        switch (x.op) {
            .paren => e = x.a,
            .cast => {
                if (x.value != 0) return false;
                e = x.a;
            },
            .null_ptr => return true,
            .int => return exprs.integerOf(x) == 0,
            else => return false,
        }
    }
}
/// Whether the object that call `x` gives was retained for the caller.
fn isGiven(l: *const Lower, x: *const Tree) bool {
    const u = l.u;
    if (x.value == objc.Mark.given) return true;
    var e = x.a;
    while (u.tree(e).op == .paren) e = u.tree(e).a;
    const c = u.tree(e);
    return c.op == .name and u.decl(c.a).kind == .function and u.funcOf(c.a).returns_retained;
}

/// The object that tree `i` gives, retained.
pub fn owned(l: *Lower, i: u32) Error!V {
    const u = l.u;
    const x = u.tree(i).*;
    if (x.loc != 0) l.loc = x.loc;
    if (isNull(l, i)) return l.con(l.ptr, 0);
    if (x.category != .prvalue) {
        const p = try l.place(i);
        if (objc.isWeak(u, p.ty)) return with(l, "objc_loadWeakRetained", try l.addr(p.ref));
        return retain(l, (try l.get(p)).v, p.ty);
    }
    switch (x.op) {
        .paren => return owned(l, x.a),
        .default_arg => return owned(l, u.decl(x.a).init),
        .binary => if (x.sub == @backingInt(Kind.comma)) {
            try l.discard(x.a);
            return owned(l, x.b);
        },
        .conditional => {
            const yes = try l.newBlock();
            const other = try l.newBlock();
            const end = try l.newBlock();
            const slot = try l.newSlot(8, 8);
            try l.cond(x.a, yes, other);
            l.full.conditional += 1;
            for ([_]u32{ x.b, x.c }, [_]opt.ir.B{ yes, other }) |e, b| {
                l.cur = b;
                if (u.tree(e).op == .throw) try l.discard(e) else try l.store(l.ptr, try l.slotRef(slot), try owned(l, e), false);
                try l.enter(end);
            }
            l.full.conditional -= 1;
            return l.load(l.ptr, try l.slotRef(slot), false);
        },
        .statement_expr => if (x.a != none) {
            const w = try gen_stmt.enter(l, i, &x);
            const v = try owned(l, x.a);
            try gen_stmt.exit(l, &w);
            return v;
        },
        .call => {
            const v = (try gen_expr.call(l, i, &x, null)).v;
            return if (isGiven(l, &x)) v else with(l, "objc_retainAutoreleasedReturnValue", v);
        },
        .cast => {
            if (x.value == objc.Mark.given) return (try l.expr(x.a)).v;
            if (x.value == 0 and objc.isObject(u, u.tree(x.a).ty)) return owned(l, x.a);
        },
        else => {},
    }
    return retain(l, (try l.expr(i)).v, x.ty);
}

/// `v`, which was retained, lives until the expression ends.
fn temporary(l: *Lower, v: V) Error!Value {
    const slot = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(slot), v, false);
    try l.later(slot, try objc.idType(l.u), false);
    return .{ .v = v };
}
/// The same for the object that tree `i` gives.
pub fn kept(l: *Lower, i: u32) Error!Value {
    return temporary(l, try owned(l, i));
}
/// Casts that only this file knows: those with a mark, and a block that becomes an `id`, which is
/// copied. Null: any other.
pub fn cast(l: *Lower, i: u32, x: *const Tree) Error!?Value {
    const u = l.u;
    if (!u.options.arc) return null;
    if (x.value == objc.Mark.given) return try kept(l, i);
    if (x.value == objc.Mark.take) return .{ .v = try owned(l, x.a) };
    if (x.value == objc.Mark.write_back) return l.no(i, "the address of this variable is only given to a function: the types say different owners");
    if (blocks.functionOf(u, u.tree(x.a).ty) == null or objc.pointee(u, x.ty) == null or isNull(l, i)) return null;
    return try kept(l, i);
}
/// Call `i`, whose result nobody wants.
pub fn unused(l: *Lower, i: u32, x: *const Tree) Error!void {
    if (isGiven(l, x)) _ = try kept(l, i) else _ = try gen_expr.call(l, i, x, null);
}

pub fn loadWeak(l: *Lower, x: LVal) Error!Value {
    const p = try l.addr(x.ref);
    if (!l.u.options.arc) return .{ .v = try with(l, "objc_loadWeak", p) };
    return temporary(l, try with(l, "objc_loadWeakRetained", p));
}

// ---- variables ----

/// `x.a = x.b` for variables that `o` says the owner of.
pub fn assign(l: *Lower, x: *const Tree, o: types.Own) Error!LVal {
    if (isSelf(l, x.a)) return l.no(x.a, "with ARC only a method whose name begins with 'init' can assign 'self'");
    switch (o) {
        .strong => {
            const v = try owned(l, x.b);
            const p = try l.place(x.a);
            const old = try l.load(l.ptr, p.ref, p.ty.is_volatile);
            try l.store(l.ptr, p.ref, v, p.ty.is_volatile);
            try release(l, old);
            return p;
        },
        .weak => {
            const v = (try l.expr(x.b)).v;
            const p = try l.place(x.a);
            _ = try withBoth(l, "objc_storeWeak", try l.addr(p.ref), v);
            return p;
        },
        .autoreleasing => {
            const v = try with(l, "objc_autorelease", try owned(l, x.b));
            const p = try l.place(x.a);
            try l.store(l.ptr, p.ref, v, p.ty.is_volatile);
            return p;
        },
        .unsafe => {
            const v = (try l.expr(x.b)).v;
            const p = try l.place(x.a);
            try l.store(l.ptr, p.ref, v, p.ty.is_volatile);
            return p;
        },
    }
}
/// Whether tree `i` names the object of a method that has not taken it over.
fn isSelf(l: *const Lower, i: u32) bool {
    const u = l.u;
    var e = i;
    while (u.tree(e).op == .paren) e = u.tree(e).a;
    const x = u.tree(e);
    const d = l.g.decl;
    if (!u.options.arc or x.op != .name or l.g.what != .function or d == none) return false;
    const m = u.funcOf(d).method;
    return m != none and x.a == u.paramsOf(d)[0] and !objc.takesSelf(u, u.objc.methods.at(m));
}

/// Gives what is at `p` its first value.
pub fn initialize(l: *Lower, e: u32, p: LVal, o: types.Own) Error!void {
    const v = switch (o) {
        .strong => try owned(l, e),
        .autoreleasing => try with(l, "objc_autorelease", try owned(l, e)),
        .weak => if (isNull(l, e)) try l.con(l.ptr, 0) else {
            const v = (try l.expr(e)).v;
            _ = try withBoth(l, "objc_initWeak", try l.addr(p.ref), v);
            return;
        },
        .unsafe => (try l.expr(e)).v,
    };
    return l.store(l.ptr, p.ref, v, false);
}
/// The first value of the `__block` variable `d`, which holds nothing yet. A block in `e` may have
/// taken it to another place.
pub fn begin(l: *Lower, e: u32, d: u32) Error!void {
    const o = objc.ownership(l.u, l.u.decl(d).ty).?;
    const v = switch (o) {
        .strong => try owned(l, e),
        .autoreleasing => try with(l, "objc_autorelease", try owned(l, e)),
        .weak, .unsafe => (try l.expr(e)).v,
    };
    const p = try gen_block.placeOf(l, d, none);
    if (o == .weak) {
        _ = try withBoth(l, "objc_storeWeak", try l.addr(p.ref), v);
    } else try l.store(l.ptr, p.ref, v, false);
}
/// The same with a value that is lent.
pub fn hold(l: *Lower, r: Ref, ty: Type, v: V) Error!void {
    switch (objc.ownership(l.u, ty) orelse .unsafe) {
        // Somebody's parameter is not copied, even if it is a block on the stack.
        .strong => return l.store(l.ptr, r, try with(l, "objc_retain", v), false),
        .weak => _ = try withBoth(l, "objc_initWeak", try l.addr(r), v),
        .autoreleasing, .unsafe => return l.store(l.ptr, r, v, false),
    }
}
/// The variable of type `ty` at `r` ends.
pub fn ended(l: *Lower, r: Ref, ty: Type) Error!void {
    if (!objc.isWeak(l.u, ty)) return release(l, try l.load(l.ptr, r, false));
    _ = try l.callNamed("objc_destroyWeak", .none, &.{.{ .v = try l.addr(r) }}, &.{l.ptrRep()});
}
/// A member of an object that is copied, moved or assigned.
pub fn copy(l: *Lower, assigns: bool, moves: bool, to: LVal, from: LVal) Error!void {
    if (objc.isWeak(l.u, to.ty)) {
        const a = try l.addr(to.ref);
        const b = try l.addr(from.ref);
        if (!assigns) {
            _ = try l.callNamed(if (moves) "objc_moveWeak" else "objc_copyWeak", .none, &.{ .{ .v = a }, .{ .v = b } }, &.{ l.ptrRep(), l.ptrRep() });
            return;
        }
        const v = if (l.u.options.arc) try with(l, "objc_loadWeakRetained", b) else try with(l, "objc_loadWeak", b);
        _ = try withBoth(l, "objc_storeWeak", a, v);
        if (l.u.options.arc) try release(l, v);
        return;
    }
    var v = try l.load(l.ptr, from.ref, false);
    if (moves and !from.ty.is_const) try l.store(l.ptr, from.ref, try l.con(l.ptr, 0), false) else v = try retain(l, v, to.ty);
    const old = if (assigns) try l.load(l.ptr, to.ref, false) else none;
    try l.store(l.ptr, to.ref, v, false);
    if (assigns) try release(l, old);
}

// ---- functions ----

/// The parameters of function `d` are variables of its own.
pub fn parameters(l: *Lower, d: u32) Error!void {
    const u = l.u;
    const m = u.funcOf(d).method;
    if (m != none and u.objc.methods.at(m).destroys) {
        // `.cxx_destruct`
        const class = u.objc.methods.at(m).owner;
        const self: Ref = .{ .p = try l.load(l.ptr, (try l.localRef(u.paramsOf(d)[0])).?, false) };
        var i = u.classOf(class).nfields;
        while (i != 0) {
            i -= 1;
            const f = u.fieldsOf(class)[i];
            if (objc.isManaged(u, u.decl(f).ty)) try l.destroy((try l.field(self, f)).ref, u.decl(f).ty);
        }
        return;
    }
    if (!u.options.arc) return;
    for (0..u.paramsOf(d).len) |i| {
        const p = u.paramsOf(d)[i];
        const ty = u.decl(p).ty;
        if (u.types.kind(ty) != .pointer or !objc.isManaged(u, ty)) continue;
        const self = m != none and i == 0;
        if (self and !objc.takesSelf(u, u.objc.methods.at(m))) continue;
        const k = l.m.locals.get(p) orelse continue;
        const v = try l.load(l.ptr, (try l.localRef(p)).?, false);
        const slot = switch (l.m.local_list.at(k).where) {
            .slot => |s| s,
            else => try l.newSlot(8, 8),
        };
        try l.setLocal(p, .{ .slot = slot });
        // Whoever called `init` gave the object away.
        if (self) try l.store(l.ptr, try l.slotRef(slot), v, false) else try hold(l, try l.slotRef(slot), ty, v);
        _ = try l.m.cleanups.add(.{ .slot = slot, .ty = ty, .decl = p, .scope = gen_coroutine.everywhere });
    }
}
/// The object `v`, retained, as the function gives it back.
pub fn result(l: *Lower, v: V) Error!V {
    const u = l.u;
    const d = l.g.decl;
    if (l.g.what == .function and d != none) {
        const m = u.funcOf(d).method;
        if (if (m != none) objc.gives(u, u.objc.methods.at(m)) else u.funcOf(d).returns_retained) return v;
    }
    return with(l, "objc_autoreleaseReturnValue", v);
}

// ---- addresses for results ----

/// `f(&error)`: the function leaves an object that nobody has to release in `slot`; behind the call it
/// goes to the variable at `p`.
pub const Back = struct { p: V, slot: u32, of: Type, known: bool };

/// The cast in argument `i` that makes such an address, or null.
pub fn lends(l: *const Lower, i: u32) ?u32 {
    if (!l.u.options.arc) return null;
    var e = i;
    while (l.u.tree(e).op == .paren) e = l.u.tree(e).a;
    const x = l.u.tree(e);
    return if (x.op == .cast and x.value == objc.Mark.write_back) e else null;
}
pub fn lend(l: *Lower, i: u32) Error!V {
    const u = l.u;
    const x = u.tree(i).*;
    if (l.nbacks == l.backs.len) return l.no(i, "too many addresses of variables for results in one call");
    var e = x.a;
    while (u.tree(e).op == .paren) e = u.tree(e).a;
    const of = u.types.pointee(u.tree(x.a).ty);
    // Another pointer may be null, and then the function sees that.
    const known = u.tree(e).op == .unary and u.tree(e).sub == @backingInt(Kind.amp);
    const p = (try l.expr(x.a)).v;
    const slot = try l.newSlot(8, 8);
    const b: Back = .{ .p = p, .slot = slot, .of = of, .known = known };
    if (known) {
        try fill(l, &b);
        l.backs[l.nbacks] = b;
        l.nbacks += 1;
        return l.addr(try l.slotRef(slot));
    }
    const to = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(to), try l.con(l.ptr, 0), false);
    const yes = try l.newBlock();
    const go = try l.newBlock();
    try l.branch(try l.cmpc(.ne, l.ptr, p, 0), yes, go, 0);
    l.cur = yes;
    l.full.conditional += 1;
    try fill(l, &b);
    l.full.conditional -= 1;
    try l.store(l.ptr, try l.slotRef(to), try l.addr(try l.slotRef(slot)), false);
    try l.enter(go);
    l.backs[l.nbacks] = b;
    l.nbacks += 1;
    return l.load(l.ptr, try l.slotRef(to), false);
}
fn fill(l: *Lower, b: *const Back) Error!void {
    const v = (try l.get(.{ .ref = .{ .p = b.p }, .ty = b.of })).v;
    return l.store(l.ptr, try l.slotRef(b.slot), v, false);
}
/// Behind the call: those from `mark` on.
pub fn writeBack(l: *Lower, mark: u32) Error!void {
    for (l.backs[mark..l.nbacks]) |*b| {
        const go = try l.newBlock();
        if (!b.known) {
            const yes = try l.newBlock();
            try l.branch(try l.cmpc(.ne, l.ptr, b.p, 0), yes, go, 0);
            l.cur = yes;
        }
        const v = try l.load(l.ptr, try l.slotRef(b.slot), false);
        const to: Ref = .{ .p = b.p };
        if (objc.isWeak(l.u, b.of)) {
            _ = try withBoth(l, "objc_storeWeak", b.p, v);
        } else {
            _ = try with(l, "objc_retain", v);
            const old = try l.load(l.ptr, to, false);
            try l.store(l.ptr, to, v, false);
            try release(l, old);
        }
        try l.enter(go);
    }
    l.nbacks = mark;
}
