//! @zpm/cxx: what is different in the code of functions for Visual C++: `this` of virtual functions,
//! constructors and destructors and what they are told besides, the way to a virtual base, the tables
//! an object leads to, thunks, dynamic_cast and typeid, static variables of functions, variables of
//! threads.
//!
//! A constructor of a class with virtual bases is one function: a number behind its other arguments
//! says whether the object is a whole one, and then it makes the virtual bases. A destructor `??1`
//! leaves them; `??_D` destroys everything, and `??_E`, which is in the table of virtual functions, can
//! give the memory back too, or do so for an array:
//!
//!     1   free the memory
//!     2   it is an array, with the number of its elements in front
//!     4   with the global operator delete
//!
//! ms_vtable.sig knows the tables, ms_tables.sig writes them.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const mangle = @import("mangle.sig");
const dealloc = @import("dealloc.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");
const gen_expr = @import("gen_expr.sig");
const gen_object = @import("gen_object.sig");
const gen_unwind = @import("gen_unwind.sig");
const gen_coroutine = @import("gen_coroutine.sig");
const variadic = @import("variadic.sig");
const ms_layout = @import("ms_layout.sig");
const ms_vtable = @import("ms_vtable.sig");
const ms_member = @import("ms_member.sig");
const ms_tables = @import("ms_tables.sig");

const ir = opt.ir;
const cabi = opt.cabi;
const V = ir.V;
const B = ir.B;
const Loc = ir.Loc;
const none = base.none;
const Type = types.Type;
const Lower = lower.Lower;
const Error = lower.Error;
const Ref = lower.Ref;
const Arg = lower.Arg;
const Value = lower.Value;
const Global = module.Global;
const at = lower.at;
const i32_rep = lower.i32_rep;

pub const free_memory = 1;
pub const whole_array = 2;
pub const global_delete = 4;

fn word32(l: *Lower, v: V) Error!V {
    return if (l.ptr == .i32) v else l.conv(.sext, l.ptr, .i32, v);
}

// ---- what a function is given ----

/// Whether it takes a number besides its parameters.
fn takesOrder(l: *Lower, d: u32, v: mangle.Variant) Error!bool {
    const u = l.u;
    const role = u.funcOf(d).role;
    if (role == .destructor) return v == .vector_deleting;
    if (role != .constructor) return false;
    const class = u.memberOf(d).?;
    try layout.layOut(u, class);
    return u.classOf(class).nvbases != 0;
}

/// Behind `this`, which has been taken from the arguments.
pub fn enter(l: *Lower, s: *cabi.State, d: u32, is_variadic: bool) Error!void {
    const u = l.u;
    if (u.funcOf(d).virtual and !(u.funcOf(d).role == .destructor and l.g.variant == .complete)) {
        const off = try ms_vtable.thisOffset(u, d, l.loc);
        if (off != 0) {
            const slot = try l.slotRef(l.this_slot);
            try l.store(l.ptr, slot, try l.binc(.add, l.ptr, try l.load(l.ptr, slot, false), -off), false);
        }
    }
    if (is_variadic and try takesOrder(l, d, l.g.variant)) try takeOrder(l, s);
}
/// Behind all parameters.
pub fn enterLast(l: *Lower, s: *cabi.State, d: u32) Error!void {
    if (l.order_slot == none and try takesOrder(l, d, l.g.variant)) try takeOrder(l, s);
}
fn takeOrder(l: *Lower, s: *cabi.State) Error!void {
    const pass = s.arg(try l.abiRep(i32_rep, 0), true);
    l.order_slot = try l.newSlot(4, 4);
    const v = if (pass.kind == .stack) blk: {
        const off = variadic.stackArguments(l, s.variadic) + @as(i64, @as(Loc, @bitCast(pass.parts[0].loc)).n);
        break :blk try l.load(.i32, .{ .p = try l.incoming(), .off = off }, false);
    } else try l.add(.{ .op = .param, .ty = .i32, .aux = Lower.placeOf(s, pass.parts[0].loc) });
    try l.store(.i32, try l.slotRef(l.order_slot), v, false);
}
fn order(l: *Lower) Error!V {
    return l.load(.i32, try l.slotRef(l.order_slot), false);
}
fn number(l: *Lower, v: V) Error!Arg {
    return .{ .x = .{ .v = v }, .t = try l.abiRep(i32_rep, 0) };
}

/// Objects given by value belong to the function called: it destroys them at its end.
pub fn ownParameters(l: *Lower, d: u32) Error!void {
    const u = l.u;
    for (u.paramsOf(d)) |x| {
        const ty = u.decl(x).ty;
        if (u.types.isRef(ty) or !lower.needsDestroying(u, ty)) continue;
        const r = try l.localRef(x) orelse return error.Unsupported;
        _ = try l.m.cleanups.add(.{ .p = r.p, .off = r.off, .ty = ty.bare(), .scope = gen_coroutine.everywhere });
    }
}

// ---- the way to a base ----

/// Virtual base `v` of the object of class `d` at `r`, which may be a part of a larger one.
pub fn virtualBase(l: *Lower, r: Ref, d: u32, v: u32) Error!Ref {
    const u = l.u;
    const entry = try ms_vtable.entryOf(u, d, v, l.loc);
    const p = try l.addr(at(r, ms_layout.vbptrOffset(u, d)));
    const t = try l.load(l.ptr, .{ .p = p }, false);
    return .{ .p = try l.bin(.add, l.ptr, p, try word32(l, try l.load(.i32, .{ .p = t, .off = 4 * @as(i64, entry) }, false))) };
}

/// The object at `o` as virtual function `f`, of its class, wants to be given it.
pub fn selfFor(l: *Lower, f: u32, o: V) Error!V {
    const u = l.u;
    if (!u.funcOf(f).virtual) return o;
    const x = try ms_vtable.placeOf(u, f, l.loc);
    var r: Ref = .{ .p = o };
    if (x.through != none) r = try virtualBase(l, r, u.memberOf(f).?, x.through);
    return l.addr(if (u.funcOf(f).role == .destructor) r else at(r, x.offset));
}
/// The same, and the address of the function that the object's own class has for it.
pub fn functionAt(l: *Lower, f: u32, o: V) Error![2]V {
    const x = try ms_vtable.placeOf(l.u, f, l.loc);
    const self = try selfFor(l, f, o);
    const p = if (l.u.funcOf(f).role == .destructor) try l.binc(.add, l.ptr, self, x.offset) else self;
    const t = try l.load(l.ptr, .{ .p = p }, false);
    return .{ self, try l.load(l.ptr, l.wordAt(.{ .p = t }, x.index), false) };
}

// ---- constructors and destructors ----

/// Calls constructor or destructor `g`, which is variant `v` of `f`. `v`: of a constructor `.base` for a
/// part of an object, `.plain` for what the function around was told.
pub fn callMember(l: *Lower, g: *Global, f: u32, v: mangle.Variant, this_: V, rest: []const Arg) Error!void {
    const u = l.u;
    const role = u.funcOf(f).role;
    const fty = u.decl(f).ty;
    const is_variadic = u.types.node(fty).flags.variadic;
    const ordered = try takesOrder(l, f, g.variant);
    const args = try l.m.work.take(Arg, rest.len + 2);
    args[0] = .{ .x = .{ .v = if (role == .destructor and g.variant == .base) try selfFor(l, f, this_) else this_ }, .t = try l.abiRep(l.ptrRep(), 0) };
    const first: usize = if (ordered and is_variadic) 2 else 1;
    @memcpy(args[first..][0..rest.len], rest);
    if (ordered) args[if (is_variadic) 1 else rest.len + 1] = try number(l, switch (v) {
        .base => try l.con(.i32, 0),
        .plain => if (l.order_slot != none) try order(l) else try l.con(.i32, 1),
        else => try l.con(.i32, 1),
    });
    const rep: lower.Rep = if (l.returnsThis(f, g.variant)) l.ptrRep() else .none;
    l.nothrow = try gen_unwind.isQuiet(l, f, .basic(.void));
    try l.convention(fty, true);
    _ = try l.call(.{ .sym = try l.m.calleeOf(g) }, is_variadic, rep, try l.abiRep(rep, 0), args[0 .. rest.len + 1 + @intFromBool(ordered)], g.noreturn_, null);
}

/// Has the destructor that the object's own class has do `what`. Gives the address of the memory.
pub fn destroy(l: *Lower, f: u32, o: V, what: u32) Error!V {
    const x = try functionAt(l, f, o);
    const args = [_]Arg{ .{ .x = .{ .v = x[0] }, .t = try l.abiRep(l.ptrRep(), 0) }, try number(l, try l.con(.i32, what)) };
    l.nothrow = try gen_unwind.isQuiet(l, f, .basic(.void));
    try l.convention(l.u.decl(f).ty, true);
    return (try l.call(.{ .ptr = x[1] }, false, l.ptrRep(), try l.abiRep(l.ptrRep(), 0), &args, false, null)).v;
}

/// The whole function `??_E`.
pub fn deleting(l: *Lower, d: u32) Error!void {
    const u = l.u;
    const class = u.memberOf(d).?;
    const ty = u.decl(class).ty;
    const z = try l.measure(ty);
    const p = try l.this();
    const what = try order(l);
    const array = try l.newBlock();
    const one = try l.newBlock();
    try l.branch(try has(l, what, whole_array), array, one, 1);

    l.cur = array;
    const cookie = try gen_object.cookieSize(l, ty);
    const n = try l.load(l.ptr, .{ .p = p, .off = -@as(i64, @intCast(@max(cookie, l.word()))) }, false);
    const all = try gen_expr.times(l, n, z.size);
    const raw = try l.binc(.add, l.ptr, p, -@as(i64, @intCast(cookie)));
    try gen_object.destroyRange(l, p, try l.bin(.add, l.ptr, p, all), ty.bare());
    // A class may have an operator delete[] that nobody can call: then it is never asked for.
    const list = try dealloc.usual(u, class, true, z.alignment, false);
    try freeIf(l, what, list, raw, try l.binc(.add, l.ptr, all, @intCast(cookie)), true, z.alignment);
    try l.returnValue(.{ .v = raw });

    l.cur = one;
    const form = try dealloc.usual(u, class, false, z.alignment, false) orelse return l.fail("no operator delete of this class fits its objects");
    const bytes = try l.con(l.ptr, @intCast(z.size));
    if (form.destroying) {
        const yes = try l.newBlock();
        const no = try l.newBlock();
        try l.branch(try has(l, what, free_memory), yes, no, 0);
        l.cur = yes;
        try gen_object.release(l, form, try gen_object.ofOperator(l, form.f, p, class), bytes, false, z.alignment);
        try l.returnValue(.{ .v = p });
        l.cur = no;
        try l.callMember(d, .complete, p, &.{});
        return l.returnValue(.{ .v = p });
    }
    try l.callMember(d, .complete, p, &.{});
    try freeIf(l, what, form, p, bytes, false, z.alignment);
    return l.returnValue(.{ .v = p });
}
fn has(l: *Lower, what: V, bit: i64) Error!V {
    return l.cmpc(.ne, .i32, try l.binc(.@"and", .i32, what, bit), 0);
}
fn freeIf(l: *Lower, what: V, form_: ?dealloc.Form, p: V, bytes: V, array: bool, alignment: u32) Error!void {
    const yes = try l.newBlock();
    const end = try l.newBlock();
    try l.branch(try has(l, what, free_memory), yes, end, 0);
    l.cur = yes;
    const form = form_ orelse {
        try l.stop(.trap);
        l.cur = end;
        return;
    };
    if (form.f != none and l.u.memberOf(form.f) != null) {
        const outside = try l.newBlock();
        const own = try l.newBlock();
        try l.branch(try has(l, what, global_delete), outside, own, 1);
        l.cur = outside;
        try gen_object.release(l, .{}, p, bytes, array, alignment);
        try l.enter(end);
        l.cur = own;
    }
    try gen_object.release(l, form, p, bytes, array, alignment);
    try l.enter(end);
}

/// The virtual bases of an object, which its constructor makes when the object is a whole one.
pub const Virtuals = struct {
    open: bool = false,
    rest: B = none,

    /// In front of all bases; nothing for a constructor that calls another one (`delegates`).
    pub fn begin(l: *Lower, d: u32, delegates: bool) Error!Virtuals {
        if (!l.u.target.msvc() or delegates or l.u.classOf(d).nvbases == 0) return .{};
        const yes = try l.newBlock();
        const rest = try l.newBlock();
        try l.branch(try l.cmpc(.ne, .i32, try order(l), 0), yes, rest, 0);
        l.cur = yes;
        try setPlaces(l, d);
        return .{ .open = true, .rest = rest };
    }
    pub fn end(x: *Virtuals, l: *Lower) Error!void {
        if (!x.open) return;
        x.open = false;
        try l.enter(x.rest);
    }
};
/// Sets the pointers to the tables of virtual bases in the whole object of class `d`.
fn setPlaces(l: *Lower, d: u32) Error!void {
    const u = l.u;
    const mark = l.m.work.pos;
    defer l.m.work.pos = mark;
    const self: Ref = .{ .p = try l.this() };
    for (try ms_vtable.pointers(u, &l.m.work, d, .vbtable), 0..) |*p, i| {
        const g = try ms_tables.tableOf(l.m, d, .vbtable, @intCast(i), p.path);
        try l.store(l.ptr, at(self, @as(i64, @intCast(p.at)) + ms_layout.vbptrOffset(u, p.own)), try l.addr(try l.global(g)), false);
    }
}
/// Sets the pointers to the tables of virtual functions of the object of class `d` that is made or
/// destroyed, and how far its virtual bases are from where the class has them.
pub fn setPointers(l: *Lower, d: u32) Error!void {
    const u = l.u;
    try layout.layOut(u, d);
    const c = u.classOf(d).*;
    const mark = l.m.work.pos;
    defer l.m.work.pos = mark;
    const self: Ref = .{ .p = try l.this() };
    if (!c.novtable) for (try ms_vtable.pointers(u, &l.m.work, d, .vftable), 0..) |*p, i| {
        const g = try ms_tables.tableOf(l.m, d, .vftable, @intCast(i), p.path);
        const from = if (p.through == none) self else try virtualBase(l, self, d, p.through);
        try l.store(l.ptr, at(from, @intCast(p.offset)), try l.addr(try l.global(g)), false);
    };
    for (0..c.nvbases) |i| {
        if ((c.vtordisps >> @intCast(i)) & 1 == 0) continue;
        const v = u.extra.items[c.vbases + 3 * i];
        const p = try l.addr(try virtualBase(l, self, d, v));
        const far = try l.bin(.sub, l.ptr, p, self.p);
        const off = try l.binc(.sub, .i32, if (l.ptr == .i32) far else try l.conv(.trunc, .i32, l.ptr, far), @intCast(layout.virtualBase(u, d, v).?));
        try l.store(.i32, .{ .p = p, .off = -4 }, off, false);
    }
}

// ---- type information ----

/// The object of class `d` at `o` from where it has a pointer to virtual functions, and how far that
/// is.
fn towardsTable(l: *Lower, o: V, d: u32) Error![2]V {
    const u = l.u;
    try layout.layOut(u, d);
    const c = u.classOf(d).*;
    if (!ms_layout.hasExtendable(&c)) for (0..c.nvbases) |i| {
        const v = u.extra.items[c.vbases + 3 * i];
        if (!ms_layout.hasExtendable(u.classOf(v))) continue;
        const p = try l.addr(try virtualBase(l, .{ .p = o }, d, v));
        const far = try l.bin(.sub, l.ptr, p, o);
        return .{ p, if (l.ptr == .i32) far else try l.conv(.trunc, .i32, l.ptr, far) };
    };
    return .{ o, try l.con(.i32, 0) };
}

/// The std::type_info of the object of class `d` at `o`. The library throws when `o` is null.
pub fn typeId(l: *Lower, o: V, d: u32, may_be_null: bool) Error!Ref {
    var p = o;
    if (may_be_null and !ms_layout.hasExtendable(l.u.classOf(d))) {
        // Nothing can be read from it before that is known.
        const slot = try l.newSlot(8, 8);
        try l.store(l.ptr, try l.slotRef(slot), o, false);
        const some = try l.newBlock();
        const end = try l.newBlock();
        try l.branch(try l.cmpc(.ne, l.ptr, o, 0), some, end, 2);
        l.cur = some;
        try l.store(l.ptr, try l.slotRef(slot), (try towardsTable(l, o, d))[0], false);
        try l.enter(end);
        p = try l.load(l.ptr, try l.slotRef(slot), false);
    } else p = (try towardsTable(l, o, d))[0];
    return .{ .p = (try l.callNamed("__RTtypeid", l.ptrRep(), &.{.{ .v = p }}, &.{l.ptrRep()})).v };
}

/// `o`, which is not null, as a `to` (null: the whole object). The library throws when `by_reference` and it is none.
pub fn dynamicCast(l: *Lower, o: V, from: u32, to: ?Type, by_reference: bool) Error!V {
    const x = try towardsTable(l, o, from);
    const p = l.ptrRep();
    if (to == null) return (try l.callNamed("__RTCastToVoid", p, &.{.{ .v = x[0] }}, &.{p})).v;
    const a = try l.addr(try l.global(try ms_tables.descriptorOf(l.m, l.u.decl(from).ty)));
    const b = try l.addr(try l.global(try ms_tables.descriptorOf(l.m, to.?)));
    return (try l.callNamed("__RTDynamicCast", p, &.{ .{ .v = x[0] }, .{ .v = x[1] }, .{ .v = a }, .{ .v = b }, .{ .v = try l.con(.i32, @intFromBool(by_reference)) } }, &.{ p, i32_rep, p, p, i32_rep })).v;
}

// ---- thunks ----

/// The whole function `Lower.g`: `this` is moved, the function called, its result moved.
pub fn thunk(l: *Lower) Error!void {
    const u = l.u;
    const g = l.g;
    const d = g.decl;
    const s = l.m.ms_slots.at(g.n).*;
    const fty = u.decl(d).ty;
    const jumps = l.m.arch == .x86 and (u.types.node(fty).flags.variadic or try ms_member.anyInPlace(l, u.paramsOf(d)));
    if (u.types.node(fty).flags.variadic and !jumps) return l.fail("a virtual function with '...' that is called for a base at another place is not supported yet");
    try l.parametersOf(d, true);
    const params = u.paramsOf(d);
    const ordered = l.order_slot != none;
    const args = try l.m.work.take(Arg, params.len + 1 + @intFromBool(ordered));
    var o = try l.this();
    if (s.this.vtordisp != 0) {
        o = try l.bin(.sub, l.ptr, o, try word32(l, try l.load(.i32, .{ .p = o, .off = s.this.vtordisp }, false)));
        if (s.this.vbptr != 0) o = try viaTable(l, try l.binc(.sub, l.ptr, o, s.this.vbptr), s.this.entry);
    }
    if (s.this.fixed != 0) o = try l.binc(.add, l.ptr, o, s.this.fixed);
    if (jumps) {
        if (!s.result.isNothing()) return l.fail("a virtual function that is given objects by value and gives back a pointer to another class than the one it overrides is not supported yet on 32-bit Windows");
        return ms_member.jumpTo(l, try l.m.functionOf(d, g.variant), o);
    }
    args[0] = .{ .x = .{ .v = o }, .t = try l.abiRep(l.ptrRep(), 0) };
    for (params, args[1..][0..params.len]) |p, *a| {
        const r = try l.localRef(p) orelse return error.Unsupported;
        a.* = try gen_expr.passed(l, u.decl(p).ty, r);
    }
    if (ordered) args[params.len + 1] = try number(l, try order(l));
    const into: ?Ref = if (l.ret.kind == .pointer) .{ .p = try l.load(l.ptr, try l.slotRef(l.ret_slot), false) } else null;
    const f = try l.m.functionOf(d, g.variant);
    try l.convention(fty, true);
    const x = try ms_member.call(l, .{ .sym = try l.m.calleeOf(f) }, false, &l.result, args, f.noreturn_, into);
    if (s.result.isNothing()) return l.returnValue(if (into != null) .none else x);
    if (x != .v) return error.Unsupported;
    if (u.types.isRef(l.ret_ty)) return l.returnValue(.{ .v = try moved(l, x.v, &s.result) });
    const slot = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(slot), x.v, false);
    const some = try l.newBlock();
    const end = try l.newBlock();
    try l.branch(try l.cmpc(.ne, l.ptr, x.v, 0), some, end, 0);
    l.cur = some;
    try l.store(l.ptr, try l.slotRef(slot), try moved(l, x.v, &s.result), false);
    try l.enter(end);
    return l.returnValue(.{ .v = try l.load(l.ptr, try l.slotRef(slot), false) });
}
/// `p`, where a pointer to a vbtable is, moved by what the table says `off` bytes from its start.
fn viaTable(l: *Lower, p: V, off: i64) Error!V {
    const t = try l.load(l.ptr, .{ .p = p }, false);
    return l.bin(.add, l.ptr, p, try word32(l, try l.load(.i32, .{ .p = t, .off = off }, false)));
}
fn moved(l: *Lower, p: V, m: *const ms_vtable.Move) Error!V {
    const q = if (m.entry != 0) try viaTable(l, try l.binc(.add, l.ptr, p, m.vbptr), 4 * @as(i64, m.entry)) else p;
    return if (m.fixed != 0) l.binc(.add, l.ptr, q, m.fixed) else q;
}

// ---- static variables ----

/// A static variable of a function begins when its declaration is reached for the first time: `guard`
/// is -1 while a thread makes it, and later the number of the last one that was made by then. A
/// thread has seen all up to `_Init_thread_epoch`, which is its own.
pub fn localStatic(l: *Lower, d: u32, guard: Ref) Error!void {
    const slow = try l.newBlock();
    const mine = try l.newBlock();
    const end = try l.newBlock();
    const epoch: Ref = .{ .p = try l.threadAddress(try l.m.linkName("_Init_thread_epoch"), false, null) };
    const state = try l.add(.{ .op = .load, .ty = .i32, .a = try l.addr(guard), .flags = .{ .@"volatile" = true, .ordered = true } });
    _ = try l.add(.{ .op = .fence });
    try l.branch(try l.cmp(.sgt, .i32, state, try l.load(.i32, epoch, false)), slow, end, 1);
    l.cur = slow;
    const p: Value = .{ .v = try l.addr(guard) };
    _ = try l.callNamed("_Init_thread_header", .none, &.{p}, &.{l.ptrRep()});
    try l.branch(try l.cmpc(.eq, .i32, try l.load(.i32, guard, true), -1), mine, end, 2);
    l.cur = mine;
    const mark = l.m.cleanups.len;
    try gen_unwind.keepGuard(l, p.v);
    try gen_object.startVariable(l, d);
    gen_unwind.finish(l, mark);
    _ = try l.callNamed("_Init_thread_footer", .none, &.{p}, &.{l.ptrRep()});
    return l.enter(end);
}

/// Has the variables of this thread begin, when a DLL was loaded after it had started.
pub fn beginThread(l: *Lower) Error!void {
    const some = try l.newBlock();
    const end = try l.newBlock();
    const ready: Ref = .{ .p = try l.threadAddress(try l.m.linkName("__tls_guard"), false, null) };
    try l.branch(try l.cmpc(.eq, .i8, try l.load(.i8, ready, false), 0), some, end, 1);
    l.cur = some;
    _ = try l.callNamed("__dyn_tls_on_demand_init", .none, &.{}, &.{});
    return l.enter(end);
}

// ---- names of the library ----

/// `operator new` and `operator delete` without a declaration. `aligned`: with an alignment.
pub fn memoryName(l: *const Lower, what: enum { new, delete }, array: bool, aligned: bool) []const u8 {
    const names = [2][2][2][2][]const u8{
        .{
            .{ .{ "??2@YAPAXI@Z", "??2@YAPAXIW4align_val_t@std@@@Z" }, .{ "??_U@YAPAXI@Z", "??_U@YAPAXIW4align_val_t@std@@@Z" } },
            .{ .{ "??3@YAXPAX@Z", "??3@YAXPAXW4align_val_t@std@@@Z" }, .{ "??_V@YAXPAX@Z", "??_V@YAXPAXW4align_val_t@std@@@Z" } },
        },
        .{
            .{ .{ "??2@YAPEAX_K@Z", "??2@YAPEAX_KW4align_val_t@std@@@Z" }, .{ "??_U@YAPEAX_K@Z", "??_U@YAPEAX_KW4align_val_t@std@@@Z" } },
            .{ .{ "??3@YAXPEAX@Z", "??3@YAXPEAXW4align_val_t@std@@@Z" }, .{ "??_V@YAXPEAX@Z", "??_V@YAXPEAXW4align_val_t@std@@@Z" } },
        },
    };
    return names[@intFromBool(l.ptr == .i64)][@backingInt(what)][@intFromBool(array)][@intFromBool(aligned)];
}
