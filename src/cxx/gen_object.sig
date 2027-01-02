//! @zpm/cxx: objects of classes and arrays as IR: how they are made, copied and destroyed, new and
//! delete, and the functions nobody wrote (copying ones, destructors, initializers of static
//! variables). constant.sig does the same for constants; the two follow each other.
//!
//! What an exception has to destroy of an object that is not complete is told to gen_unwind.sig.

const std = @import("std");
const opt = @import("opt");
const base = @import("base.sig");
const lex = @import("lex.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const lambdas = @import("lambda.sig");
const lookup = @import("lookup.sig");
const site_ = @import("site.sig");
const dealloc = @import("dealloc.sig");
const classes = @import("class.sig");
const traits = @import("traits.sig");
const check = @import("check.sig");
const mangle = @import("mangle.sig");
const module = @import("module.sig");
const lower = @import("lower.sig");
const gen_expr = @import("gen_expr.sig");
const ubsan = @import("ubsan.sig");
const gen_virtual = @import("gen_virtual.sig");
const ms_gen = @import("ms_gen.sig");
const ms_member = @import("ms_member.sig");
const gen_unwind = @import("gen_unwind.sig");
const gen_stmt = @import("gen_stmt.sig");
const gen_arc = @import("gen_arc.sig");
const gen_block = @import("gen_block.sig");
const objc = @import("objc.sig");
const gen_coroutine = @import("gen_coroutine.sig");
const layout = @import("layout.sig");
const variadic = @import("variadic.sig");
const atomics = @import("atomics.sig");
const more = @import("target_more.sig");
const recipes = @import("recipes.sig");
const number_table = @import("number_table.sig");
const sve = @import("sve.sig");

const ir = opt.ir;
const cabi = opt.cabi;
const V = ir.V;
const B = ir.B;
const none = base.none;
const Type = types.Type;
const Tree = unit.Tree;
const Kind = lex.Kind;
const Lower = lower.Lower;
const Error = lower.Error;
const Ref = lower.Ref;
const LVal = lower.LVal;
const Value = lower.Value;
const Arg = lower.Arg;
const Global = module.Global;
const at = lower.at;
const i32_rep = lower.i32_rep;

// ---- temporaries ----

/// Memory for an object that an expression makes.
pub const Room = struct {
    ref: Ref,
    slot: u32 = none,
    ty: Type,
    extended: bool = false,
    /// Of a static variable: the `n`th one.
    n: u32 = none,
};

/// Room for the object of tree `i`. `made` has to follow when it is there.
pub fn room(l: *Lower, i: u32, ty: Type) Error!Room {
    const k = l.extended.find(i);
    if (k != null and l.extended.static != none) {
        const g = try l.m.temporaryOf(l.extended.static, k.?, ty.bare());
        return .{ .ref = try l.global(g), .ty = ty, .n = k.? };
    }
    const z = try l.measure(ty);
    const slot = try l.marked(try l.newSlot(z.size, @max(8, z.alignment)), ty);
    return .{ .ref = try l.slotRef(slot), .slot = slot, .ty = ty, .extended = k != null };
}
pub fn made(l: *Lower, r: Room) Error!void {
    if (r.slot != none) return l.later(r.slot, r.ty, r.extended);
    if (lower.hasDestructor(l.u, r.ty)) try atExit(l, l.extended.static, r.n + 1, r.ty, r.ref);
}

/// Finds the temporaries in the initializer `e` that live as long as what it initializes.
/// `bound`: a reference is bound to `e` itself.
pub fn extend(l: *Lower, e: u32, bound: bool) Error!void {
    const u = l.u;
    if (e == none) return;
    const x = u.tree(e).*;
    switch (x.op) {
        .paren => return extend(l, x.a, bound),
        .materialize => {
            if (!bound) return;
            try keep(l, e);
            return extend(l, x.a, false);
        },
        .cast => {
            if (bound and x.category != .prvalue) return extend(l, x.a, true);
            if (!bound and l.isObject(x.ty)) return extend(l, x.a, false);
        },
        .member => if (bound and !x.flags.arrow and u.decl(x.b).kind == .field and !u.types.isRef(u.decl(x.b).ty)) return extend(l, x.a, true),
        .binary => if (x.sub == @backingInt(Kind.comma)) return extend(l, x.b, bound),
        .conditional => {
            try extend(l, x.b, bound);
            return extend(l, x.c, bound);
        },
        .construct => {
            if (bound and x.category == .prvalue) try keep(l, e);
            if (x.a != none) return;
            const class = u.classType(x.ty) orelse return;
            const c = u.classOf(class).*;
            for (u.list(x.b), 0..) |v, k| {
                if (v == none) continue;
                const ref = k >= c.nbases and u.types.isRef(u.decl(u.fieldsOf(class)[k - c.nbases]).ty);
                try extend(l, v, ref);
            }
        },
        .braced => {
            if (u.types.kind(x.ty) == .record) {
                // The array behind a std::initializer_list.
                if (bound) return;
                try keep(l, e);
            }
            for (u.list(x.b)) |v| try extend(l, v, false);
        },
        .bytes => {},
        else => if (bound and x.category == .prvalue and l.isObject(x.ty)) try keep(l, e),
    }
}
fn keep(l: *Lower, e: u32) Error!void {
    const x = &l.extended;
    if (x.find(e) != null) return;
    if (x.len == x.items.len) return l.no(e, "too many temporary objects live as long as this variable");
    x.items[x.len] = e;
    x.len += 1;
}

// ---- making ----

/// Gives what is at `p` its first value.
pub fn initialize(l: *Lower, e: u32, p: LVal) Error!void {
    if (e == none) return;
    if (l.u.types.isRef(p.ty)) return l.store(l.ptr, p.ref, try ubsan.bound(l, e), false);
    if (l.isObject(p.ty)) return l.make(e, p.ref, p.ty.bare());
    if (objc.ownership(l.u, p.ty)) |o| return gen_arc.initialize(l, e, p, o);
    // A constant may have its first value.
    var to = p;
    // Nobody else knows it yet: also an atomic object is only written.
    to.ty = l.u.types.unatomic(p.ty).bare();
    if (l.u.types.kind(to.ty) == .void) return l.discard(e);
    if (sve.of(&l.u.types, to.ty)) |s| return sve.make(l, s, e, to.ref);
    _ = try l.set(to, try l.expr(e));
}

/// Makes the object of tree `e` at `to`.
pub fn make(l: *Lower, e: u32, to: Ref, ty: Type) Error!void {
    return makeAs(l, e, to, ty, .complete);
}
/// `v`: .base for a base in another object.
fn makeAs(l: *Lower, e: u32, to: Ref, ty: Type, v: mangle.Variant) Error!void {
    const u = l.u;
    const x = u.tree(e).*;
    if (x.loc != 0) l.loc = x.loc;
    if (x.flags.dependent) return l.no(e, "this depends on a template parameter");
    switch (x.op) {
        .paren => return makeAs(l, x.a, to, ty, v),
        .default_arg => return makeAs(l, u.decl(x.a).init, to, ty, v),
        .conditional => {
            const yes = try l.newBlock();
            const other = try l.newBlock();
            const end = try l.newBlock();
            try l.cond(x.a, yes, other);
            l.full.conditional += 1;
            for ([_]u32{ x.b, x.c }, [_]B{ yes, other }) |k, b| {
                l.cur = b;
                if (u.tree(k).op == .throw) try l.discard(k) else try makeAs(l, k, to, ty, v);
                try l.enter(end);
            }
            l.full.conditional -= 1;
            return;
        },
        else => {},
    }
    if (u.types.kind(ty) == .atomic) {
        // Bytes behind the value are compared with it.
        const size = try l.sizeOf(ty);
        const of = u.types.unatomic(ty).bare();
        if (size != try l.sizeOf(of)) try l.clear(try l.objectAt(of, to), size);
        return makeAs(l, e, to, of, v);
    }
    if (u.types.kind(ty) == .array) return makeArray(l, e, &x, to, ty);
    switch (x.op) {
        .binary => {
            if (x.sub != @backingInt(Kind.comma)) return l.no(e, "an object made this way is not supported yet");
            try l.discard(x.a);
            return makeAs(l, x.b, to, ty, v);
        },
        .call => _ = try gen_expr.call(l, e, &x, to),
        .va_arg => {
            const from = try variadic.next(l, e, &x);
            return l.copy(try l.objectAt(ty, to), try l.objectAt(ty, from.at), try l.sizeOf(ty));
        },
        .cast => {
            const from = u.tree(x.a).*;
            if (x.sub == @backingInt(unit.CastKind.bit)) {
                const r = if (l.isObject(from.ty) or from.category != .prvalue) (try l.place(x.a)).ref else try l.inMemory(from.ty, try l.expr(x.a));
                return l.copy(try l.objectAt(ty, to), try l.objectAt(from.ty, r), try l.sizeOf(ty));
            }
            if (from.category != .prvalue and u.types.kind(from.ty) == .atomic and u.types.unatomic(from.ty).sameBare(ty)) {
                _ = try atomics.read(l, (try l.place(x.a)).ref, from.ty, to);
                return;
            }
            if (from.category != .prvalue or !u.types.unatomic(from.ty).sameBare(ty)) return l.no(e, "this cast is not supported yet");
            return makeAs(l, x.a, to, ty, v);
        },
        .co_await => return makeAs(l, try gen_coroutine.wait(l, &x), to, ty, v),
        .statement_expr => {
            const w = try gen_stmt.enter(l, e, &x);
            try makeAs(l, x.a, to, ty, v);
            try gen_stmt.exit(l, &w);
        },
        .lambda => {
            const mark = l.m.cleanups.len;
            for (u.list(x.b), 0..) |k, i| {
                const p = try l.field(to, u.fieldsOf(x.a)[i]);
                try l.initialize(k, p);
                try gen_unwind.keepPlace(l, p.ref, p.ty, .complete, 0);
            }
            gen_unwind.finish(l, mark);
        },
        .braced => return makeList(l, e, &x, to, ty),
        .construct => {
            if (x.a == none) return makeAggregate(l, e, &x, to, ty);
            if (v == .complete) if (try gen_expr.immediate(l, e, x.a, to)) |_| return;
            if (x.flags.alt) try clear(l, to, ty, v == .base);
            return construct(l, x.a, to, x.b, v);
        },
        .throw => try l.discard(e),
        else => return l.no(e, "an object made this way is not supported yet"),
    }
}

/// Calls constructor `f` for the object at `to`.
fn construct(l: *Lower, f: u32, to: Ref, list: u32, v: mangle.Variant) Error!void {
    const u = l.u;
    const x = u.funcOf(f).*;
    if (x.synthesized and x.trivial and u.decl(f).a == none) {
        // Copies bytes, or does nothing.
        if (!classes.isCopyLike(u, f)) return;
        const from = try gen_expr.addressed(l, u.list(list)[0]);
        return copyObject(l, to, from, u.decl(u.memberOf(f).?).ty, v == .base);
    }
    const mark = l.m.work.pos;
    defer l.m.work.pos = mark;
    const backs = l.nbacks;
    const args = try gen_expr.arguments(l, u.decl(f).ty, list, 0, true);
    try l.callMember(f, v, try l.addr(to), args);
    if (l.nbacks != backs) try gen_arc.writeBack(l, backs);
}
/// Whether making an object this way does nothing at all.
fn isNothing(l: *const Lower, e: u32) bool {
    const u = l.u;
    const x = u.tree(e);
    if (x.op != .construct or x.a == none or x.flags.alt) return false;
    const f = u.funcOf(x.a);
    return f.synthesized and f.trivial and u.decl(x.a).a == none and !classes.isCopyLike(u, x.a);
}

/// The type of the elements behind all dimensions, and how many there are.
fn elements(l: *const Lower, ty: Type) struct { of: Type, n: u64 } {
    const t = &l.u.types;
    var n: u64 = 1;
    var of = ty;
    while (t.kind(of) == .array) {
        n *|= t.arrayLen(of);
        of = t.node(of).a;
    }
    return .{ .of = of, .n = n };
}

/// The elements of an array while they are made: an exception destroys those that are there.
const Made = struct {
    slot: u32 = none,
    mark: u32,

    fn start(l: *Lower, to: Ref, of: Type) Error!Made {
        const mark = l.m.cleanups.len;
        if (!gen_unwind.on(l) or l.unwinding or !lower.needsDestroying(l.u, of)) return .{ .mark = mark };
        const x: Made = .{ .slot = try l.newSlot(8, 8), .mark = mark };
        const first = try l.addr(to);
        try l.store(l.ptr, try l.slotRef(x.slot), first, false);
        try gen_unwind.keepRange(l, first, x.slot, elements(l, of).of);
        return x;
    }
    /// They are there up to `r`.
    fn upTo(x: *const Made, l: *Lower, r: Ref) Error!void {
        if (x.slot != none) try l.store(l.ptr, try l.slotRef(x.slot), try l.addr(r), false);
    }
    fn end(x: *const Made, l: *Lower) void {
        gen_unwind.finish(l, x.mark);
    }
};

/// Goes over the elements from `first` to before `last`, or backwards.
const Loop = struct {
    slot: u32,
    head: B,
    end: B,
    size: i64,
    back: bool,
    old: lower.Full,
    /// The element.
    p: V,
};
/// `owns`: the type of the elements, when an exception has to destroy those from `first` up to the
/// one at hand.
fn begin(l: *Lower, first: V, last: V, size: u64, back: bool, owns: ?Type) Error!Loop {
    const slot = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(slot), if (back) last else first, false);
    const head = try l.newBlock();
    const body = try l.newBlock();
    const end = try l.newBlock();
    try l.enter(head);
    const p = try l.load(l.ptr, try l.slotRef(slot), false);
    try l.branch(try l.cmp(.ne, l.ptr, p, if (back) first else last), body, end, 0);
    l.cur = body;
    var x: Loop = .{ .slot = slot, .head = head, .end = end, .size = @intCast(size), .back = back, .old = undefined, .p = p };
    if (back) {
        x.p = try l.binc(.add, l.ptr, p, -x.size);
        try l.store(l.ptr, try l.slotRef(slot), x.p, false);
    }
    // Temporaries are over before the next element.
    x.old = l.beginFull();
    if (owns) |of| try gen_unwind.keepRange(l, first, slot, of);
    return x;
}
fn finish(l: *Lower, x: *const Loop) Error!void {
    try l.endFull(x.old);
    if (!x.back) try l.store(l.ptr, try l.slotRef(x.slot), try l.binc(.add, l.ptr, x.p, x.size), false);
    try l.enter(x.head);
    l.cur = x.end;
}

/// Makes `n` objects of type `ty` from the same tree.
fn repeat(l: *Lower, e: u32, to: Ref, ty: Type, n: u64) Error!void {
    if (n == 0 or isNothing(l, e)) return;
    const size = try l.sizeOf(ty);
    if (n <= 4) {
        const done = try Made.start(l, to, ty);
        for (0..@intCast(n)) |k| {
            const old = l.beginFull();
            try l.initialize(e, .{ .ref = at(to, @intCast(k * size)), .ty = ty });
            try l.endFull(old);
            try done.upTo(l, at(to, @intCast((k + 1) * size)));
        }
        return done.end(l);
    }
    const first = try l.addr(to);
    const x = try begin(l, first, try l.binc(.add, l.ptr, first, @intCast(n * size)), size, false, elements(l, ty).of);
    try l.initialize(e, .{ .ref = .{ .p = x.p }, .ty = ty });
    try finish(l, &x);
}

/// Elements of which some have the same tree, `[2 ... 9] = f()` of GNU C: it is evaluated for the first of
/// them, and the others are copies of that.
fn makeShared(l: *Lower, e: u32, xs: []const u32, to: Ref, of: Type, size: u64) Error!void {
    const u = l.u;
    const y = elements(l, of).of;
    if (lower.needsDestroying(u, y) or (!u.options.c and !u.types.isPlain(y))) return l.no(e, "a range of elements with a value that is computed is not supported for objects of this type");
    var i: usize = 0;
    while (i < xs.len) {
        const from = std.mem.indexOfScalar(u32, xs[0..i], xs[i]) orelse i;
        var n: usize = 1;
        while (i + n < xs.len and xs[i + n] == xs[i]) n += 1;
        const end = i + n;
        if (from == i) {
            try l.initialize(xs[i], .{ .ref = at(to, @intCast(i * size)), .ty = of });
            i += 1;
        }
        const first = at(to, @intCast(from * size));
        if (end - i <= 4) {
            while (i < end) : (i += 1) try l.copy(at(to, @intCast(i * size)), first, size);
            continue;
        }
        const rest = try l.addr(at(to, @intCast(i * size)));
        const x = try begin(l, rest, try l.binc(.add, l.ptr, rest, @intCast((end - i) * size)), size, false, null);
        try l.copy(.{ .p = x.p, .loose = to.loose }, first, size);
        try finish(l, &x);
        i = end;
    }
}

fn makeArray(l: *Lower, e: u32, x: *const Tree, to: Ref, ty: Type) Error!void {
    const u = l.u;
    const of = u.types.node(ty).a;
    const size = try l.sizeOf(of);
    const len = u.types.arrayLen(ty);
    switch (x.op) {
        .string => {
            const n = @min(len * size, x.b + size);
            const from = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.string(e) });
            const loose = l.placed(to, @intCast(size));
            try l.copy(loose, l.placed(.{ .p = from }, @intCast(size)), n);
            return l.clear(at(loose, @intCast(n)), len * size - n);
        },
        .bytes => {
            const whole = len * size;
            const own = try l.sizeOf(number_table.elementOf(u, ty));
            const given = @min(whole, x.b);
            const loose = l.placed(to, @intCast(own));
            if (given != 0) {
                const from = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.numbers(e, given) });
                try l.copy(loose, l.placed(.{ .p = from }, @intCast(own)), given);
            }
            if (given == whole) return;
            const behind = at(loose, @intCast(given));
            return if (x.c == none) l.clear(behind, whole - given) else repeat(l, x.c, behind, of, (whole - given) / size);
        },
        .braced => {
            const xs = u.list(x.b);
            const done = try Made.start(l, to, of);
            defer done.end(l);
            if (x.sub == 1) {
                try makeShared(l, e, xs, to, of, size);
            } else for (xs, 0..) |k, i| {
                try l.initialize(k, .{ .ref = at(to, @intCast(i * size)), .ty = of });
                try done.upTo(l, at(to, @intCast((i + 1) * size)));
            }
            if (xs.len >= len) return;
            const rest = at(to, @intCast(xs.len * size));
            if (x.c == none) return clear(l, rest, try u.types.array(of, len - xs.len), false);
            // Of an array of arrays it makes the innermost elements, or one row.
            if (l.isObject(of) and u.types.kind(of) == .array and u.tree(x.c).op == .construct) {
                const y = elements(l, of);
                return repeat(l, x.c, rest, y.of, (len - xs.len) * y.n);
            }
            return repeat(l, x.c, rest, of, len - xs.len);
        },
        .construct => {
            const y = elements(l, ty);
            if (u.classType(y.of) == null) return l.no(e, "an array made this way is not supported yet");
            return repeat(l, e, to, y.of, y.n);
        },
        else => {
            if (x.category == .prvalue) return l.no(e, "an array made this way is not supported yet");
            // A copy: what a lambda or a structured binding keeps.
            const from = (try l.place(e)).ref;
            return copyPart(l, false, x.category == .xvalue, .{ .ref = to, .ty = ty }, .{ .ref = from, .ty = ty }, .complete);
        },
    }
}

/// A std::initializer_list: a pointer to an array, and its length or its end.
fn makeList(l: *Lower, e: u32, x: *const Tree, to: Ref, ty: Type) Error!void {
    const u = l.u;
    const class = u.classType(ty) orelse return l.no(e, "an object made this way is not supported yet");
    const of = (traits.initializerListOf(l.p, class) orelse return l.no(e, "an object made this way is not supported yet")).bare();
    const xs = u.list(x.b);
    const r = try room(l, e, try u.types.array(of, xs.len));
    const size = try l.sizeOf(of);
    const done = try Made.start(l, r.ref, of);
    for (xs, 0..) |k, i| {
        try l.initialize(k, .{ .ref = at(r.ref, @intCast(i * size)), .ty = of });
        try done.upTo(l, at(r.ref, @intCast((i + 1) * size)));
    }
    done.end(l);
    if (xs.len != 0) try made(l, r);
    const fs = u.fieldsOf(class);
    if (fs.len != 2 or u.types.kind(u.decl(fs[0]).ty) != .pointer) return l.no(e, "std::initializer_list has other members than known here");
    const first = try l.addr(r.ref);
    try l.store(l.ptr, (try l.field(to, fs[0])).ref, first, false);
    const last = if (u.types.kind(u.decl(fs[1]).ty) == .pointer) try l.binc(.add, l.ptr, first, @intCast(xs.len * size)) else try l.con(l.ptr, @intCast(xs.len));
    try l.store(l.ptr, (try l.field(to, fs[1])).ref, last, false);
}

fn makeAggregate(l: *Lower, e: u32, x: *const Tree, to: Ref, ty: Type) Error!void {
    const u = l.u;
    const class = u.classType(ty) orelse return l.no(e, "an object made this way is not supported yet");
    _ = try l.measure(ty);
    const c = u.classOf(class).*;
    const xs = u.list(x.b);
    const mark = l.m.cleanups.len;
    for (0..c.nbases) |k| {
        const b = u.basesOf(class)[k];
        if (b.virtual or c.nvbases != 0) return error.Unsupported;
        if (xs[k] == none) continue;
        try makeAs(l, xs[k], at(to, @intCast(b.offset)), b.ty.bare(), .base);
        try gen_unwind.keepPlace(l, at(to, @intCast(b.offset)), b.ty, .base, 0);
    }
    if (c.key == .@"union") {
        for (0..c.nfields) |k| if (xs[c.nbases + k] != none) return l.initialize(xs[c.nbases + k], try l.field(to, u.fieldsOf(class)[k]));
        for (0..c.nfields) |k| {
            const d = u.fieldsOf(class)[k];
            if (!u.decl(d).init_tokens.empty()) return memberDefault(l, e, d, to);
        }
        return clear(l, to, ty, false);
    }
    for (0..c.nfields) |k| {
        const d = u.fieldsOf(class)[k];
        if (!lower.isMember(u, d)) continue;
        const v = xs[c.nbases + k];
        if (v != none) {
            try l.initialize(v, try l.field(to, d));
        } else if (!u.decl(d).init_tokens.empty()) {
            try memberDefault(l, e, d, to);
        } else {
            try clearPlace(l, try l.field(to, d));
            continue;
        }
        if (k + 1 < c.nfields) try gen_unwind.keepPlace(l, (try l.field(to, d)).ref, u.decl(d).ty, .complete, 0);
    }
    gen_unwind.finish(l, mark);
}

/// `int a = 3;` in the class of the object at `to`.
fn memberDefault(l: *Lower, e: u32, d: u32, to: Ref) Error!void {
    const v = try check.fieldDefault(l.p, d, site_.ofList(l.u.tree(e)));
    // `this` is the object here.
    const saved = l.this_slot;
    defer l.this_slot = saved;
    l.this_slot = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(l.this_slot), try l.addr(to), false);
    return l.initialize(v, try l.field(to, d));
}

// ---- zero ----

fn clearPlace(l: *Lower, p: LVal) Error!void {
    // A flexible array member: nothing of it is in the object.
    if (l.u.types.kind(p.ty) == .array and l.u.types.node(p.ty).flags.unknown) return;
    if (p.bits == null) return clear(l, p.ref, p.ty, false);
    var to = p;
    to.ty = p.ty.bare();
    const rep = l.repOf(to.ty);
    if (rep != .int) return error.Unsupported;
    _ = try l.set(to, .{ .v = try l.con(rep.int.ty, 0) });
}
/// Makes everything zero. `part`: of a base, whose padding may be somebody else's.
fn clear(l: *Lower, to: Ref, ty: Type, part: bool) Error!void {
    try l.clear(try l.objectAt(ty, to), try extent(l, ty, part));
    if (hasMemberPointer(l, ty)) try markNull(l, to, ty);
}
/// How many bytes of an object say something.
fn extent(l: *Lower, ty: Type, part: bool) Error!u64 {
    const z = try l.measure(ty);
    const class = l.u.classType(ty) orelse return z.size;
    const c = l.u.classOf(class);
    if (c.empty) return 0;
    if (part) return if (c.nvbases != 0) c.nv_size else c.data_size;
    return z.size;
}
/// Null of a pointer to a data member is -1.
fn hasMemberPointer(l: *const Lower, ty: Type) bool {
    const u = l.u;
    const t = u.types.cvOf(ty);
    if (u.types.kind(t) == .member_ptr) return if (u.target.msvc()) ms_member.hasOddNull(u, t) else l.repOf(t) != .mem;
    const class = u.classType(t) orelse return false;
    for (u.basesOf(class)) |b| if (hasMemberPointer(l, b.ty)) return true;
    for (u.fieldsOf(class)) |d| if (hasMemberPointer(l, u.decl(d).ty)) return true;
    return false;
}
fn markNull(l: *Lower, to: Ref, ty: Type) Error!void {
    const u = l.u;
    if (!hasMemberPointer(l, ty)) return;
    switch (u.types.kind(ty)) {
        .member_ptr => if (u.target.msvc()) try ms_member.storeNull(l, to, ty) else try l.store(l.ptr, to, try l.con(l.ptr, -1), false),
        .array => {
            const of = u.types.node(ty).a;
            const size = try l.sizeOf(of);
            for (0..@intCast(u.types.arrayLen(ty))) |k| try markNull(l, at(to, @intCast(k * size)), of);
        },
        .record => {
            const class = u.classType(ty).?;
            if (u.classOf(class).nvbases != 0) return l.fail("a class with virtual bases and pointers to members cannot be zeroed yet");
            for (u.basesOf(class)) |b| try markNull(l, at(to, @intCast(b.offset)), b.ty);
            for (u.fieldsOf(class)) |d| {
                if (hasMemberPointer(l, u.decl(d).ty)) try markNull(l, (try l.field(to, d)).ref, u.decl(d).ty);
                // Of a union the first member.
                if (u.classOf(class).key == .@"union") break;
            }
        },
        else => {},
    }
}

// ---- copying ----

/// Copies the bytes of a class. `part`: the object may be a base, with others in its padding.
pub fn copyObject(l: *Lower, to: Ref, from: Ref, ty: Type, part: bool) Error!void {
    const size = try extent(l, ty, part);
    if (try recipes.copy(l, ty, to, from, size)) return;
    return l.copy(try l.objectAt(ty, to), try l.objectAt(ty, from), size);
}

/// The rest of a function that copies or moves an object, or gives a lambda as a pointer.
pub fn copier(l: *Lower, d: u32, v: mangle.Variant) Error!void {
    const u = l.u;
    const x = u.funcOf(d).*;
    if (x.role == .conversion) return l.returnValue(.{ .v = try l.addr(try l.global(try l.m.invokerOf(u.decl(d).a, lambdas.wayOf(u, d).?))) });
    if (!classes.isCopyLike(u, d)) return l.fail("this function made by the compiler is not supported yet");
    const class = u.memberOf(d).?;
    const ty = u.decl(class).ty;
    _ = try l.measure(ty);
    const c = u.classOf(class).*;
    const param = u.paramsOf(d)[0];
    const moves = u.types.kind(u.decl(param).ty) == .rref;
    const assigns = x.role != .constructor;
    const from = try l.localRef(param) orelse return error.Unsupported;
    const to: Ref = .{ .p = try l.this() };
    if (x.trivial or c.key == .@"union") {
        try copyObject(l, to, from, ty, true);
    } else {
        // Virtual bases: a copy has them once; an assignment assigns those of the class itself.
        var whole: ms_gen.Virtuals = if (assigns) .{} else try .begin(l, class, false);
        if (!assigns and v != .base and c.nvbases != 0) {
            const mark = u.stack.len;
            defer u.stack.len = mark;
            try layout.makeOrder(u, class, mark);
            const end = u.stack.len;
            for (mark..end) |k| {
                const b = u.stack.items[k];
                const off = layout.virtualBase(u, class, b).?;
                const bt = u.decl(b).ty;
                const part = try gen_virtual.partOf(l, class, b, off);
                l.part = part;
                try copyPart(l, false, moves, .{ .ref = at(to, @intCast(off)), .ty = bt }, .{ .ref = try gen_virtual.virtualBase(l, from, class, b), .ty = bt }, .base);
                try gen_unwind.keepPlace(l, at(to, @intCast(off)), bt, .base, part);
            }
        }
        try whole.end(l);
        for (0..c.nbases) |k| {
            const b = u.basesOf(class)[k];
            if (b.virtual) {
                if (assigns) try copyPart(l, true, moves, .{ .ref = try gen_virtual.virtualBase(l, to, class, b.class), .ty = b.ty }, .{ .ref = try gen_virtual.virtualBase(l, from, class, b.class), .ty = b.ty }, .base);
                continue;
            }
            const part = if (assigns) 0 else try gen_virtual.partOf(l, class, b.class, b.offset);
            l.part = part;
            try copyPart(l, assigns, moves, .{ .ref = at(to, @intCast(b.offset)), .ty = b.ty }, .{ .ref = at(from, @intCast(b.offset)), .ty = b.ty }, .base);
            if (!assigns) try gen_unwind.keepPlace(l, at(to, @intCast(b.offset)), b.ty, .base, part);
        }
        if (!assigns) try gen_virtual.setPointers(l, class, v);
        for (0..c.nfields) |k| {
            const f = u.fieldsOf(class)[k];
            if (!lower.isMember(u, f)) continue;
            const p = try l.field(to, f);
            try copyPart(l, assigns, moves, p, try l.field(from, f), .complete);
            if (!assigns) try gen_unwind.keepPlace(l, p.ref, u.decl(f).ty, .complete, 0);
        }
    }
    if (assigns) return l.returnValue(.{ .v = try l.this() });
}

pub fn copyPart(l: *Lower, assigns: bool, moves: bool, to: LVal, from: LVal, v: mangle.Variant) Error!void {
    const u = l.u;
    const ty = to.ty;
    if (u.types.isRef(ty)) return l.copy(to.ref, from.ref, l.word());
    if (u.types.kind(ty) == .pointer and objc.isManaged(u, ty)) return gen_arc.copy(l, assigns, moves, to, from);
    switch (u.types.kind(ty)) {
        .array => {
            const y = elements(l, ty);
            if (u.classType(y.of) == null and !objc.isManaged(u, y.of)) return l.copy(try l.objectAt(ty, to.ref), try l.objectAt(ty, from.ref), try l.sizeOf(ty));
            const size = try l.sizeOf(y.of);
            const a = try l.addr(to.ref);
            const far = try l.bin(.sub, l.ptr, try l.addr(from.ref), a);
            const x = try begin(l, a, try l.binc(.add, l.ptr, a, @intCast(y.n * size)), size, false, if (assigns) null else y.of);
            try copyPart(l, assigns, moves, .{ .ref = .{ .p = x.p }, .ty = y.of }, .{ .ref = .{ .p = try l.bin(.add, l.ptr, x.p, far) }, .ty = y.of }, .complete);
            return finish(l, &x);
        },
        .record => {
            const class = u.classType(ty).?;
            const m = moves and !ty.is_const;
            const f = try l.m.special(class, if (assigns) (if (m) .move_assignment else .copy_assignment) else if (m) .move_constructor else .copy_constructor, l.loc);
            const x = u.funcOf(f).*;
            if (x.synthesized and x.trivial) return copyObject(l, to.ref, from.ref, u.decl(class).ty, assigns or v == .base);
            const fty = u.decl(f).ty;
            const params = u.types.params_of(fty);
            if (params.len != 1 or !u.types.isRef(params[0])) return l.fail("a member whose copying takes a value or more arguments is not supported here yet");
            const arg: Arg = .{ .x = .{ .v = try l.addr(from.ref) }, .t = try l.abiRep(l.ptrRep(), 0) };
            if (!assigns) return l.callMember(f, v, try l.addr(to.ref), &.{arg});
            const o = try l.addr(to.ref);
            const self: Arg = .{ .x = .{ .v = if (u.target.msvc()) try ms_gen.selfFor(l, f, o) else o }, .t = try l.abiRep(l.ptrRep(), 0) };
            const r = try l.resultFor(u.types.node(fty).a, true);
            if (lower.needsDestroying(u, u.types.node(fty).a)) return l.fail("an assignment that returns an object to be destroyed is not supported here yet");
            const g = try l.m.functionOf(f, .plain);
            l.nothrow = try gen_unwind.isQuiet(l, f, fty);
            try l.convention(fty, true);
            _ = try ms_member.call(l, .{ .sym = try l.m.calleeOf(g) }, false, &r, &.{ self, arg }, g.noreturn_, null);
        },
        else => {
            var a = to;
            var b = from;
            a.ty = ty.bare();
            b.ty = from.ty.bare();
            _ = try l.set(a, try l.get(b));
        },
    }
}

// ---- destroying ----

/// Ends the life of the object at `r`.
pub fn destroy(l: *Lower, r: Ref, ty: Type) Error!void {
    if (!lower.needsDestroying(l.u, ty)) return;
    if (l.u.types.kind(ty) != .array) return destroyAs(l, r, ty, .complete);
    const y = elements(l, ty);
    const first = try l.addr(r);
    return destroyRange(l, first, try l.binc(.add, l.ptr, first, @intCast(y.n * try l.sizeOf(y.of))), y.of);
}
pub fn destroyRange(l: *Lower, first: V, last: V, of: Type) Error!void {
    const x = try begin(l, first, last, try l.sizeOf(of), true, of);
    try destroyAs(l, .{ .p = x.p }, of, .complete);
    return finish(l, &x);
}
pub fn destroyAs(l: *Lower, r: Ref, ty: Type, v: mangle.Variant) Error!void {
    if (!lower.needsDestroying(l.u, ty)) return;
    if (objc.isManaged(l.u, ty)) return gen_arc.ended(l, r, ty);
    if (l.u.classOf(l.u.classType(ty).?).block) return gen_block.drop(l, r, l.u.classType(ty).?);
    const f = try l.m.special(l.u.classType(ty).?, .destructor, l.loc);
    return l.callMember(f, v, try l.addr(r), &.{});
}

/// A whole destructor: its body, then the members and bases, the last first.
pub fn destructor(l: *Lower, d: u32, v: mangle.Variant, written: bool) Error!void {
    const body = if (written) l.u.funcOf(d).body else none;
    if (gen_unwind.wholeTry(l.u, body)) |i| {
        const t = try gen_unwind.begin(l, i);
        l.guarded = true;
        try undoParts(l, d, v, l.u.tree(i).a);
        l.guarded = false;
        try gen_unwind.end(l, &t);
    } else try undoParts(l, d, v, body);
    return l.returnValue(if (l.returnsThis(d, v)) .{ .v = try l.this() } else .none);
}
fn undoParts(l: *Lower, d: u32, v: mangle.Variant, body: u32) Error!void {
    const u = l.u;
    const class = u.memberOf(d).?;
    _ = try l.measure(u.decl(class).ty);
    if (v == .complete and u.classOf(class).nvbases != 0) {
        // The object without its virtual bases, then those, the last first.
        const r: Ref = .{ .p = try l.this() };
        const mark = u.stack.len;
        defer u.stack.len = mark;
        try layout.makeOrder(u, class, mark);
        var k = u.stack.len;
        for (mark..k) |i| {
            const b = u.stack.items[i];
            const off = layout.virtualBase(u, class, b).?;
            try gen_unwind.keepPart(l, at(r, @intCast(off)), u.decl(b).ty, .base, try gen_virtual.partOf(l, class, b, off));
        }
        l.part = 0;
        // The handlers of a `try` are for all of it: then the body is here too.
        if (l.guarded) try undoOwn(l, d, v, body) else try l.callMember(d, .base, r.p, &.{});
        while (k > mark) {
            k -= 1;
            const b = u.stack.items[k];
            const off = layout.virtualBase(u, class, b).?;
            l.part = try gen_virtual.partOf(l, class, b, off);
            gen_unwind.forget(l, u.decl(b).ty);
            try destroyAs(l, at(r, @intCast(off)), u.decl(b).ty, .base);
        }
        return;
    }
    return undoOwn(l, d, v, body);
}
/// The body, the members and the bases that are not virtual.
fn undoOwn(l: *Lower, d: u32, v: mangle.Variant, body: u32) Error!void {
    const u = l.u;
    const class = u.memberOf(d).?;
    // The body calls the virtual functions of this class: what was made from it is gone.
    try gen_virtual.setPointers(l, class, v);
    const c = u.classOf(class).*;
    const r: Ref = .{ .p = try l.this() };
    if (c.key != .@"union") {
        for (0..c.nbases) |i| {
            const b = u.basesOf(class)[i];
            if (!b.virtual) try gen_unwind.keepPart(l, at(r, @intCast(b.offset)), b.ty, .base, try gen_virtual.partOf(l, class, b.class, b.offset));
        }
        for (0..c.nfields) |i| {
            const f = u.fieldsOf(class)[i];
            if (lower.isMember(u, f)) try gen_unwind.keepPart(l, (try l.field(r, f)).ref, u.decl(f).ty, .complete, 0);
        }
    }
    if (body != none) {
        l.epilogue = try l.newBlock();
        try l.stmt(body);
        try l.enter(l.epilogue);
        l.epilogue = none;
    }
    if (c.key != .@"union") {
        var k = c.nfields;
        while (k != 0) {
            k -= 1;
            const f = u.fieldsOf(class)[k];
            if (!lower.isMember(u, f) or u.types.isRef(u.decl(f).ty)) continue;
            gen_unwind.forget(l, u.decl(f).ty);
            try destroy(l, (try l.field(r, f)).ref, u.decl(f).ty);
        }
        k = c.nbases;
        while (k != 0) {
            k -= 1;
            const b = u.basesOf(class)[k];
            if (b.virtual) continue;
            l.part = try gen_virtual.partOf(l, class, b.class, b.offset);
            gen_unwind.forget(l, b.ty);
            try destroyAs(l, at(r, @intCast(b.offset)), b.ty, .base);
        }
    }
}

/// The destructor that `delete` finds in the vtable: it also frees the memory, as the class wants it.
pub fn deleting(l: *Lower, d: u32) Error!void {
    const u = l.u;
    const class = u.memberOf(d).?;
    const z = try l.measure(u.decl(class).ty);
    const form = try dealloc.usual(u, class, false, z.alignment, false) orelse return l.fail("no operator delete of this class fits its objects");
    const p = try l.this();
    const bytes = try l.con(l.ptr, @intCast(z.size));
    if (form.destroying) {
        try release(l, form, try ofOperator(l, form.f, p, class), bytes, false, z.alignment);
    } else {
        try gen_unwind.keepMemory(l, form.f, p, bytes, false, z.alignment);
        try l.callMember(d, .complete, p, &.{});
        gen_unwind.finish(l, 0);
        try release(l, form, p, bytes, false, z.alignment);
    }
    return l.returnValue(if (l.returnsThis(d, .deleting)) .{ .v = try l.this() } else .none);
}

/// A constructor up to its end: bases and members, then the body.
pub fn constructor(l: *Lower, d: u32, v: mangle.Variant) Error!void {
    const body = l.u.funcOf(d).body;
    const i = gen_unwind.wholeTry(l.u, body) orelse return makeParts(l, d, v, body);
    const t = try gen_unwind.begin(l, i);
    try makeParts(l, d, v, l.u.tree(i).a);
    return gen_unwind.end(l, &t);
}
fn makeParts(l: *Lower, d: u32, v: mangle.Variant, body: u32) Error!void {
    const u = l.u;
    const class = u.memberOf(d).?;
    _ = try l.measure(u.decl(class).ty);
    const r: Ref = .{ .p = try l.this() };
    const c = u.classOf(class).*;
    const xs = u.list(u.funcOf(d).inits);
    // The vtable pointers follow the bases: those have set them to their own tables.
    var pointed = false;
    var whole: ms_gen.Virtuals = try .begin(l, class, xs.len > 1 and xs[0] == class);
    var k: usize = 0;
    while (k + 1 < xs.len) : (k += 2) {
        const what = xs[k];
        const e = xs[k + 1];
        if (what == class or u.decl(what).kind != .class or layout.virtualBase(u, class, what) == null) try whole.end(l);
        if (what == class) {
            pointed = true;
        } else if (u.decl(what).kind != .class and !pointed) {
            pointed = true;
            try gen_virtual.setPointers(l, class, v);
        }
        if (e == none and u.decl(what).kind == .field and c.key != .@"union" and objc.isManaged(u, u.decl(what).ty)) {
            // An object's variable without a value holds none.
            const p = try l.field(r, what);
            try l.clear(p.ref, try l.sizeOf(p.ty));
            try gen_unwind.keepPlace(l, p.ref, p.ty, .complete, 0);
        }
        if (e == none or isNothing(l, e)) continue;
        const is_virtual = u.decl(what).kind == .class and what != class and layout.virtualBase(u, class, what) != null;
        // Virtual bases are made by the whole object's constructor.
        if (is_virtual and v == .base) continue;
        const old = l.beginFull();
        // What is destroyed again if something behind it throws.
        var place: Ref = r;
        var ty = u.decl(what).ty;
        var how: mangle.Variant = .base;
        l.part = 0;
        if (what == class) {
            // Another constructor of the class does it.
            how = v;
            try makeAs(l, e, r, u.decl(class).ty, if (u.target.msvc()) .plain else v);
        } else if (is_virtual) {
            const off = layout.virtualBase(u, class, what).?;
            l.part = try gen_virtual.partOf(l, class, what, off);
            place = at(r, @intCast(off));
        } else if (u.decl(what).kind == .class) {
            const b = for (u.basesOf(class)) |q| {
                if (q.class == what and !q.virtual) break q;
            } else return l.fail("this base cannot be made here");
            // What is computed for it may ask where the virtual bases are.
            if (c.nvbases != 0 and !pointed and !(u.tree(e).op == .construct and u.list(u.tree(e).b).len == 0)) try gen_virtual.setPointers(l, class, v);
            l.part = try gen_virtual.partOf(l, class, what, b.offset);
            place = at(r, @intCast(b.offset));
            ty = b.ty;
        } else {
            how = .complete;
            const p = try l.field(r, what);
            place = p.ref;
            try l.initialize(e, p);
            // Of an unnamed union: the member of it that was made.
            var value = e;
            while (u.classType(ty)) |own| {
                if (!lower.isUnnamedUnion(u, own) or u.tree(value).op != .construct) break;
                const parts = u.list(u.tree(value).b);
                const fields = u.fieldsOf(own);
                const n = @min(parts.len, fields.len);
                var i: usize = 0;
                while (i < n and parts[i] == none) i += 1;
                if (i == n) break;
                value = parts[i];
                place = (try l.field(place, fields[i])).ref;
                ty = u.decl(fields[i]).ty;
            }
        }
        const part = l.part;
        if (u.decl(what).kind == .class and what != class) try makeAs(l, e, place, ty.bare(), .base);
        try l.endFull(old);
        try gen_unwind.keepPlace(l, place, ty, how, part);
    }
    try whole.end(l);
    if (!pointed) try gen_virtual.setPointers(l, class, v);
    return l.stmt(body);
}

// ---- new and delete ----

/// The function of the library that `new` calls without a declaration.
pub fn newName(l: *const Lower, array: bool) []const u8 {
    if (l.u.target.msvc()) return ms_gen.memoryName(l, .new, array, false);
    // The letter is that of size_t.
    if (l.m.format == .coff and l.ptr == .i64) return if (array) "_Znay" else "_Znwy";
    if (l.u.types.kind(l.u.types.sizeType()) == .ulong) return if (array) "_Znam" else "_Znwm";
    return if (array) "_Znaj" else "_Znwj";
}

/// Whether the class has an operator delete[] that wants to know the size.
fn sizedDelete(l: *Lower, class: u32) Error!bool {
    const z = try l.measure(l.u.decl(class).ty);
    const form = try dealloc.usual(l.u, class, true, z.alignment, false) orelse return false;
    return form.sized;
}
/// Bytes in front of an array from `new[]` that remember how many elements it has.
pub fn cookieSize(l: *Lower, of: Type) Error!u64 {
    const u = l.u;
    const class = u.classType(of) orelse return 0;
    if (!lower.needsDestroying(u, of) and !try sizedDelete(l, class)) return 0;
    const z = try l.measure(of);
    return @max(@as(u64, if (countsFirst(l)) 2 else 1) * l.word(), z.alignment);
}
/// ARM's way, Apple's too: the size of an element and their number are where the memory begins, not
/// the number right before the first element.
fn countsFirst(l: *const Lower) bool {
    return l.abi == .apple_arm64 or l.u.target.eabi();
}
/// Where the number of elements is, from the first element.
fn countPlace(l: *const Lower, cookie: u64) i64 {
    const w: i64 = l.word();
    if (l.u.target.msvc()) return -@as(i64, @intCast(cookie));
    return if (countsFirst(l)) w - @as(i64, @intCast(cookie)) else -w;
}
/// `operator new(size_t, void*)`: gives back its argument.
fn isPlacement(l: *const Lower, f: u32) bool {
    const u = l.u;
    if (u.memberOf(f) != null) return false;
    const ps = u.types.params_of(u.decl(f).ty);
    return ps.len == 2 and u.types.kind(ps[1]) == .pointer and u.types.kind(u.types.pointee(ps[1])) == .void;
}

pub fn new(l: *Lower, i: u32, x: *const Tree) Error!Value {
    const u = l.u;
    const ty = u.types.pointee(x.ty);
    const array = x.c != none;
    const y = elements(l, ty);
    const size = try l.sizeOf(ty);
    var f: u32 = none;
    if (x.b != none) {
        const c = u.tree(u.tree(x.b).a);
        f = if (c.op == .name) c.a else if (c.op == .member) c.b else return l.no(i, "this operator new is not supported yet");
    }
    const placed = f != none and isPlacement(l, f);
    const cookie: u64 = if (array and !placed) try cookieSize(l, y.of) else 0;
    var bytes = try l.con(l.ptr, @intCast(size));
    var n: V = none;
    if (array) {
        n = (try l.expr(x.c)).v;
        bytes = try l.binc(.add, l.ptr, try gen_expr.times(l, n, size), @intCast(cookie));
        // Not more than there can be, nor fewer than there are values.
        const given: u64 = if (hasValues(l, x.a)) u.types.arrayLen(u.tree(x.a).ty) else 0;
        const most = (@as(u64, if (l.ptr == .i64) std.math.maxInt(i64) else std.math.maxInt(i32)) - cookie) / @max(1, size);
        const fits = if (constantOf(l, n)) |k| k >= given and k <= most else placed and given == 0;
        if (!fits) {
            const wrong = try l.cmp(.ugt, l.ptr, try l.binc(.sub, l.ptr, n, @intCast(given)), try l.con(l.ptr, @intCast(most -| given)));
            if (u.target.msvc() or (f != none and !placed and u.types.node(u.decl(f).ty).flags.noexcept)) {
                // This one says that there is no memory, or, of Visual C++, throws.
                bytes = try l.sel(l.ptr, wrong, try l.con(l.ptr, -1), bytes);
            } else {
                const refuse = try l.newBlock();
                const good = try l.newBlock();
                try l.branch(wrong, refuse, good, 1);
                l.cur = refuse;
                try gen_unwind.raise(l, "__cxa_throw_bad_array_new_length", &.{});
                l.cur = good;
            }
        }
    }
    var raw: V = undefined;
    var may_fail = false;
    var extra: V = none;
    if (f == none) {
        raw = (try l.callNamed(newName(l, array), l.ptrRep(), &.{.{ .v = bytes }}, &.{l.ptrRep()})).v;
    } else {
        const c = u.tree(x.b).*;
        const fty = u.decl(f).ty;
        const args = try gen_expr.arguments(l, fty, c.b, 0, false);
        if (placed) {
            // The function does nothing else.
            raw = args[1].x.v;
        } else {
            args[0].x = .{ .v = bytes };
            if (args.len == 2 and args[1].x == .v) extra = args[1].x.v;
            const g = try l.m.functionOf(f, .plain);
            const r = try l.resultOf(u.types.node(fty).a);
            l.nothrow = try gen_unwind.isQuiet(l, f, fty);
            try l.convention(fty, false);
            raw = (try l.call(.{ .sym = try l.m.calleeOf(g) }, u.types.node(fty).flags.variadic, r.rep, r.t, args, g.noreturn_, null)).v;
            may_fail = u.types.node(fty).flags.noexcept;
        }
    }
    const nothing = x.a == none or isNothing(l, x.a);
    if (placed) {
        const given = u.list(u.tree(x.b).b);
        try ubsan.constructed(l, if (given.len > 1) given[1] else none, raw, y.of, constantOf(l, bytes) orelse size);
    }
    if (x.a == none and objc.isManaged(u, y.of)) return l.no(i, "'new' for objects needs a value with ARC: '()'");
    if (nothing and cookie == 0) return .{ .v = raw };
    // If the object cannot be made, the memory goes back.
    const params: []const Type = if (f == none) &.{} else u.types.params_of(u.decl(f).ty);
    const aligned = extra != none and dealloc.isStd(u, params[1], u.known.align_val_t);
    var alignment = (try l.measure(y.of)).alignment;
    if (aligned) {
        if (constantOf(l, extra)) |k| alignment = std.math.cast(u32, k) orelse alignment;
        // Memory from this one goes back to the one that is told the alignment.
        if (u.memberOf(f) == null) alignment = @max(alignment, 2 * more.newAlign(u.target));
    }
    const plain = params.len <= 1 or aligned;
    const owned: ?u32 = if (placed or !gen_unwind.on(l)) null else try matching(l, i, f, y.of, array, plain, alignment, x.flags.alt);
    // An operator delete for a new with an argument gets the same one.
    const with = if (plain) bytes else extra;
    if (!plain and owned != null and owned.? != none) alignment = 0;
    if (!may_fail) {
        const p = try l.binc(.add, l.ptr, raw, @intCast(cookie));
        // That of the library gives what is right for every type.
        if (f != none and !placed) try ubsan.constructed(l, none, p, y.of, size);
        const mark = l.m.cleanups.len;
        if (owned) |g| try gen_unwind.keepMemory(l, g, raw, with, array, alignment);
        try fill(l, x, .{ .p = p }, ty, n, cookie);
        gen_unwind.finish(l, mark);
        return .{ .v = p };
    }
    // Null from an operator new that does not throw is the result.
    const slot = try l.newSlot(8, 8);
    try l.store(l.ptr, try l.slotRef(slot), raw, false);
    const yes = try l.newBlock();
    const end = try l.newBlock();
    try l.branch(try l.cmpc(.ne, l.ptr, raw, 0), yes, end, 2);
    l.cur = yes;
    const p = try l.binc(.add, l.ptr, raw, @intCast(cookie));
    try l.store(l.ptr, try l.slotRef(slot), p, false);
    l.full.conditional += 1;
    try ubsan.constructed(l, none, p, y.of, size);
    const mark = l.m.cleanups.len;
    if (owned) |g| try gen_unwind.keepMemory(l, g, raw, with, array, alignment);
    try fill(l, x, .{ .p = p }, ty, n, cookie);
    gen_unwind.finish(l, mark);
    l.full.conditional -= 1;
    try l.enter(end);
    return .{ .v = try l.load(l.ptr, try l.slotRef(slot), false) };
}

/// The operator delete that takes back the memory of operator new `f` (none: the global one of the
/// library) when an object of class `of` cannot be made; none: the global one. Null: there is none.
/// `plain`: `f` takes nothing but the size and the alignment. `outside`: it is `::new`.
fn matching(l: *Lower, i: u32, f: u32, of: Type, array: bool, plain: bool, alignment: u32, outside: bool) Error!?u32 {
    const u = l.u;
    const own = if (outside) null else u.classType(of);
    if (plain) {
        const form = try dealloc.usual(u, own orelse return none, array, alignment, true) orelse return null;
        return form.f;
    }
    const ps = u.types.params_of(u.decl(f).ty);
    const class = u.memberOf(f);
    const mark = u.stack.len;
    defer u.stack.len = mark;
    const name = try u.symbols.intern(if (array) "operator delete[]" else "operator delete");
    if (class) |c| {
        _ = try lookup.inClass(u, u.classType(of) orelse c, name, .any);
    } else _ = try lookup.direct(u, u.decl(f).scope, name, lookup.anything, .any, mark);
    for (u.stack.from(mark)) |d| {
        if (u.decl(d).kind != .function) continue;
        const qs = u.types.params_of(u.decl(d).ty);
        if (qs.len != ps.len) continue;
        for (ps[1..], qs[1..]) |a, b| {
            if (!a.sameBare(b)) break;
        } else {
            if (ps.len != 2 or l.repOf(ps[1]) != .int or l.repOf(ps[1]).int.ty != l.ptr) return l.no(i, "an operator delete with these arguments, for when the object cannot be made, is not supported yet");
            return d;
        }
    }
    return null;
}

/// Whether an array from `new` gets values for its first elements.
fn hasValues(l: *const Lower, e: u32) bool {
    return e != none and l.u.types.kind(l.u.tree(e).ty) == .array;
}
fn constantOf(l: *const Lower, v: V) ?u64 {
    const i = l.f.insts[v];
    return if (i.op == .iconst) @bitCast(i.imm) else null;
}

/// Gives the first of the `n` elements at `to` their values, and the others that of an empty list.
fn fillValues(l: *Lower, e: u32, to: Ref, ty: Type, n: V) Error!void {
    const u = l.u;
    const x = u.tree(e).*;
    const size = try l.sizeOf(ty);
    const count = u.types.arrayLen(x.ty);
    const y = elements(l, ty);
    var done: Made = .{ .mark = l.m.cleanups.len };
    // The elements behind all values are zero here, and not what a range gave.
    const others = if (x.op == .bytes) none else x.c;
    if (x.op == .string or x.op == .bytes) {
        try l.make(e, to, x.ty.bare());
    } else {
        done = try Made.start(l, to, ty);
        for (0..u.list(x.b).len) |i| {
            try l.initialize(u.list(x.b)[i], .{ .ref = at(to, @intCast(i * size)), .ty = ty });
            try done.upTo(l, at(to, @intCast((i + 1) * size)));
        }
    }
    defer done.end(l);
    if (constantOf(l, n)) |k| if (k == count) return;
    const rest = try l.addr(at(to, @intCast(count * size)));
    const left = try gen_expr.times(l, try l.binc(.sub, l.ptr, n, @intCast(count)), size);
    if (others == none) {
        if (!hasMemberPointer(l, y.of)) {
            _ = try l.callNamed("memset", .none, &.{ .{ .v = rest }, .{ .v = try l.con(l.intRep().int.ty, 0) }, .{ .v = left } }, &.{ l.ptrRep(), l.intRep(), l.ptrRep() });
            return;
        }
    } else if (isNothing(l, others)) return;
    const loop = try begin(l, rest, try l.bin(.add, l.ptr, rest, left), try l.sizeOf(y.of), false, y.of);
    if (others == none) try clear(l, .{ .p = loop.p }, y.of, false) else try l.initialize(others, .{ .ref = .{ .p = loop.p }, .ty = y.of });
    return finish(l, &loop);
}

/// Makes what `new` gives its memory to: one object, or `n` of them.
fn fill(l: *Lower, x: *const Tree, to: Ref, ty: Type, n: V, cookie: u64) Error!void {
    const u = l.u;
    const y = elements(l, ty);
    if (n == none) return l.initialize(x.a, .{ .ref = to, .ty = ty });
    const total = try gen_expr.times(l, n, y.n);
    const size = try l.sizeOf(y.of);
    if (cookie != 0) {
        try l.store(l.ptr, at(to, countPlace(l, cookie)), total, false);
        // The size of an element stands before it.
        if (countsFirst(l)) try l.store(l.ptr, at(to, -@as(i64, @intCast(cookie))), try l.con(l.ptr, @intCast(size)), false);
    }
    if (x.a == none or isNothing(l, x.a)) return;
    if (hasValues(l, x.a)) return fillValues(l, x.a, to, ty, n);
    const bytes = try gen_expr.times(l, total, size);
    if (u.classType(y.of) == null and !hasMemberPointer(l, y.of)) {
        // The only initializer of such an array is `()`.
        _ = try l.callNamed("memset", .none, &.{ .{ .v = try l.addr(to) }, .{ .v = try l.con(l.intRep().int.ty, 0) }, .{ .v = bytes } }, &.{ l.ptrRep(), l.intRep(), l.ptrRep() });
        return;
    }
    const first = try l.addr(to);
    const loop = try begin(l, first, try l.bin(.add, l.ptr, first, bytes), size, false, y.of);
    if (u.classType(y.of) == null) try clear(l, .{ .p = loop.p }, y.of, false) else try l.initialize(x.a, .{ .ref = .{ .p = loop.p }, .ty = y.of });
    return finish(l, &loop);
}

pub fn delete(l: *Lower, x: *const Tree) Error!void {
    const u = l.u;
    const ty = u.types.pointee(u.tree(x.a).ty);
    const array = x.flags.braces;
    const y = elements(l, ty);
    var open: u32 = none;
    const form: dealloc.Form = if (x.b == none) .{} else dealloc.formOf(u, x.b) orelse return l.fail("this operator delete does not fit");
    if (!array) if (u.classType(ty)) |c| {
        const f = try classes.special(l.p, c, .destructor);
        if (f != none and gen_virtual.isOpen(u, f)) open = f;
    };
    const p = (try l.expr(x.a)).v;
    const yes = try l.newBlock();
    const end = try l.newBlock();
    try l.branch(try l.cmpc(.ne, l.ptr, p, 0), yes, end, 0);
    l.cur = yes;
    if (open != none and u.target.msvc()) {
        // `::delete p`: the destructor says where the memory begins.
        const memory = try ms_gen.destroy(l, open, p, if (x.flags.alt) 0 else ms_gen.free_memory);
        if (x.flags.alt) try release(l, .{}, memory, try l.con(l.ptr, 0), false, 1);
        return l.enter(end);
    }
    if (open != none) {
        if (!x.flags.alt) {
            try gen_virtual.destroy(l, open, p, true);
            return l.enter(end);
        }
        // `::delete p`: the memory begins where the whole object does.
        const t = try l.load(l.ptr, .{ .p = p }, false);
        const whole = try l.bin(.add, l.ptr, p, try l.load(l.ptr, .{ .p = t, .off = -2 * @as(i64, l.word()) }, false));
        try gen_virtual.destroy(l, open, p, false);
        try release(l, .{}, whole, try l.con(l.ptr, 0), false, 1);
        return l.enter(end);
    }
    const cookie: u64 = if (array) try cookieSize(l, y.of) else 0;
    var bytes = try l.con(l.ptr, @intCast(try l.sizeOf(ty)));
    const raw = try l.binc(.add, l.ptr, p, -@as(i64, @intCast(cookie)));
    const alignment = (try l.measure(y.of)).alignment;
    if (form.destroying) {
        try release(l, form, try ofOperator(l, form.f, p, u.classType(ty).?), bytes, array, alignment);
        return l.enter(end);
    }
    const mark = l.m.cleanups.len;
    if (array) {
        if (cookie != 0) {
            const n = try l.load(l.ptr, .{ .p = p, .off = countPlace(l, cookie) }, false);
            const all = try gen_expr.times(l, n, try l.sizeOf(y.of));
            bytes = try l.binc(.add, l.ptr, all, @intCast(cookie));
            try gen_unwind.keepMemory(l, x.b, raw, bytes, array, alignment);
            if (lower.needsDestroying(u, y.of)) try destroyRange(l, p, try l.bin(.add, l.ptr, p, all), y.of);
        }
    } else {
        try gen_unwind.keepMemory(l, x.b, raw, bytes, array, alignment);
        try destroy(l, .{ .p = p }, ty);
    }
    gen_unwind.finish(l, mark);
    try release(l, form, raw, bytes, array, alignment);
    return l.enter(end);
}
/// The object of `class` at `p` as what the destroying operator delete `f` takes: a base of it.
pub fn ofOperator(l: *Lower, f: u32, p: V, class: u32) Error!V {
    const u = l.u;
    const ty = u.types.params_of(u.decl(f).ty)[0];
    const to = if (u.types.kind(ty) == .pointer) u.classType(u.types.pointee(ty)) else null;
    return l.addr(try gen_virtual.related(l, .{ .p = p }, class, to orelse return l.fail("a destroying operator delete takes a pointer to its class")));
}
/// Gives the memory back in the way of `form`.
pub fn release(l: *Lower, form: dealloc.Form, p: V, bytes: V, array: bool, alignment: u32) Error!void {
    if (form.f == none and l.u.target.msvc()) {
        const over = alignment > more.newAlign(l.u.target);
        const name = ms_gen.memoryName(l, .delete, array, over);
        const n: usize = if (over) 2 else 1;
        const values = [_]Value{ .{ .v = p }, .{ .v = try l.con(l.ptr, alignment) } };
        const reps = [_]lower.Rep{ l.ptrRep(), l.ptrRep() };
        _ = try l.callNamed(name, .none, values[0..n], reps[0..n]);
        return;
    }
    if (form.f == none) {
        if (alignment <= more.newAlign(l.u.target)) {
            _ = try l.callNamed(if (array) "_ZdaPv" else "_ZdlPv", .none, &.{.{ .v = p }}, &.{l.ptrRep()});
        } else {
            const a = try l.con(l.ptr, alignment);
            // std::align_val_t is a size_t.
            _ = try l.callNamed(if (array) "_ZdaPvSt11align_val_t" else "_ZdlPvSt11align_val_t", .none, &.{ .{ .v = p }, .{ .v = a } }, &.{ l.ptrRep(), l.ptrRep() });
        }
        return;
    }
    return giveBack(l, form.f, p, bytes, alignment);
}
/// Calls operator delete `f`, which takes an address and perhaps the size and the alignment. When
/// `alignment` is 0 it takes `bytes` instead, whatever that is.
pub fn giveBack(l: *Lower, f: u32, p: V, bytes: V, alignment: u32) Error!void {
    const u = l.u;
    const ps = u.types.params_of(u.decl(f).ty);
    const t = try l.abiRep(l.ptrRep(), 0);
    var args: [4]Arg = undefined;
    if (ps.len > args.len) return l.fail("this operator delete is not supported yet");
    args[0] = .{ .x = .{ .v = p }, .t = t };
    var destroying = false;
    for (ps[1..], args[1..ps.len]) |ty, *a| {
        if (alignment != 0 and u.types.kind(ty) == .record) {
            // std::destroying_delete_t, which is empty.
            destroying = true;
            const r = try l.tempFor(ty.bare());
            try l.clear(r, try l.sizeOf(ty));
            a.* = try gen_expr.passed(l, ty, r);
        } else if (alignment == 0 or u.types.isInteger(ty)) {
            a.* = .{ .x = .{ .v = bytes }, .t = t };
        } else a.* = .{ .x = .{ .v = try l.con(l.ptr, alignment) }, .t = t };
    }
    const g = try l.m.functionOf(f, .plain);
    l.nothrow = if (destroying) try gen_unwind.isQuiet(l, f, u.decl(f).ty) else true;
    try l.convention(u.decl(f).ty, false);
    _ = try l.call(.{ .sym = try l.m.calleeOf(g) }, false, .none, try l.abiRep(.none, 0), args[0..ps.len], g.noreturn_, null);
}

// ---- static variables ----

/// Has the object at `r` destroyed when the program, or its thread, ends: that of variable `d`, or its temporary `n`.
fn atExit(l: *Lower, d: u32, n: u32, ty: Type, r: Ref) Error!void {
    const m = l.m;
    const in_thread = l.u.decl(d).flags.thread_local and m.hasThreads();
    // The destructor gives something back on WebAssembly: that is another type than the library calls.
    const whole = l.u.types.kind(ty) == .array or (m.format == .coff and (!in_thread or l.u.target.msvc())) or m.arch.isWasm();
    const g = if (whole) try m.destroyerOf(d, n, ty) else try m.functionOf(try m.special(l.u.classType(ty).?, .destructor, l.loc), .complete);
    const f = try l.addr(try l.global(g));
    if (in_thread and m.format == .macho) {
        _ = try l.callNamed("_tlv_atexit", .none, &.{ .{ .v = f }, .{ .v = try l.addr(r) } }, &.{ l.ptrRep(), l.ptrRep() });
        return;
    }
    if (m.format == .coff and !in_thread) {
        _ = try l.callNamed("atexit", i32_rep, &.{.{ .v = f }}, &.{l.ptrRep()});
        return;
    }
    if (l.u.target.eabi() and !in_thread) {
        // The run-time ABI of ARM: the object comes first.
        const link = m.u.text(try m.u.symbols.intern(try m.linkName("__dso_handle")));
        const file = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try m.symNamed(link, false) });
        _ = try l.callNamed("__aeabi_atexit", i32_rep, &.{ .{ .v = try l.addr(r) }, .{ .v = f }, .{ .v = file } }, &.{ l.ptrRep(), l.ptrRep(), l.ptrRep() });
        return;
    }
    if (l.u.target.msvc()) {
        _ = try l.callNamed("__tlregdtor", i32_rep, &.{.{ .v = f }}, &.{l.ptrRep()});
        return;
    }
    const link = m.u.text(try m.u.symbols.intern(try m.linkName("__dso_handle")));
    const file = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try m.symNamed(link, false) });
    _ = try l.callNamed(if (in_thread) "__cxa_thread_atexit" else "__cxa_atexit", i32_rep, &.{ .{ .v = f }, .{ .v = try l.addr(r) }, .{ .v = file } }, &.{ l.ptrRep(), l.ptrRep(), l.ptrRep() });
}
/// The function `atExit` names where a destructor alone does not do.
pub fn destroyer(l: *Lower, d: u32, n: u32, ty: Type) Error!void {
    const g = if (n == 0) try l.m.variableOf(d) else try l.m.temporaryOf(d, n - 1, ty);
    if (l.m.arch.isWasm()) {
        // The library gives the object's address, and the engine wants to see that it is taken.
        var s = l.newState(false);
        _ = try l.pointerParameter(&s);
    }
    try destroy(l, try l.global(g), ty);
    return l.returnValue(.none);
}

/// Gives static variable `d` its value, where that takes code, and has it destroyed.
pub fn startVariable(l: *Lower, d: u32) Error!void {
    const u = l.u;
    const from = try l.m.startOf(d);
    const x = u.decl(d).*;
    if (x.loc != 0) l.loc = x.loc;
    const r = try l.global(try l.m.variableOf(d));
    if (from == .dynamic) {
        const saved = l.extended;
        defer l.extended = saved;
        l.extended = .{ .static = d };
        try extend(l, x.init, u.types.isRef(x.ty));
        const old = l.beginFull();
        try l.initialize(x.init, .{ .ref = r, .ty = x.ty });
        try l.endFull(old);
    }
    if (!u.types.isRef(x.ty) and lower.hasDestructor(u, x.ty)) try atExit(l, d, 0, x.ty, r);
}

// thread_local ones; module.sig says how they work together.

/// The function that gives the address of `d`.
pub fn threadWrapper(l: *Lower, d: u32) Error!void {
    const u = l.u;
    l.result = .{ .rep = l.ptrRep(), .t = try l.abiRep(l.ptrRep(), 0) };
    var s = l.newState(false);
    try l.takeResult(&s);
    const v = try l.m.variableOf(d);
    if (!v.defined) {
        // The file that has it may have nothing to do for it.
        const g = try l.m.threadInit(d);
        try l.m.need(g);
        const f = if (l.m.format == .coff)
            // No distance reaches 0 there.
            try l.load(l.ptr, .{ .p = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try l.m.symNamed(try l.m.wordFor(g.link), false) }) }, false)
        else
            try l.addr(try l.global(g));
        const some = try l.newBlock();
        const go = try l.newBlock();
        try l.branch(try l.cmpc(.ne, l.ptr, f, 0), some, go, 0);
        l.cur = some;
        _ = try l.call(.{ .ptr = f }, false, .none, try l.abiRep(.none, 0), &.{}, false, null);
        try l.enter(go);
    } else if (try l.m.isLively(d)) try beginThread(l, d);
    const r = try l.global(v);
    return l.returnValue(.{ .v = if (u.types.isRef(u.decl(d).ty)) try l.load(l.ptr, r, false) else try l.addr(r) });
}
fn beginThread(l: *Lower, d: u32) Error!void {
    const m = l.m;
    const g = if ((try m.variableOf(d)).binding == .once) try m.initializerOf(d) else try m.threadStart();
    _ = try l.call(.{ .sym = try m.calleeOf(g) }, false, .none, try l.abiRep(.none, 0), &.{}, false, null);
}
/// The function by which other files have `d` begin.
pub fn threadInit(l: *Lower, d: u32) Error!void {
    try beginThread(l, d);
    return l.returnValue(.none);
}
/// The function that has those of this file begin, once in every thread.
pub fn threadStart(l: *Lower) Error!void {
    const guard = try l.global(try l.m.threadGuard());
    const first = try l.newBlock();
    const done = try l.newBlock();
    try l.branch(try l.cmpc(.eq, .i8, try l.load(.i8, guard, false), 0), first, done, 1);
    l.cur = first;
    try l.store(.i8, guard, try l.con(.i8, 1), false);
    for (l.m.threads.slice()) |d| {
        const g = try l.m.initializerOf(d);
        _ = try l.call(.{ .sym = try l.m.calleeOf(g) }, false, .none, try l.abiRep(.none, 0), &.{}, false, null);
    }
    try l.enter(done);
    return l.returnValue(.none);
}

/// The function that starts variable `d` before `main`, or in its thread.
pub fn initializer(l: *Lower, d: u32) Error!void {
    const g = try l.m.variableOf(d);
    const done = try l.newBlock();
    if (g.binding == .once and !l.u.target.msvc()) {
        // Every file that has it wants to do it. Before `main` there is one thread, and the guard
        // of a thread_local variable is one too.
        const guard = try l.global(try l.m.guardOf(d));
        const yes = try l.newBlock();
        try l.branch(try l.cmpc(.eq, .i8, try l.load(.i8, guard, false), 0), yes, done, 0);
        l.cur = yes;
        try l.store(.i8, guard, try l.con(.i8, 1), false);
    }
    try startVariable(l, d);
    try l.enter(done);
    return l.returnValue(.none);
}
/// The function that the C library calls before `main`.
pub fn start(l: *Lower) Error!void {
    var done: ?u32 = null;
    if (l.g.n == 65535) if (l.u.mods) |s| {
        if (s.isInterface()) {
            const guard = try l.global(try l.m.startGuard());
            const first = try l.newBlock();
            const end = try l.newBlock();
            try l.branch(try l.cmpc(.eq, .i8, try l.load(.i8, guard, false), 0), first, end, 0);
            l.cur = first;
            try l.store(.i8, guard, try l.con(.i8, 1), false);
            done = end;
        }
        var i: u32 = 0;
        while (s.nextImport(&i)) |x| {
            _ = try l.call(.{ .sym = try l.m.importedStart(x) }, false, .none, try l.abiRep(.none, 0), &.{}, false, null);
        }
    };
    for (l.m.starting.slice()) |d| if (l.m.priorityOf(d) == l.g.n) {
        const g = try l.m.initializerOf(d);
        _ = try l.call(.{ .sym = try l.m.calleeOf(g) }, false, .none, try l.abiRep(.none, 0), &.{}, false, null);
    };
    if (done) |b| try l.enter(b);
    return l.returnValue(.none);
}

/// Has the function `d` called when the program ends.
pub fn registerEnd(l: *Lower, d: u32) Error!void {
    const m = l.m;
    const f = try l.addr(try l.global(try m.functionOf(d, .plain)));
    const link = m.u.text(try m.u.symbols.intern(try m.linkName("__dso_handle")));
    const file = try l.add(.{ .op = .sym, .ty = l.ptr, .aux = try m.symNamed(link, false) });
    _ = try l.callNamed("__cxa_atexit", i32_rep, &.{ .{ .v = f }, .{ .v = try l.con(l.ptr, 0) }, .{ .v = file } }, &.{ l.ptrRep(), l.ptrRep(), l.ptrRep() });
    return l.returnValue(.none);
}

/// A static variable of a function begins when its declaration is reached for the first time.
pub fn localStatic(l: *Lower, d: u32) Error!void {
    const u = l.u;
    const x = u.decl(d).*;
    const ends = !u.types.isRef(x.ty) and lower.hasDestructor(u, x.ty);
    if (try l.m.startOf(d) != .dynamic and !ends) return;
    const guard = try l.global(try l.m.guardOf(d));
    if (x.flags.thread_local) {
        // Nobody else is here. If it throws, the next one tries again.
        const make_it = try l.newBlock();
        const go = try l.newBlock();
        try l.branch(try l.cmpc(.ne, .i8, try l.load(.i8, guard, false), 0), go, make_it, 2);
        l.cur = make_it;
        try startVariable(l, d);
        try l.store(.i8, guard, try l.con(.i8, 1), false);
        return l.enter(go);
    }
    if (u.target.msvc()) return ms_gen.localStatic(l, d, guard);
    const slow = try l.newBlock();
    const first = try l.newBlock();
    const end = try l.newBlock();
    // What the thread that made it wrote has to be seen as well.
    const seen = try l.add(.{ .op = .load, .ty = .i8, .a = try l.addr(guard), .flags = .{ .@"volatile" = true, .ordered = true } });
    _ = try l.add(.{ .op = .fence });
    // ARM promises only the lowest bit.
    const ready = if (l.u.target.armGuards()) try l.binc(.@"and", .i8, seen, 1) else seen;
    try l.branch(try l.cmpc(.ne, .i8, ready, 0), end, slow, 2);
    l.cur = slow;
    const p: Value = .{ .v = try l.addr(guard) };
    const mine = (try l.callNamed("__cxa_guard_acquire", i32_rep, &.{p}, &.{l.ptrRep()})).v;
    try l.branch(try l.cmpc(.ne, .i32, mine, 0), first, end, 0);
    l.cur = first;
    const mark = l.m.cleanups.len;
    try gen_unwind.keepGuard(l, p.v);
    try startVariable(l, d);
    gen_unwind.finish(l, mark);
    _ = try l.callNamed("__cxa_guard_release", .none, &.{p}, &.{l.ptrRep()});
    return l.enter(end);
}

// ---- lambdas as pointers ----

/// A function like the call operator `d` of a lambda without captures, but without an object.
pub fn invoker(l: *Lower, d: u32) Error!void {
    const u = l.u;
    try l.parametersOf(d, false);
    const g = try l.m.functionOf(d, .plain);
    const params = u.paramsOf(d);
    const args = try l.m.work.take(Arg, params.len + 1);
    const self = try l.temp(1, 1);
    args[0] = .{ .x = .{ .v = try l.addr(self) }, .t = try l.abiRep(l.ptrRep(), 0) };
    for (params, args[1..]) |p, *a| {
        const r = try l.localRef(p) orelse return error.Unsupported;
        a.* = try gen_expr.passed(l, u.decl(p).ty, r);
    }
    const into: ?Ref = if (l.ret.kind == .pointer) .{ .p = try l.load(l.ptr, try l.slotRef(l.ret_slot), false) } else null;
    // It works on an object, which this one does not.
    const inner = try l.resultFor(l.ret_ty, true);
    try l.convention(u.decl(d).ty, true);
    const x = try ms_member.call(l, .{ .sym = try l.m.calleeOf(g) }, u.types.node(u.decl(d).ty).flags.variadic, &inner, args, g.noreturn_, into);
    return l.returnValue(if (into != null) .none else x);
}
