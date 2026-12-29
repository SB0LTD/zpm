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
};

const max_insts = 48;
const max_unroll = 4;

const Kind = enum { index, next, cond, end, sum, load, store, op };
const Access = struct { v: V, base: V, off: i64, write: bool };

const Loop = struct {
    f: *Func,
    b: B,
    pre: B = none,
    v: [max_insts]V = undefined,
    kind: [max_insts]Kind = undefined,
    n: usize = 0,
    index: V = none,
    next: V = none,
    limit: V = none, // or limit_imm
    limit_imm: i64 = 0,
    start: V = none,
    elem: Ty = .void, // an integer of the elements' size
    acc: [16]Access = undefined,
    na: usize = 0,
    sums: [4]struct { phi: V, op: V } = undefined,
    ns: usize = 0,

    fn at(l: *const Loop, x: V) ?usize {
        for (l.v[0..l.n], 0..) |y, i| if (x == y) return i;
        return null;
    }
    fn fixed(l: *const Loop, x: V) bool {
        return l.f.insts[x].block != l.b;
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
    const nb = f.nb;
    for (0..nb) |i| {
        const b: B = @intCast(i);
        if (f.blocks[b].order == none or b == 0) continue;
        if (f.blocks[b].succ[0] != b and f.blocks[b].succ[1] != b) continue;
        var l: Loop = .{ .f = f, .b = b };
        if (!understand(&l, o)) continue;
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
    if (cc != .ult and cc != .ne) return false;
    l.limit = y;
    l.next = x;
    const nx = &f.insts[x];
    if (nx.block != b or nx.op != .add or nx.b != none or nx.imm != 1) return false;
    l.index = nx.a;
    const ix = &f.insts[l.index];
    if (ix.op != .phi or ix.block != b or f.inputs(l.index)[1 - in] != l.next) return false;
    l.start = f.inputs(l.index)[in];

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
                    else => return false,
                }
                if (i.ty.size() < 4 or d.b == none or d.ty != i.ty) return false;
                if ((d.a == w) == (d.b == w)) return false;
                l.sums[l.ns] = .{ .phi = w, .op = r };
                l.ns += 1;
                k.* = .sum;
            },
            .load, .store => {
                if (i.flags.@"volatile" or !l.sized(i.ty) or l.na == l.acc.len) return false;
                var base = i.a;
                var idx = i.b;
                if (idx == none) return false;
                if (i.scale == 0 and base == l.index) std.mem.swap(V, &base, &idx);
                if (idx != l.index or (@as(u32, 1) << @intCast(i.scale)) != i.ty.size()) return false;
                // A stack address may be written down in the loop itself.
                if (!l.fixed(base) and f.insts[base].op != .slot) return false;
                l.acc[l.na] = .{ .v = w, .base = base, .off = i.imm, .write = i.op == .store };
                l.na += 1;
                k.* = if (i.op == .load) .load else .store;
                if (i.op == .store and !(l.fixed(i.c) or l_in(l, i.c))) return false;
            },
            .slot => k.* = .op,
            .iconst => k.* = .op,
            .add, .sub, .@"and", .@"or", .xor => {
                if (!l.sized(i.ty)) return false;
                k.* = .op;
            },
            .mul => {
                if (!l.sized(i.ty) or !(i.ty == .i16 or (i.ty == .i32 and o.mul32))) return false;
                k.* = .op;
            },
            .fadd, .fsub, .fmul, .fdiv, .fma, .fmin, .fmax => {
                if (!l.sized(i.ty)) return false;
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
    // The index serves addresses only; a sum's steps are seen by nobody inside.
    for (l.v[0..l.n], l.kind[0..l.n]) |w, k| {
        var n: u32 = 0;
        while (f.operand(w, n)) |p| : (n += 1) {
            if (p.* == none) continue;
            if (p.* == l.index and k != .next and !(k == .load and n < 2) and !(k == .store and n < 2)) return false;
            if (p.* == l.next and k != .cond and k != .index) return false;
            for (l.sums[0..l.ns]) |q| {
                if (p.* == q.phi and w != q.op) return false;
                if (p.* == q.op and w != q.phi) return false;
            }
        }
    }
    // Same base, another offset: a step may read what the step before wrote.
    for (l.acc[0..l.na]) |*x1| for (l.acc[0..l.na]) |*x2| {
        if (!x1.write or x1 == x2) continue;
        if (sameBase(f, x1.base, x2.base)) |d| if (x1.off +% d != x2.off) return false;
    };
    return true;
}
fn l_in(l: *const Loop, x: V) bool {
    return x != none and l.f.insts[x].block == l.b;
}
/// How far base `x` is ahead of base `y`, when that is known.
fn sameBase(f: *const Func, x: V, y: V) ?i64 {
    if (x == y) return 0;
    const p = &f.insts[x];
    const q = &f.insts[y];
    if ((p.op == .slot or p.op == .sym) and p.op == q.op and p.aux == q.aux) return p.imm -% q.imm;
    return null;
}
fn apart(f: *const Func, x: V, y: V) bool {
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
    for (l.kind[0..l.n]) |k| work += @intFromBool(k == .load or k == .op);
    const unroll: usize = if (work <= 5) 4 else if (work <= 10) 2 else 1;
    const step = lanes * @as(i64, @intCast(unroll));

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
    if ((f.constOf(l.start) orelse 1) != 0) {
        const c = try e.add(.{ .op = .icmp, .ty = f.ptr, .cc = .ult, .a = l.start, .b = limit });
        ok = try e.two(.@"and", .i8, ok, c);
    }
    const sh = try e.con(f.ptr, @ctz(@as(u64, @intCast(size))));
    var lo: V = none;
    var hi: V = none;
    for (l.acc[0..l.na], 0..) |x, i| {
        if (!x.write) continue;
        other: for (l.acc[0..l.na], 0..) |y, j| {
            if (sameBase(f, x.base, y.base) != null or apart(f, x.base, y.base)) continue;
            if (y.write and j < i) continue;
            // Once for each pair of places.
            for (l.acc[0..j]) |z| if (z.base == y.base and z.off == y.off and z.write == y.write) continue :other;
            for (l.acc[0..i]) |z| if (z.write and z.base == x.base and z.off == x.off) continue :other;
            if (lo == none) {
                lo = try e.two(.shl, f.ptr, l.start, sh);
                hi = try e.two(.shl, f.ptr, limit, sh);
            }
            const xb = try e.two(.add, f.ptr, try e.outer(l, x.base), try e.con(f.ptr, x.off));
            const yb = try e.two(.add, f.ptr, try e.outer(l, y.base), try e.con(f.ptr, y.off));
            const c1 = try e.add(.{ .op = .icmp, .ty = f.ptr, .cc = .ule, .a = try e.two(.add, f.ptr, xb, hi), .b = try e.two(.add, f.ptr, yb, lo) });
            const c2 = try e.add(.{ .op = .icmp, .ty = f.ptr, .cc = .ule, .a = try e.two(.add, f.ptr, yb, hi), .b = try e.two(.add, f.ptr, xb, lo) });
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
        const id = if (idle == 0) try e.con(ty, 0) else try e.add(.{ .op = .splat, .ty = ty, .from = d.ty, .a = try e.con(d.ty, idle) });
        for (0..unroll) |u| {
            parts[k][u] = try f.newSlot(o.bytes, @intCast(@ctz(o.bytes)));
            try e.set(parts[k][u], ty, id);
        }
    }

    // many
    var w: Out = .{ .f = f, .b = many, .loc = loc };
    const vi = try w.get(vat, f.ptr);
    const map = try s.take([max_unroll]V, l.n);
    for (l.v[0..l.n], l.kind[0..l.n], map) |v, k, *m| {
        const i = f.insts[v];
        w.loc = i.loc;
        const ty = if (i.ty == .void or i.ty.isVec()) Ty.void else Ty.vec(i.ty, o.bytes);
        switch (k) {
            .index, .next, .cond, .end => {},
            .sum => for (l.sums[0..l.ns], 0..) |q, n| if (q.phi == v) {
                for (0..unroll) |u| m[u] = try w.get(parts[n][u], ty);
            },
            .load, .store => {
                const x = for (l.acc[0..l.na]) |x| {
                    if (x.v == v) break x;
                } else unreachable;
                const base = try e.outer(l, x.base);
                for (0..unroll) |u| {
                    m[u] = try w.add(.{
                        .op = i.op,
                        .ty = ty,
                        .a = base,
                        .b = vi,
                        .scale = i.scale,
                        .imm = i.imm + @as(i64, @intCast(u)) * o.bytes,
                        .c = if (k == .store) try operand(l, &e, map, i.c, u, i.ty, o) else none,
                    });
                }
            },
            .op => {
                if (i.op == .iconst or i.op == .slot) continue;
                for (0..unroll) |u| {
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
                        .imm = if (shift) i.imm else 0,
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
        for (1..unroll) |u| x = try e.add(.{ .op = d.op, .ty = ty, .flags = d.flags, .a = x, .b = try e.get(parts[k][u], ty) });
        var r = try e.get(slot, d.ty);
        for (0..@intCast(lanes)) |n| {
            const y = try e.add(.{ .op = .extract, .ty = d.ty, .from = ty, .a = x, .imm = @intCast(n) });
            r = try e.add(.{ .op = d.op, .ty = d.ty, .flags = d.flags, .a = r, .b = y });
        }
        try e.set(slot, d.ty, r);
    }
    try e.goto(rest);
}

fn operand(l: *const Loop, e: *Out, map: []const [max_unroll]V, x: V, u: usize, ty: Ty, o: Options) Error!V {
    if (l.at(x)) |k| if (l.f.insts[x].op != .iconst and l.f.insts[x].op != .slot) return map[k][u];
    return e.add(.{ .op = .splat, .ty = Ty.vec(ty, o.bytes), .from = ty, .a = try e.outer(l, x) });
}
