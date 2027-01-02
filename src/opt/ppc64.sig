//! PowerPC, of 64 bits (ELFv2) and of 32 (SysV), of either order of bytes: instruction selection,
//! what the register allocator has to know, and the output as ppc64_asm.sig's instructions. The
//! order of the steps is that of x86-64. For 32 bits split64.sig and its `simple` run before.
//!
//! Above the bits of any narrower value there is garbage in its register, above an i32 too: the
//! instructions that need them take 32 bits by themselves. An f32 in a register has the form of
//! an f64, as the processor keeps it.
//!
//! Conditions: all comparisons write cr0. A branch (`brcc`) and `setcc` keep the comparison's
//! operands and compare for themselves; `from` is their type. `selcc` finds the flags of the
//! `cmpf`, `testf` or `fcmpf` in front of it, and so does a `brcc` without operands. Nothing the
//! allocator puts between the two writes cr0.
//!
//! The frame, from the stack pointer up: the header that a called function may write to (the
//! caller's stack pointer, room for its link register and the like), the arguments of calls, the
//! slots, the saved registers. `Loc.stack` counts from the end of the header.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const loops = @import("loops.sig");
const sel = @import("select.sig");
const ra = @import("regalloc.sig");
const emit = @import("emit.sig");
pub const as = @import("ppc64_asm.sig");
const Func = ir.Func;
const Scratch = ir.Scratch;
const Error = ir.Error;
const Ty = ir.Ty;
const V = ir.V;
const B = ir.B;
const M = as.M;
const none = ir.none;
const Place = emit.Place;

const vec = as.vec;
const sp = as.sp;
/// No value lives in these. t0 breaks copy cycles, holds what one instruction hands to the next
/// and is lost by `sym`; as a base it means nothing at all. t1 holds constants and the target of
/// an indirect call; t2 far addresses.
const t0 = 0;
const t1 = 12;
const t2 = 11;
/// The stack pointer the caller had, in a function whose own one is far below it or aligned.
const fp = 31;
const v0 = vec;
/// `Unwind`'s number for the link register.
pub const lr = 64;

pub const Config = struct {
    /// Registers a function must give back as it found them: r14-r31 and f14-f31.
    saved_gp: u32 = 0xffff_c000,
    saved_sse: u32 = 0xffff_c000,
    /// Registers of 32 bits. `Func.ptr` says the same.
    ppc32: bool = false,
    /// What the processor has, see `as.Ext`. An instruction that is missing is `error.Unsupported`.
    f: bool = true,
    fsqrt: bool = false,
    fprnd: bool = false,
    fpcvt: bool = false,
    direct: bool = false,
    isel: bool = false,
    popcnt: bool = false,
    part: bool = false,
    ldbrx: bool = false,
    p9: bool = false,
    /// 64 bits: the address of a function is that of a description, with the address of the code, the table of
    /// contents and a word for other languages; and every call leaves room for eight arguments in memory.
    elfv1: bool = false,
    /// A frame, with the link register saved, even where nothing needs it.
    frame: bool = false,
    /// Nothing but the body: no frame, no return, every register as it comes. A body that needs
    /// more is `error.Unsupported`.
    naked: bool = false,
    /// A large frame touches every page of the stack in turn, so that a full one is noticed.
    probe: bool = false,

    fn has(c: Config, x: as.Ext) bool {
        return switch (x) {
            .i => true,
            .x64 => !c.ppc32,
            inline else => |t| @field(c, @tagName(t)),
        };
    }
    /// Bytes from the stack pointer to the arguments on the stack.
    pub fn header(c: Config) u32 {
        return if (c.ppc32) 8 else if (c.elfv1) 48 else 32;
    }
    /// Where a caller keeps its table of contents.
    fn table(c: Config) i64 {
        return if (c.elfv1) 40 else 24;
    }
    /// Where a function saves the link register, from the stack pointer of its caller.
    fn link(c: Config) i64 {
        return if (c.ppc32) 4 else 16;
    }
};
const Conf = Config;

/// ISA 2.07, the least that Linux wants for little-endian.
pub const power8: Config = .{ .fsqrt = true, .fprnd = true, .fpcvt = true, .direct = true, .isel = true, .popcnt = true, .part = true, .ldbrx = true };

/// Everything after the machine-independent passes (and split64.sig). `sink` has label(block),
/// inst(M) and frame(Unwind.Op).
pub fn generate(f: *Func, s: *Scratch, conf: Config, sink: anytype) !void {
    if (conf.ppc32 != (f.ptr == .i32)) return error.Unsupported;
    try select(f, s, conf);
    const r = try ra.For(Target).run(f, s, conf);
    try run(f, s, conf, &r, sink);
}

/// What the allocator asks.
pub const Target = struct {
    pub const Config = Conf;
    pub const regs = 64;
    pub const vec = as.vec;
    /// The temporaries, the stack, the table of contents, the thread, the frame.
    pub const fixed = [_]u8{ t0, sp, as.toc, t2, t1, as.tp, fp, v0 };

    pub fn allowed(_: u32, ty: Ty) bool {
        return !ty.isVec();
    }
    pub fn costly(_: usize) bool {
        return false;
    }
    /// Operands read after the result's register has been written.
    pub fn isLate(f: *const Func, v: V, _: u32, _: Conf) bool {
        return switch (f.insts[v].op) {
            .cas, .swap, .fetchadd => true,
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
            .store => k == 2 and as.fits16(d.imm),
            .sub => k == 0 and as.fits16(d.imm),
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
                switch (i.op) {
                    .copy, .trunc, .bitcast, .fpext => both(r, v, i.a, w),
                    .selcc => {
                        both(r, v, i.b, w * 0.5);
                        both(r, v, i.c, w * 0.5);
                    },
                    .memcpy, .memmove, .memset => return error.Unsupported,
                    else => {},
                }
            }
        }
    }
    fn both(r: *ra.Ra, v: V, x: V, w: f32) void {
        if (r.f.insts[v].ty.isSse() != r.f.insts[x].ty.isSse()) return;
        r.addTie(v, x, 0, w);
        r.addTie(x, v, 0, w);
    }
};

// Selection.

pub fn select(f: *Func, s: *Scratch, conf: Config) Error!void {
    const mark = s.pos;
    defer s.pos = mark;
    try sel.prepare(f);
    try legal(f, conf);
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
            try lower(f, v, uses, conf);
            v = f.insts[v].prev;
        }
    }
    @memset(uses, 0);
    sel.count(f, uses);
    // Blocks backwards: a user is gone before what it used is looked at.
    var ri = f.nr;
    while (ri > 0) {
        ri -= 1;
        var v = f.blocks[f.rpo[ri]].last;
        while (v != none) {
            const i = &f.insts[v];
            var pv = i.prev;
            if (uses[v] == 0 and (i.op.isPure() or i.op == .setcc or i.op == .selcc or i.op == .copy or (i.op == .load and !i.flags.@"volatile"))) {
                const flags = i.op == .selcc;
                sel.drop(f, v, uses);
                // Those in front of it were for nobody else.
                if (flags) {
                    const x = pv;
                    pv = f.insts[x].prev;
                    sel.drop(f, x, uses);
                }
            }
            v = pv;
        }
    }
    // Stack addresses wanted in a register.
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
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
                // Not between flags and their user.
                const pv = f.insts[at].prev;
                if (pv != none) switch (f.insts[pv].op) {
                    .cmpf, .testf, .fcmpf => at = pv,
                    else => {},
                };
                const x = p.*;
                const c = try f.make(.{ .op = .lea, .ty = f.ptr, .a = x });
                f.linkBefore(at, c);
                f.operand(v, k).?.* = c;
            }
        }
    }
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
    fn con(k: *Known, f: *Func, at: V, ty: Ty, x: i64) Error!V {
        return k.get(f, at, .{ .op = .iconst, .ty = ty, .imm = ir.signExtend(x, ty.bits()), .flags = .{ .mark = true } });
    }
    /// a + x, an address.
    fn plus(k: *Known, f: *Func, at: V, a: V, x: i64) Error!V {
        if (addable(x, f.ptr)) return k.get(f, at, .{ .op = .add, .ty = f.ptr, .a = a, .imm = x });
        return k.get(f, at, .{ .op = .add, .ty = f.ptr, .a = a, .b = try k.con(f, at, f.ptr, x) });
    }
};

/// `x` is this many ones at the bottom.
fn ones(x: i64) ?u6 {
    const n = @ctz(~x);
    return if (n > 0 and n < 64 and x == (@as(i64, 1) << @intCast(n)) -% 1) @intCast(n) else null;
}
/// Two instructions add it.
fn addable(x: i64, ty: Ty) bool {
    return ty != .i64 or as.fits16(as.upper(x));
}
/// The one instruction that keeps the bits of `x` and clears the others of a value of type `ty`,
/// without its registers. Above 32 bits an i32 may keep anything.
fn mask(x: i64, ty: Ty) ?M {
    const u: u64 = @bitCast(if (ty == .i64) x else ir.zeroExtend(x, 32));
    if (u == 0) return null;
    if (u >> 32 == 0) {
        const w: u32 = @intCast(u);
        const lo: u32 = @ctz(w);
        const hi: u32 = 31 - @as(u32, @clz(w));
        if (hi - lo + 1 == @popCount(w)) return .{ .op = .rlwinm, .imm = as.mask32(0, 31 - hi, 31 - lo) };
        if (ty == .i64) return null;
        // All but a run in the middle.
        const n = ~w;
        const nlo: u32 = @ctz(n);
        const nhi: u32 = 31 - @as(u32, @clz(n));
        if (nhi - nlo + 1 == @popCount(n)) return .{ .op = .rlwinm, .imm = as.mask32(0, 32 - nlo, 30 - nhi) };
        return null;
    }
    if (ones(x)) |n| return .{ .op = .rldicl, .imm = as.mask64(0, 64 - @as(u32, n)) };
    if (ones(~x)) |n| return .{ .op = .rldicr, .imm = as.mask64(0, 63 - @as(u32, n)) };
    return null;
}
/// `and` has it as a constant; `x` without a sign for types below 64 bits.
fn maskable(x: i64, ty: Ty) bool {
    return mask(x, ty) != null or as.fitsU16(x) or (x & 0xffff == 0 and as.fitsU16(x >> 16));
}
/// A comparison has it.
fn comparable(cc: ir.Cc, x: i64) bool {
    return switch (cc) {
        .eq, .ne => as.fits16(x) or as.fitsU16(x),
        .slt, .sle, .sgt, .sge => as.fits16(x),
        .ult, .ule, .ugt, .uge => as.fitsU16(x),
    };
}

/// Every address and constant becomes one an instruction can hold, and what the processor
/// does not have becomes what it has.
fn legal(f: *Func, conf: Config) Error!void {
    for (f.rpo[0..f.nr]) |b| {
        var known: Known = .{};
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.ty.isVec() or (conf.ppc32 and i.ty == .i64)) return error.Unsupported;
            const imm = i.b == none and i.ty.isInt();
            switch (i.op) {
                .iconst => if (i.ty.isInt()) {
                    if (!as.fits16(i.imm)) i.flags.mark = true;
                } else if (!conf.direct) try floating(f, v, &known, conf),
                .load, .store => try address(f, v, &known),
                .lea => {
                    if (i.b != none and f.insts[i.a].op == .slot) {
                        const a = try known.get(f, v, .{ .op = .lea, .ty = f.ptr, .a = i.a });
                        f.insts[v].a = a;
                    }
                    const j = f.insts[v];
                    if (addable(j.imm, j.ty) or f.insts[j.a].op == .slot) continue;
                    const c = try known.con(f, v, j.ty, j.imm);
                    f.insts[v].imm = 0;
                    if (j.b == none) {
                        f.insts[v].b = c;
                        f.insts[v].scale = 0;
                    } else {
                        const a = try known.get(f, v, .{ .op = .add, .ty = j.ty, .a = j.a, .b = c });
                        f.insts[v].a = a;
                    }
                },
                .add, .sub => if (imm) {
                    if (i.op == .sub) {
                        i.op = .add;
                        i.imm = ir.signExtend(0 -% i.imm, i.ty.bits());
                    }
                    if (addable(i.imm, i.ty)) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .icmp => if (imm) {
                    if (i.ty.size() < 4) i.imm = if (i.cc.isSigned()) ir.signExtend(i.imm, i.ty.bits()) else ir.zeroExtend(i.imm, i.ty.bits());
                    if (comparable(i.cc, i.imm)) continue;
                    const ty: Ty = i.ty;
                    const c = try known.con(f, v, if (ty.size() < 4) .i32 else ty, i.imm);
                    f.insts[v].b = c;
                },
                .@"and", .@"or", .xor => {
                    if (!imm) {
                        // Too wide to have become part of the instruction before.
                        const n = f.constOf(i.b) orelse continue;
                        if (i.op != .@"and" or mask(n, i.ty) == null) continue;
                        i.b = none;
                        i.imm = if (i.ty == .i64) n else ir.zeroExtend(n, i.ty.bits());
                        continue;
                    }
                    const n = ir.signExtend(i.imm, i.ty.bits());
                    // Whatever comes to lie above a narrow value does not matter.
                    if (i.ty != .i64) i.imm = ir.zeroExtend(i.imm, i.ty.bits());
                    if (i.op == .xor and n == -1) {
                        i.op = .not;
                        i.imm = 0;
                        continue;
                    }
                    if (if (i.op == .@"and") maskable(i.imm, i.ty) else i.imm >> 32 == 0) continue;
                    const c = try known.con(f, v, i.ty, n);
                    f.insts[v].b = c;
                    f.insts[v].imm = 0;
                },
                .mul => if (imm and !as.fits16(i.imm)) {
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .mulhu, .mulhs, .udiv, .sdiv => if (imm) {
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .urem, .srem => {
                    if (imm) {
                        const c = try known.con(f, v, i.ty, i.imm);
                        f.insts[v].b = c;
                    }
                    if (conf.p9) continue;
                    const j = f.insts[v];
                    const q = try f.before(v, .{ .op = if (j.op == .urem) .udiv else .sdiv, .ty = j.ty, .a = j.a, .b = j.b });
                    const m = try f.before(v, .{ .op = .mul, .ty = j.ty, .a = q, .b = j.b });
                    f.insts[v].op = .sub;
                    f.insts[v].b = m;
                },
                .popcnt => {
                    if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    if (!conf.popcnt) try bits(f, v, &known);
                },
                .clz => if (i.ty != .i32 and i.ty != .i64) return error.Unsupported,
                .ctz => {
                    if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    if (conf.p9) continue;
                    // The zeros at the bottom as ones: how many there are is the width less those above.
                    const j = f.insts[v];
                    const less = try f.before(v, .{ .op = .add, .ty = j.ty, .a = j.a, .imm = -1 });
                    const low = try f.before(v, .{ .op = .@"and", .ty = j.ty, .a = less, .b = j.a, .scale = 1 });
                    const n = try f.before(v, .{ .op = .clz, .ty = j.ty, .a = low });
                    const w = try f.before(v, .{ .op = .iconst, .ty = j.ty, .imm = j.ty.bits() });
                    const k = &f.insts[v];
                    k.op = .sub;
                    k.a = w;
                    k.b = n;
                },
                .bswap => if (i.ty == .i8) return error.Unsupported,
                .sitofp, .fptosi, .bitcast => try convert(f, v, &known, conf),
                else => {},
            }
        }
    }
}
/// How many bits are set, by shifts and masks.
fn bits(f: *Func, v: V, known: *Known) Error!void {
    const Make = struct {
        f: *Func,
        v: V,
        ty: Ty,
        k: *Known,
        fn two(m: @This(), op: ir.Op, a: V, b: V) Error!V {
            return m.f.before(m.v, .{ .op = op, .ty = m.ty, .a = a, .b = b });
        }
        fn by(m: @This(), op: ir.Op, a: V, n: i64) Error!V {
            return m.f.before(m.v, .{ .op = op, .ty = m.ty, .a = a, .imm = n });
        }
        /// The byte `x` in every place.
        fn all(m: @This(), x: u64) Error!V {
            return m.k.con(m.f, m.v, m.ty, @bitCast(x));
        }
    };
    const i = f.insts[v];
    const m: Make = .{ .f = f, .v = v, .ty = i.ty, .k = known };
    const m1 = try m.all(0x5555_5555_5555_5555);
    const m2 = try m.all(0x3333_3333_3333_3333);
    const m4 = try m.all(0x0f0f_0f0f_0f0f_0f0f);
    const h = try m.all(0x0101_0101_0101_0101);
    var x = try m.two(.sub, i.a, try m.two(.@"and", try m.by(.shr, i.a, 1), m1));
    x = try m.two(.add, try m.two(.@"and", x, m2), try m.two(.@"and", try m.by(.shr, x, 2), m2));
    x = try m.two(.@"and", try m.two(.add, x, try m.by(.shr, x, 4)), m4);
    x = try m.two(.mul, x, h);
    const j = &f.insts[v];
    j.op = .shr;
    j.a = x;
    j.b = none;
    j.imm = i.ty.bits() - 8;
}
/// A register and 16 bits, or two registers.
fn address(f: *Func, v: V, known: *Known) Error!void {
    const i = f.insts[v];
    var a = i.a;
    var off = i.imm;
    var index = i.b;
    if (index != none) {
        if (f.insts[a].op == .slot) {
            a = try known.get(f, v, .{ .op = .lea, .ty = f.ptr, .a = a, .imm = off });
            off = 0;
        }
        if (i.scale != 0) index = try known.get(f, v, .{ .op = .shl, .ty = f.ptr, .a = index, .imm = i.scale });
        if (off != 0) {
            a = try known.get(f, v, .{ .op = .add, .ty = f.ptr, .a = a, .b = index });
            index = none;
        }
    }
    if (f.insts[a].op != .slot and !as.fits16(off)) {
        // The upper part once for all that are near each other.
        const lo = ir.signExtend(off, 16);
        a = try known.plus(f, v, a, ir.signExtend(off -% lo, f.ptr.bits()));
        off = lo;
    }
    const j = &f.insts[v];
    j.a = a;
    j.b = index;
    j.scale = 0;
    j.imm = off;
}
/// Memory for a value on its way from one kind of register to the other.
fn room(f: *Func, v: V) Error!V {
    return f.before(v, .{ .op = .slot, .ty = f.ptr, .aux = try f.newSlot(8, 3) });
}
fn put(f: *Func, v: V, a: V, off: i64, ty: Ty, x: V) Error!void {
    _ = try f.before(v, .{ .op = .store, .ty = ty, .a = a, .c = x, .imm = off });
}
/// `v` reads this from now on.
fn fetch(f: *Func, v: V, a: V, off: i64) void {
    const i = &f.insts[v];
    i.op = .load;
    i.from = .void;
    i.a = a;
    i.b = none;
    i.c = none;
    i.scale = 0;
    i.imm = off;
    i.flags = .{};
}
/// The bits of a constant, through memory.
fn floating(f: *Func, v: V, known: *Known, conf: Config) Error!void {
    if (!conf.f) return error.Unsupported;
    const i = f.insts[v];
    const a = try room(f, v);
    if (i.ty == .f64 and conf.ppc32) {
        const first: i64 = if (f.big) 32 else 0;
        try put(f, v, a, 0, .i32, try known.con(f, v, .i32, i.imm >> @intCast(first)));
        try put(f, v, a, 4, .i32, try known.con(f, v, .i32, i.imm >> @intCast(32 - first)));
    } else {
        const it = Ty.int(i.ty.size());
        try put(f, v, a, 0, it, try known.con(f, v, it, i.imm));
    }
    fetch(f, v, a, 0);
}
/// Between integers and floats. Where no instruction moves from one kind of register to the other
/// it goes through memory: then `sitofp` has the integer in a floating-point register already, as
/// an operand of type f64, and `fptosi` of type f64 leaves it in one (`scale` 1: 32 bits of it).
fn convert(f: *Func, v: V, known: *Known, conf: Config) Error!void {
    const i = f.insts[v];
    switch (i.op) {
        .bitcast => {
            if (i.ty.isSse() == i.from.isSse() or conf.direct) return;
            if (i.ty.size() != i.from.size() or i.ty.size() < 4) return error.Unsupported;
            const a = try room(f, v);
            try put(f, v, a, 0, i.from, i.a);
            fetch(f, v, a, 0);
        },
        .sitofp => {
            if (i.from != .i32 and i.from != .i64) return error.Unsupported;
            if (conf.ppc32) {
                // The number behind the point of 2^52 + 2^31.
                const a = try room(f, v);
                const high: i64 = 0x4330_0000;
                const low: i64 = if (f.big) 4 else 0;
                try put(f, v, a, 4 - low, .i32, try known.con(f, v, .i32, high));
                try put(f, v, a, low, .i32, try f.before(v, .{ .op = .xor, .ty = .i32, .a = i.a, .imm = 0x8000_0000 }));
                const x = try f.before(v, .{ .op = .load, .ty = .f64, .a = a });
                const y = try f.before(v, .{ .op = .iconst, .ty = .f64, .imm = 0x4330_0000_8000_0000 });
                try floating(f, y, known, conf);
                const j = &f.insts[v];
                if (i.ty == .f32) {
                    const w = try f.before(v, .{ .op = .fsub, .ty = .f64, .a = x, .b = y });
                    const k = &f.insts[v];
                    k.op = .fptrunc;
                    k.from = .f64;
                    k.a = w;
                    return;
                }
                j.op = .fsub;
                j.from = .void;
                j.a = x;
                j.b = y;
                return;
            }
            var x = i.a;
            if (i.from == .i64 and i.ty == .f32 and !conf.fpcvt) {
                // By way of an f64, which would round first. Past 2^53 the last 11 bits only say
                // whether there is something under the bits an f32 keeps: bit 11 can say that too.
                const low = try f.before(v, .{ .op = .@"and", .ty = .i64, .a = x, .imm = 0x7ff });
                const more = try f.before(v, .{ .op = .add, .ty = .i64, .a = low, .imm = 0x7ff });
                const some = try f.before(v, .{ .op = .@"and", .ty = .i64, .a = more, .imm = 0x800 });
                const top = try f.before(v, .{ .op = .@"and", .ty = .i64, .a = x, .imm = ~@as(i64, 0x7ff) });
                const sticky = try f.before(v, .{ .op = .@"or", .ty = .i64, .a = top, .b = some });
                const moved = try f.before(v, .{ .op = .add, .ty = .i64, .a = x, .b = try known.con(f, v, .i64, 1 << 53) });
                const small = try f.before(v, .{ .op = .icmp, .ty = .i64, .cc = .ult, .a = moved, .b = try known.con(f, v, .i64, 1 << 54) });
                x = try f.before(v, .{ .op = .select, .ty = .i64, .a = small, .b = x, .c = sticky });
                f.insts[v].a = x;
            }
            if (conf.direct) return;
            if (i.from == .i32) x = try f.before(v, .{ .op = .sext, .ty = .i64, .from = .i32, .a = x });
            const a = try room(f, v);
            try put(f, v, a, 0, .i64, x);
            const raw = try f.before(v, .{ .op = .load, .ty = .f64, .a = a });
            f.insts[v].a = raw;
            f.insts[v].from = .i64;
        },
        else => {
            if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
            if (conf.direct) return;
            const word = i.ty == .i32;
            const raw = try f.before(v, .{ .op = .fptosi, .ty = .f64, .from = i.from, .a = i.a, .scale = @intFromBool(word) });
            const a = try room(f, v);
            try put(f, v, a, 0, .f64, raw);
            fetch(f, v, a, if (word and f.big) 4 else 0);
        },
    }
}

/// Nothing but zeros above the bits of this narrow value, up to bit 31.
fn clean(f: *const Func, v: V, depth: u32) bool {
    const i = &f.insts[v];
    if (depth == 0) return false;
    return switch (i.op) {
        .load => !(i.from != .void and i.flags.nsw),
        .icmp, .fcmp, .setcc => true,
        .zext => true,
        .iconst => i.imm >= 0,
        .@"and" => (if (i.b == none) i.imm >= 0 else i.scale == 0 and clean(f, i.b, depth - 1)) or clean(f, i.a, depth - 1),
        .@"or", .xor => (if (i.b == none) i.imm >= 0 else i.scale == 0 and clean(f, i.b, depth - 1)) and clean(f, i.a, depth - 1),
        .select, .selcc => clean(f, i.b, depth - 1) and clean(f, i.c, depth - 1),
        .copy => clean(f, i.a, depth - 1),
        else => false,
    };
}
/// The instruction behind this i32 leaves zeros in the upper half of its register, as those that
/// turn bits around and those that load do.
fn short(f: *const Func, v: V, depth: u32) bool {
    const i = &f.insts[v];
    if (depth == 0 or i.ty != .i32) return i.op == .setcc;
    return switch (i.op) {
        .setcc => true,
        .load => !i.flags.nsw,
        .shl, .shr => i.b != none or i.imm & 31 != 0,
        .zext => true,
        .iconst => i.imm >= 0,
        .@"and" => if (i.b == none) maskable(i.imm, .i64) else i.scale == 0 and (short(f, i.a, depth - 1) or short(f, i.b, depth - 1)),
        .@"or", .xor => short(f, i.a, depth - 1) and (i.b == none or (i.scale == 0 and short(f, i.b, depth - 1))),
        .clz => true,
        .copy => short(f, i.a, depth - 1),
        else => false,
    };
}

/// `x`, an operand of type `ty`, as 32 bits or more that are all its own.
fn wide(f: *Func, at: V, x: V, ty: Ty, signed: bool, uses: []u32) Error!V {
    if (ty.size() >= 4) return x;
    if (f.constOf(x)) |k| if (k == if (signed) ir.signExtend(k, ty.bits()) else ir.zeroExtend(k, ty.bits())) return x;
    if (!signed and clean(f, x, 4)) return x;
    const e = try f.before(at, .{ .op = if (signed) .sext else .zext, .ty = .i32, .from = ty, .a = x });
    uses[e] = 1;
    return e;
}

/// A comparison of two registers (b `none`: with imm) of type `from`. a `none`: the flags of the
/// `testf` in front.
const Cond = struct { cc: ir.Cc, from: Ty, a: V = none, b: V = none, imm: i64 = 0 };

/// What condition `c` asks, computed in front of `at`. `at` is `c` itself when the condition is
/// wanted as a value.
fn condition(f: *Func, at: V, c: V, uses: []u32) Error!Cond {
    const d = f.insts[c];
    if (d.op == .icmp and d.ty.isInt()) {
        if (at != c) {
            sel.release(f, c, uses);
            if (d.b == none and d.imm == 0 and (d.cc == .eq or d.cc == .ne)) {
                const e = f.insts[d.a];
                if (e.op == .@"and" and e.ty == d.ty and e.scale == 0 and (e.b == none or e.ty.size() >= 4)) {
                    sel.release(f, d.a, uses);
                    _ = try f.before(at, .{ .op = .testf, .ty = e.ty, .a = e.a, .b = e.b, .imm = e.imm });
                    return .{ .cc = d.cc, .from = .i32 };
                }
            }
        }
        const a = try wide(f, at, d.a, d.ty, d.cc.isSigned(), uses);
        const b = if (d.b == none) none else if (d.b == d.a) a else try wide(f, at, d.b, d.ty, d.cc.isSigned(), uses);
        if (d.b != none and d.b == d.a and a != d.a) {
            // One user in place of two.
            uses[d.a] -= 1;
            uses[a] = 2;
        }
        return .{ .cc = d.cc, .from = if (d.ty.size() < 4) .i32 else d.ty, .a = a, .b = b, .imm = d.imm };
    }
    if (d.op == .fcmp and !d.ty.isVec()) {
        if (at != c) sel.release(f, c, uses);
        return .{ .cc = d.cc, .from = d.ty, .a = d.a, .b = d.b };
    }
    if (clean(f, c, 4)) return .{ .cc = .ne, .from = .i32, .a = c };
    _ = try f.before(at, .{ .op = .testf, .ty = .i32, .a = c, .imm = 0xff });
    return .{ .cc = .ne, .from = .i32 };
}

fn lower(f: *Func, v: V, uses: []u32, conf: Config) Error!void {
    const i = &f.insts[v];
    switch (i.op) {
        .cbr => {
            const c = try condition(f, v, i.a, uses);
            const j = &f.insts[v];
            j.op = .brcc;
            j.cc = c.cc;
            j.from = c.from;
            j.a = c.a;
            j.b = c.b;
            j.imm = c.imm;
        },
        .select => {
            const c = try condition(f, v, i.a, uses);
            if (c.a != none) _ = try f.before(v, .{ .op = if (c.from.isSse()) .fcmpf else .cmpf, .ty = c.from, .cc = c.cc, .a = c.a, .b = c.b, .imm = c.imm });
            const j = &f.insts[v];
            j.op = .selcc;
            j.cc = c.cc;
            j.from = c.from;
            j.a = none;
        },
        .icmp, .fcmp => {
            if (uses[v] == 0) return;
            if (i.ty.isVec() or (i.op == .icmp and !i.ty.isInt())) return error.Unsupported;
            const c = try condition(f, v, v, uses);
            const j = &f.insts[v];
            j.op = .setcc;
            j.ty = .i8;
            j.cc = c.cc;
            j.from = c.from;
            j.a = c.a;
            j.b = c.b;
            j.imm = c.imm;
        },
        .@"and", .@"or", .xor => {
            if (i.scale != 0) return;
            if (i.op == .@"or" and turn(f, v, uses)) return;
            if (i.op == .@"and" and i.b == none) return part(f, v, uses);
            if (i.op == .xor or i.b == none or i.a == i.b) return;
            for ([_][2]V{ .{ i.b, i.a }, .{ i.a, i.b } }) |p| {
                const d = f.insts[p[0]];
                if (uses[p[0]] != 1 or d.ty != i.ty or d.op != .not) continue;
                i.a = p[1];
                i.b = d.a;
                i.scale = 1; // the other way around
                f.remove(p[0]);
                break;
            }
        },
        .zext, .sext => if (i.ty.isInt()) {
            const d = f.insts[i.a];
            if (sel.foldableLoad(f, i.a, v, uses) and d.from == .void and d.ty == i.from and d.cc == .eq) {
                const old = i.a;
                const signed = i.op == .sext;
                i.op = .load;
                i.from = d.ty;
                i.a = d.a;
                i.b = d.b;
                i.scale = d.scale;
                i.imm = d.imm;
                i.flags = d.flags;
                i.flags.nsw = signed;
                f.remove(old);
            }
        },
        // Loads and stores of the bytes the other way around.
        .bswap => if (i.ty != .i64 or conf.ldbrx) {
            const d = f.insts[i.a];
            if (sel.foldableLoad(f, i.a, v, uses) and d.from == .void and d.ty == i.ty and d.cc == .eq) {
                const old = i.a;
                i.op = .load;
                i.from = .void;
                i.cc = .ne;
                i.a = d.a;
                i.b = d.b;
                i.scale = d.scale;
                i.imm = d.imm;
                i.flags = d.flags;
                f.remove(old);
            }
        },
        .store => {
            const d = f.insts[i.c];
            if (d.op != .bswap or d.ty != i.ty or uses[i.c] != 1 or (i.ty == .i64 and !conf.ldbrx)) return;
            const old = i.c;
            i.cc = .ne;
            i.c = d.a;
            f.remove(old);
        },
        else => {},
    }
}
/// (x >> n) & ones: some bits from the middle.
fn part(f: *Func, v: V, uses: []u32) void {
    const i = &f.insts[v];
    const n = ones(i.imm) orelse return;
    const d = f.insts[i.a];
    // Below the sign, so that the kind of shift does not matter.
    if ((d.op != .shr and d.op != .sar) or d.b != none or d.ty != i.ty or d.ty.size() < 4) return;
    if (uses[i.a] != 1 or d.imm <= 0 or d.imm + n > i.ty.bits() - 1) return;
    const old = i.a;
    i.op = .extr;
    i.a = d.a;
    i.imm = d.imm;
    i.scale = n;
    f.remove(old);
}
/// (x << n) | (x >> (bits - n)) turns the bits around.
fn turn(f: *Func, v: V, uses: []u32) bool {
    const i = &f.insts[v];
    if (i.b == none or (i.ty != .i32 and i.ty != .i64)) return false;
    for ([_][2]V{ .{ i.a, i.b }, .{ i.b, i.a } }) |p| {
        const l = f.insts[p[0]];
        const r = f.insts[p[1]];
        if (l.op != .shl or r.op != .shr or l.b != none or r.b != none or l.ty != i.ty or r.ty != i.ty) continue;
        if (uses[p[0]] != 1 or uses[p[1]] != 1 or l.a != r.a or l.imm <= 0 or r.imm <= 0 or l.imm + r.imm != i.ty.bits()) continue;
        i.op = .extr;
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

// Output.

/// An f32 in the form of an f64, bit for bit.
fn doubled(x: u32) i64 {
    const sign = @as(u64, x >> 31) << 63;
    const more = @as(u64, x & 0x7f_ffff) << 29;
    if ((x >> 23) & 0xff == 0xff) return @bitCast(sign | (@as(u64, 0x7ff) << 52) | more);
    return @bitCast(@as(f64, @as(f32, @bitCast(x))));
}
/// Loads leave zeros above, except those with a sign; there is none of these for a byte.
fn loadOp(ty: Ty, signed: bool) Error!as.Op {
    return switch (ty) {
        .i8 => .lbz,
        .i16 => if (signed) .lha else .lhz,
        .i32 => if (signed) .lwa else .lwz,
        .i64 => .ld,
        .f32 => .lfs,
        .f64 => .lfd,
        else => error.Unsupported,
    };
}
fn storeOp(ty: Ty) Error!as.Op {
    return switch (ty) {
        .i8 => .stb,
        .i16 => .sth,
        .i32 => .stw,
        .i64 => .std,
        .f32 => .stfs,
        .f64 => .stfd,
        else => error.Unsupported,
    };
}
/// The same with an index instead of a constant.
fn indexed(op: as.Op) Error!as.Op {
    return switch (op) {
        .lbz => .lbzx,
        .lhz => .lhzx,
        .lha => .lhax,
        .lwz => .lwzx,
        .lwa => .lwax,
        .ld => .ldx,
        .lfs => .lfsx,
        .lfd => .lfdx,
        .stb => .stbx,
        .sth => .sthx,
        .stw => .stwx,
        .std => .stdx,
        .stfs => .stfsx,
        .stfd => .stfdx,
        else => error.Unsupported,
    };
}
/// The bytes the other way around; always with an index.
fn reversed(op: as.Op) Error!as.Op {
    return switch (op) {
        .lhz => .lhbrx,
        .lwz => .lwbrx,
        .ld => .ldbrx,
        .sth => .sthbrx,
        .stw => .stwbrx,
        .std => .stdbrx,
        else => error.Unsupported,
    };
}
fn stores(op: as.Op) bool {
    return switch (as.info(op).f) {
        .st, .st4, .sx => true,
        else => false,
    };
}

/// How to find the way back up the stack from any instruction.
pub const Unwind = struct {
    /// The index of the instruction; `Code.at` has its place.
    at: u32,
    op: Op,

    pub const Op = union(enum) {
        /// The stack pointer the caller had is this register plus `off`.
        cfa: struct { reg: u8, off: i64 },
        /// The caller's `reg` (`lr`: the return address) is in memory, `off` behind that stack pointer.
        saved: struct { reg: u8, off: i64 },
        restored: u8,
        /// Keep all this, and go back to it: behind a return that is not the end.
        remember,
        recall,
    };
};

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
        /// Of the whole frame; 0: there is none.
        size: i64,
        saved: []const u8,
        /// The link register is saved.
        record: bool,
        /// The frame is aligned, or too large for a constant: r31 has the caller's stack pointer.
        far: bool,
        realign: u32,
        /// The copies being made give t0 a value: inline assembly has an operand there.
        low: bool = false,

        fn out(e: *Self, m0: M) !void {
            if (!e.conf.has(as.info(m0.op).x)) return error.Unsupported;
            var m = m0;
            m.loc = e.loc;
            try e.sink.inst(m);
        }
        fn reg(e: *Self, v: V) Error!u8 {
            if (v == none) return error.Unsupported;
            const g = e.r.reg[v];
            if (g == ra.no_reg) return error.Unsupported;
            return g;
        }
        fn three(e: *Self, op: as.Op, d: u8, a: u8, b: u8) !void {
            try e.out(.{ .op = op, .d = d, .a = a, .b = b });
        }
        fn two(e: *Self, op: as.Op, d: u8, a: u8) !void {
            try e.out(.{ .op = op, .d = d, .a = a });
        }
        /// The next jump goes to the function whose address is in `t1`.
        fn aim(e: *Self) !void {
            if (!e.conf.elfv1) return e.two(.mtctr, 0, t1);
            try e.access(.ld, t0, t1, 0);
            try e.two(.mtctr, 0, t0);
            try e.access(.ld, t2, t1, 16);
            try e.access(.ld, as.toc, t1, 8);
        }
        fn imm(e: *Self, op: as.Op, d: u8, a: u8, x: i64) !void {
            try e.out(.{ .op = op, .d = d, .a = a, .imm = x });
        }
        /// A branch over the next `n - 1` instructions, or back, if bit `x` of cr0 is `set`.
        fn skip(e: *Self, x: u8, set: bool, n: i64) !void {
            try e.out(.{ .op = if (set) .bt else .bf, .a = x, .imm = n });
        }
        fn slotMem(e: *Self, slot: u32, off: i64) emit.Mem {
            return .{ .base = sp, .disp = @intCast(@as(i64, e.f.slots[slot].off) + off) };
        }
        /// `off` from the stack pointer the caller had.
        fn above(e: *Self, off: i64) emit.Mem {
            if (e.far) return .{ .base = fp, .disp = @intCast(off) };
            return .{ .base = sp, .disp = @intCast(e.size + off) };
        }
        fn copy(e: *Self, d: u8, s: u8) !void {
            if (d == s) return;
            if (d >= vec and s >= vec) return e.two(.fmr, d, s);
            if (d >= vec or s >= vec) return error.Unsupported;
            try e.three(.@"or", d, s, s);
        }
        fn whole(e: *Self, ty: Ty) Ty {
            return if (ty.isInt()) e.f.ptr else ty;
        }
        fn movImm(e: *Self, d: u8, x: i64) !void {
            var buf: [as.li_max]M = undefined;
            for (as.li(d, if (e.conf.ppc32) ir.signExtend(x, 32) else x, &buf)) |m| try e.out(m);
        }
        /// d <- a + x; `ty`: how much of the sum counts.
        fn addImm(e: *Self, ty: Ty, d: u8, a: u8, x: i64) !void {
            if (x == 0) return e.copy(d, a);
            if (as.fits16(x)) return e.imm(.addi, d, a, x);
            const hi = if (ty == .i64) as.upper(x) else ir.signExtend(as.upper(x), 16);
            if (as.fits16(hi) and d != t0) {
                try e.imm(.addis, d, a, hi);
                const lo = ir.signExtend(x, 16);
                if (lo != 0) try e.imm(.addi, d, d, lo);
                return;
            }
            if (a == t1) return error.Unsupported;
            try e.movImm(t1, x);
            try e.three(.add, d, a, t1);
        }
        /// `op` between a register (d or b) and [base + off].
        fn access(e: *Self, op: as.Op, x: u8, base: u8, off: i64) !void {
            var a = base;
            var o = off;
            const words = switch (as.info(op).f) {
                .lo4, .st4 => o & 3 != 0,
                else => false,
            };
            if (!as.fits16(o) or words) {
                const lo: i64 = if (words) 0 else ir.signExtend(o, 16);
                try e.addImm(e.f.ptr, t2, a, o - lo);
                a = t2;
                o = lo;
            }
            const s = stores(op);
            try e.out(.{ .op = op, .d = if (s) 0 else x, .b = if (s) x else 0, .a = a, .imm = o });
        }
        fn memory(e: *Self, op: as.Op, x: u8, i: *const ir.Inst) !void {
            const s = stores(op);
            const swapped = i.cc == .ne;
            if (i.b != none) {
                if (i.scale != 0 or i.imm != 0) return error.Unsupported;
                const y = if (swapped) try reversed(op) else try indexed(op);
                return e.out(.{ .op = y, .d = if (s) 0 else x, .b = if (s) x else 0, .a = try e.reg(i.a), .c = try e.reg(i.b) });
            }
            const d = &e.f.insts[i.a];
            const m: emit.Mem = if (d.op == .slot) e.slotMem(d.aux, d.imm + i.imm) else .{ .base = try e.reg(i.a), .disp = @intCast(i.imm) };
            if (!swapped) return e.access(op, x, m.base, m.disp);
            var a = m.base;
            if (m.disp != 0) {
                try e.addImm(e.f.ptr, t2, a, m.disp);
                a = t2;
            }
            try e.out(.{ .op = try reversed(op), .d = if (s) 0 else x, .b = if (s) x else 0, .c = a });
        }

        // Parallel copies.
        pub fn temp(e: *Self, sse: bool) u8 {
            return if (sse) v0 else if (e.low) t1 else t0;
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
                s = .{ .mem = e.slotMem(e.r.slot[v], 0) };
            } else return error.Unsupported;
            try e.push(d, s, e.whole(ty));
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
                    .reg => |s| try e.copy(d, s),
                    .imm => |x| try e.movImm(d, x),
                    .mem => |x| try e.access(try loadOp(m.ty, false), d, x.base, x.disp),
                    .addr => |x| try e.addImm(e.f.ptr, d, x.base, x.disp),
                },
                .mem => |d| switch (m.s) {
                    .reg => |s| try e.access(try storeOp(m.ty), s, d.base, d.disp),
                    .imm => |x| {
                        try e.movImm(t1, x);
                        try e.access(try storeOp(m.ty), t1, d.base, d.disp);
                    },
                    .mem => |x| {
                        const g: u8 = if (m.ty.isSse()) v0 else t1;
                        try e.access(try loadOp(m.ty, false), g, x.base, x.disp);
                        try e.access(try storeOp(m.ty), g, d.base, d.disp);
                    },
                    .addr => |x| {
                        try e.addImm(e.f.ptr, t1, x.base, x.disp);
                        try e.access(try storeOp(m.ty), t1, d.base, d.disp);
                    },
                },
                else => return error.Unsupported,
            }
        }
        fn flush(e: *Self) !void {
            return emit.parallel(e, vec);
        }
        /// (value, location) pairs, those on the stack at `base`. They come first: on their way
        /// they may need the register of an indirect call's target.
        fn places(e: *Self, pairs: []const u32, base: emit.Mem) !void {
            for (0..2) |regs| {
                var k: usize = 0;
                while (k < pairs.len) : (k += 2) {
                    const loc: ir.Loc = @bitCast(pairs[k + 1]);
                    if ((loc.kind == .stack) != (regs == 0)) continue;
                    const to: Place = if (regs == 0)
                        .{ .mem = .{ .base = base.base, .disp = base.disp + @as(i32, @intCast(loc.n)) } }
                    else
                        .{ .reg = ra.regOf(Target, pairs[k + 1]) };
                    try e.move(to, pairs[k], e.f.typeOf(pairs[k]));
                }
                if (regs == 0) try e.flush();
            }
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
                try e.move(p, f.inputs(v)[k], f.insts[v].ty);
            }
        }

        /// For whoever finds the way back up the stack: `Code.unwind`.
        fn frame(e: *Self, op: Unwind.Op) !void {
            if (!e.conf.naked) try e.sink.frame(op);
        }
        /// The saved registers, below the caller's stack pointer, which is `base` + `off`.
        fn saves(e: *Self, save: bool, base: u8, off: i64) !void {
            var o = off;
            for (e.saved) |g| {
                o -= 8;
                const ty: Ty = if (g >= vec) .f64 else e.f.ptr;
                try e.access(if (save) try storeOp(ty) else try loadOp(ty, false), g, base, o);
            }
            o = 0;
            for (e.saved) |g| {
                o -= 8;
                try e.frame(if (save) .{ .saved = .{ .reg = g, .off = o } } else .{ .restored = g });
            }
        }
        /// The return address between its register and the caller's frame, whose stack pointer is
        /// still or again this one's.
        fn link(e: *Self, save: bool) !void {
            if (!e.record) return;
            if (save) {
                try e.two(.mflr, t0, 0);
                try e.access(try storeOp(e.f.ptr), t0, sp, e.conf.link());
                return e.frame(.{ .saved = .{ .reg = lr, .off = e.conf.link() } });
            }
            try e.access(try loadOp(e.f.ptr, false), t0, sp, e.conf.link());
            try e.two(.mtlr, 0, t0);
            try e.frame(.{ .restored = lr });
        }
        fn enter(e: *Self) !void {
            try e.link(true);
            if (e.size == 0) return;
            const x32 = e.conf.ppc32;
            const down: as.Op = if (x32) .stwu else .stdu;
            const probe = e.conf.probe and e.size >= 4096;
            const rest = e.size & 4095;
            if (!e.far and probe) {
                // Every page gets the address of the caller's frame, as the stack pointer's place
                // has it at every moment.
                try e.copy(t2, sp);
                try e.frame(.{ .cfa = .{ .reg = t2, .off = 0 } });
                for (0..@intCast(e.size >> 12)) |_| try e.out(.{ .op = down, .b = t2, .a = sp, .imm = -4096 });
                if (rest != 0) try e.out(.{ .op = down, .b = t2, .a = sp, .imm = -rest });
                try e.frame(.{ .cfa = .{ .reg = sp, .off = e.size } });
                return e.saves(true, sp, e.size);
            }
            if (!e.far) {
                try e.out(.{ .op = down, .b = sp, .a = sp, .imm = -e.size });
                try e.frame(.{ .cfa = .{ .reg = sp, .off = e.size } });
                return e.saves(true, sp, e.size);
            }
            try e.copy(t2, sp);
            try e.frame(.{ .cfa = .{ .reg = t2, .off = 0 } });
            if (probe) {
                try e.movImm(t0, rest - e.size);
                try e.three(.add, t0, sp, t0);
                try e.out(.{ .op = down, .b = t2, .a = sp, .imm = -4096 });
                try e.out(.{ .op = if (x32) .cmplw else .cmpld, .a = sp, .b = t0 });
                try e.skip(as.eq, false, -2);
            }
            const size = if (probe) rest else e.size;
            if (e.realign != 0) {
                // What lies above the multiple as well.
                const n: u32 = @ctz(e.realign);
                try e.imm(.rlwinm, t0, sp, as.mask32(0, 32 - n, 31));
                try e.movImm(t1, -size);
                try e.three(.subf, t0, t0, t1);
            } else try e.movImm(t0, -size);
            try e.out(.{ .op = if (x32) .stwux else .stdux, .b = t2, .a = sp, .c = t0 });
            try e.saves(true, t2, 0);
            try e.copy(fp, t2);
            try e.frame(.{ .cfa = .{ .reg = fp, .off = 0 } });
        }
        /// `last`: the return, or the jump of a tail call.
        fn leave(e: *Self, last: M) !void {
            const some = e.size != 0 or e.record;
            if (some) try e.frame(.remember);
            if (e.far) {
                try e.copy(t2, fp);
                try e.frame(.{ .cfa = .{ .reg = t2, .off = 0 } });
                try e.saves(false, t2, 0);
                try e.copy(sp, t2);
                try e.frame(.{ .cfa = .{ .reg = sp, .off = 0 } });
            } else if (e.size != 0) {
                try e.saves(false, sp, e.size);
                try e.imm(.addi, sp, sp, e.size);
                try e.frame(.{ .cfa = .{ .reg = sp, .off = 0 } });
            }
            try e.link(false);
            try e.out(last);
            if (some) try e.frame(.recall);
        }

        /// cr0 <- a comparison of `a` with `b`, or with x where `b` is null.
        fn compare(e: *Self, ty: Ty, cc: ir.Cc, a: u8, b_: ?u8, x: i64) !void {
            if (ty.isSse()) return e.out(.{ .op = .fcmpu, .a = a, .b = b_ orelse return error.Unsupported });
            const long = ty == .i64;
            const signed = cc.isSigned() or ((cc == .eq or cc == .ne) and (b_ != null or as.fits16(x)));
            const b = b_ orelse {
                const op: as.Op = if (signed) (if (long) .cmpdi else .cmpwi) else if (long) .cmpldi else .cmplwi;
                return e.out(.{ .op = op, .a = a, .imm = x });
            };
            const op: as.Op = if (signed) (if (long) .cmpd else .cmpw) else if (long) .cmpld else .cmplw;
            try e.out(.{ .op = op, .a = a, .b = b });
        }
        const Bit = struct { n: u8, set: bool };
        /// Where cr0 says `cc`. For floats all but `ne` are false for what is not a number.
        fn bit(e: *Self, cc: ir.Cc, ty: Ty) !Bit {
            if (ty.isSse()) switch (cc) {
                .ule, .uge => {
                    try e.three(.cror, as.eq, if (cc == .ule) as.lt else as.gt, as.eq);
                    return .{ .n = as.eq, .set = true };
                },
                .eq, .ne, .ult, .ugt => {},
                else => return error.Unsupported,
            };
            return switch (cc) {
                .eq => .{ .n = as.eq, .set = true },
                .ne => .{ .n = as.eq, .set = false },
                .slt, .ult => .{ .n = as.lt, .set = true },
                .sge, .uge => .{ .n = as.lt, .set = false },
                .sgt, .ugt => .{ .n = as.gt, .set = true },
                .sle, .ule => .{ .n = as.gt, .set = false },
            };
        }
        /// A comparison as 0 or 1 in `d`.
        fn compared(e: *Self, ty: Ty, cc: ir.Cc, d: u8, a: u8, b_: ?u8, x: i64) !void {
            const long = ty == .i64;
            if (!ty.isSse()) switch (cc) {
                .eq, .ne => if (b_ != null or as.fitsU16(x) or as.fits16(0 -% x)) {
                    // 0 if they are the same.
                    var y = a;
                    if (b_) |b| {
                        y = t1;
                        try e.three(.xor, y, a, b);
                    } else if (x != 0) {
                        y = t1;
                        if (as.fitsU16(x)) try e.imm(.xori, y, a, x) else try e.imm(.addi, y, a, 0 -% x);
                    }
                    if (cc == .ne and (long or e.conf.ppc32)) {
                        // The carry says that it was not 0.
                        try e.imm(.addic, t0, y, -1);
                        return e.three(.subfe, d, t0, y);
                    }
                    if (long) {
                        try e.two(.cntlzd, t0, y);
                        try e.imm(.rldicl, d, t0, as.mask64(58, 6));
                    } else {
                        try e.two(.cntlzw, t0, y);
                        try e.imm(.rlwinm, d, t0, as.mask32(27, 5, 31));
                    }
                    if (cc == .ne) try e.imm(.xori, d, d, 1);
                    return;
                },
                .slt, .sge => if (b_ == null and x == 0) {
                    if (long) try e.imm(.rldicl, d, a, as.mask64(1, 63)) else try e.imm(.rlwinm, d, a, as.mask32(1, 31, 31));
                    if (cc == .sge) try e.imm(.xori, d, d, 1);
                    return;
                },
                else => {},
            };
            try e.compare(ty, cc, a, b_, x);
            const t = try e.bit(cc, ty);
            try e.two(.mfocrf, t0, 0);
            try e.imm(.rlwinm, d, t0, as.mask32(@as(u32, t.n) + 1, 31, 31));
            if (!t.set) try e.imm(.xori, d, d, 1);
        }
        /// cr0's `eq` <- nothing of `a` & `b`, or & x where `b` is null.
        fn bitsOf(e: *Self, ty: Ty, a: u8, b_: ?u8, x: i64) !void {
            const zero: as.Op = if (ty == .i64) .cmpdi else .cmpwi;
            if (b_) |b| {
                try e.three(.@"and", t0, a, b);
                return e.out(.{ .op = zero, .a = t0 });
            }
            if (as.fitsU16(x)) return e.imm(.andi_, t0, a, x);
            if (x & 0xffff == 0 and as.fitsU16(x >> 16)) return e.imm(.andis_, t0, a, x >> 16);
            var m = mask(x, ty) orelse return error.Unsupported;
            m.d = t0;
            m.a = a;
            try e.out(m);
            try e.out(.{ .op = zero, .a = t0 });
        }
        fn branch(e: *Self, t: *const ir.Inst, not: bool, to: B) !void {
            if (t.a != none) try e.compare(t.from, t.cc, try e.reg(t.a), if (t.b == none) null else try e.reg(t.b), t.imm);
            const x = try e.bit(t.cc, t.from);
            try e.out(.{ .op = if (x.set != not) .bt else .bf, .a = x.n, .aux = to });
        }
        /// d <- the one or the other operand of `selcc`, by cr0.
        fn choose(e: *Self, v: V, d: u8) !void {
            const f = e.f;
            const i = &f.insts[v];
            const x = try e.bit(i.cc, i.from);
            // Of the bit: set, and not.
            const yes = if (x.set) i.b else i.c;
            const no = if (x.set) i.c else i.b;
            const zero_yes = !i.ty.isSse() and Target.isDirect(f, v, if (x.set) 1 else 2);
            const zero_no = !i.ty.isSse() and Target.isDirect(f, v, if (x.set) 2 else 1);
            if (!i.ty.isSse() and e.conf.isel) {
                if (zero_no) try e.imm(.addi, t0, 0, 0);
                return e.out(.{ .op = .isel, .d = d, .a = if (zero_yes) 0 else try e.reg(yes), .b = if (zero_no) t0 else try e.reg(no), .c = x.n });
            }
            const a: ?u8 = if (zero_yes) null else try e.reg(yes);
            const b: ?u8 = if (zero_no) null else try e.reg(no);
            // Not over the one that is still to be read.
            if (a != null and a.? == d) {
                if (b != null and b.? == d) return;
                try e.skip(x.n, true, 2);
                return if (b) |g| e.copy(d, g) else e.imm(.addi, d, 0, 0);
            }
            if (b) |g| try e.copy(d, g) else try e.imm(.addi, d, 0, 0);
            try e.skip(x.n, false, 2);
            if (a) |g| try e.copy(d, g) else try e.imm(.addi, d, 0, 0);
        }

        /// swap, fetchadd and cas; zeros above the result.
        fn exclusive(e: *Self, v: V) !void {
            const i = &e.f.insts[v];
            const d = e.r.reg[v];
            const a = try e.reg(i.a);
            const c = try e.reg(i.c);
            const n: u32 = i.ty.bits();
            if (i.flags.ordered) try e.out(.{ .op = .sync });
            if (n >= 32 or e.conf.part) {
                const load: as.Op, const store: as.Op = switch (i.ty) {
                    .i8 => .{ .lbarx, .stbcx_ },
                    .i16 => .{ .lharx, .sthcx_ },
                    .i32 => .{ .lwarx, .stwcx_ },
                    .i64 => .{ .ldarx, .stdcx_ },
                    else => return error.Unsupported,
                };
                switch (i.op) {
                    .cas => {
                        var want = c;
                        if (n < 32) {
                            try e.imm(.rlwinm, t0, c, as.mask32(0, 32 - n, 31));
                            want = t0;
                        }
                        try e.two(load, d, a);
                        try e.out(.{ .op = if (n == 64) .cmpd else .cmpw, .a = d, .b = want });
                        try e.skip(as.eq, false, 3);
                        try e.out(.{ .op = store, .b = try e.reg(i.b), .a = a });
                        try e.skip(as.eq, false, -4);
                    },
                    .swap => {
                        try e.two(load, d, a);
                        try e.out(.{ .op = store, .b = c, .a = a });
                        try e.skip(as.eq, false, -2);
                    },
                    else => {
                        try e.two(load, d, a);
                        try e.three(.add, t0, d, c);
                        try e.out(.{ .op = store, .b = t0, .a = a });
                        try e.skip(as.eq, false, -3);
                    },
                }
                return e.after(i);
            }
            // The word around it, and how far up it sits there.
            if (e.conf.ppc32) try e.imm(.rlwinm, t2, a, as.mask32(0, 0, 29)) else try e.imm(.rldicr, t2, a, as.mask64(0, 61));
            try e.imm(.rlwinm, t1, a, as.mask32(3, 27, if (n == 8) 28 else 27));
            if (e.f.big) try e.imm(.xori, t1, t1, 32 - n);
            try e.two(.lwarx, d, t2);
            var back: i64 = 1;
            if (i.op == .cas) {
                try e.three(.srw, t0, d, t1);
                try e.three(.xor, t0, t0, c);
                try e.imm(.rlwinm, t0, t0, as.mask32(0, 32 - n, 31));
                try e.out(.{ .op = .cmpwi, .a = t0 });
                // Past the store and its loop.
                try e.skip(as.eq, false, 8);
                back += 5;
            }
            // The bits of the word that change.
            if (i.op == .fetchadd) {
                try e.three(.slw, t0, c, t1);
                try e.three(.add, t0, t0, d);
                try e.three(.xor, t0, t0, d);
                try e.three(.srw, t0, t0, t1);
                back += 4;
            } else {
                try e.three(.srw, t0, d, t1);
                try e.three(.xor, t0, t0, if (i.op == .cas) try e.reg(i.b) else c);
                back += 2;
            }
            try e.imm(.rlwinm, t0, t0, as.mask32(0, 32 - n, 31));
            try e.three(.slw, t0, t0, t1);
            try e.three(.xor, t0, t0, d);
            try e.out(.{ .op = .stwcx_, .b = t0, .a = t2 });
            back += 4;
            try e.skip(as.eq, false, -back);
            try e.three(.srw, d, d, t1);
            try e.after(i);
        }
        fn after(e: *Self, i: *const ir.Inst) !void {
            if (i.flags.ordered) try e.out(.{ .op = .isync });
        }
        /// d <- the lower 32 bits of `a` the other way around; not in place.
        fn turned(e: *Self, d: u8, a: u8) !void {
            try e.imm(.rlwinm, d, a, as.mask32(8, 0, 31));
            try e.imm(.rlwimi, d, a, as.mask32(24, 0, 7));
            try e.imm(.rlwimi, d, a, as.mask32(24, 16, 23));
        }
        /// A shift by a number of bits.
        fn shift(e: *Self, op: ir.Op, long: bool, d: u8, a: u8, x: i64) !void {
            const n: u32 = @intCast(x & @as(i64, if (long) 63 else 31));
            if (n == 0) return e.copy(d, a);
            switch (op) {
                .shl => if (long) try e.imm(.rldicr, d, a, as.mask64(n, 63 - n)) else try e.imm(.rlwinm, d, a, as.mask32(n, 0, 31 - n)),
                .shr => if (long) try e.imm(.rldicl, d, a, as.mask64(64 - n, n)) else try e.imm(.rlwinm, d, a, as.mask32(32 - n, n, 31)),
                else => try e.imm(if (long) .sradi else .srawi, d, a, n),
            }
        }

        fn inst(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            const ty = i.ty;
            const long = ty == .i64;
            const dbl = ty == .f64;
            switch (i.op) {
                .nop, .phi, .param, .callres, .slot, .br, .brcc, .invoke, .unreach => {},
                .iconst => {
                    if (d == ra.no_reg) return;
                    if (!ty.isSse()) return e.movImm(d, i.imm);
                    try e.movImm(t1, if (dbl) i.imm else doubled(@truncate(@as(u64, @bitCast(i.imm)))));
                    try e.two(.mtvsrd, d, t1);
                },
                .sym => try e.out(.{ .op = .sym, .d = d, .aux = i.aux, .imm = i.imm }),
                .add => {
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.addImm(ty, d, a, i.imm);
                    try e.three(.add, d, a, try e.reg(i.b));
                },
                .sub => {
                    const b = try e.reg(i.b);
                    if (Target.isDirect(f, v, 0)) return e.imm(.subfic, d, b, f.insts[i.a].imm);
                    try e.three(.subf, d, b, try e.reg(i.a));
                },
                .neg => try e.two(.neg, d, try e.reg(i.a)),
                .@"and", .@"or", .xor => {
                    const a = try e.reg(i.a);
                    if (i.b != none) {
                        const not = i.scale == 1;
                        return e.three(switch (i.op) {
                            .@"and" => if (not) .andc else .@"and",
                            .@"or" => if (not) .orc else .@"or",
                            else => .xor,
                        }, d, a, try e.reg(i.b));
                    }
                    const x = i.imm;
                    if (i.op == .@"and") {
                        if (mask(x, ty)) |m0| {
                            var m = m0;
                            m.d = d;
                            m.a = a;
                            return e.out(m);
                        }
                        if (as.fitsU16(x)) return e.imm(.andi_, d, a, x);
                        if (x & 0xffff == 0 and as.fitsU16(x >> 16)) return e.imm(.andis_, d, a, x >> 16);
                        return error.Unsupported;
                    }
                    if (x >> 32 != 0) return error.Unsupported;
                    const o = i.op == .@"or";
                    var y = a;
                    if (x >> 16 != 0) {
                        try e.imm(if (o) .oris else .xoris, d, a, x >> 16);
                        y = d;
                    }
                    if (x & 0xffff != 0) return e.imm(if (o) .ori else .xori, d, y, x & 0xffff);
                    try e.copy(d, y);
                },
                .not => {
                    const a = try e.reg(i.a);
                    try e.three(.nor, d, a, a);
                },
                .mul => {
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.imm(.mulli, d, a, i.imm);
                    try e.three(if (long) .mulld else .mullw, d, a, try e.reg(i.b));
                },
                .extr => {
                    const a = try e.reg(i.a);
                    const n: u32 = @intCast(i.imm);
                    if (long) return e.imm(.rldicl, d, a, as.mask64(64 - n, if (i.scale == 0) 0 else 64 - @as(u32, i.scale)));
                    try e.imm(.rlwinm, d, a, as.mask32(32 - n, if (i.scale == 0) 0 else 32 - @as(u32, i.scale), 31));
                },
                .shl, .shr, .sar => {
                    const a = try e.reg(i.a);
                    // `sel.prepare` has made narrow right shifts 32 bits wide.
                    if (i.b == none) return e.shift(i.op, long, d, a, i.imm);
                    var b = try e.reg(i.b);
                    const c = &f.insts[i.b];
                    // The processor looks at one bit more than the width needs.
                    if (c.op != .@"and" or c.b != none or c.imm < 0 or c.imm >= @as(i64, if (long) 64 else 32)) {
                        try e.imm(.rlwinm, t0, b, as.mask32(0, if (long) 26 else 27, 31));
                        b = t0;
                    }
                    try e.three(switch (i.op) {
                        .shl => if (long) .sld else .slw,
                        .shr => if (long) .srd else .srw,
                        else => if (long) .srad else .sraw,
                    }, d, a, b);
                },
                .mulhu, .mulhs => {
                    if (!long and ty != .i32) return error.Unsupported;
                    try e.three(if (i.op == .mulhu) (if (long) .mulhdu else .mulhwu) else if (long) .mulhd else .mulhw, d, try e.reg(i.a), try e.reg(i.b));
                },
                .udiv, .sdiv, .urem, .srem => {
                    if (!long and ty != .i32) return error.Unsupported;
                    try e.three(switch (i.op) {
                        .udiv => if (long) .divdu else .divwu,
                        .sdiv => if (long) .divd else .divw,
                        .urem => if (long) .modud else .moduw,
                        else => if (long) .modsd else .modsw,
                    }, d, try e.reg(i.a), try e.reg(i.b));
                },
                .bswap => {
                    const a = try e.reg(i.a);
                    switch (ty) {
                        .i16 => {
                            try e.imm(.rlwinm, t0, a, as.mask32(8, 16, 23));
                            try e.imm(.rlwimi, t0, a, as.mask32(24, 24, 31));
                            try e.copy(d, t0);
                        },
                        .i32 => {
                            try e.turned(t0, a);
                            try e.copy(d, t0);
                        },
                        .i64 => {
                            try e.imm(.rldicl, t1, a, as.mask64(32, 32));
                            try e.turned(t0, a);
                            try e.turned(d, t1);
                            try e.imm(.rldimi, d, t0, as.mask64(32, 0));
                        },
                        else => return error.Unsupported,
                    }
                },
                .clz, .ctz => {
                    if (!long and ty != .i32) return error.Unsupported;
                    try e.two(if (i.op == .clz) (if (long) .cntlzd else .cntlzw) else if (long) .cnttzd else .cnttzw, d, try e.reg(i.a));
                },
                .popcnt => {
                    if (!long and ty != .i32) return error.Unsupported;
                    try e.two(if (long) .popcntd else .popcntw, d, try e.reg(i.a));
                },
                .fadd, .fsub, .fmul, .fdiv => try e.three(switch (i.op) {
                    .fadd => if (dbl) .fadd else .fadds,
                    .fsub => if (dbl) .fsub else .fsubs,
                    .fmul => if (dbl) .fmul else .fmuls,
                    else => if (dbl) .fdiv else .fdivs,
                }, d, try e.reg(i.a), try e.reg(i.b)),
                .fmin, .fmax => {
                    if (ty.isInt()) return error.Unsupported;
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    // The second operand when either is not a number, as the IR says.
                    try e.out(.{ .op = .fcmpu, .a = a, .b = b });
                    try e.copy(v0, b);
                    try e.skip(if (i.op == .fmin) as.lt else as.gt, false, 2);
                    try e.copy(v0, a);
                    try e.copy(d, v0);
                },
                .fma => try e.out(.{ .op = if (dbl) .fmadd else .fmadds, .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b), .c = try e.reg(i.c) }),
                .fneg => try e.two(.fneg, d, try e.reg(i.a)),
                .fabs => try e.two(.fabs, d, try e.reg(i.a)),
                .fsqrt => try e.two(if (dbl) .fsqrt else .fsqrts, d, try e.reg(i.a)),
                .fround => try e.two(switch (i.imm) {
                    1 => .frim,
                    2 => .frip,
                    3 => .friz,
                    else => return error.Unsupported,
                }, d, try e.reg(i.a)),
                .cmpf => try e.compare(ty, i.cc, try e.reg(i.a), if (i.b == none) null else try e.reg(i.b), i.imm),
                .fcmpf => try e.compare(ty, i.cc, try e.reg(i.a), try e.reg(i.b), 0),
                .testf => try e.bitsOf(ty, try e.reg(i.a), if (i.b == none) null else try e.reg(i.b), i.imm),
                .setcc => try e.compared(i.from, i.cc, d, try e.reg(i.a), if (i.b == none) null else try e.reg(i.b), i.imm),
                .selcc => try e.choose(v, d),
                .copy, .trunc => try e.copy(d, try e.reg(i.a)),
                .zext => {
                    const a = try e.reg(i.a);
                    if (i.from == .i32) {
                        if (f.typeOf(i.a) == .i32 and short(f, i.a, 4)) return e.copy(d, a);
                        return e.imm(.rldicl, d, a, as.mask64(0, 32));
                    }
                    try e.imm(.rlwinm, d, a, as.mask32(0, 32 - i.from.bits(), 31));
                },
                .sext => try e.two(switch (i.from) {
                    .i8 => .extsb,
                    .i16 => .extsh,
                    .i32 => .extsw,
                    else => return error.Unsupported,
                }, d, try e.reg(i.a)),
                .bitcast => {
                    if (ty.size() != i.from.size()) return error.Unsupported;
                    const a = try e.reg(i.a);
                    if (ty.isSse() == i.from.isSse()) return e.copy(d, a);
                    switch (ty) {
                        .f64 => try e.two(.mtvsrd, d, a),
                        .i64 => try e.two(.mfvsrd, d, a),
                        .f32 => {
                            try e.imm(.rldicr, t0, a, as.mask64(32, 31));
                            try e.two(.mtvsrd, v0, t0);
                            try e.two(.xscvspdpn, d, v0);
                        },
                        .i32 => {
                            try e.two(.xscvdpspn, v0, a);
                            try e.two(.mfvsrd, t0, v0);
                            try e.imm(.rldicl, d, t0, as.mask64(32, 32));
                        },
                        else => return error.Unsupported,
                    }
                },
                .sitofp => {
                    var x = try e.reg(i.a);
                    if (x < vec) {
                        if (i.from == .i32) {
                            try e.two(.extsw, t0, x);
                            x = t0;
                        } else if (i.from != .i64) return error.Unsupported;
                        try e.two(.mtvsrd, v0, x);
                        x = v0;
                    }
                    if (dbl) return e.two(.fcfid, d, x);
                    if (e.conf.fpcvt) return e.two(.fcfids, d, x);
                    try e.two(.fcfid, d, x);
                    try e.two(.frsp, d, d);
                },
                .fptosi => {
                    const a = try e.reg(i.a);
                    if (dbl) return e.two(if (i.scale == 1) .fctiwz else .fctidz, d, a);
                    if (!long and ty != .i32) return error.Unsupported;
                    try e.two(if (long) .fctidz else .fctiwz, v0, a);
                    try e.two(.mfvsrd, d, v0);
                },
                .fpext => try e.copy(d, try e.reg(i.a)),
                .fptrunc => {
                    const a = try e.reg(i.a);
                    if (i.from == ty) return e.copy(d, a);
                    try e.two(.frsp, d, a);
                },
                .load => {
                    const from = if (i.from == .void) ty else i.from;
                    const signed = i.from != .void and i.flags.nsw;
                    if (i.flags.ordered) try e.out(.{ .op = .sync });
                    try e.memory(try loadOp(from, signed and !(from == .i32 and !long)), d, i);
                    if (signed and from == .i8) try e.two(.extsb, d, d);
                    // Older processors of 32 bits know only the full one.
                    if (i.flags.ordered) try e.out(.{ .op = if (e.conf.ppc32) .sync else .lwsync });
                },
                .store => {
                    if (i.flags.ordered) try e.out(.{ .op = .sync });
                    var x: u8 = t0;
                    if (Target.isDirect(f, v, 2)) try e.imm(.addi, t0, 0, f.insts[i.c].imm) else x = try e.reg(i.c);
                    try e.memory(try storeOp(ty), x, i);
                },
                .lea => {
                    const s = &f.insts[i.a];
                    if (s.op == .slot) {
                        if (i.b != none) return error.Unsupported;
                        return e.addImm(ty, d, sp, e.slotMem(s.aux, s.imm + i.imm).disp);
                    }
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.addImm(ty, d, a, i.imm);
                    var b = try e.reg(i.b);
                    if (i.scale != 0) {
                        try e.shift(.shl, long, t0, b, i.scale);
                        b = t0;
                    }
                    try e.three(.add, d, a, b);
                    if (i.imm != 0) try e.addImm(ty, d, d, i.imm);
                },
                .reload => try e.one(.{ .d = .{ .reg = d }, .s = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .ty = e.whole(ty) }),
                .spill => try e.one(.{ .d = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .s = .{ .reg = try e.reg(i.a) }, .ty = e.whole(ty) }),
                .call => {
                    const c = f.call(v);
                    for (0..f.args(v).len / 2) |k| if (f.args(v)[2 * k + 1] == ir.Loc.gp(t0)) {
                        e.low = true;
                    };
                    try e.places(f.args(v), .{ .base = sp, .disp = @intCast(e.conf.header()) });
                    if (i.a != none) try e.move(.{ .reg = t1 }, i.a, f.ptr);
                    try e.flush();
                    e.low = false;
                    if (e.conf.ppc32) switch (c.pop) {
                        0 => {},
                        1 => try e.three(.crxor, 6, 6, 6),
                        2 => try e.three(.creqv, 6, 6, 6),
                        else => return error.Unsupported,
                    };
                    if (i.a == none) {
                        try e.out(.{ .op = .call, .aux = i.aux });
                    } else {
                        // Another module has a table of its own, which it finds by its address in r12.
                        if (!e.conf.ppc32) try e.access(.std, as.toc, sp, e.conf.table());
                        try e.aim();
                        try e.out(.{ .op = .bctrl });
                        if (!e.conf.ppc32) try e.access(.ld, as.toc, sp, e.conf.table());
                    }
                    if (e.place(v)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.ret[0]) }, e.whole(ty));
                    var other = i.next;
                    while (other != none and f.insts[other].op == .callres) : (other = f.insts[other].next) {
                        if (e.place(other)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.place(1 + @as(usize, @intCast(f.insts[other].imm)))) }, e.whole(f.insts[other].ty));
                    }
                    try e.flush();
                },
                .swap, .fetchadd, .cas => try e.exclusive(v),
                .fence => if (i.imm != 0) try e.out(.{ .op = .sync }),
                .frame => switch (i.imm) {
                    0 => {
                        const m = e.above(e.conf.link());
                        try e.access(try loadOp(f.ptr, false), d, m.base, m.disp);
                    },
                    // What the caller's stack pointer is: with it begins the chain of those above.
                    1 => {
                        const m = e.above(0);
                        try e.addImm(f.ptr, d, m.base, m.disp);
                    },
                    else => return error.Unsupported,
                },
                .ret => {
                    // On the stack, those of a tail call: where this function's own arguments came.
                    try e.places(f.rets(v), e.above(e.conf.header()));
                    try e.flush();
                    switch (i.imm) {
                        0 => try e.leave(.{ .op = .blr }),
                        1 => try e.leave(.{ .op = .tail, .aux = i.info }),
                        2 => {
                            try e.aim();
                            try e.leave(.{ .op = .bctr });
                        },
                        else => return error.Unsupported,
                    }
                },
                .trap => try e.out(.{ .op = .trap }),
                else => return error.Unsupported,
            }
        }
    };
}

pub fn run(f: *Func, s: *Scratch, conf: Config, r: *const ra.Result, sink: anytype) !void {
    const mark = s.pos;
    defer s.pos = mark;
    const header = conf.header();
    f.out_args = @max(f.out_args, header);
    var record = conf.frame;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            switch (i.op) {
                .call => {
                    f.out_args = @max(f.out_args, header + f.call(v).stack_size);
                    record = true;
                },
                .frame => record = true,
                else => {},
            }
            if (conf.naked and (i.op == .frame or i.op == .param or i.op == .ret)) return error.Unsupported;
        }
    }
    // Also for a call in assembly text; a naked function makes its frame itself.
    if (conf.elfv1 and record and !conf.naked) f.out_args = @max(f.out_args, header + 64);
    const lay = try emit.layout(f, r);
    var buf: [37]u8 = undefined;
    var n: usize = 0;
    for (0..32) |g| if (((r.used_gp & conf.saved_gp) >> @intCast(g)) & 1 != 0 and g != fp) {
        buf[n] = @intCast(g);
        n += 1;
    };
    for (0..32) |g| if (((r.used_sse & conf.saved_sse) >> @intCast(g)) & 1 != 0) {
        buf[n] = @intCast(vec + g);
        n += 1;
    };
    if (conf.naked) {
        if (lay.size != header or lay.need > 16) return error.Unsupported;
        n = 0;
        record = false;
    }
    const realign = lay.need > 16;
    var size = std.mem.alignForward(i64, @as(i64, lay.size) + 8 * @as(i64, @intCast(n)), 16);
    const far = realign or size > 0x7ff0;
    if (far) {
        // What needs r31 gives it back too.
        buf[n] = fp;
        n += 1;
        size = std.mem.alignForward(i64, @as(i64, lay.size) + 8 * @as(i64, @intCast(n)), @max(16, lay.need));
        if (size >= 1 << 30) return error.Unsupported;
    } else if (!record and n == 0 and lay.size == header) size = 0;
    var e: E(@TypeOf(sink)) = .{
        .f = f,
        .r = r,
        .conf = conf,
        .sink = sink,
        .moves = try s.take(emit.Move, lay.max_moves),
        .size = size,
        .saved = buf[0..n],
        .record = record,
        .far = far,
        .realign = if (realign) lay.need else 0,
    };
    const fwd = try emit.forward(f, s, &e);
    f.slots_at = .{ .reg = sp };
    f.frame_at = if (far) .{ .reg = fp } else .{ .reg = sp, .off = size };
    try e.enter();
    for (f.rpo[0..f.nr], 0..) |b, k| {
        if (fwd[b] != b) continue;
        try sink.label(b);
        if (b == 0) {
            var v = f.blocks[0].first;
            while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
                const p = e.place(v) orelse continue;
                const ty = e.whole(f.insts[v].ty);
                const loc: ir.Loc = @bitCast(f.insts[v].aux);
                if (loc.kind == .stack) {
                    try e.push(p, .{ .mem = e.above(@as(i64, header) + loc.n) }, ty);
                } else try e.push(p, .{ .reg = ra.regOf(Target, f.insts[v].aux) }, ty);
            }
            try e.flush();
        }
        const guarded = f.guarded(b);
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            if (f.insts[v].loc != 0) e.loc = f.insts[v].loc;
            if (v == guarded) try emit.guardBegin(sink);
            try e.inst(v);
            if (v == guarded) try emit.guardEnd(sink, f.insts[f.term(b)].aux, f.blocks[b].succ[1]);
        }
        const t = &f.insts[f.term(b)];
        if (t.op == .invoke) {
            const p = f.blocks[f.blocks[b].succ[1]].first;
            if (guarded == none or (p != none and f.insts[p].op == .phi)) return error.Unsupported; // no place for its move
        } else if (t.op != .br and t.op != .brcc) continue;
        var next: B = none;
        for (f.rpo[k + 1 .. f.nr]) |q| if (fwd[q] == q) {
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
}

/// A sink that makes machine code: a branch that does not reach becomes the opposite branch
/// over a jump. Symbols are left to the caller: `sym` takes `sym_size` bytes, a call
/// `call_size`, and `refs` says where they are.
pub const Code = struct {
    m: []M,
    n: u32 = 0,
    /// Where each instruction begins, and the end; as long as `m` and one more.
    at: []u32,
    /// Bytes of each instruction.
    size: []u16,
    labels: []u32, // per block, `none` at first; indexes `m`
    bytes: []u8,
    len: u32 = 0,
    refs: []Ref,
    nr: usize = 0,
    /// The upper byte of an instruction comes first.
    big: bool = false,
    sym_size: u16 = 8,
    call_size: u16 = 8,
    /// By symbol instead, for as many as there are; multiples of 4. A tail call is a call.
    each_sym: []const u16 = &.{},
    each_call: []const u16 = &.{},
    /// By symbol: what is behind it (`M.imm`) is not in the code of `each_sym`; `more` bytes follow.
    behind: []const bool = &.{},
    /// Room for what `Unwind` says, no more than there are instructions; empty: nobody asks.
    unwind: []Unwind = &.{},
    nu: usize = 0,

    pub const Ref = struct { at: u32, size: u16, m: M };

    /// The bytes that add a distance to an address: `addi`, `addis` or both. Null: too far.
    pub fn more(x: i64) ?u16 {
        if (x == 0) return 0;
        if (as.fits16(x)) return 4;
        if (!as.fits16(as.upper(x))) return null;
        return if (x & 0xffff == 0) 4 else 8;
    }

    pub fn frame(p: *Code, op: Unwind.Op) Error!void {
        if (p.unwind.len == 0) return;
        if (p.nu == p.unwind.len) return error.NoSpace;
        p.unwind[p.nu] = .{ .at = p.n, .op = op };
        p.nu += 1;
    }
    pub fn label(p: *Code, b: B) Error!void {
        p.labels[b] = p.n;
    }
    pub fn inst(p: *Code, m: M) Error!void {
        if (p.n == p.m.len) return error.NoSpace;
        p.m[p.n] = m;
        p.n += 1;
    }
    /// How far the jump `k` goes, in bytes.
    fn far(p: *const Code, k: usize) Error!i64 {
        const m = &p.m[k];
        const to = if (m.aux != none) p.labels[m.aux] else std.math.cast(u32, @as(i64, @intCast(k)) + m.imm) orelse return error.Unsupported;
        if (to > p.n) return error.Unsupported; // a block that was never printed
        return @as(i64, p.at[to]) - p.at[k];
    }
    pub fn finish(p: *Code) Error!void {
        const list = p.m[0..p.n];
        if (p.at.len <= list.len or p.size.len < list.len) return error.NoSpace;
        for (list, p.size[0..p.n]) |*m, *size| {
            size.* = 4;
            if (as.info(m.op).f != .pseudo) continue;
            const each = if (m.op == .sym) p.each_sym else p.each_call;
            size.* = if (m.op == .sym) p.sym_size else p.call_size;
            if (m.aux < each.len) size.* = each[m.aux];
            if (m.op == .sym and m.aux < p.behind.len and p.behind[m.aux]) size.* += more(m.imm) orelse return error.Unsupported;
        }
        // Jumps only grow, so this ends.
        var again = true;
        while (again) {
            again = false;
            var at: u32 = 0;
            for (p.size[0..p.n], p.at[0..p.n]) |size, *a| {
                a.* = at;
                at += size;
            }
            p.at[p.n] = at;
            for (list, 0..) |*m, k| {
                if (!as.isJump(m.op) or p.size[k] != 4 or as.reaches(m.op, try p.far(k))) continue;
                if (as.invert(m.op) == m.op) return error.Unsupported; // more than 32 MB
                p.size[k] = 8;
                again = true;
            }
        }
        if (p.at[p.n] > p.bytes.len) return error.NoSpace;
        p.len = 0;
        for (list, 0..) |*m, k| {
            const size = p.size[k];
            if (as.info(m.op).f == .pseudo) {
                if (p.nr == p.refs.len) return error.NoSpace;
                p.refs[p.nr] = .{ .at = p.at[k], .size = size, .m = m.* };
                p.nr += 1;
                // Nothing may run into a symbol that nobody filled in.
                @memset(p.bytes[p.len..][0..size], 0);
                p.len += size;
                continue;
            }
            var x = m.*;
            if (as.isJump(m.op)) {
                x.imm = try p.far(k);
                if (size == 8) {
                    var over = x;
                    over.op = as.invert(x.op);
                    over.imm = 8;
                    p.word(try as.encode(over));
                    x = .{ .op = .b, .imm = x.imm - 4 };
                }
            }
            p.word(try as.encode(x));
        }
    }
    fn word(p: *Code, x: u32) void {
        std.mem.writeInt(u32, p.bytes[p.len..][0..4], x, if (p.big) .big else .little);
        p.len += 4;
    }
};

test "branches reach" {
    // A loop of `n` instructions around a branch out of it, short and long.
    const S = struct {
        var m: [10000]M = undefined;
        var at: [10001]u32 = undefined;
        var size: [10000]u16 = undefined;
        var bytes: [40000]u8 = undefined;
    };
    var refs: [4]Code.Ref = undefined;
    for ([_]u32{ 1, 1000, 8188, 8189, 8190, 8191, 9900 }) |n| for ([_]as.Op{ .bt, .bf }) |op| {
        var labels = @as([3]u32, @splat(none));
        var p: Code = .{ .m = &S.m, .at = &S.at, .size = &S.size, .labels = &labels, .bytes = &S.bytes, .refs = &refs, .big = true };
        try p.label(0);
        try p.inst(.{ .op = op, .a = as.eq, .aux = 2 });
        for (0..n) |_| try p.inst(.{ .op = .add, .d = 4, .a = 5, .b = 6 });
        try p.label(1);
        try p.inst(.{ .op = .b, .aux = 0 });
        try p.label(2);
        try p.inst(.{ .op = .blr });
        try p.finish();
        // 32 KB less one word forwards.
        const long = 4 * n + 8 >= 1 << 15;
        try std.testing.expectEqual(@as(u16, if (long) 8 else 4), p.size[0]);
        try std.testing.expectEqual(4 * n + 8 + p.size[0], p.len);
        const first = as.decode(std.mem.readInt(u32, S.bytes[0..4], .big)).?;
        try std.testing.expectEqual(if (long) as.invert(op) else op, first.op);
        try std.testing.expectEqual(@as(i64, if (long) 8 else 4 * n + 8), first.imm);
        if (long) {
            const second = as.decode(std.mem.readInt(u32, S.bytes[4..8], .big)).?;
            try std.testing.expectEqual(as.Op.b, second.op);
            try std.testing.expectEqual(@as(i64, 4 * n + 8), second.imm);
        }
    };
}
test "masks" {
    // Every constant that `and` takes, against what the instruction does.
    var seed: u64 = 77;
    for (0..20000) |k| {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        var x: i64 = @as(i64, -1) << @intCast((seed >> 5) & 63);
        if (k & 1 != 0) x = @bitCast(@as(u64, @bitCast(x)) >> @intCast((seed >> 20) & 63));
        if (k & 2 != 0) x = ~x;
        for ([_]Ty{ .i32, .i64 }) |ty| {
            const m = mask(if (ty == .i32) ir.zeroExtend(x, 32) else x, ty) orelse continue;
            const mb: u6 = @intCast((m.imm >> 6) & 63);
            const all: u64 = 0xffff_ffff_ffff_ffff;
            const got: u64 = switch (m.op) {
                .rldicl => all >> mb,
                .rldicr => all << (63 - mb),
                else => blk: {
                    const b: u32 = @as(u32, 0xffff_ffff) >> @intCast(mb);
                    const me: u5 = @intCast((m.imm >> 12) & 31);
                    const c: u32 = @as(u32, 0xffff_ffff) << (31 - me);
                    break :blk if (mb <= me) b & c else b | c;
                },
            };
            try std.testing.expectEqual(ir.zeroExtend(x, ty.bits()), ir.zeroExtend(@bitCast(got), ty.bits()));
        }
    }
}
