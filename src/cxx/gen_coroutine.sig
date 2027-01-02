//! @zpm/cxx: the code of coroutines.
//!
//! The function itself only starts the coroutine: it takes the memory of the frame, puts copies of
//! the parameters and the promise there, asks the promise for the result and calls the body. The
//! body is one function of its own, `void body(void *frame)`, for the first time and every later
//! one: a number in the frame says where it goes on. A handle is the address of the frame:
//!
//!     the function that goes on, null at the last stop    (`resume`, `done`)
//!     the function that destroys                          (`destroy`)
//!     the promise                                         (`promise`, `from_promise`)
//!     bytes of the frame, `this`, where to go on, flags
//!     the parameters
//!     all other variables and temporaries, and values that are needed after a stop
//!
//! The first two words are as other compilers have them. The body is made like every function; then
//! `move` puts its slots into the frame, but those that no stop separates from what is read in them
//! (`passing`). Also what is used while the coroutine tells an awaiter that it
//! has stopped stays on the stack: from then on another thread may go on with it, or destroy it. To
//! destroy, the body goes on where it is, sees the flag `destroying` and leaves all blocks.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const unit = @import("unit.sig");
const features = @import("features.sig");
const lower = @import("lower.sig");
const module = @import("module.sig");
const coroutine = @import("coroutine.sig");
const target_more = @import("target_more.sig");
const gen_stmt = @import("gen_stmt.sig");
const gen_unwind = @import("gen_unwind.sig");
const ms_eh = @import("ms_eh.sig");
const ms_gen = @import("ms_gen.sig");

const ir = opt.ir;
const V = ir.V;
const B = ir.B;
const Loc = ir.Loc;
const none = base.none;
const Tree = unit.Tree;
const Lower = lower.Lower;
const Error = lower.Error;
const Ref = lower.Ref;
const Value = lower.Value;
const Arg = lower.Arg;
const Cleanup = lower.Cleanup;
const Module = module.Module;
const Global = module.Global;

/// `Cleanup.scope` of what is there as long as the coroutine: no `goto` leaves it.
pub const everywhere: u32 = none - 1;
/// Where the coroutine goes on that `unhandled_exception` has left with an exception.
const lost_state: i64 = std.math.maxInt(i32);

/// What `Lower` knows while it makes a body, or the function that starts one.
pub const State = struct {
    /// The slot with the address of the frame.
    frame: u32 = none,
    is_body: bool = false,
    // Slots of the body that are the fields of the frame.
    head: u32 = none,
    bytes: u32 = none,
    state: u32 = none,
    /// It goes on only to be destroyed.
    destroying: u32 = none,
    /// 0 while `unhandled_exception` runs: what that throws destroys nothing.
    whole: u32 = none,
    /// The first `await_resume` has begun: from then on exceptions are the promise's.
    started: u32 = none,
    /// The last stop, and what is still there then.
    end: lower.Exit = .{ .block = none, .depth = 0 },
    lost: bool = false,
    /// `move`: the address of the frame as a value, and its size so far.
    base: V = none,
    size: u64 = 0,
    /// Then also: where `this` is in the frame. For debuggers, as `lower.Local.framed`.
    this: u32 = none,
    /// Of the function that starts: the size of the finished frame.
    total: u64 = 0,
};

/// Where the fields are.
const Plan = struct {
    promise: u64,
    bytes: u64,
    this: u64,
    state: u64,
    destroying: u64,
    whole: u64,
    started: u64,
    params: u64,

    fn of(l: *Lower, y: *const unit.Coroutine) Error!Plan {
        const w: u64 = l.word();
        const z = try l.measure(l.u.decl(y.promise).ty);
        const promise = promiseAt(l, z.alignment);
        const bytes = std.mem.alignForward(u64, promise + z.size, w);
        const state = bytes + 2 * w;
        return .{ .promise = promise, .bytes = bytes, .this = bytes + w, .state = state, .destroying = state + 4, .whole = state + 5, .started = state + 6, .params = state + 8 };
    }
    /// The place of the next parameter, from `next` on.
    fn parameter(l: *Lower, d: u32, next: *u64) Error!u64 {
        const z = try l.measure(l.u.decl(d).ty);
        const o = std.mem.alignForward(u64, next.*, z.alignment);
        next.* = o + z.size;
        return o;
    }
};
fn promiseAt(l: *const Lower, alignment: u64) u64 {
    return std.mem.alignForward(u64, 2 * @as(u64, l.word()), @max(1, alignment));
}

fn recordOf(l: *const Lower, d: u32) unit.Coroutine {
    return l.u.coroutines.at(l.u.funcOf(d).co).*;
}

/// Before the function `g` is made: when it is a coroutine its body comes first, which says how
/// large the frame is.
pub fn prepare(m: *Module, g: *const Global, backend: anytype) Error!void {
    const x = m.u.funcOf(g.decl).*;
    if (x.role == .constructor or x.role == .destructor or x.synthesized) return;
    try m.readBody(g.decl);
    if (m.u.funcOf(g.decl).co == none) return;
    const b = try m.coroutineOf(g.decl);
    const now = m.now;
    defer m.now = now;
    m.now = b;
    return lower.compile(m, b, backend);
}

fn at(r: V, off: u64) Ref {
    return .{ .p = r, .off = @intCast(off) };
}
fn functionPointer(l: *Lower, g: *Global) Error!V {
    return l.addr(try l.global(g));
}
/// Calls `to` with the address of a frame.
fn enterFrame(l: *Lower, to: lower.Target, frame: V) Error!void {
    const args = [_]Arg{.{ .x = .{ .v = frame }, .t = try l.abiRep(l.ptrRep(), 0) }};
    _ = try l.call(to, false, .none, try l.abiRep(.none, 0), &args, false, null);
}

/// The same for the body `code` of a coroutine in this file. It may leave by a jump to one of another library:
/// where that changes the register of the module's data (r2 of ELFv2), only a call by address puts it right.
fn enterBody(l: *Lower, code: *Global, frame: V) Error!void {
    if (l.m.arch.isPpc()) return enterFrame(l, .{ .ptr = try functionPointer(l, code) }, frame);
    return enterFrame(l, .{ .sym = try l.m.calleeOf(code) }, frame);
}

// ---- the function that is called ----

pub fn start(l: *Lower, d: u32) Error!void {
    const u = l.u;
    const m = l.m;
    const y = recordOf(l, d);
    const q: Plan = try .of(l, &y);
    const code = try m.coroutineOf(d);
    try l.parameters(d);
    if (u.target.msvc()) try ms_gen.ownParameters(l, d);
    l.co.total = code.frame;
    l.loc = y.loc;

    const first = l.beginFull();
    const p = (try l.expr(y.allocate)).v;
    try l.endFull(first);
    l.co.frame = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(l.co.frame), p, false);
    if (y.failure != none) {
        const no = try l.newBlock();
        const yes = try l.newBlock();
        try l.branch(try l.cmpc(.eq, l.ptr, p, 0), no, yes, 1);
        l.cur = no;
        try gen_stmt.returnStatement(l, &.{ .op = .@"return", .a = y.failure, .loc = y.loc });
        l.cur = yes;
    }
    if (gen_unwind.on(l)) _ = try m.cleanups.add(.{ .kind = .new_frame, .n = u.funcOf(d).co });

    try l.store(l.ptr, at(p, 0), try functionPointer(l, code), false);
    try l.store(l.ptr, at(p, l.word()), try functionPointer(l, try m.coroutineEndOf(d)), false);
    try l.store(l.ptr, at(p, q.bytes), try l.con(l.ptr, @intCast(code.frame)), false);
    if (l.this_slot != none) try l.store(l.ptr, at(p, q.this), try l.this(), false);
    try l.store(.i32, at(p, q.state), try l.con(.i32, 0), false);
    try l.store(.i8, at(p, q.destroying), try l.con(.i8, 0), false);
    try l.store(.i8, at(p, q.whole), try l.con(.i8, 1), false);
    try l.store(.i8, at(p, q.started), try l.con(.i8, 0), false);

    // All copies are made from the parameters; only then the names mean the copies.
    var next = q.params;
    for (0..u.paramsOf(d).len) |i| {
        const k = u.paramsOf(d)[i];
        const ty = u.decl(k).ty;
        const to = at(p, try Plan.parameter(l, k, &next));
        if (u.types.isRef(ty)) {
            const r = try l.localRef(k) orelse return error.Unsupported;
            try l.store(l.ptr, to, try l.addr(r), false);
            continue;
        }
        const old = l.beginFull();
        try l.initialize(u.list(y.params)[i], .{ .ref = to, .ty = ty });
        try l.endFull(old);
        try gen_unwind.keepPlace(l, to, ty, .complete, 0);
    }
    next = q.params;
    for (0..u.paramsOf(d).len) |i| {
        const k = u.paramsOf(d)[i];
        const o = try Plan.parameter(l, k, &next);
        if (!u.types.isRef(u.decl(k).ty)) try placeAt(l, k, at(p, o));
    }
    const promise = u.decl(y.promise).*;
    const to = at(p, q.promise);
    try placeAt(l, y.promise, to);
    const second = l.beginFull();
    try l.initialize(promise.init, .{ .ref = to, .ty = promise.ty });
    try l.endFull(second);
    try gen_unwind.keepPlace(l, to, promise.ty, .complete, 0);

    // The result, or what it is made from later. After this the frame is the body's.
    var v: Value = .none;
    const third = l.beginFull();
    if (y.object == none) {
        v = try gen_stmt.resultValue(l, y.result);
        try l.endFull(third);
        gen_unwind.finish(l, 0);
        if (l.isObject(l.ret_ty)) {
            // An empty one has no place.
            if (v == .at) try gen_unwind.keepPlace(l, v.at, l.ret_ty, .complete, 0) else if (l.ret.kind == .pointer)
                try gen_unwind.keepPlace(l, .{ .p = try l.load(l.ptr, try l.slotRef(l.ret_slot), false) }, l.ret_ty, .complete, 0);
        }
    } else {
        const x = u.decl(y.object).*;
        const z = try l.measure(x.ty);
        const slot = try l.newSlot(z.size, z.alignment);
        try l.setLocal(y.object, .{ .slot = slot });
        try l.initialize(x.init, .{ .ref = try l.slotRef(slot), .ty = x.ty });
        try l.endFull(third);
        gen_unwind.finish(l, 0);
        try l.atEnd(slot, x.ty, y.object);
    }
    try enterBody(l, code, p);
    gen_unwind.finish(l, 0);
    if (y.object != none) return gen_stmt.returnStatement(l, &.{ .op = .@"return", .a = y.returned, .loc = y.loc });
    try l.leave(0);
    return l.returnValue(v);
}
/// The name `d` means the object at `r` now.
fn placeAt(l: *Lower, d: u32, r: Ref) Error!void {
    const slot = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(slot), try l.addr(r), false);
    return l.setLocal(d, .{ .pointer = slot });
}

/// The function behind `destroy`.
pub fn ending(l: *Lower, d: u32) Error!void {
    const y = recordOf(l, d);
    const q: Plan = try .of(l, &y);
    const p = try frameParameter(l);
    try l.store(.i8, at(p, q.destroying), try l.con(.i8, 1), false);
    try enterBody(l, try l.m.coroutineOf(d), p);
    return l.returnValue(.none);
}
/// What `resume` and `destroy` do for std::noop_coroutine().
pub fn nothing(l: *Lower) Error!void {
    _ = try frameParameter(l);
    return l.returnValue(.none);
}
/// Of a function `void f(void *frame)`: the address, which `co.frame` keeps.
fn frameParameter(l: *Lower) Error!V {
    var s = l.newState(false);
    try l.takeResult(&s);
    l.co.frame = try l.pointerParameter(&s);
    l.pops = s.pops();
    return l.load(l.ptr, try l.slotRef(l.co.frame), false);
}

// ---- the body ----

pub fn body(l: *Lower, d: u32) Error!void {
    const u = l.u;
    const m = l.m;
    const y = recordOf(l, d);
    const q: Plan = try .of(l, &y);
    const co = &l.co;
    co.base = try frameParameter(l);
    co.is_body = true;
    l.f.slots[co.frame].top = true;
    const entry = l.cur;
    const begin = try l.newBlock();
    l.cur = begin;
    const w = l.word();
    co.head = try fieldSlot(l, 0, w, w);
    co.bytes = try fieldSlot(l, q.bytes, w, w);
    co.state = try fieldSlot(l, q.state, 4, 4);
    co.destroying = try fieldSlot(l, q.destroying, 1, 1);
    co.whole = try fieldSlot(l, q.whole, 1, 1);
    co.started = try fieldSlot(l, q.started, 1, 1);
    if (lower.hasThis(u, d)) l.this_slot = try fieldSlot(l, q.this, w, w);

    // Undone in the opposite order: the promise, the parameters, the memory.
    _ = try m.cleanups.add(.{ .kind = .frame, .n = u.funcOf(d).co, .flag = co.whole, .scope = everywhere });
    var next = q.params;
    for (0..u.paramsOf(d).len) |i| {
        const k = u.paramsOf(d)[i];
        const o = try Plan.parameter(l, k, &next);
        const ty = u.decl(k).ty;
        const z = try l.measure(ty);
        const slot = try fieldSlot(l, o, z.size, z.alignment);
        try l.setLocal(k, if (u.types.isRef(ty)) .{ .pointer = slot } else .{ .slot = slot });
        if (!u.types.isRef(ty)) try lasting(l, k, slot);
    }
    co.size = next;
    const z = try l.measure(u.decl(y.promise).ty);
    const promise = try fieldSlot(l, q.promise, z.size, z.alignment);
    try l.setLocal(y.promise, .{ .slot = promise });
    try lasting(l, y.promise, promise);

    // As a compound statement of the body and the last stop, which `co_return` goes to.
    const tree = u.funcOf(d).body;
    const parts = u.list(u.tree(tree).b);
    l.body = tree;
    co.end = .{ .block = try l.newBlock(), .depth = m.cleanups.len };
    l.scope = tree;
    l.child = 0;
    try l.stmt(parts[0]);
    try l.enter(co.end.block);
    l.child = 1;
    try l.stmt(parts[1]);
    // The last stop was none: everything is over.
    try l.unwind(0);
    try l.returnValue(.none);

    m.cases.len = 0;
    _ = try m.cases.add(.{ .lo = 0, .hi = 0, .block = begin });
    for (m.resumes.slice(), 1..) |b, k| _ = try m.cases.add(.{ .lo = @intCast(k), .hi = @intCast(k), .block = b });
    if (co.lost) {
        const b = try l.newBlock();
        l.cur = b;
        try setByte(l, co.whole, 1);
        try l.unwind(0);
        try l.returnValue(.none);
        _ = try m.cases.add(.{ .lo = lost_state, .hi = lost_state, .block = b });
    }
    m.cleanups.len = 0;
    l.cur = entry;
    const v = try l.load(.i32, at(co.base, q.state), false);
    try gen_stmt.dispatch(l, v, .{ .ty = .i32, .bits = 32, .signed = true }, m.cases.slice(), try l.newBlock());
    l.cur = try l.newBlock();
}

/// A slot that is at `off` in the frame.
fn fieldSlot(l: *Lower, off: u64, size: u64, alignment: u32) Error!u32 {
    const s = try l.newSlot(size, alignment);
    const x = &l.f.slots[s];
    x.keep = true;
    x.off = std.math.cast(u32, off) orelse return error.Unsupported;
    return s;
}
/// Variable `d` ends with the coroutine.
fn lasting(l: *Lower, d: u32, slot: u32) Error!void {
    const ty = l.u.decl(d).ty;
    if (!lower.needsDestroying(l.u, ty)) return;
    _ = try l.m.cleanups.add(.{ .slot = slot, .ty = ty, .decl = d, .flag = l.co.whole, .scope = everywhere });
}
fn setByte(l: *Lower, slot: u32, x: i64) Error!void {
    return l.store(.i8, try l.slotRef(slot), try l.con(.i8, x), false);
}
fn isSet(l: *Lower, slot: u32) Error!V {
    return l.cmpc(.ne, .i8, try l.load(.i8, try l.slotRef(slot), false), 0);
}

/// Gives the memory of the frame back.
pub fn release(l: *Lower, c: *const Cleanup) Error!void {
    var end: B = none;
    if (c.flag != none) {
        const yes = try l.newBlock();
        end = try l.newBlock();
        try l.branch(try isSet(l, c.flag), yes, end, 0);
        l.cur = yes;
    }
    const old = l.beginFull();
    try l.discard(l.u.coroutines.at(c.n).free);
    try l.endFull(old);
    if (end != none) try l.enter(end);
}

/// Stops at the settled `co_await` `x`, unless the awaiter is ready. What follows is where the
/// coroutine goes on: there the tree that is returned gives the value.
pub fn wait(l: *Lower, x: *const Tree) Error!u32 {
    const u = l.u;
    const m = l.m;
    const co = &l.co;
    if (!co.is_body or l.extended.static != none) return l.fail("the initializer of a static variable cannot wait");
    const parts = u.list(x.b)[0..4].*;
    const stage: coroutine.Stage = @fromBackingInt(x.c);
    const awaiter = u.decl(parts[0]).*;
    const slot = try l.newSlot(8, 8);
    try l.setLocal(parts[0], .{ .pointer = slot });
    try l.initialize(awaiter.init, .{ .ref = try l.slotRef(slot), .ty = awaiter.ty });
    const go_on = try l.newBlock();
    const stops = try l.newBlock();
    try l.cond(parts[1], go_on, stops);

    l.cur = stops;
    const again = try l.newBlock();
    const k = 1 + try m.resumes.add(again);
    try l.store(.i32, try l.slotRef(co.state), try l.con(.i32, k), false);
    if (stage == .final) try l.store(l.ptr, try l.slotRef(co.head), try l.con(l.ptr, 0), false);
    // From the call on the frame may be gone.
    const slots = l.f.ns;
    const old = l.beginFull();
    switch (@as(coroutine.Suspends, @fromBackingInt(x.sub))) {
        .always => {
            try l.discard(parts[2]);
            try l.endFull(old);
            try l.returnValue(.none);
        },
        .by_bool => {
            const v = (try l.expr(parts[2])).v;
            try l.endFull(old);
            const back = try l.newBlock();
            const on = try l.newBlock();
            try l.branch(try l.cmpc(.ne, .i8, v, 0), back, on, 0);
            l.cur = back;
            try l.returnValue(.none);
            l.cur = on;
            try l.enter(go_on);
        },
        .by_handle => {
            const v = (try l.expr(parts[2])).v;
            try l.endFull(old);
            try jump(l, v);
        },
    }
    for (l.f.slots[slots..l.f.ns]) |*s| s.top = true;

    l.cur = again;
    const over = try l.newBlock();
    const alive = try l.newBlock();
    try l.branch(try isSet(l, co.destroying), over, alive, 1);
    l.cur = over;
    try l.unwind(0);
    try l.returnValue(.none);
    l.cur = alive;
    try l.enter(go_on);
    if (stage == .initial) try setByte(l, co.started, 1);
    return parts[3];
}

/// Goes on with the coroutine at `frame` instead of this one. On most processors that is a jump,
/// so that coroutines which go on with each other need no stack.
fn jump(l: *Lower, frame: V) Error!void {
    const to = try l.load(l.ptr, at(frame, 0), false);
    const register: ?u32 = switch (l.m.arch) {
        .x86_64 => Loc.gp(opt.regalloc.scratch_gp),
        .aarch64 => Loc.gp(30),
        .arm, .thumb => opt.arm32.tail,
        .x86 => opt.x86_32.tail,
        .riscv64, .riscv32, .loongarch64, .loongarch32 => Loc.gp(1),
        // The register each backend wants the target of such a jump in.
        .mips, .mipsel, .mips64, .mips64el => Loc.gp(25),
        .powerpc, .powerpc64, .powerpc64le => Loc.gp(12),
        .s390x => Loc.gp(14),
        .sparc, .sparc64 => Loc.gp(opt.sparc64.target),
        .m68k => Loc.gp(9),
        // A table of functions has no jump without the extension for tail calls.
        .wasm32, .wasm64 => null,
        // No jump to an address that is not known when the code is made.
        .avr, .bpfel, .bpfeb => null,
    };
    if (register) |r| {
        var s = l.newState(false);
        const pass = s.arg(try l.abiRep(l.ptrRep(), 0), true);
        if (pass.n != 1) return error.Unsupported;
        const e = try l.f.newExtra(5);
        l.f.extra[e..][0..5].* = .{ 2, frame, pass.parts[0].loc, to, r };
        _ = try l.add(.{ .op = .ret, .aux = e, .imm = 2 });
        l.cur = try l.newBlock();
        return;
    }
    try enterFrame(l, .{ .ptr = to }, frame);
    return l.returnValue(.none);
}

/// `co_return`: tells the promise and goes to the last stop.
pub fn returning(l: *Lower, x: *const Tree) Error!void {
    for ([_]u32{ x.b, x.a }) |e| if (e != none) {
        const old = l.beginFull();
        try l.discard(e);
        try l.endFull(old);
    };
    try l.unwind(l.co.end.depth);
    return l.goto(l.co.end.block);
}

/// In the handler around the body.
pub fn unhandled(l: *Lower, x: *const Tree) Error!void {
    const co = &l.co;
    const early = try l.newBlock();
    const later = try l.newBlock();
    try l.branch(try isSet(l, co.started), later, early, 2);
    // It has not begun: the exception is the caller's, and everything is destroyed on its way there.
    l.cur = early;
    try gen_unwind.raise(l, try ms_eh.nameOf(l, "__cxa_rethrow"), &.{});
    l.cur = later;
    // If the promise throws, the coroutine stands at its last stop and is whole.
    co.lost = true;
    try l.store(.i32, try l.slotRef(co.state), try l.con(.i32, lost_state), false);
    try l.store(l.ptr, try l.slotRef(co.head), try l.con(l.ptr, 0), false);
    try setByte(l, co.whole, 0);
    const old = l.beginFull();
    try l.discard(x.a);
    try l.endFull(old);
    return setByte(l, co.whole, 1);
}

// ---- built-in functions ----

/// `args`: values of the arguments as the tree has them.
pub fn builtin(l: *Lower, i: u32, x: *const Tree) Error!Value {
    const u = l.u;
    const args = u.list(x.b);
    switch (@as(features.Builtin, @fromBackingInt(@as(u8, @intCast(u.tree(x.a).a))))) {
        .__builtin_coro_resume, .__builtin_coro_destroy => |b| {
            const p = (try l.expr(args[0])).v;
            const to = try l.load(l.ptr, at(p, if (b == .__builtin_coro_destroy) l.word() else 0), false);
            try enterFrame(l, .{ .ptr = to }, p);
            return .none;
        },
        .__builtin_coro_done => {
            const p = (try l.expr(args[0])).v;
            return .{ .v = try l.cmpc(.eq, l.ptr, try l.load(l.ptr, at(p, 0), false), 0) };
        },
        .__builtin_coro_promise => {
            const p = (try l.expr(args[0])).v;
            const alignment = try l.m.tryValue(args[1]) orelse return l.no(i, "the alignment must be a constant");
            const back = try l.m.tryValue(args[2]) orelse return l.no(i, "the direction must be a constant");
            if (alignment != .int or back != .int or alignment.int < 1 or alignment.int > 1 << 20) return l.no(i, "the alignment must be a constant");
            const off: i64 = @intCast(promiseAt(l, @intCast(alignment.int)));
            return .{ .v = try l.binc(.add, l.ptr, p, if (back.int != 0) -off else off) };
        },
        .__builtin_coro_noop => return .{ .v = try l.addr(try l.global(try l.m.noopFrame())) },
        .__builtin_coro_frame => {
            if (l.co.frame == none) return l.no(i, "this has a meaning only in a coroutine");
            return .{ .v = try l.load(l.ptr, try l.slotRef(l.co.frame), false) };
        },
        .__builtin_coro_size => {
            if (l.co.frame == none and l.co.total == 0) return l.no(i, "this has a meaning only in a coroutine");
            // Asked for before there is a frame, too: to get the memory for it.
            if (!l.co.is_body) return .{ .v = try l.con(l.ptr, @intCast(l.co.total)) };
            return .{ .v = try l.load(l.ptr, try l.slotRef(l.co.bytes), false) };
        },
        else => return l.no(i, "code for this built-in function is not supported yet"),
    }
}

// ---- the frame ----

/// Puts the slots of the finished body into the frame, with all values that are needed where the
/// coroutine goes on: there the registers are others.
pub fn move(l: *Lower, s: *ir.Scratch) Error!void {
    const f = l.f;
    const co = &l.co;
    if (l.dynamic) return l.fail("memory from 'alloca' in a coroutine is not supported yet");
    const mark = s.pos;
    defer s.pos = mark;
    try opt.cfg.analyze(f, s);
    // Used only while an exception passes, and after the frame is gone.
    for ([_]u32{ l.exception_slot, l.selector_slot }) |k| if (k != none) {
        f.slots[k].top = true;
    };
    const passes = try passing(f, s);
    // For debuggers a variable has its value until its block ends.
    if (l.m.debug) |*d| if (d.c.types and !l.m.o.optimize) {
        for (l.m.local_list.slice()) |*x| switch (x.where) {
            .slot, .pointer => |k| passes[k] = false,
            .caller => {},
        };
        if (l.this_slot != none) passes[l.this_slot] = false;
    };
    const places = try s.fill(u32, f.n, none);
    for (0..f.nb) |n| {
        const b: B = @intCast(n);
        if (f.blocks[b].order == none) continue;
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            if (f.insts[v].op == .phi) return error.Unsupported;
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                const d = p.*;
                if (d == none) continue;
                const from = f.insts[d].block;
                if (from == b) continue;
                if (from == none) return error.Unsupported;
                if (f.blocks[from].order != none and f.dominates(from, b)) continue;
                switch (f.insts[d].op) {
                    // Cheap to have again.
                    .iconst, .sym, .slot, .frame => p.* = try f.before(v, f.insts[d]),
                    else => {
                        if (places[d] == none) places[d] = try keepValue(l, d);
                        p.* = try f.before(v, .{ .op = .load, .ty = f.typeOf(d), .a = co.base, .imm = places[d] });
                    },
                }
            }
        }
    }
    const offs = try s.fill(u32, f.ns, none);
    for (f.insts[0..f.n]) |*i| {
        if (i.op != .slot or i.block == none or f.slots[i.aux].top or passes[i.aux]) continue;
        const x = &f.slots[i.aux];
        const o = &offs[i.aux];
        if (o.* == none) o.* = if (x.keep) x.off else try room(l, x.size, @as(u32, 1) << @intCast(x.log2_align));
        i.* = .{ .op = .add, .ty = i.ty, .a = co.base, .imm = i.imm + o.*, .loc = i.loc, .block = i.block, .prev = i.prev, .next = i.next };
    }
    for (l.m.local_list.slice()) |*x| switch (x.where) {
        .slot, .pointer => |k| x.framed = offs[k],
        .caller => {},
    };
    if (l.this_slot != none) co.this = offs[l.this_slot];
    for (f.slots[0..f.ns]) |*x| {
        x.keep = false;
        x.top = false;
        x.off = 0;
    }
    (try l.m.coroutineOf(l.g.decl)).frame = std.mem.alignForward(u64, co.size, 16);
}

/// The slots that can stay on the stack: they are only loaded and stored by name, and where the coroutine goes on
/// nobody reads what was stored before. There is a way from the beginning of the body to all those places,
/// so these are the slots of which nothing is read, on any way from the beginning, before all of it is stored.
fn passing(f: *const ir.Func, s: *ir.Scratch) Error![]bool {
    const r = try s.fill(bool, f.ns, true);
    for (r, f.slots[0..f.ns]) |*x, *slot| x.* = !slot.keep and !slot.top;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* == none or f.insts[p.*].op != .slot) continue;
                if (k != 0 or (i.op != .load and i.op != .store) or i.b != none) r[f.insts[p.*].aux] = false;
            }
        }
    }
    const words = (f.ns + 63) / 64;
    // In a function this large all of them move.
    if (@as(u64, words) * f.nb > 1 << 18) {
        @memset(r, false);
        return r;
    }
    // What is read at or behind the beginning of each block, and what each block stores.
    const in = try s.fill(u64, words * f.nb, 0);
    const stored = try s.fill(u64, words * f.nb, 0);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op != .load and i.op != .store) continue;
            const d = &f.insts[i.a];
            if (d.op != .slot) continue;
            const at_ = words * b + d.aux / 64;
            const bit = @as(u64, 1) << @intCast(d.aux % 64);
            if (i.op == .load) {
                if (stored[at_] & bit == 0) in[at_] |= bit;
            } else if (d.imm + i.imm == 0 and i.ty.size() == f.slots[d.aux].size) stored[at_] |= bit;
        }
    }
    var more = true;
    while (more) {
        more = false;
        var k = f.nr;
        while (k > 0) {
            k -= 1;
            const b = f.rpo[k];
            for (f.succs(b)) |to| for (0..words) |w| {
                const x = in[words * to + w] & ~stored[words * b + w] & ~in[words * b + w];
                if (x == 0) continue;
                in[words * b + w] |= x;
                more = true;
            };
        }
    }
    const start_ = words * f.rpo[0];
    for (r, 0..) |*x, k| if ((in[start_ + k / 64] >> @intCast(k % 64)) & 1 != 0) {
        x.* = false;
    };
    return r;
}

/// So many bytes more in the frame.
fn room(l: *Lower, size: u32, alignment: u32) Error!u32 {
    if (alignment > 16) return l.fail("an object with this alignment in a coroutine is not supported yet");
    const o = std.mem.alignForward(u64, l.co.size, alignment);
    l.co.size = o + size;
    // Offsets are 31 bits wide.
    if (l.co.size > std.math.maxInt(i32)) return error.Unsupported;
    return @intCast(o);
}
/// Has the value `d` stored in the frame as soon as it is there.
fn keepValue(l: *Lower, d: V) Error!u32 {
    const f = l.f;
    const ty = f.typeOf(d);
    const o = try room(l, ty.size(), @min(16, ty.size()));
    var after = d;
    // The second result of a call stands right behind it.
    while (f.insts[after].next != none and f.insts[f.insts[after].next].op == .callres) after = f.insts[after].next;
    const v = try f.make(.{ .op = .store, .ty = ty, .a = l.co.base, .imm = o, .c = d, .loc = f.insts[d].loc });
    const next = f.insts[after].next;
    if (next != none and f.insts[next].op == .invoke) {
        // Without an exception.
        f.linkFirst(f.blocks[f.insts[after].block].succ[0], v);
    } else f.linkAfter(after, v);
    return o;
}

/// Whether a variable with this alignment can be in the frame, whose memory is that of `new`.
pub fn fits(l: *const Lower, alignment: u32) bool {
    return !l.co.is_body or alignment <= target_more.newAlign(l.u.target);
}
