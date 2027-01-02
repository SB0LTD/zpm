//! @zpm/cxx: expressions of a checked tree as IR. `expr` gives a value, `place` where an lvalue
//! is; an object of a class is made where it is wanted (gen_object.sig), here in a temporary.
//! The functions are methods of `Lower`.
//!
//! gen_virtual.sig has what needs a vtable, vectors.sig vectors and complex numbers.
//!
//! Not done, with an error at its place: statements as expressions.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lambdas = @import("lambda.sig");
const layout = @import("layout.sig");
const features = @import("features.sig");
const classes = @import("class.sig");
const exprs = @import("expr.sig");
const constant = @import("constant.sig");
const lower = @import("lower.sig");
const gen_object = @import("gen_object.sig");
const gen_virtual = @import("gen_virtual.sig");
const gen_unwind = @import("gen_unwind.sig");
const ms_gen = @import("ms_gen.sig");
const ms_member = @import("ms_member.sig");
const ms_intrinsics = @import("ms_intrinsics.sig");
const vtable = @import("vtable.sig");
const variadic = @import("variadic.sig");
const atomics = @import("atomics.sig");
const builtins = @import("builtins.sig");
const overflow = @import("overflow.sig");
const vectors = @import("vectors.sig");
const twin = @import("twin.sig");
const x86_vectors = @import("x86_vectors.sig");
const gen_stmt = @import("gen_stmt.sig");
const gen_coroutine = @import("gen_coroutine.sig");
const gen_block = @import("gen_block.sig");
const gen_arc = @import("gen_arc.sig");
const objc = @import("objc.sig");
const blocks = @import("blocks.sig");
const bindings = @import("bindings.sig");
const recipes = @import("recipes.sig");
const sve = @import("sve.sig");
const ubsan = @import("ubsan.sig");
const registers = @import("registers.sig");
const state = @import("state_builtins.sig");
const cpu = @import("cpu.sig");

const ir = opt.ir;
const cabi = opt.cabi;
const V = ir.V;
const B = ir.B;
const Ty = ir.Ty;
const Loc = ir.Loc;
const none = base.none;
const Type = types.Type;
const Tree = unit.Tree;
const Kind = lex.Kind;
const Lower = lower.Lower;
const Error = lower.Error;
const Rep = lower.Rep;
const Int = lower.Int;
const Ref = lower.Ref;
const Value = lower.Value;
const LVal = lower.LVal;
const Arg = lower.Arg;
const at = lower.at;
const i32_rep = lower.i32_rep;
const bpf_calls = @import("bpf_calls.sig");
const mem_calls = @import("mem_calls.sig");

fn enterTree(l: *Lower, i: u32) Error!Tree {
    const x = l.u.tree(i).*;
    if (x.loc != 0) l.loc = x.loc;
    if (x.flags.dependent) return l.no(i, "this depends on a template parameter");
    return x;
}

// ---- values ----

/// The value of the lvalue `i`, which the program asks for.
fn readAt(l: *Lower, i: u32) Error!Value {
    const p = try l.place(i);
    try ubsan.reach(l, i, .load, p);
    const v = try l.get(p);
    try ubsan.loaded(l, p, v);
    return v;
}

/// The value of a prvalue; of an object the temporary it was made in.
pub fn expr(l: *Lower, i: u32) Error!Value {
    const u = l.u;
    const x = try enterTree(l, i);
    if (x.category != .prvalue) return readAt(l, i);
    if (l.isObject(x.ty) and x.op != .paren) return .{ .at = (try l.place(i)).ref };
    switch (x.op) {
        .int => return integer(l, x.ty, exprs.integerOf(&x)),
        .real => return real(l, x.ty, u.reals.at(x.a).*),
        .null_ptr => return .{ .v = try l.con(l.ptr, 0) },
        .this => return .{ .v = try l.this() },
        .paren => return l.expr(x.a),
        .default_arg => return l.expr(u.decl(x.a).init),
        .unary => return unary(l, i, &x),
        .postfix => {
            const up = x.sub == @backingInt(Kind.plus_plus);
            if (u.types.kind(u.tree(x.a).ty) == .atomic) return (try atomicStep(l, try l.place(x.a), up)).old;
            const p = try l.place(x.a);
            try ubsan.reach(l, x.a, .store, p);
            if (x.loc != 0) l.loc = x.loc;
            return (try step(l, p, up)).old;
        },
        // Of an _Atomic object the new value.
        .assign => return atomicAssign(l, i, &x),
        .braced => if (vectors.isWide(&u.types, x.ty)) return vectors.listCode(l, &x) else return l.no(i, "code for this expression is not supported yet"),
        .index => return vectors.elementOf(l, &x),
        .binary => return binary(l, i, &x),
        .conditional => return conditional(l, &x),
        .cast => return try gen_arc.cast(l, i, &x) orelse cast(l, i, &x),
        .call => return if (gen_arc.isCounted(l, x.ty)) gen_arc.kept(l, i) else call(l, i, &x, null),
        // Of type void: nothing.
        .construct => return .none,
        .new => return gen_object.new(l, i, &x),
        .delete => {
            try gen_object.delete(l, &x);
            return .none;
        },
        .pseudo_destroy => {
            try l.discard(x.a);
            return .none;
        },
        .throw => {
            try gen_unwind.throw(l, &x);
            return .none;
        },
        .va_arg => return variadic.next(l, i, &x),
        .block_literal => return gen_block.literal(l, &x),
        .byref_record => return gen_block.recordValue(l, &x),
        .record => {
            const rec = u.records.at(x.a).*;
            if (rec.kind == .library) return .{ .v = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.outside(u.text(rec.a)) }) };
            return .{ .v = try l.addr(try l.global(try l.m.recordOf(x.a))) };
        },
        .label_address => return .{ .v = try l.con(l.ptr, l.u.decl(x.a).x) },
        .co_await => return l.expr(try gen_coroutine.wait(l, &x)),
        .statement_expr => {
            if (x.a != none and gen_arc.isCounted(l, x.ty)) return gen_arc.kept(l, i);
            const w = try gen_stmt.enter(l, i, &x);
            var v: Value = .none;
            if (x.a != none) if (u.types.kind(x.ty) == .void) try l.discard(x.a) else {
                v = try l.expr(x.a);
            };
            try gen_stmt.exit(l, &w);
            return v;
        },
        else => return l.no(i, "code for this expression is not supported yet"),
    }
}

pub fn integer(l: *Lower, ty: Type, v: u128) Error!Value {
    const low: i64 = @bitCast(@as(u64, @truncate(v)));
    if (l.u.target.msvc() and l.u.types.kind(ty) == .member_ptr) return ms_member.make(l, ty, none);
    return switch (l.repOf(ty)) {
        .int => |n| .{ .v = try l.con(n.ty, low) },
        .wide => .{ .pair = .{ try l.con(.i64, low), try l.con(.i64, @bitCast(@as(u64, @truncate(v >> 64)))) } },
        // 0 as a null pointer to member function.
        .mem => .{ .at = try nullFunction(l) },
        else => error.Unsupported,
    };
}
pub fn real(l: *Lower, ty: Type, v: f128) Error!Value {
    var b: [16]u8 = @splat(0);
    l.m.realBytes(&b, ty, v);
    switch (l.repOf(ty)) {
        .flt => |t| return .{ .v = try l.floatCon(t, if (t == .f32) std.mem.readInt(u32, b[0..4], .little) else std.mem.readInt(u64, b[0..8], .little)) },
        .half => return .{ .v = try l.con(.i16, std.mem.readInt(i16, b[0..2], .little)) },
        .x87, .quad, .twin => {
            const size: usize = if (l.repOf(ty) == .x87 and l.isBig()) 12 else 16;
            l.m.ordered(b[0..size]);
            return .{ .at = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.constant(b[0..size], 16) }) } };
        },
        else => return error.Unsupported,
    }
}

/// What the constant evaluation found; null for what is better computed.
fn known(l: *Lower, v: constant.Value, ty: Type) Error!?Value {
    switch (v) {
        .int => |n| return try integer(l, ty, @bitCast(n)),
        .real => |n| return try real(l, ty, n),
        .address => |a| {
            if (l.u.types.kind(ty) == .member_ptr) return null;
            if (a.isNull()) return .{ .v = try l.con(l.ptr, a.offset) };
            if (a.base == .type_info and a.offset == 0) return .{ .v = try gen_virtual.infoOf(l, .of(a.x)) };
            const g = switch (a.base) {
                .decl => if (l.u.decl(a.x).kind == .variable and !lower.isAutomatic(l.u, a.x)) try l.m.variableOf(a.x) else return null,
                .object => try l.m.objectOf(a.x),
                else => return null,
            };
            return .{ .v = try l.addr(at(try l.global(g), a.offset)) };
        },
        .nothing => return null,
    }
}

/// Evaluates it for what it does.
pub fn discard(l: *Lower, i: u32) Error!void {
    const x = try enterTree(l, i);
    switch (x.op) {
        .paren => return l.discard(x.a),
        .name, .int, .real, .null_ptr, .this, .string, .nothing => return,
        .member => {
            // Only the way there may do something.
            if (x.flags.arrow) _ = try l.expr(x.a) else try l.discard(x.a);
            return;
        },
        .binary => if (x.sub == @backingInt(Kind.comma)) {
            try l.discard(x.a);
            return l.discard(x.b);
        },
        .conditional => {
            const yes = try l.newBlock();
            const other = try l.newBlock();
            const end = try l.newBlock();
            try l.cond(x.a, yes, other);
            l.full.conditional += 1;
            l.cur = yes;
            try l.discard(x.b);
            try l.enter(end);
            l.cur = other;
            try l.discard(x.c);
            l.full.conditional -= 1;
            return l.enter(end);
        },
        .call => if (x.category == .prvalue and gen_arc.isCounted(l, x.ty)) return gen_arc.unused(l, i, &x),
        else => {},
    }
    if (x.category != .prvalue) {
        const p = try l.place(i);
        if (p.ty.is_volatile and !l.isObject(p.ty) and l.u.types.kind(p.ty) != .func) _ = try l.get(p);
        return;
    }
    _ = try l.expr(i);
}

// ---- places ----

/// The address of what an lvalue names, or of the temporary a prvalue is made in.
pub fn address(l: *Lower, i: u32) Error!V {
    return l.addr(try addressed(l, i));
}
/// The same, with what is known about its alignment.
pub fn addressed(l: *Lower, i: u32) Error!Ref {
    const p = try l.place(i);
    if (p.bits != null) return l.no(i, "a bit-field has no address");
    if (p.register != none) return l.no(i, "a register has no address");
    return p.ref;
}

/// What the object that tree `i` names is a multiple of, if its members say less than its type; as
/// `Ref.loose`, and looked for without making code.
fn looseAt(l: *Lower, i: u32) Error!u32 {
    if (!l.m.o.strict_align and !l.m.arch.isArm()) return 0;
    const u = l.u;
    const x = u.tree(i).*;
    var r: Ref = .{ .p = none, .loose = x.ty.loose.bytes() };
    switch (x.op) {
        .paren => return looseAt(l, x.a),
        // The same object, as a base or with other qualifiers.
        .cast => if (x.category != .prvalue and u.tree(x.a).category != .prvalue) {
            const inside = try looseAt(l, x.a);
            if (inside != 0) r = l.placed(r, inside);
        },
        .member => {
            if (u.decl(x.b).kind != .field or u.types.isRef(u.decl(x.b).ty)) return r.loose;
            const around = if (x.flags.arrow) try looseBehind(l, x.a) else try looseAt(l, x.a);
            if (around != 0) r = l.placed(r, around);
            const class = u.memberOf(x.b).?;
            const c = u.classOf(class);
            if (c.objc != none) return r.loose;
            try layout.layOut(u, class);
            r = inPacked(l, c.is_packed or c.pack != 0, c.full_align, r, u.fieldOf(x.b).offset);
        },
        .unary => if (x.sub == @backingInt(Kind.star)) {
            const behind = try looseBehind(l, x.a);
            if (behind != 0) r = l.placed(r, behind);
        },
        else => {},
    }
    return r.loose;
}
/// The same for what the pointer `i` points to: its type, or an array that became one.
fn looseBehind(l: *Lower, i: u32) Error!u32 {
    if (!l.m.o.strict_align and !l.m.arch.isArm()) return 0;
    const u = l.u;
    const t = &u.types;
    const said = if (t.kind(u.tree(i).ty) == .pointer) t.pointee(u.tree(i).ty).loose.bytes() else 0;
    var e = i;
    while (true) {
        const x = u.tree(e).*;
        switch (x.op) {
            .paren => e = x.a,
            .cast => {
                const from = u.tree(x.a).ty;
                if (t.kind(from) != .array or t.kind(x.ty) != .pointer or !t.node(from).a.sameBare(t.pointee(x.ty))) return said;
                const own = try looseAt(l, x.a);
                return if (own == 0) said else l.placed(.{ .p = none, .loose = said }, own).loose;
            },
            .binary => {
                if (x.sub != @backingInt(Kind.plus) and x.sub != @backingInt(Kind.minus)) return said;
                e = if (t.kind(u.tree(x.a).ty) == .pointer) x.a else x.b;
                if (t.kind(u.tree(e).ty) != .pointer) return said;
            },
            else => return said,
        }
    }
}

/// Where an lvalue is, or the temporary a prvalue is made in.
pub fn place(l: *Lower, i: u32) Error!LVal {
    var p = try placeOf(l, i);
    if (p.ty.loose != .none and p.register == none) p.ref = l.placed(p.ref, p.ty.loose.bytes());
    return p;
}
fn placeOf(l: *Lower, i: u32) Error!LVal {
    const u = l.u;
    const edge = l.edge;
    l.edge = false;
    const x = try enterTree(l, i);
    switch (x.op) {
        .paren => return l.place(x.a),
        .default_arg => return l.place(u.decl(x.a).init),
        else => {},
    }
    if (x.category == .prvalue) {
        if (!l.isObject(x.ty)) return .{ .ref = try l.inMemory(x.ty, try l.expr(i)), .ty = x.ty };
        const r = try gen_object.room(l, i, x.ty);
        try l.make(i, r.ref, x.ty);
        try gen_object.made(l, r);
        return .{ .ref = r.ref, .ty = x.ty };
    }
    switch (x.op) {
        .string => return .{ .ref = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.string(i) }) }, .ty = x.ty },
        .name => return named(l, i, x.a, x.ty),
        .member => {
            if (u.decl(x.b).kind != .field) {
                try l.discard(x.a);
                return named(l, i, x.b, x.ty);
            }
            const o: Ref = if (x.flags.arrow) .{ .p = (try l.expr(x.a)).v, .loose = try looseBehind(l, x.a) } else (try l.place(x.a)).ref;
            if (!l.san.on.empty()) try ubsan.object(l, x.a, x.flags.arrow, .member_access, try l.addr(o));
            return through(l, try l.field(o, x.b), x.ty);
        },
        .unary => switch (@as(Kind, @fromBackingInt(x.sub))) {
            .star => {
                var e = x.a;
                while (u.tree(e).op == .paren) e = u.tree(e).a;
                l.used = !edge and u.tree(e).op == .binary and u.tree(e).category == .prvalue;
                return .{ .ref = .{ .p = (try l.expr(x.a)).v, .loose = try looseBehind(l, x.a) }, .ty = x.ty };
            },
            .plus_plus, .minus_minus => {
                const p = try l.place(x.a);
                try ubsan.reach(l, x.a, .store, p);
                if (x.loc != 0) l.loc = x.loc;
                _ = try step(l, p, x.sub == @backingInt(Kind.plus_plus));
                return p;
            },
            .kw___real__, .kw___imag__ => return vectors.halfAt(l, &x, (try l.place(x.a)).ref),
            else => {},
        },
        .assign => return assign(l, i, &x),
        .index => return vectors.elementAt(l, &x, (try l.place(x.a)).ref),
        .byref => return gen_block.placeOf(l, x.a, x.b),
        .compound_literal => {
            const v = u.decl(x.a).*;
            if (!v.flags.static) {
                const ends = lower.needsDestroying(u, v.ty);
                if (ends and !objc.isManaged(u, v.ty)) return l.no(i, "a compound literal whose object has to be destroyed is not supported");
                if (ends) {
                    // It lives as long as the block around it.
                    const z = try l.measure(v.ty);
                    const slot = try l.newSlot(z.size, z.alignment);
                    try l.setLocal(x.a, .{ .slot = slot });
                    try l.initialize(v.init, .{ .ref = try l.slotRef(slot), .ty = v.ty });
                    try l.later(slot, v.ty, true);
                    return named(l, i, x.a, x.ty);
                }
                if (try l.localRef(x.a) == null) {
                    const z = try l.measure(v.ty);
                    try l.setLocal(x.a, .{ .slot = try l.newSlot(z.size, z.alignment) });
                }
                try l.initialize(v.init, .{ .ref = (try l.localRef(x.a)).?, .ty = v.ty });
            }
            return named(l, i, x.a, x.ty);
        },
        .cast => {
            const kind: unit.CastKind = @fromBackingInt(x.sub);
            if (kind == .dynamic) return .{ .ref = .{ .p = try gen_virtual.dynamicCast(l, &x) }, .ty = x.ty };
            var p = try l.place(x.a);
            if (kind != .reinterpret) if (try gen_virtual.differ(l, p.ty, x.ty)) |c| {
                p.ref = try gen_virtual.related(l, p.ref, c[0], c[1]);
            };
            if (kind != .reinterpret and !l.san.on.empty()) try ubsan.downcast(l, i, false, try l.addr(p.ref), p.ty, x.ty);
            p.ty = x.ty;
            return p;
        },
        .materialize => {
            const ty = u.tree(x.a).ty;
            const r = try gen_object.room(l, i, ty);
            try l.initialize(x.a, .{ .ref = r.ref, .ty = ty.bare() });
            try gen_object.made(l, r);
            return .{ .ref = r.ref, .ty = x.ty };
        },
        .conditional => {
            const slot = try l.newSlot(8, 8);
            const yes = try l.newBlock();
            const other = try l.newBlock();
            const end = try l.newBlock();
            try l.cond(x.a, yes, other);
            l.full.conditional += 1;
            for ([_]u32{ x.b, x.c }, [_]B{ yes, other }) |e, b| {
                l.cur = b;
                if (u.tree(e).op == .throw) {
                    try l.discard(e);
                } else try l.store(l.ptr, try l.slotRef(slot), try l.address(e), false);
                try l.enter(end);
            }
            l.full.conditional -= 1;
            var r: Ref = .{ .p = try l.load(l.ptr, try l.slotRef(slot), false) };
            for ([_]u32{ x.b, x.c }) |e| {
                const loose = if (u.tree(e).op == .throw) 0 else try looseAt(l, e);
                if (loose != 0) r = l.placed(r, loose);
            }
            return .{ .ref = r, .ty = x.ty };
        },
        .binary => switch (@as(Kind, @fromBackingInt(x.sub))) {
            .comma => {
                try l.discard(x.a);
                return l.place(x.b);
            },
            .dot_star, .arrow_star => {
                const o: Ref = if (x.sub == @backingInt(Kind.arrow_star)) .{ .p = (try l.expr(x.a)).v } else (try l.place(x.a)).ref;
                const y = try l.expr(x.b);
                if (u.target.msvc()) return .{ .ref = try ms_member.place(l, try l.addr(o), u.tree(x.b).ty, y), .ty = x.ty };
                const m = y.v;
                return .{ .ref = .{ .p = try l.bin(.add, l.ptr, try l.addr(o), m) }, .ty = x.ty };
            },
            else => {},
        },
        // A reference is a pointer.
        .call => return .{ .ref = .{ .p = (try call(l, i, &x, null)).v }, .ty = x.ty },
        .type_id => return .{ .ref = try gen_virtual.typeId(l, &x), .ty = x.ty },
        .co_await => return l.place(try gen_coroutine.wait(l, &x)),
        else => {},
    }
    return l.no(i, "code for this expression is not supported yet");
}

/// A field that is a reference is what it refers to.
fn through(l: *Lower, x: LVal, ty: Type) Error!LVal {
    if (l.u.types.isRef(x.ty)) return .{ .ref = .{ .p = try l.load(l.ptr, x.ref, false) }, .ty = ty };
    var y = x;
    y.ty = ty;
    return y;
}

fn named(l: *Lower, i: u32, d: u32, ty: Type) Error!LVal {
    const u = l.u;
    const x = u.decl(d).*;
    switch (x.kind) {
        .function => return .{ .ref = try l.global(try l.m.functionOf(d, .plain)), .ty = ty },
        .variable, .parameter => {
            if (try l.localRef(d)) |r| return .{ .ref = r, .ty = ty };
            if (lower.isAutomatic(u, d)) {
                // A constant of the function around a lambda, or one whose declaration was jumped over.
                if (x.init == none or !(x.flags.constexpr or x.ty.is_const or u.types.isRef(x.ty))) return l.no(i, "a variable of another function is used here");
                if (u.types.isRef(x.ty)) return l.place(x.init);
                if (u.tree(x.init).op == .bytes and u.tree(x.init).c == none) return .{ .ref = .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.numbers(x.init, try l.sizeOf(x.ty)) }) }, .ty = ty };
                if (l.isObject(x.ty)) return .{ .ref = try l.global(try l.m.objectOf(try constant.object(l.p, d))), .ty = ty };
                return .{ .ref = try l.inMemory(ty.bare(), try l.expr(x.init)), .ty = ty };
            }
            if (registers.isRegister(u, d)) return .{ .ref = .{ .p = none }, .ty = ty, .register = d };
            return .{ .ref = try l.variable(d), .ty = ty };
        },
        .binding => {
            if (x.b == bindings.by_reference) return named(l, i, x.a, ty);
            const o = u.types.deref(u.decl(x.a).ty);
            const r = (try named(l, i, x.a, o)).ref;
            if (u.types.kind(o) == .array) return .{ .ref = at(r, @intCast(x.b * try l.sizeOf(u.types.node(o).a))), .ty = ty };
            const class = u.classType(o) orelse return l.no(i, "this cannot be taken apart");
            const from = bindings.holder(u, class);
            const f = bindings.memberOf(u, from, x.b) orelse return l.no(i, "this cannot be taken apart");
            return through(l, try l.field(try gen_virtual.related(l, r, class, from), f), ty);
        },
        else => return l.no(i, "code for this name is not supported yet"),
    }
}

/// Member `d` of the object at `r`, with its declared type.
pub fn field(l: *Lower, r: Ref, d: u32) Error!LVal {
    const u = l.u;
    const class = u.memberOf(d).?;
    try layout.layOut(u, class);
    const c = u.classOf(class);
    const f = u.fieldOf(d).*;
    const ty = u.decl(d).ty;
    if (c.objc != none) {
        // The runtime says where it is: the class above may have grown.
        const g = try l.m.recordOf(try u.record(.ivar_offset, d, 0));
        const wide = l.m.arch == .x86_64;
        const off = try l.load(if (wide) .i64 else .i32, try l.global(g), false);
        const long = if (wide or l.ptr == .i32) off else try l.conv(.sext, .i64, .i32, off);
        const to: Ref = .{ .p = try l.bin(.add, l.ptr, try l.addr(r), long) };
        if (!f.is_bits) return .{ .ref = to, .ty = ty };
        return .{ .ref = to, .ty = ty, .bits = .{ .shift = @intCast((8 * f.offset + f.bit) % 8), .width = f.bits, .unit = .void } };
    }
    const packed_ = c.is_packed or c.pack != 0;
    if (!f.is_bits) return .{ .ref = inPacked(l, packed_, c.full_align, at(r, @intCast(f.offset)), f.offset), .ty = ty };
    if (f.bits == 0) return error.Unsupported;
    const size = if (c.data_size != 0) c.data_size else c.size;
    const first = 8 * f.offset + f.bit;
    // The smallest integer in its natural place that holds all of it. High byte first, the first
    // field has its highest bits.
    for ([_]u32{ 1, 2, 4, 8 }) |n| {
        const start = first / (8 * n) * n;
        if (first + f.bits <= (start + n) * 8 and start + n <= size) {
            return .{ .ref = inPacked(l, packed_, c.full_align, at(r, @intCast(start)), start), .ty = ty, .bits = .{ .shift = @intCast(if (l.isBig()) (start + n) * 8 - first - f.bits else first - start * 8), .width = f.bits, .unit = .int(n) } };
        }
    }
    // Of all bytes it is in, as one number.
    const over = (first + f.bits + 7) / 8 * 8 - first - f.bits;
    return .{ .ref = at(r, @intCast(first / 8)), .ty = ty, .bits = .{ .shift = @intCast(if (l.isBig()) over else first % 8), .width = f.bits, .unit = .void } };
}

/// `r`, `off` behind the beginning of an object of a packed class with this alignment: some
/// processors have to be told that less than they want is certain there.
fn inPacked(l: *const Lower, packed_: bool, alignment: u32, r: Ref, off: u64) Ref {
    if (!packed_) return r;
    const there: u32 = if (off == 0) 8 else @as(u32, 1) << @intCast(@min(3, @ctz(off)));
    return l.placed(r, @min(there, alignment));
}

// ---- operators ----

fn unary(l: *Lower, i: u32, x: *const Tree) Error!Value {
    const u = l.u;
    const rep = l.repOf(x.ty);
    const k: Kind = @fromBackingInt(x.sub);
    const from = u.tree(x.a).ty;
    if (k != .amp and k != .kw___real__ and k != .kw___imag__ and vectors.isWide(&u.types, from)) return vectors.unaryCode(l, k, from, try l.expr(x.a), x.ty);
    switch (k) {
        .kw___real__, .kw___imag__ => return l.get(try vectors.halfAt(l, x, (try l.expr(x.a)).at)),
        .plus_plus, .minus_minus => return (try atomicStep(l, try l.place(x.a), k == .plus_plus)).new,
        .plus => return l.expr(x.a),
        .minus => {
            const v = try l.expr(x.a);
            if (x.loc != 0) l.loc = x.loc;
            try opt.ubsan.negation(l, .{ .x = v, .rep = rep }, x.ty);
            return l.negate(rep, v);
        },
        .tilde => {
            const v = try l.expr(x.a);
            switch (rep) {
                .int => |n| return .{ .v = try l.wrap(try l.un(.not, n.ty, v.v), n, null) },
                .wide => |n| return .{ .pair = try l.wrapWide(.{ try l.un(.not, .i64, v.pair[0]), try l.un(.not, .i64, v.pair[1]) }, n) },
                else => return error.Unsupported,
            }
        },
        .bang => return .{ .v = try l.cmpc(.eq, .i8, (try l.expr(x.a)).v, 0) },
        .amp => {
            if (u.types.kind(x.ty) == .member_ptr) {
                var e = x.a;
                while (u.tree(e).op == .paren) e = u.tree(e).a;
                const t = u.tree(e);
                return memberPointer(l, x.ty, if (t.op == .member) t.b else t.a);
            }
            // The address behind the last element is one too.
            var e = x.a;
            while (u.tree(e).op == .paren) e = u.tree(e).a;
            l.edge = u.tree(e).op == .unary;
            return .{ .v = try l.address(e) };
        },
        else => return l.no(i, "code for this operator is not supported yet"),
    }
}

const Step = struct { old: Value, new: Value };

fn step(l: *Lower, p: LVal, up: bool) Error!Step {
    if (vectors.isWide(&l.u.types, p.ty)) return .{ .old = try vectors.stepCode(l, p, up), .new = .{ .at = p.ref } };
    const old = try l.get(p);
    const rep = l.repOf(p.ty);
    const op: Kind = if (up) .plus else .minus;
    var y: Value = undefined;
    if (l.u.types.kind(p.ty) == .pointer) {
        const size: i64 = @intCast(try l.sizeOf(l.u.types.pointee(p.ty)));
        y = .{ .v = try l.binc(.add, l.ptr, old.v, if (up) size else -size) };
        if (size != 0) try opt.ubsan.offset(l, old.v, y.v, if (up) .up else .down, none);
    } else if (l.u.types.kind(p.ty) == .bool) {
        y = .{ .v = try l.con(.i8, @intFromBool(up)) };
    } else {
        // Small numbers are counted as an int.
        const wide: Rep = if (rep == .int and rep.int.ty.size() < 4) i32_rep else rep;
        const one = try l.convert(.{ .v = try l.con(.i32, 1) }, i32_rep, wide);
        const from = try l.convert(old, rep, wide);
        // Those that are counted as an int never leave that.
        const sum = if (rep == .int and rep.int.ty.size() < 4) try l.arith(op, wide, from, one) else try ubsan.arith(l, op, wide, from, one, p.ty.bare());
        y = try l.convert(sum, wide, rep);
    }
    return .{ .old = old, .new = try l.set(p, y) };
}

/// `++` and `--` of an _Atomic object in one step.
fn atomicStep(l: *Lower, p: LVal, up: bool) Error!Step {
    const t = &l.u.types;
    const ty = t.unatomic(p.ty).bare();
    const rep = l.repOf(ty);
    var c: atomics.Change = .{ .op = if (up) .plus else .minus, .rep = if (rep == .int and rep.int.ty.size() < 4) i32_rep else rep };
    if (t.kind(ty) == .pointer) {
        const size: i64 = @intCast(try l.sizeOf(t.pointee(ty)));
        c.delta = try l.con(l.ptr, if (up) size else -size);
    } else c.right = try l.convert(.{ .v = try l.con(.i32, 1) }, i32_rep, c.rep);
    const r = try atomics.change(l, p.ref, p.ty, c);
    return .{ .old = r[0], .new = r[1] };
}
/// `op=` of an _Atomic object: the new value.
fn atomicAssign(l: *Lower, i: u32, x: *const Tree) Error!Value {
    const t = &l.u.types;
    const op = vectors.plainOf(@fromBackingInt(x.sub)) orelse return l.no(i, "code for this operator is not supported yet");
    const v = try l.expr(x.b);
    const p = try l.place(x.a);
    const from = l.u.tree(x.b).ty;
    const ty = t.unatomic(p.ty).bare();
    if (t.kind(ty) == .pointer) {
        const n = try times(l, try l.toInt(v, l.repOf(from), l.ptrDiff()), try l.sizeOf(t.pointee(ty)));
        return (try atomics.change(l, p.ref, p.ty, .{ .op = op, .rep = .{ .int = l.ptrDiff() }, .delta = if (op == .minus) try l.un(.neg, l.ptr, n) else n }))[1];
    }
    const rep = l.repOf(.of(x.c));
    return (try atomics.change(l, p.ref, p.ty, .{ .op = op, .rep = rep, .right = try l.convert(v, l.repOf(from), rep) }))[1];
}

/// The right side is computed first.
fn assign(l: *Lower, i: u32, x: *const Tree) Error!LVal {
    const k: Kind = @fromBackingInt(x.sub);
    if (k == .equal) if (objc.ownership(l.u, l.u.tree(x.a).ty)) |o| return gen_arc.assign(l, x, o);
    if (k == .equal) if (sve.of(&l.u.types, l.u.tree(x.a).ty)) |s| if (l.u.tree(x.a).op == .name and sve.isRecipe(l.u, x.b)) {
        // It reads its arguments before it writes.
        const to = try l.place(x.a);
        try sve.make(l, s, x.b, to.ref);
        return to;
    };
    const v = try l.expr(x.b);
    const p = try l.place(x.a);
    if (l.isObject(p.ty)) return l.no(i, "an object is assigned by a function");
    try ubsan.reach(l, x.a, .store, p);
    if (x.loc != 0) l.loc = x.loc;
    if (k == .equal) {
        _ = try l.set(p, v);
        return p;
    }
    const op = vectors.plainOf(k) orelse return l.no(i, "code for this operator is not supported yet");
    if (vectors.isWide(&l.u.types, p.ty)) {
        try vectors.assignCode(l, x, op, p, v);
        return p;
    }
    const old = try l.get(p);
    const from = l.u.tree(x.b).ty;
    if (l.u.types.kind(p.ty) == .pointer) {
        _ = try l.set(p, .{ .v = try pointerAdd(l, x.a, old.v, v, from, l.u.types.pointee(p.ty), op == .minus, false) });
        return p;
    }
    // check.sig left the common type in `c`.
    const common: Type = .of(x.c);
    const rep = l.repOf(common);
    const a = try convertTo(l, i, old, p.ty, common, .implicit);
    const r = if (op == .less_less or op == .greater_greater)
        try shifted(l, op, rep, a, v, common, from)
    else
        try ubsan.arith(l, op, rep, a, try l.convert(v, l.repOf(from), rep), common);
    _ = try l.set(p, try convertTo(l, i, r, common, p.ty, .implicit));
    return p;
}

/// `a << n` and `a >> n`; `ty` and `by` are the types of the two.
fn shifted(l: *Lower, op: Kind, rep: Rep, a: Value, n: Value, ty: Type, by: Type) Error!Value {
    if (rep == .int or rep == .wide) return ubsan.shift(l, op, rep, a, n, ty, by);
    return error.Unsupported;
}
/// `p`, the value of tree `e`, plus or minus `n` (of type `from`) elements of type `of`. `used`: as
/// the address of an element.
fn pointerAdd(l: *Lower, e: u32, p: V, n: Value, from: Type, of: Type, minus: bool, used: bool) Error!V {
    const k = try l.toInt(n, l.repOf(from), l.ptrDiff());
    const by = try times(l, k, try l.sizeOf(of));
    const r = try l.bin(if (minus) .sub else .add, l.ptr, p, by);
    try ubsan.moved(l, e, p, r, k, by, n, from, of, minus, !used);
    return r;
}
pub fn times(l: *Lower, k: V, size: u64) Error!V {
    if (size == 1) return k;
    if (size != 0 and std.math.isPowerOfTwo(size)) return l.binc(.shl, l.ptr, k, std.math.log2_int(u64, size));
    if (size <= std.math.maxInt(i32)) return l.binc(.mul, l.ptr, k, @intCast(size));
    return l.bin(.mul, l.ptr, k, try l.con(l.ptr, @intCast(size)));
}

fn binary(l: *Lower, i: u32, x: *const Tree) Error!Value {
    const used = l.used;
    l.used = false;
    const u = l.u;
    const t = &u.types;
    const k: Kind = @fromBackingInt(x.sub);
    switch (k) {
        .comma => {
            try l.discard(x.a);
            return l.expr(x.b);
        },
        .amp_amp, .pipe_pipe => {
            const slot = try l.newSlot(1, 1);
            const yes = try l.newBlock();
            const other = try l.newBlock();
            const end = try l.newBlock();
            try l.cond(i, yes, other);
            for ([_]B{ yes, other }, [_]i64{ 1, 0 }) |b, v| {
                l.cur = b;
                try l.store(.i8, try l.slotRef(slot), try l.con(.i8, v), false);
                try l.enter(end);
            }
            return .{ .v = try l.load(.i8, try l.slotRef(slot), false) };
        },
        else => {},
    }
    const ta = u.tree(x.a).ty;
    const tb = u.tree(x.b).ty;
    const a = try l.expr(x.a);
    if (t.kind(ta) == .vector) if (try x86_vectors.shift(l, k, a.at, ta, x.b)) |v| return v;
    const b = try l.expr(x.b);
    if (x.loc != 0) l.loc = x.loc;
    if (vectors.isWide(t, ta) or vectors.isWide(t, tb)) return vectors.binaryCode(l, k, ta, a, tb, b, x.ty);
    const rep = l.repOf(ta);
    switch (k) {
        .equal_equal, .bang_equal => {
            if (u.target.msvc() and t.kind(ta) == .member_ptr) return .{ .v = try ms_member.compare(l, ta, a, b, k == .equal_equal) };
            if (rep == .mem) return .{ .v = try sameFunction(l, a.at, b.at, k == .equal_equal) };
            if (rep == .int and l.traces(.compare)) try opt.coverage.compared(l, rep.int, a.v, b.v);
            return .{ .v = try l.compare(k, rep, a, b) };
        },
        .less, .less_equal, .greater, .greater_equal => {
            if (rep == .int and l.traces(.compare)) try opt.coverage.compared(l, rep.int, a.v, b.v);
            return .{ .v = try l.compare(k, rep, a, b) };
        },
        else => {},
    }
    if (t.kind(ta) == .pointer) {
        const of = t.pointee(ta);
        if (t.kind(tb) != .pointer) return .{ .v = try pointerAdd(l, x.a, a.v, b, tb, of, k == .minus, used) };
        const size = try l.sizeOf(of);
        const d = try l.bin(.sub, l.ptr, a.v, b.v);
        const n = if (size <= 1) d else if (std.math.isPowerOfTwo(size)) try l.binc(.sar, l.ptr, d, std.math.log2_int(u64, size)) else try l.bin(.sdiv, l.ptr, d, try l.con(l.ptr, @intCast(size)));
        return l.convert(.{ .v = n }, .{ .int = l.ptrDiff() }, l.repOf(x.ty));
    }
    if (k == .less_less or k == .greater_greater) return shifted(l, k, rep, a, b, ta, tb);
    return ubsan.arith(l, k, rep, a, try l.convert(b, l.repOf(tb), rep), ta);
}

/// `a ? b : c` for values.
fn conditional(l: *Lower, x: *const Tree) Error!Value {
    const u = l.u;
    if (u.types.kind(u.tree(x.a).ty) == .vector) return vectors.chooseCode(l, x);
    const rep = l.repOf(x.ty);
    const yes = try l.newBlock();
    const other = try l.newBlock();
    const end = try l.newBlock();
    const z = if (rep == .none) types.Types.Size{ .size = 1, .alignment = 1 } else try l.measure(x.ty);
    const slot = try l.newSlot(z.size, @max(8, z.alignment));
    try l.cond(x.a, yes, other);
    l.full.conditional += 1;
    for ([_]u32{ x.b, x.c }, [_]B{ yes, other }) |e, b| {
        l.cur = b;
        if (rep == .none or u.tree(e).op == .throw) {
            try l.discard(e);
        } else {
            const v = try l.expr(e);
            try l.write(x.ty.bare(), try l.slotRef(slot), v);
        }
        try l.enter(end);
    }
    l.full.conditional -= 1;
    if (rep == .none) return .none;
    return l.read(x.ty.bare(), try l.slotRef(slot));
}

/// Goes to `t` if the condition holds, else to `e`; nothing more can be added to the block.
pub fn cond(l: *Lower, i: u32, t: B, e: B) Error!void {
    const x = try enterTree(l, i);
    switch (x.op) {
        .paren => return l.cond(x.a, t, e),
        .unary => if (x.sub == @backingInt(Kind.bang)) return l.cond(x.a, e, t),
        .binary => switch (@as(Kind, @fromBackingInt(x.sub))) {
            .amp_amp, .pipe_pipe => |k| {
                const next = try l.newBlock();
                if (k == .amp_amp) try l.cond(x.a, next, e) else try l.cond(x.a, t, next);
                l.cur = next;
                l.full.conditional += 1;
                defer l.full.conditional -= 1;
                return l.cond(x.b, t, e);
            },
            else => {},
        },
        // `if (__builtin_expect(x, 0))`
        .cast => if (l.u.tree(x.a).op == .call and l.u.types.kind(x.ty) == .bool) {
            const c = l.u.tree(x.a).*;
            const f = l.u.tree(c.a);
            if (f.op == .nothing and f.a == @backingInt(features.Builtin.__builtin_expect)) {
                const args = l.u.list(c.b);
                const v = (try l.expr(args[0])).v;
                var hint: u8 = 0;
                if (try l.m.tryValue(args[1])) |n| {
                    if (n == .int) hint = if (n.int == 0) 1 else 2;
                }
                return l.branch(try l.cmpc(.ne, l.f.typeOf(v), v, 0), t, e, hint);
            }
        },
        else => {},
    }
    const v = (try l.expr(i)).v;
    try l.branch(v, t, e, 0);
}

// ---- pointers to members ----

fn nullFunction(l: *Lower) Error!Ref {
    const r = try l.temp(16, 8);
    try l.clear(r, 2 * l.word());
    return r;
}
fn memberPointer(l: *Lower, ty: Type, d: u32) Error!Value {
    if (l.u.target.msvc()) return ms_member.make(l, ty, d);
    const w = try l.m.memberPointer(ty, d, l.loc);
    if (l.repOf(ty) != .mem) return .{ .v = try l.con(l.ptr, w.offset) };
    const r = try l.temp(16, 8);
    const p = if (w.sym) |g| try l.addr(try l.global(g)) else try l.con(l.ptr, w.slot orelse 0);
    try l.store(l.ptr, r, p, false);
    try l.store(l.ptr, l.wordAt(r, 1), try l.con(l.ptr, w.offset), false);
    return .{ .at = r };
}
/// Whether two pointers to member functions are the same, or are not.
fn sameFunction(l: *Lower, a: Ref, b: Ref, equal: bool) Error!V {
    const pa = try l.load(l.ptr, a, false);
    const pb = try l.load(l.ptr, b, false);
    const xa = try l.load(l.ptr, l.wordAt(a, 1), false);
    const xb = try l.load(l.ptr, l.wordAt(b, 1), false);
    var nothing = try l.cmpc(.eq, l.ptr, pa, 0);
    // ARM: 0 is also the first virtual function; a bit of the other half says which.
    if (l.u.target.armMembers()) nothing = try l.bin(.@"and", .i8, nothing, try l.cmpc(.eq, l.ptr, try l.binc(.@"and", l.ptr, try l.bin(.@"or", l.ptr, xa, xb), 1), 0));
    const rest = try l.bin(.@"or", .i8, nothing, try l.cmp(.eq, l.ptr, xa, xb));
    const same = try l.bin(.@"and", .i8, try l.cmp(.eq, l.ptr, pa, pb), rest);
    return if (equal) same else l.cmpc(.eq, .i8, same, 0);
}

// ---- conversions ----

/// How far the class `to` is from the class `from` in an object that has both; 0 for other types.
fn related(l: *Lower, from: Type, to: Type) Error!i64 {
    const u = l.u;
    const a = u.classType(from) orelse return 0;
    const b = u.classType(to) orelse return 0;
    if (a == b or !u.classOf(a).complete or !u.classOf(b).complete) return 0;
    if (try layout.findBase(u, a, b) == null and try layout.findBase(u, b, a) == null) return 0;
    return lower.baseOffset(u, a, b, l.loc);
}

fn cast(l: *Lower, i: u32, x: *const Tree) Error!Value {
    const u = l.u;
    const t = &u.types;
    const kind: unit.CastKind = @fromBackingInt(x.sub);
    if (t.kind(x.ty) == .void) {
        try l.discard(x.a);
        return .none;
    }
    const from = u.tree(x.a).ty;
    switch (kind) {
        .dynamic => return .{ .v = try gen_virtual.dynamicCast(l, x) },
        .bit => {
            const r: Ref = if (l.isObject(from) or u.tree(x.a).category != .prvalue) (try l.place(x.a)).ref else try l.inMemory(from, try l.expr(x.a));
            const to = try l.tempFor(x.ty);
            try l.copy(try l.objectAt(x.ty, to), try l.objectAt(from, r), try l.sizeOf(x.ty));
            return l.read(x.ty.bare(), to);
        },
        else => {},
    }
    if (t.kind(from) == .array or t.kind(from) == .func) return .{ .v = try l.address(x.a) };
    // The object of a member: the pointer to it is not null.
    if (x.flags.alt and t.kind(from) == .pointer and t.kind(x.ty) == .pointer) if (try gen_virtual.differ(l, t.pointee(from), t.pointee(x.ty))) |c| {
        const p = if (u.tree(x.a).category == .prvalue) try l.expr(x.a) else try readAt(l, x.a);
        return .{ .v = try gen_virtual.relatedPointer(l, p.v, c[0], c[1], true) };
    };
    // `x / 3`: the number is known, and exact as a float.
    if (u.tree(x.a).op == .int and (t.kind(x.ty) == .float or t.kind(x.ty) == .double) and exprs.integerOf(u.tree(x.a)) <= 1 << 24) {
        if (try l.m.tryValue(i)) |v| if (try known(l, v, x.ty)) |n| return n;
    }
    if (u.tree(x.a).category != .prvalue) {
        if (try constantRead(l, x.a)) |v| return convertTo(l, i, v, from, x.ty, kind);
        var v = try readAt(l, x.a);
        // The variable may change before the value is used.
        if (v == .at) {
            const own = try l.tempFor(from);
            if (sve.of(t, from)) |s| {
                try sve.copy(l, s, own, v.at);
                return .{ .at = own };
            }
            const size = try l.sizeOf(from);
            if (!try recipes.copy(l, from, own, v.at, size)) try l.copy(try l.objectAt(from, own), try l.objectAt(from, v.at), size);
            v = .{ .at = own };
        }
        return convertTo(l, i, v, from, x.ty, kind);
    }
    return convertTo(l, i, try l.expr(x.a), from, x.ty, kind);
}

/// The value of a constant number, which then needs no memory.
fn constantRead(l: *Lower, i: u32) Error!?Value {
    const u = l.u;
    var e = i;
    while (u.tree(e).op == .paren) e = u.tree(e).a;
    const x = u.tree(e).*;
    const d = switch (x.op) {
        .name => x.a,
        // Of a static member the object says nothing, but it may do something.
        .member => if (u.tree(x.a).op == .name or u.tree(x.a).op == .this) x.b else return null,
        else => return null,
    };
    const y = u.decl(d).*;
    if (y.kind != .variable or y.init == none or y.flags.thread_local) return null;
    if (!(y.ty.is_const or y.flags.constexpr) or y.ty.is_volatile) return null;
    if (!u.types.isInteger(y.ty) and u.types.kind(y.ty) != .enum_ and !(y.flags.constexpr and u.types.isScalar(y.ty))) return null;
    if (y.flags.weak) return null;
    if (u.tree(y.init).op == .int) return try integer(l, y.ty, exprs.integerOf(u.tree(y.init)));
    if (l.m.locals.get(d) != null and !y.flags.constexpr) return null;
    const v = try l.m.tryValue(y.init) orelse return null;
    return known(l, v, y.ty);
}

fn convertTo(l: *Lower, i: u32, x: Value, from: Type, to: Type, kind: unit.CastKind) Error!Value {
    const u = l.u;
    const t = &u.types;
    const a = t.kind(from);
    const b = t.kind(to);
    if (a == .atomic or b == .atomic) return convertTo(l, i, x, t.unatomic(from), t.unatomic(to), kind);
    if (a == .other_pointer) {
        if (from.sameBare(to)) return x;
        if (t.isInteger(to)) return l.convert(x, l.repOf(from), l.repOf(to));
        return convertTo(l, i, try l.convert(x, l.repOf(from), l.ptrRep()), t.node(from).a, to, kind);
    }
    if (b == .other_pointer) {
        var rep = l.ptrInt();
        rep.signed = !t.node(to).flags.unsigned;
        return l.convert(try convertTo(l, i, x, from, t.node(to).a, kind), .{ .int = rep }, l.repOf(to));
    }
    if (vectors.isWide(t, from) or vectors.isWide(t, to)) return vectors.convert(l, x, from, to, kind);
    if (b == .member_ptr and u.target.msvc()) return if (a != .member_ptr) ms_member.make(l, to, none) else ms_member.convert(l, x, from, to, kind == .reinterpret);
    if (b == .member_ptr) {
        if (a != .member_ptr) return if (l.repOf(to) == .mem) .{ .at = try nullFunction(l) } else .{ .v = try l.con(l.ptr, -1) };
        if (kind == .reinterpret) return x;
        const off = try related(l, t.memberClass(to), t.memberClass(from));
        if (off == 0) return x;
        if (l.repOf(to) != .mem) return .{ .v = try l.sel(l.ptr, try l.cmpc(.eq, l.ptr, x.v, -1), x.v, try l.binc(.add, l.ptr, x.v, off)) };
        const r = try l.temp(16, 8);
        try l.store(l.ptr, r, try l.load(l.ptr, x.at, false), false);
        const old = try l.load(l.ptr, l.wordAt(x.at, 1), false);
        // Of the null pointer only the first half counts.
        try l.store(l.ptr, l.wordAt(r, 1), try l.binc(.add, l.ptr, old, if (l.u.target.armMembers()) 2 * off else off), false);
        return .{ .at = r };
    }
    if (b == .bool and a != .bool) {
        if (a == .member_ptr and u.target.msvc()) return .{ .v = try ms_member.isSome(l, from, x) };
        if (a == .member_ptr) {
            if (l.repOf(from) != .mem) return .{ .v = try l.cmpc(.ne, l.ptr, x.v, -1) };
            const zero = try nullFunction(l);
            return .{ .v = try sameFunction(l, x.at, zero, false) };
        }
        if (a == .nullptr) return .{ .v = try l.con(.i8, 0) };
        return .{ .v = try l.truth(x, l.repOf(from)) };
    }
    if (a == .pointer and b == .pointer) {
        if (kind == .reinterpret) return x;
        const c = try gen_virtual.differ(l, t.pointee(from), t.pointee(to));
        const p = if (c) |k| try gen_virtual.relatedPointer(l, x.v, k[0], k[1], false) else x.v;
        try ubsan.downcast(l, i, true, p, t.pointee(from), t.pointee(to));
        return .{ .v = p };
    }
    if (from.sameBare(to)) return x;
    const rf = l.repOf(from);
    const rt = l.repOf(to);
    if (l.u.tree(i).loc != 0) l.loc = l.u.tree(i).loc;
    try ubsan.conversion(l, x, rf, rt, from, to);
    return l.convert(x, rf, rt);
}

// ---- calls ----

/// The arguments of a function with these parameters, from `first` in the result on.
pub fn arguments(l: *Lower, fty: Type, list: u32, first: usize, is_method: bool) Error![]Arg {
    return argumentsIn(l, fty, list, first, is_method, false);
}
/// `backwards`: the last one is computed first.
fn argumentsIn(l: *Lower, fty: Type, list: u32, first: usize, is_method: bool, backwards: bool) Error![]Arg {
    const u = l.u;
    const params = u.types.params_of(fty);
    const xs = u.list(list);
    const args = try l.m.work.take(Arg, first + xs.len);
    const offs = try l.m.work.take(?u32, xs.len);
    const tys = try l.m.work.take(Type, xs.len);
    for (tys, 0..) |*t, k| t.* = if (k < params.len) params[k] else u.tree(xs[k]).ty.bare();
    const block = try ms_member.block(l, fty, is_method, tys, params.len, offs);
    for (0..xs.len) |i| {
        const k = if (backwards) xs.len - 1 - i else i;
        const ty = tys[k];
        const a = &args[first + k];
        if (block) |b| if (offs[k]) |off| {
            const to: Ref = .{ .p = b.p, .off = off };
            try l.make(xs[k], to, ty.bare());
            try gen_unwind.keepPlace(l, to, ty, .complete, 0);
            a.* = .{ .x = .none, .ty = ty, .t = try l.abiType(ty, false), .named = k < params.len, .block = b, .place = off };
            continue;
        };
        a.* = try argument(l, xs[k], ty);
        a.named = k < params.len;
    }
    return args;
}

fn argument(l: *Lower, e: u32, ty: Type) Error!Arg {
    if (l.u.types.isRef(ty)) return .{ .x = .{ .v = try ubsan.bound(l, e) }, .t = try l.abiRep(l.ptrRep(), 0) };
    if (l.u.types.kind(ty) == .record) {
        const z = try l.measure(ty);
        const slot = try l.marked(try l.newSlot(z.size, @max(8, z.alignment)), ty);
        try l.make(e, try l.slotRef(slot), ty.bare());
        // The caller destroys it; of Visual C++ the function called does.
        if (l.u.target.msvc()) try gen_unwind.keepPlace(l, try l.slotRef(slot), ty, .complete, 0) else try l.later(slot, ty, false);
        return passed(l, ty, try l.slotRef(slot));
    }
    if (sve.passed(&l.u.types, ty)) |s| return .{ .x = try sve.argument(l, s, e), .ty = ty, .t = try l.abiRep(.none, 0) };
    if (gen_arc.lends(l, e)) |k| return .{ .x = .{ .v = try gen_arc.lend(l, k) }, .ty = ty, .t = try l.abiType(ty, false) };
    return .{ .x = try l.expr(e), .ty = ty, .t = try l.abiType(ty, false) };
}
/// The object, reference or value of type `ty` at `r` as an argument.
pub fn passed(l: *Lower, ty: Type, r: Ref) Error!Arg {
    if (l.u.types.isRef(ty) or try l.byAddress(ty)) return .{ .x = .{ .v = try l.addr(r) }, .t = try l.abiRep(l.ptrRep(), 0) };
    if (try ms_member.inPlace(l, ty)) return l.fail("an object of a class with a copy constructor that is passed on is not supported here on 32-bit Windows");
    const t = try l.abiType(ty, false);
    if (t.size == 0) return .{ .x = .none, .t = t };
    // An empty class that takes a register is a byte of any value.
    if (l.u.types.kind(ty) == .record and t.leaves.len == 1 and !t.aggregate and t.vector == .none) return .{ .x = .{ .v = try l.con(.i8, 0) }, .t = t };
    return .{ .x = try l.read(ty.bare(), r), .ty = ty, .t = t };
}

/// [expr.const]: a call of the consteval function `f` is a constant and no code. What tree `i`, that
/// call, is then, or null when it is made like any other: its value cannot be written down, or the
/// function around is one of those that become consteval themselves.
pub fn immediate(l: *Lower, i: u32, f: u32, into: ?Ref) Error!?Value {
    const u = l.u;
    if (!u.decl(f).flags.consteval) return null;
    const x = u.tree(i).*;
    const log = u.log;
    const refused = log.refused;
    var result: ?Value = null;
    const good = blk: {
        log.quiet += 1;
        defer log.quiet -= 1;
        if (into) |to| {
            const o = constant.objectMade(l.p, i) catch |e| break :blk if (e == error.NoSpace) return e else false;
            const y = u.objects.at(o).*;
            for (0..y.n) |k| {
                const c = u.constants.at(y.first + @as(u32, @intCast(k)));
                if (!c.set or c.value != .address) continue;
                const a = c.value.address;
                if (a.base == .decl and u.decl(a.x).kind != .function and lower.isAutomatic(u, a.x)) break :blk false;
                // It points into itself, and would point into the constant.
                if (a.base == .object and a.x == o) return null;
            }
            const ty = x.ty.bare();
            try l.copy(try l.objectAt(ty, to), try l.objectAt(ty, try l.global(try l.m.objectOf(o))), try l.sizeOf(ty));
            return .none;
        }
        const v = constant.value(l.p, i) catch |e| break :blk if (e == error.NoSpace) return e else false;
        if (v == .address and v.address.base == .decl and u.decl(v.address.x).kind != .function and lower.isAutomatic(u, v.address.x)) break :blk false;
        if (u.types.kind(x.ty) == .void) return .none;
        if (x.category == .prvalue and !l.isObject(x.ty)) result = try known(l, v, x.ty);
        break :blk true;
    };
    if (good or escalates(l)) return result;
    if (log.refused != refused) {
        // This compiler cannot run it yet: then it is code.
        log.refused = refused;
        return null;
    }
    // Once more, to hear why.
    const own = u.funcOf(f).role == .constructor;
    log.note(.note, if (x.loc != 0) x.loc else l.loc, "in this call of the consteval function '{s}'", u.decl(if (own) u.memberOf(f).? else f).name);
    if (into != null) _ = constant.objectMade(l.p, i) catch |e| return e else _ = constant.value(l.p, i) catch |e| return e;
    return l.m.fail(if (x.loc != 0) x.loc else l.loc, "the value of a call of a consteval function points to a variable of this function: it is no constant", none);
}
/// Whether the function being made becomes consteval by a call that is no constant.
fn escalates(l: *const Lower) bool {
    const u = l.u;
    const d = l.g.decl;
    if (d == none or u.decl(d).kind != .function) return false;
    const x = u.decl(d);
    if (x.flags.consteval or u.funcOf(d).defaulted or u.funcOf(d).synthesized) return true;
    if (u.memberOf(d)) |c| if (u.classOf(c).lambda) return true;
    return x.flags.constexpr and l.m.isTemplated(d);
}

/// The call `i`. `into`: where an object goes that the function returns.
pub fn call(l: *Lower, i: u32, x: *const Tree, into: ?Ref) Error!Value {
    const mark = l.nbacks;
    const v = try plainCall(l, i, x, into);
    if (l.nbacks != mark) try gen_arc.writeBack(l, mark);
    return v;
}
fn plainCall(l: *Lower, i: u32, x: *const Tree, into: ?Ref) Error!Value {
    const u = l.u;
    const mark = l.m.work.pos;
    defer l.m.work.pos = mark;
    var e = x.a;
    while (u.tree(e).op == .paren) e = u.tree(e).a;
    const c = u.tree(e).*;
    if (c.op == .nothing) return fitted(l, try builtin(l, i, x, @fromBackingInt(@as(u8, @intCast(c.a))), into), x.ty);
    var f: u32 = none;
    var self: ?V = null;
    var target: lower.Target = undefined;
    var fty = c.ty;
    // Of an overloaded `=`: they are computed before the object.
    var before: ?[]Arg = null;
    // How much there was to clean up before them.
    var depth = l.m.cleanups.len;
    if (c.op == .name and u.decl(c.a).kind == .function) {
        f = c.a;
        if (try immediate(l, i, f, into)) |v| return v;
        if (recipes.of(u, f)) |r| return recipes.call(l, i, f, r, x.b, into);
    } else if (c.op == .member and u.decl(c.b).kind == .function) {
        f = c.b;
        if (try immediate(l, i, f, into)) |v| return v;
        if (!lower.hasThis(u, f)) {
            try l.discard(c.a);
        } else {
            const plain = x.flags.alt and copiesPlainly(u, f);
            const from = if (plain) try addressed(l, u.list(x.b)[0]) else null;
            if (x.flags.alt and !plain) before = try arguments(l, u.decl(f).ty, x.b, 1, true);
            self = if (c.flags.arrow) (try l.expr(c.a)).v else try l.address(c.a);
            try ubsan.object(l, c.a, c.flags.arrow, .member_call, self.?);
            if (from) |r| {
                try gen_object.copyObject(l, .{ .p = self.?, .loose = if (c.flags.arrow) try looseBehind(l, c.a) else try looseAt(l, c.a) }, r, u.decl(u.memberOf(f).?).ty, true);
                return .{ .v = self.? };
            }
        }
    } else if (c.op == .binary and u.types.kind(c.ty) == .bound_member) {
        const o = if (c.sub == @backingInt(Kind.arrow_star)) (try l.expr(c.a)).v else try l.address(c.a);
        const m = try l.expr(c.b);
        try ubsan.object(l, c.a, c.sub == @backingInt(Kind.arrow_star), .member_call, o);
        const r = if (u.target.msvc()) try ms_member.function(l, o, u.tree(c.b).ty, m) else try boundFunction(l, o, m.at);
        self = r[0];
        target = .{ .ptr = r[1] };
        fty = u.types.node(u.tree(c.b).ty).a;
    } else if (c.op == .record and u.records.at(c.a).kind == .library) {
        return libraryCall(l, x, &c, into);
    } else if (blocks.functionOf(u, c.ty)) |of| {
        // The block is the first argument of its function.
        self = (try l.expr(e)).v;
        target = .{ .ptr = try gen_block.invokeOf(l, self.?) };
        fty = of;
    } else if (try bpf_calls.numberOf(l, e)) |n| {
        target = .{ .ptr = try l.con(l.ptr, n) };
        if (u.types.kind(c.ty) == .pointer) fty = u.types.pointee(c.ty);
    } else if (u.types.kind(c.ty) == .pointer) {
        target = .{ .ptr = (try l.expr(e)).v };
        fty = u.types.pointee(c.ty);
    } else target = .{ .ptr = try l.address(e) };
    var noreturn_ = false;
    if (f != none) {
        // A function of C whose parameters nobody said is called as the arguments are (old_c.sig).
        const as_said = !(c.op == .name and c.flags.alt);
        fty = if (as_said) u.decl(f).ty else c.ty;
        if (self == null) if (try ms_intrinsics.code(l, f, u.list(x.b))) |v| return asDeclared(l, v, u.types.node(fty).a);
        if (self) |o| if (try special(l, f, o, x.b, c.flags.qualified)) |v| return v;
        if (as_said) if (try x86_vectors.library(l, i, x, f)) |v| return v;
        if (as_said and self == null) if (try mem_calls.call(l, i, f, u.list(x.b))) |v| return v;
        try x86_vectors.checkCall(l, x.loc, f);
        if (u.memberOf(f) == null and returnsTwice(u, f)) {
            if (u.target.msvc()) return l.no(i, "setjmp is not supported yet");
            try state.twice(l, i);
        }
        if (self != null and u.target.msvc() and u.funcOf(f).virtual) {
            if (!c.flags.qualified and gen_virtual.isOpen(u, f)) {
                const y = try ms_gen.functionAt(l, f, self.?);
                self = y[0];
                target = .{ .ptr = y[1] };
            } else {
                self = try ms_gen.selfFor(l, f, self.?);
                target = .{ .sym = try l.m.calleeOf(try l.m.functionOf(f, .plain)) };
            }
        } else if (self != null and !c.flags.qualified and gen_virtual.isOpen(u, f)) {
            target = .{ .ptr = try gen_virtual.functionAt(l, self.?, try vtable.slotOf(l.p, f)) };
        } else {
            const g = try l.m.functionOf(f, .plain);
            noreturn_ = g.noreturn_;
            target = .{ .sym = try l.m.calleeOf(g) };
        }
    }
    if (before == null) depth = l.m.cleanups.len;
    const args = before orelse try argumentsIn(l, fty, x.b, if (self != null) 1 else 0, self != null, x.flags.alt);
    // From here on objects given by value are the function's.
    if (u.target.msvc()) gen_unwind.finish(l, depth);
    if (self) |o| args[0] = .{ .x = .{ .v = o }, .t = try l.abiRep(l.ptrRep(), 0) };
    if (x.loc != 0) l.loc = x.loc;
    try ubsan.arguments(l, f, args, self != null);
    if (target == .ptr and l.traces(.indirect)) try opt.coverage.called(l, target.ptr);
    const r = try l.resultFor(u.types.node(fty).a, self != null);
    l.nothrow = try gen_unwind.isQuiet(l, f, fty);
    try l.convention(fty, self != null);
    try sve.announce(l, fty, if (f != none and target == .sym) try l.m.functionOf(f, .plain) else null);
    return ms_member.call(l, target, u.types.node(fty).flags.variadic, &r, args, noreturn_, into);
}

/// A call of a function of the runtime of Objective-C, by its name.
fn libraryCall(l: *Lower, x: *const Tree, c: *const Tree, into: ?Ref) Error!Value {
    const u = l.u;
    const rec = u.records.at(c.a).*;
    const fty = u.types.pointee(c.ty);
    const args = try arguments(l, fty, x.b, 0, false);
    if (x.loc != 0) l.loc = x.loc;
    const result = u.types.node(fty).a;
    const r = try l.resultOf(result);
    const many = u.types.node(fty).flags.variadic;
    var name = u.text(rec.a);
    var at_ = into;
    if (rec.b != 0) {
        var s = l.newState(many);
        const how = s.ret(r.t);
        const memory = how.kind == .pointer;
        if (l.m.arch == .x86_64) {
            // The runtime has one for each way that a result comes back which it has to clear for nil.
            const kind = u.types.kind(result);
            if (memory) {
                name = if (rec.b == 2) "objc_msgSendSuper2_stret" else "objc_msgSend_stret";
            } else if (rec.b == 1 and kind == .ldouble) {
                name = "objc_msgSend_fpret";
            } else if (rec.b == 1 and kind == .complex and u.types.kind(u.types.node(result).a) == .ldouble) name = "objc_msgSend_fp2ret";
        }
        // A message to nil writes nothing there.
        if (memory and rec.b == 1) {
            const z = try l.measure(result);
            if (at_ == null) at_ = try l.tempFor(result);
            try l.clear(at_.?, z.size);
        }
    }
    l.nothrow = u.types.node(fty).flags.noexcept;
    return l.call(.{ .sym = try l.m.library(name) }, many, r.rep, r.t, args, false, at_);
}

/// Found by name, as compilers do, or by attribute.
fn returnsTwice(u: *const unit.Unit, f: u32) bool {
    if (u.linkageOf(f)) |k| if (k.returns_twice) return true;
    const name = u.text(u.decl(f).name);
    for ([_][]const u8{ "setjmp", "_setjmp", "sigsetjmp", "__sigsetjmp", "_setjmpex", "savectx", "vfork", "getcontext" }) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// Whether `f` is an assignment that copies the bytes.
fn copiesPlainly(u: *const unit.Unit, f: u32) bool {
    const x = u.funcOf(f);
    return x.role == .operator and x.op == .equal and x.synthesized and x.trivial and classes.isCopyLike(u, f);
}

/// Members that need no call: what is trivial. Null: it is called.
fn special(l: *Lower, f: u32, o: V, args: u32, qualified: bool) Error!?Value {
    const u = l.u;
    const x = u.funcOf(f).*;
    const class = u.memberOf(f).?;
    if (x.role == .destructor) {
        if (!qualified and gen_virtual.isOpen(u, f)) {
            try gen_virtual.destroy(l, f, o, false);
            return .none;
        }
        if (!u.classOf(class).trivial_destructor) try l.callMember(f, .complete, o, &.{});
        return .none;
    }
    if (x.role == .conversion and x.synthesized) return .{ .v = try l.addr(try l.global(try l.m.invokerOf(u.decl(f).a, lambdas.wayOf(u, f).?))) };
    if (copiesPlainly(u, f)) {
        const from = try addressed(l, u.list(args)[0]);
        try gen_object.copyObject(l, .{ .p = o }, from, u.decl(class).ty, true);
        return .{ .v = o };
    }
    return null;
}

/// The object and the address of the function for `(o.*m)(...)`.
fn boundFunction(l: *Lower, o: V, m: Ref) Error![2]V {
    const p = try l.load(l.ptr, m, false);
    const adj = try l.load(l.ptr, l.wordAt(m, 1), false);
    const arm = l.u.target.armMembers();
    const self = try l.bin(.add, l.ptr, o, if (arm) try l.binc(.sar, l.ptr, adj, 1) else adj);
    const slot = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(slot), p, false);
    const virtual_ = try l.newBlock();
    const end = try l.newBlock();
    try l.branch(try l.cmpc(.ne, l.ptr, try l.binc(.@"and", l.ptr, if (arm) adj else p, 1), 0), virtual_, end, 0);
    l.cur = virtual_;
    // Then it is a place in the table of virtual functions.
    const table = try l.load(l.ptr, .{ .p = self }, false);
    const entry = try l.bin(.add, l.ptr, table, p);
    try l.store(l.ptr, try l.slotRef(slot), try l.load(l.ptr, .{ .p = entry, .off = if (arm) 0 else -1 }, false), false);
    try l.enter(end);
    return .{ self, try l.load(l.ptr, try l.slotRef(slot), false) };
}

// ---- built-in functions ----

/// The result of instructions as the function whose place they take was declared: old C has some
/// that nobody declared, and they give an `int`.
fn asDeclared(l: *Lower, v: Value, ty: Type) Error!Value {
    const rep = l.repOf(ty);
    if (rep == .none) return .none;
    if (v != .v or rep != .int) return v;
    const from = l.f.typeOf(v.v);
    if (!from.isInt() or from == rep.int.ty) return v;
    return .{ .v = try l.resize(v.v, .{ .ty = from, .bits = @intCast(from.bits()), .signed = false }, rep.int.ty) };
}

/// Those that give an `int` have it with 32 bits, which it has nearly everywhere.
fn fitted(l: *Lower, v: Value, ty: Type) Error!Value {
    if (l.m.arch != .avr or v != .v) return v;
    const from = l.f.typeOf(v.v);
    const rep = l.repOf(ty);
    if (rep != .int or !from.isInt() or from == rep.int.ty) return v;
    return .{ .v = try l.resize(v.v, .{ .ty = from, .bits = @intCast(from.bits()), .signed = true }, rep.int.ty) };
}

/// `into`: where an object goes that it gives.
fn builtin(l: *Lower, i: u32, x: *const Tree, b: features.Builtin, into: ?Ref) Error!Value {
    const u = l.u;
    const args = u.list(x.b);
    switch (b) {
        .__builtin_is_constant_evaluated => return .{ .v = try l.con(.i8, 0) },
        .__builtin_constant_p => {
            const v = try l.m.tryValue(args[0]);
            const yes = if (v) |n| n == .int or n == .real else false;
            return .{ .v = try l.con(.i32, @intFromBool(yes)) };
        },
        .__builtin_huge_val, .__builtin_huge_valf, .__builtin_huge_vall => return real(l, x.ty, std.math.inf(f128)),
        .__builtin_nan, .__builtin_nanf, .__builtin_nanl => return real(l, x.ty, std.math.nan(f128)),
        .__builtin_addressof => return .{ .v = try l.address(args[0]) },
        .__builtin_assume => return .none,
        .__builtin_unreachable => {
            try opt.ubsan.never(l, .@"unreachable");
            return .none;
        },
        .__builtin_trap => {
            try l.stop(.trap);
            return .none;
        },
        .__builtin_abort => {
            l.nothrow = true;
            _ = try l.call(.{ .sym = try l.m.library("abort") }, false, .none, try l.abiRep(.none, 0), &.{}, true, null);
            return .none;
        },
        .__builtin_expect => {
            const v = try l.expr(args[0]);
            try l.discard(args[1]);
            return v;
        },
        .__builtin_launder, .__builtin_extract_return_addr => return l.expr(args[0]),
        .__builtin_assume_aligned => {
            const v = try l.expr(args[0]);
            for (args[1..]) |a| try l.discard(a);
            return v;
        },
        .__builtin_assume_dereferenceable => {
            for (args) |a| try l.discard(a);
            return .none;
        },
        .__builtin_prefetch => {
            const p = (try l.expr(args[0])).v;
            var how: opt.prefetch.How = .{};
            for (args[1..], 0..) |a, k| {
                try l.discard(a);
                const n = switch (try l.m.tryValue(a) orelse continue) {
                    .int => |n| n,
                    else => continue,
                };
                if (k == 0) how.write = n == 1 else if (k == 1 and n >= 0 and n < 3) how.locality = @intCast(n);
            }
            var buffer: [80]u8 = undefined;
            // SPARC V8 has no such instruction.
            const line = if (l.m.arch == .sparc) null else opt.prefetch.line(&buffer, l.m.arch, how) catch unreachable;
            if (line) |y| _ = try l.blob(y[1], &.{.{ p, Loc.gp(y[0]) }}, .{});
            return .none;
        },
        .__builtin_frame_address, .__builtin_return_address => {
            const level = try l.m.tryValue(args[0]) orelse return l.no(i, "the level must be a constant");
            if (level != .int) return l.no(i, "the level must be a constant");
            if (level.int != 0) return .{ .v = try state.frameOf(l, i, level.int, b == .__builtin_return_address) };
            if (b == .__builtin_return_address and l.m.arch.isBpf()) return l.no(i, "no function knows its return address on this processor");
            const v = try l.add(.{ .op = .frame, .ty = l.ptr, .imm = @intFromBool(b == .__builtin_frame_address) });
            if (b == .__builtin_frame_address or !l.m.o.signed_returns) return .{ .v = v };
            // The signature is between bit 48 and the top, but for bit 55, which says what all of
            // them were: programs have addresses of 48 bits.
            const above: i64 = -1 << 48;
            const top = try l.binc(.sar, .i64, try l.binc(.shl, .i64, v, 8), 63);
            return .{ .v = try l.bin(.@"or", .i64, try l.binc(.@"and", .i64, v, ~above), try l.binc(.@"and", .i64, top, above)) };
        },
        .__builtin_thread_pointer => {
            const text = if (l.m.format == .elf) cpu.threadPointer(l.m.arch) else null;
            return .{ .v = (try l.blob(text orelse return l.no(i, "__builtin_thread_pointer is not supported on this target"), &.{}, .{ .ret = .{ .{ .ty = l.ptr, .loc = l.reg(0) }, .{} } }))[0] };
        },
        .__builtin_alloca => return .{ .v = try l.allocate((try l.expr(args[0])).v, 16) },
        .__builtin_memcpy, .__builtin_memmove, .__builtin_memset, .__builtin_memcmp, .__builtin_memchr, .__builtin_strlen => {
            const name = @tagName(b)["__builtin_".len..];
            return try mem_calls.code(l, i, name, args) orelse library(l, x, name, args);
        },
        .__builtin_operator_new => return library(l, x, gen_object.newName(l, false), args),
        .__builtin_operator_delete => return library(l, x, if (u.target.msvc()) ms_gen.memoryName(l, .delete, false, false) else "_ZdlPv", args),
        .__builtin_bswap16, .__builtin_bswap32, .__builtin_bswap64 => {
            const v = (try l.expr(args[0])).v;
            const ty = l.f.typeOf(v);
            if (ty == .i16) return .{ .v = try l.bin(.@"or", .i16, try l.binc(.shl, .i16, v, 8), try l.binc(.shr, .i16, v, 8)) };
            return .{ .v = try l.un(.bswap, ty, v) };
        },
        .__builtin_clz, .__builtin_clzl, .__builtin_clzll, .__builtin_ctz, .__builtin_ctzl, .__builtin_ctzll, .__builtin_popcount, .__builtin_popcountl, .__builtin_popcountll, .__builtin_parity, .__builtin_parityl, .__builtin_parityll, .__builtin_ffs, .__builtin_ffsl, .__builtin_ffsll => {
            const v = (try l.expr(args[0])).v;
            const ty = l.f.typeOf(v);
            switch (b) {
                .__builtin_clz, .__builtin_clzl, .__builtin_clzll => try opt.ubsan.zeros(l, .clz, v),
                .__builtin_ctz, .__builtin_ctzl, .__builtin_ctzll => try opt.ubsan.zeros(l, .ctz, v),
                else => {},
            }
            const r = switch (b) {
                .__builtin_clz, .__builtin_clzl, .__builtin_clzll => try leadingZeros(l, ty, v),
                .__builtin_ctz, .__builtin_ctzl, .__builtin_ctzll => try l.un(.ctz, ty, v),
                // The place of the lowest bit from 1, and 0 when there is none.
                .__builtin_ffs, .__builtin_ffsl, .__builtin_ffsll => try l.sel(ty, try l.cmpc(.eq, ty, v, 0), v, try l.binc(.add, ty, try l.un(.ctz, ty, v), 1)),
                .__builtin_parity, .__builtin_parityl, .__builtin_parityll => try l.binc(.@"and", ty, try bitCount(l, ty, v), 1),
                else => try bitCount(l, ty, v),
            };
            return .{ .v = if (ty == .i64) try l.conv(.trunc, .i32, .i64, r) else r };
        },
        .__builtin_va_start, .__builtin_va_end, .__builtin_va_copy => return variadic.code(l, i, x, b),
        .__builtin_coro_resume, .__builtin_coro_destroy, .__builtin_coro_done, .__builtin_coro_promise, .__builtin_coro_noop, .__builtin_coro_frame, .__builtin_coro_size => return gen_coroutine.builtin(l, i, x),
        .__builtin_add_overflow, .__builtin_sub_overflow, .__builtin_mul_overflow => return overflow.code(l, x, b),
        .__builtin_shufflevector, .__builtin_reduce_add, .__builtin_reduce_mul, .__builtin_reduce_and, .__builtin_reduce_or, .__builtin_reduce_xor, .__builtin_reduce_max, .__builtin_reduce_min => return vectors.builtinCode(l, x, b),
        .ia32_function => return x86_vectors.builtin(l, i, x),
        .general_function => return x86_vectors.generalCode(l, i, x),
        else => return if (builtins.has(b)) builtins.code(l, i, x, b) else try atomics.code(l, i, x, b, into) orelse l.no(i, "code for this built-in function is not supported yet"),
    }
}

/// A function of the C library with arguments and result as the tree has them.
pub fn library(l: *Lower, x: *const Tree, name: []const u8, args: []const u32) Error!Value {
    var values: [4]Value = undefined;
    var reps: [4]Rep = undefined;
    for (args, 0..) |a, k| {
        values[k] = try l.expr(a);
        reps[k] = l.repOf(l.u.tree(a).ty);
    }
    if (x.loc != 0) l.loc = x.loc;
    try ubsan.libraryArguments(l, name, values[0..args.len]);
    return l.callNamed(if (try twin.libraryName(l, name, l.repOf(x.ty), reps[0..args.len])) |n| n else name, l.repOf(x.ty), values[0..args.len], reps[0..args.len]);
}

pub fn leadingZeros(l: *Lower, ty: Ty, v: V) Error!V {
    if (l.m.arch != .x86_64 or l.m.features.lzcnt) return l.un(.clz, ty, v);
    const text = if (ty == .i64) "\tbsrq %rax, %rax\n" else "\tbsrl %eax, %eax\n";
    const r = (try l.blob(text, &.{.{ v, Loc.gp(0) }}, .{ .ret = .{ .{ .ty = ty, .loc = Loc.gp(0) }, .{} } }))[0];
    return l.binc(.xor, ty, r, ty.bits() - 1);
}
pub fn bitCount(l: *Lower, ty: Ty, v: V) Error!V {
    if (l.m.arch != .x86_64 or l.m.features.popcnt) return l.un(.popcnt, ty, v);
    // Sums of pairs, of fours, of bytes, then all bytes at once.
    const fives: i64 = 0x5555_5555_5555_5555;
    const threes: i64 = 0x3333_3333_3333_3333;
    const fifteens: i64 = 0x0f0f_0f0f_0f0f_0f0f;
    const ones: i64 = 0x0101_0101_0101_0101;
    const a = try l.bin(.sub, ty, v, try l.bin(.@"and", ty, try l.binc(.shr, ty, v, 1), try l.con(ty, fives)));
    const b = try l.bin(.add, ty, try l.bin(.@"and", ty, a, try l.con(ty, threes)), try l.bin(.@"and", ty, try l.binc(.shr, ty, a, 2), try l.con(ty, threes)));
    const c = try l.bin(.@"and", ty, try l.bin(.add, ty, b, try l.binc(.shr, ty, b, 4)), try l.con(ty, fifteens));
    return l.binc(.shr, ty, try l.bin(.mul, ty, c, try l.con(ty, ones)), ty.bits() - 8);
}
