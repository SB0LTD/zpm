//! Stores that nobody will read: another one writes the same bytes before anyone looks, or they
//! are in a stack slot that is not read again on any way from there to the end of the function.
//!
//! One walk over the blocks from the back, and a few over sets of 64 slots.

const std = @import("std");
const ir = @import("ir.sig");
const simplify = @import("simplify.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Range = simplify.Range;
const V = ir.V;
const B = ir.B;
const none = ir.none;

/// Slots whose way through the function is followed.
const max_slots = 64;
/// Walks over the blocks for them; a graph that wants more keeps its stores.
const max_rounds = 8;
/// Places known to be written again, per block.
const max_later = 8;

/// Needs cfg.analyze and leaves it right. Returns whether anything went.
pub fn run(f: *Func, s: *Scratch) Error!bool {
    const mark = s.pos;
    defer s.pos = mark;
    // Whoever watches the memory wants to see all of it.
    if (f.threads != null) return false;
    const escaped = try s.fill(bool, f.ns + 1, false);
    simplify.escapes(f, escaped);
    // Which bit a slot has.
    const bit = try s.fill(u8, f.ns + 1, max_slots);
    var n: u8 = 0;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op != .store or f.insts[i.a].op != .slot or n == max_slots) continue;
            const k = f.insts[i.a].aux;
            if (bit[k] != max_slots or escaped[k] or f.slots[k].keep) continue;
            bit[k] = n;
            n += 1;
        }
    }
    // The slots that are read from a block's start on.
    const live = try s.fill(u64, f.nb, 0);
    var known = n != 0;
    if (known) {
        known = false;
        for (0..max_rounds) |_| {
            var changed = false;
            var k = f.nr;
            while (k > 0) {
                k -= 1;
                const b = f.rpo[k];
                var set = after(f, live, b);
                var v = f.blocks[b].first;
                while (v != none) : (v = f.insts[v].next) set |= reads(f, bit, v);
                if (set == live[b]) continue;
                live[b] = set;
                changed = true;
            }
            if (changed) continue;
            known = true;
            break;
        }
    }

    var any = false;
    for (f.rpo[0..f.nr]) |b| {
        var later: [max_later]Range = undefined;
        var nl: usize = 0;
        var set = after(f, live, b);
        var v = f.term(b);
        while (v != none) {
            const i = &f.insts[v];
            const at = v;
            v = i.prev;
            switch (i.op) {
                .store => {
                    if (i.flags.@"volatile") continue;
                    if (i.flags.ordered) {
                        nl = 0;
                        continue;
                    }
                    const base = &f.insts[i.a];
                    if (known and base.op == .slot and bit[base.aux] != max_slots and set & one(bit[base.aux]) == 0) {
                        stale(f, base.aux);
                        f.remove(at);
                        any = true;
                        continue;
                    }
                    const r = simplify.range(f, at);
                    const d = &f.insts[r.base];
                    if (d.op == .slot and f.slots[d.aux].keep) continue;
                    for (later[0..nl]) |w| {
                        const o = simplify.behind(f, w, r) orelse continue;
                        if (o >= 0 and o + r.size <= w.size) {
                            // Calls may stand in between if nobody else knows the slot.
                            if (d.op == .slot and !escaped[d.aux]) stale(f, d.aux);
                            f.remove(at);
                            any = true;
                            break;
                        }
                    } else {
                        // The newest ones are the likeliest.
                        if (nl == max_later) {
                            for (later[0 .. max_later - 1], later[1..]) |*x, y| x.* = y;
                            nl -= 1;
                        }
                        later[nl] = r;
                        nl += 1;
                    }
                },
                .load => {
                    set |= reads(f, bit, at);
                    if (i.flags.@"volatile" or i.flags.ordered) {
                        nl = 0;
                        continue;
                    }
                    var r = simplify.range(f, at);
                    if (i.from != .void) r.size = i.from.size();
                    var k: usize = 0;
                    while (k < nl) {
                        if (simplify.alias(f, escaped, later[k], r) == .no) {
                            k += 1;
                            continue;
                        }
                        nl -= 1;
                        later[k] = later[nl];
                    }
                },
                else => |op| {
                    set |= reads(f, bit, at);
                    // Others may look at everything but the slots they do not know.
                    if (!op.hasEffect() or op.isTerm()) continue;
                    if (op == .memset) continue;
                    var k: usize = 0;
                    while (k < nl) {
                        const d = &f.insts[later[k].base];
                        if (op != .memcpy and op != .memmove and d.op == .slot and !escaped[d.aux]) {
                            k += 1;
                            continue;
                        }
                        nl -= 1;
                        later[k] = later[nl];
                    }
                },
            }
        }
    }
    return any;
}

/// The memory of a variable no longer has what the source wrote there: a debugger must not look.
fn stale(f: *Func, slot: u32) void {
    if (f.slots[slot].name != 0) f.slots[slot].apart = true;
}
fn one(k: u8) u64 {
    return @as(u64, 1) << @intCast(k);
}
/// The slots that are read after the end of `b`.
fn after(f: *const Func, live: []const u64, b: B) u64 {
    var set: u64 = 0;
    for (f.succs(b)) |x| set |= live[x];
    return set;
}
/// The slots that `v` may read.
fn reads(f: *const Func, bit: []const u8, v: V) u64 {
    const i = &f.insts[v];
    var set: u64 = 0;
    var k: u32 = 0;
    while (f.operand(v, k)) |p| : (k += 1) {
        if (p.* == none or f.insts[p.*].op != .slot) continue;
        const to = bit[f.insts[p.*].aux];
        if (to == max_slots) continue;
        const write = k == 0 and (i.op == .store or i.op == .memcpy or i.op == .memmove or i.op == .memset);
        if (!write) set |= one(to);
    }
    return set;
}

test "what is written again or never read is not stored" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 4 << 20);
    defer std.testing.allocator.free(mem);
    var s: Scratch = .{ .mem = mem };
    var f: Func = try .init(&s, .{ .insts = 400, .blocks = 20, .extra = 400, .slots = 20 });
    const b = try f.newBlock();
    const p = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(7) });
    const q = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(2) });
    const x = try f.append(b, .{ .op = .iconst, .ty = .i64, .imm = 5 });
    const y = try f.append(b, .{ .op = .iconst, .ty = .i32, .imm = 6 });
    // The first goes: eight bytes are written over it before the load of others.
    _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = p, .imm = 4, .c = y });
    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = p, .c = x });
    // This one stays: q may be the same address.
    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = p, .imm = 16, .c = x });
    const l = try f.append(b, .{ .op = .load, .ty = .i64, .a = q });
    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = p, .imm = 16, .c = l });
    // A slot that is read at an index, and written once more afterwards.
    const slot = try f.newSlot(32, 3);
    const a = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = slot });
    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = a, .c = x });
    const k = try f.append(b, .{ .op = .@"and", .ty = .i64, .a = l, .imm = 3 });
    const z = try f.append(b, .{ .op = .load, .ty = .i64, .a = a, .b = k, .scale = 3 });
    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = a, .imm = 8, .c = l });
    const at = try f.newExtra(3);
    f.extra[at..][0..3].* = .{ 1, z, ir.Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = at });
    try @import("cfg.sig").analyze(&f, &s);
    try std.testing.expect(try run(&f, &s));
    try std.testing.expect(!try run(&f, &s));
    var n: u32 = 0;
    var v = f.blocks[b].first;
    while (v != none) : (v = f.insts[v].next) n += @intFromBool(f.insts[v].op == .store);
    try std.testing.expectEqual(4, n);
}

test "a slot whose address is the index of another" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 4 << 20);
    defer std.testing.allocator.free(mem);
    var s: Scratch = .{ .mem = mem };
    var f: Func = try .init(&s, .{ .insts = 100, .blocks = 4, .extra = 100, .slots = 4 });
    const b = try f.newBlock();
    const n = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(7) });
    const a = try f.append(b, .{ .op = .slot, .ty = .i64, .aux = try f.newSlot(8, 3) });
    const x = try f.append(b, .{ .op = .iconst, .ty = .i64, .imm = 0 });
    const y = try f.append(b, .{ .op = .iconst, .ty = .i8, .imm = 1 });
    _ = try f.append(b, .{ .op = .store, .ty = .i64, .a = a, .c = x });
    // n[a], as others write a[n].
    const st = try f.append(b, .{ .op = .store, .ty = .i8, .a = n, .b = a, .c = y });
    const z = try f.append(b, .{ .op = .load, .ty = .i64, .a = a });
    const at = try f.newExtra(3);
    f.extra[at..][0..3].* = .{ 1, z, ir.Loc.gp(0) };
    _ = try f.append(b, .{ .op = .ret, .aux = at });
    try @import("cfg.sig").analyze(&f, &s);
    _ = try simplify.run(&f, &s);
    _ = try run(&f, &s);
    try std.testing.expect(f.insts[st].op == .store);
    try std.testing.expect(f.insts[f.extra[f.insts[f.term(b)].aux + 1]].op == .load);
}
