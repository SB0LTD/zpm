//! Numbers read and written byte by byte, as portable C does it, in one access:
//!
//!     p[0] | p[1] << 8 | p[2] << 16 | p[3] << 24      one load
//!     p[0] = x >> 24; p[1] = x >> 16; ...             one store of the bytes turned around
//!
//! The pieces are 8, 16 or 32 bits wide and make 16, 32 or 64. All stand in one block with
//! nothing between them that touches memory in a way that matters. The bytes accessed are the same.

const std = @import("std");
const ir = @import("ir.sig");
const simplify = @import("simplify.sig");
const select = @import("select.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const none = ir.none;

const max_pieces = 8;
/// How far apart the pieces may stand, in instructions.
const max_way = 160;

/// `size` bytes at `off` behind the first piece looked at are the bits of the number from `shift` on.
const Piece = struct { v: V, off: i64, shift: i64, size: i64 };
const Pieces = struct {
    p: [max_pieces]Piece = undefined,
    n: usize = 0,

    const Shape = struct {
        /// Bytes, and where they begin.
        size: i64,
        off: i64,
        /// The lowest bit of the number that takes part.
        shift: i64,
        /// The bytes are in the other order than this processor's.
        turned: bool,
    };
    /// The single access that is the same as all pieces.
    fn shape(l: *const Pieces, big: bool) ?Shape {
        if (l.n < 2) return null;
        var size: i64 = 0;
        var off = l.p[0].off;
        var shift = l.p[0].shift;
        var bytes = true;
        for (l.p[0..l.n]) |x| {
            size += x.size;
            off = @min(off, x.off);
            shift = @min(shift, x.shift);
            bytes = bytes and x.size == 1;
        }
        if (size != 2 and size != 4 and size != 8) return null;
        var up = true; // the lowest bits at the lowest address
        var down = true;
        var have: u32 = 0;
        for (l.p[0..l.n]) |x| {
            const at = x.off - off;
            const bit = x.shift - shift;
            if (at + x.size > size or bit & 7 != 0) return null;
            const mine = ((@as(u32, 1) << @intCast(x.size)) - 1) << @intCast(at);
            if (have & mine != 0) return null;
            have |= mine;
            up = up and bit == 8 * at;
            down = down and bit == 8 * (size - at - x.size);
        }
        if (!up and !down) return null;
        const turned = if (big) !down else !up;
        if (turned and !bytes) return null;
        return .{ .size = size, .off = off, .shift = shift, .turned = turned };
    }
};

/// Needs cfg.analyze and leaves it right. Leaves work for `simplify.dce`.
pub fn run(f: *Func, s: *Scratch) Error!bool {
    // Processors of 32 bits may join such accesses again, and then want them aligned.
    if (f.strict or f.ptr != .i64 or f.threads != null) return false;
    const mark = s.pos;
    defer s.pos = mark;
    const uses = try s.fill(u32, f.insts.len, 0);
    select.count(f, uses);
    var any = false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.term(b);
        while (v != none) {
            // What takes the place of `v` stands in front of it.
            const pv = f.insts[v].prev;
            const i = &f.insts[v];
            switch (i.op) {
                .@"or", .add, .xor => if (i.b != none and (i.ty == .i32 or i.ty == .i64) and !inner(f, v, uses)) {
                    if (try read(f, v, uses)) {
                        any = true;
                        // Loads in front are gone: start again from what stands there now.
                        v = f.insts[v].prev;
                        continue;
                    }
                },
                .store => if (try write(f, v)) {
                    any = true;
                    v = f.insts[v].prev;
                    continue;
                },
                else => {},
            }
            v = pv;
        }
    }
    return any;
}

/// Whether `v` is only a part of a longer sum. (The next instruction using it is close.)
fn inner(f: *const Func, v: V, uses: []const u32) bool {
    if (uses[v] != 1) return false;
    const i = &f.insts[v];
    var u = i.next;
    for (0..16) |_| {
        if (u == none) return false;
        const x = &f.insts[u];
        if ((x.op == .@"or" or x.op == .add or x.op == .xor) and x.ty == i.ty and x.b != none and (x.a == v or x.b == v)) return true;
        u = x.next;
    }
    return false;
}

fn plain(f: *const Func, v: V) bool {
    const i = &f.insts[v];
    return !i.flags.@"volatile" and !i.flags.ordered and i.from == .void and i.ty.isInt() and i.ty != .i64;
}

fn read(f: *Func, root: V, uses: []const u32) Error!bool {
    const ty = f.insts[root].ty;
    const block = f.insts[root].block;
    var l: Pieces = .{};
    var first: simplify.Range = undefined;
    var todo: [max_pieces]V = undefined;
    var n: usize = 1;
    todo[0] = root;
    var gone: [4 * max_pieces]V = undefined;
    var ng: usize = 0;
    while (n > 0) {
        n -= 1;
        var v = todo[n];
        const i = &f.insts[v];
        if (v != root) {
            if (uses[v] != 1 or i.block != block or ng + 3 > gone.len) return false;
            gone[ng] = v;
            ng += 1;
        }
        if ((i.op == .@"or" or i.op == .add or i.op == .xor) and i.b != none and i.ty == ty) {
            if (n + 2 > todo.len) return false;
            todo[n] = i.a;
            todo[n + 1] = i.b;
            n += 2;
            continue;
        }
        var shift: i64 = 0;
        if (i.op == .shl and i.b == none and i.ty == ty) {
            shift = i.imm;
            v = i.a;
            if (uses[v] != 1 or f.insts[v].block != block) return false;
            gone[ng] = v;
            ng += 1;
        }
        const w = &f.insts[v];
        if ((w.op != .zext and w.op != .sext) or w.ty != ty) return false;
        // A sign may only go where it is shifted out.
        if (w.op == .sext and shift + w.from.bits() != ty.bits()) return false;
        const m = w.a;
        const d = &f.insts[m];
        if (d.op != .load or uses[m] != 1 or d.block != block or !plain(f, m)) return false;
        gone[ng] = m;
        ng += 1;
        const size: i64 = d.ty.size();
        if (l.n == max_pieces or shift < 0 or shift + 8 * size > ty.bits()) return false;
        const r = simplify.range(f, m);
        if (l.n == 0) first = r;
        const off = simplify.behind(f, first, r) orelse return false;
        if (@abs(off) > 8) return false;
        l.p[l.n] = .{ .v = m, .off = off, .shift = shift, .size = size };
        l.n += 1;
    }
    const z = l.shape(f.big) orelse return false;
    if (z.shift != 0) return false;
    // Nothing is written between the first and the last of them.
    var last: V = none;
    var found: usize = 0;
    var u = f.insts[root].prev;
    for (0..max_way) |_| {
        if (u == none) return false;
        const i = &f.insts[u];
        var mine = false;
        for (l.p[0..l.n]) |x| mine = mine or x.v == u;
        if (mine) {
            if (found == 0) last = u;
            found += 1;
            if (found == l.n) break;
        } else if (found != 0 and (i.op.hasEffect() or i.flags.ordered)) return false;
        u = i.prev;
    } else return false;
    var lowest: V = none;
    var constant = true;
    for (l.p[0..l.n]) |x| {
        if (x.off == z.off) lowest = x.v;
        constant = constant and f.insts[x.v].flags.constant;
    }
    const d = f.insts[lowest];
    const whole = Ty.int(@intCast(z.size));
    var x = try f.before(last, .{ .op = .load, .ty = whole, .a = d.a, .b = d.b, .scale = d.scale, .imm = d.imm, .flags = .{ .constant = constant } });
    var have = whole;
    if (z.turned) {
        if (whole == .i16) {
            x = try f.before(root, .{ .op = .zext, .ty = .i32, .from = .i16, .a = x });
            have = .i32;
        }
        x = try f.before(root, .{ .op = .bswap, .ty = have, .a = x });
        if (whole == .i16) x = try f.before(root, .{ .op = .shr, .ty = .i32, .a = x, .imm = 16 });
    }
    const i = &f.insts[root];
    i.flags = .{};
    i.b = none;
    i.imm = 0;
    i.a = x;
    if (have == ty) {
        // x | 0; simplify takes it away.
        i.op = .@"or";
    } else {
        i.op = .zext;
        i.from = have;
    }
    for (gone[0..ng]) |y| f.remove(y);
    return true;
}

/// The number that `v` is a part of, and from which bit on.
fn source(f: *const Func, v: V) struct { x: V, shift: i64 } {
    const i = &f.insts[v];
    if (i.op != .trunc) return .{ .x = v, .shift = 0 };
    const d = &f.insts[i.a];
    if ((d.op == .shr or d.op == .sar) and d.b == none and d.imm > 0 and d.imm + i.ty.bits() <= d.ty.bits()) return .{ .x = d.a, .shift = d.imm };
    return .{ .x = i.a, .shift = 0 };
}

fn write(f: *Func, end: V) Error!bool {
    if (!plain(f, end) or f.insts[f.insts[end].c].op != .trunc) return false;
    const it = source(f, f.insts[end].c);
    const first = simplify.range(f, end);
    var l: Pieces = .{};
    var best: usize = 0;
    var z: Pieces.Shape = undefined;
    var u = end;
    for (0..max_way) |_| {
        if (u == none) break;
        const i = &f.insts[u];
        if (i.op == .store) {
            if (!plain(f, u) or l.n == max_pieces) break;
            const y = source(f, i.c);
            const off = simplify.behind(f, first, simplify.range(f, u)) orelse break;
            if (y.x != it.x or @abs(off) > 8) break;
            l.p[l.n] = .{ .v = u, .off = off, .shift = y.shift, .size = i.ty.size() };
            l.n += 1;
            if (l.shape(f.big)) |q| {
                best = l.n;
                z = q;
            }
        } else if (i.op == .load or i.op.hasEffect()) break;
        u = i.prev;
    }
    if (best == 0) return false;
    const from = f.typeOf(it.x);
    const whole = Ty.int(@intCast(z.size));
    if (!from.isInt() or z.shift + 8 * z.size > from.bits()) return false;
    var lowest: V = none;
    for (l.p[0..best]) |x| if (x.off == z.off) {
        lowest = x.v;
    };
    const d = f.insts[lowest];
    var x = it.x;
    var have = from;
    if (z.shift != 0) x = try f.before(end, .{ .op = .shr, .ty = from, .a = x, .imm = z.shift });
    // The type in which the bytes are turned around.
    const want: Ty = if (z.turned and whole == .i16) .i32 else whole;
    if (have.size() > want.size()) {
        x = try f.before(end, .{ .op = .trunc, .ty = want, .from = have, .a = x });
        have = want;
    } else if (have.size() < want.size()) {
        x = try f.before(end, .{ .op = .zext, .ty = want, .from = have, .a = x });
        have = want;
    }
    if (z.turned) {
        x = try f.before(end, .{ .op = .bswap, .ty = want, .a = x });
        if (whole == .i16) {
            x = try f.before(end, .{ .op = .shr, .ty = .i32, .a = x, .imm = 16 });
            x = try f.before(end, .{ .op = .trunc, .ty = .i16, .from = .i32, .a = x });
        }
    }
    const i = &f.insts[end];
    i.ty = whole;
    i.a = d.a;
    i.b = d.b;
    i.scale = d.scale;
    i.imm = d.imm;
    i.c = x;
    for (l.p[0..best]) |y| if (y.v != end) f.remove(y.v);
    return true;
}

test "bytes put together are one load, and taken apart one store" {
    const mem = try std.testing.allocator.alignedAlloc(u8, .@"16", 4 << 20);
    defer std.testing.allocator.free(mem);
    for ([_]bool{ false, true }) |turned| {
        var s: Scratch = .{ .mem = mem };
        var f: Func = try .init(&s, .{ .insts = 400, .blocks = 20, .extra = 400, .slots = 20 });
        const b = try f.newBlock();
        const p = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(7) });
        var x: V = none;
        for (0..4) |k| {
            const l = try f.append(b, .{ .op = .load, .ty = .i8, .a = p, .imm = @intCast(k) });
            var w = try f.append(b, .{ .op = .zext, .ty = .i32, .from = .i8, .a = l });
            const n: i64 = @intCast(8 * if (turned) 3 - k else k);
            if (n != 0) w = try f.append(b, .{ .op = .shl, .ty = .i32, .a = w, .imm = n });
            x = if (x == none) w else try f.append(b, .{ .op = .@"or", .ty = .i32, .a = x, .b = w });
        }
        for (0..4) |k| {
            const n: i64 = @intCast(8 * if (turned) 3 - k else k);
            const y = if (n == 0) x else try f.append(b, .{ .op = .shr, .ty = .i32, .a = x, .imm = n });
            const c = try f.append(b, .{ .op = .trunc, .ty = .i8, .from = .i32, .a = y });
            _ = try f.append(b, .{ .op = .store, .ty = .i8, .a = p, .imm = @intCast(16 + k), .c = c });
        }
        const at = try f.newExtra(1);
        f.extra[at] = 0;
        _ = try f.append(b, .{ .op = .ret, .aux = at });
        try @import("cfg.sig").analyze(&f, &s);
        try std.testing.expect(try run(&f, &s));
        _ = try simplify.run(&f, &s);
        var loads: u32 = 0;
        var stores: u32 = 0;
        var swaps: u32 = 0;
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .load or i.op == .store) try std.testing.expectEqual(Ty.i32, i.ty);
            loads += @intFromBool(i.op == .load);
            stores += @intFromBool(i.op == .store);
            swaps += @intFromBool(i.op == .bswap);
        }
        try std.testing.expectEqual(1, loads);
        try std.testing.expectEqual(1, stores);
        try std.testing.expectEqual(@as(u32, if (turned) 2 else 0), swaps);
    }
}
