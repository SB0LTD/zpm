//! @zpm/cxx: the tables of a class as Visual C++ makes them: which pointers to tables an object
//! has, which functions are in a table of virtual functions (vftable) and how `this` and results
//! are moved for them, and where the virtual bases are (vbtable).
//!
//! A class has a vftable for every pointer to one in its objects, its own and those of its bases.
//! New functions come behind those of the first one. A virtual function is given the part of the
//! object that has the pointer through which it is called first, not the object of its own class:
//! it knows how far that is. Only where another class lies in between a thunk is needed.
//!
//! Overloads that a class adds stand in the table where the first of them is, the last one first.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const ms_layout = @import("ms_layout.sig");
const ms_mangle = @import("ms_mangle.sig");

const none = base.none;
const Error = base.Error;
const Unit = unit.Unit;
pub const Adjust = ms_mangle.Mangler.Adjust;

pub const Which = enum { vftable, vbtable };

/// A pointer to a table in an object of a class.
pub const Pointer = struct {
    /// The class that has the pointer itself, and the one whose table it leads to: its functions, or
    /// its virtual bases.
    own: u32,
    holder: u32,
    /// The virtual base it is in; none.
    through: u32 = none,
    /// From the start of that, or of the object, to the object of class `own`.
    offset: u64 = 0,
    /// The same from the start of the object.
    at: u64 = 0,
    /// The bases that tell it from the others in the names of tables.
    path: []const u32 = &.{},
    next: u32 = none,
    /// The bases from the class to `own`, and the virtual ones among them, from the inside out.
    way: []const u32 = &.{},
    virtuals: []const u32 = &.{},
};

/// How a result is moved: first to the virtual base that `entry` of the vbtable says, whose pointer
/// is at `vbptr`.
pub const Move = struct {
    fixed: i64 = 0,
    vbptr: i64 = 0,
    entry: u32 = 0,

    pub fn isNothing(x: Move) bool {
        return x.fixed == 0 and x.entry == 0;
    }
};

/// A function in a vftable.
pub const Slot = struct {
    /// The function called, and the one the caller knows.
    f: u32,
    as: u32,
    this: Adjust = .{},
    result: Move = .{},
    /// A thunk because of the result: named after the type of `as`.
    covariant: bool = false,

    pub fn isDirect(s: *const Slot) bool {
        return !s.covariant and s.this.fixed == 0 and s.this.vtordisp == 0;
    }
};

// ---- pointers ----

fn sharing(u: *const Unit, d: u32) u32 {
    for (u.basesOf(d)) |b| if (!b.virtual and u.classOf(b.class).vbptr != none) return b.class;
    return none;
}

fn joined(a: *base.Arena, x: []const u32, y: []const u32) Error![]const u32 {
    const r = try a.take(u32, x.len + y.len);
    @memcpy(r[0..x.len], x);
    @memcpy(r[x.len..], y);
    return r;
}

/// The pointers of an object of class `d`, in the order of its bases. In `a`.
pub fn pointers(u: *Unit, a: *base.Arena, d: u32, which: Which) Error![]Pointer {
    try layout.layOut(u, d);
    const c = u.classOf(d).*;
    const parts = try a.take([]Pointer, c.nbases);
    var n: usize = 1;
    for (parts, 0..) |*x, i| {
        x.* = try pointers(u, a, u.basesOf(d)[i].class, which);
        n += x.len;
    }
    var list: base.List(Pointer) = try .init(a, n);
    if (if (which == .vftable) c.own_vptr else c.own_vbptr) _ = try list.add(.{ .own = d, .holder = d });
    const shared = if (which == .vftable) c.primary else sharing(u, d);
    // The virtual bases that have been there.
    const mark = u.stack.len;
    defer u.stack.len = mark;
    for (parts, 0..) |ps, i| {
        const b = u.basesOf(d)[i];
        if (b.virtual and std.mem.indexOfScalar(u32, u.stack.from(mark), b.class) != null) continue;
        for (ps) |old| {
            const seen = for (old.virtuals) |v| {
                if (std.mem.indexOfScalar(u32, u.stack.from(mark), v) != null) break true;
            } else false;
            if (seen) continue;
            var p = old;
            if (p.path.len == 0 or p.path[p.path.len - 1] != b.class) p.next = b.class;
            if (p.holder == b.class and b.class == shared) p.holder = d;
            p.way = try joined(a, &.{b.class}, p.way);
            if (b.virtual) {
                p.virtuals = try joined(a, p.virtuals, &.{b.class});
                p.through = p.virtuals[0];
            } else if (p.virtuals.len == 0) p.offset += b.offset;
            p.at = p.offset + if (p.through != none) layout.virtualBase(u, d, p.through) orelse 0 else 0;
            _ = try list.add(p);
        }
        if (b.virtual) _ = try u.stack.add(b.class);
        const k = u.classOf(b.class).*;
        for (0..k.nvbases) |j| _ = try u.stack.add(u.extra.items[k.vbases + 3 * j]);
    }
    try tell(a, list.slice());
    return list.slice();
}

/// Makes the names different.
fn tell(a: *base.Arena, xs: []Pointer) Error!void {
    var again = true;
    while (again) {
        again = false;
        const same = try a.fill(bool, xs.len, false);
        for (xs, 0..) |*x, i| for (xs[i + 1 ..], i + 1..) |*y, j| {
            if (!std.mem.eql(u32, x.path, y.path)) continue;
            same[i] = true;
            same[j] = true;
        };
        for (xs, same) |*x, s| {
            if (!s or x.next == none) continue;
            x.path = try joined(a, x.path, &.{x.next});
            x.next = none;
            again = true;
        }
    }
}

// ---- virtual bases ----

/// The virtual bases of `d` in the order of its vbtable, onto `Unit.stack`.
fn entries(u: *Unit, d: u32, mark: u32) Error!void {
    const s = sharing(u, d);
    if (s != none) try entries(u, s, mark);
    const first = u.stack.len;
    try layout.makeOrder(u, d, first);
    var n = first;
    for (first..u.stack.len) |i| {
        const v = u.stack.items[i];
        if (std.mem.indexOfScalar(u32, u.stack.items[mark..first], v) != null) continue;
        u.stack.items[n] = v;
        n += 1;
    }
    u.stack.len = n;
}
/// The number of the entry for virtual base `v` in the vbtable of `d`; the first is 1.
pub fn entryOf(u: *Unit, d: u32, v: u32, loc: u32) Error!u32 {
    try layout.layOut(u, d);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    try entries(u, d, mark);
    const i = std.mem.indexOfScalar(u32, u.stack.from(mark), v) orelse return u.fail(loc, "'{s}' does not have this virtual base", u.decl(d).name);
    return @intCast(i + 1);
}
/// What is in the vbtable that `p`, a pointer of class `d`, leads to.
pub fn displacements(u: *Unit, a: *base.Arena, d: u32, p: *const Pointer) Error![]i32 {
    const mark = u.stack.len;
    defer u.stack.len = mark;
    try entries(u, p.holder, mark);
    const vs = u.stack.from(mark);
    const r = try a.take(i32, vs.len + 1);
    const own = ms_layout.vbptrOffset(u, p.own);
    r[0] = @intCast(-own);
    const from = @as(i64, @intCast(p.at)) + own;
    for (vs, r[1..]) |v, *x| x.* = @intCast(@as(i64, @intCast(layout.virtualBase(u, d, v) orelse 0)) - from);
    return r;
}

// ---- functions ----

/// A function and where the object of its class is; `through`: the last virtual base on the way.
const Place = struct { f: u32, at: u64, through: u32 = none };

const Builder = struct {
    u: *Unit,
    whole: u32,
    p: *const Pointer,
    slots: base.List(Slot),
    infos: base.List(Info),
    /// Classes whose functions are in.
    done: base.List(u32),

    const Info = struct {
        f: u32,
        index: u32,
        /// It has a slot of its own since its result is another one: those that override it get one too.
        extra: bool = false,
        shadowed: bool = false,
    };

    fn virtualAt(b: *const Builder, v: u32) u64 {
        return layout.virtualBase(b.u, b.whole, v) orelse 0;
    }
    fn baseAt(b: *const Builder, x: *const unit.Base, at: u64) u64 {
        return if (x.virtual) b.virtualAt(x.class) else at + x.offset;
    }
    fn contains(b: *const Builder, d: u32, at: u64, own: u32, own_at: u64) bool {
        if (d == own and at == own_at) return true;
        for (b.u.basesOf(d)) |*x| if (b.contains(x.class, b.baseAt(x, at), own, own_at)) return true;
        return false;
    }
    /// The function a call of `x` ends in.
    fn overrider(b: *const Builder, x: Place) Place {
        var best: ?Place = null;
        b.search(b.whole, 0, none, x, &best);
        return best orelse x;
    }
    fn search(b: *const Builder, d: u32, at: u64, through: u32, x: Place, best: *?Place) void {
        const u = b.u;
        if (!b.contains(d, at, u.memberOf(x.f).?, x.at)) return;
        const g = ms_layout.ownIn(u, d, x.f);
        if (g == none) {
            for (0..u.basesOf(d).len) |i| {
                const y = u.basesOf(d)[i];
                b.search(y.class, b.baseAt(&y, at), if (y.virtual) y.class else through, x, best);
            }
            return;
        }
        // One further down hides those it has as bases.
        if (best.*) |y| if (!b.contains(d, at, u.memberOf(y.f).?, y.at)) return;
        best.* = .{ .f = g, .at = at, .through = through };
    }

    /// Where the object is that `x` wants to be given.
    fn thisOf(b: *const Builder, x: Place) u64 {
        var least: ?u64 = null;
        b.roots(b.u.memberOf(x.f).?, x.at, null, x, &least);
        return least orelse x.at;
    }
    /// Over all functions `x` overrides that override none.
    fn roots(b: *const Builder, d: u32, at: u64, last: ?u64, x: Place, least: *?u64) void {
        const u = b.u;
        for (0..u.basesOf(d).len) |i| {
            const y = u.basesOf(d)[i];
            // As it is in an object of the class of `x` alone.
            const to = if (y.virtual) x.at + (layout.virtualBase(u, u.memberOf(x.f).?, y.class) orelse 0) else at + y.offset;
            const behind = if (y.virtual) to else last;
            if (ms_layout.ownIn(u, y.class, x.f) == none or ms_layout.overrides(u, y.class, x.f)) {
                b.roots(y.class, to, behind, x, least);
                continue;
            }
            const r = if (u.funcOf(x.f).role == .destructor) behind orelse x.at else to;
            if (least.* == null or least.*.? > r) least.* = r;
        }
    }

    fn adjust(b: *const Builder, to: Place, overrides_: bool) Error!Adjust {
        const u = b.u;
        const p = b.p;
        const given = b.thisOf(to);
        var a: Adjust = .{ .fixed = @intCast(@as(i64, @intCast(given)) - @as(i64, @intCast(p.at))) };
        if (!overrides_ or p.through == none) return a;
        const c = u.classOf(b.whole).*;
        const has = for (0..c.nvbases) |i| {
            if (u.extra.items[c.vbases + 3 * i] == p.through) break (c.vtordisps >> @intCast(i)) & 1 != 0;
        } else false;
        if (!has) return a;
        const v_at: i64 = @intCast(b.virtualAt(p.through));
        a.vtordisp = @intCast(v_at - @as(i64, @intCast(p.at)) - 4);
        if (u.memberOf(to.f).? == b.whole or to.through == none) return a;
        // The class of the function is in another virtual base: it may be anywhere.
        a.vbptr = @intCast(v_at + @as(i64, @intCast(p.offset)) - ms_layout.vbptrOffset(u, b.whole));
        a.entry = @intCast(4 * try entryOf(u, b.whole, to.through, u.decl(to.f).loc));
        a.fixed = @intCast(@as(i64, @intCast(given)) - @as(i64, @intCast(to.at)));
        return a;
    }

    fn add(b: *Builder, d: u32, at: u64, depth: usize) Error!void {
        const u = b.u;
        if (!u.classOf(d).polymorphic) return;
        if (depth < b.p.way.len) {
            const next = b.p.way[depth];
            const x = for (u.basesOf(d)) |y| {
                if (y.class == next) break y;
            } else return;
            try b.add(next, b.baseAt(&x, at), depth + 1);
            _ = try b.done.add(next);
        }
        // Overloads together, the last one first.
        const mark = u.stack.len;
        defer u.stack.len = mark;
        try virtuals(u, d, mark);
        const end = u.stack.len;
        for (mark..end) |i| try b.one(u.stack.items[i], d, at);
    }

    fn infoFor(b: *Builder, f: u32) ?*Info {
        for (b.infos.slice()) |*x| if (x.f == f) return x;
        return null;
    }

    fn one(b: *Builder, f: u32, d: u32, at: u64) Error!void {
        const u = b.u;
        const to = b.overrider(.{ .f = f, .at = at });
        var old: u32 = none;
        var i = b.done.len;
        while (i != 0 and old == none) {
            i -= 1;
            old = ms_layout.ownIn(u, b.done.items[i], f);
        }
        const this = try b.adjust(to, old != none or to.f != f);
        var covariant = false;
        var extra = false;
        if (old != none) {
            // It may be in another table.
            const x = b.infoFor(old) orelse return;
            extra = x.extra or !(try moveOf(u, f, old)).isNothing();
            if (!extra) {
                x.f = f;
                return;
            }
            x.shadowed = true;
            covariant = !(f == to.f and this.fixed == 0 and this.vtordisp == 0);
        } else if (at != b.p.at or ms_layout.overrides(u, d, f)) return;
        _ = try b.infos.add(.{ .f = f, .index = b.slots.len, .extra = extra });
        var s: Slot = .{ .f = to.f, .as = f, .this = this, .covariant = covariant };
        if (!u.funcOf(to.f).pure) s.result = try moveOf(u, to.f, f);
        if (!s.result.isNothing()) s.covariant = true;
        _ = try b.slots.add(s);
    }
};

/// The virtual functions of class `d` itself, onto `Unit.stack`.
fn virtuals(u: *Unit, d: u32, mark: u32) Error!void {
    // What the compiler declared stands behind the others.
    for ([_]bool{ false, true }) |implicit| {
        var f = u.scope(u.decl(d).inner).first;
        while (f != none) : (f = u.decl(f).sibling) {
            if (u.decl(f).kind != .function or !u.funcOf(f).virtual or u.funcOf(f).implicit != implicit) continue;
            // In front of those of the same name.
            var at = u.stack.len;
            for (u.stack.from(mark), mark..) |g, i| if (u.decl(g).name == u.decl(f).name) {
                at = @intCast(i);
                break;
            };
            _ = try u.stack.add(f);
            std.mem.copyBackwards(u32, u.stack.items[at + 1 .. u.stack.len], u.stack.items[at .. u.stack.len - 1]);
            u.stack.items[at] = f;
        }
    }
}

fn count(u: *const Unit, d: u32) usize {
    var n: usize = 0;
    var f = u.scope(u.decl(d).inner).first;
    while (f != none) : (f = u.decl(f).sibling) {
        if (u.decl(f).kind == .function and u.funcOf(f).virtual) n += 1;
    }
    return n;
}
fn build(u: *Unit, a: *base.Arena, d: u32, p: *const Pointer) Error!Builder {
    var n = count(u, d);
    for (p.way) |x| n += count(u, x);
    var b: Builder = .{ .u = u, .whole = d, .p = p, .slots = try .init(a, n), .infos = try .init(a, n), .done = try .init(a, p.way.len) };
    try b.add(d, 0, 0);
    return b;
}

/// The functions in the vftable that `p`, a pointer of class `d`, leads to.
pub fn functions(u: *Unit, a: *base.Arena, d: u32, p: *const Pointer) Error![]Slot {
    const b = try build(u, a, d, p);
    return b.slots.slice();
}

/// The class a result points or refers to.
fn resultClass(u: *Unit, f: u32) ?u32 {
    const t = &u.types;
    const r = t.node(u.decl(f).ty).a;
    return u.classType(if (t.kind(r) == .pointer) t.pointee(r) else if (t.isRef(r)) t.deref(r) else return null);
}
/// How the result of `f` becomes that of `g`, which it overrides.
fn moveOf(u: *Unit, f: u32, g: u32) Error!Move {
    if (f == g or u.funcOf(f).role == .destructor) return .{};
    if (u.types.same(u.types.node(u.decl(f).ty).a, u.types.node(u.decl(g).ty).a)) return .{};
    const loc = u.decl(f).loc;
    const other = "'{s}' returns something else than the function it overrides";
    const from = resultClass(u, f) orelse return u.fail(loc, other, u.decl(f).name);
    const to = resultClass(u, g) orelse return u.fail(loc, other, u.decl(f).name);
    if (from == to) return .{};
    if (!u.classOf(from).complete) return u.fail(loc, other, u.decl(f).name);
    const q = try layout.findBase(u, from, to) orelse return u.fail(loc, other, u.decl(f).name);
    if (q.ambiguous) return u.fail(loc, other, u.decl(f).name);
    if (q.through == none) return .{ .fixed = @intCast(q.offset) };
    return .{
        .fixed = @intCast(q.offset - (layout.virtualBase(u, from, q.through) orelse 0)),
        .vbptr = ms_layout.vbptrOffset(u, from),
        .entry = try entryOf(u, from, q.through, loc),
    };
}

// ---- how a virtual function is called ----

/// Which function it is in the vftable of a pointer of its class: in virtual base `through`, or
/// none, and `offset` bytes from there.
pub const Location = struct { index: u32, through: u32, offset: u32 };

pub fn placeOf(u: *Unit, f: u32, loc: u32) Error!Location {
    if (u.funcOf(f).slot == none) {
        var mem: [128 << 10]u8 align(16) = undefined;
        var a: base.Arena = .{ .mem = &mem };
        const d = u.memberOf(f).?;
        locate(u, &a, d) catch |e| {
            if (e != error.NoSpace) return e;
            return u.fail(loc, "the virtual functions of '{s}' are too many for this compiler", u.decl(d).name);
        };
        if (u.funcOf(f).slot == none) return u.fail(loc, "'{s}' has no place in a table of virtual functions", u.decl(f).name);
    }
    const x = u.funcOf(f);
    return .{ .index = x.slot, .through = x.slot_through, .offset = x.slot_offset };
}
/// Finds the places of all virtual functions of class `d`.
fn locate(u: *Unit, a: *base.Arena, d: u32) Error!void {
    const ps = try pointers(u, a, d, .vftable);
    // Several tables may have it: that of no virtual base, then the first of those, comes first.
    const best = try a.take(u64, ps.len);
    for (ps, best) |*p, *x| x.* = (@as(u64, if (p.through == none) 0 else try entryOf(u, d, p.through, u.decl(d).loc)) << 32) | @as(u32, @intCast(p.offset));
    var last: ?u64 = null;
    while (true) {
        var next: ?usize = null;
        for (best, 0..) |x, i| {
            if (last != null and x <= last.?) continue;
            if (next == null or x < best[next.?]) next = i;
        }
        const i = next orelse return;
        last = best[i];
        const keep = a.pos;
        defer a.pos = keep;
        const b = try build(u, a, d, &ps[i]);
        for (b.infos.slice()) |x| {
            if (x.shadowed or u.memberOf(x.f).? != d) continue;
            const g = u.funcOf(x.f);
            if (g.slot != none) continue;
            g.slot = x.index;
            g.slot_through = ps[i].through;
            g.slot_offset = @intCast(ps[i].offset);
        }
    }
}

/// How far the object that virtual function `f` is given is from that of its class, in an object
/// that is only that class.
pub fn thisOffset(u: *Unit, f: u32, loc: u32) Error!i64 {
    const x = try placeOf(u, f, loc);
    const d = u.memberOf(f).?;
    var r: i64 = if (u.funcOf(f).role == .destructor) 0 else x.offset;
    if (x.through != none) r += @intCast(layout.virtualBase(u, d, x.through) orelse 0);
    return r;
}
