//! @zpm/cxx: pointers to members as Visual C++ has them, as constants and as code; and what is
//! different when functions of classes are called.
//!
//! A pointer to a data member is its place; one to a member function is an address (of a virtual
//! one: of a few instructions that look into the vftable) and how far `this` has to be moved. When
//! the class has virtual bases, an entry of the vbtable says which one is meant. When nothing is
//! known of the class, the pointer also says where the vbptr is.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const classes = @import("class.sig");
const mangle = @import("mangle.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");
const ms_layout = @import("ms_layout.sig");
const ms_vtable = @import("ms_vtable.sig");
const ms_mangle = @import("ms_mangle.sig");

const V = opt.ir.V;
const none = base.none;
const Type = types.Type;
const Error = lower.Error;
const Lower = lower.Lower;
const Module = module.Module;
const Global = module.Global;
const Ref = lower.Ref;
const Value = lower.Value;
const Parts = ms_layout.Parts;
const at = lower.at;

const i32_rep = lower.i32_rep;

pub fn repOf(l: *const Lower, ty: Type) lower.Rep {
    const x: Parts = .of(l.u, ty);
    if (!x.isPlain()) return .mem;
    return if (x.code) l.ptrRep() else i32_rep;
}

// ---- constants ----

/// A pointer to a member whose parts are known.
pub const Known = struct {
    code: ?*Global = null,
    place: i32,
    vbptr: i32 = 0,
    entry: i32 = 0,
};

/// To field or function `d`, or null (none), of type `ty`.
pub fn known(m: *Module, ty: Type, d: u32, loc: u32) Error!Known {
    const u = m.u;
    const x: Parts = .of(u, ty);
    if (d == none) return .{ .place = if (x.code) 0 else ms_layout.nullPlace(u, ty), .entry = if (x.hasEntry()) -1 else 0 };
    const c = u.classType(u.types.memberClass(ty)) orelse return m.fail(loc, "a pointer to a member of this type is not supported yet", none);
    const own = u.memberOf(d).?;
    const off = try lower.baseOffset(u, c, own, loc);
    var r: Known = .{ .place = @intCast(off) };
    if (x.code) {
        if (u.funcOf(d).virtual) {
            const where = try ms_vtable.placeOf(u, d, loc);
            r.code = try virtualCallOf(m, d, where.index);
            if (where.through != none) {
                r.place = @intCast(where.offset);
                r.entry = @intCast(4 * try ms_vtable.entryOf(u, c, where.through, loc));
            } else r.place += @intCast(where.offset);
        } else r.code = try m.functionOf(d, .plain);
        try m.need(r.code.?);
        if (!x.hasPlace() and r.place != 0) return m.fail(loc, "a pointer to a member function of a second base does not fit into its type", none);
    } else {
        try layout.layOut(u, own);
        r.place += @intCast(u.fieldOf(d).offset);
    }
    if (r.entry != 0) {
        if (!x.hasEntry()) return m.fail(loc, "a pointer to a member function of a virtual base does not fit into its type", none);
        r.vbptr = @intCast(ms_layout.vbptrOffset(u, c));
    } else if (x.how == .virtual) r.place -= @intCast(ms_layout.vbptrHolder(u, c));
    return r;
}

/// Writes it at `first` of static data.
pub fn write(m: *Module, bytes: []u8, relocs: *base.List(module.Reloc), first: usize, ty: Type, d: u32, loc: u32) Error!void {
    const x: Parts = .of(m.u, ty);
    const k = try known(m, ty, d, loc);
    if (k.code) |g| _ = try relocs.add(.{ .at = first, .link = g.link, .add = 0 });
    var o = first + x.first(m.wordSize());
    if (x.hasPlace()) {
        m.writeWord(bytes[o..][0..4], k.place);
        o += 4;
    }
    if (x.hasPointerPlace()) {
        m.writeWord(bytes[o..][0..4], k.vbptr);
        o += 4;
    }
    if (x.hasEntry()) m.writeWord(bytes[o..][0..4], k.entry);
}

/// `??_9`: calls the function in place `index` of the vftable `this` begins with.
fn virtualCallOf(m: *Module, d: u32, index: u32) Error!*Global {
    const u = m.u;
    const class = u.memberOf(d).?;
    const how = u.types.conventionOf(u.decl(d).ty, true);
    const local = m.isInternal(class, 0);
    var w: ms_mangle.Mangler = .init(u, m.name_buf);
    const name = try w.virtualCall(class, @as(u64, index) * m.wordSize(), how);
    const link = try m.kept(name);
    if (m.links.get(try u.symbols.intern(link))) |g| return m.globals.at(g);
    return m.add(Module.keyOf(.virtual_call, class, index), .{ .link = link, .name = "", .kind = .function, .what = .virtual_call, .decl = class, .n = index, .binding = if (local) .local else .once, .defined = true });
}
/// Writes its instructions: the arguments stay where they are.
pub fn writeVirtualCall(m: *Module, g: *const Global) Error!void {
    if (m.out == null) return m.fail(0, "a pointer to a virtual function needs an assembler, which is not supported here", none);
    const name = try m.quoted(g.link);
    const off = g.n * m.wordSize();
    try m.linkage(g, name);
    try m.section("", .text, m.o.function_sections, g.link);
    try m.alignTo(16);
    try m.print("{s}:\n", .{name});
    switch (m.arch) {
        .x86_64 => try m.print("\tmovq (%rcx), %rax\n\tjmpq *{d}(%rax)\n", .{off}),
        .x86 => try m.print("\tmovl (%ecx), %eax\n\tjmpl *{d}(%eax)\n", .{off}),
        .aarch64 => {
            if (off > 32760) return m.fail(0, "a class with so many virtual functions is not supported", none);
            try m.print("\tldr x16, [x0]\n\tldr x16, [x16, #{d}]\n\tbr x16\n", .{off});
        },
        else => return error.Unsupported,
    }
}

// ---- values ----

/// The parts in registers; those that the type does not have are 0.
const Fields = struct { code: V = none, place: V, vbptr: V, entry: V };

fn split(l: *Lower, ty: Type, v: Value) Error!Fields {
    const x: Parts = .of(l.u, ty);
    const zero = try l.con(.i32, 0);
    var f: Fields = .{ .place = zero, .vbptr = zero, .entry = zero };
    if (x.isPlain()) {
        if (x.code) f.code = v.v else f.place = v.v;
        return f;
    }
    const r = v.at;
    if (x.code) f.code = try l.load(l.ptr, r, false);
    var o: i64 = x.first(l.word());
    if (x.hasPlace()) {
        f.place = try l.load(.i32, at(r, o), false);
        o += 4;
    }
    if (x.hasPointerPlace()) {
        f.vbptr = try l.load(.i32, at(r, o), false);
        o += 4;
    }
    if (x.hasEntry()) f.entry = try l.load(.i32, at(r, o), false);
    return f;
}
fn join(l: *Lower, ty: Type, f: Fields) Error!Value {
    const x: Parts = .of(l.u, ty);
    if (x.isPlain()) return .{ .v = if (x.code) f.code else f.place };
    const r = try l.temp(24, 8);
    try put(l, r, x, f);
    return .{ .at = r };
}
fn put(l: *Lower, r: Ref, x: Parts, f: Fields) Error!void {
    if (x.code) try l.store(l.ptr, r, f.code, false);
    var o: i64 = x.first(l.word());
    if (x.hasPlace()) {
        try l.store(.i32, at(r, o), f.place, false);
        o += 4;
    }
    if (x.hasPointerPlace()) {
        try l.store(.i32, at(r, o), f.vbptr, false);
        o += 4;
    }
    if (x.hasEntry()) try l.store(.i32, at(r, o), f.entry, false);
}

fn fieldsOf(l: *Lower, ty: Type, d: u32) Error!Fields {
    const k = try known(l.m, ty, d, l.loc);
    return .{
        .code = if (k.code) |g| try l.addr(try l.global(g)) else try l.con(l.ptr, 0),
        .place = try l.con(.i32, k.place),
        .vbptr = try l.con(.i32, k.vbptr),
        .entry = try l.con(.i32, k.entry),
    };
}
/// A pointer to field or function `d`; none: null.
pub fn make(l: *Lower, ty: Type, d: u32) Error!Value {
    return join(l, ty, try fieldsOf(l, ty, d));
}
/// Whether null is not all zeros.
pub fn hasOddNull(u: *const unit.Unit, ty: Type) bool {
    const x: Parts = .of(u, ty);
    return x.hasEntry() or (!x.code and ms_layout.nullPlace(u, ty) != 0);
}
pub fn storeNull(l: *Lower, r: Ref, ty: Type) Error!void {
    return put(l, r, .of(l.u, ty), try fieldsOf(l, ty, none));
}

/// 1 when it is not null.
pub fn isSome(l: *Lower, ty: Type, v: Value) Error!V {
    const x: Parts = .of(l.u, ty);
    const f = try split(l, ty, v);
    if (x.code) return l.cmpc(.ne, l.ptr, f.code, 0);
    const some = try l.cmpc(.ne, .i32, f.place, ms_layout.nullPlace(l.u, ty));
    return if (x.hasEntry()) l.bin(.@"or", .i8, some, try l.cmpc(.ne, .i32, f.entry, -1)) else some;
}

pub fn compare(l: *Lower, ty: Type, a: Value, b: Value, equal: bool) Error!V {
    const x: Parts = .of(l.u, ty);
    const p = try split(l, ty, a);
    const q = try split(l, ty, b);
    var rest = try l.cmp(.eq, .i32, p.place, q.place);
    if (x.hasPointerPlace()) rest = try l.bin(.@"and", .i8, rest, try l.cmp(.eq, .i32, p.vbptr, q.vbptr));
    if (x.hasEntry()) rest = try l.bin(.@"and", .i8, rest, try l.cmp(.eq, .i32, p.entry, q.entry));
    if (x.code) {
        // Of null only the address counts.
        const same = try l.cmp(.eq, l.ptr, p.code, q.code);
        rest = if (x.isPlain()) same else try l.bin(.@"and", .i8, same, try l.bin(.@"or", .i8, rest, try l.cmpc(.eq, l.ptr, p.code, 0)));
    }
    return if (equal) rest else l.cmpc(.eq, .i8, rest, 0);
}

/// `v` as a pointer to a member of another class.
pub fn convert(l: *Lower, v: Value, from: Type, to: Type, reinterpret: bool) Error!Value {
    const u = l.u;
    const x: Parts = .of(u, from);
    const y: Parts = .of(u, to);
    const a = u.classType(u.types.memberClass(from)) orelse return v;
    const b = u.classType(u.types.memberClass(to)) orelse return v;
    if (a == b or (reinterpret and std.meta.eql(x, y))) return v;
    if (reinterpret and !x.isPlain()) return l.fail("this conversion of a pointer to a member changes its size, which is not supported");
    const f = try split(l, from, v);
    const some = try isSome(l, from, v);
    var g = f;
    if (!reinterpret) {
        const off: i32 = @intCast(try lower.baseOffset(u, a, b, l.loc));
        const zero = try l.con(.i32, 0);
        const fixed = try l.cmpc(.eq, .i32, f.entry, 0);
        // How far the class `b` begins in front of `a`.
        var move: i32 = -off;
        if (x.how == .virtual) move += @intCast(ms_layout.vbptrHolder(u, a));
        if (y.how == .virtual) move -= @intCast(ms_layout.vbptrHolder(u, b));
        if (move != 0) g.place = try l.bin(.add, .i32, f.place, if (x.hasEntry()) try l.sel(.i32, fixed, try l.con(.i32, move), zero) else try l.con(.i32, move));
        if (x.hasEntry() and y.hasEntry()) {
            const c = u.classOf(a).*;
            for (0..c.nvbases) |i| {
                const w = u.extra.items[c.vbases + 3 * i];
                const old = 4 * try ms_vtable.entryOf(u, a, w, l.loc);
                if (layout.virtualBase(u, b, w) == null) continue;
                const new = 4 * try ms_vtable.entryOf(u, b, w, l.loc);
                if (old != new) g.entry = try l.sel(.i32, try l.cmpc(.eq, .i32, f.entry, old), try l.con(.i32, new), g.entry);
            }
        } else if (x.hasEntry()) {
            // A class without virtual bases: there is nothing it could mean.
            g.entry = zero;
        }
        if (y.hasPointerPlace()) g.vbptr = try l.sel(.i32, fixed, zero, try l.con(.i32, ms_layout.vbptrOffset(u, b)));
        if (y.how == .single and y.code and off != 0) return l.fail("a pointer to a member function of a second base does not fit into its type");
    }
    // Null stays null.
    const n = try fieldsOf(l, to, none);
    if (y.code) return join(l, to, .{
        .code = f.code,
        .place = try l.sel(.i32, some, g.place, n.place),
        .vbptr = try l.sel(.i32, some, g.vbptr, n.vbptr),
        .entry = try l.sel(.i32, some, g.entry, n.entry),
    });
    return join(l, to, .{
        .place = try l.sel(.i32, some, g.place, n.place),
        .vbptr = try l.sel(.i32, some, g.vbptr, n.vbptr),
        .entry = try l.sel(.i32, some, g.entry, n.entry),
    });
}

fn wide(l: *Lower, v: V) Error!V {
    return if (l.ptr == .i32) v else l.conv(.sext, l.ptr, .i32, v);
}

/// The object at `o` as the one the pointer counts its place from.
fn towards(l: *Lower, ty: Type, x: Parts, f: Fields, o: V) Error!V {
    const u = l.u;
    if (!x.hasEntry()) return o;
    if (!x.hasPointerPlace()) {
        const d = u.classType(u.types.memberClass(ty)).?;
        const p = try l.binc(.add, l.ptr, o, ms_layout.vbptrOffset(u, d));
        return viaTable(l, p, f.entry);
    }
    const slot = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(slot), o, false);
    const yes = try l.newBlock();
    const end = try l.newBlock();
    try l.branch(try l.cmpc(.ne, .i32, f.entry, 0), yes, end, 0);
    l.cur = yes;
    try l.store(l.ptr, try l.slotRef(slot), try viaTable(l, try l.bin(.add, l.ptr, o, try wide(l, f.vbptr)), f.entry), false);
    try l.enter(end);
    return l.load(l.ptr, try l.slotRef(slot), false);
}
/// What entry (in bytes) `entry` of the vbtable that the vbptr at `p` leads to says.
fn viaTable(l: *Lower, p: V, entry: V) Error!V {
    const t = try l.load(l.ptr, .{ .p = p }, false);
    const off = try l.load(.i32, .{ .p = try l.bin(.add, l.ptr, t, try wide(l, entry)) }, false);
    return l.bin(.add, l.ptr, p, try wide(l, off));
}

/// The data member `v`, of type `ty`, of the object at `o`.
pub fn place(l: *Lower, o: V, ty: Type, v: Value) Error!Ref {
    const f = try split(l, ty, v);
    const p = try towards(l, ty, .of(l.u, ty), f, o);
    return .{ .p = try l.bin(.add, l.ptr, p, try wide(l, f.place)) };
}
/// The object and the address of the function for `(o.*v)(...)`.
pub fn function(l: *Lower, o: V, ty: Type, v: Value) Error![2]V {
    const x: Parts = .of(l.u, ty);
    const f = try split(l, ty, v);
    const p = try towards(l, ty, x, f, o);
    return .{ if (x.hasPlace()) try l.bin(.add, l.ptr, p, try wide(l, f.place)) else p, f.code };
}

// ---- arguments and results ----

/// Whether an argument of a class is passed by its address: it cannot be copied as bytes. One of a
/// register's size can be, even when it has a destructor; the function called has the copy then.
pub fn byAddress(l: *Lower, ty: Type) Error!bool {
    return l.m.arch != .x86 and try isIndirect(l, ty);
}
/// 32-bit x86: an argument of such a class is made right where the function looks for it, among the
/// arguments on the stack. Nobody can move it there.
pub fn inPlace(l: *Lower, ty: Type) Error!bool {
    return l.m.arch == .x86 and l.u.target.msvc() and !l.u.types.isRef(ty) and try isIndirect(l, ty);
}
pub fn anyInPlace(l: *Lower, params: []const u32) Error!bool {
    for (params) |p| if (try inPlace(l, l.u.decl(p).ty)) return true;
    return false;
}

/// The memory for the arguments of a call that has some of those. It is taken from the stack before
/// the first argument is computed; the stack begins there when the function is called, and is what
/// it was behind the call.
pub const Block = struct {
    p: V,
    saved: V,
    outermost: bool,
};
/// `offs`: for each argument in `tys` where it lies if it is made there.
pub fn block(l: *Lower, fty: Type, is_method: bool, tys: []const Type, named: usize, offs: []?u32) Error!?Block {
    const u = l.u;
    for (tys) |ty| {
        if (try inPlace(l, ty)) break;
    } else return null;
    try l.convention(fty, is_method);
    var s = l.newState(u.types.node(fty).flags.variadic);
    l.how = .usual;
    const pointer = try l.abiRep(l.ptrRep(), 0);
    const result = u.types.node(fty).a;
    const r: lower.Result = if (u.types.kind(result) == .void) .{ .rep = .none, .t = try l.abiRep(.none, 0) } else try l.resultFor(result, is_method);
    if (r.hidden == .usual) _ = s.ret(r.t) else if (r.hidden == .first) _ = s.arg(pointer, true);
    if (is_method) _ = s.arg(pointer, true);
    if (r.hidden == .second) _ = s.arg(pointer, true);
    for (tys, offs, 0..) |ty, *off, i| {
        const pass = s.arg(if (u.types.isRef(ty)) pointer else try l.abiType(ty, false), i < named);
        off.* = null;
        if (!try inPlace(l, ty)) continue;
        if (pass.kind != .stack) return l.fail("an object by value as an argument of such a function is not supported");
        off.* = @as(opt.ir.Loc, @bitCast(pass.parts[0].loc)).n;
    }
    const saved = try l.stackPointer();
    const outermost = l.blocks_open == 0;
    if (outermost) {
        if (l.pending == base.none) l.pending = try l.zeroedSlot();
        try l.store(l.ptr, try l.slotRef(l.pending), saved, false);
    }
    l.blocks_open += 1;
    // Room for what a constructor is given behind the arguments.
    return .{ .p = try l.allocate(try l.con(l.ptr, s.stack + 8), 4), .saved = saved, .outermost = outermost };
}
/// The stack is what it was before `b`.
pub fn endBlock(l: *Lower, b: *const Block) Error!void {
    l.blocks_open -= 1;
    try l.setStack(b.saved);
    if (b.outermost) try l.store(l.ptr, try l.slotRef(l.pending), try l.con(l.ptr, 0), false);
}
/// Where a handler begins: a call whose arguments were being computed will not be made any more.
pub fn dropBlocks(l: *Lower) Error!void {
    if (l.pending == base.none) return;
    const to = try l.slotRef(l.pending);
    const p = try l.load(l.ptr, to, false);
    const some = try l.newBlock();
    const go = try l.newBlock();
    try l.branch(try l.cmpc(.ne, l.ptr, p, 0), some, go, 0);
    l.cur = some;
    try l.setStack(p);
    try l.store(l.ptr, to, try l.con(l.ptr, 0), false);
    try l.enter(go);
}
/// The call itself: what is on the stack is stored in `b`, and the stack begins there. Gives the
/// text that calls `sym` or `target`.
pub fn callIn(l: *Lower, b: *const Block, list: *base.List([2]u32), sym: u32, target: V) Error!u32 {
    var n: u32 = 0;
    for (list.slice()) |x| {
        const loc: opt.ir.Loc = @bitCast(x[1]);
        if (loc.kind == .stack) {
            try l.store(l.f.typeOf(x[0]), .{ .p = b.p, .off = loc.n }, x[0], false);
            continue;
        }
        if (loc.kind == .gp and loc.n != 1 and loc.n != 2) return error.Unsupported;
        list.items[n] = x;
        n += 1;
    }
    list.len = n;
    _ = try list.add(.{ b.p, opt.ir.Loc.gp(0) });
    // By its address, so that the function is seen to be used.
    _ = try list.add(.{ if (sym != base.none) try l.add(.{ .op = .sym, .ty = l.ptr, .aux = sym }) else target, opt.ir.Loc.gp(3) });
    return l.m.blob("\tmovl %esp, %edi\n\tmovl %eax, %esp\n\tcalll *%ebx\n\tmovl %edi, %esp\n");
}
/// The function goes on at `g` by a jump, with its own arguments but another object.
pub fn jumpTo(l: *Lower, g: *Global, self: V) Error!void {
    var s = l.newState(false);
    s = .init(abiFor(l.abi, l.u.types.conventionOf(l.u.decl(g.decl).ty, true)), false);
    var loc = s.arg(try l.abiRep(l.ptrRep(), 0), true).parts[0].loc;
    const x: opt.ir.Loc = @bitCast(loc);
    if (x.kind == .stack) {
        try l.store(l.ptr, .{ .p = try l.incoming(), .off = 8 + @as(i64, x.n) }, self, false);
        loc = opt.ir.Loc.gp(1);
    }
    const to = try l.addr(try l.global(g));
    const e = try l.f.newExtra(5);
    l.f.extra[e..][0..5].* = .{ 2, self, loc, to, opt.x86_32.tail };
    _ = try l.add(.{ .op = .ret, .aux = e, .imm = 2 });
    l.cur = try l.newBlock();
}
fn isIndirect(l: *Lower, ty: Type) Error!bool {
    const u = l.u;
    const c = u.classType(ty) orelse return false;
    const f = try classes.special(l.p, c, .copy_constructor);
    if (f == none or u.funcOf(f).deleted or !u.funcOf(f).trivial) return true;
    if (u.classOf(c).trivial_destructor) return false;
    return try l.sizeOf(ty) > @as(u64, if (l.abi == .win_arm64) 16 else l.word());
}

/// How a function gives back an object: like C, or at an address that is its first argument, or the
/// one behind `this`.
pub const Hidden = enum { usual, first, second };

pub fn resultPlace(l: *Lower, ty: Type, is_method: bool) Error!Hidden {
    const u = l.u;
    const c = u.classType(ty) orelse return .usual;
    if (is_method) return .second;
    _ = try l.measure(ty);
    if (try isIndirect(l, ty) or !u.classOf(c).trivial_destructor) return .first;
    if (l.abi == .win_arm64 and try isUniform(l, ty)) return .usual;
    return if (isPlain(u, c)) .usual else .first;
}
/// An aggregate of C++14 that is assigned as bytes and has no constructor of the program.
fn isPlain(u: *const unit.Unit, c: u32) bool {
    const x = u.classOf(c);
    if (x.nbases != 0 or x.polymorphic) return false;
    for (u.fieldsOf(c)) |f| if (u.decl(f).flags.access != .public) return false;
    var f = u.scope(u.decl(c).inner).first;
    while (f != none) : (f = u.decl(f).sibling) {
        if (u.decl(f).kind == .template) {
            const p = u.templateOf(f).pattern;
            if (p != none and u.decl(p).kind == .function and u.funcOf(p).role == .constructor) return false;
        }
        if (u.decl(f).kind != .function) continue;
        const y = u.funcOf(f);
        if (y.role == .constructor and !y.implicit and !y.defaulted and !y.deleted) return false;
        if (y.role == .operator and y.op == .equal and !y.trivial and classes.isCopyLike(u, f)) return false;
    }
    return true;
}
/// ARM64: up to four floats of one type that travel in float registers, by the rules Visual C++ has
/// for classes.
pub fn isUniform(l: *Lower, ty: Type) Error!bool {
    const u = l.u;
    const c = u.classType(ty) orelse return true;
    const x = u.classOf(c);
    if (x.empty or x.polymorphic or !x.trivial_destructor) return false;
    for ([_]classes.Which{ .default_constructor, .copy_assignment }) |w| {
        const f = try classes.special(l.p, c, w);
        if (f != none and !u.funcOf(f).trivial) return false;
    }
    for (u.basesOf(c)) |b| if (try l.isEmpty(b.ty) or !try isUniform(l, b.ty)) return false;
    for (u.fieldsOf(c)) |f| {
        const e = u.types.cvOf(u.decl(f).ty);
        if (u.classType(e) != null and (try l.isEmpty(e.bare()) or !try isUniform(l, e.bare()))) return false;
    }
    var kinds: Floats = .{};
    try floats(l, ty, &kinds);
    return kinds.good and kinds.n >= 1 and kinds.n <= 4;
}
const Floats = struct { ty: ?Type = null, n: u64 = 0, good: bool = true };
fn floats(l: *Lower, ty: Type, x: *Floats) Error!void {
    const u = l.u;
    switch (u.types.kind(ty)) {
        .array => {
            var y = x.*;
            y.n = 0;
            try floats(l, u.types.node(ty).a.bare(), &y);
            x.* = .{ .ty = y.ty, .n = x.n +| y.n *| u.types.arrayLen(ty), .good = y.good };
        },
        .record => {
            const c = u.classType(ty).?;
            const is_union = u.classOf(c).key == .@"union";
            for (u.basesOf(c)) |b| try floats(l, b.ty.bare(), x);
            const n = x.n;
            var most = n;
            for (u.fieldsOf(c)) |f| {
                if (is_union) x.n = n;
                try floats(l, u.decl(f).ty.bare(), x);
                most = @max(most, x.n);
            }
            x.n = most;
        },
        .float, .double, .ldouble, .vector => {
            const t = if (u.types.kind(ty) == .ldouble) Type.basic(.double) else ty.bare();
            if (x.ty) |y| {
                if (y != t) x.good = false;
            } else x.ty = t;
            x.n += 1;
        },
        else => x.good = false,
    }
}

/// What `resultPlace` says as `Lower.resultFor` wants it; null: like C.
pub fn hiddenResult(l: *Lower, ty: Type, is_method: bool) Error!?lower.Result {
    const hidden = try resultPlace(l, ty, is_method);
    if (hidden == .usual) return null;
    const z = try l.measure(ty);
    const leaf = try l.m.work.take(opt.cabi.Leaf, 1);
    leaf[0] = .{ .off = 0, .size = l.word(), .kind = .int };
    const size = std.math.cast(u32, z.size) orelse return error.Unsupported;
    return .{ .rep = .mem, .t = .{ .size = size, .alignment = z.alignment, .aggregate = true, .leaves = leaf }, .by_address = true, .hidden = hidden };
}

/// `Lower.call` for a function with result `r`: when that is hidden, its address is one more
/// argument. The address comes back as well, which nobody needs.
pub fn call(l: *Lower, target: lower.Target, vararg: bool, r: *const lower.Result, args: []const lower.Arg, noreturn_: bool, into: ?Ref) Error!Value {
    if (r.hidden == .usual) return l.call(target, vararg, r.rep, r.t, args, noreturn_, into);
    const to = into orelse try l.temp(@max(1, r.t.size), r.t.alignment);
    const all = try l.m.work.take(lower.Arg, args.len + 1);
    const n: usize = @intFromBool(r.hidden == .second);
    @memcpy(all[0..n], args[0..n]);
    all[n] = .{ .x = .{ .v = try l.addr(to) }, .t = try l.abiRep(l.ptrRep(), 0) };
    @memcpy(all[n + 1 ..], args[n..]);
    _ = try l.call(target, vararg, .none, try l.abiRep(.none, 0), all, noreturn_, null);
    return .{ .at = to };
}

/// `Lower.abi` for a function that is called in this way.
pub fn abiFor(abi: opt.cabi.Abi, how: types.Convention) opt.cabi.Abi {
    return switch (how) {
        .usual => abi,
        .cdecl => abi.with(.cdecl),
        .stdcall => abi.with(.stdcall),
        .fastcall, .vectorcall => abi.with(.fastcall),
        .thiscall => abi.with(.thiscall),
        .ms_abi => .win64,
        .sysv_abi => .sysv,
        .aapcs => .aapcs,
        // `newState` says how many registers.
        .regparm1, .regparm2, .regparm3 => abi.with(.cdecl),
        // The same places for arguments.
        .vector_pcs, .sve_pcs => abi,
    };
}
/// `__vectorcall` is like the usual way on x86-64 as long as no float or vector is behind the first
/// four parameters and no class of them is there. Anything else is refused.
pub fn checkConvention(l: *Lower, fty: Type, is_method: bool) Error!void {
    const t = &l.u.types;
    const how = t.conventionOf(fty, is_method);
    if (how == .aapcs and l.abi == .aapcs_vfp) {
        const soft = "a function with pcs(\"aapcs\") that takes or gives floats is not supported";
        for (0..t.params_of(fty).len + 1) |i| {
            const x = if (i == 0) t.node(fty).a else t.params_of(fty)[i - 1];
            if (t.kind(x) == .complex or try isFloating(l, x, true)) return l.fail(soft);
        }
    }
    if (how != .vectorcall) return;
    const no = "a function with '__vectorcall' that is given floats or vectors in more registers than others is not supported";
    if (l.abi != .win64) return l.fail(no);
    const ps = t.params_of(fty);
    for (ps, @intFromBool(is_method)..) |p, i| if (try isFloating(l, p, i >= 4)) return l.fail(no);
    if (try isFloating(l, t.node(fty).a, false)) return l.fail(no);
}
fn isFloating(l: *Lower, ty: Type, scalar: bool) Error!bool {
    const t = &l.u.types;
    if (t.isRef(ty)) return false;
    return switch (t.kind(ty)) {
        .vector => true,
        .float, .double, .ldouble => scalar,
        .record => blk: {
            var x: Floats = .{};
            try floats(l, ty.bare(), &x);
            break :blk x.good and x.n >= 1 and x.n <= 4;
        },
        else => false,
    };
}
