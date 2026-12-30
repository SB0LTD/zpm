//! Multi-way branches for processors that have no jump through a table: comparisons that halve
//! what is left.

const std = @import("std");
const ir = @import("ir.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// From `start` to the next one's start everything goes to `to`.
const Run = struct { start: u32, to: B };

/// Turns every `table` into `cbr`s. No block may have phis yet, and nothing of cfg.sig is
/// needed or kept. Returns whether there was one.
pub fn lower(f: *Func, s: *Scratch) Error!bool {
    var changed = false;
    for (0..f.nb) |k| {
        const b: B = @intCast(k);
        const t = f.term(b);
        if (t == none or f.insts[t].op != .table) continue;
        const mark = s.pos;
        defer s.pos = mark;
        const to = f.succs(b);
        const list = f.entries(t);
        const runs = try s.take(Run, list.len + 1);
        var n: usize = 0;
        for (list, 0..) |x, i| if (n == 0 or runs[n - 1].to != to[x]) {
            runs[n] = .{ .start = @intCast(i), .to = to[x] };
            n += 1;
        };
        if (n == 0 or runs[n - 1].to != to[0]) {
            runs[n] = .{ .start = @intCast(list.len), .to = to[0] };
            n += 1;
        }
        const i = f.insts[t];
        f.remove(t);
        try tree(f, b, i.a, i.ty, i.loc, runs[0..n]);
        changed = true;
    }
    return changed;
}
fn tree(f: *Func, b: B, x: V, ty: ir.Ty, loc: u32, runs: []const Run) Error!void {
    if (runs.len == 1) {
        _ = try f.append(b, .{ .op = .br, .loc = loc });
        f.blocks[b].succ = .{ runs[0].to, none };
        return;
    }
    var c: ir.Inst = .{ .op = .icmp, .ty = ty, .a = x, .loc = loc };
    if (runs.len == 3 and runs[0].to == runs[2].to) {
        // Inside or not.
        const size = runs[2].start - runs[1].start;
        if (size == 1) {
            c.cc = .eq;
            c.b = try number(f, b, ty, loc, runs[1].start);
        } else {
            c.a = try f.append(b, .{ .op = .sub, .ty = ty, .a = x, .b = try number(f, b, ty, loc, runs[1].start), .loc = loc });
            c.cc = .ult;
            c.b = try number(f, b, ty, loc, size);
        }
        const v = try f.append(b, c);
        _ = try f.append(b, .{ .op = .cbr, .a = v, .loc = loc });
        f.blocks[b].succ = .{ runs[1].to, runs[0].to };
        return;
    }
    const mid = runs.len / 2;
    c.cc = .ult;
    c.b = try number(f, b, ty, loc, runs[mid].start);
    const v = try f.append(b, c);
    _ = try f.append(b, .{ .op = .cbr, .a = v, .loc = loc });
    var side: [2]B = undefined;
    for (&side, [_][]const Run{ runs[0..mid], runs[mid..] }) |*q, part| {
        if (part.len == 1) {
            q.* = part[0].to;
            continue;
        }
        q.* = try f.newBlock();
        try tree(f, q.*, x, ty, loc, part);
    }
    f.blocks[b].succ = side;
}
fn number(f: *Func, b: B, ty: ir.Ty, loc: u32, x: u32) Error!V {
    return f.append(b, .{ .op = .iconst, .ty = ty, .imm = x, .loc = loc });
}
