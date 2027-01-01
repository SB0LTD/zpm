//! LoongArch, 64 bits and 32: instruction selection, what the register allocator has to know, and the
//! output as loongarch64_asm.sig's instructions. The order of the steps is that of x86-64.
//!
//! A value of type i32 always lies in its register sign-extended to 64 bits: that is what the
//! `.w` instructions, `ld.w` and the calling convention make, and it lets one comparison serve
//! both widths. Above an i8 or i16 there is garbage, as everywhere.
//!
//! There are no flags for integers. A branch compares for itself (`brcc` keeps the comparison's
//! operands; `from` is the type of floats, `void` for integers); `setcc` compares into a
//! register; `selcc` asks whether its operand a is zero. Floats compare into the flag fcc0,
//! which no value outlives the next instruction in.
//!
//! A processor of 32 bits (`Config.la32`, and `ptr` of the function is .i32) does everything to
//! whole registers with the instructions for 32 bits: an i32 fills one, there is no i64 (split64.sig
//! has made halves of them), and `E.out` picks the instruction. Without `Config.s` it is LA32R, which
//! has no instructions for single bits and choices: shifts, masks and branches do that.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const loops = @import("loops.sig");
const sel = @import("select.sig");
const ra = @import("regalloc.sig");
const emit = @import("emit.sig");
pub const as = @import("loongarch64_asm.sig");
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
/// The return address; between the prologue and the epilogue, the target of an indirect call.
const lr = as.ra;
/// The first of eight registers for arguments; results come back in the first two.
const a0 = 4;
/// The stack pointer as the function found it (below the saved arguments, see `Config.varargs`).
const fp = 22;
/// No value lives in these. t0 breaks copy cycles; t1 holds constants and halves of choices; t2
/// far addresses.
const t0 = 18;
const t1 = 19;
const t2 = 20;
/// The smallest one there is.
const page: i64 = 4096;
const v0 = vec + 22;
const v1 = vec + 23;
const fcc0 = 0;

/// Hints of `dbar`: nothing moves across; loads of one place stay in order.
const across = 0x10;
const same_place = 0x700;

pub const Config = struct {
    /// Registers of 32 bits.
    la32: bool = false,
    /// The instructions that LA32R, the smallest processor of 32 bits, lacks (feature 32s). Every
    /// processor of 64 bits has them.
    s: bool = true,
    /// Registers a function must give back as it found them: s0-s8 and, where floats travel in
    /// registers of their own (lp64d), fs0-fs7.
    saved_gp: u32 = 0xff80_0000,
    saved_sse: u32 = 0xff00_0000,
    /// Floats of 32 and of 64 bits. An instruction for those that are missing is `error.Unsupported`.
    f: bool = true,
    d: bool = true,
    /// The processor does not turn around two loads of one place (feature ld-seq-sa). Otherwise
    /// those that are `volatile`, as atomic ones are, get a barrier for that.
    in_order: bool = false,
    /// A frame record even where nothing needs it.
    frame: bool = false,
    /// The function takes a variable number of arguments: it stores a0-a7 right below the
    /// arguments on the stack, and `frame` with imm 2 is where that array begins.
    varargs: bool = false,
    /// Nothing but the body: no frame, no return, every register as it comes. A body that needs
    /// more is `error.Unsupported`.
    naked: bool = false,
    /// A large frame touches each of its pages in turn, so that a full stack is noticed.
    probe: bool = false,

    fn word(c: Config) Ty {
        return if (c.la32) .i32 else .i64;
    }
    /// Bytes that `varargs` stores.
    fn above(c: Config) i64 {
        return if (c.varargs) 8 * @as(i64, c.word().size()) else 0;
    }
    fn has(c: Config, x: as.Ext) bool {
        return switch (x) {
            .i => true,
            inline else => |t| @field(c, @tagName(t)),
        };
    }
};
const Conf = Config;

/// How to undo the frame, from an instruction on, in the same words as on RISC-V.
pub const Unwind = @import("riscv64.sig").Unwind;

/// Everything after the machine-independent passes. `sink` has label(block), inst(M) and
/// frame(Unwind.Op).
pub fn generate(f: *Func, s: *Scratch, conf: Config, sink: anytype) !void {
    if (f.ptr != conf.word() or (!conf.s and !conf.la32)) return error.Unsupported;
    try select(f, s, conf);
    const r = try ra.For(Target).run(f, s, conf);
    try run(f, s, conf, &r, sink);
}

/// What the allocator asks.
pub const Target = struct {
    pub const Config = Conf;
    pub const regs = 64;
    pub const vec = as.vec;
    /// Zero, the return address, the thread, the stack, the reserved one, the frame.
    pub const fixed = [_]u8{ 0, lr, as.tp, sp, 21, fp, t0, t1, t2, v0, v1 };

    pub fn allowed(_: u32, ty: Ty) bool {
        return !ty.isVec();
    }
    pub fn costly(_: usize) bool {
        return false;
    }
    /// Operands read after the result's register has been written.
    pub fn isLate(f: *const Func, v: V, k: u32, conf: Conf) bool {
        const i = &f.insts[v];
        return switch (i.op) {
            // The processor wants three registers there; the loops write the result early.
            .cas, .swap, .fetchadd => true,
            // With a branch: `d` gets one value, and maybe the other one after that.
            .selcc => !conf.s and k != 1,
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
            .sub => k == 0 and d.imm == 0,
            .selcc => k > 0 and d.imm == 0,
            else => false,
        };
    }
    pub fn constraints(r: *ra.Ra, conf: Conf) Error!void {
        const f = r.f;
        for (f.rpo[0..f.nr]) |b| {
            const w = ra.freq(f, b);
            var v = f.blocks[b].first;
            while (v != none) : (v = f.insts[v].next) {
                const i = &f.insts[v];
                switch (i.op) {
                    .copy, .trunc, .bitcast => both(r, v, i.a, w),
                    .sext, .zext => if (i.from == .i32) both(r, v, i.a, w * 0.5),
                    // Clearing bits writes into its operand.
                    .@"and" => if (conf.s and i.b == none and hole(i.imm) != null) both(r, v, i.a, w),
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
            const pv = f.insts[v].prev;
            const i = &f.insts[v];
            if (uses[v] == 0 and (i.op.isPure() or i.op == .setcc or i.op == .selcc or i.op == .copy or (i.op == .load and !i.flags.@"volatile"))) sel.drop(f, v, uses);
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
};

/// The bit that is alone set in `x`, a value of `ty`.
fn single(x: i64, ty: Ty) ?u6 {
    const u: u64 = @bitCast(ir.zeroExtend(x, ty.bits()));
    return if (@popCount(u) == 1) @intCast(@ctz(u)) else null;
}
/// `x` is this many ones at the bottom.
fn ones(x: i64) ?u6 {
    const n = @ctz(~x);
    return if (n > 0 and n < 64 and x == (@as(i64, 1) << @intCast(n)) -% 1) @intCast(n) else null;
}
/// Where the ones of `x` lie, if they are one run that does not reach the sign.
fn stretch(x: i64) ?struct { lo: u6, n: u6 } {
    if (x <= 0) return null;
    const lo: u6 = @intCast(@ctz(x));
    return .{ .lo = lo, .n = ones(x >> lo) orelse return null };
}
/// The run of zeros that `x` keeps, for a register whose other bits stay.
fn hole(x: i64) ?i64 {
    const h = stretch(~x) orelse return null;
    return as.field(h.lo, h.n);
}
/// `setcc` takes this constant.
fn compares(cc: ir.Cc, x: i64) bool {
    return switch (cc) {
        .eq, .ne => as.fitsU12(x) or as.fits12(0 -% x),
        .slt, .sge, .ult, .uge => as.fits12(x),
        // As less than x + 1, which must exist.
        .sle, .sgt => as.fits12(x + 1),
        .ule, .ugt => as.fits12(x + 1) and x != -1,
    };
}
/// The same comparison with 0, which costs a branch nothing.
fn toZero(cc: *ir.Cc, x: *i64) void {
    const n: ir.Cc = if (x.* == 1) switch (cc.*) {
        .slt => .sle,
        .sge => .sgt,
        .ult => .eq,
        .uge => .ne,
        else => return,
    } else if (x.* == -1) switch (cc.*) {
        .sgt => .sge,
        .sle => .slt,
        else => return,
    } else return;
    cc.* = n;
    x.* = 0;
}

/// Every address and constant becomes one an instruction can hold, and what the processor
/// does not have becomes what it has.
fn legal(f: *Func, conf: Config) Error!void {
    for (f.rpo[0..f.nr]) |b| {
        var known: Known = .{};
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.ty.isVec()) return error.Unsupported;
            const imm = i.b == none and i.ty.isInt();
            switch (i.op) {
                .iconst => if (i.ty.isInt() and i.imm != 0) {
                    i.flags.mark = true;
                },
                .load, .store => try address(f, v, &known, conf),
                .lea => {
                    if (i.b != none and f.insts[i.a].op == .slot) {
                        const a = try known.get(f, v, .{ .op = .lea, .ty = f.ptr, .a = i.a });
                        f.insts[v].a = a;
                    }
                    const j = f.insts[v];
                    if (as.fits12(j.imm) or f.insts[j.a].op == .slot) continue;
                    const c = try known.con(f, v, f.ptr, j.imm);
                    f.insts[v].imm = 0;
                    if (j.b == none) {
                        f.insts[v].b = c;
                        f.insts[v].scale = 0;
                    } else {
                        const a = try known.get(f, v, .{ .op = .add, .ty = f.ptr, .a = j.a, .b = c });
                        f.insts[v].a = a;
                    }
                },
                .add, .sub => if (imm) {
                    if (i.op == .sub) {
                        i.op = .add;
                        i.imm = ir.signExtend(0 -% i.imm, i.ty.bits());
                    }
                    // Up to twice what one takes: two of them.
                    if (i.imm >= -4096 and i.imm <= 4094) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .icmp => if (imm) {
                    if (i.ty.size() < 4) i.imm = if (i.cc.isSigned()) ir.signExtend(i.imm, i.ty.bits()) else ir.zeroExtend(i.imm, i.ty.bits());
                    const t = &f.insts[i.next];
                    const branch = t.op == .cbr and t.a == v;
                    if (branch or i.imm == 1 or i.imm == -1) toZero(&i.cc, &i.imm);
                    if (if (branch) i.imm == 0 else compares(i.cc, i.imm)) continue;
                    const ty: Ty = i.ty;
                    const c = try known.con(f, v, if (ty.size() < 4) .i32 else ty, i.imm);
                    f.insts[v].b = c;
                },
                .@"and", .@"or", .xor => {
                    if (!imm) {
                        // Too wide to have become part of the instruction before.
                        const n = f.constOf(i.b) orelse continue;
                        if (i.op != .@"and" or ones(n) == null) continue;
                        i.b = none;
                        i.imm = n;
                        continue;
                    }
                    // Whatever comes to lie above a narrow value does not matter.
                    if (i.ty.size() < 4) i.imm = ir.zeroExtend(i.imm, i.ty.bits());
                    if (as.fitsU12(i.imm)) continue;
                    const n = ir.signExtend(i.imm, i.ty.bits());
                    if (i.op == .xor and n == -1) {
                        i.op = .not;
                        i.imm = 0;
                        continue;
                    }
                    if (i.op == .@"and" and (ones(n) != null or (conf.s and hole(n) != null))) {
                        i.imm = n;
                        continue;
                    }
                    const c = try known.con(f, v, i.ty, n);
                    f.insts[v].b = c;
                },
                .mul, .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem => if (imm) {
                    if (i.op == .mul and (i.ty == .i64 or i.ty == .i32) and (i.imm == 3 or i.imm == 5 or i.imm == 9 or i.imm == 17)) {
                        i.op = .lea;
                        i.scale = @intCast(@ctz(i.imm - 1));
                        i.b = i.a;
                        i.imm = 0;
                        i.flags = .{};
                        continue;
                    }
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .popcnt => {
                    if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    try bits(f, v, &known);
                },
                .clz, .ctz => {
                    if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    if (!conf.s) try bits(f, v, &known);
                },
                .bswap => {
                    if (i.ty == .i8) return error.Unsupported;
                    if (!conf.s) try bits(f, v, &known);
                },
                else => {},
            }
        }
    }
}
/// Operations on single bits, by shifts and masks.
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
        /// The byte or group `x` in every place.
        fn mask(m: @This(), x: u64) Error!V {
            return m.k.con(m.f, m.v, m.ty, @bitCast(x));
        }
        fn popcnt(m: @This(), x0: V) Error!V {
            const m1 = try m.mask(0x5555_5555_5555_5555);
            const m2 = try m.mask(0x3333_3333_3333_3333);
            const m4 = try m.mask(0x0f0f_0f0f_0f0f_0f0f);
            const h = try m.mask(0x0101_0101_0101_0101);
            var x = try m.two(.sub, x0, try m.two(.@"and", try m.by(.shr, x0, 1), m1));
            x = try m.two(.add, try m.two(.@"and", x, m2), try m.two(.@"and", try m.by(.shr, x, 2), m2));
            x = try m.two(.@"and", try m.two(.add, x, try m.by(.shr, x, 4)), m4);
            // The sum of all bytes, in the uppermost one.
            x = try m.two(.mul, x, h);
            return m.by(.shr, x, m.ty.bits() - 8);
        }
    };
    const i = f.insts[v];
    // Above an i16 there is room for what its shifts leave.
    const m: Make = .{ .f = f, .v = v, .ty = if (i.ty == .i16) .i32 else i.ty, .k = known };
    var x = i.a;
    switch (i.op) {
        .popcnt => x = try m.popcnt(x),
        .clz => {
            // Every bit below the first one too; the rest are zeros to count.
            var n: i64 = 1;
            while (n < i.ty.bits()) : (n *= 2) x = try m.two(.@"or", x, try m.by(.shr, x, n));
            x = try m.popcnt(try m.by(.not, x, 0));
        },
        // The ones of ~x & (x - 1) are the zeros below the first one.
        .ctz => x = try m.popcnt(try m.two(.@"and", try m.by(.not, x, 0), try m.by(.add, x, -1))),
        .bswap => switch (i.ty) {
            .i16 => x = try m.two(.@"or", try m.by(.shl, x, 8), try m.by(.@"and", try m.by(.shr, x, 8), 0xff)),
            .i32 => {
                const b1 = try m.mask(0x00ff_00ff_00ff_00ff);
                x = try m.two(.@"or", try m.by(.shl, try m.two(.@"and", x, b1), 8), try m.two(.@"and", try m.by(.shr, x, 8), b1));
                x = try m.two(.@"or", try m.by(.shl, x, 16), try m.by(.shr, x, 16));
            },
            else => return error.Unsupported,
        },
        else => return error.Unsupported,
    }
    const j = &f.insts[v];
    j.op = .copy;
    j.a = x;
    j.b = none;
    j.c = none;
    j.imm = 0;
}
/// A register and 12 bits, or, with 64 of them, two registers.
fn address(f: *Func, v: V, known: *Known, conf: Config) Error!void {
    const i = f.insts[v];
    var a = i.a;
    var off = i.imm;
    if (i.b != none) {
        if (!conf.la32 and i.scale == 0 and off == 0 and f.insts[a].op != .slot) return;
        if (f.insts[a].op == .slot) {
            a = try known.get(f, v, .{ .op = .lea, .ty = f.ptr, .a = a });
        }
        a = try known.get(f, v, .{ .op = .lea, .ty = f.ptr, .a = a, .b = i.b, .scale = i.scale });
    }
    if (f.insts[a].op != .slot and !as.fits12(off)) {
        // The upper part once for all that are near each other.
        const lo = ir.signExtend(off, 12);
        const c = try known.con(f, v, f.ptr, off -% lo);
        a = try known.get(f, v, .{ .op = .add, .ty = f.ptr, .a = a, .b = c });
        off = lo;
    }
    const j = &f.insts[v];
    j.a = a;
    j.b = none;
    j.scale = 0;
    j.imm = off;
}

/// Nothing but zeros above the bits of this narrow value.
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

/// Bit 31 of this i32 is 0, so that its sign extension is its zero extension.
fn positive(f: *const Func, v: V, depth: u32) bool {
    const i = &f.insts[v];
    if (depth == 0) return false;
    return switch (i.op) {
        .setcc, .icmp, .fcmp => true,
        .zext => i.from.size() < 4,
        .load => i.from.isInt() and i.from.size() < 4 and !i.flags.nsw,
        .iconst => i.imm >= 0,
        .shr => i.b == none and i.imm & 31 != 0,
        .@"and" => (if (i.b == none) i.imm >= 0 else i.scale == 0 and positive(f, i.b, depth - 1)) or positive(f, i.a, depth - 1),
        .@"or", .xor => (if (i.b == none) i.imm >= 0 else i.scale == 0 and positive(f, i.b, depth - 1)) and positive(f, i.a, depth - 1),
        .select, .selcc => positive(f, i.b, depth - 1) and positive(f, i.c, depth - 1),
        .copy => positive(f, i.a, depth - 1),
        else => false,
    };
}

/// `x`, an operand of type `ty`, as its 64-bit self.
fn wide(f: *Func, at: V, x: V, ty: Ty, signed: bool, uses: []u32) Error!V {
    if (ty == .i64) return x;
    if (ty == .i32) {
        if (f.typeOf(x) != .i64) return x;
        const e = try f.before(at, .{ .op = .trunc, .ty = .i32, .from = .i64, .a = x });
        uses[e] = 1;
        return e;
    }
    if (f.constOf(x)) |k| if (k == if (signed) ir.signExtend(k, ty.bits()) else ir.zeroExtend(k, ty.bits())) return x;
    if (!signed and clean(f, x, 4)) return x;
    const e = try f.before(at, .{ .op = if (signed) .sext else .zext, .ty = .i32, .from = ty, .a = x });
    uses[e] = 1;
    return e;
}

/// A comparison of whole registers (b `none`: with imm), or a value to test.
const Cond = struct { cc: ir.Cc, a: V, b: V = none, imm: i64 = 0 };

/// What condition `c` asks, computed in front of `at`.
fn condition(f: *Func, at: V, c: V, uses: []u32) Error!Cond {
    const d = f.insts[c];
    if (d.op == .icmp and d.ty.isInt()) {
        if (at != c) sel.release(f, c, uses);
        // One bit that `andi` cannot name, against 0: moved to the sign.
        if (d.b == none and d.imm == 0 and (d.cc == .eq or d.cc == .ne)) {
            const e = f.insts[d.a];
            if (e.op == .@"and" and e.ty == d.ty) if (if (e.b == none) e.imm else f.constOf(e.b)) |m| if (single(m, e.ty)) |n| if (n > 11) {
                sel.release(f, d.a, uses);
                if (e.b != none) uses[e.b] -= 1;
                const x = try f.before(at, .{ .op = .shl, .ty = f.ptr, .a = e.a, .imm = @as(i64, f.ptr.bits()) - 1 - n });
                uses[x] = 1;
                return .{ .cc = if (d.cc == .eq) .sge else .slt, .a = x };
            };
        }
        const a = try wide(f, at, d.a, d.ty, d.cc.isSigned(), uses);
        const b = if (d.b == none) none else if (d.b == d.a) a else try wide(f, at, d.b, d.ty, d.cc.isSigned(), uses);
        return .{ .cc = d.cc, .a = a, .b = b, .imm = d.imm };
    }
    if (d.op == .fcmp) {
        if (at == c) return error.Unsupported; // `lower` does those
        return .{ .cc = .ne, .a = c };
    }
    if (clean(f, c, 4)) return .{ .cc = .ne, .a = c };
    const e = try f.before(at, .{ .op = .@"and", .ty = .i32, .a = c, .imm = 0xff });
    uses[e] = 1;
    return .{ .cc = .ne, .a = e };
}

fn lower(f: *Func, v: V, uses: []u32, conf: Config) Error!void {
    const i = &f.insts[v];
    switch (i.op) {
        .cbr => {
            const d = f.insts[i.a];
            if (d.op == .fcmp) {
                sel.release(f, i.a, uses);
                i.op = .brcc;
                i.cc = d.cc;
                i.from = d.ty;
                i.a = d.a;
                i.b = d.b;
                i.imm = 0;
                return;
            }
            var c = try condition(f, v, i.a, uses);
            if (c.b == none) toZero(&c.cc, &c.imm);
            if (c.b == none and c.imm != 0) {
                c.b = try f.before(v, .{ .op = .iconst, .ty = f.ptr, .imm = c.imm });
                uses[c.b] = 1;
            }
            const j = &f.insts[v];
            j.op = .brcc;
            j.cc = c.cc;
            j.a = c.a;
            j.b = c.b;
            j.imm = 0;
        },
        .select => {
            var c = try condition(f, v, i.a, uses);
            if (c.b == none) toZero(&c.cc, &c.imm);
            if (c.b != none or c.imm != 0 or (c.cc != .eq and c.cc != .ne)) {
                const eq = c.cc == .eq or c.cc == .ne;
                const e = if (eq)
                    // Any bit that differs.
                    try f.before(v, .{ .op = .xor, .ty = f.ptr, .a = c.a, .b = c.b, .imm = c.imm })
                else
                    try compare(f, v, c, uses);
                uses[e] = 1;
                c = .{ .cc = if (eq) c.cc else .ne, .a = e };
                if (eq) try whole(f, e, uses);
            }
            const j = &f.insts[v];
            j.op = .selcc;
            j.cc = c.cc;
            j.a = c.a;
        },
        .icmp => {
            if (uses[v] == 0) return;
            const c = try condition(f, v, v, uses);
            var x = c;
            if (x.b == none and !compares(x.cc, x.imm)) {
                x.b = try f.before(v, .{ .op = .iconst, .ty = f.ptr, .imm = x.imm });
                uses[x.b] = 1;
            }
            const j = &f.insts[v];
            j.op = .setcc;
            j.ty = .i8;
            j.cc = x.cc;
            j.from = .void;
            j.a = x.a;
            j.b = x.b;
            j.imm = x.imm;
        },
        .fcmp => {
            i.op = .setcc;
            i.from = i.ty;
            i.ty = .i8;
        },
        .add => {
            if (i.b == none or (i.ty != .i64 and i.ty != .i32)) return;
            for ([_][2]V{ .{ i.b, i.a }, .{ i.a, i.b } }) |p| {
                const d = f.insts[p[0]];
                if (d.op != .shl or d.b != none or d.ty != i.ty or uses[p[0]] != 1 or p[0] == p[1] or d.imm < 1 or d.imm > 4) continue;
                i.op = .lea;
                i.imm = 0;
                i.a = p[1];
                i.b = d.a;
                i.scale = @intCast(d.imm);
                f.remove(p[0]);
                break;
            }
        },
        .@"and", .@"or", .xor => {
            if (i.op == .@"or" and conf.s and turn(f, v, uses)) return;
            if (i.op == .@"and" and i.b == none) return part(f, v, uses);
            if (!conf.s or i.op == .xor or i.b == none or i.a == i.b) return;
            for ([_][2]V{ .{ i.b, i.a }, .{ i.a, i.b } }) |p| {
                const d = f.insts[p[0]];
                if (uses[p[0]] != 1 or d.ty != i.ty) continue;
                if (d.op != .not and !(d.op == .xor and d.b == none and d.imm == -1)) continue;
                i.a = p[1];
                i.b = d.a;
                i.scale = 1; // the other way around
                f.remove(p[0]);
                break;
            }
        },
        .zext, .sext => if (i.ty.isInt()) {
            if (sel.foldableLoad(f, i.a, v, uses) and f.insts[i.a].from == .void and f.insts[i.a].ty == i.from) {
                const d = f.insts[i.a];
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
        else => {},
    }
}
/// (x >> n) & ones: some bits from the middle.
fn part(f: *Func, v: V, uses: []u32) void {
    const i = &f.insts[v];
    const n = ones(i.imm) orelse return;
    const d = f.insts[i.a];
    // Below the sign, so that the kind of shift and what lies above an i32 do not matter.
    if ((d.op != .shr and d.op != .sar) or d.b != none or d.ty != i.ty or d.ty.size() < 4) return;
    if (uses[i.a] != 1 or d.imm <= 0 or d.imm + n > i.ty.bits() - 1) return;
    const old = i.a;
    i.op = .extr;
    i.a = d.a;
    i.imm = d.imm;
    i.scale = n;
    f.remove(old);
}
/// `setcc` for `c`, in front of `at`.
fn compare(f: *Func, at: V, c: Cond, uses: []u32) Error!V {
    var b = c.b;
    if (b == none and !compares(c.cc, c.imm)) {
        b = try f.before(at, .{ .op = .iconst, .ty = f.ptr, .imm = c.imm });
        uses[b] = 1;
    }
    return f.before(at, .{ .op = .setcc, .ty = .i8, .cc = c.cc, .a = c.a, .b = b, .imm = c.imm });
}
/// The constant of the logical operation `v` goes into a register if it must.
fn whole(f: *Func, v: V, uses: []u32) Error!void {
    const i = f.insts[v];
    if (i.b != none or as.fitsU12(i.imm)) return;
    const c = try f.before(v, .{ .op = .iconst, .ty = f.ptr, .imm = i.imm });
    uses[c] = 1;
    f.insts[v].b = c;
    f.insts[v].imm = 0;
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

/// Whole registers on the stack: what `ld` brings back is what was there.
fn full(f: *const Func, ty: Ty) Ty {
    return if (ty.isInt()) f.ptr else ty;
}
/// Where register `g` is saved, below what has been saved down to `off`.
fn below(conf: Config, off: i64, g: u8) i64 {
    // The tables for unwinding count in words, also where floats have only half of one.
    const n: i64 = if (g < vec or !conf.d) conf.word().size() else 8;
    return std.mem.alignBackward(i64, off - n, n);
}
fn loadOp(ty: Ty, signed: bool) Error!as.Op {
    return switch (ty) {
        .i8 => if (signed) .ld_b else .ld_bu,
        .i16 => if (signed) .ld_h else .ld_hu,
        .i32 => if (signed) .ld_w else .ld_wu,
        .i64 => .ld_d,
        .f32 => .fld_s,
        .f64 => .fld_d,
        else => error.Unsupported,
    };
}
fn storeOp(ty: Ty) Error!as.Op {
    return switch (ty) {
        .i8 => .st_b,
        .i16 => .st_h,
        .i32 => .st_w,
        .i64 => .st_d,
        .f32 => .fst_s,
        .f64 => .fst_d,
        else => error.Unsupported,
    };
}
/// The same with an index instead of a constant.
fn indexed(op: as.Op) Error!as.Op {
    return switch (op) {
        .ld_b => .ldx_b,
        .ld_bu => .ldx_bu,
        .ld_h => .ldx_h,
        .ld_hu => .ldx_hu,
        .ld_w => .ldx_w,
        .ld_wu => .ldx_wu,
        .ld_d => .ldx_d,
        .fld_s => .fldx_s,
        .fld_d => .fldx_d,
        .st_b => .stx_b,
        .st_h => .stx_h,
        .st_w => .stx_w,
        .st_d => .stx_d,
        .fst_s => .fstx_s,
        .fst_d => .fstx_d,
        else => error.Unsupported,
    };
}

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
        /// Slots and arguments of calls, below the saved registers and the record.
        size: i64,
        top: i64,
        saved: []const u8,
        record: bool,
        realign: u32,

        fn out(e: *Self, m0: M) !void {
            if (!e.conf.has(as.info(m0.op).x)) return error.Unsupported;
            var m = m0;
            if (!e.conf.s) switch (m.op) {
                .beqz, .bnez => {
                    m.op = if (m.op == .beqz) .beq else .bne;
                    m.b = as.zero;
                },
                else => {},
            };
            if (e.conf.la32) m.op = as.narrow(m.op) orelse return error.Unsupported;
            if (!e.conf.s and !as.inReduced(m.op)) return error.Unsupported;
            m.loc = e.loc;
            try e.sink.inst(m);
        }
        fn reg(e: *Self, v: V) Error!u8 {
            if (v == none) return as.zero;
            const g = e.r.reg[v];
            if (g == ra.no_reg) return error.Unsupported;
            return g;
        }
        /// Operand `k` of `v`, where a constant 0 is the zero register.
        fn orZero(e: *Self, v: V, k: u32) Error!u8 {
            const x = e.f.operand(v, k).?.*;
            if (x != none and Target.isDirect(e.f, v, k)) return if (e.f.insts[x].op == .slot) error.Unsupported else as.zero;
            return e.reg(x);
        }
        fn three(e: *Self, op: as.Op, d: u8, a: u8, b: u8) !void {
            try e.out(.{ .op = op, .d = d, .a = a, .b = b });
        }
        fn imm(e: *Self, op: as.Op, d: u8, a: u8, x: i64) !void {
            try e.out(.{ .op = op, .d = d, .a = a, .imm = x });
        }
        fn slotMem(e: *Self, slot: u32, off: i64) emit.Mem {
            return .{ .base = sp, .disp = @intCast(@as(i64, e.f.slots[slot].off) + off) };
        }
        /// Between the two kinds of registers the bits stay.
        fn copy(e: *Self, ty: Ty, d: u8, s: u8) !void {
            if (d == s) return;
            const dbl = ty.size() == 8;
            if (d >= vec and s >= vec) return e.three(if (dbl) .fmov_d else .fmov_s, d, s, 0);
            if (d >= vec) return e.three(if (dbl) .movgr2fr_d else .movgr2fr_w, d, s, 0);
            if (s >= vec) return e.three(if (dbl) .movfr2gr_d else .movfr2gr_s, d, s, 0);
            try e.three(.@"or", d, s, 0);
        }
        fn movImm(e: *Self, d: u8, x: i64) !void {
            var buf: [as.li_max]M = undefined;
            for (as.li(d, if (e.conf.la32) ir.signExtend(x, 32) else x, &buf)) |m| try e.out(m);
        }
        /// d <- a + x; both may be the stack pointer.
        fn addImm(e: *Self, op: as.Op, d: u8, a: u8, x: i64) !void {
            if (x == 0 and op == .addi_d) return e.copy(.i64, d, a);
            if (as.fits12(x)) return e.imm(op, d, a, x);
            if (d != sp and x >= -4096 and x <= 4094) {
                const half: i64 = if (x < 0) -2048 else 2047;
                try e.imm(op, d, a, half);
                return e.imm(op, d, d, x - half);
            }
            if (a == t1) return error.Unsupported;
            try e.movImm(t1, x);
            try e.three(if (op == .addi_d) .add_d else .add_w, d, a, t1);
        }
        /// `op` between a register (d or b) and [base + off].
        fn access(e: *Self, op: as.Op, x: u8, base: u8, off: i64) !void {
            var a = base;
            var o = off;
            if (!as.fits12(o)) {
                const lo = ir.signExtend(o, 12);
                try e.movImm(t2, o - lo);
                try e.three(.add_d, t2, t2, a);
                a = t2;
                o = lo;
            }
            const s = as.info(op).f == .s;
            try e.out(.{ .op = op, .d = if (s) 0 else x, .b = if (s) x else 0, .a = a, .imm = o });
        }
        fn memory(e: *Self, op: as.Op, x: u8, i: *const ir.Inst) !void {
            if (i.b != none) {
                if (i.scale != 0 or i.imm != 0) return error.Unsupported;
                const y = try indexed(op);
                const s = as.info(y).f == .sx;
                return e.out(.{ .op = y, .d = if (s) 0 else x, .b = if (s) x else 0, .a = try e.reg(i.a), .c = try e.reg(i.b) });
            }
            const d = &e.f.insts[i.a];
            if (d.op == .slot) return e.access(op, x, sp, e.slotMem(d.aux, d.imm + i.imm).disp);
            try e.access(op, x, try e.reg(i.a), i.imm);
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
                s = .{ .mem = e.slotMem(e.r.slot[v], 0) };
            } else return error.Unsupported;
            try e.push(d, s, full(e.f, ty));
        }
        fn push(e: *Self, d: Place, s: Place, ty: Ty) Error!void {
            if (std.meta.eql(d, s)) return;
            if (e.nm == e.moves.len) return error.NoSpace;
            e.moves[e.nm] = .{ .d = d, .s = s, .ty = ty };
            e.nm += 1;
        }
        pub fn one(e: *Self, m: emit.Move) !void {
            // Memory to memory, whatever it is, goes through a general register.
            const plain: Ty = Ty.int(m.ty.size());
            switch (m.d) {
                .reg => |d| switch (m.s) {
                    .reg => |s| try e.copy(m.ty, d, s),
                    .imm => |x| try e.movImm(d, x),
                    .mem => |x| try e.access(try loadOp(if (d < vec) plain else m.ty, true), d, x.base, x.disp),
                    .addr => |x| try e.addImm(.addi_d, d, x.base, x.disp),
                },
                .mem => |d| switch (m.s) {
                    .reg => |s| try e.access(try storeOp(if (s < vec) plain else m.ty), s, d.base, d.disp),
                    .imm => |x| {
                        if (x != 0) try e.movImm(t1, x);
                        try e.access(try storeOp(plain), if (x == 0) as.zero else t1, d.base, d.disp);
                    },
                    .mem => |x| {
                        if (plain == .i64 and e.conf.la32) {
                            try e.access(.fld_d, v1, x.base, x.disp);
                            return e.access(.fst_d, v1, d.base, d.disp);
                        }
                        try e.access(try loadOp(plain, true), t1, x.base, x.disp);
                        try e.access(try storeOp(plain), t1, d.base, d.disp);
                    },
                    .addr => |x| {
                        try e.addImm(.addi_d, t1, x.base, x.disp);
                        try e.access(try storeOp(e.f.ptr), t1, d.base, d.disp);
                    },
                },
                else => return error.Unsupported,
            }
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
                try e.move(p, f.inputs(v)[k], f.insts[v].ty);
            }
        }

        /// The upper part of the frame, from the top: the return address, the caller's frame
        /// pointer, the saved registers.
        fn saves(e: *Self, save: bool) !void {
            var off: i64 = 0;
            if (e.record) for ([_]u8{ lr, fp }) |g| {
                off = below(e.conf, off, g);
                try e.saveOne(save, g, e.top + off);
            };
            for (e.saved) |g| {
                off = below(e.conf, off, g);
                try e.saveOne(save, g, e.top + off);
            }
        }
        fn saveOne(e: *Self, save: bool, g: u8, off: i64) !void {
            const ty: Ty = if (g < vec) e.f.ptr else if (e.conf.d) .f64 else .f32;
            try e.access(if (save) try storeOp(ty) else try loadOp(ty, true), g, sp, off);
        }
        /// For whoever finds the way back up the stack: `Code.unwind`.
        fn frame(e: *Self, op: Unwind.Op) !void {
            if (!e.conf.naked) try e.sink.frame(op);
        }
        /// The saved registers, by where they are below the stack pointer the caller had.
        fn savedAt(e: *Self, save: bool) !void {
            const above = e.conf.above();
            var off: i64 = 0;
            if (e.record) for ([_]u8{ lr, fp }) |g| {
                off = below(e.conf, off, g);
                try e.frame(if (save) .{ .saved = .{ .reg = g, .off = off - above } } else .{ .restored = g });
            };
            for (e.saved) |g| {
                off = below(e.conf, off, g);
                try e.frame(if (save) .{ .saved = .{ .reg = g, .off = off - above } } else .{ .restored = g });
            }
        }
        /// Makes room for the slots.
        fn down(e: *Self) !void {
            var size = e.size;
            if (e.conf.probe and size >= page) {
                try e.movImm(t1, page);
                if (size < 3 * page) {
                    while (size >= page) : (size -= page) try e.touch();
                } else {
                    try e.movImm(t0, size & -page);
                    try e.three(.sub_d, t0, sp, t0);
                    try e.touch();
                    try e.out(.{ .op = .bne, .a = sp, .b = t0, .imm = -2 });
                    size &= page - 1;
                }
            }
            if (size != 0) try e.addImm(.addi_d, sp, sp, -size);
        }
        fn touch(e: *Self) !void {
            try e.three(.sub_d, sp, sp, t1);
            try e.access(.st_b, as.zero, sp, 0);
        }
        fn enter(e: *Self) !void {
            const above = e.conf.above();
            if (above != 0) {
                try e.addImm(.addi_d, sp, sp, -above);
                const n: i64 = e.f.ptr.size();
                for (0..8) |k| try e.access(try storeOp(e.f.ptr), @intCast(a0 + k), sp, n * @as(i64, @intCast(k)));
            }
            if (e.top != 0) try e.addImm(.addi_d, sp, sp, -e.top);
            if (e.top + above != 0) try e.frame(.{ .cfa = .{ .reg = sp, .off = e.top + above } });
            try e.saves(true);
            try e.savedAt(true);
            if (e.record) {
                try e.addImm(.addi_d, fp, sp, e.top);
                try e.frame(.{ .cfa = .{ .reg = fp, .off = above } });
            }
            if (e.size != 0) {
                try e.down();
                if (!e.record) try e.frame(.{ .cfa = .{ .reg = sp, .off = e.top + e.size + above } });
            }
            // Zeros into its lowest bits.
            if (e.realign == 0) return;
            if (e.conf.s) return e.imm(.bstrins_d, sp, as.zero, as.field(0, @ctz(e.realign)));
            try e.movImm(t0, -@as(i64, e.realign));
            try e.three(.@"and", sp, sp, t0);
        }
        /// `last`: the return, or the jump of a tail call.
        fn leave(e: *Self, last: M) !void {
            const back = e.top + e.conf.above();
            if (back + e.size != 0) try e.frame(.remember);
            if (e.realign != 0) {
                try e.addImm(.addi_d, sp, fp, -e.top);
            } else if (e.size != 0) try e.addImm(.addi_d, sp, sp, e.size);
            if (back + e.size != 0) try e.frame(.{ .cfa = .{ .reg = sp, .off = back } });
            try e.saves(false);
            if (back != 0) {
                try e.savedAt(false);
                try e.addImm(.addi_d, sp, sp, back);
                try e.frame(.{ .cfa = .{ .reg = sp, .off = 0 } });
            }
            try e.out(last);
            if (back + e.size != 0) try e.frame(.recall);
        }

        /// A comparison of `a` with `b`, or with x where `b` is null, as 0 or 1 in `d`.
        fn compared(e: *Self, cc: ir.Cc, d: u8, a: u8, b_: ?u8, x: i64) !void {
            const u = !cc.isSigned();
            const lt: as.Op = if (u) .sltu else .slt;
            const b = b_ orelse {
                const lti: as.Op = if (u) .sltui else .slti;
                switch (cc) {
                    .eq, .ne => {
                        var y = a;
                        if (x != 0) {
                            if (as.fitsU12(x)) try e.imm(.xori, d, a, x) else try e.imm(.addi_d, d, a, 0 -% x);
                            y = d;
                        }
                        if (cc == .eq) try e.imm(.sltui, d, y, 1) else try e.three(.sltu, d, 0, y);
                    },
                    .slt, .ult, .sge, .uge => try e.imm(lti, d, a, x),
                    else => try e.imm(lti, d, a, x + 1),
                }
                switch (cc) {
                    .sge, .uge, .sgt, .ugt => try e.imm(.xori, d, d, 1),
                    else => {},
                }
                return;
            };
            switch (cc) {
                .eq, .ne => {
                    try e.three(.xor, d, a, b);
                    if (cc == .eq) try e.imm(.sltui, d, d, 1) else try e.three(.sltu, d, 0, d);
                },
                .slt, .ult => try e.three(lt, d, a, b),
                .sgt, .ugt => try e.three(lt, d, b, a),
                .sge, .uge => {
                    try e.three(lt, d, a, b);
                    try e.imm(.xori, d, d, 1);
                },
                .sle, .ule => {
                    try e.three(lt, d, b, a);
                    try e.imm(.xori, d, d, 1);
                },
            }
        }
        /// fcc0 <- a comparison of floats of type `ty`. Except for `ne`, false for what is not a number.
        fn flag(e: *Self, cc: ir.Cc, ty: Ty, a: u8, b: u8) !void {
            const dbl = ty == .f64;
            const op: as.Op = switch (cc) {
                .eq => if (dbl) .fcmp_ceq_d else .fcmp_ceq_s,
                .ne => if (dbl) .fcmp_cune_d else .fcmp_cune_s,
                .ult, .ugt => if (dbl) .fcmp_clt_d else .fcmp_clt_s,
                .ule, .uge => if (dbl) .fcmp_cle_d else .fcmp_cle_s,
                else => return error.Unsupported,
            };
            const swap = cc == .ugt or cc == .uge;
            try e.three(op, fcc0, if (swap) b else a, if (swap) a else b);
        }
        fn branch(e: *Self, t: *const ir.Inst, not: bool, to: B) !void {
            var a = try e.reg(t.a);
            if (t.from != .void) {
                try e.flag(t.cc, t.from, a, try e.reg(t.b));
                return e.out(.{ .op = if (not) .bceqz else .bcnez, .a = fcc0, .aux = to });
            }
            const cc = if (not) t.cc.invert() else t.cc;
            var b = try e.reg(t.b);
            // These reach further.
            if (b == as.zero and (cc == .eq or cc == .ne)) return e.out(.{ .op = if (cc == .eq) .beqz else .bnez, .a = a, .aux = to });
            const op: as.Op = switch (cc) {
                .eq => .beq,
                .ne => .bne,
                .slt, .sgt => .blt,
                .sge, .sle => .bge,
                .ult, .ugt => .bltu,
                .uge, .ule => .bgeu,
            };
            switch (cc) {
                .sgt, .sle, .ugt, .ule => std.mem.swap(u8, &a, &b),
                else => {},
            }
            try e.out(.{ .op = op, .a = a, .b = b, .aux = to });
        }
        /// The low `n` bits of `a`, zeros above.
        fn low(e: *Self, d: u8, a: u8, n: u32) !void {
            if (n <= 12) return e.imm(.andi, d, a, (@as(i64, 1) << @intCast(n)) - 1);
            try e.middle(d, a, 0, n);
        }
        /// `n` bits of `a` from bit `lo` on, zeros above.
        fn middle(e: *Self, d: u8, a: u8, lo: i64, n: u32) !void {
            if (e.conf.s) return e.imm(.bstrpick_d, d, a, as.field(@intCast(lo), n));
            const rest = @as(i64, e.f.ptr.bits()) - n;
            try e.imm(.slli_d, d, a, rest - lo);
            try e.imm(.srli_d, d, d, rest);
        }
        /// d <- (a << n) + b; `d` may be either of them.
        fn scaled(e: *Self, w: bool, d: u8, a: u8, n: u8, b: u8) !void {
            if (n == 0) return e.three(if (w) .add_w else .add_d, d, a, b);
            if (n <= 4 and e.conf.s) return e.out(.{ .op = if (w) .sladd_w else .sladd_d, .d = d, .a = a, .b = b, .imm = n });
            try e.imm(.slli_d, t1, a, n);
            try e.three(if (w) .add_w else .add_d, d, t1, b);
        }
        /// d <- the f64 whose upper half is `hi` and whose lower one is zero.
        fn upper(e: *Self, d: u8, hi: i64) !void {
            try e.three(.movgr2fr_w, d, as.zero, 0);
            try e.movImm(t1, hi);
            try e.three(.movgr2frh_w, d, t1, 0);
        }
        /// An f64 without what is behind its point, for a processor without integers of 64 bits.
        fn rounded(e: *Self, how: i64, d: u8, a: u8) !void {
            const fcc1 = 1;
            if (how < 1 or how > 3) return error.Unsupported;
            // From 2^52 on there is nothing behind the point; not a number stays.
            try e.upper(v1, 0x4330_0000);
            try e.three(.fabs_d, v0, a, 0);
            try e.three(.fcmp_clt_d, fcc0, v0, v1);
            // Next to 2^52 there are no fractions: adding it rounds, and taking it away again
            // leaves the rest. Towards zero is down, without the sign.
            if (how != 3) try e.three(.fcopysign_d, v1, v1, a);
            try e.three(.fadd_d, v0, if (how == 3) v0 else a, v1);
            try e.three(.fsub_d, v0, v0, v1);
            var x = a;
            if (how == 3) {
                try e.three(.fabs_d, v1, a, 0);
                x = v1;
            }
            // One too far to the other side?
            if (how == 2) try e.three(.fcmp_clt_d, fcc1, v0, x) else try e.three(.fcmp_clt_d, fcc1, x, v0);
            try e.upper(v1, if (how == 2) -0x4010_0000 else 0x3ff0_0000);
            try e.three(.fsub_d, v1, v0, v1);
            try e.out(.{ .op = .fsel, .d = v0, .a = v0, .b = v1, .c = fcc1 });
            // -0.5 becomes -0.
            try e.three(.fcopysign_d, v0, v0, a);
            try e.out(.{ .op = .fsel, .d = d, .a = a, .b = v0, .c = fcc0, .from = .f64 });
        }

        /// swap, fetchadd and cas; the result is sign-extended from 32 bits, or the narrow
        /// value with garbage above.
        fn exclusive(e: *Self, v: V) !void {
            const i = &e.f.insts[v];
            const d = e.r.reg[v];
            const a = try e.reg(i.a);
            const c = try e.reg(i.c);
            const o = i.flags.ordered;
            const x = i.ty == .i64;
            if (i.ty.size() >= 4) {
                if (i.op != .cas and e.conf.la32) {
                    // No instruction does it at once.
                    if (o) try e.out(.{ .op = .dbar, .imm = across });
                    try e.imm(.ll_w, d, a, 0);
                    try e.three(if (i.op == .swap) .@"or" else .add_w, t2, c, if (i.op == .swap) as.zero else d);
                    try e.imm(.sc_w, t2, a, 0);
                    try e.out(.{ .op = .beqz, .a = t2, .imm = -3 });
                    if (o) try e.out(.{ .op = .dbar, .imm = across });
                    return;
                }
                if (i.op != .cas) return e.three(if (i.op == .swap)
                    (if (o) (if (x) .amswap_db_d else .amswap_db_w) else if (x) .amswap_d else .amswap_w)
                else if (o) (if (x) .amadd_db_d else .amadd_db_w) else if (x) .amadd_d else .amadd_w, d, a, c);
                const b = try e.reg(i.b);
                try e.imm(if (x) .ll_d else .ll_w, d, a, 0);
                try e.out(.{ .op = .bne, .a = d, .b = c, .imm = 5 });
                try e.three(.@"or", t2, b, 0);
                try e.imm(if (x) .sc_d else .sc_w, t2, a, 0);
                try e.out(.{ .op = .beqz, .a = t2, .imm = -4 });
                try e.out(.{ .op = .b, .imm = 2 });
                return e.failed(o);
            }
            // The word around it, and how far up it sits there; shifts look at 5 bits only.
            if (e.conf.s) {
                try e.three(.@"or", t0, a, 0);
                try e.imm(.bstrins_d, t0, as.zero, as.field(0, 2));
            } else {
                try e.imm(.addi_d, t0, as.zero, -4);
                try e.three(.@"and", t0, a, t0);
            }
            try e.imm(.slli_d, t1, a, 3);
            try e.imm(.ll_w, d, t0, 0);
            const n: u32 = i.ty.bits();
            // Instructions of `low`.
            const k: i64 = if (n > 12 and !e.conf.s) 2 else 1;
            var back: i64 = 1;
            var new = c;
            if (i.op == .cas) {
                new = try e.reg(i.b);
                try e.three(.srl_w, t2, d, t1);
                try e.three(.xor, t2, t2, c);
                try e.low(t2, t2, n);
                // Past the store and its loop.
                try e.out(.{ .op = .bnez, .a = t2, .imm = 8 + k });
                back += 3 + k;
            }
            // The bits of the word that change.
            if (i.op == .fetchadd) {
                try e.three(.sll_w, t2, new, t1);
                try e.three(.add_w, t2, t2, d);
                try e.three(.xor, t2, t2, d);
                try e.three(.srl_w, t2, t2, t1);
                back += 4;
            } else {
                try e.three(.srl_w, t2, d, t1);
                try e.three(.xor, t2, t2, new);
                back += 2;
            }
            try e.low(t2, t2, n);
            try e.three(.sll_w, t2, t2, t1);
            try e.three(.xor, t2, t2, d);
            try e.imm(.sc_w, t2, t0, 0);
            back += 3 + k;
            try e.out(.{ .op = .beqz, .a = t2, .imm = -back });
            if (i.op == .cas) {
                try e.out(.{ .op = .b, .imm = 2 });
                try e.failed(o);
            }
            try e.three(.srl_w, d, d, t1);
        }
        /// After a `cas` that has not stored: `ll` alone keeps nothing behind it.
        fn failed(e: *Self, ordered: bool) !void {
            try e.out(.{ .op = .dbar, .imm = if (ordered) across else same_place });
        }

        fn inst(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            const ty = i.ty;
            const w = ty == .i32;
            const dbl = ty == .f64;
            switch (i.op) {
                .nop, .phi, .param, .callres, .slot, .br, .brcc, .invoke, .unreach => {},
                .iconst => {
                    if (d == ra.no_reg) return;
                    if (!ty.isSse()) return e.movImm(d, i.imm);
                    const it = Ty.int(ty.size());
                    const x = ir.signExtend(i.imm, it.bits());
                    if (dbl and e.conf.la32) {
                        for ([_]i64{ x, x >> 32 }, [_]as.Op{ .movgr2fr_w, .movgr2frh_w }) |bits32, op| {
                            const half = ir.signExtend(bits32, 32);
                            if (half != 0) try e.movImm(t1, half);
                            try e.three(op, d, if (half == 0) as.zero else t1, 0);
                        }
                        return;
                    }
                    if (x != 0) try e.movImm(t1, x);
                    try e.copy(ty, d, if (x == 0) as.zero else t1);
                },
                .sym => try e.out(.{ .op = .sym, .d = d, .aux = i.aux, .imm = i.imm }),
                .add => {
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.addImm(if (w) .addi_w else .addi_d, d, a, i.imm);
                    try e.three(if (w) .add_w else .add_d, d, a, try e.reg(i.b));
                },
                .sub, .neg => {
                    const a = if (i.op == .neg) as.zero else try e.orZero(v, 0);
                    try e.three(if (w) .sub_w else .sub_d, d, a, try e.reg(if (i.op == .neg) i.a else i.b));
                },
                .@"and", .@"or", .xor => {
                    const a = try e.reg(i.a);
                    if (i.b != none) {
                        const not = i.scale == 1;
                        return e.three(switch (i.op) {
                            .@"and" => if (not) .andn else .@"and",
                            .@"or" => if (not) .orn else .@"or",
                            else => .xor,
                        }, d, a, try e.reg(i.b));
                    }
                    if (as.fitsU12(i.imm)) return e.imm(switch (i.op) {
                        .@"and" => .andi,
                        .@"or" => .ori,
                        else => .xori,
                    }, d, a, i.imm);
                    if (i.op != .@"and") return error.Unsupported;
                    if (ones(i.imm)) |n| return e.low(d, a, n);
                    const zeros = hole(i.imm) orelse return error.Unsupported;
                    try e.copy(.i64, d, a);
                    try e.imm(.bstrins_d, d, as.zero, zeros);
                },
                .not => try e.three(.nor, d, try e.reg(i.a), 0),
                .mul => try e.three(if (w) .mul_w else .mul_d, d, try e.reg(i.a), try e.reg(i.b)),
                .extr => {
                    const a = try e.reg(i.a);
                    if (i.scale != 0) return e.middle(d, a, i.imm, i.scale);
                    try e.imm(if (w) .rotri_w else .rotri_d, d, a, i.imm);
                },
                .shl, .shr, .sar => {
                    const a = try e.reg(i.a);
                    // `sel.prepare` has made narrow right shifts 32 bits wide.
                    if (i.b == none) {
                        const n = i.imm & @as(i64, if (ty == .i64) 63 else 31);
                        return e.imm(switch (i.op) {
                            .shl => if (w) .slli_w else .slli_d,
                            .shr => if (w) .srli_w else .srli_d,
                            else => if (w) .srai_w else .srai_d,
                        }, d, a, n);
                    }
                    const l = ty != .i64;
                    try e.three(switch (i.op) {
                        .shl => if (l) .sll_w else .sll_d,
                        .shr => if (l) .srl_w else .srl_d,
                        else => if (l) .sra_w else .sra_d,
                    }, d, a, try e.reg(i.b));
                },
                .mulhu, .mulhs => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (!w and ty != .i64) return error.Unsupported;
                    try e.three(if (i.op == .mulhu) (if (w) .mulh_wu else .mulh_du) else if (w) .mulh_w else .mulh_d, d, a, b);
                },
                .udiv, .sdiv, .urem, .srem => try e.three(switch (i.op) {
                    .udiv => if (w) .div_wu else .div_du,
                    .sdiv => if (w) .div_w else .div_d,
                    .urem => if (w) .mod_wu else .mod_du,
                    else => if (w) .mod_w else .mod_d,
                }, d, try e.reg(i.a), try e.reg(i.b)),
                .bswap => {
                    const a = try e.reg(i.a);
                    switch (ty) {
                        .i16 => try e.three(.revb_2h, d, a, 0),
                        .i32 => {
                            if (e.conf.la32) {
                                try e.three(.revb_2h, d, a, 0);
                                return e.imm(.rotri_w, d, d, 16);
                            }
                            try e.three(.revb_2w, d, a, 0);
                            try e.imm(.slli_w, d, d, 0);
                        },
                        .i64 => try e.three(.revb_d, d, a, 0),
                        else => return error.Unsupported,
                    }
                },
                .clz, .ctz => {
                    if (!w and ty != .i64) return error.Unsupported;
                    try e.three(if (i.op == .clz) (if (w) .clz_w else .clz_d) else if (w) .ctz_w else .ctz_d, d, try e.reg(i.a), 0);
                },
                .fadd, .fsub, .fmul, .fdiv => try e.three(switch (i.op) {
                    .fadd => if (dbl) .fadd_d else .fadd_s,
                    .fsub => if (dbl) .fsub_d else .fsub_s,
                    .fmul => if (dbl) .fmul_d else .fmul_s,
                    else => if (dbl) .fdiv_d else .fdiv_s,
                }, d, try e.reg(i.a), try e.reg(i.b)),
                .fmin, .fmax => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (ty.isInt()) return error.Unsupported;
                    // The second operand when either is not a number, as the IR says.
                    try e.flag(if (i.op == .fmin) .ult else .ugt, ty, a, b);
                    try e.out(.{ .op = .fsel, .d = d, .a = b, .b = a, .c = fcc0, .from = ty });
                },
                .fma => try e.out(.{ .op = if (dbl) .fmadd_d else .fmadd_s, .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b), .c = try e.reg(i.c) }),
                .fneg, .fabs => {
                    const a = try e.reg(i.a);
                    try e.three(if (i.op == .fneg) (if (dbl) .fneg_d else .fneg_s) else if (dbl) .fabs_d else .fabs_s, d, a, 0);
                },
                .fsqrt => try e.three(if (dbl) .fsqrt_d else .fsqrt_s, d, try e.reg(i.a), 0),
                .fround => {
                    if (dbl and e.conf.la32) return e.rounded(i.imm, d, try e.reg(i.a));
                    const op: as.Op = switch (i.imm) {
                        1 => if (dbl) .ftintrm_l_d else .ftintrm_w_s,
                        2 => if (dbl) .ftintrp_l_d else .ftintrp_w_s,
                        3 => if (dbl) .ftintrz_l_d else .ftintrz_w_s,
                        else => return error.Unsupported,
                    };
                    const a = try e.reg(i.a);
                    // From 2^52 (2^23) on there is nothing behind the point; not a number stays.
                    try e.movImm(t1, if (dbl) 0x4330_0000_0000_0000 else 0x4b00_0000);
                    try e.copy(ty, v1, t1);
                    try e.three(if (dbl) .fabs_d else .fabs_s, v0, a, 0);
                    try e.flag(.ult, ty, v0, v1);
                    try e.three(op, v0, a, 0);
                    try e.three(if (dbl) .ffint_d_l else .ffint_s_w, v0, v0, 0);
                    // -0.5 becomes -0.
                    try e.three(if (dbl) .fcopysign_d else .fcopysign_s, v0, v0, a);
                    try e.out(.{ .op = .fsel, .d = d, .a = a, .b = v0, .c = fcc0, .from = ty });
                },
                .setcc => {
                    if (i.from == .void) return e.compared(i.cc, d, try e.reg(i.a), if (i.b == none) null else try e.reg(i.b), i.imm);
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    try e.flag(i.cc, i.from, a, b);
                    if (e.conf.s) return e.three(.movfcc2gr, d, fcc0, 0);
                    try e.imm(.addi_d, d, as.zero, 1);
                    try e.out(.{ .op = .bcnez, .a = fcc0, .imm = 2 });
                    try e.three(.@"or", d, as.zero, 0);
                },
                .selcc => {
                    const a = try e.reg(i.a);
                    if (!e.conf.s) {
                        var skip: as.Op = if (i.cc == .ne) .bnez else .beqz;
                        // d <- b unless it is there; then c over it unless b was wanted.
                        if (e.isAt(v, 1, d)) {
                            try e.out(.{ .op = skip, .a = a, .imm = 2 });
                            return e.choose(v, 2, d);
                        }
                        if (e.isAt(v, 2, d)) {
                            skip = as.invert(skip);
                            try e.out(.{ .op = skip, .a = a, .imm = 2 });
                            return e.choose(v, 1, d);
                        }
                        try e.choose(v, 1, d);
                        try e.out(.{ .op = skip, .a = a, .imm = 2 });
                        return e.choose(v, 2, d);
                    }
                    const yes: u32 = if (i.cc == .ne) 1 else 2;
                    if (ty.isSse()) {
                        const x = &f.insts[i.a];
                        var one_bit = a;
                        if (x.op != .setcc) {
                            try e.three(.sltu, t1, 0, a);
                            one_bit = t1;
                        }
                        try e.three(.movgr2fcc, fcc0, one_bit, 0);
                        return e.out(.{ .op = .fsel, .d = d, .a = try e.reg(f.operand(v, 3 - yes).?.*), .b = try e.reg(f.operand(v, yes).?.*), .c = fcc0 });
                    }
                    const b = try e.orZero(v, yes);
                    const c = try e.orZero(v, 3 - yes);
                    if (c == as.zero) return e.three(.maskeqz, d, b, a);
                    if (b == as.zero) return e.three(.masknez, d, c, a);
                    try e.three(.maskeqz, t1, b, a);
                    try e.three(.masknez, d, c, a);
                    try e.three(.@"or", d, d, t1);
                },
                .copy => try e.copy(ty, d, try e.reg(i.a)),
                .trunc => {
                    const a = try e.reg(i.a);
                    if (w and f.typeOf(i.a) == .i64) return e.imm(.slli_w, d, a, 0);
                    try e.copy(.i64, d, a);
                },
                .zext => {
                    const a = try e.reg(i.a);
                    if (i.from == .i32) {
                        if (f.typeOf(i.a) == .i32 and positive(f, i.a, 4)) return e.copy(.i64, d, a);
                        return e.low(d, a, 32);
                    }
                    if (a == d and clean(f, i.a, 3)) return;
                    try e.low(d, a, i.from.bits());
                },
                .sext => {
                    const a = try e.reg(i.a);
                    if (!e.conf.s and i.from.size() < 4) {
                        const n = @as(i64, f.ptr.bits()) - i.from.bits();
                        try e.imm(.slli_d, d, a, n);
                        return e.imm(.srai_d, d, d, n);
                    }
                    switch (i.from) {
                        .i8 => try e.three(.sext_b, d, a, 0),
                        .i16 => try e.three(.sext_h, d, a, 0),
                        .i32 => if (f.typeOf(i.a) == .i32) try e.copy(.i64, d, a) else try e.imm(.slli_w, d, a, 0),
                        else => return error.Unsupported,
                    }
                },
                .bitcast => {
                    if (ty.size() < 4 and ty.isSse() != i.from.isSse()) return error.Unsupported;
                    if (ty.size() != i.from.size()) return error.Unsupported;
                    const a = try e.reg(i.a);
                    try e.copy(if (ty.isInt() and i.from.isInt()) .i64 else ty, d, a);
                },
                .pack => {
                    if (!e.conf.la32 or !dbl or i.from != .i32) return error.Unsupported;
                    try e.three(.movgr2fr_w, d, try e.reg(i.a), 0);
                    try e.three(.movgr2frh_w, d, try e.reg(i.b), 0);
                },
                .unpack => {
                    if (!e.conf.la32 or ty != .i32) return error.Unsupported;
                    try e.three(if (i.imm == 0) .movfr2gr_s else .movfrh2gr_s, d, try e.reg(i.a), 0);
                },
                .sitofp => {
                    const x = i.from == .i64;
                    if (!x and i.from != .i32) return error.Unsupported;
                    // The integer goes through the register the float will be in.
                    try e.three(if (x) .movgr2fr_d else .movgr2fr_w, d, try e.reg(i.a), 0);
                    try e.three(if (dbl) (if (x) .ffint_d_l else .ffint_d_w) else if (x) .ffint_s_l else .ffint_s_w, d, d, 0);
                },
                .fptosi => {
                    const x = i.from == .f64;
                    const l = ty == .i64;
                    if (!l and !w) return error.Unsupported;
                    try e.three(if (x) (if (l) .ftintrz_l_d else .ftintrz_w_d) else if (l) .ftintrz_l_s else .ftintrz_w_s, v0, try e.reg(i.a), 0);
                    try e.three(if (l) .movfr2gr_d else .movfr2gr_s, d, v0, 0);
                },
                .fpext, .fptrunc => {
                    if (i.from == ty) return e.copy(ty, d, try e.reg(i.a));
                    try e.three(if (dbl) .fcvt_d_s else .fcvt_s_d, d, try e.reg(i.a), 0);
                },
                .load => {
                    const from = if (i.from == .void) ty else i.from;
                    // An i32 stays sign-extended; the zeros of a wider result are asked for.
                    const signed = if (i.from == .void) from == .i32 else i.flags.nsw or (from == .i32 and w);
                    try e.memory(try loadOp(from, signed), d, i);
                    if (i.flags.ordered) {
                        try e.out(.{ .op = .dbar, .imm = across });
                    } else if (i.flags.@"volatile" and !e.conf.in_order) try e.out(.{ .op = .dbar, .imm = same_place });
                },
                .store => {
                    const x = try e.orZero(v, 2);
                    if (i.flags.ordered) try e.out(.{ .op = .dbar, .imm = across });
                    try e.memory(try storeOp(ty), x, i);
                    // Before every ordered load that follows, too.
                    if (i.flags.ordered) try e.out(.{ .op = .dbar, .imm = across });
                },
                .lea => {
                    const s = &f.insts[i.a];
                    if (s.op == .slot) {
                        const off = e.slotMem(s.aux, s.imm + i.imm).disp;
                        if (i.b == none) return e.addImm(.addi_d, d, sp, off);
                        // The index first: `d` may be its register.
                        const b = try e.reg(i.b);
                        try e.scaled(false, t1, b, i.scale, sp);
                        if (as.fits12(off)) return e.imm(.addi_d, d, t1, off);
                        try e.movImm(t2, off);
                        return e.three(.add_d, d, t1, t2);
                    }
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.addImm(if (w) .addi_w else .addi_d, d, a, i.imm);
                    try e.scaled(w, d, try e.reg(i.b), i.scale, a);
                    if (i.imm != 0) try e.addImm(if (w) .addi_w else .addi_d, d, d, i.imm);
                },
                .reload => try e.one(.{ .d = .{ .reg = d }, .s = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .ty = full(f, ty) }),
                .spill => try e.one(.{ .d = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .s = .{ .reg = try e.reg(i.a) }, .ty = full(f, ty) }),
                .call => {
                    const c = f.call(v);
                    const ar = f.args(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const loc: ir.Loc = @bitCast(ar[k + 1]);
                        // On the stack too an integer fills a register's bytes.
                        const to: Place = if (loc.kind == .stack) .{ .mem = .{ .base = sp, .disp = @intCast(loc.n) } } else .{ .reg = ra.regOf(Target, ar[k + 1]) };
                        try e.move(to, ar[k], f.typeOf(ar[k]));
                    }
                    if (i.a != none) try e.move(.{ .reg = lr }, i.a, f.ptr);
                    try e.flush();
                    if (i.a != none) try e.out(.{ .op = .jirl, .d = lr, .a = lr }) else try e.out(.{ .op = .call, .aux = i.aux });
                    // Only assembly does that. It has to leave the stack pointer as it was.
                    if (e.record and c.gp_clobber & (1 << fp) != 0) {
                        if (e.realign != 0) return error.Unsupported;
                        try e.addImm(.addi_d, fp, sp, e.size + e.top);
                    }
                    if (e.place(v)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.ret[0]) }, full(f, ty));
                    var other = i.next;
                    while (other != none and f.insts[other].op == .callres) : (other = f.insts[other].next) {
                        if (e.place(other)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.place(1 + @as(usize, @intCast(f.insts[other].imm)))) }, full(f, f.insts[other].ty));
                    }
                    try e.flush();
                },
                .swap, .fetchadd, .cas => try e.exclusive(v),
                .fence => if (i.imm != 0) try e.out(.{ .op = .dbar, .imm = across }),
                .frame => switch (i.imm) {
                    0 => try e.access(try loadOp(f.ptr, true), d, fp, below(e.conf, 0, lr)),
                    1, 2 => try e.copy(.i64, d, fp),
                    else => return error.Unsupported,
                },
                .ret => {
                    const ar = f.rets(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const loc: ir.Loc = @bitCast(ar[k + 1]);
                        // On the stack, those of a tail call: where this function's own arguments came.
                        if (loc.kind == .stack and e.conf.varargs) return error.Unsupported;
                        const to: Place = if (loc.kind == .stack) .{ .mem = .{ .base = fp, .disp = @intCast(loc.n) } } else .{ .reg = ra.regOf(Target, ar[k + 1]) };
                        try e.move(to, ar[k], f.typeOf(ar[k]));
                    }
                    try e.flush();
                    switch (i.imm) {
                        0 => try e.leave(.{ .op = .jirl, .a = lr }),
                        1 => try e.leave(.{ .op = .tail, .aux = i.info }),
                        2 => {
                            // The target came in the link register, which gets its old value back
                            // now. The way out needs t2 only for a frame it cannot step over at once.
                            if (e.top > 2047) return error.Unsupported;
                            try e.copy(.i64, t2, lr);
                            try e.leave(.{ .op = .jirl, .a = t2 });
                        },
                        else => return error.Unsupported,
                    }
                },
                .trap => try e.out(.{ .op = .@"break" }),
                else => return error.Unsupported,
            }
        }
        /// Operand `k` of the choice `v` is in `d` already.
        fn isAt(e: *Self, v: V, k: u32, d: u8) bool {
            return !Target.isDirect(e.f, v, k) and e.r.reg[e.f.operand(v, k).?.*] == d;
        }
        /// d <- operand `k` of the choice `v`, in one instruction.
        fn choose(e: *Self, v: V, k: u32, d: u8) !void {
            const s = try e.orZero(v, k);
            if (s == d) return e.imm(.andi, as.zero, as.zero, 0);
            try e.copy(full(e.f, e.f.insts[v].ty), d, s);
        }
    };
}

pub fn run(f: *Func, s: *Scratch, conf: Config, r: *const ra.Result, sink: anytype) !void {
    const mark = s.pos;
    defer s.pos = mark;
    const lay = try emit.layout(f, r);
    var buf: [32]u8 = undefined;
    var n: usize = 0;
    for (0..32) |g| if (((r.used_gp & conf.saved_gp) >> @intCast(g)) & 1 != 0) {
        buf[n] = @intCast(g);
        n += 1;
    };
    for (0..32) |g| if (((r.used_sse & conf.saved_sse) >> @intCast(g)) & 1 != 0) {
        if (n == buf.len) return error.Unsupported;
        buf[n] = @intCast(vec + g);
        n += 1;
    };
    var record = conf.frame or conf.varargs or lay.has_call or lay.need > 16;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .frame or (i.op == .param and @as(ir.Loc, @bitCast(i.aux)).kind == .stack)) record = true;
            if (i.op == .frame and i.imm == 2 and !conf.varargs) return error.Unsupported;
            if (i.op == .ret and i.imm != 0) {
                // An indirect target passes through the link register.
                if (i.imm == 2) record = true;
                const ar = f.rets(v);
                var j: usize = 1;
                while (j < ar.len) : (j += 2) if (@as(ir.Loc, @bitCast(ar[j])).kind == .stack) {
                    record = true;
                };
            }
            if (conf.naked and (i.op == .frame or i.op == .param or i.op == .ret)) return error.Unsupported;
        }
    }
    if (conf.naked) {
        if (lay.size != 0 or lay.need > 16) return error.Unsupported;
        n = 0;
        record = false;
    }
    var down: i64 = 0;
    if (record) for ([_]u8{ lr, fp }) |g| {
        down = below(conf, down, g);
    };
    for (buf[0..n]) |g| down = below(conf, down, g);
    var top: i64 = std.mem.alignForward(i64, -down, 16);
    var size: i64 = std.mem.alignForward(i64, lay.size, @max(16, lay.need));
    if (size >= 1 << 30) return error.Unsupported;
    const realign = lay.need > 16;
    // One step where the saved registers stay in reach.
    if (!realign and top + size < 2048) {
        top += size;
        size = 0;
    }
    var e: E(@TypeOf(sink)) = .{
        .f = f,
        .r = r,
        .conf = conf,
        .sink = sink,
        .moves = try s.take(emit.Move, lay.max_moves),
        .size = size,
        .top = top,
        .saved = buf[0..n],
        .record = record,
        .realign = if (realign) lay.need else 0,
    };
    const fwd = try emit.forward(f, s, &e);
    f.slots_at = .{ .reg = sp };
    f.frame_at = if (record) .{ .reg = fp } else .{};
    try e.enter();
    for (f.rpo[0..f.nr], 0..) |b, k| {
        if (fwd[b] != b) continue;
        try sink.label(b);
        if (b == 0) {
            var v = f.blocks[0].first;
            while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
                const p = e.place(v) orelse continue;
                const ty = full(f, f.insts[v].ty);
                const loc: ir.Loc = @bitCast(f.insts[v].aux);
                if (loc.kind == .stack) {
                    try e.push(p, .{ .mem = .{ .base = fp, .disp = @intCast(conf.above() + loc.n) } }, ty);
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
    sym_size: u16 = 8,
    call_size: u16 = 8,
    /// By symbol instead, for as many as there are; multiples of 4.
    each_sym: []const u16 = &.{},
    each_call: []const u16 = &.{},
    /// Room for what `Unwind` says, no more than there are instructions; empty: nobody asks.
    unwind: []Unwind = &.{},
    nu: usize = 0,

    pub const Ref = struct { at: u32, size: u16, m: M };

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
                if (as.invert(m.op) == m.op) return error.Unsupported; // more than 128 MB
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
        std.mem.writeInt(u32, p.bytes[p.len..][0..4], x, .little);
        p.len += 4;
    }
};

test "branches reach" {
    // A loop of `n` instructions around a branch out of it, short and long.
    const S = struct {
        var m: [40000]M = undefined;
        var at: [40001]u32 = undefined;
        var size: [40000]u16 = undefined;
        var bytes: [160000]u8 = undefined;
    };
    var refs: [4]Code.Ref = undefined;
    for ([_]u32{ 1, 1000, 32764, 32765, 32766, 32767, 39000 }) |n| for ([_]as.Op{ .beq, .beqz }) |op| {
        var labels = @as([3]u32, @splat(none));
        var p: Code = .{ .m = &S.m, .at = &S.at, .size = &S.size, .labels = &labels, .bytes = &S.bytes, .refs = &refs };
        try p.label(0);
        try p.inst(.{ .op = op, .a = 4, .aux = 2 });
        for (0..n) |_| try p.inst(.{ .op = .add_d, .d = 4, .a = 5, .b = 6 });
        try p.label(1);
        try p.inst(.{ .op = .b, .aux = 0 });
        try p.label(2);
        try p.inst(.{ .op = .jirl, .a = 1 });
        try p.finish();
        // 128 KB less one word forwards.
        const far = op == .beq and 4 * n + 8 >= 1 << 17;
        try std.testing.expectEqual(@as(u16, if (far) 8 else 4), p.size[0]);
        try std.testing.expectEqual(4 * n + 8 + p.size[0], p.len);
        const first = as.decode(std.mem.readInt(u32, S.bytes[0..4], .little)).?;
        try std.testing.expectEqual(if (far) as.Op.bne else op, first.op);
        try std.testing.expectEqual(@as(i64, if (far) 8 else 4 * n + 8), first.imm);
        if (far) {
            const second = as.decode(std.mem.readInt(u32, S.bytes[4..8], .little)).?;
            try std.testing.expectEqual(as.Op.b, second.op);
            try std.testing.expectEqual(@as(i64, 4 * n + 8), second.imm);
        }
    };
}
