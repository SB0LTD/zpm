//! Scalar optimization over SSA: constant folding and algebra, one computation per value
//! (global value numbering over the dominator tree), loads answered by earlier loads and
//! stores, branches that are already decided, short-circuit chains, and dead code.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Inst = ir.Inst;
const Op = ir.Op;
const Cc = ir.Cc;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// A memory-changing instruction, and what came before it. Without one: where ways meet at the
/// start of `block`, `up` is the state before they parted. Unknown memory has neither.
const Mem = struct {
    v: V = none,
    up: u32 = none,
    block: B = none,
    /// Of a loop: what it writes, `writes[first..][0..n]`.
    first: u32 = 0,
    n: u32 = 0,
};
/// A loop that writes more often is unknown memory.
const max_writes = 12;

const Pass = struct {
    f: *Func,
    repl: []V,
    table: []V,
    chain: []V,
    mem: []Mem,
    nm: u32 = 1, // node 0: unknown memory
    writes: []V,
    nw: u32 = 0,
    /// Memory state at the end of each block, and at each load (by instruction).
    out: []u32,
    at_load: []u32,
    escaped: []bool,
    now: u32 = 0,

    fn find(p: *Pass, v0: V) V {
        var v = v0;
        if (v == none) return v;
        while (p.repl[v] != none) v = p.repl[v];
        return v;
    }

    /// Memory at the start of a block that is reached in several ways.
    fn meet(p: *Pass, b: B) Mem {
        const f = p.f;
        if (b == 0 or f.blocks[b].npreds == 0) return .{};
        var m: Mem = .{ .block = b, .up = p.out[f.blocks[b].idom], .first = p.nw };
        var loop = false;
        for (f.preds(b)) |x| if (f.blocks[x].order >= f.blocks[b].order) {
            if (!f.dominates(b, x)) return .{};
            loop = true;
        };
        if (!loop) return m;
        if (f.blocks[b].header != b) return .{};
        for (f.rpo[f.blocks[b].order..f.nr]) |x| {
            if (!cfg.inLoop(f, b, x)) continue;
            var v = f.blocks[x].first;
            while (v != none) : (v = f.insts[v].next) {
                // What was replaced in front of the loop: `clobbers` has to see the address itself.
                var k: u32 = 0;
                while (f.operand(v, k)) |y| : (k += 1) y.* = p.find(y.*);
                switch (f.insts[v].op) {
                    .store, .memcpy, .memmove, .memset => {
                        if (m.n == max_writes) return .{};
                        p.writes[m.first + m.n] = v;
                        m.n += 1;
                    },
                    // Only a slot nobody else knows survives those.
                    else => |op| if (op == .call or op.isAtomic()) {
                        if (m.n == max_writes) return .{};
                        p.writes[m.first + m.n] = v;
                        m.n += 1;
                    },
                }
            }
        }
        p.nw += m.n;
        return m;
    }
    /// Whether nothing between `from` and the earlier state `to` can change the bytes of `r`.
    fn untouched(p: *Pass, from: u32, to: u32, r: Range, left: *u32) bool {
        var node = from;
        while (node != to) {
            if (left.* == 0) return false;
            left.* -= 1;
            const m = p.mem[node];
            if (m.v != none) {
                if (clobbers(p.f, p.escaped, m.v, r) != .no) return false;
            } else if (!p.across(m, r, left)) return false;
            node = m.up;
        }
        return true;
    }
    /// The same from the start of a block where ways meet to where they parted. An address of
    /// another round of a loop is no danger: what is found before the loop was computed there.
    fn across(p: *Pass, m: Mem, r: Range, left: *u32) bool {
        const f = p.f;
        if (m.block == none) return false;
        for (p.writes[m.first..][0..m.n]) |w| if (clobbers(f, p.escaped, w, r) != .no) return false;
        for (f.preds(m.block)) |x| {
            if (f.blocks[x].order >= f.blocks[m.block].order) continue;
            if (!p.untouched(p.out[x], m.up, r, left)) return false;
        }
        return true;
    }
};

/// One round. Needs cfg.analyze; the graph may need it again when the result is true.
pub fn run(f: *Func, s: *Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    var tbits: u5 = 8;
    while ((@as(usize, 1) << tbits) < f.n and tbits < 20) tbits += 1;
    var stores: usize = 2;
    for (f.insts[0..f.n]) |*i| if (i.op.hasEffect()) {
        stores += 1;
    };
    var headers: usize = 0;
    for (f.rpo[0..f.nr]) |b| headers += @intFromBool(f.blocks[b].header == b);
    var p: Pass = .{
        .f = f,
        .repl = try s.fill(V, f.insts.len, none),
        .table = try s.fill(V, @as(usize, 1) << tbits, none),
        .chain = try s.fill(V, f.insts.len, none),
        .mem = try s.take(Mem, stores + f.nb),
        .writes = try s.take(V, headers * max_writes),
        .out = try s.fill(u32, f.nb, 0),
        .at_load = try s.fill(u32, f.insts.len, 0),
        .escaped = try s.fill(bool, f.ns + 1, false),
    };
    p.mem[0] = .{};
    escapes(f, p.escaped);
    var changed = false;
    for (f.rpo[0..f.nr]) |b| {
        const preds = f.preds(b);
        if (preds.len == 1 and f.blocks[preds[0]].order < f.blocks[b].order) {
            p.now = p.out[preds[0]];
        } else {
            p.mem[p.nm] = p.meet(b);
            p.now = p.nm;
            p.nm += 1;
        }
        var v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            var k: u32 = 0;
            while (f.operand(v, k)) |x| : (k += 1) {
                x.* = p.find(x.*);
                // A choice that was made on the way here.
                if (x.* == none or f.insts[x.*].op != .select) continue;
                const d = f.insts[x.*];
                const at = if (f.insts[v].op == .phi) preds[k] else b;
                if (f.insts[d.a].op == .iconst or f.insts[x.*].block == at) continue;
                if (knownAt(f, at, d.a)) |truth| {
                    x.* = p.find(if (truth) d.b else d.c);
                    changed = true;
                }
            }
            if (try visitInst(&p, v)) changed = true;
            v = nx;
        }
        p.out[b] = p.now;
    }
    // Inputs of phis at loop headers were visited before their definitions.
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |x| : (k += 1) x.* = p.find(x.*);
        }
    }
    for (f.rpo[0..f.nr]) |b| {
        const t = f.term(b);
        if (f.insts[t].op == .table and f.succs(b).len == 1) {
            cfg.choose(f, b, 0);
            changed = true;
            continue;
        }
        if (f.insts[t].op == .table) if (f.constOf(f.insts[t].a)) |x| {
            const list = f.entries(t);
            const at: u64 = @bitCast(ir.zeroExtend(x, f.insts[t].ty.bits()));
            cfg.choose(f, b, if (at < list.len) list[@intCast(at)] else 0);
            changed = true;
            continue;
        };
        if (f.insts[t].op != .cbr) continue;
        if (decided(f, b)) |k| {
            cfg.decide(f, b, k);
            changed = true;
            continue;
        }
        // The program says that it never goes one of the ways.
        const to = f.blocks[b].succ;
        const never = [2]bool{ impossible(f, to[0]), impossible(f, to[1]) };
        if (never[0] != never[1]) {
            cfg.decide(f, b, @intFromBool(never[0]));
            changed = true;
        }
    }
    if (try dce(f, s)) changed = true;
    return changed;
}

fn impossible(f: *const Func, b: B) bool {
    const v = f.blocks[b].first;
    return f.insts[v].op == .unreach;
}

/// Slots whose address goes anywhere but into a load, a store or an address computation.
pub fn escapes(f: *const Func, out: []bool) void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* == none or f.insts[p.*].op != .slot) continue;
                switch (i.op) {
                    // As the index of another address it is not seen as what is touched (`alias`).
                    .load, .store => if (k != 0) {
                        out[f.insts[p.*].aux] = true;
                    },
                    .memcpy, .memmove, .memset => {},
                    else => out[f.insts[p.*].aux] = true,
                }
            }
        }
    }
}

/// Which way the branch at the end of `b` goes, if that is known.
fn decided(f: *const Func, b: B) ?u1 {
    const t = &f.insts[f.term(b)];
    if (f.constOf(t.a)) |x| return if (x & 0xff != 0) 0 else 1;
    if (knownAt(f, b, t.a)) |x| return if (x) 0 else 1;
    return onlyOnce(f, b);
}

/// The branch at the end of `b` leaves its loop in the first round.
fn onlyOnce(f: *const Func, b: B) ?u1 {
    const h = f.blocks[b].header;
    if (h == none) return null;
    const out: u1 = for (f.blocks[b].succ, 0..) |x, k| {
        if (!@import("cfg.sig").inLoop(f, h, x)) break @intCast(k);
    } else return null;
    const c = &f.insts[f.insts[f.term(b)].a];
    if (c.op != .icmp or c.b != none or !c.ty.isInt()) return null;
    const d = &f.insts[c.a];
    var by: i64 = 0;
    var x = c.a;
    if (d.op == .add and d.b == none) {
        by = d.imm;
        x = d.a;
    }
    const i = &f.insts[x];
    if (i.op != .phi or i.block != h) return null;
    for (f.preds(h), f.inputs(x)) |p, y| {
        if (f.dominates(h, p)) {
            if (!f.dominates(b, p)) return null;
            continue;
        }
        const first = f.constOf(y) orelse return null;
        if (c.cc.eval(first +% by, c.imm, c.ty.bits()) != (out == 0)) return null;
    }
    return out;
}

/// Whether `cond` holds in `b`: a branch above on it, or on something that says it.
pub fn knownAt(f: *const Func, b: B, cond: V) ?bool {
    var x = b;
    for (0..12) |_| {
        const d = f.blocks[x].idom;
        if (d == x) return null;
        const preds = f.preds(x);
        if (preds.len == 1 and preds[0] == d) {
            const dt = &f.insts[f.term(d)];
            if (dt.op == .cbr and f.blocks[d].succ[0] != f.blocks[d].succ[1]) {
                const truth = f.blocks[d].succ[0] == x;
                if (dt.a == cond) return truth;
                if (dt.a != none) if (implied(f, dt.a, truth, cond)) |y| return y;
            }
        }
        x = d;
    }
    return null;
}

/// The same for who goes from `p` to `b`.
pub fn knownOn(f: *const Func, p: B, b: B, cond: V) ?bool {
    const t = &f.insts[f.term(p)];
    if (t.op == .cbr and f.blocks[p].succ[0] != f.blocks[p].succ[1]) {
        const truth = f.blocks[p].succ[0] == b;
        if (t.a == cond) return truth;
        if (t.a != none) if (implied(f, t.a, truth, cond)) |y| return y;
    }
    return knownAt(f, p, cond);
}

/// Given that `known` is `truth`, the value of `cond`.
fn implied(f: *const Func, known: V, truth: bool, cond: V) ?bool {
    const k = &f.insts[known];
    const c = &f.insts[cond];
    if (k.op != .icmp or c.op != .icmp or k.ty != c.ty or !k.ty.isInt()) return null;
    if (k.a != c.a) return null;
    const kc = if (truth) k.cc else k.cc.invert();
    if (k.b != none and k.b == c.b) {
        // Same operands: kc says which of <, =, > hold (signed or unsigned).
        const set = relation(kc);
        const want = relation(c.cc);
        if (kc != .eq and kc != .ne and c.cc != .eq and c.cc != .ne and kc.isSigned() != c.cc.isSigned()) return null;
        if (set & ~want == 0) return true;
        if (set & want == 0) return false;
        return null;
    }
    if (k.b != none or c.b != none) return null;
    // Both against constants.
    const bits = k.ty.bits();
    if (kc == .eq) return c.cc.eval(k.imm, c.imm, bits);
    if (kc == .ne) {
        if (ir.zeroExtend(k.imm, bits) == ir.zeroExtend(c.imm, bits)) {
            if (c.cc == .eq) return false;
            if (c.cc == .ne) return true;
        }
        return null;
    }
    // `kc` leaves a range from `lo` to `hi`, in its own order: the same answer at both ends of it
    // is the answer everywhere.
    const signed = kc.isSigned();
    if (c.cc != .eq and c.cc != .ne and c.cc.isSigned() != signed) return null;
    const s: u6 = @intCast(64 - bits);
    const least: i128 = if (signed) @as(i64, std.math.minInt(i64)) >> s else 0;
    const top: i128 = if (signed) @as(i64, std.math.maxInt(i64)) >> s else @as(u64, std.math.maxInt(u64)) >> s;
    const at = widest(k.imm, bits, signed);
    const lo: i128 = switch (kc) {
        .ugt, .sgt => at + 1,
        .uge, .sge => at,
        else => least,
    };
    const hi: i128 = switch (kc) {
        .ult, .slt => at - 1,
        .ule, .sle => at,
        else => top,
    };
    if (lo > hi) return null;
    const y = widest(c.imm, bits, signed);
    return switch (c.cc) {
        .eq, .ne => if (y < lo or y > hi) c.cc == .ne else if (lo == hi) c.cc == .eq else null,
        .ult, .slt => if (hi < y) true else if (lo >= y) false else null,
        .ule, .sle => if (hi <= y) true else if (lo > y) false else null,
        .ugt, .sgt => if (lo > y) true else if (hi <= y) false else null,
        .uge, .sge => if (lo >= y) true else if (hi < y) false else null,
    };
}
fn widest(x: i64, bits: u32, signed: bool) i128 {
    return if (signed) ir.signExtend(x, bits) else @as(u64, @bitCast(ir.zeroExtend(x, bits)));
}
/// bit 0: less, 1: equal, 2: greater
fn relation(c: Cc) u3 {
    return switch (c) {
        .eq => 2,
        .ne => 5,
        .slt, .ult => 1,
        .sle, .ule => 3,
        .sgt, .ugt => 4,
        .sge, .uge => 6,
    };
}

fn hash(i: *const Inst) u64 {
    var h: u64 = @as(u64, @backingInt(i.op)) | (@as(u64, @backingInt(i.ty)) << 8) |
        (@as(u64, @backingInt(i.cc)) << 16) | (@as(u64, i.scale) << 24) | (@as(u64, @backingInt(i.from)) << 32);
    inline for (.{ @as(u64, i.a), @as(u64, i.b), @as(u64, i.c), @as(u64, i.aux), @as(u64, @bitCast(i.imm)) }) |x| {
        h = (h ^ x) *% 0x9e3779b97f4a7c15;
        h ^= h >> 29;
    }
    return h;
}
fn same(x: *const Inst, y: *const Inst) bool {
    return x.op == y.op and x.ty == y.ty and x.cc == y.cc and x.scale == y.scale and x.from == y.from and
        x.a == y.a and x.b == y.b and x.c == y.c and x.aux == y.aux and x.imm == y.imm;
}

pub const Range = struct { base: V, index: V, scale: u8, off: i64, size: u32 };

/// The bytes a load or store touches, its base followed through constant offsets.
pub fn range(f: *const Func, v: V) Range {
    const i = &f.insts[v];
    var r: Range = .{ .base = i.a, .index = i.b, .scale = i.scale, .off = i.imm, .size = i.ty.size() };
    while (true) {
        const d = &f.insts[r.base];
        if (d.op == .add and d.b == none and d.ty == f.ptr) {
            r.off +%= d.imm;
            r.base = d.a;
        } else if (d.op == .lea and d.b == none) {
            r.off +%= d.imm;
            r.base = d.a;
        } else break;
    }
    return r;
}

pub const Alias = enum { no, may, must };

pub fn alias(f: *const Func, escaped: []const bool, x: Range, y: Range) Alias {
    const bx = &f.insts[x.base];
    const by = &f.insts[y.base];
    if (x.index == y.index and x.scale == y.scale) {
        const same_base = x.base == y.base or
            ((bx.op == .slot or bx.op == .sym) and bx.op == by.op and bx.aux == by.aux);
        if (same_base) {
            const ox = x.off +% (if (bx.op == .slot or bx.op == .sym) bx.imm else 0);
            const oy = y.off +% (if (by.op == .slot or by.op == .sym) by.imm else 0);
            if (ox == oy and x.size == y.size) return .must;
            if (ox +% x.size <= oy or oy +% y.size <= ox) return .no;
            return .may;
        }
    }
    if (bx.op == .slot and by.op == .slot) return if (bx.aux == by.aux) .may else .no;
    if (bx.op == .sym and by.op == .sym) return if (bx.aux == by.aux) .may else .no;
    // Replaced by another value, which may be any address, before what uses it was visited.
    if (bx.op == .nop or by.op == .nop) return .may;
    if ((bx.op == .slot and by.op == .sym) or (bx.op == .sym and by.op == .slot)) return .no;
    if (bx.op == .slot and !escaped[bx.aux]) return .no;
    if (by.op == .slot and !escaped[by.aux]) return .no;
    return .may;
}

/// Whether the memory-changing instruction `m` can change the bytes of `r`.
pub fn clobbers(f: *const Func, escaped: []const bool, m: V, r: Range) Alias {
    const i = &f.insts[m];
    switch (i.op) {
        .store => return alias(f, escaped, range(f, m), r),
        .memcpy, .memmove, .memset => {
            const n = f.constOf(i.c) orelse if (i.c == none) i.imm else return .may;
            if (n < 0 or n > 1 << 30) return .may;
            var w: Range = .{ .base = i.a, .index = none, .scale = 0, .off = 0, .size = @intCast(n) };
            const d = &f.insts[w.base];
            if (d.op == .add and d.b == none) {
                w.base = d.a;
                w.off = d.imm;
            }
            return if (alias(f, escaped, w, r) == .no) .no else .may;
        },
        else => {
            const b = &f.insts[r.base];
            return if (b.op == .slot and !escaped[b.aux]) .no else .may;
        },
    }
}

fn visitMemory(p: *Pass, v: V) Error!bool {
    const f = p.f;
    const i = &f.insts[v];
    if (i.op != .load) {
        p.mem[p.nm] = .{ .v = v, .up = p.now };
        p.now = p.nm;
        p.nm += 1;
        return false;
    }
    if (i.flags.@"volatile") {
        // Keeps its place among the others.
        return false;
    }
    p.at_load[v] = p.now;
    const h = hash(i) & (p.table.len - 1);
    // An earlier load of the same address, if nothing in between changed it.
    var c = p.table[h];
    var tries: u32 = 0;
    while (c != none and tries < 16) : ({
        c = p.chain[c];
        tries += 1;
    }) {
        const e = &f.insts[c];
        if (same(e, i) and !e.flags.@"volatile" and f.dominates(e.block, i.block)) break;
    } else c = none;
    const r = range(f, v);
    var node = p.now;
    var left: u32 = 100;
    for (0..48) |_| {
        if (c != none and p.at_load[c] == node) {
            return become(p, v, c);
        }
        const m = p.mem[node];
        if (m.v == none) {
            if (!p.across(m, r, &left)) break;
            node = m.up;
            continue;
        }
        const d = &f.insts[m.v];
        switch (clobbers(f, p.escaped, m.v, r)) {
            .no => {},
            .may => {
                if (try part(p, v, m.v, r)) return true;
                break;
            },
            .must => {
                if (d.flags.@"volatile") break;
                var x = p.find(d.c);
                if (f.typeOf(x) != i.ty) {
                    x = try f.before(v, .{ .op = .bitcast, .ty = i.ty, .from = f.typeOf(x), .a = x });
                }
                return become(p, v, x);
            },
        }
        node = m.up;
    }
    if (c != none and f.insts[c].flags.constant and i.flags.constant) {
        return become(p, v, c);
    }
    if (try through(p, v, r)) return true;
    p.chain[v] = p.table[h];
    p.table[h] = v;
    return false;
}

/// How far `r` begins behind `w`, when both are the same address but for a constant.
pub fn behind(f: *const Func, w: Range, r: Range) ?i64 {
    if (w.index != r.index or w.scale != r.scale) return null;
    const x = &f.insts[w.base];
    const y = &f.insts[r.base];
    const named = (x.op == .slot or x.op == .sym) and x.op == y.op and x.aux == y.aux;
    if (w.base != r.base and !named) return null;
    return if (named) (r.off +% y.imm) -% (w.off +% x.imm) else r.off -% w.off;
}

/// A load of some bytes of an integer that was stored whole.
fn part(p: *Pass, v: V, st: V, r: Range) Error!bool {
    const f = p.f;
    const d = &f.insts[st];
    if (d.op != .store or d.flags.@"volatile") return false;
    const w = range(f, st);
    const at = behind(f, w, r) orelse return false;
    if (at < 0 or at + r.size > w.size or w.size > 8) return false;
    var x = p.find(d.c);
    const from = f.typeOf(x);
    if (!from.isInt()) return false;
    const ty = f.insts[v].ty;
    const above = if (f.big) w.size - r.size - at else at;
    if (above != 0) x = try f.before(v, .{ .op = .shr, .ty = from, .a = x, .imm = 8 * above });
    const it = ir.Ty.int(ty.size());
    if (it == .void) return false;
    if (it != from) x = try f.before(v, .{ .op = .trunc, .ty = it, .from = from, .a = x });
    if (it != ty) x = try f.before(v, .{ .op = .bitcast, .ty = ty, .from = it, .a = x });
    return become(p, v, x);
}

/// A load of bytes that were all copied from one other place, piece by piece, is a load from
/// there while that place is unchanged.
fn through(p: *Pass, v: V, r: Range) Error!bool {
    const f = p.f;
    if (r.size > 32 or f.insts[r.base].op != .slot) return false;
    // A 32-bit processor's float loads want an aligned address, which copied integers do not promise.
    if (f.ptr == .i32 and f.insts[v].ty.isFloat()) return false;
    const all: u32 = @truncate((@as(u64, 1) << @intCast(r.size)) - 1);
    var have: u32 = 0;
    var loads: [32]V = undefined;
    var n: usize = 0;
    var src: Range = undefined;
    var node = p.now;
    for (0..64) |_| {
        if (have == all) break;
        const m = p.mem[node];
        if (m.v == none) return false;
        node = m.up;
        const d = &f.insts[m.v];
        if (d.op != .store) {
            if (clobbers(f, p.escaped, m.v, r) == .no) continue;
            return false;
        }
        const w = range(f, m.v);
        if (alias(f, p.escaped, w, r) == .no) continue;
        const at = behind(f, w, r) orelse return false;
        if (d.flags.@"volatile" or at < -32 or at > 32) return false;
        var bytes: u32 = 0;
        for (0..r.size) |k| {
            const q = at + @as(i64, @intCast(k));
            if (q >= 0 and q < w.size) bytes |= @as(u32, 1) << @intCast(k);
        }
        bytes &= ~have;
        if (bytes == 0) continue;
        // The piece may itself be a part of what a wider load brought.
        var l = p.find(d.c);
        var skip: i64 = 0;
        for (0..4) |_| {
            const x = &f.insts[l];
            switch (x.op) {
                .bitcast => if (x.ty.size() != x.from.size()) return false,
                .trunc => {},
                .shr => {
                    if (x.b != none or x.imm & 7 != 0 or !x.ty.isInt()) return false;
                    skip += x.imm >> 3;
                },
                else => break,
            }
            l = p.find(x.a);
        }
        const from = &f.insts[l];
        if (from.op != .load or from.flags.@"volatile" or from.from != .void or n == loads.len) return false;
        if (skip + w.size > from.ty.size()) return false;
        if (f.big) skip = from.ty.size() - w.size - skip;
        // What was aligned for the wide load is so for a part of it.
        if (f.strict and (from.ty.size() < r.size or @mod(at + skip, r.size) != 0)) return false;
        var q = range(f, l);
        q.off +%= at +% skip;
        q.size = r.size;
        if (n == 0) src = q else if (src.base != q.base or src.index != q.index or src.scale != q.scale or src.off != q.off) return false;
        loads[n] = l;
        n += 1;
        have |= bytes;
    }
    if (have != all or !fits(src.off)) return false;
    // Nothing has written there since the first of those loads.
    for (loads[0..n]) |l| {
        node = p.now;
        for (0..64) |_| {
            if (p.at_load[l] == node) break;
            const m = p.mem[node];
            if (m.v == none or clobbers(f, p.escaped, m.v, src) != .no) return false;
            node = m.up;
        } else return false;
    }
    const i = &f.insts[v];
    i.a = src.base;
    i.b = src.index;
    i.scale = src.scale;
    i.imm = src.off;
    i.flags = .{};
    // The next round looks at it again and may find this value loaded already.
    return true;
}

fn isPow2(x: i64) ?u6 {
    const u: u64 = @bitCast(x);
    return if (u != 0 and u & (u - 1) == 0) @intCast(@ctz(u)) else null;
}

/// Replaces `v` by the value `x`.
fn become(p: *Pass, v: V, x: V) bool {
    p.repl[v] = x;
    p.f.replaced(v, x);
    p.f.remove(v);
    return true;
}
fn becomeConst(p: *Pass, v: V, x: i64) bool {
    const i = &p.f.insts[v];
    const bits = i.ty.bits();
    i.op = .iconst;
    i.imm = if (i.ty.isInt()) ir.signExtend(x, bits) else x;
    i.a = none;
    i.b = none;
    i.c = none;
    i.aux = none;
    i.from = .void;
    i.cc = .eq;
    i.scale = 0;
    i.flags = .{};
    return true;
}
/// The right operand as a constant: an `iconst`, or `imm` when there is no operand.
fn rhs(f: *const Func, i: *const Inst) ?i64 {
    return if (i.b == none) i.imm else f.constOf(i.b);
}

pub fn foldInt(op: Op, x0: i64, y0: i64, bits: u32) ?i64 {
    const x = ir.signExtend(x0, bits);
    const y = ir.signExtend(y0, bits);
    const ux: u64 = @bitCast(ir.zeroExtend(x0, bits));
    const uy: u64 = @bitCast(ir.zeroExtend(y0, bits));
    return switch (op) {
        .add => x +% y,
        .sub => x -% y,
        .mul => x *% y,
        .@"and" => x & y,
        .@"or" => x | y,
        .xor => x ^ y,
        .shl => if (uy >= bits) null else @bitCast(ux << @intCast(uy)),
        .shr => if (uy >= bits) null else @bitCast(ux >> @intCast(uy)),
        .sar => if (uy >= bits) null else x >> @intCast(uy),
        .udiv => if (uy == 0) null else @bitCast(ux / uy),
        .urem => if (uy == 0) null else @bitCast(ux % uy),
        .sdiv => if (y == 0 or y == -1) null else @divTrunc(x, y),
        .srem => if (y == 0 or y == -1) null else @rem(x, y),
        else => null,
    };
}

fn step(p: *Pass, v: V) Error!bool {
    const f = p.f;
    const i = &f.insts[v];
    const bits = i.ty.bits();
    switch (i.op) {
        .copy => return become(p, v, i.a),
        .phi => {
            var only: V = none;
            for (f.inputs(v)) |x0| {
                const x = p.find(x0);
                if (x == v or x == only) continue;
                if (only != none) {
                    // Equal constants are one value.
                    const a = f.constOf(only);
                    if (a != null and f.constOf(x) != null and a.? == f.constOf(x).? and f.typeOf(only) == f.typeOf(x)) continue;
                    return false;
                }
                only = x;
            }
            if (only == none) return false;
            if (f.constOf(only)) |x| {
                // The constant may sit in a predecessor: make it again here.
                const ty = i.ty;
                const c = try f.make(.{ .op = .iconst, .ty = ty, .imm = x });
                f.linkFirst(0, c);
                return become(p, v, c);
            }
            if (!f.dominates(f.insts[only].block, i.block)) return false;
            return become(p, v, only);
        },
        .add, .sub, .mul, .@"and", .@"or", .xor, .shl, .shr, .sar, .udiv, .sdiv, .urem, .srem => {
            if (!i.ty.isInt()) return false;
            if (i.op.commutes() and i.b != none and f.constOf(i.a) != null and f.constOf(i.b) == null) std.mem.swap(V, &i.a, &i.b);
            if (rhs(f, i)) |y0| {
                const y = ir.signExtend(y0, bits);
                if (f.constOf(i.a)) |x| if (foldInt(i.op, x, y, bits)) |r| return becomeConst(p, v, r);
                switch (i.op) {
                    .udiv, .urem, .sdiv, .srem => if (try divByConst(p, v, y)) return true,
                    else => {},
                }
                // Constants that fit an instruction live in it.
                if (i.b != none and y >= std.math.minInt(i32) and y <= std.math.maxInt(i32)) {
                    i.b = none;
                    i.imm = y;
                    _ = try step(p, v);
                    return true;
                }
                if (i.b == none) switch (i.op) {
                    .add => {
                        if (y == 0) return become(p, v, i.a);
                        const d = &f.insts[i.a];
                        // ~x + 1 is -x.
                        if (y == 1 and d.op == .not) {
                            i.op = .neg;
                            i.a = d.a;
                            i.imm = 0;
                            i.flags = .{};
                            return true;
                        }
                        if (d.op == .add and d.b == none) {
                            const z = ir.signExtend(d.imm +% y, bits);
                            if (z >= std.math.minInt(i32) and z <= std.math.maxInt(i32)) {
                                i.a = d.a;
                                i.imm = z;
                                i.flags.nuw = false;
                                i.flags.nsw = i.flags.nsw and d.flags.nsw and (d.imm < 0) == (y < 0);
                                return true;
                            }
                        }
                        if (d.op == .slot and i.ty == f.ptr) {
                            const im = d.imm +% y;
                            const slot = d.aux;
                            i.op = .slot;
                            i.aux = slot;
                            i.imm = im;
                            i.a = none;
                            i.flags = .{};
                            return true;
                        }
                    },
                    .sub => {
                        if (y == std.math.minInt(i32)) return false;
                        i.op = .add;
                        i.imm = -y;
                        i.flags = .{ .nsw = i.flags.nsw };
                        _ = try step(p, v);
                        return true;
                    },
                    .mul => {
                        if (y == 0) return becomeConst(p, v, 0);
                        if (y == 1) return become(p, v, i.a);
                        if (isPow2(ir.zeroExtend(y, bits))) |n| {
                            i.op = .shl;
                            i.imm = n;
                            return true;
                        }
                    },
                    .@"and" => {
                        if (y == 0) return becomeConst(p, v, 0);
                        if (y == -1) return become(p, v, i.a);
                        const d = &f.insts[i.a];
                        if (d.op == .@"and" and d.b == none) {
                            i.a = d.a;
                            i.imm = y & d.imm;
                            return true;
                        }
                        if (try lowest(p, v)) return true;
                        // Bits that a zero-extension or a shift already cleared.
                        const known = knownZero(f, i.a, 0);
                        const keep: u64 = @bitCast(ir.zeroExtend(y, bits));
                        if (~keep & ~known & @as(u64, @bitCast(ir.zeroExtend(-1, bits))) == 0) return become(p, v, i.a);
                    },
                    .@"or", .xor => if (y == 0) return become(p, v, i.a),
                    .shl, .shr, .sar => {
                        if (y == 0) return become(p, v, i.a);
                        const d = &f.insts[i.a];
                        if (d.op == i.op and d.b == none and d.imm + y < bits and d.imm >= 0) {
                            i.a = d.a;
                            i.imm = d.imm + y;
                            return true;
                        }
                        if (i.op == .shl and try field(p, v)) return true;
                        if (i.op == .shr and y > 0 and y < bits) {
                            const all: u64 = @bitCast(ir.zeroExtend(-1, bits));
                            const up = all >> @intCast(y);
                            // What was put there by a shift.
                            if (d.op == .shl and d.b == none and d.imm == y) {
                                if (~knownZero(f, d.a, 0) & all & ~up == 0) return become(p, v, d.a);
                            }
                            // A small bit field: a mask, which fits an instruction everywhere, takes it out.
                            if (d.op == .shl and d.b == none and d.imm > 0 and d.imm <= y and up <= 2047) {
                                const from = d.a;
                                const less = y - d.imm;
                                const low = if (less == 0) from else try f.before(v, .{ .op = .shr, .ty = i.ty, .a = from, .imm = less });
                                const j = &f.insts[v];
                                j.op = .@"and";
                                j.a = low;
                                j.imm = ir.signExtend(@bitCast(up), bits);
                                j.flags = .{};
                                return true;
                            }
                            if (d.op == .@"or") {
                                const high = all & ~(@as(u64, @bitCast(ir.zeroExtend(-1, bits))) >> @intCast(bits - @as(u32, @intCast(y))));
                                if (~knownZero(f, d.a, 0) & high == 0) {
                                    if (rhs(f, d)) |k| return becomeConst(p, v, @bitCast(@as(u64, @bitCast(ir.zeroExtend(k, bits))) >> @intCast(y)));
                                    i.a = d.b;
                                    return true;
                                }
                                if (d.b != none and ~knownZero(f, d.b, 0) & high == 0) {
                                    i.a = d.a;
                                    return true;
                                }
                            }
                            if (~knownZero(f, i.a, 0) & all & ~((@as(u64, 1) << @intCast(y)) - 1) == 0) return becomeConst(p, v, 0);
                            // One of two numbers, whose upper parts are known.
                            if (d.op == .select) {
                                var part2: [2]i64 = undefined;
                                const both = for ([_]V{ d.b, d.c }, &part2) |w, *to| {
                                    if (f.constOf(w)) |k| {
                                        to.* = @bitCast(@as(u64, @bitCast(ir.zeroExtend(k, bits))) >> @intCast(y));
                                    } else if (~knownZero(f, w, 0) & all & ~((@as(u64, 1) << @intCast(y)) - 1) == 0) {
                                        to.* = 0;
                                    } else break false;
                                } else true;
                                if (both) {
                                    const w = i.*;
                                    const cond = d.a;
                                    const k1 = try f.before(v, .{ .op = .iconst, .ty = w.ty, .imm = ir.signExtend(part2[0], bits) });
                                    const k2 = try f.before(v, .{ .op = .iconst, .ty = w.ty, .imm = ir.signExtend(part2[1], bits) });
                                    const j = &f.insts[v];
                                    j.op = .select;
                                    j.a = cond;
                                    j.b = k1;
                                    j.c = k2;
                                    j.imm = 0;
                                    j.flags = .{};
                                    return true;
                                }
                            }
                        }
                    },
                    else => {},
                };
            } else if (i.op == .sub and apart(f, i.a, i.b) != null) {
                return becomeConst(p, v, apart(f, i.a, i.b).?);
            } else if (i.op == .sub and addend(f, i.a, i.b) != none) {
                return become(p, v, addend(f, i.a, i.b));
            } else if (i.a == i.b) switch (i.op) {
                .sub, .xor => return becomeConst(p, v, 0),
                .@"and", .@"or" => return become(p, v, i.a),
                else => {},
            };
            // x ^ 1 of a comparison is the opposite comparison.
            if (i.op == .xor and i.b == none and i.imm == 1) {
                const d = f.insts[i.a];
                if (d.op == .icmp and d.ty.isInt()) {
                    i.op = .icmp;
                    i.ty = d.ty;
                    i.cc = d.cc.invert();
                    i.a = d.a;
                    i.b = d.b;
                    i.imm = d.imm;
                    return true;
                }
            }
        },
        .mulhu => {
            if (!i.ty.isInt() or i.b == none) return false;
            if (f.constOf(i.a) != null and f.constOf(i.b) == null) std.mem.swap(V, &i.a, &i.b);
            const y: u64 = @bitCast(ir.zeroExtend(f.constOf(i.b) orelse return false, bits));
            if (y <= 1) return becomeConst(p, v, 0);
            if (isPow2(@bitCast(y))) |n| {
                i.op = .shr;
                i.b = none;
                i.imm = bits - n;
                return true;
            }
            if (f.constOf(i.a)) |x| if (bits == 64) return becomeConst(p, v, @bitCast(@as(u64, @truncate((@as(u128, @as(u64, @bitCast(x))) * y) >> 64))));
        },
        .neg => if (f.constOf(i.a)) |x| return becomeConst(p, v, 0 -% x),
        .not => if (f.constOf(i.a)) |x| return becomeConst(p, v, ~x),
        .icmp => {
            if (!i.ty.isInt()) return false;
            if (i.b != none and f.constOf(i.a) != null and f.constOf(i.b) == null) {
                std.mem.swap(V, &i.a, &i.b);
                i.cc = i.cc.swap();
            }
            if (rhs(f, i)) |y0| {
                const y = ir.signExtend(y0, bits);
                if (f.constOf(i.a)) |x| {
                    const r = i.cc.eval(x, y, bits);
                    i.ty = .i8;
                    return becomeConst(p, v, @intFromBool(r));
                }
                if (i.b != none and y >= std.math.minInt(i32) and y <= std.math.maxInt(i32)) {
                    i.b = none;
                    i.imm = y;
                    _ = try step(p, v);
                    return true;
                }
                if (i.b == none) {
                    const zero = ir.zeroExtend(y, bits) == 0;
                    if (zero and i.cc == .ult) {
                        i.ty = .i8;
                        return becomeConst(p, v, 0);
                    }
                    if (zero and i.cc == .uge) {
                        i.ty = .i8;
                        return becomeConst(p, v, 1);
                    }
                    if (zero and i.cc == .ugt) {
                        i.cc = .ne;
                        return true;
                    }
                    if (zero and i.cc == .ule) {
                        i.cc = .eq;
                        return true;
                    }
                    const d = f.insts[i.a];
                    if (zero and (i.cc == .eq or i.cc == .ne) and d.op == .@"or") if (rhs(f, &d)) |k| if (ir.zeroExtend(k, bits) != 0) {
                        const r = i.cc == .ne;
                        i.ty = .i8;
                        return becomeConst(p, v, @intFromBool(r));
                    };
                    // One of two constants against a third.
                    if (d.op == .select) if (f.constOf(d.b)) |x1| if (f.constOf(d.c)) |x2| {
                        const r1 = i.cc.eval(x1, y, bits);
                        if (r1 == i.cc.eval(x2, y, bits)) {
                            i.ty = .i8;
                            return becomeConst(p, v, @intFromBool(r1));
                        }
                        const by = f.insts[d.a].op;
                        if (by == .icmp or by == .fcmp) {
                            if (r1) return become(p, v, d.a);
                            i.* = .{ .op = .xor, .ty = .i8, .a = d.a, .imm = 1, .loc = i.loc, .block = i.block, .prev = i.prev, .next = i.next };
                            return true;
                        }
                    };
                    // (a <c> b) != 0, == 0
                    if ((i.cc == .ne or i.cc == .eq) and i.ty == .i8 and (d.op == .icmp or d.op == .fcmp) and (zero or y == 1)) {
                        const keep = (i.cc == .ne) == zero;
                        if (keep) return become(p, v, i.a);
                        if (d.op == .icmp and d.ty.isInt()) {
                            i.ty = d.ty;
                            i.cc = d.cc.invert();
                            i.a = d.a;
                            i.b = d.b;
                            i.imm = d.imm;
                            return true;
                        }
                    }
                    // A narrowed value that has nothing above: the same test of the wide one.
                    if (d.op == .trunc and d.from.isInt() and (!i.cc.isSigned())) {
                        const all: u64 = @bitCast(ir.zeroExtend(-1, d.from.bits()));
                        const low: u64 = @bitCast(ir.zeroExtend(-1, bits));
                        const to = ir.zeroExtend(y, bits);
                        if (fits(to) and ~knownZero(f, d.a, 0) & all & ~low == 0) {
                            i.ty = d.from;
                            i.a = d.a;
                            i.imm = to;
                            return true;
                        }
                    }
                    // A widened value against a constant that fits the narrow type.
                    if (d.op == .zext and !i.cc.isSigned()) {
                        const nb = d.from.bits();
                        if (y >= 0 and (nb == 64 or y < @as(i64, 1) << @intCast(@min(nb, 62))) and nb < bits) {
                            i.ty = d.from;
                            i.a = d.a;
                            i.imm = ir.signExtend(y, nb);
                            return true;
                        }
                    }
                }
            } else if ((i.cc == .eq or i.cc == .ne) and i.a != i.b and apart(f, i.a, i.b) != null) {
                const r = (ir.zeroExtend(apart(f, i.a, i.b).?, bits) == 0) == (i.cc == .eq);
                i.ty = .i8;
                return becomeConst(p, v, @intFromBool(r));
            } else if (i.a == i.b) {
                const r = i.cc.eval(0, 0, 8);
                i.ty = .i8;
                return becomeConst(p, v, @intFromBool(r));
            } else {
                const x = f.insts[i.a];
                const y = f.insts[i.b];
                if (x.op == y.op and x.from == y.from and
                    ((x.op == .zext and !i.cc.isSigned()) or (x.op == .sext and i.cc.isSigned()) or
                        ((x.op == .zext or x.op == .sext) and (i.cc == .eq or i.cc == .ne))))
                {
                    i.ty = x.from;
                    i.a = x.a;
                    i.b = y.a;
                    return true;
                }
            }
        },
        .zext, .sext, .trunc, .bitcast => {
            if (i.op == .bitcast) {
                if (i.from == i.ty) return become(p, v, i.a);
                const d = f.insts[i.a];
                if (d.op == .bitcast) {
                    if (d.from == i.ty) return become(p, v, d.a);
                    i.from = d.from;
                    i.a = d.a;
                    return true;
                }
                if (f.insts[i.a].op == .iconst and !i.ty.isVec() and !i.from.isVec()) {
                    const x = f.insts[i.a].imm;
                    return becomeConst(p, v, x);
                }
                return false;
            }
            if (!i.ty.isInt()) return false;
            if (i.from == i.ty) return become(p, v, i.a);
            if (f.constOf(i.a)) |x| return becomeConst(p, v, switch (i.op) {
                .zext => ir.zeroExtend(x, i.from.bits()),
                else => ir.signExtend(x, i.from.bits()),
            });
            const d = f.insts[i.a];
            if (d.op == .select) if (f.constOf(d.b)) |x1| if (f.constOf(d.c)) |x2| {
                const w = i.*;
                var y: [2]V = undefined;
                for (&y, [_]i64{ x1, x2 }) |*to, x| to.* = try f.before(v, .{ .op = .iconst, .ty = w.ty, .imm = ir.signExtend(switch (w.op) {
                    .zext => ir.zeroExtend(x, w.from.bits()),
                    else => ir.signExtend(x, w.from.bits()),
                }, bits) });
                const j = &f.insts[v];
                j.op = .select;
                j.from = .void;
                j.a = d.a;
                j.b = y[0];
                j.c = y[1];
                j.flags = .{};
                return true;
            };
            if (i.op == .trunc) {
                if (d.op == .zext or d.op == .sext or d.op == .trunc) {
                    if (d.op != .trunc and d.from == i.ty) return become(p, v, d.a);
                    if (d.op == .trunc or d.from.bits() > bits) {
                        i.from = d.from;
                        i.a = d.a;
                        return true;
                    }
                    if (d.from.bits() < bits) {
                        i.op = d.op;
                        i.from = d.from;
                        i.a = d.a;
                        return true;
                    }
                }
                const low: u64 = @bitCast(ir.zeroExtend(-1, bits));
                if (~knownZero(f, i.a, 0) & low == 0) return becomeConst(p, v, 0);
                // Only one side puts something there.
                if (d.op == .@"or") {
                    if (~knownZero(f, d.a, 0) & low == 0) {
                        if (rhs(f, &d)) |k| return becomeConst(p, v, k);
                        i.a = d.b;
                        return true;
                    }
                    if ((if (d.b == none) ir.zeroExtend(d.imm, bits) == 0 else ~knownZero(f, d.b, 0) & low == 0)) {
                        i.a = d.a;
                        return true;
                    }
                }
            } else {
                // Narrow and wide again, and nothing is lost.
                if (i.op == .zext and d.op == .trunc and d.from == i.ty) {
                    const low: u64 = @bitCast(ir.zeroExtend(-1, i.from.bits()));
                    const all: u64 = @bitCast(ir.zeroExtend(-1, bits));
                    if (~knownZero(f, d.a, 0) & all & ~low == 0) return become(p, v, d.a);
                }
                // No number below zero.
                if (i.op == .sext and (knownZero(f, i.a, 0) >> @intCast(i.from.bits() - 1)) & 1 != 0) {
                    i.op = .zext;
                    return true;
                }
                if (d.op == .zext or (d.op == .sext and i.op == .sext)) {
                    i.op = d.op;
                    i.from = d.from;
                    i.a = d.a;
                    return true;
                }
            }
        },
        .select => {
            if (i.b == i.c) return become(p, v, i.b);
            if (f.constOf(i.a)) |x| return become(p, v, if (x & 0xff != 0) i.b else i.c);
            if (extreme(f, i.a, i.b, i.c)) |op| {
                i.op = op;
                i.a = i.b;
                i.b = i.c;
                i.c = none;
                i.flags = .{};
                return true;
            }
            if (i.ty == .i8) {
                const x = f.constOf(i.b);
                const y = f.constOf(i.c);
                const d = f.insts[i.a];
                if (x != null and y != null and (d.op == .icmp or d.op == .fcmp)) {
                    if (x.? == 1 and y.? == 0) return become(p, v, i.a);
                    if (x.? == 0 and y.? == 1) {
                        i.op = .xor;
                        i.b = none;
                        i.c = none;
                        i.imm = 1;
                        return true;
                    }
                }
            }
        },
        .load, .store, .lea => {
            // Constant offsets go into the address.
            var changed = false;
            while (i.a != none) {
                const d = &f.insts[i.a];
                if (d.op == .add and d.b == none and d.ty == f.ptr and fits(i.imm +% d.imm)) {
                    i.imm += d.imm;
                    i.a = d.a;
                    changed = true;
                    continue;
                }
                if (d.op == .lea and d.b == none and fits(i.imm +% d.imm)) {
                    i.imm += d.imm;
                    i.a = d.a;
                    changed = true;
                    continue;
                }
                // base + index
                if (i.b == none and ((d.op == .add and d.b != none and d.ty == f.ptr) or d.op == .lea) and fits(i.imm +% d.imm)) {
                    i.scale = if (d.op == .lea) d.scale else 0;
                    i.imm += if (d.op == .lea) d.imm else 0;
                    i.b = d.b;
                    i.a = d.a;
                    changed = true;
                    continue;
                }
                break;
            }
            while (i.b != none) {
                if (f.constOf(i.b)) |x| {
                    const o = i.imm +% (x << @intCast(i.scale));
                    if (!fits(o)) break;
                    i.imm = o;
                    i.b = none;
                    i.scale = 0;
                    changed = true;
                    break;
                }
                const d = &f.insts[i.b];
                if (d.op == .shl and d.b == none and d.ty == f.ptr and d.imm + i.scale <= 3) {
                    i.scale += @intCast(d.imm);
                    i.b = d.a;
                    changed = true;
                    continue;
                }
                if (d.op == .add and d.b == none and d.ty == f.ptr and fits(i.imm +% (d.imm << @intCast(i.scale)))) {
                    i.imm += d.imm << @intCast(i.scale);
                    i.b = d.a;
                    changed = true;
                    continue;
                }
                break;
            }
            if (i.op == .lea and i.b == none and i.scale == 0) {
                i.op = .add;
                i.ty = f.ptr;
                _ = try step(p, v);
                return true;
            }
            return changed;
        },
        .fmul, .fdiv => if (i.b != none and !i.ty.isVec()) {
            const y = f.insts[i.b];
            const one: i64 = if (i.ty == .f32) 0x3f800000 else 0x3ff0000000000000;
            if (y.op == .iconst and y.imm == one) return become(p, v, i.a);
        },
        else => {},
    }
    return false;
}

/// Whether `cond ? x : y` is the greater or the smaller one of two floats. When either is not a
/// number both forms give `y`.
fn extreme(f: *const Func, cond: V, x: V, y: V) ?Op {
    const c = &f.insts[cond];
    if (c.op != .fcmp or c.ty.isVec() or c.b == none or (c.cc != .ugt and c.cc != .ult)) return null;
    if (x == c.a and y == c.b) return if (c.cc == .ugt) .fmax else .fmin;
    if (x == c.b and y == c.a) return if (c.cc == .ugt) .fmin else .fmax;
    return null;
}

/// A number as others and a constant: `a` + (`b` << `scale`) + `off`.
const Sum = struct {
    a: V,
    b: V = none,
    scale: u8 = 0,
    off: i64 = 0,

    fn of(f: *const Func, v: V) Sum {
        var x: Sum = .{ .a = v };
        for (0..8) |_| {
            const d = &f.insts[x.a];
            switch (d.op) {
                .add => if (d.b == none) {
                    x.off +%= d.imm;
                    x.a = d.a;
                    continue;
                } else if (x.b == none) {
                    x.a = d.a;
                    x.b = d.b;
                    continue;
                },
                .lea => if (d.b == none or x.b == none) {
                    x.off +%= d.imm;
                    x.a = d.a;
                    if (d.b != none) {
                        x.b = d.b;
                        x.scale = d.scale;
                    }
                    continue;
                },
                else => {},
            }
            break;
        }
        return x;
    }
};
/// What was added to `b` to make `a`; none: it was not made so.
fn addend(f: *const Func, a: V, b: V) V {
    const d = &f.insts[a];
    if (d.b == none or (d.op != .add and (d.op != .lea or d.scale != 0 or d.imm != 0))) return none;
    return if (d.a == b) d.b else if (d.b == b) d.a else none;
}
/// `a` - `b`, where both are the same but for a constant.
fn apart(f: *const Func, a: V, b: V) ?i64 {
    const ty = f.insts[a].ty;
    if (!ty.isInt() or f.insts[b].ty != ty) return null;
    const x: Sum = .of(f, a);
    const y: Sum = .of(f, b);
    const p = &f.insts[x.a];
    const q = &f.insts[y.a];
    const off = x.off -% y.off;
    if (x.b == y.b and x.scale == y.scale) {
        if (x.a == y.a) return off;
        // Two places in the same object.
        if (((p.op == .slot and q.op == .slot) or (p.op == .sym and q.op == .sym)) and p.aux == q.aux) return off +% p.imm -% q.imm;
    }
    return if (x.scale == 0 and y.scale == 0 and x.b != none and x.b == y.a and x.a == y.b) off else null;
}

fn fits(x: i64) bool {
    return x >= std.math.minInt(i32) and x <= std.math.maxInt(i32);
}

/// `and` with a mask of the lowest bits: the operand needs no such mask in its own operand, when
/// its lowest bits come from nothing higher.
fn lowest(p: *Pass, v: V) Error!bool {
    const f = p.f;
    const i = &f.insts[v];
    if (i.imm <= 0 or i.imm & (i.imm + 1) != 0) return false;
    const d = f.insts[i.a];
    switch (d.op) {
        .add, .sub, .mul, .@"or", .xor, .neg, .not => {},
        else => return false,
    }
    if (!d.ty.isInt()) return false;
    const a = unmasked(f, d.a, i.imm);
    const b = if (d.b == none) none else unmasked(f, d.b, i.imm);
    if (a == d.a and b == d.b) return false;
    var w = d;
    w.a = a;
    w.b = b;
    w.flags = .{};
    f.insts[v].a = try f.before(v, w);
    return true;
}
/// `((x >> a) & m) << b`, widened in between or not, is `(x >> (a - b)) & (m << b)`.
fn field(p: *Pass, v: V) Error!bool {
    const f = p.f;
    const i = f.insts[v];
    // A smaller shift is part of an address.
    if (i.imm <= 3 or i.imm >= i.ty.bits()) return false;
    const by: u6 = @intCast(i.imm);
    const wide = f.insts[i.a].op == .zext;
    var d = f.insts[if (wide) f.insts[i.a].a else i.a];
    if (!d.ty.isInt() or d.ty.size() < 4) return false;
    const all: u64 = @bitCast(ir.zeroExtend(-1, d.ty.bits()));
    var mask = all;
    if (d.op == .@"and" and d.b == none) {
        mask = @bitCast(ir.zeroExtend(d.imm, d.ty.bits()));
        d = f.insts[d.a];
    }
    if (d.op != .shr or d.b != none or d.imm < by or d.imm >= d.ty.bits()) return false;
    mask &= all >> @intCast(d.imm);
    const up = mask << by;
    if (up > all >> 1 or up >> by != mask or up > std.math.maxInt(i32)) return false;
    const low = if (d.imm == by) d.a else try f.before(v, .{ .op = .shr, .ty = d.ty, .a = d.a, .imm = d.imm - by });
    const part_ = if (wide) try f.before(v, .{ .op = .@"and", .ty = d.ty, .a = low, .imm = @bitCast(up) }) else low;
    const j = &f.insts[v];
    j.op = if (wide) .zext else .@"and";
    j.a = part_;
    j.imm = if (wide) 0 else @bitCast(up);
    if (wide) j.from = d.ty;
    j.flags = .{};
    return true;
}
fn unmasked(f: *const Func, x: V, mask: i64) V {
    const d = &f.insts[x];
    return if (d.op == .@"and" and d.b == none and d.imm & mask == mask) d.a else x;
}

/// Bits of `v` (as its type's unsigned value) that are surely 0.
pub fn knownZero(f: *const Func, v: V, depth: u32) u64 {
    const i = &f.insts[v];
    const all: u64 = @bitCast(ir.zeroExtend(-1, i.ty.bits()));
    if (depth > 4) return ~all;
    return ~all | switch (i.op) {
        .iconst => ~@as(u64, @bitCast(i.imm)),
        .icmp, .fcmp => return ~@as(u64, 1),
        .bits => if (i.imm == 0 and i.from.isVec() and i.from.lanes() < 64) all << @intCast(i.from.lanes()) else 0,
        .ctz, .clz, .popcnt => ~@as(u64, 127),
        .trunc => if (i.from.isInt()) knownZero(f, i.a, depth + 1) else 0,
        .zext => knownZero(f, i.a, depth + 1),
        .@"and" => if (i.b == none) ~@as(u64, @bitCast(i.imm)) | knownZero(f, i.a, depth + 1) else knownZero(f, i.a, depth + 1) | knownZero(f, i.b, depth + 1),
        .@"or", .xor => if (i.b == none) ~@as(u64, @bitCast(i.imm)) & knownZero(f, i.a, depth + 1) else knownZero(f, i.a, depth + 1) & knownZero(f, i.b, depth + 1),
        .shr => if (i.b == none) ~(all >> @intCast(i.imm & 63)) | (knownZero(f, i.a, depth + 1) >> @intCast(i.imm & 63)) else 0,
        .shl => if (i.b == none) (knownZero(f, i.a, depth + 1) << @intCast(i.imm & 63)) | ((@as(u64, 1) << @intCast(i.imm & 63)) - 1) else 0,
        .select => knownZero(f, i.b, depth + 1) & knownZero(f, i.c, depth + 1),
        else => 0,
    };
}

/// 2^(high + s) / d, rounded up: x * m >> (high + s) is x / d, rounded down, for every x of at
/// most `width` bits (Granlund and Montgomery).
const Reciprocal = struct { m: u128, s: u6 };
/// Needs 2 < d <= 2^63, high <= 64 and width <= high.
fn reciprocal(d: u64, high: u7, width: u7, least: u6) Reciprocal {
    var s = least;
    while (true) : (s += 1) {
        const pw = @as(u128, 1) << (high + s);
        const m = pw / d + 1;
        // The error has to stay under 2^(high + s - width). It is at most d, so s stays below 64.
        if (m * d - pw <= @as(u128, 1) << (high + s - width)) return .{ .m = m, .s = s };
    }
}

/// Divisions and remainders by the constant `y0`. False: the instruction stays.
fn divByConst(p: *Pass, v: V, y0: i64) Error!bool {
    const f = p.f;
    const ty = f.insts[v].ty;
    const op = f.insts[v].op;
    const x = f.insts[v].a;
    const bits = ty.bits();
    const y = ir.signExtend(y0, bits);
    if (y == 0) return false;
    const signed = op == .sdiv or op == .srem;
    const rest = op == .urem or op == .srem;
    // -1: one dividend has no quotient.
    if (signed and y == -1) return false;
    if (y == 1) return if (rest) becomeConst(p, v, 0) else become(p, v, x);
    const d: u64 = @bitCast(ir.zeroExtend(if (signed and y < 0) 0 -% y else y, bits));
    const w: Emit = .{ .f = f, .at = v, .ty = ty };
    if (isPow2(@bitCast(d))) |n| {
        if (!signed) return become(p, v, if (rest) try w.imm(.@"and", x, @bitCast(d - 1)) else try w.imm(.shr, x, n));
        // Rounds toward zero: add 2^n - 1 to negative numbers first.
        const bias = try w.imm(.shr, try w.imm(.sar, x, bits - 1), bits - @as(u32, n));
        const sum = try w.two(.add, x, bias);
        if (rest) return become(p, v, try w.two(.sub, try w.imm(.@"and", sum, @bitCast(d - 1)), bias));
        const q = try w.imm(.sar, sum, n);
        return become(p, v, if (y < 0) try w.one(.neg, q) else q);
    }
    // Where a division costs no more than a multiplication (a field of some processors' branches).
    if (f.cheap_div) return false;
    const q = if (signed) try signedQuotient(w, x, d, y < 0) else try quotient(w, x, d);
    if (!rest) return become(p, v, q);
    return become(p, v, try w.two(.sub, x, try w.imm(.mul, q, y)));
}
/// x / d for unsigned numbers; d is no power of two.
fn quotient(w: Emit, x0: V, d0: u64) Error!V {
    const bits: u7 = @intCast(w.ty.bits());
    var x = x0;
    var d = d0;
    if (d >> @intCast(bits - 1) != 0) {
        // 0 or 1
        const one = try w.f.before(w.at, .{ .op = .icmp, .ty = w.ty, .cc = .uge, .a = x, .b = try w.con(w.ty, @bitCast(d)) });
        return if (w.ty == .i8) one else w.f.before(w.at, .{ .op = .zext, .ty = w.ty, .from = .i8, .a = one });
    }
    var r = reciprocal(d, bits, bits, 0);
    if (r.m >> bits != 0 and d & 1 == 0) {
        // One bit too long: an even divisor leaves a shorter dividend.
        const n = @ctz(d);
        x = try w.imm(.shr, x, n);
        d >>= @intCast(n);
        r = reciprocal(d, bits, bits - @as(u7, @intCast(n)), 0);
    }
    const long = r.m >> bits != 0;
    if (bits == 64) {
        const h = try w.two(.mulhu, x, try w.con(.i64, @bitCast(@as(u64, @truncate(r.m)))));
        if (!long) return w.imm(.shr, h, r.s);
        // x * 2^64 is missing: ((x - h) / 2 + h) does not overflow.
        return w.imm(.shr, try w.two(.add, try w.imm(.shr, try w.two(.sub, x, h), 1), h), r.s - 1);
    }
    const u: Emit = .{ .f = w.f, .at = w.at, .ty = .i64 };
    const wide = try w.f.before(w.at, .{ .op = .zext, .ty = .i64, .from = w.ty, .a = x });
    if (!long or bits < 32) {
        const t = try u.two(.mul, wide, try w.con(.i64, @intCast(r.m)));
        return w.narrow(try u.imm(.shr, t, @as(i64, bits) + r.s));
    }
    const h = try u.imm(.shr, try u.two(.mul, wide, try w.con(.i64, @intCast(r.m - (1 << 32)))), 32);
    return w.narrow(try u.imm(.shr, try u.two(.add, try u.imm(.shr, try u.two(.sub, wide, h), 1), h), r.s - 1));
}
/// x / d, or its opposite, toward zero; 2 < d, no power of two.
fn signedQuotient(w: Emit, x: V, d: u64, opposite: bool) Error!V {
    const bits: u7 = @intCast(w.ty.bits());
    const r = reciprocal(d, bits - 1, bits - 1, 1);
    // Rounded down, one less than the quotient for a negative x.
    const down = if (bits == 64) blk: {
        const h = try w.two(.mulhs, x, try w.con(.i64, @bitCast(@as(u64, @truncate(r.m)))));
        // As a signed number the factor may be 2^64 too small.
        break :blk try w.imm(.sar, if (r.m >> 63 != 0) try w.two(.add, h, x) else h, r.s - 1);
    } else blk: {
        const u: Emit = .{ .f = w.f, .at = w.at, .ty = .i64 };
        const wide = try w.f.before(w.at, .{ .op = .sext, .ty = .i64, .from = w.ty, .a = x });
        const t = try u.two(.mul, wide, try w.con(.i64, @intCast(r.m)));
        break :blk try w.narrow(try u.imm(.sar, t, @as(i64, bits - 1) + r.s));
    };
    const sign = try w.imm(.sar, x, bits - 1);
    return if (opposite) w.two(.sub, sign, down) else w.two(.sub, down, sign);
}
/// Writes instructions of one type in front of another one.
const Emit = struct {
    f: *Func,
    at: V,
    ty: ir.Ty,

    fn con(w: Emit, ty: ir.Ty, x: i64) Error!V {
        return w.f.before(w.at, .{ .op = .iconst, .ty = ty, .imm = ir.signExtend(x, ty.bits()) });
    }
    fn one(w: Emit, op: Op, x: V) Error!V {
        return w.f.before(w.at, .{ .op = op, .ty = w.ty, .a = x });
    }
    fn two(w: Emit, op: Op, x: V, y: V) Error!V {
        return w.f.before(w.at, .{ .op = op, .ty = w.ty, .a = x, .b = y });
    }
    fn imm(w: Emit, op: Op, x: V, y0: i64) Error!V {
        const y = ir.signExtend(y0, w.ty.bits());
        if ((op == .shr or op == .sar) and y == 0) return x;
        if (!fits(y)) return w.two(op, x, try w.con(w.ty, y));
        return w.f.before(w.at, .{ .op = op, .ty = w.ty, .a = x, .imm = y });
    }
    fn narrow(w: Emit, x: V) Error!V {
        return w.f.before(w.at, .{ .op = .trunc, .ty = w.ty, .from = .i64, .a = x });
    }
};

fn visitInst(p: *Pass, v: V) Error!bool {
    const f = p.f;
    var changed = false;
    for (0..8) |_| {
        if (!try step(p, v)) break;
        changed = true;
        if (f.insts[v].op == .nop) return true;
    }
    const i = &f.insts[v];
    if (i.op == .load or i.op == .store or i.op == .memcpy or i.op == .memmove or i.op == .memset or i.op == .call or i.op.isAtomic())
        return (try visitMemory(p, v)) or changed;
    if (!i.op.isPure()) return changed;
    if (i.op.commutes() and i.b != none and i.a > i.b) std.mem.swap(V, &i.a, &i.b);
    const h = hash(i) & (p.table.len - 1);
    var c = p.table[h];
    var tries: u32 = 0;
    while (c != none and tries < 32) : (tries += 1) {
        const e = &f.insts[c];
        if (e.op != .nop and same(e, i) and f.dominates(e.block, i.block)) {
            e.flags.nuw = e.flags.nuw and i.flags.nuw;
            e.flags.nsw = e.flags.nsw and i.flags.nsw;
            return become(p, v, c);
        }
        c = p.chain[c];
    }
    p.chain[v] = p.table[h];
    p.table[h] = v;
    return changed;
}

/// Removes what nobody uses. Returns whether anything went.
pub fn dce(f: *Func, s: *Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    const live = try s.fill(bool, f.n, false);
    const work = try s.take(V, f.n);
    var n: usize = 0;
    // Slots that are only written hold nothing anybody reads.
    const read = try s.fill(bool, f.ns + 1, false);
    for (read[0..f.ns], f.slots[0..f.ns]) |*x, *slot| x.* = slot.keep;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* == none or f.insts[p.*].op != .slot) continue;
                const write = (i.op == .store and k == 0 and !i.flags.@"volatile") or ((i.op == .memcpy or i.op == .memset or i.op == .memmove) and k == 0);
                if (!write) read[f.insts[p.*].aux] = true;
            }
        }
    }
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            var keep = i.op.hasEffect() or (i.op == .load and i.flags.@"volatile");
            if (keep and (i.op == .store or i.op == .memcpy or i.op == .memset or i.op == .memmove) and !i.flags.@"volatile" and
                f.insts[i.a].op == .slot and !read[f.insts[i.a].aux]) keep = false;
            if (keep) {
                live[v] = true;
                work[n] = v;
                n += 1;
            }
        }
    }
    while (n > 0) {
        n -= 1;
        const v = work[n];
        var k: u32 = 0;
        while (f.operand(v, k)) |p| : (k += 1) if (p.* != none and !live[p.*]) {
            live[p.*] = true;
            work[n] = p.*;
            n += 1;
        };
    }
    var changed = false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            if (!live[v]) {
                f.remove(v);
                changed = true;
            }
            v = nx;
        }
    }
    return changed;
}

/// A block of phis and a branch on one of them: predecessors that bring a constant know where
/// they go. This is what `and`, `or` and `orelse` leave behind.
pub fn thread(f: *Func, s: *Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    var changed = false;
    const other = try s.fill(bool, f.n, false); // used outside its block other than by a phi there
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* == none) continue;
                const from = if (f.insts[v].op == .phi) f.preds(b)[k] else b;
                if (f.insts[p.*].block != from) other[p.*] = true;
            }
        }
    }
    outer: for (f.rpo[0..f.nr]) |b| {
        const t = f.term(b);
        if (f.insts[t].op != .cbr or b == 0) continue;
        const c = f.insts[t].a;
        if (c == none or f.insts[c].block != b) continue;
        // Only phis, and perhaps a comparison of a phi with a constant.
        var test_phi = c;
        var cmp: V = none;
        if (f.insts[c].op == .icmp and f.insts[c].b == none) {
            cmp = c;
            test_phi = f.insts[c].a;
            if (other[c] or f.insts[test_phi].block != b) continue;
        }
        if (f.insts[test_phi].op != .phi) continue;
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            if (f.insts[v].op == .phi) {
                if (other[v]) continue :outer;
                continue;
            }
            if (v != cmp and v != t) continue :outer;
        }
        if (f.blocks[b].succ[0] == b or f.blocks[b].succ[1] == b) continue;
        var k: u32 = 0;
        while (k < f.blocks[b].npreds) {
            const x = f.constOf(f.inputs(test_phi)[k]) orelse {
                k += 1;
                continue;
            };
            const p = f.preds(b)[k];
            // One edge from p only, and not one that carries the loop around.
            var edges: u32 = 0;
            for (f.succs(p)) |q| edges += @intFromBool(q == b);
            if (edges > 1 or f.dominates(b, p) or f.insts[f.term(p)].op == .invoke) {
                k += 1;
                continue;
            }
            const yes = if (cmp == none) x & 0xff != 0 else f.insts[cmp].cc.eval(x, f.insts[cmp].imm, f.insts[cmp].ty.bits());
            const to = f.blocks[b].succ[if (yes) 0 else 1];
            // p gains the edge to `to`.
            const n = f.blocks[to].npreds;
            const at = try f.newExtra(n + 1);
            @memcpy(f.extra[at..][0..n], f.preds(to));
            f.extra[at + n] = p;
            var slot_b: usize = 0;
            for (f.preds(to), 0..) |q, j| if (q == b) {
                slot_b = j;
            };
            var u = f.blocks[to].first;
            while (u != none and f.insts[u].op == .phi) : (u = f.insts[u].next) {
                const in = f.inputs(u);
                const na = try f.newExtra(n + 1);
                @memcpy(f.extra[na..][0..n], in);
                var y = in[slot_b];
                if (f.insts[y].op == .phi and f.insts[y].block == b) y = f.inputs(y)[k] else if (y == cmp and cmp != none) {
                    y = try f.make(.{ .op = .iconst, .ty = .i8, .imm = @intFromBool(yes) });
                    f.linkFirst(0, y);
                }
                f.extra[na + n] = y;
                f.insts[u].aux = na;
            }
            f.blocks[to].preds = at;
            f.blocks[to].npreds = n + 1;
            for (f.succs(p)) |*q| if (q.* == b) {
                q.* = to;
            };
            cfg.dropEdge(f, p, b);
            changed = true;
        }
    }
    return changed;
}

/// Small branches around a value become a conditional move.
pub fn ifConvert(f: *Func, s: *Scratch) Error!bool {
    _ = s;
    var changed = false;
    for (f.rpo[0..f.nr]) |b| {
        if (f.blocks[b].order == none) continue;
        const t = f.term(b);
        if (t == none or f.insts[t].op != .cbr) continue;
        const x = f.blocks[b].succ[0];
        const y = f.blocks[b].succ[1];
        if (x == y) continue;
        const sx = side(f, x);
        const sy = side(f, y);
        const join: B = if (sx != none and sx == sy) sx else if (sx == y) y else if (sy == x) x else continue;
        if (join == b or f.blocks[join].npreds != 2) continue;
        const from_x: B = if (join == x) b else x;
        const cond = f.insts[t].a;
        const first_x = f.preds(join)[0] == from_x;
        // The join's phis, few and in general registers, or the greater or smaller of two floats.
        var n: u32 = 0;
        var v = f.blocks[join].first;
        var ok = true;
        while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
            n += 1;
            if (f.insts[v].ty.isInt()) continue;
            const in = f.inputs(v);
            if (extreme(f, cond, in[if (first_x) 0 else 1], in[if (first_x) 1 else 0]) == null) ok = false;
        }
        if (!ok or n == 0 or n > 2) continue;
        for ([_]B{ x, y }) |m| if (m != join) {
            var u = f.blocks[m].first;
            while (u != none and !f.insts[u].op.isTerm()) {
                const nx = f.insts[u].next;
                f.unlink(u);
                f.linkBefore(t, u);
                u = nx;
            }
        };
        v = f.blocks[join].first;
        while (v != none and f.insts[v].op == .phi) {
            const nx = f.insts[v].next;
            const in = f.inputs(v);
            const px = if (first_x) in[0] else in[1];
            const py = if (first_x) in[1] else in[0];
            const ty = f.insts[v].ty;
            f.unlink(v);
            f.insts[v] = .{ .op = .select, .ty = ty, .a = cond, .b = px, .c = py, .loc = f.insts[t].loc };
            f.linkBefore(t, v);
            v = nx;
        }
        f.insts[t].op = .br;
        f.insts[t].a = none;
        f.blocks[b].succ = .{ join, none };
        f.preds(join)[0] = b;
        f.blocks[join].npreds = 1;
        for ([_]B{ x, y }) |m| if (m != join) {
            f.blocks[m].order = none;
            f.blocks[m].succ = .{ none, none };
        };
        changed = true;
    }
    return changed;
}
/// The block `m` goes to, if all it does is a cheap computation or two for one predecessor.
fn side(f: *const Func, m: B) B {
    const blk = &f.blocks[m];
    if (blk.npreds != 1 or blk.succ[1] != none or blk.succ[0] == none) return none;
    var n: u32 = 0;
    var v = blk.first;
    while (v != none) : (v = f.insts[v].next) {
        const i = &f.insts[v];
        if (i.op.isTerm()) break;
        switch (i.op) {
            .iconst => {},
            .add, .sub, .@"and", .@"or", .xor, .shl, .shr, .sar, .zext, .sext, .trunc, .neg, .not => {
                if (!i.ty.isInt()) return none;
                n += 1;
            },
            else => return none,
        }
    }
    return if (n <= 2) blk.succ[0] else none;
}
