//! A block where ways meet only to part again: a way that already knows how the branch goes gets a
//! copy of what the block computes and goes on directly.
//!
//! What later blocks use goes through a stack slot, which mem2reg turns into the right phis.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const mem2reg = @import("mem2reg.sig");
const simplify = @import("simplify.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// Instructions of a block that is copied.
const max_len = 6;
/// Values of it that others use.
const max_out = 6;
const max_list = 40;

/// Needs cfg.analyze and leaves it right. Returns whether there were any.
pub fn run(f: *Func, s: *Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    if (f.nr < 4) return false;
    const nr = f.nr;
    const order = try s.take(B, nr);
    @memcpy(order, f.rpo[0..nr]);
    // Number of uses outside the block, but for phis right behind it.
    const far = try s.fill(bool, f.n, false);
    for (order) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* == none) continue;
                const from = if (f.insts[v].op == .phi) f.preds(b)[k] else b;
                if (f.insts[p.*].block != from) far[p.*] = true;
            }
        }
    }
    // What the branches above say, found before anything changes: a copy is another way around the
    // block that asked, which dominators do not show until they are computed again. What is found
    // stays true, as every way runs the same instructions as before.
    const facts = try s.fill([2]?bool, f.nb, .{ null, null });
    for (order) |b| for (f.preds(b)) |p| {
        const t = f.term(b);
        if (t == none or f.insts[t].op != .cbr or f.insts[t].a == none) continue;
        for (f.succs(p), 0..) |q, k| if (q == b and k < 2) {
            facts[p][k] = told(f, b, p, f.insts[t].a);
        };
    };
    const slot = try s.fill(u32, f.n, none);
    const n0 = f.n;
    const nb0 = f.nb;
    // A copy uses what its one predecessor computed: that one stays as it is.
    const fixed = try s.fill(bool, nb0, false);
    var any = false;
    var copies: u32 = 0;
    for (order) |b| {
        if (copies >= 64) break;
        if (b == 0 or f.blocks[b].npreds < 2 or f.blocks[b].header == b or fixed[b]) continue;
        var list: [max_list]V = undefined;
        const n = worth(f, b, far, &list) orelse continue;
        // The ways that know.
        var some = false;
        for (0..f.blocks[b].npreds) |k| {
            if (knows(f, b, @intCast(k), nb0, facts) != null) some = true;
        }
        if (!some) continue;
        // There must be room for all of it.
        const ways = f.blocks[b].npreds;
        if (f.insts.len - f.n < (n + 2) * @as(usize, ways) + 64 or f.blocks.len - f.nb < ways + 2 or f.slots.len - f.ns < max_out + 2) break;
        for (list[0..n]) |v| if (v < n0 and far[v] and slot[v] == none) {
            const ty = f.typeOf(v);
            slot[v] = try f.newSlot(ty.size(), @intCast(@ctz(ty.size())));
        };
        // They go to memory at the end of the block.
        const t = f.term(b);
        for (list[0..n]) |v| if (v < n0 and far[v]) {
            const at = try f.before(t, .{ .op = .slot, .ty = f.ptr, .aux = slot[v] });
            _ = try f.before(t, .{ .op = .store, .ty = f.typeOf(v), .a = at, .c = v });
        };
        var k: u32 = 0;
        while (k < f.blocks[b].npreds) {
            const yes = knows(f, b, k, nb0, facts) orelse {
                k += 1;
                continue;
            };
            const p = f.preds(b)[k];
            if (p < nb0) fixed[p] = true;
            try copy(f, b, k, yes, list[0..n], far, slot, n0);
            copies += 1;
        }
        any = true;
    }
    if (!any) return false;
    for (0..nr + f.nb - nb0) |at_| {
        const b: B = if (at_ < nr) order[at_] else @intCast(nb0 + at_ - nr);
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* == none or p.* >= n0 or slot[p.*] == none) continue;
                const x = p.*;
                const from = if (f.insts[v].op == .phi) f.preds(b)[k] else b;
                if (f.insts[x].block == from) continue;
                const before = if (f.insts[v].op == .phi) f.term(from) else v;
                const at = try f.before(before, .{ .op = .slot, .ty = f.ptr, .aux = slot[x] });
                const y = try f.before(before, .{ .op = .load, .ty = f.typeOf(x), .a = at });
                f.operand(v, k).?.* = y;
            }
        }
    }
    try cfg.analyze(f, s);
    try mem2reg.run(f, s);
    return true;
}

/// Phis, a few cheap computations and a branch on one of them.
fn worth(f: *const Func, b: B, far: []const bool, list: *[max_list]V) ?u32 {
    const t = f.term(b);
    if (t == none or f.insts[t].op != .cbr) return null;
    const to = f.blocks[b].succ;
    if (to[0] == b or to[1] == b or to[0] == to[1]) return null;
    const c = f.insts[t].a;
    if (c == none) return null;
    var n: u32 = 0;
    var cheap: u32 = 0;
    var out: u32 = 0;
    var v = f.blocks[b].first;
    while (v != t) : (v = f.insts[v].next) {
        const i = &f.insts[v];
        if (n == list.len or v >= far.len) return null;
        if (i.op != .phi) {
            switch (i.op) {
                .iconst => {},
                .slot, .sym, .add, .sub, .@"and", .@"or", .xor, .shl, .shr, .sar, .neg, .not, .icmp, .zext, .sext, .trunc, .select => {
                    if (!i.ty.isInt()) return null;
                    cheap += 1;
                },
                else => return null,
            }
        }
        if (far[v]) out += 1;
        list[n] = v;
        n += 1;
    }
    return if (cheap <= max_len and out <= max_out) n else null;
}

/// How the branch of `b` goes for who comes from predecessor `k`.
fn knows(f: *const Func, b: B, k: u32, nb0: u32, facts: []const [2]?bool) ?bool {
    const p = f.preds(b)[k];
    const t = f.insts[f.term(p)].op;
    if (t != .br and t != .cbr) return null;
    if (f.blocks[p].succ[0] == f.blocks[p].succ[1] or (p < nb0 and f.dominates(b, p))) return null;
    const c = f.insts[f.term(b)].a;
    if (value(f, b, k, c, 0)) |x| return x & 0xff != 0;
    // Or a branch above has asked the same.
    return if (p < nb0) facts[p][if (f.blocks[p].succ[0] == b) 0 else 1] else null;
}
/// What it asked about must not be new in `b`.
fn told(f: *const Func, b: B, p: B, c: V) ?bool {
    if (f.insts[f.term(p)].op == .table) return null;
    const i = &f.insts[c];
    for ([_]V{ i.a, i.b }) |x| if (i.op == .icmp and i.block == b and x != none and f.insts[x].block == b) return null;
    if (i.op != .icmp and i.block == b) return null;
    return simplify.knownOn(f, p, b, c);
}
fn value(f: *const Func, b: B, k: u32, v: V, depth: u32) ?i64 {
    const i = &f.insts[v];
    if (i.op == .iconst) return if (i.ty.isInt()) i.imm else null;
    if (i.block != b or depth > 6) return null;
    if (i.op == .phi) {
        const x = f.inputs(v)[k];
        return if (i.ty.isInt()) f.constOf(x) else null;
    }
    if (!i.ty.isInt() or i.a == none) return null;
    const x = value(f, b, k, i.a, depth + 1) orelse return null;
    const bits = i.ty.bits();
    return switch (i.op) {
        .icmp => @intFromBool(i.cc.eval(x, if (i.b == none) i.imm else value(f, b, k, i.b, depth + 1) orelse return null, bits)),
        .zext => ir.zeroExtend(x, i.from.bits()),
        .sext => ir.signExtend(x, i.from.bits()),
        .trunc => ir.signExtend(x, bits),
        .add, .sub, .@"and", .@"or", .xor, .shl, .shr, .sar => simplify.foldInt(i.op, x, if (i.b == none) i.imm else value(f, b, k, i.b, depth + 1) orelse return null, bits),
        else => null,
    };
}

fn copy(f: *Func, b: B, k: u32, yes: bool, list: []const V, far: []const bool, slot: []const u32, n0: u32) Error!void {
    const p = f.preds(b)[k];
    const to = f.blocks[b].succ[if (yes) 0 else 1];
    const c = try f.newBlock();
    f.blocks[c].succ = .{ to, none };
    var map: [max_list]V = undefined;
    for (list, map[0..list.len], 0..) |v, *m, at| {
        var i = f.insts[v];
        if (i.op == .phi) {
            m.* = f.inputs(v)[k];
            continue;
        }
        inline for (.{ "a", "b", "c" }) |name| if (@field(i, name) != none) {
            for (list[0..at], map[0..at]) |x, y| if (@field(i, name) == x) {
                @field(i, name) = y;
                break;
            };
        };
        i.prev = none;
        i.next = none;
        i.block = none;
        m.* = try f.append(c, i);
    }
    for (list, map[0..list.len]) |v, y| if (v < n0 and far[v]) {
        const at = try f.append(c, .{ .op = .slot, .ty = f.ptr, .aux = slot[v] });
        const ty = f.typeOf(v);
        _ = try f.append(c, .{ .op = .store, .ty = ty, .a = at, .c = y });
    };
    const loc = f.insts[f.term(b)].loc;
    _ = try f.append(c, .{ .op = .br, .loc = loc });
    // `c` is one more way to `to`.
    const n = f.blocks[to].npreds;
    const preds = try f.newExtra(n + 1);
    @memcpy(f.extra[preds..][0..n], f.preds(to));
    f.extra[preds + n] = c;
    const from = for (f.preds(to), 0..) |q, j| {
        if (q == b) break j;
    } else unreachable;
    var u = f.blocks[to].first;
    while (u != none and f.insts[u].op == .phi) : (u = f.insts[u].next) {
        const in = try f.newExtra(n + 1);
        @memcpy(f.extra[in..][0..n], f.inputs(u));
        var y = f.extra[in + from];
        for (list, map[0..list.len]) |x, m| if (y == x) {
            y = m;
            break;
        };
        f.extra[in + n] = y;
        f.insts[u].aux = in;
    }
    f.blocks[to].preds = preds;
    f.blocks[to].npreds = n + 1;
    const one = try f.newExtra(1);
    f.extra[one] = p;
    f.blocks[c].preds = one;
    f.blocks[c].npreds = 1;
    for (&f.blocks[p].succ) |*q| if (q.* == b) {
        q.* = c;
    };
    cfg.dropEdge(f, p, b);
}
