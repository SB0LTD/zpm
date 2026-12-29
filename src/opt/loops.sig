//! Loops: rotation (the test moves to the bottom, with one copy in front) and moving work
//! that is the same in every round in front of the loop.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const simplify = @import("simplify.sig");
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
            for (&f.blocks[p].succ) |*q| if (q.* == h) {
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
        const split = f.blocks[outside].succ[1] != none;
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
                    pre = try cfg.splitEdge(f, outside, if (f.blocks[outside].succ[0] == h) 0 else 1);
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
