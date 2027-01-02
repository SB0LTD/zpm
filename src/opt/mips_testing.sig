//! The random functions of testing.sig on simulated MIPS processors: 32 and 64 bits, both byte
//! orders, releases 1, 2 and 6, with the instructions behind the jumps where `Code` has put them.

const std = @import("std");
const opt = @import("opt.sig");
const t = @import("testing.sig");
const t32 = @import("testing32.sig");
const ir = opt.ir;
const mips = opt.mips;
const as = mips.as;
const Ty = ir.Ty;
const B = ir.B;
const none = ir.none;
const Failure = t.Failure;

/// $1-$15, $24, $25 and $31.
const gp_clobber: u32 = 0x8300_fffe;
/// Of o32: $f0-$f19.
const sse_clobber32: u32 = 0x000f_ffff;
/// Of n64: $f0-$f23.
const sse_clobber64: u32 = 0x00ff_ffff;

/// Where testing.sig puts parameters and arguments, as registers of this machine.
fn argument(loc: u32, wide: bool) u32 {
    const l: ir.Loc = @bitCast(loc);
    if (!wide) return switch (l.kind) {
        .stack => loc,
        .sse => ir.Loc.sse(12 + 2 * @as(u32, l.n)),
        .gp => ir.Loc.gp(4 + @as(u32, l.n)),
    };
    return switch (l.kind) {
        .stack => loc,
        .sse => ir.Loc.sse(12 + @as(u32, l.n)),
        .gp => ir.Loc.gp(switch (l.n) {
            7 => 4,
            6 => 5,
            2 => 6,
            1 => 7,
            8 => 8,
            else => 9,
        }),
    };
}
/// The two results.
fn result(loc: u32) u32 {
    const l: ir.Loc = @bitCast(loc);
    return if (loc == none) none else ir.Loc.gp(if (l.n == 0) 2 else 3);
}
fn conventions(f: *ir.Func, wide: bool) void {
    for (f.rpo[0..f.nr]) |b| {
        var v = f.blocks[b].first;
        while (v != none) : (v = f.insts[v].next) switch (f.insts[v].op) {
            .param => f.insts[v].aux = argument(f.insts[v].aux, wide),
            .call => {
                const c = f.call(v);
                c.gp_clobber = gp_clobber;
                c.sse_clobber = if (wide) sse_clobber64 else sse_clobber32;
                for (&c.ret) |*x| x.* = result(x.*);
                const ar = f.args(v);
                var k: usize = 1;
                while (k < ar.len) : (k += 2) ar[k] = argument(ar[k], wide);
            },
            .ret => {
                const ar = f.rets(v);
                var k: usize = 1;
                while (k < ar.len) : (k += 2) ar[k] = result(ar[k]);
            },
            else => {},
        };
    }
}

/// The base standard: numbers of 64 bits in pairs that begin with an even register, and room for
/// four registers at the bottom of the stack.
fn halvesOf(comptime big: bool) ir.Halves {
    const L = struct {
        fn pair(n: u32) [2]u32 {
            return if (big) .{ ir.Loc.gp(n + 1), ir.Loc.gp(n) } else .{ ir.Loc.gp(n), ir.Loc.gp(n + 1) };
        }
        fn helper(s: t32.Sym, args: [6]u32, stack: u32) ir.Halves.Helper {
            return .{ .sym = @backingInt(s), .args = args, .ret = pair(2), .stack = stack };
        }
        const two = pair(4) ++ pair(6) ++ [2]u32{ none, none };
        const value = [1]u32{ir.Loc.gp(4)} ++ pair(6) ++ [3]u32{ ir.Loc.stack(16), none, none };
    };
    return .{
        .pack = true,
        .gp_clobber = gp_clobber,
        .sse_clobber = sse_clobber32,
        .udiv = L.helper(.udiv, L.two, 16),
        .sdiv = L.helper(.sdiv, L.two, 16),
        .urem = L.helper(.urem, L.two, 16),
        .srem = L.helper(.srem, L.two, 16),
        .from_f32 = L.helper(.from_f32, .{ ir.Loc.sse(12), none, none, none, none, none }, 16),
        .from_f64 = L.helper(.from_f64, .{ ir.Loc.sse(12), none, none, none, none, none }, 16),
        .load = L.helper(.load, .{ ir.Loc.gp(4), ir.Loc.gp(5), none, none, none, none }, 16),
        .store = L.helper(.store, L.value, 24),
        .swap = L.helper(.swap, L.value, 24),
        .fetchadd = L.helper(.fetchadd, L.value, 24),
        .cas = L.helper(.cas, .{ ir.Loc.gp(4), ir.Loc.gp(5) } ++ L.pair(6) ++ [2]u32{ ir.Loc.stack(16), ir.Loc.stack(20) }, 24),
    };
}
const halves = [2]ir.Halves{ halvesOf(false), halvesOf(true) };

const Cpu = struct {
    conf: mips.Config,
    /// Registers of 32 bits hold their values sign-extended: comparisons come out the same.
    r: [32]u64 = undefined,
    /// Of o32 the odd ones are the upper halves of the even ones: `f[2n]` has both.
    f: [32]u64 = undefined,
    /// The condition of the last comparison of floats.
    fcc: bool = false,
    hi: u64 = 0xbad0_0001,
    lo: u64 = 0xbad0_0002,
    m: t.Mem = .{},
    /// What `ll` watches, while nothing has disturbed it.
    mine: ?i64 = null,
    tries: u32 = 0,
    /// What $gp is set to.
    globals: u64 = 0x1234_5678,

    const bad: u64 = 0xbad0_bad0_bad0_bad0;

    fn set(c: *Cpu, d: u8, v: u64) Failure!void {
        if (d == 26 or d == 27 or d > 31) return error.BadRegister;
        if (d == 29 and v % c.conf.stack_align != 0) return error.BadStack;
        if (d != 0) c.r[d] = c.fit(v);
    }
    fn fit(c: *const Cpu, v: u64) u64 {
        return if (c.conf.wide) v else long(v);
    }
    /// The number of 32 bits in `v`, sign-extended.
    fn long(v: u64) u64 {
        return @bitCast(ir.signExtend(@bitCast(v), 32));
    }
    /// An operand of an operation of 32 bits: must be one.
    fn word(c: *const Cpu, g: u8) Failure!u64 {
        if (g > 31 or long(c.r[g]) != c.r[g]) return error.BadRegister;
        return c.r[g] & 0xffff_ffff;
    }
    fn calc(c: *Cpu, op: ir.Op, d: u8, x: u64, y: u64) Failure!void {
        try c.set(d, long(try t.laneOp(op, .i32, x, y & 0xffff_ffff, 0)));
    }
    fn calc64(c: *Cpu, op: ir.Op, d: u8, x: u64, y: u64) Failure!void {
        try c.set(d, try t.laneOp(op, .i64, x, y, 0));
    }
    /// The bits of the float in `g`.
    fn float(c: *const Cpu, g: u8, ty: Ty) Failure!u64 {
        if (g < 32 or (c.conf.even and g & 1 != 0)) return error.BadRegister;
        const x = c.f[g - 32];
        return if (ty == .f64) x else x & 0xffff_ffff;
    }
    fn setFloat(c: *Cpu, g: u8, ty: Ty, v: u64) Failure!void {
        if (g < 32 or (c.conf.even and g & 1 != 0)) return error.BadRegister;
        // Nobody may count on what is above an f32.
        c.f[g - 32] = if (ty == .f64) v else (v & 0xffff_ffff) | 0xbad0_bad0_0000_0000;
    }
    fn setUpper(c: *Cpu, g: u8, v: u64) void {
        c.f[g] = (c.f[g] & 0xffff_ffff) | (v << 32);
    }
    fn sticky(c: *Cpu, a: i64, size: u32) void {
        if (c.mine) |x| if (a < x + 8 and a + size > x) {
            c.mine = null;
        };
    }

    /// Every instruction that is no jump.
    fn run(c: *Cpu, i: *const as.M) (Failure || ir.Error)!void {
        const six = c.conf.release >= 6;
        const x = as.info(i.op);
        if ((x.wide and !c.conf.wide) or x.first > c.conf.release or x.last < c.conf.release) return error.Unsupported;
        const a = if (i.a < 32) c.r[i.a] else 0;
        const b = if (i.b < 32) c.r[i.b] else 0;
        const imm: u64 = @bitCast(i.imm);
        const sa: i64 = @bitCast(a);
        switch (i.op) {
            .nop, .sync => {},
            .addiu => try c.calc(.add, i.d, try c.word(i.a), imm),
            .addu => try c.calc(.add, i.d, try c.word(i.a), try c.word(i.b)),
            .subu => try c.calc(.sub, i.d, try c.word(i.a), try c.word(i.b)),
            .daddiu => try c.set(i.d, a +% imm),
            .daddu => try c.set(i.d, a +% b),
            .dsubu => try c.set(i.d, a -% b),
            .@"and" => try c.set(i.d, a & b),
            .@"or" => try c.set(i.d, a | b),
            .xor => try c.set(i.d, a ^ b),
            .nor => try c.set(i.d, ~(a | b)),
            .andi => try c.set(i.d, a & imm),
            .ori => try c.set(i.d, a | imm),
            .xori => try c.set(i.d, a ^ imm),
            .lui => try c.set(i.d, long(imm << 16)),
            .slt => try c.set(i.d, @intFromBool(sa < @as(i64, @bitCast(b)))),
            .sltu => try c.set(i.d, @intFromBool(a < b)),
            .slti => try c.set(i.d, @intFromBool(sa < i.imm)),
            .sltiu => try c.set(i.d, @intFromBool(a < imm)),
            // This one takes any number.
            .sll => try c.calc(.shl, i.d, a & 0xffff_ffff, imm),
            .srl => try c.calc(.shr, i.d, try c.word(i.a), imm),
            .sra => try c.calc(.sar, i.d, try c.word(i.a), imm),
            .sllv => try c.calc(.shl, i.d, a & 0xffff_ffff, b & 31),
            .srlv => try c.calc(.shr, i.d, try c.word(i.a), b & 31),
            .srav => try c.calc(.sar, i.d, try c.word(i.a), b & 31),
            .rotr => try c.set(i.d, long(std.math.rotr(u32, @as(u32, @truncate(try c.word(i.a))), @as(u5, @intCast(i.imm))))),
            .drotr => try c.set(i.d, std.math.rotr(u64, a, @as(u6, @intCast(i.imm)))),
            .dsll => try c.calc64(.shl, i.d, a, imm),
            .dsrl => try c.calc64(.shr, i.d, a, imm),
            .dsra => try c.calc64(.sar, i.d, a, imm),
            .dsllv => try c.calc64(.shl, i.d, a, b & 63),
            .dsrlv => try c.calc64(.shr, i.d, a, b & 63),
            .dsrav => try c.calc64(.sar, i.d, a, b & 63),
            .mult, .multu => {
                const p = try c.word(i.a);
                const q = try c.word(i.b);
                c.lo = long(try t.laneOp(.mul, .i32, p, q, 0));
                c.hi = long(try t.laneOp(if (i.op == .mult) .mulhs else .mulhu, .i32, p, q, 0));
            },
            .dmult, .dmultu => {
                c.lo = a *% b;
                c.hi = try t.laneOp(if (i.op == .dmult) .mulhs else .mulhu, .i64, a, b, 0);
            },
            .div, .divu => {
                const p = try c.word(i.a);
                const q = try c.word(i.b);
                c.lo = long(try t.laneOp(if (i.op == .div) .sdiv else .udiv, .i32, p, q, 0));
                c.hi = long(try t.laneOp(if (i.op == .div) .srem else .urem, .i32, p, q, 0));
            },
            .ddiv, .ddivu => {
                c.lo = try t.laneOp(if (i.op == .ddiv) .sdiv else .udiv, .i64, a, b, 0);
                c.hi = try t.laneOp(if (i.op == .ddiv) .srem else .urem, .i64, a, b, 0);
            },
            .mfhi => try c.set(i.d, c.hi),
            .mflo => try c.set(i.d, c.lo),
            .mul => {
                try c.calc(.mul, i.d, try c.word(i.a), try c.word(i.b));
                c.lo = Cpu.bad;
                c.hi = Cpu.bad;
            },
            .mul6 => try c.calc(.mul, i.d, try c.word(i.a), try c.word(i.b)),
            .muh => try c.calc(.mulhs, i.d, try c.word(i.a), try c.word(i.b)),
            .muhu => try c.calc(.mulhu, i.d, try c.word(i.a), try c.word(i.b)),
            .div6 => try c.calc(.sdiv, i.d, try c.word(i.a), try c.word(i.b)),
            .mod => try c.calc(.srem, i.d, try c.word(i.a), try c.word(i.b)),
            .divu6 => try c.calc(.udiv, i.d, try c.word(i.a), try c.word(i.b)),
            .modu => try c.calc(.urem, i.d, try c.word(i.a), try c.word(i.b)),
            .dmul => try c.set(i.d, a *% b),
            .dmuh => try c.calc64(.mulhs, i.d, a, b),
            .dmuhu => try c.calc64(.mulhu, i.d, a, b),
            .ddiv6 => try c.calc64(.sdiv, i.d, a, b),
            .dmod => try c.calc64(.srem, i.d, a, b),
            .ddivu6 => try c.calc64(.udiv, i.d, a, b),
            .dmodu => try c.calc64(.urem, i.d, a, b),
            .clz, .clz6 => try c.calc(.clz, i.d, try c.word(i.a), 0),
            .dclz, .dclz6 => try c.calc64(.clz, i.d, a, 0),
            .seb => try c.set(i.d, @bitCast(ir.signExtend(@bitCast(try c.word(i.a)), 8))),
            .seh => try c.set(i.d, @bitCast(ir.signExtend(@bitCast(try c.word(i.a)), 16))),
            .wsbh => {
                const w = try c.word(i.a);
                try c.set(i.d, long(((w & 0x00ff_00ff) << 8) | ((w >> 8) & 0x00ff_00ff)));
            },
            .dsbh => try c.set(i.d, ((a & 0x00ff_00ff_00ff_00ff) << 8) | ((a >> 8) & 0x00ff_00ff_00ff_00ff)),
            .dshd => try c.set(i.d, (a << 48) | ((a & 0xffff_0000) << 16) | ((a >> 16) & 0xffff_0000) | (a >> 48)),
            .ext => {
                if (i.imm + i.c > 32) return error.Unsupported;
                try c.set(i.d, @bitCast(ir.zeroExtend(@bitCast(try c.word(i.a) >> @intCast(i.imm)), i.c)));
            },
            .dext => try c.set(i.d, @bitCast(ir.zeroExtend(@bitCast(a >> @intCast(i.imm)), i.c))),
            .movn => if (b != 0) try c.set(i.d, a),
            .movz => if (b == 0) try c.set(i.d, a),
            .movf => if (!c.fcc) try c.set(i.d, a),
            .movt => if (c.fcc) try c.set(i.d, a),
            .seleqz => try c.set(i.d, if (b == 0) a else 0),
            .selnez => try c.set(i.d, if (b != 0) a else 0),
            .lsa => try c.set(i.d, long((try c.word(i.a) << @intCast(i.c)) +% try c.word(i.b))),
            .dlsa => try c.set(i.d, (a << @intCast(i.c)) +% b),
            .lb, .lbu, .lh, .lhu, .lw, .lwu, .ld => {
                const ty: Ty = switch (i.op) {
                    .lb, .lbu => .i8,
                    .lh, .lhu => .i16,
                    .lw, .lwu => .i32,
                    else => .i64,
                };
                const v = (try c.m.load(try c.place(sa +% i.imm, ty), ty))[0];
                try c.set(i.d, switch (i.op) {
                    .lb, .lh, .lw => @bitCast(ir.signExtend(@bitCast(v), ty.bits())),
                    else => v,
                });
            },
            .sb, .sh, .sw, .sd => {
                const ty: Ty = switch (i.op) {
                    .sb => .i8,
                    .sh => .i16,
                    .sw => .i32,
                    else => .i64,
                };
                try c.m.store(try c.place(sa +% i.imm, ty), ty, .{ b, 0, 0, 0 });
                c.sticky(sa +% i.imm, ty.size());
            },
            .lwc1 => try c.setFloat(i.d, .f32, (try c.m.load(try c.place(sa +% i.imm, .i32), .i32))[0]),
            .ldc1 => try c.setFloat(i.d, .f64, (try c.m.load(try c.place(sa +% i.imm, .i64), .i64))[0]),
            .swc1 => try c.m.store(try c.place(sa +% i.imm, .i32), .i32, .{ try c.float(i.b, .f32), 0, 0, 0 }),
            .sdc1 => try c.m.store(try c.place(sa +% i.imm, .i64), .i64, .{ try c.float(i.b, .f64), 0, 0, 0 }),
            .ll, .ll6, .lld, .lld6 => {
                const ty: Ty = if (i.op == .ll or i.op == .ll6) .i32 else .i64;
                const v = (try c.m.load(try c.place(sa +% i.imm, ty), ty))[0];
                try c.set(i.d, if (ty == .i32) long(v) else v);
                c.mine = sa +% i.imm;
            },
            .sc, .sc6, .scd, .scd6 => {
                const ty: Ty = if (i.op == .sc or i.op == .sc6) .i32 else .i64;
                // Now and then somebody was in between.
                c.tries +%= 1;
                const ok = c.mine != null and c.mine.? == sa +% i.imm and c.tries % 7 != 0;
                if (ok) try c.m.store(try c.place(sa +% i.imm, ty), ty, .{ b, 0, 0, 0 });
                try c.set(i.b, @intFromBool(ok));
                c.mine = null;
            },
            .add_s, .sub_s, .mul_s, .div_s, .sqrt_s, .add_d, .sub_d, .mul_d, .div_d, .sqrt_d => {
                const ty: Ty = switch (i.op) {
                    .add_s, .sub_s, .mul_s, .div_s, .sqrt_s => .f32,
                    else => .f64,
                };
                const op: ir.Op = switch (i.op) {
                    .add_s, .add_d => .fadd,
                    .sub_s, .sub_d => .fsub,
                    .mul_s, .mul_d => .fmul,
                    .div_s, .div_d => .fdiv,
                    else => .fsqrt,
                };
                const y = if (op == .fsqrt) 0 else try c.float(i.b, ty);
                try c.setFloat(i.d, ty, try t.laneOp(op, ty, try c.float(i.a, ty), y, 0));
            },
            .mov_s => try c.setFloat(i.d, .f32, try c.float(i.a, .f32)),
            .mov_d => try c.setFloat(i.d, .f64, try c.float(i.a, .f64)),
            .movt_s => if (c.fcc) try c.setFloat(i.d, .f32, try c.float(i.a, .f32)),
            .movt_d => if (c.fcc) try c.setFloat(i.d, .f64, try c.float(i.a, .f64)),
            .movf_s => if (!c.fcc) try c.setFloat(i.d, .f32, try c.float(i.a, .f32)),
            .movf_d => if (!c.fcc) try c.setFloat(i.d, .f64, try c.float(i.a, .f64)),
            .movn_s => if (b != 0) try c.setFloat(i.d, .f32, try c.float(i.a, .f32)),
            .movn_d => if (b != 0) try c.setFloat(i.d, .f64, try c.float(i.a, .f64)),
            .movz_s => if (b == 0) try c.setFloat(i.d, .f32, try c.float(i.a, .f32)),
            .movz_d => if (b == 0) try c.setFloat(i.d, .f64, try c.float(i.a, .f64)),
            .c_eq_s, .c_olt_s, .c_ole_s, .cmp_eq_s, .cmp_lt_s, .cmp_le_s, .c_eq_d, .c_olt_d, .c_ole_d, .cmp_eq_d, .cmp_lt_d, .cmp_le_d => {
                const ty: Ty = switch (i.op) {
                    .c_eq_s, .c_olt_s, .c_ole_s, .cmp_eq_s, .cmp_lt_s, .cmp_le_s => .f32,
                    else => .f64,
                };
                const p = t.toF(ty, try c.float(i.a, ty));
                const q = t.toF(ty, try c.float(i.b, ty));
                const yes = switch (i.op) {
                    .c_eq_s, .c_eq_d, .cmp_eq_s, .cmp_eq_d => p == q,
                    .c_olt_s, .c_olt_d, .cmp_lt_s, .cmp_lt_d => p < q,
                    else => p <= q,
                };
                if (six) {
                    try c.setFloat(i.d, .f64, if (yes) ~@as(u64, 0) else 0);
                } else c.fcc = yes;
            },
            .trunc_w_s, .trunc_w_d, .trunc_l_s, .trunc_l_d => {
                const from: Ty = if (i.op == .trunc_w_s or i.op == .trunc_l_s) .f32 else .f64;
                const l = i.op == .trunc_l_s or i.op == .trunc_l_d;
                // What does not fit is something else here than the interpreter's; the IR leaves
                // it open.
                const v = t.toInt(if (l) .i64 else .i32, t.toF(from, try c.float(i.a, from)), true);
                try c.setFloat(i.d, if (l) .f64 else .f32, v);
            },
            .cvt_s_w, .cvt_d_w => {
                const v = ir.signExtend(@bitCast(try c.float(i.a, .f32)), 32);
                if (i.op == .cvt_s_w) try c.setFloat(i.d, .f32, @as(u32, @bitCast(@as(f32, @floatFromInt(v))))) else try c.setFloat(i.d, .f64, @bitCast(@as(f64, @floatFromInt(v))));
            },
            .cvt_s_l, .cvt_d_l => {
                const v: i64 = @bitCast(try c.float(i.a, .f64));
                if (i.op == .cvt_s_l) try c.setFloat(i.d, .f32, @as(u32, @bitCast(@as(f32, @floatFromInt(v))))) else try c.setFloat(i.d, .f64, @bitCast(@as(f64, @floatFromInt(v))));
            },
            .cvt_d_s => try c.setFloat(i.d, .f64, t.fromF(.f64, t.toF(.f32, try c.float(i.a, .f32)))),
            .cvt_s_d => try c.setFloat(i.d, .f32, t.fromF(.f32, t.toF(.f64, try c.float(i.a, .f64)))),
            .mfc1 => {
                // Release 1: the upper half is a register of its own.
                if (c.conf.even and i.a & 1 != 0) {
                    if (c.conf.release > 1) return error.BadRegister;
                    return c.set(i.d, long(c.f[i.a - 33] >> 32));
                }
                try c.set(i.d, long(try c.float(i.a, .f32)));
            },
            .mtc1 => {
                if (c.conf.even and i.d & 1 != 0) {
                    if (c.conf.release > 1) return error.BadRegister;
                    return c.setUpper(i.d - 33, a);
                }
                try c.setFloat(i.d, .f32, a);
            },
            .mfhc1 => try c.set(i.d, long(try c.float(i.a, .f64) >> 32)),
            .mthc1 => {
                _ = try c.float(i.d, .f64);
                c.setUpper(i.d - 32, a);
            },
            .dmfc1 => try c.set(i.d, try c.float(i.a, .f64)),
            .dmtc1 => try c.setFloat(i.d, .f64, a),
            .sym => {
                if (c.conf.gp != .none and c.r[28] != c.globals) return error.BadRegister;
                try c.set(i.d, @bitCast(t.base + i.imm));
            },
            .@"break" => return error.Trap,
            else => return error.Unsupported,
        }
    }
    /// This processor wants its numbers where they belong.
    fn place(_: *const Cpu, a: i64, ty: Ty) Failure!i64 {
        return if (@mod(a, @as(i64, ty.size())) != 0) error.BadAddress else a;
    }
    /// What is at `loc`, for the function that is called.
    fn at(c: *Cpu, loc: u32, ty: Ty) Failure!u64 {
        const l: ir.Loc = @bitCast(loc);
        return switch (l.kind) {
            .gp => if (ty.size() == 8 and !c.conf.wide) both(c.r[l.n], c.r[l.n + 1], c.m.big) else c.r[l.n],
            .sse => c.float(@intCast(32 + l.n), ty),
            .stack => (try c.m.load(@as(i64, @bitCast(c.r[29])) + l.n, if (ty.isInt() and c.conf.wide) .i64 else if (ty.size() < 4) .i32 else ty))[0],
        };
    }
};
/// Two registers of 32 bits as one number.
fn both(first: u64, second: u64, big: bool) u64 {
    const lo = if (big) second else first;
    const hi = if (big) first else second;
    return (lo & 0xffff_ffff) | (hi << 32);
}
/// The result of a function of the run-time library; null: it is none.
fn library(c: *Cpu, sym: u32) (Failure || ir.Error)!?u64 {
    if (sym < 100 or c.conf.wide) return null;
    const h = &halves[@intFromBool(c.m.big)];
    const list = [_]*const ir.Halves.Helper{ &h.udiv, &h.sdiv, &h.urem, &h.srem, &h.from_f32, &h.from_f64, &h.load, &h.store, &h.swap, &h.fetchadd, &h.cas };
    for (list) |x| if (x.sym == sym) {
        var args: [6]u32 = @splat(0);
        if (x == &h.from_f64) {
            const v = try c.at(x.args[0], .f64);
            args[0] = @truncate(v);
            args[1] = @truncate(v >> 32);
        } else for (x.args, &args) |loc, *o| if (loc != none) {
            o.* = @truncate(try c.at(loc, if (x == &h.from_f32) .f32 else .i32));
        };
        return try t32.library(&c.m, sym, &args) orelse return error.Unsupported;
    };
    return error.Unsupported;
}

/// Runs the instructions of `p`, whose `finish` has not failed. `eight`: the result has 64 bits.
pub fn simulate(p: *const mips.Code, s: *ir.Scratch, conf: mips.Config, locs: []const u32, tys: []const Ty, in: []const u64, eight: bool, budget: u32) (Failure || ir.Error)!t.Outcome {
    const mark = s.pos;
    defer s.pos = mark;
    const c = &(try s.take(Cpu, 1))[0];
    c.* = .{ .conf = conf };
    c.m.big = p.big;
    for (&c.r, &c.f, 0..) |*x, *y, i| {
        x.* = c.fit(0xdead_0000_beef_0001 *% (i + 3));
        y.* = 0xdead_0000_beef_0001 *% (i + 77);
    }
    c.r[0] = 0;
    for (c.m.b[0..t.globals], 0..) |*x, i| x.* = @truncate(i *% 37 +% 11);
    @memset(c.m.b[t.globals..], 0x55);
    const entry_sp: i64 = t.base + t.mem_size - 1024;
    c.r[29] = @bitCast(entry_sp);
    for (locs, tys, in) |loc, ty, x| {
        const l: ir.Loc = @bitCast(loc);
        const y: u64 = switch (ty) {
            .i32 => Cpu.long(x),
            .i8 => x | 0x5500,
            else => x,
        };
        switch (l.kind) {
            .gp => if (ty.size() == 8 and !conf.wide) {
                c.r[l.n] = c.fit(if (p.big) y >> 32 else y);
                c.r[l.n + 1] = c.fit(if (p.big) y else y >> 32);
            } else {
                c.r[l.n] = c.fit(y);
            },
            .sse => try c.setFloat(@intCast(32 + l.n), ty, y),
            .stack => try c.m.store(entry_sp + l.n, if (ty.isInt() and conf.wide) .i64 else if (ty.size() < 4) .i32 else ty, .{ y, 0, 0, 0 }),
        }
    }
    const entry = c.*;
    var trace: u64 = 1;
    var pc: usize = 0;
    var left = budget;
    while (true) {
        if (left == 0) return error.TooLong;
        left -= 1;
        if (pc >= p.n) return error.BadAddress;
        // The jump first, where it has taken this one behind it.
        const moved = pc + 1 < p.n and p.swapped(pc + 1);
        const i = &p.m[if (moved) pc + 1 else pc];
        const behind: ?*const as.M = if (moved) &p.m[pc] else null;
        const jump = if (moved) pc + 1 else pc;
        pc = jump + 1;
        const to: usize = if (i.aux != none) (if (i.aux < p.labels.len) p.labels[i.aux] else 0) else @intCast(@max(0, @as(i64, @intCast(jump)) +% i.imm));
        const x = as.info(i.op);
        if (x.first > conf.release or x.last < conf.release) return error.Unsupported;
        switch (i.op) {
            .beq, .bne, .blez, .bgtz, .bltz, .bgez, .bc1f, .bc1t, .bc1eqz, .bc1nez, .b => {
                const a: i64 = if (i.a < 32) @bitCast(c.r[i.a]) else 0;
                const b: i64 = if (i.b < 32) @bitCast(c.r[i.b]) else 0;
                const yes = switch (i.op) {
                    .beq => a == b,
                    .bne => a != b,
                    .blez => a <= 0,
                    .bgtz => a > 0,
                    .bltz => a < 0,
                    .bgez => a >= 0,
                    .bc1f => !c.fcc,
                    .bc1t => c.fcc,
                    .bc1eqz => try c.float(i.a, .f32) & 1 == 0,
                    .bc1nez => try c.float(i.a, .f32) & 1 != 0,
                    else => true,
                };
                if (behind) |m| try c.run(m);
                if (yes) pc = to;
            },
            .gp => {
                if (c.r[25] != entry.r[25]) return error.BadRegister;
                c.r[28] = c.globals;
            },
            .call => {
                if (conf.gp != .none and c.r[28] != c.globals) return error.BadRegister;
                for ([_]u8{ 1, 15, 24, 25, 31 }) |g| c.r[g] = c.fit(Cpu.bad +% g);
                if (behind) |m| try c.run(m);
                const known = try library(c, i.aux);
                var sum: u64 = i.aux;
                if (known == null) for (0..t.callee_args) |k| {
                    const q = if (conf.wide) t.argument(k) else t.argument32(k);
                    const y = try c.at(argument(q.loc, conf.wide), q.ty);
                    // The callee may count on the extension.
                    if (q.ty == .i32 and Cpu.long(y) != y and conf.wide) return error.BadRegister;
                    sum = t.mix(sum, t.mask(.{ y, 0, 0, 0 }, q.ty)[0], q.ty.size() == 8 and !conf.wide);
                };
                const r = known orelse t.callee(&c.m, &trace, sum);
                for (1..32) |g| if ((gp_clobber >> @intCast(g)) & 1 != 0) {
                    c.r[g] = c.fit(Cpu.bad +% g);
                };
                if (conf.gp == .lost) c.r[28] = c.fit(Cpu.bad);
                for (0..32) |g| if (((if (conf.wide) sse_clobber64 else sse_clobber32) >> @intCast(g)) & 1 != 0) {
                    c.f[g] = Cpu.bad +% g;
                };
                c.fcc = !c.fcc;
                c.mine = null;
                if (conf.wide) {
                    c.r[2] = r;
                    c.r[3] = ~r;
                } else {
                    c.r[2] = c.fit(if (p.big) r >> 32 else r);
                    c.r[3] = c.fit(if (p.big) r else r >> 32);
                }
            },
            .jr, .jr6 => {
                if (i.a != 31) return error.Unsupported;
                const back = c.r[31];
                if (behind) |m| try c.run(m);
                if (back != entry.r[31]) return error.BadReturn;
                for ([_]u8{ 29, 30, 28 }) |g| if (c.r[g] != entry.r[g] and (g != 28 or conf.gp != .lost)) return error.BadReturn;
                for (0..32) |g| {
                    if ((conf.saved_gp >> @intCast(g)) & 1 != 0 and c.r[g] != entry.r[g]) return error.BadReturn;
                    if ((conf.saved_sse >> @intCast(g)) & 1 != 0 and c.f[g] != entry.f[g]) return error.BadReturn;
                }
                const r = if (conf.wide or !eight) c.r[2] else both(c.r[2], c.r[3], p.big);
                return .{ .ret = r, .trace = trace, .mem = c.m.b[0..t.globals].* };
            },
            else => {
                if (behind != null) return error.Unsupported;
                try c.run(i);
            },
        }
    }
}

fn code(s: *ir.Scratch, conf: mips.Config, big: bool) ir.Error!mips.Code {
    return .{
        .m = try s.take(as.M, 100000),
        .at = try s.take(u32, 100001),
        .size = try s.take(u16, 100000),
        .labels = try s.fill(u32, 4000, none),
        .bytes = try s.take(u8, 1000000),
        .refs = try s.take(mips.Code.Ref, 8000),
        .big = big,
        .wide = conf.wide,
        .six = conf.release >= 6,
    };
}

fn show(f: *ir.Func, p: *const mips.Code, w: *std.Io.Writer) !void {
    try w.writeAll("== generated\n");
    try opt.print.write(f, w);
    for (p.m[0..p.n], 0..) |m, k| {
        for (p.labels, 0..) |l, b| if (l == k) try w.print("b{d}:\n", .{b});
        try w.print("  {d}: {x} {s} d={d} a={d} b={d} c={d} imm={d} aux={d}\n", .{ k, p.at[k], @tagName(m.op), m.d, m.a, m.b, m.c, m.imm, @as(i32, @bitCast(m.aux)) });
    }
    try w.flush();
}

const conf32: mips.Config = .{};
const conf64: mips.Config = .{ .wide = true, .even = false, .stack_align = 16, .saved_sse = 0xff00_0000 };
fn anyConfig(base: mips.Config, r: std.Random) mips.Config {
    var conf = base;
    conf.release = ([_]u8{ 1, 2, 2, 6 })[r.uintLessThan(usize, 4)];
    conf.gp = if (r.boolean()) .none else if (conf.wide) .kept else .lost;
    conf.frame = r.uintLessThan(u32, 4) == 0;
    return conf;
}

/// One seed on a processor of 32 bits.
pub fn check32(mem: []align(16) u8, seed: u64, stats: *t.Stats, verbose: ?*std.Io.Writer) !void {
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = undefined;
    const big = seed % 5 < 2;
    const c = try t32.makeFor(&f, &s, big, seed, stats, verbose) orelse return;
    var prng: std.Random.DefaultPrng = .init(seed ^ 0x5eed);
    f.halves = &halves[@intFromBool(big)];
    conventions(&f, false);
    stats.pass = "mips32";
    const conf = anyConfig(conf32, prng.random());
    try opt.split64.run(&f, &s);
    try opt.split64.simple(&f, &s);
    try machine(&f, &s, conf, c.in, c.want, &t.params32, stats, verbose);
}

/// One seed, as `testing.check`.
pub fn check(mem: []align(16) u8, seed: u64, stats: *t.Stats, verbose: ?*std.Io.Writer) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var s: ir.Scratch = .{ .mem = mem };
    var f: ir.Func = try .init(&s, .{ .insts = 60000, .blocks = 2000, .extra = 60000, .slots = 4000 });
    f.big = seed % 5 < 2;
    f.strict = true;
    var g: t.Gen = .{ .f = &f, .r = r, .big = seed % 3 == 0, .arm = true, .scalar = true };
    try g.run();
    try opt.cfg.analyze(&f, &s);
    var in: [3]t.Inputs = undefined;
    var want: [3]t.Outcome = undefined;
    for (&in, &want, 0..) |*x, *o, k| {
        x.* = .{ @bitCast(t.base), r.int(u32), r.int(u64), r.int(u8), @as(u32, @bitCast(@as(f32, @floatFromInt(r.int(i8))))), @bitCast(@as(f64, @floatFromInt(r.int(i16))) / 3), r.int(u64), r.int(u32) };
        if (k == 1) x[1] = 3;
        o.* = t.interpret(&f, &s, x.*, 400_000, true) catch |e| switch (e) {
            error.TooLong, error.Trap => {
                stats.skipped += 1;
                return;
            },
            else => return e,
        };
    }
    try opt.optimize(&f, &s, .{});
    for (in, want) |x, o| if (!std.meta.eql(try t.interpret(&f, &s, x, 2_000_000, true), o)) return error.WrongAfterPass;
    conventions(&f, true);
    if (verbose) |w| {
        try w.writeAll("== optimized\n");
        try opt.print.write(&f, w);
        try w.flush();
    }
    try machine(&f, &s, anyConfig(conf64, r), in, want, &t.params, stats, verbose);
}
fn machine(f: *ir.Func, s: *ir.Scratch, conf: mips.Config, in: [3]t.Inputs, want: [3]t.Outcome, params: *const [t.params.len]t.Param, stats: *t.Stats, verbose: ?*std.Io.Writer) !void {
    var p = try code(s, conf, f.big);
    mips.generate(f, s, conf, &p) catch |e| {
        if (e == error.Unsupported) stats.unsupported += 1;
        return if (e == error.Unsupported and verbose == null) {} else e;
    };
    try p.finish();
    if (verbose) |w| try show(f, &p, w);
    var locs: [t.params.len]u32 = undefined;
    var tys: [t.params.len]Ty = undefined;
    for (params, &locs, &tys) |q, *l, *ty| {
        l.* = argument(q.loc, conf.wide);
        ty.* = q.ty;
    }
    for (in, want) |x, o| {
        const got = try simulate(&p, s, conf, &locs, &tys, &x, true, 16_000_000);
        if (!std.meta.eql(got, o)) {
            if (verbose != null) std.debug.print("want {x} {x} got {x} {x} mem {}\n", .{ o.ret, o.trace, got.ret, got.trace, std.mem.eql(u8, &o.mem, &got.mem) });
            return error.WrongMachineCode;
        }
    }
    stats.ran += 1;
}

var test_mem: [96 << 20]u8 align(16) = undefined;

test "random functions do the same on 64-bit MIPS" {
    var st: t.Stats = .{};
    for (0..400) |seed| check(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s}\n", .{ seed, @errorName(e) });
        return e;
    };
    try std.testing.expect(st.ran > 250);
    try std.testing.expectEqual(@as(u32, 0), st.unsupported);
}

test "random functions do the same on 32-bit MIPS" {
    var st: t.Stats = .{};
    for (0..500) |seed| check32(&test_mem, seed, &st, null) catch |e| {
        std.debug.print("seed {d}: {s} after {s}\n", .{ seed, @errorName(e), st.pass });
        return e;
    };
    try std.testing.expect(st.ran > 300);
    try std.testing.expect(st.unsupported < 40);
}

const Body = *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V;
/// One block of `body` between parameters and a result, run on `in`.
fn small(conf: mips.Config, big: bool, tys: []const Ty, in: []const u64, out: Ty, body: Body) !u64 {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 4000, .blocks = 40, .extra = 2000, .slots = 400 });
    f.big = big;
    f.strict = true;
    if (!conf.wide) {
        f.ptr = .i32;
        f.halves = &halves[@intFromBool(big)];
    }
    const b = try f.newBlock();
    var x: [8]ir.V = undefined;
    var locs: [8]u32 = undefined;
    for (tys, x[0..tys.len], locs[0..tys.len], 0..) |ty, *v, *l, k| {
        l.* = if (ty.isSse()) ir.Loc.sse(@intCast(12 + 2 * k)) else ir.Loc.gp(@intCast(4 + (if (ty.size() == 8 and !conf.wide) 2 * k else k)));
        v.* = try f.append(b, .{ .op = .param, .ty = ty, .aux = l.* });
    }
    var r = try body(&f, b, x[0..tys.len]);
    if (out.isSse()) r = try f.append(b, .{ .op = .bitcast, .ty = Ty.int(out.size()), .from = out, .a = r });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, r, ir.Loc.gp(2) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    if (!conf.wide) {
        try opt.split64.run(&f, &s);
        try opt.split64.simple(&f, &s);
    }
    var p = try code(&s, conf, big);
    try mips.generate(&f, &s, conf, &p);
    try p.finish();
    return (try simulate(&p, &s, conf, locs[0..tys.len], tys, in, out.size() == 8, 100_000)).ret;
}
/// Both widths in three releases.
fn all() [6]mips.Config {
    var r: [6]mips.Config = .{ conf32, conf32, conf32, conf64, conf64, conf64 };
    for (&r, 0..) |*c, k| c.release = ([_]u8{ 1, 2, 6 })[k % 3];
    return r;
}

test "one step in memory for bytes and halves of a word" {
    const F = struct {
        /// The number at `x[0]` moves to a slot; then all three operations on byte or half 1.
        fn of(comptime ty: Ty) type {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    const s = try f.append(b, .{ .op = .slot, .ty = f.ptr, .aux = try f.newSlot(4, 2) });
                    _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = s, .c = x[0], .flags = .{ .@"volatile" = true } });
                    const p = try f.append(b, .{ .op = .slot, .ty = f.ptr, .aux = f.insts[s].aux, .imm = ty.size() });
                    const y = try f.append(b, .{ .op = .trunc, .ty = ty, .from = .i32, .a = x[1] });
                    const one = try f.append(b, .{ .op = .fetchadd, .ty = ty, .a = p, .c = y, .flags = .{ .ordered = true } });
                    const now = try f.append(b, .{ .op = .add, .ty = ty, .a = one, .b = y });
                    // There it is, then there it is not.
                    const two = try f.append(b, .{ .op = .cas, .ty = ty, .a = p, .b = one, .c = now });
                    const three = try f.append(b, .{ .op = .cas, .ty = ty, .a = p, .b = y, .c = now });
                    const four = try f.append(b, .{ .op = .swap, .ty = ty, .a = p, .c = y });
                    const all_ = try f.append(b, .{ .op = .load, .ty = .i32, .a = s, .flags = .{ .@"volatile" = true } });
                    var r = all_;
                    for ([_]ir.V{ one, two, three, four }) |v| {
                        const z = try f.append(b, .{ .op = .zext, .ty = .i32, .from = ty, .a = v });
                        const m = try f.append(b, .{ .op = .mul, .ty = .i32, .a = r, .imm = 31 });
                        r = try f.append(b, .{ .op = .xor, .ty = .i32, .a = m, .b = z });
                    }
                    return r;
                }
            };
        }
    };
    const a: u32 = 0x89ab_cdef;
    const c: u32 = 0x1234_f7a3;
    for (all()) |conf| for ([_]bool{ false, true }) |big| {
        inline for ([_]Ty{ .i8, .i16 }) |ty| {
            const I = if (ty == .i8) u8 else u16;
            var bytes: [4]u8 = undefined;
            const order: std.lang.Endian = if (big) .big else .little;
            std.mem.writeInt(u32, &bytes, a, order);
            const at = bytes[@sizeOf(I)..][0..@sizeOf(I)];
            const old = std.mem.readInt(I, at, order);
            const y: I = @truncate(c);
            std.mem.writeInt(I, at, y, order);
            var want = std.mem.readInt(u32, &bytes, order);
            for ([_]I{ old, old +% y, old, old }) |v| want = (want *% 31) ^ v;
            const got = try small(conf, big, &.{ .i32, .i32 }, &.{ a, c }, .i32, F.of(ty).body);
            try std.testing.expectEqual(want, @as(u32, @truncate(got)));
        }
    };
}
test "upper halves, bits and choices" {
    const F = struct {
        fn high(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const u = try f.append(b, .{ .op = .mulhu, .ty = .i32, .a = x[0], .b = x[1] });
            const i = try f.append(b, .{ .op = .mulhs, .ty = .i32, .a = x[0], .b = x[1] });
            return f.append(b, .{ .op = .xor, .ty = .i32, .a = u, .b = i });
        }
        fn bit(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const m = try f.append(b, .{ .op = .@"and", .ty = .i32, .a = x[0], .imm = 1 << 20 });
            const c = try f.append(b, .{ .op = .icmp, .ty = .i32, .cc = .ne, .a = m, .imm = 0 });
            return f.append(b, .{ .op = .select, .ty = .i32, .a = c, .b = x[1], .c = x[0] });
        }
        /// Constants, one of them for each kind of instruction.
        fn pick(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const c = try f.append(b, .{ .op = .icmp, .ty = .i32, .cc = .slt, .a = x[0], .b = x[1] });
            const k = try f.append(b, .{ .op = .iconst, .ty = .i32, .imm = -77 });
            const l = try f.append(b, .{ .op = .iconst, .ty = .i32, .imm = 1234 });
            const m = try f.append(b, .{ .op = .select, .ty = .i32, .a = c, .b = k, .c = l });
            return f.append(b, .{ .op = .add, .ty = .i32, .a = m, .b = x[0] });
        }
        fn count(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const p = try f.append(b, .{ .op = .popcnt, .ty = .i32, .a = x[0] });
            const q = try f.append(b, .{ .op = .ctz, .ty = .i32, .a = x[0] });
            const r = try f.append(b, .{ .op = .clz, .ty = .i32, .a = x[1] });
            const s = try f.append(b, .{ .op = .bswap, .ty = .i32, .a = x[1] });
            const pq = try f.append(b, .{ .op = .shl, .ty = .i32, .a = p, .b = q });
            const rs = try f.append(b, .{ .op = .sub, .ty = .i32, .a = s, .b = r });
            return f.append(b, .{ .op = .xor, .ty = .i32, .a = pq, .b = rs });
        }
    };
    const ab = [_][2]u32{ .{ 1, 2 }, .{ 0xffff_ffff, 0xffff_fffe }, .{ 0x8000_0000, 3 }, .{ 0x1234_5678, 0x9abc_def0 }, .{ 7, 7 } };
    for (all()) |conf| for (ab) |x| {
        const in = [_]u64{ x[0], x[1] };
        const tys = [_]Ty{ .i32, .i32 };
        const u: u32 = @truncate((@as(u64, x[0]) * x[1]) >> 32);
        const i: u32 = @truncate(@as(u64, @bitCast(@as(i64, @as(i32, @bitCast(x[0]))) * @as(i32, @bitCast(x[1])))) >> 32);
        const less = @as(i32, @bitCast(x[0])) < @as(i32, @bitCast(x[1]));
        const want = [_]u32{
            u ^ i,
            if (x[0] & (1 << 20) != 0) x[1] else x[0],
            x[0] +% @as(u32, @bitCast(@as(i32, if (less) -77 else 1234))),
            (@as(u32, @popCount(x[0])) << @intCast(@ctz(x[0]))) ^ (@byteSwap(x[1]) -% @clz(x[1])),
        };
        for (want, [_]Body{ F.high, F.bit, F.pick, F.count }) |w, body| {
            // Sign-extended, as every i32.
            try std.testing.expectEqual(Cpu.long(w), try small(conf, false, &tys, &in, .i32, body));
        }
    };
}
test "floats: signs, halves and choices" {
    const F = struct {
        fn negative(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const n = try f.append(b, .{ .op = .fneg, .ty = .f64, .a = x[0] });
            const m = try f.append(b, .{ .op = .fmin, .ty = .f64, .a = n, .b = x[1] });
            const k = try f.append(b, .{ .op = .iconst, .ty = .f64, .imm = @bitCast(@as(f64, 1.1)) });
            return f.append(b, .{ .op = .fadd, .ty = .f64, .a = m, .b = k });
        }
        fn larger(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            const n = try f.append(b, .{ .op = .fabs, .ty = .f64, .a = x[0] });
            const m = try f.append(b, .{ .op = .fmax, .ty = .f64, .a = n, .b = x[1] });
            const c = try f.append(b, .{ .op = .fcmp, .ty = .f64, .cc = .ne, .a = m, .b = n });
            const z = try f.append(b, .{ .op = .zext, .ty = .i32, .from = .i8, .a = c });
            const y = try f.append(b, .{ .op = .sitofp, .ty = .f64, .from = .i32, .a = z });
            return f.append(b, .{ .op = .fsub, .ty = .f64, .a = m, .b = y });
        }
    };
    const nan = std.math.nan(f64);
    for (all()) |conf| for ([_]bool{ false, true }) |big| for ([_][2]f64{ .{ 1, 2 }, .{ -3, 0.5 }, .{ 0.25, 0.25 }, .{ nan, 4 } }) |x| {
        const in = [_]u64{ @bitCast(x[0]), @bitCast(x[1]) };
        const min = if (-x[0] < x[1]) -x[0] else x[1];
        const max = if (x[1] < @abs(x[0])) @abs(x[0]) else x[1];
        const more: f64 = if (max != @abs(x[0])) 1 else 0;
        try std.testing.expectEqual(@as(u64, @bitCast(min + 1.1)), try small(conf, big, &.{ .f64, .f64 }, &in, .f64, F.negative));
        try std.testing.expectEqual(@as(u64, @bitCast(max - more)), try small(conf, big, &.{ .f64, .f64 }, &in, .f64, F.larger));
    };
}
test "the arguments of a variadic function lie in a row" {
    const F = struct {
        fn third(f: *ir.Func, b: B, _: []const ir.V) ir.Error!ir.V {
            const a = try f.append(b, .{ .op = .frame, .ty = .i64, .imm = 2 });
            return f.append(b, .{ .op = .load, .ty = .i64, .a = a, .imm = 16 });
        }
        fn third32(f: *ir.Func, b: B, _: []const ir.V) ir.Error!ir.V {
            const a = try f.append(b, .{ .op = .frame, .ty = .i32, .imm = 2 });
            return f.append(b, .{ .op = .load, .ty = .i32, .a = a, .imm = 8 });
        }
    };
    var conf = conf32;
    conf.varargs = .home;
    try std.testing.expectEqual(99, try small(conf, true, &.{ .i32, .i32, .i32 }, &.{ 5, 6, 99 }, .i32, F.third32));
    conf = conf64;
    conf.varargs = .above;
    try std.testing.expectEqual(99, try small(conf, false, &.{ .i64, .i64, .i64 }, &.{ 5, 6, 99 }, .i64, F.third));
}
test "a large frame touches its pages" {
    const F = struct {
        fn far(comptime size: u32) *const fn (f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
            return struct {
                fn body(f: *ir.Func, b: B, x: []const ir.V) ir.Error!ir.V {
                    const a = try f.append(b, .{ .op = .slot, .ty = f.ptr, .aux = try f.newSlot(size, 3) });
                    _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = a, .c = x[0], .flags = .{ .@"volatile" = true } });
                    _ = try f.append(b, .{ .op = .store, .ty = .i32, .a = a, .c = x[1], .imm = size - 8, .flags = .{ .@"volatile" = true } });
                    return f.append(b, .{ .op = .load, .ty = .i32, .a = a, .flags = .{ .@"volatile" = true } });
                }
            }.body;
        }
    };
    inline for (.{ 2000, 4096, 5000, 9000, 12288, 14000 }) |size| {
        for (all()) |c| {
            var conf = c;
            conf.probe = true;
            try std.testing.expectEqual(77, try small(conf, true, &.{ .i32, .i32 }, &.{ 77, 5 }, .i32, F.far(size)));
        }
    }
}
test "a tail call gives its frame back and jumps" {
    for (0..3) |kind| {
        const indirect = kind == 2;
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
        const b = try f.newBlock();
        const x = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(4) });
        const y = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.gp(5) });
        const z = try f.append(b, .{ .op = .param, .ty = .i64, .aux = ir.Loc.stack(0) });
        // The two registers and the place on the stack change places in a circle.
        const pairs: []const u32 = if (indirect)
            &.{ 4, x, ir.Loc.gp(5), y, ir.Loc.stack(0), z, ir.Loc.gp(4), z, ir.Loc.gp(25) }
        else
            &.{ 3, x, ir.Loc.gp(5), y, ir.Loc.stack(0), z, ir.Loc.gp(4) };
        const n = try f.newExtra(@intCast(pairs.len));
        @memcpy(f.extra[n..][0..pairs.len], pairs);
        _ = try f.append(b, .{ .op = .ret, .aux = n, .imm = if (indirect) 2 else 1, .info = if (indirect) none else 5 });
        try opt.optimize(&f, &s, .{});
        var conf = conf64;
        if (kind == 1) conf.gp = .kept;
        var p = try code(&s, conf, false);
        try mips.generate(&f, &s, conf, &p);
        try p.finish();
        const last = p.m[p.n - 1];
        try std.testing.expectEqual(if (kind == 0) as.Op.tail else as.Op.jr, last.op);
        if (kind == 0) try std.testing.expectEqual(5, p.refs[0].m.aux) else try std.testing.expectEqual(25, last.a);
        // Before it, which is behind it now, the stack pointer goes back.
        const back = p.m[p.n - 2];
        try std.testing.expect(back.op == .daddiu and back.d == as.sp and back.a == as.sp and back.imm > 0);
        try std.testing.expect(p.swapped(p.n - 1));
        var stores: u32 = 0;
        for (p.m[0..p.n]) |m| stores += @intFromBool(m.op == .sd and m.a == as.fp and m.imm == 0);
        try std.testing.expectEqual(1, stores);
    }
}
test "how to undo the frame" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 400, .blocks = 40, .extra = 200, .slots = 20 });
    f.ptr = .i32;
    const b = try f.newBlock();
    const x = try f.append(b, .{ .op = .param, .ty = .i32, .aux = ir.Loc.gp(4) });
    const n = try f.newExtra(3);
    f.extra[n..][0..3].* = .{ 1, x, ir.Loc.gp(2) };
    _ = try f.append(b, .{ .op = .ret, .aux = n });
    try opt.optimize(&f, &s, .{});
    var conf = conf32;
    conf.frame = true;
    var c = try code(&s, conf, false);
    c.unwind = try s.take(mips.Unwind, 100);
    try mips.generate(&f, &s, conf, &c);
    try c.finish();
    const Op = mips.Unwind.Op;
    const want = [_]Op{
        .{ .cfa = .{ .reg = 29, .off = 8 } },
        .{ .saved = .{ .reg = 31, .off = -4 } },
        .{ .saved = .{ .reg = 30, .off = -8 } },
        .{ .cfa = .{ .reg = 30, .off = 0 } },
        .remember,
        .{ .cfa = .{ .reg = 29, .off = 8 } },
        .{ .restored = 31 },
        .{ .restored = 30 },
        .{ .cfa = .{ .reg = 29, .off = 0 } },
        .recall,
    };
    try std.testing.expectEqual(want.len, c.nu);
    for (want, c.unwind[0..c.nu]) |w, u| try std.testing.expectEqualDeep(w, u.op);
    // addiu sp; sw ra; sw fp; addiu fp; move v0; lw ra; lw fp; (addiu sp) jr
    try std.testing.expectEqual(9, c.n);
    try std.testing.expectEqual(36, c.len);
}
test "both halves of a saved float are found again" {
    for ([_]bool{ false, true }) |big| for ([_]u8{ 2, 6 }) |release| {
        var s: ir.Scratch = .{ .mem = &test_mem };
        var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 40, .extra = 200, .slots = 40 });
        f.ptr = .i32;
        f.big = big;
        const b = try f.newBlock();
        const at = try f.newExtra(ir.Call.words);
        const v = try f.append(b, .{ .op = .call, .aux = 3, .info = at });
        // It writes to $f20, which the caller wants back.
        f.call(v).* = .{ .gp_clobber = 0, .sse_clobber = 1 << 20, .ret = .{ none, none }, .stack_size = 0, .noreturn_ = 0, .nargs = 0 };
        f.has_call = true;
        _ = try f.append(b, .{ .op = .unreach });
        try opt.optimize(&f, &s, .{});
        var conf = conf32;
        conf.release = release;
        var c = try code(&s, conf, big);
        c.unwind = try s.take(mips.Unwind, 100);
        try mips.generate(&f, &s, conf, &c);
        try c.finish();
        var off: [2]?i64 = .{ null, null };
        for (c.unwind[0..c.nu]) |u| switch (u.op) {
            .saved => |x| if (x.reg == 52 or x.reg == 53) {
                off[x.reg - 52] = x.off;
            },
            else => {},
        };
        const low = off[0] orelse return error.NotSaved;
        if (release == 6) try std.testing.expectEqual(null, off[1]) else try std.testing.expectEqual(if (big) low - 4 else low + 4, off[1]);
    };
}
test "a naked function is its body" {
    var s: ir.Scratch = .{ .mem = &test_mem };
    var f: ir.Func = try .init(&s, .{ .insts = 2000, .blocks = 40, .extra = 200, .slots = 40 });
    const b = try f.newBlock();
    const at = try f.newExtra(ir.Call.words);
    const v = try f.append(b, .{ .op = .call, .aux = 3, .info = at });
    // It writes to $s1, and still nothing is saved.
    f.call(v).* = .{ .gp_clobber = 1 << 17, .sse_clobber = 0, .ret = .{ none, none }, .stack_size = 0, .noreturn_ = 0, .nargs = 0 };
    f.has_call = true;
    _ = try f.append(b, .{ .op = .unreach });
    try opt.optimize(&f, &s, .{});
    var conf = conf64;
    conf.naked = true;
    conf.gp = .kept;
    var p = try code(&s, conf, false);
    p.inlined = &.{ false, false, false, true };
    p.each_call = &.{ 8, 8, 8, 12 };
    try mips.generate(&f, &s, conf, &p);
    try p.finish();
    try std.testing.expectEqual(1, p.n);
    try std.testing.expectEqual(as.Op.call, p.m[0].op);
    try std.testing.expectEqual(12, p.len);
}
