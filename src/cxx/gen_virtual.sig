//! @zpm/cxx: what needs the vtable of an object: virtual calls, the way to a virtual base,
//! dynamic_cast and typeid; the vtable pointers that constructors and destructors set; thunks.
//! vtable.sig has the places, tables.sig the data.

const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const lex = @import("lex.sig");
const mangle = @import("mangle.sig");
const vtable = @import("vtable.sig");
const tables = @import("tables.sig");
const lower = @import("lower.sig");
const gen_expr = @import("gen_expr.sig");
const gen_unwind = @import("gen_unwind.sig");
const ms_gen = @import("ms_gen.sig");

const V = opt.ir.V;
const none = base.none;
const Type = types.Type;
const Tree = unit.Tree;
const Lower = lower.Lower;
const Error = lower.Error;
const Ref = lower.Ref;
const Arg = lower.Arg;
const Rep = lower.Rep;
const at = lower.at;

// ---- calls ----

/// The address in word `n` of the vtable of the object at `o`.
pub fn functionAt(l: *Lower, o: V, n: u32) Error!V {
    const t = try l.load(l.ptr, .{ .p = o }, false);
    return l.load(l.ptr, l.wordAt(.{ .p = t }, n), false);
}

/// Whether a call of `f` has to look which function it ends in.
pub fn isOpen(u: *const unit.Unit, f: u32) bool {
    const x = u.funcOf(f);
    return x.virtual and !x.final and !u.classOf(u.memberOf(f).?).final;
}

/// Ends the life of an object by the destructor of the class it really has. `free`: its memory too.
pub fn destroy(l: *Lower, f: u32, o: V, free: bool) Error!void {
    if (l.u.target.msvc()) {
        _ = try ms_gen.destroy(l, f, o, if (free) ms_gen.free_memory else 0);
        return;
    }
    const n = try vtable.slotOf(l.p, f) + @intFromBool(free);
    const to = try functionAt(l, o, n);
    const rep: Rep = if (l.returnsThis(f, if (free) .deleting else .complete)) l.ptrRep() else .none;
    const args = [_]Arg{.{ .x = .{ .v = o }, .t = try l.abiRep(l.ptrRep(), 0) }};
    l.nothrow = try gen_unwind.isQuiet(l, f, .basic(.void));
    try l.convention(l.u.decl(f).ty, true);
    _ = try l.call(.{ .ptr = to }, false, rep, try l.abiRep(rep, 0), &args, false, null);
}

// ---- the way to a base ----

/// The object of class `from` at `r` as a `to`: one of its bases, or a class that has it as one.
pub fn related(l: *Lower, r: Ref, from: u32, to: u32) Error!Ref {
    const u = l.u;
    if (from == to) return r;
    const q = try layout.findBase(u, from, to) orelse return at(r, try lower.baseOffset(u, from, to, l.loc));
    if (q.ambiguous) return l.fail("the class has this base more than once");
    if (q.through == none) return at(r, @intCast(q.offset));
    const v = try virtualBase(l, r, from, q.through);
    return at(v, @intCast(q.offset - layout.virtualBase(u, from, q.through).?));
}

/// Virtual base `v` of the object of class `d` at `r`, which may be a part of a larger one.
pub fn virtualBase(l: *Lower, r: Ref, d: u32, v: u32) Error!Ref {
    if (l.u.target.msvc()) return ms_gen.virtualBase(l, r, d, v);
    const place = try vtable.basePlace(l.p, d, v);
    const o = try l.addr(r);
    const t = try l.load(l.ptr, .{ .p = o }, false);
    return .{ .p = try l.bin(.add, l.ptr, o, try l.load(l.ptr, .{ .p = t, .off = place }, false)) };
}

/// The two classes when a pointer to one becomes one to the other and has to be another address.
pub fn differ(l: *Lower, from: Type, to: Type) Error!?[2]u32 {
    const u = l.u;
    const a = u.classType(from) orelse return null;
    const b = u.classType(to) orelse return null;
    if (a == b or !u.classOf(a).complete or !u.classOf(b).complete) return null;
    if (try layout.findBase(u, a, b)) |q| return if (q.through == none and !q.ambiguous and q.offset == 0) null else .{ a, b };
    if (try layout.findBase(u, b, a)) |q| return if (q.through == none and !q.ambiguous and q.offset == 0) null else .{ a, b };
    return null;
}

/// The same for a pointer; null stays null.
pub fn relatedPointer(l: *Lower, p: V, from: u32, to: u32, never_null: bool) Error!V {
    if (never_null) return l.addr(try related(l, .{ .p = p }, from, to));
    const q = try layout.findBase(l.u, from, to);
    if (q == null or q.?.through == none) {
        const r = try related(l, .{ .p = p }, from, to);
        return l.sel(l.ptr, try l.cmpc(.eq, l.ptr, p, 0), try l.con(l.ptr, 0), try l.addr(r));
    }
    // Nothing can be read from it before it is known not to be null.
    const x = try maybe(l, p);
    try x.give(l, try l.addr(try related(l, .{ .p = p }, from, to)));
    return x.end(l);
}

/// A value made from a pointer that may be null; then it is null as well.
const Maybe = struct {
    slot: u32,
    done: opt.ir.B,

    fn give(x: *const Maybe, l: *Lower, v: V) Error!void {
        try l.store(l.ptr, try l.slotRef(x.slot), v, false);
    }
    fn end(x: *const Maybe, l: *Lower) Error!V {
        try l.enter(x.done);
        return l.load(l.ptr, try l.slotRef(x.slot), false);
    }
};
fn maybe(l: *Lower, p: V) Error!Maybe {
    const slot = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(slot), try l.con(l.ptr, 0), false);
    const yes = try l.newBlock();
    const done = try l.newBlock();
    try l.branch(try l.cmpc(.ne, l.ptr, p, 0), yes, done, 0);
    l.cur = yes;
    return .{ .slot = slot, .done = done };
}

// ---- constructors and destructors ----

/// Whether variant `v` of constructor or destructor `f` is given a VTT: that of a base whose virtual
/// bases are somewhere else in every class.
pub fn takesVtt(l: *Lower, f: u32, v: mangle.Variant) Error!bool {
    if (v != .base or l.u.target.msvc()) return false;
    const u = l.u;
    const role = u.funcOf(f).role;
    if (role != .constructor and role != .destructor) return false;
    const d = u.memberOf(f).?;
    try layout.layOut(u, d);
    return u.classOf(d).nvbases != 0;
}

/// The VTT for the base that `Lower.part` was set for.
pub fn vttFor(l: *Lower) Error!V {
    const off = @as(i64, l.word()) * l.part;
    if (l.vtt_slot != none) return l.binc(.add, l.ptr, try l.load(l.ptr, try l.slotRef(l.vtt_slot), false), off);
    const f = l.g.decl;
    const d = (if (f == none) null else l.u.memberOf(f)) orelse return l.fail("a base with virtual bases cannot be made here");
    return l.addr(at(try l.global(try tables.vttOf(l.m, d)), off));
}

/// Where the VTT of base `sub` at `off` begins in that of class `d`.
pub fn partOf(l: *Lower, d: u32, sub: u32, off: u64) Error!u32 {
    try layout.layOut(l.u, sub);
    if (l.u.classOf(sub).nvbases == 0 or l.u.target.msvc()) return 0;
    const mark = l.m.work.pos;
    defer l.m.work.pos = mark;
    const t = try vtable.vtt(l.p, &l.m.work, d);
    return t.subOf(sub, off) orelse l.fail("the vtables of this class are not supported yet");
}

/// Sets the vtable pointers of the object of class `d` that is made or destroyed.
pub fn setPointers(l: *Lower, d: u32, v: mangle.Variant) Error!void {
    const u = l.u;
    if (u.target.msvc()) return ms_gen.setPointers(l, d);
    const mark = l.m.work.pos;
    defer l.m.work.pos = mark;
    const list = try vtable.pointers(l.p, &l.m.work, d);
    if (list.len == 0) return;
    const odd = "the vtables of this class are not supported yet";
    const is_part = v == .base and u.classOf(d).nvbases != 0;
    const g = try vtable.group(l.p, &l.m.work, d);
    const t: ?vtable.Vtt = if (is_part) try vtable.vtt(l.p, &l.m.work, d) else null;
    const self: Ref = .{ .p = try l.this() };
    for (list.slice()) |x| {
        var value: V = undefined;
        if (is_part and (x.through != none or u.classOf(x.class).nvbases != 0)) {
            const n = t.?.indexOf(x.class, x.at) orelse return l.fail(odd);
            value = try l.load(l.ptr, .{ .p = try l.load(l.ptr, try l.slotRef(l.vtt_slot), false), .off = @as(i64, l.word()) * n }, false);
        } else {
            const point = g.pointOf(x.at) orelse return l.fail(odd);
            value = try l.addr(at(try l.global(try tables.vtableOf(l.m, d)), point));
        }
        // The first is the object's own: with it the way to the others is known.
        const r = if (is_part and x.through != none) at(try virtualBase(l, self, d, x.through), @intCast(x.offset)) else at(self, @intCast(x.at));
        if (l.m.o.tsan) {
            // Writing the pointer again that is there is no race with a call that reads it.
            l.nothrow = true;
            _ = try l.callNamed("__tsan_vptr_update", .none, &.{ .{ .v = try l.addr(r) }, .{ .v = value } }, &.{ l.ptrRep(), l.ptrRep() });
            _ = try l.add(.{ .op = .store, .ty = l.ptr, .a = r.p, .c = value, .imm = r.off, .flags = .{ .constant = true } });
        } else try l.store(l.ptr, r, value, false);
    }
}

// ---- type information ----

pub fn infoOf(l: *Lower, ty: Type) Error!V {
    return l.addr(try l.global(try tables.infoOf(l.m, ty)));
}

/// `typeid(...)`: where the std::type_info is.
pub fn typeId(l: *Lower, x: *const Tree) Error!Ref {
    const u = l.u;
    if (x.b == none) return .{ .p = try infoOf(l, .of(x.a)) };
    var e = x.a;
    while (u.tree(e).op == .paren) e = u.tree(e).a;
    const y = u.tree(e).*;
    const d = u.classType(y.ty);
    // Only of an object with virtual functions the program looks which class it has.
    if (y.category == .prvalue or d == null or !u.classOf(d.?).polymorphic) return .{ .p = try infoOf(l, y.ty) };
    const o = try l.address(e);
    if (u.target.msvc()) return ms_gen.typeId(l, o, d.?, y.op == .unary and y.sub == @backingInt(lex.Kind.star));
    if (y.op == .unary and y.sub == @backingInt(lex.Kind.star)) {
        const bad = try l.newBlock();
        const good = try l.newBlock();
        try l.branch(try l.cmpc(.eq, l.ptr, o, 0), bad, good, 1);
        l.cur = bad;
        try fails(l, "__cxa_bad_typeid");
        try l.enter(good);
    }
    const t = try l.load(l.ptr, .{ .p = o }, false);
    return .{ .p = try l.load(l.ptr, .{ .p = t, .off = -@as(i64, l.word()) }, false) };
}
/// Calls a function of the library that throws.
fn fails(l: *Lower, name: []const u8) Error!void {
    _ = try l.call(.{ .sym = try l.m.library(name) }, false, .none, try l.abiRep(.none, 0), &.{}, true, null);
}

/// The address dynamic_cast gives; for a reference it is not null.
pub fn dynamicCast(l: *Lower, x: *const Tree) Error!V {
    const u = l.u;
    const t = &u.types;
    const by_pointer = x.category == .prvalue;
    const o = if (by_pointer) (try l.expr(x.a)).v else try l.address(x.a);
    const from = if (by_pointer) t.pointee(u.tree(x.a).ty) else u.tree(x.a).ty;
    const to = if (by_pointer) t.pointee(x.ty) else x.ty;
    if (u.target.msvc()) {
        if (!by_pointer) return ms_gen.dynamicCast(l, o, u.classType(from).?, to, true);
        const m = try maybe(l, o);
        try m.give(l, try ms_gen.dynamicCast(l, o, u.classType(from).?, if (t.kind(to) == .void) null else to, false));
        return m.end(l);
    }
    if (!by_pointer) {
        const r = try search(l, o, from, to);
        const bad = try l.newBlock();
        const good = try l.newBlock();
        try l.branch(try l.cmpc(.eq, l.ptr, r, 0), bad, good, 1);
        l.cur = bad;
        try fails(l, "__cxa_bad_cast");
        try l.enter(good);
        return r;
    }
    const m = try maybe(l, o);
    if (t.kind(to) == .void) {
        // The start of the whole object.
        const table = try l.load(l.ptr, .{ .p = o }, false);
        try m.give(l, try l.bin(.add, l.ptr, o, try l.load(l.ptr, .{ .p = table, .off = -2 * @as(i64, l.word()) }, false)));
    } else try m.give(l, try search(l, o, from, to));
    return m.end(l);
}
fn search(l: *Lower, o: V, from: Type, to: Type) Error!V {
    const u = l.u;
    const hint = try l.con(l.ptr, try tables.hintOf(u, u.classType(from).?, u.classType(to).?));
    return (try l.callNamed("__dynamic_cast", l.ptrRep(), &.{ .{ .v = o }, .{ .v = try infoOf(l, from) }, .{ .v = try infoOf(l, to) }, .{ .v = hint } }, &.{ l.ptrRep(), l.ptrRep(), l.ptrRep(), .{ .int = l.ptrDiff() } })).v;
}

// ---- thunks ----

/// In a variadic function that is its own thunk: the object is the one of its class.
pub fn moveThis(l: *Lower) Error!void {
    return l.store(l.ptr, try l.slotRef(l.this_slot), try movedThis(l), false);
}
fn movedThis(l: *Lower) Error!V {
    const g = l.g;
    var o = try l.this();
    if (g.this.fixed != 0) o = try l.binc(.add, l.ptr, o, g.this.fixed);
    if (g.this.vcall != 0) o = try byTable(l, o, g.this.vcall);
    return o;
}
/// The result `x` as the caller of a thunk expects it.
pub fn movedResult(l: *Lower, x: V) Error!V {
    const r = l.g.result orelse return x;
    if (l.u.types.isRef(l.ret_ty)) return moved(l, x, r);
    const y = try maybe(l, x);
    try y.give(l, try moved(l, x, r));
    return y.end(l);
}

/// The whole function `Lower.g`: `this` is moved, the function called, its result moved.
pub fn thunk(l: *Lower) Error!void {
    const u = l.u;
    const g = l.g;
    const d = g.decl;
    try l.parametersOf(d, true);
    const f = try l.m.functionOf(d, g.variant);
    const params = u.paramsOf(d);
    const args = try l.m.work.take(Arg, params.len + 1);
    args[0] = .{ .x = .{ .v = try movedThis(l) }, .t = try l.abiRep(l.ptrRep(), 0) };
    for (params, args[1..]) |p, *a| {
        const r = try l.localRef(p) orelse return error.Unsupported;
        a.* = try gen_expr.passed(l, u.decl(p).ty, r);
    }
    const into: ?Ref = if (l.ret.kind == .pointer) .{ .p = try l.load(l.ptr, try l.slotRef(l.ret_slot), false) } else null;
    try l.convention(u.decl(d).ty, true);
    const x = try l.call(.{ .sym = try l.m.calleeOf(f) }, false, l.result.rep, l.result.t, args, f.noreturn_, into);
    if (g.result == null) return l.returnValue(if (into != null) .none else x);
    if (x != .v) return error.Unsupported;
    return l.returnValue(.{ .v = try movedResult(l, x.v) });
}
/// `o` moved by what its vtable says at `place`.
fn byTable(l: *Lower, o: V, place: i64) Error!V {
    const t = try l.load(l.ptr, .{ .p = o }, false);
    return l.bin(.add, l.ptr, o, try l.load(l.ptr, .{ .p = t, .off = place }, false));
}
fn moved(l: *Lower, p: V, r: vtable.Adjust) Error!V {
    const q = if (r.vcall != 0) try byTable(l, p, r.vcall) else p;
    return if (r.fixed != 0) l.binc(.add, l.ptr, q, r.fixed) else q;
}
