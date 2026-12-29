//! Control flow: order, predecessors, dominators, loops, and tidying the graph.

const std = @import("std");
const ir = @import("ir.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// Recomputes everything but the instructions. A block that has phis keeps the order of its
/// predecessors; those that are gone lose their inputs.
pub fn analyze(f: *Func, s: *Scratch) Error!void {
    const mark = s.pos;
    defer s.pos = mark;
    const blocks = f.blocks[0..f.nb];
    // Reverse postorder, by an explicit stack.
    for (blocks) |*b| b.order = none;
    const stack = try s.take(u32, f.nb + 1);
    const next = try s.fill(u32, f.nb, 0);
    var sp: usize = 1;
    stack[0] = 0;
    blocks[0].order = 0;
    var at: u32 = f.nb;
    while (sp > 0) {
        const b = stack[sp - 1];
        // The last successor first, so successor 0 follows its block.
        const k = next[b];
        const to = f.succs(b);
        if (k < to.len) {
            next[b] = k + 1;
            const t = to[to.len - 1 - k];
            if (blocks[t].order == none) {
                blocks[t].order = 0;
                stack[sp] = t;
                sp += 1;
            }
        } else {
            sp -= 1;
            at -= 1;
            f.rpo[at] = b;
        }
    }
    f.nr = f.nb - at;
    std.mem.copyForwards(u32, f.rpo[0..f.nr], f.rpo[at..f.nb]);
    for (f.rpo[0..f.nr], 0..) |b, i| blocks[b].order = @intCast(i);

    try predecessors(f, s);
    dominators(f);
    try loops(f, s);
}

fn hasPhi(f: *const Func, b: B) bool {
    const v = f.blocks[b].first;
    return v != none and f.insts[v].op == .phi;
}

fn predecessors(f: *Func, s: *Scratch) Error!void {
    const blocks = f.blocks[0..f.nb];
    const count = try s.fill(u32, f.nb, 0);
    for (f.rpo[0..f.nr]) |b| for (f.succs(b)) |t| {
        count[t] += 1;
    };
    for (f.rpo[0..f.nr]) |b| {
        const blk = &blocks[b];
        if (hasPhi(f, b)) {
            // Keep the predecessors that still have the edge, in order.
            const old = blk.npreds;
            const list = f.extra[blk.preds..][0..old];
            var kept: u32 = 0;
            for (0..old) |i| {
                const p = list[i];
                var edges: u32 = 0;
                if (blocks[p].order != none) for (f.succs(p)) |t| {
                    if (t == b) edges += 1;
                };
                for (list[0..kept]) |q| if (q == p) {
                    edges -|= 1;
                };
                if (edges == 0) continue;
                list[kept] = p;
                var v = blk.first;
                while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
                    const in = f.extra[f.insts[v].aux..];
                    in[kept] = in[i];
                }
                kept += 1;
            }
            blk.npreds = kept;
            if (kept != count[b]) return error.Unsupported; // a new edge that nobody announced
            continue;
        }
        if (count[b] > blk.npreds or blk.preds == 0) blk.preds = try f.newExtra(count[b]);
        blk.npreds = 0;
    }
    for (f.rpo[0..f.nr]) |b| for (f.succs(b)) |t| {
        if (hasPhi(f, t)) continue;
        const blk = &blocks[t];
        f.extra[blk.preds + blk.npreds] = b;
        blk.npreds += 1;
    };
}

/// Cooper, Harvey and Kennedy's iteration.
fn dominators(f: *Func) void {
    const blocks = f.blocks;
    for (f.rpo[0..f.nr]) |b| blocks[b].idom = none;
    blocks[0].idom = 0;
    var changed = true;
    while (changed) {
        changed = false;
        for (f.rpo[1..f.nr]) |b| {
            var d: B = none;
            for (f.preds(b)) |p| {
                if (blocks[p].idom == none) continue;
                if (d == none) {
                    d = p;
                    continue;
                }
                var x = p;
                while (x != d) {
                    while (blocks[x].order > blocks[d].order) x = blocks[x].idom;
                    while (blocks[d].order > blocks[x].order) d = blocks[d].idom;
                }
            }
            if (blocks[b].idom != d) {
                blocks[b].idom = d;
                changed = true;
            }
        }
    }
}

fn loops(f: *Func, s: *Scratch) Error!void {
    const blocks = f.blocks;
    for (f.rpo[0..f.nr]) |b| {
        blocks[b].depth = 0;
        blocks[b].header = none;
    }
    const seen = try s.fill(u32, f.nb, none);
    const work = try s.take(u32, f.nb);
    for (f.rpo[0..f.nr]) |h| {
        var n: usize = 0;
        for (f.preds(h)) |p| if (f.dominates(h, p) and seen[p] != h) {
            seen[p] = h;
            work[n] = p;
            n += 1;
        };
        if (n == 0) continue;
        {
            seen[h] = h;
            blocks[h].depth += 1;
            blocks[h].parent = blocks[h].header;
            blocks[h].header = h;
        }
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const b = work[i];
            if (b == h) continue;
            blocks[b].depth += 1;
            blocks[b].header = h;
            for (f.preds(b)) |p| if (seen[p] != h) {
                seen[p] = h;
                work[n] = p;
                n += 1;
            };
        }
    }
}

/// Whether block `b` is in the loop of header `h`.
pub fn inLoop(f: *const Func, h: B, b: B) bool {
    var x = f.blocks[b].header;
    while (x != none) : (x = f.blocks[x].parent) if (x == h) return true;
    return false;
}

/// Forgets one edge p -> b: b's phis lose that input. The caller changes p's successors.
pub fn dropEdge(f: *Func, p: B, b: B) void {
    const blk = &f.blocks[b];
    const list = f.preds(b);
    for (list, 0..) |q, i| if (q == p) {
        std.mem.copyForwards(u32, list[i .. list.len - 1], list[i + 1 ..]);
        var v = blk.first;
        while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
            const in = f.extra[f.insts[v].aux..][0..list.len];
            std.mem.copyForwards(u32, in[i .. in.len - 1], in[i + 1 ..]);
        }
        blk.npreds -= 1;
        return;
    };
}

/// The conditional branch that ends `b` always goes to successor `k`.
pub fn decide(f: *Func, b: B, k: u1) void {
    const blk = &f.blocks[b];
    dropEdge(f, b, blk.succ[1 - @as(usize, k)]);
    blk.succ = .{ blk.succ[k], none };
    const t = &f.insts[blk.last];
    t.op = .br;
    t.a = none;
}

/// The `table` that ends `b` always goes to successor `k`.
pub fn choose(f: *Func, b: B, k: usize) void {
    const to = f.succs(b);
    for (to, 0..) |t, i| if (i != k) dropEdge(f, b, t);
    const t = &f.insts[f.term(b)];
    f.blocks[b].succ = .{ to[k], none };
    t.op = .br;
    t.ty = .void;
    t.a = none;
    t.aux = none;
}

/// Which successor of `p` leads to `t`: the first.
pub fn edgeTo(f: *const Func, p: B, t: B) usize {
    for (f.succs(p), 0..) |q, k| if (q == t) return k;
    unreachable;
}

/// A new empty block on the edge from `p` through its successor `k`.
pub fn splitEdge(f: *Func, p: B, k: usize) Error!B {
    const t = f.succs(p)[k];
    const m = try f.newBlock();
    _ = try f.append(m, .{ .op = .br, .loc = f.insts[f.term(p)].loc });
    f.blocks[m].succ = .{ t, none };
    f.blocks[m].preds = try f.newExtra(1);
    f.blocks[m].npreds = 1;
    f.extra[f.blocks[m].preds] = p;
    // With several edges p -> t, their order in the list is that of the successors.
    var skip: usize = 0;
    for (f.succs(p)[0..k]) |q| skip += @intFromBool(q == t);
    f.succs(p)[k] = m;
    for (f.preds(t)) |*q| if (q.* == p) {
        if (skip == 0) {
            q.* = m;
            break;
        }
        skip -= 1;
    };
    return m;
}

/// Joins straight lines and skips empty blocks. Returns whether anything changed.
/// Needs the predecessors; leaves them right, and the rest of `analyze` stale.
pub fn tidy(f: *Func) bool {
    var changed = false;
    for (f.rpo[0..f.nr]) |b| {
        if (f.blocks[b].order == none) continue;
        while (true) {
            const blk = &f.blocks[b];
            const t = blk.succ[0];
            if (t == none) break;
            if (blk.succ[1] != none) {
                if (blk.succ[1] != t or hasPhi(f, t)) break;
                decide(f, b, 0);
                changed = true;
                continue;
            }
            if (t == b or t == 0) break;
            const tb = &f.blocks[t];
            if (tb.npreds == 1) {
                // One way in: its phis are copies.
                var v = tb.first;
                while (v != none and f.insts[v].op == .phi) {
                    const nx = f.insts[v].next;
                    const x = f.inputs(v)[0];
                    f.insts[v] = .{ .op = .copy, .ty = f.insts[v].ty, .a = x, .block = t, .prev = f.insts[v].prev, .next = nx, .loc = f.insts[v].loc };
                    v = nx;
                }
                f.remove(blk.last);
                v = tb.first;
                while (v != none) {
                    const nx = f.insts[v].next;
                    f.linkLast(b, v);
                    v = nx;
                }
                tb.first = none;
                tb.last = none;
                f.blocks[b].succ = tb.succ;
                f.blocks[b].hint = tb.hint;
                tb.succ = .{ none, none };
                tb.order = none;
                for (f.succs(b)) |u| for (f.preds(u)) |*q| if (q.* == t) {
                    q.* = b;
                };
                changed = true;
                continue;
            }
            break;
        }
        // An empty block between b and what follows: go straight there. Behind an `invoke` it stays:
        // it is where passes may put what the landing pad must not see.
        if (f.blocks[b].last != none and f.insts[f.blocks[b].last].op == .invoke) continue;
        for (f.succs(b)) |*way| {
            const m = way.*;
            if (m == b) continue;
            const mb = &f.blocks[m];
            if (mb.first != mb.last or f.insts[mb.last].op != .br) continue;
            const t = mb.succ[0];
            if (t == m or hasPhi(f, t)) continue;
            if (mb.npreds == 1) {
                for (f.preds(t)) |*q| if (q.* == m) {
                    q.* = b;
                };
                mb.order = none;
                mb.succ = .{ none, none };
                way.* = t;
                changed = true;
            }
        }
    }
    return changed;
}
