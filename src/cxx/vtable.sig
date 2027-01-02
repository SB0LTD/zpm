//! @zpm/cxx: tables of virtual functions by the Itanium C++ ABI (sections 2.5 and 2.6): what is in
//! a class's group of vtables, in the vtables it has while its bases are made, in the list of
//! pointers (VTT) its base constructors need, and by how much a thunk moves `this` and the result.
//!
//! Places are counted from the start of `whole`, the class whose layout says where virtual bases
//! are. `most` is the class the virtual functions are looked up from: the same, or a base of it
//! while that is made or destroyed.

const std = @import("std");
const base = @import("base.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const classes = @import("class.sig");
const decls = @import("decl.sig");
const convert_ = @import("convert.sig");
const parser = @import("parser.sig");
const mangle = @import("mangle.sig");

const none = base.none;
const Error = base.Error;
const Unit = unit.Unit;
const Parser = parser.Parser;
pub const Adjust = mangle.Mangler.Adjust;

/// The words in front of the first function: the way to the start of the object, and its type.
pub const head = 2;

/// A function and where the class that has it is.
pub const Place = struct { f: u32, at: u64 };

/// One word of a vtable.
pub const Entry = union(enum) {
    number: i64,
    type_info,
    function: Slot,
};
pub const Slot = struct {
    f: u32,
    variant: mangle.Variant = .plain,
    this: Adjust = .{},
    result: ?Adjust = null,

    /// Whether the function itself can stand in the table.
    pub fn isDirect(s: *const Slot) bool {
        return s.result == null and s.this.fixed == 0 and s.this.vcall == 0;
    }
};

/// Whether objects of the class have a pointer to a vtable.
pub fn isDynamic(u: *Unit, d: u32) Error!bool {
    try layout.layOut(u, d);
    const c = u.classOf(d);
    return c.polymorphic or c.nvbases != 0;
}

fn number(lo: u32, hi: u32) u64 {
    return lo | (@as(u64, hi) << 32);
}

const Shape = struct {
    p: *Parser,
    u: *Unit,
    whole: u32,
    most: u32,
    most_at: u64 = 0,

    fn of(p: *Parser, d: u32) Error!Shape {
        try layout.layOut(p.u, d);
        return .{ .p = p, .u = p.u, .whole = d, .most = d };
    }

    fn virtualAt(h: *const Shape, v: u32) u64 {
        return layout.virtualBase(h.u, h.whole, v) orelse 0;
    }
    fn baseAt(h: *const Shape, b: *const unit.Base, at: u64) u64 {
        return if (b.virtual) h.virtualAt(b.class) else at + b.offset;
    }

    /// Whether the object of class `d` at `at` is or has the one of class `own` at `own_at`.
    fn contains(h: *const Shape, d: u32, at: u64, own: u32, own_at: u64) bool {
        if (d == own and at == own_at) return true;
        for (h.u.basesOf(d)) |*b| if (h.contains(b.class, h.baseAt(b, at), own, own_at)) return true;
        return false;
    }

    /// The function a call of `x` ends in.
    fn overrider(h: *const Shape, x: Place) Place {
        var best: ?Place = null;
        h.search(h.most, h.most_at, x, &best);
        return best orelse x;
    }
    fn search(h: *const Shape, d: u32, at: u64, x: Place, best: *?Place) void {
        const u = h.u;
        if (!h.contains(d, at, u.memberOf(x.f).?, x.at)) return;
        const g = classes.sameIn(h.p, d, x.f);
        if (g == none) {
            for (u.basesOf(d)) |*b| h.search(b.class, h.baseAt(b, at), x, best);
            return;
        }
        // One further down hides those it has as bases.
        if (best.*) |b| if (!h.contains(d, at, u.memberOf(b.f).?, b.at)) return;
        best.* = .{ .f = g, .at = at };
    }

    // ---- functions ----

    /// The functions of the first vtable of class `d` at `at`: (function, place low, high) on `Unit.stack`.
    fn functions(h: *const Shape, d: u32, at: u64, mark: u32) Error!void {
        const u = h.u;
        const c = u.classOf(d);
        if (c.primary != none) try h.functions(c.primary, if (c.primary_virtual) h.virtualAt(c.primary) else at, mark);
        // What the compiler declared stands behind the others.
        for ([_]bool{ false, true }) |implicit| {
            var f = u.scope(u.decl(d).inner).first;
            while (f != none) : (f = u.decl(f).sibling) {
                if (u.decl(f).kind != .function or !u.funcOf(f).virtual or u.funcOf(f).implicit != implicit) continue;
                const xs = u.stack.from(mark);
                var i = xs.len;
                var old: ?usize = null;
                while (i != 0) {
                    i -= 3;
                    if (!same(h.p, xs[i], f)) continue;
                    // With a result that has to be moved it needs a place of its own.
                    if (try resultAdjust(h.p, f, xs[i]) == null) old = i;
                    break;
                }
                const y = [3]u32{ f, @truncate(at), @truncate(at >> 32) };
                if (old) |k| xs[k..][0..3].* = y else _ = try u.stack.addAll(&y);
            }
        }
    }

    /// How `this` of a call of `x` becomes that of the function `to` it ends in.
    fn thisAdjust(h: *const Shape, x: Place, to: Place) Error!Adjust {
        const u = h.u;
        const own = u.memberOf(x.f).?;
        const d = u.memberOf(to.f).?;
        if (own == d and x.at == to.at) return .{};
        const w = h.way(d, to.at, to.at, none, own, x.at) orelse return .{};
        var a: Adjust = .{ .fixed = -@as(i64, @intCast(w.offset)) };
        if (w.through != none) a.vcall = try callPlace(h.p, w.through, x.f);
        return a;
    }
    const Way = struct { through: u32, offset: u64 };
    /// From class `d` at `at` to the base `own` at `own_at`: the last virtual base on the way, and
    /// how far the base is from that (or from where the way began, `from`).
    fn way(h: *const Shape, d: u32, at: u64, from: u64, through: u32, own: u32, own_at: u64) ?Way {
        if (d == own and at == own_at) return .{ .through = through, .offset = at - from };
        for (h.u.basesOf(d)) |*b| {
            const to = h.baseAt(b, at);
            if (h.way(b.class, to, if (b.virtual) to else from, if (b.virtual) b.class else through, own, own_at)) |w| return w;
        }
        return null;
    }

    // ---- offsets in front of the functions ----

    const base_offset = 0;
    const call_offset = 1;

    /// Where virtual bases are and by how much calls of virtual functions of a virtual base move
    /// `this`: (kind, declaration, value low, high) on `Unit.stack`, from the address of the vtable
    /// down. `real`: where the object is that the vtable belongs to.
    fn offsets(h: *const Shape, d: u32, at: u64, real: u64, is_virtual: bool, mark: u32) Error!void {
        const c = h.u.classOf(d);
        if (c.primary != none) try h.offsets(c.primary, if (c.primary_virtual) h.virtualAt(c.primary) else at, real, c.primary_virtual, mark);
        try h.baseOffsets(d, real, mark);
        if (is_virtual) try h.callOffsets(d, at, real, mark);
    }
    fn push(h: *const Shape, kind: u32, d: u32, value: u64) Error!void {
        _ = try h.u.stack.addAll(&.{ kind, d, @truncate(value), @truncate(value >> 32) });
    }
    fn baseOffsets(h: *const Shape, d: u32, real: u64, mark: u32) Error!void {
        const u = h.u;
        for (u.basesOf(d)) |b| {
            if (b.virtual and find(h.p, u.stack.from(mark), base_offset, b.class) == null) try h.push(base_offset, b.class, h.virtualAt(b.class) -% real);
            try h.baseOffsets(b.class, real, mark);
        }
    }
    fn callOffsets(h: *const Shape, d: u32, at: u64, real: u64, mark: u32) Error!void {
        const u = h.u;
        const c = u.classOf(d);
        const shared = if (c.primary_virtual) none else c.primary;
        // A virtual one has been done.
        if (shared != none) try h.callOffsets(shared, at, real, mark);
        for ([_]bool{ false, true }) |implicit| {
            var f = u.scope(u.decl(d).inner).first;
            while (f != none) : (f = u.decl(f).sibling) {
                if (u.decl(f).kind != .function or !u.funcOf(f).virtual or u.funcOf(f).implicit != implicit) continue;
                if (find(h.p, u.stack.from(mark), call_offset, f) != null) continue;
                try h.push(call_offset, f, h.overrider(.{ .f = f, .at = at }).at -% real);
            }
        }
        for (u.basesOf(d)) |*b| if (!b.virtual and b.class != shared) try h.callOffsets(b.class, at + b.offset, real, mark);
    }
};

fn find(p: *const Parser, xs: []const u32, kind: u32, d: u32) ?usize {
    var i: usize = 0;
    while (i < xs.len) : (i += 4) {
        if (xs[i] == kind and (xs[i + 1] == d or (kind == Shape.call_offset and same(p, xs[i + 1], d)))) return i / 4;
    }
    return null;
}
/// Where the `n`th of them is from the address of the vtable.
fn before(u: *const Unit, n: usize) i64 {
    return -(@as(i64, @intCast(n)) + head + 1) * u.target.word();
}

/// Whether one of two virtual functions overrides the other when their classes allow it.
fn same(p: *const Parser, f: u32, g: u32) bool {
    const u = p.u;
    const a = u.funcOf(f).role == .destructor;
    const b = u.funcOf(g).role == .destructor;
    if (a or b) return a and b;
    return u.decl(f).name == u.decl(g).name and decls.sameSignature(p, u.decl(f).ty, u.decl(g).ty);
}

/// What the vtable of class `d` says about the place of its virtual base `v`: at this distance from
/// its address.
pub fn basePlace(p: *Parser, d: u32, v: u32) Error!i64 {
    const u = p.u;
    const h = try Shape.of(p, d);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    try h.offsets(d, 0, 0, false, mark);
    return before(u, find(p, u.stack.from(mark), Shape.base_offset, v) orelse return u.fail(u.decl(d).loc, "'{s}' does not have this virtual base", u.decl(d).name));
}
/// The same for how `this` moves when `f` of the virtual base `v` is called.
fn callPlace(p: *Parser, v: u32, f: u32) Error!i64 {
    const u = p.u;
    const h = try Shape.of(p, v);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    try h.offsets(v, 0, 0, true, mark);
    return before(u, find(p, u.stack.from(mark), Shape.call_offset, f) orelse return u.fail(u.decl(f).loc, "'{s}' has no place in the vtable of a virtual base", u.decl(f).name));
}

/// The number of the word that virtual function `f` has in the vtable of its class. A destructor has
/// two: the whole object's, and the one that also frees the memory.
pub fn slotOf(p: *Parser, f: u32) Error!u32 {
    const u = p.u;
    if (u.funcOf(f).slot != none) return u.funcOf(f).slot;
    const d = u.memberOf(f).?;
    const h = try Shape.of(p, d);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    try h.functions(d, 0, mark);
    const xs = u.stack.from(mark);
    var n: u32 = 0;
    var i: usize = 0;
    while (i < xs.len) : (i += 3) {
        const g = xs[i];
        if (u.memberOf(g).? == d) u.funcOf(g).slot = n;
        n += if (u.funcOf(g).role == .destructor) 2 else 1;
    }
    if (u.funcOf(f).slot == none) return u.fail(u.decl(f).loc, "'{s}' has no place in a vtable", u.decl(f).name);
    return u.funcOf(f).slot;
}

/// The class a result points or refers to, or null.
fn resultClass(p: *Parser, f: u32) Error!?u32 {
    const t = &p.u.types;
    const r = t.node(p.u.decl(f).ty).a;
    const to = if (t.kind(r) == .pointer) t.pointee(r) else if (t.isRef(r)) t.deref(r) else return null;
    return convert_.needClass(p, to, p.u.decl(f).loc);
}
/// How the result of `f` becomes that of `g`, which it overrides; null: it is the same.
fn resultAdjust(p: *Parser, f: u32, g: u32) Error!?Adjust {
    const u = p.u;
    if (f == g or u.funcOf(f).role == .destructor) return null;
    if (u.types.same(u.types.node(u.decl(f).ty).a, u.types.node(u.decl(g).ty).a)) return null;
    const other = "'{s}' returns something else than the function it overrides";
    const from = try resultClass(p, f) orelse return u.fail(u.decl(f).loc, other, u.decl(f).name);
    const to = try resultClass(p, g) orelse return u.fail(u.decl(f).loc, other, u.decl(f).name);
    if (from == to) return null;
    if (!u.classOf(from).complete) return u.fail(u.decl(f).loc, other, u.decl(f).name);
    const q = try layout.findBase(u, from, to) orelse return u.fail(u.decl(f).loc, other, u.decl(f).name);
    if (q.ambiguous) return u.fail(u.decl(f).loc, other, u.decl(f).name);
    if (q.through == none) return if (q.offset == 0) null else .{ .fixed = @intCast(q.offset) };
    return .{ .fixed = @intCast(q.offset - layout.virtualBase(u, from, q.through).?), .vcall = try basePlace(p, from, q.through) };
}

/// The first virtual function that is neither pure nor written in the class: the file that has it has
/// the vtable too. None: every file that needs the vtable makes it. One that becomes inline outside of
/// the class still counts, but not where the rules of ARM hold.
pub fn keyFunction(u: *const Unit, d: u32) u32 {
    const late = u.target.eabi() or u.target.arch.isWasm() or (u.target.arch == .aarch64 and u.target.os == .macos);
    var f = u.scope(u.decl(d).inner).first;
    while (f != none) : (f = u.decl(f).sibling) {
        if (u.decl(f).kind != .function) continue;
        const x = u.funcOf(f);
        if (x.virtual and !x.pure and !x.implicit and !x.deleted and (!u.decl(f).flags.@"inline" or (x.inline_later and !late))) return f;
    }
    return none;
}

// ---- groups ----

/// A vtable in the group: of the object at `at`; its address is that of entry `point`.
pub const Table = struct { at: u64, point: u32 };

pub const Group = struct {
    entries: base.List(Entry),
    tables: base.List(Table),
    /// Bytes of an entry.
    word: u32,

    /// Bytes from the start of the group to the address of the vtable for the object at `at`.
    pub fn pointOf(g: *const Group, at: u64) ?u32 {
        for (g.tables.slice()) |t| if (t.at == at) return t.point * g.word;
        return null;
    }
};

const Builder = struct {
    h: Shape,
    g: Group,
    /// Virtual bases that share the vtable of a class; those that have theirs.
    shared: base.List(u32),
    done: base.List(u32),

    /// The vtable of `d` at `at` and those of its bases that are not virtual. `below`: there is a
    /// virtual base on the way to it.
    fn table(b: *Builder, d: u32, at: u64, below: bool, is_virtual: bool) Error!void {
        const h = &b.h;
        const u = h.u;
        const e = &b.g.entries;
        const mark = u.stack.len;
        try h.offsets(d, at, at, is_virtual, mark);
        var i = u.stack.len;
        while (i > mark) {
            i -= 4;
            _ = try e.add(.{ .number = @bitCast(number(u.stack.items[i + 2], u.stack.items[i + 3])) });
        }
        u.stack.len = mark;
        _ = try e.add(.{ .number = @bitCast(h.most_at -% at) });
        _ = try e.add(.type_info);
        _ = try b.g.tables.add(.{ .at = at, .point = e.len });
        try h.functions(d, at, mark);
        i = mark;
        const end = u.stack.len;
        while (i < end) : (i += 3) {
            const x: Place = .{ .f = u.stack.items[i], .at = number(u.stack.items[i + 1], u.stack.items[i + 2]) };
            const variants: []const mangle.Variant = if (u.funcOf(x.f).role == .destructor) &.{ .complete, .deleting } else &.{.plain};
            for (variants) |v| {
                // Of a virtual base that is somewhere else: nobody calls it through this table.
                if (x.at != at) {
                    _ = try e.add(.{ .number = 0 });
                    continue;
                }
                const to = h.overrider(x);
                var s: Slot = .{ .f = to.f, .variant = v };
                if (!u.funcOf(to.f).pure) {
                    s.result = try resultAdjust(h.p, to.f, x.f);
                    if (s.result != null or to.at != x.at) s.this = try h.thisAdjust(x, to);
                }
                _ = try e.add(.{ .function = s });
            }
        }
        u.stack.len = mark;
        try b.others(d, at, below);
    }

    /// The vtables of the bases of `d` that are not virtual.
    fn others(b: *Builder, d: u32, at: u64, below: bool) Error!void {
        const u = b.h.u;
        const c = u.classOf(d).*;
        for (u.basesOf(d)) |x| {
            if (x.virtual or !try isDynamic(u, x.class)) continue;
            // While a base is made only what depends on virtual bases differs from its own.
            if (b.h.whole != b.h.most and !below and u.classOf(x.class).nvbases == 0) continue;
            const to = at + x.offset;
            if (x.class == c.primary and !c.primary_virtual) try b.others(x.class, to, below) else try b.table(x.class, to, below, false);
        }
    }

    fn findShared(b: *Builder, d: u32, at: u64) Error!void {
        const h = &b.h;
        const c = h.u.classOf(d);
        if (c.primary != none and c.primary_virtual and h.virtualAt(c.primary) == at) _ = try b.shared.add(c.primary);
        for (h.u.basesOf(d)) |*x| try b.findShared(x.class, h.baseAt(x, at));
    }
    fn virtuals(b: *Builder, d: u32) Error!void {
        const h = &b.h;
        for (h.u.basesOf(d)) |x| {
            if (x.virtual and try isDynamic(h.u, x.class) and std.mem.indexOfScalar(u32, b.shared.slice(), x.class) == null and std.mem.indexOfScalar(u32, b.done.slice(), x.class) == null) {
                _ = try b.done.add(x.class);
                try b.table(x.class, h.virtualAt(x.class), true, true);
            }
            if (h.u.classOf(x.class).nvbases != 0) try b.virtuals(x.class);
        }
    }
};

/// Of the vtables of class `d`: `_ZTV`.
pub fn group(p: *Parser, a: *base.Arena, d: u32) Error!Group {
    return construction(p, a, d, d, 0, false);
}
/// Of the base `d` at `at` of `whole` while that is made or destroyed: `_ZTC`.
pub fn construction(p: *Parser, a: *base.Arena, whole: u32, d: u32, at: u64, is_virtual: bool) Error!Group {
    var h = try Shape.of(p, whole);
    h.most = d;
    h.most_at = at;
    const n = count(p.u, d);
    var b: Builder = .{
        .h = h,
        .g = .{ .entries = try .init(a, n.words()), .tables = try .init(a, n.parts), .word = p.u.target.word() },
        .shared = try .init(a, n.parts),
        .done = try .init(a, n.parts),
    };
    try b.table(d, at, false, is_virtual);
    try b.findShared(d, at);
    try b.virtuals(d);
    return b.g;
}
/// How much room the lists need.
const Count = struct {
    /// Ways to bases, the class itself included; virtual functions in all of them, destructors twice.
    parts: usize = 0,
    functions: usize = 0,

    /// Every part has at most one table: what stands in front, and all functions.
    fn words(n: Count) usize {
        return n.parts * (2 + n.parts + 2 * n.functions);
    }
};
fn count(u: *const Unit, d: u32) Count {
    var n: Count = .{};
    countIn(u, d, &n);
    return n;
}
fn countIn(u: *const Unit, d: u32, n: *Count) void {
    n.parts += 1;
    var f = u.scope(u.decl(d).inner).first;
    while (f != none) : (f = u.decl(f).sibling) if (u.decl(f).kind == .function and u.funcOf(f).virtual) {
        n.functions += 2;
    };
    for (u.basesOf(d)) |b| countIn(u, b.class, n);
}

// ---- the VTT ----

/// One word of a VTT: the vtable for the object of class `class` at `at` in the group of base `sub`;
/// none: in that of the class itself.
pub const Pointer = struct { sub: u32, class: u32, at: u64 };
/// A base with virtual bases of its own: its part of the list begins at `first`.
pub const Sub = struct { class: u32, at: u64, first: u32, is_virtual: bool };

pub const Vtt = struct {
    list: base.List(Pointer),
    subs: base.List(Sub),

    /// Which word a constructor of the class takes for its base at `at`. A virtual base that shares
    /// the pointer here may be somewhere else in a larger object: it has a word of its own.
    pub fn indexOf(v: *const Vtt, class: u32, at: u64) ?u32 {
        for (v.list.slice(), 0..) |x, i| if (x.sub == none and x.class == class and x.at == at) return @intCast(i);
        return null;
    }
    pub fn subOf(v: *const Vtt, class: u32, at: u64) ?u32 {
        for (v.subs.slice()) |x| if (x.class == class and x.at == at) return x.first;
        return null;
    }
};

pub fn vtt(p: *Parser, a: *base.Arena, d: u32) Error!Vtt {
    const u = p.u;
    const h = try Shape.of(p, d);
    const n = count(u, d);
    var v: Vtt = .{ .list = try .init(a, n.parts * (n.parts + 1)), .subs = try .init(a, n.parts) };
    try partOf(&h, &v, d, 0, false, true);
    return v;
}
fn partOf(h: *const Shape, v: *Vtt, d: u32, at: u64, is_virtual: bool, main: bool) Error!void {
    const u = h.u;
    if (u.classOf(d).nvbases == 0) return;
    const sub: u32 = if (main) none else try v.subs.add(.{ .class = d, .at = at, .first = v.list.len, .is_virtual = is_virtual });
    _ = try v.list.add(.{ .sub = sub, .class = d, .at = at });
    for (u.basesOf(d)) |b| if (!b.virtual) try partOf(h, v, b.class, at + b.offset, false, false);
    const mark = u.stack.len;
    try secondary(h, v, d, at, false, sub, mark);
    u.stack.len = mark;
    if (main) try virtualParts(h, v, d, mark);
    u.stack.len = mark;
}
/// The other vtable pointers of the object that a base constructor cannot know.
fn secondary(h: *const Shape, v: *Vtt, d: u32, at: u64, below: bool, sub: u32, mark: u32) Error!void {
    const u = h.u;
    const c = u.classOf(d).*;
    if (c.nvbases == 0 and !below) return;
    for (u.basesOf(d)) |*b| {
        if (!try isDynamic(u, b.class)) continue;
        if (b.virtual and try seen(u, mark, b.class)) continue;
        const to = h.baseAt(b, at);
        const under = below or b.virtual;
        const is_primary = !b.virtual and !c.primary_virtual and c.primary == b.class;
        if (!is_primary and (under or u.classOf(b.class).nvbases != 0)) _ = try v.list.add(.{ .sub = sub, .class = b.class, .at = to });
        try secondary(h, v, b.class, to, under, sub, mark);
    }
}
fn virtualParts(h: *const Shape, v: *Vtt, d: u32, mark: u32) Error!void {
    const u = h.u;
    for (u.basesOf(d)) |b| {
        if (b.virtual) {
            if (try seen(u, mark, b.class)) continue;
            try partOf(h, v, b.class, h.virtualAt(b.class), true, false);
        }
        if (u.classOf(b.class).nvbases != 0) try virtualParts(h, v, b.class, mark);
    }
}
/// Whether `d` is on the stack from `mark` on; it is afterwards.
fn seen(u: *Unit, mark: u32, d: u32) Error!bool {
    if (std.mem.indexOfScalar(u32, u.stack.from(mark), d) != null) return true;
    _ = try u.stack.add(d);
    return false;
}

// ---- vtable pointers of an object ----

/// A vtable pointer: at `offset` from the virtual base `through` (none: from the object).
pub const Pointed = struct { class: u32, at: u64, through: u32, offset: u64 };

/// The vtable pointers of an object of class `d`, its own first.
pub fn pointers(p: *Parser, a: *base.Arena, d: u32) Error!base.List(Pointed) {
    const h = try Shape.of(p, d);
    var list: base.List(Pointed) = try .init(a, count(p.u, d).parts);
    const mark = p.u.stack.len;
    defer p.u.stack.len = mark;
    if (try isDynamic(p.u, d)) try pointed(&h, &list, d, 0, none, 0, false, mark);
    return list;
}
fn pointed(h: *const Shape, list: *base.List(Pointed), d: u32, at: u64, through: u32, from: u64, shared: bool, mark: u32) Error!void {
    const u = h.u;
    if (!shared) _ = try list.add(.{ .class = d, .at = at, .through = through, .offset = at - from });
    const c = u.classOf(d).*;
    for (u.basesOf(d)) |*b| {
        if (!try isDynamic(u, b.class)) continue;
        if (b.virtual and try seen(u, mark, b.class)) continue;
        const to = h.baseAt(b, at);
        try pointed(h, list, b.class, to, if (b.virtual) b.class else through, if (b.virtual) to else from, !b.virtual and !c.primary_virtual and c.primary == b.class, mark);
    }
}

// ---- thunks of a function ----

/// Every way `f` is called that needs a thunk, by the bases of its class: the file with `f` has them.
pub fn thunks(p: *Parser, a: *base.Arena, f: u32) Error!base.List(Slot) {
    const u = p.u;
    const d = u.memberOf(f).?;
    const h = try Shape.of(p, d);
    var list: base.List(Slot) = try .init(a, 2 * count(u, d).parts);
    try thunksIn(&h, &list, f, d, 0);
    return list;
}
fn thunksIn(h: *const Shape, list: *base.List(Slot), f: u32, d: u32, at: u64) Error!void {
    const u = h.u;
    for (u.basesOf(d)) |*b| {
        const to = h.baseAt(b, at);
        const g = classes.sameIn(h.p, b.class, f);
        if (g != none and u.funcOf(g).virtual) {
            var s: Slot = .{ .f = f, .result = try resultAdjust(h.p, f, g), .this = try h.thisAdjust(.{ .f = g, .at = to }, .{ .f = f, .at = 0 }) };
            if (!s.isDirect()) for (@as([]const mangle.Variant, if (u.funcOf(f).role == .destructor) &.{ .complete, .deleting } else &.{.plain})) |v| {
                s.variant = v;
                const old = for (list.slice()) |x| {
                    if (x.variant == v and std.meta.eql(x.this, s.this) and std.meta.eql(x.result, s.result)) break true;
                } else false;
                if (!old) _ = try list.add(s);
            };
        }
        try thunksIn(h, list, f, b.class, to);
    }
}
