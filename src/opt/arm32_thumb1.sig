//! ARM's smallest processors, which know Thumb but not Thumb-2: ARMv6-M (Cortex-M0, M0+ and M1)
//! and ARMv8-M baseline (Cortex-M23). arm32.sig has the steps before the selection.
//!
//! Nearly all instructions have 16 bits. They know r0 to r7 alone, arithmetic changes the flags,
//! its result is mostly the first operand's register, and constants have 8 bits. So values live
//! in r0 to r7 only; where the output needs a register more, it keeps one of these in r12 or lr
//! for that moment (`borrow`). Large constants and addresses stand behind the code, within 1020
//! bytes, and jumps are written again and again until each is as long as it has to be (`Words`).
//!
//! There are no floats, no divisions (ARMv8-M has them), no products of 64 bits, and no atomic
//! operations but loads and stores (again, ARMv8-M has them): those are sequences or functions
//! of the library.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const loops = @import("loops.sig");
const sel = @import("select.sig");
const ra = @import("regalloc.sig");
const emit = @import("emit.sig");
const arm32 = @import("arm32.sig");
const as = @import("arm32_asm.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Ty = ir.Ty;
const Loc = ir.Loc;
const V = ir.V;
const B = ir.B;
const M = as.M;
const none = ir.none;
const Place = emit.Place;
const Conf = arm32.Config;
const Known = arm32.Known;
const Words = arm32.Words;
const turn = arm32.turn;
const clean = arm32.clean;
const wide = arm32.wide;

const sp = as.sp;
const lr = as.lr;
const pc = as.pc;
/// Where a low register waits while something else is in it; no value lives there.
const t0 = 12;
/// A second one. The return address is there, so a function that uses it saves that first.
const t1 = lr;
/// No register: a slot, for copies in a circle.
const circle = 63;
/// The frame pointer.
const fp = 7;

/// From the selection on. `sink` has label(block) and inst(M), and with `settled`, `restart` and
/// `losesLr` decides how often it wants to be told everything.
pub fn generate(f: *Func, s: *Scratch, conf: Conf, sink: anytype) !void {
    try select(f, s, conf);
    const r = try ra.For(Target).run(f, s, conf);
    try run(f, s, conf, &r, sink);
}

/// What the allocator asks.
pub const Target = struct {
    pub const Config = Conf;
    pub const regs = 64;
    pub const vec = as.vec;
    pub const fixed = [_]u8{ t0, t1, sp, pc };

    pub fn allowed(g: u32, ty: Ty) bool {
        return g < 8 and !ty.isSse();
    }
    pub fn costly(_: usize) bool {
        return false;
    }
    /// Operands read after the result's register, or those a call destroys, have been written.
    pub fn isLate(f: *const Func, v: V, k: u32, _: Conf) bool {
        return switch (f.insts[v].op) {
            .swap, .fetchadd, .cas => true,
            // The result begins as a copy of the first operand.
            .shl, .shr, .sar, .sbb => k == 1,
            .call => k == 0,
            // The target of a jump to another function, whose arguments are in place by then.
            .ret => f.insts[v].imm == 2 and k + 1 == f.rets(v).len / 2,
            else => false,
        };
    }
    /// This operand is a constant or a stack address, not a register.
    pub fn isDirect(f: *const Func, v: V, k: u32) bool {
        return arm32.Target.isDirect(f, v, k);
    }
    pub fn constraints(r: *ra.Ra, conf: Conf) Error!void {
        const f = r.f;
        if (arm32.record(f, conf)) @memset(r.busy[fp], ~@as(u64, 0));
        for (f.rpo[0..f.nr]) |b| {
            const w = ra.freq(f, b);
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                switch (i.op) {
                    .copy, .trunc, .zext, .bitcast => tie(r, v, i.a, w),
                    .shl, .shr, .sar => if (i.b != none) tie(r, v, i.a, w),
                    .sbb => tie(r, v, i.a, w),
                    .mul, .@"and", .@"or", .xor, .adc => {
                        tie(r, v, i.a, w);
                        if (i.b != none) tie(r, v, i.b, w);
                    },
                    .add, .sub, .addf, .subf => if (i.b == none and (i.imm > 7 or i.imm < -7)) tie(r, v, i.a, w),
                    .selcc => {
                        tie(r, v, i.b, w);
                        tie(r, v, i.c, w);
                    },
                    .ret => if (i.imm == 2) for (0..4) |g| r.hold(@intCast(g), .{ .start = r.pos[v] + ra.late, .end = r.pos[v] + ra.late, .next = 0 }),
                    .memcpy, .memmove, .memset => return error.Unsupported,
                    else => {},
                }
            }
        }
    }
    fn tie(r: *ra.Ra, v: V, x: V, w: f32) void {
        r.addTie(v, x, 0, w);
        r.addTie(x, v, 0, w);
    }
};

// Selection.

fn select(f: *Func, s: *Scratch, conf: Conf) Error!void {
    const mark = s.pos;
    defer s.pos = mark;
    try sel.prepare(f);
    try expand(f, conf);
    try legal(f);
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
    try arm32.tidy(f, uses);
}

/// Writes 32-bit instructions in front of another one.
const Before = struct {
    f: *Func,
    at: V,

    fn by(w: Before, op: ir.Op, x: V, k: i64) Error!V {
        return w.f.before(w.at, .{ .op = op, .ty = .i32, .a = x, .imm = ir.signExtend(k, 32) });
    }
    fn two(w: Before, op: ir.Op, x: V, y: V) Error!V {
        return w.f.before(w.at, .{ .op = op, .ty = .i32, .a = x, .b = y });
    }
    /// The number of bits that are 1, in the uppermost byte.
    fn ones(w: Before, x0: V) Error!V {
        // Sums of 1, 2, 4 and 8 bits next to each other, then all four bytes.
        var x = try w.two(.sub, x0, try w.by(.@"and", try w.by(.shr, x0, 1), 0x5555_5555));
        x = try w.two(.add, try w.by(.@"and", x, 0x3333_3333), try w.by(.@"and", try w.by(.shr, x, 2), 0x3333_3333));
        x = try w.by(.@"and", try w.two(.add, x, try w.by(.shr, x, 4)), 0x0f0f_0f0f);
        return w.by(.mul, x, 0x0101_0101);
    }
    /// The upper half of the product, from products of 16 bits.
    fn upperHalf(w: Before, a: V, b: V) Error!V {
        const al = try w.by(.@"and", a, 0xffff);
        const ah = try w.by(.shr, a, 16);
        const bl = try w.by(.@"and", b, 0xffff);
        const bh = try w.by(.shr, b, 16);
        // Neither of these sums is 2^32 or more.
        const m = try w.two(.add, try w.two(.mul, ah, bl), try w.by(.shr, try w.two(.mul, al, bl), 16));
        const n = try w.two(.add, try w.two(.mul, al, bh), try w.by(.@"and", m, 0xffff));
        const hi = try w.two(.add, try w.two(.mul, ah, bh), try w.by(.shr, m, 16));
        return w.two(.add, hi, try w.by(.shr, n, 16));
    }
};

/// Operations these processors need several instructions or the library for.
fn expand(f: *Func, conf: Conf) Error!void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = f.insts[v];
            const w: Before = .{ .f = f, .at = v };
            switch (i.op) {
                .popcnt, .clz, .ctz => {
                    if (i.ty != .i32) return error.Unsupported;
                    var x = i.a;
                    if (i.op == .clz) {
                        // Ones from the highest one down; those above are what counts.
                        for ([_]i64{ 1, 2, 4, 8, 16 }) |k| x = try w.two(.@"or", x, try w.by(.shr, x, k));
                        x = try w.by(.xor, x, -1);
                    } else if (i.op == .ctz) {
                        // Ones where the zeros at the end are.
                        const less = try w.by(.add, x, -1);
                        x = try w.two(.@"and", less, try w.by(.xor, x, -1));
                    }
                    x = try w.ones(x);
                    turn(f, v, .{ .op = .shr, .ty = .i32, .a = x, .imm = 24 });
                },
                .mulhu, .mulhs => {
                    if (i.ty != .i32) return error.Unsupported;
                    const y = if (i.b != none) i.b else try f.iconst(v, .i32, i.imm);
                    const hi = try w.upperHalf(i.a, y);
                    if (i.op == .mulhu) {
                        turn(f, v, .{ .op = .copy, .ty = .i32, .a = hi });
                    } else {
                        // A negative number counted as 2^32 more.
                        const x = try w.two(.sub, hi, try w.two(.@"and", try w.by(.sar, i.a, 31), y));
                        const z = try w.two(.@"and", try w.by(.sar, y, 31), i.a);
                        turn(f, v, .{ .op = .sub, .ty = .i32, .a = x, .b = z });
                    }
                },
                .udiv, .sdiv, .urem, .srem => if (!conf.hdiv) {
                    try arm32.divided(f, v, conf);
                } else if (i.op == .urem or i.op == .srem) {
                    if (i.ty != .i32) return error.Unsupported;
                    const y = if (i.b != none) i.b else try f.iconst(v, .i32, i.imm);
                    const q = try w.two(if (i.op == .urem) .udiv else .sdiv, i.a, y);
                    turn(f, v, .{ .op = .sub, .ty = .i32, .a = i.a, .b = try w.two(.mul, q, y) });
                },
                .swap, .fetchadd, .cas => if (!conf.base8) {
                    try arm32.synchronized(f, v, conf);
                } else if (i.op == .cas and i.ty != .i32) {
                    // What is compared with a whole register.
                    f.insts[v].c = try f.before(v, .{ .op = .zext, .ty = .i32, .from = i.ty, .a = i.c });
                },
                .bswap => if (i.ty != .i32) return error.Unsupported,
                else => {},
            }
            const ty = f.typeOf(v);
            if (ty == .i64 or ty.isSse()) return error.Unsupported;
        }
    }
}

/// A comparison's constant.
fn flagFits(x: i64) bool {
    return x >= 0 and x < 256;
}
/// An addition's; the subtraction does the negative ones.
fn addFits(x: i64) bool {
    return x > -256 and x < 256;
}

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
                    const x = f.insts[v];
                    const slot = f.insts[x.a].op == .slot;
                    if (x.b == none) {
                        if (!slot) try plus(f, v, x.a, x.imm, &known);
                        continue;
                    }
                    const base = if (slot) try known.get(f, v, .{ .op = .lea, .ty = .i32, .a = x.a }) else x.a;
                    const by = if (x.scale == 0) x.b else try known.get(f, v, .{ .op = .shl, .ty = .i32, .a = x.b, .imm = x.scale });
                    if (x.imm == 0) {
                        turn(f, v, .{ .op = .add, .ty = .i32, .a = base, .b = by });
                    } else try plus(f, v, try known.get(f, v, .{ .op = .add, .ty = .i32, .a = base, .b = by }), x.imm, &known);
                },
                .add, .sub => if (imm and !addFits(i.imm)) {
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .icmp => if (imm) {
                    if (i.ty.size() < 4) i.imm = if (i.cc.isSigned()) ir.signExtend(i.imm, i.ty.bits()) else ir.zeroExtend(i.imm, i.ty.bits());
                    if (flagFits(i.imm)) continue;
                    // In 32 bits: a narrow comparison's operands are widened too, and this is one already.
                    const c = try known.con(f, v, .i32, i.imm);
                    f.insts[v].b = c;
                },
                .adc, .sbb, .icmpc => if (i.b == none) {
                    const c = try known.con(f, v, .i32, i.imm);
                    f.insts[v].b = c;
                },
                .@"and", .@"or", .xor => if (imm) {
                    if (i.op == .xor and i.imm == -1) continue;
                    const x = ir.zeroExtend(i.imm, i.ty.bits());
                    if (i.op == .@"and") {
                        if (x == 0xff or x == 0xffff) continue; // uxtb, uxth
                        if (i.ty == .i32 and x > 0xff and x < 0xffff_ffff and std.math.isPowerOfTwo(x + 1)) {
                            // The bits above fall out at the top.
                            const up: i64 = @clz(@as(u32, @intCast(x)));
                            const y = try known.get(f, v, .{ .op = .shl, .ty = .i32, .a = i.a, .imm = up });
                            turn(f, v, .{ .op = .shr, .ty = .i32, .a = y, .imm = up });
                            continue;
                        }
                    }
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .mul, .udiv, .sdiv => if (imm) {
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                else => {},
            }
        }
    }
}
/// `v` becomes a + x.
fn plus(f: *Func, v: V, a: V, x: i64, known: *Known) Error!void {
    if (x == 0) return turn(f, v, .{ .op = .copy, .ty = .i32, .a = a });
    if (addFits(x)) return turn(f, v, .{ .op = .add, .ty = .i32, .a = a, .imm = x });
    const c = try known.con(f, v, .i32, x);
    turn(f, v, .{ .op = .add, .ty = .i32, .a = a, .b = c });
}
fn address(f: *Func, v: V, known: *Known) Error!void {
    const ty = f.insts[v].ty;
    if (f.insts[v].from != .void) return error.Unsupported; // made only by `lower`
    if (ty.size() > 4) return error.Unsupported;
    if (f.insts[v].b != none) {
        const i = f.insts[v];
        const slot = f.insts[i.a].op == .slot;
        const base = if (slot) try known.get(f, v, .{ .op = .lea, .ty = .i32, .a = i.a }) else i.a;
        const by = if (i.scale == 0) i.b else try known.get(f, v, .{ .op = .shl, .ty = .i32, .a = i.b, .imm = i.scale });
        const j = &f.insts[v];
        j.scale = 0;
        if (i.imm == 0) {
            j.a = base;
            j.b = by;
            return;
        }
        const sum = try known.get(f, v, .{ .op = .add, .ty = .i32, .a = base, .b = by });
        f.insts[v].a = sum;
        f.insts[v].b = none;
    }
    const i = f.insts[v];
    if (f.insts[i.a].op == .slot) {
        // Words alone can be reached from the stack pointer.
        if (ty.size() == 4) return;
        const a = try known.get(f, v, .{ .op = .lea, .ty = .i32, .a = i.a });
        f.insts[v].a = a;
    }
    if (as.shortFits(i.imm, ty)) return;
    // The far part once for what lies near it.
    const n: i64 = ty.size();
    const hi = i.imm & ~(32 * n - 1);
    if (as.shortFits(i.imm - hi, ty)) {
        const from = f.insts[v].a;
        const a = if (addFits(hi))
            try known.get(f, v, .{ .op = .add, .ty = .i32, .a = from, .imm = hi })
        else
            try known.get(f, v, .{ .op = .add, .ty = .i32, .a = from, .b = try known.con(f, v, .i32, hi) });
        f.insts[v].a = a;
        f.insts[v].imm = i.imm - hi;
        return;
    }
    const c = try known.con(f, v, .i32, i.imm);
    f.insts[v].b = c;
    f.insts[v].scale = 0;
    f.insts[v].imm = 0;
}

/// Sets the carry as addition does (`borrow` false), or as subtraction does: set when nothing
/// is borrowed. In front of `at`, which uses operand `c` no longer.
fn carry(f: *Func, at: V, c: V, borrow: bool, uses: []u32) Error!void {
    const d = f.insts[c];
    if (d.op == .icmp and d.cc == .ult and d.ty == .i32) {
        if (borrow and (d.b != none or flagFits(d.imm))) {
            sel.release(f, c, uses);
            // The lower half's own subtraction, when it is right here.
            var u = f.insts[at].prev;
            while (u != none and arm32.quiet(f.insts[u].op)) u = f.insts[u].prev;
            if (u != none) {
                const x = &f.insts[u];
                if (x.op == .sub and x.ty == .i32 and x.scale == 0 and x.a == d.a and x.b == d.b and x.imm == d.imm) {
                    x.op = .subf;
                    uses[d.a] -= 1;
                    if (d.b != none) uses[d.b] -= 1;
                    return;
                }
            }
            _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = d.a, .b = d.b, .imm = d.imm });
            return;
        }
        const x = f.insts[d.a];
        const sum = x.op == .add and x.ty == .i32 and x.scale == 0 and
            (if (d.b != none) d.b == x.a or d.b == x.b else x.b == none and d.imm == x.imm);
        if (!borrow and sum) {
            var u = f.insts[at].prev;
            // The comparison itself is gone when nobody else wants it.
            while (u != none and u != d.a and (arm32.quiet(f.insts[u].op) or (u == c and uses[c] == 1))) u = f.insts[u].prev;
            // The addition itself, or again for its flags only, which wants registers.
            if (u == d.a or x.b != none) {
                sel.release(f, c, uses);
                uses[d.a] -= 1;
                if (d.b != none) uses[d.b] -= 1;
                if (u == d.a) {
                    f.insts[u].op = .addf;
                    return;
                }
                uses[x.a] += 1;
                uses[x.b] += 1;
                _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = x.a, .b = x.b, .flags = .{ .mark = true } });
                return;
            }
        }
    }
    // It is 0 or 1: compared with 1 for a carry, and 0 with it for no borrow.
    if (borrow) {
        const zero = try f.before(at, .{ .op = .iconst, .ty = .i32, .flags = .{ .mark = true } });
        uses[zero] = 1;
        _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = zero, .b = try wide(f, at, c, .i8, false, uses) });
    } else _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = try wide(f, at, c, .i8, false, uses), .imm = 1 });
}

/// The flags of condition `c`, computed in front of `at`; what to test.
fn flags(f: *Func, at: V, c: V, uses: []u32) Error!ir.Cc {
    const d = f.insts[c];
    if (d.op == .icmpc) {
        if (at != c) sel.release(f, c, uses);
        try carry(f, at, d.c, true, uses);
        _ = try f.before(at, .{ .op = .sbcf, .a = d.a, .b = d.b, .imm = d.imm });
        return d.cc;
    }
    if (d.op == .icmp and d.ty.isInt()) {
        if (at != c) sel.release(f, c, uses);
        if (d.b == none and d.imm == 0 and (d.cc == .eq or d.cc == .ne) and d.ty == .i32) {
            const e = f.insts[d.a];
            if (e.op == .@"and" and e.ty == d.ty and e.b != none) {
                sel.release(f, d.a, uses);
                _ = try f.before(at, .{ .op = .testf, .ty = .i32, .a = e.a, .b = e.b });
                return d.cc;
            }
        }
        var a = d.a;
        var b = d.b;
        if (d.ty.size() < 4) {
            a = try wide(f, at, a, d.ty, d.cc.isSigned(), uses);
            if (b == d.a) b = a else if (b != none) b = try wide(f, at, b, d.ty, d.cc.isSigned(), uses);
        }
        _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = a, .b = b, .imm = d.imm });
        return d.cc;
    }
    if (d.op == .fcmp) return error.Unsupported;
    _ = try f.before(at, .{ .op = .cmpf, .ty = .i32, .a = try wide(f, at, c, .i8, false, uses) });
    return .ne;
}

fn lower(f: *Func, v: V, uses: []u32) Error!void {
    const i = &f.insts[v];
    switch (i.op) {
        .cbr, .select => {
            const cc = try flags(f, v, i.a, uses);
            i.op = if (i.op == .cbr) .brcc else .selcc;
            i.cc = cc;
            i.from = .void;
            i.a = none;
        },
        .icmp, .icmpc => {
            if (uses[v] == 0) return;
            const cc = try flags(f, v, v, uses);
            i.op = .setcc;
            i.ty = .i8;
            i.cc = cc;
            i.from = .void;
            i.a = none;
            i.b = none;
            i.c = none;
            i.imm = 0;
        },
        .adc, .sbb => {
            const c = i.c;
            i.c = none;
            try carry(f, v, c, i.op == .sbb, uses);
        },
        .sub => if (i.b != none and f.insts[i.a].op == .iconst and f.insts[i.a].imm == 0) {
            uses[i.a] -= 1;
            i.op = .neg;
            i.a = i.b;
            i.b = none;
            i.imm = 0;
        },
        .zext, .sext => if (sel.foldableLoad(f, i.a, v, uses) and f.insts[i.a].from == .void and !f.insts[i.a].flags.ordered) {
            const d = f.insts[i.a];
            const old = i.a;
            const signed = i.op == .sext;
            // Those that fill up with the sign take two registers.
            if (signed and d.b == none) return;
            i.op = .load;
            i.from = d.ty;
            i.a = d.a;
            i.b = d.b;
            i.scale = d.scale;
            i.imm = d.imm;
            i.flags = d.flags;
            i.flags.nsw = signed;
            f.remove(old);
        },
        else => {},
    }
}

// Output.

/// Where things are in the frame, from the stack pointer up: arguments of calls and slots
/// (`size`), saved registers, and the arguments of this function.
const Frame = struct {
    size: u32,
    gp: u32, // the set
    record: bool,
    realign: u32,

    /// `jumps`: the function may end with a jump to another one, which wants a register.
    fn make(lay: emit.Layout, conf: *const Conf, r: *const ra.Result, rec: bool, save_lr: bool, jumps: bool) Frame {
        var gp = r.used_gp & conf.saved_gp & 0xf0;
        if (rec) gp |= 1 << fp;
        if (jumps) gp |= 1 << 4;
        if (rec or save_lr) gp |= 1 << lr;
        const odd: u32 = 4 * (@popCount(gp) & 1);
        return .{
            .size = if (lay.size == 0 and !save_lr and !rec) 0 else std.mem.alignForward(u32, lay.size + odd, 8) - odd,
            .gp = gp,
            .record = rec,
            .realign = if (lay.need > 8) lay.need else 0,
        };
    }
    /// The saved registers that nothing is in when the function begins and ends.
    /// Not r6: the address of the error return trace travels there (Sig's codegen/arm/opt.sig).
    fn free(x: *const Frame) u32 {
        return x.gp & 0x30;
    }
};

/// Finds out what the output needs, and keeps none of it.
const Dry = struct {
    pub fn label(_: *Dry, _: B) Error!void {}
    pub fn inst(_: *Dry, _: M) Error!void {}
};

fn bit(g: u8) u32 {
    return if (g < 32) @as(u32, 1) << @intCast(g) else 0;
}
/// How many instructions `movImm` takes when nobody wants the flags.
fn steps(x0: i64) u32 {
    const x: u32 = @truncate(@as(u64, @bitCast(x0)));
    return if (x >= 256 and (~x < 256 or x >> @intCast(@ctz(x)) < 256)) 2 else 1;
}

fn E(comptime Sink: type) type {
    return struct {
        const Self = @This();
        f: *Func,
        r: *const ra.Result,
        conf: *const Conf,
        sink: Sink,
        moves: []emit.Move,
        nm: usize = 0,
        loc: u32 = 0,
        frame: Frame,
        /// The slot for copies in a circle.
        spare: u32 = none,
        used_lr: bool = false,
        used_spare: bool = false,
        /// The flags are set and will be read.
        hot: bool = false,
        /// Low registers that hold something for a moment, and whether their values, or something
        /// else, are in the two others.
        lent: u32 = 0,
        busy0: bool = false,
        busy1: bool = false,

        fn out(e: *Self, m0: M) !void {
            var m = m0;
            m.loc = e.loc;
            if (m.d == t1 or m.op == .bl or m.op == .blx) e.used_lr = true;
            try e.sink.inst(m);
        }
        fn reg(e: *Self, v: V) Error!u8 {
            if (v == none) return as.no;
            const g = e.r.reg[v];
            if (g == ra.no_reg) return error.Unsupported;
            return g;
        }
        fn slotMem(e: *Self, slot: u32, off: i64) emit.Mem {
            return .{ .base = sp, .disp = @intCast(@as(i64, e.f.slots[slot].off) + off) };
        }
        /// Between any two registers; the flags stay.
        fn copy(e: *Self, d: u8, s: u8) !void {
            if (d != s) try e.out(.{ .op = .mov, .d = d, .b = s });
        }

        const Loan = struct { g: u8, in: u8 };
        /// A low register for a moment, none of `but`. Its value waits in r12 or lr, unless it is
        /// one of `free`, whose values nobody needs. The flags stay.
        fn borrow(e: *Self, but: u32, free: u32) !Loan {
            const some = 0xff & ~(but | e.lent | (if (e.frame.record) bit(fp) else 0));
            if (some == 0) return error.Unsupported;
            var x: Loan = .{ .g = @intCast(@ctz(some)), .in = as.no };
            if (some & free != 0) {
                x.g = @intCast(@ctz(some & free));
            } else {
                x.in = if (!e.busy0) t0 else if (!e.busy1) t1 else return error.Unsupported;
                if (x.in == t0) e.busy0 = true else e.busy1 = true;
                try e.copy(x.in, x.g);
            }
            e.lent |= bit(x.g);
            return x;
        }
        fn giveBack(e: *Self, x: Loan) !void {
            e.lent &= ~bit(x.g);
            if (x.in == as.no) return;
            try e.copy(x.g, x.in);
            if (x.in == t0) e.busy0 = false else e.busy1 = false;
        }

        /// d <- x, `steps(x)` instructions; leaves the flags alone when somebody will read them.
        fn movImm(e: *Self, d: u8, x0: i64) !void {
            const x: u32 = @truncate(@as(u64, @bitCast(x0)));
            if (e.hot) return e.out(.{ .op = .lit, .d = d, .imm = x });
            if (x < 256) return e.out(.{ .op = .mov, .s = true, .d = d, .imm = x });
            if (~x < 256) {
                try e.out(.{ .op = .mov, .s = true, .d = d, .imm = ~x });
                return e.out(.{ .op = .mvn, .s = true, .d = d, .b = d });
            }
            const up = @ctz(x);
            if (x >> @intCast(up) < 256) {
                try e.out(.{ .op = .mov, .s = true, .d = d, .imm = x >> @intCast(up) });
                return e.out(.{ .op = .mov, .s = true, .sh = .lsl, .shift = @intCast(up), .d = d, .b = d });
            }
            try e.out(.{ .op = .lit, .d = d, .imm = x });
        }
        /// d <- a + x, where `a` may be the stack pointer.
        fn addImm(e: *Self, d: u8, a: u8, x: i64) !void {
            if (d >= 8) return error.Unsupported;
            if (a == sp) {
                if (as.stackFits(x)) return e.out(.{ .op = .add, .d = d, .a = sp, .imm = x });
                try e.movImm(d, x);
                return e.out(.{ .op = .add, .d = d, .a = d, .b = sp });
            }
            if (x == 0) return e.copy(d, a);
            if (!e.hot and addFits(x)) {
                const n: i64 = if (x < 0) -x else x;
                if (n > 7) try e.copy(d, a);
                return e.out(.{ .op = if (x < 0) .sub else .add, .s = true, .d = d, .a = if (n > 7) d else a, .imm = n });
            }
            // The addition that knows all registers leaves the flags alone.
            if (d != a) {
                try e.movImm(d, x);
                return e.out(.{ .op = .add, .d = d, .a = d, .b = a });
            }
            const l = try e.borrow(bit(d), 0);
            try e.movImm(l.g, x);
            try e.out(.{ .op = .add, .d = d, .a = d, .b = l.g });
            try e.giveBack(l);
        }
        /// The stack pointer moves by a multiple of 4. `free`: see `borrow`.
        fn moveSp(e: *Self, x: i64, free: u32) !void {
            const op: as.Op = if (x < 0) .sub else .add;
            var left = if (x < 0) -x else x;
            if (left <= 3 * 508) {
                while (left > 0) {
                    const n = @min(left, 508);
                    try e.out(.{ .op = op, .d = sp, .a = sp, .imm = n });
                    left -= n;
                }
                return;
            }
            const l = try e.borrow(0, free);
            try e.movImm(l.g, x);
            try e.out(.{ .op = .add, .d = sp, .a = sp, .b = l.g });
            try e.giveBack(l);
        }
        /// A load to `g`, or a store of it, at [base + off]; the base may be the stack pointer.
        fn access(e: *Self, op: as.Op, ty: Ty, g: u8, base: u8, off: i64) !void {
            if (g >= 8) return error.Unsupported;
            if (if (base == sp) ty == .i32 and as.stackFits(off) else as.shortFits(off, ty)) {
                return e.out(.{ .op = op, .ty = ty, .d = g, .a = base, .imm = off });
            }
            if (op != .str and g != base) {
                try e.movImm(g, off);
                try e.out(.{ .op = .add, .d = g, .a = g, .b = base });
                return e.out(.{ .op = op, .ty = ty, .d = g, .a = g });
            }
            const l = try e.borrow(bit(g) | bit(base), 0);
            try e.movImm(l.g, off);
            try e.out(.{ .op = .add, .d = l.g, .a = l.g, .b = base });
            try e.out(.{ .op = op, .ty = ty, .d = g, .a = l.g });
            try e.giveBack(l);
        }
        fn memory(e: *Self, op: as.Op, ty: Ty, g: u8, i: *const ir.Inst) !void {
            const d = &e.f.insts[i.a];
            if (d.op == .slot) {
                if (i.b != none) return error.Unsupported;
                return e.access(op, ty, g, sp, e.slotMem(d.aux, d.imm + i.imm).disp);
            }
            if (i.b == none) return e.access(op, ty, g, try e.reg(i.a), i.imm);
            if (i.scale != 0 or i.imm != 0) return error.Unsupported;
            try e.out(.{ .op = op, .ty = ty, .d = g, .a = try e.reg(i.a), .b = try e.reg(i.b) });
        }

        // Parallel copies, all of whole registers.
        pub fn temp(_: *Self, _: bool) u8 {
            return circle;
        }
        pub fn exchange(e: *Self, a: u8, b: u8) !bool {
            if (a >= as.vec or b >= as.vec) return false;
            if (e.busy0) return error.Unsupported;
            try e.copy(t0, a);
            try e.copy(a, b);
            try e.copy(b, t0);
            return true;
        }
        fn move(e: *Self, d: Place, v: V) Error!void {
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
                s = .{ .mem = e.slotMem(e.r.slot[v], 0) };
            } else return error.Unsupported;
            try e.push(d, s);
        }
        fn push(e: *Self, d: Place, s: Place) Error!void {
            if (std.meta.eql(d, s)) return;
            if (e.nm == e.moves.len) return error.NoSpace;
            e.moves[e.nm] = .{ .d = d, .s = s, .ty = .i32 };
            e.nm += 1;
        }
        fn real(e: *Self, p: Place) Place {
            if (p != .reg or p.reg != circle) return p;
            e.used_spare = true;
            return .{ .mem = if (e.spare == none) .{ .base = sp } else e.slotMem(e.spare, 0) };
        }
        /// The low register `g` gets what is at `s`.
        fn fetch(e: *Self, g: u8, s: Place) !void {
            switch (s) {
                .reg => |x| try e.copy(g, x),
                .imm => |x| try e.movImm(g, x),
                .mem => |x| try e.access(.ldr, .i32, g, x.base, x.disp),
                .addr => |x| try e.addImm(g, x.base, x.disp),
            }
        }
        pub fn one(e: *Self, m: emit.Move) !void {
            const s = e.real(m.s);
            switch (e.real(m.d)) {
                .reg => |d| {
                    if (d < 8 or s == .reg) return e.fetch(d, s);
                    // For the jump to another function.
                    if (d != t0 or e.busy0) return error.Unsupported;
                    e.busy0 = true;
                    const l = try e.borrow(if (s == .mem) bit(s.mem.base) else 0, 0);
                    try e.fetch(l.g, s);
                    try e.copy(t0, l.g);
                    try e.giveBack(l);
                    e.busy0 = false;
                },
                .mem => |d| {
                    if (s == .reg) return e.access(.str, .i32, s.reg, d.base, d.disp);
                    const l = try e.borrow(bit(d.base) | (if (s == .mem) bit(s.mem.base) else 0), 0);
                    try e.fetch(l.g, s);
                    try e.access(.str, .i32, l.g, d.base, d.disp);
                    try e.giveBack(l);
                },
                else => return error.Unsupported,
            }
        }
        fn flush(e: *Self) !void {
            return emit.parallel(e, as.vec);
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
                try e.move(p, f.inputs(v)[k]);
            }
        }

        /// Where `varargs` stores the registers that arguments come in.
        const args_size = 16;
        fn enter(e: *Self) !void {
            if (e.conf.naked) return;
            const x = &e.frame;
            const args: u32 = if (e.conf.varargs) args_size else 0;
            if (e.conf.varargs) {
                try e.sink.inst(.{ .op = .push, .imm = 0x000f });
                try arm32.told(e, .{ .cfa = .{ .reg = sp, .off = args } });
            }
            if (x.gp != 0) try e.sink.inst(.{ .op = .push, .imm = x.gp });
            if (x.record) {
                const high = args + 4 * @as(u32, @popCount(x.gp));
                try arm32.told(e, .{ .cfa = .{ .reg = sp, .off = high } });
                try arm32.toldSet(e, x.gp, args, true);
                const under = 4 * @as(i64, @popCount(x.gp & 0x7f));
                try e.addImm(fp, sp, under);
                try arm32.told(e, .{ .cfa = .{ .reg = fp, .off = high - under } });
            }
            // Each page in turn, so that a full stack is noticed.
            const done: i64 = if (e.conf.probe) x.size & ~@as(u32, 4095) else 0;
            if (done != 0) {
                const to = try e.borrow(0, x.free());
                const page = try e.borrow(0, x.free());
                try e.movImm(to.g, -done);
                try e.out(.{ .op = .add, .d = to.g, .a = to.g, .b = sp });
                try e.movImm(page.g, -4096);
                try e.out(.{ .op = .add, .d = sp, .a = sp, .b = page.g });
                try e.out(.{ .op = .str, .d = to.g, .a = sp });
                try e.out(.{ .op = .cmp, .a = sp, .b = to.g });
                try e.out(.{ .op = .b, .cc = .ne, .imm = -3 });
                try e.giveBack(page);
                try e.giveBack(to);
            }
            if (x.realign != 0) {
                const low: u8 = @intCast(@ctz(x.realign));
                const l = try e.borrow(0, x.free());
                try e.addImm(l.g, sp, -(x.size - done));
                try e.out(.{ .op = .mov, .s = true, .sh = .lsr, .shift = low, .d = l.g, .b = l.g });
                try e.out(.{ .op = .mov, .s = true, .sh = .lsl, .shift = low, .d = l.g, .b = l.g });
                try e.copy(sp, l.g);
                try e.giveBack(l);
            } else try e.moveSp(-(x.size - done), x.free());
        }
        const End = enum {
            back,
            /// A jump to where r12 points.
            register,
            /// A jump to a symbol.
            symbol,
        };
        fn leave(e: *Self, how: End, sym: u32) !void {
            const x = &e.frame;
            if (how != .back and e.conf.varargs) return error.Unsupported;
            e.busy0 = how != .back;
            defer e.busy0 = false;
            const args: u32 = if (e.conf.varargs) args_size else 0;
            try arm32.told(e, .remember);
            if (x.realign != 0) {
                const l = try e.borrow(0, x.free());
                try e.addImm(l.g, fp, -4 * @as(i64, @popCount(x.gp & 0x7f)));
                try e.copy(sp, l.g);
                try e.giveBack(l);
            } else try e.moveSp(x.size, x.free());
            const low = x.gp & 0xff;
            const saved = x.gp & bit(lr) != 0;
            // Only the program counter and low registers can be popped.
            if (how != .back) {
                if (low & 0x10 == 0) return error.Unsupported;
                if (saved) {
                    try e.out(.{ .op = .ldr, .d = 4, .a = sp, .imm = 4 * @as(i64, @popCount(low)) });
                    try e.copy(lr, 4);
                }
                if (how == .symbol) {
                    try e.out(.{ .op = .sym, .d = 4, .aux = sym });
                    try e.copy(t0, 4);
                }
                try e.out(.{ .op = .pop, .imm = low });
                try arm32.told(e, .{ .cfa = .{ .reg = sp, .off = if (saved) 4 else 0 } });
                try arm32.toldSet(e, x.gp, 0, false);
                if (saved) {
                    try e.out(.{ .op = .add, .d = sp, .a = sp, .imm = 4 });
                    try arm32.told(e, .{ .cfa = .{ .reg = sp, .off = 0 } });
                }
                try e.out(.{ .op = .bx, .a = t0 });
                return arm32.told(e, .recall);
            }
            if (e.conf.varargs) {
                // Results are in r0 and r1 at most.
                if (low != 0) try e.sink.inst(.{ .op = .pop, .imm = low });
                // The return address is where it was until the last instruction.
                try arm32.told(e, .{ .cfa = .{ .reg = sp, .off = args + 4 } });
                try arm32.toldSet(e, low, 0, false);
                try e.sink.inst(.{ .op = .pop, .imm = 1 << 3 });
                try arm32.told(e, .{ .cfa = .{ .reg = sp, .off = args } });
                try e.sink.inst(.{ .op = .add, .d = sp, .a = sp, .imm = args_size });
                try arm32.told(e, .{ .cfa = .{ .reg = sp, .off = 0 } });
                try e.sink.inst(.{ .op = .bx, .a = 3 });
                return arm32.told(e, .recall);
            }
            if (saved) {
                try e.sink.inst(.{ .op = .pop, .imm = low | (1 << pc) });
                return arm32.told(e, .recall);
            }
            if (low != 0) try e.sink.inst(.{ .op = .pop, .imm = low });
            try e.sink.inst(.{ .op = .bx, .a = lr });
            try arm32.told(e, .recall);
        }

        /// d <- a op b, whose result has to begin as a copy of the first.
        fn two(e: *Self, op: as.Op, sh: as.Shift, i: *const ir.Inst, d: u8, commutes: bool) !void {
            var a = try e.reg(i.a);
            var b = try e.reg(i.b);
            if (d == b and d != a) {
                if (!commutes) return error.Unsupported;
                std.mem.swap(u8, &a, &b);
            }
            try e.copy(d, a);
            try e.out(.{ .op = op, .s = true, .sh = sh, .d = d, .a = d, .b = b });
        }
        /// d <- a + b or a - b, with the flags.
        fn sum(e: *Self, i: *const ir.Inst, d: u8, add: bool) !void {
            var a = try e.reg(i.a);
            if (i.b != none) return e.out(.{ .op = if (add) .add else .sub, .s = true, .d = d, .a = a, .b = try e.reg(i.b) });
            // The other operation with the other sign sets the same flags, except for 0.
            const n: i64 = if (i.imm < 0) -i.imm else i.imm;
            if (n > 7 and d != a) {
                try e.copy(d, a);
                a = d;
            }
            try e.out(.{ .op = if (add == (i.imm >= 0)) .add else .sub, .s = true, .d = d, .a = a, .imm = n });
        }
        /// ARMv8-M: again until nobody was in between.
        fn exclusive(e: *Self, i: *const ir.Inst, d: u8) !void {
            if (!e.conf.base8) return error.Unsupported;
            const a = try e.reg(i.a);
            const c = try e.reg(i.c);
            const b = if (i.b != none) try e.reg(i.b) else as.no;
            // Whether it worked has to be in a low register to be tested, and r12 is none.
            const some = 0xff & ~(bit(a) | bit(b) | bit(c) | bit(d) | (if (e.frame.record) bit(fp) else 0));
            if (some == 0) return error.Unsupported;
            const failed: u8 = @intCast(@ctz(some));
            if (i.flags.ordered) try e.out(.{ .op = .dmb });
            try e.out(.{ .op = .push, .imm = bit(failed) });
            try e.out(.{ .op = .ldrex, .ty = i.ty, .d = d, .a = a });
            var new = c;
            var back: i64 = -3;
            switch (i.op) {
                .swap => {},
                .fetchadd => {
                    new = t1;
                    try e.copy(t1, d);
                    try e.out(.{ .op = .add, .d = t1, .a = t1, .b = c });
                    back = -5;
                },
                else => {
                    new = b;
                    try e.out(.{ .op = .cmp, .a = d, .b = c });
                    // Past the store and its test.
                    try e.out(.{ .op = .b, .cc = .ne, .imm = 4 });
                    back = -5;
                },
            }
            try e.out(.{ .op = .strex, .ty = i.ty, .d = new, .a = a, .b = failed });
            try e.out(.{ .op = .cmp, .a = failed, .imm = 0 });
            try e.out(.{ .op = .b, .cc = .ne, .imm = back });
            try e.out(.{ .op = .pop, .imm = bit(failed) });
            if (i.flags.ordered) try e.out(.{ .op = .dmb });
        }

        fn branch(e: *Self, t: *const ir.Inst, not: bool, to: B) !void {
            try e.out(.{ .op = .b, .cc = as.cond(if (not) t.cc.invert() else t.cc, false), .aux = to });
        }
        /// The constant that operand `k` of the `selcc` is, or null: it is in a register.
        fn chosen(e: *Self, v: V, k: u32) Error!?i64 {
            if (!Target.isDirect(e.f, v, k)) return null;
            const i = &e.f.insts[e.f.operand(v, k).?.*];
            return if (i.op == .slot) error.Unsupported else i.imm;
        }
        /// d <- b if `cc`, else c.
        fn choose(e: *Self, v: V, d: u8) !void {
            const i = &e.f.insts[v];
            const cc = as.cond(i.cc, false);
            const kb = try e.chosen(v, 1);
            const kc = try e.chosen(v, 2);
            // Whatever writes a constant does it where the flags have been read.
            e.hot = false;
            if (kb == null) {
                const b = try e.reg(i.b);
                if (b == d or kc != null) {
                    try e.copy(d, b);
                    try e.out(.{ .op = .b, .cc = cc, .imm = 1 + @as(i64, if (kc) |x| steps(x) else 1) });
                    return if (kc) |x| e.movImm(d, x) else e.out(.{ .op = .mov, .d = d, .b = try e.reg(i.c) });
                }
            }
            if (kc == null) {
                try e.copy(d, try e.reg(i.c));
                try e.out(.{ .op = .b, .cc = as.invert(cc), .imm = 1 + @as(i64, if (kb) |x| steps(x) else 1) });
                return if (kb) |x| e.movImm(d, x) else e.out(.{ .op = .mov, .d = d, .b = try e.reg(i.b) });
            }
            try e.out(.{ .op = .b, .cc = cc, .imm = 2 + @as(i64, steps(kc.?)) });
            try e.movImm(d, kc.?);
            try e.out(.{ .op = .b, .imm = 1 + @as(i64, steps(kb.?)) });
            try e.movImm(d, kb.?);
        }

        fn inst(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            const ty = i.ty;
            switch (i.op) {
                .nop, .phi, .param, .callres, .slot, .br, .brcc, .unreach => {},
                .iconst => {
                    if (ty.isSse()) return error.Unsupported;
                    if (d != ra.no_reg) try e.movImm(d, i.imm);
                },
                .sym => try e.out(.{ .op = .sym, .d = d, .aux = i.aux, .imm = i.imm }),
                .add => if (i.b == none) try e.addImm(d, try e.reg(i.a), i.imm) else try e.sum(i, d, true),
                .sub => if (i.b == none) try e.addImm(d, try e.reg(i.a), -i.imm) else try e.sum(i, d, false),
                .addf, .subf => {
                    try e.sum(i, d, i.op == .addf);
                    e.hot = true;
                },
                .adc, .sbb => {
                    if (i.c != none) return error.Unsupported;
                    try e.two(if (i.op == .adc) .adc else .sbc, .lsl, i, d, i.op == .adc);
                    e.hot = false;
                },
                .sbcf => {
                    // Its result goes to the first operand's register, whose value waits in r12.
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (b == as.no or e.busy0) return error.Unsupported;
                    try e.copy(t0, a);
                    try e.out(.{ .op = .sbc, .s = true, .d = a, .a = a, .b = b });
                    try e.copy(a, t0);
                    e.hot = true;
                },
                .@"and", .@"or", .xor => {
                    if (i.b != none) return e.two(switch (i.op) {
                        .@"and" => .@"and",
                        .@"or" => .orr,
                        else => .eor,
                    }, .lsl, i, d, true);
                    const a = try e.reg(i.a);
                    if (i.op == .xor and i.imm == -1) return e.out(.{ .op = .mvn, .s = true, .d = d, .b = a });
                    const x = ir.zeroExtend(i.imm, ty.bits());
                    if (i.op != .@"and" or (x != 0xff and x != 0xffff)) return error.Unsupported;
                    try e.out(.{ .op = if (x == 0xff) .uxtb else .uxth, .d = d, .a = a });
                },
                .mul => try e.two(.mul, .lsl, i, d, true),
                .shl, .shr, .sar => {
                    const sh: as.Shift = switch (i.op) {
                        .shl => .lsl,
                        .shr => .lsr,
                        else => .asr,
                    };
                    if (i.b != none) return e.two(.shift, sh, i, d, false);
                    const n: u8 = @intCast(i.imm & 31);
                    const a = try e.reg(i.a);
                    if (n == 0) return e.copy(d, a);
                    try e.out(.{ .op = .mov, .s = true, .d = d, .b = a, .sh = sh, .shift = n });
                },
                .udiv, .sdiv => {
                    if (!e.conf.hdiv) return error.Unsupported;
                    try e.out(.{ .op = if (i.op == .udiv) .udiv else .sdiv, .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b) });
                },
                .neg => {
                    if (i.imm != 0) return error.Unsupported;
                    try e.out(.{ .op = .rsb, .s = true, .d = d, .a = try e.reg(i.a), .imm = 0 });
                },
                .not => try e.out(.{ .op = .mvn, .s = true, .d = d, .b = try e.reg(i.a) }),
                .bswap => {
                    if (ty != .i32) return error.Unsupported;
                    try e.out(.{ .op = .rev, .d = d, .a = try e.reg(i.a) });
                },
                .cmpf => {
                    const a = try e.reg(i.a);
                    if (i.b != none) {
                        try e.out(.{ .op = if (i.flags.mark) .cmn else .cmp, .a = a, .b = try e.reg(i.b) });
                    } else {
                        if (i.flags.mark) return error.Unsupported;
                        try e.out(.{ .op = .cmp, .a = a, .imm = i.imm });
                    }
                    e.hot = true;
                },
                .testf => {
                    if (i.b == none) return error.Unsupported;
                    try e.out(.{ .op = .tst, .a = try e.reg(i.a), .b = try e.reg(i.b) });
                    e.hot = true;
                },
                .setcc => {
                    e.hot = false;
                    const cc = as.cond(i.cc, false);
                    if (cc == .cc or cc == .cs) {
                        // 0 or -1: whether something was borrowed.
                        try e.out(.{ .op = .sbc, .s = true, .d = d, .a = d, .b = d });
                        if (cc == .cc) return e.out(.{ .op = .rsb, .s = true, .d = d, .a = d, .imm = 0 });
                        return e.out(.{ .op = .add, .s = true, .d = d, .a = d, .imm = 1 });
                    }
                    try e.out(.{ .op = .b, .cc = cc, .imm = 3 });
                    try e.movImm(d, 0);
                    try e.out(.{ .op = .b, .imm = 2 });
                    try e.movImm(d, 1);
                },
                .selcc => try e.choose(v, d),
                .copy, .trunc => try e.copy(d, try e.reg(i.a)),
                .zext, .sext => {
                    const a = try e.reg(i.a);
                    if (i.op == .zext and a == d and clean(f, i.a, 3)) return;
                    const byte = i.from == .i8;
                    if (!byte and i.from != .i16) return error.Unsupported;
                    try e.out(.{ .op = if (i.op == .zext) (if (byte) .uxtb else .uxth) else if (byte) .sxtb else .sxth, .d = d, .a = a });
                },
                .bitcast => {
                    if (ty.isSse() or i.from.isSse() or ty.size() != i.from.size()) return error.Unsupported;
                    try e.copy(d, try e.reg(i.a));
                },
                .load => {
                    const from = if (i.from == .void) ty else i.from;
                    const signed = i.from != .void and i.flags.nsw;
                    if (signed and i.b == none) return error.Unsupported;
                    try e.memory(if (signed) .ldrs else .ldr, from, d, i);
                    if (i.flags.ordered) try e.out(.{ .op = .dmb });
                },
                .store => {
                    if (i.flags.ordered) try e.out(.{ .op = .dmb });
                    try e.memory(.str, ty, try e.reg(i.c), i);
                    // Later loads see it done too: the strongest order asks for that.
                    if (i.flags.ordered) try e.out(.{ .op = .dmb });
                },
                .lea => {
                    const s = &f.insts[i.a];
                    if (i.b != none) return error.Unsupported;
                    if (s.op == .slot) return e.addImm(d, sp, e.slotMem(s.aux, s.imm + i.imm).disp);
                    try e.addImm(d, try e.reg(i.a), i.imm);
                },
                .reload => try e.one(.{ .d = .{ .reg = d }, .s = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .ty = .i32 }),
                .spill => try e.one(.{ .d = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .s = .{ .reg = try e.reg(i.a) }, .ty = .i32 }),
                .call => {
                    const c = f.call(v);
                    const ar = f.args(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const loc: Loc = @bitCast(ar[k + 1]);
                        // Every argument has words of its own.
                        if (loc.kind == .stack and loc.n % 4 != 0) return error.Unsupported;
                        try e.move(if (loc.kind == .stack) .{ .mem = .{ .base = sp, .disp = @intCast(loc.n) } } else .{ .reg = ra.regOf(Target, ar[k + 1]) }, ar[k]);
                    }
                    try e.flush();
                    // The allocator kept the function's address away from the arguments' registers.
                    if (i.a != none) try e.out(.{ .op = .blx, .a = try e.reg(i.a) }) else try e.out(.{ .op = .bl, .aux = i.aux });
                    if (e.place(v)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.ret[0]) });
                    var other = i.next;
                    while (other != none and f.insts[other].op == .callres) : (other = f.insts[other].next) {
                        if (e.place(other)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.place(1 + @as(usize, @intCast(f.insts[other].imm)))) });
                    }
                    try e.flush();
                },
                .swap, .fetchadd, .cas => try e.exclusive(i, d),
                .fence => if (i.imm != 0) try e.out(.{ .op = .dmb }),
                .frame => if (i.imm == 2)
                    try e.addImm(d, fp, 8)
                else if (i.imm == 0)
                    try e.out(.{ .op = .ldr, .d = d, .a = fp, .imm = 4 })
                else
                    try e.copy(d, fp),
                .ret => {
                    const ar = f.rets(v);
                    const n = if (i.imm == 2) ar.len - 2 else ar.len;
                    var k: usize = 0;
                    while (k < n) : (k += 2) {
                        const loc: Loc = @bitCast(ar[k + 1]);
                        if (loc.kind != .stack) {
                            try e.move(.{ .reg = ra.regOf(Target, ar[k + 1]) }, ar[k]);
                            continue;
                        }
                        // The next function's arguments, in the place of this one's.
                        if (i.imm == 0 or loc.n % 4 != 0) return error.Unsupported;
                        var to = e.above();
                        to.disp += @intCast(loc.n);
                        try e.move(.{ .mem = to }, ar[k]);
                    }
                    try e.flush();
                    if (i.imm == 0) return e.leave(.back, none);
                    if (i.imm == 1) return e.leave(.symbol, i.info);
                    // The allocator kept it away from the arguments' registers.
                    if (ar[n + 1] != arm32.tail) return error.Unsupported;
                    try e.move(.{ .reg = t0 }, ar[n]);
                    try e.flush();
                    try e.leave(.register, none);
                },
                .trap => try e.out(.{ .op = .udf }),
                else => return error.Unsupported,
            }
        }

        /// The arguments on the stack: above the frame, or above the frame record.
        fn above(e: *Self) emit.Mem {
            if (e.frame.record) return .{ .base = fp, .disp = if (e.conf.varargs) 8 + args_size else 8 };
            return .{ .base = sp, .disp = @intCast(e.frame.size + 4 * @as(u32, @popCount(e.frame.gp))) };
        }
        fn body(e: *Self, fwd: []const B) !void {
            const f = e.f;
            e.loc = 0;
            e.used_lr = false;
            e.used_spare = false;
            e.hot = false;
            try e.enter();
            for (f.rpo[0..f.nr], 0..) |b, k| {
                if (fwd[b] != b) continue;
                try e.sink.label(b);
                if (b == 0) {
                    const args = e.above();
                    var v = f.blocks[0].first;
                    while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
                        const p = e.place(v) orelse continue;
                        const loc: Loc = @bitCast(f.insts[v].aux);
                        if (loc.kind == .stack) {
                            if (loc.n % 4 != 0) return error.Unsupported;
                            try e.push(p, .{ .mem = .{ .base = args.base, .disp = args.disp + @as(i32, @intCast(loc.n)) } });
                        } else try e.push(p, .{ .reg = ra.regOf(Target, f.insts[v].aux) });
                    }
                    try e.flush();
                }
                var v = f.blocks[b].first;
                while (v != none) : (v = f.insts[v].next) {
                    if (f.insts[v].loc != 0) e.loc = f.insts[v].loc;
                    try e.inst(v);
                }
                e.hot = false;
                const t = &f.insts[f.term(b)];
                if (t.op != .br and t.op != .brcc) continue;
                var next: B = none;
                for (f.rpo[k + 1 .. f.nr]) |q| if (fwd[q] == q) {
                    next = q;
                    break;
                };
                const s0 = fwd[f.blocks[b].succ[0]];
                if (t.op == .br) {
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
        }
    };
}

fn run(f: *Func, s: *Scratch, conf: Conf, r: *const ra.Result, sink: anytype) !void {
    const mark = s.pos;
    defer s.pos = mark;
    const rec = arm32.record(f, conf);
    var jumps = false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .frame => if (conf.naked or (f.insts[v].imm == 2 and !conf.varargs)) return error.Unsupported,
            .param => if (conf.naked) return error.Unsupported,
            .ret => {
                if (conf.naked) return error.Unsupported;
                if (f.insts[v].imm != 0) jumps = true;
            },
            .call => if (rec) {
                // Inline assembly may want the frame pointer's register for itself.
                if ((f.call(v).gp_clobber >> fp) & 1 != 0) return error.Unsupported;
                for (0..f.args(v).len / 2) |k| if (f.args(v)[2 * k + 1] == Loc.gp(fp)) return error.Unsupported;
            },
            else => {},
        };
    }
    var lay = try emit.layout(f, r);
    if (conf.naked and lay.size != 0) return error.Unsupported;
    if (lay.size >= 1 << 28) return error.Unsupported;
    var save_lr = true;
    var nothing: Dry = .{};
    var dry: E(*Dry) = .{
        .f = f,
        .r = r,
        .conf = &conf,
        .sink = &nothing,
        .moves = try s.take(emit.Move, lay.max_moves),
        .frame = .make(lay, &conf, r, rec, save_lr, jumps),
    };
    const fwd = try emit.forward(f, s, &dry);
    // What the output uses decides on the frame, and that on the output: until both agree.
    var rounds: u32 = 0;
    while (true) : (rounds += 1) {
        if (rounds == 4) return error.Unsupported;
        try dry.body(fwd);
        var again = false;
        if (dry.used_spare and dry.spare == none) {
            dry.spare = try f.newSlot(8, 3);
            f.slots[dry.spare].used = true;
            lay = try emit.layout(f, r);
            again = true;
        }
        if (dry.used_lr != save_lr) {
            // Once saved for a reason, it stays: no going back and forth.
            if (dry.used_lr or rounds == 0) {
                save_lr = dry.used_lr;
                again = true;
            }
        }
        if (!again) break;
        dry.frame = .make(lay, &conf, r, rec, save_lr, jumps);
    }
    var e: E(@TypeOf(sink)) = .{
        .f = f,
        .r = r,
        .conf = &conf,
        .sink = sink,
        .moves = dry.moves,
        .frame = dry.frame,
        .spare = dry.spare,
    };
    const S = switch (@typeInfo(@TypeOf(sink))) {
        .pointer => |p| p.child,
        else => @TypeOf(sink),
    };
    if (comptime !@hasDecl(S, "settled")) return error.Unsupported;
    f.slots_at = .{ .reg = sp };
    f.frame_at = if (rec) .{ .reg = fp } else .{};
    while (true) {
        sink.restart();
        try e.body(fwd);
        if (e.used_lr and !save_lr and !conf.naked) return error.Unsupported;
        if (!try sink.settled()) continue;
        if (!sink.losesLr() or save_lr) return;
        // A jump goes so far that it needs lr.
        if (conf.naked) return error.Unsupported;
        save_lr = true;
        e.frame = .make(lay, &conf, r, rec, save_lr, jumps);
    }
}

// What `Words` does for these processors.

/// Constants and addresses that wait for a place behind the code.
pub const Pool = struct {
    const max = 240;
    what: [max]M = undefined,
    n: u32 = 0,
    loads: [2 * max]Load = undefined,
    nl: u32 = 0,
    /// What the distance of the first load counts from.
    first: u32 = 0,
    /// How often everything was written, and whether it is in place now.
    tries: u32 = 0,
    done: bool = false,

    const Load = struct { at: u32, what: u32, d: u8 };
};

fn origin(at: u32) u32 {
    return (at + 4) & ~@as(u32, 3);
}
/// The most bytes that `m` takes.
fn room(p: *const Words, m: *const M) u32 {
    return switch (m.op) {
        .bl => if (m.aux < p.each_call.len) @max(4, p.each_call[m.aux]) else 4,
        .b, .sym => 6,
        else => 4,
    };
}
pub fn write(p: *Words, m: M) Error!void {
    const w = &p.pool;
    if (w.nl != 0) {
        const end = p.n + room(p, &m) + 8 + 4 * (w.n + 1);
        if (end > w.first + 1020 or w.n == Pool.max or w.nl == w.loads.len) try pour(p, true);
    }
    if (p.ns == p.starts.len) return error.NoSpace;
    p.starts[p.ns] = p.n;
    p.ns += 1;
    switch (m.op) {
        .b => {
            if (p.nj == p.jumps.len) return error.NoSpace;
            const long = if (p.nj < p.long.len) p.long[p.nj] else 0;
            p.jumps[p.nj] = .{ .at = p.n, .nr = p.ns - 1, .m = m };
            p.nj += 1;
            try p.put(.{ .n = jumpSize(m.cc, long) });
            if (m.cc == .al) try gap(p);
        },
        .bl => {
            if (p.nr == p.refs.len) return error.NoSpace;
            p.refs[p.nr] = .{ .at = p.n, .m = m };
            p.nr += 1;
            const size: u32 = if (m.aux < p.each_call.len) p.each_call[m.aux] else 4;
            if (size == 4) return p.put(try as.encode(m, 0, p.isa));
            if (p.b.len - p.n < size) return error.NoSpace;
            @memset(p.b[p.n..][0..size], 0);
            p.n += size;
        },
        .sym, .lit => {
            const how = if (m.op == .lit) Words.Reach.absolute else if (m.aux < p.each.len) p.each[m.aux] else p.sym_bytes;
            const x: u32 = @truncate(@as(u64, @bitCast(m.imm)));
            var k: u32 = 0;
            // A distance counts from its own load.
            if (how == Words.Reach.absolute) {
                while (k < w.n) : (k += 1) {
                    const y = &w.what[k];
                    if (y.op == m.op and y.aux == m.aux and @as(u32, @truncate(@as(u64, @bitCast(y.imm)))) == x) break;
                }
            } else k = w.n;
            if (k == w.n) {
                w.what[k] = m;
                w.what[k].loc = p.n;
                w.n += 1;
            }
            if (w.nl == 0) w.first = origin(p.n);
            w.loads[w.nl] = .{ .at = p.n, .what = k, .d = m.d };
            w.nl += 1;
            try p.put(.{ .n = 2 });
            if (how == Words.Reach.absolute) return;
            try p.put(try as.encode(.{ .op = .add, .d = m.d, .a = m.d, .b = pc }, 0, p.isa));
            if (how == Words.Reach.relative) return;
            if (how != Words.Reach.table) return error.Unsupported;
            try p.put(try as.encode(.{ .op = .ldr, .d = m.d, .a = m.d }, 0, p.isa));
        },
        else => {
            try p.put(try as.encode(m, 0, p.isa));
            if (m.op == .bx or m.op == .udf or (m.op == .pop and (m.imm >> pc) & 1 != 0)) try gap(p);
        },
    }
}
/// Here the program does not run through: a good place, if one is needed before long.
fn gap(p: *Words) Error!void {
    if (p.pool.nl != 0 and p.n > p.pool.first + 400) try pour(p, false);
}
/// What waits gets its place, with a jump `over` it.
fn pour(p: *Words, over: bool) Error!void {
    const w = &p.pool;
    if (w.nl == 0) return;
    const jump = p.n;
    if (over) try p.put(.{ .n = 2 });
    if (p.n & 2 != 0) try p.put(try as.encode(.{ .op = .mov, .d = 8, .b = 8 }, 0, p.isa));
    const from = p.n;
    for (w.what[0..w.n]) |*x| {
        const at = p.n;
        try p.put(.{ .n = 4 });
        if (x.op == .lit) {
            std.mem.writeInt(u32, p.b[at..][0..4], @truncate(@as(u64, @bitCast(x.imm))), .little);
            if (p.data.len != 0) {
                if (p.nd == p.data.len) return error.NoSpace;
                p.data[p.nd] = at;
                p.nd += 1;
            }
            continue;
        }
        if (p.nr == p.refs.len) return error.NoSpace;
        // The addition of the program counter is behind the load, and sees it 4 bytes ahead.
        p.refs[p.nr] = .{ .at = at, .m = x.*, .near = at -| (x.loc + 6) };
        p.nr += 1;
    }
    for (w.loads[0..w.nl]) |*l| {
        const c = try as.encode(.{ .op = .lit, .d = l.d }, @as(i64, from + 4 * l.what) - origin(l.at), p.isa);
        @memcpy(p.b[l.at..][0..2], c.b[0..2]);
    }
    if (over) {
        const c = try as.encode(.{ .op = .b }, p.n - jump, p.isa);
        @memcpy(p.b[jump..][0..2], c.b[0..2]);
    }
    w.n = 0;
    w.nl = 0;
}

/// How long a jump over `to` bytes is: 0, one instruction of 16 bits; 1, around another jump of
/// that size; 2, a long one, which conditional ones go around as well.
fn length(cc: as.Cond, to: i64) u8 {
    if (as.jumpFits(cc, to)) return 0;
    return if (cc != .al and as.jumpFits(.al, to - 2)) 1 else 2;
}
fn jumpSize(cc: as.Cond, long: u8) u8 {
    return switch (long) {
        0 => 2,
        1 => if (cc == .al) 2 else 4,
        else => if (cc == .al) 4 else 6,
    };
}
pub fn settled(p: *Words) Error!bool {
    if (p.pool.done) return true;
    try pour(p, false);
    p.pool.tries += 1;
    var right = true;
    for (p.jumps[0..p.nj], 0..) |*j, k| {
        const to = try p.target(j) - j.at;
        // After some rounds with room to spare, so that there are not many more.
        const need = length(j.m.cc, if (p.pool.tries > 6) 2 * to else to);
        if (need <= if (k < p.long.len) p.long[k] else 0) continue;
        if (k >= p.long.len) return error.NoSpace;
        p.long[k] = need;
        right = false;
    }
    if (!right) return false;
    for (p.jumps[0..p.nj], 0..) |*j, k| {
        const long = if (k < p.long.len) p.long[k] else 0;
        const to = try p.target(j) - j.at;
        const cc = j.m.cc;
        var at = j.at;
        const n = jumpSize(cc, long);
        if (cc != .al and long != 0) {
            const c = try as.encode(.{ .op = .b, .cc = as.invert(cc) }, n, p.isa);
            @memcpy(p.b[at..][0..2], c.b[0..2]);
            at += 2;
        }
        if (long < 2) {
            const plain = cc == .al or long != 0;
            const c = try as.encode(.{ .op = .b, .cc = if (plain) .al else cc }, to - (at - j.at), p.isa);
            @memcpy(p.b[at..][0..2], c.b[0..2]);
            continue;
        }
        var c = try as.encode(.{ .op = .b }, to - (at - j.at), .{ .thumb = true });
        if (!p.isa.base8) {
            // The only one of ARMv6-M that goes so far is a call.
            c.b[3] |= 0x40;
            p.lost_lr = true;
        }
        @memcpy(p.b[at..][0..4], c.b[0..4]);
    }
    p.pool.done = true;
    return true;
}

test "where the numbers in the code are" {
    var code: [16]u8 = undefined;
    var labels: [1]u32 = .{none};
    var starts: [4]u32 = undefined;
    var jumps: [1]Words.Jump = undefined;
    var refs: [1]Words.Ref = undefined;
    var data: [2]u32 = undefined;
    var p: Words = .{
        .b = &code,
        .isa = .{ .thumb = true, .thumb1 = true },
        .labels = &labels,
        .starts = &starts,
        .jumps = &jumps,
        .refs = &refs,
        .sym_bytes = Words.Reach.absolute,
        .data = &data,
    };
    // ldr r0, [pc]; bx lr; the number
    try p.inst(.{ .op = .lit, .d = 0, .imm = 0x0102_0304 });
    try p.inst(.{ .op = .bx, .a = as.lr });
    try p.finish();
    try std.testing.expectEqual(@as(usize, 1), p.nd);
    try std.testing.expectEqual(@as(u32, 4), data[0]);
    try std.testing.expectEqualSlices(u8, &.{ 4, 3, 2, 1 }, code[4..8]);
}
