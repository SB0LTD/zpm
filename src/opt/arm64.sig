//! ARM64 (AArch64): instruction selection, what the register allocator has to know, and the
//! output as arm64_asm.sig's instructions. The order of the steps is that of x86-64.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const loops = @import("loops.sig");
const sel = @import("select.sig");
const simplify = @import("simplify.sig");
const ra = @import("regalloc.sig");
const emit = @import("emit.sig");
const variables = @import("variables.sig");
const placement = @import("placement.sig");
const overalign = @import("overalign.sig");
const softfloat = @import("softfloat.sig");
pub const as = @import("arm64_asm.sig");
pub const vector = @import("arm64_vector.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const M = as.M;
const none = ir.none;
const Place = emit.Place;

const sp = as.sp;
const zr = as.zr;
const vec = as.vec;
const fp = 29;
/// The return address; between the prologue and the epilogue, the target of an indirect call.
const lr = 30;
/// For large constants, far addresses, quotients and copy cycles; no value lives there.
const t0 = 16;
const t1 = 17;
const v0 = vec + 30;
const v1 = vec + 31;

pub const Config = struct {
    /// Registers a function must give back as it found them; of vectors the lower halves.
    saved_gp: u32 = 0x1ff8_0000,
    saved_sse: u32 = 0xff00,
    /// Atomics in one instruction (ARMv8.1).
    lse: bool = false,
    /// A frame record even where nothing needs it.
    frame: bool = false,
    /// Touch every page of a large frame, in order: Windows grows the stack only that way.
    probe: bool = false,
    /// Save and restore two registers at once only if their numbers follow each other: the unwind
    /// information of Windows has no code for others.
    adjacent: bool = false,
    /// The function takes a variable number of arguments: it stores x0-x7 right below the
    /// arguments on the stack, and `frame` with imm 2 is where that array begins.
    varargs: bool = false,
    /// The function moves the stack pointer itself (alloca, arrays of variable length): its slots
    /// are found from the frame pointer. No slot may ask for more than 16.
    dynamic: bool = false,
    /// Wherever an indirect branch may go begins with `bti`: the function, the entries of its
    /// tables, landing pads, and what follows its calls if they may return again (`twice`).
    landing: bool = false,
    twice: bool = false,
    /// The return address is signed: where the function stores it, or always.
    sign: enum { none, stored, all } = .none,
    /// With the second key instead of the first.
    key_b: bool = false,
    /// Only general registers may be used.
    general: bool = false,
};

/// Everything after the machine-independent passes. `sink` has label(block) and inst(M).
pub fn generate(f: *Func, s: *Scratch, conf: Config, sink: anytype) !void {
    if (conf.general) {
        if (softfloat.hasFloats(f)) return error.Unsupported;
        try softfloat.countBits(f);
    }
    if (conf.dynamic) try overalign.run(f, 16);
    if (f.big) try wholeOnly(f);
    try select(f, s);
    const r = try ra.For(Target).run(f, s, conf);
    try run(f, s, conf, &r, sink);
}

/// With the highest byte first a register holds a vector's memory as one number: the first lane is the
/// upper one. Whole vectors are right so, and what counts lanes is refused.
fn wholeOnly(f: *const Func) Error!void {
    for (f.insts[0..f.n]) |*i| switch (i.op) {
        .extract, .lengthen, .bits, .machine => return error.Unsupported,
        .bitcast => if (i.ty.isVec() != i.from.isVec()) return error.Unsupported,
        else => {},
    };
}

/// What the allocator asks.
pub const Target = struct {
    pub const Config = Conf;
    pub const regs = 64;
    pub const vec = as.vec;
    pub const fixed = [_]u8{ t0, t1, 18, fp, lr, sp, v0, v1 };

    /// Calls keep only the lower halves of v8-v15.
    pub fn allowed(g: u32, ty: Ty) bool {
        return !(ty.isVec() and g >= as.vec + 8 and g < as.vec + 16);
    }
    pub fn costly(_: usize) bool {
        return false;
    }
    /// DWARF's number of a register.
    pub fn dwarf(g: u8) u16 {
        return if (g < as.vec) g else @as(u16, g) - as.vec + 64;
    }
    /// Operands read after the result's register has been written.
    pub fn isLate(f: *const Func, v: V, k: u32, _: Conf) bool {
        const i = &f.insts[v];
        return switch (i.op) {
            .swap, .fetchadd, .cas => true,
            .fma, .fmin, .fmax => i.ty.isVec() and k <= 1,
            .blend => k >= 1,
            .machine => k >= 1 and vector.isTied(i.imm),
            else => false,
        };
    }
    /// This operand is a constant or a stack address, not a register.
    pub fn isDirect(f: *const Func, v: V, k: u32) bool {
        const d = &f.insts[f.operand(v, k).?.*];
        if (d.op == .slot) return true;
        if (d.op != .iconst or !d.ty.isInt()) return false;
        return switch (f.insts[v].op) {
            .phi, .ret => true,
            .call => k > 0,
            .store => k == 2 and d.imm == 0,
            .selcc => k > 0 and d.imm == 0,
            else => false,
        };
    }
    pub fn constraints(r: *ra.Ra, _: Conf) Error!void {
        const f = r.f;
        for (f.rpo[0..f.nr]) |b| {
            const w = ra.freq(f, b);
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                const x = switch (i.op) {
                    .copy, .trunc, .zext, .bitcast, .blend => i.a,
                    .cas => i.c,
                    .fma => if (i.ty.isVec()) i.c else continue,
                    .machine => if (vector.isTied(i.imm)) i.a else continue,
                    .memcpy, .memmove, .memset => return error.Unsupported,
                    else => continue,
                };
                r.addTie(v, x, 0, w);
                r.addTie(x, v, 0, w);
            }
        }
    }
};
const Conf = Config;

// Selection.

/// The index of a load, store or `lea`, and `b` of an `add`, may be the lower half of its
/// register: `cc` is .ult then, or .slt for one with a sign.
fn index(f: *Func, v: V, uses: []u32) void {
    const i = &f.insts[v];
    i.cc = .eq;
    if (i.b == none or i.b == i.a or !half(f, i.b)) return;
    const d = f.insts[i.b];
    const old = i.b;
    i.b = d.a;
    i.cc = if (d.op == .zext) .ult else .slt;
    sel.release(f, old, uses);
}
fn half(f: *const Func, x: V) bool {
    const d = &f.insts[x];
    return (d.op == .zext or d.op == .sext) and d.from == .i32 and d.ty == .i64;
}
fn extension(i: *const ir.Inst) as.Ext {
    return if (i.cc == .ult) .uxtw else if (i.cc == .slt) .sxtw else .none;
}

/// An operand's shift by a constant travels in `scale` (how far) and `from` (which way) of
/// add, sub, and, or, xor and cmpf.
const Way = struct {
    const lsl: Ty = .void;
    const lsr: Ty = .i8;
    const asr: Ty = .i16;
};

pub fn select(f: *Func, s: *Scratch) Error!void {
    const mark = s.pos;
    defer s.pos = mark;
    try sel.prepare(f);
    try legal(f);
    // Addresses and constants that `legal` made need not be made again in every round.
    if (try loops.hoist(f, s)) {
        s.pos = mark;
        try cfg.analyze(f, s);
    }
    const uses = try s.fill(u32, f.insts.len, 0);
    sel.count(f, uses);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].last;
        while (v != none) {
            try lower(f, v, uses);
            v = f.insts[v].prev;
        }
    }
    @memset(uses, 0);
    sel.count(f, uses);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].last;
        while (v != none) {
            const pv = f.insts[v].prev;
            const i = &f.insts[v];
            if (uses[v] == 0 and (i.op.isPure() or i.op == .setcc or i.op == .selcc or i.op == .madd or i.op == .msub or (i.op == .load and !i.flags.@"volatile"))) {
                sel.drop(f, v, uses);
            }
            v = pv;
        }
    }
    try neighbours(f, s);
    // Flags nobody reads, and stack addresses wanted in a register.
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const nx = f.insts[v].next;
            switch (f.insts[v].op) {
                .cmpf, .testf, .fcmpf => switch (f.insts[nx].op) {
                    .setcc, .selcc, .brcc => {},
                    else => {
                        f.remove(v);
                        v = nx;
                        continue;
                    },
                },
                else => {},
            }
            var k: u32 = 0;
            while (f.operand(v, k)) |p| : (k += 1) {
                if (p.* == none or f.insts[p.*].op != .slot) continue;
                const ok = switch (f.insts[v].op) {
                    .load, .store, .lea => k == 0,
                    .call => k > 0,
                    else => false,
                };
                if (ok) continue;
                var at = v;
                if (f.insts[v].op == .phi) at = f.term(f.preds(f.insts[v].block)[k]);
                const x = p.*;
                const c = try f.make(.{ .op = .lea, .ty = .i64, .a = x });
                f.linkBefore(at, c);
                f.operand(v, k).?.* = c;
            }
            v = nx;
        }
    }
}

/// Loads and stores that touch, moved next to each other: one instruction does both.
fn neighbours(f: *Func, s: *Scratch) Error!void {
    // Any other instruction may know where the slots are by now.
    const escaped = try s.fill(bool, f.ns, true);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) {
            const mate = findMate(f, escaped, v);
            if (mate == none) {
                v = f.insts[v].next;
                continue;
            }
            const next = f.insts[mate].next;
            if (f.insts[v].op == .load) {
                // Its address in the terms of the first one: a slot may be named further down.
                const i = &f.insts[mate];
                i.imm = offset(f, mate) - (offset(f, v) - f.insts[v].imm);
                i.a = f.insts[v].a;
                if (f.insts[v].next != mate) {
                    f.unlink(mate);
                    f.linkAfter(v, mate);
                    v = f.insts[mate].next;
                } else v = next;
            } else {
                if (f.insts[v].next != mate) {
                    f.unlink(v);
                    f.linkBefore(mate, v);
                }
                v = next;
            }
        }
    }
}
/// From the register or the slot that the address begins with.
fn offset(f: *const Func, v: V) i64 {
    const i = &f.insts[v];
    return i.imm + if (f.insts[i.a].op == .slot) f.insts[i.a].imm else 0;
}
fn single(f: *const Func, v: V) bool {
    const i = &f.insts[v];
    if (i.op != .load and i.op != .store) return false;
    return i.b == none and !i.flags.@"volatile" and !i.flags.ordered and i.ty.size() >= 4 and
        (i.op == .store or i.from == .void) and @rem(offset(f, v), i.ty.size()) == 0;
}
/// An access behind `v` for the bytes right before or after, if nothing between them minds.
fn findMate(f: *const Func, escaped: []const bool, v: V) V {
    if (!single(f, v)) return none;
    const i = &f.insts[v];
    const base = &f.insts[i.a];
    const mine = simplify.range(f, v);
    var seen: [4]V = undefined; // what changes memory on the way
    var n: usize = 0;
    var u = i.next;
    for (0..14) |_| {
        if (u == none) return none;
        const x = &f.insts[u];
        const same = x.op == i.op and x.ty == i.ty and single(f, u) and
            (x.a == i.a or (base.op == .slot and f.insts[x.a].op == .slot and f.insts[x.a].aux == base.aux));
        if (same and @abs(offset(f, u) - offset(f, v)) == i.ty.size() and @abs(offset(f, v)) < 60 * i.ty.size()) {
            if (i.op == .store) return u;
            const r = simplify.range(f, u);
            for (seen[0..n]) |m| if (simplify.clobbers(f, escaped, m, r) != .no) return none;
            return u;
        }
        switch (x.op) {
            .load => {
                if (x.flags.ordered) return none;
                if (i.op == .store and simplify.alias(f, escaped, simplify.range(f, u), mine) != .no) return none;
            },
            .store => {
                if (x.flags.ordered) return none;
                if (i.op == .store) {
                    if (simplify.clobbers(f, escaped, u, mine) != .no) return none;
                } else {
                    if (n == seen.len) return none;
                    seen[n] = u;
                    n += 1;
                }
            },
            .cmpf, .testf, .fcmpf => {},
            else => |op| if (op.hasEffect()) return none,
        }
        u = x.next;
    }
    return none;
}

/// What this block has computed already, for `legal`.
const Known = struct {
    v: [16]V = @splat(none),
    n: usize = 0,

    fn get(k: *Known, f: *Func, at: V, i: ir.Inst) Error!V {
        for (k.v) |v| if (v != none) {
            const x = &f.insts[v];
            if (x.op == i.op and x.ty == i.ty and x.a == i.a and x.b == i.b and x.scale == i.scale and x.imm == i.imm) return v;
        };
        const v = try f.before(at, i);
        k.v[k.n % k.v.len] = v;
        k.n += 1;
        return v;
    }
    fn has(k: *const Known, f: *const Func, a: V, b: V, scale: u8) bool {
        for (k.v) |v| if (v != none) {
            const x = &f.insts[v];
            if (x.op == .lea and x.a == a and x.b == b and x.scale == scale and x.imm == 0) return true;
        };
        return false;
    }
    fn con(k: *Known, f: *Func, at: V, ty: Ty, x: i64) Error!V {
        return k.get(f, at, .{ .op = .iconst, .ty = ty, .imm = ir.signExtend(x, ty.bits()), .flags = .{ .mark = true } });
    }
};

/// Every address and constant becomes one an instruction can hold.
fn legal(f: *Func) Error!void {
    for (f.rpo[0..f.nr]) |b| {
        var known: Known = .{};
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            const imm = i.b == none and i.ty.isInt();
            switch (i.op) {
                .iconst => if (i.ty.isInt() and i.imm != 0) {
                    i.flags.mark = true;
                },
                .load, .store => try address(f, v, &known),
                .lea => {
                    if (i.b != none and f.insts[i.a].op == .slot) {
                        i.a = try known.get(f, v, .{ .op = .lea, .ty = .i64, .a = i.a });
                    }
                    if (i.imm == 0 or as.addFits(i.imm) or f.insts[i.a].op == .slot) continue;
                    const c = try known.con(f, v, .i64, i.imm);
                    const j = &f.insts[v];
                    j.imm = 0;
                    if (j.b == none) {
                        j.b = c;
                        j.scale = 0;
                    } else j.a = try known.get(f, v, .{ .op = .add, .ty = .i64, .a = j.a, .b = c });
                },
                .add, .sub, .icmp => if (imm) {
                    if (i.op == .icmp and i.ty.size() < 4) i.imm = if (i.cc.isSigned()) ir.signExtend(i.imm, i.ty.bits()) else ir.zeroExtend(i.imm, i.ty.bits());
                    if (as.addFits(i.imm)) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .@"and", .@"or", .xor => if (imm) {
                    if (i.op == .xor and i.imm == -1) continue;
                    if (as.bitmask(i.imm, i.ty == .i64) != null) continue;
                    if (as.bitmask(ir.zeroExtend(i.imm, i.ty.bits()), i.ty == .i64) != null) {
                        i.imm = ir.zeroExtend(i.imm, i.ty.bits());
                        continue;
                    }
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .mul, .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem => if (imm) {
                    if (i.op == .mul and i.imm > 2 and std.math.isPowerOfTwo(i.imm - 1)) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                else => {},
            }
        }
    }
}
fn address(f: *Func, v: V, known: *Known) Error!void {
    const size = f.insts[v].ty.size();
    if (f.insts[v].flags.ordered) {
        const i = f.insts[v];
        if (i.b == none and i.imm == 0 and f.insts[i.a].op != .slot) return;
        var a = try known.get(f, v, .{ .op = .lea, .ty = .i64, .a = i.a });
        if (f.insts[i.a].op != .slot) a = i.a;
        if (i.b != none) a = try known.get(f, v, .{ .op = .lea, .ty = .i64, .a = a, .b = i.b, .scale = i.scale });
        if (i.imm != 0) a = try known.get(f, v, .{ .op = .add, .ty = .i64, .a = a, .b = try known.con(f, v, .i64, i.imm) });
        const j = &f.insts[v];
        j.a = a;
        j.b = none;
        j.scale = 0;
        j.imm = 0;
        return;
    }
    if (f.insts[v].b != none) {
        const i = f.insts[v];
        const slot = f.insts[i.a].op == .slot;
        if (i.scale == 0 or @as(u32, 1) << @intCast(i.scale) == size) {
            if (i.imm == 0 and !slot) return;
            if (!shared(f, v) and !known.has(f, i.a, i.b, i.scale) and (slot or as.addFits(i.imm))) {
                // The fixed part once, in front of the loop if there is one.
                const a = try known.get(f, v, .{ .op = .lea, .ty = .i64, .a = i.a, .imm = i.imm });
                f.insts[v].a = a;
                f.insts[v].imm = 0;
                return;
            }
        }
        const base = if (slot) try known.get(f, v, .{ .op = .lea, .ty = .i64, .a = i.a }) else i.a;
        const a = try known.get(f, v, .{ .op = .lea, .ty = .i64, .a = base, .b = i.b, .scale = i.scale });
        const j = &f.insts[v];
        j.a = a;
        j.b = none;
        j.scale = 0;
    }
    const i = f.insts[v];
    if (f.insts[i.a].op == .slot or as.offsetFits(i.imm, size)) return;
    const hi = i.imm & ~@as(i64, 0xfff);
    if (as.addFits(hi) and as.offsetFits(i.imm - hi, size)) {
        const a = try known.get(f, v, .{ .op = .lea, .ty = .i64, .a = i.a, .imm = hi });
        f.insts[v].a = a;
        f.insts[v].imm = i.imm - hi;
        return;
    }
    const c = try known.con(f, v, .i64, i.imm);
    f.insts[v].b = c;
    f.insts[v].scale = 0;
    f.insts[v].imm = 0;
}
/// Another access near `v` differs only in its fixed part.
fn shared(f: *const Func, v: V) bool {
    const i = &f.insts[v];
    if (i.ty.isVec()) return true;
    var u = i.next;
    for (0..32) |_| {
        if (u == none) return false;
        const x = &f.insts[u];
        if ((x.op == .load or x.op == .store) and x.a == i.a and x.b == i.b and x.scale == i.scale and x.imm != i.imm) return true;
        u = x.next;
    }
    return false;
}

/// Nothing but zeros above the bits of this narrow value.
fn clean(f: *const Func, v: V, depth: u32) bool {
    const i = &f.insts[v];
    if (depth == 0) return false;
    return switch (i.op) {
        .load => !(i.from != .void and i.flags.nsw),
        .icmp, .fcmp, .setcc, .swap, .fetchadd, .cas, .zext => true,
        .iconst => i.imm >= 0,
        .@"and" => (if (i.b == none) i.imm >= 0 else clean(f, i.b, depth - 1)) or clean(f, i.a, depth - 1),
        .@"or", .xor => (if (i.b == none) i.imm >= 0 else clean(f, i.b, depth - 1)) and clean(f, i.a, depth - 1),
        .select, .selcc => clean(f, i.b, depth - 1) and clean(f, i.c, depth - 1),
        .copy => clean(f, i.a, depth - 1),
        else => false,
    };
}

/// `x` with the bits above its narrow type made right.
fn wide(f: *Func, at: V, x: V, ty: Ty, signed: bool, uses: []u32) Error!V {
    if (!signed and clean(f, x, 4)) return x;
    const e = try f.before(at, .{ .op = if (signed) .sext else .zext, .ty = .i32, .from = ty, .a = x });
    uses[e] = 1;
    return e;
}

const Flags = struct { cc: ir.Cc, float: bool };
/// The flags of condition `c`, computed in front of `at`; what to test.
fn flags(f: *Func, at: V, c: V, uses: []u32) Error!Flags {
    const d = f.insts[c];
    if (d.op == .icmp and d.ty.isInt()) {
        if (at != c) sel.release(f, c, uses);
        const narrow = d.ty.size() < 4;
        const ty: Ty = if (narrow) .i32 else d.ty;
        if (d.b == none and d.imm == 0 and (d.cc == .eq or d.cc == .ne)) {
            const e = f.insts[d.a];
            // Not one that has taken in a shift already.
            if (e.op == .@"and" and e.ty == d.ty and e.scale == 0) {
                const m = ir.zeroExtend(e.imm, e.ty.bits());
                if (e.b == none and as.bitmask(m, ty == .i64) != null) {
                    sel.release(f, d.a, uses);
                    _ = try f.before(at, .{ .op = .testf, .ty = ty, .a = e.a, .imm = m });
                    return .{ .cc = d.cc, .float = false };
                }
                if (e.b != none and !narrow) {
                    sel.release(f, d.a, uses);
                    _ = try f.before(at, .{ .op = .testf, .ty = ty, .a = e.a, .b = e.b });
                    return .{ .cc = d.cc, .float = false };
                }
            }
            if (narrow and !clean(f, d.a, 4)) {
                _ = try f.before(at, .{ .op = .testf, .ty = .i32, .a = d.a, .imm = ir.zeroExtend(-1, d.ty.bits()) });
            } else _ = try f.before(at, .{ .op = .testf, .ty = ty, .a = d.a, .b = d.a });
            return .{ .cc = d.cc, .float = false };
        }
        var a = d.a;
        var b = d.b;
        if (narrow) {
            a = try wide(f, at, a, d.ty, d.cc.isSigned(), uses);
            if (b == d.a) b = a else if (b != none) b = try wide(f, at, b, d.ty, d.cc.isSigned(), uses);
        }
        _ = try f.before(at, .{ .op = .cmpf, .ty = ty, .a = a, .b = b, .imm = d.imm });
        return .{ .cc = d.cc, .float = false };
    }
    if (d.op == .fcmp and !d.ty.isVec()) {
        if (at != c) sel.release(f, c, uses);
        var a = d.a;
        var b = d.b;
        var cc = d.cc;
        if (cc == .ult or cc == .ule) {
            std.mem.swap(V, &a, &b);
            cc = cc.swap();
        }
        if (f.insts[b].op == .iconst and f.insts[b].imm == 0) b = none;
        _ = try f.before(at, .{ .op = .fcmpf, .ty = d.ty, .a = a, .b = b });
        return .{ .cc = cc, .float = true };
    }
    if (clean(f, c, 4)) {
        _ = try f.before(at, .{ .op = .testf, .ty = .i32, .a = c, .b = c });
    } else _ = try f.before(at, .{ .op = .testf, .ty = .i32, .a = c, .imm = 0xff });
    return .{ .cc = .ne, .float = false };
}

fn lower(f: *Func, v: V, uses: []u32) Error!void {
    const i = &f.insts[v];
    const word = i.ty == .i32 or i.ty == .i64;
    switch (i.op) {
        .cbr => {
            const r = try flags(f, v, i.a, uses);
            i.op = .brcc;
            i.cc = r.cc;
            i.from = if (r.float) .f32 else .void;
            i.a = none;
        },
        .shl, .shr, .sar => sel.distance(f, v, uses),
        .select => {
            if (i.ty.isVec()) return error.Unsupported;
            const r = try flags(f, v, i.a, uses);
            i.op = .selcc;
            i.cc = r.cc;
            i.from = if (r.float) .f32 else .void;
            i.a = none;
        },
        .icmp, .fcmp => {
            if (uses[v] == 0) return;
            if (i.ty.isVec()) return error.Unsupported;
            const r = try flags(f, v, v, uses);
            i.op = .setcc;
            i.ty = .i8;
            i.cc = r.cc;
            i.from = if (r.float) .f32 else .void;
            i.a = none;
            i.b = none;
            i.imm = 0;
        },
        .add, .sub, .@"and", .@"or", .xor, .cmpf => if (word and i.b != none and i.scale == 0) {
            if (i.op == .@"or" and turn(f, v, uses)) return;
            if (sel.turnBy(f, v, uses)) {
                i.imm = -1;
                return;
            }
            if (i.op == .sub and f.insts[i.a].op == .iconst and f.insts[i.a].imm == 0) {
                uses[i.a] -= 1;
                i.op = .neg;
                i.a = i.b;
                i.b = none;
                return;
            }
            if (i.op == .add) for ([_][2]V{ .{ i.a, i.b }, .{ i.b, i.a } }) |p| {
                // x + 1 or x.
                const z = f.insts[p[0]];
                if (z.op != .zext or uses[p[0]] != 1 or p[0] == p[1]) continue;
                const c = &f.insts[z.a];
                if ((c.op != .icmp and c.op != .fcmp) or c.ty.isVec() or uses[z.a] != 1) continue;
                f.remove(p[0]);
                const t = try flags(f, v, z.a, uses);
                const j = &f.insts[v];
                j.op = .selcc;
                j.scale = 1;
                j.cc = t.cc;
                j.from = if (t.float) .f32 else .void;
                j.a = none;
                j.b = p[1];
                j.c = p[1];
                uses[p[1]] += 1;
                return;
            };
            if (i.op == .add or i.op == .sub) {
                inline for (.{ .{ "b", "a" }, .{ "a", "b" } }) |n| {
                    const x = @field(i, n[0]);
                    const d = f.insts[x];
                    if (i.a != i.b and (i.op == .add or n[0][0] == 'b') and d.op == .mul and d.ty == i.ty and d.b != none and uses[x] == 1) {
                        const other = @field(i, n[1]);
                        i.op = if (i.op == .add) .madd else .msub;
                        i.a = d.a;
                        i.b = d.b;
                        i.c = other;
                        f.remove(x);
                        return;
                    }
                }
            }
            if (i.op.commutes() and !shifted(f, i.b, i.ty, uses) and shifted(f, i.a, i.ty, uses)) std.mem.swap(V, &i.a, &i.b);
            if (i.a != i.b and shifted(f, i.b, i.ty, uses)) {
                const d = f.insts[i.b];
                const old = i.b;
                i.b = d.a;
                i.scale = @intCast(d.imm);
                i.from = switch (d.op) {
                    .shl => Way.lsl,
                    .shr => Way.lsr,
                    else => Way.asr,
                };
                f.remove(old);
            }
            i.cc = .eq;
            if (i.op == .add and i.ty == .i64 and i.from == Way.lsl and i.scale <= 4) {
                if (i.scale == 0 and half(f, i.a) and !half(f, i.b)) std.mem.swap(V, &i.a, &i.b);
                index(f, v, uses);
            }
        },
        .load, .store => index(f, v, uses),
        .lea => if (i.ty == .i64 and i.scale <= 4) index(f, v, uses),
        .zext, .sext => if (i.ty.isInt() and sel.foldableLoad(f, i.a, v, uses) and f.insts[i.a].from == .void and !f.insts[i.a].flags.ordered) {
            const d = f.insts[i.a];
            const old = i.a;
            const signed = i.op == .sext;
            i.op = .load;
            i.from = d.ty;
            i.a = d.a;
            i.b = d.b;
            i.scale = d.scale;
            i.cc = .eq;
            i.imm = d.imm;
            i.flags = d.flags;
            i.flags.nsw = signed;
            f.remove(old);
            index(f, v, uses);
        },
        else => {},
    }
}
fn shifted(f: *const Func, x: V, ty: Ty, uses: []const u32) bool {
    const d = &f.insts[x];
    return (d.op == .shl or d.op == .shr or d.op == .sar) and d.b == none and d.ty == ty and uses[x] == 1 and d.imm > 0 and d.imm < ty.bits();
}
/// (x << n) | (x >> (bits - n)) turns the bits around.
fn turn(f: *Func, v: V, uses: []u32) bool {
    const i = &f.insts[v];
    for ([_][2]V{ .{ i.a, i.b }, .{ i.b, i.a } }) |p| {
        const l = f.insts[p[0]];
        const r = f.insts[p[1]];
        if (l.op != .shl or r.op != .shr or !shifted(f, p[0], i.ty, uses) or !shifted(f, p[1], i.ty, uses)) continue;
        if (l.a != r.a or l.imm + r.imm != i.ty.bits()) continue;
        i.op = .extr;
        i.a = l.a;
        i.b = l.a;
        i.imm = r.imm;
        uses[l.a] -= 1;
        f.remove(p[0]);
        f.remove(p[1]);
        return true;
    }
    return false;
}

// Output.

fn E(comptime Sink: type) type {
    return struct {
        const Self = @This();
        f: *Func,
        r: *const ra.Result,
        conf: Config,
        sink: Sink,
        moves: []emit.Move,
        nm: usize = 0,
        loc: u32 = 0,
        size: u32,
        saved: []const u8,
        saved_size: u32,
        record: bool,
        realign: u32,
        /// Small enough for branches of 32 KB.
        small: bool,
        /// The last memory access, which the next may join, or an addition to an address.
        wait: ?M = null,
        cursor: variables.Cursor = .{},
        /// Points that come behind that access, whatever it becomes: nobody shall get other code
        /// because of them.
        first_held: u32 = 0,
        held: u32 = 0,

        pub fn point(e: *Self, n: u32, less: bool) !void {
            if (comptime !variables.knowsPoints(Sink)) return;
            // A call never waits, so `less` does not matter for what is held.
            if (e.wait == null) return e.sink.point(n, less);
            if (e.held == 0) e.first_held = n;
            e.held += 1;
        }
        fn release(e: *Self) !void {
            const n = e.held;
            e.held = 0;
            if (comptime !variables.knowsPoints(Sink)) return;
            for (0..n) |k| try e.sink.point(e.first_held + @as(u32, @intCast(k)), false);
        }
        fn put(e: *Self, m0: M) !void {
            try e.rest();
            var m = m0;
            m.loc = e.loc;
            try e.sink.inst(m);
            try e.release();
        }
        fn rest(e: *Self) !void {
            if (e.wait) |m| {
                e.wait = null;
                try e.sink.inst(m);
                try e.release();
            }
        }
        fn out(e: *Self, m: M) !void {
            try e.cursor.out(e);
            const alone = (m.op == .ldr or m.op == .str) and m.b == zr and !m.fixed and m.ty.size() >= 4 and @rem(m.imm, m.ty.size()) == 0;
            // One instruction can do this and an access through `d`.
            const step = (m.op == .add_imm or m.op == .sub_imm) and m.ty == .i64 and m.d == m.a and m.d != sp and m.shift == 0 and m.imm < 256;
            if (e.wait) |w| {
                const size = m.ty.size();
                const access_ = w.op == .ldr or w.op == .str;
                if ((step and access_ and w.a == m.d and w.imm == 0 and w.d != w.a) or
                    (alone and !access_ and m.a == w.d and m.imm == 0 and m.d != m.a))
                {
                    var x = if (step) w else m;
                    const by = if (step) m else w;
                    x.imm = if (by.op == .add_imm) by.imm else -by.imm;
                    x.op = if (step) (if (w.op == .ldr) .ldr_post else .str_post) else if (m.op == .ldr) .ldr_pre else .str_pre;
                    e.wait = null;
                    return e.put(x);
                }
                if (alone and w.op == m.op and w.a == m.a and w.ty == m.ty and @abs(w.imm - m.imm) == size and
                    (m.op == .str or (w.d != m.d and w.d != m.a)))
                {
                    const lo = if (w.imm < m.imm) w else m;
                    const hi = if (w.imm < m.imm) m else w;
                    const n = @divExact(lo.imm, size);
                    if (n >= -64 and n < 64) {
                        e.wait = null;
                        return e.put(.{ .op = if (m.op == .ldr) .ldp else .stp, .ty = m.ty, .d = lo.d, .c = hi.d, .a = m.a, .imm = lo.imm });
                    }
                }
                try e.rest();
            }
            if (alone or step) {
                e.wait = m;
                e.wait.?.loc = e.loc;
            } else try e.put(m);
        }
        fn reg(e: *Self, v: V) Error!u8 {
            if (v == none) return zr;
            const g = e.r.reg[v];
            if (g == ra.no_reg) return error.Unsupported;
            return g;
        }
        /// Operand `k` of `v`, where a constant 0 is the zero register.
        fn orZero(e: *Self, v: V, k: u32) Error!u8 {
            return if (Target.isDirect(e.f, v, k)) zr else e.reg(e.f.operand(v, k).?.*);
        }
        fn w32(ty: Ty) Ty {
            return if (ty == .i64) .i64 else .i32;
        }
        fn slotMem(e: *Self, slot: u32, off: i64) emit.Mem {
            if (e.conf.dynamic) return .{ .base = fp, .disp = @intCast(@as(i64, e.f.slots[slot].off) + off - e.size - e.saved_size) };
            return .{ .base = sp, .disp = @intCast(@as(i64, e.f.slots[slot].off) + off) };
        }
        fn copy(e: *Self, ty: Ty, d: u8, s: u8) !void {
            if (d == s) return;
            if (d >= vec) return e.out(.{ .op = .fmov, .ty = ty, .d = d, .a = s });
            try e.out(.{ .op = .orr, .ty = w32(ty), .d = d, .a = zr, .b = s });
        }
        fn movImm(e: *Self, d: u8, ty: Ty, x: i64) !void {
            const wide_ = ty == .i64;
            const u: u64 = if (wide_) @bitCast(x) else @as(u32, @truncate(@as(u64, @bitCast(x))));
            const n: u32 = if (wide_) 4 else 2;
            var zeros: u32 = 0;
            var ones: u32 = 0;
            for (0..n) |k| {
                const h = (u >> @intCast(16 * k)) & 0xffff;
                zeros += @intFromBool(h == 0);
                ones += @intFromBool(h == 0xffff);
            }
            const t = w32(ty);
            if (zeros < n - 1 and ones < n - 1) if (as.bitmask(x, wide_) != null) return e.out(.{ .op = .orr_imm, .ty = t, .d = d, .a = zr, .imm = x });
            const inv = ones > zeros;
            const skip: u64 = if (inv) 0xffff else 0;
            var first = true;
            for (0..n) |k| {
                const h = (u >> @intCast(16 * k)) & 0xffff;
                if (h == skip) continue;
                try e.out(.{ .op = if (!first) .movk else if (inv) .movn else .movz, .ty = t, .d = d, .imm = @intCast(if (first and inv) h ^ 0xffff else h), .shift = @intCast(16 * k) });
                first = false;
            }
            if (first) try e.out(.{ .op = if (inv) .movn else .movz, .ty = t, .d = d });
        }
        /// d <- a + x; both may be the stack pointer.
        fn addImm(e: *Self, ty: Ty, d: u8, a: u8, x: i64) !void {
            const y = @abs(x);
            const op: as.Op = if (x < 0) .sub_imm else .add_imm;
            const t = w32(ty);
            if (y < 4096) return e.out(.{ .op = op, .ty = t, .d = d, .a = a, .imm = @intCast(y) });
            if (y < 1 << 24) {
                try e.out(.{ .op = op, .ty = t, .d = d, .a = a, .imm = @intCast(y >> 12), .shift = 12 });
                if (y & 0xfff != 0) try e.out(.{ .op = op, .ty = t, .d = d, .a = d, .imm = @intCast(y & 0xfff) });
                return;
            }
            if (t != .i64) return error.Unsupported;
            try e.movImm(t1, .i64, x);
            try e.out(.{ .op = .add_ext, .d = d, .a = a, .b = t1 });
        }
        /// A load or store of `m` at [base + off].
        fn access(e: *Self, m0: M, base: u8, off: i64, far: u8) !void {
            var m = m0;
            m.a = base;
            m.imm = off;
            if (!as.offsetFits(off, m.ty.size())) {
                try e.addImm(.i64, far, base, off);
                m.a = far;
                m.imm = 0;
            }
            try e.out(m);
        }
        fn memory(e: *Self, m0: M, i: *const ir.Inst) !void {
            var m = m0;
            m.fixed = i.flags.@"volatile";
            const d = &e.f.insts[i.a];
            if (d.op == .slot) {
                if (i.b != none) return error.Unsupported;
                const at = e.slotMem(d.aux, d.imm + i.imm);
                return e.access(m, at.base, at.disp, t0);
            }
            if (i.b == none) return e.access(m, try e.reg(i.a), i.imm, t0);
            m.a = try e.reg(i.a);
            m.b = try e.reg(i.b);
            m.shift = i.scale;
            m.ext = extension(i);
            try e.out(m);
        }

        // Parallel copies.
        pub fn temp(_: *Self, sse: bool) u8 {
            return if (sse) v0 else t0;
        }
        pub fn exchange(_: *Self, _: u8, _: u8) !bool {
            return false;
        }
        fn move(e: *Self, d: Place, v: V, ty: Ty) Error!void {
            const i = &e.f.insts[v];
            var s: Place = undefined;
            if (i.op == .slot) {
                s = .{ .addr = e.slotMem(i.aux, i.imm) };
            } else if (i.op == .iconst and i.ty.isInt()) {
                // Its register, if it has one, is held for other users only.
                s = .{ .imm = i.imm };
            } else if (e.r.reg[v] != ra.no_reg) {
                s = .{ .reg = e.r.reg[v] };
            } else if (e.r.slot[v] != none) {
                s = .{ .mem = e.slotMem(e.r.slot[v], emit.inSpill(e.f, ty)) };
            } else return error.Unsupported;
            try e.push(d, s, ty);
        }
        fn push(e: *Self, d: Place, s: Place, ty: Ty) Error!void {
            if (std.meta.eql(d, s)) return;
            if (e.nm == e.moves.len) return error.NoSpace;
            e.moves[e.nm] = .{ .d = d, .s = s, .ty = ty };
            e.nm += 1;
        }
        pub fn one(e: *Self, m: emit.Move) !void {
            switch (m.d) {
                .reg => |d| switch (m.s) {
                    .reg => |s| try e.copy(m.ty, d, s),
                    .imm => |x| try e.movImm(d, m.ty, x),
                    .mem => |x| try e.access(.{ .op = .ldr, .ty = m.ty, .d = d }, x.base, x.disp, t1),
                    .addr => |x| try e.addImm(.i64, d, x.base, x.disp),
                },
                .mem => |d| {
                    const near = as.offsetFits(d.disp, m.ty.size());
                    switch (m.s) {
                        .reg => |s| try e.access(.{ .op = .str, .ty = m.ty, .d = s }, d.base, d.disp, t1),
                        .imm => |x| {
                            if (x != 0) {
                                if (!near) return e.storeFar(m.ty, m.s, d);
                                try e.movImm(t1, m.ty, x);
                            }
                            try e.access(.{ .op = .str, .ty = m.ty, .d = if (x == 0) zr else t1 }, d.base, d.disp, t1);
                        },
                        .mem => |x| {
                            const ty: Ty = if (e.conf.general or m.ty.isVec()) m.ty else if (m.ty.size() == 8) .f64 else if (m.ty.size() == 4) .f32 else m.ty;
                            if (ty.isInt()) {
                                if (!near) return e.storeFar(ty, m.s, d);
                                try e.access(.{ .op = .ldr, .ty = ty, .d = t1 }, x.base, x.disp, t1);
                                return e.access(.{ .op = .str, .ty = ty, .d = t1 }, d.base, d.disp, t1);
                            }
                            try e.access(.{ .op = .ldr, .ty = ty, .d = v1 }, x.base, x.disp, t1);
                            try e.access(.{ .op = .str, .ty = ty, .d = v1 }, d.base, d.disp, t1);
                        },
                        .addr => |x| {
                            if (!near) return e.storeFar(.i64, m.s, d);
                            try e.addImm(.i64, t1, x.base, x.disp);
                            try e.access(.{ .op = .str, .ty = .i64, .d = t1 }, d.base, d.disp, t1);
                        },
                    }
                },
                else => return error.Unsupported,
            }
        }
        /// `s`, which is in no register, to a place that no store reaches at once: x9 has the address, and
        /// what is in it waits on the stack.
        fn storeFar(e: *Self, ty: Ty, s: Place, d: emit.Mem) !void {
            try e.out(.{ .op = .stp_pre, .d = 9, .c = zr, .a = sp, .imm = -16 });
            try e.addImm(.i64, 9, d.base, d.disp + @as(i64, if (d.base == sp) 16 else 0));
            switch (s) {
                .imm => |x| try e.movImm(t1, ty, x),
                .mem => |x| try e.access(.{ .op = .ldr, .ty = ty, .d = t1 }, x.base, x.disp + @as(i64, if (x.base == sp) 16 else 0), t1),
                .addr => |x| try e.addImm(.i64, t1, x.base, x.disp + @as(i64, if (x.base == sp) 16 else 0)),
                else => return error.Unsupported,
            }
            try e.access(.{ .op = .str, .ty = ty, .d = t1 }, 9, 0, t0);
            try e.out(.{ .op = .ldp_post, .d = 9, .c = zr, .a = sp, .imm = 16 });
        }
        fn flush(e: *Self) !void {
            return emit.parallel(e, vec);
        }
        fn place(e: *Self, v: V) ?Place {
            if (e.r.reg[v] != ra.no_reg) return .{ .reg = e.r.reg[v] };
            if (e.r.slot[v] != none) return .{ .mem = e.slotMem(e.r.slot[v], 0) };
            return null;
        }
        /// The copies that phis of `t` want on the edge from `b`.
        pub fn edge(e: *Self, b: B, t: B) Error!void {
            const f = e.f;
            var k: usize = 0;
            for (f.preds(t), 0..) |q, j| if (q == b) {
                k = j;
            };
            var v = f.blocks[t].first;
            while (v != none and f.insts[v].op == .phi) : (v = f.insts[v].next) {
                const p = e.place(v) orelse continue;
                try e.move(p, f.inputs(v)[k], emit.spillTy(f.insts[v].ty));
            }
        }

        const args_size = 64;
        /// The return address is signed in this function.
        fn signs(e: *const Self) bool {
            return switch (e.conf.sign) {
                .none => false,
                .stored => e.record,
                .all => true,
            };
        }
        fn enter(e: *Self) !void {
            if (e.signs()) {
                try e.put(.{ .op = .hint, .imm = if (e.conf.key_b) as.Hint.pacibsp else as.Hint.paciasp });
            } else if (e.conf.landing) try e.put(.{ .op = .hint, .imm = as.Hint.bti_c });
            if (e.conf.varargs) {
                try e.put(.{ .op = .sub_imm, .d = sp, .a = sp, .imm = args_size });
                for (0..4) |k| try e.put(.{ .op = .stp, .ty = .i64, .d = @intCast(2 * k), .c = @intCast(2 * k + 1), .a = sp, .imm = @intCast(16 * k) });
            }
            if (e.record) {
                try e.put(.{ .op = .stp_pre, .d = fp, .c = lr, .a = sp, .imm = -16 });
                try e.put(.{ .op = .add_imm, .d = fp, .a = sp });
            }
            try e.saves(true);
            var size: i64 = e.size;
            if (e.conf.probe and size >= 3 * 4096) {
                // Windows too finds the registers from x29 then, wherever the stack pointer is.
                try e.movImm(t0, .i64, size >> 12);
                try e.put(.{ .op = .sub_imm, .d = sp, .a = sp, .imm = 1, .shift = 12 });
                try e.put(.{ .op = .ldr, .ty = .i64, .d = 31, .a = sp });
                try e.put(.{ .op = .sub_imm, .d = t0, .a = t0, .imm = 1 });
                try e.put(.{ .op = .cbnz, .ty = .i64, .a = t0, .imm = -3 });
                size &= 4095;
            } else if (e.conf.probe) while (size >= 4096) : (size -= 4096) {
                try e.put(.{ .op = .sub_imm, .d = sp, .a = sp, .imm = 1, .shift = 12 });
                try e.put(.{ .op = .ldr, .ty = .i64, .d = 31, .a = sp }); // to the zero register
            };
            if (e.realign != 0) {
                try e.addImm(.i64, t0, sp, -size);
                try e.put(.{ .op = .and_imm, .d = sp, .a = t0, .imm = -@as(i64, e.realign) });
            } else if (size != 0) try e.addImm(.i64, sp, sp, -size);
        }
        /// `last`: the return, or the jump of a tail call.
        fn leave(e: *Self, last: M) !void {
            // Arrays of variable length move the stack pointer too.
            if (comptime variables.knows(Sink, "leaving")) e.sink.leaving();
            if (e.realign != 0 or e.conf.dynamic) {
                try e.addImm(.i64, sp, fp, -@as(i64, e.saved_size));
            } else if (e.size != 0) try e.addImm(.i64, sp, sp, e.size);
            try e.saves(false);
            if (e.record) try e.put(.{ .op = .ldp_post, .d = fp, .c = lr, .a = sp, .imm = 16 });
            if (e.conf.varargs) try e.put(.{ .op = .add_imm, .d = sp, .a = sp, .imm = args_size });
            if (e.signs()) try e.put(.{ .op = .hint, .imm = if (e.conf.key_b) as.Hint.autibsp else as.Hint.autiasp });
            try e.put(last);
        }
        /// Saves or restores in pairs of one kind.
        fn saves(e: *Self, save: bool) !void {
            const n = e.saved_size;
            if (n == 0) return;
            if (save) try e.put(.{ .op = .sub_imm, .d = sp, .a = sp, .imm = n });
            var k: usize = 0;
            while (k < e.saved.len) {
                const g = e.saved[k];
                const ty: Ty = if (g >= vec) .f64 else .i64;
                const off: i64 = @intCast(8 * k);
                if (k + 1 < e.saved.len and (e.saved[k + 1] >= vec) == (g >= vec) and
                    (!e.conf.adjacent or e.saved[k + 1] == g + 1))
                {
                    try e.put(.{ .op = if (save) .stp else .ldp, .ty = ty, .d = g, .c = e.saved[k + 1], .a = sp, .imm = off });
                    k += 2;
                } else {
                    try e.put(.{ .op = if (save) .str else .ldr, .ty = ty, .d = g, .a = sp, .imm = off });
                    k += 1;
                }
            }
            if (!save) try e.put(.{ .op = .add_imm, .d = sp, .a = sp, .imm = n });
        }

        fn three(e: *Self, op: as.Op, i: *const ir.Inst, d: u8) !void {
            try e.out(.{ .op = op, .ty = if (i.ty.isSse()) i.ty else w32(i.ty), .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b) });
        }
        /// Integer arithmetic with a register (shifted) or a constant.
        fn arith(e: *Self, op: as.Op, i: *const ir.Inst, d: u8) !void {
            if (op == .add and extension(i) != .none) return e.out(.{ .op = .add_ext, .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b), .shift = i.scale, .ext = extension(i) });
            try e.out(.{
                .op = op,
                .ty = w32(i.ty),
                .d = d,
                .a = try e.reg(i.a),
                .b = try e.reg(i.b),
                .shift = i.scale,
                .sh = if (i.from == Way.lsr) .lsr else if (i.from == Way.asr) .asr else .lsl,
            });
        }
        fn shiftImm(e: *Self, op: ir.Op, ty: Ty, d: u8, a: u8, n0: i64) !void {
            const bits: i64 = w32(ty).bits();
            const n = n0 & (bits - 1);
            if (op == .shl)
                try e.out(.{ .op = .ubfm, .ty = w32(ty), .d = d, .a = a, .imm = (bits - n) & (bits - 1), .shift = @intCast(bits - 1 - n) })
            else
                try e.out(.{ .op = if (op == .shr) .ubfm else .sbfm, .ty = w32(ty), .d = d, .a = a, .imm = n, .shift = @intCast(bits - 1) });
        }
        /// Again until nobody was in between.
        fn exclusive(e: *Self, i: *const ir.Inst, d: u8) !void {
            const a = try e.reg(i.a);
            const ty = i.ty;
            const relaxed: i64 = @intFromBool(!i.flags.ordered);
            if (e.conf.lse) {
                switch (i.op) {
                    .swap => try e.out(.{ .op = .swpal, .ty = ty, .d = d, .a = a, .c = try e.reg(i.c), .imm = relaxed }),
                    .fetchadd => try e.out(.{ .op = .ldaddal, .ty = ty, .d = d, .a = a, .c = try e.reg(i.c), .imm = relaxed }),
                    else => {
                        try e.copy(ty, d, try e.reg(i.c));
                        try e.out(.{ .op = .casal, .ty = ty, .d = d, .a = a, .c = try e.reg(i.b), .imm = relaxed });
                    },
                }
                return;
            }
            try e.out(.{ .op = .ldaxr, .ty = ty, .d = d, .a = a, .imm = relaxed });
            var new: u8 = undefined;
            var back: i64 = -2;
            switch (i.op) {
                .swap => new = try e.reg(i.c),
                .fetchadd => {
                    new = t1;
                    try e.out(.{ .op = .add, .ty = w32(ty), .d = t1, .a = d, .b = try e.reg(i.c) });
                    back = -3;
                },
                else => {
                    new = try e.reg(i.b);
                    var c = try e.reg(i.c);
                    back = -4;
                    if (ty.size() < 4) {
                        try e.out(.{ .op = .ubfm, .ty = .i32, .d = t1, .a = c, .shift = @intCast(ty.bits() - 1) });
                        c = t1;
                        back = -5;
                    }
                    try e.out(.{ .op = .cmp, .ty = w32(ty), .a = d, .b = c });
                    // Past the store and its branch.
                    try e.out(.{ .op = .bcond, .cc = .ne, .imm = 3 });
                },
            }
            try e.out(.{ .op = .stlxr, .ty = ty, .d = new, .a = a, .b = t0, .imm = relaxed });
            try e.out(.{ .op = .cbnz, .ty = .i32, .a = t0, .imm = back });
        }

        /// The branch behind `i` can test for zero by itself.
        fn fused(e: *Self, i: *const ir.Inst) bool {
            if (i.next == none or e.f.insts[i.next].op != .brcc) return false;
            const cc = e.f.insts[i.next].cc;
            const eq = cc == .eq or cc == .ne;
            if (i.op == .testf) {
                if (!eq) return false;
                return i.b == i.a or (i.b == none and e.small and @popCount(i.imm) == 1);
            }
            return i.op == .cmpf and i.b == none and i.imm == 0 and (eq or (e.small and (cc == .slt or cc == .sge)));
        }
        fn branch(e: *Self, t: *const ir.Inst, not: bool, to: B) !void {
            const cc = if (not) t.cc.invert() else t.cc;
            const i = &e.f.insts[t.prev];
            if (t.prev != none and e.fused(i)) {
                const a = try e.reg(i.a);
                const ty = w32(i.ty);
                if (cc == .slt or cc == .sge) return e.out(.{ .op = if (cc == .sge) .tbz else .tbnz, .a = a, .imm = ty.bits() - 1, .aux = to });
                if (i.op == .testf and i.b == none) return e.out(.{ .op = if (cc == .eq) .tbz else .tbnz, .a = a, .imm = @ctz(i.imm), .aux = to });
                return e.out(.{ .op = if (cc == .eq) .cbz else .cbnz, .ty = ty, .a = a, .aux = to });
            }
            try e.out(.{ .op = .bcond, .cc = as.cond(cc, t.from != .void), .aux = to });
        }

        fn inst(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            const ty = i.ty;
            switch (i.op) {
                .nop, .phi, .param, .callres, .slot, .br, .brcc, .table, .invoke, .unreach => {},
                .iconst => {
                    if (d == ra.no_reg) return;
                    if (!ty.isSse()) return e.movImm(d, ty, i.imm);
                    if (i.imm == 0) return e.out(.{ .op = .zero, .ty = ty, .d = d });
                    if (ty.isVec()) return error.Unsupported;
                    const bits: u64 = @bitCast(i.imm);
                    if (as.floatImm(if (ty == .f32) bits & 0xffff_ffff else bits, ty)) |k| return e.out(.{ .op = .fmov_imm, .ty = ty, .d = d, .imm = k });
                    const it = Ty.int(ty.size());
                    try e.movImm(t1, it, i.imm);
                    try e.out(.{ .op = .fmov_to, .ty = it, .d = d, .a = t1 });
                },
                .sym => try e.out(.{ .op = .sym, .d = d, .aux = i.aux, .imm = i.imm }),
                .add => if (ty.isVec()) try e.three(.vadd, i, d) else if (i.b == none) try e.addImm(ty, d, try e.reg(i.a), i.imm) else try e.arith(.add, i, d),
                .sub => if (ty.isVec()) try e.three(.vsub, i, d) else if (i.b == none) try e.addImm(ty, d, try e.reg(i.a), -i.imm) else try e.arith(.sub, i, d),
                .@"and", .@"or", .xor => {
                    if (ty.isVec()) return e.three(switch (i.op) {
                        .@"and" => .vand,
                        .@"or" => .vorr,
                        else => .veor,
                    }, i, d);
                    if (i.b != none) return e.arith(switch (i.op) {
                        .@"and" => .@"and",
                        .@"or" => .orr,
                        else => .eor,
                    }, i, d);
                    const a = try e.reg(i.a);
                    if (i.op == .xor and i.imm == -1) return e.out(.{ .op = .orn, .ty = w32(ty), .d = d, .a = zr, .b = a });
                    try e.out(.{ .op = switch (i.op) {
                        .@"and" => .and_imm,
                        .@"or" => .orr_imm,
                        else => .eor_imm,
                    }, .ty = w32(ty), .d = d, .a = a, .imm = i.imm });
                },
                .mul => {
                    if (ty.isVec()) return e.three(.vmul, i, d);
                    const a = try e.reg(i.a);
                    // 2^n + 1
                    if (i.b == none) return e.out(.{ .op = .add, .ty = w32(ty), .d = d, .a = a, .b = a, .shift = @intCast(@ctz(i.imm - 1)) });
                    try e.three(.madd, i, d);
                },
                .madd, .msub => try e.out(.{ .op = if (i.op == .madd) .madd else .msub, .ty = w32(ty), .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b), .c = try e.reg(i.c) }),
                .extr => if (i.imm < 0) try e.three(.rorv, i, d) else try e.out(.{ .op = .extr, .ty = ty, .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b), .imm = i.imm }),
                .shl, .shr, .sar => {
                    if (ty.isVec()) {
                        if (i.b != none) return error.Unsupported;
                        if (i.imm == 0) return e.copy(ty, d, try e.reg(i.a));
                        return e.out(.{ .op = switch (i.op) {
                            .shl => .vshl,
                            .shr => .vshr,
                            else => .vsar,
                        }, .ty = ty, .d = d, .a = try e.reg(i.a), .imm = i.imm });
                    }
                    if (i.b == none) return e.shiftImm(i.op, ty, d, try e.reg(i.a), i.imm);
                    try e.three(switch (i.op) {
                        .shl => .lslv,
                        .shr => .lsrv,
                        else => .asrv,
                    }, i, d);
                },
                .mulhu, .mulhs => {
                    const u = i.op == .mulhu;
                    if (ty == .i64) return e.three(if (u) .umulh else .smulh, i, d);
                    try e.three(if (u) .umull else .smull, i, d);
                    try e.shiftImm(.shr, .i64, d, d, 32);
                },
                .udiv, .sdiv => try e.three(if (i.op == .udiv) .udiv else .sdiv, i, d),
                .urem, .srem => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    try e.out(.{ .op = if (i.op == .urem) .udiv else .sdiv, .ty = w32(ty), .d = t0, .a = a, .b = b });
                    try e.out(.{ .op = .msub, .ty = w32(ty), .d = d, .a = t0, .b = b, .c = a });
                },
                .neg => {
                    if (ty.isVec()) return error.Unsupported;
                    try e.out(.{ .op = .sub, .ty = w32(ty), .d = d, .a = zr, .b = try e.reg(i.a) });
                },
                .not => {
                    if (ty.isVec()) return error.Unsupported;
                    try e.out(.{ .op = .orn, .ty = w32(ty), .d = d, .a = zr, .b = try e.reg(i.a) });
                },
                .bswap, .clz, .ctz => {
                    if (ty != .i32 and ty != .i64) return error.Unsupported;
                    const a = try e.reg(i.a);
                    if (i.op == .bswap) return e.out(.{ .op = .rev, .ty = ty, .d = d, .a = a });
                    if (i.op == .ctz) try e.out(.{ .op = .rbit, .ty = ty, .d = d, .a = a });
                    try e.out(.{ .op = .clz, .ty = ty, .d = d, .a = if (i.op == .ctz) d else a });
                },
                .popcnt => {
                    if (ty != .i32 and ty != .i64) return error.Unsupported;
                    try e.out(.{ .op = .fmov_to, .ty = ty, .d = v1, .a = try e.reg(i.a) });
                    try e.out(.{ .op = .cnt, .d = v1, .a = v1 });
                    try e.out(.{ .op = .addv, .d = v1, .a = v1 });
                    try e.out(.{ .op = .fmov_from, .ty = .i32, .d = d, .a = v1 });
                },
                .fadd => try e.three(.fadd, i, d),
                .fsub => try e.three(.fsub, i, d),
                .fmul => try e.three(.fmul, i, d),
                .fdiv => try e.three(.fdiv, i, d),
                .fmin, .fmax => {
                    // The second operand when either is not a number, as the IR says.
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (ty.isVec()) {
                        try e.out(.{ .op = .fcmgt, .ty = ty, .d = d, .a = if (i.op == .fmin) b else a, .b = if (i.op == .fmin) a else b });
                        return e.out(.{ .op = .bsl, .ty = ty, .d = d, .a = a, .b = b });
                    }
                    try e.out(.{ .op = .fcmp, .ty = ty, .a = a, .b = b });
                    try e.out(.{ .op = .fcsel, .ty = ty, .from = ty, .d = d, .a = a, .b = b, .cc = if (i.op == .fmin) .mi else .gt });
                },
                .smin => try e.three(.vsmin, i, d),
                .smax => try e.three(.vsmax, i, d),
                .umin => try e.three(.vumin, i, d),
                .umax => try e.three(.vumax, i, d),
                .mask => {
                    if (!ty.isFloat()) return e.three(switch (i.cc) {
                        .eq => .vcmeq,
                        .sgt => .vcmgt,
                        else => return error.Unsupported,
                    }, i, d);
                    if (i.cc == .eq) return e.three(.fcmeq, i, d);
                    if (i.cc != .ult and i.cc != .ule) return error.Unsupported;
                    // There is only "greater".
                    try e.out(.{ .op = if (i.cc == .ult) .fcmgt else .fcmge, .ty = ty, .d = d, .a = try e.reg(i.b), .b = try e.reg(i.a) });
                },
                .blend => {
                    const b = try e.reg(i.b);
                    const c = try e.reg(i.c);
                    if (b == d or c == d) return error.Unsupported;
                    try e.copy(ty, d, try e.reg(i.a));
                    try e.out(.{ .op = .bsl, .ty = ty, .d = d, .a = b, .b = c });
                },
                .machine => {
                    if (!vector.known(i.imm)) return error.Unsupported;
                    var x: [3]u8 = @splat(zr);
                    for ([_]V{ i.a, i.b, i.c }, &x) |o, *g| g.* = try e.reg(o);
                    if (vector.isTied(i.imm)) {
                        if (x[1] == d or (i.c != none and x[2] == d)) return error.Unsupported;
                        try e.copy(ty, d, x[0]);
                        x[0] = d;
                    }
                    try e.out(.{ .op = .machine, .ty = ty, .d = d, .a = x[0], .b = x[1], .c = x[2], .imm = i.imm, .shift = i.scale });
                },
                .bits => {
                    var a = try e.reg(i.a);
                    if (i.imm != 0) {
                        try e.out(.{ .op = .shrn4, .ty = .v8i16, .d = v0, .a = a });
                        return e.out(.{ .op = .umov, .ty = .v2i64, .d = d, .a = v0 });
                    }
                    // As bytes, each with a bit of its own, whose sums are the two bytes wanted.
                    var t = i.from;
                    while (t.elem().size() > 1) {
                        const e2: Ty = Ty.int(t.elem().size() / 2);
                        try e.out(.{ .op = .xtn, .ty = Ty.vec(Ty.int(t.elem().size()), 16), .d = v0, .a = a });
                        a = v0;
                        t = Ty.vec(e2, 16);
                    }
                    try e.movImm(d, .i64, @bitCast(@as(u64, 0x8040_2010_0804_0201)));
                    try e.out(.{ .op = .dup, .ty = .v2i64, .d = v1, .a = d });
                    try e.out(.{ .op = .vand, .ty = .v16i8, .d = v0, .a = a, .b = v1 });
                    for (0..3) |_| try e.out(.{ .op = .vaddp, .ty = .v16i8, .d = v0, .a = v0, .b = v0 });
                    try e.out(.{ .op = .umov, .ty = .v8i16, .d = d, .a = v0 });
                },
                .fma => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    const c = try e.reg(i.c);
                    if (!ty.isVec()) return e.out(.{ .op = .fmadd, .ty = ty, .d = d, .a = a, .b = b, .c = c, .imm = i.imm });
                    if (i.imm & 2 != 0) try e.out(.{ .op = .fneg, .ty = ty, .d = d, .a = c }) else try e.copy(ty, d, c);
                    try e.out(.{ .op = .fmla, .ty = ty, .d = d, .a = a, .b = b, .imm = i.imm & 1 });
                },
                .fneg, .fabs, .fsqrt, .fround => try e.out(.{ .op = switch (i.op) {
                    .fneg => .fneg,
                    .fabs => .fabs,
                    .fsqrt => .fsqrt,
                    else => .frint,
                }, .ty = ty, .d = d, .a = try e.reg(i.a), .imm = i.imm }),
                .cmpf => {
                    if (e.fused(i)) return;
                    if (i.b != none) return e.arith(.cmp, i, zr);
                    const y = @abs(i.imm);
                    const far = y >= 4096;
                    try e.out(.{ .op = if (i.imm < 0) .cmn_imm else .cmp_imm, .ty = w32(ty), .a = try e.reg(i.a), .imm = @intCast(if (far) y >> 12 else y), .shift = if (far) 12 else 0 });
                },
                .testf => {
                    if (e.fused(i)) return;
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.out(.{ .op = .tst_imm, .ty = w32(ty), .a = a, .imm = i.imm });
                    try e.out(.{ .op = .tst, .ty = w32(ty), .a = a, .b = try e.reg(i.b) });
                },
                .fcmpf => {
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.out(.{ .op = .fcmp_zero, .ty = ty, .a = a });
                    try e.out(.{ .op = .fcmp, .ty = ty, .a = a, .b = try e.reg(i.b) });
                },
                .setcc => try e.out(.{ .op = .csinc, .ty = .i32, .d = d, .a = zr, .b = zr, .cc = as.invert(as.cond(i.cc, i.from != .void)) }),
                .selcc => if (i.scale == 1) {
                    const a = try e.orZero(v, 1);
                    try e.out(.{ .op = .csinc, .ty = w32(ty), .d = d, .a = a, .b = a, .cc = as.invert(as.cond(i.cc, i.from != .void)) });
                } else try e.out(.{ .op = if (ty.isSse()) .fcsel else .csel, .ty = if (ty.isSse()) ty else w32(ty), .d = d, .a = try e.orZero(v, 1), .b = try e.orZero(v, 2), .cc = as.cond(i.cc, i.from != .void) }),
                .copy => try e.copy(ty, d, try e.reg(i.a)),
                .trunc => try e.copy(.i32, d, try e.reg(i.a)),
                .zext => {
                    const a = try e.reg(i.a);
                    if (i.from == .i32) {
                        if (a == d and emit.clearsTop(f, i.a)) return;
                        return e.out(.{ .op = .orr, .ty = .i32, .d = d, .a = zr, .b = a });
                    }
                    if (a == d and clean(f, i.a, 3)) return;
                    try e.out(.{ .op = .ubfm, .ty = .i32, .d = d, .a = a, .shift = @intCast(i.from.bits() - 1) });
                },
                .sext => try e.out(.{ .op = .sbfm, .ty = w32(ty), .d = d, .a = try e.reg(i.a), .shift = @intCast(i.from.bits() - 1) }),
                .bitcast => {
                    const a = try e.reg(i.a);
                    if (ty.isSse() == i.from.isSse()) return e.copy(ty, d, a);
                    // The lower bytes, where one of them is a whole vector.
                    const n = @min(ty.size(), i.from.size());
                    if (n != 4 and n != 8) return error.Unsupported;
                    try e.out(.{ .op = if (ty.isSse()) .fmov_to else .fmov_from, .ty = Ty.int(n), .d = d, .a = a });
                },
                .sitofp => {
                    if (i.from != .i32 and i.from != .i64) return error.Unsupported;
                    try e.out(.{ .op = .scvtf, .ty = ty, .from = i.from, .d = d, .a = try e.reg(i.a) });
                },
                .fptosi => try e.out(.{ .op = .fcvtzs, .ty = w32(ty), .from = i.from, .d = d, .a = try e.reg(i.a) }),
                .fpext, .fptrunc => {
                    const a = try e.reg(i.a);
                    if (i.from == .i16) {
                        try e.out(.{ .op = .fmov_to, .ty = .i32, .d = d, .a = a });
                        return e.out(.{ .op = .fcvt, .ty = ty, .from = .i16, .d = d, .a = d });
                    }
                    if (ty != .i16) return e.out(.{ .op = .fcvt, .ty = ty, .from = i.from, .d = d, .a = a });
                    const t: u8 = if (a >= v0) a else v1;
                    try e.out(.{ .op = .fcvt, .ty = .i16, .from = i.from, .d = t, .a = a });
                    try e.out(.{ .op = .fmov_from, .ty = .i32, .d = d, .a = t });
                },
                .splat => {
                    const a = try e.reg(i.a);
                    try e.out(.{ .op = if (a < vec) .dup else .dup_lane, .ty = ty, .d = d, .a = a });
                },
                .lengthen => {
                    var a = try e.reg(i.a);
                    var n = i.from.size() * 2;
                    while (n <= ty.elem().size()) : (n *= 2) {
                        try e.out(.{ .op = if (i.imm != 0) .vsshll else .vushll, .ty = Ty.vec(Ty.int(n), 16), .d = d, .a = a });
                        a = d;
                    }
                },
                .extract => {
                    const a = try e.reg(i.a);
                    if (d < vec) return e.out(.{ .op = .umov, .ty = i.from, .d = d, .a = a, .imm = i.imm });
                    if (i.imm == 0) return e.copy(ty, d, a);
                    try e.out(.{ .op = .lane, .ty = i.from, .d = d, .a = a, .imm = i.imm });
                },
                .load => {
                    if (i.flags.ordered) {
                        try e.out(.{ .op = .ldar, .ty = ty, .d = if (ty.isSse()) return error.Unsupported else d, .a = try e.reg(i.a) });
                        return;
                    }
                    const from = if (i.from == .void) ty else i.from;
                    const signed = i.from != .void and i.flags.nsw;
                    try e.memory(.{ .op = if (signed) .ldrs else .ldr, .ty = from, .from = w32(ty), .d = d }, i);
                },
                .store => {
                    const x = if (Target.isDirect(f, v, 2)) (if (f.insts[i.c].op == .slot) return error.Unsupported else zr) else try e.reg(i.c);
                    if (i.flags.ordered) {
                        if (ty.isSse()) return error.Unsupported;
                        return e.out(.{ .op = .stlr, .ty = ty, .d = x, .a = try e.reg(i.a) });
                    }
                    try e.memory(.{ .op = .str, .ty = ty, .d = x }, i);
                },
                .lea => {
                    const s = &f.insts[i.a];
                    if (s.op == .slot) {
                        if (i.b != none) return error.Unsupported;
                        const at = e.slotMem(s.aux, s.imm + i.imm);
                        return e.addImm(.i64, d, at.base, at.disp);
                    }
                    var a = try e.reg(i.a);
                    if (i.b != none) {
                        try e.out(.{ .op = if (extension(i) == .none) .add else .add_ext, .ty = w32(ty), .d = d, .a = a, .b = try e.reg(i.b), .shift = i.scale, .ext = extension(i) });
                        if (i.imm == 0) return;
                        a = d;
                    }
                    try e.addImm(ty, d, a, i.imm);
                },
                .reload => try e.one(.{ .d = .{ .reg = d }, .s = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .ty = emit.spillTy(ty) }),
                .spill => try e.one(.{ .d = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .s = .{ .reg = try e.reg(i.a) }, .ty = emit.spillTy(ty) }),
                .call => {
                    const c = f.call(v);
                    const ar = f.args(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const loc: ir.Loc = @bitCast(ar[k + 1]);
                        const at = f.insts[ar[k]].ty;
                        const to: Place = if (loc.kind == .stack) .{ .mem = .{ .base = sp, .disp = @intCast(loc.n) } } else .{ .reg = ra.regOf(Target, ar[k + 1]) };
                        try e.move(to, ar[k], if (loc.kind == .stack) at else emit.spillTy(at));
                    }
                    if (i.a != none) try e.move(.{ .reg = lr }, i.a, .i64);
                    try e.flush();
                    if (i.a != none) try e.out(.{ .op = .blr, .a = lr }) else try e.out(.{ .op = .bl, .aux = i.aux });
                    if (e.conf.landing and e.conf.twice) try e.out(.{ .op = .hint, .imm = as.Hint.bti_j });
                    if (e.place(v)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.ret[0]) }, emit.spillTy(ty));
                    var q = i.next;
                    while (q != none and f.insts[q].op == .callres) : (q = f.insts[q].next) {
                        if (e.place(q)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.place(1 + @as(usize, @intCast(f.insts[q].imm)))) }, emit.spillTy(f.insts[q].ty));
                    }
                    try e.flush();
                },
                .swap, .fetchadd, .cas => try e.exclusive(i, d),
                .fence => if (i.imm != 0) try e.out(.{ .op = .dmb, .imm = i.imm }),
                .frame => switch (i.imm) {
                    0 => try e.out(.{ .op = .ldr, .d = d, .a = fp, .imm = 8 }),
                    1 => try e.copy(.i64, d, fp),
                    2 => try e.out(.{ .op = .add_imm, .d = d, .a = fp, .imm = 16 }),
                    else => return error.Unsupported,
                },
                .ret => {
                    const ar = f.rets(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const loc: ir.Loc = @bitCast(ar[k + 1]);
                        const at = f.insts[ar[k]].ty;
                        if (loc.kind == .stack) {
                            // Of a tail call: where this function's own arguments came.
                            if (e.conf.varargs) return error.Unsupported;
                            try e.move(.{ .mem = .{ .base = fp, .disp = 16 + @as(i32, @intCast(loc.n)) } }, ar[k], at);
                        } else try e.move(.{ .reg = ra.regOf(Target, ar[k + 1]) }, ar[k], emit.spillTy(at));
                    }
                    try e.flush();
                    // The target came in the link register, which gets its old value back now.
                    if (i.imm == 2) try e.copy(.i64, t0, lr);
                    try e.rest();
                    try e.leave(if (i.imm == 1) .{ .op = .tail, .aux = i.info } else if (i.imm == 2) .{ .op = .br, .a = t0 } else .{ .op = .ret });
                },
                .trap => try e.out(.{ .op = .brk, .imm = 0xf000 }),
                else => return error.Unsupported,
            }
        }
    };
}

pub fn run(f: *Func, s: *Scratch, conf: Config, r: *const ra.Result, sink: anytype) !void {
    const placed = try placement.order(f, s);
    variables.locate(Target, f, s, r, placed);
    const mark = s.pos;
    defer s.pos = mark;
    const lay = try emit.layout(f, r);
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    // An odd one out goes last of its kind, so that pairs stay pairs.
    for (0..32) |g| if (((r.used_gp & conf.saved_gp) >> @intCast(g)) & 1 != 0) {
        buf[n] = @intCast(g);
        n += 1;
    };
    for (0..32) |g| if (((r.used_sse & conf.saved_sse) >> @intCast(g)) & 1 != 0) {
        buf[n] = @intCast(vec + g);
        n += 1;
    };
    if (conf.dynamic and lay.need > 16) return error.Unsupported;
    // `enter` has a loop then: in there only x29 can tell unwinders where the frame is.
    const probes = conf.probe and lay.size >= 2 * 4096;
    var record = conf.frame or conf.varargs or conf.dynamic or lay.has_call or lay.need > 16 or probes;
    var count: usize = 0;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            count += if (i.op == .call or i.op == .ret) 24 else if (i.op == .table) 2 * f.entries(v).len + 8 else if (i.op == .bits) 12 else 1;
            if (i.op == .frame or (i.op == .param and @as(ir.Loc, @bitCast(i.aux)).kind == .stack)) record = true;
            if (i.op == .ret and i.imm != 0) {
                // An indirect target passes through the link register.
                if (i.imm == 2) record = true;
                const ar = f.rets(v);
                var j: usize = 0;
                while (j < ar.len) : (j += 2) if (@as(ir.Loc, @bitCast(ar[j + 1])).kind == .stack) {
                    record = true;
                };
            }
            if (i.op == .frame and i.imm == 2 and !conf.varargs) return error.Unsupported;
        }
    }
    var e: E(@TypeOf(sink)) = .{
        .f = f,
        .r = r,
        .conf = conf,
        .sink = sink,
        .moves = try s.take(emit.Move, lay.max_moves),
        .size = std.mem.alignForward(u32, lay.size, @max(16, lay.need)),
        .saved = buf[0..n],
        .saved_size = std.mem.alignForward(u32, @intCast(8 * n), 16),
        .record = record,
        .realign = if (lay.need > 16) lay.need else 0,
        .small = count < 1500,
    };
    if (e.size >= 1 << 24) return error.Unsupported;
    const fwd = try emit.forward(f, s, &e);
    f.slots_at = if (conf.dynamic) .{ .reg = fp, .off = -@as(i64, e.size) - e.saved_size } else .{ .reg = sp };
    f.frame_at = if (record) .{ .reg = fp } else .{};
    f.built = .{ .size = @as(u32, if (record) 16 else 0) + @as(u32, if (conf.varargs) 64 else 0) + e.saved_size + e.size, .saved = 8 * @as(u32, @intCast(n)) };
    const pads: []const bool = if (conf.landing) try emit.landingPads(f, s) else &.{};
    try e.enter();
    for (placed, 0..) |b, k| {
        if (fwd[b] != b) continue;
        try e.rest();
        try sink.label(b);
        if (conf.landing and pads[b]) try e.out(.{ .op = .hint, .imm = as.Hint.bti_j });
        if (b == 0) {
            var v = f.blocks[0].first;
            while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
                var p = e.place(v) orelse continue;
                const ty = f.insts[v].ty;
                const loc: ir.Loc = @bitCast(f.insts[v].aux);
                if (loc.kind == .stack) {
                    if (p == .mem) p.mem.disp += emit.inSpill(f, ty);
                    const args: i32 = if (conf.varargs) 64 else 0;
                    try e.push(p, .{ .mem = .{ .base = fp, .disp = 16 + args + @as(i32, @intCast(loc.n)) } }, ty);
                } else try e.push(p, .{ .reg = ra.regOf(Target, f.insts[v].aux) }, emit.spillTy(ty));
            }
            try e.flush();
        }
        const guarded = f.guarded(b);
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const loc = f.placeOf(f.insts[v].loc);
            if (loc != 0) e.loc = loc;
            try e.cursor.begin(&e, v);
            if (v == guarded) try emit.guardBegin(sink);
            try e.inst(v);
            if (v == guarded) try emit.guardEnd(sink, f.insts[f.term(b)].aux, f.blocks[b].succ[1]);
        }
        const t = &f.insts[f.term(b)];
        if (t.op == .table) {
            const to = f.succs(b);
            for (to) |q| {
                const p = f.blocks[q].first;
                if (p != none and f.insts[p].op == .phi) return error.Unsupported;
            }
            const list = f.entries(f.term(b));
            if (t.ty != .i64 or list.len > 4095) return error.Unsupported;
            const a = try e.reg(t.a);
            // The entries are jumps themselves: no data among the code, and nothing to load.
            try e.out(.{ .op = .cmp_imm, .ty = .i64, .a = a, .imm = @intCast(list.len) });
            try e.out(.{ .op = .bcond, .cc = as.cond(.uge, false), .aux = fwd[to[0]] });
            try e.out(.{ .op = .adr, .d = t0, .imm = 12 });
            try e.out(.{ .op = .add, .ty = .i64, .d = t0, .a = t0, .b = a, .shift = if (conf.landing) 3 else 2 });
            try e.out(.{ .op = .br, .a = t0 });
            for (list) |x| {
                if (conf.landing) try e.out(.{ .op = .hint, .imm = as.Hint.bti_j });
                try e.out(.{ .op = .b, .aux = fwd[to[x]] });
            }
            continue;
        }
        if (t.op == .invoke) {
            const p = f.blocks[f.blocks[b].succ[1]].first;
            if (guarded == none or (p != none and f.insts[p].op == .phi)) return error.Unsupported;
        } else if (t.op != .br and t.op != .brcc) continue;
        var next: B = none;
        for (placed[k + 1 ..]) |q| if (fwd[q] == q) {
            next = q;
            break;
        };
        const s0 = fwd[f.blocks[b].succ[0]];
        if (t.op == .br or t.op == .invoke) {
            try e.edge(b, f.blocks[b].succ[0]);
            try e.flush();
            if (s0 != next) try e.out(.{ .op = .b, .aux = s0 });
            continue;
        }
        const s1 = fwd[f.blocks[b].succ[1]];
        for (f.blocks[b].succ) |q| {
            const p = f.blocks[q].first;
            if (p != none and f.insts[p].op == .phi) return error.Unsupported; // no place for its move
        }
        if (s0 == next) {
            try e.branch(t, true, s1);
        } else {
            try e.branch(t, false, s0);
            if (s1 != next) try e.out(.{ .op = .b, .aux = s1 });
        }
    }
    try e.rest();
    try e.cursor.finish(&e);
}

/// A sink that makes machine words. Symbols are left to the caller: `sym` takes `sym_words`
/// words, a `bl` one, and `refs` says where they are.
pub const Words = struct {
    w: []u32,
    n: u32 = 0,
    labels: []u32, // per block, `none` at first
    jumps: []Jump,
    nj: usize = 0,
    refs: []Ref,
    nr: usize = 0,
    sym_words: u32,
    /// By symbol, where that differs.
    each: []const u8 = &.{},
    /// By symbol, of a call that is not one instruction.
    each_call: []const u8 = &.{},
    /// Where the source position changes; room for one per word is enough. Empty: not wanted.
    lines: []Line = &.{},
    nl: usize = 0,
    /// The points of `Func.vars`, whose number is known only when they come; for more than there is
    /// room for `np` goes on counting.
    points: []Point = &.{},
    np: usize = 0,

    /// In front of the word `at`; `less`: one byte before.
    pub const Point = struct { at: u32, less: bool };
    pub const Line = struct { at: u32, loc: u32 };
    /// `far`: the opposite condition jumps over a `b`, which reaches 128 MB. `before`: how many far ones
    /// are in front of this one, each a word more.
    pub const Jump = struct { at: u32, m: M, far: bool = false, before: u32 = 0 };
    pub const Ref = struct { at: u32, m: M };

    fn word(p: *Words, x: u32) Error!void {
        if (p.n == p.w.len) return error.NoSpace;
        p.w[p.n] = x;
        p.n += 1;
    }
    pub fn label(p: *Words, b: B) Error!void {
        p.labels[b] = p.n;
    }
    pub fn point(p: *Words, n: u32, less: bool) Error!void {
        if (n < p.points.len) p.points[n] = .{ .at = p.n, .less = less };
        p.np = n + 1;
    }
    fn line(p: *Words, loc: u32) Error!void {
        if (p.lines.len == 0 or loc == 0) return;
        if (p.nl > 0) {
            const last = &p.lines[p.nl - 1];
            if (last.loc == loc) return;
            if (last.at == p.n) {
                last.loc = loc;
                return;
            }
        }
        if (p.nl == p.lines.len) return error.NoSpace;
        p.lines[p.nl] = .{ .at = p.n, .loc = loc };
        p.nl += 1;
    }
    pub fn inst(p: *Words, m: M) Error!void {
        try p.line(m.loc);
        switch (m.op) {
            .b, .bcond, .cbz, .cbnz, .tbz, .tbnz => if (m.aux != none) {
                if (p.nj == p.jumps.len) return error.NoSpace;
                p.jumps[p.nj] = .{ .at = p.n, .m = m };
                p.nj += 1;
                return p.word(0);
            },
            .bl, .tail, .sym => {
                if (p.nr == p.refs.len) return error.NoSpace;
                p.refs[p.nr] = .{ .at = p.n, .m = m };
                p.nr += 1;
                const call: u8 = if (m.op == .bl and m.aux < p.each_call.len) p.each_call[m.aux] else 1;
                for (0..if (m.op != .sym) call else if (m.aux < p.each.len) p.each[m.aux] else p.sym_words) |_| try p.word(0xd503201f);
                return;
            },
            else => {},
        }
        try p.word(try as.encode(m, m.imm));
    }
    pub fn finish(p: *Words) Error!void {
        const jumps = p.jumps[0..p.nj];
        // A longer jump may put others out of reach.
        var far: u32 = 0;
        while (true) {
            var more: u32 = 0;
            for (jumps) |*j| {
                if (j.far or j.m.op == .b) continue;
                const to = p.labels[j.m.aux];
                const away = @as(i64, to) + p.farBefore(to) - j.at - j.before;
                // The offsets are signed: 14 bits after a test of one bit, 19 after the others.
                const reach: i64 = if (j.m.op == .tbz or j.m.op == .tbnz) 1 << 13 else 1 << 18;
                if (away >= -reach and away < reach) continue;
                j.far = true;
                more += 1;
            }
            if (more == 0) break;
            far = 0;
            for (jumps) |*j| {
                j.before = far;
                far += @intFromBool(j.far);
            }
        }
        if (far != 0) {
            if (p.w.len - p.n < far) return error.NoSpace;
            for (p.refs[0..p.nr]) |*x| x.at += p.farBefore(x.at);
            for (p.lines[0..p.nl]) |*x| x.at += p.farBefore(x.at);
            for (p.points[0..@min(p.np, p.points.len)]) |*x| x.at += p.farBefore(x.at);
            for (p.labels) |*x| if (x.* != none) {
                x.* += p.farBefore(x.*);
            };
            var end = p.n;
            var k = jumps.len;
            while (k > 0) {
                k -= 1;
                const j = &jumps[k];
                if (!j.far) continue;
                // The words behind it.
                const from = j.at + 1;
                @memmove(p.w[from + j.before + 1 ..][0 .. end - from], p.w[from..end]);
                end = from;
            }
            p.n += far;
        }
        for (jumps) |*j| {
            j.at += j.before;
            const to = @as(i64, p.labels[j.m.aux]) - j.at;
            if (!j.far) {
                p.w[j.at] = try as.encode(j.m, to);
                continue;
            }
            var m = j.m;
            m.op = switch (m.op) {
                .cbz => .cbnz,
                .cbnz => .cbz,
                .tbz => .tbnz,
                .tbnz => .tbz,
                else => m.op,
            };
            if (m.op == .bcond) m.cc = as.invert(m.cc);
            p.w[j.at] = try as.encode(m, 2);
            p.w[j.at + 1] = try as.encode(.{ .op = .b, .aux = m.aux }, to - 1);
        }
    }
    /// The words that the far jumps in front of the word `at` add.
    fn farBefore(p: *const Words, at: u32) u32 {
        var low: usize = 0;
        var high = p.nj;
        while (low < high) {
            const mid = (low + high) / 2;
            if (p.jumps[mid].at < at) low = mid + 1 else high = mid;
        }
        if (low == 0) return 0;
        return p.jumps[low - 1].before + @intFromBool(p.jumps[low - 1].far);
    }
};
