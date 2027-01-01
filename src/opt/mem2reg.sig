//! Stack slots to values. A slot is taken apart into the ranges its loads and stores name
//! (so a struct on the stack becomes its fields), and every range that is only loaded and
//! stored whole becomes SSA values with phis.

const std = @import("std");
const ir = @import("ir.sig");
const variables = @import("variables.sig");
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
    // Splitting one copy can show the next one what its parts are.
    for (0..12) |k| if (!try round(f, s, k < 10)) return;
    unreachable;
}

/// Returns whether slots were only prepared: accesses to eight bytes that others know as
/// two times four became two, copies of sixteen bytes became two where the parts have names
/// (`pieces`), and reads of a vector's lanes became reads of the vector.
fn round(f: *Func, s: *Scratch, pieces: bool) Error!bool {
    if (f.ns == 0) return false;
    const mark = s.pos;
    defer s.pos = mark;

    // Slots whose address is used in any other way stay in memory.
    const fixed = try s.fill(bool, f.ns, false);
    for (fixed, f.slots[0..f.ns]) |*x, *slot| x.* = slot.keep;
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
    if (count == 0) return false;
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

    if (pieces and !f.big and f.ptr == .i64 and try copies(f, s, list)) return true;

    var split = false;
    var g: usize = 0;
    while (g < n) {
        const j = group(list, g);
        if (halved(f, list[g..j])) {
            for (list[g..j]) |a| if (a.size == 8) try halve(f, a.v);
            split = true;
        } else if (short(f, list[g..j])) {
            for (list[g..j]) |a| if (a.size == 16) {
                const i = f.insts[a.v];
                const x = try f.before(a.v, .{ .op = .load, .ty = .i64, .a = i.a, .imm = i.imm });
                const y = try f.before(a.v, .{ .op = .splat, .ty = .v2i64, .from = .i64, .a = x });
                const d = &f.insts[a.v];
                d.op = if (i.ty == .v2i64) .copy else .bitcast;
                d.from = if (i.ty == .v2i64) .void else .v2i64;
                d.a = y;
                d.imm = 0;
                d.flags = .{};
            };
            split = true;
        } else if (lanes(f, list[g..j])) |ty| {
            for (list[g..j]) |a| if (f.insts[a.v].ty != ty) {
                const all = try f.before(a.v, .{ .op = .load, .ty = ty, .a = f.insts[a.v].a, .imm = f.insts[a.v].imm - (a.off - list[g].off) });
                const x = &f.insts[a.v];
                x.op = .extract;
                x.from = ty;
                x.a = all;
                x.imm = (a.off - list[g].off) / a.size;
                x.flags = .{};
            };
            split = true;
        }
        g = j;
    }
    if (split) return true;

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
    var last: u32 = none;
    var bulk = false;
    while (i < n) {
        const j = group(list, i);
        if (list[i].slot != last) {
            last = list[i].slot;
            bulk = onlyMoved(f, list[i..]) > max_moved;
        }
        // No register is free for so many at once: they would go to memory again, one by one.
        if (bulk and moved(f, list[i..j])) {
            i = j;
            continue;
        }
        const whole = for (list[i..j]) |a| {
            if (a.off != list[i].off or a.size != list[i].size) break false;
        } else true;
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
    return false;
}

/// Where the accesses that overlap with the one at `i` end.
fn group(list: []const Access, i: usize) usize {
    var j = i + 1;
    var end = list[i].off + list[i].size;
    while (j < list.len and list[j].slot == list[i].slot and list[j].off < end) : (j += 1) end = @max(end, list[j].off + list[j].size);
    return j;
}

/// Sixteen bytes that are only moved, while others name parts of eight or four of them: two moves of
/// eight. Returns whether there were any.
fn copies(f: *Func, s: *Scratch, list: []const Access) Error!bool {
    var any = false;
    for (list) |a| if (a.size == 16) {
        any = true;
    };
    if (!any) return false;
    const mark = s.pos;
    defer s.pos = mark;
    // Loads that something else than a store uses.
    const before = f.n;
    const used = try s.fill(bool, before, false);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            var k: u32 = 0;
            while (f.operand(v, k)) |x| : (k += 1) if (x.* != none) {
                if (!(i.op == .store and x == &i.c and plain(i) and i.ty == f.insts[x.*].ty)) used[x.*] = true;
            };
        }
    }
    const wanted = try s.fill(bool, before, false);
    any = false;
    var g: usize = 0;
    while (g < list.len) {
        const j = group(list, g);
        defer g = j;
        var large = false;
        var small = false;
        const fine = for (list[g..j]) |a| {
            const at = a.off - list[g].off;
            switch (a.size) {
                16 => {
                    if (at % 8 != 0) break false;
                    const v = movedBy(f, a.v);
                    if (v == none or used[v]) break false;
                    large = true;
                },
                8 => {
                    if (at % 8 != 0) break false;
                    small = true;
                },
                4 => {
                    if (at % 4 != 0) break false;
                    small = true;
                },
                else => break false,
            }
        } else true;
        if (!fine or !large or !small) continue;
        for (list[g..j]) |a| if (a.size == 16) {
            wanted[movedBy(f, a.v)] = true;
            any = true;
        };
    }
    if (!any) return false;
    const parts = try s.fill([2]V, before, .{ none, none });
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const next = f.insts[v].next;
            defer v = next;
            if (v >= before) continue;
            const i = f.insts[v];
            if (i.op == .iconst and wanted[v]) {
                for (&parts[v]) |*y| y.* = try f.before(v, .{ .op = .iconst, .ty = .i64 });
            } else if (i.op == .load and wanted[v]) {
                for (&parts[v], 0..) |*y, k| y.* = try f.before(v, .{ .op = .load, .ty = .i64, .a = i.a, .imm = i.imm + 8 * @as(i64, @intCast(k)), .flags = i.flags });
            }
        }
    }
    // A store may stand in a block that comes before its load's in the order only if it is never
    // reached from it: all loads are done.
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const next = f.insts[v].next;
            defer v = next;
            if (v >= before) continue;
            const i = f.insts[v];
            if (i.op != .store or i.c == none or i.c >= before or !wanted[i.c]) continue;
            for (parts[i.c], 0..) |y, k| _ = try f.before(v, .{ .op = .store, .ty = .i64, .a = i.a, .c = y, .imm = i.imm + 8 * @as(i64, @intCast(k)), .flags = i.flags });
            f.remove(v);
        }
    }
    for (wanted, 0..) |w, v| if (w) f.remove(@intCast(v));
    return true;
}
/// Parts of sixteen bytes of one slot that are only copied.
const max_moved = 8;
/// How many parts of the slot that `list` starts with are only copied from place to place.
fn onlyMoved(f: *const Func, list: []const Access) u32 {
    var n: u32 = 0;
    var i: usize = 0;
    while (i < list.len and list[i].slot == list[0].slot) {
        const j = group(list, i);
        n += @intFromBool(moved(f, list[i..j]));
        i = j;
    }
    return n;
}
/// This part is copied from somewhere and to somewhere. What nobody reads goes away.
fn moved(f: *const Func, list: []const Access) bool {
    var read = false;
    for (list) |a| {
        if (a.size != 16 or movedBy(f, a.v) == none) return false;
        if (f.insts[a.v].op == .load) read = true;
    }
    return read;
}
fn plain(i: *const ir.Inst) bool {
    return i.b == none and !i.flags.@"volatile" and !i.flags.ordered;
}
/// The load or the zero that an access of sixteen bytes moves.
fn movedBy(f: *const Func, v: V) V {
    const i = &f.insts[v];
    if (!i.ty.isVec() or !plain(i)) return none;
    if (i.op == .load) return if (i.from == .void) v else none;
    const x = &f.insts[i.c];
    if (x.ty != i.ty) return none;
    if (x.op == .iconst and x.imm == 0) return i.c;
    return if (x.op == .load and plain(x) and x.from == .void) i.c else none;
}

/// Integers of eight bytes and parts of four, and nothing else.
fn halved(f: *const Func, list: []const Access) bool {
    var four = false;
    var eight = false;
    for (list) |a| {
        if ((a.off -% list[0].off) & 3 != 0) return false;
        if (a.size == 4) four = true else if (f.insts[a.v].ty == .i64) eight = true else return false;
    }
    return four and eight;
}
/// Vectors read where only the first eight bytes are ever written: what the rest is does not matter.
fn short(f: *const Func, list: []const Access) bool {
    if (f.big or f.ptr != .i64) return false;
    var any = false;
    for (list) |a| {
        if (a.off != list[0].off) return false;
        const i = &f.insts[a.v];
        if (a.size == 16) {
            if (i.op != .load or !i.ty.isVec() or i.from != .void) return false;
            any = true;
        } else if (a.size != 8) return false;
    }
    return any and list.len > 1;
}
/// One vector type, and reads of single lanes of it.
fn lanes(f: *const Func, list: []const Access) ?ir.Ty {
    // The lanes have another order then.
    if (f.big) return null;
    const ty = for (list) |a| {
        if (f.insts[a.v].ty.isVec()) break f.insts[a.v].ty;
    } else return null;
    const e = ty.elem();
    if (e.size() < 4) return null;
    var some = false;
    for (list) |a| {
        const i = &f.insts[a.v];
        const at = a.off - list[0].off;
        if (i.ty == ty) {
            if (at != 0) return null;
            continue;
        }
        if (i.op != .load or i.ty != e or at % a.size != 0 or at + a.size > ty.size()) return null;
        some = true;
    }
    return if (some) ty else null;
}
fn halve(f: *Func, v: V) Error!void {
    const i = f.insts[v];
    const first: i64 = if (f.big) 4 else 0;
    if (i.op == .store) {
        for (0..2) |k| {
            var x = i.c;
            if (k == 1) x = try f.before(v, .{ .op = .shr, .ty = .i64, .a = x, .imm = 32 });
            x = try f.before(v, .{ .op = .trunc, .ty = .i32, .from = .i64, .a = x });
            _ = try f.before(v, .{ .op = .store, .ty = .i32, .a = i.a, .c = x, .imm = i.imm + (first ^ (4 * @as(i64, @intCast(k)))) });
        }
        f.remove(v);
        return;
    }
    var x: [2]V = undefined;
    for (&x, 0..) |*y, k| {
        y.* = try f.before(v, .{ .op = .load, .ty = .i32, .a = i.a, .imm = i.imm + (first ^ (4 * @as(i64, @intCast(k)))) });
        y.* = try f.before(v, .{ .op = .zext, .ty = .i64, .from = .i32, .a = y.* });
    }
    const hi = try f.before(v, .{ .op = .shl, .ty = .i64, .a = x[1], .imm = 32 });
    const j = &f.insts[v];
    j.op = .@"or";
    j.a = x[0];
    j.b = hi;
    j.imm = 0;
    j.flags = .{};
}

/// Loads of eight bytes of which only the halves are used become loads of the halves.
/// Returns whether there were any.
pub fn halves(f: *Func, s: *Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    const before = f.insts.len;
    // 1: used as a whole
    const whole = try s.fill(bool, before, false);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .trunc and i.ty == .i32) continue;
            var k: u32 = 0;
            while (f.operand(v, k)) |x| : (k += 1) if (x.* != none) {
                if (!(i.op == .shr and i.b == none and i.imm == 32 and i.ty == .i64)) whole[x.*] = true;
            };
        }
    }
    // A shift that is used whole uses the load.
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .shr and whole[v]) whole[i.a] = true;
        }
    }
    const part = try s.fill([2]V, before, .{ none, none });
    var any = false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            if (v >= before) continue;
            const i = f.insts[v];
            if (i.op != .trunc or i.ty != .i32) continue;
            const x = &f.insts[i.a];
            const hi = x.op == .shr and x.b == none and x.imm == 32 and x.ty == .i64;
            const l = if (hi) x.a else i.a;
            const d = f.insts[l];
            if (d.op != .load or d.ty != .i64 or d.from != .void or d.flags.@"volatile" or d.flags.ordered or whole[l]) continue;
            if (d.imm > std.math.maxInt(i32) - 8) continue;
            const y = &part[l][@intFromBool(hi)];
            if (y.* == none) {
                var n = d;
                n.ty = .i32;
                if (hi != f.big) n.imm += 4;
                n.prev = none;
                n.next = none;
                y.* = try f.before(l, n);
            }
            const t = &f.insts[v];
            t.op = .copy;
            t.a = y.*;
            t.from = .void;
            any = true;
        }
    }
    return any;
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
        const slot = list[0].slot;
        const follows = variables.follows(f, slot);
        if (f.slots[slot].name != 0) f.slots[slot].apart = true;
        if (loads == 0) {
            if (follows) unread(f, list);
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
            var from: u32 = if (follows) f.vars.ends[b][0] else 0;
            var v = f.blocks[b].first;
            while (v != none) {
                const nx = f.insts[v].next;
                if (f.insts[v].flags.mark) {
                    const i = &f.insts[v];
                    if (i.op == .store) {
                        if (follows) {
                            variables.track(f, slot, list[0].off, list[0].size, from, i.loc + 1, cur);
                            from = i.loc + 1;
                        }
                        cur = p.find(i.c);
                        if (f.typeOf(cur) != ty) {
                            cur = try f.before(v, .{ .op = .bitcast, .ty = ty, .from = f.typeOf(cur), .a = cur });
                        }
                        f.remove(v);
                    } else if (i.ty == ty) {
                        p.repl[v] = cur;
                        f.replaced(v, cur);
                        f.remove(v);
                    } else {
                        i.* = .{ .op = .bitcast, .ty = i.ty, .from = ty, .a = cur, .block = b, .prev = i.prev, .next = i.next, .loc = i.loc, .flags = .{ .mark = true } };
                    }
                }
                v = nx;
            }
            p.out[b] = cur;
            if (follows) variables.track(f, slot, list[0].off, list[0].size, from, f.vars.ends[b][1] + 1, cur);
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
                    f.replaced(v, only);
                    f.remove(v);
                    changed = true;
                }
            }
        }
    }

    /// What is stored in a variable that nobody reads: a debugger may.
    fn unread(f: *Func, list: []const Access) void {
        for (list) |a| f.insts[a.v].flags.mark = true;
        for (list) |a| {
            const i = &f.insts[a.v];
            var end = f.vars.ends[i.block][1] + 1;
            var v = i.next;
            while (v != none) : (v = f.insts[v].next) if (f.insts[v].flags.mark) {
                end = f.insts[v].loc + 1;
                break;
            };
            variables.track(f, a.slot, a.off, a.size, i.loc + 1, end, i.c);
        }
        for (list) |a| f.insts[a.v].flags.mark = false;
    }

    /// Never stored: any value will do.
    fn undef(f: *Func, ty: ir.Ty) Error!V {
        const v = try f.make(.{ .op = .iconst, .ty = ty });
        f.linkFirst(0, v);
        return v;
    }
};
