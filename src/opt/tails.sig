//! Blocks that do the same and go on to the same place become one: ways out that clean up, errors.
//!
//! Only whole blocks, of the same loop. What they compute may differ in name only: used by later
//! blocks through a phi at most, which then gets the same from both. With `Func.apart` a call keeps
//! its place in the source, so two calls from different lines stay two.

const std = @import("std");
const ir = @import("ir.sig");
const variables = @import("variables.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// Instructions in a block that is looked at.
const max_len = 48;
/// Fewer than this are not worth a jump.
const min_len = 3;
/// Blocks with the same hash that one is compared with.
const max_tries = 6;

/// Needs `cfg.analyze`; when it returns true, that has to be done again.
pub fn run(f: *Func, s: *Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    if (f.nr < 3) return false;
    // Values that others use, but for phis right behind their block.
    const far = try s.fill(bool, f.n, false);
    for (f.rpo[0..f.nr]) |b| {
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
    const twin = try s.fill(V, f.n, none);
    const size = std.math.ceilPowerOfTwo(u32, f.nr) catch return false;
    const heads = try s.fill(B, size, none);
    const chain = try s.fill(B, f.nb, none);
    const hashes = try s.fill(u32, f.nb, 0);
    var changed = false;
    for (f.rpo[0..f.nr]) |b| {
        const h = hash(f, b) orelse continue;
        hashes[b] = h;
        const head = &heads[h & (size - 1)];
        var a = head.*;
        const other = for (0..max_tries) |_| {
            if (a == none) break none;
            if (hashes[a] == h and isSame(f, a, b, far, twin)) break a;
            a = chain[a];
        } else none;
        if (other == none) {
            chain[b] = head.*;
            head.* = b;
            continue;
        }
        // Whoever comes from there has other values in the variables.
        var v = f.blocks[other].first;
        while (v != none) : (v = f.insts[v].next) variables.shared(f, v);
        for (f.preds(b)) |p| for (f.succs(p)) |*q| if (q.* == b) {
            q.* = other;
        };
        f.blocks[b].succ = .{ none, none };
        changed = true;
    }
    return changed;
}

/// null: a block that stays as it is.
fn hash(f: *const Func, b: B) ?u32 {
    const blk = &f.blocks[b];
    if (b == 0 or blk.header == b or blk.first == none) return null;
    // What follows an `invoke` has one way in.
    for (f.preds(b)) |p| if (f.insts[f.term(p)].op == .invoke) return null;
    var h: u64 = blk.succ[0];
    var n: usize = 0;
    var work: usize = 0;
    var v = blk.first;
    while (v != none) : (v = f.insts[v].next) {
        const i = &f.insts[v];
        if (n == max_len) return null;
        n += 1;
        switch (i.op) {
            .load, .store, .memcpy, .memmove, .memset, .call, .callres, .br, .trap => {},
            .ret => if (i.imm != 0) return null,
            else => if (!i.op.isPure()) return null,
        }
        switch (i.op) {
            .iconst, .slot, .sym, .br, .ret => {},
            else => work += 1,
        }
        h = mix(h, @backingInt(i.op));
        h = mix(h, @backingInt(i.ty));
        h = mix(h, @bitCast(i.imm));
        var k: u32 = 0;
        while (f.operand(v, k)) |p| : (k += 1) {
            h = mix(h, if (p.* != none and f.insts[p.*].block == b) 1 else p.*);
        }
    }
    if (work < min_len) return null;
    return @truncate(h ^ (h >> 32));
}
fn mix(h: u64, x: u64) u64 {
    return (std.math.rotl(u64, h, 13) ^ x) *% 0x9e3779b97f4a7c15;
}

/// `twin`: for each value of `b` the one of `a`, written before it is read.
fn isSame(f: *const Func, a: B, b: B, far: []const bool, twin: []V) bool {
    const x = &f.blocks[a];
    const y = &f.blocks[b];
    if (x.succ[0] != y.succ[0] or x.succ[1] != y.succ[1] or x.header != y.header) return false;
    var va = x.first;
    var vb = y.first;
    while (va != none and vb != none) {
        const i = &f.insts[va];
        const j = &f.insts[vb];
        if (far[vb] or i.op != j.op or i.ty != j.ty or i.cc != j.cc or i.scale != j.scale or i.from != j.from or i.imm != j.imm) return false;
        if (@as(u8, @bitCast(i.flags)) != @as(u8, @bitCast(j.flags))) return false;
        switch (i.op) {
            .call => {
                if (!samePlace(f, i.loc, j.loc) or i.aux != j.aux) return false;
                const n = ir.Call.words;
                if (!std.mem.eql(u32, f.extra[i.info..][0..n], f.extra[j.info..][0..n])) return false;
                if (!samePlaces(f.args(va), f.args(vb))) return false;
            },
            .ret => if (!samePlaces(f.rets(va), f.rets(vb))) return false,
            .trap => if (!samePlace(f, i.loc, j.loc) or i.aux != j.aux) return false,
            else => if (i.aux != j.aux or i.info != j.info) return false,
        }
        var k: u32 = 0;
        while (f.operand(vb, k)) |q| : (k += 1) {
            const p = f.operand(va, k) orelse return false;
            if (p.* != meant(f, b, q.*, twin)) return false;
        }
        twin[vb] = va;
        va = i.next;
        vb = j.next;
    }
    if (va != vb) return false;
    const to = x.succ[0];
    if (to == none) return true;
    // What comes behind gets the same from both.
    var from: [2]usize = .{ none, none };
    for (f.preds(to), 0..) |p, k| {
        if (p == a) from[0] = k;
        if (p == b) from[1] = k;
    }
    if (from[0] == none or from[1] == none) return false;
    var v = f.blocks[to].first;
    while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
        const in = f.inputs(v);
        if (in[from[0]] != meant(f, b, in[from[1]], twin)) return false;
    }
    return true;
}
/// Whether instructions of these places may be one.
fn samePlace(f: *const Func, x: u32, y: u32) bool {
    return !f.apart or f.placeOf(x) == f.placeOf(y);
}
fn meant(f: *const Func, b: B, v: V, twin: []const V) V {
    return if (v != none and f.insts[v].block == b) twin[v] else v;
}
/// The locations of (value, location) pairs.
fn samePlaces(x: []const u32, y: []const u32) bool {
    if (x.len != y.len) return false;
    var k: usize = 1;
    while (k < x.len) : (k += 2) if (x[k] != y[k]) return false;
    return true;
}

test "traps of different lines" {
    const t = @import("testing.sig");
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 1 << 20);
    defer std.testing.allocator.free(mem);
    for ([_]bool{ true, false }) |apart| for (1..3) |lines| {
        var s: Scratch = .{ .mem = mem };
        var f: Func = try .init(&s, .{ .insts = 100, .blocks = 10, .extra = 200, .slots = 4 });
        f.apart = apart;
        const top = try f.newBlock();
        const ways = [2]B{ try f.newBlock(), try f.newBlock() };
        const glob = try f.append(top, .{ .op = .param, .ty = .i64, .aux = t.params[0].loc });
        const c = try f.append(top, .{ .op = .icmp, .ty = .i64, .cc = .ugt, .a = glob, .imm = 5 });
        _ = try f.append(top, .{ .op = .cbr, .a = c });
        f.blocks[top].succ = ways;
        for (ways, 0..) |b, k| {
            const loc: u32 = @intCast(k % lines + 1);
            const y = try f.append(b, .{ .op = .load, .ty = .i64, .a = glob, .imm = 8, .loc = loc });
            const n = try f.append(b, .{ .op = .mul, .ty = .i64, .a = y, .imm = 7, .loc = loc });
            _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = glob, .imm = 16, .c = n, .loc = loc });
            _ = try f.append(b, .{ .op = .trap, .loc = loc });
        }
        try @import("cfg.sig").analyze(&f, &s);
        try std.testing.expectEqual(!apart or lines == 1, try run(&f, &s));
    };
}

test "two ways that do the same become one" {
    const t = @import("testing.sig");
    const cfg = @import("cfg.sig");
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 1 << 20);
    defer std.testing.allocator.free(mem);
    // What differs: nothing, a constant, the lines, what the phi gets.
    for (0..4) |how| {
        var s: Scratch = .{ .mem = mem };
        var f: Func = try .init(&s, .{ .insts = 100, .blocks = 10, .extra = 200, .slots = 4 });
        const top = try f.newBlock();
        const ways = [2]B{ try f.newBlock(), try f.newBlock() };
        const end = try f.newBlock();
        const glob = try f.append(top, .{ .op = .param, .ty = .i64, .aux = t.params[0].loc });
        const x = try f.append(top, .{ .op = .param, .ty = .i64, .aux = t.params[2].loc });
        const c = try f.append(top, .{ .op = .icmp, .ty = .i64, .cc = .ugt, .a = x, .imm = 5 });
        _ = try f.append(top, .{ .op = .cbr, .a = c });
        f.blocks[top].succ = ways;
        var out: [2]V = undefined;
        for (ways, &out, 0..) |b, *o, k| {
            const loc: u32 = if (how == 2) @intCast(k + 1) else 1;
            const y = try f.append(b, .{ .op = .load, .ty = .i64, .a = glob, .imm = 8, .loc = loc });
            const z = try f.append(b, .{ .op = .add, .ty = .i64, .a = y, .b = x, .loc = loc });
            const n = try f.append(b, .{ .op = .mul, .ty = .i64, .a = z, .imm = if (how == 1 and k == 1) 7 else 5, .loc = loc });
            _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = glob, .imm = 16, .c = n, .loc = loc });
            _ = try f.append(b, .{ .op = .br });
            f.blocks[b].succ = .{ end, none };
            o.* = if (how == 3 and k == 1) y else z;
        }
        const at = try f.newExtra(2);
        f.extra[at..][0..2].* = ways;
        f.blocks[end].preds = at;
        f.blocks[end].npreds = 2;
        const in = try f.newExtra(2);
        f.extra[in..][0..2].* = out;
        const r = try f.append(end, .{ .op = .phi, .ty = .i64, .aux = in });
        const e = try f.newExtra(3);
        f.extra[e..][0..3].* = .{ 1, r, ir.Loc.gp(0) };
        _ = try f.append(end, .{ .op = .ret, .aux = e });
        try cfg.analyze(&f, &s);
        var want: [2]t.Outcome = undefined;
        for (&want, 0..) |*w, k| w.* = try t.interpret(&f, &s, .{ @bitCast(@as(i64, t.base)), 0, 3 + 4 * k, 0, 0, 0, 0, 0 }, 1000, false);
        const done = try run(&f, &s);
        try std.testing.expectEqual(how == 0 or how == 2, done);
        try cfg.analyze(&f, &s);
        try std.testing.expectEqual(@as(u32, if (done) 3 else 4), f.nr);
        for (want, 0..) |w, k| try std.testing.expect(std.meta.eql(w, try t.interpret(&f, &s, .{ @bitCast(@as(i64, t.base)), 0, 3 + 4 * k, 0, 0, 0, 0, 0 }, 1000, false)));
        try std.testing.expect(!try run(&f, &s));
    }
}
