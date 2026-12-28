//! Stack slots to values. A slot is taken apart into the ranges its loads and stores name
//! (so a struct on the stack becomes its fields), and every range that is only loaded and
//! stored whole becomes SSA values with phis.

const std = @import("std");
const ir = @import("ir.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;

const Access = struct { slot: u32, off: u32, size: u32, v: V };
const Var = struct { first: u32, ty: ir.Ty };

/// Needs cfg.analyze. Values keep their places; replaced loads are resolved everywhere.
pub fn run(f: *Func, s: *Scratch) Error!void {
    if (f.ns == 0) return;
    const mark = s.pos;
    defer s.pos = mark;

    // Slots whose address is used in any other way stay in memory.
    const fixed = try s.fill(bool, f.ns, false);
    var count: usize = 0;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* == none) continue;
                const d = &f.insts[p.*];
                if (d.op != .slot) continue;
                if (k == 0 and (i.op == .load or i.op == .store) and i.b == none and !i.flags.@"volatile" and
                    d.imm + i.imm >= 0 and d.imm + i.imm + i.ty.size() <= f.slots[d.aux].size)
                {
                    count += 1;
                } else fixed[d.aux] = true;
            }
        }
    }
    if (count == 0) return;
    const acc = try s.take(Access, count);
    var n: usize = 0;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op != .load and i.op != .store) continue;
            const d = &f.insts[i.a];
            if (d.op != .slot or fixed[d.aux]) continue;
            acc[n] = .{ .slot = d.aux, .off = @intCast(d.imm + i.imm), .size = i.ty.size(), .v = v };
            n += 1;
        }
    }
    const list = acc[0..n];
    std.mem.sortUnstable(Access, list, {}, struct {
        fn less(_: void, a: Access, b: Access) bool {
            if (a.slot != b.slot) return a.slot < b.slot;
            if (a.off != b.off) return a.off < b.off;
            return a.v < b.v;
        }
    }.less);

    var p: Promote = .{
        .f = f,
        .repl = try s.fill(V, f.insts.len, none),
        .in = try s.fill(V, f.nb, none),
        .out = try s.fill(V, f.nb, none),
        .state = try s.fill(u8, f.nb, 0),
        .touched = try s.take(B, f.nb),
        .work = try s.take(B, f.nb),
        .phis = try s.take(V, f.nb),
    };
    var i: usize = 0;
    while (i < n) {
        // One group: everything that overlaps.
        var j = i + 1;
        var end = list[i].off + list[i].size;
        var whole = true;
        while (j < n and list[j].slot == list[i].slot and list[j].off < end) : (j += 1) {
            if (list[j].off != list[i].off or list[j].size != list[i].size) whole = false;
            end = @max(end, list[j].off + list[j].size);
        }
        if (whole) try p.one(list[i..j]);
        i = j;
    }
    // Resolve every use.
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |x| : (k += 1) x.* = p.find(x.*);
        }
    }
}

const Promote = struct {
    f: *Func,
    repl: []V,
    in: []V,
    out: []V,
    /// 1: the value is wanted at the block's start, 2: stored in it, 4: listed in touched
    state: []u8,
    touched: []B,
    work: []B,
    phis: []V,

    fn find(p: *Promote, v0: V) V {
        var v = v0;
        if (v == none) return v;
        while (p.repl[v] != none) v = p.repl[v];
        // Shorten the chain.
        var x = v0;
        while (p.repl[x] != none) {
            const nx = p.repl[x];
            p.repl[x] = v;
            x = nx;
        }
        return v;
    }

    fn one(p: *Promote, list: []const Access) Error!void {
        const f = p.f;
        const ty = f.insts[list[0].v].ty;
        var loads: usize = 0;
        for (list) |a| if (f.insts[a.v].op == .load) {
            loads += 1;
        };
        if (loads == 0) {
            for (list) |a| f.remove(a.v);
            return;
        }
        var nt: usize = 0;
        defer for (p.touched[0..nt]) |b| {
            p.in[b] = none;
            p.out[b] = none;
            p.state[b] = 0;
        };
        // What each block does first; blocks that load before they store want a value.
        // `mark` says an instruction belongs to this variable.
        for (list) |a| f.insts[a.v].flags.mark = true;
        defer for (list) |a| {
            f.insts[a.v].flags.mark = false;
        };
        var nw: usize = 0;
        for (list) |a| {
            const b = f.insts[a.v].block;
            if (p.state[b] & 4 != 0) continue;
            p.state[b] |= 4;
            p.touched[nt] = b;
            nt += 1;
            var v = f.blocks[b].first;
            var first = true;
            while (v != none) : (v = f.insts[v].next) if (f.insts[v].flags.mark) {
                if (f.insts[v].op == .store) {
                    p.state[b] |= 2;
                } else if (first) {
                    p.state[b] |= 1;
                    p.work[nw] = b;
                    nw += 1;
                }
                first = false;
            };
        }
        // Where the value is live on entry.
        while (nw > 0) {
            nw -= 1;
            const b = p.work[nw];
            for (f.preds(b)) |q| {
                if (p.state[q] & 3 != 0) continue;
                p.state[q] |= 1;
                if (p.state[q] & 4 == 0) {
                    p.state[q] |= 4;
                    p.touched[nt] = q;
                    nt += 1;
                }
                p.work[nw] = q;
                nw += 1;
            }
        }
        // In order: the value on entry, then through the block.
        const touched = p.touched[0..nt];
        std.mem.sortUnstable(B, touched, f, struct {
            fn less(g: *Func, a: B, b: B) bool {
                return g.blocks[a].order < g.blocks[b].order;
            }
        }.less);
        var np: usize = 0;
        for (touched) |b| {
            var cur: V = none;
            if (p.state[b] & 1 != 0) {
                const preds = f.preds(b);
                if (preds.len == 0) {
                    cur = try undef(f, ty);
                } else {
                    var same = p.out[preds[0]];
                    for (preds) |q| if (p.out[q] != same) {
                        same = none;
                    };
                    if (same != none) {
                        cur = same;
                    } else if (preds.len == 1) {
                        cur = try undef(f, ty);
                    } else {
                        const at = try f.newExtra(@intCast(preds.len));
                        cur = try f.make(.{ .op = .phi, .ty = ty, .aux = at });
                        f.linkFirst(b, cur);
                        p.phis[np] = cur;
                        np += 1;
                    }
                }
            }
            p.in[b] = cur;
            var v = f.blocks[b].first;
            while (v != none) {
                const nx = f.insts[v].next;
                if (f.insts[v].flags.mark) {
                    const i = &f.insts[v];
                    if (i.op == .store) {
                        cur = p.find(i.c);
                        if (f.typeOf(cur) != ty) {
                            cur = try f.before(v, .{ .op = .bitcast, .ty = ty, .from = f.typeOf(cur), .a = cur });
                        }
                        f.remove(v);
                    } else if (i.ty == ty) {
                        p.repl[v] = cur;
                        f.remove(v);
                    } else {
                        i.* = .{ .op = .bitcast, .ty = i.ty, .from = ty, .a = cur, .block = b, .prev = i.prev, .next = i.next, .loc = i.loc, .flags = .{ .mark = true } };
                    }
                }
                v = nx;
            }
            p.out[b] = cur;
        }
        for (p.phis[0..np]) |v| {
            const in = f.inputs(v);
            for (f.preds(f.insts[v].block), in) |q, *x| {
                x.* = p.out[q];
                if (x.* == none) x.* = try undef(f, ty);
            }
        }
        // Phis that only choose between themselves and one value.
        var changed = true;
        while (changed) {
            changed = false;
            for (p.phis[0..np]) |v| {
                if (f.insts[v].op != .phi) continue;
                var only: V = none;
                for (f.inputs(v)) |x| {
                    const y = p.find(x);
                    if (y == v or y == only) continue;
                    if (only != none) {
                        only = none;
                        break;
                    }
                    only = y;
                } else {
                    if (only == none) continue;
                    p.repl[v] = only;
                    f.remove(v);
                    changed = true;
                }
            }
        }
    }

    /// Never stored: any value will do.
    fn undef(f: *Func, ty: ir.Ty) Error!V {
        const v = try f.make(.{ .op = .iconst, .ty = ty });
        f.linkFirst(0, v);
        return v;
    }
};
