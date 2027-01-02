//! @zpm/cxx: sizes, and where the parts of a class are, by the Itanium C++ ABI (section 2.4).
//!
//! `data_size` is where a derived class or a [[no_unique_address]] member may put its own data:
//! the padding at the end of a class that is no POD is used again. Bit-fields for Windows follow
//! Microsoft's rules, as GCC does there. Classes for Visual C++ are laid out by ms_layout.sig.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const ms_layout = @import("ms_layout.sig");

const none = base.none;
const Error = base.Error;
const Unit = unit.Unit;
const Type = types.Type;
const Size = types.Types.Size;

/// Of a complete type; an error at `loc` for the others.
pub fn sizeOf(u: *Unit, t: Type, loc: u32) Error!Size {
    var z = try ownSize(u, t, loc);
    if (t.loose != .none) z.alignment = @min(z.alignment, t.loose.bytes());
    return z;
}
fn ownSize(u: *Unit, t: Type, loc: u32) Error!Size {
    if (u.types.scalarSize(t)) |z| return z;
    switch (u.types.kind(t)) {
        .member_ptr => return ms_layout.memberPointer(u, t),
        .array => {
            const n = u.types.node(t).*;
            if (n.flags.unknown) return u.fail(loc, "an array of unknown length has no size", none);
            if (n.flags.by_expr) return u.fail(loc, "the length of this array is not known", none);
            const e = try sizeOf(u, n.a, loc);
            const size = std.math.mul(u64, e.size, u.types.arrayLen(t)) catch return u.fail(loc, "the array is too large", none);
            if (size >= 1 << 60) return u.fail(loc, "the array is too large", none);
            return .{ .size = size, .alignment = e.alignment };
        },
        .enum_ => {
            const d = u.decl(u.types.node(t).b);
            if (d.a == none) return u.fail(loc, "the enumeration '{s}' is not complete", d.name);
            return sizeOf(u, .of(d.a), loc);
        },
        .record => {
            const d = u.types.node(t).b;
            const c = u.classOf(d);
            if (!c.complete) return u.fail(loc, "the class '{s}' is not complete", u.decl(d).name);
            try layOut(u, d);
            return .{ .size = c.size, .alignment = c.full_align };
        },
        // GNU C steps over them as over bytes.
        .func, .void => if (u.options.c) return .{ .size = 1, .alignment = 1 } else return u.fail(loc, if (u.types.kind(t) == .func) "a function has no size" else "void has no size", none),
        .atomic => {
            // Of a class: as large and aligned as an integer that holds it.
            const e = try sizeOf(u, u.types.node(t).a, loc);
            if (e.size == 0 or e.size > 16) return e;
            const n = std.math.ceilPowerOfTwoAssert(u32, @intCast(e.size));
            return .{ .size = n, .alignment = if (n <= u.target.atomicAlign()) @max(e.alignment, n) else e.alignment };
        },
        .special => return u.fail(loc, "this type has no size that is known before the program runs: that is not possible here, or not supported yet", none),
        .vector, .complex => return u.fail(loc, "a vector or complex number of this type is not supported", none),
        else => return u.fail(loc, "the size of this type is not known", none),
    }
}

fn alignUp(x: u64, a: u32) u64 {
    return std.mem.alignForward(u64, x, a);
}

/// Subobjects of empty classes that have a place: (class, offset low, high) on `Unit.stack`.
const Empties = struct {
    mark: u32,
    limit: u64,
};

const State = struct {
    u: *Unit,
    class: u32,
    c: *unit.Class,
    /// Data so far, in bytes, and as bits when a bit-field ended inside a byte.
    dsize: u64 = 0,
    bits: u64 = 0,
    size: u64 = 0,
    alignment: u32 = 1,
    empties: Empties,
    /// Microsoft's bit-fields: the unit being filled.
    ms_size: u32 = 0,
    ms_left: u32 = 0,

    fn raiseAlign(s: *State, a: u32) void {
        s.alignment = @max(s.alignment, a);
    }
    fn setData(s: *State, end: u64) void {
        s.dsize = end;
        s.bits = end * 8;
        s.size = @max(s.size, end);
    }
};

/// Whether an object of class `d` at `at` would have an empty subobject at the place of another of
/// the same type. `add`: it is put there; its empty subobjects are remembered.
fn meets(s: *State, d: u32, at: u64, as_base: bool, add: bool) Error!bool {
    const u = s.u;
    const c = u.classOf(d);
    if (s.empties.limit == 0) return false;
    if (c.empty_limit == 0 and !c.empty) return false;
    if (!c.empty and at >= s.empties.limit) return false;
    if (c.empty) {
        if (add) {
            _ = try u.stack.addAll(&.{ d, @truncate(at), @truncate(at >> 32) });
        } else {
            const all = u.stack.from(s.empties.mark);
            var i: usize = 0;
            while (i + 2 < all.len) : (i += 3) {
                if (all[i] == d and all[i + 1] == @as(u32, @truncate(at)) and all[i + 2] == @as(u32, @truncate(at >> 32))) return true;
            }
        }
    }
    for (u.basesOf(d)) |b| if (!b.virtual) {
        if (try meets(s, b.class, at + b.offset, true, add)) return true;
    };
    if (!as_base) for (0..c.nvbases) |k| {
        const v = u.extra.items[c.vbases + 3 * k ..][0..3];
        if (try meets(s, v[0], at + (v[1] | (@as(u64, v[2]) << 32)), true, add)) return true;
    };
    for (u.fieldsOf(d)) |f| if (try fieldMeets(s, u.decl(f).ty, at + u.fieldOf(f).offset, add)) return true;
    return false;
}

fn fieldMeets(s: *State, ty: Type, at: u64, add: bool) Error!bool {
    const u = s.u;
    var t = ty;
    var n: u64 = 1;
    while (u.types.kind(t) == .array) {
        if (u.types.node(t).flags.unknown) return false;
        n *|= u.types.arrayLen(t);
        t = u.types.node(t).a;
    }
    const d = u.classType(t) orelse return false;
    const z = u.classOf(d).size;
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        if (at + i * z >= s.empties.limit and !u.classOf(d).empty) break;
        // Later elements of a long array of empty ones cannot meet what comes at the start or the end.
        if (i * z > s.empties.limit and i + 1 < n) continue;
        if (try meets(s, d, at + i * z, false, add)) return true;
    }
    return false;
}

fn placeBase(s: *State, d: u32) Error!u64 {
    const u = s.u;
    const c = u.classOf(d);
    const a = if (s.c.is_packed) 1 else c.nv_align;
    if (c.empty) {
        // At the start if no other of its type is there, else behind the data.
        var at: u64 = 0;
        if (try meets(s, d, 0, true, false)) {
            at = alignUp(s.dsize, a);
            while (try meets(s, d, at, true, false)) at += a;
        }
        _ = try meets(s, d, at, true, true);
        s.size = @max(s.size, at + c.size);
        s.raiseAlign(a);
        return at;
    }
    var at = alignUp(s.dsize, a);
    while (try meets(s, d, at, true, false)) at += a;
    _ = try meets(s, d, at, true, true);
    s.setData(at + c.nv_size);
    s.raiseAlign(a);
    return at;
}

fn placeField(s: *State, f: u32) Error!void {
    const u = s.u;
    const d = u.decl(f);
    const x = u.fieldOf(f);
    const is_union = s.c.key == .@"union";
    if (x.is_bits) return placeBits(s, d, x, is_union);
    s.ms_size = 0;
    s.ms_left = 0;
    var z: Size = .{ .size = 8, .alignment = 8 };
    const k = u.types.kind(d.ty);
    if (k == .array and u.types.node(d.ty).flags.unknown) {
        // A flexible array member.
        z = try sizeOf(u, u.types.node(d.ty).a, d.loc);
        z.size = 0;
    } else z = try sizeOf(u, d.ty, d.loc);
    if (x.type_align != 0) z.alignment = x.type_align;
    // It takes that of the type away, not one that the member itself has.
    if (s.c.is_packed) z.alignment = 1;
    z.alignment = @max(z.alignment, d.alignment);
    if (s.c.pack != 0) z.alignment = @min(z.alignment, s.c.pack);
    const inner = u.classType(d.ty);
    s.raiseAlign(z.alignment);
    if (x.no_unique_address and inner != null) {
        const ic = u.classOf(inner.?);
        if (ic.empty) {
            var at: u64 = 0;
            if (!is_union and try meets(s, inner.?, 0, false, false)) {
                at = alignUp(s.dsize, z.alignment);
                while (try meets(s, inner.?, at, false, false)) at += z.alignment;
            }
            _ = try meets(s, inner.?, at, false, true);
            x.offset = at;
            s.size = @max(s.size, at + ic.size);
            return;
        }
        z.size = @max(ic.data_size, ic.nv_size);
    }
    if (is_union) {
        x.offset = 0;
        s.setData(@max(s.dsize, z.size));
        return;
    }
    var at = alignUp(s.dsize, z.alignment);
    while (try fieldMeets(s, d.ty, at, false)) at += z.alignment;
    _ = try fieldMeets(s, d.ty, at, true);
    x.offset = at;
    s.setData(at + z.size);
    if (x.no_unique_address and inner != null) s.size = @max(s.size, at + u.classOf(inner.?).size);
}

fn placeBits(s: *State, d: *unit.Decl, x: *unit.Field, is_union: bool) Error!void {
    const u = s.u;
    const z = try sizeOf(u, d.ty, d.loc);
    const tbits: u32 = @intCast(z.size * 8);
    if (x.bits > tbits) return u.fail(d.loc, "a bit-field wider than its type is not supported", none);
    var a = if (x.type_align != 0) x.type_align else z.alignment;
    if (s.c.is_packed) a = 1;
    a = @max(a, d.alignment);
    if (s.c.pack != 0) a = @min(a, s.c.pack);
    if (u.target.msBitfields()) {
        if (is_union) {
            x.offset = 0;
            x.bit = 0;
            if (x.bits != 0) {
                s.setData(@max(s.dsize, z.size));
                s.raiseAlign(a);
            }
            return;
        }
        if (x.bits == 0) {
            // Ends the unit; aligns only right behind another bit-field.
            if (s.ms_size != 0) {
                s.setData(alignUp(s.dsize, a));
                s.raiseAlign(a);
            }
            s.ms_size = 0;
            s.ms_left = 0;
            x.offset = s.dsize;
            return;
        }
        if (s.ms_size != tbits or s.ms_left < x.bits) {
            const at = alignUp(s.dsize, a);
            s.setData(at + z.size);
            s.ms_size = tbits;
            s.ms_left = tbits;
        }
        x.offset = s.dsize - z.size;
        x.bit = tbits - s.ms_left;
        s.ms_left -= x.bits;
        s.raiseAlign(a);
        return;
    }
    // On ARM64 bit-fields without a name count for the alignment as well.
    const counts = d.name != none or u.target.namelessBits();
    if (x.bits == 0) {
        if (!is_union) s.bits = alignUp(s.bits, z.alignment * 8);
        s.dsize = @max(s.dsize, (s.bits + 7) / 8);
        s.size = @max(s.size, s.dsize);
        if (counts) s.raiseAlign(a);
        x.offset = s.dsize;
        return;
    }
    if (is_union) s.bits = 0;
    // It may not cross a border of its type.
    if (u.target.arch != .avr and s.bits % (@as(u64, a) * 8) + x.bits > tbits) s.bits = alignUp(s.bits, a * 8);
    const first = s.bits;
    // The unit it is read with: of its type's size and alignment, when that holds it.
    const u_at = (first / 8) / z.alignment * z.alignment;
    if (first - u_at * 8 + x.bits <= tbits) {
        x.offset = u_at;
        x.bit = @intCast(first - u_at * 8);
    } else {
        x.offset = first / 8;
        x.bit = @intCast(first % 8);
    }
    s.bits = first + x.bits;
    s.dsize = @max(if (is_union) s.dsize else 0, (s.bits + 7) / 8);
    s.size = @max(s.size, s.dsize);
    if (counts) s.raiseAlign(a);
}

fn contains(xs: []const u32, x: u32) bool {
    return std.mem.indexOfScalar(u32, xs, x) != null;
}

/// The virtual bases of a class, depth first, each once, onto `Unit.stack`.
pub fn collectVirtual(u: *Unit, d: u32, mark: u32) Error!void {
    for (u.basesOf(d)) |b| {
        if (b.virtual and !contains(u.stack.from(mark), b.class)) _ = try u.stack.add(b.class);
        try collectVirtual(u, b.class, mark);
    }
}

/// The virtual bases that are the primary base of some class in the hierarchy of `d`.
fn collectIndirect(u: *Unit, d: u32, mark: u32) Error!void {
    for (u.basesOf(d)) |b| {
        const c = u.classOf(b.class);
        if (c.primary != none and c.primary_virtual and !contains(u.stack.from(mark), c.primary)) _ = try u.stack.add(c.primary);
        try collectIndirect(u, b.class, mark);
    }
}

fn nearlyEmpty(u: *Unit, d: u32) bool {
    const c = u.classOf(d);
    return (c.polymorphic or c.nvbases != 0) and c.nv_size == u.target.word();
}

fn vbaseOffset(list: []const u32, d: u32) ?u64 {
    var i: usize = 0;
    while (i + 2 < list.len) : (i += 3) if (list[i] == d) return list[i + 1] | (@as(u64, list[i + 2]) << 32);
    return null;
}

/// Where virtual base `v` is in a whole object of `class`, which is laid out; null: it is none.
pub fn virtualBase(u: *const Unit, class: u32, v: u32) ?u64 {
    const c = u.classOf(class);
    return vbaseOffset(u.extra.items[c.vbases..][0 .. 3 * c.nvbases], v);
}

/// The virtual bases in the order they are made, onto `Unit.stack`: each after its own.
pub fn makeOrder(u: *Unit, d: u32, mark: u32) Error!void {
    for (u.basesOf(d)) |b| {
        try makeOrder(u, b.class, mark);
        if (b.virtual and !contains(u.stack.from(mark), b.class)) _ = try u.stack.add(b.class);
    }
}

/// A subobject of class `d` is at `at`: the virtual base it shares its vtable pointer with is there too.
fn claim(u: *Unit, d: u32, at: u64, placed: u32) Error!void {
    const c = u.classOf(d);
    if (c.primary != none and c.primary_virtual and vbaseOffset(u.stack.from(placed), c.primary) == null) {
        _ = try u.stack.addAll(&.{ c.primary, @truncate(at), @truncate(at >> 32) });
        try claim(u, c.primary, at, placed);
    }
    for (u.basesOf(d)) |b| if (!b.virtual) try claim(u, b.class, at + b.offset, placed);
}

/// Gives a complete class its layout, once.
pub fn layOut(u: *Unit, class: u32) Error!void {
    const c = u.classOf(class);
    if (c.laid_out) return;
    const loc = u.decl(class).loc;
    const mark = u.stack.len;
    defer u.stack.len = mark;

    // The parts first: what is empty, and the size of the largest empty class around.
    var limit: u64 = 0;
    var has_virtual_base = false;
    for (u.basesOf(class)) |b| {
        if (b.class == none) return u.fail(loc, "a base of '{s}' is not known", u.decl(class).name);
        if (!u.classOf(b.class).complete) return u.fail(loc, "the base '{s}' is not complete", u.decl(b.class).name);
        try layOut(u, b.class);
        const k = u.classOf(b.class);
        limit = @max(limit, if (k.empty) k.size else k.empty_limit);
        has_virtual_base = has_virtual_base or b.virtual or k.nvbases != 0;
    }
    var empty = !c.polymorphic and !has_virtual_base;
    for (u.basesOf(class)) |b| empty = empty and u.classOf(b.class).empty;
    for (u.fieldsOf(class)) |f| {
        const x = u.fieldOf(f);
        var t = u.decl(f).ty;
        while (u.types.kind(t) == .array) t = u.types.node(t).a;
        const inner = u.classType(t);
        if (inner) |i| {
            _ = try sizeOf(u, t, u.decl(f).loc);
            const k = u.classOf(i);
            limit = @max(limit, if (k.empty) k.size else k.empty_limit);
        }
        const holds_nothing = (x.is_bits and x.bits == 0) or (x.no_unique_address and inner != null and u.classType(u.decl(f).ty) != null and u.classOf(inner.?).empty);
        empty = empty and holds_nothing;
    }
    c.empty = empty;
    if (u.target.msvc()) {
        try ms_layout.place(u, class);
        c.laid_out = true;
        return;
    }

    var s: State = .{ .u = u, .class = class, .c = c, .empties = .{ .mark = mark, .limit = limit } };

    // The primary base.
    c.primary = none;
    c.own_vptr = false;
    if (c.polymorphic or has_virtual_base) {
        for (u.basesOf(class)) |b| {
            const k = u.classOf(b.class);
            if (!b.virtual and (k.polymorphic or k.nvbases != 0)) {
                c.primary = b.class;
                c.primary_virtual = false;
                break;
            }
        }
        if (c.primary == none) {
            const vs = u.stack.len;
            try collectVirtual(u, class, vs);
            const ps = u.stack.len;
            try collectIndirect(u, class, ps);
            var first: u32 = none;
            for (u.stack.items[vs..ps]) |v| if (nearlyEmpty(u, v)) {
                if (first == none) first = v;
                if (!contains(u.stack.from(ps), v)) {
                    first = v;
                    break;
                }
            };
            u.stack.len = vs;
            if (first != none) {
                c.primary = first;
                c.primary_virtual = true;
            }
        }
        if (c.primary == none) c.own_vptr = true;
        if (c.primary == none or c.primary_virtual) {
            s.setData(u.target.word());
            s.raiseAlign(@min(u.target.word(), u.target.plainAlign()));
        }
    }

    // The bases that are not virtual.
    var primary_done = false;
    if (c.primary != none and !c.primary_virtual) for (u.basesOf(class)) |*b| {
        if (b.virtual or b.class != c.primary) continue;
        b.offset = try placeBase(&s, b.class);
        break;
    };
    for (u.basesOf(class)) |*b| {
        if (b.virtual) continue;
        if (b.class == c.primary and !c.primary_virtual and !primary_done) {
            primary_done = true;
            continue;
        }
        b.offset = try placeBase(&s, b.class);
    }

    for (u.fieldsOf(class)) |f| try placeField(&s, f);
    if (c.alignment != 0) s.raiseAlign(c.alignment);

    // A POD keeps the padding at its end for itself. Apple's ARM64 asks for a POD of C++11.
    const pod11 = c.trivial_copy and c.trivial_destructor and c.standard_layout and !c.has_default_init and !c.has_user_constructor;
    // The instance variables of a class below begin behind the last one of this.
    const keeps = if (c.objc != none) false else if (u.target.os == .macos and u.target.arch == .aarch64) pod11 else c.pod;
    c.nv_align = s.alignment;
    c.nv_size = if (keeps) alignUp(@max(s.size, 1), s.alignment) else s.size;
    if (keeps) s.setData(c.nv_size);

    // The virtual bases.
    const placed = u.stack.len;
    if (has_virtual_base) {
        try claimAll(u, &s, class);
    }
    const n = (u.stack.len - placed) / 3;
    c.nvbases = n;
    c.vbases = u.extra.len;
    _ = try u.extra.addAll(u.stack.from(placed));
    u.stack.len = placed;

    c.full_align = s.alignment;
    c.data_size = if (empty) 0 else s.dsize;
    c.size = alignUp(@max(s.size, 1), s.alignment);
    c.empty_limit = limit;
    c.laid_out = true;
}

/// Places the virtual bases of `class` and leaves (class, offset low, high) on `Unit.stack`.
fn claimAll(u: *Unit, s: *State, class: u32) Error!void {
    // Lists on the stack: the virtual bases, the indirect primary ones, the places.
    const vs = u.stack.len;
    try collectVirtual(u, class, vs);
    const ps = u.stack.len;
    try collectIndirect(u, class, ps);
    const at = u.stack.len;
    const c = u.classOf(class);
    if (c.primary != none and c.primary_virtual) {
        _ = try u.stack.addAll(&.{ c.primary, 0, 0 });
        try claim(u, c.primary, 0, at);
    }
    for (u.basesOf(class)) |b| if (!b.virtual) try claim(u, b.class, b.offset, at);
    var i = vs;
    while (i < ps) : (i += 1) {
        const v = u.stack.items[i];
        if (contains(u.stack.items[ps..at], v) or vbaseOffset(u.stack.from(at), v) != null) continue;
        const k = u.classOf(v);
        const a = if (s.c.is_packed) 1 else k.nv_align;
        var off: u64 = 0;
        if (k.empty) {
            if (try meetsBelow(s, v, 0, vs, at)) off = alignUp(s.dsize, a);
            while (try meetsBelow(s, v, off, vs, at)) off += a;
            s.size = @max(s.size, off + k.size);
        } else {
            off = alignUp(s.dsize, a);
            while (try meetsBelow(s, v, off, vs, at)) off += a;
            s.setData(off + k.nv_size);
        }
        s.raiseAlign(a);
        _ = try u.stack.addAll(&.{ v, @truncate(off), @truncate(off >> 32) });
        try claim(u, v, off, at);
    }
    // Only the places stay.
    const places = u.stack.from(at);
    std.mem.copyForwards(u32, u.stack.items[vs..][0..places.len], places);
    u.stack.len = vs + @as(u32, @intCast(places.len));
}

/// `meets` for a virtual base `d` against the bases and members placed before the stack had `end`
/// entries, and against the virtual bases already placed.
fn meetsBelow(s: *State, d: u32, at: u64, end: u32, places: u32) Error!bool {
    if (s.empties.limit == 0) return false;
    return eachEmpty(s, d, at, Taken{ .s = s, .end = end, .places = places });
}

/// Asks `x.at` about every empty subobject of a base of class `d` at `at`, up to the first yes.
fn eachEmpty(s: *const State, d: u32, at: u64, x: anytype) bool {
    const u = s.u;
    const c = u.classOf(d);
    if (!c.empty and (c.empty_limit == 0 or at >= s.empties.limit)) return false;
    if (c.empty and x.at(d, at)) return true;
    for (u.basesOf(d)) |b| if (!b.virtual and eachEmpty(s, b.class, at + b.offset, x)) return true;
    for (u.fieldsOf(d)) |f| {
        var t = u.decl(f).ty;
        var n: u64 = 1;
        while (u.types.kind(t) == .array and !u.types.node(t).flags.unknown) : (t = u.types.node(t).a) n *|= u.types.arrayLen(t);
        const e = u.classType(t) orelse continue;
        const k = u.classOf(e);
        const from = at + u.fieldOf(f).offset;
        var i: u64 = 0;
        while (i < n and from + i * k.size < s.empties.limit) : (i += 1) {
            if (eachEmpty(s, e, from + i * k.size, x)) return true;
            for (0..k.nvbases) |v| {
                const w = u.extra.items[k.vbases + 3 * v ..][0..3];
                if (eachEmpty(s, w[0], from + i * k.size + (w[1] | (@as(u64, w[2]) << 32)), x)) return true;
            }
        }
    }
    return false;
}

/// Whether an empty class has its place already.
const Taken = struct {
    s: *const State,
    end: u32,
    places: u32,

    fn at(x: Taken, d: u32, off: u64) bool {
        const u = x.s.u;
        const all = u.stack.items[x.s.empties.mark..x.end];
        var i: usize = 0;
        while (i + 2 < all.len) : (i += 3) if (all[i] == d and (all[i + 1] | (@as(u64, all[i + 2]) << 32)) == off) return true;
        const others = u.stack.from(x.places);
        i = 0;
        while (i + 2 < others.len) : (i += 3) {
            if (eachEmpty(x.s, others[i], others[i + 1] | (@as(u64, others[i + 2]) << 32), Same{ .d = d, .off = off })) return true;
        }
        return false;
    }
};
const Same = struct {
    d: u32,
    off: u64,

    fn at(x: Same, d: u32, off: u64) bool {
        return x.d == d and x.off == off;
    }
};

/// Where a base is in an object. `through`: the last virtual base on the way: its place is known
/// only at run time when the object may be a part of a larger one.
pub const Path = struct { offset: u64, through: u32 = none, ambiguous: bool = false, access: unit.Access = .public };

/// The base `to` in an object of class `from`; null when it is no base of it.
pub fn findBase(u: *Unit, from: u32, to: u32) Error!?Path {
    try layOut(u, from);
    var found: ?Path = null;
    walk(u, from, from, 0, to, none, .public, &found);
    return found;
}

fn walk(u: *const Unit, whole: u32, d: u32, at: u64, to: u32, through: u32, access: unit.Access, found: *?Path) void {
    for (u.basesOf(d)) |b| {
        var off = at + b.offset;
        var t = through;
        if (b.virtual) {
            const w = u.classOf(whole);
            off = vbaseOffset(u.extra.items[w.vbases..][0 .. 3 * w.nvbases], b.class) orelse 0;
            t = b.class;
        }
        const acc: unit.Access = @fromBackingInt(@max(@backingInt(access), @backingInt(b.access)));
        if (b.class == to) {
            if (found.*) |*f| {
                // The same subobject on two ways is one: the better access counts.
                if (f.offset != off or f.through != t) f.ambiguous = true;
                if (@backingInt(acc) < @backingInt(f.access)) f.access = acc;
            } else found.* = .{ .offset = off, .through = t, .access = acc };
        } else walk(u, whole, b.class, off, to, t, acc, found);
    }
}

// ---- tests ----

const testkit = @import("testkit.sig");

const Maker = struct {
    u: *Unit,

    fn class(m: Maker, bases: []const u32, fields: []const Type, how: struct { poly: bool = false, virt: bool = false, pod: bool = true, key: unit.ClassKey = .@"struct" }) !u32 {
        const u = m.u;
        const d = try u.newClass(Unit.global, none, how.key, 0);
        const c = u.classOf(d);
        c.bases = u.bases.len;
        for (bases) |b| _ = try u.bases.add(.{ .class = b, .ty = u.decl(b).ty, .virtual = how.virt });
        c.nbases = @intCast(bases.len);
        c.polymorphic = how.poly;
        for (bases) |b| c.polymorphic = c.polymorphic or u.classOf(b).polymorphic;
        c.pod = how.pod and bases.len == 0 and !how.poly;
        const first = u.extra.len;
        for (fields, 0..) |t, i| {
            const x = try u.fields.add(.{ .index = @intCast(i) });
            _ = try u.extra.add(try u.declareUnnamed(.{ .kind = .field, .ty = t, .name = u.known.value, .scope = u.decl(d).inner, .x = x }));
        }
        c.fields = first;
        c.nfields = @intCast(fields.len);
        c.complete = true;
        return d;
    }
    fn expect(m: Maker, d: u32, size: u64, alignment: u32, nv_size: u64) !void {
        try layOut(m.u, d);
        const c = m.u.classOf(d);
        try std.testing.expectEqual(size, c.size);
        try std.testing.expectEqual(alignment, c.full_align);
        try std.testing.expectEqual(nv_size, c.nv_size);
    }
    fn at(m: Maker, d: u32, i: usize) u64 {
        return m.u.fieldOf(m.u.fieldsOf(d)[i]).offset;
    }
};

test "layout of classes" {
    var a: base.Arena = .{ .mem = &testkit.memory };
    var symbols: base.Symbols = undefined;
    var log: base.Log = undefined;
    var u = try unit.forTest(&a, &symbols, &log, .{});
    const m: Maker = .{ .u = &u };
    const int: Type = .basic(.int);
    const char: Type = .basic(.char);
    const double: Type = .basic(.double);

    const empty = try m.class(&.{}, &.{}, .{});
    try m.expect(empty, 1, 1, 1);
    const pod = try m.class(&.{}, &.{ int, char }, .{});
    try m.expect(pod, 8, 4, 8);
    // The padding of what is no POD is used again.
    const no_pod = try m.class(&.{}, &.{ int, char }, .{ .pod = false });
    try m.expect(no_pod, 8, 4, 5);
    const d1 = try m.class(&.{pod}, &.{char}, .{});
    try m.expect(d1, 12, 4, 9);
    const d2 = try m.class(&.{no_pod}, &.{char}, .{});
    try m.expect(d2, 8, 4, 6);
    try std.testing.expectEqual(@as(u64, 5), m.at(d2, 0));
    // An empty base takes no room, unless a member of its type is there.
    const e1 = try m.class(&.{empty}, &.{int}, .{});
    try m.expect(e1, 4, 4, 4);
    try std.testing.expectEqual(@as(u64, 0), m.at(e1, 0));
    const e2 = try m.class(&.{empty}, &.{u.decl(empty).ty}, .{});
    try m.expect(e2, 2, 1, 2);
    try std.testing.expectEqual(@as(u64, 1), m.at(e2, 0));
    // vtable pointers.
    const p = try m.class(&.{}, &.{int}, .{ .poly = true });
    try m.expect(p, 16, 8, 12);
    try std.testing.expectEqual(@as(u64, 8), m.at(p, 0));
    const q = try m.class(&.{p}, &.{int}, .{ .poly = true });
    try m.expect(q, 16, 8, 16);
    const e3 = try m.class(&.{ pod, p }, &.{double}, .{});
    // The polymorphic base goes first.
    try m.expect(e3, 32, 8, 32);
    try std.testing.expectEqual(@as(u64, 0), u.basesOf(e3)[1].offset);
    try std.testing.expectEqual(@as(u64, 12), u.basesOf(e3)[0].offset);
    const un = try m.class(&.{}, &.{ int, double, char }, .{ .key = .@"union" });
    try m.expect(un, 8, 8, 8);
}

test "layout with words of 32 bits" {
    var a: base.Arena = .{ .mem = &testkit.memory };
    var symbols: base.Symbols = undefined;
    var log: base.Log = undefined;
    for ([_]bool{ false, true }) |arm| {
        a.pos = 0;
        var u = try unit.forTest(&a, &symbols, &log, .{ .arch = if (arm) .arm else .x86 });
        const m: Maker = .{ .u = &u };
        const int: Type = .basic(.int);
        const double: Type = .basic(.double);
        const p = try m.class(&.{}, &.{int}, .{ .poly = true });
        try m.expect(p, 8, 4, 8);
        // i386 aligns double by 4 bytes.
        const q = try m.class(&.{p}, &.{ int, double }, .{ .poly = true });
        try m.expect(q, if (arm) 24 else 20, if (arm) 8 else 4, if (arm) 24 else 20);
        const i = try m.class(&.{}, &.{}, .{ .poly = true });
        const x = try m.class(&.{i}, &.{int}, .{ .virt = true });
        try m.expect(x, 8, 4, 8);
        try std.testing.expectEqual(@as(u64, 0), (try findBase(&u, x, i)).?.offset);
    }
}

test "virtual bases" {
    var a: base.Arena = .{ .mem = &testkit.memory };
    var symbols: base.Symbols = undefined;
    var log: base.Log = undefined;
    var u = try unit.forTest(&a, &symbols, &log, .{});
    const m: Maker = .{ .u = &u };
    const int: Type = .basic(.int);
    const v = try m.class(&.{}, &.{int}, .{ .pod = false });
    const l = try m.class(&.{v}, &.{int}, .{ .virt = true });
    const r = try m.class(&.{v}, &.{int}, .{ .virt = true });
    try m.expect(l, 16, 8, 12);
    const d = try m.class(&.{ l, r }, &.{int}, .{});
    // l at 0, r at 16, the member at 28, v at 32.
    try m.expect(d, 40, 8, 32);
    const to_v = (try findBase(&u, d, v)).?;
    try std.testing.expect(!to_v.ambiguous and to_v.offset == 32 and to_v.through == v);
    try std.testing.expectEqual(@as(u64, 16), (try findBase(&u, d, r)).?.offset);
    try std.testing.expect(try findBase(&u, v, d) == null);
    // An interface that is a virtual base shares the pointer of what derives from it.
    const i = try m.class(&.{}, &.{}, .{ .poly = true });
    try m.expect(i, 8, 8, 8);
    const x = try m.class(&.{i}, &.{int}, .{ .virt = true });
    try m.expect(x, 16, 8, 12);
    try std.testing.expectEqual(@as(u64, 0), (try findBase(&u, x, i)).?.offset);
    // Two empty bases of one type by two ways are ambiguous.
    const e = try m.class(&.{}, &.{}, .{});
    const e1 = try m.class(&.{e}, &.{}, .{});
    const e2 = try m.class(&.{e}, &.{}, .{});
    const both = try m.class(&.{ e1, e2 }, &.{}, .{});
    try m.expect(both, 2, 1, 2);
    try std.testing.expect((try findBase(&u, both, e)).?.ambiguous);
    // An empty virtual base goes behind the member of another that has its type.
    const em = try m.class(&.{}, &.{u.decl(e).ty}, .{});
    u.fieldOf(u.fieldsOf(em)[0]).no_unique_address = true;
    const v1 = try m.class(&.{ em, e }, &.{}, .{ .virt = true });
    try std.testing.expectEqual(@as(u64, 0), (try findBase(&u, v1, em)).?.offset);
    try std.testing.expect((try findBase(&u, v1, e)).?.offset != 0);
}

test "bit-fields" {
    var a: base.Arena = .{ .mem = &testkit.memory };
    var symbols: base.Symbols = undefined;
    var log: base.Log = undefined;
    for ([_]bool{ false, true }) |windows| {
        a.pos = 0;
        var u = try unit.forTest(&a, &symbols, &log, .{ .os = if (windows) .windows else .linux });
        const m: Maker = .{ .u = &u };
        const c = try m.class(&.{}, &.{ .basic(.char), .basic(.int), .basic(.int), .basic(.char) }, .{});
        for (u.fieldsOf(c), [_]u32{ 0, 7, 20, 3 }) |f, bits| if (bits != 0) {
            u.fieldOf(f).is_bits = true;
            u.fieldOf(f).bits = bits;
        };
        try layOut(&u, c);
        // GCC packs all into 8 bytes: 8 + 7 = 15, 20 more do not fit 32, so at bit 32.
        try std.testing.expectEqual(@as(u64, if (windows) 12 else 8), u.classOf(c).size);
        const last = u.fieldOf(u.fieldsOf(c)[3]);
        try std.testing.expectEqual(@as(u64, if (windows) 8 else 6), last.offset);
        try std.testing.expectEqual(@as(u32, if (windows) 0 else 4), last.bit);
    }
}
