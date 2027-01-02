//! @zpm/cxx: where the parts of a class are as Visual C++ places them, and what a pointer to a
//! member is made of.
//!
//! An object begins with its own pointer to a table of virtual functions (vfptr), or with that of
//! the first base that has one. Bases without come behind those with one. The pointer to the table
//! of the places of virtual bases (vbptr) stands behind the bases, before the members. Virtual
//! bases are at the end; in front of one there can be 4 bytes, the vtordisp: how far `this` is off
//! while the object is made. The padding at the end of a base is never used again.
//!
//! An alignment that was asked for (`alignas`) is kept apart from the natural one:
//! `#pragma pack` makes only the second smaller.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const mangle = @import("mangle.sig");
const ms_mangle = @import("ms_mangle.sig");

const none = base.none;
const Error = base.Error;
const Unit = unit.Unit;
const Type = types.Type;
const Size = types.Types.Size;
pub const Inheritance = ms_mangle.Inheritance;

fn alignUp(x: u64, a: u32) u64 {
    return if (a <= 1) x else std.mem.alignForward(u64, x, a);
}

// ---- pointers to members ----

/// Which kind of pointers to its members a class has. Of one that is not known yet it is the widest,
/// and stays so.
pub fn inheritance(u: *const Unit, class: Type) Inheritance {
    const d = u.classType(class) orelse return .single;
    const c = u.classOf(d);
    if (c.unspecified) return .unspecified;
    if (!c.complete and !c.being_defined) {
        c.unspecified = true;
        return .unspecified;
    }
    if (hasVirtualBases(u, d)) return .virtual;
    var x = d;
    while (true) {
        const bs = u.basesOf(x);
        if (bs.len == 0) return .single;
        if (bs.len > 1 or bs[0].class == none) return .multiple;
        if (u.classOf(x).polymorphic and !u.classOf(bs[0].class).polymorphic) return .multiple;
        x = bs[0].class;
    }
}
fn hasVirtualBases(u: *const Unit, d: u32) bool {
    for (u.basesOf(d)) |b| if (b.virtual or (b.class != none and hasVirtualBases(u, b.class))) return true;
    return false;
}

/// The numbers of 32 bits in a pointer to member `t`, behind the address of a function if it leads
/// to one: the place (or how `this` moves), where the vbptr is, the entry of the vbtable.
pub const Parts = struct {
    code: bool,
    how: Inheritance,

    pub fn of(u: *const Unit, t: Type) Parts {
        return .{ .code = u.types.kind(u.types.node(t).a) == .func, .how = inheritance(u, u.types.memberClass(t)) };
    }
    pub fn hasPlace(x: Parts) bool {
        return !x.code or x.how != .single;
    }
    pub fn hasPointerPlace(x: Parts) bool {
        return x.how == .unspecified;
    }
    pub fn hasEntry(x: Parts) bool {
        return x.how == .virtual or x.how == .unspecified;
    }
    pub fn numbers(x: Parts) u32 {
        return @as(u32, @intFromBool(x.hasPlace())) + @intFromBool(x.hasPointerPlace()) + @intFromBool(x.hasEntry());
    }
    /// Where they are, in bytes.
    pub fn first(x: Parts, word: u32) u32 {
        return if (x.code) word else 0;
    }
    pub fn entryAt(x: Parts, word: u32) u32 {
        return x.first(word) + 4 * (x.numbers() - 1);
    }
    /// It is one register.
    pub fn isPlain(x: Parts) bool {
        return x.numbers() + @intFromBool(x.code) == 1;
    }
};
pub fn memberPointer(u: *const Unit, t: Type) Size {
    const w = u.target.word();
    const x: Parts = .of(u, t);
    const size = x.first(w) + 4 * x.numbers();
    if (w == 4) return .{ .size = size, .alignment = if (x.isPlain()) 4 else 8 };
    const a: u32 = if (x.code) w else 4;
    return .{ .size = alignUp(size, a), .alignment = a };
}
/// The place in the null pointer to a data member. 0 where no member can be there, or where another
/// number tells.
pub fn nullPlace(u: *const Unit, t: Type) i32 {
    const x: Parts = .of(u, t);
    if (x.hasEntry()) return 0;
    const d = u.classType(u.types.memberClass(t)) orelse return -1;
    return if (u.classOf(d).polymorphic) 0 else -1;
}

// ---- classes ----

const State = struct {
    u: *Unit,
    class: u32,
    c: *unit.Class,
    size: u64 = 0,
    alignment: u32 = 1,
    /// 0: nothing was asked for.
    required: u32,
    /// The most a member is aligned to, or 0.
    most: u32 = 0,
    /// Bit-fields: the size of the unit being filled in bytes and what is left of it in bits.
    unit_size: u64 = 0,
    left: u32 = 0,

    const Info = struct { size: u64, alignment: u32 };

    fn capped(s: *const State, a: u32) u32 {
        return if (s.most != 0) @min(a, s.most) else a;
    }

    fn ofBase(s: *State, d: u32) Info {
        const k = s.u.classOf(d);
        const a = s.capped(k.ms_align);
        s.c.ends_empty = k.ends_empty;
        s.alignment = @max(s.alignment, a);
        s.required = @max(s.required, k.required_align);
        return .{ .size = k.nv_size, .alignment = @max(a, k.required_align) };
    }

    fn placeBase(s: *State, b: *unit.Base, before: *u32) void {
        const u = s.u;
        const k = u.classOf(b.class);
        // Two empty ones do not share an address.
        if (before.* != none and u.classOf(before.*).ends_empty and k.leads_empty and !s.c.empty_bases) s.size += 1;
        const z = s.ofBase(b.class);
        if (s.c.empty_bases and k.empty and k.nv_size == 0) {
            b.offset = 0;
        } else {
            s.size = alignUp(s.size, z.alignment);
            b.offset = s.size;
        }
        s.size += z.size;
        before.* = b.class;
    }

    fn placeField(s: *State, f: u32) Error!void {
        const u = s.u;
        const d = u.decl(f);
        const x = u.fieldOf(f);
        const is_union = s.c.key == .@"union";
        var z: Info = undefined;
        if (u.types.kind(d.ty) == .array and u.types.node(d.ty).flags.unknown) {
            const e = try layout.sizeOf(u, u.types.node(d.ty).a, d.loc);
            z = .{ .size = 0, .alignment = e.alignment };
        } else {
            const e = try layout.sizeOf(u, d.ty, d.loc);
            z = .{ .size = e.size, .alignment = e.alignment };
        }
        var required = @max(d.alignment, x.type_align);
        const inner = u.classType(u.types.cvOf(d.ty));
        if (x.is_bits) {
            z.alignment = @max(z.alignment, required);
        } else {
            if (inner) |i| {
                const k = u.classOf(i);
                z.alignment = if (u.types.kind(d.ty) == .atomic) z.alignment else k.full_align;
                s.c.ends_empty = k.ends_empty;
                required = @max(required, k.required_align);
            }
            s.required = @max(s.required, required);
        }
        z.alignment = @max(s.capped(z.alignment), required);
        if (x.is_bits) return s.placeBits(d, x, z, is_union);
        s.unit_size = 0;
        s.left = 0;
        s.alignment = @max(s.alignment, z.alignment);
        if (is_union) {
            x.offset = 0;
            s.size = @max(s.size, z.size);
            return;
        }
        if (x.no_unique_address and inner != null and u.classType(d.ty) != null and u.classOf(inner.?).empty) {
            // At the start, or behind what of its type is there.
            var at: u64 = 0;
            while (s.taken(inner.?, at, f)) at += @max(1, z.alignment);
            x.offset = at;
            s.size = @max(s.size, at + z.size);
            return;
        }
        x.offset = alignUp(s.size, z.alignment);
        s.size = x.offset + z.size;
    }
    /// Whether an empty object of class `d` is at `at` already, in the bases or in a member in front of `end`.
    fn taken(s: *const State, d: u32, at: u64, end: u32) bool {
        const u = s.u;
        for (u.basesOf(s.class)) |b| if (!b.virtual and holds(u, b.class, b.offset, d, at)) return true;
        for (u.fieldsOf(s.class)) |f| {
            if (f == end) break;
            const i = u.classType(u.decl(f).ty) orelse continue;
            if (holds(u, i, u.fieldOf(f).offset, d, at)) return true;
        }
        return false;
    }

    fn placeBits(s: *State, d: *const unit.Decl, x: *unit.Field, z: Info, is_union: bool) Error!void {
        const bits: u32 = @intCast(z.size * 8);
        if (x.bits > bits) return s.u.fail(d.loc, "a bit-field wider than its type is not supported", none);
        x.bit = 0;
        if (x.bits == 0) {
            // Ends the unit; aligns only right behind another bit-field.
            x.offset = if (is_union) 0 else s.size;
            if (s.unit_size == 0) return;
            s.unit_size = 0;
            s.left = 0;
            if (is_union) {
                s.size = @max(s.size, z.size);
                return;
            }
            s.size = alignUp(s.size, z.alignment);
            s.alignment = @max(s.alignment, z.alignment);
            x.offset = s.size;
            return;
        }
        if (is_union) {
            x.offset = 0;
            s.unit_size = z.size;
            s.left = 0;
            s.size = @max(s.size, z.size);
            return;
        }
        // Types of another size do not share.
        if (s.unit_size != z.size or s.left < x.bits) {
            s.size = alignUp(s.size, z.alignment) + z.size;
            s.alignment = @max(s.alignment, z.alignment);
            s.unit_size = z.size;
            s.left = bits;
        }
        x.offset = s.size - z.size;
        x.bit = bits - s.left;
        s.left -= x.bits;
    }

    /// Everything from `from` on moves.
    fn shift(s: *State, from: u64, by: u64) void {
        const u = s.u;
        s.size += by;
        for (u.fieldsOf(s.class)) |f| u.fieldOf(f).offset += by;
        for (u.basesOf(s.class)) |*b| if (!b.virtual and b.offset >= from) {
            b.offset += by;
        };
    }
};

fn holds(u: *const Unit, w: u32, w_at: u64, d: u32, at: u64) bool {
    if (w == d and w_at == at) return true;
    for (u.basesOf(w)) |b| if (!b.virtual and holds(u, b.class, w_at + b.offset, d, at)) return true;
    return false;
}

/// Whether objects of the class have a vfptr that a class made from it can use for its functions.
pub fn hasExtendable(c: *const unit.Class) bool {
    return c.own_vptr or c.primary != none;
}
/// Where the part of `class` is whose own vbptr it uses.
pub fn vbptrHolder(u: *const Unit, class: u32) i64 {
    var r: i64 = 0;
    var d = class;
    while (!u.classOf(d).own_vbptr) {
        const b = for (u.basesOf(d)) |x| {
            if (!x.virtual and u.classOf(x.class).vbptr != none) break x;
        } else return 0;
        r += @intCast(b.offset);
        d = b.class;
    }
    return r;
}
pub fn vbptrOffset(u: *const Unit, class: u32) i64 {
    const c = u.classOf(class);
    return if (c.vbptr == none) 0 else c.vbptr;
}

/// For `layout.layOut`, which has laid out the parts and set `Class.empty`.
pub fn place(u: *Unit, class: u32) Error!void {
    const c = u.classOf(class);
    const word = u.target.word();
    var s: State = .{ .u = u, .class = class, .c = c, .required = if (word == 8) 1 else 0 };
    if (c.pack != 0 and c.pack <= word) s.most = c.pack;
    if (c.is_packed) s.most = 1;
    c.primary = none;
    c.primary_virtual = false;
    c.own_vptr = false;
    c.own_vbptr = false;
    c.vbptr = none;
    c.leads_empty = false;
    c.ends_empty = false;
    const bases = u.basesOf(class);

    // The bases whose vfptr can be used, then the others.
    var before: u32 = none;
    var any_polymorphic = false;
    var has_vbptr = false;
    var shared: u32 = none;
    for (bases) |*b| {
        const k = u.classOf(b.class);
        any_polymorphic = any_polymorphic or k.polymorphic;
        if (b.virtual) {
            has_vbptr = true;
            continue;
        }
        if (shared == none and k.vbptr != none) {
            shared = b.class;
            has_vbptr = true;
        }
        if (!hasExtendable(k)) continue;
        if (c.primary == none) {
            c.primary = b.class;
            c.leads_empty = k.leads_empty;
        }
        s.placeBase(b, &before);
    }
    if (c.polymorphic) c.own_vptr = !any_polymorphic or (c.primary == none and introduces(u, class));
    var vb_at: u64 = 0;
    var leading = c.primary == none;
    for (bases) |*b| {
        if (b.virtual) continue;
        const k = u.classOf(b.class);
        if (!hasExtendable(k)) {
            if (leading) c.leads_empty = k.leads_empty;
            leading = false;
            s.placeBase(b, &before);
        }
        vb_at = b.offset + k.nv_size;
    }

    for (u.fieldsOf(class)) |f| try s.placeField(f);

    // The pointers go in afterwards and push the others back.
    const pointer_align = s.capped(word);
    if (has_vbptr and shared == none) {
        const at = alignUp(vb_at, pointer_align);
        s.shift(vb_at, alignUp(at + word - vb_at, @max(s.required, s.alignment)));
        c.vbptr = @intCast(at);
        c.own_vbptr = true;
    }
    if (c.own_vptr) {
        const by = alignUp(word, @max(s.required, s.alignment));
        s.shift(0, by);
        if (c.vbptr != none) c.vbptr += @intCast(by);
    }
    if (shared != none) for (bases) |b| if (!b.virtual and b.class == shared) {
        c.vbptr = @intCast(b.offset + u.classOf(shared).vbptr);
        break;
    };
    if (c.own_vptr or c.own_vbptr) s.alignment = @max(s.alignment, pointer_align);
    s.size = alignUp(s.size, s.capped(s.alignment));
    c.nv_size = s.size;
    s.required = @max(s.required, c.alignment);

    // The virtual bases.
    const mark = u.stack.len;
    defer u.stack.len = mark;
    c.vtordisps = 0;
    c.nvbases = 0;
    if (has_vbptr) {
        try layout.makeOrder(u, class, mark);
        const n = u.stack.len - mark;
        if (n > 64) return u.fail(u.decl(class).loc, "a class with more than 64 virtual bases is not supported", none);
        var gap_align = s.capped(4);
        for (u.stack.from(mark)) |v| s.required = @max(s.required, u.classOf(v).required_align);
        gap_align = @max(gap_align, s.required);
        c.vtordisps = displaced(u, class, u.stack.from(mark));
        before = none;
        for (0..n) |i| {
            const v = u.stack.items[mark + i];
            const k = u.classOf(v);
            const gap = (c.vtordisps >> @intCast(i)) & 1 != 0;
            if (gap or (before != none and u.classOf(before).ends_empty and k.leads_empty and !c.empty_bases)) {
                s.size = alignUp(s.size, gap_align) + 4;
                s.alignment = @max(s.alignment, gap_align);
            }
            const z = s.ofBase(v);
            const at = alignUp(s.size, z.alignment);
            _ = try u.stack.addAll(&.{ v, @truncate(at), @truncate(at >> 32) });
            s.size = at + z.size;
            before = v;
        }
        c.nvbases = n;
        c.vbases = u.extra.len;
        _ = try u.extra.addAll(u.stack.from(mark + n));
    }

    c.data_size = if (c.empty) 0 else c.nv_size;
    if (s.required != 0) {
        s.alignment = @max(s.alignment, s.required);
        s.size = alignUp(s.size, @max(s.capped(s.alignment), s.required));
    }
    if (s.size == 0) {
        if (!c.empty_bases or !c.empty) {
            c.ends_empty = true;
            c.leads_empty = true;
        }
        s.size = if (s.required >= 1 and s.alignment > 1) s.alignment else 1;
    }
    c.ms_align = s.alignment;
    c.nv_align = s.alignment;
    c.full_align = s.alignment;
    c.required_align = s.required;
    c.size = s.size;
    c.empty_limit = 0;
}

// ---- virtual functions of a class and its bases ----

fn isVirtual(u: *const Unit, f: u32) bool {
    return u.decl(f).kind == .function and u.funcOf(f).virtual;
}
/// Whether one of two virtual functions overrides the other when their classes allow it.
pub fn same(u: *Unit, f: u32, g: u32) bool {
    const a = u.funcOf(f).role == .destructor;
    const b = u.funcOf(g).role == .destructor;
    if (a or b) return a and b;
    if (u.decl(f).name != u.decl(g).name) return false;
    const t = &u.types;
    const x = t.node(u.decl(f).ty).*;
    const y = t.node(u.decl(g).ty).*;
    if (x.cv != y.cv or x.flags.ref != y.flags.ref or x.flags.variadic != y.flags.variadic) return false;
    if (x.b == y.b) return true;
    const n = t.params_of(u.decl(f).ty).len;
    if (n != t.params_of(u.decl(g).ty).len) return false;
    for (0..n) |i| if (!mangle.sameSpelling(u, t.params_of(u.decl(f).ty)[i], t.params_of(u.decl(g).ty)[i])) return false;
    return true;
}
/// The virtual function of class `d` itself that is or overrides `f`; none.
pub fn ownIn(u: *Unit, d: u32, f: u32) u32 {
    var g = u.scope(u.decl(d).inner).first;
    while (g != none) : (g = u.decl(g).sibling) if (isVirtual(u, g) and same(u, g, f)) return g;
    return none;
}
/// Whether a base of `d` has a virtual function that `f` overrides.
pub fn overrides(u: *Unit, d: u32, f: u32) bool {
    for (0..u.basesOf(d).len) |i| {
        const b = u.basesOf(d)[i].class;
        if (ownIn(u, b, f) != none or overrides(u, b, f)) return true;
    }
    return false;
}
/// Whether the class has a virtual function that no base has.
fn introduces(u: *Unit, d: u32) bool {
    var f = u.scope(u.decl(d).inner).first;
    while (f != none) : (f = u.decl(f).sibling) if (isVirtual(u, f) and !overrides(u, d, f)) return true;
    return false;
}

/// `text` is what follows `#pragma vtordisp`: `(push, 2)`, `(pop)`, `(off)`, `()`. False: something else.
pub fn pragma(x: *unit.Vtordisp, text: []const u8) bool {
    // A comment can follow.
    var words = std.mem.tokenizeAny(u8, std.mem.sliceTo(text, ')'), "(, \t");
    var any = false;
    while (words.next()) |w| {
        any = true;
        if (std.mem.eql(u8, w, "push")) {
            if (x.depth == 32) return false;
            x.pushed = (x.pushed << 2) | @backingInt(x.now);
            x.depth += 1;
        } else if (std.mem.eql(u8, w, "pop")) {
            if (x.depth == 0) return false;
            x.now = @fromBackingInt(@as(u2, @truncate(x.pushed)));
            x.pushed >>= 2;
            x.depth -= 1;
        } else if (std.mem.eql(u8, w, "0") or std.mem.eql(u8, w, "off")) {
            x.now = .never;
        } else if (std.mem.eql(u8, w, "1") or std.mem.eql(u8, w, "on")) {
            x.now = .needed;
        } else if (std.mem.eql(u8, w, "2")) {
            x.now = .always;
        } else return false;
    }
    if (!any) x.now = .needed;
    return true;
}

/// The virtual bases, a bit each, that have a vtordisp: those of a class that has a constructor or
/// destructor of its own and overrides their functions, and those that have it in a base.
fn displaced(u: *Unit, class: u32, vs: []const u32) u64 {
    var all: u64 = 0;
    const mode = u.classOf(class).vtordisp.now;
    if (mode == .always) {
        // All that have functions of their own to call.
        for (vs, 0..) |v, n| if (hasExtendable(u.classOf(v))) {
            all |= @as(u64, 1) << @intCast(n);
        };
        return all;
    }
    for (u.basesOf(class)) |b| {
        const k = u.classOf(b.class);
        for (0..k.nvbases) |i| if ((k.vtordisps >> @intCast(i)) & 1 != 0) {
            const v = u.extra.items[k.vbases + 3 * i];
            for (vs, 0..) |w, n| if (w == v) {
                all |= @as(u64, 1) << @intCast(n);
            };
        };
    }
    if (mode == .never or !declares(u, class)) return all;
    for (vs, 0..) |v, n| if ((all >> @intCast(n)) & 1 == 0) {
        var f = u.scope(u.decl(class).inner).first;
        while (f != none) : (f = u.decl(f).sibling) {
            if (!isVirtual(u, f) or u.funcOf(f).pure or u.funcOf(f).role == .destructor) continue;
            if (introducedIn(u, v, f)) {
                all |= @as(u64, 1) << @intCast(n);
                break;
            }
        }
    };
    return all;
}
/// Whether `f` overrides a function that comes from `d`, or from a base of it that is not virtual.
fn introducedIn(u: *Unit, d: u32, f: u32) bool {
    if (ownIn(u, d, f) != none and !overrides(u, d, f)) return true;
    for (0..u.basesOf(d).len) |i| {
        const b = u.basesOf(d)[i];
        if (!b.virtual and introducedIn(u, b.class, f)) return true;
    }
    return false;
}
/// Whether the program declares a constructor or the destructor.
fn declares(u: *const Unit, d: u32) bool {
    if (u.classOf(d).has_user_constructor) return true;
    var f = u.scope(u.decl(d).inner).first;
    while (f != none) : (f = u.decl(f).sibling) {
        const g = if (u.decl(f).kind == .template and u.templateOf(f).kind == .function) u.templateOf(f).pattern else f;
        if (g == none or u.decl(g).kind != .function) continue;
        const x = u.funcOf(g);
        if ((x.role == .constructor or x.role == .destructor) and !x.implicit) return true;
    }
    return false;
}
