//! @zpm/cxx: `-fsanitize=undefined` for C++: where the source is, what its types are called, and
//! which of the checks of the optimizer's ubsan.sig each expression gets. The code generator calls
//! these functions where it makes the instructions that a check is about.
//!
//! The checks are those of Clang, with its exceptions: an array at the end of a class may be longer
//! than it says, and the address right behind an array is fine as long as nobody uses it. Whether
//! an object is large enough for its type is asked where the expression itself says which object it
//! is, in optimized code. Not looked for: what needs type information (`vptr`, `function`).

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");
const half16 = @import("half.sig");
const debug = @import("debug.sig");
const gen_virtual = @import("gen_virtual.sig");
const layout = @import("layout.sig");
const checks = opt.ubsan;
const ir = opt.ir;
const V = ir.V;
const none = base.none;
const Type = types.Type;
const Kind = lex.Kind;
const Lower = lower.Lower;
const Error = lower.Error;
const Value = lower.Value;
const Rep = lower.Rep;
const Int = lower.Int;
const LVal = lower.LVal;

/// Says where a position of the source is.
pub const Sites = struct {
    ctx: *anyopaque,
    place: *const fn (ctx: *anyopaque, loc: u32) checks.Place,
};

/// What the program says about the function `d` in its attributes.
pub const Asked = struct {
    no_ubsan: checks.Set = .{},
    no_tsan: bool = false,
    no_coverage: bool = false,
};
/// An instance of a template has the attributes of the template.
pub fn asked(u: *const unit.Unit, d0: u32) Asked {
    var r: Asked = .{};
    var d = d0;
    for (0..8) |_| {
        if (d == none) break;
        if (u.linkageOf(d)) |k| {
            r.no_ubsan.bits |= k.no_ubsan;
            r.no_tsan = r.no_tsan or k.no_tsan;
            r.no_coverage = r.no_coverage or k.no_coverage;
        }
        d = u.decl(d).from;
    }
    return r;
}

/// The checks of a function: the options without what its attributes leave out.
pub fn options(m: *const module.Module, a: *const Asked) checks.Options {
    var o = m.o.ubsan;
    o.on = o.on.without(a.no_ubsan);
    // -fwrapv gives these a meaning.
    if (m.o.wrapv) o.on = o.on.without(.of(&.{ .signed_integer_overflow, .shift_base, .pointer_overflow }));
    // -ftrapv is no sanitizer: no attribute leaves it out.
    if (m.o.trap_overflow and !o.on.has(.signed_integer_overflow)) {
        o.turn(.of(&.{.signed_integer_overflow}), true);
        o.turnTrap(.of(&.{.signed_integer_overflow}), true);
    }
    return o;
}

pub fn place(l: *Lower) Error!checks.Place {
    return placeOf(l, l.loc);
}
fn placeOf(l: *Lower, loc: u32) checks.Place {
    const s = l.m.sites orelse return .{};
    return s.place(s.ctx, loc);
}

pub fn typeOf(l: *Lower, ty: Type) Error!checks.Type {
    const name = try debug.typeName(l.m, ty);
    const t = &l.u.types;
    switch (l.repOf(ty)) {
        .int, .wide => |i| switch (t.kind(ty)) {
            .pointer, .lref, .rref, .nullptr, .member_ptr => {},
            else => return .int(i.bits, i.signed, name),
        },
        .half => return .float(16, name),
        .flt => |f| return .float(@intCast(f.bits()), name),
        .x87 => return .float(80, name),
        .quad, .twin => return .float(128, name),
        .none, .mem => {},
    }
    return .other(name);
}

fn operationOf(op: Kind) ?checks.Operation {
    return switch (op) {
        .plus => .add,
        .minus => .sub,
        .star => .mul,
        else => null,
    };
}

/// `r` is the sum, difference or product, not yet cut to the bits of `i`.
pub fn result(l: *Lower, op: Kind, i: Int, a: V, b: V, r: V, ty_: Type) Error!void {
    const ty = i.ty;
    const full: Int = .{ .ty = ty, .bits = @intCast(ty.bits()), .signed = i.signed };
    var bad = if (i.bits == ty.bits() or (op == .star and 2 * @as(u32, i.bits) > ty.bits())) try l.overflows(op, full, a, b, r) else none;
    if (i.bits != ty.bits()) {
        const cut = try l.cmp(.ne, ty, try l.wrap(r, i, null), r);
        bad = if (bad == none) cut else try l.bin(.@"or", .i8, bad, cut);
    }
    const rep: Rep = .{ .int = i };
    try checks.overflow(l, operationOf(op).?, i.signed, .{ .x = .{ .v = a }, .rep = rep }, .{ .x = .{ .v = b }, .rep = rep }, bad, ty_);
}

/// `a op b` for an expression of the program with sides of type `ty`.
pub fn arith(l: *Lower, op: Kind, rep: Rep, a: Value, b: Value, ty: Type) Error!Value {
    switch (rep) {
        .wide => |i| return .{ .pair = try wide(l, op, i, a.pair, b.pair, ty) },
        .int => {
            l.site = ty;
            defer l.site = null;
            return l.arith(op, rep, a, b);
        },
        else => return l.sourceArith(op, rep, a, b),
    }
}
/// The same with more than 64 bits.
fn wide(l: *Lower, op: Kind, i: Int, a: [2]V, b: [2]V, ty: Type) Error![2]V {
    if (op == .slash or op == .percent) try checks.wideDivision(l, i, a, b, ty);
    const o = operationOf(op) orelse return l.wideArith(op, i, a, b);
    if (checks.overflowCheck(l, i.signed) == null) return l.wideArith(op, i, a, b);
    const raw = try l.wideArith(op, .{ .ty = .i64, .bits = 128, .signed = i.signed }, a, b);
    const r = try l.wrapWide(raw, i);
    var bad = try checks.wideWrong(l, o, i.signed, a, b, raw);
    if (i.bits != 128) bad = try l.bin(.@"or", .i8, bad, try l.compare(.bang_equal, .{ .wide = i }, .{ .pair = raw }, .{ .pair = r }));
    const rep: Rep = .{ .wide = i };
    try checks.overflow(l, o, i.signed, .{ .x = .{ .pair = a }, .rep = rep }, .{ .x = .{ .pair = b }, .rep = rep }, bad, ty);
    return r;
}

/// `a << n` or `a >> n`: `a` of type `ty`, `n` of type `by` as the program has it.
pub fn shift(l: *Lower, op: Kind, rep: Rep, a: Value, n: Value, ty: Type, by: Type) Error!Value {
    const from = l.repOf(by);
    const k = try l.convert(n, from, rep);
    const i = switch (rep) {
        .int, .wide => |i| i,
        else => return error.Unsupported,
    };
    const tys = [2]Type{ ty, by };
    try checks.shiftCount(l, i.bits, .{ .x = a, .rep = rep }, .{ .x = n, .rep = from }, &tys);
    const r = try l.arith(op, rep, a, k);
    // C++20 says what a shift to the left gives, whatever the number is.
    if (op != .less_less or !i.signed or l.u.options.standard >= 20 or !checks.on(l, .shift_base)) return r;
    // Before, the bits of the number itself had to stay, also where the sign is.
    var plain = i;
    plain.signed = false;
    const back: Value, const want: Value = if (rep == .int)
        .{ .{ .v = try l.bin(.shr, i.ty, try l.wrap(r.v, plain, null), k.v) }, .{ .v = try l.wrap(a.v, plain, null) } }
    else
        .{ .{ .pair = try l.wideArith(.greater_greater, plain, try l.wrapWide(r.pair, plain), k.pair) }, .{ .pair = try l.wrapWide(a.pair, plain) } };
    const lost = try l.compare(.bang_equal, if (rep == .int) .{ .int = plain } else .{ .wide = plain }, back, want);
    try checks.shiftLeft(l, .{ .x = a, .rep = rep }, .{ .x = n, .rep = from }, lost, &tys);
    return r;
}

// ---- pointers ----

fn plainTree(u: *const unit.Unit, e0: u32) u32 {
    var e = e0;
    while (e != none and u.tree(e).op == .paren) e = u.tree(e).a;
    return e;
}
/// The array whose first element `e`, a pointer, points at because arrays turn into pointers.
fn decayed(u: *const unit.Unit, e0: u32) ?u32 {
    const e = plainTree(u, e0);
    if (e == none or u.tree(e).op != .cast) return null;
    const a = plainTree(u, u.tree(e).a);
    return if (a != none and u.types.kind(u.tree(a).ty) == .array) a else null;
}
/// A member at the end of its class, or of a union: programs give those more room than they say.
fn isLast(u: *const unit.Unit, e: u32) bool {
    const x = u.tree(e);
    if (x.op != .member or u.decl(x.b).kind != .field) return false;
    const class = u.memberOf(x.b) orelse return true;
    if (u.classOf(class).key == .@"union") return true;
    const fields = u.fieldsOf(class);
    return fields.len == 0 or fields[fields.len - 1] == x.b;
}

/// `r` is `p`, the value of tree `e`, plus or minus `n` bytes, which are `k` elements of type `of`;
/// `x`: the index as the program has it, of type `by`. `edge`: only an address is made.
pub fn moved(l: *Lower, e: u32, p: V, r: V, k: V, n: V, x: Value, by: Type, of: Type, minus: bool, edge: bool) Error!void {
    if (l.san.on.empty()) return;
    const u = l.u;
    if (decayed(u, e)) |a| {
        if (!checks.on(l, .array_bounds)) return;
        const ty = u.tree(a).ty;
        const flags = u.types.node(ty).flags;
        if (flags.unknown or flags.by_expr or isLast(u, a)) return;
        const len = u.types.arrayLen(ty);
        const at = if (minus) try l.un(.neg, l.ptr, k) else k;
        if (l.f.constOf(k)) |c0| {
            const c = if (minus) -%c0 else c0;
            if (c >= 0 and (@as(u64, @intCast(c)) < len or (edge and @as(u64, @intCast(c)) == len))) return;
        }
        return checks.bounds(l, at, try l.con(l.ptr, @bitCast(len)), edge, .{ .x = x, .rep = l.repOf(by) }, &.{ ty, by });
    }
    if (!checks.on(l, .pointer_overflow)) return;
    if (l.f.constOf(k)) |c| if (c == 0) return;
    const from = switch (l.repOf(by)) {
        .int, .wide => |i| i,
        else => return,
    };
    const size = try l.sizeOf(of);
    // Whether the number of bytes is right too; a narrow index cannot make it too large.
    const large = if (size <= 1 or (size < 1 << 31 and from.bits < l.ptr.bits() and l.ptr == .i64)) none else try l.overflows(.star, if (from.signed) l.ptrDiff() else l.ptrInt(), k, try l.con(l.ptr, @bitCast(size)), n);
    const sign: checks.Sign = if (from.signed) .{ .value = try l.cmpc(if (minus) .sgt else .slt, l.ptr, k, 0) } else if (minus) .down else .up;
    try checks.offset(l, p, r, sign, large);
}

/// The size and alignment where they are known; what is not complete has none.
fn measure(l: *Lower, ty: Type) Error!?types.Types.Size {
    const t = &l.u.types;
    var x = ty;
    while (t.kind(x) == .array) {
        if (t.node(x).flags.unknown or t.node(x).flags.by_expr) return null;
        x = t.node(x).a;
    }
    switch (t.kind(x)) {
        .void, .func => return null,
        .record => if (!l.u.classOf(l.u.classType(x).?).complete) return null,
        else => {},
    }
    return try l.measure(ty);
}
/// `r`, which tree `e` names, is about to be used. What is part of a variable is there, and what a
/// reference is bound to was looked at then; what a pointer leads to has to be asked for.
pub fn reach(l: *Lower, e0: u32, use: checks.Use, r: LVal) Error!void {
    if (r.bits != null or r.register != none or l.san.on.empty()) return;
    const u = l.u;
    const e = plainTree(u, e0);
    const x = u.tree(e).*;
    if (x.op != .unary or x.sub != @backingInt(Kind.star)) return;
    // An element of an array that has a name, or is a member: the bounds say enough, and in a packed
    // class it may be anywhere.
    const p = plainTree(u, x.a);
    if (u.tree(p).op == .binary) if (decayed(u, u.tree(p).a)) |a| {
        const y = u.tree(a);
        if (y.op != .unary or y.sub != @backingInt(Kind.star)) return;
    };
    const z = try measure(l, r.ty) orelse return;
    const alignment = if (r.ref.loose != 0) @min(z.alignment, r.ref.loose) else z.alignment;
    if (x.loc != 0) l.loc = x.loc;
    const at = try l.addr(r.ref);
    try checks.address(l, use, at, alignment, r.ty);
    try enough(l, use, e, false, at, alignment, try needed(l, r.ty, z.size), r.ty);
}
/// A member of the object at `p` is about to be named, or called. `e`: the tree of the object, or
/// with `arrow` of the pointer to it.
pub fn object(l: *Lower, e0: u32, arrow: bool, use: checks.Use, p: V) Error!void {
    if (l.san.on.empty()) return;
    const u = l.u;
    const e = plainTree(u, e0);
    const x = u.tree(e).*;
    if (!arrow) return reach(l, e, use, .{ .ref = .{ .p = p }, .ty = x.ty });
    // Whoever called this function has asked.
    if (x.op == .this or u.types.kind(x.ty) != .pointer) return;
    const ty = u.types.pointee(x.ty);
    const z = try measure(l, ty) orelse return;
    if (x.loc != 0) l.loc = x.loc;
    try checks.address(l, use, p, z.alignment, ty);
    try enough(l, use, e, true, p, z.alignment, try needed(l, ty, z.size), ty);
}
/// A constructor makes an object of type `ty` at `p`, or `new` several: `size` bytes. `e`: the tree of
/// the pointer that the program gives for that, or none.
pub fn constructed(l: *Lower, e: u32, p: V, ty: Type, size: u64) Error!void {
    if (l.san.on.empty()) return;
    const z = try measure(l, ty) orelse return;
    try checks.address(l, .constructor_call, p, z.alignment, ty);
    if (e != none) try enough(l, .constructor_call, e, true, p, z.alignment, size, ty);
}
/// Tree `e` said that an object of class `from` is one of a class made from that, `to`; `p`: where
/// that one is then. `pointer`: `e` is a pointer to it and may be null.
pub fn downcast(l: *Lower, e: u32, pointer: bool, p: V, from: Type, to: Type) Error!void {
    if (l.san.on.empty()) return;
    const u = l.u;
    const a = u.classType(from) orelse return;
    const b = u.classType(to) orelse return;
    if (a == b or !u.classOf(a).complete or !u.classOf(b).complete) return;
    _ = try layout.findBase(u, b, a) orelse return;
    const z = try l.measure(to);
    if (u.tree(e).loc != 0) l.loc = u.tree(e).loc;
    const use: checks.Use = if (pointer) .downcast_pointer else .downcast_reference;
    try checks.address(l, use, p, z.alignment, to);
    try enough(l, use, e, pointer, p, z.alignment, try needed(l, to, z.size), to);
}

// ---- how much room there is ----

/// The bytes an object of type `ty` and this size needs: others may use what is behind its last member.
fn needed(l: *Lower, ty: Type, size: u64) Error!u64 {
    const class = l.u.classType(ty) orelse return size;
    try layout.layOut(l.u, class);
    const n = l.u.classOf(class).data_size;
    return if (n != 0) @min(n, size) else size;
}
/// `size` bytes at `p` are used. `e`: the tree of what is there, or with `pointer` of `p`.
fn enough(l: *Lower, use: checks.Use, e: u32, pointer: bool, p: V, alignment: u32, size: u64, ty: Type) Error!void {
    if (!l.m.o.optimize or !checks.on(l, .object_size)) return;
    const r = (if (pointer) try pointee(l, e, 0) else try placeIn(l, e, 0)) orelse return;
    const left: u64 = if (r.off < 0) 0 else @intCast(@max(0, r.size -| r.off));
    if (left < size) try checks.tooSmall(l, use, p, alignment, ty);
}
/// The size of an object that has a name, and how far into it something is.
const Room = struct { size: i64, off: i64 = 0 };
fn entire(l: *Lower, ty: Type) Error!?Room {
    const z = try measure(l, ty) orelse return null;
    return .{ .size = std.math.cast(i64, z.size) orelse return null };
}
/// Which object the lvalue `e` is in; null: nobody knows.
fn placeIn(l: *Lower, e: u32, depth: u32) Error!?Room {
    if (depth > 50 or e == none) return null;
    const u = l.u;
    const x = u.tree(e).*;
    switch (x.op) {
        .paren => return placeIn(l, x.a, depth + 1),
        .string => return entire(l, x.ty),
        .name => {
            const d = u.decl(x.a);
            // What another file has, or replaces, may be larger.
            if ((d.kind != .variable and d.kind != .parameter) or u.types.isRef(d.ty) or d.flags.@"extern" or d.flags.weak) return null;
            return entire(l, d.ty);
        },
        .unary => return if (x.sub == @backingInt(Kind.star)) pointee(l, x.a, depth + 1) else null,
        .member => {
            const d = u.decl(x.b);
            if (d.kind != .field or u.types.isRef(d.ty)) return null;
            var r = (if (x.flags.arrow) try pointee(l, x.a, depth + 1) else try placeIn(l, x.a, depth + 1)) orelse return null;
            try layout.layOut(u, u.memberOf(x.b) orelse return null);
            const f = u.fieldOf(x.b);
            if (f.is_bits) return null;
            r.off +|= std.math.cast(i64, f.offset) orelse return null;
            return r;
        },
        .cast => {
            const r = try placeIn(l, x.a, depth + 1) orelse return null;
            return related(l, r, u.tree(x.a).ty, x.ty, @fromBackingInt(x.sub));
        },
        else => return null,
    }
}
/// Which object the pointer `e` points into.
fn pointee(l: *Lower, e: u32, depth: u32) Error!?Room {
    if (depth > 50 or e == none) return null;
    const u = l.u;
    const t = &u.types;
    const x = u.tree(e).*;
    if (t.kind(x.ty) != .pointer) return null;
    switch (x.op) {
        .paren => return pointee(l, x.a, depth + 1),
        .unary => return if (x.sub == @backingInt(Kind.amp)) placeIn(l, x.a, depth + 1) else null,
        .cast => {
            const y = u.tree(x.a);
            if (t.kind(y.ty) == .array) return placeIn(l, x.a, depth + 1);
            // What a variable points at is known only when it runs.
            if (t.kind(y.ty) != .pointer or y.category != .prvalue) return null;
            const r = try pointee(l, x.a, depth + 1) orelse return null;
            return related(l, r, t.pointee(y.ty), t.pointee(x.ty), @fromBackingInt(x.sub));
        },
        .binary => {
            const minus = x.sub == @backingInt(Kind.minus);
            if (!minus and x.sub != @backingInt(Kind.plus)) return null;
            const swap = t.kind(u.tree(x.a).ty) != .pointer;
            var r = try pointee(l, if (swap) x.b else x.a, depth + 1) orelse return null;
            const v = try l.m.tryValue(if (swap) x.a else x.b) orelse return null;
            if (v != .int) return null;
            const n = std.math.cast(i64, v.int) orelse return null;
            const of = try measure(l, t.pointee(x.ty)) orelse return null;
            const by = n *| (std.math.cast(i64, of.size) orelse return null);
            r.off = if (minus) r.off -| by else r.off +| by;
            return r;
        },
        else => return null,
    }
}
/// `r` seen as a `to`: a base of `from`, or a class that has it as one, is somewhere else.
fn related(l: *Lower, r0: Room, from: Type, to: Type, kind: unit.CastKind) Error!?Room {
    if (kind == .reinterpret) return r0;
    if (kind == .dynamic or kind == .bit) return null;
    const c = try gen_virtual.differ(l, from, to) orelse return r0;
    var r = r0;
    if (try layout.findBase(l.u, c[0], c[1])) |q| {
        if (q.through != none or q.ambiguous) return null;
        r.off +|= std.math.cast(i64, q.offset) orelse return null;
    } else if (try layout.findBase(l.u, c[1], c[0])) |q| {
        if (q.through != none or q.ambiguous) return null;
        r.off -|= std.math.cast(i64, q.offset) orelse return null;
    }
    return r;
}
/// The address of tree `e`, which a reference is bound to.
pub fn bound(l: *Lower, e: u32) Error!V {
    const p = try l.address(e);
    try reach(l, e, .reference_binding, .{ .ref = .{ .p = p }, .ty = l.u.tree(e).ty });
    return p;
}

// ---- values ----

/// `v` was read from `r`: some types have fewer values than their memory.
pub fn loaded(l: *Lower, r: LVal, v: Value) Error!void {
    if (l.san.on.empty() or v != .v) return;
    const u = l.u;
    switch (u.types.kind(r.ty)) {
        .bool => if (r.bits == null) try checks.boolean(l, v.v, r.ty),
        .enum_ => {
            if (!checks.on(l, .@"enum")) return;
            const d = u.types.declOf(r.ty) orelse return;
            // With a type of its own it has all the values of that.
            if (u.decl(d).flags.static or !u.decl(d).flags.defined) return;
            const i = switch (l.repOf(r.ty)) {
                .int => |i| i,
                else => return,
            };
            try checks.enumeration(l, v.v, i, widthOf(u, d, i.signed), r.ty);
        },
        else => {},
    }
}
/// The bits that all values of the enumeration `d` need.
fn widthOf(u: *const unit.Unit, d: u32, signed: bool) u32 {
    var n: u32 = 1;
    var e = u.scope(u.decl(d).inner).first;
    while (e != none) : (e = u.decl(e).sibling) {
        const x = u.decl(e);
        if (x.kind != .enumerator) continue;
        const v = x.a | (@as(u64, x.b) << 32);
        const bits: u32 = if (!signed) 64 - @clz(v) else 65 - @as(u32, @clz(if (v >> 63 != 0) ~v else v));
        n = @max(n, bits);
    }
    return n;
}

/// A number becomes another one: `rf` and `rt` are how the two are kept.
pub fn conversion(l: *Lower, x: Value, rf: Rep, rt: Rep, from: Type, to: Type) Error!void {
    if (!checks.on(l, .float_cast_overflow)) return;
    const i = switch (rt) {
        .int, .wide => |i| i,
        else => return,
    };
    const tys = [2]Type{ from, to };
    switch (rf) {
        .flt => |t| try checks.floatToInt(l, x.v, t, .{ .x = x, .rep = rf }, i, &tys),
        .half => try checks.floatToInt(l, try half16.widen(l, x.v), .f32, .{ .x = x, .rep = rf }, i, &tys),
        .x87, .quad, .twin => try checks.longToInt(l, .{ .x = x, .rep = rf }, i, .{ .gt = Kind.greater, .ge = Kind.greater_equal, .lt = Kind.less, .minus = Kind.minus }, &tys),
        else => {},
    }
}

/// The arguments of a call of `f`, which may want no null pointers there. `self`: the first one is
/// the object, which counts.
pub fn arguments(l: *Lower, f: u32, args: []const lower.Arg, self: bool) Error!void {
    if (f == none or !checks.on(l, .nonnull_attribute)) return;
    const u = l.u;
    const d = u.decl(f);
    const k: *const unit.Linkage = blk: {
        if (u.linkageOf(f)) |own| if (own.nonnull != 0) break :blk own;
        // The C library's own functions say it without words.
        if (self or !l.m.o.builtins or !d.flags.c_linkage or d.flags.defined or u.memberOf(f) != null) return;
        const w = checks.wanted(u.text(d.name)) orelse return;
        const size = if (w.size) |n| if (n < args.len and args[n].x == .v) args[n].x.v else return else none;
        for (args, 0..) |a, n| {
            if (!w.has(n) or a.x != .v or u.types.kind(a.ty orelse continue) != .pointer) continue;
            try checks.argument(l, a.x.v, @intCast(n + 1), .{}, size);
        }
        return;
    };
    for (args, 0..) |a, n| {
        if (n >= 32) return;
        if ((k.nonnull >> @intCast(n)) & 1 == 0 or a.x != .v or (self and n == 0)) continue;
        if (l.u.types.kind(a.ty orelse continue) != .pointer) continue;
        try checks.argument(l, a.x.v, @intCast(n + 1), placeOf(l, k.nonnull_loc), none);
    }
}
/// The same for `__builtin_memcpy` and others of the C library that the compiler knows itself.
pub fn libraryArguments(l: *Lower, name: []const u8, values: []const Value) Error!void {
    if (!checks.on(l, .nonnull_attribute)) return;
    const w = checks.wanted(name) orelse return;
    const size = if (w.size) |n| if (n < values.len and values[n] == .v) values[n].v else return else none;
    for (values, 0..) |x, n| if (w.has(n) and x == .v) try checks.argument(l, x.v, @intCast(n + 1), .{}, size);
}
/// `v` is about to be returned.
pub fn returned(l: *Lower, v: Value) Error!void {
    if (v != .v or l.g.what != .function or !checks.on(l, .returns_nonnull_attribute)) return;
    const k = l.u.linkageOf(l.g.decl) orelse return;
    if (k.returns_nonnull) try checks.returned(l, v.v, placeOf(l, k.nonnull_loc));
}
/// The end of a function that gives back a value. Behind a `return` nothing gets here.
pub fn end(l: *Lower) Error!void {
    if (!checks.on(l, .@"return") or !isReached(l)) return;
    if (l.u.decl(l.g.decl).loc != 0) l.loc = l.u.decl(l.g.decl).loc;
    return checks.never(l, .@"return");
}
fn isReached(l: *const Lower) bool {
    if (l.cur == 0 or l.f.blocks[l.cur].first != none) return true;
    for (0..l.f.nb) |b| {
        const t = l.f.blocks[b].last;
        if (t == none or !l.f.insts[t].op.isTerm()) continue;
        for (l.f.succs(@intCast(b))) |s| if (s == l.cur) return true;
    }
    return false;
}
