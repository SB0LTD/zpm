//! MIPS, 32 and 64 bits, both byte orders, releases 1 to 6: instruction selection, what the
//! register allocator has to know, and the output as mips_asm.sig's instructions. The order of
//! the steps is that of x86-64.
//!
//! A value of type i32 always lies in a register of 64 bits sign-extended: the operations of 32
//! bits make that, and they want it (what they do to any other number nobody knows). Above an
//! i8 or i16 there is garbage, as everywhere, so those are added and multiplied as whole
//! registers.
//!
//! `Config.wide` says how wide the registers are, `Func.ptr` how wide an address is: with n32
//! they differ. Where registers have 32 bits, integers of 64 are gone before this file sees them
//! (split64.sig).
//!
//! There are no flags. A branch compares with zero or for equality; other comparisons go through
//! $at. `brcc` keeps the comparison's operands, `selcc` asks whether its operand a is zero.
//!
//! The instruction behind a jump runs before it is taken. Nothing here knows of that: `Code`
//! moves one there where it can, and a `nop` where it cannot.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const loops = @import("loops.sig");
const sel = @import("select.sig");
const ra = @import("regalloc.sig");
const emit = @import("emit.sig");
pub const as = @import("mips_asm.sig");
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
const lr = as.ra;
/// The stack pointer as the function found it (below the saved arguments, see `Config.varargs`).
const fp = as.fp;
/// The address of a function that is called or jumped to: what position-independent code expects
/// to find there.
const t9 = as.t9;
/// No value lives in these. t0 breaks copy cycles; t1 holds constants and comparisons; t2 far
/// addresses.
const t0 = 24;
const t1 = as.at;
const t2 = 15;
const v0 = vec + 8;
const v1 = vec + 10;

pub const Config = struct {
    /// Registers of 64 bits.
    wide: bool = false,
    /// 1, 2 (3 and 5 are the same here) or 6.
    release: u8 = 2,
    /// Floats live in the even registers only, an f64 maybe with its upper half in the next one
    /// (o32).
    even: bool = true,
    /// The processor has registers for floats.
    float: bool = true,
    /// What the stack pointer is a multiple of: 8 in o32, 16 in n32 and n64.
    stack_align: u32 = 8,
    /// Registers a function must give back as it found them: s0-s7; f20-f30, the even ones, in
    /// o32 and n32, f24-f31 in n64.
    saved_gp: u32 = 0x00ff_0000,
    saved_sse: u32 = 0x5550_0000,
    /// A frame record even where nothing needs it.
    frame: bool = false,
    /// The function takes a variable number of arguments. `.above`: it stores a0-a7 right below
    /// the arguments on the stack; `.home`: a0-a3 in the 16 bytes the caller left for them.
    /// `frame` with imm 2 is where that array begins.
    varargs: enum { no, home, above } = .no,
    /// Symbols are reached through $gp, which the function sets first (an instruction `gp` whose
    /// bytes are the caller's, `Code.gp_size`). `.lost`: every call may change it (o32); `.kept`:
    /// the caller of this function wants it back (n32, n64).
    gp: enum { none, lost, kept } = .none,
    /// Nothing but the body: no frame, no return, every register as it comes. A body that needs
    /// more is `error.Unsupported`.
    naked: bool = false,
    /// A large frame touches every page of the stack in turn, so that a full one is noticed.
    probe: bool = false,

    fn word(c: Config) Ty {
        return if (c.wide) .i64 else .i32;
    }
    /// Bytes below the caller's stack pointer that `varargs` stores.
    fn above(c: Config) i64 {
        return if (c.varargs == .above) 8 * c.word().size() else 0;
    }
    fn six(c: Config) bool {
        return c.release >= 6;
    }
};
const Conf = Config;

/// Everything after the machine-independent passes. `sink` has label(block), inst(M) and
/// frame(Unwind.Op).
pub fn generate(f: *Func, s: *Scratch, conf: Config, sink: anytype) !void {
    if (f.ptr != .i32 and !(conf.wide and f.ptr == .i64)) return error.Unsupported;
    try select(f, s, conf);
    const r = if (conf.even) try ra.For(TargetOf(true)).run(f, s, conf) else try ra.For(Target).run(f, s, conf);
    try run(f, s, conf, &r, sink);
}

/// What the allocator asks.
pub const Target = TargetOf(false);
/// `even`: only the even registers for floats.
fn TargetOf(comptime even: bool) type {
    return struct {
        pub const Config = Conf;
        pub const regs = 64;
        pub const vec = as.vec;
        const always = [_]u8{ 0, t1, t2, t0, t9, 26, 27, as.gp, sp, fp, lr, v0, v1 };
        pub const fixed = if (even)
            always ++ [_]u8{ 33, 35, 37, 39, 41, 43, 45, 47, 49, 51, 53, 55, 57, 59, 61, 63 }
        else
            always;

        pub fn allowed(_: u32, ty: Ty) bool {
            return !ty.isVec();
        }
        pub fn costly(_: usize) bool {
            return false;
        }
        /// Operands read after the result's register has been written.
        pub fn isLate(f: *const Func, v: V, k: u32, _: Conf) bool {
            return switch (f.insts[v].op) {
                .cas, .swap, .fetchadd => true,
                .selcc => k != 1,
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
                .selcc => k > 0 and as.fits16(d.imm),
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
                        .copy, .trunc, .bitcast => both(r, v, i.a, w),
                        .sext => if (i.from == .i32) both(r, v, i.a, w),
                        .selcc => both(r, v, i.b, w),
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
}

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
/// `setcc` takes this constant.
fn compares(cc: ir.Cc, x: i64) bool {
    return switch (cc) {
        // By taking it away, or flipping its bits.
        .eq, .ne => as.fitsU16(x) or as.fits16(-%x),
        .slt, .sge, .ult, .uge => as.fits16(x),
        // As less than x + 1, which must exist.
        .sle, .sgt => as.fits16(x +% 1),
        .ule, .ugt => as.fits16(x +% 1) and x != -1,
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
            if (i.ty.isVec() or (i.ty == .i64 and !conf.wide) or (i.ty.isSse() and !conf.float)) return error.Unsupported;
            const imm = i.b == none and i.ty.isInt();
            switch (i.op) {
                .iconst => if (i.ty.isInt() and i.imm != 0) {
                    i.flags.mark = true;
                },
                .load, .store => try address(f, v, &known),
                .lea => {
                    if (i.b != none and f.insts[i.a].op == .slot) {
                        const a = try known.get(f, v, .{ .op = .lea, .ty = f.ptr, .a = i.a });
                        f.insts[v].a = a;
                    }
                    const j = f.insts[v];
                    if (as.fits16(j.imm) or f.insts[j.a].op == .slot) continue;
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
                        i.imm = 0 -% i.imm;
                    }
                    i.imm = ir.signExtend(i.imm, i.ty.bits());
                    // Up to twice what one takes: two of them.
                    if (i.imm >= -0x10000 and i.imm <= 0xfffe) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .icmp => if (imm) {
                    if (i.ty.size() < 4) i.imm = if (i.cc.isSigned()) ir.signExtend(i.imm, i.ty.bits()) else ir.zeroExtend(i.imm, i.ty.bits());
                    const t = &f.insts[i.next];
                    const branch = t.op == .cbr and t.a == v;
                    if (branch or i.imm == 1 or i.imm == -1) toZero(&i.cc, &i.imm);
                    if (i.imm == 0 or compares(i.cc, i.imm)) continue;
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
                    i.imm = ir.signExtend(i.imm, i.ty.bits());
                    if (i.op == .xor and i.imm == -1) {
                        i.op = .not;
                        i.imm = 0;
                        continue;
                    }
                    if (i.ty.size() < 4) i.imm = ir.zeroExtend(i.imm, i.ty.bits());
                    if (as.fitsU16(i.imm) or (i.op == .@"and" and ones(i.imm) != null)) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .mul, .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem => if (imm) {
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .popcnt, .ctz => {
                    if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    try bits(f, v, &known);
                },
                .bswap => {
                    if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    if (conf.release < 2) try bits(f, v, &known);
                },
                else => {},
            }
        }
    }
}
/// What no instruction does, by shifts and masks.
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
            var x = try m.two(.sub, x0, try m.two(.@"and", try m.by(.shr, x0, 1), m1));
            x = try m.two(.add, try m.two(.@"and", x, m2), try m.two(.@"and", try m.by(.shr, x, 2), m2));
            x = try m.two(.@"and", try m.two(.add, x, try m.by(.shr, x, 4)), m4);
            // The sum of all bytes, in the uppermost one.
            x = try m.two(.mul, x, try m.mask(0x0101_0101_0101_0101));
            return m.by(.shr, x, m.ty.bits() - 8);
        }
    };
    const i = f.insts[v];
    const m: Make = .{ .f = f, .v = v, .ty = i.ty, .k = known };
    var x = i.a;
    var op: ir.Op = .copy;
    var b: V = none;
    switch (i.op) {
        .popcnt => x = try m.popcnt(x),
        // The ones of ~x & (x - 1) are the zeros below the first one; what is above them is not.
        .ctz => {
            const not = try f.before(v, .{ .op = .not, .ty = i.ty, .a = x });
            const low = try m.two(.@"and", not, try m.by(.add, x, -1));
            b = try f.before(v, .{ .op = .clz, .ty = i.ty, .a = low });
            x = try m.k.con(f, v, i.ty, i.ty.bits());
            op = .sub;
        },
        else => {
            const b1 = try m.mask(0x00ff_00ff_00ff_00ff);
            x = try m.two(.@"or", try m.by(.shl, try m.two(.@"and", x, b1), 8), try m.two(.@"and", try m.by(.shr, x, 8), b1));
            if (i.ty == .i64) {
                const b2 = try m.mask(0x0000_ffff_0000_ffff);
                x = try m.two(.@"or", try m.by(.shl, try m.two(.@"and", x, b2), 16), try m.two(.@"and", try m.by(.shr, x, 16), b2));
            }
            const h = i.ty.bits() / 2;
            x = try m.two(.@"or", try m.by(.shl, x, h), try m.by(.shr, x, h));
        },
    }
    const j = &f.insts[v];
    j.op = op;
    j.a = x;
    j.b = b;
    j.c = none;
    j.imm = 0;
}
/// A register and 16 bits.
fn address(f: *Func, v: V, known: *Known) Error!void {
    const i = f.insts[v];
    var a = i.a;
    var off = i.imm;
    if (i.b != none) {
        if (f.insts[a].op == .slot) {
            a = try known.get(f, v, .{ .op = .lea, .ty = f.ptr, .a = a });
        }
        a = try known.get(f, v, .{ .op = .lea, .ty = f.ptr, .a = a, .b = i.b, .scale = i.scale });
    }
    if (f.insts[a].op != .slot and !as.fits16(off)) {
        // The upper part once for all that are near each other.
        const lo = ir.signExtend(off, 16);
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

/// `x`, an operand of type `ty`, as its register's width.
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

/// A comparison of whole registers (b `none`: with imm), or a value to test. `float`: the type
/// of the two numbers that are compared, else `.void`.
const Cond = struct { cc: ir.Cc, a: V, b: V = none, imm: i64 = 0, float: Ty = .void };

/// What condition `c` asks, computed in front of `at`. `branch`: floats may be compared there.
fn condition(f: *Func, conf: Config, at: V, c: V, uses: []u32, branch: bool) Error!Cond {
    const d = f.insts[c];
    if (d.op == .icmp and d.ty.isInt()) {
        if (at != c) sel.release(f, c, uses);
        // One bit that `andi` cannot name, against 0: moved to the sign.
        if (d.b == none and d.imm == 0 and (d.cc == .eq or d.cc == .ne)) {
            const e = f.insts[d.a];
            if (e.op == .@"and" and e.ty == d.ty) if (if (e.b == none) e.imm else f.constOf(e.b)) |m| if (single(m, e.ty)) |n| if (n > 15) {
                sel.release(f, d.a, uses);
                if (e.b != none) uses[e.b] -= 1;
                // In a register of 64 bits an i32 has its bit 31 there already.
                const ty: Ty = if (e.ty == .i64) .i64 else .i32;
                const x = try f.before(at, .{ .op = .shl, .ty = ty, .a = e.a, .imm = @as(i64, ty.bits()) - 1 - n });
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
        if (branch) {
            sel.release(f, c, uses);
            return .{ .cc = d.cc, .a = d.a, .b = d.b, .float = d.ty };
        }
        return .{ .cc = .ne, .a = c };
    }
    if (clean(f, c, 4)) return .{ .cc = .ne, .a = c };
    const e = try f.before(at, .{ .op = .@"and", .ty = conf.word(), .a = c, .imm = 0xff });
    uses[e] = 1;
    return .{ .cc = .ne, .a = e };
}

fn lower(f: *Func, v: V, uses: []u32, conf: Config) Error!void {
    const i = &f.insts[v];
    switch (i.op) {
        .cbr => {
            var c = try condition(f, conf, v, i.a, uses, true);
            if (c.b == none) toZero(&c.cc, &c.imm);
            const small = if (c.cc == .eq or c.cc == .ne) as.fits16(c.imm) or as.fitsU16(c.imm) else compares(c.cc, c.imm);
            if (c.b == none and c.imm != 0 and !small) {
                c.b = try f.before(v, .{ .op = .iconst, .ty = conf.word(), .imm = c.imm });
                uses[c.b] = 1;
                c.imm = 0;
            }
            const j = &f.insts[v];
            j.op = .brcc;
            j.cc = c.cc;
            j.from = c.float;
            j.a = c.a;
            j.b = c.b;
            j.imm = c.imm;
        },
        .select => {
            var c = try condition(f, conf, v, i.a, uses, false);
            if (c.b == none) toZero(&c.cc, &c.imm);
            if (c.b != none or c.imm != 0 or (c.cc != .eq and c.cc != .ne)) {
                const eq = c.cc == .eq or c.cc == .ne;
                const e = if (eq) try differ(f, conf, v, c, uses) else try compare(f, conf, v, c, uses);
                uses[e] = 1;
                c = .{ .cc = if (eq) c.cc else .ne, .a = e };
            }
            const j = &f.insts[v];
            j.op = .selcc;
            j.cc = c.cc;
            j.a = c.a;
        },
        .icmp => {
            if (uses[v] == 0) return;
            const c = try condition(f, conf, v, v, uses, false);
            var x = c;
            if (x.b == none and !compares(x.cc, x.imm)) {
                x.b = try f.before(v, .{ .op = .iconst, .ty = conf.word(), .imm = x.imm });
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
            // One instruction where release 6 has it; two anyway elsewhere.
            if (i.b == none or i.ty != conf.word() or !conf.six()) return;
            for ([_][2]V{ .{ i.b, i.a }, .{ i.a, i.b } }) |p| {
                const d = f.insts[p[0]];
                if (d.op != .shl or d.b != none or d.ty != i.ty or uses[p[0]] != 1 or p[0] == p[1] or d.imm < 1 or d.imm > 4) continue;
                // The address of a variable on the stack is an addition itself.
                if (f.insts[p[1]].op == .slot) continue;
                i.op = .lea;
                i.imm = 0;
                i.a = p[1];
                i.b = d.a;
                i.scale = @intCast(d.imm);
                f.remove(p[0]);
                break;
            }
        },
        .@"or" => _ = conf.release >= 2 and turn(f, v, uses),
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
/// `setcc` for `c`, in front of `at`.
fn compare(f: *Func, conf: Config, at: V, c: Cond, uses: []u32) Error!V {
    var b = c.b;
    if (b == none and !compares(c.cc, c.imm)) {
        b = try f.before(at, .{ .op = .iconst, .ty = conf.word(), .imm = c.imm });
        uses[b] = 1;
    }
    return f.before(at, .{ .op = .setcc, .ty = .i8, .cc = c.cc, .a = c.a, .b = b, .imm = c.imm });
}
/// Zero if the two of `c` are equal.
fn differ(f: *Func, conf: Config, at: V, c: Cond, uses: []u32) Error!V {
    const word = conf.word();
    if (c.b != none) return f.before(at, .{ .op = .xor, .ty = word, .a = c.a, .b = c.b });
    if (as.fitsU16(c.imm)) return f.before(at, .{ .op = .xor, .ty = word, .a = c.a, .imm = c.imm });
    if (as.fits16(-%c.imm)) return f.before(at, .{ .op = .add, .ty = word, .a = c.a, .imm = -%c.imm });
    const x = try f.before(at, .{ .op = .iconst, .ty = word, .imm = c.imm });
    uses[x] = 1;
    return f.before(at, .{ .op = .xor, .ty = word, .a = c.a, .b = x });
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

/// Whole registers on the stack: what comes back is what was there.
fn full(conf: Config, ty: Ty) Ty {
    return if (ty.isInt()) conf.word() else ty;
}
/// Where register `g` is saved, below what has been saved down to `off`.
fn below(conf: Config, off: i64, g: u8) i64 {
    const n: i64 = if (g < vec) conf.word().size() else 8;
    return std.mem.alignBackward(i64, off - n, n);
}
fn loadOp(ty: Ty, signed: bool) Error!as.Op {
    return switch (ty) {
        .i8 => if (signed) .lb else .lbu,
        .i16 => if (signed) .lh else .lhu,
        .i32 => if (signed) .lw else .lwu,
        .i64 => .ld,
        .f32 => .lwc1,
        .f64 => .ldc1,
        else => error.Unsupported,
    };
}
fn storeOp(ty: Ty) Error!as.Op {
    return switch (ty) {
        .i8 => .sb,
        .i16 => .sh,
        .i32 => .sw,
        .i64 => .sd,
        .f32 => .swc1,
        .f64 => .sdc1,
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
        /// The function needs $gp; `.lost` keeps it here.
        gp: bool,
        gp_at: i64,

        fn out(e: *Self, m0: M) !void {
            const x = as.info(m0.op);
            if ((x.wide and !e.conf.wide) or x.first > e.conf.release or x.last < e.conf.release) return error.Unsupported;
            var m = m0;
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
        /// The operation for 32 bits, or the one for a whole register of 64.
        fn pick(e: *const Self, half: bool, w: as.Op, l: as.Op) as.Op {
            return if (half or !e.conf.wide) w else l;
        }
        fn slotMem(e: *Self, slot: u32, off: i64) emit.Mem {
            return .{ .base = sp, .disp = @intCast(@as(i64, e.f.slots[slot].off) + off) };
        }
        /// Between the two kinds of registers the bits stay.
        fn copy(e: *Self, ty: Ty, d: u8, s: u8) !void {
            if (d == s) return;
            const dbl = ty.size() == 8;
            if (d >= vec and s >= vec) return e.three(if (dbl) .mov_d else .mov_s, d, s, 0);
            if (d >= vec) return e.three(if (dbl) .dmtc1 else .mtc1, d, s, 0);
            if (s >= vec) return e.three(if (dbl) .dmfc1 else .mfc1, d, s, 0);
            try e.three(.@"or", d, s, 0);
        }
        /// The upper half of an f64 where general registers have 32 bits.
        fn toUpper(e: *Self, d: u8, s: u8) !void {
            if (e.conf.release >= 2) return e.three(.mthc1, d, s, 0);
            try e.three(.mtc1, d + 1, s, 0);
        }
        fn fromUpper(e: *Self, d: u8, s: u8) !void {
            if (e.conf.release >= 2) return e.three(.mfhc1, d, s, 0);
            try e.three(.mfc1, d, s + 1, 0);
        }
        fn movImm(e: *Self, d: u8, x: i64) !void {
            var buf: [as.li_max]M = undefined;
            for (as.li(d, if (e.conf.wide) x else ir.signExtend(x, 32), &buf)) |m| try e.out(m);
        }
        /// d <- a + x, in 32 bits (`half`) or in whole registers; both may be the stack pointer.
        fn addImm(e: *Self, half: bool, d: u8, a: u8, x: i64) !void {
            if (x == 0) return e.copy(e.conf.word(), d, a);
            const op = e.pick(half, .addiu, .daddiu);
            if (as.fits16(x)) return e.imm(op, d, a, x);
            if (d != sp and x >= -0x10000 and x <= 0xfffe) {
                const first: i64 = if (x < 0) -0x8000 else 0x7fff;
                try e.imm(op, d, a, first);
                return e.imm(op, d, d, x - first);
            }
            if (a == t1) return error.Unsupported;
            try e.movImm(t1, x);
            try e.three(e.pick(half, .addu, .daddu), d, a, t1);
        }
        /// `op` between a register (d or b) and [base + off].
        fn access(e: *Self, op: as.Op, x: u8, base: u8, off: i64) !void {
            var a = base;
            var o = off;
            if (!as.fits16(o)) {
                const lo = ir.signExtend(o, 16);
                try e.movImm(t2, o - lo);
                try e.three(e.pick(false, .addu, .daddu), t2, t2, a);
                a = t2;
                o = lo;
            }
            const s = as.info(op).f == .store;
            try e.out(.{ .op = op, .d = if (s) 0 else x, .b = if (s) x else 0, .a = a, .imm = o });
        }
        fn memory(e: *Self, op: as.Op, x: u8, i: *const ir.Inst) !void {
            if (i.b != none) return error.Unsupported;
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
            try e.push(d, s, full(e.conf, ty));
        }
        fn push(e: *Self, d: Place, s: Place, ty: Ty) Error!void {
            if (std.meta.eql(d, s)) return;
            if (e.nm == e.moves.len) return error.NoSpace;
            e.moves[e.nm] = .{ .d = d, .s = s, .ty = ty };
            e.nm += 1;
        }
        pub fn one(e: *Self, m: emit.Move) !void {
            // Memory to memory goes through a general register where one is wide enough.
            const plain: Ty = Ty.int(m.ty.size());
            switch (m.d) {
                .reg => |d| switch (m.s) {
                    .reg => |s| try e.copy(m.ty, d, s),
                    .imm => |x| try e.movImm(d, x),
                    .mem => |x| try e.access(try loadOp(if (d < vec) plain else m.ty, true), d, x.base, x.disp),
                    .addr => |x| try e.addImm(false, d, x.base, x.disp),
                },
                .mem => |d| switch (m.s) {
                    .reg => |s| try e.access(try storeOp(if (s < vec) plain else m.ty), s, d.base, d.disp),
                    .imm => |x| {
                        if (x != 0) try e.movImm(t1, x);
                        try e.access(try storeOp(plain), if (x == 0) as.zero else t1, d.base, d.disp);
                    },
                    .mem => |x| {
                        if (plain == .i64 and !e.conf.wide) {
                            try e.access(.ldc1, v1, x.base, x.disp);
                            return e.access(.sdc1, v1, d.base, d.disp);
                        }
                        try e.access(try loadOp(plain, true), t1, x.base, x.disp);
                        try e.access(try storeOp(plain), t1, d.base, d.disp);
                    },
                    .addr => |x| {
                        try e.addImm(false, t1, x.base, x.disp);
                        try e.access(try storeOp(e.conf.word()), t1, d.base, d.disp);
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
            const ty: Ty = if (g < vec) e.conf.word() else .f64;
            try e.access(if (save) try storeOp(ty) else try loadOp(ty, true), g, sp, off);
        }
        /// For whoever finds the way back up the stack: `Code.unwind`.
        fn frame(e: *Self, op: Unwind.Op) !void {
            if (!e.conf.naked) try e.sink.frame(op);
        }
        /// The saved registers, by where they are below the stack pointer the caller had.
        fn saved_at(e: *Self, save: bool) !void {
            const above = e.conf.above();
            var off: i64 = 0;
            if (e.record) for ([_]u8{ lr, fp }) |g| {
                off = below(e.conf, off, g);
                try e.frame(if (save) .{ .saved = .{ .reg = g, .off = off - above } } else .{ .restored = g });
            };
            for (e.saved) |g| {
                off = below(e.conf, off, g);
                // Where a register for floats has 32 bits, an f64 is two of them for whoever unwinds.
                const pair = g >= vec and !e.conf.wide and !e.conf.six();
                const first = if (pair and e.f.big) g + 1 else g;
                try e.frame(if (save) .{ .saved = .{ .reg = first, .off = off - above } } else .{ .restored = first });
                if (pair) try e.frame(if (save) .{ .saved = .{ .reg = first ^ 1, .off = off + 4 - above } } else .{ .restored = first ^ 1 });
            }
        }
        fn enter(e: *Self) !void {
            const word = e.conf.word();
            const n: i64 = word.size();
            const above = e.conf.above();
            if (above != 0) try e.addImm(false, sp, sp, -above);
            if (e.conf.varargs != .no) {
                const count: usize = if (e.conf.varargs == .home) 4 else 8;
                for (0..count) |k| try e.access(try storeOp(word), @intCast(4 + k), sp, n * @as(i64, @intCast(k)));
            }
            if (e.top != 0) try e.addImm(false, sp, sp, -e.top);
            if (e.top + above != 0) try e.frame(.{ .cfa = .{ .reg = sp, .off = e.top + above } });
            try e.saves(true);
            try e.saved_at(true);
            if (e.record) {
                try e.addImm(false, fp, sp, e.top);
                try e.frame(.{ .cfa = .{ .reg = fp, .off = above } });
                if (e.size != 0) try e.addImm(false, sp, sp, -e.size);
                try e.touch();
                if (e.realign != 0) {
                    try e.imm(.addiu, t1, 0, -@as(i64, e.realign));
                    try e.three(.@"and", sp, sp, t1);
                }
            } else if (e.size != 0) {
                // No saved register is read before the stack pointer is back.
                try e.addImm(false, sp, sp, -e.size);
                try e.frame(.{ .cfa = .{ .reg = sp, .off = e.top + e.size + above } });
                try e.touch();
            }
            if (e.gp) {
                // $t9 is still as it came.
                try e.out(.{ .op = .gp });
                if (e.conf.gp == .lost) try e.access(try storeOp(word), as.gp, sp, e.gp_at);
            }
        }
        /// The pages of the slots, from above.
        fn touch(e: *Self) !void {
            const whole = e.size & ~@as(i64, 4095);
            if (!e.conf.probe or whole == 0) return;
            try e.addImm(false, t0, sp, whole);
            if (whole != e.size) try e.access(.sb, 0, t0, 0);
            try e.imm(e.pick(false, .addiu, .daddiu), t0, t0, -4096);
            try e.access(.sb, 0, t0, 0);
            try e.out(.{ .op = .bne, .a = t0, .b = sp, .imm = -2 });
        }
        /// `last`: the jump behind it.
        fn leave(e: *Self, last: M) !void {
            const back = e.top + e.conf.above();
            if (back + e.size != 0) try e.frame(.remember);
            if (e.realign != 0) {
                try e.addImm(false, sp, fp, -e.top);
            } else if (e.size != 0) try e.addImm(false, sp, sp, e.size);
            if (back + e.size != 0) try e.frame(.{ .cfa = .{ .reg = sp, .off = back } });
            try e.saves(false);
            if (back != 0) {
                try e.saved_at(false);
                try e.addImm(false, sp, sp, back);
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
                const lti: as.Op = if (u) .sltiu else .slti;
                switch (cc) {
                    .eq, .ne => {
                        var y = a;
                        if (x != 0) {
                            if (as.fitsU16(x)) try e.imm(.xori, d, a, x) else try e.imm(e.pick(false, .addiu, .daddiu), d, a, -x);
                            y = d;
                        }
                        if (cc == .eq) try e.imm(.sltiu, d, y, 1) else try e.three(.sltu, d, 0, y);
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
                    if (cc == .eq) try e.imm(.sltiu, d, d, 1) else try e.three(.sltu, d, 0, d);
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
        /// Compares two floats. What `ask` jumps on: whether they are as `cc` says (`.ne`: whether
        /// they are equal).
        fn floats(e: *Self, cc: ir.Cc, ty: Ty, a0: u8, b0: u8) !void {
            const dbl = ty == .f64;
            var a = a0;
            var b = b0;
            if (cc == .ugt or cc == .uge) std.mem.swap(u8, &a, &b);
            const six = e.conf.six();
            try e.three(switch (cc) {
                .eq, .ne => if (six) (if (dbl) .cmp_eq_d else .cmp_eq_s) else if (dbl) .c_eq_d else .c_eq_s,
                .ult, .ugt => if (six) (if (dbl) .cmp_lt_d else .cmp_lt_s) else if (dbl) .c_olt_d else .c_olt_s,
                .ule, .uge => if (six) (if (dbl) .cmp_le_d else .cmp_le_s) else if (dbl) .c_ole_d else .c_ole_s,
                else => return error.Unsupported,
            }, if (six) v0 else 0, a, b);
        }
        /// The jump after `floats`.
        fn ask(e: *const Self, yes: bool) M {
            return if (e.conf.six())
                .{ .op = if (yes) .bc1nez else .bc1eqz, .a = v0 }
            else
                .{ .op = if (yes) .bc1t else .bc1f };
        }
        fn branch(e: *Self, t: *const ir.Inst, not: bool, to: B) !void {
            if (t.from != .void) {
                try e.floats(t.cc, t.from, try e.reg(t.a), try e.reg(t.b));
                var m = e.ask((t.cc == .ne) == not);
                m.aux = to;
                return e.out(m);
            }
            const cc = if (not) t.cc.invert() else t.cc;
            const a = try e.reg(t.a);
            if (t.b == none and t.imm == 0) switch (cc) {
                .eq, .ule => return e.out(.{ .op = .beq, .a = a, .aux = to }),
                .ne, .ugt => return e.out(.{ .op = .bne, .a = a, .aux = to }),
                .slt => return e.out(.{ .op = .bltz, .a = a, .aux = to }),
                .sge => return e.out(.{ .op = .bgez, .a = a, .aux = to }),
                .sgt => return e.out(.{ .op = .bgtz, .a = a, .aux = to }),
                .sle => return e.out(.{ .op = .blez, .a = a, .aux = to }),
                .ult => return,
                .uge => return e.out(.{ .op = .b, .aux = to }),
            };
            if (cc == .eq or cc == .ne) {
                if (t.b == none) try e.movImm(t1, t.imm);
                return e.out(.{ .op = if (cc == .eq) .beq else .bne, .a = a, .b = if (t.b == none) t1 else try e.reg(t.b), .aux = to });
            }
            // Of the two only one costs a single instruction; the jump asks for that.
            const less = switch (cc) {
                .slt, .ult => true,
                .sgt, .ugt => t.b != none,
                .sle, .ule => t.b == none,
                else => false,
            };
            try e.compared(if (less) cc else cc.invert(), t1, a, if (t.b == none) null else try e.reg(t.b), t.imm);
            try e.out(.{ .op = if (less) .bne else .beq, .a = t1, .aux = to });
        }
        /// The low `n` bits of `a`, zeros above.
        fn low(e: *Self, d: u8, a: u8, n: u32) !void {
            if (n <= 16) return e.imm(.andi, d, a, (@as(i64, 1) << @intCast(n)) - 1);
            if (n <= 32 and e.conf.release >= 2) return e.out(.{ .op = e.pick(false, .ext, .dext), .d = d, .a = a, .c = @intCast(n) });
            const rest = @as(i64, e.conf.word().bits()) - n;
            try e.imm(e.pick(false, .sll, .dsll), d, a, rest);
            try e.imm(e.pick(false, .srl, .dsrl), d, d, rest);
        }

        /// swap, fetchadd and cas; the result is sign-extended from 32 bits, or the narrow
        /// value with garbage above.
        fn exclusive(e: *Self, v: V) !void {
            const i = &e.f.insts[v];
            // A result that nobody wants still needs a place.
            const d = if (e.r.reg[v] == ra.no_reg) t0 else e.r.reg[v];
            const a = try e.reg(i.a);
            const c = try e.reg(i.c);
            const o = i.flags.ordered;
            const x = i.ty == .i64;
            const six = e.conf.six();
            const take: as.Op = if (six) (if (x) .lld6 else .ll6) else if (x) .lld else .ll;
            const give: as.Op = if (six) (if (x) .scd6 else .sc6) else if (x) .scd else .sc;
            if (o) try e.out(.{ .op = .sync });
            if (i.ty.size() >= 4) {
                try e.out(.{ .op = take, .d = d, .a = a });
                switch (i.op) {
                    .cas => {
                        try e.out(.{ .op = .bne, .a = d, .b = c, .imm = 4 });
                        try e.copy(e.conf.word(), t2, try e.reg(i.b));
                    },
                    .swap => try e.copy(e.conf.word(), t2, c),
                    else => try e.three(if (x) .daddu else .addu, t2, d, c),
                }
                try e.out(.{ .op = give, .b = t2, .a = a });
                try e.out(.{ .op = .beq, .a = t2, .imm = if (i.op == .cas) -4 else -3 });
            } else {
                if (e.r.reg[v] == ra.no_reg) return error.Unsupported; // t0 is taken
                // The word around it, and how far up it sits there; shifts look at 5 bits only.
                const byte = i.ty == .i8;
                try e.imm(.addiu, t1, 0, -4);
                try e.three(.@"and", t0, a, t1);
                if (e.f.big) {
                    try e.imm(.xori, t1, a, if (byte) 3 else 2);
                    try e.imm(.sll, t1, t1, 3);
                } else try e.imm(.sll, t1, a, 3);
                try e.out(.{ .op = take, .d = d, .a = t0 });
                var back: i64 = 1;
                var new = c;
                const mask: i64 = if (byte) 0xff else 0xffff;
                if (i.op == .cas) {
                    new = try e.reg(i.b);
                    try e.three(.srlv, t2, d, t1);
                    try e.three(.xor, t2, t2, c);
                    try e.imm(.andi, t2, t2, mask);
                    // Past the loop: the five below, the store and the jump.
                    try e.out(.{ .op = .bne, .a = t2, .imm = 8 });
                    back += 4;
                }
                // The bits of the word that change.
                if (i.op == .fetchadd) {
                    try e.three(.sllv, t2, new, t1);
                    try e.three(.addu, t2, t2, d);
                    try e.three(.xor, t2, t2, d);
                    try e.three(.srlv, t2, t2, t1);
                    back += 4;
                } else {
                    try e.three(.srlv, t2, d, t1);
                    try e.three(.xor, t2, t2, new);
                    back += 2;
                }
                try e.imm(.andi, t2, t2, mask);
                try e.three(.sllv, t2, t2, t1);
                try e.three(.xor, t2, t2, d);
                try e.out(.{ .op = give, .b = t2, .a = t0 });
                try e.out(.{ .op = .beq, .a = t2, .imm = -(back + 4) });
                try e.three(.srlv, d, d, t1);
            }
            if (o) try e.out(.{ .op = .sync });
        }

        fn inst(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            const ty = i.ty;
            const wide_ = e.conf.wide;
            const six = e.conf.six();
            const word = e.conf.word();
            // Half of a register, or all there is.
            const w = ty == .i32 or !wide_;
            const dbl = ty == .f64;
            switch (i.op) {
                .nop, .phi, .param, .callres, .slot, .br, .brcc, .invoke, .unreach => {},
                .iconst => {
                    if (d == ra.no_reg) return;
                    if (!ty.isSse()) return e.movImm(d, i.imm);
                    if (dbl and !wide_) {
                        const lo = ir.signExtend(i.imm, 32);
                        const hi = i.imm >> 32;
                        if (lo != 0) try e.movImm(t1, lo);
                        try e.three(.mtc1, d, if (lo == 0) 0 else t1, 0);
                        if (hi != 0 and hi != lo) try e.movImm(t1, hi);
                        return e.toUpper(d, if (hi == 0) 0 else t1);
                    }
                    const x = ir.signExtend(i.imm, ty.bits());
                    if (x != 0) try e.movImm(t1, x);
                    try e.copy(ty, d, if (x == 0) as.zero else t1);
                },
                .sym => try e.out(.{ .op = .sym, .d = d, .aux = i.aux, .imm = i.imm }),
                .add => {
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.addImm(w, d, a, i.imm);
                    try e.three(if (w) .addu else .daddu, d, a, try e.reg(i.b));
                },
                .sub, .neg => {
                    const a = if (i.op == .neg) as.zero else try e.orZero(v, 0);
                    try e.three(if (w) .subu else .dsubu, d, a, try e.reg(if (i.op == .neg) i.a else i.b));
                },
                .@"and", .@"or", .xor => {
                    const a = try e.reg(i.a);
                    if (i.b != none) return e.three(switch (i.op) {
                        .@"and" => .@"and",
                        .@"or" => .@"or",
                        else => .xor,
                    }, d, a, try e.reg(i.b));
                    if (as.fitsU16(i.imm)) return e.imm(switch (i.op) {
                        .@"and" => .andi,
                        .@"or" => .ori,
                        else => .xori,
                    }, d, a, i.imm);
                    if (i.op != .@"and") return error.Unsupported;
                    try e.low(d, a, ones(i.imm) orelse return error.Unsupported);
                },
                .not => try e.three(.nor, d, try e.reg(i.a), 0),
                .mul => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (six) return e.three(if (w) .mul6 else .dmul, d, a, b);
                    if (w) return e.three(.mul, d, a, b);
                    try e.three(.dmult, 0, a, b);
                    try e.three(.mflo, d, 0, 0);
                },
                .extr => try e.imm(if (w) .rotr else .drotr, d, try e.reg(i.a), i.imm),
                .shl, .shr, .sar => {
                    const a = try e.reg(i.a);
                    // `sel.prepare` has made narrow right shifts 32 bits wide.
                    const l = ty != .i64;
                    if (i.b == none) {
                        const n = i.imm & @as(i64, if (l) 31 else 63);
                        return e.imm(switch (i.op) {
                            .shl => if (l) .sll else .dsll,
                            .shr => if (l) .srl else .dsrl,
                            else => if (l) .sra else .dsra,
                        }, d, a, n);
                    }
                    try e.three(switch (i.op) {
                        .shl => if (l) .sllv else .dsllv,
                        .shr => if (l) .srlv else .dsrlv,
                        else => if (l) .srav else .dsrav,
                    }, d, a, try e.reg(i.b));
                },
                .mulhu, .mulhs => {
                    if (ty != .i32 and ty != .i64) return error.Unsupported;
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    const u = i.op == .mulhu;
                    if (six) return e.three(if (w) (if (u) .muhu else .muh) else if (u) .dmuhu else .dmuh, d, a, b);
                    try e.three(if (w) (if (u) .multu else .mult) else if (u) .dmultu else .dmult, 0, a, b);
                    try e.three(.mfhi, d, 0, 0);
                },
                .udiv, .sdiv, .urem, .srem => {
                    if (ty != .i32 and ty != .i64) return error.Unsupported;
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (six) return e.three(switch (i.op) {
                        .udiv => if (w) .divu6 else .ddivu6,
                        .sdiv => if (w) .div6 else .ddiv6,
                        .urem => if (w) .modu else .dmodu,
                        else => if (w) .mod else .dmod,
                    }, d, a, b);
                    try e.three(switch (i.op) {
                        .udiv, .urem => if (w) .divu else .ddivu,
                        else => if (w) .div else .ddiv,
                    }, 0, a, b);
                    try e.three(if (i.op == .udiv or i.op == .sdiv) .mflo else .mfhi, d, 0, 0);
                },
                .bswap => {
                    const a = try e.reg(i.a);
                    if (ty == .i32) {
                        try e.three(.wsbh, d, a, 0);
                        return e.imm(.rotr, d, d, 16);
                    }
                    if (ty != .i64) return error.Unsupported;
                    try e.three(.dsbh, d, a, 0);
                    try e.three(.dshd, d, d, 0);
                },
                .clz => {
                    if (ty != .i32 and ty != .i64) return error.Unsupported;
                    try e.three(if (w) (if (six) .clz6 else .clz) else if (six) .dclz6 else .dclz, d, try e.reg(i.a), 0);
                },
                .fadd, .fsub, .fmul, .fdiv => try e.three(switch (i.op) {
                    .fadd => if (dbl) .add_d else .add_s,
                    .fsub => if (dbl) .sub_d else .sub_s,
                    .fmul => if (dbl) .mul_d else .mul_s,
                    else => if (dbl) .div_d else .div_s,
                }, d, try e.reg(i.a), try e.reg(i.b)),
                .fmin, .fmax => {
                    if (!ty.isSse()) return error.Unsupported;
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    // The second operand when either is not a number, as the IR says.
                    try e.floats(if (i.op == .fmin) .ult else .ugt, ty, a, b);
                    const other = d == b;
                    if (!other) try e.copy(ty, d, a);
                    // d <- a if it holds, or b if not.
                    const s = if (other) a else b;
                    if (six) {
                        var m = e.ask(!other);
                        m.imm = 2;
                        try e.out(m);
                        if (s == d) return e.out(.{ .op = .nop });
                        return e.copy(ty, d, s);
                    }
                    try e.three(if (other) (if (dbl) .movt_d else .movt_s) else if (dbl) .movf_d else .movf_s, d, s, 0);
                },
                .fneg, .fabs => {
                    // Not by `neg` and `abs`: those are arithmetic, and leave a NaN as it is.
                    const a = try e.reg(i.a);
                    const neg = i.op == .fneg;
                    const l = dbl and wide_;
                    if (dbl and !wide_) try e.fromUpper(t1, a) else try e.copy(ty, t1, a);
                    if (neg) {
                        if (l) {
                            try e.imm(.addiu, t2, 0, 1);
                            try e.imm(.dsll, t2, t2, 63);
                        } else try e.imm(.lui, t2, 0, 0x8000);
                        try e.three(.xor, t1, t1, t2);
                    } else {
                        try e.imm(if (l) .dsll else .sll, t1, t1, 1);
                        try e.imm(if (l) .dsrl else .srl, t1, t1, 1);
                    }
                    if (dbl and !wide_) {
                        try e.copy(ty, d, a);
                        return e.toUpper(d, t1);
                    }
                    try e.copy(ty, d, t1);
                },
                .fsqrt => try e.three(if (dbl) .sqrt_d else .sqrt_s, d, try e.reg(i.a), 0),
                .setcc => {
                    if (i.from == .void) return e.compared(i.cc, d, try e.reg(i.a), if (i.b == none) null else try e.reg(i.b), i.imm);
                    try e.floats(i.cc, i.from, try e.reg(i.a), try e.reg(i.b));
                    if (six) {
                        // All bits, or none.
                        try e.three(.mfc1, d, v0, 0);
                        return if (i.cc == .ne) e.imm(.addiu, d, d, 1) else e.imm(.andi, d, d, 1);
                    }
                    try e.imm(.addiu, d, 0, 1);
                    try e.three(if (i.cc == .ne) .movt else .movf, d, 0, 0);
                },
                .selcc => try e.choose(v),
                .copy => try e.copy(full(e.conf, ty), d, try e.reg(i.a)),
                .trunc => {
                    const a = try e.reg(i.a);
                    if (wide_ and ty == .i32 and f.typeOf(i.a) == .i64) return e.imm(.sll, d, a, 0);
                    try e.copy(word, d, a);
                },
                .zext => {
                    const a = try e.reg(i.a);
                    if (i.from == .i32) {
                        if (!wide_ or (f.typeOf(i.a) == .i32 and positive(f, i.a, 4))) return e.copy(word, d, a);
                        return e.low(d, a, 32);
                    }
                    if (a == d and clean(f, i.a, 3)) return;
                    try e.low(d, a, i.from.bits());
                },
                .sext => {
                    const a = try e.reg(i.a);
                    if (i.from == .i32) return if (!wide_ or f.typeOf(i.a) == .i32) e.copy(word, d, a) else e.imm(.sll, d, a, 0);
                    // seb wants a number of 32 bits, and above this one there may be anything.
                    if (!wide_ and e.conf.release >= 2) return e.three(if (i.from == .i8) .seb else .seh, d, a, 0);
                    const n = @as(i64, word.bits()) - i.from.bits();
                    try e.imm(if (wide_) .dsll else .sll, d, a, n);
                    try e.imm(if (wide_) .dsra else .sra, d, d, n);
                },
                .bitcast => {
                    if (ty.size() < 4 and ty.isSse() != i.from.isSse()) return error.Unsupported;
                    if (ty.size() != i.from.size()) return error.Unsupported;
                    try e.copy(if (ty.isInt() and i.from.isInt()) word else ty, d, try e.reg(i.a));
                },
                .pack => {
                    var a = try e.reg(i.a);
                    var b = try e.reg(i.b);
                    if (wide_ or !dbl) return error.Unsupported;
                    if (i.from == .f32) {
                        // Either may be where the result goes.
                        try e.copy(.f32, t1, b);
                        try e.copy(.f32, t2, a);
                        a = t2;
                        b = t1;
                    }
                    // In this order: the first leaves the upper half undefined.
                    try e.three(.mtc1, d, a, 0);
                    try e.toUpper(d, b);
                },
                .unpack => {
                    const a = try e.reg(i.a);
                    if (wide_) return error.Unsupported;
                    if (i.imm == 0) return e.copy(.f32, d, a);
                    if (d < vec) return e.fromUpper(d, a);
                    try e.fromUpper(t1, a);
                    try e.copy(.f32, d, t1);
                },
                .sitofp => {
                    const x = i.from == .i64;
                    if (!x and i.from != .i32) return error.Unsupported;
                    try e.three(if (x) .dmtc1 else .mtc1, d, try e.reg(i.a), 0);
                    try e.three(if (dbl) (if (x) .cvt_d_l else .cvt_d_w) else if (x) .cvt_s_l else .cvt_s_w, d, d, 0);
                },
                .fptosi => {
                    const x = i.from == .f64;
                    const l = ty == .i64;
                    try e.three(if (x) (if (l) .trunc_l_d else .trunc_w_d) else if (l) .trunc_l_s else .trunc_w_s, v0, try e.reg(i.a), 0);
                    try e.three(if (l) .dmfc1 else .mfc1, d, v0, 0);
                },
                .fpext, .fptrunc => {
                    if (i.from == ty) return e.copy(ty, d, try e.reg(i.a));
                    try e.three(if (dbl) .cvt_d_s else .cvt_s_d, d, try e.reg(i.a), 0);
                },
                .load => {
                    const from = if (i.from == .void) ty else i.from;
                    // An i32 stays sign-extended; the zeros of a wider result are asked for.
                    const signed = if (i.from == .void) from == .i32 else i.flags.nsw or (from == .i32 and w);
                    if (i.flags.ordered) try e.out(.{ .op = .sync });
                    try e.memory(try loadOp(from, signed), d, i);
                    if (i.flags.ordered) try e.out(.{ .op = .sync });
                },
                .store => {
                    const x = try e.orZero(v, 2);
                    if (i.flags.ordered) try e.out(.{ .op = .sync });
                    try e.memory(try storeOp(ty), x, i);
                },
                .lea => {
                    const s = &f.insts[i.a];
                    if (s.op == .slot) {
                        if (i.b != none) return error.Unsupported;
                        return e.addImm(false, d, sp, e.slotMem(s.aux, s.imm + i.imm).disp);
                    }
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.addImm(w, d, a, i.imm);
                    const b = try e.reg(i.b);
                    if (i.scale == 0) {
                        try e.three(if (w) .addu else .daddu, d, a, b);
                    } else if (six and i.scale <= 4) {
                        try e.out(.{ .op = if (w) .lsa else .dlsa, .d = d, .a = b, .b = a, .c = i.scale });
                    } else {
                        try e.imm(if (w) .sll else .dsll, t1, b, i.scale);
                        try e.three(if (w) .addu else .daddu, d, a, t1);
                    }
                    if (i.imm != 0) try e.addImm(w, d, d, i.imm);
                },
                .reload => try e.one(.{ .d = .{ .reg = d }, .s = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .ty = full(e.conf, ty) }),
                .spill => try e.one(.{ .d = .{ .mem = e.slotMem(e.r.slot[i.aux], 0) }, .s = .{ .reg = try e.reg(i.a) }, .ty = full(e.conf, ty) }),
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
                    if (i.a != none) try e.move(.{ .reg = t9 }, i.a, word);
                    try e.flush();
                    if (i.a != none) try e.out(.{ .op = .jalr, .d = lr, .a = t9 }) else try e.out(.{ .op = .call, .aux = i.aux });
                    if (e.gp and e.conf.gp == .lost and c.noreturn_ == 0) try e.access(try loadOp(word, true), as.gp, sp, e.gp_at);
                    if (e.place(v)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.ret[0]) }, full(e.conf, ty));
                    var other = i.next;
                    while (other != none and f.insts[other].op == .callres) : (other = f.insts[other].next) {
                        if (e.place(other)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.place(1 + @as(usize, @intCast(f.insts[other].imm)))) }, full(e.conf, f.insts[other].ty));
                    }
                    try e.flush();
                },
                .swap, .fetchadd, .cas => try e.exclusive(v),
                .fence => if (i.imm != 0) try e.out(.{ .op = .sync }),
                .frame => switch (i.imm) {
                    0 => try e.access(try loadOp(word, true), d, fp, below(e.conf, 0, lr)),
                    1, 2 => try e.copy(word, d, fp),
                    else => return error.Unsupported,
                },
                .ret => {
                    const ar = f.rets(v);
                    var k: usize = 0;
                    while (k < ar.len) : (k += 2) {
                        const loc: ir.Loc = @bitCast(ar[k + 1]);
                        if (loc.kind == .stack) {
                            // Of a tail call: where this function's own arguments came.
                            if (e.conf.varargs != .no) return error.Unsupported;
                            try e.move(.{ .mem = .{ .base = fp, .disp = @intCast(loc.n) } }, ar[k], f.typeOf(ar[k]));
                        } else try e.move(.{ .reg = ra.regOf(Target, ar[k + 1]) }, ar[k], f.typeOf(ar[k]));
                    }
                    try e.flush();
                    // $gp, if it is needed for the target, is the caller's again after `leave`.
                    const by = i.imm == 2 or (i.imm == 1 and e.gp);
                    if (i.imm == 1 and e.gp) try e.out(.{ .op = .sym, .d = t9, .aux = i.info });
                    if (i.imm == 1 and !by) return e.leave(.{ .op = .tail, .aux = i.info });
                    try e.leave(.{ .op = if (six) .jr6 else .jr, .a = if (by) t9 else lr });
                },
                .trap => try e.out(.{ .op = .@"break" }),
                else => return error.Unsupported,
            }
        }
        /// d <- operand b if a is as `cc` says next to zero, else operand c.
        fn choose(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            const a = try e.reg(i.a);
            const ne = i.cc == .ne;
            const ty = full(e.conf, i.ty);
            const six = e.conf.six();
            if (ty.isSse()) {
                const b = try e.reg(i.b);
                const c = try e.reg(i.c);
                const dbl = ty == .f64;
                try e.copy(ty, d, b);
                if (c == d) return if (b != d) error.Unsupported;
                if (!six) return e.three(if (ne) (if (dbl) .movz_d else .movz_s) else if (dbl) .movn_d else .movn_s, d, c, a);
                try e.out(.{ .op = if (ne) .bne else .beq, .a = a, .imm = 2 });
                return e.copy(ty, d, c);
            }
            if (six) {
                const yes: as.Op = if (ne) .selnez else .seleqz;
                const no: as.Op = if (ne) .seleqz else .selnez;
                const b = try e.either(v, 1, t1);
                const c = try e.either(v, 2, t2);
                if (c == 0) return e.three(yes, d, b, a);
                if (b == 0) return e.three(no, d, c, a);
                try e.three(yes, t1, b, a);
                try e.three(no, d, c, a);
                return e.three(.@"or", d, d, t1);
            }
            // d <- b; then c over it unless b was wanted.
            if (Target.isDirect(f, v, 1)) {
                if (f.insts[i.b].op == .slot) return error.Unsupported;
                try e.movImm(d, f.insts[i.b].imm);
            } else try e.copy(ty, d, try e.reg(i.b));
            const c = try e.either(v, 2, t1);
            try e.three(if (ne) .movz else .movn, d, c, a);
        }
        /// Operand `k` of the choice `v`; a constant goes to `t`.
        fn either(e: *Self, v: V, k: u32, t: u8) !u8 {
            const x = e.f.operand(v, k).?.*;
            if (!Target.isDirect(e.f, v, k)) return e.reg(x);
            const i = &e.f.insts[x];
            if (i.op == .slot) return error.Unsupported;
            if (i.imm == 0) return as.zero;
            try e.movImm(t, i.imm);
            return t;
        }
    };
}

pub fn run(f: *Func, s: *Scratch, conf: Config, r: *const ra.Result, sink: anytype) !void {
    const mark = s.pos;
    defer s.pos = mark;
    const lay = try emit.layout(f, r);
    var record = conf.frame or conf.varargs != .no or lay.has_call or lay.need > conf.stack_align;
    var named = false;
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .frame or (i.op == .param and @as(ir.Loc, @bitCast(i.aux)).kind == .stack)) record = true;
            if (i.op == .frame and i.imm == 2 and conf.varargs == .no) return error.Unsupported;
            if (i.op == .sym or (i.op == .call and i.a == none)) named = true;
            if (i.op == .ret and i.imm != 0) {
                if (i.imm == 2) record = true else named = true;
                const ar = f.rets(v);
                var k: usize = 0;
                while (k < ar.len) : (k += 2) if (@as(ir.Loc, @bitCast(ar[k + 1])).kind == .stack) {
                    record = true;
                };
            }
            if (conf.naked and (i.op == .frame or i.op == .param or i.op == .ret)) return error.Unsupported;
        }
    }
    const gp = conf.gp != .none and named and !conf.naked;
    var buf: [40]u8 = undefined;
    var n: usize = 0;
    if (gp and conf.gp == .kept) {
        buf[0] = as.gp;
        n = 1;
    }
    for (0..32) |g| if (((r.used_gp & conf.saved_gp) >> @intCast(g)) & 1 != 0) {
        buf[n] = @intCast(g);
        n += 1;
    };
    for (0..32) |g| if (((r.used_sse & conf.saved_sse) >> @intCast(g)) & 1 != 0) {
        if (n == buf.len) return error.Unsupported;
        buf[n] = @intCast(vec + g);
        n += 1;
    };
    var room: i64 = lay.size;
    var gp_at: i64 = 0;
    if (gp and conf.gp == .lost and lay.has_call) {
        gp_at = std.mem.alignForward(i64, room, conf.word().size());
        room = gp_at + conf.word().size();
    }
    if (conf.naked) {
        if (lay.size != 0 or lay.need > conf.stack_align) return error.Unsupported;
        n = 0;
        record = false;
    }
    var down: i64 = 0;
    if (record) for ([_]u8{ lr, fp }) |g| {
        down = below(conf, down, g);
    };
    for (buf[0..n]) |g| down = below(conf, down, g);
    var top: i64 = std.mem.alignForward(i64, -down, conf.stack_align);
    var size: i64 = std.mem.alignForward(i64, room, @max(conf.stack_align, lay.need));
    if (size >= 1 << 30) return error.Unsupported;
    const realign = lay.need > conf.stack_align;
    // One step where the saved registers stay in reach.
    if (!realign and top + size < 0x7000) {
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
        .gp = gp,
        .gp_at = gp_at,
    };
    // Without a call there is no slot to keep it in, and no need.
    if (gp and !lay.has_call and conf.gp == .lost) e.conf.gp = .kept;
    const fwd = try emit.forward(f, s, &e);
    f.slots_at = .{ .reg = sp };
    f.frame_at = if (record) .{ .reg = fp } else .{};
    if (!conf.naked) try e.enter();
    for (f.rpo[0..f.nr], 0..) |b, k| {
        if (fwd[b] != b) continue;
        try sink.label(b);
        if (b == 0) {
            var v = f.blocks[0].first;
            while (v != none and f.insts[v].op == .param) : (v = f.insts[v].next) {
                const p = e.place(v) orelse continue;
                const ty = full(conf, f.insts[v].ty);
                const loc: ir.Loc = @bitCast(f.insts[v].aux);
                if (loc.kind == .stack) {
                    try e.push(p, .{ .mem = .{ .base = fp, .disp = @intCast(conf.above() + loc.n) } }, ty);
                } else try e.push(p, .{ .reg = ra.regOf(Target, f.insts[v].aux) }, ty);
            }
            try e.flush();
        }
        // The unwinder comes from a call that may have changed $gp, as every call of o32 may.
        if (e.gp and e.conf.gp == .lost) for (f.preds(b)) |q| {
            const x = f.term(q);
            if (x == none or f.insts[x].op != .invoke or f.blocks[q].succ[1] != b) continue;
            try e.access(try loadOp(conf.word(), true), as.gp, sp, e.gp_at);
            break;
        };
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

/// How to undo the frame, from an instruction on.
pub const Unwind = struct {
    /// The index of the instruction; `Code.at` has its place.
    at: u32,
    op: Op,

    pub const Op = union(enum) {
        /// The stack pointer the caller had is this register plus `off`.
        cfa: struct { reg: u8, off: i64 },
        /// The caller's `reg` is in memory, `off` behind that stack pointer.
        saved: struct { reg: u8, off: i64 },
        restored: u8,
        /// Keep all this, and go back to it: behind a return that is not the end.
        remember,
        recall,
    };
};

/// A sink that makes machine code: every jump gets the instruction that runs before it is taken,
/// and a longer way where its own does not reach. Symbols are left to the caller: `sym` takes
/// `sym_size` bytes, `gp` `gp_size`, a call `call_size`, and `refs` says where they are.
pub const Code = struct {
    m: []M,
    n: u32 = 0,
    /// Where each instruction begins, and the end; as long as `m` and one more. Of one that went
    /// behind its jump, where the jump is.
    at: []u32,
    /// Bytes of each instruction.
    size: []u16,
    labels: []u32, // per block, `none` at first; indexes `m`
    bytes: []u8,
    len: u32 = 0,
    refs: []Ref,
    nr: usize = 0,
    big: bool = false,
    wide: bool = false,
    six: bool = false,
    sym_size: u16 = 8,
    gp_size: u16 = 12,
    /// With the four bytes behind the jump.
    call_size: u16 = 8,
    /// By symbol instead, for as many as there are; a tail call is a call. A multiple of 4, 0 too.
    each_sym: []const u16 = &.{},
    each_call: []const u16 = &.{},
    /// The addresses of these symbols come from a table: `more` bytes behind the others add the
    /// distance.
    behind: []const bool = &.{},
    /// Calls of these symbols are no jumps: their bytes stand for something else.
    inlined: []const bool = &.{},

    /// Room for what `Unwind` says, no more than there are instructions; empty: nobody asks.
    unwind: []Unwind = &.{},
    nu: usize = 0,

    /// `filled`: of a call, the four bytes behind the jump are there already, and not in `size`.
    pub const Ref = struct { at: u32, size: u16, m: M, filled: bool = false };

    /// What it takes to add `imm`: `addiu`, or a number in $at first.
    pub fn more(imm: i64) u16 {
        return if (imm == 0) 0 else if (as.fits16(imm)) 4 else 12;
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

    /// It goes to a block or to an instruction nearby.
    fn isNear(m: *const M) bool {
        return m.op == .b or as.isBranch(m.op);
    }
    fn isCall(p: *const Code, m: *const M) bool {
        return (m.op == .call or m.op == .tail) and !(m.aux < p.inlined.len and p.inlined[m.aux]);
    }
    fn target(p: *const Code, k: usize) Error!u32 {
        const m = &p.m[k];
        const to = if (m.aux != none) p.labels[m.aux] else std.math.cast(u32, @as(i64, @intCast(k)) + m.imm) orelse return error.Unsupported;
        if (to > p.n) return error.Unsupported; // a block that was never printed
        return to;
    }
    /// The instruction in front of the jump `k` may run behind it.
    fn fits(p: *const Code, k: usize) bool {
        if (k == 0) return false;
        const m = &p.m[k];
        const e = as.effect(&p.m[k - 1]) orelse return false;
        const Bit = struct {
            fn of(g: u8) u64 {
                return if (g == 0) 0 else @as(u64, 1) << @as(u6, @intCast(g & 63));
            }
        };
        var reads: u64 = 0;
        var writes: u64 = 0;
        if (m.op == .call or m.op == .tail) {
            for ([_]u8{ t0, t1, t2, t9, as.gp, lr }) |g| writes |= Bit.of(g);
        } else {
            reads = Bit.of(m.a) | Bit.of(m.b);
            writes = Bit.of(m.d);
        }
        return e.writes & (reads | writes) == 0 and e.reads & writes == 0;
    }
    /// The instruction in front of `k`, which is a jump, stands behind it.
    pub fn swapped(p: *const Code, k: usize) bool {
        const m = &p.m[k];
        if (m.op == .b and p.size[k] > 8) return false;
        return (as.isJump(m.op) or m.op == .call or m.op == .tail) and m.c == 1;
    }
    const long = 7 * 4;

    pub fn finish(p: *Code) Error!void {
        const list = p.m[0..p.n];
        if (p.at.len <= list.len or p.size.len < list.len) return error.NoSpace;
        // Where something jumps to: nothing may be taken away in front of it.
        @memset(p.size[0..p.n], 0);
        for (p.labels) |l| if (l < p.n) {
            p.size[l] = 1;
        };
        for (list, 0..) |*m, k| if (isNear(m) and m.aux == none) {
            const to = try p.target(k);
            if (to < p.n) p.size[to] = 1;
        };
        for (list, 0..) |*m, k| {
            const jump = as.isJump(m.op) or p.isCall(m);
            if (jump) m.c = @intFromBool(p.size[k] == 0 and p.fits(k));
        }
        for (list, p.size[0..p.n]) |*m, *size| {
            switch (m.op) {
                .sym => {
                    size.* = if (m.aux < p.each_sym.len) p.each_sym[m.aux] else p.sym_size;
                    if (m.aux < p.behind.len and p.behind[m.aux]) size.* += more(m.imm);
                },
                .gp => size.* = p.gp_size,
                .call, .tail => {
                    size.* = if (m.aux < p.each_call.len) p.each_call[m.aux] else p.call_size;
                    if (p.isCall(m)) {
                        if (size.* < 8) return error.Unsupported;
                        if (m.c == 1) size.* -= 4;
                    }
                },
                else => size.* = if (as.isJump(m.op) and m.c != 1) 8 else 4,
            }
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
            for (list, 0..) |*m, k| if (isNear(m) and p.size[k] <= 8) {
                const x = try p.distance(k);
                if (x - 4 >= -0x20000 and x - 4 < 0x20000) continue;
                p.size[k] = if (m.op == .b) long else long + p.size[k];
                again = true;
            };
        }
        if (p.at[p.n] > p.bytes.len) return error.NoSpace;
        p.len = 0;
        for (list, 0..) |*m, k| {
            // It comes behind the next one.
            if (k + 1 < list.len and p.swapped(k + 1)) continue;
            const behind: ?M = if (p.swapped(k)) list[k - 1] else null;
            const size = p.size[k];
            switch (m.op) {
                .sym, .call, .tail, .gp => {
                    if (p.nr == p.refs.len) return error.NoSpace;
                    p.refs[p.nr] = .{ .at = p.len, .size = size, .m = m.*, .filled = behind != null };
                    p.nr += 1;
                    // Nothing may run into a symbol that nobody filled in.
                    @memset(p.bytes[p.len..][0..size], 0);
                    p.len += size;
                    if (behind) |x| try p.put(x);
                    continue;
                },
                else => {},
            }
            if (!as.isJump(m.op)) {
                try p.put(m.*);
                continue;
            }
            var x = m.*;
            if (isNear(m)) {
                x.imm = try p.distance(k);
                if (size > 8) {
                    const to = @as(i64, p.at[try p.target(k)]);
                    if (m.op != .b) {
                        x.op = as.invert(x.op);
                        x.imm = 8 + long;
                        try p.put(x);
                        try p.put(behind orelse .{ .op = .nop });
                    }
                    // Past $ra, which the function may not have saved.
                    const off = to - (p.len + 12);
                    try p.put(.{ .op = .@"or", .d = t0, .a = lr });
                    try p.put(.{ .op = .bal, .imm = 8 });
                    try p.put(.{ .op = .lui, .d = t2, .imm = ((off + 0x8000) >> 16) & 0xffff });
                    try p.put(.{ .op = .addiu, .d = t2, .a = t2, .imm = ir.signExtend(off, 16) });
                    try p.put(.{ .op = if (p.wide) .daddu else .addu, .d = t2, .a = t2, .b = lr });
                    try p.put(.{ .op = if (p.six) .jr6 else .jr, .a = t2 });
                    try p.put(.{ .op = .@"or", .d = lr, .a = t0 });
                    continue;
                }
            }
            try p.put(x);
            try p.put(behind orelse .{ .op = .nop });
        }
        if (p.len != p.at[p.n]) return error.Unsupported;
    }
    /// How far the jump `k` goes, in bytes from itself.
    fn distance(p: *const Code, k: usize) Error!i64 {
        const from = @as(i64, p.at[k]) - (if (p.swapped(k)) @as(i64, 4) else 0);
        return @as(i64, p.at[try p.target(k)]) - from;
    }
    fn put(p: *Code, m: M) Error!void {
        std.mem.writeInt(u32, p.bytes[p.len..][0..4], try as.encode(m), if (p.big) .big else .little);
        p.len += 4;
    }
};

test "the instruction behind a jump" {
    var m: [16]M = undefined;
    var at: [17]u32 = undefined;
    var size: [16]u16 = undefined;
    var bytes: [128]u8 = undefined;
    var refs: [4]Code.Ref = undefined;
    var labels = @as([2]u32, @splat(none));
    var p: Code = .{ .m = &m, .at = &at, .size = &size, .labels = &labels, .bytes = &bytes, .refs = &refs, .big = true };
    try p.label(0);
    try p.inst(.{ .op = .addu, .d = 2, .a = 4, .b = 5 }); // moves
    try p.inst(.{ .op = .beq, .a = 4, .aux = 1 });
    try p.inst(.{ .op = .addiu, .d = 6, .a = 6, .imm = 1 }); // the jump reads what it writes
    try p.inst(.{ .op = .bne, .a = 6, .aux = 0 });
    try p.inst(.{ .op = .@"or", .d = 4, .a = 6 }); // moves behind the call
    try p.inst(.{ .op = .call, .aux = 0 });
    try p.inst(.{ .op = .addiu, .d = 2, .a = 2, .imm = 1 }); // somebody jumps to the next one
    try p.label(1);
    try p.inst(.{ .op = .jr, .a = 31 });
    try p.finish();
    const want = [_]u32{ 0x10800007, 0x00851021, 0x24c60001, 0x14c0fffc, 0, 0, 0x00c02025, 0x24420001, 0x03e00008, 0 };
    try std.testing.expectEqual(@as(u32, 4 * want.len), p.len);
    for (want, 0..) |x, k| try std.testing.expectEqual(x, std.mem.readInt(u32, bytes[4 * k ..][0..4], .big));
    try std.testing.expectEqual(@as(usize, 1), p.nr);
    try std.testing.expectEqual(@as(u32, 20), refs[0].at);
    try std.testing.expectEqual(@as(u16, 4), refs[0].size);
    try std.testing.expect(refs[0].filled);
}

test "branches reach" {
    var m: [33000]M = undefined;
    var at: [33001]u32 = undefined;
    var size: [33000]u16 = undefined;
    var bytes: [133000]u8 = undefined;
    var refs: [1]Code.Ref = undefined;
    // From the branch over `n` instructions and a jump back of two: 4 * n + 16 bytes.
    for ([_]u32{ 1, 1000, 32764, 32765, 32766, 32900 }) |n| {
        var labels = @as([3]u32, @splat(none));
        var p: Code = .{ .m = &m, .at = &at, .size = &size, .labels = &labels, .bytes = &bytes, .refs = &refs };
        try p.label(0);
        try p.inst(.{ .op = .beq, .a = 10, .aux = 2 });
        for (0..n) |_| try p.inst(.{ .op = .sync });
        try p.label(1);
        try p.inst(.{ .op = .b, .aux = 0 });
        try p.label(2);
        try p.inst(.{ .op = .jr, .a = 31 });
        try p.finish();
        const far = 4 * n + 16 - 4 >= 0x20000;
        try std.testing.expectEqual(@as(u16, if (far) 36 else 8), p.size[0]);
        const read = struct {
            fn word(b: []const u8, k: usize) u32 {
                return std.mem.readInt(u32, b[k..][0..4], .little);
            }
        }.word;
        if (!far) {
            try std.testing.expectEqual(0x11400000 | (n + 3), read(&bytes, 0));
            continue;
        }
        // bne $10, $0 over it all; then to where `jr $31` is, from behind the `bal`.
        try std.testing.expectEqual(@as(u32, 0x15400008), read(&bytes, 0));
        const off = (@as(u32, read(&bytes, 16) & 0xffff) << 16) +% @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(read(&bytes, 20))))))));
        try std.testing.expectEqual(@as(u32, 0x03e00008), read(&bytes, 20 + off));
    }
}
