//! A function to take copies of, made small first: its variables are values, what is known is computed,
//! and nothing unused is left. Each copy is then cheaper to make and to optimize, and a function has
//! room for more of them.
//!
//! Only passes that are right for every caller run here. A function with a `table` stays as it is
//! where the processor knows none: the branches that replace it need values without phis.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const copies = @import("copies.sig");
const loops = @import("loops.sig");
const mem2reg = @import("mem2reg.sig");
const simplify = @import("simplify.sig");
const inliner = @import("inline.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const none = ir.none;

/// Simplifies `f`, to which nothing may have been done before. False: it has to be copied as it is.
pub fn run(f: *Func, s: *Scratch) Error!bool {
    if (!f.tables) for (f.insts[0..f.n]) |*i| if (i.op == .table) return false;
    try cfg.analyze(f, s);
    for (0..4) |_| {
        if (!cfg.tidy(f)) break;
        try cfg.analyze(f, s);
    }
    // Later it is too late: this works on loops without phis.
    if (try loops.rotate(f, s)) try cfg.analyze(f, s);
    try mem2reg.run(f, s);
    for (0..3) |n| {
        var changed = try simplify.run(f, s);
        if (try copies.run(f)) {
            _ = try simplify.run(f, s);
            changed = true;
        }
        try cfg.analyze(f, s);
        if (n == 0 and changed) try mem2reg.run(f, s);
        if (cfg.tidy(f)) {
            changed = true;
            try cfg.analyze(f, s);
        }
        if (!changed) break;
    }
    return true;
}

/// What is left of `f`, after `run`, in memory of `s`.
pub fn body(f: *const Func, s: *Scratch) Error!inliner.Body {
    const values = try s.fill(u32, f.n, none);
    const blocks = try s.fill(u32, f.nb, none);
    const slots = try s.fill(u32, f.ns, none);
    var n: u32 = 0;
    var ns: u32 = 0;
    var ne: u32 = 1; // 0: a block without a list of predecessors
    for (f.rpo[0..f.nr], 0..) |b, k| {
        blocks[b] = @intCast(k);
        ne += f.blocks[b].npreds;
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            values[v] = n;
            n += 1;
            ne += sizeOf(f, v);
            const i = &f.insts[v];
            if (i.op == .slot and slots[i.aux] == none) {
                slots[i.aux] = ns;
                ns += 1;
            }
        }
    }
    const to = .{
        .insts = try s.take(ir.Inst, n),
        .blocks = try s.take(ir.Block, f.nr),
        .extra = try s.take(u32, ne),
        .slots = try s.take(ir.Slot, ns),
    };
    for (slots, f.slots[0..f.ns]) |at, x| if (at != none) {
        to.slots[at] = x;
    };
    to.extra[0] = 0;
    var e: u32 = 1;
    for (f.rpo[0..f.nr], to.blocks) |b, *y| {
        const x = f.blocks[b];
        y.* = .{ .hint = x.hint, .preds = e, .npreds = x.npreds };
        for (f.preds(b), to.extra[e..][0..x.npreds]) |p, *q| q.* = blocks[p];
        e += x.npreds;
        if (x.first != none) y.first = values[x.first];
        if (x.last != none) y.last = values[x.last];
        for (x.succ, &y.succ) |from, *q| q.* = if (from == none) none else blocks[from];
        var v = x.first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &to.insts[values[v]];
            i.* = f.insts[v];
            i.block = blocks[b];
            inline for (.{ "a", "b", "c", "prev", "next" }) |name| if (@field(i, name) != none) {
                @field(i, name) = values[@field(i, name)];
            };
            const size = sizeOf(f, v);
            switch (i.op) {
                .slot => i.aux = slots[i.aux],
                .table => {
                    const from = i.aux;
                    @memcpy(to.extra[e..][0..size], f.extra[from..][0..size]);
                    for (to.extra[e + 2 ..][0..f.extra[from]]) |*q| q.* = blocks[q.*];
                    i.aux = e;
                },
                .phi, .ret => {
                    @memcpy(to.extra[e..][0..size], f.extra[i.aux..][0..size]);
                    i.aux = e;
                    const first: u32 = @intFromBool(i.op == .ret);
                    var k = first;
                    while (k < size) : (k += 1 + first) to.extra[e + k] = values[to.extra[e + k]];
                },
                .call => {
                    @memcpy(to.extra[e..][0..size], f.extra[i.info..][0..size]);
                    i.info = e;
                    var k: u32 = ir.Call.words;
                    while (k < size) : (k += 2) to.extra[e + k] = values[to.extra[e + k]];
                },
                else => {},
            }
            e += size;
        }
    }
    return .{
        .insts = to.insts,
        .blocks = to.blocks,
        .extra = to.extra,
        .slots = to.slots,
        .places = f.places[0..f.np],
        .scopes = f.scopes[0..f.nsc],
    };
}

/// Words in `extra` for the instruction.
fn sizeOf(f: *const Func, v: ir.V) u32 {
    const i = &f.insts[v];
    return switch (i.op) {
        .phi => f.blocks[i.block].npreds,
        .ret => 1 + 2 * f.extra[i.aux],
        .table => 2 + f.extra[i.aux] + f.extra[i.aux + 1],
        .call => ir.Call.words + 2 * f.extra[i.info + ir.Call.words - 1],
        else => 0,
    };
}
