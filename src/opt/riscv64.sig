//! RISC-V, 64 and 32 bits: instruction selection, what the register allocator has to know, and the
//! output as riscv64_asm.sig's instructions. The order of the steps is that of x86-64.
//!
//! A value of type i32 always lies in its register sign-extended to 64 bits: that is what the
//! `w` instructions, `lw` and the calling convention make, and it lets one comparison serve
//! both widths. Above an i8 or i16 there is garbage, as everywhere.
//!
//! A processor of 32 bits (`Config.rv32`, and `ptr` of the function is .i32) does everything to
//! whole registers. The code below names the `w` instructions all the same and `E.out` turns
//! them into the plain ones; what has no such form is `error.Unsupported`. Integers of 64 bits
//! are gone before this file sees them (split64.sig).
//!
//! There are no flags. A branch compares for itself (`brcc` keeps the comparison's operands);
//! `setcc` compares into a register; `selcc` asks whether its operand a is zero.

const std = @import("std");
const ir = @import("ir.sig");
const cfg = @import("cfg.sig");
const loops = @import("loops.sig");
const sel = @import("select.sig");
const ra = @import("regalloc.sig");
const emit = @import("emit.sig");
pub const as = @import("riscv64_asm.sig");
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
/// The stack pointer as the function found it (below the saved arguments, see `Config.varargs`).
const fp = 8;
/// No value lives in these. t0 breaks copy cycles; t1 holds constants and quotients; t2 far
/// addresses.
const t0 = 5;
const t1 = 6;
const t2 = 7;
/// The smallest one there is.
const page: i64 = 4096;
const v0 = vec + 30;
const v1 = vec + 31;

pub const Config = struct {
    /// Registers of 32 bits.
    rv32: bool = false,
    /// Half the registers: x0-x15 (RV32E, RV64E). Give `saved_gp` and `stack_align` that fit.
    e: bool = false,
    /// What the stack pointer is a multiple of: 4 in ilp32e, 8 in lp64e.
    stack_align: u32 = 16,
    /// Multiplications and divisions of a processor without M; null: `error.Unsupported`.
    lib: ?*const Lib = null,
    /// Registers a function must give back as it found them: s1-s11 and, where floats travel in
    /// registers of their own (lp64d), fs0-fs11.
    saved_gp: u32 = 0x0ffc_0200,
    saved_sse: u32 = 0x0ffc_0300,
    /// Extensions. An instruction of one that is missing is `error.Unsupported`.
    m: bool = true,
    a: bool = true,
    f: bool = true,
    d: bool = true,
    zba: bool = false,
    zbb: bool = false,
    zbs: bool = false,
    /// Short instructions: only a preference here, `Code` makes them.
    c: bool = true,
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
        return if (c.rv32) .i32 else .i64;
    }
    /// Bytes that `varargs` stores.
    fn above(c: Config) i64 {
        return if (c.varargs) argRegs(c) * c.word().size() else 0;
    }
    fn argRegs(c: Config) i64 {
        return if (c.e) 6 else 8;
    }
    fn has(c: Config, x: as.Ext) bool {
        return switch (x) {
            .i, .z => true,
            inline else => |t| @field(c, @tagName(t)),
        };
    }
};
const Conf = Config;

/// The caller's symbols of the run-time library's functions for integers. Two each: for 32 bits,
/// and for 64 (never asked for by a processor of 32 bits, where split64.sig calls them).
pub const Lib = struct {
    mul: [2]u32 = @splat(none), // __mulsi3, __muldi3
    udiv: [2]u32 = @splat(none), // __udivsi3, __udivdi3
    sdiv: [2]u32 = @splat(none), // __divsi3, __divdi3
    urem: [2]u32 = @splat(none), // __umodsi3, __umoddi3
    srem: [2]u32 = @splat(none), // __modsi3, __moddi3
    /// The product of numbers of two registers each: __muldi3, or __multi3.
    twice: u32 = none,
    /// Registers these may change.
    gp_clobber: u32 = 0xf003_fce2,
    sse_clobber: u32 = 0,
};

/// Everything after the machine-independent passes. `sink` has label(block), inst(M) and
/// frame(Unwind.Op).
pub fn generate(f: *Func, s: *Scratch, conf: Config, sink: anytype) !void {
    if (f.ptr != conf.word() or (conf.e and conf.d)) return error.Unsupported;
    if (!conf.m) if (conf.lib) |lib| try calls(f, lib);
    try select(f, s, conf);
    const r = if (conf.e) try ra.For(TargetOf(true)).run(f, s, conf) else try ra.For(Target).run(f, s, conf);
    try run(f, s, conf, &r, sink);
}

/// Products and quotients as calls, for a processor without M. Changes no block. `generate` does it
/// where `conf.lib` is given; whoever calls `select` and `run` alone does it before.
pub fn calls(f: *Func, lib: *const Lib) Error!void {
    const Make = struct {
        f: *Func,
        lib: *const Lib,
        /// The call goes in front of `at`.
        fn call(m: @This(), at: V, sym: u32, ty: Ty, args: []const V) Error!V {
            if (sym == none) return error.Unsupported;
            const n: u32 = @intCast(args.len);
            const info = try m.f.newExtra(ir.Call.words + 2 * n);
            const c = try m.f.before(at, .{ .op = .call, .ty = ty, .aux = sym, .info = info });
            m.f.call(c).* = .{ .gp_clobber = m.lib.gp_clobber, .sse_clobber = m.lib.sse_clobber, .ret = .{ ir.Loc.gp(10), ir.Loc.gp(11) }, .stack_size = 0, .noreturn_ = 0, .nargs = n };
            for (args, 0..) |x, k| {
                m.f.args(c)[2 * k] = x;
                m.f.args(c)[2 * k + 1] = ir.Loc.gp(@intCast(10 + k));
            }
            m.f.has_call = true;
            return c;
        }
        fn one(m: @This(), at: V, op: ir.Op, ty: Ty, from: Ty, a: V, imm: i64) Error!V {
            return m.f.before(at, .{ .op = op, .ty = ty, .from = from, .a = a, .imm = imm });
        }
    };
    const m: Make = .{ .f = f, .lib = lib };
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = f.insts[v];
            const syms = switch (i.op) {
                .mul => lib.mul,
                .udiv => lib.udiv,
                .sdiv => lib.sdiv,
                .urem => lib.urem,
                .srem => lib.srem,
                .mulhu, .mulhs => @as([2]u32, @splat(none)),
                else => continue,
            };
            if (!i.ty.isInt()) continue;
            var a = i.a;
            var y = if (i.b != none) i.b else try f.before(v, .{ .op = .iconst, .ty = i.ty, .imm = ir.signExtend(i.imm, i.ty.bits()) });
            const signed = i.op != .udiv and i.op != .urem and i.op != .mulhu;
            const ext: ir.Op = if (signed) .sext else .zext;
            var x: V = undefined;
            if (i.op != .mulhu and i.op != .mulhs) {
                if (i.ty.size() >= 4) {
                    x = try m.call(v, syms[@intFromBool(i.ty == .i64)], i.ty, &.{ a, y });
                } else {
                    a = try m.one(v, ext, .i32, i.ty, a, 0);
                    y = try m.one(v, ext, .i32, i.ty, y, 0);
                    x = try m.one(v, .trunc, i.ty, .i32, try m.call(v, syms[0], .i32, &.{ a, y }), 0);
                }
            } else if (i.ty == f.ptr) {
                const top = i.ty.bits() - 1;
                const zeros = if (signed) none else try f.before(v, .{ .op = .iconst, .ty = i.ty });
                const ah = if (signed) try m.one(v, .sar, i.ty, .void, a, top) else zeros;
                const yh = if (signed) try m.one(v, .sar, i.ty, .void, y, top) else zeros;
                if (f.big) {
                    // The upper half is the first of two registers, as it is in memory.
                    x = try m.call(v, lib.twice, i.ty, &.{ ah, a, yh, y });
                } else {
                    const c = try m.call(v, lib.twice, i.ty, &.{ a, ah, y, yh });
                    // It stands right behind its call.
                    f.insts[v] = .{ .op = .callres, .ty = i.ty, .a = c, .loc = i.loc, .block = i.block, .prev = c, .next = i.next };
                    continue;
                }
            } else if (i.ty == .i32) {
                a = try m.one(v, ext, .i64, .i32, a, 0);
                y = try m.one(v, ext, .i64, .i32, y, 0);
                const c = try m.call(v, lib.mul[1], .i64, &.{ a, y });
                x = try m.one(v, .trunc, .i32, .i64, try m.one(v, .shr, .i64, .void, c, 32), 0);
            } else return error.Unsupported;
            const j = &f.insts[v];
            j.op = .copy;
            j.a = x;
            j.b = none;
            j.imm = 0;
            j.flags = .{};
        }
    }
}

/// What the allocator asks.
pub const Target = TargetOf(false);
/// `few`: only x0-x15.
fn TargetOf(comptime few: bool) type {
    return struct {
        pub const Config = Conf;
        pub const regs = 64;
        pub const vec = as.vec;
        /// Zero, the return address, the stack, the program's data, the thread, the frame.
        pub const fixed = if (few)
            [_]u8{ 0, lr, sp, 3, 4, fp, t0, t1, t2, v0, v1, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31 }
        else
            [_]u8{ 0, lr, sp, 3, 4, fp, t0, t1, t2, v0, v1 };

        pub fn allowed(_: u32, ty: Ty) bool {
            return !ty.isVec();
        }
        /// Most short instructions name only x8-x15 and f8-f15.
        pub fn costly(g: usize) bool {
            return g & 0x18 != 8;
        }
        /// Operands read after the result's register has been written.
        pub fn isLate(f: *const Func, v: V, k: u32, _: Conf) bool {
            const i = &f.insts[v];
            return switch (i.op) {
                .cas => true,
                .swap, .fetchadd => i.ty.size() < 4,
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
                .selcc => k > 0 and as.fits12(d.imm),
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
                    // Two short bytes less are worth little next to an instruction less.
                    const little: f32 = if (conf.c) w * 0.1 else 0;
                    switch (i.op) {
                        .copy, .trunc, .bitcast => both(r, v, i.a, w),
                        .sext => both(r, v, i.a, if (i.from == .i32) w else little),
                        .zext => both(r, v, i.a, little),
                        .selcc => both(r, v, i.b, w),
                        .add, .@"and", .@"or", .xor => {
                            both(r, v, i.a, little);
                            if (i.b != none) both(r, v, i.b, little * 0.9);
                        },
                        .sub, .shl, .shr, .sar => both(r, v, i.a, little),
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
/// Bits of `ty` that one instruction can set or flip and leave the upper half as it should be.
fn freeBit(f: *const Func, ty: Ty) u32 {
    return if (ty == .i32 and f.ptr == .i64) 31 else ty.bits();
}
/// `setcc` takes this constant.
fn compares(cc: ir.Cc, x: i64) bool {
    return switch (cc) {
        .eq, .ne, .slt, .sge, .ult, .uge => as.fits12(x),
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
                .load, .store => try address(f, v, &known),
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
                    if (as.fits12(i.imm)) continue;
                    if (i.op == .@"and") {
                        i.imm = ir.signExtend(i.imm, i.ty.bits());
                        if (ones(i.imm) != null) continue;
                        if (conf.zbs) if (single(~i.imm, i.ty)) |n| if (n < freeBit(f, i.ty)) continue;
                    } else if (conf.zbs) if (single(i.imm, i.ty)) |n| if (n < freeBit(f, i.ty)) continue;
                    const c = try known.con(f, v, i.ty, i.imm);
                    f.insts[v].b = c;
                },
                .mul, .mulhu, .mulhs, .udiv, .sdiv, .urem, .srem => if (imm) {
                    if (i.op == .mul and conf.zba and i.ty == f.ptr and (i.imm == 3 or i.imm == 5 or i.imm == 9)) {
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
                .popcnt, .clz, .ctz, .bswap => {
                    if (i.ty != .i32 and i.ty != .i64) return error.Unsupported;
                    if (!conf.zbb) try bits(f, v, &known, conf.m);
                },
                else => {},
            }
        }
    }
}
/// These without Zbb, by shifts and masks.
fn bits(f: *Func, v: V, known: *Known, mul: bool) Error!void {
    const Make = struct {
        f: *Func,
        v: V,
        ty: Ty,
        k: *Known,
        mul: bool,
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
            if (m.mul) {
                x = try m.two(.mul, x, try m.mask(0x0101_0101_0101_0101));
            } else {
                var n: i64 = 8;
                while (n < m.ty.bits()) : (n *= 2) x = try m.two(.add, x, try m.by(.shl, x, n));
            }
            return m.by(.shr, x, m.ty.bits() - 8);
        }
    };
    const i = f.insts[v];
    const m: Make = .{ .f = f, .v = v, .ty = i.ty, .k = known, .mul = mul };
    var x = i.a;
    switch (i.op) {
        .popcnt => x = try m.popcnt(x),
        .clz => {
            // Every bit below the first one too; the rest are zeros to count.
            var n: i64 = 1;
            while (n < i.ty.bits()) : (n *= 2) x = try m.two(.@"or", x, try m.by(.shr, x, n));
            x = try m.popcnt(try m.by(.xor, x, -1));
        },
        // The ones of ~x & (x - 1) are the zeros below the first one.
        .ctz => x = try m.popcnt(try m.two(.@"and", try m.by(.xor, x, -1), try m.by(.add, x, -1))),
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
    j.op = .copy;
    j.a = x;
    j.b = none;
    j.c = none;
    j.imm = 0;
}
/// A register and 12 bits.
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
            if (e.op == .@"and" and e.ty == d.ty) if (if (e.b == none) e.imm else f.constOf(e.b)) |m| if (single(m, e.ty)) |n| if (n > 10) {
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
        if (uses[c] == 1 and d.cc == .ne) {
            // Equal, and the other way around.
            sel.release(f, c, uses);
            const e = try f.before(at, .{ .op = .setcc, .ty = .i8, .cc = .eq, .from = d.ty, .a = d.a, .b = d.b });
            uses[e] = 1;
            return .{ .cc = .eq, .a = e };
        }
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
            const d = f.insts[i.a];
            if (conf.zbb and d.op == .icmp and uses[i.a] == 1 and (i.ty == .i32 or i.ty == .i64) and d.ty == i.ty and d.cc != .eq and d.cc != .ne) {
                // The smaller or larger of the two that were compared.
                const Same = struct {
                    fn is(g: *const Func, x: V, y: V, c: i64) bool {
                        return if (y != none) x == y else g.constOf(x) != null and g.constOf(x).? == c;
                    }
                };
                const less = switch (d.cc) {
                    .slt, .sle, .ult, .ule => true,
                    else => false,
                };
                const straight = i.b == d.a and Same.is(f, i.c, d.b, d.imm);
                const crossed = i.c == d.a and Same.is(f, i.b, d.b, d.imm);
                if ((straight or crossed) and !sameValue(f, i.b, i.c)) {
                    sel.release(f, i.a, uses);
                    i.op = if (less == straight) .fmin else .fmax;
                    i.cc = if (d.cc.isSigned()) .slt else .ult;
                    i.a = i.b;
                    i.b = i.c;
                    i.c = none;
                    return;
                }
            }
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
            if (i.b == none or i.ty != f.ptr) return;
            if (!conf.zba) return;
            for ([_][2]V{ .{ i.b, i.a }, .{ i.a, i.b } }) |p| {
                const d = f.insts[p[0]];
                if (d.op != .shl or d.b != none or d.ty != f.ptr or uses[p[0]] != 1 or p[0] == p[1] or d.imm < 1 or d.imm > 3) continue;
                i.op = .lea;
                i.imm = 0;
                i.a = p[1];
                i.b = d.a;
                i.scale = @intCast(d.imm);
                f.remove(p[0]);
                break;
            }
            unsigned(f, v, uses);
        },
        .lea => if (conf.zba) unsigned(f, v, uses),
        .@"and", .@"or", .xor => {
            if (i.op == .@"or" and conf.zbb and turn(f, v, uses)) return;
            if (!conf.zbb or i.b == none or i.a == i.b) return;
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
fn sameValue(f: *const Func, a: V, b: V) bool {
    if (a == b) return true;
    const x = f.constOf(a) orelse return false;
    const y = f.constOf(b) orelse return false;
    return x == y;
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
    if (i.b != none or as.fits12(i.imm)) return;
    const c = try f.before(v, .{ .op = .iconst, .ty = f.ptr, .imm = i.imm });
    uses[c] = 1;
    f.insts[v].b = c;
    f.insts[v].imm = 0;
}
/// An index of 32 unsigned bits needs no extension of its own (`from`: .i32).
fn unsigned(f: *Func, v: V, uses: []u32) void {
    const i = &f.insts[v];
    if (i.b == none or i.ty != .i64) return;
    for (0..if (i.op == .add or i.scale == 0) 2 else 1) |k| {
        const x = if (k == 0) i.b else i.a;
        const d = f.insts[x];
        if (d.op != .zext or d.from != .i32 or d.ty != .i64 or uses[x] != 1 or i.a == i.b) continue;
        if (k == 1) i.a = i.b;
        i.op = .lea;
        i.b = d.a;
        i.from = .i32;
        f.remove(x);
        return;
    }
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
/// The bits of a 32-bit float that is exactly this f64, for processors that cannot move one from
/// a general register.
fn halfOf(bits64: i64) ?u32 {
    const x: f64 = @bitCast(bits64);
    if (x != x) return null;
    const y: f32 = @floatCast(x);
    return if (@as(i64, @bitCast(@as(f64, y))) == bits64) @bitCast(y) else null;
}
/// Where register `g` is saved, below what has been saved down to `off`.
fn below(conf: Config, off: i64, g: u8) i64 {
    // The tables for unwinding count in words, also where floats have only half of one.
    const n: i64 = if (g < vec or !conf.d) conf.word().size() else 8;
    return std.mem.alignBackward(i64, off - n, n);
}
fn loadOp(ty: Ty, signed: bool) Error!as.Op {
    return switch (ty) {
        .i8 => if (signed) .lb else .lbu,
        .i16 => if (signed) .lh else .lhu,
        .i32 => if (signed) .lw else .lwu,
        .i64 => .ld,
        .f32 => .flw,
        .f64 => .fld,
        else => error.Unsupported,
    };
}
fn storeOp(ty: Ty) Error!as.Op {
    return switch (ty) {
        .i8 => .sb,
        .i16 => .sh,
        .i32 => .sw,
        .i64 => .sd,
        .f32 => .fsw,
        .f64 => .fsd,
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
        /// Eight bytes for a float on its way, where a function needs them.
        scratch: i64,

        fn out(e: *Self, m0: M) !void {
            if (!e.conf.has(as.info(m0.op).x)) return error.Unsupported;
            var m = m0;
            if (e.conf.rv32) m.op = as.narrow(m.op) orelse return error.Unsupported;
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
            if (d >= vec and s >= vec) return e.three(if (dbl) .fsgnj_d else .fsgnj_s, d, s, s);
            if (d >= vec) return e.three(if (dbl) .fmv_d_x else .fmv_w_x, d, s, 0);
            if (s >= vec) return e.three(if (dbl) .fmv_x_d else .fmv_x_w, d, s, 0);
            try e.imm(.addi, d, s, 0);
        }
        fn movImm(e: *Self, d: u8, x: i64) !void {
            var buf: [as.li_max]M = undefined;
            for (as.li(d, if (e.conf.rv32) ir.signExtend(x, 32) else x, &buf)) |m| try e.out(m);
        }
        /// d <- a + x; both may be the stack pointer.
        fn addImm(e: *Self, op: as.Op, d: u8, a: u8, x: i64) !void {
            if (x == 0 and op == .addi) return e.copy(.i64, d, a);
            if (as.fits12(x)) return e.imm(op, d, a, x);
            if (d != sp and x >= -4096 and x <= 4094) {
                const half: i64 = if (x < 0) -2048 else 2047;
                try e.imm(op, d, a, half);
                return e.imm(op, d, d, x - half);
            }
            if (a == t1) return error.Unsupported;
            try e.movImm(t1, x);
            try e.three(if (op == .addi) .add else .addw, d, a, t1);
        }
        /// `op` between a register (d or b) and [base + off].
        fn access(e: *Self, op: as.Op, x: u8, base: u8, off: i64) !void {
            var a = base;
            var o = off;
            if (!as.fits12(o)) {
                const lo = ir.signExtend(o, 12);
                try e.movImm(t2, o - lo);
                try e.three(.add, t2, t2, a);
                a = t2;
                o = lo;
            }
            const s = as.info(op).f == .s;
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
                    .addr => |x| try e.addImm(.addi, d, x.base, x.disp),
                },
                .mem => |d| switch (m.s) {
                    .reg => |s| try e.access(try storeOp(if (s < vec) plain else m.ty), s, d.base, d.disp),
                    .imm => |x| {
                        if (x != 0) try e.movImm(t1, x);
                        try e.access(try storeOp(plain), if (x == 0) as.zero else t1, d.base, d.disp);
                    },
                    .mem => |x| {
                        if (plain == .i64 and e.conf.rv32) {
                            try e.access(.fld, v1, x.base, x.disp);
                            return e.access(.fsd, v1, d.base, d.disp);
                        }
                        try e.access(try loadOp(plain, true), t1, x.base, x.disp);
                        try e.access(try storeOp(plain), t1, d.base, d.disp);
                    },
                    .addr => |x| {
                        try e.addImm(.addi, t1, x.base, x.disp);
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
        fn saved_at(e: *Self, save: bool) !void {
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
                    try e.three(.sub, t0, sp, t0);
                    try e.touch();
                    try e.out(.{ .op = .bne, .a = sp, .b = t0, .imm = -2 });
                    size &= page - 1;
                }
            }
            if (size != 0) try e.addImm(.addi, sp, sp, -size);
        }
        fn touch(e: *Self) !void {
            try e.three(.sub, sp, sp, t1);
            try e.access(.sb, 0, sp, 0);
        }
        fn enter(e: *Self) !void {
            const above = e.conf.above();
            if (above != 0) {
                try e.addImm(.addi, sp, sp, -above);
                const n: i64 = e.f.ptr.size();
                for (0..@intCast(e.conf.argRegs())) |k| try e.access(try storeOp(e.f.ptr), @intCast(10 + k), sp, n * @as(i64, @intCast(k)));
            }
            if (e.top != 0) try e.addImm(.addi, sp, sp, -e.top);
            if (e.top + above != 0) try e.frame(.{ .cfa = .{ .reg = sp, .off = e.top + above } });
            try e.saves(true);
            try e.saved_at(true);
            if (e.record) {
                try e.addImm(.addi, fp, sp, e.top);
                try e.frame(.{ .cfa = .{ .reg = fp, .off = above } });
            } else if (e.size != 0) {
                // No saved register is read before the stack pointer is back.
                try e.down();
                return e.frame(.{ .cfa = .{ .reg = sp, .off = e.top + e.size + above } });
            }
            if (e.size != 0) try e.down();
            if (e.realign != 0) try e.imm(.andi, sp, sp, -@as(i64, e.realign));
        }
        /// `last`: the return, or the jump of a tail call.
        fn leave(e: *Self, last: M) !void {
            const back = e.top + e.conf.above();
            if (back + e.size != 0) try e.frame(.remember);
            if (e.realign != 0) {
                try e.addImm(.addi, sp, fp, -e.top);
            } else if (e.size != 0) try e.addImm(.addi, sp, sp, e.size);
            if (back + e.size != 0) try e.frame(.{ .cfa = .{ .reg = sp, .off = back } });
            try e.saves(false);
            if (back != 0) {
                try e.saved_at(false);
                try e.addImm(.addi, sp, sp, back);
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
                            try e.imm(.xori, d, a, x);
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
        fn branch(e: *Self, t: *const ir.Inst, not: bool, to: B) !void {
            const cc = if (not) t.cc.invert() else t.cc;
            var a = try e.reg(t.a);
            var b = try e.reg(t.b);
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
            if (n <= 11) return e.imm(.andi, d, a, (@as(i64, 1) << @intCast(n)) - 1);
            if (n == 16 and e.conf.zbb) return e.three(.zext_h, d, a, 0);
            if (n == 32 and e.conf.zba) return e.three(.add_uw, d, a, 0);
            const rest = @as(i64, e.f.ptr.bits()) - n;
            try e.imm(.slli, d, a, rest);
            try e.imm(.srli, d, d, rest);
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
                if (i.op != .cas) return e.out(.{ .op = if (i.op == .swap) (if (x) .amoswap_d else .amoswap_w) else if (x) .amoadd_d else .amoadd_w, .d = d, .a = a, .b = c, .aq = o, .rl = o });
                const b = try e.reg(i.b);
                try e.out(.{ .op = if (x) .lr_d else .lr_w, .d = d, .a = a, .aq = o, .rl = o });
                try e.out(.{ .op = .bne, .a = d, .b = c, .imm = 3 });
                try e.out(.{ .op = if (x) .sc_d else .sc_w, .d = t2, .b = b, .a = a, .rl = o });
                return e.out(.{ .op = .bne, .a = t2, .imm = -3 });
            }
            // The word around it, and how far up it sits there; shifts look at 5 bits only.
            // The loop has few enough instructions, all of the base set, to be sure to end.
            try e.imm(.andi, t0, a, -4);
            try e.imm(.slli, t1, a, 3);
            if (e.f.big) try e.imm(.xori, t1, t1, if (i.ty == .i8) 24 else 16);
            try e.out(.{ .op = .lr_w, .d = d, .a = t0, .aq = o, .rl = o });
            var back: i64 = 1;
            var new = c;
            if (i.op == .cas) {
                new = try e.reg(i.b);
                try e.three(.srlw, t2, d, t1);
                try e.three(.xor, t2, t2, c);
                back += 3 + try e.narrow(i.ty);
                // Past the store and its loop.
                const rest: i64 = 6 + @as(i64, if (i.ty == .i8) 1 else 2) + 1;
                try e.out(.{ .op = .bne, .a = t2, .imm = rest });
            }
            // The bits of the word that change.
            if (i.op == .fetchadd) {
                try e.three(.sllw, t2, new, t1);
                try e.three(.addw, t2, t2, d);
                try e.three(.xor, t2, t2, d);
                try e.three(.srlw, t2, t2, t1);
                back += 4;
            } else {
                try e.three(.srlw, t2, d, t1);
                try e.three(.xor, t2, t2, new);
                back += 2;
            }
            back += try e.narrow(i.ty);
            try e.three(.sllw, t2, t2, t1);
            try e.three(.xor, t2, t2, d);
            try e.out(.{ .op = .sc_w, .d = t2, .b = t2, .a = t0, .rl = o });
            try e.out(.{ .op = .bne, .a = t2, .imm = -(back + 3) });
            try e.three(.srlw, d, d, t1);
        }
        /// The narrow value in t2, zeros above. How many instructions.
        fn narrow(e: *Self, ty: Ty) !i64 {
            if (ty == .i8) {
                try e.imm(.andi, t2, t2, 0xff);
                return 1;
            }
            const rest = @as(i64, e.f.ptr.bits()) - 16;
            try e.imm(.slli, t2, t2, rest);
            try e.imm(.srli, t2, t2, rest);
            return 2;
        }

        fn inst(e: *Self, v: V) !void {
            const f = e.f;
            const i = &f.insts[v];
            const d = e.r.reg[v];
            const ty = i.ty;
            const rv32 = e.conf.rv32;
            // Half of a register.
            const w = ty == .i32 and !rv32;
            const dbl = ty == .f64;
            switch (i.op) {
                .nop, .phi, .param, .callres, .slot, .br, .brcc, .invoke, .unreach => {},
                .iconst => {
                    if (d == ra.no_reg) return;
                    if (!ty.isSse()) return e.movImm(d, i.imm);
                    const it = Ty.int(ty.size());
                    const x = ir.signExtend(i.imm, it.bits());
                    if (dbl and rv32) {
                        if (x == 0) return e.three(.fcvt_d_w, d, 0, 0);
                        if (halfOf(x)) |y| {
                            try e.movImm(t1, y);
                            try e.three(.fmv_w_x, d, t1, 0);
                            return e.three(.fcvt_d_s, d, d, 0);
                        }
                        for ([_]i64{ x, x >> 32 }, 0..) |half, k| {
                            const low32 = ir.signExtend(half, 32);
                            if (low32 != 0) try e.movImm(t1, low32);
                            try e.access(.sw, if (low32 == 0) as.zero else t1, sp, e.scratch + 4 * @as(i64, @intCast(if (e.f.big) 1 - k else k)));
                        }
                        return e.access(.fld, d, sp, e.scratch);
                    }
                    if (x != 0) try e.movImm(t1, x);
                    try e.copy(ty, d, if (x == 0) as.zero else t1);
                },
                .sym => try e.out(.{ .op = .sym, .d = d, .aux = i.aux, .imm = i.imm }),
                .add => {
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.addImm(if (w) .addiw else .addi, d, a, i.imm);
                    try e.three(if (w) .addw else .add, d, a, try e.reg(i.b));
                },
                .sub, .neg => {
                    const a = if (i.op == .neg) as.zero else try e.orZero(v, 0);
                    try e.three(if (w) .subw else .sub, d, a, try e.reg(if (i.op == .neg) i.a else i.b));
                },
                .@"and", .@"or", .xor => {
                    const a = try e.reg(i.a);
                    if (i.b != none) {
                        const not = i.scale == 1;
                        return e.three(switch (i.op) {
                            .@"and" => if (not) .andn else .@"and",
                            .@"or" => if (not) .orn else .@"or",
                            else => if (not) .xnor else .xor,
                        }, d, a, try e.reg(i.b));
                    }
                    if (as.fits12(i.imm)) return e.imm(switch (i.op) {
                        .@"and" => .andi,
                        .@"or" => .ori,
                        else => .xori,
                    }, d, a, i.imm);
                    if (i.op == .@"and") {
                        if (ones(i.imm)) |n| return e.low(d, a, n);
                        return e.imm(.bclri, d, a, single(~i.imm, ty) orelse return error.Unsupported);
                    }
                    try e.imm(if (i.op == .@"or") .bseti else .binvi, d, a, single(i.imm, ty) orelse return error.Unsupported);
                },
                .not => try e.imm(.xori, d, try e.reg(i.a), -1),
                .mul => try e.three(if (w) .mulw else .mul, d, try e.reg(i.a), try e.reg(i.b)),
                .extr => try e.imm(if (w) .roriw else .rori, d, try e.reg(i.a), i.imm),
                .shl, .shr, .sar => {
                    const a = try e.reg(i.a);
                    // `sel.prepare` has made narrow right shifts 32 bits wide.
                    if (i.b == none) {
                        const n = i.imm & @as(i64, if (ty == .i64) 63 else 31);
                        return e.imm(switch (i.op) {
                            .shl => if (w) .slliw else .slli,
                            .shr => if (w) .srliw else .srli,
                            else => if (w) .sraiw else .srai,
                        }, d, a, n);
                    }
                    const l = ty != .i64;
                    try e.three(switch (i.op) {
                        .shl => if (l) .sllw else .sll,
                        .shr => if (l) .srlw else .srl,
                        else => if (l) .sraw else .sra,
                    }, d, a, try e.reg(i.b));
                },
                .mulhu, .mulhs => {
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    if (ty == f.ptr) return e.three(if (i.op == .mulhu) .mulhu else .mulh, d, a, b);
                    if (!w) return error.Unsupported;
                    if (i.op == .mulhs) {
                        try e.three(.mul, d, a, b);
                    } else {
                        // Both factors in the upper halves: the product's upper word is it.
                        try e.imm(.slli, t1, a, 32);
                        try e.imm(.slli, t2, b, 32);
                        try e.three(.mulhu, d, t1, t2);
                    }
                    try e.imm(.srai, d, d, 32);
                },
                .udiv, .sdiv, .urem, .srem => try e.three(switch (i.op) {
                    .udiv => if (w) .divuw else .divu,
                    .sdiv => if (w) .divw else .div,
                    .urem => if (w) .remuw else .remu,
                    else => if (w) .remw else .rem,
                }, d, try e.reg(i.a), try e.reg(i.b)),
                .bswap => {
                    try e.three(.rev8, d, try e.reg(i.a), 0);
                    if (w) try e.imm(.srai, d, d, 32) else if (ty != f.ptr) return error.Unsupported;
                },
                .clz, .ctz, .popcnt => {
                    if (ty != .i32 and ty != .i64) return error.Unsupported;
                    try e.three(switch (i.op) {
                        .clz => if (w) .clzw else .clz,
                        .ctz => if (w) .ctzw else .ctz,
                        else => if (w) .cpopw else .cpop,
                    }, d, try e.reg(i.a), 0);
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
                    const min = i.op == .fmin;
                    if (ty.isInt()) return e.three(if (i.cc == .slt) (if (min) .min else .max) else if (min) .minu else .maxu, d, a, b);
                    // The second operand when either is not a number, as the IR says; the
                    // processor's own fmin gives the other one.
                    try e.three(if (dbl) .flt_d else .flt_s, t1, if (min) a else b, if (min) b else a);
                    const mv: as.Op = if (dbl) .fsgnj_d else .fsgnj_s;
                    if (d == b) {
                        try e.out(.{ .op = .beq, .a = t1, .imm = 2, .d = d });
                        return e.out(.{ .op = mv, .d = d, .a = a, .b = a });
                    }
                    if (d != a) try e.out(.{ .op = mv, .d = d, .a = a, .b = a });
                    try e.out(.{ .op = .bne, .a = t1, .imm = 2, .d = d });
                    try e.out(.{ .op = mv, .d = d, .a = b, .b = b });
                },
                .fma => try e.out(.{ .op = if (dbl) .fmadd_d else .fmadd_s, .d = d, .a = try e.reg(i.a), .b = try e.reg(i.b), .c = try e.reg(i.c) }),
                .fneg, .fabs => {
                    const a = try e.reg(i.a);
                    try e.three(if (i.op == .fneg) (if (dbl) .fsgnjn_d else .fsgnjn_s) else if (dbl) .fsgnjx_d else .fsgnjx_s, d, a, a);
                },
                .fsqrt => try e.three(if (dbl) .fsqrt_d else .fsqrt_s, d, try e.reg(i.a), 0),
                .fround => {
                    const rm: as.Rm = switch (i.imm) {
                        1 => .rdn,
                        2 => .rup,
                        3 => .rtz,
                        else => return error.Unsupported,
                    };
                    // From 2^52 (2^23) on there is nothing behind the point; not a number stays.
                    try e.copy(ty, d, try e.reg(i.a));
                    try e.three(if (dbl) .fsgnjx_d else .fsgnjx_s, v0, d, d);
                    if (dbl and rv32) {
                        // No integer has the room. Next to 2^52 there are no fractions: adding it
                        // rounds, and taking it away again leaves the rest.
                        try e.movImm(t1, 0x5980_0000);
                        try e.three(.fmv_w_x, v1, t1, 0);
                        try e.three(.fcvt_d_s, v1, v1, 0);
                        try e.three(.flt_d, t1, v0, v1);
                        try e.out(.{ .op = .beq, .a = t1, .imm = 5, .d = d, .from = ty });
                        try e.three(.fsgnj_d, v1, v1, d);
                        try e.out(.{ .op = .fadd_d, .d = v0, .a = d, .b = v1, .rm = rm });
                        try e.three(.fsub_d, v0, v0, v1);
                        return e.three(.fsgnj_d, d, v0, d);
                    }
                    try e.movImm(t1, if (dbl) 0x4330_0000_0000_0000 else 0x4b00_0000);
                    try e.copy(ty, v1, t1);
                    try e.three(if (dbl) .flt_d else .flt_s, t1, v0, v1);
                    try e.out(.{ .op = .beq, .a = t1, .imm = 4, .d = d, .from = ty });
                    try e.out(.{ .op = if (dbl) .fcvt_l_d else .fcvt_w_s, .d = t1, .a = d, .rm = rm });
                    try e.out(.{ .op = if (dbl) .fcvt_d_l else .fcvt_s_w, .d = v0, .a = t1 });
                    // -0.5 becomes -0.
                    try e.three(if (dbl) .fsgnj_d else .fsgnj_s, d, v0, d);
                },
                .setcc => {
                    if (i.from == .void) return e.compared(i.cc, d, try e.reg(i.a), if (i.b == none) null else try e.reg(i.b), i.imm);
                    const a = try e.reg(i.a);
                    const b = try e.reg(i.b);
                    const x = i.from == .f64;
                    switch (i.cc) {
                        .eq, .ne => {
                            try e.three(if (x) .feq_d else .feq_s, d, a, b);
                            if (i.cc == .ne) try e.imm(.xori, d, d, 1);
                        },
                        .ult => try e.three(if (x) .flt_d else .flt_s, d, a, b),
                        .ule => try e.three(if (x) .fle_d else .fle_s, d, a, b),
                        .ugt => try e.three(if (x) .flt_d else .flt_s, d, b, a),
                        .uge => try e.three(if (x) .fle_d else .fle_s, d, b, a),
                        else => return error.Unsupported,
                    }
                },
                .selcc => {
                    const a = try e.reg(i.a);
                    var skip: as.Op = if (i.cc == .ne) .bne else .beq;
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
                    try e.choose(v, 2, d);
                },
                .copy => try e.copy(ty, d, try e.reg(i.a)),
                .trunc => {
                    const a = try e.reg(i.a);
                    if (w and f.typeOf(i.a) == .i64) return e.imm(.addiw, d, a, 0);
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
                    if (i.from == .i32) return if (f.typeOf(i.a) == .i32) e.copy(.i64, d, a) else e.imm(.addiw, d, a, 0);
                    if (e.conf.zbb) return e.three(if (i.from == .i8) .sext_b else .sext_h, d, a, 0);
                    const n = @as(i64, f.ptr.bits()) - i.from.bits();
                    try e.imm(.slli, d, a, n);
                    try e.imm(.srai, d, d, n);
                },
                .bitcast => {
                    if (ty.size() < 4 and ty.isSse() != i.from.isSse()) return error.Unsupported;
                    if (ty.size() != i.from.size()) return error.Unsupported;
                    const a = try e.reg(i.a);
                    try e.copy(if (ty.isInt() and i.from.isInt()) .i64 else ty, d, a);
                },
                .sitofp => {
                    const x = i.from == .i64;
                    if (!x and i.from != .i32) return error.Unsupported;
                    try e.three(if (dbl) (if (x) .fcvt_d_l else .fcvt_d_w) else if (x) .fcvt_s_l else .fcvt_s_w, d, try e.reg(i.a), 0);
                },
                .fptosi => {
                    const x = i.from == .f64;
                    const l = ty == .i64;
                    try e.out(.{ .op = if (x) (if (l) .fcvt_l_d else .fcvt_w_d) else if (l) .fcvt_l_s else .fcvt_w_s, .d = d, .a = try e.reg(i.a), .rm = .rtz });
                },
                .fpext, .fptrunc => {
                    if (i.from == ty) return e.copy(ty, d, try e.reg(i.a));
                    try e.three(if (dbl) .fcvt_d_s else .fcvt_s_d, d, try e.reg(i.a), 0);
                },
                .load => {
                    const from = if (i.from == .void) ty else i.from;
                    // An i32 stays sign-extended; the zeros of a wider result are asked for.
                    const signed = if (i.from == .void) from == .i32 else i.flags.nsw or (from == .i32 and w);
                    if (i.flags.ordered) try e.out(.{ .op = .fence, .imm = 0x33 });
                    try e.memory(try loadOp(from, signed), d, i);
                    if (i.flags.ordered) try e.out(.{ .op = .fence, .imm = 0x23 });
                },
                .store => {
                    const x = try e.orZero(v, 2);
                    if (i.flags.ordered) try e.out(.{ .op = .fence, .imm = 0x31 });
                    try e.memory(try storeOp(ty), x, i);
                },
                .lea => {
                    const s = &f.insts[i.a];
                    if (s.op == .slot) {
                        if (i.b != none) return error.Unsupported;
                        return e.addImm(.addi, d, sp, e.slotMem(s.aux, s.imm + i.imm).disp);
                    }
                    const a = try e.reg(i.a);
                    if (i.b == none) return e.addImm(if (w) .addiw else .addi, d, a, i.imm);
                    const b = try e.reg(i.b);
                    if (i.from == .i32) {
                        try e.three(switch (i.scale) {
                            0 => .add_uw,
                            1 => .sh1add_uw,
                            2 => .sh2add_uw,
                            3 => .sh3add_uw,
                            else => return error.Unsupported,
                        }, d, b, a);
                    } else if (i.scale == 0) {
                        try e.three(.add, d, a, b);
                    } else if (e.conf.zba and i.scale <= 3) {
                        try e.three(switch (i.scale) {
                            1 => .sh1add,
                            2 => .sh2add,
                            else => .sh3add,
                        }, d, b, a);
                    } else {
                        try e.imm(.slli, t1, b, i.scale);
                        try e.three(.add, d, a, t1);
                    }
                    if (w) return e.imm(.addiw, d, d, i.imm);
                    try e.addImm(.addi, d, d, i.imm);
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
                    if (i.a != none) try e.out(.{ .op = .jalr, .d = lr, .a = lr }) else try e.out(.{ .op = .call, .aux = i.aux });
                    // Only assembly does that. It has to leave the stack pointer as it was.
                    if (e.record and c.gp_clobber & (1 << fp) != 0) {
                        if (e.realign != 0) return error.Unsupported;
                        try e.addImm(.addi, fp, sp, e.size + e.top);
                    }
                    if (e.place(v)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.ret[0]) }, full(f, ty));
                    var other = i.next;
                    while (other != none and f.insts[other].op == .callres) : (other = f.insts[other].next) {
                        if (e.place(other)) |p| try e.push(p, .{ .reg = ra.regOf(Target, c.place(1 + @as(usize, @intCast(f.insts[other].imm)))) }, full(f, f.insts[other].ty));
                    }
                    try e.flush();
                },
                .swap, .fetchadd, .cas => try e.exclusive(v),
                .fence => if (i.imm != 0) try e.out(.{ .op = .fence, .imm = 0x33 }),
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
                        if (loc.kind == .stack) {
                            // Of a tail call: where this function's own arguments came.
                            if (e.conf.varargs) return error.Unsupported;
                            try e.move(.{ .mem = .{ .base = fp, .disp = @intCast(loc.n) } }, ar[k], f.typeOf(ar[k]));
                        } else try e.move(.{ .reg = ra.regOf(Target, ar[k + 1]) }, ar[k], f.typeOf(ar[k]));
                    }
                    try e.flush();
                    // The target came in the return address, which gets its old value back now.
                    // Nothing in `leave` is so far away that it needs t2.
                    if (i.imm == 2) try e.copy(.i64, t2, lr);
                    try e.leave(switch (i.imm) {
                        0 => .{ .op = .jalr, .a = lr },
                        1 => .{ .op = .tail, .aux = i.info },
                        else => .{ .op = .jalr, .a = t2 },
                    });
                },
                .trap => try e.out(.{ .op = .unimp }),
                else => return error.Unsupported,
            }
        }
        /// Operand `k` of the choice `v` is in `d` already.
        fn isAt(e: *Self, v: V, k: u32, d: u8) bool {
            return !Target.isDirect(e.f, v, k) and e.r.reg[e.f.operand(v, k).?.*] == d;
        }
        /// d <- operand `k` of the choice `v`, in one instruction.
        fn choose(e: *Self, v: V, k: u32, d: u8) !void {
            const x = e.f.operand(v, k).?.*;
            if (Target.isDirect(e.f, v, k)) {
                if (e.f.insts[x].op == .slot) return error.Unsupported;
                return e.imm(.addi, d, 0, e.f.insts[x].imm);
            }
            const s = try e.reg(x);
            if (s == d) return e.imm(.addi, 0, 0, 0);
            try e.copy(full(e.f, e.f.insts[v].ty), d, s);
        }
    };
}

/// A constant takes the way over `scratch`.
fn viaMemory(f: *const Func, r: *const ra.Result) bool {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .iconst and i.ty == .f64 and i.imm != 0 and r.reg[v] != ra.no_reg and halfOf(i.imm) == null) return true;
        }
    }
    return false;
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
    var record = conf.frame or conf.varargs or lay.has_call or lay.need > conf.stack_align or (conf.probe and lay.size >= page);
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) {
            const i = &f.insts[v];
            if (i.op == .frame or (i.op == .param and @as(ir.Loc, @bitCast(i.aux)).kind == .stack)) record = true;
            if (i.op == .frame and i.imm == 2 and !conf.varargs) return error.Unsupported;
            if (i.op == .ret and i.imm != 0) {
                if (i.imm == 2) record = true;
                const ar = f.rets(v);
                var k: usize = 0;
                while (k < ar.len) : (k += 2) if (@as(ir.Loc, @bitCast(ar[k + 1])).kind == .stack) {
                    record = true;
                };
            }
            if (conf.naked and (i.op == .frame or i.op == .param or i.op == .ret)) return error.Unsupported;
        }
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
    var room: i64 = lay.size;
    var scratch: i64 = 0;
    if (conf.rv32 and conf.d and viaMemory(f, r)) {
        scratch = std.mem.alignForward(i64, room, 8);
        room = scratch + 8;
    }
    if (conf.naked and room != 0) return error.Unsupported;
    var size: i64 = std.mem.alignForward(i64, room, @max(conf.stack_align, lay.need));
    if (size >= 1 << 30) return error.Unsupported;
    const realign = lay.need > conf.stack_align;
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
        .scratch = scratch,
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
            if (s0 != next) try e.out(.{ .op = .jal, .aux = s0 });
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
            if (s1 != next) try e.out(.{ .op = .jal, .aux = s1 });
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

/// A sink that makes machine code: long branches where short ones do not reach, and 16-bit
/// instructions where there are such. Symbols are left to the caller: `sym` takes `sym_size`
/// bytes, a call `call_size`, and `refs` says where they are.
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
    short: bool,
    sym_size: u16 = 8,
    call_size: u16 = 8,
    /// By symbol instead, for as many as there are; a tail call is a call. A call may be of any even size, none too.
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
    fn isJump(m: *const M) bool {
        return m.op == .jal or as.isBranch(m.op);
    }
    pub fn finish(p: *Code) Error!void {
        const list = p.m[0..p.n];
        if (p.at.len <= list.len or p.size.len < list.len) return error.NoSpace;
        for (list, p.size[0..p.n]) |*m, *size| {
            if (m.op == .sym or m.op == .call or m.op == .tail) {
                const each = if (m.op == .sym) p.each_sym else p.each_call;
                size.* = if (m.op == .sym) p.sym_size else p.call_size;
                if (m.aux < each.len) size.* = each[m.aux];
            } else if (isJump(m)) {
                var near = m.*;
                near.imm = 0;
                size.* = if (p.short and as.compressJump(near) != null) 2 else 4;
            } else size.* = if (p.short and as.compress(m.*) != null) 2 else 4;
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
            for (list, 0..) |*m, k| if (isJump(m)) {
                var x = m.*;
                x.imm = try p.far(k);
                const size: u16 = if (p.size[k] == 2 and as.compressJump(x) != null)
                    2
                else if (m.op == .jal or (x.imm >= -4096 and x.imm < 4096))
                    4
                else
                    8;
                if (size > p.size[k]) {
                    p.size[k] = size;
                    again = true;
                }
            };
        }
        if (p.at[p.n] > p.bytes.len) return error.NoSpace;
        p.len = 0;
        for (list, 0..) |*m, k| {
            const size = p.size[k];
            if (m.op == .sym or m.op == .call or m.op == .tail) {
                if (p.nr == p.refs.len) return error.NoSpace;
                p.refs[p.nr] = .{ .at = p.at[k], .size = size, .m = m.* };
                p.nr += 1;
                // Nothing may run into a symbol that nobody filled in.
                @memset(p.bytes[p.len..][0..size], 0);
                p.len += size;
                continue;
            }
            var x = m.*;
            if (!isJump(m)) {
                if (size == 2) p.half(as.compress(x) orelse return error.Unsupported) else p.word(try as.encode(x));
                continue;
            }
            x.imm = try p.far(k);
            switch (size) {
                2 => p.half(as.compressJump(x) orelse return error.Unsupported),
                4 => p.word(try as.encode(x)),
                else => {
                    var over = x;
                    over.op = as.invert(x.op);
                    over.imm = 8;
                    p.word(try as.encode(over));
                    p.word(try as.encode(.{ .op = .jal, .imm = x.imm - 4 }));
                },
            }
        }
    }
    fn half(p: *Code, x: u16) void {
        std.mem.writeInt(u16, p.bytes[p.len..][0..2], x, .little);
        p.len += 2;
    }
    fn word(p: *Code, x: u32) void {
        std.mem.writeInt(u32, p.bytes[p.len..][0..4], x, .little);
        p.len += 4;
    }
};

test "branches reach" {
    // A loop of `n` instructions around a branch out of it, short and long.
    var m: [3000]M = undefined;
    var at: [3001]u32 = undefined;
    var size: [3000]u16 = undefined;
    var bytes: [12000]u8 = undefined;
    var refs: [4]Code.Ref = undefined;
    for ([_]u32{ 1, 60, 62, 1000, 1030, 2900 }) |n| for ([_]bool{ false, true }) |short| {
        var labels = @as([3]u32, @splat(none));
        var p: Code = .{ .m = &m, .at = &at, .size = &size, .labels = &labels, .bytes = &bytes, .refs = &refs, .short = short };
        try p.label(0);
        try p.inst(.{ .op = .beq, .a = 10, .aux = 2 });
        for (0..n) |_| try p.inst(.{ .op = .add, .d = 10, .a = 11, .b = 12 });
        try p.label(1);
        try p.inst(.{ .op = .jal, .aux = 0 });
        try p.label(2);
        try p.inst(.{ .op = .jalr, .a = 1 });
        try p.finish();
        const over = 4 * n + p.size[n + 1] + p.size[0];
        try std.testing.expectEqual(p.at[n + 2], over);
        try std.testing.expectEqual(p.len, over + @as(u32, if (short) 2 else 4));
        try std.testing.expectEqual(@as(u16, if (over >= 4096) 8 else if (short and over < 256) 2 else 4), p.size[0]);
    };
}
