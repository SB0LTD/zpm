//! Instruction selection for x86-64, still in the IR: comparisons become flags next to their
//! user, narrow operations get the width the machine has, addresses and loads fold into the
//! instructions that use them, and constants an instruction cannot hold get a register.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const V = ir.V;
const B = ir.B;
const none = ir.none;

pub const Features = struct {
    avx: bool = false,
    avx2: bool = false,
    fma: bool = false,
    sse41: bool = false,
    sse42: bool = false,
    bmi2: bool = false,
    popcnt: bool = false,
    lzcnt: bool = false,
    bmi: bool = false,
};

pub fn run(f: *Func, s: *Scratch, feat: Features) Error!void {
    const mark = s.pos;
    defer s.pos = mark;

    try prepare(f);
    const uses = try s.fill(u32, f.insts.len, 0);
    count(f, uses);
    var v: V = none;
    for (f.rpo[0..f.nr]) |b| {
        v = f.blocks[b].last;
        while (v != none) {
            try lower(f, v, uses, feat);
            // Read now: folding may have removed the instruction in front.
            v = f.insts[v].prev;
        }
    }
    // Comparisons whose every user took their flags are gone now.
    @memset(uses, 0);
    count(f, uses);
    for (f.rpo[0..f.nr]) |b| {
        v = f.blocks[b].last;
        while (v != none) {
            const pv = f.insts[v].prev;
            const i = &f.insts[v];
            if (uses[v] == 0 and (i.op.isPure() or i.op == .setcc or i.op == .selcc or (i.op == .load and !i.flags.@"volatile"))) {
                drop(f, v, uses);
            }
            v = pv;
        }
    }
    // Flags nobody reads (their setcc went).
    for (f.rpo[0..f.nr]) |b| {
        v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            switch (f.insts[v].op) {
                .cmpf, .testf, .fcmpf => switch (f.insts[nx].op) {
                    .setcc, .selcc, .brcc => {},
                    else => f.remove(v),
                },
                else => {},
            }
            v = nx;
        }
    }
    for (f.rpo[0..f.nr]) |b| {
        v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            try operands(f, v);
            v = nx;
        }
    }
    // Small constants and stack addresses live at their uses now.
    @memset(uses, 0);
    count(f, uses);
    for (f.rpo[0..f.nr]) |b| {
        v = f.blocks[b].last;
        while (v != none) {
            const pv = f.insts[v].prev;
            if (uses[v] == 0 and f.insts[v].op.isPure()) drop(f, v, uses);
            v = pv;
        }
    }
}

/// What every processor wants done first.
pub fn prepare(f: *Func) Error!void {
    // With one way in, a phi is a copy. The edge has no place for its move when the block it
    // comes from ends in two ways.
    for (f.rpo[0..f.nr]) |b| if (f.blocks[b].npreds == 1) {
        var x = f.blocks[b].first;
        while (x != none and f.insts[x].op == .phi) : (x = f.insts[x].next) {
            const from = f.inputs(x)[0];
            f.insts[x].op = .copy;
            f.insts[x].a = from;
            f.insts[x].aux = none;
        }
    };

    // Parameters first: they all arrive at once.
    var v = f.blocks[0].first;
    var last: V = none;
    while (v != none) {
        const nx = f.insts[v].next;
        if (f.insts[v].op == .param) {
            if (last == none) {
                if (f.blocks[0].first != v) {
                    f.unlink(v);
                    f.linkFirst(0, v);
                }
            } else if (f.insts[last].next != v) {
                f.unlink(v);
                f.linkAfter(last, v);
            }
            last = v;
        }
        v = nx;
    }

    for (f.rpo[0..f.nr]) |b| {
        v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            try widen(f, v);
            v = nx;
        }
    }
}

pub fn count(f: *const Func, uses: []u32) void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) if (p.* != none) {
                uses[p.*] += 1;
            };
        }
    }
}
pub fn drop(f: *Func, v: V, uses: []u32) void {
    var k: u32 = 0;
    while (f.operand(v, k)) |p| : (k += 1) if (p.* != none) {
        uses[p.*] -= 1;
    };
    f.remove(v);
}

/// 8- and 16-bit operations that look at the bits above their type are done in 32 bits.
fn widen(f: *Func, v: V) Error!void {
    const i = &f.insts[v];
    if (i.ty != .i8 and i.ty != .i16) return;
    const ty = i.ty;
    const signed = switch (i.op) {
        .sar, .sdiv, .srem => true,
        .shr, .udiv, .urem => false,
        .mulhu, .mulhs => return error.Unsupported,
        else => return,
    };
    const ext: ir.Op = if (signed) .sext else .zext;
    const a = try f.before(v, .{ .op = ext, .ty = .i32, .from = ty, .a = i.a });
    var b = i.b;
    if (b != none and i.op != .sar and i.op != .shr) {
        b = try f.before(v, .{ .op = ext, .ty = .i32, .from = ty, .a = b });
    }
    const imm = if (i.b == none and !signed) ir.zeroExtend(i.imm, ty.bits()) else i.imm;
    const w = try f.before(v, .{ .op = i.op, .ty = .i32, .a = a, .b = b, .imm = imm });
    i.op = .trunc;
    i.from = .i32;
    i.a = w;
    i.b = none;
    i.imm = 0;
}

/// A user of `x` goes; without another, `x` hands its operands to whoever replaces it.
pub fn release(f: *Func, x: V, uses: []u32) void {
    uses[x] -= 1;
    if (uses[x] == 0) {
        f.remove(x);
        return;
    }
    var k: u32 = 0;
    while (f.operand(x, k)) |p| : (k += 1) if (p.* != none) {
        uses[p.*] += 1;
    };
}

/// The flags of condition `c`, computed in front of `at`; what to test. `at` is `c` itself
/// when the condition is wanted as a value.
fn flags(f: *Func, at: V, c: V, uses: []u32) Error!struct { cc: ir.Cc, float: bool } {
    const d = f.insts[c];
    if (d.op == .icmp and d.ty.isInt()) {
        if (at != c) release(f, c, uses);
        if (d.b == none and d.imm == 0 and (d.cc == .eq or d.cc == .ne)) {
            const e = f.insts[d.a];
            // Not one that reads memory: another block may have folded its load in already.
            if (e.op == .@"and" and e.ty == d.ty and !e.flags.mem) {
                release(f, d.a, uses);
                _ = try f.before(at, .{ .op = .testf, .ty = d.ty, .a = e.a, .b = e.b, .imm = e.imm });
                return .{ .cc = d.cc, .float = false };
            }
            _ = try f.before(at, .{ .op = .testf, .ty = d.ty, .a = d.a, .b = d.a });
            return .{ .cc = d.cc, .float = false };
        }
        _ = try f.before(at, .{ .op = .cmpf, .ty = d.ty, .a = d.a, .b = d.b, .imm = d.imm });
        return .{ .cc = d.cc, .float = false };
    }
    if (d.op == .fcmp and !d.ty.isVec()) {
        if (at != c) release(f, c, uses);
        var a = d.a;
        var b = d.b;
        var cc = d.cc;
        if (cc == .ult or cc == .ule) {
            std.mem.swap(V, &a, &b);
            cc = cc.swap();
        }
        _ = try f.before(at, .{ .op = .fcmpf, .ty = d.ty, .a = a, .b = b });
        return .{ .cc = cc, .float = cc == .eq or cc == .ne };
    }
    _ = try f.before(at, .{ .op = .testf, .ty = .i8, .a = c, .b = c });
    return .{ .cc = .ne, .float = false };
}

/// Whether the value `x`, as the distance of a shift of `bits` bits, is what its operand is: the
/// processor looks at the lowest bits only.
fn isMask(f: *const Func, x: V, bits: u32) bool {
    const d = &f.insts[x];
    return switch (d.op) {
        .@"and" => d.b == none and d.ty.isInt() and d.imm & (bits - 1) == bits - 1,
        .zext, .sext, .trunc => d.ty.isInt() and d.from.isInt(),
        else => false,
    };
}
/// For processors whose shifts by a register take the distance modulo the width.
pub fn distance(f: *Func, v: V, uses: []u32) void {
    const i = &f.insts[v];
    if (i.ty != .i32 and i.ty != .i64) return;
    while (i.b != none and isMask(f, i.b, i.ty.bits())) {
        const x = i.b;
        i.b = f.insts[x].a;
        release(f, x, uses);
    }
}
/// One user less. What only computed it goes away with it.
fn forget(f: *Func, x: V, uses: []u32) void {
    uses[x] -= 1;
    if (uses[x] != 0) return;
    const d = f.insts[x];
    switch (d.op) {
        .@"and", .add, .sub, .neg, .not, .zext, .sext, .trunc => {},
        else => return,
    }
    if (d.flags.mem) return;
    f.remove(x);
    if (d.a != none) forget(f, d.a, uses);
    if (d.b != none) forget(f, d.b, uses);
}
/// (x >> n) | (x << -n), by any n: makes it an `extr` of x with the distance to the right as `b`.
pub fn turnBy(f: *Func, v: V, uses: []u32) bool {
    const i = &f.insts[v];
    // Of n = 0 only `or` makes x.
    if (i.op != .@"or" or (i.ty != .i32 and i.ty != .i64) or i.b == none or i.a == i.b) return false;
    const bits = i.ty.bits();
    for ([_][2]V{ .{ i.a, i.b }, .{ i.b, i.a } }) |p| {
        const l = f.insts[p[0]];
        const r = f.insts[p[1]];
        if (l.op != .shl or r.op != .shr or l.ty != i.ty or r.ty != i.ty or l.a != r.a) continue;
        if (l.b == none or r.b == none or uses[p[0]] != 1 or uses[p[1]] != 1) continue;
        const a = bare(f, l.b, bits);
        const b = bare(f, r.b, bits);
        if (!opposite(f, a, b, bits) and !opposite(f, b, a, bits)) continue;
        i.op = .extr;
        i.flags = .{};
        i.a = l.a;
        i.b = r.b;
        i.imm = 0;
        uses[l.a] -= 1;
        f.remove(p[0]);
        f.remove(p[1]);
        forget(f, l.b, uses);
        distance(f, v, uses);
        return true;
    }
    return false;
}
fn bare(f: *const Func, x0: V, bits: u32) V {
    var x = x0;
    while (isMask(f, x, bits)) x = f.insts[x].a;
    return x;
}
/// Whether `x` is -y, or a multiple of `bits` minus y.
fn opposite(f: *const Func, x: V, y: V, bits: u32) bool {
    const d = &f.insts[x];
    return switch (d.op) {
        .neg => bare(f, d.a, bits) == y,
        .sub => d.b != none and !d.flags.mem and bare(f, d.b, bits) == y and if (f.constOf(d.a)) |k| k & (bits - 1) == 0 else false,
        else => false,
    };
}

/// (x << n) | (x >> (bits - n)) turns the bits around: `extr` of one value.
fn turn(f: *Func, v: V, uses: []u32) bool {
    const i = &f.insts[v];
    if (i.op != .@"or" and i.op != .xor and i.op != .add) return false;
    if ((i.ty != .i32 and i.ty != .i64) or i.b == none or i.a == i.b) return false;
    for ([_][2]V{ .{ i.a, i.b }, .{ i.b, i.a } }) |p| {
        const l = f.insts[p[0]];
        const r = f.insts[p[1]];
        if (l.op != .shl or r.op != .shr or l.ty != i.ty or r.ty != i.ty) continue;
        if (l.b != none or r.b != none or uses[p[0]] != 1 or uses[p[1]] != 1 or l.a != r.a) continue;
        if (l.imm <= 0 or r.imm <= 0 or l.imm + r.imm != i.ty.bits()) continue;
        i.op = .extr;
        i.flags = .{};
        i.a = l.a;
        i.b = none;
        i.imm = r.imm;
        uses[l.a] -= 1;
        f.remove(p[0]);
        f.remove(p[1]);
        return true;
    }
    return false;
}

fn lower(f: *Func, v: V, uses: []u32, feat: Features) Error!void {
    if (turn(f, v, uses) or turnBy(f, v, uses)) return;
    const i = &f.insts[v];
    switch (i.op) {
        .shl, .shr, .sar => distance(f, v, uses),
        .cbr => {
            const r = try flags(f, v, i.a, uses);
            i.op = .brcc;
            i.cc = r.cc;
            i.from = if (r.float) .f32 else .void;
            i.a = none;
        },
        .select => {
            const ty = i.ty;
            if (!ty.isInt()) {
                if (ty.isVec()) return error.Unsupported;
                // In general registers, where there is a conditional move.
                const it = ir.Ty.int(ty.size());
                const x = try f.before(v, .{ .op = .bitcast, .ty = it, .from = ty, .a = i.b });
                const y = try f.before(v, .{ .op = .bitcast, .ty = it, .from = ty, .a = i.c });
                const w = try f.before(v, .{ .op = .select, .ty = it, .a = i.a, .b = x, .c = y });
                uses[w] = 1;
                i.* = .{ .op = .bitcast, .ty = ty, .from = it, .a = w, .block = i.block, .prev = i.prev, .next = i.next, .loc = i.loc };
                return;
            }
            const r = try flags(f, v, i.a, uses);
            i.op = .selcc;
            i.cc = r.cc;
            i.from = if (r.float) .f32 else .void;
            i.a = none;
        },
        .icmp, .fcmp => {
            if (uses[v] == 0) return;
            if (i.op == .icmp and !i.ty.isInt()) return error.Unsupported;
            if (i.op == .fcmp and i.ty.isVec()) return error.Unsupported;
            const r = try flags(f, v, v, uses);
            i.op = .setcc;
            i.ty = .i8;
            i.cc = r.cc;
            i.from = if (r.float) .f32 else .void;
            i.a = none;
            i.b = none;
            i.imm = 0;
        },
        .add => if (i.b != none and (i.ty == .i64 or i.ty == .i32)) {
            // x + (y << n)
            inline for (.{ .{ "a", "b" }, .{ "b", "a" } }) |n| {
                const d = f.insts[@field(i, n[0])];
                if (i.op == .add and d.op == .shl and d.b == none and d.imm <= 3 and d.ty == i.ty and uses[@field(i, n[0])] == 1) {
                    const base = @field(i, n[1]);
                    i.op = .lea;
                    i.a = base;
                    i.b = d.a;
                    i.scale = @intCast(d.imm);
                    i.imm = 0;
                }
            }
        },
        .zext, .sext => if (i.ty.isInt() and foldableLoad(f, i.a, v, uses) and f.insts[i.a].from == .void) {
            const d = f.insts[i.a];
            const old = i.a;
            const signed = i.op == .sext;
            const ty = i.ty;
            i.op = .load;
            i.from = d.ty;
            i.ty = ty;
            i.a = d.a;
            i.b = d.b;
            i.scale = d.scale;
            i.imm = d.imm;
            i.flags = d.flags;
            i.flags.nsw = signed;
            f.remove(old);
            // Its place is the load's: nothing in between writes memory.
        },
        else => {},
    }
    // One operand from memory.
    const j = &f.insts[v];
    var fold = switch (j.op) {
        .add, .sub, .@"and", .@"or", .xor, .cmpf => j.ty == .i32 or j.ty == .i64 or j.op == .cmpf,
        .mul => j.ty == .i32 or j.ty == .i64,
        .fadd, .fsub, .fmul, .fdiv, .fmin, .fmax => !j.ty.isVec() or feat.avx,
        .fcmpf => true,
        else => false,
    };
    if (j.ty.isVec() and !feat.avx) fold = false;
    if (j.ty.isVec() and !j.ty.isFloat()) fold = false;
    if (!fold or j.b == none or j.c != none) return;
    if (j.op.commutes() and !foldableLoad(f, j.b, v, uses) and foldableLoad(f, j.a, v, uses)) std.mem.swap(V, &j.a, &j.b);
    if (j.a == j.b or !foldableLoad(f, j.b, v, uses)) return;
    const d = f.insts[j.b];
    if (d.from != .void or d.ty != j.ty) return;
    const old = j.b;
    j.b = d.a;
    j.c = d.b;
    j.scale = d.scale;
    j.imm = d.imm;
    j.flags.mem = true;
    f.remove(old);
}

/// A load used once, in the same block, with nothing that writes memory in between.
pub fn foldableLoad(f: *const Func, x: V, user: V, uses: []const u32) bool {
    if (x == none) return false;
    const d = &f.insts[x];
    if (d.op != .load or uses[x] != 1 or d.flags.@"volatile" or d.block != f.insts[user].block) return false;
    var u = d.next;
    for (0..64) |_| {
        if (u == user) return true;
        if (u == none) return false;
        switch (f.insts[u].op) {
            .store, .call, .memcpy, .memmove, .memset => return false,
            else => |op| if (op.isAtomic()) return false,
        }
        u = f.insts[u].next;
    }
    return false;
}

pub fn smallConst(f: *const Func, x: V) bool {
    const d = &f.insts[x];
    return d.op == .iconst and d.ty.isInt() and d.imm >= std.math.minInt(i32) and d.imm <= std.math.maxInt(i32);
}

/// Whether operand `k` of `v` may be a constant or a stack address as it is.
fn direct(f: *const Func, v: V, k: u32) bool {
    const i = &f.insts[v];
    const x = f.operand(v, k).?.*;
    const slot = f.insts[x].op == .slot;
    switch (i.op) {
        .phi, .ret => return !slot,
        .call => return k > 0,
        .load, .lea => return slot and k == 0,
        .store => return (slot and k == 0) or (!slot and k == 2),
        else => return slot and i.flags.mem and k == 1,
    }
}

fn operands(f: *Func, v: V) Error!void {
    var k: u32 = 0;
    while (f.operand(v, k)) |p| : (k += 1) {
        const x = p.*;
        if (x == none) continue;
        if (f.insts[x].op != .slot and !smallConst(f, x)) continue;
        if (direct(f, v, k)) continue;
        var i = f.insts[x];
        // A stack address in a register is computed; a constant is simply repeated.
        if (i.op == .slot) i = .{ .op = .lea, .ty = .i64, .a = x };
        i.loc = 0;
        i.prev = none;
        i.next = none;
        var at = v;
        if (f.insts[v].op == .phi) {
            at = f.term(f.preds(f.insts[v].block)[k]);
        }
        // Not between flags and their user.
        const pv = f.insts[at].prev;
        if (pv != none) switch (f.insts[pv].op) {
            .cmpf, .testf, .fcmpf => at = pv,
            else => {},
        };
        const c = try f.make(i);
        f.linkBefore(at, c);
        // The operand array may be the instruction's own fields: take the pointer again.
        f.operand(v, k).?.* = c;
    }
}
