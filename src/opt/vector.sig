//! Counting loops of one block over arrays, several elements at a time.
//!
//! The loop stays as it is and does the last elements (at least one); in front of it goes a
//! loop on vectors, entered when there are enough elements and what is written overlaps
//! nothing else the loop touches:
//!
//!     from:  checks ---------------> rest: i, results -> the old loop
//!              \-> ready -> many (loop) -> sum up --^
//!
//! New values cross blocks through stack slots; the caller runs mem2reg afterwards.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const simplify = @import("simplify.sig");
const pointers = @import("pointers.sig");
const passes = @import("passes.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Inst = ir.Inst;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const none = ir.none;

pub const Options = struct {
    /// Bytes in a vector register; 0: leave loops alone.
    bytes: u8 = 0,
    /// 32-bit multiplication (SSE4.1).
    mul32: bool = false,
    /// Elements under 32 bits can be spread over a register (AVX2).
    small: bool = false,
    /// The processor jumps through tables (`table`).
    tables: bool = false,
    /// The processor has `mask` and `blend`, and `smin` to `umax` for elements under 32 bits, and
    /// with `mul32` for those of 32 bits.
    masks: bool = false,
    /// `mask` for integers of 64 bits (SSE4.2).
    cmp64: bool = false,
    /// Arithmetic on f64, and its comparisons (NEON of 32-bit ARM has none).
    double: bool = true,
    /// Division of floats (nor that).
    divide: bool = true,
    /// Integers may be loaded and stored at any address for the same price: accesses byte by byte
    /// become one (combine.sig).
    unaligned: bool = false,
    /// The processor has `lengthen`: loops may read elements shorter than those they compute with.
    widen: bool = false,
    /// Vectors take floats next to 0 for 0, which other instructions do not: only for operations
    /// marked `fast`.
    flush: bool = false,
    /// It has `fma` in all its forms: operations marked `fast` become one (fuse.sig).
    fma: bool = false,
    /// The processor has `pairs`: sums of products of numbers under 32 bits.
    dot: bool = false,
    /// Passes that are left out, to look for a mistake.
    off: passes.Off = .{},
};

const max_insts = 48;
const max_unroll = 4;

/// `ask`: a comparison that says which of two values an element gets. `short`: a load of elements
/// that are shorter than the others, which only extensions and comparisons use.
const Kind = enum { index, next, cond, end, sum, load, short, store, ask, op };
/// `base` is none when the counter is itself a pointer.
const Access = struct { v: V, base: V, off: i64, write: bool, size: u32 };

const Loop = struct {
    f: *Func,
    b: B,
    pre: B = none,
    v: [max_insts]V = undefined,
    kind: [max_insts]Kind = undefined,
    n: usize = 0,
    index: V = none,
    next: V = none,
    /// What the counter goes up by: 1, or the bytes of an element.
    unit: u8 = 1,
    limit: V = none, // or limit_imm
    limit_imm: i64 = 0,
    start: V = none,
    /// The limit is compared as a number with a sign.
    signed: bool = false,
    elem: Ty = .void, // an integer of the elements' size
    acc: [16]Access = undefined,
    na: usize = 0,
    sums: [4]struct { phi: V, op: V, ask: V } = undefined,
    ns: usize = 0,
    /// Products of 32 bits that the processor only has as `pairs`.
    only_pairs: bool = false,
    /// `Options.widen`: without it all elements have one size.
    widen: bool = false,

    fn at(l: *const Loop, x: V) ?usize {
        for (l.v[0..l.n], 0..) |y, i| if (x == y) return i;
        return null;
    }
    fn fixed(l: *const Loop, x: V) bool {
        return l.f.insts[x].block != l.b;
    }
    /// The elements of the greatest size, when some may be shorter.
    fn longest(l: *Loop) void {
        var most: u32 = 0;
        for (l.v[0..l.n]) |x| {
            const i = &l.f.insts[x];
            if (x == l.index) continue;
            switch (i.op) {
                .load, .store, .zext, .sext, .phi, .select => if (!i.ty.isVec()) {
                    most = @max(most, i.ty.size());
                },
                else => {},
            }
        }
        if (most >= 4) l.elem = Ty.int(most);
    }
    /// Whether `x` is a load of shorter elements.
    fn isShort(l: *const Loop, x: V) bool {
        if (x == none or !l.widen) return false;
        const i = &l.f.insts[x];
        return i.block == l.b and i.op == .load and i.ty.isInt() and l.elem != .void and i.ty.size() < l.elem.size();
    }
    fn sized(l: *Loop, ty: Ty) bool {
        if (ty.isVec() or ty == .void) return false;
        const e = Ty.int(ty.size());
        if (l.elem == .void) l.elem = e;
        return l.elem == e;
    }
};

pub fn run(f: *Func, s: *Scratch, o: Options) Error!bool {
    if (o.bytes < 16) return false;
    var changed = false;
    const mark = s.pos;
    defer s.pos = mark;
    var out: ?[]const bool = null;
    const nb = f.nb;
    for (0..nb) |i| {
        const b: B = @intCast(i);
        if (f.blocks[b].order == none or b == 0) continue;
        if (f.blocks[b].succ[0] != b and f.blocks[b].succ[1] != b) continue;
        var l: Loop = .{ .f = f, .b = b, .widen = o.widen };
        if (!understand(&l, o)) {
            // Perhaps it does with one counter for all its pointers.
            if (l.pre == none or o.off.has(.pointers)) continue;
            if (out == null) out = try pointers.outside(f, s);
            const back = try pointers.run(f, b, l.pre, out.?) orelse continue;
            l = .{ .f = f, .b = b, .widen = o.widen };
            if (!understand(&l, o)) {
                pointers.undo(f, &back);
                continue;
            }
        }
        // A loop too close to the capacity stays: vectors are a gift, not a need.
        if (f.insts.len - f.n < 1500 or f.blocks.len - f.nb < 8 or f.extra.len - f.ne < 64 or f.slots.len - f.ns < 32) return changed;
        try rewrite(&l, s, o);
        changed = true;
    }
    return changed;
}

fn understand(l: *Loop, o: Options) bool {
    const f = l.f;
    const b = l.b;
    const blk = &f.blocks[b];
    if (blk.npreds != 2) return false;
    var in: usize = 2;
    for (f.preds(b), 0..) |p, k| if (p != b) {
        l.pre = p;
        in = k;
    };
    if (in == 2 or f.preds(b)[1 - in] != b) return false;
    var v = blk.first;
    while (v != none) : (v = f.insts[v].next) {
        if (l.n == max_insts) return false;
        l.v[l.n] = v;
        l.n += 1;
    }
    // The end: next < limit goes round.
    const t = &f.insts[f.term(b)];
    if (t.op != .cbr or !l_in(l, t.a)) return false;
    const c = &f.insts[t.a];
    if (c.op != .icmp or c.ty != f.ptr) return false;
    var cc = c.cc;
    var x = c.a;
    var y = c.b;
    if (y != none and l.fixed(x)) {
        std.mem.swap(V, &x, &y);
        cc = cc.swap();
    }
    if (y != none and !l.fixed(y)) {
        // A small constant may stand in the loop.
        l.limit_imm = f.constOf(y) orelse return false;
        y = none;
    } else if (y == none) l.limit_imm = c.imm;
    if (blk.succ[0] != b) cc = cc.invert();
    if (cc != .ult and cc != .ne and cc != .slt) return false;
    l.signed = cc == .slt;
    l.limit = y;
    l.next = x;
    const nx = &f.insts[x];
    if (nx.block != b or nx.op != .add or nx.b != none) return false;
    if (nx.imm != 1 and nx.imm != 2 and nx.imm != 4 and nx.imm != 8) return false;
    l.unit = @intCast(nx.imm);
    l.index = nx.a;
    const ix = &f.insts[l.index];
    if (ix.op != .phi or ix.block != b or f.inputs(l.index)[1 - in] != l.next) return false;
    l.start = f.inputs(l.index)[in];
    if (o.widen) l.longest();

    for (l.v[0..l.n], l.kind[0..l.n]) |w, *k| {
        const i = &f.insts[w];
        if (w == l.index) {
            k.* = .index;
            continue;
        }
        if (w == l.next) {
            k.* = .next;
            continue;
        }
        if (w == t.a) {
            k.* = .cond;
            continue;
        }
        switch (i.op) {
            .cbr => k.* = .end,
            .phi => {
                // Something summed up: used once, by the operation that gives the next value.
                const r = f.inputs(w)[1 - in];
                if (r == none or f.insts[r].block != b or l.ns == l.sums.len or !l.sized(i.ty)) return false;
                const d = &f.insts[r];
                switch (d.op) {
                    .add, .@"or", .xor, .@"and" => if (!i.ty.isInt()) return false,
                    .fadd, .fmul => if (!d.flags.fast) return false,
                    .select => if (extreme(f, r) == null or d.c == none) return false,
                    else => return false,
                }
                const pick = d.op == .select;
                if (i.ty.size() < 4 or d.b == none or d.ty != i.ty) return false;
                if (if (pick) (d.b == w) == (d.c == w) else (d.a == w) == (d.b == w)) return false;
                l.sums[l.ns] = .{ .phi = w, .op = r, .ask = if (pick) d.a else none };
                l.ns += 1;
                k.* = .sum;
            },
            .load, .store => {
                if (i.flags.@"volatile" or l.na == l.acc.len) return false;
                const short = l.isShort(w);
                // Four bytes are the least that goes into a vector register by itself.
                if (short and i.ty.size() * o.bytes / l.elem.size() < 4) return false;
                if (!short and !l.sized(i.ty)) return false;
                var base = i.a;
                var idx = i.b;
                var scale = i.scale;
                if (idx == none) scale = 0;
                if (scale == 0 and base == l.index) std.mem.swap(V, &base, &idx);
                if (idx != l.index or (@as(u32, l.unit) << @intCast(scale)) != i.ty.size()) return false;
                // A stack address may be written down in the loop itself.
                if (base != none and !l.fixed(base) and f.insts[base].op != .slot) return false;
                l.acc[l.na] = .{ .v = w, .base = base, .off = i.imm, .write = i.op == .store, .size = i.ty.size() };
                l.na += 1;
                k.* = if (short) .short else if (i.op == .load) .load else .store;
                if (i.op == .store and !(l.fixed(i.c) or l_in(l, i.c))) return false;
            },
            .slot => k.* = .op,
            .iconst => k.* = .op,
            .add, .sub, .@"and", .@"or", .xor => {
                if (!l.sized(i.ty)) return false;
                k.* = .op;
            },
            .mul => {
                if (!l.sized(i.ty) or (i.ty != .i16 and i.ty != .i32)) return false;
                if (i.ty == .i32 and !o.mul32) {
                    if (!o.dot) return false;
                    l.only_pairs = true;
                }
                k.* = .op;
            },
            .icmp, .fcmp => {
                if (!o.masks or (i.op == .fcmp and i.b == none)) return false;
                if (i.op == .icmp and (l.isShort(i.a) or l.isShort(i.b))) {
                    // Both sides are made longer: a short load, or what does not change.
                    if (l.f.typeOf(i.a) != i.ty or !(l.isShort(i.a) or steady(l, i.a))) return false;
                    if (i.b != none and !(l.isShort(i.b) or steady(l, i.b))) return false;
                } else if (!l.sized(i.ty)) return false;
                if (l.elem == .i64 and i.op == .icmp and !o.cmp64) return false;
                if (i.op == .fcmp and (o.flush or (i.ty == .f64 and !o.double))) return false;
                k.* = .ask;
            },
            .sext => {
                if (!l.sized(i.ty) or !l.isShort(i.a)) return false;
                k.* = .op;
            },
            .select, .zext => {
                if (i.op == .zext and l.isShort(i.a)) {
                    if (!l.sized(i.ty)) return false;
                    k.* = .op;
                    continue;
                }
                // By a comparison of elements of the same size; the end of the loop is none.
                if (!o.masks or !l.sized(i.ty) or i.a == t.a or !l_in(l, i.a)) return false;
                const d = f.insts[i.a].op;
                if (d != .icmp and d != .fcmp) return false;
                k.* = .op;
            },
            .fadd, .fsub, .fmul, .fdiv, .fma, .fmin, .fmax => {
                if (!l.sized(i.ty) or (i.ty == .f64 and !o.double) or (i.op == .fdiv and !o.divide)) return false;
                if (o.flush and !i.flags.fast) return false;
                k.* = .op;
            },
            .shl, .shr, .sar => {
                // By the same constant everywhere. x86-64 has none for bytes, nor sar for 64 bits.
                if (!l.sized(i.ty) or i.b != none or i.imm < 0 or i.imm >= i.ty.bits()) return false;
                if (i.ty == .i8 or (i.op == .sar and i.ty == .i64)) return false;
                k.* = .op;
            },
            else => return false,
        }
    }
    if (l.na == 0 or (l.elem.size() < 4 and !o.small)) return false;
    if (l.only_pairs) for (l.v[0..l.n]) |w| if (f.insts[w].op == .mul and f.insts[w].ty == .i32 and !isPaired(l, w, o)) return false;
    // The index serves addresses only; a sum's steps are seen by nobody inside.
    for (l.v[0..l.n], l.kind[0..l.n]) |w, k| {
        var n: u32 = 0;
        while (f.operand(w, n)) |p| : (n += 1) {
            if (p.* == none) continue;
            if (p.* == l.index and k != .next and !((k == .load or k == .short) and n < 2) and !(k == .store and n < 2)) return false;
            if (p.* == l.next and k != .cond and k != .index) return false;
            const op = f.insts[w].op;
            if (l.at(p.*)) |q| if (l.kind[q] == .ask and (n != 0 or (op != .select and op != .zext))) return false;
            if (l.at(p.*)) |q| if (l.kind[q] == .short and (n > 1 or (op != .zext and op != .sext and op != .icmp))) return false;
            for (l.sums[0..l.ns]) |q| {
                if (p.* == q.phi and w != q.op and w != q.ask) return false;
                if (p.* == q.ask and w != q.op) return false;
                if (p.* == q.op and w != q.phi) return false;
            }
        }
    }
    // Same base, another offset: a step may read what the step before wrote.
    for (l.acc[0..l.na]) |*x1| for (l.acc[0..l.na]) |*x2| {
        if (!x1.write or x1 == x2) continue;
        if (sameBase(f, x1.base, x2.base)) |d| if (x1.off +% d != x2.off or x1.size != x2.size) return false;
    };
    return true;
}
/// Whether the product `v` is of two numbers that 16 bits hold with their sign, and only goes into a
/// sum: then the order of the products is nobody's business, and two of them make one lane.
fn isPaired(l: *const Loop, v: V, o: Options) bool {
    const f = l.f;
    const i = &f.insts[v];
    if (!o.dot or o.off.has(.dot) or i.op != .mul or i.ty != .i32 or i.b == none) return false;
    for ([_]V{ i.a, i.b }) |x| {
        const d = &f.insts[x];
        if (d.block != l.b or (d.op != .zext and d.op != .sext) or !l.isShort(d.a)) return false;
        if (d.from != .i8 and !(d.from == .i16 and d.op == .sext)) return false;
    }
    // The numbers are read where the product stands.
    for (l.acc[0..l.na]) |x| if (x.write) return false;
    var users: u32 = 0;
    for (l.v[0..l.n]) |w| {
        var k: u32 = 0;
        while (f.operand(w, k)) |p| : (k += 1) users += @intFromBool(p.* == v);
    }
    if (users != 1) return false;
    for (l.sums[0..l.ns]) |q| {
        const d = &f.insts[q.op];
        if (d.op == .add and ((d.a == q.phi and d.b == v) or (d.b == q.phi and d.a == v))) return true;
    }
    return false;
}
/// Which of `smin` to `umax` the select `v` of two integers is.
fn extreme(f: *const Func, v: V) ?ir.Op {
    const i = &f.insts[v];
    const c = &f.insts[i.a];
    if (c.op != .icmp or c.ty != i.ty) return null;
    const second = struct {
        fn is(g: *const Func, t: *const Inst, x: V) bool {
            if (t.b != none) return t.b == x;
            const n = g.constOf(x) orelse return false;
            return n == t.imm;
        }
    };
    const straight = c.a == i.b and second.is(f, c, i.c);
    if (!straight and !(c.a == i.c and second.is(f, c, i.b))) return null;
    return switch (if (straight) c.cc else c.cc.invert()) {
        .slt, .sle => .smin,
        .sgt, .sge => .smax,
        .ult, .ule => .umin,
        .ugt, .uge => .umax,
        .eq, .ne => null,
    };
}
/// The same in every round.
fn steady(l: *const Loop, x: V) bool {
    return x != none and (l.fixed(x) or l.f.insts[x].op == .iconst);
}
fn l_in(l: *const Loop, x: V) bool {
    return x != none and l.f.insts[x].block == l.b;
}
/// How far base `x` is ahead of base `y`, when that is known.
fn sameBase(f: *const Func, x: V, y: V) ?i64 {
    if (x == y) return 0;
    if (x == none or y == none) return null;
    const p = &f.insts[x];
    const q = &f.insts[y];
    if ((p.op == .slot or p.op == .sym) and p.op == q.op and p.aux == q.aux) return p.imm -% q.imm;
    return null;
}
fn apart(f: *const Func, x: V, y: V) bool {
    if (x == none or y == none) return false;
    const p = &f.insts[x];
    const q = &f.insts[y];
    const px = p.op == .slot or p.op == .sym;
    const qx = q.op == .slot or q.op == .sym;
    return px and qx and (p.op != q.op or p.aux != q.aux);
}

const Out = struct {
    f: *Func,
    b: B,
    loc: u32,
    /// The counter of the loop on vectors.
    index: V = none,
    fn add(e: *Out, what: Inst) Error!V {
        var i = what;
        i.loc = e.loc;
        return e.f.append(e.b, i);
    }
    fn con(e: *Out, ty: Ty, x: i64) Error!V {
        return e.add(.{ .op = .iconst, .ty = ty, .imm = x });
    }
    fn two(e: *Out, op: ir.Op, ty: Ty, a: V, b: V) Error!V {
        return e.add(.{ .op = op, .ty = ty, .a = a, .b = b });
    }
    fn addrOf(e: *Out, s: u32) Error!V {
        return e.add(.{ .op = .slot, .ty = e.f.ptr, .aux = s });
    }
    fn get(e: *Out, s: u32, ty: Ty) Error!V {
        return e.add(.{ .op = .load, .ty = ty, .a = try e.addrOf(s) });
    }
    fn set(e: *Out, s: u32, ty: Ty, v: V) Error!void {
        _ = try e.add(.{ .op = .store, .ty = ty, .a = try e.addrOf(s), .c = v });
    }
    fn goto(e: *Out, t: B) Error!void {
        _ = try e.add(.{ .op = .br });
        e.f.blocks[e.b].succ = .{ t, none };
    }
    fn branch(e: *Out, c: V, t: B, x: B, hint: u8) Error!void {
        _ = try e.add(.{ .op = .cbr, .a = c });
        e.f.blocks[e.b].succ = .{ t, x };
        e.f.blocks[e.b].hint = hint;
    }
    /// Where the array of `x` begins.
    fn address(e: *Out, l: *const Loop, x: Access) Error!V {
        if (x.base == none) return e.con(e.f.ptr, x.off);
        return e.two(.add, e.f.ptr, try e.outer(l, x.base), try e.con(e.f.ptr, x.off));
    }
    /// A value from in front of the loop, or a constant or stack address written in it.
    fn outer(e: *Out, l: *const Loop, x: V) Error!V {
        if (l.fixed(x)) return x;
        var i = e.f.insts[x];
        i.prev = none;
        i.next = none;
        return e.add(i);
    }
};

fn rewrite(l: *Loop, s: *Scratch, o: Options) Error!void {
    const f = l.f;
    const mark = s.pos;
    defer s.pos = mark;
    const b = l.b;
    if (f.insts[f.term(l.pre)].op != .br) l.pre = try cfg.splitEdge(f, l.pre, cfg.edgeTo(f, l.pre, b));
    const pre = l.pre;
    const size: i64 = l.elem.size();
    const lanes: i64 = @divExact(@as(i64, o.bytes), size);
    var work: usize = 0;
    for (l.kind[0..l.n]) |k| work += @intFromBool(k == .load or k == .short or k == .op or k == .ask);
    var unroll: usize = if (work <= 5) 4 else if (work <= 10) 2 else 1;
    // Where the rounds are known, no more at once than there are: the vectors would never run.
    if (l.limit == none) if (f.constOf(l.start)) |first| {
        const rounds = @divFloor(l.limit_imm -% first, l.unit);
        while (unroll > 1 and lanes * @as(i64, @intCast(unroll)) >= rounds) unroll /= 2;
    };
    for (l.v[0..l.n]) |v| if (isPaired(l, v, o)) {
        unroll = @max(unroll, 2);
    };
    const step = lanes * @as(i64, @intCast(unroll)) * l.unit;

    var from_k: usize = 0;
    for (f.preds(b), 0..) |p, k| if (p == pre) {
        from_k = k;
    };
    const ready = try f.newBlock();
    const many = try f.newBlock();
    const total = try f.newBlock();
    const rest = try f.newBlock();
    const loc = f.insts[f.term(pre)].loc;

    // The old loop begins where the vectors stopped.
    var e: Out = .{ .f = f, .b = pre, .loc = loc };
    f.remove(f.term(pre));
    const at = try f.newSlot(8, 3);
    var sums: [4]u32 = undefined;
    try e.set(at, f.ptr, l.start);
    for (l.sums[0..l.ns], sums[0..l.ns]) |q, *slot| {
        const ty = f.insts[q.phi].ty;
        slot.* = try f.newSlot(ty.size(), @intCast(@ctz(ty.size())));
        try e.set(slot.*, ty, f.inputs(q.phi)[from_k]);
    }
    const limit = if (l.limit == none) try e.con(f.ptr, l.limit_imm) else l.limit;
    const left = try e.two(.sub, f.ptr, limit, l.start);
    var ok = try e.add(.{ .op = .icmp, .ty = f.ptr, .cc = .ugt, .a = left, .b = try e.con(f.ptr, step) });
    // A limit below 0 looks like many rounds.
    if (l.signed or (f.constOf(l.start) orelse 1) != 0) {
        const c = try e.add(.{ .op = .icmp, .ty = f.ptr, .cc = if (l.signed) .slt else .ult, .a = l.start, .b = limit });
        ok = try e.two(.@"and", .i8, ok, c);
    }
    // The first byte and the end, for each size of element.
    var los: [4]V = @splat(none);
    var his: [4]V = @splat(none);
    for (l.acc[0..l.na], 0..) |x, i| {
        if (!x.write) continue;
        other: for (l.acc[0..l.na], 0..) |y, j| {
            if (sameBase(f, x.base, y.base) != null or apart(f, x.base, y.base)) continue;
            if (y.write and j < i) continue;
            // Once for each pair of places.
            for (l.acc[0..j]) |z| if (z.base == y.base and z.off == y.off and z.size == y.size and z.write == y.write) continue :other;
            for (l.acc[0..i]) |z| if (z.write and z.base == x.base and z.off == x.off) continue :other;
            for ([_]u32{ x.size, y.size }) |n| {
                const k = @ctz(n);
                if (los[k] != none) continue;
                const sh = try e.con(f.ptr, k - @ctz(l.unit));
                los[k] = try e.two(.shl, f.ptr, l.start, sh);
                his[k] = try e.two(.shl, f.ptr, limit, sh);
            }
            const xk = @ctz(x.size);
            const yk = @ctz(y.size);
            const xb = try e.address(l, x);
            const yb = try e.address(l, y);
            const c1 = try e.add(.{ .op = .icmp, .ty = f.ptr, .cc = .ule, .a = try e.two(.add, f.ptr, xb, his[xk]), .b = try e.two(.add, f.ptr, yb, los[yk]) });
            const c2 = try e.add(.{ .op = .icmp, .ty = f.ptr, .cc = .ule, .a = try e.two(.add, f.ptr, yb, his[yk]), .b = try e.two(.add, f.ptr, xb, los[xk]) });
            ok = try e.two(.@"and", .i8, ok, try e.two(.@"or", .i8, c1, c2));
        }
    }
    try e.branch(ok, ready, rest, 0);

    // rest
    e.b = rest;
    const start = try e.get(at, f.ptr);
    f.inputs(l.index)[from_k] = start;
    for (l.sums[0..l.ns], sums[0..l.ns]) |q, slot| f.inputs(q.phi)[from_k] = try e.get(slot, f.insts[q.phi].ty);
    try e.goto(b);
    f.preds(b)[from_k] = rest;

    // ready
    e.b = ready;
    const whole = try e.two(.@"and", f.ptr, try e.two(.sub, f.ptr, left, try e.con(f.ptr, 1)), try e.con(f.ptr, -step));
    const stop = try e.two(.add, f.ptr, l.start, whole);
    const vat = try f.newSlot(8, 3);
    try e.set(vat, f.ptr, l.start);
    var parts: [4][max_unroll]u32 = undefined;
    for (l.sums[0..l.ns], 0..) |q, k| {
        const d = &f.insts[q.op];
        const ty = Ty.vec(d.ty, o.bytes);
        const idle: i64 = switch (d.op) {
            .@"and" => -1,
            .fmul => if (d.ty == .f32) 0x3f800000 else 0x3ff0000000000000,
            // -0 changes nothing, but 0 may turn -0 into 0: allowed where order is free.
            else => 0,
        };
        // What the loop begins with is never better than the result.
        const id = if (d.op == .select) try e.add(.{ .op = .splat, .ty = ty, .from = d.ty, .a = try e.get(sums[k], d.ty) }) else if (idle == 0) try e.con(ty, 0) else try e.add(.{ .op = .splat, .ty = ty, .from = d.ty, .a = try e.con(d.ty, idle) });
        for (0..unroll) |u| {
            parts[k][u] = try f.newSlot(o.bytes, @intCast(@ctz(o.bytes)));
            try e.set(parts[k][u], ty, id);
        }
    }

    // many
    var w: Out = .{ .f = f, .b = many, .loc = loc };
    const vi = try w.get(vat, f.ptr);
    w.index = vi;
    const map = try s.take([max_unroll]V, l.n);
    for (l.v[0..l.n], l.kind[0..l.n], map) |v, k, *m| {
        const i = f.insts[v];
        w.loc = i.loc;
        const ty = if (i.ty == .void or i.ty.isVec()) Ty.void else Ty.vec(i.ty, o.bytes);
        switch (k) {
            // Asked where it is used.
            .index, .next, .cond, .end, .ask => {},
            .sum => for (l.sums[0..l.ns], 0..) |q, n| if (q.phi == v) {
                for (0..unroll) |u| m[u] = try w.get(parts[n][u], ty);
            },
            .load, .short, .store => {
                // So many bytes hold a register's worth of short elements.
                const width: i64 = if (k == .short) @divExact(@as(i64, o.bytes) * i.ty.size(), size) else o.bytes;
                const part: Ty = if (k != .short) ty else if (width == 4) .f32 else if (width == 8) .f64 else .v4i32;
                const x = for (l.acc[0..l.na]) |x| {
                    if (x.v == v) break x;
                } else unreachable;
                const base = if (x.base == none) vi else try e.outer(l, x.base);
                for (0..unroll) |u| {
                    m[u] = try w.add(.{
                        .op = i.op,
                        .ty = part,
                        .a = base,
                        .b = if (x.base == none) none else vi,
                        .scale = if (x.base == none) 0 else i.scale,
                        .imm = i.imm + @as(i64, @intCast(u)) * width,
                        .c = if (k == .store) try operand(l, &e, map, i.c, u, i.ty, o) else none,
                    });
                }
            },
            .op => {
                if (i.op == .iconst or i.op == .slot) continue;
                for (0..unroll) |u| {
                    if ((i.op == .zext or i.op == .sext) and l.isShort(i.a)) {
                        m[u] = try w.add(.{ .op = .lengthen, .ty = ty, .from = i.from, .a = map[l.at(i.a).?][u], .imm = @intFromBool(i.op == .sext) });
                        continue;
                    }
                    if (i.op == .select or i.op == .zext) {
                        if (i.op == .select) if (extreme(f, v)) |op| if (i.ty.size() < 4 or (i.ty == .i32 and o.mul32)) {
                            m[u] = try w.two(op, ty, try operand(l, &e, map, i.b, u, i.ty, o), try operand(l, &e, map, i.c, u, i.ty, o));
                            continue;
                        };
                        const c = f.insts[i.a];
                        if (c.op == .icmp and (l.isShort(c.a) or l.isShort(c.b))) {
                            const sign = c.cc.isSigned();
                            const x = try longer(l, &w, &e, map, c.a, u, c.ty, sign, o);
                            const y = if (c.b == none)
                                try splatOf(&e, l.elem, o.bytes, if (sign) ir.signExtend(c.imm, c.ty.bits()) else ir.zeroExtend(c.imm, c.ty.bits()))
                            else
                                try longer(l, &w, &e, map, c.b, u, c.ty, sign, o);
                            // With zeros above, both are at least 0.
                            const cc: ir.Cc = switch (c.cc) {
                                .ult => .slt,
                                .ule => .sle,
                                .ugt => .sgt,
                                .uge => .sge,
                                else => c.cc,
                            };
                            const q = try ask(&w, &e, cc, l.elem, o.bytes, x, y);
                            m[u] = try chosen(l, &w, &e, map, &i, u, q.mask, q.not, o);
                            continue;
                        }
                        const x = try operand(l, &e, map, c.a, u, c.ty, o);
                        const y = if (c.b == none)
                            try e.add(.{ .op = .splat, .ty = Ty.vec(c.ty, o.bytes), .from = c.ty, .a = try e.con(c.ty, c.imm) })
                        else
                            try operand(l, &e, map, c.b, u, c.ty, o);
                        const q = try ask(&w, &e, c.cc, c.ty, o.bytes, x, y);
                        m[u] = try chosen(l, &w, &e, map, &i, u, q.mask, q.not, o);
                        continue;
                    }
                    if (i.op == .mul and isPaired(l, v, o)) {
                        // Two rounds' numbers in one go; the second has nothing left to add.
                        if (u & 1 != 0) {
                            m[u] = try e.con(ty, 0);
                            continue;
                        }
                        const x = try sixteen(l, &w, &e, i.a, u, o);
                        const y = if (i.a == i.b) x else try sixteen(l, &w, &e, i.b, u, o);
                        m[u] = try w.two(.pairs, ty, x, y);
                        continue;
                    }
                    if (i.op == .mul and i.b == none and i.imm > 1) {
                        // By 2^n + 1 or 2^n: cheaper than a multiplication.
                        const x = try operand(l, &e, map, i.a, u, i.ty, o);
                        if (i.imm == 2 or i.imm == 3) {
                            m[u] = try w.two(.add, ty, x, x);
                            if (i.imm == 3) m[u] = try w.two(.add, ty, m[u], x);
                            continue;
                        }
                    }
                    const shift = i.op == .shl or i.op == .shr or i.op == .sar;
                    const y = if (shift)
                        none
                    else if (i.b == none)
                        try e.add(.{ .op = .splat, .ty = ty, .from = i.ty, .a = try e.con(i.ty, i.imm) })
                    else
                        try operand(l, &e, map, i.b, u, i.ty, o);
                    m[u] = try w.add(.{
                        .op = i.op,
                        .ty = ty,
                        .flags = i.flags,
                        .a = try operand(l, &e, map, i.a, u, i.ty, o),
                        .b = y,
                        .imm = if (shift or i.op == .fma) i.imm else 0,
                        .c = if (i.op == .fma) try operand(l, &e, map, i.c, u, i.ty, o) else none,
                    });
                }
                for (l.sums[0..l.ns], 0..) |q, n| if (q.op == v) {
                    for (0..unroll) |u| try w.set(parts[n][u], ty, m[u]);
                };
            },
        }
    }
    try e.goto(many);
    w.loc = loc;
    const vn = try w.two(.add, f.ptr, vi, try w.con(f.ptr, step));
    try w.set(vat, f.ptr, vn);
    try w.branch(try w.add(.{ .op = .icmp, .ty = f.ptr, .cc = .ne, .a = vn, .b = stop }), many, total, 2);

    // total
    e.b = total;
    try e.set(at, f.ptr, stop);
    for (l.sums[0..l.ns], sums[0..l.ns], 0..) |q, slot, k| {
        const d = f.insts[q.op];
        const ty = Ty.vec(d.ty, o.bytes);
        var x = try e.get(parts[k][0], ty);
        const best = if (d.op == .select) extreme(f, q.op) else null;
        for (1..unroll) |u| {
            const y = try e.get(parts[k][u], ty);
            x = if (best) |op| try better(&e, op, d.ty, ty, x, y, o) else try e.add(.{ .op = d.op, .ty = ty, .flags = d.flags, .a = x, .b = y });
        }
        var r = try e.get(slot, d.ty);
        for (0..@intCast(lanes)) |n| {
            const y = try e.add(.{ .op = .extract, .ty = d.ty, .from = ty, .a = x, .imm = @intCast(n) });
            r = if (best) |op|
                try e.add(.{ .op = .select, .ty = d.ty, .a = try e.add(.{ .op = .icmp, .ty = d.ty, .cc = sense(op), .a = r, .b = y }), .b = r, .c = y })
            else
                try e.add(.{ .op = d.op, .ty = d.ty, .flags = d.flags, .a = r, .b = y });
        }
        try e.set(slot, d.ty, r);
    }
    try e.goto(rest);
}

fn operand(l: *const Loop, e: *Out, map: []const [max_unroll]V, x: V, u: usize, ty: Ty, o: Options) Error!V {
    if (l.at(x)) |k| if (l.f.insts[x].op != .iconst and l.f.insts[x].op != .slot) return map[k][u];
    return e.add(.{ .op = .splat, .ty = Ty.vec(ty, o.bytes), .from = ty, .a = try e.outer(l, x) });
}

/// The numbers that `x` makes longer, of the parts `u` and `u + 1`, with 16 bits each.
fn sixteen(l: *const Loop, w: *Out, e: *Out, x: V, u: usize, o: Options) Error!V {
    const f = l.f;
    const d = f.insts[x];
    const i = f.insts[d.a];
    const a = for (l.acc[0..l.na]) |a| {
        if (a.v == d.a) break a;
    } else unreachable;
    const ty = Ty.vec(.i16, o.bytes);
    // Of one part, and of both.
    const width = @divExact(@as(i64, o.bytes) * i.ty.size(), 4);
    const part: Ty = if (i.ty == .i16) ty else if (2 * width == 8) .f64 else .v4i32;
    const vi = w.index;
    const r = try w.add(.{
        .op = .load,
        .ty = part,
        .a = if (a.base == none) vi else try e.outer(l, a.base),
        .b = if (a.base == none) none else vi,
        .scale = if (a.base == none) 0 else i.scale,
        .imm = i.imm + @as(i64, @intCast(u)) * width,
    });
    return if (i.ty == .i16) r else w.add(.{ .op = .lengthen, .ty = ty, .from = .i8, .a = r, .imm = @intFromBool(d.op == .sext) });
}

/// What the `select` or `zext` `i` gives where the mask says so.
fn chosen(l: *const Loop, w: *Out, e: *Out, map: []const [max_unroll]V, i: *const Inst, u: usize, m: V, not: bool, o: Options) Error!V {
    const ty = Ty.vec(i.ty, o.bytes);
    const yes = if (i.op == .zext) try splatOf(e, i.ty, o.bytes, 1) else try operand(l, e, map, i.b, u, i.ty, o);
    const no = if (i.op == .zext) try e.con(ty, 0) else try operand(l, e, map, i.c, u, i.ty, o);
    return w.add(.{ .op = .blend, .ty = ty, .a = m, .b = if (not) no else yes, .c = if (not) yes else no });
}
/// A short load, or a value of its type that does not change, with the length of the others.
fn longer(l: *const Loop, w: *Out, e: *Out, map: []const [max_unroll]V, x: V, u: usize, from: Ty, sign: bool, o: Options) Error!V {
    const ty = Ty.vec(l.elem, o.bytes);
    if (l.isShort(x)) return w.add(.{ .op = .lengthen, .ty = ty, .from = from, .a = map[l.at(x).?][u], .imm = @intFromBool(sign) });
    const y = try e.add(.{ .op = if (sign) .sext else .zext, .ty = l.elem, .from = from, .a = try e.outer(l, x) });
    return e.add(.{ .op = .splat, .ty = ty, .from = l.elem, .a = y });
}
fn splatOf(e: *Out, ty: Ty, bytes: u8, x: i64) Error!V {
    return e.add(.{ .op = .splat, .ty = Ty.vec(ty, bytes), .from = ty, .a = try e.con(ty, ir.signExtend(x, ty.bits())) });
}
/// The comparison that `op`'s first operand wins.
fn sense(op: ir.Op) ir.Cc {
    return switch (op) {
        .smin => .slt,
        .smax => .sgt,
        .umin => .ult,
        else => .ugt,
    };
}
/// The better lanes of two vectors, for any size of element.
fn better(e: *Out, op: ir.Op, elem: Ty, ty: Ty, x: V, y: V, o: Options) Error!V {
    if (elem.size() < 4 or (elem == .i32 and o.mul32)) return e.two(op, ty, x, y);
    const q = try ask(e, e, sense(op), elem, o.bytes, x, y);
    return e.add(.{ .op = .blend, .ty = ty, .a = q.mask, .b = if (q.not) y else x, .c = if (q.not) x else y });
}
/// A mask for `x cc y`, or for its opposite (`not`). Constants go to `e`.
fn ask(w: *Out, e: *Out, cc: ir.Cc, elem: Ty, bytes: u8, x0: V, y0: V) Error!struct { mask: V, not: bool } {
    const ty = Ty.vec(elem, bytes);
    var x = x0;
    var y = y0;
    var to = cc;
    var not = false;
    if (elem.isInt()) {
        if (cc != .eq and cc != .ne and !cc.isSigned()) {
            // The same order with the upper half below zero.
            const top = try splatOf(e, elem, bytes, @as(i64, 1) << @intCast(elem.bits() - 1));
            x = try w.two(.xor, ty, x, top);
            y = try w.two(.xor, ty, y, top);
        }
        switch (cc) {
            .eq => {},
            .ne => {
                to = .eq;
                not = true;
            },
            .sgt, .ugt => to = .sgt,
            .sle, .ule => {
                to = .sgt;
                not = true;
            },
            .slt, .sge, .ult, .uge => {
                std.mem.swap(V, &x, &y);
                to = .sgt;
                not = cc == .sge or cc == .uge;
            },
        }
    } else switch (cc) {
        .eq, .ult, .ule => {},
        .ne => {
            to = .eq;
            not = true;
        },
        .ugt, .uge => {
            std.mem.swap(V, &x, &y);
            to = cc.swap();
        },
        else => return error.Unsupported,
    }
    return .{ .mask = try w.add(.{ .op = .mask, .ty = ty, .cc = to, .a = x, .b = y }), .not = not };
}
