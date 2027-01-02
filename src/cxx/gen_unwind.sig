//! @zpm/cxx: exceptions as IR: what is destroyed when one passes, landing pads, `throw`, `try`.
//! landing.sig writes the tables that the unwinder reads.
//!
//! `Module.cleanups` is one stack of all that has to happen when control leaves: objects that end
//! on every way, and entries that only matter to an exception (parts of an object that is not
//! complete, memory of `new`, `try` itself). A call that may throw while something is on it ends
//! its block with `invoke`; the landing pad of each such call keeps the exception and what the
//! personality function has chosen (the selector) in two slots and goes to the code that undoes
//! the topmost entry. That code goes on to the entry below, so that every entry is undone by one
//! piece of code, made when it is first needed (`Cleanup.way`). At a `try` the selector says which
//! handler is meant; below the last entry `_Unwind_Resume` goes on in the caller.
//!
//! A function that must not throw: the personality function ends the program where the tables
//! say nothing about a call, so calls outside of `try` need no more than being left out. On
//! Windows the unwinder does not ask when the call is the last thing before the function's end,
//! so there these calls have a landing pad as well. An exception that leaves a destructor while
//! another one passes ends the program too, by a landing pad that catches everything.
//!
//! WebAssembly has no unwinder that reads tables: the engine gives every exception of C++ to the
//! innermost landing pad, so a function that must not throw needs one too. Where a handler may be
//! meant, the landing pad itself asks the personality function (`choose`).

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const mangle = @import("mangle.sig");
const traits = @import("traits.sig");
const tables = @import("tables.sig");
const ms_eh = @import("ms_eh.sig");
const objc = @import("objc.sig");
const lower = @import("lower.sig");
const ms_member = @import("ms_member.sig");
const cpu_ = @import("cpu.sig");
const gen_object = @import("gen_object.sig");
const gen_arc = @import("gen_arc.sig");
const gen_virtual = @import("gen_virtual.sig");
const gen_coroutine = @import("gen_coroutine.sig");

const ir = opt.ir;
const V = ir.V;
const B = ir.B;
const Loc = ir.Loc;
const none = base.none;
const Type = types.Type;
const Tree = unit.Tree;
const Lower = lower.Lower;
const Error = lower.Error;
const Ref = lower.Ref;
const Arg = lower.Arg;
const Cleanup = lower.Cleanup;

/// A `catch`: of function `Module.catches`.
pub const Catch = struct {
    block: B,
    /// What the selector is for it: a number in `Module.filters`, counted from 1.
    filter: u32,
    all: bool,
};
/// A `try`: its handlers in `Module.catches`.
pub const Try = struct { first: u32, n: u32 };
/// What an exception may find on its way out of one call: filters in `Module.chain`, the
/// innermost first, and whether something has to be destroyed.
pub const Action = struct { first: u32, n: u32, cleanup: bool };
/// The type a handler wants, by the name of its type information; empty: all.
pub const Filter = struct { link: []const u8 };

pub const Guard = struct { action: u32, pad: B };

/// Whether exceptions exist at all. On WebAssembly the engine has to know them, and only the
/// option for that says so: without it a `throw` calls the library, and no handler is entered.
pub fn on(l: *const Lower) bool {
    return l.u.options.exceptions and (!l.m.arch.isWasm() or l.u.options.wasm_exceptions);
}

/// Functions of the library that throw. The others are asked for without looking.
pub fn libraryThrows(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "_Znw") or std.mem.startsWith(u8, name, "_Zna")) return true;
    for ([_][]const u8{ "??2@", "??_U@" }) |x| if (std.mem.startsWith(u8, name, x)) return true;
    for ([_][]const u8{ "_CxxThrowException", "__sig_eh_throw", "__sig_eh_rethrow", "__RTDynamicCast", "__RTtypeid", "__RTCastToVoid", "_Init_thread_header", "__dyn_tls_on_demand_init" }) |x| if (std.mem.eql(u8, x, name)) return true;
    if (std.mem.eql(u8, name, "objc_exception_throw") or std.mem.eql(u8, name, "objc_exception_rethrow")) return true;
    for ([_][]const u8{ "__cxa_throw", "__cxa_rethrow", "__cxa_bad_cast", "__cxa_bad_typeid", "__cxa_throw_bad_array_new_length" }) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

// ---- landing pads ----

/// Where an exception goes that leaves a call here; null: past this function, or it ends the
/// program without help.
pub fn guard(l: *Lower) Error!?Guard {
    if (!on(l)) return null;
    const m = l.m;
    // A copy of this function may end up in one whose table says something about every call.
    const gaps = l.quiet and !(l.keeping and mayMove(l)) and (m.format != .coff or (m.arch == .x86 and !l.u.target.msvc())) and !m.arch.isWasm();
    const first = m.chain.len;
    if (l.unwinding) {
        if (gaps) {
            l.strict = true;
            return null;
        }
        _ = try m.chain.add(try filterOf(l, null));
        return .{ .action = try actionOf(l, first, false), .pad = try landing(l, try stopBlock(l), null) };
    }
    var cleanup = false;
    var some = false;
    var ended = false;
    const top = m.cleanups.len;
    var i = under(l, top);
    while (i > 0 and !ended) : (i = under(l, i - 1)) {
        const c = m.cleanups.at(i - 1);
        switch (c.kind) {
            .try_ => {
                some = true;
                const t = m.tries.at(c.n).*;
                for (m.catches.items[t.first..][0..t.n]) |h| {
                    _ = try m.chain.add(h.filter);
                    ended = ended or h.all;
                }
            },
            .run => cleanup = cleanup or c.noisy,
            .stack, .length => {},
            else => cleanup = true,
        }
    }
    if (!ended and l.quiet) {
        if (gaps and !some) {
            l.strict = true;
            return null;
        }
        _ = try m.chain.add(try filterOf(l, null));
        // The program ends: what would have been destroyed does not matter.
        if (!some) return .{ .action = try actionOf(l, first, false), .pad = try landing(l, try stopBlock(l), null) };
    } else if (!some and !cleanup) return null;
    const action = try actionOf(l, first, cleanup);
    return .{ .action = action, .pad = try landing(l, try way(l, top), if (some) action else null) };
}

/// Whether the landing pads of a function work in another one that it is copied to.
pub fn mayMove(l: *const Lower) bool {
    return !l.m.arch.isWasm() and !l.u.target.msvc();
}

/// How many of the first `n` entries matter here: those above are being undone, or no longer needed.
fn under(l: *const Lower, n: u32) u32 {
    var k = n;
    while (true) {
        if (k == l.hole[1]) k = l.hole[0];
        if (k == 0 or l.m.cleanups.at(k - 1).kind != .dead) return k;
        k -= 1;
    }
}

/// The number of an action in the function of `l` that does what `x` did where it was: it undoes
/// something, or catches everything.
pub fn sameAction(l: *Lower, x: Undo) Error!u32 {
    const first = l.m.chain.len;
    for (0..x.all) |_| _ = try l.m.chain.add(try filterOf(l, null));
    return actionOf(l, first, x.cleanup);
}
pub const Undo = struct { all: u32, cleanup: bool };

/// The number of the action with the filters from `first` on in `Module.chain`.
fn actionOf(l: *Lower, first: u32, cleanup: bool) Error!u32 {
    const m = l.m;
    const mine = m.chain.from(first);
    // Calls that follow each other mostly want the same.
    var k = m.actions.len;
    for (0..16) |_| {
        if (k == 0) break;
        k -= 1;
        const x = m.actions.at(k).*;
        if (x.cleanup != cleanup or !std.mem.eql(u32, m.chain.items[x.first..][0..x.n], mine)) continue;
        m.chain.len = first;
        return k;
    }
    return m.actions.add(.{ .first = first, .n = @intCast(mine.len), .cleanup = cleanup });
}

/// The selector for a type; null: everything. For Visual C++ it is the type the handler declares.
fn filterOf(l: *Lower, ty: ?Type) Error!u32 {
    const m = l.m;
    var link: []const u8 = "";
    if (ty) |t| {
        const g = if (objc.pointee(l.u, t)) |x| try m.recordOf(try l.u.record(.eh_type, x.decl, 0)) else if (l.u.target.msvc()) try ms_eh.wanted(m, t) else try tables.infoOf(m, t);
        try m.need(g);
        link = g.link;
    }
    for (m.filters.slice(), 1..) |x, k| if (std.mem.eql(u8, x.link, link)) return @intCast(k);
    return 1 + try m.filters.add(.{ .link = link });
}

fn slots(l: *Lower) Error!void {
    if (l.exception_slot != none) return;
    l.exception_slot = try l.newSlot(8, 8);
    l.selector_slot = try l.newSlot(4, 4);
}
/// The exception that is on its way.
fn exception(l: *Lower) Error!V {
    try slots(l);
    return l.load(l.ptr, try l.slotRef(l.exception_slot), false);
}

/// A landing pad: every call has its own. It goes to `to`. `action`: if there are handlers.
fn landing(l: *Lower, to: B, action: ?u32) Error!B {
    const saved = l.cur;
    defer l.cur = saved;
    try slots(l);
    const b = try l.newBlock();
    l.cur = b;
    if (l.pad_symbol == none) l.pad_symbol = try l.m.blob("");
    if (l.m.arch.isWasm()) {
        const e = (try l.rawCall(l.pad_symbol, none, &.{}, .{ .ret = .{ .{ .ty = l.ptr, .loc = Loc.gp(0) }, .{} } }))[0];
        try l.store(l.ptr, try l.slotRef(l.exception_slot), e, false);
        try l.store(.i32, try l.slotRef(l.selector_slot), if (action) |k| try choose(l, e, k) else try l.con(.i32, 0), false);
        try l.enter(to);
        l.guards += 1;
        return b;
    }
    const regs = cpu_.landing(l.m.arch);
    if (l.u.target.msvc()) {
        // One register is what the unwinder gives for sure; the selector is what it leads to.
        try ms_eh.need(l, ms_eh.personality);
        for (regs) |n| l.touch(Loc.gp(n));
        const e = (try l.rawCall(l.pad_symbol, none, &.{}, .{ .gp = @as(u32, 1) << @intCast(regs[1]), .ret = .{ .{ .ty = l.ptr, .loc = Loc.gp(regs[0]) }, .{} } }))[0];
        try l.store(l.ptr, try l.slotRef(l.exception_slot), e, false);
        try l.store(.i32, try l.slotRef(l.selector_slot), try l.load(.i32, .{ .p = e }, false), false);
        try l.enter(to);
        l.guards += 1;
        return b;
    }
    // Some of them belong to the caller of this function, which has to save them then.
    for (regs) |n| l.touch(Loc.gp(n));
    const r = try l.rawCall(l.pad_symbol, none, &.{}, .{ .ret = .{
        .{ .ty = l.ptr, .loc = Loc.gp(regs[0]) },
        .{ .ty = .i32, .loc = Loc.gp(regs[1]) },
    } });
    try l.store(l.ptr, try l.slotRef(l.exception_slot), r[0], false);
    try l.store(.i32, try l.slotRef(l.selector_slot), r[1], false);
    try l.enter(to);
    l.guards += 1;
    return b;
}

/// WebAssembly: asks the personality function which handler wants exception `e`. It and its answer
/// are in a variable of the library: the number of the action, the table, and the selector.
fn choose(l: *Lower, e: V, action: u32) Error!V {
    const m = l.m;
    if (l.exception_table.len == 0) {
        m.number += 1;
        l.exception_table = try m.fmtText("GCC_except_table{d}", .{m.number});
    }
    const name = "__wasm_lpad_context";
    const c = m.cpu orelse return error.Unsupported;
    const to: Ref = .{ .p = if (m.hasThreads())
        (try l.blob((try c.threadLocal(c.ctx, m, name, .initial_exec)).text, &.{}, .{ .ret = .{ .{ .ty = l.ptr, .loc = Loc.gp(0) }, .{} } }))[0]
    else
        try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try m.symNamed(name, false) }) };
    try l.store(.i32, to, try l.con(.i32, action), false);
    try l.store(l.ptr, lower.at(to, 4), try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try m.symNamed(l.exception_table, false) }), false);
    _ = try l.callNamed("_Unwind_CallPersonality", .{ .int = .{ .ty = .i32, .bits = 32, .signed = true } }, &.{.{ .v = e }}, &.{l.ptrRep()});
    return l.load(.i32, lower.at(to, 8), false);
}

/// The code that undoes the first `n` entries of the stack, the last first, and goes on outside.
fn way(l: *Lower, n: u32) Error!B {
    const list = &l.m.cleanups;
    var k = under(l, n);
    if (k == 0) return if (l.quiet) stopBlock(l) else resumeBlock(l);
    k -= 1;
    const c = list.at(k).*;
    if (c.way != none) return c.way;
    const b = try l.newBlock();
    list.at(k).way = b;
    const saved = .{ l.cur, l.unwinding, l.full };
    const work = l.m.work.pos;
    defer {
        l.cur = saved[0];
        l.unwinding = saved[1];
        l.full = saved[2];
        l.m.work.pos = work;
    }
    l.cur = b;
    l.unwinding = true;
    if (c.kind == .try_) {
        const t = l.m.tries.at(c.n).*;
        try slots(l);
        const s = try l.load(.i32, try l.slotRef(l.selector_slot), false);
        for (0..t.n) |i| {
            const h = l.m.catches.at(t.first + @as(u32, @intCast(i))).*;
            if (h.all) {
                try l.enter(h.block);
                return b;
            }
            const next = try l.newBlock();
            try l.branch(try l.cmpc(.eq, .i32, s, h.filter), h.block, next, 0);
            l.cur = next;
        }
    } else try undo(l, &c);
    try l.enter(try way(l, k));
    return b;
}

fn undo(l: *Lower, c: *const Cleanup) Error!void {
    switch (c.kind) {
        .object, .end_catch, .frame, .byref => try l.clean(c),
        .run => if (c.noisy) try l.clean(c),
        .new_frame => try gen_coroutine.release(l, c),
        .exit => {
            l.nothrow = true;
            _ = try l.callNamed("__tsan_func_exit", .none, &.{}, &.{});
        },
        .place => {
            const r: Ref = .{ .p = c.p, .off = c.off };
            const part = l.part;
            defer l.part = part;
            l.part = c.n;
            if (c.variant == .complete) try l.destroy(r, c.ty) else try gen_object.destroyAs(l, r, c.ty, c.variant);
        },
        .range => try gen_object.destroyRange(l, c.p, try l.load(l.ptr, try l.slotRef(c.slot), false), c.ty),
        .memory => if (c.n == none) try gen_object.release(l, .{}, c.p, c.bytes, c.array, c.alignment) else try gen_object.giveBack(l, c.n, c.p, c.bytes, c.alignment),
        .guard => _ = try l.callNamed(try ms_eh.nameOf(l, "__cxa_guard_abort"), .none, &.{.{ .v = c.p }}, &.{l.ptrRep()}),
        .exception => _ = try l.callNamed(try ms_eh.nameOf(l, "__cxa_free_exception"), .none, &.{.{ .v = c.p }}, &.{l.ptrRep()}),
        .try_, .dead, .stack, .length => {},
    }
}

/// Goes on with the exception in the caller.
fn resumeBlock(l: *Lower) Error!B {
    if (l.resume_block != none) return l.resume_block;
    const saved = l.cur;
    defer l.cur = saved;
    l.resume_block = try l.newBlock();
    l.cur = l.resume_block;
    if (l.m.arch.isWasm()) {
        _ = try l.blob("\tthrow __cpp_exception\n", &.{.{ try exception(l), Loc.gp(0) }}, .{ .noreturn_ = true });
        return l.resume_block;
    }
    // On ARM the personality function has noted which exception it is.
    @import("inline.sig").throws(l, none);
    if (l.u.target.eabi()) try last(l, "__cxa_end_cleanup", &.{}) else try last(l, try ms_eh.nameOf(l, "_Unwind_Resume"), &.{try exception(l)});
    return l.resume_block;
}
/// Ends the program because of the exception.
fn stopBlock(l: *Lower) Error!B {
    if (l.stop_block != none) return l.stop_block;
    const saved = l.cur;
    defer l.cur = saved;
    l.stop_block = try l.newBlock();
    l.cur = l.stop_block;
    // C alone has nothing of C++'s library.
    const plain = l.u.options.objc and l.u.options.c;
    _ = try l.callNamed(if (plain) "objc_begin_catch" else try ms_eh.nameOf(l, "__cxa_begin_catch"), l.ptrRep(), &.{.{ .v = try exception(l) }}, &.{l.ptrRep()});
    try last(l, if (plain) "objc_terminate" else try ms_eh.nameOf(l, "_ZSt9terminatev"), &.{});
    return l.stop_block;
}
/// Calls a function of the library that does not come back.
fn last(l: *Lower, name: []const u8, xs: []const V) Error!void {
    l.nothrow = true;
    return raise(l, name, xs);
}
/// Calls a function of the library that does not come back.
pub fn raise(l: *Lower, name: []const u8, xs: []const V) Error!void {
    var args: [3]Arg = undefined;
    for (xs, args[0..xs.len]) |x, *a| a.* = .{ .x = .{ .v = x }, .t = try l.abiRep(l.ptrRep(), 0) };
    _ = try l.call(.{ .sym = try l.m.library(name) }, false, .none, try l.abiRep(.none, 0), args[0..xs.len], true, null);
}

// ---- what is only for exceptions ----

fn push(l: *Lower, c: Cleanup) Error!void {
    _ = try l.m.cleanups.add(c);
}
/// ThreadSanitizer keeps the functions that a thread is in: an exception that leaves this one takes
/// it off as `ret` does.
pub fn keepExit(l: *Lower) Error!void {
    if (l.m.o.tsan and on(l) and !l.quiet) try push(l, .{ .kind = .exit });
}
/// The object at `r` is there, but what it belongs to is not complete.
pub fn keepPlace(l: *Lower, r: Ref, ty: Type, v: mangle.Variant, part: u32) Error!void {
    if (!on(l) or l.unwinding or l.u.types.isRef(ty) or !lower.needsDestroying(l.u, ty)) return;
    var of = ty.bare();
    of.own = ty.own;
    return push(l, .{ .kind = .place, .p = r.p, .off = r.off, .ty = of, .variant = v, .n = part });
}
/// Elements of type `of` are there from `first` up to the address in `slot`.
pub fn keepRange(l: *Lower, first: V, slot: u32, of: Type) Error!void {
    if (!on(l) or l.unwinding or !lower.needsDestroying(l.u, of)) return;
    return push(l, .{ .kind = .range, .p = first, .slot = slot, .ty = of });
}
/// Memory that `f`, an operator delete, gives back; none: the global one. `bytes`: how many, or
/// what else `f` wants behind the address: then `alignment` is 0.
pub fn keepMemory(l: *Lower, f: u32, p: V, bytes: V, array: bool, alignment: u32) Error!void {
    if (!on(l) or l.unwinding) return;
    return push(l, .{ .kind = .memory, .n = f, .p = p, .bytes = bytes, .array = array, .alignment = alignment });
}
/// The static variable with its guard at `p` is being made.
pub fn keepGuard(l: *Lower, p: V) Error!void {
    if (on(l)) return push(l, .{ .kind = .guard, .p = p });
}

/// All that `keep...` has added since the stack had `mark` entries is no longer needed. Temporary
/// objects made since then stay.
pub fn finish(l: *Lower, mark: u32) void {
    const list = &l.m.cleanups;
    var gone = false;
    for (list.from(mark)) |*c| {
        if (c.kind.isExceptional()) {
            c.kind = .dead;
            gone = true;
        }
        // The code made for it undoes what is no longer there.
        if (gone) c.way = none;
    }
    while (list.len > mark and list.at(list.len - 1).kind == .dead) list.len -= 1;
}

// In a destructor: the parts are there until their turn comes.

/// Part of the object of a destructor that may throw.
pub fn keepPart(l: *Lower, r: Ref, ty: Type, v: mangle.Variant, part: u32) Error!void {
    if (!l.quiet or l.guarded) return keepPlace(l, r, ty, v, part);
}
/// The part `keepPart` was last called for is destroyed now.
pub fn forget(l: *Lower, ty: Type) void {
    if ((l.quiet and !l.guarded) or !on(l) or l.unwinding or l.u.types.isRef(ty) or !lower.needsDestroying(l.u, ty)) return;
    l.m.cleanups.len -= 1;
}

// ---- throw ----

pub fn throw(l: *Lower, x: *const Tree) Error!void {
    const m = l.m;
    const ms = l.u.target.msvc();
    if (x.a == none) return raise(l, try ms_eh.nameOf(l, "__cxa_rethrow"), &.{});
    const ty = l.u.tree(x.a).ty.bare();
    const z = try l.measure(ty);
    if (ms and z.alignment > 2 * m.wordSize()) return l.fail("throwing an object with an alignment of more than two addresses is not supported for Visual C++");
    const p = (try l.callNamed(try ms_eh.nameOf(l, "__cxa_allocate_exception"), l.ptrRep(), &.{.{ .v = try l.con(l.ptr, @intCast(z.size)) }}, &.{l.ptrRep()})).v;
    const mark = m.cleanups.len;
    try push(l, .{ .kind = .exception, .p = p });
    try l.initialize(x.a, .{ .ref = .{ .p = p }, .ty = ty });
    finish(l, mark);
    if (ms) return raise(l, try ms_eh.nameOf(l, "__cxa_throw"), &.{ p, try l.addr(try l.global(try ms_eh.thrown(m, ty))) });
    const info = try gen_virtual.infoOf(l, ty);
    var undoer: V = none;
    if (lower.hasDestructor(l.u, ty)) {
        const f = try m.special(l.u.classType(ty).?, .destructor, l.loc);
        undoer = try l.addr(try l.global(try m.functionOf(f, .complete)));
    } else undoer = try l.con(l.ptr, 0);
    return raise(l, "__cxa_throw", &.{ p, info, undoer });
}

// ---- try and catch ----

pub fn tryStatement(l: *Lower, i: u32, x: *const Tree) Error!void {
    const t = try begin(l, i);
    try l.stmt(x.a);
    return end(l, &t);
}

/// The `try` that is the whole body of a constructor or destructor.
pub fn wholeTry(u: *const unit.Unit, body: u32) ?u32 {
    if (body == none or u.tree(body).op != .compound) return null;
    const list = u.list(u.tree(body).b);
    if (list.len != 1 or u.tree(list[0]).op != .try_block or !u.tree(list[0]).flags.alt) return null;
    return list[0];
}

pub const Open = struct { tree: u32, end: B, depth: u32, first: u32 };

/// What follows, until `end`, is guarded by the `try` of tree `i`.
pub fn begin(l: *Lower, i: u32) Error!Open {
    const u = l.u;
    const m = l.m;
    const list = u.list(u.tree(i).b);
    if (l.blocks_open != 0) return l.no(i, "a 'try' within an argument of a function that is given objects by value is not supported on 32-bit Windows");
    const after = try l.newBlock();
    const depth = m.cleanups.len;
    const first = m.catches.len;
    for (list) |h| {
        const d = u.tree(h).a;
        const wants: ?Type = if (d == none) null else if (u.target.msvc()) u.decl(d).ty else u.types.deref(u.decl(d).ty);
        _ = try m.catches.add(.{ .block = try l.newBlock(), .filter = try filterOf(l, wants), .all = d == none });
    }
    const n = try m.tries.add(.{ .first = first, .n = @intCast(list.len) });
    try push(l, .{ .kind = .try_, .n = n, .scope = i });
    l.scope = i;
    l.child = 1;
    return .{ .tree = i, .end = after, .depth = depth, .first = first };
}
pub fn end(l: *Lower, t: *const Open) Error!void {
    const m = l.m;
    const i = t.tree;
    const list = l.u.list(l.u.tree(i).b);
    try l.enter(t.end);
    const reached = m.cleanups.at(t.depth).way != none;
    m.cleanups.len = t.depth;
    // Where nothing throws the handlers are never entered.
    if (reached) for (list, 0..) |h, k| {
        l.scope = i;
        l.child = 2 + @as(u32, @intCast(k));
        l.cur = m.catches.at(t.first + @as(u32, @intCast(k))).block;
        try handler(l, h, l.u.tree(i).flags.alt);
        try l.enter(t.end);
    };
    l.cur = t.end;
}

/// Bytes in front of a thrown object that belong to the unwinder.
fn headerSize(l: *const Lower) i64 {
    if (l.u.target.msvc()) return ms_eh.front;
    if (l.m.format == .coff and l.m.arch != .x86) return 64;
    // ARM's has room for the unwinder's own notes.
    if (l.u.target.eabi()) return 88;
    // LLVM's unwinder fills it up to that with words of 32 bits as well.
    return 32;
}

fn beginCatch(l: *Lower, e: V, noisy: bool) Error!V {
    // `@catch`
    const of_objc = l.u.tree(l.scope).op == .handler and l.u.tree(l.scope).sub == 1;
    const p = (try l.callNamed(if (of_objc) "objc_begin_catch" else try ms_eh.nameOf(l, "__cxa_begin_catch"), l.ptrRep(), &.{.{ .v = e }}, &.{l.ptrRep()})).v;
    try push(l, .{ .kind = .end_catch, .noisy = noisy, .objc = of_objc, .scope = l.scope });
    return p;
}

/// `again`: at the end the exception goes on.
fn handler(l: *Lower, h: u32, again: bool) Error!void {
    const u = l.u;
    const x = u.tree(h).*;
    if (x.loc != 0) l.loc = x.loc;
    l.scope = h;
    l.child = 0;
    const depth = l.m.cleanups.len;
    try ms_member.dropBlocks(l);
    const e = try exception(l);
    if (x.a == none) {
        _ = try beginCatch(l, e, true);
    } else try parameter(l, e, x.a);
    l.child = 1;
    const saved = l.in_handler;
    defer l.in_handler = saved;
    if (again) l.in_handler = l.g.decl != none and u.funcOf(l.g.decl).role == .constructor;
    try l.stmt(x.b);
    if (again) try raise(l, try ms_eh.nameOf(l, "__cxa_rethrow"), &.{});
    return l.leave(depth);
}

/// Gives `d`, what a handler declares, its value. The library knows where in the exception object
/// the part of the wanted type is; of a pointer it gives the pointer itself.
fn parameter(l: *Lower, e: V, d: u32) Error!void {
    const u = l.u;
    const ty = u.decl(d).ty;
    const of = u.types.deref(ty).bare();
    const class = u.classType(of);
    if (u.types.isRef(ty)) {
        const slot = try l.newSlot(8, 8);
        try l.setLocal(d, .{ .pointer = slot });
        var p = try beginCatch(l, e, class != null);
        if (u.types.kind(of) == .pointer) {
            if (u.types.kind(u.types.pointee(of)) == .record) {
                // It may have been changed to one to a base: a variable of its own.
                const own = try l.temp(8, 8);
                try l.store(l.ptr, own, p, false);
                p = try l.addr(own);
            } else p = try l.binc(.add, l.ptr, e, headerSize(l));
        }
        return l.store(l.ptr, try l.slotRef(slot), p, false);
    }
    const z = try l.measure(of);
    const slot = try l.marked(try l.newSlot(z.size, z.alignment), of);
    try l.setLocal(d, .{ .slot = slot });
    const to: lower.LVal = .{ .ref = try l.slotRef(slot), .ty = of };
    if (class) |c| {
        const f = try l.m.special(c, .copy_constructor, u.decl(d).loc);
        if (!u.funcOf(f).trivial) {
            // Copied before it counts as caught: what that throws ends the program.
            const from = (try l.callNamed(try ms_eh.nameOf(l, "__cxa_get_exception_ptr"), l.ptrRep(), &.{.{ .v = e }}, &.{l.ptrRep()})).v;
            const saved = l.unwinding;
            l.unwinding = true;
            defer l.unwinding = saved;
            try gen_object.copyPart(l, false, false, to, .{ .ref = .{ .p = from }, .ty = of }, .complete);
            _ = try beginCatch(l, e, true);
        } else {
            const p = try beginCatch(l, e, true);
            try gen_object.copyPart(l, false, false, to, .{ .ref = .{ .p = p }, .ty = of }, .complete);
        }
        return l.atEnd(slot, of, d);
    }
    const p = try beginCatch(l, e, false);
    if (objc.ownership(u, ty) != null) {
        try gen_arc.hold(l, to.ref, ty, p);
        return l.atEnd(slot, ty, d);
    }
    if (u.types.kind(of) == .pointer) return l.write(of, to.ref, .{ .v = p });
    _ = try l.set(to, try l.get(.{ .ref = .{ .p = p }, .ty = of }));
}

/// Whether a call of function `f` of type `fty` is known not to throw; `f` none: only its type is.
pub fn isQuiet(l: *Lower, f: u32, fty: Type) Error!bool {
    if (f != none) return traits.noThrow(l.p, f);
    return l.u.types.node(fty).flags.noexcept;
}
