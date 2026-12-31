//! A multiplication and the addition of its result in one step (`fma`), which rounds once: faster, and
//! not the same number. So only where the program allows it: within one expression of C (`join`, for
//! `-ffp-contract=on`), or where both operations are marked `fast` (`run`).

const std = @import("std");
const ir = @import("ir.sig");
const sel = @import("select.sig");
const Func = ir.Func;
const Error = ir.Error;
const Inst = ir.Inst;
const V = ir.V;
const none = ir.none;

/// What a front end may ask `join` for: nothing, sums, or differences too (x86-64 and ARM64).
pub const Allowed = enum { none, add, all };

/// How many instructions `join` looks back.
const far = 64;

/// The `fma` for `x op y`, which the front end is about to add, or null. A product counts only when
/// nothing has used it yet: then it comes from the same expression, not from a variable.
/// `negate`: the processor also has the forms with a sign (`fma` with `imm`).
pub fn join(f: *const Func, op: ir.Op, ty: ir.Ty, x: V, y: V, negate: bool) ?Inst {
    if (!ty.isFloat() or (op != .fadd and op != .fsub) or (op == .fsub and !negate) or x == y) return null;
    if (isFresh(f, x, ty)) return .{ .op = .fma, .ty = ty, .a = f.insts[x].a, .b = f.insts[x].b, .c = y, .imm = if (op == .fsub) 2 else 0 };
    if (isFresh(f, y, ty)) return .{ .op = .fma, .ty = ty, .a = f.insts[y].a, .b = f.insts[y].b, .c = x, .imm = if (op == .fsub) 1 else 0 };
    return null;
}
fn isFresh(f: *const Func, x: V, ty: ir.Ty) bool {
    const i = &f.insts[x];
    if (i.op != .fmul or i.ty != ty or i.b == none or f.n - x > far) return false;
    // A constant is computed by the compiler, and rounds as it always did.
    if (f.insts[i.a].op == .iconst and f.insts[i.b].op == .iconst) return false;
    for (x + 1..f.n) |u| {
        const v: V = @intCast(u);
        if (f.insts[v].op == .phi) return false;
        var k: u32 = 0;
        while (f.operand(v, k)) |p| : (k += 1) if (p.* == x) return false;
    }
    return true;
}

/// Joins operations marked `fast`. `f` is analyzed; one pass over it.
pub fn run(f: *Func, s: *ir.Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    var any = false;
    for (f.insts[0..f.n]) |*i| any = any or (i.op == .fmul and i.flags.fast);
    if (!any) return false;
    const uses = try s.fill(u32, f.insts.len, 0);
    sel.count(f, uses);
    var changed = false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if ((i.op != .fadd and i.op != .fsub) or !i.flags.fast or i.b == none or i.a == i.b) continue;
            for ([_][2]V{ .{ i.a, i.b }, .{ i.b, i.a } }, 0..) |p, k| {
                const m = f.insts[p[0]];
                if (m.op != .fmul or !m.flags.fast or m.ty != i.ty or m.b == none or uses[p[0]] != 1 or m.block != b) continue;
                i.imm = if (i.op == .fadd) 0 else if (k == 0) 2 else 1;
                i.op = .fma;
                i.a = m.a;
                i.b = m.b;
                i.c = p[1];
                f.remove(p[0]);
                changed = true;
                break;
            }
        }
    }
    return changed;
}

test "join within an expression, run with fast" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 1 << 20);
    defer std.testing.allocator.free(mem);
    for ([_]ir.Op{ .fadd, .fsub }) |op| for (0..2) |side| {
        var s: ir.Scratch = .{ .mem = mem };
        var f: Func = try .init(&s, .{ .insts = 50, .blocks = 4, .extra = 50, .slots = 4 });
        const b = try f.newBlock();
        var x: [3]V = undefined;
        for (&x, 0..) |*y, k| y.* = try f.append(b, .{ .op = .param, .ty = .f64, .aux = ir.Loc.sse(@intCast(k)) });
        const m = try f.append(b, .{ .op = .fmul, .ty = .f64, .a = x[0], .b = x[1], .flags = .{ .fast = true } });
        const p: [2]V = if (side == 0) .{ m, x[2] } else .{ x[2], m };
        const sign: i64 = if (op == .fadd) 0 else if (side == 0) 2 else 1;
        const j = join(&f, op, .f64, p[0], p[1], true).?;
        try std.testing.expect(j.a == x[0] and j.b == x[1] and j.c == x[2] and j.imm == sign);
        try std.testing.expect((join(&f, op, .f64, p[0], p[1], false) == null) == (op == .fsub));
        const r = try f.append(b, .{ .op = op, .ty = .f64, .a = p[0], .b = p[1], .flags = .{ .fast = true } });
        // Now something uses it.
        try std.testing.expect(join(&f, op, .f64, p[0], p[1], true) == null);
        const e = try f.newExtra(3);
        f.extra[e..][0..3].* = .{ 1, r, ir.Loc.sse(0) };
        _ = try f.append(b, .{ .op = .ret, .aux = e });
        try @import("cfg.sig").analyze(&f, &s);
        try std.testing.expect(try run(&f, &s));
        try std.testing.expect(f.insts[r].op == .fma and f.insts[r].a == x[0] and f.insts[r].c == x[2] and f.insts[r].imm == sign and f.insts[m].op == .nop);
        try std.testing.expect(!try run(&f, &s));
    };
}
