//! Which code runs rarely, and where it stands: behind everything else, so that the usual way
//! goes straight on and loops lie together in the instruction cache.
//!
//! Rare is what ends in a trap or in a call that does not return, what a branch reaches on the
//! side its hint calls unlikely, and what leads only there or comes only from there.

const std = @import("std");
const ir = @import("ir.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// The edge from `p` to `b` is the unlikely one of two.
fn unlikely(f: *const Func, p: B, b: B) bool {
    const x = &f.blocks[p];
    if (x.succ[0] == x.succ[1] or x.last == none) return false;
    const op = f.insts[x.last].op;
    if (op == .invoke) return x.succ[1] == b;
    if (op != .cbr and op != .brcc) return false;
    return (x.hint == 1 and x.succ[0] == b) or (x.hint == 2 and x.succ[1] == b);
}
fn ends(f: *const Func, b: B) bool {
    const v = f.term(b);
    return v != none and (f.insts[v].op == .unreach or f.insts[v].op == .trap);
}

/// The reachable blocks, the rare ones last, each part in reverse postorder. Block 0 stays first.
pub fn order(f: *const Func, s: *Scratch) Error![]const B {
    const all = f.rpo[0..f.nr];
    const rare = try s.fill(bool, f.nb, false);
    var n: usize = 0;
    var k = all.len;
    while (k > 1) {
        k -= 1;
        const b = all[k];
        var yes = ends(f, b);
        if (!yes) {
            const to = f.succs(b);
            yes = to.len != 0;
            // One further up is a loop's header.
            for (to) |x| yes = yes and rare[x] and f.blocks[x].order > k;
        }
        rare[b] = yes;
    }
    for (all, 0..) |b, i| {
        if (i == 0) continue;
        if (!rare[b]) {
            var ways: u32 = 0;
            var yes = true;
            for (f.preds(b)) |p| {
                if (f.blocks[p].order >= i) continue;
                ways += 1;
                yes = yes and (rare[p] or unlikely(f, p, b));
            }
            rare[b] = yes and ways != 0;
        }
        n += @intFromBool(rare[b]);
    }
    if (n == 0) return all;
    const out = try s.take(B, all.len);
    var at: usize = 0;
    var last = all.len - n;
    for (all) |b| if (rare[b]) {
        out[last] = b;
        last += 1;
    } else {
        out[at] = b;
        at += 1;
    };
    return out;
}

/// How often `b` runs for each time its loops do, roughly.
pub fn weight(f: *const Func, b: B) f32 {
    if (b == 0) return 1;
    if (ends(f, b)) return 0.01;
    var x = b;
    for (0..4) |_| {
        const p = f.blocks[x].idom;
        if (p == none or p == x) break;
        if (f.blocks[x].npreds == 1 and f.preds(x)[0] == p and unlikely(f, p, x)) return 0.05;
        // In front of the loop everything is rarer anyway.
        if (f.blocks[p].depth < f.blocks[b].depth) break;
        x = p;
    }
    return 1;
}

test "what traps and what is unlikely comes last" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 4 << 20);
    defer std.testing.allocator.free(mem);
    var s: Scratch = .{ .mem = mem };
    var f: Func = try .init(&s, .{ .insts = 100, .blocks = 20, .extra = 100, .slots = 4 });
    for (0..5) |_| _ = try f.newBlock();
    const x = try f.append(0, .{ .op = .param, .ty = .i8, .aux = ir.Loc.gp(7) });
    // 0 -> 1 (traps) or 2; 2 -> 3 (unlikely) or 4; 3 -> 4
    _ = try f.append(0, .{ .op = .cbr, .a = x });
    f.blocks[0].succ = .{ 1, 2 };
    _ = try f.append(1, .{ .op = .trap });
    _ = try f.append(2, .{ .op = .cbr, .a = x });
    f.blocks[2].succ = .{ 3, 4 };
    f.blocks[2].hint = 1;
    _ = try f.append(3, .{ .op = .br });
    f.blocks[3].succ = .{ 4, none };
    const at = try f.newExtra(1);
    f.extra[at] = 0;
    _ = try f.append(4, .{ .op = .ret, .aux = at });
    try @import("cfg.sig").analyze(&f, &s);
    const list = try order(&f, &s);
    try std.testing.expectEqual(5, list.len);
    try std.testing.expectEqualSlices(B, &.{ 0, 2, 4 }, list[0..3]);
    try std.testing.expect(weight(&f, 1) < 0.1 and weight(&f, 3) < 0.1 and weight(&f, 4) == 1);
}
