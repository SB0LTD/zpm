//! Loops that walk with pointers get one counter for all of them, for `vector.run`:
//!
//!     while (n--) *d++ = *s++;          for i to n: d[i] = s[i]
//!     for (p = b; p != e; p++) *p       the pointer p itself counts, by the size of an element
//!
//! A pointer q that moves k bytes while the counter m moves k >> s is q0 - (m0 << s) + (m << s),
//! modulo 2^64 like the machine's addresses. The loop is one block. If the vectorizer still does
//! not want it, `undo` puts back what was there: for one element at a time pointers are as good.

const std = @import("std");
const ir = @import("ir.sig");
const variables = @import("variables.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Inst = ir.Inst;
const V = ir.V;
const B = ir.B;
const none = ir.none;

const max_insts = 48;
const max_new = 16;

pub const Undo = struct {
    b: B,
    first: V,
    last: V,
    v: [max_insts]V = undefined,
    old: [max_insts]Inst = undefined,
    n: usize = 0,
    /// In front of the loop.
    new: [max_new]V = undefined,
    nn: usize = 0,
    /// Instructions and words there were.
    insts: u32,
    extra: u32,

    fn before(u: *Undo, f: *Func, at: V, i: Inst) Error!V {
        if (u.nn == max_new) return error.NoSpace;
        const v = try f.before(at, i);
        u.new[u.nn] = v;
        u.nn += 1;
        return v;
    }
};

/// Which values are used in another block than their own.
pub fn outside(f: *const Func, s: *Scratch) Error![]bool {
    const out = try s.fill(bool, f.insts.len, false);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* != none and f.insts[p.*].block != b) out[p.*] = true;
            }
        }
    }
    return out;
}

const Walk = struct { phi: V, next: V, by: i64 };

/// Changes the loop `b`, whose only other way in is from `pre`. null: there is nothing to do.
pub fn run(f: *Func, b: B, pre: B, out: []const bool) Error!?Undo {
    if (f.ptr != .i64 or f.insts[f.term(pre)].op == .invoke) return null;
    if (f.insts.len - f.n < 64 or f.extra.len - f.ne < 8) return null;
    const blk = &f.blocks[b];
    const in: usize = if (f.preds(b)[0] == pre) 0 else 1;
    var u: Undo = .{ .b = b, .first = blk.first, .last = blk.last, .insts = f.n, .extra = f.ne };
    var list: [8]Walk = undefined;
    var n: usize = 0;
    var v = blk.first;
    while (v != none) : (v = f.insts[v].next) {
        if (u.n == max_insts) return null;
        u.v[u.n] = v;
        u.old[u.n] = f.insts[v];
        u.n += 1;
        const i = &f.insts[v];
        if (i.op != .phi or (i.ty != .i64 and i.ty != .i32) or n == list.len) continue;
        const y = f.inputs(v)[1 - in];
        const d = &f.insts[y];
        if (d.op != .add or d.a != v or d.b != none or d.block != b or d.imm == 0) continue;
        list[n] = .{ .phi = v, .next = y, .by = d.imm };
        n += 1;
    }
    if (n == 0) return null;
    const at = f.term(pre);
    const t = &f.insts[f.term(b)];
    if (t.op != .cbr or t.a == none) return null;
    const c = &f.insts[t.a];
    if (c.op != .icmp or (c.ty != .i64 and c.ty != .i32) or c.block != b) return null;
    var main: ?usize = null;
    for (list[0..n], 0..) |w, k| if (c.a == w.next or (c.a == w.phi and w.by == -1)) {
        main = k;
    };
    const m0 = main orelse return null;
    var any = false;
    if (list[m0].by == -1) {
        // Down to an end: as many rounds up from 0.
        const w = list[m0];
        const cc = if (blk.succ[0] == b) c.cc else c.cc.invert();
        if (out[w.phi] or out[w.next] or !alone(f, b, w, t.a)) return null;
        var end: i64 = 0;
        var fixed: V = none;
        if (c.b == none) {
            end = c.imm;
        } else if (f.insts[c.b].block == b) {
            end = f.constOf(c.b) orelse return null;
        } else fixed = c.b;
        const n0 = f.inputs(w.phi)[in];
        var count: V = undefined;
        if (cc == .ne) {
            // The rounds after the first one, in the counter's own width.
            count = if (fixed != none) try u.before(f, at, .{ .op = .sub, .ty = c.ty, .a = n0, .b = fixed }) else n0;
            const less: i64 = if (c.a == w.next) 1 else 0;
            const by = ir.signExtend(0 -% end -% less, c.ty.bits());
            if (by != 0) count = try u.before(f, at, .{ .op = .add, .ty = c.ty, .a = count, .b = try u.before(f, at, .{ .op = .iconst, .ty = c.ty, .imm = by }) });
            if (c.ty == .i32) count = try u.before(f, at, .{ .op = .zext, .ty = .i64, .from = .i32, .a = count });
            count = try u.before(f, at, .{ .op = .add, .ty = .i64, .a = count, .imm = 1 });
            c.cc = .ne;
        } else {
            if (cc != .sgt or c.a != w.next or fixed != none or end != 0 or !f.insts[w.next].flags.nsw) return null;
            count = n0;
            if (c.ty == .i32) count = try u.before(f, at, .{ .op = .sext, .ty = .i64, .from = .i32, .a = count });
            c.cc = .slt;
        }
        if (blk.succ[0] != b) c.cc = c.cc.invert();
        const zero = try u.before(f, at, .{ .op = .iconst, .ty = .i64, .imm = 0 });
        const words = f.ne;
        f.ne += 2;
        f.extra[words + in] = zero;
        f.extra[words + 1 - in] = w.next;
        // The same instructions count up from now on: they are not the source's variable any more.
        variables.lost(f, w.phi);
        variables.lost(f, w.next);
        f.insts[w.phi].aux = words;
        f.insts[w.phi].ty = .i64;
        const d = &f.insts[w.next];
        d.ty = .i64;
        d.imm = 1;
        d.flags = .{};
        if (f.insts[t.a].prev != w.next) {
            f.unlink(w.next);
            f.linkBefore(t.a, w.next);
        }
        c.ty = .i64;
        c.a = w.next;
        c.b = count;
        c.imm = 0;
        list[m0].by = 1;
        any = true;
    } else if (c.ty != .i64) return null;
    const m = list[m0];
    if (m.by != 1 and m.by != 2 and m.by != 4 and m.by != 8) {
        undo(f, &u);
        return null;
    }
    const start = f.inputs(m.phi)[in];
    for (list[0..n], 0..) |q, k| {
        if (k == m0 or f.insts[q.phi].ty != .i64 or q.by <= 0 or @rem(q.by, m.by) != 0) continue;
        const ratio = @divExact(q.by, m.by);
        if (ratio != 1 and ratio != 2 and ratio != 4 and ratio != 8) continue;
        if (out[q.phi] or out[q.next] or !addresses(f, b, q)) continue;
        if (u.nn + 2 > max_new) break;
        const s: u8 = @ctz(@as(u8, @intCast(ratio)));
        var base = f.inputs(q.phi)[in];
        if ((f.constOf(start) orelse 1) != 0) {
            const far = if (s == 0) start else try u.before(f, at, .{ .op = .shl, .ty = .i64, .a = start, .imm = s });
            base = try u.before(f, at, .{ .op = .sub, .ty = .i64, .a = base, .b = far });
        }
        v = blk.first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if ((i.op != .load and i.op != .store) or (i.a != q.phi and i.a != q.next)) continue;
            if (i.a == q.next) i.imm += q.by;
            i.a = base;
            i.b = m.phi;
            i.scale = s;
        }
        f.remove(q.next);
        f.remove(q.phi);
        any = true;
    }
    return if (any) u else null;
}

/// Only `cond` and the walk itself use the counter.
fn alone(f: *const Func, b: B, w: Walk, cond: V) bool {
    var v = f.blocks[b].first;
    while (v != none) : (v = f.insts[v].next) {
        var k: u32 = 0;
        while (f.operand(v, k)) |p| : (k += 1) {
            if (p.* == w.phi and v != w.next and v != cond) return false;
            if (p.* == w.next and v != w.phi and v != cond) return false;
        }
    }
    return true;
}
/// The pointer is an address of loads and stores and nothing else.
fn addresses(f: *const Func, b: B, w: Walk) bool {
    var v = f.blocks[b].first;
    while (v != none) : (v = f.insts[v].next) {
        const i = &f.insts[v];
        var k: u32 = 0;
        while (f.operand(v, k)) |p| : (k += 1) {
            if (p.* != w.phi and p.* != w.next) continue;
            if ((v == w.next and p.* == w.phi) or (v == w.phi and p.* == w.next)) continue;
            if ((i.op != .load and i.op != .store) or k != 0 or i.b != none) return false;
            if (@abs(i.imm) > 1 << 30) return false;
        }
    }
    return true;
}

pub fn undo(f: *Func, u: *const Undo) void {
    for (u.v[0..u.n], u.old[0..u.n]) |v, i| {
        f.insts[v] = i;
        variables.found(f, v);
    }
    f.blocks[u.b].first = u.first;
    f.blocks[u.b].last = u.last;
    var k = u.nn;
    while (k > 0) {
        k -= 1;
        f.remove(u.new[k]);
    }
    f.n = u.insts;
    f.ne = u.extra;
}
