//! A function as text, for people.

const std = @import("std");
const ir = @import("ir.sig");
const none = ir.none;

pub fn write(f: *const ir.Func, w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (f.rpo[0..f.nr]) |b| {
        const blk = &f.blocks[b];
        try w.print("b{d}: depth {d} <-", .{ b, blk.depth });
        for (f.preds(b)) |p| try w.print(" b{d}", .{p});
        try w.writeAll("\n");
        var v = blk.first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            try w.print("  %{d} = {s}.{s}", .{ v, @tagName(i.op), @tagName(i.ty) });
            if (i.op == .icmp or i.op == .fcmp or i.op == .brcc or i.op == .setcc or i.op == .selcc or i.op == .mask) try w.print(" {s}", .{@tagName(i.cc)});
            if (i.from != .void) try w.print(" from {s}", .{@tagName(i.from)});
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) if (p.* == none) try w.writeAll(" -") else try w.print(" %{d}", .{p.*});
            if (i.aux != none and i.op != .phi) try w.print(" @{d}", .{i.aux});
            if (i.scale != 0) try w.print(" <<{d}", .{i.scale});
            if (i.imm != 0) try w.print(" #{d}", .{i.imm});
            if (i.flags.mem) try w.writeAll(" mem");
            if (i.flags.@"volatile") try w.writeAll(" volatile");
            try w.writeAll("\n");
        }
        for (f.succs(b)) |t| try w.print("  -> b{d}\n", .{t});
    }
}
