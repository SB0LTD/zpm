//! What a copy of a function costs at one call: with the arguments that are known there, tests are
//! decided and whole ways through it go away. Nothing is changed; the copy itself is simplified later.

const std = @import("std");
const ir = @import("ir.sig");
const inliner = @import("inline.sig");
const simplify = @import("simplify.sig");
const Func = ir.Func;
const V = ir.V;
const none = ir.none;

/// Like `whole.cost`, of `g` at `call` in `f`. Loops count as if they ran with unknown values, and
/// memory is not followed: never less than what stays.
pub fn cost(f: *const Func, call: V, g: inliner.Body, s: *ir.Scratch) ir.Error!u32 {
    const mark = s.pos;
    defer s.pos = mark;
    const args = f.args(call);
    const value = try s.fill(?i64, g.insts.len, null);
    const reached = try s.fill(bool, g.blocks.len, false);
    // By the edge: bit 0 and 1 for the two successors of a block.
    const taken = try s.fill(u2, g.blocks.len, 0);
    var n: u32 = 0;
    for (g.blocks, 0..) |*x, b| {
        const preds = g.extra[x.preds..][0..x.npreds];
        // Without a list of predecessors, or with one that comes later, it may always be reached.
        var later = b == 0 or x.npreds == 0;
        for (preds) |p| {
            if (p >= b) {
                later = true;
            } else if (reached[p] and g.insts[g.blocks[p].last].op == .table) {
                reached[b] = true;
            } else if (reached[p]) for (g.blocks[p].succ, 0..) |q, k| {
                if (q == b and taken[p] & (@as(u2, 1) << @intCast(k)) != 0) reached[b] = true;
            };
        }
        // A loop is entered from above: then the way in decides.
        const entered = for (preds) |p| {
            if (p < b) break true;
        } else false;
        if (later and !entered) reached[b] = true;
        if (!reached[b]) continue;
        taken[b] = 3;
        var v = x.first;
        while (v != none) : (v = g.insts[v].next) {
            const i = &g.insts[v];
            switch (i.op) {
                .nop, .slot, .br, .ret, .callres => {},
                .param => {
                    var k: usize = 0;
                    while (k < args.len) : (k += 2) if (args[k + 1] == i.aux) {
                        if (i.ty.isInt()) value[v] = f.constOf(args[k]);
                    };
                },
                .iconst => if (i.ty.isInt()) {
                    value[v] = i.imm;
                },
                .copy => value[v] = value[i.a],
                .phi => value[v] = phi(g, value, reached, taken, @intCast(b), v),
                .store => n += @intFromBool(!arrives(g.insts, i)),
                .call => n += 3 + g.extra[i.info + ir.Call.words - 1],
                .cbr => if (i.a != none and value[i.a] != null) {
                    taken[b] = if (value[i.a].? & 0xff != 0) 1 else 2;
                } else {
                    n += 1;
                },
                else => if (fold(g, value, i)) |y| {
                    value[v] = y;
                } else {
                    n += 1;
                },
            }
        }
    }
    return n;
}

/// What came on the stack goes to a place of the function's own: a copy takes it from where the
/// caller has it.
pub fn arrives(insts: []const ir.Inst, i: *const ir.Inst) bool {
    if (i.op != .store or i.c == none) return false;
    const x = &insts[i.c];
    const loc: ir.Loc = @bitCast(x.aux);
    return x.op == .param and loc.kind == .stack;
}

fn phi(g: inliner.Body, value: []const ?i64, reached: []const bool, taken: []const u2, b: ir.B, v: V) ?i64 {
    const x = &g.blocks[b];
    const i = &g.insts[v];
    var r: ?i64 = null;
    for (g.extra[x.preds..][0..x.npreds], g.extra[i.aux..][0..x.npreds]) |p, y| {
        if (p >= b) return null;
        if (!reached[p]) continue;
        const comes = g.insts[g.blocks[p].last].op == .table or for (g.blocks[p].succ, 0..) |q, k| {
            if (q == b and taken[p] & (@as(u2, 1) << @intCast(k)) != 0) break true;
        } else false;
        if (!comes) continue;
        const z = value[y] orelse return null;
        if (r != null and r.? != z) return null;
        r = z;
    }
    return r;
}

fn fold(g: inliner.Body, value: []const ?i64, i: *const ir.Inst) ?i64 {
    if (!i.ty.isInt()) return null;
    if (i.a == none) return null;
    const x = value[i.a];
    const bits = i.ty.bits();
    if (bits > 64) return null;
    const y: ?i64 = if (i.b == none) i.imm else value[i.b];
    return switch (i.op) {
        .add, .sub, .mul, .@"and", .@"or", .xor, .shl, .shr, .sar, .udiv, .urem, .sdiv, .srem => {
            if (x == null or y == null) {
                const k = x orelse y orelse return null;
                return if (k == 0 and (i.op == .@"and" or i.op == .mul)) 0 else null;
            }
            return simplify.foldInt(i.op, x.?, y.?, bits);
        },
        .icmp => if (x != null and y != null) @intFromBool(i.cc.eval(x.?, y.?, bits)) else null,
        .zext => if (x != null and g.insts[i.a].ty.isInt() and i.from.isInt() and i.from.bits() <= 64) ir.zeroExtend(x.?, i.from.bits()) else null,
        .sext => if (x != null and i.from.isInt() and i.from.bits() <= 64) ir.signExtend(x.?, i.from.bits()) else null,
        .trunc => if (x != null) ir.signExtend(x.?, bits) else null,
        .select => if (x) |c| value[if (c & 0xff != 0) i.b else i.c] else null,
        else => null,
    };
}

test "the cost where an argument is known" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 4 << 20);
    defer std.testing.allocator.free(mem);
    var s: ir.Scratch = .{ .mem = mem };
    const caps: ir.Caps = .{ .insts = 200, .blocks = 40, .extra = 400, .slots = 10 };
    // g(x, n): if (n < 16) return x + n; return x * n * n * n;
    var g: Func = try .init(&s, caps);
    {
        const b = try g.newBlock();
        const small = try g.newBlock();
        const large = try g.newBlock();
        const x = try g.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(7) });
        const n = try g.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(6) });
        const c = try g.append(b, .{ .op = .icmp, .ty = .i64, .cc = .ult, .a = n, .imm = 16 });
        _ = try g.append(b, .{ .op = .cbr, .a = c });
        g.blocks[b].succ = .{ small, large };
        const y = try g.append(small, .{ .op = .add, .ty = .i64, .a = x, .b = n });
        var z = x;
        for (0..3) |_| z = try g.append(large, .{ .op = .mul, .ty = .i64, .a = z, .b = n });
        for ([_]ir.B{ small, large }, [_]V{ y, z }) |to, r| {
            const e = try g.newExtra(3);
            g.extra[e..][0..3].* = .{ 1, r, ir.Loc.gp(0) };
            _ = try g.append(to, .{ .op = .ret, .aux = e });
        }
    }
    try std.testing.expect(try @import("compact.sig").run(&g, &s));
    const body = try @import("compact.sig").body(&g, &s);
    for ([_]?i64{ null, 8, 40 }, [_]u32{ 6, 1, 3 }) |n, want| {
        var f: Func = try .init(&s, caps);
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(7) });
        const y = try f.append(b, if (n) |k| .{ .op = .iconst, .ty = .i64, .imm = k } else .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(6) });
        const info = try f.newExtra(ir.Call.words + 4);
        f.extra[info..][0 .. ir.Call.words + 4].* = .{ 0xfff, 0, ir.Loc.gp(0), none, 0, 0, 0, none, none, none, none, none, none, 2, x, ir.Loc.gp(7), y, ir.Loc.gp(6) };
        const r = try f.append(b, .{ .op = .call, .ty = .i64, .aux = 3, .info = info });
        try std.testing.expectEqual(want, try cost(&f, r, body, &s));
    }
}
