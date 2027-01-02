//! @zpm/cxx: what constant.sig knows of memory: that of `new`, which whole object an address is in
//! (where its virtual bases are, what a virtual call ends in), and __builtin_bit_cast.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const layout = @import("layout.sig");
const check = @import("check.sig");
const constant = @import("constant.sig");
const wide = @import("wide.sig");
const twin = @import("twin.sig");
const template = @import("template.sig");
const dealloc = @import("dealloc.sig");
const classes = @import("class.sig");

const none = base.none;
const Error = base.Error;
const Type = types.Type;
const Tree = unit.Tree;
const Unit = unit.Unit;
const Runner = constant.Runner;
const Address = constant.Address;
const Value = constant.Value;
const Cell = constant.Cell;

/// What one `new` gave.
pub const Memory = struct {
    /// What is in it; `no_type`: it is from the function `operator new`, and nobody has said it yet.
    ty: Type,
    /// 0: it was given back.
    serial: u32,
    /// Of memory without a type: how much it is.
    bytes: u64 = 0,
    how: How,
    /// They lie at the end of the room of `Parser.cells`, which is so much shorter.
    cells: []Cell = &.{},

    pub const How = enum { one, array, raw };
};

const not_constant = "this is no constant";
const no_size = "this is not the size of an array of what the memory is for";

// ---- new and delete ----

fn take(r: *Runner, where: u32, ty: Type) Error![]Cell {
    const p = r.p;
    const mark = p.cells.len;
    try r.shapeOf(where, ty);
    const n = p.cells.len - mark;
    if (p.cells.items.len - p.cells.len < n) return p.failAt(where, "this object is too large for a constant", none);
    const from = p.cells.items.len - n;
    const to = p.cells.items[from..];
    @memcpy(to, p.cells.items[mark..][0..n]);
    p.cells.items = p.cells.items[0..from];
    p.cells.len = mark;
    return to;
}

fn allocate(r: *Runner, where: u32, ty: Type, how: Memory.How, bytes: u64) Error!Address {
    const p = r.p;
    const cells: []Cell = if (ty == types.no_type) &.{} else try take(r, where, ty);
    p.serial += 1;
    const x = p.heap.add(.{ .ty = ty, .serial = p.serial, .bytes = bytes, .how = how, .cells = cells }) catch return p.failAt(where, "this constant needs too much memory", none);
    return .{ .base = .heap, .x = x, .serial = p.serial };
}

/// The memory `a` points into.
pub fn at(r: *Runner, i: u32, a: Address) Error!*Memory {
    const p = r.p;
    if (a.x >= p.heap.len or p.heap.at(a.x).serial != a.serial) return r.fail(i, "memory is used that was given back");
    return p.heap.at(a.x);
}

fn giveBack(r: *Runner, i: u32, x: u32) Error!void {
    const p = r.p;
    if (x < r.floor) return r.fail(i, "a constant changes something outside of itself");
    p.heap.at(x).serial = 0;
    // The room is used again when all behind it is free.
    var again = true;
    while (again) {
        again = false;
        var k = p.heap.len;
        while (k > r.floor and p.heap.len - k < 64) {
            k -= 1;
            const m = p.heap.at(k);
            const end = p.cells.items.ptr + p.cells.items.len;
            if (m.serial != 0 or m.cells.len == 0 or m.cells.ptr != end) continue;
            p.cells.items = p.cells.items.ptr[0 .. p.cells.items.len + m.cells.len];
            m.cells = &.{};
            again = true;
        }
    }
    while (p.heap.len > r.floor) {
        const m = p.heap.at(p.heap.len - 1);
        if (m.serial != 0 or m.cells.len != 0) break;
        p.heap.len -= 1;
    }
}

/// All memory taken since `mark` must have been given back.
pub fn allBack(r: *Runner, i: u32, mark: u32) Error!void {
    var k = mark;
    while (k < r.p.heap.len) : (k += 1) if (r.p.heap.at(k).serial != 0) return r.fail(i, "memory from new is not given back in this constant");
}

fn isVoidPointer(u: *const Unit, ty: Type) bool {
    return u.types.kind(ty) == .pointer and u.types.kind(u.types.pointee(ty)) == .void;
}

pub fn isInStd(u: *const Unit, d: u32) bool {
    if (u.std_scope == none) return false;
    var s = u.decl(d).scope;
    while (s != none) : (s = u.scope(s).parent) if (s == u.std_scope) return true;
    return false;
}

/// `std::allocator<T>::allocate` and `deallocate`: they alone may call `operator new` itself.
pub fn isAllocator(u: *const Unit, f: u32) bool {
    const x = u.decl(f).name;
    if (x != u.known.allocate and x != u.known.deallocate) return false;
    const c = u.memberOf(f) orelse return false;
    return u.decl(c).name == u.known.allocator and isInStd(u, c);
}

pub fn new(r: *Runner, i: u32, t: *const Tree) Error!Value {
    const u = r.p.u;
    const ty = u.types.pointee(t.ty);
    var n: ?u64 = null;
    if (t.c != none) {
        const v = try r.eval(t.c);
        if (v != .int) return r.fail(i, not_constant);
        if (v.int < 0 or v.int > 1 << 24) return r.fail(i, "an array of this length in a constant");
        n = @intCast(v.int);
    }
    var to: ?Address = null;
    if (t.b != none) {
        const c = u.tree(t.b).*;
        const callee = u.tree(c.a).*;
        const f = if (callee.op == .name) callee.a else none;
        if (f == none or u.decl(f).kind != .function or u.memberOf(f) != null) return r.fail(i, "the operator new of a class is no constant");
        const ps = u.types.params_of(u.decl(f).ty);
        if (ps.len == 2 and isVoidPointer(u, ps[1])) {
            if (u.options.standard < 26 and (r.function == none or !isInStd(u, r.function))) return r.fail(i, "placement new in a constant needs C++26, or std::construct_at");
            const v = try r.eval(u.list(c.b)[1]);
            if (v != .address) return r.fail(i, not_constant);
            if (v.address.isNull()) return r.fail(i, "a null pointer is followed");
            to = v.address;
        } else if (ps.len != 1) {
            const told = ps.len == 2 and (dealloc.isStd(u, ps[1], u.known.align_val_t) or dealloc.isStd(u, u.types.deref(ps[1]), u.known.nothrow_t));
            if (!told) return r.fail(i, "this operator new is no constant");
        }
    }
    const whole = if (n) |k| try u.types.array(ty, k) else ty;
    if (u.classType(u.types.cvOf(ty))) |c| try template.complete(r.p, c, t.loc);
    const a = to orelse try allocate(r, t.loc, whole, if (n != null) .array else .one, 0);
    if (t.a == none) return .{ .address = a };
    const x = u.tree(t.a).*;
    const count = n orelse {
        try r.init(t.a, a, ty);
        return .{ .address = a };
    };
    if (u.types.kind(x.ty) == .array) {
        if (u.types.arrayLen(x.ty) > count) return r.fail(i, "there are more values than elements");
        try r.makeArray(t.a, &x, a, whole);
        return .{ .address = a };
    }
    // The same for every element behind all dimensions.
    var of = ty;
    var all = count;
    while (u.types.kind(of) == .array) : (of = u.types.node(of).a) all *|= u.types.arrayLen(of);
    const size = (try layout.sizeOf(u, of, t.loc)).size;
    for (0..@intCast(all)) |k| {
        const mark = r.p.locals.len;
        try r.step(i);
        try r.init(t.a, a.plus(k * size), of);
        try r.end(i, mark);
    }
    return .{ .address = a };
}

pub fn delete(r: *Runner, i: u32, t: *const Tree) Error!Value {
    const u = r.p.u;
    const v = try r.eval(t.a);
    if (v != .address) return r.fail(i, not_constant);
    if (v.address.isNull()) return .nothing;
    if (t.b != none) return r.fail(i, "the operator delete of a class is no constant");
    if (v.address.base != .heap) return r.fail(i, "delete of what is not from new");
    const m = (try at(r, i, v.address)).*;
    const how: Memory.How = if (t.flags.braces) .array else .one;
    if (m.how != how) return r.fail(i, if (m.how == .raw) "delete of memory that is not from new" else "new[] goes with delete[], and new with delete");
    var start = v.address;
    if (how == .one) {
        const ty = u.types.pointee(u.tree(t.a).ty);
        const class = u.classType(ty);
        if (class != null and u.classOf(class.?).polymorphic) {
            const w = try wholeOf(r, i, start, class.?) orelse return r.fail(i, not_constant);
            if (w.class != class.?) {
                const d = try classes.special(r.p, class.?, .destructor);
                if (d == none or !u.funcOf(d).virtual) return r.fail(i, "an object is deleted as its base, which has no virtual destructor");
            }
            start = w.at;
        } else if (!ty.sameBare(m.ty)) return r.fail(i, "an object is deleted as another type than its own");
    }
    if (start.offset != 0) return r.fail(i, "delete of what is not from new");
    try r.destroy(i, start, m.ty, false);
    _ = try at(r, i, start);
    try giveBack(r, i, start.x);
    return .nothing;
}

/// A call of `operator new` or `operator delete` itself, in std::allocator.
pub fn library(r: *Runner, i: u32, is_new: bool, args: []const u32) Error!Value {
    if (!r.allocating) return r.fail(i, "memory from operator new is no constant outside of std::allocator");
    const v = try r.eval(args[0]);
    if (is_new) {
        if (v != .int or v.int < 0 or v.int > 1 << 40) return r.fail(i, not_constant);
        return .{ .address = try allocate(r, r.p.u.tree(i).loc, types.no_type, .raw, @intCast(v.int)) };
    }
    if (v != .address) return r.fail(i, not_constant);
    if (v.address.isNull()) return .nothing;
    if (v.address.base != .heap or v.address.offset != 0 or (try at(r, i, v.address)).how != .raw) return r.fail(i, "operator delete of what is not from operator new");
    try giveBack(r, i, v.address.x);
    return .nothing;
}

/// Whether `f` is one of the global functions `library` is for: whether it is a new one.
pub fn isLibrary(u: *const Unit, f: u32) ?bool {
    const x = u.decl(f);
    if (x.kind != .function or x.scope != Unit.global or x.flags.constexpr or x.name == none) return null;
    const s = u.text(x.name);
    if (std.mem.startsWith(u8, s, "operator new")) return true;
    if (std.mem.startsWith(u8, s, "operator delete")) return false;
    return null;
}

/// A void* to `a` becomes a pointer to `to`: memory without a type is an array of them from now on.
pub fn typed(r: *Runner, i: u32, a: Address, to: Type) Error!void {
    if (a.base != .heap) return;
    const p = r.p;
    const u = p.u;
    // A pointer may be asked about, and given on, after the memory.
    if (a.x >= p.heap.len or p.heap.at(a.x).serial != a.serial) return;
    const m = p.heap.at(a.x);
    if (m.ty != types.no_type or u.types.kind(to) == .void or u.types.kind(to) == .func) return;
    if (u.classType(u.types.cvOf(to))) |c| try template.complete(r.p, c, u.tree(i).loc);
    const size = (try layout.sizeOf(u, to, u.tree(i).loc)).size;
    if (size == 0 or m.bytes % size != 0) return r.fail(i, no_size);
    if ((m.bytes / size) > (1 << 24)) return r.fail(i, "this object is too large for a constant");
    const ty = try u.types.array(to, m.bytes / size);
    m.cells = try take(r, u.tree(i).loc, ty);
    m.ty = ty;
}

// ---- which object it is ----

/// An object that is no base of another one: of class `class`, at `at`.
pub const Whole = struct { class: u32, at: Address };

/// Whether a `d` is at `want` in the `class` at `start`, on a way without virtual bases.
fn covers(u: *const Unit, class: u32, start: u64, d: u32, want: u64) bool {
    if (class == d and start == want) return true;
    for (u.basesOf(class)) |b| if (!b.virtual and covers(u, b.class, start + b.offset, d, want)) return true;
    return false;
}

const Search = struct {
    r: *Runner,
    i: u32,
    a: Address,
    d: u32,
    want: u64,

    fn inType(s: *Search, ty: Type, start: u64, shared: bool) Error!?Whole {
        const u = s.r.p.u;
        const t = &u.types;
        if (s.want < start) return null;
        switch (t.kind(ty)) {
            .array => {
                if (t.node(ty).flags.unknown) return null;
                const of = t.node(ty).a;
                const size = (try layout.sizeOf(u, of, u.tree(s.i).loc)).size;
                if (size == 0) return null;
                const k = (s.want - start) / size;
                return if (k < t.arrayLen(ty)) s.inType(of, start + k * size, shared) else null;
            },
            .record => {
                const class = t.node(ty).b;
                const z = try layout.sizeOf(u, ty, u.tree(s.i).loc);
                if (s.want - start >= @max(z.size, 1)) return null;
                if (s.holds(class, start) and (!shared or try s.isThere(class, start))) {
                    var a = s.a;
                    a.bit = 0;
                    a.offset = @intCast(start);
                    return .{ .class = class, .at = a };
                }
                if (try s.inParts(class, start, shared)) |x| return x;
                const c = u.classOf(class).*;
                for (0..c.nvbases) |k| {
                    const v = u.extra.items[c.vbases + 3 * k];
                    if (try s.inParts(v, start + layout.virtualBase(u, class, v).?, shared)) |x| return x;
                }
                return null;
            },
            else => return null,
        }
    }
    /// The members of `class` at `start`, and of its bases that are not virtual.
    fn inParts(s: *Search, class: u32, start: u64, shared: bool) Error!?Whole {
        const u = s.r.p.u;
        const inside = shared or u.classOf(class).key == .@"union";
        for (0..u.classOf(class).nfields) |k| {
            const f = u.fieldsOf(class)[k];
            if (u.fieldOf(f).is_bits) continue;
            if (try s.inType(u.decl(f).ty, start + u.fieldOf(f).offset, inside)) |x| return x;
        }
        for (0..u.classOf(class).nbases) |k| {
            const b = u.basesOf(class)[k];
            if (b.virtual) continue;
            if (try s.inParts(b.class, start + b.offset, inside)) |x| return x;
        }
        return null;
    }
    fn holds(s: *const Search, class: u32, start: u64) bool {
        const u = s.r.p.u;
        if (covers(u, class, start, s.d, s.want)) return true;
        const c = u.classOf(class).*;
        for (0..c.nvbases) |k| {
            const v = u.extra.items[c.vbases + 3 * k];
            if (covers(u, v, start + layout.virtualBase(u, class, v).?, s.d, s.want)) return true;
        }
        return false;
    }
    /// In a union: whether this member is the one that is there, as far as that is known.
    fn isThere(s: *Search, class: u32, start: u64) Error!bool {
        const u = s.r.p.u;
        if (s.a.base == .decl and !u.decl(s.a.x).flags.constexpr) return true;
        for (try s.r.cellsOf(s.i, s.a, false)) |*c| {
            if (c.at == start * 8 and c.ty.sameBare(u.decl(class).ty)) return c.set;
        }
        return true;
    }
};

/// The whole object that the `d` at `a` is or is a base of; null when that is not known.
pub fn wholeOf(r: *Runner, i: u32, a: Address, d: u32) Error!?Whole {
    const p = r.p;
    const u = p.u;
    if (a.offset < 0) return null;
    const ty = switch (a.base) {
        .local => blk: {
            if (a.x >= p.locals.len or p.locals.at(a.x).serial != a.serial) return r.fail(i, "an object is used after its end");
            break :blk p.locals.at(a.x).ty;
        },
        .heap => (try at(r, i, a)).ty,
        .object => u.objects.at(a.x).ty,
        .decl => if (u.decl(a.x).kind == .variable) u.decl(a.x).ty else return null,
        else => return null,
    };
    if (ty == types.no_type) return null;
    var s: Search = .{ .r = r, .i = i, .a = a, .d = d, .want = @intCast(a.offset) };
    return s.inType(ty, 0, false);
}

/// The `to` that is a base of the `from` at `a`, or that has it as one.
pub fn reach(r: *Runner, i: u32, a: Address, from: u32, to: u32) Error!Address {
    const u = r.p.u;
    if (from == to) return a;
    var b = a;
    if (try layout.findBase(u, from, to)) |q| {
        if (q.ambiguous) return r.fail(i, "the class has this base more than once");
        if (q.through == none) return a.plus(q.offset);
        const unknown = "where a virtual base is, is not known in this constant";
        const w = try wholeOf(r, i, a, from) orelse return r.fail(i, unknown);
        const place = layout.virtualBase(u, w.class, q.through) orelse return r.fail(i, unknown);
        const own = layout.virtualBase(u, from, q.through) orelse return r.fail(i, unknown);
        b.offset = w.at.offset +| @as(i64, @intCast(place + (q.offset - own)));
        return b;
    }
    if (try layout.findBase(u, to, from)) |q| {
        if (q.through != none or q.ambiguous) return r.fail(i, "a cast from a virtual base is not allowed in a constant");
        b.offset -|= @intCast(q.offset);
        return b;
    }
    return r.fail(i, "this cast is not allowed in a constant");
}

/// What a virtual call on the `d` at `a` sees: while a constructor or a destructor runs, the
/// object is one of its class.
pub fn dynamicOf(r: *Runner, i: u32, a: Address, d: u32) Error!?Whole {
    const u = r.p.u;
    if (a.offset < 0) return null;
    const want: u64 = @intCast(a.offset);
    var f: ?*const Runner = r;
    while (f) |x| : (f = x.outer) {
        if (x.making == none) continue;
        const s = x.self orelse continue;
        if (!s.sameObject(a) or s.offset < 0) continue;
        const found: Whole = .{ .class = x.making, .at = s };
        if (covers(u, x.making, @intCast(s.offset), d, want)) return found;
        const c = u.classOf(x.making).*;
        for (0..c.nvbases) |k| {
            const v = u.extra.items[c.vbases + 3 * k];
            const b = try reach(r, i, s, x.making, v);
            if (b.offset >= 0 and covers(u, v, @intCast(b.offset), d, want)) return found;
        }
    }
    return wholeOf(r, i, a, d);
}

// ---- __builtin_bit_cast ----

const most_bytes = 4096;

/// The bytes of an object, and which of their bits it gives a value.
const Bits = struct {
    big: bool,
    bytes: [most_bytes]u8 = @splat(0),
    known: [most_bytes]u8 = @splat(0),

    const Spot = struct { byte: usize, mask: u8 };

    /// Bit `k`, the lowest is 0, of a number of `bits` bits at `start`.
    fn spot(b: *const Bits, start: u64, bits: u32, k: u32) Spot {
        const i: u64 = if (b.big) start + bits - 1 - k else start + k;
        const n: u3 = @intCast(i % 8);
        return .{ .byte = @intCast(i / 8), .mask = if (b.big) @as(u8, 0x80) >> n else @as(u8, 1) << n };
    }
    fn put(b: *Bits, start: u64, bits: u32, x: u128) void {
        for (0..bits) |j| {
            const k: u32 = @intCast(j);
            const s = b.spot(start, bits, k);
            b.known[s.byte] |= s.mask;
            if ((x >> @intCast(k)) & 1 != 0) b.bytes[s.byte] |= s.mask;
        }
    }
    /// Null: some of them have no value.
    fn get(b: *const Bits, start: u64, bits: u32) ?u128 {
        var x: u128 = 0;
        for (0..bits) |j| {
            const k: u32 = @intCast(j);
            const s = b.spot(start, bits, k);
            if (b.known[s.byte] & s.mask == 0) return null;
            if (b.bytes[s.byte] & s.mask != 0) x |= @as(u128, 1) << @intCast(k);
        }
        return x;
    }

    fn write(b: *Bits, r: *Runner, i: u32, ty: Type, start: u64, bits: u32, v: Value) Error!void {
        const t = &r.p.u.types;
        switch (v) {
            .nothing => {},
            .int => |x| {
                if (bits > 128) return r.fail(i, "a number of this size in a bit cast is not supported yet");
                b.put(start, bits, @bitCast(x));
            },
            .real => |x| {
                const n = try realBits(b, r, i, ty);
                b.put(start, n, switch (n) {
                    16 => @as(u16, @bitCast(@as(f16, @floatCast(x)))),
                    32 => @as(u32, @bitCast(@as(f32, @floatCast(x)))),
                    64 => @as(u64, @bitCast(@as(f64, @floatCast(x)))),
                    80 => @as(u80, @bitCast(@as(f80, @floatCast(x)))),
                    else => if (t.kind(ty) == .ldouble and t.target.twoDoubles()) twin.bitsOf(x, b.big) else @bitCast(x),
                });
            },
            // The bits of a nullptr_t have no values.
            .address => if (t.kind(ty) != .nullptr) return r.fail(i, "a pointer has no bits in a constant"),
        }
    }
    /// Null: it has no value, which only a byte may have.
    fn read(b: *const Bits, r: *Runner, i: u32, ty_: Type, start: u64, bits: u32) Error!?Value {
        const t = &r.p.u.types;
        const ty = t.unatomic(ty_);
        const empty = "a bit cast in a constant reads what has no value";
        if (t.kind(ty) == .nullptr) return .{ .address = .{} };
        if (t.isFloat(ty)) {
            const n = try realBits(b, r, i, ty);
            const x = b.get(start, n) orelse return r.fail(i, empty);
            return .{ .real = switch (n) {
                16 => @as(f16, @bitCast(@as(u16, @truncate(x)))),
                32 => @as(f32, @bitCast(@as(u32, @truncate(x)))),
                64 => @as(f64, @bitCast(@as(u64, @truncate(x)))),
                80 => @as(f80, @bitCast(@as(u80, @truncate(x)))),
                else => if (t.kind(ty) == .ldouble and t.target.twoDoubles()) twin.valueOf(x, b.big) else @bitCast(x),
            } };
        }
        if (!t.isInteger(ty) and t.kind(ty) != .enum_) return r.fail(i, "a pointer has no bits in a constant");
        if (bits > 128) return r.fail(i, "a number of this size in a bit cast is not supported yet");
        const own = check.valueType(r.p, ty);
        const x = b.get(start, bits) orelse return if (t.kind(own) == .uchar) null else r.fail(i, empty);
        if (t.kind(own) == .bool and x > 1) return r.fail(i, "a bool in a bit cast is neither true nor false");
        const over: u32 = 128 - bits;
        if (over == 0 or !t.isSigned(own)) return .{ .int = @bitCast(x) };
        const n: u7 = @intCast(over);
        return .{ .int = @as(i128, @bitCast(x << n)) >> n };
    }
    fn realBits(b: *const Bits, r: *Runner, i: u32, ty: Type) Error!u32 {
        const u = r.p.u;
        const n: u32 = switch (u.types.kind(ty)) {
            .fp16, .float16 => 16,
            .float => 32,
            .double => 8 * u.target.doubleSize(),
            .ldouble => u.target.longDoubleBits(),
            else => 128,
        };
        if (n == 80 and b.big) return r.fail(i, "a long double in a bit cast in a constant is not supported yet");
        return n;
    }
};

/// `dest`: where the result goes when it is an object.
pub fn bitCast(r: *Runner, i: u32, t: *const Tree, dest: ?Address) Error!Value {
    const p = r.p;
    const u = p.u;
    const from = u.tree(t.a).*;
    var v = try r.eval(t.a);
    if (!wide.isObject(&u.types, from.ty) and from.category != .prvalue) v = try r.load(t.a, v, from.ty);
    return sameBits(r, i, v, from.ty, t.ty, dest);
}
/// The value `v` of type `from`, or the object at `v`, read as a `to_`.
pub fn sameBits(r: *Runner, i: u32, v: Value, from: Type, to_: Type, dest: ?Address) Error!Value {
    const p = r.p;
    const u = p.u;
    const where = u.tree(i).loc;
    if ((try layout.sizeOf(u, to_, where)).size > most_bytes) return r.fail(i, "a bit cast of so large an object in a constant is not supported yet");
    var b: Bits = .{ .big = u.target.isBig() };
    if (wide.isObject(&u.types, from)) {
        if (v != .address) return r.fail(i, not_constant);
        const cells = try r.cellsOf(i, v.address, false);
        const mark = p.cells.len;
        defer p.cells.len = mark;
        try r.shape(where, from, 0, false);
        for (mark..p.cells.len) |k| {
            const c = p.cells.items[k];
            if (c.shared) return r.fail(i, "a bit cast of a union is no constant");
            var a = v.address.plus(c.at / 8);
            a.bit = @intCast(c.at % 8);
            const x = try r.find(i, cells, a, c.ty);
            if (x.set) try b.write(r, i, c.ty, c.at, c.bits, x.value);
        }
    } else try b.write(r, i, from, 0, @intCast((try layout.sizeOf(u, from, where)).size * 8), v);
    const to = dest orelse return try b.read(r, i, to_, 0, @intCast((try layout.sizeOf(u, to_, where)).size * 8)) orelse r.fail(i, "a bit cast in a constant reads what has no value");
    const cells = try r.cellsOf(i, to, true);
    const mark = p.cells.len;
    defer p.cells.len = mark;
    try r.shape(where, to_, 0, false);
    for (mark..p.cells.len) |k| {
        const c = p.cells.items[k];
        if (c.shared) return r.fail(i, "a bit cast to a union is no constant");
        var a = to.plus(c.at / 8);
        a.bit = @intCast(c.at % 8);
        const x = try r.find(i, cells, a, c.ty);
        const y = try b.read(r, i, c.ty, c.at, c.bits);
        x.set = y != null;
        x.value = y orelse .nothing;
    }
    return .nothing;
}
