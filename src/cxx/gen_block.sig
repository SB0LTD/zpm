//! @zpm/cxx: code for blocks and `__block` variables: blocks.sig. The layout is the one the blocks
//! runtime documents ("Block Implementation Specification").

const std = @import("std");
const base = @import("base.sig");
const opt = @import("opt");
const types = @import("types.sig");
const unit = @import("unit.sig");
const blocks = @import("blocks.sig");
const classes = @import("class.sig");
const records = @import("records.sig");
const lower = @import("lower.sig");
const gen_object = @import("gen_object.sig");
const gen_arc = @import("gen_arc.sig");
const objc = @import("objc.sig");
const gen_unwind = @import("gen_unwind.sig");

const none = base.none;
const Type = types.Type;
const V = opt.ir.V;
const Tree = unit.Tree;
const Lower = lower.Lower;
const Error = lower.Error;
const Ref = lower.Ref;
const LVal = lower.LVal;
const Value = lower.Value;
const at = lower.at;

// ---- the literal ----

/// The value of `^{ }`: the address of the block.
pub fn literal(l: *Lower, x: *const Tree) Error!Value {
    const u = l.u;
    const class = x.a;
    if (blocks.isGlobal(u, class)) return .{ .v = try l.addr(try l.global(try l.m.recordOf(try u.record(.block_literal, class, 0)))) };
    const ty = u.decl(class).ty;
    const z = try l.measure(ty);
    const slot = try l.newSlot(z.size, @max(8, z.alignment));
    const to = try l.slotRef(slot);
    const fields = u.fieldsOf(class);
    try l.store(l.ptr, (try l.field(to, fields[0])).ref, try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.outside("_NSConcreteStackBlock") }), false);
    try l.store(.i32, (try l.field(to, fields[1])).ref, try l.con(.i32, try records.blockFlags(l.m, class, false)), false);
    try l.store(.i32, (try l.field(to, fields[2])).ref, try l.con(.i32, 0), false);
    const invoke = try l.global(try l.m.functionOf(u.classOf(class).call, .plain));
    try l.store(l.ptr, (try l.field(to, fields[3])).ref, try l.addr(invoke), false);
    const descriptor = try l.global(try l.m.recordOf(try u.record(.block_descriptor, class, 0)));
    try l.store(l.ptr, (try l.field(to, fields[4])).ref, try l.addr(descriptor), false);
    const mark = l.m.cleanups.len;
    for (u.list(x.b)[blocks.head_fields..], blocks.head_fields..) |k, i| {
        const p = try l.field(to, u.fieldsOf(class)[i]);
        if ((objc.ownership(u, p.ty) orelse .strong) == .autoreleasing) return l.no(k, "a block cannot capture an '__autoreleasing' variable");
        try l.initialize(k, p);
        try gen_unwind.keepPlace(l, p.ref, p.ty, .complete, 0);
    }
    gen_unwind.finish(l, mark);
    // It lives until the block of statements around it ends.
    try l.later(slot, ty, true);
    return .{ .v = try l.addr(try l.slotRef(slot)) };
}

/// The captures of the block of `class` at `r` end with it.
pub fn drop(l: *Lower, r: Ref, class: u32) Error!void {
    const u = l.u;
    var i = u.classOf(class).nfields;
    while (i > blocks.head_fields) {
        i -= 1;
        const f = u.fieldsOf(class)[i];
        if (!u.types.isRef(u.decl(f).ty)) try l.destroy((try l.field(r, f)).ref, u.decl(f).ty);
    }
}

/// The function that copies the captures of a block, or the one that destroys them: the library
/// has copied the bytes, and calls them with (to, from) or with the block.
pub fn helper(l: *Lower, class: u32, copies: bool) Error!void {
    const u = l.u;
    var s = l.newState(false);
    const first = try l.pointerParameter(&s);
    const second = if (copies) try l.pointerParameter(&s) else none;
    _ = try l.measure(u.decl(class).ty);
    const to: Ref = .{ .p = try l.load(l.ptr, try l.slotRef(first), false) };
    const from: Ref = if (copies) .{ .p = try l.load(l.ptr, try l.slotRef(second), false) } else to;
    for (blocks.head_fields..u.classOf(class).nfields) |i| {
        const f = u.fieldsOf(class)[i];
        const kept = blocks.keptAs(u, f);
        if (kept == .plain) continue;
        const p = try l.field(to, f);
        if (kept == .weak) {
            const v: Value = .{ .v = try l.addr(p.ref) };
            if (copies) {
                _ = try l.callNamed("objc_copyWeak", .none, &.{ v, .{ .v = try l.addr((try l.field(from, f)).ref) } }, &.{ l.ptrRep(), l.ptrRep() });
            } else _ = try l.callNamed("objc_destroyWeak", .none, &.{v}, &.{l.ptrRep()});
            continue;
        }
        if (kept != .class) {
            const flags: Value = .{ .v = try l.con(.i32, kept.flags()) };
            const v: Value = .{ .v = try l.load(l.ptr, (try l.field(from, f)).ref, false) };
            if (copies) {
                _ = try l.callNamed("_Block_object_assign", .none, &.{ .{ .v = try l.addr(p.ref) }, v, flags }, &.{ l.ptrRep(), l.ptrRep(), lower.i32_rep });
            } else _ = try l.callNamed("_Block_object_dispose", .none, &.{ v, flags }, &.{ l.ptrRep(), lower.i32_rep });
            continue;
        }
        if (!copies) {
            try l.destroy(p.ref, p.ty);
            continue;
        }
        const of = u.types.cvOf(p.ty).bare();
        if (u.types.kind(p.ty) == .array) return l.fail("an array of objects in a block is not supported yet");
        const g = try classes.special(l.p, u.classType(of).?, .copy_constructor);
        const source = (try l.field(from, f)).ref;
        if (g == none or u.funcOf(g).deleted) return l.fail("a block captures an object that cannot be copied");
        if (u.funcOf(g).synthesized and u.funcOf(g).trivial) {
            try gen_object.copyObject(l, p.ref, source, of, false);
        } else try l.callMember(g, .complete, try l.addr(p.ref), &.{.{ .x = .{ .v = try l.addr(source) }, .t = try l.abiRep(l.ptrRep(), 0) }});
    }
    return l.returnValue(.none);
}

/// The function a block calls when it is called, `args[0]` being the block.
pub fn invokeOf(l: *Lower, block: V) Error!V {
    return l.load(l.ptr, .{ .p = block, .off = 8 + l.word() }, false);
}

// ---- __block variables ----

/// Where the variable is in its record.
fn placeIn(l: *Lower, d: u32) Error!struct { offset: u32, size: u64, alignment: u32 } {
    const z = try l.measure(l.u.decl(d).ty);
    const al = @max(z.alignment, l.u.decl(d).alignment, l.word());
    // The functions that copy and destroy it stand in front of it.
    const head: u32 = if (objc.isManaged(l.u, l.u.decl(d).ty)) 4 else 2;
    const off = std.mem.alignForward(u32, head * l.word() + 8, al);
    return .{ .offset = off, .size = std.mem.alignForward(u64, off + z.size, al), .alignment = al };
}

/// Begins the variable `d` of this function.
pub fn variable(l: *Lower, d: u32) Error!void {
    const u = l.u;
    const x = u.decl(d).*;
    const z = try placeIn(l, d);
    const slot = try l.newSlot(z.size, z.alignment);
    try l.setLocal(d, .{ .slot = slot });
    const r = try l.slotRef(slot);
    const w = l.word();
    try l.store(l.ptr, r, try l.con(l.ptr, 0), false);
    try l.store(l.ptr, at(r, w), try l.addr(r), false);
    const counted = objc.isManaged(u, x.ty);
    try l.store(.i32, at(r, 2 * w), try l.con(.i32, if (counted) 1 << 25 else 0), false);
    try l.store(.i32, at(r, 2 * w + 4), try l.con(.i32, @intCast(z.size)), false);
    if (counted) {
        try l.store(l.ptr, at(r, 2 * w + 8), try l.addr(try l.global(try l.m.byrefHelper(d, true))), false);
        try l.store(l.ptr, at(r, 3 * w + 8), try l.addr(try l.global(try l.m.byrefHelper(d, false))), false);
        try l.clear(at(r, z.offset), (try l.measure(x.ty)).size);
    }
    // Before its value: that may be made with a block that has it.
    _ = try l.m.cleanups.add(.{ .kind = .byref, .slot = slot, .decl = d, .scope = l.scope, .child = l.child });
    if (x.init == none) return;
    const old = l.beginFull();
    if (u.types.kind(x.ty) != .array and objc.ownership(u, x.ty) != null) {
        try gen_arc.begin(l, x.init, d);
    } else if (l.isObject(x.ty)) {
        try l.initialize(x.init, .{ .ref = at(try l.slotRef(slot), z.offset), .ty = x.ty });
    } else {
        const v = try l.expr(x.init);
        var to = try placeOf(l, d, none);
        to.ty = u.types.unatomic(x.ty).bare();
        _ = try l.set(to, v);
    }
    return l.endFull(old);
}

/// The record of `d`: `record` is a tree with its address, or none in the function that has it.
fn recordRef(l: *Lower, d: u32, record: u32) Error!V {
    if (record != none) return (try l.expr(record)).v;
    const r = try l.localRef(d) orelse return l.fail("this __block variable has no place yet");
    return l.addr(r);
}
/// Where the variable is now.
pub fn placeOf(l: *Lower, d: u32, record: u32) Error!LVal {
    const now = try l.load(l.ptr, .{ .p = try recordRef(l, d, record), .off = l.word() }, false);
    return .{ .ref = .{ .p = now, .off = (try placeIn(l, d)).offset }, .ty = l.u.decl(d).ty };
}
/// What a block keeps of it.
pub fn recordValue(l: *Lower, x: *const Tree) Error!Value {
    return .{ .v = try l.load(l.ptr, .{ .p = try recordRef(l, x.a, x.b), .off = l.word() }, false) };
}
/// Its function ends: blocks that were copied may still have it.
pub fn release(l: *Lower, c: *const lower.Cleanup) Error!void {
    _ = try l.callNamed("_Block_object_dispose", .none, &.{ .{ .v = try l.addr(try l.slotRef(c.slot)) }, .{ .v = try l.con(.i32, 8) } }, &.{ l.ptrRep(), lower.i32_rep });
    // Its own object, if no copy took it along.
    const ty = l.u.decl(c.decl).ty;
    if (objc.isManaged(l.u, ty)) try l.destroy(at(try l.slotRef(c.slot), (try placeIn(l, c.decl)).offset), ty);
}
/// The function that moves the object of `__block` variable `d` to another record, or the one that
/// ends it there.
pub fn variableHelper(l: *Lower, d: u32, copies: bool) Error!void {
    const ty = l.u.decl(d).ty;
    var s = l.newState(false);
    const first = try l.pointerParameter(&s);
    const second = if (copies) try l.pointerParameter(&s) else none;
    const off = (try placeIn(l, d)).offset;
    const to: Ref = .{ .p = try l.load(l.ptr, try l.slotRef(first), false), .off = off };
    if (copies) {
        const from: Ref = .{ .p = try l.load(l.ptr, try l.slotRef(second), false), .off = off };
        try gen_object.copyPart(l, false, true, .{ .ref = to, .ty = ty }, .{ .ref = from, .ty = ty }, .complete);
    } else try l.destroy(to, ty);
    return l.returnValue(.none);
}
