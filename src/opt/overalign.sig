//! Variables with a greater alignment than the stack's, in a function that moves the stack pointer
//! (`alloca`, arrays of a length only the program knows).
//!
//! Elsewhere the function's beginning rounds the stack pointer down and finds the slots from there. Here
//! they are found from the frame pointer, which is a multiple of nothing more than the stack is. So each
//! gets as much room as it takes to have its place in it, and where that is is computed once, at the
//! beginning, and stays a value like any other.

const std = @import("std");
const ir = @import("ir.sig");
const Func = ir.Func;
const V = ir.V;
const none = ir.none;

/// Needs nothing, and leaves the blocks as they are. `most`: the greatest alignment a slot may have.
pub fn run(f: *Func, most: u32) ir.Error!void {
    const lg: u8 = @intCast(std.math.log2_int(u32, most));
    const ns = f.ns;
    const n = f.n;
    for (0..ns) |k| {
        const s: u32 = @intCast(k);
        const wants = f.slots[s].log2_align;
        if (wants <= lg) continue;
        if (wants > 24) return error.Unsupported;
        var base: V = none;
        for (0..n) |i| {
            const v: V = @intCast(i);
            const x = &f.insts[v];
            if (x.op != .slot or x.block == none or x.aux != s) continue;
            if (base == none) base = try begin(f, s, wants, most);
            const imm = f.insts[v].imm;
            f.insts[v].op = .add;
            f.insts[v].a = base;
            f.insts[v].b = none;
            f.insts[v].aux = 0;
            f.insts[v].imm = imm;
        }
        // Without a use it has no place at all.
        f.slots[s].log2_align = lg;
    }
}

fn begin(f: *Func, s: u32, wants: u8, most: u32) ir.Error!V {
    var first = f.blocks[0].first;
    while (f.insts[first].op == .param) first = f.insts[first].next;
    const all = @as(u32, 1) << @intCast(wants);
    const x = &f.slots[s];
    x.size = std.math.add(u32, x.size, all - most) catch return error.Unsupported;
    const start = try f.before(first, .{ .op = .slot, .ty = f.ptr, .aux = s, .imm = all - most });
    const at = try f.before(first, .{ .op = .@"and", .ty = f.ptr, .a = start, .imm = -@as(i64, all) });
    if (x.name != 0) {
        // For a debugger.
        const size = f.ptr.size();
        const keeps = try f.newSlot(size, @intCast(@min(@ctz(size), std.math.log2_int(u32, most))));
        f.slots[keeps].keep = true;
        f.slots[s].at = keeps;
        const to = try f.before(first, .{ .op = .slot, .ty = f.ptr, .aux = keeps });
        _ = try f.before(first, .{ .op = .store, .ty = f.ptr, .a = to, .c = at, .flags = .{ .@"volatile" = true } });
    }
    return at;
}

test "a slot with a greater alignment than the stack has" {
    var mem: [1 << 16]u8 align(16) = undefined;
    var s: ir.Scratch = .{ .mem = &mem };
    var f: Func = try .init(&s, .{ .insts = 60, .blocks = 4, .extra = 40, .slots = 8 });
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(2) });
    const wide = try f.newSlot(32, 6);
    f.slots[wide].name = 1;
    const small = try f.newSlot(8, 3);
    const p = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = wide, .imm = 8 });
    const q = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = small });
    for ([_]V{ p, q }) |to| _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = to, .c = x });
    _ = try f.append(b, .{ .op = .unreach });
    try run(&f, 16);
    try std.testing.expectEqual(4, f.slots[wide].log2_align);
    try std.testing.expectEqual(32 + 48, f.slots[wide].size);
    try std.testing.expect(f.insts[p].op == .add and f.insts[p].imm == 8 and f.insts[q].op == .slot);
    const at = &f.insts[f.insts[p].a];
    try std.testing.expect(at.op == .@"and" and at.imm == -64 and f.insts[at.a].imm == 48);
    try std.testing.expect(f.slots[wide].at != none and f.insts[f.blocks[b].first].op == .param);
}
