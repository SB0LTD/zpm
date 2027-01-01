//! Loops: rotation (the test moves to the bottom, with one copy in front) and moving work
//! that is the same in every round in front of the loop, and products of a loop's counter that
//! become counters themselves.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const simplify = @import("simplify.sig");
const variables = @import("variables.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// Before mem2reg: a value that leaves its block can go through a stack slot, which mem2reg
/// turns into the right phis. Needs cfg.analyze and leaves it stale.
pub fn rotate(f: *Func, s: *Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    var changed = false;
    const map = try s.fill(V, f.insts.len, none);
    const nr = f.nr;
    for (f.rpo[0..nr]) |h| {
        if (f.blocks[h].header != h or h == 0) continue;
        const t = f.term(h);
        if (f.insts[t].op != .cbr) continue;
        const in0 = cfg.inLoop(f, h, f.blocks[h].succ[0]);
        const in1 = cfg.inLoop(f, h, f.blocks[h].succ[1]);
        if (in0 == in1) continue;
        if (f.blocks[h].succ[if (in0) 0 else 1] == h) continue;
        var n: u32 = 0;
        var ok = true;
        var v = f.blocks[h].first;
        while (v != none) : (v = f.insts[v].next) {
            n += 1;
            switch (f.insts[v].op) {
                .phi, .call, .callres, .memcpy, .memmove, .memset => ok = false,
                else => {},
            }
        }
        // The copy would be one more way into a block with phis (compact.sig).
        for (f.succs(h)) |q| if (f.insts[f.blocks[q].first].op == .phi) {
            ok = false;
        };
        if (!ok or n > 24) continue;
        // Values of the header that other blocks use.
        v = f.blocks[h].first;
        while (v != none) : (v = f.insts[v].next) map[v] = none;
        for (f.rpo[0..nr]) |b| {
            if (b == h) continue;
            var u = f.blocks[b].first;
            while (u != none) : (u = f.insts[u].next) {
                var k: u32 = 0;
                while (f.operand(u, k)) |p| : (k += 1) {
                    if (p.* == none or f.insts[p.*].block != h) continue;
                    const x = p.*;
                    const ty = f.typeOf(x);
                    if (map[x] == none) map[x] = try f.newSlot(ty.size(), @intCast(@ctz(ty.size())));
                    const a = try f.before(u, .{ .op = .slot, .ty = f.ptr, .aux = map[x] });
                    p.* = try f.before(u, .{ .op = .load, .ty = ty, .a = a });
                    if (f.vars.said.len != 0) variables.moved(f, x, p.*);
                }
            }
        }
        v = f.blocks[h].first;
        while (v != none) {
            const nx = f.insts[v].next;
            if (map[v] != none) {
                const a = try f.make(.{ .op = .slot, .ty = f.ptr, .aux = map[v] });
                f.linkAfter(v, a);
                const st = try f.make(.{ .op = .store, .ty = f.typeOf(v), .a = a, .c = v });
                f.linkAfter(a, st);
            }
            v = nx;
        }
        if (f.vars.said.len != 0) variables.rotated(f, h);
        // The copy in front.
        const c = try f.newBlock();
        v = f.blocks[h].first;
        while (v != none) : (v = f.insts[v].next) {
            var i = f.insts[v];
            inline for (.{ "a", "b", "c" }) |name| {
                const x = @field(i, name);
                if (x != none and f.insts[x].block == h) @field(i, name) = map[x];
            }
            i.prev = none;
            i.next = none;
            map[v] = try f.append(c, i);
        }
        f.blocks[c].succ = f.blocks[h].succ;
        f.blocks[c].hint = f.blocks[h].hint;
        for (f.preds(h)) |p| {
            if (f.dominates(h, p)) continue;
            for (f.succs(p)) |*q| if (q.* == h) {
                q.* = c;
            };
        }
        changed = true;
    }
    return changed;
}

/// Moves instructions with fixed operands in front of their loop, inner loops first.
/// Needs cfg.analyze; leaves it stale when blocks were added (the result).
pub fn hoist(f: *Func, s: *Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    var added = false;
    const escaped = try s.fill(bool, f.ns + 1, false);
    simplify.escapes(f, escaped);
    const stores = try s.take(V, 64);
    var hi = f.nr;
    while (hi > 0) {
        hi -= 1;
        const h = f.rpo[hi];
        if (f.blocks[h].header != h or h == 0) continue;
        // One way in from outside.
        var outside: B = none;
        var ways: u32 = 0;
        for (f.preds(h)) |p| if (!f.dominates(h, p)) {
            outside = p;
            ways += 1;
        };
        if (ways != 1) continue;
        // What the loop writes.
        var ns: usize = 0;
        var wild = false;
        for (f.rpo[0..f.nr]) |b| {
            if (!cfg.inLoop(f, h, b)) continue;
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
                .store, .memcpy, .memmove, .memset, .call => {
                    if (f.insts[v].op == .call or ns == stores.len) wild = true else {
                        stores[ns] = v;
                        ns += 1;
                    }
                },
                else => |op| if (op.isAtomic()) {
                    wild = true;
                },
            };
        }
        var pre = outside;
        const split = f.nsucc(outside) > 1;
        for (f.rpo[hi..f.nr]) |b| {
            if (!cfg.inLoop(f, h, b)) continue;
            var always = true;
            for (f.preds(h)) |p| if (f.dominates(h, p) and !f.dominates(b, p)) {
                always = false;
            };
            var v = f.blocks[b].first;
            next: while (v != none) {
                const nx = f.insts[v].next;
                defer v = nx;
                const i = &f.insts[v];
                switch (i.op) {
                    .slot => continue,
                    .iconst => if (!i.flags.mark and i.ty.isInt() and i.imm >= std.math.minInt(i32) and i.imm <= std.math.maxInt(i32)) continue,
                    .load => {
                        if (i.flags.@"volatile" or !always or wild) continue;
                        const r = simplify.range(f, v);
                        for (stores[0..ns]) |st| if (simplify.clobbers(f, escaped, st, r) != .no) continue :next;
                    },
                    else => if (!i.op.isPure()) continue,
                }
                for ([_]V{ i.a, i.b, i.c }) |x| {
                    if (x == none) continue;
                    const d = f.insts[x].block;
                    if (d == pre or (d != b and f.blocks[d].order != none and !cfg.inLoop(f, h, d))) continue;
                    // A small constant or a stack address follows its user.
                    if (f.insts[x].op == .iconst or f.insts[x].op == .slot) continue;
                    continue :next;
                }
                if (split and pre == outside) {
                    pre = try cfg.splitEdge(f, outside, cfg.edgeTo(f, outside, h));
                    added = true;
                    // It stands where the edge was.
                    f.blocks[pre].depth = f.blocks[outside].depth;
                    f.blocks[pre].order = f.blocks[outside].order;
                    f.blocks[pre].idom = outside;
                    f.blocks[pre].header = f.blocks[h].parent;
                }
                const at = f.term(pre);
                inline for (.{ "a", "b", "c" }) |name| {
                    const x = @field(i, name);
                    if (x != none and (f.insts[x].op == .iconst or f.insts[x].op == .slot) and cfg.inLoop(f, h, f.insts[x].block)) {
                        var copy = f.insts[x];
                        copy.prev = none;
                        copy.next = none;
                        @field(i, name) = try f.before(at, copy);
                    }
                }
                f.unlink(v);
                f.linkBefore(at, v);
            }
        }
    }
    return added;
}

const Range = simplify.Range;

/// What one round of a loop loads or stores last is what the next one loads first: it stays in a
/// register, and only the first round's is loaded, in front of the loop. Insertion sort is such a
/// loop: without this every step waits for the store of the step before.
/// Needs cfg.analyze; stale afterwards if anything changed (the result).
pub fn carry(f: *Func, s: *Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    const escaped = try s.fill(bool, f.ns + 1, false);
    simplify.escapes(f, escaped);
    var any = false;
    for (0..f.nr) |hk| {
        const h = f.rpo[hk];
        if (f.blocks[h].header != h or h == 0 or f.blocks[h].npreds != 2) continue;
        // From outside, and back.
        const in: usize = if (f.dominates(h, f.preds(h)[0])) 1 else 0;
        const last = f.preds(h)[1 - in];
        if (f.dominates(h, f.preds(h)[in]) or !f.dominates(h, last)) continue;
        var stores: [8]V = undefined;
        var ns: usize = 0;
        var done: u32 = 0;
        var v = f.blocks[h].first;
        next: while (v != none and done < max_new) {
            const l = v;
            const i = f.insts[l];
            v = i.next;
            switch (i.op) {
                .load => if (i.flags.ordered) break,
                .store, .memcpy, .memmove, .memset => {
                    if (ns == stores.len or i.flags.ordered) break;
                    stores[ns] = l;
                    ns += 1;
                    continue;
                },
                else => {
                    // It may not come back.
                    if (i.op.hasEffect()) break;
                    continue;
                },
            }
            if (i.flags.@"volatile") continue;
            const r = settle(f, simplify.range(f, l));
            if (r.off != @as(i32, @truncate(r.off))) continue;
            for (stores[0..ns]) |m| if (simplify.clobbers(f, escaped, m, r) != .no) continue :next;
            const base = through(f, h, r.base, 1 - in) orelse continue;
            const x = through(f, h, r.index, 1 - in) orelse continue;
            const w = settle(f, .{ .base = base, .index = x, .scale = r.scale, .off = r.off, .size = r.size });
            const y = lastValue(f, escaped, h, last, l, w, i.ty);
            if (y == none) continue;

            var pre = f.preds(h)[in];
            if (f.insts[f.term(pre)].op != .br) {
                const outside = pre;
                pre = try cfg.splitEdge(f, outside, cfg.edgeTo(f, outside, h));
                f.blocks[pre].depth = f.blocks[outside].depth;
                f.blocks[pre].order = f.blocks[outside].order;
                f.blocks[pre].idom = outside;
                f.blocks[pre].header = f.blocks[h].parent;
                f.blocks[h].idom = pre;
            }
            const at = f.term(pre);
            var flags = i.flags;
            flags.mark = false;
            const a = try outsideOf(f, h, at, through(f, h, r.base, in).?);
            const b = try outsideOf(f, h, at, through(f, h, r.index, in).?);
            const first = try f.before(at, .{ .op = .load, .ty = i.ty, .a = a, .b = b, .scale = r.scale, .imm = r.off, .flags = flags });
            const both = try f.newExtra(2);
            f.extra[both + in] = first;
            f.extra[both + 1 - in] = y;
            f.unlink(l);
            f.insts[l] = .{ .op = .phi, .ty = i.ty, .aux = both, .loc = i.loc };
            f.linkFirst(h, l);
            done += 1;
            any = true;
        }
    }
    return any;
}
/// With the constants of the base and of the index in `off`.
fn settle(f: *const Func, r0: Range) Range {
    var r = r0;
    while (true) {
        const d = &f.insts[r.base];
        if ((d.op != .add and d.op != .lea) or d.b != none or d.ty != .i64) break;
        r.off +%= d.imm;
        r.base = d.a;
    }
    while (r.index != none) {
        const d = &f.insts[r.index];
        if (d.op != .add or d.b != none or d.ty != .i64) break;
        r.off +%= d.imm << @intCast(r.scale);
        r.index = d.a;
    }
    return r;
}
/// `x`, of the loop `h`, as it is on the edge from predecessor `k`; null when that is not known.
fn through(f: *const Func, h: B, x: V, k: usize) ?V {
    if (x == none) return none;
    const i = &f.insts[x];
    if (i.op == .phi and i.block == h) return f.inputs(x)[k];
    if (i.op == .slot or i.op == .sym or i.op == .iconst) return x;
    return if (cfg.inLoop(f, h, i.block)) null else x;
}
/// `x` for use at `at` in front of the loop `h`: what costs nothing may be named inside only.
fn outsideOf(f: *Func, h: B, at: V, x: V) Error!V {
    if (x == none or !cfg.inLoop(f, h, f.insts[x].block)) return x;
    var i = f.insts[x];
    i.prev = none;
    i.next = none;
    return f.before(at, i);
}
/// What the memory `r` holds at the end of the block `last` of the loop `h`, if a load or store
/// on the way there says so.
fn lastValue(f: *const Func, escaped: []const bool, h: B, last: B, l: V, r: Range, ty: ir.Ty) V {
    var b = last;
    var u = f.term(b);
    for (0..100) |_| {
        while (u == none) {
            if (b == h or f.blocks[b].npreds != 1) return none;
            b = f.preds(b)[0];
            u = f.term(b);
        }
        if (u == l) return none;
        const i = &f.insts[u];
        switch (i.op) {
            .load, .store => {
                const w = settle(f, simplify.range(f, u));
                if (!i.flags.@"volatile" and i.ty == ty and w.size == r.size) if (simplify.behind(f, w, r)) |n| if (n == 0) {
                    if (i.op == .load) return u;
                    return if (f.typeOf(i.c) == ty) i.c else none;
                };
                if (i.op == .store and simplify.alias(f, escaped, w, r) != .no) return none;
            },
            .call, .memcpy, .memmove, .memset => if (simplify.clobbers(f, escaped, u, r) != .no) return none,
            else => |op| if (op.isAtomic()) return none,
        }
        if (i.flags.ordered) return none;
        u = i.prev;
    }
    return none;
}

/// What counts up is used after it went up: in terms of the new value, so that old and new do not both
/// need a register and a move between them. Needs cfg.analyze and leaves it right.
pub fn settled(f: *Func) bool {
    var any = false;
    for (f.rpo[0..f.nr]) |h| {
        if (f.blocks[h].header != h) continue;
        var x = f.blocks[h].first;
        while (x != none and f.insts[x].op == .phi) : (x = f.insts[x].next) {
            if (!f.insts[x].ty.isInt()) continue;
            for (f.preds(h), 0..) |p, k| {
                if (!f.dominates(h, p)) continue;
                const n = f.inputs(x)[k];
                const d = f.insts[n];
                if (d.op != .add or d.a != x or d.b != none or d.block != p) continue;
                // Behind it in its block.
                var v = d.next;
                while (v != none) : (v = f.insts[v].next) {
                    const i = &f.insts[v];
                    switch (i.op) {
                        .add => if (i.a != x or i.b != none) continue,
                        .load, .store => if (i.a != x or i.flags.mem) continue,
                        else => continue,
                    }
                    const by = i.imm -% d.imm;
                    if (by < std.math.minInt(i32) or by > std.math.maxInt(i32)) continue;
                    i.a = n;
                    i.imm = if (i.op == .add) ir.signExtend(by, i.ty.bits()) else by;
                    i.flags.nuw = false;
                    i.flags.nsw = false;
                    any = true;
                }
            }
        }
    }
    return any;
}

/// Counters that a loop may get: each holds a register.
const max_new = 4;

/// `i * c` in every round of a loop where `i` grows by a constant: a second counter that grows by
/// a multiple of it. Needs cfg.analyze and leaves it right.
pub fn reduce(f: *Func, s: *Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    const New = struct { phi: V, c: i64, v: V };
    var news: [max_new]New = undefined;
    const map = try s.fill(V, f.insts.len, none);
    var any = false;
    for (0..f.nr) |hk| {
        const h = f.rpo[hk];
        if (f.blocks[h].header != h or h == 0) continue;
        var n: usize = 0;
        for (f.rpo[hk..f.nr]) |b| {
            if (!cfg.inLoop(f, h, b)) continue;
            // Not worth an addition per round where it is not computed in every one.
            var always = true;
            for (f.preds(h)) |p| if (f.dominates(h, p) and !f.dominates(b, p)) {
                always = false;
            };
            if (!always) continue;
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = f.insts[v];
                if (i.op != .mul or i.b != none or !i.ty.isInt() or map[v] != none) continue;
                // One shift and addition do these.
                if (i.imm == 3 or i.imm == 5 or i.imm == 9) continue;
                // (i + k) * c is i * c + k * c.
                var x = i.a;
                var k: i64 = 0;
                if (f.insts[x].op == .add and f.insts[x].b == none) {
                    k = f.insts[x].imm;
                    x = f.insts[x].a;
                }
                if (f.insts[x].op != .phi or f.insts[x].block != h or !counts(f, h, x)) continue;
                var j: V = none;
                for (news[0..n]) |w| if (w.phi == x and w.c == i.imm) {
                    j = w.v;
                };
                if (j == none) {
                    if (n == max_new) continue;
                    j = try multiple(f, h, x, i.imm);
                    news[n] = .{ .phi = x, .c = i.imm, .v = j };
                    n += 1;
                }
                any = true;
                if (k == 0) {
                    map[v] = j;
                    continue;
                }
                const m = &f.insts[v];
                m.op = .add;
                m.a = j;
                m.imm = ir.signExtend(k *% i.imm, i.ty.bits());
                m.flags = .{};
            }
        }
    }
    if (!any) return false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |x| : (k += 1) if (x.* < map.len and map[x.*] != none) {
                x.* = map[x.*];
            };
        }
    }
    return true;
}
/// The phi `x` of the header `h` grows by a constant on every way back.
fn counts(f: *const Func, h: B, x: V) bool {
    for (f.preds(h), f.inputs(x)) |p, y| {
        if (!f.dominates(h, p)) continue;
        const i = &f.insts[y];
        if (i.op != .add or i.a != x or i.b != none) return false;
    }
    return true;
}
/// A phi that is always `x * c`.
fn multiple(f: *Func, h: B, x: V, c: i64) Error!V {
    const ty = f.insts[x].ty;
    const n = f.blocks[h].npreds;
    const at = try f.newExtra(n);
    const j = try f.make(.{ .op = .phi, .ty = ty, .aux = at, .loc = f.insts[x].loc });
    for (0..n) |k| {
        const p = f.preds(h)[k];
        const y = f.inputs(x)[k];
        const last = f.term(p);
        const loc = f.insts[last].loc;
        const by = f.insts[y].imm *% c;
        f.extra[at + k] = if (f.dominates(h, p))
            try f.before(last, .{ .op = .add, .ty = ty, .a = j, .imm = ir.signExtend(by, ty.bits()), .loc = loc })
        else if (f.constOf(y) != null)
            try f.before(last, .{ .op = .iconst, .ty = ty, .imm = ir.signExtend(by, ty.bits()), .loc = loc })
        else
            try f.before(last, .{ .op = .mul, .ty = ty, .a = y, .imm = c, .loc = loc });
    }
    f.linkFirst(h, j);
    return j;
}
